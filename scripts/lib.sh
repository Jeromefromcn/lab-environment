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

# Parses KEY=VALUE lines from an env file without executing it. Exports a key
# only when the shell environment has not already set it, so an explicit
# `REMOTE_HOST=... ./scripts/dev.sh` beats `.env`. Handles optional single or
# double quotes, inline ` # comments` on unquoted/quoted values, CRLF line
# endings, and `=` inside values.
load_env() {
  local file="${1:-${ENV_FILE:-${REPO_ROOT:-.}/.env}}"
  [ -f "$file" ] || return 0
  local line key value
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in
      ''|'#'*) continue ;;
    esac
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"
    value="${line#*=}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    case "$value" in
      \"*)
        value="${value#\"}"
        value="${value%%\"*}"
        ;;
      \'*)
        value="${value#\'}"
        value="${value%%\'*}"
        ;;
      *)
        value="${value%%[[:space:]]#*}"
        value="${value%"${value##*[![:space:]]}"}"
        ;;
    esac
    if [ -z "${!key+x}" ]; then
      export "$key=$value"
    fi
  done < "$file"
}
