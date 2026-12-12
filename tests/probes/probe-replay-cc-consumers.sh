#!/usr/bin/env bash
# probe-replay-cc-consumers.sh
#
# Backs the docs/decisions.md 2026-12-12 row for scripts/replay-cc-consumers.sh, the /ccup per-bump
# replay of the leak check's live_background_work and the cache-hold mod's readers over real
# transcripts (.planning/backlog/2026-12-10-event-sample-replay-for-compiled-cc-builds.md, W4).
#
# Guards output quality: a wrong verdict delivered as right. Invariants, one cell each:
#   (a) a launch whose only terminal event is in a form the extracted function does not read (the
#       final notice delivered to the parent session) is MISREAD, exit 1, even when its <result> quotes
#       interim wording; a terminal seen only inside a Read result is a quote, and a task reply naming
#       the id as still running is no terminal: both `no terminal seen`, never MISREAD;
#   (b) a clean window (launch + terminal, an announcement the function counts, a waiting notice the
#       pattern matches, a state file with native, a held-task row) is exit 0, slot ok, with the
#       counts the fixture implies; a launch phrase quoted mid-line in command output is no mismatch;
#   (c) an empty window prints NOT MEASURED for every measure and exits 4, never 0;
#   (d) a background-id announcement with no launch the function counts (the toolUseResult-less row
#       seen on disk), or an async launch neither reader names an id for, is a LAUNCH MISMATCH, exit 1;
#   (e) a waiting notice the WAITING pattern fails is a WAITING MISS, exit 1, also when its block
#       tags were renamed;
#   (f) statusline sessions with no native (a state file without it, or no state file at all for an
#       interactive session) are NATIVE ABSENT, exit 1;
#   (g) a function or pattern that cannot be cut out is exit 2 with ERROR, never a clean;
#   (h) a run without --since writes the stamp; a --since run, or a run where a reader failed, leaves
#       it untouched.
# Every cell reads its own fixture under a mktemp HOME; the real stamp, transcripts and ledger are
# never read. The extracted function is the one in this checkout's dhx/dhx-agent-leak-check.sh, copied
# to where the script reads the deployed copy.
#
# Negative control: REPLAY_SUBJECT=<script> runs every cell against another script. Against a stub
# that always prints `consumer replay: ok` and exits 0, every cell reds (recorded in the commit).
#
# Run: bash tests/probes/probe-replay-cc-consumers.sh
#
# SAFE_FOR_LIVE: yes   (fixtures under mktemp; HOME is redirected for every run of the subject)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes   (2.8 s wall, ~3.1 CPU-s, measured 2026-12-12)

