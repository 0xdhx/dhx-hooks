#!/usr/bin/env bash
# probe-watch-digest-scan.sh — the HISTORY-DELTA contract of dhx-watch-digest.sh (the banner's
# per-event block). File name kept from the digest-scan era: the scan it pinned is gone.
# Test groups: H (history rows + cursor), A (attendedness), F (failure modes), O (order, --json)
#
# Since cross-repo phase 45.1 plan 14 (D-03, D-19, D-48, D-59, D-73) the banner reads no digest:
# its delta comes from `dhx-watch-history.cjs delta` (DHX_WATCH_HISTORY_CLI), run under a 300 ms
# hard timeout, and it persists the answer's next_cursor to history-cursor.json. These groups pin:
#   H1  rows render in the digest era's two-line shape (prefix by triage_hint, tag · #ref · type,
#       summary cut at 120, coarse relative age), exact bytes; a notice is one `[!]` line first
#   H2  the cursor is written mode 600 under an outer umask 0002 (control: a file the probe creates
#       in the same dir reads 664) and holds exactly the CLI's next_cursor
#   H3  D-48: the first attended cursor write renames pointer.txt to pointer.txt.migrated (byte-
#       equal), never over an existing .migrated; a QW_CELL=1 run touches neither (control)
#   H4  through the REAL CLI: a deleted cursor (pointer retired) answers bootstrap-eof with no rows,
#       and the banner persists that cursor although it prints nothing (the silent path)
#   A1  QW_CELL=1 and CLAUDE_CODE_SESSION_ATTENDED=0 skip the write, render unchanged; attended writes
#   F1  absent CLI, exit 1 (the CLI's unreadable-cursor class, W4-WR-01), exit 2, non-JSON, wrong
#       schema: `history unavailable`, banner exit 0, cursor byte-identical; a null next_cursor
#       (`missing`) keeps the cursor too
#   F2  a CLI sleeping 2 s: `history unavailable (timeout)`, the banner child under 1000 ms, cursor
#       unchanged (D-59)
#   O1  D-19: a fixture auth failure is the health cache's polls_degraded line, and no delta line
#       mentions auth; the inbox blocks precede the delta (D-11 order)
#   O2  --json never runs the CLI (a stub that leaves a marker; text mode leaves it — control), and a
#       digest.jsonl beside the banner is never read: no digest_corrupt, no pointer.txt written
#
# The emitted-line SHAPE is a cross-repo contract (the banner header's INVARIANT block); this probe
# asserts full bytes locally so a regression has a LOCAL signal.
#
# SAFE_FOR_LIVE: yes   (per-test mktemp_state registry with trap cleanup; DHX_WATCH_DIR,
#                       DHX_WATCH_HEALTH_CACHE and DHX_WATCH_HISTORY_CLI pointed at fixtures; H4 runs
#                       the cross-repo CLI READ-ONLY against a fixture dir; no live writes)
set -uo pipefail
# AC-2 (load brief): wall-clock upper bounds below scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
# DHX_WATCH_SURFACER points the probe at a candidate copy (build-probe-mv for a live hook).
SURFACER="${DHX_WATCH_SURFACER:-$REPO/dhx/dhx-watch-digest.sh}"
# The real delta CLI, for H4 only (every other group uses a stub).
REAL_CLI="${DHX_PROBE_HISTORY_CLI:-/home/dhx/repos/cross-repo/scripts/watch/dhx-watch-history.cjs}"
# Attendedness is PINNED, never inherited: a background session exports ATTENDED=0, and an unpinned
# run would report on its runner, not its subject (2026-09-17 lesson). A1 sets the unattended cells.
export CLAUDE_CODE_SESSION_ATTENDED=1
unset QW_CELL
PASS=0
FAIL=0

ok() { echo "OK   $1: $2"; PASS=$((PASS + 1)); }
fail() { echo "FAIL $1: $2"; FAIL=$((FAIL + 1)); }

TEMP_DIRS=()
cleanup() {
  for d in "${TEMP_DIRS[@]}"; do
    [ -d "$d" ] && rm -rf "$d"
  done
}
trap cleanup EXIT

