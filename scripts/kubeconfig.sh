#!/usr/bin/env bash
# Fetch or refresh build/kubeconfig from the first control plane.
set -euo pipefail

# The kubeconfig is cluster-admin material. Do not let the caller's umask
# decide its mode while talosctl writes it.
umask 077

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

build=build
export TALOSCONFIG=${TALOSCONFIG:-$build/talosconfig}
[[ -f "$TALOSCONFIG" ]] || { echo "missing $TALOSCONFIG; run 'make talos-config' first" >&2; exit 1; }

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

mkdir -p "$build"
talosctl -e "$first_controlplane" -n "$first_controlplane" kubeconfig "$build/kubeconfig" --force
chmod 600 "$build/kubeconfig"

echo "==> wrote $build/kubeconfig"
echo "    export KUBECONFIG=$repo_root/$build/kubeconfig"
