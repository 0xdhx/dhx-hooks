#!/usr/bin/env bash
# scripts/replay-cc-consumers.sh — replay the shipped readers of Claude Code's task events over the
# transcripts written since the last run, for /ccup's per-bump checks (skills
# personal/ccup/references/per-bump-checks.md § 1).
#
# WHY THIS EXISTS. Two consumers read text Claude Code emits: the leak check's live_background_work
# (dhx/dhx-agent-leak-check.sh) and the cache-hold mod (mods/cache-hold). Their static pins
# (scripts/verify-cc-leak-check-wording.sh, the binary half of scripts/verify-cache-hold-surface.sh)
# read JavaScript regions a build compiled ahead of time does not carry, so from 2.1.339 on they print
# UNMEASURED. Strings present in a build prove nothing either: the reader gap that left 41 of 44
# launch-bearing transcripts ending live (decisions.md 2026-12-12) had every old string in place. This
# replays the readers' DECISIONS over real transcripts instead
# (.planning/backlog/2026-12-10-event-sample-replay-for-compiled-cc-builds.md, worth row W4).
#
# WINDOW. Every subagents/agent-*.jsonl under ~/.ccs/shared/context-groups/default/projects modified
# since the last run's stamp, whatever build wrote it, so a notification that lands after the next
# install is still read; plus every agent transcript whose parent session transcript
# (<project>/<session>.jsonl) moved since the stamp, since a finish notice can land only there.
# A `find` that fails (an unreadable directory) is exit 2 and the stamp stays. No stamp: the last 7 days. --since <iso> overrides the window and never
# writes the stamp (tests and one-off reads). The stamp is this script's only write:
# ~/.local/state/dhx-consumer-replay/last-run, the run's start time, written only when no reader
# failed (an errored run would otherwise skip its unread window next time).
#
# MEASURES. Each prints NOT MEASURED when the window holds no sample for it, never a clean.
#   stuck    the hook's own live_background_work, cut from the DEPLOYED copy
#            (~/.local/share/dhx-guards/current/dhx/dhx-agent-leak-check.sh, the body between
#            `live_background_work() {` and its closing `}`) at run time, run over each window
#            transcript with a background launch. A transcript ending with live ids then takes the
#            hook's parent recheck, with launch_info and parent_witnesses cut the same way: the
#            mirrored lines are the hook's `if [[ -n "$RECHECK_MARKER" ]]` branch after `LATE=""`
#            (launch_info over the agent transcript and its live ids, parent_witnesses over the
#            session transcript, and `for id in $LIVE`: every live id needs a witness), as of the
#            deployed copy validated at hooks 5792e5f10. When every live id has a witness the agent
#            is not a finding: `released by the parent recheck` when its dispatching Agent call had
#            isolation "worktree" (the only agents the hook tracks: dhx-agent-leak-snapshot.sh
#            records them, and the hook finds the record by meta.json toolUseId), else
#            `parent-witnessed` with the reason (not a worktree dispatch, or the call not found). Not mirrored: RECHECK_GRACE (60 s,
#            only a wait) and agent_resumed (nothing follows a transcript read after the fact). The
#            replay treats every agent as a tracked worktree dispatch. Each id still unreleased is
#            `parent-witnessed` (the recheck waits on another id of the agent), or classed
#            MISREAD when a terminal event for it (a final <task-notification>, a TaskStop or
#            TaskOutput reply naming it) follows its last launch in the transcript or its parent
#            session's transcript in a row that is not a quote (interim wording read outside <result>;
#            a reply naming the id must report a final status or answer a TaskStop, and not be an
#            error), else `no terminal seen`. A quote is
#            text inside the result of a tool that does not manage tasks (Read, Bash, Grep, ...) or
#            an assistant's own text. A MISREAD is a finding; `no terminal seen` is listed, not a fault.
#   launch   a second reader, written here and sharing no code with the hook, finds tool results
#            announcing a background id ("Command running in background with ID:", "Command was
#            moved to the background (ID:", an `async_launched` toolUseResult with the `agentId: `
#            text) and compares, row by row, with the ids the extracted function counts as launched
#            from that same row (the function run on the row alone). An announced id the function
#            does not count is a LAUNCH MISMATCH: how a renamed launch field shows; so is an
#            `async_launched` row whose text names no id when the function counts nothing there. Launches the
#            function counts with no announcement (resumes, wordings this reader does not know) are
#            counted, not faulted. A mismatch is a finding only in an agent the hook checks: one whose
#            dispatching Agent call had isolation "worktree" from a session outside .claude/worktrees/,
#            or whose call is not found. In a plain or nested dispatch it is listed as `untracked` and
#            counted apart: headless (sdk-cli) sessions record a background Bash result with no
#            toolUseResult, which the function cannot count, but the hook never checks those agents
#            (2026-12-17: 0 of 28 headless worktree agents on disk ever backgrounded a Bash call). A Bash phrase counts only at the start of a line in the result's
#            last lines (at most 3 newlines after it): CC writes it there, while quotes in command
#            output sit mid-line or mid-text (2026-12-12, 7 days: 1,069 field-bearing announcements
#            all at a line start, 18 quotes all mid-line).
#   waiting  the cache-hold mod's WAITING pattern, copied from mods/cache-hold/hooks/subhold.ts at
#            run time, over every notice block in the window (top-level and agent transcripts) whose
#            text outside <result> carries "own background work" (a phrase-bearing notice that no
#            longer splits into such blocks is tested whole). A notice it fails is a finding.
#   native   for the top-level sessions in the window that run the statusline (a state file, or
#            an `"entrypoint":"cli"` transcript), the share whose
#            ~/.cache/dhx/cache-telemetry/state-<sid>.json carries `native` (the statusline
#            prompt_cache clock); none of them is a finding. Headless (sdk-cli) sessions do not count.
#   held     held-task rows (rows with a `task`) in ~/.local/state/dhx-cachehold/ledger.jsonl since
#            the window start, by task kind: reported, never a fault.
#
# FAIL LOUD. A function or pattern that cannot be cut out, a jq or node failure, or a missing
# transcript root is exit 2 with the reason on stderr and in the last line, never a clean.
#
# USAGE
#   bash scripts/replay-cc-consumers.sh                   # window since the stamp (or 7 days)
#   bash scripts/replay-cc-consumers.sh --since <iso>     # explicit window; the stamp is untouched
#
# Every path derives from $HOME (probes run under a mktemp HOME); CONSUMER_REPLAY_SUBHOLD overrides
# the subhold.ts the pattern is cut from (probe seam).
#
# OUTPUT. Measure lines, then the last line `consumer replay: <slot>`, the /ccup Measured: slot:
#   ok · or the findings joined by " · " (MISREAD <n>, LAUNCH MISMATCH <n>, WAITING MISS <n>,
#   NATIVE ABSENT) · or ERROR: <which> · or NOT MEASURED: <which, comma-joined>.
#
# EXIT
#   0  every measure ran on samples and nothing was found
#   1  a finding (MISREAD, LAUNCH MISMATCH, WAITING MISS, NATIVE ABSENT)
#   2  the instrument could not run: an extraction failed, a reader or a `find` failed, jq/node missing, no
#      transcript root
#   3  usage
#   4  nothing found, but a measure was NOT MEASURED (no sample in the window)
# Precedence: 2 over 1 over 4 over 0 (a run that could not read all of its window is not a verdict,
# though its slot still names what it found); every line prints whatever the exit.

