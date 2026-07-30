# transfermeit-v2

Encrypted Mac-to-Mac file transfer. A recipient shows a short code; a
sender types it and sends a file. The server never touches file bytes —
clients PUT/GET directly against S3-compatible object storage via
presigned URLs. This repo is the control plane: devices, codes, the
transfer state machine, quotas, and realtime notifications. All
encryption is client-side; the server does nothing cryptographic except
SHA-256 comparisons.

## Quickstart

```
cp .env.example .env   # edit if you need different values
make up                # postgres + minio via docker/podman compose
make run                # runs migrations, then starts the API on :8080
make smoke              # end-to-end smoke test against the running API
```

## Environment variables

| Var | Default | Notes |
|---|---|---|
| `ADDR` | `:8080` | |
| `DATABASE_URL` | required | pgx pool |
| `LISTEN_DATABASE_URL` | `""` | falls back to `DATABASE_URL`; use a dedicated unpooled connection on Neon |
| `S3_ENDPOINT` | required | e.g. `http://localhost:9000` |
| `S3_REGION` | `auto` | |
| `S3_BUCKET` | required | |
| `S3_ACCESS_KEY` | required | |
| `S3_SECRET_KEY` | required | |
| `S3_PATH_STYLE` | `false` | `true` for MinIO |
| `S3_CREATE_BUCKET` | `false` | dev convenience: create the bucket at boot |
| `PRESIGN_TTL` | `15m` | |
| `TRANSFER_TTL` | `24h` | |
| `SWEEP_INTERVAL` | `30s` | |
| `LOG_LEVEL` | `INFO` | |

## API

| Endpoint | Auth | Purpose |
|---|---|---|
| `POST /v1/devices` | none | register a device, get an auth token |
| `POST /v1/devices/token/rotate` | device | rotate the auth token |
| `POST /v1/codes` | device | issue a rotating/permanent/custom recipient code |
| `POST /v1/transfers` | device (sender) | start a transfer, get a presigned upload |
| `GET /v1/transfers/inbox` | device (recipient) | list transfers ready to accept |
| `POST /v1/transfers/{id}/complete` | device (sender) | confirm upload, mark ready |
| `POST /v1/transfers/{id}/accept` | device (recipient) | get a presigned download |
| `POST /v1/transfers/{id}/ack` | device (recipient) | confirm download, complete |
| `POST /v1/transfers/{id}/decline` | device (recipient) | decline, refund quota |
| `GET /v1/ws` | device | realtime notifications over WebSocket |
| `GET /healthz` | none | liveness |
| `GET /readyz` | none | readiness (DB + storage) |

## Mac app

`make client-app` builds the release binary, assembles
`client/build/Transfer Me It.app`, and codesigns it with the hardened
runtime. It signs with the local Apple Development identity by default;
for a notarizable direct-download build, set `SIGN_IDENTITY` to the
Developer ID Application identity — that env var is the only change
needed. Signing locally keeps the code identity stable across rebuilds,
so Keychain items survive.

## Repo layout

- `cmd/api` — server entrypoint
- `internal/api` — HTTP/WebSocket handlers, middleware, routing
- `internal/store` — generated sqlc queries/models + migrations + pool/migrate helpers
- `internal/blob` — S3-compatible object storage client
- `internal/quota` — credit-balance-to-limits mapping
- `internal/realtime` — WebSocket fan-out hub + Postgres LISTEN/NOTIFY bridge
- `internal/worker` — background sweeper for expired transfers/codes
- `scripts` — smoke test and its WebSocket probe helper

See `infra/README.md` for production infrastructure and `docs/` for
design docs. Not in this repo yet: the Swift client, Stripe billing,
OpenTelemetry, and peer-to-peer transfer.
