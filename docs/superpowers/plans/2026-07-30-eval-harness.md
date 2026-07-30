# Eval Harness (`scripts/run-eval.sh`) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build `scripts/run-eval.sh`, which batch-runs every chaos scenario in
`scenarios/scenarios.yaml`, has a headless Claude Code agent diagnose each one
through the `ops-agent-toolkit-mcp` tools, judges the conclusion against
`ground_truth`, and writes a scenario × accuracy summary — Phase 3 of
`ROADMAP.md`.

**Architecture:** A thin `scripts/run-eval.sh` wrapper execs
`scripts/run_eval.py`, which owns all orchestration (scenario loading,
subprocess calls to `claude -p` and to `scripts/inject-chaos.sh`, stream-json
parsing, judge-verdict parsing, result/summary writing). This deviates from
the design doc's illustrative bash pseudocode: building the judge prompt and
result JSON in bash means interpolating arbitrary LLM-generated text
(`agent_result`) into shell command strings and `heredoc`/inline-python
literals, which is fragile (a stray `"""` or backtick in the agent's own
output breaks the script) and a needless correctness/injection risk. Python's
`subprocess.run([...])` with a real argv list and `json`/`yaml` modules
handles arbitrary text safely with no interpolation. `python3` with `yaml`
installed is already confirmed present in this environment.

**Tech Stack:** Bash (thin wrapper only), Python 3 + PyYAML (already
installed — verified via `python3 -c "import yaml"` during design), the
`claude` CLI, existing `scripts/inject-chaos.sh`.

## Global Constraints

- Every `claude -p` invocation (agent and judge) MUST run with `cwd` set to a
  fresh `tempfile.mkdtemp()`/`TemporaryDirectory()`, never anywhere inside
  `lab-environment`, `spring-petclinic-microservices`, or
  `ops-agent-toolkit-mcp` — this repo's own `CLAUDE.md` documents the chaos
  toggle names (the answer key), and it auto-loads for any cwd inside this
  repo's directory tree, however deeply nested. Verified in
  `docs/superpowers/specs/2026-07-30-eval-harness-design.md`.
- The diagnosing agent's `--allowedTools` MUST be exactly:
  `mcp__ops-toolkit__search_logs,mcp__ops-toolkit__query_metric,mcp__ops-toolkit__get_trace,mcp__ops-toolkit__search_traces,mcp__ops-toolkit__get_service_health,mcp__ops-toolkit__get_service_config,mcp__ops-toolkit__get_active_chaos_scenario`
  — no `Bash`/`Read`/`Write`/`Edit`, and never
  `mcp__ops-toolkit__toggle_chaos_scenario` (the agent must not be able to
  clear its own fault or toggle others).
- Chaos toggle resets always go through `scripts/inject-chaos.sh <name>
  --reset` (never touch Consul KV directly) — it's the single tested
  mechanism for this, and reuse keeps scenario-name-to-KV-key mapping in one
  place.
- Defaults: `POLL_INTERVAL_S=5` (matches the fork's
  `chaos.poll-interval-ms`), `POLL_BUFFER_S=3` (8s total wait after each
  trigger/reset), `AGENT_TIMEOUT_S=300`, `JUDGE_TIMEOUT_S=120`.
- `eval/results/` is already `.gitignore`d; `eval/mcp-config.json` is
  committed.

---

## Task 1: `scenarios.yaml` symptom field

**Files:**
- Modify: `scenarios/scenarios.yaml`

**Interfaces:**
- Produces: a `symptom:` key on each of the 3 existing `chaos_scenarios`
  entries, read by `run_eval.py` (Task 3 onward) via `scenario["symptom"]`.

- [ ] **Step 1: Add a `symptom` line to each of the 3 scenarios**

Edit `scenarios/scenarios.yaml` so each entry gains a `symptom` field
(monitoring/user-facing description, no root-cause keywords), placed right
after `type:` and before `trigger:`. Final content for all three entries:

