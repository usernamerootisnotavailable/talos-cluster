# Bootstrap runbook

This is the first-build sequence. Commands run from the repository root. The
scripts are written to be safe to re-run where that makes sense; `talos-apply`
skips nodes that already answer on their reserved address.

Before starting, work through [prerequisites.md](prerequisites.md). You need the
Proxmox API token, Cloudflare API token, a GitHub repository, and a machine
network with DHCP reservations for the six node addresses.

## 1. Create the secrets

```bash
make secrets-init
```

This creates the age key if needed, encrypts the example files to local
git-ignored paths, generates the database passwords, the five Garage S3 key
pairs, the Garage RPC secret, and `talos/secrets.sops.yaml`. It prints the
location of the age key. Move a copy of that key to your password manager now.

Expected output lists each encrypted file, the encrypted, skipped and generated
counts, and four next steps. The script replaces the placeholder recipient in
`.sops.yaml` with your age public key. If the key file's recipient is not listed
in `.sops.yaml`, it stops and asks you to update the recipients instead of
encrypting with the wrong key. The recipient change is local; keep the
placeholder in Git so a fresh clone can run `make secrets-init`. If the checkout
already contains encrypted files from another age key, it stops before decrypting
them. Restore the matching key, or run `FORCE=1 make secrets-init` to replace
every existing encrypted file.

## 2. Fill in the encrypted configuration

For a fresh setup, `make secrets-init` already filled the database passwords
and the five S3 key pairs. Review them with `sops edit` and replace any value you
already have. Enter the external credentials at the same time:

```bash
sops edit config/infrastructure.sops.yaml
sops edit config/gitops/settings.sops.yaml
sops edit config/secrets/secrets.sops.yaml
```

Minimum changes:

- Proxmox endpoint, token ID, token secret, node name and datastores.
- Every node name and VM ID. The VMs get their addresses from DHCP; keep the
  leases stable. Keep the API VIP, ingress VIP and S3 VIP outside the DHCP pool.
- Domain (also sets the S3 hostname `s3.<domain>`), ACME email, ingress VIP,
  S3 VIP.
- Do not edit the per-service Secret templates under `kubernetes/`. They
  contain `${...}` placeholders that Flux fills from the settings and secrets
  Secrets.
