# Operations

## Routine commands

```bash
export KUBECONFIG=$PWD/build/kubeconfig

flux get kustomizations
flux get helmreleases -A
kubectl get nodes -o wide
kubectl -n longhorn-system get pods
kubectl -n garage get pods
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
   make secrets-edit FILE=kubernetes/clusters/main/settings/settings.sops.yaml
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
the workers.

```bash
# Example: upgrade one control plane to a new Talos release with the same
# extensions (schematic ID from make schematic).
talosctl -n <cp-1-ip> upgrade \
  --image factory.talos.dev/metal-installer/<schematic-id>:v1.15.0

talosctl -n <cp-1-ip> version
```

Then update `talos.version` and `talos.kubernetes_version` in
`config/infrastructure.sops.yaml`, run `make talos-config` to regenerate the
machine configurations, and upgrade Kubernetes from a control plane:

```bash
talosctl -n <cp-1-ip> upgrade-k8s --to 1.38.2
kubectl get nodes
```

After the upgrade:

1. Run `make smoke-test`.
2. Check that Longhorn and the database operators are healthy.
3. Confirm that the Talos version contract in the regenerated configs matches
   the running version.

Do not upgrade the Kubernetes minor version and the charts in the same change
window. Upgrade one layer at a time so a failure has an obvious cause.

## Upgrading operators and database images

- Change the HelmRelease `version` or the image value in the settings Secret.
- For CloudNativePG, ECK and MariaDB operator, check the release notes for CRD
  changes before the upgrade.
- Database images roll one pod at a time through the operator. Watch the
  operator's conditions and the PVCs.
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
2. Run `make tf-apply` to create the VM. The ISO must still be attached for a
   new VM (`proxmox.iso_attached: true`).
3. Run `make talos-config` and `make talos-apply`. Existing nodes are skipped.
   When `build/kubeconfig` already exists, `talos-apply` also applies the worker
   role label. If it does not, run `make workers-label`.
4. Add the new Garage node to the layout:

   ```bash
   make garage-init
   ```

5. Longhorn discovers the new node and its default disk automatically. MetalLB's
   speaker DaemonSet and the Garage DaemonSet schedule on it without changes.

If the new worker should not hold Garage data, stop the DaemonSet from
scheduling there with a node label and a nodeSelector change before joining.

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

2. Remove the node from the Garage layout. Read the node ID with
   `kubectl -n garage exec -it <pod> -- /garage -c /etc/garage.toml status`,
   then:

   ```bash
   kubectl -n garage exec -it <pod> -- /garage -c /etc/garage.toml layout remove <node-id>
   kubectl -n garage exec -it <pod> -- /garage -c /etc/garage.toml layout apply --version <next>
   ```

3. Wait until Longhorn has rebuilt all replicas off the node.
4. Remove the entry from the configuration, run `make tf-apply`, and reset the
   machine before it is recycled:

   ```bash
   talosctl -n <node-ip> reset --graceful=false --reboot
   ```

Removing a worker reduces Garage capacity and Longhorn storage. Plan the new
capacity before removing the node.

## Replacing a failed worker

1. Remove it from the Garage layout if it will not come back.
2. Create a new VM with a new name, address and VM ID.
3. Apply the Talos configuration. The new node gets a new Garage node ID; the old
   node's data is redistributed by the layout change. The new Node object needs
   the worker role label again, so run `make workers-label` after it registers.
4. Run `make garage-init` to add the new node.
5. Verify Longhorn replica rebuilds with `kubectl -n longhorn-system get replicas`.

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
   `UserVolumeConfig` with `grow: true` or document the new size, then run
   `longhornctl` or the Longhorn UI to resize the disk.

Test this on a non-production cluster first. Proxmox can grow a disk, but
shrinking is not supported.

Garage capacity is set in the layout, not on the disk. `garage_capacity` in the
settings Secret controls what the layout advertises. Leave headroom below the
physical size.

## Moving OpenTofu state to Garage (optional)

Bootstrap uses local state because Garage does not exist yet. After the cluster
is healthy you can move the state to a Garage bucket for convenience. This is
optional; the current workflow accepts losing local state.

1. Create a bucket and a dedicated key:

   ```bash
   kubectl -n garage exec -it <garage-pod> -- /garage -c /etc/garage.toml bucket create tofu-state
   kubectl -n garage exec -it <garage-pod> -- /garage -c /etc/garage.toml key new --name tofu-state
   kubectl -n garage exec -it <garage-pod> -- /garage -c /etc/garage.toml bucket allow \
     --read --write --owner tofu-state --key <access-key>
   ```

2. Expose the S3 endpoint on the workstation:

   ```bash
   kubectl -n garage port-forward svc/garage 3900:3900
   ```

3. Copy `terraform/backend.s3.tf.example` to `terraform/backend.tf` and adjust
   the endpoint if needed. `backend.tf` is git-ignored so it does not change CI.

4. Export the key and migrate:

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
kubectl -n cert-manager get challenges,orders
kubectl -n cert-manager get clusterissuer letsencrypt
```

Force renewal when testing:

```bash
kubectl -n traefik delete secret cluster-wildcard-tls
```

cert-manager recreates the Secret because the Certificate object still exists.
Expect a short window with the old certificate removed until the new one is
issued.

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
```

Talos support bundles:

```bash
talosctl -n <node-ip> support
```

## Version updates

Version pins live in `terraform/versions.tf`, the HelmReleases, and the encrypted
settings file. Update them in one change, run `make check`, then reconcile. The
version table in the README should be updated at the same time.
