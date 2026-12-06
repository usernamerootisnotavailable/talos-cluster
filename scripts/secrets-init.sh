#!/usr/bin/env bash
# One-time setup: create the age key (if needed), point .sops.yaml at it,
# encrypt the committed example files, and generate the Talos secrets bundle.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

command -v openssl >/dev/null 2>&1 || {
  echo "missing openssl (required to generate secret values)" >&2
  exit 1
}

key_file=${SOPS_AGE_KEY_FILE:-"$HOME/.config/sops/age/keys.txt"}
force=${FORCE:-0}

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/secrets-init.XXXXXX")
secrets_tmp_dir=""
talos_tmp_dir=""
cleanup() {
  rm -rf "$work_dir"
  [[ -z "$secrets_tmp_dir" ]] || rm -rf "$secrets_tmp_dir"
  [[ -z "$talos_tmp_dir" ]] || rm -rf "$talos_tmp_dir"
}
trap cleanup EXIT

generated_count=0
encrypted=0
skipped=0

# Generate a value for a locally created secret. External credentials
# (Cloudflare API token, Technitium TSIG secret, Proxmox token) are not
# generated; they must come from those services.
generated_value() {
  local key=$1
  case "$key" in
    *_s3_access_key_id|*_s3_access_key)
      printf 'GK%s\n' "$(openssl rand -hex 12)"
      ;;
    *_s3_secret_access_key|*_s3_secret_key)
      openssl rand -hex 32
      ;;
    *_password|garage_rpc_secret)
      openssl rand -hex 32
      ;;
    *)
      return 1
      ;;
  esac
}

# Print every stringData key in an example file, one per line.
example_keys() {
  awk '
    /^stringData:[[:space:]]*$/ { in_data=1; next }
    in_data && /^[^[:space:]]/ { in_data=0 }
    in_data && /^[[:space:]]{2}[A-Za-z0-9_]+:/ {
      sub(/^[[:space:]]{2}/, "")
      sub(/:.*/, "")
      print
    }
  ' "$1"
}

# Replace empty or REPLACE_WITH_* values in a plaintext example.
render_generated_secrets() {
  local src=$1 dst=$2 line key value
  : >"$dst"
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^([[:space:]]{2})([A-Za-z0-9_]+):[[:space:]]*(.*)$ ]]; then
      key=${BASH_REMATCH[2]}
      if [[ -z "${BASH_REMATCH[3]}" || "${BASH_REMATCH[3]}" == REPLACE_WITH_* ]]; then
        if value=$(generated_value "$key"); then
          line="${BASH_REMATCH[1]}${key}: ${value}"
          generated_count=$((generated_count + 1))
        fi
      fi
    fi
    printf '%s\n' "$line" >>"$dst"
  done <"$src"
}

# Encrypt a plaintext YAML file to dst, validate it, then move it into place.
encrypt_secrets_file() {
  local plain=$1 dst=$2 output
  secrets_tmp_dir=$(mktemp -d "$(dirname "$dst")/.secrets.tmp.XXXXXX")
  output="$secrets_tmp_dir/secrets.sops.yaml"
  if ! sops --encrypt --input-type yaml --output-type yaml \
    --filename-override "$dst" --output "$output" "$plain"; then
    echo "ERROR: failed to encrypt $dst" >&2
    return 1
  fi
  if ! sops --decrypt "$output" >/dev/null 2>&1; then
    echo "ERROR: encrypted $dst failed validation" >&2
    return 1
  fi
  mv -f "$output" "$dst"
  rm -rf "$secrets_tmp_dir"
  secrets_tmp_dir=""
}

# Fill empty or placeholder values in an existing encrypted Secret without
# writing plaintext to a tracked path.
fill_existing_secrets() {
  local file=$1 example=$2 key current value
  if ! sops decrypt "$file" >/dev/null 2>&1; then
    echo "ERROR: cannot decrypt $file with $key_file" >&2
    echo "       Set SOPS_AGE_KEY_FILE to the matching age key." >&2
    return 1
  fi
  while IFS= read -r key; do
    current=$(sops decrypt --extract "[\"stringData\"][\"$key\"]" "$file" 2>/dev/null || true)
    if [[ -z "$current" || "$current" == REPLACE_WITH_* || "$current" == "null" ]]; then
      if value=$(generated_value "$key"); then
        printf '"%s"' "$value" | sops set --value-stdin "$file" "[\"stringData\"][\"$key\"]" >/dev/null
        echo "==> generated $key"
        generated_count=$((generated_count + 1))
      fi
    fi
  done < <(example_keys "$example")
}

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

