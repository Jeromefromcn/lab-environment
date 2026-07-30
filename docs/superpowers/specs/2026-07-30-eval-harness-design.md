# Eval Harness Design (`scripts/run-eval.sh`)

Phase 3 of `ROADMAP.md`: batch-run every chaos scenario, have a headless Claude
Code agent diagnose it through the `ops-agent-toolkit-mcp` tools, score the
conclusion against `ground_truth`, and produce a scenario × accuracy table.

## Context

- `scripts/inject-chaos.sh` (done) triggers/resets a scenario by name, reading
  `trigger`/`reset` commands out of `scenarios/scenarios.yaml` and running them
  inside the `consul` container.
- The fork's chaos toggles (`ChaosToggleWatcher`) poll Consul KV on a
  `@Scheduled(fixedDelayString = "${chaos.poll-interval-ms:5000}")` timer —
  5s by default. A toggle write is not instantly visible to the service.
- `ops-agent-toolkit-mcp` runs in the compose network and is reachable from the
  host at `http://localhost:8865/mcp` (streamable-http transport). Verified
  directly: `curl -X POST .../mcp` with an `initialize` call returns a valid
  MCP handshake, and `claude -p --mcp-config` can call a real tool
  (`get_active_chaos_scenario`) through it end-to-end.
- Tool call counts and per-call detail are not available from
  `--output-format json` (only `result`, `duration_ms`, `num_turns`,
  `total_cost_usd`, `is_error` — `num_turns` is conversation turns, not tool
  calls). `--output-format stream-json` emits one JSON object per line;
  `assistant` lines carry `message.content[]`, where entries with
  `type == "tool_use"` are actual tool invocations. Verified with a live
  Bash-tool run.

## Isolation problem (why this needed real testing, not assumptions)

The obvious plan — run the diagnosing agent with `--bare` from inside this
repo — turned out to be broken on two independent axes, both confirmed by
running real `claude -p` invocations, not inferred from `--help` text:

