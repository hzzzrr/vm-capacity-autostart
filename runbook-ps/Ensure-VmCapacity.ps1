<#
.SYNOPSIS
  Ensure the target VMs in a Resource Group are 100% started within a window;
  on capacity shortage, downgrade the SKU along a fallback chain and retry.
  Option 2 (Azure Automation Runbook), the PowerShell counterpart of the bash
  script ensure-vm-capacity.sh.

.DESCRIPTION
  - Authenticates with a System-Assigned Managed Identity (no secrets). The MI
    needs Virtual Machine Contributor on the target resource group.
  - If a start fails with a capacity-class error (AllocationFailed, etc.):
    deallocate -> tag OriginalSku -> resize down the chain (skipping any rung
    whose resize itself fails) -> start again.
  - Companion rollback: Restore-OriginalSku.ps1.

.PARAMETER ResourceGroup   Target resource group (required).
.PARAMETER VmNames         Specific VMs; empty = auto-discover all VMs in the RG.
.PARAMETER WindowSeconds   Total retry window, default 3600 (trigger one hour ahead).
.PARAMETER RetryInterval   Seconds between retry rounds, default 120.
.PARAMETER DryRun          Rehearse only; do not actually start/resize.

.NOTES
  In Azure Automation: import Az.Accounts / Az.Compute / Az.Resources, attach a
  Schedule (one hour before the must-be-available time).
#>

param(
    [Parameter(Mandatory = $true)] [string]   $ResourceGroup,
    [string[]] $VmNames = @(),
    [int]      $WindowSeconds = 3600,
    [int]      $RetryInterval = 120,
    [switch]   $DryRun
)

$ErrorActionPreference = 'Stop'
$ResourceGroup = $ResourceGroup.Trim()
$VmNames = @($VmNames | ForEach-Object { $_.Trim() } | Where-Object { $_ })

# ===== Fallback chain: B -> AMD Das_v5 -> Intel Ds_v5 -> Es_v5 =====
# (each is a separate quota family + separate capacity pool).
# Confirm the exact SKUs with the customer before adjusting.
$NextSku = @{
    'Standard_B2ms'      = 'Standard_D2as_v5'
    'Standard_B2s'       = 'Standard_D2as_v5'
    'Standard_B4ms'      = 'Standard_D4as_v5'
    'Standard_B4als_v2'  = 'Standard_D4as_v5'
    'Standard_B8ms'      = 'Standard_D8as_v5'
    'Standard_B16ms'     = 'Standard_D16as_v5'
    'Standard_D2as_v5'   = 'Standard_D2s_v5'
    'Standard_D4as_v5'   = 'Standard_D4s_v5'
    'Standard_D8as_v5'   = 'Standard_D8s_v5'
    'Standard_D16as_v5'  = 'Standard_D16s_v5'
    'Standard_D2s_v5'    = 'Standard_E2s_v5'
    'Standard_D4s_v5'    = 'Standard_E4s_v5'
    'Standard_D8s_v5'    = 'Standard_E8s_v5'
    'Standard_D16s_v5'   = 'Standard_E16s_v5'
}

$CapacityErrorPattern = 'AllocationFailed|SkuNotAvailable|OverconstrainedAllocationRequest|ZonalAllocationFailed|OutOfCapacity'

# Use host output so helper-function logs do not get captured into return values.
function Write-Log { param([string]$Msg) Write-Host ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg) }

function Get-VmPowerState {
    param([string]$Name)
    $s = Get-AzVM -ResourceGroupName $ResourceGroup -Name $Name -Status
    ($s.Statuses | Where-Object { $_.Code -like 'PowerState/*' } | Select-Object -First 1).Code
}

function Get-VmSku {
    param([string]$Name)
    (Get-AzVM -ResourceGroupName $ResourceGroup -Name $Name).HardwareProfile.VmSize
}

# Returns: 0=success 2=capacity failure 1=other failure
function Invoke-VmStart {
    param([string]$Name)
    if ($DryRun) { Write-Log "  [DryRun] would run: Start-AzVM $Name (skipped, treated as success)"; return 0 }
    try {
        Start-AzVM -ResourceGroupName $ResourceGroup -Name $Name -ErrorAction Stop | Out-Null
        return 0
    }
    catch {
        $err = $_.Exception.Message
        if ($err -match $CapacityErrorPattern) {
            Write-Log "  $Name start failed (capacity): $($Matches[0])"
            return 2
        }
        Write-Log "  $Name start failed (non-capacity): $($err.Substring(0, [Math]::Min(300, $err.Length)))"
        return 1
    }
}

