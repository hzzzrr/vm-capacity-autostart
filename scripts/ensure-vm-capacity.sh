#!/usr/bin/env bash
#
# ensure-vm-capacity.sh  (v2)
# Goal: guarantee that the target VMs in a Resource Group are 100% started
#       before a deadline.
# Approach: triggered by cron ~1 hour ahead; repeatedly try to start each VM;
#       on a capacity-class error, walk down a fallback SKU chain
#       (B -> AMD D -> Intel D -> E) and retry, until success or timeout.
#
# Key behaviours:
#   [1] Before resizing, the VM is deallocated first
#       (a cross-family resize REQUIRES the VM to be in the Deallocated state).
#   [2] stderr from az commands is captured into a variable and logged,
#       so failures are never silently swallowed.
#   [3] Fallback chain: prefer AMD Das_v5 (separate capacity pool, ~10% cheaper),
#       then Intel Ds_v5, then memory-optimised Es_v5.
#   [4] Single-instance lock (PID file, portable across macOS/Linux, no flock).
#   [5] On the first downgrade, the original SKU is written to a VM tag
#       (OriginalSku) so it can be restored later (see restore-original-sku.sh).
#   [6] Non-capacity errors (rc=1) fast-fail after 3 consecutive failures,
#       instead of burning the whole window retrying.
#
# Requirements: az cli (already `az login`-ed with the right subscription
#               selected). Compatible with the bash 3.2 shipped on macOS.
# Usage: RG=my-rg ./ensure-vm-capacity.sh
#        (add DRY_RUN=1 to rehearse without actually starting / resizing)
# cron example (must be available by 08:00 => run one hour earlier at 07:00):
#   0 7 * * * RG=my-rg /path/to/ensure-vm-capacity.sh >> /tmp/ensure-vm.log 2>&1
# Companion rollback script: restore-original-sku.sh
#   (run after hours / on weekends to resize downgraded VMs back to their
#    original SKU)
#
set -uo pipefail

# ===== Configuration =====
RG="${RG:-my-resource-group}"            # target resource group
VMS=()                                    # empty = auto-discover all VMs in RG; or VMS=(vm01 vm02 ...)

WINDOW_SECONDS="${WINDOW_SECONDS:-3600}"  # total retry window (one hour ahead => 3600)
RETRY_INTERVAL="${RETRY_INTERVAL:-120}"   # seconds between retry rounds
MAX_NONCAP_FAILS="${MAX_NONCAP_FAILS:-3}" # fast-fail after N consecutive non-capacity errors

# Capacity-class error keywords that trigger a downgrade (grep -iE).
CAPACITY_ERRORS="AllocationFailed|SkuNotAvailable|OverconstrainedAllocationRequest|ZonalAllocationFailed|OutOfCapacity|AllocationFailureRetryLater"

# Fallback chain: left -> right. Prefer AMD (separate capacity pool, ~10% cheaper),
# then Intel D, then E (memory-optimised). bash 3.2 uses `case` as the lookup table.
# next_sku() returns the next candidate for the current SKU; empty = no fallback target.
next_sku() {
  case "$1" in
    # B-series starting points
    Standard_B2ms|Standard_B2s)        echo Standard_D2as_v5 ;;
    Standard_B4ms|Standard_B4als_v2)   echo Standard_D4as_v5 ;;
    Standard_B8ms)                     echo Standard_D8as_v5 ;;
    Standard_B16ms)                    echo Standard_D16as_v5 ;;
    # AMD D -> Intel D
    Standard_D2as_v5)                  echo Standard_D2s_v5 ;;
    Standard_D4as_v5)                  echo Standard_D4s_v5 ;;
    Standard_D8as_v5)                  echo Standard_D8s_v5 ;;
    Standard_D16as_v5)                 echo Standard_D16s_v5 ;;
    # Intel D -> E (memory-optimised, yet another capacity pool)
    Standard_D2s_v5)                   echo Standard_E2s_v5 ;;
    Standard_D4s_v5)                   echo Standard_E4s_v5 ;;
    Standard_D8s_v5)                   echo Standard_E8s_v5 ;;
    Standard_D16s_v5)                  echo Standard_E16s_v5 ;;
    *) echo "" ;;
  esac
}
# ===== End of configuration =====

