#!/usr/bin/env bash
# scripts/verify-cc-circuit-breakers.sh — set-drift monitor for Claude Code's permission
# circuit-breaker registry and the bypass-mode reducer that consults it.
#
# WHY THIS EXISTS. CC 2.1.259 added `deniedPathInsideDirectory:{bypassImmune:!0,...}` to the
# registry that decides which permission asks `bypassPermissions` cannot clear. Nothing local
# changed, a prompt storm followed, and it took two sessions to date the binary. 2.1.260
# removed the entry again. This script would have named the addition at the first session
# start on the new build. It replaces `dhx/dhx-cd-compound-read-allow.sh`, the command-mutating
# workaround that arc produced (retired 2026-09-04 — docs/decisions.md row of that date).
#
# WHAT IT CHECKS, per installed executable under ~/.local/share/claude/versions/:
#   1. REGISTRY — every member of the registry object, in every bundle copy, parsed to the
#      object's STRUCTURAL TERMINATOR (brace walk), never a byte window: new entries are precisely
#      the event being monitored, and a window truncates the tail. Each entry is read WHOLE, so its
#      flags may come in any order (2.1.312 put `waivableInBypass` between the two historic columns
#      and the old adjacent-pair regex matched nothing): `bypassImmune` and `classifierRouted`
#      first, every other flag after them sorted by name. A renamed key, a flipped flag, a new flag
#      or a new key all surface; a member it cannot read is EMPTY, never a shorter table. The order
#      of flags inside one entry is not monitored — the bundle reads the table by key only.
#      PRODUCERS (2026-11-25, CC 2.1.332): beside each key, `producers <key> raised=<n>` — the raw
#      count of `circuitBreaker:"<key>"` across the executable — and, for a key raised nowhere by that
#      literal, ` named=<m>`, every quoted `"<key>"`. 2.1.332 registered `claudeChatsRead` (bypassImmune)
#      with no code raising it, the shape of 2.1.327's read-deny stub: its registry line cannot move when
#      a producer arrives, so that arrival read clean. Now a new raising site for any key, or the first
#      naming of an unraised one, is a drift. `named` is printed only for unraised keys because it is
#      noisy elsewhere (`dangerousRemoval` 52 -> 60 across 2.1.330 -> 2.1.332, also a removal-rule label).
#      NOT MODELLED: a key built by concatenation or passed through a value never quoted in full.
#   2. REDUCER — the ordered sequence of string literals and property names inside the
#      permission reducer from `checkPermissions(` to the bypass-mode
#      `return{behavior:"allow",updatedInput:` — the early-ask categories and their order.
#      A build could restore prompting with no registry change at all by inserting an
#      early-ask exception ahead of that return; this fingerprint is identifier-free, so
#      minifier churn cannot fake a drift and a real reorder cannot hide.
#   3. GENERIC BRANCH — the `bashMissKind:"cd-compound-read"` ask must stay `type:"other"`
#      with no `circuitBreaker`. ABSENT is reported, not failed: an upstream deletion of the
#      generic ask strengthens the retirement premise rather than weakening it.
#   4. CALLERS — how many sites per bundle copy SET the reducer option `crashIsObjection`
#      (an object key: `{crashIsObjection:` / `,crashIsObjection:`) and how many READ it
#      (`.crashIsObjection`). 2.1.288 gave the outer reducer an early `ask` in its
#      checkPermissions catch, gated on its options argument carrying `crashIsObjection:!0`,
#      ahead of the bypass allow. No 2.1.288 caller passes that option to the reducer (the four
#      setting sites all go to the inner rule checker), so the ask is unreachable — but a later
#      build that arms it from the main path changes the CALLER, not the reducer body, and check
#      2 would stay green. A new setting site anywhere, armed directly, through the forwarding
#      wrapper or via a variable, moves `set=`; a new consumer moves `read=`. Counts, not call-
#      site arities: `crashIsObjection` is a property name, which the minifier never renames,
#      while the reducer's own name is a 3-char identifier the bundle reuses across chunks for
#      unrelated functions (2.1.286 `czt` is the reducer and also a regex helper and a React
#      component), so an arity fingerprint keyed on it drifts on every rebuild. Counts are
#      divided by the bundle copy count, taken from check 2 as (anchor windows that fingerprinted
#      their own anchor) / (distinct fingerprints) — each distinct reducer segment recurs once
#      per copy; an uneven split is emitted raw (`set=9/2`), which is itself a drift. 2.1.330 is the first
#      accepted raw baseline (`set=56/3 read=12/3`): its new git-push / PR deny-rule pre-check (`Rs`, calling the
#      inner rule checker with `crashIsObjection:!0`) is source text in 2 of the 3 copies, so its two sites do not
#      divide by 3 (docs/decisions.md 2026-11-21).
#   5. RESOLVER — the effective-mode resolver's bypass-exclusion terms: the disjunction that
#      answers "auto"/"default" instead of the session's bypass mode for a tool, so the reducer
#      (check 2) never sees bypass for it. Both recent bypass removals landed HERE, not in the
#      reducer: 2.1.285 added `excludedFromModeBypassAllow` (Claude in Chrome) and 2.1.292 added
#      a hosted-desktop MCP term; the 2.1.292 one surfaced only because its ask also landed in
#      the reducer window. One identifier-free line per term (`resolver exclude _(_?.mcpInfo)`),
#      plus the answer expression, and the WHOLE resolver and override-helper declarations,
#      identifiers numbered. Anchored on the disjunction's own term `?.excludedFromModeBypassAllow
#      ?.()===!0` since 2026-10-27: the earlier anchor, the `.mcpPermissionModeOverrides` read, was
#      rewritten in 2.1.300 and moved into a helper after the resolver in 2.1.312.
#   6. BYPASS HELPER — the function that decides "this call is under bypass", whose truth takes
#      the reducer to its bypass-mode allow return. Through 2.1.296 the predicate sat inline in the
#      reducer, so check 2 fingerprinted it; 2.1.300 moved it into a one-statement helper the
#      reducer calls (`xe=<helper>(e,r,be,Te)`; `het` on 2.1.300, `Ctt` on 2.1.301, `Dnt` on
#      2.1.302), and check 2 lost the `"bypassPermissions"` / `.isBypassPermissionsModeAvailable` /
#      `.forRemoteExecution` / `.excludedFromModeBypassAllow` run. Anchored on the predicate's own
#      negated term `.excludedFromModeBypassAllow?.()!==!0` (the resolver's is `===!0`), on a token
#      stream lexed FORWARD from the start of the source module (scripts/lib/js-expr-bound.js),
#      never by walking characters back. The line is the WHOLE function declaration that holds the
#      anchor, its identifiers NUMBERED by first appearance (`_0`, `_1`, …; scripts/lib/
#      ident-numbering.js), since 2026-10-18: before, it was the one expression around the anchor
#      with every identifier erased to `_`, and an early `return`, a callback or IIFE around the
#      predicate, `P,!1`, `(e.t=P)&&!1`, a template `${P}` or an object literal `{a:P,b:!1}.b`
#      changed the helper's answer with the line unchanged, as did a swapped argument (`P===up` →
#      `P===P` erased the same). A consistent minifier rename still reads the same, so the line
#      did not move across 2.1.300 → 2.1.301 → 2.1.302. A changed statement, term, operator or
#      binding, or a second distinct site, is a drift. The expression around the anchor must still
#      hold `"bypassPermissions"`, and every occurrence must come back a unit: one the lexer places
#      in a string or comment, one it cannot bound, one without the literal, one in no function
#      declaration, one inline in the reducer (a declaration that calls `.checkPermissions`, the
#      <= 2.1.296 shape — check 2 already reads the reducer, so a re-inlined build fails loud rather
#      than fingerprinting the reducer twice) or one in a declaration over 500 tokens makes the
#      build EMPTY, even beside a good site. The lexer is never trusted to call an occurrence
#      harmless (NEVER SKIP, 2026-10-14).
#      CALLERS (2026-10-30, CC 2.1.316): beside the helper, every function declaration that
#      references it, whole and numbered (`bypass caller <declaration>`), or `bypass caller reducer`
#      when the permission reducer calls it directly (scripts/lib/cb-bypass-callers.js). 2.1.316
#      split 2.1.312's helper in two: the anchor now lands in an inner helper without the by-name
#      exclusion, and a wrapper the reducer calls adds `&&!<name test>(e.name)` back; a new
#      file-reference upload check calls the inner helper directly. With the callers in the snapshot
#      an exclusion moving between the helper and its wrapper reads as structure, and a new direct
#      caller of the helper is a drift of its own. A reference binds through the helper's module or
#      an unaliased import of its unaliased export; anything ambiguous is EMPTY, never skipped.
#      A caller is bounded at 4000 tokens, not the helper's 500 (2026-11-15: 2.1.325's read-permission
#      check calls the inner helper directly and spans 853; 2026-12-02: 2.1.334's Claude in Chrome tool
#      wrapper spans 2041, so 2000 -> 4000); past that it is EMPTY.
#      CALLEES (2026-11-25, CC 2.1.330; scripts/lib/cb-guards.js bypass): numbered, a call to an outside
#      function was a number, so the helper calling a different existing function, or a change inside
#      the function it calls, read clean (2.1.327 -> 2.1.329 changed the body of the allow-rule lookup
#      one caller consults, and no line moved). Every plain call in the helper, and every plain call a
#      caller makes in the expression that consumes the helper's answer (the `if(` head, the `return`
#      value or the one declarator holding it), is followed to its one declaration and written `@k`;
#      `bypass callee @k <declaration>` prints each followed function whole, numbered, k in order first
#      followed. Calls elsewhere in a caller, and the callees' own calls, stay numbered. Names resolve as
#      check 10's do (caller's module, or an unaliased import of the one exporting source module), except
#      that two exporting copies whose declarations print the same are one: 2.1.327 / 2.1.329 export one
#      callee from two bundle copies that differ elsewhere, and that only a MODULE-TOP-LEVEL declaration
#      binds (a same-named function nested inside another function is not the callee; close review
#      round 1). A callee declared twice, nowhere at top level, imported under an alias, exported by
#      copies that print differently, or over 2000 tokens is EMPTY, and so is a helper or caller nested
#      inside another function whose enclosing scopes may bind a name it calls.
#      SECOND LEVEL (2026-11-25, CC 2.1.332): a callee a caller calls negated (`!X(`) in that consuming
#      expression takes the call OUT of bypass (2.1.316's `&&!<by-name test>(e.name)`), so its own calls
#      are followed one more level (cb-guards.js header § SECOND LEVEL). 2.1.332 moved the WebFetch /
#      WebSearch exclusion's disjunction into a function of its own, below the callee line; widening it
#      would make those tools ask under bypass and read clean. Other callees' calls stay numbered.
#
#   7. READERS — every function declaration that reads a registry flag, the module functions
#      those readers call, and which readers the permission reducer references, in order
#      (scripts/lib/cb-readers.js). 2.1.312 gave the reducer a choice of two readers by a ternary
#      on minified names; a redefined reader, a changed helper or a swapped pick changes none of
#      checks 1-6 and is a drift here.
#   8. GATE — what decides that the reducer reaches its bypass-mode allow return at all
#      (scripts/lib/cb-guards.js gate). 2.1.327 turned 2.1.325's `Ne=<helper wrapper>(e,r,xe,Fe)`
#      into `Ge=ke&&<wrapper>(e,o,xe,Ie)`, where `ke` is set only after the tool's own
#      `checkPermissions` returns, so a check that throws now asks where it used to allow — and checks
#      2 and 6 printed nothing (no literal, no property, no helper changed). Lines: `gate if(<cond>)`,
#      the condition of the `if(` the allow return is the body of, then `gate set <statement>` for
#      every top-level reducer statement that writes a binding the condition names (`Ge`) or a binding
#      those writes assign from (`ke`, `xe`, `Ie`), whole, one numbering across the lines. A pure
#      minifier rename reads the same; adding, removing or changing the guard, or moving its setter,
#      drifts. Anchored like checks 2 and 7 (`$REDUCER_ANCHOR` in a declaration
#      that calls `.checkPermissions` before it and returns the bypass allow after it); an allow
#      return under no `if(` is EMPTY.
#   9. READ JUDGE — the function the file-read checks consult before their deny
#      `${X} Claude Code does not read this file in this session.` (scripts/lib/cb-guards.js
#      readdeny). Found by that message, never by name: every source-module hit must sit in a
#      template right after `${X}`, the nearest write of X must call exactly one plain function, and
#      that function must resolve to one declaration (its module, or an unaliased import of the one
#      module exporting it). Lines: `readdeny site <X=…>` per distinct write, `readdeny judge <whole
#      declaration>`, numbered. 2.1.327's judge is the empty stub `function sJr(e){return}`; a build
#      that gives it a body drifts. A build with no hit at all prints `readdeny absent` (2.1.325 and
#      older): a stable line, not EMPTY, because absence is that build's real shape and EMPTY would
#      refuse `--print` on it for good; a build that rewords or drops the message still drifts, since
#      `absent` differs from the baseline's judge lines. The message present but unresolvable (in no
#      source module, not after one `${identifier}`, no single plain callee, a callee declared twice
#      or imported ambiguously) is EMPTY.
#  10. HELPERS — the functions the permission reducer consults ahead of its bypass-mode allow return
#      (scripts/lib/cb-guards.js helpers; 2026-11-21, CC 2.1.330). 2.1.329 moved five early-return asks
#      (ask rule, requiresUserInteraction, org limit, the crash ask, the result transforms) out of the
#      reducer into helpers, so check 2 lost their literals, and a new ask inside one read clean. Two
#      spans, each read on its own: `pre` (declaration start to `.checkPermissions`) prints its text
#      numbered and follows the functions its returned values use; `post` (check 2's span) follows EVERY
#      plain call, then follows one level further inside each function whose result reaches a returned
#      decision. Lines: `helper pre <text>`, `helper post @a @b …` (every post call site in order), and
#      `helper @k <whole declaration>`, identifiers numbered, each followed call written `@k`, so a
#      changed body, a new or dropped call site and a call retargeted to another existing function all
#      drift while a consistent rename does not. Names bind through the caller's module and its
#      unaliased imports (one batched scan of the executable); an import two or more modules export
#      resolves when every exporter prints the same declaration (2.1.333's stub `hm`, two copies);
#      parameters, locals and builtins are not followed; anything unresolvable, or exporters that print
#      differently, is EMPTY. Calls three levels down, and calls in the
#      pre-check span's conditions, stay numbered only (backlog brief 2026-11-21).
#
# ONE EXECUTABLE MAY HOLD THE BUNDLE MORE THAN ONCE. 2.1.270 (409MB) embeds the JS bundle twice,
# byte-identical, so every literal anchor hits twice; the registry, reducer, resolver, bypass and
# reader checks collapse identical copies and print copies that disagree, and the caller counts are
# taken per copy, so a doubled bundle is not a drift and a copy that differs is.
#
# FAIL CLOSED. An empty extraction is exit 2, never a pass: the shape of this repo's `find`
# false-clean trap (docs/troubleshooting.md) is exactly an anchor that stops matching while the
# loop prints nothing and reads green. The anchors are stable literals (real flag names, real
# property names, the `bypassImmune:` token), never minified identifiers.
#
# EVERY CHECK REPORTS ON ITS OWN. All ten checks run whichever failed first; a failed check is
# EMPTY (exit 2, the check named) while the checks that completed are still compared against
# their own baseline lines, so a drift elsewhere is shown, not hidden behind EMPTY. That matters
# because recovering from EMPTY means regenerating the baseline, which would otherwise swallow
# the hidden drift unseen. For the same reason `--print` is all or nothing: with any check
# failing it prints nothing and exits 2, so a partial snapshot can never be redirected over the
# baseline (2026-10-14).
#
# WHERE IT RUNS. The local SessionStart path (dhx-plugin/plugins/dhx/hooks/session-start.sh), and
# hourly as the posture watch's cc-circuit-breakers check (scripts/dhx-posture-watch.sh, 2026-11-26),
# which turns a drift into a hub alert for the operator. NOT CI: the GitHub-hosted runner has no ~/.local/share/claude/versions/ and would pass
# vacuously forever. Silent on the happy path; a drift or an extraction failure is a stderr
# advisory. Fail-open at the call site (the dispatcher appends `|| true`).
#
# CACHE. The extracted SNAPSHOT is cached, never the verdict (2026-10-27): every run re-compares it
# against the baseline, so a drift re-reports every session until the baseline is updated, at the
# cost of a file read. Keyed per executable identity (name + device + inode + size + mtime and
# ctime in ns, with the sha256 recorded inside the entry) AND per extractor revision (a hash of this
# script, scripts/lib/js-expr-bound.js, scripts/lib/ident-numbering.js, scripts/lib/cb-readers.js,
# scripts/lib/cb-bypass-callers.js and scripts/lib/cb-guards.js — every file the libs load, which the
# probe checks against the libs' `--deps`), so a fixed extractor
# re-extracts builds an older one read. A snapshot with a failed check is never cached. Concurrent
# runs share one extraction per build under a bounded `flock`. Detail at the snapshot-cache block.
#
# USAGE
#   bash scripts/verify-cc-circuit-breakers.sh                 # check every installed build
#   bash scripts/verify-cc-circuit-breakers.sh --print <exe>   # emit the snapshot for a build
#   bash scripts/verify-cc-circuit-breakers.sh --no-cache      # force re-extraction
#   bash scripts/verify-cc-circuit-breakers.sh --quiet-compiled # session start: exit 4 becomes a silent 0
#   bash scripts/verify-cc-circuit-breakers.sh --count-compared # also print `compared <n>` on stdout at
#                                                              # the end: builds actually compared with the
#                                                              # baseline, cached snapshots included (the
#                                                              # live probe reads it; nothing else does)
# Baseline: config/cc-circuit-breakers.txt (regenerate with --print after a REVIEWED drift, into a
# temporary file moved over the baseline only on success — a bare `> config/…` empties it first).
#
# Override seams (probes): CC_VERSIONS_DIR, CC_CB_BASELINE, CC_CB_CACHE_DIR, CC_CB_LOCK_WAIT.
#
# EXIT CODES
#   0  every installed build matches the baseline (from a fresh or a cached snapshot)
#   1  at least one build DRIFTED from the baseline — read the diff on stderr
#   2  an extraction came back EMPTY on at least one build — the anchors need re-deriving
#   3  usage / baseline missing
#   4  NOTHING READABLE DIFFERS, BUT SOME BUILD WAS NOT MEASURED — never a pass. Either a build is compiled
#      ahead of time (no registry to read; docs/decisions.md 2026-12-10), or EVERY installed build is
#      older than the baseline build, so none was compared (one `UNMEASURED on <ver> — older than …`
#      line each; docs/decisions.md 2026-12-12). A drift (1) or EMPTY (2) elsewhere outranks it, and a
#      build older than the baseline beside a newer one is still skipped silently. --quiet-compiled
#      folds 4 into a silent 0. `--print` on a compiled build also exits 4.

