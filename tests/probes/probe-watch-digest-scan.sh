#!/usr/bin/env bash
# probe-watch-digest-scan.sh — the digest SCAN contract of dhx-watch-digest.sh
# Test groups: S (scan logic), R (render), T (system signal)
#
# Split out of the original scaffold probe-watch-digest.sh (2026-09-14), which carried zero
# assertions and was deleted 2026-09-25 (docs/decisions.md "Probe mktemp residual gated" row).
# This file carries the scan contract.
#
# Backs docs/decisions.md 2026-09-14 "watch-digest single jq pass" row. The digest scan was
# rewritten from a per-line double `jq` spawn (>=3,600 processes to surface zero rows) to ONE
# `jq -Rs` pass. These assertions pin the scan's OBSERVABLE contract so the pass can never
# drift from what the old loop rendered: exact stdout bytes for every row class, the
# `digest_corrupt` count, the pointer write, and the boundary cases the exact digit-string
# pointer compare must get right (equality, adjacency, leading zeros, int64 max, 20-digit
# ids, a trailing-newline id, unterminated final lines, pointer 0), and — since 2026-09-19 —
# the pointer-ahead resync (S7): a pointer above every digest id (20 digits, 19 digits above
# int64 max, or a 19-digit future value) moves BACK to the digest max, renders nothing, and
# says so once via `[!] digest_pointer`; a 20-digit id advances the pointer and goes quiet.
# Since 2026-10-02 (A1): the pointer write is skipped when the session is unattended
# (QW_CELL=1 or CLAUDE_CODE_SESSION_ATTENDED="0"); the render is byte-identical either way and
# the next attended run surfaces the same delta.
#
# The emitted-line SHAPE is a cross-repo contract (see the surfacer header's INVARIANT block);
# the cross-repo consumer probe asserts lead tokens by `grep -F`. This probe asserts the full
# rendered bytes locally so a scan regression has a LOCAL signal.
#
# SAFE_FOR_LIVE: yes   (per-test mktemp_state registry with trap cleanup; DHX_WATCH_DIR +
#                       DHX_WATCH_HEALTH_CACHE pointed at the fixture; no live writes)
set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
# DHX_WATCH_SURFACER points the probe at a candidate copy (build-probe-mv for a live hook).
SURFACER="${DHX_WATCH_SURFACER:-$REPO/dhx/dhx-watch-digest.sh}"
# Attendedness is PINNED, never inherited: the surfacer skips its pointer write when
# CLAUDE_CODE_SESSION_ATTENDED="0" or QW_CELL=1, and a background session exports
# ATTENDED=0 — an unpinned run would report on its runner, not its subject (2026-09-17
# lesson). Every group below runs attended; group A1 sets the unattended cells explicitly.
export CLAUDE_CODE_SESSION_ATTENDED=1
unset QW_CELL
PASS=0
FAIL=0

ok() { echo "OK   $1: $2"; PASS=$((PASS + 1)); }
fail() { echo "FAIL $1: $2"; FAIL=$((FAIL + 1)); }

# Temp-dir registry for trap-based cleanup
TEMP_DIRS=()
cleanup() {
  for d in "${TEMP_DIRS[@]}"; do
    [ -d "$d" ] && rm -rf "$d"
  done
}
trap cleanup EXIT

# mktemp_state <out-var> — a fresh state dir, registered for the EXIT trap. Out-var, never
# `S=$(mktemp_state)`: inside $( ) the TEMP_DIRS+= was discarded (every dir leaked, 15 per run)
# and the gate below could not stop the probe (tests/probes/README.md, "Fixture setup is
# load-bearing"; converted 2026-09-25).
mktemp_state() {
  local _out="$1" _fx
  _fx=$(mktemp -d -t watch-digest-probe-XXXXXX)
  [[ -n "$_fx" && -d "$_fx" ]] || { echo "FAIL fixture setup: mktemp -d -t failed for a state dir (TMPDIR='${TMPDIR-}')"; exit 1; }
  TEMP_DIRS+=("$_fx")
  printf -v "$_out" '%s' "$_fx"
}

