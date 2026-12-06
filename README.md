# Talos on Proxmox

A reproducible six-node Kubernetes cluster on Proxmox VE. The VMs are defined in
OpenTofu with the bpg/proxmox provider, the operating system is Talos Linux, and
all Kubernetes objects inside the cluster are reconciled by Flux from this
repository. The Garage layout is applied imperatively by `make garage-init`.

The repository is a working template. Environment-specific values (node
addresses, domain, sizes, credentials) live in local, git-ignored SOPS files
created by `make secrets-init`; the tracked examples use placeholders.

## What runs

| Layer | Component | Version |
| --- | --- | --- |
| Nodes | Talos Linux, Kubernetes | 1.14.7, 1.37.1 |
| Provisioning | OpenTofu, bpg/proxmox | 1.8+, 0.124.0 |
| GitOps | Flux | 2.10.1 |
| Ingress | MetalLB, Traefik | 0.16.2, chart 43.0.0 |
| Certificates | cert-manager, Let's Encrypt via Cloudflare DNS-01 | chart v1.21.3 |
| DNS records | ExternalDNS with Technitium RFC 2136 | chart 1.24.0, 0.24.0 |
| Storage | Longhorn | 1.13.0 |
| Observability | metrics-server | chart 3.14.0, 0.9.0 |
| Object storage | Garage | 2.6.0, chart 0.10.7 |
| PostgreSQL | CloudNativePG, Barman Cloud plugin | 1.30.2, chart 0.29.2, 0.9.0 |
| MariaDB | mariadb-operator | 26.10.2 |
| Elasticsearch | ECK | 3.5.0, Elasticsearch 9.4.10 |
| Valkey | valkey-helm | chart 1.1.0, Valkey 9.2.1 |

Cluster shape:

- 3 control planes: 4 vCPU, 4 GiB RAM, 40 GB OS disk.
- 3 workers: 6 vCPU, 24 GiB RAM, 40 GB OS disk, 100 GB Longhorn disk, 500 GB Garage disk.
- Node addresses come from DHCP; keep the leases stable (reservations are
  recommended). The API VIP, ingress VIP and S3 VIP are outside the DHCP pool,
  and the DHCP server must hand out the Technitium address as DNS.
- One MetalLB VIP serves Traefik and a second serves the Garage S3 endpoint. A separate Talos virtual IP serves the Kubernetes API.
- Database PVCs use the one-replica `longhorn-db` class because PostgreSQL,
  MariaDB, Elasticsearch and Valkey already replicate their data. App PVCs use
  the default `longhorn` class with three replicas.
- The database storage budget is 195 GiB logical, about 65 GiB per worker on the
  100 GB Longhorn disks.
- Garage runs as a DaemonSet with one pod per worker, three in total. Each pod
  is assigned its own zone by `make garage-init`, and the cluster uses
  replication factor 3 with consistent quorum. The write quorum is two of three,
  so one worker can be lost without stopping writes.
- Backups from PostgreSQL, MariaDB, Elasticsearch, Valkey and Longhorn go to
  separate Garage buckets. Garage has no versioning and no Object Lock, so those
  backups are mutable. The off-site restic export is still not implemented.

Node names, addresses, the domain, disk sizes, and bucket names are parameters.
Service and namespace names are fixed in the manifests. See
[docs/configuration.md](docs/configuration.md).

## Layout

```
config/            Proxmox/Talos topology, GitOps settings and secrets
  gitops/          settings Secret applied by the cluster-settings Kustomization
  secrets/         credentials applied by the cluster-secrets Kustomization
terraform/         OpenTofu definitions for the six VMs
talos/             Image Factory schematic and machine config patch templates
scripts/           bootstrap, secret, validation and Garage helpers
kubernetes/        Flux entrypoint plus controllers, services and demo app
docs/              operator documentation
ai/                instructions and context for AI agents
build/             generated output, git-ignored (inventory, configs, kubeconfig)
```

## Quick start

1. Read [docs/prerequisites.md](docs/prerequisites.md) and collect the Proxmox,
   Cloudflare, Technitium and GitHub credentials.
2. Run `make secrets-init`. It creates the age key if needed, encrypts the
   example files to local git-ignored paths, and generates the database
   passwords, the five Garage S3 key pairs, the RPC secret and the Talos
   secrets. Review the generated files under `config/` with `sops edit <path>`:
   `config/infrastructure.sops.yaml`, `config/gitops/settings.sops.yaml`, and
   `config/secrets/secrets.sops.yaml`. Enter the Cloudflare token and Technitium
   TSIG secret; the generated values are already filled in. If this checkout
   already has encrypted files from a different age key, the script stops;
   restore that key or run `FORCE=1 make secrets-init` to replace them.