set -uo pipefail

: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-12-12-presteer-cc-circuit-breakers-older-only-evidence/presteer-release-1.json
PRESTEER_EVIDENCE

: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-12-10-presteer-aot-blind-verifiers-evidence/presteer-release-2.json
PRESTEER_EVIDENCE

# The CC 2.1.327 accept and checks 8-9 carry out this decision (/dhx:discuss mini pre-steer release; a no-op here-doc so the
# record line stands on its own, as the commit-time evidence gate reads it):
: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-11-18-presteer-cc-2-1-327-adoption-evidence/presteer-release-1.json
PRESTEER_EVIDENCE

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSIONS_DIR="${CC_VERSIONS_DIR:-$HOME/.local/share/claude/versions}"
BASELINE="${CC_CB_BASELINE:-$REPO/config/cc-circuit-breakers.txt}"
CACHE_DIR="${CC_CB_CACHE_DIR:-$HOME/.cache/dhx/cc-circuit-breakers}"
TAG="[cc-circuit-breakers]"
# The reducer anchor checks 2, 4 (its copy count), 7, 8 and 10 share: a literal inside the permission
# reducer, after its `checkPermissions(` call and before its bypass-mode allow return. It is the
# PermissionRequest-hook test in the gate that waives the bypass removal prompt (2.1.327
# `O3("PermissionRequest")==="none"`, 2.1.329 `I6(…)`), once per bundle copy in both builds.
# Through 2.1.327 the anchor was `reason:"requiresUserInteraction"`; 2.1.329 moved that ask into a
# helper outside the reducer (`mLo`), which left every check sharing it EMPTY (decisions.md 2026-11-20).
REDUCER_ANCHOR='"PermissionRequest")==="none"'
REDUCER_LEAD=3000   # bytes read before the anchor: 2.1.327 has 1746 from `checkPermissions(` to it
# A clean verdict is cached per build AND per extractor revision: a fix to this script, its lexer or
# the numbering helper the lexer loads must re-judge builds an older extractor passed, so the
# revision is part of the cache name. The files are named here, not read from `--deps`, so a cached
# session start spawns no node; the probe fails if `--deps` ever names a file this list lacks.
EXTRACTOR_REV=$(cat "${BASH_SOURCE[0]}" "$REPO/scripts/lib/js-expr-bound.js" "$REPO/scripts/lib/ident-numbering.js" "$REPO/scripts/lib/cb-readers.js" "$REPO/scripts/lib/cb-bypass-callers.js" "$REPO/scripts/lib/cb-guards.js" "$REPO/scripts/lib/cc-build-kind.js" 2>/dev/null | sha256sum | cut -c1-12)

