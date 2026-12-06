#!/usr/bin/env bash
# Apply the rendered machine configurations to the maintenance-mode nodes.
# Initial provisioning only: nodes that already answer on their reserved
# address are skipped.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

build=build
inventory_dir=$build/talos/inventory
[[ -d "$inventory_dir" ]] || { echo "missing $inventory_dir; run 'make talos-config' first" >&2; exit 1; }

# shellcheck disable=SC1091
source "$build/talos/cluster.env"
export TALOSCONFIG=${TALOSCONFIG:-$build/talosconfig}
[[ -f "$TALOSCONFIG" ]] || { echo "missing $TALOSCONFIG; run 'make talos-config' first" >&2; exit 1; }

node_answers() {
  local ip=$1
  talosctl -e "$ip" -n "$ip" version >/dev/null 2>&1
}

maintenance_answers() {
  local ip=$1
  talosctl --insecure -e "$ip" -n "$ip" version >/dev/null 2>&1
}

wait_for_maintenance() {
  local ip=$1
  for _ in $(seq 1 120); do
    if maintenance_answers "$ip"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

wait_for_node() {
  local ip=$1
  for _ in $(seq 1 120); do
    if node_answers "$ip"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

for role in controlplane worker; do
  for node_env in "$inventory_dir"/*.env; do
    [[ -f "$node_env" ]] || continue
    unset NODE_NAME NODE_ROLE NODE_IP NODE_INTERFACE
    # shellcheck disable=SC1090
    source "$node_env"
    [[ "$NODE_ROLE" == "$role" ]] || continue

    config="$build/talos/$NODE_NAME.yaml"
    [[ -f "$config" ]] || { echo "missing $config; run 'make talos-config'" >&2; exit 1; }

    if node_answers "$NODE_IP"; then
      echo "==> $NODE_NAME already answers on $NODE_IP; skipping apply"
      continue
    fi

    echo "==> waiting for $NODE_NAME at $NODE_IP"
    if ! wait_for_maintenance "$NODE_IP"; then
      echo "ERROR: $NODE_NAME did not answer at $NODE_IP." >&2
      echo "       Confirm the DHCP server has a reservation for $NODE_IP and that the VM booted the Talos ISO." >&2
      exit 1
    fi

    echo "==> applying configuration to $NODE_NAME at $NODE_IP"
    if ! talosctl apply-config --insecure -n "$NODE_IP" -f "$config"; then
      echo "ERROR: could not apply the configuration to $NODE_NAME at $NODE_IP." >&2
      exit 1
    fi

    echo "==> waiting for $NODE_NAME on $NODE_IP"
    wait_for_node "$NODE_IP" ||
      { echo "ERROR: $NODE_NAME did not come up on $NODE_IP. Check the Proxmox console and 'talosctl -n $NODE_IP version'." >&2; exit 1; }
  done
done

if [[ -f "$repo_root/$build/kubeconfig" ]]; then
  echo "==> applying the worker role label with the admin kubeconfig"
  "$repo_root/scripts/label-workers.sh"
else
  echo "==> no kubeconfig yet; worker labels will be applied by 'make talos-bootstrap'"
  echo "    (later workers: 'make workers-label')"
fi

echo "==> all nodes applied; next: make talos-bootstrap"