set -uo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
SUBJECT="${REPLAY_SUBJECT:-$REPO/scripts/replay-cc-consumers.sh}"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/probe-rcc.XXXXXX") || { echo "PROBE ERROR: mktemp failed"; exit 1; }
[[ -n "$TMP" && -d "$TMP" ]] || { echo "PROBE ERROR: no scratch dir"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

PASSED=0 FAILED=0
ck() {  # <rc: 0 = pass> <label>
  if [ "$1" -eq 0 ]; then echo "OK   $2"; PASSED=$((PASSED + 1)); else echo "FAIL $2"; FAILED=$((FAILED + 1)); fi
}
has() { grep -qF -- "$2" <<<"$1"; }

SID=11111111-2222-3333-4444-555555555555
T0=2026-12-12T10:00:00.000Z T1=2026-12-12T10:01:00.000Z T2=2026-12-12T10:02:00.000Z T3=2026-12-12T10:03:00.000Z

# ---- row builders ----------------------------------------------------------------------------------
tool_use() {  # <tool_use_id> <name>
  jq -nc --arg id "$1" --arg n "$2" --arg ts "$T0" '{type: "assistant", timestamp: $ts, message: {content: [{type: "tool_use", id: $id, name: $n, input: {}}]}}'
}
bash_launch() {  # <tool_use_id> <bg id> [nofield]
  local text="Command running in background with ID: $2. Output is being written to: /tmp/x/$2.output. You will be notified when it completes."
  if [[ "${3:-}" == nofield ]]; then
    jq -nc --arg u "$1" --arg t "$text" --arg ts "$T1" '{type: "user", timestamp: $ts, message: {content: [{type: "tool_result", tool_use_id: $u, content: $t}]}}'
  else
    jq -nc --arg u "$1" --arg t "$text" --arg b "$2" --arg ts "$T1" \
      '{type: "user", timestamp: $ts, message: {content: [{type: "tool_result", tool_use_id: $u, content: $t}]}, toolUseResult: {stdout: "", stderr: "", backgroundTaskId: $b}}'
  fi
}
async_launch() {  # <tool_use_id> <agent id>
  jq -nc --arg u "$1" --arg a "$2" --arg ts "$T1" \
    '{type: "user", timestamp: $ts, message: {content: [{type: "tool_result", tool_use_id: $u, content: [{type: "text", text: ("Async agent launched successfully.\nagentId: " + $a + " (internal ID)\nThe agent is working in the background.")}]}]},
      toolUseResult: {isAsync: true, status: "async_launched", agentId: $a}}'
}
notice() {  # <id> <status> [summary]
  printf '<task-notification>\n<task-id>%s</task-id>\n<status>%s</status>\n<summary>%s</summary>\n</task-notification>' "$1" "$2" "${3:-Background command finished}"
}
user_notice() {  # <id> <status> [summary] [ts]
  jq -nc --arg t "$(notice "$1" "$2" "${3:-}")" --arg ts "${4:-$T2}" '{type: "user", timestamp: $ts, origin: {kind: "task-notification"}, message: {role: "user", content: $t}}'
}
attachment_notice() {  # <id> <status>
  jq -nc --arg t "$(notice "$1" "$2")" --arg ts "$T2" '{type: "attachment", timestamp: $ts, attachment: {type: "queued_command", origin: {kind: "task-notification"}, prompt: $t}}'
}
quoted_in_result() {  # <tool_use_id> <text>
  jq -nc --arg u "$1" --arg t "$2" --arg ts "$T3" '{type: "user", timestamp: $ts, message: {content: [{type: "tool_result", tool_use_id: $u, content: $t}]}, toolUseResult: {stdout: $t}}'
}

raw_user() {  # <json text for .message.content> [origin] -> a user row; origin "" = none
  if [[ -n "${2:-}" ]]; then
    jq -nc --arg t "$1" --arg ts "$T2" --arg o "$2" '{type: "user", timestamp: $ts, origin: {kind: $o}, message: {role: "user", content: $t}}'
  else
    jq -nc --arg t "$1" --arg ts "$T2" '{type: "user", timestamp: $ts, message: {role: "user", content: $t}}'
  fi
}

# ---- fixture ---------------------------------------------------------------------------------------
new_home() {  # <name> -> prints the HOME path; the clean base fixture, every measure sampled
  local h="$TMP/$1" p
  mkdir -p "$h" || return 1
  p="$h/.ccs/shared/context-groups/default/projects/-probe"
  mkdir -p "$p/$SID/subagents" "$h/.local/share/dhx-guards/current/dhx" "$h/.cache/dhx/cache-telemetry" "$h/.local/state/dhx-cachehold" || return 1
  cp "$REPO/dhx/dhx-agent-leak-check.sh" "$h/.local/share/dhx-guards/current/dhx/" || return 1
  {  # agent 1: a Bash launch ended by an attachment notice, an async agent ended by a user notice,
     # and command output quoting a launch phrase mid-line (no announcement)
    tool_use toolu_b1 Bash; bash_launch toolu_b1 bclean01
    tool_use toolu_a1 Agent; async_launch toolu_a1 aclean0200000001
    attachment_notice bclean01 completed
    user_notice aclean0200000001 completed "Agent \"helper\" finished"
    tool_use toolu_q1 Bash
    quoted_in_result toolu_q1 '{"c":"Command running in background with ID: bquote01. Output is being written"}'
  } > "$p/$SID/subagents/agent-aclean.jsonl"
  user_notice aclean0300000001 completed 'Agent "probe agent" is waiting on its own background work' > "$p/$SID.jsonl"
  printf '{"v":1,"native":{"exp":1797099419,"req":7}}\n' > "$h/.cache/dhx/cache-telemetry/state-$SID.json"
  # the ledger row is stamped now, so a run on the 7-day default window still reads it next month
  printf '{"at":"%s","session":"%s","kind":"would-alert","task":"shell"}\n' "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" "$SID" > "$h/.local/state/dhx-cachehold/ledger.jsonl"
  echo "$h"
}
agents_dir() { echo "$1/.ccs/shared/context-groups/default/projects/-probe/$SID/subagents"; }
parent_of()  { echo "$1/.ccs/shared/context-groups/default/projects/-probe/$SID.jsonl"; }

