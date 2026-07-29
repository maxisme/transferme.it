# BUILD PLAN — transfermeit-v2 Go backend

This is the complete, self-contained spec for building the backend in this
repo. Follow it exactly. Where this doc and your own preference disagree, this
doc wins. The product/design rationale lives in
`~/Documents/repos/transfermeit-rewrite-plan.md` and `docs/plan-review.md` —
you do NOT need them to build; everything needed is here.

## What the product is (context only)

Encrypted Mac-to-Mac file transfer. A recipient shows a short code; a sender
types it and sends a file. **The server never touches file bytes** — clients
PUT/GET directly against S3-compatible object storage via presigned URLs. The
server is a thin control plane: devices, codes, transfer state machine,
quotas, realtime notifications. All encryption is client-side; the server
does nothing cryptographic except SHA-256 comparisons.

## Ground rules

- **Simplicity above all.** No extras, no speculative abstraction, no
  backwards-compat shims, no interfaces with one implementation. Plain Go.
- Dependencies: ONLY what is already in `go.mod` (aws-sdk-go-v2 + credentials
  + s3, caarlos0/env/v11, coder/websocket, google/uuid, jackc/pgx/v5,
  pressly/goose/v3, golang.org/x/sync, golang.org/x/time). Plus the stdlib.
  `go mod tidy` will fill in sums/transitive deps — that's fine.
- **Do not edit**: `internal/store/*.go` (generated), `internal/store/queries.sql`,
  `internal/store/migrations/*`, `sqlc.yaml`, `docs/*`, `infra/*`. If a query
  seems missing, work with what exists; note it in your report instead of
  editing.
- Logging: stdlib `log/slog`, JSON handler to stdout.
- Errors to clients: JSON `{"error":"<snake_code>","message":"<human text>"}`
  with the status codes given below. Never leak internal error strings.
- No comments that narrate code. Only comment non-obvious constraints.
- The generated store uses `pgtype.Timestamptz` / `pgtype.Date` for
  timestamps/dates. Construct with `pgtype.Timestamptz{Time: t, Valid: true}`
  and `pgtype.Date{Time: d, Valid: true}`; read with `.Time`.

## What already exists

- `go.mod`, `sqlc.yaml`
- `internal/store/` — goose migration (schema), `queries.sql`, and the
  sqlc-generated `models.go`, `queries.sql.go`, `db.go` (the `DBTX` interface +
  `New(db DBTX) *Queries` + `WithTx`). Read `models.go` and `queries.sql.go`
  before writing handlers — the exact param/row structs are there.
- `infra/` — production Terraform. Ignore it.
- `docs/` — design docs. Ignore.

## Files you will create

```
cmd/api/main.go
internal/config/config.go
internal/store/pg.go            (NEW file — pool + migrate helpers; allowed
                                 because it's not generated)
internal/api/server.go
internal/api/middleware.go
internal/api/handlers.go
internal/api/ws.go
internal/api/ratelimit.go
internal/api/sas.go
internal/blob/blob.go
internal/quota/tiers.go
internal/realtime/hub.go
internal/realtime/listener.go
internal/worker/sweeper.go
scripts/smoke.sh
scripts/wsprobe/main.go
docker-compose.yml
Makefile
.env.example
.gitignore
README.md
```

## Status + kind enums (define once, in `internal/api` or a tiny shared spot)

Transfer status (smallint in DB): 0 pending_upload, 1 ready, 2 completed,
3 declined, 4 expired, 5 failed.
Code kind: 0 rotating, 1 permanent, 2 custom.
Permanent-code sentinel expiry: `time.Date(9999, 1, 1, 0, 0, 0, 0, time.UTC)`.

## internal/config

Struct parsed with `env.Parse` (caarlos0/env/v11):

