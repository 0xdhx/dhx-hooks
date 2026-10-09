#!/usr/bin/env python3
"""Fingerprint Claude Code's hook-matcher routing cluster in a bun-embedded bundle.

Usage: cc-matcher-routing-fingerprint.py [--nv 1|2] [--raw|--norm] <bundle-or-executable>
       cc-matcher-routing-fingerprint.py --print-nv   (the default normalizer version)

Prints `sha256 <hex>`, a `symbols ...` line and `norm v<N>` (exit 0), the raw or normalized
cluster text (--raw / --norm), or `UNRESOLVED <what>` on stderr (exit 2) —
never a sha for a cluster it could not fully resolve.

WHAT IS FINGERPRINTED — the five functions CC routes a hook matcher through
(the routine the disjointness probe's BASH_MATCHER_FILTER mirrors):
  S splitter    the simple-path member splitter (its two regex literals)
  R router      matcher -> bool: simple path via S, else unanchored RegExp,
                widened by A's alias/family names
  C caller      per-hook entry: normalizes the matcher via N, calls R
  N normalizer  strips the [1m]/[2m] suffix for Pre/PostModelSwitch matchers
  A alias       tool-name family/alias helper (hookMatcherFamilyNames)

HOW, AND WHY NOT BY NAME. Minified names change every build and COLLIDE across
modules inside one bundle (measured: 2.1.278 has two unrelated `function H2e(`),
so a name is never searched for bare. Each function is located from a stable
literal or from a resolved neighbour, by OFFSET:
  S  enclosing function of the ternary of both splitter regex literals
  N  enclosing function of `!=="PreModelSwitch"&&`
  C  enclosing function of `N(e.hook_event_name,`
  R  the function C calls as `R(<id>,N(e.hook_event_name` — picked among its
     same-named definitions as the one whose body calls BOTH S and A
  A  enclosing function of the `...<id>.hookMatcherFamilyNames?.(` spread
     (the other occurrences are a method definition and string tables)
The R-calls-S-and-A check is the coherence gate: an anchor that drifts onto the
wrong function fails it and resolution stops (exit 2) instead of hashing a
neighbour. Anchors are taken from the FIRST bundle copy (2.1.270+ embeds the
bundle more than once; copies are byte-identical).

NORMALIZATION — versioned, because a normalizer change moves every sha and the ledger
(config/cc-matcher-routing.tsv) records which version produced each row:
  v1  the 2026-09-19 H4 seed's, verbatim
      (reports/2026-09-19-h4-matcher-routing-fingerprint-cc-2.1.278/norm.py): a regex that
      renames every word not preceded by [A-Za-z0-9_$.] by first appearance, keeping keywords.
      Two defects, both over/under-normalization of the SAME token class: (a) a word after the
      `...` spread reads as a `.property` and stays literal, so the minifier's free choice of
      receiver name in `...h.hookMatcherFamilyNames` reads as a routing change (2.1.295:
      `...h.` -> `...y.`, nothing else moved); (b) words inside string, template and regex
      literals are renamed, so `"PostModelSwitch"` -> `"PostModelSwap"` is INVISIBLE.
      Kept only so the rows measured under it — 2.1.273/2.1.276, whose binaries are gone —
      stay reproducible (`--nv 1`); never the default.
  v2  (default, 2026-10-09) a small JS lexer. Identifiers are renamed by first appearance
      wherever they are bindings or references, including after `...`; a word after a single
      `.` (incl. `?.`) is a property name and stays literal; keywords stay literal; string,
      template-text and regex-literal bodies stay literal byte for byte, while identifiers
      inside a template `${...}` are renamed like any other code. An unterminated literal is
      UNRESOLVED (exit 2), never a sha. Numbering stays cluster-GLOBAL (not per scope): bun
      re-picks local names consistently across the cluster (2.1.295 moved g->h, h->y in all
      three functions that had them), which this absorbs; a rename confined to one function
      that collides with another function's names would still read CHANGED — loud, never silent.
The concatenation order S,R,C,N,A is fixed (under v1 it reproduces the seed's output
byte-for-byte).
"""
import hashlib
import re
import sys

KW = set("function return let const var if else for of in new try catch await async void true false null this typeof instanceof throw while do switch case break default".split())

SPLIT_ANCHOR = b'?/^[a-zA-Z0-9_|, -]+$/:/^[a-zA-Z0-9_|]+$/'
NORM_ANCHOR = b'!=="PreModelSwitch"&&'
ALIAS_RE = re.compile(rb'\.\.\.[\w$]+\.hookMatcherFamilyNames\?\.\(')
FUNC_HEAD = re.compile(rb'function ([\w$]+)\(')


class Unresolved(Exception):
    pass