MODE=check; NO_CACHE=0; PRINT_TARGET=""; QUIET_COMPILED=0; COUNT_COMPARED=0
while [ $# -gt 0 ]; do
  case "$1" in
    --print) MODE=print; PRINT_TARGET="${2:-}"; shift ;;
    --no-cache) NO_CACHE=1 ;;
    --quiet-compiled) QUIET_COMPILED=1 ;;
    --count-compared) COUNT_COMPARED=1 ;;
    -h|--help) sed -n '2,/^set -uo pipefail/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "$TAG unknown argument: $1" >&2; exit 3 ;;
  esac
  shift
done

# --- byte helpers ----------------------------------------------------------------------------
# All reads are `tail -c +N | head -c M` seeks: a 216MB executable is grep-able with -a, but a
# `.{0,600}` context regex over it backtracks for minutes. Offsets come from `grep -aob`.
first_offset() { command grep -aob -- "$1" "$2" 2>/dev/null | head -1 | cut -d: -f1; }
seek() {  # seek <file> <offset> <len>  (offset 0-based; nulls stripped)
  local o=$2; [ "$o" -lt 0 ] && o=0
  tail -c +$((o + 1)) "$1" 2>/dev/null | head -c "$3" | tr -d '\000'
}

# --- 1. registry -----------------------------------------------------------------------------
# Anchor on every `bypassImmune:!` token (a real property name, in any position inside an entry),
# back up to the `={` that opens the enclosing object literal, brace-walk forward to its
# terminator, and read the object WHOLE. A bundle copy holds one table, so every later token
# inside an object already read is skipped; each copy's table is read, and copies that disagree
# both print (that is a drift, never a choice).
#
# Every top-level member is accounted for (2026-10-27, CC 2.1.312): a flat `<key>:{<flag>:!<bit>,…}`
# entry, an empty spread `...{}` (every build since 2.1.300 ends the table with two), or a spread
# of flat entries. Anything else — a nested value, a computed or quoted key, a duplicate key or
# flag, a value other than `!0`/`!1`, a string anywhere in the table, an unclosed table — makes
# the check EMPTY with the reason on stderr, never a silently shorter registry. The pre-2.1.312
# regex matched `bypassImmune` and `classifierRouted` side by side and skipped what it could not
# match; 2.1.312 put `waivableInBypass` between them in every entry and it matched nothing.
#
# Line shape: `registry <key> bypassImmune=<b> classifierRouted=<b>` (`-` when the flag is
# absent), then every other flag sorted by name. Entry order is the table's own. A new flag is a
# new column, a flipped or renamed one a changed line, a new key a new line. The ORDER of flags
# inside one entry is deliberately not monitored: the 2.1.312 bundle reads the table only by key
# (`Object.hasOwn(<t>,r)`, `<t>[o]?.<flag>`, one export alias) and never enumerates it, so a pure
# reorder changes nothing the program does (measured 2026-10-27; re-check if a build iterates it).
extract_registry() {
  local exe=$1 off next=0 chunk out seen="" found=0 base
  for off in $(command grep -aob -- 'bypassImmune:!' "$exe" 2>/dev/null | cut -d: -f1); do
    [ "$off" -lt "$next" ] && continue
    base=$((off - 400)); [ "$base" -lt 0 ] && base=0
    chunk=$(seek "$exe" "$base" 8400)
    out=$(printf '%s' "$chunk" | awk -v at=$((off - base + 1)) -v tag="[cc-circuit-breakers]" '
      function fail(why) { printf "%s registry unreadable: %s\n", tag, why > "/dev/stderr"; bad = 1; exit 1 }
      # Split s at top-level commas into parts[1..n]; returns n, or -1 on unbalanced brackets.
      function split_top(s, parts,   i, c, d, cur, n) {
        d = 0; cur = ""; n = 0
        for (i = 1; i <= length(s); i++) {
          c = substr(s, i, 1)
          if (c == "{" || c == "(" || c == "[") d++
          else if (c == "}" || c == ")" || c == "]") { d--; if (d < 0) return -1 }
          if (c == "," && d == 0) { parts[++n] = cur; cur = ""; continue }
          cur = cur c
        }
        if (d != 0) return -1
        if (cur != "") parts[++n] = cur
        return n
      }
      function entry(m,   key, body, n, kv, j, f, fname, val, fl, names, k, a, b, v, line) {
        if (m !~ /^[A-Za-z_$][A-Za-z0-9_$]*:\{[^{}]*\}$/) fail("member is not a flat <key>:{...} entry: " substr(m, 1, 80))
        key = m; sub(/:.*/, "", key)
        if (key in keys) fail("duplicate key " key)
        keys[key] = 1
        body = m; sub(/^[^{]*\{/, "", body); sub(/\}$/, "", body)
        n = split(body, kv, ","); k = 0
        for (j = 1; j <= n; j++) {
          f = kv[j]
          if (f !~ /^[A-Za-z_$][A-Za-z0-9_$]*:![01]$/) fail(key ": flag is not <name>:!0 or !1: " f)
          fname = f; sub(/:.*/, "", fname); val = (f ~ /!0$/) ? 1 : 0
          if (fname in fl) fail(key ": duplicate flag " fname)
          fl[fname] = val
          if (fname != "bypassImmune" && fname != "classifierRouted") names[++k] = fname
        }
        for (a = 2; a <= k; a++) { v = names[a]; for (b = a - 1; b >= 1 && names[b] > v; b--) names[b + 1] = names[b]; names[b + 1] = v }
        line = sprintf("registry %s bypassImmune=%s classifierRouted=%s", key,
          ("bypassImmune" in fl) ? fl["bypassImmune"] : "-", ("classifierRouted" in fl) ? fl["classifierRouted"] : "-")
        for (a = 1; a <= k; a++) line = line sprintf(" %s=%s", names[a], fl[names[a]])
        print line; entries++
      }
      { buf = buf $0 "\n" }   # keep the newlines: `at` is a byte position
      END {
        # The table opens at the last "={" before this token.
        head = substr(buf, 1, at - 1); start = 0
        while ((p = index(head, "={")) > 0) { start += p + 1; head = substr(head, p + 2) }
        if (!start) fail("no ={ before the bypassImmune token")
        body = substr(buf, start); depth = 0; end = 0
        for (i = 1; i <= length(body); i++) {
          c = substr(body, i, 1)
          if (c == "{") depth++
          else if (c == "}") { depth--; if (depth == 0) { end = i; break } }
        }
        if (!end) fail("the table does not close within the read window")
        obj = substr(body, 2, end - 2)
        if (obj ~ /["`'"'"']/) fail("the table holds a string")
        n = split_top(obj, mem); if (n < 0) fail("unbalanced brackets in the table")
        for (q = 1; q <= n; q++) {
          m = mem[q]
          if (m == "...{}") continue
          if (m ~ /^\.\.\.\{.*\}$/) {
            inner = substr(m, 5, length(m) - 5); r = split_top(inner, sub_)
            if (r < 0) fail("unbalanced spread")
            for (s = 1; s <= r; s++) entry(sub_[s])
            continue
          }
          entry(m)
        }
        if (!entries) fail("no entries")
        printf "@span %d\n", start + end - 1
      }') || return 1
    next=$((base + $(printf '%s\n' "$out" | sed -n 's/^@span //p')))
    out=$(printf '%s\n' "$out" | command grep -v '^@span ')
    case "$seen" in *"|$out|"*) continue ;; esac
    seen="$seen|$out|"; printf '%s\n' "$out"; found=1
  done
  [ "$found" -eq 1 ]
}

# --- 1b. registry producers (header, check 1 PRODUCERS) --------------------------------------
# One line per registry key, in table order: `producers <key> raised=<n>`, n the raw count across
# the whole executable (every bundle copy and bytecode pool) of the literal `circuitBreaker:"<key>"`;
# for a key raised nowhere by that literal, ` named=<m>` too, m the count of the quoted `"<key>"`
# anywhere (a producer that keeps the key in a constant first still names it once). One grep pass,
# ~1-2 s on 2.1.330 / 2.1.332. Keys come from the registry lines (stdin).
extract_producers() {
  local exe=$1 keys alt counts
  keys=$(sed -n 's/^registry \([A-Za-z_$][A-Za-z0-9_$]*\) .*/\1/p')
  [ -n "$keys" ] || return 1
  alt=$(printf '%s\n' "$keys" | sed 's/\$/\\$/g' | paste -sd'|' -)
  counts=$(LC_ALL=C command grep -aoE -- "(circuitBreaker:)?\"($alt)\"" "$exe" 2>/dev/null | LC_ALL=C sort | uniq -c)
  printf '%s\n' "$keys" | while IFS= read -r k; do
    r=$(printf '%s\n' "$counts" | awk -v t="circuitBreaker:\"$k\"" '$2 == t { print $1 }')
    n=$(printf '%s\n' "$counts" | awk -v t="\"$k\"" '$2 == t { print $1 }')
    r=${r:-0}; n=${n:-0}
    if [ "$r" -eq 0 ]; then printf 'producers %s raised=0 named=%s\n' "$k" "$n"
    else printf 'producers %s raised=%s\n' "$k" "$r"; fi
  done
}

# --- 2. reducer fingerprint ------------------------------------------------------------------
# Anchor: $REDUCER_ANCHOR (above) sits inside the reducer between the two bounds. Take a window around it, cut from `checkPermissions(` to the first bypass-mode
# allow return after it, and keep only quoted literals and multi-char property accesses —
# never bare identifiers, which the minifier renames per build.
extract_reducer() {
  local exe=$1 off chunk found=0 seen="" prev=-100000 hits=0 distinct=0 own
  # Every occurrence: one without a `checkPermissions(` before it and the allow return after it
  # (through 2.1.327 the old anchor's inner helper, which returns null before any mode logic) is
  # not a reducer window.
  for off in $(command grep -aobF -- "$REDUCER_ANCHOR" "$exe" 2>/dev/null | cut -d: -f1); do
    # A window whose lead-in holds an EARLIER anchor fingerprints that anchor's
    # segment again (awk takes the first anchor in the buffer), so it is not a new copy.
    own=1; [ $((off - prev)) -le "$REDUCER_LEAD" ] && own=0; prev=$off
    chunk=$(seek "$exe" $((off - REDUCER_LEAD)) $((REDUCER_LEAD + 1600)))
    out=$(printf '%s' "$chunk" | awk -v anchor="$REDUCER_ANCHOR" '
      { buf = buf $0 }
      END {
        a = index(buf, anchor); if (!a) exit 1
        head = substr(buf, 1, a - 1); tail = substr(buf, a)
        s = 0; h = head
        while ((p = index(h, "checkPermissions(")) > 0) { s += p; h = substr(h, p + 1) }
        if (!s) exit 1
        e = index(tail, "return{behavior:\"allow\",updatedInput:"); if (!e) exit 1
        seg = substr(buf, s, (a - s) + e - 1)
        n = 0
        while (match(seg, /"[A-Za-z_-]+"|\.[A-Za-z][A-Za-z0-9]{3,}/)) {
          tok = substr(seg, RSTART, RLENGTH); seg = substr(seg, RSTART + RLENGTH)
          printf "reducer %s\n", tok; n++
        }
        if (n < 8) exit 1
      }') || continue
    [ -n "$out" ] || continue
    hits=$((hits + own))   # windows that fingerprinted their OWN anchor — check 4's divisor
    # 2.1.270 ships the bundle more than once in one executable (three copies of the reducer
    # at distinct offsets), so identical fingerprints are collapsed to their first sighting.
    # Only a DIFFERENT fingerprint from a later copy is emitted — and then it is a drift.
    case "$seen" in *"|$out|"*) continue ;; esac
    seen="$seen|$out|"; distinct=$((distinct + 1))
    printf '%s\n' "$out"; found=1
  done
  [ "$found" -eq 1 ] || return 1
  # Bundle copies = own-anchor hits / distinct fingerprints, consumed by snapshot() and never
  # part of the fingerprint. Not a whole number: emit 0, which makes check 4 print its raw
  # totals (a drift, not a guess).
  if [ $((hits % distinct)) -eq 0 ]; then printf 'copies %s\n' $((hits / distinct)); else printf 'copies 0\n'; fi
}

# --- 4. callers of the reducer option crashIsObjection ---------------------------------------
# One pass over the executable: a match preceded by `.` is a read, one preceded by `{` or `,`
# and followed by `:`, `}` or `,` is a setting key (shorthand included). Anything else (the
# bundle's own string table carries the bare name once per copy) is not counted.
extract_callers() {
  local exe=$1 copies=$2 counts nset nread
  counts=$(command grep -aoE -- '[{,.]crashIsObjection[:},]?' "$exe" 2>/dev/null | awk '
    /^\./ { r++; next }
    /^[{,]crashIsObjection[:},]$/ { s++ }
    END { printf "%d %d\n", s, r }')
  nset=${counts% *}; nread=${counts#* }
  if [ "${copies:-0}" -gt 0 ] && [ $((nset % copies)) -eq 0 ] && [ $((nread % copies)) -eq 0 ]; then
    printf 'callers crashIsObjection set=%d read=%d\n' $((nset / copies)) $((nread / copies))
  else
    printf 'callers crashIsObjection set=%d/%d read=%d/%d\n' "$nset" "${copies:-0}" "$nread" "${copies:-0}"
  fi
}

# --- 5. effective-mode resolver --------------------------------------------------------------
# The function that turns the session's mode into a tool's effective mode. Its `if(<i>&&( … ))return`
# disjunction lists the tools taken OUT of bypass (answered "auto"/"default" instead), so the reducer's
# bypass test never sees bypass for them. Two kinds of line:
#   `resolver exclude <term>` / `resolver answers <expr>` — one per disjunct, every bare identifier
#     replaced by `_`, property names and literals kept, so a new term reads as a new line.
#   `resolver unit <declaration>` — the WHOLE function, identifiers numbered (check 6's lexer), and
#     the same for the helper holding the per-server override read; a changed mode test, a swapped
#     argument or a rebinding diffs even where the term lines stay put. Copies collapse by equality.
# ANCHOR (2026-10-27, CC 2.1.312): the disjunction's own term `?.excludedFromModeBypassAllow?.()===!0`
# (the bypass helper's twin is `!==!0`). The text anchor before it, the `.mcpPermissionModeOverrides`
# read, moved twice — rewritten in 2.1.300, then split into its own helper placed AFTER the resolver in
# 2.1.312, where reading forward from it found no `if(`. The term sits inside the structure being read,
# so a refactor around it cannot detach it. The `if(` taken is the last one before the term whose
# parsed disjunction still holds it, with the session's `"bypassPermissions"` test in the 400 bytes
# before that `if(`. NEVER SKIP: every occurrence must parse. Known limit: a build that deletes this
# one term reads EMPTY (exit 2, loud) rather than as a diff of the term lines; the unit lines of the
# override helper still print beside it.
extract_resolver() {
  local exe=$1 off base chunk out seen="" anchor='?.excludedFromModeBypassAllow?.()===!0' u1 u2
  for off in $(command grep -aobF -- "$anchor" "$exe" 2>/dev/null | cut -d: -f1); do
    base=$((off - 600)); [ "$base" -lt 0 ] && base=0
    chunk=$(seek "$exe" "$base" 1400)
    out=$(printf '%s' "$chunk" | awk -v at=$((off - base + 1)) -v anchor="$anchor" '
      function norm(s,   o) {
        o = ""
        while (length(s) > 0) {
          if (match(s, /^"[^"]*"/) || match(s, /^\.[A-Za-z_$][A-Za-z0-9_$]*/) || match(s, /^[0-9]+/)) {
            o = o substr(s, 1, RLENGTH); s = substr(s, RLENGTH + 1)
          } else if (match(s, /^[A-Za-z_$][A-Za-z0-9_$]*/)) {
            o = o "_"; s = substr(s, RLENGTH + 1)
          } else { o = o substr(s, 1, 1); s = substr(s, 2) }
        }
        return o
      }
      { buf = buf $0 "\n" }   # keep the newlines: `at` is a byte position
      END {
        if (substr(buf, at, length(anchor)) != anchor) exit 1
        # The last `if(<ident>&&(` before the term.
        h = substr(buf, 1, at - 1); ifs = 0; base = 0
        while (match(h, /if\([A-Za-z_$][A-Za-z0-9_$]*&&\(/)) { ifs = base + RSTART; ilen = RLENGTH; base += RSTART + RLENGTH - 1; h = substr(h, RSTART + RLENGTH) }
        if (!ifs || at - ifs > 400) exit 1
        lead = substr(buf, (ifs > 400 ? ifs - 400 : 1), (ifs > 400 ? 400 : ifs - 1))
        if (index(lead, "\"bypassPermissions\"") == 0) exit 1
        body = substr(buf, ifs + ilen)
        depth = 1; cur = ""; n = 0
        for (i = 1; i <= length(body); i++) {
          c = substr(body, i, 1)
          if (c == "(") depth++
          else if (c == ")") { depth--; if (depth == 0) break }
          if (depth == 1 && substr(body, i, 2) == "||") { terms[++n] = cur; cur = ""; i++; continue }
          cur = cur c
        }
        if (depth != 0) exit 1
        if (ifs + ilen + i - 1 < at) exit 1     # closed before the term: not its disjunction
        terms[++n] = cur
        tail = substr(body, i + 1, 80)
        if (tail !~ /^\)return /) exit 1
        if (n < 2) exit 1
        for (k = 1; k <= n; k++) printf "resolver exclude %s\n", norm(terms[k])
        r = tail; sub(/^\)return /, "", r); sub(/;.*/, "", r); sub(/}.*/, "", r)
        printf "resolver answers %s\n", norm(r)
      }') || { echo "$TAG resolver not parsed in $(basename "$exe") at offset $off: no exclusion if( holds the term" >&2; return 1; }
    case "$seen" in *"|$out|"*) continue ;; esac
    seen="$seen|$out|"; printf '%s\n' "$out"
  done
  [ -n "$seen" ] || return 1
  u1=$(extract_units "$exe" "$anchor" excludedFromModeBypassAllow 'resolver unit' resolver) || return 1
  u2=$(extract_units "$exe" '.mcpPermissionModeOverrides!==void 0' mcpPermissionModeOverrides 'resolver unit' 'resolver override helper') || return 1
  printf '%s\n%s\n' "$u1" "$u2" | awk '!seen[$0]++'
}

# --- 6. bypass helper ------------------------------------------------------------------------
# Anchor: the predicate's own negated term `.excludedFromModeBypassAllow?.()!==!0`, once per
# bundle copy (the resolver's term is `===!0`, so it never matches here). Each hit goes to
# `js-expr-bound.js --unit '"bypassPermissions"'`, which lexes the hit's whole module forward from
# its first byte (the byte after the NUL that ends the previous module) — strings, templates,
# comments and regex literals by the previous significant token, as JS itself does — bounds the
# expression around the anchor (it must hold the literal), and prints the whole function
# declaration that holds it, identifiers numbered. A character walk back, the method the lexer
# replaced, could not tell a regex `/` from a division or a quote that opens from one that closes;
# a one-expression cut, the method the declaration replaced, missed statements and operators
# beside the expression (decisions.md 2026-10-14, 2026-10-18). NEVER SKIP: every occurrence must
# come back a unit, or the whole check fails and names the build, the offset and the reason — a
# module that does not lex end to end with every bracket closed, an anchor not at a token boundary
# (in a string or comment, OR a real predicate a lexer defect mis-read — `function(){}/1` lexed as
# a regex did until 2026-10-18), a cut without the literal, no enclosing declaration, the inline
# reducer shape, an oversized declaration, a helper that exits non-zero or answers a different
# number of lines than there are offsets. A good site never outweighs a failed one. Copies collapse
# by exact line equality. Needs node; without it the check is EMPTY, never a pass.
# extract_units <exe> <anchor> <literal> <line-prefix> <what> [<must-contain>] — the NEVER-SKIP unit loop
# above, shared by checks 5, 6 and 7: every anchor occurrence goes to `js-expr-bound.js --unit
# <literal>` and must come back a unit (holding <must-contain> when given), or the check fails
# naming the build, the offset and the reason. Prints `<line-prefix> <numbered declaration>`, one
# per distinct declaration, in first-seen order.
extract_units() {
  local exe=$1 anchor=$2 lit=$3 prefix=$4 what=$5 must=${6:-} offs lines rc i out s dup bad="" ver
  local -a O L seen=()
  ver=$(basename "$exe")
  command -v node >/dev/null 2>&1 || { echo "$TAG node not on PATH — the $what cannot be bounded" >&2; return 1; }
  offs=$(command grep -aobF -- "$anchor" "$exe" 2>/dev/null | cut -d: -f1)
  [ -n "$offs" ] || return 1
  # shellcheck disable=SC2086  # offsets are digits; one argument each
  lines=$(node "$REPO/scripts/lib/js-expr-bound.js" --unit "$lit" "$exe" "${#anchor}" $offs); rc=$?
  if [ $rc -ne 0 ]; then
    echo "$TAG $what not bounded in $ver: js-expr-bound.js exited $rc" >&2; return 1
  fi
  mapfile -t O <<< "$offs"; mapfile -t L <<< "$lines"
  if [ "${#L[@]}" -ne "${#O[@]}" ]; then
    echo "$TAG $what not bounded in $ver: js-expr-bound.js gave ${#L[@]} results for ${#O[@]} anchor occurrences" >&2
    return 1
  fi
  for i in "${!O[@]}"; do
    case "${L[$i]}" in
      "unit "*) out="$prefix ${L[$i]#unit }"
        if [ -n "$must" ]; then
          case "$out" in *"$must"*) ;; *) bad+="offset ${O[$i]}: the unit holds no $must"$'\n'; continue ;; esac
        fi ;;
      "fail "*) bad+="offset ${O[$i]}: ${L[$i]#fail }"$'\n'; continue ;;
      *) bad+="offset ${O[$i]}: unrecognized js-expr-bound.js output"$'\n'; continue ;;
    esac
    dup=0
    for s in "${seen[@]}"; do [ "$s" = "$out" ] && { dup=1; break; }; done
    [ "$dup" -eq 1 ] || seen+=("$out")
  done
  if [ -n "$bad" ]; then
    while IFS= read -r s; do
      [ -n "$s" ] && echo "$TAG $what not bounded in $ver at $s" >&2
    done <<< "$bad"
    return 1
  fi
  printf '%s\n' "${seen[@]}"
}

