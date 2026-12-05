# Troubleshooting

## Bootstrap and Talos

### A VM never reports a DHCP address

The inventory `NODE_DHCP_IP` is empty and `make talos-config` cannot find the
node.

1. Open the Proxmox console for the VM. The Talos maintenance screen prints the
   address it received.
2. If the screen shows no address, the bridge has no DHCP server or the VLAN is
   wrong.
3. Confirm the QEMU guest agent is running in the guest. `proxmox.agent` is
   enabled in OpenTofu, but the Talos ISO must include the
   `siderolabs/qemu-guest-agent` extension. It is part of `talos/schematic.yaml`,
   and `talos.installer_image` is derived from the same schematic.
4. Re-run `make tf-apply` after fixing the network. `local_file` inventory
   entries refresh with the new address.

### `make talos-config` cannot discover the interface

Set `talos.interface` in `config/infrastructure.sops.yaml`. In a Proxmox VM with
a virtio NIC it is usually `eth0`, but it can be `ens18` depending on the machine
type. The maintenance API shows the real name:

```bash
talosctl --insecure -n <maintenance-ip> get links
```

Then re-run `make talos-config`.

### `make talos-apply` fails during install

- Check the Proxmox console for the installer error.
- Verify the install disk. `talos.install_disk` defaults to `/dev/sda`. If the
  SCSI controller differs, the OS disk may be another device. Use
  `talosctl get disks --insecure -n <maintenance-ip>` to see the real names.
- The generated `UnattendedInstallConfig` has `wipe: false`. A disk that already
  contains a foreign partition table may be rejected. Wipe it from the Talos
  maintenance shell with `talosctl wipe disk <device>`, then re-apply.
- Ensure the VM has enough memory. The installer needs the configured 4 GiB on
  control planes.

### A node boots the installer again after a reboot

The VM has the ISO attached and the disk did not boot. This can wipe the OS disk.
Check `proxmox.iso_attached` and set it to `false` after the installation. On a
node that already re-entered maintenance mode, re-check that the OS disk is
intact before applying config again.

### The API VIP does not answer

- Confirm `talos.api_vip` is set and outside the DHCP range.
- Check that all control planes show the VIP owner. `talosctl -n <cp> get links`
  and `talosctl -n <cp> get vip` show the state.
- Test direct access to port 6443 on a control plane address. If the direct
  address works, the issue is the VIP advertisement, not the API server.
- If `api_vip` is empty, the kubeconfig points at the first control plane. That
  is expected.

### `kubectl` returns certificate errors after a rebuild

Regenerate the kubeconfig:

```bash
make kubeconfig
export KUBECONFIG=$PWD/build/kubeconfig
```

If the cluster was rebuilt from a new secrets bundle, the old kubeconfig and
talosconfig are invalid. Regenerate both with `make talos-config` and
`make kubeconfig`.

### `make secrets-init` says the settings Secret moved

The GitOps settings Secret now lives in `config/gitops/`. On a clone from before
that move, the encrypted file is still under
`kubernetes/clusters/main/settings/`. Move it before rerunning the script:

```bash
mkdir -p config/gitops
git mv kubernetes/clusters/main/settings/settings.sops.yaml \
  config/gitops/settings.sops.yaml
make secrets-init
```

The `cluster-settings` Kustomization now reconciles `./config/gitops`, so the old
path is never applied.

## Flux

### Kustomization reports a decryption error

```bash
flux get kustomizations
kubectl -n flux-system get secret sops-age
```

Recreate the Secret with the current age key:

```bash
kubectl -n flux-system create secret generic sops-age \
  --from-file=age.agekey="$SOPS_AGE_KEY_FILE" \
  --dry-run=client -o yaml | kubectl apply -f -
flux reconcile kustomization cluster-settings --with-source
flux reconcile kustomization cluster-secrets --with-source
```

If the age key is post-quantum (`AGE-SECRET-KEY-PQ-`), Flux 2.10 cannot read it.
Generate a classic key with `age-keygen -pq=false`, update `.sops.yaml`, run
`make secrets-rotate`, and recreate the Secret.

### Post-build substitution fails

```
variable 'foo' not found
```

A manifest uses `${foo}` but neither the settings nor the secrets Secret has a
key `foo`. Add it to `config/gitops/settings.sops.yaml` or
`config/secrets/secrets.sops.yaml`, commit, push, reconcile. `make check` finds
this before Flux does when the encrypted files are decryptable.

### HelmRelease stays not ready

```bash
flux get helmreleases -A
kubectl -n <namespace> describe pod <pod>
kubectl -n <namespace> get events --sort-by=.lastTimestamp
```

