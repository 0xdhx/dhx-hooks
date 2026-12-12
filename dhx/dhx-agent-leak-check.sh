#!/usr/bin/env bash
# dhx-agent-leak-check.sh — SubagentStop hook
# Patterns: HP-009, HP-011, HP-021, HP-099, HP-100
#
# 2026-05-08 event migration: PostToolUse:Agent → SubagentStop. PostToolUse:Agent
# fires AT DISPATCH for run_in_background=true (HP-011 addendum) — the leak
# check would diff against an empty post-state because the subagent hadn't run
# yet. SubagentStop fires on actual subagent completion (HP-021, CC 2.1.112).
# Stdin schema changes (HP-021): no `tool_input.*` keys; isolation context
# restored from sidecar metadata file written by dhx-agent-leak-snapshot.sh.
# Old-shape fallback retained on `session_id` reads only for the transition
# window per HP-012 (stale-snapshot CC processes may still deliver legacy shape).
#
# D-08: atomic mv-claim before diff to resolve concurrent-SubagentStop race.
# D-10: strict schema validation — missing required field → DETECTION GAP.
# D-12: nullglob discipline on every ${SESSION}-* glob expansion.
# D-13: scan ALL orphan .pre files regardless of META_FILES count.
# D-14/SC#10: pre-existing ${SESSION}.pre files from old registration are
#             silently skipped under new check.sh (HP-012 transition window).
#
# 2026-10-27 identity pairing (decisions.md 2026-10-27, reverses Phase 8 D-07's FIFO).
# SubagentStop fires at every turn end of every subagent, including harness phantoms
# (agent_type "") and a real agent's early stop while its own background work runs.
# Pairing by arrival order let those stops claim a record and diff too soon, so a later
# write went unreported. Now:
#   - a stop with an empty agent_type is a harness phantom: exit silently, claim nothing;
#   - the stopping agent's dispatch id is read from <agent_transcript_path minus .jsonl>
#     .meta.json `toolUseId` (HP-099), and only the schema-v2 record whose tool_use_id
#     equals it is claimed — never another record, and the old lost-race retry is gone;
#   - while the agent's own transcript shows a live background launch (an async child
#     Agent, or a Bash call moved to the background) the stop is not final: claim nothing;
#   - an unresolvable identity claims nothing and reports the records it could not check;
#     a schema-v1 record (written before this change, no id) is never claimed and is
#     reported, preserved on disk (operator choice "Exact match only", 2026-10-27).
#
# 2026-12-12 parent recheck (decisions.md row of that date; operator picks in
# reports/2026-12-12-presteer-leak-recheck-parent-evidence/). A stop deferred on live work writes
# <record>.deferred; dhx-agent-leak-relay.sh re-runs this hook from the parent when Claude Code
# never delivers the work's finish notice to the agent, and the check claims only once every live
# id has a parent witness (parent_witnesses) at least RECHECK_GRACE old and the agent has not run
# since that stop (agent_resumed).
# The design's pre-steer record (a no-op here-doc, so the line stands on its own for the commit gate):
: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-12-12-presteer-leak-recheck-parent-evidence/presteer-release-1.json
PRESTEER_EVIDENCE

set -euo pipefail   # MIRROR existing check.sh; pipefail-safe via // empty + || true

# WR-02: explicit schema-version compatibility window. Bump these in lockstep
# with snapshot.sh's `schema_version: N` payload when the D-02 schema evolves.
# Sidecars outside [SCHEMA_MIN_SUPPORTED..SCHEMA_MAX_SUPPORTED] surface as a
# DETECTION GAP (version-skew), preserved on disk for forensic inspection.
# Without this, a future v2 sidecar would parse fine but be interpreted under
# v1 field semantics — silent data corruption across the HP-012 transition window.
SCHEMA_MIN_SUPPORTED=1
SCHEMA_MAX_SUPPORTED=2   # v2 (2026-10-27) adds tool_use_id; v1 is accepted but never pairable

INPUT=$(cat)

if ! command -v jq >/dev/null 2>&1; then exit 0; fi

# Stdin fields used: session_id, agent_type, agent_transcript_path, transcript_path (HP-021);
# leak_recheck_marker only from dhx-agent-leak-relay.sh (below — CC never sends that key).
SESSION=$(jq -r '.session_id // empty' <<<"$INPUT" 2>/dev/null)
[[ -n "$SESSION" ]] || exit 0

# 2026-12-12 parent recheck (decisions.md row of that date). A stop deferred on live background
# work writes <record>.deferred; when Claude Code never delivers the work's finish notice to the
# agent, no later stop comes, so the parent relay re-runs this hook with the marker's path. The
# agent's identity and transcripts then come from the marker, never from stdin.
RECHECK_MARKER=$(jq -r '.leak_recheck_marker // empty | strings' <<<"$INPUT" 2>/dev/null)
if [[ -n "$RECHECK_MARKER" ]]; then
  [[ "$RECHECK_MARKER" == "$HOME/.cache/dhx/agent-leak-${SESSION}-"*.deferred && -f "$RECHECK_MARKER" ]] || exit 0
  jq -e 'type == "object"' "$RECHECK_MARKER" >/dev/null 2>&1 || exit 0
  AGENT_TYPE=$(jq -r '.agent_type // empty | strings' "$RECHECK_MARKER")
  STOP_TRANSCRIPT=$(jq -r '.agent_transcript_path // empty | strings' "$RECHECK_MARKER")
  PARENT_TRANSCRIPT=$(jq -r '.parent_transcript_path // empty | strings' "$RECHECK_MARKER")
  [[ -n "$AGENT_TYPE" && -f "$STOP_TRANSCRIPT" && -f "$PARENT_TRANSCRIPT" ]] || exit 0
