#!/usr/bin/env bash
# Apply the Kubernetes worker role label with the admin kubeconfig.
#
# Talos writes KubeNodeConfig labels with the kubelet identity for worker
# nodes, and Kubernetes NodeRestriction rejects role labels from that identity.
# The documented path is a cluster-admin kubectl label, which this script
# automates for every worker in the inventory.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

export KUBECONFIG=${KUBECONFIG:-$repo_root/build/kubeconfig}
[[ -f "$KUBECONFIG" ]] || { echo "KUBECONFIG not found: $KUBECONFIG" >&2; exit 1; }

inventory_dir=${INVENTORY_DIR:-build/talos/inventory}
[[ -d "$inventory_dir" ]] ||
  { echo "missing $inventory_dir; run 'make tf-apply' first" >&2; exit 1; }

label=node-role.kubernetes.io/worker
labeled=0

for node_env in "$inventory_dir"/*.env; do
  [[ -f "$node_env" ]] || continue
  unset NODE_NAME NODE_ROLE NODE_IP NODE_DHCP_IP NODE_INTERFACE NODE_PROXMOX_NODE
  # shellcheck disable=SC1090
  source "$node_env"
  [[ "$NODE_ROLE" == "worker" ]] || continue

  registered=0
  for _ in $(seq 1 60); do
    if kubectl get node "$NODE_NAME" >/dev/null 2>&1; then
      registered=1
      break
    fi
    sleep 5
  done
  [[ "$registered" -eq 1 ]] ||
    { echo "ERROR: worker $NODE_NAME is not registered in Kubernetes" >&2; exit 1; }

  echo "==> labelling $NODE_NAME"
  kubectl label node "$NODE_NAME" "$label"="" --overwrite
  labeled=$((labeled + 1))
done

[[ "$labeled" -gt 0 ]] || { echo "no worker entries found in $inventory_dir" >&2; exit 1; }

echo "==> workers with $label:"
kubectl get nodes -l "$label"
