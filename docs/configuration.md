# Configuration reference

Every environment-specific value lives in a SOPS-encrypted file. The tracked
`*.example.yaml` files show the shape with placeholders. Do not edit the examples
with real values; edit the encrypted copies.

`make secrets-edit FILE=<path>` opens the decrypted file in `$EDITOR` and
re-encrypts it on save.

## Files at a glance

| File | Owns |
| --- | --- |
| `config/infrastructure.sops.yaml` | Proxmox endpoint and token, VM topology, addresses, Talos and Kubernetes versions, disk serials |
| `kubernetes/clusters/main/settings/settings.sops.yaml` | GitOps settings: domain, ingress VIP, storage sizes, replicas, images, bucket names, schedules |
| `kubernetes/infrastructure/controllers/cert-manager/cloudflare-api-token.sops.yaml` | Cloudflare API token |
| `kubernetes/infrastructure/services/external-dns/tsig-secret.sops.yaml` | Technitium TSIG secret for ExternalDNS |
| `kubernetes/infrastructure/controllers/longhorn/longhorn-backup-credentials.sops.yaml` | Longhorn S3 credentials for Garage |
| `kubernetes/infrastructure/services/garage/rpc-secret.sops.yaml` | Garage inter-node RPC secret |
| `kubernetes/infrastructure/services/postgres/credentials.sops.yaml` | PostgreSQL superuser, application user, Garage key |
| `kubernetes/infrastructure/services/mariadb/credentials.sops.yaml` | MariaDB root, application user, Garage key |
| `kubernetes/infrastructure/services/elasticsearch/s3-keystore.sops.yaml` | Elasticsearch keystore entries for the Garage S3 client |
| `kubernetes/infrastructure/services/valkey/credentials.sops.yaml` | Valkey ACL and Sentinel passwords, Garage key |
| `talos/secrets.sops.yaml` | Talos PKI, tokens and cluster secrets bundle |

`config/infrastructure.sops.yaml` is consumed by `scripts/tofu.sh` under
`sops exec-file`. The GitOps settings file is consumed by Flux after the
`sops-age` Secret is created. The per-service files are applied by Flux with
SOPS decryption.

## Infrastructure file

### `proxmox`

| Key | Example | Meaning |
| --- | --- | --- |
| `endpoint` | `https://pve.example.com:8006/` | Proxmox API URL |
| `api_token_id` | `terraform@pve!talos` | Token ID |
| `api_token_secret` | placeholder | Token secret |
| `insecure` | `true` | Skip TLS verification for a self-signed Proxmox certificate |
| `node_name` | `pve` | Default Proxmox node for the VMs |
| `iso_datastore_id` | `local` | Datastore that accepts ISO content |
| `os_datastore_id` | `local-lvm` | Datastore for the 40 GB OS disks and EFI disks |
| `data_datastore_id` | `local-lvm` | Datastore for the Longhorn and Garage disks |
| `bridge` | `vmbr0` | Management bridge |
| `vlan_id` | `20` | VLAN tag, or `null` for an untagged bridge |
| `tags` | `[talos, kubernetes]` | Proxmox tags |
| `vm_id_start` | `300` | Informational; each node sets `vm_id` explicitly |
| `cpu_type` | `host` | Proxmox CPU model. `host` prevents live migration |
| `iso_attached` | `true` | Attach the installer ISO and boot it as a fallback. Set to `false` after installation |

### `talos`

| Key | Example | Meaning |
| --- | --- | --- |
| `version` | `v1.14.7` | Talos release, also used for the image factory URL |
| `arch` | `amd64` | `amd64` or `arm64` |
| `kubernetes_version` | `1.37.1` | Kubernetes version passed to `talosctl gen config` |
| `schematic_id` | 64 hex characters | Set by `make schematic` |
| `cluster_name` | `homelab` | Talos cluster name |
| `dns_domain` | `cluster.local` | Kubernetes DNS domain |
| `api_vip` | `10.10.0.10` | Talos API VIP, or empty to use the first control plane address |
| `pod_cidr` | `10.244.0.0/16` | Pod network |
| `service_cidr` | `10.96.0.0/12` | Service network |
| `gateway` | `10.10.0.1` | Default gateway for the nodes |
| `prefix_length` | `24` | Network prefix for node addresses |
| `nameservers` | `[10.10.0.1, 1.1.1.1]` | Resolvers pushed into the machine config and CoreDNS |
| `install_disk` | `/dev/sda` | Talos installation disk |
| `longhorn_serial` | `talos-longhorn` | Proxmox serial of the worker disk for the Longhorn user volume |
| `garage_serial` | `talos-garage` | Proxmox serial of the worker disk for the Garage user volume |
| `interface` | `""` | Management interface name. Empty means discover it through the maintenance API |

