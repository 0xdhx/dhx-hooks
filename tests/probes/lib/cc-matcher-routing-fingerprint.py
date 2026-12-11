#!/usr/bin/env python3
"""Fingerprint Claude Code's hook-matcher routing cluster in a bun-embedded bundle.

Usage: cc-matcher-routing-fingerprint.py [--nv 1|2|3|4|5|6] [--raw|--norm] <bundle-or-executable>
       cc-matcher-routing-fingerprint.py --print-nv   (the default normalizer version)

Prints `sha256 <hex>`, a `symbols ...` line and `norm v<N>` (exit 0), the raw or normalized
cluster text (--raw / --norm), or `UNRESOLVED <what>` on stderr (exit 2) —
never a sha for a cluster it could not fully resolve.

COMPILED BUILDS (2026-12-10). From 2.1.341 Claude Code ships compiled ahead of time: the executable
keeps Bun's module table but its JavaScript modules carry no source, so there is no cluster to hash.
Before any anchor search the input is classified by scripts/lib/cc-build-kind.js (the repo's one
classifier; it is asked only when the file's last 16 MiB hold Bun's trailer, the same window it
scans, so a bundle or fixture never pays a node start). On a POSITIVE `aot` verdict the lib prints
  UNMEASURED <ver>: compiled ahead of time — routing fingerprint not readable; measured by
  tests/probes/probe-cc-matcher-routing-live.sh
(one line, on stderr) and exits 4. `js-bundle`, `unknown`, no node, or a classifier that fails take
the anchor path unchanged, so an unparseable file still reds UNRESOLVED (exit 2) on a moved anchor.
<ver> is the file's name when it is a dotted triple (the installed layout), else its path.

WHAT IS FINGERPRINTED — the functions CC routes a hook matcher through (the routine the
disjointness probe's BASH_MATCHER_FILTER mirrors): five under v1/v2, six under v3-v5, seven under v6:
  S splitter    the simple-path member splitter (its two regex literals)
  R router      matcher -> bool: simple path via S, else unanchored RegExp,
                widened by A's alias/family names
  C predicate   the matcher predicate CC's OTHER matcher paths share: normalizes the matcher via N,
                calls R. Through 2.1.312 a per-hook entry `let s=<tool>(e);if(s===void 0||!n)return!0;…`;
                from 2.1.316 a predicate factory `return(s)=>R(s,N(e.hook_event_name,n),…)`. Its
                callers (2.1.316) are hookMatcherMatches (`_Re`: the PostToolUse shell-hook check, the
                device-hook path) and forwardedUnderMatchingToolName (`dWo`: the payload rewrite for a
                hook met through another tool's family name, the Monitor -> Bash route, HP-102). It is
                NOT the per-hook gate of settings and plugin hooks — that is D, and has been a separate
                function since at least 2.1.301 (the oldest build whose bytes are kept). Kept, and
                hashed, for the paths it does govern.
  D dispatch    (v6) the gate getMatchingHooks runs every settings / plugin hook's matcher through:
                `D(matcher,tool,other,input,aliases){let y=input.hook_event_name;return tool===void
                0||!matcher||R(tool,N(y,matcher),PERMISSIVE.has(y),aliases,other,tool_input)}` — a
                missing tool name matches everything, an empty matcher matches everything, else R.
                2.1.301-2.1.316 carry it byte for byte up to names (`HVr` ... `Qxn`).
  N normalizer  strips the [1m]/[2m] suffix for Pre/PostModelSwitch matchers
  A alias       tool-name family/alias helper (hookMatcherFamilyNames)
  X compile     (v3+) matcher -> regex-like. CC 2.1.296 split it out of R (minified `ZIn`):
                `if(!G())return new RegExp(m)`, else CC's own regex subset, or throw. Through
                2.1.295 R ran `new RegExp(m)` inline: X is then ABSENT (`X=-`), never a
                fragment of R promoted to a role — those bytes are already hashed as R.
  G gate        (v3+) the predicate X tests before `new RegExp` (2.1.296: `Ce` -> `oj` ->
                `host.launchOptions.diskless()`). PINNED, not hashed: G must be a nullary
                `return <x>().host.launchOptions.diskless()`, directly or through ONE nullary
                `return H()` delegate, or resolution stops (exit 2). Not hashed because the
                name `Ce` has seven unrelated definitions per bundle copy and X's module
                imports it from another module, so the right one is found only by import ->
                export resolution, and its body is a one-call wrapper into host plumbing: a
                hash would either stop at `return oj()` or churn with host internals that do
                not route matchers. The pin checks the one fact the mirror relies on — a
                local session (diskless false) takes `new RegExp`.
  E error link  (v5) R's `catch(e){if(e instanceof E)throw e` must rethrow the class X throws
                (`throw new E(`): the one tie between X and R that v4's shared numbering
                carried by spelling, and v5 no longer numbers in common. CHECKED, not hashed;
                printed `E=<name>`, or `E=-` when R rethrows nothing.

HOW, AND WHY NOT BY NAME. Minified names change every build and COLLIDE across
modules inside one bundle (measured: 2.1.278 has two unrelated `function H2e(`),
so a name is never searched for bare. Each function is located from a stable
literal or from a resolved neighbour, by OFFSET:
  S  enclosing function of the ternary of both splitter regex literals
  N  enclosing function of `!=="PreModelSwitch"&&`
  C  enclosing function of `N(e.hook_event_name,` (v6: `N(<id>.hook_event_name,`, any payload
     name — the v1-v5 spelling depends on the minifier calling the payload `e`; D, whose normalizer
     argument is a hoisted local `y`, matches neither, so the loosening never moves C onto D)
  R  the function C calls as `R(<id>,N(e.hook_event_name` — picked among its
     same-named definitions as the one whose body calls BOTH S and A
  D  (v6) the function holding the literal `` `Getting matching hook commands for ${ `` (getMatchingHooks;
     the backtick and `${` skip the bytecode string table's copy of the words) is located; every
     function F it calls as `F(<id>.matcher,` must have exactly one `function F(` definition inside
     getMatchingHooks' bun module, or be its unaliased import from the one module that exports it (names
     collide across modules: 2.1.316 also has an unrelated two-parameter `function Qxn(` session-label
     formatter). PINNED to R: exactly ONE such F may call R by a name that binds to the resolved R — R's
     one definition in that module, not shadowed inside F — and that F is D. Through 2.1.329 F was the
     only callee; 2.1.330 added `wot`, a word test of the matcher against the REPL / Eval / Poll names
     that getMatchingHooks applies before D (its own selection: located, not hashed; the inert verdict
     compares it as role P). A missing anchor, no callee, a callee that cannot be located, zero or two
     callees passing the pin is UNRESOLVED; D is never absent.
  A  enclosing function of the `...<id>.hookMatcherFamilyNames?.(` spread
     (the other occurrences are a method definition and string tables)
  X  the function R calls as `try{let <id>=X(<R's matcher parameter>)` — picked among its
     same-named definitions as the one containing `new RegExp(`; `try{let <id>=new
     RegExp(<matcher>)` instead means X is absent; neither shape is UNRESOLVED
  E  each of the two names is traced to the module that defines it as `class <name>` and lists
     it in an `export{`: through its own module's definition, else through that module's
     `import{..}` item (`a as b` maps b back to a), then to the one exporting module. The two
     traces must land on the same module bytes and name. A trace with no exporter or with two
     distinct exporting modules, an input without bun module markers, or two different classes
     is UNRESOLVED: the import path is not mapped to a module, so ambiguity stops.
  G  the `<G>` of X's `if(!<G>())return new RegExp(` guard (no such guard: `G=-`, and X's
     changed text already moves the sha). G is X's module's own definition, else the import
     `import{..,G,..}from"..."` in X's module resolved to the module (`// @bun @bytecode`
     section) that defines `function G(` and lists G in its `export{`. More than one such
     exporter with differing text is UNRESOLVED: the import path cannot be mapped to a
     module without bun's module table, so ambiguity stops rather than guesses.
The R-calls-S-and-A check is the coherence gate: an anchor that drifts onto the
wrong function fails it and resolution stops (exit 2) instead of hashing a
neighbour. X's `new RegExp(` check is its gate, and G's pin is G's. Anchors are
taken from the FIRST bundle copy (2.1.270+ embeds the bundle more than once;
copies are byte-identical).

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
  v2  (2026-10-09) a small JS lexer. Identifiers are renamed by first appearance
      wherever they are bindings or references, including after `...`; a word after a single
      `.` (incl. `?.`) is a property name and stays literal; keywords stay literal; string,
      template-text and regex-literal bodies stay literal byte for byte, while identifiers
      inside a template `${...}` are renamed like any other code. An unterminated literal is
      UNRESOLVED (exit 2), never a sha. Numbering stays cluster-GLOBAL (not per scope): bun
      re-picks local names consistently across the cluster (2.1.295 moved g->h, h->y in all
      three functions that had them), which this absorbs; a rename confined to one function
      that collides with another function's names would still read CHANGED — loud, never silent
      (v4 closes that for X, the one role in another module; the five share one module).
  v3  (2026-10-10) the v2 lexer over a SIX-role cluster: S,R,C,N,A then X when present.
      A version, not a flag, because a new role moves every sha that has an X. Where X is absent
      (through 2.1.295) the hashed text is v2's byte for byte, so a pre-2.1.296 build has the
      same sha under v2 and v3. v2 stays reproducible by `--nv 2`, which never resolves X or G.
      `norm` in the ledger therefore names the fingerprint version (normalizer + cluster).
      Defect: X sits in ANOTHER bun module than the five, so bun picks its local names
      independently, yet v3 numbered them in the cluster-global sequence. 2.1.300 re-picked X's
      parameter and locals (t->e, e->t, n->o; `e` now also a cluster name) and nothing else:
      v3 read CHANGED. Kept reproducible by `--nv 3`.
  v4  (2026-10-14) v3's cluster and lexer, with the names BOUND inside X — its
      parameters and every nested parameter / let / const / var / catch / function binding
      (`bound_names`) — numbered by first appearance within X as `L0, L1, ...`, a namespace of
      their own. Everything else in X (X's own name, which the router's call refers to; free
      names: the gate, the subset engine, the error class, module constants, globals) keeps the
      cluster-global `ID<n>`. A rename of X's locals therefore cannot move the sha, while a
      changed binding structure still does (two different locals stay two names; a reference
      rebound to another local moves the sha). Where X is absent the text is v3's byte for byte,
      so a pre-2.1.296 build has the same sha under v2, v3 and v4. A binding shape `bound_names`
      does not recognize leaves its name global: the v3 reading, loud, never a merge.
      Defect: X's FREE names still shared the cluster's numbering, yet X's module picks them
      independently. 2.1.301 spelled X's private helper `K` like R's loop variable `K` (2.1.300:
      `G`), one placeholder for two bindings: v4 read CHANGED with routing unchanged. Kept
      reproducible by `--nv 4`.
  v5  (2026-10-16) v4's six-role cluster, with X normalized APART: every identifier in X
      (its own name, locals, free names, globals) is numbered by first appearance within X as
      `X0, X1, ...`; the five cluster functions are numbered exactly as before. A spelling shared
      between X and the cluster therefore never merges two names. X's three real ties to the
      cluster are checked instead of numbered: R's call site is how X is found, G is pinned, and E
      proves the rethrown class is the thrown one. Where X is absent the text is v4's (= v2's)
      byte for byte. Carried over from every version: a rename of a name used once is invisible
      under first-appearance numbering.
      Defect: it hashed C as the per-hook gate, but getMatchingHooks gates every settings / plugin
      hook through D, which v5 never read. A change to D (say `tool===void 0||` dropped, so a call
      without a tool name stops matching every hook) read `unchanged`, and /ccup's matcher-record.sh
      auto-recorded it. D has been separate since at least 2.1.301, so every v5 row from 2.1.301 on
      was blind to it; D's text is identical up to names across 2.1.301, 2.1.302, 2.1.304, 2.1.310,
      2.1.312 and 2.1.316 (measured 2026-10-31), so no recorded build hid a D change. Kept
      reproducible by `--nv 5`, the version the 2.1.281 and 2.1.296 fixtures (no getMatchingHooks)
      are checked under.
  v6  (default, 2026-10-31) v5 plus the seventh role D, hashed after A in the cluster's text: D's
      own name and every name bound in D (`bound_names` plus the function name) take v4's positional
      `L<n>` numbering, so a re-pick of D's name or parameters cannot move the sha; D's free names (R,
      N, the permissive event set) share the cluster's numbering, because D sits in the same bun module
      as the five and those are the same bindings — R's is also pinned. X stays apart, as in v5. The C
      locator reads `<id>.hook_event_name` (above). Unlike X, D is never absent: v6 is UNRESOLVED on an
      input without getMatchingHooks.
The concatenation order S,R,C,N,A[,D][,X] is fixed (under v1 it reproduces the seed's output
byte-for-byte).
"""
import hashlib
import os
import re
import subprocess
import sys