def body_end(data, fstart):
    """Offset just past the brace-balanced body of the function starting at fstart."""
    b = data.find(b'{', fstart)
    if b < 0:
        return -1
    depth = 0
    e = b
    n = len(data)
    while e < n:
        c = data[e]
        if c == 0x7B:
            depth += 1
        elif c == 0x7D:
            depth -= 1
            if depth == 0:
                return e + 1
        e += 1
    return -1


def enclosing(data, off, what, window=40000):
    """(name, start, end) of the innermost `function NAME(` whose body spans off."""
    lo = max(0, off - window)
    starts = [m.start() for m in re.finditer(rb'function ', data[lo:off])]
    for s in reversed(starts):
        s += lo
        m = FUNC_HEAD.match(data, s)
        if not m:
            continue
        e = body_end(data, s)
        if e > off:
            return m.group(1).decode('latin-1'), s, e
    raise Unresolved(f'{what}: no enclosing function around offset {off}')


def definition_calling(data, name, must_call, what):
    """The `function name(` definition whose body calls every name in must_call."""
    head = b'function ' + name.encode('latin-1') + b'('
    i = 0
    seen = 0
    while True:
        i = data.find(head, i)
        if i < 0:
            break
        seen += 1
        e = body_end(data, i)
        body = data[i:e]
        if e > 0 and all(re.search(rb'(?<![\w$.])' + re.escape(c.encode('latin-1')) + rb'\(', body) for c in must_call):
            return i, e
        i += 1
    raise Unresolved(f'{what}: none of {seen} `function {name}(` definition(s) calls {"+".join(must_call)}')


def resolve(data):
    a = data.find(SPLIT_ANCHOR)
    if a < 0:
        raise Unresolved('splitter anchor (both simple-path regex literals) absent')
    S = enclosing(data, a, 'splitter')

    a = data.find(NORM_ANCHOR)
    if a < 0:
        raise Unresolved('normalizer anchor !=="PreModelSwitch"&& absent')
    N = enclosing(data, a, 'normalizer')

    call = re.compile(rb'([\w$]+)\([\w$]+,' + re.escape(N[0].encode('latin-1')) + rb'\(e\.hook_event_name,')
    m = call.search(data)
    if not m:
        raise Unresolved(f'caller: no `R(<id>,{N[0]}(e.hook_event_name,` call site')
    C = enclosing(data, m.start(), 'caller')
    r_name = m.group(1).decode('latin-1')

    m = ALIAS_RE.search(data)
    if not m:
        raise Unresolved('alias anchor ...<id>.hookMatcherFamilyNames?.( absent')
    A = enclosing(data, m.start(), 'alias')

    rs, re_ = definition_calling(data, r_name, [S[0], A[0]], 'router')
    R = (r_name, rs, re_)
    return S, R, C, N, A


def normalize_v1(s):
    """The H4 seed's normalizer, verbatim. Frozen: the v1 ledger rows depend on its bytes."""
    ids = {}

    def rep(m):
        w = m.group(0)
        if w in KW:
            return w
        return ids.setdefault(w, f"ID{len(ids)}")
    return re.sub(r'(?<![A-Za-z0-9_$.])[A-Za-z_$][A-Za-z0-9_$]*', rep, s)


IDENT = re.compile(r'[A-Za-z_$][A-Za-z0-9_$]*')
NUMBER = re.compile(r'(?:\d[A-Za-z0-9_]*(?:\.[A-Za-z0-9_]*)?|\.\d[A-Za-z0-9_]*)')
# After these, `/` starts a regex literal; after an identifier, number, `)` `]` `}` it divides.
REGEX_AFTER_KW = {'return', 'typeof', 'instanceof', 'in', 'of', 'new', 'delete', 'void',
                  'throw', 'case', 'do', 'else', 'await'}


