#!/usr/bin/env bash
# probe-git-guard-prefilter-cost.sh
#
# Regression probe for dhx/dhx-git-destructive-guard.sh's prefilter strip (CMD_BARE).
#
# Invariant: the guard's quote/backslash strip before its prefilter costs time linear in the command:
#   a 126 KB command dense with quotes is judged in at most 1.2 s of CPU (measured 2026-10-15: 0.30-0.34 s
#   with `tr -d`; 2.29-2.41 s with bash's `${CMD//[\"\'\\]/}`, which at 252 KB took 9.3 s — past CC's 5 s
#   hook timeout, where the call runs unjudged), and the strip still drops quotes before the prefilter
#   reads the words (`"git" "reset" "--hard"` and `g''it re""set --hard` block).
#
# CPU, not wall: CPU time does not grow with run-queue wait, so host load does not redden the cost cell.
#
# Tooth: the pre-change guard (dbbe2066) fails the cost cell (2.3 s > 1.2 s) and passes the two
#   semantic cells.
#
# Backs: docs/decisions.md 2026-10-15 dhx-git-destructive-guard prefilter-strip row.
# Run:   bash tests/probes/probe-git-guard-prefilter-cost.sh
#
# SAFE_FOR_LIVE: yes   (synthetic stdin only; GIT_DIR=/nonexistent so no git call reads a repo; the hook
#                       never executes the command it inspects; no files written)

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="${DHX_GIT_GUARD_HOOK:-$REPO/dhx/dhx-git-destructive-guard.sh}"
[[ -f "$HOOK" ]] || { echo "FAIL hook not found: $HOOK"; exit 1; }
PASSED=0; FAILED=0
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
# The outer backstop scales with the runner's load reading (AC-2); the CPU bound below does not need to.
_T10=$(probe_scaled 10)

_block() {  # label cmd — the guard must block (exit 2, BLOCKED)
  local out rc
  out=$(jq -cn --arg x "$2" '{cwd:"/tmp",tool_input:{command:$x}}' | GIT_DIR=/nonexistent timeout "$_T10" bash "$HOOK" 2>&1); rc=$?
  if [[ "$rc" == 2 && "$out" == *BLOCKED* ]]; then echo "OK   $1"; PASSED=$((PASSED + 1))
  else echo "FAIL $1 — rc=$rc ${out:0:200}"; FAILED=$((FAILED + 1)); fi
}

_block "strip: double-quoted words still reach the prefilter" '"git" "reset" "--hard"'
_block "strip: quotes inside words are dropped before the prefilter" "g''it re\"\"set --hard"

# 18,000 `'a'"b"` tokens and a trailing `# git`: 126 KB, two quote pairs per token, no gated verb, so the
# guard extracts it and allows. CPU of the whole hook run (bash's `time` counts its children).
_dense="echo"; for ((_i = 0; _i < 18000; _i++)); do _dense+=" 'a'\"b\""; done; _dense+=" # git"
_in=$(printf '%s' "$_dense" | jq -cRs '{cwd:"/tmp",tool_input:{command:.}}')
TIMEFORMAT='%U %S'
_t=$( { time (printf '%s' "$_in" | GIT_DIR=/nonexistent timeout "$_T10" bash "$HOOK" >/dev/null 2>&1; echo "rc=$?" >&2); } 2>&1 )
_rc=$(command grep -o 'rc=[0-9]*' <<<"$_t"); _cpu=$(tail -n 1 <<<"$_t" | awk '{printf "%.2f", $1 + $2}')
if [[ "$_rc" == rc=0 ]] && awk -v c="$_cpu" 'BEGIN { exit !(c <= 1.2) }'; then
  echo "OK   cost: a 126 KB quote-dense command is judged in ${_cpu} s CPU (<= 1.2)"; PASSED=$((PASSED + 1))
else
  echo "FAIL cost: a 126 KB quote-dense command took ${_cpu} s CPU (bound 1.2), $_rc"; FAILED=$((FAILED + 1))
fi

echo
echo "$PASSED passed, $FAILED failed"
[[ "$FAILED" == 0 ]]
