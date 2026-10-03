#!/usr/bin/env bash
# probe-test-gate-cgroup.sh
#
# Regression probe for dhx/dhx-test-gate.sh. Covers:
#   - cgroup wrap (Q1) — MemoryMax + MemorySwapMax=0 → OOM kill (137 or 143 per
#     HP-045; the gate treats them identically); RuntimeMaxSec → exit 143
#   - fail-open exit codes (Q3) — 137 / 143 / 124
#   - per-project config (Q4) — .claude/test-gate.json target/memory_max/runtime_max_sec
#   - opt-out cascade — env / sentinel / JSON disabled
#   - graceful host fallback — no systemd-run / no active user-systemd → bare invocation
#   - HP-028 SIGPIPE regression — here-string preserves "no tests ran" detection on >64 KiB output
#   - dual-guard — primary (stop_hook_active) + secondary (counter ≥ 2)
#   - dropped dead `pytest -x` full-suite fallback
#   - block channel (2026-10-03) — a failing suite blocks via stdout JSON
#     {decision:"block"} at exit 0, never stderr + exit 2: CC 2.1.288 downgrades
#     a Stop exit 2 whose stderr says "No such file"/"can't open" to non-blocking
#     ("Hook script appears to be missing"). [4b] ENOENT text, [4c] a single line
#     past jq's 128 KiB argument limit, [4d] serialization failure → exit-2 fallback
#   - self-location (2026-10-03) — [21] a RELATIVE invocation from another cwd still
#     loads the cap lib and runs the suite in a dhx-cap-*.scope (it ran uncapped)
#
# Backs:
#   - docs/decisions.md — 2026-05-03 cgroup-bound test-gate row
#   - reports/2026-05-03-test-gate-collection-cost.md (design memo)
#   - docs/hook-patterns.md — HP-001, HP-002, HP-009, HP-020, HP-028
#
# Run: bash tests/probes/probe-test-gate-cgroup.sh
#
# SAFE_FOR_LIVE: no   (uses systemd-run --user --scope to enforce real cgroup
#                       limits on real subprocesses; isolated via per-scenario
#                       mktemp + HOME / TMPDIR / CLAUDE_PROJECT_DIR overrides
#                       so the probe does NOT touch live ~/.cache/dhx,
#                       ~/.claude, or any user-level systemd state.)
# RUNTIME: ~25s

set -u

HOOK="/home/dhx/repos/hooks/dhx/dhx-test-gate.sh"
TMP=$(mktemp -d /tmp/probe-test-gate-cgroup.XXXXXX)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
HOOK_OUT=""
HOOK_STDOUT=""
HOOK_STDERR=""
HOOK_EXIT=0

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------

# setup_project NAME — creates a fresh project layout under $TMP/$NAME and
# echoes its absolute path. Always includes pyproject.toml so the runner
# cascade settles on pytest unless overridden.
setup_project() {
  local name="$1"
  local proj="$TMP/$name"
  mkdir -p "$proj/.claude/hooks/logs" "$proj/.venv/bin" "$proj/.pytest_cache"
  cat > "$proj/pyproject.toml" <<'EOF'
[tool.pytest.ini_options]
testpaths = ["tests"]
EOF
  echo "$proj"
}

# stub_pytest PROJ EXIT_CODE OUTPUT_BODY — installs $PROJ/.venv/bin/python as
# a bash stub that responds to `python -m pytest …` invocations:
#   --version          → echoes "pytest <stub>" and exits 0 (cascade probe)
#   --last-failed …    → echoes OUTPUT_BODY and exits EXIT_CODE
#   anything else      → echoes OUTPUT_BODY and exits EXIT_CODE
# Records the full argv to $PROJ/.runner-argv.log on every call so probes
# can assert what the gate actually invoked.
stub_pytest() {
  local proj="$1" exit_code="$2"
  local body="${3:-}"
  cat > "$proj/.venv/bin/python" <<EOF
#!/usr/bin/env bash
printf '%q ' "\$0" "\$@" >> "$proj/.runner-argv.log"
printf '\n' >> "$proj/.runner-argv.log"
case "\$*" in
  *"--version"*)
    echo "pytest 0.0.0 (probe stub)"
    exit 0
    ;;
esac
cat <<'BODY'
$body
BODY
exit $exit_code
EOF
  chmod +x "$proj/.venv/bin/python"
}

# Run the hook with sandboxed env. Captures HOOK_OUT and HOOK_EXIT globals.
# Args: PROJ SESSION_ID STOP_HOOK_ACTIVE [extra env KEY=VAL ...]
run_hook() {
  local proj="$1" sid="$2" stop_active="${3:-false}"
  local extra_env=()
  if [ "$#" -gt 3 ]; then
    shift 3
    extra_env=("$@")
  fi
  local stdin_json
  stdin_json="{\"session_id\":\"$sid\",\"stop_hook_active\":$stop_active}"
  HOOK_EXIT=0
  # stdout and stderr are captured apart: the block channel is stdout JSON, and
  # an assertion reading a merged stream cannot tell which channel carried it.
  HOOK_STDOUT=$(env \
    "HOME=$TMP" \
    "TMPDIR=$TMP" \
    "CLAUDE_PROJECT_DIR=$proj" \
    "${extra_env[@]}" \
    bash "$HOOK" <<< "$stdin_json" 2>"$TMP/.hook-stderr") || HOOK_EXIT=$?
  HOOK_STDERR=$(cat "$TMP/.hook-stderr" 2>/dev/null)
  HOOK_OUT="$HOOK_STDOUT"$'\n'"$HOOK_STDERR"
}