OUT="" RC=""
run() {  # <home> [args...] -> OUT, RC; a run that printed no slot line is a PROBE ERROR, never a pass
  local h="$1"; shift
  OUT=$(HOME="$h" TMPDIR="$TMP" bash "$SUBJECT" "$@" 2>&1); RC=$?
  if ! grep -q '^consumer replay: ' <<<"$OUT"; then
    echo "PROBE ERROR: the subject printed no 'consumer replay:' line (rc $RC)"; echo "$OUT" | sed 's/^/    /' | head -20
  fi
}
SINCE=(--since 2000-01-01T00:00:00Z)

# ---- (b) clean ---------------------------------------------------------------------------------------
H=$(new_home b)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home b"; exit 1; }
run "$H" "${SINCE[@]}"
ck $(( RC == 0 ? 0 : 1 )) "(b) clean window exits 0 (got $RC)"
ck "$(has "$OUT" 'consumer replay: ok'; echo $?)" "(b) slot ok"
ck "$(has "$OUT" 'stuck: 0 of 1 launch-bearing transcripts'; echo $?)" "(b) stuck: 0 of 1, both launches ended"
ck "$(has "$OUT" 'launch: 2 announcements, 0 not counted'; echo $?)" "(b) launch: both announcements counted, the mid-line quote is none"
ck "$(has "$OUT" 'waiting: 1 waiting notices, the WAITING pattern matches 1, misses 0'; echo $?)" "(b) waiting notice matched"
ck "$(has "$OUT" 'native: 1 of 1'; echo $?)" "(b) native present"
ck "$(has "$OUT" 'held: held-task rows by kind · shell 1'; echo $?)" "(b) held-task row reported"

# ---- (a) misread, and a quote that is not one ------------------------------------------------------
H=$(new_home a)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home a"; exit 1; }
{ tool_use toolu_b2 Bash; bash_launch toolu_b2 bmis0001; } > "$(agents_dir "$H")/agent-amis.jsonl"
user_notice bmis0001 completed >> "$(parent_of "$H")"
run "$H" "${SINCE[@]}"
ck $(( RC == 1 ? 0 : 1 )) "(a) terminal only in the parent transcript exits 1 (got $RC)"
ck "$(has "$OUT" 'MISREAD bmis0001'; echo $?)" "(a) the stuck id is classed MISREAD"
ck "$(has "$OUT" 'in the parent transcript'; echo $?)" "(a) the form names where the terminal was"
ck "$(has "$OUT" 'consumer replay: MISREAD 1'; echo $?)" "(a) slot MISREAD 1"

H=$(new_home a2)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home a2"; exit 1; }
{ tool_use toolu_b3 Bash; bash_launch toolu_b3 bquo0001; tool_use toolu_r1 Read
  quoted_in_result toolu_r1 "$(notice bquo0001 completed)"; } > "$(agents_dir "$H")/agent-aquo.jsonl"
run "$H" "${SINCE[@]}"
ck $(( RC == 0 ? 0 : 1 )) "(a) a terminal quoted in a Read result is no finding (got $RC)"
ck "$(has "$OUT" 'no terminal seen bquo0001'; echo $?)" "(a) ... the id is listed as no terminal seen"
ck "$(has "$OUT" 'quoted only, in: Read'; echo $?)" "(a) ... with the quote named"

H=$(new_home a3)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home a3"; exit 1; }
{ tool_use toolu_b5 Bash; bash_launch toolu_b5 bres0001; } > "$(agents_dir "$H")/agent-ares.jsonl"
raw_user "$(printf '<task-notification>\n<task-id>bres0001</task-id>\n<status>completed</status>\n<summary>done</summary>\n<result>the log said it will notify again</result>\n</task-notification>')" task-notification >> "$(parent_of "$H")"
run "$H" "${SINCE[@]}"
ck "$(has "$OUT" 'MISREAD bres0001'; echo $?)" "(a) interim wording quoted inside <result> does not hide a final notice"

