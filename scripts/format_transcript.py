#!/usr/bin/env python3
"""Converts a raw `claude -p --output-format stream-json` transcript
(eval/results/<run-id>/<scenario>_raw.jsonl, written by run_eval.py) into a
readable text transcript: one section per assistant message/tool call/tool
result, in order, instead of one dense JSON object per line.

Usage: scripts/format_transcript.py <path-to-raw.jsonl> [output.txt]
Prints to stdout if no output path is given.
"""
import json
import sys


def format_transcript(raw_jsonl_text):
    out = []
    for line in raw_jsonl_text.splitlines():
        line = line.strip()
        if not line:
            continue
        obj = json.loads(line)
        t = obj.get("type")
        if t in ("system", "rate_limit_event"):
            continue
        if t == "assistant":
            for c in obj.get("message", {}).get("content", []):
                if c.get("type") == "text":
                    out.append("=== ASSISTANT (text) ===")
                    out.append(c["text"])
                    out.append("")
                elif c.get("type") == "tool_use":
                    out.append(f"=== ASSISTANT (tool_use: {c.get('name')}) ===")
                    out.append(json.dumps(c.get("input", {}), indent=2, ensure_ascii=False))
                    out.append("")
                elif c.get("type") == "thinking":
                    thinking = c.get("thinking", "")
                    if thinking:
                        out.append("=== ASSISTANT (thinking) ===")
                        out.append(thinking)
                        out.append("")
        elif t == "user":
            for c in obj.get("message", {}).get("content", []):
                if c.get("type") == "tool_result":
                    content = c.get("content")
                    if isinstance(content, list):
                        text = "\n".join(
                            item.get("text", "") for item in content if item.get("type") == "text"
                        )
                    else:
                        text = str(content)
                    out.append("=== TOOL RESULT ===")
                    out.append(text)
                    out.append("")
        elif t == "result":
            out.append("=== FINAL RESULT ===")
            out.append(json.dumps(obj, indent=2, ensure_ascii=False))
            out.append("")

    return "\n".join(out)


def main():
    if len(sys.argv) < 2:
        print(f"Usage: {sys.argv[0]} <path-to-raw.jsonl> [output.txt]", file=sys.stderr)
        sys.exit(1)

    with open(sys.argv[1]) as f:
        transcript = format_transcript(f.read())

    if len(sys.argv) >= 3:
        with open(sys.argv[2], "w") as f:
            f.write(transcript)
        print(f"Wrote {sys.argv[2]}")
    else:
        print(transcript)


if __name__ == "__main__":
    main()
