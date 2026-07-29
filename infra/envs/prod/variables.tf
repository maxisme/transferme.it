# --- Provider credentials -------------------------------------------------

variable "hcloud_token" {
  description = "Hetzner Cloud API token (project-scoped, read/write)."
  type        = string
  sensitive   = true
}

variable "cloudflare_api_token" {
  description = "Cloudflare API token with Zone:DNS:Edit on the zone and Account:Workers R2 Storage:Edit."
  type        = string
  sensitive   = true
}

variable "cloudflare_account_id" {
  description = "Cloudflare account ID."
  type        = string
}

variable "cloudflare_zone_id" {
  description = "Cloudflare zone ID for the API domain's zone."
  type        = string
}

variable "neon_api_key" {
  description = "Neon API key (console.neon.tech -> Account settings -> API keys)."
  type        = string
  sensitive   = true
}

# --- R2 S3 access keys (created manually in the Cloudflare dashboard) ------

variable "r2_access_key_id" {
  description = "R2 S3 access key ID. Cannot be created by Terraform -- make an R2 API token in the Cloudflare dashboard."
  type        = string
  sensitive   = true
}

variable "r2_secret_access_key" {
  description = "R2 S3 secret access key (paired with r2_access_key_id)."
  type        = string
  sensitive   = true
}

# --- Server / app ----------------------------------------------------------

variable "ssh_public_key" {
  description = "SSH public key content authorised on the server (contents of e.g. ~/.ssh/id_ed25519.pub)."
  type        = string
}

variable "ssh_allowed_cidrs" {
  description = "CIDRs allowed to reach SSH. Tighten this to your own IP(s); the default is wide open."
  type        = list(string)
  default     = ["0.0.0.0/0", "::/0"]
}

variable "api_domain" {
  description = "Public API domain, e.g. api.transferme.it. Must be <api_subdomain>.<zone>."
  type        = string
}

variable "api_image" {
  description = "API container image reference, e.g. ghcr.io/org/transfermeit-api:v1.0.0."
  type        = string
}

variable "server_type" {
  description = "Hetzner server type."
  type        = string
  default     = "cax11"
}

variable "server_location" {
  description = "Hetzner location."
  type        = string
  default     = "fsn1"
}

# --- Cloudflare / R2 -------------------------------------------------------

variable "bucket_name" {
  description = "R2 bucket for in-flight transfer objects."
  type        = string
  default     = "transfermeit-transfers"
}

variable "r2_location_hint" {
  description = "R2 location hint."
  type        = string
  default     = "weur"
}

variable "object_ttl_days" {
  description = "Safety-net object expiry in days (app deletes explicitly on ack)."
  type        = number
  default     = 2
}

variable "api_subdomain" {
  description = "Subdomain of the zone for the API A record."
  type        = string
  default     = "api"
}

# --- Neon -------------------------------------------------------------------

variable "neon_project_name" {
  description = "Neon project name."
  type        = string
  default     = "transfermeit"
}

variable "neon_region" {
  description = "Neon region ID."
  type        = string
  default     = "aws-eu-central-1"
}
