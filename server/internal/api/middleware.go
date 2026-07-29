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

func clientIP(r *http.Request) string {
	if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
		if i := strings.IndexByte(xff, ','); i >= 0 {
			return strings.TrimSpace(xff[:i])
		}
		return strings.TrimSpace(xff)
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}
