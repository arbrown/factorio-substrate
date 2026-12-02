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

# Safely switches WorkerPool/factorio between x86 (amd64), Google Axion (arm64),
# and automatic mixed-architecture ComputeClass fallback (auto).
#
# Usage:
#   hack/switch-arch.sh --status
#   hack/switch-arch.sh <arm64|amd64|auto> [--wake <actor>] [--recreate-template] [--wait-ready]
#
# Aliases: axion -> arm64, x86 -> amd64, mixed -> auto
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_env
ensure_kubectl_ate
resolve_worlds

GW_PROXY="/api/v1/namespaces/${NAMESPACE}/services/factorio-gateway-http:status-http/proxy"
WAKE_HOLD_ACTIVE=false

set_wake_hold_all() {
  local reason="${1:-switch-arch}"
  if kubectl create --raw "${GW_PROXY}/hold?actor=all&enabled=true&ttl=10m&reason=${reason}" -f - <<< '{}' >/dev/null 2>&1; then
    WAKE_HOLD_ACTIVE=true
  fi
}

release_wake_hold_all() {
  if [[ "${WAKE_HOLD_ACTIVE}" == "true" ]]; then
    kubectl create --raw "${GW_PROXY}/hold?actor=all&enabled=false" -f - <<< '{}' >/dev/null 2>&1 || true
    WAKE_HOLD_ACTIVE=false
  fi
}

trap release_wake_hold_all EXIT

usage() {
  cat <<'EOF'
Usage:
  hack/switch-arch.sh --status
  hack/switch-arch.sh <arm64|amd64|auto> [--wake <actor>] [--recreate-template] [--wait-ready]

Targets:
  arm64 | axion   Pin WorkerPool/factorio to Google Axion ARM64 (c4a-standard-2/4)
  amd64 | x86     Pin WorkerPool/factorio to Intel Ice Lake x86 (n2-standard-2/4)
  auto  | mixed   Allow both amd64 and arm64 (automatic ComputeClass cascade)

Options:
  --status             Print current arch affinity, ComputeClass cascade, golden snapshot arch, & actor snapshots
  --wake <actor>       Wake this world after switching (e.g. world-vanilla or factorio/world-vanilla)
  --recreate-template  Rebuild factorio-server ActorTemplate Golden Snapshot on the target architecture
  --wait-ready         Scale WorkerPool to at least MAX_ACTIVE_WORLDS and wait for a Ready worker on target arch
EOF
}

