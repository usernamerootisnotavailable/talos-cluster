#!/usr/bin/env bash
# Reconcile the Flux Kustomizations in dependency order.
#
# Flux does not automatically re-run dependents when a substituted Secret
# changes, so run this after editing config/gitops/settings.sops.yaml or
# config/secrets/secrets.sops.yaml.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export KUBECONFIG=${KUBECONFIG:-$repo_root/build/kubeconfig}

for kustomization in cluster-settings cluster-secrets infra-controllers infra-services apps; do
  echo "==> reconciling $kustomization"
  flux reconcile kustomization "$kustomization" --with-source
done

echo
flux get kustomizations
