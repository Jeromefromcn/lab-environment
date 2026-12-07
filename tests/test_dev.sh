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
if [ "${1:-}" = "compose" ] && [ "${2:-}" = "exec" ] && [ -n "${FAKE_DOCKER_FAIL_SVC:-}" ]; then
  for arg in "$@"; do
    [ "$arg" = "$FAKE_DOCKER_FAIL_SVC" ] && exit 1
  done
fi
exit 0
SH
chmod +x "$TMP/bin/docker"

cat > "$TMP/bin/curl" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_CURL_LOG"
exit 0
SH
chmod +x "$TMP/bin/curl"

export PATH="$TMP/bin:$PATH"
export FAKE_DOCKER_LOG="$TMP/docker.log"
export FAKE_CURL_LOG="$TMP/curl.log"
unset REMOTE_HOST REMOTE_DIR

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

if [ "$failures" -ne 0 ]; then
  echo "$failures test(s) failed"
  exit 1
fi
echo "all tests passed"
