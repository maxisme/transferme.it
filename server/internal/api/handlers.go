package api

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgtype"

	"github.com/maxmitchell/transfermeit-v2/internal/blob"
	"github.com/maxmitchell/transfermeit-v2/internal/quota"
	"github.com/maxmitchell/transfermeit-v2/internal/store"
)

// Transfer status values, matching the smallint column in the transfer
// table.
const (
	statusPendingUpload int16 = 0
	statusReady         int16 = 1
	statusCompleted     int16 = 2
	statusDeclined      int16 = 3
	statusExpired       int16 = 4
	statusFailed        int16 = 5
)

// Code kind values, matching the smallint column in the code table.
const (
	codeKindRotating  int16 = 0
	codeKindPermanent int16 = 1
	codeKindCustom    int16 = 2
)

// permanentCodeSentinel is the expires_at value used for non-expiring
// codes (permanent and custom).
var permanentCodeSentinel = time.Date(9999, 1, 1, 0, 0, 0, 0, time.UTC)

var customCodeRe = regexp.MustCompile(`^[a-z0-9]+(-[a-z0-9]+){1,3}$`)

// codeWordRejectionCeiling is the largest uint16 value (exclusive) that
// keeps the modulo below unbiased for len(codeWords) == 1296 (50 * 1296).
const codeWordRejectionCeiling = 50 * 1296

// randomCodeWordIndex picks a uniformly random index into codeWords using
// rejection sampling over a uint16 read from crypto/rand.
func randomCodeWordIndex() (int, error) {
	for {
		var buf [2]byte
		if _, err := rand.Read(buf[:]); err != nil {
			return 0, err
		}
		v := binary.BigEndian.Uint16(buf[:])
		if v >= codeWordRejectionCeiling {
			continue
		}
		return int(v) % len(codeWords), nil
	}
}

func randomCodeWords(n int) (string, error) {
	parts := make([]string, n)
	for i := range parts {
		idx, err := randomCodeWordIndex()
		if err != nil {
			return "", err
		}
		parts[i] = codeWords[idx]
	}
	return strings.Join(parts, "-"), nil
}

// --- JSON helpers ---

const maxBodyBytes = 64 * 1024

func readJSON(w http.ResponseWriter, r *http.Request, dst any) error {
	r.Body = http.MaxBytesReader(w, r.Body, maxBodyBytes)
	return json.NewDecoder(r.Body).Decode(dst)
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

type errBody struct {
	Error   string `json:"error"`
	Message string `json:"message"`
}

func writeErr(w http.ResponseWriter, status int, code, msg string) {
	writeJSON(w, status, errBody{Error: code, Message: msg})
}

// httpError lets a withTx closure signal the exact response a failure
// should produce, while still triggering a rollback.
type httpError struct {
	status int
	code   string
	msg    string
}

func (e httpError) Error() string { return e.msg }

func (s *Server) withTx(ctx context.Context, fn func(ctx context.Context, qtx *store.Queries) error) error {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return err
	}
	committed := false
	defer func() {
		if !committed {
			_ = tx.Rollback(ctx)
		}
	}()

	if err := fn(ctx, s.q.WithTx(tx)); err != nil {
		return err
	}
	if err := tx.Commit(ctx); err != nil {
		return err
	}
	committed = true
	return nil
}

func (s *Server) writeTxError(w http.ResponseWriter, err error) {
	var he httpError
	if errors.As(err, &he) {
		writeErr(w, he.status, he.code, he.msg)
		return
	}
	s.log.Error("transaction failed", "error", err)
	writeErr(w, http.StatusInternalServerError, "internal", "internal error")
}

func parseTransferID(w http.ResponseWriter, r *http.Request) (uuid.UUID, bool) {
	id, err := uuid.Parse(r.PathValue("id"))
	if err != nil {
		writeErr(w, http.StatusNotFound, "not_found", "transfer not found")
		return uuid.UUID{}, false
	}
	return id, true
}

