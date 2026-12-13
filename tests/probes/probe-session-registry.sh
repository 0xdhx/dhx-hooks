#!/usr/bin/env bash
# probe-session-registry.sh
#
# Regression probe for the alive-session recovery registry producers:
#   dhx/dhx-session-registry-prompt.sh (UserPromptSubmit — first-turn backfill,
#     the live producer as of the 2026-06-09 fix),
#   dhx/dhx-session-registry-start.sh  (SessionStart — RETIRED from the manifest
#     2026-06-09; archived + still schema-asserted here as the row-shape source),
#   dhx/dhx-session-registry-end.sh    (SessionEnd — soft last-seen hint).
#
# Invariants (per the ratified contract,
#   ~/repos/cross-repo/.planning/backlog/2026-06-08-alive-session-recovery-registry.md):
#   1. start hook appends a 9-field TSV row:
#        <iso_ts>\tstart\t<uuid>\t<instance>\t<slug>\t<repo>\t<tmux_session>\t<tmux_window>\t<pane_id>
#      with uuid<-session_id, instance<-CLAUDE_CONFIG_DIR .../instances/<x>/, slug<-cwd /->-,
#      repo<-cwd basename, tmux fields<-ONE combined display-message call.
#   2. uuid falls back to basename(transcript_path .jsonl) when session_id absent.
#   3. no $TMUX => tmux fields empty, row still 9 NF (not an error).
#   4. fail-open: unparseable JSON => exit 0, no row.
#   5. end hook appends a 3-field row: <iso_ts>\tend\t<uuid>.
#   6. concurrent appends are atomic (O_APPEND, rows < PIPE_BUF) — N parallel
#      starts => N intact 9-field rows, zero interleave/corruption.
#   7. registry path is literal $HOME/.claude/... (NOT $CLAUDE_CONFIG_DIR) so all
#      CCS instances share one file — asserted by driving the hook with a temp $HOME
#      and confirming the row lands under it.
#   --- backfill producer (dhx-session-registry-prompt.sh, 2026-06-09) ---
#   8. backfill writes the SAME 9-field start-row schema on a user turn, deriving
#      instance/slug/repo/tmux identically to registry-start.
#   9. backfill reads FLAT .cwd (NOT .workspace.current_dir — live-probed 2026-06-09);
#      a payload carrying only the nested field falls back to PWD.
#  10. idempotent: a second turn for an already-registered uuid is a no-op (one row
#      per uuid); the idempotency key is the WHOLE uuid field (trailing-tab anchored,
#      so uuid-X does not collapse uuid-XY).
#  11. one-session-many-uuids: a turn under a NEW uuid appends a distinct row (the
#      raison d'être of the fix — bind to the uuid current when a human types).
#  12. subagent guard: a transcript_path under /subagents/ never registers.
#  13. backfill fail-open: unparseable JSON => exit 0, no row.
#  14. schema coexistence: the backfill honors a `start` row already written by
#      registry-start (shared row schema => no duplicate across the producer swap).
#  15. pane-walk fallback (2026-06-15): with $TMUX absent, the backfill resolves
#      the pane by matching a /proc ancestor against `tmux list-panes -a` pane_pids
#      and writes the resolved session/window/pane coords (was blank) — the
#      coord-less-row fix recover's frozen-screen join consumes. MUTUALLY EXCLUSIVE
#      with invariant 1's display-message path (ONE tmux call max per turn).
#  16. kill-switch: DHX_REGISTRY_SKIP_PANE_BACKFILL=1 disables the pane-walk =>
#      status-quo blank coords AND no `list-panes` call (runtime-reversible).
#  17. the end hook writes NOTHING outside the registry. The 2026-09-18 end-reason
#      sidecar ($HOME/.cache/dhx/session-end-reasons.tsv) was retired 2026-10-02
#      once its reason->continuation answer landed in HP-042; this guard keeps it
#      retired. A positive control (the registry row IS written) keeps it from
#      passing vacuously.
#   --- detached fdatasync after each append (2026-10-05 ruling, HP-079) ---
#  18. both producers launch exactly one `sync -d <registry>` after an append, and
#      the prompt hook none on an idempotent (already-registered) turn.
#  19. the off switch: the sentinel $HOME/.claude/dhx-registry-skip-sync, or
#      DHX_REGISTRY_SKIP_SYNC=1, suppresses the launch and keeps the row.
#  20. a failed append launches nothing; a failing `sync` or a failing `setsid`
#      leaves the hook silent, exit 0, row kept (fail-open).
#  21. a `sync` that never returns does not hold the hook: it returns promptly
#      through an EOF-waiting pipe, and the stuck sync sits in its own session
#      holding only /dev/null on fds 0-2 (the 2026-05-25 inherited-pipe leak
#      cannot recur). A 10-way concurrent SessionEnd burst under that stuck sync
#      returns promptly with 10 intact rows.
#
# Backs: docs/decisions.md 2026-06-08 session-registry-producer row +
#        docs/decisions.md 2026-06-09 UserPromptSubmit-backfill producer-fix row +
#        docs/decisions.md 2026-09-18 end-reason sidecar instrument row +
#        docs/decisions.md 2026-10-02 end-reason instrument retirement row +
#        docs/decisions.md 2026-10-05 detached-fdatasync producer row.
# Run:   bash tests/probes/probe-session-registry.sh
#
# SAFE_FOR_LIVE: yes
# Runner-safe: uses a temp $HOME (no live-registry mutation) and a PATH `tmux`
# stub (no live tmux server needed), so it is green under scripts/run-probes.sh
# regardless of whether the invoking context is inside tmux.
set -uo pipefail
# AC-2 (load brief): wall-clock upper bounds below scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
S="$ROOT/dhx/dhx-session-registry-start.sh"
E="$ROOT/dhx/dhx-session-registry-end.sh"
P="$ROOT/dhx/dhx-session-registry-prompt.sh"