# mktemp_state <out-var> — a fresh state dir, registered for the EXIT trap. Out-var, never
# `S=$(mktemp_state)`: inside $( ) the TEMP_DIRS+= is discarded (tests/probes/README.md, "Fixture
# setup is load-bearing").
mktemp_state() {
  local _out="$1" _fx
  _fx=$(mktemp -d -t watch-history-probe-XXXXXX)
  [[ -n "$_fx" && -d "$_fx" ]] || { echo "FAIL fixture setup: mktemp -d -t failed for a state dir (TMPDIR='${TMPDIR-}')"; exit 1; }
  TEMP_DIRS+=("$_fx")
  printf -v "$_out" '%s' "$_fx"
}

# stub <dir> <rc> <sleep-ms> <stdout-file> — writes <dir>/cli.cjs, a delta CLI stand-in that sleeps,
# prints the file's bytes and exits <rc>. Also leaves <dir>/cli.ran so a caller can tell it ran.
stub() {
  cat > "$1/cli.cjs" <<EOF
const fs = require('fs');
fs.writeFileSync(${1@Q} + '/cli.ran', '1');
setTimeout(() => { process.stdout.write(fs.readFileSync(${4@Q}, 'utf8')); process.exitCode = $2; }, $3);
EOF
}
# doc <file> <status> <cursor-json> <notice-json> <rows-json>
doc() {
  jq -nc --arg s "$2" --argjson c "$3" --argjson n "$4" --argjson r "$5" \
    '{schema: "dhx-watch-history/1", status: $s, rows: $r, next_cursor: $c, notice: $n, counts: null, as_of: "2026-10-22T00:00:00.000Z"}' > "$1"
}

# run_surfacer <fixture-dir> [args…] -> stdout; rc via the RC file (a subshell drops RC=$?).
RC=0
run_surfacer() {
  local d="$1"; shift
  printf '%s' '{"session_id":"probe","source":"startup"}' \
    | LC_ALL=C.UTF-8 DHX_WATCH_DIR="$d" DHX_WATCH_HEALTH_CACHE="${HC:-$d/no-health-cache.json}" \
      DHX_WATCH_HISTORY_CLI="${CLI:-$d/cli.cjs}" bash "$SURFACER" "$@"
  echo $? > "$d/.rc"
}
rc_of() { cat "$1/.rc" 2>/dev/null || echo "?"; }

NOW=$(date +%s)
iso_ago() { date -u -d "@$(( NOW - $1 ))" +%Y-%m-%dT%H:%M:%S.123Z; }
LONG=$(printf 'x%.0s' $(seq 1 130))
ROWS=$(jq -nc --arg t1 "$(iso_ago 7500)" --arg t2 "$(iso_ago 300)" --arg long "$LONG" '[
  {recorded_at: $t1, event_type: "new_comment", row_id: "o-r-12", subject_key: "watch:o/r#12", tag: "gsd-core",
   triage_hint: "maintainer_activity", url: "https://github.com/o/r/issues/12", summary: "@m (MEMBER): please rebase"},
  {recorded_at: $t2, event_type: "label_change", row_id: "o-r-13", subject_key: "watch:o/r#13", tag: null,
   triage_hint: null, url: "", summary: $long}]')
WANT_ROWS="[M] gsd-core · #12 · new_comment
    \"@m (MEMBER): please rebase\" (2h ago)
    unknown · # · label_change
    \"$(printf 'x%.0s' $(seq 1 117))...\" (5m ago)"
CUR='{"generation":"g1","offset":745,"tail":"t1"}'

