# Agent instructions

This repository deploys a six-node Talos cluster on Proxmox with OpenTofu,
SOPS and Flux. Read this file before changing anything. `ai/architecture.md`
has the component map; `ai/runbooks.md` has task recipes; `docs/` has the
operator documentation.

## Hard rules

1. Never commit plaintext environment values or secrets. Addresses, names,
   domains, sizes, passwords and tokens belong in `*.sops.yaml` files. New
   placeholders go in `*.sops.yaml.example`.
2. Edit encrypted files only through `sops edit <path>`. Do not decrypt into
   tracked files.
3. Never commit the age key, `build/kubeconfig`, `build/talosconfig`,
   `terraform/*.tfstate*`, decrypted files, or `TF_VAR_*` dumps.
4. OpenTofu is the default. `TF=terraform` is supported. Do not replace the
   `TF` indirection with a hardcoded binary.
5. Human documentation lives in `README.md` and `docs/`. It is audited with the
   `avoid-ai-writing` skill. Do **not** run that skill on `ai/**`. Do not put
   long-form human docs in `ai/` or in `kubernetes/`.
6. Keep the public tree free of real topology. Examples use `example.com`,
   documentation ranges and placeholder credentials.
7. Do not run `tofu apply`, `tofu destroy`, `flux bootstrap`, `talosctl
   apply-config`, `talosctl bootstrap`, or `s3-check` against a live system
   unless the user explicitly asks. They mutate infrastructure.
8. Do not run `git push`, `git commit` or rewrite history unless asked.
9. Keep the layering: settings and secrets Secrets, then controllers, then
   services, then apps. A new workload that needs a CRD goes in `infrastructure/services`; the
   operator that provides the CRD goes in `infrastructure/controllers`.
10. Update the version table in `README.md` and `docs/configuration.md` when a
    chart or image version changes.
11. Do not set `node-role.kubernetes.io/*` labels in `KubeNodeConfig`. Kubernetes
    NodeRestriction rejects role labels from the kubelet identity. Worker role
    labels are applied with the admin kubeconfig by `scripts/label-workers.sh`
    (`make workers-label`).

## Repository map

| Path | Purpose |
| --- | --- |
| `config/infrastructure.sops.yaml.example` | Template for Proxmox and Talos topology |
| `config/infrastructure.sops.yaml` | Encrypted real topology (local, git-ignored) |
| `config/gitops/settings.sops.yaml.example` | Template for the GitOps settings Secret |
| `config/gitops/settings.sops.yaml` | Encrypted GitOps settings (local, git-ignored) |
| `config/secrets/secrets.sops.yaml.example` | Template for Kubernetes-facing secrets |
| `config/secrets/secrets.sops.yaml` | Encrypted secrets (local, git-ignored) |
| `terraform/` | OpenTofu VM definitions and inventory writer |
| `talos/schematic.yaml` | Image Factory extensions |
| `talos/patches/*.tmpl` | Machine config patch templates rendered by `scripts/talos-config.sh` |
| `talos/secrets.sops.yaml` | Encrypted Talos PKI bundle (local, git-ignored) |
| `scripts/` | Bootstrap and validation entrypoints |
| `scripts/label-workers.sh` | Applies the worker role label with the admin kubeconfig |
| `kubernetes/clusters/main/` | Flux entrypoint and Kustomization objects |
| `kubernetes/infrastructure/controllers/` | Namespaces, HelmRepositories, MetalLB, cert-manager, Longhorn, CNPG, Barman plugin, MariaDB operator, ECK, metrics-server |
| `kubernetes/infrastructure/services/` | Pool, ClusterIssuer, wildcard Certificate, Traefik, ExternalDNS, Garage, databases, backup schedules |
| `kubernetes/apps/` | Demo application |
| `docs/` | Human documentation |
| `ai/` | This directory |

## Key facts

- Talos 1.14 multi-document config: `UnattendedInstallConfig`,
  `UserVolumeConfig`, `KubeNetworkConfig`, `KubeFlannelCNIConfig`,
  `Layer2VIPConfig`, `HostnameConfig`. `talosctl gen config` emits most of them;
  the patches add the network, hostname, VIP and volume documents. Nodes use
  DHCP, so there is no static `LinkConfig`.
- Nodes use DHCP. Keep the six leases stable in the DHCP server; Terraform
  writes the address reported by the QEMU guest agent into the inventory. The
  DHCP server must hand out the Technitium address as DNS. `talos.interface` is
  only used for the API VIP on control planes; workers do not need it.
- Worker disks are `scsi1`/`scsi2` with the Proxmox serials `talos-longhorn`
  and `talos-garage`. `UserVolumeConfig` matches those serials through the
  `/dev/disk/by-id` symlink and mounts the volumes at `/var/mnt/longhorn` and
  `/var/mnt/garage`. Garage writes under `/var/mnt/garage`.
- Talos 1.14 exposes `/var/mnt` to the kubelet, so the worker patch has no
  `machine.kubelet.extraMounts` block.
- Longhorn runs only on workers, uses `defaultDataPath=/var/mnt/longhorn`, and
  needs the `longhorn-system` namespace to allow privileged pods. The default
  `longhorn` class has three replicas for app volumes; `longhorn-db` has one
  replica for database PVCs because the database operators replicate the data.