pass=0; fail=0
chk(){ if eval "$2"; then echo "OK   $1"; pass=$((pass+1)); else echo "FAIL $1"; fail=$((fail+1)); fi; }

T=$(mktemp -d)
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d failed for T (TMPDIR='${TMPDIR-}')"; exit 1; }
SLOG="$T/sync.calls"   # the recording sync stub's ledger: one "<pid>\t<argv>" line per exec
# Kill any stub still sleeping (hang mode) by its recorded PID, checked to be OUR sleep first.
kill_hangs(){ local p _; [ -s "$SLOG" ] || return 0
  while read -r p _; do [ "$(cat "/proc/$p/comm" 2>/dev/null)" = sleep ] && kill "$p" 2>/dev/null; done < "$SLOG"; return 0; }
trap 'kill_hangs; rm -rf "$T"' EXIT
mkdir -p "$T/.claude" "$T/bin"
REG="$T/.claude/dhx-session-registry.tsv"
# Off switch ON by default: the cases below spawn no real detached `sync` (a probe that leaks
# detached workers is the 2026-09-25 leak class). The sync section removes it.
SKIP="$T/.claude/dhx-registry-skip-sync"
touch "$SKIP"

# tmux stub: arg-aware, deterministic, no live server needed.
#   display-message → a fixed session\twindow\tpane triple ($TMUX-present path).
#   list-panes -a   → a pane row whose pane_pid is THIS PROBE's pid ($$) — a
#     guaranteed /proc ancestor of the hook subprocess (the probe spawns the
#     hook), so the $TMUX-absent pane-walk resolves it deterministically with no
#     live tmux/pane. Each list-panes call is recorded to $MARK so the
#     kill-switch's no-call can be asserted. (Walk needs /proc → Linux/WSL2,
#     same dependency the hook itself carries.)
MARK="$T/listpanes.calls"
cat > "$T/bin/tmux" <<STUB
#!/usr/bin/env bash
case "\$*" in
  *list-panes*) echo called >> "$MARK"; printf '$$|walksess|5|%%88\n' ;;
  *)            printf 'stubsess\t7\t%%99\n' ;;
