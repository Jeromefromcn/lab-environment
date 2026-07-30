#!/bin/bash
# Thin wrapper so the documented `./scripts/run-eval.sh` command keeps
# working; the orchestration logic lives in run_eval.py, which needs real
# subprocess/JSON/YAML handling rather than bash+awk string interpolation of
# LLM-generated text (see docs/superpowers/specs/2026-07-30-eval-harness-design.md).
set -euo pipefail
exec python3 "$(dirname "$0")/run_eval.py" "$@"
