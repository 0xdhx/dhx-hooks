#!/usr/bin/env python3
"""cc-bash-asks.py — read the bypass-mode Bash ask log that dhx/dhx-bash-rm-prompt-deny.sh writes.

WHY (docs/decisions.md 2026-12-12 ask-log row; .planning/backlog/shipped/2026-12-10-permission-prompt-
observer-for-compiled-cc-builds.md): Claude Code builds from 2.1.339 on are compiled ahead of time, so no
static read can see a release that starts stopping common Bash commands for confirmation in bypass mode
(2.1.322 did: 40 asks in 48 h, two background subagents waiting 513 and 508 min). The PermissionRequest:Bash
hook logs every such ask; this script turns the log into the hourly volume check and a local listing.

  verdict        the posture check cc-bash-ask-volume (scripts/dhx-posture-watch.sh), under its contract:
                 exit 0 silent = under the threshold; exit 0 with stdout = over it (line 1 the title);
                 exit 3 = coverage incomplete (a .drops line, a rotation that lost rows, or an unreadable
                 or malformed log inside the window) — an open alert stays open; exit 4 = no threshold set
                 yet (unmeasured: logs only). The alert text carries the threshold and the listing
                 command, never the count and never command text: its hub key does not move as the
                 count moves, and the body reaches the phone (hub route normal-alert-push).
  list [--hours H]       the window's rows, newest last, with a per-build / subagent / card breakdown and
                 each command resolved from its transcript by sha256 (local terminal only).
  lookup <id>    one row's full command, from its transcript; a missing or ambiguous match is said so,
                 never guessed. A missing transcript line is retried on every later run (nothing cached).
  summary [--days N]     asks per day, for setting the threshold.

Files: the log (DHX_BASH_ASK_LOG, default ${XDG_STATE_HOME:-~/.local/state}/dhx/bash-asks.jsonl), its
rotated generation <log>.1 and its <log>.drops; the threshold config/cc-bash-ask-volume.json beside this
script's checkout (DHX_BASH_ASK_VOLUME_CONFIG). Seam: DHX_BASH_ASKS_NOW (epoch seconds). Read-only.
Probe: tests/probes/probe-posture-watch.sh (the volume check under the watcher).
"""
import hashlib
import json
import os
import sys
import time
from collections import Counter

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))


def log_path():
    p = os.environ.get('DHX_BASH_ASK_LOG')
    if p:
        return p
    state = os.environ.get('XDG_STATE_HOME') or os.path.join(os.path.expanduser('~'), '.local', 'state')
    return os.path.join(state, 'dhx', 'bash-asks.jsonl')


def now_ms():
    n = os.environ.get('DHX_BASH_ASKS_NOW')
    return int(float(n) * 1000) if n else int(time.time() * 1000)


class Coverage(Exception):
    pass


def read_file(path, start_ms, problems):
    """Rows with ts >= start_ms from one file; appends coverage problems inside the window."""
    rows = []
    try:
        fh = open(path, encoding='utf-8', errors='replace')
    except FileNotFoundError:
        return rows, None
    except OSError as e:
        problems.append(f'{path} unreadable: {e.strerror}')
        return rows, None
    first = None
    with fh:
        for n, line in enumerate(fh, 1):
            line = line.strip()
            if not line:
                continue
            try:
                r = json.loads(line)
            except ValueError:
                problems.append(f'{path}:{n} malformed row')
                continue
            if not isinstance(r, dict) or not isinstance(r.get('ts'), (int, float)):
                problems.append(f'{path}:{n} row without a timestamp')
                continue
            if first is None:
                first = r
            if r['ts'] >= start_ms and not r.get('rotated'):
                rows.append(r)
    return rows, first


def window(hours):
    end = now_ms()
    start = end - int(hours * 3600 * 1000)
    log = log_path()
    problems = []
    old, old_first = read_file(log + '.1', start, problems)
    new, new_first = read_file(log, start, problems)
    # Rows lost to rotation: the oldest generation still on disk opens with a rotation inside the window.
    oldest = old_first if old_first is not None else new_first
    if oldest is not None and oldest.get('rotated') and oldest['ts'] > start:
        problems.append('rows rotated away inside the window (two rotations since its start)')
    drops, _ = read_file(log + '.drops', start, [])
    if drops:
        problems.append(f'{len(drops)} row(s) could not be appended inside the window ({log}.drops)')
    return old + new, problems


def load_config():
    p = os.environ.get('DHX_BASH_ASK_VOLUME_CONFIG') or os.path.join(ROOT, 'config', 'cc-bash-ask-volume.json')
    with open(p) as f:
        c = json.load(f)
    hours = c.get('window_hours', 48)
    thr = c.get('threshold')
    if not isinstance(hours, (int, float)) or hours <= 0:
        raise ValueError('window_hours must be a positive number')
    if thr is not None and (not isinstance(thr, int) or isinstance(thr, bool) or thr < 1):
        raise ValueError('threshold must be null or a positive integer')
    return hours, thr