esac
STUB
chmod +x "$T/bin/tmux"

CCDIR=/home/dhx/.ccs/instances/c   # drives instance<-c resolution

# --- 1. full start row (tmux present via stub) ---
: > "$REG"
echo '{"session_id":"uuid-AAA","transcript_path":"/x/uuid-AAA.jsonl","cwd":"/home/dhx/repos/hooks"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" TMUX=fake TMUX_PANE=%99 PATH="$T/bin:/usr/bin:/bin" bash "$S"
row=$(cat "$REG")
chk "start row has 9 fields"          '[ "$(awk -F"\t" "{print NF}" <<<"$row")" = 9 ]'
chk "field2 = start"                  '[ "$(cut -f2 <<<"$row")" = start ]'
chk "field3 = uuid (session_id)"      '[ "$(cut -f3 <<<"$row")" = uuid-AAA ]'
chk "field4 = instance c"             '[ "$(cut -f4 <<<"$row")" = c ]'
chk "field5 = slug (/->-)"            '[ "$(cut -f5 <<<"$row")" = -home-dhx-repos-hooks ]'
chk "field6 = repo basename"          '[ "$(cut -f6 <<<"$row")" = hooks ]'
chk "field7 = tmux session (stub)"    '[ "$(cut -f7 <<<"$row")" = stubsess ]'
chk "field8 = tmux window (stub)"     '[ "$(cut -f8 <<<"$row")" = 7 ]'
chk "field9 = pane id (stub)"         '[ "$(cut -f9 <<<"$row")" = "%99" ]'

# --- 2. uuid fallback to transcript basename ---
: > "$REG"
echo '{"transcript_path":"/p/uuid-BBB.jsonl","cwd":"/home/dhx/repos/hooks"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" PATH="/usr/bin:/bin" bash "$S"
chk "uuid <- basename(transcript)"    '[ "$(cut -f3 "$REG")" = uuid-BBB ]'

# --- 3. no $TMUX => empty tmux fields, still 9 NF ---
: > "$REG"
echo '{"session_id":"uuid-CCC","cwd":"/tmp/foo"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" PATH="/usr/bin:/bin" bash "$S"
row=$(cat "$REG")
chk "no-tmux row still 9 fields"      '[ "$(awk -F"\t" "{print NF}" <<<"$row")" = 9 ]'
chk "no-tmux tmux session empty"      '[ -z "$(cut -f7 <<<"$row")" ]'
chk "no-tmux pane empty"              '[ -z "$(cut -f9 <<<"$row")" ]'

# --- 4. instance falls back to raw when CLAUDE_CONFIG_DIR not an instance dir ---
: > "$REG"
echo '{"session_id":"uuid-DDD","cwd":"/tmp/foo"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="/home/dhx/.claude" PATH="/usr/bin:/bin" bash "$S"
chk "instance = raw (non-CCS dir)"    '[ "$(cut -f4 "$REG")" = raw ]'

# --- 5. fail-open: bad JSON => exit 0, no row ---
: > "$REG"
echo 'not-json{' | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" PATH="/usr/bin:/bin" bash "$S"; rc=$?
chk "start exit 0 on bad JSON"        '[ "$rc" = 0 ]'
chk "start writes no row on bad JSON" '[ ! -s "$REG" ]'

# --- 6. end row = 3 fields ---
: > "$REG"
echo '{"session_id":"uuid-AAA","reason":"prompt_input_exit"}' \
  | env -i HOME="$T" PATH="/usr/bin:/bin" bash "$E"
row=$(cat "$REG")
chk "end row has 3 fields"            '[ "$(awk -F"\t" "{print NF}" <<<"$row")" = 3 ]'
chk "end field2 = end"                '[ "$(cut -f2 <<<"$row")" = end ]'
chk "end field3 = uuid"               '[ "$(cut -f3 <<<"$row")" = uuid-AAA ]'

