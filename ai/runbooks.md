# Runbooks for agents

Recipes assume the repository root and `KUBECONFIG=build/kubeconfig`. Do not run
mutating recipes against a live cluster without an explicit request.

## Offline validation

```bash
tofu -chdir=terraform fmt -check -recursive
tofu -chdir=terraform init -backend=false
tofu -chdir=terraform validate
for f in scripts/*.sh; do bash -n "$f"; done
make check-manifests
make check-talos
```

`make check` runs all of the above plus the placeholder and cross-file
consistency checks. It does not need an age key: when there is no decryptable
settings or secrets file, it uses the `*.sops.yaml.example` files. CI runs the
same checks with ShellCheck.

## Offline Talos render test

```bash
make check-talos
```

`scripts/check-talos.sh` generates a throwaway secrets bundle, writes fixture
inventory files under a temporary `BUILD_DIR`, renders a control-plane and a
worker config, and asserts the expected documents. It does not touch the real
`build/` directory and does not need an age key.

`talosctl validate -c <generated-worker-config> -m metal` also compiles the disk
selectors and reports a bad expression as `disk selector is invalid`. The render
script runs `talosctl validate` on both rendered configs, so an invalid patch
fails the gate.

## Add a Kubernetes Secret

1. Add the key with a placeholder to
   `config/secrets/secrets.sops.yaml.example`.
2. `make secrets-init` fills generated values in the encrypted file. Use
   `sops edit config/secrets/secrets.sops.yaml` for external values.
3. Use `${key}` in the per-service Secret template under `kubernetes/` and add
   the template to its component `kustomization.yaml`.
4. Add the key to the table in `docs/configuration.md`.
5. `make check`; `make flux-reconcile`.

## Add a Helm chart

1. Add a `HelmRepository` to `kubernetes/infrastructure/controllers/repositories.yaml`
   if the repository is new.
2. Create a HelmRelease in the correct layer. Set `targetNamespace`, pin
   `version`, and add CRD policies.
3. Add the file to the layer kustomization.
4. `kubectl kustomize <layer>` and `make check`.
5. Push, `make flux-reconcile`, then `flux get helmreleases -A`.

## Add an IngressRoute with a DNS record

1. Create the IngressRoute with a `Host()` rule and `tls: {}`.
2. Add `external-dns.kubernetes.io/target: ${ingress_vip}` to its metadata
   annotations.
3. Apply it and wait for one ExternalDNS interval.
4. Check the controller log and query the record:
   `kubectl -n external-dns logs deploy/external-dns --tail=50` and
   `dig @<technitium> <host> A +short`.

## Update a chart or image

1. Edit the HelmRelease `version` or the settings image key.
2. Check the chart's CRD requirements. Keep `install.crds` and `upgrade.crds`
   appropriate.
3. `make check`.
4. Reconcile and watch: `flux get helmreleases -A -w`,
   `kubectl get pods -w -n <namespace>`.
5. Update the README version table.

## Rotate the age key

Follow `docs/secrets.md`. The safe order is: generate classic key, update
`.sops.yaml`, `make secrets-rotate` with both keys available, recreate
`sops-age`, reconcile, verify, then retire the old key. Never leave the working
tree encrypted to a temporary test key.

## Add a worker

1. Add an entry under `workers` in the encrypted infrastructure file.
2. Create the DHCP reservation for the new address, then `make tf-apply` with
   `iso_attached: true` for the new VM.
3. `make talos-config`, `make talos-apply`. Existing nodes are skipped. When
   `build/kubeconfig` exists, `talos-apply` runs `make workers-label`; otherwise
   run it after bootstrap.
4. Garage's DaemonSet schedules a pod on the new worker, but the node is not in
   the layout yet. Run `make garage-init` to assign a new zone and apply the
   layout.
5. Verify the worker label, Garage and Longhorn: `kubectl get nodes -l
   node-role.kubernetes.io/worker`, `kubectl -n garage get pods`,
   `kubectl -n garage exec -c garage <pod> -- /garage layout show`,
   `kubectl -n longhorn-system get nodes.longhorn.io`.

## Replace a worker

1. Provision a new entry with a new name and VM ID.
2. `make tf-apply`, `make talos-config`, `make talos-apply`, `make
   workers-label`.
3. `make garage-init` adds the new node to the layout. Check `layout show`: the
   zone name comes from the node's sorted position, so a replacement can share a
   zone with a surviving node. If it does, reassign it to a free zone (for
   example `garage layout assign -z z4 <node-id>`) before the next layout apply.
   Then remove the failed node ID with `garage layout remove <id>` and
   `garage layout apply --version <next>`. Do not remove the old node while only
   two nodes remain; `replication_factor = 3` needs three nodes.
4. Confirm Garage node status, Longhorn replica rebuilds and `make s3-check`,
   then run `make smoke-test`.

## Garage layout

`make garage-init` is the layout entrypoint. It adds pods that are missing from
the layout, assigns one zone per node in node-name order, applies the layout
with `garage_capacity`, creates the five buckets and imports the client keys.
It does not remove nodes and does not change the capacity of an existing node.

To remove or resize a node, use the Garage CLI in a pod, then apply the next
layout version. Do not apply a layout with fewer than three nodes while
`replication_factor = 3`; removing a node early leaves the cluster without a
third copy.

## Restore PostgreSQL

Use the recovery manifest in `docs/backup-restore.md`. `serverName` must be
`postgres`, and the `ObjectStore`, `externalClusters` and plugin references are
`garage`. Create the Garage credential Secret in the target namespace first. Do
not reuse the running Cluster name.

## Debug a failed bootstrap

1. `tofu -chdir=terraform output nodes` and read
   `build/talos/inventory/*.env`.
2. Node unreachable at `NODE_IP`: check the DHCP reservation, MAC address and
   VLAN.
3. Interface discovery failure: set `talos.interface`, re-run
   `make talos-config`.
4. Install failure: Proxmox console, then `talosctl get disks --insecure`.
5. `make talos-apply` timeout: `talosctl -n <ip> version`, `dmesg`, `services`.
6. Worker label missing after join: run `make workers-label`; do not add role
   labels to `KubeNodeConfig`.
7. Flux decryption: check `sops-age` and the age key format.
8. Missing substitution: `make check`.

## Verify after any change

```bash
make check
make smoke-test          # cluster reachable only
flux get kustomizations
flux get helmreleases -A
kubectl get nodes
kubectl get nodes -l node-role.kubernetes.io/worker
kubectl get nodes -l node-role.kubernetes.io/control-plane
```

Report the commands that ran and the ones that could not run. Do not claim a
cluster was verified without a cluster.
