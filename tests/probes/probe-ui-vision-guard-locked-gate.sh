#!/usr/bin/env bash
# probe-ui-vision-guard-locked-gate.sh
#
# Regression probe for dhx/dhx-ui-vision-guard.sh (PreToolUse Agent).
#
# Invariant: the zero-locked-rows exit guard is live — HAS_LOCKED is a
# single-line count (grep -c prints 0 on zero matches; its nonzero exit
# is deliberately unchecked, no `|| echo "0"` fallback). The pre-fix
# fallback double-emitted "0\n0", erroring the `-eq 0` test to false, so
# a DESIGN-VISION.md with ZERO locked hex rows scaffolded
# .claude/skills/z-gsdui/ anyway and emitted a broken advisory (asserted
# in [5]-[8]). A locked vision still scaffolds + injects the advisory;
# a missing vision file and non-UI agent types are silent no-ops.
#
# Backs: docs/decisions.md 2026-07-07 CL-H.ui-vision-guard locked-gate row
#        (brief .planning/backlog/2026-07-07-ui-vision-guard-grep-count-
#        double-emission.md; same `|| echo` class as CL-H.assessed-guard).
#
# Run: bash tests/probes/probe-ui-vision-guard-locked-gate.sh
#
# SAFE_FOR_LIVE: yes  (hook subshell with synthetic stdin, cwd'd into a
#                      per-scenario mktemp fixture tree carrying its own
#                      CLAUDE.md project-root marker; the hook's scaffold
#                      writes land under the fixture's .claude/skills/;
#                      no live repo, .planning/, or config writes.)

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$REPO/dhx/dhx-ui-vision-guard.sh"

if [[ ! -f "$HOOK" ]]; then
  echo "FAIL hook not found: $HOOK"
  exit 1
fi

TMP="$(mktemp -d)"
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

PASSED=0
FAILED=0

_assert() { # $1 label, $2 expected, $3 actual
  if [[ "$2" == "$3" ]]; then
    echo "OK   $1"
    PASSED=$((PASSED + 1))
  else
    echo "FAIL $1 (expected [$2], got [$3])"
    FAILED=$((FAILED + 1))
  fi
}

_json_agent() { # $1 subagent_type
  jq -n --arg t "$1" '{tool_name:"Agent",tool_input:{subagent_type:$t}}'
}

# Canonical z-gsdui stand-in: the sealed tier has no skills checkout, and the guard's scaffold
# must be the source's bytes rather than anything the hook carries itself.
CANON="$TMP/canon"
mkdir -p "$CANON/rules"
printf -- '---\ndescription: fixture\n---\nCANON-SKILL-TOKEN\n' > "$CANON/SKILL.md"
printf 'CANON-RULES-TOKEN\n' > "$CANON/rules/design-vision-authority.md"
export DHX_ZGSDUI_CANONICAL_DIR="$CANON"

# _fixture <name> → fresh project root with CLAUDE.md marker; prints path
_fixture() {
  local d="$TMP/$1"
  mkdir -p "$d/docs/design"
  touch "$d/CLAUDE.md"
  printf '%s' "$d"
}

# _run <fixture-dir> <json> → sets RC, OUT (stdout), ERR (stderr)
_run() {
  local d="$1" json="$2"
  ERR_FILE="$TMP/stderr"
  OUT=$(printf '%s' "$json" | (cd "$d" && bash "$HOOK") 2>"$ERR_FILE")
  RC=$?
  ERR=$(cat "$ERR_FILE")
}

UNLOCKED_VISION='# Design Vision

| Token | Value |
|-------|-------|
| primary | <!-- TBD --> |
| accent  | pending review |
'

LOCKED_ROW='| primary | #1A2B3C |'

# --- Scenario A: no DESIGN-VISION.md → silent no-op --------------------
FA=$(_fixture "a-no-vision")
[[ -n "$FA" && -d "$FA" ]] || { echo "FAIL fixture setup: _fixture did not create a directory for FA"; exit 1; }
_run "$FA" "$(_json_agent gsd-ui-researcher)"
_assert "[1] no vision: exit 0" "0" "$RC"
_assert "[2] no vision: no scaffold" "absent" \
  "$([[ -e "$FA/.claude/skills/z-gsdui" ]] && echo present || echo absent)"
_assert "[3] no vision: stdout empty" "" "$OUT"
_assert "[4] no vision: stderr empty" "" "$ERR"

# --- Scenario B: vision present, ZERO locked rows → exit clean, NO
#     scaffold (the pre-fix `|| echo "0"` regression) -------------------
FB=$(_fixture "b-unlocked")
[[ -n "$FB" && -d "$FB" ]] || { echo "FAIL fixture setup: _fixture did not create a directory for FB"; exit 1; }
printf '%s' "$UNLOCKED_VISION" > "$FB/docs/design/DESIGN-VISION.md"
_run "$FB" "$(_json_agent gsd-ui-researcher)"
_assert "[5] unlocked vision: exit 0" "0" "$RC"
_assert "[6] unlocked vision: no scaffold" "absent" \
  "$([[ -e "$FB/.claude/skills/z-gsdui" ]] && echo present || echo absent)"
_assert "[7] unlocked vision: stderr empty (no integer-expression noise)" "" "$ERR"
_assert "[8] unlocked vision: stdout empty (no advisory)" "" "$OUT"