Common causes: an image pull failure, a PVC waiting on Longhorn, or a CRD that
is installed by another release that is not ready. Check `dependsOn` in the
HelmRelease.

### First reconcile fails with "no matches for kind"

A CRD is not installed yet. Flux retries. If it keeps failing, check that the
operator HelmRelease is Ready and that the chart installed its CRDs. Look at
`flux get helmreleases` and `kubectl get crd | grep <group>`.

### A settings change did not take effect

Flux does not automatically re-run dependents when the Secret they substitute
from changes. Run `make flux-reconcile`.

## Ingress and certificates

### Traefik Service has no external IP

```bash
kubectl -n traefik get svc traefik
kubectl -n metallb-system get ipaddresspool,l2advertisement
kubectl -n metallb-system get pods
kubectl -n metallb-system logs ds/metallb-speaker
```

The pool must contain the `ingress_vip` and the speaker must run on a worker. If
the speaker is Pending, check the worker role label with
`kubectl get nodes -l node-role.kubernetes.io/worker` and run
`make workers-label` if it is missing.

### `curl` gets connection refused on the VIP

Check that the VIP is inside the subnet and outside DHCP, that the client is on
the same L2 segment, and that the MetalLB speaker pod on a worker is Ready. L2
mode does not cross routers; a client on another subnet needs routing to the VIP.

### The certificate stays in `False`

```bash
kubectl -n traefik describe certificate cluster-wildcard
kubectl -n cert-manager get challenges,orders
kubectl -n cert-manager logs deploy/cert-manager
```

Common causes:

- The Cloudflare token lacks `Zone:Read` or `DNS:Edit`.
- The token Secret is not in `cert-manager`. ClusterIssuer credentials are read
  from the cert-manager namespace by default.
- The zone does not match the domain in the Certificate.
- Let's Encrypt rate limits after repeated staging and production attempts.

Use the staging ACME server while iterating, then switch `acme_server` back to
production and reconcile.

### HTTPS serves the wrong certificate

Traefik's default TLS store points at `cluster-wildcard-tls`. If a router
specifies its own `tls.secretName`, that certificate wins. Check the
IngressRoute. For per-host certificates, ensure the Certificate object is Ready.

### ExternalDNS creates no record

```bash
kubectl -n external-dns get pods
kubectl -n external-dns logs deploy/external-dns --tail=100
kubectl -n demo get ingressroute demo -o yaml
```

The most common cause is a missing `external-dns.kubernetes.io/target`
annotation. The `traefik-proxy` source has no load balancer status to read and
skips routes without it.

A `REFUSED` response from Technitium means the TSIG key, security policy, or
zone update setting does not match. Check the key name, the secret, the
`*.${domain}` policy row, and that the policy allows `A`, `AAAA`, and `TXT`.

If the log reports an AXFR failure, ExternalDNS cannot read the zone and will
not apply changes. Check the zone transfer setting and the `external-dns`
entry in the zone transfer TSIG key list.

ExternalDNS deletes only records it owns through a TXT record. If a WireGuard
DDNS record disappears, stop and check `txtOwnerId` and the dry-run plan before
reconciling again.

## Scheduling and admission

### MetalLB, Longhorn or Garage pods stay Pending

These workloads select `node-role.kubernetes.io/worker`. Talos cannot set role
labels with the kubelet identity, so the label is applied by
`make workers-label` (and automatically by `talos-bootstrap` and
`talos-apply`).

```bash
kubectl get nodes -l node-role.kubernetes.io/worker
kubectl -n metallb-system get pods -o wide
kubectl -n longhorn-system get pods -o wide
kubectl -n garage get pods -o wide
```

If the first command prints no workers, run:

```bash
make workers-label
```

Do not add the role label through `KubeNodeConfig`. NodeRestriction rejects
`node-role.kubernetes.io/*` labels when the node applies them.

### Pods are rejected by Pod Security Admission

```bash
kubectl get namespace <name> --show-labels
kubectl -n <name> get events
```

Talos enforces the `baseline` profile by default. Three namespaces must enforce
`privileged`:

- `longhorn-system` for Longhorn's privileged components.
- `metallb-system` because the speaker uses host networking and adds `NET_RAW`.
- `garage` because Garage writes its node-local metadata and data through
  `hostPath` volumes, and baseline forbids `hostPath`. The containers stay
  hardened: Garage drops all capabilities and uses a read-only root filesystem,
  and the nginx sidecar runs unprivileged.

`elasticsearch` stays at `baseline`. ECK's prepare-fs and keystore init
containers do not need privileged admission, and the Elasticsearch resource
disables mmap. If you enable mmap with a privileged sysctl init container,
switch the namespace to privileged.

