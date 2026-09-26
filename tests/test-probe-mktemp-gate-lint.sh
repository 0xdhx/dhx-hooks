#!/usr/bin/env bash
# test-probe-mktemp-gate-lint.sh — Regression tests for the probe unchecked-mktemp lint
# (`lint_probe_mktemp_gates`) hosted in scripts/verify-hook-patterns.sh (2026-09-25).
#
# A test-* harness, NOT a probe-* (run-probes.sh globs probe-*.{js,sh} only). Every case
# runs in an isolated mktemp throwaway git repo; nothing touches ~/.cache, ~/.claude or the
# real working tree. Same D-12 seam as tests/test-probe-set-flag-lint.sh: it SOURCES the
# gate to import the function (DHX_SKIP_SET_FLAG_LINT_TESTS=1 makes the source return
# before any gate check runs, and keeps the gate's own 7c wiring from re-entering).
#
# Run: bash tests/test-probe-mktemp-gate-lint.sh      Exit: 0 = all pass, 1 = any failure
set -uo pipefail

# Pre-commit env-leak scrub — identical reasoning to test-probe-set-flag-lint.sh: 7c runs
# this from inside `git commit`, whose GIT_DIR/GIT_INDEX_FILE would otherwise point every
# fixture git call at the REAL index.
unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE \
      GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES \
      GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE \
      GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE \
      GIT_PREFIX GIT_INTERNAL_GETTEXT_SH_SCHEME GIT_REFLOG_ACTION
export DHX_SKIP_SET_FLAG_LINT_TESTS=1

# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"
GATE_SCRIPT="$(cd "$(dirname "$0")/../scripts" && pwd)/verify-hook-patterns.sh"
# shellcheck source=scripts/verify-hook-patterns.sh
source "$GATE_SCRIPT"
if ! declare -F lint_probe_mktemp_gates >/dev/null 2>&1; then
  echo "FATAL: lint_probe_mktemp_gates not defined after sourcing $GATE_SCRIPT" >&2
  exit 1
fi

# run_case <setup-fn> [poison] — builds a fixture repo, runs the setup (which stages the
# scenario), then the lint. Echoes the shared FAIL accumulator (1 = the lint blocked), or,
# with `poison`, pre-sets FAIL=1 and echoes the function's OWN return code instead.
run_case() {
  local setup_fn="$1" mode="${2:-}" repo rc
  repo=$(mktemp -d)
  [[ -n "$repo" && -d "$repo" ]] || { echo "FIXTURE-ERROR-mktemp"; return; }
  (
    cd "$repo" || exit 99
    git init -q
    [[ "$(git rev-parse --show-toplevel 2>/dev/null)" == "$(pwd -P)" ]] || exit 98
    git config user.email "test@example.com"
    git config user.name "test"
    mkdir -p tests/probes/lib docs
    "$setup_fn"
    if [ "$mode" = poison ]; then
      FAIL=1; lint_probe_mktemp_gates >/dev/null 2>&1; echo "$?"
    else
      FAIL=0; lint_probe_mktemp_gates >/dev/null 2>&1; echo "$FAIL"
    fi
  )
  rc=$?
  rm -rf "$repo"
  [ "$rc" -ne 0 ] && echo "FIXTURE-ERROR-rc-$rc"
}

expect() { # expect <label> <want> <got>
  if [ "$3" = "$2" ]; then PASS=$((PASS + 1)); echo "  PASS: $1"
  else FAIL=$((FAIL + 1)); echo "  FAIL: $1 — want '$2', got '$3'"; fi
}

probe() { printf '#!/bin/bash\n# SAFE_FOR_LIVE: yes\nset -uo pipefail\n%s\n' "$2" > "tests/probes/$1"; }
base_commit() { git add -A >/dev/null 2>&1; git commit -q -m base --no-verify; }

