variable "yourname"{
    type = string
}

variable "location"{
    description = "The location where resources will be created"
    type = string
    default = "East US"
}

variable "tags"{
    type = map(string)
    default = {
        project = "azure-migrate-lab"
        managed_by = "terraform"
    }
}

## not in the lab: main.tf uses var.appliance_admin_password, but the lab never declares it
variable "appliance_admin_password" {
  description = "Admin password for the Azure Migrate discovery appliance VM (12+ characters, upper, lower, number, symbol)."
  type        = string
  sensitive   = true
}


variable "replication_admin_password" {
  description = "Admin password for the replication appliance VM."
  type        = string
  sensitive   = true
}