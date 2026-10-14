#!/usr/bin/env python3
"""orphan-scan-replay.py — replay the mini-widget orphan parser over transcripts.

Runs dhx/dhx_orphan_scan.check() — the transcript-era verdict, on the same
route grammar the `--register` helper validates with — on every main-thread
AskUserQuestion call in the given transcripts, over the window from the last
human message up to the widget. Since 2026-10-14 the hook itself reads only
registered records (HP-090), so this sees only briefs whose text a transcript
kept; it is a corpus audit, not the hook's view. A widget whose
`tool_use` id was already seen (a copied history repeats its parent's lines) is
counted once.

Usage:
  scripts/orphan-scan-replay.py [--since ISO] [--until ISO] [--all] [--json] PATH...
  scripts/orphan-scan-replay.py --corpus [--since ISO] ...

  PATH       a .jsonl transcript, or a file listing transcript paths (one per line)
  --corpus   every *.jsonl under ~/.ccs/shared/context-groups/default/projects
             that mentions AskUserQuestion (the root may be a symlink; it is
             walked from its resolved path)
  --since/--until  bound on the widget entry's timestamp (string compare, UTC Z)
  --all      print every checked widget, not only flags
  --json     one JSON object per printed widget

Output: `checked N flagged M (skip S nosweep W unparseable U)`, then one line per
flagged widget: session prefix, JSONL line, time, widget F-ids, routed F-ids,
orphans, and whether the brief's orphan-scan line claimed 0.
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "dhx"))
import dhx_orphan_scan as scan  # noqa: E402

CORPUS = os.path.expanduser("~/.ccs/shared/context-groups/default/projects")


def corpus_files():
    root = os.path.realpath(CORPUS)
    for d, _, files in os.walk(root):
        for name in files:
            if name.endswith(".jsonl"):
                p = os.path.join(d, name)
                try:
                    with open(p, "rb") as f:
                        if any(b"AskUserQuestion" in line for line in f):
                            yield p
                except OSError:
                    continue


def expand(paths):
    for p in paths:
        if p.endswith(".jsonl"):
            yield p
        else:
            with open(p) as f:
                for line in f:
                    if line.strip():
                        yield line.strip()


def replay(path, since, until, seen):
    texts = []
    with open(path, "rb") as f:
        for lineno, raw in enumerate(f, 1):
            try:
                entry = json.loads(raw)
            except ValueError:
                continue
            if not isinstance(entry, dict):
                continue
            if scan.is_human(entry):
                texts = []
                continue
            for b in scan.assistant_blocks(entry):
                if b.get("type") == "text" and isinstance(b.get("text"), str):
                    texts.append(b["text"])
                elif b.get("type") == "tool_use" and b.get("name") == "AskUserQuestion":
                    ts = entry.get("timestamp") or ""
                    if (since and ts < since) or (until and ts > until):
                        continue
                    key = b.get("id") or "%s:%d" % (path, lineno)
                    if key in seen:
                        continue
                    seen.add(key)
                    yield lineno, ts, scan.check(list(texts), b.get("input"))


def main(argv):
    args = {"since": "2026-10-09T07:11", "until": None, "all": False, "json": False, "corpus": False}
    paths = []
    it = iter(argv)
    for a in it:
        if a in ("--since", "--until"):
            args[a[2:]] = next(it)
        elif a in ("--all", "--json", "--corpus"):
            args[a[2:]] = True
        else:
            paths.append(a)
    files = list(corpus_files()) if args["corpus"] else []
    files += list(expand(paths))
    seen, counts, flagged, rows = set(), {}, 0, []
    for path in sorted(set(files)):
        for lineno, ts, r in replay(path, args["since"], args["until"], seen):
            counts[r.verdict] = counts.get(r.verdict, 0) + 1
            if r.verdict == scan.ORPHANS:
                flagged += 1
            if r.verdict == scan.ORPHANS or args["all"]:
                rows.append((os.path.basename(path)[:8], lineno, ts[:16], r))
    checked = counts.get(scan.OK, 0) + flagged
    print("checked %d flagged %d (skip %d nosweep %d unparseable %d)" % (
        checked, flagged, counts.get(scan.SKIP, 0), counts.get(scan.NOSWEEP, 0), counts.get(scan.UNPARSEABLE, 0)))
    for sess, lineno, ts, r in rows:
        if args["json"]:
            print(json.dumps(dict(session=sess, line=lineno, ts=ts, **r.as_dict())))
        else:
            print(sess, lineno, ts, r.verdict, r.fids, r.routed, r.orphans,
                  "scan-says-0" if r.scan_says_zero else "-", r.detail)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
