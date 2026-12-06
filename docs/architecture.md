# Architecture

## Shapes and addresses

```
Proxmox VE
├── controller-1..3  Talos control plane   4 vCPU / 4 GiB / 40 GB scsi0
│                                         Talos API VIP on the management link
└── worker-1..3  Talos worker          6 vCPU / 24 GiB / 40 GB scsi0
                                          100 GB scsi1, serial talos-longhorn
                                            -> /var/mnt/longhorn
                                          500 GB scsi2, serial talos-garage
                                            -> /var/mnt/garage

Management network (bridge + optional VLAN)
  node addresses   DHCP leases, read from the QEMU guest agent into the inventory
  node DNS         A records created by the DHCP server; it hands out Technitium as DNS
  API VIP          Talos Layer2VIPConfig, announced by the control planes
  ingress VIP      MetalLB IPAddressPool, announced by the worker speakers
  S3 VIP           second MetalLB address, used by the Garage S3 Service

Kubernetes network
  pods      10.244.0.0/16 (configurable)
  services  10.96.0.0/12  (configurable)
  CNI       Talos Flannel with kube-network-policies
  proxy     kube-proxy, nftables mode (Talos default)
```

VIPs, CIDRs and names are examples. Replace them once in the encrypted files.

## Traffic flows

- The Kubernetes API: `kubectl` talks to the API VIP on port 6443. The VIP moves
  between control planes with the Talos Layer2 VIP implementation.
- Node addressing: the VMs use DHCP. Keep the six addresses stable in the DHCP
  server before `make talos-apply` (reservations are recommended); Terraform
  writes the address reported by the QEMU guest agent into the inventory. The
  DHCP server must hand out the Technitium address as DNS. Its A records for the
  node names are for operator access; bootstrap does not depend on them.
- Application ingress: A client resolves a hostname to the ingress VIP.
  MetalLB advertises that address from a worker, Traefik terminates TLS, and the
  router forwards to the Service.
- DNS for apps: ExternalDNS watches IngressRoutes and the annotated
  LoadBalancer Services. It writes A records to the Technitium Forwarder zone for
  `${domain}`. Technitium answers names locally; names without a local record
  follow the zone's `this-server` forwarder to public DNS.
- Certificates: Traefik serves a wildcard certificate held in the
  `traefik` namespace. cert-manager renews it with a DNS-01 challenge through
  the Cloudflare API. The S3 endpoint has its own `garage-s3` Certificate for
  `s3.${domain}` in the `garage` namespace, also issued through DNS-01. No
  inbound port is needed for validation.
- Application data: Applications use ClusterIP Services. Database traffic
  stays inside the cluster.
- S3 traffic: A client resolves `s3.${domain}` to the S3 VIP. MetalLB advertises
  that address from a worker, and the `garage-s3-public` Service forwards port
  443 to the nginx TLS sidecar on each Garage pod. The sidecar terminates TLS on
  8443 and proxies to Garage on `127.0.0.1:3900`. The object data is decrypted
  only inside the pod; there is no proxy hop on the cluster network. The Service
  accepts clients from the management and pod CIDRs only.
- Backups: Each data service uploads its own backup format to a dedicated
  Garage bucket through the S3 API. Garage keeps three copies of each object
  across the workers with replication factor 3. The buckets have no versioning
  and no Object Lock, so backups are mutable.

## Storage map

| Device | Talos view | Mount | Consumer |
| --- | --- | --- | --- |
| 40 GB OS disk | `/dev/sda` | Talos install target | Talos, etcd, kubelet, container images |
| 100 GB data disk | by-id symlink for serial `talos-longhorn` | `/var/mnt/longhorn` | Longhorn default disk; one replica for DB volumes, three for app volumes |
| 500 GB data disk | by-id symlink for serial `talos-garage` | `/var/mnt/garage` | Garage data and metadata (`data/`, `meta/`) |

Talos `UserVolumeConfig` documents create the two data partitions. The selectors
match `longhorn_serial` and `garage_serial` against the `/dev/disk/by-id`
symlinks rather than device names, so adding or reordering disks cannot swap the
volumes. The worker patch also bind-mounts both paths into the kubelet so
hostPath volumes resolve.

