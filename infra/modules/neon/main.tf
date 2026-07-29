# Neon: serverless Postgres for the Transfer Me It control plane.
#
# Provider choice: kislerdm/neon -- the community provider that Neon's own
# docs endorse. There is no official "neondatabase" provider on the public
# Terraform registry (checked; see infra/README.md).
#
# The project is created with an explicit default branch carrying our
# database and role, so connection strings are fully determined here.

terraform {
  required_providers {
    neon = {
      source  = "kislerdm/neon"
      version = ">= 0.9.0"
    }
  }
}

resource "neon_project" "this" {
  name       = var.project_name
  pg_version = var.pg_version
  region_id  = var.region_id

  branch {
    name          = var.branch_name
    database_name = var.database_name
    role_name     = var.role_name
  }
}
