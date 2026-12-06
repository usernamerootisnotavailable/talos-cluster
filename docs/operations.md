# Operations

## Routine commands

```bash
export KUBECONFIG=$PWD/build/kubeconfig

flux get kustomizations
flux get helmreleases -A
kubectl get nodes -o wide
kubectl -n longhorn-system get pods
kubectl -n garage get pods
kubectl -n garage get svc,ds
kubectl -n postgres get cluster postgres -o wide
kubectl -n mariadb get mariadb
kubectl -n elasticsearch get elasticsearch
kubectl -n valkey get statefulset,deploy
kubectl top nodes
```

`make smoke-test` runs the routine health checks in one command.

## Changing settings

1. Edit the encrypted settings:

   ```bash
   sops edit config/gitops/settings.sops.yaml
   ```

2. Commit and push.
3. Reconcile the chain:

   ```bash
   make flux-reconcile
   ```

Flux does not automatically re-run the dependents when the substituted Secret
changes. This is why the explicit reconcile step exists.

To change a chart version, edit the `version:` field in the matching HelmRelease,
commit, push, and reconcile. Watch the release:

```bash
flux get helmreleases -A -w
kubectl -n <namespace> get pods -w
```

## Upgrading Talos and Kubernetes

Read the Talos release notes first. Do the control plane one node at a time, then
the workers one at a time. Wait for Garage and Longhorn to become healthy
between nodes.

```bash
# Example: upgrade one control plane to a new Talos release with the same
# extensions (schematic ID from make schematic).
talosctl -n <controller-1-ip> upgrade \
  --image factory.talos.dev/metal-installer/<schematic-id>:v1.15.0

talosctl -n <controller-1-ip> version
```

Then update `talos.version` and `talos.kubernetes_version` in
`config/infrastructure.sops.yaml`, run `make tf-apply` to refresh the inventory
and `build/talos/cluster.env`, run `make talos-config` to regenerate the machine
configurations, and upgrade Kubernetes from a control plane:

```bash
talosctl -n <controller-1-ip> upgrade-k8s --to 1.38.2
kubectl get nodes
```

After the upgrade:

1. Run `make smoke-test`.
2. Check that Longhorn, Garage and the database operators are healthy.
3. Run `make s3-check` once the workers are back; Garage keeps quorum through
   one worker restart, so the endpoint should stay available.
4. Confirm that the Talos version contract in the regenerated configs matches
   the running version.

Do not upgrade the Kubernetes minor version and the charts in the same change
window. Upgrade one layer at a time so a failure has an obvious cause.

## Upgrading operators and database images

- Change the HelmRelease `version` or the image value in the settings Secret.
- For CloudNativePG, ECK and MariaDB operator, check the release notes for CRD
  changes before the upgrade.
- Database images roll one pod at a time through the operator. Watch the
  operator's conditions and the PVCs.
- Garage upgrades roll the DaemonSet one pod at a time. Two of the three nodes
  keep quorum during the rollout. Run `make s3-check` and confirm all three
  Garage pods are Ready before moving on.
- Take a manual backup before an engine upgrade. See
  [backup-restore.md](backup-restore.md).

## Upgrading Flux

Install the newer `flux` CLI, then rerun the bootstrap command. It updates the
Flux manifests in the repository and in the cluster:

```bash
flux bootstrap github --owner "$GITHUB_OWNER" --repository "$GITHUB_REPO" \
  --branch main --path kubernetes/clusters/main --personal --token-auth
```

The `sops-age` Secret is not managed by bootstrap. It survives the upgrade.

## Adding a worker

1. Add an entry to `workers` in `config/infrastructure.sops.yaml`.
2. Create the DHCP reservation for the new address. Run `make tf-apply` to
   create the VM. The ISO must still be attached for a new VM
   (`proxmox.iso_attached: true`).
3. Run `make talos-config` and `make talos-apply`. Existing nodes are skipped.
   When `build/kubeconfig` already exists, `talos-apply` also applies the worker
   role label. If it does not, run `make workers-label`.
4. Longhorn discovers the new node and its default disk automatically. Garage's
   DaemonSet schedules one pod on the new worker, but the node is not part of the
   Garage layout yet. Run `make garage-init` to assign it a new zone and apply
   the next layout version. Until then the pod holds no data.
5. Confirm the layout lists the new node and that the S3 endpoint still answers:
   `make garage-init` prints `layout show`, then run `make s3-check`. Check that
   no two nodes share a zone. Zone names come from the node's sorted position,
   so an addition can collide with an existing zone. If it does, reassign one
   node with `garage layout assign -z <free-zone> <node-id>` and apply the next
   layout version.

If the new worker should not hold Garage data, add a node label and adjust the
DaemonSet `nodeSelector` before it joins. The default selects every worker.