# Then every declaration that references that helper (header, check 6 CALLERS): the wrapper the
# reducer calls since 2.1.316, any direct caller beside it, or the reducer itself (<= 2.1.312); and the
# functions the helper calls and the callers call around it (header, check 6 CALLEES). The unit loop
# above still bounds and judges every anchor occurrence (NEVER SKIP); the lines printed are
# cb-guards.js bypass's, which render the same declarations with each followed call written `@k`.
extract_bypass() {
  local exe=$1 anchor='.excludedFromModeBypassAllow?.()!==!0' offs out ver
  ver=$(basename "$exe")
  extract_units "$exe" "$anchor" '"bypassPermissions"' bypass 'bypass predicate' '"bypassPermissions"' >/dev/null || return 1
  offs=$(command grep -aobF -- "$anchor" "$exe" 2>/dev/null | cut -d: -f1)
  # shellcheck disable=SC2086  # offsets are digits; one argument each
  out=$(node "$REPO/scripts/lib/cb-guards.js" bypass "$exe" "${#anchor}" $offs) \
    || { echo "$TAG bypass helper callers not read in $ver: cb-guards.js failed" >&2; return 1; }
  if command grep -q '^fail ' <<< "$out"; then
    printf '%s\n' "$out" | sed -n "s/^fail /$TAG bypass helper callers not read in $ver: /p" >&2; return 1
  fi
  [ -n "$out" ] || { echo "$TAG bypass helper callers not read in $ver: no output" >&2; return 1; }
  printf '%s\n' "$out" | sed 's/^/bypass /'
}