# run_surfacer <fixture-dir> -> stdout; rc via `last_rc`. Same stdin the dispatcher hands it,
# health cache at a nonexistent path so those sections are inert, watchlist absent unless
# the fixture wrote one. LC_ALL pinned: the surfacer truncates summaries by `${#SUMMARY}`,
# which counts characters under a UTF-8 locale and bytes under C — the S1 quirky row carries
# multibyte characters, so an unpinned locale would move the `...` cut.
# The rc crosses the `OUT=$(run_surfacer …)` subshell through a FILE: a plain `RC=$?` set inside
# it is discarded, so until 2026-10-02 every `"$RC"` assert read the parent's stale 0 and passed
# against a surfacer exiting 7 (close review of the watch-digest attendedness brief, round 1).
RC=0
mktemp_state RC_DIR
RC_FILE="$RC_DIR/rc"
last_rc() { cat "$RC_FILE" 2>/dev/null || printf 'unset'; }
run_surfacer() {
  local out
  out=$(printf '{"session_id":"x","source":"resume"}' \
    | LC_ALL=C.UTF-8 DHX_WATCH_DIR="$1" DHX_WATCH_HEALTH_CACHE="$1/no-health-cache.json" bash "$SURFACER")
  RC=$?
  printf '%s' "$RC" > "$RC_FILE"
  printf '%s' "$out"
}

# row <id-json> <tag> <url> <type> <summary> <triage-json> [<emitted_at>]
row() {
  printf '{"entry_id":%s,"emitted_at":"%s","watchlist_id":"a","url":"%s","tag":"%s","event_type":"%s","event_summary":"%s","event_payload":{},"triage_hint":%s}\n' \
    "$1" "${7-}" "$3" "$2" "$4" "$5" "$6"
}

assert_eq() {  # <group.id> <desc> <expected> <actual>
  if [ "$3" = "$4" ]; then ok "$1" "$2"; else
    fail "$1" "$2"
    printf '     expected: %s\n     actual:   %s\n' "$(printf '%s' "$3" | head -c 400 | tr '\n' '|')" "$(printf '%s' "$4" | head -c 400 | tr '\n' '|')"
  fi
}

# lines <l1> <l2> ... -> the lines joined by newline, no trailing newline. Every rendered
# summary line ends in ONE trailing space ("${SUMMARY}" ${REL} with REL empty), so each
# expected line is its own quoted argument — a bare multi-line string literal loses that
# trailing space to editors that trim whitespace.
lines() { local IFS=$'\n'; printf '%s' "$*"; }

# ── S1: the negative-control fixture — every row class, exact bytes, corrupt count, pointer ──
# 12 physical lines, 9 classes, pointer 100. Order matters: the render is file order.
mktemp_state S1
printf '100' > "$S1/pointer.txt"
{
  row '"98"'  t98  https://github.com/o/r/issues/98  new_comment  "seen 98"            null
  row '"99"'  t99  https://github.com/o/r/issues/99  new_comment  "seen 99"            '"maintainer_activity"'
  row '"100"' t100 https://github.com/o/r/issues/100 state_change "seen 100 == pointer" '"state_transition"'
  printf '\n'
  row null    t1   https://github.com/o/r/issues/1   ack          "ack: t1 -> awaiting_them" null
  printf '{not json\n'
  row '"abc"' t2   https://github.com/o/r/issues/2   new_comment  "garbage id"         null
  row 3.5     t3   https://github.com/o/r/issues/3   new_comment  "float id"           null
  row '"101"' t101 https://github.com/o/r/issues/101 new_comment  "first new"          '"maintainer_activity"'
  # quirky: odd whitespace, key order reversed, unicode + escapes, >120-char summary
  printf '{  "triage_hint" : "system_issue",\t"event_summary":"quirky \\u00e9 \\"q\\" \\/ tab\\there — %s",  "event_type":"label_change" , "tag":"t102","url":"https://github.com/o/r/pull/102",   "watchlist_id":"a","emitted_at":"","entry_id":"102","event_payload":{"k":[1,{"z":null}],"big":1789437635329000006,"f":1.0,"e":1e3}}\n' "$(printf 'x%.0s' $(seq 1 120))"
  row '"104"' t104 https://github.com/o/r/issues/104 state_change "out of order 104 before 103" '"state_transition"'
  row '"103"' t103 https://github.com/o/r/issues/103 new_comment  "no emitted_at"      null
} > "$S1/digest.jsonl"
# emitted_at is empty on every row so the relative-time suffix is deterministic (absent).
EXPECT_S1=$(lines \
  '[!] digest_corrupt · skipped 3 unparseable line(s)' \
  '[M] t101 · #101 · new_comment' \
  '    "first new" ' \
  '[!] t102 · #102 · label_change' \
  '    "quirky é "q" / tab	here — xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx..." ' \
  '[S] t104 · #104 · state_change' \
  '    "out of order 104 before 103" ' \
  '    t103 · #103 · new_comment' \
  '    "no emitted_at" ')
