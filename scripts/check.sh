#!/usr/bin/env bash
# Static validation that does not need a cluster or a real age key.
set -uo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root" || exit 1

TF_BIN=${TF:-tofu}
failures=0
tmp=$(mktemp)
tmp_infra=$(mktemp)
tmp_secrets=$(mktemp)
trap 'rm -f "$tmp" "$tmp_infra" "$tmp_secrets"' EXIT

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

echo "==> scheduling and admission invariants"

namespace_enforces() {
  local ns=$1 level=$2
  awk -v ns="$ns" -v level="$level" '
    BEGIN { RS="---" }
    $0 ~ ("name:[[:space:]]*" ns "([[:space:]]|$)") &&
    $0 ~ ("pod-security.kubernetes.io/enforce:[[:space:]]*" level "([[:space:]]|$)") { found=1 }
    END { exit(found ? 0 : 1) }
  ' kubernetes/infrastructure/controllers/namespaces.yaml
}

for ns in metallb-system longhorn-system garage; do
  if namespace_enforces "$ns" privileged; then
    pass "namespace $ns enforces privileged"
  else
    fail "namespace $ns must enforce privileged"
  fi
done

if namespace_enforces elasticsearch baseline; then
  pass "namespace elasticsearch enforces baseline"
else
  fail "namespace elasticsearch must enforce baseline"
fi

if grep -q 'node-role.kubernetes.io/worker' talos/patches/worker.yaml.tmpl; then
  fail "worker role label must not be set through machine config (NodeRestriction rejects it)"
else
  pass "worker role label is absent from the machine config"
fi

if [[ -x scripts/label-workers.sh ]] &&
  grep -q 'kubectl label node' scripts/label-workers.sh &&
  grep -q 'node-role.kubernetes.io/worker' scripts/label-workers.sh; then
  pass "worker label script applies the role label with kubectl"
else
  fail "scripts/label-workers.sh must apply node-role.kubernetes.io/worker"
fi

if grep -q 'label-workers.sh' scripts/talos-bootstrap.sh &&
  grep -q 'label-workers.sh' scripts/talos-apply.sh; then
  pass "worker label script is wired into bootstrap and apply"
else
  fail "worker label script is not wired into talos-bootstrap.sh and talos-apply.sh"
fi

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
for dir in \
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
if [[ -f config/gitops/settings.sops.yaml ]]; then
  if kubectl kustomize config/gitops >/dev/null 2>"$tmp"; then
    pass "kustomize config/gitops"
  else
    cat "$tmp"
    fail "kustomize config/gitops"
  fi
fi
if [[ -f config/secrets/secrets.sops.yaml ]]; then
  if kubectl kustomize config/secrets >/dev/null 2>"$tmp"; then
    pass "kustomize config/secrets"
  else
    cat "$tmp"
    fail "kustomize config/secrets"
  fi
fi

echo "==> manifests with generated stubs"
if scripts/check-manifests.sh; then
  pass "manifest builds"
else
  fail "manifest builds"
fi

echo "==> Talos render"
if scripts/check-talos.sh; then
  pass "Talos render"
else
  fail "Talos render"
fi

echo "==> settings and secrets placeholders"
settings_sops=config/gitops/settings.sops.yaml
settings_example=config/gitops/settings.sops.yaml.example
settings_file=""
settings_label=""
if [[ -f "$settings_sops" ]] && command -v sops >/dev/null 2>&1 &&
  sops -d "$settings_sops" >"$tmp" 2>/dev/null; then
  settings_file=$tmp
  settings_label=settings.sops.yaml
elif [[ -f "$settings_example" ]]; then
  settings_file=$settings_example
  settings_label=settings.sops.yaml.example
fi

secrets_sops=config/secrets/secrets.sops.yaml
secrets_example=config/secrets/secrets.sops.yaml.example
secrets_file=""
if [[ -f "$secrets_sops" ]] && command -v sops >/dev/null 2>&1 &&
  sops -d "$secrets_sops" >"$tmp_secrets" 2>/dev/null; then
  secrets_file=$tmp_secrets
elif [[ -f "$secrets_example" ]]; then
  secrets_file=$secrets_example
fi

extract_keys() {
  awk '/^stringData:/{found=1;next} found && /^[^[:space:]]/{found=0} found' "$1" |
    sed -n 's/^[[:space:]]*\([A-Za-z0-9_][A-Za-z0-9_]*\):.*/\1/p' | sort -u
}

settings_keys=""
[[ -n "$settings_file" ]] && settings_keys=$(extract_keys "$settings_file")
secrets_keys=""
[[ -n "$secrets_file" ]] && secrets_keys=$(extract_keys "$secrets_file")
all_keys=$(printf '%s\n%s\n' "$settings_keys" "$secrets_keys" | sed '/^$/d' | sort -u)

if [[ -n "$all_keys" ]]; then
  vars=$({
    grep -rhoE '\$\{[A-Za-z0-9_]+\}' kubernetes \
      --include='*.yaml' --exclude='*.example' --exclude='*.sops.yaml'
    grep -rhoE '\$\{[A-Za-z0-9_]+\}' kubernetes \
      --include='*.sops.yaml.example'
  } | tr -d '${}' | sort -u)
  missing=""
  for var in $vars; do
    if ! printf '%s\n' "$all_keys" | grep -qx "$var"; then
      missing+=" $var"
    fi
  done
  if [[ -z "$missing" ]]; then
    pass "all \${placeholder} values exist in settings or secrets"
  else
    printf 'missing settings or secrets keys:%s\n' "$missing"
    fail "settings or secrets placeholders"
  fi
else
  skip "placeholder check (no settings or secrets file)"
fi

