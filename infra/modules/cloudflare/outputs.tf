output "bucket_name" {
  description = "Name of the R2 transfers bucket."
  value       = cloudflare_r2_bucket.transfers.name
}

output "s3_endpoint" {
  description = "S3-compatible endpoint for the R2 bucket (use with region \"auto\")."
  value       = "https://${var.account_id}.r2.cloudflarestorage.com"
}

output "api_record_name" {
  description = "Name of the API DNS record."
  value       = cloudflare_dns_record.api.name
}