- The Cloudflare API token and the Technitium TSIG secret in
  `config/secrets/secrets.sops.yaml`. The TSIG secret must match the key name and
  HMAC secret you created in the
  [Technitium DNS policy](prerequisites.md#dns).
- `garage_capacity`, the per-node capacity used by `make garage-init`. The
  default 450G leaves room for metadata and snapshots on the 500 GB disk.
- The generated passwords and S3 keys are already set. If you replace them, keep
  Garage access key IDs in the `GK` plus 24 hex form. `make garage-init` imports
  them into Garage later and refuses all-zero values.
- `talos.schematic_id` is filled in by the next step, leave the placeholder.

The Cloudflare API token and Technitium TSIG secret remain as placeholders until
you fill them. Do not leave any other `REPLACE_WITH_...` or all-zero value in
place.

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

Create the DHCP reservations for the six node addresses before you create the
VMs. Set `mac` for each node if you want to reserve its address before the first
boot. If Proxmox assigns the MACs, run `make tf-apply` first, read the MACs from
`tofu -chdir=terraform output nodes`, create the reservations, and reboot the
VMs so they pick up the reserved addresses.

OpenTofu downloads the Talos ISO through Proxmox and creates six VMs. The VMs
boot the ISO, get their reserved addresses, and enter maintenance mode.

When the apply finishes, the inventory is in `build/talos/`:

```bash
cat build/talos/cluster.env
ls build/talos/inventory/
tofu -chdir=terraform output nodes
```

Terraform writes each `NODE_IP` from the QEMU guest agent. If the node does not
answer at that address, check the DHCP lease, the MAC address and the VLAN. See
`docs/troubleshooting.md`.

Before rendering the machine configurations, check that a worker sees the disk
serials:

```bash
talosctl --insecure -n <worker-ip> get disks -o yaml | grep -A5 symlinks
```

Each data disk should list a `/dev/disk/by-id/...` symlink ending in
`talos-longhorn` or `talos-garage`. If they are missing, the Proxmox disk has no
serial or the VM has not been power-cycled since it was added; the volume
selectors will not match.

## 5. Render the machine configurations

```bash
make talos-config
```

The script discovers the management interface for the API VIP through the
maintenance API, renders the patch templates, and runs `talosctl gen config` per
node. It writes `build/talos/<node>.yaml` and `build/talosconfig`.

If discovery fails, set `talos.interface` in the infrastructure file (usually
`eth0`) and re-run. Workers do not need an interface value.

## 6. Install Talos and bootstrap the cluster

```bash
make talos-apply
make talos-bootstrap
```

`talos-apply` applies each config to its maintenance address and waits for the
node on its reserved address. `talos-bootstrap` bootstraps etcd on the first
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

The expected order is `cluster-settings`, `cluster-secrets`,
`infra-controllers`, `infra-services`, `apps`. The controllers layer can take several minutes because
it waits for MetalLB, cert-manager, Longhorn, metrics-server, and the three
database operators.

Common first-run failures:

| Symptom | Likely cause |
| --- | --- |
| `cluster-settings` or `cluster-secrets` fails to decrypt | `sops-age` Secret missing or contains the wrong key |
| `infra-controllers` fails on a namespace | A leftover object from a previous install |
| HelmRelease not ready | Pods cannot schedule or pull images; inspect `kubectl describe` |
| Post-build substitution error | A `${placeholder}` without a settings key; run `make check` |

## 9. DNS and the first HTTPS request

ExternalDNS is configured to create the `demo.<domain>` and `s3.<domain>`
records in Technitium. The HelmRelease starts with `dry-run: true`, so the first
reconcile only logs the intended plan. Review it in the controller logs, then
remove that flag and set `logLevel` to `info`. Commit and push the change; Flux
applies it on its next interval, or run `make flux-reconcile`. After that the
records are created. If they are still missing, check the controller logs and
the Technitium TSIG policy in [prerequisites.md](prerequisites.md). Then:

```bash
curl -v "https://demo.<domain>"
curl -sS -o /dev/null -w '%{http_code}\n' "https://s3.<domain>/"
```

The S3 request is unauthenticated, so Garage answers with an S3 error code. Any
HTTP response proves that DNS, the VIP, the TLS sidecar and Garage are reachable;
`curl -f` would treat the expected error as a failure.

The certificates can take a minute after the ClusterIssuer is ready. Watch them
with:

```bash
kubectl -n traefik get certificate cluster-wildcard -w
kubectl -n garage get certificate garage-s3 -w
kubectl -n cert-manager get challenges,orders
```

## 10. Verify the Garage S3 layer

`make garage-init` assigns the three Garage pods to their own zones, applies the
layout with `garage_capacity` per node, creates the five backup buckets, and
imports each client key from its Secret. It is safe to re-run.

```bash
make garage-init
make s3-check
```

`make s3-check` verifies per-client bucket isolation, presigned URLs and
multipart upload. It does not test Object Lock because Garage has no Object
Lock. If a worker is replaced, run `make garage-init` again to add the new node
to the layout; the old node ID has to be removed manually.

## 11. Run the smoke test

```bash
make smoke-test
```

It checks node readiness, the Traefik VIP, the wildcard and S3 certificates, all
four data services, the Garage DaemonSet, the S3 endpoint, and the presence of
the backup schedules. It does not list S3 objects; the first scheduled backup is
the real proof. See [backup-restore.md](backup-restore.md) for triggering one
manually.

## 12. Remove the installer ISO

The VMs boot from disk first, so the ISO is only a fallback. Remove it to make
sure a failed disk boot cannot drop a node back into maintenance mode:

```bash
sops edit config/infrastructure.sops.yaml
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
