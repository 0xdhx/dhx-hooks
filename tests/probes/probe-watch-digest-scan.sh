#!/usr/bin/env bash
# probe-watch-digest-scan.sh — dhx-watch-digest.sh reads and writes NO watch history (design note F1 +
# F2, operator ruling 2026-11-21: the history delta and history-cursor.json retired; the hub router is
# the outbox's reader of record and opsband toasts recent events from its own `recent` read). File name
# kept from the digest-scan era.
# Test groups: N (no history), S (stdin envelope), O (order, --json, no digest)
#   N1  text mode, with a stub history CLI whose answer carries rows, a notice and a next_cursor:
#       stdout is the board alone (no row, no `[!]` notice, no `history unavailable`), the CLI never
#       ran, no history-cursor.json (nor a temp one) is written, a stale cursor stays byte- and
#       inode-identical, pointer.txt is neither read away nor renamed — attended and unattended alike;
#       control: the stub, run directly, does leave its marker and print its rows
#   N2  an absent history CLI changes nothing: no `history unavailable` line, exit 0
#   S1  text mode drains a piped stdin (a 256 KiB writer under pipefail exits 0, no SIGPIPE)
#   O1  D-19: a fixture auth failure is the health cache's polls_degraded line, first, then the inbox
#   O2  --json never runs the CLI and writes nothing; a digest.jsonl beside the board is never read
#
# The emitted-line SHAPE of the board is a cross-repo contract (the header's INVARIANT block); this
# probe asserts full bytes locally so a regression has a LOCAL signal.
#
# SAFE_FOR_LIVE: yes   (per-test mktemp_state registry with trap cleanup; DHX_WATCH_DIR,
#                       DHX_WATCH_HEALTH_CACHE and DHX_WATCH_HISTORY_CLI pointed at fixtures; no live writes)
set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
# DHX_WATCH_SURFACER points the probe at a candidate copy (build-probe-mv for a live hook).
SURFACER="${DHX_WATCH_SURFACER:-$REPO/dhx/dhx-watch-digest.sh}"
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
CUR='{"generation":"g1","offset":745,"tail":"t1"}'
WL_INBOX=$(jq -nc '{schema_version: 1, items: [{id: "o-r-1", url: "https://github.com/o/r/issues/1", tags: ["p"], status: "active",
  action_state: "awaiting_us", snooze_until: null, subject_key: "watch:o/r#1"}]}')
WANT_BOARD='⚠ Action required (1):
    p · https://github.com/o/r/issues/1
      › /dhx:watch ack o-r-1 · snooze o-r-1 8h'

# ── N1: no history read, no cursor write, attended and unattended ──
for att in 1 0; do
  mktemp_state S
  printf '%s\n' "$WL_INBOX" > "$S/watchlist.json"
  doc "$S/ans.json" ok "$CUR" '"history cursor reset: showing the newest 5"' "$ROWS"; stub "$S" 0 0 "$S/ans.json"
  printf '%s\n' '{"generation":"old","offset":1,"tail":"x"}' > "$S/history-cursor.json"; printf '9\n' > "$S/pointer.txt"
  BEFORE=$(stat -c '%i %s %Y' "$S/history-cursor.json" "$S/pointer.txt"; cat "$S/history-cursor.json" "$S/pointer.txt")
  OUT=$(CLAUDE_CODE_SESSION_ATTENDED=$att run_surfacer "$S")
  AFTER=$(stat -c '%i %s %Y' "$S/history-cursor.json" "$S/pointer.txt"; cat "$S/history-cursor.json" "$S/pointer.txt")
  if [ "$OUT" = "$WANT_BOARD" ] && [ "$(rc_of "$S")" = 0 ]; then ok "N1.a.att$att" "stdout is the board alone: no history row, notice or unavailable line"
  else fail "N1.a.att$att" "out=$(printf '%q' "$OUT") rc=$(rc_of "$S")"; fi
  if [ ! -e "$S/cli.ran" ]; then ok "N1.b.att$att" "the history CLI never ran"
  else fail "N1.b.att$att" "the CLI ran"; fi
  if [ "$BEFORE" = "$AFTER" ] && [ ! -e "$S/pointer.txt.migrated" ] && ! grep -q '^\.history-cursor\.' < <(ls -A "$S"); then
    ok "N1.c.att$att" "the stale cursor and pointer.txt are byte- and inode-identical; no temp cursor, no .migrated"
  else fail "N1.c.att$att" "files=$(ls -A "$S" | tr '\n' ' ')"; fi
