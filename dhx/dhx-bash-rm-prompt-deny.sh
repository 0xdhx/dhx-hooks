#!/usr/bin/env bash
# dhx-bash-rm-prompt-deny.sh — PermissionRequest hook (Bash matcher)
# Patterns: HP-003, HP-069, HP-084
#
# Answers Claude Code's unapprovable `dangerousRemoval` safety-check prompt with
# an immediate deny that carries the rewrite, instead of letting the prompt wait.
# How long it would wait depends on who asked (CC 2.1.322, HP-069): the main
# thread auto-denies after 120 s (instantly after three unanswered); a background
# subagent's ask has NO window and waits until a human answers (field: 513 min);
# a foreground subagent's window is unmeasured (likely the main thread's).
#
# PermissionRequest fires only AFTER CC has decided to ask, so this hook never
# predicts CC's check (the PreToolUse approach was refuted: CC's derived and
# inline-shell branches cannot be mirrored — skills
# reports/2026-10-07-cc-rm-autonomy-pressure-test/). It cannot see WHICH check
# asked (the hook input carries no reason — HP-084), so it gates narrowly and
# its message says what it cannot tell. Common gate:
#   - permission_mode is bypassPermissions (only bypass-immune checks still ask);
#   - CC offered no suggestions (safety-check asks carry `suggestions:[]`);
#   - the command is a string.
# Then one of two cards:
#   - rm card, any thread: the command contains an rm/rmdir word, quoted text
#     included (CC's check re-parses quoted strings and -c scripts);
#   - parse card, subagents only: no rm word and `agent_id` is a non-empty
#     string (present only on a subagent's ask — HP-003/HP-084, live on 2.1.322).
#     Since 2.1.322 the same check asks on ANY command its parser cannot read
#     unambiguously, rm or not. Since 2.1.327 its wording splits on CC's own rm
#     test: a command that may hold rm keeps "could not be checked for dangerous
#     rm operations"; one without gets "can't be sure it read this command the
#     way the shell will", which invites a plain-syntax resend of a command that
#     deletes nothing and sends any deletion to the user. This hook never reads
#     that text (the input carries none, HP-084), so the split changes what the
#     parse card says, not when it fires. Its deny replaces CC's message for the
#     subagent, so the card carries CC's two instructions itself, the deletion
#     rule first (operator ruling 2026-11-18, pre-steer F3). A main-thread no-rm
#     ask stays silent on purpose: it keeps the operator's 120 s chance to approve
#     (operator ruling 2026-11-11, "Bg subagents only").
# CC 2.1.330 asks on more rm targets aimed at /, the home folder, a top-level folder or
# the working folder (one more shape: a relative target after a cd it cannot follow),
# all through the same `suggestions:[]` builder, so the gate is unchanged; the rm card
# names the location targets as operator-only (no rewrite clears them) and the cd case
# as a literal absolute path (2026-11-21, HP-084).
# Not every rm refusal reaches it: CC 2.1.318's code-mode refusal ("This command
# was not run. … write the full path …", Eval tool only) is a tool-result deny with
# no ask, so no PermissionRequest fires (HP-069). The card's variable-target line
# gives the same advice for a variable that has a value (2026-11-03).
# Residual (accepted at the 2026-10-08 steer point): another bypass-immune
# check asking on a command that also contains `rm` — e.g. outside-read
# blocking, unset on this machine — gets the rm card; any such check asking a
# subagent about a no-rm command gets the parse card. Both cards say so.
#
# Decision: hookSpecificOutput.decision {behavior:"deny",message} on stdout,
# exit 0 (HP-084). Silent and fail-open otherwise: no output leaves CC's own
# prompt in place. Kill switch: DHX_RM_PROMPT_DENY_OFF=1 (answers nothing; the
# log below still records).
#
# THE ASK LOG (2026-12-12, .planning/backlog/2026-12-10-permission-prompt-observer-for-
# compiled-cc-builds.md step 2): compiled builds (2.1.339+) cannot be read for their
# permission checks, so this hook — the one place a bypass-mode Bash ask is seen — appends
# one JSONL row for EVERY PermissionRequest:Bash ask in bypassPermissions with a string
# command, before and regardless of the card choice (asks with suggestions and main-thread
# no-rm asks it stays silent on included). The row holds no command text: an opaque id,
# time, build (AI_AGENT, else /proc/$CLAUDE_PID/exe; "unknown"), agent_id, suggestion
# count (null when absent), the card chosen (rm|parse|none|off), transcript path, session,
# sha256 of the exact command bytes, and feature tokens. scripts/cc-bash-asks.py lists the
# rows (resolving each command from its transcript by hash), and the hourly posture check
# cc-bash-ask-volume counts them over 48 h. Private (umask 077), rotated to <log>.1 past
# DHX_BASH_ASK_LOG_MAX bytes (a "rotated" row opens the new file); a row that cannot be
# appended leaves a line in <log>.drops, so a gap reads as lost coverage, never a quiet day.
# Every logging step is fail-open and runs after the decision is printed: it never changes
# or delays the answer. Seams: DHX_BASH_ASK_LOG (path; default
# ${XDG_STATE_HOME:-~/.local/state}/dhx/bash-asks.jsonl), DHX_BASH_ASK_LOG_OFF=1.
set -uo pipefail

