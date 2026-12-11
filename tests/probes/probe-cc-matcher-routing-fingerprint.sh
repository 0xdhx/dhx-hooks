#!/usr/bin/env bash
# probe-cc-matcher-routing-fingerprint.sh
# SUITE_TIMEOUT: 240  (93 cells: 101 s standalone at load 40-50, 2.1.334/336/337/341 installed, 2026-12-10 — 84 before plus H0-H4, D8, V1-V3, under 1 CPU-s together; 2.1.341 is a section-C SKIP; 64 cells: 51 s standalone at load ~7-10, 2.1.307/309/310 installed, 2026-10-24, metadata hashed on first read (22 min 48 s before, eager); 63 cells: 38 s standalone at load ~12, 2026-10-21, section F reading each installed build twice; 62 cells 25 s at load ~40; 59 cells 15.8 s at load ~23, 2026-10-16; red in the hermetic tier at load 50-60 under the 30 s default)
#
# SAFE_FOR_LIVE: yes   (reads ~/.local/share/claude/versions/* as bytes, never executes them; for a
#   linked-bytecode build the inert lib also reads ~/.tweakcc/claude-<ver>-*.orig and
#   ~/.clodex/patch-state.json, read-only, as its pristine oracle (F5, 2026-10-24);
#   hermetic cells run on the committed fixture and mktemp copies; --record appends one row to
#   config/cc-matcher-routing.tsv and is operator-invoked only)
# LIVE_RUNTIME: yes  (a CC install that changes the matcher routing cluster flips section C with the repo unchanged)
# LIVE_SUBJECT: tests/probes/probe-updatedinput-producer-disjointness.sh tests/probes/lib/cc-matcher-routing-fingerprint.py config/cc-matcher-routing.tsv
#
# 1. Invariant: the routine Claude Code routes a hook matcher through — the cluster that
#    tests/probes/probe-updatedinput-producer-disjointness.sh mirrors as BASH_MATCHER_FILTER:
#    five functions, plus (fingerprint v3) the regex-compile function CC 2.1.296 split out of
#    the router, whose diskless gate is pinned rather than hashed — is byte-identical, after identifier normalization, to the one last
#    ACCEPTED in config/cc-matcher-routing.tsv. A CC release that changes it reds here, which is
#    the cue to re-derive the mirror; a release that leaves it alone passes with no source read.
#    This replaces the by-hand symbol hunt the 2026-09-19 (2.1.278) and 2026-09-23 (2.1.281)
#    adoption passes each repeated.
# 2. Backs: .planning/backlog/2026-08-24-disjointness-probe-enumeration-residuals.md — the
#    2026-09-19 operator ruling (land the H4 normalizer as this probe; positive controls = the
#    2.1.273 diff + a one-token mutant) — and the docs/decisions.md 2026-09-23 row for this probe.
#    Seed: reports/2026-09-19-h4-matcher-routing-fingerprint-cc-2.1.278/.
#    Normalizer v2 (docs/decisions.md 2026-10-09 row): every comparison runs under the lib's
#    CURRENT normalizer version against ledger rows of that version (column 5); v1 rows are
#    history, still reproduced by `--nv 1` (A2/A2c) but never compared against a live build.
#    Fingerprint v3 (docs/decisions.md 2026-10-10 row): the sixth role X compile + its pinned
#    gate G; section E runs them on the committed 2.1.296 fixture, and E2/E3 show `--nv 2`
#    blind to a compile-branch change that v3 reds. v2 rows stay reproducible (E1b).
#    Fingerprint v4 (docs/decisions.md 2026-10-14 row): names bound inside the compile function
#    are numbered within it (the function lives in another bun module, so its locals are re-picked
#    independently — 2.1.300 did exactly that and v3 read CHANGED). E11 is that rename alone,
#    NOT changed under v4; E12 rebinds one local reference and moves; v3 stays reproducible (E1c).
#    Fingerprint v5 (docs/decisions.md 2026-10-16 row): EVERY name in the compile function is numbered
#    within it, because its free names are module-private too — 2.1.301 spelled its helper `K` like
#    the router's loop variable `K` and v4 read CHANGED. The one tie the shared numbering carried by
#    spelling, the error class the router rethrows, is now a checked link (E): E13 is the 2.1.301
#    collision (red under v4, NOT changed under v5); E14-E18 refuse an unproven link; E1d keeps v4.
#    Fingerprint v6 (docs/decisions.md 2026-10-31 row): a seventh role, the dispatch caller D — the gate
#    getMatchingHooks runs every settings / plugin hook's matcher through, a separate function since at
#    least 2.1.301 that v1-v5 never read (they hashed the predicate C, which now serves the family-rewrite
#    and hookMatcherMatches paths). Section G runs it on the committed 2.1.316 fixture. The 2.1.281 and
#    2.1.296 fixtures hold no getMatchingHooks, so sections A, E, B and D stay under v5, where their rows
#    were measured (HNV below); section C and the record verbs run the lib's current version.
# 3. Run:    bash tests/probes/probe-cc-matcher-routing-fingerprint.sh
#    Record: bash tests/probes/probe-cc-matcher-routing-fingerprint.sh --record
#            (appends the newest installed build's row — do this for a CHANGED sha only after
#            re-deriving BASH_MATCHER_FILTER against `lib/... --norm <build>`)
#    Auto:   bash tests/probes/probe-cc-matcher-routing-fingerprint.sh --record-if-inert
#            (docs/decisions.md 2026-10-20 row: compares the newest installed build with the last
#            ACCEPTED build — the highest current-version ledger row — through
#            lib/cc-matcher-routing-inert.js, on every recording whether or not the sha moved, and
#            appends a row only on a harmless verdict. Exit contract, for /ccup:
#              0  `recorded <ver> <sha> — auto-record …` (a row was appended), or
#                 `already-recorded <ver>` (nothing to do, nothing written)
#              1  `not-harmless` — the verdict's HUNK lines follow; nothing written; review by hand
#              2  `cannot-decide` — no installed build, the last accepted build is not installed
#                 (pruned), the new build's cluster does not resolve, the verdict is unresolved, or the
#                 verdict is harmless but the append failed (`… harmless, but append to <ledger> failed …`,
#                 the ledger restored and verified); nothing written; review by hand
#              3  `repair-ledger: …` — the append failed AND restoring the ledger failed; repair it by hand
#            (`--record` follows the same append contract: `record: …` on stderr, exit 2 or 3.)
#            The appended row's source reads `auto-record — inert vs <ver>: <rules>` or
#            `auto-record — unchanged vs <ver>`, then `; inert-v1; mirror <blob>`: the certificate
#            version and the git blob of the disjointness probe holding BASH_MATCHER_FILTER, so an
#            automatic row is never mistaken for a hand-reviewed `--record`.)
#            Test seam: a CC_VERSIONS_DIR entry may be a fixture directory written by the inert
#            lib's --capture; it is fingerprinted through that lib's --bundle.
#    Section F (docs/decisions.md 2026-10-21 inert-verdict memory row) checks the inert lib's positional
#    binary loader against its whole-file loader on every installed build: the lib reads real binaries
#    only here and in --record-if-inert, so this live probe, not the fixture-only inert probe, owns it.
#
#    Compiled builds (2026-12-10, operator pick "Local fake-API differential", reports/2026-12-10-presteer-aot-blind-
#    verifiers-evidence/presteer-resolution-2.json): from 2.1.341 Claude Code is compiled ahead of time and carries no
#    JavaScript, so the lib exits 4 UNMEASURED on a positive `aot` verdict (scripts/lib/cc-build-kind.js) before any
#    anchor search, and section C prints a named SKIP for that build — not a pass, not a fail. Its routing is MEASURED
#    by tests/probes/probe-cc-matcher-routing-live.sh (a live fake-API run); this ledger keeps recording resolved
#    JavaScript fingerprints only. Section H proves the gate on synthetic executables (aot exits 4 with anchors in its
#    bytes; js-bundle and unknown keep the anchor path, unknown still UNRESOLVED), D8 section C's SKIP, and section V
#    that the live probe's vector fixture agrees with BASH_MATCHER_FILTER (jq only).
#
# WHAT IT DOES NOT CLAIM: it resolves the cluster from literal anchors (see the lib's header).
# A routing change made OUTSIDE the cluster — a new caller that bypasses it, a widening applied
# before the caller — is invisible here. That includes getMatchingHooks' own selection around D (v6): the
# other-name widening (`throughFamilyOnly`, `matcherMetThroughOtherName`), the device-forwarded own-tool set,
# the project-settings carve-outs and (2.1.330) the REPL / Eval / Poll name pre-filter, a second
# `F(<id>.matcher,` callee that does not call the router (G14), are located through, never hashed — the
# inert verdict compares the pre-filter as its role P, so a build that adds, drops or changes one never
# auto-records. So is the body of CC's regex subset engine (the
# function X calls only on its diskless branch; a local session never reaches it) and anything
# behind the gate's pinned `host.launchOptions.diskless()` read (what sets that option). Differential verification of
# BASH_MATCHER_FILTER itself is the brief's criterion 1 and is NOT this probe.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="$REPO/tests/probes/lib/cc-matcher-routing-fingerprint.py"
LEDGER="${CC_MRF_LEDGER:-$REPO/config/cc-matcher-routing.tsv}"
FIX="$REPO/tests/probes/fixtures/cc-matcher-routing/2.1.281.raw.js"
# 2.1.296: real bytes — the gate's module (its two functions + its real export list), the compile
# function's module (its real gate import, its error class, the function, its real export list),
# the five-function cluster (its real import of that list); each section headed by bun's
# `// @bun @bytecode` module marker, which the lib's gate and error-link resolution walk.
FIX296="$REPO/tests/probes/fixtures/cc-matcher-routing/2.1.296.modules.js"
# 2.1.316 (fingerprint v6): real bytes, sliced — the gate's module (its two functions; export list cut to the
# gate), the compile function's module (its gate import, its error class, the function, its real export list),
# and the cluster's module (its real import of that list, the five functions, the dispatch caller D, and
# getMatchingHooks sliced: its head through the first dispatch call, the second call's statement, its real
# catch tail, the elided spans marked `/* ... */`). getMatchingHooks is located, never hashed, so the slice
# moves no sha: the fixture reproduces the installed 2.1.316 binary's v5 and v6 rows.
FIX316="$REPO/tests/probes/fixtures/cc-matcher-routing/2.1.316.modules.js"
VERSIONS_DIR="${CC_VERSIONS_DIR:-$HOME/.local/share/claude/versions}"
# Seams for section D, which re-runs this file's section C against SYNTHETIC version dirs:
# CC_MRF_ONLY_LIVE=1 runs section C alone; CC_MRF_LEDGER points --record at a scratch copy.
ONLY_LIVE="${CC_MRF_ONLY_LIVE:-0}"