The 500 GB mount path, the Talos volume name and the Proxmox serial all use the
`garage` name. Renaming them on a running cluster is a maintenance-window
change: it touches the Talos user volume, the machine config and the Proxmox
disk serial at the same time. On a new cluster, set the names before the first
`make tf-apply`.

Longhorn points `defaultDataPath` at `/var/mnt/longhorn`, and its default disk
reservation is set to zero because the disk is dedicated.

There are two Longhorn StorageClasses. `longhorn` is the default class and keeps
three replicas for application volumes. `longhorn-db` keeps one replica for
database volumes because PostgreSQL, MariaDB, Elasticsearch and Valkey already
replicate their data. The database sizes add up to 195 GiB logical, about 65 GiB
per worker on the 100 GiB disks; keeping three Longhorn replicas there would
need 585 GiB across only 300 GiB of raw disk.

## Garage

Garage runs as a DaemonSet with one pod on each worker, three pods in total.
Each pod is a separate Garage node. `make garage-init` sorts the pods by node
name, assigns each one its own zone (`z1`, `z2`, `z3`), and applies a layout with
`garage_capacity` per node. The default capacity is 450G, which leaves room for
metadata and snapshots on the 500 GB disk.

The cluster uses `replication_factor = 3` with `consistency_mode = consistent`.
Every object has three copies on three zones, the write quorum is two, and the
read quorum is two. One worker can be lost without stopping writes; reads also
stay available. With two workers lost, one copy remains and there is no write
quorum, so S3 is unavailable until a second node returns or is replaced.

Garage has no separate metadata service. Each node keeps its metadata under
`/var/mnt/garage/meta` and snapshots it every 6 hours. If one node's
metadata is lost, the node rebuilds it from the other two. The chart creates no
admin Service, and the admin API binds to `127.0.0.1` inside each pod, so only
the garage CLI run through `kubectl exec` can reach it.

The buckets are `postgres-backups`, `mariadb-backups`,
`elasticsearch-snapshots`, `valkey-backups` and `longhorn-backups`. Garage keys
are bucket-scoped, and `make garage-init` imports each client's existing access
key and secret from its SOPS-encrypted Secret. Garage has no IAM and no admin
key. The five buckets have no versioning and no Object Lock.

Ente and Seafile are not deployed. Garage supports SigV4, path-style addressing,
presigned URLs, multipart uploads and CORS, which is what both applications
need. Ente hands presigned URLs to its clients, so those clients must reach
`s3.${domain}` directly. The Service currently allows only the management and
pod CIDRs; phones outside that network need a VPN or a deliberate widening of
the source ranges.

## Node labels and pod admission

Workers need a worker role label because the MetalLB speaker, Longhorn
components and Garage all select it. Talos does not add a role label to workers,
and the kubelet identity cannot add one: Kubernetes NodeRestriction rejects
`node-role.kubernetes.io/*` labels when a node applies them.
`scripts/label-workers.sh` applies the label with the admin kubeconfig.
`make talos-bootstrap` calls it after fetching the kubeconfig, and
`make talos-apply` calls it for workers added later. Talos only removes labels it
owns, so this label survives reconciliation. Control planes receive their role
label through Talos's control-plane client.

Talos sets Pod Security Admission to enforce `baseline` by default, with
`warn: restricted`, and exempts only `kube-system`. Three namespaces need the
privileged label:

- `longhorn-system` for Longhorn's privileged components.
- `metallb-system` because the speaker uses host networking and adds `NET_RAW`.
- `garage` because Garage writes its node-local metadata and data through
  `hostPath` volumes, and the baseline profile forbids `hostPath`. The
  containers themselves stay hardened: Garage runs as root only to write the
  root-owned disk, drops all capabilities, and uses a read-only root
  filesystem, and the nginx sidecar runs unprivileged.

`elasticsearch` stays at `baseline`. ECK's prepare-fs and keystore init
containers do not require privileged admission, and the Elasticsearch resource
disables mmap. If mmap is re-enabled with a privileged sysctl init container,
the namespace must be changed to privileged.

## GitOps layout

Flux is installed with `flux bootstrap github`. It reconciles five
Kustomizations in order:

```
cluster-settings   Secret/cluster-settings from config/gitops/settings.sops.yaml
cluster-secrets    Secret/cluster-secrets from config/secrets/secrets.sops.yaml
       |
       v
infra-controllers  namespaces, HelmRepositories, MetalLB, cert-manager,
       |           Longhorn, CNPG, Barman plugin, MariaDB operator, ECK,
       |           metrics-server
       v
infra-services     pool and advertisement, ClusterIssuer, wildcard Certificate,
       |           Traefik, Garage, its S3 Certificate and Service, PostgreSQL,
       |           MariaDB, Elasticsearch, Valkey, backup schedules
       v
apps               demo whoami application
```

The `cluster-settings` and `cluster-secrets` Kustomizations declare
`decryption.provider: sops` with the `sops-age` Secret. `infra-controllers`,
`infra-services` and `apps` receive both Secrets through
`postBuild.substituteFrom`. A change to either Secret does not automatically
re-run dependents, so the repository provides `make flux-reconcile` to replay
the chain.

HelmReleases live in the `flux-system` namespace and use `targetNamespace` to
place workloads. This keeps cross-release `dependsOn` references simple:
cert-manager is ready before the Barman plugin is installed, and
`mariadb-operator-crds` is ready before the MariaDB operator.

The Garage layout is not part of the GitOps graph. The chart has no declarative
layout resource, so `make garage-init` runs the Garage CLI in a pod after Flux
has created the DaemonSet. Rerun it after a worker is added or replaced.

## Ingress and certificates

MetalLB runs in L2 mode. The speaker is pinned to workers
(`node-role.kubernetes.io/worker`) and advertises a pool with the ingress VIP and
the S3 VIP. Traefik requests the ingress address with the
`metallb.io/loadBalancerIPs` annotation and serves the default TLS store from
the `cluster-wildcard-tls` Secret. The `garage-s3-public` Service requests the S3
address and targets the TLS sidecar on port 8443.

The `ClusterIssuer` uses the Cloudflare API token from the `cert-manager`
namespace. The wildcard `Certificate` lists `${domain}` and `*.${domain}`. The
Garage `Certificate` is named `garage-s3`, lives in the `garage` namespace, and
lists `s3.${domain}`. Its Secret is `garage-s3-tls`. A DNS-01 challenge is
required for both, which is why the Cloudflare integration exists.

ExternalDNS watches IngressRoutes through the `traefik-proxy` source and
annotated LoadBalancer Services through the `service` source. Each IngressRoute
carries `external-dns.kubernetes.io/target: ${ingress_vip}` because the resource
has no load balancer status. The Garage Service carries
`external-dns.alpha.kubernetes.io/hostname: s3.${domain}`. ExternalDNS stores
record ownership in TXT records, sends RFC 2136 updates with a TSIG key to the
Technitium Forwarder zone for `${domain}`, and reads existing records with AXFR.
Removing an IngressRoute or the Garage Service removes its record.

The ExternalDNS HelmRelease is committed with `dry-run: true`. The operator must
remove that flag and set `logLevel` to `info` during bootstrap before
`s3.${domain}` or any app record is created.

Technitium keeps the zone's `this-server` forwarder, so names without a local
record still resolve through public DNS. The public Cloudflare zone remains the
authority for external clients and for the DNS-01 certificates. The DHCP server
hands out the Technitium address as DNS, so pods resolve `s3.${domain}`.

## Data services

| Service | Operator or chart | Availability | Backup target |
| --- | --- | --- | --- |
| PostgreSQL | CloudNativePG + Barman Cloud plugin | 3 instances, Streaming replication | Garage bucket `postgres-backups` |
| MariaDB | mariadb-operator | 3 instances, async replication | Garage bucket `mariadb-backups` |
| Elasticsearch | ECK | 3 master/data nodes | Garage bucket `elasticsearch-snapshots` |
| Valkey | valkey-helm | 3 pods (1 primary, 2 replicas), 3 Sentinels, HAProxy write endpoint | Garage bucket `valkey-backups` |
| Longhorn | Longhorn | 1 replica for database volumes, 3 for app volumes | Garage bucket `longhorn-backups` |

PostgreSQL uses the plugin API: an `ObjectStore` named `garage` describes the
S3 endpoint and credentials, and the Cluster enables WAL archiving through the
plugin. MariaDB uses `PhysicalBackup` with `mariadb-backup`. Elasticsearch has
no snapshot repository field in its CRD, so a CronJob registers the `garage`
repository and a `garage-daily` SLM policy through the Elasticsearch API. Valkey
has no backup feature in the chart, so a CronJob dumps RDB from the HAProxy write
endpoint and uploads it with rclone.

