#!/usr/bin/env bash
# Shut the whole lab down in order before a planned power cut (HCB-513).
#
# Run on pve1 as root. It survives your SSH session dropping when started with --detach:
#   ./lab-down.sh --dry-run          # print every step, change nothing
#   ./lab-down.sh --detach --yes     # run it as a transient systemd unit; follow with
#   journalctl -fu lab-down          #   (also written to /root/lab-down.log)
#
# Order: Elasticsearch consumers -> ES cluster prep (API) -> ES data nodes -> ES masters
#        -> cchs, docker -> vault, load balancers -> infra -> pve2, pve3 -> pve1.
# HA VMs are stopped with "ha-manager set --state stopped", which persists through the
# outage, so nothing auto-starts on power-up; lab-up.sh brings it back in order.
# TrueNAS, the Synology and the network gear are NOT touched: shut them down by hand
# after the Proxmox hosts are off (see README.md).
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lab-power-lib.sh
source "$HERE/lab-power-lib.sh"

YES=0 DETACH=0 SKIP_ES=0 NO_HOSTS=0
usage() {
  sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
  cat <<'EOF'

Options:
  --dry-run        print what would happen, change nothing
  --yes            do not ask for confirmation
  --detach         re-run under systemd-run (unit "lab-down") so an SSH drop cannot kill it
  --skip-es-prep   skip the Elasticsearch API steps (allocation, ML upgrade mode, flush)
  --no-host-shutdown  stop every VM but leave the Proxmox hosts running
EOF
}
for a in "$@"; do
  case $a in
    --dry-run) DRY_RUN=1 ;;
    --yes) YES=1 ;;
    --detach) DETACH=1 ;;
    --skip-es-prep) SKIP_ES=1 ;;
    --no-host-shutdown) NO_HOSTS=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "unknown option $a" ;;
  esac
done

require_root_on_pve

if (( DETACH )); then
  args=(); for a in "$@"; do [[ $a == --detach ]] || args+=("$a"); done
  (( YES )) || die "--detach needs --yes (there is no terminal to confirm on)"
  systemd-run --unit=lab-down --collect --property=StandardOutput=append:/root/lab-down.log \
    --property=StandardError=append:/root/lab-down.log "$HERE/lab-down.sh" "${args[@]}"
  echo "started. Follow with: tail -f /root/lab-down.log"
  exit 0
fi

if (( ! DRY_RUN && ! YES )); then
  read -r -p "This shuts down EVERY VM and all three Proxmox hosts. Type 'power down' to continue: " ans
  [[ $ans == "power down" ]] || die "aborted"
fi

VM_CACHE=$(vm_table)
START=$SECONDS
log "lab-down starting on $(hostname) (dry-run=$DRY_RUN)"
pvecm status 2>/dev/null | grep -q 'Quorate: *Yes' || warn "cluster is not quorate: HA stops may not apply"

# ---------------------------------------------------------------------------
phase "1/8 Elasticsearch consumers and peripherals"
ha_stop "$T_SHUTDOWN_SHORT" "${ES_CONSUMERS_HA[@]}" "${PERIPHERALS_HA[@]}"
guest_shutdown "$T_SHUTDOWN_SHORT" "${ES_CONSUMERS_NONHA[@]}"

# ---------------------------------------------------------------------------
phase "2/8 Prepare Elasticsearch clusters for a full restart"
if (( SKIP_ES )); then
  log "skipped (--skip-es-prep)"
elif es_ready; then
  for c in "${ES_CLUSTERS[@]}"; do
    IFS='|' read -r name url _ <<<"$c"
    log "cluster $name ($url)"
    es_act "$url" PUT /_cluster/settings '{"persistent":{"cluster.routing.allocation.enable":"primaries"}}'
    es_act "$url" POST '/_ml/set_upgrade_mode?enabled=true&timeout=2m'
    es_act "$url" POST /_flush
  done
fi

# ---------------------------------------------------------------------------
phase "3/8 Elasticsearch data nodes (lab2, lab, sectest)"
ha_stop "$T_SHUTDOWN_ES" "${LAB2_DATA_HA[@]}" &
guest_shutdown "$T_SHUTDOWN_ES" "${LAB_DATA_NONHA[@]}" "${SECTEST_NONHA[@]}" &
wait

phase "4/8 Elasticsearch masters (lab2, lab)"
ha_stop "$T_SHUTDOWN_ES" "${LAB2_MASTERS_HA[@]}" &
guest_shutdown "$T_SHUTDOWN_ES" "${LAB_MASTERS_NONHA[@]}" &
wait

# ---------------------------------------------------------------------------
phase "5/8 Apps: cchs, docker (pihole, cloudflared, minio, media)"
ha_stop "$T_SHUTDOWN_SHORT" "${APPS_HA[@]}"

phase "6/8 Core: vault, load balancers"
ha_stop "$T_SHUTDOWN_SHORT" "${CORE_HA[@]}"

phase "7/8 infra (Paperclip, ECM, Caddy) - last VM"
ha_stop "$T_SHUTDOWN_ES" "${INFRA_HA[@]}"

# Anything else still running (VMs added since this script was written).
leftover=()
(( DRY_RUN )) || mapfile -t leftover < <(vm_table | awk '$3=="running" {print $1}')
if (( ${#leftover[@]} )); then
  warn "still running, not in the inventory: ${leftover[*]}; stopping them"
  for id in "${leftover[@]}"; do
    if is_ha "$id"; then ha_stop "$T_SHUTDOWN_SHORT" "$id"; else guest_shutdown "$T_SHUTDOWN_SHORT" "$id"; fi
  done
fi

# ---------------------------------------------------------------------------
phase "8/8 Proxmox hosts"
log "VMs stopped in $(( (SECONDS - START) / 60 )) min $(( (SECONDS - START) % 60 )) s"
if (( NO_HOSTS )); then
  log "--no-host-shutdown: leaving the hosts up. Every HA VM is in state 'stopped'."
  exit 0
fi

# With every HA service stopped, each LRM goes idle and releases its watchdog, so losing
# quorum as the hosts go down cannot fence anything. Wait for that before shutting down.
if (( ! DRY_RUN )); then
  deadline=$(( SECONDS + 300 ))
  until ! ha-manager status | grep -E '^lrm ' | grep -qv 'idle'; do
    if (( SECONDS >= deadline )); then
      warn "some LRMs are not idle after 5 min; disarming HA (freeze) so no node can be fenced"
      ha-manager crm-command disarm-ha freeze || warn "disarm-ha failed"
      sleep 20
      break
    fi
    sleep 10
  done
  ha-manager status | grep -E '^(lrm|quorum|master)'
fi

cat <<'EOF'

  NEXT, BY HAND, once all three Proxmox hosts are off (about 2 minutes from now):
    1. TrueNAS: shut it down from its web UI.
    2. Synology (192.168.1.230): shut it down from DSM.
    3. Network tier (UDM, switch, modem, upsmon1) last, or let it lose power.
  Power-up: network -> TrueNAS + Synology -> pve1..3 -> run lab-up.sh on pve1.

EOF

for n in "${OTHER_PVE_NODES[@]}"; do
  log "shutting down $n"
  act ssh -o BatchMode=yes -o ConnectTimeout=10 "root@$n" 'shutdown -h +0' || warn "could not reach $n"
done
log "shutting down $(hostname) in 1 minute"
act shutdown -h +1
