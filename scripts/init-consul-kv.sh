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
