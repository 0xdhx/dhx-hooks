#!/usr/bin/env python3
"""deletion-list.py — read-only: the exact deletion list an approved scratch-retire manifest implies
(2026-11-21, operator ruling F4 "Archive now, delete by list", second half: nothing is deleted without
the operator's second ruling on this list).

Reads the manifest (manifest.py) and walks each moved tree at its retired path, never following links.
Per tree:
  delete-whole   every cited path in it is provenance or absent: the whole tree is listed
  keep-part      it holds required, replay or unresolved paths (an unresolved one is never deleted): those paths (and the directories above them) are
                 kept, and the uncited remainder is listed, with its entries and bytes
For every kept path: its need, entries, bytes and the live documents that cite it.

Usage: deletion-list.py --manifest <manifest.json> --out <dir>
Writes <dir>/deletion-list.json and <dir>/deletion-list.md; prints DELETION_LIST_SHA256=<hex>.
Probe: tests/probes/probe-scratch-retire.sh.
"""
import argparse, hashlib, json, os, stat, sys, time


def walk(root, keep):
    """(entries, disk_bytes) under root not inside a kept path; kept paths' ancestors are not counted."""
    ancestors = set()
    for k in keep:
        p = os.path.dirname(k)
        while len(p) >= len(root):
            ancestors.add(p)
            p = os.path.dirname(p)
    n = b = 0
    stack = [root]
    while stack:
        d = stack.pop()
        try:
            it = os.scandir(d)
        except OSError:
            continue
        with it:
            for e in it:
                if e.path in keep:
                    continue
                try:
                    s = e.stat(follow_symlinks=False)
                except OSError:
                    continue
                if e.path not in ancestors:
                    n += 1
                    b += s.st_blocks * 512
                if stat.S_ISDIR(s.st_mode):
                    stack.append(e.path)
    return n, b


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument('--manifest', required=True)
    ap.add_argument('--out', required=True)
    a = ap.parse_args(argv)
    m = json.load(open(a.manifest))
    rows, kept_paths = [], []
    for t in m['trees']:
        if t.get('state') != 'present':
            continue
        base = t['new'] if os.path.isdir(t['new']) and not os.path.islink(t['new']) else t['old']
        cs = [c for c in m['cited'] if c['tree'] == t['name'] and c['need'] in ('required', 'replay', 'unresolved')]
        keep = {}
        for c in cs:  # a kept path inside another kept path is covered by it
            if not any(c['path'] != o['path'] and c['path'].startswith(o['path'] + '/') for o in cs):
                keep[c['path']] = c
        if not keep:
            rows.append({'tree': t['name'], 'action': 'delete-whole', 'path': base,
                         'entries': t['entries'], 'disk_bytes': t['disk_bytes']})
            continue
        mapped = {base + k[len(t['old']):]: v for k, v in keep.items()}
        if any(k == base for k in mapped):
            rows.append({'tree': t['name'], 'action': 'keep-whole', 'path': base,
                         'entries': t['entries'], 'disk_bytes': t['disk_bytes']})
        else:
            n, b = walk(base, set(mapped))
            rows.append({'tree': t['name'], 'action': 'keep-part', 'path': base,
                         'entries': n, 'disk_bytes': b,
                         'kept': sorted(mapped)})
        for p, c in mapped.items():
            live = sorted({f"{x['repo']}:{x['file']}" for x in c['citations'] if x['class'] in ('live-doc', 'code')})
            kept_paths.append({'tree': t['name'], 'path': p, 'need': c['need'], 'why': c['need_source'],
                               'entries': c['entries'], 'disk_bytes': c['disk_bytes'], 'live_citers': live})
    tot = lambda act: (sum(r['entries'] for r in rows if r['action'] == act),
                       sum(r['disk_bytes'] for r in rows if r['action'] == act))
    doc = {'schema': 1, 'generated_at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
           'manifest_sha256': hashlib.sha256(open(a.manifest, 'rb').read()).hexdigest(),
           'rows': rows, 'kept': kept_paths,
           'totals': {'delete_whole': tot('delete-whole'), 'delete_remainder': tot('keep-part'),
                      'keep_whole': tot('keep-whole'),
                      'keep_all': (sum(k['entries'] for k in kept_paths), sum(k['disk_bytes'] for k in kept_paths))}}
    os.makedirs(a.out, exist_ok=True)
    blob = json.dumps(doc, indent=1, sort_keys=True).encode() + b'\n'
    open(os.path.join(a.out, 'deletion-list.json'), 'wb').write(blob)
    g = lambda x: f'{x / 2**30:.2f} GiB'
    t = doc['totals']
    md = [f"# Scratch-retire deletion list ({doc['generated_at']})", '',
          f"From manifest sha256 `{doc['manifest_sha256']}`. Nothing here is deleted until the operator rules on it.", '',
          f"- delete whole trees: {t['delete_whole'][0]:,} entries, {g(t['delete_whole'][1])}",
          f"- delete the uncited remainder of kept trees: {t['delete_remainder'][0]:,} entries, {g(t['delete_remainder'][1])}",
          f"- keep, in all: {t['keep_all'][0]:,} entries, {g(t['keep_all'][1])} (of which whole trees "
          f"{t['keep_whole'][0]:,} entries, {g(t['keep_whole'][1])})", '',
          '| tree | action | entries | disk |', '|---|---|---:|---:|']
    for r in sorted(rows, key=lambda r: (r['action'], -r['disk_bytes'])):
        md.append(f"| {r['tree']} | {r['action']} | {r['entries']:,} | {g(r['disk_bytes'])} |")
    md += ['', '## Kept paths', '', '| path | need | entries | disk | why |', '|---|---|---:|---:|---|']
    for k in kept_paths:
        md.append(f"| `{k['path']}` | {k['need']} | {k['entries']:,} | {g(k['disk_bytes'])} | {k['why']} |")
    open(os.path.join(a.out, 'deletion-list.md'), 'w').write('\n'.join(md) + '\n')
    print('DELETION_LIST_SHA256=' + hashlib.sha256(blob).hexdigest())
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
