output "management_vm_name" {
  description = "Name of the management VM."
  value       = azurerm_linux_virtual_machine.mgmt.name
}

output "management_vm_public_ip" {
  description = "Public IP of the management VM."
  value       = azurerm_public_ip.pip.ip_address
}

output "ssh_command" {
  description = "SSH into the management VM."
  value       = "ssh ${var.admin_username}@${azurerm_public_ip.pip.ip_address}"
}

output "managed_identity_principal_id" {
  description = "Principal ID of the VM's system-assigned identity (granted VM Contributor on the target RG)."
  value       = azurerm_linux_virtual_machine.mgmt.identity[0].principal_id
}

output "target_resource_group" {
  description = "Resource group the scripts manage."
  value       = var.target_resource_group_name
}

output "verify_hint" {
  description = "How to confirm the deployment after boot."
  value       = "SSH in, then: cat /etc/cron.d/vm-autostart && az vm list -g ${var.target_resource_group_name} -o table && tail -f /var/log/ensure-vm.log"
}
