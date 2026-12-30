output "resource_group_name" {
  description = "Azure Resource Group containing all project resources."
  value       = azurerm_resource_group.main.name
}

output "public_ip" {
  description = "Static Public IPv4 address of the Azure VM."
  value       = azurerm_public_ip.app.ip_address
}

output "fqdn" {
  description = "Azure-provided DNS hostname for the VM."
  value       = azurerm_public_ip.app.fqdn
}

output "ssh_command" {
  description = "Direct SSH command into the provisioned VM."
  value       = "ssh -i ${var.ssh_private_key_path} ${var.admin_username}@${azurerm_public_ip.app.ip_address}"
}

output "ansible_command" {
  description = "Run this from ansible/ to harden the VM and deploy the Docker stack."
  value       = "cd ../ansible && ansible-playbook -i inventory/azure.ini playbooks/azure.yml -e @inventory/group_vars/azure_prod_vault.yml --ask-vault-pass"
}