Terraform sets the two serials on the worker data disks (`scsi1` and `scsi2`).
Talos selects each user volume by matching the serial against the disk's
`/dev/disk/by-id` symlink, so the SCSI order does not matter. Use 1-20
characters from letters, digits, `.`, `_` or `-`, and make the two values
differ.

Changing a serial later needs `make tf-apply`, a worker reboot, then
`make talos-config` and applying the regenerated machine configs. An encrypted
file that still has `longhorn_disk` and `garage_disk` must replace them with the
two serial keys; the old keys are no longer read. `docs/troubleshooting.md`
shows how to check the symlinks.

### `vm_defaults`

| Key | Example |
| --- | --- |
| `controlplane.cores` | `4` |
| `controlplane.memory_mib` | `4096` |
| `controlplane.os_disk_gb` | `40` |
| `worker.cores` | `6` |
| `worker.memory_mib` | `24576` |
| `worker.os_disk_gb` | `40` |
| `worker.longhorn_disk_gb` | `100` |
| `worker.garage_disk_gb` | `500` |

### `controlplanes` and `workers`

Each list entry has:

| Key | Required | Meaning |
| --- | --- | --- |
| `name` | yes | VM name and node hostname |
| `ip` | yes | Static node address without the prefix |
| `vm_id` | yes | Proxmox VM ID |
| `mac` | no | Fixed MAC address. Empty lets Proxmox assign one |
| `proxmox_node` | no | Override `proxmox.node_name` for this VM |
| `cores`, `memory_mib`, `os_disk_gb` | no | Per-node override of the defaults |
| `longhorn_disk_gb`, `garage_disk_gb` | no | Worker-only disk size overrides |

Adding or removing entries changes the node count. The scripts generate one
machine configuration per entry.

## GitOps settings

These keys are used for `${placeholder}` substitution in the Kubernetes
manifests. All values are strings in the Secret; the manifests decide whether a
value is quoted.

| Key | Example | Used by |
| --- | --- | --- |
| `cluster_name` | `homelab` | Documentation and labels |
| `domain` | `example.com` | Wildcard certificate, demo route |
| `technitium_dns_host` | `10.10.0.53` | ExternalDNS RFC 2136 and AXFR endpoint |
| `external_dns_tsig_key_name` | `external-dns` | ExternalDNS TSIG key name |
| `acme_email` | `admin@example.com` | Let's Encrypt account |
| `acme_server` | Let's Encrypt production URL | ClusterIssuer |
| `ingress_vip` | `10.10.0.50` | MetalLB pool and Traefik annotation |
| `storage_class` | `longhorn` | App PVCs; default Longhorn class with three replicas |
| `storage_class_db` | `longhorn-db` | Database PVCs; one Longhorn replica because the databases replicate |
| `s3_endpoint` | `http://garage.garage.svc.cluster.local:3900` | Backup clients |
| `s3_endpoint_hostport` | `garage.garage.svc.cluster.local:3900` | MariaDB physical backup |
| `s3_region` | `garage` | All S3 clients |
| `garage_s3_root_domain` | `.s3.garage.internal` | Garage S3 virtual-host mode |
| `garage_capacity` | `450G` | Garage layout assignment |
| `longhorn_replicas` | `3` | Longhorn default app StorageClass |
| `longhorn_bucket` | `longhorn-backups` | Longhorn backup target |
| `traefik_replicas` | `2` | Traefik Deployment |
| `postgres_image` | `ghcr.io/cloudnative-pg/postgresql:18.7` | CNPG Cluster |
| `postgres_instances` | `3` | CNPG Cluster |
| `postgres_storage` | `20Gi` | CNPG Cluster, `longhorn-db` |
| `postgres_bucket` | `postgres-backups` | ObjectStore |
| `postgres_backup_schedule` | `0 0 3 * * *` | ScheduledBackup, six fields |
| `postgres_backup_retention` | `30d` | ObjectStore retention |
| `mariadb_image` | `mariadb:12.3` | MariaDB CR |
| `mariadb_replicas` | `3` | MariaDB CR |
| `mariadb_storage` | `20Gi` | MariaDB PVCs, `longhorn-db` |
| `mariadb_bucket` | `mariadb-backups` | PhysicalBackup |
| `mariadb_backup_schedule` | `0 3 * * *` | PhysicalBackup, five fields |
| `mariadb_backup_retention` | `720h` | PhysicalBackup maximum retention |
| `elasticsearch_image` | `9.4.10` | ECK Elasticsearch |
| `elasticsearch_instances` | `3` | ECK node count |
| `elasticsearch_storage` | `20Gi` | ECK PVCs, `longhorn-db` |
| `elasticsearch_heap` | `1g` | JVM heap for each node |
| `elasticsearch_bucket` | `elasticsearch-snapshots` | Snapshot repository |
| `elasticsearch_backup_schedule` | `0 30 3 * * ?` | SLM policy, six fields |
| `elasticsearch_backup_retention` | `30d` | SLM retention |
| `valkey_image` | `9.2.1` | Valkey image tag |
| `valkey_replicas` | `3` | Valkey replicas including primary |
| `valkey_sentinel_replicas` | `3` | Sentinel count |
| `valkey_haproxy_replicas` | `2` | HAProxy write endpoint |
| `valkey_storage` | `5Gi` | Valkey PVCs, `longhorn-db` |
| `valkey_bucket` | `valkey-backups` | RDB backup bucket |
| `valkey_backup_schedule` | `15 3 * * *` | CronJob schedule, five fields |
| `valkey_backup_retention` | `30d` | rclone `--min-age` value |
| `demo_host` | `demo` | Demo IngressRoute host prefix |

