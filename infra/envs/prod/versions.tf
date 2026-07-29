terraform {
  required_version = ">= 1.6"

  # Local state to get started. Swap to a remote backend (e.g. an S3-compatible
  # backend on R2, Terraform Cloud, or an "http" backend) before more than one
  # person or any CI pipeline runs applies -- local state on a laptop is a
  # single point of failure and contains secrets (connection strings).
  backend "local" {}

  required_providers {
    hcloud = {
      source  = "hetznercloud/hcloud"
      version = "~> 1.45"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.0"
    }
    neon = {
      source  = "kislerdm/neon"
      version = "~> 0.9"
    }
  }
}