// dayUTC truncates t to the UTC calendar date it falls on, matching the
// granularity of usage_daily.day.
func dayUTC(t time.Time) pgtype.Date {
	u := t.UTC()
	return pgtype.Date{Time: time.Date(u.Year(), u.Month(), u.Day(), 0, 0, 0, 0, time.UTC), Valid: true}
}

// notifyPayload is the JSON body published via pg_notify and consumed by
// internal/realtime.RunListener.
type notifyPayload struct {
	DeviceID   uuid.UUID `json:"device_id"`
	Kind       string    `json:"kind"`
	TransferID uuid.UUID `json:"transfer_id"`
}

// --- POST /v1/devices ---

type createDeviceRequest struct {
	SealPubkey string `json:"seal_pubkey"`
	Platform   string `json:"platform"`
	AppVersion string `json:"app_version"`
}

type createDeviceResponse struct {
	DeviceID  string `json:"device_id"`
	AuthToken string `json:"auth_token"`
}

func (s *Server) handleCreateDevice(w http.ResponseWriter, r *http.Request) {
	var req createDeviceRequest
	if err := readJSON(w, r, &req); err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_body", "malformed request body")
		return
	}

	pub, err := base64.StdEncoding.DecodeString(req.SealPubkey)
	if err != nil || len(pub) != 32 {
		writeErr(w, http.StatusBadRequest, "invalid_body", "seal_pubkey must be 32 bytes, base64-encoded")
		return
	}
	if req.Platform == "" || len(req.Platform) > 64 || req.AppVersion == "" || len(req.AppVersion) > 64 {
		writeErr(w, http.StatusBadRequest, "invalid_body", "platform and app_version are required, max 64 characters")
		return
	}

	tokenRaw := make([]byte, 32)
	if _, err := rand.Read(tokenRaw); err != nil {
		writeErr(w, http.StatusInternalServerError, "internal", "failed to generate token")
		return
	}
	sum := sha256.Sum256(tokenRaw)
	id := uuid.Must(uuid.NewV7())

	_, err = s.q.CreateDevice(r.Context(), store.CreateDeviceParams{
		ID:              id,
		AuthTokenSha256: sum[:],
		SealPubkey:      pub,
		Platform:        req.Platform,
		AppVersion:      req.AppVersion,
	})
	if err != nil {
		s.log.Error("create device failed", "error", err)
		writeErr(w, http.StatusInternalServerError, "internal", "failed to create device")
		return
	}

	writeJSON(w, http.StatusCreated, createDeviceResponse{
		DeviceID:  id.String(),
		AuthToken: base64.RawURLEncoding.EncodeToString(tokenRaw),
	})
}

// --- POST /v1/devices/token/rotate ---

func (s *Server) handleRotateToken(w http.ResponseWriter, r *http.Request) {
	dev, _ := deviceFromContext(r.Context())

	tokenRaw := make([]byte, 32)
	if _, err := rand.Read(tokenRaw); err != nil {
		writeErr(w, http.StatusInternalServerError, "internal", "failed to generate token")
		return
	}
	sum := sha256.Sum256(tokenRaw)

	if _, err := s.q.RotateDeviceToken(r.Context(), store.RotateDeviceTokenParams{
		ID:              dev.ID,
		AuthTokenSha256: sum[:],
	}); err != nil {
		writeErr(w, http.StatusInternalServerError, "internal", "failed to rotate token")
		return
	}

	writeJSON(w, http.StatusOK, map[string]string{"auth_token": base64.RawURLEncoding.EncodeToString(tokenRaw)})
}

// --- POST /v1/codes ---

type createCodeRequest struct {
	Kind string `json:"kind"`
	Code string `json:"code"`
}

type createCodeResponse struct {
	Code      string `json:"code"`
	Kind      string `json:"kind"`
	ExpiresAt string `json:"expires_at"`
}

