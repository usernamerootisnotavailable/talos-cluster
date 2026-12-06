# Backup and restore

## Backup matrix

| Service | Backup method | Garage bucket | Schedule setting | Retention |
| --- | --- | --- | --- | --- |
| PostgreSQL | Barman Cloud plugin, WAL plus base backups | `postgres-backups` | `postgres_backup_schedule` | `postgres_backup_retention` |
| MariaDB | `mariadb-backup` physical, via `PhysicalBackup` | `mariadb-backups` (prefix `physical`) | `mariadb_backup_schedule` | `mariadb_backup_retention` |
| Elasticsearch | Snapshot API, SLM policy `garage-daily` | `elasticsearch-snapshots` (base path `snapshots`) | `elasticsearch_backup_schedule` | `elasticsearch_backup_retention` |
| Valkey | RDB dump and rclone upload | `valkey-backups` (prefix `rdb`) | `valkey_backup_schedule` | `valkey_backup_retention` |
| Longhorn | Volume backups to the default backup target | `longhorn-backups` | no recurring job by default | configured on the job |

Database PVCs use the one-replica `longhorn-db` class. A node loss takes that
database instance's volume with it; the remaining instances keep quorum and the
operator rebuilds the lost instance. The native service backups below are the
recovery path. Longhorn volume backups are optional for database PVCs.

Garage has no bucket versioning and no Object Lock. Every object in these
buckets can be overwritten or deleted by a client with write access. The off-site
restic export would be the only immutable copy, and it is not implemented in
this build.

The schedules use the syntax of their own system:

- CNPG `ScheduledBackup`: six fields, seconds first.
- MariaDB `PhysicalBackup`: five fields.
- Elasticsearch SLM: six fields, Quartz style (`?` is allowed).
- Kubernetes CronJob for Valkey: five fields.

Change them in the settings Secret, reconcile, and check the object in the
cluster.

## Checking backups

List objects with the S3 endpoint from `cluster-settings` and the key from the
matching service Secret:

```bash
AWS_ACCESS_KEY_ID=<access-key> AWS_SECRET_ACCESS_KEY=<secret> \
  aws --endpoint-url https://s3.<domain> s3 ls s3://postgres-backups/
```

`make s3-check` runs the same access and object tests against a temporary pod.
The service's own status is the better signal for whether a backup completed:

```bash
kubectl -n postgres get backup -o wide
kubectl -n mariadb get physicalbackup
kubectl -n elasticsearch get cronjob
kubectl -n valkey get cronjob
```

The five buckets are created and their client keys imported by
`make garage-init`. After a cluster rebuild, run that target before expecting
any backup client to work.

## Triggering a backup manually

PostgreSQL:

```bash
cat <<'EOF' | kubectl -n postgres create -f -
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: postgres-manual
spec:
  cluster:
    name: postgres
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
EOF
```

MariaDB:

```bash
kubectl -n mariadb patch physicalbackup mariadb-daily --type merge \
  -p "{\"spec\":{\"schedule\":{\"onDemand\":\"manual-$(date +%s)\"}}}"
```

Elasticsearch (register or refresh the repository first, then execute SLM):

```bash
kubectl -n elasticsearch create job --from=cronjob/elasticsearch-snapshot-setup \
  "es-setup-$(date +%s)"
kubectl -n elasticsearch port-forward svc/elasticsearch-es-http 9200:9200
# In another shell
PW=$(kubectl -n elasticsearch get secret elasticsearch-es-elastic-user -o go-template='{{index .data "elastic" | base64decode}}')
curl -k -u "elastic:$PW" -X POST https://127.0.0.1:9200/_slm/policy/garage-daily/_execute
```

Valkey:

```bash
kubectl -n valkey create job --from=cronjob/valkey-rdb-backup "valkey-rdb-$(date +%s)"
```

Longhorn: create a `RecurringJob` in `longhorn-system` with `task: backup`, then
attach it to volumes through labels. Database PVCs already have native backups,
so a Longhorn job is optional.

## Restoring PostgreSQL

The Barman plugin restores into a new Cluster. Create the `garage` ObjectStore
and the credential Secret in the target namespace, then create a Cluster that
points at the original backup path:

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: postgres-restore
  namespace: postgres
spec:
  instances: 3
  imageName: ghcr.io/cloudnative-pg/postgresql:18.7
  storage:
    storageClass: longhorn-db
    size: 20Gi
  bootstrap:
    recovery:
      source: garage
  externalClusters:
    - name: garage
      serverName: postgres
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: garage
  plugins:
    - name: barman-cloud.cloudnative-pg.io
      isWALArchiver: true
      parameters:
        barmanObjectName: garage
```

`serverName` must match the original cluster name (`postgres`). The
`externalClusters` entry can point at a different ObjectStore than the write
path. For point-in-time recovery, add `recoveryTarget` under
`bootstrap.recovery` with the target time. Validate the restored data, then
switch applications or rename Services as appropriate.

Do not restore into the running primary's namespace with the same Cluster name.
Use a separate Cluster and Service, verify it, then cut over.

## Restoring MariaDB

Set `bootstrapFrom` on a new MariaDB resource:

```yaml
apiVersion: k8s.mariadb.com/v1alpha1
kind: MariaDB
metadata:
  name: mariadb-restore
  namespace: mariadb
