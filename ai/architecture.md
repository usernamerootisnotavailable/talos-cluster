# Architecture notes for agents

## Inputs and ownership

| Input | File | Read by |
| --- | --- | --- |
| Proxmox + Talos topology | `config/infrastructure.sops.yaml` | `scripts/tofu.sh` -> OpenTofu `yamldecode(file(...))` |
| Talos PKI | `talos/secrets.sops.yaml` | `scripts/talos-config.sh` via `sops exec-file` |
| GitOps settings | `config/gitops/settings.sops.yaml` | Flux `cluster-settings` Kustomization |
| User secrets | `config/secrets/secrets.sops.yaml` | Flux `cluster-secrets` Kustomization |
| Per-service Secret templates | `kubernetes/**/*.yaml` | Flux `postBuild.substituteFrom` |

Terraform reads the YAML directly and writes `build/talos/cluster.env` plus
`build/talos/inventory/<node>.env`. The Talos scripts never parse Terraform
state or JSON; they source those env files. `scripts/talos-config.sh` accepts
`INVENTORY_DIR` and `CLUSTER_ENV` overrides for offline tests;
`scripts/label-workers.sh` accepts `INVENTORY_DIR`.

`scripts/tofu.sh` passes `-var config_file=<temp file>`. OpenTofu stores resource
attributes from that file, not the file itself, and does not persist input
variables in state. The Proxmox token is only a provider argument.

## Control flow

```
make tf-apply
  -> proxmox_download_file (factory ISO)
  -> proxmox_virtual_environment_vm per node
  -> local_file cluster.env + inventory/*.env
make talos-config
  -> sops exec-file talos/secrets.sops.yaml
  -> talos-config.sh copies FIFO to temp file
  -> per control plane: discover interface for the VIP, render patches, gen config
make talos-apply
  -> wait for the maintenance API at NODE_IP (the DHCP reservation)
  -> talosctl apply-config --insecure to NODE_IP
  -> wait for NODE_IP
make talos-bootstrap
  -> talosctl bootstrap on first control plane
  -> health loop
  -> talosctl kubeconfig
make flux-bootstrap
  -> flux bootstrap github (path kubernetes/clusters/main)
  -> create sops-age Secret
make garage-init
  -> read the five client Secrets
  -> assign one zone per Garage pod, apply the layout with garage_capacity
  -> create the five buckets and import the client keys
```

## Flux object graph

```
GitRepository/flux-system
└── Kustomization/flux-system (bootstrap)
    ├── Kustomization/cluster-settings (decrypt settings Secret)
    ├── Kustomization/cluster-secrets (decrypt secrets Secret)
    └── Kustomization/infra-controllers (depends on both, wait=true)
        └── Kustomization/infra-services
            └── Kustomization/apps
```

HelmReleases are all in `flux-system` with `targetNamespace`. `dependsOn` is
used for cert-manager -> plugin-barman-cloud, mariadb-operator-crds ->
mariadb-operator, and CRDs before CRs at the Kustomization level.

ExternalDNS is in the services layer, after Traefik, because it watches the
IngressRoute CRDs that the Traefik chart installs. It sends RFC 2136 updates to
the Technitium Forwarder zone. The TSIG secret is in the `external-dns`
namespace; the DNS server is outside the cluster.

## Invariants

- Node addresses come from DHCP and are read from the QEMU guest agent into
  `build/talos/inventory`. The API VIP, ingress VIP and S3 VIP are outside the
  DHCP pool.
- Every worker has `scsi0` OS, `scsi1` Longhorn, `scsi2` Garage. The Talos
  selectors match the Proxmox disk serials (`talos-longhorn`, `talos-garage`)
  through the `/dev/disk/by-id` symlink, not `/dev/sd*`.
- Talos user volumes are `longhorn` and `garage`, mounted under `/var/mnt`.
- Worker role labels are applied by `scripts/label-workers.sh` with the admin
  kubeconfig, not by `KubeNodeConfig`. NodeRestriction rejects
  `node-role.kubernetes.io/*` from the kubelet identity. `talos-bootstrap.sh`
  and `talos-apply.sh` call the script.
- Longhorn components schedule only on `node-role.kubernetes.io/worker`.
- Database PVCs use `longhorn-db` with one replica; app PVCs use the default
  `longhorn` class with three replicas. The database operators provide the
  redundancy for database data.
