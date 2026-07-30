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
import re
import subprocess
import sys
import tempfile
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


if __name__ == "__main__":
    # Manual smoke check for this task only; Task 6 replaces this with the
    # real CLI.
    for s in load_scenarios():
        print(s["name"], "->", s["target"])
