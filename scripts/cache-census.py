#!/usr/bin/env python3
"""cache-census.py — the hourly count of ~/.cache/dhx, its bound, and the delegate-run prune (2026-11-21,
SessionStart latency brief, operator rulings F5 "Prune after run closeout" and F6 "Ceiling plus growth
budget").

The posture timer (scripts/dhx-posture-watch.sh) runs `check` every hour as its `cache-census` check:
  1. prune: `quick-run prune --days 14` (skills; deletes delegate runs 14 days after their closeout record
     and reports open runs, never deleting those). Absent tool → skipped and recorded.
  2. count: one walk of the cache that never follows a link (a symbolic link is one entry, as
     `find ~/.cache/dhx | wc -l` counts it): the total; each top-level directory; and each run directory
     under quick-delegate/ as its own scratch unit (the quick-delegate directory itself then counts only
     what is not a run directory). Top-level files count toward the total only.
  3. judge, against state the operator set (nothing is judged before it exists):
       baseline   new top-level directories since the baseline → reported, except names a known
                  producer mints once per run (KNOWN_TOP: the GSD installer's symlink snapshots)
       limits     total over the ceiling → breach; scratch growth over the budget → breach
     Growth counts only growth: per baseline unit with the same identity, max(0, now - baseline); a unit
     that is new or whose identity changed counts in full; a removed or shrunk unit earns no credit.
     Growth measures what is LEFT BEHIND, so a live delegate run is out of it (operator pick 2026-11-24,
     "Exclude live runs from growth"): a run directory with no run-closed.json whose newest mtime is under
     LIVE_IDLE_DAYS old (quick-run's own idle_days definition). The total and the ceiling still count
     it, so a runaway live writer still breaches.
     A traversal error (an unreadable directory) makes the verdict unknown: exit 3, never "healthy".
  Verdict contract (the posture timer's): exit 0 + no stdout = healthy; exit 0 + stdout = a bad state,
  line 1 its title; any other exit = could not decide. The alert text names the breached limits and the
  new directory names but never the hourly count, so one standing breach keeps one alert key (the timer
  fires once per distinct text).

State, outside the counted root: ${DHX_CACHE_CENSUS_STATE:-~/.local/state/dhx/cache-census}/
  latest.json  this run's counts and verdict      history.jsonl  one line per run, 45 days kept
  baseline.json  `baseline --write` (operator-run) limits.json  `set-limits` (the operator's numbers)
  prune.log    the prune's summary line per run

Usage:
  cache-census.py check                 the hourly pass (above)
  cache-census.py count                 count and print; no prune, no state written
  cache-census.py baseline [--write]    show (or record) a complete no-follow baseline of the units
  cache-census.py set-limits --ceiling N --growth N --source TEXT   record the operator's limits
  cache-census.py accept NAME...        take new top-level directories into the baseline at today's count
  cache-census.py report [--days 7]     totals and growth against the limits, with the highest hourly readings
Env (probe seams): DHX_CACHE_CENSUS_ROOT (default ~/.cache/dhx), DHX_CACHE_CENSUS_STATE,
DHX_QUICK_RUN (the prune tool; default ~/.claude/dhx-tools/quick-run; "none" disables).
Probe: tests/probes/probe-cache-census.sh.
"""
import calendar, fnmatch, json, os, subprocess, sys, time

ROOT = os.environ.get('DHX_CACHE_CENSUS_ROOT') or os.path.expanduser('~/.cache/dhx')
STATE = os.environ.get('DHX_CACHE_CENSUS_STATE') or os.path.expanduser('~/.local/state/dhx/cache-census')
QUICK_RUN = os.environ.get('DHX_QUICK_RUN') or os.path.expanduser('~/.claude/dhx-tools/quick-run')
QD = 'quick-delegate'
HISTORY_DAYS = 45
LIVE_IDLE_DAYS = 3
# Top-level names a known producer mints once per run, so "new since the baseline" is its normal state.
# gsd-install-<ts>.symlink-guard: the skills GSD installer's pre-install symlink snapshot; its next
# post-install check reads the newest one (skills scripts/lib/forks.sh, SYMCLOB-01), so it is kept.
KNOWN_TOP = ('gsd-install-*.symlink-guard',)


