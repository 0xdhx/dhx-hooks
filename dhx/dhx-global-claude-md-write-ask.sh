#!/usr/bin/env bash
# dhx-global-claude-md-write-ask.sh — PreToolUse hook (Bash matcher)
# Patterns: HP-003, HP-009, HP-049, HP-061
#
# Ask-gates Bash-side WRITES to the global instructions: the canonical
# ~/repos/dotfiles/claude/CLAUDE.md and every file its @-imports reach (today
# ~/repos/dotfiles/agents/AGENTS.md, which holds the rules since dotfiles 92abf1c).
# The set is derived at run time by the .py (2026-10-13); the file name is historical.
# Companion to the `permissions.ask` rules (hooks `29aacddb`, AGENTS.md 2026-10-13):
#
#   Edit(~/repos/dotfiles/claude/CLAUDE.md)   ← canonical (dotfiles repo)
#   Edit(~/.claude/CLAUDE.md)                 ← symlink to canonical
#   Edit(~/.ccs/instances/*/CLAUDE.md)        ← symlinks to canonical (CCS)
#   Edit(~/repos/dotfiles/agents/AGENTS.md)   ← @-imported by canonical
#   Edit(~/.codex/AGENTS.md)                  ← symlink to it (dotfiles install.sh)
#
# The .py's --audit, run by the session-start dispatcher, derives the extra names this
# file's pre-filter admits (a link like ~/.gemini/GEMINI.md into the set) and names a
# closure file or link those Edit rules miss, which cannot be derived.
#
# WHY A HOOK ON TOP OF THE RULES. `Edit(path)` rules are consulted for the
# Edit/Write tools and for `>` redirect targets only (code.claude.com/docs/
# en/permissions § "Bash rule limits"), and only the allow/deny lists at
# that — `sed -i`, `tee`, `cp`, a heredoc via `cat > file`, `git checkout --
# file` are invisible to an ask rule. Under `bypassPermissions` the harness
# tells agents to PREFER sed/heredocs over Edit, so the rules gate the door
# agents are told not to use. This hook watches the other door.
#
# DECISION SHAPE: `permissionDecision:"ask"` (HP-049), exit 0. Precedence
# (HP-061, re-read on 2.1.276): a hook `ask` is combined with the rule
# engine — a rule deny still denies; otherwise the ask reaches `canUseTool`
# untouched (`_0e` rewrites it only for tools with an onBlock policy, which
# Bash has none) — i.e. the operator's permission prompt, the same terminus
# a settings ask rule ends in, which prompts even under bypassPermissions
# (docs § "Actions no mode auto-approves"; measured live 2026-09-19). In a
# headless `-p` run `canUseTool` hardens the ask into a deny.
#
# NET (what decides which commands the tooth applies to) — reworked 2026-10-01:
#   This wrapper only pre-filters on the text `CLAUDE.md|AGENTS.md|<derived names>`; the decision is made
#   per simple command by the sibling dhx-global-claude-md-write-ask.py (shared
#   lexer dhx_shlex.py): a write verb counts only when the global file is ITS
#   operand (or the write-redirect target), not when verb and path merely share
#   the command text — that whole-text match produced 8 of 9 asks in a 7-day
#   replay of 619 real commands, all false. A global file is anything that
#   resolves into the set (so ~/.claude/CLAUDE.md, every ~/.ccs/instances/*/CLAUDE.md,
#   $CLAUDE_CONFIG_DIR/CLAUDE.md, ~/.codex/AGENTS.md), with `cd` and same-command
#   variables followed. A PROJECT CLAUDE.md or AGENTS.md is not in it. Verb rules are listed in the .py header.
#   Reads stay silent: cat/head/tail/grep/sed -n/diff/git diff|log|show, an
#   interpreter that only reads it, a heredoc body that only mentions it.
#
# KNOWN HOLE (structural, not fixable at this layer): a path bound in an
# EARLIER Bash call and written via a variable in a later one carries no
# literal path in the later command. Same-command `f=…; sed -i … "$f"`
# IS caught (the literal is in the text).
#
# Silent on the happy path (exit 0, no stdout). Bad/absent stdin → exit 0.
set -uo pipefail

INPUT=$(cat)
[[ -z "$INPUT" ]] && exit 0

TOOL=$(jq -r '.tool_name // ""' <<<"$INPUT" 2>/dev/null || echo "")
# Manifest matcher is "Bash", but fail open on anything else regardless.
[[ -n "$TOOL" && "$TOOL" != "Bash" ]] && exit 0

CMD=$(jq -r '.tool_input.command // ""' <<<"$INPUT" 2>/dev/null || echo "")
[[ -z "$CMD" ]] && exit 0

# Cheap pre-filter: nothing to gate unless a global-instructions basename is even
# mentioned — the static two (PREFILTER_NAMES in the .py) plus the names --audit derived
# into the list below at session start. A name failing the charset is skipped.
PF=(-e CLAUDE.md -e AGENTS.md)
NAMES_FILE="$HOME/.cache/dhx/hooks/global-instructions-names"
if [[ -f "$NAMES_FILE" && -r "$NAMES_FILE" ]]; then
  while IFS= read -r n; do
    [[ "$n" =~ ^[A-Za-z0-9._+-]+$ ]] && PF+=(-e "$n")
  done < "$NAMES_FILE"
fi
grep -qF "${PF[@]}" <<<"$CMD" || exit 0

SELF=$(readlink -f "${BASH_SOURCE[0]}")
ANALYZER="${SELF%.sh}.py"
[[ -f "$ANALYZER" ]] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0
[[ "$(python3 -B "$ANALYZER" <<<"$INPUT" 2>/dev/null)" == "ask" ]] || exit 0

# ── ask ───────────────────────────────────────────────────────────────────
REASON='This command writes to the GLOBAL instructions (~/repos/dotfiles/claude/CLAUDE.md or a file it @-imports, such as ~/repos/dotfiles/agents/AGENTS.md, via one of their spellings). Writes there are ask-gated — the operator approves each one. If approved, proceed; otherwise leave the file alone. Prefer the Edit tool on the canonical path so the diff is visible in the prompt.'
jq -cn --arg r "$REASON" '{
  hookSpecificOutput: {
    hookEventName: "PreToolUse",
    permissionDecision: "ask",
    permissionDecisionReason: $r
  }
}'
exit 0
