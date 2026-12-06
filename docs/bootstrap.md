# Bootstrap runbook

First build, start to finish. Commands run from the repository root. Most steps
are safe to re-run; `talos-apply` skips nodes that already answer on their
reserved address.

Do [prerequisites.md](prerequisites.md) first. You need the Proxmox and
Cloudflare tokens, a GitHub repository, and DHCP reservations for six node
addresses.

## 1. Create the secrets

```bash
make secrets-init
```

Generates the age key if missing, the database passwords, five Garage S3 key
pairs, the Garage RPC secret and the Talos PKI bundle, then writes the encrypted
files and prints the key path. Back that key up now.

It also writes your age recipient into `.sops.yaml`. Keep that edit local: the
committed placeholder is what lets a fresh clone run the script. Files already
encrypted to another key stop it, so restore that key or run
`FORCE=1 make secrets-init`.

## 2. Fill in the encrypted configuration

```bash
sops edit config/infrastructure.sops.yaml
sops edit config/gitops/settings.sops.yaml
sops edit config/secrets/secrets.sops.yaml
```

Minimum changes:

- Proxmox endpoint, token ID, token secret, node name, datastores.
- Node names and VM IDs. Addresses come from DHCP, so keep the leases stable and
  the API, ingress and S3 VIPs outside the pool.