else
  PARENT_TRANSCRIPT=$(jq -r '.transcript_path // empty | strings' <<<"$INPUT" 2>/dev/null)
  # Harness phantom (away_summary / compaction fork, CC 2.1.312): no dispatch's completion.
  AGENT_TYPE=$(jq -r '.agent_type // empty' <<<"$INPUT" 2>/dev/null)
  if [[ -z "$AGENT_TYPE" ]]; then
    exit 0
  fi
  # HP-099 identity bridge: CC writes subagents/agent-<id>.meta.json beside the transcript,
  # its toolUseId equal to the dispatching Agent call's tool_use_id (snapshot.sh records it).
  STOP_TRANSCRIPT=$(jq -r '.agent_transcript_path // empty' <<<"$INPUT" 2>/dev/null)
fi
# Harness summary forks (agent_summary / away_summary) also fire SubagentStop, with a
# NON-EMPTY agent_type and an agent_transcript_path naming a file that never exists
# (measured 2026-10-28, CC 2.1.312: every real agent of that session had its transcript).
# Like the empty-agent_type phantom above, such a stop is no dispatch's completion.
if [[ -n "$STOP_TRANSCRIPT" && ! -e "$STOP_TRANSCRIPT" ]]; then
  exit 0
fi
STOP_TUID=""
STOP_META=""
if [[ "$STOP_TRANSCRIPT" == *.jsonl ]]; then
  STOP_META="${STOP_TRANSCRIPT%.jsonl}.meta.json"
  STOP_TUID=$(jq -r '.toolUseId // empty | strings' "$STOP_META" 2>/dev/null || true)
fi

# Live background work in the stopping agent's own transcript — the semantics of
# forgefinder .claude/hooks/ff-subagent-complete.sh live_children(), not sourced from it.
# A launch is a user-entry tool_result row whose toolUseResult (an object; MCP results are an
# array or a string) carries one of three structured fields: status "async_launched" with a
# string agentId (an async Agent; a Workflow launch carries a taskId and no agentId), a string
# backgroundTaskId (a Bash call moved to the background, every wording of CC's renderer), or a
# string resumedAgentId (a SendMessage that resumes a finished child). FIELDS ONLY since
# 2026-10-28: the result text is not read. Over 38,747 transcripts on disk every row carrying
# one of those fields was that launch, while the text rule had missed the 86 resumes CC
# 2.1.197-2.1.231 worded "resumed from transcript" and would miss the next rewording the same
# way. A Read of a file quoting a launch text carries no such field, so it forges nothing.
# A launch is live until a later terminal event for its id; the last event per id wins.
# Three terminal events, read in two envelopes (2026-12-12):
#   1. a <task-notification> for that <task-id> with a terminal <status>, in a row the harness
#      marks as a notification: a type "user" row with origin.kind "task-notification" (its
#      string content), or a type "attachment" row whose attachment is a queued_command with
#      origin.kind "task-notification" (its .prompt). CC delivers most completions in a subagent
#      transcript as the attachment (every such row on disk 2.1.285-2.1.346 carries the origin;
#      22,619 rows); reading only user rows left 42 of 45 launch-bearing 2.1.34x transcripts
#      ending live, so their agents were never checked.
#   2. a TaskStop reply that is not is_error and whose toolUseResult object carries a string
#      task_id (1,818 rows on disk, every one a TaskStop reply);
#   3. a TaskStop reply recorded with no toolUseResult, its object only as JSON text in the
#      tool_result content (56 successes on disk, 2.1.179-2.1.341), read only when the result
#      answers an assistant tool_use named TaskStop, so another tool printing that JSON ends
#      nothing. A failed stop is a string toolUseResult with is_error, and ends nothing.
# Every non-error TaskStop reply ends the task, including CC's "may still be running: the machine
# that runs it did not confirm the stop … no notice will come when it ends": no later event
# follows, so waiting would mean the check never runs, while checking now still sees every
# write made so far. A later resumedAgentId makes a stopped agent live again.
# A `completed` that CC marks interim does not end a launch, in either envelope: its <note> says
# "background work of its own still running" (the child stopped with its own background work
# running) or "will notify again" (late messages resume it) — the two interim forms of CC
# 2.1.312's agent notification builder (close review round 2, 2026-10-28; HP-099 addendum).
# Only the <note> is read: it is CC's fixed text, while <result> carries the child's own words,
# which may quote either phrase (round 4). A row without the notification origin — an agent
# prompt, a coordinator message, a queued prompt the person typed — QUOTING a notification
# releases nothing (close review 2026-10-28).
# HARNESS-FORMAT COUPLING, and which way each change fails: a renamed launch field makes every
# stop look final (an early check, the pre-2026-10-27 behaviour); a change to the notification
# tags, the note wording, the origin marker, the attachment envelope or the TaskStop name or
# task_id field leaves the launch live, so the agent's record is never claimed and the agent
# is NEVER CHECKED — not a safe direction (decisions.md 2026-12-12). The interim note wording
# has no structural twin. scripts/verify-cc-leak-check-wording.sh pins the JavaScript builds
# and reports compiled builds (2.1.339 on) UNMEASURED; the transcript-replay brief
# (.planning/backlog/2026-12-10-event-sample-replay-for-compiled-cc-builds.md) carries both
# 2026-12-12 forms in its sample list.
live_background_work() {
  jq -nrR '
    def texts: if type == "string" then . elif type == "array" then (.[] | select(type == "object" and .type == "text") | .text | strings) else empty end;
    def results: .message.content | select(type == "array") | .[] | select(type == "object" and .type == "tool_result");
    def launched:
      select(.type == "user" and any(results; true))
      | .toolUseResult | select(type == "object")
      | ((select(.status == "async_launched") | .agentId), .backgroundTaskId, .resumedAgentId)
      | select(type == "string" and . != "")
      | ["L", .];
    def notices:
      (select(.type == "user" and (.origin | type) == "object" and .origin.kind == "task-notification")
       | .message.content | texts),
      (select(.type == "attachment") | .attachment
       | select(type == "object" and .type == "queued_command"
                and (.origin | type) == "object" and .origin.kind == "task-notification")
       | .prompt | texts);
    def notified:
      notices
      | scan("<task-notification>[\\s\\S]*?</task-notification>") as $blk
      | $blk | [ (capture("<task-id>(?<v>[^<]+)</task-id>") | .v), (capture("<status>(?<v>[^<]+)</status>") | .v) ]
      | select(length == 2 and (.[1] | test("^(completed|failed|killed|stopped)$")))
      | select(([$blk | capture("<note>(?<v>[^<]*)</note>") | .v] | first // ""
                | contains("background work of its own still running") or contains("will notify again")) | not)
      | ["T", .[0]];
    def stop_calls:
      select(.type == "assistant") | .message.content | select(type == "array") | .[]
      | select(type == "object" and .type == "tool_use" and .name == "TaskStop")
      | .id | strings | ["S", .];
    def stopped:
      select(.type == "user") as $row
      | $row | results | select(.is_error != true) as $res
      | if ($row.toolUseResult | type) == "object" then
          ($row.toolUseResult.task_id | select(type == "string" and . != "") | ["T", .])
        elif $row.toolUseResult == null then
          ($res.tool_use_id | strings) as $call
          | ($res.content | texts | fromjson? | select(type == "object") | .task_id
             | select(type == "string" and . != "") | ["P", $call, .])
        else empty end;
    def events: select(type == "object") | (launched, notified, stop_calls, stopped);
    reduce (inputs | (if startswith("\u0000") then sub("^\u0000+"; "") else . end) | fromjson? // empty | events) as $e ({live: {}, stops: {}};
      if   $e[0] == "L" then .live[$e[1]] = true
      elif $e[0] == "T" then .live[$e[1]] = false
      elif $e[0] == "S" then .stops[$e[1]] = true
      elif .stops[$e[1]] then .live[$e[2]] = false
      else . end)
    | .live | to_entries[] | select(.value) | .key
  ' "$1"
}

