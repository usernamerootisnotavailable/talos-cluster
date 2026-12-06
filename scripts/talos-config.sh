#!/usr/bin/env bash
# Render per-node Talos machine configurations from the inventory written by
# OpenTofu and the encrypted Talos secrets bundle passed by sops exec-file.
set -euo pipefail

TALOSCTL=${TALOSCTL:-talosctl}

# The talosconfig holds an os:admin client certificate and the machine configs
# carry the cluster secrets and bootstrap token. Keep everything this script
# writes private even when the caller's umask is permissive.
umask 077

secrets_input=${1:?usage: talos-config.sh <decrypted-talos-secrets>}

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

# sops exec-file exposes the plaintext through a named pipe, which can only be
# read once. Copy it to a private temporary file for repeated reads.
secrets_file=$secrets_input
if [[ ! -f "$secrets_input" ]]; then
  [[ -r "$secrets_input" ]] || { echo "secrets bundle not readable: $secrets_input" >&2; exit 1; }
  secrets_file=$(mktemp "${TMPDIR:-/tmp}/talos-secrets.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -f '$secrets_file'" EXIT
  cat "$secrets_input" >"$secrets_file"
  chmod 600 "$secrets_file"
fi

build=${BUILD_DIR:-build}
inventory_dir=${INVENTORY_DIR:-$build/talos/inventory}
cluster_env=${CLUSTER_ENV:-$build/talos/cluster.env}
patches_dir=$build/patches

[[ -f "$cluster_env" ]] || { echo "missing $cluster_env; run 'make tf-apply' first" >&2; exit 1; }
[[ -d "$inventory_dir" ]] || { echo "missing $inventory_dir; run 'make tf-apply' first" >&2; exit 1; }

# shellcheck disable=SC1090
source "$cluster_env"

mkdir -p "$build/talos" "$patches_dir"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Substitute ${VAR} placeholders using the variables currently in the shell.
render() {
  local src=$1 dst=$2 content var
  content=$(<"$src")
  for var in DNS_DOMAIN POD_CIDR SERVICE_CIDR API_VIP INTERFACE \
    NODE_NAME LONGHORN_SERIAL GARAGE_SERIAL; do
    content=${content//\$\{$var\}/${!var-}}
  done
  printf '%s\n' "$content" >"$dst"
}

discover_interface() {
  local ip=$1 out
  [[ -n "$ip" ]] || return 1
  out=$("$TALOSCTL" --insecure -n "$ip" get addresses -o yaml 2>/dev/null) || return 1
  printf '%s\n' "$out" |
    grep -oE "[A-Za-z0-9_.-]+/${ip//./\\.}/[0-9]+" |
    head -n1 | cut -d/ -f1
}

# talosconfig for authenticated access after the machines are installed.
# Always regenerate it. A new Talos secrets bundle invalidates the old client
# certificate, and keeping the old file makes 'make kubeconfig' fail later.
echo "==> generating $build/talosconfig"
"$TALOSCTL" gen config "$CLUSTER_NAME" "$CLUSTER_ENDPOINT" \
  --force \
  --with-secrets "$secrets_file" \
  --talos-version "$TALOS_VERSION" \
  --kubernetes-version "$KUBERNETES_VERSION" \
  --install-image "$INSTALLER_IMAGE" \
  --install-disk "$INSTALL_DISK" \
  --dns-domain "$DNS_DOMAIN" \
  --with-docs=false \
  --with-examples=false \
  --output "$build/talosconfig" \
  --output-types talosconfig
# talosctl creates the file as 0666 minus the umask, and --force keeps an
# existing file's mode. Tighten it and any pre-existing copy explicitly.
chmod 600 "$build/talosconfig"

rendered=0
for node_env in "$inventory_dir"/*.env; do
  [[ -f "$node_env" ]] || continue
  unset NODE_NAME NODE_ROLE NODE_IP NODE_INTERFACE
  # shellcheck disable=SC1090
  source "$node_env"

  type=$([[ "$NODE_ROLE" == "controlplane" ]] && echo controlplane || echo worker)
  out_dir=$patches_dir/$NODE_NAME
  mkdir -p "$out_dir"

  # Only control planes need the interface, and only for the Talos API VIP.
  interface=""
  if [[ "$NODE_ROLE" == "controlplane" && -n "$API_VIP" ]]; then
    interface=${NODE_INTERFACE:-}
    if [[ -z "$interface" ]]; then
      echo "==> discovering the management interface on $NODE_NAME ($NODE_IP)"
      for _ in $(seq 1 60); do
        interface=$(discover_interface "$NODE_IP" || true)
        [[ -n "$interface" ]] && break
        sleep 5
      done
      [[ -n "$interface" ]] || die "could not discover the interface on $NODE_NAME. Set talos.interface in config/infrastructure.sops.yaml (for example eth0) and re-run 'make talos-config'."
    fi
    echo "==> $NODE_NAME uses interface $interface"
  fi
  # shellcheck disable=SC2034  # referenced indirectly by render()
  INTERFACE=$interface

  render talos/patches/common.yaml.tmpl "$out_dir/common.yaml"
  render talos/patches/node.yaml.tmpl "$out_dir/node.yaml"

  patch_args=(--config-patch "@$out_dir/common.yaml" --config-patch "@$out_dir/node.yaml")

  if [[ "$NODE_ROLE" == "controlplane" ]]; then
    render talos/patches/controlplane.yaml.tmpl "$out_dir/role.yaml"
    patch_args+=(--config-patch "@$out_dir/role.yaml")
    if [[ -n "$API_VIP" ]]; then
      render talos/patches/controlplane-vip.yaml.tmpl "$out_dir/vip.yaml"
      patch_args+=(--config-patch "@$out_dir/vip.yaml")
    fi
  else
    render talos/patches/worker.yaml.tmpl "$out_dir/role.yaml"
    patch_args+=(--config-patch "@$out_dir/role.yaml")
  fi

  echo "==> generating $build/talos/$NODE_NAME.yaml ($type)"
  "$TALOSCTL" gen config "$CLUSTER_NAME" "$CLUSTER_ENDPOINT" \
    --force \
    --with-secrets "$secrets_file" \
    --talos-version "$TALOS_VERSION" \
    --kubernetes-version "$KUBERNETES_VERSION" \
    --install-image "$INSTALLER_IMAGE" \
    --install-disk "$INSTALL_DISK" \
    --dns-domain "$DNS_DOMAIN" \
    --with-docs=false \
    --with-examples=false \
    "${patch_args[@]}" \
    --output "$build/talos/$NODE_NAME.yaml" \
    --output-types "$type"
  chmod 600 "$build/talos/$NODE_NAME.yaml"

  if ! "$TALOSCTL" validate -c "$build/talos/$NODE_NAME.yaml" -m metal >/dev/null; then
    die "generated config for $NODE_NAME failed talosctl validate"
  fi

  if [[ "$NODE_ROLE" == "worker" ]]; then
    grep -q 'kind: UserVolumeConfig' "$build/talos/$NODE_NAME.yaml" ||
      die "generated config for $NODE_NAME has no UserVolumeConfig documents"
  fi
  rendered=$((rendered + 1))
done

[[ "$rendered" -gt 0 ]] || die "no node inventory files found in $inventory_dir"
echo "==> rendered $rendered machine configuration(s) into $build/talos"
echo "==> next: make talos-apply"