spec:
  image: mariadb:12.3
  replicas: 1
  rootPasswordSecretKeyRef:
    name: mariadb-root
    key: password
  storage:
    storageClassName: longhorn-db
    size: 20Gi
  bootstrapFrom:
    backupContentType: Physical
    s3:
      bucket: mariadb-backups
      prefix: physical
      endpoint: s3.<domain>:443
      region: us-east-1
      accessKeyIdSecretKeyRef:
        name: mariadb-s3
        key: access-key-id
      secretAccessKeySecretKeyRef:
        name: mariadb-s3
        key: secret-access-key
      tls:
        enabled: true
```

The endpoint, region, and bucket in this example are placeholders. Use
`s3.<domain>:443`, `s3_region`, and `mariadb_bucket` from the settings Secret.

The operator downloads the physical backup before the database starts. Verify
the data, then recreate the replication members and point applications at the
restored resource.

## Restoring Elasticsearch

1. Create the target cluster. The snapshot setup CronJob registers the `garage`
   repository on it, or run the CronJob manually.
2. List snapshots:

   ```bash
   curl -k -u "elastic:$PW" https://127.0.0.1:9200/_snapshot/garage/_all | jq .
   ```

3. Close the indices you will restore (the names must not be open):

   ```bash
   curl -k -u "elastic:$PW" -X POST "https://127.0.0.1:9200/my-index/_close"
   ```

4. Restore:

   ```bash
   curl -k -u "elastic:$PW" -X POST \
     "https://127.0.0.1:9200/_snapshot/garage/<snapshot>/_restore" \
     -H 'Content-Type: application/json' \
     -d '{"indices":"*","include_global_state":false}'
   ```

5. Watch `GET _recovery` and open the indices again.

Snapshots are not application-consistent with writes that continue during the
snapshot. Pause ingestion or accept the small window.

## Restoring Valkey

The chart stores data in a PVC per pod. Stop the workload before replacing the
dump:

```bash
flux suspend helmrelease valkey
kubectl -n valkey scale statefulset valkey --replicas=0
```

Start a temporary pod that mounts the PVC `valkey-data-valkey-0`, download the
RDB object from Garage with `aws s3 cp`, write it to `/data/dump.rdb`, remove any
`appendonlydir` if AOF is enabled, and start the StatefulSet again:

```bash
kubectl -n valkey scale statefulset valkey --replicas=1
flux resume helmrelease valkey
```

The chart's pod template reconfigures replication from the primary, so the
remaining replicas rebuild from the restored primary. Verify with
`valkey-cli INFO replication` and `make smoke-test`.

## Restoring Longhorn volumes

Use a `Volume` resource with `spec.fromBackup`. The Longhorn UI is disabled in
this build; see `kubernetes/infrastructure/controllers/longhorn/helmrelease.yaml`
before scaling it up. The restored volume becomes available as a PV; bind the
application PVC to it by name. Longhorn's documentation covers the exact CR
shape. The important part is that the backup target already points at
`s3://<longhorn_bucket>@<s3_region>/` and the credential Secret is present.
The bucket has no Object Lock, so an old backup can be overwritten or deleted by
a leaked credential. The planned off-site restic export is the only immutable
copy, and it is not implemented.

## Garage and the backups inside it

The backup buckets live in Garage on the worker disks, so losing the cluster
loses the backups. Three cases:

- **One worker lost.** Garage keeps two of the three copies and retains its
  write quorum, so reads and writes continue. If the worker returns with its
  disk intact, it rejoins automatically. If you replaced it, run
  `make garage-init` to add the new node to the layout; Garage rebalances the
  missing copies.
- **Two workers lost.** One copy remains and there is no read or write quorum in
  consistent mode, so S3 is unavailable until a second node returns. Do not rely
  on that state for backups.
- **Loss of the cluster.** Both the object data and the per-node metadata are
  on the same worker disks. Garage metadata is snapshotted every 6 hours on
  each node, but those snapshots are not off-site. A lost cluster means the
  backups are lost with it.

The buckets have no versioning and no Object Lock. A compromised backup key can
read, overwrite or delete the objects in its own bucket. The keys are imported
with read and write permission only, so a client key cannot delete the bucket
itself or reach another bucket. Garage cannot provide a deletion grace period.
Treat Garage as a staging target, not as the only copy, and treat the planned
off-site restic export as the immutability layer. It is not implemented in this
build.

## Off-site restic export

The planned design, not implemented in this build:

1. Use a workstation or small server with an external drive attached and read
   access to the Garage S3 endpoint.
2. `rclone copy` each backup bucket to a local staging directory. Restic cannot
   both read S3 and write another repository in one pass, so staging is simpler.
3. `restic -r /media/offsite/repo-<service> backup /staging/<service>`, with the
   repository password stored in a password manager and a copy in the sealed
   envelope with the drive.
4. Rotate two or more drives. Keep one off site at all times.
5. Run a restore test quarterly: restore one backup object, not just the restic
   repository.

Credentials for the export belong in SOPS in this repository if the export runs
as a cluster CronJob later. They must never be committed in plaintext.

## Test cadence

A backup schedule that has never been restored is a hope. Test at least:

- One full PostgreSQL restore per quarter.
- One MariaDB physical restore per quarter.
- One Elasticsearch snapshot restore of a small index.
- One Valkey RDB restore into a scratch namespace.
- One off-site restic restore per year.

Record the date and the result next to the schedule configuration.
