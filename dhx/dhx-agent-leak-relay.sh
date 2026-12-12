#!/usr/bin/env bash
# dhx-agent-leak-relay.sh — UserPromptSubmit + PostToolUse (all tools), parent session only
# Patterns: HP-003, HP-009, HP-011, HP-021, HP-046, HP-055, HP-080, HP-089, HP-097, HP-099, HP-100
#
# Carries dhx-agent-leak-check.sh's verdicts to the PARENT session. The check runs on
# SubagentStop, whose output is recorded only in the stopping subagent's own transcript
# (HP-021 output destination), so since the 2026-05-08 move to SubagentStop a correct
# LEAK SUSPECTED reached no one. The check now also publishes each distinct verdict text
# to a session-scoped mailbox file before it deletes its baseline; this hook drains it.
#
# WHEN (operator choice "Mailbox, every parent event", decisions.md 2026-10-28): every
# parent UserPromptSubmit — a background agent's completion opens a parent turn whose
# prompt-submit hooks fire ~100 ms after the check (HP-100) — and every parent PostToolUse,
# which covers foreground Agent returns (HP-011) and gives a late verdict more chances.
# A payload carrying agent_id comes from inside a subagent (HP-003): never drain there.
#
# DELIVERY (operator choice "Retain until confirmed", HP-089): printing is not delivery —
# a sibling hook's block, CC's cancel or a withdrawn queued prompt can drop a send after
# this hook ran. Each print is an ATTEMPT: its id, the parent transcript path and that
# transcript's size are recorded. At the next eligible event the transcript is read
# forward from EACH recorded attempt's offset (a queued send can land after a later
# attempt was printed) for a hook_additional_context attachment carrying that attempt's
# id (in the row's `rendered`, which sits beside `attachment`, where present — HP-097 —
# else in `.attachment.content`). Found → the verdict is
# confirmed and never printed again. Not found → it prints again as a new attempt, up to
# MAX_ATTEMPTS, after which it stays on disk renamed .undelivered.
#
# Mailbox (written by the check): $HOME/.cache/dhx/agent-leak-verdict-<session>-<id>.txt
#   <id> = first 16 hex of the verdict text's sha256, so a gap repeated on every stop is
#   one verdict. Sidecars: <base>.attempts (one "attempt<TAB>transcript<TAB>offset" line
#   per print), <base>.lock (mkdir lock between concurrent drains). Terminal states:
#   <id>.confirmed, <id>.undelivered (renamed from .txt; kept for forensics). <id>.abandoned is
#   a pending .txt that scripts/agent-leak-cache-gc.sh retired when it judged the session gone;
#   this hook renames its own session's back to .txt before draining.
#
# RECHECK (2026-12-12, decisions.md row of that date): a stop the check deferred on live
# background work leaves <record>.deferred beside the record. When Claude Code never delivers the
# work's finish notice to the agent (measured: on 2.1.285+ the only trace is a queue row in the
# parent transcript), no later stop of the agent runs the check. Before draining, each of this
# session's markers whose stop is RECHECK_GRACE old and whose live ids all appear somewhere in
# the parent transcript (a fixed-string prefilter) is handed to the check, which decides: it
# claims only on an accepted witness, re-confirms the agent has not run again, and publishes
# to this mailbox, so the drain below can attempt delivery on the same event.
#
# OUTPUT: one JSON object or nothing; every error path exits 0 silently. Silent and cheap
# on the happy path: with no pending verdict or marker for ANY session, it exits before jq.

set -uo pipefail
[[ "${DHX_SKIP_AGENT_LEAK_RELAY:-0}" == "1" ]] && exit 0

CACHE="${DHX_AGENT_LEAK_MAILBOX_DIR:-$HOME/.cache/dhx}"   # test seam, shared with the check
MAX_ATTEMPTS=3
TEXT_CAP=3000      # per verdict; HP-080: output over ~10 KB is persisted to a 2 KB preview
TOTAL_CAP=8000

RECORDS="$HOME/.cache/dhx"   # the check's records and markers (the check derives it from HOME alone)
CHECK_HOOK="${DHX_AGENT_LEAK_CHECK:-$(dirname "${BASH_SOURCE[0]}")/dhx-agent-leak-check.sh}"
RECHECK_GRACE="${DHX_AGENT_LEAK_RECHECK_GRACE:-60}"

