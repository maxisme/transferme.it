# Transfer Me It — production infrastructure

Terraform/OpenTofu configuration for the production environment. **Local dev
needs none of this** — use the docker-compose setup in the repo root instead.

## What this provisions

| Module | Provider | Resources |
| --- | --- | --- |
| `modules/hetzner` | `hetznercloud/hcloud` | One small server (default `cax11`/ARM in `fsn1`, Debian 12), SSH key, firewall (22 restricted / 80 / 443 / UDP 3478 for future STUN). Cloud-init installs Docker Engine + compose plugin from Docker's apt repo and starts an `api` + `caddy` compose stack under `/opt/transfermeit`. Caddy auto-provisions Let's Encrypt TLS for the API domain. |
| `modules/cloudflare` | `cloudflare/cloudflare` v5 | R2 bucket for transfer objects, R2 lifecycle rules (abort multipart uploads after 1 day, delete objects after `object_ttl_days`, default 2 — safety net only; the app deletes on ack), unproxied A record `api.<zone>` → Hetzner IP. |
| `modules/neon` | `kislerdm/neon` | Neon Postgres project (pg 17, default `aws-eu-central-1`) with a `main` branch, `transfermeit` database and role. |

Data flow between modules (wired in `envs/prod/main.tf`): Neon connection
strings and the R2 bucket/credentials feed the Hetzner box's `.env`; the
Hetzner IP feeds the Cloudflare DNS record.

## ⚠️ LISTEN/NOTIFY needs the unpooled connection

The Neon module outputs **two** connection strings:

- `connection_uri_pooled` → `DATABASE_URL` — goes through PgBouncer in
  transaction pooling mode. Use for ordinary query traffic.
- `connection_uri_direct` → `DATABASE_URL_DIRECT` — the direct, unpooled
  host. **The app's LISTEN/NOTIFY realtime connection MUST use this one.**
  PgBouncer transaction pooling does not support LISTEN/NOTIFY —
  notifications land on whichever backend the pooler picked and are silently
  lost. The query pool can use either; realtime cannot.

## Required credentials

| Variable | Where to get it |
| --- | --- |
| `hcloud_token` | Hetzner Cloud Console → your project → Security → API tokens → Generate (read/write). |
| `cloudflare_api_token` | Cloudflare dashboard → My Profile → API Tokens → Create. Needs `Zone / DNS / Edit` on the zone and `Account / Workers R2 Storage / Edit`. |
| `cloudflare_account_id` | Cloudflare dashboard → any zone → Overview, right-hand column (or the URL). |
| `cloudflare_zone_id` | Same place, for the zone the API subdomain lives in. |
| `neon_api_key` | console.neon.tech → Account settings → API keys. |
| `r2_access_key_id` / `r2_secret_access_key` | **Manual step — see below.** |
| `ssh_public_key` | Contents of your public key, e.g. `cat ~/.ssh/id_ed25519.pub`. |

## ⚠️ R2 S3 access keys are a manual step

The Cloudflare Terraform provider **cannot create R2 S3 access keys**. Before
the first apply, create them by hand: Cloudflare dashboard → **R2 → Manage R2
API Tokens → Create API Token** (Object Read & Write, scoped to the bucket
once it exists — or account-wide for bootstrap). Copy the *S3 access key ID*
and *secret access key* into `terraform.tfvars`. They flow into the server's
`.env` as `S3_ACCESS_KEY_ID` / `S3_SECRET_ACCESS_KEY`.

## Apply

```sh
cd infra/envs/prod
cp terraform.tfvars.example terraform.tfvars   # fill in real values; never commit it
tofu init          # or: terraform init
tofu plan
tofu apply
```

One apply provisions everything; ordering is resolved automatically
(bucket/Neon project → server → DNS record). After apply, give cloud-init a
few minutes on first boot to install Docker and start the stack, then check
`https://<api_domain>/`.

Notes:

- **State is local** (`backend "local"` in `envs/prod/versions.tf`). Swap to a
  remote backend before a second operator or CI touches this — the state file
  contains secrets (connection strings).
- **App deploys are not Terraform's job.** cloud-init runs on first boot only
  and the server ignores later `user_data` changes (`ignore_changes`). Ship a
  new image by updating the image tag on the box and re-running
  `docker compose up -d` (manually or via CI over SSH).
- The DNS record is deliberately **unproxied** (grey cloud): Caddy on the box
  terminates TLS with its own Let's Encrypt certificate; proxying through
  Cloudflare would break issuance.
- `ssh_allowed_cidrs` defaults to wide open — tighten it to your own IP(s) in
  `terraform.tfvars`.

## Provider choice notes

- **Neon:** uses the community provider `kislerdm/neon` (v0.14.x), which is
  the one Neon's own docs endorse. There is **no** official `neondatabase`
  provider on the public Terraform registry (verified at time of writing).
- **Cloudflare:** provider v5 resource names (`cloudflare_dns_record`,
  `cloudflare_r2_bucket`, `cloudflare_r2_bucket_lifecycle`). The lifecycle
  resource validated fine, so the expiry rules are managed in Terraform — no
  manual lifecycle setup needed.

## Validation status

`tofu init -backend=false && tofu validate` passes in `envs/prod` with
OpenTofu v1.12.5 (hcloud 1.68.0, cloudflare 5.22.0, kislerdm/neon 0.14.0).
The cloud-init template has been render-tested and parses as valid YAML,
including the embedded docker-compose.yml.
