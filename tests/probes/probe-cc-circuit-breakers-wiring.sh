#!/usr/bin/env bash
# SUITE_TIMEOUT: 420  (230 cells: 108 s standalone, 2026-12-12, CC 2.1.337-2.1.346 installed, after the nothing-compared cells U1-U7;
#                      223 cells: 260 s standalone at load ~40-50 on 32 cores, 2026-12-10, CC 2.1.334-2.1.341 installed, after the
#                      compiled-build cells F1-F6 (~2 s); 212 cells: 370 s standalone at load ~95-119 on 32 cores, 2026-11-26, CC 2.1.327-2.1.332 installed,
#                      after the Y/P cells and without the moved live cell; 203 cells: 216-253 s standalone, 2026-11-25, CC 2.1.327-2.1.330 installed, after check 6's callee cells;
#                      192 cells: 260 s standalone, 2026-11-21, CC 2.1.323-2.1.330 installed, after check 10's cells and a
#                      ~7 s helper extraction per live build; 177 cells: 205 s the same day before them;
#                      177 cells: 100 s standalone at load ~54 falling to ~19, 2026-11-18, CC 2.1.319-2.1.327 installed;
#                      139 cells: 111 s standalone at load ~33 on 32 cores after the S cells, 2026-10-27; 128 cells:
#                      136 s at load ~72 the same day, CC 2.1.309/310/312 installed;
#                      the 101-cell suite before it took 63 s at the same load. Each synthetic cell runs the monitor,
#                      four node lexes per build since check 7; 45 s the same hour at lighter load; red in the
#                      hermetic tier under the 30 s default x4)
# SAFE_FOR_LIVE: yes  (read-only grep of the in-repo dispatcher; behavioural cells run the
#   monitor with CC_VERSIONS_DIR / CC_CB_BASELINE / CC_CB_CACHE_DIR pointed at a mktemp
#   sandbox holding SYNTHETIC executables — never the live ~/.local/share/claude/versions/,
#   never the live ~/.cache/dhx/)
#
# probe-cc-circuit-breakers-wiring.sh
#
# 1. Invariant: scripts/verify-cc-circuit-breakers.sh is wired into the SessionStart
#    dispatcher (filesystem-only, fail-open, NOT CI), and it behaves as a FAIL-CLOSED set-drift
#    monitor: a new bypass-immune registry key is a DRIFT (exit 1), a renamed key is a DRIFT,
#    a flipped flag is a DRIFT, a re-ordered reducer is a DRIFT, a generic ask that acquires a
#    circuitBreaker is a DRIFT, an anchor that stops matching is an EMPTY EXTRACTION (exit 2,
#    never a pass), an ABSENT generic ask is a note (exit 0), a complete snapshot is cached and
#    re-compared every run (S0-S10 below), a build older than the baseline's is skipped — and a directory
#    holding ONLY such builds is exit 4, not a pass, with the live probe reading it as a SKIP (U1-U7) —, a registry entry that carries
#    flags beyond the two fixed columns still extracts (2.1.269 shape), and a bundle embedded
#    twice in one executable yields one reducer fingerprint (2.1.270 shape). Caller side
#    (2.1.288): the per-copy count of sites that SET or READ the reducer option
#    `crashIsObjection` is in the snapshot — a caller that arms it (literal, or a variable
#    through the forwarding wrapper) is a DRIFT, a new consumer is a DRIFT, a minifier
#    rename of every function involved is NOT, and an armed copy beside an unarmed one is.
#    Resolver side (2.1.292): the effective-mode resolver's bypass-exclusion terms are in the
#    snapshot — a NEW term is a DRIFT, a minifier rename of every identifier is NOT, and a build
#    whose resolver anchor is gone is an EMPTY EXTRACTION. 2.1.300 re-keying: the resolver reads
#    the same through the 2.1.300 override shape (`!==void 0?<f>(n.mcpPermissionModeOverrides,r)`),
#    a read of the property with no bypass test before the `if(` is not the resolver (exit 2 when
#    it is the only one), and the bypass predicate the reducer now calls as a helper is its own
#    snapshot line: inline and helper print the same line, a new term is a DRIFT, and a build
#    without the predicate's anchor is an EMPTY EXTRACTION. A conjunct ANDed in FRONT of the
#    `"bypassPermissions"` group — helper or inline — is a DRIFT too (the cut starts at the whole
#    expression, not at that group's paren), however long the leading run. The cut is bounded on
#    a token stream lexed forward from the module start (scripts/lib/js-expr-bound.js), so an
#    outer group around the whole predicate, a regex literal holding `(` (AC cells T29, T30), a
#    ternary or call wrapped around it, and a string, template or comment holding a bracket are all
#    DRIFTs; a module that does not lex end to end, or a host without node, is an EMPTY
#    EXTRACTION, never a pass. NEVER SKIP (2026-10-14): every anchor occurrence must bound to an
#    expression holding the literal — one in a string, one in a module that does not lex and one
#    without the literal are each EMPTY even beside a good site (T32, T35, T36), a distinct second
#    site is a DRIFT (T38), and so is a real second predicate after a function expression divided,
#    which the lexer reads as division since 2026-10-18 (T37; brace kinds, T43), a helper that
#    exits non-zero or answers the wrong number of lines is EMPTY (T42). Every check reports on
#    its own: a failed check does not hide another's drift and nothing is cached (T39); --print
#    prints nothing unless every check extracts (T40); a revised extractor re-judges a build an
#    older one cached clean (T41).
#    2026-10-27 (CC 2.1.312): the registry is read WHOLE — a flag between the two historic columns
#    extracts as its own column where the pre-fix entry regex matches nothing (R1), an entry without
#    bypassImmune is a member (R2), a pure flag reorder is no drift (R3), every unreadable member is
#    EMPTY with its reason (R4), a spread's entries are members (R5) and copies that disagree drift
#    (R6). The resolver is anchored on its own term, and its whole declaration and the override
#    helper's are lines: a re-inlined helper, a changed mode test and a changed helper argument each
#    drift on the unit lines with the term lines unchanged (T21, Z1, Z2). Check 7 lists the
#    flag-table readers, the helper they call and the reducer's pick: a swapped or dropped pick, a
#    redefined reader, a changed helper and a new same-named reader drift, a consistent rename does
#    not, and an aliased reader import is EMPTY (K0-K7).
#    2026-10-27 snapshot cache: the extraction is cached, the verdict re-derived every run — a cached
#    drift re-reports with node off PATH, a re-stamped or accepted baseline does not re-extract, an
#    in-place rewrite does, a failed extraction is not cached, simultaneous starts share one
#    extraction under a bounded lock, a failure is shared only with runs already waiting, and stale
#    entries are pruned (S0-S10).
#    2026-10-30 (CC 2.1.316): check 6 also prints every declaration that references the bypass
#    helper (scripts/lib/cb-bypass-callers.js) — the reducer calling it directly is one fixed line
#    (V0), the 2.1.312 -> 2.1.316 split shows the name test moving into the wrapper (V1), a new direct
#    caller, a dropped or moved name test each drift (V2-V4), a consistent rename does not (V5), the
#    wrapper importing the helper from another module reads the same (V6), an aliased import or a
#    second exporter of the name is EMPTY (V7, V9), another module's own binding of the name is not
#    read (V8), and a helper nothing references prints `bypass caller none` (V10).
#    2026-11-18 (CC 2.1.327): check 8 prints the condition the reducer's bypass allow sits under and
#    every reducer statement writing the gate or a binding the gate is assigned from (scripts/lib/
#    cb-guards.js gate) — a consistent rename of the gate, its guard and the guard's setters is clean
#    (G1), dropping the guard, setting it in the catch, moving its setter ahead of checkPermissions or
#    changing its value each drift (G2-G5), and an allow under no if( is EMPTY (G6). Check 9 prints
#    the function the read checks call before their "does not read this file" deny, found by that
#    message: a stub given a body drifts (D1), a consistent rename does not (D2), the judge imported
#    from its own module reads the same (D3), a reworded message is a drift to `readdeny absent` (D4),
#    and an undeclared or twice-declared judge, a value calling two functions and the message only
#    outside source modules are each EMPTY (E1-E4). The HEAD-before-this-change monitor exits 0 on
#    G2 and D1 (negative control, run by hand against that commit).
#    2026-11-21 (CC 2.1.329/2.1.330): check 10 prints the functions the reducer consults ahead of its
#    bypass allow (scripts/lib/cb-guards.js helpers): the pre-check text with its early return linked,
#    every post call site in order and a regex after a for-of binding that lexes (H0); a new ask inside
#    the org-limit helper drifts while check 2 does not (H1), so does a dropped call site (H2), a
#    condition-only function's body (H4), one of two calls to identical helpers removed (H5), a call
#    retargeted to an identical wrapper over a different callee (H6), a new ask in a function the
#    pre-check part returns (H8) and a new inline early return there (H9); a consistent rename is clean
#    (H3); a binding before the tool check never pulls a same-named one after it in (H7); a function
#    declared twice or declared nowhere is EMPTY (H10, H11); a helper imported from two modules that print
#    it the same resolves (H12; 2026-11-30, CC 2.1.333's stub `hm`, EMPTY at 1dfe824b) while two that print
#    differently are EMPTY (H13). The monitor at f4073651 exits 0 on H1 and
#    H4 (negative control, reports/2026-11-21-presteer-cc-circuit-breakers-reducer-helpers-evidence/impl/).
#    Every synthetic build declares each function its reducer calls (HELPERS_NOW), and V6's reducer
#    module imports the wrapper it calls, as a real bundle does.
#    2026-11-25: check 6 follows the calls the bypass helper makes, and the calls each caller makes in
#    the expression that consumes the helper's answer, printing each callee whole as `bypass callee @k`
#    (scripts/lib/cb-guards.js bypass). The helper's call retargeted from CL to an existing ALT drifts
#    (X1, the brief's reproducer; the monitor at b023fe0a and at the commit before this one exit 0 on
#    it: reports/2026-11-25-cc-circuit-breakers-bypass-callees-evidence/negative-control/), so do a
#    callee's changed body (X2), the wrapper's name test retargeted (X3) and a read-check caller's rule
#    matcher (X4); a call outside that expression stays numbered (X4b); a callee declared twice or
#    nowhere is EMPTY (X5, X6); a callee imported from two module copies resolves when they print it
#    the same (X7) and is EMPTY when they do not (X8); a callee declared only inside another function is
#    EMPTY (X9), and so is a nested helper whose enclosing function may bind the name (X10) — close
#    review round 1. Every synthetic build declares each function the
#    helpers and callers call (BYPASS_CALLEES_NOW), and V6's wrapper module imports its name test.
#    SECOND LEVEL and PRODUCERS (2026-11-25, CC 2.1.332): a change one level below a callee the
#    caller negates (the wrapper's name test) drifts (Y1), a consistent rename there is clean (Y2), and
#    a callee not called negated keeps its calls numbered, the scope the operator chose (Y3); a first
#    producer for a registered unraised key (P1), one through a constant (P2) and a second raising
#    site (P3) drift. The monitor before this change exits 0 on Y1 and P1-P3
#    (reports/2026-11-26-cc-circuit-breakers-second-level-producers/negative-control.txt).
# 2. Backs: docs/decisions.md "dhx-cd-compound-read-allow — RETIRED" row (2026-09-04), the
#    "cc-circuit-breakers monitor — caller-side crashIsObjection signal" row (2026-10-02), the
#    "cc-circuit-breakers monitor — 2.1.292 … resolver" row (2026-10-06), the
#    "cc-circuit-breakers monitor — 2.1.300 …" row (2026-10-14) and the 2026-10-14 forward-lexer
#    row (check 6 bounded on tokens, scripts/lib/js-expr-bound.js) and the 2026-10-14
#    never-skip / per-check row, the "cc-circuit-breakers monitor — 2.1.312 …" row (2026-10-27) and the
#    snapshot-cache row (2026-10-27), and the "cc-circuit-breakers monitor — 2.1.316 bypass helper
#    split" row (2026-10-30), and the 2026-11-25 "cc-circuit-breakers: check 6 follows a negated
#    exclusion one level further; per-key producer counts" row.
# 3. Run: bash tests/probes/probe-cc-circuit-breakers-wiring.sh
# 4. Not here since 2026-11-26: the committed baseline against the INSTALLED builds. That cell is
#    tests/probes/probe-cc-circuit-breakers-live.sh, LIVE_RUNTIME: yes (docs/decisions.md 2026-11-26
#    installed-build-cells row); every cell left here runs on the repo's bytes and synthetic
#    executables. The timings in
#    SUITE_TIMEOUT above before that date include its uncached extraction of each installed build.
set -uo pipefail
# AC-2 (load brief): wall-clock upper bounds below scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DISPATCHER="$REPO/dhx-plugin/plugins/dhx/hooks/session-start.sh"
MON="$REPO/scripts/verify-cc-circuit-breakers.sh"
BASELINE="$REPO/config/cc-circuit-breakers.txt"

pass=0; fail=0
ok()  { echo "OK   $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }
ck()  { if [ "$1" -eq 0 ]; then ok "$2"; else bad "$2"; fi; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }

echo "--- A. SessionStart wiring ---"
[ -f "$DISPATCHER" ]; ck $? "dispatcher present"
LINE=$(grep -nE 'verify-cc-circuit-breakers\.sh' "$DISPATCHER" | grep -v '^[0-9]*:[[:space:]]*#' | head -1)
[ -n "$LINE" ]; ck $? "dispatcher invokes verify-cc-circuit-breakers.sh (non-comment line)"
grep -q '< */dev/null' <<<"$LINE"; ck $? "invoked with < /dev/null (filesystem-only)"
grep -qE '\|\| *true *$' <<<"$LINE"; ck $? "invocation is fail-open (trailing || true)"
grep -q '\[ -e ' <<<"$LINE"; ck $? "invocation is behind an [ -e ] existence guard"
! grep -q 'verify-cc-circuit-breakers' "$REPO/.github/workflows/publish-mirror.yml" 2>/dev/null
ck $? "monitor is NOT wired into the CI workflow (the hosted runner has no CC binary — it would pass vacuously)"
[ -x "$MON" ]; ck $? "monitor script is executable"
[ -r "$BASELINE" ]; ck $? "baseline config/cc-circuit-breakers.txt present"
grep -q '^# baseline-build: ' "$BASELINE"; ck $? "baseline records the build it was taken from"
grep -q '^registry dangerousRemoval bypassImmune=1' "$BASELINE"; ck $? "baseline carries the registry (dangerousRemoval present)"
! grep -q '^registry deniedPathInsideDirectory' "$BASELINE"; ck $? "baseline does NOT carry deniedPathInsideDirectory (the 2.1.259-only key)"
grep -q '^reducer "PermissionRequest"' "$BASELINE" && grep -q '^reducer \.requiresUserInteraction$' "$BASELINE"
ck $? "baseline carries the reducer fingerprint (its anchor literal, and the requiresUserInteraction test)"
grep -qE '^bypass function _0\(_1,_2,_3,_4\)\{return\(_[0-9]+==="bypassPermissions"\|\|' "$BASELINE" && grep -qF '&&_1.excludedFromModeBypassAllow?.()!==!0' "$BASELINE"
ck $? "baseline carries the bypass helper's whole numbered declaration (the reducer reaches it since 2.1.300)"
grep -qE '^bypass caller (reducer|function )' "$BASELINE"
ck $? "baseline carries the bypass helper's callers (the wrapper the reducer calls since 2.1.316, or the reducer)"
grep -q '^generic other$' "$BASELINE"; ck $? "baseline pins the generic cd-compound-read ask as type:\"other\""
# Per copy (`set=N read=M`), or raw over the copy count (`set=N/C read=M/C`) when a setting module's source rides in
# only some copies — 2.1.330's git-push / PR deny-rule pre-check (`Rs`) is text in 2 of 3 (2026-11-21). Either form pins
# every count, so a new site still drifts.
grep -qE '^callers crashIsObjection (set=[0-9]+ read=[0-9]+|set=[0-9]+/[1-9][0-9]* read=[0-9]+/[1-9][0-9]*)$' "$BASELINE"; ck $? "baseline carries the crashIsObjection caller counts (per copy, or raw over the copy count)"
grep -q '^resolver exclude _?.excludedFromModeBypassAllow?.()===!0$' "$BASELINE" && grep -q '^resolver answers ' "$BASELINE"
ck $? "baseline carries the effective-mode resolver's bypass-exclusion terms"

echo "--- B. behavioural cells against SYNTHETIC executables ---"
# The synthetic builder (`cb_synthetic_build`, called `mk` here) and its fixture constants (CALLERS_NOW, RESOLVER_NOW, READERS_NOW, REG6,
# GEN_OTHER, INLINE_PRED, HELPER_P, HELPER_NOW, BYPASS_CALLEES_NOW, HELPERS_NOW) live in a shared lib
# since 2026-11-26, so probe-posture-watch.sh builds the same executables.
# shellcheck source=tests/probes/lib/cb-synthetic-build.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/cb-synthetic-build.sh" || { echo "FAIL fixture setup: cannot source lib/cb-synthetic-build.sh"; exit 1; }
mk() { cb_synthetic_build "$@"; }   # the lib's builder under this probe's historical name

mkdir -p "$TMP/v" "$TMP/cache"
mk "$TMP/v/9.0.0" "$REG6" "$GEN_OTHER"
BASE="$TMP/baseline.txt"
bash "$MON" --print "$TMP/v/9.0.0" > "$BASE" 2>"$TMP/err"; rc=$?
[ $rc -eq 0 ] && grep -q '^registry outsideReadsBlocked bypassImmune=1 classifierRouted=0$' "$BASE" && grep -q '^generic other$' "$BASE"
ck $? "--print on a synthetic build extracts registry + reducer + generic (rc=$rc)"
[ "$(grep -c '^registry ' "$BASE")" = 6 ]; ck $? "registry parsed to the object terminator: 6 of 6 synthetic keys"

run() { CC_VERSIONS_DIR="$TMP/v" CC_CB_BASELINE="$BASE" CC_CB_CACHE_DIR="$TMP/cache" bash "$MON" "$@" 2>"$TMP/err"; echo $?; }

rc=$(run --no-cache); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]; ck $? "T1 clean build: exit 0, silent (rc=$rc)"
ls "$TMP/cache"/9.0.0@*.snap >/dev/null 2>&1; ck $? "T1 the clean build's snapshot is cached"
rc=$(run); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]; ck $? "T1b cached re-run: exit 0, silent"

