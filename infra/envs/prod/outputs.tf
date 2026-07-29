output "server_ipv4" {
  description = "Public IPv4 of the API server."
  value       = module.hetzner.ipv4_address
}

output "api_url" {
  description = "Public base URL of the API."
  value       = "https://${var.api_domain}"
}

output "bucket_name" {
  description = "R2 transfers bucket name."
  value       = module.cloudflare.bucket_name
}