3. Run `make schematic` to register the Talos image extensions and store the
   schematic ID.
4. Create the six DHCP reservations, then run `make tf-init` and `make tf-apply`
   to create the VMs. If you let Proxmox assign the MACs, create the reservations
   after the first boot and reboot the VMs.
5. Run `make talos-config`, `make talos-apply` and `make talos-bootstrap`.
6. Push the repository and run `make flux-bootstrap` with your GitHub token.
7. After Flux has reconciled, remove the ExternalDNS dry-run flag from
   `kubernetes/infrastructure/services/external-dns/helmrelease.yaml`, run
   `make garage-init` to assign the Garage layout and import the client keys,
   then run `make smoke-test` and `make s3-check`.

The detailed sequence, with expected output and failure handling, is in
[docs/bootstrap.md](docs/bootstrap.md).

## Security model

- SOPS encrypts configuration files with an age key. The key is not in this
  repository. `make secrets-init` creates a classic X25519 key because Flux
  2.10 cannot read the post-quantum key format that age 1.4 generates by
  default.
- Flux decrypts in-cluster Secrets with the `sops-age` Secret created by
  `scripts/flux-bootstrap.sh`.
- All Kubernetes-facing secrets live in `config/secrets/secrets.sops.yaml`.
  The Proxmox API token lives in `config/infrastructure.sops.yaml`, and the
  Talos PKI bundle lives in `talos/secrets.sops.yaml`. The per-service Secrets
  under `kubernetes/` contain only `${...}` placeholders; Flux substitutes the
  decrypted values before applying them.
- The Proxmox API token and the Cloudflare API token are encrypted in the same
  way. The GitHub token used for `flux bootstrap --token-auth` is read from the
  environment, is not committed to Git, and is stored in the cluster as the
  `flux-system` Git credentials Secret. Rotate it like any other cluster
  credential; a read-only token is enough after bootstrap.
- The Garage RPC secret is generated by `make secrets-init`, stored as
  `garage_rpc_secret` in `config/secrets/secrets.sops.yaml`, and shared by all
  three Garage pods. A leaked value would let an attacker impersonate a
  node.
- Terraform state is local by default and git-ignored. It does not contain the
  Proxmox token or the Talos secrets bundle.
- The Talos secrets bundle is generated locally as `talos/secrets.sops.yaml`
  and is git-ignored. Keep a copy of the age key outside the repository;
  without it the cluster cannot be recovered.

See [docs/secrets.md](docs/secrets.md) for the full model and rotation steps.

## Documentation

| Document | Contents |
| --- | --- |
| [Architecture](docs/architecture.md) | Component map, network, storage, decisions |
| [Prerequisites](docs/prerequisites.md) | Tools, Proxmox token, Cloudflare token, networking |
| [Configuration reference](docs/configuration.md) | Every parameter and where it lives |
| [Bootstrap runbook](docs/bootstrap.md) | First build from empty Proxmox host |
| [Secrets and rotation](docs/secrets.md) | SOPS workflow and key rotation |
| [Using the platform services](docs/services.md) | Database endpoints, credentials, ingress |
| [Operations](docs/operations.md) | Upgrades, scaling, node replacement |
| [Backup and restore](docs/backup-restore.md) | Schedules, restores, off-site plan |
| [Troubleshooting](docs/troubleshooting.md) | Common failures and fixes |

AI agents should start with [ai/AGENTS.md](ai/AGENTS.md). That directory is
intentionally separate from the human documentation and is not audited with the
writing guidelines used for `docs/`.

## CI

GitHub Actions runs the static checks on every pull request and push to `main`:
ShellCheck, `tofu fmt/init/validate`, Kustomization builds with stub secrets,
cross-file configuration checks, and an offline `talosctl` render of the
control-plane and worker configs. It does not deploy or need cluster
credentials. Run the same checks locally with `make check`.

## Scope

Included: the six VMs, Talos bootstrap, Flux, ingress with automatic
certificates, automatic DNS records for app IngressRoutes through Technitium,
Longhorn, Garage, metrics-server, four managed data services, backup schedules
and operator documentation.

Not included: monitoring and alerting, CIS hardening, public Cloudflare DNS
automation, and the restic export of Garage buckets to off-site drives.
metrics-server is installed for `kubectl top`, but there are no alerts. The
off-site design is described in [docs/backup-restore.md](docs/backup-restore.md).

There is no license file yet.