| Env var | Type | Default | Notes |
|---|---|---|---|
| ADDR | string | `:8080` | |
| DATABASE_URL | string | required | pgx pool |
| LISTEN_DATABASE_URL | string | `""` | if empty, use DATABASE_URL. Dedicated LISTEN conn (unpooled on Neon) |
| S3_ENDPOINT | string | required | e.g. http://localhost:9000 |
| S3_REGION | string | `auto` | |
| S3_BUCKET | string | required | |
| S3_ACCESS_KEY | string | required | |
| S3_SECRET_KEY | string | required | |
| S3_PATH_STYLE | bool | `false` | true for MinIO |
| S3_CREATE_BUCKET | bool | `false` | dev convenience: create bucket at boot, ignore AlreadyOwned errors |
| PRESIGN_TTL | time.Duration | `15m` | |
| TRANSFER_TTL | time.Duration | `24h` | expires_at for new transfers |
| SWEEP_INTERVAL | time.Duration | `30s` | |
| TRUST_PROXY | bool | `false` | trust rightmost X-Forwarded-For hop for rate limiting; only behind our own proxy |
| LOG_LEVEL | slog.Level | `INFO` | slog.Level implements TextUnmarshaler |

## internal/store/pg.go

- `func Connect(ctx context.Context, url string) (*pgxpool.Pool, error)` —
  `pgxpool.New` + `Ping`.
- `func Migrate(url string) error` — open `database/sql` via
  `github.com/jackc/pgx/v5/stdlib` (`sql.Open("pgx", url)`), then goose:
  `goose.SetBaseFS(migrationsFS)`, `goose.SetDialect("postgres")`,
  `goose.Up(db, "migrations")`. Declare `//go:embed migrations/*.sql` here.

## internal/quota/tiers.go

```go
type Limits struct {
    MaxFileBytes  int64
    DailyBytes    int64
    CodeTTL       time.Duration
    PermanentCode bool
    CustomCode    bool
}
func ForBalance(cents int64) Limits
```
- cents < 500: `{2 GiB, 10 GiB, 10m, false, false}`
- 500 ≤ cents < 2000: `{5 GiB, 50 GiB, 30m, true, false}`
- cents ≥ 2000: `{20 GiB, 250 GiB, 60m, true, true}`

No test file — the server has no test files at all; the smoke script is the
verification.

## internal/blob/blob.go

One struct wrapping the S3 client + presigner + bucket name.

Constructor: build `aws.Config` manually (no aws config loader): static
credentials provider, region from config. `s3.NewFromConfig` with options:
`o.BaseEndpoint = &endpoint`, `o.UsePathStyle = cfg.S3PathStyle`, and — this
matters for R2/MinIO — `o.RequestChecksumCalculation =
aws.RequestChecksumCalculationWhenRequired` and
`o.ResponseChecksumValidation = aws.ResponseChecksumValidationWhenRequired`.

Methods (all take ctx):
- `EnsureBucket()` — CreateBucket, swallow "already exists/owned" errors.
  Called at boot only when S3_CREATE_BUCKET.
- `PresignPut(key string, sha256B64 string, ttl time.Duration) (url string, headers map[string]string, err error)`
  — `PresignPutObject` with `ChecksumSHA256: &sha256B64` and
  `s3.WithPresignExpires(ttl)`. Flatten `req.SignedHeader` (http.Header) into
  a plain map (first value), EXCLUDING the `Host` header. The checksum header
  `x-amz-checksum-sha256` must appear in the returned map — the client must
  send it verbatim.
- `PresignGet(key string, ttl) (url string, err error)`
- `Head(key string) (size int64, sha256B64 string, err error)` —
  `HeadObject` with `ChecksumMode: types.ChecksumModeEnabled`. sha256B64 may
  be empty if storage didn't return one.
- `Delete(key string) error` — DeleteObject; treat NoSuchKey/404 as success.

Object keys: `"t/" + transferID.String()`.

## internal/realtime

`hub.go`:
```go
type Event struct {
    Type       string `json:"type"`
    TransferID string `json:"transfer_id"`
}
type Hub struct { /* 32 shards: each {sync.Mutex; map[uuid.UUID]map[chan []byte]struct{}} */ }
func NewHub() *Hub
func (h *Hub) Subscribe(device uuid.UUID) (ch chan []byte, cancel func())  // ch buffered 16
func (h *Hub) Publish(device uuid.UUID, payload []byte)                    // non-blocking send; drop if full
```
Dropping is safe: delivery is at-least-once via `/inbox` reconciliation, the
socket is just a wake-up.

