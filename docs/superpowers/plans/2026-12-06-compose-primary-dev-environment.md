# Compose as the Primary Dev/Eval Environment — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make Docker Compose the single always-on development and evaluation environment for the lab: one command brings it up, resets it, runs the eval suite, and reports status, with correct DB password, service-health and metrics data for the MCP tool layer.

**Architecture:** Additive changes only. `docker-compose.yml` gains `DATA_DB_PASSWORD` on the three DB-backed services and `HEALTH_SOURCE=compose` on `mcp-toolkit`; Prometheus gains a per-service `service` label on every Spring Boot target; a new `scripts/dev.sh` wraps the existing `build.sh`, `staged-up.sh`, `run-eval.sh` and compose commands behind one entry point. No k3s manifests are touched.

**Tech Stack:** Docker Compose v2 (`docker compose`), bash, Prometheus static config, the existing `scripts/lib.sh` helpers.

**Spec:** `docs/superpowers/specs/2026-12-06-compose-primary-dev-environment-design.md`

## Notes on the spec

- Acceptance #4 names `http://localhost:9190/actuator/prometheus`. Port 9190 is Prometheus itself (`9190:9090`); business-service actuator endpoints are container-internal. Verify the raw metric name with `docker compose exec -T <service> curl http://localhost:<port>/actuator/prometheus` instead (Task 5).
- Acceptance #3/#4 require the MCP repo's `HEALTH_SOURCE=compose` fallback, which the spec assigns to a separate `ops-agent-toolkit-mcp` spec. This plan verifies the compose-side contract (`HEALTH_SOURCE` set, Prometheus labels queryable); final MCP sign-off happens after that spec lands.
- Acceptance #2's full eval run is Rollout step 4 in the spec, after the MCP fallback and the fork's chaos toggles land. This plan verifies the `eval` passthrough and stack readiness only.

## Global Constraints

- Compose is the only always-on dev/eval environment. Do not change k3s manifests or the k3s lab.
- Single entry point: `scripts/dev.sh up|down|reset|eval|status|logs`.
- Use `docker compose` (v2) only; no `docker-compose` v1 fallback.
- Every script starts with `set -euo pipefail` and resolves the repo root from `${BASH_SOURCE[0]}`.
- Default DB password is `petclinic`. Never print a credential; never commit a real one.
- Staged startup is mandatory on this 4-core host; `up` must go through `scripts/staged-up.sh`.
- Only `customers-service`, `vets-service`, `visits-service`, `api-gateway` are deployed. No `admin-server` / `genai-service` work.
- Keep `TZ: Asia/Hong_Kong`, bounded `logging`, and `deploy.resources.limits.memory` on every service.
- The cross-repo contract stays in `CLAUDE.md`; do not copy it elsewhere.
- No new fault scenarios or eval metrics.

## Review Focus

1. `dev.sh reset` without `--yes` — must refuse and leave containers and volumes untouched (Task 3).
2. `dev.sh down` — must stop the stack but keep `postgres_data`, so a later `up` reuses data (Task 3).
3. `dev.sh status` on a stopped or partially-started stack — must print per-service health and exit 1 instead of aborting on the first `docker compose exec` failure under `set -e` (Task 3).
4. Every Spring Boot Prometheus target — must carry both `env: lab` and `service: <name>`; losing either breaks an existing dashboard or the MCP metric query (Tasks 2 and 5).
5. `DATA_DB_PASSWORD` supplied in the shell — must override the `petclinic` default rather than being ignored (Task 1).

---

### Task 1: Compose DB password and MCP health source

**Files:**
- Modify: `docker-compose.yml:181-190` (`mcp-toolkit` environment)
- Modify: `docker-compose.yml:207-260` (three business-service environments)
- Modify: `scripts/init-consul-kv.sh:28-31` (comment only)

**Interfaces:**
- Produces: env `DATA_DB_PASSWORD` (default `petclinic`) on `customers-service`, `vets-service`, `visits-service`; env `HEALTH_SOURCE=compose` on `mcp-toolkit`.
- Consumed by: the fork's datasource (`${data.db.password}`) and the MCP `get_service_health` fallback (separate repo).

