variable "subscription_id" {
  description = "Subscription ID. Leave empty to use the subscription selected by `az account set`."
  type        = string
  default     = ""
}

variable "location" {
  description = "Azure region for the management VM."
  type        = string
  default     = "westeurope"
}

variable "mgmt_resource_group_name" {
  description = "Resource group to create for the management VM."
  type        = string
  default     = "rg-vm-autostart-mgmt"
}

variable "target_resource_group_name" {
  description = "Existing resource group whose VMs must be started. The VM identity gets Virtual Machine Contributor on THIS RG only."
  type        = string
}

variable "vm_size" {
  description = "Size of the small always-on management VM."
  type        = string
  default     = "Standard_B1s"
}

variable "admin_username" {
  description = "Admin username for the management VM."
  type        = string
  default     = "azureuser"
}

variable "ssh_public_key" {
  description = "SSH public key content for admin login (e.g. file(\"~/.ssh/id_rsa.pub\"))."
  type        = string
}

variable "allowed_ssh_cidr" {
  description = "CIDR allowed to SSH to the management VM. Restrict to your IP for production (e.g. \"203.0.113.4/32\")."
  type        = string
  default     = "*"
}

variable "ensure_cron" {
  description = "Cron schedule (5 fields) for ensure-vm-capacity.sh. Default: 07:00 Mon-Fri (one hour before an 08:00 need)."
  type        = string
  default     = "0 7 * * 1-5"
}

variable "restore_cron" {
  description = "Cron schedule (5 fields) for restore-original-sku.sh. Default: 20:00 Mon-Fri."
  type        = string
  default     = "0 20 * * 1-5"
}

variable "vm_timezone" {
  description = "Management VM timezone (IANA name). cron fires in this zone. Azure default is UTC; set e.g. \"Europe/Berlin\" for CET local-time windows."
  type        = string
  default     = "UTC"
}

variable "tags" {
  description = "Tags applied to created resources."
  type        = map(string)
  default = {
    project = "vm-capacity-autostart"
    owner   = "platform-team"
  }
}
