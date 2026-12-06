SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

# OpenTofu is the default. Set TF=terraform to use Terraform instead.
TF ?= tofu
SOPS ?= sops
CONFIG ?= config/infrastructure.sops.yaml
TALOS_SECRETS ?= talos/secrets.sops.yaml
BUILD := build
export SOPS_AGE_KEY_FILE ?= $(HOME)/.config/sops/age/keys.txt

.PHONY: help tools build-dirs secrets-init secrets-rotate garage-init s3-check schematic \
	tf-init tf-plan tf-apply tf-destroy talos-config talos-apply talos-bootstrap \
	kubeconfig workers-label flux-bootstrap flux-reconcile \
	smoke-test check check-manifests check-talos clean

help:
	@printf '%s\n' \
	  'Talos cluster on Proxmox' \
	  '' \
	  'Setup:' \
	  '  make tools                        check that the required CLIs are installed' \
	  '  make secrets-init                 generate the age key, encrypt examples, generate local secrets and Talos PKI' \
	  '  make secrets-rotate               re-encrypt all SOPS files after changing the age recipient' \
	  '  make schematic                    register talos/schematic.yaml and store the returned ID' \
	  '' \
	  'Provision:' \
	  '  make tf-init                      download OpenTofu providers' \
	  '  make tf-plan                      plan Proxmox ISO download and VMs' \
	  '  make tf-apply                     create/update the VMs' \
	  '  make tf-destroy CONFIRM=yes       destroy the VMs (destructive)' \
	  '' \
	  'Talos:' \
	  '  make talos-config                 render per-node machine configs from the TF inventory' \
	  '  make talos-apply                  apply configs, install Talos, wait for the reserved address' \
	  '  make talos-bootstrap              bootstrap etcd and fetch talosconfig/kubeconfig' \
	  '  make kubeconfig                   refresh build/kubeconfig' \
	  '  make workers-label                apply node-role.kubernetes.io/worker (cluster admin)' \
	  '' \
	  'GitOps:' \
	  '  make flux-bootstrap               install Flux and the SOPS age secret (needs GITHUB_* env)' \
	  '  make flux-reconcile               reconcile cluster-settings, controllers, services, apps' \
	  '  make garage-init                  assign the Garage layout and import the client buckets and keys' \
	  '  make smoke-test                   cluster health checks' \
	  '  make s3-check                     S3 auth, bucket isolation, presigned URL and multipart checks' \
	  '  make check                        static validation (no cluster required)' \
	  '  make check-manifests              build Kustomizations with stub secrets' \
	  '  make check-talos                  render Talos configs offline' \
	  '' \
	  'Housekeeping:' \
	  '  make clean                        remove generated build/ output' \
	  '  make build-dirs                   create the local build/ directories (internal)' \
	  '' \
	  'Configuration:' \
	  '  CONFIG=$(CONFIG)' \
	  '  TALOS_SECRETS=$(TALOS_SECRETS)' \
	  '  SOPS_AGE_KEY_FILE=$(SOPS_AGE_KEY_FILE)'

tools:
	@scripts/check-tools.sh

build-dirs:
	@mkdir -p $(BUILD)/talos/inventory $(BUILD)/patches $(BUILD)/talos

secrets-init: tools build-dirs
	@scripts/secrets-init.sh

secrets-rotate: tools
	@scripts/secrets-rotate.sh

schematic: tools build-dirs
	@scripts/schematic.sh

tf-init:
	@$(TF) -chdir=terraform init

tf-plan: tools build-dirs
	@$(SOPS) exec-file "$(CONFIG)" 'scripts/tofu.sh plan {}'

tf-apply: tools build-dirs
	@$(SOPS) exec-file "$(CONFIG)" 'scripts/tofu.sh apply {}'

tf-destroy: tools build-dirs
	@test "$(CONFIRM)" = "yes" || { echo 'Refusing to destroy. Re-run with CONFIRM=yes.'; exit 1; }
	@$(SOPS) exec-file "$(CONFIG)" 'scripts/tofu.sh destroy {}'

talos-config: tools build-dirs
	@$(SOPS) exec-file "$(TALOS_SECRETS)" 'scripts/talos-config.sh {}'

talos-apply: tools
	@scripts/talos-apply.sh

talos-bootstrap: tools
	@scripts/talos-bootstrap.sh

kubeconfig: tools
	@scripts/kubeconfig.sh

workers-label: tools
	@scripts/label-workers.sh

flux-bootstrap: tools
	@scripts/flux-bootstrap.sh

flux-reconcile: tools
	@scripts/flux-reconcile.sh

garage-init: tools
	@scripts/garage-init.sh

smoke-test: tools
	@scripts/smoke-test.sh

s3-check: tools
	@scripts/check-s3.sh

check: tools
	@scripts/check.sh

check-manifests:
	@scripts/check-manifests.sh

check-talos:
	@scripts/check-talos.sh

clean:
	rm -rf $(BUILD)
