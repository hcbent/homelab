# shellcheck shell=bash
# Shared helpers and lab inventory for lab-down.sh and lab-up.sh (HCB-513).
# Sourced, not executed. Runs on a Proxmox node (pve1) as root.

# ---------------------------------------------------------------------------
# Inventory. Override any of these in /etc/lab-power/lab-power.conf.
# VM IDs as of 2026-12-18 (pvesh get /cluster/resources --type vm).
# ---------------------------------------------------------------------------
ES_CONSUMERS_HA=(110 506 507 508)   # otel-gw, lab2-kb-01, lab2-fl-01, lab2-pl-01
ES_CONSUMERS_NONHA=(104)            # apm
PERIPHERALS_HA=(101 117)            # plex, docker2 (CI runner only)
LAB2_DATA_HA=(503 504 505)          # lab2-04..06  data/ingest/ml
LAB2_MASTERS_HA=(500 501 502)       # lab2-01..03  master
LAB_DATA_NONHA=(100 122 123)        # es01..03     data (discovered cluster "lab")
LAB_MASTERS_NONHA=(124 125 126)     # es04..06     master
SECTEST_NONHA=(509)                 # sectest-01   single node
APPS_HA=(901 116)                   # cchs, docker (pihole, cloudflared, minio, media)
CORE_HA=(199 250 251)               # vault, nginx-lb01, nginx-lb02
INFRA_HA=(103)                      # infra (Paperclip, ECM, Caddy, CI runners)
OTHER_PVE_NODES=(pve2 pve3)         # shut down before this node
STORAGE_ID=tank                     # NFS storage every VM disk lives on

# Elasticsearch clusters: name|url|expected node count.
ES_CLUSTERS=(
  "lab2|https://192.168.10.110:9200|6"
  "lab|https://192.168.10.157:9200|6"
  "sectest|https://192.168.10.119:9200|1"
)
# lab2 master IPs, polled on power-up before the data nodes start.
LAB2_MASTER_IPS=(192.168.10.110 192.168.10.111 192.168.10.112)

# Credentials: a curl netrc file, 0600, one "machine <ip> login <user> password <pw>"
# line per IP above. Never put credentials on a command line.
ES_NETRC=/etc/lab-power/es.netrc
# Optional CA bundle for the clusters; when unset, TLS is not verified (internal lab).
ES_CACERT=""

# Timeouts (seconds).
T_SHUTDOWN_SHORT=180
T_SHUTDOWN_ES=300
T_START=300
T_STORAGE=900

CONF_FILE=/etc/lab-power/lab-power.conf
# shellcheck disable=SC1090
[[ -r $CONF_FILE ]] && source "$CONF_FILE"