BUN_TRAILER = b'\n---- Bun! ----\n'
BUILD_KIND_TAIL = 16 * 1024 * 1024   # cc-build-kind.js TAIL_SCAN: a trailer outside it reads `unknown` there too
BUILD_KIND_JS = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', '..', 'scripts', 'lib', 'cc-build-kind.js')
UNMEASURED_EXIT = 4


def build_kind(path):
    """cc-build-kind.js's verdict for path: 'aot', 'js-bundle' or 'unknown'. Never infers `aot`: a file
    without Bun's trailer in its last 16 MiB, a missing node, a non-zero exit or unparseable output all
    read 'unknown', which callers treat exactly as before this check existed."""
    try:
        with open(path, 'rb') as f:
            size = os.fstat(f.fileno()).st_size
            f.seek(max(0, size - BUILD_KIND_TAIL))
            if BUN_TRAILER not in f.read():
                return 'unknown'
        r = subprocess.run(['node', BUILD_KIND_JS, path], capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.SubprocessError):
        return 'unknown'
    kind = r.stdout.split('\t', 1)[0] if r.returncode == 0 else ''
    return kind if kind in ('aot', 'js-bundle') else 'unknown'

KW = set("function return let const var if else for of in new try catch await async void true false null this typeof instanceof throw while do switch case break default".split())

