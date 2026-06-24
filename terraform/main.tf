data "azurerm_subscription" "current" {}

# Existing target RG (scope for the role assignment + the RG the scripts manage).
data "azurerm_resource_group" "target" {
  name = var.target_resource_group_name
}

# ----- Management resource group -----
resource "azurerm_resource_group" "mgmt" {
  name     = var.mgmt_resource_group_name
  location = var.location
  tags     = var.tags
}

# ----- Minimal network (VNet + subnet + public IP + NSG) -----
resource "azurerm_virtual_network" "vnet" {
  name                = "vnet-vm-autostart"
  address_space       = ["10.42.0.0/24"]
  location            = azurerm_resource_group.mgmt.location
  resource_group_name = azurerm_resource_group.mgmt.name
  tags                = var.tags
}

resource "azurerm_subnet" "subnet" {
  name                 = "snet-mgmt"
  resource_group_name  = azurerm_resource_group.mgmt.name
  virtual_network_name = azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.42.0.0/27"]
}

resource "azurerm_public_ip" "pip" {
  name                = "pip-vm-autostart"
  location            = azurerm_resource_group.mgmt.location
  resource_group_name = azurerm_resource_group.mgmt.name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = var.tags
}

resource "azurerm_network_security_group" "nsg" {
  name                = "nsg-vm-autostart"
  location            = azurerm_resource_group.mgmt.location
  resource_group_name = azurerm_resource_group.mgmt.name
  tags                = var.tags

  security_rule {
    name                       = "AllowSSH"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "22"
    source_address_prefix      = var.allowed_ssh_cidr
    destination_address_prefix = "*"
  }
}

resource "azurerm_network_interface" "nic" {
  name                = "nic-vm-autostart"
  location            = azurerm_resource_group.mgmt.location
  resource_group_name = azurerm_resource_group.mgmt.name
  tags                = var.tags

  ip_configuration {
    name                          = "ipconfig1"
    subnet_id                     = azurerm_subnet.subnet.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.pip.id
  }
}

resource "azurerm_network_interface_security_group_association" "nic_nsg" {
  network_interface_id      = azurerm_network_interface.nic.id
  network_security_group_id = azurerm_network_security_group.nsg.id
}

# ----- cloud-init: install az, drop scripts, configure cron -----
locals {
  cloud_init = templatefile("${path.module}/cloud-init.yaml.tftpl", {
    ensure_script_b64  = base64encode(file("${path.module}/../scripts/ensure-vm-capacity.sh"))
    restore_script_b64 = base64encode(file("${path.module}/../scripts/restore-original-sku.sh"))
    target_rg          = var.target_resource_group_name
    subscription_id    = data.azurerm_subscription.current.subscription_id
    ensure_cron        = var.ensure_cron
    restore_cron       = var.restore_cron
    vm_timezone        = var.vm_timezone
  })
}

# ----- Management VM (system-assigned managed identity) -----
resource "azurerm_linux_virtual_machine" "mgmt" {
  name                  = "vm-autostart-mgmt"
  resource_group_name   = azurerm_resource_group.mgmt.name
  location              = azurerm_resource_group.mgmt.location
  size                  = var.vm_size
  admin_username        = var.admin_username
  network_interface_ids = [azurerm_network_interface.nic.id]
  custom_data           = base64encode(local.cloud_init)
  tags                  = var.tags

  identity {
    type = "SystemAssigned"
  }

  admin_ssh_key {
    username   = var.admin_username
    public_key = var.ssh_public_key
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts-gen2"
    version   = "latest"
  }
}

# ----- Least-privilege RBAC: VM Contributor on the TARGET RG only -----
resource "azurerm_role_assignment" "vm_contributor" {
  scope                = data.azurerm_resource_group.target.id
  role_definition_name = "Virtual Machine Contributor"
  principal_id         = azurerm_linux_virtual_machine.mgmt.identity[0].principal_id
}