# --- 7. end fail-open: empty stdin => exit 0, no row ---
: > "$REG"
printf '' | env -i HOME="$T" PATH="/usr/bin:/bin" bash "$E"; rc=$?
chk "end exit 0 on empty stdin"       '[ "$rc" = 0 ]'
chk "end writes no row on empty"      '[ ! -s "$REG" ]'

# --- 7b. the retired end-reason sidecar stays retired (2026-10-02) ---
# The end hook writes the registry row and nothing else. The positive control is
# what stops the guard passing on a hook that silently wrote nothing at all.
: > "$REG"
echo '{"session_id":"uuid-RET","reason":"clear"}' \
  | env -i HOME="$T" PATH="/usr/bin:/bin" bash "$E"
chk "retired: registry end row written" '[ "$(cut -f3 "$REG")" = uuid-RET ]'
chk "retired: no sidecar under .cache"  '[ ! -e "$T/.cache/dhx" ]'

# --- 8. concurrent atomic appends: 30 parallel starts => 30 intact 9-NF rows ---
: > "$REG"
for i in $(seq 1 30); do
  echo "{\"session_id\":\"uuid-$i\",\"cwd\":\"/home/dhx/repos/hooks\"}" \
    | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" PATH="/usr/bin:/bin" bash "$S" &
done
wait
chk "30 concurrent rows present"      '[ "$(wc -l < "$REG")" = 30 ]'
chk "0 malformed (NF!=9) rows"        '[ "$(awk -F"\t" "NF!=9" "$REG" | wc -l)" = 0 ]'
chk "30 distinct uuids intact"        '[ "$(cut -f3 "$REG" | sort -u | wc -l)" = 30 ]'

# ============================================================================
# Backfill producer: dhx-session-registry-prompt.sh (UserPromptSubmit)
# Registers on the FIRST USER TURN (binds the row to the uuid current when a
# human types — the uuid CC reports on exit), idempotent per uuid, flat .cwd,
# subagent-skipping. Replaced the retired SessionStart registry-start 2026-06-09.
# ============================================================================

# --- 9. backfill first turn: full 9-field start row (tmux via stub) ---
: > "$REG"
echo '{"session_id":"uuid-PA","transcript_path":"/x/uuid-PA.jsonl","cwd":"/home/dhx/repos/hooks"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" TMUX=fake TMUX_PANE=%99 PATH="$T/bin:/usr/bin:/bin" bash "$P"
row=$(cat "$REG")
chk "backfill row has 9 fields"        '[ "$(awk -F"\t" "{print NF}" <<<"$row")" = 9 ]'
chk "backfill field2 = start"          '[ "$(cut -f2 <<<"$row")" = start ]'
chk "backfill field3 = uuid"           '[ "$(cut -f3 <<<"$row")" = uuid-PA ]'
chk "backfill field4 = instance c"     '[ "$(cut -f4 <<<"$row")" = c ]'
chk "backfill field5 = slug (/->-)"    '[ "$(cut -f5 <<<"$row")" = -home-dhx-repos-hooks ]'
chk "backfill field6 = repo basename"  '[ "$(cut -f6 <<<"$row")" = hooks ]'
chk "backfill field7 = tmux (stub)"    '[ "$(cut -f7 <<<"$row")" = stubsess ]'

# --- 10. backfill uuid fallback to transcript basename (no session_id) ---
: > "$REG"
echo '{"transcript_path":"/p/uuid-PB.jsonl","cwd":"/home/dhx/repos/hooks"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" PATH="/usr/bin:/bin" bash "$P"
chk "backfill uuid <- transcript base" '[ "$(cut -f3 "$REG")" = uuid-PB ]'

