#!/usr/bin/env bash
# probe-git-destructive-guard.sh
#
# Regression probe for dhx/dhx-git-destructive-guard.sh (PreToolUse:Bash).
# SUITE_TIMEOUT: 90  (372 cells, 64 added 2026-10-11 for git aliases (13.6 s standalone at load 8); 39 before that at ~0.07 s each; each spawning the real hook plus git/rev-parse: 17.8 s alone at
#   load average 33 on 2026-10-10 (BASE 7bcf703a, 242 cells: 15.3 s); it passed one commit-tier run
#   and hit the 30 s default in the next at load 43 — 90 leaves ~3x the loaded standalone time)
#
# Invariant: blocks (exit 2) git push invocations that the existing
# `Bash(git push --force *)` / `Bash(git push -f *)` deny strings cannot
# catch — namely the two syntactic bypasses verified to slip the live CC
# 2.1.150 matcher in
# `cross-repo/reports/done/2026-05-25-git-force-push-deny-rule-bypass-vectors.md`:
#
#   1. Refspec with leading `+` — `git push <remote> +<ref>` and
#      `git push <remote> <src>:+<dst>`. Force-ness lives in the refspec
#      argument, not a flag.
#   2. Leading-token redirection — `git -C <path> push --force`,
#      `git --git-dir=<path> push --force`, `git -c <k>=<v> push --force`.
#      The leading token is no longer `git push`, so the prefix-glob deny
#      never matches.
#
# Also covers the bundled short-flag cluster `-fu` / `-uf` and chained
# segments (force-push as 2nd command in `cd x && git push --force`).
#
# Explicitly ALLOWS the GIT-SAFE-07 safe variants `--force-with-lease`
# (with or without `=ref`) and `--force-if-includes`; ordinary `git push`;
# `git fetch <remote> +ref` (fetch `+` is normal); `git pull --force`
# (does not force-push to remote — out of scope); reads (`git log`,
# `git status`); and non-git commands.
#
# Backs: docs/decisions.md 2026-05-25 dhx-git-destructive-guard row (NEW)
#         + HP-037 (the why-this-scope anchor: bare `--force`/`-f` are
#         already caught by the existing deny strings, so this hook
#         exists ONLY for the syntactic bypasses deny-strings structurally
#         cannot see).
# Companion: probe-worktree-bash-guard.sh (orthogonal Bash guard;
#         worktree-leak detection vs git-destructive ops — kept in
#         separate hooks per the same-trip wire-or-retire decision).
#
# Run: bash tests/probes/probe-git-destructive-guard.sh
#
# SAFE_FOR_LIVE: yes   (hook subshell test with synthetic stdin; no real
#                       git invocations — force-push command strings are
#                       blocked by the hook before any shell execution.)

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
# DHX_GIT_GUARD_HOOK: drive a candidate build (must sit beside a lib/ with shell-commands.js,
# or set DHX_SHELL_COMMANDS_CLI).
HOOK="${DHX_GIT_GUARD_HOOK:-$REPO/dhx/dhx-git-destructive-guard.sh}"

if [[ ! -x "$HOOK" ]]; then
  echo "FAIL hook not found or not executable: $HOOK"
  exit 1
fi

PASSED=0
FAILED=0