SPLIT_ANCHOR = b'?/^[a-zA-Z0-9_|, -]+$/:/^[a-zA-Z0-9_|]+$/'
NORM_ANCHOR = b'!=="PreModelSwitch"&&'
ALIAS_RE = re.compile(rb'\.\.\.[\w$]+\.hookMatcherFamilyNames\?\.\(')
FUNC_HEAD = re.compile(rb'function ([\w$]+)\(')
PARAMS = re.compile(rb'function [\w$]+\(([^)]*)\)')
COMPILE_SITE = re.compile(rb'try\{let [\w$]+=(new )?([\w$]+)\(([\w$]+)\)')
MODULE_MARK = b'// @bun @bytecode'
# v6 dispatch caller D: the template literal getMatchingHooks logs (the backtick and `${` keep the
# bytecode string table's copy of the same words from matching), and its per-hook matcher calls.
DISPATCH_ANCHOR = b'`Getting matching hook commands for ${'
MATCHER_CALL = re.compile(rb'(?<![\w$.])([\w$]+)\([\w$]+\.matcher,')
NORM_VERSION_DEFAULT = 6
IMPORT_RE = re.compile(rb'import\{([^}]*)\}from"[^"]*"')
DISKLESS = rb'return (?:[\w$]+\(\)|[\w$]+)\.host\.launchOptions\.diskless\(\)\}'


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