OUT=$(run_surfacer "$S1")
assert_eq S1.a "12-line fixture renders exact bytes (corrupt=3, 4 surfaced in file order, quirky row compacted)" "$EXPECT_S1" "$OUT"
assert_eq S1.b "exit 0" 0 "$(last_rc)"
assert_eq S1.c "pointer advances to max surfaced id (104), not the last row (103)" 104 "$(cat "$S1/pointer.txt")"
# Second run: nothing new, the null-id ack does not re-warn, the pointer is not rewritten.
OUT=$(run_surfacer "$S1")
assert_eq S1.d "second run is silent (null-id ack never re-warns digest_corrupt)" "[!] digest_corrupt · skipped 3 unparseable line(s)" "$OUT"
assert_eq S1.e "pointer unchanged on second run" 104 "$(cat "$S1/pointer.txt")"

# ── S2: pointer-compare boundaries (pointer 100) ──
mktemp_state S2
printf '100' > "$S2/pointer.txt"
{
  row '"100"'  eq   u/100 x "equal to pointer"       null   # dropped
  row '"0100"' eqz  u/100 x "equal, leading zero"    null   # dropped (0100 == 100)
  row '"101"'  adj  u/101 x "pointer plus one"       null   # surfaced
  row '"0099"' lz   u/99  x "leading zero below"     null   # dropped
  row '"0101"' lzu  u/101 x "leading zero above"     null   # surfaced (as 0101; bash -gt sees 101)
  row '"9223372036854775807"' max u/max x "int64 max" null  # surfaced; pointer lands here
  row '"20"'   low  u/20  x "well below"             null   # dropped
} > "$S2/digest.jsonl"
EXPECT_S2=$(lines \
  '    adj · #101 · x' \
  '    "pointer plus one" ' \
  '    lzu · #101 · x' \
  '    "leading zero above" ' \
  '    max · #max · x' \
  '    "int64 max" ')
OUT=$(run_surfacer "$S2")
assert_eq S2.a "equality / adjacency / leading zeros both sides / int64 max" "$EXPECT_S2" "$OUT"
assert_eq S2.b "pointer lands on int64 max" 9223372036854775807 "$(cat "$S2/pointer.txt")"

# ── S3: pointer 0 surfaces everything numeric; id "0" and "000" do not (0 <= 0) ──
mktemp_state S3
printf '0' > "$S3/pointer.txt"
{
  row '"0"'   z   u/0 x "zero"        null
  row '"000"' zz  u/0 x "zero padded" null
  row '"1"'   one u/1 x "one"         null
  row 7       num u/7 x "bare number" null   # a JSON number id is text "7" to the scan
} > "$S3/digest.jsonl"
EXPECT_S3=$(lines \
  '    one · #1 · x' \
  '    "one" ' \
  '    num · #7 · x' \
  '    "bare number" ')
OUT=$(run_surfacer "$S3")
assert_eq S3.a "pointer 0: ids 0/000 dropped, 1 and bare-number 7 surfaced" "$EXPECT_S3" "$OUT"
assert_eq S3.b "pointer -> 7" 7 "$(cat "$S3/pointer.txt")"