# assert_block_json LABEL [NEEDLE] — the hook blocked through the JSON channel:
# exit 0, stdout one object with decision=="block", a reason carrying the
# header (and NEEDLE when given), and nothing on stderr.
assert_block_json() {
  local label="$1" needle="${2-}" ok=1 why=""
  [ "$HOOK_EXIT" -eq 0 ] || { ok=0; why="exit $HOOK_EXIT"; }
  if ! jq -e '.decision == "block"' <<< "$HOOK_STDOUT" >/dev/null 2>&1; then
    ok=0; why="${why:+$why; }stdout not a decision:block object"
  elif ! jq -e '.reason | startswith("Test suite failed. Fix these failures before completing:")' \
         <<< "$HOOK_STDOUT" >/dev/null 2>&1; then
    ok=0; why="${why:+$why; }reason lacks the header"
  elif [ -n "$needle" ] && ! jq -e --arg n "$needle" '.reason | contains($n)' \
         <<< "$HOOK_STDOUT" >/dev/null 2>&1; then
    ok=0; why="${why:+$why; }reason lacks '$needle'"
  fi
  [ -z "$HOOK_STDERR" ] || { ok=0; why="${why:+$why; }stderr not empty"; }
  if [ "$ok" = 1 ]; then echo "OK   $label"; PASS=$((PASS + 1))
  else echo "FAIL $label ($why)"; echo "     stdout: $(head -c 200 <<< "$HOOK_STDOUT")"; FAIL=$((FAIL + 1)); fi
}

set_source_flag() {
  local sid="$1"
  touch "$TMP/claude-source-dirty-${sid}.flag"
}

clear_state() {
  rm -f "$TMP"/claude-source-dirty-*.flag
  rm -f "$TMP"/claude-stop-*.count
}

read_log() {
  local proj="$1"
  cat "$proj/.claude/hooks/logs/test-gate.log" 2>/dev/null || true
}

# Build a PATH bin dir that mirrors the host's binaries except systemd-run.
# Used by scenario 11 to assert the "no systemd-run" graceful fallback.
build_path_without_systemd_run() {
  local bin="$TMP/no-systemd-run-bin"
  [ -d "$bin" ] && { echo "$bin"; return; }
  mkdir -p "$bin"
  local tool resolved
  for tool in jq python3 bash sh dash cat ls grep sed awk tail head env mkdir touch rm cp mv date dirname basename which command type tr cut tee printf systemctl flock; do
    resolved=$(command -v "$tool" 2>/dev/null) || continue
    ln -sf "$resolved" "$bin/$tool"
  done
  # Deliberately not linking systemd-run.
  echo "$bin"
}

# Build a stub-systemctl bin that returns non-zero for `--user is-active …`.
# Used by scenario 12 — real systemd-run remains on PATH; the AND-chain
# breaks on the systemctl conjunct instead.
build_path_with_inactive_user_systemd() {
  local bin="$TMP/inactive-systemd-bin"
  [ -d "$bin" ] && { echo "$bin"; return; }
  mkdir -p "$bin"
  cat > "$bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "stubbed systemctl: user systemd inactive (probe scenario 12)" >&2
exit 3
EOF
  chmod +x "$bin/systemctl"
  echo "$bin"
}

assert_exit() {
  local expected="$1" label="$2"
  if [ "$HOOK_EXIT" -eq "$expected" ]; then
    echo "OK   $label (exit $HOOK_EXIT)"
    PASS=$((PASS + 1))
  else
    echo "FAIL $label (expected exit $expected, got $HOOK_EXIT)"
    echo "     output: $(printf '%s' "$HOOK_OUT" | tail -n 5)"
    FAIL=$((FAIL + 1))
  fi
}

assert_log_contains() {
  local proj="$1" pattern="$2" label="$3"
  if grep -qF -- "$pattern" "$proj/.claude/hooks/logs/test-gate.log" 2>/dev/null; then
    echo "OK   $label"
    PASS=$((PASS + 1))
  else
    echo "FAIL $label (pattern '$pattern' not in test-gate.log)"
    FAIL=$((FAIL + 1))
  fi
}

assert_log_not_contains() {
  local proj="$1" pattern="$2" label="$3"
  if grep -qF -- "$pattern" "$proj/.claude/hooks/logs/test-gate.log" 2>/dev/null; then
    echo "FAIL $label (unexpected pattern '$pattern' present)"
    FAIL=$((FAIL + 1))
  else
    echo "OK   $label"
    PASS=$((PASS + 1))
  fi
}

assert_argv_contains() {
  local proj="$1" pattern="$2" label="$3"
  if grep -qF -- "$pattern" "$proj/.runner-argv.log" 2>/dev/null; then
    echo "OK   $label"
    PASS=$((PASS + 1))
  else
    echo "FAIL $label (argv log missing pattern '$pattern')"
    [ -f "$proj/.runner-argv.log" ] && echo "     argv: $(cat "$proj/.runner-argv.log")"
    FAIL=$((FAIL + 1))
  fi
}

assert_no_argv_log() {
  local proj="$1" label="$2"
  if [ -f "$proj/.runner-argv.log" ]; then
    echo "FAIL $label (runner argv log present — runner was invoked)"
    echo "     argv: $(cat "$proj/.runner-argv.log")"
    FAIL=$((FAIL + 1))
  else
    echo "OK   $label"
    PASS=$((PASS + 1))
  fi
}

