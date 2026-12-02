# Runbooks for agents

Recipes assume the repository root and `KUBECONFIG=build/kubeconfig`. Do not run
mutating recipes against a live cluster without an explicit request.

## Offline validation

```bash
tofu -chdir=terraform fmt -check -recursive
tofu -chdir=terraform init -backend=false
tofu -chdir=terraform validate
for f in scripts/*.sh; do bash -n "$f"; done
kubectl kustomize kubernetes/infrastructure/controllers >/dev/null
kubectl kustomize kubernetes/infrastructure/services >/dev/null
kubectl kustomize kubernetes/apps >/dev/null
```

If an age key is available:

```bash
make check
```

## Offline Talos render test

```bash
tmp=$(mktemp -d)
talosctl gen secrets -o "$tmp/secrets.yaml"
mkdir -p build/talos/inventory
cat > build/talos/cluster.env <<'EOF'
CLUSTER_NAME=test
CLUSTER_ENDPOINT=https://10.0.0.10:6443
API_VIP=10.0.0.10
DNS_DOMAIN=cluster.local
POD_CIDR=10.244.0.0/16
SERVICE_CIDR=10.96.0.0/12
GATEWAY=10.0.0.1
PREFIX_LENGTH=24
NAMESERVERS='10.0.0.1 1.1.1.1'
TALOS_VERSION=v1.14.7
KUBERNETES_VERSION=1.37.1
INSTALLER_IMAGE=factory.talos.dev/metal-installer/376567988ad370138ad8b2698212367b8edcb69b5fd68c80be1f2ec7d603b4ba:v1.14.7
INSTALL_DISK=/dev/sda
LONGHORN_DISK=/dev/sdb
GARAGE_DISK=/dev/sdc
CONTROLPLANE_COUNT=1
WORKER_COUNT=1
EOF
cat > build/talos/inventory/cp-1.env <<'EOF'
NODE_NAME=cp-1
NODE_ROLE=controlplane
NODE_IP=10.0.0.11
NODE_DHCP_IP=192.0.2.11
NODE_INTERFACE=eth0
NODE_PROXMOX_NODE=pve
EOF
cat > build/talos/inventory/worker-1.env <<'EOF'
NODE_NAME=worker-1
NODE_ROLE=worker
NODE_IP=10.0.0.21
NODE_DHCP_IP=192.0.2.21
NODE_INTERFACE=eth0
NODE_PROXMOX_NODE=pve
EOF
scripts/talos-config.sh "$tmp/secrets.yaml"
grep -q 'kind: UserVolumeConfig' build/talos/worker-1.yaml
grep -q 'kind: Layer2VIPConfig' build/talos/cp-1.yaml
rm -rf "$tmp"
```

Remove the fixture files afterwards or leave them in the git-ignored `build/`.

## Add a Kubernetes Secret

1. Create `path/name.example.yaml` with `stringData` placeholders.
2. `make secrets-init` encrypts it to `path/name.sops.yaml`.
3. Add `name.sops.yaml` to the component `kustomization.yaml`.
4. If the value must be substituted into other manifests, add a key to the
   settings Secret instead and use `${key}`.
5. `make check`; `make flux-reconcile`.

## Add a Helm chart

1. Add a `HelmRepository` to `kubernetes/infrastructure/controllers/repositories.yaml`
   if the repository is new.
2. Create a HelmRelease in the correct layer. Set `targetNamespace`, pin
   `version`, and add CRD policies.
3. Add the file to the layer kustomization.
4. `kubectl kustomize <layer>` and `make check`.
5. Push, `make flux-reconcile`, then `flux get helmreleases -A`.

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
2. `make tf-apply` with `iso_attached: true` for the new VM.
3. `make talos-config`, `make talos-apply`. Existing nodes are skipped. When
   `build/kubeconfig` exists, `talos-apply` runs `make workers-label`; otherwise
   run it after bootstrap.
4. `make garage-init` to add the node to the layout.
5. Verify the worker label and Longhorn: `kubectl get nodes -l
   node-role.kubernetes.io/worker`, `kubectl -n longhorn-system get
   nodes.longhorn.io`.

## Replace a worker

1. Remove the old node from the Garage layout (status, layout remove, layout
   apply next version).
2. Provision a new entry with a new name, IP and VM ID.
3. `make tf-apply`, `make talos-config`, `make talos-apply`, `make
   workers-label`, `make garage-init`.
4. Confirm Longhorn replica rebuilds and run `make smoke-test`.

## Restore PostgreSQL

Use the recovery manifest in `docs/backup-restore.md`. `serverName` must be
`postgres`. Create the ObjectStore and garage credential Secret in the target
namespace first. Do not reuse the running Cluster name.

## Debug a failed bootstrap

1. `tofu -chdir=terraform output nodes` and read
   `build/talos/inventory/*.env`.
2. Empty `NODE_DHCP_IP`: check DHCP, guest agent extension, VLAN.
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
