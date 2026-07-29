// Package config loads the server configuration from the environment.
package config

import (
	"log/slog"
	"time"

	"github.com/caarlos0/env/v11"
)

type Config struct {
	Addr string `env:"ADDR" envDefault:":8080"`

	DatabaseURL       string `env:"DATABASE_URL,required"`
	ListenDatabaseURL string `env:"LISTEN_DATABASE_URL" envDefault:""`

	S3Endpoint     string `env:"S3_ENDPOINT,required"`
	S3Region       string `env:"S3_REGION" envDefault:"auto"`
	S3Bucket       string `env:"S3_BUCKET,required"`
	S3AccessKey    string `env:"S3_ACCESS_KEY,required"`
	S3SecretKey    string `env:"S3_SECRET_KEY,required"`
	S3PathStyle    bool   `env:"S3_PATH_STYLE" envDefault:"false"`
	S3CreateBucket bool   `env:"S3_CREATE_BUCKET" envDefault:"false"`

	PresignTTL    time.Duration `env:"PRESIGN_TTL" envDefault:"15m"`
	TransferTTL   time.Duration `env:"TRANSFER_TTL" envDefault:"24h"`
	SweepInterval time.Duration `env:"SWEEP_INTERVAL" envDefault:"30s"`

	// Trust X-Forwarded-For (rightmost hop) for rate limiting. Only set true
	// when a reverse proxy we control terminates every request path.
	TrustProxy bool `env:"TRUST_PROXY" envDefault:"false"`

	LogLevel slog.Level `env:"LOG_LEVEL" envDefault:"INFO"`
}

func Load() (Config, error) {
	var cfg Config
	if err := env.Parse(&cfg); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

// Falls back to DatabaseURL: Neon's pooled connection doesn't support LISTEN.
func (c Config) ListenURL() string {
	if c.ListenDatabaseURL == "" {
		return c.DatabaseURL
	}
	return c.ListenDatabaseURL
}
