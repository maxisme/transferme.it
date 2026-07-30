// Package api implements the HTTP and WebSocket control plane.
package api

import (
	"context"
	"log/slog"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/maxmitchell/transfermeit-v2/internal/blob"
	"github.com/maxmitchell/transfermeit-v2/internal/config"
	"github.com/maxmitchell/transfermeit-v2/internal/realtime"
	"github.com/maxmitchell/transfermeit-v2/internal/store"
)

type Server struct {
	pool *pgxpool.Pool
	q    *store.Queries
	blob *blob.Store
	hub  *realtime.Hub
	cfg  config.Config
	log  *slog.Logger

	createLimiter *keyed
	codeLimiter   *keyed
}

// Callers own the lifetime of pool and blobStore.
func NewServer(pool *pgxpool.Pool, blobStore *blob.Store, hub *realtime.Hub, cfg config.Config, log *slog.Logger) *Server {
	return &Server{
		pool:          pool,
		q:             store.New(pool),
		blob:          blobStore,
		hub:           hub,
		cfg:           cfg,
		log:           log,
		createLimiter: newKeyed(30),
		codeLimiter:   newKeyed(10),
	}
}

// Every /v1 endpoint requires auth except device registration.
func (s *Server) Routes() http.Handler {
	mux := http.NewServeMux()

	mux.HandleFunc("POST /v1/devices", s.handleCreateDevice)
	mux.Handle("POST /v1/devices/token/rotate", s.auth(http.HandlerFunc(s.handleRotateToken)))
	mux.Handle("POST /v1/codes", s.auth(http.HandlerFunc(s.handleCreateCode)))
	mux.Handle("POST /v1/transfers", s.auth(http.HandlerFunc(s.handleCreateTransfer)))
	mux.Handle("GET /v1/transfers/inbox", s.auth(http.HandlerFunc(s.handleInbox)))
	mux.Handle("POST /v1/transfers/{id}/complete", s.auth(http.HandlerFunc(s.handleCompleteTransfer)))
	mux.Handle("POST /v1/transfers/{id}/cancel", s.auth(http.HandlerFunc(s.handleCancelTransfer)))
	mux.Handle("POST /v1/transfers/{id}/accept", s.auth(http.HandlerFunc(s.handleAcceptTransfer)))
	mux.Handle("POST /v1/transfers/{id}/ack", s.auth(http.HandlerFunc(s.handleAckTransfer)))
	mux.Handle("POST /v1/transfers/{id}/decline", s.auth(http.HandlerFunc(s.handleDeclineTransfer)))
	mux.Handle("GET /v1/ws", s.auth(http.HandlerFunc(s.handleWS)))

	mux.HandleFunc("GET /healthz", s.handleHealthz)
	mux.HandleFunc("GET /readyz", s.handleReadyz)

	return s.logging(mux)
}

func (s *Server) handleHealthz(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte("ok"))
}

func (s *Server) handleReadyz(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()

	if err := s.pool.Ping(ctx); err != nil {
		writeErr(w, http.StatusServiceUnavailable, "not_ready", "database unavailable")
		return
	}
	if _, _, err := s.blob.Head(ctx, "readyz-probe-nonexistent"); err != nil && !blob.IsNotFound(err) {
		writeErr(w, http.StatusServiceUnavailable, "not_ready", "storage unavailable")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

// --- request-scoped context plumbing ---

type ctxKey int

const (
	deviceCtxKey ctxKey = iota
	holderCtxKey
)

// deviceHolder lets the logging middleware learn which device authenticated
// a request even though auth runs on an inner, rewrapped *http.Request.
type deviceHolder struct {
	device *store.Device
}

func deviceFromContext(ctx context.Context) (store.Device, bool) {
	dev, ok := ctx.Value(deviceCtxKey).(store.Device)
	return dev, ok
}

// --- logging middleware ---

type statusWriter struct {
	http.ResponseWriter
	status int
}

func (w *statusWriter) WriteHeader(code int) {
	w.status = code
	w.ResponseWriter.WriteHeader(code)
}

// Unwrap lets http.ResponseController reach the underlying ResponseWriter's
// Hijacker/Flusher, which the WebSocket upgrade needs.
func (w *statusWriter) Unwrap() http.ResponseWriter {
	return w.ResponseWriter
}

func (s *Server) logging(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		holder := &deviceHolder{}
		ctx := context.WithValue(r.Context(), holderCtxKey, holder)
		sw := &statusWriter{ResponseWriter: w, status: http.StatusOK}

		next.ServeHTTP(sw, r.WithContext(ctx))

		attrs := []any{
			"method", r.Method,
			"path", r.URL.Path,
			"status", sw.status,
			"duration_ms", time.Since(start).Milliseconds(),
		}
		if holder.device != nil {
			attrs = append(attrs, "device_id", holder.device.ID.String())
		}
		s.log.Info("request", attrs...)
	})
}
