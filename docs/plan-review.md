# Plan review — transfermeit-rewrite-plan.md

Reviewed 2026-07-29, before implementation. Verdict up front: **the plan is
sound and most of it should be built exactly as written.** The architecture
calls (presigned direct-to-storage, stateless control plane, the transfer table
as the queue, LISTEN/NOTIFY instead of Redis, HPKE Mac→Mac so the server does
no asymmetric crypto, SAS + key pinning, "race don't sequence" for P2P) are all
correct and none of them were re-litigated.

What follows is what the review *changed* or flagged. Items 1–3 alter the
protocol/schema and are reflected in the implementation in this repo.

---

## 1. MUST FIX — the checksum has to exist before the presigned URL does

§3.3 is internally inconsistent:

- Step 2 says the presigned PUT includes `x-amz-checksum-sha256` **in the
  signed headers** so storage rejects a corrupt body.
- But `ciphertext_sha256` is only sent to the server in step 3 (`/complete`) —
  *after* the URL was issued. You cannot sign a header whose value you don't
  know yet.

Same problem with `ciphertext_size` in step 1: with adaptive compression the
client cannot know the ciphertext size before compressing.

**Fix (implemented):** reorder the client flow. Body encryption needs nothing
from the server — the file key is random; only the *header seal* needs the
recipient's public key. So:

1. Client compresses + encrypts to a temp file, computing exact size + SHA-256.
2. `POST /v1/transfers` now carries `ciphertext_size` **and**
   `ciphertext_sha256`. Server presigns with the checksum bound into the URL.
3. Client HPKE-seals the header with the pubkey from the response, uploads,
   then `/complete` carries only `sealed_header`.

Strictly better: earlier validation, checksum enforced by storage as intended,
and one less thing the client can lie about at complete time.

## 2. MUST FIX — the "no in-flight duplicate" check is racy

"no in-flight transfer already sender→recipient" as a SELECT inside the create
transaction races: two concurrent creates both see none, both insert. Read
Committed won't save you and nothing in the plan serialises it.

**Fix (implemented):** enforce it declaratively —

```sql
create unique index transfer_inflight_uniq
  on transfer (sender_id, recipient_id) where status in (0, 1);
```

and map the unique violation to `409 transfer_in_flight`. One round trip, no
race, matches the plan's own philosophy (it already does exactly this for code
uniqueness).

## 3. MUST FIX — expiry must refund the reservation

The plan refunds reserved bandwidth on `decline`, but says nothing about
transfers that die in `pending_upload` (client crashed, never uploaded). Their
reservation would leak until midnight, silently eating the sender's daily
quota.

**Fix (implemented):** the sweeper's expiry batch refunds `reserved_bytes` for
rows it expires out of status 0. Related subtlety: a `decline` *after* `ready`
must refund **committed** bytes (complete already moved reserved→committed),
not reserved. Both paths implemented; quota now has the invariant
`reserved += on create; reserved→committed on complete; the leftover leg is
always refunded exactly once`.

## 4. Neon reality check (you asked for Neon IaC — these bite)

- **LISTEN/NOTIFY does not work through Neon's pooled connection string.**
  The pooler is PgBouncer in transaction mode; `LISTEN` is silently useless
  there. The dedicated realtime connection **must** use the direct/unpooled
  host. The Terraform outputs both strings and the app takes an optional
  separate `LISTEN_DATABASE_URL` for exactly this.
- **Autosuspend will kill the LISTEN connection.** Neon scale-to-zero drops
  idle connections; a LISTEN connection that receives nothing overnight *is*
  idle from Neon's point of view. The listener therefore reconnects with
  backoff and re-LISTENs forever, and correctness never depends on it — the
  plan's own `/inbox` reconciliation covers gaps (this is why "the table is
  the queue" was the right call). For production, consider disabling
  scale-to-zero; otherwise expect realtime gaps of a few seconds after idle.
- Neon supports Postgres 17 today; the plan's PG17 fallback (UUIDv7 generated
  in Go) is the path taken. Nothing needed PG18.

## 5. AWS SDK v2 will corrupt your R2/MinIO compat unless told not to

Since early 2025 `aws-sdk-go-v2` computes and sends CRC32 request checksums
**by default**, which many S3-compatible stores (R2 included, historically)
reject or mishandle. The client must be configured with
`RequestChecksumCalculation / ResponseChecksumValidation = WhenRequired`.
Implemented. Also: verify during the staging soak (plan §Phase 11) that R2
actually stores and returns `x-amz-checksum-sha256` on HEAD — MinIO does; R2's
checksum support has had gaps. If it ever doesn't, the fallback is verifying
size only and letting the AEAD catch corruption at decrypt (which it does by
construction), losing only the pre-download integrity signal.

Empirical result from the local run: the SDK presigner binds the checksum
into the signed **query string**, and MinIO accepts a body that doesn't
match it — so locally the fallback path (size check at complete + AEAD at
decrypt) is what's actually protecting integrity. The smoke test prints a
WARN for this rather than failing. Verify R2's behaviour during the staging
soak.

## 6. Presigned PUT cannot cap the upload size — know the residual risk

S3-style presigned **PUT** cannot enforce `Content-Length` (only presigned
POST policies can, which R2 has limited support for). A malicious sender can
reserve 1 MB and upload 50 GB. Mitigations (implemented): short presign TTL,
`/complete` HEADs and rejects size/checksum mismatch (transfer → failed,
object deleted), and the bucket lifecycle rule deletes anything the app
misses. Residual: an attacker gets free *temporary* junk storage, bounded by
the lifecycle TTL. Acceptable for v1; revisit if abused.

