#!/usr/bin/env bash
# Bring the lab back after lab-down.sh and a power cut (HCB-513).
#
# Before running: power on the network, then TrueNAS and the Synology, then pve1..3.
# Run on pve1 as root:
#   ./lab-up.sh --dry-run            # print every step, change nothing
#   ./lab-up.sh --detach             # run as systemd unit "lab-up"; tail -f /root/lab-up.log
#   ./lab-up.sh                      # or in the foreground
#
# Order: quorum + NFS storage -> lab ES (non-HA, onboot) -> load balancers -> docker (DNS)
#        -> vault (unseal by hand) -> infra (Paperclip, ECM) -> lab2 masters -> lab2 data
#        -> re-enable allocation on every cluster -> Kibana/Fleet/otel-gw -> plex, cchs, docker2.
# Safe to re-run: anything already running is left alone.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lab-power-lib.sh
source "$HERE/lab-power-lib.sh"

DETACH=0 SKIP_ES=0
for a in "$@"; do
  case $a in
    --dry-run) DRY_RUN=1 ;;
    --detach) DETACH=1 ;;
    --skip-es-post) SKIP_ES=1 ;;
    -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; echo; echo "Options: --dry-run --detach --skip-es-post"; exit 0 ;;
    *) die "unknown option $a (see --help)" ;;
  esac
done

require_root_on_pve

if (( DETACH )); then
  args=(); for a in "$@"; do [[ $a == --detach ]] || args+=("$a"); done
  systemd-run --unit=lab-up --collect --property=StandardOutput=append:/root/lab-up.log \
    --property=StandardError=append:/root/lab-up.log "$HERE/lab-up.sh" "${args[@]}"
  echo "started. Follow with: tail -f /root/lab-up.log"
  exit 0
fi

START=$SECONDS
log "lab-up starting on $(hostname) (dry-run=$DRY_RUN)"

# ---------------------------------------------------------------------------
phase "1/9 Cluster quorum and storage"
deadline=$(( SECONDS + T_STORAGE ))
until pvecm status 2>/dev/null | grep -q 'Quorate: *Yes'; do
  (( SECONDS >= deadline )) && die "cluster not quorate after ${T_STORAGE}s: are pve2 and pve3 up?"
  log "waiting for quorum..."; sleep 10
done
log "quorate"
deadline=$(( SECONDS + T_STORAGE ))
until pvesm status --storage "$STORAGE_ID" 2>/dev/null | awk 'NR>1 {print $3}' | grep -qx active; do
  (( SECONDS >= deadline )) && die "storage $STORAGE_ID not active after ${T_STORAGE}s: is TrueNAS up and serving NFS?"
  log "waiting for storage $STORAGE_ID (TrueNAS NFS)..."; sleep 10
done
log "storage $STORAGE_ID active"
VM_CACHE=$(vm_table)

# lab-down.sh disarms HA only as a fallback; re-arm if that happened.
if ha-manager status 2>/dev/null | grep -qi 'disarm'; then
  log "HA is disarmed: re-arming"
  act ha-manager crm-command arm-ha
  sleep 20
fi

# ---------------------------------------------------------------------------
phase "2/9 lab cluster (non-HA, onboot): masters, then data, then apm and sectest"
# These start at host boot by themselves; any that tried before the NFS mount failed.
guest_start "${LAB_MASTERS_NONHA[@]}"
wait_status running "$T_START" "${LAB_MASTERS_NONHA[@]}" || true
guest_start "${LAB_DATA_NONHA[@]}" "${SECTEST_NONHA[@]}" "${ES_CONSUMERS_NONHA[@]}"

# ---------------------------------------------------------------------------
phase "3/9 Load balancers"
ha_start "${CORE_HA[@]:1}"                       # nginx-lb01, nginx-lb02
wait_status running "$T_START" "${CORE_HA[@]:1}" || true
wait_agent "$T_START" "${CORE_HA[@]:1}"

phase "4/9 docker (pihole DNS, cloudflared, minio)"
ha_start "${APPS_HA[1]}"
wait_status running "$T_START" "${APPS_HA[1]}" || true
wait_agent "$T_START" "${APPS_HA[1]}"

