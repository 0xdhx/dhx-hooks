#!/usr/bin/env bash
# probe-session-start-no-watch.sh — the REAL SessionStart dispatcher carries no watch board row, no
# watch-history delta row and never writes watch/history-cursor.json, on a fixture watch dir whose
# watchlist holds inbox rows and whose outbox holds pending notices (brief AC4a; design note F1 + F2,
# operator ruling 2026-11-21: the board and the history copy leave session start, the hub router is the
# outbox's reader of record, opsband toasts recent events from its own read).
# Backs docs/decisions.md 2026-11-21 F1/F2 row.
#
# THE FIXTURE (a watch dir bound READ-WRITE into the sandbox, so a cursor write would land and be seen):
# a watchlist with one awaiting_us row and one PR-ready row, a fresh signals view listing the ready row,
# an outbox of three pending watch notices (one maintainer, two state transitions) recorded minutes ago
# after a history-cursor.json left at the checkpoint (the live file's state when F1 was ruled), and a
# pointer.txt (the old banner renamed it after a cursor write).
# CONTROLS run in the same sandbox and env: [C1] the board itself (dhx-watch-digest.sh text mode) prints
# both inbox blocks for this watchlist; [C2] the history CLI's `recent` verb returns the three notices.
# So "the dispatcher printed none" cannot pass on a fixture that holds nothing. The environment sets
# CLAUDE_CODE_SESSION_ATTENDED=1 and the real history CLI, the two conditions under which the pre-F1
# dispatcher printed the delta and wrote the cursor. Measured against the pre-change tree when this
# probe was written: [2], [4] and [5] red there. [3] stayed green there because that banner advanced
# the cursor past these notices without printing them, so [3]'s matcher carries its own positive
# control (the pre-F1 row shape) instead.
#
# WHAT IT RUNS. `dhx-plugin/plugins/dhx/hooks/session-start.sh` from THIS tree, inside bwrap with `/`
# read-only, a tmpfs /tmp, no network, its own pid namespace — the harness of
# probe-session-start-posture-silent.sh (this tree's dhx/ and scripts/ bound over the delivered tree's).
# A missing or unusable bwrap is a FAIL, not a SKIP.
#
# Run: bash tests/probes/probe-session-start-no-watch.sh
#
# SAFE_FOR_LIVE: yes   (every run is inside bwrap with `/` read-only, a fresh tmpfs /tmp, no network;
#                       the env is `env -i` from an allowlist; the only writable host paths are dirs
#                       under one mktemp root, removed on exit)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (1 sandboxed dispatcher run + 2 control runs, ~3 s)
# SUITE_TIMEOUT: 90
set -uo pipefail
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
_T40=$(probe_scaled 40)

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
DISPATCHER="$REPO/dhx-plugin/plugins/dhx/hooks/session-start.sh"
HISTORY_CLI="${DHX_PROBE_HISTORY_CLI:-/home/dhx/repos/cross-repo/scripts/watch/dhx-watch-history.cjs}"
LIVE_ROOT=/home/dhx/repos/hooks
if source "$REPO/scripts/lib/dhx-delivery.sh" 2>/dev/null; then
  LIVE_ROOT=$(readlink -f "$(dd_live_root /home/dhx/repos/hooks)") || LIVE_ROOT=/home/dhx/repos/hooks
fi
LIVE_DHX=$LIVE_ROOT/dhx
LIVE_SCRIPTS=$LIVE_ROOT/scripts
PASS=0; FAIL=0
ok()   { echo "OK   $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL $1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; FAIL=$((FAIL + 1)); }
finish() { echo; echo "$PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit $?; }

T=$(mktemp -d "${TMPDIR:-/tmp}/dhx-ss-no-watch-XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d under ${TMPDIR:-/tmp}"; exit 1; }
trap 'rm -rf "$T"' EXIT

# The tmpfs over /tmp would hide this tree when it lives under /tmp (a clone in $TMPDIR); re-binding
# it read-only at its own path restores the view a run from anywhere else gets through `/`, nothing more.
BW=(bwrap --unshare-net --unshare-pid --die-with-parent --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp
    --ro-bind "$REPO" "$REPO")
if ! command -v bwrap >/dev/null 2>&1 || ! "${BW[@]}" true 2>/dev/null; then
  fail "capability: bwrap cannot build the read-only / no-network sandbox with the flags every run uses" \
       "this probe runs nothing without it, so it is a FAIL, not a SKIP"
  finish
fi
[ -d "$LIVE_DHX" ] && [ -d "$LIVE_SCRIPTS" ] \
  || { echo "FAIL fixture setup: the delivered tree $LIVE_ROOT has no dhx/ or scripts/"; exit 1; }
[ -f "$HISTORY_CLI" ] || { echo "FAIL fixture setup: the history CLI is absent at $HISTORY_CLI (set DHX_PROBE_HISTORY_CLI)"; exit 1; }

# ── The fixture watch dir ──
mkdir -p "$T/home" "$T/cache" "$T/watch/outbox" || { echo "FAIL fixture setup: fixture dirs under $T"; exit 1; }
NOW=$(date +%s)
iso() { date -u -d "@$(( NOW - $1 ))" +%Y-%m-%dT%H:%M:%S.123Z; }
jq -n --arg t "$(iso 600)" '{schema_version: 1, items: [
  {id: "nw-act", url: "https://github.com/o/r/issues/1", tags: ["probe"], status: "active",
   action_state: "awaiting_us", snooze_until: null, cadence_hours: 24, last_seen_labels: ["bug"], last_checked_at: $t},
  {id: "nw-pr", url: "https://github.com/o/r/issues/2", tags: ["probe"], status: "active",
   action_state: "awaiting_them", pr_eligible: true, snooze_until: null, cadence_hours: 24, last_seen_labels: ["approved"],
   last_checked_at: $t, subject_key: "watch:o/r#2"}]}' > "$T/watch/watchlist.json" \
  && jq -n --arg gen "$(iso 60)" --arg stale "$(date -u -d "@$(( NOW + 86400 ))" +%Y-%m-%dT%H:%M:%S.000Z)" '{schema: "dhx-signals-view/1",
  schema_minor: 0, run_id: "run-probe", generated_at: $gen, stale_after: $stale, passes: 1, degraded: false, watch: "loaded",
  items: {}, by_subject: {"watch:o/r#2": {entries: [], next_action: {kind: "upstream_pr", state: null, condition: null,
  handles: [], act_handle: null, command: "/dhx:upstream pr https://github.com/o/r/issues/2", reason: null, caveat: null,
  text: "/dhx:upstream pr https://github.com/o/r/issues/2"}}}}' > "$T/watch/signals-view.json" \
  || { echo "FAIL fixture setup: watchlist / view"; exit 1; }