The Longhorn backup target is configured even though database PVCs have their
own native backups. It gives you a place to store Longhorn volume backups and
keeps the target ready for future volumes.

All five backup buckets are mutable. Garage has no versioning and no Object
Lock, so a compromised backup key can delete or overwrite the backups it can
reach. The off-site restic export described in
[backup-restore.md](backup-restore.md) is the only immutability and off-site
layer, and it is not implemented in this build.

metrics-server runs in `kube-system` and uses `--kubelet-insecure-tls` because
Talos kubelet serving certificates are not trusted by metrics-server. It feeds
`kubectl top`; there is no alerting layer.

## Decisions and reasons

Terraform only manages VMs. Talos configuration and etcd bootstrap are done
with `talosctl` scripts. This keeps the cluster PKI out of Terraform state and
avoids provider-managed config drift for resources that are not VMs.

Flannel instead of Cilium. Talos ships Flannel, kube-network-policies is
enabled, and MetalLB L2 works without extra CNI integration. Cilium would be a
reasonable alternative but changes the kube-proxy and network policy story.

MetalLB L2 instead of BGP. The Proxmox network does not provide BGP, and the
two VIPs do not need it. The speaker is restricted to workers.

Wildcard certificate for ingress. One DNS-01 wildcard avoids per-host ACME
orders and keeps the Traefik configuration small. The S3 endpoint has a
separate certificate because it is served by Garage's TLS sidecar, not Traefik.

Garage as the object store. One pod per worker maps cleanly to three zones, and
a replication factor of 3 with consistent quorum keeps writes available through
a single worker loss. Garage needs no separate metadata service, and its keys
are bucket-scoped, so each client reaches only its own bucket. The trade-off is
no versioning and no Object Lock: backups are mutable, and off-site restic is
the only protection against deletion or a lost cluster.

TLS at the storage. Garage's S3 listener is plain HTTP. Each pod runs an
nginx-unprivileged sidecar that terminates TLS with the `garage-s3-tls` Secret
and proxies to `127.0.0.1:3900`. This keeps the dedicated S3 VIP, avoids a
decryption hop on the cluster network, and reuses cert-manager.

S3 credentials are per client. Each backup client has its own key, scoped to its
own bucket by `make garage-init`. `config/secrets/secrets.sops.yaml` is the
source of truth; Flux substitutes it into each client Secret, and the keys are
imported once and keep their values across re-runs.

ECK without StackConfigPolicy. Snapshot lifecycle policies through
`StackConfigPolicy` require an Enterprise license. The CronJob uses the public
API instead.

Valkey with Sentinel and HAProxy. Sentinel gives failover, and the chart's
HAProxy Deployment provides a single write endpoint so applications do not need
Sentinel-aware clients. Without HAProxy the chart would load balance across
replicas, which breaks writes.

## Failure domains

- One worker lost: Longhorn rebuilds replicas, Garage keeps two of three copies
  and retains write quorum, so S3 reads and writes continue, PostgreSQL,
  MariaDB and Elasticsearch lose one member, and Valkey fails over.
- Two workers lost: Longhorn application volumes are down to one copy and may
  not rebuild until a node returns, Garage has one copy left and loses write
  quorum so S3 is unavailable, and the three-instance data services are down to
  one instance.
- One control plane lost: the API VIP moves and etcd keeps quorum.
- Two control planes lost: etcd loses quorum, so the Kubernetes API stops
  accepting writes while running pods keep serving.
- One Proxmox host lost: affected VMs must be restored or reprovisioned. Local
  data on that host is gone unless it is on a shared Proxmox datastore.
- The Garage data and the backups it holds both live on the worker disks. Losing
  the cluster loses the backups as well as the services. Garage metadata is
  snapshotted per node, but a snapshot on the same disk and the same cluster is
  not an off-site copy. The off-site restic export, still not implemented, is
  the mitigation.

## Non-goals

Monitoring, alerting, log aggregation, public Cloudflare DNS automation, image
update automation, network policies beyond the CNI defaults, and the restic
off-site export are outside this build. See
[backup-restore.md](backup-restore.md) for the planned restic design.