DEADLINE=$(( $(date +%s) + WINDOW_SECONDS ))
DONE_LIST=" "
log() { echo "[$(date '+%F %T')] $*"; }
is_done()   { case "$DONE_LIST" in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
mark_done() { DONE_LIST="$DONE_LIST$1 "; }

# ----- Single-instance lock (PID file, portable, no flock dependency) -----
LOCK_FILE="/tmp/ensure-vm-capacity.${RG}.lock"
if [ -f "$LOCK_FILE" ]; then
  OLD_PID=$(cat "$LOCK_FILE" 2>/dev/null || echo "")
  if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
    log "Another instance is already running (PID=$OLD_PID, lock=$LOCK_FILE); exiting"; exit 0
  fi
  log "Found a stale lock file (PID=$OLD_PID no longer exists); cleaning up and continuing"
fi
echo $$ > "$LOCK_FILE"

# ----- Temp state dir (per-VM non-capacity error counters; bash 3.2 has no assoc arrays) -----
STATE_DIR=$(mktemp -d -t ensure-vm-capacity.XXXXXX)
trap 'rm -f "$LOCK_FILE"; rm -rf "$STATE_DIR"' EXIT

noncap_count() { local f="$STATE_DIR/$1.noncap"; [ -f "$f" ] && cat "$f" || echo 0; }
noncap_incr()  { local f="$STATE_DIR/$1.noncap" c=$(noncap_count "$1"); echo $((c+1)) > "$f"; echo $((c+1)); }

# ----- Discover target VMs -----
if [ ${#VMS[@]} -eq 0 ]; then
  log "VMS not specified; auto-discovering all VMs in RG=$RG..."
  while IFS= read -r line; do [ -n "$line" ] && VMS+=("$line"); done \
    < <(az vm list -g "$RG" --query "[].name" -o tsv 2>/dev/null)
fi
[ ${#VMS[@]} -eq 0 ] && { log "No VMs found in RG=$RG; exiting"; exit 1; }
log "Target VMs (${#VMS[@]}): ${VMS[*]}"
log "window=${WINDOW_SECONDS}s retry_interval=${RETRY_INTERVAL}s max_noncap_fails=${MAX_NONCAP_FAILS} DRY_RUN=${DRY_RUN:-0}"

# ----- Azure query helpers (silencing stderr is fine here: read-only + jmespath tolerant) -----
power_state() {
  az vm get-instance-view -g "$RG" -n "$1" \
    --query "instanceView.statuses[?starts_with(code,'PowerState/')].code | [0]" -o tsv 2>/dev/null
}
current_sku() { az vm show -g "$RG" -n "$1" --query "hardwareProfile.vmSize" -o tsv 2>/dev/null; }
get_tag()     { az vm show -g "$RG" -n "$1" --query "tags.$2" -o tsv 2>/dev/null; }
set_tag() {
  # Write a tag via the generic tag API.
  # NOTE: `az vm update --set tags.*` is avoided on purpose. On some
  # regions/subscriptions it fails with
  #   "Operation 'Enabling zone movement' is not supported ..."
  # because recent az CLI attaches zonal properties to the VM PUT. The generic
  # `az tag update --operation Merge` patches tags only and is not affected.
  local vmid
  vmid=$(az vm show -g "$RG" -n "$1" --query id -o tsv 2>/dev/null)
  [ -z "$vmid" ] && return 1
  az tag update --resource-id "$vmid" --operation Merge --tags "$2=$3" >/dev/null 2>&1
}

# ----- try_start: 0=success 2=capacity failure 1=other failure -----
try_start() {
  local vm="$1" err rc
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "  [DRY_RUN] az vm start -g $RG -n $vm (skipped, treated as success)"; return 0
  fi
  err=$(az vm start -g "$RG" -n "$vm" 2>&1); rc=$?
  [ $rc -eq 0 ] && return 0
  if echo "$err" | grep -qiE "$CAPACITY_ERRORS"; then
    log "  $vm start failed (capacity): $(echo "$err" | grep -oiE "$CAPACITY_ERRORS" | head -1)"
    return 2
  fi
  # Log the full error; never swallow it.
  log "  $vm start failed (non-capacity): $(echo "$err" | tr '\n' ' ' | cut -c1-300)"
  return 1
}

# ----- downgrade_sku: 0=downgraded 1=no target / failed -----
# Walks DOWN the fallback chain until a resize succeeds. If the immediate next
# SKU is itself capacity-restricted (resize fails), it skips that rung and tries
# the one after it, instead of giving up on the current size. Returns 0 as soon
# as any rung resizes successfully; 1 if the chain is exhausted with no success.
downgrade_sku() {
  local vm="$1" cur next err orig
  cur=$(current_sku "$vm")
  next=$(next_sku "$cur")
  if [ -z "$next" ]; then
    log "  $vm current SKU=$cur is at the end of the fallback chain; no target"; return 1
  fi

  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "  [DRY_RUN] $vm deallocate + resize $cur -> $next (skipped)"; return 0
  fi

  # On the first downgrade, tag the original SKU for the rollback script.
  orig=$(get_tag "$vm" "OriginalSku")
  if [ -z "$orig" ]; then
    log "  $vm writing tag OriginalSku=$cur"
    set_tag "$vm" "OriginalSku" "$cur" || log "  (tag write failed, continuing)"
  fi

  # A cross-family resize requires the VM to be deallocated first
  # (idempotent: succeeds even if already deallocated).
  err=$(az vm deallocate -g "$RG" -n "$vm" 2>&1) || {
    log "  $vm deallocate failed: $(echo "$err" | tr '\n' ' ' | cut -c1-300)"; return 1; }

  # Try each rung down the chain until one resizes successfully.
  while [ -n "$next" ]; do
    log "  $vm trying resize: $cur -> $next"
    if err=$(az vm resize -g "$RG" -n "$vm" --size "$next" 2>&1); then
      log "  $vm resize -> $next succeeded"
      return 0
    fi
    log "  $vm resize -> $next failed: $(echo "$err" | tr '\n' ' ' | cut -c1-300)"
    cur="$next"
    next=$(next_sku "$cur")   # skip the failed rung, try the next one
  done

  log "  $vm fallback chain exhausted; no SKU could be resized to"
  return 1
}

# ===== Main loop =====
while :; do
  for vm in "${VMS[@]}"; do
    is_done "$vm" && continue
    state=$(power_state "$vm")
    if [ "$state" = "PowerState/running" ]; then
      log "$vm already running [OK] (SKU=$(current_sku "$vm"))"; mark_done "$vm"; continue
    fi
    log "$vm state=$state, attempting to start..."
    try_start "$vm"; rc=$?
    if [ $rc -eq 0 ]; then
      mark_done "$vm"; log "$vm started [OK] (SKU=$(current_sku "$vm"))"
    elif [ $rc -eq 2 ]; then
      # Capacity failure -> downgrade one step and retry.
      if downgrade_sku "$vm"; then
        try_start "$vm"; rc2=$?
        if [ $rc2 -eq 0 ]; then
          mark_done "$vm"; log "$vm started after downgrade [OK] (SKU=$(current_sku "$vm"))"
        elif [ $rc2 -eq 2 ]; then
          log "$vm still capacity-constrained after downgrade; will downgrade further next round"
        else
          n=$(noncap_incr "$vm")
          log "$vm non-capacity error after downgrade (${n}/${MAX_NONCAP_FAILS})"
          [ "$n" -ge "$MAX_NONCAP_FAILS" ] && { log "$vm exceeded non-capacity error limit, marking done and giving up"; mark_done "$vm"; }
        fi
      else
        log "$vm no further fallback target; will retry on current SKU next round"
      fi
    else
      # Non-capacity error (permission / quota / argument): fast-fail after the
      # limit to avoid burning the whole window.
      n=$(noncap_incr "$vm")
      log "$vm non-capacity error count: ${n}/${MAX_NONCAP_FAILS}"
      if [ "$n" -ge "$MAX_NONCAP_FAILS" ]; then
        log "$vm reached non-capacity error limit, giving up (marking done to release the loop)"; mark_done "$vm"
      fi
    fi
  done

  remaining=0; running=0; failed_noncap=0
  for vm in "${VMS[@]}"; do
    is_done "$vm" || remaining=$((remaining+1))
    [ "$(power_state "$vm")" = "PowerState/running" ] && running=$((running+1))
    [ "$(noncap_count "$vm")" -ge "$MAX_NONCAP_FAILS" ] && failed_noncap=$((failed_noncap+1))
  done

  if [ "$remaining" -eq 0 ]; then
    log "All ${#VMS[@]} VM(s) processed - actually running=$running / gave up (non-capacity)=$failed_noncap"
    [ "$running" -eq "${#VMS[@]}" ] && exit 0 || exit 1
  fi

  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    log "Deadline reached with $remaining VM(s) still incomplete [FAIL]"
    for vm in "${VMS[@]}"; do
      is_done "$vm" || log "  incomplete: $vm (state=$(power_state "$vm"), SKU=$(current_sku "$vm"))"
    done
    exit 1
  fi
  log "Round finished, $remaining VM(s) incomplete, retrying in ${RETRY_INTERVAL}s ($(( (DEADLINE - $(date +%s)) / 60 )) minutes remaining)"
  sleep "$RETRY_INTERVAL"
done
