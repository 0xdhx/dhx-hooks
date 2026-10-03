#!/usr/bin/env bash
# probe-test-gate-js-package-manager.sh
#
# Regression probe for dhx/dhx-test-gate.sh JS runner selection: the
# package.json branch runs the project's DECLARED package manager instead of a
# hard-coded `npm test`. Backs the docs/decisions.md 2026-10-03 test-gate row.
#
# Covers:
#   - package.json `packageManager` (pnpm@ / yarn@ / bun@) → `<pm> test`.
#   - no field + exactly one non-npm lockfile (and no package-lock.json) → that pm.
#   - field wins over a disagreeing lockfile.
#   - ambiguous lockfiles (two non-npm, or one plus package-lock.json) → npm + log.
#   - no field, no lockfile → npm (unchanged default).
#   - declared pm NOT on PATH → fail open (exit 0), runner never invoked, and a
#     distinct "could not run tests" systemMessage (never a silent pass, never a
#     fallback to `npm test`, which is the failure being fixed).
#   - node absent → the regex fallback still reads the field.
#   - npm placeholder stub ("no test specified") still skips the JS branch.
#
# INVARIANT: a repo that declares pnpm/yarn/bun is never tested with `npm test`.
#
# Known residual (accepted, not asserted): a declared pm that IS on PATH but
# whose runtime cannot be acquired (offline first-run devEngines download) still
# runs and can false-block once; no option at the 2026-10-03 decision fixed it.
#
# Run: bash tests/probes/probe-test-gate-js-package-manager.sh
#
# SAFE_FOR_LIVE: yes  (stub pm binaries on a controlled PATH record argv; no real
#                      package manager, no network. Isolated via mktemp + HOME /
#                      TMPDIR / CLAUDE_PROJECT_DIR / PATH overrides.)
# RUNTIME: ~3s

set -u

HOOK="/home/dhx/repos/hooks/dhx/dhx-test-gate.sh"
TMP=$(mktemp -d /tmp/probe-test-gate-jspm.XXXXXX)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
HOOK_OUT=""
HOOK_EXIT=0

NODE_REAL=$(command -v node || true)
NODEBIN="$TMP/nodebin"
mkdir -p "$NODEBIN"
[ -n "$NODE_REAL" ] && ln -s "$NODE_REAL" "$NODEBIN/node"

# new_project NAME — project dir with a real-looking test script; echoes path.
new_project() {
  local proj="$TMP/$1"
  mkdir -p "$proj/.claude/hooks/logs" "$proj/bin"
  printf '{\n  "name": "x",\n  "scripts": { "test": "vitest run" }\n}\n' > "$proj/package.json"
  echo "$proj"
}

# stub_pm PROJ NAME... — install recording stubs for the named package managers
# in PROJ/bin. Each records "<name> <args>" to .runner-argv.log and exits 0.
stub_pm() {
  local proj="$1"; shift
  local pm
  for pm in "$@"; do
    printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/.runner-argv.log"\nexit 0\n' "$pm" "$proj" > "$proj/bin/$pm"
    chmod +x "$proj/bin/$pm"
  done
}

# run_hook PROJ SID [with-node|no-node]
run_hook() {
  local proj="$1" sid="$2" node="${3:-with-node}"
  local path="$proj/bin:/usr/bin:/bin"
  [ "$node" = with-node ] && path="$proj/bin:$NODEBIN:/usr/bin:/bin"
  HOOK_EXIT=0
  HOOK_OUT=$(env \
    "HOME=$TMP" "TMPDIR=$TMP" "CLAUDE_PROJECT_DIR=$proj" "PATH=$path" \
    bash "$HOOK" <<< "{\"session_id\":\"$sid\",\"stop_hook_active\":false}" 2>&1) || HOOK_EXIT=$?
}

set_source_flag() { touch "$TMP/claude-source-dirty-$1.flag"; }
clear_state()     { rm -f "$TMP"/claude-source-dirty-*.flag "$TMP"/claude-stop-*.count; }

