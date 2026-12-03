provider "proxmox" {
  endpoint  = local.proxmox.endpoint
  api_token = "${local.proxmox.api_token_id}=${local.proxmox.api_token_secret}"
  insecure  = try(local.proxmox.insecure, false)
}

provider "local" {}
