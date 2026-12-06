# Configuration reference

Every environment-specific value lives in a SOPS-encrypted file. The tracked
`*.sops.yaml.example` files show the shape with placeholders. The encrypted
copies are local and git-ignored; `make secrets-init` creates them. Do not edit
the examples with real values; edit the encrypted copies.

`sops edit <path>` opens the decrypted file in `$EDITOR` and re-encrypts it on
save. Use `sops -d <path>` to print the decrypted content.

## Files at a glance

| File | Owns |
| --- | --- |
| `config/infrastructure.sops.yaml` | Proxmox endpoint and token, VM topology, addresses, Talos and Kubernetes versions, disk serials |
| `config/gitops/settings.sops.yaml` | GitOps settings: domain, ingress VIP, storage sizes, replicas, images, bucket names, schedules |
| `config/secrets/secrets.sops.yaml` | Kubernetes-facing secrets: Cloudflare token, database passwords, S3 keys, Garage RPC secret |
| `talos/secrets.sops.yaml` | Talos PKI, tokens and cluster secrets bundle |

The four encrypted files are local and git-ignored. `make secrets-init` creates
them from the examples. If an existing file was encrypted to a different age
key, the script stops; restore that key or run `FORCE=1 make secrets-init` to
replace every encrypted file.

`config/infrastructure.sops.yaml` is consumed by `scripts/tofu.sh` under
`sops exec-file`. `config/gitops/settings.sops.yaml` and
`config/secrets/secrets.sops.yaml` are Kubernetes Secret manifests applied by
the `cluster-settings` and `cluster-secrets` Flux Kustomizations after the
`sops-age` Secret is created. The per-service Secret files under `kubernetes/`
are templates; Flux substitutes the values from these two Secrets before
applying them.

## Infrastructure file

### `proxmox`

| Key | Example | Meaning |
| --- | --- | --- |
| `endpoint` | `https://pve.example.com:8006/` | Proxmox API URL |
| `api_token_id` | `terraform@pve!talos` | Token ID |
| `api_token_secret` | placeholder | Token secret |
| `insecure` | `false` | Verify the Proxmox API certificate. Set true only for a self-signed certificate on a trusted network |
| `node_name` | `pve` | Default Proxmox node for the VMs |
| `iso_datastore_id` | `local` | Datastore that accepts ISO content |
| `os_datastore_id` | `local-lvm` | Datastore for the 40 GB OS disks and EFI disks |
| `data_datastore_id` | `local-lvm` | Datastore for the Longhorn and Garage disks |
| `bridge` | `vmbr0` | Management bridge |
| `vlan_id` | `20` | VLAN tag, or `null` for an untagged bridge |
| `tags` | `[talos, kubernetes]` | Proxmox tags |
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
| `install_disk` | `/dev/sda` | Talos installation disk |
| `longhorn_serial` | `talos-longhorn` | Proxmox serial of the worker disk for the Longhorn user volume |
| `garage_serial` | `talos-garage` | Proxmox serial of the worker disk for the Garage user volume |
| `interface` | `""` | Management interface for the API VIP on control planes. Empty means discover it through the maintenance API |

Nodes get their addresses from DHCP. Keep the leases stable before
`make talos-apply`, either with reservations or with long leases. Terraform
writes the address reported by the QEMU guest agent into the inventory. The DHCP
server must also hand out the Technitium address as DNS.

Older local copies may still contain `talos.gateway`, `talos.prefix_length` and
`talos.nameservers`. The current code ignores them; remove them with
`sops edit config/infrastructure.sops.yaml`. The tracked examples and the
current Terraform code do not use these keys.

Terraform sets the two serials on the worker data disks (`scsi1` and `scsi2`).
Talos selects each user volume by matching the serial against the disk's
`/dev/disk/by-id` symlink, so the SCSI order does not matter. Use 1-20
characters from letters, digits, `.`, `_` or `-`, and make the two values
differ.

