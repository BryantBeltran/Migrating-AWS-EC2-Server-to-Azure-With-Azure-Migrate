terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.0"
    }
  }
}
#initiate the azure provider configuration
provider "azurerm" {
  features {}
}
data "azurerm_client_config" "current" {}


#create the resource group for the source environment
resource "azurerm_resource_group" "source" {
    name = "rg-migrate-${var.yourname}"
    location = var.location
    tags = var.tags
}
#create the virtual network for the main environment
resource "azurerm_virtual_network" "main" {
    name = "vnet-migrate-${var.yourname}"
    location = var.location
    resource_group_name = azurerm_resource_group.source.name
    address_space = ["10.1.0.0/16"] # vnet set for no overlap with other networks
    tags = var.tags
}
#create the subnet for the main environment
resource "azurerm_subnet" "main" {
    name = "snet-migrate-${var.yourname}"
    resource_group_name = azurerm_resource_group.source.name
    virtual_network_name = azurerm_virtual_network.main.name
    address_prefixes = ["10.1.1.0/24"] # subnet set for no overlap with other subnets
}

# create the resource group for the target environment
resource "azurerm_resource_group" "target" {
  name     = "rg-migrate-target-${var.yourname}"
  location = var.location
  tags     = var.tags
}

resource "null_resource" "migrate_project_reminder" {
  triggers = {
    resource_group = azurerm_resource_group.source.name
  }
}

##replication storage account for the source environment

resource "azurerm_storage_account" "replication_cache" {
  name                     = "stmigrate${var.yourname}"
  resource_group_name      = azurerm_resource_group.source.name
  location                 = var.location
  account_tier             = "Standard"
  account_replication_type = "LRS"
  account_kind             = "StorageV2"
  min_tls_version          = "TLS1_2"
  allow_nested_items_to_be_public = false ## not in the lab: blocks public blob access on the replication cache
  tags                     = var.tags
}

##log analytics workspace for the source environment for main environment
resource "azurerm_log_analytics_workspace" "main" {
  name                = "law-migrate-${var.yourname}"
  location            = var.location
  resource_group_name = azurerm_resource_group.source.name
  sku                 = "PerGB2018"
  retention_in_days   = 30
  tags                = var.tags
}

## set a recovery services vault for the source environment to replicate and protect resources
resource "azurerm_recovery_services_vault" "main" {
  name                        = "rsv-migrate-${var.yourname}"
  location                    = var.location
  resource_group_name         = azurerm_resource_group.source.name
  sku                         = "Standard"
  soft_delete_enabled         = true ## Azure turns on enhanced security for new vaults, which blocks disabling soft delete. Soft delete only covers backup items, so it doesn't affect migration replication or teardown.
  cross_region_restore_enabled = false ## we set this to false for the migration scenario, no cross-region restore needed
  tags                        = var.tags
}

##migration project for the source environment to target environment (target VM network security group)
resource "azurerm_network_security_group" "target_vm" {
  name                = "nsg-migrate-target-${var.yourname}"
  location            = var.location
  resource_group_name = azurerm_resource_group.target.name
 
  security_rule {
    name                       = "allow-rdp"
    priority                   = 1000
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "3389"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
 
  tags = var.tags
}


## migration appliance for the source environment
resource "azurerm_public_ip" "appliance" {
  name                = "pip-migrate-appliance-${var.yourname}"
  location            = var.location
  resource_group_name = azurerm_resource_group.source.name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = var.tags
}
 
resource "azurerm_network_interface" "appliance" {
  name                = "nic-migrate-appliance-${var.yourname}"
  location            = var.location
  resource_group_name = azurerm_resource_group.source.name
  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.main.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.appliance.id
  }
  tags = var.tags
}
 