notice() {  # <id> <ago-seconds> <event_type> <triage_hint> <body>
  jq -nc --arg id "$1" --arg at "$(iso "$2")" --arg type "$3" --arg hint "$4" --arg body "$5" '{schema: "dhx-hub-event/1",
    schema_minor: 3, event_id: $id, producer: "watch", source_repo: "cross-repo", kind: "notice", transition: "fired",
    recorded_at: $at, subject: "watch:o/r#1", pointer: {handle: "nw-act", url: "https://github.com/o/r/issues/1"},
    title: ("o/r#1 " + $type), body: $body, body_untrusted: true, severity: "normal", actor: "human", repo: "cross-repo",
    dedupe_key: $id, group_key: "watch:o/r#1", epoch_start: $at, provenance: [],
    src: {upstream: {event_type: $type, row_id: "nw-act"}}, tag: "probe", triage_hint: $hint}'
}
jq -nc --arg at "$(iso 86000)" '{schema: "dhx-hub-checkpoint/1", schema_minor: 0, producer: "watch", recorded_at: $at,
    reason: "first-deploy", src: {watchlist_computed_at: $at}, entries: []}' > "$T/watch/outbox/watch.jsonl" \
  || { echo "FAIL fixture setup: outbox checkpoint"; exit 1; }
# A cursor left at the checkpoint, as the live one was left on 2026-11-18: the pre-F1 banner would print
# every notice after it and advance it.
FOLD="$(dirname "$HISTORY_CLI")/../lib/hub-outbox-fold.cjs"
node -e 'const FO = require(process.argv[1]); process.stdout.write(JSON.stringify(FO.readOutboxDelta(process.argv[2], null).next_cursor) + "\n")' \
  "$FOLD" "$T/watch/outbox/watch.jsonl" > "$T/watch/history-cursor.json" && jq -e '.offset > 0' "$T/watch/history-cursor.json" >/dev/null \
  || { echo "FAIL fixture setup: history-cursor.json from $FOLD"; exit 1; }
CURSOR_BEFORE=$(stat -c '%i %s %Y' "$T/watch/history-cursor.json"; cat "$T/watch/history-cursor.json")
{ notice nwevt00000000000000000001 300 new_comment maintainer_activity 'probe-maint-comment'
  notice nwevt00000000000000000002 200 state_change state_transition 'probe-state-one'
  notice nwevt00000000000000000003 100 state_change state_transition 'probe-state-two'
} >> "$T/watch/outbox/watch.jsonl" && [ "$(wc -l < "$T/watch/outbox/watch.jsonl")" = 4 ] \
  || { echo "FAIL fixture setup: outbox"; exit 1; }
printf '1\n' > "$T/watch/pointer.txt" || { echo "FAIL fixture setup: pointer.txt"; exit 1; }

