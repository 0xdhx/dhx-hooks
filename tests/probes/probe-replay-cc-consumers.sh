#!/usr/bin/env bash
# probe-replay-cc-consumers.sh
#
# Backs the docs/decisions.md 2026-12-12 row for scripts/replay-cc-consumers.sh, the /ccup per-bump
# replay of the leak check's live_background_work and the cache-hold mod's readers over real
# transcripts (.planning/backlog/2026-12-10-event-sample-replay-for-compiled-cc-builds.md, W4).
#
# Guards output quality: a wrong verdict delivered as right. Invariants, one cell each:
#   (a) a launch whose only terminal is in the parent transcript, in a form the hook's parent
#       recheck (launch_info + parent_witnesses) reads, is no finding: released for a worktree
#       dispatch, parent-witnessed for a plain one; an agent with a second, unwitnessed live id is
#       held; one in a form
#       neither function reads (a queued row for an async agent) is MISREAD, exit 1, even when its
#       <result> quotes interim wording; a terminal seen only inside a Read result is a quote, and a task reply naming
#       the id as still running is no terminal: both `no terminal seen`, never MISREAD;
#   (b) a clean window (launch + terminal, an announcement the function counts, a waiting notice the
#       pattern matches, a state file with native, a held-task row) is exit 0, slot ok, with the
#       counts the fixture implies; a launch phrase quoted mid-line in command output is no mismatch;
#   (c) an empty window prints NOT MEASURED for every measure and exits 4, never 0;
#   (d) a background-id announcement with no launch the function counts (the toolUseResult-less row
#       seen on disk), or an async launch neither reader names an id for, is a LAUNCH MISMATCH, exit 1,
#       in an agent the hook checks (a tracked worktree dispatch, or one whose dispatching call is not
#       found); in a plain or nested worktree dispatch it is listed as untracked and is no finding;
#   (e) a waiting notice the WAITING pattern fails is a WAITING MISS, exit 1, also when its block
#       tags were renamed;
#   (f) statusline sessions with no native (a state file without it, or no state file at all for an
#       interactive session) are NATIVE ABSENT, exit 1;
#   (g) a function (live_background_work, parent_witnesses) or pattern that cannot be cut out is
#       exit 2 with ERROR, never a clean, also beside an independent finding;
#   (h) a run without --since writes the stamp; a --since run, or a run where a reader failed, leaves
#       it untouched;
#   (n) a NUL-filled line hides no later row, and a row a NUL block runs into with no newline
#       (announcement, terminal, dispatching Agent call, waiting notice) is read by every reader;
#   (w) an agent transcript whose parent session moved after the stamp is read again and joined to
#       the parent's late terminal; an unreadable directory under the root is exit 2, stamp kept.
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
# HERMETIC_TIER: yes   (6.0 s wall, ~6.8 CPU-s, measured 2026-12-12)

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

