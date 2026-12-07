#!/bin/bash
# Behaviour tests for scripts/dev.sh. Docker and curl are stubbed on PATH so
# these run without a live stack. They assert what dev.sh delegates, not how.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEV="$SCRIPT_DIR/../scripts/dev.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin"

cat > "$TMP/bin/docker" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_DOCKER_LOG"
if [ "${1:-}" = "image" ] && [ "${2:-}" = "inspect" ] && [ -n "${FAKE_IMAGE_ID:-}" ]; then
  printf '%s\n' "$FAKE_IMAGE_ID"
fi
if [ -n "${BIND_IP:-}" ]; then
  printf 'BIND_IP=%s\n' "$BIND_IP" >> "$FAKE_DOCKER_LOG"
fi
if [ "${1:-}" = "compose" ] && [ "${2:-}" = "exec" ] && [ -n "${FAKE_DOCKER_FAIL_SVC:-}" ]; then
  for arg in "$@"; do
    [ "$arg" = "$FAKE_DOCKER_FAIL_SVC" ] && exit 1
  done
fi
exit 0
SH
chmod +x "$TMP/bin/docker"

cat > "$TMP/bin/ssh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_SSH_LOG"
[ -t 0 ] || cat >/dev/null 2>&1 || true
[ -n "${FAKE_SSH_STDOUT:-}" ] && printf '%s\n' "$FAKE_SSH_STDOUT"
[ -n "${FAKE_SSH_FAIL:-}" ] && exit 1
exit 0
SH
chmod +x "$TMP/bin/ssh"

cat > "$TMP/bin/tar" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_TAR_LOG"
exit 0
SH
chmod +x "$TMP/bin/tar"

REAL_PYTHON="$(command -v python3)"
cat > "$TMP/bin/python3" <<SH
#!/bin/bash
if [ -n "\${FAKE_PYTHON_ENV_LOG:-}" ]; then
  {
    echo "MCP_URL=\${MCP_URL:-}"
    echo "REMOTE_HOST=\${REMOTE_HOST:-}"
  } >> "\$FAKE_PYTHON_ENV_LOG"
  exit 0
fi
exec "$REAL_PYTHON" "\$@"
SH
chmod +x "$TMP/bin/python3"

cat > "$TMP/bin/curl" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_CURL_LOG"
exit 0
SH
chmod +x "$TMP/bin/curl"

export PATH="$TMP/bin:$PATH"
export FAKE_DOCKER_LOG="$TMP/docker.log"
export FAKE_CURL_LOG="$TMP/curl.log"
export FAKE_SSH_LOG="$TMP/ssh.log"
export FAKE_TAR_LOG="$TMP/tar.log"
FAKE_PYTHON_ENV_LOG="$TMP/py.log"
export ENV_FILE="$TMP/env"
: > "$ENV_FILE"
unset REMOTE_HOST REMOTE_EXEC REMOTE_DIR REMOTE_IP REMOTE_BIND_IP MCP_URL PUBLIC_HOST BIND_IP
unset FAKE_IMAGE_ID FAKE_SSH_STDOUT FAKE_SSH_FAIL

failures=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1${2:+ — $2}"; failures=$((failures + 1)); }

test_no_args_shows_usage_and_exits_1() {
  : > "$FAKE_DOCKER_LOG"
  local out rc
  out=$("$DEV" 2>&1); rc=$?
  if [ "$rc" -eq 1 ] && grep -q "Usage:" <<<"$out"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc"
  fi
}

test_help_exits_0() {
  local rc
  "$DEV" --help >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 0 ] && pass "${FUNCNAME[0]}" || fail "${FUNCNAME[0]}" "rc=$rc"
}

test_unknown_command_exits_1() {
  local rc
  "$DEV" wat >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 1 ] && pass "${FUNCNAME[0]}" || fail "${FUNCNAME[0]}" "rc=$rc"
}

