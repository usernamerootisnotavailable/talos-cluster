#!/usr/bin/env bash
# Run OpenTofu against the decrypted infrastructure file passed by
# `sops exec-file`. This keeps plaintext secrets out of the repository and out
# of Terraform state.
set -euo pipefail

action=${1:?usage: tofu.sh <plan|apply|destroy> <decrypted-config>}
config=${2:?missing decrypted config path}

case "$config" in
  /*) ;;
  *) config="$PWD/$config" ;;
esac
[[ -r "$config" ]] || { echo "no such config file: $config" >&2; exit 1; }

# sops exec-file exposes the plaintext through a named pipe. Copy it to a
# private temporary file because OpenTofu may read the configuration more than
# once.
if [[ ! -f "$config" ]]; then
  tmp_config=$(mktemp "${TMPDIR:-/tmp}/tofu-config.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -f '$tmp_config'" EXIT
  cat "$config" >"$tmp_config"
  chmod 600 "$tmp_config"
  config=$tmp_config
fi

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TF_BIN=${TF:-tofu}

args=("$action" -input=false -var "config_file=$config")
case "$action" in
  apply | destroy)
    if [[ ${AUTO_APPROVE:-0} == "1" ]]; then
      args+=(-auto-approve)
    fi
    ;;
esac

cd "$repo_root/terraform"
exec "$TF_BIN" "${args[@]}"
