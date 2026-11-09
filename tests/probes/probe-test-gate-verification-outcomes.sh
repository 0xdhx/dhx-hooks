#!/usr/bin/env bash
# probe-test-gate-verification-outcomes.sh
#
# Regression probe for dhx/dhx-test-gate.sh's pytest verdicts since 2026-10-14:
# the tests named after this turn's writes run first, then the whole scope in the
# budget left; a failure the run record (lib/pytest-plugin/dhx_test_gate_observer.py)
# saw blocks even after a budget kill; every stop that did not fully verify
# carries ONE systemMessage notice. Backs docs/decisions.md 2026-10-14
# verification-outcomes row (brief 2026-10-03-test-gate-cold-worktree-
# verification-reads-as-pass).
#
# Real pytest (SKIP when the host has none):
#   [1] a clean cache plus a new failing test, with a written-path flag, blocks
#       (the old --last-failed branch ran nothing here and allowed).
#   [2] the same with a legacy EMPTY flag (no paths): the sweep alone blocks.
#   [3] name mapping misses a regression: foo.py changed, test_foo.py passes,
#       test_bar.py fails → the selected run passes, the sweep blocks on test_bar.
#   [4] a failing selected test blocks at once: one run, no sweep.
#   [5] a written failing test under gitignored tmp/ is not selected, not
#       collected, does not block (an explicit path would bypass the ignore hook).
#   [6] a stale lastfailed entry whose file is gone, and a tracked test deleted
#       on disk, are not passed as paths: no exit-4 false block.
#   [7] `"sweep": false`: a stop whose writes map runs only the selection and its
#       notice says so, naming the unmapped write; [7b] a stop whose writes map
#       to nothing still runs the sweep (and blocks on a failure there).
#   [8] an all-skipped suite allows with a notice naming the skips.
#   [9] a non-.py write in a pytest repo is named as not covered.
#  [10] a written ROOT conftest.py skips the selection (the sweep covers it).
#  [11] a directory target: candidate tests come from inside the target only;
#       a write outside the target still maps to a test inside it.
# Real pytest + a delegated cgroup (SKIP otherwise):
#  [12] a failure, then the budget kill: blocks naming the recorded failure.
#  [13] a budget kill with nothing failing: exactly ONE parseable stdout object,
#       holding the budget notice AND the unverified-sibling-checkout note (which
#       then says "ran only in", not "verified").
# The 2026-10-14 review fixes (gate copies with one dependency removed):
#  [14] observer plugin missing: exit 0 allows WITH the unverified notice.
#  [15] no cgroup cap: GNU timeout bounds both runs under ONE deadline (the sweep
#       gets what the selection left), a float budget included; [15b] "2m" falls
#       back to 60s; [15c] 900s is clamped under the hook's 300 s timeout.
#  [16] a selection that ran nothing and left < 2 s: the notice does not say it
#       passed (SKIPs, never reds, when load denies the timing window).
#  [17] a plugin rewrites the exit status to 0 after a failure: blocks.
#  [18] a test starts pytest WITH the gate's plugin: two sessions → notice, not
#       a block on the inner session's intended failure; [18b] without the
#       plugin forced in (statforge's real shape): silent.
#  [19] pytest.exit(returncode=0) with tests unfinished: incomplete notice.
#  [20] a written failing test the scope never collects is named; [20b] a
#       written test that ran is not.
#  [21] SIGTERM / SIGKILL mid-run: no Guard 2 counter left, source flag kept.
#  [22] pytest-xdist -n 2: silent pass, and a failure still blocks.
#
# Asserts blocks by "decision":"block" plus the failing test's name (the gate
# exits 0 either way) and that pytest really ran (the probe moves HOME, which
# hides a user-site pytest; see real_python).
#
# INVARIANT: a stop is silent only when a run record shows tests ran to the end
# and passed over the whole effective scope; anything less blocks on a recorded
# failure or says what it did not verify.
#
# Run: bash tests/probes/probe-test-gate-verification-outcomes.sh
#      PATH=<venv>/bin:$PATH bash tests/probes/probe-test-gate-verification-outcomes.sh
#        (a throwaway uv venv pins another pytest; the INFO line names it)
#      DHX_TEST_GATE_HOOK_UNDER_TEST=<gate> bash tests/probes/probe-test-gate-verification-outcomes.sh
#
# SAFE_FOR_LIVE: yes  (mktemp + HOME / TMPDIR / CLAUDE_PROJECT_DIR overrides;
#                      per-fixture `git init` confines git state to the sandbox;
#                      real pytest on a few trivial files under the gate's own
#                      transient cgroup scope; no live state touched.)
# RUNTIME: ~50s idle (measured 2026-10-14: 47 s, 53 cells; real pytest, sleeps in [15] [16] [21])
# SUITE_TIMEOUT: 120

set -u
# AC-2 (load brief): wall-clock upper bounds below scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }

HOOK="${DHX_TEST_GATE_HOOK_UNDER_TEST:-/home/dhx/repos/hooks/dhx/dhx-test-gate.sh}"

REAL_PY=$(command -v python3 || true)
HAVE_PYTEST=0
if [ -n "$REAL_PY" ] && "$REAL_PY" -m pytest --version >/dev/null 2>&1; then HAVE_PYTEST=1; fi
REAL_USERBASE=""
[ "$HAVE_PYTEST" = 1 ] && REAL_USERBASE=$("$REAL_PY" -m site --user-base 2>/dev/null || true)
if [ "$HAVE_PYTEST" != 1 ]; then
  echo "SKIP all cells: python3 with pytest not available"
  echo; echo "0 passed, 0 failed"; exit 0