# ── H1: rows render, exact bytes; a notice is one [!] line ahead of them ──
mktemp_state S
doc "$S/ans.json" ok "$CUR" null "$ROWS"; stub "$S" 0 0 "$S/ans.json"
OUT=$(run_surfacer "$S")
if [ "$OUT" = "$WANT_ROWS" ] && [ "$(rc_of "$S")" = 0 ]; then ok H1.a "two rows, exact bytes (prefix, tag fallback, #ref, 120-char cut, age), exit 0"
else fail H1.a "rows bytes: got $(printf '%q' "$OUT") rc=$(rc_of "$S")"; fi
mktemp_state S
doc "$S/ans.json" cursor_rewritten "$CUR" '"history cursor cursor_rewritten: showing the newest 5 notices and resuming at the end"' "$ROWS"
stub "$S" 0 0 "$S/ans.json"
OUT=$(run_surfacer "$S")
if [ "$OUT" = "[!] history cursor cursor_rewritten: showing the newest 5 notices and resuming at the end
$WANT_ROWS" ] && [ "$(cat "$S/history-cursor.json" 2>/dev/null)" = "$CUR" ]; then
  ok H1.b "a reset-class notice prints as ONE [!] line before the rows; the EOF cursor is persisted"
else fail H1.b "notice: got $(printf '%q' "$OUT") cursor=$(cat "$S/history-cursor.json" 2>/dev/null)"; fi

# ── H2: the cursor file is private (D-73) ──
mktemp_state S
doc "$S/ans.json" ok "$CUR" null '[]'; stub "$S" 0 0 "$S/ans.json"
( umask 0002; run_surfacer "$S" > /dev/null; : > "$S/control-file" )
M=$(stat -c %a "$S/history-cursor.json" 2>/dev/null); C=$(stat -c %a "$S/control-file" 2>/dev/null)
if [ "$M" = 600 ] && [ "$C" = 664 ]; then ok H2.a "history-cursor.json is mode 600 under umask 0002 (control file in the same dir: 664)"
else fail H2.a "modes: cursor=$M control=$C"; fi
if [ "$(cat "$S/history-cursor.json")" = "$CUR" ]; then ok H2.b "the cursor file holds exactly the CLI's next_cursor (one line)"
else fail H2.b "cursor content: $(cat "$S/history-cursor.json")"; fi
if ! grep -q '^\.history-cursor\.' < <(ls -A "$S"); then ok H2.c "no temp file left behind"
else fail H2.c "leftover: $(ls -A "$S")"; fi

# ── H3: D-48 — the first attended cursor write retires pointer.txt ──
mktemp_state S
doc "$S/ans.json" bootstrap-pointer "$CUR" null '[]'; stub "$S" 0 0 "$S/ans.json"
printf '1792637631647000000' > "$S/pointer.txt"
QW_CELL=1 run_surfacer "$S" > /dev/null
if [ -f "$S/pointer.txt" ] && [ ! -e "$S/pointer.txt.migrated" ] && [ ! -e "$S/history-cursor.json" ]; then
  ok H3.a "control: a QW_CELL=1 run touches neither pointer.txt nor the cursor"
else fail H3.a "QW_CELL=1 moved state: $(ls -A "$S")"; fi
run_surfacer "$S" > /dev/null
if [ ! -e "$S/pointer.txt" ] && [ "$(cat "$S/pointer.txt.migrated" 2>/dev/null)" = 1792637631647000000 ] \
   && [ "$(stat -c %a "$S/history-cursor.json" 2>/dev/null)" = 600 ]; then
  ok H3.b "first attended run: cursor 600, pointer.txt gone, pointer.txt.migrated byte-equal to the old pointer"
else fail H3.b "after the attended run: $(ls -A "$S")"; fi
mktemp_state S
doc "$S/ans.json" ok "$CUR" null '[]'; stub "$S" 0 0 "$S/ans.json"
printf 'new' > "$S/pointer.txt"; printf 'old' > "$S/pointer.txt.migrated"
run_surfacer "$S" > /dev/null
if [ "$(cat "$S/pointer.txt.migrated")" = old ] && [ "$(cat "$S/pointer.txt")" = new ]; then
  ok H3.c "an existing pointer.txt.migrated is never overwritten"
else fail H3.c "migrated=$(cat "$S/pointer.txt.migrated") pointer=$(cat "$S/pointer.txt" 2>/dev/null)"; fi

# ── H4: the REAL CLI — a deleted cursor bootstraps at EOF, and the silent banner still persists it ──
if [ -f "$REAL_CLI" ]; then
  mktemp_state S
  mkdir -p "$S/outbox"; : > "$S/outbox/watch.jsonl"; printf 'x' > "$S/pointer.txt.migrated"
  ST=$(node "$REAL_CLI" delta --watch-dir "$S" | jq -r '"\(.status) \(.rows | length)"')
  OUT=$(CLI="$REAL_CLI" run_surfacer "$S")
  if [ "$ST" = "bootstrap-eof 0" ] && [ -z "$OUT" ] && [ "$(rc_of "$S")" = 0 ] \
     && jq -e '.offset == 0' "$S/history-cursor.json" > /dev/null 2>&1; then
    ok H4.a "no cursor, pointer retired: the real CLI answers bootstrap-eof with 0 rows; the banner prints nothing and persists the EOF cursor"
  else fail H4.a "status='$ST' out=$(printf '%q' "$OUT") cursor=$(cat "$S/history-cursor.json" 2>/dev/null)"; fi
  rm -f "$S/history-cursor.json"
  ST=$(node "$REAL_CLI" delta --watch-dir "$S" | jq -r '.status')
  if [ "$ST" = bootstrap-eof ]; then ok H4.b "cursor deleted again: the next run's delta status is bootstrap-eof (the .migrated pointer is never read)"
  else fail H4.b "status after delete: $ST"; fi
else
  fail H4 "the real delta CLI is absent at $REAL_CLI (set DHX_PROBE_HISTORY_CLI)"
fi

# ── A1: attendedness gate — unattended runs render identically and never write ──
for cell in "QW_CELL=1" "CLAUDE_CODE_SESSION_ATTENDED=0"; do
  mktemp_state S
  doc "$S/ans.json" ok "$CUR" null "$ROWS"; stub "$S" 0 0 "$S/ans.json"
  case "$cell" in
    QW_CELL=1) OUT=$(QW_CELL=1 run_surfacer "$S") ;;
    *) OUT=$(CLAUDE_CODE_SESSION_ATTENDED=0 run_surfacer "$S") ;;
  esac
  if [ "$OUT" = "$WANT_ROWS" ] && [ ! -e "$S/history-cursor.json" ]; then ok "A1.$cell" "render unchanged, no cursor written"
  else fail "A1.$cell" "out=$(printf '%q' "$OUT") files=$(ls -A "$S")"; fi