shopt -s nullglob
ANY=("$CACHE"/agent-leak-verdict-*.txt "$CACHE"/agent-leak-verdict-*.abandoned "$RECORDS"/agent-leak-*.deferred)
shopt -u nullglob
[[ ${#ANY[@]} -gt 0 ]] || exit 0
command -v jq >/dev/null 2>&1 || exit 0

INPUT=$(cat)
[[ -n "$INPUT" ]] || exit 0
# NUL-framed parse (a TAB-split read collapses an empty field; see dhx-session-registry-prompt.sh).
{ IFS= read -r -d '' SESSION; IFS= read -r -d '' AGENT_ID; IFS= read -r -d '' EVENT; IFS= read -r -d '' TRANSCRIPT; } < <(printf '%s' "$INPUT" | jq -j '
  def f: (. // "") | tostring | if (explode | index(0)) != null then error("NUL") else . end;
  (.session_id | f), "\u0000", (.agent_id | f), "\u0000", (.hook_event_name | f), "\u0000", (.transcript_path | f), "\u0000"' 2>/dev/null) || exit 0
[[ -z "${AGENT_ID:-}" ]] || exit 0
[[ -n "${SESSION:-}" ]] || exit 0
case "$EVENT" in UserPromptSubmit|PostToolUse) ;; *) exit 0 ;; esac

# Restore (2026-10-28 janitor, decisions.md row of that date): scripts/agent-leak-cache-gc.sh
# renames a pending .txt of a session it judged gone to .abandoned. This session is running,
# so that judgement was wrong: put each back under the same per-verdict lock, and let the
# drain below deliver it. A .txt already re-published for the same text wins.
shopt -s nullglob
for ab in "$CACHE/agent-leak-verdict-${SESSION}-"*.abandoned; do
  base="${ab%.abandoned}"
  mkdir "${base}.lock" 2>/dev/null || continue
  if [[ -e "${base}.txt" ]]; then rm -f "$ab" 2>/dev/null; else mv -f "$ab" "${base}.txt" 2>/dev/null; fi
  rmdir "${base}.lock" 2>/dev/null
done
MARKERS=("$RECORDS/agent-leak-${SESSION}-"*.deferred)
shopt -u nullglob

# Recheck gate, cheap first: the marker's own grace, then every live id present in the parent.
NOW=$(if [[ -n "${DHX_AGENT_LEAK_NOW:-}" ]]; then printf '%s' "$DHX_AGENT_LEAK_NOW"; else date +%s; fi)
for mk in "${MARKERS[@]}"; do
  [[ -f "${mk%.deferred}.meta.json" ]] || continue          # claimed or gone: its claimer removes the marker
  { IFS= read -r -d '' stop_epoch; IFS= read -r -d '' ptp; IFS= read -r -d '' ids; } < <(jq -j '
    (.stop_epoch // "" | tostring), "\u0000", (.parent_transcript_path // "" | strings), "\u0000",
    ([.launches[]?.id | strings] | join("\n")), "\u0000"' "$mk" 2>/dev/null) || continue
  [[ "$stop_epoch" =~ ^[0-9]+$ && -f "$ptp" && -n "$ids" ]] || continue
  (( NOW - stop_epoch >= RECHECK_GRACE )) || continue
  all=1
  while IFS= read -r id; do
    [[ -z "$id" ]] && continue
    grep -qF -- "$id" "$ptp" 2>/dev/null || { all=0; break; }
  done <<<"$ids"
  (( all )) || continue
  jq -nc --arg s "$SESSION" --arg m "$mk" '{session_id:$s, leak_recheck_marker:$m}' \
    | DHX_AGENT_LEAK_MAILBOX_DIR="$CACHE" "$CHECK_HOOK" >/dev/null 2>&1
done

shopt -s nullglob
PENDING=("$CACHE/agent-leak-verdict-${SESSION}-"*.txt)
shopt -u nullglob
[[ ${#PENDING[@]} -gt 0 ]] || exit 0

TRANSCRIPT_SIZE=""
if [[ -n "${TRANSCRIPT:-}" && -f "$TRANSCRIPT" ]]; then
  TRANSCRIPT_SIZE=$(stat -c %s -- "$TRANSCRIPT" 2>/dev/null || stat -f %z -- "$TRANSCRIPT" 2>/dev/null) || TRANSCRIPT_SIZE=""
fi

# Did attempt $1 reach the model? Reads transcript $2 forward from byte offset $3.
# Leading NULs are stripped first: a NUL block in a transcript runs straight into the next row.
confirmed() {
  local aid="$1" tp="$2" off="$3"
  [[ -n "$aid" && -f "$tp" && "$off" =~ ^[0-9]+$ ]] || return 1
  tail -c "+$((off + 1))" -- "$tp" 2>/dev/null | jq -e -R --arg a "attempt=$aid" '
    (if startswith("\u0000") then sub("^\u0000+"; "") else . end) | fromjson? // empty
    | select(.type == "attachment" and (.attachment.type // "") == "hook_additional_context")
    | (.rendered // .attachment.content) | tostring | select(contains($a))
  ' >/dev/null 2>&1
}

BLOCKS=()
TOTAL=0
for txt in "${PENDING[@]}"; do
  base="${txt%.txt}"
  vid="${base##*-}"
  lock="${base}.lock"
  mkdir "$lock" 2>/dev/null || continue          # a concurrent drain holds this verdict
  [[ -f "$txt" ]] || { rmdir "$lock" 2>/dev/null; continue; }
  attempts="${base}.attempts"
  # Every recorded attempt is checked, each from its own offset: a queued send can land
  # after a later attempt was printed (HP-089), and that delivery still counts.
  n=0; delivered=0
  if [[ -f "$attempts" ]]; then
    n=$(grep -c . "$attempts" 2>/dev/null); n=${n:-0}
    # cut, not `IFS=$'\t' read`: TAB is IFS whitespace, so an empty transcript field would
    # collapse and shift the offset into the path (probe-tab-ifs-field-collapse-lint.sh).
    while IFS= read -r line; do
      if confirmed "$(cut -f1 <<<"$line")" "$(cut -f2 <<<"$line")" "$(cut -f3 <<<"$line")"; then
        delivered=1; break
      fi
    done < "$attempts"
  fi
  if (( delivered )); then
    mv -f "$txt" "${base}.confirmed" 2>/dev/null
    rmdir "$lock" 2>/dev/null; continue
  fi
  if (( n >= MAX_ATTEMPTS )); then
    mv -f "$txt" "${base}.undelivered" 2>/dev/null
    rmdir "$lock" 2>/dev/null; continue
  fi
  # Without a transcript offset this attempt could never be confirmed: print, but record
  # the attempt anyway so the bound still holds.
  aid=$(od -An -N4 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
  [[ -n "$aid" ]] || aid="$$$RANDOM"
  body=$(head -c "$TEXT_CAP" -- "$txt" 2>/dev/null)
  block="[agent-leak verdict=${vid} attempt=${aid} — relayed from a finished subagent's SubagentStop check; delivery $((n + 1))/${MAX_ATTEMPTS}]
${body}"
  if (( TOTAL + ${#block} > TOTAL_CAP )) && (( ${#BLOCKS[@]} > 0 )); then
    rmdir "$lock" 2>/dev/null; break               # the rest waits for the next event
  fi
  printf '%s\t%s\t%s\n' "$aid" "${TRANSCRIPT:-}" "${TRANSCRIPT_SIZE:-}" >> "$attempts" 2>/dev/null || { rmdir "$lock" 2>/dev/null; continue; }
  BLOCKS+=("$block")
  TOTAL=$((TOTAL + ${#block}))
  rmdir "$lock" 2>/dev/null
done

[[ ${#BLOCKS[@]} -gt 0 ]] || exit 0
CONTEXT=$(printf '%s\n\n' "${BLOCKS[@]}")
jq -nc --arg ev "$EVENT" --arg ctx "$CONTEXT" --arg n "${#BLOCKS[@]}" '{
  systemMessage: ("⚠ agent-leak: " + $n + " verdict(s) from finished worktree subagents — see the relayed WORKTREE LEAK / DETECTION GAP text"),
  hookSpecificOutput: {hookEventName: $ev, additionalContext: $ctx}
}'
exit 0
