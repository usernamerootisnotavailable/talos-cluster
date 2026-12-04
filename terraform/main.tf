locals {
  cfg      = yamldecode(file(var.config_file))
  proxmox  = local.cfg.proxmox
  talos    = local.cfg.talos
  defaults = local.cfg.vm_defaults

  controlplanes = [for n in local.cfg.controlplanes : merge(n, { role = "controlplane" })]
  workers       = [for n in local.cfg.workers : merge(n, { role = "worker" })]
  nodes         = concat(local.controlplanes, local.workers)
  node_map      = { for n in local.nodes : n.name => n }

  api_vip      = try(local.talos.api_vip, "")
  api_endpoint = local.api_vip != "" ? "https://${local.api_vip}:6443" : "https://${local.controlplanes[0].ip}:6443"

  installer_image = "factory.talos.dev/metal-installer/${local.talos.schematic_id}:${local.talos.version}"
  iso_url         = "https://factory.talos.dev/image/${local.talos.schematic_id}/${local.talos.version}/metal-${local.talos.arch}.iso"
  iso_file_name   = "talos-${local.talos.version}-${substr(local.talos.schematic_id, 0, 8)}-${local.talos.arch}.iso"

  build_dir = "${abspath(path.module)}/../build"

  controlplane_cores    = try(local.defaults.controlplane.cores, 4)
  controlplane_memory   = try(local.defaults.controlplane.memory_mib, 4096)
  controlplane_os_disk  = try(local.defaults.controlplane.os_disk_gb, 40)
  worker_cores          = try(local.defaults.worker.cores, 6)
  worker_memory         = try(local.defaults.worker.memory_mib, 24576)
  worker_os_disk        = try(local.defaults.worker.os_disk_gb, 40)
  worker_longhorn_disk  = try(local.defaults.worker.longhorn_disk_gb, 100)
  worker_seaweedfs_disk = try(local.defaults.worker.seaweedfs_disk_gb, 500)
  iso_attached          = try(local.proxmox.iso_attached, true)
}

resource "proxmox_download_file" "talos_iso" {
  content_type   = "iso"
  datastore_id   = local.proxmox.iso_datastore_id
  node_name      = local.proxmox.node_name
  file_name      = local.iso_file_name
  url            = local.iso_url
  overwrite      = false
  upload_timeout = 1800
}

resource "proxmox_virtual_environment_vm" "this" {
  for_each = local.node_map

  name            = each.value.name
  node_name       = try(each.value.proxmox_node, local.proxmox.node_name)
  vm_id           = each.value.vm_id
  description     = "Talos ${each.value.role} node, managed by OpenTofu"
  tags            = local.proxmox.tags
  on_boot         = true
  started         = true
  stop_on_destroy = true

  bios          = "ovmf"
  machine       = "q35"
  scsi_hardware = "virtio-scsi-pci"

  cpu {
    cores   = try(each.value.cores, each.value.role == "controlplane" ? local.controlplane_cores : local.worker_cores)
    sockets = 1
    type    = local.proxmox.cpu_type
  }

  memory {
    dedicated = try(each.value.memory_mib, each.value.role == "controlplane" ? local.controlplane_memory : local.worker_memory)
    floating  = 0
  }

  efi_disk {
    datastore_id = local.proxmox.os_datastore_id
    type         = "4m"
  }

  disk {
    interface    = "scsi0"
    datastore_id = local.proxmox.os_datastore_id
    size         = try(each.value.os_disk_gb, each.value.role == "controlplane" ? local.controlplane_os_disk : local.worker_os_disk)
    file_format  = "raw"
    cache        = "none"
  }

  dynamic "disk" {
    for_each = each.value.role == "worker" ? [1, 2] : []
    content {
      interface    = "scsi${disk.value}"
      datastore_id = local.proxmox.data_datastore_id
      size = disk.value == 1 ? try(each.value.longhorn_disk_gb, local.worker_longhorn_disk) : try(
        each.value.seaweedfs_disk_gb, local.worker_seaweedfs_disk
      )
      serial      = disk.value == 1 ? local.talos.longhorn_serial : local.talos.seaweedfs_serial
      file_format = "raw"
      cache       = "none"
      iothread    = true
    }
  }

  cdrom {
    file_id   = local.iso_attached ? proxmox_download_file.talos_iso.id : "none"
    interface = "ide2"
  }

  boot_order = local.iso_attached ? ["scsi0", "ide2"] : ["scsi0"]

  agent {
    enabled = true
    trim    = true
    timeout = "10m"
  }

  network_device {
    bridge      = local.proxmox.bridge
    model       = "virtio"
    vlan_id     = try(local.proxmox.vlan_id, null)
    mac_address = try(each.value.mac, "") != "" ? each.value.mac : null
  }
}