# --- 7. flag-table readers ------------------------------------------------------------------
# What a table flag MEANS is decided by the functions that read it, and 2.1.312 gave the reducer a
# choice of two readers (`bypassImmune` vs `bypassImmune && !waivableInBypass`) picked by a ternary
# on minified names, which checks 1, 2 and 6 cannot see. scripts/lib/cb-readers.js prints every
# function declaration reading a table flag (`readers read <hash> <numbered unit>`), the module
# functions those readers call (`readers call …`: the primary-plus-`also` category helper), and the
# sequence of readers the permission reducer references (`readers selects <hash>…`), bound through
# the reducer module's unaliased imports. A redefined reader, a changed helper, a new reader and a
# swapped selection are each a drift; a consistent minifier rename is not. The flag names come from
# check 1's lines, so a failed registry fails this check too. NEVER SKIP, needs node, ~3 s uncached.
extract_readers() {
  local exe=$1 flags=$2 hits rh out ver
  ver=$(basename "$exe")
  command -v node >/dev/null 2>&1 || { echo "$TAG node not on PATH — the flag-table readers cannot be read" >&2; return 1; }
  [ -n "$flags" ] || return 1
  hits=$(command grep -aobE -- "\??\.($flags)\b" "$exe" 2>/dev/null | awk -F: '{print "F:" $1 ":" length($2)}')
  rh=$(command grep -aobF -- "$REDUCER_ANCHOR" "$exe" 2>/dev/null | awk -F: '{print "R:" $1 ":" length($2)}')
  { [ -n "$hits" ] && [ -n "$rh" ]; } || return 1
  # shellcheck disable=SC2086  # one argument per hit
  out=$(node "$REPO/scripts/lib/cb-readers.js" "$exe" $hits $rh) || { echo "$TAG flag-table readers not read in $ver: cb-readers.js failed" >&2; return 1; }
  if command grep -q '^fail ' <<< "$out"; then
    printf '%s\n' "$out" | sed -n "s/^fail /$TAG flag-table readers not read in $ver: /p" >&2; return 1
  fi
  printf '%s\n' "$out"
}