def resolve(data, nv=NORM_VERSION_DEFAULT):
    a = data.find(SPLIT_ANCHOR)
    if a < 0:
        raise Unresolved('splitter anchor (both simple-path regex literals) absent')
    S = enclosing(data, a, 'splitter')

    a = data.find(NORM_ANCHOR)
    if a < 0:
        raise Unresolved('normalizer anchor !=="PreModelSwitch"&& absent')
    N = enclosing(data, a, 'normalizer')

    # v6 reads the payload's name as any identifier, not the minifier's choice `e`; v1-v5 keep `e`
    # so the rows measured under them stay reproducible byte for byte.
    payload = rb'[\w$]+' if nv >= 6 else rb'e'
    call = re.compile(rb'([\w$]+)\([\w$]+,' + re.escape(N[0].encode('latin-1')) + rb'\(' + payload + rb'\.hook_event_name,')
    m = call.search(data)
    if not m:
        raise Unresolved(f'caller: no `R(<id>,{N[0]}({"<id>" if nv >= 6 else "e"}.hook_event_name,` call site')
    C = enclosing(data, m.start(), 'caller')
    r_name = m.group(1).decode('latin-1')

    m = ALIAS_RE.search(data)
    if not m:
        raise Unresolved('alias anchor ...<id>.hookMatcherFamilyNames?.( absent')
    A = enclosing(data, m.start(), 'alias')

    rs, re_ = definition_calling(data, r_name, [S[0], A[0]], 'router')
    R = (r_name, rs, re_)
    return S, R, C, N, A


def resolve_dispatch(data, R):
    """(v6) (name, start, end) of D, the function getMatchingHooks calls per hook as
    `D(<id>.matcher, …)`, resolved inside getMatchingHooks' own module; pinned to call R.
    2.1.330 added a second `F(<id>.matcher,` callee (`wot`, a word test of the matcher against the
    REPL / Eval / Poll names, getMatchingHooks' own pre-filter): every callee must be located, and
    exactly one may pass the pin — that one is D, the rest are getMatchingHooks' selection, located
    through and never hashed (the probe's WHAT IT DOES NOT CLAIM)."""
    a = data.find(DISPATCH_ANCHOR)
    if a < 0:
        raise Unresolved('dispatch caller: anchor `Getting matching hook commands for ${` (getMatchingHooks) absent')
    M = enclosing(data, a, 'dispatch caller (getMatchingHooks)')
    names = {m.group(1) for m in MATCHER_CALL.finditer(data, M[1], M[2])}
    if not names:
        raise Unresolved(f'dispatch caller: getMatchingHooks {M[0]} makes 0 distinct `F(<id>.matcher,` call(s)'
                         ' (none; at least one expected)')
    located = [_locate_callee(data, M[1], d) for d in sorted(names)]
    pinned = [c for c in located if _calls_router(data, c, R)]
    if len(located) == 1 and not pinned:
        raise Unresolved(f'dispatch caller: {located[0][0]} does not call the resolved router {R[0]}'
                         ' (defined once in its module, unshadowed)')
    if len(pinned) != 1:
        raise Unresolved(f'dispatch caller: getMatchingHooks {M[0]} makes {len(names)} distinct `F(<id>.matcher,` call(s)'
                         f' ({",".join(c[0] for c in located)}), {len(pinned)} of them calling the resolved router'
                         f' {R[0]} (exactly one expected)')
    return pinned[0][:3]


def _locate_callee(data, m_start, d):
    """(name, start, end, lo, hi) of the one definition of matcher callee d that getMatchingHooks'
    module binds: its own, else the one exporter of an unaliased import."""
    lo, hi = module_of(data, m_start)
    head = b'function ' + d + b'('
    defs = []
    i = data.find(head, lo, hi)
    while i >= 0:
        defs.append(i)
        i = data.find(head, i + 1, hi)
    if not defs:
        # 2.1.329 moved D into another chunk that getMatchingHooks' module imports (`import{..,D,..}
        # from"/$bunfs/root/chunk-….js"`). Map it as resolve_gate maps G: an unaliased import, to
        # the one module that defines `function D(` and lists D in its `export{`; byte-identical
        # bundle copies collapse, and two distinct exporters stop resolution.
        imported = any(n.strip() == d for im in IMPORT_RE.finditer(data, lo, hi) for n in im.group(1).split(b','))
        if not imported:
            raise Unresolved(f'dispatch caller: 0 `function {d.decode("latin-1")}(` definition(s) in getMatchingHooks\''
                             ' module, and it does not import that name')
        found = {}  # definition text -> offset
        i = data.find(head)
        while i >= 0:
            mlo, mhi = module_of(data, i)
            ex = data.rfind(b'export{', i, mhi)
            e = body_end(data, i)
            if ex >= 0 and e > 0 and d in (n.strip() for n in data[ex + 7:data.find(b'}', ex)].split(b',')):
                found.setdefault(data[i:e], i)
            i = data.find(head, i + 1)
        if len(found) != 1:
            raise Unresolved(f'dispatch caller: {len(found)} distinct modules define and export {d.decode("latin-1")}'
                             ' (the import cannot be mapped to one)')
        defs = [next(iter(found.values()))]
        lo, hi = module_of(data, defs[0])
    if len(defs) != 1:
        raise Unresolved(f'dispatch caller: {len(defs)} `function {d.decode("latin-1")}(` definition(s) in getMatchingHooks\''
                         ' module (exactly one expected)')
    ds, de = defs[0], body_end(data, defs[0])
    if de < 0:
        raise Unresolved(f'dispatch caller: {d.decode("latin-1")} has no balanced body')
    return d.decode('latin-1'), ds, de, lo, hi