func (s *Server) handleCreateCode(w http.ResponseWriter, r *http.Request) {
	dev, _ := deviceFromContext(r.Context())

	if !s.codeLimiter.allow(dev.ID.String()) {
		writeErr(w, http.StatusTooManyRequests, "rate_limited", "too many code requests")
		return
	}

	var req createCodeRequest
	if err := readJSON(w, r, &req); err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_body", "malformed request body")
		return
	}

	balance, err := s.q.CreditBalance(r.Context(), dev.ID)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "internal", "failed to load balance")
		return
	}
	tier := quota.ForBalance(balance)

	switch req.Kind {
	case "rotating":
		s.createRandomCode(w, r, dev, codeKindRotating, "rotating", time.Now().Add(tier.CodeTTL))
	case "permanent":
		if !tier.PermanentCode {
			writeErr(w, http.StatusPaymentRequired, "payment_required", "permanent codes require a higher balance")
			return
		}
		s.createRandomCode(w, r, dev, codeKindPermanent, "permanent", permanentCodeSentinel)
	case "custom":
		if !tier.CustomCode {
			writeErr(w, http.StatusPaymentRequired, "payment_required", "custom codes require a higher balance")
			return
		}
		code := strings.ToLower(strings.TrimSpace(req.Code))
		if len(code) < 8 || len(code) > 32 || !customCodeRe.MatchString(code) {
			writeErr(w, http.StatusBadRequest, "invalid_code", "code must be 2-4 hyphenated lowercase alphanumeric words, 8-32 characters total")
			return
		}
		s.insertCode(w, r, dev, code, codeKindCustom, "custom", permanentCodeSentinel)
	default:
		writeErr(w, http.StatusBadRequest, "invalid_body", "kind must be rotating, permanent, or custom")
	}
}

func (s *Server) createRandomCode(w http.ResponseWriter, r *http.Request, dev store.Device, kind int16, kindName string, expiresAt time.Time) {
	const maxAttempts = 5
	for attempt := 0; attempt < maxAttempts; attempt++ {
		code, err := randomCodeWords(3)
		if err != nil {
			writeErr(w, http.StatusInternalServerError, "internal", "failed to generate code")
			return
		}
		rows, err := s.q.InsertCode(r.Context(), store.InsertCodeParams{
			Code:      code,
			DeviceID:  dev.ID,
			Kind:      kind,
			ExpiresAt: pgtype.Timestamptz{Time: expiresAt, Valid: true},
		})
		if err != nil {
			writeErr(w, http.StatusInternalServerError, "internal", "failed to create code")
			return
		}
		if rows > 0 {
			writeJSON(w, http.StatusCreated, createCodeResponse{
				Code:      code,
				Kind:      kindName,
				ExpiresAt: expiresAt.UTC().Format(time.RFC3339),
			})
			return
		}
	}
	writeErr(w, http.StatusInternalServerError, "internal", "failed to generate a unique code")
}

func (s *Server) insertCode(w http.ResponseWriter, r *http.Request, dev store.Device, code string, kind int16, kindName string, expiresAt time.Time) {
	rows, err := s.q.InsertCode(r.Context(), store.InsertCodeParams{
		Code:      code,
		DeviceID:  dev.ID,
		Kind:      kind,
		ExpiresAt: pgtype.Timestamptz{Time: expiresAt, Valid: true},
	})
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "internal", "failed to create code")
		return
	}
	if rows == 0 {
		writeErr(w, http.StatusConflict, "code_taken", "code already in use")
		return
	}
	writeJSON(w, http.StatusCreated, createCodeResponse{
		Code:      code,
		Kind:      kindName,
		ExpiresAt: expiresAt.UTC().Format(time.RFC3339),
	})
}

// --- POST /v1/transfers ---

type createTransferRequest struct {
	RecipientCode    string `json:"recipient_code"`
	CiphertextSize   int64  `json:"ciphertext_size"`
	CiphertextSHA256 string `json:"ciphertext_sha256"`
}

type uploadInfo struct {
	URL       string            `json:"url"`
	Method    string            `json:"method"`
	Headers   map[string]string `json:"headers"`
	ExpiresAt string            `json:"expires_at"`
}

type createTransferResponse struct {
	TransferID          string     `json:"transfer_id"`
	RecipientSealPubkey string     `json:"recipient_seal_pubkey"`
	SAS                 string     `json:"sas"`
	ExpiresAt           string     `json:"expires_at"`
	Upload              uploadInfo `json:"upload"`
}

