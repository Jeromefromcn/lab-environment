#!/usr/bin/env python3
"""Batch-runs every chaos scenario in scenarios/scenarios.yaml: injects the
fault, has a headless Claude Code agent diagnose it through the
ops-agent-toolkit-mcp tools, resets the fault, judges the agent's conclusion
against ground_truth, and writes a scenario x accuracy summary.

See docs/superpowers/specs/2026-07-30-eval-harness-design.md for the full
design, including why the agent/judge run from a throwaway temp-dir cwd
instead of this repo (this repo's own CLAUDE.md documents the answer key).
"""
import argparse
import json
import os
import subprocess
import sys
import tempfile
import time
from datetime import datetime
from pathlib import Path

import yaml

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
SCENARIOS_FILE = REPO_ROOT / "scenarios" / "scenarios.yaml"
MCP_CONFIG_PATH = REPO_ROOT / "eval" / "mcp-config.json"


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

POLL_INTERVAL_S = int(os.environ.get("POLL_INTERVAL_S", "5"))
POLL_BUFFER_S = int(os.environ.get("POLL_BUFFER_S", "3"))
WAIT_S = POLL_INTERVAL_S + POLL_BUFFER_S
AGENT_TIMEOUT_S = int(os.environ.get("AGENT_TIMEOUT_S", "300"))
JUDGE_TIMEOUT_S = int(os.environ.get("JUDGE_TIMEOUT_S", "120"))

MODEL = "claude-sonnet-5"

ALLOWED_TOOLS = ",".join([
    "mcp__ops-toolkit__search_logs",
    "mcp__ops-toolkit__query_metric",
    "mcp__ops-toolkit__get_trace",
    "mcp__ops-toolkit__search_traces",
    "mcp__ops-toolkit__get_service_health",
    "mcp__ops-toolkit__get_service_config",
])

