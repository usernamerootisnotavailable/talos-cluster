#!/usr/bin/env bash
# Render control-plane and worker machine configs without a cluster or the
# encrypted Talos secrets bundle. This exercises the patch templates and the
# talos-config.sh rendering path on every pull request.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

TALOSCTL=${TALOSCTL:-talosctl}
command -v "$TALOSCTL" >/dev/null 2>&1 || {
  echo "missing $TALOSCTL (required for the Talos render check)" >&2
  exit 1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

export BUILD_DIR="$tmp/build"
export INVENTORY_DIR="$BUILD_DIR/talos/inventory"
export CLUSTER_ENV="$BUILD_DIR/talos/cluster.env"
mkdir -p "$INVENTORY_DIR"

"$TALOSCTL" gen secrets -o "$tmp/secrets.yaml" >/dev/null

cat >"$BUILD_DIR/talos/cluster.env" <<'EOF'
CLUSTER_NAME=render-test
CLUSTER_ENDPOINT=https://10.0.0.10:6443
API_VIP=10.0.0.10
DNS_DOMAIN=cluster.local
POD_CIDR=10.244.0.0/16
SERVICE_CIDR=10.96.0.0/12
GATEWAY=10.0.0.1
PREFIX_LENGTH=24
NAMESERVERS='10.0.0.1 1.1.1.1'
TALOS_VERSION=v1.14.7
KUBERNETES_VERSION=1.37.1
INSTALLER_IMAGE=factory.talos.dev/metal-installer/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef:v1.14.7
INSTALL_DISK=/dev/sda
LONGHORN_SERIAL=talos-longhorn
SEAWEEDFS_SERIAL=talos-seaweedfs
CONTROLPLANE_COUNT=1
WORKER_COUNT=1
EOF

cat >"$BUILD_DIR/talos/inventory/cp-1.env" <<'EOF'
NODE_NAME=cp-1
NODE_ROLE=controlplane
NODE_IP=10.0.0.11
NODE_DHCP_IP=192.0.2.11
NODE_INTERFACE=eth0
NODE_PROXMOX_NODE=pve
EOF

cat >"$BUILD_DIR/talos/inventory/worker-1.env" <<'EOF'
NODE_NAME=worker-1
NODE_ROLE=worker
NODE_IP=10.0.0.21
NODE_DHCP_IP=192.0.2.21
NODE_INTERFACE=eth0
NODE_PROXMOX_NODE=pve
EOF

scripts/talos-config.sh "$tmp/secrets.yaml" >/dev/null

worker_config="$BUILD_DIR/talos/worker-1.yaml"
controlplane_config="$BUILD_DIR/talos/cp-1.yaml"

grep -q 'kind: UserVolumeConfig' "$worker_config"
grep -q 'disk.symlinks.exists(p, p.endsWith("talos-longhorn"))' "$worker_config"
grep -q 'disk.symlinks.exists(p, p.endsWith("talos-seaweedfs"))' "$worker_config"
grep -q 'kind: KubeNetworkConfig' "$worker_config"
grep -q 'kind: Layer2VIPConfig' "$controlplane_config"
! grep -q 'kind: UserVolumeConfig' "$controlplane_config"

echo "Talos render check passed."
