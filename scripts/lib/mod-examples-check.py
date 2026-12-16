#!/usr/bin/env python3
"""mod-examples-check.py — the manifest half of scripts/check-mod-examples.sh.

usage: python3 -I scripts/lib/mod-examples-check.py <repo> <claude binary> <cc version> <types file>
                  [--record] [--no-cross-repo]

Checks mod-examples/manifest.json against the tree and the cross-repo guide and survey, then runs
`claude plugin test` on each example (output to a file, never a pipe: builds before CC 2.1.349 cut
a long report short on a pipe, anthropics/claude-code#103055; fixed in 2.1.349, the file stays for
older builds) and requires its passing titles to equal the manifest's `tests` exactly, with none failing.
--record writes mod-examples/results/<cc version>.json: per test, the surface and subject parsed
from its title (`[<surface>] <site or event>: <what is asserted>`), the assertion, and the result.
--no-cross-repo skips the guide and survey link checks (and says so); without it a missing
cross-repo is an error, never a silent pass. Cross-repo root: $DHX_CROSS_REPO, else ~/repos/cross-repo.
Exit 0 all good · 1 a check failed · 2 usage or harness error.
"""
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
from datetime import datetime, timezone

SCHEMA = 'dhx-mod-examples/1'
RESULTS_SCHEMA = 'dhx-mod-examples-results/1'
TITLE = re.compile(r'^\[(terminal|desktop|vscode|mobile|engine)\] ([^:]+): (.+)$')
LINE = re.compile(r'^\((pass|fail)\) (.*?)(?: \[[0-9.]+m?s\])?$')


def slug(heading):
    # GitHub's heading anchor: lowercase, punctuation but '-' and '_' dropped, spaces to '-'.
    s = heading.strip().lower()
    s = re.sub(r'[^\w\- ]', '', s)
    return s.replace(' ', '-')


def guide_entries(text):
    """covers key -> heading of the guide section whose table row carries it."""
    out, heading = {}, None
    for line in text.splitlines():
        m = re.match(r'^#{2,4} (.+)$', line)
        if m:
            heading = m.group(1)
        for c in re.findall(r'<!-- covers: ([^>]*?) -->', line):
            for key in c.split():
                out.setdefault(key, heading)
    return out


def matrix_rows(text):
    """First-column texts of the guide's compatibility matrix, backticks dropped."""
    sec = text.split('## Compatibility matrix', 1)[-1].split('\n## ', 1)[0]
    return {r.split('|')[1].strip().replace('`', '') for r in sec.splitlines() if r.startswith('| ') and not r.startswith('| :-')}


def run_tests(binary, d):
    with tempfile.TemporaryDirectory() as t:
        path = os.path.join(t, 'out')
        with open(path, 'w') as f:
            rc = subprocess.run([binary, 'plugin', 'test', d], stdout=f, stderr=subprocess.STDOUT).returncode
        lines = open(path).read().splitlines()
    got = {}
    for ln in lines:
        m = LINE.match(ln.strip())
        if m:
            got[m.group(2)] = m.group(1)
    return rc, got