class TraversalError(Exception):
    pass


def count_tree(path, strict, newest=None):
    """Entries under and including path, links never followed. strict: an unreadable dir raises.
    newest: a one-item list that receives the newest lstat mtime seen (path included); an entry that
    vanishes before its stat is skipped for the mtime only."""
    n = 1
    stack = [path]
    if newest is not None:
        newest[0] = max(newest[0], os.lstat(path).st_mtime)
    while stack:
        d = stack.pop()
        try:
            it = os.scandir(d)
        except OSError as e:
            if strict:
                raise TraversalError(f'{d}: {e.strerror}')
            continue
        with it:
            for e in it:
                n += 1
                if newest is not None:
                    try:
                        newest[0] = max(newest[0], e.stat(follow_symlinks=False).st_mtime)
                    except FileNotFoundError:
                        pass
                try:
                    if e.is_dir(follow_symlinks=False):
                        stack.append(e.path)
                except OSError as err:
                    if strict:
                        raise TraversalError(f'{e.path}: {err.strerror}')
    return n


def ident(path):
    s = os.lstat(path)
    return f'{s.st_dev}:{s.st_ino}'


def census():
    """{'total', 'units': {name: {'entries', 'id'}}, 'files'} — units are top-level dirs and run dirs."""
    if not os.path.lexists(ROOT):  # nothing to count (a fresh machine): healthy at zero, not unknown
        return {'total': 0, 'files': 0, 'units': {}}
    if not os.path.isdir(ROOT) or os.path.islink(ROOT):
        raise TraversalError(f'{ROOT}: not a directory')
    total, files, units = 1, 0, {}
    try:
        top = list(os.scandir(ROOT))
    except OSError as e:
        raise TraversalError(f'{ROOT}: {e.strerror}')
    for e in top:
        if not e.is_dir(follow_symlinks=False):
            total += 1
            files += 1
            continue
        if e.name == QD:
            own = 1
            try:
                sub = list(os.scandir(e.path))
            except OSError as err:
                raise TraversalError(f'{e.path}: {err.strerror}')
            for r in sub:
                if r.is_dir(follow_symlinks=False) and not r.name.startswith('.'):
                    m = [0.0]
                    c = count_tree(r.path, True, m)
                    u = {'entries': c, 'id': ident(r.path)}
                    if not os.path.lexists(os.path.join(r.path, 'run-closed.json')) \
                            and time.time() - m[0] < LIVE_IDLE_DAYS * 86400:
                        u['live'] = True
                    units[f'{QD}/{r.name}'] = u
                    total += c
                elif r.is_dir(follow_symlinks=False):
                    c = count_tree(r.path, True)
                    own += c
                else:
                    own += 1
            units[QD] = {'entries': own, 'id': ident(e.path)}
            total += own
            continue
        c = count_tree(e.path, True)
        units[e.name] = {'entries': c, 'id': ident(e.path)}
        total += c
    return {'total': total, 'files': files, 'units': units}


def load(name, default=None):
    try:
        with open(os.path.join(STATE, name)) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def save(name, obj):
    os.makedirs(STATE, exist_ok=True)
    p = os.path.join(STATE, name)
    tmp = f'{p}.tmp.{os.getpid()}'
    with open(tmp, 'w') as f:
        json.dump(obj, f, indent=1, sort_keys=True)
        f.write('\n')
    os.replace(tmp, p)


def growth(c, base):
    g = 0
    for name, u in c['units'].items():
        if u.get('live'):
            continue
        b = base['units'].get(name)
        if b is None or b['id'] != u['id']:
            g += u['entries']
        else:
            g += max(0, u['entries'] - b['entries'])
    return g


