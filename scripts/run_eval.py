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
