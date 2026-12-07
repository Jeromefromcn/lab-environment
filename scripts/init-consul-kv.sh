#!/bin/bash
# Seeds base config + chaos toggles (all OFF) into Consul KV.
# Consul runs in -dev mode and does NOT persist data, so this must be
# re-run after every `docker-compose up`.
#
# KV layout:
#   config/<service>/data/<key>  — static config each service reads via
#                                  spring-cloud-starter-consul-config at startup
#   chaos/<service>/<name>       — chaos toggles, deliberately a SEPARATE
#                                  top-level prefix so flipping one never
#                                  triggers Spring Cloud Consul Config's
#                                  watch/refresh (see spring-petclinic-microservices/CLAUDE.md)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
load_env

REMOTE_HOST="${REMOTE_HOST:-}"
REMOTE_EXEC="${REMOTE_EXEC:-0}"
REMOTE_DIR="${REMOTE_DIR:-$REPO_ROOT}"
REMOTE_IP="${REMOTE_IP:-}"

# With REMOTE_HOST configured, seed the runtime host's Consul, not localhost.
if [ -n "$REMOTE_HOST" ] && [ "$REMOTE_EXEC" != "1" ]; then
  if [ -z "$REMOTE_IP" ]; then
    echo "error: REMOTE_IP is not set; add it to .env or the environment" >&2
    exit 1
  fi
  ssh "$REMOTE_HOST" "cd $(printf %q "$REMOTE_DIR") && REMOTE_EXEC=1 CONSUL_HTTP_ADDR=$(printf %q "http://$REMOTE_IP:8600") ./scripts/init-consul-kv.sh"
  exit $?
fi

CONSUL_HTTP_ADDR="${CONSUL_HTTP_ADDR:-http://localhost:8600}"

put() {
  local key="$1" value="$2"
  curl -sf --request PUT --data "$value" "$CONSUL_HTTP_ADDR/v1/kv/$key" > /dev/null
  echo "  $key = $value"
}

echo "Seeding base config into Consul KV at $CONSUL_HTTP_ADDR ..."

# db.password is deliberately NOT seeded: compose supplies it to the three
# business services as DATA_DB_PASSWORD; k3s supplies it from the
# lab-db-credentials SealedSecret (docker-gitops repo).
for service in customers-service vets-service visits-service; do
  db_name="${service%-service}"   # customers-service -> customers
  echo "-- $service"
  put "config/$service/data/db.host" "postgres"
  put "config/$service/data/db.port" "5432"
  put "config/$service/data/db.name" "$db_name"
  put "config/$service/data/db.user" "petclinic"
done

echo "-- visits-service (redis config)"
put "config/visits-service/data/redis.host" "redis"
put "config/visits-service/data/redis.port" "6379"

echo "-- customers-service (chaos toggles, default off)"
put "chaos/customers-service/slow-query-enabled" "false"
put "chaos/customers-service/downstream-error" "false"

echo "-- visits-service (chaos toggles, default off)"
put "chaos/visits-service/redis-timeout" "false"
put "chaos/visits-service/slow-query-enabled" "false"

echo "Done."