# --- 11. backfill reads FLAT .cwd, NOT .workspace.current_dir ---
# UPS carries flat .cwd; a payload with ONLY the nested field must fall back to
# PWD (here /tmp via the cd-subshell), proving .workspace.current_dir is ignored.
: > "$REG"
echo '{"session_id":"uuid-FLAT","workspace":{"current_dir":"/should/not/be/read"}}' \
  | ( cd /tmp && env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" PATH="/usr/bin:/bin" bash "$P" )
chk "backfill ignores nested cwd (PWD)" '[ "$(cut -f6 "$REG")" = tmp ]'

# --- 12. idempotent: second turn, same uuid => no duplicate row ---
: > "$REG"
for _ in 1 2 3; do
  echo '{"session_id":"uuid-IDEM","cwd":"/home/dhx/repos/hooks"}' \
    | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" PATH="/usr/bin:/bin" bash "$P"
done
chk "3 turns same uuid => 1 row"       '[ "$(wc -l < "$REG")" = 1 ]'

# --- 13. one-session-many-uuids: a NEW uuid this turn appends a distinct row ---
echo '{"session_id":"uuid-IDEM2","cwd":"/home/dhx/repos/hooks"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" PATH="/usr/bin:/bin" bash "$P"
chk "new uuid => 2nd distinct row"     '[ "$(wc -l < "$REG")" = 2 ]'

# --- 14. idempotency key is the WHOLE uuid field (trailing-tab anchored) ---
# uuid-IDEM2X must NOT collapse into the existing uuid-IDEM2 row.
echo '{"session_id":"uuid-IDEM2X","cwd":"/home/dhx/repos/hooks"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" PATH="/usr/bin:/bin" bash "$P"
chk "uuid-IDEM2X not collapsed (3 rows)" '[ "$(wc -l < "$REG")" = 3 ]'

# --- 15. subagent guard: transcript under /subagents/ => no row ---
: > "$REG"
echo '{"session_id":"uuid-SUB","transcript_path":"/x/subagents/uuid-SUB.jsonl","cwd":"/home/dhx/repos/hooks"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" PATH="/usr/bin:/bin" bash "$P"; rc=$?
chk "backfill subagent exit 0"         '[ "$rc" = 0 ]'
chk "backfill subagent writes no row"  '[ ! -s "$REG" ]'

# --- 16. backfill fail-open: bad JSON => exit 0, no row ---
: > "$REG"
echo 'not-json{' | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" PATH="/usr/bin:/bin" bash "$P"; rc=$?
chk "backfill exit 0 on bad JSON"      '[ "$rc" = 0 ]'
chk "backfill no row on bad JSON"      '[ ! -s "$REG" ]'

# --- 17. schema coexistence: backfill honors a row registry-start already wrote ---
# Shared row schema => the producer swap cannot double-register a uuid. Drive
# registry-start, then the backfill, for the same uuid: still exactly one row.
: > "$REG"
echo '{"session_id":"uuid-COEX","cwd":"/home/dhx/repos/hooks"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" PATH="/usr/bin:/bin" bash "$S"
echo '{"session_id":"uuid-COEX","cwd":"/home/dhx/repos/hooks"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" PATH="/usr/bin:/bin" bash "$P"
chk "start+backfill same uuid => 1 row" '[ "$(wc -l < "$REG")" = 1 ]'

# ============================================================================
# Backfill pane-walk fallback: $TMUX-absent coord resolution + kill-switch
# (2026-06-15). When $TMUX is empty (CCS launchers drop it on ~65% of sessions),
# resolve the pane by matching a /proc ancestor against `tmux list-panes -a`
# pane_pids, backfilling the session/window/pane coords /dhx:history `recover`'s
# frozen-pane-screen join keys on. Kill-switch DHX_REGISTRY_SKIP_PANE_BACKFILL=1
# reverts to status-quo blank coords with no list-panes call (runtime-reversible).
# ============================================================================

# --- 18. $TMUX-absent pane-walk: coords backfilled from the /proc-ancestry match ---
: > "$REG"; : > "$MARK"
echo '{"session_id":"uuid-WALK","cwd":"/home/dhx/repos/hooks"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" PATH="$T/bin:/usr/bin:/bin" bash "$P"
row=$(cat "$REG")
chk "walk row still 9 fields"          '[ "$(awk -F"\t" "{print NF}" <<<"$row")" = 9 ]'
chk "walk field7 = session (resolved)" '[ "$(cut -f7 <<<"$row")" = walksess ]'
chk "walk field8 = window (resolved)"  '[ "$(cut -f8 <<<"$row")" = 5 ]'
chk "walk field9 = pane (resolved)"    '[ "$(cut -f9 <<<"$row")" = "%88" ]'
chk "walk invoked list-panes"          '[ -s "$MARK" ]'

# --- 19. kill-switch: DHX_REGISTRY_SKIP_PANE_BACKFILL=1 => blank coords, no tmux call ---
: > "$REG"; : > "$MARK"
echo '{"session_id":"uuid-KILL","cwd":"/home/dhx/repos/hooks"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" DHX_REGISTRY_SKIP_PANE_BACKFILL=1 PATH="$T/bin:/usr/bin:/bin" bash "$P"
row=$(cat "$REG")
chk "killswitch row still 9 fields"    '[ "$(awk -F"\t" "{print NF}" <<<"$row")" = 9 ]'
chk "killswitch field7 blank"          '[ -z "$(cut -f7 <<<"$row")" ]'
chk "killswitch field9 blank"          '[ -z "$(cut -f9 <<<"$row")" ]'
chk "killswitch made NO list-panes call" '[ ! -s "$MARK" ]'

# ============================================================================
# Detached fdatasync after each append (2026-10-05 ruling, HP-079).
# The hooks run through a recording `sync` stub first on PATH, so no real sync
# runs and its argv and count are observable. SYNC_MODE: log | fail | hang.
# ============================================================================
SB="$T/syncbin"; mkdir -p "$SB"
cat > "$SB/sync" <<'STUB'
#!/usr/bin/env bash
printf '%s\t%s\n' "$$" "$*" >> "$SYNC_LOG"
case "${SYNC_MODE:-log}" in
  fail) echo "sync stub failing" >&2; exit 1 ;;
  hang) exec sleep 30 ;;