documented=""
if [[ -n "$settings_file" || -n "$secrets_file" ]]; then
  documented=$(grep -oE '^\| `[A-Za-z0-9_]+`' docs/configuration.md |
    sed 's/^| `//;s/`$//' | sort -u)
fi

echo "==> settings coverage"
if [[ -n "$settings_file" ]]; then
  undocumented=""
  unused=""
  for key in $settings_keys; do
    if ! printf '%s\n' "$documented" | grep -qx "$key"; then
      undocumented+=" $key"
    fi
    if ! grep -rqF "\${$key}" kubernetes 2>/dev/null &&
      ! grep -rqE "setting[[:space:]]+$key\\b" scripts 2>/dev/null; then
      unused+=" $key"
    fi
  done
  if [[ -z "$undocumented" ]]; then
    pass "every settings key is documented"
  else
    fail "settings keys missing from docs/configuration.md:$undocumented"
  fi
  if [[ -z "$unused" ]]; then
    pass "every settings key is used"
  else
    fail "settings keys not used by any manifest or script:$unused"
  fi
else
  skip "settings coverage (no settings file)"
fi

echo "==> secrets coverage"
if [[ -n "$secrets_file" ]]; then
  undocumented=""
  unused=""
  for key in $secrets_keys; do
    if ! printf '%s\n' "$documented" | grep -qx "$key"; then
      undocumented+=" $key"
    fi
    if ! grep -rqF "\${$key}" kubernetes 2>/dev/null; then
      unused+=" $key"
    fi
  done
  if [[ -z "$undocumented" ]]; then
    pass "every secret key is documented"
  else
    fail "secret keys missing from docs/configuration.md:$undocumented"
  fi
  if [[ -z "$unused" ]]; then
    pass "every secret key is used"
  else
    fail "secret keys not used by any manifest:$unused"
  fi
else
  skip "secrets coverage (no secrets file)"
fi

echo "==> configuration consistency"
infra_sops=config/infrastructure.sops.yaml
infra_example=config/infrastructure.sops.yaml.example
infra_file=""
infra_label=""
if [[ -f "$infra_sops" ]] && command -v sops >/dev/null 2>&1 &&
  sops -d "$infra_sops" >"$tmp_infra" 2>/dev/null; then
  infra_file=$tmp_infra
  infra_label=infrastructure.sops.yaml
elif [[ -f "$infra_example" ]]; then
  infra_file=$infra_example
  infra_label=infrastructure.sops.yaml.example
fi

if [[ -n "$infra_file" && -n "$settings_file" ]]; then
  yaml_value() {
    sed -n "s/^[[:space:]]*$2:[[:space:]]*//p" "$1" | head -n1 | sed 's/[[:space:]]*$//'
  }

  infra_pod=$(yaml_value "$infra_file" pod_cidr)
  settings_pod=$(yaml_value "$settings_file" pod_cidr)
  if [[ -z "$infra_pod" || -z "$settings_pod" ]]; then
    fail "could not read pod_cidr from $infra_label and $settings_label"
  elif [[ "$infra_pod" == "$settings_pod" ]]; then
    pass "pod_cidr matches between $infra_label and $settings_label"
  else
    fail "pod_cidr differs: $infra_label=$infra_pod $settings_label=$settings_pod"
  fi

  infra_ns=$(awk '/^[[:space:]]*nameservers:/{f=1;next} f && /^[[:space:]]*- /{sub(/^[[:space:]]*- /,""); print; exit}' "$infra_file")
  settings_dns=$(yaml_value "$settings_file" technitium_dns_host)
  if [[ -z "$infra_ns" || -z "$settings_dns" ]]; then
    fail "could not read nameservers or technitium_dns_host"
  elif [[ "$infra_ns" == "$settings_dns" ]]; then
    pass "technitium_dns_host matches the first nameserver"
  else
    fail "technitium_dns_host differs: first nameserver=$infra_ns settings=$settings_dns"
  fi

  domain=$(yaml_value "$settings_file" domain)
  if [[ -z "$domain" ]]; then
    fail "settings domain is empty"
  else
    pass "settings domain is set"
  fi

  literals=$(grep -rnE '^[[:space:]]*(AWS_ENDPOINTS|AWS_REGION|region):[[:space:]]*(https?://|[a-z]{2}-[a-z]+-[0-9])' \
    kubernetes --include='*.yaml' --include='*.sops.yaml.example' 2>/dev/null |
    grep -vF '${' || true)
  if [[ -n "$literals" ]]; then
    printf '%s\n' "$literals"
    fail "S3 endpoint or region is hardcoded in kubernetes"
  else
    pass "S3 endpoint and region come from settings"
  fi

else
  skip "configuration consistency (missing example or encrypted config)"
fi

echo "==> SOPS recipient"
if grep -q 'REPLACE_WITH_YOUR_AGE_PUBLIC_KEY' .sops.yaml; then
  skip "age recipient is still the placeholder (run 'make secrets-init')"
else
  pass "age recipient configured in .sops.yaml"
fi

echo "==> SOPS files are encrypted"
plaintext_sops=0
while IFS= read -r -d '' f; do
  if ! grep -q '^sops:' "$f"; then
    fail "$f has no SOPS metadata; a plaintext file may have been committed"
    plaintext_sops=1
  fi
done < <(find config kubernetes talos -name '*.sops.yaml' -print0 2>/dev/null)
if [[ "$plaintext_sops" -eq 0 ]]; then
  pass "every *.sops.yaml file has SOPS metadata"
fi

echo
if [[ "$failures" -gt 0 ]]; then
  echo "$failures check(s) failed." >&2
  exit 1
fi
echo "All checks passed."
