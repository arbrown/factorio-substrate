#!/usr/bin/env bash
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Interactive, real-time demo driver for recording a live Factorio cross-arch
# failover (x86 amd64 -> Google Axion arm64 -> x86 amd64) with asciinema.
#
# Auto-records a real-time .cast screencast into casts/ (no idle compression,
# for 1:1 sync with an in-game Factorio video capture) unless --no-record is
# passed or already running inside asciinema.
#
# Usage:
#   ./hack/demo-live-arch-failover.sh [options]
#
# Options:
#   --world <name>    World actor to drive (default: world-vanilla)
#   --cast <path>     Output .cast file path (default: casts/YYYY-MM-DD-HHMMSS-live-axion-failover.cast)
#   --cols <N>        Override asciinema recording width (e.g. 120)
#   --rows <N>        Override asciinema recording height (e.g. 38)
#   --preempt         Trigger Hop 1 via GCE Spot preemption taint instead of direct gateway /suspend
#   --no-record       Skip automatic asciinema recording
#   --no-game-chat    Do not broadcast failover notices to in-game Factorio chat
#   -h, --help        Show this help text
export PATH="${HOME}/.local/bin:${PATH}"
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env
resolve_worlds

ACTOR_NAME="world-vanilla"
CAST_FILE=""
REC_COLS=""
REC_ROWS=""
USE_PREEMPT=false
DO_RECORD=true
GAME_CHAT=true
RAW_ARGS=("$@")

usage() {
  sed -n '/^# Usage:/,/^export PATH=/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --world)
      [[ $# -ge 2 ]] || die "--world requires an actor name"
      ACTOR_NAME="${2#${ATESPACE}/}"
      shift 2
      ;;
    --cast)
      [[ $# -ge 2 ]] || die "--cast requires a file path"
      CAST_FILE="$2"
      shift 2
      ;;
    --cols)
      [[ $# -ge 2 ]] || die "--cols requires a number"
      REC_COLS="$2"
      shift 2
      ;;
    --rows)
      [[ $# -ge 2 ]] || die "--rows requires a number"
      REC_ROWS="$2"
      shift 2
      ;;
    --preempt)
      USE_PREEMPT=true
      shift
      ;;
    --no-record)
      DO_RECORD=false
      shift
      ;;
    --no-game-chat)
      GAME_CHAT=false
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown option: $1 (run with --help)"
      ;;
  esac
done

# Pre-build bin/kubectl-ate and bin/factorio-probe BEFORE starting asciinema so
# viewers don't sit through Go compilation noise during the recorded session.
ensure_kubectl_ate
PROBE_BIN="${REPO_ROOT}/bin/factorio-probe"
if [[ ! -x "${PROBE_BIN}" || "${REPO_ROOT}/cmd/factorio-probe/main.go" -nt "${PROBE_BIN}" ]]; then
  step "Pre-building bin/factorio-probe (excluded from recording)"
  mkdir -p "${REPO_ROOT}/bin"
  (cd "${REPO_ROOT}" && go build -o "${PROBE_BIN}" ./cmd/factorio-probe)
fi

# Self-wrap inside real-time asciinema rec (no -i idle limit) when interactive.
if [[ "${DO_RECORD}" == "true" && -z "${ASCIINEMA_REC:-}" ]]; then
  if ! command -v asciinema >/dev/null 2>&1; then
    warn "asciinema not found on PATH; running without recording (install asciinema or pass --no-record)"
  else
    mkdir -p "${REPO_ROOT}/casts"
    if [[ -z "${CAST_FILE}" ]]; then
      CAST_FILE="${REPO_ROOT}/casts/$(date +%Y-%m-%d-%H%M%S)-live-axion-failover.cast"
    fi
    INNER_CMD="$(printf '%q ' "${BASH_SOURCE[0]}" --no-record --cast "${CAST_FILE}" "${RAW_ARGS[@]+"${RAW_ARGS[@]}"}")"
    REC_ARGS=(
      rec
      --overwrite
      -e TERM
      -t "Factorio on GKE: Live Cross-Arch Failover (x86 amd64 <-> Google Axion arm64)"
      -c "${INNER_CMD}"
    )
    [[ -n "${REC_COLS}" ]] && REC_ARGS+=(--cols "${REC_COLS}")
    [[ -n "${REC_ROWS}" ]] && REC_ARGS+=(--rows "${REC_ROWS}")
    REC_ARGS+=("${CAST_FILE}")

    # Print real UDP connect address OUTSIDE the asciinema recording so it is
    # never captured in the public .cast file.
    if gw_external_ip 5 >/dev/null 2>&1; then
      _port=""
      for _idx in "${!WORLDS[@]}"; do
        if [[ "${WORLDS[$_idx]}" == "${ACTOR_NAME}" ]]; then
          _port="$((BASE_UDP_PORT + _idx))"
          break
        fi
      done
      echo "${C_B}==> Factorio connect address (NOT recorded in .cast): ${C_G}${EXTERNAL_IP}:${_port:-${BASE_UDP_PORT}}${C_0}"
    fi
    echo "${C_B}==> Starting real-time asciinema recording -> ${CAST_FILE}${C_0}"
    echo "    (No idle-time compression — 1:1 wall-clock sync with your game capture.)"
    echo "    (External IP, local home paths, project ID, & player usernames are redacted inside the cast.)"
    rc=0
    asciinema "${REC_ARGS[@]}" || rc=$?
    echo ""
    echo "${C_G}  ✓ Screencast saved: ${CAST_FILE}${C_0}"
    if command -v agg >/dev/null 2>&1; then
      GIF_PATH="${CAST_FILE%.cast}.gif"
      echo "    Render GIF: agg --font-size 16 ${CAST_FILE} ${GIF_PATH}"
    fi
    exit "${rc}"
  fi
fi

# --- Styling (fits cleanly inside 100-col / 120x38 video frames) ---
if [[ -t 1 ]]; then
  B=$'\e[1m'; D=$'\e[2m'; R=$'\e[0m'
  CYN=$'\e[36m'; GRN=$'\e[32m'; YEL=$'\e[33m'; MAG=$'\e[35m'; BLU=$'\e[34m'; RED=$'\e[31m'
else
  B=""; D=""; R=""; CYN=""; GRN=""; YEL=""; MAG=""; BLU=""; RED=""
fi

DEMO_START_MS="$(date +%s%3N)"
GW_PROXY="/api/v1/namespaces/${NAMESPACE}/services/factorio-gateway-http:status-http/proxy"
ACTOR_REF="${ATESPACE}/${ACTOR_NAME}"
PREEMPTED_NODES=()
WAKE_HOLD_ACTIVE=false
WORLD_PORT=""
for idx in "${!WORLDS[@]}"; do
  if [[ "${WORLDS[$idx]}" == "${ACTOR_NAME}" ]]; then
    WORLD_PORT="$((BASE_UDP_PORT + idx))"
    break
  fi
done
[[ -n "${WORLD_PORT}" ]] || die "world '${ACTOR_NAME}' not found in WORLDS_LIST (${WORLDS_LIST})"

ORIG_NODE_AFFINITY="$(kubectl get workerpool factorio -n "${NAMESPACE}" -o json 2>/dev/null | jq -c '.spec.template.nodeAffinity // null' || echo 'null')"

set_wake_hold() {
  local reason="${1:-demo-arch-switch}" ttl="${2:-10m}"
  if kubectl create --raw "${GW_PROXY}/hold?actor=${ACTOR_REF}&enabled=true&ttl=${ttl}&reason=${reason}" -f - <<< '{}' >/dev/null 2>&1; then
    WAKE_HOLD_ACTIVE=true
  fi
}

release_wake_hold() {
  if [[ "${WAKE_HOLD_ACTIVE}" == "true" ]]; then
    kubectl create --raw "${GW_PROXY}/hold?actor=${ACTOR_REF}&enabled=false" -f - <<< '{}' >/dev/null 2>&1 || true
    WAKE_HOLD_ACTIVE=false
  fi
}

cleanup() {
  release_wake_hold
  for node in "${PREEMPTED_NODES[@]+"${PREEMPTED_NODES[@]}"}"; do
    [[ -z "${node}" ]] && continue
    kubectl taint node "${node}" cloud.google.com/impending-node-termination- >/dev/null 2>&1 || true
    kubectl uncordon "${node}" >/dev/null 2>&1 || true
  done
}
trap cleanup EXIT

ate() {
  run_kubectl_ate "$@" 2>/dev/null
}

now_ms() { date +%s%3N; }

fmt_ms() {
  local ms="$1"
  awk -v m="${ms}" 'BEGIN {
    if (m < 1000) printf "%dms", m;
    else printf "%.1fs", m / 1000.0;
  }'
}

fmt_elapsed_clock() {
  local ms=$(($(now_ms) - DEMO_START_MS))
  local total_tenths=$((ms / 100))
  local tenths=$((total_tenths % 10))
  local total_sec=$((total_tenths / 10))
  local mins=$((total_sec / 60))
  local secs=$((total_sec % 60))
  printf "T+%02d:%02d.%d" "${mins}" "${secs}" "${tenths}"
}

ts() {
  printf "${D}[%s %s]${R}" "$(date +%H:%M:%S)" "$(fmt_elapsed_clock)"
}

log_stage() {
  printf "%s %s%s%s\n" "$(ts)" "${B}${CYN}" "$*" "${R}"
}

log_note() {
  printf "                      ${D}%s${R}\n" "$*"
}

log_ok() {
  printf "%s ${GRN}✔ %s${R}\n" "$(ts)" "$*"
}

log_warn() {
  printf "%s ${YEL}! %s${R}\n" "$(ts)" "$*"
}

arch_label() {
  case "$1" in
    amd64) echo "x86 Intel Ice Lake (amd64)" ;;
    arm64) echo "Google Axion C4A (arm64)" ;;
    *)     echo "$1" ;;
  esac
}