esac
STUB
chmod +x "$SB/sync"
calls(){ if [ -s "$SLOG" ]; then wc -l < "$SLOG"; else echo 0; fi; }
# The sync is detached: wait (bounded: 50 x 50 ms = 2.5 s at f=1, scaled by load) for N recorded calls before asserting.
_SETTLE_N50=$(probe_scaled 50)
settle(){ local i; for i in $(seq 1 "$_SETTLE_N50"); do [ "$(calls)" -ge "$1" ] && return 0; sleep 0.05; done; return 0; }
ms(){ echo $(( $(date +%s%N) / 1000000 )); }
rm -f "$SKIP"

# --- 20. end: one `sync -d <registry>` after the append ---
: > "$REG"; : > "$SLOG"
echo '{"session_id":"uuid-SE1"}' | env -i HOME="$T" SYNC_LOG="$SLOG" PATH="$SB:/usr/bin:/bin" bash "$E"; rc=$?
settle 1
chk "sync: end exit 0"                    '[ "$rc" = 0 ]'
chk "sync: end row written"               '[ "$(cut -f3 "$REG")" = uuid-SE1 ]'
chk "sync: end launched exactly 1 sync"   '[ "$(calls)" = 1 ]'
chk "sync: end argv = -d <registry>"      '[ "$(cut -f2 "$SLOG")" = "-d $REG" ]'

# --- 21. prompt: one sync on the appending turn, none on the idempotent turn ---
: > "$REG"; : > "$SLOG"
echo '{"session_id":"uuid-SP1","cwd":"/tmp"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" SYNC_LOG="$SLOG" PATH="$SB:/usr/bin:/bin" bash "$P"; rc=$?
settle 1
chk "sync: prompt exit 0"                 '[ "$rc" = 0 ]'
chk "sync: prompt launched exactly 1 sync" '[ "$(calls)" = 1 ]'
chk "sync: prompt argv = -d <registry>"   '[ "$(cut -f2 "$SLOG")" = "-d $REG" ]'
echo '{"session_id":"uuid-SP1","cwd":"/tmp"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" SYNC_LOG="$SLOG" PATH="$SB:/usr/bin:/bin" bash "$P"
sleep 0.3
chk "sync: idempotent turn appends nothing" '[ "$(wc -l < "$REG")" = 1 ]'
chk "sync: idempotent turn launches no sync" '[ "$(calls)" = 1 ]'

