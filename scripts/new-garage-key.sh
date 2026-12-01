#!/usr/bin/env bash
# Print a fresh Garage access key pair in the shape used by the Kubernetes
# Secrets in this repository. Paste the values into the matching encrypted
# Secret (for example kubernetes/infrastructure/services/postgres/credentials.sops.yaml).
set -euo pipefail

access_key="GK$(openssl rand -hex 12)"
secret_key=$(openssl rand -hex 32)

cat <<EOF
# Garage access key for one service. Garage key IDs start with "GK".
access-key-id: ${access_key}
secret-access-key: ${secret_key}
region: garage
EOF