func (s *Server) handleCreateTransfer(w http.ResponseWriter, r *http.Request) {
	dev, _ := deviceFromContext(r.Context())

	var req createTransferRequest
	if err := readJSON(w, r, &req); err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_body", "malformed request body")
		return
	}
	sha, err := base64.StdEncoding.DecodeString(req.CiphertextSHA256)
	recipientCode := strings.ToLower(strings.TrimSpace(req.RecipientCode))
	if err != nil || len(sha) != 32 || req.CiphertextSize <= 0 || recipientCode == "" {
		writeErr(w, http.StatusBadRequest, "invalid_body", "invalid transfer request")
		return
	}

	if !s.createLimiter.allow(clientIP(r, s.cfg.TrustProxy)) {
		writeErr(w, http.StatusTooManyRequests, "rate_limited", "too many transfer creations")
		return
	}

	transferID := uuid.Must(uuid.NewV7())
	objectKey := blob.ObjectKey(transferID.String())
	transferExpiresAt := time.Now().Add(s.cfg.TransferTTL)

	var recipientPub []byte

	txErr := s.withTx(r.Context(), func(ctx context.Context, qtx *store.Queries) error {
		owner, err := qtx.LiveCodeOwner(ctx, recipientCode)
		if err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return httpError{http.StatusNotFound, "unknown_code", "code not found or expired"}
			}
			return err
		}
		if owner.DeviceID == dev.ID {
			return httpError{http.StatusBadRequest, "cannot_send_to_self", "cannot send a transfer to your own code"}
		}
		recipientPub = owner.SealPubkey

		balance, err := qtx.CreditBalance(ctx, dev.ID)
		if err != nil {
			return err
		}
		tier := quota.ForBalance(balance)
		if req.CiphertextSize > tier.MaxFileBytes {
			return httpError{http.StatusRequestEntityTooLarge, "file_too_large", "file exceeds the sender's tier limit"}
		}

		// The same timestamp is stored as created_at and used for the
		// reservation day, so the later commit/refund legs (which derive the
		// day from created_at) always hit the row that was reserved —
		// regardless of midnight crossings or app/DB clock skew.
		createdAt := time.Now().UTC()

		usage, err := qtx.ReserveUsage(ctx, store.ReserveUsageParams{
			DeviceID:      dev.ID,
			Day:           dayUTC(createdAt),
			ReservedBytes: req.CiphertextSize,
		})
		if err != nil {
			return err
		}
		if usage.ReservedBytes+usage.CommittedBytes > tier.DailyBytes {
			return httpError{http.StatusTooManyRequests, "daily_quota_exceeded", "daily quota exceeded"}
		}

		_, err = qtx.CreateTransfer(ctx, store.CreateTransferParams{
			ID:               transferID,
			SenderID:         dev.ID,
			RecipientID:      owner.DeviceID,
			ObjectKey:        objectKey,
			CiphertextSize:   req.CiphertextSize,
			CiphertextSha256: sha,
			ExpiresAt:        pgtype.Timestamptz{Time: transferExpiresAt, Valid: true},
			CreatedAt:        pgtype.Timestamptz{Time: createdAt, Valid: true},
		})
		if err != nil {
			var pgErr *pgconn.PgError
			if errors.As(err, &pgErr) && pgErr.Code == "23505" && pgErr.ConstraintName == "transfer_inflight_uniq" {
				return httpError{http.StatusConflict, "transfer_in_flight", "a transfer to this recipient is already in flight"}
			}
			return err
		}
		return nil
	})
	if txErr != nil {
		s.writeTxError(w, txErr)
		return
	}

	uploadURL, headers, err := s.blob.PresignPut(r.Context(), objectKey, req.CiphertextSHA256, s.cfg.PresignTTL)
	if err != nil {
		s.log.Error("presign put failed", "error", err)
		writeErr(w, http.StatusInternalServerError, "internal", "failed to presign upload")
		return
	}

	writeJSON(w, http.StatusCreated, createTransferResponse{
		TransferID:          transferID.String(),
		RecipientSealPubkey: base64.StdEncoding.EncodeToString(recipientPub),
		SAS:                 SAS(dev.SealPubkey, recipientPub, transferID),
		ExpiresAt:           transferExpiresAt.UTC().Format(time.RFC3339),
		Upload: uploadInfo{
			URL:       uploadURL,
			Method:    http.MethodPut,
			Headers:   headers,
			ExpiresAt: time.Now().Add(s.cfg.PresignTTL).UTC().Format(time.RFC3339),
		},
	})
}

