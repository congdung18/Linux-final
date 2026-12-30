variable "subscription_id" {
  description = "Azure Subscription ID (optional if ARM_SUBSCRIPTION_ID env var is set)."
  type        = string
  default     = null
}

variable "project_name" {
  description = "Project prefix used for naming Azure resources."
  type        = string
  default     = "linux-final"
}

variable "environment" {
  description = "Deployment environment label (e.g., prod, staging)."
  type        = string
  default     = "prod"
}

variable "location" {
  description = "Azure region (must be allowed by your subscription's Azure Policy)."
  type        = string
  default     = "southeastasia"
}

variable "vm_size" {
  description = "Azure VM SKU. Standard_B2ats_v2 (2 vCPU, 1 GiB) and Standard_B1s (1 vCPU, 1 GiB) are 750h/mo free-tier eligible."
  type        = string
  default     = "Standard_B2ats_v2"
}

variable "admin_username" {
  description = "Linux admin username created on the VM (must match ansible/inventory/group_vars/azure_prod.yml)."
  type        = string
  default     = "azureuser"
}

variable "ssh_public_key_path" {
  description = "Path to your local SSH public key installed on the Azure VM."
  type        = string
  default     = "~/.ssh/id_ed25519.pub"
}

variable "ssh_private_key_path" {
  description = "Path to your local SSH private key written into the generated Ansible inventory."
  type        = string
  default     = "~/.ssh/id_ed25519"
}

variable "allowed_ssh_cidr" {
  description = "IPv4 CIDR block allowed to SSH (port 22) into the VM — restrict to your public IPv4, e.g., 203.0.113.10/32."
  type        = string

  validation {
    condition     = can(cidrhost(var.allowed_ssh_cidr, 0)) && !can(regex(":", var.allowed_ssh_cidr))
    error_message = "allowed_ssh_cidr must be a valid IPv4 CIDR block (use `curl -s -4 https://ifconfig.me` + `/32`)."
  }
}

variable "dns_label" {
  description = "Globally unique DNS label for <dns_label>.<location>.cloudapp.azure.com."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,61}[a-z0-9]$", var.dns_label))
    error_message = "dns_label must be 3-63 lowercase letters, digits, or hyphens, starting with a letter."
  }
}