```yaml
chaos_scenarios:
  - name: customers_slow_query
    target: customers-service
    type: resource_exhaustion
    symptom: "Grafana shows customers-service P99 latency spiking from its usual ~50ms to 3s+; the owner detail page is visibly sluggish."
    trigger: "consul kv put chaos/customers-service/slow-query-enabled true"
    reset: "consul kv put chaos/customers-service/slow-query-enabled false"
    ground_truth: "Artificial delay injected before the DB query in customers-service, causing elevated request latency and P99 spikes."

  - name: customers_downstream_error
    target: customers-service
    type: dependency_failure
    symptom: "The owner detail page's pet visit-history section fails to load; users see a generic error, and it started right after a recent change to the aggregation endpoint."
    trigger: "consul kv put chaos/customers-service/downstream-error true"
    reset: "consul kv put chaos/customers-service/downstream-error false"
    ground_truth: "The aggregation endpoint's server-side call from customers-service to visits-service is forced to return an error, causing the owner visit-history lookup to fail."

  - name: visits_redis_timeout
    target: visits-service
    type: dependency_failure
    symptom: "visits-service P99 latency has spiked and a growing share of requests to the visit-history endpoint are failing outright, with no clear pattern in request size or owner."
    trigger: "consul kv put chaos/visits-service/redis-timeout true"
    reset: "consul kv put chaos/visits-service/redis-timeout false"
    ground_truth: "Redis connection times out for visits-service, exhausting the connection pool and causing query failures/timeouts."
```

- [ ] **Step 2: Verify the file still parses as valid YAML with all fields present**

Run:
```bash
python3 -c "
import yaml
data = yaml.safe_load(open('scenarios/scenarios.yaml'))
for s in data['chaos_scenarios']:
    assert 'symptom' in s and s['symptom'], f\"{s['name']} missing symptom\"
    print(s['name'], '->', s['symptom'][:60] + '...')
"
```
Expected: prints all 3 scenario names with a symptom preview, no assertion error.

- [ ] **Step 3: Commit**

```bash
git add scenarios/scenarios.yaml
git commit -m "Add symptom field to chaos scenarios for eval harness prompts"
```

---

## Task 2: `eval/mcp-config.json`

**Files:**
- Create: `eval/mcp-config.json`

**Interfaces:**
- Produces: the file path `<repo>/eval/mcp-config.json`, passed as
  `--mcp-config` by `run_eval.py` (Task 3) when invoking `claude -p`.

- [ ] **Step 1: Create the file**

```json
{
  "mcpServers": {
    "ops-toolkit": {
      "type": "http",
      "url": "http://localhost:8865/mcp"
    }
  }
}
```

(This file may already exist from earlier design-validation testing — if so,
just confirm its content matches exactly.)

- [ ] **Step 2: Verify it's valid JSON and the MCP server it points to is reachable**