H=$(new_home a4)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home a4"; exit 1; }
{ tool_use toolu_b6 Bash; bash_launch toolu_b6 brun0001; tool_use toolu_o1 TaskOutput
  quoted_in_result toolu_o1 '{"task_id":"brun0001","status":"running"}'; } > "$(agents_dir "$H")/agent-arun.jsonl"
run "$H" "${SINCE[@]}"
ck $(( RC == 0 ? 0 : 1 )) "(a) a task reply reporting the id still running is no terminal (got $RC)"
ck "$(has "$OUT" 'no terminal seen brun0001'; echo $?)" "(a) ... the id is listed as no terminal seen"

# ---- (c) empty window --------------------------------------------------------------------------------
H="$TMP/c"; mkdir -p "$H/.ccs/shared/context-groups/default/projects" "$H/.local/share/dhx-guards/current/dhx"
cp "$REPO/dhx/dhx-agent-leak-check.sh" "$H/.local/share/dhx-guards/current/dhx/"
run "$H" "${SINCE[@]}"
ck $(( RC == 4 ? 0 : 1 )) "(c) empty window exits 4, never 0 (got $RC)"
ck "$(has "$OUT" 'consumer replay: NOT MEASURED: stuck, launch, waiting, native, held'; echo $?)" "(c) every measure NOT MEASURED in the slot"
H=$(new_home c2)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home c2"; exit 1; }
run "$H" --since 2099-01-01T00:00:00Z
ck $(( RC == 4 ? 0 : 1 )) "(c) samples older than the window are not read: exit 4 (got $RC)"

# ---- (d) announcement with no counted launch ----------------------------------------------------------
H=$(new_home d)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home d"; exit 1; }
{ tool_use toolu_b4 Bash; bash_launch toolu_b4 bnul0001 nofield; } > "$(agents_dir "$H")/agent-anul.jsonl"
run "$H" "${SINCE[@]}"
ck $(( RC == 1 ? 0 : 1 )) "(d) an announced id the function does not count exits 1 (got $RC)"
ck "$(has "$OUT" 'MISMATCH bnul0001 announced (running)'; echo $?)" "(d) the mismatch names the id and form"
ck "$(has "$OUT" 'consumer replay: LAUNCH MISMATCH 1'; echo $?)" "(d) slot LAUNCH MISMATCH 1"

H=$(new_home d2)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home d2"; exit 1; }
{ tool_use toolu_a2 Agent
  jq -nc --arg ts "$T1" '{type: "user", timestamp: $ts, message: {content: [{type: "tool_result", tool_use_id: "toolu_a2", content: "Launched."}]}, toolUseResult: {status: "async_launched", agent_ref: "x"}}'
} > "$(agents_dir "$H")/agent-anoid.jsonl"
run "$H" "${SINCE[@]}"
ck $(( RC == 1 ? 0 : 1 )) "(d) an async launch neither reader can name an id for exits 1 (got $RC)"
ck "$(has "$OUT" 'MISMATCH ? announced (async)'; echo $?)" "(d) ... reported as a mismatch"

# ---- (e) waiting notice the pattern fails ----------------------------------------------------------
H=$(new_home e)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home e"; exit 1; }
user_notice aclean0400000001 completed 'Agent "probe agent" waits on its own background work' >> "$(parent_of "$H")"
run "$H" "${SINCE[@]}"
ck $(( RC == 1 ? 0 : 1 )) "(e) a reworded waiting notice exits 1 (got $RC)"
ck "$(has "$OUT" 'misses 1'; echo $?)" "(e) the miss is counted"
ck "$(has "$OUT" 'consumer replay: WAITING MISS 1'; echo $?)" "(e) slot WAITING MISS 1"

H=$(new_home e2)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home e2"; exit 1; }
raw_user "$(printf '<task-note>\n<task-id>aclean0500000001</task-id>\n<summary>Agent "probe agent" is waiting on its own background work</summary>\n</task-note>')" task-notification >> "$(parent_of "$H")"
run "$H" "${SINCE[@]}"
ck "$(has "$OUT" 'consumer replay: WAITING MISS 1'; echo $?)" "(e) a waiting notice whose block tags were renamed is still tested, and missed"