assert_exit() {
  if [ "$HOOK_EXIT" -eq "$1" ]; then echo "OK   $2 (exit $HOOK_EXIT)"; PASS=$((PASS+1))
  else echo "FAIL $2 (expected exit $1, got $HOOK_EXIT)"; echo "     out: $(tail -n3 <<<"$HOOK_OUT")"; FAIL=$((FAIL+1)); fi
}
assert_ran() {
  local got; got=$(tail -n 1 "$1/.runner-argv.log" 2>/dev/null)
  if [ "$got" = "$2" ]; then echo "OK   $3 (ran '$got')"; PASS=$((PASS+1))
  else echo "FAIL $3 (expected '$2', ran '${got:-<nothing>}')"; FAIL=$((FAIL+1)); fi
}
assert_not_ran() {
  if [ -s "$1/.runner-argv.log" ]; then echo "FAIL $2 (runner invoked: $(cat "$1/.runner-argv.log"))"; FAIL=$((FAIL+1))
  else echo "OK   $2"; PASS=$((PASS+1)); fi
}
assert_log() {
  if grep -qF -- "$2" "$1/.claude/hooks/logs/test-gate.log" 2>/dev/null; then echo "OK   $3"; PASS=$((PASS+1))
  else echo "FAIL $3 (log missing '$2')"; FAIL=$((FAIL+1)); fi
}
assert_out() {
  if grep -qF -- "$1" <<<"$HOOK_OUT"; then echo "OK   $2"; PASS=$((PASS+1))
  else echo "FAIL $2 (output missing '$1'); out: $(tail -n3 <<<"$HOOK_OUT")"; FAIL=$((FAIL+1)); fi
}

# scenario NAME — fresh project + source flag; echoes project path.
scenario() {
  clear_state
  local p
  p=$(new_project "$1")
  [[ -n "$p" && -d "$p" ]] || { echo "FAIL fixture setup: new_project did not create a directory for $1"; exit 1; }
  set_source_flag "$1"; echo "$p"
}

# J1 — packageManager pnpm → pnpm test
P=$(scenario j1)
[[ -n "$P" && -d "$P" ]] || { echo "FAIL fixture setup: scenario j1 did not create a directory"; exit 1; }
stub_pm "$P" npm pnpm
printf '{\n  "packageManager": "pnpm@12.8.1",\n  "scripts": { "test": "vitest run" }\n}\n' > "$P/package.json"
run_hook "$P" j1
assert_exit 0 "[1] pnpm field → exit 0"
assert_ran "$P" "pnpm test" "[1] pnpm field → pnpm test"

# J2 — packageManager yarn with a corepack hash suffix → yarn test
P=$(scenario j2)
[[ -n "$P" && -d "$P" ]] || { echo "FAIL fixture setup: scenario j2 did not create a directory"; exit 1; }
stub_pm "$P" npm yarn
printf '{"packageManager":"yarn@4.5.0+sha512.abc","scripts":{"test":"jest"}}\n' > "$P/package.json"
run_hook "$P" j2
assert_ran "$P" "yarn test" "[2] yarn@x+sha512 field → yarn test"

# J3 — no field, lone pnpm-lock.yaml → pnpm test
P=$(scenario j3)
[[ -n "$P" && -d "$P" ]] || { echo "FAIL fixture setup: scenario j3 did not create a directory"; exit 1; }
stub_pm "$P" npm pnpm; : > "$P/pnpm-lock.yaml"
run_hook "$P" j3
assert_ran "$P" "pnpm test" "[3] lone pnpm lockfile → pnpm test"

# J4 — no field, lone bun.lockb → bun test
P=$(scenario j4)
[[ -n "$P" && -d "$P" ]] || { echo "FAIL fixture setup: scenario j4 did not create a directory"; exit 1; }
stub_pm "$P" npm bun; : > "$P/bun.lockb"
run_hook "$P" j4
assert_ran "$P" "bun test" "[4] lone bun lockfile → bun test"