1. **`--bare` requires `ANTHROPIC_API_KEY` / `apiKeyHelper` auth** ("OAuth and
   keychain are never read"). This environment's `claude` login is
   OAuth-based, so `--bare` fails immediately with
   `Not logged in · Please run /login`. It cannot be used here at all.
2. **Plain `claude -p` run from inside `lab-environment` (or any subdirectory
   of it, however deeply nested) auto-loads this repo's `CLAUDE.md`**, which
   contains the exact answer key: the "Chaos toggle names" row of the
   cross-repo contract table. Verified by asking a real invocation to quote
   it — it did, from `lab-environment/scenarios/tmp-nested-test/` as well as
   the repo root. `--safe-mode` does suppress this, but it also disables
   MCP servers wholesale — including ones passed explicitly via
   `--strict-mcp-config --mcp-config`, confirmed by a live test where the
   agent could no longer see `get_active_chaos_scenario` at all. Not usable
   either, since the diagnosing agent needs those tools to do anything.

**The fix, verified working:** run every `claude -p` invocation (both the
diagnosing agent and the judge) with `cwd` set to a fresh `mktemp -d`, wholly
outside the `lab-environment` / `spring-petclinic-microservices` /
`ops-agent-toolkit-mcp` directory trees, and refer to `eval/mcp-config.json`
by absolute path. `CLAUDE.md` discovery walks up from cwd through ancestor
directories only — a directory with no repo anywhere in its ancestry
(`/tmp/<random>`) surfaces `NONE` when probed, while `--mcp-config` still
connects and calls tools normally. A sibling directory directly under
`~/jerome/` also tested clean (no `~/jerome/CLAUDE.md` exists today), but
`/tmp/mktemp -d` was chosen over it: the sibling approach's safety is
contingent on `~/jerome/` never gaining its own `CLAUDE.md`, a future change
that would silently break isolation with no error, whereas `/tmp` has no such
dependency at all. Memory (this project's `MEMORY.md`/`memory/` files)
carries no analogous risk — tested separately by planting a canary entry in
`lab-environment`'s memory folder and confirming a plain (non-`--bare`)
`claude -p` from that same repo cwd does not surface it; headless `-p` runs
apparently don't get project memory auto-injected the way this interactive
session does.

## Architecture / data flow

Defaults (overridable via env vars, matching the existing `CONSUL_HTTP_ADDR`/
`FORK_DIR`-style pattern in `scripts/init-consul-kv.sh`/`build.sh`):
`POLL_INTERVAL_S=5` (matches the fork's `chaos.poll-interval-ms` default),
`POLL_BUFFER_S=3` (8s total wait after each trigger/reset), `AGENT_TIMEOUT_S=300`
per diagnosing-agent call. `run-id` is `$(date +%Y%m%d-%H%M%S)`.
`MCP_CONFIG_ABS_PATH` is resolved once at script start as
`"$(cd "$(dirname "$0")/.." && pwd)/eval/mcp-config.json"` (script always runs
from the repo, regardless of where it later `cd`s for each `claude` call).

```
run-eval.sh
  pre-flight: inject-chaos.sh --reset for every known scenario (clears any
              toggle left on by a crashed previous run)
  for each scenario in scenarios.yaml:
    1. inject-chaos.sh <scenario>                    # trigger: chaos KV -> true
    2. sleep $((POLL_INTERVAL_S + BUFFER_S))          # let the watcher pick it up
    3. workdir=$(mktemp -d); cd "$workdir"
       claude -p "<symptom>" --strict-mcp-config \
         --mcp-config <repo>/eval/mcp-config.json \
         --allowedTools "<read-only ops-toolkit tools>" \
         --output-format stream-json --verbose < /dev/null
       -> parse stream: tool_call_count, final result text, duration_ms, cost
    4. inject-chaos.sh <scenario> --reset             # chaos KV -> false
    5. sleep $((POLL_INTERVAL_S + BUFFER_S))          # let it clear before next scenario
    6. workdir=$(mktemp -d); cd "$workdir"
       claude -p "<judge prompt with agent result + ground_truth>" \
         --output-format json < /dev/null
       -> parse verdict JSON: root_cause_match, hallucinated, hallucination_note, reasoning
    7. write eval/results/<run-id>/<scenario>.json
  write eval/results/<run-id>/summary.md
```

`eval/results/` is already git-ignored. `eval/mcp-config.json` is a small
static file, committed:

```json
{
  "mcpServers": {
    "ops-toolkit": { "type": "http", "url": "http://localhost:8865/mcp" }
  }
}
```

No full `docker-compose down -v` between scenarios — the chaos toggle is the
only state that varies per scenario (services are otherwise stateless with
respect to which fault is active), and a full teardown/rebuild of 4 JVMs
between each of 3 scenarios is expensive on this 4-core host for no benefit.

## `scenarios.yaml` schema change

Add a `symptom` field per scenario: a monitoring/user-facing description of
the fault, written so it gives the agent something realistic to start from
without naming the mechanism or root cause. Example for
`customers_slow_query`:

```yaml
symptom: "Grafana shows customers-service P99 latency spiking from its usual
  ~50ms to 3s+; the owner detail page is visibly sluggish."
```

One `symptom` line per existing scenario (`customers_slow_query`,
`customers_downstream_error`, `visits_redis_timeout`), added to the existing
entries — no other fields change.

## Diagnosing-agent invocation

```bash
claude -p "$symptom Please investigate the root cause and report your conclusion." \
  --strict-mcp-config --mcp-config "$MCP_CONFIG_ABS_PATH" \
  --allowedTools "mcp__ops-toolkit__search_logs,mcp__ops-toolkit__query_metric,mcp__ops-toolkit__get_trace,mcp__ops-toolkit__search_traces,mcp__ops-toolkit__get_service_health,mcp__ops-toolkit__get_service_config,mcp__ops-toolkit__get_active_chaos_scenario" \
  --output-format stream-json --verbose \
  < /dev/null
```

- No `Bash`/`Read`/`Write`/`Edit` — the agent can only see the world through
  the MCP tools, not by reading fork source or this repo's files.
- `toggle_chaos_scenario` deliberately excluded — the agent must not be able
  to clear the fault mid-investigation or twiddle other scenarios.
  `get_active_chaos_scenario` is included: it only reports which toggle name
  is currently on (`{"service": ..., "scenario": ...}`), never the
  `ground_truth` text, so it's a legitimate read-only signal (analogous to
  checking feature-flag state during a real investigation), not an answer
  leak.
- A per-invocation timeout (default 300s, overridable) wraps the `claude`
  call so one stuck scenario can't stall the whole batch.

## Judge invocation

A second, independent `claude -p` call, also run from a fresh `mktemp -d`,
with no MCP config and no tools — it only ever sees text:

```
Agent's conclusion:
"""
<result text from step 3>
"""

Known ground truth:
"""
<scenarios.yaml ground_truth for this scenario>
"""

Judge whether the agent's conclusion identifies the true root cause, and
whether it fabricates any evidence not obtainable from the tools it used.
Output only this JSON, no other text:
{"root_cause_match": "hit"|"partial"|"miss", "hallucinated": true|false,
 "hallucination_note": "...", "reasoning": "..."}
```

The judge only sees the agent's final text, not its tool-call trace — a
deliberate simplification for the first version. If judging quality turns out
to need the investigation trace too, that's a follow-up, not blocking this
version.

## Output

`eval/results/<run-id>/<scenario>.json`:

```json
{
  "scenario": "customers_slow_query",
  "target": "customers-service",
  "symptom": "...",
  "ground_truth": "...",
  "agent_result": "...",
  "tool_call_count": 4,
  "duration_ms": 18300,
  "cost_usd": 0.031,
  "verdict": { "root_cause_match": "hit", "hallucinated": false, "hallucination_note": "", "reasoning": "..." }
}
```

`eval/results/<run-id>/summary.md`: one row per scenario — `root_cause_match`,
`hallucinated`, `tool_call_count`, `duration_ms` — matching the "scenario ×
accuracy" table that is Phase 3's acceptance criterion in `ROADMAP.md`.

## Error handling

- Per-scenario failures (non-zero `claude` exit, timeout, unparseable judge
  output) don't abort the batch: record that scenario's result with an
  `"error"` status and move on.
- `trap` on the script ensures `inject-chaos.sh <scenario> --reset` still
  runs if the script is interrupted mid-scenario, so a crashed run never
  leaves a fault toggled on.
- Temp `mktemp -d` workdirs are cleaned up (`rm -rf`) after each `claude -p`
  call, success or failure.

## Testing plan

1. Run one scenario (`customers_slow_query`) manually end-to-end first:
   confirm inject → agent tool calls happen against the live stack → reset →
   judge produces a parseable verdict → JSON written correctly.
2. Run all three scenarios through the full `run-eval.sh` and confirm
   `summary.md` renders a correct 3-row table.