- [ ] **Step 1: Add `DATA_DB_PASSWORD` to the three DB-backed services**

In each of the `customers-service`, `vets-service`, `visits-service` `environment:` blocks (next to `SPRING_CLOUD_CONSUL_PORT`), add:

```yaml
      DATA_DB_PASSWORD: ${DATA_DB_PASSWORD:-petclinic}
```

Do not add it to `api-gateway`; the gateway has no datasource.

- [ ] **Step 2: Add `HEALTH_SOURCE` to `mcp-toolkit`**

In the `mcp-toolkit` `environment:` block, add:

```yaml
      HEALTH_SOURCE: compose
```

- [ ] **Step 3: Update the `init-consul-kv.sh` comment**

Replace the comment at `scripts/init-consul-kv.sh:28-31` with wording that matches the new state:

```bash
# db.password is deliberately NOT seeded: compose supplies it to the three
# business services as DATA_DB_PASSWORD; k3s supplies it from the
# lab-db-credentials SealedSecret (docker-gitops repo).
```

No KV key changes.

- [ ] **Step 4: Verify the compose file parses and the values are correct**

Run:

```bash
docker compose config --format json | python3 -c '
import json, sys
svc = json.load(sys.stdin)["services"]
for name in ("customers-service", "vets-service", "visits-service"):
    assert svc[name]["environment"]["DATA_DB_PASSWORD"] == "petclinic", name
assert svc["mcp-toolkit"]["environment"]["HEALTH_SOURCE"] == "compose"
print("compose env ok")
'
```

Expected: `compose env ok`.

- [ ] **Step 5: Verify the shell env overrides the default**

Run:

```bash
DATA_DB_PASSWORD=override docker compose config --format json | python3 -c '
import json, sys
svc = json.load(sys.stdin)["services"]
assert svc["visits-service"]["environment"]["DATA_DB_PASSWORD"] == "override"
print("override ok")
'
```

Expected: `override ok`.

- [ ] **Step 6: Verify the comment-only edit did not change behaviour**

Run: `bash -n scripts/init-consul-kv.sh && git diff --stat scripts/init-consul-kv.sh`

Expected: `bash -n` prints nothing (exit 0); the diff stat is a comment-only change.

- [ ] **Step 7: Commit**

```bash
git add docker-compose.yml scripts/init-consul-kv.sh
git commit -m "Supply DB password and compose health source to the compose stack"
```

---

### Task 2: Per-service Prometheus labels

**Files:**
- Modify: `observability/prometheus/prometheus.yml:14-25`

**Interfaces:**
- Produces: every `spring-boot-services` target carries `env: lab` and `service: <service-name>`, so `query_metric`'s `metric{service="<name>"}` works unchanged on compose.
- Consumed by: MCP `query_metric`, Grafana dashboards filtering on `env`.

- [ ] **Step 1: Replace the single `static_configs` entry with one entry per service**

The `spring-boot-services` job becomes:

```yaml
  - job_name: spring-boot-services
    metrics_path: /actuator/prometheus
    static_configs:
      - targets: ["customers-service:8081"]
        labels:
          env: lab
          service: customers-service
      - targets: ["vets-service:8083"]
        labels:
          env: lab
          service: vets-service
      - targets: ["visits-service:8082"]
        labels:
          env: lab
          service: visits-service
      - targets: ["api-gateway:8080"]
        labels:
          env: lab
          service: api-gateway
```

Update the stale "Uncomment/extend as each service comes online (Phase 0)" comment above the job to say the four services are live.

- [ ] **Step 2: Validate the Prometheus config**

Run:

```bash
docker run --rm \
  -v "$PWD/observability/prometheus/prometheus.yml:/p.yml:ro" \
  --entrypoint promtool prom/prometheus:v2.53.0 check config /p.yml
```

Expected: `SUCCESS: /p.yml is valid`.

- [ ] **Step 3: Assert the label mapping exactly**

Run:

```bash
python3 - <<'PY'
import yaml
cfg = yaml.safe_load(open("observability/prometheus/prometheus.yml"))
job = next(j for j in cfg["scrape_configs"] if j["job_name"] == "spring-boot-services")
got = {sc["targets"][0]: sc["labels"] for sc in job["static_configs"]}
assert got == {
    "customers-service:8081": {"env": "lab", "service": "customers-service"},
    "vets-service:8083": {"env": "lab", "service": "vets-service"},
    "visits-service:8082": {"env": "lab", "service": "visits-service"},
    "api-gateway:8080": {"env": "lab", "service": "api-gateway"},
}, got
print("labels ok")
PY
```

Expected: `labels ok`.

- [ ] **Step 4: Commit**

```bash
git add observability/prometheus/prometheus.yml
git commit -m "Label each Spring Boot Prometheus target with its service name"
```

---

### Task 3: `scripts/dev.sh` entry point

**Files:**
- Create: `scripts/dev.sh` (executable)

**Interfaces:**
- Consumes: `scripts/build.sh`, `scripts/staged-up.sh`, `scripts/run-eval.sh`, and `scripts/lib.sh`'s `SVC_PORT` array.
- Produces: `scripts/dev.sh <up|down|reset|eval|status|logs>`; `up` exits non-zero if the gateway is not serving within `UP_TIMEOUT` (default 300 s); `status` exits non-zero if any business service is unhealthy; `reset` refuses without `--yes`.

- [ ] **Step 1: Write the script**

Create `scripts/dev.sh` with this content:

```bash
#!/bin/bash
# Single entry point for the compose dev/eval environment.
# Compose is the primary dev/eval path; the k3s lab is demo-on-demand.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

IMAGES=(
  ops-lab/customers-service:dev
  ops-lab/vets-service:dev
  ops-lab/visits-service:dev
  ops-lab/api-gateway:dev
  ops-lab/mcp-toolkit:dev
)
GATEWAY_URL="${GATEWAY_URL:-http://localhost:180}"
UP_TIMEOUT="${UP_TIMEOUT:-300}"

usage() {
  cat >&2 <<'EOF'
Usage: scripts/dev.sh <command> [args]

Commands:
  up                 Build missing images, start the stack, wait for the gateway.
  down               Stop the stack. Keeps volumes.
  reset --yes        Delete volumes, then bring a clean stack up.
  eval [args...]     Run the eval suite (args pass to scripts/run-eval.sh).
  status             Show compose status and business-service health.
  logs [service...]  Follow logs (all services if none given).
EOF
}

images_missing() {
  local img
  for img in "${IMAGES[@]}"; do
    if ! docker image inspect "$img" >/dev/null 2>&1; then
      echo "missing image: $img" >&2
      return 0
    fi
  done
  return 1
}

wait_for_gateway() {
  local waited=0
  until curl -sf -o /dev/null "$GATEWAY_URL/api/vet/vets"; do
    sleep 2
    waited=$((waited + 2))
    if [ "$waited" -ge "$UP_TIMEOUT" ]; then
      echo "error: gateway not serving $GATEWAY_URL/api/vet/vets after ${UP_TIMEOUT}s" >&2
      echo "       inspect with: ./scripts/dev.sh logs" >&2
      return 1
    fi
  done
  echo "gateway ready after ${waited}s"
}

up() {
  if images_missing; then
    "$SCRIPT_DIR/build.sh"
  fi
  "$SCRIPT_DIR/staged-up.sh"
  wait_for_gateway
  cat <<EOF
Stack is up:
  App        $GATEWAY_URL
  Grafana    http://localhost:3100
  Jaeger     http://localhost:16786
  Consul     http://localhost:8600
  Prometheus http://localhost:9190
  MCP        http://localhost:8865/mcp
EOF
}

down() {
  docker compose down
}

reset() {
  if [ "${1:-}" != "--yes" ]; then
    echo "error: reset deletes all volumes. Re-run with: ./scripts/dev.sh reset --yes" >&2
    exit 1
  fi
  docker compose down -v
  up
}

status() {
  docker compose ps
  local svc rc=0
  for svc in customers-service visits-service vets-service api-gateway; do
    if docker compose exec -T "$svc" curl -sf -o /dev/null \
        "http://localhost:${SVC_PORT[$svc]}/actuator/health" 2>/dev/null; then
      echo "  $svc: HEALTHY"
    else
      echo "  $svc: UNHEALTHY"
      rc=1
    fi
  done
  return "$rc"
}

cmd="${1:-}"
if [ -z "$cmd" ]; then
  usage
  exit 1
fi
shift

case "$cmd" in
  up) up ;;
  down) down ;;
  reset) reset "$@" ;;
  eval) exec "$SCRIPT_DIR/run-eval.sh" "$@" ;;
  status) status ;;
  logs) docker compose logs -f "$@" ;;
  -h|--help|help) usage; exit 0 ;;
  *) echo "error: unknown command: $cmd" >&2; usage; exit 1 ;;
esac
```

