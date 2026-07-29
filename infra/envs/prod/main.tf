# Transfer Me It -- production environment.
#
# Wiring:
#   neon (Postgres) ----> connection strings --+
#   cloudflare (R2)  ---> bucket name ---------+--> hetzner app_env (.env on the box)
#   r2 access keys (manual, dashboard) --------+
#   hetzner (server) ---> public IPv4 ------------> cloudflare DNS A record

provider "hcloud" {
  token = var.hcloud_token
}

provider "cloudflare" {
  api_token = var.cloudflare_api_token
}

provider "neon" {
  api_key = var.neon_api_key
}

module "neon" {
  source = "../../modules/neon"

  project_name = var.neon_project_name
  region_id    = var.neon_region
}

module "cloudflare" {
  source = "../../modules/cloudflare"

  account_id      = var.cloudflare_account_id
  zone_id         = var.cloudflare_zone_id
  bucket_name     = var.bucket_name
  location_hint   = var.r2_location_hint
  object_ttl_days = var.object_ttl_days
  api_subdomain   = var.api_subdomain
  server_ipv4     = module.hetzner.ipv4_address
}

module "hetzner" {
  source = "../../modules/hetzner"

  server_type       = var.server_type
  location          = var.server_location
  ssh_public_key    = var.ssh_public_key
  ssh_allowed_cidrs = var.ssh_allowed_cidrs
  api_image         = var.api_image
  api_domain        = var.api_domain

  # Everything the API container needs at runtime, written to /opt/transfermeit/.env.
  app_env = {
    # Pooled connection -- ordinary query traffic.
    DATABASE_URL = module.neon.connection_uri_pooled
    # Direct (unpooled) connection -- REQUIRED for LISTEN/NOTIFY realtime.
    LISTEN_DATABASE_URL = module.neon.connection_uri_direct

    # R2 via its S3-compatible API. Access keys are created manually in the
    # Cloudflare dashboard (the provider cannot create them) -- see README.
    S3_ENDPOINT   = module.cloudflare.s3_endpoint
    S3_REGION     = "auto"
    S3_BUCKET     = module.cloudflare.bucket_name
    S3_ACCESS_KEY = var.r2_access_key_id
    S3_SECRET_KEY = var.r2_secret_access_key
    S3_PATH_STYLE = "true"

    # Caddy fronts every request on the box, so the rightmost
    # X-Forwarded-For hop is trustworthy for rate limiting.
    TRUST_PROXY = "true"

    ADDR = ":8080"
  }
}
