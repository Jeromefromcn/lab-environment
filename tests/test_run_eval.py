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
    _write(tmp_path / "meta.json", 42)

    run_eval.write_summary(tmp_path)

    assert len(_rows((tmp_path / "summary.md").read_text())) == 1


def test_write_summary_tolerates_invalid_utf8_and_directory(tmp_path):
    _write(tmp_path / "customers_slow_query.json", _result())
    (tmp_path / "weird.json").write_bytes(b"\xff\xfe")
    (tmp_path / "dir.json").mkdir()

    run_eval.write_summary(tmp_path)

    assert len(_rows((tmp_path / "summary.md").read_text())) == 1


def test_write_summary_tolerates_non_dict_verdict(tmp_path):
    _write(tmp_path / "customers_slow_query.json", _result(verdict="not a dict"))

    run_eval.write_summary(tmp_path)

    rows = _rows((tmp_path / "summary.md").read_text())
    assert len(rows) == 1
    assert "| ? |" in rows[0]


def test_write_summary_keeps_error_rows(tmp_path):
    _write(tmp_path / "vets_down.json", {"scenario": "vets_down", "error": "boom"})

    run_eval.write_summary(tmp_path)

    assert "| vets_down | ERROR | - | - | - |" in (tmp_path / "summary.md").read_text()


def test_write_summary_keeps_is_error_rows(tmp_path):
    _write(tmp_path / "customers_slow_query.json", _result(is_error=True))

    run_eval.write_summary(tmp_path)

    assert "| customers_slow_query | ERROR | - | - | - |" in (tmp_path / "summary.md").read_text()


def test_resolve_mcp_config_defaults_to_committed_file():
    assert run_eval.resolve_mcp_config("") == run_eval.MCP_CONFIG_PATH


def test_resolve_mcp_config_writes_custom_url():
    path = run_eval.resolve_mcp_config("http://100.64.0.5:8865/mcp")
    try:
        cfg = json.loads(path.read_text())
        server = cfg["mcpServers"]["ops-toolkit"]
        assert server["type"] == "http"
        assert server["url"] == "http://100.64.0.5:8865/mcp"
    finally:
        path.unlink()


def test_run_agent_passes_mcp_config(monkeypatch):
    seen = {}

    class _Proc:
        stdout = ""
        stderr = ""
        returncode = 0

    def fake_isolated(argv, timeout_s):
        seen["argv"] = argv
        return _Proc()

    monkeypatch.setattr(run_eval, "_run_claude_isolated", fake_isolated)
    run_eval.run_agent("symptom", mcp_config=run_eval.MCP_CONFIG_PATH)
    argv = seen["argv"]
    assert argv[argv.index("--mcp-config") + 1] == str(run_eval.MCP_CONFIG_PATH)