arch_badge() {
  case "$1" in
    amd64) printf "${B}${BLU}[AMD64 · x86 Intel Ice Lake]${R}" ;;
    arm64) printf "${B}${MAG}[ARM64 · Google Axion C4A]${R}" ;;
    *)     printf "${B}[%s]${R}" "$1" ;;
  esac
}

flush_stdin() {
  if [[ -r /dev/tty ]]; then
    while read -rsn1 -t 0.01 _ </dev/tty 2>/dev/null; do :; done
  fi
}

wait_for_key() {
  local prompt="$1"
  local var_name="${2:-_KEY}"
  local k=""
  flush_stdin
  echo ""
  printf "${B}${YEL}  ▶ %s${R} " "${prompt}"
  IFS= read -rsn1 k </dev/tty || true
  echo ""
  echo ""
  printf -v "${var_name}" '%s' "${k}"
}

rcon_status() {
  local lua_cmd="${1:-}"
  local url="${GW_PROXY}/world-status?actor=${ACTOR_REF}"
  if [[ -n "${lua_cmd}" ]]; then
    local enc
    enc="$(jq -rn --arg v "${lua_cmd}" '$v|@uri')"
    url="${url}&cmd=${enc}"
  fi
  for _ in $(seq 1 15); do
    local out
    out="$(kubectl get --raw "${url}" 2>/dev/null || true)"
    if echo "${out}" | jq -e '.world_ready == true' >/dev/null 2>&1; then
      echo "${out}"
      return 0
    fi
    sleep 1
  done
  return 1
}

game_broadcast() {
  local msg="$1"
  [[ "${GAME_CHAT}" == "true" ]] || return 0
  local lua
  lua="$(printf '/sc game.print(%s, {r=0.35, g=0.9, b=1.0})' "$(jq -rn --arg m "${msg}" '$m|@json')")"
  local enc
  enc="$(jq -rn --arg v "${lua}" '$v|@uri')"
  kubectl get --raw "${GW_PROXY}/world-status?actor=${ACTOR_REF}&cmd=${enc}" >/dev/null 2>&1 || true
}