def main():
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    flags = {a for a in sys.argv[1:] if a.startswith('--')}
    if len(args) != 4 or flags - {'--record', '--no-cross-repo'}:
        print(__doc__.split('\n\n')[1], file=sys.stderr)
        return 2
    repo, binary, ccver, types = args
    root = os.path.join(repo, 'mod-examples')
    errs = []
    man = json.load(open(os.path.join(root, 'manifest.json')))
    if man.get('schema') != SCHEMA:
        errs.append(f'manifest schema is {man.get("schema")!r}, not {SCHEMA}')
    exs = man.get('examples', [])
    ids = [e['id'] for e in exs]
    folders = sorted(d for d in os.listdir(root) if os.path.isfile(os.path.join(root, d, '.claude-plugin', 'plugin.json')))
    if sorted(ids) != folders:
        errs.append(f'manifest ids {sorted(ids)} != plugin folders {folders}')
    if len(set(ids)) != len(ids):
        errs.append('duplicate id in manifest')
    families = [e['family'] for e in exs]
    if len(set(families)) != len(families):
        errs.append('two examples share a family (the set is one per family)')

    xr = os.environ.get('DHX_CROSS_REPO') or os.path.expanduser('~/repos/cross-repo')
    guide = survey = None
    if '--no-cross-repo' in flags:
        print('mod-examples: guide and survey links NOT checked (--no-cross-repo)')
    else:
        try:
            gtext = open(os.path.join(xr, man['guide'])).read()
            guide = guide_entries(gtext)
            headings = set(re.findall(r'^#{2,4} (.+)$', gtext, re.M))
            matrix = matrix_rows(gtext)
            survey = open(os.path.join(xr, man['survey'])).read()
        except OSError as e:
            print(f'mod-examples: cross-repo unreadable ({e}); pass --no-cross-repo to skip on purpose', file=sys.stderr)
            return 2

    for e in exs:
        i = e['id']
        d = os.path.join(root, i)
        if not i.startswith('ex-'):
            errs.append(f'{i}: id must start with ex- (marks it never-deployed; keeps mutant specs apart)')
        try:
            name = json.load(open(os.path.join(d, '.claude-plugin', 'plugin.json'))).get('name')
            if name != i:
                errs.append(f'{i}: plugin.json name is {name!r}')
        except OSError:
            continue
        for k in ('test_file', 'mutants'):
            if not os.path.isfile(os.path.join(repo, e[k])):
                errs.append(f'{i}: {k} {e[k]} missing')
        if 'container_run' not in e:
            errs.append(f'{i}: no container_run slot')
        for t in e['tests']:
            if not TITLE.match(t):
                errs.append(f'{i}: test title not `[<surface>] <subject>: <assertion>`: {t}')
        if guide is not None:
            if e['family'] not in matrix:
                errs.append(f'{i}: family {e["family"]!r} is no row of the guide\'s compatibility matrix')
            for sa in e['guide'].get('see_also', []):
                if sa['anchor'] != f"{man['guide']}#{slug(sa['heading'])}" or sa['heading'] not in headings:
                    errs.append(f'{i}: see_also {sa["anchor"]!r} names no guide heading')
            for key in e['guide']['covers']:
                if key not in guide:
                    errs.append(f'{i}: guide has no entry covering {key}')
            want = guide.get(e['guide']['covers'][0]) if e['guide']['covers'] else None
            if want is not None:
                anchor = f"{man['guide']}#{slug(want)}"
                if e['guide']['anchor'] != anchor or e['guide']['heading'] != want:
                    errs.append(f'{i}: guide link is {e["guide"]["anchor"]!r}, the guide says {anchor!r} ({want})')
        if survey is not None:
            for s in e['seeded_from']:
                if not re.search(rf'^\| {re.escape(s)} \|', survey, re.M):
                    errs.append(f'{i}: survey has no idea row {s}')

    results = {}
    for e in exs:
        i = e['id']
        rc, got = run_tests(binary, os.path.join(root, i))
        passed = {t for t, r in got.items() if r == 'pass'}
        failed = sorted(t for t, r in got.items() if r == 'fail')
        if rc != 0 or failed:
            errs.append(f'{i}: plugin test rc={rc}, failed: {failed}')
        if not got:
            errs.append(f'{i}: plugin test printed no (pass)/(fail) lines (rc={rc})')
        missing = sorted(set(e['tests']) - passed)
        extra = sorted(passed - set(e['tests']))
        if missing:
            errs.append(f'{i}: declared tests that did not pass: {missing}')
        if extra:
            errs.append(f'{i}: passing tests the manifest does not declare: {extra}')
        recs = []
        for t in e['tests']:
            m = TITLE.match(t)
            if m:
                recs.append({'title': t, 'surface': m.group(1), 'subject': m.group(2), 'asserts': m.group(3), 'result': got.get(t, 'absent')})
        results[i] = {'tests': recs}
        print(f'  {i}: {len(passed)} pass, {len(failed)} fail')

    if errs:
        for x in errs:
            print(f'mod-examples: {x}', file=sys.stderr)
        return 1
    if '--record' in flags:
        head = subprocess.run(['git', '-C', repo, 'rev-parse', '--short', 'HEAD'], capture_output=True, text=True).stdout.strip()
        dirty = subprocess.run(['git', '-C', repo, 'status', '--porcelain', '--', 'mod-examples'], capture_output=True, text=True).stdout
        dirty = [ln for ln in dirty.splitlines() if not ln[3:].startswith('mod-examples/results/')]
        os.makedirs(os.path.join(root, 'results'), exist_ok=True)
        out = {
            'schema': RESULTS_SCHEMA,
            'cc_version': ccver,
            'types_sha256': hashlib.sha256(open(types, 'rb').read()).hexdigest(),
            'recorded_at': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
            'hooks_head': head,
            'examples_uncommitted_at_record': bool(dirty),
            'gates': ['claude plugin validate', 'tsc (strict, this build\'s claude-code.d.ts)', 'claude plugin test', 'mutants (mod-examples/mutants/<id>.json)'],
            'examples': results,
        }
        p = os.path.join(root, 'results', f'{ccver}.json')
        with open(p, 'w') as f:
            json.dump(out, f, indent=2, ensure_ascii=False)
            f.write('\n')
        print(f'mod-examples: recorded {os.path.relpath(p, repo)}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
