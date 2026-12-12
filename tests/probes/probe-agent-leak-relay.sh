#!/usr/bin/env bash
# probe-agent-leak-relay.sh
#
# Regression probe for dhx/dhx-agent-leak-relay.sh (parent UserPromptSubmit + PostToolUse)
# and the mailbox publish step in dhx/dhx-agent-leak-check.sh (SubagentStop).
#
# Invariants (decisions.md 2026-10-28, HP-100; [11] the 2026-12-12 parent-recheck row):
#   - the check publishes every verdict it prints to
#     $HOME/.cache/dhx/agent-leak-verdict-<session>-<sha16>.txt, one file per distinct text,
#     and on a leak publishes BEFORE it deletes the consumed baseline pair;
#   - the relay prints pending verdicts only in the parent (no agent_id), on UserPromptSubmit
#     and PostToolUse, as additionalContext carrying verdict + attempt ids plus a systemMessage;
#   - a verdict is confirmed only when the parent transcript, read forward from the recorded
#     offset, holds a hook_additional_context attachment carrying that attempt id (rendered
#     text where present); otherwise it is printed again, at most 3 times, then .undelivered.
#
# Run: bash tests/probes/probe-agent-leak-relay.sh

# SAFE_FOR_LIVE: yes   (HOME is a mktemp dir; the fixture repo and transcripts are mktemp too)
# HERMETIC_TIER: yes   (~3 s wall, measured 2026-10-28)
# LIVE_RUNTIME: no
set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SNAP="$REPO/dhx/dhx-agent-leak-snapshot.sh"
CHECK="$REPO/dhx/dhx-agent-leak-check.sh"
RELAY="$REPO/dhx/dhx-agent-leak-relay.sh"
for h in "$SNAP" "$CHECK" "$RELAY"; do
  [[ -x "$h" ]] || { echo "FAIL hook not found or not executable: $h"; exit 1; }
done

ROOT=""
cleanup() { [[ -n "${ROOT:-}" ]] && rm -rf "$ROOT"; }
trap cleanup EXIT
ROOT=$(mktemp -d)
[[ -n "$ROOT" && -d "$ROOT" ]] || { echo "FAIL fixture setup: mktemp -d failed"; exit 1; }
export HOME="$ROOT/home"
mkdir -p "$HOME/.cache/dhx"
CACHE="$HOME/.cache/dhx"
GIT="$ROOT/repo"
git init -q "$GIT"
echo base > "$GIT/base.txt"
git -C "$GIT" add base.txt && git -C "$GIT" -c user.email=p@t -c user.name=p commit -q -m init
AG="$ROOT/subagents"; mkdir -p "$AG"

PASS=0; FAIL=0
check() { if [[ "$2" == pass ]]; then echo "OK   $1"; PASS=$((PASS+1)); else echo "FAIL $1"; FAIL=$((FAIL+1)); fi; }

dispatch() {   # <sid> <tuid>
  jq -n --arg s "$1" --arg c "$GIT" --arg t "$2" \
    '{session_id:$s, cwd:$c, tool_use_id:$t, tool_input:{isolation:"worktree", subagent_type:"general-purpose"}}' | "$SNAP" >/dev/null 2>&1
}
stop() {       # <sid> <tuid> — the agent's final stop (empty transcript: no live work)
  local aid="a${2//[^a-zA-Z0-9]/}"
  : > "$AG/agent-$aid.jsonl"
  jq -n --arg t "$2" '{toolUseId:$t}' > "$AG/agent-$aid.meta.json"
  jq -n --arg s "$1" --arg tp "$AG/agent-$aid.jsonl" \
    '{session_id:$s, agent_type:"general-purpose", agent_transcript_path:$tp, hook_event_name:"SubagentStop"}' | "$CHECK" 2>/dev/null
}
relay() {      # <sid> <event> <parent-transcript> [agent_id]
  jq -n --arg s "$1" --arg e "$2" --arg tp "$3" --arg a "${4:-}" \
    '{session_id:$s, hook_event_name:$e, transcript_path:$tp} + (if $a == "" then {} else {agent_id:$a} end)' | "$RELAY" 2>/dev/null
}
confirm_in() { # <parent-transcript> <attempt-id> — append the attachment CC writes for a delivered send
  jq -nc --arg a "$2" '{type:"attachment", attachment:{type:"hook_additional_context", content:["[agent-leak verdict=x attempt=" + $a + " — relayed]"], hookEvent:"UserPromptSubmit"}}' >> "$1"
}
pending() { shopt -s nullglob; local f=("$CACHE/agent-leak-verdict-$1-"*.txt); shopt -u nullglob; echo "${#f[@]}"; }