# Run hook and capture rc + stdout/stderr merged
_run() {
  local cwd="$1" cmd="$2"
  local input
  input=$(jq -cn --arg c "$cwd" --arg x "$cmd" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$(echo "$input" | bash "$HOOK" 2>&1)
  RC=$?
}

# Same as _run but adds an agent_id (simulates HP-003 v2 subagent propagation)
_run_subagent() {
  local cwd="$1" cmd="$2"
  local input
  input=$(jq -cn --arg c "$cwd" --arg x "$cmd" \
    '{cwd:$c,tool_input:{command:$x},agent_id:"agent-test-123",agent_type:"general-purpose"}')
  OUT=$(echo "$input" | bash "$HOOK" 2>&1)
  RC=$?
}

_assert_block() {
  local name="$1"
  if [[ "$RC" == "2" ]] && [[ "$OUT" == *"BLOCKED"* ]]; then
    echo "OK   $name"; PASSED=$((PASSED + 1))
  else
    echo "FAIL $name — expected exit 2 + BLOCKED, got rc=$RC"
    echo "     output: $OUT"
    FAILED=$((FAILED + 1))
  fi
}

_assert_allow() {
  local name="$1"
  if [[ "$RC" == "0" ]] && [[ -z "$OUT" ]]; then
    echo "OK   $name"; PASSED=$((PASSED + 1))
  else
    echo "FAIL $name — expected exit 0 + silent, got rc=$RC"
    echo "     output: $OUT"
    FAILED=$((FAILED + 1))
  fi
}

CWD="/tmp"

# ── Vector #1: refspec with leading `+` — MUST BLOCK ─────────────────────
_run "$CWD" "git push origin +main"
_assert_block "1: +ref at start of refspec (git push origin +main)"

_run "$CWD" "git push origin +HEAD:main"
_assert_block "2: +HEAD shorthand (git push origin +HEAD:main)"

_run "$CWD" "git push origin main:+refs/heads/x"
_assert_block "3: + after : in src:dst pair"

_run "$CWD" "git push origin +refs/heads/main:refs/heads/main"
_assert_block "4: +refs/heads/... long-form"

# ── Vector #2: leading-token redirection — MUST BLOCK ────────────────────
_run "$CWD" "git -C /tmp push --force"
_assert_block "5: -C path redirection with --force"

_run "$CWD" "git -C /tmp push -f origin main"
_assert_block "6: -C path redirection with -f"

_run "$CWD" "git --git-dir=/tmp/.git push --force"
_assert_block "7: --git-dir= redirection"

_run "$CWD" "git --git-dir /tmp/.git push --force"
_assert_block "8: --git-dir (space) redirection"

_run "$CWD" "git --work-tree=/tmp --git-dir=/tmp/.git push --force"
_assert_block "9: --work-tree + --git-dir combo"

_run "$CWD" "git -c http.proxy=foo push --force"
_assert_block "10: -c k=v (space form)"

_run "$CWD" "git -chttp.proxy=foo push --force"
_assert_block "11: -c<k=v> bundled form"

_run "$CWD" "git --no-pager push --force"
_assert_block "12: --no-pager (no-arg global) + --force"

_run "$CWD" "git -p push --force"
_assert_block "13: -p (paginate) + --force"

# ── Bundled short-flag cluster — MUST BLOCK ──────────────────────────────
_run "$CWD" "git push -fu origin main"
_assert_block "14: -fu bundled short cluster (force + set-upstream)"

_run "$CWD" "git push -uf origin main"
_assert_block "15: -uf bundled short cluster (set-upstream + force)"

# ── Bare forms — MUST BLOCK (defense-in-depth; deny rules also catch) ────
_run "$CWD" "git push --force"
_assert_block "16: bare --force (defense-in-depth)"

_run "$CWD" "git push -f origin main"
_assert_block "17: bare -f (defense-in-depth)"

# ── Chained segments — MUST BLOCK (force-push as 2nd segment) ────────────
_run "$CWD" "cd /tmp && git push --force"
_assert_block "18: && chained (force-push as 2nd segment)"

_run "$CWD" "echo hi; git push origin +main"
_assert_block "19: ; chained with +ref"

_run "$CWD" "false || git push origin +main"
_assert_block "20: || chained with +ref"

_run "$CWD" "git status | tee /tmp/x; git push --force"
_assert_block "21: pipe + ; chained (force-push in final segment)"

# ── Safe variants — MUST ALLOW (silent) ──────────────────────────────────
_run "$CWD" "git push --force-with-lease"
_assert_allow "22: --force-with-lease (GIT-SAFE-07 safe variant)"

_run "$CWD" "git push --force-with-lease=refs/heads/main"
_assert_allow "23: --force-with-lease=ref (with explicit ref)"

_run "$CWD" "git push origin main --force-with-lease"
_assert_allow "24: --force-with-lease at end of arg list"

_run "$CWD" "git push --force-if-includes"
_assert_allow "25: --force-if-includes (GIT-SAFE-07 safe variant)"

_run "$CWD" "git push --force-with-lease --force-if-includes origin main"
_assert_allow "26: combined safe variants"

_run "$CWD" "git -C /tmp push --force-with-lease"
_assert_allow "27: -C redirection + --force-with-lease (no force flag)"

# ── Normal pushes — MUST ALLOW ───────────────────────────────────────────
_run "$CWD" "git push origin main"
_assert_allow "28: ordinary git push origin main"

_run "$CWD" "git push"
_assert_allow "29: git push (no args)"

_run "$CWD" "git push origin HEAD:main"
_assert_allow "30: git push src:dst without +"

_run "$CWD" "git push --set-upstream origin feature"
_assert_allow "31: --set-upstream (long form, no f)"

_run "$CWD" "git push -u origin feature"
_assert_allow "32: -u (set-upstream short, no f)"

# ── Out-of-scope: fetch `+` is normal/safe ───────────────────────────────
_run "$CWD" "git fetch origin +refs/heads/main:refs/heads/upstream"
_assert_allow "33: git fetch +refspec (fetch, not push)"

_run "$CWD" "git fetch origin +main"
_assert_allow "34: git fetch +main (fetch, not push)"

# ── Out-of-scope: pull --force does not force-push to remote ─────────────
_run "$CWD" "git pull --force"
_assert_allow "35: git pull --force (no remote force-push)"

_run "$CWD" "git pull -f origin main"
_assert_allow "36: git pull -f (no remote force-push)"

# ── Reads / other subcommands — MUST ALLOW ───────────────────────────────
_run "$CWD" "git log --oneline"
_assert_allow "37: git log"

_run "$CWD" "git status"
_assert_allow "38: git status"

_run "$CWD" "git diff HEAD~1"
_assert_allow "39: git diff"

_run "$CWD" "git -C /tmp log"
_assert_allow "40: git -C log (read with redirection)"

# ── Non-git commands — MUST ALLOW ────────────────────────────────────────
_run "$CWD" "ls /tmp"
_assert_allow "41: ls (non-git)"

_run "$CWD" "echo 'git push --force'"
_assert_allow "42: echo with literal force-push string (no real invocation)"

_run "$CWD" "grep -r 'git push --force' ."
_assert_allow "43: grep searching for force-push (no real invocation)"

# ── Subagent context (HP-003 v2): same uniform enforcement ───────────────
_run_subagent "$CWD" "git push origin +main"
_assert_block "44: subagent +ref still blocked (HP-003 v2 propagation)"

_run_subagent "$CWD" "git -C /tmp push --force"
_assert_block "45: subagent -C redirection still blocked"

_run_subagent "$CWD" "git push --force-with-lease"
_assert_allow "46: subagent --force-with-lease still allowed"

# ── Malformed / edge cases — silent (never crash) ────────────────────────
OUT=$(echo "not json" | bash "$HOOK" 2>&1); RC=$?
_assert_allow "47: malformed JSON — silent 0"

OUT=$(echo '{}' | bash "$HOOK" 2>&1); RC=$?
_assert_allow "48: empty object — silent 0"

OUT=$(echo '{"tool_input":{}}' | bash "$HOOK" 2>&1); RC=$?
_assert_allow "49: missing command field — silent 0"

OUT=$(echo "{\"tool_input\":{\"command\":\"\"}}" | bash "$HOOK" 2>&1); RC=$?
_assert_allow "50: empty command — silent 0"

# Tool name not Bash? (defensive — hook is matcher-gated, but should still no-op)
OUT=$(echo "{\"tool_input\":{\"command\":\"git push --force\"}}" | bash "$HOOK" 2>&1); RC=$?
_assert_block "51: command without cwd still parsed (tool_name irrelevant — matcher gates)"

# ── Edge: avoid substring false-positive on --force-with-lease ────────────
# --force-with-lease has --force as a string prefix; whole-token match must
# not catch it.
_run "$CWD" "git push --force-with-lease origin main"
_assert_allow "52: --force-with-lease first arg (substring trap)"

_run "$CWD" "git push origin main --force-with-lease=refs/heads/main"
_assert_allow "53: --force-with-lease=ref after refspec (substring trap)"

# ── Edge: + in commit message / quoted arg should NOT trigger ────────────
# Since 2026-10-07 the hook reads the shared shell tokenizer's words, so a quoted
# message is one word and never a refspec (see the TOKENIZER section below).
_run "$CWD" "git commit -m '+fixup'"
_assert_allow "54: git commit -m (not push subcommand)"

# ═══════════════════════════════════════════════════════════════════════════
# ADD ARM (2026-07-09) — whole-index sweep on a DECLARED shared primary
# ═══════════════════════════════════════════════════════════════════════════
# These are the FIRST assertions in this probe to exercise `is_primary()`. The
# clean/checkout/switch arms have shipped since 2026-05-25 with zero coverage of
# that predicate; the fixtures below finally give it some, as a side effect of
# covering the add arm.
#
# THE COUNTER CASE IS THE POINT. `is_primary()` returns 0 for ANY primary — solo
# repos included (verified 2026-07-09). Gating the add arm on it alone would refuse
# `git add -A` in all 16 non-shared repos, reproducing the very over-block that
# rules out a `Bash(git add -A*)` deny string. Case 58 (undeclared primary → ALLOW)
# is the regression guard for that. If it ever flips to BLOCK, the arm has silently
# become a fleet-wide deny.
#
# Fixtures are throwaway `git init` trees under mktemp. The hook only ever runs
# `git rev-parse` (read-only) against them; nothing touches the real repo, so the
# SAFE_FOR_LIVE: yes claim above still holds.

_D=$(mktemp -d)
[[ -n "$_D" && -d "$_D" ]] || { echo "FAIL fixture setup: mktemp -d failed (TMPDIR='${TMPDIR-}') — the shared/solo/lane fixtures below cannot be built"; exit 1; }
trap 'rm -rf "$_D"' EXIT

_mkrepo() {  # _mkrepo <dir> <config-json>
  git init -q -b main "$1" 2>/dev/null
  git -C "$1" -c user.email=p@p -c user.name=p commit -q --allow-empty -m init 2>/dev/null
  mkdir -p "$1/.planning"
  printf '%s\n' "$2" > "$1/.planning/config.json"
}

_mkrepo "$_D/shared" '{"shared_primary": true}'
_mkrepo "$_D/solo"   '{}'
_mkrepo "$_D/legacy" '{"primary_must_stay_on_main": true}'
git -C "$_D/shared" worktree add -q "$_D/lane" -b lane 2>/dev/null
mkdir -p "$_D/norepo"
for _r in shared solo legacy lane; do
  [[ "$(git -C "$_D/$_r" rev-parse --show-toplevel 2>/dev/null)" == "$(cd "$_D/$_r" 2>/dev/null && pwd -P)" ]] \
    || { echo "FAIL fixture setup: $_D/$_r did not build as its own git tree — the shared-primary arms would not test what they name"; exit 1; }
done

# Run the hook with its process cwd inside <dir> — the only way to test a BARE
# `git add -A` (no cd/-C redirection), which is the common accident shape.
_run_in() {
  local cwd="$1" cmd="$2"
  local input
  input=$(jq -cn --arg c "$cwd" --arg x "$cmd" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$(cd "$cwd" && echo "$input" | bash "$HOOK" 2>&1)
  RC=$?
}

# _run_in_home <home> <cwd> <cmd> — as _run_in, with HOME="<home>" in the hook's env
# (exported on the hook process itself, never through a function-call prefix).
_run_in_home() {
  local home="$1" cwd="$2" cmd="$3"
  local input
  input=$(jq -cn --arg c "$cwd" --arg x "$cmd" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$(cd "$cwd" && echo "$input" | HOME="$home" bash "$HOOK" 2>&1)
  RC=$?
}

# ── MOTIVATING: the sweep must be refused on a declared shared primary ───────
_run_in "$_D/shared" "git add -A"
_assert_block "55: bare 'add -A' in a declared shared primary"

_run "$CWD" "cd $_D/shared && git add -A"
_assert_block "56: cd-redirected 'add -A' (bypass #1 — no deny string can see this)"

_run "$CWD" "git -C $_D/shared add -A"
_assert_block "57: -C-redirected 'add -A' (bypass #2 — leading-token redirection)"

_run_in "$_D/shared" "git add --all"
_assert_block "58: '--all' long form"

_run_in "$_D/shared" "git add --no-ignore-removal"
_assert_block "59: '--no-ignore-removal' (third git synonym for -A)"

_run_in "$_D/shared" "git add -Av"
_assert_block "60: single-dash cluster '-Av' containing A"

_run_in "$_D/legacy" "git add -A"
_assert_block "61: legacy 'primary_must_stay_on_main' key (binder parity)"

_run "$CWD" "cd $_D/lane && git -C $_D/shared add -A"
_assert_block "62: from a lane, redirected AT the shared primary (composed -C)"

_run_subagent "$CWD" "cd $_D/shared && git add -A"
_assert_block "63: subagent Bash call hits the add arm too (HP-003 v2)"

# ── COUNTER: everything else must stay allowed ───────────────────────────────
_run_in "$_D/lane" "git add -A"
_assert_allow "64: 'add -A' inside a worktree lane (own index — safe, common)"

_run_in "$_D/solo" "git add -A"
_assert_allow "65: 'add -A' in an UNDECLARED primary (the over-block guard — see header)"

_run_in "$_D/shared" "git add -A --dry-run"
_assert_allow "66: ALLOW-FIRST '--dry-run' stages nothing"

_run_in "$_D/shared" "git add -nA"
_assert_allow "67: ALLOW-FIRST dry-run inside a cluster ('-nA')"

_run_in "$_D/shared" "git add -- -A"
_assert_allow "68: '-- -A' is a pathspec named -A, not a flag"

_run_in "$_D/shared" "git add -- src/foo.ts docs/bar.md"
_assert_allow "69: scoped 'add -- <paths>' — the sanctioned form"

_run_in "$_D/shared" "git add -N newfile.txt"
_assert_allow "70: '-N' intent-to-add is not '-A' (case-sensitive cluster match)"

_run_in "$_D/shared" "git add -A --ignore-removal"
_assert_allow "71: '--ignore-removal' negates an earlier -A (git last-wins)"

_run_in "$_D/norepo" "git add -A"
_assert_allow "72: not a repo — fail-open, nothing to corrupt"

_run_in "$_D/shared" "git worktree add ../x -b y"
_assert_allow "73: 'worktree add' subcommand is 'worktree', never 'add'"

# ═══════════════════════════════════════════════════════════════════════════
# COMMIT ARM (2026-07-23) — dir-pathspec sweep WARN on a declared shared primary
# ═══════════════════════════════════════════════════════════════════════════
# WARN, not deny (v1): rc=0 + hookSpecificOutput.additionalContext on stdout
# (HP-046 — plain stdout on exit 0 is suppressed for PreToolUse:Bash). The deny
# for this shape lives in git-safe.sh @1.7 (git_safe_commit refuses dir
# pathspecs); this arm is the raw-git backstop. Same predicate pair as the add
# arm — cases 78/79 are the over-warn regression guards (solo repo / lane).

_assert_warn() {
  local name="$1"
  if [[ "$RC" == "0" ]] && [[ "$OUT" == *additionalContext* && "$OUT" == *WARN* ]]; then
    echo "OK   $name"; PASSED=$((PASSED + 1))
  else
    echo "FAIL $name — expected rc=0 + additionalContext WARN, got rc=$RC"
    echo "     output: $OUT"
    FAILED=$((FAILED + 1))
  fi
}

mkdir -p "$_D/shared/pkg" "$_D/solo/pkg" "$_D/lane/pkg"
echo x > "$_D/shared/pkg/f.txt"
echo x > "$_D/solo/pkg/f.txt"
echo x > "$_D/lane/pkg/f.txt"
ln -s pkg "$_D/shared/pkglink"
# Check 82 ("symlink-to-dir pathspec — silent") would otherwise pass as check 80's
# nonexistent-pathspec case when the link did not build (2026-09-25 fixture-setup sweep).
[[ -L "$_D/shared/pkglink" && -d "$_D/shared/pkglink" && -f "$_D/shared/pkg/f.txt" ]] \
  || { echo "FAIL fixture setup: $_D/shared/pkglink -> pkg did not build — check 82 would pass as a nonexistent pathspec"; exit 1; }

_run_in "$_D/shared" "git commit -m msg -- pkg"
_assert_warn "74: bare 'commit -- <dir>' on a declared shared primary WARNS"

_run "$CWD" "cd $_D/shared && git commit -m msg -- pkg"
_assert_warn "75: cd-redirected 'commit -- <dir>' WARNS (RUNNING_CWD resolution)"

_run "$CWD" "git -C $_D/shared commit -m msg -- pkg"
_assert_warn "76: -C-redirected 'commit -- <dir>' WARNS (global-prefix replay)"

_run_in "$_D/shared" "git commit -m msg -- pkg/f.txt other.txt"
_assert_allow "77: file pathspecs stay SILENT (the sanctioned form)"

_run_in "$_D/solo" "git commit -m msg -- pkg"
_assert_allow "78: dir pathspec in an UNDECLARED primary — silent (over-warn guard)"

_run_in "$_D/lane" "git commit -m msg -- pkg"
_assert_allow "79: dir pathspec in a worktree lane (own index) — silent"

_run_in "$_D/shared" "git commit -m msg -- nonexistent"
_assert_allow "80: nonexistent pathspec — silent (deleted-path commits stay legal)"

_run_in "$_D/shared" "git commit -m msg"
_assert_allow "81: no '--' pathspec — silent"

_run_in "$_D/shared" "git commit -m msg -- pkglink"
_assert_allow "82: symlink-to-dir pathspec — silent (single index entry, no sweep)"

# ── Adversarial-review follow-ups (2026-07-23, fresh-context reviewer) ───────
# 83-85: form (2) — a POSITIONAL dir pathspec with no `--` at all. Confirmed to
# commit the directory exactly like form (1), so silence here was a real hole.
# 86-89: the message-argument class — a `--` INSIDE a quoted -m value must not
# be read as the separator (it fabricated a pathspec absent from the command).
# Both classes were silent/wrong before the _skip_arg walk; see cases 83 and 86
# replayed against the pre-fix arm in the non-vacuity block below.

_run_in "$_D/shared" "git commit -m msg pkg"
_assert_warn "83: POSITIONAL dir pathspec, no '--' separator (form 2)"

_run_in "$_D/shared" "git commit -m \"a quoted msg\" pkg"
_assert_warn "84: positional dir after a QUOTED message argument"

_run_in "$_D/shared" "git commit --author=\"A U\" pkg"
_assert_warn "85: positional dir after an =-form arg-taking flag"

_run_in "$_D/shared" "git commit -m \"drop the -- pkg sweep note\""
_assert_allow "86: '--' inside a quoted message is NOT a separator (no fabricated spec)"

_run_in "$_D/shared" "git commit -m \"touch -- pkg here\" -- pkg/f.txt"
_assert_allow "87: message contains '-- pkg' but the REAL pathspec is a file"

_run_in "$_D/shared" "git commit -C HEAD"
_assert_allow "88: 'commit -C HEAD' reuse-message — arg consumed, not a pathspec"

_run_in "$_D/shared" "git commit --amend --no-edit"
_assert_allow "89: flag-only amend — silent"

_run_in "$_D/solo" "git commit -m msg pkg"
_assert_allow "90: positional dir in an UNDECLARED primary — silent (over-warn guard)"

# ═══════════════════════════════════════════════════════════════════════════
# TOKENIZER (2026-10-07) — segments come from dhx/lib/shell-commands.js, not sed
# ═══════════════════════════════════════════════════════════════════════════
# Backs .planning/backlog/shipped/2026-09-25-git-destructive-guard-splitter-is-quote-
# and-heredoc-unaware.md: data no longer denies, wrapped invocations do, and the
# deliberate fail-closed block on a redirected `reset --hard` keeps its behaviour.
_mkrepo "$_D/scratch" '{}'

# DATA — must stay silent (run inside the declared shared primary, where the
# checkout / add arms are live, so a mis-split segment WOULD block).
_run_in "$_D/shared" "rg -n 'git push --force' docs/"
_assert_allow "T1: rg pattern naming a force-push"
_run_in "$_D/shared" "grep -E 'x|git checkout -b f' notes.md"
_assert_allow "T2: grep alternation whose quoted | used to split a checkout -b segment"
_run_in "$_D/solo" "git commit -F- <<'EOF'
fix the parser

git push origin +main
EOF"
_assert_allow "T3: commit heredoc body holding a +refspec line"
_run_in "$_D/shared" "cat > runbook.md <<EOF
git reset --hard
git -C /tmp reset --hard
git checkout -b feature
EOF"
_assert_allow "T4: runbook heredoc holding reset --hard / checkout -b"
_run_in "$_D/solo" 'git commit -m "fix parser; update | docs" -- README.md'
_assert_allow "T5: separators inside a quoted commit message"
_run "$CWD" "echo 'git push origin +main'"
_assert_allow "T6: echo of a force-push"
_run "$CWD" "git push origin main -o 'note=+fast'"
_assert_allow "T7: a quoted push-option value holding + is not a refspec"

# WRAPPED — must block.
_run "$CWD" "env A=1 git push origin +main"
_assert_block "T8: env A=1 prefix"
_run "$CWD" "FOO=1 git push -f origin"
_assert_block "T9: VAR= prefix"
_run "$CWD" "command git push --force"
_assert_block "T10: command wrapper"
_run "$CWD" "timeout 9 git push origin +main"
_assert_block "T11: timeout wrapper"
_run "$CWD" 'timeout "$T" git reset --hard HEAD~1'
_assert_block "T11b: timeout with a runtime DURATION (shell oracle 2026-10-08)"
_run "$CWD" "git commit -m \$'it\\'s' && git push --force"
_assert_block "T11c: ANSI-C escaped quote before a push (shell oracle 2026-10-08)"
_run "$CWD" "script -qc'git push --force' /dev/null"
_assert_block "T11d: script -qcCMD, the command attached to its cluster (shell oracle 2026-10-08)"
_run "$CWD" '/usr/bin/time -f "%e s" git push --force'
_assert_block "T11e: GNU time -f FMT before a push (shell oracle 2026-10-08)"
_run "$CWD" "bwrap --ro-bind / / --bind \"\$PWD\" \"\$PWD\" --dev /dev -- git push --force"
_assert_block "T11f: a push inside a bwrap jail (shell oracle 2026-10-08)"
_run "$CWD" "systemd-run --user --wait --pipe -q git push --force"
_assert_block "T11g: a push handed to systemd-run (shell oracle 2026-10-08)"
_run "$CWD" 'echo "$(case x in x) git push --force;; esac)"'
_assert_block "T11h: a push in a case arm inside a quoted \$( ) (shell oracle 2026-10-08)"
_run "$CWD" 'echo $(case x in x) git push --force;; esac)'
_assert_block "T11i: a push in a case arm inside an unquoted \$( ) (shell oracle 2026-10-08)"
_run "$CWD" 'a=(case x in y); git push --force'
_assert_block "T11j: a push after an array literal holding case (shell oracle 2026-10-08)"
_run "$CWD" 'case x in x) true;& [[) git push --force;; esac'
_assert_block "T11k: a push in the arm after ;& with a [[ pattern (shell oracle 2026-10-08)"
_run "$CWD" '[[ a && case ]]; git push --force'
_assert_block "T11l: a push after a [[ ]] test holding case (shell oracle 2026-10-08)"
_run "$CWD" 'a=(case x in y); git status'
_assert_allow "T11m: control, git status after an array literal holding case (shell oracle 2026-10-08)"
_run "$CWD" "bash -c 'git push --force'"
_assert_block "T12: bash -c body"
_run "$CWD" "(git push origin +main)"
_assert_block "T13: subshell"
_run "$CWD" "git push origin +main & wait"
_assert_block "T14: background &"
_run "$CWD" "echo o | xargs git push origin +main"
_assert_block "T15: xargs sub-command"
_run "$CWD" 'git push "--force" origin'
_assert_block "T16: quoted \"--force\""
_run "$CWD" 'echo "$(git push origin +main)"'
_assert_block "T17: \$( ) substitution (command-substitution-blind-spot closed)"
_run_in "$_D/shared" 'echo "`git checkout -b x`"'
_assert_block "T18: backtick checkout -b in the shared primary"
_run "$CWD" "if git push -f origin; then :; fi"
_assert_block "T19: if-prefixed"
_run "$CWD" "sh -c 'git -C /tmp reset --hard'"
_assert_block "T20: sh -c redirected reset --hard"
_run "$CWD" "env X=1 git -C /tmp reset --hard"
_assert_block "T21: env-wrapped redirected reset --hard"
_run "$CWD" 'git -C /tmp reset "--hard"'
_assert_block "T22: quoted \"--hard\" on a redirected reset"

# FAIL-CLOSED PIN — a redirected reset --hard in a scratch fixture repo BLOCKS.
# Since 2026-10-07 the bare form blocks too, in any flag order (THE RESET RULE).
_run "$CWD" "git -C $_D/scratch reset --hard"
_assert_block "T23: git -C <scratch> reset --hard (deliberate fail-closed)"
_run "$CWD" "cd $_D/scratch && git reset --hard HEAD"
_assert_block "T24: cd <scratch> && git reset --hard (deliberate fail-closed)"
_run "$CWD" "bash -c 'cd $_D/scratch && git reset --hard'"
_assert_block "T25: the same inside bash -c"
_run_in "$_D/scratch" "git reset --hard"
_assert_block "T26: bare reset --hard blocks (2026-10-07; was left to the deny string)"
_run_in "$_D/scratch" "git reset -q --hard HEAD~1"
_assert_block "T26a: reset -q --hard — the order the deny string's prefix missed"
_run_in "$_D/scratch" "git reset HEAD --hard"
_assert_block "T26b: --hard after the commit"
_run_in "$_D/lane" "git -c user.name=x reset -q --hard"
_assert_block "T26c: a global -c is not a redirection, still blocks"
_run_in "$_D/norepo" "git reset --hard"
_assert_block "T26d: outside any repo (the deny string's scope: everywhere)"
_run_in "$_D/scratch" "git reset HEAD -- --hard"
_assert_allow "T26e: --hard after -- is a pathspec"
_run_in "$_D/scratch" "git reset --soft HEAD~1"
_assert_allow "T26f: reset --soft"
_run_in "$_D/scratch" "git reset --keep HEAD~1"
_assert_allow "T26g: reset --keep"
_run_in "$_D/scratch" "git reset -q"
_assert_allow "T26h: plain reset -q"
_run_in "$_D/scratch" "git reset --hardly"
_assert_allow "T26i: a whole-token match only (--hardly is not --hard)"

# FALLBACK — with the extractor unreachable the legacy splitter still guards.
OUT=$(jq -cn '{cwd:"/tmp",tool_input:{command:"git push origin +main"}}' | DHX_SHELL_COMMANDS_CLI=/nonexistent/shell-commands.js bash "$HOOK" 2>&1); RC=$?
_assert_block "T27: extractor unreachable → legacy splitter still blocks +refspec"
OUT=$(jq -cn '{cwd:"/tmp",tool_input:{command:"ls -la"}}' | DHX_SHELL_COMMANDS_CLI=/nonexistent/shell-commands.js bash "$HOOK" 2>&1); RC=$?
_assert_allow "T28: extractor unreachable, no git → silent"

# SCOPE — a `cd` moves only the shell it runs in (2026-10-07 review finding: the flat
# command list let a subshell / $( ) / bash -c `cd` move the outer shell). Every
# alternative value of a body's `cd` is checked.
_run_in "$_D/lane" "(cd $_D/shared && git status); git checkout -b x"
_assert_allow "T29: subshell cd does not move the outer shell (lane stays the lane)"
_run_in "$_D/lane" "X=\$(cd $_D/shared && pwd); git checkout -b x"
_assert_allow "T30: \$( ) cd does not move the outer shell"
_run_in "$_D/lane" "bash -c 'cd $_D/shared'; git checkout -b x"
_assert_allow "T31: bash -c cd does not move the outer shell"
_run_in "$_D/lane" "cd $_D/shared | true; git checkout -b x"
_assert_allow "T32: a pipeline stage's cd does not move the outer shell"
_run_in "$_D/shared" "(cd $_D/lane && git status); git checkout -b x"
_assert_block "T33: a subshell cd to the lane leaves the outer shell in the primary"
_run_in "$_D/lane" "(cd $_D/shared && git checkout -b x)"
_assert_block "T34: checkout -b inside the subshell that cd'd to the primary"
_run_in "$_D" "for d in $_D/shared $_D/lane; do bash -c \"cd \$d && git checkout -b x\"; done"
_assert_block "T35: every alternative value of a body's cd is checked (primary first)"
_run_in "$_D" "for d in $_D/lane $_D/shared; do bash -c \"cd \$d && git checkout -b x\"; done"
_assert_block "T36: every alternative value of a body's cd is checked (primary last)"
_run_in "$_D" "D=shared; eval 'cd \$D && git checkout -b x'"
_assert_block "T37: a relative cd through a same-string variable resolves once"
_run_in "$_D/shared" "bash -c 'f=-b; git checkout \$f x'"
_assert_block "T38: a flag routed through a same-string variable in a body"

# UNKNOWN WORDS (2026-10-09) — a push option word completed at run time (a $( )
# spliced into it, or an unresolved body variable) may be --force: it blocks. Each
# block cell returned rc 0 on the pre-change guard. A dash-less or `--name=` unknown
# word (a ref, a lease value, a message) stays silent.
_run "$CWD" "git push origin main '--'\$(printf force)"
_assert_block "T39: spliced flag, single-quoted first fragment ('--'\$( ))"
_run "$CWD" 'git push origin main "--"$(printf force)'
_assert_block "T40: spliced flag, double-quoted first fragment (\"--\"\$( ))"
_run "$CWD" 'git push origin main --$(printf force)'
_assert_block "T41: spliced flag, bare (--\$( ))"
_run "$CWD" "git push origin main --\$(printf force)''"
_assert_block "T42: spliced flag whose last fragment is single-quoted (--\$( )'')"
_run "$CWD" 'git push origin main -$(printf f)'
_assert_block "T43: spliced short flag (-\$( ))"
_run "$CWD" "bash -c 'git push origin main -\$F'"
_assert_block "T44: an unresolved variable completes a body's flag (-\$F)"
_run "$CWD" "bash -c 'git push origin main --force'\$X"
_assert_block "T45: a body flag with an unresolved variable appended (--force\$X)"
_run "$CWD" 'git push origin "$(git branch --show-current)"'
_assert_allow "T46: a ref built by \$( ) is not an option"
_run "$CWD" 'git push --force-with-lease=main:$(git rev-parse origin/main) origin main'
_assert_allow "T47: a --name= option with a substituted value"
_run "$CWD" 'git push origin HEAD:$(git branch --show-current)'
_assert_allow "T48: a refspec completed by \$( )"
_run "$CWD" 'git commit -m "$(cat f)"'
_assert_allow "T49: a commit message from \$( )"
# Mixed-quote expansions (K5) and every gated arm (2026-10-09). Shared-primary cells
# run in the fixture primary; the arm keeps its own location predicate.
_run "$CWD" "bash -c 'F=-force; git push origin main '\"'\"'-'\"'\"'\$F'"
_assert_block "T50: a body '-'\$F (single-first mixed word) is unknown, not literal"
_run "$CWD" "bash -c 'git push \$R -\$F'"
_assert_block "T51: every unknown word of a body form is listed, not only the first"
_run "$CWD" "bash -c 'X=\"--force x\"; git push origin main \"\"\$X'"
_assert_block "T52: a double-first word with a bare expansion is unknown"
_run "$CWD" 'git push origin main -$F'
_assert_block "T53: a top-level word holding an expanding \$ (-\$F)"
_run "$CWD" "git reset '--'\$(printf hard)"
_assert_block "T54: reset, spliced --hard (single-quoted first fragment)"
_run "$CWD" 'git reset --$(printf hard)'
_assert_block "T55: reset, spliced --hard (bare)"
_run_in "$_D/shared" 'git clean -$(printf f)'
_assert_block "T56: clean, spliced force flag in the primary"
_run_in "$_D/lane" 'git clean -$(printf f)'
_assert_allow "T57: clean, spliced flag in a lane (location predicate kept)"
_run_in "$_D/shared" 'git checkout -$(printf b) x'
_assert_block "T58: checkout, spliced create flag in the primary"
_run_in "$_D/shared" 'git switch -$(printf c) x'
_assert_block "T59: switch, spliced create flag in the primary"
_run_in "$_D/shared" 'git add -$(printf A)'
_assert_block "T60: add, spliced -A on a declared shared primary"
_run_in "$_D/scratch" 'git reset --soft "$(git merge-base HEAD main)"'
_assert_allow "T61: reset --soft to a substituted commit"
_run_in "$_D/shared" "git add -- '-'\$(printf A)"
_assert_allow "T62: an unknown word after -- is a pathspec"
# R2 (operator ruling 2026-10-10, "Fill literals at top level"): under --scoped a top-level
# word naming a same-string literal is filled (.planning/backlog/shipped/2026-10-09-git-guard-cd-substitution-target-and-top-level-variable-flag.md).
_run "$CWD" 'F=--force; git push origin main $F'
_assert_block "T63: top-level whole-word \$F flag filled from a same-string literal blocks (R2)"

# CD TARGET COMPLETED AT RUN TIME — R1(i), operator ruling 2026-10-10 ("Resolve, else
# unjudged"). A cd / pushd target that is a `git [path globals] rev-parse <toplevel |
# git-dir | git-common-dir | absolute-git-dir>` substitution (plus a literal suffix) is
# EVALUATED per candidate dir. Each block cell and T67 returned the wrong verdict on the
# pre-change guard, which read the empty target as a bare cd to $HOME (or `/sub` as
# `/sub`). HOME-dependent cells pin HOME to the fixture's non-repo dir, so the BASE
# verdict does not depend on the operator's home.
_run_in "$_D/shared" 'cd "$(git rev-parse --show-toplevel)" && git checkout -b zz-probe'
_assert_block "T64: cd to the primary's own --show-toplevel, then checkout -b (AC1 headline)"
mkdir -p "$_D/shared/sub"
_run_in "$_D/shared" 'cd "$(git rev-parse --show-toplevel)"/sub && git checkout -b x'
_assert_block "T65: a literal suffix after the substitution (/sub) is applied"
_run_in "$_D/lane" 'cd "$(git rev-parse --git-common-dir)/.." && git checkout -b x'
_assert_block "T66: --git-common-dir/.. from a lane lands on the primary"
_run_in_home "$_D/shared" "$_D/lane" 'cd "$(git rev-parse --show-toplevel)" && git checkout -b x'
_assert_allow "T67: --show-toplevel from a lane stays the lane (HOME is the primary)"
_run_in_home "$_D/norepo" "$CWD" "cd \"\$(git -C $_D/shared rev-parse --show-toplevel)\" && git switch -c x"
_assert_block "T68: the substitution's own -C <primary> is replayed"
_run_in_home "$_D/norepo" "$_D/shared" "bash -c 'cd \"\$(git rev-parse --show-toplevel)\" && git clean -fd'"
_assert_block "T69: the same shape inside a bash -c body"
_run_in_home "$_D/norepo" "$_D/shared" 'cd $(git rev-parse --show-toplevel) && git add -A'
_assert_block "T70: a bare (unquoted) substitution target, add arm"
_run_in "$_D/shared" 'pushd "$(git rev-parse --path-format=absolute --git-common-dir)/.." && git checkout -b x'
_assert_block "T71: pushd to --path-format=absolute --git-common-dir/.."
_run_in_home "$_D/norepo" "$_D/norepo" 'cd "$(git rev-parse --show-toplevel)" && git checkout -b x'
_assert_allow "T72: PIN — rev-parse fails outside a repo, the target is not judged as a primary"
_run_in_home "$_D/norepo" "$_D/shared" 'cd "$(git -c core.x=y rev-parse --show-toplevel)" && git checkout -b x'
_assert_allow "T87: PIN — a -c inside the substitution is never replayed"

# R2 + R1(ii): top-level same-string literals are filled for this guard (a flag, a refspec,
# a cd target). R1(iii): any other unknown cd target makes the scope's directory UNKNOWN —
# the primary-gated arms (clean / checkout / switch / add / commit-warn) do not judge it as
# a primary; reset is unchanged; an absolute cd or an absolute git -C makes it known again,
# a relative cd from it stays unknown, `cd -` restores the previous dir. Rejected for R1:
# keep the prior dir (292 false blocks / 60 days) and unknown = primary (432).
_run "$CWD" 'R=+main; git push origin $R'
_assert_block "T75: a top-level refspec routed through a same-string literal (+main)"
_run "$CWD" "P=$_D/shared; cd \"\$P\" && git checkout -b x"
_assert_block "T76: a top-level cd target filled from a same-string literal (R1(ii))"
_run "$CWD" 'for b in main +main; do git push origin $b; done'
_assert_block "T88: every alternative form of a top-level loop variable is checked"
_run "$CWD" 'B=main; git push origin $B'
_assert_allow "T73: a filled ref that is not a force refspec"
_run "$CWD" 'F=--force-with-lease; git push origin main $F'
_assert_allow "T74: a filled --force-with-lease"
_run_in_home "$_D/shared" "$_D/shared" 'cd "$(mktemp -d)" && git checkout -b x'
_assert_allow "T78: cd to a mktemp dir is unjudged, not \$HOME (HOME is the primary)"
_run_in "$_D/shared" 'S="$CLAUDE_JOB_DIR/tmp/x"; cd "$S" && git init -q && git checkout -b x'
_assert_allow "T77: PIN, ruled residual — an env-sourced scratch dir is unjudged"
_run_in "$_D/shared" 'cd "$X" && cd .. && git checkout -b x'
_assert_allow "T82: PIN — a relative cd from an unknown dir stays unknown"
_run_in "$_D/shared" 'cd "$X" && git commit -m m -- pkg'
_assert_allow "T86: PIN — no commit warn in an unknown dir"
_run "$CWD" "cd \"\$(mktemp -d)\" && git -C $_D/shared checkout -b x"
_assert_block "T79: PIN — an absolute git -C re-anchors an unknown dir"
_run_in_home "$_D/shared" "$_D/lane" 'cd "$HOME" && git checkout -b x'
_assert_block "T80: PIN — cd \"\$HOME\" is HOME, not unknown"
_run_in_home "$_D/shared" "$_D/lane" "bash -c 'cd \"\$HOME\" && git checkout -b x'"
_assert_block "T81: PIN — cd \"\$HOME\" in a body is HOME, not unknown"
_run_in "$_D/lane" "cd \"\$X\" && cd $_D/shared && git checkout -b x"
_assert_block "T83: PIN — an absolute cd after an unknown one is known again"
_run_in "$_D/shared" 'cd "$X"; cd -; git checkout -b x'
_assert_block "T84: PIN — cd - after an unknown cd restores the primary"
_run_in "$_D/shared" 'cd "$X" && git reset --hard'
_assert_block "T85: PIN — reset --hard still blocks in an unknown dir"

# COMMAND WORD (2026-10-11; operator rulings F1 / F3 / F4) — git spelled as a path, as
# git.exe, or as a command word completed at run time. Negative control, measured 2026-10-11
# against the pre-fix guard (blob of 9e7ac71e): W1–W8, W12–W16, W19, W21, W23–W26, W30 and
# W34–W37 FAIL there (W16 as a false block, the rest as bypasses); W9–W11, W17, W18, W20, W22,
# W27–W29 and W31–W33 pass on both — controls and pins (W18 and W20 guard against regressions
# a draft of this change had: a `G=echo`-or-`cd` head dropping the cwd, and a run-time
# wrapper before git turning an existing block into an allow).
_run "$CWD" '/usr/bin/git reset --hard'
_assert_block "W1: path-qualified /usr/bin/git reset --hard"
[[ "$OUT" == *"path-qualified git '/usr/bin/git'"* ]] && { echo "OK   W1r: the reason names the path"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL W1r: reason does not name the path: $OUT"; FAILED=$((FAILED + 1)); }
_run "$CWD" '/usr/bin/git push --force origin main'
_assert_block "W2: path-qualified push --force"
_run "$CWD" './git reset --hard'
_assert_block "W3: relative ./git"
_run "$CWD" '"/mnt/c/Program Files/Git/cmd/git.exe" reset --hard'
_assert_block "W4: Windows git.exe by path"
_run "$CWD" '"/mnt/c/Program Files/Git/cmd/GIT.EXE" reset --hard'
_assert_block "W5: GIT.EXE in capitals (drvfs is case-insensitive; prefilter lower-cases)"
_run "$CWD" '$(echo git) reset --hard'
_assert_block "W6: a \$( ) command word, read as git"
[[ "$OUT" == *"completed at run time"*"write \`git\` literally"* ]] && { echo "OK   W6r: the reason says to write git literally"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL W6r: reason does not name the run-time command word: $OUT"; FAILED=$((FAILED + 1)); }
_run "$CWD" '`echo git` reset --hard'
_assert_block "W7: a backtick command word"
_run "$CWD" 'G=git; $G reset --hard'
_assert_block "W8: a \$G head filled from a same-string literal"
_run "$CWD" '/usr/bin/git status'
_assert_allow "W9: path-qualified git status stays allowed"
_run "$CWD" '$(which python3) -c 1'
_assert_allow "W10: a run-time command word with no destructive remainder"
_run "$CWD" 'G=echo; $G reset --hard'
_assert_allow "W11: positive control — \$G filled as echo is not git"
_run "$CWD" '$G re""set --hard'
_assert_block "W12: prefilter drops quotes before matching the subcommand (F1)"
_run "$CWD" 'g""it reset --hard'
_assert_block "W13: prefilter drops quotes before matching git"
_run "$CWD" "bash -c '\$(echo git) reset --hard'"
_assert_block "W14: a run-time command word inside a body (F3)"
_run "$CWD" "bash -c '\$G reset --hard'"
_assert_block "W15: an unresolved \$G head inside a body (F3)"
_run "$CWD" "bash -c 'G=git; \$G commit -m \"x; git reset --hard\"'"
_assert_allow "W16: a body \$G head keeps a quoted message whole (F3; was a false block)"
_run "$CWD" 'G=git; $G commit -m "x; git reset --hard"'
_assert_allow "W17: a top-level \$G head keeps a quoted message whole"
_run_in "$_D/shared" 'G=echo; if false; then G=cd; fi; $G /tmp; git clean -f'
_assert_block "W18: \$G that may be echo or cd keeps the primary as a candidate dir"
_run_in "$_D/shared" "bash -c 'G=echo; if false; then G=cd; fi; \$G /tmp; git clean -f'"
_assert_block "W19: the same inside a body (F3)"
_run "$CWD" '$(echo command) git reset --hard'
_assert_block "W20: PIN — a run-time word before git is read as a wrapper"
_run "$CWD" '$WRAP git reset --hard'
_assert_block "W21: an unresolved \$WRAP before git"
_run "$CWD" '"$(dirname "$0")/deploy.sh" push --force'
_assert_allow "W22: a quoted head with a fixed last path component is not git"
_run "$CWD" '$(dirname $0)/deploy.sh push --force'
_assert_block "W23: an UNQUOTED \$( ) head may word-split into git"
_run "$CWD" '"$(dirname "$0")/git" reset --hard'
_assert_block "W24: a fixed last path component that IS git"
_run "$CWD" 'x$(echo git) reset --hard'
_assert_block "W25: a partial run-time command word"
_run "$CWD" '$G push origin +main'
_assert_block "W26: an unresolved head with a +refspec"
_run "$CWD" '$EDITOR file.txt'
_assert_allow "W27: \$EDITOR file stays allowed"
_run_in "$_D/shared" '$G add -A'
_assert_allow "W28: PIN, ruled F4 — a run-time command word's dir is unknown to the add arm"
_run_in "$_D/shared" '$G checkout -b x'
_assert_allow "W29: PIN, ruled F4 residual — checkout -b after a run-time command word is unjudged"
_run_in "$_D/lane" "\$G -C $_D/shared checkout -b x"
_assert_block "W30: an absolute -C after a run-time command word re-anchors to the primary"
_run_in "$_D/shared" "R=$_D/lane; G=\"git -C \$R\"; \$G add -A"
_assert_allow "W31: census shape — the head hides its own -C (was a false block)"
_run "$CWD" "'\$G' reset --hard"
_assert_allow "W32: a single-quoted '\$G' is a literal command name"
_run "$CWD" "G='git --no-pager'; \"\$G\" reset --hard"
_assert_allow "W33: a quoted \"\$G\" holding a space is one command name, not git"
_run "$CWD" '$G reset --hard'
_assert_block "W34: an unresolved \$G head with reset --hard (no git anywhere in the string)"
# The legacy splitter (no extractor): the basename rule, quotes stripped; a \$ head is run-time.
OUT=$(jq -cn '{cwd:"/tmp",tool_input:{command:"/usr/bin/git reset --hard"}}' | DHX_SHELL_COMMANDS_CLI=/nonexistent/shell-commands.js bash "$HOOK" 2>&1); RC=$?
_assert_block "W35: legacy splitter, /usr/bin/git"
OUT=$(jq -cn '{cwd:"/tmp",tool_input:{command:"\"/usr/bin/git\" reset --hard"}}' | DHX_SHELL_COMMANDS_CLI=/nonexistent/shell-commands.js bash "$HOOK" 2>&1); RC=$?
_assert_block "W36: legacy splitter, a quoted path"
OUT=$(jq -cn '{cwd:"/tmp",tool_input:{command:"$G reset --hard"}}' | DHX_SHELL_COMMANDS_CLI=/nonexistent/shell-commands.js bash "$HOOK" 2>&1); RC=$?
_assert_block "W37: legacy splitter, a \$G head"

# AUTHZ-01 ARM COVERAGE (2026-10-07) — the clean / checkout / switch arms, on the
# add arm's fixtures. clean and the two creates gate on is_primary() alone, so an
# UNDECLARED primary blocks too (unlike add, which also needs the declaration).
_run_in "$_D/shared" "git clean -fd"
_assert_block "A1: clean -fd in a declared primary"
_run_in "$_D/solo" "git clean -f"
_assert_block "A2: clean -f in an UNDECLARED primary (is_primary alone gates clean)"
_run_in "$_D/shared" "git clean --force -d"
_assert_block "A3: clean --force"
_run_in "$_D/shared" "git clean -xdf"
_assert_block "A4: clean -xdf (f inside a cluster)"
_run_in "$_D/lane" "git clean -fd"
_assert_allow "A5: clean -fd in a lane"
_run_in "$_D/norepo" "git clean -fd"
_assert_allow "A6: clean -fd outside any repo"
_run_in "$_D/shared" "git clean -n -fd"
_assert_allow "A7: clean -n (dry run wins)"
_run_in "$_D/shared" "git clean -fd --dry-run"
_assert_allow "A8: clean --dry-run after the force flag"
_run_in "$_D/shared" "git clean -d"
_assert_allow "A9: clean without force"
_run_in "$_D/shared" "git clean -- -f"
_assert_allow "A10: clean -- -f is a pathspec"
_run_in "$_D/lane" "git -C $_D/shared clean -f"
_assert_block "A11: -C into the primary from a lane"
_run_in "$_D/shared" "git -C $_D/lane clean -f"
_assert_allow "A12: -C into a lane from the primary"
_run_in "$_D/shared" "git checkout -b x"
_assert_block "A13: checkout -b in a declared primary"
_run_in "$_D/solo" "git checkout -b x"
_assert_block "A14: checkout -b in an UNDECLARED primary"
_run_in "$_D/shared" "git checkout -B x"
_assert_block "A15: checkout -B"
_run_in "$_D/shared" "git checkout -bx"
_assert_block "A16: checkout -bx (attached)"
_run_in "$_D/shared" "git checkout --orphan x"
_assert_block "A17: checkout --orphan x"
_run_in "$_D/shared" "git checkout --orphan=x"
_assert_block "A18: checkout --orphan=x"
_run_in "$_D/lane" "git checkout -b x"
_assert_allow "A19: checkout -b in a lane"
_run_in "$_D/norepo" "git checkout -b x"
_assert_allow "A20: checkout -b outside any repo"
_run_in "$_D/shared" "git checkout main"
_assert_allow "A21: plain checkout <branch>"
_run_in "$_D/shared" "git checkout -- -b"
_assert_allow "A22: checkout -- -b is a pathspec"
_run_in "$_D/shared" "git switch -c x"
_assert_block "A23: switch -c in a declared primary"
_run_in "$_D/solo" "git switch -c x"
_assert_block "A24: switch -c in an UNDECLARED primary"
_run_in "$_D/shared" "git switch -C x"
_assert_block "A25: switch -C (force-create, not the global -C)"
_run_in "$_D/shared" "git switch --create x"
_assert_block "A26: switch --create x"
_run_in "$_D/shared" "git switch --force-create=x"
_assert_block "A27: switch --force-create=x"
_run_in "$_D/shared" "git switch -cx"
_assert_block "A28: switch -cx (attached)"
_run_in "$_D/shared" "git switch --orphan x"
_assert_block "A29: switch --orphan x"
_run_in "$_D/lane" "git switch -c x"
_assert_allow "A30: switch -c in a lane"
_run_in "$_D/lane" "git switch -C x"
_assert_allow "A31: switch -C in a lane"
_run_in "$_D/norepo" "git switch -c x"
_assert_allow "A32: switch -c outside any repo"
_run_in "$_D/shared" "git switch main"
_assert_allow "A33: plain switch <branch>"
_run_in "$_D/lane" "git -C $_D/shared switch -c x"
_assert_block "A34: global -C into the primary, then switch -c"
_run_in "$_D/shared" "git -C $_D/lane switch -C x"
_assert_allow "A35: global -C into a lane, then switch -C"

# PAYLOAD CWD (2026-10-07) — the arms judge the session's cwd (stdin .cwd), not the
# hook PROCESS cwd. HP-003: a propagated fire from an isolated subagent carries the
# agent worktree as .cwd while the hook runs at the parent's cwd. Every cell here
# runs the hook process in the OTHER place, both directions, per arm.
_run_split() {  # _run_split <payload-cwd> <process-cwd> <cmd>
  local input
  input=$(jq -cn --arg c "$1" --arg x "$3" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$(cd "$2" && echo "$input" | bash "$HOOK" 2>&1)
  RC=$?
}
_run_split "$_D/shared" "$_D/norepo" "git add -A"
_assert_block "B1: add -A — payload in the declared primary, process elsewhere"
_run_split "$_D/lane" "$_D/shared" "git add -A"
_assert_allow "B2: add -A — payload in a lane, process in the primary"
_run_split "$_D/shared" "$_D/norepo" "git clean -fd"
_assert_block "B3: clean -fd — payload in the primary, process elsewhere"
_run_split "$_D/lane" "$_D/shared" "git clean -fd"
_assert_allow "B4: clean -fd — payload in a lane, process in the primary"
_run_split "$_D/shared" "$_D/norepo" "git checkout -b x"
_assert_block "B5: checkout -b — payload in the primary, process elsewhere"
_run_split "$_D/lane" "$_D/shared" "git checkout -b x"
_assert_allow "B6: checkout -b — payload in a lane, process in the primary"
_run_split "$_D/shared" "$_D/norepo" "git switch -c x"
_assert_block "B7: switch -c — payload in the primary, process elsewhere"
_run_split "$_D/lane" "$_D/shared" "git switch -c x"
_assert_allow "B8: switch -c — payload in a lane, process in the primary"
_run_split "$_D" "$_D/norepo" "cd shared && git checkout -b x"
_assert_block "B9: a relative cd resolves against the payload cwd"
_run_split "$_D/lane" "$_D/shared" "cd . && git switch -c x"
_assert_allow "B10: a relative cd from a lane payload stays in the lane"
_run_split "$_D/shared" "$_D/norepo" "git reset --hard"
_assert_block "B11: bare reset --hard with a payload cwd blocks"
if [[ "$OUT" == *"tripped on 'reset --hard' discards"* && "$OUT" != *"tripped on redirected"* ]]; then
  echo "OK   B11a: …as a bare reset, not as 'redirected' (the payload cwd is not a cd)"; PASSED=$((PASSED + 1))
else
  echo "FAIL B11a: the payload cwd made a bare reset read as 'redirected'"; FAILED=$((FAILED + 1))
fi

# 2026-10-07 FRESH REVIEW — unknown globals, abbreviated --hard, --end-of-options,
# and the shell's own expansions of a cd / -C target. HOME points at the fixture dir.
_run_home() {  # _run_home <home> <payload-cwd> <cmd> — the hook process runs in the payload cwd
  local input
  input=$(jq -cn --arg c "$2" --arg x "$3" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$(cd "$2" && echo "$input" | HOME="$1" bash "$HOOK" 2>&1)
  RC=$?
}
_run_in "$_D/scratch" "git --no-advice reset --hard"
_assert_block "R1: an unknown global option is not the subcommand (reset --hard)"
_run_in "$_D/shared" "git --no-lazy-fetch clean -fdx"
_assert_block "R2: …nor for clean -fdx in the primary"
_run_in "$_D/scratch" "git --attr-source=HEAD reset --hard"
_assert_block "R3: an unknown =-form global"
_run_in "$_D/shared" "git --no-advice status"
_assert_allow "R4: an unknown global before a harmless subcommand"
_run_in "$_D/scratch" "git reset --h"
_assert_block "R5: abbreviated --h"
_run_in "$_D/scratch" "git reset --ha HEAD"
_assert_block "R6: abbreviated --ha"
_run_in "$_D/scratch" "git reset --har"
_assert_block "R7: abbreviated --har"
_run_in "$_D/scratch" "git reset --end-of-options --hard"
_assert_allow "R8: --hard after --end-of-options is a revision"
_run_in "$_D/shared" "git checkout --end-of-options -b"
_assert_allow "R9: -b after --end-of-options is a ref name"
_run_home "$_D" "$_D/lane" "cd ~/shared && git clean -fdx"
_assert_block "H1: cd ~/<primary> resolves through HOME"
_run_home "$_D" "$_D/lane" 'cd $HOME/shared && git checkout -b x'
_assert_block "H2: cd \$HOME/<primary>"
_run_home "$_D" "$_D/lane" 'cd ${HOME}/shared && git switch -c x'
_assert_block "H3: cd \${HOME}/<primary>"
_run_home "$_D" "$_D/lane" "git -C ~/shared clean -fdx"
_assert_block "H4: git -C ~/<primary>"
_run_home "$_D" "$_D/shared" "git -C ~/lane clean -fdx"
_assert_allow "H5: git -C ~/<lane> from the primary"
_run_home "$_D/shared" "$_D/lane" "cd && git clean -fdx"
_assert_block "H6: a bare cd goes to HOME"
_run_in "$_D/lane" "cd -P $_D/shared && git clean -fdx"
_assert_block "C1: cd -P <primary> (the option is not the target)"
_run_in "$_D/lane" "cd -- $_D/shared && git clean -fdx"
_assert_block "C2: cd -- <primary>"
_run_in "$_D/shared" "cd $_D/lane && cd - && git clean -fdx"
_assert_block "C3: cd - returns to the primary"
_run_in "$_D/lane" "cd $_D/shared && cd - && git clean -fdx"
_assert_allow "C4: cd - returns to the lane"
_run_in "$_D/lane" "pushd $_D/shared && git clean -fdx"
_assert_block "C5: pushd <primary> moves like cd"
_run_in "$_D/lane" "pushd $_D/shared && popd && git clean -fdx"
_assert_allow "C6: popd returns to the lane"

# GIT ALIASES (2026-10-11; operator ruling 2026-10-10 "Full closure") — an alias defined inline
# (-c), planted (git config), persisted (config files) or in a `!` shell body is resolved and
# its expansion judged. Persisted fixtures write the alias repo's LOCAL config only; the hook
# runs with GIT_CONFIG_GLOBAL=/dev/null and GIT_CONFIG_NOSYSTEM=1, so no global alias leaks in.
# Negative control, measured 2026-10-11 against the pre-fix guard (the blob at 38132ca1, last
# changed in 9fab6c56): all 27 AL BLOCK cells and the 4 reason cells FAIL there (as bypasses),
# AL17 (the shim's positive control) and AL-drift FAIL by construction (33); the 17 ALLOW cells
# and the builtin no-call pins AL15 / AL16 pass on both (19).
_mkrepo "$_D/alias" '{}'
git -C "$_D/alias" config alias.rh 'reset --hard'
git -C "$_D/alias" config alias.st status
git -C "$_D/alias" config alias.cf 'clean -fd'
git -C "$_D/alias" config alias.whatchanged 'reset --hard'
mkdir -p "$_D/shared/sub"
_run_al() {  # _run_al <cwd> <cmd> — _run_in with no global or system git config
  local input
  input=$(jq -cn --arg c "$1" --arg x "$2" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$(cd "$1" && echo "$input" | GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 bash "$HOOK" 2>&1)
  RC=$?
}
_reason() {  # _reason <name> <glob> — the block output matches <glob> (unquoted: a pattern)
  if [[ "$OUT" == $2 ]]; then echo "OK   $1"; PASSED=$((PASSED + 1))
  else echo "FAIL $1 — reason: $OUT"; FAILED=$((FAILED + 1)); fi
}
_run_al "$_D/norepo" "git -c alias.x='reset --hard' x"
_assert_block "AL1: inline -c alias.x='reset --hard'"
_reason "AL1r: the reason names the alias, its body and the explicit-command remedy" \
  "*tripped on git alias 'x' = 'reset --hard': 'reset --hard' discards*run the expanded command explicitly, not the alias*"
_run_al "$_D/norepo" "git -calias.x='reset --hard' x"
_assert_block "AL2: bundled -calias.x=…"
_run_al "$_D/norepo" "git -c alias.x='push --force' x origin main"
_assert_block "AL3: inline alias + the invocation's own arguments (push --force origin main)"
_run_al "$_D/alias" "git config alias.rh 'reset --hard'"
_assert_block "AL4: planting git config alias.rh 'reset --hard'"
_reason "AL4r: the planting reason names the definition" \
  "*tripped on defining git alias 'rh' = 'reset --hard': *instead of defining an alias for it*"
_run_al "$_D/alias" "git config set alias.rh 'reset --hard'"
_assert_block "AL5: planting, new syntax git config set"
_run_al "$_D/alias" "git rh"
_assert_block "AL6: persisted alias.rh in the repo's local config"
_run_al "$_D/norepo" "git -C $_D/alias rh"
_assert_block "AL7: git -C <alias repo> rh from another cwd (the REPLAY-scoped lookup)"
_run_al "$_D/norepo" "git rh"
_assert_allow "AL7c: …and git rh where no alias is defined (the lookup is scoped, not global)"
_run_al "$_D/norepo" "git -c alias.a=b -c alias.b='reset --hard' a"
_assert_block "AL8: alias chain a -> b -> reset --hard"
_reason "AL8r: the chain reason names every hop" "*tripped on git alias 'a' = 'b' -> 'b' = 'reset --hard': *"
_run_al "$_D/norepo" "git -c alias.s='!git reset --hard' s"
_assert_block "AL9: shell alias !git reset --hard"
_run_al "$_D/norepo" "git -c alias.st=status st"
_assert_allow "AL10: inline alias to status"
_run_al "$_D/alias" "git config alias.st status"
_assert_allow "AL11: planting a harmless alias"
_run_al "$_D/alias" "git config --get alias.rh"
_assert_allow "AL12: reading an alias"
_run_al "$_D/alias" "git config --unset alias.rh"
_assert_allow "AL13: unsetting an alias"
_run_al "$_D/alias" "git st"
_assert_allow "AL14: persisted alias.st=status"
# AL15–AL17: a builtin costs no git call; a PATH-shimmed git logs every call the hook makes.
mkdir -p "$_D/shim"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' "$_D/shim.log" "$(command -v git)" > "$_D/shim/git"
chmod +x "$_D/shim/git"
_shim_calls() {  # _shim_calls <cmd> — run in the alias repo with the shim first on PATH
  : > "$_D/shim.log"
  local input
  input=$(jq -cn --arg c "$_D/alias" --arg x "$1" '{cwd:$c,tool_input:{command:$x}}')
  (cd "$_D/alias" && echo "$input" | PATH="$_D/shim:$PATH" GIT_CONFIG_GLOBAL=/dev/null bash "$HOOK" >/dev/null 2>&1)
  wc -l < "$_D/shim.log" | tr -d ' '
}
[[ "$(_shim_calls 'git log')" == 0 ]] && { echo "OK   AL15: git log makes no git call"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL AL15: git log made a git call: $(cat "$_D/shim.log")"; FAILED=$((FAILED + 1)); }
[[ "$(_shim_calls 'git status')" == 0 ]] && { echo "OK   AL16: git status makes no git call"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL AL16: git status made a git call: $(cat "$_D/shim.log")"; FAILED=$((FAILED + 1)); }
[[ "$(_shim_calls 'git st')" == 1 && "$(cat "$_D/shim.log")" == *"config --get-regexp"* ]] \
  && { echo "OK   AL17: git st makes exactly one config lookup (the shim sees the hook's calls)"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL AL17: git st lookup calls: $(cat "$_D/shim.log")"; FAILED=$((FAILED + 1)); }
# AL-drift: the embedded builtin list against the installed git (git ignores an alias named
# like a builtin, except a deprecated one). A git upgrade that adds or drops a builtin reds here.
_emb=$(sed -n "/^GIT_BUILTINS='\$/,/^'\$/p" "$HOOK" | sed '1d;$d' | tr -s ' ' '\n' | sed '/^$/d' | sort)
_live=$(comm -23 <(git --list-cmds=builtins 2>/dev/null | sort) <(git --list-cmds=deprecated 2>/dev/null | sort))
if [[ -z "$_live" ]]; then
  echo "SKIP AL-drift: this git has no --list-cmds"
elif [[ "$_emb" == "$_live" ]]; then
  echo "OK   AL-drift: GIT_BUILTINS matches git --list-cmds=builtins minus deprecated ($(wc -l <<<"$_live") commands)"; PASSED=$((PASSED + 1))
else
  echo "FAIL AL-drift: GIT_BUILTINS differs from the installed git ($(git --version)) — regenerate it:"
  diff <(printf '%s\n' "$_emb") <(printf '%s\n' "$_live") | sed 's/^/     /'
  FAILED=$((FAILED + 1))
fi
_run_al "$_D/norepo" "git -c alias.a=b -c alias.b=a a"
_assert_block "AL18: an alias loop blocks at the depth bound"
_reason "AL18r: …naming the bound" "*: a git alias chain longer than 8 expansions; run the expanded*"
_run_al "$_D/norepo" "git -c alias.s='!f(){ git reset --hard; }; f' s"
_assert_block "AL19: shell alias defining and calling a function"
_run_al "$_D/shared" "git -c alias.s='!cd sub && git clean -fd' s"
_assert_block "AL20: shell alias cd + clean -fd, run at the primary's top level"
_run_al "$_D/lane" "git -c alias.s='!cd sub && git clean -fd' s"
_assert_allow "AL21: …the same alias in a lane"
_run_al "$_D/norepo" "git -c alias.s='!git reset' s --hard"
_assert_block "AL22: a shell alias receives the invocation's arguments (git appends \"\$@\")"
_run_al "$_D/norepo" "git -c alias.RH.command='reset --hard' RH"
_assert_block "AL23: subsection form alias.RH.command, invoked as RH"
_run_al "$_D/norepo" "git -c alias.RH.command='reset --hard' rh"
_assert_allow "AL24: …is case-sensitive (rh is not RH)"
_run_al "$_D/norepo" "git -c ALIAS.RR='reset --hard' rr"
_assert_block "AL25: the plain form is case-insensitive (key ALIAS.RR, invoked as rr)"
_run_al "$_D/norepo" "git --config-env=alias.x=V x"
_assert_block "AL26: an alias body from --config-env (unreadable here)"
_run_al "$_D/norepo" "git --config-env=core.pager=V status"
_assert_allow "AL27: --config-env before a builtin"
_run_al "$_D/norepo" "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.x GIT_CONFIG_VALUE_0='reset --hard' git x"
_assert_block "AL28: env-borne config before a non-builtin"
_run_al "$_D/norepo" "GIT_CONFIG_PARAMETERS=\"'alias.x=reset --hard'\" git x"
_assert_block "AL28b: an alias in GIT_CONFIG_PARAMETERS before a non-builtin"
_run_al "$_D/norepo" "GIT_CONFIG_GLOBAL=/dev/null git status"
_assert_allow "AL29: env-borne config before a builtin"
_run_al "$_D/norepo" "GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_PARAMETERS=\"'grep.threads=1'\" git submodule status"
_assert_allow "AL29b: env-borne config naming no alias before a non-builtin (census pin: test fixtures)"
_run_al "$_D/alias" "git whatchanged"
_assert_block "AL30: a deprecated builtin CAN be aliased (whatchanged = reset --hard)"
_run_al "$_D/norepo" "git -c alias.status='reset --hard' status"
_assert_allow "AL31: an alias never shadows a builtin (status stays status)"
_run_al "$_D/alias" "git config --global alias.rh 'reset --hard'"
_assert_block "AL32a: planting into --global (judged, never run)"
_run_al "$_D/alias" "git config --add alias.rh 'reset --hard'"
_assert_block "AL32b: planting with --add"
_run_al "$_D/alias" "git config --file f alias.x '!git push --force origin main'"
_assert_block "AL32c: planting a shell alias into --file"
_run_al "$_D/alias" "git config alias.x '!echo hi'"
_assert_allow "AL33a: planting a harmless shell alias"
_run_al "$_D/alias" "git config -l"
_assert_allow "AL33b: listing"
_run_al "$_D/alias" "git config edit"
_assert_allow "AL33c: config edit (stated residual: judged at invocation)"
_run_al "$_D/norepo" "git --attr-source HEAD reset --hard"
_assert_block "AL34a: --attr-source takes a value (was read as the subcommand)"
_run_al "$_D/norepo" "git --shallow-file f reset --hard"
_assert_block "AL34b: --shallow-file takes a value"
_run_al "$_D/alias" "git lfs-not-installed status"
_assert_allow "AL35: a non-builtin with no alias"
_run_al "$_D/alias" "git cf"
_assert_block "AL36: persisted alias.cf='clean -fd' in a primary"
_run_al "$_D/lane" "git -c alias.cf='clean -fd' cf"
_assert_allow "AL36c: clean -fd behind an alias in a lane (the clean arm's own verdict)"
_run_al "$_D/norepo" "bash -c \"git -c alias.x='reset --hard' x\""
_assert_block "AL37: an inline alias inside a bash -c body"
_run_al "$_D/alias" '$(echo git) rh'
_assert_block "AL38: a run-time command word with a persisted alias"

# GIT_DIR / GIT_COMMON_DIR in the command line (2026-10-11 addendum): they choose the repo whose
# config git reads, so the lookup reads it too; a value the guard cannot know fails closed for a
# non-builtin. Negative control against 2eecf5b3's guard: AL39–AL44 and AL44r FAIL there
# (AL39–AL43 are bypasses that really hard-reset, found by a blind refuter); AL46–AL50 pass on both.
_run_al "$_D/norepo" "GIT_DIR=$_D/alias/.git git rh"
_assert_block "AL39: GIT_DIR=<alias repo>/.git git rh from another cwd"
_run_al "$_D/norepo" "GIT_DIR=$_D/alias/.git GIT_WORK_TREE=$_D/alias git rh"
_assert_block "AL40: GIT_DIR + GIT_WORK_TREE prefix"
_run_al "$_D/norepo" "export GIT_DIR='$_D/alias/.git'; git rh"
_assert_block "AL41: an earlier export GIT_DIR"
_run_al "$_D" "GIT_DIR=alias/.git git rh"
_assert_block "AL42: a relative GIT_DIR resolves against the shell's cwd"
_run_al "$_D/norepo" "env GIT_DIR=$_D/alias/.git git rh"
_assert_block "AL43: env GIT_DIR=… git rh"
_run_al "$_D/norepo" 'GIT_DIR=$X git rh'
_assert_block "AL44: a GIT_DIR value the guard cannot know fails closed for a non-builtin"
_reason "AL44r: …and says why" "*sets GIT_DIR / GIT_COMMON_DIR to a value this guard cannot read*"
_run_al "$_D/norepo" "GIT_DIR=$_D/alias/.git git st"
_assert_allow "AL46: GIT_DIR to a repo whose alias is harmless"
_run_al "$_D/norepo" 'GIT_DIR=$X git status'
_assert_allow "AL47: an unknown GIT_DIR before a builtin (no lookup, nothing to fail closed)"
_run_al "$_D/norepo" "GIT_DIR=$_D/solo/.git git rh"
_assert_allow "AL48: GIT_DIR to a repo without the alias"
_run_al "$_D/alias" "GIT_DIR=$_D/solo/.git git rh"
_assert_block "AL49: PIN — the cwd's alias still counts beside a GIT_DIR (the text cannot say which git a prefix reaches)"
_run_al "$_D/norepo" 'export GIT_DIR="$X"; $W git clone a b'
_assert_allow "AL50: PIN (census) — an unknown GIT_DIR does not fail closed on a run-time command word's speculative subcommand"

# ── Non-vacuity: the two new classes must FAIL against the pre-fix arm ───────
# A probe case that passes against the code it is meant to guard is testing
# nothing. 066fd2a is the commit that shipped the arm WITHOUT the _skip_arg
# walk. Skips once that sha is unreachable (post-squash / shallow clone).
if git -C "$REPO" cat-file -e 066fd2a^{commit} 2>/dev/null; then
  _OLDARM="$_D/old-arm.sh"
  git -C "$REPO" show 066fd2a:dhx/dhx-git-destructive-guard.sh > "$_OLDARM" 2>/dev/null
  _run_old() {
    local cwd="$1" cmd="$2" input
    input=$(jq -cn --arg c "$cwd" --arg x "$cmd" '{cwd:$c,tool_input:{command:$x}}')
    OUT=$(cd "$cwd" && echo "$input" | bash "$_OLDARM" 2>&1)
    RC=$?
  }
  _run_old "$_D/shared" "git commit -m msg pkg"
  if [[ "$OUT" != *WARN* ]]; then
    echo "OK   91: non-vacuity — case 83 (positional dir) is SILENT on the pre-fix arm"
    PASSED=$((PASSED + 1))
  else
    echo "FAIL 91: case 83 already warned pre-fix — the case tests nothing"
    FAILED=$((FAILED + 1))
  fi
  _run_old "$_D/shared" "git commit -m \"drop the -- pkg sweep note\""
  if [[ "$OUT" == *WARN* ]]; then
    echo "OK   92: non-vacuity — case 86 (fabricated spec) DID warn on the pre-fix arm"
    PASSED=$((PASSED + 1))
  else
    echo "FAIL 92: case 86 was already silent pre-fix — the case tests nothing"
    FAILED=$((FAILED + 1))
  fi
else
  echo "SKIP 91-92: non-vacuity baseline 066fd2a unreachable"
fi

# HEAD READINGS (2026-10-12) — a body `$NAME` head read as bash reads it: parsed as code where the
# outer shell spliced the value in (`eval "$S"`, `bash -c "$S"`), word-split where it did not, and
# whenever a reading changes directory the guard keeps the directory it computed before (the
# readings run in their own scopes and only add commands) and the variables it saw before.
# Every shape was checked against bash with `git` shadowed (reports/2026-10-12-presteer-
# extractor-resolvehead-evidence/). Negative control 2026-10-12 against the 9c5f7cb6 lib (the
# guard script itself is unchanged): SP1–SP10 FAIL there; SP11–SP24 pass on both (pins: the cwd,
# variable and marker shapes that earlier drafts of this change broke, and false-block removals).
_run "$CWD" 'S="git status; git reset --hard"; eval "$S"'
_assert_block "SP1: eval \"\$S\" parses the value as code"
_run "$CWD" 'S="git status; git reset --hard"; eval $S'
_assert_block "SP2: eval \$S parses the value as code"
_run "$CWD" 'S="git status; git reset --hard"; bash -c "$S"'
_assert_block "SP3: bash -c \"\$S\" parses the value as code"
_run "$CWD" "bash -c 'S=\"git status; git reset --hard\"; eval \"\$S\"'"
_assert_block "SP4: a nested eval \"\$S\" in a body"
_run "$CWD" "S=':; git push origin'; eval \"\$S '#' --force\""
_assert_block "SP5: the words after a spliced head land on the value's last command"
_run "$CWD" "S=': __dhx_rest_1__; git push origin'; eval \"\$S --force\""
_assert_block "SP6: a value holding the tail marker text cannot capture the tail"
_run "$CWD" "S=': \$(echo __dhx_rest_1__); git push origin'; eval \"\$S --force\""
_assert_block "SP7: … nor through a substitution"
_run "$CWD" "S=\"bash -c \\\"bash -c '\"; eval \"\$S git reset --hard'\\\"\""
_assert_block "SP8: a marker swallowed into a nested body falls back, never corrupts the flag"
_run "$CWD" 'S="case x in x) :;; esac; git push origin"; eval "$S --force"'
_assert_block "SP9: the tail lands after a case statement"
_run_in "$_D/shared" "S=':; (git clean -fd)'; eval \"\$S\""
_assert_block "SP10: a subshell inside a spliced value runs in the primary"
_run "$CWD" "G='git push origin # --force'; export G; X=x; bash -c \"\\\$G; echo \$X\""
_assert_block "SP11: PIN — an escaped \\\$G beside an expanding \$X keeps the word-split reading"
_run "$CWD" "G='git push origin # --force'; export G; echo '\$G' | bash"
_assert_block "SP12: PIN — a reconstructed echo|bash body keeps the word-split reading"
_run_in "$_D/shared" "S='cd /tmp; :'; S=': #'; eval \"\$S\"; git add -A"
_assert_block "SP13: PIN — a value that may cd elsewhere keeps the primary"
_run_in "$_D/norepo" "S='cd $_D/shared || cd /tmp; :'; eval \"\$S\"; git add -A"
_assert_block "SP14: PIN — cd a || cd b reaches the primary"
_run_in "$_D/norepo" "cd $_D/shared; cd /tmp; S='cd /tmp; :'; S=': #'; eval \"\$S\"; cd -; git add -A"
_assert_block "SP15: PIN — cd - after the readings keeps its old target"
_run_in "$_D/norepo" "S='pushd $_D/shared ; :'; eval \"\$S\"; git add -A"
_assert_block "SP16: PIN — pushd into the primary"
_run_in "$_D/norepo" "S='cd $_D/shared ; popd; :'; eval \"\$S\"; git add -A"
_assert_block "SP17: PIN — a failing popd stays in the primary"
_run_in "$_D/norepo" "S='cd -P $_D/shared ; :'; eval \"\$S\"; git add -A"
_assert_block "SP18: PIN — cd -P into the primary"
_run_in "$_D/shared" "S='G=echo; :'; eval \"\$S\"; G=git; \$G clean -fd"
_assert_block "SP19: PIN — an assignment inside a spliced value never makes a later \$G head unknown"
_run_in "$_D/shared" "G=git; S='G=echo; :'; eval \"\$S\"; G=git; \$G checkout -b review-test"
_assert_block "SP20: PIN — … checkout -b"
_run_in "$_D/shared" "G=git; S='G=echo; bash -c \"'; eval \"\$S true\\\"\"; G=git; \$G clean -fd"
_assert_block "SP21: PIN — … through a marker fallback"
_run "$CWD" 'G=git; eval "$G commit -m \"x; git reset --hard\""'
_assert_allow "SP22: PIN — eval of a double-quoted message keeps it one word"
_run "$CWD" "S='git status; git reset --hard'; eval '\$S'"
_assert_allow "SP23: PIN — eval '\$S' word-splits, never parses"
_run "$CWD" "S='echo ok; git'; eval \"\$S commit -m \\\"x; git reset --hard\\\"\""
_assert_allow "SP24: PIN — the tail is attached to the value's last command, not re-parsed"
# A mixed-quote `$G` head (closing review, 2026-10-12): bash splits `""$G`, `$G""` and `''$G` like
# `$G`; `"$G"` is one command name and `'$G'` a command literally named `$G`. The guard before
# 2026-10-11 blocked SP25–SP27; the 9c5f7cb6 and eaa9d1eb libs did not (fillHead declined any word
# whose first quote style was not the reference's).
_q="'"
_run "$CWD" "bash -c ${_q}G=\"git reset --hard\"; \"\"\$G${_q}"
_assert_block "SP25: a \"\"\$G head is filled like \$G"
_run "$CWD" "bash -c ${_q}G=\"git push origin --force\"; \$G\"\"${_q}"
_assert_block "SP26: … \$G\"\""
_run "$CWD" "bash -c ${_q}G=\"git reset --hard\"; ${_q}\\${_q}${_q}${_q}\\${_q}${_q}\$G${_q}"
_assert_block "SP27: … ''\$G"
_run "$CWD" "bash -c ${_q}G=\"git reset --hard\"; \"\$G\"${_q}"
_assert_allow "SP28: PIN — a double-quoted \"\$G\" is one command name (not git)"
_run "$CWD" "bash -c ${_q}G=\"git reset --hard\"; ${_q}\\${_q}\$G${_q}\\${_q}${_q}"
_assert_allow "SP29: PIN — a single-quoted '\$G' is a command literally named \$G"

# ── Summary ──────────────────────────────────────────────────────────────
echo ""
echo "$PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]] && exit 0 || exit 1
