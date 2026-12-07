# Remote Compose Runtime Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let `scripts/dev.sh` run the Compose stack on another host selected by `REMOTE_HOST`, with zero change in behaviour when it is unset.

**Architecture:** `dev.sh` loads `.env` without executing it, and when `REMOTE_HOST` is set it tar-syncs the working tree over SSH, ships only changed `ops-lab/*:dev` images, then re-runs itself on the remote host with `REMOTE_EXEC=1` so the existing local code path does the work. Eval stays local but dispatches chaos injection over SSH and points the MCP client at the remote tailnet address.

**Tech Stack:** Bash, Docker Compose v2, tar over SSH, Python 3 (eval harness), pytest.

**Spec:** `docs/superpowers/specs/2026-12-07-remote-compose-runtime-design.md`

## Global Constraints

- `REMOTE_HOST` unset or empty MUST leave every current local command byte-for-byte unchanged.
- Config precedence: an already-set shell environment variable wins over `.env`; `.env` is parsed, never `source`d.
- The remote host needs only Docker, `tar`, and SSH — no JDK, Maven, or rsync.
- Only the five `ops-lab/*:dev` images are shipped; commit tags stay local.
- Published ports default to `0.0.0.0` locally; in remote mode they default to `REMOTE_IP` (tailnet only).
- The eval harness, `claude` auth, and `eval/results/` stay on the development host.
- All committed text is English; one logical commit per task.

## Review Focus

Tests that pin these inputs are assigned inline to the owning task below.

1. `REMOTE_HOST` set but `REMOTE_IP` cannot be detected (SSH works, no tailscale) — must abort with a `REMOTE_IP` instruction, never fall back to a public bind. (Task 3)
2. `.env` with inline comments, quoted values, and `=` inside a value — must parse the same way a user reading Compose dotenv expects. (Task 1)
3. Local mode with an unrelated `.env` (e.g. only `DATA_DB_PASSWORD`) — must make no SSH or tar calls. (Task 3)
4. Remote `docker image inspect` fails because the image is absent — must count as a mismatch and ship the image. (Task 4)
5. Remote command arguments containing spaces or shell metacharacters — must survive SSH quoting. (Task 3)

## File Structure

- `scripts/lib.sh` — add `load_env`, shared by `dev.sh` and `inject-chaos.sh`.
- `scripts/dev.sh` — config defaults, remote dispatch, repo sync, image shipping, `PUBLIC_HOST` URLs, eval hybrid path.
- `scripts/inject-chaos.sh` — re-exec itself over SSH when `REMOTE_HOST` is set.
- `scripts/run_eval.py` — `MCP_URL` support via a generated MCP config.
- `docker-compose.yml` — `${BIND_IP:-0.0.0.0}` on all six published ports.
- `tests/test_dev.sh` — remote dispatch, quoting, sync, image shipping, eval exports, `inject-chaos` dispatch.
- `tests/test_config.sh` — port-binding contract.
- `tests/test_run_eval.py` — MCP config resolution.
- `README.md` — remote runtime documentation.

---

### Task 1: `.env` loader

**Files:**
- Modify: `scripts/lib.sh`
- Test: `tests/test_dev.sh`

**Interfaces:**
- Produces: `load_env [file] -> 0`. Exports every valid `KEY=VALUE` whose key is not already set, from `$1`, else `$ENV_FILE`, else `$REPO_ROOT/.env`. Missing file is a no-op.
- `ENV_FILE` is a test/override hook; it does not change the default path behaviour.

- [ ] **Step 1: Write the failing tests**

