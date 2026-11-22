#!/usr/bin/env python3
"""manifest.py — read-only manifest of the finished-campaign scratch trees under ~/.cache/dhx.

SessionStart latency brief, operator ruling F4 "Archive now, delete by list" (2026-11-21): move the
listed trees out of the cache into a retired root with a link at each old path, from a manifest the
operator approves first; a deletion list follows as a second ruling. This script builds that
manifest and changes nothing.

For each tree named in the tree list: the old and new path, its identity (st_dev:st_ino), its entry
count as `find <tree> | wc -l` counts it (the root included, links never followed), disk and apparent
bytes, and its newest mtime — the signature move.py rechecks before it renames anything.

For each path inside a tree that a document cites: whether it exists, its kind and size, every
citation (repo, file, line, and the citing file's class), and its need:
  provenance   cited only by records (reports, closed briefs, retired prompts, phase artifacts):
               the record stays, the path is where a finished run happened
  required     a live consumer reads it (code, or a live document the overrides file marks so)
  replay       an exact-replay input: cannot be regenerated, so kept until inventoried
  unresolved   cited by a live document (open brief, open prompt, decision, research, README, memory)
               and not yet classified by hand; the overrides file resolves it, with a reason
  absent       the cited path does not exist (nothing to keep)
Citing-file classes: record, live-doc, code. Citations from this arc's own files (SELF, the manifest
included) are dropped, so a rerun over its own output gives the same cited set.

Usage: manifest.py --trees <list> --out <dir> [--overrides <tsv>] [--cache <root>] [--retired <root>]
        [--repos <dir>] [--memory <dir>...]
Writes <out>/manifest.json and <out>/manifest.md and prints `MANIFEST_SHA256=<hex>` for manifest.json.
Probe: tests/probes/probe-scratch-retire.sh.
"""
import argparse, hashlib, json, os, re, stat, subprocess, sys, time

SELF = (
    'docs/research/2026-11-21-sessionstart-latency-design-note.md',
    'reports/2026-11-21-presteer-sessionstart-latency-',
    'reports/2026-11-21-scratch-retire-',
    'scripts/scratch-retire/',
    'tests/probes/probe-scratch-retire.sh',
    '.planning/backlog/2026-11-21-sessionstart-latency-',
    'docs/prompts/2026-11-21-sessionstart-latency-prompt.md',
)
RECORD = re.compile(r'(^|/)(reports|transcripts|done|shipped|rejected|superseded|milestones|phases|quick|archive|_archive)/')
LIVE_DOC_EXT = ('.md', '.txt', '.rst', '.json', '.jsonl', '.yaml', '.yml', '.tsv')
CODE_EXT = ('.py', '.sh', '.bash', '.js', '.cjs', '.mjs', '.ts', '.zsh')


def classify_file(rel):
    if any(rel.startswith(s) for s in SELF):
        return 'self'
    if RECORD.search(rel):
        return 'record'
    if rel.endswith(CODE_EXT) and not rel.startswith('docs/'):
        return 'code'
    return 'live-doc'


def walk_tree(root, cited_dirs):
    """Count like `find root | wc -l`; never follow links. Returns stats plus per-cited-dir sums."""
    st = os.lstat(root)
    entries, disk, appar, newest = 1, st.st_blocks * 512, st.st_size, st.st_mtime_ns
    per = {d: [0, 0] for d in cited_dirs}
    stack = [root]
    while stack:
        d = stack.pop()
        try:
            it = os.scandir(d)
        except OSError:
            continue
        with it:
            for e in it:
                try:
                    s = e.stat(follow_symlinks=False)
                except OSError:
                    continue
                entries += 1
                disk += s.st_blocks * 512
                appar += s.st_size
                if s.st_mtime_ns > newest:
                    newest = s.st_mtime_ns
                if per:
                    p = os.path.dirname(e.path)
                    while len(p) >= len(root):
                        if p in per:
                            per[p][0] += 1
                            per[p][1] += s.st_blocks * 512
                        p = os.path.dirname(p)
                if stat.S_ISDIR(s.st_mode):
                    stack.append(e.path)
    return {'entries': entries, 'disk_bytes': disk, 'apparent_bytes': appar,
            'newest_mtime_ns': newest, 'dev': st.st_dev, 'ino': st.st_ino}, per


