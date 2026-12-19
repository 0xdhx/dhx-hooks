#!/usr/bin/env bash
# dhx-todo-worth-row-check.sh — PostToolUse hook (Write|Edit|MultiEdit matcher)
# Patterns: HP-003, HP-009, HP-017, HP-038, HP-039
# Write-time advisory: a new pending todo with no `## Worth` section, in a repo whose
# pre-commit runs the skills worth-verdict-row leaf (leaf 14), will be refused at commit.
#
# Why it exists: leaf 14 (~/repos/<skills-monorepo>/scripts/hooks/pre-commit.d/14-worth-verdict-rows.sh)
# refuses an ADDED .planning/todos/pending/*.md that carries no `## Worth` section holding a
# ```worth row (~/repos/<skills-monorepo>/dhx-shared/references/worth-bar.md § The row). The dhx doors
# write that section; the GSD-native writers do not — gsd-core workflows add-todo.md
# (`.planning/todos/pending/${date}-${slug}.md`), note.md's promote path
# (`.planning/todos/pending/{id}.md`) and explore.md's todo route
# (`.planning/todos/pending/{slug}.md`) each Write the file and commit in a later call. This
# hook tells Claude between the two calls, so the row is written before the commit is tried.
# It is deliberately NOT a gsd-core patch (no gsd-local-patches fork to keep in step) and NOT
# a PreToolUse deny: leaf 14 stays the one hard gate, and a repo without it is never touched.
# Skills brief: ~/repos/<skills-monorepo>/.planning/backlog/2026-11-24-gsd-native-todo-writers-lack-the-worth-row-leaf-14-requires.md
#
# Fires only when ALL hold (each mirrors what leaf 14 itself judges):
#   1. file_path is a top-level `.planning/todos/pending/<name>.md` of the repo it lives in
#      (git toplevel of the WRITTEN FILE, never the session cwd); completed/ and any other
#      subdir are skipped;
#   2. the file on disk after the call has no `## Worth` heading outside code fences
#      (leaf 14's WORTH_H, CommonMark-shaped fences as its fenced_lines());
#   3. that repo runs leaf 14, read from what recurrence-gate-install.sh leaves on disk:
#      a framework repo (.pre-commit-config.yaml registering backlog-strict-yaml-gate)
#      registers `id: worth-verdict-rows-gate` and holds the leaf file; any other repo holds
#      an EXECUTABLE scripts/hooks/pre-commit.d/14-worth-verdict-rows.sh (the dispatcher runs
#      every executable check there);
#   4. the todo is not already filed: its basename is absent from HEAD's .planning/todos/
#      tree (recursive) — leaf 14 judges only ADDED items, so editing a todo filed before the
#      leaf existed is never advised.
#
# Cost: the fast path is a bash `case` on the raw payload — a payload not containing both
# `todos` and `pending` exits before jq, git or any fork. Past the path gate the heading test
# is a bash loop; git runs (rev-parse, ls-tree) only for a rowless pending todo.
#
# Output: dual-channel non-blocking advisory, the dhx-backlog-vocab-check.sh shape. Exit 0
# always (PostToolUse cannot block — HP-009).
#   - stderr ⚠ advisory — the human's terminal. HP-038: PostToolUse exit-0 stderr does NOT
#     reach Claude, so stderr alone could never get the row written.
#   - stdout JSON {hookSpecificOutput:{hookEventName:"PostToolUse",additionalContext}} —
#     reaches Claude as a <system-reminder> in the tool result (HP-039).
#
# Subagent propagation (HP-003): PostToolUse:Write|Edit fires for subagent writes too; no
# agent_id branch — a subagent's todo is refused by the same leaf. MultiEdit is dormant
# (HP-003) and listed for forward compatibility, as in the precedent hook.

set -uo pipefail

INPUT=$(cat)

# Fast path, no fork: both words appear in any payload naming a pending todo, whatever the
# JSON escaping of `/` (CC never escapes it, but `\/` is legal JSON and would defeat a
# literal `/.planning/todos/pending/` test).
case "$INPUT" in *todos*pending*) ;; *) exit 0 ;; esac

command -v jq >/dev/null 2>&1 || exit 0