set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$HOME/.ccs/shared/context-groups/default/projects"
HOOK="$HOME/.local/share/dhx-guards/current/dhx/dhx-agent-leak-check.sh"
SUBHOLD="${CONSUMER_REPLAY_SUBHOLD:-$REPO/mods/cache-hold/hooks/subhold.ts}"
TELE="$HOME/.cache/dhx/cache-telemetry"
LEDGER="$HOME/.local/state/dhx-cachehold/ledger.jsonl"
STAMP="$HOME/.local/state/dhx-consumer-replay/last-run"

usage() { echo "usage: replay-cc-consumers.sh [--since <iso-8601>]" >&2; exit 3; }
SINCE="" EXPLICIT=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --since) [[ $# -ge 2 && -n "${2//[[:space:]]/}" ]] || usage; SINCE="$2"; EXPLICIT=1; shift 2 ;;
    -h|--help) sed -n '2,/^set -uo/p' "${BASH_SOURCE[0]}" | sed '$d'; exit 0 ;;
    *) usage ;;
  esac
done

NOW_ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
NOW_S=$(date -u +%s)
WHY=""
if [[ $EXPLICIT -eq 1 ]]; then
  s=$(date -u -d "$SINCE" +%s 2>/dev/null) || { echo "replay-cc-consumers: --since '$SINCE' is not a date" >&2; exit 3; }
  WHY="--since"
elif [[ -s "$STAMP" ]] && st_line=$(head -1 "$STAMP") && [[ -n "${st_line//[[:space:]]/}" ]] \
     && s=$(date -u -d "$st_line" +%s 2>/dev/null); then
  WHY="since the last run"
else
  [[ -e "$STAMP" ]] && echo "replay-cc-consumers: stamp $STAMP unreadable; reading 7 days" >&2
  s=$((NOW_S - 7 * 86400)); WHY="no stamp: 7 days"
fi
SINCE=$(date -u -d "@$s" +%Y-%m-%dT%H:%M:%SZ)

ERRORS=() FINDINGS=() UNMEASURED=()
err() { ERRORS+=("$1"); echo "replay-cc-consumers: ERROR $1" >&2; }

for t in jq node; do command -v "$t" >/dev/null 2>&1 || err "$t missing"; done
[[ -d "$ROOT" ]] || err "no transcript root $ROOT"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/replay-cc-consumers.XXXXXX") || { echo "replay-cc-consumers: mktemp failed" >&2; exit 2; }
trap 'rm -rf "$TMP"' EXIT

