#!/usr/bin/env bash
# dhx-bash-rm-prompt-deny.sh — PermissionRequest hook (Bash matcher)
# Patterns: HP-069, HP-084
#
# Answers Claude Code's unapprovable `rm` safety-check prompt with an immediate
# deny that carries the rewrite, instead of letting the prompt sit out its
# auto-deny window (120 s, measured 2026-10-08 on CC 2.1.293; HP-069).
#
# PermissionRequest fires only AFTER CC has decided to ask, so this hook never
# predicts CC's check (the PreToolUse approach was refuted: CC's derived and
# inline-shell branches cannot be mirrored — skills
# reports/2026-10-07-cc-rm-autonomy-pressure-test/). It cannot see WHICH check
# asked (the hook input carries no reason — HP-084), so it gates narrowly and
# its message says what it cannot tell:
#   - permission_mode is bypassPermissions (only bypass-immune checks still ask);
#   - CC offered no suggestions (safety-check asks carry `suggestions:[]`);
#   - the command contains an rm/rmdir word, quoted text included (CC's check
#     re-parses quoted strings and -c scripts).
# Not every rm refusal reaches it: CC 2.1.318's code-mode refusal ("This command
# was not run. … write the full path …", Eval tool only) is a tool-result deny with
# no ask, so no PermissionRequest fires (HP-069). The card's variable-target line
# gives the same advice for a variable that has a value (2026-11-03).
# Residual (accepted at the 2026-10-08 steer point): another bypass-immune
# check asking on a command that also contains `rm` — e.g. outside-read
# blocking, unset on this machine — gets this card; the card says so.
#
# Decision: hookSpecificOutput.decision {behavior:"deny",message} on stdout,
# exit 0 (HP-084). Silent and fail-open otherwise: no output leaves CC's own
# prompt in place. Kill switch: DHX_RM_PROMPT_DENY_OFF=1.
set -uo pipefail

[[ -n "${DHX_RM_PROMPT_DENY_OFF:-}" ]] && exit 0
command -v jq >/dev/null 2>&1 || exit 0

INPUT=$(cat)
[[ -z "$INPUT" ]] && exit 0

jq -e '
  .hook_event_name == "PermissionRequest"
  and .tool_name == "Bash"
  and .permission_mode == "bypassPermissions"
  and (((.permission_suggestions // []) | length) == 0)
  and ((.tool_input.command // "") | type == "string"
       and test("(^|[^A-Za-z0-9_.-])(rm|rmdir)($|[^A-Za-z0-9_.-])"))
' <<<"$INPUT" >/dev/null 2>&1 || exit 0

MSG='Denied at once by dhx-bash-rm-prompt-deny: Claude Code stopped this command for human approval (a check bypass mode cannot skip), and this hook answers that prompt now instead of letting it wait out its 120 s timeout. The usual cause is Claude Code'"'"'s rm safety check, which refuses an rm/rmdir whose target it cannot prove safe. Do not route the removal through another tool or shell to get past it. Rewrite instead:
- ordinary variable target: write it "${VAR:?}" (refuses an empty value); if the variable has a value (exported, or set in the command) or Claude Code says to write the full path, write the full literal path instead;
- derived target (from $(...), cat, a file, string surgery): print the path in one call, then rm the literal path in the next;
- the rm only clears stale content: truncate with : > file instead;
- rm text inside bash -c, sh -c, eval or a quoted argument (even as test data): put that code in a script file and run the file;
- scratch under the job tmp dir: leave it, it is removed with the job.
If none of these fits, the command deletes nothing, or it was stopped for another reason (e.g. a read outside the working directory), it needs the operator'"'"'s approval: say so and stop; do not retry the same command.'

jq -cn --arg m "$MSG" \
  '{hookSpecificOutput:{hookEventName:"PermissionRequest",decision:{behavior:"deny",message:$m}}}'
exit 0