# NUL-framed, byte-exact (the 2026-10-07 sibling-hook shape): exactly ONE envelope; a NUL in
# file_path REJECTS the parse (no advisory) — the non-guard policy.
IFS= read -r -d '' FILE_PATH < <(printf '%s' "$INPUT" | jq -n -j '
  [inputs] | if length != 1 then error("not one envelope") else .[0] end |
  (.tool_input.file_path // "" | tostring | if test("\u0000") then error("NUL in a field") else . end),
  "\u0000"' 2>/dev/null) || exit 0
[ -z "$FILE_PATH" ] && exit 0

case "$FILE_PATH" in
  */.planning/todos/pending/*/*) exit 0 ;;
  */.planning/todos/pending/*.md) ;;
  *) exit 0 ;;
esac

[ -f "$FILE_PATH" ] || exit 0

# 2. `## Worth` outside code fences, read from disk after the call (an Edit is judged on the
# file it left). Mirrors leaf 14: a fence opens on 3+ backticks or tildes indented <= 3 (a
# backtick opener's info string holds no backtick) and closes on the same character, at
# least as long, with nothing after it.
FENCE_RE='^ {0,3}(`{3,}|~{3,})(.*)$'
WORTH_RE='^##[[:space:]]+Worth[[:space:]]*$'
fence=""
while IFS= read -r line || [ -n "$line" ]; do
  line=${line%$'\r'}
  if [[ $line =~ $FENCE_RE ]]; then
    marker=${BASH_REMATCH[1]} rest=${BASH_REMATCH[2]}
    if [ -z "$fence" ]; then
      if ! [[ ${marker:0:1} == '`' && $rest == *'`'* ]]; then fence=$marker; continue; fi
    elif [[ ${marker:0:1} == "${fence:0:1}" && ${#marker} -ge ${#fence} && -z ${rest//[[:space:]]/} ]]; then
      fence=""; continue
    fi
  fi
  [ -n "$fence" ] && continue
  [[ $line =~ $WORTH_RE ]] && exit 0
done < "$FILE_PATH"

# 1. The repo the FILE lives in, and the file is at its top-level pending/ (leaf 14's
# item_root is repo-relative). Parent dir by expansion and the root through a sentinel:
# `$( )` strips a trailing newline from either.
DIR=${FILE_PATH%/*}
TOP=$(git -C "$DIR" rev-parse --show-toplevel 2>/dev/null && printf x) || exit 0
TOP=${TOP%x}; TOP=${TOP%$'\n'}
[ -n "$TOP" ] || exit 0
PDIR=$(cd -P -- "$DIR" 2>/dev/null && pwd -P && printf x) || exit 0
PDIR=${PDIR%x}; PDIR=${PDIR%$'\n'}
[ "$PDIR" = "$TOP/.planning/todos/pending" ] || exit 0

# 3. The repo runs leaf 14.
LEAF="$TOP/scripts/hooks/pre-commit.d/14-worth-verdict-rows.sh"
CFG="$TOP/.pre-commit-config.yaml"
cfg=""
[ -f "$CFG" ] && cfg=$(<"$CFG")
if [[ $cfg == *"id: backlog-strict-yaml-gate"* ]]; then
  [[ $cfg == *"id: worth-verdict-rows-gate"* ]] || exit 0
  [ -f "$LEAF" ] || exit 0
else
  [ -x "$LEAF" ] || exit 0
fi

# 4. Not already filed (leaf 14 judges ADDED items only). No HEAD → nothing is filed.
BASE=${FILE_PATH##*/}
while IFS= read -r -d '' q; do
  [ "${q##*/}" = "$BASE" ] && exit 0
done < <(git -C "$TOP" ls-tree -r -z --name-only HEAD -- .planning/todos/ 2>/dev/null)

REPO_NAME=${TOP##*/}
SLUG=${BASE%.md}
ADVISORY="⚠ worth-row: $BASE has no '## Worth' section"
ADVISORY+=$'\n'"  $REPO_NAME runs pre-commit leaf 14, which refuses committing it. Before committing, add a"
ADVISORY+=$'\n'"  '## Worth' section holding a \`\`\`worth fenced row, per § The row of"
ADVISORY+=$'\n'"  ~/repos/<skills-monorepo>/dhx-shared/references/worth-bar.md"
ADVISORY+=$'\n'"  Header 'W1 $SLUG as of $REPO_NAME@<short-sha>', then verdict, grounds, evidence,"
ADVISORY+=$'\n'"  checked, path and origin lines."
ADVISORY+=$'\n'"  The verdict needs REAL evidence, not a placeholder: at least one"
ADVISORY+=$'\n'"  'read <path>::<symbol> → <what it showed>' or 'measured \`<cmd>\` → <result>' line you"
ADVISORY+=$'\n'"  actually checked, about something other than this todo's own file; a zero result names"
ADVISORY+=$'\n'"  its 'control:' on the same line. Leaf 14 validates these evidence floors — do not bypass"
ADVISORY+=$'\n'"  it with --no-verify."

printf '%s\n' "$ADVISORY" >&2

jq -nc --arg msg "$ADVISORY" '{
  hookSpecificOutput: {
    hookEventName: "PostToolUse",
    additionalContext: $msg
  }
}'

exit 0