# Deallocate (required before a cross-family resize) -> tag OriginalSku ->
# walk DOWN the chain until a resize succeeds, skipping any rung whose resize
# fails. Returns $true as soon as one rung resizes successfully; $false if the
# chain is exhausted with no success.
function Invoke-Downgrade {
    param([string]$Name)
    $cur  = Get-VmSku -Name $Name
    $next = $NextSku[$cur]
    if (-not $next) { Write-Log "  $Name current SKU=$cur has no fallback target; skipping"; return $false }

    if ($DryRun) { Write-Log "  [DryRun] would deallocate + resize $cur -> $next (skipped)"; return $true }

    try {
        # Deallocate first (cross-family resize requires the Deallocated state).
        Stop-AzVM -ResourceGroupName $ResourceGroup -Name $Name -Force -ErrorAction Stop | Out-Null

        # Tag the original SKU on the first downgrade, via the generic tag API.
        # NOTE: Update-AzVM is avoided for tagging because the full VM PUT can fail
        # with "Operation 'Enabling zone movement' is not supported" on some
        # regions/subscriptions. Update-AzTag patches tags only.
        $vm = Get-AzVM -ResourceGroupName $ResourceGroup -Name $Name
        if (-not $vm.Tags.ContainsKey('OriginalSku')) {
            Write-Log "  $Name writing tag OriginalSku=$cur"
            Update-AzTag -ResourceId $vm.Id -Tag @{ 'OriginalSku' = $cur } -Operation Merge -ErrorAction Stop | Out-Null
        }
    }
    catch {
        Write-Log "  $Name deallocate/tag failed: $($_.Exception.Message)"
        return $false
    }

    # Try each rung down the chain until one resizes successfully.
    while ($next) {
        Write-Log "  $Name trying resize: $cur -> $next"
        try {
            $vm = Get-AzVM -ResourceGroupName $ResourceGroup -Name $Name
            $vm.HardwareProfile.VmSize = $next
            Update-AzVM -ResourceGroupName $ResourceGroup -VM $vm -ErrorAction Stop | Out-Null
            Write-Log "  $Name resize -> $next succeeded"
            return $true
        }
        catch {
            Write-Log "  $Name resize -> $next failed: $($_.Exception.Message)"
            $cur  = $next
            $next = $NextSku[$cur]   # skip the failed rung, try the next one
        }
    }

    Write-Log "  $Name fallback chain exhausted; no SKU could be resized to"
    return $false
}

# ===== Authenticate (System-Assigned Managed Identity) =====
try {
    Disable-AzContextAutosave -Scope Process | Out-Null
    Connect-AzAccount -Identity | Out-Null
    Write-Log "Signed in with the Managed Identity"
}
catch {
    Write-Log "Managed Identity sign-in failed: $($_.Exception.Message)"
    throw
}

# ===== Discover target VMs =====
if ($VmNames.Count -eq 0) {
    Write-Log "VmNames not specified; auto-discovering all VMs in RG=$ResourceGroup..."
    $VmNames = (Get-AzVM -ResourceGroupName $ResourceGroup).Name
}
if ($VmNames.Count -eq 0) { Write-Log "No VMs found in RG=$ResourceGroup; exiting"; return }
Write-Log ("Target VMs ({0}): {1}" -f $VmNames.Count, ($VmNames -join ', '))

# ===== Main loop =====
$deadline = (Get-Date).AddSeconds($WindowSeconds)
$done = @{}

while ($true) {
    foreach ($vm in $VmNames) {
        if ($done[$vm]) { continue }
        $state = Get-VmPowerState -Name $vm
        if ($state -eq 'PowerState/running') {
            Write-Log "$vm already running [OK] (SKU=$(Get-VmSku -Name $vm))"
            $done[$vm] = $true
            continue
        }
        Write-Log "$vm state=$state, attempting to start..."
        $rc = Invoke-VmStart -Name $vm
        if ($rc -eq 0) {
            $done[$vm] = $true; Write-Log "$vm started [OK]"
        }
        elseif ($rc -eq 2) {
            if ((Invoke-Downgrade -Name $vm) -and ((Invoke-VmStart -Name $vm) -eq 0)) {
                $done[$vm] = $true; Write-Log "$vm started after downgrade [OK]"
            }
        }
    }

    $remaining = ($VmNames | Where-Object { -not $done[$_] }).Count
    if ($remaining -eq 0) { Write-Log "All $($VmNames.Count) VM(s) started [OK]"; return }
    if ((Get-Date) -ge $deadline) {
        Write-Log "Deadline reached with $remaining VM(s) not started [FAIL]"
        foreach ($vm in $VmNames) { if (-not $done[$vm]) { Write-Log "  not started: $vm (state=$(Get-VmPowerState -Name $vm))" } }
        throw "Ensure-VmCapacity did not reach 100% start: $remaining VM(s) failed"
    }
    $mins = [int]((($deadline) - (Get-Date)).TotalMinutes)
    Write-Log "Round finished, $remaining VM(s) incomplete, retrying in $RetryInterval s ($mins minutes remaining)"
    Start-Sleep -Seconds $RetryInterval
}
