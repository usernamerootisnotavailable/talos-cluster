#!/usr/bin/env bash
# Live S3 checks against the Garage endpoint: authentication, per-client bucket
# isolation, presigned URLs and multipart upload. Garage has no Object Lock, so
# there is no WORM check here.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

export KUBECONFIG=${KUBECONFIG:-$repo_root/build/kubeconfig}
[[ -f "$KUBECONFIG" ]] || { echo "KUBECONFIG not found: $KUBECONFIG" >&2; exit 1; }

ns=garage
tmp_dir=$(mktemp -d)
cleanup() {
  kubectl -n "$ns" delete pod s3-check --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$ns" delete configmap s3-check-script --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$ns" delete secret s3-check-creds --ignore-not-found >/dev/null 2>&1 || true
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

setting() {
  kubectl -n flux-system get secret cluster-settings -o go-template="{{index .data \"$1\" | base64decode}}"
}

secret_value() {
  local namespace=$1 secret=$2 key=$3
  kubectl -n "$namespace" get secret "$secret" -o go-template="{{index .data \"$key\" | base64decode}}"
}

domain=$(setting domain)
region=$(setting s3_region)
endpoint="https://s3.$domain"
pg_bucket=$(setting postgres_bucket)
maria_bucket=$(setting mariadb_bucket)
for value in "$domain" "$region" "$endpoint" "$pg_bucket" "$maria_bucket"; do
  [[ -n "$value" ]] || { echo "cluster-settings is missing an S3 value" >&2; exit 1; }
done

pg_ak=$(secret_value postgres postgres-s3 access-key-id)
pg_sk=$(secret_value postgres postgres-s3 secret-access-key)
maria_ak=$(secret_value mariadb mariadb-s3 access-key-id)
maria_sk=$(secret_value mariadb mariadb-s3 secret-access-key)
for value in "$pg_ak" "$pg_sk" "$maria_ak" "$maria_sk"; do
  [[ -n "$value" ]] || { echo "a client S3 credential is missing" >&2; exit 1; }
done

cat >"$tmp_dir/check.sh" <<'SCRIPT'
set -eu
export AWS_DEFAULT_REGION=$REGION
fail() { echo "FAIL: $*" >&2; exit 1; }
aws() { command aws --endpoint-url "$ENDPOINT" "$@"; }

export AWS_ACCESS_KEY_ID=$PG_AK AWS_SECRET_ACCESS_KEY=$PG_SK
aws s3api list-objects-v2 --bucket "$PG_BUCKET" >/dev/null ||
  fail "postgres key cannot read its own bucket"

if AWS_ACCESS_KEY_ID=$MARIA_AK AWS_SECRET_ACCESS_KEY=$MARIA_SK \
  aws s3api list-objects-v2 --bucket "$PG_BUCKET" >/dev/null 2>&1; then
  fail "mariadb key can read the postgres bucket"
fi

AWS_ACCESS_KEY_ID=$MARIA_AK AWS_SECRET_ACCESS_KEY=$MARIA_SK \
  aws s3api list-objects-v2 --bucket "$MARIA_BUCKET" >/dev/null ||
  fail "mariadb key cannot read its own bucket"

prefix=".s3-check/$(date +%s)-$RANDOM"
echo "presign-check" >/tmp/probe
aws s3api put-object --bucket "$PG_BUCKET" --key "$prefix/probe" --body /tmp/probe >/dev/null
aws s3api get-object --bucket "$PG_BUCKET" --key "$prefix/probe" /tmp/probe.out >/dev/null
cmp /tmp/probe /tmp/probe.out || fail "get-object returned different bytes"

url=$(aws s3 presign "s3://$PG_BUCKET/$prefix/probe" --expires-in 60)
body=$(python3 -c 'import sys, urllib.request; sys.stdout.write(urllib.request.urlopen(sys.argv[1]).read().decode())' "$url")
[[ "$body" = "presign-check" ]] || fail "presigned GET returned unexpected content"

dd if=/dev/zero of=/tmp/big bs=1M count=12 2>/dev/null
aws s3 cp /tmp/big "s3://$PG_BUCKET/$prefix/big" >/dev/null
aws s3api head-object --bucket "$PG_BUCKET" --key "$prefix/big" >/dev/null ||
  fail "multipart upload did not complete"

aws s3 rm "s3://$PG_BUCKET/$prefix/" --recursive >/dev/null
echo "S3 checks passed"
SCRIPT

kubectl -n "$ns" create configmap s3-check-script \
  --from-file=check.sh="$tmp_dir/check.sh" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

kubectl -n "$ns" create secret generic s3-check-creds \
  --from-literal=PG_AK="$pg_ak" \
  --from-literal=PG_SK="$pg_sk" \
  --from-literal=MARIA_AK="$maria_ak" \
  --from-literal=MARIA_SK="$maria_sk" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

kubectl -n "$ns" delete pod s3-check --ignore-not-found >/dev/null

cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: s3-check
  namespace: ${ns}
spec:
  restartPolicy: Never
  containers:
    - name: aws
      image: amazon/aws-cli:2.27.0
      command:
        - /bin/sh
        - /scripts/check.sh
      env:
        - name: ENDPOINT
          value: "${endpoint}"
        - name: REGION
          value: "${region}"
        - name: PG_BUCKET
          value: "${pg_bucket}"
        - name: MARIA_BUCKET
          value: "${maria_bucket}"
        - name: PG_AK
          valueFrom:
            secretKeyRef:
              name: s3-check-creds
              key: PG_AK
        - name: PG_SK
          valueFrom:
            secretKeyRef:
              name: s3-check-creds
              key: PG_SK
        - name: MARIA_AK
          valueFrom:
            secretKeyRef:
              name: s3-check-creds
              key: MARIA_AK
        - name: MARIA_SK
          valueFrom:
            secretKeyRef:
              name: s3-check-creds
              key: MARIA_SK
      volumeMounts:
        - name: script
          mountPath: /scripts
          readOnly: true
  volumes:
    - name: script
      configMap:
        name: s3-check-script
EOF

if ! kubectl -n "$ns" wait --for=jsonpath='{.status.phase}'=Succeeded \
  pod/s3-check --timeout=600s >/dev/null 2>&1; then
  kubectl -n "$ns" logs s3-check || true
  echo "FAIL: s3-check pod did not succeed" >&2
  exit 1
fi

kubectl -n "$ns" logs s3-check