def _calls_router(data, c, R):
    """The pin: the callee calls R by a name that binds to the resolved R — R's one definition in
    the callee's module, not shadowed inside the callee."""
    name, ds, de, lo, hi = c
    r = R[0].encode('latin-1')
    rdefs = [m.start() + lo for m in re.finditer(rb'function ' + re.escape(r) + rb'\(', data[lo:hi])]
    body = data[ds:de]
    head_len = len(b'function ' + name.encode('latin-1') + b'(')
    return (rdefs == [R[1]] and bool(re.search(rb'(?<![\w$.])' + re.escape(r) + rb'\(', body[head_len:]))
            and R[0] not in bound_names(body.decode('latin-1')))


def definition_containing(data, name, needle, what):
    """The first `function name(` definition whose body contains needle."""
    head = b'function ' + name.encode('latin-1') + b'('
    i = 0
    seen = 0
    while True:
        i = data.find(head, i)
        if i < 0:
            break
        seen += 1
        e = body_end(data, i)
        if e > 0 and needle in data[i:e]:
            return i, e
        i += 1
    raise Unresolved(f'{what}: none of {seen} `function {name}(` definition(s) contains {needle.decode()}')


def module_of(data, off):
    """(start, end) of the bun module section (`// @bun @bytecode` .. next one) holding off."""
    s = data.rfind(MODULE_MARK, 0, off)
    e = data.find(MODULE_MARK, off)
    return (0 if s < 0 else s), (len(data) if e < 0 else e)


def resolve_compile(data, R):
    """(name, start, end) of X, or None when R builds the regex inline (pre-2.1.296)."""
    m = PARAMS.match(data, R[1])
    params = m.group(1).split(b',') if m else []
    if len(params) < 2:
        raise Unresolved(f'compile: router {R[0]} has no matcher parameter')
    m = COMPILE_SITE.search(data, R[1], R[2])
    if not m or m.group(3) != params[1]:
        raise Unresolved(f'compile: router {R[0]} has no `try{{let <id>=<X>({params[1].decode()})` site')
    if m.group(1):
        if m.group(2) != b'RegExp':
            raise Unresolved(f'compile: router {R[0]} constructs `new {m.group(2).decode()}(`, not RegExp')
        return None
    x = m.group(2).decode('latin-1')
    xs, xe = definition_containing(data, x, b'new RegExp(', 'compile')
    return x, xs, xe


def nullary_body(data, name, lo, hi):
    """Offsets of the `function name(){` definitions inside [lo, hi)."""
    head = b'function ' + name + b'(){'
    out, i = [], data.find(head, lo, hi)
    while i >= 0:
        out.append(i)
        i = data.find(head, i + 1, hi)
    return out


def gate_text(data, gs, name):
    """G's definition, plus its delegate's when G is a nullary `return H()` with one H in G's
    module — the bytes the pin reads, and the identity two exporting modules are compared by."""
    body = data[gs:body_end(data, gs)]
    m = re.fullmatch(rb'function ' + re.escape(name) + rb'\(\)\{return ([\w$]+)\(\)\}', body)
    if m:
        lo, hi = module_of(data, gs)
        hs = nullary_body(data, m.group(1), lo, hi)
        if len(hs) == 1:
            return body, m.group(1), data[hs[0]:body_end(data, hs[0])]
    return body, None, None


def pin_gate(data, gs, name):
    """'G' or 'G>H' if G is a diskless predicate (directly or via one nullary delegate H)."""
    body, h, hbody = gate_text(data, gs, name)
    if re.fullmatch(rb'function ' + re.escape(name) + rb'\(\)\{' + DISKLESS, body):
        return name.decode('latin-1')
    if h and re.fullmatch(rb'function ' + re.escape(h) + rb'\(\)\{' + DISKLESS, hbody):
        return f'{name.decode("latin-1")}>{h.decode("latin-1")}'
    raise Unresolved(f'compile gate: {name.decode()} is not `return <x>().host.launchOptions.diskless()`'
                     f' (directly or via one nullary delegate): {body[:120].decode("latin-1")}')


