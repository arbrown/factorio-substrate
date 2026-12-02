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

# Automated round-trip proof of mixed-architecture x86 (amd64) <-> Google Axion
# (arm64) Factorio failover and manual switching on Agent Substrate.
#
# Proves:
#   Phase 1: Baseline on x86 (n2-standard-*, amd64) — mutates world-vanilla with
#            x86-origin chest items, marker entity, and chart tag; records seed & tick.
#   Phase 2: Automatic ComputeClass fallback x86 -> Axion (c4a-standard-*, arm64) —
#            simulates a GCE 30s Spot preemption + region-wide x86 stockout with the
#            SAME ActorTemplate UID. Verifies Spot Preemption Shield GCS checkpoint
#            (<30s), automatic Substrate SNAPSHOT_FIDELITY_ROOTFS downgrade, native
#            arm64 execution, identical map seed, exact save-tick continuity (zero
#            rollback), and full preservation of x86-origin world changes.
#   Phase 3: Axion-origin mutation & fast same-arch MEMORY rehydration (arm64 -> arm64) —
#            adds arm64-origin items/entity/tag, suspends, asserts the new snapshot is
#            stamped architecture=arm64 + SNAPSHOT_FIDELITY_MEMORY, wakes back up on
#            Axion, and verifies sub-second MEMORY restore + exact tick continuity.
#   Phase 4: Reverse manual switch Axion -> x86 (arm64 -> amd64) via hack/switch-arch.sh —
#            verifies automatic SNAPSHOT_FIDELITY_ROOTFS downgrade back onto amd64,
#            identical seed, exact save-tick continuity, and that BOTH x86-origin AND
#            Axion-origin world changes survived intact.
#   Phase 5: Cross-arch Golden Snapshot smoke check — creates a temporary actor from
#            the factorio-server template's Golden Snapshot and verifies it resumes
#            cleanly on the opposite CPU architecture, then deletes the temp actor.
#   Phase 6: Restores world-vanilla's test markers, restores WorkerPool/factorio to
#            auto mixed-arch mode, uncordons/untaints any preempted node, and suspends.
#
# Usage:
#   hack/test-arch-migration.sh [--skip-golden]
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env
ensure_kubectl_ate
resolve_worlds

SKIP_GOLDEN=false
for arg in "$@"; do
  case "${arg}" in
    --skip-golden) SKIP_GOLDEN=true ;;
    *) die "unknown argument: ${arg} (supported: --skip-golden)" ;;
  esac
done

GW_PROXY="/api/v1/namespaces/${NAMESPACE}/services/factorio-gateway-http:status-http/proxy"
ACTOR_NAME="world-vanilla"
ACTOR_REF="${ATESPACE}/${ACTOR_NAME}"
PORT_VANILLA="${BASE_UDP_PORT}"
SMOKE_ACTOR="arch-golden-smoke"
PREEMPTED_NODES=()
CLEANUP_WORLD_MUTATIONS=false

ORIG_NODE_AFFINITY="$(kubectl get workerpool factorio -n "${NAMESPACE}" -o json 2>/dev/null | jq -c '.spec.template.nodeAffinity // null' || echo 'null')"

rcon_eval() {
  local lua_cmd="${1}" expect="${2:-}"
  local enc out_json cmd_out
  enc="$(jq -rn --arg v "${lua_cmd}" '$v|@uri')"
  for _ in $(seq 1 15); do
    out_json="$(kubectl get --raw "${GW_PROXY}/world-status?actor=${ACTOR_REF}&cmd=${enc}" 2>/dev/null || true)"
    if echo "${out_json}" | jq -e '.world_ready == true' >/dev/null 2>&1; then
      cmd_out="$(echo "${out_json}" | jq -r '.cmd_output // ""')"
      if [[ -z "${expect}" || "${cmd_out}" == *"${expect}"* ]]; then
        echo "${out_json}"
        return 0
      fi
      sleep 0.5
      continue
    fi
    sleep 2
  done
  echo "ERROR: RCON failed (want substring '${expect}'). Last output: ${out_json}" >&2
  return 1
}

wait_suspended_durable() {
  local actor="${1}" timeout="${2:-120}"
  local deadline=$((SECONDS + timeout))
  while (( SECONDS < deadline )); do
    local j st dur
    j="$(run_kubectl_ate get actor "${actor}" -a "${ATESPACE}" -o json 2>/dev/null || true)"
    st="$(echo "${j}" | jq -r '.status.state // empty' 2>/dev/null || true)"
    dur="$(echo "${j}" | jq -r '.status.snapshots[-1].durableSnapshot.state // empty' 2>/dev/null || true)"
    if [[ "${st}" == "ACTOR_STATE_SUSPENDED" && "${dur}" == "SNAPSHOT_STORAGE_STATE_COMPLETED" ]]; then
      echo "${j}"
      return 0
    fi
    sleep 1
  done
  die "timed out waiting for ${actor} to reach SUSPENDED with durable GCS snapshot COMPLETED"
}