# ── S4: id classes that must be CORRUPT (present, not a digit string) vs SILENT (null-ish) ──
mktemp_state S4
printf '100' > "$S4/pointer.txt"
{
  row '"123\n"' nl   u/1 x "trailing newline in id" null   # corrupt (\z anchor); the OLD loop
                                                          # surfaced this via $() newline-strip —
                                                          # accepted divergence, no producer emits it
  row '"12\n3"' inl  u/1 x "internal newline"       null   # corrupt
  row true      tr   u/1 x "boolean true"           null   # corrupt
  row '"1e3"'   exp  u/1 x "exponent string"        null   # corrupt
  row '"-5"'    neg  u/1 x "negative"               null   # corrupt
  row '{"a":1}' obj  u/1 x "object id"              null   # corrupt
  row false     fa   u/1 x "boolean false"          null   # SILENT (// empty)
  row '""'      es   u/1 x "empty string"           null   # SILENT
  printf '{"tag":"absent","url":"u/1","event_type":"x","event_summary":"no entry_id key"}\n'   # SILENT
  printf '42\n'          # valid JSON, not an object: SILENT (old: .entry_id errored -> empty)
  printf '[1,2]\n'       # same
  printf 'null\n'        # same
  row '"200"'   ok   u/200 x "one real row so the block renders" null
} > "$S4/digest.jsonl"
EXPECT_S4=$(lines \
  '[!] digest_corrupt · skipped 6 unparseable line(s)' \
  '    ok · #200 · x' \
  '    "one real row so the block renders" ')
OUT=$(run_surfacer "$S4")
assert_eq S4.a "6 garbage-id shapes counted corrupt; false/\"\"/absent/non-object silent" "$EXPECT_S4" "$OUT"
assert_eq S4.b "pointer -> 200" 200 "$(cat "$S4/pointer.txt")"

# ── S5: record framing — an unterminated final line is invisible, valid or not ──
mktemp_state S5
printf '100' > "$S5/pointer.txt"
{ row '"101"' a u/101 x "terminated" null; printf '{"entry_id":"102","tag":"b","url":"u/102","event_type":"x","event_summary":"NO trailing newline"}'; } > "$S5/digest.jsonl"
OUT=$(run_surfacer "$S5")
assert_eq S5.a "unterminated VALID last line: not surfaced, not corrupt" "$(lines '    a · #101 · x' '    "terminated" ')" "$OUT"
assert_eq S5.b "pointer stops at 101 (never advanced by a half-framed record)" 101 "$(cat "$S5/pointer.txt")"
mktemp_state S5b
printf '100' > "$S5b/pointer.txt"
{ row '"101"' a u/101 x "terminated" null; printf '{"entry_id":"102","tag":"b"'; } > "$S5b/digest.jsonl"
OUT=$(run_surfacer "$S5b")
assert_eq S5.c "unterminated INVALID last line (mid-append): not counted corrupt" "$(lines '    a · #101 · x' '    "terminated" ')" "$OUT"
# Then the append completes: the row is read whole next session.
printf ',"url":"u/102","event_type":"x","event_summary":"now complete"}\n' >> "$S5b/digest.jsonl"
OUT=$(run_surfacer "$S5b")
assert_eq S5.d "completed row surfaces on the next run" "$(lines '    b · #102 · x' '    "now complete" ')" "$OUT"
assert_eq S5.e "pointer -> 102" 102 "$(cat "$S5b/pointer.txt")"

# ── S6: no digest / empty digest / missing pointer ──
mktemp_state S6
OUT=$(run_surfacer "$S6")
assert_eq S6.a "no digest, no pointer, no watchlist: silent" "" "$OUT"
assert_eq S6.b "exit 0" 0 "$(last_rc)"
[ -e "$S6/pointer.txt" ] && fail S6.c "pointer must not be created when nothing surfaced" || ok S6.c "pointer not created when nothing surfaced"
: > "$S6/digest.jsonl"
OUT=$(run_surfacer "$S6")
assert_eq S6.d "empty digest: silent" "" "$OUT"
row '"5"' m u/5 x "missing pointer = 0" null > "$S6/digest.jsonl"
OUT=$(run_surfacer "$S6")
assert_eq S6.e "missing pointer treated as 0: row surfaces" "$(lines '    m · #5 · x' '    "missing pointer = 0" ')" "$OUT"
assert_eq S6.f "pointer created at 5" 5 "$(cat "$S6/pointer.txt")"

