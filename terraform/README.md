# Terraform — PoC

Provisions a small always-on **management VM** that runs the capacity scripts on a
schedule, authenticated by a **system-assigned managed identity** with
least-privilege RBAC on the target resource group. The VM is configured entirely
by **cloud-init** (installs the Azure CLI, drops the scripts into
`/opt/vm-autostart`, writes the cron schedule).

> **This is a Proof-of-Concept blueprint, not a production-hardened module.**
> It demonstrates the end-to-end logic (Terraform -> cloud-init -> cron -> bash)
> on the lightest possible footprint. For production, see *Boundary conditions &
> caveats* below — several items (single management VM, public IP, local state,
> no alerting) should be revisited, and at scale the same logic can be hosted
> on an **Azure Automation Runbook** (no VM to maintain).

## Prerequisites (environment dependencies)

- **Terraform** >= 1.5 and **Azure CLI**, signed in (`az login`) with the target
  subscription selected.
- An **existing target resource group** containing the developer-seat VMs.
- An **SSH public key** (e.g. `~/.ssh/id_rsa.pub`).
- Permission to **create role assignments** on the target RG (Owner or User
  Access Administrator).

## What it creates

Nine resources, all in a dedicated **management** resource group (the target RG
is only referenced):

| Resource | Purpose |
|----------|---------|
| Resource group (`mgmt_resource_group_name`) | Holds the management VM. |
| Virtual network (`10.42.0.0/24`) + subnet (`10.42.0.0/27`) | Minimal, standalone network (no peering). |
| Public IP (Standard, static) | SSH access to the management VM. |
| Network security group | Allows inbound SSH (22) only from `allowed_ssh_cidr`. |
| Network interface + NSG association | Connects the VM to the subnet. |
| Linux VM (`Standard_B1s`, Ubuntu 22.04) + system-assigned identity | Always-on host for cron. |
| Role assignment | `Virtual Machine Contributor` on the **target RG only** (least privilege). |

cloud-init then runs on first boot: sets the timezone, installs `az`,
`az login --identity`, drops the two scripts, and writes
`/etc/cron.d/vm-autostart` with the start (07:00) and rollback (20:00) schedules.

## What's in tfvars (variables)

Only two variables are **required** (no default); the rest fall back to the
defaults in `variables.tf` unless you override them. See
`terraform.tfvars.example`. Variables are auto-loaded from `terraform.tfvars` or
any `*.auto.tfvars` file (e.g. `poc.auto.tfvars`) — no `-var-file` needed.

| Variable | Default | Notes |
|----------|---------|-------|
| `target_resource_group_name` | — (**required**) | Existing RG whose VMs are started. |
| `ssh_public_key` | — (**required**) | Admin SSH public key content. |
| `location` | `westeurope` | Region for the **management** VM (not the dev seats). |
| `mgmt_resource_group_name` | `rg-vm-autostart-mgmt` | RG to create for the management VM. |
| `vm_size` | `Standard_B1s` | Size of the **management** VM (the cron host). |
| `admin_username` | `azureuser` | Admin user on the management VM. |
| `allowed_ssh_cidr` | `*` | Source allowed to SSH. **Restrict to your IP/jumpbox in production.** |
| `ensure_cron` | `0 7 * * 1-5` | Schedule for the start script. |
| `restore_cron` | `0 20 * * 1-5` | Schedule for the rollback script. |
| `vm_timezone` | `UTC` | Timezone cron runs in. Set e.g. `Europe/Berlin` for CET windows. |

> `vm_size` is the cheap **management** host, not the developer VMs. Dev-seat
> sizes live in the customer's target RG and are handled by the fallback chain
> (`next_sku()`) inside the scripts.

## Deployment method
 
```bash
cd terraform
cp terraform.tfvars.example poc.auto.tfvars   # then edit values

# poc.auto.tfvars is auto-loaded; no -var-file needed
terraform init      # download the azurerm provider (first time)
terraform plan      # preview: expect "9 to add, 0 to change, 0 to destroy"
terraform apply     # type 'yes' to create
```

`*.tfvars` (except the example) is gitignored — it contains your IP and public
key and must not be committed.

## After apply — verify

Terraform prints the public IP and a verify hint. cloud-init takes ~1-2 minutes
to finish on first boot.

```bash
ssh azureuser@<public-ip>

cloud-init status --wait              # wait until 'status: done'
timedatectl                           # confirm the timezone
cat /etc/cron.d/vm-autostart          # the two schedules
ls -l /opt/vm-autostart/              # the two scripts are present

az login --identity
az account show -o table              # user.type = servicePrincipal (systemAssignedIdentity)
az vm list -g <target-rg> -o table    # listing the target VMs confirms RBAC works

# Trigger a safe dry run now (read-only; does not start/resize anything).
# Use sudo to mirror cron, which runs the scripts as root.
sudo DRY_RUN=1 RG=<target-rg> /opt/vm-autostart/ensure-vm-capacity.sh
```

> **Login context note.** cloud-init runs `az login --identity` as **root**, and
> the cron jobs also run as **root**, so the *scheduled* runs are already
> authenticated. When you SSH in as `azureuser` and run `az account show` without
> first running `az login --identity`, you will see "Please run az login" — that
> only means *this* user has no session yet, not that the schedule is broken.
> Verify root's context with `sudo az account show -o table`.


## Boundary conditions & caveats

Known trade-offs of this PoC form. None are bugs; list them honestly to the
customer.

- **stop vs deallocate**: the fallback only triggers for VMs that were
  *deallocated*. A *stopped* VM keeps its host and starts without allocation.
- **Timezone**: cron runs in `vm_timezone` (default UTC). Convert the customer's
  local window (e.g. 08:00 CET) accordingly.
- **RBAC propagation**: the role assignment may take ~1 minute to be effective
  after `apply`.
- **Single management VM = single point of failure**: if it stops, no schedule
  runs. 
- **Public IP exposure**: the VM has a public IP for SSH. 
- **VNet address space is hardcoded** (`10.42.0.0/24`). The VNet is standalone
  (no peering) so overlap is harmless, but parameterize it to fit customer IPAM.
- **`PowerState=running` != application-ready**: no RDP/SSH probe. Add a TCP
  probe if "ready" must mean "reachable".
- **No failure alerting**: a sub-100% run only shows as exit code 1 in the log.
  Wire it to Azure Monitor / a notification channel.
- **Logs are not rotated**: `/var/log/ensure-vm.log` and `restore-vm.log` grow
  unbounded. Add `logrotate`.
- **Local Terraform state**: fine for a single operator; use a remote `azurerm`
  backend for team use.
- **`az` is installed via `curl | bash` at boot**: needs outbound internet and
  implies trusting the install script.
- **Cost**: the management VM runs 24/7 (~$10/mo for B1s); D/E fallback sizes
  cost ~30% more than B while in use (rolled back nightly).
- **Single target RG**: one RG per deployment. For many RGs use `for_each` (see
  the main capacity doc) or move to a Runbook.

## Updating the scripts later

Editing `../scripts/*.sh` changes the cloud-init `custom_data`, so a re-`apply`
**recreates the VM**. For an in-place update without recreation, `scp` the
scripts to `/opt/vm-autostart/` on the running VM instead.

## Teardown

```bash
terraform destroy     # removes the management VM, its network, and the role assignment
```

The target RG and its VMs are not affected.