Changing a serial later needs `make tf-apply`, a worker reboot, then
`make talos-config` and applying the regenerated machine configs. Renaming the
serial or the volume path on a running cluster is a maintenance-window change
because it changes the Talos volume identity and the Proxmox disk serial. On a
new cluster, set the names before the first `make tf-apply`.
`docs/troubleshooting.md` shows how to check the symlinks.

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
| `name` | yes | VM name and Talos hostname; use the same name for the DHCP reservation |
| `vm_id` | yes | Proxmox VM ID |
| `mac` | no | Fixed MAC address. Empty lets Proxmox assign one. Set it if you want to create the DHCP reservation before the VM exists |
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
| `cluster_name` | `homelab` | Suffix used in ExternalDNS `txtOwnerId: technitium-${cluster_name}`; usually the same as `talos.cluster_name` |
| `domain` | `example.com` | Wildcard certificate, ExternalDNS, ingress routes; sets the S3 hostname to `s3.<domain>` |
| `technitium_dns_host` | `10.10.0.53` | ExternalDNS RFC 2136 and AXFR endpoint; the DHCP server must hand this address to the nodes |
| `external_dns_tsig_key_name` | `external-dns` | ExternalDNS TSIG key name |
| `acme_email` | `admin@example.com` | Let's Encrypt account |
| `acme_server` | Let's Encrypt production URL | ClusterIssuer |
| `ingress_vip` | `10.10.0.50` | MetalLB pool and Traefik annotation |
| `storage_class_db` | `longhorn-db` | Database PVCs; one Longhorn replica because the databases replicate |
| `s3_region` | `us-east-1` | All S3 clients |
| `garage_capacity` | `450G` | Per-node capacity used when `make garage-init` first assigns a node to the layout |
| `s3_vip` | `10.10.0.51` | MetalLB address for the Garage Service |
| `management_cidr` | `10.10.0.0/24` | Management networks allowed to reach the S3 VIP |
| `pod_cidr` | `10.244.0.0/16` | Must match `talos.pod_cidr`; backup pods reach the S3 VIP from this range. `make check` verifies it |
| `longhorn_replicas` | `3` | Replica count for the default Longhorn class used by app PVCs |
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
matching key in the settings or secrets Secret. It also verifies that
`talos.pod_cidr` equals `pod_cidr`. It fails if a Kubernetes manifest hardcodes
an S3 endpoint or region. It also fails when a settings or secret key has no row
in this table or no manifest or script consumes it. Without decryptable
encrypted files it uses the examples, so the check also works in CI.

### Storage budget

Database volumes are 3x20 GiB PostgreSQL + 3x20 GiB MariaDB + 3x20 GiB
Elasticsearch + 3x5 GiB Valkey = **195 GiB logical**. They use the
`longhorn-db` StorageClass with one replica, so they need 195 GiB of raw disk:
about 65 GiB per worker on the 100 GiB Longhorn disks. The data services
replicate or shard their data across instances, so Longhorn does not need to add
two more storage copies.

App PVCs use the default Longhorn class with `longhorn_replicas: 3`. When you
add an app volume, keep the total of all Longhorn volume sizes below the
per-worker disk size; with three workers and three replicas, every worker stores
a replica of every volume. Changing `storage_class_db` after PVCs exist does
not move the existing volumes; recreate the PVC to use a different class.

Garage does not use Longhorn. Each worker's 500 GB disk holds Garage data and
metadata under `/var/mnt/garage`. `garage_capacity` is the per-node
capacity advertised in the Garage layout; the default 450G leaves headroom for
metadata and snapshots. With replication factor 3 every object is stored on
all three workers, so the usable capacity is roughly the per-node value, not
three times it. Keep `garage_capacity` below the real free space; Garage stops
accepting writes when a node's disk fills.

## Secret keys

`config/secrets/secrets.sops.yaml` is a Secret named `cluster-secrets` in
`flux-system`. The `cluster-secrets` Flux Kustomization applies it, and the
`infra-controllers`, `infra-services`, and `apps` Kustomizations substitute its
keys. Edit the values here, not the templates under `kubernetes/`.