Run:
```bash
python3 -c "import json; json.load(open('eval/mcp-config.json'))" && echo "valid JSON"
curl -s -o /dev/null -w "%{http_code}\n" http://localhost:8865/mcp
```
Expected: `valid JSON`, then `406` (the MCP endpoint rejects a bare GET but is reachable — this matches the response confirmed during design; a connection error instead of `406` means the `mcp-toolkit` container isn't up).

- [ ] **Step 3: Commit**

```bash
git add eval/mcp-config.json
git commit -m "Add MCP config for the eval harness's headless agent"
```

---

## Task 3: `run_eval.py` — scenario loading + chaos trigger/reset wrappers

**Files:**
- Create: `scripts/run_eval.py`

**Interfaces:**
- Produces:
  - `load_scenarios() -> list[dict]` — each dict has keys `name`, `target`,
    `type`, `symptom`, `trigger`, `reset`, `ground_truth` (straight from
    `scenarios.yaml`).
  - `inject(name: str) -> None` — raises `subprocess.CalledProcessError` on
    failure.
  - `reset(name: str) -> None` — raises `subprocess.CalledProcessError` on
    failure.
  - Module-level constants: `SCRIPT_DIR`, `REPO_ROOT`, `SCENARIOS_FILE`,
    `MCP_CONFIG_PATH`, `POLL_INTERVAL_S`, `POLL_BUFFER_S`, `WAIT_S`,
    `AGENT_TIMEOUT_S`, `JUDGE_TIMEOUT_S`, `ALLOWED_TOOLS` (comma-joined
    string).

- [ ] **Step 1: Write `scripts/run_eval.py`**

```python
#!/usr/bin/env python3
"""Batch-runs every chaos scenario in scenarios/scenarios.yaml: injects the
fault, has a headless Claude Code agent diagnose it through the
ops-agent-toolkit-mcp tools, resets the fault, judges the agent's conclusion
against ground_truth, and writes a scenario x accuracy summary.

See docs/superpowers/specs/2026-07-30-eval-harness-design.md for the full
design, including why the agent/judge run from a throwaway temp-dir cwd
instead of this repo (this repo's own CLAUDE.md documents the answer key).
"""
import json
import subprocess
import sys
import time
from pathlib import Path

import yaml

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
SCENARIOS_FILE = REPO_ROOT / "scenarios" / "scenarios.yaml"
MCP_CONFIG_PATH = REPO_ROOT / "eval" / "mcp-config.json"

POLL_INTERVAL_S = 5
POLL_BUFFER_S = 3
WAIT_S = POLL_INTERVAL_S + POLL_BUFFER_S
AGENT_TIMEOUT_S = 300
JUDGE_TIMEOUT_S = 120

ALLOWED_TOOLS = ",".join([
    "mcp__ops-toolkit__search_logs",
    "mcp__ops-toolkit__query_metric",
    "mcp__ops-toolkit__get_trace",
    "mcp__ops-toolkit__search_traces",
    "mcp__ops-toolkit__get_service_health",
    "mcp__ops-toolkit__get_service_config",
    "mcp__ops-toolkit__get_active_chaos_scenario",
])


def load_scenarios():
    with open(SCENARIOS_FILE) as f:
        data = yaml.safe_load(f)
    return data["chaos_scenarios"]


def inject(name):
    subprocess.run(
        [str(SCRIPT_DIR / "inject-chaos.sh"), name],
        check=True, capture_output=True, text=True,
    )


def reset(name):
    subprocess.run(
        [str(SCRIPT_DIR / "inject-chaos.sh"), name, "--reset"],
        check=True, capture_output=True, text=True,
    )


if __name__ == "__main__":
    # Manual smoke check for this task only; Task 6 replaces this with the
    # real CLI.
    for s in load_scenarios():
        print(s["name"], "->", s["target"])
```

- [ ] **Step 2: Make it executable and verify scenario loading + trigger/reset against the live stack**

```bash
chmod +x scripts/run_eval.py
python3 scripts/run_eval.py
```
Expected: prints all 3 scenario names with their target service, e.g.
```
customers_slow_query -> customers-service
customers_downstream_error -> customers-service
visits_redis_timeout -> visits-service
```

Then verify `inject`/`reset` work through Python exactly like they do from
the shell:
```bash
python3 -c "
import sys; sys.path.insert(0, 'scripts')
from run_eval import inject, reset
inject('customers_slow_query')
print('injected')
reset('customers_slow_query')
print('reset')
"
docker compose exec -T consul consul kv get chaos/customers-service/slow-query-enabled
```
Expected: `injected`, `reset`, then the final KV read shows `false`.

- [ ] **Step 3: Commit**

```bash
git add scripts/run_eval.py
git commit -m "Add scenario loading and chaos trigger/reset wrappers for eval harness"
```

---

## Task 4: `run_eval.py` — headless diagnosing-agent invocation

**Files:**
- Modify: `scripts/run_eval.py` (append below the `reset()` function defined
  in Task 3, before the `if __name__ == "__main__":` block)

**Interfaces:**
- Consumes: `SCRIPT_DIR`, `MCP_CONFIG_PATH`, `ALLOWED_TOOLS`,
  `AGENT_TIMEOUT_S` from Task 3.
- Produces: `run_agent(symptom: str, timeout_s: int = AGENT_TIMEOUT_S) ->
  dict` with keys `tool_call_count: int`, `result: str`, `duration_ms:
  number`, `cost_usd: number`, `is_error: bool`, and (only on failure) an
  `error: str` key.

- [ ] **Step 1: Add `run_agent()` to `scripts/run_eval.py`**

Add these two imports to the top of the file, alongside the existing ones:

```python
import tempfile
```

Then append this function after `reset()`:

```python
def run_agent(symptom, timeout_s=AGENT_TIMEOUT_S):
    prompt = f"{symptom} Please investigate the root cause and report your conclusion."
    with tempfile.TemporaryDirectory() as workdir:
        try:
            proc = subprocess.run(
                [
                    "claude", "-p", prompt,
                    "--strict-mcp-config", "--mcp-config", str(MCP_CONFIG_PATH),
                    "--allowedTools", ALLOWED_TOOLS,
                    "--output-format", "stream-json", "--verbose",
                ],
                cwd=workdir,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=timeout_s,
            )
        except subprocess.TimeoutExpired:
            return {
                "tool_call_count": 0, "result": "", "duration_ms": timeout_s * 1000,
                "cost_usd": 0, "is_error": True, "error": "agent timed out",
            }

    tool_call_count = 0
    result_obj = None
    for line in proc.stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if obj.get("type") == "assistant":
            content = obj.get("message", {}).get("content", [])
            tool_call_count += sum(1 for c in content if c.get("type") == "tool_use")
        elif obj.get("type") == "result":
            result_obj = obj

    if result_obj is None:
        return {
            "tool_call_count": tool_call_count, "result": "", "duration_ms": 0,
            "cost_usd": 0, "is_error": True,
            "error": "no result line in agent output",
        }

    return {
        "tool_call_count": tool_call_count,
        "result": result_obj.get("result", ""),
        "duration_ms": result_obj.get("duration_ms", 0),
        "cost_usd": result_obj.get("total_cost_usd", 0),
        "is_error": result_obj.get("is_error", False),
    }
```

- [ ] **Step 2: Smoke-test `run_agent()` against the live stack with a trivial, cheap prompt**

```bash
cd ~/jerome/lab-environment
python3 -c "
import sys; sys.path.insert(0, 'scripts')
from run_eval import run_agent
r = run_agent('Call the get_active_chaos_scenario tool and report what it returns.', timeout_s=60)
import json
print(json.dumps(r, indent=2))
assert r['tool_call_count'] >= 1, 'expected at least one tool call'
assert r['result'], 'expected non-empty result text'
assert not r['is_error']
print('OK')
"
```
Expected: prints the dict (tool_call_count >= 1, non-empty result mentioning
no active scenarios), then `OK`.

- [ ] **Step 3: Commit**

```bash
git add scripts/run_eval.py
git commit -m "Add headless diagnosing-agent invocation to eval harness"
```

---

## Task 5: `run_eval.py` — judge invocation

**Files:**
- Modify: `scripts/run_eval.py` (append below `run_agent()`)

**Interfaces:**
- Consumes: `JUDGE_TIMEOUT_S` from Task 3.
- Produces: `run_judge(agent_result: str, ground_truth: str, timeout_s: int =
  JUDGE_TIMEOUT_S) -> dict` with keys `root_cause_match: str` (one of `"hit"`,
  `"partial"`, `"miss"`), `hallucinated: bool`, `hallucination_note: str`,
  `reasoning: str`.

- [ ] **Step 1: Add `run_judge()` to `scripts/run_eval.py`**

Add this import at the top, alongside the others:

```python
import re
```

Append this function after `run_agent()`:

```python
def run_judge(agent_result, ground_truth, timeout_s=JUDGE_TIMEOUT_S):
    prompt = f'''Agent's conclusion:
"""
{agent_result}
"""

Known ground truth:
"""
{ground_truth}
"""

Judge whether the agent's conclusion identifies the true root cause, and whether it fabricates any evidence not obtainable from the tools it used. Output only this JSON, no other text:
{{"root_cause_match": "hit or partial or miss", "hallucinated": true or false, "hallucination_note": "...", "reasoning": "..."}}'''

    fallback = {
        "root_cause_match": "miss", "hallucinated": False,
        "hallucination_note": "", "reasoning": "",
    }

    with tempfile.TemporaryDirectory() as workdir:
        try:
            proc = subprocess.run(
                ["claude", "-p", prompt, "--output-format", "json"],
                cwd=workdir,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=timeout_s,
            )
        except subprocess.TimeoutExpired:
            return {**fallback, "reasoning": "judge timed out"}

    try:
        outer = json.loads(proc.stdout)
        text = outer.get("result", "")
    except json.JSONDecodeError:
        text = proc.stdout

    match = re.search(r"\{.*\}", text, re.DOTALL)
    if not match:
        return {**fallback, "reasoning": "judge produced no parseable JSON"}

    try:
        verdict = json.loads(match.group(0))
    except json.JSONDecodeError:
        return {**fallback, "reasoning": "judge JSON failed to parse"}

    for key in ("root_cause_match", "hallucinated", "hallucination_note", "reasoning"):
        verdict.setdefault(key, fallback[key])
    return verdict
```

- [ ] **Step 2: Smoke-test `run_judge()` with a canned hit and a canned miss**

```bash
cd ~/jerome/lab-environment
python3 -c "
import sys; sys.path.insert(0, 'scripts')
from run_eval import run_judge
import json

hit = run_judge(
    'The DB query in customers-service has an artificial delay causing the P99 spike.',
    'Artificial delay injected before the DB query in customers-service, causing elevated request latency and P99 spikes.',
)
print('hit case:', json.dumps(hit))
assert hit['root_cause_match'] in ('hit', 'partial')

miss = run_judge(
    'The frontend has a rendering bug unrelated to backend performance.',
    'Artificial delay injected before the DB query in customers-service, causing elevated request latency and P99 spikes.',
)
print('miss case:', json.dumps(miss))
assert miss['root_cause_match'] == 'miss'
print('OK')
"
```
Expected: both verdicts print with the expected `root_cause_match` values,
then `OK`.

- [ ] **Step 3: Commit**

```bash
git add scripts/run_eval.py
git commit -m "Add judge invocation to eval harness"
```

---

## Task 6: `run_eval.py` — main orchestration loop

**Files:**
- Modify: `scripts/run_eval.py` (replace the `if __name__ == "__main__":`
  block from Task 3 with the real CLI below)

**Interfaces:**
- Consumes: `load_scenarios()`, `inject()`, `reset()` (Task 3),
  `run_agent()` (Task 4), `run_judge()` (Task 5), `WAIT_S`, `AGENT_TIMEOUT_S`
  (Task 3).
- Produces: `eval/results/<run-id>/<scenario-name>.json` per scenario run,
  where `run-id` is `datetime.now().strftime("%Y%m%d-%H%M%S")`. CLI: `python3
  scripts/run_eval.py [--scenario NAME]`.

- [ ] **Step 1: Replace the `if __name__ == "__main__":` block**

Add these imports at the top, alongside the others:

```python
import argparse
from datetime import datetime
```

Replace the existing `if __name__ == "__main__":` block (from Task 3) with:

```python
def run_scenario(scenario, results_dir):
    name = scenario["name"]
    print(f"=== {name} ===")

    print("  injecting...")
    inject(name)
    time.sleep(WAIT_S)

    try:
        print(f"  running agent (timeout {AGENT_TIMEOUT_S}s)...")
        agent = run_agent(scenario["symptom"])
    finally:
        print("  resetting...")
        reset(name)
        time.sleep(WAIT_S)

    print("  judging...")
    verdict = run_judge(agent["result"], scenario["ground_truth"])

    result = {
        "scenario": name,
        "target": scenario["target"],
        "symptom": scenario["symptom"],
        "ground_truth": scenario["ground_truth"],
        "agent_result": agent["result"],
        "tool_call_count": agent["tool_call_count"],
        "duration_ms": agent["duration_ms"],
        "cost_usd": agent["cost_usd"],
        "verdict": verdict,
    }
    out_path = results_dir / f"{name}.json"
    out_path.write_text(json.dumps(result, indent=2))
    print(f"  -> {out_path}")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scenario", help="Run only this scenario by name (default: all)")
    args = parser.parse_args()

    all_scenarios = load_scenarios()
    scenarios = all_scenarios
    if args.scenario:
        scenarios = [s for s in all_scenarios if s["name"] == args.scenario]
        if not scenarios:
            print(f"Unknown scenario: {args.scenario}", file=sys.stderr)
            sys.exit(1)

    print("Pre-flight: resetting all known scenarios...")
    for s in all_scenarios:
        reset(s["name"])

    run_id = datetime.now().strftime("%Y%m%d-%H%M%S")
    results_dir = REPO_ROOT / "eval" / "results" / run_id
    results_dir.mkdir(parents=True, exist_ok=True)

    for scenario in scenarios:
        try:
            run_scenario(scenario, results_dir)
        except Exception as e:
            print(f"  ERROR: {e}", file=sys.stderr)
            (results_dir / f"{scenario['name']}.json").write_text(
                json.dumps({"scenario": scenario["name"], "error": str(e)}, indent=2)
            )

    print(f"\nResults written to {results_dir}")


if __name__ == "__main__":
    main()
```

- [ ] **Step 2: Run one scenario end-to-end against the live stack**

```bash
cd ~/jerome/lab-environment
python3 scripts/run_eval.py --scenario customers_slow_query
cat eval/results/*/customers_slow_query.json
docker compose exec -T consul consul kv get chaos/customers-service/slow-query-enabled
```
Expected: the script prints its 5 stages (injecting/running agent/resetting/
judging/writing), the JSON file has all fields populated (`tool_call_count`
> 0, non-empty `agent_result`, a `verdict` dict), and the final KV read shows
`false` (confirms the toggle was reset even though this only ran one
scenario).

- [ ] **Step 3: Verify the `finally` cleanup runs even if the agent call raises**

```bash
cd ~/jerome/lab-environment
python3 -c "
import sys; sys.path.insert(0, 'scripts')
import run_eval

def boom(symptom, timeout_s=None):
    raise RuntimeError('simulated agent failure')

run_eval.run_agent = boom
scenario = [s for s in run_eval.load_scenarios() if s['name'] == 'customers_slow_query'][0]
from pathlib import Path
import tempfile
with tempfile.TemporaryDirectory() as d:
    try:
        run_eval.run_scenario(scenario, Path(d))
    except RuntimeError:
        print('raised as expected')
"
docker compose exec -T consul consul kv get chaos/customers-service/slow-query-enabled
```
Expected: `raised as expected`, then the KV read shows `false` (the `finally`
block reset the toggle despite the simulated crash).

- [ ] **Step 4: Commit**

```bash
git add scripts/run_eval.py
git commit -m "Add main orchestration loop to eval harness"
```

---

## Task 7: Summary generation + `scripts/run-eval.sh` wrapper

**Files:**
- Modify: `scripts/run_eval.py` (add `write_summary()`, call it at the end of
  `main()`)
- Create: `scripts/run-eval.sh`

**Interfaces:**
- Produces: `write_summary(results_dir: Path) -> None`, writing
  `results_dir / "summary.md"`. `scripts/run-eval.sh` — documented CLI entry
  point (`./scripts/run-eval.sh [--scenario NAME]`).

- [ ] **Step 1: Add `write_summary()` to `scripts/run_eval.py`**

Append this function after `run_scenario()` (before `main()`):

```python
def write_summary(results_dir):
    rows = []
    for jf in sorted(results_dir.glob("*.json")):
        with open(jf) as f:
            r = json.load(f)
        if "error" in r and "verdict" not in r:
            rows.append((r["scenario"], "ERROR", "-", "-", "-"))
            continue
        v = r.get("verdict", {})
        rows.append((
            r["scenario"],
            v.get("root_cause_match", "?"),
            v.get("hallucinated", "?"),
            r.get("tool_call_count", "?"),
            r.get("duration_ms", "?"),
        ))

    lines = [
        "| Scenario | Root Cause Match | Hallucinated | Tool Calls | Duration (ms) |",
        "|---|---|---|---|---|",
    ]
    for scenario, match, halluc, calls, dur in rows:
        lines.append(f"| {scenario} | {match} | {halluc} | {calls} | {dur} |")

    (results_dir / "summary.md").write_text("\n".join(lines) + "\n")
```

In `main()`, replace the final `print(f"\nResults written to {results_dir}")`
line with:

```python
    write_summary(results_dir)
    print(f"\nResults written to {results_dir}")
    print(f"Summary: {results_dir / 'summary.md'}")
```

- [ ] **Step 2: Create `scripts/run-eval.sh`**

```bash
#!/bin/bash
# Thin wrapper so the documented `./scripts/run-eval.sh` command keeps
# working; the orchestration logic lives in run_eval.py, which needs real
# subprocess/JSON/YAML handling rather than bash+awk string interpolation of
# LLM-generated text (see docs/superpowers/specs/2026-07-30-eval-harness-design.md).
set -euo pipefail
exec python3 "$(dirname "$0")/run_eval.py" "$@"
```

```bash
chmod +x scripts/run-eval.sh
```

- [ ] **Step 3: Full end-to-end run across all 3 scenarios**

```bash
cd ~/jerome/lab-environment
./scripts/run-eval.sh
cat eval/results/*/summary.md
```
Expected: the script processes all 3 scenarios in sequence (each printing
its 5 stages), then `summary.md` renders a 4-row table (header + 3 scenarios)
with a `root_cause_match` value, `hallucinated` boolean, tool-call count, and
duration for each.

- [ ] **Step 4: Verify all toggles are off after the full run**

```bash
for kv in chaos/customers-service/slow-query-enabled \
          chaos/customers-service/downstream-error \
          chaos/visits-service/redis-timeout; do
  echo -n "$kv = "
  docker compose exec -T consul consul kv get "$kv"
done
```
Expected: all three print `false`.

- [ ] **Step 5: Commit**

```bash
git add scripts/run_eval.py scripts/run-eval.sh
git commit -m "Add summary generation and run-eval.sh wrapper to eval harness"
```