## Worker role labels

The cluster selects workers with `node-role.kubernetes.io/worker`. Kubernetes
NodeRestriction rejects that label when it is applied by the kubelet, so it
cannot be set through `KubeNodeConfig` or the old `nodeLabels` field.
`make workers-label` applies it through the admin kubeconfig, and
`make talos-bootstrap` and `make talos-apply` call that target at the right
points.

Labels survive a reboot, but a rebuilt or reset node registers as a new Node
object and loses them. Run `make workers-label` after any node replacement.
`kubectl label node <node> node-role.kubernetes.io/worker=""` is the underlying
operation if the script is not available.

## Removing a worker

1. Drain the node:

   ```bash
   kubectl drain <node> --ignore-daemonsets --delete-emptydir-data
   ```

2. Check Longhorn and Garage. With three workers and three replicas, Longhorn
   keeps the volumes available on the other two workers but cannot rebuild onto
   a third node until a replacement joins. Garage keeps two of three copies and
   write quorum, so S3 stays available. Do not lose a second worker in this
   state.

3. If the node will return, keep it in the Garage layout and uncordon it when it
   is back. Garage re-syncs the missing copy.

4. If the node is leaving permanently, add its replacement first, following
   "Adding a worker" and running `make garage-init`. Then remove the old node
   from the layout. Find its ID with `garage status` in any Garage pod, then run:

   ```bash
   kubectl -n garage exec -c garage <pod> -- /garage layout remove <node-id>
   kubectl -n garage exec -c garage <pod> -- /garage layout apply --version <next-version>
   ```

   Removing the old node before the replacement is in the layout leaves two
   nodes, and replication factor 3 cannot be satisfied with two nodes. Add the
   replacement first.

5. Reset the machine so its disks are wiped before the VM is destroyed:

   ```bash
   talosctl -n <node-ip> reset --graceful=false --reboot
   ```

6. Remove the entry from the configuration and run `make tf-apply`.

Removing a worker reduces Longhorn storage and Garage capacity. Keep three
workers: replication factor 3 needs three nodes, and a second loss takes S3
down.

## Replacing a failed worker

1. Create a new VM with a new name and VM ID. Add a DHCP reservation
   for the new address.
2. Apply the Talos configuration. Garage's DaemonSet starts a pod on the new
   node, but the node is not in the layout yet. Run `make workers-label` after
   it registers, then `make garage-init` to add it as a new zone.
3. Confirm the layout shows the new node, then check that it has its own zone.
   The zone name is derived from the pod's position in node-name order, so a
   replacement can collide with a surviving node's zone. If two nodes share a
   zone, reassign the new one with `garage layout assign -z z4 <node-id>` before
   applying the next layout version. Then remove the failed node ID:

   ```bash
   kubectl -n garage exec -c garage <pod> -- /garage layout remove <old-node-id>
   kubectl -n garage exec -c garage <pod> -- /garage layout apply --version <next-version>
   ```

4. Verify Longhorn replica rebuilds, Garage node status, and the S3 path with
   `kubectl -n longhorn-system get replicas`, `kubectl -n garage get pods`, and
   `make s3-check`. Run `make smoke-test` when the rebuilds finish.

## Draining and rebooting

```bash
kubectl drain <node> --ignore-daemonsets --delete-emptydir-data
talosctl -n <node-ip> reboot
kubectl uncordon <node>
```

Drain a database pod only when its operator can move the workload. For
single-member services (Valkey primary, Elasticsearch node) a drain causes a
short outage or a failover. Check the operator conditions after the node
returns.

Garage tolerates one worker drain at a time: two of the three copies remain and
write quorum is two. Do not drain a second worker until the first has returned
and its Garage node is healthy again.

## Storage

Longhorn uses the full 100 GB disk on each worker. Database PVCs use the
one-replica `longhorn-db` class and app PVCs use the three-replica `longhorn`
class. Check the class and replica count when a volume is created:

```bash
kubectl get storageclass longhorn longhorn-db
kubectl -n <namespace> get pvc
```

To grow the Longhorn disk:

1. Increase `worker.longhorn_disk_gb` or the per-node override.
2. Run `make tf-apply` to grow the Proxmox disk.
3. Grow the Talos user volume and the filesystem. Talos user volumes are
   provisioned partitions; the safest path is to re-apply a
   `UserVolumeConfig` with `grow: true` and a `minSize`, then run
   `longhornctl` to resize the disk.

Test this on a non-production cluster first. Proxmox can grow a disk, but
shrinking is not supported.

Garage uses `/var/mnt/garage` on each worker. `garage_capacity` is the capacity
the layout advertises per node, 450G by default on the 500 GB disk. With
replication factor 3, every object is on all three nodes, so the effective
capacity is about one node's capacity, not three times it. Garage refuses writes
when a node's disk fills; keep headroom for metadata and snapshots.