# The parse card's 2.1.327 wording carries out this decision (/dhx:discuss mini pre-steer release; a no-op here-doc so the
# record line stands on its own, as the commit-time evidence gate reads it):
: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-11-18-presteer-cc-2-1-327-adoption-evidence/presteer-release-1.json
PRESTEER_EVIDENCE
# The ask log carries out the 2026-12-12 decisions (F1 locator and digest, F2 48 h volume count):
: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-12-12-presteer-permission-prompt-observer-evidence/presteer-release-1.json
PRESTEER_EVIDENCE

DENY_OFF=${DHX_RM_PROMPT_DENY_OFF:-}
LOG_OFF=${DHX_BASH_ASK_LOG_OFF:-}
[[ -n "$DENY_OFF" && -n "$LOG_OFF" ]] && exit 0
command -v jq >/dev/null 2>&1 || exit 0

INPUT=$(cat)
[[ -z "$INPUT" ]] && exit 0

# The build, for the log: AI_AGENT reads claude-code_2-1-346_<role> in every hook CC runs (measured on
# 2.1.346, reports/2026-12-12-compiled-build-prompt-feasibility/README.md); the launching binary's path
# is the fallback.
VER=unknown
if [[ ${AI_AGENT:-} =~ ^claude-code_([0-9]+)-([0-9]+)-([0-9]+)(_|$) ]]; then
  VER="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.${BASH_REMATCH[3]}"