DRY_RUN=0

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------
log()  { printf '%s  %s\n' "$(date '+%H:%M:%S')" "$*"; }
warn() { printf '%s  WARNING: %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die()  { printf '%s  ERROR: %s\n' "$(date '+%H:%M:%S')" "$*" >&2; exit 1; }
phase() { printf '\n%s  ===== %s =====\n' "$(date '+%H:%M:%S')" "$*"; }

# Run a command that changes state; print it only in dry-run mode.
act() {
  if (( DRY_RUN )); then printf '           [dry-run] %s\n' "$*"; return 0; fi
  "$@"
}

require_root_on_pve() {
  [[ $EUID -eq 0 ]] || die "run as root"
  command -v pvesh >/dev/null || die "pvesh not found: run this on a Proxmox node"
  command -v python3 >/dev/null || die "python3 not found"
}

# ---------------------------------------------------------------------------
# Proxmox state
# ---------------------------------------------------------------------------
# Print "vmid node status hastate name" for every VM in the cluster.
vm_table() {
  pvesh get /cluster/resources --type vm --output-format json 2>/dev/null | python3 -c '
import json, sys
for v in json.load(sys.stdin):
    if v.get("template"):
        continue
    print(v["vmid"], v["node"], v.get("status", "?"), v.get("hastate", "-"), v.get("name", "?"))'
}

# Node and name are read once and cached (they do not change while the scripts run);
# status is always read live.
VM_CACHE=""
vm_cached() { [[ -n $VM_CACHE ]] || VM_CACHE=$(vm_table); printf '%s\n' "$VM_CACHE"; }
vm_node()   { vm_cached | awk -v id="$1" '$1==id {print $2}'; }
vm_name()   { vm_cached | awk -v id="$1" '$1==id {print $5}'; }
vm_status() { vm_table | awk -v id="$1" '$1==id {print $3}'; }
is_ha()     { ha-manager config 2>/dev/null | grep -qx "vm:$1"; }

# Wait until every listed VM has the wanted status ("stopped" or "running").
# Returns 1 on timeout and prints the stragglers.
wait_status() {
  local want=$1 timeout=$2; shift 2
  local deadline=$(( SECONDS + timeout )) pending id
  (( DRY_RUN )) && return 0
  while :; do
    pending=()
    local table; table=$(vm_table)
    for id in "$@"; do
      [[ $(awk -v id="$id" '$1==id {print $3}' <<<"$table") == "$want" ]] || pending+=("$id")
    done
    (( ${#pending[@]} == 0 )) && return 0
    if (( SECONDS >= deadline )); then
      warn "still not $want after ${timeout}s: ${pending[*]}"
      PENDING=("${pending[@]}")
      return 1
    fi
    sleep 5
  done
}

# Hard-stop VMs (data loss accepted by the operator). Works for HA and non-HA VMs.
force_stop() {
  local id node
  for id in "$@"; do
    node=$(vm_node "$id"); [[ -n $node ]] || continue
    warn "hard-stopping $id ($(vm_name "$id")) on $node"
    act pvesh create "/nodes/$node/qemu/$id/status/stop" >/dev/null || warn "stop $id failed"
  done
}

# Stop HA resources through HA (a clean ACPI/agent shutdown). The "stopped" request
# state persists across a reboot, so nothing comes back until lab-up.sh starts it.
ha_stop() {
  local timeout=$1; shift
  local id
  for id in "$@"; do
    if ! is_ha "$id"; then warn "vm:$id is not an HA resource; shutting it down directly"; guest_shutdown "$timeout" "$id"; continue; fi
    log "HA stop vm:$id ($(vm_name "$id"))"
    act ha-manager set "vm:$id" --state stopped || warn "ha-manager set vm:$id failed"
  done
  if ! wait_status stopped "$timeout" "$@"; then force_stop "${PENDING[@]}"; wait_status stopped 60 "${PENDING[@]}" || true; fi
}

# Shut down non-HA VMs in parallel, hard-stopping any that exceed the timeout.
guest_shutdown() {
  local timeout=$1; shift
  local id node pids=()
  for id in "$@"; do
    node=$(vm_node "$id")
    [[ -n $node ]] || { warn "vm $id not found"; continue; }
    [[ $(vm_status "$id") == stopped ]] && { log "vm $id ($(vm_name "$id")) already stopped"; continue; }
    log "shutdown vm $id ($(vm_name "$id")) on $node"
    act pvesh create "/nodes/$node/qemu/$id/status/shutdown" --timeout "$timeout" --forceStop 1 >/dev/null &
    pids+=($!)
  done
  local p; for p in "${pids[@]}"; do wait "$p" || true; done
  wait_status stopped 60 "$@" || { force_stop "${PENDING[@]}"; wait_status stopped 60 "${PENDING[@]}" || true; }
}

ha_start() {
  local id
  for id in "$@"; do
    log "HA start vm:$id ($(vm_name "$id"))"
    act ha-manager set "vm:$id" --state started || warn "ha-manager set vm:$id failed"
  done
}

guest_start() {
  local id node
  for id in "$@"; do
    node=$(vm_node "$id"); [[ -n $node ]] || { warn "vm $id not found"; continue; }
    if [[ $(vm_status "$id") == running ]]; then log "vm $id ($(vm_name "$id")) already running"; continue; fi
    log "start vm $id ($(vm_name "$id")) on $node"
    act pvesh create "/nodes/$node/qemu/$id/status/start" >/dev/null || warn "start $id failed"
  done
}

# Wait for the QEMU guest agent in each VM (a booted OS). Non-fatal.
wait_agent() {
  local timeout=$1; shift
  local deadline=$(( SECONDS + timeout )) id node
  (( DRY_RUN )) && return 0
  for id in "$@"; do
    node=$(vm_node "$id")
    until pvesh create "/nodes/$node/qemu/$id/agent/ping" >/dev/null 2>&1; do
      if (( SECONDS >= deadline )); then warn "no guest agent from $id ($(vm_name "$id")) after ${timeout}s"; break; fi
      sleep 5
    done
  done
}

# Wait for a TCP port on each host. Non-fatal.
wait_tcp() {
  local port=$1 timeout=$2; shift 2
  local deadline=$(( SECONDS + timeout )) h
  (( DRY_RUN )) && return 0
  for h in "$@"; do
    until timeout 3 bash -c "</dev/tcp/$h/$port" 2>/dev/null; do
      if (( SECONDS >= deadline )); then warn "$h:$port not answering after ${timeout}s"; break; fi
      sleep 5
    done
  done
}

# ---------------------------------------------------------------------------
# Elasticsearch (best effort: the operator accepts data loss)
# ---------------------------------------------------------------------------
es_ready() {
  [[ -r $ES_NETRC ]] || { warn "no $ES_NETRC: skipping Elasticsearch API steps"; return 1; }
  [[ $(stat -c %a "$ES_NETRC") == 600 ]] || warn "$ES_NETRC should be mode 0600"
  return 0
}

# es <url> <METHOD> <path> [json-body]   (credentials come from the netrc file only)
es() {
  local url=$1 method=$2 path=$3 body=${4:-}
  local tls=(-k); [[ -n $ES_CACERT ]] && tls=(--cacert "$ES_CACERT")
  local args=(-sS -m 30 "${tls[@]}" --netrc-file "$ES_NETRC" -X "$method" -H 'Content-Type: application/json')
  [[ -n $body ]] && args+=(-d "$body")
  curl "${args[@]}" "$url$path"
}

es_act() {
  if (( DRY_RUN )); then printf '           [dry-run] %s %s %s\n' "$2" "$1$3" "${4:-}"; return 0; fi
  local out; out=$(es "$@" 2>&1) || { warn "$2 $3 on $1 failed: $out"; return 1; }
  [[ $out == *'"error"'* ]] && { warn "$2 $3 on $1: $out"; return 1; }
  log "  $2 $3 -> ok"
}

es_field() { python3 -c "import json,sys; print(json.load(sys.stdin).get('$1',''))" 2>/dev/null; }
