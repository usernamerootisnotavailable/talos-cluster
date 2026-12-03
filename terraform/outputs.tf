output "nodes" {
  description = "Provisioned nodes, including the maintenance-mode address reported by the guest agent."
  value = {
    for name, vm in proxmox_virtual_environment_vm.this : name => {
      role         = local.node_map[name].role
      ip           = local.node_map[name].ip
      vm_id        = local.node_map[name].vm_id
      proxmox_node = vm.node_name
      dhcp_ip      = try([for a in flatten(vm.ipv4_addresses) : a if !startswith(a, "127.")][0], "")
    }
  }
}

output "talos" {
  description = "Talos-level settings used by the bootstrap scripts."
  value = {
    cluster_name       = local.talos.cluster_name
    api_vip            = local.api_vip
    api_endpoint       = local.api_endpoint
    dns_domain         = local.talos.dns_domain
    pod_cidr           = local.talos.pod_cidr
    service_cidr       = local.talos.service_cidr
    gateway            = local.talos.gateway
    prefix_length      = local.talos.prefix_length
    nameservers        = local.talos.nameservers
    talos_version      = local.talos.version
    kubernetes_version = local.talos.kubernetes_version
    installer_image    = local.installer_image
    iso_url            = local.iso_url
    install_disk       = local.talos.install_disk
    longhorn_serial    = local.talos.longhorn_serial
    seaweedfs_serial   = local.talos.seaweedfs_serial
  }
}

output "inventory_dir" {
  description = "Directory containing the generated per-node env files and cluster.env."
  value       = "${local.build_dir}/talos"
}