def new_top(c, base):
    return sorted(n for n in c['units'] if '/' not in n and n not in base['units']
                  and not any(fnmatch.fnmatchcase(n, p) for p in KNOWN_TOP))


def prune():
    if QUICK_RUN == 'none' or not os.access(QUICK_RUN, os.X_OK):
        return {'state': 'absent'}
    try:
        r = subprocess.run([QUICK_RUN, 'prune', '--days', '14'], capture_output=True, text=True, timeout=600)
    except subprocess.TimeoutExpired:
        return {'state': 'timeout'}
    last = [ln for ln in r.stdout.splitlines() if ln.startswith('QUICK_RUN_PRUNE ')]
    return {'state': 'ok' if r.returncode == 0 and last else 'error', 'rc': r.returncode,
            'summary': last[-1] if last else ''}


def epoch(iso):
    return calendar.timegm(time.strptime(iso, '%Y-%m-%dT%H:%M:%SZ'))


def now_iso():
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())


def cmd_check():
    p = prune()
    os.makedirs(STATE, exist_ok=True)
    with open(os.path.join(STATE, 'prune.log'), 'a') as f:
        f.write(f"{now_iso()} {p['state']} {p.get('summary', '')}\n")
    try:
        c = census()
    except TraversalError as e:
        save('latest.json', {'at': now_iso(), 'verdict': 'unknown', 'error': str(e), 'prune': p})
        print(f'cache-census: unknown ({e})', file=sys.stderr)
        return 3
    base, lim = load('baseline.json'), load('limits.json')
    g = growth(c, base) if base else None
    lines = []
    if lim and c['total'] > lim['ceiling']:
        lines.append(f"~/.cache/dhx is over its entry ceiling ({lim['ceiling']:,}, set {lim['set_at'][:10]})")
    if lim and base and g > lim['growth']:
        lines.append(f"cache scratch grew past its budget ({lim['growth']:,} entries since the "
                     f"{base['at'][:10]} baseline)")
    fresh = new_top(c, base) if base else []
    if fresh:
        lines.append('new top-level cache directories since the baseline: ' + ', '.join(fresh))
    live = {n: u['entries'] for n, u in c['units'].items() if u.get('live')}
    rec = {'at': now_iso(), 'total': c['total'], 'growth': g, 'new_top': fresh, 'live_runs': live,
           'verdict': 'bad' if lines else 'ok', 'prune': p}
    save('latest.json', {**rec, 'units': c['units']})
    hist = os.path.join(STATE, 'history.jsonl')
    keep = []
    cutoff = time.time() - HISTORY_DAYS * 86400
    try:
        with open(hist) as f:
            for ln in f:
                try:
                    if epoch(json.loads(ln)['at']) >= cutoff:
                        keep.append(ln)
                except (ValueError, KeyError):
                    pass
    except OSError:
        pass
    keep.append(json.dumps({k: rec[k] for k in ('at', 'total', 'growth', 'verdict')}) + '\n')
    tmp = f'{hist}.tmp.{os.getpid()}'
    with open(tmp, 'w') as f:
        f.writelines(keep)
    os.replace(tmp, hist)
    if lines:
        title = lines[0] if len(lines) == 1 else f'~/.cache/dhx: {len(lines)} bound problems'
        print('⚠ ' + title)
        for ln in lines:
            print('- ' + ln)
        print('Run: python3 ~/repos/hooks/scripts/cache-census.py report')
    return 0


def cmd_count():
    c = census()
    print(f"total {c['total']:,}  top-level files {c['files']:,}  units {len(c['units'])}")
    for n, u in sorted(c['units'].items(), key=lambda kv: -kv[1]['entries'])[:25]:
        print(f"{u['entries']:>10,}  {n}")
    return 0


