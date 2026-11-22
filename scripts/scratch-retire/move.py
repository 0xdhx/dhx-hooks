#!/usr/bin/env python3
"""move.py — retire the scratch trees an approved manifest names: rename each out of the cache and
leave a symbolic link at its old path. Nothing is deleted.

SessionStart latency brief, operator ruling F4 "Archive now, delete by list" (2026-11-21). The
manifest comes from manifest.py; the operator approves it by its sha256 and the window by running
`apply`.

  plan    --manifest M                   print what apply would do; change nothing (default)
  apply   --manifest M --approve SHA     move every tree, in manifest order, stopping at the first
                                         tree that fails a check; trees already moved stay moved
  restore --manifest M NAME...           undo: remove the link and rename the tree back
  verify  --manifest M                   every moved tree is a link to its new path, every cited path
                                         that existed opens through its old path, and the cache count
                                         (links never followed) is reported

Checks before each rename, any failure stops the run (exit 3) with that tree untouched:
  - the old path is a directory, not a link, with the manifest's st_dev:st_ino
  - the new path does not exist, and the retired root is on the same device (rename, not copy)
  - no process has its cwd, root or an open file inside the tree (/proc scan)
  - a fresh walk gives the manifest's entry count, apparent bytes and newest mtime (unchanged tree)
A tree whose old path is already a link to its new path is reported as moved and skipped.
Each move appends one JSON line to <retired>/moves.jsonl. Exit 0 on success, 2 on a usage or
approval refusal, 3 on a stopped run. Probe: tests/probes/probe-scratch-retire.sh.
"""
import argparse, hashlib, json, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from manifest import walk_tree  # noqa: E402


def load(path):
    blob = open(path, 'rb').read()
    return json.loads(blob), hashlib.sha256(blob).hexdigest()


def holders(root):
    """PIDs with cwd, root or an open fd inside root (best effort over readable /proc entries)."""
    root = os.path.realpath(root)
    found = []
    me = str(os.getpid())
    for pid in os.listdir('/proc'):
        if not pid.isdigit() or pid == me:
            continue
        links = [f'/proc/{pid}/cwd', f'/proc/{pid}/root']
        try:
            links += [f'/proc/{pid}/fd/{fd}' for fd in os.listdir(f'/proc/{pid}/fd')]
        except OSError:
            pass
        for ln in links:
            try:
                t = os.readlink(ln)
            except OSError:
                continue
            if t == root or t.startswith(root + '/'):
                found.append(pid)
                break
    return found


def moved(t):
    return os.path.islink(t['old']) and os.readlink(t['old']) == t['new'] and os.path.isdir(t['new'])


def check(t):
    if moved(t):
        return 'moved'
    old, new = t['old'], t['new']
    if os.path.islink(old) or not os.path.isdir(old):
        return f'old path is not a directory: {old}'
    st = os.lstat(old)
    if (st.st_dev, st.st_ino) != (t['dev'], t['ino']):
        return f'identity changed: {st.st_dev}:{st.st_ino} != {t["dev"]}:{t["ino"]}'
    if os.path.lexists(new):
        return f'new path exists: {new}'
    parent = os.path.dirname(new)
    probe = parent
    while not os.path.exists(probe):
        probe = os.path.dirname(probe)
    if os.stat(probe).st_dev != st.st_dev:
        return f'retired root is on another device ({probe})'
    h = holders(old)
    if h:
        return 'in use by pid ' + ','.join(h)
    now, _ = walk_tree(old, set())
    for k in ('entries', 'apparent_bytes', 'newest_mtime_ns'):
        if now[k] != t[k]:
            return f'tree changed since the manifest: {k} {t[k]} -> {now[k]}'
    return None


def cmd_plan(doc):
    for t in doc['trees']:
        if t.get('state') != 'present':
            print(f'SKIP  {t["name"]}: {t.get("state")} at manifest time')
            continue
        why = check(t)
        if why == 'moved':
            print(f'DONE  {t["name"]}: already a link to {t["new"]}')
        elif why:
            print(f'STOP  {t["name"]}: {why}')
        else:
            print(f'MOVE  {t["name"]}: {t["entries"]:,} entries  {t["old"]} -> {t["new"]}')
    return 0


def cmd_apply(doc, retired):
    log = os.path.join(retired, 'moves.jsonl')
    for t in doc['trees']:
        if t.get('state') != 'present':
            continue
        why = check(t)
        if why == 'moved':
            print(f'DONE  {t["name"]}')
            continue
        if why:
            print(f'STOP  {t["name"]}: {why}')
            return 3
        os.makedirs(os.path.dirname(t['new']), exist_ok=True)
        os.rename(t['old'], t['new'])
        try:
            os.symlink(t['new'], t['old'])
        except OSError as e:
            os.rename(t['new'], t['old'])
            print(f'STOP  {t["name"]}: link failed, rename undone ({e})')
            return 3
        with open(log, 'a') as f:
            f.write(json.dumps({'at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), 'op': 'move',
                                'name': t['name'], 'old': t['old'], 'new': t['new'],
                                'entries': t['entries']}) + '\n')
        print(f'MOVED {t["name"]}: {t["entries"]:,} entries')
    return 0


def cmd_restore(doc, retired, names):
    by = {t['name']: t for t in doc['trees']}
    rc = 0
    for n in names:
        t = by.get(n)
        if t is None or not moved(t):
            print(f'STOP  {n}: not a moved tree of this manifest')
            rc = 3
            continue
        os.unlink(t['old'])
        os.rename(t['new'], t['old'])
        with open(os.path.join(retired, 'moves.jsonl'), 'a') as f:
            f.write(json.dumps({'at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), 'op': 'restore',
                                'name': n, 'old': t['old'], 'new': t['new']}) + '\n')
        print(f'RESTORED {n}')
    return rc


def cmd_verify(doc):
    bad = 0
    for t in doc['trees']:
        if t.get('state') == 'present' and not moved(t):
            print(f'NOT-MOVED {t["name"]}')
            bad += 1
    opened = 0
    for c in doc['cited']:
        if c['kind'] == 'absent':
            continue
        try:
            if c['kind'] == 'dir':
                os.listdir(c['path'])
            else:
                with open(c['path'], 'rb') as f:
                    f.read(1)
            opened += 1
        except OSError as e:
            print(f'UNREADABLE {c["path"]}: {e.strerror}')
            bad += 1
    cache, _ = walk_tree(doc['cache'], set())
    print(f'VERIFY cited_opened={opened} problems={bad} cache_entries={cache["entries"]}')
    return 3 if bad else 0


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument('op', nargs='?', default='plan', choices=('plan', 'apply', 'restore', 'verify'))
    ap.add_argument('names', nargs='*')
    ap.add_argument('--manifest', required=True)
    ap.add_argument('--approve')
    a = ap.parse_args(argv)
    doc, sha = load(a.manifest)
    if doc.get('schema') != 1:
        print('manifest: unknown schema')
        return 2
    retired = doc['retired']
    if a.op == 'apply':
        if a.approve != sha:
            print(f'REFUSED: --approve must be this manifest\'s sha256 ({sha}); got {a.approve!r}')
            return 2
        os.makedirs(retired, exist_ok=True)
        return cmd_apply(doc, retired)
    if a.op == 'restore':
        if not a.names:
            print('restore: name at least one tree')
            return 2
        return cmd_restore(doc, retired, a.names)
    if a.op == 'verify':
        return cmd_verify(doc)
    return cmd_plan(doc)


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
