<#
.SYNOPSIS
  Resize VMs that Ensure-VmCapacity.ps1 downgraded due to capacity back to their
  original SKU (stored in the OriginalSku tag).
  Option 2 (Automation Runbook), the PowerShell counterpart of the bash script
  restore-original-sku.sh.

.DESCRIPTION
  Run after hours / on weekends to avoid VMs lingering on the more expensive D/E
  series. Safety policy: only resize a VM that is already deallocated; never stop
  a running VM. Authenticates with a System-Assigned Managed Identity; the MI
  needs Virtual Machine Contributor on the target resource group.

.PARAMETER ResourceGroup  Target resource group (required).
.PARAMETER DryRun         Rehearse only; do not actually resize.

.NOTES
  Suggested Automation Schedule: daily at 20:00. Import Az.Accounts / Az.Compute /
  Az.Resources.
#>

param(
    [Parameter(Mandatory = $true)] [string] $ResourceGroup,
    [switch] $DryRun
)

$ErrorActionPreference = 'Stop'
$ResourceGroup = $ResourceGroup.Trim()
function Write-Log { param([string]$Msg) Write-Host ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg) }

try {
    Disable-AzContextAutosave -Scope Process | Out-Null
    Connect-AzAccount -Identity | Out-Null
    Write-Log "Signed in with the Managed Identity"
}
catch { Write-Log "Managed Identity sign-in failed: $($_.Exception.Message)"; throw }

Write-Log "Scanning RG=$ResourceGroup for VMs with an OriginalSku tag..."
$vms = Get-AzVM -ResourceGroupName $ResourceGroup | Where-Object { $_.Tags.ContainsKey('OriginalSku') }
if (-not $vms) { Write-Log "No VMs carry an OriginalSku tag; nothing to roll back"; return }

$restored = 0; $skipped = 0; $failed = 0

foreach ($vm in $vms) {
    $name = $vm.Name
    $cur  = $vm.HardwareProfile.VmSize
    $orig = $vm.Tags['OriginalSku']

    # Remove a tag via the generic tag API (Update-AzVM full PUT can fail with
    # "Enabling zone movement" on some regions; Update-AzTag patches tags only).
    if ($cur -eq $orig) {
        Write-Log "$name current SKU=$cur already equals OriginalSku; removing tag"
        if (-not $DryRun) {
            Update-AzTag -ResourceId $vm.Id -Tag @{ 'OriginalSku' = $orig } -Operation Delete | Out-Null
        }
        $skipped++; continue
    }

    $status = Get-AzVM -ResourceGroupName $ResourceGroup -Name $name -Status
    $state  = ($status.Statuses | Where-Object { $_.Code -like 'PowerState/*' } | Select-Object -First 1).Code
    if ($state -ne 'PowerState/deallocated') {
        Write-Log "$name state=$state (not deallocated); skipping for safety"
        $skipped++; continue
    }

    Write-Log "$name rolling back SKU: $cur -> $orig"
    if ($DryRun) { Write-Log "  [DryRun] resize -> $orig (skipped)"; continue }
    try {
        $vm.HardwareProfile.VmSize = $orig
        Update-AzVM -ResourceGroupName $ResourceGroup -VM $vm | Out-Null
        Update-AzTag -ResourceId $vm.Id -Tag @{ 'OriginalSku' = $orig } -Operation Delete | Out-Null
        Write-Log "  $name resize succeeded; OriginalSku tag removed"
        $restored++
    }
    catch {
        Write-Log "  $name resize back to $orig failed: $($_.Exception.Message)"
        $failed++
    }
}

Write-Log "Done - restored=$restored skipped=$skipped failed=$failed"