# ============================================================================
# 2026-12-12 parent recheck: a finish notice Claude Code never delivers.
# Measured 2026-12-12 (decisions.md row of that date; evidence
# reports/2026-12-12-presteer-leak-recheck-parent-evidence/): over every worktree agent on disk
# whose launch the reader left live, the only finish record was a queue row in the PARENT
# transcript, {"type":"queue-operation","operation":"enqueue","content":"<task-notification>…"};
# on 2.1.285+ (16 ids, all background Bash) the agent never received the notice, 12 queued while
# it ran, 4 after its last row. Such a row has no origin field, and a prompt typed while the
# session is busy is queued the same way, so it counts only for a background Bash launch, only
# when its <tool-use-id> equals the launching call's id (2,049 of 2,049 recent queued Bash notices
# carry it). Other launch kinds count only via an origin-marked notification row, as in the agent's
# own transcript, and only when newer than the latest launch of that id: an agent id comes back
# with a resume, so an old finish must not close a newer launch. A Bash id is fresh per launch,
# and a command that ends at once is queued 25-45 ms BEFORE its launch row is stamped (6 of the
# 134 pre-2.1.285 cases), so Bash rows are not ordered by time.
# ============================================================================
RECHECK_GRACE="${DHX_AGENT_LEAK_RECHECK_GRACE:-60}"   # s; an idle agent resumed within 7.4 s of its notice in 62/64 measured cases

now_epoch() { if [[ -n "${DHX_AGENT_LEAK_NOW:-}" ]]; then printf '%s' "$DHX_AGENT_LEAK_NOW"; else date +%s; fi; }   # test seam

