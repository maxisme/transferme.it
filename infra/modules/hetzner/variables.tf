variable "name" {
  description = "Base name for the server and related resources."
  type        = string
  default     = "transfermeit-api"
}

variable "server_type" {
  description = "Hetzner Cloud server type (cax11 = 2 vCPU ARM / 4 GB, the cheapest sensible option)."
  type        = string
  default     = "cax11"
}

variable "location" {
  description = "Hetzner Cloud location (fsn1 = Falkenstein, DE)."
  type        = string
  default     = "fsn1"
}

variable "ssh_public_key" {
  description = "SSH public key content (e.g. contents of ~/.ssh/id_ed25519.pub) uploaded to Hetzner and authorised on the server."
  type        = string
}

variable "ssh_allowed_cidrs" {
  description = "CIDRs allowed to reach SSH (port 22). Restrict this to your own IP(s)."
  type        = list(string)
}

variable "api_image" {
  description = "Container image reference for the API service (e.g. ghcr.io/org/transfermeit-api:v1.2.3)."
  type        = string
}

variable "api_domain" {
  description = "Public domain the API is served on (e.g. api.transferme.it). Caddy obtains a Let's Encrypt certificate for it."
  type        = string
}

variable "app_env" {
  description = <<-EOT
    Environment variables written to /opt/transfermeit/.env and injected into
    the api container via env_file. Expected keys include DATABASE_URL,
    DATABASE_URL_DIRECT, S3_ENDPOINT, S3_REGION, S3_BUCKET, S3_ACCESS_KEY_ID,
    S3_SECRET_ACCESS_KEY, PORT.
  EOT
  type        = map(string)
  sensitive   = true
}