- metrics-server runs in `kube-system` with `--kubelet-insecure-tls` (Talos
  kubelet serving certificates are not trusted by metrics-server) and backs
  `kubectl top`.
- Garage runs as a DaemonSet with one pod per worker. Each pod is its own zone,
  assigned by `make garage-init`, which also applies the layout and imports the
  five client keys from their Secrets. The cluster uses
  `replication_factor = 3` and `consistency_mode = consistent`, so the write
  quorum is two and one worker can be lost without stopping writes. Data and
  metadata live under `/var/mnt/garage/{data,meta}`; metadata is
  snapshotted every 6 hours. An nginx-unprivileged sidecar terminates TLS on
  8443 with the `garage-s3-tls` Secret and proxies to `127.0.0.1:3900`. The
  admin API binds to 127.0.0.1 and has no Service.
- Workers need `node-role.kubernetes.io/worker` for MetalLB, Longhorn and
  Garage. Talos cannot set that label through the kubelet (`NodeRestriction`
  rejects role labels); `scripts/label-workers.sh` applies it with the admin
  kubeconfig. It runs from `talos-bootstrap.sh` and `talos-apply.sh` when a
  kubeconfig exists.
- Talos enforces PSA `baseline` by default. `longhorn-system`,
  `metallb-system` (speaker hostNetwork and `NET_RAW`) and `garage` are
  privileged. `garage` needs `hostPath` for node-local data, and baseline forbids
  `hostPath`. The containers stay hardened: Garage runs as root only to write
  the root-owned disk, drops all capabilities, and uses a read-only root
  filesystem; the nginx sidecar is unprivileged. `elasticsearch` is `baseline`;
  ECK's init containers are unprivileged, and mmap is disabled.
- `make garage-init` creates the five backup buckets and imports each client key
  from its Secret. Garage keys are bucket-scoped and there is no IAM or admin
  key. The buckets have no versioning and no Object Lock; backups are mutable,
  and off-site restic is the only immutability layer.
- Flux substitutions come from the decrypted `cluster-settings` and
  `cluster-secrets` Secrets. A change to either requires `make flux-reconcile`;
  dependents do not re-run on their own.
- ExternalDNS (chart 1.24.0) watches IngressRoutes through the
  `traefik-proxy` source and annotated LoadBalancer Services through the
  `service` source, and writes A records to the Technitium Forwarder zone
  over RFC 2136 with a TSIG key. Every IngressRoute needs the
  `external-dns.kubernetes.io/target` annotation. Technitium must allow dynamic
  updates, the TSIG security policy for the record types, and AXFR.
- The age key must be classic X25519. age 1.4 post-quantum keys fail in Flux
  2.10.
- `scripts/tofu.sh` and `scripts/talos-config.sh` copy the `sops exec-file`
  pipe to a private temporary file because a FIFO can only be read once.

## Commands

```bash
make tools                  # prerequisite check
make secrets-init           # first run, generates key, encrypted files and local secrets
sops edit <path>            # edit one encrypted file
make schematic              # register talos/schematic.yaml, store its ID
make tf-init tf-plan tf-apply
make talos-config talos-apply talos-bootstrap
make workers-label          # cluster-admin role label, idempotent
make flux-bootstrap         # requires GITHUB_OWNER, GITHUB_REPO, GITHUB_TOKEN
make flux-reconcile
make garage-init            # assign the Garage layout and import client keys
make smoke-test
make s3-check               # live S3 auth, bucket isolation, presigned URL, multipart
make check                  # static checks, no cluster needed
make check-manifests        # Kustomize builds with stub secrets
make check-talos            # offline Talos config render
make kubeconfig
```

## Validation before handing work back

1. `tofu -chdir=terraform fmt -check -recursive` and `tofu validate`.
2. `bash -n scripts/*.sh`.
3. `make check` — runs the manifest build with stubbed secrets, cross-file
   config checks, and the offline Talos render. It does not need an age key;
   placeholders and consistency checks use the `*.sops.yaml.example` files when
   no encrypted files are available.
4. `scripts/check-manifests.sh` builds `clusters/main`, `config/gitops`,
   `config/secrets`, `controllers`, `services`, and `apps`; `scripts/check-talos.sh` renders a
   control-plane and worker config.
5. For SOPS or lifecycle changes, test in a copy of the repository with a
   throwaway `HOME` and `SOPS_AGE_KEY_FILE`. Never leave the working tree
   encrypted to a test key.

Report what ran and what could not run. There is no Proxmox or Cloudflare
access in the development environment, so cluster claims must be limited to
static validation.

## Known weak points

- MariaDB asynchronous replication is labelled alpha by the operator.
- Garage backups are mutable: no versioning and no Object Lock. The off-site
  restic export is not implemented and is the only immutability layer.
- No monitoring or alerting. metrics-server is installed for `kubectl top`;
  Longhorn and database health is checked by `make smoke-test`.
- Elasticsearch is ECK/Elastic License 2.0; `StackConfigPolicy` is Enterprise, so
  snapshot policy uses a CronJob.
- Longhorn backup target is configured but no recurring job is created.