fi
echo "INFO $(git --version), $("$REAL_PY" -m pytest --version 2>&1 | tail -n 1), $("$REAL_PY" --version 2>&1)"

HOST_HAS_CGROUP=0
CONTROLLERS="/sys/fs/cgroup/user.slice/user-${UID}.slice/user@${UID}.service/cgroup.controllers"
[ -r "$CONTROLLERS" ] && grep -qw memory "$CONTROLLERS" 2>/dev/null && HOST_HAS_CGROUP=1

TMP=$(mktemp -d /tmp/probe-test-gate-outcomes.XXXXXX)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
HOOK_STDOUT=""
HOOK_EXIT=0
GIT_ID=(-c user.email=probe@example.invalid -c user.name=probe -c commit.gpgsign=false)

ok()  { echo "OK   $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; FAIL=$((FAIL+1)); }

# new_repo OUTVAR NAME — a git repo with foo.py, tests/test_foo.py and
# tests/test_bar.py (both import foo; both pass), a root conftest putting the
# repo on sys.path, gitignored tmp/ and the gate's log dir. Committed.
new_repo() {
  local p="$TMP/$2"
  mkdir -p "$p/tests" "$p/.claude/hooks/logs" "$p/.venv/bin" || { echo "FAIL fixture setup: mkdir $p"; exit 1; }
  git -C "$p" init -q . || { echo "FAIL fixture setup: git init $p"; exit 1; }
  printf 'tmp/\n.claude/\n.venv/\n.pytest_cache/\n__pycache__/\n' > "$p/.gitignore"
  printf 'def f():\n    return 1\n' > "$p/foo.py"
  printf 'import sys, pathlib\nsys.path.insert(0, str(pathlib.Path(__file__).parent))\n' > "$p/conftest.py"
  printf 'from foo import f\ndef test_foo():\n    assert f() >= 1\n' > "$p/tests/test_foo.py"
  printf 'from foo import f\ndef test_bar():\n    assert f() == 1\n' > "$p/tests/test_bar.py"
  printf '#!/usr/bin/env bash\nexport PYTHONUSERBASE=%q\nexec %q "$@"\n' "$REAL_USERBASE" "$REAL_PY" > "$p/.venv/bin/python"
  chmod +x "$p/.venv/bin/python"
  git -C "$p" add -A && git "${GIT_ID[@]}" -C "$p" commit -qm base || { echo "FAIL fixture setup: commit $p"; exit 1; }
  printf -v "$1" '%s' "$p"
}

# run_gate PROJ SID [PATH…] — the flag holds each PATH NUL-prefixed (the
# producer's format); no PATH → an EMPTY flag (the legacy producer's touch).
run_gate() {
  local proj="$1" sid="$2"; shift 2
  local flag="$TMP/claude-source-dirty-$sid.flag" x
  : > "$flag"
  for x in "$@"; do printf '\0%s' "$x" >> "$flag"; done
  rm -f "$TMP"/claude-stop-*.count
  : > "$proj/.claude/hooks/logs/test-gate.log"
  HOOK_EXIT=0
  HOOK_STDOUT=$(env "HOME=$TMP" "TMPDIR=$TMP" "CLAUDE_PROJECT_DIR=$proj" ${GATE_ENV[@]+"${GATE_ENV[@]}"} \
    bash "${GATE_UNDER:-$HOOK}" <<< "{\"session_id\":\"$sid\",\"stop_hook_active\":false,\"cwd\":\"$proj\"}" 2>"$TMP/stderr") || HOOK_EXIT=$?
}
GATE_ENV=()
GATE_UNDER=""   # a gate copy for one call (the cells after [13])

log_of() { cat "$1/.claude/hooks/logs/test-gate.log" 2>/dev/null; }
runs_of() { grep -F 'Running:' "$1/.claude/hooks/logs/test-gate.log" 2>/dev/null; }
assert_ran_pytest() {
  if grep -qF -- '-m pytest' < <(runs_of "$1"); then ok "$2"
  else bad "$2 (log shows no pytest run)"; fi
}
assert_blocks_on() {
  if [ "$HOOK_EXIT" = 0 ] && jq -e --arg n "$1" '.decision == "block" and (.reason | contains($n))' <<< "$HOOK_STDOUT" >/dev/null 2>&1; then ok "$2"
  else bad "$2 (no block naming '$1'; exit $HOOK_EXIT; stdout: $(head -c 400 <<< "$HOOK_STDOUT" | tr '\n' ' '))"; fi
}
assert_silent_allow() {
  if [ "$HOOK_EXIT" = 0 ] && [ -z "$HOOK_STDOUT" ]; then ok "$1"
  else bad "$1 (exit $HOOK_EXIT; stdout: $(head -c 400 <<< "$HOOK_STDOUT" | tr '\n' ' '))"; fi
}
# assert_notice NEEDLE LABEL — exactly one stdout line, a systemMessage object
# containing NEEDLE (and no decision:block).
assert_notice() {
  if [ "$HOOK_EXIT" = 0 ] && [ "$(grep -c . <<< "$HOOK_STDOUT")" = 1 ] && \
     jq -e --arg n "$1" '(.decision == null) and (.systemMessage | contains($n))' <<< "$HOOK_STDOUT" >/dev/null 2>&1; then ok "$2"
  else bad "$2 (want one notice holding '$1'; exit $HOOK_EXIT; stdout: $(head -c 500 <<< "$HOOK_STDOUT" | tr '\n' ' '))"; fi
}
# prime PROJ — one clean gate run leaves a .pytest_cache (pytest writes no
# lastfailed file on a clean run) — the state the old --last-failed branch read
# as "nothing to run".
prime() {
  run_gate "$1" prime-$$
  [ -d "$1/.pytest_cache" ] || { echo "FAIL fixture setup: priming run left no .pytest_cache in $1"; exit 1; }
}

# ----------------------------------------------------------------------------
# [1] clean cache + a new failing test, written-path flag → blocks.
# ----------------------------------------------------------------------------
new_repo P r1
prime "$P"
printf 'def test_r1_new():\n    assert 0\n' > "$P/tests/test_r1.py"
run_gate "$P" r1 "$P/tests/test_r1.py"
assert_ran_pytest "$P" "[1] the gate ran pytest"
assert_blocks_on "test_r1_new" "[1] clean cache + new failing test (written path) → blocks"
if grep -qF -- '--last-failed' < <(runs_of "$P"); then bad "[1] a run used --last-failed"
else ok "[1] no run used --last-failed"; fi

# ----------------------------------------------------------------------------
# [2] same, legacy empty flag → the sweep blocks.
# ----------------------------------------------------------------------------
new_repo P r2
prime "$P"
printf 'def test_r2_new():\n    assert 0\n' > "$P/tests/test_r2.py"
run_gate "$P" r2
assert_blocks_on "test_r2_new" "[2] clean cache + new failing test (legacy empty flag) → blocks"
if grep -qF -- '--failed-first' < <(runs_of "$P"); then ok "[2] the sweep carried --failed-first (cache present)"
else bad "[2] the sweep lacked --failed-first: $(runs_of "$P")"; fi

# ----------------------------------------------------------------------------
# [3] name mapping misses the regression; the sweep catches it.
# ----------------------------------------------------------------------------
new_repo P r3
prime "$P"
# A size-changing edit: a same-size edit in the same second can leave a stale
# .pyc, and the "regression" would never load.
printf 'def f():\n    return 20\n' > "$P/foo.py"
run_gate "$P" r3 "$P/foo.py"
if grep -qF 'Selected tests passed' < <(log_of "$P"); then ok "[3] the selection (test_foo.py) ran and passed"
else bad "[3] the selection did not run and pass: $(log_of "$P" | grep -F Selected)"; fi
if grep -qF 'tests/test_foo.py' < <(runs_of "$P" | head -n 1); then ok "[3] the selection passed tests/test_foo.py"
else bad "[3] first run did not select tests/test_foo.py: $(runs_of "$P" | head -n 1)"; fi
assert_blocks_on "test_bar" "[3] the sweep blocks on test_bar, which no file name pointed at"

# ----------------------------------------------------------------------------
# [4] a failing selected test blocks at once: one run.
# ----------------------------------------------------------------------------
new_repo P r4
prime "$P"
printf 'def f():\n    return -30\n' > "$P/foo.py"
run_gate "$P" r4 "$P/foo.py"
assert_blocks_on "test_foo" "[4] the selected test fails → blocks"
if [ "$(runs_of "$P" | grep -c .)" = 1 ]; then ok "[4] blocked after the selection, no sweep"
else bad "[4] expected one run, got: $(runs_of "$P" | grep -c .)"; fi

# ----------------------------------------------------------------------------
# [5] a written failing test under gitignored tmp/ → not selected, no block.
# ----------------------------------------------------------------------------
new_repo P r5
prime "$P"
mkdir -p "$P/tmp"
printf 'def test_scratch():\n    assert 0\n' > "$P/tmp/test_scratch.py"
run_gate "$P" r5 "$P/tmp/test_scratch.py"
if grep -qF 'tmp/test_scratch.py' < <(runs_of "$P"); then bad "[5] the ignored test was passed as a path"
else ok "[5] the ignored test was not selected"; fi
assert_silent_allow "[5] an ignored failing scratch test does not block"

# ----------------------------------------------------------------------------
# [6] stale lastfailed (file gone) + a tracked test deleted on disk → no exit 4.
# ----------------------------------------------------------------------------
new_repo P r6
prime "$P"
mkdir -p "$P/.pytest_cache/v/cache"
printf '{"tests/test_gone.py::test_gone": true, "tests/test_bar.py::test_renamed": true}\n' \
  > "$P/.pytest_cache/v/cache/lastfailed"
rm "$P/tests/test_foo.py"                    # tracked, deleted on disk, not staged
run_gate "$P" r6 "$P/tests/test_foo.py" "$P/foo.py"
if grep -qF -e 'test_gone' -e 'tests/test_foo.py' < <(runs_of "$P"); then bad "[6] a missing file was passed as a path: $(runs_of "$P")"
else ok "[6] missing files were not passed as paths"; fi
assert_silent_allow "[6] stale entries and a deleted test do not false-block"

# ----------------------------------------------------------------------------
# [7] sweep:false — sampled stop announces itself; [7b] unmapped → still sweeps.
# ----------------------------------------------------------------------------
new_repo P r7
printf '{"sweep": false}\n' > "$P/.claude/test-gate.json"
printf 'def helper():\n    return 0\n' > "$P/helpers.py"
printf 'def test_r7_elsewhere():\n    assert 0\n' > "$P/tests/test_elsewhere.py"
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r7
run_gate "$P" r7 "$P/foo.py" "$P/helpers.py"
assert_notice "only the 1 test path(s) picked for this turn's edits ran (passed): tests/test_foo.py" "[7] sampled stop: the notice says what ran"
if jq -e '.systemMessage | contains("no test was picked for helpers.py")' <<< "$HOOK_STDOUT" >/dev/null 2>&1; then ok "[7] the notice names the unmapped write"
else bad "[7] the notice does not name helpers.py"; fi
if [ "$(runs_of "$P" | grep -c .)" = 1 ]; then ok "[7] one run (the selection only)"
else bad "[7] expected one run, got $(runs_of "$P" | grep -c .)"; fi
run_gate "$P" r7b "$P/helpers.py"
assert_blocks_on "test_r7_elsewhere" "[7b] sweep:false, writes map to nothing → the sweep runs and blocks"

# ----------------------------------------------------------------------------
# [8] all-skipped suite → notice.
# ----------------------------------------------------------------------------
new_repo P r8
printf 'import pytest\npytestmark = pytest.mark.skip(reason="r8")\ndef test_foo():\n    pass\n' > "$P/tests/test_foo.py"
printf 'import pytest\npytestmark = pytest.mark.skip(reason="r8")\ndef test_bar():\n    pass\n' > "$P/tests/test_bar.py"
run_gate "$P" r8
assert_notice "no test in the suite ran (2 skipped, 0 deselected)" "[8] an all-skipped run allows with a notice"

# ----------------------------------------------------------------------------
# [9] a non-.py write in a pytest repo is named as not covered.
# ----------------------------------------------------------------------------
new_repo P r9
run_gate "$P" r9 "$P/web/app.js"
assert_notice "this runner does not cover web/app.js" "[9] the .js write is named as not covered"

# ----------------------------------------------------------------------------
# [10] a written root conftest.py → selection skipped, sweep runs.
# ----------------------------------------------------------------------------
new_repo P r10
run_gate "$P" r10 "$P/conftest.py"
if grep -qF 'skip=1' < <(log_of "$P"); then ok "[10] the selection was skipped"
else bad "[10] the selection was not skipped: $(log_of "$P" | grep -F Selection)"; fi
if [ "$(runs_of "$P" | grep -c .)" = 1 ] && grep -qF 'Tests passed' < <(log_of "$P"); then ok "[10] one run: the sweep, passing"
else bad "[10] expected the sweep alone: $(runs_of "$P")"; fi
assert_silent_allow "[10] the written root conftest is covered: no unrun-write notice"

# ----------------------------------------------------------------------------
# [11] directory target: candidates only inside it; writes may be outside it.
# ----------------------------------------------------------------------------
new_repo P r11
mkdir -p "$P/other"
printf 'def test_foo():\n    assert 0\n' > "$P/other/test_foo.py"
printf '{"target": "tests"}\n' > "$P/.claude/test-gate.json"
# A root config: the target resolves to rootdir . + arg tests (no config → cwd tests/).
printf '[pytest]\n' > "$P/pytest.ini"
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r11
run_gate "$P" r11 "$P/foo.py"
_r11_first=$(runs_of "$P" | head -n 1)
if grep -qF 'tests/test_foo.py' <<< "$_r11_first" && ! grep -qF 'other/test_foo.py' <<< "$_r11_first"; then
  ok "[11] the write outside the target mapped to the test inside it only"
else bad "[11] selection: $_r11_first"; fi
assert_silent_allow "[11] the target's sweep passes (other/ is outside it)"

# ----------------------------------------------------------------------------
# [12] [13] budget kills (need a delegated cgroup).
# ----------------------------------------------------------------------------
if [ "$HOST_HAS_CGROUP" = 1 ]; then
  new_repo P r12
  printf 'import time\ndef test_a_fail():\n    assert 0\ndef test_b_sleep():\n    time.sleep(60)\n' > "$P/tests/test_slow.py"
  GATE_ENV=("DHX_TEST_GATE_RUNTIME=4")
  run_gate "$P" r12
  GATE_ENV=()
  assert_blocks_on "tests/test_slow.py::test_a_fail" "[12] failure recorded, then the budget kill → blocks naming it"
  if grep -qF 'Failure recorded before the budget stopped the run' < <(log_of "$P"); then ok "[12] the log records the kill"
  else bad "[12] the log does not record the kill: $(log_of "$P" | tail -n 2)"; fi
  [ -z "$(cat "$TMP/stderr")" ] && ok "[12] stderr empty" || bad "[12] stderr: $(head -c 200 "$TMP/stderr")"

  # [13] primary P + linked worktree W; the turn wrote in both, cwd in P → P is
  # verified, W is the sibling note; P's suite sleeps past the budget.
  new_repo P r13
  printf 'import time\ndef test_sleep():\n    time.sleep(60)\n' > "$P/tests/test_slow.py"
  git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r13
  W="$TMP/r13-wt"
  git -C "$P" worktree add -q "$W" 2>/dev/null || { echo "FAIL fixture setup: worktree $W"; exit 1; }
  GATE_ENV=("DHX_TEST_GATE_RUNTIME=4")
  run_gate "$P" r13 "$W/foo.py" "$P/helpers.py"   # helpers.py maps to no test: the sweep alone
  GATE_ENV=()
  assert_notice "stopped at its resource budget" "[13] budget kill, nothing failing → one notice object"
  if jq -e '.systemMessage | contains("this turn also wrote to: '"$W"'") and contains("Allowing stop")' <<< "$HOOK_STDOUT" >/dev/null 2>&1; then
    ok "[13] the sibling-checkout note folds into the same object"
  else bad "[13] the sibling note is not in the object: $HOOK_STDOUT"; fi
  if jq -e '.systemMessage | contains("test-gate ran only in '"$P"'") and (contains("verified '"$P"' only") | not)' <<< "$HOOK_STDOUT" >/dev/null 2>&1; then
    ok "[13] after an incomplete run the sibling note says 'ran only in', not 'verified'"
  else bad "[13] sibling wording: $HOOK_STDOUT"; fi
else
  echo "SKIP [12] [13] budget kills (no delegated memory controller)"
fi

# ----------------------------------------------------------------------------
# Gate copies for the cells below: the same gate with one dependency removed.
# gate_copy OUTVAR NAME OMIT… — dhx-test-gate.sh, dhx-cgroup-cap.sh and the
# pytest plugins beside it, minus each OMIT (a path relative to the copy).
# ----------------------------------------------------------------------------
HOOK_DIR=$(cd "$(dirname "$(readlink -f "$HOOK")")" && pwd)
gate_copy() {
  local out="$1" d="$TMP/gate-$2" x; shift 2
  mkdir -p "$d/lib/pytest-plugin" || { echo "FAIL fixture setup: mkdir $d"; exit 1; }
  cp "$HOOK" "$d/dhx-test-gate.sh" && cp "$HOOK_DIR/dhx-cgroup-cap.sh" "$d/" && \
    cp "$HOOK_DIR"/lib/pytest-plugin/*.py "$d/lib/pytest-plugin/" || { echo "FAIL fixture setup: copy gate to $d"; exit 1; }
  for x in "$@"; do rm -f "$d/$x"; done
  printf -v "$out" '%s' "$d/dhx-test-gate.sh"
}
G_NOOBS=""; gate_copy G_NOOBS noobs lib/pytest-plugin/dhx_test_gate_observer.py
G_NOCAP=""; gate_copy G_NOCAP nocap dhx-cgroup-cap.sh
HAVE_GNU_TIMEOUT=0
[[ "$(timeout --version 2>/dev/null)" == *"GNU coreutils"* ]] && HAVE_GNU_TIMEOUT=1

# ----------------------------------------------------------------------------
# [14] the observer is off (plugin missing): an exit 0 is not a silent pass.
# ----------------------------------------------------------------------------
new_repo P r14
GATE_UNDER="$G_NOOBS"
run_gate "$P" r14
GATE_UNDER=""
assert_notice "the gate's run record was off because its run-record plugin is missing" "[14] observer off → exit 0 allows with the unverified notice"
if grep -qF -- 'dhx_test_gate_observer' < <(runs_of "$P"); then bad "[14] the run still loaded the observer: $(runs_of "$P")"
else ok "[14] the run did not load the missing observer"; fi

# ----------------------------------------------------------------------------
# [15] one deadline for both runs, enforced by GNU timeout when there is no
# cgroup cap; a float budget (jq prints 6.0) is floored, not skipped.
# ----------------------------------------------------------------------------
# The budget is scaled by the load factor (2026-11-08, docs/decisions.md row of that date): the
# selection must finish with at least 2 s of it left, or the gate rightly takes its "too little of
# the budget was left" branch and no sweep runs to be killed. A fixed 6 s did not survive pytest's
# start-up at load1 ~60 (4 reds in the worker's 202 retained attempts, all this arm). test_bar's
# 30 s stays above the largest scaled budget (6 x 4 = 24 s), so the sweep is still the one killed.
if [ "$HAVE_GNU_TIMEOUT" = 1 ]; then
  new_repo P r15
  _S15=$(probe_scaled 6)
  printf '{"runtime_max_sec": %s.0}\n' "$_S15" > "$P/.claude/test-gate.json"
  printf 'import time\nfrom foo import f\ndef test_foo():\n    time.sleep(2)\n    assert f() >= 1\n' > "$P/tests/test_foo.py"
  printf 'import time\ndef test_bar():\n    time.sleep(30)\n' > "$P/tests/test_bar.py"
  git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r15
  _t=$SECONDS
  GATE_UNDER="$G_NOCAP"
  run_gate "$P" r15 "$P/foo.py"
  GATE_UNDER=""
  _el=$((SECONDS - _t))
  assert_notice "passed, then the full test run of the suite was stopped at its resource budget (exit 124;" "[15] the sweep is killed by timeout with the selection's leftover budget"
  _left=$(runs_of "$P" | tail -n 1 | sed -nE 's/.*timeout -k 5 ([0-9]+) .*/\1/p')
  if [ "$(runs_of "$P" | grep -c "timeout -k 5 $_S15 ")" = 1 ] && [ -n "$_left" ] && [ "$_left" -ge 1 ] && [ "$_left" -lt "$_S15" ]; then ok "[15] selection capped at ${_S15}s, sweep at what was left (${_left}s)"
  else bad "[15] runs: $(runs_of "$P")"; fi
  _B15=$(probe_scaled 15)
  if [ "$_el" -le "$_B15" ]; then ok "[15] the stop took ${_el}s (<= ${_B15}s), bounded by the one ${_S15}s budget"
  else bad "[15] the stop took ${_el}s > ${_B15}s (the sweep ran past the shared deadline)"; fi
else
  echo "SKIP [15] no GNU timeout"
fi

# [15b] a budget that is not a number of seconds falls back; one over the hook's
# timeout is clamped.
new_repo P r15b
printf '{"runtime_max_sec": "2m"}\n' > "$P/.claude/test-gate.json"
run_gate "$P" r15b
if grep -qF "Runtime budget '2m' is not a number of seconds → using 60s" < <(log_of "$P"); then ok "[15b] \"2m\" falls back to 60s"
else bad "[15b] no fallback logged: $(log_of "$P" | grep -F 'Runtime budget')"; fi
assert_silent_allow "[15b] the passing suite still runs and allows"
printf '{"runtime_max_sec": 900}\n' > "$P/.claude/test-gate.json"
run_gate "$P" r15c
if grep -qF 'Runtime budget 900s exceeds 270s' < <(log_of "$P"); then ok "[15c] 900s is clamped under the hook timeout"
else bad "[15c] no clamp logged: $(log_of "$P" | grep -F 'Runtime budget')"; fi

# ----------------------------------------------------------------------------
# [16] a selection that ran nothing and left too little budget: the notice must
# not say it passed.
# ----------------------------------------------------------------------------
if [ "$HAVE_GNU_TIMEOUT" = 1 ]; then
  new_repo P r16
  printf '{"runtime_max_sec": 3}\n' > "$P/.claude/test-gate.json"
  printf 'import time, pytest\ndef test_foo():\n    time.sleep(2.2)\n    pytest.skip("r16")\n' > "$P/tests/test_foo.py"
  git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r16
  GATE_UNDER="$G_NOCAP"
  run_gate "$P" r16 "$P/foo.py"
  GATE_UNDER=""
  # $SECONDS is whole seconds, so reaching "under 2s left" without the 3s cap
  # killing the selection leaves ~0.5s of margin; a loaded host can lose it.
  if grep -qF 'Selected tests used the budget' < <(log_of "$P"); then
    assert_notice "the tests picked for this turn's edits ran no test, and too little of the 3s budget was left" "[16] the low-budget notice says the selection ran nothing"
  else
    echo "SKIP [16] inconclusive: the low-budget branch was not reached on this run ($(log_of "$P" | grep -F 'Selected tests' | tail -n 1))"
  fi
else
  echo "SKIP [16] no GNU timeout"
fi

# ----------------------------------------------------------------------------
# [17] a failure the record saw blocks even when pytest exits 0.
# ----------------------------------------------------------------------------
new_repo P r17
printf 'import sys, pathlib\nsys.path.insert(0, str(pathlib.Path(__file__).parent))\ndef pytest_sessionfinish(session, exitstatus):\n    session.exitstatus = 0\n' > "$P/conftest.py"
printf 'def test_r17_fails():\n    assert 0\n' > "$P/tests/test_r17.py"
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r17
run_gate "$P" r17
assert_blocks_on "tests/test_r17.py::test_r17_fails" "[17] exit status rewritten to 0, failure recorded → blocks"
if jq -e '.reason | contains("pytest exited 0, but the gate'"'"'s run record shows failures")' <<< "$HOOK_STDOUT" >/dev/null 2>&1; then ok "[17] the block says why"
else bad "[17] the block does not explain the exit 0: $(head -c 300 <<< "$HOOK_STDOUT")"; fi

# ----------------------------------------------------------------------------
# [18] a test that starts pytest WITH the gate's plugin: its intended failure
# lands in the shared record; two sessions → notice, never a block. (Shape of
# statforge's pytester tests, with the plugin forced into the inner session.)
# ----------------------------------------------------------------------------
if "$REAL_PY" -c 'import pytest; pytest.Pytester' >/dev/null 2>&1; then   # the fixture is pytest 6.2+
new_repo P r18
cat > "$P/tests/test_nested.py" <<'PYEOF'
pytest_plugins = ["pytester"]
def test_inner_failure_is_expected(pytester):
    pytester.makepyfile("def test_inner():\n    assert 0\n")
    r = pytester.runpytest_subprocess("-p", "dhx_test_gate_observer")
    r.assert_outcomes(failed=1)
PYEOF
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r18
run_gate "$P" r18
assert_notice "the gate's run record holds 2 pytest sessions" "[18] nested session with the plugin → ambiguous notice, not a block"

# [18b] the same nesting WITHOUT the plugin forced in (statforge's real shape):
# the record holds one session and the stop is silent.
new_repo P r18b
cat > "$P/tests/test_nested.py" <<'PYEOF'
pytest_plugins = ["pytester"]
def test_inner_failure_is_expected(pytester):
    pytester.makepyfile("def test_inner():\n    assert 0\n")
    r = pytester.runpytest_subprocess()
    r.assert_outcomes(failed=1)
PYEOF
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r18b
run_gate "$P" r18b
assert_silent_allow "[18b] nested session without the plugin → silent pass"
else
  echo "SKIP [18] [18b] no pytester fixture (pytest < 6.2)"
fi

# ----------------------------------------------------------------------------
# [19] pytest.exit(returncode=0) after the first of three tests: not a pass.
# ----------------------------------------------------------------------------
new_repo P r19
printf 'import pytest\ndef test_a():\n    pass\ndef test_b():\n    pytest.exit("r19", returncode=0)\ndef test_c():\n    assert 0\n' > "$P/tests/test_r19.py"
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r19
run_gate "$P" r19
assert_notice "tests it collected in the suite finished, so the run stopped early" "[19] exit 0 with tests left unfinished → incomplete notice"

# [19b] pytest.exit(returncode=0) in a fixture's TEARDOWN: the call phase ran and
# passed, the session ends at exit 0, but the test never finished — not a pass
# (2026-10-14 close review, round 2). Control: the same fixture tearing down → silent.
new_repo P r19b
printf 'import pytest\n@pytest.fixture\ndef fx():\n    yield\n    pytest.exit("r19b", returncode=0)\ndef test_a(fx):\n    pass\n' > "$P/tests/test_r19b.py"
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r19b
run_gate "$P" r19b
assert_notice "tests it collected in the suite finished, so the run stopped early" "[19b] exit 0 in a fixture teardown → incomplete notice"
printf 'import pytest\n@pytest.fixture\ndef fx():\n    yield\ndef test_a(fx):\n    pass\n' > "$P/tests/test_r19b.py"
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r19b-control
run_gate "$P" r19c
assert_silent_allow "[19b] control: the teardown finishes → silent"

# [19c] the same nodeid run twice (a file named twice in addopts); the SECOND
# run's teardown calls pytest.exit(returncode=0). The first run's `done` must not
# stand in for the second's (2026-10-14 close review, round 3). Control: both finish.
new_repo P r19c
printf '[pytest]\naddopts = tests/test_r19c.py tests/test_r19c.py\n' > "$P/pytest.ini"
printf 'import pytest\nN = [0]\n@pytest.fixture\ndef fx():\n    yield\n    N[0] += 1\n    if N[0] == 2:\n        pytest.exit("r19c", returncode=0)\ndef test_a(fx):\n    pass\n' > "$P/tests/test_r19c.py"
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r19c
run_gate "$P" r19c
assert_notice "tests it collected in the suite finished, so the run stopped early" "[19c] a repeated nodeid whose second teardown exits 0 → incomplete notice"
printf 'import pytest\n@pytest.fixture\ndef fx():\n    yield\ndef test_a(fx):\n    pass\n' > "$P/tests/test_r19c.py"
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r19c-control
run_gate "$P" r19d
assert_silent_allow "[19c] control: a repeated nodeid that finishes both times → silent"

# [19d] an extra call report (what pytest-subtests emits per subtest, via the same
# item.ihook.pytest_runtest_logreport call) inflates `ran`; the next test exits 0 in
# fixture SETUP, before its setup report, so it never begins. ran + skip met
# collected and every begin had a done — read as a pass (2026-10-14 close review,
# round 4). Every collected test must reach its teardown. Control: test_b runs.
new_repo P r19d
printf 'import pytest\nfrom _pytest.reports import TestReport\n@pytest.fixture\ndef bye():\n    pytest.exit("r19d", returncode=0)\ndef test_a(request):\n    n = request.node\n    n.ihook.pytest_runtest_logreport(report=TestReport(n.nodeid, n.location, {}, "passed", None, "call", []))\ndef test_b(bye):\n    pass\n' > "$P/tests/test_r19d.py"
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r19d
run_gate "$P" r19d
assert_notice "tests it collected in the suite finished, so the run stopped early" "[19d] an extra call report masks a test that never began → incomplete notice"
printf 'import pytest\nfrom _pytest.reports import TestReport\ndef test_a(request):\n    n = request.node\n    n.ihook.pytest_runtest_logreport(report=TestReport(n.nodeid, n.location, {}, "passed", None, "call", []))\ndef test_b():\n    pass\n' > "$P/tests/test_r19d.py"
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r19d-control
run_gate "$P" r19e
assert_silent_allow "[19d] control: extra call report, every test finishes → silent"
if "$REAL_PY" -c 'import pytest_subtests' >/dev/null 2>&1; then
  new_repo P r19f
  printf 'import pytest, unittest\nclass T(unittest.TestCase):\n    def test_a(self):\n        with self.subTest(i=1):\n            pass\n@pytest.fixture\ndef bye():\n    pytest.exit("r19f", returncode=0)\ndef test_b(bye):\n    pass\n' > "$P/tests/test_r19f.py"
  git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r19f
  run_gate "$P" r19f
  assert_notice "tests it collected in the suite finished, so the run stopped early" "[19d] real pytest-subtests: the same shape → incomplete notice"
else
  echo "SKIP [19d] real pytest-subtests not installed (the synthetic cell above covers the record shape)"
fi

# [19e] a conftest wrapper adds a test to session.items AFTER pytest_collection_finish's
# implementations ran (the observer's snapshot point until round 5); that test exits 0
# in fixture setup, before its setup report. The items are now snapshotted when the
# run loop starts (2026-10-14 close review, round 5). Control: the late test passes → silent.
new_repo P r19e
printf 'import pytest\n_held = []\ndef pytest_collection_modifyitems(items):\n    for it in list(items):\n        if it.name == "test_late":\n            items.remove(it)\n            _held.append(it)\n@pytest.hookimpl(hookwrapper=True)\ndef pytest_collection_finish(session):\n    yield\n    session.items.extend(_held)\n' > "$P/tests/conftest.py"
printf 'import pytest\n@pytest.fixture\ndef bye():\n    pytest.exit("r19e", returncode=0)\ndef test_first():\n    pass\ndef test_late(bye):\n    pass\n' > "$P/tests/test_r19e.py"
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r19e
run_gate "$P" r19e
assert_notice "tests it collected in the suite finished, so the run stopped early" "[19e] a test added after collection_finish that never began → incomplete notice"
printf 'def test_first():\n    pass\ndef test_late():\n    pass\n' > "$P/tests/test_r19e.py"
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r19e-control
run_gate "$P" r19f
assert_silent_allow "[19e] control: the late-added test runs and passes → silent"

# ----------------------------------------------------------------------------
# [20] a written failing test the scope never collects (testpaths = tests; a
# root conftest write skips the selection) is named, not passed silently.
# ----------------------------------------------------------------------------
new_repo P r20
printf '[pytest]\ntestpaths = tests\n' > "$P/pytest.ini"
mkdir -p "$P/tools"
printf 'def test_x():\n    assert 0\n' > "$P/tools/test_x.py"
git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r20
printf '# touched\n' >> "$P/conftest.py"
run_gate "$P" r20 "$P/tools/test_x.py" "$P/conftest.py"
assert_notice "no test ran from tools/test_x.py, which this turn wrote" "[20] the uncollected written test is named"
run_gate "$P" r20b "$P/tests/test_foo.py"
assert_silent_allow "[20b] a written test that ran is not named"

# ----------------------------------------------------------------------------
# [21] a gate killed mid-verification leaves no Guard 2 counter and keeps the
# source flag: the next stop still runs the tests (SIGTERM runs the EXIT trap
# with VERIFYING=1; SIGKILL runs nothing).
# ----------------------------------------------------------------------------
for _sig in TERM KILL; do
  new_repo P "r21$_sig"
  printf 'import time\ndef test_slow():\n    time.sleep(6)\n' > "$P/tests/test_slow.py"
  git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r21
  _sid="r21$_sig"
  _flag="$TMP/claude-source-dirty-$_sid.flag"
  printf '\0%s' "$P/foo.py" > "$_flag"
  rm -f "$TMP/claude-stop-$_sid.count"
  : > "$P/.claude/hooks/logs/test-gate.log"
  # setsid: the gate leads its own process group, so the runner it leaves behind
  # (the signal goes to the gate alone) is killed by group below, not left
  # writing into $TMP while the EXIT trap removes it.
  setsid env "HOME=$TMP" "TMPDIR=$TMP" "CLAUDE_PROJECT_DIR=$P" bash "$HOOK" \
    <<< "{\"session_id\":\"$_sid\",\"stop_hook_active\":false,\"cwd\":\"$P\"}" >/dev/null 2>&1 &
  _gp=$!
  # Signal right after the selection passes: the gate is between its two runs
  # or early in the sweep. A first cut consumed the flag whenever no runner was
  # live, so a SIGTERM in that gap lost it (caught by this cell, 2026-10-14).
  for _i in $(seq 1 40); do
    grep -qF 'Selected tests passed' "$P/.claude/hooks/logs/test-gate.log" 2>/dev/null && break
    sleep 0.1
  done
  kill "-$_sig" "$_gp" 2>/dev/null; wait "$_gp" 2>/dev/null
  if [ ! -e "$TMP/claude-stop-$_sid.count" ]; then ok "[21] SIG$_sig mid-run leaves no Guard 2 counter"
  else bad "[21] SIG$_sig mid-run left counter $(cat "$TMP/claude-stop-$_sid.count")"; fi
  if [ -s "$_flag" ]; then ok "[21] SIG$_sig mid-run keeps the source flag"
  else bad "[21] SIG$_sig mid-run consumed the source flag"; fi
  kill -KILL -- "-$_gp" 2>/dev/null; sleep 0.3
done

# ----------------------------------------------------------------------------
# [22] pytest-xdist: workers load the gate's plugin too (it rides argv), and
# each would add a session to the record — the observer is inert in a worker,
# so a parallel passing suite stays silent and its failure still blocks.
# (statforge runs `-n 4 --dist loadfile`.)
# ----------------------------------------------------------------------------
if "$REAL_PY" -c 'import xdist' >/dev/null 2>&1; then
  new_repo P r22
  printf '[pytest]\naddopts = -n 2\n' > "$P/pytest.ini"
  git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r22
  run_gate "$P" r22
  assert_silent_allow "[22] xdist -n 2, passing → silent (one session in the record)"
  printf 'def test_r22_fails():\n    assert 0\n' > "$P/tests/test_r22.py"
  run_gate "$P" r22b "$P/tests/test_r22.py"
  assert_blocks_on "test_r22_fails" "[22b] xdist -n 2, a failing test → blocks"
  # [22c] under xdist the controller collects nothing itself, so its record has no
  # `item` lines and completion falls back to counting. The rounds-2-4 mechanism
  # (pytest.exit(returncode=0) where a test never finishes) cannot reach exit 0
  # here: xdist turns a worker's pytest.exit into an INTERNALERROR, exit 3, which
  # blocks (measured 2026-10-14, xdist 3.8.0). This pins that: two passing tests
  # beside one that exits 0 in fixture setup are not a silent pass.
  new_repo P r22c
  printf '[pytest]\naddopts = -n 2\n' > "$P/pytest.ini"
  printf 'import pytest\n@pytest.fixture\ndef bye():\n    pytest.exit("r22c", returncode=0)\ndef test_x():\n    pass\ndef test_y():\n    pass\ndef test_z(bye):\n    pass\n' > "$P/tests/test_r22c.py"
  git -C "$P" add -A && git "${GIT_ID[@]}" -C "$P" commit -qm r22c
  run_gate "$P" r22c
  if [ -n "$HOOK_STDOUT" ]; then ok "[22c] xdist -n 2, a test that exits 0 in setup beside passing ones → not a silent pass"
  else bad "[22c] xdist -n 2, a test that exits 0 in setup → silent allow"; fi
else
  echo "SKIP [22] pytest-xdist not installed"
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