def resolve_gate(data, X):
    """The pinned gate X tests before `new RegExp`, as 'G' / 'G>H', or '-' when X has no guard."""
    m = PARAMS.match(data, X[1])
    param = m.group(1) if m else b''
    m = re.search(rb'if\(!([\w$]+)\(\)\)return new RegExp\(' + re.escape(param) + rb'\)', data[X[1]:X[2]])
    if not m:
        return '-'
    g = m.group(1)
    lo, hi = module_of(data, X[1])
    local = nullary_body(data, g, lo, hi)
    if local:
        if len(local) > 1:
            raise Unresolved(f'compile gate: {len(local)} `function {g.decode()}(` in the compile module')
        return pin_gate(data, local[0], g)
    imported = any(n.strip() == g for im in IMPORT_RE.finditer(data, lo, hi) for n in im.group(1).split(b','))
    if not imported:
        raise Unresolved(f'compile gate: {g.decode()} is neither defined in nor imported by the compile module')
    found = {}  # gate text -> offset; byte-identical bundle copies collapse to one
    for gs in nullary_body(data, g, 0, len(data)):
        _, mhi = module_of(data, gs)
        ex = data.rfind(b'export{', gs, mhi)
        if ex >= 0 and g in (n.strip() for n in data[ex + 7:data.find(b'}', ex)].split(b',')):
            found.setdefault(gate_text(data, gs, g), gs)
    if len(found) != 1:
        raise Unresolved(f'compile gate: {len(found)} distinct modules define and export {g.decode()}'
                         ' (the import cannot be mapped to one)')
    return pin_gate(data, next(iter(found.values())), g)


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


def normalize_v2(s, local=None, tokens=None, prefix='ID'):
    """Rename identifiers by first appearance; keep keywords, `.property` names and the bodies
    of string / template / regex literals literal. See the module docstring (v2).
    local=(offset, names) (v4): an identifier in `names` at or past `offset` takes its number from
    a second, positional namespace (`L<n>`) instead of the cluster-global one (`ID<n>`).
    tokens=list: also record each code token as (kind, text); kind is id|prop|kw|num|lit|punct|dot.
    prefix (v5): the placeholder stem of the global namespace (`ID` for the cluster, `X` for X)."""
    ids = {}
    lids = {}
    out = []
    n = len(s)

    def rec(kind, text):
        if tokens is not None:
            tokens.append((kind, text))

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
                out.append(s[i:j]); prev = ('lit', ''); rec('lit', ''); i = j
                continue
            if c == '`':
                rec('lit', ''); i = template(i); prev = ('lit', '')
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
                    out.append(s[i:j]); prev = ('lit', ''); rec('lit', ''); i = j
                    continue
            m = NUMBER.match(s, i)
            if m and (c.isdigit() or prev is None or prev[0] != 'id'):
                out.append(m.group(0)); prev = ('num', ''); rec('num', ''); i = m.end()
                continue
            m = IDENT.match(s, i)
            if m:
                w = m.group(0)
                if prev is not None and prev[0] == 'dot':
                    out.append(w); prev = ('id', w); rec('prop', w)          # .property / ?.property
                elif w in KW:
                    out.append(w); prev = ('kw', w); rec('kw', w)
                elif local is not None and i >= local[0] and w in local[1]:
                    out.append(lids.setdefault(w, f"L{len(lids)}")); prev = ('id', w); rec('id', w)
                else:
                    out.append(ids.setdefault(w, f"{prefix}{len(ids)}")); prev = ('id', w); rec('id', w)
                i = m.end()
                continue
            if s.startswith('...', i):
                out.append('...'); prev = ('punct', '...'); rec('punct', '...'); i += 3   # spread/rest: NOT a property dot
                continue
            if c == '.':
                out.append(c); prev = ('dot', '.'); rec('dot', '.'); i += 1
                continue
            if in_template:
                if c == '{':
                    depth += 1
                elif c == '}':
                    if depth == 0:
                        return i
                    depth -= 1
            out.append(c); prev = ('punct', c); rec('punct', c); i += 1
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


CLOSE = {'(': ')', '[': ']', '{': '}'}