# J5 — field wins over a disagreeing lockfile
P=$(scenario j5)
[[ -n "$P" && -d "$P" ]] || { echo "FAIL fixture setup: scenario j5 did not create a directory"; exit 1; }
stub_pm "$P" npm pnpm yarn; : > "$P/yarn.lock"
printf '{"packageManager":"pnpm@12.8.1","scripts":{"test":"vitest run"}}\n' > "$P/package.json"
run_hook "$P" j5
assert_ran "$P" "pnpm test" "[5] field beats disagreeing lockfile"

# J6 — two non-npm lockfiles → ambiguous → npm + log
P=$(scenario j6)
[[ -n "$P" && -d "$P" ]] || { echo "FAIL fixture setup: scenario j6 did not create a directory"; exit 1; }
stub_pm "$P" npm pnpm yarn; : > "$P/pnpm-lock.yaml"; : > "$P/yarn.lock"
run_hook "$P" j6
assert_ran "$P" "npm test" "[6] two lockfiles → npm (ambiguous)"
assert_log "$P" "ambiguous" "[6] log records lockfile ambiguity"

# J7 — pnpm lockfile + package-lock.json → ambiguous → npm
P=$(scenario j7)
[[ -n "$P" && -d "$P" ]] || { echo "FAIL fixture setup: scenario j7 did not create a directory"; exit 1; }
stub_pm "$P" npm pnpm; : > "$P/pnpm-lock.yaml"; : > "$P/package-lock.json"
run_hook "$P" j7
assert_ran "$P" "npm test" "[7] pnpm lock + package-lock → npm (ambiguous)"

# J8 — nothing declared → npm (unchanged default)
P=$(scenario j8)
[[ -n "$P" && -d "$P" ]] || { echo "FAIL fixture setup: scenario j8 did not create a directory"; exit 1; }
stub_pm "$P" npm pnpm
run_hook "$P" j8
assert_ran "$P" "npm test" "[8] no field, no lockfile → npm test"

# J9 — declared pnpm NOT on PATH → fail open, no runner, distinct advisory
P=$(scenario j9)
[[ -n "$P" && -d "$P" ]] || { echo "FAIL fixture setup: scenario j9 did not create a directory"; exit 1; }
stub_pm "$P" npm
printf '{"packageManager":"pnpm@12.8.1","scripts":{"test":"vitest run"}}\n' > "$P/package.json"
run_hook "$P" j9
assert_exit 0 "[9] declared pm missing → exit 0 (fail open)"
assert_not_ran "$P" "[9] declared pm missing → no runner invoked (never npm test)"
assert_out "could not run tests" "[9] declared pm missing → 'could not run tests' advisory"
assert_out "systemMessage" "[9] advisory rides systemMessage"

# J10 — node absent → regex fallback still reads the field
P=$(scenario j10)
[[ -n "$P" && -d "$P" ]] || { echo "FAIL fixture setup: scenario j10 did not create a directory"; exit 1; }
stub_pm "$P" npm pnpm
printf '{\n  "packageManager": "pnpm@12.8.1",\n  "scripts": { "test": "vitest run" }\n}\n' > "$P/package.json"
run_hook "$P" j10 no-node
assert_ran "$P" "pnpm test" "[10] no node on PATH → regex fallback → pnpm test"

# J11 — npm placeholder stub still skips the JS branch (2026-04-14 behaviour)
P=$(scenario j11)
[[ -n "$P" && -d "$P" ]] || { echo "FAIL fixture setup: scenario j11 did not create a directory"; exit 1; }
stub_pm "$P" npm pnpm; : > "$P/pnpm-lock.yaml"
printf '{"scripts":{"test":"echo \\"Error: no test specified\\" && exit 1"}}\n' > "$P/package.json"
run_hook "$P" j11
assert_exit 0 "[11] npm placeholder stub → exit 0"
assert_not_ran "$P" "[11] npm placeholder stub → JS runner not invoked"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
