#!/usr/bin/env python3
"""bash-call-corpus.py — every unique Bash call from Claude Code session transcripts, as JSONL.

The unconstructed-data half of a guard change: a probe proves the cells its author thought of; this
corpus is what the guard will actually meet. Each output line is
    {"c": <command string>, "cwd": <the session cwd at that call, or null>, "proj": <project dir name>}
de-duplicated on the tool_use id, so a call replayed into several transcripts counts once.

    python3 -I scripts/bash-call-corpus.py [--days 60] [--root DIR] [--out FILE]

--root defaults to $DHX_TRANSCRIPT_ROOT, else ~/.ccs/shared/context-groups/default/projects (the
CCS shared store). Scan the SHARED root: the per-instance `projects/` dirs are symlinks into it, and
a walk rooted at one reports a false clean (measured 2026-08-23: 0 hits for strings that occur
1,775 times). Without CCS, ~/.claude/projects is the store.

Consumer: scripts/deny-reeval-corpus-diff.js. Exit 1 when the walk finds no transcript at all — an
empty corpus is a wrong root, never "no calls".
"""
import argparse, json, os, sys, time

ap = argparse.ArgumentParser(description='Every unique Bash call from Claude Code transcripts, as JSONL.')
ap.add_argument('--days', type=float, default=60)
ap.add_argument('--root', default=os.environ.get('DHX_TRANSCRIPT_ROOT') or
                os.path.expanduser('~/.ccs/shared/context-groups/default/projects'))
ap.add_argument('--out', default='bash-calls.jsonl')
a = ap.parse_args()

root = os.path.realpath(a.root)
cutoff = time.time() - a.days * 86400
files = []
for d, _, names in os.walk(root, followlinks=False):
    for n in names:
        if n.endswith('.jsonl'):
            p = os.path.join(d, n)
            try:
                if os.stat(p).st_mtime >= cutoff:
                    files.append(p)
            except OSError:
                pass
if not files:
    sys.exit(f'bash-call-corpus: no transcript (*.jsonl) under {root} in the last {a.days:g} days — wrong --root?')

seen, n = set(), 0
with open(a.out, 'w') as out:
    for f in files:
        proj = os.path.relpath(f, root).split(os.sep)[0]
        try:
            fh = open(f, errors='replace')
        except OSError:
            continue
        with fh:
            for line in fh:
                if '"Bash"' not in line:
                    continue
                try:
                    o = json.loads(line)
                except ValueError:
                    continue
                m = o.get('message')
                content = m.get('content') if isinstance(m, dict) else None
                if not isinstance(content, list):
                    continue
                for it in content:
                    if not (isinstance(it, dict) and it.get('type') == 'tool_use' and it.get('name') == 'Bash'):
                        continue
                    if it.get('id') in seen:
                        continue
                    seen.add(it.get('id'))
                    cmd = (it.get('input') or {}).get('command')
                    if isinstance(cmd, str):
                        out.write(json.dumps({'c': cmd, 'cwd': o.get('cwd'), 'proj': proj}) + '\n')
                        n += 1
print(f'{n} unique Bash calls from {len(files)} transcripts → {a.out}')
