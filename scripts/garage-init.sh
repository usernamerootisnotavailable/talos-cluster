#!/usr/bin/env bash
# One-time (and safely repeatable) Garage bootstrap: cluster layout, backup
# buckets and access keys. Garage has no declarative layout API, so this runs
# through the garage CLI inside a running pod.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

export KUBECONFIG=${KUBECONFIG:-$repo_root/build/kubeconfig}
[[ -f "$KUBECONFIG" ]] || { echo "KUBECONFIG not found: $KUBECONFIG" >&2; exit 1; }

ns=garage
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

setting() {
  kubectl -n flux-system get secret cluster-settings -o go-template="{{index .data \"$1\" | base64decode}}"
}

secret_value() {
  local namespace=$1 secret=$2 key=$3
  kubectl -n "$namespace" get secret "$secret" -o go-template="{{index .data \"$key\" | base64decode}}"
}

echo "==> waiting for the Garage DaemonSet"
kubectl -n "$ns" rollout status daemonset/garage --timeout=10m

mapfile -t pod_lines < <(kubectl -n "$ns" get pods -l app.kubernetes.io/name=garage \
  -o jsonpath='{range .items[*]}{.metadata.name} {.spec.nodeName}{"\n"}{end}')
[[ ${#pod_lines[@]} -ge 3 ]] ||
  die "expected at least 3 Garage pods, found ${#pod_lines[@]}; check the worker nodes"

# One pod per worker, sorted by node name for deterministic zones.
mapfile -t sorted < <(printf '%s\n' "${pod_lines[@]}" | sort -k2)
primary_pod=${sorted[0]%% *}

garage_bin=/garage
if ! kubectl -n "$ns" exec "$primary_pod" -c garage -- /garage --help >/dev/null 2>&1; then
  garage_bin=garage
fi
kubectl -n "$ns" exec "$primary_pod" -c garage -- "$garage_bin" --help >/dev/null 2>&1 ||
  die "could not find the garage binary in pod $primary_pod"

gcli() {
  kubectl -n "$ns" exec "$primary_pod" -c garage -- "$garage_bin" -c /etc/garage.toml "$@"
}

capacity=$(setting garage_capacity)
[[ -n "$capacity" ]] || die "garage_capacity is missing from cluster-settings"

current_version=$(gcli layout show 2>/dev/null | sed -n 's/.*Current cluster layout version: *//p' | head -n1 || true)
current_version=${current_version:-0}
layout_text=$(gcli layout show 2>/dev/null || true)

node_ids=()
zone_index=0
staged=0
for line in "${sorted[@]}"; do
  pod=${line%% *}
  node=${line## *}
  zone_index=$((zone_index + 1))
  zone="z${zone_index}"
  id=$(kubectl -n "$ns" exec "$pod" -c garage -- "$garage_bin" -c /etc/garage.toml node id 2>/dev/null |
    grep -oE '[0-9a-f]{64}' | head -n1 || true)
  [[ -n "$id" ]] || die "could not read the Garage node id from $pod"
  node_ids+=("$id")

  if printf '%s\n' "$layout_text" | grep -q "$id"; then
    echo "==> $node ($pod) is already in the layout"
    continue
  fi

  echo "==> assigning $node ($pod) to zone $zone with capacity $capacity"
  gcli layout assign -z "$zone" -c "$capacity" "$id"
  staged=$((staged + 1))
done

if [[ "$staged" -gt 0 ]]; then
  next_version=$((current_version + 1))
  echo "==> applying Garage layout version $next_version"
  gcli layout apply --version "$next_version"
else
  echo "==> layout already contains all nodes; nothing to apply"
fi

bucket_exists() { gcli bucket info "$1" >/dev/null 2>&1; }

key_exists() { gcli key info "$1" >/dev/null 2>&1; }

ensure_bucket_and_key() {
  local bucket=$1 access=$2 secret=$3 name=$4
  if [[ "$access" != GK* ]]; then
    die "key $access ($name) is not Garage-shaped (must start with GK).
     Generate a key with: kubectl -n garage exec -c garage daemonset/garage -- /garage key new --name $name
     Put its id and secret into the $name client Secret, then re-run make garage-init."
  fi
  case "$access" in
    GK000*) die "the $name access key is still the example placeholder" ;;
  esac
  case "$secret" in
    REPLACE*|0000000000000000000000000000000000000000000000000000000000000000)
      die "the $name secret key is still the example placeholder"
      ;;
  esac
  if bucket_exists "$bucket"; then
    echo "==> bucket $bucket exists"
  else
    echo "==> creating bucket $bucket"
    gcli bucket create "$bucket"
  fi

  if key_exists "$access"; then
    echo "==> key $access exists"
  else
    echo "==> importing key $access ($name)"
    gcli key import "$access" "$secret" -n "$name" --yes
  fi

  gcli bucket allow --read --write "$bucket" --key "$access"
}

echo "==> provisioning backup buckets and keys"
ensure_bucket_and_key "$(setting longhorn_bucket)" \
  "$(secret_value longhorn-system longhorn-backup-credentials AWS_ACCESS_KEY_ID)" \
  "$(secret_value longhorn-system longhorn-backup-credentials AWS_SECRET_ACCESS_KEY)" \
  "longhorn"

ensure_bucket_and_key "$(setting postgres_bucket)" \
  "$(secret_value postgres postgres-s3 access-key-id)" \
  "$(secret_value postgres postgres-s3 secret-access-key)" \
  "postgres"

ensure_bucket_and_key "$(setting mariadb_bucket)" \
  "$(secret_value mariadb mariadb-s3 access-key-id)" \
  "$(secret_value mariadb mariadb-s3 secret-access-key)" \
  "mariadb"

ensure_bucket_and_key "$(setting valkey_bucket)" \
  "$(secret_value valkey valkey-s3 access-key-id)" \
  "$(secret_value valkey valkey-s3 secret-access-key)" \
  "valkey"

ensure_bucket_and_key "$(setting elasticsearch_bucket)" \
  "$(secret_value elasticsearch elasticsearch-s3-keystore 's3.client.default.access_key')" \
  "$(secret_value elasticsearch elasticsearch-s3-keystore 's3.client.default.secret_key')" \
  "elasticsearch"

echo
echo "==> Garage init complete"
gcli layout show
echo "==> buckets:"
gcli bucket list