# === [1] a leak publishes a verdict file; its text is the printed warning ===
SID=s1
dispatch $SID toolu_r1
echo leak > "$GIT/leak-1.txt"
OUT=$(stop $SID toolu_r1)   # mkdir-gate: returns hook output, never a path
grep -q "LEAK SUSPECTED" <<<"$OUT" && check "[1a] the check still prints the warning" pass || check "[1a] the check still prints the warning" fail
shopt -s nullglob; V=("$CACHE/agent-leak-verdict-$SID-"*.txt); shopt -u nullglob
[[ ${#V[@]} -eq 1 ]] && grep -q "leak-1.txt" "${V[0]}" && check "[1b] exactly one verdict file, carrying the leaked path" pass || check "[1b] verdict file missing or wrong (count=${#V[@]})" fail
shopt -s nullglob; LEFT=("$CACHE/agent-leak-$SID-"*); shopt -u nullglob
[[ ${#LEFT[@]} -eq 0 ]] && check "[1c] with the publish written, the consumed pair is deleted" pass || check "[1c] consumed pair left behind (${#LEFT[@]})" fail
rm -f "$GIT/leak-1.txt"

# === [2] a failed publish keeps the claimed pair for hand rebuild ===
SID=s2
dispatch $SID toolu_r2
echo leak > "$GIT/leak-2.txt"
RO="$ROOT/ro-mailbox"; mkdir -p "$RO"; chmod 500 "$RO"
DHX_AGENT_LEAK_MAILBOX_DIR="$RO" stop $SID toolu_r2 >/dev/null
chmod 700 "$RO"
shopt -s nullglob; KEPT=("$CACHE/agent-leak-$SID-"*.pre "$CACHE/agent-leak-$SID-"*.claimed.*); shopt -u nullglob
[[ ${#KEPT[@]} -eq 2 ]] && check "[2] an unwritable mailbox leaves the claimed baseline pair on disk" pass || check "[2] pair not preserved after a failed publish (${#KEPT[@]})" fail
rm -f "$GIT/leak-2.txt" "$CACHE/agent-leak-$SID-"*

# === [3] a repeated identical verdict is one file ===
SID=s3
NS=$(date +%s%N)
: > "$CACHE/agent-leak-$SID-$NS.pre"
jq -n --arg c "$GIT" '{schema_version:1, cwd:$c, isolation:"worktree", subagent_type:"old", dispatched_at:"2026-10-27T00:00:00Z"}' > "$CACHE/agent-leak-$SID-$NS.meta.json"
stop $SID toolu_r3a >/dev/null; stop $SID toolu_r3b >/dev/null
[[ $(pending $SID) -eq 1 ]] && check "[3] a gap printed at two stops is one pending verdict" pass || check "[3] repeated gap produced $(pending $SID) verdicts" fail

# === [4] relay: silent inside a subagent, silent with nothing pending ===
PT="$ROOT/parent-s1.jsonl"; : > "$PT"
OUT=$(relay s1 PostToolUse "$PT" agent-xyz)   # mkdir-gate: returns hook output, never a path
[[ -z "$OUT" && $(pending s1) -eq 1 ]] && check "[4a] a payload with agent_id prints nothing and drains nothing" pass || check "[4a] relay ran inside a subagent" fail
OUT=$(relay s-none UserPromptSubmit "$PT")   # mkdir-gate: returns hook output, never a path
[[ -z "$OUT" ]] && check "[4b] no pending verdict for the session: silent" pass || check "[4b] relay printed with nothing pending" fail
OUT=$(relay s1 Stop "$PT")   # mkdir-gate: returns hook output, never a path
[[ -z "$OUT" ]] && check "[4c] an event other than UserPromptSubmit/PostToolUse is ignored" pass || check "[4c] relay ran on Stop" fail

# === [5] relay: prints pending verdicts as parent context with ids; records the attempt ===
OUT=$(relay s1 UserPromptSubmit "$PT")   # mkdir-gate: returns hook output, never a path
jq -e '.hookSpecificOutput.hookEventName == "UserPromptSubmit" and (.hookSpecificOutput.additionalContext | contains("leak-1.txt")) and (.systemMessage | contains("agent-leak"))' <<<"$OUT" >/dev/null 2>&1 \
  && check "[5a] UserPromptSubmit: additionalContext carries the warning, systemMessage names it" pass || check "[5a] relay output malformed: $OUT" fail
AID=$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT" 2>/dev/null | grep -oE 'attempt=[0-9a-f]+' | head -1 | cut -d= -f2)
[[ -n "$AID" ]] && check "[5b] the printed block carries an attempt id" pass || check "[5b] no attempt id in the printed block" fail
OUT2=$(relay s1 PostToolUse "$PT")   # mkdir-gate: returns hook output, never a path
jq -e '.hookSpecificOutput.hookEventName == "PostToolUse"' <<<"$OUT2" >/dev/null 2>&1 \
  && check "[5c] unconfirmed after one event: PostToolUse prints it again under its own event name" pass || check "[5c] unconfirmed verdict not re-printed" fail
AID2=$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT2" 2>/dev/null | grep -oE 'attempt=[0-9a-f]+' | head -1 | cut -d= -f2)
[[ -n "$AID2" && "$AID2" != "$AID" ]] && check "[5d] a re-print is a new attempt id" pass || check "[5d] re-print reused attempt id" fail

# === [6] confirmation: the parent transcript shows the attempt → never printed again ===
confirm_in "$PT" "$AID2"
OUT=$(relay s1 UserPromptSubmit "$PT")   # mkdir-gate: returns hook output, never a path
shopt -s nullglob; CF=("$CACHE/agent-leak-verdict-s1-"*.confirmed); shopt -u nullglob
[[ -z "$OUT" && ${#CF[@]} -eq 1 && $(pending s1) -eq 0 ]] && check "[6a] attachment with the attempt id after the offset → confirmed, silent" pass || check "[6a] confirmation not honoured (out=${OUT:0:40} confirmed=${#CF[@]})" fail
dispatch s1 toolu_r6; echo leak > "$GIT/leak-1.txt"; stop s1 toolu_r6 >/dev/null; rm -f "$GIT/leak-1.txt"
[[ $(pending s1) -eq 0 ]] && check "[6b] the same text after confirmation is not re-published" pass || check "[6b] a confirmed verdict was re-published" fail

# === [7] an attachment from BEFORE the attempt's offset does not confirm it ===
PT7="$ROOT/parent-s3.jsonl"; : > "$PT7"
OUT=$(relay s3 UserPromptSubmit "$PT7")   # mkdir-gate: returns hook output, never a path
A7=$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT" | grep -oE 'attempt=[0-9a-f]+' | head -1 | cut -d= -f2)
confirm_in "$PT7" "$A7"
# Move the recorded offset past that attachment: it now predates the attempt.
sed -i -E 's#\t[0-9]*$#\t'"$(stat -c %s "$PT7")"'#' "$CACHE/agent-leak-verdict-s3-"*.attempts
OUT=$(relay s3 UserPromptSubmit "$PT7")   # mkdir-gate: returns hook output, never a path
[[ -n "$OUT" ]] && check "[7] an attachment before the recorded offset does not confirm the attempt" pass || check "[7] a stale attachment confirmed a later attempt" fail

# === [8] the bound: after 3 unconfirmed attempts the verdict is kept as .undelivered ===
relay s3 PostToolUse "$PT7" >/dev/null      # attempt 3
OUT=$(relay s3 PostToolUse "$PT7")   # mkdir-gate: returns hook output, never a path (bound reached)
shopt -s nullglob; UD=("$CACHE/agent-leak-verdict-s3-"*.undelivered); shopt -u nullglob
[[ -z "$OUT" && ${#UD[@]} -eq 1 && $(pending s3) -eq 0 ]] && check "[8] three unconfirmed attempts → .undelivered, kept on disk, silent" pass || check "[8] bound not enforced (out=${OUT:0:30} undelivered=${#UD[@]})" fail

# === [9] rendered text wins over raw content (HP-097) ===
SID=s9; dispatch $SID toolu_r9; echo leak > "$GIT/leak-9.txt"; stop $SID toolu_r9 >/dev/null; rm -f "$GIT/leak-9.txt"
PT9="$ROOT/parent-s9.jsonl"; : > "$PT9"
OUT=$(relay $SID UserPromptSubmit "$PT9")   # mkdir-gate: returns hook output, never a path
A9=$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT" | grep -oE 'attempt=[0-9a-f]+' | head -1 | cut -d= -f2)
# The transcript row's shape (HP-097): `rendered` sits on the row, beside `attachment`.
jq -nc --arg a "$A9" '{type:"attachment", attachment:{type:"hook_additional_context", content:["attempt=" + $a], hookEvent:"UserPromptSubmit"}, rendered:[{type:"text", content:"(rewritten by a mod)"}]}' >> "$PT9"
OUT=$(relay $SID UserPromptSubmit "$PT9")   # mkdir-gate: returns hook output, never a path
[[ -n "$OUT" ]] && check "[9] an attempt id present only in raw content, not in rendered text, is not confirmed" pass || check "[9] raw content confirmed a send whose rendered text dropped it" fail
A9B=$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT" | grep -oE 'attempt=[0-9a-f]+' | head -1 | cut -d= -f2)
jq -nc --arg a "$A9B" '{type:"attachment", attachment:{type:"hook_additional_context", content:["attempt=" + $a], hookEvent:"UserPromptSubmit"}, rendered:[{type:"text", content:("<system-reminder>attempt=" + $a + "</system-reminder>")}]}' >> "$PT9"
OUT=$(relay $SID PostToolUse "$PT9")   # mkdir-gate: returns hook output, never a path
[[ -z "$OUT" && -f "$(ls "$CACHE/agent-leak-verdict-$SID-"*.confirmed 2>/dev/null | head -1)" ]] && check "[9b] the id in the row's rendered text confirms the attempt" pass || check "[9b] a delivered row with the id in rendered was not confirmed (out=${OUT:0:30})" fail

# === [9c] an older attempt delivered late still confirms (HP-089 queued send) ===
SID=s9c; dispatch $SID toolu_r9c; echo leak > "$GIT/leak-9c.txt"; stop $SID toolu_r9c >/dev/null; rm -f "$GIT/leak-9c.txt"
PT9C="$ROOT/parent-s9c.jsonl"; : > "$PT9C"
OUT=$(relay $SID UserPromptSubmit "$PT9C")   # mkdir-gate: returns hook output, never a path
A9C1=$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT" | grep -oE 'attempt=[0-9a-f]+' | head -1 | cut -d= -f2)
relay $SID PostToolUse "$PT9C" >/dev/null    # attempt 2 printed before attempt 1's row lands; never delivered
jq -nc --arg a "$A9C1" '{type:"attachment", attachment:{type:"hook_additional_context", content:["attempt=" + $a], hookEvent:"UserPromptSubmit"}, rendered:[{type:"text", content:("<system-reminder>attempt=" + $a + "</system-reminder>")}]}' >> "$PT9C"
OUT=$(relay $SID PostToolUse "$PT9C")   # mkdir-gate: returns hook output, never a path
[[ -z "$OUT" && -n "$(ls "$CACHE/agent-leak-verdict-$SID-"*.confirmed 2>/dev/null)" ]] && check "[9c] attempt 1 delivered after attempt 2 was printed confirms the verdict" pass || check "[9c] a late delivery of an earlier attempt was ignored (out=${OUT:0:40})" fail

# === [10] manifest: relay registered on UserPromptSubmit and all-tools PostToolUse ===
MANIFEST="$REPO/dhx-plugin/plugins/dhx/hooks/hooks.json"
jq -e '[.hooks.UserPromptSubmit[].hooks[].command | select(contains("dhx-agent-leak-relay.sh"))] | length == 1' "$MANIFEST" >/dev/null 2>&1 \
  && check "[10a] relay registered once on UserPromptSubmit" pass || check "[10a] relay not registered on UserPromptSubmit" fail
jq -e '[.hooks.PostToolUse[] | select(.matcher == "*") | .hooks[].command | select(contains("dhx-agent-leak-relay.sh"))] | length == 1' "$MANIFEST" >/dev/null 2>&1 \
  && check "[10b] relay registered once on PostToolUse matcher \"*\"" pass || check "[10b] relay not registered on PostToolUse \"*\"" fail

# === [11] parent recheck (decisions.md 2026-12-12 parent-recheck row): a background command's
# finish notice Claude Code never delivered to the stopped agent, recorded only as a parent queue
# row, is checked on the first parent event after the grace — the relay is that event's hook ===
SID=s11; T0=1000000000
dispatch $SID toolu_r11
TP11="$AG/agent-ar11.jsonl"; jq -n '{toolUseId:"toolu_r11"}' > "$AG/agent-ar11.meta.json"
jq -nc --arg ts "$(date -u -d @$((T0 - 60)) +%Y-%m-%dT%H:%M:%S.000Z)" \
  '{type:"user", timestamp:$ts, message:{role:"user", content:[{type:"tool_result", tool_use_id:"toolu_l11", content:"Command running in background with ID: b11."}]}, toolUseResult:{backgroundTaskId:"b11"}}' > "$TP11"
PT11="$ROOT/parent-11.jsonl"; : > "$PT11"
echo leak > "$GIT/leak-11.txt"
jq -n --arg s $SID --arg tp "$TP11" --arg pp "$PT11" \
  '{session_id:$s, agent_type:"general-purpose", agent_transcript_path:$tp, transcript_path:$pp, hook_event_name:"SubagentStop"}' \
  | DHX_AGENT_LEAK_NOW=$T0 "$CHECK" >/dev/null 2>&1
jq -nc --arg ts "$(date -u -d @$((T0 + 10)) +%Y-%m-%dT%H:%M:%S.000Z)" --arg c "<task-notification>
<task-id>b11</task-id>
<tool-use-id>toolu_l11</tool-use-id>
<status>completed</status>
<summary>Background command \"x\" completed (exit code 0)</summary>
</task-notification>" '{type:"queue-operation", operation:"enqueue", timestamp:$ts, sessionId:"p", content:$c}' >> "$PT11"
shopt -s nullglob; R11=("$CACHE/agent-leak-$SID-"*.meta.json); MK11=("$CACHE/agent-leak-$SID-"*.deferred); shopt -u nullglob
[[ ${#R11[@]} -eq 1 && ${#MK11[@]} -eq 1 ]] && check "[11a] the agent's deferring stop leaves its record and a recheck marker" pass || check "[11a] record/marker missing after the deferring stop (${#R11[@]}/${#MK11[@]})" fail
export DHX_AGENT_LEAK_NOW=$((T0 + 30))
OUT=$(relay $SID PostToolUse "$PT11")   # mkdir-gate: returns hook output, never a path
[[ -z "$OUT" && -f "${R11[0]}" ]] && check "[11b] a parent event inside the grace rechecks nothing" pass || check "[11b] rechecked inside the grace (out=${OUT:0:40})" fail
export DHX_AGENT_LEAK_NOW=$((T0 + 100))
OUT=$(relay $SID PostToolUse "$PT11" agent-x)   # mkdir-gate: returns hook output, never a path
[[ -z "$OUT" && -f "${R11[0]}" ]] && check "[11c] a subagent's own payload (agent_id) rechecks nothing" pass || check "[11c] a subagent payload ran the recheck" fail
OUT=$(relay $SID UserPromptSubmit "$PT11")   # mkdir-gate: returns hook output, never a path
CTX=$(jq -r '.hookSpecificOutput.additionalContext // empty' <<<"$OUT" 2>/dev/null)
grep -q "late check" <<<"$CTX" && grep -q "leak-11.txt" <<<"$CTX" && [[ ! -f "${R11[0]}" && ! -f "${MK11[0]}" ]] \
  && check "[11d] the first parent event after the grace claims the record and relays the late verdict in the same event" pass \
  || check "[11d] the parent event did not recheck and relay (ctx=${CTX:0:50})" fail
unset DHX_AGENT_LEAK_NOW
rm -f "$GIT/leak-11.txt"

# === [12] a delivery attachment glued to a NUL block in the parent transcript (decisions.md
# 2026-12-12 parent-witness binary-read row) still confirms the attempt ===
SID=s12
dispatch $SID toolu_r12
echo leak > "$GIT/leak-12.txt"
stop $SID toolu_r12 >/dev/null
rm -f "$GIT/leak-12.txt"
PT12="$ROOT/parent-s12.jsonl"; : > "$PT12"
OUT=$(relay $SID UserPromptSubmit "$PT12")   # mkdir-gate: returns hook output, never a path
A12=$(jq -r '.hookSpecificOutput.additionalContext' <<<"$OUT" 2>/dev/null | grep -oE 'attempt=[0-9a-f]+' | head -1 | cut -d= -f2)
printf '\0\0\0\0' >> "$PT12"
confirm_in "$PT12" "$A12"
OUT=$(relay $SID UserPromptSubmit "$PT12")   # mkdir-gate: returns hook output, never a path
[[ -n "$A12" && -z "$OUT" && $(pending $SID) -eq 0 ]] \
  && check "[12] a delivery attachment glued to a NUL block confirms the attempt: not printed again" pass \
  || check "[12] a delivery glued to a NUL block was missed: re-printed (attempt=$A12 out=${OUT:0:40})" fail
echo ""
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
