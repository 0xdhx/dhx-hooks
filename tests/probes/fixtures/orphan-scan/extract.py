#!/usr/bin/env python3
"""extract.py — cut probe fixtures for probe-mini-orphan-guard.sh from live transcripts.

Not run by the probe (the probe never reads ~/.ccs). Kept so a fixture can be
re-cut, or a new shape added, with the same trimming:

  python3 -I tests/probes/fixtures/orphan-scan/extract.py <transcript.jsonl> <widget-line> <out.jsonl>

Writes the turn that holds the widget: the last human message before
<widget-line> through the widget's entry, cut after the AskUserQuestion block.
Kept: entry type, isMeta/isSidechain, timestamp, message.id, assistant text
blocks, tool_use name/id, and the widget's full input. Dropped or replaced: the
operator's prompt (a placeholder), thinking blocks, every other tool's input
(`{}`) and every tool_result body (`[elided]`) — the parser reads none of them,
and they are where file contents and secrets would sit. Private report paths in
kept text are rewritten to `private report <slug>` (see REPORT_REF).
"""
import json
import re
import sys

# The public mirror (scripts/sync-public-mirror.sh) publishes tests/probes/ but not reports/,
# and refuses a code line under tests/probes/ that names a private report. Kept text gets the
# same rewrite the mirror's Class G applies to comment lines. No sweep row in the corpus names
# a report, so no verdict moves (checked when the rule was added, 2026-10-13).
REPORT_REF = re.compile(r"(~/repos/[^/\s]+/|cross-repo/)?\breports/(done/)?([0-9-]+-[a-z0-9-]+)\.md\b")


def redact(text):
    return REPORT_REF.sub(r"private report \3", text)


def trim(entry, widget=False):
    out = {k: entry[k] for k in ("type", "isMeta", "isSidechain", "timestamp", "uuid") if k in entry}
    msg = entry.get("message") or {}
    c = msg.get("content")
    if entry.get("type") == "user":
        if isinstance(c, list) and any(isinstance(b, dict) and b.get("type") == "tool_result" for b in c):
            content = [{"type": "tool_result", "tool_use_id": b.get("tool_use_id"), "content": "[elided]"}
                       for b in c if isinstance(b, dict) and b.get("type") == "tool_result"]
        elif entry.get("isMeta"):
            content = [{"type": "text", "text": "[meta elided]"}]
        else:
            content = "[operator prompt elided]"
        out["message"] = {"role": "user", "content": content}
        return out
    blocks = []
    for b in c if isinstance(c, list) else []:
        if not isinstance(b, dict):
            continue
        if b.get("type") == "text":
            blocks.append({"type": "text", "text": redact(b.get("text", ""))})
        elif b.get("type") == "tool_use":
            ask = b.get("name") == "AskUserQuestion"
            blocks.append({"type": "tool_use", "id": b.get("id"), "name": b.get("name"),
                           "input": b.get("input") if ask else {}})
            if ask and widget:
                break
    out["message"] = {"role": "assistant", "id": msg.get("id"), "content": blocks}
    return out


def is_human(e):
    if e.get("type") != "user" or e.get("isMeta") or e.get("isSidechain"):
        return False
    c = (e.get("message") or {}).get("content")
    if isinstance(c, str):
        return True
    if isinstance(c, list):
        kinds = {b.get("type") for b in c if isinstance(b, dict)}
        return "text" in kinds and "tool_result" not in kinds
    return False


def main(src, line, dst):
    line = int(line)
    turn = []
    with open(src, "rb") as f:
        for i, raw in enumerate(f, 1):
            if i > line:
                break
            try:
                e = json.loads(raw)
            except ValueError:
                continue
            if not isinstance(e, dict) or e.get("isSidechain") or e.get("type") not in ("user", "assistant"):
                continue
            if is_human(e):
                turn = [e]
            elif turn:
                turn.append(e)
    with open(dst, "w") as out:
        for n, e in enumerate(turn):
            out.write(json.dumps(trim(e, widget=(n == len(turn) - 1)), ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main(*sys.argv[1:4])
