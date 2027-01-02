# SPDX-License-Identifier: Apache-2.0

variable "proxmox_url" {
  type        = string
  description = "Proxmox VE API URL, e.g. https://pve.example.com:8006/api2/json. Auto-populated from PROXMOX_VE_ENDPOINT inside the devcontainer — set explicitly only outside it."
}

variable "proxmox_api_token_id" {
  type        = string
  description = "Proxmox API token ID, e.g. root@pam!packer. Auto-populated from PROXMOX_VE_API_TOKEN inside the devcontainer."
}

variable "proxmox_api_token_secret" {
  type        = string
  description = "Proxmox API token secret. Auto-populated from PROXMOX_VE_API_TOKEN inside the devcontainer."
  sensitive   = true
}

variable "proxmox_node" {
  type        = string
  description = "Proxmox node (hypervisor host) to build and store the template on."
}

variable "seed_template_vm_id" {
  type        = number
  description = "VM ID of the one-time seed AlmaLinux 10 template this build clones from. See README.md."
}

variable "proxmox_insecure_skip_tls_verify" {
  type        = bool
  default     = true
  description = "Skip TLS certificate verification for the Proxmox API — true by default for a self-signed PVE cert, the common case."
}

variable "cpu_type" {
  type        = string
  default     = "host"
  description = "QEMU CPU model for the build/clone VM. See template.pkr.hcl for why this defaults to 'host' rather than a named model."
}

variable "network_bridge" {
  type        = string
  default     = "vmbr0"
  description = "Proxmox network bridge for the NIC of the build VM and the template."
}

variable "ssh_username" {
  type        = string
  default     = "almalinux"
  description = "SSH user Packer and the Ansible provisioner both connect as. Must match the seed template's cloud-init default user."
}

variable "ssh_private_key_file" {
  type        = string
  default     = "~/.ssh/id_ed25519_kube_cluster"
  description = "SSH private key path, matching the seed template's authorized cloud-init public key (distinct from the PVE-ops key used to reach the Proxmox API host itself)."
}

variable "k8s_version" {
  type        = string
  description = "Required. Export PKR_VAR_k8s_version with the k8sVersion of the platform ref the cluster will use. Do not set it in proxmox.auto.pkrvars.hcl, because that file outranks the environment."

  validation {
    condition     = can(regex("^v[0-9]+[.][0-9]+[.][0-9]+[+]rke2r[0-9]+$", var.k8s_version))
    error_message = "The value of k8s_version must look like v1.37.1+rke2r1."
  }
}

variable "trusted_ca_path" {
  type        = string
  default     = ""
  description = "Optional path on the build host to a CA certificate baked into the trust store at /etc/pki/ca-trust/source/anchors/trusted-ca.crt. Set trusted_ca_in_image = true in kube-compute for nodes booting the image."
}

variable "build_id_override" {
  type        = string
  default     = env("BUILD_ID")
  description = "Suffix that makes the template name unique. It comes from the BUILD_ID environment variable. If it is empty, the build picks a random 8-character suffix."
}

variable "extra_playbook_path" {
  type        = string
  default     = ""
  description = "Path on the build host to an Ansible playbook that runs after the base role and before the image cleanup. It works as the same input of the AWS build does."
}