print_status() {
  echo "=== ComputeClass/factorio-substrate-worker priorities ==="
  kubectl get computeclass factorio-substrate-worker -o json 2>/dev/null \
    | jq -r '.spec.priorities | to_entries[] | "  P\(.key + 1): \(.value.machineType) spot=\(.value.spot // false) disk=\(.value.storage.bootDiskType // "default") cpu=\(.value.minCpuPlatform // "default")"' \
    || warn "ComputeClass factorio-substrate-worker not found"

  echo ""
  echo "=== WorkerPool/factorio ==="
  kubectl get workerpool factorio -n "${NAMESPACE}" -o json 2>/dev/null | jq '{
    replicas: .spec.replicas,
    readyReplicas: (.status.readyReplicas // 0),
    archAffinity: ([.spec.template.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[]?.matchExpressions[]? | select(.key=="kubernetes.io/arch") | .values[]] | unique),
    workerImage: .spec.workerImage
  }' || warn "WorkerPool factorio not found"

  echo ""
  echo "=== Active Nodes ==="
  kubectl get nodes -o custom-columns='NAME:.metadata.name,ARCH:.metadata.labels.kubernetes\.io/arch,TYPE:.metadata.labels.node\.kubernetes\.io/instance-type,ZONE:.metadata.labels.topology\.kubernetes\.io/zone,SPOT:.metadata.labels.cloud\.google\.com/gke-spot'

  echo ""
  echo "=== Golden Snapshot ==="
  local tmpl_json golden_tag
  tmpl_json="$(run_kubectl_ate get actor-template "${ACTOR_TEMPLATE}" -a "${ATESPACE}" -o json 2>/dev/null || true)"
  golden_tag="$(echo "${tmpl_json}" | jq -r '.status.goldenSnapshotStatus.goldenTag.name // empty' 2>/dev/null || true)"
  if [[ -n "${golden_tag}" ]]; then
    run_kubectl_ate get tag "${golden_tag}" -a "${ATESPACE}" -o json 2>/dev/null | jq '{
      templateUid: .metadata.name,
      fidelity: .status.snapshot.fidelity,
      arch: ((.status.snapshot.sandboxRuntime.version.attributes // [])[] | select(.key=="architecture") | .value)
    }' || true
  else
    echo "  (no golden snapshot)"
  fi

  echo ""
  echo "=== World Actors Latest Snapshot Arch ==="
  run_kubectl_ate get actors -a "${ATESPACE}" -o json 2>/dev/null | jq -r '
    .actors[]?
    | select(.actorTemplate.name == "'"${ACTOR_TEMPLATE}"'")
    | [
        .metadata.name,
        .status.state,
        ((.status.snapshots[-1].sandboxRuntime.version.attributes // [])[]? | select(.key=="architecture") | .value) // "none",
        (.status.snapshots[-1].fidelity // "none"),
        (.status.snapshots[-1].durableSnapshot.state // "none")
      ]
    | @tsv
  ' | awk -F'\t' '{printf "  %-20s %-24s snap_arch=%-6s fidelity=%-25s gcs=%s\n", $1, $2, $3, $4, $5}' || true
}

TARGET_RAW=""
WAKE_ACTORS=()
DO_RECREATE_TEMPLATE=false
WAIT_READY=false
STATUS_ONLY=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --status)
      STATUS_ONLY=true
      shift
      ;;
    --wake)
      [[ $# -ge 2 ]] || die "--wake requires an actor name (e.g. world-vanilla)"
      WAKE_ACTORS+=("$2")
      WAIT_READY=true
      shift 2
      ;;
    --recreate-template)
      DO_RECREATE_TEMPLATE=true
      WAIT_READY=true
      shift
      ;;
    --wait-ready)
      WAIT_READY=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      die "unknown option: $1 (run with --help)"
      ;;
    *)
      [[ -z "${TARGET_RAW}" ]] || die "unexpected extra argument: $1"
      TARGET_RAW="$1"
      shift
      ;;
  esac
done

if [[ "${STATUS_ONLY}" == "true" ]]; then
  print_status
  exit 0
fi

[[ -n "${TARGET_RAW}" ]] || { usage >&2; exit 1; }

TARGET_ARCH=""
ARCH_VALUES_JSON=""
case "${TARGET_RAW,,}" in
  arm64|axion)
    TARGET_ARCH="arm64"
    ARCH_VALUES_JSON='["arm64"]'
    ;;
  amd64|x86|x86_64)
    TARGET_ARCH="amd64"
    ARCH_VALUES_JSON='["amd64"]'
    ;;
  auto|mixed)
    TARGET_ARCH="auto"
    ARCH_VALUES_JSON='["amd64","arm64"]'
    ;;
  *)
    die "invalid target architecture '${TARGET_RAW}' (want arm64|axion, amd64|x86, or auto|mixed)"
    ;;
esac

port_for_actor() {
  local want="${1#${ATESPACE}/}" idx
  for idx in "${!WORLDS[@]}"; do
    if [[ "${WORLDS[$idx]}" == "${want}" ]]; then
      echo "$((BASE_UDP_PORT + idx))"
      return 0
    fi
  done
  return 1
}