# --- 8. reducer gate -----------------------------------------------------------------------
# The condition the bypass-mode allow return sits under, and every reducer statement writing a binding
# it names or a binding those writes assign from (header, check 8; scripts/lib/cb-guards.js). Needs
# node; NEVER SKIP — a `fail` line from the lib makes the check EMPTY.
extract_gate() {
  local exe=$1 anchor=$REDUCER_ANCHOR offs out ver
  ver=$(basename "$exe")
  command -v node >/dev/null 2>&1 || { echo "$TAG node not on PATH — the reducer gate cannot be read" >&2; return 1; }
  offs=$(command grep -aobF -- "$anchor" "$exe" 2>/dev/null | cut -d: -f1)
  [ -n "$offs" ] || return 1
  # shellcheck disable=SC2086  # offsets are digits; one argument each
  out=$(node "$REPO/scripts/lib/cb-guards.js" gate "$exe" "${#anchor}" $offs) \
    || { echo "$TAG reducer gate not read in $ver: cb-guards.js failed" >&2; return 1; }
  if command grep -q '^fail ' <<< "$out"; then
    printf '%s\n' "$out" | sed -n "s/^fail /$TAG reducer gate not read in $ver: /p" >&2; return 1
  fi
  [ -n "$out" ] || { echo "$TAG reducer gate not read in $ver: no output" >&2; return 1; }
  printf '%s\n' "$out"
}

# --- 10. reducer helpers --------------------------------------------------------------------
# The functions the reducer consults ahead of its bypass-mode allow return, followed and printed whole
# (header, check 10; scripts/lib/cb-guards.js helpers). Needs node; NEVER SKIP — a `fail` line from the
# lib makes the check EMPTY. ~7.5 s and ~400 MB on 2.1.330 (three bundle copies), once per build.
extract_helpers() {
  local exe=$1 anchor=$REDUCER_ANCHOR offs out ver
  ver=$(basename "$exe")
  command -v node >/dev/null 2>&1 || { echo "$TAG node not on PATH — the reducer helpers cannot be read" >&2; return 1; }
  offs=$(command grep -aobF -- "$anchor" "$exe" 2>/dev/null | cut -d: -f1)
  [ -n "$offs" ] || return 1
  # shellcheck disable=SC2086  # offsets are digits; one argument each
  out=$(node "$REPO/scripts/lib/cb-guards.js" helpers "$exe" "${#anchor}" $offs) \
    || { echo "$TAG reducer helpers not read in $ver: cb-guards.js failed" >&2; return 1; }
  if command grep -q '^fail ' <<< "$out"; then
    printf '%s\n' "$out" | sed -n "s/^fail /$TAG reducer helpers not read in $ver: /p" >&2; return 1
  fi
  [ -n "$out" ] || { echo "$TAG reducer helpers not read in $ver: no output" >&2; return 1; }
  printf '%s\n' "$out"
}

# --- 9. read-deny judge ---------------------------------------------------------------------
# The function the read checks call before `${X} Claude Code does not read this file in this session.`
# (header, check 9). No occurrence of the message anywhere is `readdeny absent` (grep exit 1); a read
# error (grep exit 2) is EMPTY, never absent.
extract_readdeny() {
  local exe=$1 msg='Claude Code does not read this file in this session.' offs rc out ver
  ver=$(basename "$exe")
  offs=$(command grep -aobF -- "$msg" "$exe" 2>/dev/null | cut -d: -f1); rc=$?
  if [ $rc -eq 1 ] && [ -z "$offs" ]; then echo 'readdeny absent'; return 0; fi
  { [ $rc -eq 0 ] && [ -n "$offs" ]; } || { echo "$TAG read-deny judge not read in $ver: grep exited $rc" >&2; return 1; }
  command -v node >/dev/null 2>&1 || { echo "$TAG node not on PATH — the read-deny judge cannot be read" >&2; return 1; }
  # shellcheck disable=SC2086  # offsets are digits; one argument each
  out=$(node "$REPO/scripts/lib/cb-guards.js" readdeny "$exe" "${#msg}" $offs) \
    || { echo "$TAG read-deny judge not read in $ver: cb-guards.js failed" >&2; return 1; }
  if command grep -q '^fail ' <<< "$out"; then
    printf '%s\n' "$out" | sed -n "s/^fail /$TAG read-deny judge not read in $ver: /p" >&2; return 1
  fi
  [ -n "$out" ] || { echo "$TAG read-deny judge not read in $ver: no output" >&2; return 1; }
  printf '%s\n' "$out"
}

