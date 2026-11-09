#!/usr/bin/env bash
# dhx-goodnight-scope-guard.sh — PreToolUse hook (Bash matcher)
# Patterns: HP-003, HP-061, HP-107, HP-108
#
# While a /dhx:goodnight grant is live in the calling session, refuses an outward command (a push
# other than to main, a branch deletion, gh pr/issue writes, a non-GET gh api, deleting a path
# outside the session's worktree that the session did not create) unless a recorded scope item's
# targets name its target, and tells the lane to park the step (skills dhx/goodnight/SKILL.md
# § Park). Outside a live grant it does nothing. The analysis, and what it does not judge, live in
# the sibling dhx-goodnight-scope-guard.py; this wrapper only filters, cheapest first, so python
# starts only for a git/gh/rm-shaped command in a session whose transcript holds a typed
# /dhx:goodnight line:
#   1. a subagent's call (payload agent_id, HP-003) — a grant is never relayed to a subagent;
#   2. no git / gh / rm / rmdir / unlink word anywhere in the command;
#   3. no `<command-name>/dhx:goodnight</command-name>` in the transcript (fixed-string grep).
# Decision: `permissionDecision:"deny"` JSON on stdout, exit 0 (HP-061). Silent otherwise.
set -uo pipefail

INPUT=$(cat)
[[ -z "$INPUT" ]] && exit 0

AGENT="" TP="" CMD=""
{ IFS= read -r -d '' AGENT; IFS= read -r -d '' TP; IFS= read -r -d '' CMD; } < <(
  jq -j '(.agent_id // ""), "\u0000", (.transcript_path // ""), "\u0000", (.tool_input.command // ""), "\u0000"' \
    <<<"$INPUT" 2>/dev/null)
[[ -n "$AGENT" || -z "$TP" || -z "$CMD" ]] && exit 0

# The word test runs on a copy with backslashes and quotes removed (`r\m`, `"r"m` and `g\it` are rm and
# git to bash); a `$'…'` word can spell any name, so its presence alone sends the command on.
FLAT=${CMD//$'\\\n'/}; FLAT=${FLAT//\\/}; FLAT=${FLAT//\"/}; FLAT=${FLAT//\'/}
[[ "$CMD" == *"\$'"* ]] || grep -Eq '(^|[^[:alnum:]_.-])(git|gh|rm|rmdir|unlink)([^[:alnum:]_.-]|$)' <<<"$FLAT" || exit 0
[[ -f "$TP" ]] || exit 0
grep -qF '<command-name>/dhx:goodnight</command-name>' "$TP" 2>/dev/null || exit 0

SELF=$(readlink -f "${BASH_SOURCE[0]}")
ANALYZER="${SELF%.sh}.py"
[[ -f "$ANALYZER" ]] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

python3 -B "$ANALYZER" <<<"$INPUT"
exit 0
