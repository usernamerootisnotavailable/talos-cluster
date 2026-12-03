# Architecture

## Shapes and addresses

```
Proxmox VE
├── cp-1..3      Talos control plane   4 vCPU / 4 GiB / 40 GB scsi0
│                                         Talos API VIP on the management link
└── worker-1..3  Talos worker          6 vCPU / 24 GiB / 40 GB scsi0
                                          100 GB scsi1, serial talos-longhorn
                                            -> /var/mnt/longhorn
                                          500 GB scsi2, serial talos-garage
                                            -> /var/mnt/garage

Management network (bridge + optional VLAN)
  node addresses   configured in config/infrastructure.sops.yaml
  API VIP          Talos Layer2VIPConfig, announced by the control planes
  ingress VIP      MetalLB IPAddressPool, announced by the worker speakers

Kubernetes network
  pods      10.244.0.0/16 (configurable)
  services  10.96.0.0/12  (configurable)
  CNI       Talos Flannel with kube-network-policies
  proxy     kube-proxy, nftables mode (Talos default)
```

All addresses are examples. Replace them once in the encrypted files.

## Traffic flows

- The Kubernetes API: `kubectl` talks to the API VIP on port 6443. The VIP moves
  between control planes with the Talos Layer2 VIP implementation.
- Application ingress: A client resolves a hostname to the ingress VIP.
  MetalLB advertises that address from a worker, Traefik terminates TLS, and the
  router forwards to the Service.
- DNS for apps: ExternalDNS watches IngressRoutes and writes A records to the
  Technitium Forwarder zone for `${domain}`. Technitium answers app names
  locally; names without a local record follow the zone's `this-server`
  forwarder to public DNS.
- Certificates: Traefik serves a wildcard certificate held in the
  `traefik` namespace. cert-manager renews it with a DNS-01 challenge through
  the Cloudflare API. No inbound port is needed for validation.
- Application data: Applications use ClusterIP Services. Database traffic
  stays inside the cluster. Garage exposes an in-cluster S3 endpoint on port
  3900 and a web endpoint on 3902.
- Backups: Each data service uploads its own backup format to a dedicated
  Garage bucket through the S3 API. Garage writes blocks to the local disk on
  the worker that hosts the bucket's shard.

## Storage map

| Device | Talos view | Mount | Consumer |
| --- | --- | --- | --- |
| 40 GB OS disk | `/dev/sda` | Talos install target | Talos, etcd, kubelet, container images |
| 100 GB data disk | by-id symlink for serial `talos-longhorn` | `/var/mnt/longhorn` | Longhorn default disk; one replica for DB volumes, three for app volumes |
| 500 GB data disk | by-id symlink for serial `talos-garage` | `/var/mnt/garage` | Garage meta and data hostPath |

Talos `UserVolumeConfig` documents create the two data partitions. The selectors
match `longhorn_serial` and `garage_serial` against the `/dev/disk/by-id`
symlinks rather than device names, so adding or reordering disks cannot swap the
volumes. The worker patch also bind-mounts both paths into the kubelet so
hostPath volumes resolve.
Longhorn points `defaultDataPath` at `/var/mnt/longhorn`, and its default disk
reservation is set to zero because the disk is dedicated. Garage mounts
`/var/mnt/garage/meta` and `/var/mnt/garage/data` directly.

There are two Longhorn StorageClasses. `longhorn` is the default class and keeps
three replicas for application volumes. `longhorn-db` keeps one replica for
database volumes because PostgreSQL, MariaDB, Elasticsearch and Valkey already
replicate their data. The database sizes add up to 195 GiB logical, about 65 GiB
per worker on the 100 GiB disks; keeping three Longhorn replicas there would need
1.44 TiB across only 300 GiB of raw disk.

Garage runs as UID 0 inside its container. The chart cannot inject a chown init
container, and hostPath directories created by the kubelet are root-owned. The
container drops all capabilities and keeps a read-only root filesystem. The
alternative would be a privileged preparation DaemonSet or a local-path
provisioner, both of which add more moving parts for the same result.

## Node labels and pod admission

Workers need a worker role label because the MetalLB speaker, Longhorn components
and Garage all select it. Talos does not add a role label to workers, and the
kubelet identity cannot add one: Kubernetes NodeRestriction rejects
`node-role.kubernetes.io/*` labels when a node applies them. `scripts/label-workers.sh`
applies the label with the admin kubeconfig. `make talos-bootstrap` calls it
after fetching the kubeconfig, and `make talos-apply` calls it for workers added
later. Talos only removes labels it owns, so this label survives reconciliation.
Control planes receive their role label through Talos's control-plane client.

Talos sets Pod Security Admission to enforce `baseline` by default, with
`warn: restricted`, and exempts only `kube-system`. Three namespaces need the
privileged label:

- `longhorn-system` for Longhorn's privileged components.
- `metallb-system` because the speaker uses host networking and adds `NET_RAW`.
- `garage` because it mounts its data disk with hostPath.

`elasticsearch` stays at `baseline`. ECK's prepare-fs and keystore init
containers do not require privileged admission, and the Elasticsearch resource
disables mmap. If mmap is re-enabled with a privileged sysctl init container,
the namespace must be changed to privileged.

## GitOps layout

Flux is installed with `flux bootstrap github`. It reconciles four
Kustomizations in order:

```
cluster-settings   Secret/cluster-settings from settings.sops.yaml
       |
infra-controllers  namespaces, HelmRepositories, MetalLB, cert-manager,
       |           Longhorn, CNPG, Barman plugin, MariaDB operator, ECK,
       |           metrics-server
       v
infra-services     pool and advertisement, ClusterIssuer, wildcard Certificate,
       |           Traefik, Garage, PostgreSQL, MariaDB, Elasticsearch, Valkey,
       |           backup schedules
       v
apps               demo whoami application
```

Every Kustomization that carries encrypted manifests declares
`decryption.provider: sops` with the `sops-age` Secret. `infra-controllers`,
`infra-services` and `apps` receive `cluster-settings` through
`postBuild.substituteFrom`. A change to the settings Secret does not
automatically re-run dependents, so the repository provides
`make flux-reconcile` to replay the chain.

HelmReleases live in the `flux-system` namespace and use `targetNamespace` to
place workloads. This keeps cross-release `dependsOn` references simple:
cert-manager is ready before the Barman plugin is installed, and
`mariadb-operator-crds` is ready before the MariaDB operator.

## Ingress and certificates

MetalLB runs in L2 mode. The speaker is pinned to workers
(`node-role.kubernetes.io/worker`) and advertises one `/32` pool that contains
the ingress VIP. Traefik requests that address with the
`metallb.io/loadBalancerIPs` annotation and serves the default TLS store from
the `cluster-wildcard-tls` Secret.

The `ClusterIssuer` uses the Cloudflare API token from the `cert-manager`
namespace. The wildcard `Certificate` lists `${domain}` and `*.${domain}`. A
DNS-01 challenge is required for the wildcard, which is why the Cloudflare
integration exists.

ExternalDNS watches IngressRoutes through the `traefik-proxy` source. Each
IngressRoute carries `external-dns.kubernetes.io/target: ${ingress_vip}`
because the resource has no load balancer status. ExternalDNS stores record
ownership in TXT records, sends RFC 2136 updates with a TSIG key to the
Technitium Forwarder zone for `${domain}`, and reads existing records with
AXFR. Removing an IngressRoute removes its record.

Technitium keeps the zone's `this-server` forwarder, so names without a local
record still resolve through public DNS. The public Cloudflare zone remains the
authority for external clients and for the DNS-01 wildcard certificate.

## Data services

| Service | Operator or chart | Availability | Backup target |
| --- | --- | --- | --- |
| PostgreSQL | CloudNativePG + Barman Cloud plugin | 3 instances, Streaming replication | Garage bucket `postgres-backups` |
| MariaDB | mariadb-operator | 3 instances, async replication | Garage bucket `mariadb-backups` |
| Elasticsearch | ECK | 3 master/data nodes | Garage bucket `elasticsearch-snapshots` |
| Valkey | valkey-helm | primary, 2 replicas, 3 Sentinels, HAProxy write endpoint | Garage bucket `valkey-backups` |
| Longhorn | Longhorn | 1 replica for database volumes, 3 for app volumes | Garage bucket `longhorn-backups` |

PostgreSQL uses the plugin API: an `ObjectStore` describes the Garage endpoint
and credentials, and the Cluster enables WAL archiving through the plugin.
MariaDB uses `PhysicalBackup` with `mariadb-backup`. Elasticsearch has no
snapshot repository field in its CRD, so a CronJob registers the repository and
an SLM policy through the Elasticsearch API. Valkey has no backup feature in the
chart, so a CronJob dumps RDB from the HAProxy write endpoint and uploads it with
rclone.

The Longhorn backup target is configured even though database PVCs have their
own native backups. It gives you a place to store Longhorn volume backups and
keeps the target ready for future volumes.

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

MetalLB L2 instead of BGP. The Proxmox network does not provide BGP, and a
single ingress VIP does not need it. The speaker is restricted to workers.

Wildcard certificate. One DNS-01 wildcard avoids per-host ACME orders and
keeps the Traefik configuration small. Individual `Certificate` resources can be
added later if you need different names or issuers.

Garage layout is a scripted one-time step. Garage has no declarative layout
in the chart or in its API that the project documents as stable, and the
third-party operator is not mature enough for this repository. The
`garage-init` script is idempotent and uses the official CLI.

ECK without StackConfigPolicy. Snapshot lifecycle policies through
`StackConfigPolicy` require an Enterprise license. The CronJob uses the public
API instead.

Valkey with Sentinel and HAProxy. Sentinel gives failover, and the chart's
HAProxy Deployment provides a single write endpoint so applications do not need
Sentinel-aware clients. Without HAProxy the chart would load balance across
replicas, which breaks writes.

## Failure domains

- One worker lost: Longhorn rebuilds replicas, Garage loses one shard copy (RF3
  keeps data available), PostgreSQL/MariaDB/Elasticsearch lose one member, Valkey
  fails over.
- One control plane lost: the API VIP moves, etcd keeps quorum.
- One Proxmox host lost: affected VMs must be restored or reprovisioned. Local
  data on that host is gone unless it is on a shared Proxmox datastore.
- Garage is not a WORM target. It has no object versioning or object lock, so a
  compromised credential can delete backups. The planned restic export to
  offline drives is the mitigation.

## Non-goals

Monitoring, alerting, log aggregation, automated DNS record management, image
update automation, network policies beyond the CNI defaults, and the restic
off-site export are outside this build. See
[backup-restore.md](backup-restore.md) for the planned restic design.
