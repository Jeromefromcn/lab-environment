#!/bin/bash
# Restarts the 4 JVM business services one at a time instead of
# `docker compose restart <all 4>`, which relaunches all 4 JVMs' class-loading/
# JIT warmup simultaneously and spikes CPU on this host's 4 cores just as badly
# as an unstaged `docker compose up -d`. Use this after `scripts/build.sh`
# rebuilds images, or after any Consul KV change that requires a restart to
# pick up.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

JVM_BUFFER="${JVM_INTERVAL:-5}"       # extra buffer after a business service reports ready
READY_TIMEOUT="${READY_TIMEOUT:-40}"  # max seconds to wait for a business service's actuator/health

for svc in customers-service vets-service visits-service api-gateway; do
  echo "--- restarting $svc ---"
  docker compose up -d --wait --force-recreate "$svc"
  wait_ready "$svc" "${SVC_PORT[$svc]}" "$READY_TIMEOUT"
  echo "  (pausing ${JVM_BUFFER}s)"
  sleep "$JVM_BUFFER"
done

echo "Done."