dispatch() {  # <agent file> <dispatch tool_use_id> <worktree|plain> [session cwd] -> meta.json beside it + the parent's Agent call
  local iso='{}'
  [[ "$3" == worktree ]] && iso='{"isolation":"worktree"}'
  printf '{"agentType":"general-purpose","toolUseId":"%s"}\n' "$2" > "${1%.jsonl}.meta.json"
  jq -nc --arg id "$2" --argjson in "$iso" --arg ts "$T0" --arg cwd "${4:-/home/u/repo}" '{type: "assistant", timestamp: $ts, cwd: $cwd, message: {content: [{type: "tool_use", id: $id, name: "Agent", input: $in}]}}'
}
queued_row() {  # <text> -> CC's session queue log row (the parent recheck reads it for a Bash launch)
  jq -nc --arg t "$1" --arg ts "$T3" '{type: "queue-operation", operation: "enqueue", timestamp: $ts, content: $t}'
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

# ---- (a) misread, and what is not one ------------------------------------------------------------
# (i) a terminal only in the parent transcript, in a form the hook's parent recheck reads: released
H=$(new_home a)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home a"; exit 1; }
{ tool_use toolu_b2 Bash; bash_launch toolu_b2 bmis0001; } > "$(agents_dir "$H")/agent-amis.jsonl"
{ dispatch "$(agents_dir "$H")/agent-amis.jsonl" toolu_d1 worktree; user_notice bmis0001 completed; } >> "$(parent_of "$H")"
run "$H" "${SINCE[@]}"
ck $(( RC == 0 ? 0 : 1 )) "(a)(i) a parent-only terminal the parent recheck reads is no finding (got $RC)"
ck "$(has "$OUT" 'released by the parent recheck bmis0001'; echo $?)" "(a)(i) ... a worktree dispatch is released by the parent recheck"
ck "$(has "$OUT" 'every live id parent-witnessed 1 (1 ids)'; echo $?)" "(a)(i) ... and counted there"
# (i) the same through CC's queue row, which the recheck accepts for a Bash launch by its <tool-use-id>;
# a second agent has two live ids and a witness for one: the recheck holds it, the other id is classed
H=$(new_home aq)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home aq"; exit 1; }
{ tool_use toolu_b9 Bash; bash_launch toolu_b9 bque0001; } > "$(agents_dir "$H")/agent-aque.jsonl"
{ tool_use toolu_c1 Bash; bash_launch toolu_c1 btwo0001; tool_use toolu_c2 Bash; bash_launch toolu_c2 btwo0002; } > "$(agents_dir "$H")/agent-atwo.jsonl"
{ dispatch "$(agents_dir "$H")/agent-aque.jsonl" toolu_d2 worktree
  queued_row "$(printf '<task-notification>\n<task-id>bque0001</task-id>\n<tool-use-id>toolu_b9</tool-use-id>\n<status>completed</status>\n</task-notification>')"
  queued_row "$(printf '<task-notification>\n<task-id>btwo0001</task-id>\n<tool-use-id>toolu_c1</tool-use-id>\n<status>completed</status>\n</task-notification>')"
} >> "$(parent_of "$H")"
run "$H" "${SINCE[@]}"
ck "$(has "$OUT" 'released by the parent recheck bque0001'; echo $?)" "(a)(i) a queued Bash witness with its <tool-use-id> releases the agent"
ck "$(has "$OUT" 'parent-witnessed btwo0001'; echo $?)" "(a)(i) a witnessed id of an agent with another live id is held, not released"
ck "$(has "$OUT" 'no terminal seen btwo0002'; echo $?)" "(a)(i) ... and the unwitnessed id is classed on its own"
ck $(( RC == 0 ? 0 : 1 )) "(a)(i) ... none of it is a finding (got $RC)"
# (i) eligibility: a dispatch without isolation "worktree" is never rechecked by the hook
H=$(new_home ap)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home ap"; exit 1; }
{ tool_use toolu_b10 Bash; bash_launch toolu_b10 bpln0001; } > "$(agents_dir "$H")/agent-apln.jsonl"
{ dispatch "$(agents_dir "$H")/agent-apln.jsonl" toolu_d3 plain; user_notice bpln0001 completed; } >> "$(parent_of "$H")"
run "$H" "${SINCE[@]}"
ck "$(has "$OUT" 'parent-witnessed bpln0001'; echo $?)" "(a)(i) a plain dispatch is parent-witnessed, not released"
ck "$(has "$OUT" '(not a worktree dispatch'; echo $?)" "(a)(i) ... with the reason"
ck "$(has "$OUT" 'released by the parent recheck bpln0001'; [[ $? -ne 0 ]]; echo $?)" "(a)(i) ... and never says released"
# (ii) a parent-only terminal neither function reads (a queued row for an async agent): MISREAD
H=$(new_home a1)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home a1"; exit 1; }
{ tool_use toolu_a3 Agent; async_launch toolu_a3 amisq000000000001; } > "$(agents_dir "$H")/agent-amisq.jsonl"
queued_row "$(notice amisq000000000001 completed 'Agent "x" finished')" >> "$(parent_of "$H")"
run "$H" "${SINCE[@]}"
ck $(( RC == 1 ? 0 : 1 )) "(a)(ii) a parent-only terminal neither function reads exits 1 (got $RC)"
ck "$(has "$OUT" 'MISREAD amisq000000000001'; echo $?)" "(a)(ii) the stuck id is classed MISREAD"
ck "$(has "$OUT" 'queue-operation content in the parent transcript'; echo $?)" "(a)(ii) the form names the row and where it was"
ck "$(has "$OUT" 'consumer replay: MISREAD 1'; echo $?)" "(a)(ii) slot MISREAD 1"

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
{ tool_use toolu_a4 Agent; async_launch toolu_a4 ares0000000000001; } > "$(agents_dir "$H")/agent-ares.jsonl"
queued_row "$(printf '<task-notification>\n<task-id>ares0000000000001</task-id>\n<status>completed</status>\n<summary>done</summary>\n<result>the log said it will notify again</result>\n</task-notification>')" >> "$(parent_of "$H")"
run "$H" "${SINCE[@]}"
ck "$(has "$OUT" 'MISREAD ares0000000000001'; echo $?)" "(a) interim wording quoted inside <result> does not hide a final notice"

H=$(new_home a4)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home a4"; exit 1; }
{ tool_use toolu_b6 Bash; bash_launch toolu_b6 brun0001; tool_use toolu_o1 TaskOutput
  quoted_in_result toolu_o1 '{"task_id":"brun0001","status":"running"}'; } > "$(agents_dir "$H")/agent-arun.jsonl"
run "$H" "${SINCE[@]}"
ck $(( RC == 0 ? 0 : 1 )) "(a) a task reply reporting the id still running is no terminal (got $RC)"
ck "$(has "$OUT" 'no terminal seen brun0001'; echo $?)" "(a) ... the id is listed as no terminal seen"

# ---- (n) a run of NUL bytes earlier in a transcript hides no later row ------------------------------
H=$(new_home n)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home n"; exit 1; }
{ printf '\0\0\0\0\n'; tool_use toolu_b8 Bash; bash_launch toolu_b8 bnul0002; attachment_notice bnul0002 completed; } > "$(agents_dir "$H")/agent-anul.jsonl"
run "$H" "${SINCE[@]}"
ck $(( RC == 0 ? 0 : 1 )) "(n) a launch after a NUL-filled line is still read (got $RC)"
ck "$(has "$OUT" 'launch: 3 announcements, 0 not counted'; echo $?)" "(n) ... and counted by both readers"

# (n) a NUL block with no newline after it runs straight into the next row (62 of 95 blocks on disk,
# 2026-12-12): every reader of the replay's own still reads that row. Agent anglu: a glued
# announcement and a glued terminal notice. Agent anglw: its worktree dispatch, its witness and a
# waiting notice, each glued, in the parent.
NULS() { printf '\0\0\0\0'; }
H=$(new_home n2)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home n2"; exit 1; }
{ tool_use toolu_b12 Bash; NULS; bash_launch toolu_b12 bglu0001; NULS; attachment_notice bglu0001 completed; } > "$(agents_dir "$H")/agent-anglu.jsonl"
{ tool_use toolu_b13 Bash; bash_launch toolu_b13 bglu0002; } > "$(agents_dir "$H")/agent-anglw.jsonl"
{ NULS; dispatch "$(agents_dir "$H")/agent-anglw.jsonl" toolu_d4 worktree; NULS; user_notice bglu0002 completed
  NULS; user_notice aglu0300000001 completed 'Agent "probe agent" is waiting on its own background work'; } >> "$(parent_of "$H")"
# the cache-hold ledger is appended on the same disk: a glued row there, and every row after it, is read
{ NULS; printf '{"at":"%s","kind":"would-alert","task":"agent"}\n' "$T1"; printf '{"at":"%s","kind":"would-alert","task":"shell"}\n' "$T2"; } >> "$H/.local/state/dhx-cachehold/ledger.jsonl"
run "$H" "${SINCE[@]}"
ck $(( RC == 0 ? 0 : 1 )) "(n) rows a NUL block runs into: no finding (got $RC)"
ck "$(has "$OUT" 'launch: 4 announcements, 0 not counted'; echo $?)" "(n) ... a glued announcement is counted by the second reader"
ck "$(has "$OUT" '0 counted launches with no announcement'; echo $?)" "(n) ... so no counted launch lacks its announcement"
ck "$(has "$OUT" 'stuck: 1 of 3 launch-bearing transcripts'; echo $?)" "(n) ... a glued terminal notice ends its launch"
ck "$(has "$OUT" 'released by the parent recheck bglu0002'; echo $?)" "(n) ... a glued dispatching Agent call is found (worktree)"
ck "$(has "$OUT" 'waiting: 2 waiting notices, the WAITING pattern matches 2'; echo $?)" "(n) ... a glued waiting notice is tested"
ck "$(has "$OUT" 'held: held-task rows by kind · shell 2 · agent 1'; echo $?)" "(n) ... a glued ledger row, and the row after it, are counted"
# a glued terminal neither hook function reads (a queued row for an async agent) is still MISREAD
H=$(new_home n3)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home n3"; exit 1; }
{ tool_use toolu_a6 Agent; NULS; async_launch toolu_a6 amglu000000000001; } > "$(agents_dir "$H")/agent-amglu.jsonl"
{ NULS; queued_row "$(notice amglu000000000001 completed 'Agent "x" finished')"; } >> "$(parent_of "$H")"
run "$H" "${SINCE[@]}"
ck "$(has "$OUT" 'MISREAD amglu000000000001'; echo $?)" "(n) a glued terminal the hook does not read is MISREAD, never 'no terminal seen'"
ck "$(has "$OUT" 'launch: 3 announcements, 0 not counted'; echo $?)" "(n) ... and its glued async announcement is counted"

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

# a field-less launch row counts only in an agent the hook checks (2026-12-17): a plain or nested
# worktree dispatch is listed as untracked and is no finding; a tracked worktree dispatch still is
H=$(new_home d3)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home d3"; exit 1; }
{ tool_use toolu_b20 Bash; bash_launch toolu_b20 bunt0001 nofield; } > "$(agents_dir "$H")/agent-aunt.jsonl"
dispatch "$(agents_dir "$H")/agent-aunt.jsonl" toolu_d20 plain >> "$(parent_of "$H")"
run "$H" "${SINCE[@]}"
ck $(( RC == 0 ? 0 : 1 )) "(d) a field-less launch in a plain dispatch is no finding: exit 0 (got $RC)"
ck "$(has "$OUT" 'untracked bunt0001 announced (running)'; echo $?)" "(d) ... it is listed as untracked"
ck "$(has "$OUT" 'not a worktree dispatch: the hook never checks this agent'; echo $?)" "(d) ... with the reason"
ck "$(has "$OUT" '0 not counted by the function in agents the hook checks'; echo $?)" "(d) ... and not counted as a mismatch"
H=$(new_home d4)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home d4"; exit 1; }
{ tool_use toolu_b21 Bash; bash_launch toolu_b21 bnst0001 nofield; } > "$(agents_dir "$H")/agent-anst.jsonl"
dispatch "$(agents_dir "$H")/agent-anst.jsonl" toolu_d21 worktree /home/u/repo/.claude/worktrees/lane >> "$(parent_of "$H")"
run "$H" "${SINCE[@]}"
ck $(( RC == 0 ? 0 : 1 )) "(d) a field-less launch in a nested worktree dispatch is no finding: exit 0 (got $RC)"
ck "$(has "$OUT" 'untracked bnst0001 announced (running)'; echo $?)" "(d) ... it is listed as untracked"
ck "$(has "$OUT" 'a nested worktree dispatch: the hook never checks this agent'; echo $?)" "(d) ... with the nested reason"
H=$(new_home d5)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home d5"; exit 1; }
{ tool_use toolu_b22 Bash; bash_launch toolu_b22 bwt0001 nofield; } > "$(agents_dir "$H")/agent-awt.jsonl"
dispatch "$(agents_dir "$H")/agent-awt.jsonl" toolu_d22 worktree >> "$(parent_of "$H")"
run "$H" "${SINCE[@]}"
ck $(( RC == 1 ? 0 : 1 )) "(d) a field-less launch in a tracked worktree dispatch exits 1 (got $RC)"
ck "$(has "$OUT" 'MISMATCH bwt0001 announced (running)'; echo $?)" "(d) ... it is a mismatch"
ck "$(has "$OUT" 'a tracked worktree dispatch'; echo $?)" "(d) ... naming the tracked dispatch"
ck "$(has "$OUT" 'consumer replay: LAUNCH MISMATCH 1'; echo $?)" "(d) ... slot LAUNCH MISMATCH 1"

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
H=$(new_home g3)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home g3"; exit 1; }
sed -i 's/^parent_witnesses() {/parent_witnesses_renamed() {/' "$H/.local/share/dhx-guards/current/dhx/dhx-agent-leak-check.sh"
run "$H" "${SINCE[@]}"
ck $(( RC == 2 ? 0 : 1 )) "(g)(iii) parent_witnesses missing from the hook exits 2 (got $RC)"
ck "$(has "$OUT" 'consumer replay: ERROR: parent_witnesses could not be cut'; echo $?)" "(g)(iii) slot names it"
ck "$(has "$OUT" 'stuck: ERROR'; echo $?)" "(g)(iii) stuck is an error, never a clean"
printf '{"v":1}\n' > "$H/.cache/dhx/cache-telemetry/state-$SID.json"
run "$H" "${SINCE[@]}"
ck $(( RC == 2 ? 0 : 1 )) "(g)(iii) ... still exit 2 beside an independent finding (got $RC)"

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
ck $(( RC == 2 ? 0 : 1 )) "(h) a finding beside a reader error exits 2: the window was not all read (got $RC)"
ck "$(has "$OUT" '· NATIVE ABSENT'; echo $?)" "(h) ... and the slot still names the finding after the error"
ck "$(grep -qx '2026-01-01T00:00:00Z' "$ST"; echo $?)" "(h) ... and the stamp does not move, so the unread window is read next time"

# ---- (w) the window: a parent that moved re-joins its agents; a traversal error stops the stamp ----
H=$(new_home w)
[[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home w"; exit 1; }
ST="$H/.local/state/dhx-consumer-replay/last-run"
{ tool_use toolu_a5 Agent; async_launch toolu_a5 awin0000000000001; } > "$(agents_dir "$H")/agent-awin.jsonl"
# every transcript an hour old, inside run 1's 7-day default and older than the stamp run 1 writes
find "$H/.ccs" -type f -exec touch -d '1 hour ago' {} +
run "$H"
ck "$(has "$OUT" 'no terminal seen awin0000000000001'; echo $?)" "(w) run 1: the launch has no terminal yet"
ck "$(grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$' "$ST"; echo $?)" "(w) run 1 wrote its stamp"
# only the parent changes after the stamp; run 2 reads from run 1's own stamp
queued_row "$(notice awin0000000000001 completed 'Agent "x" finished')" >> "$(parent_of "$H")"
run "$H"
ck "$(has "$OUT" 'transcripts: 2 agent (2 of them only because their parent session moved)'; echo $?)" "(w) run 2 reads the unchanged agent transcript because its parent moved"
ck "$(has "$OUT" 'MISREAD awin0000000000001'; echo $?)" "(w) run 2 joins the parent's late terminal to it"

if [[ "$(id -u)" -eq 0 ]]; then
  echo "SKIP (w) unreadable directory: running as root, a mode-000 directory stays readable"
else
  H=$(new_home w2)
  [[ -n "$H" && -d "$H" ]] || { echo "FAIL fixture setup: new_home w2"; exit 1; }
  ST="$H/.local/state/dhx-consumer-replay/last-run"
  mkdir -p "$(dirname "$ST")"; printf '2026-01-01T00:00:00Z\n' > "$ST"
  LOCKED="$H/.ccs/shared/context-groups/default/projects/-locked"
  mkdir -p "$LOCKED" && chmod 000 "$LOCKED"
  run "$H"
  chmod 755 "$LOCKED"
  ck $(( RC == 2 ? 0 : 1 )) "(w) an unreadable directory under the root exits 2 (got $RC)"
  ck "$(has "$OUT" 'consumer replay: ERROR: find under'; echo $?)" "(w) ... the slot names the failed traversal"
  ck "$(grep -qx '2026-01-01T00:00:00Z' "$ST"; echo $?)" "(w) ... and the stamp does not move"
fi

echo "$PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