if grep -qE '^[[:space:]]*age:[[:space:]]*REPLACE_WITH_YOUR_AGE_PUBLIC_KEY[[:space:]]*$' .sops.yaml; then
  tmp=$(mktemp)
  sed -E "s|^([[:space:]]*age:[[:space:]]*)REPLACE_WITH_YOUR_AGE_PUBLIC_KEY[[:space:]]*\$|\1$recipient|" .sops.yaml >"$tmp"
  mv "$tmp" .sops.yaml
  echo "==> .sops.yaml updated"
elif ! grep -q "$recipient" .sops.yaml; then
  echo "WARNING: .sops.yaml does not contain the public key for $key_file." >&2
  echo "         Update the age recipients in .sops.yaml before encrypting." >&2
  exit 1
fi

while IFS= read -r -d '' src; do
  dst="${src%.example}"
  if [[ -f "$dst" && "$force" != "1" ]]; then
    if ! grep -q '^sops:' "$dst"; then
      echo "ERROR: $dst exists but is not SOPS-encrypted (interrupted run?)." >&2
      echo "       Remove it and re-run, or rerun with FORCE=1 to regenerate it." >&2
      exit 1
    fi
    if ! sops decrypt "$dst" >/dev/null 2>&1; then
      echo "ERROR: $dst is encrypted to a different age key." >&2
      echo "       Restore the matching key, or replace it from its example with:" >&2
      echo "         FORCE=1 make secrets-init" >&2
      echo "       FORCE=1 overwrites every existing encrypted file." >&2
      exit 1
    fi
    if [[ "$dst" == "config/secrets/secrets.sops.yaml" ]]; then
      echo "==> filling generated placeholders in $dst"
      fill_existing_secrets "$dst" "$src"
    else
      echo "==> exists, skipping $dst (FORCE=1 to replace)"
      skipped=$((skipped + 1))
    fi
    continue
  fi

  if [[ "$dst" == "config/secrets/secrets.sops.yaml" ]]; then
    plain="$work_dir/secrets.yaml"
    render_generated_secrets "$src" "$plain"
    chmod 600 "$plain"
    encrypt_secrets_file "$plain" "$dst"
    echo "==> encrypted $dst"
    encrypted=$((encrypted + 1))
    continue
  fi

  cp "$src" "$dst"
  if ! sops --encrypt --in-place "$dst"; then
    rm -f "$dst"
    echo "ERROR: failed to encrypt $dst; plaintext copy removed" >&2
    exit 1
  fi
  echo "==> encrypted $dst"
  encrypted=$((encrypted + 1))
done < <(find config -type f -name '*.sops.yaml.example' -print0)

if [[ ! -f talos/secrets.sops.yaml || "$force" = "1" ]]; then
  plain="$work_dir/talos-secrets.yaml"
  echo "==> generating Talos secrets bundle"
  talosctl gen secrets -o "$plain"
  chmod 600 "$plain"

  # Encrypt into a sibling temp directory and rename into place. The override
  # makes sops match the talos/*.sops.yaml creation rule, so the whole document
  # is encrypted with the same rules as before.
  talos_tmp_dir=$(mktemp -d talos/.secrets-tmp.XXXXXX)
  tmp_secrets="$talos_tmp_dir/secrets.sops.yaml"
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
  rm -rf "$talos_tmp_dir"
  talos_tmp_dir=""
  echo "==> encrypted talos/secrets.sops.yaml"
else
  if ! sops --decrypt talos/secrets.sops.yaml >/dev/null 2>&1; then
    echo "ERROR: talos/secrets.sops.yaml cannot be decrypted with $key_file." >&2
    echo "       Restore the matching key, or replace it with:" >&2
    echo "         FORCE=1 make secrets-init" >&2
    exit 1
  fi
  echo "==> talos/secrets.sops.yaml exists, keeping it"
fi

cat <<EOF

Encrypted ${encrypted} example file(s), skipped ${skipped}, generated ${generated_count} secret value(s).

Next steps:
  1. Review the encrypted files. Values generated on this run are filled in;
     skipped files keep their existing values. Enter the external credentials
     (Cloudflare API token and Technitium TSIG secret) with:
       sops edit config/secrets/secrets.sops.yaml
       sops edit config/infrastructure.sops.yaml
       sops edit config/gitops/settings.sops.yaml
  2. After the cluster is up, assign the Garage layout and import the client
     keys from the substituted Secrets:
       make garage-init
  3. Register the Image Factory schematic and store its ID:
       make schematic
  4. Follow docs/bootstrap.md.

Keep $key_file out of this repository. It is the only key that can decrypt these files.
EOF