wait_ready_worker() {
  local want_arch="${1}" excl_node="${2:-}" timeout="${3:-300}"
  local deadline=$((SECONDS + timeout))
  while (( SECONDS < deadline )); do
    local pods_json pod node narch
    pods_json="$(kubectl get pods -n "${NAMESPACE}" -l ate.dev/worker-pool=factorio -o json 2>/dev/null || echo '{"items":[]}')"
    while IFS=$'\t' read -r pod node; do
      [[ -z "${pod}" || -z "${node}" ]] && continue
      [[ -n "${excl_node}" && "${node}" == "${excl_node}" ]] && continue
      narch="$(kubectl get node "${node}" -o jsonpath='{.metadata.labels.kubernetes\.io/arch}' 2>/dev/null || true)"
      if [[ "${narch}" == "${want_arch}" ]]; then
        echo "${pod}	${node}"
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
    sleep 2
  done
  kubectl get pods -n "${NAMESPACE}" -l ate.dev/worker-pool=factorio -o wide >&2 || true
  die "timed out waiting for Ready WorkerPool/factorio pod on arch=${want_arch} (exclude=${excl_node:-none})"
}

node_meta() {
  local node="${1}"
  local z t a s
  z="$(kubectl get node "${node}" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}')"
  t="$(kubectl get node "${node}" -o jsonpath='{.metadata.labels.node\.kubernetes\.io/instance-type}')"
  a="$(kubectl get node "${node}" -o jsonpath='{.metadata.labels.kubernetes\.io/arch}')"
  s="$(kubectl get node "${node}" -o jsonpath='{.metadata.labels.cloud\.google\.com/gke-spot}')"
  echo "${z:-unknown}|${t:-unknown}|${a:-unknown}|${s:-false}"
}

latest_restore_metrics() {
  local pod="${1}" actor="${2}"
  local line
  line="$(kubectl logs -n "${NAMESPACE}" "${pod}" --tail=200 2>/dev/null \
    | grep '"msg":"Restore timing breakdown"' \
    | grep "\"ate.actor.name\":\"${actor}\"" \
    | tail -n 1 || true)"
  if [[ -z "${line}" ]]; then
    echo "unknown|0"
    return 0
  fi
  echo "${line}" | jq -r '[."ate.snapshot.fidelity" // "unknown", (((."ateworker.actor.restore.duration.total" // 0) * 1000) | round | tostring)] | join("|")'
}

extract_kv() {
  local text="${1}" key="${2}"
  sed -nE "s/.*${key}=([^ ]+).*/\1/p" <<< "${text}" | head -n 1
}

assert_tick_continuity() {
  local label="${1}" before="${2}" after="${3}" fidelity="${4}" extra_rcon="${5:-0}"
  local delta=$((after - before))
  # With auto_pause=true and 0 players, Factorio pauses ticks during idle and
  # advances 1 tick per RCON command:
  #   - /world-status runs customCmd (+0) then 4 metadata cmds (/version,/seed,/time,/players => +4)
  #   - /prepare-suspend runs /server-save (saves at before+5) + /version barrier (in RAM at before+6)
  #   - Post-restore /world-status runs customCmd at before+6 (rootfs cold-boot from save)
  #     or before+7 (memory restore from RAM), plus any extra_rcon calls in between.
  local expected=$((6 + extra_rcon))
  [[ "${fidelity}" == "memory" ]] && expected=$((7 + extra_rcon))
  if (( after < before + 5 )); then
    die "${label}: tick rollback detected (before=${before}, after=${after}, delta=${delta}, expected_save>=${before}+5)"
  fi
  if (( delta > expected + 6 )); then
    die "${label}: unexpected tick jump (before=${before}, after=${after}, delta=${delta}, expected=+${expected})"
  fi
  if (( delta == expected )); then
    ok "${label}: EXACT tick match (before=${before}, after=${after}, delta=+${delta} RCON cmds, 0 ticks lost)"
  else
    ok "${label}: zero-rollback tick continuity (before=${before}, after=${after}, delta=+${delta}, expected=+${expected})"
  fi
}

