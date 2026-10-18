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
#   1. REGISTRY — every `<key>:{bypassImmune:!X,classifierRouted:!Y[,<flag>:!Z ...]}` entry of
#      the registry object, parsed to the object's STRUCTURAL TERMINATOR (brace walk), never a
#      byte window: new entries are precisely the event being monitored, and a window truncates
#      the tail. Flags after the two fixed columns (2.1.269 added `hostPersonOnly` and
#      `localProjectionOnly` to every entry) are emitted as trailing `<flag>=<bit>` columns, so
#      the full key -> flags map is compared and a renamed key, a flipped flag, a new flag or a
#      new key all surface — a name-grep for one tag would miss most of those.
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
#      per copy; an uneven split is emitted raw (`set=9/2`), which is itself a drift.
#   5. RESOLVER — the effective-mode resolver's bypass-exclusion terms: the disjunction that
#      answers "auto"/"default" instead of the session's bypass mode for a tool, so the reducer
#      (check 2) never sees bypass for it. Both recent bypass removals landed HERE, not in the
#      reducer: 2.1.285 added `excludedFromModeBypassAllow` (Claude in Chrome) and 2.1.292 added
#      a hosted-desktop MCP term; the 2.1.292 one surfaced only because its ask also landed in
#      the reducer window. One identifier-free line per term (`resolver exclude _(_?.mcpInfo)`),
#      plus the answer expression, anchored on the property access `.mcpPermissionModeOverrides`
#      and accepted only where the session's `"bypassPermissions"` test sits between that anchor
#      and the exclusion `if(`. 2.1.300 rewrote the override read from `?.[s]` to
#      `!==void 0?<f>(n.mcpPermissionModeOverrides,r)`, which the old `?.[` anchor never matched.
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
#
# ONE EXECUTABLE MAY HOLD THE BUNDLE MORE THAN ONCE. 2.1.270 (409MB) embeds the JS bundle twice,
# byte-identical, so every literal anchor hits twice; the registry reads the first hit, the
# reducer collapses identical fingerprints and the caller counts are taken per copy, so a doubled
# bundle is not a drift.
#
# FAIL CLOSED. An empty extraction is exit 2, never a pass: the shape of this repo's `find`
# false-clean trap (docs/troubleshooting.md) is exactly an anchor that stops matching while the
# loop prints nothing and reads green. The anchors are stable literals (real flag names, real
# property names, the `bypassImmune:` token), never minified identifiers.
#
# EVERY CHECK REPORTS ON ITS OWN. All six checks run whichever failed first; a failed check is
# EMPTY (exit 2, the check named) while the checks that completed are still compared against
# their own baseline lines, so a drift elsewhere is shown, not hidden behind EMPTY. That matters
# because recovering from EMPTY means regenerating the baseline, which would otherwise swallow
# the hidden drift unseen. For the same reason `--print` is all or nothing: with any check
# failing it prints nothing and exits 2, so a partial snapshot can never be redirected over the
# baseline (2026-10-14).
#
# WHERE IT RUNS. The local SessionStart path (dhx-plugin/plugins/dhx/hooks/session-start.sh),
# NOT CI: the GitHub-hosted runner has no ~/.local/share/claude/versions/ and would pass
# vacuously forever. Silent on the happy path; a drift or an extraction failure is a stderr
# advisory. Fail-open at the call site (the dispatcher appends `|| true`).
#
# CACHE. A clean verdict is cached per executable identity (name + size + mtime, with the
# sha256 recorded inside the cache file) AND per extractor revision (a hash of this script,
# scripts/lib/js-expr-bound.js and scripts/lib/ident-numbering.js — every file the lib loads, which
# the probe checks against `js-expr-bound.js --deps`), so a fixed extractor re-judges builds an older one passed, and
# repeat session starts cost one `stat` per build. An EMPTY build is never cached.
# A drift is never cached — it re-reports every session until the baseline is updated.
#
# USAGE
#   bash scripts/verify-cc-circuit-breakers.sh                 # check every installed build
#   bash scripts/verify-cc-circuit-breakers.sh --print <exe>   # emit the snapshot for a build
#   bash scripts/verify-cc-circuit-breakers.sh --no-cache      # force re-extraction
# Baseline: config/cc-circuit-breakers.txt (regenerate with --print after a REVIEWED drift).
#
# Override seams (probes): CC_VERSIONS_DIR, CC_CB_BASELINE, CC_CB_CACHE_DIR.
#
# EXIT CODES
#   0  every installed build matches the baseline (or the verdict was cached clean)
#   1  at least one build DRIFTED from the baseline — read the diff on stderr
#   2  an extraction came back EMPTY on at least one build — the anchors need re-deriving
#   3  usage / baseline missing

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSIONS_DIR="${CC_VERSIONS_DIR:-$HOME/.local/share/claude/versions}"
BASELINE="${CC_CB_BASELINE:-$REPO/config/cc-circuit-breakers.txt}"
CACHE_DIR="${CC_CB_CACHE_DIR:-$HOME/.cache/dhx/cc-circuit-breakers}"
TAG="[cc-circuit-breakers]"
# A clean verdict is cached per build AND per extractor revision: a fix to this script, its lexer or
# the numbering helper the lexer loads must re-judge builds an older extractor passed, so the
# revision is part of the cache name. The files are named here, not read from `--deps`, so a cached
# session start spawns no node; the probe fails if `--deps` ever names a file this list lacks.
EXTRACTOR_REV=$(cat "${BASH_SOURCE[0]}" "$REPO/scripts/lib/js-expr-bound.js" "$REPO/scripts/lib/ident-numbering.js" 2>/dev/null | sha256sum | cut -c1-12)