done
mktemp_state S
doc "$S/ans.json" ok "$CUR" null "$ROWS"; stub "$S" 0 0 "$S/ans.json"
run_surfacer "$S" > /dev/null
if [ -f "$S/history-cursor.json" ]; then ok A1.control "attended (ATTENDED=1, no QW_CELL) writes the cursor"
else fail A1.control "attended run wrote no cursor"; fi

# ── F1: every failure is one line, exit 0, and keeps the cursor it holds (residual 14, W4-WR-01) ──
f1() {  # f1 <label> <rc> <answer-file-writer…>
  local label="$1" rc="$2"; shift 2
  mktemp_state S
  printf '%s\n' "$CUR" > "$S/history-cursor.json"; local before; before=$(stat -c '%i %y %s' "$S/history-cursor.json"; cat "$S/history-cursor.json")
  "$@" "$S/ans.json"; stub "$S" "$rc" 0 "$S/ans.json"
  OUT=$(run_surfacer "$S")
  local after; after=$(stat -c '%i %y %s' "$S/history-cursor.json"; cat "$S/history-cursor.json")
  if [ "$OUT" = "history unavailable" ] && [ "$(rc_of "$S")" = 0 ] && [ "$before" = "$after" ]; then
    ok "F1.$label" "\"history unavailable\", exit 0, cursor unchanged"
  else fail "F1.$label" "out=$(printf '%q' "$OUT") rc=$(rc_of "$S") cursor-before=[$before] after=[$after]"; fi
}
w_valid() { doc "$1" ok '{"offset":999}' null "$ROWS"; }
w_garbage() { printf 'not json\n' > "$1"; }
w_schema() { jq -nc '{schema: "dhx-watch-history/2", rows: [], next_cursor: {offset: 1}}' > "$1"; }
f1 exit1 1 w_valid
f1 exit2 2 w_valid
f1 non-json 0 w_garbage
f1 wrong-schema 0 w_schema
mktemp_state S
printf '%s\n' "$CUR" > "$S/history-cursor.json"
doc "$S/ans.json" missing null null '[]'; stub "$S" 0 0 "$S/ans.json"
OUT=$(run_surfacer "$S")
if [ -z "$OUT" ] && [ "$(cat "$S/history-cursor.json")" = "$CUR" ]; then ok F1.null-cursor "status missing (next_cursor null): silent, the existing cursor is kept"
else fail F1.null-cursor "out=$(printf '%q' "$OUT") cursor=$(cat "$S/history-cursor.json")"; fi
mktemp_state S
OUT=$(CLI="$S/does-not-exist.cjs" run_surfacer "$S")
if [ "$OUT" = "history unavailable" ] && [ "$(rc_of "$S")" = 0 ] && [ ! -e "$S/history-cursor.json" ]; then
  ok F1.absent "absent CLI: \"history unavailable\", exit 0, nothing written"
else fail F1.absent "out=$(printf '%q' "$OUT") rc=$(rc_of "$S")"; fi