# --- 3. generic branch -----------------------------------------------------------------------
extract_generic() {
  local exe=$1 off chunk
  off=$(first_offset 'bashMissKind:"cd-compound-read"' "$exe")
  if [ -z "$off" ]; then echo "generic absent"; return 0; fi
  chunk=$(seek "$exe" $((off - 400)) 460)
  # The decisionReason object that carries the tag: text between the last `decisionReason:{`
  # before the tag and the tag itself.
  local reason; reason=$(printf '%s' "$chunk" | awk '{buf=buf $0} END{
      t=index(buf,"bashMissKind:\"cd-compound-read\""); h=substr(buf,1,t-1)
      p=0; while((q=index(h,"decisionReason:{"))>0){p+=q; h=substr(h,q+1)}
      if(!p){print "NO-DECISIONREASON"; exit}
      print substr(buf,p)}')
  case "$reason" in
    NO-DECISIONREASON) echo "generic unparsed" ;;
    *circuitBreaker:*) echo "generic circuit" ;;
    *'type:"other"'*)  echo "generic other" ;;
    *)                 echo "generic unknown-type" ;;
  esac
}

# build_kind <exe> — aot | js-bundle | unknown (scripts/lib/cc-build-kind.js). Any failure, node
# missing included, answers unknown, which takes the extraction path: only a positive `aot` skips.
build_kind() {
  local k
  k=$(node "$REPO/scripts/lib/cc-build-kind.js" "$1" 2>/dev/null) || { echo unknown; return 0; }
  printf '%s\n' "${k%%$'\t'*}"
}

snapshot() {
  # Every check runs, whichever failed before it. A check that cannot extract prints
  # `!failed <check>` in place of its lines, and the return is 2 when any did: the caller still
  # compares the checks that completed, so a drift elsewhere is shown, never hidden behind EMPTY.
  local exe=$1 r rc p copies="" failed=0 flags=""
  r=$(extract_registry "$exe"); rc=$?
  if [ $rc -eq 0 ] && [ -n "$r" ]; then
    printf '%s\n' "$r"
    flags=$(printf '%s\n' "$r" | sed -n 's/^registry [^ ]* //p' | tr ' ' '\n' | sed 's/=.*//; s/\$/\\$/g' | sort -u | paste -sd'|' -)
    if p=$(printf '%s\n' "$r" | extract_producers "$exe"); then printf '%s\n' "$p"; else echo '!failed producers'; failed=1; fi
  else printf '%s\n' '!failed registry' '!failed producers'; failed=1; fi
  r=$(extract_reducer "$exe"); rc=$?
  copies=$(printf '%s\n' "$r" | sed -n 's/^copies //p')
  r=$(printf '%s\n' "$r" | command grep -v '^copies ')
  if [ $rc -eq 0 ] && [ -n "$r" ]; then
    printf '%s\n' "$r"
    extract_callers "$exe" "$copies"
  else
    printf '%s\n' '!failed reducer' '!failed callers'; failed=1   # callers are counted per reducer copy
  fi
  if r=$(extract_resolver "$exe"); then printf '%s\n' "$r"; else echo '!failed resolver'; failed=1; fi
  if r=$(extract_bypass "$exe"); then printf '%s\n' "$r"; else echo '!failed bypass'; failed=1; fi
  if r=$(extract_readers "$exe" "$flags"); then printf '%s\n' "$r"; else echo '!failed readers'; failed=1; fi
  if r=$(extract_gate "$exe"); then printf '%s\n' "$r"; else echo '!failed gate'; failed=1; fi
  if r=$(extract_helpers "$exe"); then printf '%s\n' "$r"; else echo '!failed helper'; failed=1; fi
  if r=$(extract_readdeny "$exe"); then printf '%s\n' "$r"; else echo '!failed readdeny'; failed=1; fi
  extract_generic "$exe"
  [ "$failed" -eq 0 ] || return 2
}

if [ "$MODE" = print ]; then
  [ -f "$PRINT_TARGET" ] || { echo "$TAG --print needs an executable path" >&2; exit 3; }
  if [ "$(build_kind "$PRINT_TARGET")" = aot ]; then
    echo "$TAG --print refused: $(basename "$PRINT_TARGET") is compiled ahead of time; there is no registry to snapshot" >&2; exit 4
  fi
  # Buffered: a failed extraction prints NOTHING to stdout, so `--print … > config/…` can never
  # write a partial baseline (unbuffered, a run without node wrote 79 lines and no bypass line).
  snap=$(snapshot "$PRINT_TARGET"); rc=$?
  if [ $rc -ne 0 ]; then
    echo "$TAG EMPTY EXTRACTION from $PRINT_TARGET ($(printf '%s\n' "$snap" | sed -n 's/^!failed //p' | paste -sd, -)) — anchors need re-deriving; nothing printed" >&2
    exit 2
  fi
  printf '# baseline-build: %s\n%s\n' "$(basename "$PRINT_TARGET")" "$snap"
  exit 0
fi

[ -r "$BASELINE" ] || { echo "$TAG baseline missing: $BASELINE" >&2; exit 3; }
[ -d "$VERSIONS_DIR" ] || { echo "$TAG no versions dir at $VERSIONS_DIR — nothing to inspect (not a pass)" >&2; exit 2; }

# The generic-branch line is compared separately: `absent` is allowed to differ from the
# baseline (premise strengthened), `circuit` is a drift, anything else is a drift too.
baseline_core=$(command grep -v '^generic \|^#' "$BASELINE")
baseline_generic=$(command grep '^generic ' "$BASELINE" | head -1)
# Builds OLDER than the one the baseline was taken from are history, not drift: 2.1.259 is
# still installed beside 2.1.261 and its extra registry key is the known, documented arc.
# Re-reporting it every session would teach the reader to ignore the advisory. Newer builds
# are always checked; an older build is skipped silently.
baseline_build=$(sed -n 's/^# baseline-build: *//p' "$BASELINE" | head -1)
[ -n "$baseline_core" ] || { echo "$TAG baseline has no registry/reducer lines: $BASELINE" >&2; exit 3; }

# --- snapshot cache ----------------------------------------------------------------------------
# What is cached is the EXTRACTION, never the verdict: every run re-compares a snapshot against the
# baseline it reads now, so a drift re-reports every session at the cost of a file read, and an
# accepted baseline, or a redeploy that re-stamps the baseline's mtime (`git archive` writes the
# commit time), re-judges without re-extracting. Until 2026-10-27 the cache held clean verdicts only,
# valid while newer than the baseline: every hook deploy and every outstanding drift re-ran the ~6 s,
# ~240 MB extraction at every session start (20 starts in a row on 2026-10-27).
# - Entry `<ver>@<dev>.<ino>.<size>.<mtime ns>.<ctime ns>.<rev>.snap`: written only for a COMPLETE
#   snapshot (clean or drifted), through a temp file renamed into place. Assumes an installed build is
#   never rewritten in place (each release installs under its own name); inode and ctime still move
#   on a replacement or an in-place write, and the sha256 inside the entry is the record, not checked.
# - A snapshot with a failed check is NOT cached: missing node, a read error or a build caught
#   mid-install would otherwise stay EMPTY until the extractor changed. It goes to `<ident>.empty`,
#   which only a run that was already waiting on the lock when it was written may reuse.
# - One extraction per build at a time: `flock` on `.lock.<ver>`, the cache re-read after the lock is
#   taken, so lanes starting together run one extraction instead of one each. The wait is bounded
#   (CC_CB_LOCK_WAIT, default 60 s); past it the run extracts on its own, never skips.
# - Writing an entry drops entries for builds no longer installed and the old `.ok` verdict files.
LOCK_WAIT="${CC_CB_LOCK_WAIT:-60}"
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/cc-cb.XXXXXX") || { echo "$TAG cannot create a scratch dir — nothing was inspected (not a pass)" >&2; exit 2; }
trap 'rm -rf "$SCRATCH"' EXIT

