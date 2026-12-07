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

# Returns the inside of a double-quoted dotenv value, unescaping \" and \\.
_load_env_double() {
  local raw="$1" out="" i ch
  for ((i = 1; i < ${#raw}; i++)); do
    ch="${raw:i:1}"
    if [ "$ch" = '\' ]; then
      i=$((i + 1))
      out+="${raw:i:1}"
    elif [ "$ch" = '"' ]; then
      break
    else
      out+="$ch"
    fi
  done
  printf '%s' "$out"
}

# Expands $VAR and ${VAR} from the current environment (including keys exported
# earlier in the file), like Compose's dotenv interpolation. Does not execute
# command substitution or support defaults; unknown names expand to empty.
_load_env_expand() {
  local value="$1" name guard=0
  while [ "$guard" -lt 10 ]; do
    guard=$((guard + 1))
    if [[ "$value" =~ \$\{([A-Za-z_][A-Za-z0-9_]*)\} ]]; then
      name="${BASH_REMATCH[1]}"
      value="${value//\$\{$name\}/${!name:-}}"
    elif [[ "$value" =~ \$([A-Za-z_][A-Za-z0-9_]*) ]]; then
      name="${BASH_REMATCH[1]}"
      value="${value//\$$name/${!name:-}}"
    else
      break
    fi
  done
  printf '%s' "$value"
}

# Parses KEY=VALUE lines from an env file without executing it. Exports a key
# only when the shell environment has not already set it, so an explicit
# `REMOTE_HOST=... ./scripts/dev.sh` beats `.env`. Handles an optional `export`
# prefix, single or double quotes, `\"` escapes, inline ` # comments` on
# unquoted values, `$VAR`/`${VAR}` interpolation outside single quotes, CRLF
# line endings, and `=` inside values.
load_env() {
  local file="${1:-${ENV_FILE:-${REPO_ROOT:-.}/.env}}"
  [ -f "$file" ] || return 0
  local line key value
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in
      ''|'#'*) continue ;;
      export[[:space:]]*)
        line="${line#export}"
        line="${line#"${line%%[![:space:]]*}"}"
        ;;
    esac
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"
    key="${key%"${key##*[![:space:]]}"}"
    value="${line#*=}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    case "$value" in
      \"*)
        value="$(_load_env_double "$value")"
        value="$(_load_env_expand "$value")"
        ;;
      \'*)
        value="${value#\'}"
        value="${value%%\'*}"
        ;;
      *)
        value="${value%%[[:space:]]#*}"
        value="${value%"${value##*[![:space:]]}"}"
        value="$(_load_env_expand "$value")"
        ;;
    esac
    if [ -z "${!key+x}" ]; then
      export "$key=$value"
    fi
  done < "$file"
}
