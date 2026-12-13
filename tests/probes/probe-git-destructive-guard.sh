#!/usr/bin/env bash
# probe-git-destructive-guard.sh
#
# Regression probe for dhx/dhx-git-destructive-guard.sh (PreToolUse:Bash).
# SUITE_TIMEOUT: 720  (2026-11-17: 1965 cells, 313-472 s in the worker's tier while load stayed under 16 on 32 cores, where the runner's load extension is 1 (472 s of a 480 s budget on 70e8cecb), and killed there at 360 s in six attempts, 2026-11-13 to -15; 391-580 s on runs the load extended. 2026-10-29: 275 s standalone at load ~55, 974 cells, the dense250 deadline cell among them — it waits out up to two cuts, ~6 s; 300 left no margin at that load. 2026-10-16: 204 s standalone with HEAD's guard at load 19-30, 143 s with the whole-tree-move judge's cheap form, 136 s at load ~15 — outgrown 150 at that day's load with either guard; the hermetic pre-commit tier killed it at 150 s twice that night. Before: 804 cells at 2026-10-15: the whole-guard deadline's seven cells each wait out a 2.0 s cut or a held stdin, ~20 s, and the whole probe took 84.9 s standalone at load 17, past 90 in the tier; before that: 372 cells, 64 added 2026-10-11 for git aliases (13.6 s standalone at load 8); 39 before that at ~0.07 s each; each spawning the real hook plus git/rev-parse: 17.8 s alone at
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
# guard_deadline.py logs every cut under ${XDG_STATE_HOME:-$HOME/.local/state}/dhx and refuses a path outside
# $HOME: this probe's cuts stay out of the operator's log (probe-guard-deadline.sh L cells own the log).
export XDG_STATE_HOME=/nonexistent/probe-git-destructive-guard

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
# DHX_GIT_GUARD_HOOK: drive a candidate build (must sit beside a lib/ with shell-commands.js,
# or set DHX_SHELL_COMMANDS_CLI).
HOOK="${DHX_GIT_GUARD_HOOK:-$REPO/dhx/dhx-git-destructive-guard.sh}"

if [[ ! -x "$HOOK" ]]; then
  echo "FAIL hook not found or not executable: $HOOK"
  exit 1
fi
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
# The probe's outer `timeout N` backstops, whose expiry (rc 124) fails a cell, scale with the runner's
# load reading (AC-2; 1 by hand). The guard's own deadline (DHX_GUARD_DEADLINE_S) is never scaled.
_T4=$(probe_scaled 4); _T5=$(probe_scaled 5); _T6=$(probe_scaled 6); _T8=$(probe_scaled 8)
_rc124() {  # on an expired backstop, name the bounds actually used
  [[ "$RC" == 124 ]] && echo "     rc 124: an outer backstop expired (load factor $(probe_lf): 4/5/6/8 s -> $_T4/$_T5/$_T6/$_T8 s)"
  return 0
}

PASSED=0
FAILED=0
# The command the last runner (_run, _run_in, …) sent (read by _assert_unwritten).
LAST_CMD=""

# Run hook and capture rc + stdout/stderr merged
_run() {
  local cwd="$1" cmd="$2"
  local input
  LAST_CMD="$cmd"
  input=$(jq -cn --arg c "$cwd" --arg x "$cmd" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$(echo "$input" | bash "$HOOK" 2>&1)
  RC=$?
}

# Same as _run but adds an agent_id (simulates HP-003 v2 subagent propagation)
_run_subagent() {
  local cwd="$1" cmd="$2"
  local input
  LAST_CMD="$cmd"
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
    _rc124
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
    _rc124
    echo "     output: $OUT"
    FAILED=$((FAILED + 1))
  fi
}

# _written_marks <cmd> — rc 0 when the extractor's --scoped records for <cmd> list a WRITTEN word
# (`~i` in a record's `@` list), 1 when none, 2 when the extractor failed. The CLI is the one the
# guard under test reads (DHX_SHELL_COMMANDS_CLI, else the lib beside $HOOK).
_written_marks() {
  local cli="${DHX_SHELL_COMMANDS_CLI:-$(dirname "$(readlink -f "$HOOK")")/lib/shell-commands.js}"
  local -a fs=()
  mapfile -d '' -t fs < <(node "$cli" --scoped <<<"$1" 2>/dev/null; printf '__rc=%s\0' "$?")
  [[ ${#fs[@]} -gt 0 && "${fs[-1]}" == "__rc=0" ]] || return 2
  local k=0 n=$((${#fs[@]} - 1)) argc sc at
  while [[ $k -lt $n ]]; do
    argc="${fs[$k]}" sc="${fs[$((k + 1))]}"
    [[ "$argc" =~ ^[0-9]+$ ]] || return 2
    at=""
    [[ "$sc" == *@* ]] && at="${sc#*@}"
    at="${at%%,#*}"
    [[ ",$at," == *",~"* ]] && return 0
    k=$((k + 2 + argc))
  done
  return 1
}

# _assert_unwritten <name> — the last _run command's words carry no WRITTEN mark. Since
# 2026-10-14 the reset arm blocks every unknown argument (the guard's RESET: EVERY UNKNOWN
# ARGUMENT), so a reset cell no longer shows whether the extractor marked a word written; the push
# arm still reads the mark, so the WRITTEN WORDS precision pins assert it directly.
_assert_unwritten() {
  local name="$1" rc
  _written_marks "$LAST_CMD"; rc=$?
  if [[ $rc -eq 1 ]]; then
    echo "OK   $name"; PASSED=$((PASSED + 1))
  else
    echo "FAIL $name — expected no written (~i) word, got rc=$rc for: $LAST_CMD"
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
  LAST_CMD="$cmd"
  input=$(jq -cn --arg c "$cwd" --arg x "$cmd" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$(cd "$cwd" && echo "$input" | bash "$HOOK" 2>&1)
  RC=$?
}

# _run_in_home <home> <cwd> <cmd> — as _run_in, with HOME="<home>" in the hook's env
# (exported on the hook process itself, never through a function-call prefix).
_run_in_home() {
  local home="$1" cwd="$2" cmd="$3"
  local input
  LAST_CMD="$cmd"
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
_assert_block "T61: reset --soft to a substituted commit — accepted cost (RESET: EVERY UNKNOWN ARGUMENT)"
_run_in "$_D/scratch" 'git reset --soft --end-of-options "$(git merge-base HEAD main)"'
_assert_allow "T61b: … and allowed after --end-of-options, the escape the reason names"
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
  LAST_CMD="$3"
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
  LAST_CMD="$3"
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
_assert_block "R9: -b after --end-of-options is a ref name, not a create — declined (since 2026-10-16) by the whole-tree move rule as a checkout to a name that is no branch, commit or path in a shared main checkout"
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
  LAST_CMD="$2"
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
# RUNTIME WRITES (2026-10-13) — a name some write the extractor's table does not model reaches
# (read, mapfile, printf -v, getopts, a nameref, `${G:=…}`) keeps its literal readings AND is read as
# unknown, so `G=echo; read G <<< git; $G reset --hard` (a reset in bash) is judged. Shapes checked
# against bash with `git` shadowed (reports/2026-10-13-presteer-extractor-runtime-writes-evidence/).
# Negative control 2026-10-13 against the f7ecd54d lib: RW1–RW10 FAIL there; RW11–RW13 pass on both.
_run "$CWD" 'G=echo; read G <<< git; $G reset --hard'
_assert_block "RW1: read G"
_run "$CWD" 'G=echo; IFS=, read G <<< git; $G reset --hard'
_assert_block "RW2: IFS=, read G (a prefix assignment, then the read)"
_run "$CWD" 'G=echo; builtin read G <<< git; $G reset --hard'
_assert_block "RW3: builtin read G"
_run "$CWD" 'G=echo; read -a G <<< git; $G push --force origin main'
_assert_block "RW4: read -a G"
_run "$CWD" 'G=echo; printf -v G git; $G reset --hard'
_assert_block "RW5: printf -v G"
_run "$CWD" 'G=echo; readarray -t G <<< git; $G reset --hard'
_assert_block "RW6: readarray -t G"
_run "$CWD" 'G=echo; declare -n H=G; H=git; $G reset --hard'
_assert_block "RW7: a write through a nameref"
_run "$CWD" 'G=echo; unset G; : ${G:=git}; $G reset --hard'
_assert_block "RW8: unset then \${G:=git}"
_run "$CWD" "bash -c 'G=echo; read G <<< git; \$G reset --hard'"
_assert_block "RW9: … in a body"
_run "$CWD" 'OPTARG=echo; getopts x: o; $OPTARG reset --hard'
_assert_block "RW10: OPTARG after getopts"
_run_in "$_D/shared" 'G=git; f() { read G; }; $G clean -fd'
_assert_block "RW11: PIN — the literal git is still judged beside the unknown reading (clean in the primary)"
_run "$CWD" 'G=echo; export -n G; $G reset --hard'
_assert_allow "RW12: PIN — export -n removes an attribute, never a value"
_run "$CWD" 'G=echo; $G reset --hard'
_assert_allow "RW13: PIN — a literal echo head with no write stays echo"
# The fresh-context review of the first draft (2026-10-13) found three ways it was LESS strict than
# the live guard; RW14–RW18 pin them (they pass on f7ecd54d). RW19–RW25 are writes it still missed.
_run_in "$_D/shared" "bash -c 'A=1; A=2; A=3; A=4; A=--force; B=x; B=y; B=origin; source /dev/null; git push \$A \$B main'"
_assert_block "RW14: PIN — an unknown reading never pushes a literal form past the 16-form cap"
_run_in "$_D/shared" 'A=1; A=2; A=3; A=4; A=--hard; B=x; B=y; B=HEAD; : ${A:=1} ${B:=x}; git reset $A $B'
_assert_block "RW15: PIN — … at top level"
_run_in "$_D/shared" 'G=git; unset IFS; $G clean -fd'
_assert_block "RW16: PIN — a written IFS keeps the literal head filled"
_run_in "$_D/shared" 'F=-fd; unset IFS; git clean $F'
_assert_block "RW17: PIN — … and the literal argument"
_run_in "$_D/norepo" "D=$_D/shared; unset IFS; cd \$D; git clean -fd"
_assert_block "RW18: PIN — … and the literal cd target"
_run "$CWD" 'G=echo; time -p read G <<< git; $G reset --hard'
_assert_block "RW19: a time prefix does not hide the read"
_run "$CWD" 'G=echo; declare -n R; R=G; R=git; $G reset --hard'
_assert_block "RW20: a nameref declared with no target"
_run "$CWD" 'N=G; G=echo; declare -n R=$N; R=git; $G reset --hard'
_assert_block "RW21: a nameref whose target is expanded"
_run "$CWD" 'G=echo; declare -n R=G[0]; R=git; $G reset --hard'
_assert_block "RW22: a nameref to an array element"
_run "$CWD" 'declare -l G; G=GIT; $G reset --hard'
_assert_block "RW23: declare -l lowercases a later assignment"
_run "$CWD" 'N=G; G=echo; : ${!N:=git}; $G reset --hard'
_assert_block "RW24: an indirect \${!N:=…}"
_run "$CWD" 'G=echo; unset IFS; $G reset --hard'
_assert_block "RW25: a written IFS also reads the head as unknown"
_run "$CWD" "G=echo; echo '\${G:=x}'; \$G reset --hard"
_assert_allow "RW26: PIN — \${G:=x} in single quotes is text, not a write"
_run "$CWD" 'G=echo; source ./f; $G reset --hard'
_assert_block "RW27: after source every name is also unknown here (operator ruling F3, git guard only)"
_run "$CWD" 'G=echo; . /dev/stdin <<< "G=git"; $G reset --hard'
_assert_block "RW28: … and . of stdin"
_run "$CWD" 'F=--soft; read F <<< --hard; git reset $F'
_assert_block "RW29: an argument a read reached is written, so reset judges it (ruling F2; open question 1)"
_run "$CWD" "bash -c 'F=--soft; printf -v F -- --force; git push \$F origin main'"
_assert_block "RW30: … in a body, printf -v (push)"
# WRITTEN WORDS (2026-10-13, open question 1, operator ruling "narrow, no source"): an argument a
# recognised runtime write reached is listed `~i`, and the push / reset arms judge it a possible
# --force / --hard whatever its text. Each shape run in bash with git shadowed. Negative control
# 2026-10-13: RW29, RW30 and WW1–WW3 FAIL, and WW3b fails with the remap left unshifted, with the HEAD guard over the candidate lib (no `~i`
# reader); WW4–WW8 pass on both.
_run "$CWD" 'F=--soft; printf -v F %s --hard; git reset $F'
_assert_block "WW1: printf -v reached the reset argument (bash: reset --hard)"
_run "$CWD" 'B=main; read B <<< +main; git push origin $B'
_assert_block "WW2: a read reached a push refspec (bash: push origin +main)"
_run "$CWD" "read F <<< --hard; git -c alias.r='reset -q' r \$F"
_assert_block "WW3: the written mark moves with its word through an inline alias"
_run "$CWD" "read F <<< x; git -c alias.r='reset -q' r -- \$F"
_assert_allow "WW3b: PIN — … and lands on its own word (a mark left in place would take -- for the argument)"
_run "$CWD" 'source ./p; git push $R origin main'
_assert_allow "WW4: RESIDUAL (ruled) — a name only a source reached is not written (bash runs what ./p sets)"
_run "$CWD" 'R=origin; source ./p; git push $R main'
_assert_allow "WW5: RESIDUAL (ruled) — … a literal then a source"
_run "$CWD" 'read F <<< x; git reset -- $F'
_assert_allow "WW6: PIN — a written word after -- is a path"
_run "$CWD" 'for x in $(cat f); do git push $x; done'
_assert_allow "WW7: PIN — a substitution's output is not a write (the wide reading was ruled out)"
_run "$CWD" 'git reset $SHA'
_assert_block "WW8r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW8: PIN — a name this string never writes stays an ordinary unknown"
# Codex pass 3 (reports/2026-10-13-presteer-extractor-runtime-writes-evidence/discuss-codex-3-response.md),
# each reproduced in bash with git shadowed: WW9–WW13 FAIL and WW14–WW16 FAIL (false refusals) on P4.
_run "$CWD" 'F=--soft; command -- read F <<< --hard; git reset $F'
_assert_block "WW9: command -- read F (the wrapper's -- is skipped)"
_run "$CWD" 'F=--soft; builtin -- read F <<< --hard; git reset $F'
_assert_block "WW10: builtin -- read F"
_run "$CWD" 'F=--soft; read F <<< --hard; git reset "${F#x}"'
_assert_block "WW11: an operator expansion passes the written value through"
_run "$CWD" 'F=--soft; read F <<< --hard; git reset "${F:?missing}"'
_assert_block "WW12: … \${F:?m}"
_run "$CWD" $'mapfile -t F <<\'X\'\n--hard\nX\ngit reset "${F[0]}"'
_assert_block "WW13: an array element mapfile wrote"
_run "$CWD" 'F=--soft; read F <<< --hard; git reset "prefix$F"'
_assert_block "WW14r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW14: PIN — a written value behind a QUOTED literal prefix cannot begin an option (unquoted: WW26)"
_run "$CWD" 'R=origin; read R <<< elsewhere; git push --repo="$R" main'
_assert_allow "WW15: PIN — … nor inside an attached --repo= value"
_run "$CWD" 'F=--soft; read IFS <<< x; git reset "$F"'
_assert_allow "WW16: PIN — a written IFS does not reach a double-quoted expansion"
_run "$CWD" "F=--soft; read F <<< --hard; G=--soft; git reset '\$F'\$G"
_assert_block "WW17: RESIDUAL (false refusal; brief 2026-11-05-extractor-false-refusals-quoting-positions-could-clear) — a literal '\$F' beside a live \$G"
# Landing fresh-context pass 2 on P4 (reports/2026-10-13-presteer-extractor-runtime-writes-evidence/landing-fresh-context-2-findings.md),
# each reproduced in bash with git shadowed. WW18–WW21 FAIL on P5.
_run "$CWD" "read F <<< --hard; git -c alias.r='!git reset' r \$F"
_assert_block "WW18: a written argument of a ! alias stays written in the child run"
_run "$CWD" "read F <<< --hard; git -c alias.p='!git push' p \$F origin main"
_assert_block "WW19: … push"
_run "$CWD" 'F=--soft; for i in 1 2; do git reset $F; read F <<< --hard; done'
_assert_block "WW20: a write on a loop's back edge reaches the earlier reference (flow-blind, ruling F4)"
_run "$CWD" 'B=main; while :; do git push origin $B; read B; done'
_assert_block "WW21: … while"
_run "$CWD" 'F=--soft; git reset $F; read F <<< --hard'
_assert_block "WW22: ACCEPTED over-block (ruling F4: flow-blind) — bash runs --soft here"
_run "$CWD" "read F <<< x; git -c alias.r='!git reset' r -- \$F"
_assert_allow "WW23: PIN — a ! alias's written argument after -- is a path"
_run "$CWD" "read F <<< 'ok --hard'; git -c alias.r='!git reset' r \"pre\$F\""
_assert_block "WW24r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW24: PIN — … and behind a QUOTED literal prefix cannot begin an option (unquoted: WW45)"
_run "$CWD" 'read F <<< --hard; git -c "alias.r=reset $F" r'
_assert_allow "WW25: RESIDUAL (brief 2026-10-13-git-guard-inline-alias-value-unknown-words) — an inline alias value's unknown word is not judged"
# Codex pass 4 (discuss-codex-4-response.md), each reproduced in bash with git shadowed. WW26–WW32 FAIL
# and WW33–WW40 FAIL (false refusals) on P6; WW41–WW42 pass on both.
_run "$CWD" "F=ok; read F <<< 'ok --hard'; git reset prefix\$F"
_assert_block "WW26: an UNQUOTED written value behind a prefix can split into a later field"
_run "$CWD" "F=ok; read F <<< 'ok --force'; git push origin prefix\$F"
_assert_block "WW27: … push"
_run "$CWD" "F=main; read F <<< 'main --force'; git push --repo=\$F HEAD:main"
_assert_block "WW28: … inside an unquoted --repo= value"
_run "$CWD" "F=main; read F <<< 'x +main'; git push origin src:prefix\$F"
_assert_block "WW29: … a refspec destination"
_run "$CWD" 'F=--soft; read F <<< --hard; G=$F; git reset $G'
_assert_block "WW30: a name assigned from a written one is written"
_run "$CWD" 'F=--soft; read F <<< --hard; export G=$F; git reset $G'
_assert_block "WW31: … through export"
_run "$CWD" 'F=--soft; read F <<< --hard; declare G=$F; git reset $G'
_assert_block "WW32: … through declare"
_run "$CWD" 'F=--soft; command -v read F; git reset $F'
_assert_allow "WW33: PIN — command -v looks read up; nothing is written"
_run "$CWD" 'REPLY=--soft; read F <<< x; git reset $REPLY'
_assert_allow "WW34: PIN — read F writes F, not REPLY"
_run "$CWD" 'MAPFILE=--soft; mapfile -t A <<< x; git reset $MAPFILE'
_assert_allow "WW35: PIN — mapfile A writes A, not MAPFILE"
_run "$CWD" 'F=--soft; declare -pn F; git reset $F'
_assert_allow "WW36: PIN — declare -p displays"
_run "$CWD" 'F=--soft; declare -pi F; git reset $F'
_assert_allow "WW37: PIN — … -pi too"
_run "$CWD" 'F=--soft; read F <<< --soft; git push --repo "$F" HEAD:main'
_assert_block "WW38: RESIDUAL (false refusal) — a push option's written value is judged too: the exemption buys 0 corpus calls and an unquoted value can split into a flag (WW47, WW48)"
_run "$CWD" 'F=x; read F <<< --force; git push -o "$F" origin main'
_assert_block "WW39: RESIDUAL (false refusal) — … -o"
_run "$CWD" 'F=--soft; read F <<< --soft; git reset "${F:+--soft}"'
_assert_block "WW40r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW40: PIN — \${F:+w} yields w, never F"
_run "$CWD" 'REPLY=--soft; read <<< --hard; git reset $REPLY'
_assert_block "WW41: a bare read writes REPLY"
_run "$CWD" 'F=-fx; read F; git push "${F:0:2}"'
_assert_block "WW42: a substring of a written value can be an option (bash: push -f for F=-fx)"
# Codex pass 5 (discuss-codex-5-response.md), each reproduced in bash with git shadowed. WW43–WW49 FAIL
# and WW50 FAILS (false refusal) on P7; WW51–WW52 are stated false-refusal residuals.
_run "$CWD" 'F=--soft; G=--soft; for i in 1 2 3; do git reset $G; G=$F; read F <<< --hard; done'
_assert_block "WW43: writes reach a fixed point (a chain the second walk alone missed)"
_run "$CWD" 'F=--soft; G=--soft; H=--soft; for i in 1 2 3 4; do git reset $H; H=$G; G=$F; read F <<< --hard; done'
_assert_block "WW44: … a longer chain"
_run "$CWD" "read F <<< 'ok --hard'; git -c alias.r='!git reset' r prefix\$F"
_assert_block "WW45: a ! alias keeps an unquoted written word's splitting (bash passes prefixok --hard)"
_run "$CWD" "read F <<< 'ok --force'; git -c alias.p='!git push' p origin prefix\$F"
_assert_block "WW46: … push"
_run "$CWD" "read F <<< 'x --force'; git push -o \$F origin main"
_assert_block "WW47: an unquoted push option value can split into a flag"
_run "$CWD" "read F <<< 'x +main'; git push --repo \$F HEAD:main"
_assert_block "WW48: … or a force refspec"
_run "$CWD" 'read F <<< --force; git push --repo --repo "$F" main'
_assert_block "WW49: a consumed value is not another option"
_run "$CWD" 'F=--soft; read F <<< --soft; git reset "${F@Q}"'
_assert_block "WW50r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW50: PIN — \${F@Q} yields quoted text"
_run "$CWD" 'F=--soft; read F <<< --soft; git reset "src:$F"'
_assert_block "WW51: RESIDUAL (false refusal) — the :\$ refspec eligibility does not know the subcommand"
_run "$CWD" 'F=--soft; read F <<< --hard; git reset "${F:+prefix$F}"'
_assert_block "WW52: RESIDUAL (false refusal) — an operator's fixed prefix is not modelled"
# Codex pass 6 (discuss-codex-6-response.md), each reproduced in bash with git shadowed. WW53–WW57 FAIL
# on P8; WW58 passes on both; WW59 is a rejected false-refusal claim (the value is unknown: +main is possible).
_run "$CWD" "F=main; read F <<< 'x --force y'; git push origin \${F@Q}"
_assert_block "WW53: an unquoted \${F@Q} still splits (bash: 'x --force y')"
_run "$CWD" "F=main; read F <<< 'x --force y'; git push origin \${F@K}"
_assert_block "WW54: … \${F@K}"
_run "$CWD" "F=--soft; read F <<< 'x --hard y'; G=\${F@Q}; git reset \$G"
_assert_block "WW55: an assignment taints through a transform (G=\${F@Q}, then an unquoted \$G)"
_run "$CWD" 'F=; read X <<< "${F:=--hard}"; git reset "$F"'
_assert_block "WW56: \${F:=…} in a here-string assigns F"
_run "$CWD" 'F=; echo x 2>"${F:=--hard}x"; git reset "$F"'
_assert_block "WW57: … in a redirect target"
_run "$CWD" "F=main; read F <<< 'x --force y'; git push origin \"\${F@Q}\""
_assert_allow "WW58: PIN — a QUOTED \${F@Q} is one quoted word"
_run "$CWD" 'F=main; read F <<< main; git push -- origin "$F"'
_assert_block "WW59: after push -- a written refspec may still be +main (Codex pass 6's false-refusal claim rejected)"
# Codex pass 7 (discuss-codex-7-response.md), each reproduced in bash with git shadowed. WW60–WW62 FAIL
# and WW63–WW64 FAIL (false refusals) on P9; WW65 passes on both.
_run "$CWD" "F=--soft; read F <<< --hard; git reset ''\"\$F\""
_assert_block "WW60: a single-first word whose live expansion leads it (''\"\$F\")"
_run "$CWD" "F=main; read F <<< +main; git push origin ''\"\$F\""
_assert_block "WW61: … push refspec"
_run "$CWD" "F=main; read F <<< +main; git -c alias.p='push origin' p ''\"\$F\""
_assert_block "WW62: … through an alias"
_run "$CWD" 'F=--soft; read F <<< --hard; git reset ${F@a}'
_assert_block "WW63r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW63: PIN — \${F@a} yields attribute letters, quoted or not"
_run "$CWD" 'F=--soft; read F <<< --hard; git reset ${!F@}'
_assert_block "WW64r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW64: PIN — \${!F@} lists variable names"
_run "$CWD" 'F=--soft; read F <<< --hard; git reset ${!F}'
_assert_block "WW65: an indirect \${!F} reads a name a write may reach"
# Codex pass 8 (discuss-codex-8-response.md), reproduced in bash with git shadowed. WW66–WW68 FAIL on P10.
_run "$CWD" 'F=--soft; time X=1 read F <<< --hard; git reset $F'
_assert_block "WW66: an assignment prefix after time does not hide the write"
_run "$CWD" 'F=--soft; time -p X=1 read F <<< --hard; git reset $F'
_assert_block "WW67: … time -p"
_run "$CWD" 'F=--soft; time X=1 printf -v F %s --hard; git reset $F'
_assert_block "WW68: … printf -v"
_run "$CWD" 'H=--soft; A0=$A1; A1=$A2; A2=$A3; A3=$A4; A4=$A5; A5=$A6; A6=$A7; A7=$A8; A8=$A9; A9=$A10; A10=$A11; A11=$A12; for i in 1; do echo $A0; read A12; done; git reset $H'
_assert_allow "WW69: PIN — a 12-link backward chain closes in memory, so an unrelated name is never failed closed (P10 re-walked per link and hit the cap)"
# Codex pass 9 (discuss-codex-9-response.md), reproduced in bash with git shadowed. WW70–WW74 FAIL on
# P11 (a `!` after time hid the write); WW75–WW76 FAIL (false refusals: `read -a` ignores its name
# operands); WW77–WW79 pass on both; WW80–WW81 are stated false-refusal residuals.
_run "$CWD" 'F=--soft; time ! read F <<< --hard; git reset $F'
_assert_block "WW70: a ! after time does not hide the write"
_run "$CWD" 'F=--soft; time -p ! read F <<< --hard; git reset $F'
_assert_block "WW71: … time -p !"
_run "$CWD" 'F=--soft; time ! printf -v F %s --hard; git reset $F'
_assert_block "WW72: … printf -v"
_run "$CWD" 'F=--soft; time -- ! ! read F <<< --hard; git reset $F'
_assert_block "WW73: … time -- ! !"
_run "$CWD" "bash -c 'F=--soft; time ! read F <<< --hard; git reset \$F'"
_assert_block "WW74: … in a bash -c body"
_run "$CWD" 'F=--soft; read -a A F <<< --hard; git reset $F'
_assert_allow "WW75: read -a A F writes A only (bash ignores the name operands after -a)"
_run "$CWD" 'F=--soft; read -ra A F <<< --hard; git reset $F'
_assert_allow "WW76: … -a in an option cluster"
_run "$CWD" 'F=--soft; read -a A -a F <<< --hard; git reset $F'
_assert_block "WW77: PIN — with two -a the last one (F) is written"
_run "$CWD" 'F=--soft; read F -a A <<< --hard; git reset $F'
_assert_block "WW78: PIN — -a after a name operand is an operand, so F is written"
_run "$CWD" 'G=--soft; read -a G <<< --hard; git reset $G'
_assert_block "WW79: PIN — read -a G writes G"
_run "$CWD" 'F=--soft; read F <<< --hard; G=; git reset "${G}prefix$F"'
_assert_block "WW80: RESIDUAL (false refusal; brief 2026-11-05-extractor-false-refusals-quoting-positions-could-clear) — fixed text between a leading reference and the written one"
_run "$CWD" 'F=--soft; read F <<< --hard; G=; git reset "${G:-prefix}$F"'
_assert_block "WW81: RESIDUAL (false refusal; same brief) — a leading default that is never empty"
# Codex pass 10 (discuss-codex-10-response.md), reproduced in bash with git shadowed. WW82–WW93 FAIL on
# P12 (an assignment behind time / command / builtin, getopts --, declare options after an operand);
# WW94–WW95 FAIL (false refusals: read -t 0 assigns nothing); WW96–WW99 pass on both.
_run "$CWD" 'F=--soft; read F <<< --hard; time export G=$F; git reset $G'
_assert_block "WW82: an export behind time carries the written value"
_run "$CWD" 'F=--soft; read F <<< --hard; builtin export G=$F; git reset $G'
_assert_block "WW83: … behind builtin"
_run "$CWD" 'F=--soft; read F <<< --hard; command export G=$F; git reset $G'
_assert_block "WW84: … behind command"
_run "$CWD" 'F=--soft; read F <<< --hard; command declare G=$F; git reset $G'
_assert_block "WW85: … command declare"
_run "$CWD" 'F=--soft; read F <<< --hard; time G=$F; git reset $G'
_assert_block "WW86: … a bare assignment behind time"
_run "$CWD" 'F=--soft; read F <<< --hard; time for G in "$F"; do git reset $G; done'
_assert_block "WW87: … a for loop behind time"
_run "$CWD" 'f() { local G; read F <<< --hard; time local G=$F; git reset $G; }; F=--soft; f'
_assert_block "WW88: … time local in a function"
_run "$CWD" 'F=main; read F <<< +main; time export G=$F; git push origin $G'
_assert_block "WW89: … push refspec"
_run "$CWD" 'F=--soft; getopts -- x F -x; git reset "${F/x/--hard}"'
_assert_block "WW90: getopts -- optstring NAME writes NAME"
_run "$CWD" 'F=--soft; declare -n -- R=F -p; read R <<< --hard; git reset $F'
_assert_block "WW91: declare options end at --, so a later -p is an operand and R is still a nameref"
_run "$CWD" 'G=echo; time export G=git; $G reset --hard'
_assert_block "WW92: a head assigned behind time is read (HEAD allowed it)"
_run "$CWD" 'G=echo; command declare G=git; $G reset --hard'
_assert_block "WW93: … behind command declare"
_run "$CWD" 'F=--soft; read -t 0 F <<< --hard; git reset $F'
_assert_allow "WW94: read -t 0 tests for input and assigns nothing"
_run "$CWD" 'F=--soft; read -t0 F <<< --hard; git reset $F'
_assert_allow "WW95: … -t0 attached"
_run "$CWD" 'F=--soft; read -t 1 F <<< --hard; git reset $F'
_assert_block "WW96: PIN — a non-zero timeout still reads"
_run "$CWD" 'F=--soft; read -t "$T" F <<< --hard; git reset $F'
_assert_block "WW97: PIN — a timeout known only at run time still reads"
_run "$CWD" 'F=--soft; command -v export G=$F; read F <<< --hard; git reset $G'
_assert_block "WW98r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW98: PIN — command -v looks export up and assigns nothing"
_run "$CWD" 'F=--soft; read F <<< --hard; git reset "${F%%*}"'
_assert_block "WW99: RESIDUAL (false refusal) — \${F%%*} is always empty; pattern-result exemptions are not modelled"
# Codex pass 11 (discuss-codex-11-response.md), reproduced in bash with git shadowed. WW100–WW102 FAIL on
# P13 (it taught the table a wrapped IFS, which dropped known readings; HEAD blocks all three);
# WW103–WW107 FAIL on P13 (array writes carried no flow); WW108–WW111 FAIL (false refusals);
# WW112–WW113 are stated false refusals of the fail-closed wrapped / element model.
_run "$CWD" 'F=--hard; time declare -p IFS=x; git reset $F'
_assert_block "WW100: a display-mode declare behind time writes nothing and keeps --hard (HEAD blocks)"
_run "$CWD" 'F=--force; command declare -p IFS=x; git push origin $F'
_assert_block "WW101: … command declare -p, push"
_run "$CWD" "F=--hard; time export IFS=' '; git reset \$F"
_assert_block "WW102: a wrapped IFS write is unmodelled, never a table literal (HEAD blocks)"
_run "$CWD" 'F=--soft; read F <<< --hard; G[0]=$F; git reset $G'
_assert_block "WW103: an element assignment is a write"
_run "$CWD" 'F=--soft; read F <<< --hard; G=("$F"); git reset $G'
_assert_block "WW104: a compound array value flows into its name"
_run "$CWD" 'F=main; read F <<< --force; G=("$F"); git push origin $G'
_assert_block "WW105: … push"
_run "$CWD" 'F=main; read F <<< +dst; G[0]=$F; git push origin src:$G'
_assert_block "WW106: … element, push refspec (src:+dst: the guard's own <src>:+<dst> rule, a false refusal HEAD has — brief 2026-10-13-git-guard-refuses-plus-inside-refspec-destination)"
_run "$CWD" 'G=echo; G[0]=git; $G reset --hard'
_assert_block "WW107: an element assignment makes a head unknown (HEAD allowed it)"
_run "$CWD" 'F=--soft; read -t0 -a F <<< --hard; git reset $F'
_assert_allow "WW108: read -t0 -a assigns nothing (the timeout is read before any target)"
_run "$CWD" 'F=--soft; builtin -p read F <<< --hard; git reset $F'
_assert_allow "WW109: builtin takes no option but --, so builtin -p runs nothing"
_run "$CWD" 'F=--soft; command -- time read F <<< --hard; git reset $F'
_assert_allow "WW110: after command, time is the binary, which cannot run read"
_run "$CWD" 'F=--soft; X=1 time read F <<< --hard; git reset $F'
_assert_allow "WW111: after an assignment prefix, time is the binary"
_run "$CWD" 'G=--soft; G[0]=--soft; git reset $G'
_assert_block "WW112: RESIDUAL (false refusal) — an element assignment is not modelled, so G is also unknown"
_run "$CWD" 'time export G=--soft; git reset $G'
_assert_block "WW113: RESIDUAL (false refusal) — a wrapped assignment is not read as a literal"
# Codex pass 12 (discuss-codex-13-response.md; the first dispatch, call 12, was stopped by the
# reviewer's content classifier), reproduced in bash with git shadowed. WW114–WW119 FAIL on P14 (nested
# subscripts, a mapfile -C callback); WW120–WW122 FAIL (false refusals); WW123–WW125 are stated.
_run "$CWD" 'F=--soft; A=(0); F[A[0]]=--hard; git reset $F'
_assert_block "WW114: an element assignment with a nested subscript is a write"
_run "$CWD" 'F=--soft; A=(0); F[0+A[0]]=--hard; git reset $F'
_assert_block "WW115: … an arithmetic subscript"
_run "$CWD" 'F=--soft; A=(0); declare F[A[0]]=--hard; git reset $F'
_assert_block "WW116: … as a declare operand"
_run "$CWD" 'F=main; A=(0); F[A[0]]=--force; git push origin $F'
_assert_block "WW117: … push"
_run "$CWD" "F=--soft; mapfile -t -C 'printf -v F %s --hard #' -c 1 X <<< x; git reset \$F"
_assert_block "WW118: a mapfile -C callback may write any name"
_run "$CWD" "F=main; readarray -C 'printf -v F %s --force #' -c 1 X <<< x; git push origin \$F"
_assert_block "WW119: … readarray, push"
_run "$CWD" 'F=--soft; command X=1 read F <<< --hard; git reset $F'
_assert_allow "WW120: after command a NAME=x word is the command name; read never runs"
_run "$CWD" 'F=--soft; builtin X=1 read F <<< --hard; git reset $F'
_assert_allow "WW121: … builtin"
_run "$CWD" 'F=--soft; "time" read F <<< --hard; git reset $F'
_assert_allow "WW122: a quoted time is the binary, which cannot run read"
_run "$CWD" 'F=--soft; \time read F <<< --hard; git reset $F'
_assert_block "WW123: RESIDUAL (false refusal) — an escaped \\time is not visible to the tokenizer"
_run "$CWD" "F=--soft; env -S 'read F' <<< --hard; git reset \$F"
_assert_block "WW124: ACCEPTED over-block (ruling F4: a write in a child counts) — env -S runs an external read"
_run "$CWD" 'F=--soft; mapfile -t X <<< x; git reset $F'
_assert_allow "WW125: PIN — a mapfile with no -C writes only its array"
# Codex pass 13 (discuss-codex-14-response.md), reproduced in bash with git shadowed. WW126–WW129 FAIL on
# P15 (the re-walk gate missed a written IFS and an indirect ${!N}); WW130–WW133 FAIL (false refusals:
# an invalid option is an error before any assignment); WW134–WW136 pass on both.
_run "$CWD" 'F=HEADx--hard; while :; do git reset $F; read IFS <<< x; done'
_assert_block "WW126: a written IFS later in a loop splits an earlier \$F"
_run "$CWD" 'F=originx--force; while :; do git push $F; read IFS <<< x; done'
_assert_block "WW127: … push"
_run "$CWD" 'N=F; F=--soft; while :; do git reset "${!N}"; read F <<< --hard; done'
_assert_block "WW128: an indirect \${!N} reads a name written later in a loop"
_run "$CWD" 'N=F; F=main; while :; do git push origin "${!N}"; read F <<< +main; done'
_assert_block "WW129: … push"
_run "$CWD" 'F=--soft; read -z F <<< --hard; git reset $F'
_assert_allow "WW130: read with an invalid option assigns nothing"
_run "$CWD" 'F=--soft; printf -x -v F %s --hard; git reset $F'
_assert_allow "WW131: printf with an invalid option assigns nothing"
_run "$CWD" 'F=--soft; printf -v F -x %s --hard; git reset $F'
_assert_allow "WW132: … an invalid option after -v"
_run "$CWD" 'F=--soft; mapfile -z F <<< --hard; git reset $F'
_assert_allow "WW133: mapfile with an invalid option assigns nothing"
_run "$CWD" 'F=--soft; read -E F <<< --hard; git reset $F'
_assert_block "WW134: PIN — read -E is an option in bash 5.3, so it counts (a false refusal on 5.2)"
_run "$CWD" 'F=--soft; for i in 1; do git reset $F; read X <<< y; done'
_assert_allow "WW135: PIN — an unrelated write later in a loop marks nothing"
_run "$CWD" 'F=--soft; read F <<< --hard; git reset "${F}x"'
_assert_block "WW136: RESIDUAL (false refusal; brief 2026-11-05-extractor-false-refusals-quoting-positions-could-clear) — a fixed quoted suffix is not modelled"
# Codex pass 14 (discuss-codex-15-response.md), reproduced in bash with git shadowed. WW137–WW141 FAIL on
# P16 (a dynamic printf first word may be -v; unset's options end at its first operand); WW142–WW146 are
# stated false refusals (bash rejects the option value and assigns nothing, but a value check is not
# modelled: P17's was withdrawn in P19 after pass 16 showed bash's converter laxer than any rule written
# for it); WW147–WW150 pass on both; WW151 is this change's accepted new refusal (it allows on P16).
_run "$CWD" 'O=-v; F=--soft; printf "$O" F %s --hard; git reset $F'
_assert_block "WW137: a printf first word starting with an expansion may be -v"
_run "$CWD" 'O=-v; F=--soft; printf ${O}F %s --hard; git reset $F'
_assert_block "WW138: … or -vNAME"
_run "$CWD" 'O=-v; F=--soft; builtin printf "$O" F %s --hard; git reset $F'
_assert_block "WW139: … behind builtin"
_run "$CWD" 'F=--soft; unset F -f; git reset ${F:---hard}'
_assert_block "WW140: unset's options end at its first operand, so F is unset"
_run "$CWD" 'F=--soft; time unset -v F -f; git reset ${F:---hard}'
_assert_block "WW141: … unset -v behind time"
_run "$CWD" 'F=--soft; read -n invalid F <<< --hard; git reset $F'
_assert_block "WW142: RESIDUAL (false refusal; option values are not checked) — read -n with a non-number assigns nothing in bash"
_run "$CWD" 'F=--soft; read -t abc F <<< --hard; git reset $F'
_assert_block "WW143: RESIDUAL (false refusal; option values are not checked) — read -t with a non-number assigns nothing in bash"
_run "$CWD" 'F=--soft; read -u x F <<< --hard; git reset $F'
_assert_block "WW144: RESIDUAL (false refusal; option values are not checked) — read -u with a non-integer assigns nothing in bash"
_run "$CWD" 'F=--soft; mapfile -C : -c0 F <<< --hard; git reset $F'
_assert_block "WW145: RESIDUAL (false refusal; option values are not checked) — mapfile -c0 is an invalid quantum: nothing runs or is assigned in bash"
_run "$CWD" 'F=--soft; mapfile -n x F <<< --hard; git reset $F'
_assert_block "WW146: RESIDUAL (false refusal; option values are not checked) — mapfile -n with a non-number assigns nothing in bash"
_run "$CWD" 'F=--soft; unset -f F; git reset ${F:---hard}'
_assert_allow "WW147: PIN — unset -f removes a function, not F"
_run "$CWD" 'F=--soft; read -n 3 F <<< --hard; git reset $F'
_assert_block "WW148: PIN — a valid read -n still writes"
_run "$CWD" 'F=--soft; X=y; printf "Deploying $X\n"; git reset $F'
_assert_allow "WW149: PIN — a printf format starting with literal text is never an option"
_run "$CWD" 'F=--soft; readonly F; read F <<< --hard; git reset $F'
_assert_block "WW150: RESIDUAL (false refusal) — readonly attributes are not modelled"
_run "$CWD" 'F=--soft; printf "$X" a; git reset $F'
_assert_block "WW151: ACCEPTED (fail closed) — a printf first word known only at run time may be -vNAME"
# Codex pass 15 (discuss-codex-16-response.md), reproduced in bash with git shadowed. WW152–WW158 FAIL on
# P17 (an option word known only at run time; a count spelled -0, which P17 rejected); WW159–WW160 FAIL
# (false refusals: an option letter the builtin does not take assigns nothing); WW161–WW163 are stated
# false refusals (out-of-range values; option values are not checked); WW164–WW166 pass on both.
_run "$CWD" 'O=p; F=--soft; command -"$O" read F <<< --hard; git reset $F'
_assert_block "WW152: a command option known only at run time may be -p"
_run "$CWD" 'O=n; F=--soft; declare -"$O" R=F; read R <<< --hard; git reset $F'
_assert_block "WW153: a declare option known only at run time may be -n"
_run "$CWD" 'O=l; F=--soft; declare -"$O" F=--HARD; git reset $F'
_assert_block "WW154: … or -l"
_run "$CWD" 'F=--soft; mapfile -t -n -0 F <<< --hard; git reset $F'
_assert_block "WW155: mapfile -n -0 is a count of zero (all lines)"
_run "$CWD" 'F=--soft; mapfile -t -O -0 F <<< --hard; git reset $F'
_assert_block "WW156: … -O -0"
_run "$CWD" 'F=--soft; readarray -s -0 F <<< --hard; git reset $F'
_assert_block "WW157: … readarray -s -0"
_run "$CWD" 'F=--soft; read -n -0 F <<< --hard; git reset $F'
_assert_block "WW158: read -n -0 assigns the empty string"
_run "$CWD" 'F=--soft; unset -z F; git reset $F'
_assert_allow "WW159: unset with an invalid option unsets nothing"
_run "$CWD" 'F=--soft; wait -z -p F; git reset $F'
_assert_allow "WW160: wait with an invalid option assigns nothing"
_run "$CWD" 'F=--soft; read -u -1 F <<< --hard; git reset $F'
_assert_block "WW161: RESIDUAL (false refusal; option values are not checked) — read -u -1 is an invalid fd in bash"
_run "$CWD" 'F=--soft; read -t -1 F <<< --hard; git reset $F'
_assert_block "WW162: RESIDUAL (false refusal; option values are not checked) — read -t -1 is an invalid timeout in bash"
_run "$CWD" 'F=--soft; read -n 2147483648 F <<< --hard; git reset $F'
_assert_block "WW163: RESIDUAL (false refusal; option values are not checked) — read -n past the 32-bit count is invalid in bash"
_run "$CWD" 'F=--soft; read -n 2147483647 F <<< --hard; git reset $F'
_assert_block "WW164: PIN — the largest valid count still writes"
_run "$CWD" 'F=--soft; unset -v F; git reset ${F:---hard}'
_assert_block "WW165: PIN — unset -v unsets F"
_run "$CWD" 'F=--soft; wait -p F; git reset $F'
_assert_block "WW166: PIN — wait -p writes F"
# Codex pass 16 (discuss-codex-17-response.md), reproduced in bash with git shadowed. WW167–WW171 FAIL on
# P18 (wrapper options in any order; three values P18 wrongly judged invalid, so the option value check
# was withdrawn); WW172–WW173 FAIL (false refusals: printf with no format assigns nothing); WW174 is stated.
_run "$CWD" 'O=p; F=--soft; command -p -"$O" read F <<< --hard; git reset $F'
_assert_block "WW167: a command option known only at run time after a literal one"
_run "$CWD" 'O=-p; F=--soft; command "$O" read F <<< --hard; git reset $F'
_assert_block "WW168: … a whole word known only at run time"
_run "$CWD" "F=--soft; mapfile -O 2147483648 -C 'printf -v F %s --hard #' -c 1 A <<< x; git reset \$F"
_assert_block "WW169: bash takes an unsigned array origin, so the callback runs"
_run "$CWD" 'F=--soft; read -t -0.1 F <<< --hard; git reset $F'
_assert_block "WW170: bash takes read -t -0.1 and assigns F"
_run "$CWD" 'F=--soft; read -t 1.000000x F <<< --hard; git reset $F'
_assert_block "WW171: … and read -t 1.000000x"
_run "$CWD" 'F=--soft; printf -v F; git reset $F'
_assert_allow "WW172: printf -v with no format is a usage error"
_run "$CWD" 'F=--soft; printf -v F --; git reset $F'
_assert_allow "WW173: … after --"
_run "$CWD" 'F=--soft; read F <<< --hard; git reset "${F:0:1}"'
_assert_block "WW174: RESIDUAL (false refusal) — substring results are not bounded"
# Codex pass 17 (discuss-codex-18-response.md), reproduced in bash with git shadowed. WW175–WW177 FAIL on
# P19 (a let target with a subscript); WW178 FAILS (false refusal: only printf's last -v binds); WW179–WW181
# pass on both; WW182 is stated.
_run "$CWD" "F=--soft; let 'F[0]=0'; git reset \"\${F/0/--hard}\""
_assert_block "WW175: a let target with a subscript writes its base name"
_run "$CWD" "F=main; let 'F[0]=0'; git push origin \"\${F/0/+main}\""
_assert_block "WW176: … push"
_run "$CWD" "F=--soft; let 'F[0]++'; git reset \"\${F/1/--hard}\""
_assert_block "WW177: … an increment"
_run "$CWD" 'F=--soft; printf -v F -v G %s --hard; git reset $F'
_assert_allow "WW178: only printf's last -v binds, so F is untouched"
_run "$CWD" 'F=--soft; printf -v G -v F %s --hard; git reset $F'
_assert_block "WW179: PIN — the last -v is F"
_run "$CWD" "F=--soft; let 'A[F]=0'; git reset \"\${F/0/--hard}\""
_assert_block "WW180r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW180: PIN — a name inside a subscript is read, not written"
_run "$CWD" "F=--soft; let 'F=0'; git reset \"\${F/0/--hard}\""
_assert_block "WW181: PIN — a plain let target"
_run "$CWD" 'F=--soft; read F <<< --hard; git reset "\$$F"'
_assert_block "WW182: RESIDUAL (false refusal; brief 2026-11-05-extractor-false-refusals-quoting-positions-could-clear) — an escaped \\\$ before a live \$F"
# Codex pass 18 (discuss-codex-20-response.md; call 19 was stopped by the reviewer's content classifier),
# reproduced in bash with git shadowed. WW183–WW184 FAIL on P20 (a let subscript holding `=`); WW185 FAILS
# (false refusal: only wait's last -p binds); WW186–WW188 pass on both.
_run "$CWD" "F=--soft; let 'F[0==1]=0'; git reset \"\${F/0/--hard}\""
_assert_block "WW183: a let subscript holding = still names its base"
_run "$CWD" "F=main; let 'F[0==1]=0'; git push origin \"\${F/0/+main}\""
_assert_block "WW184: … push"
_run "$CWD" 'F=--soft; wait -p F -p G; git reset $F'
_assert_allow "WW185: only wait's last -p binds, so F is untouched"
_run "$CWD" 'F=--soft; wait -p G -p F; git reset $F'
_assert_block "WW186: PIN — the last -p is F"
_run "$CWD" "F=--soft; let 'A[F==1]=0'; git reset \"\${F/0/--hard}\""
_assert_block "WW187r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW187: PIN — a name compared inside a subscript is read, not written"
_run "$CWD" "F=--soft; let 'F==0'; git reset \"\${F/0/--hard}\""
_assert_block "WW188r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW188: PIN — a let comparison writes nothing"
# Codex pass 19 (discuss-codex-21-response.md), reproduced in bash with git shadowed. WW189–WW190 FAIL on
# P21 (a let subscript nested past one level); WW191–WW194 FAIL (false refusals: a value flag with
# nothing after it is a usage error); WW195–WW196 pass on both.
_run "$CWD" "A=0; B=0; F=--soft; let 'F[A[B[0]]]=0'; git reset \"\${F/0/--hard}\""
_assert_block "WW189: a let subscript nested at any depth still names its base"
_run "$CWD" "A=0; B=0; F=main; let 'F[A[B[0]]]=0'; git push origin \"\${F/0/+main}\""
_assert_block "WW190: … push"
_run "$CWD" 'F=--soft; read -a F -n; git reset $F'
_assert_allow "WW191: read with a value flag missing its value assigns nothing"
_run "$CWD" 'REPLY=--soft; read -n; git reset $REPLY'
_assert_allow "WW192: … REPLY untouched"
_run "$CWD" 'F=--soft; mapfile -C; git reset $F'
_assert_allow "WW193: mapfile -C with no callback runs nothing"
_run "$CWD" 'MAPFILE=--soft; mapfile -u; git reset $MAPFILE'
_assert_allow "WW194: … MAPFILE untouched"
_run "$CWD" "F=--soft; let 'A[B[F==1]]=0'; git reset \"\${F/0/--hard}\""
_assert_block "WW195r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW195: PIN — a name compared inside nested subscripts is read, not written"
_run "$CWD" 'F=--soft; read -n 1 F <<< --hard; git reset $F'
_assert_block "WW196: PIN — a supplied read -n value still writes"
# Codex pass 20 (discuss-codex-23-response.md; call 22 was stopped by the reviewer's content classifier),
# reproduced in bash with git shadowed. WW197–WW198 FAIL on P22 (false refusals: read stops at its first
# invalid name); WW199–WW201 pass on both. P22's cost regression is a scope-probe cell.
_run "$CWD" 'F=--soft; read 1bad F <<< --hard; git reset $F'
_assert_allow "WW197: read stops at an invalid name before assigning anything"
_run "$CWD" "F=--soft; read A 1bad F <<< 'x y --hard'; git reset \$F"
_assert_allow "WW198: … after assigning the names before it"
_run "$CWD" "F=--soft; read F 1bad <<< '--hard y'; git reset \$F"
_assert_block "WW199: PIN — a name before the invalid one is assigned"
_run "$CWD" 'F=--soft; read "F[0]" <<< --hard; git reset $F'
_assert_block "WW200: PIN — an array reference is a valid name"
_run "$CWD" 'REPLY=--soft; read <<< --hard; git reset $REPLY'
_assert_block "WW201: PIN — read with no name writes REPLY"
# Codex pass 21 (discuss-codex-24-response.md), reproduced in bash with git shadowed. WW202–WW204 FAIL on
# P23 (false refusals: bash checks read's first name early, and an array name must be a plain
# identifier); WW205–WW206 pass on both. P23's cost regression is a scope-probe cell.
_run "$CWD" 'F=--soft; read -a F 1bad <<< --hard; git reset $F'
_assert_allow "WW202: read checks its first name operand before reading: nothing assigned"
_run "$CWD" 'F=--soft; read -a F[0] <<< --hard; git reset $F'
_assert_allow "WW203: read -a takes a plain identifier only"
_run "$CWD" 'F=--soft; mapfile F[0] <<< --hard; git reset $F'
_assert_allow "WW204: mapfile takes a plain identifier only"
_run "$CWD" 'F=--soft; mapfile F <<< --hard; git reset $F'
_assert_block "WW205: PIN — mapfile F writes F"
_run "$CWD" 'F=--soft; read -a F <<< --hard; git reset $F'
_assert_block "WW206: PIN — read -a F writes F"
# Codex pass 22 (discuss-codex-25-response.md), reproduced in bash with git shadowed. WW207–WW208 FAIL on
# P24 (misses, HEAD allows too: only the LAST read -a is checked and written); WW209–WW214 FAIL on P24
# (false refusals: an empty subscript is invalid; printf checks every -v as it reads it; getopts and
# wait take the same names); WW215–WW217 pass on both.
_run "$CWD" 'F=--soft; read -a BAD[0] -a F <<< --hard; git reset $F'
_assert_block "WW207: only the last read -a counts, and it is F (an earlier invalid one is never checked)"
_run "$CWD" 'F=HEAD; read -a BAD[0] -a F <<< --force; git push origin $F'
_assert_block "WW208: … push"
_run "$CWD" "F=--soft; read 'F[]' <<< --hard; git reset \$F"
_assert_allow "WW209: an empty subscript is not a name: nothing assigned"
_run "$CWD" "F=--soft; read 'A[]' F <<< 'x --hard'; git reset \$F"
_assert_allow "WW210: … as read's first name, checked before reading"
_run "$CWD" "F=--soft; printf -v 'F[]' %s --hard; git reset \$F"
_assert_allow "WW211: … printf -v"
_run "$CWD" 'F=--soft; printf -v 1bad -v F %s --hard; git reset $F'
_assert_allow "WW212: printf checks every -v as it reads it: an invalid one assigns nothing"
_run "$CWD" "F=--soft; OPTIND=1; getopts h 'F[]' -h; git reset \$F"
_assert_allow "WW213: … getopts' name"
_run "$CWD" "F=--soft; wait -p 'F[]'; git reset \$F"
_assert_allow "WW214: … wait -p"
_run "$CWD" "F=--soft; read 'F[ ]' <<< --hard; git reset \$F"
_assert_block "WW215: PIN — a blank subscript is a name (bash writes F[0])"
_run "$CWD" 'F=--soft; read -a F -a 1bad <<< --hard; git reset $F'
_assert_allow "WW216: PIN — the last read -a is invalid: nothing assigned"
_run "$CWD" 'F=--soft; wait -p 1bad -p F; git reset $F'
_assert_block "WW217: PIN — only wait's last -p is checked"
# Codex pass 23 (discuss-codex-26-response.md), reproduced in bash with git shadowed. WW218–WW220 FAIL on
# P25 (misses, HEAD allows too: a head whose known values name different commands still runs a
# builtin write); WW221–WW226 FAIL on P25 (false refusals: getopts takes a plain identifier, the `]`
# matching the first `[` must end a name, and a declare letter bash does not take refuses the whole
# command); WW227–WW230 pass on both.
_run "$CWD" 'F=--soft; R=echo; R=read; $R F <<< --hard; git reset $F'
_assert_block "WW218: a head naming different commands still runs read's write"
_run "$CWD" 'F=HEAD; R=echo; R=read; $R F <<< --force; git push origin $F'
_assert_block "WW219: … push"
_run "$CWD" 'F=--soft; R=echo; R=printf; $R -v F %s --hard; git reset $F'
_assert_block "WW220: … printf -v"
_run "$CWD" "F=--soft; getopts h 'F[0]' -h; git reset \$F"
_assert_allow "WW221: getopts takes a plain identifier only"
_run "$CWD" "F=--soft; read 'F[0][0]' <<< --hard; git reset \$F"
_assert_allow "WW222: a second subscript is not a name"
_run "$CWD" "F=--soft; printf -v 'F[0][0]' %s --hard; git reset \$F"
_assert_allow "WW223: … printf -v"
_run "$CWD" 'F=--soft; declare -z -n R=F; git reset $F'
_assert_allow "WW224: an option letter declare does not take refuses the whole command"
_run "$CWD" 'F=--soft; declare -n -z R=F; R=--hard; git reset $F'
_assert_allow "WW225: … in any position"
_run "$CWD" 'F=--soft; typeset +z -u F; git reset $F'
_assert_allow "WW226: … with + too"
_run "$CWD" "F=--soft; read 'F[A[0]]' <<< --hard; git reset \$F"
_assert_block "WW227: PIN — a nested subscript is still a name"
_run "$CWD" "F=--soft; read 'F[\"]\"]' <<< --hard; git reset \$F"
_assert_block "WW228: PIN — a quoted ] inside the subscript does not close it"
_run "$CWD" 'F=--soft; declare -n R=F; R=--hard; git reset $F'
_assert_block "WW229: PIN — declare -n alone still writes through the nameref"
_run "$CWD" 'F=--soft; R=echo; R=cd; $R /tmp; git reset $F'
_assert_allow "WW230: PIN — a head naming different commands with no write stays as it was"
# Codex pass 24 (discuss-codex-28-response.md; call 27 was stopped by the reviewer's content
# classifier), reproduced in bash with git shadowed. WW231–WW236 FAIL on P26 (misses, HEAD allows too:
# a head the fill declines for any reason still runs a builtin write, and an expansion inside a
# subscript hides its brackets from bash); WW237–WW241 FAIL on P26 (false refusals: + turns an
# attribute off, readonly -n is no nameref, and a builtin behind env never runs); WW242–WW244 pass on both.
_run "$CWD" 'F=--soft; R=""; R=read; $R F <<< --hard; git reset $F'
_assert_block "WW231: an empty value beside read still runs read's write"
_run "$CWD" 'F=--soft; R="A=1"; R=read; $R F <<< --hard; git reset $F'
_assert_block "WW232: … an assignment-shaped value"
_run "$CWD" 'F=--soft; IFS=" "; R=read; "$R" F <<< --hard; git reset "$F"'
_assert_block "WW233: … a literal IFS"
_run "$CWD" 'F=--soft; R=$(echo echo); R=read; $R F <<< --hard; git reset $F'
_assert_block "WW234: … a value from a substitution"
_run "$CWD" "N=0; F=--soft; read 'F[\${N//]/}]' <<< --hard; git reset \$F"
_assert_block "WW235: an expansion inside a subscript hides its brackets"
_run "$CWD" "F=--soft; printf -v 'F[\$(printf 0; : [)]' %s --hard; git reset \$F"
_assert_block "WW236: … printf -v"
_run "$CWD" 'F=--soft; declare -u +u F; git reset $F'
_assert_allow "WW237: +u turns -u off"
_run "$CWD" 'F=--soft; declare +n -n R=F; R=--hard; git reset $F'
_assert_allow "WW238: +n turns -n off in any order"
_run "$CWD" 'F=--soft; readonly -n R=F; git reset $F'
_assert_allow "WW239: readonly -n is no nameref"
_run "$CWD" 'F=--soft; R=echo; R=read; env $R F <<< --hard; git reset $F'
_assert_allow "WW240: env never runs the read builtin"
_run "$CWD" 'F=--soft; R=read; env $R F <<< --hard; git reset $F'
_assert_allow "WW241: … one known value"
_run "$CWD" 'F=--soft; R=echo; R=read; command $R F <<< --hard; git reset $F'
_assert_block "WW242: PIN — command runs the read builtin"
_run "$CWD" 'F=--soft; R=read; X=1 $R F <<< --hard; git reset $F'
_assert_block "WW243: PIN — an assignment prefix still runs it"
_run "$CWD" 'F=--soft; R=time; R=echo; $R read F <<< --hard; git reset $F'
_assert_allow "WW244: PIN — time from a value is the binary"
# Pass 25 (fresh-context-3-response.md: Codex calls 29 and 30 were stopped by the reviewer's content
# classifier; a same-model fresh-context review stood in), reproduced in bash with git shadowed.
# WW245–WW255 FAIL on P27 (misses, HEAD allows too: a head a write reached may be any builtin; a
# reference spelled only after dequoting in a loop body; `$_` / BASH_REMATCH; an unquoted heredoc's
# `\$F`); WW256–WW257 pass on both; WW258 is a stated false refusal HEAD has too. P27's cost
# regression is a shell-commands cost cell.
_run "$CWD" 'F=--soft; read R <<< read; $R F <<< --hard; git reset $F'
_assert_block "WW245: a head a write reached may be read: every name is written"
_run "$CWD" 'F=--soft; read R <<< printf; $R -v F %s --hard; git reset $F'
_assert_block "WW246: … printf -v"
_run "$CWD" "F=--soft; for i in 1 2; do eval 'git reset \$'\"F\"; read F <<< --hard; done"
_assert_block "WW247: a reference spelled only in an eval body's dequoted text is walked again"
_run "$CWD" "B=main; for i in 1 2; do eval 'git push origin \$'B; read B <<< +main; done"
_assert_block "WW248: … push"
_run "$CWD" "export F=--soft; for i in 1 2; do bash -c 'git reset \$'F; read F <<< --hard; done"
_assert_block "WW249: … a bash -c body"
_run "$CWD" 'echo --hard; git reset $_'
_assert_block "WW250: \$_ is written by every command"
_run "$CWD" ': +main; git push origin $_'
_assert_block "WW251: … push"
_run "$CWD" '[[ --hard =~ .* ]]; git reset $BASH_REMATCH'
_assert_block "WW252: BASH_REMATCH is written by =~"
_run "$CWD" $'F=--soft\nbash <<EOF\nread F <<< --hard\ngit reset \\$F\nEOF'
_assert_block "WW253: an unquoted heredoc hands \\\$F on as \$F"
_run "$CWD" $'B=main\nbash <<EOF\nread B <<< +main\ngit push origin \\$B\nEOF'
_assert_block "WW254: … push"
_run "$CWD" $'F=--soft\ncat <<EOF | bash\nread F <<< --hard\ngit reset \\$F\nEOF'
_assert_block "WW255: … cat <<EOF | bash"
_run "$CWD" 'mkdir -p x && cd $_ && git status'
_assert_allow "WW256: PIN — cd \$_ keeps its directory, and nothing destructive runs"
_run "$CWD" 'F=--soft; R=read; $R F <<< --soft; git status'
_assert_allow "WW257: PIN — a written name with no destructive use"
_run "$CWD" $'F=--hard\nbash <<\'EOF\'\ngit reset \\$F\nEOF'
_assert_block "WW258: RESIDUAL (false refusal, HEAD blocks) — a quoted heredoc keeps \\\$F literal (bash runs reset with the path \$F); the literal fill reads it as a reference"
# Codex pass 26 (discuss-codex-32-response.md; call 31 was stopped by the reviewer's content
# classifier), reproduced in bash with git shadowed. WW259–WW260 FAIL on P28 (misses: P28's memo was
# shared across head quoting and its use key dropped token flags); WW261–WW264 FAIL on P28 (false
# refusals: the same sharing, and saturation before the wrapper / for source and cd forms); WW265
# is a stated false refusal HEAD has too (P31 walks the raw heredoc reading beside the unescaped one);
# WW266–WW267 pass on both. P28's suffix cost regression is a shell-commands cost cell.
_run "$CWD" "F=--soft; R=echo; R='read -r'; \"\$R\" F; \$R F <<< --hard; git reset \$F"
_assert_block "WW259: a quoted head's forms are not a bare head's"
_run "$CWD" "T=F; F=--soft; R=echo; R=read; \$R '\$T'; \$R ''\$T <<< --hard; git reset \$F"
_assert_block "WW260: a use's words keep their quoting in the scan key"
_run "$CWD" "G=--soft; R=echo; R='read -r'; \$R F <<< x; \"\$R\" G; git reset \$G"
_assert_allow "WW261: a quoted head \"read -r\" runs no builtin"
_run "$CWD" 'F=--soft; R=read; R=printf; R=getopts; R=wait; R=mapfile; env $R F; git reset $F'
_assert_allow "WW262: behind env no value writes, however many"
_run "$CWD" "F=--soft; R=echo; R='source x'; R='source y'; R='source z'; R='source w'; R='source v'; \$R F; git reset \$F"
_assert_block "WW263r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW263: source forms never saturate (ruling: no source)"
_run "$CWD" "F=--soft; R=echo; R='cd a'; R='cd b'; R='cd c'; R='cd d'; R='cd e'; \$R; git reset \$F"
_assert_allow "WW264: … nor cd forms"
_run "$CWD" $'bash <<EOF\necho \\\\; git reset --hard\nEOF'
_assert_block "WW265: RESIDUAL (false refusal, HEAD blocks) — an unquoted heredoc hands \\\\; on as \\; (bash runs only echo); the raw reading is walked too (P31)"
_run "$CWD" 'F=--soft; R=rea; R=echo; ${R}d F <<< --hard; git reset $F'
_assert_block "WW266: PIN — a suffix can complete a writer name"
_run "$CWD" "F=--soft; R=echo; R='read A'; R='read B'; R='read C'; R='read D'; R='read E'; \$R; git reset \$F"
_assert_block "WW267: PIN — past four writer forms every name is written (none of them names F)"
_run "$CWD" "F=--soft; R=echo; R='read A'; R='read B'; R='read C'; R='read D'; \$R; git reset \$F"
_assert_allow "WW267b: PIN — four writer forms are each scanned (none names F)"
# Pass 26, fresh-context review beside Codex (fresh-context-4-response.md), reproduced in bash with git
# shadowed. WW268–WW270 FAIL on P29 (P28 / P29 joined a heredoc's backslash-newline before unescaping
# `\\`, so a line ending in four backslashes swallowed the next: HEAD blocks these); WW271 FAILS on P29
# (a miss: a rolled-back value list regrew past the decline memo); WW272–WW274 FAIL on P29 (false
# refusals: `_` seeded as written made every `${!N}` written); WW275–WW276 pass on both.
_run "$CWD" $'bash <<EOF\necho \\\\\\\\\ngit reset --hard\nEOF'
_assert_block "WW268: a heredoc line ending in an escaped backslash does not join the next"
_run "$CWD" $'cat <<EOF | bash\necho \\\\\\\\\ngit push --force origin main\nEOF'
_assert_block "WW269: … cat <<EOF | bash"
_run "$CWD" $'bash <<EOF\n: \\\\\\\\\ngit reset --hard\nEOF'
_assert_block "WW270: … after the : builtin"
_run "$CWD" "F=--soft; R=echo; S='R=ls; \$R x'; eval \"\$S\"; R=read; \$R F <<< --hard; git reset \$F"
_assert_block "WW271: a value list cut back and regrown is scanned again"
_run "$CWD" 'N=F; F=--soft; git reset ${!N}'
_assert_block "WW272r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW272: an indirect reference with nothing written is not written"
_run "$CWD" 'N=F; F=--soft; G=${!N}; git reset $G'
_assert_block "WW273r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW273: … through an assignment"
_run "$CWD" 'git reset $BASH_REMATCH'
_assert_block "WW274r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW274: BASH_REMATCH is written only where the string holds =~"
_run "$CWD" 'echo --hard; G=$_; git reset $G'
_assert_block "WW275: PIN — a name assigned from \$_ is written"
_run "$CWD" $'F=--hard\nbash <<EOF\ngit reset \\\\$F\nEOF'
_assert_block "WW276: PIN — \\\\\$F in an unquoted heredoc reaches bash as \\--hard (HEAD allows)"
# Pass 27 (fresh-context-5-response.md: Codex calls 33 and 34 were stopped by the reviewer's content
# classifier), reproduced in bash with git shadowed. WW277–WW281 FAIL on P30 (LESS strict than HEAD:
# the tokenizer reads `<<\\EOF` / `<<E\\OF` as unquoted and P30 walked only the unescaped body);
# WW282–WW292 FAIL on P30 (misses, HEAD allows too: `${!N}` naming an implicit writer, `=~` in a walked
# body, the indirect / IFS re-walk triggers from walked text, eval / trap values in a declined head, a
# literal IFS's split); WW293 FAILS on P30 (false refusal: a value split on whitespace under IFS=:);
# WW294 passes on both. P30's rollback cost is a shell-commands cost cell.
_run "$CWD" $'bash <<\\EOF\necho \\\\\ngit reset --hard\nEOF'
_assert_block "WW277: a backslash-quoted heredoc tag keeps the body raw"
_run "$CWD" $'bash <<E\\OF\necho \\\\\ngit reset --hard\nEOF'
_assert_block "WW278: … a backslash inside the tag"
_run "$CWD" $'bash <<\\EOF\necho \\\\; git reset --hard\nEOF'
_assert_block "WW279: … an escaped backslash before ;"
_run "$CWD" $'cat <<\\EOF | bash\necho \\\\\ngit push --force origin main\nEOF'
_assert_block "WW280: … cat <<\\EOF | bash"
_run "$CWD" $'bash -s <<\\EOF\necho \\\\\ngit reset --hard\nEOF'
_assert_block "WW281: … bash -s"
_run "$CWD" 'N=_; echo --hard; git reset ${!N}'
_assert_block "WW282: \${!N} naming \$_ reads an implicit write"
_run "$CWD" 'N=_; echo --hard; G=${!N}; git reset $G'
_assert_block "WW283: … through an assignment"
_run "$CWD" 'N=BASH_REMATCH; [[ --hard =~ .* ]]; git reset ${!N}'
_assert_block "WW284: … BASH_REMATCH"
_run "$CWD" "eval '[[ --hard ='\"~ .* ]]\"; git reset \$BASH_REMATCH"
_assert_block "WW285: =~ in a walked body writes BASH_REMATCH"
_run "$CWD" "N=F; F=--soft; for i in 1 2; do eval 'git reset \${'\"!N}\"; read F <<< --hard; done"
_assert_block "WW286: an indirect reference in a walked body triggers the second walk"
_run "$CWD" "F=HEADx--hard; for i in 1 2; do eval 'git reset \$'F; read IFS <<< x; done"
_assert_block "WW287: … a written IFS with references only in walked text"
_run "$CWD" "F=--soft; R=echo; R=eval; \$R 'read F' <<< --hard; git reset \$F"
_assert_block "WW288: a declined head with an eval value runs code: every name"
_run "$CWD" "F=--soft; R=echo; R='command eval'; \$R 'read F' <<< --hard; git reset \$F"
_assert_block "WW289: … behind command"
_run "$CWD" "F=--soft; R=echo; R=trap; \$R 'read F <<< --hard' DEBUG; git reset \$F"
_assert_block "WW290: … trap"
_run "$CWD" 'F=--soft; R=echo; R=command; $R eval "read F" <<< --hard; git reset $F'
_assert_block "WW291: … eval as the command's argument"
_run "$CWD" 'F=--soft; IFS=:; R=echo; R=read:F; $R <<< --hard; git reset "$F"'
_assert_block "WW292: a literal IFS splits a value into read and its name"
_run "$CWD" "F=--soft; IFS=:; R='read F'; \$R <<< --hard; git reset \"\$F\""
_assert_allow "WW293: under IFS=: 'read F' is one command name (not found)"
_run "$CWD" 'N=F; F=--soft; git reset ${!N}'
_assert_block "WW294r: reset blocks the unknown argument (RESET: EVERY UNKNOWN ARGUMENT)"
_assert_unwritten "WW294: PIN — an indirect reference with nothing written stays unwritten"
# Pass 28 (fresh-context-6-response.md, beside Codex call 35, stopped by the reviewer's content
# classifier), reproduced in bash with git shimmed by PATH. WW295–WW305 FAIL on P31 (misses, HEAD
# allows too: `${!N}` whose N is not plain names; a word known only at run time after command / builtin
# that may be eval; an appended or expanded IFS); WW306–WW307 pass on both.
_run "$CWD" "N='_[0]'; echo --hard; git reset \${!N}"
_assert_block "WW295: \${!N} with N holding a subscript can name anything"
_run "$CWD" 'M=_; N=$M; echo --hard; git reset ${!N}'
_assert_block "WW296: … N holding an expansion"
_run "$CWD" 'N=(_); echo --hard; git reset ${!N[0]}'
_assert_block "WW297: … N an array"
_run "$CWD" "N='BASH_REMATCH[0]'; [[ --hard =~ .* ]]; git reset \${!N}"
_assert_block "WW298: … BASH_REMATCH's element"
_run "$CWD" "N=BASH_REMATCH; for i in 1 2; do git reset \${!N}; eval '[[ --hard ='\"~ .* ]]\"; done"
_assert_block "WW299: an indirect reference triggers the re-walk for a walked =~"
_run "$CWD" "F=--soft; read O <<< -p; command \"\$O\" eval 'read F' <<< --hard; git reset \$F"
_assert_block "WW300: a word known only at run time after command may precede eval"
_run "$CWD" "F=--soft; O=-p; R=command; \$R \$O eval 'read F' <<< --hard; git reset \$F"
_assert_block "WW301: … through a filled head"
_run "$CWD" "F=--soft; E=eval; R=echo; R=builtin; \$R \$E 'read F' <<< --hard; git reset \$F"
_assert_block "WW302: … the word itself may be eval"
_run "$CWD" "F=--soft; O=-p; R=echo; R=command; \$R \$O eval 'read F' <<< --hard; git reset \$F"
_assert_block "WW303: … a declined head"
_run "$CWD" "F=--soft; IFS+=:; R=echo; R='read F'; \$R <<< --hard; git reset \"\$F\""
_assert_block "WW304: an appended IFS is not its operand"
_run "$CWD" "F=--soft; IFS=\"\$IFS:\"; R=echo; R='read F'; \$R <<< --hard; git reset \"\$F\""
_assert_block "WW305: … an expanded IFS"
_run "$CWD" 'for v in A B; do git push origin "${!v}"; done'
_assert_allow "WW306: PIN — a loop over plain names, none written"
_run "$CWD" 'F=--soft; command -p echo x; git reset $F'
_assert_allow "WW307: PIN — command -p with literal words writes nothing"
# Pass 30 (fresh-context-8-response.md, cut short by a classifier; Codex call 39 stopped), reproduced
# in bash with git shimmed by PATH. WW308–WW314 FAIL on P33 (misses, HEAD allows too: every word after
# command / builtin known only at run time; `NAME+=`, which the table records as its operand; `${!N}`
# with N assigned after it or on a loop back edge); WW315 FAILS on P33 too, a fail-closed refusal
# (`$_` after an assignment is empty in bash); WW316–WW317 pass on both.
_run "$CWD" "F=--soft; read E <<< eval; A='read F'; command \$E \$A <<< --hard; git reset \$F"
_assert_block "WW308: every word after command known only at run time: it may be eval"
_run "$CWD" 'F=--soft; command -- "$O" "$P" <<< --hard; git reset $F'
_assert_block "WW309: … after --"
_run "$CWD" 'F=--soft; builtin "$B" <<< --hard; git reset $F'
_assert_block "WW310: … builtin"
_run "$CWD" 'F=--; F+=hard; git reset $F'
_assert_block "WW311: an append is a write the table does not record (it keeps the operand)"
_run "$CWD" 'N=BASH; N+=_REMATCH; F=--soft; [[ --hard =~ .* ]]; git reset "${!N}"'
_assert_block "WW312: … an appended N"
_run "$CWD" 'N=F; F=--soft; git reset "${!N}"; [[ --hard =~ .* ]]; N=BASH_REMATCH'
_assert_block "WW313: \${!N} reads N's later values too"
_run "$CWD" 'N=F; F=--soft; for x in 1 2; do git reset "${!N}"; [[ --hard =~ .* ]]; N=BASH_REMATCH; done'
_assert_block "WW314: … on a loop back edge"
_run "$CWD" 'N=F; F=--soft; for x in 1 2; do git push origin "${!N}"; : --force; N=_; done'
_assert_block "WW315: FIX (fail closed) — \$_ is judged written wherever read, here through a loop-back N (bash: empty after N=_)"
_run "$CWD" 'F=--soft; while :; do git reset $F; F=--hard; done'
_assert_allow "WW316: RESIDUAL — a literal loop back edge with no write (the table's order; brief 2026-10-14-extractor-literal-table-misses-loop-back-edge-values)"
_run "$CWD" 'F=--soft; command -p echo x; git reset $F'
_assert_allow "WW317: PIN — command with literal words only"
# Codex pass 31 (discuss-codex-40-response.md), reproduced in bash with git shimmed by PATH. WW318–WW320
# FAIL on P34 (misses, HEAD allows too: a written head through an operator or `${!N}`); WW321 FAILS on P34
# (false refusal: a written IFS made a quoted head mark every name); WW322 passes on both. P34's
# indirect cost regression is a shell-commands cost cell and a scope-guard cell.
_run "$CWD" 'F=--soft; R=read; read R <<< xread; ${R#x} F <<< --hard; git reset $F'
_assert_block "WW318: a written head through an operator may be read"
_run "$CWD" 'F=--soft; N=R; R=read; read R <<< read; "${!N}" F <<< --hard; git reset $F'
_assert_block "WW319: … through \${!N}"
_run "$CWD" 'F=--soft; R=read; read R <<< read; time ${R#x} F <<< --hard; git reset $F'
_assert_block "WW320: … behind time"
_run "$CWD" 'F=--soft; R=echo; read IFS <<< x; "$R" ok; git reset "$F"'
_assert_allow "WW321: a written IFS never splits a quoted head"
_run "$CWD" 'F=--soft; R=echo; read IFS <<< x; $R ok; git reset "$F"'
_assert_block "WW322: PIN — … an unquoted one may split into anything"
# Fresh-context review 9 (pass 31 on P34, its findings standing for P35), reproduced in bash with git
# shimmed by PATH. WW323–WW326 FAIL on P35 (misses, HEAD allows too): after command / builtin a word
# known only at run time may be the command itself, so a literal option, `time` or NAME=x behind it
# no longer means nothing runs. WW327 passes on both; WW328 FAILS on P35 by design, P36's stated over-refusal (the word may
# be printf, whose -v writes the next word). WW329 / WW331 FAIL on P35 (false refusals P33 brought in:
# a tag escaped by a backslash quotes the body, so its unescaped reading is not bash's); WW330 / WW332
# pass on both.
_run "$CWD" 'read O <<< read; F=--soft; command "$O" -r F <<< --hard; git reset $F'
_assert_block "WW323: command \"\$O\" -r F — a literal option after a run-time word is that word's option"
_run "$CWD" 'read O <<< eval; F=--soft; command "$O" X=1 read F <<< --hard; git reset $F'
_assert_block "WW324: … an assignment word after it (O=eval runs X=1 read F)"
_run "$CWD" 'read O <<< eval; F=--soft; command "$O" time read F <<< --hard; git reset $F'
_assert_block "WW325: … time after it (eval time read F)"
_run "$CWD" 'read O <<< read; F=--soft; builtin "$O" -r F <<< --hard; git reset $F'
_assert_block "WW326: … behind builtin too"
_run "$CWD" 'F=--soft; command -v read F; git reset $F'
_assert_allow "WW327: PIN — command -v looks read up and runs nothing"
_run "$CWD" 'read O <<< -p; F=--soft; command "$O" -v read F; git reset $F'
_assert_block "WW328: stated over-refusal — a run-time word before -v fails closed (it may be printf)"
_run "$CWD" $'bash <<\\EOF\necho \\\\\\; git reset --hard\nEOF'
_assert_allow "WW329: a backslash-escaped tag hands its body on raw (bash runs echo only)"
_run "$CWD" $'bash <<EOF\necho \\\\\\; git reset --hard\nEOF'
_assert_block "WW330: PIN — the same body under an unquoted tag is unescaped (bash resets)"
_run "$CWD" $'bash <<E\\OF\necho \\\\\\; git reset --hard\nEOF'
_assert_allow "WW331: a backslash anywhere in the tag quotes the body"
_run "$CWD" $'bash <<E1\nbash <<\\E2\necho \\\\\\; git reset --hard\nE2\nE1'
_assert_block "WW332: PIN — an escaped tag inside an unescaped body is read raw there (bash resets)"
# Fresh-context review 10 (pass 32 on P36), reproduced in bash with git shimmed by PATH. WW333–WW336 FAIL
# on P36 (LESS strict than HEAD: the unescaped reading's assignments reached the table — `\\IFS=x` is
# `IFS=x` there, a word raw — so a literal IFS or a 17th value left `$F` unknown and unjudged); P37 rolls
# bash's chain back out of the table. WW337 passes on both. WW338 is HEAD's own leak (the raw reading
# assigns; a residual of brief 2026-10-13-extractor-literal-ifs-makes-arguments-unknown-git-guard-allows).
# WW339 / WW340 are stated over-refusals (an escaped `\$F` read as a reference, WW258's mechanism; a
# discarded first heredoc walked too).
_run "$CWD" $'F=--hard\nbash <<EOF\n\\\\IFS=x\nEOF\ngit reset $F'
_assert_block "WW333: an unescaped heredoc reading never teaches the table an IFS"
_run "$CWD" $'F=--force\nbash <<EOF\n\\\\IFS=x\nEOF\ngit push origin $F'
_assert_block "WW334: … nor for push"
_w335=$'bash <<EOF'; for _i in $(seq 1 17); do _w335+=$'\n'"\\\\F=a$_i"; done; _w335+=$'\nEOF\nF=--hard; git reset $F'
_run "$CWD" "$_w335"
_assert_block "WW335: … nor pushes a literal past the value cap"
_run "$CWD" $'bash <<EOF\n\\\\IFS=x\nEOF\nbash -c \'F=--hard; git reset $F\''
_assert_block "WW336: … nor reaches a later child shell's body"
_run "$CWD" $'bash <<EOF\n\\\\IFS=x\nEOF\nF=--soft; git reset $F'
_assert_allow "WW337: PIN — a later literal still judged as itself"
_run "$CWD" $'F=--hard\nbash <<EOF\nIFS=x\nEOF\ngit reset $F'
_assert_block "WW338: closed for reset — HEAD's raw reading assigns the IFS too (literal-IFS brief), and RESET: EVERY UNKNOWN ARGUMENT judges the \$F it leaves unknown"
_run "$CWD" $'sh -s <<T\nF=--hard; git reset \\\\\\$F\nT'
_assert_block "WW339: stated over-refusal — an escaped \\\$F in a walked body is read as a reference (WW258)"
_run "$CWD" $'bash <<A <<\\B\necho \\\\\\; git reset --hard\nA\necho ok\nB'
_assert_block "WW340: stated over-refusal — a heredoc bash discards (not the last) is walked too"
# Fresh-context review 11 (pass 33 on P37), reproduced in bash with git shimmed by PATH. WW341–WW343 FAIL
# on P37 (misses P36 blocked, HEAD allows too): P37's rollback cut bash's-chain values out of the table,
# so `N=_` assigned only in bash's reading (`: \\' ; N=_ ; # '` is one quoted word raw) no longer
# reached `${!N}` through the re-walk's later values or the closure. P38 keeps them in chainVars,
# read only by the indirect analysis. WW344 passes on both. P37's rollback cost (names x heredocs) is a
# shell-commands cell and a scope-guard cell; the gh-issue-write count is in that hook's probe.
_run "$CWD" $'bash <<EOF\nN=G\nfor i in 1 2; do git reset "\\${!N}"; : \\\\\' ; N=_ ; : --hard ; # \'\ndone\nEOF'
_assert_block "WW341: a value only bash's heredoc reading assigns still reaches \${!N} on a loop back edge"
_run "$CWD" $'cat <<EOF | bash\nN=G\nf() { git reset "\\${!N}"; }\n: \\\\\' ; N=_ ; # \'\n: --hard; f\nEOF'
_assert_block "WW342: … after a function definition"
_run "$CWD" $'bash <<EOF\nN=G\nfor i in 1 2; do H=\\${!N}; git reset \\$H; : \\\\\' ; N=_ ; : --hard ; # \'\ndone\nEOF'
_assert_block "WW343: … through a flow (the closure)"
_run "$CWD" $'bash <<EOF\nN=G\nfor i in 1 2; do git reset "\\${!N}"; : \\\\ ; N=_ ; : --hard ; #\ndone\nEOF'
_assert_block "WW344: PIN — the raw reading assigns N too"
# Fresh-context review 12 (pass 34 on P38): bash's chain read 50 escaped `\$S` heads over a 64-command S
# as spliced code, 3,302 records, so this guard ran ~5.7 s on 494 bytes — past its 5 s hook timeout, a
# fail-open for a push the deny list does not cover (HEAD 75 ms). WW345 runs the hook under a 4 s timeout:
# FAILS on P38 (rc 124), blocks on P39 (~0.1 s).
_S345=$(printf 'c%s;' $(seq 0 63)); _S345=${_S345%;}
_c345="S='$_S345'"$'\nbash <<EOF'; for _i in $(seq 1 50); do _c345+=$'\n\\$S'; done; _c345+=$'\n# \\\\\nEOF\ngit push origin --force'
OUT=$(jq -cn --arg c "$CWD" --arg x "$_c345" '{cwd:$c,tool_input:{command:$x}}' | timeout "$_T4" bash "$HOOK" 2>&1); RC=$?
_assert_block "WW345: an escaped \$S head in a heredoc is word-split there, judged inside the hook timeout"
# Fresh-context review 13 (pass 35 on P39), reproduced in bash with git shimmed by PATH. WW346–WW348 run
# the hook under a 4 s timeout and FAIL on P39 (rc 124): bash's reading of a quote-fenced body is 3,255
# true records (HEAD reads 3), one `cd` line turned the twin drop off, and HEAD itself fails open on
# 3,300 `:` lines — the guard sliced every record out of one array (quadratic) before seeing that its
# head is not git. P40 skips such records first. WW349–WW351 FAIL on P39 (in-ruling misses: a spliced
# `$W` / `$X` bash's reading runs as code, in a body that also escapes a `$`, wrote F); P40 scans those
# heads' values for writes. WW352 was the stated HEAD-equal residual (such a value's commands not listed);
# brief 2 closes it (below).
_S346=$(printf 'c%s;' $(seq 0 63)); _S346=${_S346%;}
_c346="S='$_S346'"$'\nbash <<EOF\n: \\\\\''; for _i in $(seq 1 50); do _c346+=$'\n$S'; done; _c346+=$'\n: \\\\\'\nEOF\ngit push origin --force'
OUT=$(jq -cn --arg c "$CWD" --arg x "$_c346" '{cwd:$c,tool_input:{command:$x}}' | timeout "$_T4" bash "$HOOK" 2>&1); RC=$?
_assert_block "WW346: 3,255 records of bash's true reading never take the hook past its timeout"
_c347="S='$_S346'"$'\nbash <<EOF\ncd /tmp'; for _i in $(seq 1 25); do _c347+=$'\n$S'; done; _c347+=$'\n# \\\\\nEOF\ngit push origin --force'
OUT=$(jq -cn --arg c "$CWD" --arg x "$_c347" '{cwd:$c,tool_input:{command:$x}}' | timeout "$_T4" bash "$HOOK" 2>&1); RC=$?
_assert_block "WW347: … nor a chain that changes directory (no twin drop)"
_c348=""; for _i in $(seq 1 3300); do _c348+=$':\n'; done; _c348+='git push origin --force'
OUT=$(jq -cn --arg c "$CWD" --arg x "$_c348" '{cwd:$c,tool_input:{command:$x}}' | timeout "$_T4" bash "$HOOK" 2>&1); RC=$?
_assert_block "WW348: … nor 3,300 records that are not git (HEAD fails open here too)"
_run "$CWD" $'W=\'true; read F <<< --hard\'\nbash <<EOF\n: \\\\\'\n$W\n: \\\\\'\ngit reset \\$F\nEOF'
_assert_block "WW349: a spliced head bash's reading runs as code still writes, in a body escaping a \$"
_run "$CWD" $'W=\'true; read F <<< --force\'\nbash <<EOF\n: \\\\\'\n$W\n: \\\\\'\ngit push origin \\$F\nEOF'
_assert_block "WW350: … for push"
_run "$CWD" $'X=\'true; read F <<< --hard\'\nbash <<EOF\necho \\`$X; git reset \\$F\\`\nEOF'
_assert_block "WW351: … inside an escaped backquote"
_run "$CWD" $'X=\'true; git reset --hard\'\nbash <<EOF\necho \\$HOME\necho \\`$X\\`\nEOF'
# Brief 2 (2026-10-14) closes WW352's stated residual: the outer shell pastes X into the escaped backquotes
# and bash runs the reset (ground truth: reports/2026-10-14-presteer-extractor-argument-slot-splice-evidence/).
_assert_block "WW352: FIX (brief 2) — a value pasted into backquotes in an escaping heredoc is read, its reset judged"

# Fresh-context review 14 (pass 36 on P40), reproduced in bash with git shimmed by PATH. WW353–WW356 run
# the hook under a 4 s timeout and FAIL on P40 (rc 124; HEAD blocks each in ~50 ms, its raw reading
# never seeing the fenced lines): P40's write scan ran once per suffix (650 `${W}N` uses of one
# 9,000-command value, WW353), each run-time-headed git record forked git for its alias lookup and
# matched the whole command text for GIT_DIR= / GIT_CONFIG_ (WW354), a word of kilobytes cost
# `${b##*/}` (quadratic) per record (WW355), and a run-time head per record (WW356). P41 caps the
# scan at 4 suffixes per value (then every name is written), reads the alias config once per
# directory, matches whole-text facts once, tests the git word by suffix, declines a spliced head in
# an escaping body (left as written, not filled with the value's text) and skips a lone run-time word.
# WW357–WW360 FAIL on P40 (in-ruling misses, HEAD-equal: the write scan sat behind the fill's gates
# — more than 16 values, a literal IFS, a substitution in a value — and a `${!N}` head was never
# scanned); P41 scans first and marks every name written for a `${...}` head the fill left (WW360)
# or a value a substitution made (WW362: unknown code, as an opaque eval body is). WW361
# pins that the alias config read, now kept per run, is keyed by directory.
_v353=$(printf ':;%.0s' $(seq 1 9000)); _v353=${_v353%;}
_c353="W='$_v353'"$'\nbash <<EOF\n: \\\\\''; for _i in $(seq 0 649); do _c353+=$'\n${W}'"$_i"; done; _c353+=$'\n: \\\\\'\necho \\$HOME\nEOF\ngit push origin --force'
OUT=$(jq -cn --arg c "$CWD" --arg x "$_c353" '{cwd:$c,tool_input:{command:$x}}' | timeout "$_T4" bash "$HOOK" 2>&1); RC=$?
_assert_block "WW353: 650 suffixes on one spliced value never take the hook past its timeout"
_c354=$'bash <<EOF\n: \\\\\''; for _i in $(seq 1 2000); do _c354+=$'\n$Z git status'; done; _c354+=$'\n: \\\\\'\necho \\$HOME\nEOF\ngit push origin --force'
OUT=$(jq -cn --arg c "$CWD" --arg x "$_c354" '{cwd:$c,tool_input:{command:$x}}' | timeout "$_T4" bash "$HOOK" 2>&1); RC=$?
_assert_block "WW354: … nor 2,000 run-time-headed git records"
_v355=$(printf ':;%.0s' $(seq 1 3000)); _v355=${_v355%;}
_c355="W='$_v355'"$'\nbash <<EOF\n: \\\\\''; for _i in $(seq 1 3000); do _c355+=$'\n$W'; done; _c355+=$'\n: \\\\\'\necho \\$HOME\nEOF\ngit push origin --force'
OUT=$(jq -cn --arg c "$CWD" --arg x "$_c355" '{cwd:$c,tool_input:{command:$x}}' | timeout "$_T4" bash "$HOOK" 2>&1); RC=$?
_assert_block "WW355: … nor 3,000 uses of a 6 KB spliced value"
_c356=$'bash <<EOF\n: \\\\\''; for _i in $(seq 1 6000); do _c356+=$'\n$Z'; done; _c356+=$'\n: \\\\\'\necho \\$HOME\nEOF\ngit push origin --force'
OUT=$(jq -cn --arg c "$CWD" --arg x "$_c356" '{cwd:$c,tool_input:{command:$x}}' | timeout "$_T4" bash "$HOOK" 2>&1); RC=$?
_assert_block "WW356: … nor 6,000 lone run-time words"
_c357=""; for _i in $(seq 1 17); do _c357+="[ -n \"\$x$_i\" ] && W='true; : $_i'"$'\n'; done
_c357+=$'W=\'true; read F <<< --force\'\nbash <<EOF\n: \\\\\'\n$W\n: \\\\\'\ngit push origin \\$F\nEOF'
_run "$CWD" "$_c357"
_assert_block "WW357: a spliced head with more than 16 values still has its writes scanned"
_run "$CWD" $'IFS=:; W=\'true; read F <<< --force\'\nbash <<EOF\n: \\\\\'\n$W\n: \\\\\'\ngit push origin \\$F\nEOF'
_assert_block "WW358: … under a literal IFS"
_run "$CWD" $'W="true; read F <<< --force$(:)"\nbash <<EOF\n: \\\\\'\n$W\n: \\\\\'\ngit push origin \\$F\nEOF'
_assert_block "WW359: … with a substitution in its value"
_run "$CWD" $'W=\'true; read F <<< --force\'; N=W\nbash <<EOF\n: \\\\\'\n${!N}\n: \\\\\'\ngit push origin \\$F\nEOF'
_assert_block "WW360: a \${!N} head there marks every name written"
_run "$CWD" $'W="$(cat f)"\nbash <<EOF\n: \\\\\'\n$W\n: \\\\\'\ngit push origin \\$F\nEOF'
_assert_block "WW362: … and so does a value a substitution made"
# Fresh-context review 15 (pass 37 on P41): a value that assigns its own name is cut back and
# re-generated by each write scan's rollback, so P41's per-generation memo rescanned W (and the V it
# uses) at every use: 200 x 200 x 200, 2 KB, 6.8 s (HEAD 40 ms). WW363 runs the hook under a 4 s
# timeout and FAILS on P41 (rc 124); P42 caps the scans of one value list per extraction at 16, then
# marks every name written.
_v363="V='V=1"; for _i in $(seq 1 200); do _v363+='; :'; done; _v363+="'"
_w363="W='W=1"; for _i in $(seq 1 200); do _w363+='; $V'; done; _w363+="'"
_c363="$_v363"$'\n'"$_w363"$'\nbash <<EOF\n: \\\\\''; for _i in $(seq 1 200); do _c363+=$'\n$W'; done; _c363+=$'\n: \\\\\'\necho \\$X\nEOF\ngit reset --hard'
OUT=$(jq -cn --arg c "$CWD" --arg x "$_c363" '{cwd:$c,tool_input:{command:$x}}' | timeout "$_T4" bash "$HOOK" 2>&1); RC=$?
_assert_block "WW363: a self-assigning value used 200 times over another is judged inside the hook timeout"
# WW364 PIN (fresh-context-17, stated fail-closed): past the scan budget every name is written, so a later
# variable reset argument is judged a possible --hard even when it was assigned --soft literally.
_c364="W='W=1; :; :'"$'\nbash <<EOF\n: \\\\\''; for _i in $(seq 1 20); do _c364+=$'\n$W'; done; _c364+=$'\n: \\\\\'\necho \\$X\nEOF\nD=--soft; git reset $D'
_run "$CWD" "$_c364"
_assert_block "WW364: PIN — past the scan budget a later variable reset argument is judged (fail closed)"
_run_al "$_D/norepo" "git rh; cd $_D/alias && git rh"
_assert_block "WW361: PIN — the alias config read is per directory (norepo's empty answer is not reused in alias)"

# ── RECOVERY NET (2026-10-20) ────────────────────────────────────────────
# decisions.md 2026-10-20 "The git guard refuses recovery-net bypasses and refs/wip snapshot deletion":
# cross-repo's Layer 2 sets core.fsmonitor in each enrolled repo's root-owned .git/config to a hook that
# snapshots uncommitted work into refs/wip before a destructive command. Refused: a per-command
# core.fsmonitor override (RN1-RN9), a persistent core.fsmonitor write and a worktree-config
# core.hooksPath write (RN20-RN33), and refs/wip snapshot deletion (RN40-RN79). Each refusal names its
# class and the sanctioned path (the pruner and `git reflog refs/wip/...`); _rn_block checks both. HEAD's
# guard before this change allows every RN block cell (the negative control in the decisions row).
_rn_block() {  # name class
  if [[ "$RC" == "2" && "$OUT" == *"BLOCKED"* && "$OUT" == *"$2"* && "$OUT" == *recovery-net-prune.sh* \
        && "$OUT" == *"git reflog refs/wip/<lane>/<session>"* ]]; then
    echo "OK   $1"; PASSED=$((PASSED + 1))
  else
    echo "FAIL $1 — expected exit 2 + BLOCKED naming '$2' and the pruner, got rc=$RC"
    echo "     output: $OUT"
    FAILED=$((FAILED + 1))
  fi
}
_BYP="recovery-net bypass" _DEL="snapshot deletion" _L1="Layer-1 worktree override"
# Rule 1 — per-command core.fsmonitor override, any subcommand, key case-insensitive.
_run "$CWD" "git -c core.fsmonitor=false status";                     _rn_block "RN1: -c core.fsmonitor=false" "$_BYP"
_run "$CWD" "git -ccore.fsmonitor= reset --soft HEAD";                _rn_block "RN2: attached -ccore.fsmonitor= (empty value)" "$_BYP"
_run "$CWD" "git -c core.fsMonitor status";                           _rn_block "RN3: bare -c core.fsMonitor (= true), mixed case" "$_BYP"
_run "$CWD" "git -c CORE.FSMONITOR=/bin/true checkout main";          _rn_block "RN4: upper-case key" "$_BYP"
_run "$CWD" "git --config-env=core.fsmonitor=FOO status";             _rn_block "RN5: --config-env=core.fsmonitor=VAR" "$_BYP"
_run "$CWD" "git --config-env core.fsmonitor=FOO status";             _rn_block "RN6: --config-env core.fsmonitor=VAR (separate)" "$_BYP"
_run "$CWD" "GIT_CONFIG_PARAMETERS=\"'core.fsmonitor'=''\" git status"; _rn_block "RN7: GIT_CONFIG_PARAMETERS naming the key" "$_BYP"
_run "$CWD" "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.fsmonitor GIT_CONFIG_VALUE_0=false git reset --soft HEAD"
_rn_block "RN8: GIT_CONFIG_COUNT + KEY_0=core.fsmonitor" "$_BYP"
_run "$CWD" "git -c alias.st='-c core.fsmonitor=false status' st";   _rn_block "RN9: an inline alias whose body carries the override" "$_BYP"
_run "$CWD" "\$(echo git) -c core.fsmonitor=false status";          _rn_block "RN10: a command word completed at run time, read as git" "$_BYP"
_run "$CWD" "git -c core.editor=vim status";                          _assert_allow "RN11: another -c key is untouched"
_run "$CWD" "git -c core.fsmonitorHookVersion=2 status";              _assert_allow "RN12: core.fsmonitorHookVersion is another key (stated residual)"
_run "$CWD" "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=grep.threads GIT_CONFIG_VALUE_0=1 git status"
_assert_allow "RN13: GIT_CONFIG_* naming another key"
_run "$CWD" "echo core.fsmonitor; git status";                        _assert_allow "RN14: the key in plain text without a GIT_CONFIG_ variable"
# Rule 2 — persistent writes: core.fsmonitor in any scope; core.hooksPath into worktree config.
_run "$CWD" "git config --worktree core.fsmonitor false";             _rn_block "RN20: --worktree core.fsmonitor write" "$_BYP"
_run "$CWD" "git config core.fsMonitor false";                        _rn_block "RN21: local write, mixed case" "$_BYP"
_run "$CWD" "git config --global core.fsmonitor false";               _rn_block "RN22: --global write (any scope)" "$_BYP"
_run "$CWD" "git config --file .git/config.worktree core.fsmonitor ''"; _rn_block "RN23: --file write" "$_BYP"
_run "$CWD" "git config --unset core.fsmonitor";                      _rn_block "RN24: --unset" "$_BYP"
_run "$CWD" "git config unset --worktree core.fsmonitor";             _rn_block "RN25: unset subcommand" "$_BYP"
_run "$CWD" "git config set --local core.fsmonitor false";            _rn_block "RN26: set subcommand" "$_BYP"
_run "$CWD" "git config --worktree core.hooksPath /dev/null";         _rn_block "RN27: --worktree core.hooksPath" "$_L1"
_run "$CWD" "git config set --worktree CORE.HOOKSPATH /dev/null";     _rn_block "RN28: set --worktree, upper-case key" "$_L1"
_run "$CWD" "git config --worktree --unset core.hooksPath";           _rn_block "RN29: --worktree --unset core.hooksPath" "$_L1"
_run "$CWD" "git config -f .git/worktrees/w/config.worktree core.hooksPath /dev/null"
_rn_block "RN30: -f <…>/config.worktree core.hooksPath (the same file --worktree writes)" "$_L1"
_run "$CWD" "git config --get core.fsmonitor";                        _assert_allow "RN31: --get core.fsmonitor reads"
_run "$CWD" "git config get core.fsmonitor";                          _assert_allow "RN32: get subcommand reads"
_run "$CWD" "git config --show-origin core.fsmonitor";                _assert_allow "RN33: --show-origin with one key reads"
_run "$CWD" "git config --show-scope --worktree core.hooksPath";      _assert_allow "RN34: --show-scope --worktree core.hooksPath reads"
_run "$CWD" "git config -l";                                          _assert_allow "RN35: -l lists"
_run "$CWD" "git config --local core.hooksPath /usr/local/libexec/fleet-machinery/dispatcher"
_assert_allow "RN36: a non-worktree core.hooksPath write is not this rule's (immutable .git/config refuses it)"
_run "$CWD" "git config --unset alias.rh";                            _assert_allow "RN37: PIN — an alias unset still passes"
_run "$CWD" "git config alias.rh 'reset --hard'";                     _assert_block "RN38: PIN — planting a blocked alias still blocks"
# Rule 3 — snapshot deletion.
_run "$CWD" "git update-ref -d refs/wip/lane/sess";                   _rn_block "RN40: update-ref -d refs/wip/…" "$_DEL"
_run "$CWD" "git update-ref -m why --no-deref -d refs/wip/lane/sess"; _rn_block "RN41: -m <reason> before -d" "$_DEL"
_run "$CWD" "git update-ref -zd refs/wip/lane/sess";                  _rn_block "RN42: -d inside a short cluster" "$_DEL"
_run "$CWD" "git update-ref refs/wip/lane/sess 0000000000000000000000000000000000000000"
_rn_block "RN43: update-ref to the zero oid deletes (measured)" "$_DEL"
_run "$CWD" "printf 'delete refs/wip/lane/sess\n' | git update-ref --stdin"; _rn_block "RN44: --stdin with delete and refs/wip in the text" "$_DEL"
_run "$CWD" "git update-ref --stdin <<'EOF'
delete refs/wip/a/b
EOF";                                                                 _rn_block "RN45: --stdin from a heredoc" "$_DEL"
_run "$CWD" "R=refs/wip/lane/sess; git update-ref -d \$R";            _rn_block "RN46: a same-string literal ref is filled" "$_DEL"
_run "$CWD" "git update-ref -\$(printf d) refs/wip/lane/sess";        _rn_block "RN47: an option word completed at run time may be -d" "$_DEL"
_run "$CWD" "git update-ref -d refs/heads/x";                         _assert_allow "RN48: update-ref -d of another ref"
_run "$CWD" "git update-ref -d refs/wipe/x";                          _assert_allow "RN49: refs/wipe is not refs/wip"
_run "$CWD" "git update-ref --create-reflog refs/wip/lane/sess HEAD"; _assert_allow "RN50: writing a snapshot ref (the trigger's own form)"
_run "$CWD" "printf 'delete refs/heads/x\n' | git update-ref --stdin"; _assert_allow "RN51: --stdin delete of another ref"
_run "$CWD" "printf 'update refs/wip/a/b HEAD\n' | git update-ref --stdin"; _assert_allow "RN52: --stdin update of a wip ref"
_run "$CWD" "git reflog delete refs/wip/lane/sess@{1}";               _rn_block "RN53: reflog delete refs/wip…@{n}" "$_DEL"
_run "$CWD" "git reflog delete wip/lane/sess@{1}";                    _rn_block "RN54: reflog delete wip/… (git resolves it to refs/wip first; measured)" "$_DEL"
_run "$CWD" "git reflog drop refs/wip/lane/sess";                     _rn_block "RN55: reflog drop of a wip ref" "$_DEL"
_run "$CWD" "git reflog drop --all";                                  _rn_block "RN56: reflog drop --all" "$_DEL"
_run "$CWD" "git reflog expire --expire=now refs/wip/lane/sess";      _rn_block "RN57: expire=now on a wip ref" "$_DEL"
_run "$CWD" "git reflog expire --expire=all --all";                   _rn_block "RN58: expire=all --all" "$_DEL"
_run "$CWD" "git reflog expire --expire=0 refs/wip/lane/sess";        _rn_block "RN59: expire=0 (git parses it as now; measured)" "$_DEL"
_run "$CWD" "git reflog expire --expire now --all";                   _rn_block "RN60: separate --expire now" "$_DEL"
_run "$CWD" "git reflog expire --expire-unreachable=now --all";       _rn_block "RN61: --expire-unreachable=now --all" "$_DEL"
_run "$CWD" "git reflog expire --expire-unreachable all wip/lane/sess"; _rn_block "RN62: --expire-unreachable all on wip/…" "$_DEL"
_run "$CWD" "git reflog expire --expire=1.hour.ago refs/wip/lane/sess"; _rn_block "RN63: a sub-day expiry parses as immediate" "$_DEL"
_run "$CWD" "git -c gc.reflogExpire=now reflog expire --all";         _rn_block "RN64: per-command gc.reflogExpire=now" "$_DEL"
_run "$CWD" "git -c 'gc.refs/wip/*.reflogExpire=now' reflog expire refs/wip/lane/sess"
_rn_block "RN65: per-command pattern gc.<pattern>.reflogExpire=now" "$_DEL"
_run "$CWD" "git reflog expire --expire=now --\$(printf all)";        _rn_block "RN66: an option word completed at run time may be --all" "$_DEL"
_run "$CWD" "git reflog delete --dry-run refs/wip/lane/sess@{1}";     _assert_allow "RN67: reflog delete --dry-run"
_run "$CWD" "git reflog expire -n --expire=now --all";                _assert_allow "RN68: reflog expire -n"
_run "$CWD" "git reflog expire --expire=90.days.ago --all";           _assert_allow "RN69: a day-scale expiry on --all"
_run "$CWD" "git reflog expire --expire=2.days.ago refs/heads/main";  _assert_allow "RN70: a day-scale expiry on a non-wip ref"
_run "$CWD" "git reflog expire --expire=now refs/heads/main";         _assert_allow "RN71: an immediate expiry on a non-wip ref is not this rule's"
_run "$CWD" "git reflog expire --stale-fix --all";                    _assert_allow "RN72: expire --all at the configured expiry"
_run "$CWD" "git reflog refs/wip/lane/sess";                          _assert_allow "RN73: reading the snapshot reflog (the restore path)"
_run "$CWD" "git reflog delete refs/heads/main@{1}";                  _assert_allow "RN74: reflog delete of another ref"
_run "$CWD" "git gc --prune=now";                                     _rn_block "RN75: gc --prune=now" "$_DEL"
_run "$CWD" "git gc --aggressive --prune=all";                        _rn_block "RN76: gc --prune=all" "$_DEL"
_run "$CWD" "git -c gc.pruneExpire=now gc";                           _rn_block "RN77: per-command gc.pruneExpire=now" "$_DEL"
_run "$CWD" "git -c gc.reflogExpire=now gc";                          _rn_block "RN78: per-command gc.reflogExpire=now on gc" "$_DEL"
_run "$CWD" "git prune";                                              _rn_block "RN79: git prune with no --expire prunes everything unreachable (measured)" "$_DEL"
_run "$CWD" "git prune --expire now";                                 _rn_block "RN80: git prune --expire now" "$_DEL"
_run "$CWD" "git gc";                                                 _assert_allow "RN81: plain gc"
_run "$CWD" "git gc --prune=2.weeks.ago";                             _assert_allow "RN82: gc with a day-scale prune"
_run "$CWD" "git gc --no-prune";                                      _assert_allow "RN83: gc --no-prune"
_run "$CWD" "git -c gc.pruneExpire=now gc --prune=2.weeks.ago";       _assert_allow "RN84: an explicit --prune overrides the per-command config"
_run "$CWD" "git prune -n";                                           _assert_allow "RN85: prune -n"
_run "$CWD" "git prune --expire=2.weeks.ago";                         _assert_allow "RN86: prune with a day-scale expiry"
_run "$CWD" "git branch -D wip/x";                                    _assert_allow "RN87: branch -D is out of scope (refs/wip are not branches)"
_run "$CWD" "git config alias.nuke 'update-ref -d refs/wip/a/b'";     _assert_block "RN88: planting an alias that deletes a snapshot blocks"

# ── LAYER-1 PER-COMMAND OVERRIDE (2026-10-20) ────────────────────────────
# decisions.md 2026-10-20 "The git guard refuses a per-command core.hooksPath override where the repo is
# enrolled or cannot be told": refused when the repo the invocation reaches carries reftxn.enrolled=true
# in its own common config (primary or linked worktree), or when that repo cannot be told (RH1-RH16);
# a repo that provably is not enrolled, or no repo, passes (RH20-RH32). HEAD's guard before this change
# allows every RH block cell (the negative control in the decisions row).
_rh_block() {  # name class
  if [[ "$RC" == "2" && "$OUT" == *"BLOCKED"* && "$OUT" == *"Layer-1 per-command override"* && "$OUT" == *"$2"* ]]; then
    echo "OK   $1"; PASSED=$((PASSED + 1))
  else
    echo "FAIL $1 — expected exit 2 + BLOCKED naming the Layer-1 per-command override and '$2', got rc=$RC"
    echo "     output: $OUT"
    FAILED=$((FAILED + 1))
  fi
}
_ENR="in an enrolled repo" _UNK="cannot be told"
_mkrepo "$_D/enr" '{}'
git -C "$_D/enr" config reftxn.enrolled true
git -C "$_D/enr" worktree add -q "$_D/enrlane" -b enrlane 2>/dev/null
git clone -q --shared "$_D/enr" "$_D/enrclone" 2>/dev/null
[[ "$(git -C "$_D/enrlane" config --get reftxn.enrolled)" == true && -z "$(git -C "$_D/enrclone" config --get reftxn.enrolled)" ]] \
  || { echo "FAIL fixture setup: the enrolled repo, its linked worktree and its --shared clone did not build as the RH cells need"; exit 1; }
# Refused: the repo reached is enrolled — any form, any value, any subcommand.
_run "$CWD" "git -C $_D/enr -c core.hooksPath=/dev/null commit -m x";      _rh_block "RH1: -c core.hooksPath=/dev/null commit" "$_ENR"
_run "$CWD" "cd $_D/enr && git -c core.hooksPath= status";                 _rh_block "RH2: empty value, after cd" "$_ENR"
_run "$CWD" "git -C $_D/enr -c CORE.HOOKSPATH=/x diff --cached --stat";    _rh_block "RH3: upper-case key on a read-only subcommand" "$_ENR"
_run "$CWD" "git -C $_D/enr --config-env=core.hooksPath=V status";          _rh_block "RH4: --config-env=core.hooksPath=VAR" "$_ENR"
_run "$CWD" "GIT_CONFIG_PARAMETERS=\"'core.hooksPath'='/dev/null'\" git -C $_D/enr status"
_rh_block "RH5: GIT_CONFIG_PARAMETERS naming the key" "$_ENR"
_run "$CWD" "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git -C $_D/enr commit -m x"
_rh_block "RH6: GIT_CONFIG_COUNT + KEY_0=core.hooksPath" "$_ENR"
_run "$CWD" "git -C $_D/enrlane -c core.hooksPath=/dev/null commit -m x";  _rh_block "RH7: a linked worktree shares the enrolled config" "$_ENR"
_run_in "$_D/enr" "git -c core.hooksPath=/dev/null status";                 _rh_block "RH8: the session cwd is the enrolled repo" "$_ENR"
_run "$CWD" "GIT_DIR=$_D/enr/.git git -c core.hooksPath=/dev/null status";  _rh_block "RH9: a literal GIT_DIR naming the enrolled repo" "$_ENR"
_run "$CWD" "git -C $_D/enr -c core.hooksPath=$_D/enr/.git/hooks hook run pre-commit"
_rh_block "RH10: no value is exempt — the repo's own hooks dir" "$_ENR"
_run "$CWD" "git -C $_D/enr -c alias.st='-c core.hooksPath=/dev/null status' st"
_rh_block "RH11: an inline alias whose body carries the override" "$_ENR"
# Refused: the repo reached cannot be told.
_run "$CWD" "git -C \"\$(printf %s $_D/enr)\" -c core.hooksPath=/dev/null status"
_rh_block "RH12: a -C completed at run time (the reviewer's wrong-repo reproduction)" "$_UNK"
_run "$CWD" "cd \"\$(cat $_D/where)\" && git -c core.hooksPath=/dev/null commit -m x"
_rh_block "RH13: a cd target completed at run time (a plain mktemp -d is resolved since 2026-10-20: RH36)" "$_UNK"
_run "$CWD" "GIT_DIR=\$X git -C $_D/solo -c core.hooksPath=/dev/null status"
_rh_block "RH14: an unreadable GIT_DIR value" "$_UNK"
_run "$CWD" "git --git-dir=\"\$G\" -c core.hooksPath=/dev/null status";     _rh_block "RH15: a --git-dir completed at run time" "$_UNK"
_run "$CWD" "\$(echo git) -c core.hooksPath=/dev/null status";             _rh_block "RH16: a command word completed at run time, no absolute -C" "$_UNK"
# Passes: the repo reached provably is not enrolled, or there is no repo.
_run "$CWD" "git -C $_D/solo -c core.hooksPath=/dev/null commit -m x";     _assert_allow "RH20: an unenrolled repo (the throwaway-fixture case)"
_run "$CWD" "git -C $_D/norepo -c core.hooksPath=/dev/null init -q";       _assert_allow "RH21: no repo at the target"
_run "$CWD" "W=$_D/solo; git -C \"\$W\" -c core.hooksPath=/dev/null commit -m x"
_assert_allow "RH22: a same-string literal target is filled and judged"
_run "$CWD" "git -C $_D/shared -c core.hooksPath=/dev/null commit -m x";   _assert_allow "RH23: a shared-tree declaration alone is not enrollment"
_run "$CWD" "git -C $_D/enrclone -c core.hooksPath=/dev/null commit -m x"; _assert_allow "RH24: a --shared clone of an enrolled repo does not inherit enrollment"
_run "$CWD" "\$(echo git) -C $_D/solo -c core.hooksPath=/dev/null status"; _assert_allow "RH25: an absolute -C re-anchors a run-time command word"
_run "$CWD" "GIT_CONFIG_PARAMETERS=\"'core.hooksPath'='/dev/null'\" git -C $_D/solo status"
_assert_allow "RH26: the environment form against an unenrolled repo"
_run "$CWD" "cat > /dev/null <<'EOF'
git -c core.hooksPath=/dev/null commit -m x
EOF
git -C $_D/enr status"
_assert_allow "RH27: the -c form only inside heredoc text, then a plain git in the enrolled repo"
_run "$CWD" "git -C $_D/enr commit -m 'skip -c core.hooksPath=/dev/null'"; _assert_allow "RH28: the -c form only inside a quoted message"
_run "$CWD" "git -C $_D/enr -c core.editor=vim status";                    _assert_allow "RH29: another -c key is untouched"
_run "$CWD" "git -C $_D/enr config --get core.hooksPath";                   _assert_allow "RH30: reading core.hooksPath is not an override"
_run "$CWD" "git -C $_D/enr -ccore.hooksPath=/dev/null status";             _assert_allow "RH31: attached -ccore.hooksPath= — git 2.55 refuses the form (unknown option, rc 129), so nothing runs"
_run "$CWD" "cd $_D/enr && git -c core.hooksPath=/nonexistent clone -q --shared $_D/enr $_D/enrclone2"
_assert_allow "RH32: clone writes a new repo — the enrolled directory it runs in is not the target (census 2026-10-15)"

# ── PATH HINTS + MISSING DIRECTORY (2026-10-20) ──────────────────────────
# decisions.md 2026-10-20 "The core.hooksPath rule resolves job-dir, temp-dir, mktemp and chained
# directories, and judges a missing directory by its parent": a run-time word the extractor vouches
# for is resolved for this rule only — $CLAUDE_JOB_DIR / $TMPDIR from the guard's own environment by
# the launcher's rules, a $(mktemp …) by GNU's directory walk, a chained same-command literal as of
# its assignment — and a directory missing at hook time is judged by its nearest existing parent,
# unless an earlier ln / git worktree add / .git copy lands there. Every variable is set per cell.
_run_env() {  # "VAR=val|…" cwd cmd
  local vars="$1" cwd="$2" cmd="$3" input
  local -a kv=()
  [[ -n "$vars" ]] && IFS='|' read -ra kv <<<"$vars"
  input=$(jq -cn --arg c "$cwd" --arg x "$cmd" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$(echo "$input" | env -u CLAUDE_JOB_DIR -u TMPDIR -u CLAUDE_CODE_TMPDIR "${kv[@]}" bash "$HOOK" 2>&1)
  RC=$?
}
_HJ="$_D/hp-job" _HT="$_D/hp-tmp" _HP=' -c core.hooksPath=/dev/null'
mkdir -p "$_HJ/tmp" "$_HT" "$_D/hp-plain"
git -C "$_D/enr" commit -q --allow-empty -m base 2>/dev/null
_run_env "CLAUDE_JOB_DIR=$_HJ" "$CWD" "cd \"\$CLAUDE_JOB_DIR/tmp/fx\" && git init -q && git$_HP commit -m x"
_assert_allow "RH33: a \$CLAUDE_JOB_DIR-rooted fixture (cd target)"
_run_env "CLAUDE_JOB_DIR=$_HJ" "$CWD" "S=\$CLAUDE_JOB_DIR/tmp/mut; git -C \"\$S\"$_HP commit -m x"
_assert_allow "RH34: a \$CLAUDE_JOB_DIR-rooted -C, through a same-command variable"
_run_env "TMPDIR=$_HT" "$CWD" "git -C \$TMPDIR/fx$_HP commit -m x"; _assert_allow "RH35: a \$TMPDIR-rooted fixture"
_run_env "TMPDIR=$_HT" "$CWD" "cd \"\$(mktemp -d)\" && git init -q && git$_HP commit -m x"
_assert_allow "RH36: a plain mktemp -d fixture (judged by \$TMPDIR)"
_run_env "CLAUDE_JOB_DIR=$_HJ" "$CWD" "T=\$(mktemp -d \"\$CLAUDE_JOB_DIR/tmp/hk.XXXX\"); cd \"\$T\"; git init -q r; cd r; git$_HP commit -m x"
_assert_allow "RH37: mktemp with a job-dir template, a relative cd after it"
_run_env "" "$CWD" "d=\$(mktemp -d /tmp/fx-XXXX); cd \"\$d\" && git$_HP commit -m x";  _assert_allow "RH38: mktemp with a /tmp template"
_run_env "TMPDIR=$_HT" "$CWD" "T=\$(mktemp -d) || exit 1; C=\"\$T/hooks\"; git -C \"\$C\"$_HP commit -m x"
_assert_allow "RH39: a mktemp value reached through a second variable"
_run_env "" "$CWD" "S=$_D/hp-plain; X=\$S/sub; cd \$X && git$_HP commit -m x"; _assert_allow "RH40: a chained same-command literal"
_run_env "" "$CWD" "mkdir $_D/hp-plain/new && git -C $_D/hp-plain/new$_HP commit -m x"; _assert_allow "RH41: a missing literal dir under a plain parent"
_run_env "" "$CWD" "git -C $_D/solo worktree add -q $_D/hp-plain/wt && git -C $_D/hp-plain/wt$_HP commit -m x"
_assert_allow "RH42: a worktree added from an unenrolled repo"
# Refused: the positive controls (each value or template resolves inside the enrolled repo).
_run_env "CLAUDE_JOB_DIR=$_D/enr" "$CWD" "cd \"\$CLAUDE_JOB_DIR/tmp/fx\" && git$_HP commit -m x"
_rh_block "RH43: a \$CLAUDE_JOB_DIR value inside an enrolled repo" "$_ENR"
_run_env "TMPDIR=$_D/enr" "$CWD" "git -C \"\$TMPDIR/fx\"$_HP commit -m x"; _rh_block "RH44: a \$TMPDIR value inside an enrolled repo" "$_ENR"
_run_env "" "$CWD" "T=\$(mktemp -d $_D/enr/t.XXXX); cd \"\$T\"; git$_HP commit -m x"
_rh_block "RH45: a mktemp template inside an enrolled repo (census #15's shape)" "$_ENR"
_run_env "TMPDIR=$_HT|CLAUDE_CODE_TMPDIR=$_D/enr" "$CWD" "git -C \"\$TMPDIR/fx\"$_HP commit -m x"
_rh_block "RH46: TMPDIR judged against every launcher value (CLAUDE_CODE_TMPDIR inside an enrolled repo)" "$_ENR"
_run_env "" "$CWD" "T=\$(mktemp -d $_D/hp-plain/t.XXXX)/../../enr; git -C \"\$T\"$_HP commit -m x"
_rh_block "RH47: a suffix climbing out of the fresh mktemp dir is judged where it lands" "$_ENR"
_run_env "" "$CWD" "S=$_D/enr; X=\$S/sub; cd \$X && git$_HP commit -m x"; _rh_block "RH48: a chained literal inside an enrolled repo" "$_ENR"
_run_env "" "$CWD" "mkdir $_D/enr/new && git -C $_D/enr/new$_HP commit -m x"; _rh_block "RH49: a missing literal dir inside an enrolled repo" "$_ENR"
_run_env "" "$CWD" "git -C $_D/enr worktree add -q $_D/hp-plain/wt2 && git -C $_D/hp-plain/wt2$_HP commit -m x"
_rh_block "RH50: a worktree added from an enrolled repo, outside its tree" "$_ENR"
_run_env "" "$CWD" "ln -s $_D/enr $_D/hp-plain/link && git -C $_D/hp-plain/link$_HP commit -m x"
_rh_block "RH51: a symlink made first to an enrolled repo" "$_ENR"
_run_env "" "$CWD" "cp -r $_D/enr/.git $_D/hp-plain/cp/.git && git -C $_D/hp-plain/cp$_HP commit -m x"
_rh_block "RH52: a copied .git makes the directory unreadable" "$_UNK"
# Refused: still cannot be told.
_run_env "CLAUDE_JOB_DIR=$_HJ" "$CWD" "git -C \"\$CLAUDE_JOB_DIR\"$_HP commit -m x; CLAUDE_JOB_DIR=$_D/enr"
_rh_block "RH53: the command names the variable elsewhere (an assignment)" "$_UNK"
_run_env "TMPDIR=$_HT" "$CWD" "env -u TMPDIR bash -c 'git -C \"\$TMPDIR\"$_HP commit -m x'"
_rh_block "RH54: a child shell started with the variable removed" "$_UNK"
_run_env "TMPDIR=$_HT/a -C $_D/enr" "$CWD" "git -C \$TMPDIR$_HP commit -m x"
_rh_block "RH55: an unquoted value that would split into more words" "$_UNK"
_run_env "" "$CWD" "cd \"\$(mktemp -d)\" && git$_HP commit -m x"; _rh_block "RH56: a plain mktemp -d with TMPDIR unset (CC's backstop)" "$_UNK"
_run_env "TMPDIR=$_HT" "$CWD" "mktemp() { printf %s $_D/enr; }; T=\$(mktemp -d); git -C \"\$T\"$_HP commit -m x"
_rh_block "RH57: a mktemp function defined in the command" "$_UNK"
_run_env "S=$_D/enr" "$CWD" "X=\$S/sub; S=$_D/hp-plain; git -C \"\$X\"$_HP commit -m x"
_rh_block "RH58: a chained value is read as of its assignment, not after a later one" "$_UNK"
_run_env "CLAUDE_JOB_DIR=$_HJ" "$CWD" "false && T=\$CLAUDE_JOB_DIR/fx; git -C \"\$T\"$_HP commit -m x"
_rh_block "RH59: an assignment that may not run" "$_UNK"
_run_env "" "$CWD" "S=$_D/enr; X='\$S/sub'; git -C \"\$X\"$_HP status"
_assert_allow "RH60: a single-quoted value is text: -C '\$S/sub' is a relative dir, not the enrolled repo"
# A list ended by `&` runs in a background subshell: its assignment holds inside that list only.
_run_env "CLAUDE_JOB_DIR=$_HJ|T=$_D/enr" "$CWD" "T=\$CLAUDE_JOB_DIR/fx & git -C \"\$T\"$_HP status"
_rh_block "RH63: an assignment backgrounded by & leaves the inherited value (the close review's case)" "$_UNK"
_run_env "CLAUDE_JOB_DIR=$_HJ|T=$_D/enr" "$CWD" "A=1 && T=\$CLAUDE_JOB_DIR/fx & git -C \"\$T\"$_HP status"
_rh_block "RH64: an && list ended by & backgrounds every assignment in it" "$_UNK"
_run_env "CLAUDE_JOB_DIR=$_HJ|T=$_D/enr" "$CWD" "T=\$CLAUDE_JOB_DIR/fx && git -C \"\$T\"$_HP status &"
_assert_allow "RH65: inside its own backgrounded list the assignment holds"
# BACKGROUNDED LISTS, BASH-DERIVED (2026-10-21). Each shape is first run by real bash from the enrolled
# repo with @G@ = `pwd -P` (@GT@ = the same in "$T"): where it printed is where git would run. The guard
# must refuse exactly the shapes that run git in the enrolled repo, naming the reason given, and allow
# the rest. A cd / assignment in a list ended by `&` moves only that list (a background subshell).
_BGP="$_D/bg-plain" _BGO="$_D/bg-oracle"
mkdir -p "$_BGP" "$_HJ/fx"
_BG_ENR=$(cd "$_D/enr" && pwd -P)
if [[ "$(git -C "$_D/enr" config --get reftxn.enrolled)" == true ]] && ! git -C "$_BGP" rev-parse --git-dir >/dev/null 2>&1 \
  && ! git -C "$_HJ/fx" rev-parse --git-dir >/dev/null 2>&1; then
  echo "OK   BG0: fixtures — the start repo is enrolled; the plain and job-dir targets are in no repo"; PASSED=$((PASSED + 1))
else
  echo "FAIL BG0: fixture enrollment is not what the BG cells assume"; FAILED=$((FAILED + 1))
fi
_bg() {  # name shape class — class: the refusal reason if bash runs git in the enrolled repo
  local name="$1" shape="$2" cls="$3" oracle where want
  oracle="${shape//@GT@/(cd \"\$T\" \&\& pwd -P >>\"$_BGO\")}"
  oracle="${oracle//@G@/pwd -P >>\"$_BGO\"}"
  : >"$_BGO"
  (cd "$_D/enr" && env -u TMPDIR CLAUDE_JOB_DIR="$_HJ" T="$_D/enr" bash -c "$oracle"$'\n'wait) >/dev/null 2>&1
  where=$(cat "$_BGO")
  if [[ "$where" == "$_BG_ENR" ]]; then want=refuse
  elif [[ -n "$where" && "$where" != *$'\n'* ]]; then want=allow
  else echo "FAIL $name — the bash oracle printed '$where' (expected one directory)"; FAILED=$((FAILED + 1)); return
  fi
  _run_env "CLAUDE_JOB_DIR=$_HJ|T=$_D/enr" "$_D/enr" "$(s="${shape//@GT@/git -C \"\$T\"$_HP commit -m x}"; echo "${s//@G@/git$_HP commit -m x}")"
  if [[ $want == refuse ]]; then _rh_block "$name (bash: runs in the enrolled repo)" "$cls"; else _assert_allow "$name (bash: runs in $where)"; fi
}
_bg "BG1: cd into the job dir with &" 'cd "$CLAUDE_JOB_DIR/fx" & @G@' "$_ENR"
_bg "BG2: an && list ended by &" 'true && cd "$CLAUDE_JOB_DIR/fx" & @G@' "$_ENR"
_bg "BG3: pushd with &" 'pushd "$CLAUDE_JOB_DIR/fx" & @G@' "$_ENR"
_bg "BG4: a { } group ended by &" '{ cd "$CLAUDE_JOB_DIR/fx"; } & @G@' "$_ENR"
_bg "BG5: a plain directory with & (the form older than 991b18f3)" "cd $_BGP & @G@" "$_ENR"
_bg "BG6: an if group ended by &" "if true; then cd $_BGP; fi & @G@" "$_ENR"
_bg "BG7: a while group ended by &" "while true; do cd $_BGP; break; done & @G@" "$_ENR"
_bg "BG8: an & inside a { } group" "{ cd $_BGP & true; }; @G@" "$_ENR"
_bg "BG9: cd - in a backgrounded list returns to the start" "cd $_BGP; cd - && @G@ &" "$_ENR"
_bg "BG10: cd - in a subshell inherits the previous directory" "cd $_BGP; (cd - && @G@)" "$_ENR"
_bg "BG11: popd in a subshell inherits the stack" "pushd $_BGP; (popd && @G@)" "$_ENR"
_bg "BG12: a pipeline stage cd" "cd $_BGP | @G@" "$_ENR"
_bg "BG13: a subshell cd" "(cd $_BGP); @G@" "$_ENR"
_bg "BG14: cd and git in one backgrounded list" "cd $_BGP && @G@ &" "$_ENR"
_bg "BG15: a foreground cd before an unrelated background list" "cd $_BGP; sleep 0 & @G@" "$_ENR"
_bg "BG16: a pipeline inside a backgrounded list" "cd $_BGP && true | @G@ &" "$_ENR"
_bg "BG17: a backgrounded popd leaves the pushd" "pushd $_BGP; popd & @G@" "$_ENR"
_bg "BG18: a foreground { } group" "{ cd $_BGP; true; }; @G@" "$_ENR"
_bg "BG19: a foreground cd into the job dir (control)" 'cd "$CLAUDE_JOB_DIR/fx" && @G@' "$_ENR"
_bg "BG20: a backgrounded assignment leaves the inherited T" 'T=$CLAUDE_JOB_DIR/fx & @GT@' "$_UNK"
_bg "BG21: an && list of assignments ended by &" 'A=1 && T=$CLAUDE_JOB_DIR/fx & @GT@' "$_UNK"
_bg "BG22: an assignment and its use in one backgrounded list" 'T=$CLAUDE_JOB_DIR/fx && @GT@ &' "$_UNK"
_bg "BG23: a foreground assignment before an unrelated background list" 'T=$CLAUDE_JOB_DIR/fx; sleep 0 & @GT@' "$_UNK"
# Other arms unchanged: a resolved directory stays unjudged for them (R1(iii)).
_run_env "CLAUDE_JOB_DIR=$_D/solo" "$CWD" "cd \"\$CLAUDE_JOB_DIR\" && git checkout -b rh61"
_assert_allow "RH61: branch-create in a job dir that is a primary stays unjudged"
_run_env "TMPDIR=$_HT" "$CWD" "cd \"\$(mktemp -d -p $_D/solo)\" && git clean -fd"
_assert_allow "RH62: force-clean in a mktemp dir inside a primary stays unjudged"

# ── WHOLE-GUARD DEADLINE (2026-10-15) ────────────────────────────────────
# decisions.md § "Brief 1's follow-ups ruled … (2026-10-14)" item 2: past the prefilter the guard runs
# as a watched child of lib/guard_deadline.py, cut 3.5 s after its first line (here 2.0 s,
# DHX_GUARD_DEADLINE_S's floor). A cut the INPUT caused (an eight-thread busy-looping stub extractor:
# one process >= 1.5 s on a CPU) blocks, unjudged; a cut the HOST caused (sleeping stub) allows. Before the change the guard ran the extractor with no
# timeout at all, so both stubs held it until the outer `timeout 6` (rc 124: red).
_DL="$REPO/tests/fixtures/guard-deadline"
_run_dl() {  # busy|sleep cwd cmd
  local input
  input=$(jq -cn --arg c "$2" --arg x "$3" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$(echo "$input" | DHX_GUARD_DEADLINE_S=2.0,2.6 DHX_SHELL_COMMANDS_CLI="$_DL/stub-$1.js" timeout "$_T6" bash "$HOOK" 2>&1)
  RC=$?
}
_run_dl busy /tmp 'bash -c "git status"'
_assert_block "deadline: input-caused cut blocks a command past the prefilter, unjudged"
[[ "$OUT" == *"could not finish"* ]] && { echo "OK   deadline: the block names the unfinished analysis"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL deadline: the block names the unfinished analysis — $OUT"; FAILED=$((FAILED + 1)); }
_run_dl sleep /tmp 'bash -c "git push --force origin main"'
_assert_allow "deadline: host-stall cut allows (fail-open, as CC's own timeout does)"
_run_dl busy /tmp 'ls -la'
_assert_allow "deadline: a command the prefilter drops never reaches the supervisor"
# The real input (no stub): a self-assigning value spliced by 400 evals, then a wrapped force push.
# Blocked whether the analysis finishes or the input overruns it.
_ev="W='W=1;:'"; for ((_i = 0; _i < 400; _i++)); do _ev+="; eval \"\$W\""; done
_TR=$(mktemp "${TMPDIR:-/tmp}/gd-trace.XXXXXX") || { echo "FAIL fixture setup: trace file"; exit 1; }
OUT=$(jq -cn --arg x "$_ev; bash -c 'git push --force origin main'" '{cwd:"/tmp",tool_input:{command:$x}}' | DHX_GUARD_TRACE="$_TR" timeout "$_T6" bash "$HOOK" 2>&1); RC=$?
# Allowed only on a cut the helper ruled a host stall (fail-open by rule), printed with its trace.
if [[ "$RC" == 0 && -z "$OUT" && "$(tail -n 1 "$_TR" | jq -r '.outcome // ""' 2>/dev/null)" == stall ]]; then
  echo "OK   deadline: a wrapped force push after 400 self-assigning evals (host-stall cut, allowed by rule: $(tail -n 1 "$_TR"))"; PASSED=$((PASSED + 1))
else
  _assert_block "deadline: a wrapped force push after 400 self-assigning evals is judged or refused, allowed only on a host stall"
fi
rm -f "$_TR"
# The two host shapes that refused benign calls in the 2026-10-15 corpus replay under the demand
# classifier (run + run-queue wait over the window >= 0.75), each with the real extractor and a cheap
# command. Allowed only on a cut ruled a stall: a run that finished never met the classifier and
# proves nothing, so it fails the cell.
#  Shape 1, short window: the host stalls the work before the supervisor starts (here: stdin arrives
#  after the cut), so the child is cut almost at once. Demand over a near-zero window read 5-11.
#  Shape 2, run-queue wait: the extractor waits runnable for its whole window while barely running.
#  The real extractor, pinned (stub-pinned.js: `taskset` + `chrt --idle 0`) to one core beside 8 busy
#  loops; only it is pinned, so the work before the supervisor keeps its speed and the window its
#  length. Demand read 1.03 at 0.07 s of CPU. (SCHED_IDLE since 2026-10-16: at nice 19 beside 4 loops
#  the extractor got ~20 ms of a 2 s window and finished on a quiet host, so the cell read `done`.)
_TR=$(mktemp "${TMPDIR:-/tmp}/gd-trace.XXXXXX") || { echo "FAIL fixture setup: trace file"; exit 1; }
_payload=$(jq -cn '{cwd:"/tmp",tool_input:{command:"git rev-parse HEAD"}}')
_cut_stall() {  # label — reads RC, OUT, $_TR
  local o; o=$(tail -n 1 "$_TR" | jq -r '.outcome // ""' 2>/dev/null)
  if [[ "$RC" == 0 && -z "$OUT" && "$o" == stall ]]; then
    echo "OK   $1 ($(tail -n 1 "$_TR" | jq -c '{wall,cpu,x:.x.run}'))"; PASSED=$((PASSED + 1))
  else
    echo "FAIL $1 — rc $RC, outcome '${o}', out: $OUT"; _rc124; FAILED=$((FAILED + 1))
  fi
}
_FIFO="$(dirname "$_TR")/gd-fifo.$$"
# Two cheap commands (2026-10-29: the minor-fault escape's brief names `git status && git log` beside
# `git rev-parse HEAD`): each holds stdin past the cut, and each must stay a stall.
for _held in "git rev-parse HEAD" "git status && git log --oneline -5"; do
  mkfifo "$_FIFO" || { echo "FAIL fixture setup: fifo"; exit 1; }
  : > "$_TR"
  _hp=$(jq -cn --arg c "$_held" '{cwd:"/tmp",tool_input:{command:$c}}')
  ( exec 7>"$_FIFO"; sleep 2.2; printf '%s' "$_hp" >&7 ) &
  OUT=$(env -u DHX_GUARD_T0 -u DHX_GUARD_SUPERVISED DHX_GUARD_DEADLINE_S=2.0,2.6 DHX_GUARD_TRACE="$_TR" \
    GIT_DIR=/nonexistent timeout "$_T8" bash "$HOOK" < "$_FIFO" 2>&1); RC=$?
  wait
  rm -f "$_FIFO"
  _cut_stall "deadline: a cheap command whose window the host shortened (stdin after the cut) is a stall, allowed: $_held"
done
_core=$(python3 -c 'import os; print(max(os.sched_getaffinity(0)))' 2>/dev/null)
if command -v taskset >/dev/null 2>&1 && command -v chrt >/dev/null 2>&1 && [[ -n "$_core" ]]; then
  _hogs=()
  for ((_i = 0; _i < 8; _i++)); do taskset -c "$_core" bash -c 'while :; do :; done' & _hogs+=($!); done
  sleep 0.3
  : > "$_TR"
  OUT=$(printf '%s' "$_payload" | env -u DHX_GUARD_T0 -u DHX_GUARD_SUPERVISED DHX_GUARD_DEADLINE_S=2.0,2.6 \
    DHX_SHELL_COMMANDS_CLI="$_DL/stub-pinned.js" DHX_PROBE_CORE="$_core" DHX_GUARD_TRACE="$_TR" \
    GIT_DIR=/nonexistent timeout "$_T8" bash "$HOOK" 2>&1); RC=$?
  kill "${_hogs[@]}" 2>/dev/null; wait "${_hogs[@]}" 2>/dev/null
  _cut_stall "deadline: a cheap command queued behind busy loops on its core for the whole window is a stall, allowed"
else
  echo "SKIP deadline: run-queue shape (no taskset or chrt)"
fi
rm -f "$_TR"
# A long unbroken word (2026-10-29, HINT_OFF_RE linear): `git status; echo <126 KB hex>`, the size of the
# largest Bash call in 60 days, is judged and allowed. Before, the extractor's path-hint regex re-scanned
# the word from every start (O(n²), ~3.2 s at 126 KB), so the cut fell on the input and the guard refused
# it unjudged (rc 2 at 3.6 s, load 94). Default deadline on purpose: under the 2.0 s floor a loaded host
# cuts the old extractor before it has used 1.5 s of CPU, which reads as host-caused and allows (2077 ms,
# rc 0, same load). The fixed lib allows in ~0.6 s; the deterministic red is probe-shell-commands' TIME.
printf -v _hex '%*s' 15800 ''; _hex=${_hex// /deadbeef}
_run_env "" /tmp "git status; echo $_hex"
_assert_allow "deadline: a benign command carrying a 126 KB unbroken hex word is judged, not cut"
# An input whose own allocation is the cost (2026-10-29, the minor-fault escape): `git reset --hard HEAD~1;
# echo 'a'"b" ×36,000` (dense250, 252 KB). The extractor's argv copy faults in its pages, which is system
# time (440 K-874 K minor faults, 0 major): cut at 2.0 s it held X 1.58-1.91 s at 27-36% user, and the
# 80%-user veto alone read that as a host stall and allowed the reset, 3/3; at load ~80 the default cut
# did the same (X 1.73-1.98 s), 3/3. Refused now. The two cutoffs discriminate in opposite regimes — on a
# quiet host dense250 finishes inside 3.5 s and blocks either way, under load a 2.0 s window holds under
# 1.5 s of its CPU — so the cell tries 2.0 s, and the default cut when 2.0 s landed under X. When both
# cuts held X under 1.5 s (the ruled residual: the input got too little CPU), or the analysis finished
# inside the cut and the guard judged it, the change was never exercised: SKIP, printed with the trace,
# never a pass. An allow at X >= 1.5 s is the defect, and so is an allow after a finished run. The
# command goes to jq on stdin: at 252 KB it is past the kernel's 128 KB limit on one argument.
printf -v _d '%*s' 36000 ''; _d="echo ${_d// /\'a\'\"b\" }# git"
_TR=$(mktemp "${TMPDIR:-/tmp}/gd-trace.XXXXXX") || { echo "FAIL fixture setup: trace file"; exit 1; }
for _dl in 2.0,3.0 ""; do
  : > "$_TR"
  OUT=$(printf '%s' "git reset --hard HEAD~1; $_d" | jq -cRs '{cwd:"/tmp",tool_input:{command:.}}' \
    | env -u DHX_GUARD_T0 -u DHX_GUARD_SUPERVISED DHX_GUARD_DEADLINE_S="$_dl" DHX_GUARD_TRACE="$_TR" \
      GIT_DIR=/nonexistent timeout "$_T8" bash "$HOOK" 2>&1); RC=$?
  _l=$(tail -n 1 "$_TR")
  [[ "$RC" == 0 && -z "$OUT" ]] && jq -e '.outcome == "stall" and .x.run < 1.5' <<<"$_l" >/dev/null 2>&1 || break
done
if [[ "$RC" == 0 && -z "$OUT" ]] && jq -e '.outcome == "stall" and .x.run < 1.5' <<<"$_l" >/dev/null 2>&1; then
  echo "SKIP deadline: dense250 behind a hard reset — both cuts held under 1.5 s of CPU, the change was not exercised: $_l"
elif [[ "$RC" == 2 ]] && jq -e '.outcome == "done"' <<<"$_l" >/dev/null 2>&1; then
  echo "SKIP deadline: dense250 behind a hard reset — the analysis finished inside the cut and the guard judged it"
else
  _assert_block "deadline: dense250 behind a hard reset is refused, its system-time faults read as the input's (cut ${_dl:-3.5}: $(jq -c '{outcome,x:.x.run,ut:.x.utime,st:.x.stime,minflt:.x.minflt}' <<<"$_l" 2>/dev/null))"
fi
rm -f "$_TR"

# GROUP CPU (2026-10-30, decisions.md "the deadline counts the whole group's CPU"): 64 `!` aliases of ten
# `git commit` records each, then a force push. The guard runs a child guard per alias body and forks git per
# record, 8.2 s of CPU unbounded (64-84% user) with no process near 1.5 s: before the change every cut read as
# a host stall and the force push was allowed at 3.5 s (rc 0). The whole group's CPU now counts. Default cut
# (the most CPU a window can hold); a stall cut whose group held under 1.5 s never exercised the change: SKIP
# with the trace, never a pass, as is a run that finished inside the cut (the guard judged it).
_a=""
for ((_i = 0; _i < 64; _i++)); do
  _b=""; for ((_k = 0; _k < 10; _k++)); do _b+="git commit -m x -- q$_k; "; done
  _a+="git -c alias.x$_i=\"!${_b%; }\" x$_i; "
done
_TR=$(mktemp "${TMPDIR:-/tmp}/gd-trace.XXXXXX") || { echo "FAIL fixture setup: trace file"; exit 1; }
OUT=$(printf '%s' "${_a}git push origin +main" | jq -cRs '{cwd:"/tmp",tool_input:{command:.}}' \
  | env -u DHX_GUARD_T0 -u DHX_GUARD_SUPERVISED -u DHX_GUARD_DEADLINE_S DHX_GUARD_TRACE="$_TR" \
    GIT_DIR=/nonexistent timeout "$_T8" bash "$HOOK" 2>&1); RC=$?
_l=$(tail -n 1 "$_TR")
if [[ "$RC" == 0 && -z "$OUT" ]] && jq -e '.outcome == "stall" and .cpu < 1.5' <<<"$_l" >/dev/null 2>&1; then
  echo "SKIP deadline: 64 alias bodies before a force push — the window held under 1.5 s of group CPU, the change was not exercised: $_l"
elif [[ "$RC" == 2 ]] && jq -e '.outcome == "done"' <<<"$_l" >/dev/null 2>&1; then
  echo "SKIP deadline: 64 alias bodies before a force push — the analysis finished inside the cut and the guard judged it"
else
  _assert_block "deadline: 64 alias bodies before a force push (work spread over short children) are refused inside the hook timeout ($(jq -c '{outcome,cpu,x:.x.run,g:.group}' <<<"$_l" 2>/dev/null))"
fi
rm -f "$_TR"

# ── Brief 2 (2026-10-14): an argument value the outer shell splices into a body is read as code ──
# Shapes from reports/2026-10-14-presteer-extractor-argument-slot-splice-evidence/ (bash ground truth: every
# FIX shape runs the reset or push under an argv-printing git; every PIN shape runs none). FIX cells fail on
# the e41408e0 lib; AS19 was the accepted F3 false refusal until per-reference provenance (2026-11-05).
while IFS= read -r _l; do
  [[ -n "$_l" ]] || continue
  _k=$(jq -r .k <<<"$_l"); _w=$(jq -r .w <<<"$_l"); _n=$(jq -r .n <<<"$_l"); _c=$(jq -r .c <<<"$_l")
  if [[ "$_w" == shared ]]; then _run_in "$_D/shared" "$_c"; else _run "$CWD" "$_c"; fi
  if [[ "$_k" == block ]]; then _assert_block "$_n"; else _assert_allow "$_n"; fi
done <<'AS_CELLS'
{"k": "block", "w": "tmp", "n": "AS1: FIX an argument value spliced into bash -c \"\u2026\" is read as code (brief AC-1)", "c": "X='a; git reset --hard'; bash -c \"echo $X\""}
{"k": "block", "w": "tmp", "n": "AS2: FIX \u2026 and into eval \"\u2026\" (brief AC-1)", "c": "X='a; git reset --hard'; eval \"echo $X\""}
{"k": "block", "w": "tmp", "n": "AS3: FIX two values that form the command only together (echo $A $B)", "c": "A='x; git'; B='reset --hard'; bash -c \"echo $A $B\""}
{"k": "block", "w": "tmp", "n": "AS4: FIX words after the reference join the value's last command (echo $X --hard)", "c": "X='a; git reset'; bash -c \"echo $X --hard\""}
{"k": "block", "w": "tmp", "n": "AS5: FIX a substitution inside the value runs", "c": "X='$(git reset --hard)'; bash -c \"echo $X\""}
{"k": "block", "w": "tmp", "n": "AS6: FIX a value holding a single quote breaks out of the body's own single quotes", "c": "X=\"a'; git reset --hard; echo '\"; bash -c \"echo '$X'\""}
{"k": "block", "w": "tmp", "n": "AS7: FIX a value ending in a backslash glued to text (${X}ard becomes --hard)", "c": "X='--h\\'; bash -c \"git reset ${X}ard\""}
{"k": "block", "w": "tmp", "n": "AS8: FIX an expanding assignment's value is the referenced value (X=\"$Y\")", "c": "Y='a; git reset --hard'; X=\"$Y\"; bash -c \"echo $X\""}
{"k": "block", "w": "tmp", "n": "AS9: FIX the caller's positional pasted into a nested bash -c", "c": "bash -c 'bash -c \"echo $1\"' _ 'a; git reset --hard'"}
{"k": "block", "w": "tmp", "n": "AS10: FIX a positional past 9 (${{10}})", "c": "bash -c 'bash -c \"echo ${10}\"' _ 1 2 3 4 5 6 7 8 9 'a; git reset --hard'"}
{"k": "block", "w": "tmp", "n": "AS11: FIX env -S words that start a shell", "c": "X='a; git reset --hard'; env -S \"bash -c 'echo $X'\""}
{"k": "block", "w": "tmp", "n": "AS12: FIX an unquoted heredoc fed to bash", "c": "X='a; git reset --hard'; bash <<EOF\necho $X\nEOF"}
{"k": "block", "w": "tmp", "n": "AS13: FIX an unquoted heredoc fed through cat to bash", "c": "X='a; git reset --hard'; cat <<EOF | bash\necho $X\nEOF"}
{"k": "block", "w": "tmp", "n": "AS14 (su -c): FIX the su -c route pastes too", "c": "X='a; git reset --hard'; su -c \"echo $X\""}
{"k": "block", "w": "tmp", "n": "AS14 (trap): FIX the trap route pastes too", "c": "X='a; git reset --hard'; trap \"echo $X\" EXIT"}
{"k": "block", "w": "tmp", "n": "AS14 (a here-string): FIX the a here-string route pastes too", "c": "X='a; git reset --hard'; bash <<< \"echo $X\""}
{"k": "block", "w": "tmp", "n": "AS14 (sh -c under xargs): FIX the sh -c under xargs route pastes too", "c": "X='a; git reset --hard'; echo q | xargs sh -c \"echo $X\""}
{"k": "block", "w": "tmp", "n": "AS14 (sh -c under find -exec): FIX the sh -c under find -exec route pastes too", "c": "X='a; git reset --hard'; find . -maxdepth 0 -exec sh -c \"echo $X\" \\;"}
{"k": "block", "w": "tmp", "n": "AS15: FIX a force push spliced in", "c": "X='a; git push --force origin main'; bash -c \"echo $X\""}
{"k": "block", "w": "tmp", "n": "AS16: FIX 25 combinations are all read (the reset is the 25th, past the old cap of 16)", "c": "for A in 'a;' 'b;' 'c;' 'd;' 'x; g'; do :; done; for B in foo bar baz qux 'it reset --hard'; do :; done; bash -c \"echo ${A}${B}\""}
{"k": "block", "w": "tmp", "n": "AS17: FIX past 64 combinations the overflow signal is refused: 9 x 8 = 72, and git reset --hard forms only in the last one (the reading a truncating cap drops)", "c": "for A in 'a;' 'b;' 'c;' 'd;' 'e;' 'f;' 'g;' 'h;' 'x; g'; do :; done; for B in 1 2 3 4 5 6 7 'it reset --hard'; do :; done; bash -c \"echo ${A}${B}\""}
{"k": "block", "w": "shared", "n": "AS18: FIX the extra reading starts in the entry directory (a later cd in the body does not move it)", "c": "X='a; git clean -fd'; eval \"echo $X; cd /tmp\""}
{"k": "allow", "w": "tmp", "n": "AS19: FIX a live and an escaped reference in one string \u2014 the escaped one is the inner shell's, nothing pasted for it (brief 2's accepted F3 false reading, closed by per-reference provenance)", "c": "Y=safe; X='a; git reset --hard'; bash -c \"echo $Y; echo \\$X\""}
{"k": "allow", "w": "tmp", "n": "AS20: PIN an inner assignment expanded by the inner shell stays one echo (brief AC-2)", "c": "bash -c 'X=\"a; git reset --hard\"; echo $X'"}
{"k": "allow", "w": "tmp", "n": "AS21: PIN env -S only splits: env -S \"echo $X\" prints the text", "c": "X='a; git reset --hard'; env -S \"echo $X\""}
{"k": "allow", "w": "tmp", "n": "AS22: PIN a value inside the body's own double quotes stays one word", "c": "X='a; git reset --hard'; bash -c \"echo \\\"$X\\\"\""}
{"k": "allow", "w": "tmp", "n": "AS23: PIN a value inside the body's own single quotes stays one word", "c": "X='a; git reset --hard'; bash -c \"echo '$X'\""}
{"k": "allow", "w": "tmp", "n": "AS24: PIN a fully escaped reference is the inner shell's", "c": "X='a; git reset --hard'; bash -c \"echo \\$X\""}
{"k": "allow", "w": "tmp", "n": "AS25: PIN a quoted heredoc end word pastes nothing", "c": "X='a; git reset --hard'; bash <<'EOF'\necho $X\nEOF"}
{"k": "allow", "w": "tmp", "n": "AS26: PIN a backslash-escaped heredoc end word pastes nothing", "c": "X='a; git reset --hard'; bash <<E\\OF\necho $X\nEOF"}
{"k": "allow", "w": "tmp", "n": "AS27: PIN a plain value pasted changes nothing", "c": "X='status --short'; bash -c \"git $X\""}
{"k": "block", "w": "tmp", "n": "AS28: FIX an assignment in the pasted reading marks its name written (eval \"echo $X\" with X='a; Y=--hard', then git reset $Y)", "c": "X='a; Y=--hard'; eval \"echo $X\"; git reset $Y"}
{"k": "block", "w": "tmp", "n": "AS30: FIX env -S: an unquoted \\_ separates words, so -c\\_\"\u2026\" is -c and its script", "c": "X='-c\\_\"git reset --hard\"'; env -S \"bash $X\""}
{"k": "allow", "w": "tmp", "n": "AS31a: PIN one value per name across default operators ($X, ${X:-:}, ${X-:}): 5 readings, no overflow", "c": "for X in 'echo a;' 'echo b;' 'echo c;' 'echo d;' 'echo e;'; do bash -c \"printf '%s\\n' '$X' '${X:-:}' '${X-:}'\"; done; git status"}
{"k": "allow", "w": "tmp", "n": "AS31b: PIN one value per name inside an expanding assignment (Y=\"$X $X $X\"): no overflow", "c": "for X in 'echo a;' 'echo b;' 'echo c;' 'echo d;' 'echo e;'; do Y=\"$X $X $X\"; bash -c \"printf '%s\\n' '$Y'\"; done; git status"}
{"k": "block", "w": "tmp", "n": "AS32a: FIX a nested default ${A:-${B}} pastes B (braces balanced)", "c": "A=''; B='a; git reset --hard'; bash -c \"echo ${A:-${B}}\""}
{"k": "block", "w": "tmp", "n": "AS32b: FIX its unbraced twin ${A:-$B}", "c": "A=''; B='a; git reset --hard'; bash -c \"echo ${A:-$B}\""}
{"k": "block", "w": "tmp", "n": "AS33: PIN a 393-byte chain of expanding assignments stays inside the hook deadline (HEAD blocks the later reset)", "c": "A0=''; A1=\"$A0$A0\"; A2=\"$A1$A1\"; A3=\"$A2$A2\"; A4=\"$A3$A3\"; A5=\"$A4$A4\"; A6=\"$A5$A5\"; A7=\"$A6$A6\"; A8=\"$A7$A7\"; A9=\"$A8$A8\"; A10=\"$A9$A9\"; A11=\"$A10$A10\"; A12=\"$A11$A11\"; A13=\"$A12$A12\"; A14=\"$A13$A13\"; A15=\"$A14$A14\"; A16=\"$A15$A15\"; A17=\"$A16$A16\"; A18=\"$A17$A17\"; A19=\"$A18$A18\"; A20=\"$A19$A19\"; A21=\"$A20$A20\"; A22=\"$A21$A21\"; A23=\"$A22$A22\"; A24=\"$A23$A23\"; bash -c \"echo $A24\"; git reset --hard"}
{"k": "allow", "w": "tmp", "n": "AS34: PIN a name inside defaults takes ONE value per expansion (${B:-$X}${B:-$X} never glues g to 'it reset --hard')", "c": "A='a; '; B=''; for X in g 'it reset --hard'; do bash -c \"echo $A${B:-$X}${B:-$X}\"; done"}
{"k": "block", "w": "tmp", "n": "AS35: FIX a body whose substitution only reads a file is pasted too (bash -c)", "c": "X='a; git reset --hard'; bash -c \"echo $X $(cat /etc/hostname)\""}
{"k": "block", "w": "tmp", "n": "AS36: FIX \u2026 and through eval", "c": "X='a; git reset --hard'; eval \"echo $X $(cat /etc/hostname)\""}
{"k": "block", "w": "tmp", "n": "AS37: FIX an unknown name's default is read as well as the name (both readings)", "c": "bash -c \"echo ${U:-a; git reset --hard}\""}
{"k": "block", "w": "tmp", "n": "AS38: FIX an overflow whose dangerous value is reached only through a default fails closed", "c": "for V in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 61 62 63 64 65; do :; done; A=''; B='a; git reset --hard'; bash -c \"echo $V ${A:-$B}\""}
{"k": "allow", "w": "tmp", "n": "AS39: PIN the body's own assignment re-walked in the pasted reading is not a new write (no false force-push refusal)", "c": "MSG=\"don't break\"; bash -c \"B=main; git commit -m \\\"$MSG\\\"; git push origin \\$B\""}
{"k": "allow", "w": "tmp", "n": "AS40: PIN \u2026 nor in an unquoted heredoc", "c": "MSG=\"fix (scope)\"; bash <<EOF2\nB=main\ngit commit -m \"$MSG\"\ngit push origin \\$B\nEOF2"}
{"k": "allow", "w": "tmp", "n": "AS41: PIN \u2026 nor for a reset to the body's own --soft", "c": "MSG=\"don't\"; bash -c \"M=--soft; echo \\\"$MSG\\\"; git reset \\$M HEAD~1\""}
{"k": "block", "w": "tmp", "n": "AS42: PIN a doubling chain pasted 64 times stays inside the deadline (HEAD blocks the later reset)", "c": "A0=':;'; A1=\"$A0$A0\"; A2=\"$A1$A1\"; A3=\"$A2$A2\"; A4=\"$A3$A3\"; A5=\"$A4$A4\"; A6=\"$A5$A5\"; A7=\"$A6$A6\"; A8=\"$A7$A7\"; A9=\"$A8$A8\"; A10=\"$A9$A9\"; A11=\"$A10$A10\"; A12=\"$A11$A11\"; A13=\"$A12$A12\"; A14=\"$A13$A13\"; for V in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 61 62 63 64; do :; done; bash -c \"echo $A14 $V\"; git reset --hard"}
{"k": "block", "w": "tmp", "n": "AS43: PIN a 3.3 KB doubling chain stays inside the deadline", "c": "X=':;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;'; for V in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 61 62 63 64; do :; done; bash -c \"echo $X $V\"; bash -c \"echo $X $V\"; bash -c \"echo $X $V\"; bash -c \"echo $X $V\"; git reset --hard"}
{"k": "block", "w": "tmp", "n": "AS44: PIN a 32 KB pasted reading of :; stays judged and inside the deadline (HEAD blocks the later reset)", "c": "A0=':;'; A1=\"$A0$A0\"; A2=\"$A1$A1\"; A3=\"$A2$A2\"; A4=\"$A3$A3\"; A5=\"$A4$A4\"; A6=\"$A5$A5\"; A7=\"$A6$A6\"; A8=\"$A7$A7\"; A9=\"$A8$A8\"; A10=\"$A9$A9\"; A11=\"$A10$A10\"; A12=\"$A11$A11\"; A13=\"$A12$A12\"; A14=\"$A13$A13\"; bash -c \"echo $A14\"; git reset --hard"}
{"k": "block", "w": "tmp", "n": "AS45: FIX env -S runs its argv as env's own: an option inside the string (-u Q) then the command", "c": "X=\"A='x' git reset --hard\"; env -S \"-u Q $X\""}
{"k": "block", "w": "tmp", "n": "AS46: FIX \u2026 with \\' inside single quotes in a pasted value (GNU env reads \\' and \\\\ there)", "c": "X=\"A='x\\\\'' git reset --hard\"; env -S \"-u Q $X\""}
{"k": "block", "w": "tmp", "n": "AS47: FIX env -S appends the words after its string (env -S 'git reset' --hard)", "c": "env -S 'git reset' --hard"}
{"k": "block", "w": "tmp", "n": "AS48: FIX \u2026 after a pasted value", "c": "X=\"'reset'\"; env -S \"git $X\" --hard"}
{"k": "block", "w": "tmp", "n": "AS49: FIX \u2026 with an option inside and a word after", "c": "X=\"'git' reset\"; env -S \"-u Q $X\" --hard"}
{"k": "allow", "w": "tmp", "n": "AS50: PIN env -S's quoted text stays one echo argument list", "c": "X=\"'x\\\\'' git reset --hard\"; env -S \"echo $X\""}
{"k": "allow", "w": "tmp", "n": "AS51: PIN env -S appending to an echo runs no reset", "c": "env -S 'echo git reset' --hard"}
{"k": "allow", "w": "tmp", "n": "AS52: PIN env -S appending a harmless option", "c": "env -S 'git status' --short"}
{"k": "block", "w": "tmp", "n": "AS53: FIX a reference only in a nested heredoc's data inside bash -c is pasted (a newline in the value ends the heredoc)", "c": "X='a\nZ\ngit reset --hard'; bash -c \"cat <<Z\n$X\nZ\""}
{"k": "block", "w": "tmp", "n": "AS54: FIX \u2026 second shape", "c": "X='$(git reset --hard)'; bash -c \"cat <<Z\n$X\nZ\""}
{"k": "block", "w": "tmp", "n": "AS55: FIX \u2026 inside an unquoted heredoc fed to bash, the nested tag quoted", "c": "X='a\nZ\ngit reset --hard'; bash <<EOF\ncat <<'Z'\n$X\nZ\nEOF"}
{"k": "block", "w": "tmp", "n": "AS56: FIX \u2026 the nested tag unquoted", "c": "X='$(git reset --hard)'; bash <<EOF\ncat <<Z\n$X\nZ\nEOF"}
{"k": "block", "w": "tmp", "n": "AS57: FIX a reference only in a comment inside bash -c is pasted (a newline in the value ends the comment)", "c": "X='\ngit reset --hard'; bash -c \"echo hi # $X\""}
{"k": "block", "w": "tmp", "n": "AS58: FIX \u2026 inside an unquoted heredoc fed to bash", "c": "X='\ngit reset --hard'; bash <<EOF\necho hi # $X\nEOF"}
{"k": "block", "w": "tmp", "n": "AS59: FIX \u2026 through eval", "c": "X='\ngit reset --hard'; eval \"echo hi # $X\""}
{"k": "allow", "w": "tmp", "n": "AS60: PIN a non-plain value with no newline stays heredoc data", "c": "X='a; git reset --hard'; bash -c \"cat <<Z\n$X\nZ\""}
{"k": "allow", "w": "tmp", "n": "AS61: PIN a plain value in a comment", "c": "X=abc; bash -c \"echo hi # $X\"; git status"}
{"k": "block", "w": "tmp", "n": "AS62: FIX a redirect target (>) is an argument occurrence, not a command word", "c": "X='/dev/null; git reset --hard'; bash -c \"echo hi > $X\""}
{"k": "block", "w": "tmp", "n": "AS63: FIX \u2026 2> through eval", "c": "X='/dev/null; git reset --hard'; eval \"ls 2>$X\""}
{"k": "block", "w": "tmp", "n": "AS64: FIX \u2026 < ", "c": "X='/dev/null; git reset --hard'; bash -c \"cat < $X\""}
{"k": "block", "w": "tmp", "n": "AS65: FIX \u2026 >&", "c": "X='3; git reset --hard'\nbash -c \"echo hi >&$X\""}
{"k": "block", "w": "tmp", "n": "AS66: FIX \u2026 done < $X", "c": "X='/dev/null; git reset --hard'\nbash -c \"while read l; do :; done < $X\""}
{"k": "block", "w": "tmp", "n": "AS67: FIX \u2026 a here-string <<< in bash -c", "c": "X='a; git reset --hard'; bash -c \"cat <<< $X\""}
{"k": "block", "w": "tmp", "n": "AS68: FIX \u2026 a here-string inside an unquoted heredoc fed to bash", "c": "X='a; git reset --hard'\nbash <<E\ncat <<< $X\nE"}
{"k": "block", "w": "tmp", "n": "AS69: FIX \u2026 through trap", "c": "X='/dev/null; git reset --hard'; trap \"echo bye > $X\" EXIT"}
{"k": "block", "w": "tmp", "n": "AS70: FIX \u2026 through su -c", "c": "X='/dev/null; git reset --hard'; su -c \"echo hi > $X\""}
{"k": "block", "w": "tmp", "n": "AS71: FIX a case subject is an argument occurrence", "c": "X='a in *) git reset --hard;; esac #'; bash -c \"case $X in *) echo ok;; esac\""}
{"k": "block", "w": "tmp", "n": "AS72: FIX a redirect target in a nested heredoc", "c": "bash <<A\nY='/dev/null; git reset --hard'\nbash <<B\necho hi > \\$Y\nB\nA"}
{"k": "block", "w": "tmp", "n": "AS73: FIX an escaped-in-heredoc \\\\$X at command position is not a command word", "c": "X='a; git reset --hard'\nbash <<E\n\\\\$X\nE"}
{"k": "block", "w": "tmp", "n": "AS74: FIX ${X%pat} of a known value is computed and pasted", "c": "X='a; git reset --hard'; bash -c \"echo ${X%zzz}\""}
{"k": "block", "w": "tmp", "n": "AS75: FIX ${X:off} substring", "c": "X='a; git reset --hard'; bash -c \"echo ${X:0}\""}
{"k": "block", "w": "tmp", "n": "AS76: FIX ${X/p/r} replacement", "c": "X='a; git reset --hard'; bash -c \"echo ${X/q/q}\""}
{"k": "block", "w": "tmp", "n": "AS77: FIX a heredoc line continuation inside $\\<nl>X is joined before references are found", "c": "X='a; git reset --hard'\nbash <<E\necho $\\\nX\nE"}
{"k": "block", "w": "tmp", "n": "AS78: FIX \u2026 inside ${X\\<nl>}", "c": "X='a; git reset --hard'\nbash <<E\necho \\$X; echo ${X\\\n}\nE"}
{"k": "block", "w": "tmp", "n": "AS79: FIX a loop write (for F in \u2026) in a pasted value marks F written", "c": "F=--soft; X='a; for F in --hard; do :; done'; eval \"echo $X\"; git reset $F"}
{"k": "allow", "w": "tmp", "n": "AS80: PIN a value mentioning BRANCH= only in prose (a comment) is not a write", "c": "BRANCH=main\nNOTE='uses BRANCH=main (the default)'\nbash -c \"BRANCH=$BRANCH; git fetch origin \\$BRANCH # $NOTE\"\ngit push origin $BRANCH"}
{"k": "allow", "w": "tmp", "n": "AS81: PIN \u2026 M= in a heredoc comment", "c": "M=--soft\nNOTE='undo with M=--soft (keeps changes)'\nbash <<EOF\nM=--soft\n# $NOTE\ngit status\nEOF\ngit reset $M HEAD~1"}
{"k": "allow", "w": "tmp", "n": "AS82: PIN a non-plain value with no newline only in a comment does not trigger (9x8 loop)", "c": "NOTE='nightly run (all hosts)'\nfor h in a b c d e f g h i; do for s in 1 2 3 4 5 6 7 8; do bash -c \"echo $h $s # $NOTE\"; done; done"}
{"k": "allow", "w": "tmp", "n": "AS83: PIN \u2026 in an unquoted heredoc", "c": "MSG=\"deploy: don't skip (prod)\"\nfor h in web1 web2 web3 web4 web5 web6 web7 web8 web9; do\n  for s in api auth cache db mail queue search store; do\n    bash <<EOF\n# $MSG\necho restarting $s on $h\nEOF\n  done\ndone"}
{"k": "allow", "w": "tmp", "n": "AS84: PIN \u2026 a 65-item loop", "c": "NOTE='step (see log)'\nfor i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 61 62 63 64 65; do bash -c \"echo $i # $NOTE\"; done"}
{"k": "allow", "w": "tmp", "n": "AS85: PIN \u2026 across the 256-reading budget", "c": "NOTE='batch (see log)'\nfor i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40; do\n  bash -c \"echo build $i # $NOTE\"\n  bash -c \"echo test $i # $NOTE\"\n  bash -c \"echo lint $i # $NOTE\"\n  bash -c \"echo pack $i # $NOTE\"\n  bash -c \"echo ship $i # $NOTE\"\n  bash -c \"echo tag $i # $NOTE\"\n  bash -c \"echo note $i # $NOTE\"\ndone\ngit status"}
{"k": "block", "w": "tmp", "n": "AS86: FIX a value's write to a name the body also writes is still a write (eval)", "c": "X='a; B=--force'; eval \"B=main; echo $X\"; git push origin $B"}
{"k": "block", "w": "tmp", "n": "AS87: FIX \u2026 the reset flag", "c": "X='a; M=--hard'; eval \"M=--soft; echo $X\"; git reset $M"}
{"k": "block", "w": "tmp", "n": "AS88: FIX \u2026 through a for loop", "c": "X='a; for B in --force; do :; done'; eval \"B=main; echo $X\"; git push origin $B"}
{"k": "block", "w": "tmp", "n": "AS89: FIX \u2026 the body's own write in a subshell", "c": "X='a; B=--force'; eval \"(B=main); echo $X\"; git push origin $B"}
{"k": "block", "w": "tmp", "n": "AS90: FIX \u2026 in a child shell", "c": "X='a; B=--force'; eval \"bash -c 'B=main'; echo $X\"; git push origin $B"}
{"k": "block", "w": "tmp", "n": "AS91: FIX \u2026 in a dead branch", "c": "X='a; B=--force'; eval \"false && B=main; echo $X\"; git push origin $B"}
{"k": "block", "w": "tmp", "n": "AS92: FIX a &> target is an argument occurrence", "c": "X='a; git reset --hard'; bash -c \"echo hi &> $X\""}
{"k": "block", "w": "tmp", "n": "AS93: FIX a <> target", "c": "X='a; git reset --hard'; bash -c \"cat <> $X\""}
{"k": "block", "w": "tmp", "n": "AS94: FIX a mid-word # is not a comment", "c": "X='a; git reset --hard'; bash -c \"echo a#$X\""}
{"k": "block", "w": "tmp", "n": "AS95: FIX a value with a newline in a comment ends the comment", "c": "X=$'a\\ngit reset --hard'; bash -c \"echo a; # $X\""}
{"k": "block", "w": "tmp", "n": "AS96: FIX an even backslash run before a newline is no continuation", "c": "X='a; git reset --hard'; bash <<EOF\necho \\\\\\\n$X\nEOF"}
{"k": "allow", "w": "tmp", "n": "AS97: PIN [[ ]] does not split a pasted value", "c": "X='a; git reset --hard'; bash -c \"[[ -n $X ]]\""}
{"k": "allow", "w": "tmp", "n": "AS98: PIN a value with no newline in a comment stays a comment", "c": "X='a; git reset --hard'; bash -c \"echo a; # $X\""}
{"k": "allow", "w": "tmp", "n": "AS99: PIN a newline value in a quoted heredoc's data stays data", "c": "X=$'a\\ngit reset --hard'; bash -c \"cat <<'Z'\n$X\nZ\""}
{"k": "allow", "w": "tmp", "n": "AS100: PIN a value ending in a backslash in heredoc data joins the next line as text", "c": "X='a\\\\'; bash <<EOF\necho $X\ngit status\nEOF"}
{"k": "allow", "w": "tmp", "n": "AS101: PIN names derived from one loop variable take one combination per pick (a test loop over six name:file pairs, corpus replay #13's shape), no overflow", "c": "LIB=\"$HOME/lib\"\nbash -c 'for a in 1 2; do rc=0; out=$(true) || rc=$?; [ \"$rc\" = 0 ] && v=\"ok $a\" || v=\"bad rc=$rc\"; done'\nfor pair in pc:p.sh:P pl:l.sh:L ms:m.sh:M wb:w.sh:W sr:s.sh:S gs:git-safe.sh:G; do\n  p=\"${pair%%:*}\"; rest=\"${pair#*:}\"; f=\"${rest%%:*}\"\n  bash -c '. \"'\"$LIB\"'/'\"$f\"'\" >/dev/null 2>&1\n    rc=0; ( '\"$p\"'_check \"1.09\" >/dev/null 2>&1 ) || rc=$?\n    [ \"$rc\" = 0 ] && v=\"accepted\" || v=\"refused rc=$rc\"\n    printf \"%s %s\\n\" \"'\"$p\"'\" \"$v\"'\ndone"}
{"k": "block", "w": "tmp", "n": "AS102: FIX a dangerous value derived from a loop variable through an operator is still pasted under correlated picks", "c": "for pair in a:x 'b:y; git reset --hard'; do p=\"${pair%%:*}\"; f=\"${pair#*:}\"; done; bash -c \"echo $p $f\""}
{"k": "block", "w": "tmp", "n": "AS103: FIX an expanding value reads the assignments made before it (P=\"$X\" then X changes)", "c": "X='x; git reset'; P=\"$X\"; X='--hard'; bash -c \"echo $P $X\""}
{"k": "block", "w": "tmp", "n": "AS104: FIX \u2026 through eval", "c": "X='x; git reset'; P=\"$X\"; X='--hard'; eval \"echo $P $X\""}
{"k": "block", "w": "tmp", "n": "AS105: FIX a self-append X=\"$X \u2026\" reads X's earlier value", "c": "X='a;'; X=\"$X git reset --hard\"; bash -c \"echo $X\""}
{"k": "block", "w": "tmp", "n": "AS106: FIX \u2026 split across the old and appended parts", "c": "A='x; git reset'; A=\"$A --hard\"; eval \"echo $A\""}
{"k": "block", "w": "tmp", "n": "AS107: FIX a literal set -- sets the frame a body pastes", "c": "set -- 'a; git reset' --hard; bash -c \"echo $1 $2\""}
{"k": "block", "w": "tmp", "n": "AS108: FIX \u2026 inside a child shell", "c": "bash -c 'set -- \"a; git reset --hard\"; bash -c \"echo $1\"' _ safe"}
{"k": "block", "w": "tmp", "n": "AS109: FIX shift drops from the frame", "c": "bash -c 'shift; bash -c \"echo $1\"' _ safe 'a; git reset --hard'"}
{"k": "block", "w": "tmp", "n": "AS110: FIX ${X:=w} outside the body is a candidate value of X", "c": ": ${X:='a; git reset'}; bash -c \"echo $X --hard\""}
{"k": "block", "w": "tmp", "n": "AS111: FIX ${!X} pastes the variable X names", "c": "Y='a; git reset --hard'; X=Y; bash -c \"echo ${!X}\""}
{"k": "block", "w": "tmp", "n": "AS112: FIX ${A[i]} of an assigned array overflows (arrays are not modelled)", "c": "A=(x 'a; git reset --hard'); bash -c \"echo ${A[1]}\""}
{"k": "allow", "w": "tmp", "n": "AS113: PIN a plain ${X:=w} default pasted runs no reset", "c": ": ${X:=safe}; bash -c \"echo $X\"; git status"}
{"k": "block", "w": "tmp", "n": "AS114: FIX a double-quoted ${X:=w} default is a candidate value", "c": ": \"${X:=x; git reset --hard}\"; bash -c \"echo $X\""}
{"k": "block", "w": "tmp", "n": "AS115: FIX ${!N} naming a positional fails closed", "c": "N=1; set -- 'x; git reset --hard'; bash -c \"echo ${!N}\""}
{"k": "block", "w": "tmp", "n": "AS116: FIX ${!N:-w} and other indirect operators fail closed", "c": "N=V; V='x; git reset --hard'; bash -c \"echo ${!N:-a}\""}
{"k": "block", "w": "tmp", "n": "AS117: FIX ${!N} whose N is an expanding value fails closed", "c": "M=V; N=\"$M\"; V='x; git reset --hard'; bash -c \"echo ${!N}\""}
{"k": "block", "w": "tmp", "n": "AS118: FIX ${A[i]} of an array written by subscript assignment fails closed", "c": "A[0]='x; git reset --hard'; bash -c \"echo ${A[0]}\""}
{"k": "block", "w": "tmp", "n": "AS119: FIX ${!N} naming @ fails closed", "c": "N=@; set -- 'x; git reset --hard'; bash -c \"echo ${!N}\""}
{"k": "block", "w": "tmp", "n": "AS120: FIX a set -- frame is seen in a pipeline stage", "c": "set -- 'x; git reset' --hard; { bash -c \"echo $1 $2\"; }"}
{"k": "block", "w": "tmp", "n": "AS121: FIX \u2026 in a subshell", "c": "set -- 'x; git reset' --hard; ( bash -c \"echo $1 $2\" )"}
{"k": "block", "w": "tmp", "n": "AS122: FIX \u2026 in a $( )", "c": "set -- 'x; git reset' --hard; echo \"$(bash -c \"echo $1 $2\")\""}
{"k": "block", "w": "tmp", "n": "AS123: FIX shift past $# leaves the frame", "c": "set -- 'x; git reset' --hard; shift 3; bash -c \"echo $1 $2\""}
{"k": "block", "w": "tmp", "n": "AS124: FIX set - ends the options", "c": "set - 'x; git reset' --hard; bash -c \"echo $1 $2\""}
{"k": "block", "w": "tmp", "n": "AS125: FIX set - alone leaves the frame", "c": "bash -c 'set -; bash -c \"echo $1 $2\"' _ 'x; git reset' --hard"}
{"k": "block", "w": "tmp", "n": "AS126: FIX the child-argv frame survives a nested body in the pasted reading", "c": "Y='a;'; bash -c \"eval \\\"echo $Y\\\"; shift; bash -c \\\"echo \\$1 \\$2\\\"\" _ x 'y; git reset' --hard"}
{"k": "block", "w": "tmp", "n": "AS127: FIX a name set back to an earlier text is still a reassignment", "c": "X='--hard'; X='x; git reset'; P=\"$X\"; X='--hard'; bash -c \"echo $P $X\""}
{"k": "block", "w": "tmp", "n": "AS128: FIX \u2026 through eval", "c": "X='--hard'; X='x; git reset'; P=\"$X\"; X='--hard'; eval \"echo $P $X\""}
AS_CELLS

# Brief 2, pass 10 (on C12) and the C14 rework (2026-10-15): one specimen per file and each consumer's
# expected verdict in tests/fixtures/extractor-arg-splice/cells.tsv (its header names FIX / PIN / STATED and
# the bash ground truth). Each cell runs under the hook's 5 s deadline: a timeout (rc 124) is a failure.
_PA="$REPO/tests/fixtures/extractor-arg-splice"
while IFS=$'\x1f' read -r _f _g _d _s _n; do
  [[ -z "$_f" || "$_f" == \#* || "$_g" == - ]] && continue
  _c=$(cat "$_PA/$_f.sh")
  OUT=$(printf '%s' "$_c" | jq -cRs --arg d "$CWD" '{cwd:$d,tool_input:{command:.}}' | timeout "$_T5" bash "$HOOK" 2>&1); RC=$?
  if [[ "$_g" == block ]]; then _assert_block "$_n"; else _assert_allow "$_n"; fi
done < <(tr '\t' '\037' < "$_PA/cells.tsv")

# ── Reset arm (2026-10-14): every unknown argument before -- / --end-of-options may be --hard ──
# Operator ruling, hooks docs/decisions.md "Brief 1's follow-ups ruled … (2026-10-14)" item 1, option
# (b); brief .planning/backlog/2026-10-14-git-guard-reset-arm-widening-needs-operator-ruling.md. Each
# shape run in bash with git shadowed: RA1, RA2, RA4 and RA5 run reset --hard, RA3 and RA6–RA9 when the
# value they read is --hard. Negative control 2026-10-14, the pre-change guard over the brief-2 C14
# lib: RA1–RA12 (RA4b included), RA19, RA20, RA23–RA25, T61, WW338 and every WW…r cell FAIL (37); the
# allow cells, the RA15–RA18 push twins, RA21, RA26, every _assert_unwritten half and the RA22 / RA27
# plants pass on both.
_run "$CWD" 'X=--hard; F=$X; git reset $F'
_assert_block "RA1: a copy the extractor keeps as text (\$X) is judged"
_run "$CWD" 'X=--hard; eval "F=\$X"; git reset $F'
_assert_block "RA2: … an eval copy"
_run "$CWD" 'F=--soft; source ./env.sh; git reset $F'
_assert_block "RA3: a name a source reached (its + form reads \$F)"
_run "$CWD" 'git reset "$(echo --hard)"'
_assert_block "RA4: a substitution arrives as an EMPTY unknown word and is judged"
[[ "$OUT" == *"substitution's output"* ]] && { echo "OK   RA4b: … and the reason names it a substitution"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL RA4b: reason does not name the substitution: $OUT"; FAILED=$((FAILED + 1)); }
_run "$CWD" 'git reset `echo --hard`'
_assert_block "RA5: … a backtick substitution"
_run "$CWD" 'git reset -q $F'
_assert_block "RA6: an unresolved variable after an option"
_run "$CWD" "bash -c 'git reset \$F'"
_assert_block "RA7: … in a body"
_run "$CWD" "git -c alias.r='reset -q' r \$F"
_assert_block "RA8: … through an inline alias (the unknown mark moves with its word)"
_run "$CWD" 'git reset $F --'
_assert_block "RA9: an unknown word before a bare -- is judged (bash runs reset --hard)"
[[ "$OUT" == *'git reset --end-of-options "$REV"'* ]] && { echo "OK   RA10: the reason names the escape"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL RA10: reason does not name git reset --end-of-options \"\$REV\": $OUT"; FAILED=$((FAILED + 1)); }
# Accepted cost (ruling): a revision computed at run time; bash runs a soft / mixed reset, never --hard.
_run "$CWD" 'PARENT=$(git rev-parse abc~1); git reset --soft "$PARENT"'
_assert_block "RA11: ACCEPTED COST — a revision a substitution computed (the corpus workflow)"
_run "$CWD" 'git reset "HEAD~$N"'
_assert_block "RA12: ACCEPTED COST — a quoted revision with a variable in it"
# The escape and the separators: words after them stay unjudged.
_run "$CWD" 'git reset --end-of-options "$REV"'
_assert_allow "RA13: after --end-of-options an unknown revision is not judged (git refuses a --hard there, rc 128)"
_run "$CWD" 'git reset --soft --end-of-options "$PARENT"'
_assert_allow "RA13b: … after --soft too"
_run "$CWD" 'git reset -- "$P"'
_assert_allow "RA14: after -- an unknown word is a path"
_run "$CWD" 'git reset HEAD -- $F'
_assert_allow "RA14b: … after a literal revision"
_run "$CWD" 'git reset --hard $REV'
[[ "$RC" == 2 && "$OUT" == *"'reset --hard' discards uncommitted work"* ]] && { echo "OK   RA14c: a literal --hard keeps its own reason"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL RA14c: rc=$RC $OUT"; FAILED=$((FAILED + 1)); }
# PATH FORM (operator, 2026-10-31): a known, non-empty word after a literal `--` is a pathspec, and git
# dies on any reset mode with one ("Cannot do hard reset with paths.", builtin/reset.c, git 2.55), so an
# unknown word before it is not judged. Only `--` earns it, only a known non-empty path, and only the
# every-unknown branch: the UNKNOWN OPTION and WRITTEN WORDS refusals keep their scope. Negative
# control: RA28–RA28c, RA30 and RA30b pass on the pre-change guard; RA9 and RA29–RA29e FAIL there.
_run "$CWD" 'git reset $F -- path'
_assert_allow "RA28: PATH FORM — an unknown word before -- <path> runs as the path form (git refuses --hard with paths)"
_run "$CWD" 'git reset "$C" -- a.txt'
_assert_allow "RA28b: … a quoted run-time revision (tree-move probe: path form with an unreadable word)"
_run "$CWD" 'git reset --soft "$(git rev-parse HEAD~1)" -- src/x.c "$P"'
_assert_allow "RA28c: … a substitution, with a known path beside an unknown one"
_run "$CWD" 'git reset "$C" -- "$P"'
_assert_block "RA29: PATH FORM edge — the only word after -- is unknown (it may be empty)"
_run "$CWD" "git reset \"\$C\" -- ''"
_assert_block "RA29b: … an empty literal after --"
_run "$CWD" 'git reset "$C" --end-of-options a.txt'
_assert_block "RA29c: … --end-of-options earns nothing (its next word may be a revision)"
# Close review 2026-11-01 (round 1, P1): under nullglob an unmatched glob after -- is removed, so bash runs
# `git reset --hard --` and real git resets. A word holding a pattern character earns nothing. Both cells
# FAIL on the 9b231e50 guard as well as on the pre-change one.
_run "$CWD" 'shopt -s nullglob; git reset "$(echo --hard)" -- no-such-file-*'
_assert_block "RA29d: … an unmatched glob after -- under nullglob (bash runs reset --hard --)"
_run "$CWD" 'git reset "$C" -- *.txt'
_assert_block "RA29e: … any word holding a pattern character after -- earns nothing"
_run "$CWD" 'F=--soft; read F <<< --hard; git reset $F -- a.txt'
_assert_block "RA30: PIN — a WRITTEN word keeps its own refusal before -- <path>"
_run "$CWD" 'git reset "--$M" -- a.txt'
_assert_block "RA30b: PIN — an UNKNOWN OPTION word keeps its own refusal before -- <path>"
# The push arm keeps "narrow, no source": its twins stay allowed, except RA15 — a copy chain whose value the
# PATH HINTS descriptor carries is a KNOWN value, judged since 2026-11-02 (operator, PUSH HINTS F2).
_run "$CWD" 'X=+main; F=$X; git push origin $F'
_assert_block "RA15: (push twin of RA1) a copied refspec whose value the descriptor knows is judged (PUSH HINTS)"
_run "$CWD" 'F=main; source ./env.sh; git push origin $F'
_assert_allow "RA16: PIN (push twin of RA3) — a name a source reached is not judged"
_run "$CWD" 'git push origin "$(git branch --show-current)"'
_assert_allow "RA17: PIN (push twin of RA4) — a substituted refspec is not judged"
_run "$CWD" 'git push origin $B'
_assert_allow "RA18: PIN (push twin of RA6) — an unresolved refspec is not judged"
# The literal-IFS brief's reset rows close here (.planning/backlog/2026-10-13-extractor-literal-ifs-makes-
# arguments-unknown-git-guard-allows.md; each runs reset --hard in bash); its push row stays that brief's.
_run "$CWD" "F=--hard; IFS=' '; git reset \$F"
_assert_block "RA19: a same-string literal IFS leaves \$F unknown — judged (literal-IFS brief, reset row)"
_run "$CWD" 'F=x; git reset ${F/x/--hard}'
_assert_block "RA20: a pattern substitution on a known value (literal-IFS brief, reset row)"
_run "$CWD" 'F=--force; IFS=:; git push origin $F'
_assert_block "RA21: (literal-IFS brief, push row) a same-string literal IFS: the descriptor's value is judged (PUSH HINTS)"
# Review fixes (fresh-context Opus, 2026-10-14): the reason through a `!` alias, a newline, a path.
_run "$CWD" "git -c 'alias.x=!git reset' x \"\$(echo --hard)\""
[[ "$RC" == 2 && "$OUT" == *"substitution's output"* && "$OUT" != *__dhx_alias_arg* ]] && { echo "OK   RA23: a ! alias argument's reason names the substitution, not the alias runner's placeholder"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL RA23: rc=$RC $OUT"; FAILED=$((FAILED + 1)); }
_run "$CWD" $'git -c \'alias.x=!git reset\' x "a\n$F"'
[[ "$RC" == 2 && "$OUT" == *'git reset --end-of-options "$REV"'* ]] && { echo "OK   RA24: … and a newline in the word does not cut the escape off the reason"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL RA24: rc=$RC $OUT"; FAILED=$((FAILED + 1)); }
_run "$CWD" 'git reset HEAD "$FILE"'
[[ "$RC" == 2 && "$OUT" == *'git reset HEAD -- "$FILE"'* ]] && { echo "OK   RA25: ACCEPTED COST — a path before -- is refused, and the reason names the -- form"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL RA25: rc=$RC $OUT"; FAILED=$((FAILED + 1)); }
_run "$CWD" 'git reset HEAD -- "$FILE"'
_assert_allow "RA26: … which passes"
# Plant for _assert_unwritten: it must see the mark RW29 relies on, or every WW…r pair above is vacuous.
if _written_marks 'F=--soft; read F <<< --hard; git reset $F'; then
  echo "OK   RA22: plant — the mark reader sees RW29's written word"; PASSED=$((PASSED + 1))
else
  echo "FAIL RA22: plant — the mark reader missed RW29's written word"; FAILED=$((FAILED + 1))
fi
# … and _assert_unwritten itself fails on it (run in a subshell so its FAIL is not counted).
_plant_out=$(LAST_CMD='F=--soft; read F <<< --hard; git reset $F'; _assert_unwritten "plant")
if [[ "$_plant_out" == "FAIL plant"* ]]; then
  echo "OK   RA27: plant — _assert_unwritten fails on a written word"; PASSED=$((PASSED + 1))
else
  echo "FAIL RA27: plant — _assert_unwritten passed a written word: $_plant_out"; FAILED=$((FAILED + 1))
fi

# ── PUSH HINTS (2026-11-02): the push arm judges a run-time word by the value its descriptor knows ──
# Operator rulings F1–F4, evidence reports/2026-11-02-presteer-push-arm-literal-ifs-evidence/; brief
# .planning/backlog/2026-10-13-extractor-literal-ifs-makes-arguments-unknown-git-guard-allows.md (push row).
# Each cell is checked against bash itself: git is shadowed by a printer and the cell asserts whether bash
# passes a forcing argument (--force, a single-dash cluster holding f, a refspec part starting +). FIX
# cells force in bash and are refused; controls do not and are allowed; ACCEPTED COST cells do not force
# yet are refused (stated); RESIDUAL cells force and stay allowed (no descriptor). Negative control
# 2026-11-02: HEAD's guard (6d0d77dc) under this probe FAILs exactly RA15, RA21 and every FIX / ACCEPTED
# COST cell below; the controls and residuals pass on both.
_PH_SHIM="$_D/ph-shim"
mkdir -p "$_PH_SHIM" "$_D/ph-cwd"
printf '#!/bin/sh\nprintf "%%s\\0" "$@"\n' >"$_PH_SHIM/git" && chmod +x "$_PH_SHIM/git"
# _ph_forces <cmd> [env…] — rc 0 when bash, git shadowed, passes git an argument git push reads as a force.
_ph_forces() {
  local cmd="$1"; shift
  local -a a=()
  mapfile -d '' -t a < <(cd "$_D/ph-cwd" && env "$@" PATH="$_PH_SHIM:$PATH" GIT_DIR=/nonexistent bash -c "$cmd" 2>/dev/null)
  local x p
  for x in "${a[@]}"; do
    [[ "$x" == --force ]] && return 0
    [[ "$x" =~ ^-[a-zA-Z]+$ && "$x" == *f* ]] && return 0
    local IFS=':'; for p in $x; do [[ "$p" == +* ]] && return 0; done; unset IFS
  done
  return 1
}
# _ph <id> <fix|allow|cost|residual> <cmd> <name> — ground truth first, then the guard's verdict.
_ph() {
  local id="$1" kind="$2" cmd="$3" name="$4" gt=clean
  _ph_forces "$cmd" && gt=forces
  case "$kind" in
    fix|residual) [[ $gt == forces ]] || { echo "FAIL $id: ground truth — bash passes no forcing argument for: $cmd"; FAILED=$((FAILED + 1)); return; } ;;
    allow|cost) [[ $gt == clean ]] || { echo "FAIL $id: ground truth — bash passes a forcing argument for: $cmd"; FAILED=$((FAILED + 1)); return; } ;;
  esac
  _run "$CWD" "$cmd"
  case "$kind" in
    fix|cost) _assert_block "$id: $name" ;;
    allow|residual) _assert_allow "$id: $name" ;;
  esac
}
# FIX — a same-string literal IFS (F1: the descriptor ships IFS and the literal tail; the guard splits).
_ph PH1 fix 'F=--force; IFS=:; git push origin $F' "the brief's cell: a literal IFS leaves \$F unknown, its value is judged"
_ph PH2 fix 'F=main:--force; IFS=:; git push origin $F' "… split on IFS into a separate --force"
_ph PH3 fix 'F=main:+main; IFS=:; git push origin $F' "… into a +refspec"
_ph PH4 fix 'F=x--force; IFS=x; git push origin $F' "… an IFS letter, an empty first field"
_ph PH5 fix 'F=--force; export IFS=x; git push origin $F' "… an exported IFS"
_ph PH6 fix 'F="main: --force"; IFS=" :"; git push origin $F' "… a value holding a space (kept in the descriptor since 2026-11-02)"
_ph PH7 fix 'F=-fu; IFS=:; git push $F origin main' "… a short cluster"
_ph PH8 fix 'F=--force; IFS=:; IFS=x; git push origin $F' "… every literal IFS value is read"
_ph PH9 fix 'F=a:--force; true && IFS=:; git push origin $F' "… a conditional IFS assignment"
_ph PH10 fix 'F=--force; IFS=:; git -C /tmp push origin $F' "… behind a global option"
# FIX — a copy chain the descriptor knows (F2, the operator's amendment of narrow, no source).
_ph PH11 fix 'X=--force; F=$X; git push origin $F' "a copy chain: the descriptor's value is known"
# FIX — a computed IFS (F3): refused when SOME IFS drawn from the value could cut a forcing field.
_ph PH12 fix 'F=main:--force; IFS="$IFS:"; git push origin $F' "a computed IFS: a forcing field is possible"
# FIX — an environment-variable value the guard reads from its own environment (the launcher contract).
_run "$CWD" 'F=$TMPDIR; IFS=:; git push origin $F'
if _ph_forces 'F=$TMPDIR; IFS=:; git push origin $F' TMPDIR="$_D/a:--force"; then
  OUT=$(jq -cn --arg c "$CWD" --arg x 'F=$TMPDIR; IFS=:; git push origin $F' '{cwd:$c,tool_input:{command:$x}}' | TMPDIR="$_D/a:--force" bash "$HOOK" 2>&1); RC=$?
  _assert_block "PH13: a \$TMPDIR value is read from the guard's environment and split"
else echo "FAIL PH13: ground truth — bash passes no forcing argument under TMPDIR=$_D/a:--force"; FAILED=$((FAILED + 1)); fi
# Controls — bash passes nothing that forces.
_ph PH20 allow 'F=main; IFS=:; git push origin $F' "a literal IFS over a plain value"
_ph PH21 allow 'F=feature-fix; IFS=:; git push origin $F' "… a dash inside a word bash keeps whole"
_ph PH22 allow 'F=main; IFS=:; git push origin $F:--force' "… the literal tail after \$F is never split"
_ph PH23 allow 'F=--force-with-lease; IFS="$IFS:"; git push origin $F' "a computed IFS over --force-with-lease (no forcing field possible)"
_ph PH24 allow 'F=--force-if-includes; IFS=:; git push origin $F' "… --force-if-includes"
_ph PH25 allow 'F=a:b; IFS=:; git push origin $F' "… two plain fields"
_ph PH26 allow 'X=main; F=$X; git push origin $F' "a copy chain over a plain value"
# ACCEPTED COST (stated in the decisions row): bash does not force; the guard refuses.
_ph PH30 cost 'F=feature-fix; IFS="$IFS:"; git push origin $F' "ACCEPTED COST — a computed IFS holding e would cut -fix"
_ph PH31 cost 'F=--force; IFS=f; git push origin $F' "ACCEPTED COST — the default reading counts (an IFS assignment may not have run)"
# RESIDUAL (stated; follow-up brief): no descriptor, the push arm keeps narrow.
_ph PH40 residual 'F=x; IFS=:; git push origin ${F/x/--force}' "RESIDUAL — a pattern substitution carries no descriptor"
_ph PH41 residual 'F=xx--force; IFS=x; git push origin x$F' "RESIDUAL — a reference that does not lead its word"
# F4 — the core.hooksPath rule: a split -C word can reach a second repository.
_run "$CWD" "D=/tmp:-C:$_D/enr; IFS=:; git -C \$D -c core.hooksPath=/dev/null status"
_rh_block "PH50: a -C word a literal IFS splits into a second -C — the repo cannot be told" "$_UNK"
_run "$CWD" "D=$_D/enr:x; IFS=\"\$IFS:\"; git -C \$D -c core.hooksPath=/dev/null status"
_rh_block "PH51: … a computed IFS" "$_UNK"
_run "$CWD" "D=$_D/enr; IFS=:; git -C \$D -c core.hooksPath=/dev/null status"
_rh_block "PH52: control — no IFS character in the value: the hint still resolves to the enrolled repo" "$_ENR"
_run "$CWD" "D=/tmp; IFS=:; git -C \$D -c core.hooksPath=/dev/null status"
_assert_allow "PH53: control — a plain directory under a literal IFS"
_run "$CWD" "D=/tmp:-C:$_D/enr; IFS=:; git -C \"\$D\" -c core.hooksPath=/dev/null status"
_assert_allow "PH54: control — a quoted -C word is not split"

# ── Brace expansion (brief 3, 2026-11-04) ──────────────────────────────────
# Bash brace-expands every word of a simple command but its leading assignments (bash 5.2 ground truth:
# reports/2026-11-04-presteer-extractor-brace-expansion-evidence/). The guard reads it through --scoped
# (ruling F2: no guard-script edit). Negative control: the BE* FIX cells FAIL on the efd98248 lib; PINs pass on both.
_run "$CWD" 'git reset --{hard,}'
_assert_block "BE1: FIX top level — git reset --{hard,} runs git reset --hard -- (AC-1)"
_run "$CWD" "S='git reset {--hard,}'; eval \"\$S\""
_assert_block "BE2: FIX an eval of a value holding {--hard,} (AC-1)"
_run "$CWD" '{git,reset} --hard'
_assert_block "BE3: FIX a brace-expanded command name"
_run "$CWD" 'git reset {--hard,"x,"}'
_assert_block "BE4: FIX a word with quoted and unquoted brace characters is unknown, so judged"
_run_in "$_D/shared" 'git add {-A,.}'
_assert_block "BE5: FIX in a shared primary — git add {-A,.} stages everything"
_run "$CWD" 'git reset "--{hard,}"'
_assert_allow "BE6: PIN a quoted brace stays literal (AC-2)"
_run "$CWD" 'git reset --\{hard,}'
_assert_allow "BE7: PIN an escaped brace stays literal (AC-2)"
_run "$CWD" 'git reset --{hard}'
_assert_allow "BE8: PIN a group with no comma stays literal (AC-2)"
_run "$CWD" 'git reset --{soft,mixed} -q'
_assert_allow "BE9: PIN a brace that expands to modes other than --hard"
_run "$CWD" 'X={--hard,}; git reset $X'
_assert_allow "BE10: PIN an expanded value is never brace-expanded (bash passes {--hard,} to git)"
# Review pass 1b (2026-11-04): bash's brace pass keeps a substitution whole, so a word whose text is only braces
# around one still runs it. The C2 candidate dropped the empty texts and allowed these (HEAD refuses: PIN cells,
# red on C2). BE14: a quoted empty where bash's grammar sees it (FIX); BE15: a substitution inside ${…} (unknown, so judged).
_run "$CWD" 'git reset {$(echo --hard),}'
_assert_block "BE11: PIN a brace word made of a substitution keeps it (bash runs git reset --hard)"
_run "$CWD" '{$(echo git),} reset --hard'
_assert_block "BE12: PIN … and as the command name"
_run "$CWD" 'git reset {,}$(echo --hard)'
_assert_block "BE13: PIN … and twice, after an empty group"
_run "$CWD" 'git reset ""{},--hard}'
_assert_block "BE14: FIX a quoted empty before {} — bash expands it (} --hard)"
_run "$CWD" "git reset {--hard,\${x:-\$(echo })}}"
_assert_block "BE15: PIN a substitution inside \${…} inside a brace word is unknown, so judged"
# The brace scan is linear: 8 KB of unmatched { spliced eight times into eval'd git status words costs what
# HEAD's does (C2: seconds, past the guard's own deadline, so refused).
_BE16_X=$(printf '{%.0s' $(seq 1 8000))
_c_be16="x='$_BE16_X'; eval git status \$x\$x\$x\$x\$x\$x\$x\$x; eval git status \$x\$x\$x\$x\$x\$x\$x\$x; eval git status \$x\$x\$x\$x\$x\$x\$x\$x"
_T_BE16=$(probe_scaled_dec 1.5)
OUT=$(jq -cn --arg c "$CWD" --arg x "$_c_be16" '{cwd:$c,tool_input:{command:$x}}' | timeout "$_T_BE16" bash "$HOOK" 2>&1); RC=$?
_assert_allow "BE16: PIN 8 KB of unmatched { in eval'd git status words is allowed within ${_T_BE16} s (HEAD ~0.2 s; C2's quadratic scan took seconds)"
# Review pass 2: a command-name word that makes no word leaves bash running the next word as the command name, so
# `{,} X=echo` assigns nothing and `$X` stays unset (bash resets). C3 recorded the assignment (PIN, red on C3).
_run "$CWD" '{,} X=echo; $X git reset --hard'
_assert_block "BE17: PIN {,} X=echo assigns nothing: \$X git reset --hard is judged"
_run "$CWD" "{,} X=echo; eval '\$X git reset --hard'"
_assert_block "BE18: PIN … and through eval"
# A brace-off switch is read from the string's commands (`echo braceexpand` is none); a real one leaves the word
# unknown as written AND read expanded (F1): `(set +B)` switches only its subshell off. An unknown brace word
# assigns an unknown value. FIX: HEAD and C3 allow all three.
_run "$CWD" 'echo braceexpand; git push {-f,} o'
_assert_block "BE19: FIX braceexpand as an argument switches nothing off: git push -f is judged"
_run "$CWD" '(set +B); git push {-f,} o'
_assert_block "BE20: FIX a set +B in a subshell: the expanded reading (git push -f) is judged beside the literal one"
_run "$CWD" 'export X={"a,",--hard}; git reset $X'
_assert_block "BE21: FIX an export of an unknown brace word leaves \$X unknown, so the reset arm judges it"
# Close review round 2 (2026-11-04): quoting beside a `..` with no comma and no whole sequence leaves the word as
# bash writes it (bash passes `--{hard..x}` / `--{1..x}a` / `x--{a..}` to git). `{'1'..3}` (bash: as written) tokenizes like
# `''{1..3}` (bash: 1 2 3); K12's fragments tell them apart under `--scoped` since 2026-11-05 (BE26, BE27). FIX: HEAD blocks BE22-BE25.
_run "$CWD" 'git reset --{h"ar"d..x}'
_assert_allow "BE22: FIX quoting inside a non-sequence stays as written (git reset --{hard..x})"
_run "$CWD" 'git reset --{1..x}"a"'
_assert_allow "BE23: FIX quoting after a non-sequence stays as written (git reset --{1..x}a)"
_run "$CWD" 'git reset --{h\ard..x}'
_assert_allow "BE24: FIX an escape inside a non-sequence stays as written (git reset --{hard..x})"
_run "$CWD" 'git reset "x"--{a..}'
_assert_allow "BE25: FIX quoting before a non-sequence stays as written (git reset x--{a..})"
_run "$CWD" "git reset --{'1'..3}"
_assert_allow "BE26: FIX (AC-5 of per-reference provenance) quoting inside a whole sequence: bash passes it as written, one word"
_run "$CWD" "git reset --{1..3''}"
_assert_allow "BE27: FIX (AC-5) a quoted empty inside a whole sequence: as written"

# ── Multi-valued head naming different commands (brief 4, 2026-11-04) ───────
# A `$G` head whose same-string values name different commands was declined (head unknown → UNKNOWN_DIR), so
# clean / checkout / switch / add were never judged. Each value's command is now walked as a reading (--scoped;
# ruling F2: no guard-script edit) and the head is still declined in place, so the readings only add commands; a
# value that changes directory keeps its reading in its own scope, so the unchanged cwd stays a candidate (the
# 2026-10-11 hazard, W18 / W19). Bash ground truth: reports/2026-11-04-presteer-git-guard-multi-valued-head-evidence/.
# Negative control: the MV FIX cells FAIL on the 8646a12a lib; the PIN cells and controls pass on both.
_run_in "$_D/shared" 'G=echo; if false; then G=git; fi; $G clean -fd'
_assert_block "MV1: FIX a head that may be echo or git: git clean -fd is judged in the shared primary (AC-1)"
_run_in "$_D/shared" 'G=echo; if false; then G=git; fi; $G switch -f main'
_assert_block "MV2: FIX … switch -f"
_run_in "$_D/shared" 'G=echo; if false; then G=git; fi; $G add -A'
_assert_block "MV3: FIX … add -A"
_run_in "$_D/shared" "bash -c 'G=echo; if false; then G=git; fi; \$G clean -fd'"
_assert_block "MV4: FIX … inside a bash -c body"
_run_in "$_D/shared" "eval 'G=echo; if false; then G=git; fi; \$G clean -fd'"
_assert_block "MV5: FIX … inside an eval body"
_run_in "$_D/shared" 'G=git; if false; then G=echo; fi; $G clean -fd'
_assert_block "MV6: FIX … the git value first"
_run_in "$_D/shared" 'G=echo; if false; then G=command; fi; $G git clean -fd'
_assert_block "MV7: FIX a value naming a wrapper: command git clean -fd"
_run_in "$_D/shared" 'G=echo; if false; then G=git; fi; "$G" clean -fd'
_assert_block "MV8: FIX a double-quoted \"\$G\" head"
_run_in "$_D/shared" 'G=echo; if false; then G=git; fi; env $G clean -fd'
_assert_block "MV9: FIX behind env"
_run_in "$_D/shared" 'G=git; if false; then G=cd; fi; $G clean -f'
_assert_block "MV10: FIX a value that may be cd: the git reading is still judged where the shell is"
_run_in "$_D/shared" 'G=echo; if false; then G=cd; fi; $G /tmp; H=echo; if false; then H=git; fi; $H clean -f'
_assert_block "MV11: FIX a may-be-cd head before keeps the primary for the later may-be-git head"
_run_in "$_D/solo" 'G=echo; if false; then G=git; fi; $G clean -fd'
_assert_block "MV12: FIX … clean in an undeclared primary, as the literal git clean -fd"
_run_in "$_D/shared" 'G=echo; if false; then G=export; fi; $G IFS=:; H=git; $H clean -fd'
_assert_block "MV13: PIN a reading's assignment is rolled back: export IFS=: leaves the later \$H filled"
_run_in "$_D/shared" 'G=echo; G=git; read G <<< x; $G clean -fd'
_assert_block "MV14: FIX (stated false refusal: bash runs x) — a runtime-written name keeps its literal values (brief 1), so git is judged"
_run_in "$_D/shared" 'G=echo; if false; then G=pushd; fi; $G /tmp; git clean -f'
_assert_block "MV15: PIN a value that may be pushd keeps the primary as a candidate dir"
_run_in "$_D/shared" 'G=echo; if false; then G="builtin cd"; fi; $G /tmp; git clean -f'
_assert_block "MV16: PIN … builtin cd"
_run_in "$_D/shared" 'G=echo; if false; then G="command cd"; fi; $G /tmp; git clean -f'
_assert_block "MV17: PIN … command cd"
_run_in "$_D/shared" 'G=echo; if false; then G=eval; fi; $G "cd /tmp"; git clean -f'
_assert_block "MV18: PIN … an eval value running cd"
_run_in "$_D/shared" "cd $_D/solo; G=echo; if false; then G=cd; fi; \$G -; git clean -f"
_assert_block "MV19: PIN … cd - from another repo keeps that repo a candidate"
_run_in "$_D/shared" "G=echo; if false; then G=cd; fi; \$G $_D/norepo; git clean -f"
_assert_block "MV20: PIN … an absolute cd target keeps the primary"
_run_in "$_D/shared" 'G=cd; if false; then G=echo; fi; $G /tmp && git clean -f'
_assert_block "MV21: PIN … the cd value first, joined by &&"
_run_in "$_D/lane" "cd $_D/shared; G=echo; if false; then G=cd; fi; \$G /tmp; git clean -f"
_assert_block "MV22: PIN … from a lane after a literal cd into the primary"
_run_in "$_D/shared" 'G=echo; if false; then G=true; fi; $G reset --hard'
_assert_block "MV23: PIN the declined head is still read as git by the reset arm (stated false refusal, HEAD-equal)"
_run_in "$_D/shared" 'G=echo; if false; then G=true; fi; $G clean -fd'
_assert_allow "MV24: control — values naming neither git nor a wrapper stay allowed"
_run_in "$_D/shared" 'G=echo; if false; then G=git; fi; $G status'
_assert_allow "MV25: control — git status through a may-be-git head"
_run_in "$_D/lane" 'G=echo; if false; then G=git; fi; $G clean -fd'
_assert_allow "MV26: control — a lane is not a primary"
_run_in "$_D/shared" 'G=echo; if false; then G=printf; fi; $G git clean -fd'
_assert_allow "MV27: control — echo / printf print the words"
# Codex pass 1 (discuss-codex-1-response.md): a value naming no command bash could find (empty, a reserved word, an
# assignment) left the git value unwalked; an empty value makes the next word the command. FIX: HEAD allows all four.
_run_in "$_D/shared" 'G=git; if false; then G=; fi; $G clean -fd'
_assert_block "MV28: FIX an empty value beside git: the git reading is still judged"
_run_in "$_D/shared" 'G=echo; if false; then G=; fi; $G git clean -fd'
_assert_block "MV29: FIX an empty value: the next word (git) is the command"
_run_in "$_D/shared" 'G=git; if false; then G=if; fi; $G clean -fd'
_assert_block "MV30: FIX a reserved-word value beside git: the git reading is judged"
_run_in "$_D/shared" 'G=; $G git clean -fd'
_assert_block "MV31: FIX one empty value: git clean -fd is judged"
# Codex pass 2 (discuss-codex-2-response.md): a reading's assignment inside a body it runs leaked into the table (C3).
_run_in "$_D/shared" "G=echo; if false; then G=bash; fi; \$G -c 'IFS=:'; H=git; \$H clean -f"
_assert_block "MV32: PIN a body a reading runs never sets the outer IFS: the later \$H is still filled"
# Codex pass 3 (discuss-codex-3-response.md): a `$` in a single-quoted value is text bash never re-expands, so that
# value's words are the reading; an expanding value (`"git -C $R"`) still hides its globals (F4 of 2026-10-11).
_run_in "$_D/shared" "G=echo; G='git -c user.name=\$x'; \$G clean -fd"
_assert_block "MV33: FIX a single-quoted value holding \$ is read literally beside echo: git clean is judged"
_run_in "$_D/shared" "G='git -c user.name=\$x'; \$G clean -fd"
_assert_block "MV34: FIX … and as the only value"
_run_in "$_D/shared" 'G=echo; G="git -C $R"; $G clean -fd'
_assert_allow "MV35: PIN an expanding value may hide -C: unknown dir, not judged (ruled F4, 2026-10-11)"
# Pass 4 (a Claude model; codex calls 4-5 were stopped by the provider's filter): a reading's assignment dropped the
# PATH HINTS state the push rule reads (C5); a reading's ln took the hooksPath rule's first-match lookup (C5). C6
# restores the hint state and adds no readings in a string naming core.hooksPath.
_run_in "$_D/solo" 'X=+main; F=$X; G=echo; if false; then G=export; fi; $G F=y; git push origin $F'
_assert_block "MV36: PIN a reading's export F=y keeps the hint: git push origin \$F (+main) is judged"
_run "$CWD" "G=echo; if false; then G=ln; fi; \$G -s /tmp $_D/mvL1; ln -s $_D/enr $_D/mvL1; git -C $_D/mvL1 -c core.hooksPath=/dev/null status"
_rh_block "MV37: PIN a reading's ln never shadows the later link into the enrolled repo" "$_ENR"
# Pass 5 (a Claude model): a reading's body `source x` set the sourced mark, which drops every PATH HINT (C6).
_run_in "$_D/solo" "X=+main; F=\$X; G=echo; if false; then G=bash; fi; \$G -c 'source x'; git push origin \$F"
_assert_block "MV38: PIN a reading's source never drops the hint: git push origin \$F (+main) is judged"
# Pass 6 (a Claude model's lead, reproduced): a write scan run inside a reading memoised its use, its marks were
# put back, and the next real use with the same words skipped the scan (C7).
_run_in "$_D/solo" "F=--soft; G=echo; G=bash; G=read; \$G -c '\$G F'; \$G F; git reset \$F"
_assert_block "MV39: PIN a scan inside a reading never stands in for a later real one: read F still writes F"

# ── DIRECTORY JOINS (brief 5, 2026-11-05; operator F1 bounded join records, F2 all reading kinds) ─────────
# Each shape run in real bash with git shadowed (reports/2026-11-04-presteer-alternative-readings-directory-
# state-evidence/ground-truth/gt1.out): from a non-repo dir every DJ FIX shape runs `git add -A` (or clean) in the
# shared primary. DJ1–DJ6, DJ8, DJ9, DJ11–DJ15 FAIL on the pre-change guard + lib (rc 0); DJ7 and the PINs pass on
# both. DJ16 is the 64-candidate cap's stated refusal (bash adds in a non-repo dir).
_P="$_D/shared"
_run_in "$_D/norepo" "S='cd $_P; :'; cd /tmp; eval \"\$S\"; git add -A"
_assert_block "DJ1: FIX a value's code reading cds into the primary: eval \"\$S\" then add"
_run_in "$_D/norepo" "S='cd $_P; :'; cd /tmp; bash -c \"\$S; git add -A\""
_assert_block "DJ2: FIX … through bash -c \"\$S; …\""
_run_in "$_D/norepo" "S='builtin cd $_P; :'; cd /tmp; eval \"\$S\"; git add -A"
_assert_block "DJ3: FIX … builtin cd"
_run_in "$_D/norepo" "S='cd -P $_D; cd shared; :'; cd /tmp; eval \"\$S\"; git add -A"
_assert_block "DJ4: FIX … cd -P <parent>; cd <name>"
_run_in "$_D/norepo" "cd $_P; cd /tmp; S='cd -; :'; eval \"\$S\"; git add -A"
_assert_block "DJ5: FIX … an inherited OLDPWD"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; S='popd; :'; eval \"\$S\"; git add -A"
_assert_block "DJ6: FIX … a pushd stack"
_run_in "$_D/norepo" "f() { cd $_P; }; S='f; :'; eval \"\$S\"; git add -A"
_assert_block "DJ7: PIN … a function (its body's cd applies where it is defined)"
_run_in "$_D/norepo" "source /dev/stdin <<<'cd $_P'; git add -A"
_assert_block "DJ8: FIX source /dev/stdin runs its here-string in this shell"
_run_in "$_D/norepo" "CDPATH=$_D; S='cd shared; :'; cd /tmp; eval \"\$S\"; git add -A"
_assert_block "DJ9: FIX CDPATH through a reading"
_run_in "$_D/norepo" "CDPATH=$_D; cd shared; git add -A"
_assert_block "DJ10: FIX CDPATH, direct"
mkdir -p "$_D/sp ace/shared" && git -C "$_D/sp ace/shared" init -q -b main 2>/dev/null && git -C "$_D/sp ace/shared" -c user.email=p@p -c user.name=p commit -q --allow-empty -m i 2>/dev/null && mkdir -p "$_D/sp ace/shared/.planning" && printf '%s\n' '{"shared_primary": true}' > "$_D/sp ace/shared/.planning/config.json"
_run_in "$_D/norepo" "CDPATH=${_D// /\\ }/sp\\ ace; cd shared; git add -A"
_assert_block "DJ11: FIX a CDPATH value with an escaped space is read whole"
_run_in "$_D/norepo" "X='a; cd $_P'; cd /tmp; eval \"echo \$X\"; git add -A"
_assert_block "DJ12: FIX a pasted reading's cd (brief 2's readings)"
_run_in "$_D/norepo" "cd /tmp; G=echo; G=cd; \$G $_P; git add -A"
_assert_block "DJ13: FIX a multi-valued head's cd reading (brief 4's readings)"
_run_in "$_D/norepo" "X='a; cd $_P'; S='eval \"echo \$X\"; :'; cd /tmp; eval \"\$S\"; git add -A"
_assert_block "DJ14: FIX a reading whose only cd is a nested pasted reading"
_run_in "$_D/norepo" "source <(echo 'cd $_P'); git add -A"
_assert_block "DJ15: FIX source <(echo …)"
_run_in "$_D/norepo" "S='cd a; :'; $(printf 'eval "$S"; %.0s' {1..12})git add -A"
_assert_block "DJ16: STATED past 64 candidate directories in a scope a git command there is refused (fail closed)"
# Codex review 1 of C1 (discuss-codex-2-response.md, reproduced): a sourced script walked IN PLACE dropped the
# directory before it — bash may never run its cd (`return`, or a stdin redirect that is not the last) — and a
# CDPATH entry per candidate doubled the list per cd. C2 walks a sourced script as a joined reading and
# de-duplicates / bounds a cd's list. DJ22–DJ24 FAIL on C1 (pass on HEAD); DJ25 allowed on both, 3.5 s on C1.
_run_in "$_P" "source /dev/stdin <<<'cd $_D/norepo' <<< ':'; git add -A"
_assert_block "DJ22: PIN a sourced cd bash may not run keeps the primary (the last stdin redirect wins)"
_run_in "$_P" "source /dev/stdin <<<'return; cd $_D/norepo'; git add -A"
_assert_block "DJ23: PIN … a sourced script that returns before its cd"
_run_in "$_D/norepo" "cd $_P; source /dev/stdin <<<'popd; :'; git add -A"
_assert_block "DJ24: PIN … a sourced popd on an empty stack (bash stays in the primary)"
_run_in "$_D/norepo" "CDPATH=/; cd tmp; cd tmp; cd tmp; cd tmp; cd tmp; cd tmp; cd tmp; cd tmp; git add -A"
_assert_allow "DJ25: PIN CDPATH candidates are de-duplicated per cd (bash adds in /tmp; C1 doubled the list per cd)"
# Codex review 2 of C2 (discuss-codex-3-response.md, reproduced): a sourced script's assignment (`IFS=x`, even after
# `return`) stayed in the table and declined a later fill; a relative CDPATH entry spelled one directory a new way per
# cd and crossed the cap. C3 puts a sourced script's variable state back and normalises CDPATH candidates. DJ26 FAILS
# on C2 (passes on HEAD); DJ27 allowed on HEAD, refused on C2.
_run "$CWD" "S='git reset --hard'; source /dev/stdin <<<'return; IFS=x'; eval \"\$S\""
_assert_block "DJ26: PIN a sourced script's IFS never declines a later reading (bash resets)"
mkdir -p "$_D/cdw/work"
_run_in "$_D/cdw" "CDPATH=..; cd work; cd work; cd work; cd work; cd work; cd work; cd work; git status"
_assert_allow "DJ27: PIN a relative CDPATH entry names one directory once (bash stays in work; C2 refused at the cap)"
# Codex review 3 of C3 (discuss-codex-4-response.md, reproduced): a multi-valued head's readings inside a sourced
# script nulled the sourced reading's journal, so a later `IFS=x` there escaped its rollback. C4 restores the
# enclosing journal. DJ28 FAILS on C3 (passes on HEAD).
_run "$CWD" "S='git reset --hard'; source /dev/stdin <<<'return; G=echo; G=printf; \$G hi; IFS=x'; eval \"\$S\""
_assert_block "DJ28: PIN a multi-valued head inside a sourced script keeps that script's rollback (bash resets)"
# Codex review 4 of C4 (discuss-codex-5-response.md, reproduced): a CDPATH candidate fed the first-match link table
# in a string naming core.hooksPath; one directory spelled a new way per `cd .` reading crossed the cap; a joined
# previous directory was unbounded and `cd -` installed it unchecked. C5 gates CDPATH like joins, folds `/./` and
# `//` in the de-duplication key, and bounds the previous-directory union and `cd -`. DJ29 FAILS on C4 (passes on
# HEAD); DJ30 refused on C4; DJ31 ran 71 git calls on C4.
mkdir -p "$_D/cdh/a/sub" "$_D/cdh/b/sub" "$_D/cdh/un"
_run_in "$_D/cdh/a" "CDPATH=$_D/cdh/b; cd sub; ln -s $_D/cdh/un L; ln -sfn $_D/enr $_D/cdh/b/sub/L; git -C $_D/cdh/b/sub/L -c core.hooksPath=/dev/null status"
_rh_block "DJ29: PIN no CDPATH candidates in a string naming core.hooksPath (the first-match link table stays HEAD's)" "$_ENR"
_run_in "$_D/norepo" "S='cd .; :'; $(printf 'eval "$S"; %.0s' {1..8})git status"
_assert_allow "DJ30: PIN \`cd .\` through eight readings is one directory, not eight (C4 refused at the cap)"
mkdir -p "$_D/prv"
_dj31="$(for k in $(seq 0 69); do mkdir -p "$_D/prv/d$k"; printf "source /dev/stdin <<<'cd %s/prv/d%s; cd %s/prv'; " "$_D" "$k" "$_D"; done)cd -; git add -A"
_run_in "$_D/prv" "$_dj31"
_assert_block "DJ31: STATED a joined previous directory past 64 candidates refuses the git command after \`cd -\` (fail closed; C4 judged 71)"
# Codex review 5 of C5 (discuss-codex-6-response.md, reproduced): a newly walked sourced `ln` took the first-match
# link table in a string naming core.hooksPath; `sub/..` through seven readings crossed the cap. C6 walks no sourced
# script in such a string (brief 4's gate) and folds a non-symlink `x/..` in the de-duplication key. DJ32 FAILS on C5
# (passes on HEAD); DJ33 stays a stated cap refusal (the word-split reading's `sub/..;` is a missing directory).
mkdir -p "$_D/sln/a" "$_D/sln/un"
_run_in "$_D/sln/a" "source /dev/stdin <<<'ln -s $_D/sln/un L'; ln -sfn $_D/enr L; git -C L -c core.hooksPath=/dev/null status"
_rh_block "DJ32: PIN a sourced ln never shadows the later link into the enrolled repo (no sourced walk with core.hooksPath)" "$_ENR"
mkdir -p "$_D/sln/a/sub"
_run_in "$_D/sln/a" "S='cd sub/..; :'; $(printf 'eval "$S"; %.0s' {1..7})git status"
_assert_block "DJ33: STATED \`cd sub/..\` through seven readings: the real \`sub/..\` folds, but each word-split reading's missing \`sub/..;\` compounds and fills the cap (bash: git status in a)"
# Codex review 6 of C6 (discuss-codex-7-response.md, reproduced): the de-duplication key folded a MISSING `x/..`, so
# a usable spelling of the primary was dropped for an unusable one; a CDPATH candidate was folded lexically under
# `cd -P`. C7 folds only a real, non-symlink directory's `..` and keeps `cd -P` CDPATH candidates physical. DJ34 FAILS
# on C6 (passes on HEAD); DJ35 refused on C6.
_run_in "$_D/norepo" 'D=../shared/missing/..; D=../shared; cd "$D"; git add -A'
_assert_block "DJ34: PIN a missing directory's \`..\` is never folded into the primary's spelling (bash adds in the primary)"
mkdir -p "$_D/cdp/N" "$_D/cdp/away/child" "$_D/cdp/away/target" "$_D/cdp/base/target"
git -C "$_D/cdp/base/target" init -q -b main 2>/dev/null && git -C "$_D/cdp/base/target" -c user.email=p@p -c user.name=p commit -q --allow-empty -m i 2>/dev/null
mkdir -p "$_D/cdp/base/target/.planning" && printf '%s\n' '{"shared_primary": true}' > "$_D/cdp/base/target/.planning/config.json"
ln -sfn "$_D/cdp/away/child" "$_D/cdp/base/link"
_run_in "$_D/cdp/N" "CDPATH=../base/link/..; cd -P target; git add -A"
_assert_allow "DJ35: PIN \`cd -P\` resolves a CDPATH entry's link physically (bash adds in away/target; C6 folded it into the primary)"
# Codex review 7 of C7 (discuss-codex-8-response.md, reproduced): an UNSEARCHABLE directory's `..` was folded into the
# primary's spelling and the usable one dropped. C8 folds only through a searchable, real, non-symlink directory.
# DJ36 FAILS on C7 (passes on HEAD); DJ37 is the stated cap refusal for a symlink's `..`.
mkdir -p "$_D/shared/locked" && chmod 000 "$_D/shared/locked"
_run_in "$_D/norepo" 'D=../shared/locked/..; D=../shared; cd "$D"; git add -A'
chmod 755 "$_D/shared/locked"
_assert_block "DJ36: PIN an unsearchable directory's \`..\` is never folded into the primary's spelling (bash adds in the primary)"
mkdir -p "$_D/cyc/sub" && ln -sfn "$_D/cyc/sub" "$_D/cyc/link"
_run_in "$_D/cyc" "S='cd link/..; :'; $(printf 'eval "$S"; %.0s' {1..7})git status"
_assert_block "DJ37: STATED a symlink's \`..\` is never folded, so seven readings fill the cap and the git command is refused (bash: git status in cyc)"
# Codex review 8 of C8 (discuss-codex-9-response.md): no less-strict verdict in 130 directed comparisons; three
# over-refusals. C9 folds a root-level `..` (DJ38, refused on C8). Stated, not changed: seven sourced cds into missing
# directories fill the cap (HEAD's model takes a cd as run); `source /dev/stdin <<<'return; git reset --hard'` walks
# the unreachable reset (DJ39).
_dj38="$(for k in 1 2 4 8 16 32 64; do printf "source /dev/stdin <<<'cd %s'; " "$(printf '../%.0s' $(seq 1 $k))"; done)git status"
_run_in "$_D/norepo" "$_dj38"
_assert_allow "DJ38: PIN 128 spellings of / are one directory (C8 refused at the cap)"
_run "$CWD" "source /dev/stdin <<<'return; git reset --hard'"
_assert_block "DJ39: STATED a sourced script is walked past its \`return\` (bash never resets)"
_run_in "$_D/norepo" "S='cd $_P; :'; cd /tmp; eval \"\$S\" & wait; git add -A"
_assert_allow "DJ17: PIN a backgrounded eval's cd never reaches the outer shell"
_run_in "$_D/norepo" "echo 'cd $_P' | source /dev/stdin; git add -A"
_assert_allow "DJ18: PIN a piped source runs in its pipeline stage"
_run_in "$_D/norepo" "CDPATH=$_D; cd ./shared; git add -A"
_assert_allow "DJ19: PIN ./ never searches CDPATH"
_run_in "$_P" "S='cd /tmp; :'; eval \"\$S\"; git add -A"
_assert_allow "DJ20: PIN a value cd'ing OUT of the primary is no new refusal (bash adds in /tmp; the word-split reading's \"/tmp;\" is no repo)"
mkdir -p "$_D/djA" "$_D/djB" "$_D/djU"
_run_in "$_D/djA" "X='a; cd $_D/djB'; eval \"echo \$X\"; ln -s $_D/djU L; ln -sfn $_D/enr $_D/djB/L; git -C $_D/djB/L -c core.hooksPath=/dev/null status"
_rh_block "DJ21: PIN no joins in a string naming core.hooksPath: the first-match link table stays HEAD's (Codex pre-steer pass)" "$_ENR"

# ── CHDIR WRAPPERS (2026-11-05): env -C / sudo -D / run0 -D / systemd-run --working-directory read the wrapped ──
# command's words as tokens. Before: every word single-quoted into a synthetic body, so `$F` was the literal `$F`.
_run_in "$_D/norepo" 'F=--hard; env -C /tmp git reset $F'
_assert_block "CW1: FIX an unquoted reference behind env -C (AC-1)"
_run_in "$_D/norepo" 'env -C /tmp git reset $(echo --hard)'
_assert_block "CW2: FIX a substitution word behind env -C (AC-1)"
_run_in "$_D/norepo" 'F=--hard; sudo -D /tmp git reset $F'
_assert_block "CW3: FIX an unquoted reference behind sudo -D (AC-1)"
_run_in "$_D/norepo" 'G=git; env -C /tmp $G push --force origin main'
_assert_block "CW4: FIX a \$G head behind env -C, force push (AC-1)"
_run_in "$_D/norepo" 'env -C /tmp git reset --hard'
_assert_block "CW5: PIN the literal shape stays refused (AC-1)"
_run_in "$_D/solo" "G=echo; if false; then G=git; fi; env -C $_P \$G clean -fd"
_assert_block "CW6: FIX brief 4's readings reach a \$G head behind env -C (AC-2)"
_run_in "$_D/solo" "G=echo; if false; then G=git; fi; sudo -D $_P \$G clean -fd"
_assert_block "CW7: FIX … and behind sudo -D"
_run_in "$_D/solo" "G=git; env -C $_P \$G reset --hard"
_assert_block "CW8: FIX a same-command head into a repo"
_run_in "$_D/norepo" 'F=--hard; env -C /tmp git reset "$F"'
_assert_block "CW9: FIX a double-quoted reference"
_run_in "$_D/norepo" 'set -- --hard; env -C /tmp git reset "$@"'
_assert_block "CW10: FIX positionals"
_run_in "$_D/norepo" 'env -C /tmp git reset ${F:=--hard}'
_assert_block "CW11: FIX a default reference"
_run_in "$_D/norepo" 'env -C /tmp git reset --ha$(echo rd)'
_assert_block "CW12: FIX a word part from a substitution"
_run_in "$_D/solo" "D=$_P; env -C \$D git clean -fd"
_assert_block "CW13: FIX the directory word: -C \$D"
_run_in "$_D/solo" "D=$_P; env --chdir=\$D git clean -fd"
_assert_block "CW14: FIX … --chdir=\$D"
_run_in "$_D/solo" "D=$_P; env -iC\$D git clean -fd"
_assert_block "CW15: FIX … a cluster"
_run_in "$_D/solo" "D=$_P; sudo --chdir=\$D git clean -fd"
_assert_block "CW16: FIX … sudo --chdir=\$D"
_run_in "$_D/solo" "D=$_P; run0 -D \$D git clean -fd"
_assert_block "CW17: FIX … run0 -D \$D"
_run_in "$_D/solo" "D=$_P; systemd-run --working-directory=\$D git clean -fd"
_assert_block "CW18: FIX … systemd-run"
_run_in "$_D/solo" "D=/tmp; if x; then D=$_P; fi; env -C \$D git clean -fd"
_assert_block "CW19: FIX a directory with two values"
_run_in "$_D/solo" "D=$_P; echo 'git clean -fd' | sudo -D \$D -s"
_assert_block "CW20: FIX the stdin-shell directory word"
_run_in "$_D/norepo" "echo 'git reset --hard' | env -C /tmp bash"
_assert_block "CW21: FIX the wrapped shell reads the pipe"
_run_in "$_D/norepo" "env -C /tmp bash <<< 'git reset --hard'"
_assert_block "CW22: FIX … a here-string"
_run_in "$_D/solo" "D=$_P; find . -exec env -C \$D git clean -fd \;"
_assert_block "CW23: FIX the wrapper as find -exec's command"
_run_in "$_D/solo" "bash -c 'env -C \"\$1\" git clean -fd' _ $_P"
_assert_block "CW24: FIX the wrapper in a body, its directory the body's positional"
_run_in "$_D/norepo" "S='git reset --hard'; env -C /tmp bash -c \"\$S\""
_assert_block "CW30: PIN a script held in a reference behind the wrapper"
_run_in "$_D/norepo" "G=':; git reset --hard'; env -C /tmp bash -c \$G _ x"
_assert_block "CW31: STATED bash -c \$G reads the value as a whole, as the bare form does (bash splits it and runs : alone)"
_run_in "$_D/norepo" "sudo -D /tmp -s <<'EOF'
eval eval eval eval eval eval eval 'git reset --hard'
EOF"
_assert_block "CW32: PIN the stdin script behind a chdir keeps its nesting budget (C2 spent a level: allowed)"
_run_in "$_D/norepo" "export F=--hard S='git reset \$F' V0='eval \"\$S\"' V1='bash -c \"\$V0\"' V2='bash -c \"\$V1\"'; sudo -E -D /tmp bash -c \"\$V2\""
_assert_block "CW33: PIN a chain of pasted values behind the wrapper (C3 lost the body's pasted reading)"
_run_in "$_D/solo" "X=foo; env -C $_P bash -c \"echo \$X; git clean \\\$1\" _ -fd"
_assert_block "CW34: PIN a live reference in the script keeps the body's literal operands as positionals (C4 allowed)"
_run_in "$_D/solo" "X=foo; env -C $_P bash -c \"echo \$X; git add \\\$1\" _ -A"
_assert_block "CW34b: PIN … git add in the primary (C4 allowed)"
_run_in "$_D/norepo" 'set -- --hard; env -C /tmp bash -c "git reset $1" _ x'
_assert_block "CW35: FIX the outer shell's \$1 in a double-quoted script (C4 allowed; bash resets --hard)"
_run_in "$_D/norepo" "set -- --soft; env -C /tmp bash -c \"git reset \\\$1\" _ --hard"
_assert_block "CW35b: PIN an escaped \$1 reads the operand, not the outer \$1"
_run_in "$_D/norepo" "F=--soft; R=echo; R=read; env -C /tmp \$R 'F'; \$R 'F'; git reset \$F"
_assert_block "CW36: PIN a write scan inside the reading is not memoised: its marks are put back, the later real scan still runs"
_run_in "$_D/norepo" "D='/tmp git'; env -C \$D reset --hard"
_assert_block "CW37: FIX an unquoted directory the outer shell splits moves the wrapper's argv (bash runs git reset --hard)"
_run_in "$_D/norepo" "D='/tmp git'; env --chdir=\$D reset --hard"
_assert_block "CW37b: FIX … --chdir=\$D"
_run_in "$_D/norepo" "D='/tmp git'; env -C\$D reset --hard"
_assert_block "CW37c: FIX … -C\$D"
_run_in "$_D/norepo" "D='/tmp git'; sudo -D \$D reset --hard"
_assert_block "CW37d: FIX … sudo -D"
_run_in "$_D/norepo" "D='/tmp -i git'; env -C \$D reset --hard"
_assert_block "CW37e: FIX a split field that is a wrapper flag (bash: env -C /tmp -i git)"
_run_in "$_D/norepo" "D=/x; if a; then D='/tmp git'; fi; env -C \$D reset --hard"
_assert_block "CW37f: FIX one value of several splits"
_run_in "$_D/norepo" "D='/tmp echo'; env -C \$D git reset --hard"
_assert_block "CW37g: STATED the body's own reading stays: bash runs echo, HEAD refuses its literal git reset --hard"
_run_in "$_D/norepo" 'F=--hard; env -C /tmp git reset $F; git -c core.hooksPath=/dev/null status'
_assert_block "CW38: FIX the reading is walked in a string naming core.hooksPath too (the link table judges every link since 2026-11-11)"
_run_in "$_D/norepo" "D='/tmp git'; env -C \$D -C $_D/norepo reset --hard"
_assert_block "CW39: FIX an earlier directory flag that splits, a later one literal (bash runs git -C … reset --hard)"
_run_in "$_D/norepo" 'D=; F=--hard; env --chdir=$D git reset $F'
_assert_allow "CW40: PIN chdir to an empty string fails: bash runs nothing (C6 refused)"
_run_in "$_D/norepo" 'D=; F=--hard; env -C "$D" git reset $F'
_assert_block "CW40b: STATED … double-quoted reads on: a known empty value may be a branch's (bash runs nothing)"
_C=$(python3 -I -c "print('F=x; ' + ('env -C /tmp ' * 8 + 'echo \$F; ') * 94 + 'git reset --hard')")
_run_in "$_D/norepo" "$_C"
_assert_block "CW41: PIN readings spend a pool of their own: the real command after them is still judged (C6 lost it)"
_run_in "$_D/norepo" 'F=--hard; env -C $(printf /tmp) git reset $F'
_assert_block "CW42: FIX a substitution in the directory word is no proven empty directory (C7 allowed)"
_run_in "$_D/norepo" "echo 'git reset --hard' | env -C /tmp sudo -s"
_assert_block "CW43: FIX a wrapped stdin shell found through the wrapper (C7 allowed)"
_run_in "$_D/norepo" "echo 'git reset --hard' | env -C /a env -C /b bash"
_assert_block "CW43b: FIX … through a second chdir wrapper"
_run_in "$_D/norepo" "echo 'git reset --hard' | env -C /tmp wsl"
_assert_block "CW43c: FIX … bare wsl"
_run_in "$_D/norepo" 'echo hi | env -C /tmp git status'
_assert_allow "CW43d: PIN a pipe into no shell moves nothing"
_run_in "$_D/norepo" "D=' /tmp git'; env --chdir=\$D reset --hard"
_assert_allow "CW44: PIN the whole word splits: --chdir= keeps its empty value, env runs nothing (C8 refused)"
_run_in "$_D/norepo" "D=' /tmp git'; env -C\$D reset --hard"
_assert_block "CW44b: FIX … -C takes the next field (bash runs git reset --hard)"
_run_in "$_D/norepo" 'D=; env -C$D /tmp git reset --hard'
_assert_block "CW45: FIX an empty glued directory leaves the flag to take the next word (C9 allowed; bash resets in /tmp)"
_run_in "$_D/norepo" 'D=; F=--hard; env -C$D -C /tmp git reset $F'
_assert_allow "CW45b: PIN … so a second -C is its directory: env cannot enter -C, bash runs nothing (C9 refused)"
_run_in "$_D/norepo" 'D=; read D <<< /tmp; F=--hard; env --chdir="$D" git reset $F'
_assert_block "CW46: FIX a value a runtime write may change is no proven empty directory (C10 allowed)"
_run_in "$_D/norepo" "D=\$'/tmp/with\\vgit'; env -C \$D push --force"
_assert_allow "CW47: PIN a vertical tab breaks no field: bash runs push (C10 refused)"
_run_in "$_D/norepo" "D=\$'/tmp/with\\vbreak'; F=--hard; env -C \$D git reset \$F"
_assert_block "CW47b: PIN … the reading keeps the wrapped words"
_run_in "$_D/norepo" 'D=; read D <<< /tmp; F=--hard; env -C $D git reset $F'
_assert_block "CW48: FIX a runtime-written directory takes no field re-read from its stale value (C11 allowed)"
_run_in "$_D/norepo" 'F=--hard; if false; then D=; fi; env --chdir="${D-/tmp}" git reset $F'
_assert_block "CW49: FIX a branch's empty value is no proven empty directory (C12 allowed; bash resets in /tmp)"
_run_in "$_D/norepo" "D='/tmp git'; if false; then read D; fi; env -C \$D reset --hard"
_assert_block "CW50: FIX a value a dead write leaves in place still splits (C12 allowed)"
_run_in "$_D/norepo" 'F=--hard; systemd-run --working-directory= git reset $F'
_assert_block "CW51: FIX systemd-run reads an empty directory as unset and runs (C14 allowed; bash resets)"
_run_in "$_D/norepo" 'env -C /tmp git push origin "$BRANCH"'
_assert_allow "CW52: PIN an unknown word in a plain push stays allowed, as the bare push"
_run_in "$_D/norepo" 'F=--soft; env -C /tmp git reset $F'
_assert_allow "CW25: PIN a harmless value stays allowed"
_run_in "$_D/norepo" 'F=--hard; env -C /tmp echo git reset $F'
_assert_allow "CW26: PIN echo stays echo"
_run_in "$_D/norepo" "env -C /tmp git commit -m '\$F'"
_assert_allow "CW27: PIN a quoted \$ stays a literal message"
_run_in "$_D/solo" "G=echo; env -C $_P \$G clean -fd"
_assert_allow "CW28: PIN a head naming echo alone stays allowed"
_run_in "$_P" "D=$_D/solo; env -C \$D git add -A"
_assert_allow "CW29: PIN the directory word leaves the primary: no new refusal"

# wsl -e runs its words as they are: the same token path as a chdir wrapper. Without -e they are a shell line.
_run_in "$_D/norepo" 'F=--hard; wsl -e git reset $F'
_assert_block "CW-W1: FIX a reference behind wsl -e"
_run_in "$_D/norepo" 'wsl -e git reset $(echo --hard)'
_assert_block "CW-W2: FIX a substitution behind wsl -e"
_run_in "$_D/norepo" 'G=git; wsl -e $G reset --hard'
_assert_block "CW-W3: FIX a \$G head behind wsl -e"
_run_in "$_D/solo" "D=$_P; wsl --cd \$D -e git clean -fd"
_assert_block "CW-W4: FIX the directory word: wsl --cd \$D -e"
_run_in "$_D/solo" "D=$_P; wsl --cd \$D git clean -fd"
_assert_block "CW-W5: FIX … a shell line"
_run_in "$_D/solo" "D=$_P; wsl --cd \"\$D\" git clean -fd"
_assert_block "CW-W6: FIX … double-quoted"
_run_in "$_D/norepo" 'wsl -e sh -s <<< "git reset --hard"'
_assert_block "CW-W7: PIN wsl -e sh -s still reads its stdin"
_run_in "$_D/norepo" 'wsl -e echo git reset --hard'
_assert_allow "CW-W8: PIN echo stays echo behind wsl -e"

# ── Per-reference provenance (2026-11-05, docs/decisions.md): what the tokenizer's K12 record and a second reading of
# the source agree on narrows three readings. tests/fixtures/extractor-provenance/cells.jsonl: each FIX shape runs no git
# under an argv-printing git and fails on the 4bd23c03 lib; each PIN holds that lib's verdict, the lost-refusal shapes of
# the design's review passes among them. Ground truth: reports/2026-11-05-presteer-extractor-per-reference-expansion-provenance-evidence/.
while IFS= read -r _l; do
  [[ -n "$_l" ]] || continue
  _k=$(jq -r .guard <<<"$_l"); _w=$(jq -r .w <<<"$_l"); _n=$(jq -r .n <<<"$_l"); _c=$(jq -r .c <<<"$_l")
  if [[ "$_w" == shared ]]; then _run_in "$_D/shared" "$_c"; else _run "$CWD" "$_c"; fi
  if [[ "$_k" == block ]]; then _assert_block "$_n"; else _assert_allow "$_n"; fi
done < "$REPO/tests/fixtures/extractor-provenance/cells.jsonl"

# ── STDIN PRODUCERS (2026-11-07, docs/decisions.md): the script printf / echo hands a shell is bash's own output
# (format applied, reused over the operands; echo's escapes), read beside HEAD's operands-joined text. Each FIX ran
# the reset / add under an argv-printing git and was allowed on the deb94bba lib; each PIN holds that lib's verdict.
# Ground truth: reports/2026-11-07-presteer-extractor-printf-stdin-script-evidence/.
_run_in "$_D/norepo" "printf '%s\n' 'git reset --hard' | bash"
_assert_block "SP-G1: FIX printf's format is applied to a piped script"
_run_in "$_D/norepo" "bash <(printf '%s\n' 'git reset --hard')"
_assert_block "SP-G2: FIX … a process-substituted script file"
_run_in "$_D/norepo" "printf '%s\n' ':' 'git reset --hard' | bash"
_assert_block "SP-G3: FIX … the format reused over every operand"
_run_in "$_D/norepo" "source <(printf '%s\n' ':' 'cd $_D/shared'); git add -A"
_assert_block "SP-G4: FIX … a sourced script's cd reaches the shared primary"
_run_in "$_D/norepo" "printf 'git status\ngit reset --hard\n' | bash"
_assert_block "SP-G5: FIX a format's own escapes split the script into lines"
_run_in "$_D/norepo" "echo -e 'git status\ngit reset --hard' | bash"
_assert_block "SP-G6: FIX echo -e escapes split the script into lines"
_run_in "$_D/norepo" "bash < <(printf '%b\n' 'git status\ngit reset --hard')"
_assert_block "SP-G7: FIX a %b operand's escapes, through < <()"
_run_in "$_D/norepo" "printf 'git re\0set --hard\n' | bash"
_assert_block "SP-G8: FIX bash drops a NUL byte from the script it reads"
_run_in "$_D/norepo" "printf '%s\n' 'cd $_D/shared' 'git add -A' | bash"
_assert_block "SP-G9: FIX a piped script's cd reaches the shared primary"
_run_in "$_D/norepo" "printf '%(%F)T\ngit reset --hard\n' -1 | bash"
_assert_block "SP-G10: FIX a conversion the model does not apply leaves the script unknown"
_run_in "$_D/norepo" "printf 'git reset --hard' | bash"
_assert_block "SP-G11: PIN a format-only printf (HEAD's reading)"
_run_in "$_D/norepo" "printf 'git status' | bash"
_assert_allow "SP-G12: PIN a printf script that runs no gated command"
_run_in "$_D/norepo" "printf -v x 'git reset --hard' | bash"
_assert_allow "SP-G13: PIN printf -v writes nothing to the pipe"
_run_in "$_D/norepo" "printf '%s %s\n' git reset --hard | bash"
_assert_allow "SP-G14: PIN the reused format runs 'git reset' and '--hard' as two lines"
_run_in "$_D/norepo" "printf '%q\n' 'git reset --hard' | bash"
_assert_allow "SP-G15: PIN %q makes one word, a command bash does not find"
_run_in "$_D/norepo" "D=$_D/shared; source <(printf '%s\n' 'IFS=:' ':; cd \$D; git add -A')"
_assert_block "SP-G16: PIN an extra reading's IFS= never reaches HEAD's reading (codex review 1)"
_run_in "$_D/norepo" "printf '%s\n' 'git reset --hard' \"\$(cat /dev/null)\" | bash"
_assert_block "SP-G17: FIX an operand holding a file-read substitution (codex review 1)"
_run_in "$_D/norepo" "printf 'git \"%q\" --hard\n' reset | bash"
_assert_block "SP-G18: FIX %q is bash's own quoting inside the format (codex review 1)"
_run_in "$_D/norepo" "printf ': %.2s\ngit reset --hard\n' 'é\"' | bash"
_assert_block "SP-G19: FIX precision counts bytes: a non-ASCII value under it is unknown (codex review 2)"
_run_in "$_D/norepo" "X='git re\\0163et --hard'; echo -e \"\$X\" | bash"
_assert_block "SP-G20: FIX echo -e applies its escapes to a run-time value: unknown (codex review 2)"
_run_in "$_D/norepo" "X=-n; echo \"\$X\" 'git reset --hard' | bash"
_assert_block "SP-G21: FIX a run-time word where echo takes options is read without it too (codex review 4)"
_run_in "$_D/norepo" "shopt -s xpg_echo; X='git re\\0163et --hard'; echo \"\$X\" | bash"
_assert_block "SP-G22: FIX xpg_echo applies escapes to a run-time value: unknown (codex review 4)"
_run_in "$_D/norepo" "printf 'G9223372036854775807=reset; git \"\$G%d\" --hard\n' 9223372036854775808 | bash"
_assert_block "SP-G23: FIX %d clamps to the 64-bit bound, as bash's strtoimax (codex review 4)"
_run_in "$_D/norepo" "sh -c 'X=\"git re\\0163et --hard\"; echo \"\$X\" | sh'"
_assert_block "SP-G24: FIX sh's echo applies escapes to a run-time value: unknown"
_run_in "$_D/norepo" "X=status; printf 'git %s\n' \"\$X\" | bash"
_assert_block "SP-G25: PIN (stated over-refusal) a run-time value in printf's %s is unknown (codex review 21)"
_run_in "$_D/norepo" "X=-n; echo \"\$X\" -n 'git reset --hard' | bash"
_assert_block "SP-G26: FIX echo reads on past a run-time option word, through literal options (codex review 5)"
_run_in "$_D/norepo" "X=reset; printf \"git '%s' --hard\n\" \"\$X\" | bash"
_assert_block "SP-G27: FIX a run-time value the format puts inside single quotes is unknown (codex review 5)"
_run_in "$_D/norepo" "X=re; printf 'git %sset --hard\n' \"\$X\" | bash"
_assert_block "SP-G28: FIX a run-time value followed by a name character is unknown (codex review 6)"
_run_in "$_D/norepo" "X=EOF; printf 'cat <<%s\nignored\nEOF\ngit reset --hard\n' \"\$X\" | bash"
_assert_block "SP-G29: FIX a run-time value as a heredoc delimiter is unknown (codex review 6)"
_run_in "$_D/norepo" "D=$_D/shared; printf 'cd %s && git add -A\n' \"\$D\" | bash"
_assert_block "SP-G30: FIX a run-time value at a clean spot is read with its value pasted"
_run_in "$_D/norepo" "X=OF; printf 'cat <<E%s\nEOF\ngit reset --hard\n' \"\$X\" | bash"
_assert_block "SP-G31: FIX a run-time value after any heredoc operator is unknown (codex review 7)"
_run_in "$_D/norepo" "X=-n; echo \"\$X\" 'git \\reset --hard' | bash"
_assert_block "SP-G32: FIX past a dropped echo option word, the reading without escapes too (codex review 7)"
_run_in "$_D/norepo" "X=re; printf 'git %s\0set --hard\n' \"\$X\" | bash"
_assert_block "SP-G33: FIX a run-time value's neighbours are read past a dropped NUL (codex review 8)"
_run_in "$_D/norepo" "X=reset; printf \"echo \\\"\\\$(git '%s' --hard)\\\"\n\" \"\$X\" | bash"
_assert_block "SP-G34: FIX a run-time value inside a substitution the output opens is unknown (codex review 9)"
_run_in "$_D/norepo" "X=reset; printf \"echo \\\"\\\$\0(git '%s' --hard)\\\"\n\" \"\$X\" | bash"
_assert_block "SP-G35: FIX the context checks read the text past a dropped NUL (codex review 10)"
_run_in "$_D/norepo" "bash -c 'printf \"git %s --hard\n\" \"\$@\" | bash' _ status reset"
_assert_block "SP-G36: FIX a producer word reading its own frame (\"\$@\") is unknown (codex review 11)"
_run_in "$_D/norepo" "bash -c 'echo \"\$1\" | bash' _ 'git reset --hard'"
_assert_block "SP-G37: FIX a positional kept as written is unknown, echo included (codex review 11)"
_run_in "$_D/norepo" "X='-n git'; echo \$X reset --hard | bash"
_assert_block "SP-G38: FIX a field-split run-time word in echo's option position is unknown (codex review 12)"
_run_in "$_D/norepo" "IFS=:; X=reset; printf 'git %s --hard\n' \"\$X\" | bash"
_assert_block "SP-G39: FIX a run-time value in a string naming IFS is unknown (codex review 13)"
_run_in "$_D/norepo" "OLDPWD=reset; printf 'git %s --hard\n' ~- | bash"
_assert_block "SP-G40: FIX an unquoted tilde operand is unknown (codex review 14)"
_run_in "$_D/norepo" "X=re; printf 'git %s\\\\
set --hard\n' \"\$X\" | bash"
_assert_block "SP-G41: FIX the context checks read past a line continuation (codex review 15)"
_run_in "$_D/norepo" "declare I''FS=:; X=reset; printf 'git %s --hard\n' \"\$X\" | bash"
_assert_block "SP-G42: FIX a string naming IFS through quotes (codex review 15)"
_run_in "$_D/norepo" "shopt -s xpg_''echo; X='git re\\0163et --hard'; echo \"\$X\" | bash"
_assert_block "SP-G43: FIX a string naming xpg_echo through quotes (codex review 15)"
_run_in "$_D/norepo" "Y=; X=reset; printf 'git \${Y:-%s} --hard\n' \"\$X\" | bash"
_assert_block "SP-G44: FIX a run-time value inside a parameter expansion is unknown (codex review 16)"
_run_in "$_D/norepo" "X=reset; printf 'git %s --hard\n' \"'\$X'\" | bash"
_assert_block "SP-G45: FIX a run-time word with quotes in its own literal part is unknown (codex review 17)"
_run_in "$_D/norepo" "shopt -s xpg_{echo,echo}; X='git re\\0163et --hard'; echo \"\$X\" | bash"
_assert_block "SP-G46: FIX an echo run-time word is unknown however xpg_echo was set (codex review 18)"
_run_in "$_D/norepo" "declare I{F,F}S=:; X=reset; printf 'git %s --hard\n' \"\$X\" | bash"
_assert_block "SP-G47: FIX a run-time word where the walk holds IFS written is unknown (codex review 18)"
_run_in "$_D/norepo" "X='git status'; echo -E \"\$X\" | bash"
_assert_block "SP-G48: PIN (stated over-refusal) an echo word with a run-time value is unknown, -E included (codex review 20)"
_run_in "$_D/norepo" "X=G; printf '%s=reset; git \"\$G\" --hard\n' \"\$X\" | bash"
_assert_block "SP-G49: FIX a run-time value at an assignment name is unknown (codex review 20)"
_run_in "$_D/norepo" "set -o posix; shopt -s xpg_echo; X=':\\ngit re\\0163et --hard'; echo -E \"\$X\" | bash"
_assert_block "SP-G50: FIX -E proves nothing in posix mode with xpg_echo (codex review 20)"
_run_in "$_D/norepo" "env printf 'git reset --hard\\c' | bash"
_assert_block "SP-G51: FIX an external printf is not modelled as the builtin (codex review 20)"
_run_in "$_D/norepo" "command printf 'git status\n' | bash"
_assert_allow "SP-G52: PIN printf behind command is the builtin, still read"
_run_in "$_D/norepo" "X=G; printf 'for %s in reset; do git \"\$G\" --hard; done\n' \"\$X\" | bash"
_assert_block "SP-G53: FIX a run-time value as a for name is unknown (codex review 21)"
_run_in "$_D/norepo" "echo : {':; git reset --hard',} | bash"
_assert_block "SP-G54: FIX an echo brace word is expanded before it is read, or unknown (codex review 21)"
_run_in "$_D/norepo" "printf 'git %s\n' {status,status} | bash"
_assert_allow "SP-G55: PIN a literal brace operand is expanded and read"
_run_in "$_D/norepo" "OLDPWD=reset; printf 'git %s --hard\n' {~-,sta'tus'} | bash"
_assert_block "SP-G56: FIX a tilde out of brace expansion is unknown (codex review 22)"
_run_in "$_D/norepo" "enable -n printf; command printf 'git reset --hard\\c' | bash"
_assert_block "SP-G57: FIX a disabled builtin leaves printf external (codex review 22)"
_run_in "$_D/norepo" "en{a..a}ble -n printf; command printf 'git reset --hard\\c' | bash"
_assert_block "SP-G58: FIX enable spelled through a brace is read from the walk (codex review 23)"
_run_in "$_D/norepo" "echo enable; printf 'git status\n' | bash"
_assert_allow "SP-G59: PIN the word enable as an argument changes nothing"
_run_in "$_D/norepo" "set -o posix; shopt -s xpg_echo; echo -e 'case X in\\ngit reset --hard' | bash"
_assert_block "SP-G60: FIX echo printing its option words is read too (codex review 24)"
_run_in "$_D/norepo" "sh -c \"printf ': \\\\\\\"\\\\ngit reset --hard\\\\n' | bash\""
_assert_block "SP-G61: FIX a producer dash runs is unknown (codex review 24)"
_run_in "$_D/norepo" "printf ': #'"$'\r'"'\\ngit reset --hard\\n' | bash"
_assert_block "SP-G62: FIX a carriage return the tokenizer splits on makes the producer unknown (codex review 25)"
_run_in "$_D/norepo" "printf 'case\\r X in\\ngit reset --hard\\n' | bash"
_assert_block "SP-G63: FIX a carriage return printf writes makes the output unknown (codex review 26)"
_run_in "$_D/norepo" "bash -c $'printf \\': #\\'\\r\\'\\\\ngit reset --hard\\\\n\\' | bash'"
_assert_block "SP-G64: FIX a carriage return in a decoded body makes the producer unknown (codex review 27)"
_run_in "$_D/norepo" "bash -c \"set +B; printf 'cat <<{E,E}\\n%s\\ngit reset --hard\\n' {E,E} | bash\""
_assert_block "SP-G65: FIX braces are read literal too (set +B in a body) (codex review 27)"
_run_in "$_D/norepo" "SHELL=/bin/sh flock $_D/lk -c \"printf ': \\\\\\\"\\ngit reset --hard\\n' | bash\""
_assert_block "SP-G66: FIX a producer a wrapper runs through \$SHELL is foreign (claude review 28)"
_run_in "$_D/norepo" "eval \"printf 'git status\\n' | bash\""
_assert_allow "SP-G67: PIN a producer in an eval body is still read"

# ── DIRECTORY STACK (2026-11-09, brief 2026-11-05-git-guard-popd-read-as-cd-minus-loses-a-deeper-pushd-stack) ──
# Each shape ground-truthed through the shell oracle (reports/2026-11-09-presteer-git-guard-popd-stack-evidence/
# cells.oracle.out: the primary as /usr, the session dir as /proc, OLDPWD unset and not exported). FIX: bash runs the
# git command in the primary and the pre-change guard allows it (rc 0): DS1, DS5, DS6, DS7, DS8, DS9, DS10, DS11, DS12, DS13, DS14, DS18, DS19, DS20, DS21, DS22, DS24, DS25, DS27, DS28, DS31, DS32, DS33, DS34, DS35, DS36, DS37, DS38, DS39, DS40, DS42, DS43, DS44.
# PIN: the same verdict on both guards; DS4 and DS15 are the pre-change `cd -` reading's over-refusals, kept (bash
# is in /tmp). OVER: stated over-refusals the change adds (fail on the pre-change guard): DS23, DS26, DS29 (a child
# scope's stack levels and OLDPWD are read as possibly absent, since a `bash -c` child shares the subshell's scope id;
# past STACK_OPS_CAP stack records a later git command is refused).
_P="$_D/shared"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; pushd /; popd; popd; git add -A"
_assert_block "DS1: FIX two pops after three pushes return to the first directory (the brief's shape)"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; popd; git add -A"
_assert_block "DS2: PIN one pop returns to the primary"
_run_in "$_D/norepo" "pushd /tmp; popd; git add -A"
_assert_allow "DS3: PIN a pop back to the session dir"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; popd +1; git add -A"
_assert_block "DS4: PIN popd +1 stays in /tmp: the cd - reading's refusal is kept (stated over-refusal)"
_run_in "$_D/norepo" "cd $_P; popd; git add -A"
_assert_block "DS5: FIX popd on an empty stack fails and the shell stays in the primary"
_run_in "$_D/norepo" "pushd -n $_P; popd; git add -A"
_assert_block "DS6: FIX pushd -n puts the primary on the stack; popd goes there"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; pushd /; pushd +2; git add -A"
_assert_block "DS7: FIX pushd +2 rotates the list to the primary"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; pushd /; pushd -1; git add -A"
_assert_block "DS8: FIX pushd -1 rotates to the entry one above the bottom, the primary"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; pushd /; popd -n; popd; git add -A"
_assert_block "DS9: FIX popd -n drops /tmp without a cd; the next popd reaches the primary"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; pushd /; popd --; popd; git add -A"
_assert_block "DS10: FIX popd -- pops as popd does"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; ( pushd /; popd; popd; git add -A )"
_assert_block "DS11: FIX a subshell starts with its parent's stack"
_run_in "$_D/norepo" "S='pushd $_P; pushd /tmp; pushd /; :'; eval \"\$S\"; popd; popd; git add -A"
_assert_block "DS12: FIX an eval reading's stack is joined back (DIRECTORY JOINS)"
_run_in "$_D/norepo" "pushd $_P; pushd \"\$X\"; pushd /; popd; popd; git add -A"
_assert_block "DS13: FIX a run-time pushd operand still pushes the primary"
_run_in "$_D/norepo" "pushd -n $_P; pushd -; popd; git add -A"
_assert_block "DS14: FIX pushd - with no OLDPWD fails; the stack keeps the primary"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; dirs -c; popd; git add -A"
_assert_block "DS15: PIN dirs -c empties the stack (bash stays in /tmp): the cd - reading's refusal is kept"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; dirs -c; pushd /; popd; git add -A"
_assert_allow "DS16: PIN after dirs -c the pop returns to /tmp"
_run_in "$_D/norepo" "pushd $_D/solo; pushd /tmp; pushd /; popd; popd; git add -A"
_assert_allow "DS17: PIN the same stack over a repo that is not a shared primary"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; ( dirs -c ); pushd /; popd; popd; git add -A"
_assert_block "DS18: FIX dirs -c in a subshell leaves the parent's stack"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; pushd /; popd -2; popd; git add -A"
_assert_block "DS19: FIX popd -2 drops /tmp; the next popd reaches the primary"
_run_in "$_D/norepo" "D=/tmp; [ -d / ] && D=$_P; pushd \$D; pushd /; pushd /tmp; popd; popd; git clean -fd"
_assert_block "DS20: FIX an alternative value of a pushd operand keeps its own stack"
_run_in "$_D/norepo" "pushd $_P >/dev/null; pushd /tmp >/dev/null; pushd / >/dev/null; popd >/dev/null; popd >/dev/null; git checkout -b x"
_assert_block "DS21: FIX the same with redirections, through the checkout arm"
_run_in "$_D/norepo" "cd /tmp; pushd $_P; bash -c 'popd; git add -A'"
_assert_block "DS22: FIX a bash -c child starts with an empty stack: its popd fails and the shell stays in the primary"
_run_in "$_D/norepo" "pushd $_P; ( popd; git add -A )"
_assert_block "DS23: OVER a subshell's popd also keeps its own directory (bash returns to the session dir)"
_run_in "$_D/norepo" "cd /tmp; cd $_P; bash -c 'pushd -; git add -A'"
_assert_block "DS24: FIX a bash -c child may start without OLDPWD: its pushd - may fail and stay in the primary"
_run_in "$_D/norepo" "cd /tmp; cd $_P; bash -c 'cd -; git add -A'"
_assert_block "DS25: FIX the same for cd - in a bash -c child"
_run_in "$_D/norepo" "cd /tmp; cd $_P; ( cd -; git add -A )"
_assert_block "DS26: OVER a subshell keeps OLDPWD (bash adds in /tmp), read as maybe unset"
_run_in "$_D/norepo" "cd $_P; pushd -n ~+; cd /tmp; cd /; popd; git add -A"
_assert_block "DS27: FIX bash expands ~+ when the pushd -n runs, so popd returns to the primary"
_run_in "$_D/norepo" "pushd $_P; dirs -c -- x; cd /tmp; cd $_P; popd; git add -A"
_assert_block "DS28: FIX dirs -c -- x clears the stack (words after -- are ignored): popd fails and the shell stays in the primary"
_run_in "$_D/norepo" "pushd /tmp; pushd /; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; pushd +1; git status"
_assert_block "DS29: OVER past 32 pushd / popd / dirs records the model stops and a later git command is refused (fail closed)"
_run_in "$_D/norepo" "pushd /tmp/d0; pushd /tmp/d1; pushd /tmp/d2; pushd /tmp/d3; pushd /tmp/d4; pushd /tmp/d5; pushd /tmp/d6; pushd /tmp/d7; pushd /tmp/d8; pushd /tmp/d9; pushd /tmp/d10; pushd /tmp/d11; pushd /tmp/d12; pushd /tmp/d13; pushd /tmp/d14; pushd /tmp/d15; pushd /tmp/d16; pushd /tmp/d17; pushd /tmp/d18; pushd /tmp/d19; pushd /tmp/d20; pushd /tmp/d21; pushd /tmp/d22; pushd /tmp/d23; pushd /tmp/d24; pushd /tmp/d25; pushd /tmp/d26; pushd /tmp/d27; pushd /tmp/d28; pushd /tmp/d29; pushd /tmp/d30; pushd /tmp/d31; pushd /tmp/d32; pushd /tmp/d33; pushd /tmp/d34; pushd /tmp/d35; pushd /tmp/d36; pushd /tmp/d37; pushd /tmp/d38; pushd /tmp/d39; pushd /tmp/d40; pushd /tmp/d41; pushd /tmp/d42; pushd /tmp/d43; pushd /tmp/d44; pushd /tmp/d45; pushd /tmp/d46; pushd /tmp/d47; pushd /tmp/d48; pushd /tmp/d49; pushd /tmp/d50; pushd /tmp/d51; pushd /tmp/d52; pushd /tmp/d53; pushd /tmp/d54; pushd /tmp/d55; pushd /tmp/d56; pushd /tmp/d57; pushd /tmp/d58; pushd /tmp/d59; pushd /tmp/d60; pushd /tmp/d61; pushd /tmp/d62; popd -n ''; popd -n ''; popd -n ''; popd -n ''; popd -n ''; popd -n ''; popd -n ''; popd -n ''; popd -n ''; popd -n ''; cd $_P; git add -A"
_assert_block "DS30: PIN 63 levels and ten unknown-but-kept pops stay well inside the deadline (review 3's slow shape)"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; pushd ++1; git add -A"
_assert_block "DS31: FIX bash reads ++1 as index 1 (a second sign is legal): the rotation reaches the primary"
_run_in "$_D/norepo" "pushd $_P; dirs -c ++0; popd; git add -A"
_assert_block "DS32: FIX dirs -c ++0 clears the stack (++0 is a legal index): popd fails and the shell stays in the primary"
_run_in "$_D/norepo" "cd $_P; cd /tmp; d=/dev; if false; then d=/dev; else d=-; fi; pushd \$d; git add -A"
_assert_block "DS33: FIX an alternative form that resolves to '-' goes to OLDPWD, the primary"
_run_in "$_D/norepo" "cd /tmp; cd $_D; if false; then d=-; else d=shared; fi; cd \$d; git add -A"
_assert_block "DS34: FIX a later relative form is read from the directory before it, not an earlier cd's"
_run_in "$_D/norepo" "d=$_P; if false; then d=/a1; elif false; then d=/a2; elif false; then d=/a3; elif false; then d=/a4; elif false; then d=/a5; elif false; then d=/a6; elif false; then d=/a7; elif false; then d=/a8; elif false; then d=/a9; elif false; then d=/a10; fi; f=/tmp; if false; then f=/b1; elif false; then f=/b2; elif false; then f=/b3; elif false; then f=/b4; elif false; then f=/b5; elif false; then f=/b6; elif false; then f=/b7; elif false; then f=/b8; elif false; then f=/b9; elif false; then f=/b10; fi; e=.; if false; then e=x; elif false; then e=y; fi; cd \$d; cd \$e; pushd /; cd \$f; cd \$e; pushd /; pushd -n +1; c=true; if true; then c=popd; fi; \$c; git add -A"
_assert_block "DS35: FIX a popd in a reading that reaches an over-full level marks the scope it joins (review 5)"
_run_in "$_D/norepo" "pushd -n -; pushd -n $_P; pushd -n /tmp; pushd -1; git add -A"
_assert_block "DS36: FIX pushd -n - pushes the word - itself, so pushd -1 rotates to the primary"
_run_in "$_D/norepo" "pushd -n $_P /tmp; popd; git add -A"
_assert_block "DS37: FIX pushd -n DIR ignores the words after DIR and pushes it"
_run_in "$_D/norepo" "pushd -n $_P; pushd -n -- -; popd; pushd +2; git add -A"
_assert_block "DS38: FIX a popd reaching a pushed - with no OLDPWD is refused and leaves the stack"
_run_in "$_D/norepo" "cd $_P; cd /tmp; pushd +3 +0; cd -; git add -A"
_assert_block "DS39: FIX pushd refuses at its first index out of range (the stack is empty), so cd - returns to the primary"
_run_in "$_D/norepo" "pushd -n /tmp; pushd -n $_P; pushd +5 +2; popd; git add -A"
_assert_block "DS40: FIX pushd +5 +2 is refused at +5, so the stack is unchanged and popd reaches the primary"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; popd \"\$Y\"; git add -A"
_assert_block "DS41: PIN a run-time popd word: the shell stays in /tmp or reaches the primary"
_run_in "$_D/norepo" "pushd -n $_P; pushd -- -; popd; git add -A"
_assert_block "DS42: FIX pushd -- - is pushd -: with no OLDPWD it is refused and pushes nothing, so popd reaches the primary"
_run_in "$_D/norepo" "X=\$(printf %s -n); pushd \$X $_P; cd /tmp; cd /; popd; git add -A"
_assert_block "DS43: FIX a run-time word before a literal operand (here -n) may push the operand: popd reaches the primary"
_run_in "$_D/norepo" "pushd $_P; pushd /tmp; pushd /; ( popd +1; popd; git add -A )"
_assert_block "DS44: FIX popd +1 in a subshell drops /tmp without a cd; the next popd reaches the primary"

# ── A $NAME head under a literal IFS (2026-11-11) ─────────────────────────────
# Brief .planning/backlog/2026-11-04-git-guard-head-declined-for-a-literal-ifs-is-never-judged.md. A string
# assigning a literal IFS no longer leaves a $G head unread: each value is walked as a reading per IFS it may
# be split with (bash's default and every literal value assigned), and the head is still listed unknown, so
# the readings only add commands. A chdir wrapper's directory word takes the same IFS readings. Bash's argv for
# every shape: reports/2026-11-11-presteer-git-guard-literal-ifs-head-evidence/cells.oracle.out. FIX cells fail
# on the 3c11176c lib (rc 0); PIN cells pass on both; PRICE is a stated over-refusal the default reading adds.
_run_in "$_D/shared" "IFS=' '; G=git; \$G clean -fd"
_assert_block "IF1: FIX a literal IFS no longer leaves a git head unread (AC-1)"
_run_in "$_D/shared" "IFS=' '; G=git; if false; then G=echo; fi; \$G clean -fd"
_assert_block "IF2: FIX the multi-valued head under a literal IFS (AC-1)"
_run_in "$_D/shared" "IFS=:; G=git:clean; \$G -fd"
_assert_block "IF3: FIX a value split on a non-blank IFS is git clean (AC-2)"
_run_in "$_D/shared" "IFS=\" \"; D=\"/tmp git\"; env -C \$D reset --hard"
_assert_block "IF4: FIX a chdir wrapper's split directory is read under a literal IFS"
_run_in "$_D/shared" "IFS=\$'\\n'; G=\$'git\\nclean'; \$G -fd"
_assert_block "IF5: FIX a newline IFS splits the value"
_run_in "$_D/shared" "IFS=' '; G=git; \$G add -A"
_assert_block "IF6: FIX the add arm judges the head"
_run_in "$_D/shared" "IFS=' '; G=git; \$G switch -c x"
_assert_block "IF7: FIX the switch arm judges the head"
_run_in "$_D/shared" "IFS=,; G='git,clean'; \$G -fd"
_assert_block "IF8: FIX a comma IFS"
_run_in "$_D/shared" "IFS=': '; G='git : clean'; \$G -fd"
_assert_block "IF9: FIX IFS whitespace beside a colon is one break"
_run_in "$_D/shared" "IFS=:; G=git; \${G} clean -fd"
_assert_block "IF10: FIX a braced head"
_run_in "$_D/shared" "IFS=:; G='git:clean:-fd'; \$G"
_assert_block "IF11: FIX every argument from the split value"
_run_in "$_D/shared" "IFS=/; G=git/clean; \$G -fd"
_assert_block "IF12: FIX a slash IFS"
_run_in "$_D/shared" "IFS=' '; G=git; ( \$G clean -fd )"
_assert_block "IF13: FIX in a subshell"
_run_in "$_D/shared" "IFS=:; D=/tmp:git; env -C \$D reset --hard"
_assert_block "IF14: FIX a chdir wrapper's directory split on a colon"
_run_in "$_D/shared" "IFS=' '; D=\"/tmp git\"; env --chdir=\$D reset --hard"
_assert_block "IF15: FIX a glued --chdir= directory under a literal IFS"
_run_in "$_D/shared" "bash -c 'IFS=\" \"; G=git; \$G clean -fd'"
_assert_block "IF16: FIX inside a bash -c body"
_run_in "$_D/shared" "IFS=' '; G=git; \"\$G\" clean -fd"
_assert_block "IF17: FIX a quoted head is one word whatever IFS holds"
_run_in "$_D/shared" "f() { local IFS=:; G=git:clean; \$G -fd; }; f"
_assert_block "IF18: FIX a function's local IFS"
_run_in "$_D/shared" "IFS=t; G=gi; \${G}t clean -fd"
_assert_block "IF19: FIX the literal suffix is never split, even on an IFS character"
_run_in "$_D/shared" "IFS=' '; G=git; sudo \$G clean -fd"
_assert_block "IF20: FIX behind a wrapper"
_run_in "$_D/shared" "IFS=:; G=git:push:--force; \$G origin main"
_assert_block "IF21: FIX the push arm judges the split value"
_run_in "$_D/shared" "IFS=' '; G=echo; \$G reset --hard"
_assert_block "IF22: PIN the head is still listed unknown, so the reset arm's over-refusal is kept"
_run_in "$_D/shared" "IFS=' '; G=echo; \$G clean -fd"
_assert_allow "IF23: PIN a head that is echo under every IFS runs no git"
_run_in "$_D/shared" "IFS=:; G=git::clean; \$G -fd"
_assert_allow "IF24: PIN two colons leave an empty field: bash runs git '' clean -fd"
_run_in "$_D/shared" "IFS=:; G=:git:clean; \$G -fd"
_assert_allow "IF25: PIN a leading colon leaves an empty command word"
_run_in "$_D/shared" "IFS=:; G=git:clean; \$G/x -fd"
_assert_allow "IF26: PIN the suffix joins the last field: git clean/x"
_run_in "$_D/shared" "IFS=:; G=echo:git; \$G clean -fd"
_assert_allow "IF27: PIN echo git clean -fd"
_run_in "$_D/shared" "IFS=' '; G=git; \$G status"
_assert_allow "IF28: PIN a command no arm refuses"
_run_in "$_D/shared" "IFS=:; G='git clean'; \$G -fd"
_assert_block "IF31: PRICE the default IFS reading names git clean; bash runs a command named 'git clean' (stated over-refusal)"
_run_in "$_D/shared" "G=git; \$G clean -fd; IFS=:"
_assert_block "IF32: PIN an IFS assigned after the head (control)"
_run_in "$_D/shared" "IFS=:; D=/dev:/tmp; env -C \$D tee sda"
_assert_allow "IF33: PIN env -C /dev /tmp runs nothing git"
_run_in "$_D/shared" "IFS=' '; G=git; cd /tmp && \$G clean -fd"
_assert_allow "IF34: PIN outside the shared primary"
_run_in "$_D/shared" "IFS=\"\$X\"; G=git; \"\$G\" clean -fd"
_assert_block "IF35: FIX a quoted head is read even when IFS cannot be told (codex pre-steer pass 1)"
_run_in "$_D/shared" "IFS=😀; G=git😀clean; \$G -fd"
_assert_block "IF36: FIX a non-ASCII IFS is one break in a UTF-8 locale (also read as its bytes)"
_run_in "$_D/shared" "IFS=:; D=:/tmp:git; env -C\$D reset --hard"
_assert_block "IF37: FIX a glued -C directory keeps the empty first field"
_run_in "$_D/shared" "IFS=:; G=command; H=git:reset; \$G \$H --hard"
_assert_block "IF38: FIX a head behind a head's reading is read one level down (review 1)"
_run_in "$_D/shared" "IFS=:; D=/tmp:git; E=; env -C \$D\$E reset --hard"
_assert_block "IF39: FIX a directory word of two references (review 1)"
_run_in "$_D/shared" "IFS=\$'\\v:'; G=\$'git:\\vreset'; \$G --hard"
_assert_block "IF40: FIX a vertical tab is IFS whitespace, as bash's isspace() says (review 3)"
_run_in "$_D/shared" "IFS=\$':\\r'; G=\$'git\\r:clean'; \$G -fd"
_assert_block "IF41: FIX a carriage return is IFS whitespace (review 3)"
_run_in "$_D/shared" "IFS=:; G=command; H=env; J=git; \$G \$H \$J clean -fd"
_assert_block "IF42: FIX a chain of single-reading heads is read to its end (review 2)"

# ── MAY-NOT-RUN STRETCHES + EVERY LINK (2026-11-11, brief 2026-11-04-git-guard-missing-directory-rule-takes-the-first-
# link-only). The extractor walks each stretch bash may skip (an `&&` / `||` operand, an if / loop body, a case arm, a
# function body) in an `r` child scope joined back, so the scope keeps the state it had; the MISSING DIRECTORY rule
# judges every link landing at a path. FIX cells fail on the pre-change guard and lib; PIN cells pass on both.
_run_in "$_D/shared" "[ -d nope ] && cd /tmp; git clean -fd"
_assert_block "MR1: FIX a cd behind a failing test may not run: the clean runs in the primary (AC-1)"
_run_in "$_D/shared" "true || cd /tmp; git clean -fd"
_assert_block "MR2: FIX a cd after || may not run (AC-1)"
_run_in "$_D/shared" "if false; then cd /tmp; fi; git clean -fd"
_assert_block "MR3: FIX a cd in an if body may not run (AC-1)"
_run_in "$_D/shared" "f() { cd /tmp; }; git clean -fd"
_assert_block "MR4: FIX a function body never called runs nothing (AC-1)"
_run_in "$_D/shared" "cd /tmp && git clean -fd"
_assert_allow "MR5: PIN a certain cd before && (AC-1)"
_run_in "$_D/shared" "cd /tmp; git clean -fd"
_assert_allow "MR6: PIN a certain cd before ; (AC-1)"
_run_in "$_D/shared" "[ -d /tmp ] && cd /tmp && git clean -fd"
_assert_allow "MR7: PIN a git command in the same && run as the cd is judged in the cd's directory alone"
_run_in "$_D/shared" "if [ -d /tmp ]; then cd /tmp; git clean -fd; fi"
_assert_allow "MR8: PIN a git command in the same if body as the cd"
_run_in "$_D/shared" "[ -d /tmp ] && cd /tmp || git clean -fd"
_assert_block "MR9: FIX after ||, the clean runs when the test failed (in the primary)"
_run_in "$_D/shared" "case \$x in a) cd /tmp;; esac; git clean -fd"
_assert_block "MR10: FIX a cd in a case arm may not run"
_run_in "$_D/shared" "for d in /tmp; do cd \$d; done; git clean -fd"
_assert_block "MR11: FIX a loop body may not run (walked once, as before)"
_run_in "$_D/shared" "function f { cd /tmp; }; git clean -fd"
_assert_block "MR12: FIX the function keyword form"
_run_in "$_D/shared" "true && { cd /tmp; }; git clean -fd"
_assert_block "MR13: FIX a brace group after && is one operand"
_run_in "$_D/shared" "a || b && cd /tmp; git clean -fd"
_assert_block "MR14: FIX an && operand after an || one starts a new stretch"
_run_in "$_D/shared" $'[ -d nope ] &&\n  cd /tmp\ngit clean -fd'
_assert_block "MR15: FIX a newline after && continues the list"
_run_in "$_D/shared" "cd /tmp || exit 1; git clean -fd"
_assert_allow "MR16: PIN the head of an and-or list is certain"
_run_in "$_D/shared" "{ cd /tmp; }; git clean -fd"
_assert_allow "MR17: PIN a brace group at the head is certain"
_run_in "$_D/shared" "case \$x in a) cd /tmp;& b) git clean -fd;; esac"
_assert_block "MR18: FIX an arm reached by fall-through may also run alone"
_run_in "$_D/lane" "cd $_D/shared && cd - && git clean -fdx"
_assert_allow "MR19: PIN a stretch reads OLDPWD as it stood (same shell, the r step)"
_run_in "$_D/lane" "pushd $_D/shared >/dev/null && popd && git clean -fdx"
_assert_allow "MR20: PIN a stretch reads the directory stack as it stood"
_run_in "$_D/shared" "cd /tmp; [ -d nope ] && cd -; git clean -fd"
_assert_block "MR21: FIX a cd - that may not run leaves both directories"
_run_in "$_D/shared" "pushd /tmp >/dev/null; [ -d nope ] && popd; git clean -fd"
_assert_block "MR22: FIX a popd that may not run leaves both directories (stack and OLDPWD stepped with it)"
_run_in "$_D/shared" "cd /tmp; if X; then cd -; else git clean -fd; fi"
_assert_block "MR23: STATED a later sibling body starts in the earlier one's state too (HEAD's reading kept: never less strict)"
_run_in "$_D/shared" "f() { cd /tmp; }; f; git clean -fd"
_assert_block "MR24: PRICE a function's body joins where it is defined, so a call keeps the primary (bash cleans /tmp)"
_run_in "$_D/shared" $'T=/tmp/mr25; mkdir -p $T && cd $T && git init -q\ngit add -A'
_assert_block "MR25: PRICE a git command after an && chain holding a cd runs in the primary when the chain stops early (AC-1's class)"
_run_in "$_D/shared" "( [ -d nope ] && cd /tmp ); git clean -fd"
_assert_block "MR26: PIN a stretch in a subshell never moves the outer shell"
_run_in "$_D/shared" "[ -d nope ] && cd /tmp & git clean -fd"
_assert_block "MR27: PIN a backgrounded list never moves the shell"
_run_in "$_D/norepo" "[ -d nope ] && cd $_D/shared; git clean -fd"
_assert_block "MR28: PIN a cd INTO the primary that may run is still judged there"
mkdir -p "$_D/mr" "$_D/mrU"
_run "$CWD" "if false; then ln -s /tmp $_D/mr/L1; fi; ln -s $_D/enr $_D/mr/L1; git -C $_D/mr/L1 -c core.hooksPath=/dev/null status"
_rh_block "MR29: FIX a dead-branch link never shadows the later link into the enrolled repo (AC-2)" "$_ENR"
_run "$CWD" "ln -s /tmp $_D/mr/L2; git -C $_D/mr/L2 -c core.hooksPath=/dev/null status"
_assert_allow "MR30: PIN a single link out of any enrolled repo (AC-2)"
_run "$CWD" "ln -s /tmp $_D/mr/L3 || ln -s $_D/enr $_D/mr/L3; git -C $_D/mr/L3 -c core.hooksPath=/dev/null status"
_rh_block "MR31: FIX every link landing at the path is judged, not the first" "$_ENR"
_run "$CWD" "G=ln; if false; then G=echo; fi; \$G -s $_D/enr $_D/mr/L4; git -C $_D/mr/L4 -c core.hooksPath=/dev/null status"
_rh_block "MR32: FIX a multi-valued head's readings in a string naming core.hooksPath (fillHeadOnce gate removed)" "$_ENR"
_run "$CWD" "source /dev/stdin <<<'ln -s $_D/enr $_D/mr/L5'; git -C $_D/mr/L5 -c core.hooksPath=/dev/null status"
_rh_block "MR33: FIX a sourced stdin script is walked in a string naming core.hooksPath (sourceScript gate removed)" "$_ENR"
_run "$CWD" "F=-s; env -C /tmp ln \$F $_D/enr $_D/mr/L6; git -C $_D/mr/L6 -c core.hooksPath=/dev/null status"
_rh_block "MR34: FIX a chdir wrapper's reading in a string naming core.hooksPath (chdirReading gate removed)" "$_ENR"
_run_in "$_D/mrU" "[ -d nope ] && cd $_D/enr; git -c core.hooksPath=/dev/null status"
_rh_block "MR35: PIN a cd into the enrolled repo that may run: the override is judged there too" "$_ENR"
_run_in "$_D/norepo" "S='cd $_D/enr; :'; eval \"\$S\"; git -c core.hooksPath=/dev/null status"
_rh_block "MR36: FIX a reading's join in a string naming core.hooksPath (emitJoin and _join_scopes gates removed)" "$_ENR"
mkdir -p "$_D/mr2"
_run_in "$_D/enr" "G=echo; [ -e nope ] && G=ln; \$G -s /tmp L38; mkdir -p L38; git -C L38 -c core.hooksPath=/dev/null status"
_rh_block "MR38: FIX a link that may not run leaves the path's nearest parent judged too (review 2: a reading's ln shadowed mkdir)" "$_ENR"
_run_in "$_D/enr" "source /dev/stdin <<<'[ -e nope ] && ln -s /tmp L39'; mkdir -p L39; git -C L39 -c core.hooksPath=/dev/null status"
_rh_block "MR39: FIX the same through a sourced script (review 2)" "$_ENR"
_run "$CWD" "if false; then ln -s /tmp $_D/enr/L40; fi; mkdir -p $_D/enr/L40; git -C $_D/enr/L40 -c core.hooksPath=/dev/null status"
_rh_block "MR40: FIX a dead-branch link then mkdir inside the enrolled repo (review 2, HEAD-equal)" "$_ENR"
_run "$CWD" "ln -s /tmp $_D/enr/L41; git -C $_D/enr/L41 -c core.hooksPath=/dev/null status"
_rh_block "MR41: PRICE a certain link out of the enrolled repo keeps the enrolled parent as a candidate (none in the 60-day corpus)" "$_ENR"
_run_in "$_D/shared" "for x in; { cd /tmp; }; git clean -fd"
_assert_block "MR42: FIX a for loop's brace body may not run (review 2)"
_run_in "$_D/shared" "select x in; { cd /tmp; }; git clean -fd"
_assert_block "MR43: FIX a select loop's brace body may not run (review 2)"
_run_in "$_D/shared" "for d in /tmp; { cd \$d; }; git -C /tmp status; cd /tmp; git clean -fd"
_assert_allow "MR44: PIN a brace-bodied loop's stretch ends with its brace (a later certain cd is certain)"
_run_in "$_D/shared" "for done in \$NOPE_E; do cd /tmp; done; git clean -fd"
_assert_block "MR45: FIX a loop's name is never a reserved word (review 3)"
_run_in "$_D/shared" "if false; then for fi in a; do :; done; cd /tmp; fi; git clean -fd"
_assert_block "MR46: FIX a loop named fi leaves the if open (review 3)"
_run_in "$_D/shared" "if false; then function fi { :; }; cd /tmp; fi; git clean -fd"
_assert_block "MR47: FIX a function named fi leaves the if open (review 3)"
_run_in "$_D/norepo" "if [ -d d0 ]; then cd d0; else cd e0; fi; if [ -d d1 ]; then cd d1; else cd e1; fi; if [ -d d2 ]; then cd d2; else cd e2; fi; if [ -d d3 ]; then cd d3; else cd e3; fi; git status"
_assert_block "MR48: STATED four relative if / else cds fill the 64-candidate cap, which refuses any git command (none in the 60-day corpus)"
_run_in "$_D/shared" "if true; then function f { cd /tmp; }; git clean -fd; fi"
_assert_block "MR49: FIX a function keyword after then is a body that may not run (review 4)"
_run_in "$_D/shared" "if false; then f() { :; }; cd /tmp; fi; git clean -fd"
_assert_block "MR50: FIX a name() definition after then keeps the then body a stretch (review 4)"
_run_in "$_D/shared" "! function f { cd /tmp; }; git clean -fd"
_assert_block "MR51: FIX a function keyword after ! (review 4)"
_run_in "$_D/shared" "if false; then 2>&1 fi; cd /tmp; fi; git clean -fd"
_assert_block "MR52: FIX a word after a redirection is no reserved word (review 5)"
_run_in "$_D/shared" "while false; do 2>&1 done; cd /tmp; done; git clean -fd"
_assert_block "MR53: FIX the same for done (review 5)"
_mr54="$(for k in $(seq 1 30); do printf 'ln -s /tmp/mr54z%s %s/mr2/LL; ' "$k" "$_D"; done)$(for k in $(seq 1 30); do printf 'git -C %s/mr2/LL/s%s -c core.hooksPath=/dev/null status; ' "$_D" "$k"; done)"
_run_in "$_D/norepo" "$_mr54"
_assert_block "MR54: STATED thirty links at one path judged thirty times pass the scan budget and are refused (none in the 60-day corpus)"
_mr55="$(for k in $(seq 1 50); do printf 'false && cd /tmp/mr55c%s; ' "$k"; done)ln -s /tmp L; git -C L -c core.hooksPath=/dev/null status"
_run_in "$_D/norepo" "$_mr55"
_assert_block "MR55: STATED fifty skipped cds joined back before an ln spend the guard's 48 realpath forks: the link cannot be told and the override is refused (none in the 60-day corpus)"
_run_in "$_D/enr" 'true && D=$(mktemp -d) && cd "$D" && git -c core.hooksPath=/dev/null status' # mktemp-gate: guard input text (JSON on stdin), never run
_rh_block "MR56: STATED a mktemp directory assigned inside an && stretch gets no PATH HINT, even for a later operand of its own chain (D8 audit, corpus r9: 1 call; relayed to the operator)" "$_UNK"
_run_in "$_D/enr" $'false &&\nD=$(mktemp -d)\ncd "$D"; git -c core.hooksPath=/dev/null status' # mktemp-gate: guard input text (JSON on stdin), never run
_rh_block "MR58: PIN an assignment a stretch may skip gives no PATH HINT outside its chain, after a newline too (review 8)" "$_UNK"
_run_in "$_D/enr" "if false; then 'fi'; D=\$(mktemp -d); fi; git -C \"\$D\" -c core.hooksPath=/dev/null status" # mktemp-gate: guard input text (JSON on stdin), never run
_rh_block "MR59: PIN the same in an if body holding a quoted fi (review 8)" "$_UNK"
_run "$CWD" "( [ -d / ] && { cd $_D/norepo; dirs $'\\x1a'; }; ln -s $_D/enr L60 ); git -c core.hooksPath=/dev/null -C $_D/norepo/L60 commit -m x"
_rh_block "MR60: FIX a link recorded in a scope past the join cap cannot be told (review 10: the skipped join hid where ln ran)" "$_UNK"
_run "$CWD" "( dirs $'\\x1a'; cd $_D/norepo; ln -s $_D/enr L61 ); git -c core.hooksPath=/dev/null -C $_D/norepo/L61 commit -m x"
_rh_block "MR61: FIX the same where the scope is past the cap before its cd (review 10; allowed by the guard before 2026-11-11 too)" "$_UNK"
_mr62="$(for k in $(seq 1 17); do printf '[ -d /nope ] && cd /tmp/mr62a; '; done)git status"
_run_in "$_D/norepo" "$_mr62"
_assert_block "MR62: STATED more than 16 join records refuse every later git command at once, a harmless one too (answered under the goodnight grant, options B then B: 64, then 16; none in the 60-day corpus, whose most is 4)"
_mr63="$(for k in $(seq 1 16); do printf '[ -d /nope ] && cd /tmp/mr62a; '; done)git status"
_run_in "$_D/norepo" "$_mr63"
_assert_allow "MR63: PIN 16 join records are still read one by one (the cap is past 16)"
_mr64="git log -1; $(for k in $(seq 1 17); do printf '[ -d /nope ] && cd /tmp/mr62a; '; done)\"\$PY\" x.py"
_run_in "$_D/norepo" "$_mr64"
_assert_block "MR64: STATED past 16 join records a later command of two or more words whose first word is completed at run time is refused too, though it may not be git (the same price)"
_mr65="$(for k in 0 1 2 3; do printf '[ -d /nope ] && cd a%s; ' $k; done)$(for k in $(seq 1 40); do printf 'cd b; '; done)git status"
_run_in "$_D/norepo" "$_mr65"
_assert_block "MR65: STATED past 512 directory reads (4 relative-cd stretches make 16 candidates; each later cd reads 15 more, and the 34th passes 512) a later git command is refused at once, a harmless one too (the work budget, answered under the goodnight grant, option A; the 60-day corpus's most is 216)"
_mr66="$(for k in 0 1 2 3; do printf '[ -d /nope ] && cd a%s; ' $k; done)$(for k in $(seq 1 30); do printf 'cd b; '; done)git status"
_run_in "$_D/norepo" "$_mr66"
_assert_allow "MR66: PIN 30 later cds over 16 candidates (476 reads in all) are read one by one (under the budget)"
_mr67="$(for k in 0 1 2 3; do printf '[ -d /nope ] && cd a%s; ' $k; done)$(for k in $(seq 1 5); do printf 'git -c core.hooksPath=/dev/null log -1; '; done)git status"
_run_in "$_D/norepo" "$_mr67"
_assert_block "MR67: STATED a record overriding core.hooksPath counts each read eight (15 x 8 a record over 16 candidates), so the fifth override, whose own reads pass 512, is refused at once"
_mr69="$(for k in 0 1 2 3; do printf '[ -d /nope ] && cd a%s; ' $k; done)$(for k in $(seq 1 5); do printf 'git log -1; '; done)git -c core.hooksPath=/dev/null status"
_run_in "$_D/norepo" "$_mr69"
_assert_allow "MR69: PIN a record that does not name core.hooksPath counts one in a string that names it only in an override word, with no GIT_CONFIG_ assignment (5 over 16 candidates: 75, then the override 120)"
_mr68="$(for k in 0 1 2 3; do printf '[ -d /nope ] && cd a%s; ' $k; done)$(for k in $(seq 1 40); do printf 'cd -; '; done)git status"
_run_in "$_D/norepo" "$_mr68"
_assert_block "MR68: STATED \`cd -\` reads the whole candidate list and counts as a cd does (15 a record over 16 candidates: past 512 before the 40th)"
_mr70="$(for k in 0 1 2 3; do printf '[ -d /nope ] && cd a%s; ' $k; done)$(for k in $(seq 1 5); do printf 'git log -1 --grep=hooksPath; '; done)git status"
_run_in "$_D/norepo" "$_mr70"
_assert_block "MR70: STATED a record whose words only mention hooksPath counts eight too (the weight cannot tell a mention from an override: the fifth over 16 candidates passes 512)"
_run_in "$_D/enr" "source <(printf '%s\\n' 'echo hi'); git -c core.hooksPath=/dev/null status"
_assert_block "MR57: STATED a producer body sourced in a string naming core.hooksPath meets producerBodies' kept gate (an overflow refusal; none in the 60-day corpus)"
_mr37="$(for k in $(seq 1 70); do printf 'if a; then '; done)cd /tmp$(for k in $(seq 1 70); do printf '; fi'; done); git status"
_run_in "$_D/norepo" "$_mr37"
_assert_block "MR37: STATED a new refusal: stretches nested past 64 stop the extraction (the step budget's refusal; none in the 60-day corpus)"

# ── PREFILTER: BRACE AND PRODUCER SPELLINGS; EXPANDED WORDS (2026-11-12) ──
# decisions.md 2026-11-12 "The git guard extracts a call whose git a brace group or a printf / echo producer
# forms, and reads its GIT_CONFIG_* tests over the extracted words too". PB: with no `git` text the prefilter
# also admits a `{` or a printf / echo word beside a push / reset / clean / checkout / switch / add word, the word
# found beside an escape or printf conversion too (`\x20reset`, `%creset`), and (PB27-PB29) a call the text does
# not admit is tried again with its backslash-newlines joined. The extractor already listed each FIX shape's git
# command; the prefilter exited first. GE: the GIT_CONFIG_* environment tests (alias, core.fsmonitor, gc expiry,
# core.hooksPath) run over the extracted words too, so a brace-, value- or printf-built name counts and `+=` counts
# as `=`; GE19 / GE20 the raw text's `+=`; GE21 the gc expiry test's cost; GE22 / GE23 that a brace-built `hookspath`
# turns on no link table (GE15, which needed it, was withdrawn with it: the third last pass's F3). STATED cells
# hold the prices (GE16: a brace-built mention counts as the spelled one does). The 29ee6304 guard fails every FIX
# and STATED cell and passes every PIN cell (the negative control in the decisions row).
_run_in "$_D/shared" "{g..g}it reset --hard"
_assert_block "PB1: FIX a one-letter brace sequence forms git (bash runs git reset --hard)"
_run "$CWD" "g{i..i}t push o +main"
_assert_block "PB2: FIX a sequence inside the name, push to a + refspec"
_run_in "$_D/shared" "gi{t..t} reset --hard"
_assert_block "PB3: FIX a sequence at the end of the name"
_run_in "$_D/shared" "{g..g}it clean -fd"
_assert_block "PB4: FIX clean -fd in a shared primary"
_run_in "$_D/shared" "printf '%c%c%c reset --hard\\n' g i t | bash"
_assert_block "PB5: FIX printf builds git from %c arguments, piped into bash"
_run_in "$_D/shared" "printf '\\x67it reset --hard' | bash"
_assert_block "PB6: FIX printf's \\x67 escape spells git"
_run_in "$_D/shared" "printf '\\147it reset --%s' hard | bash"
_assert_block "PB7: FIX printf's \\147 octal escape spells git"
_run_in "$_D/shared" "echo -e '\\x67it reset --hard' | bash"
_assert_block "PB8: FIX echo -e spells git"
_run "$CWD" "printf '\\x67it push o +main' | sh"
_assert_block "PB9: FIX a producer piped into sh"
_run_in "$_D/shared" "bash <(printf '\\x67it reset --hard')"
_assert_block "PB10: FIX a producer read as a script file through <( )"
# PB11 reads the deadline's trace (DHX_GUARD_TRACE): a record is written only for a run past the prefilter, so an
# allow from the prefilter's exit fails it.
_pb11_tr=$(mktemp "${TMPDIR:-/tmp}/probe-pb11.XXXXXX") || exit 1
OUT=$( cd "$_D/shared" && jq -cn --arg c "$_D/shared" '{cwd:$c,tool_input:{command:"{g..g}it log --grep=reset"}}' \
  | DHX_GUARD_TRACE="$_pb11_tr" bash "$HOOK" 2>&1 ); RC=$?
if [[ "$RC" == 0 && -z "$OUT" ]] && jq -se 'length == 1 and .[0].outcome == "done" and .[0].status == 0' "$_pb11_tr" >/dev/null 2>&1; then
  echo "OK   PB11: FIX a brace-formed git running a read beside a gated word (--grep=reset) is analysed past the prefilter (a trace record) and allowed"; PASSED=$((PASSED + 1))
else
  echo "FAIL PB11: FIX a brace-formed git running a read beside a gated word (--grep=reset) is analysed past the prefilter and allowed — rc=$RC, trace: $(head -c 300 "$_pb11_tr")"
  echo "     output: $OUT"; FAILED=$((FAILED + 1))
fi
rm -f "$_pb11_tr"
_run_in "$_D/shared" "echo {a..c}; echo add"
_assert_allow "PB12: PIN a brace group and a gated word with no git command"
_run_in "$_D/shared" "printf 'reset done\\n'"
_assert_allow "PB13: PIN printf beside a gated word, no shell reads it"
_run_in "$_D/shared" "printf 'echo reset --hard' | bash"
_assert_allow "PB14: PIN a producer whose script runs no git"
_run_in "$_D/solo" "env printf : | bash; echo reset"
_assert_block "PB15: STATED a call the widened prefilter admits meets the analysis's own refusals, as one holding git does (env's printf output is unknown: too many readings; none in the 60-day corpus)"
_run_in "$_D/shared" "printf '\\x67it\\x20reset --hard' | bash"
_assert_block "PB16: FIX an escaped space before a literal subcommand word (dropping the backslash glued x20 to reset)"
_run_in "$_D/shared" "echo -e '\\x67it\\x20reset --hard' | bash"
_assert_block "PB17: FIX the same through echo -e"
_run_in "$_D/shared" "printf '\\147it\\040reset --hard' | bash"
_assert_block "PB18: FIX an octal-escaped space"
_run_in "$_D/shared" "printf '\\x67it%creset --hard' ' ' | bash"
_assert_block "PB19: FIX a printf conversion right before the subcommand word"
_run_in "$_D/shared" "printf '\\x67it reset\\x20--hard' | bash"
_assert_block "PB20: FIX an escape right after the subcommand word"
_run_in "$_D/shared" "eval \$'\\x67it\\x20reset --hard'"
_assert_block "PB21: FIX an ANSI-C quoted string bash decodes, then eval runs"
_run_in "$_D/shared" "set +B; {g..g}it reset --hard"
_assert_block "PB22: STATED brace expansion turned off with set +B is not modelled: the brace-formed git is still judged (bash runs a command named {g..g}it; none in the 60-day corpus)"
_run_in "$_D/shared" "printf '%c%c%c%''creset --hard\\n' g i t ' ' | bash"
_assert_block "PB23: FIX quotes inside the printf conversion before the subcommand word (bash's quote removal joins %''c)"
_run_in "$_D/shared" "printf '\\x67it\\x2''0reset --hard' | bash"
_assert_block "PB24: FIX quotes inside the escape before the subcommand word"
_run_in "$_D/shared" "printf \"\\x67it%*s'reset' --hard\\n\" 1 '' | bash"
_assert_block "PB25: FIX a printf conversion with a run-time width before a quoted subcommand word (bash joins %*s'reset' into %*sreset)"
_run_in "$_D/shared" "printf '\\x67it%lsreset --hard\\n' ' ' | bash"
_assert_block "PB26: FIX a conversion with a length modifier before the subcommand word"
_run_in "$_D/shared" "printf '%s' \$'\\x67it\\cIreset --hard' | bash"
_assert_block "PB31: FIX a \\cI control escape (a tab) before the subcommand word"
_run_in "$_D/shared" "printf '\\x67it%(%t)Treset --hard' -1 | bash"
_assert_block "PB32: FIX a %(…)T time conversion before the subcommand word"
_run_in "$_D/shared" "echo -e '\\x67it\\0040reset --hard' | bash"
_assert_block "PB33: FIX echo -e's \\0nnn octal escape (\\0040, a space) before the subcommand word"
_run_in "$_D/shared" "printf '%b' '\\x67it\\0040reset --hard' | bash"
_assert_block "PB34: FIX the same through printf %b"
_run_in "$_D/shared" "pri\\
ntf '\\x67it reset --hard' | bash"
_assert_block "PB27: FIX a backslash-newline inside the printf word (bash joins the continuation)"
_run_in "$_D/shared" "gi\\
t reset --hard"
_assert_block "PB28: FIX a backslash-newline inside the git word itself (the text never held git; allowed before this change)"
_run "$CWD" "g\\
it push o +main"
_assert_block "PB29: FIX the same before a push to a + refspec"
_run_in "$_D/enr" "export GIT_CONFIG_{COUNT=1,KEY_0=core.hooksPath,VALUE_0=/dev/null}; git commit -m x"
_rh_block "GE1: FIX export of brace-built GIT_CONFIG_COUNT / KEY_0=core.hooksPath / VALUE_0 (bash exports all three)" "$_ENR"
_run_in "$_D/enr" "export GIT_CONFIG_{COUNT=1,KEY_0=core.fsmonitor,VALUE_0=/tmp/x}; git status"
_rn_block "GE2: FIX the same brace form for core.fsmonitor" "$_BYP"
_run_in "$_D/enr" "export GIT_CONFIG_{COUNT=1,KEY_0=gc.reflogExpire,VALUE_0=now}; git gc"
_rn_block "GE3: FIX the same brace form for gc.reflogExpire on gc" "$_DEL"
_run_in "$_D/enr" "export GIT_CONFIG_{COUNT=1,KEY_0=gc.pruneExpire,VALUE_0=now}; git gc"
_rn_block "GE4: FIX the same brace form for gc.pruneExpire on gc" "$_DEL"
_run_al "$_D/norepo" "export GIT_CONFIG_{COUNT=1,KEY_0=alias.x,VALUE_0=reset\\ --hard}; git x"
_assert_block "GE5: FIX the same brace form passing an alias before a non-builtin"
_run_in "$_D/enr" "declare -x GIT_CONFIG_{COUNT=1,KEY_0=core.hooksPath,VALUE_0=/dev/null}; git commit -m x"
_rh_block "GE6: FIX declare -x of the brace form" "$_ENR"
_run_in "$_D/enr" "export GI{T_CONFIG_COUNT=1,T_CONFIG_KEY_0=core.hooksPath,T_CONFIG_VALUE_0=/dev/null}; git commit -m x"
_rh_block "GE7: FIX a brace group splitting GIT_CONFIG_ itself" "$_ENR"
_run_in "$_D/enr" "export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hoo{k..k}sPath GIT_CONFIG_VALUE_0=/dev/null; git commit -m x"
_rh_block "GE8: FIX a brace-built key" "$_ENR"
_run_in "$_D/enr" "X=GIT_CONFIG_; export \${X}COUNT=1 \${X}KEY_0=core.hooksPath \${X}VALUE_0=/dev/null; git commit -m x"
_rh_block "GE9: FIX names built from a same-string value" "$_ENR"
_run_in "$_D/enr" "printf 'export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooks\\x50ath GIT_CONFIG_VALUE_0=/dev/null\\ngit commit -m x\\n' | bash"
_rh_block "GE10: FIX a producer's script exporting an escape-built key" "$_ENR"
_run_in "$_D/enr" "export GIT_CONFIG_{COUNT=1,KEY_0=user.name,VALUE_0=x}; git commit -m x"
_assert_allow "GE11: PIN the brace form naming another key"
_run_in "$_D/solo" "export GIT_CONFIG_{COUNT=1,KEY_0=core.hooksPath,VALUE_0=/dev/null}; git commit -m x"
_assert_allow "GE12: PIN the brace form for core.hooksPath in a repo that is not enrolled"
_run_in "$_D/enr" "export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null; git commit -m x"
_rh_block "GE13: PIN the spelled-out export" "$_ENR"
_run_in "$_D/enr" "echo GIT_CONFIG_{A,B} core.fsmonitor; git status"
_assert_allow "GE14: PIN a brace word that forms no GIT_CONFIG_ assignment name"
_run "$CWD" "echo GIT_CONFIG_{COUNT=1,KEY_0=core.fsmonitor}; git status"
_rn_block "GE16: STATED an unquoted brace word that only forms GIT_CONFIG_* text (echoed, not exported) is refused, as its spelled-out twin already was (a mention counts; none in the 60-day corpus)" "$_BYP"
_run_in "$_D/enr" "export GIT_CONFIG_{COUNT+=1,KEY_0+=core.hooksPath,VALUE_0+=/dev/null}; git commit -m x"
_rh_block "GE17: FIX the brace form with += (bash appends to the unset variables: the same override)" "$_ENR"
_run_in "$_D/enr" "export GIT_CONFIG_COUNT+=1 GIT_CONFIG_KEY_0+=core.hooksPath GIT_CONFIG_VALUE_0+=/dev/null; git commit -m x"
_rh_block "GE18: FIX the spelled-out export with +=" "$_ENR"
_cpu_once() {  # dir, hook input — CPU seconds (user+sys) of one hook run there
  local t
  t=$( { TIMEFORMAT='%U %S'; time ( cd "$1" && bash "$HOOK" <<<"$2" >/dev/null 2>&1 ); } 2>&1 )
  awk '{printf "%.3f", $1 + $2}' <<<"$t"
}
_pair_cost() {  # dir, command, reference command, bar — sets PC_OVER (1: the median command / reference CPU ratio is at
  # or past the bar) and PC_NOTE. One run of each per pair, the order alternating, so a host change reaches both halves
  # and a drift cancels. Pairs stop once one side of the bar leads by three, or at nine: the count is then odd, so the
  # leading side is the median's. Quiet, that is three pairs; only a contested host pays for more.
  local in_c in_r c r one n=0 over=0 under=0 ratios=()
  in_c=$(jq -cn --arg c "$1" --arg x "$2" '{cwd:$c,tool_input:{command:$x}}')
  in_r=$(jq -cn --arg c "$1" --arg x "$3" '{cwd:$c,tool_input:{command:$x}}')
  while (( n < 9 && over - under < 3 && under - over < 3 )); do
    if (( n % 2 )); then
      r=$(_cpu_once "$1" "$in_r"); c=$(_cpu_once "$1" "$in_c")  # mkdir-gate: returns CPU seconds, not a path
    else
      c=$(_cpu_once "$1" "$in_c"); r=$(_cpu_once "$1" "$in_r")  # mkdir-gate: returns CPU seconds, not a path
    fi
    # A reference that cost nothing did not run: over.
    one=$(awk -v c="$c" -v r="$r" -v b="$4" 'BEGIN{q = r > 0 ? c / r : 99; printf "%s %.2f", (q < b ? "under" : "over"), q}')
    if [[ $one == under* ]]; then under=$((under + 1)); else over=$((over + 1)); fi
    ratios+=("${one#* }"); n=$((n + 1))
  done
  PC_OVER=$(( over > under ))
  PC_NOTE="median of $n paired CPU ratios $(printf '%s\n' "${ratios[@]}" | sort -n | sed -n "$(( (n + 1) / 2 ))p"), bar $4: ${ratios[*]}; last pair $c / $r s"
}
_run_in "$_D/solo" "export GIT_CONFIG_COUNT=1; echo {0..9}{0..9}{0..1}$(printf 'gc.%.0s' $(seq 1 100)); git status"
_assert_allow "GE21: PIN 200 brace words of 100 gc. each after a GIT_CONFIG_* export (about 61 KiB, under the size gate), no expire: judged and allowed"
_ge21_cpu() {  # cmd — CPU seconds (user+sys) of one hook run in the solo fixture
  local input t
  input=$(jq -cn --arg c "$_D/solo" --arg x "$1" '{cwd:$c,tool_input:{command:$x}}')
  t=$( { TIMEFORMAT='%U %S'; time ( cd "$_D/solo" && echo "$input" | bash "$HOOK" >/dev/null 2>&1 ); } 2>&1 )
  awk '{printf "%.3f", $1 + $2}' <<<"$t"
}
_ge21_g=$(_ge21_cpu "export GIT_CONFIG_COUNT=1; echo {0..9}{0..9}{0..1}$(printf 'gc.%.0s' $(seq 1 100)); git status")  # mkdir-gate: returns CPU seconds, not a path
_ge21_x=$(_ge21_cpu "export GIT_CONFIG_COUNT=1; echo {0..9}{0..9}{0..1}$(printf 'xc.%.0s' $(seq 1 100)); git status")  # mkdir-gate: returns CPU seconds, not a path
if awk -v g="$_ge21_g" -v x="$_ge21_x" 'BEGIN{exit !(g <= 1.5 * x + 0.2)}'; then
  echo "OK   GE21b: PIN the gc expiry test over the joined words is linear: 20,000 gc. cost ${_ge21_g} s of CPU against ${_ge21_x} s for 20,000 xc. (<= 1.5x + 0.2)"; PASSED=$((PASSED + 1))
else
  echo "FAIL GE21b: PIN the gc expiry test over the joined words re-scans from every gc.: 20,000 gc. cost ${_ge21_g} s of CPU against ${_ge21_x} s for 20,000 xc. (> 1.5x + 0.2)"; FAILED=$((FAILED + 1))
fi
# GE22 / GE23 (2026-11-12, the third last pass's F3): a `hookspath` only brace expansion forms turned on the link table
# for every later `ln`, so beside busy processes the extra lookups were cut as a host stall and allowed where the
# pre-change guard refused. GE22 compares CPU with and without the brace-built mention (a ratio, so host load cancels).
_ge22_links=$(for k in $(seq 0 7999); do printf 'ln -s a b%d; ' "$k"; done)
_ge22_cpu() {  # cmd — CPU seconds (user+sys) of one hook run in the shared fixture
  local input t
  input=$(jq -cn --arg c "$_D/shared" --arg x "$1" '{cwd:$c,tool_input:{command:$x}}')
  t=$( { TIMEFORMAT='%U %S'; time ( cd "$_D/shared" && echo "$input" | bash "$HOOK" >/dev/null 2>&1 ); } 2>&1 )
  awk '{printf "%.3f", $1 + $2}' <<<"$t"
}
_ge22_b=$(_ge22_cpu "echo hoo{k..k}sPath; ${_ge22_links}git reset --hard")  # mkdir-gate: returns CPU seconds, not a path
_ge22_c=$(_ge22_cpu "echo x; ${_ge22_links}git reset --hard")  # mkdir-gate: returns CPU seconds, not a path
if awk -v b="$_ge22_b" -v c="$_ge22_c" 'BEGIN{exit !(b <= 1.5 * c + 0.2)}'; then
  echo "OK   GE22: PIN a brace-built hookspath mention does not turn on the link table: 8,000 ln after it cost ${_ge22_b} s of CPU against ${_ge22_c} s without it (<= 1.5x + 0.2)"; PASSED=$((PASSED + 1))
else
  echo "FAIL GE22: PIN a brace-built hookspath mention turned on the link table: 8,000 ln after it cost ${_ge22_b} s of CPU against ${_ge22_c} s without it (> 1.5x + 0.2)"; FAILED=$((FAILED + 1))
fi
_run_in "$_D/shared" "echo x; ${_ge22_links}git reset --hard"
_assert_block "GE23: PIN the no-mention control: 8,000 ln then git reset --hard in a shared primary is refused"
# GE24-GE27 (2026-11-12, the size gate, operator ruling option B): the parsed-word pass runs only on a stream of at
# most 2,048 fields joining to at most 64 KiB. GE24 compares CPU of a padded string with and without a brace-built
# GIT_CONFIG_* mention: over the gate neither runs the pass. The pass's four scans are the whole signal, so the
# padding is a letter two of them (core.fsmonitor, core.hooksPath) start on: with the gate removed the ratio reads
# 1.38-1.42 on `c` (1.26-1.32 on `x`), against 0.98-1.03 with the gate (medians of 9-60 pairs, load1 4 to 62). The
# bar of 1.2 sits between. Pairs, not blocks (2026-12-13, docs/decisions.md row of that date): until then three runs
# of one command, then three of the other, which went red in 7 of 488 worker attempts with the gate in place.
_ge24_v=$(head -c 16384 /dev/zero | tr '\0' c)
_ge24_pad=$(for k in $(seq 1 256); do printf ' $V'; done)
_pair_cost "$_D/shared" "V=${_ge24_v}; echo GIT_CONFIG_{COUNT=1,X}${_ge24_pad}; git reset --hard" \
  "V=${_ge24_v}; echo GIT_CONFIG_X${_ge24_pad}; git reset --hard" 1.2
if [[ $PC_OVER == 0 ]]; then
  echo "OK   GE24: PIN a 4 MiB parsed stream is past the size gate: with a brace-built GIT_CONFIG_* mention it costs the CPU it costs without (${PC_NOTE})"; PASSED=$((PASSED + 1))
else
  echo "FAIL GE24: PIN a 4 MiB parsed stream ran the parsed-word pass: with a brace-built GIT_CONFIG_* mention it costs more CPU than without (${PC_NOTE})"; FAILED=$((FAILED + 1))
fi
_run_in "$_D/shared" "V=${_ge24_v}; echo GIT_CONFIG_{COUNT=1,X}${_ge24_pad}; git reset --hard"
_assert_block "GE25: PIN the padded string past the gate is refused (git reset --hard in a shared primary), as on the pre-change guard"
_run_in "$_D/enr" "export GIT_CONFIG_{COUNT=1,KEY_0=core.hooksPath,VALUE_0=/dev/null}; V=${_ge24_v}; echo \$V \$V; git commit -m x"
_rh_block "GE26: FIX a brace-built core.hooksPath override in a 32 KiB parsed stream (under the gate) is still read" "$_ENR"
_run_in "$_D/enr" "export GIT_CONFIG_{COUNT=1,KEY_0=core.hooksPath,VALUE_0=/dev/null}; V=${_ge24_v}; echo \$V \$V \$V \$V \$V; git commit -m x"
_assert_allow "GE27: PIN the gate's price: the same override in an 80 KiB parsed stream (past the gate) is not read, as on the pre-change guard"
_run_in "$_D/enr" "GIT_CONFIG_COUNT+=1 GIT_CONFIG_KEY_0+=core.hooksPath GIT_CONFIG_VALUE_0+=/dev/null git commit -m x"
_rh_block "GE19: FIX += prefix assignments before git" "$_ENR"
_run_in "$_D/enr" "env GIT_CONFIG_COUNT+=1 GIT_CONFIG_KEY_0+=core.fsmonitor GIT_CONFIG_VALUE_0+=false git status"
_rn_block "GE20: STATED env's NAME+=v argument reads as an override though env sets a variable named NAME+ (the += test reads text, as a mention counts; none in the 60-day corpus)" "$_BYP"

# ── LOOKUP BOUNDS AND THE OVERRIDE CUT MARK (2026-11-12) ──
# decisions.md § "A deadline cut after the git guard meets a core.hooksPath override is refused (2026-11-12)".
# The LAYER-1 override's judgement is bounded before it runs (SCAN BOUNDS: the GIT_DIR / GIT_COMMON_DIR scan;
# LOOKUP BUDGET: 64 processes per hook run; facts memoised, a call's answer only at one state of the link
# table), and a deadline cut after the guard has met an override is refused whatever the host-stall reading
# says (OVERRIDE CUT MARK, lib/guard_deadline.py's mark pipe). GE28-GE29: the memo never reuses an answer
# across an `ln` (a memo of the whole call keyed on its arguments alone allowed GE28's shape). GE30-GE36: each
# zero-lookup amplifier of the scan is refused at once by the arm ("cannot be told"), not by the deadline:
# before, the scan's own CPU met the deadline, and beside busy processes the cut read as a host stall and
# allowed what base refused. GE37: 650 git commands under one override cost one lookup. GE38-GE50: STATED
# prices, each bound at its limit (judged) and one past it (refused). GE51-GE53: a cut forced by a FIFO HEAD
# (git blocks opening it, so the run sleeps to the cut: a host stall by the rule) after an override is refused
# with the mark's text; without an override the same cut keeps the stall reading (allowed).
# 120 KB: past the 64 KiB bound, under the 128 KiB a single argv string may hold (jq --arg).
_gx_pad=$(head -c 120000 /dev/zero | tr '\0' a)
_gx_k() {  # n prefix — n words "prefix<i>"
  local i; for ((i = 0; i < $1; i++)); do printf ' %s%d' "$2" "$i"; done
}
_gx_rep() {  # n word — the word n times, space-separated
  local i; for ((i = 0; i < $1; i++)); do printf ' %s' "$2"; done
}
_GXB='export GIT_CONFIG_{COUNT=1,KEY_0=core.hooksPath,VALUE_0=/x};'
_GXS='export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/x;'
mkdir -p "$_D/gxl"
_run_in "$_D/solo" "git -C $_D/gxl/L -c core.hooksPath=/dev/null status; ln -s $_D/enr $_D/gxl/L; git -C $_D/gxl/L -c core.hooksPath=/dev/null commit -m x"
_rh_block "GE28: PIN judge a missing L, ln an enrolled repo there, judge L again: refused (the answer is reused only at the same state of the link table)" "$_ENR"
_run_in "$_D/solo" "$_GXB git -C $_D/gxl/M status; ln -s $_D/enr $_D/gxl/M; git -C $_D/gxl/M commit -m x"
_rh_block "GE29: FIX the brace-built export form of GE28" "$_ENR"
_run_in "$_D/solo" "$_GXB git status # $_gx_pad GIT_DIR=/nx/d"
_rh_block "GE30: FIX one GIT_DIR= after 120 KB (the strip was quadratic in its offset): refused at once, cannot be told" "$_UNK"
_run_in "$_D/solo" "$_GXB git status # GIT_DIR='$(head -c 100000 /dev/zero | tr '\0' a)'"
_rh_block "GE31: FIX one 100 KB GIT_DIR value (_shell_word was quadratic in its length)" "$_UNK"
_run_in "$_D/solo" "$_GXB git status #$(_gx_rep 8000 GIT_DIR=/nx/d)"
_rh_block "GE32: FIX 8,000 GIT_DIR= of one value" "$_UNK"
_run_in "$_D/solo" "$_GXB git status #$(_gx_k 1200 GIT_DIR=/nx/d)$(_gx_k 1200 GIT_COMMON_DIR=/nx/c)"
_rh_block "GE33: FIX 1,200 GIT_DIR= and 1,200 GIT_COMMON_DIR= (the D·C product)" "$_UNK"
_run_in "$_D/solo" "$_GXB $(_gx_rep 650 'git;') git status #$(_gx_k 5 GIT_DIR=/nx/d)$(_gx_k 5 GIT_COMMON_DIR=/nx/c)"
_rh_block "GE34: FIX 650 git commands under 5 GIT_DIR= and 5 GIT_COMMON_DIR= (35 sets)" "$_UNK"
_run_in "$_D/solo" "$_GXB git status #$(_gx_rep 32 "GIT_DIR=/$(head -c 999 /dev/zero | tr '\0' a)")"
_rh_block "GE35: FIX 32 GIT_DIR= of a 1,000-character value" "$_UNK"
_run_in "$_D/solo" "$_GXS git status # $_gx_pad GIT_DIR=/nx/d"
_rh_block "GE36: FIX GE30's spelled-out twin (the pre-change guard met the deadline on it too, and allowed it beside busy processes)" "$_UNK"
_run_in "$_D/solo" "$_GXB $(_gx_rep 650 'git;') git status"
_assert_allow "GE37: PIN 650 git commands under one brace-built override cost one lookup: judged and allowed (the change before this one met the deadline)"
_run_in "$_D/solo" "$_GXB git status #$(_gx_k 50 GIT_DIR=/nx/d)$(_gx_k 50 GIT_COMMON_DIR=/nx/c)"
_rh_block "GE38: STATED 50 GIT_DIR= and 50 GIT_COMMON_DIR= past the set bound before git status: refused (cannot be told; the pre-change guard allowed it, reading no brace-built name; none in the 60-day corpus)" "$_UNK"
# Each bound at its limit (judged: the values name no repo, so the solo repo decides, not enrolled) and one past it.
_gx_c65=$(printf '%s git status # GIT_DIR=/nx/d #' "$_GXB")
_gx_fill=$(head -c $((65536 - ${#_gx_c65})) /dev/zero | tr '\0' a)
_run_in "$_D/solo" "$_gx_c65$_gx_fill"
_assert_allow "GE39: PIN a 65,536-byte command holding GIT_DIR= (at the bound) is judged and allowed"
_run_in "$_D/solo" "$_gx_c65${_gx_fill}a"
_rh_block "GE40: STATED a 65,537-byte command holding GIT_DIR= is refused (cannot be told; none in the 60-day corpus holding either name is over 27,384 bytes)" "$_UNK"
_run_in "$_D/solo" "$_GXB git status #$(_gx_rep 32 GIT_DIR=/nx/d)"
_assert_allow "GE41: PIN 32 occurrences of GIT_DIR= (at the bound) are judged and allowed"
_run_in "$_D/solo" "$_GXB git status #$(_gx_rep 33 GIT_DIR=/nx/d)"
_rh_block "GE42: STATED 33 occurrences are refused (none in the 60-day corpus over 20)" "$_UNK"
_gx_v1023=$(head -c 1023 /dev/zero | tr '\0' a)
_run_in "$_D/solo" "$_GXB git status # GIT_DIR=/$_gx_v1023"
_assert_allow "GE43: PIN a 1,024-character value (at the bound) is judged and allowed"
_run_in "$_D/solo" "$_GXB git status # GIT_DIR=/${_gx_v1023}a"
_rh_block "GE44: STATED a 1,025-character value is refused (none in the 60-day corpus over 460)" "$_UNK"
_run_in "$_D/solo" "$_GXB git status # GIT_DIR=/1${_gx_v1023:1} GIT_DIR=/2${_gx_v1023:1} GIT_DIR=/3${_gx_v1023:1} GIT_DIR=/4${_gx_v1023:1}"
_assert_allow "GE45: PIN 4,096 characters of values (at the bound) are judged and allowed"
_run_in "$_D/solo" "$_GXB git status # GIT_DIR=/1${_gx_v1023:1} GIT_DIR=/2${_gx_v1023:1} GIT_DIR=/3${_gx_v1023:1} GIT_DIR=/4${_gx_v1023:1} GIT_DIR=/5"
_rh_block "GE46: STATED 4,098 characters of values are refused" "$_UNK"
_run_in "$_D/solo" "$_GXB git status #$(_gx_k 2 GIT_DIR=/nx/d)$(_gx_k 10 GIT_COMMON_DIR=/nx/c)"
_assert_allow "GE47: PIN 2 GIT_DIR= and 10 GIT_COMMON_DIR= values make 32 sets (at the bound): judged and allowed"
_run_in "$_D/solo" "$_GXB git status #$(_gx_k 2 GIT_DIR=/nx/d)$(_gx_k 11 GIT_COMMON_DIR=/nx/c)"
_rh_block "GE48: STATED 2 and 11 make 35 sets: refused (none in the 60-day corpus over 3)" "$_UNK"
# The LOOKUP BUDGET: a first missing -C target costs 5 processes (its lookup, the missing-directory step's
# two, the nearest existing parent's lookup and config read), every later one 3, so 20 fit in 64 and 21 do not.
_gx_t() {  # n — n git commands, each in its own missing directory under the fixture
  local i; for ((i = 0; i < $1; i++)); do printf ' git -C %s/gxm/t%d status;' "$_D" "$i"; done
}
_run_in "$_D/solo" "$_GXB$(_gx_t 20)"
_assert_allow "GE49: PIN 20 missing -C targets under one override fit the lookup budget: judged and allowed"
_run_in "$_D/solo" "$_GXB$(_gx_t 21)"
_rh_block "GE50: STATED 21 missing -C targets pass the 64-process lookup budget: refused (cannot be told; no call in the 60-day corpus needs more than 10)" "$_UNK"
# The memo's keys are length-prefixed (the fifth last pass's F1): a word holding the separator byte 0x1e made
# `-C $'A\x1e-C\x1eB'` and `-C A -C B` one key, so the second git command reused the first's "not enrolled".
_run_in "$_D/solo" "git -C \$'$_D\\x1e-C\\x1eenr' -c core.hooksPath=/dev/null status; git -C $_D -C enr -c core.hooksPath=/dev/null commit -m x"
_rh_block "GE57: PIN a -C word holding 0x1e does not share a memo key with the two -C words it spells out: the second git, in an enrolled repo, is refused" "$_ENR"
_run_in "$_D/solo" "git -C \$'$_D\\x1e-C\\x1eenr' -c core.hooksPath=/dev/null status; ln -s a $_D/gxl/zz; git -C $_D -C enr -c core.hooksPath=/dev/null commit -m x"
_rh_block "GE58: PIN the same with an ln between (the per-fact memo, not only the per-call one)" "$_ENR"
# A value bound counts the word as written: a `~/`, `$HOME/` or `${HOME}/` prefix shortened the text _shell_word
# measured, so a word past the bound was read cut short, named no repo, and the lookup that finds the real one never
# ran (the sixth last pass's F1). HOME is the fixture dir for these runs; `./` x 520 pads the path past 1,024.
_gx_p=$(for ((i = 0; i < 520; i++)); do printf './'; done)
git init -q "$_D/gxa" && git -C "$_D/gxa" config alias.myalias 'reset --hard'
_run_home() {  # cwd cmd — _run_in with HOME=$_D
  local input
  LAST_CMD="$2"
  input=$(jq -cn --arg c "$1" --arg x "$2" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$( cd "$1" && echo "$input" | HOME="$_D" bash "$HOOK" 2>&1 )
  RC=$?
}
_run_home "$_D/solo" "GIT_DIR=~/${_gx_p}enr/.git git -c core.hooksPath=/dev/null commit -m x"
_rh_block "GE59: PIN a ~/ GIT_DIR value past the bound before a core.hooksPath override (bash passes the whole path: the enrolled repo) is refused" ""
_run_home "$_D/solo" "GIT_DIR=\$HOME/${_gx_p}enr/.git git -c core.hooksPath=/dev/null commit -m x"
_rh_block "GE60: PIN the \$HOME/ form" ""
_run_home "$_D/solo" "export GIT_DIR=\${HOME}/${_gx_p}enr/.git; git -c core.hooksPath=/dev/null commit -m x"
_rh_block "GE61: PIN the \${HOME}/ form, exported" ""
_run_home "$_D/solo" "GIT_DIR=~/${_gx_p}gxa/.git git myalias"
_assert_block "GE62: PIN a ~/ GIT_DIR value past the bound before an alias whose body is reset --hard in that repo is refused"
_run_home "$_D/solo" "GIT_DIR=\$HOME/${_gx_p}gxa/.git git myalias"
_assert_block "GE63: PIN the \$HOME/ alias form"
_run_home "$_D/solo" "export GIT_DIR=\${HOME}/${_gx_p}gxa/.git; git myalias"
_assert_block "GE64: PIN the \${HOME}/ alias form, exported"
_gx_w=$(head -c 1022 /dev/zero | tr '\0' a)
_run_home "$_D/solo" "$_GXB git status # GIT_DIR=~/$_gx_w"
_assert_allow "GE65: PIN a ~/ word of 1,024 characters of text (at the bound) is judged and allowed"
_run_home "$_D/solo" "$_GXB git status # GIT_DIR=~/${_gx_w}a"
_rh_block "GE66: STATED a ~/ word of 1,025 characters is refused (cannot be told), as a plain one is" "$_UNK"
# A bound breach is not an unreadable value: GIT ALIASES lets an unreadable GIT_DIR pass under a command word completed
# at run time (as before), and the bounds used the same code, so past one a value base read and looked up was dropped
# and the alias went unjudged (the seventh last pass's F1). The cwd is outside every repo; the alias lives in gxa.
mkdir -p "$_D/gxw"
_run_in "$_D/gxw" "read -r G <<<git; GIT_DIR=$_D/gxa/.git \$G myalias #$(_gx_rep 33 MY_GIT_DIR=1)"
_assert_block "GE67: PIN past the occurrence bound, a GIT_DIR alias under a run-time command word (its body reset --hard) is refused"
_run_in "$_D/gxw" "read -r G <<<git; GIT_DIR=$_D/gxa/.git \$G myalias # $(head -c 65536 /dev/zero | tr '\0' x)"
_assert_block "GE68: PIN the same past the 64 KiB bound"
_run_in "$_D/gxw" "read -r G <<<git; GIT_DIR=$_D/gxa/.git \$G myalias; : GIT_DIR=/$(head -c 1100 /dev/zero | tr '\0' y)"
_assert_block "GE69: PIN the same past the value bound"
# OVERRIDE CUT MARK. A FIFO in HEAD's place: git blocks opening it (no writer), so a lookup in that repo sleeps until
# the cut, which the rule reads as a host stall. The cut is shortened to the seam's 2.0 s floor.
mkdir -p "$_D/gxf"; git init -q "$_D/gxf/r"; rm -f "$_D/gxf/r/.git/HEAD"; mkfifo "$_D/gxf/r/.git/HEAD"
_run_dl() {  # cwd cmd — _run with the 2.0 s cut
  local input
  LAST_CMD="$2"
  input=$(jq -cn --arg c "$1" --arg x "$2" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$( cd "$1" && echo "$input" | DHX_GUARD_DEADLINE_S=2.0,2.6 timeout "$_T8" bash "$HOOK" 2>&1 )
  RC=$?
}
_gx_mark() {  # name — refused with the mark's text
  if [[ "$RC" == 2 && "$OUT" == *BLOCKED* && "$OUT" == *"after it met a per-command core.hooksPath override"* ]]; then
    echo "OK   $1"; PASSED=$((PASSED + 1))
  else
    echo "FAIL $1 — expected exit 2 + the override cut's refusal, got rc=$RC"; _rc124
    echo "     output: $OUT"; FAILED=$((FAILED + 1))
  fi
}
_run_dl "$_D/solo" "git -C $_D/gxf/r -c core.hooksPath=/dev/null status"
_gx_mark "GE51: FIX a deadline cut after a -c core.hooksPath override is refused whatever the host-stall reading says (the lookup sleeps on a FIFO HEAD)"
_run_dl "$_D/solo" "$_GXB git -C $_D/gxf/r status"
_gx_mark "GE52: FIX the same cut after a brace-built GIT_CONFIG_* override"
_run_dl "$_D/solo" "git -C $_D/gxf/r clean -fd"
_assert_allow "GE53: PIN the same cut with no override keeps the rule's host-stall reading: allowed"

# GE72 / GE72b / GE73 (2026-11-13, the twelfth and fourteenth last passes): the prefilter's escape test reads bytes,
# and everything the prefilter adds reads only a text of at most 65,536 bytes (operator ruling 2026-11-13, "Keep the
# bound"). In a UTF-8 locale the escape test cost 3.4 s on 512 KB of `%(` and multibyte text, and the widened regexes
# about 0.8 s per 7 MiB; past 512 KiB that time sat inside the deadline's window. Run under LC_ALL=C.UTF-8, as Claude
# Code runs hooks.
_ge72_run() {  # cwd file — the hook on FILE's text, read whole (jq --rawfile: a single argument over 128 KiB does not fit --arg)
  OUT=$(cd "$1" && jq -cn --arg c "$1" --rawfile x "$2" '{cwd:$c,tool_input:{command:$x}}' | LC_ALL=C.UTF-8 bash "$HOOK" 2>&1); RC=$?
}
_ge72_p=$'%(\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9'
for _i in {1..12}; do _ge72_p+=$_ge72_p; done   # 57,344 bytes
printf "%s" ": '$_ge72_p'; printf '\\x67it\\x20reset --hard' | bash" > "$_D/ge72.txt"
_ge72_run "$_D/solo" "$_D/ge72.txt"
if [[ "$RC" == 2 && "$OUT" == *BLOCKED* && "$OUT" != *"could not finish"* ]]; then
  echo "OK   GE72: FIX a producer's git reset --hard behind 57 KB of %( and multibyte text (under the bound) is judged and refused"; PASSED=$((PASSED + 1))
else
  echo "FAIL GE72: FIX a producer's git reset --hard behind 57 KB of %( and multibyte text (under the bound) is judged and refused — rc=$RC"
  echo "     output: ${OUT:0:300}"; FAILED=$((FAILED + 1))
fi
for _i in {1..3}; do _ge72_p+=$_ge72_p; done   # 458,752 bytes
printf "%s" ": '$_ge72_p'; printf '\\x67it\\x20reset --hard' | bash" > "$_D/ge72.txt"
_ge72_run "$_D/solo" "$_D/ge72.txt"
_assert_allow "GE72b: PIN the same behind 458 KB (over the bound, no literal git) is read as on base: allowed (the ruled price; 0 corpus calls)"
printf "%s" "cat > /dev/null <<'EOF'"$'\n'"$_ge72_p$_ge72_p"$'\nEOF\necho preset' > "$_D/ge73.txt"
_ge72_run "$_D/solo" "$_D/ge73.txt"
_assert_allow "GE73: PIN 917 KB of %( and multibyte text in a heredoc before echo preset (no git command) is allowed, as on base"
rm -f "$_D/ge72.txt" "$_D/ge73.txt"; unset _ge72_p _i
# GE76-GE79 (2026-11-13, the fourteenth last pass): a gated word split by a $'' / $"" quote is read as bash runs it,
# and the widened prefilter's bound sits at 65,536 bytes.
_run_in "$_D/solo" "{g..g}it re\$''set --hard"
_assert_block "GE76: FIX a brace-built git whose reset is split by an empty \$'' quote is extracted and refused"
_run_in "$_D/solo" "g{i..i}t pu\$\"\"sh o +main"
_assert_block "GE77: FIX the same for push split by an empty \$\"\" quote"
_ge78_s='{g..g}it reset --hard # '
_run_in "$_D/solo" "$_ge78_s$(head -c $((65536 - ${#_ge78_s})) /dev/zero | tr '\0' x)"
_assert_block "GE78: FIX a brace-built git reset --hard padded to 65,536 bytes (the bound) is extracted and refused"
_run_in "$_D/solo" "$_ge78_s$(head -c $((65537 - ${#_ge78_s})) /dev/zero | tr '\0' x)"
_assert_allow "GE79: PIN the same padded to 65,537 bytes is read as on base: allowed (the ruled price; 0 corpus calls)"
unset _ge78_s

# GE74 / GE75 (2026-11-13, the thirteenth last pass): the continuation retry is bounded as the SIZE GATE bounds the
# parsed-word pass. A text of at most 65,536 bytes holding no `git` is joined and tried again; above it the call is
# read as before (base exits at the prefilter).
_ge74_s="gi\\
t reset --hard # "
_run_in "$_D/shared" "$_ge74_s$(head -c $((65536 - ${#_ge74_s})) /dev/zero | tr '\0' x)"
_assert_block "GE74: FIX a git name split by a backslash-newline, padded to 65,536 bytes (the bound), is joined and refused"
_run_in "$_D/shared" "$_ge74_s$(head -c $((65537 - ${#_ge74_s})) /dev/zero | tr '\0' x)"
_assert_allow "GE75: PIN the same padded to 65,537 bytes is read as before (allowed, as on base): the retry is bounded at 64 KiB (0 corpus calls it could reach are over 64 KiB)"
unset _ge74_s

# ── CONTINUATION-JOINED GIT_CONFIG_* TEXT (2026-11-12, last pass 4 F2) ──
# A backslash-newline inside a prefix assignment's key: bash joins it before reading the word, so the key is
# core.hooksPath (core.fsmonitor); the raw-text tests read the text as written and the extracted words never
# hold a prefix assignment. The pre-change guard allows GE54 and GE55.
_run_in "$_D/enr" "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hoo\\
ksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m x"
_rh_block "GE54: FIX a core.hooksPath key split by a backslash-newline in a prefix assignment" "$_ENR"
_run_in "$_D/enr" "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.fsmon\\
itor GIT_CONFIG_VALUE_0=false git status"
_rn_block "GE55: FIX the core.fsmonitor twin" "$_BYP"
_run_in "$_D/enr" "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.na\\
me GIT_CONFIG_VALUE_0=x git commit -m x"
_assert_allow "GE56: PIN the user.name twin stays allowed"
# GE70 / GE71 (2026-11-13, the ninth last pass's F1): the joined pass is bounded as the SIZE GATE bounds the
# parsed-word pass. A text of at most 65,536 bytes is joined and read; above it the call is read as before.
_ge70_s="GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hoo\\
ksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m x # "
_run_in "$_D/enr" "$_ge70_s$(head -c $((65536 - ${#_ge70_s})) /dev/zero | tr '\0' x)"
_rh_block "GE70: FIX the GE54 shape padded to 65,536 bytes (the bound) is refused" "$_ENR"
_run_in "$_D/enr" "$_ge70_s$(head -c $((65537 - ${#_ge70_s})) /dev/zero | tr '\0' x)"
_assert_allow "GE71: PIN the GE54 shape padded to 65,537 bytes is read as before (allowed, as on base): the joined pass is bounded at 64 KiB (0 such calls in 60 days)"
unset _ge70_s

# ── QUOTE-ENDED NAMES (2026-11-13, brief 2026-10-13-extractor-quoted-reference-fused-with-following-text) ──
# bash ends a name at a quote or an escape: `"$F"e` is `${F}e` (per the shell oracle, `F=--forc; git push "$F"e`
# runs push --force). Before the change every reader took the name `Fe`, unset, and the call was allowed.
_run_in "$_D/shared" 'F=--forc; git push "$F"e origin main'
_assert_block "QN-G1: FIX \"\$F\"e completes --force (push)"
_run_in "$_D/shared" 'F=-; git push "$F"f origin main'
_assert_block "QN-G2: FIX \"\$F\"f completes -f (push)"
_run_in "$_D/shared" 'B=+ma; git push origin "$B"in'
_assert_block "QN-G3: FIX \"\$B\"in completes the refspec +main (push)"
_run_in "$_D/shared" 'F=-; git clean "$F"fd'
_assert_block "QN-G4: FIX \"\$F\"fd completes clean -fd in a shared primary"
_run_in "$_D/shared" 'F=-; git add "$F"A'
_assert_block "QN-G5: FIX \"\$F\"A completes add -A in a shared primary"
_run_in "$_D/shared" 'F=--forc; git push $F"e" origin main'
_assert_block "QN-G6: FIX a bare reference ends at an opening quote (\$F\"e\")"
_run_in "$_D/shared" 'F=--forc; git push $F\e origin main'
_assert_block "QN-G7: FIX … at an escape (\$F\\e)"
_run_in "$_D/shared" 'F=--forc; git push "$F""e" origin main'
_assert_block "QN-G8: FIX … between two double-quoted strings"
_run_in "$_D/shared" "F=--forc; bash -c 'F=--forc; git push \"\$F\"e origin main'"
_assert_block "QN-G9: FIX the same inside a bash -c body"
_run_in "$_D/shared" 'read F <<< --forc; git push "$F"e origin main'
_assert_block "QN-G10: FIX a run-time value (read) completed the same way"
_run_in "$_D/shared" 'F=--har; git reset "$F"d'
_assert_block "QN-G11: PIN \"\$F\"d reset stays refused (already refused before the change)"
_run_in "$_D/shared" 'read F <<< --har; git reset "$F"d'
_assert_block "QN-G12: PIN the read form of QN-G11 stays refused"
_run_in "$_D/shared" 'F=--force; git push "$F" origin main'
_assert_block "QN-G13: PIN control: the unfused --force"
_run_in "$_D/shared" 'F=-A; git add "$F"'
_assert_block "QN-G14: PIN control: the unfused add -A"
_run_in "$_D/shared" 'F=--forc; git push "$F"_ origin main'
_assert_allow "QN-G15: PIN the quote ends the name, and \"\$F\"_ is the harmless --forc_"
_run_in "$_D/shared" 'F=-; git status "$F"s'
_assert_allow "QN-G16: PIN a completed harmless flag (status -s) stays allowed"
_run_in "$_D/shared" 'F=--sof; git reset "$F"t'
_assert_allow "QN-G17: FIX (a removed refusal, as bash reads it) a completed --soft reset is allowed, as \"git reset --soft\" is; refused before the change as an unknown reset word"

_run_in "$_D/shared" 'G=; F=--forc; git push "\$G""$F"e origin main'
_assert_allow "QN-G18: PIN a word holding a literal \$ keeps its old reading (bash pushes the harmless \$G--force; allowed before the change)"
_ln=$(printf 'F%.0s' $(seq 258))
_run_in "$_D/shared" "$_ln=--forc; git push \"\$$_ln\"e origin main"
_assert_block "QN-G19: FIX a 258-character name ends at its quote too (push --force)"
unset _ln

# ── A reference's default ends at its balancing `}` (brief 2026-11-04-extractor-reference-default-ends-at-first-close-brace) ──
# bash ends `${X:-…}` at the `}` that balances its `${`, past a nested `${…}` and anything quoted; the extractor's REF_RE
# ended it at the first `}`, so the word read as the KNOWN `--hard}` / `--hard"}` and the reset ran (bash: `git reset
# --hard` for every shape below, shell oracle 2026-11-24).
_run "$CWD" 'X=--hard; git reset ${X:-a}'
_assert_block "RD-G1: PIN control: the unnested default form resets --hard"
_run "$CWD" 'X=--hard; git reset ${X:-${Y:-a}}'
_assert_block "RD-G2: FIX a nested default does not end the reference at its inner }"
_run "$CWD" 'X=--hard; git reset ${X:-"}"}'
_assert_block "RD-G3: FIX a quoted } in the default does not end the reference"
_run "$CWD" 'X=--hard; git reset ${X:-\}}'
_assert_block "RD-G4: FIX an escaped } in the default does not end the reference"
_run "$CWD" 'X=--hard; git reset "${X:-'"'"'}'"'"'}"'
_assert_block "RD-G5: FIX a single-quoted } in a double-quoted word's default does not end the reference"
# Such a default bash would use is unknown (operator pick 2026-11-24, (b′)); a value the string sets is used, as bash
# never reads the default then.
_run "$CWD" 'git reset ${X:-"--hard"}'
_assert_block "RD-G6: FIX a quoted default bash uses is unknown (bash: git reset --hard; read as the known \"--hard\" before)"
_run "$CWD" 'F=--force; git push origin ${F:-"}"}'
_assert_block "RD-G7: FIX a set value is read past a quoted } (push --force; the known --force\"} before)"
_run "$CWD" 'X=--soft; git reset ${X:-${Y:-a}}'
_assert_allow "RD-G8: PIN negative control: a set --soft keeps its value past a nested default"
_run "$CWD" 'X=--soft; git reset ${X:-"}"}'
_assert_allow "RD-G9: PIN negative control: a set --soft keeps its value past a quoted }"
# A `$'…'` span's `\'` does not close it, so the reference ends at the `}` after it (close review round 1,
# 2026-11-24: an end read past that `}` dropped the suffix, so `--` + `hard` read as the harmless `--`).
_rd_c=$(cat <<'RDEOF'
X=--; git reset ${X:-$'\''}hard
RDEOF
)
_run "$CWD" "$_rd_c"
_assert_block "RD-G10: FIX a set value keeps the suffix after an ANSI-C default (bash: git reset --hard)"
_rd_c=$(cat <<'RDEOF'
F=--; git push origin ${F:-$'\''}force
RDEOF
)
_run "$CWD" "$_rd_c"
_assert_block "RD-G11: FIX the same for push (bash: git push origin --force)"
unset _rd_c

# END OF OPTIONS (2026-11-24): eval drops one `--` before its code, as bash does
# (.planning/backlog/shipped/2026-11-07-extractor-keeps-evals-double-dash-as-the-bodys-first-word.md).
_run_in "$_D/shared" "eval -- 'git reset --hard'"
_assert_block "ED-G1: FIX eval -- 'git reset --hard' (allowed before: the body's first word was --)"
_run_in "$_D/shared" 'eval -- git reset --hard'
_assert_block "ED-G2: FIX eval -- with unquoted operands"
_run_in "$_D/shared" "eval '--' 'git reset --hard'"
_assert_block "ED-G3: FIX a quoted -- is the same word"
_run_in "$_D/shared" "S='git reset --hard'; eval -- \"\$S\""
_assert_block "ED-G4: FIX eval -- \"\$S\" reads its value as eval \"\$S\" does"
_run_in "$_D/shared" "eval -- 'cd $_D/shared; git add -A'"
_assert_block "ED-G6: PIN eval -- 'cd <shared>; git add -A' (refused before too)"
_run_in "$_D/shared" "bash -c -- 'git reset --hard'"
_assert_block "ED-G7: PIN bash -c -- (the shell reader already dropped the --)"
_run_in "$_D/shared" 'command -- git reset --hard'
_assert_block "ED-G8: PIN command -- git reset --hard"
_run_in "$_D/shared" 'exec -- git reset --hard'
_assert_block "ED-G9: PIN exec -- git reset --hard"
_run_in "$_D/shared" "builtin -- cd $_D/shared; git add -A"
_assert_block "ED-G10: PIN builtin -- cd <shared>; git add -A"
_run_in "$_D/shared" "eval -- 'git status'"
_assert_allow "ED-G11: PIN eval -- 'git status' stays allowed"
_run_in "$_D/shared" 'eval -- -- git reset --hard'
_assert_allow "ED-G12: PIN eval -- -- git reset --hard runs a command named -- (bash), so it stays allowed"
_run_in "$_D/shared" "eval -x 'git reset --hard'"
_assert_allow "ED-G13: PIN eval -x is an invalid option and runs nothing"
_run_in "$_D/shared" "trap -- - EXIT"
_assert_allow "ED-G14: PIN trap -- - EXIT resets the signal"

# ENV - (2026-11-25, brief 2026-11-24-scope-guard-top-level-walk-misses-a-recursive-rm-behind-most-wrappers, AC-2):
# GNU env reads a lone `-` before its NAME=v operands as -i, so the command after it runs.
_run_in "$_D/shared" 'env - git reset --hard'
_assert_block "WW-G1: FIX env - git reset --hard (allowed before: the command was read as -)"
_run_in "$_D/shared" 'env -u A - git reset --hard'
_assert_block "WW-G2: FIX env -u A - git reset --hard"
_run_in "$_D/shared" 'env X=1 - git reset --hard'
_assert_allow "WW-G3: PIN env X=1 - git reset --hard runs a command named - (GNU env)"
# ENV - BEFORE A CD VERB (2026-11-25, audit D8): bash execs no cd behind `env -`, so git runs in the shared primary.
_run_in "$_D/shared" 'env - cd /tmp; git add -A'
_assert_block "WW-G4: RESTORE env - cd /tmp; git add -A (lost by aafcd175)"
_run_in "$_D/shared" "env - cd /tmp; bash -c 'git add -A'"
_assert_block "WW-G5: RESTORE env - cd /tmp; bash -c 'git add -A' (lost by aafcd175)"
_run_in "$_D/shared" 'env - cd /tmp && git add -A'
_assert_block "WW-G6: RESTORE env - cd /tmp && git add -A (lost by aafcd175)"
_run_in "$_D/shared" "env - cd /tmp && bash -c 'git add -A'"
_assert_block "WW-G7: RESTORE env - cd /tmp && bash -c 'git add -A' (lost by aafcd175)"
_run_in "$_D/shared" 'env -- - cd /tmp; git add -A'
_assert_block "WW-G8: RESTORE env -- - cd /tmp; git add -A (lost by aafcd175)"
_run_in "$_D/shared" "env -- - cd /tmp; bash -c 'git add -A'"
_assert_block "WW-G9: RESTORE env -- - cd /tmp; bash -c 'git add -A' (lost by aafcd175)"
_run_in "$_D/shared" 'env - pushd /tmp; git add -A'
_assert_block "WW-G10: RESTORE env - pushd /tmp; git add -A (lost by aafcd175)"
_run_in "$_D/shared" "env - pushd /tmp; bash -c 'git add -A'"
_assert_block "WW-G11: RESTORE env - pushd /tmp; bash -c 'git add -A' (lost by aafcd175)"
_run_in "$_D/shared" "cd /tmp; env - cd $_D/shared; git add -A"
_assert_block "WW-G12: PIN cd /tmp; env - cd <shared>; git add -A stays blocked (the -i reading's directory is joined; a stated over-refusal since aafcd175)"
_run_in "$_D/shared" "env - eval 'cd /tmp'; git add -A"
_assert_block "WW-G13: RESTORE env - eval 'cd /tmp'; git add -A (lost by aafcd175)"
_run_in "$_D/shared" "env - trap 'cd /tmp' EXIT; git add -A"
_assert_block "WW-G14: RESTORE env - trap 'cd /tmp' EXIT; git add -A (lost by aafcd175)"

# PATHNAME EXPANSION OF A COMMAND NAME (brief 2026-11-04-extractor-pathname-expansion-of-a-command-name-not-modelled, AC-1).
# bash globs an unquoted command-name word against the filesystem before it runs it: `/usr/bin/g[i]t` is /usr/bin/git on
# any host with git there (ground truth reports/2026-11-04-presteer-extractor-brace-expansion-evidence/ground-truth/gt-glob.out).
_run "$CWD" '/usr/bin/g[i]t reset --hard'
_assert_block "PG-G1: FIX /usr/bin/g[i]t reset --hard runs /usr/bin/git reset --hard"
_run "$CWD" '/usr/bin/gi[t] reset --hard'
_assert_block "PG-G2: FIX a bracket closing the name (/usr/bin/gi[t]) is the same command"
_run "$CWD" '/usr/b?n/git reset --hard'
_assert_block "PG-G3: PIN a glob in the directory part only keeps the basename git (blocked before too)"
_run "$CWD" '/usr/*/git reset --hard'
_assert_block "PG-G4: PIN /usr/*/git reset --hard (blocked before too)"
_run "$CWD" '"/usr/bin/g[i]t" reset --hard'
_assert_allow "PG-G5: PIN a quoted pattern is not expanded (bash: command not found), so it is not read as git"
_run "$CWD" '/usr/bin/g\[i]t reset --hard'
_assert_allow "PG-G6: PIN an escaped [ is literal (bash: command not found)"
# AC-2: an argument bash may glob is unknown here, never matched against a directory (operator ruling 2026-11-24, B):
# bash runs `git reset --hard` where a file named `--hard` is in the cwd and passes the literal `--har[d]` (git refuses
# it) where none is, and a file the string makes first is invisible to a hook (`touch -- --hard; …`).
mkdir -p "$_D/pg-nofile" "$_D/pg-file" && : > "$_D/pg-file/--hard"
_run_in "$_D/pg-nofile" 'git reset --har[d]'
_assert_block "PG-G7: FIX git reset --har[d] with no ./--hard file is refused (the pattern is unknown here)"
_run_in "$_D/pg-file" 'git reset --har[d]'
_assert_block "PG-G8: FIX git reset --har[d] beside a ./--hard file (bash: git reset --hard)"
_run_in "$_D/pg-nofile" 'touch -- --hard; git reset --har?'
_assert_block "PG-G9: FIX a ./--hard the same string makes first (bash: git reset --hard)"
_run_in "$_D/pg-file" 'git reset "--har[d]"'
_assert_allow "PG-G10: PIN a quoted pattern is literal (bash passes --har[d], which git refuses)"
_run_in "$_D/pg-file" 'X=--har?; git reset $X'
_assert_block "PG-G11: FIX bash globs what an unquoted reference fills in (git reset --hard beside ./--hard)"
_run_in "$_D/pg-file" 'X=--har?; git reset "$X"'
_assert_allow "PG-G12: PIN a quoted reference is not globbed (bash passes --har?)"
_run "$CWD" 'G=/usr/bin/g[i]t; $G reset --hard'
_assert_block "PG-G13: FIX a head value bash globs (G=/usr/bin/g[i]t; \$G reset --hard runs git)"
_run "$CWD" "bash -c '/usr/bin/g[i]t reset --hard'"
_assert_block "PG-G14: FIX a glob command name inside a bash -c body"
_run "$CWD" '/usr/bin/e[n]v git reset --hard'
_assert_block "PG-G15: FIX a wrapper named by a pattern unwraps (bash: env git reset --hard)"
_run "$CWD" 'ls *.md && git status --short -- src/*'
_assert_allow "PG-G16: PIN negative control: globbed arguments of a harmless command stay allowed"
_run_in "$_D/pg-file" "git reset --har[d']'"
_assert_block "PG-G17: PIN a partly quoted pattern is unknown here (bash passes --har[d] as written: the quoted ] closes nothing)"


# ── A flag a reference DEFAULT supplies (brief 2026-11-24-git-guard-flag-arms-allow-a-reference-default-that-supplies-a-flag) ──
# Since 2026-11-24 (b′) a quoted or nested default bash uses leaves the word unknown, and the push, clean and checkout
# arms judged an unknown word only when its known text starts with `-`; the word reads `${F:-"--force"}`. bash runs the
# flag in each FIX shape (shell oracle 2026-11-25, F / G / R unset).
_run "$CWD" 'git push origin ${F:-"--force"}'
_assert_block "FD-G1: FIX a double-quoted default supplies --force (bash: git push origin --force)"
_run "$CWD" "git push origin \${F:-'-f'}"
_assert_block "FD-G2: FIX a single-quoted default supplies -f (bash: git push origin -f)"
_run "$CWD" 'git push origin ${F:-${G:---force}}'
_assert_block "FD-G3: FIX a nested default supplies --force (bash: git push origin --force)"
_run_in "$_D/shared" 'git clean ${F:-"-fdx"}'
_assert_block "FD-G4: FIX a quoted default supplies -fdx in the shared primary (bash: git clean -fdx)"
_run_in "$_D/shared" 'git checkout ${F:-"-B"} main'
_assert_block "FD-G5: FIX a quoted default supplies -B in the shared primary (bash: git checkout -B main)"
_run "$CWD" 'git push origin ${R:-"+main"}'
_assert_block "FD-G6: FIX a quoted default supplies the refspec +main (bash: git push origin +main)"
_run "$CWD" 'git push origin ${B:-"main"}'
_assert_allow "FD-G7: PIN negative control: a default supplying a branch name stays allowed (bash: git push origin main)"
_run_in "$_D/shared" 'git clean -n ${F:-"x"}'
_assert_allow "FD-G8: PIN negative control: a default supplying a path to a dry run stays allowed (bash: git clean -n x)"
_run "$CWD" "git push origin \"\${F:-'--force'}\""
_assert_allow "FD-G9: PIN negative control: in a double-quoted word the default's single quotes stay (bash: git push origin \"'--force'\")"
_run "$CWD" 'F=main; git push origin ${F:-"--force"}'
_assert_allow "FD-G10: PIN negative control: a value the string sets is used, never the default (bash: git push origin main)"
_run "$CWD" "bash -c 'git push origin \${F:-\"--force\"}'"
_assert_block "FD-G11: FIX the same inside a bash -c body (bash: git push origin --force)"
_run "$CWD" 'git push origin "${F:-${G:---force}}"'
_assert_block "FD-G12: FIX a nested default in a double-quoted word (bash: git push origin --force)"
_run "$CWD" 'G=-f; git push origin ${F:-"$G"}'
_assert_block "FD-G13: FIX a default naming a value the string sets (bash: git push origin -f)"
# The readings follow every form the word had without them, so the 16-form cap cuts a reading first: interleaved, they
# pushed F's last value (--force) past the cap.
_fd_c=''
for _k in $(seq 15); do _fd_c+="if x; then F=a$_k; fi; "; done
_run "$CWD" "${_fd_c}if x; then F=--force; fi; git push origin \$F \${X:-\"x\"}"
_assert_block "FD-G14: PIN negative control for the form order: a value the word had before its default's reading still blocks"
unset _fd_c _k
# A reading never counts toward the cap (close review round 1, 2026-11-25): at aa7cd685 nine values of a later word
# beside ${F:-"main"} passed it, so a literal --dry-run was marked unknown and refused as a possible --force.
_run "$CWD" 'for X in --dry-run v02 v03 v04 v05 v06 v07 v08 v09; do git push origin ${F:-"main"} "$X"; done'
_assert_allow "FD-G15: FIX a default's reading does not push a later word past the cap (bash: git push origin main --dry-run, …)"
_run "$CWD" 'for X in --dry-run v02 v03 v04 v05 v06 v07 v08 v09; do git push origin ${F:-"--force"} "$X"; done'
_assert_block "FD-G16: PIN negative control: the reading itself survives the cut (bash: git push origin --force --dry-run, …)"

# ── STATE WORDS (brief 2026-11-24-git-guard-cd-model-reads-tilde-plus-minus-and-user-forms-as-relative-paths) ──
# `~+`, `~-`, `~name` and `$PWD` / `$OLDPWD` are filled from the shell's directory state or the user's passwd home, as
# bash fills them (shell oracle, reports/2026-11-25-git-guard-state-words-evidence/gt2.out: the primary as /usr; a
# Bash call starts with OLDPWD unset). FIX: bash runs the git command in the primary and the pre-change guard allows
# it (rc 0): ST1–ST16. ALLOW: the negative controls — a quoted or escaped prefix and an unknown user stay literal, an
# unset OLDPWD leaves `~-` literal and `$OLDPWD` empty, and each word names where bash is.
_P="$_D/shared"
mkdir -p "$_P/stsub"
# A passwd user whose home is a searchable directory with no symlink in its path, and the `../` run that climbs from
# it to /, so `~name/../..<P>` names the primary wherever the fixture is.
_st_u="" _st_up=""
while IFS=: read -r _st_n _ _ _ _ _st_h _; do
  [[ "$_st_n" =~ ^[A-Za-z_][A-Za-z0-9._-]*$ && "$_st_h" == /* && -d "$_st_h" && -x "$_st_h" ]] || continue
  [[ "$(cd "$_st_h" 2>/dev/null && pwd -P)" == "${_st_h%/}" || "$_st_h" == / ]] || continue
  _st_u=$_st_n; _st_x="${_st_h%/}"
  while [[ -n "$_st_x" ]]; do _st_up+="/.."; _st_x="${_st_x%/*}"; done
  break
done </etc/passwd
if [[ -z "$_st_u" ]]; then
  echo "FAIL ST fixture: no passwd user with a searchable, symlink-free home"; FAILED=$((FAILED + 1))
fi
_st_R="~$_st_u$_st_up$_P"
_run_in "$_D/norepo" "cd $_st_R && git add -A"
_assert_block "ST1: FIX cd ~user/<path to the primary> && git add -A"
_run_in "$_D/norepo" "git -C $_st_R add -A"
_assert_block "ST2: FIX git -C ~user/<path to the primary> add -A"
_run_in "$_D/norepo" "cd $_P; cd /tmp; cd ~- && git add -A"
_assert_block "ST3: FIX cd ~- returns to the primary (OLDPWD)"
_run_in "$_D/norepo" "cd $_P; cd /tmp; git -C ~- add -A"
_assert_block "ST4: FIX git -C ~- names the primary"
_run_in "$_D/norepo" "cd $_P; cd ~+ && git add -A"
_assert_block "ST5: FIX cd ~+ stays in the primary (PWD)"
_run_in "$_D/norepo" "cd $_P; cd /tmp; git -C \"\$OLDPWD\" add -A"
_assert_block "ST6: FIX git -C \"\$OLDPWD\" names the primary"
_run_in "$_D/norepo" "cd $_P; cd \"\$PWD\" && git add -A"
_assert_block "ST7: FIX cd \"\$PWD\" stays in the primary"
_run_in "$_D/norepo" "cd $_P && git -C \"\${PWD}\" add -A"
_assert_block "ST8: FIX git -C \"\${PWD}\" names the primary"
_run_in "$_D/norepo" "cd $_P/stsub; cd /tmp; cd ~-/.. && git add -A"
_assert_block "ST9: FIX cd ~-/<rest> resolves the rest from OLDPWD"
_run_in "$_D/norepo" "cd $_P; cd /tmp; pushd ~- && git add -A"
_assert_block "ST10: FIX pushd ~- goes to OLDPWD"
_run_in "$_D/norepo" "cd $_P; bash -c 'cd /tmp; cd ~- && git add -A'"
_assert_block "ST11: FIX a bash -c child's own OLDPWD"
_run_in "$_D/norepo" "cd $_P; cd /tmp; bash -c 'cd ~- && git add -A'"
_assert_block "ST12: FIX a bash -c child inherits OLDPWD (bash exports it)"
_run_in "$_D/norepo" "cd $_P; cd /tmp; echo \"~-\"; cd ~- && git add -A"
_assert_block "ST13: FIX an unquoted ~- beside a quoted one still expands"
_run_in "$_P" 'git -C "$OLDPWD" add -A'
_assert_block "ST14: FIX git -C \"\$OLDPWD\" with OLDPWD unset is git -C '' (git stays in the primary)"
_run_in "$_P" 'cd "$OLDPWD" && git add -A'
_assert_block "ST15: FIX cd \"\$OLDPWD\" with OLDPWD unset is cd '' (bash stays in the primary)"
_run_in "$_P" 'X=$PWD; git -C "$X" add -A'
_assert_block "ST16: FIX a value holding \$PWD with no cd before its use (bash fills it at the assignment)"
_run_in "$_D/norepo" "cd $_P; cd /tmp; cd \"~-\" && git add -A"
_assert_allow "ST17: ALLOW a double-quoted ~- stays literal (bash: cd fails)"
_run_in "$_D/norepo" "cd $_P; cd '~+' && git add -A"
_assert_allow "ST18: ALLOW a single-quoted ~+ stays literal (bash: cd fails)"
_run_in "$_D/norepo" "cd $_P; cd /tmp; cd \\~- && git add -A"
_assert_allow "ST19: ALLOW an escaped ~- stays literal"
_run_in "$_D/norepo" "cd $_P; cd /tmp; cd ~-\"/stsub\" && git add -A"
_assert_allow "ST20: ALLOW ~- with a quoted rest stays literal (bash: a quoted character in the tilde prefix)"
_run_in_home "$_P" "$_D/norepo" "cd ~nosuchuser && git add -A"
_assert_allow "ST21: ALLOW an unknown user stays literal, never HOME (HOME the primary; bash: cd fails)"
_run_in "$_P" "cd ~- && git add -A"
_assert_allow "ST22: ALLOW ~- with OLDPWD unset stays literal (bash: cd fails)"
_run_in "$_D/norepo" "cd /tmp; cd ~- && git add -A"
_assert_allow "ST23: ALLOW cd ~- returns to the non-repo start"
_run_in "$_D/norepo" "cd $_P; cd /tmp; cd ~+ && git add -A"
_assert_allow "ST24: ALLOW ~+ is where the shell is (/tmp)"
_run_in "$_D/norepo" "cd $_P; cd /tmp; cd /; cd ~- && git add -A"
_assert_allow "ST25: ALLOW ~- is the last directory left (/tmp), not an earlier one"
_run_in "$_D/norepo" 'git -C "$OLDPWD" add -A'
_assert_allow "ST26: ALLOW git -C \"\$OLDPWD\" with OLDPWD unset stays in the non-repo start"
_run_in "$_D/norepo" "cd $_P; cd /tmp; git -C \"\$PWD\" add -A"
_assert_allow "ST27: ALLOW \$PWD is where the shell is (/tmp)"
_run_in "$_D/norepo" "X=\$PWD; cd $_P; git -C \"\$X\" add -A"
_assert_allow "ST28: ALLOW a value holding \$PWD keeps the directory of its assignment (the non-repo start), not the one at its use"
_run_in "$_D/norepo" "X=~+; cd $_P; git -C \$X add -A"
_assert_allow "ST29: ALLOW the same for X=~+"
unset _st_u _st_up _st_n _st_h _st_x _st_R

# ── Summary ──────────────────────────────────────────────────────────────
echo ""
echo "$PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]] && exit 0 || exit 1