test_reset_without_yes_refuses_before_docker() {
  : > "$FAKE_DOCKER_LOG"
  local out rc
  out=$("$DEV" reset 2>&1); rc=$?
  if [ "$rc" -eq 1 ] && grep -q "reset --yes" <<<"$out" && ! grep -q "compose down" "$FAKE_DOCKER_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc docker=$(tr '\n' ';' < "$FAKE_DOCKER_LOG")"
  fi
}

test_down_keeps_volumes() {
  : > "$FAKE_DOCKER_LOG"
  local rc calls
  "$DEV" down >/dev/null 2>&1; rc=$?
  calls=$(<"$FAKE_DOCKER_LOG")
  if [ "$rc" -eq 0 ] && [ "$calls" = "compose down" ]; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc calls=$calls"
  fi
}

test_logs_passthrough() {
  : > "$FAKE_DOCKER_LOG"
  local rc calls
  "$DEV" logs foo bar >/dev/null 2>&1; rc=$?
  calls=$(<"$FAKE_DOCKER_LOG")
  if [ "$rc" -eq 0 ] && [ "$calls" = "compose logs -f foo bar" ]; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc calls=$calls"
  fi
}

test_status_all_healthy_exits_0() {
  : > "$FAKE_DOCKER_LOG"
  local out rc healthy
  out=$("$DEV" status 2>&1); rc=$?
  healthy=$(grep -c ': HEALTHY' <<<"$out" || true)
  if [ "$rc" -eq 0 ] && [ "$healthy" -eq 4 ] \
     && grep -qx 'compose ps -a' "$FAKE_DOCKER_LOG" \
     && grep -q -- '--max-time 5' "$FAKE_DOCKER_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc healthy=$healthy"
  fi
}

test_status_one_unhealthy_exits_1_after_all_checks() {
  : > "$FAKE_DOCKER_LOG"
  local out rc checked
  out=$(FAKE_DOCKER_FAIL_SVC=visits-service "$DEV" status 2>&1); rc=$?
  checked=$(grep -cE ': (HEALTHY|UNHEALTHY)$' <<<"$out" || true)
  if [ "$rc" -eq 1 ] && grep -q 'visits-service: UNHEALTHY' <<<"$out" && [ "$checked" -eq 4 ]; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc checked=$checked"
  fi
}

test_eval_passes_args_through() {
  local out rc
  out=$("$DEV" eval --help 2>&1); rc=$?
  if [ "$rc" -eq 0 ] && grep -q "usage:" <<<"$out"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc"
  fi
}

test_wait_ready_bounds_curl() {
  : > "$FAKE_DOCKER_LOG"
  (source "$SCRIPT_DIR/../scripts/lib.sh"; wait_ready customers-service 8081 2) >/dev/null 2>&1
  if grep -q -- '--max-time 5' "$FAKE_DOCKER_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "calls=$(tr '\n' ';' < "$FAKE_DOCKER_LOG")"
  fi
}

test_reset_yes_down_v_then_up() {
  : > "$FAKE_DOCKER_LOG"
  : > "$FAKE_CURL_LOG"
  local out rc
  out=$(STAGE_INTERVAL=0 JVM_INTERVAL=0 READY_TIMEOUT=2 "$DEV" reset --yes 2>&1); rc=$?
  if [ "$rc" -eq 0 ] \
     && grep -qx 'compose down -v' "$FAKE_DOCKER_LOG" \
     && grep -q 'compose up -d --wait' "$FAKE_DOCKER_LOG" \
     && grep -q -- '--max-time 5' "$FAKE_CURL_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc docker=$(tr '\n' ';' < "$FAKE_DOCKER_LOG")"
  fi
}

test_runs_from_another_cwd() {
  local rc
  (cd "$TMP" && "$DEV" --help >/dev/null 2>&1); rc=$?
  [ "$rc" -eq 0 ] && pass "${FUNCNAME[0]}" || fail "${FUNCNAME[0]}" "rc=$rc"
}

