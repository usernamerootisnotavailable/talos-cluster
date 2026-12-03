# Bootstrap runbook

This is the first-build sequence. Commands run from the repository root. The
scripts are written to be safe to re-run where that makes sense; `talos-apply`
skips nodes that already answer on their static address.

Before starting, work through [prerequisites.md](prerequisites.md). You need the
Proxmox API token, Cloudflare API token, a GitHub repository, and a machine
network with DHCP.

## 1. Create the secrets

```bash
make secrets-init
```

This creates the age key if needed, encrypts the example files, and generates
`talos/secrets.sops.yaml`. It prints the location of the age key. Move a copy of
that key to your password manager now.

Expected output ends with the list of encrypted files and three next steps. If
`.sops.yaml` still points at the placeholder recipient, the script stops with an
error instead of encrypting.

## 2. Fill in the encrypted configuration

Edit each file. `make secrets-edit` decrypts it, opens `$EDITOR`, and re-encrypts
on save.

```bash
make secrets-edit FILE=config/infrastructure.sops.yaml
make secrets-edit FILE=kubernetes/clusters/main/settings/settings.sops.yaml
make secrets-edit FILE=kubernetes/infrastructure/controllers/cert-manager/cloudflare-api-token.sops.yaml
make secrets-edit FILE=kubernetes/infrastructure/controllers/longhorn/longhorn-backup-credentials.sops.yaml
make secrets-edit FILE=kubernetes/infrastructure/services/garage/rpc-secret.sops.yaml
make secrets-edit FILE=kubernetes/infrastructure/services/postgres/credentials.sops.yaml
make secrets-edit FILE=kubernetes/infrastructure/services/mariadb/credentials.sops.yaml
make secrets-edit FILE=kubernetes/infrastructure/services/elasticsearch/s3-keystore.sops.yaml
make secrets-edit FILE=kubernetes/infrastructure/services/valkey/credentials.sops.yaml
```

Minimum changes:

- Proxmox endpoint, token ID, token secret, node name and datastores.
- Every node name, address and VM ID. Keep the API VIP and ingress VIP outside
  the DHCP range.
- Domain, ACME email, ingress VIP.
- All passwords, the Garage RPC secret (`openssl rand -hex 32`), and the S3 keys
  (`make garage-key`).
- `talos.schematic_id` is filled in by the next step, leave the placeholder.

The placeholder Garage keys and passwords are valid syntax but not secrets. Do
not leave any `REPLACE_WITH_...` or all-zero value in place.

## 3. Register the Talos schematic

```bash
make schematic
```

This posts `talos/schematic.yaml` (iscsi-tools, util-linux-tools,
qemu-guest-agent) to the Image Factory and stores the returned ID in the
encrypted infrastructure file. It should print a 64 character hex ID.

Verify:

```bash
sops -d config/infrastructure.sops.yaml | grep schematic_id
```

## 4. Create the VMs

```bash
make tf-init
make tf-apply
```

OpenTofu downloads the Talos ISO through Proxmox and creates six VMs. The VMs
boot the ISO, enter maintenance mode and wait for DHCP.

When the apply finishes, the inventory is in `build/talos/`:

```bash
cat build/talos/cluster.env
ls build/talos/inventory/
tofu -chdir=terraform output nodes
```

Each inventory file must have a non-empty `NODE_DHCP_IP`. If it is empty, the
guest agent did not report an address. Check the Proxmox console and
`docs/troubleshooting.md` before continuing.

Before rendering the machine configurations, check that a worker sees the disk
serials:

```bash
talosctl --insecure -n <worker-dhcp-ip> get disks -o yaml | grep -A5 symlinks
```

Each data disk should list a `/dev/disk/by-id/...` symlink ending in
`talos-longhorn` or `talos-garage`. If they are missing, the Proxmox disk has no
serial or the VM has not been power-cycled since it was added; the volume
selectors will not match.

## 5. Render the machine configurations

```bash
make talos-config
```

The script discovers the management interface on each node through the
maintenance API, renders the patch templates, and runs `talosctl gen config` per
node. It writes `build/talos/<node>.yaml` and `build/talosconfig`.

If discovery fails, set `talos.interface` in the infrastructure file (usually
`eth0`) and re-run.

## 6. Install Talos and bootstrap the cluster

```bash
make talos-apply
make talos-bootstrap
```

