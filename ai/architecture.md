# Architecture notes for agents

## Inputs and ownership

| Input | File | Read by |
| --- | --- | --- |
| Proxmox + Talos topology | `config/infrastructure.sops.yaml` | `scripts/tofu.sh` -> OpenTofu `yamldecode(file(...))` |
| Talos PKI | `talos/secrets.sops.yaml` | `scripts/talos-config.sh` via `sops exec-file` |
| GitOps settings | `kubernetes/clusters/main/settings/settings.sops.yaml` | Flux `cluster-settings` Kustomization |
| Per-service secrets | `kubernetes/**/**.sops.yaml` | Flux Kustomizations with `decryption` |

Terraform reads the YAML directly and writes `build/talos/cluster.env` plus
`build/talos/inventory/<node>.env`. The Talos scripts never parse Terraform
state or JSON; they source those env files. `INVENTORY_DIR` and `CLUSTER_ENV`
can override the paths for offline tests.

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
  -> per node: discover interface -> render patches -> gen config
make talos-apply
  -> talosctl apply-config --insecure to NODE_DHCP_IP
  -> wait for NODE_IP
make talos-bootstrap
  -> talosctl bootstrap on first control plane
  -> health loop
  -> talosctl kubeconfig
make flux-bootstrap
  -> flux bootstrap github (path kubernetes/clusters/main)
  -> create sops-age Secret
make garage-init
  -> DaemonSet rollout wait
  -> garage CLI: node id, layout assign/apply, bucket create, key import, bucket allow
```

## Flux object graph

```
GitRepository/flux-system
└── Kustomization/flux-system (bootstrap)
    └── Kustomization/cluster-settings (decrypt settings Secret)
        └── Kustomization/infra-controllers (wait=true)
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

- API VIP and ingress VIP are not node addresses and are outside DHCP.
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
- Garage schedules only on workers and uses hostPath.
- PSA `baseline` is the Talos default. `longhorn-system`, `metallb-system` and
  `garage` are privileged; `elasticsearch` is baseline because mmap is disabled
  and ECK's init containers are unprivileged.
- Every `${...}` token in `kubernetes/**/*.yaml` has a key in the settings
  Secret. `scripts/check.sh` enforces this after decryption.
- The settings Secret is in `flux-system`; components read it through
  `postBuild.substituteFrom`.
- The `cluster-settings` Kustomization must not consume the Secret it applies.
  That is why it exists as a separate Kustomization.
- SOPS files never appear in the repo without encryption.

## External dependencies and failure modes

| Dependency | Failure | Effect |
| --- | --- | --- |
| Proxmox API | token, network, task timeout | `make tf-apply` fails; VMs may be partially created |
| Image Factory | unavailable, wrong schematic | ISO download fails or extension missing; Longhorn/agent break |
| DHCP | absent on management network | maintenance mode unreachable; bootstrap stops |
| Cloudflare | token scope, API outage | wildcard certificate does not renew |
| Technitium DNS | TSIG mismatch, zone policy, server down | app records are not created or updated; public fallthrough is unaffected |
| GitHub | token, repo permissions | `flux bootstrap` fails |
| Garage | one node down | RF3 keeps data; layout may reshard after replacement |
| Longhorn | disk full, node down | PVCs degrade; database pods may not schedule |
| Operator | CRD/version mismatch | its CRs fail; first reconcile retries |

## Known design weaknesses

- Garage metadata (`/var/mnt/garage/meta`) has no off-site copy. If the metadata
  is lost, the S3 data is not recoverable even though it may still be on disk.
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
| VM sizing/IPs | `config/infrastructure.example.yaml`, encrypted copy |
| Disk identity (serials) | `config/infrastructure.example.yaml` + encrypted copy, `terraform/main.tf`, `talos/patches/worker.yaml.tmpl` |
| Talos version | encrypted infrastructure file, `README.md` version table |
| Image extensions | `talos/schematic.yaml`, then `make schematic` |
| Static networking / hostname / VIP | `talos/patches/*.tmpl` + `scripts/talos-config.sh` |
| Worker role labels | `scripts/label-workers.sh` + `Makefile` `workers-label` |
| Namespace admission labels | `kubernetes/infrastructure/controllers/namespaces.yaml` |
| Database storage class | `kubernetes/infrastructure/controllers/longhorn/storageclass-db.yaml`, `storage_class_db` in settings |
| Metrics API | `kubernetes/infrastructure/controllers/metrics-server/helmrelease.yaml` |
| Flux order | `kubernetes/clusters/main/*.yaml` |
| Cluster-wide defaults | settings Secret |
| Chart version | HelmRelease `version` |
| Backup schedule | settings Secret |
| New secret | `*.example.yaml` + `*.sops.yaml` + kustomization |
