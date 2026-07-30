package worker

import (
	"context"
	"log/slog"
	"time"

	"github.com/jackc/pgx/v5/pgtype"
	"github.com/jackc/pgx/v5/pgxpool"
	"golang.org/x/sync/errgroup"

	"github.com/maxmitchell/transfermeit-v2/internal/blob"
	"github.com/maxmitchell/transfermeit-v2/internal/store"
)

// RunSweeper never returns on a failed tick; it just logs and continues.
func RunSweeper(ctx context.Context, pool *pgxpool.Pool, q *store.Queries, b *blob.Store, interval time.Duration, log *slog.Logger) {
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			sweep(ctx, pool, q, b, log)
		}
	}
}

const (
	expireBatchSize     = 100
	expireBatchesPerRun = 10
)

func sweep(ctx context.Context, pool *pgxpool.Pool, q *store.Queries, b *blob.Store, log *slog.Logger) {
	totalExpired := 0
	for i := 0; i < expireBatchesPerRun; i++ {
		expired, err := expireAndRefund(ctx, pool, q, log)
		if err != nil {
			log.Warn("sweeper: expire tick failed", "error", err)
			break
		}
		totalExpired += len(expired)

		if len(expired) > 0 {
			g := &errgroup.Group{}
			g.SetLimit(8)
			for _, row := range expired {
				row := row
				g.Go(func() error {
					if err := b.Delete(ctx, row.ObjectKey); err != nil {
						log.Warn("sweeper: delete object failed", "error", err, "object_key", row.ObjectKey)
					}
					return nil
				})
			}
			_ = g.Wait()
		}

		if len(expired) < expireBatchSize {
			break
		}
		if i == expireBatchesPerRun-1 {
			log.Warn("sweeper: expiry backlog, batch still full at cap", "expired", totalExpired)
		}
	}

	deletedCodes, err := q.DeleteExpiredCodes(ctx)
	if err != nil {
		log.Warn("sweeper: delete expired codes failed", "error", err)
		deletedCodes = 0
	}

	deletedTransfers, err := q.DeleteOldTransfers(ctx)
	if err != nil {
		log.Warn("sweeper: delete old transfers failed", "error", err)
		deletedTransfers = 0
	}

	deletedUsage, err := q.DeleteOldUsage(ctx)
	if err != nil {
		log.Warn("sweeper: delete old usage failed", "error", err)
		deletedUsage = 0
	}

	log.Debug("sweeper tick", "expired_transfers", totalExpired, "deleted_codes", deletedCodes,
		"deleted_transfers", deletedTransfers, "deleted_usage", deletedUsage)
}

func expireAndRefund(ctx context.Context, pool *pgxpool.Pool, q *store.Queries, log *slog.Logger) ([]store.ExpireTransfersRow, error) {
	tx, err := pool.Begin(ctx)
	if err != nil {
		return nil, err
	}
	committed := false
	defer func() {
		if !committed {
			tx.Rollback(ctx)
		}
	}()

	qtx := q.WithTx(tx)
	expired, err := qtx.ExpireTransfers(ctx, expireBatchSize)
	if err != nil {
		return nil, err
	}

	for _, row := range expired {
		// Pending uploads refund their reservation; ready-but-never-collected
		// transfers refund the committed bytes (same rationale as decline —
		// the sender shouldn't pay for an undelivered transfer).
		var err error
		switch row.OldStatus {
		case 0:
			err = qtx.RefundReserved(ctx, store.RefundReservedParams{
				DeviceID:      row.SenderID,
				Day:           dayUTC(row.CreatedAt.Time),
				ReservedBytes: row.CiphertextSize,
			})
		case 1:
			err = qtx.RefundCommitted(ctx, store.RefundCommittedParams{
				DeviceID:       row.SenderID,
				Day:            dayUTC(row.CreatedAt.Time),
				CommittedBytes: row.CiphertextSize,
			})
		}
		if err != nil {
			log.Warn("sweeper: refund failed", "error", err, "transfer_id", row.VictimID)
		}
	}

	if err := tx.Commit(ctx); err != nil {
		return nil, err
	}
	committed = true
	return expired, nil
}

func dayUTC(t time.Time) pgtype.Date {
	u := t.UTC()
	return pgtype.Date{Time: time.Date(u.Year(), u.Month(), u.Day(), 0, 0, 0, 0, time.UTC), Valid: true}
}
