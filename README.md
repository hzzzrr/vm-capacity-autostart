# VM Capacity Auto-Start (cron + bash)

The project provides a demo solution when the region is capacity-constrained, it guarantees a fixed set of Azure VMs in a Resource Group are started before a deadline

When an on-demand start fails because the requested VM size has no capacity in
the zone, the solution automatically **falls back to an alternative SKU**
(a different capacity pool) and retries — so a developer seat is ready when the
user logs in, instead of failing with an allocation error. After hours the SKU
is rolled back to the original (cheaper) size.

This is an option of a broader capacity-assurance proposal: the lightest
possible form — Bash scripts triggered by `cron` on one small always-on VM,
dependency-free except for the Azure CLI, so it can be reviewed, audited, and run
anywhere. The same logic maps can be 1:1 to a managed host Azure Automation Runbook.

## Quick start (run a script by hand, for testing)

```bash
# 1. Sign in and select the subscription
az login
az account set --subscription "<SUBSCRIPTION_ID>"

# 2. Rehearse first (read-only: no VM is started or resized)
DRY_RUN=1 RG=<your-rg> WINDOW_SECONDS=300 RETRY_INTERVAL=10 \
  ./scripts/ensure-vm-capacity.sh

# 3. Real run (starts VMs; resizes on capacity failure)
RG=<your-rg> ./scripts/ensure-vm-capacity.sh
```

For a real deployment, use the automated (`terraform/`) or manual
(`DEPLOYMENT.md`) path above.

## Repository layout & file roles

## Architecture

```text
 Deployment time (once)                 Run time (every day, automatic)
 ─────────────────────────             ───────────────────────────────
 Terraform (IaC path)                   cron daemon on the management VM
   ├ management VM + identity             │  07:00  ── ensure-vm-capacity.sh ──┐
   ├ RBAC on the target RG                │                                    │ az vm start
   └ cloud-init ──┐                       │  20:00  ── restore-original-sku.sh ─┤ / deallocate
                  │ first boot            │                                    │ / resize
                  ▼                       ▼                                    ▼
            cloud-init                  (each run inspects state         Target RG:
              ├ install az CLI           and decides per VM)             developer-seat VMs
              ├ az login --identity
              ├ drop scripts to /opt/vm-autostart
              └ write /etc/cron.d/vm-autostart
```

```text
vm-capacity-autostart/
├── README.md                          # this file — overview & architecture
├── DEPLOYMENT.md                      # Detail MANUAL deployment guide (no Terraform)
├── scripts/
│   ├── ensure-vm-capacity.sh          # start VMs + SKU fallback chain
│   └── restore-original-sku.sh        # roll downgraded VMs back to original SKU
└── terraform/                         # AUTOMATED deployment (Infrastructure as Code)
    ├── README.md                      # Terraform usage, variables, caveats
    ├── versions.tf                    # provider requirements (azurerm)
    ├── variables.tf                   # input variables + defaults
    ├── main.tf                        # mgmt VM, network, identity, RBAC, cloud-init
    ├── outputs.tf                     # public IP, ssh command, identity id
    ├── cloud-init.yaml.tftpl          # first-boot config (az, scripts, cron, timezone)
    └── terraform.tfvars.example       # copy to *.auto.tfvars and fill in
```

| Layer | When | Role |
|-------|------|------|
| **Terraform** (or manual setup) | once | Create the management VM, its managed identity, least-privilege RBAC, and inject cloud-init. |
| **cloud-init** | first boot | Install `az`, sign in with the managed identity, place the scripts, write the cron schedule. |
| **cron** | daily | Trigger the two scripts on schedule (07:00 / 20:00). |
| **bash scripts** | per run | The actual logic: start VMs, fall back on capacity errors, roll back after hours. |


## What it does