finish() {  # print the slot, write the stamp, exit
  local slot rc
  if   [[ ${#ERRORS[@]} -gt 0 ]];   then slot="ERROR: $(IFS='|'; echo "${ERRORS[*]}" | sed 's/|/; /g')"; rc=2
  elif [[ ${#FINDINGS[@]} -gt 0 ]]; then slot=$(IFS='|'; echo "${FINDINGS[*]}" | sed 's/|/ · /g'); rc=1
  elif [[ ${#UNMEASURED[@]} -gt 0 ]]; then slot="NOT MEASURED: $(IFS=,; echo "${UNMEASURED[*]}" | sed 's/,/, /g')"; rc=4
  else slot="ok"; rc=0; fi
  # a run that also found something still names it, after the error
  [[ ${#FINDINGS[@]} -gt 0 && ${#ERRORS[@]} -gt 0 ]] && slot="$slot · $(IFS='|'; echo "${FINDINGS[*]}" | sed 's/|/ · /g')"
  echo "consumer replay: $slot"
  if [[ $EXPLICIT -eq 0 && ${#ERRORS[@]} -eq 0 ]]; then
    mkdir -p "$(dirname "$STAMP")" && printf '%s\n' "$NOW_ISO" > "$STAMP.tmp.$$" && mv -f "$STAMP.tmp.$$" "$STAMP" \
      || echo "replay-cc-consumers: could not write the stamp $STAMP" >&2
  fi
  exit "$rc"
}

echo "window: since $SINCE ($WHY) · now $NOW_ISO"
if [[ ${#ERRORS[@]} -gt 0 ]]; then finish; fi

# ---- the hook's functions, cut from the deployed copy -----------------------------------------------
# cut_fn <name>: the body from `<name>() {` (a trailing comment allowed) to the first line that is
# exactly `}`, written to $TMP/<name>.sh and sourced; non-zero (and nothing sourced) when it cannot.
cut_fn() {
  local name="$1" out="$TMP/$1.sh"
  if [[ -r "$HOOK" ]]; then
    awk -v n="$name" 'index($0, n "() {") == 1 {p=1} p {print} p && /^\}$/ {exit}' "$HOOK" > "$out"
  else
    : > "$out"
  fi
  [[ -s "$out" ]] && [[ "$(head -n 1 "$out")" =~ ^${name}\(\)\ \{(\ .*)?$ ]] && [[ "$(tail -n 1 "$out")" == "}" ]] \
    && grep -q 'jq ' "$out" && bash -n "$out" 2>/dev/null || return 1
  # shellcheck source=/dev/null
  source "$out"
}
FN=1 RECHECK=1
cut_fn live_background_work || { err "live_background_work could not be cut from $HOOK"; FN=""; }
# The parent recheck (2026-12-12): the hook claims a deferred worktree record from the parent when
# every live id has a parent witness; both functions it calls there are cut, never re-implemented.
for f_name in launch_info parent_witnesses; do
  cut_fn "$f_name" || { err "$f_name could not be cut from $HOOK"; RECHECK=""; }
done

# ---- the window -------------------------------------------------------------------------------------
# A traversal error is an unread part of the window: exit 2, and the stamp stays (finish).
find_window() {  # <out> <find args...>
  local out="$1"; shift
  find -H "$ROOT" "$@" -print0 > "$out" 2> "$TMP/find.err" \
    || err "find under $ROOT failed: $(head -n 1 "$TMP/find.err")"
}
find_window "$TMP/agents.mtime" -type f -path '*/subagents/agent-*.jsonl' -newermt "$SINCE"
find_window "$TMP/sessions" -mindepth 2 -maxdepth 2 -type f -name '*.jsonl' -newermt "$SINCE"
# An agent transcript also joins the window when its parent session's transcript moved: a finish
# notice can land only there, after the agent's own last row (review 2026-12-12, Codex :149).
: > "$TMP/agents.parent"
while IFS= read -r -d '' sess; do
  [[ -d "${sess%.jsonl}/subagents" ]] || continue
  find -H "${sess%.jsonl}/subagents" -maxdepth 1 -type f -name 'agent-*.jsonl' -print0 >> "$TMP/agents.parent" 2> "$TMP/find.err" \
    || err "find under ${sess%.jsonl}/subagents failed: $(head -n 1 "$TMP/find.err")"
done < "$TMP/sessions"
cat "$TMP/agents.mtime" "$TMP/agents.parent" | sort -zu > "$TMP/agents"
N_AGENTS=$(tr -cd '\0' < "$TMP/agents" | wc -c)
N_SESS=$(tr -cd '\0' < "$TMP/sessions" | wc -c)
N_BYPARENT=$(( N_AGENTS - $(tr -cd '\0' < "$TMP/agents.mtime" | wc -c) ))
echo "transcripts: $N_AGENTS agent ($N_BYPARENT of them only because their parent session moved), $N_SESS top-level modified in the window"

# grep -a throughout: a transcript can carry a run of NUL bytes (a zero-filled block left by an
# unclean VM stop), after which plain grep prints "binary file matches" and no further line.
# Such a block usually has no newline after it, so the next row starts at its end: every jq reader
# here strips leading NULs (`unnul`, the hook's own idiom since 016db8b7b) before `fromjson?`, or
# that row would be dropped. The per-row function path needs none: bash `read` drops NUL bytes.
LAUNCH_PATS=(-e async_launched -e backgroundTaskId -e resumedAgentId
             -e 'Command running in background with ID:' -e 'Command was moved to the background (ID:')
: > "$TMP/cands"
[[ $N_AGENTS -gt 0 ]] && xargs -0 -r env LC_ALL=C grep -a -l -F "${LAUNCH_PATS[@]}" -- < "$TMP/agents" > "$TMP/cands" 2>/dev/null

# The second reader: announcements in tool results, one line per id, fields joined by the unit
# separator (0x1f): A <line> <id|?> <form>.
read -r -d '' ANNOUNCE_JQ <<'JQ'
def texts: if type == "string" then . elif type == "array" then (.[] | select(type == "object" and .type == "text") | .text | strings) else empty end;
def unnul: (if startswith("\u0000") then sub("^\u0000+"; "") else . end);
def tail_ok($t; $end): ($t[$end:] | [match("\n"; "g")] | length) <= 3;
inputs as $l | input_line_number as $n
| ($l | unnul | fromjson? // null) | select(type == "object" and .type == "user") as $r
| [$r.message.content | if type == "array" then .[] else empty end | select(type == "object" and .type == "tool_result")
   | [.content | texts] | join("\n")] as $parts
| ( ( $parts[] as $t
      | ( ( $t | match("(?:^|\n)Command running in background with ID: ([A-Za-z0-9_-]+)"; "g")
            | select(tail_ok($t; .offset + .length)) | ["A", $n, .captures[0].string, "running"] ),
          ( $t | match("(?:^|\n)Command was moved to the background \\(ID: ([A-Za-z0-9_-]+)"; "g")
            | select(tail_ok($t; .offset + .length)) | ["A", $n, .captures[0].string, "moved"] ) ) ),
    ( $r.toolUseResult | select(type == "object" and .status == "async_launched")
      | ([$parts[] | match("agentId: ([A-Za-z0-9_-]+)") | .captures[0].string] | first // "?") as $id
      | ["A", $n, $id, "async"] ) )
| map(tostring) | join("\u001f")
JQ

# Terminal evidence for stuck ids, in one transcript: one JSON line per hit.
read -r -d '' EVIDENCE_JQ <<'JQ'
def texts: if type == "string" then . elif type == "array" then (.[] | select(type == "object" and .type == "text") | .text | strings) else empty end;
def unnul: (if startswith("\u0000") then sub("^\u0000+"; "") else . end);
def final_block($id): scan("<task-notification>[\\s\\S]*?</task-notification>")
  | select(contains("<task-id>" + $id + "</task-id>"))
  | select(test(">(completed|failed|killed|stopped)<"))
  | select(gsub("<result>[\\s\\S]*?</result>"; "") | test("background work of its own still running|will notify again") | not);
def res_of($r; $p):
  if ($p[0] == "message" and $p[1] == "content" and ($p[2] | type) == "number")
  then ($r.message.content[$p[2]] | if type == "object" and .type == "tool_result" then . else null end)
  elif $p[0] == "toolUseResult"
  then ([$r.message.content | if type == "array" then .[] else empty end | select(type == "object" and .type == "tool_result")] | first)
  else null end;
def terminal_status: (.status | strings // "") | test("^(completed|failed|killed|stopped)$");
def tool_of($r; $p):
  if ($p[0] == "message" and $p[1] == "content" and ($p[2] | type) == "number")
  then ($r.message.content[$p[2]] | if type == "object" and .type == "tool_result" then .tool_use_id else null end)
  elif $p[0] == "toolUseResult"
  then ([$r.message.content | if type == "array" then .[] else empty end | select(type == "object" and .type == "tool_result") | .tool_use_id] | first)
  else null end;
reduce (inputs | . as $l | (unnul | fromjson? // null) | select(type == "object") | {r: ., l: $l}) as $x ({names: {}, hits: []};
  $x.r as $r
  | (if $r.type == "assistant" then
       reduce ($r.message.content | if type == "array" then .[] else empty end | select(type == "object" and .type == "tool_use")) as $u
         (.; .names[($u.id | tostring)] = ($u.name // "?"))
     else . end)
  | .names as $names
  | ($r.timestamp // "") as $ts
  | .hits += [ $want | to_entries[] | .key as $id | .value as $after
      | select($x.l | contains($id)) | select($ts >= $after)
      | ( ( $r | paths(strings) as $p | ($r | getpath($p)) as $s | select($s | contains($id))
            | ($names[tool_of($r; $p) // ""] // "") as $tool
            | ((res_of($r; $p) // {}) | .is_error == true) as $failed
            | (([$s | final_block($id)] | length > 0)
               or ($failed | not) and ([$s | fromjson? | objects | select((.task_id // .taskId) == $id)
                                        | select(terminal_status or $tool == "TaskStop")] | length > 0))
            | select(.) | $p ),
          ( select($r.type == "user") | $r | paths(objects) as $p | ($r | getpath($p)) as $o
            | select($p[0] == "toolUseResult" and (($o.task_id // $o.taskId) == $id))
            | select((res_of($r; $p) // {}) | .is_error != true)
            | ($names[tool_of($r; $p) // ""] // "") as $tool
            | select(($o | terminal_status) or $tool == "TaskStop")
            | $p ) )
      | . as $p
      | (tool_of($r; $p)) as $tuid
      | ($names[$tuid // ""] // (if $tuid then "?" else null end)) as $tool
      | { id: $id, ts: $ts, where: $where, type: $r.type,
          origin: ($r.origin.kind? // $r.attachment.origin.kind? // null),
          envelope: (if $r.type == "attachment" then ($r.attachment.type? // "?") else null end),
          path: ($p | map(tostring) | join(".")), tool: $tool,
          quote: ($r.type == "assistant" or ($tool != null and ($tool | test("^(Task|Agent|SendMessage)") | not))) } ] )
| .hits | unique_by([.id, .path, .ts])[] | @json
JQ

# ---- measures 1 and 2: stuck share and launch cross-check -------------------------------------------
# worktree | nested | other | unknown: the isolation of the Agent call that dispatched agent transcript
# $1, found by the meta.json toolUseId in the session transcript or a sibling agent's transcript.
# nested = isolation "worktree" from a session whose cwd is under .claude/worktrees/: the hook skips
# it (`CWD_FROM_SIDECAR == *".claude/worktrees/"*`), so like `other` it is never checked.
dispatch_isolation() {
  local meta tuid src got
  meta="${1%.jsonl}.meta.json"
  tuid=$(jq -r '.toolUseId // empty | strings' "$meta" 2>/dev/null) || tuid=""
  [[ -n "$tuid" ]] || { echo unknown; return; }
  for src in "$(dirname "$(dirname "$1")").jsonl" "$(dirname "$1")"/agent-*.jsonl; do
    [[ -f "$src" ]] || continue
    got=$(LC_ALL=C grep -a -F -- "\"$tuid\"" "$src" 2>/dev/null | jq -rR --arg t "$tuid" '
      (if startswith("\u0000") then sub("^\u0000+"; "") else . end) | fromjson? // empty | select(type == "object" and .type == "assistant")
      | ((.cwd // "") | strings) as $cwd | .message.content
      | select(type == "array") | .[] | select(type == "object" and .type == "tool_use" and .id == $t)
      | if (.input | type) == "object" and .input.isolation == "worktree"
        then (if ($cwd | contains(".claude/worktrees/")) then "nested" else "worktree" end) else "other" end' 2>/dev/null)
    [[ -n "$got" ]] && { echo "${got%%$'\n'*}"; return; }
  done
  echo unknown
}

N_LAUNCH_T=0 N_STUCK_T=0 N_RELEASED_T=0 N_HANDLED=0 N_WITNESSED=0 N_MISREAD=0 N_NOTERM=0 N_ANN=0 N_MISMATCH=0 N_UNREAD=0 N_UNANN=0 N_UNTRACKED=0
: > "$TMP/stuck.out"; : > "$TMP/mismatch.out"
if [[ -n "$FN" ]]; then
  while IFS= read -r f; do
    rel=${f#"$ROOT"/}
    # the function's launches, row by row (the function run on the row alone)
    : > "$TMP/f.rows"
    while IFS= read -r hit; do
      n=${hit%%:*}
      printf '%s\n' "${hit#*:}" > "$TMP/row"
      ids=$(live_background_work "$TMP/row") || { err "live_background_work failed on $rel:$n"; continue; }
      [[ -z "$ids" ]] && continue
      ts=$(jq -r '.timestamp // ""' "$TMP/row" 2>/dev/null) || ts=""
      while IFS= read -r id; do [[ -n "$id" ]] && printf 'F\t%s\t%s\t%s\n' "$n" "$id" "$ts"; done <<<"$ids"
    done < <(LC_ALL=C grep -a -n -F "${LAUNCH_PATS[@]}" -- "$f" 2>/dev/null) > "$TMP/f.rows"
    # the second reader
    jq -nrR "$ANNOUNCE_JQ" "$f" > "$TMP/a.rows" 2>/dev/null || { err "announcement reader failed on $rel"; continue; }
    nf=$(grep -c '^F' "$TMP/f.rows"); na=$(grep -c '^A' "$TMP/a.rows")
    miso=""   # this agent's dispatch isolation, looked up at its first mismatch
    N_ANN=$((N_ANN + na))
    # compare row by row
    while IFS=$'\x1f' read -r kind n id form; do
      [[ "$kind" == A ]] || continue
      if [[ "$id" == "?" ]]; then
        # an async launch whose text names no agentId: a mismatch only when the function counts
        # nothing on that row (then neither reader has an id); otherwise the ids cannot be compared
        if awk -F'\t' -v n="$n" '$2 == n {found=1} END {exit !found}' "$TMP/f.rows"; then
          N_UNREAD=$((N_UNREAD + 1)); continue
        fi
      elif awk -F'\t' -v n="$n" -v id="$id" '$2 == n && $3 == id {found=1} END {exit !found}' "$TMP/f.rows"; then
        continue
      fi
      counted=$(awk -F'\t' -v n="$n" '$2 == n {printf "%s%s", sep, $3; sep=","}' "$TMP/f.rows")
      # Only an agent the hook checks can be harmed by a launch it does not count: a tracked worktree
      # dispatch, or one whose dispatching call is not found (unknown, so counted). A plain or nested
      # dispatch is listed, never a finding (2026-12-17: 0 of 28 headless worktree agents on disk
      # ever backgrounded a Bash call, while every replay reported their sessions' field-less rows).
      [[ -n "$miso" ]] || miso=$(dispatch_isolation "$f")
      case "$miso" in
        other|nested)
          N_UNTRACKED=$((N_UNTRACKED + 1))
          printf '  untracked %s announced (%s) at %s:%s · the function counts %s · %s\n' "$id" "$form" "$rel" "$n" "${counted:-nothing}" \
            "$([[ $miso == nested ]] && echo 'a nested worktree dispatch' || echo 'not a worktree dispatch'): the hook never checks this agent" >> "$TMP/mismatch.out"
          continue ;;
      esac
      N_MISMATCH=$((N_MISMATCH + 1))
      printf '  MISMATCH %s announced (%s) at %s:%s · the function counts %s · %s\n' "$id" "$form" "$rel" "$n" "${counted:-nothing}" \
        "$([[ $miso == worktree ]] && echo 'a tracked worktree dispatch' || echo 'dispatching call not found, so counted')" >> "$TMP/mismatch.out"
    done < "$TMP/a.rows"
    N_UNANN=$((N_UNANN + $(awk -F'\t' 'FILENAME == ARGV[1] {split($0, p, "\037"); a[p[2] "\t" p[3]] = 1; next} !(($2 "\t" $3) in a)' "$TMP/a.rows" "$TMP/f.rows" | wc -l)))
    [[ $nf -gt 0 || $na -gt 0 ]] || continue
    N_LAUNCH_T=$((N_LAUNCH_T + 1))
    live=$(live_background_work "$f") || { err "live_background_work failed on $rel"; continue; }
    [[ -n "$live" ]] || continue
    N_STUCK_T=$((N_STUCK_T + 1))
    parent="$(dirname "$(dirname "$f")").jsonl"
    # The hook's parent recheck (deployed copy, the `if [[ -n "$RECHECK_MARKER" ]]` branch after
    # `LATE=""`: LAUNCHES=$(launch_info "$STOP_TRANSCRIPT" "$LIVE"); WIT=$(parent_witnesses
    # "$PARENT_TRANSCRIPT" "$LAUNCHES"); `for id in $LIVE` needs a witness for EVERY live id). The
    # hook's PARENT_TRANSCRIPT is SubagentStop's transcript_path, the session transcript beside the
    # agent's folder. Not mirrored: the 60 s RECHECK_GRACE (a younger witness is only waited for)
    # and agent_resumed (a transcript read after the fact has no later stop to compare with).
    [[ -n "$RECHECK" ]] || continue   # the stuck measure is an ERROR already (a cut failed)
    wit=""
    if [[ -f "$parent" ]]; then
      launches=$(launch_info "$f" "$live") || { err "launch_info failed on $rel"; continue; }
      # under pipefail the function returns grep's 1 when no row names an id: only >1 is a failure
      wit=$(parent_witnesses "$parent" "${launches:-[]}"); prc=$?
      (( prc > 1 )) && { err "parent_witnesses failed on ${parent#"$ROOT"/} (rc $prc)"; continue; }
    fi
    all_wit=1
    while IFS= read -r id; do
      awk -F'\t' -v i="$id" '$1 == i && $2 ~ /^[0-9]+$/ {found=1} END {exit !found}' <<<"$wit" || all_wit=""
    done <<<"$live"
    if [[ -n "$all_wit" ]]; then
      # Which agents the hook rechecks: only a tracked worktree dispatch, whose record
      # dhx-agent-leak-snapshot.sh writes when the dispatching Agent call has
      # tool_input.isolation == "worktree"; the hook finds it by the agent's meta.json toolUseId.
      iso=$(dispatch_isolation "$f")
      N_RELEASED_T=$((N_RELEASED_T + 1))
      while IFS= read -r id; do
        N_HANDLED=$((N_HANDLED + 1))
        case "$iso" in
          worktree) printf '  released by the parent recheck %s in %s\n' "$id" "$rel" >> "$TMP/stuck.out" ;;
          other)    printf '  parent-witnessed %s in %s (not a worktree dispatch: the hook never checks it; the recheck would accept the witness)\n' "$id" "$rel" >> "$TMP/stuck.out" ;;
          nested)   printf '  parent-witnessed %s in %s (a nested worktree dispatch: the hook never checks it; the recheck would accept the witness)\n' "$id" "$rel" >> "$TMP/stuck.out" ;;
          *)        printf '  parent-witnessed %s in %s (dispatching call not found: whether the hook rechecks it is unknown; the witness would be accepted)\n' "$id" "$rel" >> "$TMP/stuck.out" ;;
        esac
      done <<<"$live"
      continue
    fi
    # each id the recheck would not release: after its last launch, a terminal event the hook
    # did not read?
    want=$(while IFS= read -r id; do
             last=$(awk -F'\t' -v id="$id" '$3 == id && $4 > m {m = $4} END {print m}' "$TMP/f.rows")
             jq -nc --arg k "$id" --arg v "$last" '{($k): $v}'
           done <<<"$live" | jq -sc 'add // {}')
    : > "$TMP/ev"
    for src in "$f" "$parent"; do
      [[ -f "$src" ]] || continue
      where=agent; [[ "$src" == "$parent" ]] && where=parent
      jq -nrR --argjson want "$want" --arg where "$where" "$EVIDENCE_JQ" "$src" >> "$TMP/ev" 2>/dev/null \
        || err "terminal-evidence reader failed on ${src#"$ROOT"/}"
    done
    active=""
    (( NOW_S - $(stat -c %Y "$f") < 600 )) && active=" (transcript written in the last 10 min: may still be running)"
    while IFS= read -r id; do
      if awk -F'\t' -v i="$id" '$1 == i && $2 ~ /^[0-9]+$/ {found=1} END {exit !found}' <<<"$wit"; then
        N_WITNESSED=$((N_WITNESSED + 1))
        printf '  parent-witnessed %s in %s (the recheck still waits on this agent'"'"'s other live ids)\n' "$id" "$rel" >> "$TMP/stuck.out"
        continue
      fi
      # a delivered row (user, attachment) before CC's queue log, which records the same text
      form=$(jq -rs --arg id "$id" 'map(select(.id == $id and (.quote | not))) | sort_by(.type == "queue-operation", .ts) | .[]
              | "\(.type)\(if .origin then "[origin \(.origin)]" else "" end)\(if .envelope then "[\(.envelope)]" else "" end) \(.path)\(if .tool then " (tool \(.tool))" else "" end) in the \(.where) transcript at \(.ts)"' "$TMP/ev" 2>/dev/null | head -1)
      if [[ -n "$form" ]]; then
        N_MISREAD=$((N_MISREAD + 1))
        printf '  MISREAD %s in %s · terminal seen as %s\n' "$id" "$rel" "$form" >> "$TMP/stuck.out"
      else
        N_NOTERM=$((N_NOTERM + 1))
        q=$(jq -r --arg id "$id" 'select(.id == $id and .quote) | .tool // .type' "$TMP/ev" 2>/dev/null | sort -u | paste -sd, -)
        printf '  no terminal seen %s in %s%s%s\n' "$id" "$rel" "${q:+ (quoted only, in: $q)}" "$active" >> "$TMP/stuck.out"
      fi
    done <<<"$live"
  done < "$TMP/cands"
fi

if [[ -z "$FN" || -z "$RECHECK" ]]; then
  echo "stuck: ERROR — a hook function could not be cut out"
elif [[ $N_LAUNCH_T -eq 0 ]]; then
  echo "stuck: NOT MEASURED — no window transcript has a background launch"
  UNMEASURED+=("stuck")
else
  echo "stuck: $N_STUCK_T of $N_LAUNCH_T launch-bearing transcripts end with an id live_background_work calls live · every live id parent-witnessed $N_RELEASED_T ($N_HANDLED ids) · MISREAD $N_MISREAD · no terminal seen $N_NOTERM · parent-witnessed, held by another id $N_WITNESSED"
  cat "$TMP/stuck.out"
  [[ $N_MISREAD -gt 0 ]] && FINDINGS+=("MISREAD $N_MISREAD")
fi
if [[ -z "$FN" ]]; then
  echo "launch: ERROR — the function could not be cut out"
elif [[ $N_ANN -eq 0 ]]; then
  echo "launch: NOT MEASURED — no tool result in the window announces a background id"
  UNMEASURED+=("launch")
else
  echo "launch: $N_ANN announcements, $N_MISMATCH not counted by the function in agents the hook checks (or whose dispatch is not found) · $N_UNTRACKED not counted in agents it never checks (listed, not a finding) · $N_UNREAD async launches without a readable agentId (the function counts one there) · $N_UNANN counted launches with no announcement (resumes, other wordings)"
  cat "$TMP/mismatch.out"
  [[ $N_MISMATCH -gt 0 ]] && FINDINGS+=("LAUNCH MISMATCH $N_MISMATCH")
fi

# ---- measure 3a: the cache-hold WAITING pattern ----------------------------------------------------
read -r -d '' WAITBLOCKS_JQ <<'JQ'
def texts: if type == "string" then . elif type == "array" then (.[] | select(type == "object" and .type == "text") | .text | strings) else empty end;
def unnul: (if startswith("\u0000") then sub("^\u0000+"; "") else . end);
inputs as $l | input_line_number as $n | ($l | unnul | fromjson? // null) | select(type == "object")
| ( (select(.type == "user" and (.origin | type) == "object" and .origin.kind == "task-notification") | [.message.content | texts] | join("\n")),
    (select(.type == "attachment") | .attachment | select(type == "object" and .type == "queued_command"
       and (.origin | type) == "object" and .origin.kind == "task-notification") | [.prompt | texts] | join("\n")) )
| . as $text
| ([scan("<task-notification>[\\s\\S]*?</task-notification>")] | if length > 0 then .[] else $text end)
| select(gsub("<result>[\\s\\S]*?</result>"; "") | contains("own background work"))
| [($n | tostring), .] | @json
JQ
: > "$TMP/wait.blocks"
cat "$TMP/agents" "$TMP/sessions" | xargs -0 -r env LC_ALL=C grep -a -l -F 'own background work' -- 2>/dev/null > "$TMP/wait.files"
while IFS= read -r f; do
  jq -nrR "$WAITBLOCKS_JQ" "$f" 2>/dev/null | jq -c --arg f "${f#"$ROOT"/}" '[$f + ":" + .[0], .[1]]' >> "$TMP/wait.blocks" \
    || err "waiting-notice reader failed on ${f#"$ROOT"/}"
done < "$TMP/wait.files"
wres=$(node -e '
const fs = require("fs");
let src; try { src = fs.readFileSync(process.argv[1], "utf8") } catch (e) { console.log("EXTRACT unreadable " + process.argv[1]); process.exit(0) }
const m = /^const WAITING = \/(.+)\/([a-z]*)\s*$/m.exec(src);
if (!m) { console.log("EXTRACT no `const WAITING = /.../` line in " + process.argv[1]); process.exit(0) }
let re; try { re = new RegExp(m[1], m[2]) } catch (e) { console.log("EXTRACT the WAITING source does not compile: " + e.message); process.exit(0) }
const lines = fs.readFileSync(process.argv[2], "utf8").split("\n").filter(Boolean);
let pass = 0; const fail = [];
for (const l of lines) { const [where, block] = JSON.parse(l); if (re.test(block)) pass++; else fail.push(where) }
console.log("OK " + pass + " " + fail.length);
for (const w of fail) console.log("  WAITING MISS at " + w);
' "$SUBHOLD" "$TMP/wait.blocks" 2>&1) || wres="EXTRACT node failed: $wres"
case "$wres" in
  EXTRACT*) err "WAITING pattern: ${wres#EXTRACT }"; echo "waiting: ERROR — ${wres#EXTRACT }" ;;
  OK*)
    read -r _ wpass wfail <<<"$(head -1 <<<"$wres")"
    if [[ $((wpass + wfail)) -eq 0 ]]; then
      echo "waiting: NOT MEASURED — no waiting notice in the window"; UNMEASURED+=("waiting")
    else
      echo "waiting: $((wpass + wfail)) waiting notices, the WAITING pattern matches $wpass, misses $wfail"
      tail -n +2 <<<"$wres"
      [[ $wfail -gt 0 ]] && FINDINGS+=("WAITING MISS $wfail")
    fi ;;
  *) err "WAITING pattern: unexpected output: $wres"; echo "waiting: ERROR — unexpected output" ;;
esac

# ---- measure 3b: the statusline's native cache clock ------------------------------------------------
n_state=0 n_native=0 n_nostate=0 n_cli_nostate=0
while IFS= read -r -d '' f; do
  sid=$(basename "$f" .jsonl); st="$TELE/state-$sid.json"
  if [[ -f "$st" ]]; then
    n_state=$((n_state + 1))
    jq -e 'type == "object" and has("native")' "$st" >/dev/null 2>&1 && n_native=$((n_native + 1))
  elif LC_ALL=C grep -a -m1 -qF '"entrypoint":"cli"' -- "$f" 2>/dev/null; then
    n_cli_nostate=$((n_cli_nostate + 1))   # an interactive session runs the statusline: it should have one
  else
    n_nostate=$((n_nostate + 1))           # headless (sdk-cli) sessions run no statusline
  fi
done < "$TMP/sessions"
n_pop=$((n_state + n_cli_nostate))
if [[ $n_pop -eq 0 ]]; then
  echo "native: NOT MEASURED — no window session runs the statusline ($n_nostate headless sessions)"
  UNMEASURED+=("native")
else
  echo "native: $n_native of $n_pop statusline sessions carry native ($n_cli_nostate interactive sessions have no state file; $n_nostate headless sessions not counted)"
  [[ $n_native -eq 0 ]] && FINDINGS+=("NATIVE ABSENT")
fi

# ---- measure 3c: held-task rows in the cache-hold ledger -------------------------------------------
held=""
# read line by line with the NUL strip: plain jq stops at the first row a NUL block runs into
[[ -r "$LEDGER" ]] && held=$(jq -nrR --arg s "$SINCE" 'inputs | (if startswith("\u0000") then sub("^\u0000+"; "") else . end) | fromjson? // empty
  | select(type == "object" and (.at // "") >= $s and (.task | type) == "string") | .task' "$LEDGER" 2>/dev/null \
  | sort | uniq -c | sort -rn | awk '{printf "%s%s %s", sep, $2, $1; sep=" · "}')
if [[ -z "$held" ]]; then
  echo "held: NOT MEASURED — no held-task row in ${LEDGER/#$HOME/~} since $SINCE"
  UNMEASURED+=("held")
else
  echo "held: held-task rows by kind · $held"
fi

finish