# Skip cgroup-dependent scenarios if host preconditions are missing.
#
# D-10 (Phase 14): align HOST_HAS_CGROUP to the canonical capability surface
# (`cgroup.controllers` for the literal token `memory`) per
# systemd/docs/CGROUP_DELEGATION.md. Replaces the prior 2-check shape
# (systemd-run on PATH + user-manager active-target); both signals are
# subsumed by the canonical read (memory controller delegated => systemd-run
# will succeed on the user-manager bus). Both probes (cgroup +
# host-preconditions) now share the canonical surface, eliminating the
# cross-probe drift gemini flagged at MEDIUM.
HOST_HAS_CGROUP=0
CONTROLLERS="/sys/fs/cgroup/user.slice/user-${UID}.slice/user@${UID}.service/cgroup.controllers"
if [ -r "$CONTROLLERS" ] && grep -qw memory "$CONTROLLERS" 2>/dev/null; then
  HOST_HAS_CGROUP=1
else
  # D-02 (Phase 14): make the silent-skip operator-visible. Emit diagnostic
  # + pointer to the canonical fail-fast probe. Does NOT change exit semantics
  # — cgroup scenarios still soft-skip via HOST_HAS_CGROUP guards downstream;
  # this is breadcrumb-only.
  echo "INFO host-precondition gap (cgroup scenarios will soft-skip):" >&2
  echo "     - memory controller not delegated to user manager (path: $CONTROLLERS)" >&2
  echo "     → see tests/probes/probe-test-gate-host-preconditions.sh for canonical capability probe" >&2
fi

# ----------------------------------------------------------------------------
# Scenario 1 — Cold-cache pytest project (no .pytest_cache/) → bounded full
# suite, runner exits 0, hook exits 0.
# ----------------------------------------------------------------------------
clear_state
PROJ=$(setup_project s1)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
rm -rf "$PROJ/.pytest_cache"
stub_pytest "$PROJ" 0 ""
set_source_flag "s1"
run_hook "$PROJ" "s1"
assert_exit 0 "[1] cold-cache pytest → bounded full suite, exit 0"
# Falls through to non-pytest branch (since no cache) — runner is still pytest,
# so argv should contain `pytest` but NOT `--last-failed`.
assert_argv_contains "$PROJ" " -m pytest " "[1] runner argv invokes pytest"
if grep -qF -- "--last-failed" "$PROJ/.runner-argv.log" 2>/dev/null; then
  echo "FAIL [1] cold-cache should not use --last-failed"
  FAIL=$((FAIL + 1))
else
  echo "OK   [1] cold-cache skipped --last-failed branch"
  PASS=$((PASS + 1))
fi
assert_log_contains "$PROJ" "Tests passed" "[1] log records pass"

# ----------------------------------------------------------------------------
# Scenario 2 — pytest exit 5 (no tests collected) → fail open.
# ----------------------------------------------------------------------------
clear_state
PROJ=$(setup_project s2)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
stub_pytest "$PROJ" 5 ""
set_source_flag "s2"
run_hook "$PROJ" "s2"
assert_exit 0 "[2] pytest exit 5 (no tests) → fail open"
assert_log_contains "$PROJ" "No tests collected (pytest exit 5)" "[2] log records exit-5 path"

# ----------------------------------------------------------------------------
# Scenario 3 — --last-failed clean (suite was clean) → "no tests ran" detected,
# allow stop.
# ----------------------------------------------------------------------------
clear_state
PROJ=$(setup_project s3)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
stub_pytest "$PROJ" 0 "============== no tests ran in 0.01s =============="
set_source_flag "s3"
run_hook "$PROJ" "s3"
assert_exit 0 "[3] --last-failed clean (no tests ran) → exit 0"
assert_log_contains "$PROJ" "No previously-failed tests" "[3] log records 'no tests ran' branch"
assert_argv_contains "$PROJ" "--last-failed" "[3] runner argv carries --last-failed"

# ----------------------------------------------------------------------------
# Scenario 4 — --last-failed failing → block via stdout JSON at exit 0, the
# reason carrying the runner's tail. 4b-4d pin the channel's failure modes.
# ----------------------------------------------------------------------------
clear_state
PROJ=$(setup_project s4)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
stub_pytest "$PROJ" 1 "FAILED tests/test_x.py::test_foo - AssertionError"
set_source_flag "s4"
run_hook "$PROJ" "s4"
assert_block_json "[4] --last-failed failing → JSON decision:block, exit 0, stderr empty" \
  "FAILED tests/test_x.py::test_foo - AssertionError"
assert_log_contains "$PROJ" "Last-failed tests still failing (exit 1)" "[4] log records block branch"

# [4b] The barca shape: the failure text carries both phrases CC 2.1.288 reads as
# "script missing". On the exit-2 channel this block was silently dropped.
clear_state
PROJ=$(setup_project s4b)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
stub_pytest "$PROJ" 1 "E   FileNotFoundError: [Errno 2] No such file or directory: '/x/10-BRANCHES.md'
sh: 1: can't open /x/y"
set_source_flag "s4b"
run_hook "$PROJ" "s4b"
assert_block_json "[4b] ENOENT / can't-open failure text → still a JSON block (stdout non-empty)" \
  "No such file or directory"