# --- 22. off switch: sentinel file, then the env var — row kept, no sync ---
: > "$REG"; : > "$SLOG"; touch "$SKIP"
echo '{"session_id":"uuid-OFF1"}' | env -i HOME="$T" SYNC_LOG="$SLOG" PATH="$SB:/usr/bin:/bin" bash "$E"
echo '{"session_id":"uuid-OFF2","cwd":"/tmp"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" SYNC_LOG="$SLOG" PATH="$SB:/usr/bin:/bin" bash "$P"
rm -f "$SKIP"
echo '{"session_id":"uuid-OFF3"}' | env -i HOME="$T" DHX_REGISTRY_SKIP_SYNC=1 SYNC_LOG="$SLOG" PATH="$SB:/usr/bin:/bin" bash "$E"
sleep 0.3
chk "off: all 3 rows written"             '[ "$(wc -l < "$REG")" = 3 ]'
chk "off: sentinel + env launched no sync" '[ "$(calls)" = 0 ]'
# positive control: with both off, the next end DOES sync (the switch is not just broken)
echo '{"session_id":"uuid-OFF4"}' | env -i HOME="$T" DHX_REGISTRY_SKIP_SYNC=0 SYNC_LOG="$SLOG" PATH="$SB:/usr/bin:/bin" bash "$E"
settle 1
chk "off: SKIP_SYNC=0 still syncs"        '[ "$(calls)" = 1 ]'

# --- 23. fail-open: failed append, failing sync, failing setsid ---
: > "$SLOG"; H2="$T/h2"; mkdir -p "$H2/.claude/dhx-session-registry.tsv"   # registry path is a DIRECTORY
echo '{"session_id":"uuid-FA"}' | env -i HOME="$H2" SYNC_LOG="$SLOG" PATH="$SB:/usr/bin:/bin" bash "$E" 2>/dev/null; rc=$?
sleep 0.3
chk "failopen: failed append exit 0"      '[ "$rc" = 0 ]'
chk "failopen: failed append launches no sync" '[ "$(calls)" = 0 ]'
: > "$REG"
out=$(echo '{"session_id":"uuid-FS"}' | env -i HOME="$T" SYNC_LOG="$SLOG" SYNC_MODE=fail PATH="$SB:/usr/bin:/bin" bash "$E" 2>&1); rc=$?
settle 1
chk "failopen: failing sync exit 0"       '[ "$rc" = 0 ]'
chk "failopen: failing sync silent"       '[ -z "$out" ]'
chk "failopen: failing sync row kept"     '[ "$(cut -f3 "$REG")" = uuid-FS ]'
chk "failopen: failing sync DID run (control)" '[ "$(calls)" = 1 ]'
FB="$T/failsetsid"; mkdir -p "$FB"
printf '#!/usr/bin/env bash\necho "setsid stub failing" >&2\nexit 1\n' > "$FB/setsid"; chmod +x "$FB/setsid"
: > "$REG"
out=$(echo '{"session_id":"uuid-FSS","cwd":"/tmp"}' \
  | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" SYNC_LOG="$SLOG" PATH="$FB:$SB:/usr/bin:/bin" bash "$P" 2>&1); rc=$?
chk "failopen: failing setsid exit 0"     '[ "$rc" = 0 ]'
chk "failopen: failing setsid silent"     '[ -z "$out" ]'
chk "failopen: failing setsid row kept"   '[ "$(cut -f3 "$REG")" = uuid-FSS ]'

# --- 24. a sync that never returns does not hold the hook ---
# `out=$(...)` waits for EOF on the hook's stdout pipe, so an inherited pipe in the stuck
# sync would hold this for the stub's full 30 s. Bound: 3 s (the hook takes ~10-30 ms), scaled by load.
_B3000=$(probe_scaled 3000)
# Descriptors above 2 that this probe's own shell holds are its runner's, and every child inherits
# them, the hook and its stuck sync included: the fixture audit's xtrace fd (2026-12-12), the daily
# selftest's lock on fd 9 (2026-12-13). Their exact targets are dropped from the fd set; /dev/null
# never is, nor is 255 (bash's own script fd, close-on-exec) read. Taken here, before the loop opens
# its $( ) pipes, so a pipe the hook leaks still fails. A run that inherits none checks every fd.
declare -A INHERITED=()
for f in /proc/$$/fd/*; do
  case "${f##*/}" in 0|1|2|255) continue ;; esac
  t=$(readlink "$f" 2>/dev/null) && [ -n "$t" ] && [ "$t" != /dev/null ] && INHERITED[$t]=1
