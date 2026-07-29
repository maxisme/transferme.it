# Hetzner Cloud: the single production box that runs the Transfer Me It API
# (control plane only -- file bytes go directly to R2, never through this box).
#
# The server boots Debian 12 and is fully configured by cloud-init:
#   - Docker Engine + compose plugin from Docker's official apt repo
#   - /opt/transfermeit/.env        (rendered from var.app_env)
#   - /opt/transfermeit/Caddyfile   (Caddy terminates TLS via Let's Encrypt)
#   - /opt/transfermeit/docker-compose.yml (api + caddy services)
#   - docker compose up -d

terraform {
  required_providers {
    hcloud = {
      source  = "hetznercloud/hcloud"
      version = ">= 1.45.0"
    }
  }
}

resource "hcloud_ssh_key" "admin" {
  name       = "${var.name}-admin"
  public_key = var.ssh_public_key
}

resource "hcloud_firewall" "api" {
  name = "${var.name}-fw"

  # SSH -- restricted to the operator CIDRs only.
  rule {
    description = "SSH (restricted)"
    direction   = "in"
    protocol    = "tcp"
    port        = "22"
    source_ips  = var.ssh_allowed_cidrs
  }

  # HTTP -- Caddy redirects to HTTPS and answers ACME HTTP-01 challenges.
  rule {
    description = "HTTP"
    direction   = "in"
    protocol    = "tcp"
    port        = "80"
    source_ips  = ["0.0.0.0/0", "::/0"]
  }

  # HTTPS -- Caddy, reverse-proxying to the API container.
  rule {
    description = "HTTPS"
    direction   = "in"
    protocol    = "tcp"
    port        = "443"
    source_ips  = ["0.0.0.0/0", "::/0"]
  }

  # STUN (future) -- reserved for NAT traversal / P2P assist.
  rule {
    description = "STUN (future)"
    direction   = "in"
    protocol    = "udp"
    port        = "3478"
    source_ips  = ["0.0.0.0/0", "::/0"]
  }
}

resource "hcloud_server" "api" {
  name        = var.name
  server_type = var.server_type
  location    = var.location
  image       = "debian-12"

  ssh_keys     = [hcloud_ssh_key.admin.id]
  firewall_ids = [hcloud_firewall.api.id]

  public_net {
    ipv4_enabled = true
    ipv6_enabled = true
  }

  user_data = templatefile("${path.module}/templates/cloud-init.yaml.tftpl", {
    app_env    = var.app_env
    api_image  = var.api_image
    api_domain = var.api_domain
  })

  # cloud-init only runs on first boot; changing user_data forces a rebuild.
  # App deploys should NOT go through Terraform -- pull a new image and
  # `docker compose up -d` on the box (or via CI over SSH) instead.
  lifecycle {
    ignore_changes = [user_data]
  }
}