resource "local_file" "cluster_env" {
  filename             = "${local.build_dir}/talos/cluster.env"
  file_permission      = "0600"
  directory_permission = "0700"
  content = join("\n", [
    "CLUSTER_NAME=${local.talos.cluster_name}",
    "CLUSTER_ENDPOINT=${local.api_endpoint}",
    "API_VIP=${local.api_vip}",
    "DNS_DOMAIN=${local.talos.dns_domain}",
    "POD_CIDR=${local.talos.pod_cidr}",
    "SERVICE_CIDR=${local.talos.service_cidr}",
    "GATEWAY=${local.talos.gateway}",
    "PREFIX_LENGTH=${local.talos.prefix_length}",
    "NAMESERVERS='${join(" ", local.talos.nameservers)}'",
    "TALOS_VERSION=${local.talos.version}",
    "KUBERNETES_VERSION=${local.talos.kubernetes_version}",
    "INSTALLER_IMAGE=${local.installer_image}",
    "INSTALL_DISK=${local.talos.install_disk}",
    "LONGHORN_SERIAL=${local.talos.longhorn_serial}",
    "SEAWEEDFS_SERIAL=${local.talos.seaweedfs_serial}",
    "CONTROLPLANE_COUNT=${length(local.controlplanes)}",
    "WORKER_COUNT=${length(local.workers)}",
    "",
  ])
  depends_on = [proxmox_virtual_environment_vm.this]
}

resource "local_file" "node_env" {
  for_each = local.node_map

  filename             = "${local.build_dir}/talos/inventory/${each.key}.env"
  file_permission      = "0600"
  directory_permission = "0700"
  content = join("\n", [
    "NODE_NAME=${each.value.name}",
    "NODE_ROLE=${each.value.role}",
    "NODE_IP=${each.value.ip}",
    "NODE_DHCP_IP=${try([for a in flatten(proxmox_virtual_environment_vm.this[each.key].ipv4_addresses) : a if !startswith(a, "127.")][0], "")}",
    "NODE_INTERFACE=${try(local.talos.interface, "")}",
    "NODE_PROXMOX_NODE=${try(each.value.proxmox_node, local.proxmox.node_name)}",
    "",
  ])
}

resource "terraform_data" "validate" {
  input = "validate infrastructure config"

  lifecycle {
    precondition {
      condition     = can(regex("^[a-f0-9]{64}$", local.talos.schematic_id))
      error_message = "talos.schematic_id must be a 64-character lowercase hex ID from the Image Factory. Run `make schematic`."
    }

    precondition {
      condition     = !strcontains(local.proxmox.api_token_secret, "REPLACE") && local.proxmox.api_token_secret != ""
      error_message = "proxmox.api_token_secret still contains a placeholder."
    }

    precondition {
      condition     = length(local.controlplanes) > 0 && length(local.workers) > 0
      error_message = "At least one control plane and one worker are required."
    }

    precondition {
      condition     = length(distinct([for n in local.nodes : n.ip])) == length(local.nodes)
      error_message = "Node IP addresses must be unique."
    }

    precondition {
      condition     = length(distinct([for n in local.nodes : n.vm_id])) == length(local.nodes)
      error_message = "VM IDs must be unique."
    }

    precondition {
      condition     = length(distinct([for n in local.nodes : n.name])) == length(local.nodes)
      error_message = "Node names must be unique."
    }

    precondition {
      condition     = local.api_vip == "" || !contains([for n in local.nodes : n.ip], local.api_vip)
      error_message = "talos.api_vip must not be one of the node addresses."
    }

    precondition {
      condition = alltrue([
        for serial in [local.talos.longhorn_serial, local.talos.seaweedfs_serial] :
        can(regex("^[A-Za-z0-9._-]{1,20}$", serial))
      ])
      error_message = "talos.longhorn_serial and talos.seaweedfs_serial must be 1-20 characters of letters, digits, dot, underscore or hyphen. The value becomes a Proxmox disk serial and part of a udev symlink name."
    }

    precondition {
      condition     = local.talos.longhorn_serial != local.talos.seaweedfs_serial
      error_message = "talos.longhorn_serial and talos.seaweedfs_serial must differ so each identifies exactly one disk."
    }
  }
}
