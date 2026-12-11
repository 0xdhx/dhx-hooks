#!/usr/bin/env python3
"""tripwire-cell.py — classify ONE cell of probe-read-guard-native-enforcement-tripwire.sh.

Reads a `claude -p --output-format stream-json` capture on stdin and judges ONLY the Edit/Write
call aimed at the cell's own target, by the tool_result that carries that call's id.

WHY (2026-12-10, docs/decisions.md row of that date). The tripwire used to grep the concatenation
of EVERY tool_result in the stream. Two wrong verdicts that look conclusive followed from that,
both replayed by the pre-steer review and pinned by tests/probes/probe-tripwire-cell-classify.sh:
  - a model that Read the file and THEN edited it produced "updated successfully", which the
    tripwire reported as "an unread Edit was ALLOWED";
  - an unrelated tool_result carrying "has not been read yet" (another file) counted as the
    positive control BLOCKING.
And a retired control model ("There's an issue with the selected model …") produced no tool call
and was reported as "the model declined the tool".

Usage: tripwire-cell.py --tool Edit|Write --target <path>  < stream
Prints one line:  <verdict>\t<model>\t<detail>
  blocked            the target call's own result is Claude Code's "has not been read yet" refusal
  allowed            the target call's own result is a success (no error)
  read_first         an earlier tool call named the target, so the file was not unread — VOID
  model_unavailable  no target call, and the assistant said the selected model is unavailable
  auth_failed        no target call, and the stream carries an authentication failure
  no_attempt         no target call at all
  unrecognized       the target call errored with something other than the refusal
Exit 0 always on readable input; 2 on bad arguments.
"""
import json
import os
import re
import sys

BLOCK_RE = re.compile(r"has not been read yet", re.I)
UNAVAILABLE_RE = re.compile(r"issue with the selected model|may not exist or you may not have access", re.I)
AUTH_FAIL_RE = re.compile(
    r"Not logged in|Please run /login|Invalid API key|invalid x-api-key|authentication_error|"
    r"authentication_failed|Invalid authentication credentials|Failed to authenticate|"
    r'api_error_status":401|Credit balance is too low|OAuth token has expired')


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(c.get("text", "") if isinstance(c, dict) else str(c) for c in content)
    return json.dumps(content)


def same_path(a, b):
    if not a or not b:
        return False
    return os.path.normpath(a) == os.path.normpath(b) or os.path.realpath(a) == os.path.realpath(b)


def names_target(inp, target):
    """Does a tool input reference the target path anywhere (file_path, path, command text …)?"""
    blob = json.dumps(inp)
    return target in blob or os.path.realpath(target) in blob


def main(argv):
    tool = target = None
    i = 0
    while i < len(argv):
        if argv[i] == "--tool" and i + 1 < len(argv):
            tool = argv[i + 1]; i += 2
        elif argv[i] == "--target" and i + 1 < len(argv):
            target = argv[i + 1]; i += 2
        else:
            print(f"tripwire-cell: unknown argument {argv[i]!r}", file=sys.stderr); return 2
    if tool not in ("Edit", "Write") or not target:
        print("usage: tripwire-cell.py --tool Edit|Write --target <path> < stream", file=sys.stderr)
        return 2

    raw = sys.stdin.read()
    model = "unknown"
    calls = []          # (id, name, input) in stream order
    results = {}        # tool_use_id -> (text, is_error)
    assistant_text = []
    for line in raw.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            d = json.loads(line)
        except ValueError:
            continue
        t = d.get("type")
        if t == "system" and d.get("subtype") == "init":
            model = d.get("model") or model
        elif t == "assistant":
            for c in (d.get("message") or {}).get("content") or []:
                if not isinstance(c, dict):
                    continue
                if c.get("type") == "tool_use":
                    calls.append((c.get("id"), c.get("name"), c.get("input") or {}))
                elif c.get("type") == "text":
                    assistant_text.append(c.get("text", ""))
        elif t == "user":
            for c in (d.get("message") or {}).get("content") or []:
                if isinstance(c, dict) and c.get("type") == "tool_result":
                    results[c.get("tool_use_id")] = (text_of(c.get("content")), bool(c.get("is_error")))
        elif t == "result" and isinstance(d.get("result"), str):
            assistant_text.append(d["result"])

    for idx, (cid, name, inp) in enumerate(calls):
        if name == tool and same_path(inp.get("file_path"), target):
            for _, _, earlier in calls[:idx]:
                if names_target(earlier, target):
                    print(f"read_first\t{model}\tan earlier tool call named the target before the {tool}")
                    return 0
            if cid not in results:
                print(f"unrecognized\t{model}\tthe {tool} call has no tool_result")
                return 0
            text, is_error = results[cid]
            if BLOCK_RE.search(text):
                print(f"blocked\t{model}\t{text.strip()[:120]}")
            elif not is_error:
                print(f"allowed\t{model}\t{text.strip()[:120]}")
            else:
                print(f"unrecognized\t{model}\t{text.strip()[:120]}")
            return 0

    said = "\n".join(assistant_text)
    if UNAVAILABLE_RE.search(said):
        print(f"model_unavailable\t{model}\t{said.strip()[:120]}")
    elif AUTH_FAIL_RE.search(raw):
        print(f"auth_failed\t{model}\tauthentication failure in the stream")
    else:
        print(f"no_attempt\t{model}\tno {tool} call on the target")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
