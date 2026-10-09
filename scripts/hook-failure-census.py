#!/usr/bin/env python3
"""hook-failure-census.py — per-hook failure census from Claude Code session transcripts.

Counts, per hook command and over a time window, every failure that a hook's
`onFailure: "block"` (CC 2.1.295+) would turn into a denial, plus the tool-call
denominators to rate them against. Read-only; no spend.

What the transcripts record (measured 2026-10-09, CC 2.1.295 — see
reports/2026-10-09-onfailure-block-measurements/README.md):
  - `hook_cancelled`          a timeout (timedOut:true) — ALWAYS written, with `command`
  - `hook_non_blocking_error` exit 1/3/127…, or exit 0 with invalid hook JSON — ALWAYS written
  - `hook_success`            ONLY when the hook printed stdout. A silent exit-0 guard leaves
                              no record, so success counts are NOT call counts: rate failures
                              against the matched tool's tool_use count instead (--tools).
  - a denial made BY onFailure:"block" leaves NO hook_* attachment at all; it survives only
    as tool_result text `blocking because onFailure is "block"`. Counted as `onfailure_block`.
Records are deduplicated on (toolUseID, command, type, hookName): resumed and forked
sessions copy earlier lines into new files.

usage:
  hook-failure-census.py [--root DIR] [--since ISO] [--until ISO] [--event PreToolUse]
                         [--tools Bash,Read,...]
Defaults: the SHARED transcript root (the per-instance projects/ dirs are symlinks — a scan
rooted there traverses nothing), the last 30 days, PreToolUse.
"""
import argparse, collections, datetime as dt, json, os, re, subprocess, sys

SHARED = os.path.expanduser("~/.ccs/shared/context-groups/default/projects")
HOOK_RE = r'"type":"hook_(non_blocking_error|cancelled|blocking_error|success)"'
TOOLUSE_RE = r'"type":"tool_use","id":"(toolu_[A-Za-z0-9]+)","name":"([A-Za-z_]+)"'
BLOCK_TXT = 'blocking because onFailure is \\"block\\"'


def files(root, days):
    cutoff = dt.datetime.now().timestamp() - days * 86400
    for d, _, fs in os.walk(root, followlinks=True):
        for f in fs:
            p = os.path.join(d, f)
            if f.endswith(".jsonl") and os.path.getmtime(p) >= cutoff:
                yield p


def rg_lines(paths, pattern, fixed=False):
    """Matching full lines. -a: some transcripts carry NUL bytes and rg skips them silently."""
    cmd = ["rg", "-a", "--no-filename", "--no-messages"] + (["-F"] if fixed else []) + ["-e", pattern, "--"]
    paths = list(paths)
    for i in range(0, len(paths), 500):
        out = subprocess.run(cmd + paths[i:i + 500], capture_output=True, text=True, errors="replace")
        yield from out.stdout.splitlines()


