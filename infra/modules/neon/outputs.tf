# IMPORTANT -- pooled vs direct connections:
#
#   * connection_uri_pooled goes through PgBouncer in TRANSACTION pooling
#     mode. Fine (and preferred) for ordinary query traffic.
#   * The app's LISTEN/NOTIFY realtime connection MUST use
#     connection_uri_direct (the unpooled host). PgBouncer transaction
#     pooling does NOT support LISTEN/NOTIFY -- notifications are delivered
#     to whichever backend the pooler happens to assign, i.e. silently lost.
#
# The query pool can use either; realtime must be direct.

output "connection_uri_pooled" {
  description = "Pooled (PgBouncer) connection string -- use for regular query traffic. NOT usable for LISTEN/NOTIFY."
  value       = neon_project.this.connection_uri_pooler
  sensitive   = true
}

output "connection_uri_direct" {
  description = "Direct (unpooled) connection string -- REQUIRED for the LISTEN/NOTIFY realtime connection."
  value       = neon_project.this.connection_uri
  sensitive   = true
}

output "project_id" {
  description = "Neon project ID."
  value       = neon_project.this.id
}