STDIN='{"session_id":"probe-no-watch","transcript_path":"/tmp/probe-home/t.jsonl","cwd":"/tmp/probe-work","hook_event_name":"SessionStart","source":"startup"}'
# sandboxed <out> <cmd…> — runs cmd in the sandbox with the fixture env; prints its rc
sandboxed() {
  local out=$1; shift
  printf '%s' "$STDIN" | timeout "$_T40" "${BW[@]}" \
    --ro-bind "$REPO/dhx" "$LIVE_DHX" --ro-bind "$REPO/scripts" "$LIVE_SCRIPTS" \
    --bind "$T/home" /tmp/probe-home --bind "$T/cache" /tmp/probe-cache --bind "$T/watch" /tmp/probe-watch \
    --dir /tmp/probe-work --chdir /tmp/probe-work \
    /usr/bin/env -i PATH="$PATH" HOME=/tmp/probe-home TMPDIR=/tmp LANG=C.UTF-8 USER="${USER:-probe}" \
      DHX_WATCH_DIR=/tmp/probe-watch DHX_WATCH_HEALTH_CACHE=/tmp/probe-home/no-health-cache.json \
      DHX_HOOKS_CACHE_DIR=/tmp/probe-cache DHX_KM_ACCEPTANCE_DISABLE=1 \
      CLAUDE_CODE_SESSION_ATTENDED=1 DHX_WATCH_HISTORY_CLI="$HISTORY_CLI" \
      "$@" > "$out" 2> "$out.err"
  echo $?
}

# ── CONTROLS: the fixture holds a board and pending events ──
sandboxed "$T/c1.out" bash "$LIVE_DHX/dhx-watch-digest.sh" >/dev/null
if grep -q '^⚠ Action required (1):' "$T/c1.out" && grep -q '^✔ Ready for your PR (1):' "$T/c1.out"; then
  ok "[C1] CONTROL: the board, run directly on this watch dir, prints both inbox blocks"
else fail "[C1] CONTROL: the board prints both inbox blocks" "stdout: $(head -c 300 "$T/c1.out") err: $(head -c 200 "$T/c1.out.err")"; fi
sandboxed "$T/c2.out" node "$HISTORY_CLI" recent --watch-dir /tmp/probe-watch >/dev/null
if [ "$(jq -r '[.rows[].summary] | join(",")' "$T/c2.out" 2>/dev/null)" = 'probe-maint-comment,probe-state-one,probe-state-two' ]; then
  ok "[C2] CONTROL: the history CLI's recent read finds the three pending notices"
else fail "[C2] CONTROL: recent finds the pending notices" "stdout: $(head -c 400 "$T/c2.out") err: $(head -c 200 "$T/c2.out.err")"; fi

# ── The dispatcher on the same watch dir ──
rc=$(sandboxed "$T/d.out" bash "$DISPATCHER")  # mkdir-gate: prints the run's rc, never a path
TM="$T/cache/session-start-timing"
if [ "$rc" = 0 ] && [ -s "$TM/drift-dark.log" ]; then
  ok "[1] the dispatcher exits 0 and ran to its last child (drift-dark timing sample written)"
else
  fail "[1] the dispatcher ran to its last child" "rc=$rc samples: $(ls "$TM" 2>/dev/null | tr '\n' ' ') err: $(head -c 300 "$T/d.out.err")"
  fail "[2]-[5] not judged: an absence over a dispatcher that did not run would pass vacuously"
  finish
fi
if ! grep -qE 'Action required|Ready for your PR|/dhx:watch (ack|snooze)|nw-act|nw-pr' "$T/d.out"; then
  ok "[2] its stdout carries no watch board row"
else fail "[2] no watch board row" "$(grep -hE 'Action required|Ready for your PR|nw-' "$T/d.out" | head -3)"; fi
DELTA_RE='^(\[M\] |\[S\] |\[!\] | {4})\S.* · #\S* · \S+|probe-(maint|state)|history (unavailable|cursor)'
# The matcher itself must see the pre-F1 row shape (dhx-watch-digest.sh HIST_RENDER), or [3] could not red.
[ "$(printf '%s\n' '[M] probe · #1 · new_comment' '    "probe-maint-comment" (5m ago)' | grep -cE "$DELTA_RE")" = 2 ] \
  || { echo "FAIL fixture setup: the delta matcher does not see the pre-F1 row shape"; exit 1; }
if ! grep -qE "$DELTA_RE" "$T/d.out"; then
  ok "[3] its stdout carries no [M]/[S] history delta row and no history notice"
else fail "[3] no history delta row" "$(grep -hE '\[M\]|\[S\]|probe-|history' "$T/d.out" | head -3)"; fi
if [ "$(stat -c '%i %s %Y' "$T/watch/history-cursor.json"; cat "$T/watch/history-cursor.json")" = "$CURSOR_BEFORE" ] \
   && ! grep -q '^\.history-cursor\.' < <(ls -A "$T/watch") \
   && [ -f "$T/watch/pointer.txt" ] && [ ! -e "$T/watch/pointer.txt.migrated" ]; then
  ok "[4] it wrote no history-cursor.json (the stale one byte- and inode-identical, no temp one) and left pointer.txt, in an attended env"
else fail "[4] no cursor written" "watch dir: $(ls -A "$T/watch" | tr '\n' ' ')"; fi
if [ ! -e "$TM/watch-digest.log" ]; then
  ok "[5] the watch-digest child no longer runs (no timing sample for it)"
else fail "[5] watch-digest no longer runs" "samples: $(ls "$TM" | tr '\n' ' ')"; fi

finish
