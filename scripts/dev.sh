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

# Returns 0 when at least one image is missing (and prints which), 1 when all exist.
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
  until curl -sf --connect-timeout 2 --max-time 5 -o /dev/null "$GATEWAY_URL/api/vet/vets"; do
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
  docker compose ps -a
  local svc rc=0
  for svc in customers-service visits-service vets-service api-gateway; do
    if docker compose exec -T "$svc" curl -sf --connect-timeout 2 --max-time 5 -o /dev/null \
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