- metrics-server runs in `kube-system` and is the source for `kubectl top`.
- Garage pods schedule only on workers, one per worker, and each is assigned its
  own zone by `make garage-init`. The layout uses `garage_capacity` per node.
  Replication factor 3 with consistent mode gives a write quorum of two, so one
  worker can be lost without stopping writes. Data and metadata are on the
  dedicated disk; the nginx sidecar terminates TLS in the pod. The admin API
  binds to 127.0.0.1 and has no Service.
- PSA `baseline` is the Talos default. `longhorn-system`, `metallb-system` and
  `garage` are privileged. `garage` needs `hostPath` for node-local data, which
  baseline forbids; its containers stay hardened (all capabilities dropped,
  read-only root, unprivileged nginx sidecar). `elasticsearch` is baseline
  because mmap is disabled and ECK's init containers are unprivileged.
- Every `${...}` token in `kubernetes/**/*.yaml` has a key in the settings or
  secrets Secret. `scripts/check.sh` enforces this after decryption.
- The settings and secrets Secrets are in `flux-system`; components read them
  through `postBuild.substituteFrom`.
- The `cluster-settings` and `cluster-secrets` Kustomizations must not consume
  the Secrets they apply. That is why they are separate Kustomizations.
- SOPS files never appear in the repo without encryption.

## External dependencies and failure modes

| Dependency | Failure | Effect |
| --- | --- | --- |
| Proxmox API | token, network, task timeout | `make tf-apply` fails; VMs may be partially created |
| Image Factory | unavailable, wrong schematic | ISO download fails or extension missing; Longhorn/agent break |
| DHCP | no reservation, wrong MAC or VLAN | node not reachable at `NODE_IP`; bootstrap stops |
| Cloudflare | token scope, API outage | wildcard and S3 certificates do not renew |
| Technitium DNS | TSIG mismatch, zone policy, server down | app records are not created or updated; public fallthrough is unaffected |
| GitHub | token, repo permissions | `flux bootstrap` fails |
| Garage | one worker down | two of three copies remain and write quorum holds; the node rejoins and re-syncs |
| Longhorn | disk full, node down | PVCs degrade; database pods may not schedule |
| Operator | CRD/version mismatch | its CRs fail; first reconcile retries |

## Known design weaknesses

- Garage backups are mutable: no versioning and no Object Lock. The off-site
  restic export is not implemented, so a leaked backup key or a lost cluster
  loses the backups.
- MariaDB async replication is alpha in mariadb-operator. Galera is the
  production-ready alternative and is documented in `docs/services.md`.
- Elasticsearch is ECK with the Elastic License 2.0. SLM is configured through
  the API because `StackConfigPolicy` is Enterprise.
- No monitoring or alerting. metrics-server serves `kubectl top`; `make
  smoke-test` is the health check.
- DNS automation depends on an external Technitium server. Its zone and TSIG
  configuration are not managed by Flux or validated by `make check`.
- No image update automation; versions are edited by hand.
- Longhorn has a backup target but no recurring job; database-native backups are
  the primary protection.

## File ownership quick map

| Change | File |
| --- | --- |
| VM sizing/IPs | `config/infrastructure.sops.yaml.example`, encrypted copy |
| Disk identity (serials) | `config/infrastructure.sops.yaml.example` + encrypted copy, `terraform/main.tf`, `talos/patches/worker.yaml.tmpl` |
| Talos version | encrypted infrastructure file, `README.md` version table |
| Image extensions | `talos/schematic.yaml`, then `make schematic` |
| Hostname / API VIP | `talos/patches/*.tmpl` + `scripts/talos-config.sh` |
| Worker role labels | `scripts/label-workers.sh` + `Makefile` `workers-label` |
| Namespace admission labels | `kubernetes/infrastructure/controllers/namespaces.yaml` |
| Database storage class | `kubernetes/infrastructure/controllers/longhorn/storageclass-db.yaml`, `storage_class_db` in settings |
| Metrics API | `kubernetes/infrastructure/controllers/metrics-server/helmrelease.yaml` |
| Flux order | `kubernetes/clusters/main/*.yaml` |
| Cluster-wide defaults | settings Secret |
| Chart version | HelmRelease `version` |
| Backup schedule | settings Secret |
| Garage layout and capacity | `scripts/garage-init.sh`, `garage_capacity` in settings |
| New secret | `*.sops.yaml.example` + `*.sops.yaml` + kustomization |