wait_actor_suspended_durable() {
  local actor_name="${1#${ATESPACE}/}" timeout="${2:-90}"
  local deadline=$((SECONDS + timeout))
  while (( SECONDS < deadline )); do
    local ajson st snap_count dur_state
    ajson="$(run_kubectl_ate get actor "${actor_name}" -a "${ATESPACE}" -o json 2>/dev/null || true)"
    st="$(echo "${ajson}" | jq -r '.status.state // empty' 2>/dev/null || true)"
    snap_count="$(echo "${ajson}" | jq -r '(.status.snapshots // []) | length' 2>/dev/null || echo 0)"
    dur_state="$(echo "${ajson}" | jq -r '.status.snapshots[-1].durableSnapshot.state // empty' 2>/dev/null || true)"
    if [[ "${st}" == "ACTOR_STATE_SUSPENDED" ]] && [[ "${snap_count}" -eq 0 || "${dur_state}" == "SNAPSHOT_STORAGE_STATE_COMPLETED" ]]; then
      return 0
    fi
    sleep 1
  done
  die "timed out waiting for ${ATESPACE}/${actor_name} to finish durable GCS snapshot upload"
}

wait_worker_on_arch() {
  local want_arch="${1}" timeout="${2:-300}"
  local deadline=$((SECONDS + timeout))
  local last_keepalive="${SECONDS}"
  while (( SECONDS < deadline )); do
    if (( SECONDS - last_keepalive >= 45 )); then
      kubectl create --raw "${GW_PROXY}/scale?replicas=${MAX_ACTIVE_WORLDS}" -f - <<< '{}' >/dev/null 2>&1 || true
      last_keepalive="${SECONDS}"
    fi
    local pods_json pod node node_arch
    pods_json="$(kubectl get pods -n "${NAMESPACE}" -l ate.dev/worker-pool=factorio -o json 2>/dev/null || echo '{"items":[]}')"
    while IFS=$'\t' read -r pod node; do
      [[ -z "${pod}" || -z "${node}" ]] && continue
      node_arch="$(kubectl get node "${node}" -o jsonpath='{.metadata.labels.kubernetes\.io/arch}' 2>/dev/null || true)"
      if [[ "${want_arch}" == "auto" && ( "${node_arch}" == "amd64" || "${node_arch}" == "arm64" ) ]] || [[ "${node_arch}" == "${want_arch}" ]]; then
        echo "${pod}	${node}	${node_arch}"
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
  die "timed out waiting for Ready WorkerPool/factorio pod on arch=${want_arch}"
}

step "Ensuring ate-system/atelet tolerates kubernetes.io/arch=arm64:NoSchedule"
ensure_atelet_arm64_toleration

# 1. Discover any currently active worlds and cleanly save + suspend them to GCS.
GW_STATUS="$(kubectl get --raw "${GW_PROXY}/status" 2>/dev/null || true)"
PREV_RUNNING=()
if [[ -n "${GW_STATUS}" ]]; then
  while IFS= read -r ref; do
    [[ -n "${ref}" ]] && PREV_RUNNING+=("${ref}")
  done < <(echo "${GW_STATUS}" | jq -r '.worlds[]? | select(.state == "RUNNING" or .state == "RESUMING") | .actor')
fi

# Also check Substrate control plane directly in case an actor was resumed outside gateway.
while IFS= read -r name; do
  [[ -z "${name}" ]] && continue
  ref="${ATESPACE}/${name}"
  if [[ ! " ${PREV_RUNNING[*]:-} " == *" ${ref} "* ]]; then
    PREV_RUNNING+=("${ref}")
  fi