// --- POST /v1/transfers/{id}/complete ---

type completeTransferRequest struct {
	SealedHeader string `json:"sealed_header"`
}

func (s *Server) handleCompleteTransfer(w http.ResponseWriter, r *http.Request) {
	dev, _ := deviceFromContext(r.Context())
	id, ok := parseTransferID(w, r)
	if !ok {
		return
	}

	var req completeTransferRequest
	if err := readJSON(w, r, &req); err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_body", "malformed request body")
		return
	}
	sealedHeader, err := base64.StdEncoding.DecodeString(req.SealedHeader)
	if err != nil || len(sealedHeader) == 0 || len(sealedHeader) > 4096 {
		writeErr(w, http.StatusBadRequest, "invalid_body", "sealed_header must be base64, 1-4096 bytes")
		return
	}

	transfer, err := s.q.TransferByID(r.Context(), id)
	if err != nil || transfer.SenderID != dev.ID {
		writeErr(w, http.StatusNotFound, "not_found", "transfer not found")
		return
	}
	if transfer.Status != statusPendingUpload {
		writeErr(w, http.StatusConflict, "wrong_state", "transfer is not pending upload")
		return
	}

	day := dayUTC(transfer.CreatedAt.Time)

	size, sha256B64, headErr := s.blob.Head(r.Context(), transfer.ObjectKey)
	if headErr != nil {
		writeErr(w, http.StatusConflict, "object_missing", "uploaded object not found")
		return
	}

	mismatch := size != transfer.CiphertextSize
	if !mismatch && sha256B64 != "" && sha256B64 != base64.StdEncoding.EncodeToString(transfer.CiphertextSha256) {
		mismatch = true
	}
	if mismatch {
		txErr := s.withTx(r.Context(), func(ctx context.Context, qtx *store.Queries) error {
			n, err := qtx.FailTransfer(ctx, id)
			if err != nil {
				return err
			}
			// 0 rows means a concurrent complete/decline/expiry already moved
			// the transfer out of pending — that path owns the refund.
			if n == 0 {
				return nil
			}
			return qtx.RefundReserved(ctx, store.RefundReservedParams{
				DeviceID:      dev.ID,
				Day:           day,
				ReservedBytes: transfer.CiphertextSize,
			})
		})
		if txErr != nil {
			s.log.Error("fail transfer failed", "error", txErr, "transfer_id", id)
		}
		_ = s.blob.Delete(r.Context(), transfer.ObjectKey)
		writeErr(w, http.StatusConflict, "upload_mismatch", "uploaded object does not match the expected size/checksum")
		return
	}

	txErr := s.withTx(r.Context(), func(ctx context.Context, qtx *store.Queries) error {
		_, err := qtx.MarkTransferReady(ctx, store.MarkTransferReadyParams{
			ID:           id,
			SealedHeader: sealedHeader,
			SenderID:     dev.ID,
		})
		if err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return httpError{http.StatusConflict, "wrong_state", "transfer is not pending upload"}
			}
			return err
		}
		if err := qtx.CommitUsage(ctx, store.CommitUsageParams{
			DeviceID:      dev.ID,
			Day:           day,
			ReservedBytes: transfer.CiphertextSize,
		}); err != nil {
			return err
		}
		payload, err := json.Marshal(notifyPayload{DeviceID: transfer.RecipientID, Kind: "transfer.offered", TransferID: id})
		if err != nil {
			return err
		}
		return qtx.NotifyTransferEvent(ctx, string(payload))
	})
	if txErr != nil {
		s.writeTxError(w, txErr)
		return
	}

	writeJSON(w, http.StatusOK, map[string]string{"status": "ready"})
}