In `tests/test_dev.sh`, after the stub `export` lines, add `unset REMOTE_HOST REMOTE_DIR` (so the developer's environment cannot leak into the loader tests), then add a helper and three tests:

```bash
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
```

Add the three calls next to the existing test calls at the bottom.

- [ ] **Step 2: Run tests to verify they fail**

Run: `./tests/test_dev.sh`
Expected: the three new tests FAIL (`load_env` undefined, values empty); existing tests still pass.

- [ ] **Step 3: Implement `load_env` in `scripts/lib.sh`**

Append to `scripts/lib.sh`:

```bash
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
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `./tests/test_dev.sh`
Expected: all tests pass, including the three new ones.

- [ ] **Step 5: Commit**

```bash
git add scripts/lib.sh tests/test_dev.sh
git commit -m "Add non-executing .env loader with shell-env precedence"
```

---

### Task 2: Bind published ports through `BIND_IP`

**Files:**
- Modify: `docker-compose.yml:20,102,119,169,194,276`
- Test: `tests/test_config.sh`

**Interfaces:**
- Produces: every published port has the form `"${BIND_IP:-0.0.0.0}:<host>:<container>"`, so Compose substitutes the runtime host address.

- [ ] **Step 1: Write the failing test**

Append to `tests/test_config.sh`, before the final `echo "all config tests passed"`:

```bash
echo "-- published ports bind via BIND_IP"
BIND_IP= docker compose config --format json | python3 -c '
import json, sys
published = {
    "consul": "8600", "prometheus": "9190", "grafana": "3100",
    "jaeger": "16786", "mcp-toolkit": "8865", "api-gateway": "180",
}
svc = json.load(sys.stdin)["services"]
for name, host_port in published.items():
    ports = svc[name]["ports"]
    assert len(ports) == 1, (name, ports)
    assert ports[0]["host_ip"] == "0.0.0.0", (name, ports[0])
    assert str(ports[0]["published"]) == host_port, (name, ports[0])
print("   ok")
'

echo "-- BIND_IP override"
BIND_IP=100.64.0.5 docker compose config --format json | python3 -c '
import json, sys
svc = json.load(sys.stdin)["services"]
for name in ("consul", "prometheus", "grafana", "jaeger", "mcp-toolkit", "api-gateway"):
    assert svc[name]["ports"][0]["host_ip"] == "100.64.0.5", name
print("   ok")
'

echo "-- no bare host port mappings remain"
if grep -Eq '^[[:space:]]+- "[0-9]+:[0-9]+"' docker-compose.yml; then
  echo "   found a bare host:container port mapping" >&2
  exit 1
fi
echo "   ok"
```

- [ ] **Step 2: Run test to verify it fails**

Run: `./tests/test_config.sh`
Expected: FAIL — the default check passes trivially (`host_ip` is already `0.0.0.0`), but the `BIND_IP` override check and the bare-mapping `grep` both fail.

- [ ] **Step 3: Update all six published ports**

In `docker-compose.yml`, replace each mapping:

| Service | Old | New |
|---|---|---|
| consul | `"8600:8500"` | `"${BIND_IP:-0.0.0.0}:8600:8500"` |
| prometheus | `"9190:9090"` | `"${BIND_IP:-0.0.0.0}:9190:9090"` |
| grafana | `"3100:3000"` | `"${BIND_IP:-0.0.0.0}:3100:3000"` |
| jaeger | `"16786:16686"` | `"${BIND_IP:-0.0.0.0}:16786:16686"` |
| mcp-toolkit | `"8865:8765"` | `"${BIND_IP:-0.0.0.0}:8865:8765"` |
| api-gateway | `"180:8080"` | `"${BIND_IP:-0.0.0.0}:180:8080"` |

Keep each line's trailing comment.

- [ ] **Step 4: Run test to verify it passes**

Run: `./tests/test_config.sh`
Expected: `all config tests passed`.

- [ ] **Step 5: Commit**

```bash
git add docker-compose.yml tests/test_config.sh
git commit -m "Bind published ports through BIND_IP"
```

---

### Task 3: Remote dispatch, repo sync, and public URLs in `dev.sh`

**Files:**
- Modify: `scripts/dev.sh`
- Test: `tests/test_dev.sh`

**Interfaces:**
- Consumes: `load_env` (Task 1).
- Produces in `scripts/dev.sh`:
  - Config vars after `load_env`: `REMOTE_HOST` (default empty), `REMOTE_EXEC` (default `0`), `REMOTE_DIR` (default `$REPO_ROOT`), `REMOTE_IP`, `REMOTE_BIND_IP`, `PUBLIC_HOST` (default `localhost`).
  - `resolve_remote_ip() -> str` — prints the IP; on failure prints an error mentioning `REMOTE_IP` and returns 1.
  - `sync_repo() -> 0` — tar-pipes `$REPO_ROOT` to `$REMOTE_DIR` over SSH.
  - `remote_dispatch <cmd> [args...] -> ssh exit status` — re-runs `dev.sh` on the remote with `REMOTE_EXEC=1`.
- Produces env passed to the remote shell: `REMOTE_EXEC=1`, `REMOTE_IP`, `REMOTE_BIND_IP`, `PUBLIC_HOST`, `GATEWAY_URL=http://localhost:180`.
- `REMOTE_EXEC=1` with `REMOTE_BIND_IP` non-empty exports `BIND_IP=$REMOTE_BIND_IP`.

- [ ] **Step 1: Add stubs and environment isolation to `tests/test_dev.sh`**

At the top, replace the existing docker stub with this version (the two added
branches make image IDs and `BIND_IP` observable), then add the new stubs:

```bash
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

export FAKE_SSH_LOG="$TMP/ssh.log"
export FAKE_TAR_LOG="$TMP/tar.log"
export FAKE_PYTHON_ENV_LOG="$TMP/py.log"
export ENV_FILE="$TMP/env"
: > "$ENV_FILE"
unset REMOTE_HOST REMOTE_EXEC REMOTE_DIR REMOTE_IP REMOTE_BIND_IP MCP_URL PUBLIC_HOST BIND_IP
unset FAKE_IMAGE_ID FAKE_SSH_STDOUT FAKE_SSH_FAIL
```

- [ ] **Step 2: Write the failing tests**

Add these tests to `tests/test_dev.sh`:

```bash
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
```

Add all new test calls next to the existing ones at the bottom.

- [ ] **Step 3: Run tests to verify they fail**

Run: `./tests/test_dev.sh`
Expected: all new remote tests FAIL (no dispatch/sync/quotes; `BIND_IP` never exported; URLs still `localhost`).

- [ ] **Step 4: Implement config defaults, `BIND_IP`, and `PUBLIC_HOST`**

In `scripts/dev.sh`, keep `REPO_ROOT`/`cd`/`source lib.sh` then immediately call `load_env`. Replace the current `IMAGES=(...)`, `GATEWAY_URL`, and `UP_TIMEOUT` block (lines 13–21) with:

```bash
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
```

- [ ] **Step 5: Add the three remote helpers**

Place these after `images_missing` (or before `up`):

```bash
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
    --exclude=.git --exclude=.venv --exclude=__pycache__ \
    --exclude=.pytest_cache --exclude=eval/results \
    --exclude=docker-compose.override.yml \
    -czf - . |
    ssh "$REMOTE_HOST" "mkdir -p $(printf %q "$REMOTE_DIR") && tar -C $(printf %q "$REMOTE_DIR") -xzf -"
}

remote_dispatch() {
  local cmd="$1"; shift
  local cmdline arg
  cmdline="cd $(printf %q "$REMOTE_DIR") && REMOTE_EXEC=1 REMOTE_IP=$(printf %q "$REMOTE_IP") REMOTE_BIND_IP=$(printf %q "$REMOTE_BIND_IP") PUBLIC_HOST=$(printf %q "$REMOTE_IP") GATEWAY_URL=http://localhost:180 ./scripts/dev.sh $(printf %q "$cmd")"
  for arg in "$@"; do
    cmdline+=" $(printf %q "$arg")"
  done
  ssh "$REMOTE_HOST" "$cmdline"
}
```

- [ ] **Step 6: Dispatch after argument parsing**

After `shift`, before the existing `case "$cmd"`:

```bash
if [ -n "$REMOTE_HOST" ] && [ "$REMOTE_EXEC" != "1" ]; then
  REMOTE_IP="$(resolve_remote_ip)"
  if [ "$cmd" = "eval" ]; then
    export REMOTE_HOST REMOTE_DIR REMOTE_IP
  fi
  if [ "$cmd" != "eval" ]; then
    sync_repo
    REMOTE_BIND_IP="${REMOTE_BIND_IP:-$REMOTE_IP}"
    remote_dispatch "$cmd" "$@"
    exit $?
  fi
fi
```

The eval branch only resolves/exports here; Task 5 adds `MCP_URL`. Everything else is dispatched and the script exits, so no local `${cmd}` case runs.

- [ ] **Step 7: Print URLs through `PUBLIC_HOST`**

Replace the `cat <<EOF` block in `up()`:

```bash
  cat <<EOF
Stack is up:
  App        http://$PUBLIC_HOST:180
  Grafana    http://$PUBLIC_HOST:3100
  Jaeger     http://$PUBLIC_HOST:16786
  Consul     http://$PUBLIC_HOST:8600
  Prometheus http://$PUBLIC_HOST:9190
  MCP        http://$PUBLIC_HOST:8865/mcp
EOF
```

Add one line to `usage()`:

```
Set REMOTE_HOST in .env (or the environment) to run the stack on another host.
```

- [ ] **Step 8: Run tests to verify they pass**

Run: `./tests/test_dev.sh`
Expected: all tests pass.

- [ ] **Step 9: Commit**

```bash
git add scripts/dev.sh tests/test_dev.sh
git commit -m "Dispatch dev.sh over SSH to a remote compose host"
```

---

### Task 4: Ship changed images before remote `up`/`reset`

**Files:**
- Modify: `scripts/dev.sh`
- Test: `tests/test_dev.sh`

**Interfaces:**
- Consumes: `IMAGES`, `images_missing`, `REMOTE_HOST`, `remote_dispatch` (Task 3).
- Produces: `ensure_remote_images() -> 0` — builds locally if missing, compares each `docker image inspect -f '{{.Id}}'` locally vs over SSH (SSH failure/empty = mismatch), and if any differ runs `docker save <changed...> | gzip -1 | ssh "$REMOTE_HOST" 'gunzip | docker load'`.

- [ ] **Step 1: Write the failing tests**

```bash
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
```

Add the three calls at the bottom.

- [ ] **Step 2: Run tests to verify they fail**

Run: `./tests/test_dev.sh`
Expected: the three new tests FAIL — no `docker save` is produced.

- [ ] **Step 3: Implement `ensure_remote_images`**

Add after `sync_repo`:

```bash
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
```

- [ ] **Step 4: Call it for `up` and `reset`**

In the dispatch block from Task 3, insert this `case` between the existing `sync_repo` and `REMOTE_BIND_IP` lines in the non-eval branch:

```bash
    case "$cmd" in
      up|reset) ensure_remote_images ;;
    esac
```

- [ ] **Step 5: Run tests to verify they pass**

Run: `./tests/test_dev.sh`
Expected: all tests pass.

- [ ] **Step 6: Commit**

```bash
git add scripts/dev.sh tests/test_dev.sh
git commit -m "Ship changed dev images to the remote compose host"
```

---

### Task 5: Local eval against the remote stack

**Files:**
- Modify: `scripts/dev.sh`
- Test: `tests/test_dev.sh` (uses the `python3` stub from Task 3)

**Interfaces:**
- Consumes: `resolve_remote_ip` (Task 3), `FAKE_PYTHON_ENV_LOG` stub.
- Produces: `dev.sh eval` with `REMOTE_HOST` set exports `REMOTE_HOST`, `REMOTE_DIR`, `REMOTE_IP`, and `MCP_URL` (default `http://$REMOTE_IP:8865/mcp`, explicit `MCP_URL` wins). It performs no sync and no SSH itself.

- [ ] **Step 1: Write the failing test**

```bash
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
```

Add both calls at the bottom.

- [ ] **Step 2: Run tests to verify they fail**

Run: `./tests/test_dev.sh`
Expected: both new tests FAIL — `MCP_URL` is empty.

- [ ] **Step 3: Add `MCP_URL` to the eval branch**

In the dispatch block's eval branch (Task 3, Step 6), after the exports:

```bash
    MCP_URL="${MCP_URL:-http://$REMOTE_IP:8865/mcp}"
    export MCP_URL
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `./tests/test_dev.sh`
Expected: all tests pass.

- [ ] **Step 5: Commit**

```bash
git add scripts/dev.sh tests/test_dev.sh
git commit -m "Point local eval at the remote MCP server"
```

---

### Task 6: Dispatch `inject-chaos.sh` over SSH

**Files:**
- Modify: `scripts/inject-chaos.sh`
- Test: `tests/test_dev.sh`

**Interfaces:**
- Consumes: `load_env` (Task 1), `REMOTE_HOST`, `REMOTE_DIR`, `REMOTE_EXEC`.
- Produces: with `REMOTE_HOST` set and `REMOTE_EXEC != 1`, the script re-execs itself on the remote (`REMOTE_EXEC=1 ./scripts/inject-chaos.sh <args>`), passing arguments with `printf %q`. `--list` always runs locally.

- [ ] **Step 1: Write the failing tests**

```bash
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
```

Add the three calls at the bottom.

- [ ] **Step 2: Run tests to verify they fail**

Run: `./tests/test_dev.sh`
Expected: `test_inject_chaos_dispatches_remote` FAILS (docker exec runs locally). The other two may already pass.

- [ ] **Step 3: Implement the guard**

In `scripts/inject-chaos.sh`, replace the `SCENARIOS_FILE` setup with:

```bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
load_env

SCENARIOS_FILE="${SCENARIOS_FILE:-$REPO_ROOT/scenarios/scenarios.yaml}"
REMOTE_HOST="${REMOTE_HOST:-}"
REMOTE_EXEC="${REMOTE_EXEC:-0}"
REMOTE_DIR="${REMOTE_DIR:-$REPO_ROOT}"
```

After the `--list` block and its `exit 0`, add:

```bash
if [ -n "$REMOTE_HOST" ] && [ "$REMOTE_EXEC" != "1" ]; then
  remote_args=""
  for arg in "$@"; do
    remote_args+=" $(printf %q "$arg")"
  done
  ssh "$REMOTE_HOST" "cd $(printf %q "$REMOTE_DIR") && REMOTE_EXEC=1 ./scripts/inject-chaos.sh$remote_args"
  exit $?
fi
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `./tests/test_dev.sh`
Expected: all tests pass.

- [ ] **Step 5: Commit**

```bash
git add scripts/inject-chaos.sh tests/test_dev.sh
git commit -m "Dispatch chaos injection to the remote runtime host"
```

---

### Task 7: `MCP_URL` support in the eval harness

**Files:**
- Modify: `scripts/run_eval.py`
- Test: `tests/test_run_eval.py`

**Interfaces:**
- Produces: `resolve_mcp_config(mcp_url: str) -> Path` — returns `MCP_CONFIG_PATH` when `mcp_url` is falsy; otherwise writes a temporary `{"mcpServers": {"ops-toolkit": {"type": "http", "url": mcp_url}}}` file and returns its path.
- `run_agent(..., mcp_config=None)`, `run_judge(..., mcp_config=None)`, and `run_scenario(scenario, results_dir, mcp_config=None)` thread that path to `claude --mcp-config`. The agent defaults to the committed config when `mcp_config` is `None`; the judge adds the flag only when `mcp_config` is not `None`, so local (unconfigured) judge behaviour is unchanged.
- `main()` reads `MCP_URL` from the environment, resolves a custom config only when it is set, and cleans up the temporary file at the end.

- [ ] **Step 1: Write the failing tests**

Append to `tests/test_run_eval.py`:

```python
def test_resolve_mcp_config_defaults_to_committed_file():
    assert run_eval.resolve_mcp_config("") == run_eval.MCP_CONFIG_PATH


def test_resolve_mcp_config_writes_custom_url():
    path = run_eval.resolve_mcp_config("http://100.64.0.5:8865/mcp")
    try:
        cfg = json.loads(path.read_text())
        server = cfg["mcpServers"]["ops-toolkit"]
        assert server["type"] == "http"
        assert server["url"] == "http://100.64.0.5:8865/mcp"
    finally:
        path.unlink()


def test_run_agent_passes_mcp_config(monkeypatch):
    seen = {}

    class _Proc:
        stdout = ""
        stderr = ""
        returncode = 0

    def fake_isolated(argv, timeout_s):
        seen["argv"] = argv
        return _Proc()

    monkeypatch.setattr(run_eval, "_run_claude_isolated", fake_isolated)
    run_eval.run_agent("symptom", mcp_config=run_eval.MCP_CONFIG_PATH)
    argv = seen["argv"]
    assert argv[argv.index("--mcp-config") + 1] == str(run_eval.MCP_CONFIG_PATH)
```

- [ ] **Step 2: Run test to verify it fails**

Run: `python3 -m pytest tests/test_run_eval.py -v`
Expected: FAIL — `resolve_mcp_config` and the `mcp_config` keyword do not exist.

- [ ] **Step 3: Implement `resolve_mcp_config`**

Add after `MCP_CONFIG_PATH` near the top:

```python
def resolve_mcp_config(mcp_url):
    """Return the MCP config path to hand `claude`. When mcp_url is set,
    write a temporary config pointing at it; otherwise use the committed
    localhost config unchanged."""
    if not mcp_url:
        return MCP_CONFIG_PATH
    fd, name = tempfile.mkstemp(prefix="mcp-config-", suffix=".json")
    with os.fdopen(fd, "w") as f:
        json.dump({"mcpServers": {"ops-toolkit": {"type": "http", "url": mcp_url}}}, f)
    return Path(name)
```

- [ ] **Step 4: Thread the config through agent, judge, and scenario**

- `run_agent(symptom, timeout_s=AGENT_TIMEOUT_S, mcp_config=None)` — set `config = mcp_config or MCP_CONFIG_PATH` and use `str(config)` in the `--mcp-config` argument.
- `run_judge(agent_result, ground_truth, timeout_s=JUDGE_TIMEOUT_S, mcp_config=None)` — when `mcp_config` is not `None`, add `"--mcp-config", str(mcp_config)` immediately after `"--strict-mcp-config"` in its argv. When it is `None`, leave the argv exactly as it is today.
- `run_scenario(scenario, results_dir, mcp_config=None)` — pass `mcp_config` to `run_agent(...)` and `run_judge(...)`.

- [ ] **Step 5: Resolve from `MCP_URL` in `main()`**

After parsing args:

```python
    mcp_url = os.environ.get("MCP_URL", "")
    mcp_config = resolve_mcp_config(mcp_url) if mcp_url else None
```

Use `run_scenario(scenario, results_dir, mcp_config)` in the loop, and after `write_summary(results_dir)`:

```python
    if mcp_config is not None:
        mcp_config.unlink(missing_ok=True)
```

- [ ] **Step 6: Run tests to verify they pass**

Run: `python3 -m pytest tests/test_run_eval.py -v`
Expected: all tests pass.

- [ ] **Step 7: Commit**

```bash
git add scripts/run_eval.py tests/test_run_eval.py
git commit -m "Let the eval harness target an explicit MCP URL"
```

---

### Task 8: Document remote runtime

**Files:**
- Modify: `README.md`

- [ ] **Step 1: Add the remote section**

Insert after the Quick start URL table:

````markdown
## Running the stack on another host

By default everything runs on this machine. To keep editing and evaluating
here while the Compose stack runs on another host, put the connection values
in `.env` (gitignored; shell environment variables take precedence):

```dotenv
REMOTE_HOST=vps-oracle2                            # SSH alias or host
REMOTE_DIR=/home/ubuntu/jerome/lab-environment     # stable path on the remote
REMOTE_IP=                                         # browser/eval address; auto-detected from tailscale
REMOTE_BIND_IP=                                    # published-port address; defaults to REMOTE_IP
```

The same commands work unchanged:

```bash
./scripts/dev.sh up
```

`up` and `reset` tar the working tree (uncommitted changes included) to
`REMOTE_DIR`, ship any changed `ops-lab/*:dev` images, and run the stack over
SSH. `down`, `logs`, and `status` are dispatched the same way. Published ports
bind to `REMOTE_IP` (tailnet only) unless `REMOTE_BIND_IP` is set;
`REMOTE_BIND_IP=0.0.0.0` exposes them publicly. The remote host needs only
Docker, `tar`, and SSH — no JDK, Maven, or rsync.

`eval` stays local: it uses the local `claude` CLI, writes results here, points
the MCP client at `http://$REMOTE_IP:8865/mcp` (override with `MCP_URL`), and
dispatches chaos injection over SSH.

Old `:dev` images on the remote are not pruned automatically, and the remote
checkout is not pruned either. To start clean:

```bash
ssh <host> 'rm -rf <REMOTE_DIR>'
```
````

- [ ] **Step 2: Update the tests description**

Change the `./tests/test_dev.sh` comment line to mention remote dispatch:

```markdown
./tests/test_dev.sh                        # dev.sh + remote dispatch (stubbed docker/curl/ssh/tar)
```

- [ ] **Step 3: Verify the docs render and tests still pass**

Run: `./tests/test_dev.sh && ./tests/test_config.sh && python3 -m pytest tests/test_run_eval.py -q`
Expected: all pass.

- [ ] **Step 4: Commit**

```bash
git add README.md
git commit -m "Document the remote compose runtime"
```
