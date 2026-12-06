output "nodes" {
  description = "Provisioned nodes and the addresses reported by the QEMU guest agent."
  value = {
    for name, vm in proxmox_virtual_environment_vm.this : name => {
      role         = local.node_map[name].role
      ip           = local.node_ipv4[name]
      vm_id        = local.node_map[name].vm_id
      proxmox_node = vm.node_name
      macs         = vm.mac_addresses
    }
  }
}