def cmd_verdict():
    try:
        hours, thr = load_config()
    except (OSError, ValueError) as e:
        print(f'cc-bash-ask-volume: config unreadable: {e}', file=sys.stderr)
        return 3
    rows, problems = window(hours)
    if problems:
        print('cc-bash-ask-volume: coverage incomplete: ' + '; '.join(problems[:3]), file=sys.stderr)
        return 3
    if thr is None:
        print(f'cc-bash-ask-volume: no threshold set; {len(rows)} ask(s) in the last {hours:g} h '
              '(config/cc-bash-ask-volume.json)', file=sys.stderr)
        return 4
    if len(rows) >= thr:
        print(f'⚠ Claude Code stopped at least {thr} Bash commands for confirmation in {hours:g} h')
        print(f'In bypass mode, the {hours:g}-hour count of Bash confirmation requests reached the threshold '
              f'({thr}, config/cc-bash-ask-volume.json). A release may have widened a check (the 2.1.322 '
              'pattern), or the work was unusually Bash-heavy.')
        print('List them: python3 ~/.local/share/dhx-guards/current/scripts/cc-bash-asks.py list')
    return 0


def transcript_for(row):
    t = row.get('transcript')
    if not isinstance(t, str) or not t:
        return None
    a = row.get('agent_id')
    if isinstance(a, str) and a:
        base = t[:-6] if t.endswith('.jsonl') else t
        return os.path.join(base, 'subagents', f'agent-{a}.jsonl')
    return t


def resolve(row):
    """(text or None, note) — the command whose sha256 matches, read from the row's transcript."""
    sha = row.get('sha256')
    path = transcript_for(row)
    if not sha or not path:
        return None, 'no hash or transcript in the row'
    try:
        fh = open(path, encoding='utf-8', errors='replace')
    except OSError:
        return None, f'transcript missing: {path}'
    found = {}
    with fh:
        for line in fh:
            if '"tool_use"' not in line:
                continue
            try:
                r = json.loads(line)
            except ValueError:
                continue
            msg = r.get('message') if isinstance(r, dict) else None
            content = msg.get('content') if isinstance(msg, dict) else None
            if not isinstance(content, list):
                continue
            for c in content:
                if isinstance(c, dict) and c.get('type') == 'tool_use' and c.get('name') in ('Bash', 'Monitor'):
                    cmd = (c.get('input') or {}).get('command')
                    if isinstance(cmd, str) and hashlib.sha256(cmd.encode('utf-8', 'surrogatepass')).hexdigest() == sha:
                        found[c.get('id')] = cmd
    if not found:
        return None, 'no matching command in the transcript yet (retried on the next run)'
    texts = set(found.values())
    if len(texts) > 1:
        return None, 'ambiguous: several different commands share the hash'
    note = '' if len(found) == 1 else f'{len(found)} identical calls; text is exact, the occurrence is not'
    return texts.pop(), note


def fmt_ts(ms):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(ms / 1000))


def cmd_list(argv):
    hours = 48.0
    if len(argv) >= 2 and argv[0] == '--hours':
        hours = float(argv[1])
    rows, problems = window(hours)
    for p in problems:
        print(f'coverage: {p}')
    print(f'{len(rows)} ask(s) in the last {hours:g} h')
    for label, key in (('build', lambda r: r.get('ver')),
                       ('thread', lambda r: 'subagent' if r.get('agent_id') else 'main'),
                       ('card', lambda r: r.get('card'))):
        print(f'  by {label}: ' + ', '.join(f'{k} {v}' for k, v in sorted(Counter(map(key, rows)).items(), key=str)))
    for r in rows:
        text, note = resolve(r)
        shown = (text.replace('\n', ' ⏎ ')[:140] if text else f'[{note}]')
        print(f"{r.get('id', '?')[:8]} {fmt_ts(r['ts'])} {r.get('ver')} "
              f"{'sub' if r.get('agent_id') else 'main'} {r.get('card')} sugg={r.get('sugg')} "
              f"{','.join(r.get('feats') or [])}\n    {shown}")
    return 0


def cmd_lookup(argv):
    if not argv:
        print('usage: cc-bash-asks.py lookup <id-prefix>', file=sys.stderr)
        return 64
    rows, _ = window(24 * 3650)
    hits = [r for r in rows if str(r.get('id', '')).startswith(argv[0])]
    if len(hits) != 1:
        print(f'{len(hits)} rows match {argv[0]!r}', file=sys.stderr)
        return 1
    text, note = resolve(hits[0])
    if text is None:
        print(note, file=sys.stderr)
        return 1
    sys.stdout.write(text + ('\n' if not text.endswith('\n') else ''))
    if note:
        print(f'({note})', file=sys.stderr)
    return 0


def cmd_summary(argv):
    days = 14
    if len(argv) >= 2 and argv[0] == '--days':
        days = int(argv[1])
    rows, problems = window(days * 24)
    for p in problems:
        print(f'coverage: {p}')
    per = Counter(time.strftime('%Y-%m-%d', time.gmtime(r['ts'] / 1000)) for r in rows)
    for d in sorted(per):
        print(f'{d} {per[d]}')
    if rows:
        print(f'total {len(rows)} over {days} days; max 48 h window: {max_window(rows)}')
    return 0


def max_window(rows):
    ts = sorted(r['ts'] for r in rows)
    best, j = 0, 0
    for i, t in enumerate(ts):
        while ts[j] < t - 48 * 3600 * 1000:
            j += 1
        best = max(best, i - j + 1)
    return best


def main(argv):
    if not argv:
        print((__doc__ or '').split('\n\n')[0], file=sys.stderr)
        return 64
    cmd, rest = argv[0], argv[1:]
    if cmd == 'verdict':
        return cmd_verdict()
    if cmd == 'list':
        return cmd_list(rest)
    if cmd == 'lookup':
        return cmd_lookup(rest)
    if cmd == 'summary':
        return cmd_summary(rest)
    print(f'unknown command {cmd!r}', file=sys.stderr)
    return 64


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
