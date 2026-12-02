#!/usr/bin/env bash
# Bootstrap etcd on the first control plane, wait for a healthy cluster, and
# fetch a kubeconfig.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

build=build
export TALOSCONFIG=${TALOSCONFIG:-$build/talosconfig}
[[ -f "$TALOSCONFIG" ]] || { echo "missing $TALOSCONFIG; run 'make talos-config' first" >&2; exit 1; }

# shellcheck disable=SC1091
source "$build/talos/cluster.env"

first_controlplane=""
for node_env in $(find "$build/talos/inventory" -name '*.env' | sort); do
  unset NODE_NAME NODE_ROLE NODE_IP NODE_DHCP_IP
  # shellcheck disable=SC1090
  source "$node_env"
  if [[ "$NODE_ROLE" == "controlplane" ]]; then
    first_controlplane=$NODE_IP
    break
  fi
done
[[ -n "$first_controlplane" ]] || { echo "no control plane found in build/talos/inventory" >&2; exit 1; }

echo "==> bootstrapping etcd on $first_controlplane"
if ! talosctl -e "$first_controlplane" -n "$first_controlplane" bootstrap; then
  echo "==> bootstrap returned an error; checking whether the cluster is already up"
fi

echo "==> waiting for a healthy control plane"
healthy=0
for _ in $(seq 1 120); do
  if talosctl -e "$first_controlplane" -n "$first_controlplane" health >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 5
done
[[ "$healthy" -eq 1 ]] ||
  { echo "ERROR: cluster did not become healthy. Inspect 'talosctl -n $first_controlplane health'." >&2; exit 1; }

echo "==> cluster is healthy; fetching kubeconfig"
"$repo_root/scripts/kubeconfig.sh"

export KUBECONFIG="$repo_root/$build/kubeconfig"
echo "==> applying the worker role label with the admin kubeconfig"
"$repo_root/scripts/label-workers.sh"