The namespace manifests in `infrastructure/controllers/namespaces.yaml` set
these labels. If a namespace was created manually, label it or delete it and let
Flux recreate it.

## Longhorn

### Longhorn hangs on `iscsid` or cannot attach volumes

The Talos image must include `siderolabs/iscsi-tools` and
`siderolabs/util-linux-tools`. Check:

```bash
talosctl -n <worker-ip> get extensions
```

Rebuild the image from `talos/schematic.yaml`, rerun `make schematic`, update the
schematic ID, and reinstall or upgrade the nodes.

### Longhorn shows no disk on a worker

```bash
talosctl -n <worker-ip> get volumestatus
talosctl -n <worker-ip> get mountstatus
kubectl -n longhorn-system get nodes.longhorn.io
```

The worker must have `/var/mnt/longhorn` mounted. If the user volume is missing,
the disk selector did not match. Compare `talos.longhorn_serial` with the
`symlinks` list from `talosctl -n <worker-ip> get disks -o yaml`. The selector
matches a `/dev/disk/by-id/...` symlink ending in that serial. The `serial`
column can be empty on kernels before 7.1, so `symlinks` is the field to check.

### A volume is degraded and cannot rebuild

Check free space on all three workers and the replica count of the volume. App
volumes use three replicas; with three workers, one unavailable worker leaves no
spare node for a rebuild until it returns. Database volumes use the
`longhorn-db` class with one replica, so a lost node also loses that database
instance's volume. The remaining instances keep quorum. Delete the faulted pod
or PVC only after confirming the operator can recreate the instance from the
primary; see the operator section below.

## Databases

### PostgreSQL cluster is not Ready

```bash
kubectl -n postgres get cluster postgres
kubectl -n postgres get pods
kubectl -n postgres logs postgres-1 -c postgres
kubectl -n postgres describe pod postgres-1
```

Check PVC binding first. If Longhorn is unhealthy, CNPG cannot start.

### PostgreSQL backups fail

```bash
kubectl -n postgres get objectstore garage -o yaml
kubectl -n postgres get backup
kubectl -n postgres logs postgres-1 -c plugin-barman-cloud
```

The ObjectStore needs an endpoint with the scheme, the region from `s3_region`,
path addressing, and the bucket must exist. Check that `s3.<domain>` resolves from
the Postgres pods and that the certificate is valid; run `make s3-check` to test
the key and bucket independently.

### MariaDB is not Ready

```bash
kubectl -n mariadb get mariadb
kubectl -n mariadb get pods
kubectl -n mariadb get events --sort-by=.lastTimestamp
```

With replication enabled, the operator waits for the primary before creating
replicas. A stale PVC from a previous install can block the bootstrap. Remove the
old PVCs only after confirming the data is disposable.

### Elasticsearch pod crash-loops

```bash
kubectl -n elasticsearch get elasticsearch
kubectl -n elasticsearch describe pod elasticsearch-es-default-0
kubectl -n elasticsearch logs elasticsearch-es-default-0 -c elasticsearch
```

Check the heap against the container limit. `ES_JAVA_OPTS` is set to
`-Xms${elasticsearch_heap} -Xmx${elasticsearch_heap}`, and the container limit is
2 GiB by default. A heap larger than the limit will be killed. The
`elasticsearch` namespace is intentionally at `baseline`; ECK's init containers
do not require privileged admission. If you add a privileged sysctl init
container to enable mmap, change the namespace to privileged.

### Elasticsearch snapshot repository verification fails

```bash
kubectl -n elasticsearch logs job/<setup-job>
```

The setup CronJob runs hourly. It fails when the bucket does not exist, the
keystore Secret is missing, or the endpoint is unreachable from the Elasticsearch
pods. Confirm the values in `elasticsearch-s3-keystore`, confirm the `garage`
repository and `garage-daily` policy exist, then run `make s3-check`.

### Valkey authentication fails

The `default` ACL user password comes from `valkey-auth/default`. Sentinel has its
own password in `valkey-auth/sentinel`. Reading the wrong key produces
`WRONGPASS`. If you changed the Secret, restart the StatefulSet so the generated
ACL configuration is rebuilt.

### Valkey HAProxy never becomes ready

```bash
kubectl -n valkey get pods
kubectl -n valkey logs deploy/valkey-haproxy
kubectl -n valkey exec -it valkey-0 -- valkey-cli -a "$PW" --no-auth-warning INFO replication
```

HAProxy needs Sentinels to agree on a master. If the Sentinel quorum is not
healthy, HAProxy has no backend. Check the sentinel pods and their logs.

