# Secrets and rotation

SOPS encrypts files with age. The encrypted files live in the repository. The
age private key never does.

## How the files are encrypted

`.sops.yaml` has two rules:

- `config/**` and `talos/**` are plain configuration documents, so every scalar
  value is encrypted.
- All other `*.sops.yaml` files are Kubernetes manifests, so only `data` and
  `stringData` are encrypted. That keeps object names and namespaces readable in
  diffs.

`make secrets-init` encrypts each `*.example.yaml` to the matching
`*.sops.yaml`. It skips files that already exist unless you pass `FORCE=1`.
It also generates the Talos secrets bundle with `talosctl gen secrets` and
encrypts it.

The age key must be a classic X25519 key. age 1.4 generates post-quantum keys by
default and Flux 2.10 cannot decrypt them, so `secrets-init` asks for
`age-keygen -pq=false` and refuses to continue if it finds a post-quantum
identity.

## Working with encrypted files

```bash
# Edit in place
make secrets-edit FILE=kubernetes/clusters/main/settings/settings.sops.yaml

# Decrypt to stdout
sops -d kubernetes/clusters/main/settings/settings.sops.yaml

# Decrypt into a command without writing a file
sops exec-file config/infrastructure.sops.yaml 'scripts/tofu.sh plan {}'

# Re-encrypt all files after changing the recipient in .sops.yaml
make secrets-rotate
```

`make secrets-rotate` re-encrypts the files for the recipients in `.sops.yaml`
and refreshes the `sops-age` Secret when `build/kubeconfig` works.

## Where the in-cluster key lives

Flux reads encrypted manifests with the `sops-age` Secret in `flux-system`. The
key is `age.agekey` and the value is the age identity file.

`scripts/flux-bootstrap.sh` creates it. To recreate or update it manually:

```bash
kubectl -n flux-system create secret generic sops-age \
  --from-file=age.agekey="$SOPS_AGE_KEY_FILE" \
  --dry-run=client -o yaml | kubectl apply -f -
```

If decryption fails, Flux reports it on the Kustomization:

```bash
flux get kustomizations
kubectl -n flux-system logs deploy/kustomize-controller | grep -i sops
```

## Adding a new encrypted file

1. Create `path/name.example.yaml` with placeholder values.
2. Run `make secrets-init`. It encrypts the new example to
   `path/name.sops.yaml`.
3. Add `name.sops.yaml` to the relevant `kustomization.yaml`.
4. If it is a new settings value, add the key to the settings Secret and use it
   as `${key}` in the manifest.
5. Run `make check`, `make flux-reconcile`, and watch the Kustomization.

For a new Kubernetes Secret, keep the encrypted keys in `stringData` so SOPS
encrypts them individually. Do not use `data` with pre-encoded values unless the
consumer requires it.

## Rotation

### Age key

```bash
# 1. Generate a new classic key.
age-keygen -pq=false -o ~/.config/sops/age/new-key.txt
age-keygen -y ~/.config/sops/age/new-key.txt

# 2. Put the new public key into .sops.yaml, replacing the old one.

# 3. Re-encrypt everything with the new key available and the old one still
#    present in SOPS_AGE_KEY_FILE.
export SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt
make secrets-rotate

# 4. Update the in-cluster key and reconcile.
kubectl -n flux-system create secret generic sops-age \
  --from-file=age.agekey=~/.config/sops/age/new-key.txt \
  --dry-run=client -o yaml | kubectl apply -f -
make flux-reconcile

# 5. Verify, then destroy the old key and replace the key file.
```

`verification` means decrypting every file, committing, and letting Flux report
all Kustomizations healthy. Keep the old key until the new one has been used for
one successful reconciliation.

### Losing the age key

If the cluster still runs and you have cluster access, the in-cluster Secrets
are the plaintext source. Generate a new key, update `.sops.yaml`, and
re-encrypt from the live objects:

```bash
kubectl -n postgres get secret postgres-superuser -o yaml > /tmp/secret.yaml
sops --encrypt --in-place /tmp/secret.yaml   # after updating .sops.yaml
```

For `config/infrastructure.sops.yaml` the values are the ones you entered
originally, so they must be re-entered by hand. `talos/secrets.sops.yaml` cannot
be recovered from the cluster in full. You can continue running the cluster and
regenerate machine configs for existing nodes only if the bundle is replaced by
new secrets, which creates a new cluster identity. Keep an offline copy of the
key and of the secrets bundle.

### Cloudflare API token

Update `cloudflare-api-token.sops.yaml`, commit, then:

```bash
make flux-reconcile
```

The ClusterIssuer reads the token when it talks to Cloudflare. Existing
certificates remain valid until renewal.

### ExternalDNS TSIG key

Create a new key in Technitium, update `tsig-secret.sops.yaml`, and add the new
key name to the zone's dynamic update and zone transfer policies. If the key
name changes, update `external_dns_tsig_key_name` in the settings Secret too.
Then reconcile and restart the pod so it reads the new environment:

```bash
make flux-reconcile
kubectl -n external-dns rollout restart deploy/external-dns
```

Remove the old key from Technitium after the new pod has synced.

### Database passwords

The operators create the initial users from the Secrets. Changing a Secret alone
does not always change the password in the running database.

PostgreSQL:

```bash
NEW='<password>'
kubectl -n postgres patch secret postgres-app --type merge \
  -p "{\"stringData\":{\"password\":\"$NEW\"}}"
kubectl -n postgres exec -it postgres-1 -- psql -U postgres -c \
  "ALTER USER app WITH PASSWORD '$NEW';"
```

MariaDB:

```bash
kubectl -n mariadb patch secret mariadb-app --type merge \
  -p "{\"stringData\":{\"password\":\"$NEW\"}}"
kubectl -n mariadb exec -it mariadb-0 -- mariadb -uroot -p \
  -e "ALTER USER 'app'@'%' IDENTIFIED BY '$NEW';"
```

Valkey: update the `default` key in `valkey-auth`, rotate the ACL user through
`valkey-cli ACL SETUSER`, then roll the StatefulSet so the chart templates use
the new secret.

Elasticsearch: ECK manages the `elastic` user password. Rotate it through the
ECK file realm procedure rather than editing the generated Secret directly.

### Garage access keys

Garage cannot change the secret of an existing key in place.

1. Generate a new pair with `make garage-key`.
2. Import it and grant it the same bucket permissions with `make garage-init`
   after updating the Kubernetes Secrets (the script imports what is in the
   Secrets).
3. Confirm the backup client works with the new key.
4. Delete the old key with `garage key delete <old-id>`.

### Garage RPC secret

Changing `garage-rpc` requires restarting every Garage node. The cluster
protocol version is negotiated at startup, so use a simultaneous restart:

```bash
kubectl -n garage rollout restart daemonset/garage
```

Expect brief S3 unavailability. The node IDs and layout survive the restart
because the metadata directory is on the host path.

## What must never be committed

- The age private key (`keys.txt`, `*.agekey`).
- `build/kubeconfig`, `build/talosconfig`, and any other admin credential.
- Decrypted files, temporary files, and OpenTofu state.
- Real values in `*.example.yaml`. Those files are placeholders.

`.gitignore` covers the generated paths. Check with:

```bash
git status --ignored
git grep -nE 'REPLACE_WITH|BEGIN (RSA|EC|OPENSSH) PRIVATE KEY' -- . ':!*.example.yaml'
```

The second command should return only the intentional placeholders inside
examples and documentation.