# The latest launch of each live id: [{id, kind (bash|agent|resume), tool_use_id, ts}] as JSON.
launch_info() {   # <agent transcript> <newline-separated live ids>
  jq -ncR --arg live "$2" '
    ($live | split("\n") | map(select(. != ""))) as $ids
    | [ inputs | (if startswith("\u0000") then sub("^\u0000+"; "") else . end) | fromjson? // empty | select(type == "object" and .type == "user") as $r
        | ([$r.message.content | select(type == "array") | .[] | select(type == "object" and .type == "tool_result") | .tool_use_id | strings] | first // "") as $tu
        | $r.toolUseResult | select(type == "object")
        | ( (select(.status == "async_launched") | .agentId | strings | {id: ., kind: "agent"}),
            (.backgroundTaskId | strings | {id: ., kind: "bash"}),
            (.resumedAgentId | strings | {id: ., kind: "resume"}) )
        | select(.id != "" and (.id as $i | $ids | index($i)))
        | . + {tool_use_id: $tu, ts: ($r.timestamp // "" | strings)} ]
    | group_by(.id) | map(last)' "$1"
}

# For each launch in $2 (launch_info JSON), the newest witness in the parent transcript $1 that
# the rule above accepts, as "<id>\t<epoch>" lines; an unwitnessed id prints nothing. Only rows
# holding one of the ids are parsed (a fixed-string prefilter), so cost follows those rows.
# The prefilter reads as text (-a): a transcript holding a NUL block (a zero-filled region left by
# an unclean VM stop) is binary to grep, which then prints no line past it and drops the witness.
# Every transcript reader here strips leading NULs before parsing a row: such a block runs straight
# into the next row (62 of the 89 mid-file blocks on 2026-12-12), and `fromjson?` would drop that row.
parent_witnesses() {   # <parent transcript> <launches json>
  local pats
  pats=$(jq -r '.[].id' <<<"$2") || return 0
  [[ -n "$pats" ]] || return 0
  grep -a -F -- "$pats" "$1" 2>/dev/null | jq -nrR --argjson L "$2" '
    def texts: if type == "string" then . elif type == "array" then (.[] | select(type == "object" and .type == "text") | .text | strings) else empty end;
    def tag($t): [capture("<" + $t + ">(?<v>[^<]*)</" + $t + ">") | .v] | first // "";
    def marked:
      (select(.type == "user" and (.origin | type) == "object" and .origin.kind == "task-notification") | .message.content | texts),
      (select(.type == "attachment") | .attachment
       | select(type == "object" and .type == "queued_command" and (.origin | type) == "object" and .origin.kind == "task-notification")
       | .prompt | texts);
    def queued: select(.type == "queue-operation" and .operation == "enqueue") | .content | strings;
    [ inputs | (if startswith("\u0000") then sub("^\u0000+"; "") else . end) | fromjson? // empty | select(type == "object") | . as $row
      | (($row | marked | ["M", .]), ($row | queued | ["Q", .])) as [$src, $txt]
      | $txt | scan("<task-notification>[\\s\\S]*?</task-notification>")
      | select((tag("status") | test("^(completed|failed|killed|stopped)$"))
               and ((tag("note") | contains("background work of its own still running") or contains("will notify again")) | not))
      | {id: tag("task-id"), tu: tag("tool-use-id"), src: $src, ts: ($row.timestamp // "" | strings)} ]
    as $W
    | $L[] as $l
    | [ $W[] | select(.id == $l.id and .ts != "" and ($l.kind == "bash" or .ts > $l.ts)
                      and (.src == "M" or ($l.kind == "bash" and $l.tool_use_id != "" and .tu == $l.tool_use_id))) | .ts ]
    | max // empty
    | "\($l.id)\t\(.[0:19] + "Z" | fromdateiso8601)"' 2>/dev/null
}

# Did the agent run again after the stop that wrote marker $1? A user or assistant row, or a
# delivered notice, past the stop's byte offset AND stamped after the stop. Byte size alone is
# not enough: CC appends bookkeeping rows after a stop (prompt_snapshot, a SubagentStop
# hook_success), and the final assistant row can land on disk just after the hooks start.
agent_resumed() {   # <marker>
  local off at
  off=$(jq -r '.agent_offset // empty' "$1" 2>/dev/null); at=$(jq -r '.stopped_at // empty' "$1" 2>/dev/null)
  [[ "$off" =~ ^[0-9]+$ && -n "$at" ]] || return 0   # unreadable marker: treat as resumed (claim nothing)
  tail -c "+$((off + 1))" -- "$STOP_TRANSCRIPT" 2>/dev/null | jq -enR --arg at "$at" '
    [ inputs | (if startswith("\u0000") then sub("^\u0000+"; "") else . end) | fromjson? // empty | select(type == "object" and ((.timestamp // "") | strings) > $at)
      | select(.type == "user" or .type == "assistant"
               or (.type == "attachment" and ((.attachment | objects | .type) // "") == "queued_command")) ]
    | length > 0' >/dev/null 2>&1
}

CACHE="$HOME/.cache/dhx"

# 2026-10-28 parent relay (decisions.md 2026-10-28): SubagentStop output reaches only the
# stopping subagent's transcript (HP-021), so every verdict this hook prints is ALSO
# published to a session-scoped mailbox that dhx-agent-leak-relay.sh drains into the
# parent session. One file per distinct text (sha256 prefix), so a gap repeated on every
# stop is one verdict; a text already pending, confirmed or undelivered is not re-published.
# Returns non-zero only when a NEW verdict could not be written.
MAILBOX="${DHX_AGENT_LEAK_MAILBOX_DIR:-$CACHE}"   # test seam; the relay honours the same variable
publish_verdict() {
  local text="$1" vid base tmp
  vid=$(printf '%s' "$text" | sha256sum | cut -c1-16) || return 1
  base="$MAILBOX/agent-leak-verdict-${SESSION}-${vid}"
  [[ -e "${base}.txt" || -e "${base}.confirmed" || -e "${base}.undelivered" ]] && return 0
  mkdir -p "$MAILBOX" 2>/dev/null || return 1
  tmp="${base}.tmp.$$"
  printf '%s\n' "$text" > "$tmp" 2>/dev/null && mv -f "$tmp" "${base}.txt" 2>/dev/null && return 0
  rm -f "$tmp" 2>/dev/null
  return 1
}
# Print a verdict read from stdin, as before, and publish it for the parent relay.
emit() {
  local text
  text=$(cat)
  printf '%s\n' "$text"
  publish_verdict "$text"
}

# ============================================================================
# D-13 orphan-detection completeness (default scan-orphans-first ordering).
# Scan ALL .pre files in the session glob, regardless of whether sibling
# .meta.json sidecars exist. An orphan .pre means snapshot half-failed
# (.pre written, .meta.json write failed, atomicity rollback didn't fire).
# D-12: wrap in nullglob to prevent literal-glob-string in messages/rm.
# ============================================================================
shopt -s nullglob
PRE_FILES=("$CACHE/agent-leak-${SESSION}-"*.pre)
META_FILES=("$CACHE/agent-leak-${SESSION}-"*.meta.json)
shopt -u nullglob

# Detect orphans: .pre files whose paired .meta.json is missing.
ORPHAN_PRES=()
for pre in "${PRE_FILES[@]}"; do
  paired_meta="${pre%.pre}.meta.json"
  if [[ ! -f "$paired_meta" ]]; then
    # A sibling stop mid-claim has renamed the sidecar to <meta>.claimed.<pid>; its
    # baseline is in use, not orphaned (2026-10-27: deleting it here made the claimer
    # report a missing baseline instead of running its diff).
    shopt -s nullglob
    claimed=("${paired_meta}.claimed."*)
    shopt -u nullglob
    [[ ${#claimed[@]} -gt 0 ]] && continue
    ORPHAN_PRES+=("$pre")
  fi
done

if [[ ${#ORPHAN_PRES[@]} -gt 0 ]]; then
  cat <<DETECTGAP | emit || true
⚠ AGENT-LEAK DETECTION GAP — orphan baseline file(s) present without sidecar metadata for session ${SESSION}.

Found .pre file(s) without paired .meta.json:
${ORPHAN_PRES[*]}

The dhx-agent-leak-snapshot.sh hook half-failed (baseline written, sidecar write failed).
Leak detection for the affected dispatch(es) is BLIND because isolation context cannot be restored.
DETECTGAP
  # Cleanup orphan .pre files (snapshot's atomicity rollback didn't fire — clean up now).
  for orphan in "${ORPHAN_PRES[@]}"; do
    rm -f "$orphan" 2>/dev/null
  done
  # Continue — sibling valid pairs (if any) still need processing.
fi

# ============================================================================
# 4-state branch (D-04(d)). If no .meta.json files at all → silent skip
# (handles both legitimate non-worktree dispatch AND HP-012 transition window
# per SC#10/D-14 where pre-existing ${SESSION}.pre exists alone from old
# registration — orphan-scan above already handled cleanup).
# ============================================================================
if [[ ${#META_FILES[@]} -eq 0 ]]; then
  exit 0   # silent (D-14/SC#10: HP-012 transition window — graceful no-crash)
fi

# ============================================================================
# D-10 strict schema validation: each sidecar must have ALL required fields.
# Required: schema_version, cwd, isolation, dispatched_at, and since schema v2
# tool_use_id. (subagent_type tolerated absent → "unknown" fallback in WARNING.)
# Missing-field path → DETECTION GAP, symmetric with malformed-JSON path.
#
# BL-01 fix: schema problems on ONE sidecar must NOT block sibling valid pairs.
# Continue past malformed/missing-field metas (preserve on disk for forensics);
# accumulate SCHEMA_GAPS for a single batched DETECTION GAP message; still match
# the stopping agent's record among the surviving valid sidecars.
#
# Identity selection (HP-099, 2026-10-27): the only record this stop may claim is
# the v2 sidecar whose tool_use_id equals STOP_TUID. Filename TIMESTAMP_NS still
# keeps names unique but no longer orders anything.
# ============================================================================
TARGET_META=""
KEYED_PENDING=()   # valid v2 records — each waits for its own agent's stop
LEGACY_PENDING=()  # valid v1 records — no id, so no stop can ever be matched to one
SCHEMA_GAPS=()     # accumulate (file + reason) for batch reporting
for meta in "${META_FILES[@]}"; do
  # First: malformed JSON → record gap, preserve on disk, continue to siblings.
  if ! jq -e . "$meta" >/dev/null 2>&1; then
    PAIRED_PRE="${meta%.meta.json}.pre"
    if [[ -f "$PAIRED_PRE" ]]; then PRE_STATE="present"; else PRE_STATE="absent"; fi
    SCHEMA_GAPS+=("${meta} (malformed JSON; pair=${PAIRED_PRE} ${PRE_STATE})")
    continue
  fi

  # Second: D-10 strict schema validation — missing required field → record gap.
  # tool_use_id is required from v2 on: a v2 record without one can never be paired.
  REQUIRED=(schema_version cwd isolation dispatched_at)
  if jq -e '(.schema_version | type) == "number" and .schema_version >= 2' "$meta" >/dev/null 2>&1; then
    REQUIRED+=(tool_use_id)
  fi
  MISSING_FIELDS=()
  for field in "${REQUIRED[@]}"; do
    if ! jq -e --arg f "$field" 'has($f) and (.[$f] != null) and (.[$f] != "")' "$meta" >/dev/null 2>&1; then
      MISSING_FIELDS+=("$field")
    fi
  done
  if [[ ${#MISSING_FIELDS[@]} -gt 0 ]]; then
    PAIRED_PRE="${meta%.meta.json}.pre"
    if [[ -f "$PAIRED_PRE" ]]; then PRE_STATE="present"; else PRE_STATE="absent"; fi
    SCHEMA_GAPS+=("${meta} (missing required field(s): ${MISSING_FIELDS[*]}; pair=${PAIRED_PRE} ${PRE_STATE})")
    continue
  fi

  # WR-02: validate schema_version VALUE (not just presence). A future schema
  # bump leaves stale CC processes running v1 snapshot.sh while the new
  # check.sh expects vN — without this gate, fields are accepted under wrong
  # semantics. Outside [MIN..MAX] → record gap, preserve on disk, continue.
  SV=$(jq -r '.schema_version // empty' "$meta" 2>/dev/null)
  if ! [[ "$SV" =~ ^[0-9]+$ ]] || (( SV < SCHEMA_MIN_SUPPORTED )) || (( SV > SCHEMA_MAX_SUPPORTED )); then
    PAIRED_PRE="${meta%.meta.json}.pre"
    if [[ -f "$PAIRED_PRE" ]]; then PRE_STATE="present"; else PRE_STATE="absent"; fi
    SCHEMA_GAPS+=("${meta} (unsupported schema_version=${SV:-<empty>}; supported=${SCHEMA_MIN_SUPPORTED}..${SCHEMA_MAX_SUPPORTED}; pair=${PAIRED_PRE} ${PRE_STATE})")
    continue
  fi

  # Third: classify. v1 → never pairable. v2 → claimable only by its own agent's stop.
  if (( SV < 2 )); then
    LEGACY_PENDING+=("$meta")
    continue
  fi
  KEYED_PENDING+=("$meta")
  if [[ -n "$STOP_TUID" ]] && [[ "$(jq -r '.tool_use_id' "$meta" 2>/dev/null)" == "$STOP_TUID" ]]; then
    TARGET_META="$meta"
  fi
done

# BL-01 fix: emit a SINGLE combined DETECTION GAP listing all schema-problem
# sidecars (preserved on disk for forensic inspection), then continue with
# whatever valid pair (if any) was found. This decouples "preserve for forensics"
# from "block sibling processing" — without it, one corrupt sidecar would
# permanently block all valid sibling pairs in the same session (silent #36182
# regression).
if [[ ${#SCHEMA_GAPS[@]} -gt 0 ]]; then
  cat <<SCHEMAGAP | emit || true
⚠ AGENT-LEAK DETECTION GAP — ${#SCHEMA_GAPS[@]} sidecar(s) for session ${SESSION} have schema problems.

The following sidecar(s) cannot be parsed or are missing required field(s) per
the D-02 schema contract (schema_version, cwd, isolation, dispatched_at, and from
schema v2 tool_use_id).
Each problem pair is preserved on disk for forensic inspection (NOT cleaned up —
investigate before next dispatch). Sibling valid pairs (if any) are still being
processed below. Leak detection for the affected dispatch(es) is BLIND because
isolation context cannot be restored.

$(printf '  - %s\n' "${SCHEMA_GAPS[@]}")

Common causes:
  - Snapshot wrote partial JSON before crash (set -euo pipefail interruption).
  - Filesystem corruption or out-of-space mid-write.
  - Manual edit of the cache file.
  - Schema-version skew between snapshot.sh and check.sh (HP-012 transition window).
  - PreToolUse:Agent stdin carried no tool_use_id (HP-011 spawn-payload addendum moved).
SCHEMAGAP
fi

# A v1 record was written by the snapshot before identity pairing deployed (the
# dispatch was in flight across the commit). Its agent can never be matched, so it
# is reported and left on disk; nothing here deletes it (operator choice, 2026-10-27).
if [[ ${#LEGACY_PENDING[@]} -gt 0 ]]; then
  cat <<LEGACYGAP | emit || true
⚠ AGENT-LEAK DETECTION GAP — ${#LEGACY_PENDING[@]} record(s) for session ${SESSION} were written before identity pairing (schema v1, no dispatch id).

No stop can be matched to them, so those dispatches are NOT checked. Preserved on disk:
$(printf '  - %s\n' "${LEGACY_PENDING[@]}")
LEGACYGAP
fi

# Unresolvable stop identity: claim nothing by order — a wrong claim deletes the
# baseline the right agent's stop needs. Report what this stop could not check.
if [[ -z "$STOP_TUID" ]]; then
  if [[ ${#KEYED_PENDING[@]} -gt 0 ]]; then
    cat <<IDGAP | emit || true
⚠ AGENT-LEAK DETECTION GAP — this SubagentStop's agent identity could not be resolved for session ${SESSION}.

agent_transcript_path: ${STOP_TRANSCRIPT:-<absent>}
meta file read: ${STOP_META:-<none>} (toolUseId missing or unreadable)

Nothing was claimed. Pending dispatch record(s) this stop could not check:
$(printf '  - %s\n' "${KEYED_PENDING[@]}")
If Claude Code stopped writing subagents/agent-<id>.meta.json toolUseId (HP-099), every
worktree dispatch is unchecked until the bridge is restored.
IDGAP
  fi
  exit 0
fi

[[ -n "$TARGET_META" ]] || exit 0   # this agent dispatched no tracked worktree record

MARKER="${TARGET_META%.meta.json}.deferred"   # 2026-12-12 parent recheck (see parent_witnesses)
LIVE=""
[[ -r "$STOP_TRANSCRIPT" ]] && LIVE=$(live_background_work "$STOP_TRANSCRIPT" 2>/dev/null || true)

# A stop with live background work: save what a later check needs, in one atomic write, and
# claim nothing. The agent's own next stop usually decides (it rewrites or removes the marker);
# the parent relay acts only if no such stop comes. The status sample lets a late check tell
# what was already there at this stop from what appeared after it (operator pick, 2026-12-12).
write_marker() {
  local off launches cwd sample ok=true tmp="${MARKER}.tmp.$$"
  off=$(stat -c %s -- "$STOP_TRANSCRIPT" 2>/dev/null) || return 0
  launches=$(launch_info "$STOP_TRANSCRIPT" "$LIVE" 2>/dev/null) || launches='[]'
  [[ -n "$launches" ]] || launches='[]'
  cwd=$(jq -r '.cwd // empty' "$TARGET_META" 2>/dev/null) || cwd=""
  sample=$(git -C "${cwd:-/nonexistent}" status --porcelain 2>/dev/null) || ok=false
  if jq -n --arg at "$AGENT_TYPE" --arg tp "$STOP_TRANSCRIPT" --arg pp "${PARENT_TRANSCRIPT:-}" \
       --argjson off "$off" --arg stopped "$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" --argjson epoch "$(now_epoch)" \
       --argjson launches "$launches" --arg sample "$sample" --argjson ok "$ok" \
       '{schema: 1, agent_type: $at, agent_transcript_path: $tp, parent_transcript_path: $pp,
         agent_offset: $off, stopped_at: $stopped, stop_epoch: $epoch, launches: $launches,
         status_at_stop: (if $ok then $sample else null end)}' > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$MARKER" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  else
    rm -f "$tmp" 2>/dev/null
  fi
  return 0
}
# A resumed agent's marker is stale: remove it, unless a newer stop rewrote it meanwhile.
retire_marker() {   # <generation read before the resume test>
  local tmp="${MARKER}.stale.$$"
  mv "$MARKER" "$tmp" 2>/dev/null || return 0
  if [[ "$(jq -c '[.agent_offset, .stopped_at]' "$tmp" 2>/dev/null)" != "$1" ]]; then
    mv -n "$tmp" "$MARKER" 2>/dev/null
  fi
  rm -f "$tmp" 2>/dev/null
  return 0
}

LATE=""
if [[ -n "$RECHECK_MARKER" ]]; then
  [[ "$RECHECK_MARKER" == "$MARKER" ]] || exit 0
  GEN=$(jq -c '[.agent_offset, .stopped_at]' "$MARKER" 2>/dev/null) || exit 0
  if agent_resumed "$MARKER"; then retire_marker "$GEN"; exit 0; fi
  NOW=$(now_epoch)
  STOP_EPOCH=$(jq -r '.stop_epoch // empty' "$MARKER" 2>/dev/null) || exit 0
  [[ "$NOW" =~ ^[0-9]+$ && "$STOP_EPOCH" =~ ^[0-9]+$ ]] || exit 0
  (( NOW - STOP_EPOCH >= RECHECK_GRACE )) || exit 0
  if [[ -n "$LIVE" ]]; then
    LAUNCHES=$(launch_info "$STOP_TRANSCRIPT" "$LIVE" 2>/dev/null) || exit 0
    WIT=$(parent_witnesses "$PARENT_TRANSCRIPT" "$LAUNCHES" || true)
    for id in $LIVE; do
      w=$(awk -F'\t' -v i="$id" '$1 == i { print $2 }' <<<"$WIT")
      [[ "$w" =~ ^[0-9]+$ ]] || exit 0        # an id with no accepted witness keeps the record
      (( NOW - w >= RECHECK_GRACE )) || exit 0
    done
  fi
  # Re-confirm just before claiming, against the stop the witnesses and grace were judged for:
  # a newer stop may have rewritten the marker meanwhile, and its own pending check decides then.
  [[ "$(jq -c '[.agent_offset, .stopped_at]' "$MARKER" 2>/dev/null)" == "$GEN" ]] || exit 0
  agent_resumed "$MARKER" && exit 0
  LATE=1
elif [[ -n "$LIVE" ]]; then
  # Not this agent's final stop while its own background work is live: claim nothing.
  write_marker
  exit 0
fi

# ============================================================================
# D-08 atomic mv-claim. The `mv` syscall is atomic on POSIX filesystems. A lost
# rename means a duplicate stop of THIS agent (e.g. a block re-stop) already
# claimed its own record: exit. Never fall back to another record — the pre-
# 2026-10-27 retry re-picked the next-oldest without validation or identity.
# ============================================================================
CLAIMED_META="${TARGET_META}.claimed.$$"
mv "$TARGET_META" "$CLAIMED_META" 2>/dev/null || exit 0

# A claim retires the marker an earlier deferring stop wrote. A late claim reads it first, and
# keeps it until the comparison is done, so a failed status read can hand the record back.
STOP_SAMPLE=""; STOP_SAMPLE_OK=""
if [[ -n "$LATE" ]]; then
  STOP_SAMPLE_OK=$(jq -r 'if (.status_at_stop | type) == "string" then "yes" else "" end' "$MARKER" 2>/dev/null || true)
  STOP_SAMPLE=$(jq -r '.status_at_stop // "" | strings' "$MARKER" 2>/dev/null || true)
else
  rm -f "$MARKER" 2>/dev/null
fi

PRE="${TARGET_META%.meta.json}.pre"

# Branch: exactly one present (.meta.json claimed but paired .pre missing) → DETECTION GAP.
if [[ ! -f "$PRE" ]]; then
  cat <<DETECTGAP | emit || true
⚠ AGENT-LEAK DETECTION GAP — sidecar metadata present but baseline missing for session ${SESSION}.

Found: ${CLAIMED_META} (claimed)
Missing: ${PRE}

The dhx-agent-leak-snapshot.sh hook half-failed (sidecar written, baseline write failed).
Leak detection for this dispatch is BLIND because the pre-dispatch worktree state was not captured.
DETECTGAP
  rm -f "$CLAIMED_META" "$MARKER" 2>/dev/null
  exit 0
fi

# ============================================================================
# Branch: both present → normal compare path (D-04(d) happy case).
# Read sidecar context from CLAIMED_META (post-rename path).
# ============================================================================
CWD_FROM_SIDECAR=$(jq -r '.cwd // empty' "$CLAIMED_META" 2>/dev/null)
ISOLATION_FROM_SIDECAR=$(jq -r '.isolation // empty' "$CLAIMED_META" 2>/dev/null)
SUBAGENT_FROM_SIDECAR=$(jq -r '.subagent_type // "unknown"' "$CLAIMED_META" 2>/dev/null)

# Nested-worktree skip via SIDECAR cwd (D-04(e)) — NOT via SubagentStop stdin cwd.
if [[ "$CWD_FROM_SIDECAR" == *".claude/worktrees/"* ]]; then
  rm -f "$PRE" "$CLAIMED_META" "$MARKER" 2>/dev/null
  exit 0   # nested-worktree dispatch is intentionally not tracked
fi

[[ -n "$CWD_FROM_SIDECAR" ]] || { rm -f "$PRE" "$CLAIMED_META" "$MARKER" 2>/dev/null; exit 0; }

if [[ -n "$LATE" ]]; then
  # A late check that cannot read the checkout hands the record back for the next parent event.
  if ! POST_STATUS=$(git -C "$CWD_FROM_SIDECAR" status --porcelain 2>/dev/null); then
    mv "$CLAIMED_META" "$TARGET_META" 2>/dev/null
    exit 0
  fi
else
  POST_STATUS=$(git -C "$CWD_FROM_SIDECAR" status --porcelain 2>/dev/null || echo "")
fi
PRE_STATUS=$(cat "$PRE")

NEW=$(diff <(echo "$PRE_STATUS") <(echo "$POST_STATUS") 2>/dev/null | grep '^>' | sed 's/^> //' | head -15 || true)
HEADLINE="⚠ WORKTREE LEAK SUSPECTED — main repo modified while subagent (${SUBAGENT_FROM_SIDECAR}) with isolation=${ISOLATION_FROM_SIDECAR} ran."
ENTRIES="New entries in main repo working tree (not present before dispatch):
${NEW}"

# A late check (2026-12-12, operator pick "Status sample at the stop") ran minutes after the
# agent's last stop, against a checkout other sessions share: report what was already there at
# the stop apart from what first appeared later, and say when the 15-entry cap cut a list.
if [[ -n "$LATE" ]]; then
  lines_not_in() { awk 'NR == FNR { seen[$0] = 1; next } $0 != "" && !($0 in seen)' <(printf '%s\n' "$2") <(printf '%s\n' "$1"); }   # lines of $1 absent from $2
  capped() {   # <lines> — at most 15, with a note when more were cut
    local n; n=$(grep -c . <<<"$1" || true)
    if (( n == 0 )); then printf '  (none)'; return; fi
    head -15 <<<"$1"
    (( n > 15 )) && printf '  (15 of %s shown)' "$n"
    return 0
  }
  AGE=$(( $(now_epoch) - STOP_EPOCH ))   # both on the check's clock (stop_epoch was written by now_epoch)
  NOW_NEW=$(lines_not_in "$POST_STATUS" "$PRE_STATUS")
  HEADLINE="⚠ WORKTREE LEAK SUSPECTED (late check) — main repo modified while subagent (${SUBAGENT_FROM_SIDECAR}) with isolation=${ISOLATION_FROM_SIDECAR} ran.

Checked from the parent session ${AGE} s after the agent's last stop: its background work's finish notice never reached the agent, so no later stop of its own ran this check."
  if [[ -n "$STOP_SAMPLE_OK" ]]; then
    AT_STOP=$(lines_not_in "$STOP_SAMPLE" "$PRE_STATUS")
    GONE=$(lines_not_in "$AT_STOP" "$POST_STATUS")
    AT_STOP_SHOWN=$(awk 'NR == FNR { gone[$0] = 1; next } $0 != "" { print ($0 in gone) ? $0 "  (gone by the late check)" : $0 }' <(printf '%s\n' "$GONE") <(printf '%s\n' "$AT_STOP"))
    LATER=$(lines_not_in "$NOW_NEW" "$STOP_SAMPLE")
    NEW="${AT_STOP}${LATER}"
    ENTRIES="Present by the agent's stop (not present before dispatch):
$(capped "$AT_STOP_SHOWN")

First seen at this late check (another session's write in the shared checkout, or the agent's own background command's):
$(capped "$LATER")"
  else
    NEW="$NOW_NEW"
    ENTRIES="The checkout's status at the agent's stop was not recorded. Entries not present before dispatch, as of this late check:
$(capped "$NOW_NEW")"
  fi
fi

# Cleanup CONSUMED PAIR ONLY (siblings persist for sibling SubagentStop fires per D-03).
# On a leak the pair is deleted only after the verdict is published (2026-10-28): a failed
# publish keeps the claimed pair on disk, so the verdict can still be rebuilt by hand.
if [[ -z "$NEW" ]]; then
  rm -f "$PRE" "$CLAIMED_META" "$MARKER" 2>/dev/null
  exit 0
fi

# ============================================================================
# WARNING heredoc body — D-15 INLINED VERBATIM (no template, no preserve-from-file).
# Source: original dhx-agent-leak-check.sh lines 91-107, with three intentional
# changes ONLY: (1) added `with isolation=${ISOLATION_FROM_SIDECAR}` to the
# subject line (was bare `with isolation=worktree`), (2) `${SUBAGENT}`
# variable renamed to `${SUBAGENT_FROM_SIDECAR}` to reflect sidecar source, and
# (3) the `git stash push -u` / `git merge --no-ff` recovery recipe DELETED
# 2026-08-06 in favour of a doctrine pointer — `git stash` is prohibited on a
# shared tree (cross-repo CLAUDE.md), and this hook fires only on the shared
# primary, so the recipe taught the exact reflex the doctrine removes. Deleted
# rather than swapped, per D-2/D-7 of the 2026-05-08 council record.
# All other text is character-for-character identical to the original.
# 2026-12-12: the subject line and entry list ride ${HEADLINE} / ${ENTRIES}, which hold exactly
# the text above on a stop's own check; only a late parent recheck changes them (see LATE).
# ============================================================================
if cat <<WARNING | emit; then rm -f "$PRE" "$CLAIMED_META" "$MARKER" 2>/dev/null; fi
${HEADLINE}

${ENTRIES}

Known Claude Code bug: https://github.com/anthropics/claude-code/issues/36182
Edit/Write calls inside the subagent can resolve to main-repo absolute paths
instead of worktree-rooted ones, silently leaking writes.

If unexpected, recover by hand. No recovery recipe is printed here, and
that is doctrine rather than an omission: this hook fires on the SHARED
primary, where a stash or reset also pockets whatever a concurrent session
left uncommitted, and every command swap was considered and rejected by
cross-AI council (2026-05-08). Route by the "Concurrent sessions (shared
working trees)" section of cross-repo CLAUDE.md. The canonical deny-history
record is not reachable from this tree; read it at
  /home/dhx/repos/cross-repo/docs/research/2026-05-08-git-reset-hard-worktree-deny-history.md

If expected (agent intentionally wrote to shared state), no action needed.
WARNING

exit 0