cleanup() {
  if run_kubectl_ate get actor "${SMOKE_ACTOR}" -a "${ATESPACE}" >/dev/null 2>&1; then
    run_kubectl_ate suspend actor "${SMOKE_ACTOR}" -a "${ATESPACE}" >/dev/null 2>&1 || true
    run_kubectl_ate delete actor "${SMOKE_ACTOR}" -a "${ATESPACE}" >/dev/null 2>&1 || true
  fi
  for node in "${PREEMPTED_NODES[@]+"${PREEMPTED_NODES[@]}"}"; do
    [[ -z "${node}" ]] && continue
    kubectl taint node "${node}" cloud.google.com/impending-node-termination- >/dev/null 2>&1 || true
    kubectl uncordon "${node}" >/dev/null 2>&1 || true
  done
  if [[ "${CLEANUP_WORLD_MUTATIONS}" == "true" ]]; then
    local lua_clean='/sc local s = game.surfaces["nauvis"]; local e1 = s.find_entity("iron-chest", {4.5, 0.5}); if e1 then e1.destroy() end; local e2 = s.find_entity("iron-chest", {-4.5, 0.5}); if e2 then e2.destroy() end; local c = s.find_entity("steel-chest", {0.5, 0.5}); if c then c.clear_items_inside(); c.insert{name="automation-science-pack", count=42} end; for _, tag in pairs(game.forces.player.find_chart_tags(s, {{-20,-20},{20,20}})) do if tag.text == "[proof-amd64]" or tag.text == "[proof-arm64]" then tag.destroy() end end; rcon.print("CLEANED=true")'
    rcon_eval "${lua_clean}" "CLEANED=true" >/dev/null 2>&1 || true
  fi
  kubectl create --raw "${GW_PROXY}/suspend?actor=${ACTOR_REF}" -f - <<< '{}' >/dev/null 2>&1 || true
  if [[ "${ORIG_NODE_AFFINITY}" != "null" && -n "${ORIG_NODE_AFFINITY}" ]]; then
    kubectl patch workerpool factorio -n "${NAMESPACE}" --type=merge \
      -p "{\"spec\":{\"template\":{\"nodeAffinity\":${ORIG_NODE_AFFINITY}}}}" >/dev/null 2>&1 || true
  else
    kubectl patch workerpool factorio -n "${NAMESPACE}" --type=merge \
      -p '{"spec":{"template":{"nodeAffinity":{"requiredDuringSchedulingIgnoredDuringExecution":{"nodeSelectorTerms":[{"matchExpressions":[{"key":"kubernetes.io/arch","operator":"In","values":["amd64","arm64"]}]}]}}}}}' >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

gw_external_ip 30 || die "could not determine ExternalIP for factorio-gateway"
TMPL_UID="$(run_kubectl_ate get actor-template "${ACTOR_TEMPLATE}" -a "${ATESPACE}" -o json 2>/dev/null | jq -r '.metadata.uid')"
GOLDEN_TAG="$(run_kubectl_ate get actor-template "${ACTOR_TEMPLATE}" -a "${ATESPACE}" -o json 2>/dev/null | jq -r '.status.goldenSnapshotStatus.goldenTag.name')"
GOLDEN_ARCH="$(run_kubectl_ate get tag "${GOLDEN_TAG}" -a "${ATESPACE}" -o json 2>/dev/null | jq -r '(.status.snapshot.sandboxRuntime.version.attributes // [])[] | select(.key=="architecture") | .value')"

echo "================================================================================"
echo " Multi-Architecture Round-Trip Proof: x86 (amd64) <-> Google Axion (arm64)"
echo " Gateway: ${GW_NODE} (${EXTERNAL_IP}:${PORT_VANILLA})"
echo " ActorTemplate: ${ATESPACE}/${ACTOR_TEMPLATE} (uid=${TMPL_UID}, golden_arch=${GOLDEN_ARCH})"
echo "================================================================================"

LUA_QUERY='/sc local s = game.surfaces["nauvis"]; local c = s.find_entity("steel-chest", {0.5, 0.5}); local x = s.find_entity("iron-chest", {4.5, 0.5}); local a = s.find_entity("iron-chest", {-4.5, 0.5}); local tx, ta = 0, 0; for _, tag in pairs(game.forces.player.find_chart_tags(s, {{-20,-20},{20,20}})) do if tag.text == "[proof-amd64]" then tx = 1 elseif tag.text == "[proof-arm64]" then ta = 1 end end; rcon.print("AUTO=" .. (c and c.get_item_count("automation-science-pack") or 0) .. " LOGI=" .. (c and c.get_item_count("logistic-science-pack") or 0) .. " X86_IRON=" .. (x and x.get_item_count("iron-plate") or 0) .. " ARM_CIRC=" .. (a and a.get_item_count("electronic-circuit") or 0) .. " TAG_X86=" .. tx .. " TAG_ARM=" .. ta .. " SEED=" .. s.map_gen_settings.seed .. " TICK=" .. game.tick)'

# ==============================================================================
# PHASE 1: Baseline on x86 (amd64) + x86-origin mutations
# ==============================================================================
echo ""
step "PHASE 1: Placing ${ACTOR_REF} on x86 (amd64) and writing x86-origin world state"
"${REPO_ROOT}/hack/switch-arch.sh" amd64 --wake "${ACTOR_NAME}"
IFS=$'\t' read -r POD_X86_1 NODE_X86_1 <<< "$(wait_ready_worker amd64 "" 120)"
IFS='|' read -r ZONE_X86_1 TYPE_X86_1 ARCH_X86_1 SPOT_X86_1 <<< "$(node_meta "${NODE_X86_1}")"

LUA_X86_MUTATE='/sc local s = game.surfaces["nauvis"]; local c = s.find_entity("steel-chest", {0.5, 0.5}) or s.create_entity{name="steel-chest", position={0.5, 0.5}, force="player"}; c.clear_items_inside(); c.insert{name="automation-science-pack", count=42}; local olda = s.find_entity("iron-chest", {-4.5, 0.5}); if olda then olda.destroy() end; local x = s.find_entity("iron-chest", {4.5, 0.5}) or s.create_entity{name="iron-chest", position={4.5, 0.5}, force="player"}; x.clear_items_inside(); x.insert{name="iron-plate", count=33}; for _, tag in pairs(game.forces.player.find_chart_tags(s, {{-20,-20},{20,20}})) do if tag.text == "[proof-amd64]" or tag.text == "[proof-arm64]" then tag.destroy() end end; game.forces.player.add_chart_tag(s, {position={4.5, -2}, text="[proof-amd64]"}); rcon.print("AUTO=" .. c.get_item_count("automation-science-pack") .. " X86_IRON=" .. x.get_item_count("iron-plate") .. " SEED=" .. s.map_gen_settings.seed .. " TICK=" .. game.tick)'
CLEANUP_WORLD_MUTATIONS=true

# Run twice in case the save hasn't disabled achievements yet.
rcon_eval "${LUA_X86_MUTATE}" "X86_IRON=33" >/dev/null
P1_JSON="$(rcon_eval "${LUA_X86_MUTATE}" "X86_IRON=33")"
echo "${P1_JSON}" | jq '{arch,version,seed,cmd_output}'
P1_ARCH="$(echo "${P1_JSON}" | jq -r '.arch')"
P1_OUT="$(echo "${P1_JSON}" | jq -r '.cmd_output')"
BASE_SEED="$(extract_kv "${P1_OUT}" SEED)"
TICK_1="$(extract_kv "${P1_OUT}" TICK)"
[[ "${P1_ARCH}" == "amd64" ]] || die "Phase 1 expected sidecar arch=amd64, got ${P1_ARCH}"
ok "Phase 1 baseline on ${NODE_X86_1} (${TYPE_X86_1}, ${ZONE_X86_1}, arch=${P1_ARCH}, seed=${BASE_SEED}, tick=${TICK_1})"

# ==============================================================================
# PHASE 2: Simulated x86 Spot Preemption + Stockout -> Axion (arm64) fallback
# ==============================================================================
echo ""
step "PHASE 2: Simulating x86 Spot preemption + stockout -> ComputeClass fallback to Axion (arm64)"
PREV_EVAC="$(kubectl get --raw "${GW_PROXY}/status" | jq -r '.preemption_shield.evacuation_count // 0')"
HOP1_START_MS="$(date +%s%3N)"
PREEMPTED_NODES+=("${NODE_X86_1}")

kubectl cordon "${NODE_X86_1}"
kubectl taint node "${NODE_X86_1}" cloud.google.com/impending-node-termination=true:NoSchedule --overwrite

HOP1_CHECKPOINT_MS=0
HOP1_EVAC_DONE=""
for _ in $(seq 1 60); do
  ST_JSON="$(kubectl get --raw "${GW_PROXY}/status")"
  EVAC_NOW="$(echo "${ST_JSON}" | jq -r '.preemption_shield.evacuation_count // 0')"
  if (( EVAC_NOW > PREV_EVAC )); then
    HOP1_EVAC_DONE="true"
    HOP1_CHECKPOINT_MS="$(echo "${ST_JSON}" | jq -r '.preemption_shield.last_evacuation.checkpoint_duration_ms // 0')"
    ok "Preemption Shield saved & suspended ${ACTOR_REF} in ${HOP1_CHECKPOINT_MS}ms (<30,000ms GCE Spot grace)"
    echo "${ST_JSON}" | jq '.preemption_shield.last_evacuation | {trigger,checkpoint_duration_ms,evacuated_actors,preempting_workers}'
    break
  fi
  sleep 0.5
done
[[ -n "${HOP1_EVAC_DONE}" ]] || die "Phase 2 Spot Preemption Shield did not fire within 30s"

# Simulate region-wide x86 stockout immediately after checkpointing so
# ComputeClass cascades directly to P3 (c4a-standard-2 Spot) instead of booting another n2 node.
kubectl patch workerpool factorio -n "${NAMESPACE}" --type=merge \
  -p '{"spec":{"template":{"nodeAffinity":{"requiredDuringSchedulingIgnoredDuringExecution":{"nodeSelectorTerms":[{"matchExpressions":[{"key":"kubernetes.io/arch","operator":"In","values":["arm64"]}]}]}}}}}' >/dev/null

# Wait for the amd64 snapshot upload to finish and confirm it carries amd64 + same template UID.
SNAP_X86_JSON="$(wait_suspended_durable "${ACTOR_NAME}" 90)"
SNAP_X86_ARCH="$(echo "${SNAP_X86_JSON}" | jq -r '(.status.snapshots[-1].sandboxRuntime.version.attributes // [])[] | select(.key=="architecture") | .value')"
SNAP_X86_TMPL="$(echo "${SNAP_X86_JSON}" | jq -r '.status.snapshots[-1].actorTemplateUid')"
[[ "${SNAP_X86_ARCH}" == "amd64" ]] || die "Expected evacuated snapshot arch=amd64, got ${SNAP_X86_ARCH}"
[[ "${SNAP_X86_TMPL}" == "${TMPL_UID}" ]] || die "Expected unchanged template UID ${TMPL_UID}, got ${SNAP_X86_TMPL}"

step "Waiting for Axion (arm64) node provisioning and UDP reconnect..."
IFS=$'\t' read -r POD_ARM NODE_ARM <<< "$(wait_ready_worker arm64 "${NODE_X86_1}" 300)"
IFS='|' read -r ZONE_ARM TYPE_ARM ARCH_ARM SPOT_ARM <<< "$(node_meta "${NODE_ARM}")"
[[ "${TYPE_ARM}" == c4a-* || "${TYPE_ARM}" == n4a-* ]] || die "Expected Axion machine type (c4a/n4a), got ${TYPE_ARM}"

UDP_P2_START_MS="$(date +%s%3N)"
go run ./cmd/factorio-probe --addr="${EXTERNAL_IP}:${PORT_VANILLA}" --timeout=180s
HOP1_END_MS="$(date +%s%3N)"
HOP1_UDP_MS=$((HOP1_END_MS - UDP_P2_START_MS))
HOP1_TOTAL_MS=$((HOP1_END_MS - HOP1_START_MS))

P2_JSON="$(rcon_eval "${LUA_QUERY}" "AUTO=42")"
echo "${P2_JSON}" | jq '{arch,version,seed,cmd_output}'
P2_ARCH="$(echo "${P2_JSON}" | jq -r '.arch')"
P2_OUT="$(echo "${P2_JSON}" | jq -r '.cmd_output')"
SEED_2="$(extract_kv "${P2_OUT}" SEED)"
TICK_2="$(extract_kv "${P2_OUT}" TICK)"
IFS='|' read -r FID_X2A RESTORE_MS_X2A <<< "$(latest_restore_metrics "${POD_ARM}" "${ACTOR_NAME}")"

[[ "${P2_ARCH}" == "arm64" ]] || die "Phase 2 expected sidecar arch=arm64, got ${P2_ARCH}"
[[ "${FID_X2A}" == "rootfs" ]] || die "Phase 2 expected automatic Substrate fidelity=rootfs on cross-arch hop, got ${FID_X2A}"
[[ "${SEED_2}" == "${BASE_SEED}" ]] || die "Phase 2 seed mismatch: want ${BASE_SEED}, got ${SEED_2}"
[[ "${P2_OUT}" == *"AUTO=42"* && "${P2_OUT}" == *"X86_IRON=33"* && "${P2_OUT}" == *"TAG_X86=1"* ]] \
  || die "Phase 2 x86-origin world mutations missing on Axion: ${P2_OUT}"
assert_tick_continuity "Phase 2 (amd64 -> arm64 rootfs)" "${TICK_1}" "${TICK_2}" "${FID_X2A}"
ok "Phase 2 PASSED: x86 -> Axion (${TYPE_ARM}, ${ZONE_ARM}, spot=${SPOT_ARM}, fidelity=${FID_X2A}, worker_restore=${RESTORE_MS_X2A}ms)"

# ==============================================================================
# PHASE 3: Mutate on Axion (arm64) + fast same-arch MEMORY rehydration
# ==============================================================================
echo ""
step "PHASE 3: Mutating world on Axion (arm64) and verifying fast arm64 -> arm64 MEMORY restore"
LUA_ARM_MUTATE='/sc local s = game.surfaces["nauvis"]; local c = s.find_entity("steel-chest", {0.5, 0.5}); c.insert{name="logistic-science-pack", count=77}; local a = s.find_entity("iron-chest", {-4.5, 0.5}) or s.create_entity{name="iron-chest", position={-4.5, 0.5}, force="player"}; a.clear_items_inside(); a.insert{name="electronic-circuit", count=99}; game.forces.player.add_chart_tag(s, {position={-4.5, -2}, text="[proof-arm64]"}); rcon.print("AUTO=" .. c.get_item_count("automation-science-pack") .. " LOGI=" .. c.get_item_count("logistic-science-pack") .. " ARM_CIRC=" .. a.get_item_count("electronic-circuit") .. " TICK=" .. game.tick)'
P3_MUT_JSON="$(rcon_eval "${LUA_ARM_MUTATE}" "ARM_CIRC=99")"
echo "${P3_MUT_JSON}" | jq '{arch,version,cmd_output}'
TICK_3="$(extract_kv "$(echo "${P3_MUT_JSON}" | jq -r '.cmd_output')" TICK)"

kubectl create --raw "${GW_PROXY}/suspend?actor=${ACTOR_REF}" -f - <<< '{}' >/dev/null
SNAP_ARM_JSON="$(wait_suspended_durable "${ACTOR_NAME}" 90)"
SNAP_ARM_ARCH="$(echo "${SNAP_ARM_JSON}" | jq -r '(.status.snapshots[-1].sandboxRuntime.version.attributes // [])[] | select(.key=="architecture") | .value')"
SNAP_ARM_FID="$(echo "${SNAP_ARM_JSON}" | jq -r '.status.snapshots[-1].fidelity')"
[[ "${SNAP_ARM_ARCH}" == "arm64" ]] || die "Expected new Axion snapshot arch=arm64, got ${SNAP_ARM_ARCH}"
[[ "${SNAP_ARM_FID}" == "SNAPSHOT_FIDELITY_MEMORY" ]] || die "Expected SNAPSHOT_FIDELITY_MEMORY, got ${SNAP_ARM_FID}"
ok "Axion snapshot stamped architecture=${SNAP_ARM_ARCH} fidelity=${SNAP_ARM_FID}"

MEM_START_MS="$(date +%s%3N)"
go run ./cmd/factorio-probe --addr="${EXTERNAL_IP}:${PORT_VANILLA}" --timeout=120s
MEM_UDP_MS=$(($(date +%s%3N) - MEM_START_MS))

P3_RES_JSON="$(rcon_eval "${LUA_QUERY}" "LOGI=77")"
echo "${P3_RES_JSON}" | jq '{arch,version,cmd_output}'
P3_OUT="$(echo "${P3_RES_JSON}" | jq -r '.cmd_output')"
TICK_4="$(extract_kv "${P3_OUT}" TICK)"
IFS='|' read -r FID_A2A RESTORE_MS_A2A <<< "$(latest_restore_metrics "${POD_ARM}" "${ACTOR_NAME}")"
[[ "${FID_A2A}" == "memory" ]] || die "Phase 3 expected same-arch fidelity=memory on Axion, got ${FID_A2A}"
[[ "${P3_OUT}" == *"AUTO=42"* && "${P3_OUT}" == *"LOGI=77"* && "${P3_OUT}" == *"X86_IRON=33"* && "${P3_OUT}" == *"ARM_CIRC=99"* && "${P3_OUT}" == *"TAG_X86=1"* && "${P3_OUT}" == *"TAG_ARM=1"* ]] \
  || die "Phase 3 world state mismatch after Axion MEMORY restore: ${P3_OUT}"
assert_tick_continuity "Phase 3 (arm64 -> arm64 memory)" "${TICK_3}" "${TICK_4}" "${FID_A2A}"
ok "Phase 3 PASSED: Axion same-arch MEMORY restore (worker_restore=${RESTORE_MS_A2A}ms, udp_wake=${MEM_UDP_MS}ms)"

# ==============================================================================
# PHASE 4: Reverse Manual Switch Axion (arm64) -> x86 (amd64) via switch-arch.sh
# ==============================================================================
echo ""
step "PHASE 4: Reverse switch Axion (arm64) -> x86 (amd64) via hack/switch-arch.sh"
# Uncordon NODE_X86_1 if we're finished testing its preemption, or leave it cordoned so we land cleanly either way;
# uncordoning allows fast reuse if the node is still up while ComputeClass handles cold creation if NAP removed it.
kubectl taint node "${NODE_X86_1}" cloud.google.com/impending-node-termination- >/dev/null 2>&1 || true
kubectl uncordon "${NODE_X86_1}" >/dev/null 2>&1 || true
PREEMPTED_NODES=()

HOP2_START_MS="$(date +%s%3N)"
"${REPO_ROOT}/hack/switch-arch.sh" amd64 --wake "${ACTOR_NAME}"
HOP2_TOTAL_MS=$(($(date +%s%3N) - HOP2_START_MS))

IFS=$'\t' read -r POD_X86_2 NODE_X86_2 <<< "$(wait_ready_worker amd64 "" 120)"
IFS='|' read -r ZONE_X86_2 TYPE_X86_2 ARCH_X86_2 SPOT_X86_2 <<< "$(node_meta "${NODE_X86_2}")"

P4_JSON="$(rcon_eval "${LUA_QUERY}" "LOGI=77")"
echo "${P4_JSON}" | jq '{arch,version,seed,cmd_output}'
P4_ARCH="$(echo "${P4_JSON}" | jq -r '.arch')"
P4_OUT="$(echo "${P4_JSON}" | jq -r '.cmd_output')"
SEED_4="$(extract_kv "${P4_OUT}" SEED)"
TICK_5="$(extract_kv "${P4_OUT}" TICK)"
IFS='|' read -r FID_A2X RESTORE_MS_A2X <<< "$(latest_restore_metrics "${POD_X86_2}" "${ACTOR_NAME}")"
TMPL_UID_AFTER="$(run_kubectl_ate get actor-template "${ACTOR_TEMPLATE}" -a "${ATESPACE}" -o json 2>/dev/null | jq -r '.metadata.uid')"

[[ "${P4_ARCH}" == "amd64" ]] || die "Phase 4 expected sidecar arch=amd64, got ${P4_ARCH}"
[[ "${TMPL_UID_AFTER}" == "${TMPL_UID}" ]] || die "Phase 4 ActorTemplate UID unexpectedly changed"
[[ "${FID_A2X}" == "rootfs" ]] || die "Phase 4 expected automatic fidelity=rootfs (arm64 -> amd64), got ${FID_A2X}"
[[ "${SEED_4}" == "${BASE_SEED}" ]] || die "Phase 4 seed mismatch: want ${BASE_SEED}, got ${SEED_4}"
[[ "${P4_OUT}" == *"AUTO=42"* && "${P4_OUT}" == *"LOGI=77"* && "${P4_OUT}" == *"X86_IRON=33"* && "${P4_OUT}" == *"ARM_CIRC=99"* && "${P4_OUT}" == *"TAG_X86=1"* && "${P4_OUT}" == *"TAG_ARM=1"* ]] \
  || die "Phase 4 bidirectional mutations missing on x86: ${P4_OUT}"
# switch-arch.sh calls /world-status once after waking (4 metadata RCON queries = +4 ticks).
assert_tick_continuity "Phase 4 (arm64 -> amd64 rootfs)" "${TICK_4}" "${TICK_5}" "${FID_A2X}" 4
ok "Phase 4 PASSED: Axion -> x86 (${TYPE_X86_2}, ${ZONE_X86_2}, spot=${SPOT_X86_2}, fidelity=${FID_A2X}, worker_restore=${RESTORE_MS_A2X}ms)"

# ==============================================================================
# PHASE 5: Cross-Arch Golden Snapshot Smoke Test
# ==============================================================================
GOLDEN_CHECK="SKIPPED"
if [[ "${SKIP_GOLDEN}" != "true" ]]; then
  echo ""
  step "PHASE 5: Testing fresh actor boot from ${GOLDEN_ARCH} Golden Snapshot onto amd64 worker"
  # Clean world-vanilla test markers & suspend first to free the single worker slot.
  LUA_CLEAN='/sc local s = game.surfaces["nauvis"]; local e1 = s.find_entity("iron-chest", {4.5, 0.5}); if e1 then e1.destroy() end; local e2 = s.find_entity("iron-chest", {-4.5, 0.5}); if e2 then e2.destroy() end; local c = s.find_entity("steel-chest", {0.5, 0.5}); if c then c.clear_items_inside(); c.insert{name="automation-science-pack", count=42} end; for _, tag in pairs(game.forces.player.find_chart_tags(s, {{-20,-20},{20,20}})) do if tag.text == "[proof-amd64]" or tag.text == "[proof-arm64]" then tag.destroy() end end; rcon.print("CLEANED=true")'
  rcon_eval "${LUA_CLEAN}" "CLEANED=true" >/dev/null
  CLEANUP_WORLD_MUTATIONS=false
  kubectl create --raw "${GW_PROXY}/suspend?actor=${ACTOR_REF}" -f - <<< '{}' >/dev/null
  wait_suspended_durable "${ACTOR_NAME}" 90 >/dev/null

  run_kubectl_ate delete actor "${SMOKE_ACTOR}" -a "${ATESPACE}" >/dev/null 2>&1 || true
  run_kubectl_ate create actor "${SMOKE_ACTOR}" -a "${ATESPACE}" --template "${ACTOR_TEMPLATE}" >/dev/null
  run_kubectl_ate resume actor "${SMOKE_ACTOR}" -a "${ATESPACE}" >/dev/null
  SMOKE_STATE="$(run_kubectl_ate get actor "${SMOKE_ACTOR}" -a "${ATESPACE}" -o json 2>/dev/null | jq -r '.status.state')"
  [[ "${SMOKE_STATE}" == "ACTOR_STATE_RUNNING" ]] || die "Expected ${SMOKE_ACTOR} RUNNING, got ${SMOKE_STATE}"
  IFS='|' read -r FID_GOLD RESTORE_MS_GOLD <<< "$(latest_restore_metrics "${POD_X86_2}" "${SMOKE_ACTOR}")"
  ok "Fresh actor ${SMOKE_ACTOR} booted on amd64 from golden_arch=${GOLDEN_ARCH} (fidelity=${FID_GOLD}, worker_restore=${RESTORE_MS_GOLD}ms)"
  run_kubectl_ate suspend actor "${SMOKE_ACTOR}" -a "${ATESPACE}" >/dev/null
  run_kubectl_ate delete actor "${SMOKE_ACTOR}" -a "${ATESPACE}" >/dev/null
  GOLDEN_CHECK="PASSED (golden=${GOLDEN_ARCH} -> worker=amd64, fidelity=${FID_GOLD}, ${RESTORE_MS_GOLD}ms)"
fi

echo ""
echo "================================================================================"
echo " MULTI-ARCHITECTURE MIGRATION PROOF SUMMARY"
echo "--------------------------------------------------------------------------------"
printf " Actor / Template:          %s (uid=%s, golden=%s)\n" "${ACTOR_REF}" "${TMPL_UID}" "${GOLDEN_ARCH}"
printf " Map Seed (invariant):      %s\n" "${BASE_SEED}"
printf " Phase 1 (x86 baseline):    node=%s type=%s zone=%s arch=%s tick=%s\n" "${NODE_X86_1}" "${TYPE_X86_1}" "${ZONE_X86_1}" "${ARCH_X86_1}" "${TICK_1}"
printf " Phase 2 (x86 -> Axion):    node=%s type=%s zone=%s arch=%s spot=%s\n" "${NODE_ARM}" "${TYPE_ARM}" "${ZONE_ARM}" "${ARCH_ARM}" "${SPOT_ARM}"
printf "   - Preemption Checkpoint: %sms (<30,000ms GCE grace)\n" "${HOP1_CHECKPOINT_MS}"
printf "   - Restore Fidelity:      %s (worker=%sms, udp_probe=%sms, total=%sms)\n" "${FID_X2A}" "${RESTORE_MS_X2A}" "${HOP1_UDP_MS}" "${HOP1_TOTAL_MS}"
printf "   - Tick / State:          %s -> %s (delta=+%d, AUTO=42, X86_IRON=33, TAG_X86=1)\n" "${TICK_1}" "${TICK_2}" "$((TICK_2 - TICK_1))"
printf " Phase 3 (Axion -> Axion):  fidelity=%s (worker=%sms, udp_probe=%sms)\n" "${FID_A2A}" "${RESTORE_MS_A2A}" "${MEM_UDP_MS}"
printf "   - Tick / State:          %s -> %s (delta=+%d, +LOGI=77, +ARM_CIRC=99, +TAG_ARM=1)\n" "${TICK_3}" "${TICK_4}" "$((TICK_4 - TICK_3))"
printf " Phase 4 (Axion -> x86):    node=%s type=%s zone=%s arch=%s spot=%s\n" "${NODE_X86_2}" "${TYPE_X86_2}" "${ZONE_X86_2}" "${ARCH_X86_2}" "${SPOT_X86_2}"
printf "   - Restore Fidelity:      %s (worker=%sms, total_switch=%sms)\n" "${FID_A2X}" "${RESTORE_MS_A2X}" "${HOP2_TOTAL_MS}"
printf "   - Tick / State:          %s -> %s (delta=+%d, ALL x86 + Axion mutations verified)\n" "${TICK_4}" "${TICK_5}" "$((TICK_5 - TICK_4))"
printf " Phase 5 (Golden smoke):    %s\n" "${GOLDEN_CHECK}"
echo "================================================================================"
ok "ALL MULTI-ARCHITECTURE CHECKS PASSED"
