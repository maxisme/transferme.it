variable "account_id" {
  description = "Cloudflare account ID (owns the R2 bucket)."
  type        = string
}

variable "zone_id" {
  description = "Cloudflare zone ID for the DNS zone the API record lives in."
  type        = string
}

variable "bucket_name" {
  description = "Name of the R2 bucket that holds in-flight transfer objects."
  type        = string
}

variable "location_hint" {
  description = "R2 location hint (weur, eeur, wnam, enam, apac, oc)."
  type        = string
  default     = "weur"
}

variable "object_ttl_days" {
  description = "Safety-net TTL: objects older than this many days are deleted by the R2 lifecycle rule. The app deletes objects explicitly on ack; this is only the backstop."
  type        = number
  default     = 2
}

variable "api_subdomain" {
  description = "Subdomain for the API A record within the zone (e.g. \"api\" -> api.<zone>)."
  type        = string
  default     = "api"
}

variable "server_ipv4" {
  description = "Public IPv4 address of the Hetzner API server the A record points at."
  type        = string
}