load_env_value() {
  ( source "$SCRIPT_DIR/../scripts/lib.sh"; load_env "$1"; printf '%s\n' "${!2-}" )
}

test_load_env_sets_unset_keys() {
  local f="$TMP/env-basic" host dir
  printf 'REMOTE_HOST=vps-oracle2\nREMOTE_DIR=/srv/lab\n' > "$f"
  host=$(load_env_value "$f" REMOTE_HOST)
  dir=$(load_env_value "$f" REMOTE_DIR)
  if [ "$host" = "vps-oracle2" ] && [ "$dir" = "/srv/lab" ]; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "host=$host dir=$dir"
  fi
}

test_load_env_does_not_override_shell() {
  local f="$TMP/env-precedence" got
  printf 'REMOTE_HOST=from-file\n' > "$f"
  got=$(REMOTE_HOST=from-shell load_env_value "$f" REMOTE_HOST)
  [ "$got" = "from-shell" ] && pass "${FUNCNAME[0]}" || fail "${FUNCNAME[0]}" "got=$got"
}

test_load_env_accepts_export_prefix() {
  local f="$TMP/env-export" got
  printf 'export REMOTE_HOST=from-export\n' > "$f"
  got=$(load_env_value "$f" REMOTE_HOST)
  [ "$got" = "from-export" ] && pass "${FUNCNAME[0]}" || fail "${FUNCNAME[0]}" "got=$got"
}

test_load_env_expands_variables() {
  local f="$TMP/env-expand" dir quoted
  cat > "$f" <<'EOF'
LAB_TEST_ROOT=/srv
REMOTE_DIR=${LAB_TEST_ROOT}/lab
QUOTED_DIR="${LAB_TEST_ROOT}/quoted"
EOF
  dir=$(unset REMOTE_DIR; load_env_value "$f" REMOTE_DIR)
  quoted=$(unset QUOTED_DIR; load_env_value "$f" QUOTED_DIR)
  if [ "$dir" = "/srv/lab" ] && [ "$quoted" = "/srv/quoted" ]; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "dir='$dir' quoted='$quoted'"
  fi
}

test_load_env_keeps_single_quotes_literal() {
  local f="$TMP/env-single" got
  printf "LAB_TEST_LITERAL='\${LAB_TEST_ROOT}/x'\n" > "$f"
  got=$(load_env_value "$f" LAB_TEST_LITERAL)
  [ "$got" = '${LAB_TEST_ROOT}/x' ] && pass "${FUNCNAME[0]}" || fail "${FUNCNAME[0]}" "got='$got'"
}

test_load_env_unescapes_double_quotes() {
  local f="$TMP/env-escaped" got
  printf 'LAB_TEST_QUOTED="p\\"w"\n' > "$f"
  got=$(load_env_value "$f" LAB_TEST_QUOTED)
  [ "$got" = 'p"w' ] && pass "${FUNCNAME[0]}" || fail "${FUNCNAME[0]}" "got='$got'"
}

test_load_env_parses_comments_and_quotes() {
  local f="$TMP/env-parse" host pw inline
  cat > "$f" <<'EOF'
# comment line
REMOTE_HOST="vps oracle"   # inline comment
DATA_DB_PASSWORD='p=a#s'
EOF
  host=$(load_env_value "$f" REMOTE_HOST)
  pw=$(load_env_value "$f" DATA_DB_PASSWORD)
  printf 'REMOTE_HOST="vps oracle"   # x\n' > "$TMP/env-inline"
  inline=$(load_env_value "$TMP/env-inline" REMOTE_HOST)
  if [ "$host" = "vps oracle" ] && [ "$pw" = "p=a#s" ] && [ "$inline" = "vps oracle" ]; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "host='$host' pw='$pw' inline='$inline'"
  fi
}

