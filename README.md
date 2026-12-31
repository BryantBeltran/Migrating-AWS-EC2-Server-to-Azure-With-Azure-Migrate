# Lab 06: Migrating an AWS EC2 Server to Azure with Azure Migrate

![Azure](https://img.shields.io/badge/Microsoft_Azure-0078D4?style=flat&logo=microsoftazure&logoColor=white)
![AWS](https://img.shields.io/badge/AWS-232F3E?style=flat&logo=amazonwebservices&logoColor=white)
![Terraform](https://img.shields.io/badge/Terraform-7B42BC?style=flat&logo=terraform&logoColor=white)

I migrated a Windows Server 2022 instance from AWS EC2 to an Azure VM using Azure Migrate. I built both clouds with Terraform, then worked through the full migration lifecycle: discovery, assessment, replication, test migration, and cutover. At the end, the server booted in Azure with its original hostname.

> **Name change:** Microsoft renamed Azure Migrate to **Azure Catalyst** at Ignite in November 2026. Catalyst adds application and database modernization and an AI agent, but the discovery, assessment, and replication steps in this lab work the same way, and existing projects keep working. Some parts still use the old name, including the Azure Migrate appliance, its installer (`AzureMigrateInstaller.ps1`), and the configuration manager. This README uses "Azure Migrate" because that's what the appliance and most of the screens still say. If you can't find **Azure Migrate** in the portal search, search for **Azure Catalyst**.

---

## Business Outcome

Companies move workloads between clouds to consolidate after an acquisition, meet compliance requirements, or reduce cost. A safe migration needs to answer four questions before anyone touches production: *What do we have? Will it run in the target? How do we move it with minimal downtime? How do we prove it works before we commit?* This lab answers each of them for a real server.

## Skills Demonstrated

| Skill | How it was applied |
|---|---|
| Multi cloud IaC | Two independent Terraform roots: `aws` provider and `azurerm` provider |
| AWS networking | VPC, subnet, internet gateway, route table, security group |
| Azure Migrate | Project, discovery appliance, assessment, replication appliance |
| Migration planning | Readiness check, performance based right sizing, cost estimate |
| Replication | Azure Site Recovery based continuous disk replication |
| Risk management | Test migration in Azure before cutover |
| Security review | Found and documented credential, network, and encryption gaps |

---

## How AWS to Azure Migration Works

Azure Migrate treats AWS instances as **physical servers**. That means migration uses **agent based** replication: a small **Mobility service** agent runs on the EC2 instance and streams disk changes to a **replication appliance** in Azure.

| Component | Where it runs | What it does |
|---|---|---|
| Azure Migrate project | Azure | Central record of discovery, assessments, and migration state |
| Discovery appliance | Azure VM | Connects to the source over WinRM with OS credentials, collects inventory and performance data |
| Replication appliance | Azure VM | Configuration server and process server. Receives replication data from the source, compresses and encrypts it, and writes it to Azure |
| Mobility service | **EC2 instance** | Agent installed on the source. Tracks disk writes and sends them to the replication appliance |
| Recovery Services vault | Azure | Holds the Site Recovery replication configuration and state |
| Cache storage account | Azure | Staging area for replicated data before it is committed to managed disks |

> **Agentless vs. agent based:** agentless replication, where nothing is installed on the source, exists only for VMware vSphere and Hyper-V. AWS, GCP, and physical servers always use the Mobility service agent.

---

## Architecture

### Multi cloud layout

```mermaid
flowchart LR
    admin["Admin workstation<br/>Terraform, AWS CLI, Azure CLI"]

    subgraph aws["AWS Account: us-east-1"]
        subgraph vpc["VPC: 10.0.0.0/16"]
            igw["Internet gateway"]
            subgraph snet["Subnet: 10.0.1.0/24"]
                ec2["EC2: Windows Server 2022<br/>t3.medium, 30 GB gp3<br/>+ Mobility service agent"]
            end
        end
    end

    subgraph azure["Azure Subscription: East US"]
        subgraph src["rg-migrate-source-name (staging)"]
            proj["Azure Migrate project<br/>(created in portal)"]
            subgraph vnet["VNet: vnet-migrate (10.1.0.0/16)"]
                subgraph asnet["snet-migrate: 10.1.1.0/24"]
                    disc["Discovery appliance VM"]
                    repl["Replication appliance VM"]
                end
            end
            st["Storage: replication cache"]
            rsv["Recovery Services vault"]
            law["Log Analytics workspace"]
        end
        subgraph tgt["rg-migrate-target-name"]
            vm["Migrated VM<br/>(created at cutover)"]
        end
    end

    admin -->|"terraform apply"| aws
    admin -->|"terraform apply"| azure
    disc -->|"WinRM: inventory"| ec2
    ec2 -->|"443 control, 9443 data"| repl
    repl -->|"443"| st
    st --> vm
    disc --> proj
    repl --> rsv
```

The AWS VPC (`10.0.0.0/16`) and Azure VNet (`10.1.0.0/16`) use different address ranges on purpose, so a VPN or peering can be added later without overlap.

### Migration lifecycle

```mermaid
flowchart LR
    d["1. Discover<br/>Inventory the EC2<br/>instance"] --> a["2. Assess<br/>Readiness, sizing,<br/>cost"]
    a --> r["3. Replicate<br/>Initial copy, then<br/>delta sync"]
    r --> t["4. Test migration<br/>Boot a copy,<br/>verify, clean up"]
    t --> c["5. Cutover<br/>Final sync, create<br/>target VM"]
    c --> x["6. Decommission<br/>Stop replication,<br/>retire source"]
    t -.->|"Problems found"| r
```

### Replication data path

```mermaid
sequenceDiagram
    autonumber
    participant EC2 as EC2 instance<br/>(Mobility service)
    participant RA as Replication appliance<br/>(Azure VM)
    participant ST as Cache storage
    participant MD as Managed disks
    participant MIG as Azure Migrate / RSV

    EC2->>RA: Register with configuration server (HTTPS 443)
    RA->>MIG: Report protected machine
    EC2->>RA: Initial full disk copy (TCP 9443, encrypted)
    RA->>ST: Compressed, encrypted data (HTTPS 443)
    ST->>MD: Commit to replica disks
    loop Delta replication
        EC2->>RA: Changed blocks only (9443)
        RA->>ST: Forward changes (443)
    end
    MIG->>MD: Test migration or cutover: create VM from replica disks
```

### Network security boundaries (hardened)

```mermaid
flowchart TB
    subgraph internet["Public Internet"]
        adm["Admin IP only"]
        any["Anyone else"]
    end

    subgraph awsb["AWS security group"]
        sg["Inbound: RDP from admin IP<br/>WinRM 5985/5986 from discovery appliance IP<br/>Outbound: 443 and 9443 to replication appliance"]
    end

    subgraph azb["Azure NSGs"]
        nsgd["Discovery appliance<br/>Inbound: RDP from admin IP"]
        nsgr["Replication appliance<br/>Inbound: 443 and 9443 from EC2 public IP<br/>RDP from admin IP"]
    end

    adm --> sg
    adm --> nsgd
    adm --> nsgr
    any -.->|"Denied"| sg
    any -.->|"Denied"| nsgr
```

---

## Cost

| Resource | Estimated cost |
|---|---|
| EC2 t3.medium (Windows) | About $0.08 an hour |
| Discovery appliance VM (Windows) | Hourly Windows rate for Standard_D4als_v7 (4 vCPU, 8 GB, the same specs as the lab's Standard_A4_v2). More at the documented minimum size, see finding 10 |
| Replication appliance VM (Windows) | Hourly Windows rate for Standard_F8as_v7 (8 vCPU on 8 physical cores, 32 GB). The appliance fails its CPU check on smaller sizes, see Troubleshooting |
| Cache storage (about 30 GB) | About $0.60 a day |
| Migrated VM (Standard_D2as_v4, 2 vCPU, 8 GB) | About $0.20 an hour with the Windows license. B-series was blocked by 0 family quota, see Troubleshooting |
| Log Analytics | Pennies at lab volume |
| **Full day lab** | **About $5 to $8 if everything is destroyed the same day** |

> **Warning:** Two clouds bill separately. Run teardown for both, and check both billing consoles the next day.

---

## Prerequisites

**Tools:** Terraform 1.6 or later, AWS CLI v2, Azure CLI, and an RDP client (Microsoft Remote Desktop on macOS, `mstsc` on Windows).

**AWS identity:** permissions to create EC2 and VPC resources. The original lab tells you to attach only `AmazonEC2FullAccess` and `AmazonVPCFullAccess` to the Terraform user. If you keep the original IAM role, policy, and user, also attach `IAMFullAccess` (or a scoped IAM policy). Otherwise `apply` fails on those resources. Attach it from the console as root or an admin, because the Terraform user can't grant itself permissions. Prefer short lived credentials from IAM Identity Center (`aws sso login`) over a long lived access key.

**AWS region:** if your account belongs to an AWS Organization, a service control policy may block EC2 outside approved regions. Check before you deploy (see Troubleshooting).

**Azure identity:**
* Owner (or Contributor plus User Access Administrator) on the subscription
* The **Application Developer** role in Microsoft Entra ID, which is required to register the Azure Migrate and replication appliances

**Verify:**

**Run on:** your PC.

```bash
aws sts get-caller-identity
az account show
```

---

## Repository Layout

```text
aws-to-azure-migrate/
├── README.md
├── .gitignore               # excludes *.tfstate, *.tfvars, .terraform/ (see Lab 04)
├── aws-side/
│   ├── main.tf              # VPC, subnet, IGW, routes, security group, EC2
│   ├── variables.tf
│   ├── outputs.tf
│   └── terraform.tfvars.example
├── azure-side/
│   ├── main.tf              # RGs, VNet, cache storage, Log Analytics, RSV, NSGs, appliance VMs
│   ├── variables.tf
│   ├── outputs.tf
│   └── terraform.tfvars.example
└── images/                  # proof of completion screenshots
```

Two separate Terraform roots let each cloud be planned, applied, and destroyed on its own.

---

## Deployment

### Part 1: Build the AWS source environment

The `aws-side` root creates a VPC (`10.0.0.0/16`) with DNS hostnames enabled, a public subnet (`10.0.1.0/24`), an internet gateway with a default route, a security group, and a Windows Server 2022 instance.

**Look up the current AMI** instead of hardcoding one. AMI IDs differ by region and are replaced regularly. Set `--region` to the region you deploy in.

**Run on:** your PC. All Terraform and CLI commands in Parts 1 and 2 run there.

```bash
aws ec2 describe-images --region us-east-1 --owners amazon \
  --filters "Name=name,Values=Windows_Server-2022-English-Full-Base-*" "Name=state,Values=available" \
  --query "sort_by(Images, &CreationDate)[-1].ImageId" --output text
```

Or resolve it in Terraform:

```hcl
data "aws_ami" "windows_2022" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["Windows_Server-2022-English-Full-Base-*"]
  }
}
```

**Security group (hardened).** The original opened RDP and HTTPS to `0.0.0.0/0` and did not open WinRM, which discovery needs. This version allows only what the migration uses, and only from known sources:

```hcl
resource "aws_security_group" "source_vm" {
  name        = "sgmigrate-source-${var.yourname}"   # AWS rejects names that start with "sg-"
  description = "Azure Migrate lab source server"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "RDP from admin workstation only"
    from_port   = 3389
    to_port     = 3389
    protocol    = "tcp"
    cidr_blocks = [var.admin_cidr]
  }

  ingress {
    description = "WinRM from the Azure Migrate discovery appliance only"
    from_port   = 5985
    to_port     = 5986
    protocol    = "tcp"
    cidr_blocks = var.discovery_appliance_cidrs
  }

  egress {
    description = "Outbound, including 443 and 9443 to the replication appliance"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}
```

`discovery_appliance_cidrs` defaults to an empty list. After Part 3 creates the appliance, set it to the appliance's public IP (`x.x.x.x/32`) and run `terraform apply` again.

**EC2 instance (hardened).** Encrypt the disk, require IMDSv2, and retrieve the Administrator password with a key pair instead of writing it into `user_data`:

```hcl
resource "aws_instance" "source_vm" {
  ami                    = data.aws_ami.windows_2022.id
  instance_type          = "t3.medium"
  subnet_id              = aws_subnet.main.id
  vpc_security_group_ids = [aws_security_group.source_vm.id]
  key_name               = var.key_pair_name    # existing EC2 key pair

  root_block_device {
    volume_type = "gp3"
    volume_size = 30
    encrypted   = true
  }

  metadata_options {
    http_tokens = "required"   # IMDSv2 only
  }

  tags = {
    Name    = "ec2-migrate-source-${var.yourname}"
    project = "azure-migrate-lab"
  }
}
```

```bash
cd aws-side
terraform init
terraform plan -out=tfplan
terraform apply tfplan

# Windows takes a few extra minutes to finish first boot. Then decrypt the password:
aws ec2 get-password-data \
  --instance-id "$(terraform output -raw ec2_instance_id)" \
  --priv-launch-key ~/.ssh/<key-pair>.pem \
  --query PasswordData --output text
```

**Verify:** RDP to `terraform output -raw ec2_public_ip` as `Administrator` and confirm the Windows desktop loads. **Settings → System → About** should show Windows Server 2022 Datacenter.

<img src="images/part1-ec2-windows-specs.png" alt="Settings About page showing Windows Server 2022 Datacenter, version 21H2" width="450">

### Part 2: Build the Azure target environment

The `azure-side` root creates:

| Resource | Name | Purpose |
|---|---|---|
| Resource group (staging) | `rg-migrate-<yourname>` | Holds the VNet, cache storage, vault and both appliance VMs. The portal creates a separate `rg-migrate-source-<yourname>` for the Migrate project in the next step |
| VNet and subnet | `vnet-migrate-<yourname>` / `snet-migrate` (`10.1.1.0/24`) | Landing network for the appliances and the migrated VM |
| Resource group (target) | `rg-migrate-target-<yourname>` | Where the migrated VM is created, kept separate so staging can be deleted cleanly |
| Storage account | `stmigrate<yourname>` | Replication cache (Standard, StorageV2, LRS, TLS 1.2) |
| Log Analytics workspace | `law-migrate-<yourname>` | Discovery and migration telemetry |
| Recovery Services vault | `rsv-migrate-<yourname>` | Site Recovery replication state |
| NSG | `nsg-migrate-target-<yourname>` | Applied to the migrated VM |

**Resource groups and network.** The VNet uses `10.1.0.0/16` so it never overlaps the AWS VPC:

```hcl
resource "azurerm_resource_group" "source" {
  name     = "rg-migrate-${var.yourname}"
  location = var.location
  tags     = var.tags
}

resource "azurerm_resource_group" "target" {
  name     = "rg-migrate-target-${var.yourname}"
  location = var.location
  tags     = var.tags
}

resource "azurerm_virtual_network" "main" {
  name                = "vnet-migrate-${var.yourname}"
  location            = var.location
  resource_group_name = azurerm_resource_group.source.name
  address_space       = ["10.1.0.0/16"]
  tags                = var.tags
}

resource "azurerm_subnet" "main" {
  name                 = "snet-migrate-${var.yourname}"
  resource_group_name  = azurerm_resource_group.source.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.1.1.0/24"]
}
```

**Cache storage, monitoring and vault:**

```hcl
resource "azurerm_storage_account" "replication_cache" {
  name                            = "stmigrate${var.yourname}"
  resource_group_name             = azurerm_resource_group.source.name
  location                        = var.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  account_kind                    = "StorageV2"
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false ## not in the lab: blocks public blob access on the cache
  tags                            = var.tags
}

resource "azurerm_log_analytics_workspace" "main" {
  name                = "law-migrate-${var.yourname}"
  location            = var.location
  resource_group_name = azurerm_resource_group.source.name
  sku                 = "PerGB2018"
  retention_in_days   = 30
  tags                = var.tags
}

resource "azurerm_recovery_services_vault" "main" {
  name                         = "rsv-migrate-${var.yourname}"
  location                     = var.location
  resource_group_name          = azurerm_resource_group.source.name
  sku                          = "Standard"
  soft_delete_enabled          = true  ## the lab sets false, which Azure now rejects on new vaults (see Troubleshooting)
  cross_region_restore_enabled = false
  tags                         = var.tags
}
```

**NSG for the migrated VM.** You attach it to the VM's NIC after cutover (Part 6):

```hcl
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
    source_address_prefix      = "*" ## restrict to your IP /32 (finding 3)
    destination_address_prefix = "*"
  }

  tags = var.tags
}
```

The appliance VMs are in Part 3 and Part 5. The full file is `azure-side/main.tf`.

Two notes on the Terraform:

* `azurerm` has no resource for Azure Migrate projects, so the project is created in the portal. The original uses a `null_resource` as a reminder, which requires `hashicorp/null` in `required_providers`.
* Add `allow_nested_items_to_be_public = false` to the cache storage account.

**Run on:** your PC.

```bash
cd ../azure-side
terraform init
terraform plan -out=tfplan
terraform apply tfplan
terraform output
```

**Create the Azure Migrate project:** portal → **Azure Migrate** → **Create project** → resource group `rg-migrate-source-<yourname>`, name `migrate-project-<yourname>`, geography **United States**.

### Part 3: Deploy the discovery appliance

1. Azure Migrate → **Servers, databases and web apps** → **Discover** (Assessment tools).
2. *Are your servers virtualized?* **Physical or other (AWS, GCP, Xen, etc.)**. Target: **Azure VM**.

   <img src="images/part3-target-region-locked.png" alt="Discover page with the target region locked to East US" width="650">
3. Name the appliance `appliance-migrate-<yourname>` → **Generate key**. Save the project key in a password manager.
4. Provision the appliance VM with Terraform (Windows Server 2022, its own NIC, NSG, and public IP). Restrict the NSG's RDP rule to your IP. Use `Standard_D4als_v7`: it has the same 4 vCPUs and 8 GB as the lab's `Standard_A4_v2`, which had no capacity in East US (see Troubleshooting).
5. **Run on:** discovery appliance (RDP). This is `vm-mig-appl-<yourname>`, not the EC2 instance or the replication appliance. Connect to its public IP (`terraform output appliance_public_ip` in `azure-side`) as user `migrateadmin`. Inside the RDP session, download the installer from the portal's Discover page and extract it. Run it on the appliance VM, not on your own PC: the PowerShell prompt should show `C:\Users\migrateadmin`. From an Administrator PowerShell window:

   ```powershell
   cd "C:\Users\migrateadmin\Downloads\AzureMigrateInstaller"
   Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
   .\AzureMigrateInstaller.ps1
   ```

   When you connect, the RDP client warns about the appliance's self-signed certificate. Click **Yes**.

   <img src="images/part3-rdp-certificate-warning.png" alt="RDP certificate warning" width="650">

   | Prompt | Answer |
   |---|---|
   | Scenario | `3`: Physical or other (AWS, GCP, Xen, etc.) |
   | Cloud | `1`: Azure Public |
   | Connectivity | `1`: Public endpoint |
   | Continue? | `Y` |
   | Remove Internet Explorer? | `N`. Answering `Y` reboots the VM. |

   The install takes several minutes and ends with one warning about Internet Explorer, which you can ignore.

   <img src="images/part3-installer-scenario-prompt.png" alt="Installer scenario prompt" width="650">

   <img src="images/part3-installer-cloud-connectivity-prompts.png" alt="Installer cloud and connectivity prompts" width="650">

   <img src="images/part3-installer-ie-prompt.png" alt="Installer Internet Explorer prompt" width="650">

   <img src="images/part3-installer-completed-with-warning.png" alt="Installer finished with the Internet Explorer warning" width="650">

6. **Run on:** discovery appliance (RDP). Steps 6, 7, 9, 10 and 11 all happen in its configuration manager. Open it in **Edge** at `https://appl-<yourname>:44368` (the appliance's `computer_name`) and accept the self-signed certificate warning. The desktop shortcut may open Internet Explorer, which the configuration manager doesn't support.
7. **Register the appliance:**
   1. Run **Set up prerequisites**. If **Check connectivity to Azure** fails on the first run, wait a minute and click **Rerun prerequisites**; the services are often still starting.
   2. Paste the project key and click **Verify**. The appliance then updates itself, which can take 10 to 15 minutes on a 4 vCPU VM. Don't refresh the page while it runs.
   3. Click **Login**, enter the device code at `https://microsoft.com/devicelogin`, and sign in. You can enter the code on your own PC.
   4. Expect **The appliance has been successfully registered**. Azure requires MFA for this sign-in, and new tenants with security defaults turned on may block it. If you see `AADSTS530035` or an MFA error, see Troubleshooting. After any change, click **Logout** and **Login** again; **Retry** reuses the old sign-in.

   Once registered, you no longer need the project key on the appliance. Delete any copy you saved in a local file.

   <img src="images/part3-prerequisites-passed.png" alt="Prerequisites passed" width="650">

   <img src="images/part3-appliance-registered.png" alt="Appliance registered, with the project key and email blurred" width="650">
8. **Open WinRM (port 5985) to the EC2 instance.** Discovery fails until both firewalls allow it:
   * **AWS security group:** add an inbound rule for TCP 5985 from the appliance's public IP only (`<appliance-ip>/32`), then run `terraform apply` in `aws-side`.
   * **Windows Firewall on the EC2 instance:** the built-in WinRM rule for the Public profile only accepts the local subnet.

     **Run on:** EC2 instance (RDP). Connect as `Administrator` and run, in an Administrator PowerShell window:

     ```powershell
     Enable-PSRemoting -SkipNetworkProfileCheck -Force
     Set-NetFirewallRule -Name "WINRM-HTTP-In-TCP-PUBLIC" -RemoteAddress Any
     ```

   * **Test the port.** **Run on:** discovery appliance (RDP), not your PC or the EC2 instance. The security group only admits the appliance:

     ```powershell
     Test-NetConnection <ec2-public-ip> -Port 5985
     ```

     `TcpTestSucceeded : True` means the path is open. The ping line fails because AWS blocks ping; ignore it.

     <img src="images/part3-winrm-test-from-appliance.png" alt="WinRM test from the appliance succeeds" width="650">
9. **Add credentials:** source type **Windows Server**, friendly name `ec2winadmin`, username `Administrator`, and the EC2 password. You don't need the AWS access key credential from the original lab.
10. **Add discovery source:** the EC2 **public** IP (there is no VPN), mapped to `ec2winadmin`. Leave the HTTPS slider off so WinRM can use HTTP 5985. Leave the port as `5986/5985`; the appliance tries HTTPS first and then HTTP. Wait for **Validation successful**.

    <img src="images/part3-credentials-and-discovery-source.png" alt="Credentials and discovery source added" width="650">

    <img src="images/part3-discovery-validation-successful.png" alt="Discovery source validated" width="650">
11. **Start discovery.** Leave software inventory and dependency analysis on. The server appears under **Discovered servers** in the project in 5 to 15 minutes.

    <img src="images/part3-discovery-initiated.png" alt="Discovery initiated" width="650">

### Part 4: Assess

1. Azure Migrate → **Assess** → **Azure VM**.
2. Settings: target location **East US**, storage type **Automatic**, sizing **Performance based**, reserved instances **None**.

   <img src="images/part4-migration-preference-migrate.png" alt="Migration preference set to Migrate" width="650">
3. Create a group named `aws-ec2-group` containing the EC2 instance → **Create assessment**.

   <img src="images/part4-create-assessment-add-workloads.png" alt="Adding the EC2 workload to the assessment" width="650">

   <img src="images/part4-assessment-review.png" alt="Assessment settings before creating it" width="650">
4. Review:
   * **Azure readiness:** expect **Ready for Azure**
   * **Recommended size:** likely `Standard_B2s` for a lightly loaded t3.medium
   * **Monthly cost estimate**

   <img src="images/part4-assessment-list-ready.png" alt="Assessment list showing Ready" width="650">

   <img src="images/assessment-ready.png" alt="Assessment results" width="650">

Performance based sizing needs collected performance history. Assessments run minutes after discovery have low confidence ratings. In a real project, collect at least a week of data first.

Skip **Create wave**. Wave planning is for coordinating many servers.

### Part 5: Deploy the replication appliance and replicate

1. Provision a second Windows Server 2022 VM with Terraform for the replication appliance, also `Standard_D4als_v7` with the Generation 2 image `2022-datacenter-g2`. If your subscription's regional vCPU quota is 4, see the quota rows in Troubleshooting before you apply. Its NSG must allow **TCP 443 and 9443 inbound from the EC2 public IP**. The original allowed 443 from anywhere and omitted 9443, which carries the replication data.
2. Azure Migrate → **Migration and modernization** → **Discover** → *Physical or other* → target region **East US** → **Create resources**.
3. **Run on:** replication appliance (RDP). This is `vm-mig-repl-<yourname>`, user `replicationadmin`, at `terraform output replication_appliance_public_ip`. Download the replication appliance installer onto it, run it, and register it with the project and `rsv-migrate-<yourname>`.

   These screenshots show the configuration manager at `https://localhost:44368` on the replication appliance, in order:

   <img src="images/part5-replication-prerequisites-passed.png" alt="Prerequisites passed" width="650">

   <img src="images/part5-appliance-components.png" alt="Appliance components" width="650">

   <img src="images/part5-connectivity-nat-ip.png" alt="Connectivity set to NAT IP with the appliance's public IP" width="650">

   <img src="images/part5-replication-appliance-registered.png" alt="Appliance registered with the vault, with the email blurred" width="650">

   <img src="images/part5-no-vcenter.png" alt="No vCenter checkbox selected" width="650">

   <img src="images/part5-physical-server-credentials.png" alt="Physical server credentials added" width="650">

   <img src="images/part5-add-physical-server.png" alt="Adding the EC2 public IP as a physical server" width="650">

   <img src="images/part5-physical-server-validated.png" alt="EC2 server validated on the replication appliance" width="650">

   <img src="images/part5-appliance-configuration-completed.png" alt="Appliance configuration completed" width="650">
4. **Install the Mobility service on the EC2 instance.** **Run on:** EC2 instance (RDP) for the installer, and replication appliance (RDP) for the configuration manager. Install it either through push installation from the replication appliance using the Administrator credential, or manually with the installer and the registration passphrase from the configuration server.

   <img src="images/part5-mobility-config-source-input.png" alt="Agent config input pasted into the appliance" width="650">

   <img src="images/part5-mobility-agent-registered.png" alt="Mobility agent registered with the appliance" width="650">
5. **Replicate:**

   | Setting | Value |
   |---|---|
   | Virtualized? | Physical or other |
   | Appliance | The **replication** appliance (not the discovery appliance) |
   | Machine | `ec2-migrate-source-<yourname>` |
   | Resource group | `rg-migrate-target-<yourname>` |
   | Cache storage | `stmigrate<yourname>` |
   | Network | `vnet-migrate-<yourname>` / `snet-migrate` |
   | Size | Assessment recommendation |
   | Tags | `project = azure-migrate-lab` |

   <img src="images/part5-replicate-target-settings.png" alt="Replicate wizard target settings" width="650">

   <img src="images/part5-enable-replication-job.png" alt="Enable replication job started" width="650">

6. Monitor **Replicating machines**. Initial replication of a 30 GB disk takes about 30 to 45 minutes. Wait for **Protected**.

   <img src="images/part5-enable-replication-success.png" alt="Enable replication job with every step successful" width="650">

   <img src="images/replication-protected.png" alt="Server replication showing Protected and Healthy" width="650">

### Part 6: Test migration and cutover

**Test migration**

1. Replicating machines → your instance → **Test migration**.
2. Ideally choose a **separate, isolated VNet**. A test VM in the same network as production can cause hostname and IP conflicts.
3. Once the test VM boots, verify it (RDP, services, event logs), then click **Clean up test migration**.

   <img src="images/part6-test-migration.png" alt="Test failover job completed" width="650">

   <img src="images/part6-test-vm-hostname.png" alt="Run command on the test VM printing the source hostname" width="650">

**Cutover**

1. Replicating machines → your instance → **Migrate**.
2. *Shut down machines before migration?* In production, choose **Yes**. Stopping the source guarantees the final sync captures every write and prevents two live copies (split brain). In this lab, **No** is acceptable because there is no application data.
3. Wait 5 to 10 minutes for the VM to appear in `rg-migrate-target-<yourname>`.

   <img src="images/part6-migration-job.png" alt="Migration (failover) job completed" width="650">

**Verify the migrated VM**

**Run on:** your PC.

```bash
TGT_RG="rg-migrate-target-<yourname>"
NIC="$(az network nic list -g "$TGT_RG" --query "[0].name" -o tsv)"
IPCFG="$(az network nic show -g "$TGT_RG" -n "$NIC" --query "ipConfigurations[0].name" -o tsv)"

az network public-ip create -g "$TGT_RG" -n pip-migrated-vm --sku Standard
az network nic ip-config update -g "$TGT_RG" --nic-name "$NIC" -n "$IPCFG" \
  --public-ip-address pip-migrated-vm
az network nic update -g "$TGT_RG" -n "$NIC" \
  --network-security-group "nsg-migrate-target-<yourname>"

az network public-ip show -g "$TGT_RG" -n pip-migrated-vm --query ipAddress -o tsv
```

**Run on:** migrated Azure VM (RDP). Connect to the public IP the last command printed, not the EC2's IP, as `Administrator` with the source password. Confirm the hostname and OS version match the EC2 instance.

**Post migration:** uninstall the Mobility service, confirm the Azure VM agent is running, remove AWS specific tooling (EC2Launch, SSM Agent), and stop replication.

---

## Validation

| # | Check | How | Expected result |
|---|---|---|---|
| 1 | Source running | `aws ec2 describe-instances --filters Name=tag:project,Values=azure-migrate-lab --query "Reservations[].Instances[].State.Name"` | `running` |
| 2 | Disk encrypted | `aws ec2 describe-volumes --filters Name=attachment.instance-id,Values=<id> --query "Volumes[].Encrypted"` | `true` |
| 3 | Appliance registered | Azure Migrate → Appliances | Discovery appliance connected |
| 4 | Discovery | Azure Migrate → Discovered servers | EC2 instance listed |
| 5 | Assessment | Assessment → Azure readiness | **Ready for Azure** |
| 6 | Replication | Replicating machines | Status **Protected** |
| 7 | Test migration | Test VM boots, then cleanup | Test VM deleted, status back to Protected |
| 8 | Cutover | `az vm list -g rg-migrate-target-<yourname> -o table` | Migrated VM listed |
| 9 | Workload identity | RDP to the migrated VM | Same hostname, OS version, and credentials as the source |

### Proof of completion

<!-- Replace these with your own screenshots -->
| Discovered server | Assessment: Ready for Azure |
|---|---|
| <img src="images/discovered-server.png" alt="Discovery" width="400"> | <img src="images/assessment-ready.png" alt="Assessment" width="400"> |

| Replication: Protected | Server boots in Azure with the source hostname |
|---|---|
| <img src="images/replication-protected.png" alt="Replication" width="400"> | <img src="images/part6-test-vm-hostname.png" alt="Hostname check on the Azure VM" width="400"> |

---

## Security Review

| # | Finding | Risk | Fix |
|---|---|---|---|
| 1 | Terraform creates a long lived AWS IAM access key, and its secret is stored in plain text in `terraform.tfstate` | **High.** Anyone who gets the state file gets working AWS credentials. In the documented flow, discovery used OS credentials over WinRM, so the key was never needed. | Remove the IAM user, access key, snapshot policy, and instance profile. If a key is ever required, issue it outside Terraform, scope it tightly, and delete it after the lab. |
| 2 | Administrator password in `terraform.tfvars` (with a sample value in the lab) and in EC2 `user_data` | **High.** `user_data` can be read by anyone with `ec2:DescribeInstanceAttribute` and from inside the instance through IMDS. The password also lands in state. | Use an EC2 key pair and `aws ec2 get-password-data`, or store credentials in Secrets Manager or Key Vault. Never commit `.tfvars`. |
| 3 | RDP open to `0.0.0.0/0` on four machines (EC2, both appliances, migrated VM) | **High.** Internet facing RDP is one of the most attacked services. | Restrict to your IP `/32`. In production use Azure Bastion and AWS Systems Manager Fleet Manager. |
| 4 | WinRM over HTTP across the internet with an Administrator credential | **Medium.** NTLM protects the credential exchange, but the management channel is exposed to the internet. | Restrict WinRM to the appliance IP, prefer HTTPS 5986, and in production run discovery over a site to site VPN. |
| 5 | Replication traffic on public endpoints; replication appliance 443 open to anyone | **Medium.** | Allow 443 and 9443 only from the source IP. In production use VPN or ExpressRoute with Azure Migrate private endpoint connectivity. |
| 6 | EBS root volume unencrypted (`encrypted = false`) | **Medium.** | `encrypted = true`. Azure managed disks are encrypted at rest by default. |
| 7 | IMDSv1 allowed on EC2 | **Medium.** IMDSv1 is the path abused in SSRF credential theft. | `metadata_options { http_tokens = "required" }` |
| 8 | Lab Terraform runs with a long lived IAM user | **Medium.** | Use IAM Identity Center short lived sessions and delete the access key afterward. |
| 9 | Local state files hold credentials and IPs | **Medium.** | Remote backends and a `.gitignore` (see Lab 04). |
| 10 | Appliances sized at 4 vCPU, 8 GB (`Standard_D4als_v7`, the same specs as the lab's `Standard_A4_v2`) | **Low** (reliability). Microsoft documents 8 vCPUs and 16 GB RAM for the appliances. The discovery appliance stayed at 4 vCPU. The replication appliance failed its CPU check at that size and had to move to `Standard_F8as_v7` (8 physical cores) after upgrading to Pay-As-You-Go. | Size both appliances to the documented requirements after requesting a quota increase. The replication appliance counts physical cores, so use a size with 1 vCPU per core, such as `Standard_F8as_v7`. |
| 11 | Cutover without shutting down the source | **Medium** (data integrity) in production. | Shut down the source at cutover and keep it stopped, not deleted, until the Azure VM is signed off. |
| 12 | The original lab disables soft delete on the Recovery Services vault | **Low** for a lab. Azure now blocks this on new vaults (see Troubleshooting). | Keep soft delete enabled. This configuration sets `soft_delete_enabled = true`. |

---

## Corrections to the Original Lab

| # | Original statement | Correction |
|---|---|---|
| 1 | "Agentless: nothing is installed on the EC2 instance" | AWS migrations are **agent based**. The Mobility service is installed on the source by push install or manually. Agentless replication exists only for VMware and Hyper-V. |
| 2 | Azure Migrate uses the IAM access key and EBS snapshots | The physical/other path discovers over WinRM with OS credentials and replicates through the Mobility service. The IAM key was entered as a "Windows Server" credential but mapped to nothing. |
| 3 | IAM user with `AmazonEC2FullAccess` and `AmazonVPCFullAccess` can run the AWS Terraform | Those policies cannot create IAM users, roles, policies, or access keys, so `apply` fails on the IAM resources. Attach `IAMFullAccess` (or a scoped IAM policy) before you run `apply`, or remove the IAM resources (finding 1). |
| 4 | "Expect 10 resources to add" (AWS side) | The configuration defines 14 resources. |
| 5 | Architecture places the Migrate project, storage, and vault in the target RG | Terraform puts the storage, vault and appliances in `rg-migrate-<yourname>`. The Migrate project goes in `rg-migrate-source-<yourname>`, which you create in the portal. |
| 6 | Appliance VM commands use `vm-migrate-appliance` and output `appliance_public_ip` | Terraform names it `vm-mig-appl-<yourname>`, and neither the `appliance_public_ip` output nor the `appliance_admin_password` variable is defined. |
| 7 | Security group allows 443 and 3389 | Discovery needs WinRM (5985/5986) inbound on the source. Replication needs 443 **and 9443** inbound on the replication appliance. |
| 8 | Step 5C: select `appliance-migrate-<yourname>` when replicating | Select the **replication** appliance. The discovery appliance does not replicate. |
| 9 | Teardown step 3: delete the appliance VM "created via CLI" | The appliance is in Terraform, so `terraform destroy` removes it. |
| 10 | Standard_A4_v2 meets appliance requirements | It is below Microsoft's documented minimums (finding 10). |
| 11 | Set `soft_delete_enabled = false` so `terraform destroy` can delete the vault | Azure rejects this on new vaults with `BMSUserErrorDisablingSoftDeleteStateNotAllowed`. Set it to `true`. Soft delete doesn't block deleting a vault that has no backup items, so teardown still works. |

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `invalid value for name (cannot begin with sg-)` | AWS reserves the `sg-` prefix | Drop the hyphen: `sgmigrate-source-<yourname>` |
| `collecting instance settings: empty result` | AMI ID is not valid in the region | Use the `aws_ami` data source or the lookup command in Part 1 |
| `AccessDenied ... no identity-based policy allows the iam:CreateRole action` (also `iam:CreatePolicy` and `iam:CreateUser`) | The Terraform user has only `AmazonEC2FullAccess` and `AmazonVPCFullAccess`, and neither covers IAM | Sign in as root or an admin, open IAM → Users → `terraform-migrate-lab` → **Add permissions**, and attach `IAMFullAccess`. The user should now list three policies. Rerun `terraform apply`; resources that already exist are kept. Alternatively, remove the IAM resources (finding 1) |
| `UnauthorizedOperation ... ec2:CreateVpc ... explicit deny in a service control policy` | The account is in an AWS Organization whose SCP blocks EC2 in that region. Admin rights inside the account can't override an SCP | Find an allowed region: `aws ec2 describe-vpcs --region <region>` returns the same SCP error in a blocked region. Set `aws_region` and a matching `windows_ami` in `terraform.tfvars`. In this lab only `us-east-2` was allowed. To change the policy itself, contact whoever manages the Organization |
| `azurerm_migrate_project` not supported | No such resource in `azurerm` | Create the project in the portal; keep the `null_resource` reminder and add `hashicorp/null` |
| `BMSUserErrorDisablingSoftDeleteStateNotAllowed` on `azurerm_recovery_services_vault.main` | Azure turns on enhanced security for new Recovery Services vaults, which blocks turning soft delete off. Terraform creates the vault and then fails when it tries to set `soft_delete_enabled = false`, so the vault exists in Azure but not in Terraform state | In `azure-side/main.tf`, change `soft_delete_enabled` from `false` to `true`. Then import the vault so the next `apply` doesn't try to create it again: `terraform import azurerm_recovery_services_vault.main /subscriptions/<subscription-id>/resourceGroups/<resource-group>/providers/Microsoft.RecoveryServices/vaults/rsv-migrate-<yourname>`. `terraform plan` should then report no changes. Soft delete only covers backup items, so replication and teardown work the same |
| `unable to assume default computer name "computer_name" can be at most 15 characters, got 18` on `azurerm_windows_virtual_machine.appliance` | Without `computer_name`, the provider uses the VM name as the Windows hostname. Windows limits hostnames to 15 characters, and `vm-mig-appl-<yourname>` is longer | Keep the VM name and add `computer_name = "appl-${var.yourname}"` to the resource. The replication appliance already does this with `repl-${var.yourname}`. Keep `<yourname>` to 10 characters or fewer so the hostname fits |
| `OperationNotAllowed: The specified disk size 80 GB is smaller than the size of the corresponding disk in the VM image: 127 GB` | The lab sets the discovery appliance OS disk to 80 GB, but the Windows Server 2022 Datacenter image ships with a 127 GB disk, and Azure can't shrink it | Set `disk_size_gb = 127` in the appliance's `os_disk` block, or remove the line to use the image default. The replication appliance already uses 127 |
| `SkuNotAvailable: The requested VM size ... Standard_A4_v2 is currently not available in location 'eastus'` | Azure has no spare capacity for that size in the region | Change `size` to `Standard_D4als_v7`. It has the same 4 vCPUs and 8 GB as `Standard_A4_v2`. To see which sizes your subscription can use, run `az vm list-skus --location eastus --size Standard_D --output table`. Check your vCPU quota with `az vm list-usage --location eastus --output table`; a 4 vCPU regional limit rules out the 8 vCPU size Microsoft documents |
| `BadRequest: The selected VM size 'Standard_D4als_v7' cannot boot Hypervisor Generation '1'` | v7 VM sizes only boot Generation 2 images. The lab's image SKU `2022-Datacenter` is Generation 1 | In `source_image_reference`, change `sku` to `2022-datacenter-g2`. It's the same Windows Server 2022 Datacenter OS built for Generation 2. Use it for the replication appliance too |
| `OperationNotAllowed: Operation could not be completed as it results in exceeding approved Total Regional Cores quota ... Current Limit: 4, Current Usage: 4` when creating the replication VM | The regional vCPU quota counts every VM that exists, including stopped (deallocated) ones. A free trial's limit of 4 fits only one 4 vCPU appliance | Request a quota increase to 8 (Portal → **Quotas** → **Compute** → East US → **Total Regional vCPUs**), or, on a free trial, delete the discovery appliance VM after discovery and assessment are done. Check usage with `az vm list-usage --location eastus --output table` |
| **New Quota Request** shows "Can't find quota details. Error loading the quota details. Error: {0}" | The subscription is a free trial, which can't request quota increases | Check with `az rest --method get --url "https://management.azure.com/subscriptions/<subscription-id>?api-version=2022-12-01" --query subscriptionPolicies`. A `quotaId` of `FreeTrial_2014-09-01` confirms it. Either upgrade to pay-as-you-go, which removes the spending limit, or delete the discovery appliance VM to free its vCPUs |
| `terraform destroy` fails: `Operation 'powerOff' is not allowed on VM ... since the VM is either deallocated or marked to be deallocated` | The azurerm provider powers a VM off before deleting it, and Azure rejects that for a VM that is already deallocated | Start the VM first (`az vm start -g <resource-group> -n <vm-name>`), then run the destroy again. To keep the VM deleted, comment out its resource block so the next `apply` doesn't recreate it |
| `terraform plan` shows `~ vm_agent_platform_updates_enabled = true -> false` on a VM you didn't change | Azure turns this setting on after the VM is created, and the config doesn't set it, so Terraform tries to revert it | Add `vm_agent_platform_updates_enabled = true` to the VM resource. The plan then shows no change |
| `az login` reports `AADSTS50076 ... you must use multi-factor authentication` and "No subscriptions found" | A plain `az login` skips tenants that require MFA. After the registration MFA changes, Terraform's `azurerm` provider fails the same way | Run `az login --tenant <tenant-id>` and complete the MFA prompt. Add `--use-device-code` if the browser doesn't prompt. Confirm with `az account show` |
| `DRInstaller.ps1` stops with "Aborting the installation, as atleast 600 GB free space is required to proceed" | The replication appliance caches replication data on C:, and the default 127 GB OS disk leaves about 104 GB free | Set the replication VM's `disk_size_gb` to `700` and run `terraform apply`. Azure resizes the disk while the VM is stopped, which drops your RDP session. Then extend C: in Windows with `Resize-Partition -DriveLetter C -Size (Get-PartitionSupportedSize -DriveLetter C).SizeMax` and run the installer again. A 700 GB Standard HDD bills at the 1 TB tier, about $40 a month |
| `DRInstaller.ps1` stops with "IIS URL Rewrite Module 2 installation failed. Aborting...", and a Windows Installer help window (`msiexec /Option <Required Parameter>`) opens | The script passes each installer path to `msiexec` without quotes. If the folder path has a space or parentheses, such as `Downloads\DRAppliance (2)\DRAppliance`, `msiexec` can't read the command and shows its help text instead | Copy the extracted files to a folder on C: with no spaces, such as `C:\DRAppliance`, and run the installer from there: `Copy-Item "<extracted-folder>\*" -Destination C:\DRAppliance -Recurse -Force`, then `cd C:\DRAppliance` and `.\DRInstaller.ps1`. Click **OK** on any open `msiexec` help windows first |
| `DRInstaller.ps1` still fails at URL Rewrite after moving to `C:\DRAppliance`, and running the `msiexec` line by hand returns exit code `1619` | The copy didn't finish, so `rewrite_amd64_en-US.msi` and other files are missing. Exit code 1619 means the installer package couldn't be opened | Wait for `Copy-Item` to return to the prompt, then check the file count with `(Get-ChildItem C:\DRAppliance).Count`. The package has 20 items. Copy again with `-Force` if any are missing |
| Replication appliance configuration manager (`https://localhost:44368`) shows `Memory and CPU validation failed`: "The server has only 4 CPU cores. We recommend 8 cores for best performance" | The ASR replication appliance needs 8 **physical** cores, not 8 vCPUs. A 4 vCPU size such as `Standard_D4als_v7` fails. So does `Standard_D8as_v7`, because most D-series sizes run 2 vCPUs per core, so 8 vCPUs is only 4 cores. A free trial subscription can't fix this, because it caps each region at 4 vCPUs and won't approve a quota increase | Upgrade the subscription to Pay-As-You-Go, then request East US quota under **Quotas** → **Compute**: Total Regional vCPUs to 16 and Standard Fasv7 Family vCPUs to 8. Change the replication VM `size` to `Standard_F8as_v7` (8 vCPUs on 8 cores, 32 GB) and run `terraform apply`. The VM resizes in place and keeps its disk and installed software. Avoid sizes with `p` in the name, such as `D8ps_v7`, because they're ARM and won't run this x64 image. Reload the page with F5 before you click **Retry**, or it shows the old result. An upgraded subscription can't go back to a free trial, so add a budget alert and destroy everything when you finish |
| **Update Components** on the replication appliance's **Appliance components** step shows "Failed to update appliance components" | The log at `C:\ProgramData\Microsoft Azure\Logs\ConfigManager\ApplianceOnboarding-Portal.log` shows the updater starting but gives no reason. The appliance isn't registered yet at this step | Click **Continue** and finish registration. The appliance installs Site Recovery updates on its own after it registers. If the versions are still old later, click **Update Components** again |
| `Test-NetConnection <ec2-public-ip> -Port 445` (or 135) returns `TcpTestSucceeded : False` after you open the ports, and `SourceAddress` shows the EC2's private IP, such as `10.0.1.14` | The test ran on the EC2 instance itself. Traffic to its own public IP goes out through AWS and comes back from the EC2's own address, which the security group doesn't allow | Run the test on the replication appliance VM. The security group only accepts the appliance's public IP, so that's the only machine where the result means anything |
| The **Execute migration** (Replicate) wizard shows "No records found" after you pick the replication appliance and `ec2-admin` | The replication appliance never validated the EC2 server. Its log at `C:\ProgramData\Microsoft Azure\Logs\ConfigManager\ApplianceOnboarding-Portal.log` shows "Unable to connect to server ... due to invalid credentials ... Access is denied", which means the saved password was wrong. A server that fails validation isn't kept in the server list | On the appliance, open `https://localhost:44368` → **Physical server details**. Click **Edit** on the credential, re-enter the EC2 Administrator password (test it over RDP first), then **Add server** again until the status shows **Success**. Wait about 15 minutes for discovery, then reopen the wizard. Don't use **Reset appliance**, because it removes the registration |
| **Enable replication** fails with error 322008: "Connectivity failure - Mobility service installation failed on the source machine (Name: IP: 10.0.1.14)" | Push install connects to the IP the server reports from its network card, which is the EC2 private IP. There's no VPN, so the appliance in Azure can't reach it, even with ports 445 and 135 open on the public IP | Install the Mobility agent by hand. On the appliance, copy `C:\Software\Agents\Microsoft-ASR_UA_<version>_Windows_GA_..._release.exe` to the EC2 instance (SMB to `\\<ec2-public-ip>\C$` works once 445 is open). On the EC2 instance, extract it with `/q /x:<folder>`, then run `.\UnifiedAgentInstaller.exe /Platform vmware /Silent /Role MS /CSType CSPrime /InstallLocation "C:\Program Files (x86)\Microsoft Azure Site Recovery"`. Paste the **Agent Config Input** it prints into the appliance's **Mobility service configuration details**, download the config file, copy it to the EC2 instance, and run `agent\UnifiedAgentConfigurator.exe /SourceConfigFilePath <file> /CSType CSPrime /CredentialLessDiscovery true`. In PowerShell, start each `.exe` with `.\` or `&` |
| `UnifiedAgentConfigurator.exe` fails with "Setup was unable to connect to Azure service". `C:\ProgramData\ASRSetupLogs\ASRUnifiedAgentConfigurator.log` shows HTTP 424 `ServerMachineWithSameBiosIdAlreadyExists` | The server was already added under **Physical server details** on the appliance, and a failed push replication item still points to that record. Azure won't register a second machine with the same BIOS ID | Stop replication on the failed item with **Stop replication and remove replication settings**, and delete the server row under **Physical server details** on the appliance. Then run the configurator again. When you install the agent by hand, don't also add the server under **Physical server details** |
| After you click **Test migration**, the Migration job page says "Passed invalid job id" and shows no results | The portal opens the job page before the job is registered. The test migration usually still started | Close the page. Open the auto-created vault (`<project>-MigrateVault-<number>` in `rg-migrate-source-<yourname>`) → **Site Recovery jobs** and look for the **Test failover** job. You can also check **Test migration status** on the server's replication page. Don't click Test migration again unless no job shows up after a few minutes |
| `az group delete -n rg-migrate-target-<yourname>` fails with `ScopeLocked` on a disk named `asrseeddisk-...` | Site Recovery puts a `CanNotDelete` lock (`ASR-Lock`) on the seed disk while the server is still replicating. Migrating doesn't remove it. Only stopping replication does | On the server's replication page, click **Stop replication** and wait for the job to finish. That removes the lock and the seed disk. Then run `az group delete` again. Don't delete the lock by hand, because the replication item stays behind and blocks deleting the vault later |
| Teardown: `terraform destroy` in `azure-side` fails to delete `rg-migrate-target-<yourname>` or the subnet, or `rg-migrate-source-<yourname>` is still there afterward | The target resource group holds the migrated VM, its disks, NIC and public IP, which Terraform didn't create, and that NIC sits in the Terraform subnet. `rg-migrate-source-<yourname>` was made by the portal, with the Migrate project and the auto-created vault, so Terraform never deletes it | Use this order instead: **Stop replication** and wait for it to finish, run `az group delete -n rg-migrate-target-<yourname> --yes`, then `az group delete -n rg-migrate-source-<yourname> --yes`, then `terraform destroy` in `azure-side` and `aws-side`. The soft-deleted key vault left behind is free and is purged after 90 days |
| `az network public-ip create` prints "[Coming breaking change] In the coming release, the default behavior will be changed..." about zones | This is a warning, not an error. Future CLI versions will make Standard public IPs zone-redundant by default | Ignore it. Check that the output shows `"provisioningState": "Succeeded"` and that the last command prints an IP address. Don't paste the full JSON into notes or screenshots, because it includes your subscription ID |
| **Test migration** fails at "Prerequisites check for test failover" with error 28075: "The core count limit for family standardBasv2Family in the location eastus was reached. Maximum limit: 0" | The target size (B2als_v2) is in a VM family that has 0 vCPU quota on this subscription. Having regional quota left isn't enough, because each family has its own limit too | On the replicating server, open **Compute and Network** → **Edit**, and change the target size to one in a family you already have quota for. The size list may not include v7 sizes. Run `az vm list-usage -l eastus -o table` to see which families have a limit above 0. On a new Pay-As-You-Go subscription, `Standard_D2as_v4` (DASv4 family, 2 vCPUs, 8 GB) usually works, while the v5 families often show 0. Save, then run Test migration again. Or request quota for the Basv2 family under **Quotas** → **Compute**. Check that your total regional vCPU quota still has 2 free |
| Can't find the replication appliance configuration manager after `DRInstaller.ps1` finishes. The Start menu only has **Azure Site Recovery Configurator**, which asks for a key file instead of the text key | The installer doesn't create a shortcut for the configuration manager. **Azure Site Recovery Configurator** is the older registration wizard, and the `PUBLIC;...` text key from the portal doesn't work in it | Cancel the wizard. On the appliance VM, open `https://localhost:44368` in Edge and continue past the certificate warning. That's where the text key goes |
| Appliance registration fails with insufficient privileges | Missing Entra ID role | Assign **Application Developer** to your account |
| `AzureMigrateInstaller.ps1` stops with "OS should be Windows Server 2019 and above. Aborting..." | The script ran on a Windows client PC, such as your laptop, instead of the appliance VM | Run it inside the RDP session on the appliance VM. The script refuses client editions of Windows, so nothing is installed on your PC; only a log file is left in `C:\ProgramData\Microsoft Azure\Logs` |
| **Check connectivity to Azure** fails the first time **Set up prerequisites** runs | The appliance services are still starting | Wait a minute and click **Rerun prerequisites**. Don't set up a proxy; the VM reaches Azure through its public IP |
| `AADSTS530035` ("You don't have access to this") when you log in to register the appliance | Microsoft Entra security defaults blocked the sign-in. It comes from the Microsoft Azure PowerShell app on a new, unregistered server in a datacenter | As a Global Administrator, open Entra ID → **Overview → Properties → Manage security defaults** and set it to **Disabled**. Wait a few minutes, then **Logout** and **Login** in the configuration manager. Turn security defaults back on when the lab is finished |
| "Failed to register the appliance": `Resource 'Servers-Discovery-ServerDiscovery' was disallowed by Azure: You are receiving this error because you tried to create, update or delete Azure resources without authenticating through MFA` | Azure requires MFA for sign-ins that create or change resources, and the sign-in token had no MFA claim. Turning on two-step verification for a personal Microsoft account (for example a Gmail-based login) didn't satisfy the check in this lab | Click **Logout** and **Login** after any change, because **Retry** reuses the old token. Then either sign in with a work account in your own tenant that has Entra MFA set up, or, as a Global Administrator, postpone Azure's MFA enforcement at `https://aka.ms/managemfaforazure`. If you postpone it, turn enforcement back on after the replication appliance is registered |
| `AADSTS50079` (you must set up MFA) after signing in as a new user | Per-user MFA is on for the account and no MFA method is registered yet | Go to `https://aka.ms/mfasetup` in a private window, sign in as that user, and add Microsoft Authenticator |
| `AADSTS900561: The endpoint only accepts POST requests. Received a GET request.` | A sign-in page was reloaded, reopened from an old link, or reached with the Back button | Close all sign-in tabs and private windows, open a new private window, and start again. For the appliance, click **Logout** and **Login** to get a new device code |
| Discovery source shows **Validation failed**, or times out (504) | Port 5985 is blocked by the AWS security group or by Windows Firewall on the EC2 instance, or the credential is wrong | Add an inbound TCP 5985 rule from the appliance's IP. On the EC2 instance, run `Enable-PSRemoting -SkipNetworkProfileCheck -Force` and `Set-NetFirewallRule -Name "WINRM-HTTP-In-TCP-PUBLIC" -RemoteAddress Any`. Test from the appliance VM with `Test-NetConnection <ec2-public-ip> -Port 5985`. A test from your own PC fails by design, because the rule only admits the appliance. Once the test passes, a remaining failure means the password doesn't match the EC2 Administrator password. Leave the port as `5986/5985` |
| Mobility service push install fails | WMI/SMB blocked, or bad credential | Install the Mobility service manually with the configuration server passphrase |
| Replication stuck at 0% | Source cannot reach the replication appliance on 9443, or cache storage problem | Open 9443 inbound on the appliance NSG from the EC2 IP; confirm the storage account is in the same subscription and region |
| Assessment shows low confidence | Too little performance history | Let the appliance collect longer, then recalculate |
| RDP to migrated VM fails | No public IP or NSG on its NIC | Attach both (Part 6) |
| Migrated VM has a new IP | Expected across clouds | Update DNS records |
| `terraform destroy` fails on the source RG | The portal created Migrate project is not in state, and azurerm will not delete a resource group containing unmanaged resources | Delete the Migrate project first (see Teardown) |
| Vault deletion fails: "vault is not empty" | Replicated items or registered servers remain | Stop replication, unregister the configuration server, then retry |

<details>
<summary>Screenshots of the errors above</summary>

The IAM user had only EC2 and VPC access, so Terraform couldn't create the IAM resources:

<img src="images/troubleshoot-iam-user-missing-iamfullaccess.png" alt="IAM user without IAMFullAccess" width="650">

Security defaults blocked the appliance sign-in (`AADSTS530035`):

<img src="images/troubleshoot-aadsts530035-details.png" alt="AADSTS530035 details" width="650">

Appliance registration failed because Azure requires MFA:

<img src="images/troubleshoot-registration-mfa-required.png" alt="Registration MFA error" width="650">

`az login` needed MFA and the `--tenant` flag (`AADSTS50076`):

<img src="images/troubleshoot-az-login-mfa-required.png" alt="az login MFA error" width="650">

The connectivity check failed on the first run of the prerequisites:

<img src="images/troubleshoot-connectivity-check-first-run.png" alt="Connectivity check first run" width="650">

Discovery validation failed before WinRM was open on both firewalls:

<img src="images/troubleshoot-discovery-validation-failed.png" alt="Discovery validation failed" width="650">

The free trial won't show quota details or accept an increase request:

<img src="images/troubleshoot-free-trial-quota-request.png" alt="Free trial quota request" width="650">

**Azure Site Recovery Configurator** asks for a key file, but the portal gives a text key that goes in the configuration manager instead:

<img src="images/troubleshoot-asr-configurator-wants-key-file.png" alt="Configurator asking for a key file" width="650">

The replication appliance failed the CPU check on a 4 core VM:

<img src="images/troubleshoot-replication-appliance-cpu-validation.png" alt="CPU validation failed" width="650">

**Update Components** failed before the appliance was registered:

<img src="images/troubleshoot-appliance-components-update-failed.png" alt="Component update failed" width="650">

</details>

---

## Teardown

Run in this order. Steps 2 through 5 delete resources permanently. **Run on:** your PC for every command; steps 1 and 2 are in the Azure portal.

1. **Stop replication:** Azure Migrate → Replicating machines → **Stop replication**. Wait for confirmation.
2. **Remove portal created resources:** delete the Azure Migrate project and unregister the configuration server from `rsv-migrate-<yourname>` (**Site Recovery infrastructure** → **Configuration servers**).
3. **Destroy the Azure staging environment** (this also removes both appliance VMs):

   ```bash
   cd azure-side && terraform destroy
   ```

4. **Delete the target resource group**, which holds the migrated VM (not tracked by Terraform):

   ```bash
   az group delete --name rg-migrate-target-<yourname> --yes
   ```

5. **Destroy the AWS environment:**

   ```bash
   cd ../aws-side && terraform destroy
   ```

6. **Verify both clouds:**

   ```bash
   az group list --query "[?contains(name,'migrate')].name" -o tsv                 # empty
   aws ec2 describe-instances --filters Name=tag:project,Values=azure-migrate-lab \
     --query "Reservations[].Instances[].State.Name"                                  # terminated or empty
   ```

7. **Delete any AWS access keys** created for the lab (IAM → Users → Security credentials).

---

## Lessons Learned

* **Know the tool's real architecture.** AWS migrations are agent based, and that one fact drives the port, credential, and firewall requirements.
* **Two clouds means two security models.** Security groups and NSGs both need the same least privilege thinking, and gaps on either side break the migration or expose it.
* **Run the test migration.** Here it failed on the first try because the chosen VM size's family had 0 vCPU quota. Finding that on a test VM cost nothing; finding it at cutover would have stalled the migration.
* **Assessments are only as good as their data.** Performance based sizing needs time to collect history.
* **IaC has limits.** Azure Migrate projects and appliance registration are still manual, so the README has to document those steps precisely.
* **Read the end of an AWS access error.** "No identity-based policy allows" means a missing permission you can attach. "Explicit deny in a service control policy" means an Organization rule that no one inside the account can override.
* **Credentials leak through side doors.** State files, `user_data`, and `.tfvars` all ended up holding secrets in the original design.

## Next Steps

* Replace public endpoints with a site to site VPN between the AWS VPC and the Azure VNet
* Migrate a server running a real application and validate it with smoke tests after cutover
* Use Azure Migrate dependency analysis to plan a multi server wave
* Apply Lab 05 governance (policy and budget) to the target resource group before cutover
* Onboard the migrated VM to Defender for Cloud and Azure Update Manager

---

## References

* [Migrate AWS VMs to Azure](https://learn.microsoft.com/azure/migrate/tutorial-migrate-aws-virtual-machines)
* [Discover AWS instances with Azure Migrate](https://learn.microsoft.com/azure/migrate/tutorial-discover-aws)
* [Migrate machines as physical servers](https://learn.microsoft.com/azure/migrate/tutorial-migrate-physical-virtual-machines)
* [Replication appliance requirements](https://learn.microsoft.com/azure/migrate/migrate-replication-appliance)
* [Support matrix: physical, AWS, and GCP migration](https://learn.microsoft.com/azure/migrate/migrate-support-matrix-physical-migration)
* [Azure Migrate appliance](https://learn.microsoft.com/azure/migrate/migrate-appliance)
* [AWS: Use IMDSv2](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-instance-metadata-service.html)