def normalize_v2(s):
    """Rename identifiers by first appearance; keep keywords, `.property` names and the bodies
    of string / template / regex literals literal. See the module docstring (v2)."""
    ids = {}
    out = []
    n = len(s)

    def quoted(i, q):  # s[i] == q; returns index just past the closing quote
        j = i + 1
        while j < n:
            c = s[j]
            if c == '\\':
                j += 2
                continue
            if c == q:
                return j + 1
            if c == '\n':
                break
            j += 1
        raise Unresolved(f'normalizer: unterminated {q} string literal at offset {i}')

    def regex(i):  # s[i] == '/'; returns index just past the flags
        j = i + 1
        in_class = False
        while j < n:
            c = s[j]
            if c == '\\':
                j += 2
                continue
            if c == '\n':
                break
            if in_class:
                in_class = c != ']'
            elif c == '[':
                in_class = True
            elif c == '/':
                j += 1
                while j < n and (s[j].isalnum() or s[j] in '_$'):
                    j += 1
                return j
            j += 1
        raise Unresolved(f'normalizer: unterminated regex literal at offset {i}')

    def code(i, in_template):
        """Lex code from i. In a template `${...}` stop at the brace that closes it."""
        depth = 0
        prev = None  # ('id'|'kw'|'num'|'lit'|'dot'|'punct', text) of the last token
        while i < n:
            c = s[i]
            if c in ' \t\r\n':
                out.append(c)
                i += 1
                continue
            if c in '"\'':
                j = quoted(i, c)
                out.append(s[i:j]); prev = ('lit', ''); i = j
                continue
            if c == '`':
                i = template(i); prev = ('lit', '')
                continue
            if s.startswith('//', i):
                j = s.find('\n', i)
                j = n if j < 0 else j
                out.append(s[i:j]); i = j
                continue
            if s.startswith('/*', i):
                j = s.find('*/', i + 2)
                if j < 0:
                    raise Unresolved(f'normalizer: unterminated comment at offset {i}')
                out.append(s[i:j + 2]); i = j + 2
                continue
            if c == '/':
                divides = prev is not None and (
                    prev[0] in ('id', 'num', 'lit') or (prev[0] == 'punct' and prev[1] in ')]}')
                    or (prev[0] == 'kw' and prev[1] not in REGEX_AFTER_KW))
                if not divides:
                    j = regex(i)
                    out.append(s[i:j]); prev = ('lit', ''); i = j
                    continue
            m = NUMBER.match(s, i)
            if m and (c.isdigit() or prev is None or prev[0] != 'id'):
                out.append(m.group(0)); prev = ('num', ''); i = m.end()
                continue
            m = IDENT.match(s, i)
            if m:
                w = m.group(0)
                if prev is not None and prev[0] == 'dot':
                    out.append(w); prev = ('id', w)          # .property / ?.property
                elif w in KW:
                    out.append(w); prev = ('kw', w)
                else:
                    out.append(ids.setdefault(w, f"ID{len(ids)}")); prev = ('id', w)
                i = m.end()
                continue
            if s.startswith('...', i):
                out.append('...'); prev = ('punct', '...'); i += 3   # spread/rest: NOT a property dot
                continue
            if c == '.':
                out.append(c); prev = ('dot', '.'); i += 1
                continue
            if in_template:
                if c == '{':
                    depth += 1
                elif c == '}':
                    if depth == 0:
                        return i
                    depth -= 1
            out.append(c); prev = ('punct', c); i += 1
        if in_template:
            raise Unresolved('normalizer: unterminated template ${...} expression')
        return i

    def template(i):  # s[i] == '`'; returns index just past the closing backtick
        out.append('`')
        j = i + 1
        while j < n:
            c = s[j]
            if c == '\\':
                out.append(s[j:j + 2]); j += 2
                continue
            if c == '`':
                out.append('`')
                return j + 1
            if s.startswith('${', j):
                out.append('${')
                j = code(j + 2, True)
                out.append('}')
                j += 1
                continue
            out.append(c); j += 1
        raise Unresolved(f'normalizer: unterminated template literal at offset {i}')

    code(0, False)
    return ''.join(out)


NORMALIZERS = {1: normalize_v1, 2: normalize_v2}
NORM_VERSION = 2


def main(argv):
    mode = 'sha'
    nv = NORM_VERSION
    args = list(argv)
    if args == ['--print-nv']:
        print(NORM_VERSION)
        return 0
    if len(args) >= 2 and args[0] == '--nv':
        if args[1] not in ('1', '2'):
            print(f'unknown normalizer version {args[1]!r} (known: 1, 2)', file=sys.stderr)
            return 64
        nv = int(args[1])
        args = args[2:]
    if args and args[0] in ('--raw', '--norm'):
        mode = args.pop(0)[2:]
    if len(args) != 1:
        print('usage: cc-matcher-routing-fingerprint.py [--nv 1|2] [--raw|--norm] <bundle>', file=sys.stderr)
        return 64
    try:
        data = open(args[0], 'rb').read()
    except OSError as e:
        print(f'UNRESOLVED unreadable input: {e}', file=sys.stderr)
        return 2
    try:
        parts = resolve(data)
        raw = '\n'.join(data[s:e].decode('latin-1') for _, s, e in parts)
        norm = NORMALIZERS[nv](raw)
    except Unresolved as e:
        print(f'UNRESOLVED {e}', file=sys.stderr)
        return 2
    if mode == 'raw':
        sys.stdout.write(raw)
        return 0
    if mode == 'norm':
        sys.stdout.write(norm)
        return 0
    print('sha256 ' + hashlib.sha256(norm.encode('latin-1')).hexdigest())
    print('symbols ' + ' '.join(f'{k}={p[0]}' for k, p in zip('SRCNA', parts)))
    print(f'norm v{nv}')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
