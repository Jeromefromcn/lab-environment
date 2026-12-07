# Remote Compose Runtime — Design

Date: 2026-12-07
Status: implemented

## Intent

Let the developer keep editing code on `vps-oracle` while the Compose stack runs
on `vps-oracle2`, selected by configuration. With no configuration the stack
runs locally exactly as it does today. The same `scripts/dev.sh` entry point
works in both modes.

## Why

`vps-oracle` is a 4-core host running ~20 unrelated containers and several other
projects (load average ~10, 18 GiB of 23 GiB RAM used). `vps-oracle2` is idle
(2 cores, 11 GiB RAM, 168 GiB free). Moving the lab's 14 containers there frees
the development host without changing how the lab is edited or evaluated.

## Facts that shape the design

- Both hosts are `aarch64`. Images built locally (`ops-lab/*:dev`) are already
  `linux/arm64`, so they can be loaded into oracle2's Docker without emulation
  or rebuild.
- Compose bind mounts (`./observability/...`) are resolved on the Docker daemon
  host. The lab repo — compose file, observability configs, scenarios, scripts —
  must exist on oracle2 at a stable path.
- Several scripts assume they run on the runtime host:
  `init-consul-kv.sh` (via `inject-chaos.sh`) uses `docker compose exec`,
  `staged-up.sh`/`lib.sh` use `compose exec` for health, `dev.sh` curls
  `localhost:180`. Remote mode therefore means "run these scripts on oracle2",
  not "run them locally against a remote Docker daemon".
- oracle2 has Docker and `tar`, but no JDK, Maven, or rsync. Keeping builds
  local avoids installing any of them.
- `build.sh` already requires clean git trees in the fork and MCP repos; that
  behaviour is unchanged.
- Published ports currently bind `0.0.0.0`. On a public VPS, Grafana (anonymous
  Admin), Consul (dev mode, no auth), and the MCP server would be exposed.
  oracle2's other services bind only to its tailscale address.
- `eval/mcp-config.json` hardcodes `http://localhost:8865/mcp`;
  `run_eval.py` shells out to `inject-chaos.sh` and to the local `claude` CLI.

## Approaches considered

### A. Local native build, ship images, tar-sync the lab repo, execute remotely (chosen)

Build on `vps-oracle` as today (native arm64). Compare local and remote image
IDs; ship only differing `:dev` images with `docker save | gzip | ssh docker
load`. Tar-sync the lab working tree to oracle2. Run `dev.sh`'s local branch on
oracle2 over SSH (`REMOTE_EXEC=1`).

- Pro: no new tooling on oracle2; native arch on both ends; uncommitted changes
  testable; local mode untouched.
- Con: ships ~1–1.5 GiB compressed per changed image set over tailscale; no
  registry/delta transfer.

### B. Sync all three repos and build on oracle2

- Pro: no image transfer.
- Con: needs JDK 17 + Maven downloads on oracle2; 2-core build estimated
  15–30 min and likely memory-tight; makes every code change a rebuild.
- Rejected.

### C. `DOCKER_HOST=ssh://vps-oracle2` / Docker context

Compose would talk to the remote daemon while the shell, bind-mount paths, and
`localhost` curls stay local.

- Con: bind mounts resolve remotely and fail unless the repo is synced anyway;
  `inject-chaos.sh`, `init-consul-kv.sh`, `wait_ready`, `wait_for_gateway` all
  break because their `docker`/`curl` commands run locally. Split-brain state.
- Rejected.

### Sync mechanism: tar over SSH (chosen) vs git push/pull

Tar preserves uncommitted work and needs no commits before trying a change.
Git is cleaner but forces a commit/push round trip per iteration. Chosen: tar.

## Design

### Configuration