s01() { probe probe-a.sh 't=$(mktemp -d)
cd "$t"'; git add tests/probes/probe-a.sh; }
s02() { probe probe-a.sh 't=$(mktemp -d)
[[ -n "$t" && -d "$t" ]] || { echo "FAIL fixture setup: x"; exit 1; }
cd "$t"'; git add tests/probes/probe-a.sh; }
s03() { probe probe-a.sh 'WORK=$(mktemp -d "${TMPDIR:-/tmp}/p.XXXXXX") || exit 1'; git add tests/probes/probe-a.sh; }
s04() { probe probe-a.sh 'x="$(mktemp -d)"
git -C "$x" init -q'; git add tests/probes/probe-a.sh; }
s05() { probe probe-a.sh 'mk() {
  local _out="$1" t; t=$(mktemp -d)
  [ -n "$t" ] || exit 1
  printf -v "$_out" %s "$t"
}'; git add tests/probes/probe-a.sh; }
s06() { probe probe-a.sh '# t=$(mktemp -d)   (a comment, not code)'; git add tests/probes/probe-a.sh; }
s07() { probe probe-a.sh 't=$(mktemp -d)
cd "$t"'; base_commit; printf 'echo appended\n' >> tests/probes/probe-a.sh; git add tests/probes/probe-a.sh; }
s08() { probe probe-old.sh 't=$(mktemp -d)
cd "$t"
echo one
echo two
echo three'; base_commit; git mv tests/probes/probe-old.sh tests/probes/probe-new.sh; printf 'echo appended\n' >> tests/probes/probe-new.sh; git add tests/probes/probe-new.sh; }
s09() { probe probe-old.sh 'echo one
echo two
echo three
echo four'; base_commit; git mv tests/probes/probe-old.sh tests/probes/probe-new.sh; printf 'u=$(mktemp -d)\ncd "$u"\n' >> tests/probes/probe-new.sh; git add tests/probes/probe-new.sh; }
s10() { printf "const d = require('fs').mkdtempSync('/tmp/x'); // x=\$(mktemp -d)\n" > tests/probes/probe-a.js; git add tests/probes/probe-a.js; }
s11() { probe probe-a.sh 't=$(mktemp -d)
[[ -d "$tt" ]] || exit 1'; git add tests/probes/probe-a.sh; }
s12() { printf 'x\n' > docs/note.md; git add docs/note.md; }
s13() { printf '#!/bin/bash\nf=$(mktemp)\n[[ -f "$f" ]] || exit 1\n' > tests/probes/lib/helper.sh; git add tests/probes/lib/helper.sh; }

echo "=== probe unchecked-mktemp lint ==="
expect "01 an ungated t=\$(mktemp -d) then cd BLOCKS"                       1 "$(run_case s01)"
expect "02 the d865fff5 gate right after it passes"                         0 "$(run_case s02)"
expect "03 a same-line '|| exit 1' guard passes"                            0 "$(run_case s03)"
expect "04 a quoted x=\"\$(mktemp -d)\" left ungated BLOCKS"                1 "$(run_case s04)"
expect "05 local t; t=\$(mktemp -d) in a builder, tested later, passes"     0 "$(run_case s05)"
expect "06 an added COMMENT naming mktemp is not code — passes"             0 "$(run_case s06)"
expect "07 a pre-existing ungated line is not re-linted when untouched"     0 "$(run_case s07)"
expect "08 a rename carrying a pre-existing ungated line passes"            0 "$(run_case s08)"
expect "09 a rename that ADDS an ungated mktemp BLOCKS"                     1 "$(run_case s09)"
expect "10 a .js probe is out of scope"                                     0 "$(run_case s10)"
expect "11 a test of a DIFFERENT variable (\$tt vs \$t) does not count"     1 "$(run_case s11)"
expect "12 a docs-only commit passes"                                       0 "$(run_case s12)"
expect "13 tests/probes/lib/*.sh is in scope; a gated file mktemp passes"   0 "$(run_case s13)"
expect "14 honest return: FAIL pre-poisoned, clean fixture → function returns 0" 0 "$(run_case s12 poison)"
expect "15 honest return: a real hit → function returns 1"                  1 "$(run_case s01 poison)"

print_results
