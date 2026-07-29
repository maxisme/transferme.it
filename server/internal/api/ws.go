package api

import (
	"context"
	"net/http"
	"time"

	"github.com/coder/websocket"
)

const (
	wsPingInterval = 30 * time.Second
	wsPingTimeout  = 10 * time.Second
)

func (s *Server) handleWS(w http.ResponseWriter, r *http.Request) {
	dev, _ := deviceFromContext(r.Context())

	c, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		OriginPatterns: []string{"*"},
	})
	if err != nil {
		return
	}

	ch, cancel := s.hub.Subscribe(dev.ID)
	defer cancel()

	ctx, stop := context.WithCancel(r.Context())
	defer stop()

	go func() {
		for {
			if _, _, err := c.Read(ctx); err != nil {
				stop()
				return
			}
		}
	}()

	ticker := time.NewTicker(wsPingInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			_ = c.Close(websocket.StatusNormalClosure, "")
			return
		case payload := <-ch:
			if err := c.Write(ctx, websocket.MessageText, payload); err != nil {
				_ = c.Close(websocket.StatusNormalClosure, "")
				return
			}
		case <-ticker.C:
			pingCtx, cancelPing := context.WithTimeout(ctx, wsPingTimeout)
			err := c.Ping(pingCtx)
			cancelPing()
			if err != nil {
				_ = c.Close(websocket.StatusNormalClosure, "")
				return
			}
		}
	}
}