## 7. `expires_at = 'infinity'` fights the Go stack — use a sentinel

Postgres `'infinity'` is real, but pgx cannot scan it into `time.Time` (it
errors or needs `pgtype` infinity modifiers everywhere), and every consumer
grows a special case. Implemented instead: permanent codes get
`9999-01-01T00:00:00Z`. Identical semantics for indexes and `expires_at >
now()` checks, zero special-casing.

## 8. Smaller flags (no schema impact)

- **40-bit codes are only safe with the rate limits actually in place.** Also
  rate-limit code *issuance* per device, not just lookup per IP — otherwise a
  device can spin the namespace. Both limiters implemented. Note in-process
  `x/time/rate` limits are per-replica; fine on the plan's single box, weaker
  by N if you scale out (plan already accepts this trade).
- **Decline/ack notifications:** plan §3.4 notifies the sender on ack and
  decline — make sure those are *also* `pg_notify` in-transaction like
  `ready` is (implemented; kinds `transfer.completed`, `transfer.declined`).
- **UUIDv7 ids leak creation time.** Harmless here (ids are never public
  beyond the two parties), just don't put them in URLs you later make public.
- **Custom codes (Phase 10) need a policy**: min length, reserved words,
  profanity list — otherwise paid users can squat plausible codes ("AIRDROP").
  Not in the plan; add to Phase 10.
- **Cloudflare DNS for the API should be `proxied = false`** if Caddy on the
  Hetzner box does its own Let's Encrypt TLS (implemented in IaC). Proxying
  would break the ACME HTTP challenge and adds nothing — file bytes never
  touch this host anyway.
- Plan says Go 1.25+; this machine has 1.24 — nothing 1.25-specific is
  actually required; `go.mod` targets 1.24.

## 9. Claims verified during implementation

- "The Go server needs no asymmetric crypto at all" — **true**; the server
  imports `crypto/sha256` and nothing else cryptographic.
- NOTIFY-in-the-same-transaction gives at-least-once with no lost wakeups —
  true, and pairs with idempotent client pulls.
- One row per device/day with `ON CONFLICT DO UPDATE` — implemented as
  specced; O(1) and contention-free enough at the stated load target.

## 10. Scope this repo delivers now vs. defers

Implemented: schema + migrations, devices/codes/quotas/tiers, full transfer
state machine, presigned blob flow, websocket hub + LISTEN/NOTIFY bridge,
`/inbox`, expiry sweeper with object cleanup, rate limits, graceful shutdown,
docker-compose local stack (Postgres 17 + MinIO), smoke test, Terraform for
Hetzner + Cloudflare R2 + Neon.

Deferred (consciously): OpenTelemetry wiring (slog only for now), Stripe
billing (Phase 10 — `credit_ledger` and tier resolution exist and are ready
for it), the Swift client (Phases 7–9), P2P (see decision below), and
Sparkle/notarisation (Phase 11).

## 10.5 Post-build Fable review (2026-07-30) — findings, all fixed

A full-repo review after the build found and fixed: (HIGH) the
complete-mismatch path refunded the reservation without checking that it
actually won the pending→failed transition, so a concurrent
complete/decline/expiry could double-refund and silently eat a *different*
in-flight transfer's reservation — refund now gated on rows-affected;
(MED) the reservation day came from the app clock while commit/refund days
came from the DB's `created_at`, leaking a reservation if create straddled
UTC midnight — `created_at` is now set explicitly from the same timestamp;
(MED) the per-IP rate limiter trusted the leftmost `X-Forwarded-For` entry,
which the caller controls — now rightmost-hop-only and only when
`TRUST_PROXY` is set (prod sets it; local default off); (LOW) websockets now
receive a clean close frame on shutdown via `Server.BaseContext`; (LOW)
ready-but-never-collected transfers that expire now refund their committed
bytes, matching decline. Crypto/wire format, state-machine authz,
client/server JSON contract, Swift concurrency, and infra wiring were
checked and clean.

## 11. Decisions taken during this build (2026-07-29)

- **This is a brand-new product — there is no cutover.** Plan §9 (credit
  migration from the old app) is void; nothing migrates.
- **Codes are words now, not character strings.** Generated codes are three
  hyphen-joined words from the embedded EFF short wordlist (1296 words),
  e.g. `acid-baker-cabin` (~31 bits vs the plan's 40). Rationale: a guessed
  code only lets a stranger *offer* a transfer (recipient must accept), and
  lookups are rate-limited — so we trade ~9 bits for codes humans can say
  aloud. Custom paid codes are free-form slugs (8–32 chars). The SAS shares
  the same wordlist.
- **Client scope additions for Phase 9** (asked for 2026-07-29): (a) drag a
  file onto the menu bar icon — already plan §6.4; needs a small AppKit shim
  on the status item since `MenuBarExtra` doesn't accept drops on the icon
  natively; (b) **Finder right-click → Share** — new: ship a macOS Share
  Extension target that accepts file URLs and hands them to the app.
- **§12 tier 2 (internet direct) is dropped.** v1 transports are same-network
  (Bonjour/`NWConnection`) and relay only. Consequences: no QUIC hole punch,
  no STUN responder, no ICE-style candidate signalling over the websocket —
  the server needs **zero** P2P support, and plan phases 8.2–8.4 collapse to
  just 8.1 (LAN transport) + the existing transport race against relay. The
  sealed byte format stays identical on both paths, so this decision is
  reversible later without protocol changes.
