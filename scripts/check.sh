#!/usr/bin/env bash
# Static validation that does not need a cluster or a real age key.
set -uo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

TF_BIN=${TF:-tofu}
failures=0
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

pass() { printf 'PASS  %s\n' "$1"; }
fail() {
  printf 'FAIL  %s\n' "$1"
  failures=$((failures + 1))
}
skip() { printf 'SKIP  %s\n' "$1"; }

echo "==> shell syntax"
for script in scripts/*.sh; do
  if bash -n "$script" 2>"$tmp"; then
    pass "$script"
  else
    cat "$tmp"
    fail "$script"
  fi
done

echo "==> OpenTofu"
if "$TF_BIN" -chdir=terraform fmt -check -recursive >/dev/null 2>&1; then
  pass "tofu fmt"
else
  fail "tofu fmt (run: $TF_BIN -chdir=terraform fmt -recursive)"
fi
if "$TF_BIN" -chdir=terraform init -backend=false -input=false >/dev/null 2>&1; then
  pass "tofu init"
else
  fail "tofu init"
fi
if "$TF_BIN" -chdir=terraform validate >"$tmp" 2>&1; then
  pass "tofu validate"
else
  cat "$tmp"
  fail "tofu validate"
fi

echo "==> Kubernetes manifests"
encrypted_count=$(find kubernetes -name '*.sops.yaml' | wc -l)
if [[ "$encrypted_count" -eq 0 ]]; then
  skip "kustomize builds (run 'make secrets-init' to create the encrypted manifests)"
else
  for dir in \
    kubernetes/clusters/main/settings \
    kubernetes/infrastructure/controllers \
    kubernetes/infrastructure/services \
    kubernetes/apps; do
    if kubectl kustomize "$dir" >/dev/null 2>"$tmp"; then
      pass "kustomize $dir"
    else
      cat "$tmp"
      fail "kustomize $dir"
    fi
  done
fi

echo "==> settings placeholders"
settings=kubernetes/clusters/main/settings/settings.sops.yaml
if [[ -f "$settings" ]] && sops -d "$settings" >"$tmp" 2>/dev/null; then
  keys=$(awk '/^stringData:/{found=1;next} found && /^[^[:space:]]/{found=0} found' "$tmp" |
    sed -n 's/^[[:space:]]*\([A-Za-z0-9_][A-Za-z0-9_]*\):.*/\1/p' | sort -u)
  vars=$(grep -rhoE '\$\{[A-Za-z0-9_]+\}' kubernetes \
    --include='*.yaml' --exclude='*.example.yaml' --exclude='*.sops.yaml' |
    tr -d '${}' | sort -u)
  missing=""
  for var in $vars; do
    if ! printf '%s\n' "$keys" | grep -qx "$var"; then
      missing+=" $var"
    fi
  done
  if [[ -z "$missing" ]]; then
    pass "all \${placeholder} values exist in cluster-settings"
  else
    printf 'missing settings keys:%s\n' "$missing"
    fail "settings placeholders"
  fi
else
  skip "settings placeholder check (no decryptable settings.sops.yaml)"
fi

echo "==> SOPS recipient"
if grep -q 'REPLACE_WITH_YOUR_AGE_PUBLIC_KEY' .sops.yaml; then
  skip "age recipient is still the placeholder (run 'make secrets-init')"
else
  pass "age recipient configured in .sops.yaml"
fi

echo
if [[ "$failures" -gt 0 ]]; then
  echo "$failures check(s) failed." >&2
  exit 1
fi
echo "All checks passed."