# ── S7: pointer AHEAD of every digest id → resync to the digest max, once, no render ──
# decisions.md 2026-09-19 watch-digest residuals row. Measured before choosing this over
# "coerce to 0": pointer 0 on the live digest = 34 s + 217 KB into context; 676 s at 20k lines.
# The three pointer shapes below were all silent-forever on the 2026-09-14 script (jq dropped
# every row; the bash `-le` never ran; the pointer never moved) and a re-render storm on the
# script before it (bash `[` errored twice per row). Now every compare is jq's digit-string one.
s7_fixture() {  # <dir> <pointer> — three rows, out of file order, ids ...0001 ...0003 ...0002
  printf '%s' "$2" > "$1/pointer.txt"
  { row '"1789794047266000001"' a u/1 x one   null
    row '"1789794047266000003"' c u/3 x three null
    row '"1789794047266000002"' b u/2 x two   null; } > "$1/digest.jsonl"
}
mktemp_state S7; s7_fixture "$S7" 99999999999999999999
OUT=$(run_surfacer "$S7")
assert_eq S7.a "20-digit pointer: one [!] digest_pointer line, length-bounded quote, nothing rendered" \
  '[!] digest_pointer · pointer.txt (20 digits, 9999…9999) was ahead of every digest id; resynced to 1789794047266000003' "$OUT"
assert_eq S7.b "pointer resynced to the digest max (…0003, not the last row …0002)" 1789794047266000003 "$(cat "$S7/pointer.txt")"
assert_eq S7.c "rc 0 on the resync (a repaired state is not a failed child)" 0 "$(last_rc)"
OUT=$(run_surfacer "$S7")
assert_eq S7.d "second run after the resync: silent, pointer unchanged" "|1789794047266000003" "$OUT|$(cat "$S7/pointer.txt")"
mktemp_state S7b; s7_fixture "$S7b" 9223372036854775808   # 19 digits, one above int64 max: a length check misses it
OUT=$(run_surfacer "$S7b")
assert_eq S7.e "19 digits above int64 max: resynced (the case a length test misses)" \
  '[!] digest_pointer · pointer.txt (19 digits, 9223…5808) was ahead of every digest id; resynced to 1789794047266000003' "$OUT"
mktemp_state S7c; s7_fixture "$S7c" 1789794047266009999     # a plausible 19-digit FUTURE pointer (hand edit)
OUT=$(run_surfacer "$S7c")
assert_eq S7.f "19-digit future pointer: resynced (bash could compare it; the fault is 'ahead', not 'uncomparable')" \
  '[!] digest_pointer · pointer.txt (19 digits, 1789…9999) was ahead of every digest id; resynced to 1789794047266000003' "$OUT"
mktemp_state S7d; s7_fixture "$S7d" 1789794047266000003     # pointer == max: eq, no notice, no write
OUT=$(run_surfacer "$S7d")
assert_eq S7.g "pointer == digest max: silent, no rewrite" "|1789794047266000003" "$OUT|$(cat "$S7d/pointer.txt")"
mktemp_state S7e; printf '100' > "$S7e/pointer.txt"          # a 20-digit ID: surfaced, becomes the pointer, then quiet
{ row '"101"' a u/101 x "one-oh-one" null; row '"12345678901234567890"' big u/big x "twenty digits" null; } > "$S7e/digest.jsonl"
OUT=$(run_surfacer "$S7e")
assert_eq S7.h "20-digit id: surfaced like any other row" "$(lines '    a · #101 · x' '    "one-oh-one" ' '    big · #big · x' '    "twenty digits" ')" "$OUT"
assert_eq S7.i "20-digit id becomes the pointer (old: bash -gt errored, pointer stuck at 101, storm every session)" 12345678901234567890 "$(cat "$S7e/pointer.txt")"
OUT=$(run_surfacer "$S7e")
assert_eq S7.j "next run under the 20-digit pointer: silent (eq)" "" "$OUT"
mktemp_state S7f; printf '5' > "$S7f/pointer.txt"; : > "$S7f/digest.jsonl"   # no digit-string id at all: no trailer, no write
OUT=$(run_surfacer "$S7f")
assert_eq S7.k "empty digest under a pointer: no trailer, pointer left alone" "|5" "$OUT|$(cat "$S7f/pointer.txt")"

