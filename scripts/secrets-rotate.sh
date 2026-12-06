#!/usr/bin/env bash
# Re-encrypt every SOPS file for the recipients currently listed in .sops.yaml
# and, when a cluster is reachable, refresh the in-cluster sops-age Secret.
#
# Use this after replacing (rotating) the age key: update .sops.yaml first.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

key_file=${SOPS_AGE_KEY_FILE:-"$HOME/.config/sops/age/keys.txt"}
[[ -f "$key_file" ]] || { echo "age key not found: $key_file" >&2; exit 1; }

if grep -q 'REPLACE_WITH_YOUR_AGE_PUBLIC_KEY' .sops.yaml; then
  echo "ERROR: .sops.yaml still has the placeholder recipient." >&2
  echo "       Run 'make secrets-init' before rotating keys." >&2
  exit 1
fi

while IFS= read -r -d '' file; do
  echo "==> updating keys for $file"
  sops updatekeys -y "$file"
done < <(find config talos -type f -name '*.sops.yaml' -print0)

if [[ -f build/kubeconfig ]] && KUBECONFIG=build/kubeconfig kubectl cluster-info >/dev/null 2>&1; then
  echo "==> refreshing the in-cluster sops-age Secret"
  KUBECONFIG=build/kubeconfig kubectl -n flux-system create secret generic sops-age \
    --from-file=age.agekey="$key_file" --dry-run=client -o yaml |
    KUBECONFIG=build/kubeconfig kubectl apply -f -
else
  echo "==> cluster not reachable; skipping the in-cluster sops-age Secret"
fi
