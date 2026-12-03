#!/usr/bin/env bash
# Basic, read-only cluster checks. Exits non-zero when a check fails.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

export KUBECONFIG=${KUBECONFIG:-$repo_root/build/kubeconfig}
[[ -f "$KUBECONFIG" ]] || { echo "KUBECONFIG not found: $KUBECONFIG" >&2; exit 1; }

failures=0
check() {
  local name=$1
  shift
  if "$@"; then
    printf 'PASS  %s\n' "$name"
  else
    printf 'FAIL  %s\n' "$name"
    failures=$((failures + 1))
  fi
}

setting() {
  kubectl -n flux-system get secret cluster-settings -o go-template="{{index .data \"$1\" | base64decode}}"
}

expected_nodes=6
expected_workers=3
if [[ -f build/talos/cluster.env ]]; then
  # shellcheck disable=SC1091
  source build/talos/cluster.env
  expected_nodes=$((CONTROLPLANE_COUNT + WORKER_COUNT))
  expected_workers=$WORKER_COUNT
fi

nodes_ready() {
  local ready
  ready=$(kubectl get nodes --no-headers 2>/dev/null | awk '$2 == "Ready" {n++} END {print n+0}')
  [[ "$ready" -ge "$expected_nodes" ]]
}

worker_label_ready() {
  local count
  count=$(kubectl get nodes -l node-role.kubernetes.io/worker --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [[ "$count" -ge "$expected_workers" ]]
}

metallb_speaker_ready() {
  local ready
  ready=$(kubectl -n metallb-system get daemonset metallb-speaker \
    -o jsonpath='{.status.numberReady}' 2>/dev/null || true)
  [[ "${ready:-0}" -ge "$expected_workers" ]]
}

longhorn_nodes_ready() {
  local count
  count=$(kubectl -n longhorn-system get nodes.longhorn.io --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [[ "$count" -ge "$expected_workers" ]]
}

admission_labels() {
  local ns
  for ns in metallb-system longhorn-system; do
    kubectl get namespace "$ns" --show-labels 2>/dev/null |
      grep -q 'pod-security.kubernetes.io/enforce=privileged' || return 1
  done
  kubectl get namespace garage >/dev/null 2>&1 || return 1
  if kubectl get namespace garage --show-labels 2>/dev/null |
    grep -q 'pod-security.kubernetes.io/enforce=privileged'; then
    return 1
  fi
  kubectl get namespace elasticsearch --show-labels 2>/dev/null |
    grep -q 'pod-security.kubernetes.io/enforce=baseline' || return 1
}

traefik_vip() {
  local vip actual
  vip=$(setting ingress_vip)
  actual=$(kubectl -n traefik get service traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
  [[ -n "$vip" && "$actual" == "$vip" ]]
}

wildcard_certificate() {
  local status
  status=$(kubectl -n traefik get certificate cluster-wildcard -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [[ "$status" == "True" ]]
}

traefik_default_tls() {
  local secret
  secret=$(kubectl -n traefik get tlsstore default \
    -o jsonpath='{.spec.defaultCertificate.secretName}' 2>/dev/null || true)
  [[ "$secret" == "cluster-wildcard-tls" ]]
}

metrics_api_ready() {
  local available
  available=$(kubectl get apiservice v1beta1.metrics.k8s.io \
    -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || true)
  [[ "$available" == "True" ]] && kubectl top nodes >/dev/null 2>&1
}

longhorn_db_class() {
  local class replicas
  class=$(setting storage_class_db 2>/dev/null || true)
  [[ -n "$class" ]] || return 1
  replicas=$(kubectl get storageclass "$class" \
    -o jsonpath='{.parameters.numberOfReplicas}' 2>/dev/null || true)
  [[ "$replicas" == "1" ]]
}

postgres_ready() {
  local status
  status=$(kubectl -n postgres get cluster postgres -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [[ "$status" == "True" ]]
}

mariadb_ready() {
  local status
  status=$(kubectl -n mariadb get mariadb mariadb -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [[ "$status" == "True" ]]
}

elasticsearch_healthy() {
  local health
  health=$(kubectl -n elasticsearch get elasticsearch elasticsearch -o jsonpath='{.status.health}' 2>/dev/null || true)
  [[ "$health" == "green" || "$health" == "yellow" ]]
}

valkey_ready() {
  local pod password
  pod=$(kubectl -n valkey get pods -o name 2>/dev/null | head -n1) || return 1
  [[ -n "$pod" ]] || return 1
  password=$(kubectl -n valkey get secret valkey-auth -o go-template='{{index .data "default" | base64decode}}')
  kubectl -n valkey exec "$pod" -- valkey-cli -a "$password" --no-auth-warning ping 2>/dev/null | grep -q PONG
}

garage_healthy() {
  kubectl -n garage rollout status daemonset/garage --timeout=2s >/dev/null 2>&1
}

garage_s3_certificate() {
  local status
  status=$(kubectl -n garage get certificate garage-s3 \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [[ "$status" == "True" ]]
}

s3_endpoint_ready() {
  local endpoint code
  endpoint=$(setting s3_endpoint)
  [[ -n "$endpoint" ]] || return 1
  # Garage answers unsigned requests with an S3 error, so any HTTP response
  # proves the TLS sidecar and Garage are reachable.
  code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$endpoint/" 2>/dev/null || true)
  [[ -n "$code" && "$code" != "000" ]]
}

backup_objects_exist() {
  kubectl -n postgres get scheduledbackup postgres-daily >/dev/null 2>&1 &&
    kubectl -n mariadb get physicalbackup mariadb-daily >/dev/null 2>&1 &&
    kubectl -n elasticsearch get cronjob elasticsearch-snapshot-setup >/dev/null 2>&1 &&
    kubectl -n valkey get cronjob valkey-rdb-backup >/dev/null 2>&1
}

check "nodes Ready ($expected_nodes expected)" nodes_ready
check "worker role label on $expected_workers nodes" worker_label_ready
check "MetalLB speaker ready on $expected_workers nodes" metallb_speaker_ready
check "Longhorn registered $expected_workers nodes" longhorn_nodes_ready
check "namespace admission labels are correct" admission_labels
check "Traefik holds the ingress VIP" traefik_vip
check "wildcard certificate Ready" wildcard_certificate
check "Traefik default TLS store uses the wildcard certificate" traefik_default_tls
check "database volumes use one Longhorn replica" longhorn_db_class
check "metrics API available" metrics_api_ready
check "PostgreSQL cluster Ready" postgres_ready
check "MariaDB Ready" mariadb_ready
check "Elasticsearch healthy" elasticsearch_healthy
check "Valkey responds to PING" valkey_ready
check "Garage DaemonSet Ready" garage_healthy
check "Garage S3 certificate Ready" garage_s3_certificate
check "S3 endpoint responds" s3_endpoint_ready
check "backup schedules exist" backup_objects_exist

echo
if [[ "$failures" -gt 0 ]]; then
  echo "$failures check(s) failed. See docs/troubleshooting.md." >&2
  exit 1
fi

echo "All checks passed."
echo "Backup objects: verify a restore from docs/backup-restore.md before relying on them."
