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
# --- 2026-09-25 tightening: the first test must come within 3 code lines and must STOP ---
s16() { probe probe-a.sh 'TEMP_DIRS=()
cleanup() { for d in "${TEMP_DIRS[@]}"; do [ -d "$d" ] && rm -rf "$d"; done; }
mk() {
  local d
  d=$(mktemp -d -t x-XXXXXX)
  TEMP_DIRS+=("$d")
  echo "$d"
}'; git add tests/probes/probe-a.sh; }
s17() { probe probe-a.sh 't=$(mktemp -d)
# With t empty the cd below stays in the repo.
# (two comment lines and a blank do not count toward the window)

[[ -n "$t" && -d "$t" ]] || { echo "FAIL fixture setup: x"; exit 1; }'; git add tests/probes/probe-a.sh; }
s18() { probe probe-a.sh 'f=$(mktemp)
sed -n 1p /etc/hostname > "$f"
ok=$([[ -s "$f" ]] && echo true || echo false)'; git add tests/probes/probe-a.sh; }
s19() { probe probe-a.sh 'mk() {
  local t=$(mktemp -d) || exit 1
  cd "$t"
}'; git add tests/probes/probe-a.sh; }
s20() { probe probe-a.sh 'A=$(mktemp -d)   # mktemp-gate: A and B are gated together below
B=$(mktemp -d)
[[ -d "$B" ]] || exit 1
trap "rm -rf $A $B" EXIT
echo x
[[ -d "$A" && -d "$B" ]] || exit 1'; git add tests/probes/probe-a.sh; }
s21() { probe probe-a.sh 't=$(mktemp -d)
if [[ -z "$t" || ! -d "$t" ]]; then
  echo "FAIL fixture setup: x"
  exit 1
fi'; git add tests/probes/probe-a.sh; }
s22() { probe probe-a.sh 't=$(mktemp -d)
echo one
echo two
echo three
[[ -d "$t" ]] || exit 1'; git add tests/probes/probe-a.sh; }
s23() { probe probe-a.sh 't=$(mktemp -d)
[[ -d "$t" ]] && echo built'; git add tests/probes/probe-a.sh; }
s25() { probe probe-a.sh 'T=$(mktemp -d "${TMPDIR:-/tmp}/x-XXXXXX") \
  || { echo "FAIL fixture setup: x"; exit 1; }
trap "rm -rf $T" EXIT'; git add tests/probes/probe-a.sh; }
s26() { probe probe-a.sh 'T=$(mktemp -d) \
  --flag-that-is-not-a-guard
cd "$T"'; git add tests/probes/probe-a.sh; }
s27() { probe probe-a.sh 't=$(mktemp -d)
[[ -n "$t" ]] || echo "exit 1"
cd "$t"'; git add tests/probes/probe-a.sh; }
s28() { probe probe-a.sh "t=\$(mktemp -d)
[[ -n \"\$t\" ]] || { echo 'FAIL fixture setup: exit code 1 follows'; exit 1; }"; git add tests/probes/probe-a.sh; }
s29() { probe probe-a.sh 't=$(command mktemp -d)
cd "$t"'; git add tests/probes/probe-a.sh; }
s30() { probe probe-a.sh 't=$(/usr/bin/mktemp -d) || exit 1'; git add tests/probes/probe-a.sh; }
# advisory: an added $( ) call to a staged allocating function warns but never blocks
s24() { probe probe-a.sh 'mk() {
  local _fx
  _fx=$(mktemp -d) || exit 1
  echo "$_fx"
}
T=$(mk)
[[ -d "$T" ]] || exit 1'; git add tests/probes/probe-a.sh; }

# run_tree <setup-fn> — commits the setup's files, then runs the whole-tree path; echoes
# "<rc>|<first violation file:line>".
run_tree() {
  local setup_fn="$1" repo
  repo=$(mktemp -d)
  [[ -n "$repo" && -d "$repo" ]] || { echo "FIXTURE-ERROR-mktemp"; return; }
  (
    cd "$repo" || exit 99
    git init -q
    [[ "$(git rev-parse --show-toplevel 2>/dev/null)" == "$(pwd -P)" ]] || exit 98
    git config user.email "test@example.com"; git config user.name "test"
    mkdir -p tests/probes/lib docs
    "$setup_fn"
    git add -A >/dev/null 2>&1
    out=$(lint_probe_mktemp_gates_tree); rc=$?
    echo "$rc|$(head -1 <<<"$out" | cut -d: -f1,2)"
  )
  rm -rf "$repo"
}
# run_adv <setup-fn> — echoes "<FAIL>|<advisory printed yes/no>"
run_adv() {
  local setup_fn="$1" repo
  repo=$(mktemp -d)
  [[ -n "$repo" && -d "$repo" ]] || { echo "FIXTURE-ERROR-mktemp"; return; }
  (
    cd "$repo" || exit 99
    git init -q
    [[ "$(git rev-parse --show-toplevel 2>/dev/null)" == "$(pwd -P)" ]] || exit 98
    git config user.email "test@example.com"; git config user.name "test"
    mkdir -p tests/probes/lib docs
    "$setup_fn"
    # stderr to a file, NOT err=$(lint …): inside $( ) the FAIL the lint sets would die with
    # the subshell and this case's "never blocks" half would pass vacuously.
    FAIL=0; lint_probe_mktemp_gates >/dev/null 2>"$repo/.adv-err"
    echo "$FAIL|$(grep -q 'ADVISORY (not blocking)' "$repo/.adv-err" && echo yes || echo no)"
  )
  rm -rf "$repo"
}
t_clean() { probe probe-a.sh 't=$(mktemp -d) || exit 1'; probe probe-b.sh 'echo none'; }
t_dirty() { probe probe-a.sh 'echo ok'; printf '#!/bin/bash\necho x\nw=$(mktemp -d)\ncd "$w"\n' > tests/probes/lib/h.sh; }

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
expect "16 a cleanup loop's earlier [ -d \"\$d\" ] is not a gate — BLOCKS"   1 "$(run_case s16)"
expect "17 a gate behind comment lines and a blank still passes"           0 "$(run_case s17)"
expect "18 a test that does not STOP (inside \$( ), &&-chained) BLOCKS"     1 "$(run_case s18)"
expect "19 'local t=\$(mktemp -d) || exit 1' — local masks the status — BLOCKS" 1 "$(run_case s19)"
expect "20 a '# mktemp-gate: <why>' marker passes a joint gate further down" 0 "$(run_case s20)"
expect "21 a multi-line if-then-exit gate passes"                          0 "$(run_case s21)"
expect "22 a gate on the 4th code line is too far — BLOCKS"                1 "$(run_case s22)"
expect "23 a test that only &&-continues does not stop — BLOCKS"           1 "$(run_case s23)"
expect "23b a guard on a backslash-continued line passes (one statement)"   0 "$(run_case s25)"
expect "23c a continuation that carries no guard still BLOCKS"             1 "$(run_case s26)"
expect "23d 'exit' inside a quoted echo is text, not a stop — BLOCKS"      1 "$(run_case s27)"
expect "23e a real exit after a message that mentions exit still passes"   0 "$(run_case s28)"
expect "23f an ungated \$(command mktemp -d) BLOCKS"                        1 "$(run_case s29)"
expect "23g a guarded path-qualified \$(/usr/bin/mktemp -d) passes"        0 "$(run_case s30)"
expect "24 whole-tree: a clean tree returns 0"                             "0|" "$(run_tree t_clean)"
expect "25 whole-tree: an ungated lib/ helper returns 1, named file:line"  "1|tests/probes/lib/h.sh:3" "$(run_tree t_dirty)"
expect "26 advisory: T=\$(mk) of an allocating builder warns, never blocks" "0|yes" "$(run_adv s24)"
expect "27 advisory: a plain gated assignment prints no advisory"          "0|no" "$(run_adv s02)"

print_results
