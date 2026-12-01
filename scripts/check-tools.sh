#!/usr/bin/env bash
# Check that the tools this repository expects are available.
set -euo pipefail

missing=0

check() {
  if ! command -v "$1" >/dev/null 2>&1; then
    printf 'missing: %s\n' "$1" >&2
    missing=1
  fi
}

for tool in bash git make sops age age-keygen curl sed awk grep base64 openssl; do
  check "$tool"
done

check "${TF:-tofu}"
check kubectl
check talosctl
check flux

if [[ $missing -ne 0 ]]; then
  printf '\nInstall the missing tools, then re-run. See docs/prerequisites.md.\n' >&2
  exit 1
fi
