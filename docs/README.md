# Documentation

These files are for the person operating the cluster. AI agent instructions live
in [ai/AGENTS.md](../ai/AGENTS.md) and are deliberately kept separate.

Start here:

1. [Prerequisites](prerequisites.md) lists what must exist before the first
   command.
2. [Bootstrap](bootstrap.md) walks from an empty Proxmox host to a reconciled
   cluster.
3. [Configuration](configuration.md) maps every parameter to the file that owns
   it.
4. [Secrets](secrets.md) covers the SOPS and age workflow, including rotation.
5. [Architecture](architecture.md) explains how the pieces fit together.
6. [Services](services.md) shows how applications consume the databases and
   object storage.
7. [Operations](operations.md) covers day-two work.
8. [Backup and restore](backup-restore.md) covers recovery.
9. [Troubleshooting](troubleshooting.md) covers the failures seen during
   bootstrap and rollout.

Conventions used in these documents:

- Commands run from the repository root unless stated otherwise.
- `<angle brackets>` mark values you supply.
- Example addresses and names come from `*.sops.yaml.example`. Your encrypted files
  will contain different values.
- `$KUBECONFIG` refers to `build/kubeconfig` unless you exported another path.
- The default toolchain is OpenTofu. If you use Terraform, add
  `TF=terraform` to the commands or export it once.