# ---- (f) native absent -----------------------------------------------------------------------------
H=$(new_home f)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home f"; exit 1; }
printf '{"v":1}\n' > "$H/.cache/dhx/cache-telemetry/state-$SID.json"
run "$H" "${SINCE[@]}"
ck $(( RC == 1 ? 0 : 1 )) "(f) no state file with native exits 1 (got $RC)"
ck "$(has "$OUT" 'consumer replay: NATIVE ABSENT'; echo $?)" "(f) slot NATIVE ABSENT"

H=$(new_home f2)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home f2"; exit 1; }
rm -f "$H/.cache/dhx/cache-telemetry/state-$SID.json"
jq -c '. + {entrypoint: "cli"}' "$(parent_of "$H")" > "$TMP/f2.jsonl" && mv "$TMP/f2.jsonl" "$(parent_of "$H")"
run "$H" "${SINCE[@]}"
ck "$(has "$OUT" 'consumer replay: NATIVE ABSENT'; echo $?)" "(f) an interactive session with no state file at all is NATIVE ABSENT, not NOT MEASURED"

# ---- (g) extraction failures are loud ---------------------------------------------------------------
H=$(new_home g)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home g"; exit 1; }
sed -i 's/^live_background_work() {$/live_background_work_renamed() {/' "$H/.local/share/dhx-guards/current/dhx/dhx-agent-leak-check.sh"
run "$H" "${SINCE[@]}"
ck $(( RC == 2 ? 0 : 1 )) "(g) a function that cannot be cut out exits 2 (got $RC)"
ck "$(has "$OUT" 'consumer replay: ERROR: live_background_work could not be cut'; echo $?)" "(g) slot names the extraction error"
H=$(new_home g2)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home g2"; exit 1; }
printf 'const OTHER = /x/\n' > "$TMP/no-waiting.ts"
OUT=$(HOME="$H" TMPDIR="$TMP" CONSUMER_REPLAY_SUBHOLD="$TMP/no-waiting.ts" bash "$SUBJECT" "${SINCE[@]}" 2>&1); RC=$?
ck $(( RC == 2 ? 0 : 1 )) "(g) a WAITING pattern that cannot be cut out exits 2 (got $RC)"
ck "$(has "$OUT" 'consumer replay: ERROR: WAITING pattern'; echo $?)" "(g) slot names the pattern error"

# ---- (h) the stamp ----------------------------------------------------------------------------------
H=$(new_home h)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home h"; exit 1; }
ST="$H/.local/state/dhx-consumer-replay/last-run"
run "$H"
ck $(( RC == 0 ? 0 : 1 )) "(h) first run, no stamp: the last 7 days read, exit 0 (got $RC)"
ck "$(has "$OUT" '(no stamp: 7 days)'; echo $?)" "(h) the window says it is the 7-day default"
ck "$(grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$' "$ST" 2>/dev/null; echo $?)" "(h) the stamp is written"
mkdir -p "$(dirname "$ST")"; printf '2026-01-01T00:00:00Z\n' > "$ST"
run "$H" "${SINCE[@]}"
ck "$(grep -qx '2026-01-01T00:00:00Z' "$ST"; echo $?)" "(h) a --since run leaves the stamp untouched"
run "$H"
ck "$(has "$OUT" 'since 2026-01-01T00:00:00Z (since the last run)'; echo $?)" "(h) the next run reads from the stamp"
printf '2026-01-01T00:00:00Z\n' > "$ST"
printf '{"v":1}\n' > "$H/.cache/dhx/cache-telemetry/state-$SID.json"
sed -i 's/^live_background_work() {$/live_background_work_renamed() {/' "$H/.local/share/dhx-guards/current/dhx/dhx-agent-leak-check.sh"
run "$H"
ck $(( RC == 1 ? 0 : 1 )) "(h) a finding beside a reader error still exits 1 (got $RC)"
ck "$(grep -qx '2026-01-01T00:00:00Z' "$ST"; echo $?)" "(h) ... and the stamp does not move, so the unread window is read next time"

echo "$PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