done < <(run_kubectl_ate get actors -a "${ATESPACE}" -o json 2>/dev/null | jq -r '
  .actors[]?
  | select(.actorTemplate.name == "'"${ACTOR_TEMPLATE}"'")
  | select(.status.state == "ACTOR_STATE_RUNNING" or .status.state == "ACTOR_STATE_RESUMING")
  | .metadata.name
')

if (( ${#PREV_RUNNING[@]} > 0 )); then
  step "Saving and suspending ${#PREV_RUNNING[@]} active world(s) to GCS before switching to ${TARGET_ARCH}"
  set_wake_hold_all "switch-arch-${TARGET_ARCH}"
  for ref in "${PREV_RUNNING[@]}"; do
    echo "    -> /prepare-suspend + SuspendActor (with wake hold) for ${ref}"
    kubectl create --raw "${GW_PROXY}/suspend?actor=${ref}&hold=true&ttl=10m&reason=switch-arch-${TARGET_ARCH}" -f - <<< '{}' >/dev/null 2>&1 \
      || run_kubectl_ate suspend actor "${ref#${ATESPACE}/}" -a "${ATESPACE}" >/dev/null 2>&1 || true
    wait_actor_suspended_durable "${ref}" 120
    ok "${ref} suspended with durable GCS snapshot COMPLETED"
  done
  WAIT_READY=true
fi

# 2. Patch WorkerPool/factorio nodeAffinity and arm64 toleration cleanly.
CUR_REPLICAS="$(kubectl get workerpool factorio -n "${NAMESPACE}" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 0)"
CUR_REPLICAS="${CUR_REPLICAS:-0}"
if (( CUR_REPLICAS > 0 )) && [[ "${WAKE_HOLD_ACTIVE}" != "true" ]]; then
  set_wake_hold_all "switch-arch-${TARGET_ARCH}"
fi
NEW_REPLICAS="${CUR_REPLICAS}"
if [[ "${WAIT_READY}" == "true" && "${NEW_REPLICAS}" -lt 1 ]]; then
  NEW_REPLICAS="${MAX_ACTIVE_WORLDS}"
fi

step "Updating WorkerPool/factorio nodeAffinity kubernetes.io/arch In ${ARCH_VALUES_JSON} (replicas=${NEW_REPLICAS})"
PATCH_JSON="$(kubectl get workerpool factorio -n "${NAMESPACE}" -o json | python3 -c '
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
has_arm_tol = any(t.get("key") == "kubernetes.io/arch" and (t.get("operator") == "Exists" or t.get("value") == "arm64") for t in tols)
if not has_arm_tol:
    tols.append({"key": "kubernetes.io/arch", "operator": "Equal", "value": "arm64", "effect": "NoSchedule"})

patch = {
    "spec": {
        "replicas": replicas,
        "template": {
            "nodeAffinity": tmpl["nodeAffinity"],
            "tolerations": tols,
        },
    }
}
print(json.dumps(patch))
' "${ARCH_VALUES_JSON}" "${NEW_REPLICAS}")"

kubectl patch workerpool factorio -n "${NAMESPACE}" --type=merge -p "${PATCH_JSON}" >/dev/null
if (( NEW_REPLICAS > 0 )); then
  kubectl create --raw "${GW_PROXY}/scale?replicas=${NEW_REPLICAS}" -f - <<< '{}' >/dev/null 2>&1 || true
fi

# If a worker pod is running on a non-matching arch right now, deployment rollout replaces it automatically;
# wait for rollout when replicas > 0.
ACTIVE_POD=""
ACTIVE_NODE=""
ACTIVE_ARCH=""
if (( NEW_REPLICAS > 0 )) || [[ "${WAIT_READY}" == "true" ]]; then
  step "Waiting for WorkerPool/factorio rollout onto target architecture (${TARGET_ARCH})..."
  kubectl rollout status deployment/factorio -n "${NAMESPACE}" --timeout=360s
  IFS=$'\t' read -r ACTIVE_POD ACTIVE_NODE ACTIVE_ARCH <<< "$(wait_worker_on_arch "${TARGET_ARCH}" 300)"
  NODE_TYPE="$(kubectl get node "${ACTIVE_NODE}" -o jsonpath='{.metadata.labels.node\.kubernetes\.io/instance-type}')"
  NODE_ZONE="$(kubectl get node "${ACTIVE_NODE}" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}')"
  NODE_SPOT="$(kubectl get node "${ACTIVE_NODE}" -o jsonpath='{.metadata.labels.cloud\.google\.com/gke-spot}')"
  ok "Worker ready: pod=${ACTIVE_POD} node=${ACTIVE_NODE} arch=${ACTIVE_ARCH} type=${NODE_TYPE} zone=${NODE_ZONE} spot=${NODE_SPOT:-false}"
else
  ok "WorkerPool/factorio updated while scaled to 0 (next UDP wake will provision arch=${TARGET_ARCH})"
fi

# Release UDP wake hold now that the old-architecture worker pod has been replaced.
release_wake_hold_all

# 3. Optional Golden Snapshot rebuild on the new architecture.
if [[ "${DO_RECREATE_TEMPLATE}" == "true" ]]; then
  step "Rebuilding '${ACTOR_TEMPLATE}' Golden Snapshot on arch=${ACTIVE_ARCH:-${TARGET_ARCH}}"
  RECREATE_TEMPLATE=true "${REPO_ROOT}/hack/deploy-actors.sh" template
fi

# 4. Re-wake previously active worlds and/or explicit --wake targets.
RESUME_LIST=()
for ref in "${PREV_RUNNING[@]+"${PREV_RUNNING[@]}"}"; do
  [[ -n "${ref}" ]] && RESUME_LIST+=("${ref}")
done
for w in "${WAKE_ACTORS[@]+"${WAKE_ACTORS[@]}"}"; do
  [[ -z "${w}" ]] && continue
  ref="${ATESPACE}/${w#${ATESPACE}/}"
  if [[ ! " ${RESUME_LIST[*]:-} " == *" ${ref} "* ]]; then
    RESUME_LIST+=("${ref}")
  fi
done

if (( ${#RESUME_LIST[@]} > 0 )); then
  gw_external_ip 30 || die "could not determine ExternalIP for factorio-gateway"
  for ref in "${RESUME_LIST[@]}"; do
    local_port="$(port_for_actor "${ref}" || true)"
    step "Resuming ${ref} on ${ACTIVE_ARCH:-${TARGET_ARCH}}..."
    if [[ -n "${local_port}" ]]; then
      go run ./cmd/factorio-probe --addr="${EXTERNAL_IP}:${local_port}" --timeout=240s
    fi
    world_json="$(kubectl get --raw "${GW_PROXY}/world-status?actor=${ref}" 2>/dev/null || true)"
    if [[ -n "${world_json}" ]]; then
      got_arch="$(echo "${world_json}" | jq -r '.arch // "unknown"')"
      got_ver="$(echo "${world_json}" | jq -r '.version // "unknown"')"
      got_seed="$(echo "${world_json}" | jq -r '.seed // "unknown"')"
      if [[ "${TARGET_ARCH}" != "auto" && "${got_arch}" != "${TARGET_ARCH}" ]]; then
        die "expected ${ref} to resume on arch=${TARGET_ARCH}, got arch=${got_arch}"
      fi
      ok "Resumed ${ref}: arch=${got_arch} version=${got_ver} seed=${got_seed}"
    fi
  done
  if [[ -n "${ACTIVE_POD}" ]]; then
    restore_line="$(kubectl logs -n "${NAMESPACE}" "${ACTIVE_POD}" --tail=100 2>/dev/null | grep '"msg":"Restore timing breakdown"' | tail -n 1 || true)"
    if [[ -n "${restore_line}" ]]; then
      fid="$(echo "${restore_line}" | jq -r '."ate.snapshot.fidelity" // "unknown"' 2>/dev/null || echo "unknown")"
      dur="$(echo "${restore_line}" | jq -r '."ateworker.actor.restore.duration.total" // 0' 2>/dev/null || echo "0")"
      ok "Substrate restore telemetry: fidelity=${fid} worker_restore_sec=${dur}"
    fi
  fi
fi

ok "Architecture switch complete (mode=${TARGET_ARCH})"