resource "azurerm_network_security_group" "appliance" {
  name                = "nsg-migrate-appliance-${var.yourname}"
  location            = var.location
  resource_group_name = azurerm_resource_group.source.name
  security_rule {
    name                       = "allow-rdp"
    priority                   = 1000
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "3389"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
  tags = var.tags
}
 
resource "azurerm_network_interface_security_group_association" "appliance" {
  network_interface_id      = azurerm_network_interface.appliance.id
  network_security_group_id = azurerm_network_security_group.appliance.id
}
 
## Discovery appliance. Both appliances together need 12 vCPUs in the region (4 here + 8 for the
## replication appliance). On a 4 vCPU free trial, apply this one first, finish Parts 3-4, then
## comment it out before creating the replication appliance (see Troubleshooting).
resource "azurerm_windows_virtual_machine" "appliance" {
  name                  = "vm-mig-appl-${var.yourname}"
  computer_name         = "appl-${var.yourname}" ## Windows hostnames max out at 15 characters; the VM name is 18
  location              = var.location
  resource_group_name   = azurerm_resource_group.source.name
  size                  = "Standard_D4als_v7" ## same 4 vCPU / 8 GB as the lab's Standard_A4_v2, which had no capacity in East US
  admin_username        = "migrateadmin"
  admin_password        = var.appliance_admin_password
  vm_agent_platform_updates_enabled = true ## Azure turns this on after creation; matching it stops Terraform from reverting it on every plan
  network_interface_ids = [azurerm_network_interface.appliance.id]
  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
    disk_size_gb         = 127 ## the Windows Server 2022 image disk is 127 GB; Azure rejects anything smaller
  }
  source_image_reference {
    publisher = "MicrosoftWindowsServer"
    offer     = "WindowsServer"
    sku       = "2022-datacenter-g2" ## Gen 2 image; v7 VM sizes can't boot the Gen 1 "2022-Datacenter" image
    version   = "latest"
  }
  tags = var.tags

}



## replication appliance for Part 5
resource "azurerm_public_ip" "replication" {
  name                = "pip-migrate-repl-${var.yourname}"
  location            = var.location
  resource_group_name = azurerm_resource_group.source.name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = var.tags
}

resource "azurerm_network_interface" "replication" {
  name                = "nic-migrate-repl-${var.yourname}"
  location            = var.location
  resource_group_name = azurerm_resource_group.source.name
  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.main.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.replication.id
  }
  tags = var.tags
}

resource "azurerm_network_security_group" "replication" {
  name                = "nsg-migrate-repl-${var.yourname}"
  location            = var.location
  resource_group_name = azurerm_resource_group.source.name
  security_rule {
    name                       = "allow-rdp"
    priority                   = 1000
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "3389"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
  security_rule {
    name                       = "allow-mobility-from-ec2"
    priority                   = 1010
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_ranges    = ["443", "9443"] ## not in the lab: the Mobility service sends replication data on 9443
    source_address_prefix      = "3.142.40.78/32" ## EC2 public IP only, not the whole internet
    destination_address_prefix = "*"
  }
  tags = var.tags
}

resource "azurerm_network_interface_security_group_association" "replication" {
  network_interface_id      = azurerm_network_interface.replication.id
  network_security_group_id = azurerm_network_security_group.replication.id
}

resource "azurerm_windows_virtual_machine" "replication" {
  name                  = "vm-mig-repl-${var.yourname}"
  computer_name         = "repl-${var.yourname}"
  location              = var.location
  resource_group_name   = azurerm_resource_group.source.name
  size                  = "Standard_F8as_v7" ## not in the lab: the ASR appliance config manager needs 8 PHYSICAL cores. D8as_v7 failed (8 vCPU but 2 per core = 4 cores); F-series v7 is 1 vCPU per core, so 8 vCPU = 8 cores, 32 GB. Needs a paid subscription (free trial caps at 4 vCPU)
  admin_username        = "replicationadmin"
  admin_password        = var.replication_admin_password
  vm_agent_platform_updates_enabled = true ## Azure turns this on after creation; matching it stops Terraform from reverting it on every plan
  network_interface_ids = [azurerm_network_interface.replication.id]
  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
    disk_size_gb         = 700 ## not in the lab: DRInstaller.ps1 aborts unless C: has at least 600 GB free for the replication cache
  }
  source_image_reference {
    publisher = "MicrosoftWindowsServer"
    offer     = "WindowsServer"
    sku       = "2022-datacenter-g2" ## Gen 2 image; v7 sizes can't boot the Gen 1 "2022-Datacenter" image
    version   = "latest"
  }
  tags = var.tags
}