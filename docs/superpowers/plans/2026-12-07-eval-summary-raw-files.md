# Eval Summary Raw-File Fix Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make `write_summary` ignore auxiliary JSON artifacts in a results directory so `summary.md` is written and `run-eval.sh` exits 0 after a successful run.

**Architecture:** One guard change at the top of the existing `write_summary` file loop: skip known auxiliary filenames (`run.json`, `*_judge_raw.json`) before parsing, then skip any parsed value that is not a dict containing `scenario`. Add a stdlib-only pytest file that calls `write_summary` directly on a temp directory.

**Tech Stack:** Python 3.12, pytest 9 (already installed), PyYAML (already required by the harness).

**Spec:** `docs/superpowers/specs/2026-12-07-eval-summary-raw-files-design.md`

## Global Constraints

- Do not change the result or verdict schema, the judge prompt, the agent prompt, or any file other than `scripts/run_eval.py` and the new test file.
- Add no new runtime or test dependencies; the test uses only `json`, `pathlib`, and `pytest`.
- Keep `write_summary(results_dir)` importable and callable directly — `main()` stays guarded by `if __name__ == "__main__"`.
- Preserve the existing table and aggregate output format in `summary.md`.
- Commit messages are English, imperative, one logical change.

## Review Focus

- `*_judge_raw.json` holds valid JSON that is not a scenario result (keys like `duration_api_ms`, `usage`) and must never reach `r["scenario"]`.
- A sidecar JSON of a future, unknown name that lacks `scenario` must be ignored, not crash.
- An empty or unparseable `*.json` file must not crash summary writing.
- A non-object JSON file (e.g. a top-level list) must be ignored, not crash.
- A legitimate error-row file `{"scenario": ..., "error": ...}` written by `main()` must still render as an ERROR row, not be dropped by the new guard.

---

### Task 1: Skip auxiliary JSON artifacts in `write_summary`

**Files:**
- Modify: `scripts/run_eval.py:293-310` (`write_summary`)
- Test: `tests/test_run_eval.py` (create)

**Interfaces:**
- Consumes: `write_summary(results_dir: Path) -> None` from `scripts/run_eval.py`; writes `summary.md` into `results_dir`.
- Produces: same signature, same `summary.md` format. New behavior: files named `run.json` or ending in `_judge_raw.json` are skipped; any JSON that is not a dict containing `"scenario"` is skipped.

- [ ] **Step 1: Write the failing tests**

Create `tests/test_run_eval.py`. Load the module by path (it lives outside a package), then define a result helper and four tests:

```python
import importlib.util
import json
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location("run_eval", REPO_ROOT / "scripts" / "run_eval.py")
run_eval = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(run_eval)


def _result(name="customers_slow_query", **overrides):
    result = {
        "scenario": name,
        "target": "customers-service",
        "symptom": "slow responses",
        "ground_truth": "slow query",
        "agent_result": "the database query is slow",
        "tool_call_count": 13,
        "duration_ms": 5000,
        "cost_usd": 0.1,
        "agent_error": None,
        "is_error": False,
        "verdict": {
            "root_cause_match": "hit",
            "hallucinated": False,
            "hallucination_note": "",
            "reasoning": "matches",
        },
    }
    result.update(overrides)
    return result


def _write(path, value):
    path.write_text(json.dumps(value))


def _rows(text, scenario="customers_slow_query"):
    return [line for line in text.splitlines() if line.startswith(f"| {scenario} ")]


def test_write_summary_skips_judge_raw(tmp_path):
    _write(tmp_path / "run.json", {"model": "claude-sonnet-5", "git_sha": "abc"})
    _write(tmp_path / "customers_slow_query.json", _result())
    _write(tmp_path / "customers_slow_query_judge_raw.json", {
        "duration_api_ms": 1234,
        "stop_reason": "end_turn",
        "usage": {"input_tokens": 10, "output_tokens": 20},
        "total_cost_usd": 0.02,
    })

    run_eval.write_summary(tmp_path)

    text = (tmp_path / "summary.md").read_text()
    rows = _rows(text)
    assert len(rows) == 1
    assert "| hit |" in rows[0]


def test_write_summary_skips_unknown_sidecar(tmp_path):
    _write(tmp_path / "customers_slow_query.json", _result())
    _write(tmp_path / "notes.json", {"note": "not a scenario result"})

    run_eval.write_summary(tmp_path)

    assert len(_rows((tmp_path / "summary.md").read_text())) == 1


def test_write_summary_skips_unparseable_and_non_dict_json(tmp_path):
    _write(tmp_path / "customers_slow_query.json", _result())
    (tmp_path / "broken.json").write_text("{not json")
    _write(tmp_path / "meta.json", [1, 2, 3])

    run_eval.write_summary(tmp_path)

    assert len(_rows((tmp_path / "summary.md").read_text())) == 1


def test_write_summary_keeps_error_rows(tmp_path):
    _write(tmp_path / "vets_down.json", {"scenario": "vets_down", "error": "boom"})

    run_eval.write_summary(tmp_path)

    assert "| vets_down | ERROR | - | - | - |" in (tmp_path / "summary.md").read_text()
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `python3 -m pytest tests/test_run_eval.py -v`
Expected: `test_write_summary_skips_judge_raw` fails with `KeyError: 'scenario'`; the other tests fail similarly or on the missing guard. `test_write_summary_keeps_error_rows` may already pass (it guards against regression).

- [ ] **Step 3: Implement the guard in `write_summary`**

In `scripts/run_eval.py`, replace the file-reading portion of the loop so it reads:

```python
    for jf in sorted(results_dir.glob("*.json")):
        if jf.name == "run.json" or jf.name.endswith("_judge_raw.json"):
            continue
        try:
            with open(jf) as f:
                r = json.load(f)
        except json.JSONDecodeError:
            continue
        if not isinstance(r, dict) or "scenario" not in r:
            continue
```

Leave the rest of `write_summary` (rows, table, aggregates) unchanged. The name skip runs before `json.load`, so an empty raw judge file is never parsed; the type/key guard covers unknown sidecars; the `except` covers malformed files.

- [ ] **Step 4: Run tests to verify they pass**

Run: `python3 -m pytest tests/test_run_eval.py -v`
Expected: 4 passed.

- [ ] **Step 5: Commit**

```bash
git add scripts/run_eval.py tests/test_run_eval.py
git commit -m "Skip auxiliary JSON files when writing eval summary"
```

- [ ] **Step 6: Live integration verification (requires the compose stack and CLIs)**

Only run this with the stack up (`./scripts/dev.sh up`) and a logged-in `claude` CLI on PATH:

```bash
./scripts/run-eval.sh --scenario customers_slow_query
```

Expected: exit 0, and `eval/results/<newest>/summary.md` contains exactly one `customers_slow_query` row (an ERROR/timeout row is still a valid row). Record the run id and paste the summary table in the completion report. If the stack is unavailable, state that this step was skipped and why.