def cmd_baseline(write):
    c = census()
    b = {'schema': 1, 'at': now_iso(), 'root': ROOT, 'total': c['total'], 'units': c['units']}
    if write:
        if load('baseline.json'):
            print('baseline exists; refusing to overwrite it (remove baseline.json by hand to retake)')
            return 2
        save('baseline.json', b)
    print(f"{'recorded' if write else 'would record'} baseline: total {c['total']:,}, {len(c['units'])} units"
          f" ({sum(1 for n in c['units'] if n.startswith(QD + '/'))} run directories)")
    return 0


def cmd_set_limits(args):
    try:
        ceiling = int(args[args.index('--ceiling') + 1])
        g = int(args[args.index('--growth') + 1])
        src = args[args.index('--source') + 1]
    except (ValueError, IndexError):
        print('set-limits --ceiling N --growth N --source TEXT')
        return 64
    if not src.strip():
        print('set-limits: --source must name where the operator set these numbers')
        return 64
    save('limits.json', {'schema': 1, 'ceiling': ceiling, 'growth': g, 'source': src, 'set_at': now_iso()})
    print(f'limits recorded: ceiling {ceiling:,}, growth budget {g:,}')
    return 0


def cmd_accept(names):
    base = load('baseline.json')
    if not base:
        print('no baseline yet')
        return 2
    c = census()
    for n in names:
        if n not in c['units'] or '/' in n:
            print(f'accept: {n} is not a top-level cache directory now')
            return 2
        base['units'][n] = c['units'][n]
        base.setdefault('accepted', []).append({'name': n, 'at': now_iso(), 'entries': c['units'][n]['entries']})
    save('baseline.json', base)
    print('accepted: ' + ', '.join(names))
    return 0


def cmd_report(days):
    base, lim, latest = load('baseline.json'), load('limits.json'), load('latest.json', {})
    rows = []
    cutoff = time.time() - days * 86400
    try:
        with open(os.path.join(STATE, 'history.jsonl')) as f:
            for ln in f:
                try:
                    r = json.loads(ln)
                    if epoch(r['at']) >= cutoff:
                        rows.append(r)
                except (ValueError, KeyError):
                    pass
    except OSError:
        pass
    print(f"baseline: {base['at'] + ', total ' + format(base['total'], ',') if base else 'none'}")
    print(f"limits:   {'ceiling ' + format(lim['ceiling'], ',') + ', growth ' + format(lim['growth'], ',') + ' (' + lim['source'] + ')' if lim else 'none'}")
    print(f"latest:   {latest.get('at')} verdict {latest.get('verdict')} total {latest.get('total')} growth {latest.get('growth')}")
    lr = latest.get('live_runs') or {}
    print(f"live:     {len(lr)} delegate runs ({sum(lr.values()):,} entries) out of growth, in the total")
    if rows:
        unknown = sum(1 for r in rows if r.get('verdict') == 'unknown')
        mt = max((r['total'] for r in rows if r.get('total') is not None), default=None)
        mg = max((r['growth'] for r in rows if r.get('growth') is not None), default=None)
        print(f"last {days} d: {len(rows)} hourly readings, highest total {mt}, highest growth {mg}, unknown {unknown}")
    return 0


def main(argv):
    op = argv[0] if argv else 'check'
    try:
        if op == 'check':
            return cmd_check()
        if op == 'count':
            return cmd_count()
        if op == 'baseline':
            return cmd_baseline('--write' in argv[1:])
        if op == 'set-limits':
            return cmd_set_limits(argv[1:])
        if op == 'accept':
            return cmd_accept(argv[1:])
        if op == 'report':
            return cmd_report(int(argv[argv.index('--days') + 1]) if '--days' in argv else 7)
    except TraversalError as e:
        print(f'cache-census: traversal failed: {e}', file=sys.stderr)
        return 3
    print('usage: cache-census.py check | count | baseline [--write] | set-limits --ceiling N --growth N '
          '--source TEXT | accept NAME... | report [--days N]', file=sys.stderr)
    return 64


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
