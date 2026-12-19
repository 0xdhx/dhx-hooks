#!/usr/bin/env bash
# dhx-ui-vision-guard.sh — PreToolUse hook (Agent matcher)
# Patterns: HP-011
# Ensures z-gsdui project skill exists when GSD UI subagents spawn, and tells
# the parent what that does and does not guarantee (the additionalContext of
# PreToolUse:Agent reaches the parent, not the subagent).
#
# Scaffolding copies the canonical skill; it never carries its own text and
# never replaces a file that exists. If canonical cannot be read it writes
# nothing and says so: a stale private copy is how this hook used to drift.
# Reconciling an existing local copy with canonical is the operator's call.
#
# Delivery is not this hook's job. An agent receives the rules at start only
# where the project configures z-gsdui in .planning/config.json agent_skills
# (dhx-agent-skills-inject.sh). Unconfigured, it finds them only by chance:
# 24 of 77 UI-agent runs Read the rules file, measured 2026-11-05.
#
# Fires: PreToolUse on Agent tool
# Gate: subagent_type is gsd-ui-researcher or gsd-ui-checker
# Side effect: creates .claude/skills/z-gsdui/ if DESIGN-VISION.md has rows
# Decision: docs/decisions.md 2026-11-05 companion-rules row.

INPUT=$(cat)

if ! command -v jq >/dev/null 2>&1; then exit 0; fi

AGENT_TYPE=$(echo "$INPUT" | jq -r '.tool_input.subagent_type // empty')

# Gate: only GSD UI subagents
case "$AGENT_TYPE" in
  gsd-ui-researcher|gsd-ui-checker) ;;
  *) exit 0 ;;
esac

# Find project root — walk up from cwd looking for CLAUDE.md or .git
PROJECT_ROOT=""
DIR="$(pwd)"
while [ "$DIR" != "/" ]; do
  if [ -f "$DIR/CLAUDE.md" ] || [ -d "$DIR/.git" ]; then
    PROJECT_ROOT="$DIR"
    break
  fi
  DIR="$(dirname "$DIR")"
done

[ -z "$PROJECT_ROOT" ] && exit 0

# Check if DESIGN-VISION.md exists (standard locations)
VISION_FILE=""
for candidate in "$PROJECT_ROOT/docs/design/DESIGN-VISION.md" \
                 "$PROJECT_ROOT/docs/DESIGN-VISION.md" \
                 "$PROJECT_ROOT/DESIGN-VISION.md"; do
  if [ -f "$candidate" ]; then
    VISION_FILE="$candidate"
    break
  fi
done

# No DESIGN-VISION.md — nothing to enforce
[ -z "$VISION_FILE" ] && exit 0

# Check if DESIGN-VISION.md has locked values (filled table rows, not just comments)
# A locked value is a table row with a pipe-delimited hex code.
# grep -c prints the count even on zero matches; its nonzero exit is
# deliberately unchecked — the `|| echo "0"` it replaces double-emitted
# "0\n0" on zero-match files, erroring the -eq test to false, so an
# unlocked DESIGN-VISION.md scaffolded z-gsdui anyway.
HAS_LOCKED=$(grep -cP '^\|[^|]+\|[^|]*#[0-9a-fA-F]{3,8}' "$VISION_FILE" 2>/dev/null)
[ "$HAS_LOCKED" -eq 0 ] && exit 0

# Side effect: create z-gsdui if it doesn't exist, from canonical only.
ZGSDUI_DIR="$PROJECT_ROOT/.claude/skills/z-gsdui"
RULES_FILE="$ZGSDUI_DIR/rules/design-vision-authority.md"
CANON_DIR="${DHX_ZGSDUI_CANONICAL_DIR:-$HOME/repos/<skills-monorepo>/dhx/z-gsdui}"
SCAFFOLD_STATE="The z-gsdui project skill is in place."
if [ ! -f "$RULES_FILE" ]; then
  if [ -r "$CANON_DIR/SKILL.md" ] && [ -r "$CANON_DIR/rules/design-vision-authority.md" ] \
    && mkdir -p "$ZGSDUI_DIR/rules" \
    && { [ -e "$ZGSDUI_DIR/SKILL.md" ] || cp "$CANON_DIR/SKILL.md" "$ZGSDUI_DIR/SKILL.md"; } \
    && cp "$CANON_DIR/rules/design-vision-authority.md" "$RULES_FILE.tmp.$$" \
    && mv "$RULES_FILE.tmp.$$" "$RULES_FILE"; then
    :
  else
    rm -f "$RULES_FILE.tmp.$$" 2>/dev/null
    SCAFFOLD_STATE="The z-gsdui project skill was NOT scaffolded: the canonical copy at $CANON_DIR could not be read or copied."
  fi
fi

# Inject advisory context for the parent orchestrator
jq -n --arg c "DESIGN VISION ACTIVE: DESIGN-VISION.md has ${HAS_LOCKED} locked token value(s). ${SCAFFOLD_STATE} The ${AGENT_TYPE} subagent receives the design-vision-authority rules at start only if this project configures z-gsdui under agent_skills in .planning/config.json; otherwise it may never open them. If constructing the agent prompt, add DESIGN-VISION.md and .claude/skills/z-gsdui/rules/design-vision-authority.md to the files_to_read list." \
  '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$c}}'

exit 0