done
mktemp_state S
OUT=$(rm -f "$S/history-cursor.json"; printf '%s\n' "$WL_INBOX" > "$S/watchlist.json"; doc "$S/ans.json" ok "$CUR" null "$ROWS"; stub "$S" 0 0 "$S/ans.json"; run_surfacer "$S")
if [ ! -e "$S/history-cursor.json" ]; then ok N1.d "no cursor file exists: none is created"
else fail N1.d "created $(cat "$S/history-cursor.json")"; fi
CTL=$(node "$S/cli.cjs")
if [ -e "$S/cli.ran" ] && grep -q '"triage_hint":"maintainer_activity"' <<<"$CTL"; then ok N1.control "the stub, run directly, leaves its marker and prints rows (N1.b's absence is the surfacer's)"
else fail N1.control "stub inert: $(printf '%q' "$CTL")"; fi

# ── N2: an absent CLI changes nothing ──
mktemp_state S
printf '%s\n' "$WL_INBOX" > "$S/watchlist.json"
OUT=$(CLI="$S/no-such-cli.cjs" run_surfacer "$S")
if [ "$OUT" = "$WANT_BOARD" ] && [ "$(rc_of "$S")" = 0 ]; then ok N2 "absent history CLI: the board alone, no 'history unavailable', exit 0"
else fail N2 "out=$(printf '%q' "$OUT") rc=$(rc_of "$S")"; fi

# ── S1: a piped stdin is drained ──
mktemp_state S
( set -o pipefail; head -c 262144 /dev/zero | DHX_WATCH_DIR="$S" DHX_WATCH_HEALTH_CACHE="$S/none.json" bash "$SURFACER" > /dev/null; echo $? > "$S/.rc" )
if [ "$(rc_of "$S")" = 0 ]; then ok S1 "a 256 KiB piped stdin is drained: the writer's pipeline exits 0"
else fail S1 "pipeline rc=$(rc_of "$S")"; fi

# ── O1: D-19 — auth failures are the health line, first; the inbox follows ──
mktemp_state S
jq -nc --arg t "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" '{schema_version: 1, computed_at: $t, timer_stale: false, polls_degraded: true, failing_items: []}' > "$S/hc.json"
printf '%s\n' "$WL_INBOX" > "$S/watchlist.json"
OUT=$(HC="$S/hc.json" run_surfacer "$S")
if [ "$OUT" = "[!] watch polls degraded · last run accomplished nothing (auth failure / rate-limit halt / no items processed).
$WANT_BOARD" ]; then
  ok O1 "polls_degraded renders first, then the inbox block, and nothing after it"
else fail O1 "out=$(printf '%q' "$OUT")"; fi

# ── O2: --json never runs the CLI; a digest.jsonl is never read ──
mktemp_state S
doc "$S/ans.json" ok "$CUR" null "$ROWS"; stub "$S" 0 0 "$S/ans.json"
run_surfacer "$S" --json > /dev/null
if [ ! -e "$S/cli.ran" ] && [ ! -e "$S/history-cursor.json" ]; then ok O2.a "--json: the history CLI never ran, no cursor"
else fail O2.a "--json ran the CLI or wrote: $(ls -A "$S")"; fi
mktemp_state S
printf '%s\n' '{"entry_id":"500","tag":"t","event_type":"new_comment","event_summary":"from the digest","url":"https://github.com/o/r/issues/9"}' '{' > "$S/digest.jsonl"
OUT=$(run_surfacer "$S")
if [ -z "$OUT" ] && [ ! -e "$S/pointer.txt" ]; then ok O2.b "a digest.jsonl (a row and a corrupt line) is never read: no row, no digest_corrupt, no pointer.txt"
else fail O2.b "out=$(printf '%q' "$OUT") files=$(ls -A "$S")"; fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