- Domain (also sets `s3.<domain>`), ACME email, ingress VIP, S3 VIP.
- In `config/secrets/secrets.sops.yaml`, the Cloudflare token and
  `external_dns_tsig_secret`, matching the [Technitium key](prerequisites.md#dns).
- `garage_capacity` defaults to 450G, which leaves room for metadata and
  snapshots on the 500 GB disk.
- Passwords and S3 keys are already generated. A replacement access key ID needs
  the `GK` plus 24 hex form; `make garage-init` rejects all-zero values.
- Leave `talos.schematic_id` and the `${...}` templates under `kubernetes/`
  alone. Step 3 fills the first; Flux fills the rest.

The Cloudflare token and TSIG secret stay placeholders until you fill them.
Nothing else should keep a `REPLACE_WITH_...` or all-zero value.

## 3. Register the Talos schematic

```bash
make schematic
```

Posts `talos/schematic.yaml` (iscsi-tools, util-linux-tools, qemu-guest-agent) to
the Image Factory and stores the 64-character ID in the encrypted infrastructure
file. Verify:

```bash
sops -d config/infrastructure.sops.yaml | grep schematic_id
```

## 4. Create the VMs

```bash
make tf-init
make tf-apply
```

Create the six DHCP reservations first. Setting `mac` per node reserves the
address before first boot. If Proxmox assigns the MACs, run `make tf-apply`
first, read them from `tofu -chdir=terraform output nodes`, reserve, then reboot.

The VMs boot the ISO into maintenance mode. Inventory lands in `build/talos/`:

```bash
cat build/talos/cluster.env
ls build/talos/inventory/
tofu -chdir=terraform output nodes
```

`NODE_IP` comes from the QEMU guest agent. If a node does not answer there, check
the lease, MAC address and VLAN; see
[troubleshooting.md](troubleshooting.md#a-vm-never-gets-its-reserved-address).

Confirm a worker sees both data disks before rendering configs:

```bash
talosctl --insecure -n <worker-ip> get disks -o yaml | grep -A5 symlinks
```

Each disk needs a `/dev/disk/by-id/...` symlink ending in `talos-longhorn` or
`talos-garage`. A missing symlink means no Proxmox serial, or no power-cycle
since the disk was added, and the volume selectors will not match.

## 5. Render the machine configurations

```bash
make talos-config
```

Discovers the management interface through the maintenance API, renders the
patches, and runs `talosctl gen config` per node, writing
`build/talos/<node>.yaml` and `build/talosconfig`. If discovery fails, set
`talos.interface` (usually `eth0`) and re-run. Workers need no interface value.

## 6. Install Talos and bootstrap the cluster

```bash
make talos-apply
make talos-bootstrap
```

`talos-apply` applies each config at its maintenance address, then waits for the
node on its reserved address. `talos-bootstrap` starts etcd on the first control
plane, waits for health, fetches `build/kubeconfig`, and applies the
`node-role.kubernetes.io/worker` label with the admin kubeconfig.

```bash
export KUBECONFIG=$PWD/build/kubeconfig
kubectl get nodes -o wide
kubectl get nodes -l node-role.kubernetes.io/worker
kubectl get nodes -l node-role.kubernetes.io/control-plane
```

Six `Ready` nodes, three in each role query. If workers stay `NotReady` past a
minute, check that Flannel pods run in `kube-system`. An empty worker query
means:

```bash
make workers-label
```

## 7. Push the repository

Flux reads the cluster definition from the remote, so the configuration has to
land there.

```bash
git add -A
git commit -m "Configure cluster"
git remote add origin git@github.com:<owner>/<repo>.git
git push -u origin main
```

If this tree already has its initial commit, push that and add a second commit
for your configuration.

## 8. Install Flux

Create a GitHub token with repository contents write access.

```bash
export GITHUB_OWNER=<owner>
export GITHUB_REPO=<repo>
export GITHUB_TOKEN=<token>
export GITHUB_PERSONAL=true   # false for an organisation repository
make flux-bootstrap
```

The script runs `flux bootstrap github` against `kubernetes/clusters/main`, then
creates the `sops-age` Secret in `flux-system`. Flux stores the token in-cluster
as the `flux-system` Git credentials, so switch to a read-only token after the
first push.

```bash
flux get kustomizations -w
```

Expected order: `cluster-settings`, `cluster-secrets`, `infra-controllers`,
`infra-services`, `apps`. That controllers layer waits on MetalLB, cert-manager,
Longhorn, metrics-server and three database operators, so allow several minutes.

| Symptom | Likely cause |
| --- | --- |
| `cluster-settings` or `cluster-secrets` fails to decrypt | `sops-age` Secret missing or contains the wrong key |
| `infra-controllers` fails on a namespace | A leftover object from a previous install |
| HelmRelease not ready | Pods cannot schedule or pull images; inspect `kubectl describe` |
| Post-build substitution error | A `${placeholder}` without a settings key; run `make check` |

## 9. DNS and the first HTTPS request

ExternalDNS creates `demo.<domain>` and `s3.<domain>`. It ships with
`dry-run: true`, so the first reconcile only logs the plan. Read that log, then
drop the flag, set `logLevel: info`, commit and push. Flux applies it on its next
interval, or `make flux-reconcile` applies it now.

```bash
curl -v "https://demo.<domain>"
curl -sS -o /dev/null -w '%{http_code}\n' "https://s3.<domain>/"
```

The S3 request is unauthenticated, so Garage answers with an S3 error code. Any
HTTP response proves that DNS, the VIP, the TLS sidecar and Garage are reachable.
`curl -f` would treat the expected error as a failure.

Certificates lag the issuer by about a minute:

```bash
kubectl -n traefik get certificate cluster-wildcard -w
kubectl -n garage get certificate garage-s3 -w
kubectl -n cert-manager get challenges,orders
```

A record still missing after that points at the controller log or the DNS setup
in [prerequisites.md](prerequisites.md).

## 10. Verify the Garage S3 layer

```bash
make garage-init
make s3-check
```

`make garage-init` gives each Garage pod its own zone, applies the layout at
`garage_capacity` per node, creates the five backup buckets and imports each
client key. Re-running it is safe. A replacement worker needs another run, and
the old node ID has to be removed by hand.

`make s3-check` covers per-client bucket isolation, presigned URLs and multipart
upload. Nothing tests Object Lock, which Garage does not have.

## 11. Run the smoke test

```bash
make smoke-test
```

It checks node readiness, the Traefik VIP, both certificates, the four data
services, the Garage DaemonSet, the S3 endpoint and the backup schedules. It does
not list objects; the first scheduled backup is the proof. See
[backup-restore.md](backup-restore.md) to trigger one.

## 12. Remove the installer ISO

The VMs prefer disk, which leaves the ISO as a fallback that can drop a node back
into maintenance mode when a disk boot fails. Detach it:

```bash
sops edit config/infrastructure.sops.yaml
# set proxmox.iso_attached: false
make tf-apply
```

Recreating a VM needs `iso_attached: true` again.

## 13. Keep the age key and Talos secrets safe

- Back the age key up outside the repository. Nothing decrypts without it,
  including `talos/secrets.sops.yaml`.
- Commit the encrypted Talos secrets bundle. Node recovery and config
  regeneration depend on it.
- Never commit the age key, `build/kubeconfig`, `build/talosconfig` or any
  `*.plain.*` file.

Day-two work continues in [operations.md](operations.md).