cache_put() {  # cache_put <file> <exe or ""> <snapshot> <stderr file> — whole or nothing
  local tmp
  mkdir -p "$CACHE_DIR" 2>/dev/null && tmp=$(mktemp "$CACHE_DIR/.tmp.XXXXXX" 2>/dev/null) || return 0
  { [ -z "$2" ] || printf '#sha256=%s\n' "$(sha256sum "$2" 2>/dev/null | cut -c1-64)"
    printf '#checked=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    sed 's/^/#err /' "$4"
    printf '%s\n' "$3"
  } > "$tmp" 2>/dev/null && mv -f "$tmp" "$1" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  return 0
}
cache_prune() {
  local f v
  for f in "$CACHE_DIR"/*.ok "$CACHE_DIR"/*@*; do
    case "$f" in *.ok) rm -f "$f"; continue ;; esac
    v=${f##*/}; v=${v%%@*}
    [ -e "$VERSIONS_DIR/$v" ] || rm -f "$f"
  done
}

# SEEN counts every executable found; COMPARED only those whose snapshot reached the comparison below.
# A build older than the baseline build is SEEN but never COMPARED (its fingerprint would differ by
# age alone), so a directory holding only older builds is not a clean run: exit 4, each one named.
DRIFT=0; EMPTY=0; SEEN=0; COMPILED=0; COMPARED=0; OLDER=()
shopt -s nullglob
for exe in "$VERSIONS_DIR"/*; do
  [ -f "$exe" ] || continue
  SEEN=$((SEEN + 1))
  ver=$(basename "$exe")
  if [ -n "$baseline_build" ] && [ "$ver" != "$baseline_build" ] && \
     [ "$(printf '%s\n%s\n' "$ver" "$baseline_build" | sort -V | head -1)" = "$ver" ]; then
    OLDER+=("$ver")
    continue   # older than the baseline build
  fi
  ident="$ver@$(stat -c '%d.%i.%s.%.9Y.%.9Z' "$exe" 2>/dev/null || echo 0).$EXTRACTOR_REV"
  entry="$CACHE_DIR/$ident.snap"; marker="$CACHE_DIR/$ident.empty"; aotm="$CACHE_DIR/$ident.aot"
  errf="$SCRATCH/$ver.err"; : > "$errf"   # created before the lock wait: its mtime is when this run began waiting
  from=""
  if [ "$NO_CACHE" -eq 0 ]; then
    if [ -f "$entry" ]; then from=$entry
    elif [ -f "$aotm" ]; then from=aot
    elif mkdir -p "$CACHE_DIR" 2>/dev/null && { exec 9>>"$CACHE_DIR/.lock.$ver"; } 2>/dev/null; then
      flock -w "$LOCK_WAIT" 9 2>/dev/null   # a timeout extracts anyway
      if [ -f "$entry" ]; then from=$entry
      elif [ -f "$aotm" ]; then from=aot
      elif [ -f "$marker" ] && ! [ "$errf" -nt "$marker" ]; then from=$marker   # failed while we waited
      fi
    fi
  fi
  # Compiled ahead of time (docs/decisions.md 2026-12-10): no registry to read, so a named
  # UNMEASURED and no extraction. The build kind is asked only by the run that would extract,
  # under the lock, and an `aot` answer is memoised under the same identity a snapshot would use,
  # so a cached start spawns no node and runs waiting on the lock reuse the answer.
  if [ -z "$from" ] && [ "$(exec 9>&-; build_kind "$exe")" = aot ]; then
    [ "$NO_CACHE" -eq 1 ] || { : > "$aotm"; } 2>/dev/null
    from=aot
  fi
  if [ "$from" = aot ]; then
    exec 9>&-
    COMPILED=$((COMPILED + 1))
    [ "$QUIET_COMPILED" -eq 1 ] || echo "$TAG UNMEASURED on $ver — compiled ahead of time: the registry and the reducer are not readable from it (docs/decisions.md 2026-12-10); measured instead by scripts/cc-prompt-replay.py (posture check cc-prompt-replay) and the ask log (cc-bash-ask-volume), docs/decisions.md 2026-12-12" >&2
    continue
  fi
  if [ -n "$from" ]; then
    sed -n 's/^#err //p' "$from" >&2
    snap=$(command grep -v '^#' "$from"); rc=0
    ! command grep -q '^!failed ' <<< "$snap" || rc=2
  else
    snap=$(exec 9>&-; snapshot "$exe" 2>"$errf"); rc=$?   # the lock fd is not inherited by node
    cat "$errf" >&2
    if [ $rc -eq 0 ] && ! command grep -q '^!failed ' <<< "$snap"; then
      cache_put "$entry" "$exe" "$snap" "$errf"; cache_prune
    else
      cache_put "$marker" "" "$snap" "$errf"
    fi
  fi
  exec 9>&-

  failed=$(printf '%s\n' "$snap" | sed -n 's/^!failed //p' | paste -sd' ' -)
  [ $rc -eq 0 ] || [ -n "$failed" ] || failed=unknown
  snap=$(printf '%s\n' "$snap" | command grep -v '^!failed ')
  core=$(printf '%s\n' "$snap" | command grep -v '^generic ')
  generic=$(printf '%s\n' "$snap" | command grep '^generic ' | head -1)
  # Compare only the checks that completed: a failed check's baseline lines leave the comparison,
  # so its absence is reported as EMPTY below, not as a drift, and every other check still diffs.
  base_cmp=$(printf '%s\n' "$baseline_core" | awk -v f=" $failed " 'index(f, " " $1 " ") == 0')
  COMPARED=$((COMPARED + 1))

  ok=1
  if [ "$core" != "$base_cmp" ]; then
    ok=0
    echo "$TAG DRIFT on $ver — registry/reducer differs from $BASELINE:" >&2
    diff <(printf '%s\n' "$base_cmp") <(printf '%s\n' "$core") | sed 's/^/    /' >&2
  fi
  if [ "$generic" != "$baseline_generic" ]; then
    case "$generic" in
      "generic absent") echo "$TAG note: $ver no longer carries the generic cd-compound-read ask (premise strengthened, not a drift)" >&2 ;;
      *) ok=0; echo "$TAG DRIFT on $ver — generic cd-compound-read ask is now '$generic' (baseline '$baseline_generic')" >&2 ;;
    esac
  fi

  if [ -n "$failed" ]; then
    echo "$TAG EMPTY EXTRACTION on $ver — an anchor stopped matching (check: $failed); this is NOT a clean result" >&2
    [ $ok -eq 1 ] || echo "$TAG    the drift above is in the checks that completed; --print refuses until '$failed' extracts again" >&2
    EMPTY=1; [ $ok -eq 1 ] || DRIFT=1
  elif [ $ok -eq 0 ]; then
    DRIFT=1
    echo "$TAG    if reviewed and accepted: bash scripts/verify-cc-circuit-breakers.sh --print $exe > config/cc-circuit-breakers.txt.new && mv config/cc-circuit-breakers.txt.new config/cc-circuit-breakers.txt" >&2
  fi
done

# The live probe's verdict rests on this count, never on the exit code alone: a readable build beside
# a compiled one and a compiled build alone both exit 4 (docs/decisions.md 2026-12-12).
[ "$COUNT_COMPARED" -eq 0 ] || echo "compared $COMPARED"
if [ "$SEEN" -eq 0 ]; then
  echo "$TAG no executables under $VERSIONS_DIR — nothing was inspected (not a pass)" >&2; exit 2
fi
[ "$EMPTY" -eq 1 ] && exit 2
[ "$DRIFT" -eq 1 ] && exit 1
# Every installed build is older than the baseline build, so none was compared: not a pass. Before
# 2026-12-12 these runs counted as inspected and exited 0 with no output, which the hourly watcher
# reads as ok and which closes an open alert.
if [ "${#OLDER[@]}" -gt 0 ] && [ "${#OLDER[@]}" -eq "$SEEN" ]; then
  [ "$QUIET_COMPILED" -eq 0 ] || exit 0
  for ver in "${OLDER[@]}"; do
    echo "$TAG UNMEASURED on $ver — older than the baseline build $baseline_build: not compared" >&2
  done
  echo "$TAG every installed build is older than the baseline build $baseline_build — none was inspected (not a pass)" >&2
  exit 4
fi
# Only compiled builds went unread, and every build that could be read is clean. Its own status, so
# no caller mistakes it for a clean pass (the hourly watcher answers it unmeasured and keeps any open
# alert open); --quiet-compiled (the session-start caller) folds it into 0 and prints nothing.
[ "$COMPILED" -gt 0 ] && [ "$QUIET_COMPILED" -eq 0 ] && exit 4
exit 0