`make check` fails when a `${placeholder}` in a Kubernetes manifest has no
matching key in the settings Secret. Without a decryptable encrypted file it
uses `settings.example.yaml`, so the check also works in CI.

### Storage budget

Database volumes are 3x20 GiB PostgreSQL + 3x20 GiB MariaDB + 3x20 GiB
Elasticsearch + 3x5 GiB Valkey = **195 GiB logical**. They use the
`longhorn-db` StorageClass with one replica, so they need 195 GiB of raw disk:
about 65 GiB per worker on the 100 GiB Longhorn disks. The data services
replicate or shard their data across instances, so Longhorn does not need to add
two more storage copies.

App PVCs use `storage_class` (`longhorn`) with `longhorn_replicas: 3`. When you
add an app volume, keep the total of all Longhorn volume sizes below the
per-worker disk size; with three workers and three replicas, every worker stores
a replica of every volume. Changing `storage_class_db` or `storage_class` after
PVCs exist does not move the existing volumes; recreate the PVC to use a
different class.

## Credential files

| File and Secret | Keys |
| --- | --- |
| `cloudflare-api-token` | `api-token` |
| `external-dns-tsig` | `tsig-secret` |
| `longhorn-backup-credentials` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_ENDPOINTS`, `AWS_REGION` |
| `garage-rpc` | `rpcSecret` (64 hex characters) |
| `postgres-superuser`, `postgres-app` | `username`, `password` |
| `postgres-garage` | `access-key-id`, `secret-access-key`, `region` |
| `mariadb-root`, `mariadb-app` | `password` |
| `mariadb-garage` | `access-key-id`, `secret-access-key`, `region` |
| `elasticsearch-s3-keystore` | `s3.client.default.access_key`, `s3.client.default.secret_key` |
| `valkey-auth` | `default`, `sentinel` |
| `valkey-garage` | `access-key-id`, `secret-access-key`, `region` |

Garage access keys must start with `GK`. `make garage-key` prints a valid pair;
paste the values into the matching encrypted Secret.

## Version pins

| What | Where |
| --- | --- |
| Talos and Kubernetes | `config/infrastructure.sops.yaml` |
| OpenTofu provider | `terraform/versions.tf` |
| Flux | Installed by the `flux` CLI named in `docs/prerequisites.md` |
| Helm charts | `version:` in each HelmRelease |
| Container images | HelmRelease values or the GitOps settings Secret |
| Longhorn, ECK, CNPG, MariaDB operator, metrics-server | HelmRelease `version:` fields |

After changing a chart version, run `make flux-reconcile` and watch the
HelmRelease. CRD upgrades are handled by `upgrade.crds: CreateReplace` where the
chart expects it.

## Environment variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `SOPS_AGE_KEY_FILE` | `~/.config/sops/age/keys.txt` | age identity |
| `TF` | `tofu` | OpenTofu or Terraform binary |
| `KUBECONFIG` | `build/kubeconfig` in scripts | Cluster credentials |
| `GITHUB_OWNER`, `GITHUB_REPO`, `GITHUB_TOKEN` | none | Flux bootstrap |
| `GITHUB_BRANCH` | `main` | Flux bootstrap branch |
| `GITHUB_PERSONAL` | `true` | Add `--personal` for a user repository |
| `CONFIRM` | none | Must be `yes` for `make tf-destroy` |
| `FORCE` | `0` | Replace existing encrypted files in `secrets-init` |
| `AUTO_APPROVE` | `0` | Pass `-auto-approve` to OpenTofu apply/destroy |