- [ ] **Step 2: Syntax-check and make it executable**

Run: `chmod +x scripts/dev.sh && bash -n scripts/dev.sh`

Expected: no output, exit 0.

- [ ] **Step 3: Verify usage and the reset guard**

Run:

```bash
set +e
./scripts/dev.sh >/dev/null 2>&1; echo "no-args=$?"
./scripts/dev.sh reset >/dev/null 2>&1; echo "reset-no-yes=$?"
docker volume ls --format '{{.Name}}' | grep -q postgres_data && echo "volume-intact"
set -e
```

Expected: `no-args=1`, `reset-no-yes=1`, and `volume-intact` (if the stack has run before). The guard must fire before `docker compose down -v`.

- [ ] **Step 4: Verify it works from outside the repo root**

If the stack is not already up, run `./scripts/dev.sh up` first. Then:

```bash
(cd /tmp && "/home/ubuntu/jerome/lab-environment/scripts/dev.sh" status)
```

Expected: `docker compose ps` output plus one `HEALTHY` line per service, exit 0. This proves the script `cd`s to the repo root rather than relying on the caller's cwd.

- [ ] **Step 5: Verify `down` keeps volumes**

Run:

```bash
./scripts/dev.sh down
docker volume ls --format '{{.Name}}' | grep -q postgres_data && echo "volume-kept"
```

Expected: `volume-kept`.

- [ ] **Step 6: Verify `status` on a stopped stack reports and exits 1**

Run:

```bash
set +e
./scripts/dev.sh status > /tmp/dev-status.out 2>&1
rc=$?
set -e
grep -q "UNHEALTHY" /tmp/dev-status.out && echo "reported-unhealthy"
echo "status-rc=$rc"
```

Expected: `reported-unhealthy` and `status-rc=1`; the script must not abort partway through the loop.

- [ ] **Step 7: Verify eval argument passthrough**

Run: `./scripts/dev.sh eval --help | grep -q usage && echo "eval-passthrough-ok"`

Expected: `eval-passthrough-ok`.

- [ ] **Step 8: Commit**

```bash
git add scripts/dev.sh
git commit -m "Add dev.sh single entry point for the compose environment"
```

---

### Task 4: README and CLAUDE.md

**Files:**
- Modify: `README.md` (Quick start, service table, reset section)
- Modify: `CLAUDE.md` ("Cross-repo contract" table, "Key commands")

**Interfaces:**
- Consumes: the command surface from Task 3 and the contract values from Tasks 1–2.

- [ ] **Step 1: Update README Quick start**

Replace the Quick start command block with:

```bash
git clone <this-repo>
cd lab-environment

./scripts/dev.sh up    # builds missing images, starts staged, seeds Consul KV
```

Remove the separate `build.sh` / `docker-compose up -d` / `init-consul-kv.sh` lines; they are now behind `dev.sh up`. Add a sentence: compose is the primary development and evaluation environment; the k3s deployment is a demo-on-demand variant managed from `docker-gitops` and is not required for evaluation. Link it as `docker-gitops: docs/superpowers/specs/2026-12-06-lab-environment-demo-on-demand-design.md`.

- [ ] **Step 2: Update the README service table and reset section**

Add rows for Prometheus (`http://localhost:9190`) and MCP (`http://localhost:8865/mcp`) to the "Then open" table. Replace the reset block with:

```bash
./scripts/dev.sh down          # stop, keep volumes
./scripts/dev.sh reset --yes   # delete volumes, clean stack
```

Replace the evaluation block command with `./scripts/dev.sh eval`.

- [ ] **Step 3: Add the contract rows to CLAUDE.md**