# [4c] One output line past jq's 128 KiB per-argument limit (MAX_ARG_STRLEN):
# a `--arg` reason would fail and, without errexit, fall through to exit 0 with
# no block. Streamed + byte-bounded, the block survives and stays small.
clear_state
PROJ=$(setup_project s4c)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
stub_pytest "$PROJ" 1 "$(head -c 200000 /dev/zero | tr '\0' 'x')"
set_source_flag "s4c"
run_hook "$PROJ" "s4c"
assert_block_json "[4c] a 200,000-char single line → JSON block survives"
_rlen=$(jq -r '.reason | length' <<< "$HOOK_STDOUT" 2>/dev/null || echo 0)
if [ "$_rlen" -gt 0 ] && [ "$_rlen" -le 16200 ]; then
  echo "OK   [4c] reason is byte-bounded (${_rlen} chars ≤ 16200)"; PASS=$((PASS + 1))
else
  echo "FAIL [4c] reason length ${_rlen} outside (0, 16200]"; FAIL=$((FAIL + 1))
fi

# [4d] Serialization failure (a jq that refuses the -Rsc call) → the old stderr +
# exit-2 channel, never a silent allow.
clear_state
PROJ=$(setup_project s4d)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
stub_pytest "$PROJ" 1 "FAILED tests/test_x.py::test_bar"
mkdir -p "$TMP/jq-refuses-bin"
_realjq=$(command -v jq)
cat > "$TMP/jq-refuses-bin/jq" <<EOF
#!/usr/bin/env bash
case " \$* " in *" -Rsc "*) exit 5 ;; esac
exec "$_realjq" "\$@"
EOF
chmod +x "$TMP/jq-refuses-bin/jq"
set_source_flag "s4d"
run_hook "$PROJ" "s4d" false "PATH=$TMP/jq-refuses-bin:$PATH"
assert_exit 2 "[4d] block serialization fails → exit-2 fallback (block not lost)"
if grep -qF -- "Test suite failed" <<< "$HOOK_STDERR"; then
  echo "OK   [4d] fallback carries the header on stderr"; PASS=$((PASS + 1))
else
  echo "FAIL [4d] fallback stderr lacks the header"; FAIL=$((FAIL + 1))
fi
assert_log_contains "$PROJ" "block JSON serialization failed" "[4d] log records the fallback"