`listener.go`:
```go
func RunListener(ctx context.Context, dsn string, hub *Hub, log *slog.Logger)
```
Loop until ctx done: `pgx.Connect` → `LISTEN transfer_events` →
`WaitForNotification` loop. Each notification payload is JSON
`{"device_id":"...","kind":"...","transfer_id":"..."}` — parse, then
`hub.Publish(deviceID, marshal(Event{Type: kind, TransferID: ...}))`.
On any error: close conn, log at Warn, sleep with backoff (1s doubling to max
30s, reset on success), reconnect, re-LISTEN. Never crash the process.

## NOTIFY convention (server side)

Whenever a handler changes transfer status and must notify a device, it calls
the generated `NotifyTransferEvent(ctx, payload)` **on the same Queries bound
to the open transaction**, payload = the JSON above. Kinds:
`transfer.offered` (to recipient, on complete), `transfer.completed` (to
sender, on ack), `transfer.declined` (to sender, on decline).

## internal/api

### server.go

`Server` struct holding: pool, `*store.Queries` (bound to pool), blob store,
hub, config, logger, two rate limiters. Constructor + `Routes() http.Handler`
using stdlib `http.NewServeMux` with Go 1.22 method patterns:

```
POST /v1/devices
POST /v1/devices/token/rotate
POST /v1/codes
POST /v1/transfers
GET  /v1/transfers/inbox
POST /v1/transfers/{id}/complete
POST /v1/transfers/{id}/accept
POST /v1/transfers/{id}/ack
POST /v1/transfers/{id}/decline
GET  /v1/ws
GET  /healthz
GET  /readyz
```

Everything under /v1 except POST /v1/devices goes through auth middleware.
Wrap the whole mux in one small logging middleware (method, path, status,
duration, device_id if authed — slog).

`/healthz`: 200 "ok". `/readyz`: pool.Ping + blob Head on a key that won't
exist (or S3 HeadBucket call — either fine); 503 JSON error if any fails.

### middleware.go

- `auth`: read `Authorization: Bearer <token>`; token is base64url; hash raw
  bytes with sha256; `DeviceByTokenHash`. Missing/malformed/unknown → 401
  `unauthorized`. On success: put `store.Device` in context, fire
  `TouchDevice` (same request, ignore error), call next.
- helper `clientIP(r, trustProxy)`: when trustProxy, the RIGHTMOST
  `X-Forwarded-For` entry (the hop our own proxy appended — leftmost entries
  are attacker-controlled); otherwise host part of RemoteAddr only.

### ratelimit.go

```go
type keyed struct { mu sync.Mutex; m map[string]*rate.Limiter; limit rate.Limit; burst int }
func newKeyed(perMin int) *keyed          // limit = perMin/60 per second, burst = perMin
func (k *keyed) allow(key string) bool
```
When the map exceeds 4096 entries, drop it and start fresh (crude, fine).
Two instances: `createLimiter` 30/min keyed by client IP (create transfer),
`codeLimiter` 10/min keyed by device ID (issue code). Exceeded → 429
`rate_limited`.

### JSON + binary conventions

All binary values (seal pubkeys, sealed_header, sha256) cross the API as
**standard base64** strings. Auth tokens are **base64url**. IDs are UUID
strings. Timestamps RFC3339.

### handlers.go — the endpoints

Common helpers: `readJSON(w, r, &dst)` (reject >64 KiB body, unknown fields
OK), `writeJSON(w, code, v)`, `writeErr(w, status, code, msg)`.

**POST /v1/devices** (no auth)
Req: `{"seal_pubkey": "<b64>", "platform": "macos", "app_version": "1.0"}`.
Validate: pubkey decodes to exactly 32 bytes; platform/app_version non-empty,
≤64 chars → else 400 `invalid_body`.
Do: 32 random bytes → token; store sha256(raw token bytes); id =
`uuid.Must(uuid.NewV7())`; CreateDevice.
Resp 201: `{"device_id":"...","auth_token":"<b64url>"}` (token shown once).

**POST /v1/devices/token/rotate** (auth)
New 32 random bytes, RotateDeviceToken. Resp 200 `{"auth_token":"<b64url>"}`.

**POST /v1/codes** (auth)
Req: `{"kind":"rotating"|"permanent"|"custom","code":"<only for custom>"}`.
Rate limit per device first (429). Tier = `quota.ForBalance(CreditBalance)`.

