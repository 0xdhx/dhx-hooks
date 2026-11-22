#!/usr/bin/env python3
"""delete.py — archive, verify, then delete exactly what an approved deletion list names (2026-11-21,
operator ruling F4 second half: "Archive, then delete list").

  plan    --list L                                   print the top-most paths and the expected count
  apply   --list L --approve SHA --archive A.tar.zst  archive → verify → delete

The deletion list comes from deletion-list.py. Its paths are expanded to top-most items: a
`delete-whole` tree is one item; a `keep-part` tree contributes each entry that is neither kept, inside
a kept path, nor a directory above one (those directories stay). Before anything is written or deleted:
every kept path must exist, and every delete-whole tree must walk to the manifest's entry count. The
archive is written to <A>.part with `tar --null -T` (paths relative to the retired root, links stored as
links) through `zstd -T0 -3`, then `zstd -t`, then `tar -t` must list exactly the expected entry count;
only then is it renamed to <A> and the items deleted. A delete-whole tree's link at its old cache path,
now pointing nowhere, is removed. Every step appends to <retired>/moves.jsonl. Exit 0 done, 2 refused
(approval, a missing kept path, a changed tree), 3 the archive failed its check (nothing deleted).
Probe: tests/probes/probe-scratch-retire.sh.
"""
import argparse, hashlib, json, os, shutil, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from manifest import walk_tree  # noqa: E402


def items(doc):
    """[(path, entries)] top-most items to archive and delete."""
    out = []
    for r in doc['rows']:
        if r['action'] == 'delete-whole':
            out.append((r['path'], r['entries']))
        elif r['action'] == 'keep-part':
            keep = set(r['kept'])
            anc = set()
            for k in keep:
                p = os.path.dirname(k)
                while len(p) >= len(r['path']):
                    anc.add(p)
                    p = os.path.dirname(p)
            stack = [r['path']]
            while stack:
                d = stack.pop()
                with os.scandir(d) as it:
                    for e in it:
                        if e.path in keep:
                            continue
                        if e.path in anc:
                            stack.append(e.path)
                            continue
                        n = walk_tree(e.path, set())[0]['entries'] if e.is_dir(follow_symlinks=False) else 1
                        out.append((e.path, n))
    return out


def log(retired, rec):
    with open(os.path.join(retired, 'moves.jsonl'), 'a') as f:
        f.write(json.dumps({'at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), **rec}) + '\n')


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument('op', choices=('plan', 'apply'))
    ap.add_argument('--list', required=True)
    ap.add_argument('--approve')
    ap.add_argument('--archive')
    a = ap.parse_args(argv)
    blob = open(a.list, 'rb').read()
    sha = hashlib.sha256(blob).hexdigest()
    doc = json.loads(blob)
    manifest_dir = os.path.dirname(os.path.abspath(a.list))
    m = json.load(open(os.path.join(manifest_dir, 'manifest.json')))
    if hashlib.sha256(open(os.path.join(manifest_dir, 'manifest.json'), 'rb').read()).hexdigest() != doc['manifest_sha256']:
        print('REFUSED: manifest.json beside the list is not the one the list was built from')
        return 2
    retired = m['retired']
    for k in doc['kept']:
        if not os.path.lexists(k['path']):
            print(f'REFUSED: kept path missing: {k["path"]}')
            return 2
    by = {t['name']: t for t in m['trees']}
    for r in doc['rows']:
        if r['action'] == 'delete-whole':
            now = walk_tree(r['path'], set())[0]['entries'] if os.path.isdir(r['path']) else -1
            if now != by[r['tree']]['entries']:
                print(f'REFUSED: {r["tree"]} changed since the manifest ({by[r["tree"]]["entries"]} -> {now})')
                return 2
    its = items(doc)
    expected = sum(n for _, n in its)
    for p, _ in its:
        if not (p == retired or p.startswith(retired + '/')):
            print(f'REFUSED: {p} is outside the retired root')
            return 2
    if a.op == 'plan':
        print(f'PLAN items={len(its)} entries={expected}')
        return 0
    if a.approve != sha:
        print(f"REFUSED: --approve must be this list's sha256 ({sha}); got {a.approve!r}")
        return 2
    if not a.archive:
        print('REFUSED: --archive is required')
        return 2
    part = a.archive + '.part'
    rel = b''.join(os.path.relpath(p, retired).encode() + b'\0' for p, _ in its)
    with open(part, 'wb') as out:
        tar = subprocess.Popen(['tar', '-C', retired, '--null', '-T', '-', '-cf', '-'],
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        assert tar.stdin is not None and tar.stdout is not None
        z = subprocess.Popen(['zstd', '-T0', '-3', '-q', '-c'], stdin=tar.stdout, stdout=out)
        tar.stdout.close()
        tar.stdin.write(rel)
        tar.stdin.close()
        trc, zrc = tar.wait(), z.wait()
    if trc != 0 or zrc != 0 or subprocess.run(['zstd', '-t', '-q', part]).returncode != 0:
        print(f'ARCHIVE-FAILED: tar rc {trc}, zstd rc {zrc}; nothing deleted ({part} left for inspection)')
        return 3
    lst = subprocess.run(f"zstd -d -q -c -- '{part}' | tar -tf - | wc -l", shell=True, capture_output=True, text=True)
    listed = int(lst.stdout.strip() or -1)
    if listed != expected:
        print(f'ARCHIVE-FAILED: archive lists {listed} entries, expected {expected}; nothing deleted')
        return 3
    os.replace(part, a.archive)
    log(retired, {'op': 'archive', 'path': a.archive, 'entries': listed, 'bytes': os.path.getsize(a.archive),
                  'list_sha256': sha})
    print(f'ARCHIVED {listed} entries, {os.path.getsize(a.archive):,} bytes -> {a.archive}')
    freed = 0
    for p, n in its:
        if os.path.isdir(p) and not os.path.islink(p):
            shutil.rmtree(p)
        else:
            os.unlink(p)
        freed += n
    for r in doc['rows']:
        if r['action'] == 'delete-whole':
            old = by[r['tree']]['old']
            if os.path.islink(old) and not os.path.exists(old):
                os.unlink(old)
    log(retired, {'op': 'delete', 'items': len(its), 'entries': freed, 'list_sha256': sha})
    print(f'DELETED {len(its)} items, {freed} entries')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
