#!/usr/bin/env bash
# dhx-bash-scope-guard.sh — PreToolUse hook (Bash matcher)
# Patterns: HP-003, HP-009, HP-061, HP-069, HP-088, HP-091
#
# Turns two classes of unattended-run permission PROMPTS into one-turn DENIES with
# the rewrite that clears them. A prompt in a bg orchestrator run blocks until a
# human answers; measured 2026-10-01 over six days of debug logs, 94 Bash waits,
# 30.4 h in one statforge run (cross-repo harness-internals §48-§50).
#
#   A (always on) — a recursive `rm` whose target trips CC's built-in
#     `dangerousRemoval` safety check (loop/positional variable, command
#     substitution), which prompts even under bypassPermissions and which no rule
#     can allow (HP-069); plus an unset-variable target, which CC lets through and
#     which really does remove `/<name>`.
#   B, C (opt-in per repo, `.claude/bash-scope-guard.json`) — recursive `rm`
#     outside scratch roots, and `git push` that lands non-allow-listed paths on
#     the protected branch. These replace `permissions.ask` rules, which a
#     command-rewriting hook silently escapes (§49) and which block for hours.
#
# Decision: `permissionDecision:"deny"` JSON on stdout, exit 0 (HP-061 — a hook
# deny short-circuits ahead of rules and safety checks). Silent otherwise.
# The analysis lives in the sibling dhx-bash-scope-guard.py; this wrapper only
# pre-filters so python3 starts on the few commands that can match. The analyzer
# hands those to the shared extractor (dhx/lib/shell-commands.js, one node spawn)
# so a command inside `$( )`, `bash -c` or `eval` is judged too. The pre-filter
# scans the whole string, so it already passes those.
# The whole-guard deadline counts from here (lib/guard_deadline.py; DEADLINE in the .py header).
[[ -n "${DHX_GUARD_SUPERVISED:-}" ]] || export DHX_GUARD_T0="$EPOCHREALTIME"
set -uo pipefail

# One byte past lib/guard_deadline.py's INPUT_BYTES and no further (SIZE LANE below); the sentinel keeps a
# trailing newline, whose loss would read a cut input as a whole one. A supervised run reads everything.
if [[ -n "${DHX_GUARD_SUPERVISED:-}" ]]; then INPUT=$(cat); else INPUT=$(head -c 524289; echo x); INPUT=${INPUT%x}; fi
[[ -z "$INPUT" ]] && exit 0

# SIZE LANE (brief 2026-10-15-extractor-step-budget, § Design A). Past lib/guard_deadline.py's INPUT_BYTES
# the analyzer starts at once, the unread rest stays on stdin, and its watched child does the one full read
# and all the parsing, in the window: the steps below
# spent the deadline's budget and lost the verdict from ~9 MB at load ~90 (2026-11-01). Bytes, not
# characters: `local LC_ALL=C` scopes the count.
_gd_size() { local LC_ALL=C; _gd_n=${#INPUT}; }
_gd_size
if [[ -z "${DHX_GUARD_SUPERVISED:-}" ]] && (( _gd_n >= 524288 )); then
  SELF=$(readlink -f "${BASH_SOURCE[0]}")
  ANALYZER="${SELF%.sh}.py"
  if [[ -f "$ANALYZER" ]] && command -v python3 >/dev/null 2>&1; then
    # The feeder holds no descriptor of the hook's but stdin, so a host that stays on stdin never holds the
    # verdict, and it is opened here, not in the command's redirection: there bash forks it from the process
    # that becomes python, which then waits for it as its own child.
    exec {_gd_in}< <(exec 2>/dev/null; printf '%s' "$INPUT"; exec cat)
    python3 -B "$ANALYZER" --bytes "$_gd_n" <&"$_gd_in" {_gd_in}<&-
    exit 0
  fi
fi

CMD=$(jq -r '.tool_input.command // ""' <<<"$INPUT" 2>/dev/null || echo "")
[[ -z "$CMD" ]] && exit 0

# Pre-filter: a recursive rm (any flag spelling) or a git push, anywhere. grep reads
# lines, so join backslash-newline continuations first (`rm \<newline> -rf`); joining
# one inside single quotes too only lets the analyzer see more, never less.
grep -Eq '(^|[^[:alnum:]_.-])rm([[:space:]]+[^;&|[:space:]]+)*[[:space:]]+(-[A-Za-z]*[rR][A-Za-z]*|--recursive)([[:space:]]|$)|(^|[^[:alnum:]_.-])git([[:space:]]+[^;&|[:space:]]+)*[[:space:]]+push([[:space:]]|$)' <<<"${CMD//$'\\\n'/}" || exit 0

SELF=$(readlink -f "${BASH_SOURCE[0]}")
ANALYZER="${SELF%.sh}.py"
[[ -f "$ANALYZER" ]] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

python3 -B "$ANALYZER" <<<"$INPUT"
exit 0
