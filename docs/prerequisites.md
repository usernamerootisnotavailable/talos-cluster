# Prerequisites

## Workstation tools

Install these before running any `make` target. Versions are the ones this
repository was built and validated with.

| Tool | Version | Notes |
| --- | --- | --- |
| OpenTofu | 1.13.9 | Terraform 1.10 or newer also works: `export TF=terraform`. |
| sops | 3.13.3 | Any 3.x release that supports age recipients. |
| age | 1.3+ | `secrets-init` requests a classic X25519 key with `-pq=false`. age 1.4 is fine, but do not use a post-quantum key. |
| talosctl | 1.14.7 | Must match the Talos version in the configuration. |
| kubectl | 1.33+ | 1.37 is what the cluster runs. |
| flux | 2.10.1 | Used for bootstrap and reconciliation. |
| git, make, curl, openssl | current | Standard distribution packages are fine. |

`make tools` checks the list. `make check` runs static validation and does not
need Proxmox access.

Optional for the runbook commands: `aws` (S3 examples), `jq` (JSON formatting),
and `longhornctl` (Longhorn disk resize). `make tools` does not require them.

## Proxmox

- Proxmox VE 8 or 9 with API access enabled.
- One or more cluster nodes that can run the six VMs. Each node needs enough
  memory and cores for the sizes in `config/infrastructure.sops.yaml.example`.
- All three workers are needed for Garage. The object store keeps three copies
  with replication factor 3, one zone per worker, and loses quorum if two
  workers are unavailable.
- An ISO-capable datastore reachable from the selected node. The Talos ISO is
  downloaded through the Proxmox API.
- A datastore for VM disks. The example uses `local-lvm` for both OS and data
  disks; set `data_datastore_id` separately if the 500 GB disks live elsewhere.
- A bridge and optional VLAN tag for the management network.
- DHCP reservations for the six node addresses, or long leases. The VMs use
  DHCP and Terraform reads the leased address from the QEMU guest agent; keep
  each lease stable so the inventory does not go stale. The DHCP server must
  hand out the Technitium address as DNS.
- The VM IDs in the configuration must be free, or the names must be new.
- Correct time on the Proxmox host. Talos needs a roughly correct clock before
  it can validate certificates.

### API token

Create a dedicated token, for example `terraform@pve!talos`. The token needs:

```
VM.Allocate
VM.Config.CPU
VM.Config.Disk
VM.Config.Memory
VM.Config.Network
VM.Config.Options
VM.PowerMgmt
Datastore.AllocateSpace
Datastore.AllocateTemplate
Datastore.Audit
Sys.Audit
Sys.Modify
```

With `pveum`:

```bash
pveum role add TalosTerraform -privs "VM.Allocate,VM.Config.CPU,VM.Config.Disk,VM.Config.Memory,VM.Config.Network,VM.Config.Options,VM.PowerMgmt,Datastore.AllocateSpace,Datastore.AllocateTemplate,Datastore.Audit,Sys.Audit,Sys.Modify"
pveum user add terraform@pve
pveum acl modify / --users terraform@pve --roles TalosTerraform
pveum user token add terraform@pve talos --privsep 0
```

The token value is shown once. Record the token secret and token ID
(`terraform@pve!talos`) in `config/infrastructure.sops.yaml`.

The Proxmox API certificate must be trusted by the workstation. If Proxmox uses
its default self-signed certificate, install that CA in the workstation trust
store. Set `proxmox.insecure: true` only on a management network you trust;
it disables certificate verification for the VM API.

## Cloudflare

cert-manager validates the wildcard certificate with a DNS-01 challenge. Create
an API token scoped to the zone:

```
Zone:Read
DNS:Edit
```

The token belongs in
`config/secrets/secrets.sops.yaml` under `cloudflare_api_token`.
The zone must already exist in the Cloudflare account. ACME does not need a
public A record for the ingress hostname. ExternalDNS writes only to
Technitium, so public Cloudflare records are unchanged.

## DNS

ExternalDNS creates app records and the `s3.<domain>` record in a Technitium
Forwarder zone. The DHCP server must hand the Technitium address to the nodes as
DNS so pods can resolve the S3 endpoint. Before the cluster can publish records,
configure the DNS server:

1. Create a TSIG key named `external-dns` with HMAC-SHA256.
2. In the `${domain}` Forwarder zone, allow dynamic updates and add a security
   policy for the `external-dns` key on `*.${domain}` with the record types
   `A`, `AAAA`, and `TXT`.
3. Allow zone transfer for the same TSIG key. ExternalDNS reads existing
   records with AXFR before it updates or deletes them.

Set `technitium_dns_host` and `external_dns_tsig_key_name` in the GitOps
settings Secret, and put the TSIG secret in
`config/secrets/secrets.sops.yaml` under `external_dns_tsig_secret`.
The zone keeps its `this-server` forwarder, so names without a local record
still resolve through public DNS.

Do not place the ingress VIP, the S3 VIP, or the API VIP inside the DHCP pool.
Keep the six node leases stable; reservations are recommended.

## GitHub

- An empty public repository (or an existing one you are willing to overwrite).
- A token with repository contents write access for `flux bootstrap github`.
  The token is read from `GITHUB_TOKEN`, is not committed to Git, and is stored
  in the cluster as the `flux-system` Git credentials Secret. After bootstrap,
  a read-only token is sufficient for Flux.
- The repository must be pushed before Flux bootstrap, because Flux reads the
  cluster definition from the remote branch.

## Age key

`make secrets-init` creates `$SOPS_AGE_KEY_FILE` (default
`~/.config/sops/age/keys.txt`) when it is missing. Keep that file outside the
repository and back it up separately. It is the only key that can decrypt the
configuration and the Talos secrets bundle.

If you already have an age key, point `SOPS_AGE_KEY_FILE` at it. The key must be
a classic X25519 key. age 1.4 generates post-quantum keys by default; Flux 2.10
cannot read them, and `secrets-init` refuses to continue with one.

## Resource summary

| Item | Required |
| --- | --- |
| Proxmox CPU | 3 x 4 vCPU control planes + 3 x 6 vCPU workers = 30 vCPU allocated |
| Proxmox memory | 3 x 4 GiB + 3 x 24 GiB = 84 GiB allocated |
| Datastore space | 6 x 40 GB OS + 3 x 100 GB Longhorn + 3 x 500 GB Garage |
| Network | 6 DHCP reservations, 1 API VIP, 1 ingress VIP, 1 S3 VIP |
| Cloudflare | One zone, one scoped API token |