test_local_mode_no_ssh_or_tar() {
  : > "$FAKE_SSH_LOG"; : > "$FAKE_TAR_LOG"; : > "$FAKE_DOCKER_LOG"
  printf 'DATA_DB_PASSWORD=unrelated\n' > "$ENV_FILE"
  local rc
  "$DEV" down >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ] && [ ! -s "$FAKE_SSH_LOG" ] && [ ! -s "$FAKE_TAR_LOG" ] \
     && grep -qx 'compose down' "$FAKE_DOCKER_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc ssh=$(<"$FAKE_SSH_LOG") tar=$(<"$FAKE_TAR_LOG")"
  fi
  : > "$ENV_FILE"
}

test_remote_down_syncs_and_dispatches() {
  : > "$FAKE_SSH_LOG"; : > "$FAKE_TAR_LOG"; : > "$FAKE_DOCKER_LOG"
  local rc
  REMOTE_HOST=vps-oracle2 REMOTE_DIR=/srv/lab REMOTE_IP=100.64.0.5 \
    "$DEV" down >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ] \
     && grep -q -- '--exclude=.git' "$FAKE_TAR_LOG" \
     && grep -q 'cd /srv/lab' "$FAKE_SSH_LOG" \
     && grep -q 'REMOTE_EXEC=1' "$FAKE_SSH_LOG" \
     && grep -q 'REMOTE_IP=100\.64\.0\.5' "$FAKE_SSH_LOG" \
     && grep -q './scripts/dev\.sh down' "$FAKE_SSH_LOG" \
     && ! grep -q 'compose down' "$FAKE_DOCKER_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc ssh=$(<"$FAKE_SSH_LOG")"
  fi
}

test_remote_sync_excludes_claude_state() {
  : > "$FAKE_TAR_LOG"
  REMOTE_HOST=vps REMOTE_IP=100.64.0.5 "$DEV" down >/dev/null 2>&1
  if grep -q -- '--exclude=.claude' "$FAKE_TAR_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "tar=$(<"$FAKE_TAR_LOG")"
  fi
}

test_remote_exec_guard_runs_locally() {
  : > "$FAKE_SSH_LOG"; : > "$FAKE_DOCKER_LOG"
  local rc
  REMOTE_HOST=vps REMOTE_EXEC=1 "$DEV" down >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ] && grep -qx 'compose down' "$FAKE_DOCKER_LOG" && [ ! -s "$FAKE_SSH_LOG" ]; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc ssh=$(<"$FAKE_SSH_LOG")"
  fi
}

test_remote_ip_autodetected() {
  : > "$FAKE_SSH_LOG"
  local rc
  REMOTE_HOST=vps FAKE_SSH_STDOUT=100.64.0.7 "$DEV" down >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ] && grep -q 'REMOTE_IP=100\.64\.0\.7' "$FAKE_SSH_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc ssh=$(<"$FAKE_SSH_LOG")"
  fi
}

test_remote_ip_detection_failure_aborts() {
  : > "$FAKE_SSH_LOG"; : > "$FAKE_DOCKER_LOG"; : > "$FAKE_TAR_LOG"
  local out rc
  out=$(REMOTE_HOST=vps FAKE_SSH_FAIL=1 "$DEV" down 2>&1); rc=$?
  if [ "$rc" -ne 0 ] && grep -q 'REMOTE_IP' <<<"$out" \
     && [ ! -s "$FAKE_TAR_LOG" ] && ! grep -q 'compose down' "$FAKE_DOCKER_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc out=$out"
  fi
}

test_env_file_supplies_remote_config() {
  : > "$FAKE_SSH_LOG"
  printf 'REMOTE_HOST=env-host\nREMOTE_DIR=/srv/from-env\nREMOTE_IP=100.64.0.8\n' > "$ENV_FILE"
  "$DEV" down >/dev/null 2>&1
  if grep -q 'env-host' "$FAKE_SSH_LOG" && grep -q 'cd /srv/from-env' "$FAKE_SSH_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "ssh=$(<"$FAKE_SSH_LOG")"
  fi
  : > "$ENV_FILE"
}

