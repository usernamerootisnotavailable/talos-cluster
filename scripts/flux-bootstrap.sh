#!/usr/bin/env bash
# Install Flux from the repository, then create the SOPS age Secret that Flux
# uses to decrypt the encrypted manifests.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

: "${GITHUB_OWNER:?set GITHUB_OWNER to the GitHub user or organisation}"
: "${GITHUB_REPO:?set GITHUB_REPO to the repository name}"
: "${GITHUB_TOKEN:?set GITHUB_TOKEN to a token with repository contents write access}"

branch=${GITHUB_BRANCH:-main}
personal=${GITHUB_PERSONAL:-true}
path=kubernetes/clusters/main

export KUBECONFIG=${KUBECONFIG:-$repo_root/build/kubeconfig}
[[ -f "$KUBECONFIG" ]] || { echo "KUBECONFIG not found: $KUBECONFIG" >&2; exit 1; }

key_file=${SOPS_AGE_KEY_FILE:-"$HOME/.config/sops/age/keys.txt"}
[[ -f "$key_file" ]] || { echo "age key not found: $key_file" >&2; exit 1; }

if [[ -n "$(git status --porcelain)" ]]; then
  echo "WARNING: the working tree is dirty. Flux bootstraps from the pushed repository," >&2
  echo "         so commit and push your configuration first." >&2
fi

args=(bootstrap github
  --owner "$GITHUB_OWNER"
  --repository "$GITHUB_REPO"
  --branch "$branch"
  --path "$path"
  --token-auth
  --reconcile)

if [[ "$personal" == "true" ]]; then
  args+=(--personal)
fi

echo "==> flux ${args[*]}"
flux "${args[@]}"

echo "==> creating the sops-age Secret in flux-system"
kubectl -n flux-system create secret generic sops-age \
  --from-file=age.agekey="$key_file" --dry-run=client -o yaml |
  kubectl apply -f -

echo "==> waiting for the root Kustomization"
flux reconcile kustomization flux-system --with-source >/dev/null 2>&1 || true

cat <<EOF

Flux is installed. The repository is reconciled from branch '$branch', path '$path'.

Watch progress with:
  flux get kustomizations -w

After Flux reconciles, run: make smoke-test and make s3-check
EOF