# --allowedTools alone is not an exclusive whitelist: user/project-scope
# permissions.allow rules in settings.json (e.g. "Bash(git add *)") still
# apply to any `claude -p` invocation regardless of --allowedTools. Deny
# overrides allow, so --disallowedTools is what actually closes the agent
# and judge into their intended read-only/no-tool sandboxes.
#
# get_active_chaos_scenario is deliberately excluded too, not just
# toggle_chaos_scenario: it returns the exact toggle name of whatever fault
# is active, system-wide, unscoped by service — and this project's toggle
# names are self-describing mechanisms (slow-query-enabled,
# downstream-error, redis-timeout), so calling it is a one-shot answer key,
# not a realistic ops signal. A live run confirmed the diagnosing agent
# reaches its conclusion from this single call and treats logs/metrics/
# traces as decoration rather than evidence — never give it to the agent
# under test.
DISALLOWED_TOOLS = ",".join([
    "Bash", "Read", "Write", "Edit", "NotebookEdit",
    "Glob", "Grep", "WebFetch", "WebSearch", "Task",
    "mcp__ops-toolkit__toggle_chaos_scenario",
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


def _run_claude_isolated(argv, timeout_s):
    """Runs `claude` with argv appended, from a fresh temp-dir cwd, with no
    stdin. Returns the completed subprocess.CompletedProcess, or raises
    subprocess.TimeoutExpired."""
    with tempfile.TemporaryDirectory() as workdir:
        return subprocess.run(
            ["claude"] + argv,
            cwd=workdir,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout_s,
        )


def run_agent(symptom, timeout_s=AGENT_TIMEOUT_S, mcp_config=None):
    config = mcp_config or MCP_CONFIG_PATH
    prompt = f"{symptom} Please investigate the root cause and report your conclusion."
    argv = [
        "-p", prompt,
        "--strict-mcp-config", "--mcp-config", str(config),
        "--allowedTools", ALLOWED_TOOLS,
        "--disallowedTools", DISALLOWED_TOOLS,
        "--model", MODEL,
        "--output-format", "stream-json", "--verbose",
    ]
    timed_out = False
    try:
        proc = _run_claude_isolated(argv, timeout_s)
        stdout, stderr, returncode = proc.stdout, proc.stderr, proc.returncode
    except subprocess.TimeoutExpired as e:
        # TimeoutExpired.stdout/.stderr hold whatever was captured before the
        # kill (always bytes, even with text=True on the run() call that
        # raised it) — decode so a timeout still yields real tool_call_count
        # and a transcript instead of a blank slate.
        timed_out = True
        stdout = (e.stdout or b"").decode("utf-8", errors="replace")
        stderr = (e.stderr or b"").decode("utf-8", errors="replace")
        returncode = None

    tool_call_count = 0
    result_obj = None
    for line in stdout.splitlines():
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

    if timed_out:
        return {
            "tool_call_count": tool_call_count, "result": "", "duration_ms": timeout_s * 1000,
            "cost_usd": 0, "is_error": True, "error": "agent timed out",
            "raw_stream": stdout,
        }

    if result_obj is None:
        return {
            "tool_call_count": tool_call_count, "result": "", "duration_ms": 0,
            "cost_usd": 0, "is_error": True,
            "error": (
                f"no result line in agent output (exit {returncode}): "
                f"{stderr[-500:]}"
            ),
            "raw_stream": stdout,
        }

    return {
        "tool_call_count": tool_call_count,
        "result": result_obj.get("result", ""),
        "duration_ms": result_obj.get("duration_ms", 0),
        "cost_usd": result_obj.get("total_cost_usd", 0),
        "is_error": result_obj.get("is_error", False),
        "raw_stream": stdout,
    }


def run_judge(agent_result, ground_truth, timeout_s=JUDGE_TIMEOUT_S, mcp_config=None):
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

    # root_cause_match defaults to "judge_error" here (not "miss") so the
    # judge's own internal failures (timeout, unparseable output) are
    # distinguishable in summary.md from a genuine wrong-diagnosis verdict.
    fallback = {
        "root_cause_match": "judge_error", "hallucinated": False,
        "hallucination_note": "", "reasoning": "",
    }

    argv = [
        "-p", prompt,
        "--strict-mcp-config",
    ]
    if mcp_config is not None:
        argv += ["--mcp-config", str(mcp_config)]
    argv += [
        "--disallowedTools", DISALLOWED_TOOLS,
        "--model", MODEL,
        "--output-format", "json",
    ]
    try:
        proc = _run_claude_isolated(argv, timeout_s)
        stdout, stderr, returncode = proc.stdout, proc.stderr, proc.returncode
    except subprocess.TimeoutExpired as e:
        # --output-format json prints its single result object only once
        # the whole response is ready, so a timeout rarely leaves anything
        # parseable here — still captured for the raw-output record.
        stdout = (e.stdout or b"").decode("utf-8", errors="replace")
        return {**fallback, "reasoning": "judge timed out", "raw_output": stdout}

    try:
        outer = json.loads(stdout)
        text = outer.get("result", "")
    except json.JSONDecodeError:
        text = stdout

    idx = text.find("{")
    if idx == -1:
        return {
            **fallback,
            "reasoning": (
                f"judge produced no parseable JSON (exit {returncode}): "
                f"{stderr[-500:]}"
            ),
            "raw_output": stdout,
        }
    try:
        verdict, _ = json.JSONDecoder().raw_decode(text[idx:])
    except json.JSONDecodeError:
        return {
            **fallback,
            "reasoning": (
                f"judge JSON failed to parse (exit {returncode}): "
                f"{stderr[-500:]}"
            ),
            "raw_output": stdout,
        }

    for key in ("root_cause_match", "hallucinated", "hallucination_note", "reasoning"):
        verdict.setdefault(key, fallback[key])
    verdict["raw_output"] = stdout
    return verdict


def run_scenario(scenario, results_dir, mcp_config=None):
    name = scenario["name"]
    print(f"=== {name} ===")

    try:
        print("  injecting...")
        inject(name)
        time.sleep(WAIT_S)

        print(f"  running agent (timeout {AGENT_TIMEOUT_S}s)...")
        agent = run_agent(scenario["symptom"], mcp_config=mcp_config)
    finally:
        print("  resetting...")
        try:
            reset(name)
        except Exception as e:
            print(
                f"  WARNING: reset failed for {name}: {e} — chaos toggle may still be on",
                file=sys.stderr,
            )
        time.sleep(WAIT_S)

    raw_stream = agent.pop("raw_stream", "")
    (results_dir / f"{name}_raw.jsonl").write_text(raw_stream)

    print("  judging...")
    verdict = run_judge(agent["result"], scenario["ground_truth"], mcp_config=mcp_config)
    judge_raw = verdict.pop("raw_output", "")
    (results_dir / f"{name}_judge_raw.json").write_text(judge_raw)

    result = {
        "scenario": name,
        "target": scenario["target"],
        "symptom": scenario["symptom"],
        "ground_truth": scenario["ground_truth"],
        "agent_result": agent["result"],
        "tool_call_count": agent["tool_call_count"],
        "duration_ms": agent["duration_ms"],
        "cost_usd": agent["cost_usd"],
        "agent_error": agent.get("error"),
        "is_error": agent.get("is_error", False),
        "verdict": verdict,
    }
    out_path = results_dir / f"{name}.json"
    out_path.write_text(json.dumps(result, indent=2))
    print(f"  -> {out_path}")
    return result


def write_summary(results_dir):
    rows = []
    for jf in sorted(results_dir.glob("*.json")):
        if jf.name == "run.json" or jf.name.endswith("_judge_raw.json"):
            continue
        try:
            with open(jf) as f:
                r = json.load(f)
        except (ValueError, OSError):
            continue
        if not isinstance(r, dict) or "scenario" not in r:
            continue
        if r.get("is_error") or ("error" in r and "verdict" not in r):
            rows.append((r["scenario"], "ERROR", "-", "-", "-"))
            continue
        v = r.get("verdict") or {}
        if not isinstance(v, dict):
            v = {}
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

    # Aggregate metrics, computed only over rows that aren't ERROR rows.
    # "hit" counts as full credit for the hit rate; "partial" and
    # "judge_error" do not count as a hit but still count toward the
    # denominator (they're real, non-errored scenario runs).
    ok_rows = [r for r in rows if r[1] != "ERROR"]
    n = len(ok_rows)

    lines.append("")
    lines.append("## Aggregate")
    lines.append("")
    if n == 0:
        lines.append("- No successful scenario runs to aggregate (all errored).")
    else:
        hits = sum(1 for r in ok_rows if r[1] == "hit")
        lines.append(f"- Root cause hit rate: {hits}/{n} ({100 * hits / n:.0f}%)")

        numeric_calls = [r[3] for r in ok_rows if isinstance(r[3], (int, float))]
        avg_calls = sum(numeric_calls) / len(numeric_calls) if numeric_calls else 0
        lines.append(f"- Average tool calls: {avg_calls:.1f}")

        numeric_durs = [r[4] for r in ok_rows if isinstance(r[4], (int, float))]
        avg_dur = sum(numeric_durs) / len(numeric_durs) if numeric_durs else 0
        lines.append(f"- Average duration: {avg_dur:.0f} ms")

        halluc_count = sum(1 for r in ok_rows if r[2] is True)
        lines.append(f"- Hallucination rate: {halluc_count}/{n} ({100 * halluc_count / n:.0f}%)")

    (results_dir / "summary.md").write_text("\n".join(lines) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scenario", help="Run only this scenario by name (default: all)")
    args = parser.parse_args()

    mcp_url = os.environ.get("MCP_URL", "")
    mcp_config = resolve_mcp_config(mcp_url) if mcp_url else None

    all_scenarios = load_scenarios()
    scenarios = all_scenarios
    if args.scenario:
        scenarios = [s for s in all_scenarios if s["name"] == args.scenario]
        if not scenarios:
            print(f"Unknown scenario: {args.scenario}", file=sys.stderr)
            sys.exit(1)

    print("Pre-flight: resetting all known scenarios...")
    for s in all_scenarios:
        try:
            reset(s["name"])
        except Exception as e:
            print(f"  warning: pre-flight reset failed for {s['name']}: {e}", file=sys.stderr)

    run_id = datetime.now().strftime("%Y%m%d-%H%M%S")
    results_dir = REPO_ROOT / "eval" / "results" / run_id
    results_dir.mkdir(parents=True, exist_ok=True)

    run_meta = {"model": MODEL, "started_at": datetime.now().isoformat()}
    try:
        git_sha = subprocess.run(
            ["git", "rev-parse", "HEAD"], cwd=REPO_ROOT,
            capture_output=True, text=True, check=True,
        ).stdout.strip()
        run_meta["git_sha"] = git_sha
    except Exception:
        pass  # best-effort — omit git_sha rather than crash the eval run
    (results_dir / "run.json").write_text(json.dumps(run_meta, indent=2))

    for scenario in scenarios:
        try:
            run_scenario(scenario, results_dir, mcp_config)
        except Exception as e:
            print(f"  ERROR: {e}", file=sys.stderr)
            (results_dir / f"{scenario['name']}.json").write_text(
                json.dumps({"scenario": scenario["name"], "error": str(e)}, indent=2)
            )

    write_summary(results_dir)
    if mcp_config is not None:
        mcp_config.unlink(missing_ok=True)
    print(f"\nResults written to {results_dir}")
    print(f"Summary: {results_dir / 'summary.md'}")


if __name__ == "__main__":
    main()