# ── A1: attendedness gate — an unattended run renders but never moves the pointer ──
# Brief 2026-10-02 watch-digest-pointer-burned-by-headless-cells: 9 of 56 digest-delta sessions
# were headless rigs whose stdout nobody read, and each one consumed its delta for good.
a1_fixture() {  # <dir> — pointer 100, two deltas above it
  printf '100' > "$1/pointer.txt"
  { row '"101"' t101 https://github.com/o/r/issues/101 state_change "open -> merged" '"state_transition"'
    row '"102"' t102 https://github.com/o/r/issues/102 new_comment "reply" '"maintainer_activity"'; } > "$1/digest.jsonl"
}
mktemp_state A1; a1_fixture "$A1"
OUT_UNATT=$(CLAUDE_CODE_SESSION_ATTENDED=0 run_surfacer "$A1")
assert_eq A1.a "ATTENDED=0: pointer unchanged (the delta is not consumed)" 100 "$(cat "$A1/pointer.txt")"
assert_eq A1.b "ATTENDED=0: rc 0, render non-empty" "0|yes" "$(last_rc)|$([ -n "$OUT_UNATT" ] && echo yes)"
OUT_ATT=$(run_surfacer "$A1")
assert_eq A1.c "next ATTENDED=1 run surfaces the SAME delta, byte-identical to the unattended render" "$OUT_UNATT" "$OUT_ATT"
assert_eq A1.d "ATTENDED=1: pointer advances to the max (interactive path unchanged)" 102 "$(cat "$A1/pointer.txt")"
assert_eq A1.e "after the attended surface: silent" "" "$(run_surfacer "$A1")"
mktemp_state A1q; a1_fixture "$A1q"
OUT=$(QW_CELL=1 run_surfacer "$A1q")
assert_eq A1.f "QW_CELL=1 (ATTENDED=1): pointer unchanged" 100 "$(cat "$A1q/pointer.txt")"
mktemp_state A1u; a1_fixture "$A1u"
OUT=$(printf '{}' | env -u CLAUDE_CODE_SESSION_ATTENDED DHX_WATCH_DIR="$A1u" DHX_WATCH_HEALTH_CACHE="$A1u/none" bash "$SURFACER")
assert_eq A1.g "ATTENDED unset: fail-OPEN, pointer advances (a vanished signal never pins the pointer)" 102 "$(cat "$A1u/pointer.txt")"
mktemp_state A1v; a1_fixture "$A1v"
OUT=$(CLAUDE_CODE_SESSION_ATTENDED=false run_surfacer "$A1v")
assert_eq A1.h "ATTENDED=false (not the literal 0): advances" 102 "$(cat "$A1v/pointer.txt")"
mktemp_state A1r; s7_fixture "$A1r" 99999999999999999999
OUT=$(CLAUDE_CODE_SESSION_ATTENDED=0 run_surfacer "$A1r")
assert_eq A1.i "ATTENDED=0 + pointer ahead: notice printed, resync deferred (pointer untouched)" \
  '[!] digest_pointer · pointer.txt (20 digits, 9999…9999) was ahead of every digest id; resynced to 1789794047266000003|99999999999999999999' \
  "$OUT|$(cat "$A1r/pointer.txt")"
OUT=$(run_surfacer "$A1r")
assert_eq A1.j "next attended run: same notice, resync performed" \
  '[!] digest_pointer · pointer.txt (20 digits, 9999…9999) was ahead of every digest id; resynced to 1789794047266000003|1789794047266000003' \
  "$OUT|$(cat "$A1r/pointer.txt")"

# ── T1: system signal — a broken jq must stay LOUD (every line counted corrupt), never silent ──
mktemp_state T1
printf '100' > "$T1/pointer.txt"
{ row '"101"' a u/101 x "would surface" null; row '"102"' b u/102 x "would surface" null; } > "$T1/digest.jsonl"
mkdir -p "$T1/bin"; printf '#!/bin/sh\nexit 3\n' > "$T1/bin/jq"; chmod +x "$T1/bin/jq"
OUT=$(printf '{}' | PATH="$T1/bin:$PATH" DHX_WATCH_DIR="$T1" DHX_WATCH_HEALTH_CACHE="$T1/none" bash "$SURFACER"); RC=$?
assert_eq T1.a "jq exits 3: both lines counted corrupt, nothing surfaced" "[!] digest_corrupt · skipped 2 unparseable line(s)" "$OUT"
assert_eq T1.b "pointer untouched" 100 "$(cat "$T1/pointer.txt")"
# Close-review round-1 Q1 finding, discharged in-arc: the old `while read` never saw an
# unterminated last line, so under a broken jq it was not counted either. Count only
# LF-terminated lines.
printf '{"entry_id":"103","tag":"c","url":"u/103","event_type":"x","event_summary":"no LF"}' >> "$T1/digest.jsonl"
OUT=$(printf '{}' | PATH="$T1/bin:$PATH" DHX_WATCH_DIR="$T1" DHX_WATCH_HEALTH_CACHE="$T1/none" bash "$SURFACER"); RC=$?
assert_eq T1.c "jq exits 3 + unterminated last line: still 2, the tail is not a line" "[!] digest_corrupt · skipped 2 unparseable line(s)" "$OUT"
# Round-2 Q1: a tail ending in a NUL byte. `$(tail -c1)` drops a trailing NUL, which made the
# LF check read the file as terminated and count the tail. The byte is now read via od.
printf '\0' >> "$T1/digest.jsonl"
OUT=$(printf '{}' | PATH="$T1/bin:$PATH" DHX_WATCH_DIR="$T1" DHX_WATCH_HEALTH_CACHE="$T1/none" bash "$SURFACER" 2>/dev/null); RC=$?
assert_eq T1.d "jq exits 3 + NUL-ending tail: still 2 (last byte read via od, not \$())" "[!] digest_corrupt · skipped 2 unparseable line(s)" "$OUT"

# ── R1: the scan must not disturb the non-digest blocks (watchlist-derived), D-11 order ──
mktemp_state R1
printf '100' > "$R1/pointer.txt"
{ printf '{not json\n'; row '"101"' t101 https://github.com/o/r/issues/101 new_comment "delta" '"maintainer_activity"'; } > "$R1/digest.jsonl"
printf '{"schema_version":1,"items":[{"id":"o-r-1","url":"https://github.com/o/r/issues/1","tag":"claude-code","status":"active","action_state":"awaiting_us","snooze_until":null,"last_seen_labels":["bug"]},{"id":"o-r-7","url":"https://github.com/o/r/issues/7","tag":"gsd-core","status":"active","action_state":"awaiting_them","last_seen_state":"closed","snooze_until":null}]}' > "$R1/watchlist.json"
EXPECT_R1=$(lines \
  '⚠ Action required (1):' \
  '    claude-code · bug · https://github.com/o/r/issues/1' \
  '      › /dhx:watch ack o-r-1 · snooze o-r-1 8h' \
  '⚠ 1 item(s) closed upstream, still active locally — enable config.auto_close_on_upstream_close to auto-close, or close manually.' \
  '[!] digest_corrupt · skipped 1 unparseable line(s)' \
  '[M] t101 · #101 · new_comment' \
  '    "delta" ')
OUT=$(run_surfacer "$R1")
assert_eq R1.a "action-required -> drift -> corrupt -> delta, in D-11 order, exact bytes" "$EXPECT_R1" "$OUT"

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