mk "$TMP/v/9.0.1" "$REG6,deniedPathInsideDirectory:{bypassImmune:!0,classifierRouted:!1}" "$GEN_OTHER"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q 'DRIFT on 9.0.1' "$TMP/err" && grep -q 'deniedPathInsideDirectory' "$TMP/err"
ck $? "T2 NEW registry key on a newer build: exit 1, diff names the key (rc=$rc)"
ls "$TMP/cache"/9.0.1@*.snap >/dev/null 2>&1; ck $? "T2 the drifted build's snapshot is cached too (it is re-compared every run; S1-S4)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "${REG6/isolatePeerMachines/isolatePeerHosts}" "$GEN_OTHER"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q 'isolatePeerHosts' "$TMP/err"
ck $? "T3 RENAMED key: exit 1 (a tag-name grep would have missed this) (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "${REG6/backgroundOperator:\{bypassImmune:!1/backgroundOperator:\{bypassImmune:!0}" "$GEN_OTHER"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q 'backgroundOperator bypassImmune=1' "$TMP/err"
ck $? "T4 FLIPPED bypassImmune flag on a known key: exit 1 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER" 'if(v?.decisionReason?.bashMissKind==="cd-compound-read")return v;'
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q 'reducer' "$TMP/err"
ck $? "T5 early-ask exception inserted before the bypass allow: exit 1, reducer fingerprint moved (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" 'type:"safetyCheck",reason:"x",classifierApprovable:!1,circuitBreaker:"relativeReadAfterCd",bashMissKind:"cd-compound-read"'
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q "generic cd-compound-read ask is now 'generic circuit'" "$TMP/err"
ck $? "T6 generic ask acquires a circuitBreaker under a NEW tag: exit 1 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" 'type:"other",reason:"unrelated"'
sed -i 's/bashMissKind:"cd-compound-read"//' "$TMP/v/9.0.1"
rc=$(run --no-cache); [ "$rc" = 0 ] && grep -q 'no longer carries the generic' "$TMP/err"
ck $? "T7 generic ask ABSENT: exit 0 with a note (premise strengthened, not a drift) (rc=$rc)"
rm -f "$TMP/v/9.0.1"

printf 'NOTHING TO SEE HERE\n' > "$TMP/v/9.0.1"
rc=$(run --no-cache); [ "$rc" = 2 ] && grep -q 'EMPTY EXTRACTION on 9.0.1' "$TMP/err"
ck $? "T8 anchors absent: exit 2 EMPTY EXTRACTION, never a pass (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/8.9.9" "$REG6,deniedPathInsideDirectory:{bypassImmune:!0,classifierRouted:!1}" "$GEN_OTHER"
rc=$(run --no-cache); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "T9 a build OLDER than the baseline build is skipped silently even with the extra key (rc=$rc)"
rm -f "$TMP/v/8.9.9"

rm -rf "$TMP/v"; mkdir -p "$TMP/v"
rc=$(run --no-cache); [ "$rc" = 2 ]; ck $? "T10 empty versions dir: exit 2 (nothing inspected is not a pass) (rc=$rc)"

# 2.1.269 widened every registry entry to four flags (`hostPersonOnly`, `localProjectionOnly`);
# the two-flag entry regex then matched nothing and the monitor reported EMPTY EXTRACTION on
# every newer build. The entry match now runs to the entry's own `}` and emits any extra flags
# after the two fixed columns, so a widened entry still extracts and a flipped extra flag is a
# visible drift.
REG4="${REG6//classifierRouted:!0\}/classifierRouted:!0,hostPersonOnly:!1,localProjectionOnly:!1\}}"
REG4="${REG4//classifierRouted:!1\}/classifierRouted:!1,hostPersonOnly:!1,localProjectionOnly:!1\}}"
mk "$TMP/v/9.1.0" "$REG4,claudeSettingsFile:{bypassImmune:!1,classifierRouted:!1,hostPersonOnly:!0,localProjectionOnly:!1}" "$GEN_OTHER"
out=$(bash "$MON" --print "$TMP/v/9.1.0" 2>/dev/null); rc=$?
[ $rc -eq 0 ] && [ "$(printf '%s\n' "$out" | grep -c '^registry ')" = 7 ] \
  && grep -q '^registry outsideReadsBlocked bypassImmune=1 classifierRouted=0 hostPersonOnly=0 localProjectionOnly=0$' <<<"$out" \
  && grep -q '^registry claudeSettingsFile bypassImmune=0 classifierRouted=0 hostPersonOnly=1 localProjectionOnly=0$' <<<"$out"
ck $? "T11 four-flag entries (2.1.269 shape): 7 of 7 keys extract, extra flags emitted after the fixed columns (rc=$rc)"

# 2.1.270 carries the JS bundle twice in one executable (byte-identical, +178,229,248 bytes), so
# every reducer anchor hits twice. Identical fingerprints must collapse to one, or the doubled
# reducer block reads as a drift against a single-copy baseline.
# The copies sit in separate modules (a NUL between them), as in the real executable; one module
# declaring every function twice is not a bundle (check 7 refuses the duplicate declarations).
{ cat "$TMP/v/9.1.0"; printf '\000'; cat "$TMP/v/9.1.0"; } > "$TMP/v/9.1.1"; rm -f "$TMP/v/9.1.0"
out2=$(bash "$MON" --print "$TMP/v/9.1.1" 2>/dev/null); rc=$?
[ $rc -eq 0 ] && [ "$(printf '%s\n' "$out2" | grep -c '^reducer ')" = "$(printf '%s\n' "$out" | grep -c '^reducer ')" ] \
  && [ "$(printf '%s\n' "$out2" | grep -v '^#')" = "$(printf '%s\n' "$out" | grep -v '^#')" ]
ck $? "T12 bundle embedded twice (2.1.270 shape): one reducer fingerprint, snapshot identical to the single copy (rc=$rc)"
grep -q '^callers crashIsObjection set=4 read=3$' <<<"$out2"
ck $? "T12b caller counts are per bundle copy: the doubled build still reads set=4 read=3, not 8/6"
rm -f "$TMP/v/9.1.1"

# Caller side (2.1.288). The reducer's catch branch returns an unclearable ask only when its
# options argument carries crashIsObjection:!0, and no 2.1.288 caller passes it there. Arming it
# changes a CALLER, not the reducer body, so the reducer fingerprint (T5) cannot see it; the
# per-copy set/read counts can. Every cell below leaves the registry and the reducer untouched.
mk "$TMP/v/9.0.0" "$REG6" "$GEN_OTHER"
CALLERS_RENAMED=$(sed 's/\bOP(/Qx(/g; s/b3t(/czt(/g; s/nOo(/Hkr(/g; s/k3t(/Zz9(/g; s/WSe(/Ab2(/g; s/Lbn(/q7T(/g' <<<"$CALLERS_NOW")
[ "$CALLERS_RENAMED" != "$CALLERS_NOW" ]; ck $? "T13 fixture: the renamed caller shape really differs from the current one"
mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER" '' "$CALLERS_RENAMED"
rc=$(run --no-cache); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "T13 current caller shape with every function minifier-renamed: exit 0, silent (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER" '' "${CALLERS_NOW/b3t(e,n,B,S,be)/b3t(e,n,B,S,be,\{crashIsObjection:!0\})}"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q 'callers crashIsObjection set=5 read=3' "$TMP/err"
ck $? "T14 ARMED: the main path passes {crashIsObjection:!0} as the reducer's 6th argument: exit 1, set 4 -> 5 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER" '' "${CALLERS_NOW/nOo(B,h,K)/nOo(B,h,K,\{crashIsObjection:Zq\})}"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q 'callers crashIsObjection set=5 read=3' "$TMP/err"
ck $? "T15 ARMED through the forwarding wrapper with a variable value: exit 1 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER" '' "${CALLERS_NOW}function Nx(r){if(r?.crashIsObjection===!0)return{behavior:\"ask\"}}"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q 'callers crashIsObjection set=4 read=4' "$TMP/err"
ck $? "T16 a NEW consumer reads the option: exit 1, read 3 -> 4 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/armed" "$REG6" "$GEN_OTHER" '' "${CALLERS_NOW/b3t(e,n,B,S,be)/b3t(e,n,B,S,be,\{crashIsObjection:!0\})}"
{ cat "$TMP/v/9.0.0"; printf '\000'; cat "$TMP/armed"; } > "$TMP/v/9.0.1"; rm -f "$TMP/armed"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q 'callers crashIsObjection set=9/2 read=6/2' "$TMP/err"
ck $? "T17 two bundle copies, only one armed: exit 1, uneven split emitted raw (rc=$rc)"
rm -f "$TMP/v/9.0.1" "$TMP/v/9.0.0"

# Resolver side (2.1.292). A tool family taken out of bypass at the resolver never touches the
# reducer body, so T5 cannot see it; 2.1.292's hosted-desktop term was caught only because its
# ask also landed in the reducer window. Registry, reducer and callers are untouched below.
mk "$TMP/v/9.0.0" "$REG6" "$GEN_OTHER"
mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER" '' '' "${RESOLVER_NOW/Gg(e?.mcpInfo)||/Gg(e?.mcpInfo)||GJ(e?.mcpInfo)||}"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q '> resolver exclude _(_?.mcpInfo)' "$TMP/err"
ck $? "T18 a NEW bypass-exclusion term in the resolver (2.1.292 shape): exit 1, diff names the term (rc=$rc)"
rm -f "$TMP/v/9.0.1"

RESOLVER_RENAMED=$(sed 's/function Lc(/function eI(/; s/xns(/Qp(/g; s/lL(/T2(/; s/Gg(/xu(/; s/Bie(/Wn(/; s/Kg(/Mu(/; s/\$r(/Zt(/; s/\be?\./a?./g; s/\bn\./b./g; s/\be,n)/a,b)/g; s/(e,n)/(a,b)/g' <<<"$RESOLVER_NOW")
[ "$RESOLVER_RENAMED" != "$RESOLVER_NOW" ]; ck $? "T19 fixture: the renamed resolver really differs from the current one"
mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER" '' '' "$RESOLVER_RENAMED"
rc=$(run --no-cache); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "T19 the current resolver with its identifiers minifier-renamed: exit 0, silent (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER" '' '' 'function T0(e,n){return n.mode}'
rc=$(run --no-cache); [ "$rc" = 2 ] && grep -q 'EMPTY EXTRACTION on 9.0.1' "$TMP/err"
ck $? "T20 resolver anchor gone: exit 2 EMPTY EXTRACTION, never a pass (rc=$rc)"
rm -f "$TMP/v/9.0.1"

# 2.1.300 re-keying. The resolver's override read changed shape (the old `?.[` anchor matched
# nothing and the monitor went EMPTY), and the reducer's bypass test moved into a helper (check 2
# lost it). The resolver is now anchored on `.mcpPermissionModeOverrides` with the bypass test as
# its discriminator, and the bypass predicate is its own line wherever it lives.
RESOLVER_300='function $g(e,n){let r=e?.mcpInfo?.serverName,s=r!==void 0&&n.mcpPermissionModeOverrides!==void 0?ao(n.mcpPermissionModeOverrides,r):void 0,i=n.mode==="bypassPermissions"||n.mode==="auto"||CL(n.mode,n.isBypassPermissionsModeAvailable);if(typeof s==="string"&&i)return s;if(i&&(fu(e?.mcpInfo)||e?.excludedFromModeBypassAllow?.()===!0||hu(e?.mcpInfo)&&n.chromeClassifierFloorEnabled===!0))return n.canAutoClassifierRun===!0?"auto":"default";return n.mode}'
STRAY_READ='function Mt(S){let C=S.toolPermissionContext.mcpPermissionModeOverrides,M=S.toolPermissionContext.mcpAskForTools??{};if(h&&(C||M))return S}'
# 2.1.312 split the override read into its own helper after the resolver; the re-inlined shape
# (2.1.300-2.1.310) has the same four terms, so only the whole-function `resolver unit` lines move.
RESOLVER_INLINE4='function Lc(e,n){let t=e?.mcpInfo?.serverName,r=t!==void 0&&n.mcpPermissionModeOverrides!==void 0?$r(n.mcpPermissionModeOverrides,t):void 0,s=n.mode==="bypassPermissions"||n.mode==="auto"||lL(n.mode,n.isBypassPermissionsModeAvailable);if(typeof r==="string"&&s)return r;if(s&&(Gg(e?.mcpInfo)||Bie(e?.mcpInfo)||e?.excludedFromModeBypassAllow?.()===!0||Kg(e?.mcpInfo)&&n.chromeClassifierFloorEnabled===!0))return n.canAutoClassifierRun===!0?"auto":"default";return n.mode}'
mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER" '' '' "$STRAY_READ$RESOLVER_INLINE4"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q '> resolver unit function _0(_1,_2){let _3=_1?.mcpInfo?.serverName' "$TMP/err" \
  && ! grep -q '[<>] resolver exclude\|[<>] resolver answers' "$TMP/err"
ck $? "T21 the override read re-inlined (2.1.300 shape) beside a stray read of the property: the same term lines, only the whole-function unit lines diff, exit 1 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER" '' '' "${RESOLVER_NOW/n.mode===\"auto\"||/}"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q '> resolver unit ' "$TMP/err" && ! grep -q '[<>] resolver exclude' "$TMP/err"
ck $? "Z1 the resolver's mode test loses its auto arm, every exclusion term unchanged: a unit-line drift, exit 1 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER" '' '' "${RESOLVER_NOW/\$r(n.mcpPermissionModeOverrides,r)/\$r(n.mcpPermissionModeOverrides,e)}"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q '> resolver unit function _0(_1,_2){let _3=_1?.mcpInfo?.serverName;return' "$TMP/err"
ck $? "Z2 the split override helper looks up a different argument: its unit line drifts, exit 1 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER" '' '' "$STRAY_READ${RESOLVER_300/n.mode===\"bypassPermissions\"||/}"
rc=$(run --no-cache); [ "$rc" = 2 ] && grep -q 'EMPTY EXTRACTION on 9.0.1' "$TMP/err"
ck $? "T22 property read with no bypass test before the exclusion if(: not the resolver, exit 2 EMPTY EXTRACTION (rc=$rc)"
rm -f "$TMP/v/9.0.1"

# --- Registry, read whole (2026-10-27, CC 2.1.312). 2.1.312 put `waivableInBypass` between the
# two flags the old regex needed side by side, in every entry, and the monitor went EMPTY.
OLD_ENTRY_RE='[A-Za-z_$][A-Za-z0-9_$]*:\{bypassImmune:![01],classifierRouted:![01](,[A-Za-z_$][A-Za-z0-9_$]*:![01])*\}'
REG7="${REG6//\{bypassImmune:!0,/\{bypassImmune:!0,waivableInBypass:!1,}"
REG7="${REG7//\{bypassImmune:!1,/\{bypassImmune:!1,waivableInBypass:!1,}"
REG7="${REG7/dangerousRemoval:\{bypassImmune:!0,waivableInBypass:!1,/dangerousRemoval:\{bypassImmune:!0,waivableInBypass:!0,}"
mk "$TMP/v/9.0.0" "$REG7" "$GEN_OTHER"
out=$(bash "$MON" --print "$TMP/v/9.0.0" 2>"$TMP/err"); rc=$?
n_old=$(printf '%s' "$REG7" | grep -oE "$OLD_ENTRY_RE" | wc -l)
[ "$rc" = 0 ] && [ "$(grep -c '^registry ' <<<"$out")" = 6 ] && [ "$n_old" = 0 ] \
  && grep -qx 'registry dangerousRemoval bypassImmune=1 classifierRouted=1 waivableInBypass=1' <<<"$out" \
  && grep -qx 'registry backgroundOperator bypassImmune=0 classifierRouted=1 waivableInBypass=0' <<<"$out"
ck $? "R1 a flag BETWEEN the two historic columns (2.1.312 shape): 6 of 6 keys extract, the new flag its own column; the pre-fix entry regex matches $n_old of them (rc=$rc)"
BASE7="$TMP/base7.txt"; printf '%s\n' "$out" > "$BASE7"
run7() { CC_VERSIONS_DIR="$TMP/v" CC_CB_BASELINE="$BASE7" CC_CB_CACHE_DIR="$TMP/cache" bash "$MON" --no-cache 2>"$TMP/err"; echo $?; }

mk "$TMP/v/9.0.1" "$REG7,newCategory:{classifierRouted:!0}" "$GEN_OTHER"
rc=$(run7); [ "$rc" = 1 ] && grep -qF '> registry newCategory bypassImmune=- classifierRouted=1' "$TMP/err"
ck $? "R2 a new entry WITHOUT bypassImmune is still a member: a drift naming it, exit 1 (a bypassImmune-token count would have missed it) (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "${REG7/backgroundOperator:\{bypassImmune:!1,waivableInBypass:!1,classifierRouted:!0/backgroundOperator:\{classifierRouted:!0,waivableInBypass:!1,bypassImmune:!1}" "$GEN_OTHER"
grep -qF 'backgroundOperator:{classifierRouted:!0,waivableInBypass:!1,bypassImmune:!1}' "$TMP/v/9.0.1"; ck $? "R3 fixture: the reordered entry is in the build"
rc=$(run7); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "R3 the flags of one entry reordered, every value the same: no drift, exit 0 (flag order is not monitored; the table is read by key only) (rc=$rc)"
rm -f "$TMP/v/9.0.1"

for bad in 'nested:{bypassImmune:!0,sub:{a:!0}}' '[k]:{bypassImmune:!0}' 'dangerousRemoval:{bypassImmune:!1,classifierRouted:!1}' 'odd:{bypassImmune:x}' 'dup:{bypassImmune:!0,bypassImmune:!1}' '"quoted-key":{bypassImmune:!0}' '...Ve'; do
  mk "$TMP/v/9.0.1" "$REG7,$bad" "$GEN_OTHER"
  rc=$(run7); [ "$rc" = 2 ] && grep -q 'registry unreadable: ' "$TMP/err" && grep -q '(check: registry' "$TMP/err"
  ck $? "R4 an unreadable member ($bad): EMPTY, exit 2, the reason named — never a shorter registry (rc=$rc)"
  rm -f "$TMP/v/9.0.1"
done

mk "$TMP/v/9.0.1" "$REG7,...{spreadKey:{bypassImmune:!0,classifierRouted:!0,waivableInBypass:!1}}" "$GEN_OTHER"
rc=$(run7); [ "$rc" = 1 ] && grep -qF '> registry spreadKey bypassImmune=1 classifierRouted=1 waivableInBypass=0' "$TMP/err"
ck $? "R5 a NON-empty spread of flat entries: its entries are members, a drift naming them, exit 1 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/c1" "$REG7" "$GEN_OTHER"; mk "$TMP/c2" "${REG7/restrictedMode:\{bypassImmune:!0/restrictedMode:\{bypassImmune:!1}" "$GEN_OTHER"
{ cat "$TMP/c1"; printf '\000'; cat "$TMP/c2"; } > "$TMP/v/9.0.1"; rm -f "$TMP/c1" "$TMP/c2"
rc=$(run7); [ "$rc" = 1 ] && grep -qF '> registry restrictedMode bypassImmune=0' "$TMP/err"
ck $? "R6 two bundle copies whose tables disagree: both print, a drift, exit 1 — the first copy is not trusted alone (rc=$rc)"
rm -f "$TMP/v/9.0.1" "$TMP/v/9.0.0"

# --- Check 7, flag-table readers (2026-10-27, CC 2.1.312). The reducer picks a reader by a ternary
# on minified names; a redefined reader, a changed helper and a swapped pick must each drift.
mk "$TMP/v/9.0.0" "$REG6" "$GEN_OTHER"
out=$(bash "$MON" --print "$TMP/v/9.0.0" 2>/dev/null); rc=$?
hF2=$(sed -n 's/^readers read \([0-9a-f]*\) function _0(_1){return _2(_1).some((_3)=>_4\[_3\]?.bypassImmune===!0)}$/\1/p' <<<"$out")
hGur=$(sed -n 's/^readers read \([0-9a-f]*\) .*!_4.waivableInBypass})}$/\1/p' <<<"$out")
[ "$rc" = 0 ] && [ -n "$hF2" ] && [ -n "$hGur" ] && grep -qx "readers selects $hGur $hF2" <<<"$out" \
  && grep -q '^readers call [0-9a-f]* function _0(_1){return\[\.\.\._1\.circuitBreaker' <<<"$out"
ck $? "K0 the synthetic build's readers, their category helper, and the reducer's pick (Gur, then F2) are in the snapshot (rc=$rc)"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER"; sed -i 's/Oe?Gur:F2/Oe?F2:Gur/' "$TMP/v/9.0.1"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -qF "> readers selects $hF2 $hGur" "$TMP/err" && ! grep -q '[<>] readers read' "$TMP/err"
ck $? "K1 the reducer's two readers SWAPPED, every declaration unchanged: a drift on the selection line alone, exit 1 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER"; sed -i 's/Oe?Gur:F2/Gur/' "$TMP/v/9.0.1"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -qF "> readers selects $hGur" "$TMP/err"
ck $? "K2 the reducer drops a reader from its pick: a drift, exit 1 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER"; sed -i 's/&&!s\.waivableInBypass})/\&\&s.waivableInBypass})/' "$TMP/v/9.0.1"
grep -qF '&&s.waivableInBypass})' "$TMP/v/9.0.1"; ck $? "K3 fixture: the second reader's negation is gone"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q '> readers read [0-9a-f]* .*&&_4.waivableInBypass})}' "$TMP/err"
ck $? "K3 a reader REDEFINED (its waivable test inverted), its name and the reducer unchanged: a drift, exit 1 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER"; sed -i 's/\.\.\.e\.also??\[\]\]/...(e.also??[]).slice(1)]/' "$TMP/v/9.0.1"
grep -qF '(e.also??[]).slice(1)' "$TMP/v/9.0.1"; ck $? "K4 fixture: the category helper drops the first extra category"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q '> readers call ' "$TMP/err"
ck $? "K4 the helper every reader calls changes, no reader declaration does: a drift, exit 1 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER"; sed -i 's/\bF2\b/Qz/g; s/\bGur\b/Hk7/g; s/\bd(e)/Wq(e)/g; s/function d(/function Wq(/' "$TMP/v/9.0.1"
grep -qF 'Oe?Hk7:Qz' "$TMP/v/9.0.1"; ck $? "K5 fixture: every reader and the helper renamed"
rc=$(run --no-cache); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "K5 a consistent minifier rename of the readers, the helper and the pick: no drift, exit 0 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER"; sed -i '1s/^/import{F2 as Zx}from".\/t.js";/' "$TMP/v/9.0.1"
rc=$(run --no-cache); [ "$rc" = 2 ] && grep -q 'imported under an alias' "$TMP/err"
ck $? "K6 a reader imported under an alias in the reducer's module: EMPTY, exit 2 — an aliased pick would drop out unseen (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER" '' '' '' '' ; printf '\000%s\n' 'function F2(e){return e?.bypassImmune===!1}' >> "$TMP/v/9.0.1"
[ "$(grep -c 'function F2(' "$TMP/v/9.0.1")" = 2 ]; ck $? "K7 fixture: a second module declares a different reader named F2"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -q '> readers read ' "$TMP/err"
ck $? "K7 a new reader in another module, sharing a reader's minified name: a drift (new reader line), exit 1 (rc=$rc)"
rm -f "$TMP/v/9.0.1"

# helper_build <path> <helper body with @P@ for the 2.1.300 predicate> — a build whose helper `het`
# has that body; everything else as mk. python, not ${x//}, so `&` in the predicate stays literal.
helper_build() {
  local h
  h=$(python3 -c 'import sys; print("function het(e,n,r,s){" + sys.argv[1].replace("@P@", sys.argv[2]) + "}")' "$2" "$HELPER_P")
  mk "$1" "$REG6" "$GEN_OTHER" '' '' '' "$h"
}
# S1 (operator, 2026-10-18): the predicate inline in the reducer (the <= 2.1.296 shape) is EMPTY,
# never a fingerprint of the whole reducer — check 2 already reads the reducer, and a re-inlined
# build must fail loud.
mk "$TMP/v/9.0.2" "$REG6" "$GEN_OTHER" '' '' '' INLINE
grep -qF "U=$INLINE_PRED;" "$TMP/v/9.0.2" && ! grep -qF 'function het(' "$TMP/v/9.0.2"
ck $? "T23 fixture: the INLINE build carries the predicate inside the reducer and no helper (the <= 2.1.296 shape)"
bash "$MON" --print "$TMP/v/9.0.2" > "$TMP/inl.txt" 2>"$TMP/err"; prc=$?
rc=$(run --no-cache)
[ "$prc" = 2 ] && [ ! -s "$TMP/inl.txt" ] && [ "$rc" = 2 ] && grep -q 'EMPTY EXTRACTION on 9.0.2 .*(check: bypass)' "$TMP/err" \
  && grep -q 'not bounded in 9\.0\.2 at offset [0-9]*: the predicate sits inline in the permission reducer' "$TMP/err"
ck $? "T23 the predicate inline in the reducer (S1): --print refuses and the check is EMPTY, exit 2, naming the inline shape (print rc=$prc, rc=$rc)"
rm -f "$TMP/v/9.0.2"
# The same helper renamed by the minifier, as 2.1.300 het -> 2.1.301 Ctt -> 2.1.302 Dnt did: the
# numbered unit reads the same.
mk "$TMP/v/9.0.2" "$REG6" "$GEN_OTHER" '' '' '' 'function Dnt(a,b,c,d){return(d==="bypassPermissions"||eN(d,c.isBypassPermissionsModeAvailable)&&b.forRemoteExecution!==!0)&&a.excludedFromModeBypassAllow?.()!==!0&&!tae(a.name)}'
sed -i 's/U=het(e,r,F,B);/U=Dnt(e,r,F,B);/' "$TMP/v/9.0.2"
grep -qF 'U=Dnt(e,r,F,B);' "$TMP/v/9.0.2"; ck $? "T23b fixture: the reducer calls the renamed helper"
rc=$(run --no-cache); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "T23b the helper and every name in it minifier-renamed (het -> Dnt, CL -> eN, Qse -> tae, e,n,r,s -> a,b,c,d): exit 0, silent (rc=$rc)"
rm -f "$TMP/v/9.0.2"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER"
sed -i 's/&&!Qse(e.name)}/\&\&!Qse(e.name)\&\&!W7(e.mcpInfo)}/' "$TMP/v/9.0.1"
rc=$(run --no-cache); [ "$rc" = 1 ] && grep -qF '> bypass function _0(_1,_2,_3,_4){' "$TMP/err" && grep -qF '&&!@1(_1.name)&&!@2(_1.mcpInfo)}' "$TMP/err"
ck $? "T24 a NEW term in the bypass helper: exit 1, diff names it (rc=$rc)"
rm -f "$TMP/v/9.0.1"

mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER"
sed -i 's/&&e.excludedFromModeBypassAllow?.()!==!0//' "$TMP/v/9.0.1"
rc=$(run --no-cache); [ "$rc" = 2 ] && grep -q 'EMPTY EXTRACTION on 9.0.1' "$TMP/err"
ck $? "T25 bypass predicate anchor gone: exit 2 EMPTY EXTRACTION, never a pass (rc=$rc)"
rm -f "$TMP/v/9.0.1" "$TMP/v/9.0.0"

# --- Check 6 callers (2026-10-30, CC 2.1.316). 2.1.316 split the bypass helper: the anchor lands in an
# inner helper (`x_r`) without the by-name exclusion, a wrapper (`JJe`) the reducer calls adds
# `&&!ome(e.name)` back, and a file-reference upload check calls the inner helper directly. Every
# declaration that references the helper is a `bypass caller` line (or `bypass caller reducer`), bound
# through the helper's module or an unaliased import of its unaliased export
# (scripts/lib/cb-bypass-callers.js). split_build <path> [helper] [wrapper] [trailing modules...]: the
# 2.1.316 shape, verbatim but for the abridged reducer; each trailing module is appended after a NUL.
SPLIT_HELPER='function x_r(e,n,r,s){return(n==="bypassPermissions"||YD(n,r)&&s!==!0)&&e.excludedFromModeBypassAllow?.()!==!0}'
SPLIT_WRAPPER='function JJe(e,n,r,s){return x_r(e,s,r.isBypassPermissionsModeAvailable,n.forRemoteExecution)&&!ome(e.name)}'
split_build() {
  local p=$1 h=${2:-$SPLIT_HELPER} w=${3-$SPLIT_WRAPPER} m
  shift 3 2>/dev/null || shift $#
  mk "$p" "$REG6" "$GEN_OTHER" '' '' '' "$h$w"
  sed -i 's/U=het(e,r,F,B);/U=JJe(e,r,F,B);/' "$p"
  for m in "$@"; do printf '\000// @bun\n%s\n' "$m" >> "$p"; done
}
crun() { CC_VERSIONS_DIR="$TMP/v" CC_CB_BASELINE="$1" CC_CB_CACHE_DIR="$TMP/cache" bash "$MON" --no-cache 2>"$TMP/err"; echo $?; }
rm -f "$TMP/v"/*
WRAP_LINE='bypass caller function _0(_1,_2,_3,_4){return _5(_1,_4,_3.isBypassPermissionsModeAvailable,_2.forRemoteExecution)&&!@1(_1.name)}'
mk "$TMP/v/9.0.0" "$REG6" "$GEN_OTHER"
bash "$MON" --print "$TMP/v/9.0.0" > "$TMP/c-old.txt" 2>/dev/null
grep -qx 'bypass caller reducer' "$TMP/c-old.txt"
ck $? "V0 the reducer calling the helper directly (<= 2.1.312 shape) prints 'bypass caller reducer', never the reducer whole"
split_build "$TMP/v/9.0.1"
grep -qF 'U=JJe(e,r,F,B);' "$TMP/v/9.0.1"; ck $? "V1 fixture: the reducer calls the wrapper"
rm -f "$TMP/v/9.0.0"
rc=$(crun "$TMP/c-old.txt"); [ "$rc" = 1 ] && grep -qF -- '< bypass caller reducer' "$TMP/err" && grep -qF -- "> $WRAP_LINE" "$TMP/err" \
  && grep -qF -- '> bypass function _0(_1,_2,_3,_4){return(_2==="bypassPermissions"||@0(_2,_3)&&_4!==!0)&&_1.excludedFromModeBypassAllow?.()!==!0}' "$TMP/err"
ck $? "V1 the 2.1.312 -> 2.1.316 split: exit 1, the diff shows the name test moving into the wrapper, not vanishing (rc=$rc)"
bash "$MON" --print "$TMP/v/9.0.1" > "$TMP/c-split.txt" 2>/dev/null
grep -qxF "$WRAP_LINE" "$TMP/c-split.txt" && ! grep -qx 'bypass caller reducer' "$TMP/c-split.txt"
ck $? "V1b the split baseline holds the wrapper as a caller line and no reducer line"
split_build "$TMP/v/9.0.1" "$SPLIT_HELPER" "${SPLIT_WRAPPER}function up(e,n,r){return!(x_r(e.tool,n,r,!1)&&e.tool.mcpInfo?.effectiveMaxPermission!==\"ask\")}"
rc=$(crun "$TMP/c-split.txt"); [ "$rc" = 1 ] && grep -qF -- '> bypass caller function _0(_1,_2,_3){return!(_4(_1.tool,_2,_3,!1)' "$TMP/err"
ck $? "V2 a NEW direct caller of the inner helper (skips the wrapper's name test): exit 1, the diff names it (rc=$rc)"
split_build "$TMP/v/9.0.1" "$SPLIT_HELPER" "${SPLIT_WRAPPER/&&!ome(e.name)/}"
rc=$(crun "$TMP/c-split.txt"); [ "$rc" = 1 ] && grep -qF -- "< $WRAP_LINE" "$TMP/err"
ck $? "V3 the name test dropped from the wrapper (helper line unchanged): exit 1 (rc=$rc)"
split_build "$TMP/v/9.0.1" "${SPLIT_HELPER%\}}&&!ome(e.name)}" "${SPLIT_WRAPPER/&&!ome(e.name)/}"
rc=$(crun "$TMP/c-split.txt"); [ "$rc" = 1 ] && grep -qF -- '!==!0&&!@1(_1.name)}' "$TMP/err" && grep -qF -- "< $WRAP_LINE" "$TMP/err"
ck $? "V4 the name test moved back from the wrapper into the helper: exit 1, both lines in the diff (rc=$rc)"
split_build "$TMP/v/9.0.1" 'function Q9a(a,b,c,d){return(b==="bypassPermissions"||Z1(b,c)&&d!==!0)&&a.excludedFromModeBypassAllow?.()!==!0}' \
  'function W2b(a,b,c,d){return Q9a(a,d,c.isBypassPermissionsModeAvailable,b.forRemoteExecution)&&!K7(a.name)}'
sed -i 's/U=JJe(e,r,F,B);/U=W2b(e,r,F,B);/' "$TMP/v/9.0.1"
rc=$(crun "$TMP/c-split.txt"); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "V5 helper, wrapper and every name in them minifier-renamed: exit 0, silent (rc=$rc)"
# Across modules, as on the real build: the helper exported from its module, the wrapper importing it.
# The reducer's module imports the wrapper it calls and the wrapper's module exports it, as a real bundle
# does (check 10 resolves every call the reducer makes, and a call to an unbound name is EMPTY there).
split_build "$TMP/v/9.0.1" "${SPLIT_HELPER}export{Pz,x_r,Qa,ome};" '' "import{Fo,x_r,ome}from\"/\$bunfs/root/chunk-a.js\";${SPLIT_WRAPPER}export{JJe};"
sed -i '1s|^|import{JJe}from"/$bunfs/root/chunk-b.js";|' "$TMP/v/9.0.1"
rc=$(crun "$TMP/c-split.txt"); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "V6 the wrapper in another module, importing the helper unaliased: the same lines, exit 0 (rc=$rc)"
split_build "$TMP/v/9.0.1" "${SPLIT_HELPER}export{x_r};" '' "import{x_r as q}from\"/\$bunfs/root/chunk-a.js\";${SPLIT_WRAPPER//x_r(/q(}"
rc=$(crun "$TMP/c-split.txt"); [ "$rc" = 2 ] && grep -q 'callers not read in 9.0.1: .*imports x_r under an alias' "$TMP/err"
ck $? "V7 the helper imported under an alias: exit 2 EMPTY, never a guess (rc=$rc)"
split_build "$TMP/v/9.0.1" "$SPLIT_HELPER" "$SPLIT_WRAPPER" 'var x_r=p(()=>1);function other(e){return x_r(e)}'
rc=$(crun "$TMP/c-split.txt"); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "V8 another module's own binding of the same name (2.1.310's var nnt shape), not imported: not read, exit 0 (rc=$rc)"
split_build "$TMP/v/9.0.1" "${SPLIT_HELPER}export{x_r};" '' "import{x_r}from\"/\$bunfs/root/chunk-b.js\";${SPLIT_WRAPPER}" 'function x_r(e){return e}export{x_r};'
rc=$(crun "$TMP/c-split.txt"); [ "$rc" = 2 ] && grep -q 'exported by another module too' "$TMP/err"
ck $? "V9 a second module exporting the same name: the import is ambiguous, exit 2 EMPTY (rc=$rc)"
split_build "$TMP/v/9.0.1" "$SPLIT_HELPER" 'function JJe(e,n,r,s){return!ome(e.name)}'
rc=$(crun "$TMP/c-split.txt"); [ "$rc" = 1 ] && grep -qxF -- '    > bypass caller none' "$TMP/err" && grep -qF -- "< $WRAP_LINE" "$TMP/err"
ck $? "V10 a helper nothing references (the reducer no longer reaches it): 'bypass caller none', exit 1 (rc=$rc)"
# V11-V12 (2026-11-15, CC 2.1.325): a CALLER is not held to the helper's 500 tokens. 2.1.325's
# read-permission check calls the inner helper directly and spans 853 tokens; the caller bound is 4000
# (2000 until 2026-12-02, when 2.1.334's Chrome tool wrapper reached 2041).
big_caller() {  # big_caller <n statements>: a direct caller of the helper, about 4n tokens long
  printf 'function rd(e,n,r){%sif(x_r(e,n,r,!1))return 1;return 0}' "$(for k in $(seq 1 "$1"); do printf 'e.a%d();' "$k"; done)"
}
split_build "$TMP/v/9.0.1" "$SPLIT_HELPER" "${SPLIT_WRAPPER}$(big_caller 200)"
rc=$(crun "$TMP/c-split.txt"); [ "$rc" = 1 ] && grep -qF -- '> bypass caller function _0(_1,_2,_3){_1.a1();' "$TMP/err" && grep -qF -- 'if(_4(_1,_2,_3,!1))return 1;return 0}' "$TMP/err"
ck $? "V11 a direct caller over 500 tokens (about 800) prints whole, a drift naming it, never EMPTY (rc=$rc)"
split_build "$TMP/v/9.0.1" "$SPLIT_HELPER" "${SPLIT_WRAPPER}$(big_caller 1020)"
rc=$(crun "$TMP/c-split.txt"); [ "$rc" = 2 ] && grep -q "the caller's function declaration spans [0-9]* tokens, over the 4000 a bypass helper caller may take" "$TMP/err"
ck $? "V12 a caller over 4000 tokens: exit 2 EMPTY, named as a caller (rc=$rc)"
rm -f "$TMP/v"/*

# --- Check 6 callees (2026-11-25; brief 2026-10-18-cc-circuit-breakers-bypass-helper-callees-numbered-
# not-followed). Numbered, a call to an outside function was a number: the helper calling CL and the
# helper calling a different, existing ALT both printed `_5(…)`. Every call the helper makes, and every
# call a caller makes in the expression that consumes the helper's answer, is now followed to its one
# declaration and printed `bypass callee @k <declaration>`, the call written `@k`. The monitor before
# this change exits 0 on X1 (negative control: reports/2026-11-25-cc-circuit-breakers-bypass-callees-evidence/).
xrun() {  # xrun <baseline build> <changed build>: --print the first, check the second against it
  rm -f "$TMP/v"/*; mv "$1" "$TMP/v/9.0.0"
  bash "$MON" --print "$TMP/v/9.0.0" > "$TMP/x-base.txt" 2>"$TMP/err" || { echo "print-failed"; return; }
  rm -f "$TMP/v/9.0.0"; mv "$2" "$TMP/v/9.0.1"
  CC_VERSIONS_DIR="$TMP/v" CC_CB_BASELINE="$TMP/x-base.txt" CC_CB_CACHE_DIR="$TMP/cache" bash "$MON" --no-cache 2>"$TMP/err"; echo $?
}
SWAP_CALLEES='function CL(){return!1}function ALT(){return!0}function Qse(e){return e==="Chrome"}'
BYPASS_CALLEES=$SWAP_CALLEES helper_build "$TMP/x0" 'return @P@'
BYPASS_CALLEES=$SWAP_CALLEES helper_build "$TMP/x1" "return ${HELPER_P/CL(s,/ALT(s,}"
grep -qF 'ALT(s,r.isBypassPermissionsModeAvailable)' "$TMP/x1" && grep -qF 'function CL(){return!1}function ALT(){return!0}' "$TMP/x1"
ck $? "X1 fixture: both builds define CL and ALT; the changed helper calls ALT(s,r.isBypassPermissionsModeAvailable)"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 1 ] && grep -qF -- '< bypass callee @0 function _0(){return!1}' "$TMP/err" && grep -qF -- '> bypass callee @0 function _0(){return!0}' "$TMP/err"
ck $? "X1 the helper's call retargeted from CL to an existing ALT (the helper's answer false -> true): exit 1, the diff names the callee (rc=$rc)"
helper_build "$TMP/x0" 'return @P@'
BYPASS_CALLEES=${BYPASS_CALLEES_NOW/n===!0&&e===\"auto\"/n===!0} helper_build "$TMP/x1" 'return @P@'
grep -qF 'function CL(e,n){return n===!0}' "$TMP/x1"; ck $? "X2 fixture: the mode test CL drops its \"auto\" test, the helper unchanged"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 1 ] && grep -qF -- '> bypass callee @0 function _0(_1,_2){return _2===!0}' "$TMP/err" && ! grep -q '> bypass function' "$TMP/err"
ck $? "X2 the body of a function the helper calls changes, the helper's own line does not: exit 1 (rc=$rc)"
split_build "$TMP/x0"
split_build "$TMP/x1" "$SPLIT_HELPER" "${SPLIT_WRAPPER/!ome(/!W7(}"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 1 ] && grep -qF -- '< bypass callee @1 function _0(_1){return _1==="Chrome"}' "$TMP/err" && grep -qF -- '> bypass callee @1 function _0(_1){return _1?.serverName==="x"}' "$TMP/err"
ck $? "X3 the wrapper's name test retargeted to another existing function (ome -> W7), its line unchanged: exit 1 (rc=$rc)"
READ_CALLER='function rd(e,n,r){let H=g(e);if(H&&!(x_r(e,n,r,!1)&&R.some((k)=>Ia(k,e))))return H;return null}'
split_build "$TMP/x0" "$SPLIT_HELPER" "${SPLIT_WRAPPER}${READ_CALLER}function Ia(e,n){return e===n.name}function g(e){return e.x}"
split_build "$TMP/x1" "$SPLIT_HELPER" "${SPLIT_WRAPPER}${READ_CALLER}function Ia(e,n){return e!==n.name}function g(e){return e.x}"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 1 ] && grep -qF -- '> bypass callee @2 function _0(_1,_2){return _1!==_2.name}' "$TMP/err" \
  && grep -qF -- 'if(_4&&!(_6(_1,_2,_3,!1)&&_7.some((_8)=>@2(_8,_1))))return _4' "$TMP/x-base.txt"
ck $? "X4 a caller's read-check shape: the rule matcher in the expression that consumes the helper (Ia) is followed, and its changed body drifts (rc=$rc)"
grep -qF -- 'let _4=_5(_1);' "$TMP/x-base.txt"; ck $? "X4b a call outside that expression (the caller's g) stays numbered, not followed"
split_build "$TMP/x0"
split_build "$TMP/x1" "$SPLIT_HELPER" "${SPLIT_WRAPPER}function YD(e){return e}"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 2 ] && grep -q 'bypass helper callers not read in 9.0.1: YD is declared 2 times' "$TMP/err"
ck $? "X5 a callee declared twice in its module: exit 2 EMPTY, named — never a guess (rc=$rc)"
split_build "$TMP/x0"
split_build "$TMP/x1" "$SPLIT_HELPER" "${SPLIT_WRAPPER/!ome(/!Nope(}"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 2 ] && grep -q 'Nope is neither declared as a function at module top level nor imported' "$TMP/err"
ck $? "X6 a callee declared nowhere and imported nowhere: exit 2 EMPTY, named (rc=$rc)"
# Bundle copies: 2.1.327 and 2.1.329 export one caller's callee from two copies whose modules differ
# elsewhere. Copies that print the same declaration resolve; copies that print differently are EMPTY.
CROSS_A="${SPLIT_HELPER}export{Pz,x_r,Qa,ome};"; CROSS_W="import{Fo,x_r,ome}from\"/\$bunfs/root/chunk-a.js\";${SPLIT_WRAPPER}export{JJe};"
split_build "$TMP/x0" "$CROSS_A" '' "$CROSS_W"; sed -i '1s|^|import{JJe}from"/$bunfs/root/chunk-b.js";|' "$TMP/x0"
split_build "$TMP/x1" "$CROSS_A" '' "$CROSS_W" 'var other=1;function ome(e){return e==="Chrome"}export{ome};'; sed -i '1s|^|import{JJe}from"/$bunfs/root/chunk-b.js";|' "$TMP/x1"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "X7 a callee imported from two module copies that print it the same: resolves, the same lines, exit 0 (rc=$rc)"
split_build "$TMP/x0" "$CROSS_A" '' "$CROSS_W"; sed -i '1s|^|import{JJe}from"/$bunfs/root/chunk-b.js";|' "$TMP/x0"
split_build "$TMP/x1" "$CROSS_A" '' "$CROSS_W" 'function ome(e){return e!=="Chrome"}export{ome};'; sed -i '1s|^|import{JJe}from"/$bunfs/root/chunk-b.js";|' "$TMP/x1"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 2 ] && grep -q 'ome is imported, and 2 modules declare and export it unaliased, printing differently' "$TMP/err"
ck $? "X8 a callee imported while two modules export it with different bodies: exit 2 EMPTY, never a guess (rc=$rc)"
# Scope (close review round 1, 2026-11-25): a declaration counts only at module top level. The only CL
# nested inside an unrelated function binds nothing at the helper's call (Node: ReferenceError), so the
# helper's callee is EMPTY, never the nested one; a helper nested in a function that declares its own CL
# beside a module-level CL is EMPTY too (scope is not modelled).
helper_build "$TMP/x0" 'return @P@'
BYPASS_CALLEES='function outside(){function CL(){return!1}return CL}function Qse(e){return e==="Chrome"}' helper_build "$TMP/x1" 'return @P@'
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 2 ] && grep -q 'CL is neither declared as a function at module top level nor imported' "$TMP/err"
ck $? "X9 the helper's callee declared only inside an unrelated function: exit 2 EMPTY, never the nested declaration (rc=$rc)"
helper_build "$TMP/x0" 'return @P@'
helper_build "$TMP/x1" 'return @P@'
python3 - "$TMP/x1" <<'PY'
import sys; p = sys.argv[1]; s = open(p).read()
h = s[s.index('function het('):]; h = h[:h.index('}') + 1]
s = s.replace(h, 'function outer(){function CL(){return!0}' + h + 'return het}', 1)
open(p, 'w').write(s)
PY
grep -qF 'function outer(){function CL(){return!0}function het(' "$TMP/x1"; ck $? "X10 fixture: the helper nested in a function that declares its own CL"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 2 ] && grep -q 'CL may be bound by a scope enclosing the declaration that calls it' "$TMP/err"
ck $? "X10 a nested helper whose enclosing function declares a same-named CL: exit 2 EMPTY, scope not modelled (rc=$rc)"
rm -f "$TMP/v"/* "$TMP"/x0 "$TMP"/x1

# --- Check 6 SECOND LEVEL (2026-11-25, CC 2.1.332). A callee a caller calls NEGATED (`!X(`) in the
# expression that consumes the helper's answer is a condition that takes the call OUT of bypass (the
# wrapper's `&&!ome(e.name)`), so its own calls are followed one more level. 2.1.332 moved the WebFetch /
# WebSearch test's disjunction into `aJi()`, below the callee line, where widening it read clean. Other
# callees' calls stay numbered (operator ruling: reports/2026-11-25-presteer-cc-2-1-332-circuit-breakers-evidence/).
# The monitor before this change exits 0 on Y1 and P1-P3 (negative control, same folder).
OME_NOW='function ome(e){return e==="Chrome"}'
Y_OME0='function ome(e){return e==="Chrome"||pj()}function pj(){return!1}'
Y_OME1='function ome(e){return e==="Chrome"||pj()}function pj(){return!0}'
Y_OMER='function ome(e){return e==="Chrome"||qk()}function qk(){return!1}'
BYPASS_CALLEES="${BYPASS_CALLEES_NOW/"$OME_NOW"/"$Y_OME0"}" split_build "$TMP/x0"
BYPASS_CALLEES="${BYPASS_CALLEES_NOW/"$OME_NOW"/"$Y_OME1"}" split_build "$TMP/x1"
grep -qF "$Y_OME0" "$TMP/x0" && grep -qF "$Y_OME1" "$TMP/x1"; ck $? "Y1 fixture: the wrapper's negated name test ome calls pj, whose answer flips"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 1 ] && grep -qF -- '< bypass callee @2 function _0(){return!1}' "$TMP/err" && grep -qF -- '> bypass callee @2 function _0(){return!0}' "$TMP/err" \
  && grep -qF -- 'bypass callee @1 function _0(_1){return _1==="Chrome"||@2()}' "$TMP/x-base.txt"
ck $? "Y1 a change one level below the wrapper's negated name test (pj flips): exit 1, the diff names the level-2 callee (rc=$rc)"
BYPASS_CALLEES="${BYPASS_CALLEES_NOW/"$OME_NOW"/"$Y_OME0"}" split_build "$TMP/x0"
BYPASS_CALLEES="${BYPASS_CALLEES_NOW/"$OME_NOW"/"$Y_OMER"}" split_build "$TMP/x1"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "Y2 the level-2 callee consistently renamed (pj -> qk): exit 0, silent (rc=$rc)"
YD_NOW='function YD(e,n){return n===!0&&e==="auto"}'
Y_YD0='function YD(e,n){return n===!0&&e==="auto"&&pj()}function pj(){return!1}'
Y_YD1='function YD(e,n){return n===!0&&e==="auto"&&pj()}function pj(){return!0}'
BYPASS_CALLEES="${BYPASS_CALLEES_NOW/"$YD_NOW"/"$Y_YD0"}" split_build "$TMP/x0"
BYPASS_CALLEES="${BYPASS_CALLEES_NOW/"$YD_NOW"/"$Y_YD1"}" split_build "$TMP/x1"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 0 ] && grep -qF -- 'bypass callee @0 function _0(_1,_2){return _2===!0&&_1==="auto"&&_3()}' "$TMP/x-base.txt"
ck $? "Y3 a callee NOT called negated (the helper's mode test YD) keeps its calls numbered: its pj flipping reads clean, the chosen scope (rc=$rc)"

# --- Check 1 PRODUCERS (2026-11-25, CC 2.1.332). 2.1.332 registered `claudeChatsRead` (bypass-immune)
# with no code raising it; its registry line cannot move when a producer arrives. `producers <key>
# raised=<n>` (+ ` named=<m>` for an unraised key) makes that arrival, and any new raising site, a drift.
REG_Z="$REG6,zKey:{bypassImmune:!0,classifierRouted:!1}"
ZRAISE='function zp(){return{behavior:"ask",decisionReason:{type:"safetyCheck",circuitBreaker:"zKey"}}}'
mk "$TMP/x0" "$REG_Z" "$GEN_OTHER"
mk "$TMP/x1" "$REG_Z" "$GEN_OTHER"; printf '%s\n' "$ZRAISE" >> "$TMP/x1"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 1 ] && grep -qF -- '< producers zKey raised=0 named=0' "$TMP/err" && grep -qF -- '> producers zKey raised=1' "$TMP/err" \
  && [ "$(grep -c '^producers ' "$TMP/x-base.txt")" = 7 ]
ck $? "P1 a first producer for a registered, unraised bypass-immune key: exit 1, its producers line moves; one line per key (rc=$rc)"
mk "$TMP/x0" "$REG_Z" "$GEN_OTHER"
mk "$TMP/x1" "$REG_Z" "$GEN_OTHER"; printf '%s\n' 'var zq="zKey";function zp(){return{behavior:"ask",decisionReason:{type:"safetyCheck",circuitBreaker:zq}}}' >> "$TMP/x1"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 1 ] && grep -qF -- '> producers zKey raised=0 named=1' "$TMP/err"
ck $? "P2 a producer that keeps the key in a constant first: exit 1, the unraised key's named count moves (rc=$rc)"
mk "$TMP/x0" "$REG_Z" "$GEN_OTHER"; printf '%s\n' "$ZRAISE" >> "$TMP/x0"
mk "$TMP/x1" "$REG_Z" "$GEN_OTHER"; printf '%s\n' "$ZRAISE" "${ZRAISE/zp/zr}" >> "$TMP/x1"
rc=$(xrun "$TMP/x0" "$TMP/x1"); [ "$rc" = 1 ] && grep -qF -- '< producers zKey raised=1' "$TMP/err" && grep -qF -- '> producers zKey raised=2' "$TMP/err"
ck $? "P3 a second raising site for an already-raised key: exit 1 (rc=$rc)"
rm -f "$TMP/v"/* "$TMP"/x0 "$TMP"/x1

# --- Check 8, the reducer gate (2026-11-18, CC 2.1.327). 2.1.325's reducer allowed under bypass when
# `Ne=<wrapper>(e,r,xe,Fe)` held; 2.1.327 made it `Ge=ke&&<wrapper>(e,o,xe,Ie)`, with `ke` set only after
# the tool's own checkPermissions returns. guard_build <path> [sed expression...]: mk's reducer in that
# shape (`ke` declared false beside the check's result, set true after the call, ANDed into the gate),
# then each sed expression.
guard_build() {
  local p=$1 e; shift
  mk "$p" "$REG6" "$GEN_OTHER"
  sed -i -e 's/message:ql(e\.name)};try{let me=/message:ql(e.name)},ke=!1;try{let me=/' \
    -e 's/v=await e\.checkPermissions(me,r)}catch(me){}/v=await e.checkPermissions(me,r);ke=!0}catch(me){}/' \
    -e 's/U=het(e,r,F,B);/U=ke\&\&het(e,r,F,B);/' "$p"
  for e in "$@"; do sed -i -e "$e" "$p"; done
}
grep -qx 'gate if(_0)' "$BASE" && grep -qxF 'gate set let _1=_2(_3),_4=_5(_6,_1),_0=_7(_6,_3,_1,_4);' "$BASE" && grep -qx 'readdeny absent' "$BASE"
ck $? "G0 the unguarded synthetic build (2.1.325 shape): one gate binding, no guard, and no read-deny message (readdeny absent)"
rm -f "$TMP/v"/*
guard_build "$TMP/v/9.0.0"
grep -qF ',ke=!1;try{let me=' "$TMP/v/9.0.0" && grep -qF 'checkPermissions(me,r);ke=!0}catch(me){}' "$TMP/v/9.0.0" && grep -qF 'U=ke&&het(e,r,F,B);' "$TMP/v/9.0.0"
ck $? "G0 fixture: the guarded gate, its false declaration and its setter after checkPermissions are in the build"
bash "$MON" --print "$TMP/v/9.0.0" > "$TMP/g-base.txt" 2>"$TMP/err"; rc=$?
# One numbering across a window's lines: the gate U is _0 (the if), v _1, ke _4.
G_DECL='gate set let _1={behavior:"passthrough",message:_2(_3.name)},_4=!1;'
G_TRY='gate set try{let _5=_3.inputSchema.parse(_6);_1=await _3.checkPermissions(_5,_7);_4=!0}catch(_5){}'
G_BIND='gate set let _8=_9(_7),_10=_11(_3,_8),_0=_4&&_12(_3,_7,_8,_10);'
[ "$rc" = 0 ] && [ "$(grep '^gate ' "$TMP/g-base.txt")" = "$(printf '%s\n' 'gate if(_0)' "$G_DECL" "$G_TRY" "$G_BIND")" ]
ck $? "G0 the guarded build's snapshot: the allow's if(, the guard's declaration, its setter's try statement and the gate binding (rc=$rc)"
rm -f "$TMP/v/9.0.0"
guard_build "$TMP/v/9.0.1" 's/,ke=!1;try{/,Qz=!1;try{/' 's/;ke=!0}catch/;Qz=!0}catch/' 's/,U=ke&&het(e,r,F,B);/,Yb=Qz\&\&het(e,r,F,B);/' 's/if(U)return{behavior:"allow"/if(Yb)return{behavior:"allow"/'
! grep -q 'ke=\|U=' "$TMP/v/9.0.1" && grep -qF 'Yb=Qz&&het(' "$TMP/v/9.0.1" && grep -qF 'if(Yb)return{behavior:"allow"' "$TMP/v/9.0.1"
ck $? "G1 fixture: the gate and its guard renamed everywhere (U -> Yb, ke -> Qz)"
rc=$(crun "$TMP/g-base.txt"); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "G1 a consistent minifier rename of the gate, the guard and both its setters: exit 0, silent (rc=$rc)"
guard_build "$TMP/v/9.0.1" 's/U=ke&&het(/U=het(/'
rc=$(crun "$TMP/g-base.txt"); [ "$rc" = 1 ] && grep -qxF -- "    < $G_DECL" "$TMP/err" && grep -qxF -- "    < $G_TRY" "$TMP/err" && grep -qxF -- "    < $G_BIND" "$TMP/err" \
  && grep -qxF -- '    > gate set let _1=_2(_3),_4=_5(_6,_1),_0=_7(_6,_3,_1,_4);' "$TMP/err"
ck $? "G2 the guard REMOVED from the gate (2.1.327 -> 2.1.325 shape): exit 1, the diff drops the guard's statements and its && (rc=$rc)"
guard_build "$TMP/v/9.0.1" 's/;ke=!0}catch(me){}/;ke=!0}catch(me){ke=!0}/'
rc=$(crun "$TMP/g-base.txt"); [ "$rc" = 1 ] && grep -qxF -- "    > ${G_TRY%\}}_4=!0}" "$TMP/err"
ck $? "G3 the guard ALSO set in the catch (a throwing check allowed again): exit 1, the setter statement drifts (rc=$rc)"
guard_build "$TMP/v/9.0.1" 's/try{let me=e\.inputSchema\.parse(n);v=await e\.checkPermissions(me,r);ke=!0}/try{ke=!0;let me=e.inputSchema.parse(n);v=await e.checkPermissions(me,r)}/'
grep -qF 'try{ke=!0;let me=' "$TMP/v/9.0.1"; ck $? "G4 fixture: the setter moved ahead of checkPermissions inside the try"
rc=$(crun "$TMP/g-base.txt"); [ "$rc" = 1 ] && grep -qxF -- '    > gate set try{_4=!0;let _5=_3.inputSchema.parse(_6);_1=await _3.checkPermissions(_5,_7)}catch(_5){}' "$TMP/err"
ck $? "G4 the setter MOVED ahead of checkPermissions (the same assignment, set before the call can throw): exit 1 (rc=$rc)"
guard_build "$TMP/v/9.0.1" 's/;ke=!0}catch/;ke=v?.behavior!=="ask"}catch/'
rc=$(crun "$TMP/g-base.txt"); [ "$rc" = 1 ] && grep -qxF -- "    > ${G_TRY/_4=!0\}/_4=_1?.behavior!==\"ask\"\}}" "$TMP/err"
ck $? "G5 the setter's value CHANGED (ke=!0 -> ke=v?.behavior!==\"ask\"): exit 1 (rc=$rc)"
guard_build "$TMP/v/9.0.1" 's/if(U)return{behavior:"allow"/return{behavior:"allow"/'
rc=$(crun "$TMP/g-base.txt"); [ "$rc" = 2 ] && grep -q 'reducer gate not read in 9.0.1: .*not the body of an if(' "$TMP/err" && grep -q '(check: gate)' "$TMP/err"
ck $? "G6 the bypass allow under no if(: exit 2 EMPTY, named — never a pass (rc=$rc)"
rm -f "$TMP/v"/*

# --- Check 10, the reducer helpers (2026-11-21, CC 2.1.329/2.1.330). 2.1.329 moved five early-return
# asks out of the reducer into helpers, so check 2 lost their literals. hbuild <path> [sed expression...]:
# mk's default build (HELPERS_NOW), then each sed expression.
hbuild() { local p=$1 e; shift; mk "$p" "$REG6" "$GEN_OTHER"; for e in "$@"; do sed -i -E -e "$e" "$p"; done; }
rm -f "$TMP/v"/*
hbuild "$TMP/v/9.0.0"
bash "$MON" --print "$TMP/v/9.0.0" > "$TMP/h-base.txt" 2>"$TMP/err"; rc=$?
H_ORG='helper @3 function _0(_1,_2){if(_2?.behavior==="ask"&&_2.orgLimit!==void 0)return _2;return null}'
[ "$rc" = 0 ] && grep -qxF 'helper post @1 @2 @2 @3 @4 @5 @6 @7 @8 @9 @10' "$TMP/h-base.txt" && grep -qxF "$H_ORG" "$TMP/h-base.txt" \
  && grep -qxF 'helper @5 function _0(_1,_2){return @11(_1,_2)}' "$TMP/h-base.txt" && grep -q '^helper pre .*let _6=@0(_2);if(_6)return _6;' "$TMP/h-base.txt" \
  && [ "$(grep -c '^helper @' "$TMP/h-base.txt")" = 12 ]
ck $? "H0 the synthetic snapshot: the pre-check text with its early return linked, every post call site in order, 12 functions, the decision wrapper linked one level down (rc=$rc)"
grep -qF 'helper @2 function _0(_1){let _2=0;for(let _3 _4/^[ \t]*/.exec(_1)[0])_2++;' "$TMP/h-base.txt"
ck $? "H0 a regex right after a for-of binding lexes as a regex (the 2.1.330 shape that left a module unlexable)"
rm -f "$TMP/v/9.0.0"
hbuild "$TMP/v/9.0.1" 's/function Gl\(e,n\)\{if/function Gl(e,n){if(n?.behavior==="allow")return{behavior:"ask",message:"limit"};if/'
rc=$(crun "$TMP/h-base.txt"); [ "$rc" = 1 ] && grep -qxF -- "    < $H_ORG" "$TMP/err" && grep -qF '    > helper @3 function _0(_1,_2){if(_2?.behavior==="allow")return{behavior:"ask",message:"limit"};' "$TMP/err" \
  && ! grep -q '^    [<>] reducer ' "$TMP/err"
ck $? "H1 a NEW ask inside the org-limit helper (2.1.329 gLo's position): exit 1, the helper line drifts, check 2 does not (rc=$rc)"
hbuild "$TMP/v/9.0.1" 's/let ae=Gl\(e,v\);if\(ae\)return ae;//'
rc=$(crun "$TMP/h-base.txt"); [ "$rc" = 1 ] && grep -qxF -- '    < helper post @1 @2 @2 @3 @4 @5 @6 @7 @8 @9 @10' "$TMP/err" && ! grep -q '^    [<>] reducer ' "$TMP/err"
ck $? "H2 the reducer STOPS calling a helper: exit 1, the call-site sequence drifts while check 2 is unchanged (rc=$rc)"
hbuild "$TMP/v/9.0.1" 's/\bGl\b/Qg/g' 's/\bGm\b/Qm/g' 's/\bWj\b/Qw/g' 's/\bVq\b/Qv/g' 's/\bPz\b/Qp/g' 's/\bI6\b/Q6/g' 's/\bql\b/Ql/g'
! grep -qE '\b(Gl|Gm|Wj|Vq|Pz|I6|ql)\(' "$TMP/v/9.0.1"; ck $? "H3 fixture: seven helpers renamed everywhere"
rc=$(crun "$TMP/h-base.txt"); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "H3 a consistent minifier rename of the helpers, their callers and a level-2 callee: exit 0, silent (rc=$rc)"
hbuild "$TMP/v/9.0.1" 's/function I6\(e\)\{return"none"\}/function I6(e){return e==="PermissionRequest"?"some":"none"}/'
rc=$(crun "$TMP/h-base.txt"); [ "$rc" = 1 ] && grep -qxF -- '    < helper @9 function _0(_1){return"none"}' "$TMP/err"
ck $? "H4 the body of a function only a CONDITION uses changes: exit 1 (rc=$rc)"
hbuild "$TMP/v/9.0.1" 's/let ag=Gm\(e,v\);if\(ag\)return ag;//'
rc=$(crun "$TMP/h-base.txt"); [ "$rc" = 1 ] && grep -qxF -- '    < helper post @1 @2 @2 @3 @4 @5 @6 @7 @8 @9 @10' "$TMP/err"
ck $? "H5 one of two calls to byte-identical helpers removed: exit 1, the call-site sequence drifts (rc=$rc)"
hbuild "$TMP/v/9.0.1" 's/let af=Wj\(e,v\)/let af=W2(e,v)/'
rc=$(crun "$TMP/h-base.txt"); [ "$rc" = 1 ] && grep -qxF -- '    < helper @11 function _0(_1,_2){return _2?.behavior==="ask"&&_2.sandboxOverride?_2:null}' "$TMP/err" \
  && ! grep -qF -- '    < helper @5 function _0(_1,_2){return @11(_1,_2)}' "$TMP/err"
ck $? "H6 a call RETARGETED to another existing wrapper of identical text whose callee differs: exit 1, the linked level-2 body drifts (rc=$rc)"
hbuild "$TMP/v/9.0.1" 's/let k0=Pz\(e\);/let Ot=Unres(e),k0=Pz(e);/' 's/catch\(me\)\{\}if\(v\?\.behavior==="deny"\)return v;let x=tE/catch(me){let Ot=Gl(e,v);if(Ot)v=Ot}if(v?.behavior==="deny")return v;let x=tE/'
grep -qF 'let Ot=Unres(e),k0=Pz(e);' "$TMP/v/9.0.1" && grep -qF 'catch(me){let Ot=Gl(e,v);if(Ot)v=Ot}' "$TMP/v/9.0.1"
ck $? "H7 fixture: one name bound before the tool check (to an undeclared function) and again in the catch after it"
rc=$(crun "$TMP/h-base.txt"); [ "$rc" = 1 ] && ! grep -q 'not read' "$TMP/err"
ck $? "H7 the two spans are read apart: the later binding does not pull the undeclared earlier one in (exit 1 drift, never EMPTY; rc=$rc)"
hbuild "$TMP/v/9.0.1" 's/function Pz\(e\)\{return e\.preDecision\?\?null\}/function Pz(e){return e.isMcp?{behavior:"ask"}:e.preDecision??null}/'
rc=$(crun "$TMP/h-base.txt"); [ "$rc" = 1 ] && grep -qxF -- '    < helper @0 function _0(_1){return _1.preDecision??null}' "$TMP/err"
ck $? "H8 a new ask in a function the pre-check part returns: exit 1 (rc=$rc)"
hbuild "$TMP/v/9.0.1" 's/let k0=Pz\(e\);if\(k0\)return k0;/let k0=Pz(e);if(k0)return k0;if(e.isMcp)return{behavior:"ask"};/'
rc=$(crun "$TMP/h-base.txt"); [ "$rc" = 1 ] && grep -q '^    > helper pre .*return{behavior:"ask"};' "$TMP/err"
ck $? "H9 a new inline early return in the pre-check part: exit 1, the pre-check text drifts (rc=$rc)"
hbuild "$TMP/v/9.0.1" 's/function Gm\(e,n\)/function Gm(e,n){return null}function Gm(e,n)/'
rc=$(crun "$TMP/h-base.txt"); [ "$rc" = 2 ] && grep -q 'reducer helpers not read in 9.0.1: .*Gm is declared 2 times' "$TMP/err" && grep -q '(check: helper)' "$TMP/err"
ck $? "H10 a followed function declared twice: exit 2 EMPTY, named — never a guess (rc=$rc)"
hbuild "$TMP/v/9.0.1" 's/let af=Wj\(e,v\);/let af=Wj(e,v),az=Nope(e);/'
rc=$(crun "$TMP/h-base.txt"); [ "$rc" = 2 ] && grep -q 'Nope is neither declared as a function nor imported' "$TMP/err"
ck $? "H11 a call to a function declared nowhere and imported nowhere: exit 2 EMPTY (rc=$rc)"
# Imported helpers (2026-11-30, CC 2.1.333): the reducer imports `hm`, a stub two module copies declare
# and export unaliased. himport <path> <Gl body for module 1> <Gl body for module 2>: hbuild with Gl
# moved out of the reducer's module into two exporting modules, the reducer's module importing it.
GL_DECL='function Gl(e,n){if(n?.behavior==="ask"&&n.orgLimit!==void 0)return n;return null}'
himport() {
  local p=$1 a=$2 b=$3
  HELPERS=${HELPERS_NOW/"$GL_DECL"/} hbuild "$p"
  sed -i '1s|^|import{Gl}from"/$bunfs/root/chunk-g.js";|' "$p"
  printf '\000// @bun\n%s\n' "${a}export{Gl};" "var other=1;${b}export{Gl};" >> "$p"
}
himport "$TMP/v/9.0.1" "$GL_DECL" "$GL_DECL"
[ "$(grep -acF 'function Gl(' "$TMP/v/9.0.1")" = 2 ] && [ "$(grep -acF "${GL_DECL}export{Gl};" "$TMP/v/9.0.1")" = 2 ] && grep -qF 'import{Gl}from' "$TMP/v/9.0.1"
ck $? "H12 fixture: Gl declared in no reducer module, imported, and exported by two modules that declare it the same"
rc=$(crun "$TMP/h-base.txt"); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "H12 a helper imported from two modules that print it the same: resolves, the same lines as a declared one, exit 0 (rc=$rc)"
himport "$TMP/v/9.0.1" "$GL_DECL" "${GL_DECL/return n;/return{behavior:\"ask\"};}"
rc=$(crun "$TMP/h-base.txt"); [ "$rc" = 2 ] && grep -q 'reducer helpers not read in 9.0.1: .*Gl is imported, and 2 modules declare and export it unaliased, printing differently' "$TMP/err"
ck $? "H13 a helper imported while two modules export it with different bodies: exit 2 EMPTY, never a guess (rc=$rc)"
rm -f "$TMP/v"/*

# --- Check 9, the read-deny judge (2026-11-18, CC 2.1.327). The read check returns a deny whenever the
# function it calls first answers; 2.1.327's is an empty stub. Found by the deny message, never by name.
JUDGE_MOD='function sJr(e){return}function mO(e,n,o){let j=va(n),H=sJr(j===null?[n]:[n,j]);if(H!==void 0)return{behavior:"deny",message:`${H} Claude Code does not read this file in this session.`,decisionReason:{type:"other",reason:H}};return{behavior:"passthrough",message:""}}'
judge_build() {  # judge_build <path> <module>...: mk, then each module after a NUL, as a Bun bundle stores it
  local p=$1 m; shift
  mk "$p" "$REG6" "$GEN_OTHER"
  for m in "$@"; do printf '\000// @bun\n%s\n' "$m" >> "$p"; done
}
judge_build "$TMP/v/9.0.0" "$JUDGE_MOD"
bash "$MON" --print "$TMP/v/9.0.0" > "$TMP/j-base.txt" 2>"$TMP/err"; rc=$?
[ "$rc" = 0 ] && grep -qxF 'readdeny site _0=_1(_2===null?[_3]:[_3,_2])' "$TMP/j-base.txt" && grep -qxF 'readdeny judge function _0(_1){return}' "$TMP/j-base.txt" \
  && ! grep -q '^readdeny absent' "$TMP/j-base.txt"
ck $? "D0 the read check's deny site and its stub judge are in the snapshot (rc=$rc)"
rm -f "$TMP/v/9.0.0"
judge_build "$TMP/v/9.0.1" "${JUDGE_MOD/function sJr(e)\{return\}/function sJr(e)\{return e[0]\}}"
grep -qF 'function sJr(e){return e[0]}' "$TMP/v/9.0.1"; ck $? "D1 fixture: the stub has a body"
rc=$(crun "$TMP/j-base.txt"); [ "$rc" = 1 ] && grep -qF -- '> readdeny judge function _0(_1){return _1[0]}' "$TMP/err" && grep -qF -- '< readdeny judge function _0(_1){return}' "$TMP/err"
ck $? "D1 the stub judge GIVEN A BODY (the deny can now fire): exit 1, the diff names it (rc=$rc)"
judge_build "$TMP/v/9.0.1" "$(sed 's/sJr/Kq7/g; s/\bH\b/Zx/g; s/{H}/{Zx}/' <<<"$JUDGE_MOD")"
! grep -q 'sJr' "$TMP/v/9.0.1" && grep -qF '${Zx} Claude Code' "$TMP/v/9.0.1"; ck $? "D2 fixture: the judge and the deny's binding renamed"
rc=$(crun "$TMP/j-base.txt"); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "D2 a consistent minifier rename of the judge and the binding: exit 0, silent (rc=$rc)"
judge_build "$TMP/v/9.0.1" 'function sJr(e){return}export{sJr};' "import{va,sJr}from\"/\$bunfs/root/chunk-j.js\";${JUDGE_MOD#function sJr(e)\{return\}}"
rc=$(crun "$TMP/j-base.txt"); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "D3 the judge in another module, imported unaliased: the same lines, exit 0 (rc=$rc)"
judge_build "$TMP/v/9.0.1" "${JUDGE_MOD/does not read/will not read}"
rc=$(crun "$TMP/j-base.txt"); [ "$rc" = 1 ] && grep -qxF -- '    > readdeny absent' "$TMP/err" && grep -qF -- '< readdeny judge function _0(_1){return}' "$TMP/err"
ck $? "D4 the deny message reworded: 'readdeny absent' against a baseline with a judge, a drift, exit 1 (rc=$rc)"
for cell in \
  "E1|the judge declared nowhere|${JUDGE_MOD#function sJr(e)\{return\}}|neither declared as a function nor imported" \
  "E2|the judge declared twice in its module|function sJr(e){return 1}$JUDGE_MOD|declared 2 times" \
  "E3|the deny's binding calls two functions|${JUDGE_MOD/H=sJr(j===null?/H=sJr(Wx(j)===null?}|calls 2 functions"; do
  IFS='|' read -r id what mod want <<<"$cell"
  judge_build "$TMP/v/9.0.1" "$mod"
  rc=$(crun "$TMP/j-base.txt"); [ "$rc" = 2 ] && grep -q "read-deny judge not read in 9.0.1: .*$want" "$TMP/err" && grep -q '(check: readdeny)' "$TMP/err"
  ck $? "$id $what: the read callee does not resolve, exit 2 EMPTY, named (rc=$rc)"
done
mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER"; printf '\000 Claude Code does not read this file in this session.\000\000' >> "$TMP/v/9.0.1"
rc=$(crun "$TMP/j-base.txt"); [ "$rc" = 2 ] && grep -q 'read-deny judge not read in 9.0.1: .*in no source module' "$TMP/err"
ck $? "E4 the message only in a non-source segment (a bytecode string table): exit 2 EMPTY, never 'absent' (rc=$rc)"
rm -f "$TMP/v"/*

# helper_cell <label> <baseline helper body> <changed helper body> <text the diff must hold>...
# Each changed body changes what the helper returns for some input (Node-checked where the brief
# or a close review supplied the shape); a monitor that exits 0 on one is a silent pass.
helper_cell() {
  local label=$1 base="$TMP/hc-base.txt" rc k
  rm -f "$TMP/v"/*
  helper_build "$TMP/v/9.0.0" "$2"
  bash "$MON" --print "$TMP/v/9.0.0" > "$base" 2>/dev/null || { bad "$label (baseline --print failed)"; return; }
  helper_build "$TMP/v/9.0.1" "$3"
  rc=$(CC_VERSIONS_DIR="$TMP/v" CC_CB_BASELINE="$base" CC_CB_CACHE_DIR="$TMP/cache" bash "$MON" --no-cache 2>"$TMP/err"; echo $?)
  shift 3; k=0
  [ "$rc" = 1 ] && grep -qF -- '> bypass function _0(_1,_2,_3,_4){' "$TMP/err" || k=1
  for t in "$@"; do grep -qF -- "$t" "$TMP/err" || k=1; done
  ck $k "$label: exit 1, the diff names it (rc=$rc)"
  rm -f "$TMP/v"/*
}

# A conjunct ANDed in front of the predicate sits where CC would add a bypass exclusion (close
# review of the 2.1.300 re-keying, round 1: reports/2026-10-14-close-review-2026-10-14-cc-circuit-
# breakers-2-1-300-anchors-lost-evidence/round-1-soundness.sh, monitor rc=0 on this helper then).
helper_cell "T26 a conjunct ANDed in FRONT of the bypassPermissions group in the helper" \
  'return @P@' 'return !e.newBypassExclusion&&@P@' '{return !_1.newBypassExclusion&&(_4==="bypassPermissions"'
# A leading run longer than the 1000-byte lead-in the character walk once had is inside the unit.
LONG=$(for k in $(seq 1 40); do printf '!e.leadingConjunctOfTheHelper%03d&&' "$k"; done)
helper_cell "T27 a ${#LONG}-byte leading run, longer than the old 1000-byte lead-in" \
  'return @P@' "return ${LONG}@P@" '{return !_1.leadingConjunctOfTheHelper001&&' '!_1.leadingConjunctOfTheHelper040&&(_4==="bypassPermissions"'

# check 6 lexes, it does not walk (close review of the walk-back cut, round 1: reports/2026-10-14-
# close-review-2026-10-14-cc-circuit-breakers-bypass-extractor-drops-prefixed-condition-evidence/
# round-1-truth-check.log).
helper_cell "T29 an OUTER group around the whole predicate, a conjunct ANDed in front of it (AC-1)" \
  'return @P@' 'return !e.newBypassExclusion&&(@P@)' '{return !_1.newBypassExclusion&&((_4==="bypassPermissions"'
helper_cell "T30 a conjunct ANDed in front of a regex literal holding \`(\` (AC-1)" \
  'return /\(/.test(e.name)&&@P@' 'return !e.newBypassExclusion&&/\(/.test(e.name)&&@P@' '{return !_1.newBypassExclusion&&/\(/.test(_1.name)&&(_4==="bypassPermissions"'
helper_cell "T31a a ternary whose test takes the predicate out" 'return @P@' 'return e.newX?!1:@P@' '{return _1.newX?!1:('
helper_cell "T31b the predicate wrapped in a negating call" 'return @P@' 'return !h(@P@)' '{return !@0((_4==="bypassPermissions"'
helper_cell "T31c a leading conjunct comparing a string literal that holds ( and a quote" 'return @P@' 'return "a(\"b"!==e.name&&@P@' '{return "a(\"b"!==_1.name&&('
helper_cell "T31d a leading conjunct comparing a template literal that holds (" 'return @P@' 'return `${e.name}(`!==e.x&&@P@' '{return `${_1.name}(`!==_1.x&&('
helper_cell "T31e a leading conjunct followed by a comment that holds (" 'return @P@' 'return !e.x/*(*/&&@P@' '{return !_1.x/*(*/&&('
helper_cell "T31f a leading conjunct with a division, not a regex" 'return @P@' 'return e.a/e.b>1&&@P@' '{return _1.a/_1.b>1&&('

# The WHOLE helper declaration is the unit (brief 2026-10-14-cc-circuit-breakers-bypass-check-
# fingerprints-the-whole-helper-body, criterion 1): against a baseline from the unmodified helper
# `return P`, each edit below changes what the helper returns while the one expression around the
# anchor stays the same, so the expression cut the monitor had through 2026-10-17 exited 0 on every
# one (negative control: reports/2026-10-18-cc-circuit-breakers-whole-body-evidence/).
helper_cell "W1 an early return statement added before the predicate" \
  'return @P@' 'if(e.newBypassExclusion)return!1;return @P@' '{if(_1.newBypassExclusion)return!1;return (_4==="bypassPermissions"'
helper_cell "W2 the predicate moved into an arrow called at once, ANDed with false" \
  'return @P@' 'return(()=>@P@)()&&!1' '{return(()=>(_4==="bypassPermissions"' '!@1(_1.name))()&&!1}'
helper_cell "W3 the comma operator: the predicate's value discarded" \
  'return @P@' 'return @P@,!1' '!@1(_1.name),!1}'
helper_cell "W4 the predicate assigned inside a group, ANDed with false" \
  'return @P@' 'return(e.t=@P@)&&!1' '{return(_1.t=(_4==="bypassPermissions"' '!@1(_1.name))&&!1}'
helper_cell "W5 the predicate interpolated into a template compared with a string" \
  'return @P@' 'return`${@P@}`==="false"' '{return`${(_4==="bypassPermissions"' '!@1(_1.name)}`==="false"}'
helper_cell "W6 the predicate as one property of an object literal, another property returned" \
  'return @P@' 'return{a:@P@,b:!1}.b' '{return{a:(_4==="bypassPermissions"' '!@1(_1.name),b:!1}.b}'
helper_cell "W7 the predicate moved into a callback" \
  'return @P@' 'return[e].some(x=>@P@)' '{return[_1].some(_5=>(_4==="bypassPermissions"'
helper_cell "W8 the predicate in a function expression called at once (the unit is the declaration, not the expression)" \
  'return @P@' 'return(function(){return @P@})()&&!1' '{return(function(){return (_4==="bypassPermissions"' '!@1(_1.name)})()&&!1}'
# Codex pre-steer pass 2026-10-18, Q3: a class method NAMED `function` read as a declaration made the
# method the unit, so `&&!1` after its call fell outside the line (monitor rc=0, Node: true -> false).
helper_cell "W9 the predicate in a class method named \`function\`, ANDed with false outside it" \
  'return new class{function(){return @P@}}().function()' 'return new class{function(){return @P@}}().function()&&!1' \
  '{return new class{function(){return (_4==="bypassPermissions"' '}}().function()&&!1}'
# Close review of the whole-body change, round 1 (2026-10-18): property NAMES must stay verbatim.
# Numbered, a shorthand key, a class method name or an object method name read the same when
# renamed or swapped (Node: the helper's answer changes; the monitor exited 0 on W10).
helper_cell "W10 a shorthand property renamed with its binding ({a} -> {b}), the other key read" \
  'let a=@P@;return!!{a}["a"]' 'let b=@P@;return!!{b}["a"]' '!!{b:_5}["a"]}'
helper_cell "W11 two class method names swapped" \
  'return new class{a(){return @P@}b(){return!1}}().a()' 'return new class{b(){return @P@}a(){return!1}}().a()' \
  '{return new class{b(){return (_4==="bypassPermissions"' '}a(){return!1}}().a()}'
helper_cell "W12 two object method names swapped" \
  'return{a(){return @P@},b(){return!1}}.a()' 'return{b(){return @P@},a(){return!1}}.a()' \
  '{return{b(){return (_4==="bypassPermissions"' '},a(){return!1}}.a()}'
# Numbered, not erased (S3, operator 2026-10-18): with every name erased to `_`, a swapped argument
# or a changed binding read the same — the blind spot the managed-settings monitor dropped
# 2026-10-17. Each edit below leaves the erased expression byte-identical.
helper_cell "N1 an argument swapped: CL(s, …) -> CL(r, …) (erased, both read _(_,_.…))" \
  'return @P@' "return ${HELPER_P/CL(s,/CL(r,}" '@0(_3,_3.isBypassPermissionsModeAvailable)'
helper_cell "N2 a different binding read: Qse(e.name) -> Qse(n.name) (erased, both read _(_.name))" \
  'return @P@' "return ${HELPER_P/Qse(e.name)/Qse(n.name)}" '&&!@1(_2.name)}'

# NEVER SKIP (operator ruling 2026-10-14): an anchor the lexer places inside a string, comment,
# regex or template is NOT trusted to be harmless — a mis-lexed real predicate reads exactly so
# (T37). Beside the real site it makes the build EMPTY, naming the offset; as the only one, too.
helper_build "$TMP/v/9.0.0" 'return @P@'
bash "$MON" --print "$TMP/v/9.0.0" > "$TMP/lex-base.txt" 2>/dev/null
helper_build "$TMP/v/9.0.1" 'return @P@'
printf 'function decoy(e){return"(e.excludedFromModeBypassAllow?.()!==!0&&\\"bypassPermissions\\")"}\n' >> "$TMP/v/9.0.1"
rc=$(CC_VERSIONS_DIR="$TMP/v" CC_CB_BASELINE="$TMP/lex-base.txt" CC_CB_CACHE_DIR="$TMP/cache" bash "$MON" --no-cache 2>"$TMP/err"; echo $?)
[ "$(grep -c 'excludedFromModeBypassAllow?.()!==!0' "$TMP/v/9.0.1")" = 2 ] && [ "$rc" = 2 ] && grep -q 'EMPTY EXTRACTION on 9.0.1' "$TMP/err" \
  && grep -qE 'not bounded in 9\.0\.1 at offset [0-9]+: anchor is not at a token start' "$TMP/err"
ck $? "T32 a copy of the anchor inside a string literal, beside the real site: never skipped — exit 2 EMPTY, the offset named (rc=$rc)"
sed -i 's/^function het(e,n,r,s){return.*}$/function het(e,n,r,s){return 0}/' "$TMP/v/9.0.1"
grep -qx 'function het(e,n,r,s){return 0}' "$TMP/v/9.0.1" || bad "T32 fixture: the helper's predicate was not removed"
rc=$(CC_VERSIONS_DIR="$TMP/v" CC_CB_BASELINE="$TMP/lex-base.txt" CC_CB_CACHE_DIR="$TMP/cache" bash "$MON" --no-cache 2>"$TMP/err"; echo $?)
[ "$rc" = 2 ] && grep -q 'EMPTY EXTRACTION on 9.0.1' "$TMP/err" && grep -q 'not at a token start' "$TMP/err"
ck $? "T32 the anchor only inside a string literal: exit 2 EMPTY EXTRACTION, the reason names it (rc=$rc)"
rm -f "$TMP/v/9.0.1"

# A module that does not lex end to end (here: a bracket left open) cannot be trusted to bound
# anything in it.
helper_build "$TMP/v/9.0.1" 'return @P@'
printf 'function broken(e){return(e\n' >> "$TMP/v/9.0.1"
rc=$(CC_VERSIONS_DIR="$TMP/v" CC_CB_BASELINE="$TMP/lex-base.txt" CC_CB_CACHE_DIR="$TMP/cache" bash "$MON" --no-cache 2>"$TMP/err"; echo $?)
[ "$rc" = 2 ] && grep -q 'EMPTY EXTRACTION on 9.0.1' "$TMP/err" && grep -q 'still open at the module end' "$TMP/err"
ck $? "T33 a module that does not lex end to end: exit 2 EMPTY EXTRACTION, never a pass (rc=$rc)"
rm -f "$TMP/v/9.0.1"

# No node, no bound: the line is EMPTY, not skipped.
helper_build "$TMP/v/9.0.1" 'return @P@'
rc=$(PATH=/usr/bin:/bin CC_VERSIONS_DIR="$TMP/v" CC_CB_BASELINE="$TMP/lex-base.txt" CC_CB_CACHE_DIR="$TMP/cache" /bin/bash "$MON" --no-cache 2>"$TMP/err"; echo $?)
if PATH=/usr/bin:/bin command -v node >/dev/null 2>&1; then
  echo "NOTE node is in /usr/bin or /bin — T34 cannot hide it; skipped"
else
  [ "$rc" = 2 ] && grep -q 'node not on PATH' "$TMP/err" && grep -q 'EMPTY EXTRACTION on 9.0.1' "$TMP/err"
  ck $? "T34 node not on PATH: exit 2 EMPTY EXTRACTION, never a pass (rc=$rc)"
fi
rm -f "$TMP/v"/*

mk "$TMP/v/9.0.0" "$REG6" "$GEN_OTHER"
mk "$TMP/v/9.0.1" "$REG6" "$GEN_OTHER" '' '' '' INLINE
sed -i 's/,U=(B==="bypassPermissions"/,U=!e.newBypassExclusion\&\&(B==="bypassPermissions"/' "$TMP/v/9.0.1"
rc=$(run --no-cache); [ "$rc" = 2 ] && grep -q 'EMPTY EXTRACTION on 9.0.1 .*(check: bypass)' "$TMP/err" && grep -q 'sits inline in the permission reducer' "$TMP/err"
ck $? "T28 a leading conjunct on a re-inlined predicate (<= 2.1.296 shape): EMPTY, exit 2, never a pass (rc=$rc)"
rm -f "$TMP/v/9.0.1" "$TMP/v/9.0.0"

# --- A failed site is never outweighed by a good one (2026-10-14, the fail-open 3fd4b394 left).
# Each second site sits in its own NUL-delimited module, as a Bun bundle stores modules, beside
# the real helper site that still bounds. Before the fix every one of these exited 0, silent.
helper_build "$TMP/v/9.0.0" 'return @P@'
bash "$MON" --print "$TMP/v/9.0.0" > "$TMP/lex-base.txt" 2>/dev/null
second_site() {  # second_site <label> <module text> <rc> <stderr pattern>
  local rc
  helper_build "$TMP/v/9.0.1" 'return @P@'
  printf '\000%s\n' "$2" >> "$TMP/v/9.0.1"
  rc=$(CC_VERSIONS_DIR="$TMP/v" CC_CB_BASELINE="$TMP/lex-base.txt" CC_CB_CACHE_DIR="$TMP/cache" bash "$MON" --no-cache 2>"$TMP/err"; echo $?)
  [ "$rc" = "$3" ] && grep -qE -- "$4" "$TMP/err"
  ck $? "$1 (rc=$rc)"
  rm -f "$TMP/v/9.0.1"
}
second_site "T35 a second site whose module does not lex: exit 2 EMPTY, offset and reason named" \
  'function second(B,e){return(B==="bypassPermissions"&&e.excludedFromModeBypassAllow?.()!==!0' 2 \
  'not bounded in 9\.0\.1 at offset [0-9]+: lex: .*still open'
second_site "T36 a second site comparing bypass through a variable (no literal): exit 2 EMPTY, named" \
  'function second(e,b){return b===e.mode&&e.excludedFromModeBypassAllow?.()!==!0}' 2 \
  'at offset [0-9]+: the cut holds no "bypassPermissions"'
second_site "T37 a real second predicate after a function expression divided: the \`/\` divides, the site bounds — a drift, exit 1" \
  'function second(B,e){let x=function(){}/1;return (B==="bypassPermissions"&&e.excludedFromModeBypassAllow?.()!==!0)/2}' 1 \
  '> bypass function _0\(_1,_2\)\{let _3=function\(\)\{\}/1;return \(_1==="bypassPermissions"&&_2\.excludedFromModeBypassAllow\?\.\(\)!==!0\)/2\}$'
second_site "T38 a distinct second site that bounds: a drift, exit 1, the diff names the new line" \
  'function second(B,e){return B==="bypassPermissions"&&e.excludedFromModeBypassAllow?.()!==!0}' 1 \
  '> bypass function _0\(_1,_2\)\{return _1==="bypassPermissions"&&_2\.excludedFromModeBypassAllow\?\.\(\)!==!0\}$'
second_site "T44 a second site in a declaration over 500 tokens: exit 2 EMPTY, named" \
  "function second(B,e){$(for k in $(seq 1 120); do printf 'e.a%d();' "$k"; done)return B===\"bypassPermissions\"&&e.excludedFromModeBypassAllow?.()!==!0}" 2 \
  'at offset [0-9]+: the predicate.s function declaration spans [0-9]+ tokens, over the 500'
second_site "T45 a second site in no function declaration (an arrow bound by var): exit 2 EMPTY, named" \
  'var second=(B,e)=>B==="bypassPermissions"&&e.excludedFromModeBypassAllow?.()!==!0;' 2 \
  'at offset [0-9]+: the predicate sits in no function declaration'

# --- Brace kinds (2026-10-18): a `}` that ends an expression is followed by division, one that ends
# a block or a declaration by a regex. Each module below holds one real predicate after such a `}`;
# the lexer must bound it, not read it as inside a regex literal.
LEXER="$REPO/scripts/lib/js-expr-bound.js"
lexer_cell() {  # lexer_cell <label> <module text> <expected line>
  local f="$TMP/lexer-cell.js" anchor='.excludedFromModeBypassAllow?.()!==!0' off got
  printf '%s' "$2" > "$f"
  off=$(grep -aobF -- "$anchor" "$f" | head -1 | cut -d: -f1)
  got=$(node "$LEXER" "$f" "${#anchor}" "$off" 2>&1)
  [ "$got" = "$3" ]; ck $? "$1 (got: $got)"
}
PRED2='(B==="bypassPermissions"&&e.excludedFromModeBypassAllow?.()!==!0)/2'
WANT2='expr (_==="bypassPermissions"&&_.excludedFromModeBypassAllow?.()!==!0)/2'
lexer_cell "T43a a function expression's \`}\` then \`/\` divides: the predicate after it bounds" \
  "function s(B,e){let x=function(){}/1;return $PRED2}" "$WANT2"
lexer_cell "T43b a class expression's \`}\` then \`/\` divides" \
  "function s(B,e){let y=class extends Z{m(){}}/1;return $PRED2}" "$WANT2"
lexer_cell "T43c an object literal after a ternary colon inside a block: its \`}\` then \`/\` divides" \
  "function s(B,e,c,a){let z=c?a:{}/1;return $PRED2}" "$WANT2"
lexer_cell "T43d a function DECLARATION's \`}\` then \`/\` opens a regex holding \`(\` (control)" \
  "function f(){}/\\(/.test(q);function s(B,e){return $PRED2}" "$WANT2"
lexer_cell "T43e an async function declaration after a label: its \`}\` then \`/\` opens a regex (control)" \
  "l:async function f(){}/\\(/.test(q);function s(B,e){return $PRED2}" "$WANT2"
lexer_cell "T43f \`class\` as a property key is not a class: the next function expression still divides" \
  "function s(B,e){let o={class:1},p=function(){}/1;return $PRED2}" "$WANT2"

# --- Every check reports on its own: a failed check never hides another check's drift. Recovery
# from EMPTY regenerates the baseline, which would swallow a drift EMPTY had hidden.
helper_build "$TMP/v/9.0.1" 'return @P@'
sed -i 's/dangerousRemoval:{bypassImmune:!0/dangerousRemoval:{bypassImmune:!1/' "$TMP/v/9.0.1"
printf '\000%s\n' 'function second(B,e){return(B==="bypassPermissions"&&e.excludedFromModeBypassAllow?.()!==!0' >> "$TMP/v/9.0.1"
rc=$(CC_VERSIONS_DIR="$TMP/v" CC_CB_BASELINE="$TMP/lex-base.txt" CC_CB_CACHE_DIR="$TMP/cache39" bash "$MON" 2>"$TMP/err"; echo $?)
[ "$rc" = 2 ] && grep -q 'DRIFT on 9.0.1' "$TMP/err" && grep -q '> registry dangerousRemoval bypassImmune=0' "$TMP/err" \
  && grep -q 'EMPTY EXTRACTION on 9.0.1 .*(check: bypass)' "$TMP/err" && ! grep -q '^< bypass\|    < bypass' "$TMP/err" \
  && ! compgen -G "$TMP/cache39/9.0.1@*.snap" >/dev/null
ck $? "T39 a registry drift beside a failed bypass check: exit 2, the registry diff still shown, the failed check not diffed, no snapshot cached (rc=$rc)"
rm -f "$TMP/v/9.0.1"

# --- --print publishes a WHOLE snapshot or nothing: a partial one redirected over the baseline
# would drop the failed check's lines for good.
if PATH=/usr/bin:/bin command -v node >/dev/null 2>&1; then
  echo "NOTE node is in /usr/bin or /bin — T40 cannot hide it; skipped"
else
  PATH=/usr/bin:/bin /bin/bash "$MON" --print "$TMP/v/9.0.0" > "$TMP/partial.txt" 2>"$TMP/err"; rc=$?
  [ "$rc" = 2 ] && [ ! -s "$TMP/partial.txt" ] && grep -q 'nothing printed' "$TMP/err"
  ck $? "T40 --print with a check failing (no node): exit 2 and NOTHING on stdout (rc=$rc, $(wc -l < "$TMP/partial.txt") lines)"
fi

# --- The extractor's own revision is part of the clean-verdict cache name, and the helper's
# answer is checked whole. Both need a private copy of the monitor and its lib.
mkdir -p "$TMP/tree/scripts/lib" "$TMP/rv" "$TMP/rcache"
cp "$MON" "$TMP/tree/scripts/"; cp "$REPO/scripts/lib/js-expr-bound.js" "$REPO/scripts/lib/ident-numbering.js" "$REPO/scripts/lib/cb-readers.js" "$REPO/scripts/lib/cb-bypass-callers.js" "$REPO/scripts/lib/cb-guards.js" "$TMP/tree/scripts/lib/"
TMON="$TMP/tree/scripts/verify-cc-circuit-breakers.sh"
cp "$TMP/v/9.0.0" "$TMP/rv/9.0.0"
CC_VERSIONS_DIR="$TMP/rv" CC_CB_BASELINE="$TMP/lex-base.txt" CC_CB_CACHE_DIR="$TMP/rcache" bash "$TMON" 2>/dev/null; r1=$?
printf '// extractor revised\n' >> "$TMP/tree/scripts/lib/js-expr-bound.js"
CC_VERSIONS_DIR="$TMP/rv" CC_CB_BASELINE="$TMP/lex-base.txt" CC_CB_CACHE_DIR="$TMP/rcache" bash "$TMON" 2>/dev/null; r2=$?
[ "$r1" = 0 ] && [ "$r2" = 0 ] && [ "$(ls "$TMP/rcache" | wc -l)" = 2 ]
ck $? "T41 a revised extractor re-judges a build an older one cached clean: a second cache entry (rc=$r1/$r2, $(ls "$TMP/rcache" | wc -l) entries)"
printf '// numbering revised\n' >> "$TMP/tree/scripts/lib/ident-numbering.js"
CC_VERSIONS_DIR="$TMP/rv" CC_CB_BASELINE="$TMP/lex-base.txt" CC_CB_CACHE_DIR="$TMP/rcache" bash "$TMON" 2>/dev/null; r3=$?
[ "$r3" = 0 ] && [ "$(ls "$TMP/rcache" | wc -l)" = 3 ]
ck $? "T41b a revised numbering helper alone re-judges the build too: a third cache entry (rc=$r3, $(ls "$TMP/rcache" | wc -l) entries)"
REVLINE=$(grep '^EXTRACTOR_REV=' "$MON"); k=0; n=0
while IFS= read -r dep; do
  n=$((n + 1)); rel=${dep#"$REPO"/}
  case "$REVLINE" in *"\$REPO/$rel\""*) ;; *) k=1; echo "     not in EXTRACTOR_REV: $rel" ;; esac
done < <({ node "$REPO/scripts/lib/js-expr-bound.js" --deps; node "$REPO/scripts/lib/cb-readers.js" --deps; node "$REPO/scripts/lib/cb-bypass-callers.js" --deps; node "$REPO/scripts/lib/cb-guards.js" --deps; } | sort -u)
[ "$n" -ge 3 ]; [ $? -eq 0 ] && [ $k -eq 0 ]
ck $? "T41c every file js-expr-bound.js, cb-readers.js, cb-bypass-callers.js or cb-guards.js loads (--deps: $n) is in the monitor's EXTRACTOR_REV hash"
helper_build "$TMP/rv/9.0.1" 'return @P@'
printf '\000%s\n' 'function second(B,e){return B==="bypassPermissions"&&e.excludedFromModeBypassAllow?.()!==!0}' >> "$TMP/rv/9.0.1"
rm -f "$TMP/rv/9.0.0"
printf '%s\n' "process.stdout.write(process.argv[6] ? 'unit function _0(){return\"bypassPermissions\"}\n' : '')" > "$TMP/tree/scripts/lib/js-expr-bound.js"
rc=$(CC_VERSIONS_DIR="$TMP/rv" CC_CB_BASELINE="$TMP/lex-base.txt" CC_CB_CACHE_DIR="$TMP/rcache" bash "$TMON" --no-cache 2>"$TMP/err"; echo $?)
[ "$rc" = 2 ] && grep -q 'gave 1 results for 2 anchor occurrences' "$TMP/err"
ck $? "T42a the helper answers fewer lines than there are occurrences: exit 2 EMPTY, never a pass (rc=$rc)"
printf '%s\n' "process.stdout.write('unit function _0(){return\"bypassPermissions\"}\nunit function _0(){return\"bypassPermissions\"}\n'); process.exit(2)" > "$TMP/tree/scripts/lib/js-expr-bound.js"
rc=$(CC_VERSIONS_DIR="$TMP/rv" CC_CB_BASELINE="$TMP/lex-base.txt" CC_CB_CACHE_DIR="$TMP/rcache" bash "$TMON" --no-cache 2>"$TMP/err"; echo $?)
[ "$rc" = 2 ] && grep -q 'js-expr-bound.js exited 2' "$TMP/err"
ck $? "T42b the helper exits non-zero after printing: exit 2 EMPTY, its output not used (rc=$rc)"
rm -rf "$TMP/rv" "$TMP/tree" "$TMP/v"/*

# --- The snapshot cache (2026-10-27): the extraction is cached, the verdict is re-derived every run.
# A cache hit spawns no node, so a run with node off PATH tells the two apart: served from the cache
# it gives the build's real verdict, re-extracted it is EMPTY (exit 2).
mkdir -p "$TMP/sv"
mk "$TMP/sv/9.0.1" "$REG6,deniedPathInsideDirectory:{bypassImmune:!0,classifierRouted:!1}" "$GEN_OTHER"
srun() { CC_VERSIONS_DIR="$TMP/sv" CC_CB_BASELINE="${SB:-$BASE}" CC_CB_CACHE_DIR="${SC:-$TMP/scache}" bash "$MON" "$@" 2>"$TMP/err"; echo $?; }
snn()  { PATH=/usr/bin:/bin CC_VERSIONS_DIR="$TMP/sv" CC_CB_BASELINE="${SB:-$BASE}" CC_CB_CACHE_DIR="${SC:-$TMP/scache}" /bin/bash "$MON" "$@" 2>"$TMP/err"; echo $?; }
rc=$(srun); [ "$rc" = 1 ] && ls "$TMP/scache"/9.0.1@*.snap >/dev/null 2>&1
ck $? "S0 a drifted build is extracted once and its snapshot cached (rc=$rc)"
if PATH=/usr/bin:/bin command -v node >/dev/null 2>&1; then
  echo "NOTE node is in /usr/bin or /bin — S1-S6 cannot hide it; skipped"
else
  rc=$(snn); [ "$rc" = 1 ] && grep -q 'DRIFT on 9.0.1' "$TMP/err" && grep -q '> registry deniedPathInsideDirectory' "$TMP/err"
  ck $? "S1 a cached drift re-reports every run from the cache: no node, still exit 1 with the diff (rc=$rc)"
  cp "$BASE" "$TMP/sbase"; touch -d '+1 hour' "$TMP/sbase"
  rc=$(SB="$TMP/sbase" snn); [ "$rc" = 1 ] && ! grep -q 'EMPTY' "$TMP/err"
  ck $? "S2 a baseline newer than the entry (a redeploy re-stamps it) does not force a re-extraction (rc=$rc)"
  bash "$MON" --print "$TMP/sv/9.0.1" > "$TMP/sacc" 2>/dev/null
  rc=$(SB="$TMP/sacc" snn); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
  ck $? "S3 an accepted baseline re-judges the cached snapshot: exit 0, silent, no node (rc=$rc)"
  mt=$(stat -c '%.9Y' "$TMP/sv/9.0.1"); sz=$(stat -c '%s' "$TMP/sv/9.0.1")
  printf 'Q' | dd of="$TMP/sv/9.0.1" bs=1 seek=0 conv=notrunc status=none; touch -d "@$mt" "$TMP/sv/9.0.1"
  rc=$(snn); [ "$sz" = "$(stat -c '%s' "$TMP/sv/9.0.1")" ] && [ "$rc" = 2 ] && grep -q 'EMPTY EXTRACTION on 9.0.1' "$TMP/err"
  ck $? "S4 a build rewritten in place, name, size and mtime restored, is re-extracted, not served stale (ctime is in the key) (rc=$rc)"
  ls "$TMP/scache"/9.0.1@*.empty >/dev/null 2>&1 && [ "$(ls "$TMP/scache"/9.0.1@*.snap | wc -l)" = 1 ]
  ck $? "S5 that failed extraction left a .empty marker and no snapshot"
  rc=$(srun); [ "$rc" = 1 ] && [ "$(ls "$TMP/scache"/9.0.1@*.snap | wc -l)" = 2 ]
  ck $? "S6 a failure is not cached: the next run with node extracts (exit 1, the drift) and caches it (rc=$rc)"
fi
# Concurrency: a node wrapper that logs each call and sleeps, so starts overlap for certain.
REALNODE=$(command -v node); mkdir -p "$TMP/nw" "$TMP/nwf"
printf '#!/bin/bash\necho x >> "%s"\nsleep 0.5\nexec "%s" "$@"\n' "$TMP/calls" "$REALNODE" > "$TMP/nw/node"
printf '#!/bin/bash\necho x >> "%s"\nsleep 0.5\nexit 1\n' "$TMP/calls" > "$TMP/nwf/node"
chmod +x "$TMP/nw/node" "$TMP/nwf/node"
burst() {  # burst <wrapper dir> <cache dir> <runs> — prints the runs' exit codes, sorted, space-joined
  local i; for i in $(seq 1 "$3"); do
    ( PATH="$1:$PATH" CC_VERSIONS_DIR="$TMP/sv" CC_CB_BASELINE="$BASE" CC_CB_CACHE_DIR="$2" bash "$MON" 2>/dev/null; echo $? > "$TMP/brc.$i" ) &
  done; wait; cat "$TMP/brc".* | sort | paste -sd' ' -; rm -f "$TMP/brc".*
}
: > "$TMP/calls"; one=$(burst "$TMP/nw" "$TMP/cc1" 1); n1=$(wc -l < "$TMP/calls")
: > "$TMP/calls"; four=$(burst "$TMP/nw" "$TMP/cc4" 4); n4=$(wc -l < "$TMP/calls")
[ "$one" = 1 ] && [ "$four" = '1 1 1 1' ] && [ "$n1" -ge 1 ] && [ "$n4" = "$n1" ]
ck $? "S7 four runs starting together on an uncached build run ONE extraction: node calls $n4 = one run's $n1, all exit 1 ($four)"
: > "$TMP/calls"; one=$(burst "$TMP/nwf" "$TMP/cf1" 1); f1=$(wc -l < "$TMP/calls")
: > "$TMP/calls"; four=$(burst "$TMP/nwf" "$TMP/cf4" 4); f4=$(wc -l < "$TMP/calls")
: > "$TMP/calls"; again=$(burst "$TMP/nwf" "$TMP/cf4" 1); f5=$(wc -l < "$TMP/calls")
[ "$one" = 2 ] && [ "$four" = '2 2 2 2' ] && [ "$f1" -ge 1 ] && [ "$f4" = "$f1" ] && [ "$again" = 2 ] && [ "$f5" = "$f1" ]
ck $? "S8 a failure is shared only with runs already waiting: 4 together make $f4 node calls (one run: $f1), a later run re-extracts ($f5)"
# The bound scales with load; the holder outlives it by 1 s so a run that waited for the holder's
# release (instead of CC_CB_LOCK_WAIT) still reds. f=1: holder 6 s, bound 5 s, as before.
_B5=$(probe_scaled 5)
mkdir -p "$TMP/cl"; ( flock "$TMP/cl/.lock.9.0.1" sleep "$((_B5 + 1))" ) & holder=$!; sleep 0.3
t0=$SECONDS; rc=$(SC="$TMP/cl" CC_CB_LOCK_WAIT=1 srun); dt=$((SECONDS - t0)); wait "$holder"
[ "$rc" = 1 ] && [ "$dt" -lt "$_B5" ]
ck $? "S9 a lock held past CC_CB_LOCK_WAIT: the run extracts on its own after the wait, never skips (rc=$rc, ${dt}s < ${_B5}s)"
mkdir -p "$TMP/cp"; : > "$TMP/cp/8.8.8@1.2.3.snap"; : > "$TMP/cp/9.0.1.1.2.abc.ok"
rc=$(SC="$TMP/cp" srun); [ "$rc" = 1 ] && [ ! -e "$TMP/cp/8.8.8@1.2.3.snap" ] && [ ! -e "$TMP/cp/9.0.1.1.2.abc.ok" ] && ls "$TMP/cp"/9.0.1@*.snap >/dev/null 2>&1
ck $? "S10 writing an entry drops entries for builds no longer installed and the old .ok verdict files (rc=$rc)"
rm -rf "$TMP/sv"

# The cell comparing the committed baseline with the INSTALLED builds (section C until 2026-11-26) is
# tests/probes/probe-cc-circuit-breakers-live.sh, LIVE_RUNTIME: yes (header item 4): a Claude Code update flipped it
# with the repo unchanged, which in this tier held back delivery of every later commit.

echo "--- F. a build compiled ahead of time (docs/decisions.md 2026-12-10) ---"
# 9.0.2 wraps the clean synthetic 9.0.0 in a module table whose one JavaScript module is empty, so the
# registry and reducer anchors ARE in the file and only the build-kind verdict stops the extraction.
# Every synthetic build above has no table at all (kind `unknown`), which is why they all still extract.
SYN="$REPO/tests/probes/lib/synth-cc-exe.js"
mkdir -p "$TMP/av" "$TMP/acache"
mk "$TMP/av/9.0.0" "$REG6" "$GEN_OTHER"
node "$SYN" "$TMP/av/9.0.2" aot --prefix "$TMP/av/9.0.0" 2>"$TMP/err" || { echo "FAIL fixture setup: synth-cc-exe.js: $(head -c 300 "$TMP/err")"; exit 1; }
arun() { CC_VERSIONS_DIR="$TMP/av" CC_CB_BASELINE="$BASE" CC_CB_CACHE_DIR="$TMP/acache" bash "$MON" "$@" 2>"$TMP/err"; echo $?; }
rc=$(arun --no-cache)
[ "$rc" = 4 ] && grep -q 'UNMEASURED on 9.0.2 — compiled ahead of time' "$TMP/err" && ! grep -q 'DRIFT\|EMPTY' "$TMP/err"
ck $? "F1 a compiled build beside a clean JavaScript build: exit 4, one named UNMEASURED, no extraction verdict (rc=$rc)"
rc=$(arun); [ "$rc" = 4 ] && ls "$TMP/acache"/9.0.2@*.aot >/dev/null 2>&1 && ! ls "$TMP/acache"/9.0.2@*.snap >/dev/null 2>&1
ck $? "F2 the compiled verdict is memoised under the build's identity and no snapshot is written for it (rc=$rc)"
: > "$TMP/calls"; rc=$(PATH="$TMP/nw:$PATH" CC_VERSIONS_DIR="$TMP/av" CC_CB_BASELINE="$BASE" CC_CB_CACHE_DIR="$TMP/acache" bash "$MON" 2>/dev/null; echo $?)
[ "$rc" = 4 ] && [ ! -s "$TMP/calls" ]
ck $? "F2b a cached re-run spawns no node: the JavaScript build's snapshot and the compiled memo answer it (rc=$rc, node calls $(wc -l < "$TMP/calls"))"
rc=$(arun --quiet-compiled); [ "$rc" = 0 ] && [ ! -s "$TMP/err" ]
ck $? "F3 --quiet-compiled (the session-start caller): exit 0, silent (rc=$rc)"
mk "$TMP/av/9.0.1" "$REG6,deniedPathInsideDirectory:{bypassImmune:!0,classifierRouted:!1}" "$GEN_OTHER"
rc=$(arun --no-cache); [ "$rc" = 1 ] && grep -q 'DRIFT on 9.0.1' "$TMP/err" && grep -q 'UNMEASURED on 9.0.2' "$TMP/err"
ck $? "F4 a drifted JavaScript build beside a compiled one: exit 1 (drift outranks the compiled status), both reported (rc=$rc)"
rc=$(arun --quiet-compiled --no-cache); [ "$rc" = 1 ]
ck $? "F4b --quiet-compiled never hides a drift (rc=$rc)"
rm -f "$TMP/av/9.0.1"
out=$(CC_CB_BASELINE="$BASE" CC_CB_CACHE_DIR="$TMP/acache" bash "$MON" --print "$TMP/av/9.0.2" 2>"$TMP/err"); rc=$?
[ "$rc" = 4 ] && [ -z "$out" ] && grep -q 'compiled ahead of time' "$TMP/err"
ck $? "F5 --print on a compiled build refuses with exit 4 and writes nothing to stdout (rc=$rc)"
rc=$(CC_VERSIONS_DIR="$TMP/av" CC_CB_BASELINE="$BASE" CC_CB_CACHE_DIR="$TMP/acache" bash "$REPO/scripts/dhx-posture-watch.sh" cb-verdict 2>"$TMP/err" >/dev/null; echo $?)
[ "$rc" = 4 ] && grep -q 'build(s) not measured, no readable build differs' "$TMP/err"
ck $? "F6 the hourly watcher's adapter answers exit 4 (unmeasured), never ok (0) and never undecided (3), so an open alert stays open and the heartbeat is not degraded (rc=$rc)"
rm -rf "$TMP/av" "$TMP/acache"

echo "--- U. a run that compared nothing (docs/decisions.md 2026-12-12) ---"
# Every installed build older than the baseline build: none is compared, so exit 4 with each one named,
# never the silent 0 that read as clean and closed an open hourly alert. The monitor before this change
# (81609d880, and 44a1d2be, the brief's named revision) exits 0 with no output on U1's directory (negative control, run by hand 2026-12-12; the
# sealed tier has no history to replay it from). U4-U7 drive the live probe itself: its pass rests on the
# monitor's `compared <n>` count, because compiled-only and readable-plus-compiled both exit 4.
mkdir -p "$TMP/gv" "$TMP/gcache"; printf x > "$TMP/gv/8.9.8"; printf x > "$TMP/gv/8.9.9"
grun() { CC_VERSIONS_DIR="$TMP/gv" CC_CB_BASELINE="$BASE" CC_CB_CACHE_DIR="$TMP/gcache" bash "$MON" "$@" 2>"$TMP/err"; }
out=$(grun --no-cache); rc=$?
[ "$rc" = 4 ] && [ -z "$out" ] && [ "$(grep -c 'UNMEASURED on' "$TMP/err")" = 2 ] \
  && grep -qxF '[cc-circuit-breakers] UNMEASURED on 8.9.8 — older than the baseline build 9.0.0: not compared' "$TMP/err" \
  && grep -qxF '[cc-circuit-breakers] UNMEASURED on 8.9.9 — older than the baseline build 9.0.0: not compared' "$TMP/err" \
  && grep -qxF '[cc-circuit-breakers] every installed build is older than the baseline build 9.0.0 — none was inspected (not a pass)' "$TMP/err"
ck $? "U1 every build older than the baseline build: exit 4, one literal not-compared line per build, and none-inspected stated (rc=$rc)"
out=$(grun --no-cache --quiet-compiled); rc=$?; [ "$rc" = 0 ] && [ -z "$out" ] && [ ! -s "$TMP/err" ]
ck $? "U2 the same under --quiet-compiled (the session-start caller): exit 0, both streams empty (rc=$rc)"
out=$(grun --no-cache --count-compared); rc=$?; [ "$rc" = 4 ] && [ "$out" = 'compared 0' ]
ck $? "U3 --count-compared prints 'compared 0' on stdout for it (rc=$rc, stdout '$out')"
LIVE="$REPO/tests/probes/probe-cc-circuit-breakers-live.sh"
lrun() { CC_VERSIONS_DIR="$1" CC_CB_BASELINE="$BASE" bash "$LIVE" > "$TMP/lout" 2>&1; }
lrun "$TMP/gv"; rc=$?
[ "$rc" = 0 ] && grep -q '^SKIP no builds compared' "$TMP/lout" && grep -q '^0 passed, 0 failed$' "$TMP/lout" && ! grep -q '^OK' "$TMP/lout" \
  && grep -q '^SKIP 8.9.8: older than the baseline build 9.0.0' "$TMP/lout" && grep -q '^SKIP 8.9.9: older than the baseline build 9.0.0' "$TMP/lout"
ck $? "U4 live probe, older-only: one run SKIP, each build named with its reason, no pass (rc=$rc)"
mkdir -p "$TMP/gr" "$TMP/gc" "$TMP/gm"
mk "$TMP/gr/9.0.0" "$REG6" "$GEN_OTHER"
node "$SYN" "$TMP/gr/9.0.2" aot --prefix "$TMP/gr/9.0.0" 2>"$TMP/err" || { echo "FAIL fixture setup: synth-cc-exe.js: $(head -c 300 "$TMP/err")"; exit 1; }
cp "$TMP/gr/9.0.2" "$TMP/gc/9.0.2"; cp "$TMP/gr/9.0.2" "$TMP/gm/9.0.2"; printf x > "$TMP/gm/8.9.9"
lrun "$TMP/gc"; rc=$?
[ "$rc" = 0 ] && grep -q '^SKIP no builds compared' "$TMP/lout" && grep -q '^0 passed, 0 failed$' "$TMP/lout" && grep -q '^SKIP 9.0.2: compiled ahead of time' "$TMP/lout"
ck $? "U5 live probe, compiled-only: one run SKIP, the compiled build named, no pass (rc=$rc)"
lrun "$TMP/gm"; rc=$?
[ "$rc" = 0 ] && grep -q '^SKIP no builds compared' "$TMP/lout" && grep -q '^0 passed, 0 failed$' "$TMP/lout"
ck $? "U6 live probe, older-plus-compiled: one run SKIP, no pass (rc=$rc)"
lrun "$TMP/gr"; rc=$?
[ "$rc" = 0 ] && grep -q '^OK   live monitor against the committed baseline: 1 build(s) compared, exit 4' "$TMP/lout" && grep -q '^1 passed, 0 failed$' "$TMP/lout" && ! grep -q '^SKIP no builds compared' "$TMP/lout"
ck $? "U7 live probe, a readable build beside a compiled one: one pass on the build it compared (rc=$rc)"
rm -rf "$TMP/gv" "$TMP/gcache" "$TMP/gr" "$TMP/gc" "$TMP/gm" "$TMP/lout"

echo "---"
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