elif [[ -n ${CLAUDE_PID:-} ]]; then
  _exe=$(readlink "/proc/$CLAUDE_PID/exe" 2>/dev/null) && [[ ${_exe##*/} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && VER=${_exe##*/}
fi

# One jq pass: line 1 the card (rm|parse|none), line 2 the log row, or nothing when the input is not
# a bypass-mode Bash ask with a string command. The card rules are unchanged from before the log.
OUT=$(jq -r --arg ver "$VER" --arg ts "${EPOCHREALTIME:-}" '
  def feats: [
    (if test("(^|[^A-Za-z0-9_.-])(rm|rmdir)($|[^A-Za-z0-9_.-])") then "rm" else empty end),
    (if test("<<-?\\s*[\"'"'"']?[A-Za-z_]") then "heredoc" else empty end),
    (if test("\\$\\(|`") then "subst" else empty end),
    (if test("\"[^\"]*\\$[^\"]*\"") then "dq-dollar" else empty end),
    (if test("\"[^\"]*\\[[^\"]*\"") then "dq-bracket" else empty end),
    (if test("'"'"'[^'"'"']*\\$[^'"'"']*'"'"'") then "sq-dollar" else empty end),
    (if test("(^|[;&|(\\s])(bash|sh|zsh|dash)\\s+-[a-z]*c\\b|(^|[;&|(\\s])eval\\s") then "inline-shell" else empty end),
    (if test("(^|[;&|(\\s/])(node|deno|bun)\\s+(-e|--eval|-p)\\b|(^|[;&|(\\s/])python[0-9.]*\\s+-c\\b|(^|[;&|(\\s])(perl|ruby)\\s+-e\\b") then "inline-code" else empty end),
    (if test("(^|[;&|(\\s])(cd|pushd|popd)(\\s|$)") then "cd" else empty end),
    (if test("\n") then "multiline" else empty end),
    (if test("\\$\\{?[A-Za-z_]") then "var" else empty end),
    (if test("(^|[;&|(\\s])(find\\s.*-delete|unlink|shred|truncate|git\\s+clean)\\b") then "delete-other" else empty end),
    (if test("[*?]") then "glob" else empty end),
    (if test("[^|]\\|[^|]") then "pipe" else empty end),
    (if test("&&|\\|\\||;") then "chain" else empty end),
    (if test("\\\\[\"'"'"']|\"[^\"]*'"'"'[^\"]*'"'"'[^\"]*\"|'"'"'[^'"'"']*\"[^'"'"']*\"[^'"'"']*'"'"'") then "nested-quote" else empty end)
  ];
  if .hook_event_name == "PermissionRequest"
     and .tool_name == "Bash"
     and .permission_mode == "bypassPermissions"
     and ((.tool_input.command // null) | type == "string")
  then
    (if (((.permission_suggestions // []) | length) != 0) then "none"
     elif (.tool_input.command | test("(^|[^A-Za-z0-9_.-])(rm|rmdir)($|[^A-Za-z0-9_.-])")) then "rm"
     elif ((.agent_id // null) | type == "string" and length > 0) then "parse"
     else "none" end) as $card
    | $card,
      ({v: 1, ts: (($ts | tonumber? // now) * 1000 | floor), ver: $ver,
        agent_id: (if ((.agent_id // null) | type) == "string" then .agent_id else null end),
        sugg: (if ((.permission_suggestions // null) | type) == "array" then (.permission_suggestions | length) else null end),
        card: $card, session: (.session_id // null), transcript: (.transcript_path // null),
        feats: (.tool_input.command | feats)} | tojson)
  else empty end
' <<<"$INPUT" 2>/dev/null) || exit 0
[[ -z "$OUT" ]] && exit 0
CARD=${OUT%%$'\n'*}
ROW=${OUT#*$'\n'}
[[ -n "$DENY_OFF" ]] && CARD=off

# log_row: append the row (with its id, the command's sha256 and the chosen card) — every step
# fail-open, called after the decision is printed. A failed append leaves a line in <log>.drops.
log_row() {
  [[ -n "$LOG_OFF" ]] && return 0
  local log="${DHX_BASH_ASK_LOG:-${XDG_STATE_HOME:-$HOME/.local/state}/dhx/bash-asks.jsonl}"
  local max="${DHX_BASH_ASK_LOG_MAX:-4194304}" id sha size row
  umask 077
  mkdir -p "${log%/*}" 2>/dev/null
  read -r id < /proc/sys/kernel/random/uuid 2>/dev/null || id="r${RANDOM}${RANDOM}"
  sha=$(jq -j '.tool_input.command' <<<"$INPUT" 2>/dev/null | sha256sum 2>/dev/null) && sha=${sha%% *} || sha=null
  [[ $sha =~ ^[0-9a-f]{64}$ ]] || sha=null
  row=$(jq -c --arg id "$id" --arg sha "$sha" --arg card "$CARD" \
          '. + {id: $id, sha256: (if $sha == "null" then null else $sha end), card: $card}' <<<"$ROW" 2>/dev/null) || row=""
  if [[ -n "$row" ]]; then
    size=$(stat -c %s "$log" 2>/dev/null || echo 0)
    if [[ $size =~ ^[0-9]+$ && $max =~ ^[0-9]+$ && $size -gt $max ]]; then
      mv -f "$log" "$log.1" 2>/dev/null \
        && printf '{"v":1,"rotated":true,"ts":%s}\n' "$(jq -n 'now*1000|floor')" >> "$log" 2>/dev/null
    fi
    printf '%s\n' "$row" >> "$log" 2>/dev/null && return 0
  fi
  printf '{"v":1,"dropped":true,"ts":%s}\n' "$(jq -n 'now*1000|floor' 2>/dev/null || echo null)" >> "$log.drops" 2>/dev/null
  return 0
}

case "$CARD" in
rm)
MSG='Denied at once by dhx-bash-rm-prompt-deny: Claude Code stopped this command for human approval (a check bypass mode cannot skip), and this hook answers that prompt now instead of letting it wait (120 s on the main thread, with no time limit in a background subagent). The usual cause is Claude Code'"'"'s rm safety check, which refuses an rm/rmdir whose target it cannot prove safe. Do not route the removal through another tool or shell to get past it. Rewrite instead, except for the first case:
- the target is /, your home folder, a folder directly under / (such as /usr), a mounted drive, or the working folder or one of its parents: no rewrite clears it, and none may be tried; it needs the operator'"'"'s approval: say so and stop;
- a relative target after a cd, pushd or popd Claude Code cannot follow: write the target as its full literal absolute path;
- ordinary variable target: write it "${VAR:?}" (refuses an empty value); if the variable has a value (exported, or set in the command) or Claude Code says to write the full path, write the full literal path instead;
- derived target (from $(...), cat, a file, string surgery): print the path in one call, then rm the literal path in the next;
- the rm only clears stale content: truncate with : > file instead;
- rm text inside bash -c, sh -c, eval or a quoted argument (even as test data): put that code in a script file and run the file;
- scratch under the job tmp dir: leave it, it is removed with the job;
- the same check also stops any command its parser cannot read unambiguously ($ or [ inside quotes, heredocs, node -e or python -c code, nested quoting): create the file with the Write tool, then run it by path; that text must not appear in the Bash command at all.
If none of these fits, or the command was stopped for another reason (e.g. a read outside the working directory), it needs the operator'"'"'s approval: say so and stop; do not retry the same command.'
;;
parse)
MSG='Denied at once by dhx-bash-rm-prompt-deny: Claude Code stopped this command for human approval (a check bypass mode cannot skip). It came from a subagent, where that prompt waits with no time limit until a human answers, so this hook answers it now. The command has no rm in it, so the usual cause is Claude Code'"'"'s parse check: it stops any command, rm or not, when it "can'"'"'t be sure it read this command the way the shell will". Typical triggers: $ or [ inside quotes, a heredoc, node -e or python -c code, nested quoting.
First, and over every rewrite below: if the command deletes anything, by rm or any other means, or you are not sure what it does, it needs the operator'"'"'s approval: report that to whoever dispatched you and stop; do not send the deleting part again in any form.
Only a command you know deletes nothing, stopped for that parse reason, may be rewritten. Do not route the same text through another shell or tool to get past it. Instead:
- resend it in plain syntax that bash and zsh both read (no heredoc, no $ or [ inside quotes, no nested quoting); Claude Code itself says that is not a workaround;
- or create the file with the Write tool, then run it by path: the script (node file.cjs, bash file.sh), or the pattern or data the command embeds (grep -F -f patterns.txt target);
- either way, the text that confused the parser must not appear in the Bash command at all: not in a heredoc, not in node -e or python -c, not as a quoted argument.
If the command already has that shape, or it was stopped for another reason (e.g. a read outside the working directory), it needs the operator'"'"'s approval: report that to whoever dispatched you and stop; do not retry the same command.'
;;
*) log_row; exit 0 ;;
esac

jq -cn --arg m "$MSG" \
  '{hookSpecificOutput:{hookEventName:"PermissionRequest",decision:{behavior:"deny",message:$m}}}'
exec >&- 2>/dev/null   # the answer is complete: close stdout before the log is written
log_row
exit 0
