# Secrets and rotation

SOPS encrypts files with age. The encrypted files live in the repository. The
age private key never does.

## How the files are encrypted

`.sops.yaml` has three rules, evaluated in order:

- `config/gitops/*.sops.yaml` and `config/secrets/*.sops.yaml` hold Kubernetes
  manifests, so only `data` and `stringData` are encrypted. Kustomize can still
  read `kind` and `metadata`, and Flux decrypts the values when it applies the
  file.
- `config/*.sops.yaml` and `talos/*.sops.yaml` are plain configuration
  documents, so every value is encrypted. The `config/gitops` and
  `config/secrets` rule comes first, so those Kubernetes Secrets are encrypted
  as manifests instead.
- All other `*.sops.yaml` files are Kubernetes manifests, so only `data` and
  `stringData` are encrypted. That keeps object names and namespaces readable in
  diffs.

`make secrets-init` encrypts each `*.sops.yaml.example` to the matching local,
git-ignored `*.sops.yaml`. It skips files that already exist unless you pass
`FORCE=1`. If an existing file cannot be decrypted with the current age key, it
stops and prints the `FORCE=1` replacement command. For
`config/secrets/secrets.sops.yaml`, it fills empty or `REPLACE_WITH_*` values in
an existing file instead of skipping it.

It also generates the Talos secrets bundle with `talosctl gen secrets`, the five
Garage S3 key pairs, the database passwords, and `garage_rpc_secret`. S3 access
key IDs use `GK` followed by 24 hex characters, and secrets and passwords use 64
hex characters. External credentials (the Cloudflare API token and Technitium
TSIG secret) are left for manual entry. `make garage-init` runs after the cluster
is up and imports the five client S3 keys from the substituted Secrets.

The age key must be a classic X25519 key. age 1.4 generates post-quantum keys by
default and Flux 2.10 cannot decrypt them, so `secrets-init` asks for
`age-keygen -pq=false` and refuses to continue if it finds a post-quantum
identity.

## Working with encrypted files

```bash
# Edit in place
sops edit config/gitops/settings.sops.yaml

# Decrypt to stdout
sops -d config/gitops/settings.sops.yaml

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

## Adding a new encrypted value

1. Add the key with a placeholder to
   `config/gitops/settings.sops.yaml.example` or
   `config/secrets/secrets.sops.yaml.example`.
2. Run `make secrets-init`. It creates missing files and fills generated keys in
   `config/secrets/secrets.sops.yaml`. Use `sops edit <file>` for values it
   cannot generate.
3. Use `${key}` in the per-service Secret template or manifest.
4. Add the key to the table in `docs/configuration.md`.
5. Run `make check`, `make flux-reconcile`, and watch the Kustomization.

Keep the values in `stringData` so SOPS encrypts them individually. Do not use
`data` with pre-encoded values unless the consumer requires it.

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
  --from-file=age.agekey="$HOME/.config/sops/age/new-key.txt" \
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
umask 077
mkdir -p build/recover
kubectl -n postgres get secret postgres-superuser -o yaml \
  > build/recover/postgres-superuser.sops.yaml
sops --encrypt --in-place build/recover/postgres-superuser.sops.yaml
```

`build/` is git-ignored and the `*.sops.yaml` suffix makes the catch-all
creation rule match. Repeat for each Secret, assemble the replacement
`config/secrets/secrets.sops.yaml`, then remove `build/recover`.

For `config/infrastructure.sops.yaml` the values are the ones you entered
originally, so they must be re-entered by hand. `talos/secrets.sops.yaml` cannot
be recovered from the cluster in full. You can continue running the cluster and
regenerate machine configs for existing nodes only if the bundle is replaced by
new secrets, which creates a new cluster identity. Keep an offline copy of the
key and of the secrets bundle.

### Cloudflare API token

Update `cloudflare_api_token` in `config/secrets/secrets.sops.yaml`, commit, then:

```bash
make flux-reconcile
```

The ClusterIssuer reads the token when it talks to Cloudflare. Existing
certificates remain valid until renewal.

### ExternalDNS TSIG key

Create a new key in Technitium, update `external_dns_tsig_secret` in
`config/secrets/secrets.sops.yaml`, and add the new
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

### Garage S3 keys

Each backup client has its own key, scoped to its bucket. The value in
`config/secrets/secrets.sops.yaml` is the source of truth; Flux substitutes it
into the client Secret, and `make garage-init` imports the key and grants the
bucket. Garage has no IAM and no admin key.

1. Generate a new access key and secret pair. A Garage access key ID starts
   with `GK` followed by 24 hex characters; the secret can be 64 hex characters.

   ```bash
   printf 'GK%s\n' "$(openssl rand -hex 12)"
   openssl rand -hex 32
   ```

   Do not reuse the old access key ID: `garage-init` skips a key that already
   exists, so a changed secret under the same ID is not imported.
2. Update the matching `*_s3_*` keys in
   `config/secrets/secrets.sops.yaml` with `sops edit config/secrets/secrets.sops.yaml`.
3. Run `make garage-init`. It creates the new key and grants it the bucket.
   Commit the secrets change.
4. Confirm the backup client works: run `make s3-check` and wait for the next
   scheduled backup.
5. Delete the old key from Garage so it can no longer reach the bucket:

   ```bash
   kubectl -n garage exec -c garage <pod> -- /garage key delete <old-access-key>
   ```

### Garage RPC secret

The RPC secret authenticates Garage nodes to each other, not clients. Rotate it
during a maintenance window:

1. Generate a new value with `openssl rand -hex 32`.
2. Update `garage_rpc_secret` in `config/secrets/secrets.sops.yaml` with
   `sops edit config/secrets/secrets.sops.yaml` and reconcile.
3. Restart the DaemonSet so every pod reads the new value:
   `kubectl -n garage rollout restart ds/garage`.
4. While the rollout runs, old and new pods cannot talk to each other. With
   three nodes, two pods still form a quorum, but expect transient node errors.
   Wait for all three pods and run `make s3-check`.

Never update one pod only. A single node with a different secret is isolated
from the cluster.

## What must never be committed

- The age private key (`keys.txt`, `*.agekey`).
- `build/kubeconfig`, `build/talosconfig`, and any other admin credential.
- Decrypted files, temporary files, and OpenTofu state.
- Real values in `*.sops.yaml.example`. Those files are placeholders.
- The generated `config/*.sops.yaml` and `talos/secrets.sops.yaml` files. They
  are git-ignored and belong in your private secret backup, not Git.

`.gitignore` covers the generated paths. Check with:

```bash
git status --ignored
git grep -nE 'REPLACE_WITH|BEGIN (RSA|EC|OPENSSH) PRIVATE KEY' -- . ':!*.example'
```

This is a coarse scan. It excludes `*.example` files and returns intentional
mentions in documentation and scripts. Review any match in a manifest or
encrypted file; those are unexpected.
