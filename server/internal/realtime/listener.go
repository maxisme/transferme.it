package realtime

import (
	"context"
	"encoding/json"
	"log/slog"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
)

const (
	initialBackoff = time.Second
	maxBackoff     = 30 * time.Second
)

// RunListener blocks until ctx is done; it never returns on connection
// failure, only retries with backoff, so it must be run in a goroutine.
func RunListener(ctx context.Context, dsn string, hub *Hub, log *slog.Logger) {
	backoff := initialBackoff

	for ctx.Err() == nil {
		conn, err := pgx.Connect(ctx, dsn)
		if err != nil {
			log.Warn("realtime: connect failed", "error", err)
			if !sleepBackoff(ctx, &backoff) {
				return
			}
			continue
		}

		if _, err := conn.Exec(ctx, "LISTEN transfer_events"); err != nil {
			log.Warn("realtime: listen failed", "error", err)
			conn.Close(ctx)
			if !sleepBackoff(ctx, &backoff) {
				return
			}
			continue
		}

		backoff = initialBackoff

		for {
			n, err := conn.WaitForNotification(ctx)
			if err != nil {
				if ctx.Err() == nil {
					log.Warn("realtime: wait for notification failed", "error", err)
				}
				break
			}
			publishNotification(n, hub, log)
		}
		conn.Close(ctx)

		if !sleepBackoff(ctx, &backoff) {
			return
		}
	}
}

func sleepBackoff(ctx context.Context, backoff *time.Duration) bool {
	select {
	case <-ctx.Done():
		return false
	case <-time.After(*backoff):
	}
	*backoff *= 2
	if *backoff > maxBackoff {
		*backoff = maxBackoff
	}
	return true
}

func publishNotification(n *pgconn.Notification, hub *Hub, log *slog.Logger) {
	var payload struct {
		DeviceID   uuid.UUID `json:"device_id"`
		Kind       string    `json:"kind"`
		TransferID string    `json:"transfer_id"`
	}
	if err := json.Unmarshal([]byte(n.Payload), &payload); err != nil {
		log.Warn("realtime: malformed notification payload", "error", err)
		return
	}

	data, err := json.Marshal(Event{Type: payload.Kind, TransferID: payload.TransferID})
	if err != nil {
		log.Warn("realtime: marshal event failed", "error", err)
		return
	}
	hub.Publish(payload.DeviceID, data)
}