def search(repos_dir, memory_dirs, names, cache):
    alt = '|'.join(re.escape(n) for n in sorted(names, key=len, reverse=True))
    pat = r'\.cache/dhx/(' + alt + r')((/[A-Za-z0-9._@+%=,:~-]+)*)'
    rx = re.compile(pat)
    hits = []

    def scan(repo, rel, line, text):
        cls = classify_file(rel)
        if cls == 'self':  # this arc's own files (the manifest included): dropped, so a rerun is stable
            return
        for m in rx.finditer(text):
            tail = m.group(2).rstrip('.,:;')
            if not re.fullmatch(r'(/[A-Za-z0-9._@+%=,:~-]+)*', tail):
                tail = ''
            hits.append({'path': os.path.join(cache, m.group(1)) + tail, 'tree': m.group(1),
                         'repo': repo, 'file': rel, 'line': line, 'class': cls})

    for name in sorted(os.listdir(repos_dir)):
        repo = os.path.join(repos_dir, name)
        if not os.path.isdir(os.path.join(repo, '.git')):
            continue
        r = subprocess.run(['git', '-C', repo, 'grep', '-z', '-I', '-n', '--untracked', '-E', '-e', pat],
                           capture_output=True)
        for rec in r.stdout.split(b'\n'):
            parts = rec.split(b'\0')
            if len(parts) < 3:
                continue
            scan(name, parts[0].decode(errors='replace'), int(parts[1]), parts[2].decode(errors='replace'))
    for md in memory_dirs:
        for dp, _, fns in os.walk(md):
            for fn in fns:
                fp = os.path.join(dp, fn)
                try:
                    with open(fp, encoding='utf-8', errors='replace') as f:
                        for i, ln in enumerate(f, 1):
                            if '.cache/dhx/' in ln:
                                before = len(hits)
                                scan('memory', fp, i, ln)
                                for h in hits[before:]:
                                    h['class'] = 'live-doc'
                except OSError:
                    pass
    return hits


def load_overrides(path):
    rows = []
    if path and os.path.exists(path):
        with open(path) as f:
            for ln in f:
                if not ln.strip() or ln.startswith('#'):
                    continue
                prefix, need, reason = (ln.rstrip('\n').split('\t') + ['', ''])[:3]
                if need not in ('provenance', 'required', 'replay', 'unresolved'):
                    sys.exit(f'overrides: unknown need {need!r} for {prefix}')
                if not reason.strip():
                    sys.exit(f'overrides: {prefix} has no reason')
                rows.append((os.path.expanduser(prefix).rstrip('/'), need, reason))
    rows.sort(key=lambda r: len(r[0]), reverse=True)
    return rows


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument('--trees', required=True)
    ap.add_argument('--out', required=True)
    ap.add_argument('--overrides')
    ap.add_argument('--cache', default=os.path.expanduser('~/.cache/dhx'))
    ap.add_argument('--retired', default=os.path.expanduser('~/.local/share/dhx-scratch-retired/2026-11-21'))
    ap.add_argument('--repos', default=os.path.expanduser('~/repos'))
    ap.add_argument('--memory', nargs='*', default=None)
    a = ap.parse_args(argv)
    if a.memory is None:  # memory directories only: session transcripts are history, not consumers
        a.memory = []
        for root in (os.path.expanduser('~/.ccs/shared/context-groups/default/projects'),
                     os.path.expanduser('~/.ccs/instances/canary/projects')):
            if os.path.isdir(root) and not os.path.islink(root):
                a.memory += [os.path.join(root, d, 'memory') for d in sorted(os.listdir(root))
                             if os.path.isdir(os.path.join(root, d, 'memory'))]
    names = [n.strip() for n in open(a.trees) if n.strip() and not n.startswith('#')]
    for n in names:
        if '/' in n or n in ('.', '..'):
            sys.exit(f'tree list: {n!r} is not a top-level name')
    overrides = load_overrides(a.overrides)

    hits = search(a.repos, a.memory, names, a.cache)
    by_path = {}
    for h in hits:
        by_path.setdefault(h['path'], []).append({k: h[k] for k in ('repo', 'file', 'line', 'class')})

    cited = []
    for p in sorted(by_path):
        tree = p[len(a.cache) + 1:].split('/')[0]
        try:
            s = os.lstat(p)
            kind = 'dir' if stat.S_ISDIR(s.st_mode) else 'link' if stat.S_ISLNK(s.st_mode) else 'file'
        except OSError:
            s, kind = None, 'absent'
        cited.append({'path': p, 'tree': tree, 'kind': kind,
                      'entries': 1 if s is not None else 0,
                      'disk_bytes': (s.st_blocks * 512) if s is not None else 0,
                      'citations': by_path[p]})
    cited_dirs = {c['path'] for c in cited if c['kind'] == 'dir'}

    trees = []
    for n in names:
        old = os.path.join(a.cache, n)
        t = {'name': n, 'old': old, 'new': os.path.join(a.retired, n)}
        if os.path.islink(old) or not os.path.isdir(old):
            t.update({'state': 'missing-or-link'})
        else:
            stats, per = walk_tree(old, {d for d in cited_dirs if d == old or d.startswith(old + '/')})
            t.update({'state': 'present', **stats})
            for c in cited:
                if c['path'] in per:
                    c['entries'] = 1 + per[c['path']][0]
                    c['disk_bytes'] += per[c['path']][1]
        trees.append(t)

    for c in cited:
        classes = {x['class'] for x in c['citations']}
        need, src = None, 'rule'
        for prefix, on, reason in overrides:
            if c['path'] == prefix or c['path'].startswith(prefix + '/'):
                need, src = on, 'override: ' + reason
                break
        if need is None:
            if c['kind'] == 'absent':
                need = 'absent'
            elif 'code' in classes:
                need = 'required'
            elif 'live-doc' in classes:
                need = 'unresolved'
            else:
                need = 'provenance'
        c['need'], c['need_source'] = need, src

    present = [t for t in trees if t['state'] == 'present']
    doc = {'schema': 1, 'generated_at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
           'cache': a.cache, 'retired': a.retired, 'trees': trees, 'cited': cited,
           'totals': {'trees': len(trees), 'present': len(present),
                      'entries': sum(t['entries'] for t in present),
                      'disk_bytes': sum(t['disk_bytes'] for t in present),
                      'cited_paths': len(cited),
                      'by_need': {k: sum(1 for c in cited if c['need'] == k)
                                  for k in ('provenance', 'required', 'replay', 'unresolved', 'absent')}}}
    os.makedirs(a.out, exist_ok=True)
    blob = json.dumps(doc, indent=1, sort_keys=True).encode() + b'\n'
    with open(os.path.join(a.out, 'manifest.json'), 'wb') as f:
        f.write(blob)
    with open(os.path.join(a.out, 'manifest.md'), 'w') as f:
        f.write(render_md(doc))
    print('MANIFEST_SHA256=' + hashlib.sha256(blob).hexdigest())
    return 0


