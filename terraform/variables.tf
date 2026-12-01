variable "config_file" {
  description = "Path to the decrypted infrastructure YAML (normally passed by scripts/tofu.sh under sops exec-file)."
  type        = string
}