test_shell_env_beats_env_file() {
  : > "$FAKE_SSH_LOG"
  printf 'REMOTE_HOST=env-host\nREMOTE_IP=100.64.0.8\n' > "$ENV_FILE"
  REMOTE_HOST=shell-host "$DEV" down >/dev/null 2>&1
  if grep -q 'shell-host' "$FAKE_SSH_LOG" && ! grep -q 'env-host' "$FAKE_SSH_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "ssh=$(<"$FAKE_SSH_LOG")"
  fi
  : > "$ENV_FILE"
}

test_remote_dispatch_quotes_arguments() {
  : > "$FAKE_SSH_LOG"
  REMOTE_HOST=vps REMOTE_IP=100.64.0.5 "$DEV" logs "foo bar" 'x;y' >/dev/null 2>&1
  if grep -qF 'foo\ bar' "$FAKE_SSH_LOG" && grep -qF 'x\;y' "$FAKE_SSH_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "ssh=$(<"$FAKE_SSH_LOG")"
  fi
}

test_remote_exec_binds_configured_ip() {
  : > "$FAKE_DOCKER_LOG"
  REMOTE_EXEC=1 REMOTE_BIND_IP=100.64.0.5 "$DEV" down >/dev/null 2>&1
  if grep -qx 'BIND_IP=100.64.0.5' "$FAKE_DOCKER_LOG" && grep -qx 'compose down' "$FAKE_DOCKER_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "docker=$(tr '\n' ';' < "$FAKE_DOCKER_LOG")"
  fi
}

test_public_host_in_urls() {
  : > "$FAKE_DOCKER_LOG"; : > "$FAKE_CURL_LOG"
  local out
  out=$(REMOTE_EXEC=1 REMOTE_BIND_IP=100.64.0.5 PUBLIC_HOST=100.64.0.5 \
        STAGE_INTERVAL=0 JVM_INTERVAL=0 READY_TIMEOUT=2 "$DEV" up 2>&1)
  if grep -q 'App        http://100.64.0.5:180' <<<"$out" \
     && grep -q 'MCP        http://100.64.0.5:8865/mcp' <<<"$out"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "out=$out"
  fi
}

test_remote_up_health_urls_use_bound_address() {
  : > "$FAKE_SSH_LOG"; : > "$FAKE_DOCKER_LOG"; : > "$FAKE_TAR_LOG"
  local rc
  REMOTE_HOST=vps REMOTE_IP=100.64.0.5 FAKE_IMAGE_ID=sha256:same FAKE_SSH_STDOUT=sha256:same \
    "$DEV" up >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ] \
     && grep -q 'GATEWAY_URL=http://100\.64\.0\.5:180' "$FAKE_SSH_LOG" \
     && grep -q 'CONSUL_HTTP_ADDR=http://100\.64\.0\.5:8600' "$FAKE_SSH_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc ssh=$(<"$FAKE_SSH_LOG")"
  fi
}

test_remote_up_skips_shipping_when_ids_match() {
  : > "$FAKE_DOCKER_LOG"; : > "$FAKE_SSH_LOG"; : > "$FAKE_TAR_LOG"
  local rc
  REMOTE_HOST=vps REMOTE_IP=100.64.0.5 FAKE_IMAGE_ID=sha256:same FAKE_SSH_STDOUT=sha256:same \
    "$DEV" up >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ] && ! grep -q 'save' "$FAKE_DOCKER_LOG" \
     && grep -q './scripts/dev\.sh up' "$FAKE_SSH_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc docker=$(tr '\n' ';' < "$FAKE_DOCKER_LOG")"
  fi
}