Read from the environment, with `.env` as a fallback (shell env wins, matching
Compose's own precedence). `.env` is already gitignored.

```dotenv
# Empty or unset = run locally (current behaviour, default).
REMOTE_HOST=            # SSH alias or host, e.g. vps-oracle2
REMOTE_DIR=/home/ubuntu/jerome/lab-environment   # stable path on the remote
REMOTE_IP=              # address used for browser/eval URLs; auto-detected if unset
REMOTE_BIND_IP=         # host address for published ports; defaults to REMOTE_IP
```

- `REMOTE_IP` resolution: if unset and `REMOTE_HOST` is set, `dev.sh` runs
  `ssh "$REMOTE_HOST" 'tailscale ip -4 | head -1'`. If that fails, the run
  aborts with an instruction to set `REMOTE_IP`, rather than silently binding
  publicly.
- `REMOTE_BIND_IP` defaults to `REMOTE_IP`, so remote ports listen only on the
  tailnet. `REMOTE_BIND_IP=0.0.0.0` opts into public exposure.
- Local mode never needs any of these; `.env` may be absent entirely.

`scripts/lib.sh` gains `load_env`: parse `KEY=VALUE` lines from
`$REPO_ROOT/.env`, skip blank/comment lines, and export each key only if it is
not already set. It does not `source` the file (no shell execution, no
overriding explicit shell env).

### `dev.sh` dispatch

After `load_env` and arg parsing:

```
if REMOTE_HOST is non-empty and REMOTE_EXEC != 1:
    case eval -> run local eval path (hybrid; see below)
    otherwise -> sync repo, then:
        up/reset: ensure remote images first
        ssh "$REMOTE_HOST" "cd '$REMOTE_DIR' && REMOTE_EXEC=1 \
            REMOTE_IP='$REMOTE_IP' REMOTE_BIND_IP='$REMOTE_BIND_IP' \
            PUBLIC_HOST='$REMOTE_IP' \
            GATEWAY_URL=http://<bound-address>:180 \
            CONSUL_HTTP_ADDR=http://<bound-address>:8600 \
            ./scripts/dev.sh <cmd> <args...>"
```

- `REMOTE_EXEC=1` disables dispatch inside the remote invocation, so it takes
  the existing local code path. No recursion.
- `up` on the remote host runs the existing `images_missing` check (images were
  shipped, so it is a no-op), then `staged-up.sh`, `wait_for_gateway`, and the
  URL block.
- URL output uses `PUBLIC_HOST` (default `localhost`), so remote runs print
  `http://<REMOTE_IP>:180`, etc.
- Health checks (`wait_for_gateway`) and `init-consul-kv.sh` target the address
  the ports actually bind to: `REMOTE_BIND_IP`, or `REMOTE_IP` when that is
  `0.0.0.0`. A port published only on the tailnet address is not reachable via
  `localhost` on the runtime host.

### Repo sync

Before any remote-dispatched command:

```
tar -C "$REPO_ROOT" \
    --exclude=.git --exclude=.claude --exclude=.venv --exclude=__pycache__ \
    --exclude=.pytest_cache --exclude=eval/results \
    --exclude=docker-compose.override.yml \
    -czf - . |
  ssh "$REMOTE_HOST" "mkdir -p '$REMOTE_DIR' && tar -C '$REMOTE_DIR' -xzf -"
```

- `.env` is included when present so `DATA_DB_PASSWORD` and the `REMOTE_*`
  values are available remotely (inner runs ignore `REMOTE_HOST` via
  `REMOTE_EXEC=1`).
- The local `docker-compose.override.yml` is excluded: remote port binding is
  handled by `BIND_IP` (below), not by a synced override.
- `.claude/` is excluded: it holds only local worktrees and session state, and
  syncing one would copy a duplicate tree to the remote host.
- Extraction is in place and does not delete removed files. Stale files left on
  the remote are harmless for the stack; the README notes how to clean a remote
  checkout (`ssh <host> 'rm -rf <REMOTE_DIR>'`).
- Sync is skipped for `eval` (see below); `down`/`logs`/`status` sync too, so a
  never-synced remote still has the compose files needed to run them.

### Image shipping

`ensure_remote_images` runs for `up` and `reset`:

1. If any of the five `:dev` images is missing locally, run `build.sh` (existing
   behaviour).
2. For each image, compare `docker image inspect -f '{{.Id}}'` locally with the
   same command over SSH (missing → mismatch).
3. If any differ, `docker save <changed...> | gzip -1 | ssh "$REMOTE_HOST"
   'gunzip | docker load'`.
4. Remote `up` then recreates containers whose image ID changed, because
   `docker compose up -d` detects the new image.

Only the mutable `:dev` tags are shipped; commit tags stay local. Old remote
images are not pruned automatically (noted in README).

### Port binding

All published ports in `docker-compose.yml` change from `"8600:8500"` to
`"${BIND_IP:-0.0.0.0}:8600:8500"` (same pattern for the other five).

- Local default (`BIND_IP` unset) is unchanged: `0.0.0.0`.
- Remote inner `dev.sh` exports `BIND_IP=${REMOTE_BIND_IP:-$REMOTE_IP}` before
  invoking Compose, so remote ports bind to the tailscale address by default.
- No override file is used, avoiding Compose's list-append behaviour for
  `ports`, which would leave the original public bindings in place.

### Evaluation stays local (hybrid)

`dev.sh eval` does not SSH the harness. It runs `run-eval.sh` locally with:

- `MCP_URL=${MCP_URL:-http://$REMOTE_IP:8865/mcp}` when `REMOTE_HOST` is set
  (otherwise unset), so the local `claude` CLI reaches oracle2's MCP server
  over the tailnet.
- `REMOTE_HOST` and `REMOTE_DIR` exported, so chaos injection is dispatched
  remotely.

`scripts/inject-chaos.sh` gains the same dispatch guard: if `REMOTE_HOST` is
set and `REMOTE_EXEC != 1`, re-execute itself over SSH on the runtime host
(arguments passed with `printf %q`). The inner run keeps using
`docker compose exec -T consul ...`, which is correct there. `--list` may run
either way; it reads the synced scenarios file.

`scripts/run_eval.py` gains `MCP_URL` support: when set, it writes a temporary
MCP config JSON with that URL and passes it to both the agent and the judge;
when unset, it uses the committed `eval/mcp-config.json` unchanged.

Consequences:

- `claude` authentication, model access, and `eval/results/` stay on the
  development host.
- The only remote requirements for eval are: stack running, Consul reachable via
  `docker compose exec` over SSH, and MCP published on the tailnet address.
- `eval/mcp-config.json` remains the default for local mode.

## Non-goals

- Building images on the remote host.
- A container registry, image-delta transfer, or CI.
- Multi-remote or per-command host selection beyond one `REMOTE_HOST`.
- Running the eval harness (or `claude`) on the remote host.
- Changes to the k3s path (`push-to-k3s.sh`, `docker-gitops`).
- Automatic remote cleanup/pruning.
- Bidirectional sync (remote changes are overwritten by the next sync).

## Anti-goals

- Any change to default (unconfigured) local behaviour.
- Requiring JDK/Maven/rsync on the remote host.
- Exposing Grafana, Consul, or MCP on the public interface by default.
- Adding new middleware to the stack.

## Parts of the how left to the builder

- Exact function names and placement (`lib.sh` helpers vs `dev.sh` locals).
- gzip level and whether to stream per image or as one archive.
- Precise stderr/echo wording.
- Whether `REMOTE_IP` auto-detection also tries `hostname -I` as a fallback
  before erroring.

## Test plan

- `tests/test_dev.sh` (stub `docker`, `curl`, `ssh`, `tar` on PATH):
  - No `REMOTE_HOST` → no SSH/tar calls; current assertions unchanged.
  - `REMOTE_HOST` set → `up` syncs via tar/ssh, ships images, and invokes
    `ssh ... REMOTE_EXEC=1 ... dev.sh up`; local `docker compose up` is not
    called.
  - `REMOTE_EXEC=1` with `REMOTE_HOST` set → runs locally, no SSH (recursion
    guard).
  - `eval` with `REMOTE_HOST` set → does not SSH the harness and exports
    `MCP_URL` pointing at `REMOTE_IP`.
  - `.env` fallback: a `.env` providing `REMOTE_HOST` triggers remote mode;
    an explicit shell value wins.
- `tests/test_config.sh`: every published port uses `${BIND_IP:-0.0.0.0}` and
  there are no bare host port mappings left.
- `tests/test_run_eval.py`: `MCP_URL` produces a config whose `url` matches;
  unset uses the committed file.