def bound_names(text):
    """(v4) The names BOUND inside one function's text: parameters of the function and of every
    nested function, method shorthand, arrow and `catch`; `let`/`const`/`var` declarators,
    destructuring included; nested `function` names. The function's own name is not bound here
    (the router's call refers to it), and neither is any name only referenced. A binding shape
    this does not recognize leaves its name in the cluster-global namespace — the v3 reading,
    over-sensitive (loud), never a merge of two names."""
    toks = []
    normalize_v2(text, tokens=toks)
    n = len(toks)
    names = set()

    def match(j):  # index of the bracket closing toks[j]
        o, c, d = toks[j][1], CLOSE[toks[j][1]], 0
        for k in range(j, n):
            if toks[k] == ('punct', o):
                d += 1
            elif toks[k] == ('punct', c):
                d -= 1
                if d == 0:
                    return k
        return n

    def opening(k):  # index of the `(` matching the `)` at toks[k]
        d = 0
        for m in range(k, -1, -1):
            if toks[m] == ('punct', ')'):
                d += 1
            elif toks[m] == ('punct', '('):
                d -= 1
                if d == 0:
                    return m
        return k

    def skip_expr(k, limit):  # past an initializer / default value: to `,` `;` or a closer at depth 0
        d = 0
        while k < limit:
            t = toks[k]
            if t[0] == 'punct' and t[1] in '([{':
                d += 1
            elif t[0] == 'punct' and t[1] in ')]}':
                if d == 0:
                    return k
                d -= 1
            elif d == 0 and (t in (('punct', ','), ('punct', ';'), ('kw', 'in'), ('kw', 'of'))):
                return k
            k += 1
        return k

    def pattern(j):  # one binding pattern at toks[j]; returns the index past it
        if j >= n:
            return j
        t = toks[j]
        if t == ('punct', '...'):
            return pattern(j + 1)
        if t[0] == 'id':
            names.add(t[1])
            return j + 1
        if t in (('punct', '['), ('punct', '{')):
            close, k, obj = match(j), j + 1, t[1] == '{'
            while k < close:
                if toks[k] == ('punct', ','):
                    k += 1
                    continue
                if obj and toks[k] == ('punct', '['):            # [computed]: pattern
                    k = match(k) + 1
                    k = pattern(k + 1) if k < close and toks[k] == ('punct', ':') else k
                elif obj and k + 1 < close and toks[k + 1] == ('punct', ':'):
                    k = pattern(k + 2)                               # key: pattern
                else:
                    k = pattern(k)
                if k < close and toks[k] == ('punct', '='):
                    k = skip_expr(k + 1, close)
            return close + 1
        return j + 1

    def params(j):  # toks[j] == '('
        close, k = match(j), j + 1
        while k < close:
            if toks[k] == ('punct', ','):
                k += 1
                continue
            k = pattern(k)
            if k < close and toks[k] == ('punct', '='):
                k = skip_expr(k + 1, close)

    for j, t in enumerate(toks):
        nxt = toks[j + 1] if j + 1 < n else None
        if t == ('kw', 'function'):
            k = j + 1
            if nxt is not None and nxt[0] == 'id':
                if j > 0:
                    names.add(nxt[1])
                k += 1
            if k < n and toks[k] == ('punct', '('):
                params(k)
        elif t in (('kw', 'let'), ('kw', 'const'), ('kw', 'var')):
            k = j + 1
            while True:
                k = pattern(k)
                if k < n and toks[k] == ('punct', '='):
                    k = skip_expr(k + 1, n)
                if k < n and toks[k] == ('punct', ','):
                    k += 1
                    continue
                break
        elif t == ('kw', 'catch') and nxt == ('punct', '('):
            params(j + 1)
        elif t == ('punct', '=') and nxt == ('punct', '>') and j > 0:   # arrow
            p = toks[j - 1]
            if p[0] == 'id':
                names.add(p[1])
            elif p == ('punct', ')'):
                params(opening(j - 1))
        elif t[0] == 'id' and nxt == ('punct', '(') and (j == 0 or toks[j - 1] != ('kw', 'function')):
            close = match(j + 1)
            if close + 1 < n and toks[close + 1] == ('punct', '{'):    # method shorthand
                params(j + 1)
    return names


def normalize_v4(raw, x_text):
    """v2's lexer, with the names bound inside the compile role X (the last part of raw) numbered
    by position within X. See the module docstring (v4)."""
    if not x_text:
        return normalize_v2(raw)
    return normalize_v2(raw, local=(len(raw) - len(x_text), bound_names(x_text)))


def normalize_v5(cluster_raw, x_raw):
    """v2's lexer over the five cluster functions, then over X alone with its own `X<n>`
    numbering. See the module docstring (v5)."""
    out = normalize_v2(cluster_raw)
    return out + '\n' + normalize_v2(x_raw, prefix='X') if x_raw else out


ITEM = re.compile(rb'([\w$]+)(?:\s+as\s+([\w$]+))?')


def _items(body, target, what):
    """(source name, local name) for each `a` / `a as b` item of an import/export list. An item
    this cannot read is skipped, unless it mentions target: then it might be the binding sought."""
    for it in body.split(b','):
        it = it.strip()
        m = ITEM.fullmatch(it)
        if m:
            yield m.group(1), m.group(2) or m.group(1)
        elif re.search(rb'(?<![\w$])' + re.escape(target) + rb'(?![\w$])', it):
            raise Unresolved(f'error link: unreadable {what} item {it[:60].decode("latin-1")!r}')


def class_origin(data, lo, hi, name, what):
    """(module bytes, local name) of the `class` the binding `name` in module [lo, hi) refers to:
    its own module's `class name`, else the one module that defines and exports what it imports."""
    mod = data[lo:hi]
    if re.search(rb'(?<![\w$.])class ' + re.escape(name) + rb'(?![\w$])', mod):
        return mod, name
    src = [a for im in IMPORT_RE.finditer(mod) for a, b in _items(im.group(1), name, 'import') if b == name]
    if len(src) != 1:
        raise Unresolved(f'error link: the {what} {name.decode("latin-1")} is '
                         + ('imported more than once' if src else 'neither a class of nor imported by its module'))
    found = {}  # module bytes -> local name; byte-identical bundle copies collapse to one
    pat = re.compile(rb'export\{([^}]*(?<![\w$])' + re.escape(src[0]) + rb'(?![\w$])[^}]*)\}')
    for m in pat.finditer(data):
        local = [a for a, b in _items(m.group(1), src[0], 'export') if b == src[0]]
        mlo, mhi = module_of(data, m.start())
        emod = data[mlo:mhi]
        if len(local) == 1 and re.search(rb'(?<![\w$.])class ' + re.escape(local[0]) + rb'(?![\w$])', emod):
            found.setdefault(emod, local[0])
    if len(found) != 1:
        raise Unresolved(f'error link: {len(found)} distinct modules define and export class '
                         f'{src[0].decode("latin-1")} (the import cannot be mapped to one)')
    return next(iter(found.items()))