## Garage

### `make garage-init` fails

The script waits for the DaemonSet, then runs the Garage CLI in one pod. Check
that all three pods are Ready and that the client Secrets exist:

```bash
kubectl -n garage get pods -o wide
kubectl -n garage logs ds/garage -c garage
kubectl -n postgres get secret postgres-s3
kubectl -n flux-system get secret cluster-settings
```

A missing `garage_capacity` key fails the script immediately. A pod that cannot
start usually means the hostPath mount is missing; see the next sections.

### The Garage layout shows two nodes or an old node

`make garage-init` adds pods that are missing from the layout; it does not
remove nodes. After a worker replacement, add the new node first, then remove
the old node ID:

```bash
kubectl -n garage exec -c garage <pod> -- /garage status
kubectl -n garage exec -c garage <pod> -- /garage layout remove <node-id>
kubectl -n garage exec -c garage <pod> -- /garage layout apply --version <next-version>
```

Do not remove a node while only two nodes remain. Replication factor 3 needs
three nodes, so add the replacement before removing the old entry.

### The S3 certificate is not Ready

```bash
kubectl -n garage get certificate garage-s3 -w
kubectl -n cert-manager get challenges,orders
```

The certificate uses the same `letsencrypt` ClusterIssuer and Cloudflare token
as the wildcard. A DNS-01 failure here usually means the Cloudflare token or the
zone changed. The nginx sidecar waits for the `garage-s3-tls` Secret before it
becomes Ready.

### The S3 host returns a certificate name mismatch

The sidecar serves the certificate for `s3.<domain>`. Use that exact host, not
the Service name or the VIP address. Check the certificate SANs with:

```bash
kubectl -n garage get certificate garage-s3 -o jsonpath='{.spec.dnsNames}'
```

### Garage cannot write to the host path

The Talos worker patch must mount the disk at `/var/mnt/garage`, and Garage
writes under that path. If the mount is missing, re-apply the
worker machine config and reboot the node.

```bash
kubectl -n garage get pods -o wide
kubectl -n garage logs ds/garage -c garage
```

Also check that `garage_capacity` leaves room on the disk. Garage stops accepting
writes when a node's data directory fills.

### `make s3-check` fails

The check pod uses the `postgres-s3` and `mariadb-s3` Secrets. Confirm the
Garage DaemonSet is Ready, the layout contains all three nodes, and the endpoint
resolves from a pod:

```bash
kubectl -n garage get pods
kubectl -n garage exec -c garage <pod> -- /garage status
kubectl -n garage exec -c garage <pod> -- /garage layout show
```

The check writes and deletes probe objects in the postgres bucket. A failure on
bucket isolation means the two keys were granted the wrong bucket; rerun
`make garage-init` to reapply the grants.

If the pod cannot resolve `s3.<domain>`, the node resolver is not using
Technitium. Check `nameservers` in the infrastructure file and the Technitium
forwarder zone. If DNS resolves but the connection times out, check the Service
source ranges: only the management and pod CIDRs are allowed.

### A bucket is inaccessible after replacing a node

The DaemonSet starts a pod on the new worker, but the node is not part of the
layout until `make garage-init` runs. Run it, confirm the new node appears in
`layout show`, then verify the bucket through `make s3-check`.

## Backups

### Nothing appears in a bucket

- Confirm the bucket exists in the `make garage-init` output and through
  `aws s3 ls`.
- Confirm `make garage-init` imported the service Secret key and granted it the
  bucket. Rerun it; the script is safe to repeat.
- Check the service-specific status object and pod logs.
- For Elasticsearch, the CronJob must have run at least once before SLM can
  execute.

### Restore fails with "server not found"

PostgreSQL `serverName` in the recovery Cluster must match the original cluster
name (`postgres`), not the backup bucket name. The `ObjectStore` and the
`externalClusters` entry are both named `garage`; check that the plugin
`barmanObjectName` matches.

## Resource pressure

If the kubelet starts evicting pods, check requests and limits:

```bash
kubectl top nodes
kubectl describe node <node> | sed -n '/Allocated resources/,/Events/p'
```

`kubectl top` uses metrics-server. If it fails, check the APIService and the
metrics-server pod:

```bash
kubectl get apiservice v1beta1.metrics.k8s.io
kubectl -n kube-system get pods -l app.kubernetes.io/name=metrics-server
kubectl -n kube-system logs deploy/metrics-server
```

The default database sizes and the one-replica database class fit the specified
100 GiB Longhorn disks. Lower the database requests or add workers before raising
replica counts; app PVCs use three Longhorn replicas and consume a full copy on
every worker.
