#!/usr/bin/env bash
# One-time setup: create the age key (if needed), point .sops.yaml at it,
# encrypt the committed example files, and generate the Talos secrets bundle.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

command -v openssl >/dev/null 2>&1 || {
  echo "missing openssl (required to generate the Garage RPC secret)" >&2
  exit 1
}

key_file=${SOPS_AGE_KEY_FILE:-"$HOME/.config/sops/age/keys.txt"}
force=${FORCE:-0}

# The Talos secrets bundle is generated in a private temp directory outside the
# repository. The encrypted copy is built in a temp directory under talos/ and
# renamed into place, so an interrupt cannot leave plaintext at the tracked
# path. Both temp directories are removed on every exit path.
plain_dir=""
secrets_tmp_dir=""
cleanup() {
  if [[ -n "$plain_dir" ]]; then
    rm -rf "$plain_dir"
  fi
  if [[ -n "$secrets_tmp_dir" ]]; then
    rm -rf "$secrets_tmp_dir"
  fi
}
trap cleanup EXIT

mkdir -p "$(dirname "$key_file")"
chmod 700 "$(dirname "$key_file")" 2>/dev/null || true

if [[ ! -f "$key_file" ]]; then
  echo "==> no age key found; generating $key_file"
  # age v1.4+ generates post-quantum keys by default. Flux 2.10 and older
  # bundle an age library that cannot read them yet, so ask for a classic
  # X25519 key when the option exists.
  if ! age-keygen -pq=false -o "$key_file" >/dev/null 2>&1; then
    age-keygen -o "$key_file"
  fi
  chmod 600 "$key_file"
else
  echo "==> using age key $key_file"
fi

if grep -q '^AGE-SECRET-KEY-PQ-' "$key_file" 2>/dev/null; then
  echo "ERROR: $key_file contains a post-quantum age key." >&2
  echo "       Flux 2.10 cannot decrypt with it. Generate a classic key with:" >&2
  echo "         age-keygen -pq=false -o $key_file" >&2
  exit 1
fi

recipient=$(age-keygen -y "$key_file")
echo "==> age recipient: $recipient"

if grep -q 'REPLACE_WITH_YOUR_AGE_PUBLIC_KEY' .sops.yaml; then
  tmp=$(mktemp)
  sed "s|REPLACE_WITH_YOUR_AGE_PUBLIC_KEY|$recipient|g" .sops.yaml >"$tmp"
  mv "$tmp" .sops.yaml
  echo "==> .sops.yaml updated"
elif ! grep -q "$recipient" .sops.yaml; then
  echo "WARNING: .sops.yaml does not contain the public key for $key_file." >&2
  echo "         Update the age recipients in .sops.yaml before encrypting." >&2
  exit 1
fi

encrypted=0
skipped=0
while IFS= read -r -d '' src; do
  dst="${src%.example.yaml}.sops.yaml"
  if [[ -f "$dst" && "$force" != "1" ]]; then
    echo "==> exists, skipping $dst (FORCE=1 to replace)"
    skipped=$((skipped + 1))
    continue
  fi
  if [[ "$dst" == *"/garage/rpc-secret.sops.yaml" ]]; then
    # A node-visible placeholder would let Garage bind nodes with a known
    # secret; generate a fresh 32-byte value on first creation.
    sed "s|REPLACE_WITH_64_HEX_CHARS|$(openssl rand -hex 32)|" "$src" >"$dst"
  else
    cp "$src" "$dst"
  fi
  if ! sops --encrypt --in-place "$dst"; then
    rm -f "$dst"
    echo "ERROR: failed to encrypt $dst; plaintext copy removed" >&2
    exit 1
  fi
  echo "==> encrypted $dst"
  encrypted=$((encrypted + 1))
done < <(find config kubernetes -type f -name '*.example.yaml' -print0)

if [[ ! -f talos/secrets.sops.yaml || "$force" = "1" ]]; then
  plain_dir=$(mktemp -d "${TMPDIR:-/tmp}/talos-secrets.XXXXXX")
  plain="$plain_dir/secrets.yaml"
  echo "==> generating Talos secrets bundle"
  talosctl gen secrets -o "$plain"
  chmod 600 "$plain"

  # Encrypt into a sibling temp directory and rename into place. The override
  # makes sops match the talos/*.sops.yaml creation rule, so the whole document
  # is encrypted with the same rules as before.
  secrets_tmp_dir=$(mktemp -d talos/.secrets-tmp.XXXXXX)
  tmp_secrets="$secrets_tmp_dir/secrets.sops.yaml"
  if ! sops --encrypt --input-type yaml --output-type yaml \
    --filename-override talos/secrets.sops.yaml \
    --output "$tmp_secrets" "$plain"; then
    echo "ERROR: failed to encrypt the Talos secrets bundle" >&2
    exit 1
  fi
  if ! sops --decrypt "$tmp_secrets" >/dev/null 2>&1; then
    echo "ERROR: encrypted Talos secrets bundle failed validation" >&2
    exit 1
  fi
  mv -f "$tmp_secrets" talos/secrets.sops.yaml
  rm -rf "$secrets_tmp_dir"
  secrets_tmp_dir=""
  echo "==> encrypted talos/secrets.sops.yaml"
else
  if ! sops --decrypt talos/secrets.sops.yaml >/dev/null 2>&1; then
    echo "ERROR: talos/secrets.sops.yaml is not valid SOPS output." >&2
    echo "       If it contains a plaintext bundle, remove it and re-run with FORCE=1." >&2
    exit 1
  fi
  echo "==> talos/secrets.sops.yaml exists, keeping it"
fi

cat <<EOF

Encrypted ${encrypted} example file(s), skipped ${skipped}.

Next steps:
  1. Edit the values (topology, credentials, domain) in the encrypted files:
       make secrets-edit FILE=config/infrastructure.sops.yaml
       make secrets-edit FILE=kubernetes/clusters/main/settings/settings.sops.yaml
       make secrets-edit FILE=kubernetes/infrastructure/services/postgres/credentials.sops.yaml
     ... and the other *.sops.yaml files under kubernetes/.
  2. After the cluster is up, assign the Garage layout and import the client
     keys from the edited Secrets:
       make garage-init
  3. Register the Image Factory schematic and store its ID:
       make schematic
  4. Follow docs/bootstrap.md.

Keep $key_file out of this repository. It is the only key that can decrypt these files.
EOF
