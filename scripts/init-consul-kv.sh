#!/bin/bash
# Seeds base config + chaos toggles (all OFF) into Consul KV.
# Consul runs in -dev mode and does NOT persist data, so this must be
# re-run after every `docker-compose up`.
#
# KV layout: config/<service>/data/<key>  (matches what each service's
# spring-cloud-starter-consul-config reads; see spring-petclinic-microservices/CLAUDE.md)
set -euo pipefail

CONSUL_HTTP_ADDR="${CONSUL_HTTP_ADDR:-http://localhost:8600}"

put() {
  local key="$1" value="$2"
  curl -sf --request PUT --data "$value" "$CONSUL_HTTP_ADDR/v1/kv/$key" > /dev/null
  echo "  $key = $value"
}

echo "Seeding base config into Consul KV at $CONSUL_HTTP_ADDR ..."

for service in customers-service vets-service visits-service; do
  db_name="${service%-service}"   # customers-service -> customers
  echo "-- $service"
  put "config/$service/data/db.host" "postgres"
  put "config/$service/data/db.port" "5432"
  put "config/$service/data/db.name" "$db_name"
  put "config/$service/data/db.user" "petclinic"
  put "config/$service/data/db.password" "petclinic"
done

echo "-- customers-service (chaos toggles, default off)"
put "config/customers-service/data/chaos.slow-query-enabled" "false"
put "config/customers-service/data/chaos.downstream-error" "false"

echo "-- visits-service (chaos toggles, default off)"
put "config/visits-service/data/redis.host" "redis"
put "config/visits-service/data/redis.port" "6379"
put "config/visits-service/data/chaos.redis-timeout" "false"
put "config/visits-service/data/chaos.slow-query-enabled" "false"

echo "Done."