def name(cmd):
    if not cmd:
        return "<no command field>"
    if cmd.startswith("http"):
        return "http:" + re.sub(r":\d+", "", cmd)
    m = re.findall(r"([\w.-]+\.(?:sh|js|py|cjs|mjs))", cmd)
    return m[-1] if m else "inline:" + cmd[:40]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=SHARED)
    now = dt.datetime.now(dt.timezone.utc)
    ap.add_argument("--since", default=(now - dt.timedelta(days=30)).strftime("%Y-%m-%dT%H:%M"))
    ap.add_argument("--until", default="9999")
    ap.add_argument("--event", default="PreToolUse")
    ap.add_argument("--tools", default="Bash,Read,Grep,Edit,Write,MultiEdit,Agent,Task,Skill")
    a = ap.parse_args()
    days = (now - dt.datetime.fromisoformat(a.since[:16] + "+00:00")).days + 2
    paths = list(files(a.root, days))
    if not paths:
        sys.exit(f"no transcripts under {a.root} — a symlinked root needs the shared path")

    fails = collections.defaultdict(collections.Counter)
    seen = set()
    for line in rg_lines(paths, HOOK_RE):
        try:
            o = json.loads(line)
        except ValueError:
            continue
        at = o.get("attachment") or {}
        ts = o.get("timestamp") or ""
        if at.get("hookEvent") != a.event or not (a.since <= ts < a.until):
            continue
        key = (at.get("toolUseID"), at.get("command"), at.get("type"), at.get("hookName"))
        if key in seen:
            continue
        seen.add(key)
        t, n = at["type"], name(at.get("command"))
        if t == "hook_success":
            continue
        if t == "hook_cancelled":
            k = "timeout" if at.get("timedOut") else "cancelled"
        elif t == "hook_non_blocking_error":
            bad = "validation failed" in (at.get("stderr") or "")
            k = f"exit{at.get('exitCode')}" + ("/badjson" if bad else "")
        else:
            k = t
        fails[n][k] += 1

    blocked = collections.Counter()
    seen_b = set()
    for line in rg_lines(paths, BLOCK_TXT, fixed=True):
        try:
            o = json.loads(line)
        except ValueError:
            continue
        ts = o.get("timestamp") or ""
        if not (a.since <= ts < a.until):
            continue
        for c in (o.get("message") or {}).get("content") or []:
            if not (isinstance(c, dict) and c.get("type") == "tool_result" and c.get("is_error")):
                continue
            body = c.get("content")
            if isinstance(body, list):
                body = "".join(b.get("text", "") for b in body if isinstance(b, dict))
            if c.get("tool_use_id") not in seen_b and isinstance(body, str):
                # Anchored: a transcript that merely QUOTES this text (a jq dump, a doc) must not count.
                m = re.match(r"[A-Za-z]+:[\w|]+ hook error: \[([^\]]*)\]: (failed|timed out); "
                             r"blocking because onFailure", body)
                if m:
                    seen_b.add(c.get("tool_use_id"))
                    blocked[(name(m.group(1)), m.group(2))] += 1

    # Denominators: -o keeps only the ids and the line's timestamp (a Write's tool_use line
    # carries the whole file), grouped back per file:line.
    tools = set(a.tools.split(","))
    calls, tseen = collections.Counter(), set()
    ts_of: dict = {}
    uses_of = collections.defaultdict(list)
    cmd = ["rg", "-a", "-n", "--with-filename", "--no-messages", "-o",
           "-e", r'"timestamp":"[^"]+"', "-e", TOOLUSE_RE, "--"]
    for i in range(0, len(paths), 500):
        out = subprocess.run(cmd + paths[i:i + 500], capture_output=True, text=True, errors="replace")
        for row in out.stdout.splitlines():
            f, ln, frag = row.split(":", 2)
            mt = re.match(r'"timestamp":"([^"]+)"', frag)
            if mt:
                ts_of.setdefault((f, ln), mt.group(1))
            else:
                mu = re.match(TOOLUSE_RE, frag)
                if mu:
                    uses_of[(f, ln)].append(mu.groups())
    for k, uses in uses_of.items():
        ts = ts_of.get(k)
        if not ts or not (a.since <= ts < a.until):
            continue
        for tid, tool in uses:
            if tool in tools and tid not in tseen:
                tseen.add(tid)
                calls[tool] += 1

    print(f"# window {a.since} .. {a.until}  event {a.event}  files {len(paths)}  root {a.root}")
    print("# tool calls: " + "  ".join(f"{k}={v}" for k, v in calls.most_common()))
    print("hook\tfailures\tby_kind")
    for n, c in sorted(fails.items(), key=lambda x: -sum(x[1].values())):
        print(f"{n}\t{sum(c.values())}\t{dict(c)}")
    if blocked:
        print("# denials made by onFailure:block (tool_result text; no hook_* attachment exists)")
        for (n, k), v in blocked.most_common():
            print(f"{n}\t{v}\t{{'onfailure_block/{k}': {v}}}")


if __name__ == "__main__":
    main()
