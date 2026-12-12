#!/bin/bash
# probe-run-probes-convention-a.sh
#
# SAFE_FOR_LIVE: yes  (fully mktemp-isolated; copies run-probes.sh into a tmp
#                      REPO-shaped tree; never touches the live repo, ~/.claude,
#                      or ~/.cache/dhx)
# RUNTIME: ~3s
#
# INVARIANT: scripts/run-probes.sh gates its non-zero-RC FAIL increment on the
# probe's resolved exit_code_convention (read from the per-probe outcome JSON):
#   - Convention A (exit_0_means_v1_2_work_warranted) + conclusion supersession_found_*
#     at RC 1|2 → NOT a FAIL (bucketed into the SUPERSESSION counter / line).
#   - Convention A + conclusion error|ambiguous, OR RC>=3 → FAIL.
#   - Convention B (field absent or exit_0_means_pass) + non-zero RC → FAIL (unchanged).
#   - Non-zero RC with missing/unparseable JSON (or absent jq) → fail SAFE → FAIL.
#
# Backs:
#   - .planning/backlog/2026-05-13-run-probes-convention-a-recognition.md
#   - quick task 260526-1qm (Convention-A FAIL gating in run-probes.sh)
#
# Method (black-box — exercises the REAL loop, not a copy of its logic):
#   For each case build an isolated mktemp REPO-shaped sandbox:
#     <tmp>/scripts/run-probes.sh        ← copy of the live script under test
#     <tmp>/tests/probes/probe-fixture-<case>.sh  ← fake probe (exits chosen RC)
#     <tmp>/tests/probes/.results/v1.3-multi-cc-ver/<cc>/probe-fixture-<case>.json
#   run-probes.sh derives REPO from `dirname "$0"/..` and globs
#   $REPO/tests/probes/probe-*.{js,sh}, so the copied script is confined to the
#   single fake probe in the sandbox. The outcome JSON is written into BOTH the
#   resolved active-cc dir AND the literal `unknown` dir so the case is
#   version-agnostic (the loop resolves whichever the host `claude --version`
#   yields, falling back to `unknown`).
#
# Run: bash tests/probes/probe-run-probes-convention-a.sh
#
# CC-STDERR-EXEMPT: spawns no Claude Code child. Every capture is
#   `bash scripts/run-probes.sh` run over mktemp FIXTURE probes. Measured
#   2026-09-18: the only `claude -p` in this file is line 152, a comment naming
#   another probe. Convention: tests/probes/README.md § "A classifier's INPUT is
#   a surface too".
#

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REAL_RUN_PROBES="${DHX_PROBE_RUN_PROBES:-$SCRIPT_DIR/../../scripts/run-probes.sh}"
PASS=0
FAIL=0

