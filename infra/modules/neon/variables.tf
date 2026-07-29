variable "project_name" {
  description = "Neon project name."
  type        = string
  default     = "transfermeit"
}

variable "pg_version" {
  description = "Postgres major version."
  type        = number
  default     = 17
}

variable "region_id" {
  description = "Neon region ID (EU default; keep close to the Hetzner box in fsn1/DE)."
  type        = string
  default     = "aws-eu-central-1"
}

variable "branch_name" {
  description = "Name of the default branch."
  type        = string
  default     = "main"
}

variable "database_name" {
  description = "Application database name."
  type        = string
  default     = "transfermeit"
}

variable "role_name" {
  description = "Application database role."
  type        = string
  default     = "transfermeit"
}
