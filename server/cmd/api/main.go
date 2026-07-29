// Command api runs the transfermeit control-plane HTTP server.
package main

import (
	"context"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/maxmitchell/transfermeit-v2/internal/api"
	"github.com/maxmitchell/transfermeit-v2/internal/blob"
	"github.com/maxmitchell/transfermeit-v2/internal/config"
	"github.com/maxmitchell/transfermeit-v2/internal/realtime"
	"github.com/maxmitchell/transfermeit-v2/internal/store"
	"github.com/maxmitchell/transfermeit-v2/internal/worker"
)

func main() {
	cfg, err := config.Load()
	if err != nil {
		slog.Error("boot: load config failed", "error", err)
		os.Exit(1)
	}

	log := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: cfg.LogLevel}))
	slog.SetDefault(log)

	if err := store.Migrate(cfg.DatabaseURL); err != nil {
		log.Error("boot: migrate failed", "error", err)
		os.Exit(1)
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	pool, err := store.Connect(ctx, cfg.DatabaseURL)
	if err != nil {
		log.Error("boot: connect failed", "error", err)
		os.Exit(1)
	}
	defer pool.Close()

	blobStore := blob.New(blob.Config{
		Endpoint:  cfg.S3Endpoint,
		Region:    cfg.S3Region,
		Bucket:    cfg.S3Bucket,
		AccessKey: cfg.S3AccessKey,
		SecretKey: cfg.S3SecretKey,
		PathStyle: cfg.S3PathStyle,
	})
	if cfg.S3CreateBucket {
		if err := blobStore.EnsureBucket(ctx); err != nil {
			log.Error("boot: ensure bucket failed", "error", err)
			os.Exit(1)
		}
	}

	hub := realtime.NewHub()
	go realtime.RunListener(ctx, cfg.ListenURL(), hub, log)

	q := store.New(pool)
	go worker.RunSweeper(ctx, pool, q, blobStore, cfg.SweepInterval, log)

	srv := api.NewServer(pool, blobStore, hub, cfg, log)
	httpServer := &http.Server{
		Addr:              cfg.Addr,
		Handler:           srv.Routes(),
		ReadHeaderTimeout: 10 * time.Second,
		// Root request contexts in the signal context so long-lived websocket
		// handlers see cancellation and send a clean close frame on shutdown
		// (Shutdown alone never cancels hijacked connections).
		BaseContext: func(net.Listener) context.Context { return ctx },
	}

	log.Info("starting", "addr", cfg.Addr, "bucket", cfg.S3Bucket)

	serveErr := make(chan error, 1)
	go func() {
		if err := httpServer.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			serveErr <- err
			return
		}
		serveErr <- nil
	}()

	select {
	case <-ctx.Done():
	case err := <-serveErr:
		if err != nil {
			log.Error("server failed", "error", err)
			os.Exit(1)
		}
	}

	stop()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := httpServer.Shutdown(shutdownCtx); err != nil {
		log.Error("shutdown: forced close", "error", err)
	}
}
