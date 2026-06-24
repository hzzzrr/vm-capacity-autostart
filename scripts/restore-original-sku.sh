#!/usr/bin/env bash
#
# restore-original-sku.sh
# Goal: resize VMs that ensure-vm-capacity.sh downgraded (due to capacity)
#       back to their original SKU.
#       The original SKU is stored in the VM tag OriginalSku (written by
#       ensure-vm-capacity.sh).
#
# When to run: after hours / on weekends, to avoid VMs lingering on the more
#       expensive D/E series.
# Safety policy: this script only acts on VMs that are already deallocated;
#       it will never stop a running VM on its own.
#
# Requirements: az cli (already `az login`-ed with the right subscription
#               selected). Compatible with bash 3.2.
# Usage: RG=my-rg ./restore-original-sku.sh   (add DRY_RUN=1 to rehearse)
# cron example (roll back every day at 20:00, after hours):
#   0 20 * * * RG=my-rg /path/to/restore-original-sku.sh >> /tmp/restore-vm.log 2>&1
#
set -uo pipefail

RG="${RG:-my-resource-group}"
log() { echo "[$(date '+%F %T')] $*"; }

# Remove a tag via the generic tag API.
# NOTE: `az vm update --remove tags.*` is avoided on purpose. On some
# regions/subscriptions it fails with
#   "Operation 'Enabling zone movement' is not supported ..."
# (recent az CLI attaches zonal properties to the VM PUT). `az tag update
# --operation Delete` patches tags only and is not affected.
remove_tag() {
  # remove_tag <vm-name> <tag-key> <tag-value>
  local vmid
  vmid=$(az vm show -g "$RG" -n "$1" --query id -o tsv 2>/dev/null)
  [ -z "$vmid" ] && return 1
  az tag update --resource-id "$vmid" --operation Delete --tags "$2=$3" >/dev/null 2>&1
}

# List all VMs that carry an OriginalSku tag.
log "Scanning RG=$RG for VMs with an OriginalSku tag..."
VMS=$(az vm list -g "$RG" \
  --query "[?tags.OriginalSku!=null].{name:name,cur:hardwareProfile.vmSize,orig:tags.OriginalSku}" \
  -o tsv 2>/dev/null)

if [ -z "$VMS" ]; then
  log "No VMs carry an OriginalSku tag; nothing to roll back"; exit 0
fi

restored=0; skipped=0; failed=0

# NOTE: feed the loop with a here-string, NOT `echo "$VMS" | while`. A pipe runs
# the loop body in a SUBSHELL, so the restored/skipped/failed counters would be
# lost and the summary would always print 0. `<<<` keeps the loop in this shell.
while IFS=$'\t' read -r vm cur orig; do
  [ -z "$vm" ] && continue
  if [ "$cur" = "$orig" ]; then
    log "$vm current SKU=$cur already equals OriginalSku; removing tag"
    [ "${DRY_RUN:-0}" = "1" ] || remove_tag "$vm" "OriginalSku" "$orig"
    skipped=$((skipped+1)); continue
  fi

  state=$(az vm get-instance-view -g "$RG" -n "$vm" \
    --query "instanceView.statuses[?starts_with(code,'PowerState/')].code | [0]" -o tsv 2>/dev/null)

  if [ "$state" != "PowerState/deallocated" ]; then
    log "$vm state=$state (not deallocated); skipping for safety (deallocate it first, or run after the nightly deallocation)"
    skipped=$((skipped+1)); continue
  fi

  log "$vm rolling back SKU: $cur -> $orig"
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "  [DRY_RUN] az vm resize -> $orig (skipped)"; continue
  fi

  err=$(az vm resize -g "$RG" -n "$vm" --size "$orig" 2>&1)
  if [ $? -eq 0 ]; then
    log "  $vm resize succeeded; removing OriginalSku tag"
    remove_tag "$vm" "OriginalSku" "$orig"
    restored=$((restored+1))
  else
    log "  $vm resize back to $orig failed: $(echo "$err" | tr '\n' ' ' | cut -c1-300)"
    failed=$((failed+1))
  fi
done <<< "$VMS"

log "Done - restored=$restored skipped=$skipped failed=$failed"