phase "5/9 vault"
ha_start "${CORE_HA[0]}"
wait_status running "$T_START" "${CORE_HA[0]}" || true
cat <<'EOF'
           Vault comes up SEALED. Unseal it now with 3 of the 5 keys (this script does not wait):
             export VAULT_ADDR=https://vault.lab.thewortmans.org:8200
             vault operator unseal      # three times, one key each
EOF

phase "6/9 infra (Paperclip, ECM, Caddy)"
ha_start "${INFRA_HA[@]}"
wait_status running "$T_START" "${INFRA_HA[@]}" || true
wait_agent "$T_START" "${INFRA_HA[@]}"

# ---------------------------------------------------------------------------
phase "7/9 lab2: masters, then data nodes"
ha_start "${LAB2_MASTERS_HA[@]}"
wait_status running "$T_START" "${LAB2_MASTERS_HA[@]}" || true
wait_tcp 9200 "$T_START" "${LAB2_MASTER_IPS[@]}"
if (( ! DRY_RUN )) && es_ready; then
  IFS='|' read -r _ url _ <<<"${ES_CLUSTERS[0]}"
  deadline=$(( SECONDS + T_START ))
  until es "$url" GET '/_cat/master?h=node' 2>/dev/null | grep -q lab2; do
    (( SECONDS >= deadline )) && { warn "lab2 has no elected master yet; starting data nodes anyway"; break; }
    sleep 10
  done
fi
ha_start "${LAB2_DATA_HA[@]}"
wait_status running "$T_START" "${LAB2_DATA_HA[@]}" || true

# ---------------------------------------------------------------------------
phase "8/9 Elasticsearch: wait for nodes, re-enable allocation, end ML upgrade mode"
if (( SKIP_ES )); then
  log "skipped (--skip-es-post)"
elif es_ready; then
  for c in "${ES_CLUSTERS[@]}"; do
    IFS='|' read -r name url want <<<"$c"
    log "cluster $name ($url), expecting $want nodes"
    if (( ! DRY_RUN )); then
      deadline=$(( SECONDS + 600 ))
      while :; do
        have=$(es "$url" GET /_cluster/health 2>/dev/null | es_field number_of_nodes)
        [[ $have =~ ^[0-9]+$ ]] && (( have >= want )) && break
        (( SECONDS >= deadline )) && { warn "$name: ${have:-no answer}/$want nodes after 10 min; re-enabling allocation anyway"; break; }
        sleep 10
      done
    fi
    es_act "$url" PUT /_cluster/settings '{"persistent":{"cluster.routing.allocation.enable":null}}'
    es_act "$url" POST '/_ml/set_upgrade_mode?enabled=false&timeout=2m'
  done
  for c in "${ES_CLUSTERS[@]}"; do
    IFS='|' read -r name url _ <<<"$c"
    (( DRY_RUN )) && continue
    status=$(es "$url" GET '/_cluster/health?wait_for_status=yellow&timeout=5m' 2>/dev/null | es_field status)
    log "cluster $name: ${status:-no answer}"
  done
fi

# ---------------------------------------------------------------------------
phase "9/9 Kibana, Fleet, otel-gw, then plex, cchs, docker2"
ha_start "${ES_CONSUMERS_HA[@]}"
ha_start "${PERIPHERALS_HA[@]}" "${APPS_HA[0]}"
wait_status running "$T_START" "${ES_CONSUMERS_HA[@]}" "${PERIPHERALS_HA[@]}" "${APPS_HA[0]}" || true

phase "Summary"
log "done in $(( (SECONDS - START) / 60 )) min"
if (( ! DRY_RUN )); then
  ha-manager status | grep -E '^service' | grep -v 'started' && warn "the services above are not started" || log "all HA services started"
  vm_table | awk '$3!="running" {print "           not running:", $1, $5}'
fi
cat <<'EOF'

  Check by hand:
    - Vault unsealed (vault status)
    - ECM UI loads; after the next sync lab2, lab and sectest show green
    - Kibana (lab2-kb-01) loads and Fleet agents check in
    - pihole answers DNS, cloudflared tunnel is up, Plex and the media apps see the Synology share
EOF