def gb(b):
    return f'{b / 1e9:.2f} GB'


def render_md(doc):
    t = doc['totals']
    out = [f"# Scratch-retire manifest ({doc['generated_at']})", '',
           f"{t['present']} of {t['trees']} trees present: {t['entries']:,} entries, {gb(t['disk_bytes'])} on disk. "
           f"{t['cited_paths']} cited paths: " + ', '.join(f'{k} {v}' for k, v in t['by_need'].items()) + '.', '',
           f"Old root `{doc['cache']}` → new root `{doc['retired']}`; a symbolic link replaces each old path.", '',
           '| tree | entries | disk | newest change (UTC) | cited paths | needs other than provenance |',
           '|---|---:|---:|---|---:|---|']
    for tr in doc['trees']:
        cs = [c for c in doc['cited'] if c['tree'] == tr['name']]
        other = {}
        for c in cs:
            if c['need'] != 'provenance':
                other[c['need']] = other.get(c['need'], 0) + 1
        if tr['state'] != 'present':
            out.append(f"| {tr['name']} | — | — | {tr['state']} | {len(cs)} | |")
            continue
        when = time.strftime('%Y-%m-%d %H:%M', time.gmtime(tr['newest_mtime_ns'] / 1e9))
        out.append(f"| {tr['name']} | {tr['entries']:,} | {gb(tr['disk_bytes'])} | {when} | {len(cs)} | "
                   + ', '.join(f'{k} {v}' for k, v in sorted(other.items())) + ' |')
    out += ['', '## Cited paths whose need is not provenance', '',
            '| path | kind | entries | disk | need | why | live citers |', '|---|---|---:|---:|---|---|---|']
    for c in doc['cited']:
        if c['need'] in ('provenance', 'absent'):
            continue
        live = sorted({f"{x['repo']}:{x['file']}" for x in c['citations'] if x['class'] in ('live-doc', 'code')})
        out.append(f"| `{c['path'][len(doc['cache']) + 1:]}` | {c['kind']} | {c['entries']:,} | {gb(c['disk_bytes'])} | "
                   f"{c['need']} | {c['need_source']} | {'; '.join(live[:4])}{' …' if len(live) > 4 else ''} |")
    return '\n'.join(out) + '\n'


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