// --- POST /v1/transfers/{id}/cancel ---

func (s *Server) handleCancelTransfer(w http.ResponseWriter, r *http.Request) {
	dev, _ := deviceFromContext(r.Context())
	id, ok := parseTransferID(w, r)
	if !ok {
		return
	}

	transfer, err := s.q.TransferByID(r.Context(), id)
	if err != nil {
		writeErr(w, http.StatusNotFound, "not_found", "transfer not found")
		return
	}
	if transfer.SenderID != dev.ID {
		writeErr(w, http.StatusForbidden, "forbidden", "only the sender can cancel a transfer")
		return
	}

	cancelled := false
	txErr := s.withTx(r.Context(), func(ctx context.Context, qtx *store.Queries) error {
		row, err := qtx.CancelTransfer(ctx, store.CancelTransferParams{ID: id, SenderID: dev.ID})
		if err != nil {
			// No rows means a concurrent complete/decline/expiry already moved
			// the transfer out of pending — that path owns the refund.
			if errors.Is(err, pgx.ErrNoRows) {
				return nil
			}
			return err
		}
		cancelled = true
		return qtx.RefundReserved(ctx, store.RefundReservedParams{
			DeviceID:      row.SenderID,
			Day:           dayUTC(row.CreatedAt.Time),
			ReservedBytes: row.CiphertextSize,
		})
	})
	if txErr != nil {
		s.writeTxError(w, txErr)
		return
	}

	if cancelled {
		if err := s.blob.Delete(r.Context(), transfer.ObjectKey); err != nil {
			s.log.Warn("cancel: delete object failed", "error", err, "object_key", transfer.ObjectKey)
		}
	}

	writeJSON(w, http.StatusOK, map[string]string{"status": "cancelled"})
}

// --- GET /v1/transfers/inbox ---

type inboxItem struct {
	TransferID     string `json:"transfer_id"`
	CiphertextSize int64  `json:"ciphertext_size"`
	SAS            string `json:"sas"`
	CreatedAt      string `json:"created_at"`
	ExpiresAt      string `json:"expires_at"`
}

func (s *Server) handleInbox(w http.ResponseWriter, r *http.Request) {
	dev, _ := deviceFromContext(r.Context())

	rows, err := s.q.Inbox(r.Context(), dev.ID)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "internal", "failed to load inbox")
		return
	}

	items := make([]inboxItem, 0, len(rows))
	for _, row := range rows {
		items = append(items, inboxItem{
			TransferID:     row.ID.String(),
			CiphertextSize: row.CiphertextSize,
			SAS:            SAS(row.SenderSealPubkey, dev.SealPubkey, row.ID),
			CreatedAt:      row.CreatedAt.Time.UTC().Format(time.RFC3339),
			ExpiresAt:      row.ExpiresAt.Time.UTC().Format(time.RFC3339),
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{"transfers": items})
}

// --- POST /v1/transfers/{id}/accept ---

type downloadInfo struct {
	URL       string `json:"url"`
	ExpiresAt string `json:"expires_at"`
}

type acceptTransferResponse struct {
	SealedHeader     string       `json:"sealed_header"`
	CiphertextSHA256 string       `json:"ciphertext_sha256"`
	CiphertextSize   int64        `json:"ciphertext_size"`
	SAS              string       `json:"sas"`
	Download         downloadInfo `json:"download"`
}

func (s *Server) handleAcceptTransfer(w http.ResponseWriter, r *http.Request) {
	dev, _ := deviceFromContext(r.Context())
	id, ok := parseTransferID(w, r)
	if !ok {
		return
	}

	transfer, err := s.q.TransferByID(r.Context(), id)
	if err != nil || transfer.RecipientID != dev.ID {
		writeErr(w, http.StatusNotFound, "not_found", "transfer not found")
		return
	}
	if transfer.Status != statusReady {
		writeErr(w, http.StatusConflict, "wrong_state", "transfer is not ready")
		return
	}

	sender, err := s.q.DeviceByID(r.Context(), transfer.SenderID)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "internal", "failed to load sender")
		return
	}

	downloadURL, err := s.blob.PresignGet(r.Context(), transfer.ObjectKey, s.cfg.PresignTTL)
	if err != nil {
		s.log.Error("presign get failed", "error", err)
		writeErr(w, http.StatusInternalServerError, "internal", "failed to presign download")
		return
	}

	writeJSON(w, http.StatusOK, acceptTransferResponse{
		SealedHeader:     base64.StdEncoding.EncodeToString(transfer.SealedHeader),
		CiphertextSHA256: base64.StdEncoding.EncodeToString(transfer.CiphertextSha256),
		CiphertextSize:   transfer.CiphertextSize,
		SAS:              SAS(sender.SealPubkey, dev.SealPubkey, id),
		Download: downloadInfo{
			URL:       downloadURL,
			ExpiresAt: time.Now().Add(s.cfg.PresignTTL).UTC().Format(time.RFC3339),
		},
	})
}