`talos-apply` applies each config to its maintenance address and waits for the
node on its static address. `talos-bootstrap` bootstraps etcd on the first
control plane, waits for health, and fetches `build/kubeconfig`. It then labels
the workers with `node-role.kubernetes.io/worker` using the admin kubeconfig.

Verify:

```bash
export KUBECONFIG=$PWD/build/kubeconfig
kubectl get nodes -o wide
kubectl get nodes -l node-role.kubernetes.io/worker
kubectl get nodes -l node-role.kubernetes.io/control-plane
```

All six nodes should be `Ready`, with three addresses in each role label query.
If workers stay `NotReady` for more than a minute, check that Flannel pods are
running in `kube-system`. If the worker label query is empty, run:

```bash
make workers-label
```

## 7. Push the repository

Flux reads from the remote, so the configuration you just edited must be
committed and pushed.

```bash
git add -A
git commit -m "Configure cluster"
git remote add origin git@github.com:<owner>/<repo>.git
git push -u origin main
```

If you created the repository from this tree, the initial commit already exists;
push it and add a second commit for your configuration.

## 8. Install Flux

Create a GitHub token with repository contents write access, then:

```bash
export GITHUB_OWNER=<owner>
export GITHUB_REPO=<repo>
export GITHUB_TOKEN=<token>
export GITHUB_PERSONAL=true   # false for an organisation repository
make flux-bootstrap
```

The script runs `flux bootstrap github` against
`kubernetes/clusters/main`, then creates the `sops-age` Secret in `flux-system`.
The GitHub token is not committed to Git, but Flux stores it in the cluster as
the `flux-system` Git credentials Secret. Rotate it after bootstrap; Flux only
needs read access to the repository after the initial push.

Watch reconciliation from another terminal:

```bash
flux get kustomizations -w
```

The expected order is `cluster-settings`, `infra-controllers`,
`infra-services`, `apps`. The controllers layer can take several minutes because
it waits for MetalLB, cert-manager, Longhorn, metrics-server, and the three
database operators.

Common first-run failures:

| Symptom | Likely cause |
| --- | --- |
| `cluster-settings` fails to decrypt | `sops-age` Secret missing or contains the wrong key |
| `infra-controllers` fails on a namespace | A leftover object from a previous install |
| HelmRelease not ready | Pods cannot schedule or pull images; inspect `kubectl describe` |
| Post-build substitution error | A `${placeholder}` without a settings key; run `make check` |

## 9. Initialise Garage

Garage has no declarative layout, so this step is scripted:

```bash
make garage-init
```

The script waits for the Garage DaemonSet, assigns one node per zone, applies
layout version 1, imports the S3 keys from the Kubernetes Secrets, creates the
five backup buckets and grants access. It is safe to run again. If a worker is
replaced, run it again to add the new node to the layout.

## 10. DNS and the first HTTPS request

ExternalDNS creates the `demo.<domain>` record in Technitium after Flux
reconciles the services layer. The HelmRelease starts with `dry-run: true`;
review the first plan in the controller logs, then remove that flag and set
`logLevel` to `info`. If the record is still missing, check the controller logs
and the Technitium TSIG policy in [prerequisites.md](prerequisites.md). Then:

```bash
curl -v "https://demo.<domain>"
```

The certificate can take a minute after the ClusterIssuer is ready. Watch it
with:

```bash
kubectl -n traefik get certificate cluster-wildcard -w
kubectl -n cert-manager get challenges,orders
```

## 11. Run the smoke test

```bash
make smoke-test
```

It checks node readiness, the Traefik VIP, the wildcard certificate, all four
data services, Garage cluster health, and the presence of the backup schedules.
It does not list S3 objects; the first scheduled backup is the real proof. See
[backup-restore.md](backup-restore.md) for triggering one manually.

## 12. Remove the installer ISO

The VMs boot from disk first, so the ISO is only a fallback. Remove it to make
sure a failed disk boot cannot drop a node back into maintenance mode:

```bash
make secrets-edit FILE=config/infrastructure.sops.yaml
# set proxmox.iso_attached: false
make tf-apply
```

Future VM recreations need `iso_attached: true` again for the initial install.

## 13. Keep the age key and Talos secrets safe

- Back up the age key outside the repository. Without it nothing can be
  decrypted, including `talos/secrets.sops.yaml`.
- Commit the encrypted Talos secrets bundle. It is what makes node recovery and
  machine config regeneration possible.
- Do not commit `build/kubeconfig`, `build/talosconfig`, the age key, or any
  `*.plain.*` file.

Day-two work continues in [operations.md](operations.md).
