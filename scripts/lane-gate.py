#!/usr/bin/env python3
"""lane-gate.py: the per-brief check for a /dhx:quick lane of this repo. Run it from a linked worktree's root:

    python3 -I scripts/lane-gate.py

A lane is one brief's git worktree (skills scripts/quick-lane); its executor runs this once before the lane lands.
It runs the hermetic-tier probes the lane's change reaches, on the lane's COMMITTED code (scripts/worktree-tier.sh:
the sealed-run.sh jail, mounted over the primary's path), WORKERS at a time. It is not the tier: the whole tier runs
once at the end of the /dhx:quick run, and the validation worker runs it on every main commit before any hook goes
live, so a probe missed here delays a red by one run and never ships it. That is why name matching is enough here and
was rejected for the worker (.planning/backlog/2026-10-31-traced-impact-selection-for-the-commit-tier-worker.md).

WHICH PROBES. The change is every path the lane's branch changes against the primary (the jail's staged set). Each:
  1. under a folder the jail never holds (JAIL_ABSENT in sealed-run.sh), or under .inactive/: no probe can read it,
     nothing to run;
  2. a tier probe that changed, a probe named after it (dhx-foo.sh -> probe-foo*.sh), and every tier probe whose code
     (comment lines dropped) names its file name. A changed SAFE_FOR_LIVE probe outside the tier runs too;
  3. none of those: the probes that name a script which names it (one step);
  4. under mods/ or a mod's tests/mod-mutants/ spec: scripts/check-mods.sh --no-mutants for that mod, as well;
  5. still nothing, and not a .md file: UNMAPPED, and the WHOLE tier runs instead, through worktree-tier.sh and the
     box-wide suite queue. It never reads green because it found nothing to run.
ALWAYS runs for any change past rule 1: whole-tree checks that a new file reds without being named anywhere.
SLOW names probes of 100 s and more. One is left to the full tier, by name in the output, when every path it was
picked for has another probe running and it is not the changed file's own probe.

No suite queue for the picked probes: they are light, and the queue is held 4 to 9 minutes by each tier run.

Exit: 0 every probe and mod check that ran passed (or nothing needed one, said by path); 1 something failed; 2 it
      could not judge (worktree-tier.sh's refusals: a dirty worktree, not a linked worktree; or a mod check that could
      not start); 75 the suite queue refused; for the whole tier, worktree-tier.sh's status.
Cells: tests/probes/probe-sealed-run.sh (k).
"""
import os, re, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor

WORKERS = 4
NEEDS_TIER = 86  # inside -> outside: run the whole tier
SLOW = {  # tier wall seconds, median of 40 green worker runs, 2026-12-12; the next slowest is 77
    'probe-git-destructive-guard.sh': 394, 'probe-deny-rule-reeval.js': 191,
    'probe-cc-circuit-breakers-wiring.sh': 168, 'probe-bash-scope-guard.sh': 106}
ALWAYS = ('probe-safe-for-live-tags.sh', 'probe-hermetic-tier-no-tree-writes.sh')
PROBE = re.compile(r'tests/probes/(probe-[^/]+\.(?:sh|js))$')
WORD = re.compile(r'[A-Za-z0-9_][A-Za-z0-9_.-]*')
SCRIPT = re.compile(r'\.(?:sh|js|cjs|py|awk)$|^scripts/hooks/')


def say(line):
    print(f'lane-gate: {line}', flush=True)


def refuse(why):
    print(f'lane-gate: {why}; nothing was judged', file=sys.stderr)
    sys.exit(2)


def git(*args):
    out = subprocess.run(['git', *args], check=True, capture_output=True).stdout
    return [p for p in out.decode('utf-8', 'surrogateescape').split('\0') if p]


def read(path):
    try:
        with open(path, encoding='utf-8', errors='replace') as f:
            return f.read()
    except OSError:
        return ''


def words(path):
    """The names a file's code mentions: comment lines dropped, or every probe would name docs/decisions.md."""
    code = [l for l in read(path).split('\n') if not re.match(r'\s*(?:#|//|\*|/\*)', l)]
    return {w.rstrip('.') for w in WORD.findall('\n'.join(code))}


def stem(path):
    return re.sub(r'\.[a-z]+$', '', re.sub(r'^(?:dhx-|probe-)', '', os.path.basename(path)))


def tag(text, key, default):
    m = re.search(rf'^(?:# |// ){key}: (yes|no)\b', text, re.M)
    return m.group(1) if m else default


def names_after(probe, path):
    return stem(probe) == stem(path) or stem(probe).startswith(stem(path) + '-')