# ----------------------------------------------------------------------------
# Scenario 5 — Collection blow-up → cgroup MemoryMax + MemorySwapMax=0 → OOM
# kill → fail open with budget log line.
# The probe does NOT pin the kill status: HP-045 records 137 in every controlled
# cell but 143 in the field, and the gate's `137|143|124` cascade treats them
# identically — so the observable asserted here is the FAIL-OPEN, not the code.
# Faults a 256 MB allocation under DHX_TEST_GATE_MEM=64M; SwapMax=0 is what
# makes this deterministic on hosts with swap (verified in design memo).
# ----------------------------------------------------------------------------
if [ "$HOST_HAS_CGROUP" -eq 1 ]; then
  clear_state
  PROJ=$(setup_project s5)
  [[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
  cat > "$PROJ/.venv/bin/python" <<EOF
#!/usr/bin/env bash
printf '%q ' "\$0" "\$@" >> "$PROJ/.runner-argv.log"
printf '\n' >> "$PROJ/.runner-argv.log"
case "\$*" in
  *"--version"*) echo "pytest 0.0.0 (probe stub)"; exit 0 ;;
esac
exec /usr/bin/python3 -c '
data = bytearray(256 * 1024 * 1024)
for i in range(0, len(data), 4096):
    data[i] = 1
'
EOF
  chmod +x "$PROJ/.venv/bin/python"
  set_source_flag "s5"
  run_hook "$PROJ" "s5" false "DHX_TEST_GATE_MEM=64M"
  # Fail-open path: cgroup OOM kill (137 or 143 — see HP-045).
  assert_exit 0 "[5] cgroup OOM kill → fail open"
  assert_log_contains "$PROJ" "exceeded resource budget" "[5] log records resource-budget fail-open"
  assert_log_contains "$PROJ" "mem=64M" "[5] log cites the active memory cap"
else
  echo "SKIP [5] cgroup OOM (host lacks systemd-run + active user-systemd)"
fi

# ----------------------------------------------------------------------------
# Scenario 6 — Runtime cap → RuntimeMaxSec → SIGTERM/exit 143 → fail open.
# Stub sleeps for 30 s with DHX_TEST_GATE_RUNTIME=2 so the systemd-native
# runtime ceiling fires deterministically inside the probe budget.
# ----------------------------------------------------------------------------
if [ "$HOST_HAS_CGROUP" -eq 1 ]; then
  clear_state
  PROJ=$(setup_project s6)
  [[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
  cat > "$PROJ/.venv/bin/python" <<EOF
#!/usr/bin/env bash
printf '%q ' "\$0" "\$@" >> "$PROJ/.runner-argv.log"
printf '\n' >> "$PROJ/.runner-argv.log"
case "\$*" in
  *"--version"*) echo "pytest 0.0.0 (probe stub)"; exit 0 ;;
esac
exec /usr/bin/python3 -c 'import time; time.sleep(30)'
EOF
  chmod +x "$PROJ/.venv/bin/python"
  set_source_flag "s6"
  run_hook "$PROJ" "s6" false "DHX_TEST_GATE_RUNTIME=2"
  assert_exit 0 "[6] RuntimeMaxSec (exit 143) → fail open"
  assert_log_contains "$PROJ" "exceeded resource budget" "[6] log records resource-budget fail-open"
  assert_log_contains "$PROJ" "runtime=2s" "[6] log cites the active runtime cap"
else
  echo "SKIP [6] RuntimeMaxSec (host lacks systemd-run + active user-systemd)"
fi

# ----------------------------------------------------------------------------
# Scenario 7 — .claude/skip-test-gate sentinel → exit 0, runner not invoked.
# ----------------------------------------------------------------------------
clear_state
PROJ=$(setup_project s7)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
stub_pytest "$PROJ" 0 ""
touch "$PROJ/.claude/skip-test-gate"
set_source_flag "s7"
run_hook "$PROJ" "s7"
assert_exit 0 "[7] sentinel .claude/skip-test-gate → exit 0"
assert_no_argv_log "$PROJ" "[7] sentinel skipped runner invocation"
assert_log_contains "$PROJ" "skip-test-gate sentinel present" "[7] log records sentinel branch"

# ----------------------------------------------------------------------------
# Scenario 8 — .claude/test-gate.json {"enabled": false} → exit 0, runner not
# invoked.
# ----------------------------------------------------------------------------
clear_state
PROJ=$(setup_project s8)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
stub_pytest "$PROJ" 0 ""
echo '{"enabled": false}' > "$PROJ/.claude/test-gate.json"
set_source_flag "s8"
run_hook "$PROJ" "s8"
assert_exit 0 "[8] test-gate.json enabled=false → exit 0"
assert_no_argv_log "$PROJ" "[8] enabled=false skipped runner invocation"
assert_log_contains "$PROJ" ".enabled=false" "[8] log records enabled=false branch"

# ----------------------------------------------------------------------------
# Scenario 9 — .claude/test-gate.json target → runner argv last positional is
# the configured target. Sub-assertion: spaces in target survive the array
# refactor (no eval).
# ----------------------------------------------------------------------------
clear_state
PROJ=$(setup_project s9)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
stub_pytest "$PROJ" 0 "no tests ran"
echo '{"target": "tests/test unit"}' > "$PROJ/.claude/test-gate.json"
set_source_flag "s9"
run_hook "$PROJ" "s9"
assert_exit 0 "[9] test-gate.json target → exit 0"
# The stub records argv via printf %q; a quoted space-bearing token confirms
# the target travelled as one argv element rather than getting word-split.
if grep -qE "tests/test\\\\? unit|'tests/test unit'" "$PROJ/.runner-argv.log" 2>/dev/null; then
  echo "OK   [9] target with space arrives as single argv element"
  PASS=$((PASS + 1))
else
  echo "FAIL [9] target with space did not survive the array refactor"
  echo "     argv: $(cat "$PROJ/.runner-argv.log" 2>/dev/null)"
  FAIL=$((FAIL + 1))
fi

# ----------------------------------------------------------------------------
# Scenario 10 — DHX_SKIP_TEST_GATE=1 env → exit 0, runner not invoked.
# ----------------------------------------------------------------------------
clear_state
PROJ=$(setup_project s10)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
stub_pytest "$PROJ" 0 ""
set_source_flag "s10"
run_hook "$PROJ" "s10" false "DHX_SKIP_TEST_GATE=1"
assert_exit 0 "[10] DHX_SKIP_TEST_GATE=1 → exit 0"
assert_no_argv_log "$PROJ" "[10] env opt-out skipped runner invocation"
assert_log_contains "$PROJ" "DHX_SKIP_TEST_GATE=1" "[10] log records env opt-out branch"

# ----------------------------------------------------------------------------
# Scenario 11 — Host without systemd-run on PATH → CGROUP_PREFIX=() → bare
# invocation. Use a controlled bin dir that mirrors host tools but omits
# systemd-run; assert the gate's `Running:` log line does NOT start with
# `systemd-run`.
# ----------------------------------------------------------------------------
clear_state
PROJ=$(setup_project s11)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
stub_pytest "$PROJ" 0 "no tests ran"
set_source_flag "s11"
SHIM_PATH=$(build_path_without_systemd_run)
[[ -n "$SHIM_PATH" && -d "$SHIM_PATH" ]] || { echo "FAIL fixture setup: build_path_without_systemd_run did not create a directory for SHIM_PATH"; exit 1; }
run_hook "$PROJ" "s11" false "PATH=$SHIM_PATH"
assert_exit 0 "[11] no systemd-run on PATH → exit 0"
# Runner argv recorded by the stub starts with the python path (no cgroup
# prefix in the actual runner invocation). The gate's log line shows the
# full composed argv — assert the bare shape there.
LOG_LINE=$(grep "Running:" "$PROJ/.claude/hooks/logs/test-gate.log" | tail -n 1)
if grep -qE "Running: systemd-run" <<< "$LOG_LINE"; then
  echo "FAIL [11] cgroup prefix incorrectly applied without systemd-run on PATH"
  echo "     log: $LOG_LINE"
  FAIL=$((FAIL + 1))
else
  echo "OK   [11] gate composed bare argv (no systemd-run prefix)"
  PASS=$((PASS + 1))
fi

# ----------------------------------------------------------------------------
# Scenario 12 — Host with systemd-run but no active user-systemd → bare
# invocation. Stubs systemctl to exit non-zero on the `--user is-active`
# probe; real systemd-run stays on PATH. Verifies the AND-chain breaks on
# the second conjunct without needing to actually stop user@.service.
# ----------------------------------------------------------------------------
clear_state
PROJ=$(setup_project s12)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
stub_pytest "$PROJ" 0 "no tests ran"
set_source_flag "s12"
INACTIVE_BIN=$(build_path_with_inactive_user_systemd)
[[ -n "$INACTIVE_BIN" && -d "$INACTIVE_BIN" ]] || { echo "FAIL fixture setup: build_path_with_inactive_user_systemd did not create a directory for INACTIVE_BIN"; exit 1; }
run_hook "$PROJ" "s12" false "PATH=$INACTIVE_BIN:$PATH"
assert_exit 0 "[12] inactive user-systemd → exit 0"
LOG_LINE=$(grep "Running:" "$PROJ/.claude/hooks/logs/test-gate.log" | tail -n 1)
if grep -qE "Running: systemd-run" <<< "$LOG_LINE"; then
  echo "FAIL [12] cgroup prefix applied even with inactive user-systemd"
  echo "     log: $LOG_LINE"
  FAIL=$((FAIL + 1))
else
  echo "OK   [12] gate composed bare argv (systemctl AND-conjunct broke)"
  PASS=$((PASS + 1))
fi

# ----------------------------------------------------------------------------
# Scenario 13 — HP-028 SIGPIPE regression: stub emits >64 KiB of LF_OUTPUT
# ending with "no tests ran". The here-string `<<<` form preserves detection
# of the marker even when the variable exceeds the pipe buffer. Asserts the
# gate logged the "no tests ran" branch (not a false-block).
# ----------------------------------------------------------------------------
clear_state
PROJ=$(setup_project s13)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
# Build a body >64 KiB followed by the marker on the last line.
LONG_BODY=$(python3 -c '
n = 70 * 1024  # ~70 KiB of filler
import string
print(("a" * 80 + "\n") * (n // 81), end="")
print("============== no tests ran in 0.01s ==============")
')
stub_pytest "$PROJ" 0 "$LONG_BODY"
set_source_flag "s13"
run_hook "$PROJ" "s13"
assert_exit 0 "[13] >64 KiB LF_OUTPUT + 'no tests ran' (HP-028 here-string regression)"
assert_log_contains "$PROJ" "No previously-failed tests" "[13] here-string detected marker past pipe-buffer threshold"

# ----------------------------------------------------------------------------
# Scenario 14 — Dual-guard:
#   14a. stop_hook_active=true → primary guard, exit 0, runner not invoked.
#   14b. counter ≥ 2 (file-based fallback) → secondary guard, exit 0, runner
#        not invoked on the re-fire.
# ----------------------------------------------------------------------------
clear_state
PROJ=$(setup_project s14a)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
stub_pytest "$PROJ" 0 ""
set_source_flag "s14a"
run_hook "$PROJ" "s14a" true   # stop_hook_active=true
assert_exit 0 "[14a] stop_hook_active=true → primary guard exit 0"
assert_no_argv_log "$PROJ" "[14a] primary guard skipped runner invocation"
assert_log_contains "$PROJ" "stop_hook_active=true" "[14a] log records primary-guard branch"

clear_state
PROJ=$(setup_project s14b)
[[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
stub_pytest "$PROJ" 1 "FAILED"
set_source_flag "s14b"
# First fire: counter increments to 1, source flag triggers runner, runner
# exits 1 → block. Re-set source flag because the gate consumes it.
run_hook "$PROJ" "s14b" false
jq -e '.decision == "block"' <<< "$HOOK_STDOUT" >/dev/null 2>&1 \
  || { echo "FAIL [14b] precondition: first fire should block (JSON decision:block)"; FAIL=$((FAIL + 1)); }
# Counter is now at 1. Second fire: counter becomes 2 → secondary guard fires.
set_source_flag "s14b"
rm -f "$PROJ/.runner-argv.log"   # Clear so we can assert no further invocation.
run_hook "$PROJ" "s14b" false
assert_exit 0 "[14b] counter ≥ 2 → secondary guard exit 0"
assert_no_argv_log "$PROJ" "[14b] secondary guard skipped runner invocation"
assert_log_contains "$PROJ" "Counter=2 ≥ 2" "[14b] log records secondary-guard branch"

# ----------------------------------------------------------------------------
# Scenarios 15-20 — DHX-7c memory-budget ceiling on the REPO-CONTROLLED config,
# and the regression that the first cut of DHX-7c introduced.
#
# Before DHX-7c the gate read `.memory_max` with no grammar and no ceiling, so a
# repo could write {"memory_max":"999G"} and raise the machine-safety cap outright.
# [19] is the regression lock: the first cut guarded the shared factory with the
# INTERCEPTOR's narrow numeric grammar, which silently became the gate's grammar —
# `infinity` and `50%` (valid systemd, always passed through here) started emitting
# ZERO tokens, and per HP-051 `mapfile` swallows that refusal, leaving an empty
# prefix that runs the suite UNCAPPED. A cap regression disguised as a cap fix.
# ----------------------------------------------------------------------------
if [ "$HOST_HAS_CGROUP" -eq 1 ]; then
  # Fast no-op runner — these scenarios assert budget RESOLUTION, not OOM behavior.
  _mk_fast_runner() {  # $1=proj
    cat > "$1/.venv/bin/python" <<'EOF'
#!/usr/bin/env bash
case "$*" in *"--version"*) echo "pytest 0.0.0 (probe stub)"; exit 0 ;; esac
exit 0
EOF
    chmod +x "$1/.venv/bin/python"
  }

  clear_state; PROJ=$(setup_project s15)
  [[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
  _mk_fast_runner "$PROJ"
  printf '%s' '{"memory_max":"999G"}' > "$PROJ/.claude/test-gate.json"
  set_source_flag "s15"; run_hook "$PROJ" "s15" false
  assert_log_contains "$PROJ" "exceeds ceiling → clamped to 12G" \
    "[15] repo config over ceiling → clamped (a repo may lower, never raise)"

  clear_state; PROJ=$(setup_project s16)
  [[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
  _mk_fast_runner "$PROJ"
  printf '%s' '{"memory_max":"99999999999G"}' > "$PROJ/.claude/test-gate.json"
  set_source_flag "s16"; run_hook "$PROJ" "s16" false
  assert_log_contains "$PROJ" "exceeds ceiling → clamped to 12G" \
    "[16] signed-64 overflow value → clamped, not honored"

  clear_state; PROJ=$(setup_project s17)
  [[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
  _mk_fast_runner "$PROJ"
  printf '%s' '{"memory_max":"bogus"}' > "$PROJ/.claude/test-gate.json"
  set_source_flag "s17"; run_hook "$PROJ" "s17" false
  assert_log_contains "$PROJ" "malformed" \
    "[17] malformed repo config → fallback, never uncapped"

  # In-range must be untouched. DHX-7b exists because a legitimate 8G was ignored
  # and OOM-killed three real pytest runs; a fix that rejects a good value repeats
  # that incident with the sign flipped. 8G was statforge's shipped value through
  # 2026-08-14 (now 12G); it stays a below-ceiling in-range check.
  clear_state; PROJ=$(setup_project s18)
  [[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
  _mk_fast_runner "$PROJ"
  printf '%s' '{"memory_max":"8G"}' > "$PROJ/.claude/test-gate.json"
  set_source_flag "s18"; run_hook "$PROJ" "s18" false
  assert_log_not_contains "$PROJ" "clamped" \
    "[18] in-range 8G (statforge's pre-12G value) NOT clamped"

  # REGRESSION LOCK — and it asserts a POSITIVE observable on purpose. `infinity` is
  # a valid systemd MemoryMax the gate has always passed through. It must still
  # produce a prefix, not be refused into an empty array (HP-051) that silently runs
  # the suite uncapped.
  #
  # The observable is the runner's OWN cgroup, not a log line. An earlier draft of
  # this scenario asserted the ABSENCE of the new "emitted no prefix" warning — which
  # passed against the broken commit too, because that log line did not exist there.
  # An absence assertion has no teeth against code that predates the message. A
  # wrapped runner reports `…/app.slice/dhx-cap-testgate-<repo>-<pid>-<rand>.scope`;
  # an unwrapped one reports the gate's own cgroup (`/init.scope` on this host). That
  # distinction is exactly the regression, so that is what gets asserted.
  #
  # RE-ANCHORED on the `dhx-cap-` prefix 2026-09-02, deliberately STRICTER than the
  # `run-*.scope` shape it replaces. Every scope the factory builds is now named, so
  # an anonymous `run-r<hex>.scope` here means the runner reached a cap WITHOUT going
  # through dhx-cgroup-cap.sh — a factory bypass. Accepting both shapes would have
  # kept the empty-prefix guard while admitting exactly that.
  clear_state; PROJ=$(setup_project s19)
  [[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
  cat > "$PROJ/.venv/bin/python" <<EOF
#!/usr/bin/env bash
case "\$*" in *"--version"*) echo "pytest 0.0.0 (probe stub)"; exit 0 ;; esac
awk -F: '{print \$3}' /proc/self/cgroup | tail -1 > "$PROJ/.runner-cgroup.txt"
exit 0
EOF
  chmod +x "$PROJ/.venv/bin/python"
  set_source_flag "s19"; run_hook "$PROJ" "s19" false "DHX_TEST_GATE_MEM=infinity"
  if grep -qE 'dhx-cap-[A-Za-z0-9_-]+\.scope' "$PROJ/.runner-cgroup.txt" 2>/dev/null; then
    echo "OK   [19] trusted env 'infinity' → runner RAN INSIDE a cgroup scope (not uncapped)"
    PASS=$((PASS + 1))
  else
    echo "FAIL [19] trusted env 'infinity' → runner cgroup was '$(cat "$PROJ/.runner-cgroup.txt" 2>/dev/null)' (expected dhx-cap-*.scope; empty prefix = UNCAPPED, anonymous run-r*.scope = factory BYPASSED)"
    FAIL=$((FAIL + 1))
  fi

  # Same observable for a percentage spec — the other systemd form the first cut of
  # DHX-7c silently refused.
  clear_state; PROJ=$(setup_project s19b)
  [[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
  cat > "$PROJ/.venv/bin/python" <<EOF
#!/usr/bin/env bash
case "\$*" in *"--version"*) echo "pytest 0.0.0 (probe stub)"; exit 0 ;; esac
awk -F: '{print \$3}' /proc/self/cgroup | tail -1 > "$PROJ/.runner-cgroup.txt"
exit 0
EOF
  chmod +x "$PROJ/.venv/bin/python"
  set_source_flag "s19b"; run_hook "$PROJ" "s19b" false "DHX_TEST_GATE_MEM=50%"
  if grep -qE 'dhx-cap-[A-Za-z0-9_-]+\.scope' "$PROJ/.runner-cgroup.txt" 2>/dev/null; then
    echo "OK   [19b] trusted env '50%' → runner RAN INSIDE a cgroup scope (not uncapped)"
    PASS=$((PASS + 1))
  else
    echo "FAIL [19b] trusted env '50%' → runner cgroup was '$(cat "$PROJ/.runner-cgroup.txt" 2>/dev/null)' (expected dhx-cap-*.scope; empty prefix = UNCAPPED, anonymous run-r*.scope = factory BYPASSED)"
    FAIL=$((FAIL + 1))
  fi

  # Scenario 19c — DEFINITION-ORDER INVARIANT (2026-09-02, scope naming).
  # `dhx_cgroup_prefix_tokens` calls `dhx_cgroup_unit_label`, and BOTH consumers
  # guard a truncated lib by checking only for `dhx_cgroup_prefix_tokens`. Files
  # truncate from the end, so while the helper is defined FIRST that single guard
  # still covers both. Reversed, a truncation can leave the caller present and the
  # helper gone — emitting a prefix with an empty `--unit=`, which fails at exec on
  # the Stop path. Static, non-mutating: it reads the lib, it does not run it.
  _s19c_lib="$(dirname "$HOOK")/dhx-cgroup-cap.sh"
  _s19c_helper=$(grep -n '^dhx_cgroup_unit_label()' "$_s19c_lib" | head -1 | cut -d: -f1)
  _s19c_caller=$(grep -n '^dhx_cgroup_prefix_tokens()' "$_s19c_lib" | head -1 | cut -d: -f1)
  if [ -n "$_s19c_helper" ] && [ -n "$_s19c_caller" ] && [ "$_s19c_helper" -lt "$_s19c_caller" ]; then
    echo "OK   [19c] dhx_cgroup_unit_label (L$_s19c_helper) defined before dhx_cgroup_prefix_tokens (L$_s19c_caller)"
    PASS=$((PASS + 1))
  else
    echo "FAIL [19c] definition order broken — helper='$_s19c_helper' caller='$_s19c_caller' (helper MUST come first; see the INVARIANT comment in dhx-cgroup-cap.sh)"
    FAIL=$((FAIL + 1))
  fi

  # A config key that is present but NOT a usable string must not be treated as a
  # config-sourced value — jq's `//` substitutes the TRUSTED env into it, so keying
  # presence on has()/non-null clamped a trusted 16G down to 8G.
  clear_state; PROJ=$(setup_project s20)
  [[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
  _mk_fast_runner "$PROJ"
  printf '%s' '{"memory_max":false}' > "$PROJ/.claude/test-gate.json"
  set_source_flag "s20"; run_hook "$PROJ" "s20" false "DHX_TEST_GATE_MEM=16G"
  assert_log_not_contains "$PROJ" "clamped" \
    "[20] non-string memory_max does not clamp the TRUSTED env"
else
  echo "SKIP [15]-[20] DHX-7c budget ceiling (host lacks systemd-run + active user-systemd)"
fi

# ----------------------------------------------------------------------------
# Scenario 21 — self-location. Invoked by a RELATIVE path from a cwd other than
# the project, the gate must still find dhx-cgroup-cap.sh beside its real script.
# Before 2026-10-03 it took dirname AFTER cd'ing into the project, missed the lib,
# and ran the suite uncapped with no log line.
# ----------------------------------------------------------------------------
if [ "$HOST_HAS_CGROUP" -eq 1 ]; then
  clear_state; PROJ=$(setup_project s21)
  [[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
  cat > "$PROJ/.venv/bin/python" <<EOF
#!/usr/bin/env bash
case "\$*" in *"--version"*) echo "pytest 0.0.0 (probe stub)"; exit 0 ;; esac
cat /proc/self/cgroup > "$PROJ/.runner-cgroup"
echo "no tests ran"; exit 0
EOF
  chmod +x "$PROJ/.venv/bin/python"
  set_source_flag "s21"
  _hook_dir=$(dirname "$HOOK"); _hook_base=$(basename "$HOOK")
  HOOK_EXIT=0
  HOOK_STDOUT=$(cd "$(dirname "$_hook_dir")" && env "HOME=$TMP" "TMPDIR=$TMP" "CLAUDE_PROJECT_DIR=$PROJ" \
    bash "$(basename "$_hook_dir")/$_hook_base" <<< '{"session_id":"s21","stop_hook_active":false}' 2>/dev/null) || HOOK_EXIT=$?
  if grep -q 'dhx-cap-' "$PROJ/.runner-cgroup" 2>/dev/null; then
    echo "OK   [21] relative invocation from another cwd → runner in a dhx-cap scope"; PASS=$((PASS + 1))
  else
    echo "FAIL [21] relative invocation ran outside a dhx-cap scope: $(cat "$PROJ/.runner-cgroup" 2>/dev/null | tail -1)"; FAIL=$((FAIL + 1))
  fi
  assert_log_not_contains "$PROJ" "cgroup cap lib not found" "[21] no missing-lib warning on a relative invocation"

  # [21b] a gate copy with NO lib beside it: the uncapped run leaves a breadcrumb.
  clear_state; PROJ=$(setup_project s21b)
  [[ -n "$PROJ" && -d "$PROJ" ]] || { echo "FAIL fixture setup: setup_project did not create a directory for PROJ"; exit 1; }
  stub_pytest "$PROJ" 0 "no tests ran"
  mkdir -p "$TMP/lonely-gate" && cp "$HOOK" "$TMP/lonely-gate/dhx-test-gate.sh"
  set_source_flag "s21b"
  env "HOME=$TMP" "TMPDIR=$TMP" "CLAUDE_PROJECT_DIR=$PROJ" bash "$TMP/lonely-gate/dhx-test-gate.sh" \
    <<< '{"session_id":"s21b","stop_hook_active":false}' >/dev/null 2>&1
  assert_log_contains "$PROJ" "cgroup cap lib not found" "[21b] missing lib → logged UNCAPPED warning"
else
  echo "SKIP [21] self-location (host lacks systemd-run + active user-systemd)"
fi

# ----------------------------------------------------------------------------
echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
