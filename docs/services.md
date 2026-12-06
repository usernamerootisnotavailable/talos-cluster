# Using the platform services

The cluster exposes the data services inside the cluster over ClusterIP
Services. Applications run in their own namespaces and connect with DNS names.
Nothing is published through Traefik unless you add an Ingress or IngressRoute.

## Endpoints

| Service | In-cluster address | Notes |
| --- | --- | --- |
| PostgreSQL read/write | `postgres-rw.postgres.svc.cluster.local:5432` | CNPG primary Service |
| PostgreSQL read-only | `postgres-ro.postgres.svc.cluster.local:5432` | Replica Service |
| MariaDB primary | `mariadb-primary.mariadb.svc.cluster.local:3306` | Confirm with `kubectl -n mariadb get svc` |
| MariaDB secondary | `mariadb-secondary.mariadb.svc.cluster.local:3306` | Read traffic |
| Elasticsearch | `elasticsearch-es-http.elasticsearch.svc.cluster.local:9200` | HTTPS with ECK self-signed certificate |
| Valkey write and read | `valkey-haproxy.valkey.svc.cluster.local:6379` | HAProxy tracks the current master |
| Valkey read traffic | `valkey-read.valkey.svc.cluster.local:6379` | Load-balanced across all Valkey pods, including the primary; not write-blocked |
| Valkey Sentinel | `valkey-sentinel.valkey.svc.cluster.local:26379` | For Sentinel-aware clients |
| Garage S3 | `https://s3.${domain}` | TLS, path-style S3, region `${s3_region}` |

Service names depend on the release names in the manifests. If a name does not
resolve, list the Services in the namespace:

```bash
kubectl -n mariadb get svc
kubectl -n valkey get svc
```

## Reading credentials

Each service stores its users in a SOPS-encrypted Secret. Read the value from the
cluster when you need to connect:

```bash
# PostgreSQL application user
kubectl -n postgres get secret postgres-app -o go-template='{{index .data "username" | base64decode}}{{"\n"}}{{index .data "password" | base64decode}}{{"\n"}}'

# MariaDB application user
kubectl -n mariadb get secret mariadb-app -o go-template='{{index .data "password" | base64decode}}{{"\n"}}'

# Valkey default ACL user
kubectl -n valkey get secret valkey-auth -o go-template='{{index .data "default" | base64decode}}{{"\n"}}'

# Elasticsearch elastic user
kubectl -n elasticsearch get secret elasticsearch-es-elastic-user -o go-template='{{index .data "elastic" | base64decode}}{{"\n"}}'
```

Do not copy these values into a plaintext manifest. Add an application secret to
`config/secrets/secrets.sops.yaml.example`, run `make secrets-init` to generate it
or `sops edit config/secrets/secrets.sops.yaml` to set it, and use `${key}` in an
application Secret template. The `apps` Kustomization substitutes the decrypted
value before applying it.

## PostgreSQL

Connect with the application user:

```bash
kubectl -n postgres port-forward svc/postgres-rw 5432:5432
psql "host=127.0.0.1 port=5432 dbname=app user=app"
```

For a new application, create its own database and user:

```sql
CREATE ROLE myapp LOGIN PASSWORD 'generated-secret';
CREATE DATABASE myapp OWNER myapp;
REVOKE ALL ON DATABASE myapp FROM PUBLIC;
```

Store the password in `config/secrets/secrets.sops.yaml` and use `${key}` in the
application Secret template. The CNPG Cluster only bootstraps the `app` user from
`postgres-app`; additional users are ordinary SQL objects.

WAL archiving and base backups are configured through the Barman Cloud plugin.
See [backup-restore.md](backup-restore.md).

## MariaDB

The operator exposes CRDs for databases, users and grants. A downstream
application usually gets three objects in the `mariadb` namespace:

```yaml
apiVersion: k8s.mariadb.com/v1alpha1
kind: Database
metadata:
  name: myapp
  namespace: mariadb
spec:
  mariaDbRef:
    name: mariadb
  name: myapp
  characterSet: utf8mb4
  collate: utf8mb4_unicode_ci
---
apiVersion: k8s.mariadb.com/v1alpha1
kind: User
metadata:
  name: myapp
  namespace: mariadb
spec:
  mariaDbRef:
    name: mariadb
  name: myapp
  host: "%"
  passwordSecretKeyRef:
    name: myapp-password
    key: password
  maxUserConnections: 50
---
apiVersion: k8s.mariadb.com/v1alpha1
kind: Grant
metadata:
  name: myapp
  namespace: mariadb
spec:
  mariaDbRef:
    name: mariadb
  privileges:
    - ALL PRIVILEGES
  database: myapp
  table: "*"
  username: myapp
  host: "%"
```

`myapp-password` is a Secret template in the `mariadb` namespace. Add
`myapp_password` to `config/secrets/secrets.sops.yaml.example`, use
`${myapp_password}` in the template, and add the template to the services
`kustomization.yaml`. `make secrets-init` fills the generated value.

Async replication is still labelled alpha by the operator. If you need a
synchronous multi-primary setup, enable `galera` on the MariaDB resource instead
and keep three replicas. That is a larger change and is not part of the default
build.

## Elasticsearch

ECK creates a self-signed CA. Fetch it for clients that verify TLS:

```bash
kubectl -n elasticsearch get secret elasticsearch-es-http-certs-public \
  -o go-template='{{index .data "ca.crt" | base64decode}}' > /tmp/es-ca.crt
curl --cacert /tmp/es-ca.crt -u "elastic:$(kubectl -n elasticsearch get secret elasticsearch-es-elastic-user -o go-template='{{index .data "elastic" | base64decode}}')" \
  https://elasticsearch-es-http.elasticsearch.svc.cluster.local:9200/_cluster/health
```

Applications that do not want to manage the CA can use the CA bundle from that
Secret in their own TLS configuration. Do not disable verification outside local
debugging.

The snapshot repository and lifecycle policy are managed by the
`elasticsearch-snapshot-setup` CronJob. It runs every hour, registers the
`garage` repository, verifies it, and creates the `garage-daily` SLM policy.
Inspect failures with:

```bash
kubectl -n elasticsearch get cronjob elasticsearch-snapshot-setup
kubectl -n elasticsearch logs job/<job-name>
```

## Valkey

Use `valkey-haproxy` for both reads and writes:

```bash
kubectl -n valkey port-forward svc/valkey-haproxy 6379:6379
valkey-cli -a '<password from valkey-auth/default>' ping
```

HAProxy checks Sentinel and forwards to the current master, so ordinary
applications do not need Sentinel support. Applications that want read traffic
spread across all Valkey pods can use `valkey-read`; it includes the primary and
does not block writes. Sentinel-aware clients can use the Sentinel Service.

The chart configures one ACL user, `default`, with full permissions. For a
downstream application, add a narrower ACL user through the chart values or the
`ACL SETUSER` command, and store its password in `config/secrets/secrets.sops.yaml`
under a `${key}` placeholder in the application Secret template. Remember that
ACL changes made at runtime are lost when a pod restarts unless they are part of
the chart values.

## Garage S3

Garage is the S3 endpoint for backups and for the future Ente/Seafile
workloads. It uses path-style addressing with the region in `s3_region`. Each Garage
pod terminates TLS with an nginx sidecar, so the S3 VIP has end-to-end TLS
without a proxy hop on the cluster network.

```bash
AWS_ACCESS_KEY_ID=<access-key-id> \
AWS_SECRET_ACCESS_KEY=<secret-access-key> \
aws --endpoint-url https://s3.${domain} s3 ls
```

Run that from the management network; `s3.${domain}` resolves through Technitium
to the S3 VIP. The certificate is public, so no CA bundle is needed. The Service
allows only the management and pod CIDRs.