def choose(changed):
    """-> picked {probe: paths it was picked for}, mods, unmapped paths, paths with nothing to run."""
    absent = re.search(r'^JAIL_ABSENT=\(([^)]+)\)$', read('scripts/sealed-run.sh'), re.M)
    if not absent:
        refuse('no JAIL_ABSENT line in scripts/sealed-run.sh')
    skip = tuple(d + '/' for d in absent.group(1).split()) + ('.inactive/',)
    tier, safe = {}, set()
    for path in git('ls-files', '-z', 'tests/probes'):
        m = PROBE.match(path)
        text = read(path) if m else ''
        if tag(text, 'SAFE_FOR_LIVE', 'no') == 'yes':
            safe.add(m.group(1))
            if tag(text, 'LIVE_RUNTIME', 'no') == 'no' and tag(text, 'HERMETIC_TIER', 'yes') == 'yes':
                tier[m.group(1)] = words(path)
    scripts = None
    picked, mods, unmapped, nothing = {}, set(), [], []
    for path in changed:
        if path.startswith(skip):
            nothing.append(path)
            continue
        base, m = os.path.basename(path), PROBE.match(path)
        hits = {p for p, named in tier.items() if base in named or names_after(p, path)}
        if m and m.group(1) in safe:
            hits.add(m.group(1))
        if not hits and not path.endswith('.md'):
            if scripts is None:
                scripts = {s: words(s) for s in git('ls-files', '-z', 'dhx', 'scripts', 'dhx-plugin') if SCRIPT.search(s)}
            via = {os.path.basename(s) for s, named in scripts.items() if base in named}
            hits = {p for p, named in tier.items() if named & via}
        for p in hits:
            picked.setdefault(p, []).append(path)
        mod = re.match(r'(?:mods/([^/.]+)/|tests/mod-mutants/([^/]+)\.json$)', path)
        mod = mod and (mod.group(1) or mod.group(2))
        if mod and os.path.isfile(f'mods/{mod}/.claude-plugin/plugin.json'):
            mods.add(mod)
        elif not hits:
            (nothing if path.endswith('.md') else unmapped).append(path)
    if len(nothing) < len(changed):
        for p in ALWAYS:
            if p in tier:
                picked.setdefault(p, [])
    return picked, mods, unmapped, nothing


def run_probe(probe):
    t = time.monotonic()
    # LIVE_RUNTIME=no also keeps a hermetic probe out of its live-capture mode (run-probes.sh, DHX_PROBE_HERMETIC).
    live = tag(read(f'tests/probes/{probe}'), 'LIVE_RUNTIME', 'no')
    r = subprocess.run(['bash', 'scripts/run-probes.sh', '--filter', 'SAFE_FOR_LIVE=yes',
                        '--filter', f'LIVE_RUNTIME={live}', '--only', probe],
                       stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    out = r.stdout.decode('utf-8', 'replace')
    # A run that counted no probe judged nothing, whatever its status.
    if r.returncode == 0 and not re.search(r'^Probes: .*\b1 (?:passed|skipped|supersession-observed)', out, re.M):
        return probe, 2, time.monotonic() - t, out + 'lane-gate: run-probes.sh counted no probe\n'
    return probe, r.returncode, time.monotonic() - t, out


def inside():
    changed = git('diff', '--cached', '--name-only', '--no-renames', '-z', 'HEAD')
    picked, mods, unmapped, nothing = choose(changed)
    for path in nothing:
        say(f'nothing to run for {path}')
    rc = 0
    for mod in sorted(mods):
        say(f'mod {mod}: check-mods.sh without its mutants (run `bash scripts/check-mods.sh {mod}` for those)')
        rc = max(rc, subprocess.run(['bash', 'scripts/check-mods.sh', '--no-mutants', mod], stdin=subprocess.DEVNULL).returncode)
    if rc:
        return rc
    if unmapped:
        for path in unmapped:
            say(f'UNMAPPED {path}: no probe names it, directly or through a script')
        return NEEDS_TIER
    left = set()
    for p in sorted(set(picked) & set(SLOW)):
        paths = picked[p]
        if not any(names_after(p, path) for path in paths) and \
           all(any(path in q for n, q in picked.items() if n not in SLOW) for path in paths):
            left.add(p)
            say(f'left to the full tier: {p} (about {SLOW[p]} s), picked for {", ".join(paths)}')
    run = sorted(set(picked) - left, key=lambda p: (-SLOW.get(p, 0), p))
    say(f'{len(changed)} changed path(s), {len(run)} probe(s) to run, {WORKERS} at a time')
    red = []
    with ThreadPoolExecutor(WORKERS) as pool:
        for probe, code, secs, out in pool.map(run_probe, run):
            say(f'{"pass" if code == 0 else "RED "} {secs:5.1f} s {probe}')
            if code:
                red.append(probe)
                print(out, flush=True)
    say(f'{len(run) - len(red)} passed, {len(red)} failed{": " + " ".join(red) if red else ""}; '
        f'{len(left)} left to the full tier')
    return 1 if red else 0


def main():
    if sys.argv[1:] == ['--inside']:
        if os.environ.get('DHX_SEALED_JAIL') != '1':
            refuse('--inside runs only in the jail; run it with no argument')
        return inside()
    if sys.argv[1:]:
        refuse(f'unexpected argument {sys.argv[1]!r}')
    if not os.path.isfile('scripts/worktree-tier.sh'):
        refuse('run it from the worktree root')
    rc = subprocess.run(['bash', 'scripts/worktree-tier.sh', '--', 'python3', '-I', 'scripts/lane-gate.py', '--inside']).returncode
    if rc == NEEDS_TIER:
        say('running the whole hermetic tier instead (suite queue, then 4 to 9 minutes)')
        rc = subprocess.run(['bash', 'scripts/worktree-tier.sh']).returncode
    return rc


sys.exit(main())
