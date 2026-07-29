output "ipv4_address" {
  description = "Public IPv4 address of the API server (target of the Cloudflare A record)."
  value       = hcloud_server.api.ipv4_address
}

output "ipv6_address" {
  description = "Public IPv6 address of the API server."
  value       = hcloud_server.api.ipv6_address
}

output "server_id" {
  description = "Hetzner Cloud server ID."
  value       = hcloud_server.api.id
}