def resolve_class_link(data, R, X):
    """(v5) 'E' when the class R rethrows is the one X throws; '-' when R rethrows none."""
    caught = set(re.findall(rb'instanceof ([\w$]+)\)throw ', data[R[1]:R[2]]))
    if not caught:
        return '-'
    if data.find(MODULE_MARK) < 0:
        raise Unresolved('error link: no bun module markers, so neither class can be traced to a module')
    thrown = set(re.findall(rb'throw new ([\w$]+)\(', data[X[1]:X[2]]))
    if len(caught) != 1 or len(thrown) != 1:
        raise Unresolved(f'error link: router {R[0]} rethrows {len(caught)} class(es) and compile function '
                         f'{X[0]} throws {len(thrown)} with `throw new` (one each expected)')
    (c,), (t,) = caught, thrown
    a = class_origin(data, *module_of(data, R[1]), c, 'rethrown class')
    b = class_origin(data, *module_of(data, X[1]), t, 'thrown class')
    if a != b:
        raise Unresolved(f'error link: router {R[0]} rethrows {c.decode("latin-1")}, which is not the class '
                         f'{t.decode("latin-1")} compile function {X[0]} throws')
    return c.decode('latin-1')


def normalize_v6(cluster_raw, d_raw, d_name, x_raw):
    """v5, with the dispatch caller D appended to the cluster: D's own name and the names bound in it
    numbered by position within D (`L<n>`), its free names in the cluster's numbering. See the module
    docstring (v6)."""
    raw = cluster_raw + '\n' + d_raw
    out = normalize_v2(raw, local=(len(raw) - len(d_raw), bound_names(d_raw) | {d_name}))
    return out + '\n' + normalize_v2(x_raw, prefix='X') if x_raw else out


NORMALIZERS = {1: normalize_v1, 2: normalize_v2, 3: normalize_v2}
NORM_VERSION = NORM_VERSION_DEFAULT
KNOWN_NV = ('1', '2', '3', '4', '5', '6')


def main(argv):
    mode = 'sha'
    nv = NORM_VERSION
    args = list(argv)
    if args == ['--print-nv']:
        print(NORM_VERSION)
        return 0
    if len(args) >= 2 and args[0] == '--nv':
        if args[1] not in KNOWN_NV:
            print(f'unknown normalizer version {args[1]!r} (known: {", ".join(KNOWN_NV)})', file=sys.stderr)
            return 64
        nv = int(args[1])
        args = args[2:]
    if args and args[0] in ('--raw', '--norm'):
        mode = args.pop(0)[2:]
    if len(args) != 1:
        print(f'usage: cc-matcher-routing-fingerprint.py [--nv {"|".join(KNOWN_NV)}] [--raw|--norm] <bundle>', file=sys.stderr)
        return 64
    if build_kind(args[0]) == 'aot':
        base = os.path.basename(args[0])
        ver = base if re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', base) else args[0]
        print(f'UNMEASURED {ver}: compiled ahead of time — routing fingerprint not readable; '
              'measured by tests/probes/probe-cc-matcher-routing-live.sh', file=sys.stderr)
        return UNMEASURED_EXIT
    try:
        data = open(args[0], 'rb').read()
    except OSError as e:
        print(f'UNRESOLVED unreadable input: {e}', file=sys.stderr)
        return 2
    try:
        parts = resolve(data, nv)
        syms = [f'{k}={p[0]}' for k, p in zip('SRCNA', parts)]
        D = None
        if nv >= 6:
            D = resolve_dispatch(data, parts[1])
            syms.append(f'D={D[0]}')
        X = None
        if nv >= 3:
            X = resolve_compile(data, parts[1])
            syms += [f'X={X[0] if X else "-"}', f'G={resolve_gate(data, X) if X else "-"}']
            if nv >= 5:
                syms.append(f'E={resolve_class_link(data, parts[1], X) if X else "-"}')
        cluster = parts
        parts = parts + ((D,) if D else ()) + ((X,) if X else ())
        raw = '\n'.join(data[s:e].decode('latin-1') for _, s, e in parts)
        text = lambda p: data[p[1]:p[2]].decode('latin-1') if p else ''
        if nv >= 6:
            norm = normalize_v6('\n'.join(text(p) for p in cluster), text(D), D[0], text(X))
        elif nv >= 5:
            norm = normalize_v5('\n'.join(data[s:e].decode('latin-1') for _, s, e in parts[:5]),
                                data[X[1]:X[2]].decode('latin-1') if X else '')
        elif nv >= 4:
            norm = normalize_v4(raw, data[X[1]:X[2]].decode('latin-1') if X else '')
        else:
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
    print('symbols ' + ' '.join(syms))
    print(f'norm v{nv}')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