Generated codes are **three words** from the embedded `codeWords` list
(`internal/api/codewords.go`, 1296 entries — already in the repo, do not
edit), joined with hyphens, e.g. `acid-baker-cabin` (~31 bits — enough
because a guessed code only lets a stranger *offer* a transfer, and lookups
are rate-limited). Pick each word with crypto/rand using rejection sampling
so the index is unbiased: read a uint16, reject values ≥ 64800 (50×1296),
else mod 1296.

- rotating: 3 words as above; expires = now + tier.CodeTTL; `InsertCode`
  (kind 0); on 0 rows (collision) retry, max 5 attempts then 500 `internal`.
- permanent: requires tier.PermanentCode else 402 `payment_required`; code
  generated same way; expiry = year-9999 sentinel; kind 1.
- custom: requires tier.CustomCode else 402; req.code lowercased must match
  `^[a-z0-9]+(-[a-z0-9]+){1,3}$` with total length 8–32 else 400
  `invalid_code`; expiry sentinel; kind 2; 0 rows → 409 `code_taken`.
Resp 201: `{"code":"acid-baker-cabin","kind":"rotating","expires_at":"..."}`.
Lookup normalisation (create-transfer handler): lowercase + trim the
recipient_code before `LiveCodeOwner`.

**POST /v1/transfers** (auth, sender)
Req: `{"recipient_code":"...","ciphertext_size":123,"ciphertext_sha256":"<b64 of 32 bytes>"}`.
Order of checks:
1. body valid; size > 0; sha256 decodes to 32 bytes → else 400 `invalid_body`.
2. per-IP rate limit → 429 `rate_limited`.
3. Everything below in ONE pgx transaction (`pool.Begin`, `q.WithTx`):
   a. `LiveCodeOwner(code)` — no rows → 404 `unknown_code` (deliberately the
      same error whether the code never existed or expired).
   b. owner == sender → 400 `cannot_send_to_self`.
   c. tier check: size > MaxFileBytes → 413 `file_too_large`.
   d. `ReserveUsage(sender, today-UTC, size)`; if returned
      reserved+committed > tier.DailyBytes → rollback, 429
      `daily_quota_exceeded`.
   e. id = NewV7; `CreateTransfer` (object_key `t/<id>`, expires now+
      TRANSFER_TTL, and `created_at` set explicitly to the SAME timestamp
      used for the reservation day, so commit/refund legs — which derive the
      day from created_at — can never target a different day than the
      reservation). Unique-violation on `transfer_inflight_uniq`
      (pgconn.PgError, Code "23505", ConstraintName check) → 409
      `transfer_in_flight`.
   f. commit.
4. `PresignPut(objectKey, sha256B64, PRESIGN_TTL)`.
5. SAS (see sas.go): words from sender pubkey, recipient pubkey, transfer id.
Resp 201:
```json
{"transfer_id":"...","recipient_seal_pubkey":"<b64>","sas":"amber-vault-tiger-ninth",
 "expires_at":"...",
 "upload":{"url":"https://...","method":"PUT","headers":{"x-amz-checksum-sha256":"..."},
           "expires_at":"..."}}
```

**POST /v1/transfers/{id}/complete** (auth, sender)
Req: `{"sealed_header":"<b64, decoded ≤ 4096 bytes>"}` → else 400.
Parse {id} as UUID (else 404 `not_found`). `TransferByID`; not found or
sender mismatch → 404 `not_found`; status != 0 → 409 `wrong_state`.
`blob.Head(objectKey)`:
- error/missing → 409 `object_missing`.
- size != ciphertext_size, or storage returned a checksum and it !=
  expected → in a tx: `FailTransfer` + `RefundReserved(sender,
  createdDayUTC, size)`, commit; then best-effort `blob.Delete`; 409
  `upload_mismatch`.
- match → tx: `MarkTransferReady` (0 rows → 409 `wrong_state`),
  `CommitUsage(sender, createdDayUTC, size)`,
  `NotifyTransferEvent` to recipient kind `transfer.offered`, commit.
Resp 200 `{"status":"ready"}`.
(`createdDayUTC` = transfer.CreatedAt.Time.UTC() truncated to date — the
reservation lives on the row for the day the transfer was created.)

