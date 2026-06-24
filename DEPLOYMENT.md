# Manual Deployment Guide — VM Capacity Auto-Start

This guide deploys `ensure-vm-capacity.sh` and `restore-original-sku.sh` as
scheduled `cron` jobs on a small, always-on **management VM**, using a
**Managed Identity** for authentication (no stored credentials).

- Audience: platform / IT operations engineers.
- Time required: ~30 minutes.
- Cost: one small management VM (e.g. `Standard_B1s`).

This file is the **manual path**:
- You create or reuse the management VM yourself
- You install Azure CLI yourself
- You copy the scripts yourself
- You add the cron schedule yourself

If you want Terraform to create the management VM, network, RBAC, cloud-init,
and cron wiring automatically, use `../terraform/README.md` instead.

---

## 1. Architecture

```text
                  (cron timer)
Management VM      ─07:00──▶  ensure-vm-capacity.sh---──┐ 
                                                        │  az vm start / deallocate / resize
Managed Identity   ──20:00──▶ restore-original-sku.sh ──┤  (RBAC scoped to one RG)
                                                    ▼
                                       Target RG: developer-seat VMs
```

- The **management VM** stays on 24/7 and hosts the cron daemon.
- Cron triggers each script on a schedule.
- The scripts call the Azure CLI, authenticated as the management VM's
  **system-assigned Managed Identity**.
- The identity is granted **Virtual Machine Contributor** on the **target**
  resource group only (least privilege).

> The management VM and the target VMs can be in different resource groups.
> Only the target RG needs the role assignment.

---

## 2. Prerequisites

- An Azure subscription and permission to create role assignments on the target
  resource group (Owner or User Access Administrator).
- The target resource group containing the developer-seat VMs.
- Knowledge of the end-of-day procedure for the target VMs (must be
  **deallocate**, not **stop** — see §10).

---

## 3. Provision a management VM manually

Use an existing always-on Linux VM, or create a minimal one:

```bash
# Variables — adjust to your environment
MGMT_RG="rg-vm-autostart-mgmt"
MGMT_VM="vm-autostart-mgmt"
LOCATION="westeurope"
TARGET_RG="rg-developer-seats"     # the RG whose VMs must start

az group create -n "$MGMT_RG" -l "$LOCATION"

az vm create \
  --resource-group "$MGMT_RG" \
  --name "$MGMT_VM" \
  --image Ubuntu2204 \
  --size Standard_B1s \
  --assign-identity \
  --admin-username azureuser \
  --generate-ssh-keys
```

`--assign-identity` creates a **system-assigned Managed Identity** for the VM.

---

## 4. Grant least-privilege RBAC

Assign **Virtual Machine Contributor** to the management VM's identity, scoped to
the **target** resource group:

```bash
# Principal (object) ID of the management VM's system-assigned identity
PRINCIPAL_ID=$(az vm show -g "$MGMT_RG" -n "$MGMT_VM" \
  --query "identity.principalId" -o tsv)

# Scope = target resource group
SUB_ID=$(az account show --query id -o tsv)
SCOPE="/subscriptions/$SUB_ID/resourceGroups/$TARGET_RG"

az role assignment create \
  --assignee-object-id "$PRINCIPAL_ID" \
  --assignee-principal-type ServicePrincipal \
  --role "Virtual Machine Contributor" \
  --scope "$SCOPE"
```

`Virtual Machine Contributor` permits start, deallocate, resize, and tag
operations on VMs in that RG — exactly what the scripts need, and nothing more.

---

## 5. Install the Azure CLI on the management VM

SSH into the management VM, then:

```bash
# Ubuntu / Debian
curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash

# Authenticate as the VM's Managed Identity (no secrets stored)
az login --identity

# Select the subscription if the identity can see more than one
az account set --subscription "<SUBSCRIPTION_ID>"
```

Verify access to the target RG:

```bash
az vm list -g "$TARGET_RG" \
  --query "[].{name:name, size:hardwareProfile.vmSize}" -o table
```

---

## 6. Copy the scripts to the VM

```bash
sudo mkdir -p /opt/vm-autostart
sudo cp ensure-vm-capacity.sh restore-original-sku.sh /opt/vm-autostart/
sudo chmod +x /opt/vm-autostart/*.sh
```

---

## 7. Validate before scheduling

Always run a **dry run** first (read-only — nothing is started or resized):

```bash
DRY_RUN=1 RG="$TARGET_RG" WINDOW_SECONDS=300 RETRY_INTERVAL=10 \
  /opt/vm-autostart/ensure-vm-capacity.sh
```

Expected: every VM is discovered, its power state is read, and each start is
reported as `[DRY_RUN] ... (skipped, treated as success)`.

Then do a small **real** test against one non-production VM:

```bash
RG="$TARGET_RG" /opt/vm-autostart/ensure-vm-capacity.sh
# When done testing, deallocate again to stop billing:
az vm deallocate -g "$TARGET_RG" -n <test-vm>
```

---

## 8. Set the timezone (cron follows the OS timezone)

`cron` has no timezone of its own — it fires according to the **VM's system
timezone**. Azure Linux VMs default to **UTC**, so `0 7 * * *` means 07:00 UTC.

Check the current timezone:

```bash
timedatectl | grep "Time zone"
```

Pick one approach:

- **Set the VM to the customer's timezone** (recommended — the OS handles
  daylight saving, and the cron hours below are local):
  ```bash
  sudo timedatectl set-timezone Europe/Berlin
  ```
- **Keep UTC** and convert the cron hours yourself. For 07:00 CET that is
  `0 6 * * 1-5` in winter (UTC+1) and `0 5 * * 1-5` in summer (UTC+2) — note the
  daylight-saving shift.

> The Terraform path sets this automatically via the `vm_timezone` variable.

---

## 9. Add the cron schedule

Edit the crontab for the user that ran `az login --identity`:

```bash
crontab -e
```

Add (developer seats must be ready by 08:00, so start one hour ahead at 07:00;
roll back the SKU after hours at 20:00 — **hours are in the timezone set in
step 8**):

```cron
# Ensure all VMs are started by 08:00 (begin at 07:00)
0 7 * * 1-5 RG=rg-developer-seats /opt/vm-autostart/ensure-vm-capacity.sh >> /var/log/ensure-vm.log 2>&1

# Roll back any downgraded VMs after hours (20:00)
0 20 * * 1-5 RG=rg-developer-seats /opt/vm-autostart/restore-original-sku.sh >> /var/log/restore-vm.log 2>&1
```

Cron field reference: `minute hour day month weekday`. `1-5` = Mon–Fri.

Verify the entries:

```bash
crontab -l
```

> **Why one hour ahead?** `WINDOW_SECONDS` (default 3600) is the retry window. If
> the first attempts hit capacity errors, the script keeps retrying and
> downgrading SKUs until the deadline, giving the region time to free capacity.

---

## 10. Important — `stop` vs `deallocate`

| End-of-day action | Billed | Host released | Next morning |
|-------------------|--------|---------------|--------------|
| `az vm stop` | Yes | No | Same host, **no new allocation** — this script does nothing. |
| `az vm deallocate` | No (disk only) | Yes | New allocation — **this is the scenario the script protects**. |

If users `stop` (rather than `deallocate`) their VMs overnight, the fallback path
will never trigger, because the start simply succeeds on the reserved host.
Confirm the end-of-day workflow uses **deallocate**.

---

## 11. Logging and monitoring

Logs are written to the files configured in the cron lines:

```bash
tail -f /var/log/ensure-vm.log
tail -f /var/log/restore-vm.log
```

Each line is timestamped. Recommended follow-ups (not included in this baseline):

- Ship logs to **Azure Monitor / Log Analytics** via the Azure Monitor Agent.
- Alert when a run ends with a non-zero exit code (not all VMs started).
- Rotate the log files with `logrotate`.

Exit codes:

| Code | Meaning |
|------|---------|
| `0` | All target VMs are running. |
| `1` | At least one VM is not running at the deadline (or no VMs found). |

---

## 12. Rollback and uninstall

- **Roll back SKUs manually** (e.g. before the scheduled 20:00 run):
  ```bash
  RG=rg-developer-seats /opt/vm-autostart/restore-original-sku.sh
  ```
  This only resizes VMs that are already **deallocated** and carry the
  `OriginalSku` tag; it never stops a running VM.

- **Remove the schedule**: `crontab -e` and delete the two lines.

- **Remove the role assignment**:
  ```bash
  az role assignment delete \
    --assignee-object-id "$PRINCIPAL_ID" \
    --role "Virtual Machine Contributor" \
    --scope "$SCOPE"
  ```

---

## 13. Troubleshooting

| Symptom | Likely cause | Action |
|---------|--------------|--------|
| `No VMs found in RG=...` | Wrong RG, or identity lacks read access | Check `RG`, verify the role assignment scope. |
| `start failed (non-capacity)` repeated | Permission / quota / parameter error | Read the logged error; confirm `Virtual Machine Contributor` and quota. |
| `resize ... failed` | VM not deallocated, or target SKU unavailable / Gen mismatch / Trusted Launch | Read the captured stderr in the log; pick a different fallback target. |
| Script exits immediately, "Another instance is already running" | A previous run is still active | Expected; or remove a stale `/tmp/ensure-vm-capacity.<RG>.lock` if the PID is gone. |
| Fallback never happens | VMs were `stop`-ped, not `deallocate`-d | See §10. |
| A VM's size is not in the fallback chain | SKU not covered by `next_sku()` | Add the SKU mapping in the `next_sku()` function. |