# --- Scenario C: vision with a locked hex row → scaffold + advisory ----
FC=$(_fixture "c-locked")
[[ -n "$FC" && -d "$FC" ]] || { echo "FAIL fixture setup: _fixture did not create a directory for FC"; exit 1; }
printf '%s%s\n' "$UNLOCKED_VISION" "$LOCKED_ROW" > "$FC/docs/design/DESIGN-VISION.md"
_run "$FC" "$(_json_agent gsd-ui-checker)"
_assert "[9] locked vision: exit 0" "0" "$RC"
_assert "[10] locked vision: scaffold rules file created" "present" \
  "$([[ -f "$FC/.claude/skills/z-gsdui/rules/design-vision-authority.md" ]] && echo present || echo absent)"
CTX=$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null)
_assert "[11] locked vision: advisory is valid JSON carrying the count" "yes" \
  "$([[ "$CTX" == *"has 1 locked token value"* ]] && echo yes || echo no)"

# --- Scenario D: non-UI agent type gated out even with a locked vision -
FD=$(_fixture "d-other-agent")
[[ -n "$FD" && -d "$FD" ]] || { echo "FAIL fixture setup: _fixture did not create a directory for FD"; exit 1; }
printf '%s%s\n' "$UNLOCKED_VISION" "$LOCKED_ROW" > "$FD/docs/design/DESIGN-VISION.md"
_run "$FD" "$(_json_agent general-purpose)"
_assert "[12] non-UI agent: no scaffold, silent" "0//absent" \
  "$RC/$OUT/$([[ -e "$FD/.claude/skills/z-gsdui" ]] && echo present || echo absent)"

# --- Scenario E: scaffold is the canonical source's bytes -----------------
_assert "[13] scaffold rules file equals canonical" "same" \
  "$(cmp -s "$CANON/rules/design-vision-authority.md" "$FC/.claude/skills/z-gsdui/rules/design-vision-authority.md" && echo same || echo differs)"
_assert "[14] scaffold SKILL.md equals canonical" "same" \
  "$(cmp -s "$CANON/SKILL.md" "$FC/.claude/skills/z-gsdui/SKILL.md" && echo same || echo differs)"
_assert "[15] the hook carries no copy of the rules text" "0" \
  "$(grep -c 'Typography Override' "$HOOK")"
_assert "[16] advisory stops promising discovery" "no" \
  "$([[ "$CTX" == *"will discover"* ]] && echo yes || echo no)"
_assert "[17] advisory names the agent_skills condition" "yes" \
  "$([[ "$CTX" == *"agent_skills"* ]] && echo yes || echo no)"

# --- Scenario F: canonical unreachable -> nothing written, and it says so -
FF=$(_fixture "f-no-canon")
[[ -n "$FF" && -d "$FF" ]] || { echo "FAIL fixture setup: _fixture did not create a directory for FF"; exit 1; }
printf '%s%s\n' "$UNLOCKED_VISION" "$LOCKED_ROW" > "$FF/docs/design/DESIGN-VISION.md"
DHX_ZGSDUI_CANONICAL_DIR="$TMP/nowhere" _run "$FF" "$(_json_agent gsd-ui-researcher)"
_assert "[18] no canonical: exit 0" "0" "$RC"
_assert "[19] no canonical: no scaffold written" "absent" \
  "$([[ -e "$FF/.claude/skills/z-gsdui" ]] && echo present || echo absent)"
CTX_F=$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null)
_assert "[20] no canonical: advisory says it was not scaffolded" "yes" \
  "$([[ "$CTX_F" == *"NOT scaffolded"* ]] && echo yes || echo no)"

# --- Scenario G: an existing local copy is never touched ------------------
FG=$(_fixture "g-local-copy")
[[ -n "$FG" && -d "$FG" ]] || { echo "FAIL fixture setup: _fixture did not create a directory for FG"; exit 1; }
printf '%s%s\n' "$UNLOCKED_VISION" "$LOCKED_ROW" > "$FG/docs/design/DESIGN-VISION.md"
mkdir -p "$FG/.claude/skills/z-gsdui/rules"
printf 'LOCAL-RULES\n' > "$FG/.claude/skills/z-gsdui/rules/design-vision-authority.md"
printf 'LOCAL-SKILL\n' > "$FG/.claude/skills/z-gsdui/SKILL.md"
_run "$FG" "$(_json_agent gsd-ui-checker)"
_assert "[21] local rules copy left alone" "LOCAL-RULES" "$(cat "$FG/.claude/skills/z-gsdui/rules/design-vision-authority.md")"
_assert "[22] local SKILL.md left alone" "LOCAL-SKILL" "$(cat "$FG/.claude/skills/z-gsdui/SKILL.md")"

# --- Scenario H: a project SKILL.md without rules is not overwritten ------
FH=$(_fixture "h-skill-only")
[[ -n "$FH" && -d "$FH" ]] || { echo "FAIL fixture setup: _fixture did not create a directory for FH"; exit 1; }
printf '%s%s\n' "$UNLOCKED_VISION" "$LOCKED_ROW" > "$FH/docs/design/DESIGN-VISION.md"
mkdir -p "$FH/.claude/skills/z-gsdui"
printf 'LOCAL-SKILL\n' > "$FH/.claude/skills/z-gsdui/SKILL.md"
_run "$FH" "$(_json_agent gsd-ui-checker)"
_assert "[23] partial scaffold: rules filled in from canonical" "CANON-RULES-TOKEN" \
  "$(cat "$FH/.claude/skills/z-gsdui/rules/design-vision-authority.md" 2>/dev/null)"
_assert "[24] partial scaffold: existing SKILL.md kept" "LOCAL-SKILL" "$(cat "$FH/.claude/skills/z-gsdui/SKILL.md")"

echo "---"
echo "$PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]] || exit 1
exit 0
