#!/bin/bash
# Triggers or resets a named chaos scenario from scenarios/scenarios.yaml.
#
# Usage:
#   scripts/inject-chaos.sh <scenario-name>          # trigger
#   scripts/inject-chaos.sh <scenario-name> --reset  # reset
#   scripts/inject-chaos.sh --list                   # list scenario names
#
# Each scenario's trigger/reset is a literal `consul kv put ...` command (see
# scenarios.yaml). The `consul` CLI isn't installed on the host — only its
# HTTP API is exposed (see scripts/init-consul-kv.sh) — so the command runs
# inside the consul container, where the CLI ships built in.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
load_env

SCENARIOS_FILE="${SCENARIOS_FILE:-$REPO_ROOT/scenarios/scenarios.yaml}"
REMOTE_HOST="${REMOTE_HOST:-}"
REMOTE_EXEC="${REMOTE_EXEC:-0}"
REMOTE_DIR="${REMOTE_DIR:-$REPO_ROOT}"

usage() {
  echo "Usage: $0 <scenario-name> [--reset]" >&2
  echo "       $0 --list" >&2
  exit 1
}

list_scenarios() {
  awk '/^  - name:/ { sub(/^  - name: /, ""); print }' "$SCENARIOS_FILE"
}

# Extracts one field's value from a scenario's YAML block: isolates lines
# from "- name: <name>" up to the next "- name:" (or EOF), then greps the
# requested field within that block.
field() {
  local name="$1" key="$2"
  awk -v name="$name" -v key="$key" '
    /^  - name:/ {
      in_block = ($0 == "  - name: " name)
    }
    in_block && $0 ~ ("^    " key ": ") {
      sub("^    " key ": ", "")
      gsub(/^"|"$/, "")
      print
      exit
    }
  ' "$SCENARIOS_FILE"
}

if [ "${1:-}" = "--list" ]; then
  list_scenarios
  exit 0
fi

if [ -n "$REMOTE_HOST" ] && [ "$REMOTE_EXEC" != "1" ]; then
  remote_args=""
  for arg in "$@"; do
    remote_args+=" $(printf %q "$arg")"
  done
  ssh "$REMOTE_HOST" "cd $(printf %q "$REMOTE_DIR") && REMOTE_EXEC=1 ./scripts/inject-chaos.sh$remote_args"
  exit $?
fi

[ $# -ge 1 ] || usage
scenario="$1"
action="trigger"
if [ "${2:-}" = "--reset" ]; then
  action="reset"
fi

cmd="$(field "$scenario" "$action")"
if [ -z "$cmd" ]; then
  echo "Unknown scenario or missing '$action' command: $scenario" >&2
  echo "Available scenarios:" >&2
  list_scenarios >&2
  exit 1
fi

echo "$action: $scenario"
echo "  running: $cmd"
docker compose exec -T consul $cmd

if [ "$action" = "trigger" ]; then
  ground_truth="$(field "$scenario" "ground_truth")"
  [ -n "$ground_truth" ] && echo "  ground_truth: $ground_truth"
fi