# Since 2026-10-11 run-probes.sh extends a budget while the box is oversubscribed. The budget
# cells below assert the kill at the DECLARED budget, so pin every runner this probe starts to
# an idle load; on a busy box the real /proc/loadavg would let `budget-tiny` sleep past its
# 1s and turn this probe into a load-dependent red. The load path is
# probe-run-probes-load-budget.sh's to assert.
IDLE_LOADAVG=$(mktemp)
[[ -n "$IDLE_LOADAVG" && -f "$IDLE_LOADAVG" ]] || { echo "FAIL fixture setup: mktemp failed for the idle load pin (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -f "$IDLE_LOADAVG"' EXIT
printf '0.00 0.00 0.00 1/100 1\n' > "$IDLE_LOADAVG"
export RUN_PROBES_LOADAVG_FILE="$IDLE_LOADAVG" RUN_PROBES_NPROC=32

assert() {
  local name="$1" cond="$2"
  if [[ "$cond" == "true" ]]; then
    echo "OK   $name"; PASS=$((PASS+1))
  else
    echo "FAIL $name"; FAIL=$((FAIL+1))
  fi
}

# Resolve the active CC version the way run-probes.sh does, so the JSON lands
# where the loop looks. Also write into `unknown` for version-agnosticism.
ACTIVE_CC=$(claude --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
[[ -n "$ACTIVE_CC" ]] || ACTIVE_CC="unknown"

# build_sandbox <out-var> <case> <exit_rc> <write_json:yes|no> [jq-args for the JSON object]
# Creates the tmp tree, the fake probe, and (optionally) the outcome JSON in
# both the active-cc dir and the unknown dir, and sets <out-var> to the tmp REPO path.
# OUT-VAR, never `X=$(build_sandbox …)`: a builder run inside $( ) is a subshell, so its
# setup gate's `exit 1` would stop only the subshell and the caller would carry on with an
# empty path — `cd ""` stays in the real repo (2026-09-25 fixture-setup brief).
build_sandbox() {
  local _out="$1" case_name="$2" rc="$3" write_json="$4"; shift 4
  local tmp; tmp=$(mktemp -d)
  [[ -n "$tmp" && -d "$tmp" ]] || { echo "FAIL fixture setup: mktemp -d failed for case $case_name (TMPDIR='${TMPDIR-}') — the cases below would run run-probes.sh from the real repo"; exit 1; }
  mkdir -p "$tmp/scripts" "$tmp/tests/probes"
  cp "$REAL_RUN_PROBES" "$tmp/scripts/run-probes.sh"
  [[ -f "$tmp/scripts/run-probes.sh" ]] || { echo "FAIL fixture setup: run-probes.sh copy missing in $tmp (case $case_name)"; exit 1; }
  { mkdir -p "$tmp/scripts/lib" && cp "$SCRIPT_DIR/../../scripts/lib/probe-budget.sh" "$tmp/scripts/lib/"; } || { echo "FAIL fixture setup: cannot copy scripts/lib/probe-budget.sh"; exit 1; }

  local probe="$tmp/tests/probes/probe-fixture-${case_name}.sh"
  {
    echo '#!/bin/bash'
    echo "# SAFE_FOR_LIVE: yes"
    echo "exit $rc"
  } > "$probe"
  chmod +x "$probe"

  if [[ "$write_json" == "yes" ]]; then
    local obj; obj=$(jq -n "$@")
    local d
    for d in "$ACTIVE_CC" "unknown"; do
      mkdir -p "$tmp/tests/probes/.results/v1.3-multi-cc-ver/$d"
      printf '%s\n' "$obj" > "$tmp/tests/probes/.results/v1.3-multi-cc-ver/$d/probe-fixture-${case_name}.json"
    done
  fi
  printf -v "$_out" '%s' "$tmp"
}

# run_case <tmp-repo> → captures stdout into RUN_OUT, exit into RUN_RC, and
# parses the summary-line FAIL + SUPERSESSION counts into SUM_FAIL / SUM_SUP.
RUN_OUT=""; RUN_RC=0; SUM_FAIL=0; SUM_SUP=0
run_case() {
  local tmp="$1"
  RUN_OUT=$(cd "$tmp" && bash scripts/run-probes.sh 2>&1); RUN_RC=$?
  local summary; summary=$(printf '%s\n' "$RUN_OUT" | grep '^Probes:' | tail -1)
  SUM_FAIL=$(printf '%s' "$summary" | grep -oE '[0-9]+ failed' | grep -oE '^[0-9]+' || echo 0)
  SUM_SUP=$(printf '%s' "$summary" | grep -oE '[0-9]+ supersession-observed' | grep -oE '^[0-9]+' || echo 0)
  [[ -n "$SUM_FAIL" ]] || SUM_FAIL=0
  [[ -n "$SUM_SUP" ]] || SUM_SUP=0
}

# ---- CASE A: Convention A pass-through (exit 1, supersession_found_*) --------
build_sandbox TA "case-a" 1 yes \
  '{probe_id:"probe-fixture-case-a", exit_code:1, exit_code_convention:"exit_0_means_v1_2_work_warranted", conclusion:"supersession_found_drop_p3"}'
run_case "$TA"
assert "CASE A: supersession_found at exit 1 → FAIL count == 0" "$([[ "$SUM_FAIL" -eq 0 ]] && echo true || echo false)"
assert "CASE A: SUPERSESSION count >= 1" "$([[ "$SUM_SUP" -ge 1 ]] && echo true || echo false)"
assert "CASE A: [SUPERSESSION OBSERVED] line present" "$(grep -q '\[SUPERSESSION OBSERVED\]' < <(printf '%s' "$RUN_OUT") && echo true || echo false)"
assert "CASE A: run-probes exits 0" "$([[ "$RUN_RC" -eq 0 ]] && echo true || echo false)"
rm -rf "$TA"

# ---- CASE B: Convention A ambiguous (exit 2) → FAIL -------------------------
build_sandbox TB "case-b" 2 yes \
  '{probe_id:"probe-fixture-case-b", exit_code:2, exit_code_convention:"exit_0_means_v1_2_work_warranted", conclusion:"ambiguous"}'
run_case "$TB"
assert "CASE B: conclusion=ambiguous → FAIL count >= 1" "$([[ "$SUM_FAIL" -ge 1 ]] && echo true || echo false)"
assert "CASE B: run-probes exits non-zero" "$([[ "$RUN_RC" -ne 0 ]] && echo true || echo false)"
rm -rf "$TB"

# ---- CASE C: Convention A error → FAIL --------------------------------------
# WARNING (plan-checker): the fake probe MUST exit non-zero, else RC==0 routes
# to the PASS branch and the Convention-A gating block is never entered. We use
# exit 1 so the conclusion:error path is actually exercised.
build_sandbox TC "case-c" 1 yes \
  '{probe_id:"probe-fixture-case-c", exit_code:1, exit_code_convention:"exit_0_means_v1_2_work_warranted", conclusion:"error"}'
run_case "$TC"
assert "CASE C: conclusion=error → FAIL count >= 1" "$([[ "$SUM_FAIL" -ge 1 ]] && echo true || echo false)"
assert "CASE C: run-probes exits non-zero" "$([[ "$RUN_RC" -ne 0 ]] && echo true || echo false)"
rm -rf "$TC"

# ---- CASE D: Convention B unchanged (exit 1, no exit_code_convention) → FAIL -
build_sandbox TD "case-d" 1 yes \
  '{probe_id:"probe-fixture-case-d", exit_code:1, conclusion:"failed"}'
run_case "$TD"
assert "CASE D: Convention B non-zero → FAIL count >= 1" "$([[ "$SUM_FAIL" -ge 1 ]] && echo true || echo false)"
assert "CASE D: run-probes exits non-zero" "$([[ "$RUN_RC" -ne 0 ]] && echo true || echo false)"
rm -rf "$TD"

# ---- CASE E: fail-SAFE (exit 1, NO outcome JSON written) → FAIL -------------
build_sandbox TE "case-e" 1 no
run_case "$TE"
assert "CASE E: missing JSON fails SAFE → FAIL count >= 1" "$([[ "$SUM_FAIL" -ge 1 ]] && echo true || echo false)"
assert "CASE E: run-probes exits non-zero" "$([[ "$RUN_RC" -ne 0 ]] && echo true || echo false)"
rm -rf "$TE"

# ---- CASE P: temp-dir preflight (2026-09-25) --------------------------------
# run-probes.sh refuses to START when `mktemp -d` fails under $TMPDIR or under a literal
# /tmp template, because a probe whose mktemp fails builds its fixture in the repo it runs
# from. Discriminator: the fixture probe touches a marker, so "refused" is proven by the
# marker's absence, not by the message alone.
build_sandbox TP "case-p" 0 no
printf '#!/bin/bash\n# SAFE_FOR_LIVE: yes\ntouch "%s/RAN"\n' "$TP" > "$TP/tests/probes/probe-fixture-case-p.sh"
P_OUT=$(cd "$TP" && TMPDIR="$TP/no-such-dir" bash scripts/run-probes.sh 2>&1); P_RC=$?
assert "CASE P1: missing TMPDIR → run-probes exits 2" "$([[ "$P_RC" -eq 2 ]] && echo true || echo false)"
assert "CASE P1: ...with one line naming \$TMPDIR and its value" \
  "$([[ "$(grep -c 'refusing to start' <<<"$P_OUT")" -eq 1 ]] && grep -qF "under \$TMPDIR (TMPDIR='$TP/no-such-dir')" <<<"$P_OUT" && echo true || echo false)"
assert "CASE P1: ...and no probe ran" "$([[ ! -e "$TP/RAN" ]] && ! grep -q '^Probes:' <<<"$P_OUT" && echo true || echo false)"
# A caller that deliberately points TMPDIR at an existing writable fixture dir must NOT be
# refused, and the preflight must leave nothing behind in it.
mkdir -p "$TP/fixture-tmp"
P_OUT=$(cd "$TP" && TMPDIR="$TP/fixture-tmp" bash scripts/run-probes.sh 2>&1); P_RC=$?
assert "CASE P2: writable fixture TMPDIR → not refused, probe ran" \
  "$([[ "$P_RC" -eq 0 && -e "$TP/RAN" ]] && ! grep -q 'refusing to start' <<<"$P_OUT" && echo true || echo false)"
assert "CASE P2: ...and the preflight left no directory behind" \
  "$([[ -z "$(ls -A "$TP/fixture-tmp")" ]] && echo true || echo false)"
rm -f "$TP/RAN"
# The /tmp arm needs /tmp read-only, which only a mount namespace gives without root. bwrap
# with --unshare-pid (the kernel reaps the namespace on exit) and / read-only, the sandbox
# dir re-bound writable and TMPDIR pointed inside it, so ONLY the literal /tmp arm can fail.
# Where bwrap is absent or cannot create a namespace (nested sandbox), record SKIP — never PASS.
# One flag set for the capability check and the run (they differed on --unshare-net until the
# 2026-09-25 close review, which made the check pass where the run could not start).
BW=(bwrap --unshare-pid --die-with-parent --unshare-net --ro-bind / / --dev /dev --proc /proc)
if command -v bwrap >/dev/null 2>&1 && "${BW[@]}" true 2>/dev/null; then
  P_OUT=$("${BW[@]}" --bind "$TP" "$TP" --setenv TMPDIR "$TP/fixture-tmp" --chdir "$TP" \
            bash scripts/run-probes.sh 2>&1); P_RC=$?
  assert "CASE P3: read-only /tmp (TMPDIR fine) → exits 2 naming /tmp" \
    "$([[ "$P_RC" -eq 2 ]] && grep -qF "under /tmp (TMPDIR='$TP/fixture-tmp')" <<<"$P_OUT" && echo true || echo false)"
  assert "CASE P3: ...and no probe ran" "$([[ ! -e "$TP/RAN" ]] && echo true || echo false)"
else
  echo "SKIP CASE P3: bwrap unavailable or cannot create a namespace here — the /tmp arm is unverified on this run"
fi
rm -rf "$TP"

# ---- Summary ----------------------------------------------------------------
echo "---"

# ─────────────────────────────────────────────────────────────────────────────
# SUITE_TIMEOUT per-probe time budget (added 2026-09-18)
#
# Same contract as the cells above — how run-probes.sh assigns a verdict to one
# probe — on its other FAIL path: `[TIMED OUT]` increments FAIL just as a bad RC
# does. Filed here rather than as its own probe for that reason.
#
# The budget replaced a hardcoded `timeout 30`. Two probes are structurally over
# it and cannot be made faster (probe-sync-mirror-publish-gate.sh, O(commits) git
# filter-repo; probe-agent-registry-session-start-cached.sh, two real `claude -p`
# children at 39s) — the second died at 30s on EVERY run under
# --filter SAFE_FOR_LIVE=no.
#
# The parser is SOURCED FROM THE LIVE LIB the runner itself sources, never transcribed. A copied
# regex passes while the shipped one is wrong, which is the failure these cells exist to catch.
# Since 2026-12-12 it lives in scripts/lib/probe-budget.sh (shared with the fixture audit), so the
# cell also checks that run-probes.sh sources that file rather than carrying a parser of its own.

BUDGET_LIB="$(dirname "$REAL_RUN_PROBES")/lib/probe-budget.sh"
assert "budget parser: the live lib that run-probes.sh sources" \
  "$([[ -s "$BUDGET_LIB" ]] && grep -q 'MALFORMED' "$BUDGET_LIB" && grep -q '^source .*lib/probe-budget\.sh' "$REAL_RUN_PROBES" && ! grep -q '^probe_budget() {' "$REAL_RUN_PROBES" && echo true || echo false)"

# bt <rc-var> <out-var> <tag-line> — runs the live parser over a one-line probe carrying
# <tag-line>; sets its rc and stdout into the two out-vars. Out-vars, never `$(bt …)`: inside
# $( ) (and the pipes the old bt_out/bt_rc wrappers used) a failed mktemp left the probe file
# path empty, the parser then refused for the WRONG reason, and every "malformed budget
# REFUSES" cell passed anyway; the gate below could not stop the probe from there either
# (tests/probes/README.md, "Fixture setup is load-bearing"; converted 2026-09-25). Locals are
# _bt_-prefixed so they cannot shadow the out-var names a caller passes.
bt() {
  local _rcv="$1" _outv="$2" tagline="$3" _bt_f _bt_o _bt_r
  _bt_f=$(mktemp)
  [[ -n "$_bt_f" && -f "$_bt_f" ]] || { echo "FAIL fixture setup: mktemp failed for a budget-parser case (TMPDIR='${TMPDIR-}')"; exit 1; }
  { echo '#!/usr/bin/env bash'; [[ -n "$tagline" ]] && echo "$tagline"; echo 'echo hi'; } > "$_bt_f"
  _bt_o=$(bash -c 'source "$1"; probe_budget "$2" 30' _ "$BUDGET_LIB" "$_bt_f"); _bt_r=$?
  rm -f "$_bt_f"
  printf -v "$_rcv" '%s' "$_bt_r"
  printf -v "$_outv" '%s' "$_bt_o"
}

bt _r _o ''
assert "untagged probe gets exactly the 30s default (asserted, not assumed)" \
  "$([[ "$_o" == "30" ]] && echo true || echo false)"
bt _r _o '# SUITE_TIMEOUT: 120'
assert "a declared budget is honoured verbatim (120)" \
  "$([[ "$_o" == "120" ]] && echo true || echo false)"
bt _r _o '// SUITE_TIMEOUT: 90'
assert "the // comment form is read too (JS probes)" \
  "$([[ "$_o" == "90" ]] && echo true || echo false)"
bt _r _o '# SUITE_TIMEOUT: 900'
assert "upper bound 900 accepted" \
  "$([[ "$_o" == "900" ]] && echo true || echo false)"
for bad in 'banana' '-5' '901' '0'; do
  bt _r _o "# SUITE_TIMEOUT: $bad"
  assert "malformed budget '$bad' REFUSES (rc!=0), never silently falls back to 30" \
    "$([[ "$_r" -ne 0 && "$_o" != "30" ]] && echo true || echo false)"
done

# End-to-end: the budget must actually reach `timeout`. A parser that returns the
# right number while the loop still passes 30 to `timeout` satisfies every cell above.
# bsleep <out-var> <case> <tagline> <sleep-secs> -> sets <out-var> to the tmp REPO root
# (out-var for the same reason as build_sandbox above).
bsleep() {
  local _out="$1" name="$2" tagline="$3" secs="$4" tmp; tmp=$(mktemp -d)
  [[ -n "$tmp" && -d "$tmp" ]] || { echo "FAIL fixture setup: mktemp -d failed for budget case $name (TMPDIR='${TMPDIR-}')"; exit 1; }
  mkdir -p "$tmp/scripts" "$tmp/tests/probes"
  cp "$REAL_RUN_PROBES" "$tmp/scripts/run-probes.sh"
  [[ -f "$tmp/scripts/run-probes.sh" ]] || { echo "FAIL fixture setup: run-probes.sh copy missing in $tmp (budget case $name)"; exit 1; }
  { mkdir -p "$tmp/scripts/lib" && cp "$SCRIPT_DIR/../../scripts/lib/probe-budget.sh" "$tmp/scripts/lib/"; } || { echo "FAIL fixture setup: cannot copy scripts/lib/probe-budget.sh"; exit 1; }
  { echo '#!/usr/bin/env bash'
    echo '# SAFE_FOR_LIVE: yes'
    [[ -n "$tagline" ]] && echo "$tagline"
    echo "touch \"$tmp/RAN\""
    echo "sleep $secs"
    echo 'echo "1 passed, 0 failed"'
  } > "$tmp/tests/probes/probe-fixture-$name.sh"
  printf -v "$_out" '%s' "$tmp"
}

bsleep T budget-tiny '# SUITE_TIMEOUT: 1' 3
OUT=$(bash "$T/scripts/run-probes.sh" 2>&1 || true)
assert "tiny budget actually reaches timeout — probe is killed and named" \
  "$(grep -q 'TIMED OUT.*probe-fixture-budget-tiny.*exceeded 1s' <<<"$OUT" && echo true || echo false)"
rm -rf "$T"

# The mutation PAIR: identical body, only the tag differs, opposite outcome.
bsleep T budget-generous '# SUITE_TIMEOUT: 60' 3
OUT=$(bash "$T/scripts/run-probes.sh" 2>&1 || true)
assert "same 3s body under a 60s budget completes — the pair proves the tag is causal" \
  "$(! grep -q 'TIMED OUT' <<<"$OUT" && grep -q '1 passed, 0 failed' <<<"$OUT" && echo true || echo false)"
assert "an explicitly budgeted probe ALWAYS reports elapsed-vs-budget" \
  "$(grep -qE '\[BUDGET\] probe-fixture-budget-generous\.sh — [0-9]+s of 60s' <<<"$OUT" && echo true || echo false)"
rm -rf "$T"

# A malformed tag must REFUSE THE RUN, not run it under the default. If the probe
# executes, its marker file appears — that is the discriminator a message-only
# assertion would miss.
bsleep T budget-bad '# SUITE_TIMEOUT: banana' 0
OUT=$(bash "$T/scripts/run-probes.sh" 2>&1 || true)
assert "malformed budget is reported as a FAIL, not skipped silently" \
  "$(grep -q 'FAIL.*probe-fixture-budget-bad.*malformed SUITE_TIMEOUT' <<<"$OUT" && echo true || echo false)"
assert "...and the probe did NOT execute under a fallback budget" \
  "$([[ ! -f "$T/RAN" ]] && echo true || echo false)"
rm -rf "$T"

# An untagged fast probe must stay quiet, or a 150-probe run drowns in [BUDGET].
bsleep T budget-quiet '' 0
OUT=$(bash "$T/scripts/run-probes.sh" 2>&1 || true)
assert "untagged fast probe emits no [BUDGET] line (the suite stays readable)" \
  "$(! grep -q '\[BUDGET\] probe-fixture-budget-quiet' <<<"$OUT" && echo true || echo false)"
rm -rf "$T"

echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
