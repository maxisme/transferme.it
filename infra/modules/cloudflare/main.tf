# Cloudflare: R2 bucket for transfer objects + DNS record for the API.
#
# NOTE ON R2 ACCESS KEYS: the Cloudflare Terraform provider CANNOT create
# R2 S3 access keys (R2 API tokens). Create them manually in the Cloudflare
# dashboard (R2 -> Manage R2 API Tokens), then pass the resulting
# access key id / secret into the root module as variables -- they flow into
# the Hetzner module's app_env map as S3_ACCESS_KEY_ID / S3_SECRET_ACCESS_KEY.

terraform {
  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = ">= 5.0.0, < 6.0.0"
    }
  }
}

resource "cloudflare_r2_bucket" "transfers" {
  account_id = var.account_id
  name       = var.bucket_name
  location   = var.location_hint
}

# Safety-net expiry. The app deletes objects explicitly when a transfer is
# acknowledged; these rules only mop up whatever slips through (crashed
# uploads, never-acked transfers).
resource "cloudflare_r2_bucket_lifecycle" "transfers" {
  account_id  = var.account_id
  bucket_name = cloudflare_r2_bucket.transfers.name

  rules = [
    {
      id      = "abort-incomplete-multipart-uploads"
      enabled = true
      conditions = {
        prefix = "" # entire bucket
      }
      abort_multipart_uploads_transition = {
        condition = {
          type    = "Age"
          max_age = 24 * 60 * 60 # 1 day, in seconds
        }
      }
    },
    {
      id      = "expire-transfer-objects"
      enabled = true
      conditions = {
        prefix = "" # entire bucket
      }
      delete_objects_transition = {
        condition = {
          type    = "Age"
          max_age = var.object_ttl_days * 24 * 60 * 60
        }
      }
    },
  ]
}

# A record for the API, pointing straight at the Hetzner box.
# proxied MUST stay false: Caddy on the server terminates TLS with its own
# Let's Encrypt certificate; putting Cloudflare's proxy in front would break
# the ACME challenge / certificate issuance.
resource "cloudflare_dns_record" "api" {
  zone_id = var.zone_id
  name    = var.api_subdomain
  type    = "A"
  content = var.server_ipv4
  ttl     = 300
  proxied = false
}