MODE=check; NO_CACHE=0; PRINT_TARGET=""
while [ $# -gt 0 ]; do
  case "$1" in
    --print) MODE=print; PRINT_TARGET="${2:-}"; shift ;;
    --no-cache) NO_CACHE=1 ;;
    -h|--help) sed -n '2,122p' "$0"; exit 0 ;;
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
# Anchor on the first `bypassImmune:` token (a real property name), back up to the `{` that
# opens the enclosing object, then brace-walk forward to its terminator.
extract_registry() {
  local exe=$1 off chunk
  off=$(first_offset '{bypassImmune:!' "$exe")
  [ -n "$off" ] || return 1
  # Registry keys are short; 400 bytes before the first entry is ample to find the `={`.
  chunk=$(seek "$exe" $((off - 400)) 4400)
  printf '%s' "$chunk" | awk '
    { buf = buf $0 }
    END {
      # The registry object opens at the last "={" before the first bypassImmune token.
      t = index(buf, "{bypassImmune:!"); if (!t) exit 1
      head = substr(buf, 1, t - 1)
      start = 0
      while ((p = index(head, "={")) > 0) { start += p + 1; head = substr(head, p + 2) }
      if (!start) exit 1
      body = substr(buf, start)                  # begins at the opening brace of the literal
      depth = 0; end = 0
      for (i = 1; i <= length(body); i++) {
        c = substr(body, i, 1)
        if (c == "{") depth++
        else if (c == "}") { depth--; if (depth == 0) { end = i; break } }
      }
      if (!end) exit 1
      obj = substr(body, 1, end)
      # One line per entry, in source order.
      # An entry is `<key>:{bypassImmune:!X,classifierRouted:!Y[,<flag>:!Z ...]}` — 2.1.269
      # widened every entry with `hostPersonOnly` and `localProjectionOnly`, so the match runs
      # from the two anchor flags to the closing `}` of that entry, and any further `<name>:!<bit>` flags
      # are emitted after the two fixed columns (absent on builds that lack them). A new flag,
      # a flipped flag, a renamed key and a new key therefore all surface as a line diff.
      while (match(obj, /[A-Za-z_$][A-Za-z0-9_$]*:\{bypassImmune:![01],classifierRouted:![01](,[A-Za-z_$][A-Za-z0-9_$]*:![01])*\}/)) {
        e = substr(obj, RSTART, RLENGTH); obj = substr(obj, RSTART + RLENGTH)
        key = e; sub(/:.*/, "", key)
        bi = (e ~ /bypassImmune:!0/) ? 1 : 0
        cr = (e ~ /classifierRouted:!0/) ? 1 : 0
        line = sprintf("registry %s bypassImmune=%d classifierRouted=%d", key, bi, cr)
        rest = e; sub(/^[^{]*\{bypassImmune:![01],classifierRouted:![01]/, "", rest); sub(/\}$/, "", rest)
        while (match(rest, /[A-Za-z_$][A-Za-z0-9_$]*:![01]/)) {
          f = substr(rest, RSTART, RLENGTH); rest = substr(rest, RSTART + RLENGTH)
          fname = f; sub(/:.*/, "", fname)
          line = line sprintf(" %s=%d", fname, (f ~ /!0$/) ? 1 : 0)
        }
        print line
      }
    }'
}

# --- 2. reducer fingerprint ------------------------------------------------------------------
# Anchor: the literal `reason:"requiresUserInteraction"` sits inside the reducer between the
# two bounds. Take a window around it, cut from `checkPermissions(` to the first bypass-mode
# allow return after it, and keep only quoted literals and multi-char property accesses —
# never bare identifiers, which the minifier renames per build.
extract_reducer() {
  local exe=$1 off chunk found=0 seen="" prev=-100000 hits=0 distinct=0 own
  # Every occurrence: the literal also appears in an inner helper that returns null before
  # any mode logic; only the outer reducer has the allow-return within reach of it.
  for off in $(command grep -aob -- 'reason:"requiresUserInteraction"' "$exe" 2>/dev/null | cut -d: -f1); do
    # A window whose 1200-byte lead-in holds an EARLIER anchor fingerprints that anchor's
    # segment again (awk takes the first anchor in the buffer), so it is not a new copy.
    own=1; [ $((off - prev)) -le 1200 ] && own=0; prev=$off
    chunk=$(seek "$exe" $((off - 1200)) 2800)
    out=$(printf '%s' "$chunk" | awk '
      { buf = buf $0 }
      END {
        a = index(buf, "reason:\"requiresUserInteraction\""); if (!a) exit 1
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
# Anchor: the property access `.mcpPermissionModeOverrides`, read inside the function that turns
# the session's mode into a tool's effective mode. Its `if(<i>&&( … ))return` disjunction lists
# the tools taken OUT of bypass (answered "auto"/"default" instead), so the reducer's bypass test
# never sees bypass for them. One line per disjunct, every bare identifier replaced by `_`,
# property names and literals kept — a new exclusion term is a new line. Copies collapse to their
# first sighting, as in check 2. The property is read elsewhere too (state updates, context
# builders), so an anchor counts only when the session's `"bypassPermissions"` test sits between
# it and the exclusion `if(`, within 400 bytes. Through 2.1.296 the read was `?.[s]`; 2.1.300 made
# it `!==void 0?<f>(n.mcpPermissionModeOverrides,r)` (two reads per copy, the same text after).
extract_resolver() {
  local exe=$1 off chunk out seen="" found=0
  for off in $(command grep -aobF -- '.mcpPermissionModeOverrides' "$exe" 2>/dev/null | cut -d: -f1); do
    # The window starts AT this hit: the extraction reads only forward of the anchor, and a
    # lead-in would let an earlier read of the property (within reach) stand in for this one.
    chunk=$(seek "$exe" "$off" 1200)
    out=$(printf '%s' "$chunk" | awk '
      function norm(s,   o, t) {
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
      { buf = buf $0 }
      END {
        a = index(buf, ".mcpPermissionModeOverrides"); if (!a) exit 1
        rest = substr(buf, a)
        # The exclusion test: the first `if(<ident>&&(` after the anchor, near it, with the
        # session bypass test between the two (a read of the property anywhere else has neither).
        if (!match(rest, /if\([A-Za-z_$][A-Za-z0-9_$]*&&\(/)) exit 1
        if (RSTART > 400 || index(substr(rest, 1, RSTART), "\"bypassPermissions\"") == 0) exit 1
        body = substr(rest, RSTART + RLENGTH)
        depth = 1; cur = ""; n = 0
        for (i = 1; i <= length(body); i++) {
          c = substr(body, i, 1)
          if (c == "(") depth++
          else if (c == ")") { depth--; if (depth == 0) break }
          if (depth == 1 && substr(body, i, 2) == "||") { terms[++n] = cur; cur = ""; i++; continue }
          cur = cur c
        }
        if (depth != 0) exit 1
        terms[++n] = cur
        tail = substr(body, i + 1, 80)
        if (tail !~ /^\)return /) exit 1
        for (k = 1; k <= n; k++) printf "resolver exclude %s\n", norm(terms[k])
        r = tail; sub(/^\)return /, "", r); sub(/;.*/, "", r); sub(/}.*/, "", r)
        printf "resolver answers %s\n", norm(r)
        if (n < 2) exit 1
      }') || continue
    [ -n "$out" ] || continue
    case "$seen" in *"|$out|"*) continue ;; esac
    seen="$seen|$out|"; printf '%s\n' "$out"; found=1
  done
  [ "$found" -eq 1 ]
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
extract_bypass() {
  local exe=$1 offs lines rc i out s dup bad="" ver
  local anchor='.excludedFromModeBypassAllow?.()!==!0'
  local -a O L seen=()
  ver=$(basename "$exe")
  command -v node >/dev/null 2>&1 || { echo "$TAG node not on PATH — the bypass predicate cannot be bounded" >&2; return 1; }
  offs=$(command grep -aobF -- "$anchor" "$exe" 2>/dev/null | cut -d: -f1)
  [ -n "$offs" ] || return 1
  # shellcheck disable=SC2086  # offsets are digits; one argument each
  lines=$(node "$REPO/scripts/lib/js-expr-bound.js" --unit '"bypassPermissions"' "$exe" "${#anchor}" $offs); rc=$?
  if [ $rc -ne 0 ]; then
    echo "$TAG bypass predicate not bounded in $ver: js-expr-bound.js exited $rc" >&2; return 1
  fi
  mapfile -t O <<< "$offs"; mapfile -t L <<< "$lines"
  if [ "${#L[@]}" -ne "${#O[@]}" ]; then
    echo "$TAG bypass predicate not bounded in $ver: js-expr-bound.js gave ${#L[@]} results for ${#O[@]} anchor occurrences" >&2
    return 1
  fi
  for i in "${!O[@]}"; do
    case "${L[$i]}" in
      "unit "*) out="bypass ${L[$i]#unit }"
        case "$out" in *'"bypassPermissions"'*) ;; *) bad+="offset ${O[$i]}: the unit holds no \"bypassPermissions\""$'\n'; continue ;; esac ;;
      "fail "*) bad+="offset ${O[$i]}: ${L[$i]#fail }"$'\n'; continue ;;
      *) bad+="offset ${O[$i]}: unrecognized js-expr-bound.js output"$'\n'; continue ;;
    esac
    dup=0
    for s in "${seen[@]}"; do [ "$s" = "$out" ] && { dup=1; break; }; done
    [ "$dup" -eq 1 ] || seen+=("$out")
  done
  if [ -n "$bad" ]; then
    while IFS= read -r s; do
      [ -n "$s" ] && echo "$TAG bypass predicate not bounded in $ver at $s" >&2
    done <<< "$bad"
    return 1
  fi
  printf '%s\n' "${seen[@]}"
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

snapshot() {
  # Every check runs, whichever failed before it. A check that cannot extract prints
  # `!failed <check>` in place of its lines, and the return is 2 when any did: the caller still
  # compares the checks that completed, so a drift elsewhere is shown, never hidden behind EMPTY.
  local exe=$1 r rc copies="" failed=0
  r=$(extract_registry "$exe"); rc=$?
  if [ $rc -eq 0 ] && [ -n "$r" ]; then printf '%s\n' "$r"; else echo '!failed registry'; failed=1; fi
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
  extract_generic "$exe"
  [ "$failed" -eq 0 ] || return 2
}

if [ "$MODE" = print ]; then
  [ -f "$PRINT_TARGET" ] || { echo "$TAG --print needs an executable path" >&2; exit 3; }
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

DRIFT=0; EMPTY=0; SEEN=0
shopt -s nullglob
for exe in "$VERSIONS_DIR"/*; do
  [ -f "$exe" ] || continue
  SEEN=$((SEEN + 1))
  ver=$(basename "$exe")
  if [ -n "$baseline_build" ] && [ "$ver" != "$baseline_build" ] && \
     [ "$(printf '%s\n%s\n' "$ver" "$baseline_build" | sort -V | head -1)" = "$ver" ]; then
    continue   # older than the baseline build
  fi
  ident="$ver.$(stat -c '%s.%Y' "$exe" 2>/dev/null || echo 0).$EXTRACTOR_REV"
  cache="$CACHE_DIR/$ident.ok"
  if [ "$NO_CACHE" -eq 0 ] && [ -f "$cache" ] && [ "$cache" -nt "$BASELINE" ]; then continue; fi

  snap=$(snapshot "$exe"); rc=$?
  failed=$(printf '%s\n' "$snap" | sed -n 's/^!failed //p' | paste -sd' ' -)
  [ $rc -eq 0 ] || [ -n "$failed" ] || failed=unknown
  snap=$(printf '%s\n' "$snap" | command grep -v '^!failed ')
  core=$(printf '%s\n' "$snap" | command grep -v '^generic ')
  generic=$(printf '%s\n' "$snap" | command grep '^generic ' | head -1)
  # Compare only the checks that completed: a failed check's baseline lines leave the comparison,
  # so its absence is reported as EMPTY below, not as a drift, and every other check still diffs.
  base_cmp=$(printf '%s\n' "$baseline_core" | awk -v f=" $failed " 'index(f, " " $1 " ") == 0')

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
  elif [ $ok -eq 1 ]; then
    mkdir -p "$CACHE_DIR" 2>/dev/null && printf 'sha256=%s\nchecked=%s\n' \
      "$(sha256sum "$exe" 2>/dev/null | cut -c1-64)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$cache" 2>/dev/null
  else
    DRIFT=1
    echo "$TAG    if reviewed and accepted: bash scripts/verify-cc-circuit-breakers.sh --print $exe > config/cc-circuit-breakers.txt" >&2
  fi
done

if [ "$SEEN" -eq 0 ]; then
  echo "$TAG no executables under $VERSIONS_DIR — nothing was inspected (not a pass)" >&2; exit 2
fi
[ "$EMPTY" -eq 1 ] && exit 2
[ "$DRIFT" -eq 1 ] && exit 1
exit 0