test_remote_up_ships_changed_images() {
  : > "$FAKE_DOCKER_LOG"; : > "$FAKE_SSH_LOG"
  local rc
  REMOTE_HOST=vps REMOTE_IP=100.64.0.5 FAKE_IMAGE_ID=sha256:local FAKE_SSH_STDOUT=sha256:remote \
    "$DEV" up >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ] && grep -q 'save' "$FAKE_DOCKER_LOG" \
     && grep -q 'docker load' "$FAKE_SSH_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc docker=$(tr '\n' ';' < "$FAKE_DOCKER_LOG")"
  fi
}

test_missing_remote_image_is_shipped() {
  : > "$FAKE_DOCKER_LOG"; : > "$FAKE_SSH_LOG"
  local rc
  REMOTE_HOST=vps REMOTE_IP=100.64.0.5 FAKE_IMAGE_ID=sha256:local \
    "$DEV" up >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ] && grep -q 'save' "$FAKE_DOCKER_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc docker=$(tr '\n' ';' < "$FAKE_DOCKER_LOG")"
  fi
}

test_remote_eval_exports_mcp_url_without_ssh() {
  : > "$FAKE_SSH_LOG"; : > "$FAKE_TAR_LOG"; : > "$FAKE_PYTHON_ENV_LOG"
  local rc
  REMOTE_HOST=vps REMOTE_DIR=/srv/lab REMOTE_IP=100.64.0.5 FAKE_PYTHON_ENV_LOG="$TMP/py.log" \
    "$DEV" eval >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ] \
     && grep -qx 'MCP_URL=http://100.64.0.5:8865/mcp' "$TMP/py.log" \
     && grep -qx 'REMOTE_HOST=vps' "$TMP/py.log" \
     && [ ! -s "$FAKE_SSH_LOG" ] && [ ! -s "$FAKE_TAR_LOG" ]; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc py=$(<"$TMP/py.log") ssh=$(<"$FAKE_SSH_LOG")"
  fi
}

test_remote_eval_honours_explicit_mcp_url() {
  : > "$FAKE_PYTHON_ENV_LOG"
  REMOTE_HOST=vps REMOTE_IP=100.64.0.5 MCP_URL=http://custom:8865/mcp FAKE_PYTHON_ENV_LOG="$TMP/py.log" \
    "$DEV" eval >/dev/null 2>&1
  if grep -qx 'MCP_URL=http://custom:8865/mcp' "$TMP/py.log"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "py=$(<"$TMP/py.log")"
  fi
}

test_inject_chaos_dispatches_remote() {
  : > "$FAKE_SSH_LOG"; : > "$FAKE_DOCKER_LOG"
  local rc
  REMOTE_HOST=vps REMOTE_DIR=/srv/lab \
    "$SCRIPT_DIR/../scripts/inject-chaos.sh" customers_slow_query >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ] \
     && grep -q 'REMOTE_EXEC=1 ./scripts/inject-chaos\.sh customers_slow_query' "$FAKE_SSH_LOG" \
     && ! grep -q 'compose exec' "$FAKE_DOCKER_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc ssh=$(<"$FAKE_SSH_LOG")"
  fi
}

test_inject_chaos_list_runs_locally() {
  : > "$FAKE_SSH_LOG"
  local out
  out=$(REMOTE_HOST=vps "$SCRIPT_DIR/../scripts/inject-chaos.sh" --list)
  if grep -q '^customers_slow_query$' <<<"$out" && [ ! -s "$FAKE_SSH_LOG" ]; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "out=$out ssh=$(<"$FAKE_SSH_LOG")"
  fi
}