// --- POST /v1/transfers/{id}/ack ---

func (s *Server) handleAckTransfer(w http.ResponseWriter, r *http.Request) {
	dev, _ := deviceFromContext(r.Context())
	id, ok := parseTransferID(w, r)
	if !ok {
		return
	}

	var objectKey string
	txErr := s.withTx(r.Context(), func(ctx context.Context, qtx *store.Queries) error {
		transfer, err := qtx.AckTransfer(ctx, store.AckTransferParams{ID: id, RecipientID: dev.ID})
		if err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return httpError{http.StatusConflict, "wrong_state", "transfer is not ready"}
			}
			return err
		}
		objectKey = transfer.ObjectKey

		payload, err := json.Marshal(notifyPayload{DeviceID: transfer.SenderID, Kind: "transfer.completed", TransferID: id})
		if err != nil {
			return err
		}
		return qtx.NotifyTransferEvent(ctx, string(payload))
	})
	if txErr != nil {
		s.writeTxError(w, txErr)
		return
	}

	if err := s.blob.Delete(r.Context(), objectKey); err != nil {
		s.log.Warn("ack: delete object failed", "error", err, "object_key", objectKey)
	}

	writeJSON(w, http.StatusOK, map[string]string{"status": "completed"})
}

// --- POST /v1/transfers/{id}/decline ---

func (s *Server) handleDeclineTransfer(w http.ResponseWriter, r *http.Request) {
	dev, _ := deviceFromContext(r.Context())
	id, ok := parseTransferID(w, r)
	if !ok {
		return
	}

	var objectKey string
	txErr := s.withTx(r.Context(), func(ctx context.Context, qtx *store.Queries) error {
		row, err := qtx.DeclineTransfer(ctx, store.DeclineTransferParams{ID: id, RecipientID: dev.ID})
		if err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return httpError{http.StatusConflict, "wrong_state", "transfer cannot be declined"}
			}
			return err
		}
		objectKey = row.ObjectKey
		day := dayUTC(row.CreatedAt.Time)

		switch row.OldStatus {
		case statusPendingUpload:
			if err := qtx.RefundReserved(ctx, store.RefundReservedParams{
				DeviceID:      row.SenderID,
				Day:           day,
				ReservedBytes: row.CiphertextSize,
			}); err != nil {
				return err
			}
		case statusReady:
			if err := qtx.RefundCommitted(ctx, store.RefundCommittedParams{
				DeviceID:       row.SenderID,
				Day:            day,
				CommittedBytes: row.CiphertextSize,
			}); err != nil {
				return err
			}
		}

		payload, err := json.Marshal(notifyPayload{DeviceID: row.SenderID, Kind: "transfer.declined", TransferID: id})
		if err != nil {
			return err
		}
		return qtx.NotifyTransferEvent(ctx, string(payload))
	})
	if txErr != nil {
		s.writeTxError(w, txErr)
		return
	}

	if err := s.blob.Delete(r.Context(), objectKey); err != nil {
		s.log.Warn("decline: delete object failed", "error", err, "object_key", objectKey)
	}

	writeJSON(w, http.StatusOK, map[string]string{"status": "declined"})
}
