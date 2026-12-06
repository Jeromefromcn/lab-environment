# Eval Summary Raw-File Bug

Date: 2026-12-07

## Context

- `./scripts/run-eval.sh` execs `scripts/run_eval.py`.
- Per scenario, the harness injects the fault, runs the agent, resets, judges the
  conclusion, writes `<scenario>.json` plus `<scenario>_judge_raw.json`, then
  calls `write_summary(results_dir)` to produce `summary.md`.
- Observed on the run `eval/results/20261206-235247/` produced by
  `./scripts/run-eval.sh --scenario customers_slow_query`.

## Bug

`write_summary` (`scripts/run_eval.py:293`) iterates
`sorted(results_dir.glob("*.json"))` (`:295`) and skips only `run.json` (`:296`).
It therefore also reads `<scenario>_judge_raw.json` — the judge CLI's raw
`--output-format json` response, whose keys are `duration_api_ms`,
`stop_reason`, `usage`, `total_cost_usd`, etc. That file has no `scenario` key,
so `r["scenario"]` (`:301`, `:305`) raises `KeyError: 'scenario'`.

The crash happens after every requested scenario has already run and been
judged. `summary.md` is never written and the process exits 1.

Evidence from the reproducing run:

```
eval/results/20261206-235247/
  run.json                               # model + git_sha, already skipped
  customers_slow_query.json              # real result, has "scenario"
  customers_slow_query_judge_raw.json    # judge API response, no "scenario"
  customers_slow_query_raw.jsonl         # agent stream; not matched by *.json
```

```
  File "scripts/run_eval.py", line 393, in main
    write_summary(results_dir)
  File "scripts/run_eval.py", line 305, in write_summary
    r["scenario"],
KeyError: 'scenario'
```

## Impact

- `run-eval.sh` exits nonzero even when all scenarios completed, so CI,
  automation, and acceptance checks treat a successful run as a failure.
- The scenario × accuracy table (`summary.md`) is missing even though the
  per-scenario JSON files exist.

## Reproduction

1. Ensure the compose stack is up and the judge/agent CLIs are available.
2. `./scripts/run-eval.sh --scenario customers_slow_query`
3. Observe each per-scenario JSON written, then the `KeyError: 'scenario'`
   traceback from `write_summary`.

Deterministic: any run that writes a `*_judge_raw.json` triggers it.

## Proposed fix

In `write_summary`, skip auxiliary JSON artifacts in addition to `run.json`:

```python
for jf in sorted(results_dir.glob("*.json")):
    if jf.name == "run.json" or jf.name.endswith("_judge_raw.json"):
        continue
```

Optionally harden it by skipping any parsed object without the required keys
(`if "scenario" not in r: continue`) so future sidecar files cannot reintroduce
the same crash. Keep `run.json` skipped either way.

No other file needs to change: `main()` is already guarded
(`scripts/run_eval.py:398`), so `write_summary` can be imported and tested
directly.

## Tests

- Unit: build a temp results dir containing `run.json`,
  `customers_slow_query.json`, and `customers_slow_query_judge_raw.json`; call
  `write_summary`; assert it does not raise and the summary contains exactly
  one scenario row.
- Integration: rerun one scenario; expect exit 0 and a `summary.md` with that
  scenario's row (an agent timeout/error row is still a valid row).

## Acceptance

1. `./scripts/run-eval.sh --scenario customers_slow_query` exits 0.
2. `summary.md` contains one row for the scenario, even when the agent result
   is an error/timeout.
3. The unit test covers auxiliary JSON files.

## Out of scope

- The 300s agent timeout / 102 tool calls seen in the same run. That is a
  benchmark outcome, not this bug.
- MCP tool behaviour. `get_service_health` was called 13 times and returned
  results; the crash is entirely in the eval harness.
- Any change to the result or verdict schema.
