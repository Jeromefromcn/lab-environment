#!/bin/bash
# Single entry point for the compose dev/eval environment.
# Compose is the primary dev/eval path; the k3s lab is demo-on-demand.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
load_env

REMOTE_HOST="${REMOTE_HOST:-}"
REMOTE_EXEC="${REMOTE_EXEC:-0}"
REMOTE_DIR="${REMOTE_DIR:-$REPO_ROOT}"
REMOTE_IP="${REMOTE_IP:-}"
REMOTE_BIND_IP="${REMOTE_BIND_IP:-}"

IMAGES=(
  ops-lab/customers-service:dev
  ops-lab/vets-service:dev
  ops-lab/visits-service:dev
  ops-lab/api-gateway:dev
  ops-lab/mcp-toolkit:dev
)
GATEWAY_URL="${GATEWAY_URL:-http://localhost:180}"
PUBLIC_HOST="${PUBLIC_HOST:-localhost}"
UP_TIMEOUT="${UP_TIMEOUT:-300}"

# The remote invocation is told which host address to publish on; Compose
# substitutes BIND_IP in docker-compose.yml.
if [ "$REMOTE_EXEC" = "1" ] && [ -n "$REMOTE_BIND_IP" ]; then
  export BIND_IP="$REMOTE_BIND_IP"
fi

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

Set REMOTE_HOST in .env (or the environment) to run the stack on another host.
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

resolve_remote_ip() {
  if [ -n "$REMOTE_IP" ]; then
    printf '%s\n' "$REMOTE_IP"
    return 0
  fi
  local ip
  ip="$(ssh "$REMOTE_HOST" 'tailscale ip -4 | head -1' 2>/dev/null || true)"
  if [ -z "$ip" ]; then
    echo "error: could not detect REMOTE_IP on $REMOTE_HOST; set REMOTE_IP in .env" >&2
    return 1
  fi
  printf '%s\n' "$ip"
}

sync_repo() {
  tar -C "$REPO_ROOT" \
    --exclude=.git --exclude=.claude --exclude=.venv --exclude=__pycache__ \
    --exclude=.pytest_cache --exclude=eval/results \
    --exclude=docker-compose.override.yml \
    -czf - . |
    ssh "$REMOTE_HOST" "mkdir -p $(printf %q "$REMOTE_DIR") && tar -C $(printf %q "$REMOTE_DIR") -xzf -"
}

ensure_remote_images() {
  if images_missing; then
    "$SCRIPT_DIR/build.sh"
  fi
  local changed=() img local_id remote_id
  for img in "${IMAGES[@]}"; do
    local_id="$(docker image inspect -f '{{.Id}}' "$img")"
    remote_id="$(ssh "$REMOTE_HOST" "docker image inspect -f '{{.Id}}' $(printf %q "$img") 2>/dev/null" || true)"
    if [ "$local_id" != "$remote_id" ]; then
      changed+=("$img")
    fi
  done
  if [ "${#changed[@]}" -eq 0 ]; then
    echo "remote images match local; nothing to ship"
    return 0
  fi
  echo "shipping ${#changed[@]} image(s): ${changed[*]}"
  docker save "${changed[@]}" | gzip -1 | ssh "$REMOTE_HOST" 'gunzip | docker load'
}

remote_dispatch() {
  local cmd="$1"; shift
  local cmdline arg bind="${REMOTE_BIND_IP:-$REMOTE_IP}"
  # Published ports are reachable on the address they bind to; 0.0.0.0 is
  # not a connectable address, so health checks on the runtime host use
  # REMOTE_IP in that case.
  [ "$bind" = "0.0.0.0" ] && bind="$REMOTE_IP"
  cmdline="cd $(printf %q "$REMOTE_DIR") && REMOTE_EXEC=1 REMOTE_IP=$(printf %q "$REMOTE_IP") REMOTE_BIND_IP=$(printf %q "$REMOTE_BIND_IP") PUBLIC_HOST=$(printf %q "$REMOTE_IP") GATEWAY_URL=$(printf %q "http://$bind:180") CONSUL_HTTP_ADDR=$(printf %q "http://$bind:8600") ./scripts/dev.sh $(printf %q "$cmd")"
  for arg in "$@"; do
    cmdline+=" $(printf %q "$arg")"
  done
  ssh "$REMOTE_HOST" "$cmdline"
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
  App        http://$PUBLIC_HOST:180
  Grafana    http://$PUBLIC_HOST:3100
  Jaeger     http://$PUBLIC_HOST:16786
  Consul     http://$PUBLIC_HOST:8600
  Prometheus http://$PUBLIC_HOST:9190
  MCP        http://$PUBLIC_HOST:8865/mcp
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

if [ -n "$REMOTE_HOST" ] && [ "$REMOTE_EXEC" != "1" ]; then
  REMOTE_IP="$(resolve_remote_ip)"
  if [ "$cmd" = "eval" ]; then
    export REMOTE_HOST REMOTE_DIR REMOTE_IP
    MCP_URL="${MCP_URL:-http://$REMOTE_IP:8865/mcp}"
    export MCP_URL
  fi
  if [ "$cmd" != "eval" ]; then
    sync_repo
    case "$cmd" in
      up|reset) ensure_remote_images ;;
    esac
    REMOTE_BIND_IP="${REMOTE_BIND_IP:-$REMOTE_IP}"
    remote_dispatch "$cmd" "$@"
    exit $?
  fi
fi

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
