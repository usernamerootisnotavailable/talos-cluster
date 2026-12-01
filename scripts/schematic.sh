#!/usr/bin/env bash
# Register talos/schematic.yaml with the Image Factory and store the returned ID
# in the encrypted infrastructure file.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

schema="talos/schematic.yaml"
[[ -f "$schema" ]] || { echo "missing $schema" >&2; exit 1; }

echo "==> posting $schema to https://factory.talos.dev/schematics"
response=$(curl -fsSL -X POST --data-binary "@$schema" https://factory.talos.dev/schematics)
id=$(printf '%s' "$response" | sed -n 's/.*"id":"\([a-f0-9]\{64\}\)".*/\1/p')
if [[ -z "$id" ]]; then
  # Older Image Factory versions returned the bare ID.
  candidate=$(printf '%s' "$response" | tr -d '[:space:]')
  if [[ "$candidate" =~ ^[a-f0-9]{64}$ ]]; then
    id=$candidate
  fi
fi

if [[ ! "$id" =~ ^[a-f0-9]{64}$ ]]; then
  echo "ERROR: unexpected schematic response: $id" >&2
  exit 1
fi

mkdir -p build
printf '%s\n' "$id" >build/schematic.id
echo "==> schematic id: $id"

if [[ -f config/infrastructure.sops.yaml ]]; then
  value=$(printf '"%s"' "$id")
  if sops set config/infrastructure.sops.yaml '["talos"]["schematic_id"]' "$value"; then
    echo "==> stored schematic ID in config/infrastructure.sops.yaml"
  else
    echo "WARNING: could not update config/infrastructure.sops.yaml automatically." >&2
    echo "         Set talos.schematic_id to $id by hand." >&2
  fi
else
  echo "config/infrastructure.sops.yaml is missing; run 'make secrets-init' first, then rerun 'make schematic'." >&2
  exit 1
fi