**GET /v1/transfers/inbox** (auth, recipient)
`Inbox(device)`. Resp 200:
`{"transfers":[{"transfer_id":"...","ciphertext_size":1,"created_at":"...","expires_at":"..."}]}`
(empty array, never null).

**POST /v1/transfers/{id}/accept** (auth, recipient)
`TransferByID`; not found or recipient mismatch → 404; status != 1 → 409
`wrong_state`. PresignGet. SAS recomputed (needs sender pubkey via
`DeviceByID`). Resp 200:
```json
{"sealed_header":"<b64>","ciphertext_sha256":"<b64>","ciphertext_size":1,
 "sas":"...","download":{"url":"...","expires_at":"..."}}
```

**POST /v1/transfers/{id}/ack** (auth, recipient)
Tx: `AckTransfer` (0 rows → 404/409 as above by checking TransferByID first,
or simply 409 `wrong_state` when no row updated), `NotifyTransferEvent` to
sender kind `transfer.completed`, commit. Then best-effort `blob.Delete`
(log on failure — lifecycle rule is the backstop). Resp 200
`{"status":"completed"}`.

**POST /v1/transfers/{id}/decline** (auth, recipient)
Tx: `DeclineTransfer` (no row → 409 `wrong_state`); row.OldStatus==0 →
`RefundReserved`, ==1 → `RefundCommitted` (day from row.CreatedAt UTC);
`NotifyTransferEvent` to sender kind `transfer.declined`; commit. Best-effort
delete object. Resp 200 `{"status":"declined"}`.

### ws.go

**GET /v1/ws** (auth): `websocket.Accept` (coder/websocket,
`InsecureSkipVerify` not needed; set `OriginPatterns: []string{"*"}` since
clients are native apps). `hub.Subscribe(device)`, defer cancel. Two loops:
- reader goroutine: `c.Read(ctx)` until error → cancel context (client
  messages are ignored).
- main loop: select on subscribe channel (→ `c.Write(ctx,
  websocket.MessageText, payload)`), 30s ticker (→ `c.Ping(ctx)` with 10s
  timeout; failure → close), ctx.Done.
Close with StatusNormalClosure on shutdown.

### sas.go (uses codewords.go — no separate wordlist)

```go
func SAS(senderPub, recipientPub []byte, transferID uuid.UUID) string
```
`h = sha256(senderPub || recipientPub || transferID[:])`; four words, each
`codeWords[binary.BigEndian.Uint16(h[2i:2i+2]) % 1296]` for i in 0..3,
joined with hyphens. No test file.

## internal/worker/sweeper.go

```go
func RunSweeper(ctx context.Context, pool *pgxpool.Pool, q *store.Queries, b *blob.Store, interval time.Duration, log *slog.Logger)
```
Ticker loop; each tick:
1. In a tx: `ExpireTransfers(100)`; rows with OldStatus==0 →
   `RefundReserved(sender, createdDayUTC, size)`; OldStatus==1 →
   `RefundCommitted` (an undelivered transfer shouldn't consume quota, same
   rationale as decline). Commit.
2. Outside the tx: delete the expired objects concurrently —
   `errgroup.Group` with `SetLimit(8)`, log failures, never abort the loop.
3. `DeleteExpiredCodes` (ignore count).
Log one Debug line per tick with counts; errors at Warn. Never crash.

## cmd/api/main.go

Order: parse config → slog JSON logger at configured level →
`store.Migrate(DATABASE_URL)` → `store.Connect` → blob (+ EnsureBucket if
flag) → hub → `go RunListener(ctx, listenURL, hub, log)` →
`go RunSweeper(...)` → `http.Server{Handler: s.Routes(),
ReadHeaderTimeout: 10s}` → `ListenAndServe` in goroutine → block on
SIGINT/SIGTERM → cancel background ctx, `srv.Shutdown` with 15s timeout.
Startup log line with addr + bucket. Any fatal boot error: log and exit 1.

## docker-compose.yml (repo root)

podman-compose compatible — no `depends_on: condition`, fully qualified
images:

```yaml
services:
  postgres:
    image: docker.io/library/postgres:17-alpine
    environment: {POSTGRES_USER: tmi, POSTGRES_PASSWORD: tmi, POSTGRES_DB: tmi}
    ports: ["5432:5432"]
    volumes: [pgdata:/var/lib/postgresql/data]
  minio:
    image: docker.io/minio/minio:latest
    command: server /data --console-address ":9001"
    environment: {MINIO_ROOT_USER: minioadmin, MINIO_ROOT_PASSWORD: minioadmin}
    ports: ["9000:9000", "9001:9001"]
    volumes: [miniodata:/data]
volumes: {pgdata: {}, miniodata: {}}
```

## .env.example (matches compose; the Makefile run target sources it)

```
ADDR=:8080
DATABASE_URL=postgres://tmi:tmi@localhost:5432/tmi?sslmode=disable
S3_ENDPOINT=http://localhost:9000
S3_BUCKET=transfers
S3_ACCESS_KEY=minioadmin
S3_SECRET_KEY=minioadmin
S3_PATH_STYLE=true
S3_CREATE_BUCKET=true
```

## Makefile

Targets: `up` (docker compose up -d), `down`, `run` (export $(cat .env.example
| xargs) style env then `go run ./cmd/api`), `test` (`go test ./...`), `vet`,
`generate` (the sqlc go run command), `smoke` (`bash scripts/smoke.sh`),
`tidy`. `.PHONY` everything.

## scripts/smoke.sh

`set -euo pipefail`. Needs curl + jq + openssl (all present). API base
`http://localhost:8080`. Steps, asserting HTTP codes and payloads at each:

1. readyz returns 200.
2. Register recipient (random 32-byte b64 pubkey) → RTOK, RID.
3. Register sender → STOK.
4. Recipient issues rotating code → CODE (assert it matches
   `^[a-z]+-[a-z]+-[a-z]+$`).
5. Start wsprobe in background as recipient: `go run ./scripts/wsprobe`
   (env: WS_URL=ws://localhost:8080/v1/ws, TOKEN=$RTOK), stdout to temp file.
6. Create 1 MiB random file; SIZE; SHA=$(openssl dgst -sha256 -binary f | base64).
7. Sender creates transfer (code, size, sha) → parse transfer_id, upload url +
   headers, sas.
8. **Tamper check**: PUT 16 random bytes to the presigned URL with the same
   headers → expect NON-2xx (storage rejects checksum mismatch). If storage
   returns 2xx, print "WARN checksum not enforced by storage" and continue.
9. PUT the real file with the returned headers (curl `-T` plus each header
   from `.upload.headers`) → expect 200.
10. Sender completes with a random 64-byte b64 sealed_header → 200 "ready".
11. Wait up to 10s for wsprobe output to contain `transfer.offered` → assert.
12. Recipient inbox contains the transfer_id.
13. Accept → download url + sealed_header (assert matches sent) + sas
    (assert equals sender's sas). Download → `cmp` with original file.
14. Ack → 200.
15. GET the download URL again → expect 404 (object deleted).
16. Second create from sender with SAME code, then decline from recipient →
    200 declined (exercises refund path).
17. Print `SMOKE OK`.

## scripts/wsprobe/main.go

Tiny main: env WS_URL + TOKEN; dial with coder/websocket
(`websocket.Dial` with HTTPHeader Authorization Bearer); loop reading
messages, print each as a line to stdout, flush; exit after 60s or on error.
Keep under ~50 lines.

## README.md (root)

Short: what it is (one paragraph), quickstart (`make up && make run`, then
`make smoke`), env var table, API endpoint table (one line each), repo layout,
pointer to `infra/README.md` for production, pointer to `docs/` for design.
State plainly: Swift client, Stripe billing, OTel, and P2P are not in this
repo yet.

## .gitignore

`.env`, `bin/`, `*.test`, `.DS_Store` (infra has its own).

## Acceptance — ALL must pass before you report done

1. `go build ./...`, `go vet ./...` clean.
2. No test files anywhere in the server — the smoke script is the
   verification. Comments only where a constraint is genuinely non-obvious.
3. You do NOT need to run compose/the server/smoke — the orchestrator will.
   But the smoke script must be `bash -n` clean and the compose file valid
   YAML.

Report: files created, any spec ambiguities you hit and what you chose, and
anything you knowingly skipped.