To grow Garage storage:

1. Increase `worker.garage_disk_gb` or the per-node override and run
   `make tf-apply` to grow the Proxmox disk.
2. Grow the Talos user volume and the filesystem, as in the Longhorn procedure
   above.
3. Raise `garage_capacity` and update the existing nodes. `make garage-init` only
   adds nodes that are missing from the layout; to change capacity on a node
   that is already in the layout, run:

   ```bash
   kubectl -n garage exec -c garage <pod> -- /garage layout assign -c <capacity> <node-id>
   kubectl -n garage exec -c garage <pod> -- /garage layout apply --version <next-version>
   ```

Test this on a non-production cluster first. Proxmox can grow a disk, but
shrinking is not supported.

## Moving OpenTofu state to Garage (optional)

Bootstrap uses local state because Garage does not exist yet. After the
cluster is healthy you can move the state to an S3 bucket. This is optional; the
current workflow accepts losing local state.

1. Create a bucket and a dedicated key with the Garage CLI. Garage has no IAM,
   so do not reuse a backup client key for the state bucket:

   ```bash
   pod=$(kubectl -n garage get pods -l app.kubernetes.io/name=garage \
     -o jsonpath='{.items[0].metadata.name}')
   kubectl -n garage exec -c garage "$pod" -- /garage bucket create tofu-state
   kubectl -n garage exec -c garage "$pod" -- /garage key new --name tofu-state
   kubectl -n garage exec -c garage "$pod" -- /garage bucket allow --read --write \
     tofu-state --key <access-key>
   ```

   `garage key new` prints the access key and secret once. Store them in your
   password manager or a SOPS-encrypted Secret. Do not commit them.

2. Copy `terraform/backend.s3.tf.example` to `terraform/backend.tf` and adjust
   the endpoint and bucket. `backend.tf` is git-ignored so it does not change CI.

3. Export the key and migrate:

   ```bash
   export AWS_ACCESS_KEY_ID=<access-key>
   export AWS_SECRET_ACCESS_KEY=<secret-key>
   tofu -chdir=terraform init -migrate-state
   ```

Garage does not provide DynamoDB-style state locking. Run one OpenTofu command
at a time, and keep a copy of the state if the bucket matters. Losing the state
is acceptable for this cluster, but the state itself is not a backup of the VMs.

## Certificates

```bash
kubectl -n traefik get certificate cluster-wildcard
kubectl -n garage get certificate garage-s3
kubectl -n cert-manager get challenges,orders
kubectl -n cert-manager get clusterissuer letsencrypt
```

Force renewal when testing:

```bash
kubectl -n traefik delete secret cluster-wildcard-tls
kubectl -n garage delete secret garage-s3-tls
```

cert-manager recreates the Secrets because the Certificate objects still exist.
Expect a short window with the old certificate removed until the new one is
issued. The Garage pods wait for `garage-s3-tls` before the TLS sidecar becomes
Ready.

## Flux operations

```bash
# Reconcile everything in order
make flux-reconcile

# Inspect a single Kustomization
flux get kustomizations
flux reconcile kustomization infra-services --with-source

# Temporarily suspend a Kustomization
flux suspend kustomization apps
flux resume kustomization apps
```

If a Kustomization reports a decryption error, recreate `sops-age` with
[docs/secrets.md](secrets.md).

## Installer ISO

Keep `proxmox.iso_attached: false` after the initial install. Set it to `true`
temporarily when adding a node, apply, install Talos, then set it back to `false`
and apply again. The VM boots from disk first either way; the flag removes the
fallback path to the installer.

## Logs and diagnostics

```bash
talosctl -n <node-ip> dmesg
talosctl -n <node-ip> services
talosctl -n <node-ip> logs kubelet
kubectl -n <namespace> logs deploy/<name>
kubectl -n <namespace> describe pod <pod>
kubectl -n longhorn-system get events --sort-by=.lastTimestamp
kubectl -n garage get pods -o wide
kubectl -n garage logs ds/garage -c garage
```

Garage cluster state comes from the CLI inside a pod:

```bash
kubectl -n garage exec -c garage <pod> -- /garage status
kubectl -n garage exec -c garage <pod> -- /garage layout show
```

The chart image provides `/garage`. If `kubectl exec` reports that the path
does not exist, drop the leading slash and use `garage`.

Talos support bundles:

```bash
talosctl -n <node-ip> support
```

## Version updates

Version pins live in `terraform/versions.tf`, the HelmReleases, and the encrypted
settings and infrastructure files. Update them in one change, run `make check`,
then reconcile. The version table in the README should be updated at the same
time.