`make secrets-init` generates the S3 keys, the database passwords and
`garage_rpc_secret`. The Cloudflare API token and Technitium TSIG secret are
external credentials and are not generated.

| Key | Filled into |
| --- | --- |
| `cloudflare_api_token` | `cloudflare-api-token` `api-token` in `cert-manager` |
| `external_dns_tsig_secret` | `external-dns-tsig` `tsig-secret` in `external-dns` |
| `longhorn_s3_access_key_id` | `longhorn-backup-credentials` `AWS_ACCESS_KEY_ID` in `longhorn-system` |
| `longhorn_s3_secret_access_key` | `longhorn-backup-credentials` `AWS_SECRET_ACCESS_KEY` in `longhorn-system` |
| `postgres_superuser_password` | `postgres-superuser` `password` in `postgres` |
| `postgres_app_password` | `postgres-app` `password` in `postgres` |
| `postgres_s3_access_key_id` | `postgres-s3` `access-key-id` in `postgres` |
| `postgres_s3_secret_access_key` | `postgres-s3` `secret-access-key` in `postgres` |
| `mariadb_root_password` | `mariadb-root` `password` in `mariadb` |
| `mariadb_app_password` | `mariadb-app` `password` in `mariadb` |
| `mariadb_s3_access_key_id` | `mariadb-s3` `access-key-id` in `mariadb` |
| `mariadb_s3_secret_access_key` | `mariadb-s3` `secret-access-key` in `mariadb` |
| `elasticsearch_s3_access_key` | `elasticsearch-s3-keystore` `s3.client.default.access_key` in `elasticsearch` |
| `elasticsearch_s3_secret_key` | `elasticsearch-s3-keystore` `s3.client.default.secret_key` in `elasticsearch` |
| `valkey_password` | `valkey-auth` `default` in `valkey` |
| `valkey_sentinel_password` | `valkey-auth` `sentinel` in `valkey` |
| `valkey_s3_access_key_id` | `valkey-s3` `access-key-id` in `valkey` |
| `valkey_s3_secret_access_key` | `valkey-s3` `secret-access-key` in `valkey` |
| `garage_rpc_secret` | `garage-rpc` `rpcSecret` in `garage`; generated by `make secrets-init` |

The per-service Secret templates also use non-secret values from the settings
Secret: the S3 hostname is `s3.<domain>`, `postgres-s3` uses `${s3_region}`, and
the Longhorn credentials use `${s3_region}`. Leave those placeholders alone.

Garage's five client keys are `postgres_s3_*`, `mariadb_s3_*`, `valkey_s3_*`,
`elasticsearch_s3_*`, and `longhorn_s3_*`. `make garage-init` creates the five
buckets and imports each key from the resulting per-service Secret. Garage has
no IAM and no admin key. The `garage_rpc_secret` value is generated by
`make secrets-init` and shared by the three Garage nodes; do not set it to all
zeros.

## Version pins

| What | Where |
| --- | --- |
| Talos and Kubernetes | `config/infrastructure.sops.yaml` |
| OpenTofu provider | `terraform/versions.tf` |
| Flux | Installed by the `flux` CLI named in `docs/prerequisites.md` |
| Helm charts | `version:` in each HelmRelease |
| Container images | HelmRelease values or the GitOps settings Secret |
| Utility images | Hardcoded in the demo Deployment, the Garage TLS sidecar, the Elasticsearch snapshot CronJob, and the Valkey backup CronJob |
| Longhorn, Garage, ECK, CNPG, MariaDB operator, metrics-server | HelmRelease `version:` fields |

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
| `FORCE` | `0` | Recreate existing encrypted files in `secrets-init`; without it, decryptable files are kept and the secrets file is filled in place |
| `AUTO_APPROVE` | `0` | Pass `-auto-approve` to OpenTofu apply/destroy |
