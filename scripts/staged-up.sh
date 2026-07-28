#!/bin/bash
# Starts the stack in dependency-ordered stages instead of `docker compose up -d`,
# which creates all ~14 containers (incl. 4 JVMs) at once. On this host's 4 cores
# that saturates CPU during simultaneous JVM class-loading/JIT warmup. Staging
# spreads that load out and lets each stage's dependencies actually come up
# healthy before the next stage starts.
#
# Consul KV is seeded right after stage 1 (consul healthy), BEFORE any business
# service starts — those services read db.host/db.port/etc. from Consul KV at
# boot (spring-cloud-starter-consul-config), so seeding first means they come up
# correctly on their first try. Seeding after they've already started (and
# crash-looped on an empty JDBC URL) would mean restarting all 4 JVMs at once to
# recover — which spikes CPU exactly as badly as not staging in the first place.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

INTERVAL="${STAGE_INTERVAL:-15}"      # seconds to pause between stages, for CPU to settle
JVM_BUFFER="${JVM_INTERVAL:-5}"       # extra buffer after a business service reports ready
READY_TIMEOUT="${READY_TIMEOUT:-40}"  # max seconds to wait for a business service's actuator/health

stage() {
  local desc="$1"; shift
  echo "--- $desc: $* ---"
  docker compose up -d --wait "$@"
}

pause() {
  echo "  (pausing ${1}s)"
  sleep "$1"
}

stage "1/6 discovery + data stores" consul postgres redis toxiproxy

echo "--- seeding Consul KV (dev mode does not persist across restarts) ---"
"$SCRIPT_DIR/init-consul-kv.sh"
pause "$INTERVAL"

stage "2/6 observability backends" prometheus loki jaeger
pause "$INTERVAL"

stage "3/6 observability frontends" grafana promtail
pause "$INTERVAL"

stage "4/6 MCP toolkit" mcp-toolkit
pause "$INTERVAL"

echo "--- 5/6 business services (one at a time, JVM boot is the CPU-heavy part) ---"
for svc in customers-service vets-service visits-service; do
  docker compose up -d --wait "$svc"
  wait_ready "$svc" "${SVC_PORT[$svc]}" "$READY_TIMEOUT"
  pause "$JVM_BUFFER"
done

stage "6/6 api-gateway" api-gateway
wait_ready api-gateway "${SVC_PORT[api-gateway]}" "$READY_TIMEOUT"

echo "Done. Consul KV was already seeded before the business services started,"
echo "so no post-start restart is needed."
