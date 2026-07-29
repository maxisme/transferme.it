package api

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"net"
	"net/http"
	"strings"
)

func (s *Server) auth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		const prefix = "Bearer "
		authz := r.Header.Get("Authorization")
		if !strings.HasPrefix(authz, prefix) {
			writeErr(w, http.StatusUnauthorized, "unauthorized", "missing bearer token")
			return
		}

		raw, err := base64.RawURLEncoding.DecodeString(strings.TrimPrefix(authz, prefix))
		if err != nil || len(raw) == 0 {
			writeErr(w, http.StatusUnauthorized, "unauthorized", "malformed token")
			return
		}

		sum := sha256.Sum256(raw)
		dev, err := s.q.DeviceByTokenHash(r.Context(), sum[:])
		if err != nil {
			writeErr(w, http.StatusUnauthorized, "unauthorized", "unknown token")
			return
		}

		if h, ok := r.Context().Value(holderCtxKey).(*deviceHolder); ok {
			h.device = &dev
		}
		_ = s.q.TouchDevice(r.Context(), dev.ID)

		ctx := context.WithValue(r.Context(), deviceCtxKey, dev)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

// clientIP trusts X-Forwarded-For only when the deployment says a reverse
// proxy is in front (TRUST_PROXY), and then only the RIGHTMOST entry — the
// one appended by our own proxy. Leftmost entries are attacker-controlled,
// which would let a caller mint a fresh rate-limit bucket per request.
func clientIP(r *http.Request, trustProxy bool) string {
	if trustProxy {
		if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
			parts := strings.Split(xff, ",")
			return strings.TrimSpace(parts[len(parts)-1])
		}
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}