Append these rows to the "Cross-repo contract" table:

```markdown
| DB password | Compose sets `DATA_DB_PASSWORD` (default `petclinic`) on the three business services. k3s keeps the `lab-db-credentials` SealedSecret. | Fork datasource `${data.db.password}` |
| Health source | `HEALTH_SOURCE=compose` in compose; `k8s` in k3s. | MCP `get_service_health` |
| Metrics service label | Every Prometheus `spring-boot-services` target carries `service: <service-name>`. | MCP `query_metric` |
| Dev entry point | `scripts/dev.sh up\|down\|reset\|eval\|status\|logs`. | Operator |
```

- [ ] **Step 4: Add `dev.sh` to the CLAUDE.md Key commands**

Add, above the existing `staged-up.sh` bullet:

```markdown
- `./scripts/dev.sh up` — build missing images, start the stack in staged order, wait for the gateway. Prefer this over the individual scripts. `down` keeps volumes; `reset --yes` deletes them; `eval` wraps `run-eval.sh`; `status` checks the four services' health.
```

- [ ] **Step 5: Verify the documentation**

Run:

```bash
grep -q "dev.sh up" README.md && echo "readme-up"
grep -q "dev.sh reset --yes" README.md && echo "readme-reset"
grep -q "Health source" CLAUDE.md && echo "contract-health"
grep -q "Metrics service label" CLAUDE.md && echo "contract-metrics"
grep -q "Dev entry point" CLAUDE.md && echo "contract-dev"
grep -q "demo-on-demand-design.md" README.md && echo "readme-link"
```

Expected: all six lines print.

- [ ] **Step 6: Commit**

```bash
git add README.md CLAUDE.md
git commit -m "Document compose as the primary dev and eval environment"
```

---

### Task 5: End-to-end acceptance run

No production code changes expected; fix anything that fails and re-run.

- [ ] **Step 1: Clean start**

Run: `./scripts/dev.sh reset --yes`

Expected: the stack comes up and the command prints `gateway ready after <n>s` plus the URL list.

- [ ] **Step 2: Check service health**

Run: `./scripts/dev.sh status`

Expected: exit 0; four `HEALTHY` lines.

- [ ] **Step 3: Check Prometheus sees every service label**

Prometheus scrapes every 15 s, so allow up to 30 s after startup before asserting. Run:

```bash
for svc in customers-service vets-service visits-service api-gateway; do
  curl -s --get --data-urlencode "query=up{service=\"$svc\"}" \
    http://localhost:9190/api/v1/query \
  | python3 -c '
import json, sys
r = json.load(sys.stdin)["data"]["result"]
assert len(r) == 1 and r[0]["value"][1] == "1", r
print("ok")
'
done
```

Expected: four `ok` lines. This is the compose-side proof that `query_metric`'s `metric{service="<name>"}` can match.

- [ ] **Step 4: Verify the raw HTTP metric name (spec acceptance #4)**

Run:

```bash
docker compose exec -T customers-service \
  curl -s http://localhost:8081/actuator/prometheus \
  | grep -E '^http_server_requests' | head -3
```

Expected: at least one `http_server_requests_*` line. Record the exact name in the eval notes; do not hardcode it in the MCP query before this check. (The spec's `localhost:9190/actuator/prometheus` URL is Prometheus, not a service.)

- [ ] **Step 5: Confirm the compose side of the MCP contract**

Run: `docker compose exec -T mcp-toolkit printenv HEALTH_SOURCE`

Expected: `compose`. Acceptance #3/#4 complete once the MCP fallback spec lands; this plan stops at the compose-side inputs.

- [ ] **Step 6: Verify `down` and data reuse**

Run:

```bash
./scripts/dev.sh down
docker volume ls --format '{{.Name}}' | grep -q postgres_data && echo "volume-kept"
./scripts/dev.sh up
```

Expected: `volume-kept`, then `gateway ready after <n>s`.

- [ ] **Step 7: Commit any fixes**

If the run required fixes, commit them with a message describing the failure. If not, no commit.

---

## Rollback

Every change is additive: remove the new env keys, restore the original single `static_configs` block, delete `scripts/dev.sh`, and revert the doc edits. No data migration and no k3s change is involved.