`make garage-init` creates the five backup buckets and imports each client key
from its Secret: `postgres-backups`, `mariadb-backups`,
`elasticsearch-snapshots`, `valkey-backups` and `longhorn-backups`. Keys are
bucket-scoped; Garage has no IAM and no admin key. The buckets have no
versioning and no Object Lock, so a compromised backup key can read, overwrite
or delete the objects in its own bucket. The keys are imported with read and
write permission only, so a client key cannot delete the bucket itself or reach
another bucket. The planned off-site restic export in
[backup-restore.md](backup-restore.md) is the only immutability layer, and it is
not implemented in this build.

To add an application bucket:

1. Create the bucket and a key with the Garage CLI, or extend
   `scripts/garage-init.sh` and rerun it.
2. Add the key to `config/secrets/secrets.sops.yaml.example` and use it in the
   application Secret template.
3. Grant the key access to that bucket only. Garage keys are bucket-scoped, so
   there is no policy document to maintain.

Ente and Seafile are not deployed in this build. Garage supports SigV4,
path-style addressing, presigned URLs, multipart uploads and CORS, which is what
both applications need. Ente hands presigned URLs to its clients, so those
clients must reach `s3.${domain}` directly. The Service currently allows only the
management and pod CIDRs; phones outside that network need a VPN or a deliberate
widening. Seafile uses the S3 endpoint only from its server, so it does not need
client access.

The ExternalDNS HelmRelease is committed with `dry-run: true`. Until the operator
removes that flag, `s3.${domain}` is not created in Technitium and none of these
commands resolve.

## Ingress and certificates

The wildcard certificate covers `${domain}` and `*.${domain}`. Traefik's default
TLS store uses it, so an IngressRoute only needs `tls: {}`:

```yaml
apiVersion: traefik.io/v1alpha1
kind: IngressRoute
metadata:
  name: myapp
  namespace: myapp
  annotations:
    external-dns.kubernetes.io/target: ${ingress_vip}
spec:
  entryPoints:
    - websecure
  routes:
    - match: Host(`myapp.example.com`)
      kind: Rule
      services:
        - name: myapp
          port: 80
  tls: {}
```

The annotation is required. ExternalDNS reads the `Host()` rule and uses the
annotation as the record target because an IngressRoute has no load balancer
status. Without it, no record is created.

A standard Kubernetes Ingress can also be used. Add the cert-manager annotation
if you want a per-host certificate instead of the wildcard:

```yaml
metadata:
  annotations:
    cert-manager.io/cluster-issuer: letsencrypt
spec:
  tls:
    - hosts:
        - myapp.example.com
      secretName: myapp-tls
```

Per-host certificates use the same ClusterIssuer and therefore the same
Cloudflare token. ExternalDNS only watches IngressRoutes, so a standard Ingress
needs a manual DNS record.

## Resource planning

The three workers have 24 GiB each. The default requests leave room for the
system and for applications, but the database limits are deliberately modest.
Adjust the requests and limits in the HelmRelease or CR manifests, and the sizes
in the settings Secret, to match your workload.

Database volumes use the one-replica `longhorn-db` class. The current sizes are
3x20 GiB PostgreSQL + 3x20 GiB MariaDB + 3x20 GiB Elasticsearch + 3x5 GiB
Valkey = 195 GiB across the cluster, about 65 GiB per worker on the 100 GB
Longhorn disks. PostgreSQL, MariaDB, Elasticsearch and Valkey replicate the data
themselves, so a single Longhorn copy is enough. A node loss therefore takes one
database instance's volume with it; the remaining instances keep quorum and the
operator rebuilds the missing instance when the node returns or is replaced.

App PVCs use the default `longhorn` StorageClass with three replicas. For those,
every worker stores a replica of every volume; keep the total app PVC size below
the per-worker disk size. If you need more room, grow `worker.longhorn_disk_gb`
or reduce the volume sizes before relying on the cluster for real data.

Garage uses the 500 GB worker disks, not Longhorn. With `garage_capacity` at
450G per node and replication factor 3, the effective S3 capacity is about
450 GB. The five backup buckets live on the same disks, so size them against the
expected database and index growth.