# ── F2: a slow CLI is cut at 300 ms; the child stays inside the 1000 ms SessionStart budget ──
mktemp_state S
printf '%s\n' "$CUR" > "$S/history-cursor.json"
doc "$S/ans.json" ok '{"offset":999}' null "$ROWS"; stub "$S" 0 2000 "$S/ans.json"
_B1000=$(probe_scaled 1000)
T0=$(date +%s%N); OUT=$(run_surfacer "$S"); MS=$(( ($(date +%s%N) - T0) / 1000000 ))
if [ "$OUT" = "history unavailable (timeout)" ] && [ "$MS" -lt "$_B1000" ] && [ "$(cat "$S/history-cursor.json")" = "$CUR" ] \
   && [ "$(rc_of "$S")" = 0 ]; then
  ok F2 "a CLI sleeping 2 s: \"history unavailable (timeout)\" in ${MS} ms (< ${_B1000}), cursor unchanged"
else fail F2 "out=$(printf '%q' "$OUT") ms=$MS (bound ${_B1000}) cursor=$(cat "$S/history-cursor.json")"; fi

# ── O1: D-19 — auth failures are the health line, never a delta line; inbox precedes the delta ──
mktemp_state S
jq -nc --arg t "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" '{schema_version: 1, computed_at: $t, timer_stale: false, polls_degraded: true, failing_items: []}' > "$S/hc.json"
jq -nc '{schema_version: 1, items: [{id: "o-r-1", url: "https://github.com/o/r/issues/1", tags: ["p"], status: "active",
  action_state: "awaiting_us", snooze_until: null, subject_key: "watch:o/r#1"}]}' > "$S/watchlist.json"
doc "$S/ans.json" ok "$CUR" null "$ROWS"; stub "$S" 0 0 "$S/ans.json"
OUT=$(HC="$S/hc.json" run_surfacer "$S")
FIRST=$(printf '%s\n' "$OUT" | head -n 1)
AFTER_INBOX=$(printf '%s\n' "$OUT" | sed -n '/^\[M\] gsd-core/,$p')
if [ "$FIRST" = "[!] watch polls degraded · last run accomplished nothing (auth failure / rate-limit halt / no items processed)." ] \
   && [ "$AFTER_INBOX" = "$WANT_ROWS" ] && ! grep -qi 'auth' <<<"$AFTER_INBOX"; then
  ok O1.a "polls_degraded renders first; the delta rows are last and carry no auth line"
else fail O1.a "out=$(printf '%q' "$OUT")"; fi
if grep -q '^⚠ Action required (1):' <<<"$OUT" \
   && [ "$(printf '%s\n' "$OUT" | grep -n 'Action required' | cut -d: -f1)" -lt "$(printf '%s\n' "$OUT" | grep -n '^\[M\]' | cut -d: -f1)" ]; then
  ok O1.b "D-11 order: the inbox block precedes the delta"
else fail O1.b "order: $(printf '%q' "$OUT")"; fi

# ── O2: --json never runs the CLI; a digest.jsonl is never read ──
mktemp_state S
doc "$S/ans.json" ok "$CUR" null "$ROWS"; stub "$S" 0 0 "$S/ans.json"
run_surfacer "$S" --json > /dev/null
if [ ! -e "$S/cli.ran" ] && [ ! -e "$S/history-cursor.json" ]; then ok O2.a "--json: the history CLI never ran, no cursor"
else fail O2.a "--json ran the CLI or wrote: $(ls -A "$S")"; fi
run_surfacer "$S" > /dev/null
if [ -e "$S/cli.ran" ]; then ok O2.b "control: text mode does run it"
else fail O2.b "text mode did not run the CLI"; fi
mktemp_state S
printf '%s\n' '{"entry_id":"500","tag":"t","event_type":"new_comment","event_summary":"from the digest","url":"https://github.com/o/r/issues/9"}' '{' > "$S/digest.jsonl"
doc "$S/ans.json" ok "$CUR" null '[]'; stub "$S" 0 0 "$S/ans.json"
OUT=$(run_surfacer "$S")
if [ -z "$OUT" ] && [ ! -e "$S/pointer.txt" ]; then ok O2.c "a digest.jsonl (a row and a corrupt line) is never read: no row, no digest_corrupt, no pointer.txt"
else fail O2.c "out=$(printf '%q' "$OUT") files=$(ls -A "$S")"; fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