pass=0; fail=0
ok()  { echo "OK   $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }

# The normalizer version every live comparison runs under. A row is comparable only to a sha
# produced by the SAME version (column 5): a normalizer change moves every sha by construction.
# CC_MRF_NV is section D's seam: its synthetic children compare the v5-only 2.1.281 fixture.
NV=${CC_MRF_NV:-$(python3 "$LIB" --print-nv 2>/dev/null)}
ledger_sha() {  # ledger_sha <version> [nv] -> sha or ""
  awk -F'\t' -v v="$1" -v nv="${2:-$NV}" '!/^#/ && $1==v && $5==nv {print $2; exit}' "$LEDGER"
}
ledger_latest() {  # -> "<version> <sha>" of the highest version recorded under the current nv
  awk -F'\t' -v nv="$NV" '!/^#/ && $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+$/ && $5==nv {print $1" "$2}' "$LEDGER" | sort -V | tail -1
}
installed() {  # installed builds, ascending (a fixture directory counts: the test seam above)
  [ -d "$VERSIONS_DIR" ] || return 0
  { find "$VERSIONS_DIR" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null
    for d in "$VERSIONS_DIR"/*/; do [ -f "$d/modules.json" ] && basename "$d"; done; } \
    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V
}
INERT="$REPO/tests/probes/lib/cc-matcher-routing-inert.js"
# fp <file> [nv] -> sets FP_RC, FP_SHA, FP_SYM, FP_NV, FP_ERR. The rc and a non-empty sha are
# both required before any sha is compared: an unresolved cluster must never read as "a sha that
# differs". nv defaults to the lib's current normalizer version.
fp() {
  local out in="$1"
  if [ -d "$in" ]; then node "$INERT" --bundle "$in" "$TMP/fp-bundle.js" 2>"$TMP/fp.err" && in="$TMP/fp-bundle.js"; fi
  out=$(python3 "$LIB" --nv "${2:-$NV}" "$in" 2>"$TMP/fp.err"); FP_RC=$?
  FP_SHA=$(sed -n 's/^sha256 //p' <<<"$out")
  FP_SYM=$(sed -n 's/^symbols //p' <<<"$out")
  FP_NV=$(sed -n 's/^norm v//p' <<<"$out")
  FP_ERR=$(cat "$TMP/fp.err")
}
# append_row <note> -> 0 one row appended and verified | 2 nothing written | 3 the ledger changed and could not
# be restored. Sets APPEND_ERR. Both record verbs append through it (docs/decisions.md 2026-10-21 record-append
# row): `set -e` is off, so an unchecked `>>` let them print `recorded` over a row that never landed. Under a lock
# on the ledger's DIRECTORY (stable, unlike a file a rename could replace), it keeps a copy, re-checks the build
# is unrecorded, refuses a ledger whose last line has no newline (the row would join it), appends in place,
# and requires the ledger to be exactly the copy plus the row; anything else is truncated back and verified.
append_row() {
  local note="$1" size day
  APPEND_ERR=""
  { exec 9<"$(dirname -- "$LEDGER")"; } 2>/dev/null && flock -w 30 9 || { APPEND_ERR="cannot lock the directory of $LEDGER"; return 2; }
  cp -- "$LEDGER" "$TMP/ledger.before" 2>/dev/null || { APPEND_ERR="cannot read $LEDGER"; return 2; }
  [ -z "$(ledger_sha "$NEWEST")" ] || { APPEND_ERR="$NEWEST was recorded by another run meanwhile"; return 2; }
  [ -z "$(tail -c1 "$TMP/ledger.before")" ] || { APPEND_ERR="$LEDGER does not end in a newline"; return 2; }
  # The row goes straight to the ledger, and the check re-prints it into a pipe: a write that fails or is
  # cut short leaves the ledger unequal to the copy plus the INTENDED row (a scratch row file that failed to
  # be written read as an empty row, which the unchanged ledger then matched; 2026-10-21 close review).
  day=$(date +%F); [ -n "$day" ] || { APPEND_ERR="date +%F printed nothing"; return 2; }
  printf '%s\t%s\t%s\t%s\t%s\n' "$NEWEST" "$FP_SHA" "$day" "$note" "$FP_NV" >>"$LEDGER" 2>"$TMP/append.err" \
    && { cat "$TMP/ledger.before"; printf '%s\t%s\t%s\t%s\t%s\n' "$NEWEST" "$FP_SHA" "$day" "$note" "$FP_NV"; } | cmp -s - "$LEDGER" && return 0
  APPEND_ERR="append to $LEDGER failed ($(tr '\n' ' ' <"$TMP/append.err" | head -c 160)the ledger is not the old one plus this row)"
  cmp -s "$TMP/ledger.before" "$LEDGER" && return 2
  size=$(stat -c %s "$TMP/ledger.before")
  truncate -s "$size" -- "$LEDGER" 2>/dev/null && cmp -s "$TMP/ledger.before" "$LEDGER" && return 2
  return 3
}

# --- --record-if-inert ---------------------------------------------------------------------
if [ "${1:-}" = "--record-if-inert" ]; then
  NEWEST=$(installed | tail -1)
  [ -n "$NEWEST" ] || { echo "cannot-decide: no installed CC build under $VERSIONS_DIR"; exit 2; }
  [ -n "$NV" ] || { echo "cannot-decide: the fingerprint lib did not report its version"; exit 2; }
  [ -z "$(ledger_sha "$NEWEST")" ] || { echo "already-recorded $NEWEST (fingerprint v$NV) — nothing to do"; exit 0; }
  read -r lv lsha <<<"$(ledger_latest)"
  [ -n "$lv" ] || { echo "cannot-decide: the ledger has no v$NV row to compare against"; exit 2; }
  [ -e "$VERSIONS_DIR/$lv" ] || { echo "cannot-decide: no comparison — the last accepted build $lv is not installed (pruned?), so $NEWEST cannot be proved harmless; review it by hand"; exit 2; }
  fp "$VERSIONS_DIR/$NEWEST"
  [ "$FP_RC" = 0 ] && [ -n "$FP_SHA" ] && [ "$FP_NV" = "$NV" ] || { echo "cannot-decide: $NEWEST's routing cluster is unresolved: $FP_ERR"; exit 2; }
  vout=$(node "$INERT" "$VERSIONS_DIR/$lv" "$VERSIONS_DIR/$NEWEST" 2>&1); vrc=$?
  case $vrc in
    0) rules=$(grep -oE '^RULE R[0-9]+' <<<"$vout" | awk '{print $2}' | sort -u | tr '\n' ' ' | sed 's/ $//')
       if [ "$FP_SHA" = "$lsha" ]; then shape="unchanged vs $lv"; else shape="inert vs $lv: ${rules:-no rewrite}"; fi
       blob=$(git hash-object "$REPO/tests/probes/probe-updatedinput-producer-disjointness.sh" 2>/dev/null)
       note="auto-record — $shape; inert-v1; mirror ${blob:0:12}"
       append_row "$note"; arc=$?
       if [ "$arc" = 3 ]; then echo "repair-ledger: $NEWEST — $APPEND_ERR, and restoring $LEDGER failed; repair it by hand"; exit 3; fi
       [ "$arc" = 0 ] || { echo "cannot-decide: $NEWEST vs $lv — harmless, but $APPEND_ERR; nothing recorded; review by hand"; exit 2; }
       echo "recorded $NEWEST $FP_SHA — $note"
       grep -E '^(RULE|ASSUME|BOUNDARY|RESIDUAL|closure) ' <<<"$vout" | sed 's/^/  /'
       exit 0 ;;
    1) echo "not-harmless: $NEWEST vs the last accepted build $lv — nothing recorded; review by hand"
       grep -E '^(HUNK|UNRESOLVED) ' <<<"$vout" | sed 's/^/  /'
       exit 1 ;;
    *) echo "cannot-decide: $NEWEST vs $lv — the verdict is unresolved (exit $vrc); nothing recorded; review by hand"
       grep -E '^(UNRESOLVED|HUNK) ' <<<"$vout" | sed 's/^/  /'
       exit 2 ;;
  esac
fi

# --- --record -----------------------------------------------------------------------------
if [ "${1:-}" = "--record" ]; then
  NEWEST=$(installed | tail -1)
  [ -n "$NEWEST" ] || { echo "record: no installed CC build under $VERSIONS_DIR" >&2; exit 2; }
  [ -n "$NV" ] || { echo "record: lib did not report its normalizer version" >&2; exit 2; }
  [ -z "$(ledger_sha "$NEWEST")" ] || { echo "record: $NEWEST already recorded under normalizer v$NV" >&2; exit 2; }
  fp "$VERSIONS_DIR/$NEWEST"
  [ "$FP_RC" = 0 ] && [ -n "$FP_SHA" ] && [ "$FP_NV" = "$NV" ] || { echo "record: $NEWEST unresolved: $FP_ERR" >&2; exit 2; }
  read -r lv lsha <<<"$(ledger_latest)"
  note="probe --record"; [ "$FP_SHA" = "$lsha" ] || note="probe --record — CHANGED vs $lv, mirror re-derived"
  append_row "$note"; arc=$?
  if [ "$arc" = 3 ]; then echo "record: $APPEND_ERR, and restoring $LEDGER failed; repair it by hand" >&2; exit 3; fi
  [ "$arc" = 0 ] || { echo "record: $APPEND_ERR; nothing recorded" >&2; exit 2; }
  echo "recorded $NEWEST $FP_SHA ($FP_SYM)"
  exit 0
fi

if [ "$ONLY_LIVE" != 1 ]; then
echo "--- 0. harness ---"
command -v python3 >/dev/null 2>&1; r=$?; [ $r -eq 0 ] && ok "python3 available" || bad "PROBE ERROR python3 missing — nothing below can run"
[ -r "$LIB" ] && ok "lib present" || bad "PROBE ERROR lib missing: $LIB"
[ -r "$FIX" ] && ok "fixture present (2.1.281 raw cluster)" || bad "PROBE ERROR fixture missing: $FIX"
[ -r "$FIX296" ] && ok "fixture present (2.1.296 modules: gate, compile + error class, cluster)" || bad "PROBE ERROR fixture missing: $FIX296"
[ -r "$LEDGER" ] && ok "ledger present" || bad "PROBE ERROR ledger missing: $LEDGER"
[[ "$NV" =~ ^[0-9]+$ ]] && ok "lib reports its normalizer version (v$NV)" || bad "PROBE ERROR lib --print-nv gave '$NV'"
[ -r "$FIX316" ] && ok "fixture present (2.1.316 modules: gate, compile + error class, cluster + dispatch caller + getMatchingHooks slice)" || bad "PROBE ERROR fixture missing: $FIX316"
# HNV: the version the hermetic sections A, E, B and D run under. Their fixtures (2.1.281, 2.1.296) hold no
# getMatchingHooks, so v6+ is UNRESOLVED on them by design (G12); they stay under v5, where their rows were
# measured. `fp` and `ledger_sha` default to $NV, so NV is HNV until section C, which restores the current one.
LIVE_NV=$NV; HNV=5; NV=$HNV

echo "--- A. hermetic cells on the committed fixture ---"
# S281 is the current-normalizer row; the 2.1.273 row exists under v1 ONLY (its binary is gone,
# so it can never be re-derived) and is checked under v1, where it was measured.
S281=$(ledger_sha 2.1.281); S281V1=$(ledger_sha 2.1.281 1); S273=$(ledger_sha 2.1.273 1)

# NULL first: an unmutated copy must come back green, or every later "caught" is a crash.
cp "$FIX" "$TMP/base.js"
fp "$TMP/base.js"
[ "$FP_RC" = 0 ] && [ -n "$FP_SHA" ] && [ "$FP_SHA" = "$S281" ] \
  && ok "A1 NULL: fixture resolves (rc=0) to the ledger's 2.1.281 sha ${S281:0:12}… ($FP_SYM)" \
  || bad "A1 NULL: rc=$FP_RC sha='${FP_SHA:0:12}' want '${S281:0:12}' — $FP_ERR"
[ "$FP_SYM" = "S=_ho R=sAe C=deo N=eAe A=xOt X=- G=- E=-" ] \
  && ok "A1b resolution names the five 2.1.281 functions by offset, and no compile function (its router runs new RegExp inline): $FP_SYM" \
  || bad "A1b resolved '$FP_SYM'"

# transform <name> <python-expr-on-s>: writes $TMP/<name>.js from $TBASE (default the 2.1.281
# base); rc!=0 if unchanged.
TBASE="$TMP/base.js"
transform() {
  python3 - "$TBASE" "$TMP/$1.js" "$2" <<'PY'
import sys
s = open(sys.argv[1], encoding='latin-1').read()
before = s
exec(sys.argv[3])
open(sys.argv[2], 'w', encoding='latin-1').write(s)
sys.exit(0 if s != before else 1)
PY
}
# mutant <name> <expr>: a transform that must differ from base by exactly ONE hunk.
mutant() {
  transform "$1" "$2" || { bad "PROBE ERROR mutant $1 changed nothing"; return 1; }
  local hunks
  hunks=$(diff "$TBASE" "$TMP/$1.js" | grep -cE '^[0-9]')
  [ "$hunks" = 1 ] || { bad "PROBE ERROR mutant $1 differs from base by $hunks hunk(s), not 1"; return 1; }
}

# The historical positive control: 2.1.273's caller read `!s||!n` where 2.1.276+ reads
# `s===void 0||!n`. Re-applying that ONE token to the 2.1.281 cluster must reproduce the sha the
# H4 seed measured on the real 2.1.273 binary — the instrument discriminates a real cross-build
# change, and lands on the right one. That measurement exists under v1 only, so A2 runs v1;
# A2b carries the same token through the current normalizer, where it must still move the sha.
if mutant hist273 's = s.replace("return s===void 0||!n||", "return!s||!n||")'; then
  fp "$TMP/hist273.js" 1
  [ "$FP_RC" = 0 ] && [ -n "$FP_SHA" ] && [ "$FP_SHA" = "$S273" ] && [ "$FP_SHA" != "$S281V1" ] \
    && ok "A2 the 2.1.273 caller token re-applied reproduces the ledger's 2.1.273 sha ${S273:0:12}… (v1, where it was measured)" \
    || bad "A2 historical control: rc=$FP_RC sha='${FP_SHA:0:12}' want '${S273:0:12}'"
  fp "$TMP/hist273.js"
  [ "$FP_RC" = 0 ] && [ -n "$FP_SHA" ] && [ "$FP_SHA" != "$S281" ] \
    && ok "A2b the same 2.1.273 caller token moves the sha under the current normalizer v$NV" \
    || bad "A2b v$NV historical token: rc=$FP_RC sha='${FP_SHA:0:12}' (must resolve and differ from ${S281:0:12})"
fi
# v1 is frozen history: it must still reproduce the v1 2.1.281 row byte for byte, or every v1 row
# (2.1.276..2.1.293; most of those binaries are gone) silently stops meaning anything.
fp "$TMP/base.js" 1
[ "$FP_RC" = 0 ] && [ -n "$S281V1" ] && [ "$FP_SHA" = "$S281V1" ] && [ "$FP_SHA" != "$S281" ] \
  && ok "A2c --nv 1 still reproduces the v1 2.1.281 row ${S281V1:0:12}… (and differs from v$NV's)" \
  || bad "A2c v1 reproduction: rc=$FP_RC sha='${FP_SHA:0:12}' want '${S281V1:0:12}'"

if mutant router1 's = s.replace("n===\"*\"", "n===\"?\"")'; then
  fp "$TMP/router1.js"
  [ "$FP_RC" = 0 ] && [ -n "$FP_SHA" ] && [ "$FP_SHA" != "$S281" ] && [ "$FP_SHA" != "$S273" ] \
    && ok "A3 one-token router mutant (n===\"*\" -> n===\"?\") resolves AND changes the sha" \
    || bad "A3 router mutant: rc=$FP_RC sha='${FP_SHA:0:12}' (must resolve and differ)"
fi

# Rename invariance: the five names are what a re-minification changes; the sha must not move.
transform renamed 'import re
for a,b in [("_ho","QQa"),("sAe","QQb"),("deo","QQc"),("eAe","QQd"),("xOt","QQe")]:
    s = re.sub(r"(?<![\w$.])"+re.escape(a)+r"(?![\w$])", b, s)' || bad "PROBE ERROR rename transform changed nothing"
fp "$TMP/renamed.js"
[ "$FP_RC" = 0 ] && [ "$FP_SHA" = "$S281" ] && [ "$FP_SYM" = "S=QQa R=QQb C=QQc N=QQd A=QQe X=- G=- E=-" ] \
  && ok "A4 all five functions renamed: same sha, resolved under the new names ($FP_SYM)" \
  || bad "A4 rename: rc=$FP_RC sha='${FP_SHA:0:12}' sym='$FP_SYM'"

# Name collision (measured: 2.1.278 carries two unrelated `function H2e(`): a same-named decoy
# ahead of the router must not be picked, and a spread-free hookMatcherFamilyNames method must
# not be taken for the alias anchor.
{ printf 'function sAe(e){return e}\nvar o={hookMatcherFamilyNames(_){return[]}};\n'; cat "$TMP/base.js"; } > "$TMP/decoy.js"
fp "$TMP/decoy.js"
[ "$FP_RC" = 0 ] && [ "$FP_SHA" = "$S281" ] \
  && ok "A5 same-named router decoy + non-spread alias decoy ahead of the cluster: same sha" \
  || bad "A5 decoys: rc=$FP_RC sha='${FP_SHA:0:12}' — $FP_ERR"

# A hijacked anchor must fail LOUDLY: a decoy carrying the splitter's literal ternary ahead of the
# real one makes S resolve to the decoy, which the router does not call — the coherence gate.
{ printf 'function ZZs(e,n,r){if(!(n?/^[a-zA-Z0-9_|, -]+$/:/^[a-zA-Z0-9_|]+$/).test(e))return}\n'; cat "$TMP/base.js"; } > "$TMP/hijack.js"
fp "$TMP/hijack.js"
[ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED router' <<<"$FP_ERR" \
  && ok "A6 hijacked splitter anchor: exit 2 UNRESOLVED router (coherence gate), no sha printed" \
  || bad "A6 hijack: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"

if mutant noalias 's = s.replace("w=xOt(e,g,h)", "w=xOtZ(e,g,h)")'; then
  fp "$TMP/noalias.js"
  [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED router' <<<"$FP_ERR" \
    && ok "A7 router no longer calls the resolved alias helper: exit 2, no sha" \
    || bad "A7 coherence: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
fi

if mutant noanchor 's = s.replace("!==\"PreModelSwitch\"&&", "!==\"PreModelSwap\"&&")'; then
  fp "$TMP/noanchor.js"
  [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED normalizer anchor' <<<"$FP_ERR" \
    && ok "A8 normalizer anchor gone: exit 2 UNRESOLVED, never a sha" \
    || bad "A8 anchor: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
fi

# Literal tokens are what make a routing change visible, so the normalizer must keep them: a
# string-literal word (v1 renamed it — same sha, the change was invisible) and a .property name.
if mutant strlit 's = s.replace("e!==\"PostModelSwitch\")", "e!==\"PostModelSwap\")")'; then
  fp "$TMP/strlit.js"; v2sha=$FP_SHA; v2rc=$FP_RC
  fp "$TMP/strlit.js" 1
  [ "$v2rc" = 0 ] && [ -n "$v2sha" ] && [ "$v2sha" != "$S281" ] && [ "$FP_SHA" = "$S281V1" ] \
    && ok "A11 string-literal word changed (\"PostModelSwitch\" -> \"PostModelSwap\"): v$NV sha moves (v1 was blind: same sha)" \
    || bad "A11 string literal: v$NV rc=$v2rc sha='${v2sha:0:12}' (must differ from ${S281:0:12}); v1 sha='${FP_SHA:0:12}'"
fi
if mutant propname 's = s.replace("h.mcpInfo===void 0", "h.mcpServer===void 0")'; then
  fp "$TMP/propname.js"
  [ "$FP_RC" = 0 ] && [ -n "$FP_SHA" ] && [ "$FP_SHA" != "$S281" ] \
    && ok "A12 .property name changed (.mcpInfo -> .mcpServer): sha moves" \
    || bad "A12 property: rc=$FP_RC sha='${FP_SHA:0:12}' (must differ)"
fi

cat "$TMP/base.js" "$TMP/base.js" > "$TMP/double.js"
fp "$TMP/double.js"
[ "$FP_RC" = 0 ] && [ "$FP_SHA" = "$S281" ] \
  && ok "A9 bundle embedded twice (2.1.270+ shape): same sha" \
  || bad "A9 doubled: rc=$FP_RC sha='${FP_SHA:0:12}'"

: > "$TMP/empty.js"
fp "$TMP/empty.js"
[ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && ok "A10 empty input: exit 2, no sha" || bad "A10 empty: rc=$FP_RC"

if mutant inlinector 's = s.replace("let M=new RegExp(n)", "let M=new RegExpX(n)")'; then
  fp "$TMP/inlinector.js"
  [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED compile: router sAe constructs `new RegExpX(`' <<<"$FP_ERR" \
    && ok "A13 router builds neither \`new RegExp(<matcher>)\` nor a compile call: exit 2 UNRESOLVED compile" \
    || bad "A13 inline ctor: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
fi

echo "--- E. compile role X + its pinned gate G + its error link E, on the committed 2.1.296 fixture ---"
S296=$(ledger_sha 2.1.296); S296V2=$(ledger_sha 2.1.296 2)
cp "$FIX296" "$TMP/b296.js"
TBASE="$TMP/b296.js"
fp "$TMP/b296.js"; F296=$FP_SHA   # this run's own sha of the unmutated fixture
[ "$FP_RC" = 0 ] && [ -n "$FP_SHA" ] && [ "$FP_SHA" = "$S296" ] && [ "$FP_SYM" = "S=xdn R=hX C=N2e N=q5e A=Adn X=ZIn G=Ce>oj E=QTt" ] \
  && ok "E1 NULL: 2.1.296 fixture resolves to the ledger's v$NV 2.1.296 sha ${S296:0:12}… ($FP_SYM)" \
  || bad "E1 NULL: rc=$FP_RC sha='${FP_SHA:0:12}' want '${S296:0:12}' sym='$FP_SYM' — $FP_ERR"
fp "$TMP/b296.js" 2
[ "$FP_RC" = 0 ] && [ -n "$S296V2" ] && [ "$FP_SHA" = "$S296V2" ] && [ "$FP_SYM" = "S=xdn R=hX C=N2e N=q5e A=Adn" ] \
  && ok "E1b --nv 2 still reproduces the v2 2.1.296 row ${S296V2:0:12}… without resolving X or G" \
  || bad "E1b v2 reproduction: rc=$FP_RC sha='${FP_SHA:0:12}' want '${S296V2:0:12}' sym='$FP_SYM'"

# The brief's positive control: ONE token of X's gate flipped (`!Ce()` -> `Ce()`, every local
# session would take the subset engine). v3 must move; v2, which never hashed X, must not — the
# gap v3 closes, measured rather than asserted.
if mutant gateflip 's = s.replace("if(!Ce())return new RegExp(t)", "if(Ce())return new RegExp(t)")'; then
  fp "$TMP/gateflip.js" 2; v2sha=$FP_SHA
  fp "$TMP/gateflip.js"
  [ "$FP_RC" = 0 ] && [ -n "$FP_SHA" ] && [ "$FP_SHA" != "$S296" ] && [ "$v2sha" = "$S296V2" ] \
    && ok "E2 one-token compile mutant (!Ce() -> Ce()): v$NV resolves AND changes the sha (v2 blind: same sha)" \
    || bad "E2 gate flip: v$NV rc=$FP_RC sha='${FP_SHA:0:12}' (must differ from ${S296:0:12}); v2 sha='${v2sha:0:12}'"
fi
# The brief's own scenario: the local branch dropped, so every session uses the subset engine.
# X no longer contains `new RegExp(` — its gate — so it is UNRESOLVED, loudly; v2 again blind.
if mutant nolocal 's = s.replace("if(!Ce())return new RegExp(t);", "")'; then
  fp "$TMP/nolocal.js" 2; v2sha=$FP_SHA
  fp "$TMP/nolocal.js"
  [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED compile: none of 1 `function ZIn(` definition(s) contains new RegExp(' <<<"$FP_ERR" && [ "$v2sha" = "$S296V2" ] \
    && ok "E3 local new RegExp branch dropped from X: exit 2 UNRESOLVED compile, no sha (v2 blind: same sha)" \
    || bad "E3 no local branch: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR' v2='${v2sha:0:12}'"
fi
{ printf 'function ZIn(t){return t}\n'; cat "$TMP/b296.js"; } > "$TMP/xdecoy.js"
fp "$TMP/xdecoy.js"
[ "$FP_RC" = 0 ] && [ "$FP_SHA" = "$S296" ] && grep -q 'X=ZIn' <<<"$FP_SYM" \
  && ok "E4 same-named compile decoy without new RegExp ahead of X: not picked, same sha" \
  || bad "E4 decoy: rc=$FP_RC sha='${FP_SHA:0:12}' — $FP_ERR"
if mutant xarg 's = s.replace("let H=ZIn(n)", "let H=ZIn(r)")'; then
  fp "$TMP/xarg.js"
  [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED compile: router hX has no' <<<"$FP_ERR" \
    && ok "E5 router's compile call no longer takes its matcher parameter: exit 2 UNRESOLVED compile" \
    || bad "E5 arg: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
fi
if mutant delegate 's = s.replace(".host.launchOptions.diskless()", ".host.launchOptions.remote()")'; then
  fp "$TMP/delegate.js"
  [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED compile gate: Ce is not' <<<"$FP_ERR" \
    && ok "E6 gate's delegate reads another launch option (diskless -> remote): exit 2 UNRESOLVED compile gate" \
    || bad "E6 delegate: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
fi
if mutant wrapper 's = s.replace("function Ce(){return oj()}", "function Ce(){return!0}")'; then
  fp "$TMP/wrapper.js"
  [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED compile gate: Ce is not' <<<"$FP_ERR" \
    && ok "E7 gate made constant (return oj() -> return!0): exit 2 UNRESOLVED compile gate" \
    || bad "E7 wrapper: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
fi
{ cat "$TMP/b296.js"; printf '// @bun @bytecode\nfunction Ce(){return!0}\nexport{Ce};\n'; } > "$TMP/twoexp.js"
fp "$TMP/twoexp.js"
[ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED compile gate: 2 distinct modules define and export Ce' <<<"$FP_ERR" \
  && ok "E8 a second module exporting a DIFFERENT Ce: exit 2 UNRESOLVED (the import is not mapped by guess)" \
  || bad "E8 ambiguous exporter: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
cat "$TMP/b296.js" "$TMP/b296.js" > "$TMP/d296.js"
fp "$TMP/d296.js"
[ "$FP_RC" = 0 ] && [ "$FP_SHA" = "$S296" ] && [ "$FP_SYM" = "S=xdn R=hX C=N2e N=q5e A=Adn X=ZIn G=Ce>oj E=QTt" ] \
  && ok "E8b bundle embedded twice: the byte-identical exporter copies collapse to one, same sha" \
  || bad "E8b doubled: rc=$FP_RC sha='${FP_SHA:0:12}' — $FP_ERR"
if mutant noimport 's = s.replace("import{Ce,$N,", "import{Cx,$N,")'; then
  fp "$TMP/noimport.js"
  [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED compile gate: Ce is neither defined in nor imported by' <<<"$FP_ERR" \
    && ok "E9 compile module no longer imports its gate: exit 2 UNRESOLVED compile gate" \
    || bad "E9 import: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
fi
transform r296 'import re
for a,b in [("ZIn","QQx"),("Ce","QQy"),("oj","QQz")]:
    s = re.sub(r"(?<![\w$.])"+re.escape(a)+r"(?![\w$])", b, s)' || bad "PROBE ERROR E10 rename transform changed nothing"
fp "$TMP/r296.js"
[ "$FP_RC" = 0 ] && [ "$FP_SHA" = "$S296" ] && [ "$FP_SYM" = "S=xdn R=hX C=N2e N=q5e A=Adn X=QQx G=QQy>QQz E=QTt" ] \
  && ok "E10 compile function, gate and delegate renamed: same sha, resolved under the new names ($FP_SYM)" \
  || bad "E10 rename: rc=$FP_RC sha='${FP_SHA:0:12}' sym='$FP_SYM' — $FP_ERR"
# E11 — NEGATIVE, the real 2.1.300 shape: bun re-picked X's parameter and locals (t->e, e->t,
# n->o) and nothing else moved. X lives in another module than the five-function cluster, so its
# local names are chosen independently, and the param `e` now collides with the cluster's `e`.
# v3 numbered X's names cluster-globally and read that as CHANGED (the 2026-10-14 false positive:
# this transform reproduces the installed 2.1.300 build's v3 sha exactly). v4 numbers names BOUND
# in X by position within X, and v5 every name in X, so a rename-only X must hash identical.
S300V3=fba32b745605817c67d47403b813587f0bb279725d97a4c3f7378fa2127c2298  # 2.1.300 under --nv 3 (reports/2026-10-14-cc-2.1.300-version-triggers/)
S296V3=$(ledger_sha 2.1.296 3)
if mutant xlocals 'import re
i = s.index("function ZIn(t){"); end = "return e.test(n)}}}"; j = s.index(end, i) + len(end)
x = s[i:j]
assert not re.search(r"(?<![\w$])o(?![\w$])", x)
s = s[:i] + re.sub(r"(?<![\w$.])(t|e|n)(?![\w$])", lambda m: {"t": "e", "e": "t", "n": "o"}[m.group(1)], x) + s[j:]'; then
  fp "$TMP/xlocals.js" 3; v3sha=$FP_SHA
  fp "$TMP/xlocals.js"
  grep -qF 'function ZIn(e){if(!Ce())return new RegExp(e);let t=z(e)' "$TMP/xlocals.js" && grep -qF 'test(o){if(o.length>D)' "$TMP/xlocals.js" \
    && [ "$FP_RC" = 0 ] && [ -n "$FP_SHA" ] && [ "$FP_SHA" = "$S296" ] && [ "$FP_SYM" = "S=xdn R=hX C=N2e N=q5e A=Adn X=ZIn G=Ce>oj E=QTt" ] \
    && [ "$v3sha" = "$S300V3" ] && [ "$v3sha" != "$S296V3" ] \
    && ok "E11 compile-role locals renamed alone (t->e, e->t, n->o; the 2.1.300 shape): v$NV NOT changed (v3 read it CHANGED: the 2.1.300 sha ${S300V3:0:12}…)" \
    || bad "E11 X-local rename: v$NV rc=$FP_RC sha='${FP_SHA:0:12}' want '${S296:0:12}' sym='$FP_SYM'; v3 sha='${v3sha:0:12}' (want ${S300V3:0:12}, the 2.1.300 false positive) — $FP_ERR"
fi
# E12 — the localization must not merge distinct locals: ONE reference rebound to another local
# (the length check reads the compiled regex `e` instead of the tested name `n`) moves the sha.
# Compared against this run's own fixture sha too, not only the ledger row: a lib that merged
# every local into one name moves the base AND the mutant together, and only F296 sees that.
if mutant xrebind 's = s.replace("if(n.length>D)", "if(e.length>D)")'; then
  fp "$TMP/xrebind.js"
  [ "$FP_RC" = 0 ] && [ -n "$FP_SHA" ] && [ -n "$F296" ] && [ "$FP_SHA" != "$F296" ] && [ "$FP_SHA" != "$S296" ] \
    && ok "E12 one X-local reference rebound (n.length -> e.length): v$NV resolves AND changes the sha" \
    || bad "E12 rebind: rc=$FP_RC sha='${FP_SHA:0:12}' (must resolve and differ from ${S296:0:12})"
fi
fp "$TMP/b296.js" 3
[ "$FP_RC" = 0 ] && [ -n "$S296V3" ] && [ "$FP_SHA" = "$S296V3" ] \
  && ok "E1c --nv 3 still reproduces the v3 2.1.296 row ${S296V3:0:12}…" \
  || bad "E1c v3 reproduction: rc=$FP_RC sha='${FP_SHA:0:12}' want '${S296V3:0:12}'"
S296V4=$(ledger_sha 2.1.296 4)
fp "$TMP/b296.js" 4
[ "$FP_RC" = 0 ] && [ -n "$S296V4" ] && [ "$FP_SHA" = "$S296V4" ] && [ "$FP_SYM" = "S=xdn R=hX C=N2e N=q5e A=Adn X=ZIn G=Ce>oj" ] \
  && ok "E1d --nv 4 still reproduces the v4 2.1.296 row ${S296V4:0:12}…, with no error link resolved" \
  || bad "E1d v4 reproduction: rc=$FP_RC sha='${FP_SHA:0:12}' want '${S296V4:0:12}' sym='$FP_SYM' — $FP_ERR"
# E13 — NEGATIVE, the real 2.1.301 shape: X's module-private helper (`z` here) respelled like the
# router's loop variable (`for(let G of`), nothing else moved. v4 shared X's free names with the
# cluster's numbering, so the two bindings got one placeholder and v4 read CHANGED (the 2026-10-16
# false positive). v5 numbers every name in X within X: same sha.
if mutant xfree 'assert "for(let G of" in s
s = s.replace("let e=z(t)", "let e=G(t)")'; then
  fp "$TMP/xfree.js" 4; v4sha=$FP_SHA
  fp "$TMP/xfree.js"
  grep -qF 'let e=G(t)' "$TMP/xfree.js" && [ "$FP_RC" = 0 ] && [ "$FP_SHA" = "$S296" ] && [ "$FP_SYM" = "S=xdn R=hX C=N2e N=q5e A=Adn X=ZIn G=Ce>oj E=QTt" ] \
    && [ -n "$v4sha" ] && [ "$v4sha" != "$S296V4" ] \
    && ok "E13 compile function's private helper respelled like the router's loop variable (the 2.1.301 shape): v$NV NOT changed (v4 read it CHANGED: ${v4sha:0:12}…)" \
    || bad "E13 free-name collision: v$NV rc=$FP_RC sha='${FP_SHA:0:12}' want '${S296:0:12}' sym='$FP_SYM'; v4 sha='${v4sha:0:12}' (must differ from ${S296V4:0:12}) — $FP_ERR"
fi
# E14-E18 — the error link. v5 numbers X apart from the cluster, so the class the router rethrows
# and the class X throws are tied only by this check; each cell breaks the tie one way.
if mutant rethrowx 's = s.replace("instanceof QTt)throw", "instanceof QTx)throw")'; then
  fp "$TMP/rethrowx.js"
  [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED error link: the rethrown class QTx is neither a class of nor imported by its module' <<<"$FP_ERR" \
    && ok "E14 router rethrows a class its module neither defines nor imports: exit 2 UNRESOLVED error link" \
    || bad "E14 rethrow retargeted: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
fi
# E15 — the sensitivity v5 would lose without the link: X now throws ANOTHER class of its own
# module. Numbered apart, X's text hashes the same (QTy takes QTt's place); only the link sees it.
if mutant throwy 's = s.replace("class QTt extends Error{}", "class QTt extends Error{}class QTy extends Error{}").replace("throw new QTt(", "throw new QTy(")'; then
  fp "$TMP/throwy.js" 4; v4sha=$FP_SHA
  fp "$TMP/throwy.js"
  [ "$(grep -c 'throw new QTy(' "$TMP/throwy.js")" = 1 ] && grep -qF 'throw new QTy(`' "$TMP/throwy.js" \
    && [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED error link: router hX rethrows QTt, which is not the class QTy compile function ZIn throws' <<<"$FP_ERR" \
    && [ -n "$v4sha" ] && [ "$v4sha" != "$S296V4" ] \
    && ok "E15 compile function throws a different class than the router rethrows: exit 2 UNRESOLVED error link (v4 saw it by spelling: ${v4sha:0:12}…)" \
    || bad "E15 thrown class swapped: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR' v4='${v4sha:0:12}'"
fi
# E16 — POSITIVE, the alias path: the router module imports the class under another local name
# (`QTt as Q9`, the `a as b` shape 524 of 2.1.301's 874 router-module imports take). Traced back
# through the alias it is the same class: resolves, same sha.
if mutant alias 's = s.replace("bpr,QTt,ZIn,L3t,ZTt}from", "bpr,QTt as Q9,ZIn,L3t,ZTt}from").replace("instanceof QTt)throw", "instanceof Q9)throw")'; then
  fp "$TMP/alias.js"
  grep -qF 'QTt as Q9,' "$TMP/alias.js" && [ "$FP_RC" = 0 ] && [ "$FP_SHA" = "$S296" ] && [ "$FP_SYM" = "S=xdn R=hX C=N2e N=q5e A=Adn X=ZIn G=Ce>oj E=Q9" ] \
    && ok "E16 router imports the class through an alias (QTt as Q9): link traced, same sha ($FP_SYM)" \
    || bad "E16 aliased import: rc=$FP_RC sha='${FP_SHA:0:12}' sym='$FP_SYM' — $FP_ERR"
fi
{ cat "$TMP/b296.js"; printf '// @bun @bytecode\nclass QTt extends TypeError{}\nexport{QTt};\n'; } > "$TMP/twoclass.js"
fp "$TMP/twoclass.js"
[ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED error link: 2 distinct modules define and export class QTt' <<<"$FP_ERR" \
  && ok "E17 a second module exporting a DIFFERENT class QTt: exit 2 UNRESOLVED (the import is not mapped by guess)" \
  || bad "E17 ambiguous class exporter: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
grep -vxF '// @bun @bytecode' "$TMP/b296.js" > "$TMP/nomark.js"
fp "$TMP/nomark.js"
[ "$(grep -c '@bun @bytecode' "$TMP/nomark.js")" = 0 ] && [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED error link: no bun module markers' <<<"$FP_ERR" \
  && ok "E18 module markers stripped: exit 2 UNRESOLVED error link, never a whole-file guess" \
  || bad "E18 no markers: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
TBASE="$TMP/base.js"

echo "--- G. dispatch caller D (fingerprint v6), on the committed 2.1.316 fixture ---"
GNV=6   # the version the 2.1.316 fixture's row was measured under
S316=$(ledger_sha 2.1.316 $GNV); S316V5=$(ledger_sha 2.1.316 5)
SYM316="S=yPn R=GV C=_Pn N=znt A=kPn D=Qxn X=sor G=X>Bo E=xpe"
QXN='function Qxn(e,n,r,s,h){let y=s.hook_event_name;return n===void 0||!e||GV(n,znt(y,e),ioe.has(y),h,r,"tool_input"in s?s.tool_input:void 0)}'
cp "$FIX316" "$TMP/b316.js"
TBASE="$TMP/b316.js"
fp "$TMP/b316.js" $GNV; F316=$FP_SHA
[ "$FP_RC" = 0 ] && [ -n "$FP_SHA" ] && [ "$FP_SHA" = "$S316" ] && [ "$FP_SYM" = "$SYM316" ] \
  && ok "G1 NULL: 2.1.316 fixture resolves under v$GNV to the ledger's 2.1.316 sha ${S316:0:12}… ($FP_SYM)" \
  || bad "G1 NULL: rc=$FP_RC sha='${FP_SHA:0:12}' want '${S316:0:12}' sym='$FP_SYM' — $FP_ERR"
fp "$TMP/b316.js" 5
[ "$FP_RC" = 0 ] && [ -n "$S316V5" ] && [ "$FP_SHA" = "$S316V5" ] && [ "$FP_SYM" = "${SYM316/ D=Qxn/}" ] \
  && ok "G1b --nv 5 on the same fixture still gives the v5 2.1.316 row ${S316V5:0:12}…, with no dispatch caller resolved" \
  || bad "G1b v5 reproduction: rc=$FP_RC sha='${FP_SHA:0:12}' want '${S316V5:0:12}' sym='$FP_SYM'"
# G2: D is the function getMatchingHooks calls per hook, and its hashed text is the dispatch gate — not the
# predicate C. --raw prints the roles one per line in S,R,C,N,A,D,X order, so D is line 6.
draw=$(python3 "$LIB" --nv $GNV --raw "$TMP/b316.js" 2>/dev/null | sed -n 6p)
[ "$draw" = "$QXN" ] && grep -qF 'return Qxn(un.matcher,ao,$o,s,q)' "$TMP/b316.js" && grep -qF 'return!Qxn(un.matcher,L,void 0,s,q)' "$TMP/b316.js" \
  && [ "$(grep -oE '[A-Za-z_$][A-Za-z0-9_$]*\([A-Za-z_$][A-Za-z0-9_$]*\.matcher,' "$TMP/b316.js" | sed 's/(.*//' | sort -u)" = Qxn ] \
  && ok "G2 D is Qxn, the one function getMatchingHooks calls as \`F(<id>.matcher,\` (twice), and its hashed text is the dispatch gate" \
  || bad "G2 D's hashed text: '${draw:0:120}'"
# G3/G4 — NEGATIVES: a re-pick of D's name, or of D's parameters and local, must not move the sha.
transform drename 'import re
s = re.sub(r"(?<![\w$.])Qxn(?![\w$])", "QQd", s)' || bad "PROBE ERROR G3 rename transform changed nothing"
fp "$TMP/drename.js" $GNV
[ "$FP_RC" = 0 ] && [ "$FP_SHA" = "$S316" ] && [ "$FP_SYM" = "${SYM316/D=Qxn/D=QQd}" ] \
  && ok "G3 dispatch caller renamed (Qxn -> QQd, definition and both calls): same sha, resolved under the new name" \
  || bad "G3 D rename: rc=$FP_RC sha='${FP_SHA:0:12}' sym='$FP_SYM' — $FP_ERR"
if mutant dparams 'i = s.index("function Qxn(e,n,r,s,h){"); j = s.index("}", s.index("void 0", i)) + 1
x = s[i:j]
import re
s = s[:i] + re.sub(r"(?<![\w$.])(e|n|r|s|h|y)(?![\w$])", lambda m: {"e": "t", "n": "o", "r": "i", "s": "a", "h": "c", "y": "l"}[m.group(1)], x) + s[j:]'; then
  fp "$TMP/dparams.js" $GNV
  grep -qF 'function Qxn(t,o,i,a,c){let l=a.hook_event_name;return o===void 0||!t||GV(o,znt(l,t),ioe.has(l),c,i,' "$TMP/dparams.js" \
    && [ "$FP_RC" = 0 ] && [ "$FP_SHA" = "$S316" ] && [ "$FP_SYM" = "$SYM316" ] \
    && ok "G4 D's parameters and local re-picked (e,n,r,s,h,y -> t,o,i,a,c,l): same sha (D's bound names are numbered within D)" \
    || bad "G4 D params: rc=$FP_RC sha='${FP_SHA:0:12}' want '${S316:0:12}' — $FP_ERR"
fi
# G5 — the dispatch call removed from getMatchingHooks: nothing to resolve D from, UNRESOLVED, no sha.
if mutant dnocall 's = s.replace("return Qxn(un.matcher,ao,$o,s,q)", "return!0").replace("return!Qxn(un.matcher,L,void 0,s,q)", "return!1")'; then
  fp "$TMP/dnocall.js" $GNV
  [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED dispatch caller: getMatchingHooks LPn makes 0 distinct' <<<"$FP_ERR" \
    && ok "G5 getMatchingHooks no longer calls D: exit 2 UNRESOLVED dispatch caller, no sha" \
    || bad "G5 no dispatch call: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
fi
# G6 — D's body changes (the `tool===void 0` match-all arm dropped): the sha moves.
if mutant dgate 's = s.replace("return n===void 0||!e||GV(", "return!e||GV(")'; then
  fp "$TMP/dgate.js" $GNV
  [ "$FP_RC" = 0 ] && [ -n "$FP_SHA" ] && [ -n "$F316" ] && [ "$FP_SHA" != "$F316" ] && [ "$FP_SHA" != "$S316" ] \
    && ok "G6 D's \`n===void 0||\` arm dropped: resolves AND changes the sha" \
    || bad "G6 D body: rc=$FP_RC sha='${FP_SHA:0:12}' (must resolve and differ from ${S316:0:12})"
fi
# G7 — the pin: D calls another function where it called the router.
if mutant dpin 's = s.replace("!e||GV(n,znt(y,e)", "!e||GW(n,znt(y,e)")'; then
  fp "$TMP/dpin.js" $GNV
  [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED dispatch caller: Qxn does not call the resolved router GV' <<<"$FP_ERR" \
    && ok "G7 D no longer calls the resolved router: exit 2 UNRESOLVED (the pin)" \
    || bad "G7 pin: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
fi
# G8 — names collide across modules (2.1.316's two-parameter session-label `function Qxn(`): a same-named
# definition in ANOTHER module is not D; a second one in getMatchingHooks' module is ambiguous.
{ printf '// @bun @bytecode\nfunction Qxn(e,n){return e.kind}\n'; cat "$TMP/b316.js"; } > "$TMP/ddecoy.js"
fp "$TMP/ddecoy.js" $GNV
[ "$FP_RC" = 0 ] && [ "$FP_SHA" = "$S316" ] && [ "$FP_SYM" = "$SYM316" ] \
  && ok "G8 a same-named Qxn in another module ahead of the cluster: not picked, same sha" \
  || bad "G8 decoy: rc=$FP_RC sha='${FP_SHA:0:12}' — $FP_ERR"
{ cat "$TMP/b316.js"; printf 'function Qxn(e,n){return e.kind}\n'; } > "$TMP/dtwo.js"
fp "$TMP/dtwo.js" $GNV
[ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q "^UNRESOLVED dispatch caller: 2 \`function Qxn(\` definition(s) in getMatchingHooks' module" <<<"$FP_ERR" \
  && ok "G8b a second Qxn in getMatchingHooks' own module: exit 2 UNRESOLVED, never a guess" \
  || bad "G8b two definitions: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
# G13 — 2.1.329 moved D (with the routing cluster) into another chunk that getMatchingHooks' module
# imports. D is mapped through that unaliased import to the one module that defines and exports it.
python3 - "$TMP/b316.js" "$TMP/dimport.js" "$TMP/dimport2.js" <<'PY2'
import sys
s = open(sys.argv[1], encoding='latin-1').read()
i = s.index('async function LPn(')
moved = s[:i] + 'export{Qxn};\n// @bun @bytecode\nimport{Qxn}from"/$bunfs/root/chunk-c1.js";\n' + s[i:]
open(sys.argv[2], 'w', encoding='latin-1').write(moved)
open(sys.argv[3], 'w', encoding='latin-1').write(moved + '\n// @bun @bytecode\nfunction Qxn(e,n){return e.kind}\nexport{Qxn};\n')
PY2
fp "$TMP/dimport.js" $GNV
[ "$FP_RC" = 0 ] && [ "$FP_SHA" = "$S316" ] && [ "$FP_SYM" = "$SYM316" ] && ! grep -q '^function Qxn(' <(python3 -c "
import sys; s=open(sys.argv[1],encoding='latin-1').read(); print(s[s.rindex('// @bun @bytecode'):])" "$TMP/dimport.js") \
  && ok "G13 D imported by getMatchingHooks' module from the module that defines and exports it (the 2.1.329 shape): same sha" \
  || bad "G13 imported D: rc=$FP_RC sha='${FP_SHA:0:12}' sym='$FP_SYM' — $FP_ERR"
fp "$TMP/dimport2.js" $GNV
[ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED dispatch caller: 2 distinct modules define and export Qxn' <<<"$FP_ERR" \
  && ok "G13b a second module defining and exporting a different Qxn: exit 2 UNRESOLVED, the import is not mapped by guess" \
  || bad "G13b two exporters: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
if mutant dnoimport 's = s.replace("function Qxn(e,n,r,s,h){", "function Qxz(e,n,r,s,h){")'; then
  fp "$TMP/dnoimport.js" $GNV
  [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q "^UNRESOLVED dispatch caller: 0 \`function Qxn(\` definition(s) in getMatchingHooks' module, and it does not import that name" <<<"$FP_ERR" \
    && ok "G13c D neither defined in nor imported by getMatchingHooks' module: exit 2 UNRESOLVED" \
    || bad "G13c no definition: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
fi
# G9 — a second per-hook matcher callee that getMatchingHooks' module neither defines nor imports: every
# callee must be located before the pin picks D (2026-11-21), so an unlocatable one stops resolution.
if mutant dtwocall 's = s.replace("return!Qxn(un.matcher,L,", "return!Qxm(un.matcher,L,")'; then
  fp "$TMP/dtwocall.js" $GNV
  [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q "^UNRESOLVED dispatch caller: 0 \`function Qxm(\` definition(s) in getMatchingHooks' module, and it does not import that name" <<<"$FP_ERR" \
    && ok "G9 getMatchingHooks calls a second matcher function it cannot be traced to: exit 2 UNRESOLVED" \
    || bad "G9 unlocatable second callee: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
fi
# G14 — the 2.1.330 shape: getMatchingHooks also calls a matcher function of its own that does NOT call
# the router (2.1.330 `wot`, a word test of the matcher against REPL / Eval / Poll). D is the one callee
# the pin accepts; the other is getMatchingHooks' selection, located through and not hashed: same sha.
if mutant dprefilter 's = s.replace("return!Qxn(un.matcher,L,void 0,s,q)}", "return!Qxn(un.matcher,L,void 0,s,q)&&!Pqz(un.matcher,L)}").replace("):[]]);", "):[]]);function Pqz(e,o){return(e??\"\").split(/\\W+/).some((r)=>r===o)}", 1)'; then
  fp "$TMP/dprefilter.js" $GNV
  [ "$FP_RC" = 0 ] && [ "$FP_SHA" = "$F316" ] && [ "$FP_SYM" = "$SYM316" ] \
    && ok "G14 a second matcher callee that does not call the router (the 2.1.330 pre-filter shape): D stays Qxn, same sha" \
    || bad "G14 pre-filter callee: rc=$FP_RC sha='${FP_SHA:0:12}' want '${F316:0:12}' sym='$FP_SYM' — $FP_ERR"
fi
# G15 — two callees that both pass the pin: which one is D cannot be told, UNRESOLVED.
if mutant dtwopin 's = s.replace("return!Qxn(un.matcher,L,void 0,s,q)}", "return!Qxn(un.matcher,L,void 0,s,q)&&!Pqz(un.matcher,L)}").replace("):[]]);", "):[]]);function Pqz(e,o){return GV(o,e)}", 1)'; then
  fp "$TMP/dtwopin.js" $GNV
  [ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED dispatch caller: getMatchingHooks LPn makes 2 distinct .* (Pqz,Qxn), 2 of them calling the resolved router GV' <<<"$FP_ERR" \
    && ok "G15 two matcher callees both calling the router: exit 2 UNRESOLVED" \
    || bad "G15 two pinned callees: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
fi
# G10 — D's free names share the cluster's numbering: the event set D reads re-pointed at another binding moves the sha.
if mutant dfree 's = s.replace("ioe.has(y),h,r,", "Ioe.has(y),h,r,")'; then
  fp "$TMP/dfree.js" $GNV
  [ "$FP_RC" = 0 ] && [ -n "$FP_SHA" ] && [ -n "$F316" ] && [ "$FP_SHA" != "$F316" ] \
    && ok "G10 D reads another event set (ioe -> Ioe; C still reads ioe): the sha moves" \
    || bad "G10 D free name: rc=$FP_RC sha='${FP_SHA:0:12}' (must resolve and differ from ${F316:0:12})"
fi
# G11 — the v6 caller locator reads any payload name: C's parameter `e` re-picked as `p` resolves under v6
# (the sha moves: C's names are cluster-numbered) and is UNRESOLVED under v5, whose regex spells `e.`.
if mutant cparam 'i = s.index("function _Pn(e,n,r){"); j = s.index("\n", i)
import re
s = s[:i] + re.sub(r"(?<![\w$.])e(?![\w$])", "p", s[i:j]) + s[j:]'; then
  fp "$TMP/cparam.js" 5; v5rc=$FP_RC
  fp "$TMP/cparam.js" $GNV
  [ "$FP_RC" = 0 ] && grep -q 'C=_Pn' <<<"$FP_SYM" && [ "$v5rc" = 2 ] \
    && ok "G11 C's payload re-picked (e -> p): v$GNV still resolves C=_Pn (v5 exit 2, its regex spells \`e.hook_event_name\`)" \
    || bad "G11 caller payload: v$GNV rc=$FP_RC sym='$FP_SYM' — $FP_ERR; v5 rc=$v5rc"
fi
# G12 — D is never absent: a fixture without getMatchingHooks is UNRESOLVED under v6 (why A/E run under v5).
fp "$FIX" $GNV
[ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED dispatch caller: anchor' <<<"$FP_ERR" \
  && ok "G12 the 2.1.281 fixture (no getMatchingHooks) under v$GNV: exit 2 UNRESOLVED dispatch caller, never a sha without D" \
  || bad "G12 no getMatchingHooks: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
TBASE="$TMP/base.js"

echo "--- B. ledger ---"
rows=$(awk -F'\t' '!/^#/ && $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+$/' "$LEDGER")
bad_rows=$(awk -F'\t' '!/^#/ && $1!="version" && NF>0 && ($1 !~ /^[0-9]+\.[0-9]+\.[0-9]+$/ || $2 !~ /^[0-9a-f]{64}$/ || $5 !~ /^[0-9]+$/ || NF!=5)' "$LEDGER")
[ -n "$rows" ] && [ -z "$bad_rows" ] && ok "every row is <x.y.z> TAB <64-hex> TAB <date> TAB <source> TAB <normalizer version>" || bad "malformed ledger row(s): $bad_rows"
dups=$(cut -f1,5 <<<"$rows" | sort | uniq -d)
[ -z "$dups" ] && ok "one row per (version, normalizer version)" || bad "duplicate version rows: $dups"
[ -n "$S273" ] && [ -n "$S281V1" ] && [ "$S273" != "$S281V1" ] \
  && ok "the 2.1.273 row differs from the 2.1.281 row (the recorded cross-build change the control reproduces; v1)" \
  || bad "ledger lost its v1 2.1.273 / 2.1.281 control rows"
[ -n "$S281" ] \
  && ok "a v$NV baseline row exists for the fixture's build 2.1.281 (latest v$NV row: $(ledger_latest | cut -d' ' -f1))" \
  || bad "no v$NV 2.1.281 row: A1 and every section-D verdict compare against an empty basis"
[ -n "$S296" ] && [ -n "$S296V2" ] && [ "$S296" != "$S296V2" ] \
  && ok "v$NV and v2 rows exist for the 2.1.296 fixture's build, and differ (the compile role is hashed)" \
  || bad "2.1.296 rows: v$NV='${S296:0:12}' v2='${S296V2:0:12}' (both needed, and must differ)"

echo "--- D. section C's own verdicts, against SYNTHETIC version dirs ---"
# The live cell is the one that reds in anger, and on a quiet release cycle it only ever runs
# green — so its red paths are exercised here, on every run, instead of first in production.
live() {  # live <versions-dir> [--record] -> sets LV_RC, LV_OUT
  LV_OUT=$(CC_MRF_NV="$HNV" CC_MRF_ONLY_LIVE=1 CC_VERSIONS_DIR="$1" CC_MRF_LEDGER="$TMP/ledger.tsv" bash "$0" "${@:2}" 2>&1); LV_RC=$?
}
# D's scratch ledger holds the FIXTURE's rows only, never the live tail: D asserts against the
# 2.1.281 fixture, so a live `--record` of any later build must not move D's "latest recorded".
awk -F'\t' '/^#/ || $1=="version" || $1=="2.1.273" || $1=="2.1.281"' "$LEDGER" >"$TMP/ledger.tsv"
cp "$TMP/ledger.tsv" "$TMP/ledger.orig"
mkdir -p "$TMP/v1" "$TMP/v2" "$TMP/v3" "$TMP/v4" "$TMP/v5" "$TMP/v7"
cp "$TMP/base.js" "$TMP/v1/9.9.9"
live "$TMP/v1"
[ "$LV_RC" = 0 ] && grep -q '^OK   9.9.9: routing cluster matches the latest recorded build 2.1.281' <<<"$LV_OUT" && grep -q 'NOTE 9.9.9 is unrecorded' <<<"$LV_OUT" \
  && ok "D1 unrecorded newest build, unchanged cluster: pass + record NOTE" || { bad "D1 rc=$LV_RC (child output below)"; sed "s/^/     | /" <<<"$LV_OUT"; }
cp "$TMP/router1.js" "$TMP/v2/9.9.9"
live "$TMP/v2"
[ "$LV_RC" = 1 ] && grep -q '^FAIL 9.9.9: routing cluster CHANGED vs the latest recorded build 2.1.281' <<<"$LV_OUT" && grep -q '^     [<>]' <<<"$LV_OUT" \
  && ok "D2 unrecorded newest build, ONE token changed: exit 1 CHANGED, with the normalized diff" || { bad "D2 rc=$LV_RC (child output below)"; sed "s/^/     | /" <<<"$LV_OUT"; }
cp "$TMP/router1.js" "$TMP/v3/2.1.281"
live "$TMP/v3"
[ "$LV_RC" = 1 ] && grep -q '^FAIL 2.1.281: routing cluster CHANGED vs its own row' <<<"$LV_OUT" \
  && ok "D3 a RECORDED version whose bytes now hash differently: exit 1 against its own row" || { bad "D3 rc=$LV_RC (child output below)"; sed "s/^/     | /" <<<"$LV_OUT"; }
cp "$TMP/noanchor.js" "$TMP/v4/9.9.9"
live "$TMP/v4"
[ "$LV_RC" = 1 ] && grep -q '^FAIL 9.9.9: routing cluster UNRESOLVED' <<<"$LV_OUT" \
  && ok "D4 newest build whose anchor moved: exit 1 UNRESOLVED (never a pass, never a CHANGED)" || { bad "D4 rc=$LV_RC (child output below)"; sed "s/^/     | /" <<<"$LV_OUT"; }
live "$TMP/v5"
[ "$LV_RC" = 0 ] && grep -q '^SKIP no installed CC build' <<<"$LV_OUT" && grep -q '^0 passed, 0 failed$' <<<"$LV_OUT" \
  && ok "D5 no installed build: SKIP line, zero passes counted (a vacant live cell is not a pass)" || { bad "D5 rc=$LV_RC (child output below)"; sed "s/^/     | /" <<<"$LV_OUT"; }
live "$TMP/v1" --record
r1=$LV_RC; row=$(awk -F'\t' '$1=="9.9.9"' "$TMP/ledger.tsv")
live "$TMP/v1" --record
[ "$r1" = 0 ] && [ "$(cut -f2 <<<"$row")" = "$S281" ] && [ "$(cut -f5 <<<"$row")" = "$NV" ] && [ "$LV_RC" = 2 ] && grep -q 'already recorded' <<<"$LV_OUT" \
  && cmp -s <(head -n -1 "$TMP/ledger.tsv") "$TMP/ledger.orig" \
  && ok "D6 --record appends exactly one row with the resolved sha + normalizer v$NV, refuses a second, touches no other line" \
  || bad "D6 record rc=$r1 row='$row' second rc=$LV_RC"
# D6b-D6d — a failed append is a refusal (exit 2, nothing written), never `recorded` (docs/decisions.md
# 2026-10-21 record-append row). Each ledger is a scratch copy of D's fixture rows.
rec_into() {  # rec_into <ledger> -> LV_RC, LV_OUT for `--record` of $TMP/v1's 9.9.9 into that ledger
  LV_OUT=$(CC_MRF_NV="$HNV" CC_MRF_ONLY_LIVE=1 CC_VERSIONS_DIR="$TMP/v1" CC_MRF_LEDGER="$1" bash "$0" --record 2>&1); LV_RC=$?
}
cp "$TMP/ledger.orig" "$TMP/ro.tsv"; chmod 444 "$TMP/ro.tsv"
if [ -w "$TMP/ro.tsv" ]; then bad "PROBE ERROR D6b cannot make a read-only ledger (running as root?)"; else
  rec_into "$TMP/ro.tsv"
  [ "$LV_RC" = 2 ] && grep -q '^record: append to .* failed' <<<"$LV_OUT" && ! grep -q '^recorded' <<<"$LV_OUT" && cmp -s "$TMP/ro.tsv" "$TMP/ledger.orig" \
    && ok "D6b --record into a read-only ledger: exit 2, 'record: append … failed', no recorded line, ledger unchanged" \
    || { bad "D6b rc=$LV_RC (child output below)"; sed "s/^/     | /" <<<"$LV_OUT"; }
fi
head -c -1 "$TMP/ledger.orig" >"$TMP/unterm.tsv"; cp "$TMP/unterm.tsv" "$TMP/unterm.orig"
rec_into "$TMP/unterm.tsv"
[ "$LV_RC" = 2 ] && grep -q 'does not end in a newline' <<<"$LV_OUT" && ! grep -q '^recorded' <<<"$LV_OUT" && cmp -s "$TMP/unterm.tsv" "$TMP/unterm.orig" \
  && ok "D6c --record into a ledger whose last line has no newline: exit 2 before writing (the row would join that line), ledger unchanged" \
  || { bad "D6c rc=$LV_RC (child output below)"; sed "s/^/     | /" <<<"$LV_OUT"; }
rec_into /dev/null
[ "$LV_RC" = 2 ] && grep -q '^record: append to /dev/null failed' <<<"$LV_OUT" && ! grep -q '^recorded' <<<"$LV_OUT" \
  && ok "D6d --record into a sink that keeps nothing (/dev/null): the append 'succeeds' but the verify refuses, exit 2" \
  || { bad "D6d rc=$LV_RC (child output below)"; sed "s/^/     | /" <<<"$LV_OUT"; }
# D6e — the row write itself fails (fault-injected: only the row-format printf runs under `ulimit -f 0`, SIGXFSZ
# ignored, via BASH_ENV in the child), the ledger writable: exit 2, no `recorded`, ledger byte-identical.
cat >"$TMP/rowfail.env" <<'ENV'
printf() { if [ "${1-}" = '%s\t%s\t%s\t%s\t%s\n' ]; then ( trap '' XFSZ; ulimit -f 0; builtin printf "$@" ); else builtin printf "$@"; fi; }
ENV
cp "$TMP/ledger.orig" "$TMP/rowfail.tsv"
LV_OUT=$(BASH_ENV="$TMP/rowfail.env" CC_MRF_NV="$HNV" CC_MRF_ONLY_LIVE=1 CC_VERSIONS_DIR="$TMP/v1" CC_MRF_LEDGER="$TMP/rowfail.tsv" bash "$0" --record 2>&1); LV_RC=$?
[ "$LV_RC" = 2 ] && grep -q '^record: append to .* failed' <<<"$LV_OUT" && ! grep -q '^recorded' <<<"$LV_OUT" && cmp -s "$TMP/rowfail.tsv" "$TMP/ledger.orig" \
  && ok "D6e --record whose row write fails (row printf under ulimit -f 0): exit 2, no recorded line, ledger unchanged" \
  || { bad "D6e rc=$LV_RC (child output below)"; sed "s/^/     | /" <<<"$LV_OUT"; }
# D7 — the real 2.1.295 shape: the minifier re-picked the cluster's local names (g->h, h->y in
# every function that has them), so the receiver of `...h.hookMatcherFamilyNames` became `...y.`.
# Routing did not move; v1 read that spread receiver as a `.property` and reported CHANGED. The
# rename is simultaneous and cluster-wide, as bun's minifier emits it (`y` is unused in the base),
# so it is binding-preserving. NOT covered: a rename confined to ONE of the five functions that
# collides with another's names — their numbering is cluster-global (see the lib header). The
# compile function X, the one role in another module, numbers its bound names locally (E11).
transform recv 'import re
assert not re.search(r"(?<![\w$])y(?![\w$])", s)
s = re.sub(r"(?<![\w$])(g|h)(?![\w$])", lambda m: {"g": "h", "h": "y"}[m.group(1)], s)' \
  || bad "PROBE ERROR D7 receiver-rename transform changed nothing"
cp "$TMP/ledger.orig" "$TMP/ledger.tsv"   # D6 left a 9.9.9 row; D7 must read 9.9.9 as UNRECORDED
cp "$TMP/recv.js" "$TMP/v7/9.9.9"
live "$TMP/v7"
grep -qF '...y.hookMatcherFamilyNames' "$TMP/recv.js" && ! grep -qF '...h.hookMatcherFamilyNames' "$TMP/recv.js" \
  && [ "$LV_RC" = 0 ] && grep -q '^OK   9.9.9: routing cluster matches the latest recorded build 2.1.281' <<<"$LV_OUT" \
  && ok "D7 receiver-identifier rename alone (locals g->h, h->y; \`...h.\` -> \`...y.\`, the 2.1.295 shape): NOT changed" \
  || { bad "D7 rc=$LV_RC (child output below)"; sed "s/^/     | /" <<<"$LV_OUT"; }

echo "--- H. compiled builds: the lib's build-kind gate (synthetic executables; no installed build read) ---"
# 2026-12-10 (operator pick "Local fake-API differential"): a build compiled ahead of time carries no JavaScript, so
# the lib prints UNMEASURED and exits 4 BEFORE any anchor search, and section C reads that as a named SKIP pointing at
# probe-cc-matcher-routing-live.sh. Only a POSITIVE `aot` verdict (scripts/lib/cc-build-kind.js) does that: js-bundle
# and unknown keep the anchor path, so an unparseable file still reds on a moved anchor. Each synthetic executable
# wraps a section-A fixture (tests/probes/lib/synth-cc-exe.js --prefix), so the cluster's anchors ARE in the bytes:
# only the module table decides.
SYNTH="$REPO/tests/probes/lib/synth-cc-exe.js"
KINDJS="$REPO/scripts/lib/cc-build-kind.js"
AOTLINE='compiled ahead of time — routing fingerprint not readable; measured by tests/probes/probe-cc-matcher-routing-live.sh'
mkdir "$TMP/hx" || { echo "FAIL fixture setup: mkdir $TMP/hx"; exit 1; }
node "$SYNTH" "$TMP/hx/9.9.9" aot --prefix "$TMP/base.js" \
  && node "$SYNTH" "$TMP/hx/js.exe" js-bundle --prefix "$TMP/base.js" \
  && node "$SYNTH" "$TMP/hx/unknown.exe" aot --prefix "$TMP/noanchor.js" \
  && python3 -c 'import sys; p=sys.argv[1]; b=bytearray(open(p,"rb").read()); b[-51]=7; open(p,"wb").write(b)' "$TMP/hx/unknown.exe" \
  || { echo "FAIL fixture setup: synthetic executables (synth-cc-exe.js)"; exit 1; }
# Prove each fixture has the kind its cell names (the 1-byte patch turns the one JavaScript module into a non-JS loader).
hk=$(node "$KINDJS" "$TMP/hx/9.9.9" "$TMP/hx/js.exe" "$TMP/hx/unknown.exe" | cut -f1 | tr '\n' ' ')
[ "$hk" = "aot js-bundle unknown " ] && grep -qF '"PreModelSwitch"&&' "$TMP/hx/9.9.9" \
  && ok "H0 synthetic fixtures classify aot / js-bundle / unknown, and the aot one still holds the cluster's anchors" \
  || { echo "FAIL fixture setup: synthetic executables classify '$hk' (want 'aot js-bundle unknown ')"; exit 1; }
hout=$(python3 "$LIB" "$TMP/hx/9.9.9" 2>"$TMP/hx/err"); hrc=$?
[ "$hrc" = 4 ] && [ -z "$hout" ] && [ "$(cat "$TMP/hx/err")" = "UNMEASURED 9.9.9: $AOTLINE" ] \
  && ok "H1 aot executable (anchors present in its bytes): exit 4, the one UNMEASURED line on stderr, no sha — decided before any anchor search" \
  || bad "H1 aot: rc=$hrc stdout='$hout' stderr='$(head -c 300 "$TMP/hx/err")'"
cp "$TMP/hx/9.9.9" "$TMP/hx/cc-aot.bin"
python3 "$LIB" --norm "$TMP/hx/cc-aot.bin" >/dev/null 2>"$TMP/hx/err"; hrc=$?
[ "$hrc" = 4 ] && [ "$(cat "$TMP/hx/err")" = "UNMEASURED $TMP/hx/cc-aot.bin: $AOTLINE" ] \
  && ok "H2 aot under --norm, at a path not named x.y.z: exit 4, labelled by its path" \
  || bad "H2 aot --norm: rc=$hrc stderr='$(head -c 300 "$TMP/hx/err")'"
fp "$TMP/hx/js.exe"
[ "$FP_RC" = 0 ] && [ -n "$S281" ] && [ "$FP_SHA" = "$S281" ] \
  && ok "H3 js-bundle executable wrapping the 2.1.281 fixture: the anchor path, unchanged — its v$NV sha is the ledger's 2.1.281 row" \
  || bad "H3 js-bundle: rc=$FP_RC sha='${FP_SHA:0:12}' want='${S281:0:12}' err='$FP_ERR'"
fp "$TMP/hx/unknown.exe"
[ "$FP_RC" = 2 ] && [ -z "$FP_SHA" ] && grep -q '^UNRESOLVED ' <<<"$FP_ERR" && ! grep -q 'UNMEASURED' <<<"$FP_ERR" \
  && ok "H4 unknown executable (Bun trailer, no JavaScript module) with a moved anchor: exit 2 UNRESOLVED, never UNMEASURED" \
  || bad "H4 unknown: rc=$FP_RC sha='${FP_SHA:0:12}' err='$FP_ERR'"
# D8 — section C's own reading of an aot newest build: a named SKIP, no OK and no FAIL for it, exit 0.
mkdir "$TMP/v8" || { echo "FAIL fixture setup: mkdir $TMP/v8"; exit 1; }
cp "$TMP/hx/9.9.9" "$TMP/v8/9.9.9"
cp "$TMP/ledger.orig" "$TMP/ledger.tsv"
live "$TMP/v8"
[ "$LV_RC" = 0 ] && grep -q '^SKIP 9\.9\.9: compiled ahead of time — routing fingerprint UNMEASURED (not a pass, not a fail); measured by tests/probes/probe-cc-matcher-routing-live\.sh' <<<"$LV_OUT" \
  && ! grep -qE '^(OK   |FAIL )9\.9\.9' <<<"$LV_OUT" && grep -q '^0 passed, 0 failed$' <<<"$LV_OUT" \
  && ok "D8 section C on an aot newest build: named SKIP pointing at the live probe, no cell counted, exit 0" \
  || { bad "D8 rc=$LV_RC (child output below)"; sed "s/^/     | /" <<<"$LV_OUT"; }

echo "--- V. the live probe's vector fixture agrees with the production selector (jq only, no Claude Code run) ---"
# tests/fixtures/cc/matcher-routing-vectors.json is what probe-cc-matcher-routing-live.sh serves; its `fires` must be
# what BASH_MATCHER_FILTER — lifted from probe-updatedinput-producer-disjointness.sh by the live harness, never
# copied — selects, so the live probe's fixture column and selector column start equal and a live red is about
# Claude Code. V3 is this cell's own negative control.
MRL="$REPO/tests/probes/lib/matcher-routing-live.py"
VEC="$REPO/tests/fixtures/cc/matcher-routing-vectors.json"
DISJ="$REPO/tests/probes/probe-updatedinput-producer-disjointness.sh"
mkdir "$TMP/vx" || { echo "FAIL fixture setup: mkdir $TMP/vx"; exit 1; }
vout=$(python3 "$MRL" expect --vectors "$VEC" --routes-source "$DISJ" --scratch "$TMP/vx" 2>&1); vrc=$?
nvec=$(jq '.vectors | length' "$VEC" 2>/dev/null)
[ "$vrc" = 0 ] && [ -n "$nvec" ] && [ "$nvec" -gt 0 ] && [ "$(grep -c '^AGREE ' <<<"$vout")" = "$nvec" ] \
  && ok "V1 all $nvec vectors: fixture fires/no-fire = routes_bash (BASH_MATCHER_FILTER run by jq)" \
  || { bad "V1 rc=$vrc ($nvec vectors):"; sed 's/^/     | /' <<<"$vout" | grep -v AGREE; }
missing=$(jq -r '(.required_forms - [.vectors[].form])[]' "$VEC" 2>/dev/null | tr '\n' ' ')
nneg=$(jq '[.vectors[] | select(.fires == false)] | length' "$VEC" 2>/dev/null)
nomit=$(jq '[.vectors[] | select(has("matcher") | not)] | length' "$VEC" 2>/dev/null)
[ -z "$missing" ] && [ "${nneg:-0}" -ge 3 ] && [ "${nomit:-0}" -ge 1 ] \
  && ok "V2 the fixture covers every required form ($nneg negative controls, $nomit omitted-matcher vector(s))" \
  || bad "V2 fixture coverage: missing forms '$missing', $nneg negative controls, $nomit omitted"
jq '(.vectors[] | select(.label == "neg-case") | .fires) = true' "$VEC" >"$TMP/vx/flip.json"
vout=$(python3 "$MRL" expect --vectors "$TMP/vx/flip.json" --routes-source "$DISJ" --scratch "$TMP/vx" 2>&1); vrc=$?
[ "$vrc" = 1 ] && [ "$(grep -c '^DISAGREE ' <<<"$vout")" = 1 ] && grep -q '^DISAGREE neg-case matcher="bash" fixture=true selector=false$' <<<"$vout" \
  && ok "V3 negative control: one flipped expectation (neg-case) reds exactly that vector, by name" \
  || { bad "V3 rc=$vrc:"; sed 's/^/     | /' <<<"$vout"; }

echo "--- F. the inert lib's positional binary loader equals its whole-file loader, on the installed builds ---"
# docs/decisions.md 2026-10-21 inert-verdict memory row: the lib reads a binary by position instead of holding it.
# Oracle: the same table logic over a whole-file Buffer (INERT_LOADER=whole). Compared: each build's tables, module
# order, every module's text and metadata (both tables); the newest build's self-verdict and the importer index it
# built (the anchor and importer scans); the verdict between the two newest builds. Metadata is hashed on first read
# (docs/decisions.md 2026-10-24 F2 amendment), and on a linked-bytecode build (a table with flag bit 13, CC 2.1.310+)
# every module's bytecode range runs to the end of one shared ~100 MB payload, so reading every module's metadata
# reads ~127 GB per loader. There the metadata compared is that of the modules the build's self-verdict reads plus a
# fixed sample of 16 spread evenly over the table order (first and last included); the store line counts them.
mapfile -t FB < <(for v in $(installed); do [ -f "$VERSIONS_DIR/$v" ] && echo "$VERSIONS_DIR/$v"; done)
if [ "${#FB[@]}" = 0 ]; then echo "SKIP F no installed binary build; nothing observed"; else
  fout=$(node -e '
const lib = require(process.argv[1]); const crypto = require("crypto");
const H = (s) => crypto.createHash("sha256").update(s).digest("hex"); const builds = process.argv.slice(2);
const under = (mode, f) => { process.env.INERT_LOADER = mode; try { return f(); } finally { delete process.env.INERT_LOADER; } };
const SAMPLE = 16;
const metaNames = (file, st) => { // every module; on a linked build, those the self-verdict reads plus the sample
  if (!st.tables.some((t) => t.flags & lib.HAS_LINKED_BYTECODE_PAYLOAD)) return new Set(st.order);
  const r = lib.verdict(file, file); const out = new Set();
  if (r.o) for (const s of [r.o, r.n]) for (const m of [...s.store.accessed, ...s.code]) out.add(m);
  const n = st.order.length; for (let i = 0; i < SAMPLE && n; i++) out.add(st.order[Math.floor(i * (n - 1) / (SAMPLE - 1))]);
  return out; };
const store = (file) => { const st = lib.openStore(file); const p = [st.kind, st.tables.length, st.tables.map((t) => t.flags).join(","), H(st.order.join("\n"))];
  const mn = metaNames(file, st); p.push("meta " + [...mn].sort().join(" "));
  for (const name of new Set(st.order)) p.push(name + " " + (mn.has(name) ? H(JSON.stringify(st.metas(name))) : "-") + " " + H(st.text(name)));
  return H(p.join("\n")) + " " + st.order.length + " meta " + mn.size; };
const self = (file) => { const r = lib.verdict(file, file); return H(r.lines.join("\n") + JSON.stringify(r.n ? [...r.n.store.importerIdx] : null)) + " exit " + r.code; };
const pair = (a, b) => { const r = lib.verdict(a, b); return H(r.lines.join("\n")) + " exit " + r.code; };
const cmp = (what, f) => { const a = under("whole", f), b = under("positional", f); console.log((a === b ? "SAME " : "DIFF ") + what + " " + b + (a === b ? "" : " vs whole " + a)); };
for (const b of builds) cmp("store " + b.split("/").pop(), () => store(b));
const nb = builds[builds.length - 1]; cmp("self " + nb.split("/").pop(), () => self(nb));
if (builds.length > 1) { const pb = builds[builds.length - 2]; cmp("pair " + pb.split("/").pop() + ">" + nb.split("/").pop(), () => pair(pb, nb)); }
' "$INERT" "${FB[@]}" 2>&1); frc=$?
  nsame=$(grep -c '^SAME ' <<<"$fout"); nwant=$(( ${#FB[@]} + 1 + (${#FB[@]} > 1 ? 1 : 0) ))
  [ "$frc" = 0 ] && [ "$nsame" = "$nwant" ] && ! grep -q '^DIFF ' <<<"$fout" \
    && ok "F1 positional loader = whole-file loader: $nsame/$nwant comparisons identical ($(grep -o '^SAME [a-z]* [^ ]*' <<<"$fout" | cut -d' ' -f2,3 | tr '\n' ';') metadata compared: $(awk '$2=="store" {printf "%s %s/%s;", $3, $7, $5}' <<<"$fout"))" \
    || { bad "F1 rc=$frc, $nsame of $nwant comparisons identical:"; sed 's/^/     | /' <<<"$fout" | cut -c1-200 | head -10; }
fi
fi

echo "--- C. installed builds vs the ledger ---"
NV=${LIVE_NV:-$NV}   # the hermetic sections ran under HNV; section C compares under the current version
mapfile -t BUILDS < <(installed)
if [ "${#BUILDS[@]}" -eq 0 ]; then
  echo "SKIP no installed CC build under $VERSIONS_DIR — live cell NOT run (not a pass)"
else
  read -r LATEST_V LATEST_SHA <<<"$(ledger_latest)"
  NEWEST="${BUILDS[-1]}"
  for v in "${BUILDS[@]}"; do
    want=$(ledger_sha "$v")
    if [ -z "$want" ]; then
      [ "$v" = "$NEWEST" ] || { echo "     $v: unrecorded and not the newest — skipped"; continue; }
      want="$LATEST_SHA"; basis="the latest recorded build $LATEST_V"
    else
      basis="its own row"
    fi
    fp "$VERSIONS_DIR/$v"
    if [ "$FP_RC" = 4 ]; then
      # The lib's positive `aot` verdict (section H): no JavaScript, nothing to hash. Not a pass, not a fail.
      echo "SKIP $v: compiled ahead of time — routing fingerprint UNMEASURED (not a pass, not a fail); measured by tests/probes/probe-cc-matcher-routing-live.sh"
    elif [ "$FP_RC" != 0 ] || [ -z "$FP_SHA" ]; then
      bad "$v: routing cluster UNRESOLVED — ${FP_ERR:-no output}. An anchor moved: re-derive the lib's anchors from the new bundle before trusting any verdict."
    elif [ "$FP_SHA" = "$want" ]; then
      ok "$v: routing cluster matches $basis (${FP_SHA:0:12}…, $FP_SYM)"
      [ "$basis" = "its own row" ] || echo "     NOTE $v is unrecorded — \`bash $0 --record\` adds its row"
    else
      bad "$v: routing cluster CHANGED vs $basis (${want:0:12}… -> ${FP_SHA:0:12}…). Re-derive BASH_MATCHER_FILTER in probe-updatedinput-producer-disjointness.sh against the new routine, then \`bash $0 --record\`. Diff vs the fixture:"
      # The fixture that resolves under NV: v6+ needs getMatchingHooks, which only the 2.1.316 fixture holds.
      fixn=$FIX; [ "$NV" -ge 6 ] && fixn=$FIX316
      diff <(python3 "$LIB" --nv "$NV" --norm "$fixn" | tr ';' '\n') <(python3 "$LIB" --nv "$NV" --norm "$VERSIONS_DIR/$v" | tr ';' '\n') | sed 's/^/     /' | head -30
    fi
  done
fi

echo "---"
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