test_init_consul_kv_dispatches_remote() {
  : > "$FAKE_SSH_LOG"; : > "$FAKE_CURL_LOG"
  local rc
  REMOTE_HOST=vps REMOTE_DIR=/srv/lab REMOTE_IP=100.64.0.5 \
    "$SCRIPT_DIR/../scripts/init-consul-kv.sh" >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ] \
     && grep -q 'cd /srv/lab' "$FAKE_SSH_LOG" \
     && grep -q 'REMOTE_EXEC=1' "$FAKE_SSH_LOG" \
     && grep -q 'CONSUL_HTTP_ADDR=http://100\.64\.0\.5:8600' "$FAKE_SSH_LOG" \
     && grep -q './scripts/init-consul-kv\.sh' "$FAKE_SSH_LOG" \
     && [ ! -s "$FAKE_CURL_LOG" ]; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc ssh=$(<"$FAKE_SSH_LOG") curl=$(<"$FAKE_CURL_LOG")"
  fi
}

test_init_consul_kv_remote_exec_seeds_locally() {
  : > "$FAKE_SSH_LOG"; : > "$FAKE_CURL_LOG"
  local rc
  REMOTE_HOST=vps REMOTE_EXEC=1 CONSUL_HTTP_ADDR=http://100.64.0.5:8600 \
    "$SCRIPT_DIR/../scripts/init-consul-kv.sh" >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ] && [ ! -s "$FAKE_SSH_LOG" ] \
     && grep -q 'http://100\.64\.0\.5:8600/v1/kv/' "$FAKE_CURL_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "rc=$rc ssh=$(<"$FAKE_SSH_LOG") curl=$(<"$FAKE_CURL_LOG")"
  fi
}

test_inject_chaos_remote_exec_runs_docker() {
  : > "$FAKE_SSH_LOG"; : > "$FAKE_DOCKER_LOG"
  REMOTE_HOST=vps REMOTE_EXEC=1 \
    "$SCRIPT_DIR/../scripts/inject-chaos.sh" customers_slow_query >/dev/null 2>&1
  if [ ! -s "$FAKE_SSH_LOG" ] && grep -q 'compose exec -T consul consul kv put' "$FAKE_DOCKER_LOG"; then
    pass "${FUNCNAME[0]}"
  else
    fail "${FUNCNAME[0]}" "docker=$(tr '\n' ';' < "$FAKE_DOCKER_LOG")"
  fi
}

test_no_args_shows_usage_and_exits_1
test_help_exits_0
test_unknown_command_exits_1
test_reset_without_yes_refuses_before_docker
test_down_keeps_volumes
test_logs_passthrough
test_status_all_healthy_exits_0
test_status_one_unhealthy_exits_1_after_all_checks
test_eval_passes_args_through
test_wait_ready_bounds_curl
test_reset_yes_down_v_then_up
test_runs_from_another_cwd
test_load_env_sets_unset_keys
test_load_env_does_not_override_shell
test_load_env_parses_comments_and_quotes
test_load_env_accepts_export_prefix
test_load_env_expands_variables
test_load_env_keeps_single_quotes_literal
test_load_env_unescapes_double_quotes
test_local_mode_no_ssh_or_tar
test_remote_down_syncs_and_dispatches
test_remote_sync_excludes_claude_state
test_remote_exec_guard_runs_locally
test_remote_ip_autodetected
test_remote_ip_detection_failure_aborts
test_env_file_supplies_remote_config
test_shell_env_beats_env_file
test_remote_dispatch_quotes_arguments
test_remote_exec_binds_configured_ip
test_public_host_in_urls
test_remote_up_health_urls_use_bound_address
test_remote_up_skips_shipping_when_ids_match
test_remote_up_ships_changed_images
test_missing_remote_image_is_shipped
test_remote_eval_exports_mcp_url_without_ssh
test_remote_eval_honours_explicit_mcp_url
test_inject_chaos_dispatches_remote
test_inject_chaos_list_runs_locally
test_inject_chaos_remote_exec_runs_docker
test_init_consul_kv_dispatches_remote
test_init_consul_kv_remote_exec_seeds_locally

if [ "$failures" -ne 0 ]; then
  echo "$failures test(s) failed"
  exit 1
fi
echo "all tests passed"