get_active_worker() {
  local want_arch="${1:-}"
  local pods_json pod node narch
  pods_json="$(kubectl get pods -n "${NAMESPACE}" -l ate.dev/worker-pool=factorio -o json 2>/dev/null || echo '{"items":[]}')"
  while IFS=$'\t' read -r pod node; do
    [[ -z "${pod}" || -z "${node}" ]] && continue
    narch="$(kubectl get node "${node}" -o jsonpath='{.metadata.labels.kubernetes\.io/arch}' 2>/dev/null || true)"
    if [[ -z "${want_arch}" || "${narch}" == "${want_arch}" ]]; then
      echo "${pod}	${node}	${narch}"
      return 0
    fi
  done < <(echo "${pods_json}" | jq -r '
    .items[]
    | select(.metadata.deletionTimestamp == null)
    | select(.status.phase == "Running")
    | select((.spec.nodeName // "") != "")
    | select(([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) > 0)
    | [.metadata.name, .spec.nodeName] | @tsv
  ')
  return 1
}

get_warm_worker_node() {
  local want_arch="$1"
  kubectl get nodes -l "cloud.google.com/compute-class=factorio-substrate-worker,kubernetes.io/arch=${want_arch}" \
    -o json 2>/dev/null | jq -r '
      [.items[]
        | select(.spec.unschedulable != true)
        | select(([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) > 0)
        | .metadata.name
      ] | first // ""'
}

node_meta() {
  local node="$1"
  local z t a s
  z="$(kubectl get node "${node}" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}' 2>/dev/null || true)"
  t="$(kubectl get node "${node}" -o jsonpath='{.metadata.labels.node\.kubernetes\.io/instance-type}' 2>/dev/null || true)"
  a="$(kubectl get node "${node}" -o jsonpath='{.metadata.labels.kubernetes\.io/arch}' 2>/dev/null || true)"
  s="$(kubectl get node "${node}" -o jsonpath='{.metadata.labels.cloud\.google\.com/gke-spot}' 2>/dev/null || true)"
  echo "${z:-unknown}|${t:-unknown}|${a:-unknown}|${s:-false}"
}

patch_worker_arch() {
  local arch_vals_json="$1"
  local replicas="$2"
  local patch_json
  patch_json="$(kubectl get workerpool factorio -n "${NAMESPACE}" -o json | python3 -c '
import json, sys
wp = json.load(sys.stdin)
arch_vals = json.loads(sys.argv[1])
replicas = int(sys.argv[2])
tmpl = wp.setdefault("spec", {}).setdefault("template", {})
terms = (
    tmpl.setdefault("nodeAffinity", {})
    .setdefault("requiredDuringSchedulingIgnoredDuringExecution", {})
    .setdefault("nodeSelectorTerms", [{"matchExpressions": []}])
)
if not terms:
    terms.append({"matchExpressions": []})
exprs = [e for e in terms[0].get("matchExpressions", []) if e.get("key") != "kubernetes.io/arch"]
exprs.insert(0, {"key": "kubernetes.io/arch", "operator": "In", "values": arch_vals})
terms[0]["matchExpressions"] = exprs
tols = tmpl.get("tolerations", [])
if not any(t.get("key") == "kubernetes.io/arch" and (t.get("operator") == "Exists" or t.get("value") == "arm64") for t in tols):
    tols.append({"key": "kubernetes.io/arch", "operator": "Equal", "value": "arm64", "effect": "NoSchedule"})
print(json.dumps({"spec": {"replicas": replicas, "template": {"nodeAffinity": tmpl["nodeAffinity"], "tolerations": tols}}}))
' "${arch_vals_json}" "${replicas}")"
  kubectl patch workerpool factorio -n "${NAMESPACE}" --type=merge -p "${patch_json}" >/dev/null
  if (( replicas > 0 )); then
    # Refresh gateway's scale-up grace window so idleReaperLoop doesn't scale to 0 during cold node boot.
    kubectl create --raw "${GW_PROXY}/scale?replicas=${replicas}" -f - <<< '{}' >/dev/null 2>&1 || true
  fi
}

wait_worker_with_narration() {
  local target_arch="$1" excl_node="${2:-}"
  local start_ms last_keepalive_ms
  start_ms="$(now_ms)"
  last_keepalive_ms="${start_ms}"
  local last_phase=""
  local hint_machine="c4a-standard-2 Spot (hyperdisk-balanced)"
  [[ "${target_arch}" == "amd64" ]] && hint_machine="n2-standard-2 Spot (pd-balanced)"

  while true; do
    local now elapsed_ms
    now="$(now_ms)"
    elapsed_ms=$((now - start_ms))
    if (( elapsed_ms > 360000 )); then
      printf "\n" >&2
      die "timed out waiting for ${target_arch} worker pod"
    fi
    if (( now - last_keepalive_ms >= 45000 )); then
      kubectl create --raw "${GW_PROXY}/scale?replicas=${MAX_ACTIVE_WORLDS}" -f - <<< '{}' >/dev/null 2>&1 || true
      last_keepalive_ms="${now}"
    fi

    local pods_json pod node phase ready reason narch
    pods_json="$(kubectl get pods -n "${NAMESPACE}" -l ate.dev/worker-pool=factorio -o json 2>/dev/null || echo '{"items":[]}')"
    # Find newest non-deleting pod targeting the new architecture.
    # Use '|' delimiter (not tab) so bash read does not collapse empty fields.
    IFS='|' read -r pod node phase ready reason < <(echo "${pods_json}" | jq -r --arg excl "${excl_node}" '
      [ .items[]
        | select(.metadata.deletionTimestamp == null)
        | select((.spec.nodeName // "") == "" or (.spec.nodeName != $excl))
        | select(
            ([.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[]?.matchExpressions[]?
              | select(.key == "kubernetes.io/arch") | .values[]] | join(",")) == "'"${target_arch}"'"
          )
      ]
      | sort_by(.metadata.creationTimestamp) | last
      | if . == null then "||Waiting|false|"
        else [
          .metadata.name,
          (.spec.nodeName // ""),
          (.status.phase // "Pending"),
          (if ([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) > 0 then "true" else "false" end),
          (.status.containerStatuses[0].state.waiting.reason // "")
        ] | join("|") end
    ')

    if [[ -n "${node}" ]]; then
      narch="$(kubectl get node "${node}" -o jsonpath='{.metadata.labels.kubernetes\.io/arch}' 2>/dev/null || true)"
      if [[ "${narch}" == "${target_arch}" && "${phase}" == "Running" && "${ready}" == "true" ]]; then
        printf "\r\033[K" >&2
        echo "${pod}	${node}	${elapsed_ms}"
        return 0
      fi
    fi

    local desc=""
    if [[ -z "${pod}" ]]; then
      desc="Reconciling WorkerPool deployment..."
    elif [[ -z "${node}" ]]; then
      desc="Pod Pending — ComputeClass provisioning ${hint_machine}..."
    elif [[ -n "${reason}" ]]; then
      desc="Scheduled on ${node} — ${reason}..."
    else
      desc="Scheduled on ${node} — starting ateworker & registering with Substrate..."
    fi

    if [[ "${desc}" != "${last_phase}" ]]; then
      if [[ -n "${last_phase}" ]]; then
        printf "\r\033[K" >&2
        log_note "↳ ${desc} ($(fmt_ms "${elapsed_ms}"))" >&2
      else
        log_note "↳ ${desc}" >&2
      fi
      last_phase="${desc}"
    fi
    printf "\r                      ${D}⏳ elapsed: %s  (%s)${R}\033[K" "$(fmt_ms "${elapsed_ms}")" "${phase:-Pending}" >&2
    sleep 1
  done
}

summarize_gcs_snapshot() {
  local snap_uri="$1"
  [[ -n "${snap_uri}" ]] || return 0
  local listing
  listing="$(gcloud storage ls -l "${snap_uri}/**" 2>/dev/null || true)"
  [[ -n "${listing}" ]] || return 0
  echo "${listing}" | awk '
    function fmt(b) {
      if (b >= 1048576) return sprintf("%.1f MiB", b/1048576.0);
      if (b >= 1024) return sprintf("%.0f KiB", b/1024.0);
      return sprintf("%d B", b);
    }
    $1 ~ /^[0-9]+$/ {
      sz = $1 + 0; path = $3;
      if (path ~ /\/fs\//) fs += sz;
      else if (path ~ /\/rootfs\//) rootfs += sz;
      else if (path ~ /(pages|checkpoint)/) ram += sz;
    }
    END {
      if (ram + fs + rootfs > 0)
        printf "RAM %s (skipped on cross-arch) | /factorio durableDir %s | rootfs overlay %s", fmt(ram), fmt(fs), fmt(rootfs);
    }
  '
}

latest_restore_metrics() {
  local pod="$1"
  local line
  line="$(kubectl logs -n "${NAMESPACE}" "${pod}" --tail=200 2>/dev/null \
    | grep '"msg":"Restore timing breakdown"' \
    | grep "\"ate.actor.name\":\"${ACTOR_NAME}\"" \
    | tail -n 1 || true)"
  if [[ -z "${line}" ]]; then
    echo "unknown|0"
    return 0
  fi
  echo "${line}" | jq -r '[."ate.snapshot.fidelity" // "unknown", (((."ateworker.actor.restore.duration.total" // 0) * 1000) | round | tostring)] | join("|")'
}

print_world_card() {
  local title="$1" arch="$2" node="$3" mtype="$4" zone="$5" spot="$6" ver="$7" seed="$8" tick="$9" players="${10}" snap_line="${11}"
  local spot_txt="On-Demand"
  [[ "${spot}" == "true" ]] && spot_txt="Spot"
  local color="${BLU}"
  [[ "${arch}" == "arm64" ]] && color="${MAG}"
  echo ""
  printf "${color}┌─ ${B}%s${R}${color} ──────────────────────────────────────────────────────────${R}\n" "${title}"
  printf "${color}│${R}  ${B}World:${R}        %s  ${D}(Factorio %s · seed %s)${R}\n" "${ACTOR_REF}" "${ver}" "${seed}"
  printf "${color}│${R}  ${B}Endpoint:${R}     ${B}${GRN}<gateway>:%s/udp${R}  ${D}(factorio-gateway hostPort)${R}\n" "${WORLD_PORT}"
  printf "${color}│${R}  ${B}Architecture:${R} %s\n" "$(arch_badge "${arch}")"
  printf "${color}│${R}  ${B}Worker Node:${R}  %s  ${D}(%s · %s · %s)${R}\n" "${node}" "${mtype}" "${zone}" "${spot_txt}"
  printf "${color}│${R}  ${B}Game Tick:${R}    ${B}%s${R}   ${D}|${R}   ${B}Players:${R} %s online\n" "${tick}" "${players}"
  if [[ -n "${snap_line}" ]]; then
    printf "${color}│${R}  ${B}Last Snap:${R}    %s\n" "${snap_line}"
  fi
  printf "${color}└──────────────────────────────────────────────────────────────────────────────${R}\n"
}

query_tick_and_players() {
  local json
  json="$(rcon_status '/sc rcon.print("TICK=" .. game.tick .. " ONLINE=" .. #game.connected_players)')" || return 1
  local arch ver seed out tick online players_str
  arch="$(echo "${json}" | jq -r '.arch // "unknown"')"
  ver="$(echo "${json}" | jq -r '.version // "unknown"')"
  seed="$(echo "${json}" | jq -r '.seed // "unknown"')"
  out="$(echo "${json}" | jq -r '.cmd_output // ""')"
  tick="$(sed -nE 's/.*TICK=([0-9]+).*/\1/p' <<< "${out}" | head -n 1)"
  online="$(sed -nE 's/.*ONLINE=([0-9]+).*/\1/p' <<< "${out}" | head -n 1)"
  players_str="$(echo "${json}" | jq -r '.players // "Players (0):"' | tr '\n' ' ' | sed 's/  */ /g; s/ *$//')"
  echo "${arch}|${ver}|${seed}|${tick:-0}|${online:-0}|${players_str}"
}

run_failover() {
  local from_arch="$1" to_arch="$2" mode="$3" # mode: switch | preempt
  local hop_start_ms
  hop_start_ms="$(now_ms)"

  echo ""
  printf "${B}════════════════════════════════════════════════════════════════════════════════${R}\n"
  printf "  %s  ${B}LIVE ARCHITECTURE SWITCH:${R}  %s  ${B}→${R}  %s\n" "$(ts)" "$(arch_badge "${from_arch}")" "$(arch_badge "${to_arch}")"
  printf "${B}════════════════════════════════════════════════════════════════════════════════${R}\n"

  # 1/5 Capture live tick & notify in-game chat
  log_stage "[1/5] Recording live game state & notifying connected players..."
  game_broadcast "[Substrate] Switching server live: $(arch_label "${from_arch}") -> $(arch_label "${to_arch}"). Saving world now..."
  local pre_arch pre_ver pre_seed pre_tick pre_online pre_players
  IFS='|' read -r pre_arch pre_ver pre_seed pre_tick pre_online pre_players <<< "$(query_tick_and_players)"
  local cur_pod cur_node cur_narch prev_snap_uuid
  IFS=$'\t' read -r cur_pod cur_node cur_narch <<< "$(get_active_worker "" || echo $'\t\t')"
  prev_snap_uuid="$(ate get actor "${ACTOR_NAME}" -a "${ATESPACE}" -o json | jq -r '.status.snapshots[-1].uuid // ""')"
  log_ok "Pre-failover state captured: arch=${pre_arch} · tick=${pre_tick} · online=${pre_online} · seed=${pre_seed}"

  # 2/5 Write full checkpoint (RAM + rootfs + /factorio durableDir) & upload to GCS
  local ckpt_start_ms
  ckpt_start_ms="$(now_ms)"
  if [[ "${mode}" == "preempt" && -n "${cur_node}" ]]; then
    log_stage "[2/5] Simulating GCE 30s Spot preemption on ${cur_node} (Spot Preemption Shield)..."
    log_note "↳ Gateway will catch termination taint, run RCON /server-save, and write full checkpoint (MEMORY + rootfs + durableDir)."
    log_note "↳ Holding UDP auto-wake so live client keepalives cannot re-wake onto the outgoing ${from_arch} node."
    set_wake_hold "preempt-switch-to-${to_arch}" "10m"
    local prev_evac
    prev_evac="$(kubectl get --raw "${GW_PROXY}/status" 2>/dev/null | jq -r '.preemption_shield.evacuation_count // 0')"
    PREEMPTED_NODES+=("${cur_node}")
    kubectl cordon "${cur_node}" >/dev/null
    kubectl taint node "${cur_node}" cloud.google.com/impending-node-termination=true:NoSchedule --overwrite >/dev/null
    local evac_ms=0
    for _ in $(seq 1 60); do
      local st_j evac_now
      st_j="$(kubectl get --raw "${GW_PROXY}/status" 2>/dev/null || true)"
      evac_now="$(echo "${st_j}" | jq -r '.preemption_shield.evacuation_count // 0' 2>/dev/null || echo 0)"
      if (( evac_now > prev_evac )); then
        evac_ms="$(echo "${st_j}" | jq -r '.preemption_shield.last_evacuation.checkpoint_duration_ms // 0')"
        break
      fi
      sleep 0.5
    done
    (( evac_ms > 0 )) || die "Spot Preemption Shield did not trigger within 30s"
    log_ok "Spot Preemption Shield wrote full checkpoint in $(fmt_ms "${evac_ms}") (<30s GCE grace)"
  else
    log_stage "[2/5] Writing FULL checkpoint (RCON /server-save + RAM + rootfs + /factorio durableDir)..."
    log_note "↳ Players will see Factorio pause/disconnect now while Agent Substrate checkpoints state to GCS."
    log_note "↳ Holding UDP auto-wake until the ${to_arch} worker is Ready (blocks client keepalive retries)."
    WAKE_HOLD_ACTIVE=true
    kubectl create --raw "${GW_PROXY}/suspend?actor=${ACTOR_REF}&hold=true&ttl=10m&reason=demo-switch-to-${to_arch}" -f - <<< '{}' >/dev/null
    local suspend_ms=$(($(now_ms) - ckpt_start_ms))
    log_ok "Local full checkpoint & RCON /server-save complete in $(fmt_ms "${suspend_ms}")"
  fi

  # Patch affinity immediately in preempt mode so ComputeClass does not spin up a same-arch replacement.
  local arch_json="[\"${to_arch}\"]"
  if [[ "${mode}" == "preempt" ]]; then
    patch_worker_arch "${arch_json}" "${MAX_ACTIVE_WORLDS}"
  fi

  # Wait for durable GCS upload
  local snap_uuid snap_arch snap_fid snap_uri gcs_state
  local gcs_deadline=$((SECONDS + 90))
  while (( SECONDS < gcs_deadline )); do
    local ajson cur_uuid
    ajson="$(ate get actor "${ACTOR_NAME}" -a "${ATESPACE}" -o json || true)"
    cur_uuid="$(echo "${ajson}" | jq -r '.status.snapshots[-1].uuid // empty' 2>/dev/null || true)"
    gcs_state="$(echo "${ajson}" | jq -r '.status.snapshots[-1].durableSnapshot.state // empty' 2>/dev/null || true)"
    if [[ -n "${cur_uuid}" && "${cur_uuid}" != "${prev_snap_uuid}" && "${gcs_state}" == "SNAPSHOT_STORAGE_STATE_COMPLETED" ]]; then
      snap_uuid="${cur_uuid}"
      snap_arch="$(echo "${ajson}" | jq -r '(.status.snapshots[-1].sandboxRuntime.version.attributes // [])[] | select(.key=="architecture") | .value')"
      snap_fid="$(echo "${ajson}" | jq -r '.status.snapshots[-1].fidelity // ""')"
      snap_uri="$(echo "${ajson}" | jq -r '.status.snapshots[-1].durableSnapshot.object.snapshotUri // ""')"
      break
    fi
    printf "\r                      ${D}⏳ uploading full checkpoint to GCS (%s)...${R}\033[K" "$(fmt_ms "$(($(now_ms) - ckpt_start_ms))")"
    sleep 0.5
  done
  printf "\r\033[K"
  [[ -n "${snap_uuid:-}" ]] || die "timed out waiting for GCS snapshot upload"
  local ckpt_total_ms=$(($(now_ms) - ckpt_start_ms))
  log_ok "Durable GCS upload COMPLETED in $(fmt_ms "${ckpt_total_ms}") (snap=${snap_uuid:0:8} · arch=${snap_arch} · ${snap_fid})"
  local sizes
  sizes="$(summarize_gcs_snapshot "${snap_uri}")"
  [[ -n "${sizes}" ]] && log_note "↳ ${sizes}"

  # 3/5 Target new architecture in ComputeClass & wait for Ready worker node
  local prewarmed_node
  prewarmed_node="$(get_warm_worker_node "${to_arch}")"
  if [[ -n "${prewarmed_node}" ]]; then
    log_stage "[3/5] Switching worker pod onto pre-warmed $(arch_label "${to_arch}") node..."
    log_note "↳ Updating WorkerPool nodeAffinity -> ${to_arch} (reusing warm ComputeClass node ${prewarmed_node})."
  else
    log_stage "[3/5] Provisioning $(arch_label "${to_arch}") worker via ComputeClass/factorio-substrate-worker..."
    if [[ "${to_arch}" == "arm64" ]]; then
      log_note "↳ Updating WorkerPool nodeAffinity -> arm64 (cascades to Priority 3: c4a-standard-2 Spot, hyperdisk-balanced)."
    else
      log_note "↳ Updating WorkerPool nodeAffinity -> amd64 (cascades to Priority 1: n2-standard-2 Spot, pd-balanced)."
    fi
  fi
  if [[ "${mode}" != "preempt" ]]; then
    patch_worker_arch "${arch_json}" "${MAX_ACTIVE_WORLDS}"
  fi
  local new_pod new_node node_wait_ms
  IFS=$'\t' read -r new_pod new_node node_wait_ms <<< "$(wait_worker_with_narration "${to_arch}" "${cur_node}")"
  local new_zone new_type new_narch new_spot
  IFS='|' read -r new_zone new_type new_narch new_spot <<< "$(node_meta "${new_node}")"
  if [[ -n "${prewarmed_node}" ]]; then
    log_ok "Worker Ready on warm node in $(fmt_ms "${node_wait_ms}") — ${new_type} · ${new_zone} · arch=${new_narch} · spot=${new_spot}"
  else
    log_ok "Worker Ready in $(fmt_ms "${node_wait_ms}") — ${new_type} · ${new_zone} · arch=${new_narch} · spot=${new_spot}"
  fi

  # 4/5 Restore filesystem checkpoint only (MEMORY -> ROOTFS automatic cross-arch fallback)
  log_stage "[4/5] Restoring FILESYSTEM CHECKPOINT ONLY (automatic cross-arch MEMORY → ROOTFS fallback)..."
  log_note "↳ Skipping ${from_arch} RAM checkpoint (${from_arch} != ${to_arch})."
  if [[ -n "${prewarmed_node}" ]]; then
    log_note "↳ Starting native ${to_arch} Factorio 2.1 image + restoring /factorio durableDir & empty rootfs overlay."
  else
    log_note "↳ Pulling native ${to_arch} Factorio 2.1 image + restoring /factorio durableDir & empty rootfs overlay."
  fi
  release_wake_hold
  local wake_start_ms
  wake_start_ms="$(now_ms)"
  "${PROBE_BIN}" --addr="${EXTERNAL_IP}:${WORLD_PORT}" --timeout=180s >/dev/null 2>&1
  local wake_ms=$(($(now_ms) - wake_start_ms))
  local fid restore_ms
  IFS='|' read -r fid restore_ms <<< "$(latest_restore_metrics "${new_pod}")"
  log_ok "Substrate restore complete — observed fidelity=${fid} · worker_restore=$(fmt_ms "${restore_ms}") · udp_wake=$(fmt_ms "${wake_ms}")"

  # 5/5 Verify live world & show status card
  log_stage "[5/5] Verifying live Factorio world on $(arch_label "${to_arch}")..."
  local post_arch post_ver post_seed post_tick post_online post_players
  IFS='|' read -r post_arch post_ver post_seed post_tick post_online post_players <<< "$(query_tick_and_players)"
  [[ "${post_arch}" == "${to_arch}" ]] || die "expected sidecar arch=${to_arch}, got ${post_arch}"
  local tick_delta=$((post_tick - pre_tick))
  local hop_total_ms=$(($(now_ms) - hop_start_ms))

  local tick_note="0 ticks rolled back"
  if (( tick_delta < 0 )); then
    log_warn "Tick decreased (${pre_tick} -> ${post_tick}); inspect save ordering"
    tick_note="delta=${tick_delta}"
  elif (( pre_online == 0 && tick_delta == 6 )); then
    tick_note="exact save-tick match (+6 paused RCON cmds)"
  elif (( pre_online > 0 )); then
    tick_note="0 rolled back (+${tick_delta} live ticks before /server-save)"
  else
    tick_note="0 rolled back (+${tick_delta} RCON ticks)"
  fi

  log_ok "LIVE on ${post_arch} in $(fmt_ms "${hop_total_ms}") total · seed=${post_seed} · tick ${pre_tick} → ${post_tick} (${tick_note})"
  print_world_card \
    "WORLD READY ON $(tr '[:lower:]' '[:upper:]' <<< "${to_arch}")" \
    "${post_arch}" "${new_node}" "${new_type}" "${new_zone}" "${new_spot}" \
    "${post_ver}" "${post_seed}" "${post_tick}" "${post_online}" \
    "restored via ${fid} from ${from_arch} snap ${snap_uuid:0:8}"

  printf "\n  ${B}${GRN}► RECONNECT IN FACTORIO NOW  (port %s/udp)${R}\n" "${WORLD_PORT}"
  log_note "(Server process restarted for native ${to_arch} binary, so click Connect in Factorio.)"

  # Export last-hop summary variables for final comparison table
  LAST_HOP_NODE="${new_node}"
  LAST_HOP_TYPE="${new_type}"
  LAST_HOP_ZONE="${new_zone}"
  LAST_HOP_CKPT_MS="${ckpt_total_ms}"
  LAST_HOP_NODE_MS="${node_wait_ms}"
  LAST_HOP_FID="${fid}"
  LAST_HOP_RESTORE_MS="${restore_ms}"
  LAST_HOP_TOTAL_MS="${hop_total_ms}"
  LAST_HOP_TICK_BEFORE="${pre_tick}"
  LAST_HOP_TICK_AFTER="${post_tick}"
  LAST_HOP_SEED="${post_seed}"
}

# ==============================================================================
# START OF RECORDED DEMO
# ==============================================================================
clear 2>/dev/null || true
printf "${B}════════════════════════════════════════════════════════════════════════════════${R}\n"
printf "  ${B}Factorio on GKE + Agent Substrate — Live Cross-Architecture Failover Demo${R}\n"
printf "  ${D}x86 Intel Ice Lake (amd64)  ⇄  Google Axion C4A (arm64)  ·  Real-Time Sync${R}\n"
printf "${B}════════════════════════════════════════════════════════════════════════════════${R}\n"
printf "  ${D}Wall-clock start: %s  (local %s)${R}\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(date +%H:%M:%S\ %Z)"
if [[ -n "${CAST_FILE}" ]]; then
  printf "  ${D}Recording:        casts/%s${R}\n" "$(basename "${CAST_FILE}")"
fi
if [[ "${USE_PREEMPT}" == "true" ]]; then
  printf "  ${D}Hop 1 trigger:    GCE Spot preemption simulation (cordon + taint)${R}\n"
fi
echo ""

gw_external_ip 20 || die "could not determine ExternalIP for factorio-gateway"
ensure_atelet_arm64_toleration

TMPL_UID="$(ate get actor-template "${ACTOR_TEMPLATE}" -a "${ATESPACE}" -o json | jq -r '.metadata.uid // "unknown"')"
GOLDEN_TAG="$(ate get actor-template "${ACTOR_TEMPLATE}" -a "${ATESPACE}" -o json | jq -r '.status.goldenSnapshotStatus.goldenTag.name // ""')"
GOLDEN_ARCH="unknown"
if [[ -n "${GOLDEN_TAG}" ]]; then
  GOLDEN_ARCH="$(ate get tag "${GOLDEN_TAG}" -a "${ATESPACE}" -o json | jq -r '(.status.snapshot.sandboxRuntime.version.attributes // [])[] | select(.key=="architecture") | .value' || echo unknown)"
fi
log_note "Template: ${ATESPACE}/${ACTOR_TEMPLATE} (uid=${TMPL_UID:0:8} · golden_arch=${GOLDEN_ARCH}) · ComputeClass: factorio-substrate-worker"
_warm_amd="$(get_warm_worker_node amd64)"
_warm_arm="$(get_warm_worker_node arm64)"
if [[ -n "${_warm_amd}" && -n "${_warm_arm}" ]]; then
  log_note "Cluster mode: pre-warmed multi-arch nodes (amd64 + arm64 both Ready)"
fi

# Ensure starting state: world-vanilla RUNNING on amd64
log_stage "Preparing baseline: ${ACTOR_REF} on x86 Intel Ice Lake (amd64)..."
START_POD=""
START_NODE=""
START_ARCH=""
if IFS=$'\t' read -r START_POD START_NODE START_ARCH <<< "$(get_active_worker amd64 || true)" && [[ -n "${START_POD}" ]]; then
  log_ok "Warm x86 worker already running: ${START_NODE}"
else
  # If another world or arm64 worker is active, safely suspend world-vanilla first.
  CUR_STATE="$(ate get actor "${ACTOR_NAME}" -a "${ATESPACE}" -o json | jq -r '.status.state // ""')"
  if [[ "${CUR_STATE}" == "ACTOR_STATE_RUNNING" || "${CUR_STATE}" == "ACTOR_STATE_RESUMING" ]]; then
    log_note "↳ Suspending active world to GCS before moving baseline to amd64..."
    WAKE_HOLD_ACTIVE=true
    kubectl create --raw "${GW_PROXY}/suspend?actor=${ACTOR_REF}&hold=true&ttl=10m&reason=demo-baseline-amd64" -f - <<< '{}' >/dev/null || true
    for _ in $(seq 1 60); do
      gs="$(ate get actor "${ACTOR_NAME}" -a "${ATESPACE}" -o json | jq -r '.status.snapshots[-1].durableSnapshot.state // ""')"
      st="$(ate get actor "${ACTOR_NAME}" -a "${ATESPACE}" -o json | jq -r '.status.state // ""')"
      [[ "${st}" == "ACTOR_STATE_SUSPENDED" && "${gs}" == "SNAPSHOT_STORAGE_STATE_COMPLETED" ]] && break
      sleep 1
    done
  fi
  patch_worker_arch '["amd64"]' "${MAX_ACTIVE_WORLDS}"
  IFS=$'\t' read -r START_POD START_NODE _boot_ms <<< "$(wait_worker_with_narration amd64 "")"
  release_wake_hold
  log_ok "x86 baseline worker Ready in $(fmt_ms "${_boot_ms}"): ${START_NODE}"
fi

# Wake world-vanilla if not already running
CUR_STATE="$(ate get actor "${ACTOR_NAME}" -a "${ATESPACE}" -o json | jq -r '.status.state // ""')"
if [[ "${CUR_STATE}" != "ACTOR_STATE_RUNNING" ]]; then
  log_note "↳ Waking ${ACTOR_REF} via UDP (<gateway>:${WORLD_PORT})..."
  "${PROBE_BIN}" --addr="${EXTERNAL_IP}:${WORLD_PORT}" --timeout=180s >/dev/null 2>&1
fi

IFS='|' read -r S_ZONE S_TYPE S_ARCH S_SPOT <<< "$(node_meta "${START_NODE}")"
IFS='|' read -r W_ARCH W_VER W_SEED W_TICK W_ONLINE _W_PLAYERS <<< "$(query_tick_and_players)"
SNAP_INFO="$(ate get actor "${ACTOR_NAME}" -a "${ATESPACE}" -o json | jq -r '
  .status.snapshots[-1]
  | "\(.fidelity // "none") · arch=\(((.sandboxRuntime.version.attributes // [])[]? | select(.key=="architecture") | .value) // "none") · GCS=\(.durableSnapshot.state // "none")"
' 2>/dev/null || true)"

print_world_card \
  "BASELINE — RUNNING ON X86 (AMD64)" \
  "${W_ARCH}" "${START_NODE}" "${S_TYPE}" "${S_ZONE}" "${S_SPOT}" \
  "${W_VER}" "${W_SEED}" "${W_TICK}" "${W_ONLINE}" "${SNAP_INFO}"

echo ""
printf "  ${B}Instructions:${R}\n"
printf "    1. Connect in Factorio to ${B}${GRN}%s${R} ${D}(port %s/udp)${R}\n" "${ACTOR_REF}" "${WORLD_PORT}"
printf "    2. Make a visible change in-game (chop a tree, move items, place a chest).\n"
printf "    3. Come back here and press ${B}ANY KEY${R} to force a live failover to ${B}${MAG}Google Axion (arm64)${R}.\n"

wait_for_key "Press ANY KEY to force failover: x86 (amd64) → Google Axion (arm64)..."

# ==============================================================================
# HOP 1: x86 (amd64) -> Google Axion (arm64)
# ==============================================================================
HOP1_MODE="switch"
[[ "${USE_PREEMPT}" == "true" ]] && HOP1_MODE="preempt"
run_failover "amd64" "arm64" "${HOP1_MODE}"

H1_TYPE="${LAST_HOP_TYPE}"; H1_ZONE="${LAST_HOP_ZONE}"
H1_CKPT="${LAST_HOP_CKPT_MS}"; H1_NODE_WAIT="${LAST_HOP_NODE_MS}"
H1_FID="${LAST_HOP_FID}"; H1_RESTORE="${LAST_HOP_RESTORE_MS}"; H1_TOTAL="${LAST_HOP_TOTAL_MS}"
H1_T_PRE="${LAST_HOP_TICK_BEFORE}"; H1_T_POST="${LAST_HOP_TICK_AFTER}"

echo ""
printf "  ${B}Next step:${R}\n"
printf "    1. Reconnect in Factorio (port ${B}${GRN}%s/udp${R}) and verify your x86 change survived on ${B}${MAG}Axion (arm64)${R}.\n" "${WORLD_PORT}"
printf "    2. Make a ${B}second${R} change in-game while running natively on ARM64.\n"
printf "    3. Press ${B}SPACE${R} (or any key) to fail back to ${B}${BLU}x86 Intel Ice Lake (amd64)${R}.\n"

wait_for_key "Press SPACE to fail back: Google Axion (arm64) → x86 (amd64)..."

# Uncordon preempted x86 node before failback if --preempt was used.
for node in "${PREEMPTED_NODES[@]+"${PREEMPTED_NODES[@]}"}"; do
  [[ -z "${node}" ]] && continue
  kubectl taint node "${node}" cloud.google.com/impending-node-termination- >/dev/null 2>&1 || true
  kubectl uncordon "${node}" >/dev/null 2>&1 || true
done
PREEMPTED_NODES=()

# ==============================================================================
# HOP 2: Google Axion (arm64) -> x86 (amd64)
# ==============================================================================
run_failover "arm64" "amd64" "switch"

H2_TYPE="${LAST_HOP_TYPE}"; H2_ZONE="${LAST_HOP_ZONE}"
H2_CKPT="${LAST_HOP_CKPT_MS}"; H2_NODE_WAIT="${LAST_HOP_NODE_MS}"
H2_FID="${LAST_HOP_FID}"; H2_RESTORE="${LAST_HOP_RESTORE_MS}"; H2_TOTAL="${LAST_HOP_TOTAL_MS}"
H2_T_PRE="${LAST_HOP_TICK_BEFORE}"; H2_T_POST="${LAST_HOP_TICK_AFTER}"

# ==============================================================================
# FINAL SUMMARY
# ==============================================================================
echo ""
printf "${B}════════════════════════════════════════════════════════════════════════════════${R}\n"
printf "  ${B}LIVE ROUND-TRIP SUMMARY — %s (seed %s · template %s)${R}\n" "${ACTOR_REF}" "${W_SEED}" "${TMPL_UID:0:8}"
printf "${B}────────────────────────────────────────────────────────────────────────────────${R}\n"
printf "  ${B}%-22s %-15s %-13s %-8s %-9s %-9s %s${R}\n" "Stage" "Machine" "Zone" "Fidelity" "Ckpt+GCS" "Restore" "Tick"
printf "  %-22s %-15s %-13s %-8s %-9s %-9s %s\n" \
  "Start (amd64)" "${S_TYPE}" "${S_ZONE}" "—" "—" "—" "${W_TICK}"
printf "  %-22s %-15s %-13s %-8s %-9s %-9s %s → %s\n" \
  "Hop 1: x86 → Axion" "${H1_TYPE}" "${H1_ZONE}" "${H1_FID}" "$(fmt_ms "${H1_CKPT}")" "$(fmt_ms "${H1_RESTORE}")" "${H1_T_PRE}" "${H1_T_POST}"
printf "  %-22s %-15s %-13s %-8s %-9s %-9s %s → %s\n" \
  "Hop 2: Axion → x86" "${H2_TYPE}" "${H2_ZONE}" "${H2_FID}" "$(fmt_ms "${H2_CKPT}")" "$(fmt_ms "${H2_RESTORE}")" "${H2_T_PRE}" "${H2_T_POST}"
printf "${B}────────────────────────────────────────────────────────────────────────────────${R}\n"
printf "  ${D}Total wall-clock hop times:  Hop 1 = %s (worker %s)  |  Hop 2 = %s (worker %s)${R}\n" \
  "$(fmt_ms "${H1_TOTAL}")" "$(fmt_ms "${H1_NODE_WAIT}")" "$(fmt_ms "${H2_TOTAL}")" "$(fmt_ms "${H2_NODE_WAIT}")"
printf "${B}════════════════════════════════════════════════════════════════════════════════${R}\n"

echo ""
printf "  Reconnect in Factorio (port ${B}${GRN}%s/udp${R}) to verify ${B}both${R} changes are intact on x86!\n" "${WORLD_PORT}"
END_KEY=""
wait_for_key "When done verifying: press SPACE to suspend & restore auto mode (or 'k' to keep server running)..." END_KEY

if [[ "${END_KEY}" == "k" || "${END_KEY}" == "K" ]]; then
  log_ok "Keeping ${ACTOR_REF} running on amd64 (auto-suspends after ${IDLE_TIMEOUT} idle)."
  log_note "↳ Run 'make switch-arch ARCH=auto' later to re-enable automatic mixed-arch fallback."
else
  log_stage "Suspending ${ACTOR_REF} to GCS and restoring WorkerPool to auto mixed-arch mode..."
  WAKE_HOLD_ACTIVE=true
  kubectl create --raw "${GW_PROXY}/suspend?actor=${ACTOR_REF}&hold=true&ttl=2m&reason=demo-restore-auto" -f - <<< '{}' >/dev/null || true
  for _ in $(seq 1 60); do
    st="$(ate get actor "${ACTOR_NAME}" -a "${ATESPACE}" -o json | jq -r '.status.state // ""')"
    gs="$(ate get actor "${ACTOR_NAME}" -a "${ATESPACE}" -o json | jq -r '.status.snapshots[-1].durableSnapshot.state // ""')"
    [[ "${st}" == "ACTOR_STATE_SUSPENDED" && "${gs}" == "SNAPSHOT_STORAGE_STATE_COMPLETED" ]] && break
    sleep 1
  done
  if [[ "${ORIG_NODE_AFFINITY}" != "null" && -n "${ORIG_NODE_AFFINITY}" ]]; then
    kubectl patch workerpool factorio -n "${NAMESPACE}" --type=merge \
      -p "{\"spec\":{\"template\":{\"nodeAffinity\":${ORIG_NODE_AFFINITY}}}}" >/dev/null 2>&1 || true
  else
    patch_worker_arch '["amd64","arm64"]' "${MAX_ACTIVE_WORLDS}"
  fi
  kubectl rollout status deployment/factorio -n "${NAMESPACE}" --timeout=120s >/dev/null 2>&1 || true
  release_wake_hold
  log_ok "${ACTOR_REF} saved & suspended; WorkerPool restored to auto (amd64 + arm64 fallback)."
fi

log_ok "Demo finished at $(date +%H:%M:%S) ($(fmt_elapsed_clock))."
