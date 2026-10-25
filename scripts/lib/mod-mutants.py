#!/usr/bin/env python3
"""mod-mutants.py — negative controls for a mod's tests: every mutant in a spec (one check removed
from a scratch copy of the mod) must turn `claude plugin test` red.

usage: python3 -I scripts/lib/mod-mutants.py <mod dir> <spec.json> <claude binary>

The spec is tests/mod-mutants/<mod>.json: {"mod", "about", "mutants": [{name, file, old, new}]},
`file` relative to the mod, `old` an exact fragment that must occur exactly once. Run by
scripts/check-mods.sh as its fourth gate for any mod that has a spec.

The unmutated copy runs first and must be green with a non-zero pass count: a dead harness reds
every mutant and proves nothing, so it is an error (exit 2), never a pass. A fragment that is not
exactly once in its file is an error too (the code moved: re-cut the mutant, never drop it).
Exit 0 every mutant red · 1 a mutant survived · 2 harness or spec error. Writes only under one
mkdtemp root, removed on exit.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile


USAGE = 'usage: python3 -I scripts/lib/mod-mutants.py <mod dir> <spec.json> <claude binary>'


def suite(binary, d):
    r = subprocess.run([binary, 'plugin', 'test', d], capture_output=True, text=True)
    m = re.findall(r'^\s*(\d+) pass$', r.stdout + r.stderr, re.M)
    return r.returncode, int(m[-1]) if m else 0


def main():
    if len(sys.argv) != 4:
        print(USAGE, file=sys.stderr)
        return 2
    mod, spec_path, binary = sys.argv[1:]
    spec = json.load(open(spec_path))
    mutants = spec['mutants']
    root = tempfile.mkdtemp(prefix='mod-mutants-')
    try:
        base = os.path.join(root, 'base')
        shutil.copytree(mod, base)
        rc, n = suite(binary, base)
        if rc != 0 or n == 0:
            print(f'    mutants: ERROR — the unmutated suite is not green (rc={rc}, {n} pass)')
            return 2
        survived = []
        for i, m in enumerate(mutants, 1):
            d = os.path.join(root, f'm{i}')
            shutil.copytree(mod, d)
            p = os.path.join(d, m['file'])
            src = open(p).read()
            if src.count(m['old']) != 1:
                print(f"    mutants: ERROR — '{m['name']}': its fragment is not exactly once in {m['file']} (re-cut it)")
                return 2
            open(p, 'w').write(src.replace(m['old'], m['new']))
            rc, _ = suite(binary, d)
            if rc == 0:
                survived.append(m['name'])
            shutil.rmtree(d)
        for name in survived:
            print(f'    mutant survived (suite green with the check removed): {name}')
        print(f'    mutants: {len(mutants) - len(survived)}/{len(mutants)} red (unmutated {n} pass)')
        return 1 if survived else 0
    finally:
        shutil.rmtree(root, ignore_errors=True)


if __name__ == '__main__':
    sys.exit(main())
