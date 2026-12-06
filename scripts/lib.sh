# Shared helpers for staged-up.sh and staged-restart.sh. Sourced, not executed.

# customers/vets/visits-service and api-gateway ship with no Docker-level
# HEALTHCHECK (confirmed via `docker inspect ... .Config.Healthcheck` -> null),
# so `docker compose up -d --wait` only waits for the container process to
# start running — it reports "Healthy" within ~1s, well before the Spring Boot
# app inside has actually finished booting (~25-30s: JPA, Consul registration,
# Tomcat). wait_ready polls the app's own /actuator/health from inside its
# container (curl is present in these images) so the caller can tell a service
# is actually ready to take traffic, instead of guessing via a fixed sleep.
wait_ready() {
  local svc="$1" port="$2" timeout="${3:-40}"
  local waited=0
  until docker compose exec -T "$svc" curl -sf --connect-timeout 2 --max-time 5 \
      "http://localhost:$port/actuator/health" >/dev/null 2>&1; do
    sleep 2
    waited=$((waited + 2))
    if [ "$waited" -ge "$timeout" ]; then
      echo "  warning: $svc not ready after ${timeout}s (actuator/health never returned OK), continuing anyway"
      return 1
    fi
  done
  echo "  $svc ready after ${waited}s"
}

declare -A SVC_PORT=(
  [customers-service]=8081
  [visits-service]=8082
  [vets-service]=8083
  [api-gateway]=8080
)