| Script | Purpose |
|--------|---------|
| `scripts/ensure-vm-capacity.sh` | Start all target VMs before the deadline. On a capacity error, downgrade the SKU along a fallback chain and retry. |
| `scripts/restore-original-sku.sh` | Resize VMs that were downgraded back to their original SKU (after hours / weekends). |

## Two ways to deploy

| Path | Use when | Start here |
|------|----------|------------|
| **Automated (IaC)** | You want one command to stand up the whole thing and tear it down cleanly. | [`terraform/README.md`](terraform/README.md) |
| **Manual** | No Terraform in the environment, or you want to understand/perform each step by hand. | [`DEPLOYMENT.md`](DEPLOYMENT.md) |

Both produce the same result: a management VM that runs the two scripts on a cron
schedule using a managed identity scoped to the target resource group.

### How the fallback works

On a capacity-class failure (`AllocationFailed`, `SkuNotAvailable`,
`OverconstrainedAllocationRequest`, `ZonalAllocationFailed`, ...), the VM is
resized one step down a chain that deliberately crosses **independent capacity
pools**. The FALLBACK chain is only for demo purpose, the actual could be modified based on the customer's need.


| Current SKU | Next SKU |
|-------------|----------|
| `Standard_B2ms` / `B2s`      | `Standard_D2as_v5` |
| `Standard_B4ms` / `B4als_v2` | `Standard_D4as_v5` |
| `Standard_B8ms`              | `Standard_D8as_v5` |
| `Standard_B16ms`             | `Standard_D16as_v5` |
| `Standard_D2as_v5`           | `Standard_D2s_v5` |
| `Standard_D4as_v5`           | `Standard_D4s_v5` |
| `Standard_D2s_v5`            | `Standard_E2s_v5` |
| `Standard_D4s_v5`            | `Standard_E4s_v5` |
| ... (D8 / D16 -> E8 / E16)   | |

A cross-family resize requires the VM to be **deallocated first** — the script
handles this automatically. Before the first downgrade it records the original
SKU in a VM tag (`OriginalSku`) so the change can be rolled back.

## How it runs (scheduling)

In production both scripts run **automatically on a schedule** via `cron` on the
management VM — no human action per run. The deployment writes
`/etc/cron.d/vm-autostart`:

```cron
0 7  * * 1-5  root RG=<rg>  /opt/vm-autostart/ensure-vm-capacity.sh   >> /var/log/ensure-vm.log  2>&1
0 20 * * 1-5  root RG=<rg>  /opt/vm-autostart/restore-original-sku.sh >> /var/log/restore-vm.log 2>&1
```

Each run is **self-deciding** — the scripts inspect current state and act per VM:

| Script | Default schedule | Decision per VM, every run |
|--------|------------------|----------------------------|
| `ensure-vm-capacity.sh` | 07:00 Mon-Fri (one hour ahead of an 08:00 need) | already running → skip; deallocated → start; capacity failure → downgrade SKU and retry |
| `restore-original-sku.sh` | 20:00 Mon-Fri (after hours) | has `OriginalSku` tag **and is deallocated** → resize back to the original SKU and clear the tag; otherwise skip |

Manual invocation (`RG=<rg> ./ensure-vm-capacity.sh`) is only for testing,
demos, or a one-off catch-up — day-to-day operation needs no manual trigger.

> **Rollback depends on end-of-day deallocation.** `restore-original-sku.sh` only
> touches VMs that are already **deallocated** (it never stops a running VM). So
> a VM is rolled back to its cheaper SKU only if it was deallocated before the
> 20:00 run. If users leave VMs running, they stay on the (more expensive)
> fallback SKU until they are next deallocated. This is why the end-of-day
> procedure (`deallocate`, not `stop`) must be confirmed with the customer.

## Configuration

All settings are passed as environment variables:

| Variable | Default | Meaning |
|----------|---------|---------|
| `RG` | `my-resource-group` | Target resource group (**required**). |
| `WINDOW_SECONDS` | `3600` | Total retry window in seconds (run one hour ahead => 3600). |
| `RETRY_INTERVAL` | `120` | Seconds between retry rounds. |
| `MAX_NONCAP_FAILS` | `3` | Give up on a VM after this many consecutive non-capacity errors. |
| `DRY_RUN` | `0` | `1` = rehearse without starting / resizing. |

By default the script auto-discovers every VM in the resource group. To target a
fixed list, edit the `VMS=()` line in the script, e.g. `VMS=(vm01 vm02)`.

## Testing

Validate in three layers, from safe to real:

| Layer | Command | What it proves | Touches resources? |
|-------|---------|----------------|--------------------|
| 1. Syntax | `bash -n scripts/ensure-vm-capacity.sh` | No shell syntax errors | No |
| 2. Dry run | `DRY_RUN=1 RG=<rg> ./scripts/ensure-vm-capacity.sh` | VM discovery, state detection, loop flow | No (read-only) |
| 3. Real | `RG=<rg> ./scripts/ensure-vm-capacity.sh` | Actually starts; falls back on capacity failure | Yes (starts VMs) |

### Dry-run mode (`DRY_RUN=1`)

Dry run executes every **read-only** call for real (list VMs, query `PowerState`,
read SKU) but **skips every write** — `az vm start`, `deallocate`, and `resize`
are logged as `[DRY_RUN] ... skipped` and treated as success. Use it as a
zero-risk first check against a new environment (confirms RBAC, VM discovery, and
flow) without starting anything or incurring cost.

> **`DRY_RUN=1` always exits non-zero.** Because it never actually starts a VM,
> the final "all running?" check is never satisfied, so it exits 1. Do not use
> the dry-run exit code as a success signal — read the log for `[DRY_RUN] ...
> skipped` lines instead.

### Testing the fallback chain (fault injection)

A real start usually succeeds (the region has capacity), so the downgrade path is
never exercised. To test it, **inject a fake capacity failure** in a throwaway
copy of the script — this is fault injection, used only for testing, never
shipped.

1. Inject a switch that makes the **first** `az vm start` return the
   capacity-failure code (rc=2) when `SIMULATE_CAP_FAIL=1`:
   ```bash
   cp scripts/ensure-vm-capacity.sh /tmp/ensure-test.sh
   sed -i '/local vm="$1" err rc/a\  if [ "${SIMULATE_CAP_FAIL:-0}" = "1" ] && [ ! -f "$STATE_DIR/$vm.simfail" ]; then touch "$STATE_DIR/$vm.simfail"; log "  $vm SIMULATED capacity failure (test only)"; return 2; fi' /tmp/ensure-test.sh
   ```
2. To force **consecutive** rung skips, point the chain at SKUs that will fail
   the resize before reaching one that works (e.g. a capacity-restricted SKU,
   then a non-existent SKU, then a good one), then run:
   ```bash
   sudo SIMULATE_CAP_FAIL=1 RG=<rg> WINDOW_SECONDS=300 RETRY_INTERVAL=20 /tmp/ensure-test.sh
   ```

`SIMULATE_CAP_FAIL` only exists in the test copy — the shipped script does not
understand it. `sudo` mirrors cron, which runs as `root` (already signed in with
the managed identity).

**Validated result (westeurope, real run):** a start was forced to fail, the
script tagged `OriginalSku`, then walked the chain — `D2as_v5` failed (capacity
restricted), `D2s_v6` failed (invalid size), `D2s_v5` succeeded — and the VM
started on the third rung. This confirms the script **skips failed rungs** and
keeps descending until a SKU resizes successfully, instead of giving up on the
first failure.

## Requirements

- Azure CLI (`az`), signed in with a subscription selected.
- Bash 3.2+ (compatible with the version shipped on macOS).
- An identity with **Virtual Machine Contributor** on the target resource group
  (start, deallocate, resize, tag).