done
for h in E P; do
  : > "$REG"; : > "$SLOG"
  t0=$(ms)
  out=$(echo "{\"session_id\":\"uuid-HANG-$h\",\"cwd\":\"/tmp\"}" \
    | env -i HOME="$T" CLAUDE_CONFIG_DIR="$CCDIR" SYNC_LOG="$SLOG" SYNC_MODE=hang PATH="$SB:/usr/bin:/bin" bash "${!h}" 2>&1); rc=$?
  dt=$(( $(ms) - t0 ))
  settle 1
  hp=$(cut -f1 "$SLOG" | head -1)
  st=$(cat "/proc/$hp/stat" 2>/dev/null); rest=${st##*) }; read -r _ _ _ hsid _ <<< "$rest"
  fds=$(for f in /proc/"$hp"/fd/*; do t=$(readlink "$f") || continue; [ -n "${INHERITED[$t]:-}" ] && continue; printf '%s\n' "$t"; done 2>/dev/null | sort -u | tr '\n' ' ')
  chk "hang[$h]: exit 0, silent"           '[ "$rc" = 0 ] && [ -z "$out" ]'
  chk "hang[$h]: returned < ${_B3000} ms (${dt} ms)" '[ "$dt" -lt "$_B3000" ]'
  chk "hang[$h]: row written"              '[ "$(cut -f3 "$REG")" = "uuid-HANG-$h" ]'
  chk "hang[$h]: stuck sync still alive"   '[ "$(cat "/proc/$hp/comm" 2>/dev/null)" = sleep ]'
  chk "hang[$h]: stuck sync in own session" '[ -n "$hsid" ] && [ "$hsid" = "$hp" ]'
  chk "hang[$h]: stuck sync holds only /dev/null" '[ "$fds" = "/dev/null " ]'
  kill_hangs
done

# --- 25. concurrent SessionEnd burst under a stuck sync: 10 rows, prompt return ---
: > "$REG"; : > "$SLOG"
t0=$(ms)
for i in $(seq 1 10); do
  echo "{\"session_id\":\"uuid-BURST-$i\"}" \
    | env -i HOME="$T" SYNC_LOG="$SLOG" SYNC_MODE=hang PATH="$SB:/usr/bin:/bin" bash "$E" &
done
wait
dt=$(( $(ms) - t0 ))
settle 10
_B5000=$(probe_scaled 5000)
chk "burst: 10 hooks returned < ${_B5000} ms (${dt} ms)" '[ "$dt" -lt "$_B5000" ]'
chk "burst: 10 intact 3-field rows"       '[ "$(awk -F"\t" "NF==3" "$REG" | wc -l)" = 10 ] && [ "$(wc -l < "$REG")" = 10 ]'
chk "burst: 10 syncs launched"            '[ "$(calls)" = 10 ]'
kill_hangs

echo "${pass} passed, ${fail} failed"
[ "$fail" = 0 ]
