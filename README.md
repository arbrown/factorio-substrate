# Factorio on Agent Substrate (`factorio-ate`)

Running stateful, UDP-based dedicated game servers (`factoriotools/factorio:stable`) as on-demand, auto-suspending **Agent Substrate (`ate.dev/v1`) Actors** on GKE, with **multi-world multiplexing** over a single warm `WorkerPool` pod.

This repository is the companion implementation to the follow-up post on [Factorio on GKE with Spot VMs and Auto-Shutdown](https://wasd.drewbrown.me/posts/factorio-gke-spot/).

See [`TRADEOFFS.md`](TRADEOFFS.md) for a detailed breakdown of the 11 architectural challenges ("holes poked") and how this implementation resolves them without modifying Agent Substrate.

---

## Architecture Overview

```
Factorio Client (UDP :34197 Vanilla / :34198 Deathworld / ...)
       │
       ▼  (GCP VPC Firewall Rule udp:34197-34297 -> Node hostPort)
┌──────────────────────────────────────────────────────────┐
│ factorio-gateway Pod (Spot control-pool, always-on)     │
│  1. Listens on dynamic hostPorts for arbitrary maps      │
│  2. Drops small/malformed internet UDP scanner packets   │
│  3. If target world is SUSPENDED:                        │
│     • Preempts & saves any other idle world on the pool  │
│     • Wakes Actor via atenet-router (mTLS WSS :443/ws)   │
│     • Buffers initial UDP handshake datagrams            │
│  4. Opens WebSocket tunnel via atenet-router (:443/ws)   │
│     with header `ate-target-actor: factorio/<world>`     │
│  5. Tracks bidirectional UDP traffic; after 10m of       │
│     silence, triggers RCON `/server-save` + SuspendActor │
└──────────────────────────┬───────────────────────────────┘
                           │ WebSocket Frame: [2B addrLen][client IP:port][UDP payload]
                           ▼ (via atenet-router -> atelet -> Actor Pod netns)
┌──────────────────────────────────────────────────────────┐
│ Factorio Actor Sandbox (gVisor runsc + durableDir /factorio)
│  ┌────────────────────────┐   127.0.0.1:34197/UDP        │
│  │ factorio-sidecar (:80) │ ◄──────────────────────────► │
│  │  • /ws UDP bridge      │   127.0.0.1:27015/TCP (RCON) │
│  │  • /readyz UDP probe   │   ┌────────────────────────┐ │
│  │  • /prepare-suspend    │   │ factoriotools/factorio │ │
│  │  • /status RCON stats  │   │  Headless Server 2.1.x │ │
│  └────────────────────────┘   └────────────────────────┘ │
└──────────────────────────────────────────────────────────┘
```

### Multi-World Multiplexing on a Single Warm Worker
By default, we deploy:
- **1 warm `WorkerPool` pod** (`factorio`, `replicas: 1`)
- **4 distinct Factorio `Actor` worlds**, each generating its own custom map preset, super-dense resource settings (`map-gen-settings.json`), server name/description, charted map tags, and starter kit chest on first connect:
  1. `factorio/world-vanilla` (`:34197/UDP`) — **`[Substrate #1] Super-Dense Megabase (600% Rich Ores)`**: `--preset rich-resources` with 600% richness (`richness: 6, size: 4, frequency: 2`), peaceful mode, huge starting area (`3x`), zero cliffs, and a starter chest with Power Armor, Exoskeletons, Roboports, and Express Belts.
  2. `factorio/world-deathworld` (`:34198/UDP`) — **`[Substrate #2] Deathworld Biter Swarm (400% Enemy Bases)`**: `--preset death-world` with 400% biter nest frequency & size (`frequency: 4, size: 4, richness: 4`), small starting area (`0.75x`), 400% rich ores, and a 4-turret armed perimeter bunker at spawn stocked with Piercing Ammo and Stone Walls.
  3. `factorio/world-railworld` (`:34199/UDP`) — **`[Substrate #3] Rail World Express (Giant Outpost Patches)`**: `--preset rail-world` with colossal 600% size & richness distant ore patches (`frequency: 0.25, size: 6, richness: 6`), biter expansion disabled, zero cliffs, and a starter depot with 1,000 Rails, 5 Locomotives, 10 Cargo Wagons, and Rocket Fuel.
  4. `factorio/world-ribbonworld` (`:34200/UDP`) — **`[Substrate #4] Ribbon World 64-Tile Strip (600% Rich)`**: `--preset ribbon-world` with `height: 64` (a narrow 64-tile tall horizontal strip where the black map void is visible at the top and bottom of your screen!), 600% rich ores, and a starter chest with 500 Landfill and Fast Belts.

Connecting to `:34197` wakes `world-vanilla` into the warm worker pod. Connecting to `:34198`, `:34199`, or `:34200` while another world is idle automatically triggers an RCON `/server-save` on the active world, snapshots its memory + `/factorio` directory to GCS (`gs://<BUCKET_NAME>`), and restores the requested world into the exact same worker pod in ~1.4 seconds!

### Scale-to-Zero & Multi-Zone Spot Cascade Architecture ("Option A" + `ComputeClass`)
For personal/home use, keeping worker nodes running 24/7 or paying for cloud LoadBalancers is wasteful. We implement **Option A Scale-to-Zero with Spot VMs, a multi-zone GKE `ComputeClass` cascade, and hostPort ingress**, minimizing cluster footprint and operational overhead:
1. **Always-On Spot Control Plane (`control-pool`):** 1x `e2-medium` Spot node (30GB pd-standard) pinned to `us-central1-a`. Runs the Substrate control plane (`ate-api-server`, `ate-controller`, `atenet-router`, `atenet-egress`, `podcertificate-controller`), `factorio-gateway`, and `postgres-0` (right-sized from 500Gi to 10Gi).
2. **Multi-Zone, Multi-Architecture GKE `ComputeClass` Worker Cascade (`factorio-substrate-worker`):** `0 -> N` autoscaling across all 4 zones in `us-central1` (`us-central1-a`, `us-central1-b`, `us-central1-c`, `us-central1-f`) with `locationPolicy: ANY` and `activeMigration.optimizeRulePriority: true`. Spot capacity across both x86 (`n2`, Intel Ice Lake, `pd-balanced`) and **Google Axion ARM64** (`c4a`, Neoverse V2, `hyperdisk-balanced`) is exhausted before falling back to On-Demand (set `PRIMARY_ARCH=arm64` to rank Axion first):
   - **Priority 1:** Spot `n2-standard-2` (`amd64`, Intel Ice Lake, `pd-balanced`) in any zone
   - **Priority 2:** Spot `n2-standard-4` (`amd64`, Intel Ice Lake, `pd-balanced`) in any zone
   - **Priority 3:** Spot `c4a-standard-2` (`arm64`, Google Axion, `hyperdisk-balanced`) in any zone
   - **Priority 4:** Spot `c4a-standard-4` (`arm64`, Google Axion, `hyperdisk-balanced`) in any zone
   - **Priority 5:** On-Demand `n2-standard-2` (`amd64`, Intel Ice Lake, `pd-balanced`) fallback
   - **Priority 6:** On-Demand `c4a-standard-2` (`arm64`, Google Axion, `hyperdisk-balanced`) fallback
   - Same-architecture restores use sub-second `SNAPSHOT_FIDELITY_MEMORY` (~170–415ms worker restore). Cross-architecture hops (`amd64` ↔ `arm64`) automatically downgrade a single restore to `SNAPSHOT_FIDELITY_ROOTFS` (~4.7–6.3s worker restore), reloading the RCON-saved `/factorio/saves/_autosave1.zip` onto the target architecture's native container image with zero tick rollback; the very next suspend stamps the new architecture and resumes `SNAPSHOT_FIDELITY_MEMORY`. (Manual switching: `make switch-arch ARCH=arm64|amd64|auto`, `make arch-status`.)
3. **30-Second Spot Preemption Shield (`EvacuatePreemptingWorkers`):** `factorio-gateway` watches worker nodes every 1s for `cloud.google.com/impending-node-termination` / `TerminationNotice` / unschedulable cordons. When triggered, it immediately surges `WorkerPool` `spec.replicas` to `MaxActiveWorlds+1`, checkpoints running worlds to GCS via RCON `/server-save` + `SuspendActor` (~2.5–3.5s, comfortably inside GCE's 30s termination grace window), force-deletes the dying worker pod, and auto-resumes onto the replacement `ComputeClass` node with zero item or save loss.
4. **Direct `hostPort` Ingress & Link-Local/DNS Filtering:** Replaces the GKE `LoadBalancer` Service with direct node `hostPort` bindings on `factorio-gateway` (`strategy: Recreate`) coupled with a GCP VPC firewall rule (`<CLUSTER_NAME>-allow-udp-hostport`) allowing `udp:34197-34297` (101 ports). Adding any number of maps to [`manifests/actors.yaml`](manifests/actors.yaml) or `WORLDS_LIST` in `.env` automatically binds and exposes their ports without hitting LoadBalancer forwarding rule limits. Because Linux ephemeral client ports (`32768–60999`) overlap `34197+`, `factorio-gateway` drops link-local (`169.254.0.0/16`, `fe80::/10`), bogon/multicast, and DNS source port `53` packets before waking Actors so node-local GCE metadata DNS replies (`169.254.169.254:53`) never trigger phantom wakes.
5. **Gateway Ingress Cold Wake & Automatic Scale-to-Zero:** On the first inbound UDP packet, `factorio-gateway` scales `WorkerPool/factorio` `0 -> 1`. When all worlds remain suspended for `--workerpool-idle-timeout` (default `2m`), `factorio-gateway` scales `WorkerPool/factorio` `1 -> 0` so GKE NAP reclaims worker nodes to zero.
6. **Cost-Optimized Control Pool, Multi-Zone Cascade, & Quiet Observability:**
   ```bash
   make optimize-cluster      # Runs ./hack/setup-cost-optimized-pools.sh (and applies quiet observability)
   make observability-status  # Check GKE logging, Managed Prometheus, and ate-api-server log level
   make observability-on      # Re-enable WORKLOAD logs, ate-api-server=info, & Managed Prometheus for debugging
   make observability-off     # Restore quiet idle defaults (SYSTEM-only logs/metrics, Prometheus off, ateapi=error)
   ```
   By default (`.env.example`), `install-substrate` sets `ATE_API_LOG_LEVEL=error` via `ate-setup` and `optimize-cluster` applies `GKE_LOGGING=SYSTEM`, `GKE_MONITORING=SYSTEM`, and `GKE_MANAGED_PROMETHEUS=false` via GKE cluster flags (`kubectl logs` still works live; pass `ATE_API_LOG_LEVEL=debug make observability-on` when debugging Substrate).

### Automatic Zero-Touch Factorio Version Upgrades (Proactive + Reactive)
Because Steam auto-updates players' Factorio clients whenever Wube releases a new `stable` patch, `factorio-gateway` implements a **dual auto-upgrade system**:
1. **Proactive Background Docker Hub Watcher (`--image-poll-interval=30m`):** Periodically polls Docker Hub (`factoriotools/factorio:stable`) while worlds are `SUSPENDED`. When the `@sha256:...` digest changes, `factorio-gateway` replaces the `factorio/factorio-server` `ActorTemplate` via mTLS gRPC (`GetActorTemplate` → `DeleteActorTemplate` → `CreateActorTemplate`) so the new Golden Snapshot is pre-built in the background.
2. **Reactive Client Version Sniffer on UDP `ConnectionRequest`:** Parses the connecting player's 4-byte Factorio version (`major.minor.patch.0`, e.g. `2.1.24.0`) from the first UDP `ConnectionRequest` (`0x02`) packet. If a player's Steam client has updated to a newer version before the 30-minute background poll has fired, `factorio-gateway` immediately checks Docker Hub and upgrades `factorio/factorio-server` on the spot.
3. **In-Place Save Migration via `SNAPSHOT_SCOPE_DATA`:** Existing `Actor`s (`world-vanilla`, `world-deathworld`) are **not** recreated. When an Actor wakes up after its `ActorTemplate` UID has changed, Agent Substrate's `TemplateReplaced` check (`workflow_resume.go`) automatically switches that single wake to `SNAPSHOT_SCOPE_DATA` (`RESUME_SOURCE_COLD_BOOT`), extracting only `/factorio/saves/_autosave1.zip` (`durable-dir.tar.zstd`) into the new Factorio container so Factorio migrates the save file in-place. All subsequent suspends and wakes return to fast (~1.5s) `SNAPSHOT_SCOPE_FULL` memory restores!

---

## Repository Layout

- [`cmd/factorio-gateway/main.go`](cmd/factorio-gateway/main.go) — Always-on UDP-to-WebSocket ingress gateway, `ResumeActor`/`SuspendActor` lifecycle manager, single-worker multiplexer, idle timer, and proactive/reactive `ActorTemplate` auto-upgrader.
- [`cmd/factorio-sidecar/main.go`](cmd/factorio-sidecar/main.go) — In-actor sidecar that bridges `/ws` frames to `127.0.0.1:34197/UDP`, probes Factorio readiness via UDP `ConnectionRequest`, and triggers RCON `/server-save` + `/version` barrier on `/prepare-suspend`.
- [`cmd/factorio-probe/main.go`](cmd/factorio-probe/main.go) — CLI probe that sends real Factorio 2.x UDP `ConnectionRequest` packets (`0x42 0x02 0x01 0x18...`) to test wake-on-UDP and measure resume latency without needing a graphical Factorio client.
- [`internal/tunnelproto/frame.go`](internal/tunnelproto/frame.go) — Wire framing (`[2B addrLen][addr][payload]`), Factorio UDP header validation, and client/server version extraction.
- [`internal/rcon/rcon.go`](internal/rcon/rcon.go) — Minimal Source RCON TCP client for talking to Factorio on `127.0.0.1:27015`.
- [`manifests/`](manifests/) — Decomposed, standalone YAML manifests:
  - [`namespace.yaml`](manifests/namespace.yaml) — `factorio` Namespace (`ate.dev/api-access: "true"`).
  - [`rbac.yaml`](manifests/rbac.yaml) — `factorio-gateway` ServiceAccount, WorkerPool scaler Role, and Node preemption watcher ClusterRole.
  - [`computeclass.yaml`](manifests/computeclass.yaml) — Multi-zone Spot-first GKE `ComputeClass` (`factorio-substrate-worker`).
  - [`postgres-compact.yaml`](manifests/postgres-compact.yaml) — Compact 10Gi / 5m-CPU `ate-system/postgres` StatefulSet for `e2-medium` control pools.
  - [`workerpool.yaml`](manifests/workerpool.yaml) — Scale-to-zero `WorkerPool/factorio`.
  - [`gateway.yaml`](manifests/gateway.yaml) — Always-on `factorio-gateway` Deployment (`hostPort` UDP) + `factorio-gateway-http` Service.
  - [`actor-template.yaml`](manifests/actor-template.yaml) — `factorio/factorio-server` `ActorTemplate` (`sidecar` + `factoriotools/factorio`).
  - [`actors.yaml`](manifests/actors.yaml) — Declarative list of Factorio world Actors (`world-vanilla`, `world-deathworld`, `world-railworld`, `world-ribbonworld`).
- [`.env.example`](.env.example) — Sample environment template (`PROJECT_ID`, GKE version, Artifact Registry, Substrate image source, and gateway tuning). Copy to `.env` (gitignored).
- [`Makefile`](Makefile) — Granular targets (`make help`) covering cluster creation, GCP setup, Substrate install, pool cost optimization, individual manifest apply steps, E2E verification, and teardown.
- [`hack/`](hack/) — Modular lifecycle scripts:
  - `create-cluster.sh`, `gcp-resources.sh`, `install-substrate.sh`, `setup-cost-optimized-pools.sh`, `observability.sh` — Infrastructure, Substrate installation, & observability toggles.
  - `deploy-k8s.sh`, `deploy-actors.sh`, `deploy.sh` — Granular manifest application (`namespace`, `computeclass`, `workerpool`, `gateway`, `actor-template`, `actors`).
  - `teardown.sh`, `delete-cluster.sh` — Workload, GCP, and GKE cluster cleanup (`make teardown`, `make destroy`).
  - `test-e2e.sh`, `prove-e2e.sh`, `test-spot-cascade-preemption.sh`, `test-arch-migration.sh`, `switch-arch.sh`, `watch-actors.sh` — Automated verification, Spot preemption cascade testing, x86 ↔ Axion switching & round-trip migration proof, and live monitoring.
- [`TRADEOFFS.md`](TRADEOFFS.md) — Explicit record of all architectural trade-offs and design decisions.

---

## Reproducible Step-by-Step Instructions

### Prerequisites
- `gcloud`, `kubectl`, `ko`, `go` (1.27+), `jq`, `curl`, `envsubst`, `python3` (with `PyYAML`)

### 1. Configure Environment
Copy `.env.example` to `.env` (gitignored) and set `PROJECT_ID` (and any cluster/region overrides):

```bash
cp .env.example .env
```

By default, `.env.example` targets GKE `1.37`, Artifact Registry (`AR_REPO=factorio-ate`), and published Agent Substrate `v1.0.0` images (`ghcr.io/agent-substrate/substrate`). To build Agent Substrate from a local checkout instead, set `SUBSTRATE_REPO=/path/to/substrate` and leave `SUBSTRATE_IMAGE_REPO` empty.

### 2. Provision & Deploy Step-by-Step (or Single-Command `make up`)
Run `make help` to inspect all targets. You can execute every lifecycle stage individually:

```bash
# 1. Create the GKE cluster with Workload Identity & Spot bootstrap node pool
make cluster

# 2. Provision GCS snapshot bucket, Artifact Registry repo, IAM bindings, & UDP firewall rule
make gcp

# 3. Install Agent Substrate control plane (ate-system) & build bin/kubectl-ate
make install-substrate

# 4. Migrate to 1x e2-medium Spot control-pool, compact Postgres (10Gi), & multi-zone ComputeClass
make optimize-cluster

# 5. Deploy Factorio manifests step by step (or run `make deploy` for all six)
make namespace
make computeclass
make workerpool
make gateway
make actor-template
make actors
```

Or run the entire sequence from a blank GCP project in one command:

```bash
make up
```

### 3. Verify & Prove End-to-End (Headless Probe, Live Watch, & Stateful World Persistence)
You can watch Actor state transitions live in one terminal while running the end-to-end stateful proof in another:

```bash
# Terminal 1: Live Actor & UDP Gateway dashboard (or `make watch-transitions` for timestamped log)
make watch

# Terminal 2: Full stateful proof (spawns a steel-chest with 42 science packs at (0.5, 0.5) on nauvis,
# multiplexes to world-deathworld evicting world-vanilla to GCS, wakes world-vanilla back up from GCS,
# and verifies the chest + 42 science packs survived!)
make prove

# Trigger an immediate Docker Hub check & ActorTemplate upgrade check on factorio-gateway:
make check-update

# Simulate a 2-hop GCE Spot preemption cascade (cold ComputeClass replacement + warm standby):
make test-preemption

# Inspect ComputeClass priorities, WorkerPool arch affinity, & per-Actor snapshot architectures:
make arch-status

# Manually switch worker architecture (cleanly RCON-saves & suspends running worlds first):
make switch-arch ARCH=arm64 WAKE=world-vanilla     # Pin to Google Axion (c4a)
make switch-arch ARCH=amd64 WAKE=world-vanilla     # Pin to x86 Intel Ice Lake (n2)
make switch-arch ARCH=auto                         # Restore automatic mixed-arch fallback
make switch-arch ARCH=arm64 RECREATE_TEMPLATE=true # Rebuild Golden Snapshot natively on Axion

# Automated 5-phase x86 <-> Axion round-trip migration, tick continuity, & Golden Snapshot proof:
make test-arch-migration
```

To also verify the automatic idle-timeout RCON save + suspend cycle using a shortened 30-second timeout (and automatically restore the 10-minute timeout afterward):

```bash
make verify-with-idle
```

### 4. Connect with a Real Factorio Client
Find the gateway node's external IP (`hostPort`):

```bash
GW_NODE="$(kubectl get pod -n factorio -l app=factorio-gateway -o jsonpath='{.items[0].spec.nodeName}')"
kubectl get node "${GW_NODE}" -o jsonpath='{.status.addresses[?(@.type=="ExternalIP")].address}'
```

In the Factorio 2.1.x game client (**Multiplayer -> Connect to address**):
- **World #1 — Super-Dense Megabase (600% Rich Ores, Peaceful, No Cliffs):** `<EXTERNAL-IP>:34197`
- **World #2 — Deathworld Biter Swarm (400% Enemy Bases, Armed Spawn Bunker):** `<EXTERNAL-IP>:34198`
- **World #3 — Rail World Express (Giant 600% Outpost Patches, Train Depot Chest):** `<EXTERNAL-IP>:34199`
- **World #4 — Ribbon World 64-Tile Strip (64-Tile Tall Horizontal World, 600% Ores):** `<EXTERNAL-IP>:34200`

To reset all 4 worlds so they generate brand-new custom maps on next connect:
```bash
RESET_WORLDS=true make actors
```

*(Note: If the world is currently suspended, the first connection attempt triggers `ResumeActor` in the background; if a cold restore or version migration takes longer than the client's retry window, simply click **Connect** a second time once the world is awake.)*

### 5. Tear Down Resources
```bash
# Delete Factorio Actors, ActorTemplate, namespace, RBAC, ComputeClass, and snapshots:
make teardown

# Also delete GCS bucket, Artifact Registry repo, UDP firewall rule, & transfer GSA:
make teardown ALL=1

# Delete everything including the GKE cluster & PersistentVolumes:
make destroy
```
