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
# a $( ) call to a function that runs mktemp BLOCKS (2026-09-26; was a warn-only advisory)
s24() { probe probe-a.sh 'mk() {
  local _fx
  _fx=$(mktemp -d) || exit 1
  echo "$_fx"
}
T=$(mk)
[[ -d "$T" ]] || exit 1'; git add tests/probes/probe-a.sh; }


# --- 2026-09-26: $( )-called fixture builders (bash-parsed function table, index blobs) ---
FX='mkfx() {
  local d="$T/$1"
  mkdir -p "$d/sub"
  printf "%s" "$d"
}'
ROOT='T=$(mktemp -d) || exit 1'
b01() { probe probe-a.sh "$ROOT
$FX"'
X=$(mkfx a)
cd "$X" && git init -q'; git add tests/probes/probe-a.sh; }
b02() { probe probe-a.sh "$ROOT
$FX"'
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }'; git add tests/probes/probe-a.sh; }
b03() { probe probe-a.sh "$ROOT
$FX"'
X=$(mkfx a)   # mkdir-gate: planted — a reason makes the site reviewable'; git add tests/probes/probe-a.sh; }
b04() { probe probe-a.sh "$ROOT"'
mkc() { local d="$T/$1"; mkdir -p "$d" && printf "%s" "$d"; }
X=$(mkc a)
git -C "$X" init -q'; git add tests/probes/probe-a.sh; }
b05() { probe probe-a.sh "$ROOT
$FX"'
outer() { mkfx "$1"; }
X=$(outer a)
cd "$X"'; git add tests/probes/probe-a.sh; }
b06() { printf '%s\n' "$FX" > tests/probes/lib/fx.sh; probe probe-a.sh "$ROOT"'
source "$(dirname "$0")/lib/fx.sh"
X=$(mkfx a)
cd "$X"'; git add tests/probes/lib/fx.sh tests/probes/probe-a.sh; }
b07() { printf 'mkfx() { printf "%%s" "$T/$1"; }\n' > tests/probes/lib/fx.sh; probe probe-a.sh "$ROOT"'
source "$(dirname "$0")/lib/fx.sh"
X=$(mkfx a)
cd "$X"'; base_commit; printf '%s\n' "$FX" > tests/probes/lib/fx.sh; git add tests/probes/lib/fx.sh; }
b08() { probe probe-a.sh "$ROOT"'
command -v nosuchbin-dhx >/dev/null 2>&1 || { echo "SKIP: nosuchbin-dhx absent"; exit 0; }
mkb() { local d; d=$(mktemp -d) || return 1; printf "%s" "$d"; }
X=$(mkb)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkb"; exit 1; }'; git add tests/probes/probe-a.sh; }
b09() { probe probe-a.sh "$ROOT
$FX"'
command -v nosuchbin-dhx >/dev/null 2>&1 || { echo "SKIP: nosuchbin-dhx absent"; exit 0; }
X=$(mkfx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
b10() { probe probe-a.sh "$ROOT
$FX"'
X=$(
  mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }'; git add tests/probes/probe-a.sh; }
b11() { probe probe-a.sh "$ROOT
$FX"'
X=`mkfx a`
cd "$X"'; git add tests/probes/probe-a.sh; }
b12() { probe probe-a.sh "$ROOT
$FX"'
ls "$(mkfx a)"'; git add tests/probes/probe-a.sh; }
b13() { probe probe-a.sh 'if true; then
echo unterminated'; git add tests/probes/probe-a.sh; }
b14() { probe probe-a.sh "}
touch \"$PWD/PWNED\"
f() {"; git add tests/probes/probe-a.sh; }
b15() { probe probe-a.sh "$ROOT
$FX"'
X=$(mkfx a)
cd "$X"'; git add tests/probes/probe-a.sh; printf '[[ -d "$X" ]] || exit 1\n' >> tests/probes/probe-a.sh; }
b16() { probe probe-a.sh "$ROOT
$FX"'
cat <<'"'"'EOF'"'"'
X=$(mkfx a)
EOF
echo '"'"'Y=$(mkfx b)'"'"''; git add tests/probes/probe-a.sh; }
b17() { probe probe-a.sh "$ROOT"'
mkb() { local d; d=$(mktemp -d) || return 1; printf "%s" "$d"; }
X=$(mkb)   # mktemp-gate: a marker cannot excuse a mktemp builder in $( )
[[ -n "$X" && -d "$X" ]] || exit 1'; git add tests/probes/probe-a.sh; }
b18() { probe probe-a.sh "$ROOT
$FX"'
local_use() {
  local X
  X=$(mkfx a)
  [[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
}'; git add tests/probes/probe-a.sh; }
# polarity (2026-09-26 close review, round 1): a test that says the fixture is MISSING stops only
# as `if … then exit`; one that says it is PRESENT stops only with `|| exit`.
p01() { probe probe-a.sh "$ROOT
$FX"'
command -v nosuchbin-dhx >/dev/null 2>&1 || { echo "SKIP: nosuchbin-dhx absent"; exit 0; }
X=$(mkfx a)
[[ ! -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
cd "$X"'; git add tests/probes/probe-a.sh; }
p02() { probe probe-a.sh 't=$(mktemp -d)
[[ -z "$t" ]] || exit 1
cd "$t"'; git add tests/probes/probe-a.sh; }
p03() { probe probe-a.sh 't=$(mktemp -d)
if [[ -d "$t" ]]; then
  exit 1
fi'; git add tests/probes/probe-a.sh; }
p04() { probe probe-a.sh 't=$(mktemp -d)
if ! [[ -d "$t" ]]; then echo "FAIL fixture setup: x"; exit 1; fi'; git add tests/probes/probe-a.sh; }
p05() { probe probe-a.sh 't=$(mktemp -d)
[[ ! -z "$t" && -d "$t" ]] || { echo "FAIL fixture setup: x"; exit 1; }'; git add tests/probes/probe-a.sh; }
# gates are accepted by what they PROVE (2026-09-26, close review round 2): `[[ E ]] || exit` needs a
# pure conjunction with a present-term, `if [[ E ]]; then exit` a pure disjunction with a missing-term.
qp() { probe probe-a.sh "$ROOT
$FX"'
command -v nosuchbin-dhx >/dev/null 2>&1 || { echo "SKIP: nosuchbin-dhx absent"; exit 0; }'"
$1"; git add tests/probes/probe-a.sh; }
q01() { qp 'X=$(mkfx a)
[[ -n "$X" || -d "$X" ]] || exit 1
cd "$X"'; }
q02() { qp 'X=$(mkfx a)
[[ -n "$X" ]] || exit 1'; }
q03() { qp 'X=$(mkfx a) || exit 1
cd "$X"'; }
q04() { qp 'X=$(mkfx a)
cd "$X"
[[ -n "$X" && -d "$X" ]] || exit 1'; }
q05() { qp 'X=$(mkfx a)
trap '"'"'rm -rf "$X"'"'"' EXIT
[[ -n "$X" && -d "$X" ]] || exit 1'; }
q06() { qp 'X=$(mkfx a)
[[ ( -d "$X" ) ]] || exit 1'; }
q07() { qp 'X=$(mkfx a)
if [[ ! -d "$X" && -n "$X" ]]; then exit 1; fi'; }
q08() { probe probe-a.sh 't=$(mktemp -d)
[[ -n "$t" ]] || exit 1'; git add tests/probes/probe-a.sh; }
q09() { qp 'X=$(mkfx a)
[[ -d "$X" && -n " ]] || exit 1" ]] && cd "$X"'; }
q10() { qp 'X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || die "mkfx"'; }
# only exit stops, and an if-form must exit (2026-09-26, pre-round-4 self-review)
r01() { qp 'X=$(mkfx a)
if ! [[ -d "$X" ]]; then echo "missing"; fi
cd "$X"'; }
r02() { qp 'mkx() {
  X=$(mkfx a)
  [[ -n "$X" && -d "$X" ]] || return 1
}
mkx; cd "$X"'; }
r03() { probe probe-a.sh 't=$(mktemp -d) || true
cd "$t"'; git add tests/probes/probe-a.sh; }
r04() { probe probe-a.sh 'mk() {
  t=$(mktemp -d) || return 1
}
mk; cd "$t"'; git add tests/probes/probe-a.sh; }
# the stop is judged by what EXECUTES (2026-09-26, close review round 3): a quoted "exit" is text,
# an else-branch exit runs when the dir EXISTS; and a call is seen anywhere inside $( ).
u01() { qp 'X=$(mkfx a)
[[ -d "$X" ]] || { echo "exit 1"; }
cd "$X"'; }
u02() { qp 'X=$(mkfx a)
if [[ ! -d "$X" ]]; then :; else exit 1; fi
cd "$X"'; }
u03() { qp 'X=$(mkfx a)
if [[ ! -d "$X" ]]; then echo "FAIL fixture setup: mkfx"; exit 1; else :; fi'; }
u04() { qp 'X=$(mkfx a)
[[ -d "$X" ]] || { echo "FAIL"; false && exit 1; }'; }
u05() { qp 'X=$(cd "$T" && mkfx a)
cd "$X"'; }
u06() { qp 'X=$(cd "$T" && mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }'; }
u07() { qp 'X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }   # exit (a comment)'; }
u08() { qp 'X=$(mkfx a)
[[ -d "$X" ]] || { echo "FAIL; exit 1"; }
cd "$X"'; }
u09() { qp 'X=$(mkfx a)
if [[ ! -d "$X" ]]; then :
else
  exit 1
fi'; }
v01() { qp 'X=$(mkfx a)
[ -d $X ] || exit 1
cd "$X"'; }
v02() { qp 'X=$(mkfx a)
[ -d "$X" ] || { echo "FAIL fixture setup: mkfx"; exit 1; }'; }
v03() { probe probe-a.sh 't=$(mktemp -d) || { echo x; false && exit 1; }
cd "$t"'; git add tests/probes/probe-a.sh; }
v04() { qp 'X=$(mkfx a)
[[ -d "${X:-/tmp}" ]] || exit 1
cd "$X"'; }
v05() { probe probe-a.sh 'TMP=$(mktemp -d) || { echo "FATAL: mktemp failed" >&2; exit 99; }'; git add tests/probes/probe-a.sh; }
v06() { qp 'X=$(mkfx a)
[[ -d "$X" ]] || { echo "FAIL" | tee /dev/stderr; exit 1; }'; }
# Round 4 (2026-09-26): builder gates are judged on bash's canonical parse. A site must be a
# whole X=$(fn …) statement running in the probe's own shell, followed by EXACTLY the canonical
# gate; a function holding one must run in the probe's own process wherever it is called.
w01() { qp 'X=$(mkfx a)
if [[ ! -d "$X" ]]; then f() { :; exit 1; }; fi'; }
w02() { qp 'X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { (:; exit 1); }'; }
w03() { qp 'X=$(mkfx a)
if [[ ! -d "$X" ]]; then (echo x; exit 1); fi'; }
w04() { qp '(
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
)
cd "$X"'; }
w05() { qp '{
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
} | cat'; }
w06() { qp 'if true; then
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
fi &'; }
w07() { qp 'printf x | while read -r l; do
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
done'; }
w08() { qp 'coproc {
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
}'; }
w09() { qp 'setup() {
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
}
( setup )
cd "$X"'; }
w10() { qp 'setup() {
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
}
setup | cat'; }
w11() { qp 'setup() {
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
}
setup
if setup; then :; fi
setup || true'; }
w12() { qp 'setup() (
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
)
setup'; }
w13() { qp 'X=$(mkfx a); cd "$X"
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }'; }
w14() { qp 'X="$(mkfx a)"
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }'; }
w15() { qp 'setup() {
local X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
}
setup'; }
w16() { qp 'exit() { :; }
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }'; }
w17() { qp 'shopt -s expand_aliases
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }'; }
w18() { qp 'enable -n exit
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }'; }
w19() { qp 'shopt -s extdebug
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }'; }
w20() { qp 'X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: $(exit 0)"; exit 1; }'; }
w21() { probe probe-a.sh 't=$(mktemp -d) || { (:; exit 1); }
cd "$t"'; git add tests/probes/probe-a.sh; }
w22() { probe probe-a.sh 't=$(mktemp -d)
if [[ -z "$t" ]]; then f() { exit 1; }; fi
cd "$t"'; git add tests/probes/probe-a.sh; }
w23() { qp 'setup_y() {
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
printf "%s" "$X"
}
Y=$(setup_y)
[[ -n "$Y" && -d "$Y" ]] || { echo "FAIL fixture setup: setup_y"; exit 1; }'; }
w24() { qp '(
:
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
:
)
cd "$X"'; }
w25() { qp 'X=$(mkfx a) && cd "$X"
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }'; }
w26() { probe probe-a.sh 't=$(mktemp -d)
if [[ -z "$t" ]]; then (echo x; exit 1); fi
cd "$t"'; git add tests/probes/probe-a.sh; }
w27() { qp 'setup() (
:
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
:
)
setup'; }
# Round 5 (2026-09-26): which functions are mkdir builders is decided closed-world, not by spelling.
x01() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; env mkdir -p "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x02() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; xargs mkdir -p <<< "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x03() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; timeout 5 mkdir -p "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x04() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; nice mkdir -p "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x05() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; "mk""dir" -p "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x06() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; bash -c "mkdir -p $d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x07() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
c="mk"
fx() { local d="$T/$1"; bash -c "${c}dir -p $d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x08() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
M=mkdir
fx() { local d="$T/$1"; "$M" -p "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x09() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
M=mk; M+=dir
fx() { local d="$T/$1"; "$M" -p "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x10() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
M=$(printf mk; printf dir)
fx() { local d="$T/$1"; "$M" -p "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x11() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; "$MKDIR_BIN" -p "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x12() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
CMD=(mkdir -p)
fx() { local d="$T/$1"; "${CMD[@]}" "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x13() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
read -r M <<< mkdir
fx() { local d="$T/$1"; "$M" -p "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x14() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; eval "mk""dir -p $d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x15() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
printf "mkdir -p \"\$1\"\n" > "$T/m.sh"
fx() { local d="$T/$1"; source "$T/m.sh" "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
x16() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() {
local d="$T/$1"
bash <<EOF
mk""dir -p "$d"
EOF
printf "%s" "$d"
}
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
n01() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
HOOK="$T/hook.sh"
fx() { local d="$T/$1"; "$HOOK" "$d" || true; printf "%s" "$d"; }
X=$(fx a)
echo "$X"'; git add tests/probes/probe-a.sh; }
n02() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
BW=(bwrap --die-with-parent)
fx() { local d="$T/$1"; "${BW[@]}" true || true; printf "%s" "$d"; }
X=$(fx a)
echo "$X"'; git add tests/probes/probe-a.sh; }
n03() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; [[ -n "$d" && "$d" != x ]] && :; printf "%s" "$d"; }
X=$(fx a)
echo "$X"'; git add tests/probes/probe-a.sh; }
n04() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
p="x*"
fx() { local d="$T/$1"; case "$d" in $p) : ;; esac; printf "%s" "$d"; }
X=$(fx a)
echo "$X"'; git add tests/probes/probe-a.sh; }
x01g() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; env mkdir -p "$d"; printf "%s" "$d"; }
X=$(fx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: fx"; exit 1; }'; git add tests/probes/probe-a.sh; }
y01() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
run() { "$@"; }
X=$(run mkdir -p "$T/a")
cd "$X"'; git add tests/probes/probe-a.sh; }
y02() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
run() { "$@"; printf "%s" "$T/a"; }
X=$(run "$MKDIR_BIN" -p "$T/a")
cd "$X"'; git add tests/probes/probe-a.sh; }
y03() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx_env() { env -i PATH=/usr/bin "$@"; }
out=$(fx_env bash "$T/script.sh")
echo "$out"'; git add tests/probes/probe-a.sh; }
y04() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
verdict() { bash -c "$1"; }
v=$(verdict "echo ok")  # mkdir-gate: prints ok, never a path
echo "$v"'; git add tests/probes/probe-a.sh; }
n05() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; awk '"'"'
$NF == "x" { print }
'"'"' /dev/null; printf "%s" "$d"; }
X=$(fx a)
echo "$X"'; git add tests/probes/probe-a.sh; }
x17() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
c=mk
fx() { local d="$T/$1"; eval "${c}dir -p $d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
# Round 6 (2026-09-26): no binding clears a run-time command word; code the reader cannot see is refused.
libfile() { mkdir -p scripts/lib; printf '%s\n' "$2" > "scripts/lib/$1"; git add "scripts/lib/$1"; }
z01() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
if false; then M=printf; fi
fx() { local d="$T/$1"; "$M" -p "$d" && printf "%s" "$d"; }
X=$(fx a)
git -C "$X" rev-parse --show-toplevel'; git add tests/probes/probe-a.sh; }
z02() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
command_not_found_handle() { return 127; }
echo ok'; git add tests/probes/probe-a.sh; }
z03() { probe probe-a.sh 'set -T
echo ok'; git add tests/probes/probe-a.sh; }
z04() { probe probe-a.sh 'set -o errtrace
echo ok'; git add tests/probes/probe-a.sh; }
z05() { probe probe-a.sh 'f() { :; }
declare -t f
echo ok'; git add tests/probes/probe-a.sh; }
z06() { probe probe-a.sh 'eval "echo ok"'; git add tests/probes/probe-a.sh; }
z07() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
printf "h() { :; }\n" > "$T/h.sh"
source "$T/h.sh"
echo ok'; git add tests/probes/probe-a.sh; }
z08() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
printf "h() { :; }\n" > "$T/h.sh"
source "$T/h.sh"  # mkdir-gate: defines h, which prints nothing and is never captured
echo ok'; git add tests/probes/probe-a.sh; }
z09() { libfile mk.sh 'mkh() { mkdir -p "$1"; printf "%s" "$1"; }'
  probe probe-a.sh 'T=$(mktemp -d) || exit 1
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
source "$REPO/scripts/lib/mk.sh"
X=$(mkh "$T/a")
cd "$X"'; git add tests/probes/probe-a.sh; }
z10() { libfile mk.sh 'mkh() { mkdir -p "$1"; printf "%s" "$1"; }'
  probe probe-a.sh 'T=$(mktemp -d) || exit 1
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
source "$REPO/scripts/lib/mk.sh"
X=$(mkh "$T/a")
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: fx"; exit 1; }'; git add tests/probes/probe-a.sh; }
z11() { libfile outer.sh 'source "$HOME/elsewhere.sh"'
  probe probe-a.sh 'REPO="$(cd "$(dirname "$0")/../.." && pwd)"
source "$REPO/scripts/lib/outer.sh"
echo ok'; git add tests/probes/probe-a.sh; }
z12() { libfile mk.sh 'mkh() { mkdir -p "$1"; printf "%s" "$1"; }'
  printf '%s\n' 'mkh() { printf "%s" "$1"; }' > scripts/lib/mk.sh
  probe probe-a.sh 'T=$(mktemp -d) || exit 1
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
source "$REPO/scripts/lib/mk.sh"
X=$(mkh "$T/a")
cd "$X"'; git add tests/probes/probe-a.sh; }
z13() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
printf "h() { :; }\n" > "$T/h.sh"
source "$T/h.sh"
cat > "$T/x" <<EOF
source "$T/h.sh"  # mkdir-gate: a marked copy inside a heredoc is text
EOF
echo ok'; git add tests/probes/probe-a.sh; }
z14() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
printf "h() { :; }\n" > "$T/h.sh"
source "$T/h.sh"  # mkdir-gate: defines h, never captured
source "$T/h.sh"
echo ok'; git add tests/probes/probe-a.sh; }
# Round 7 (2026-09-26): a command word bash transforms before running is not a literal program name.
t01() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
K=k
fx() { local d="$T/$1"; m${K}dir -p "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
t02() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; /bin/mk*r -p "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
t03() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; m{k,}dir -p "$d"; printf "%s" "$d"; }
X=$(fx a)
cd "$X"'; git add tests/probes/probe-a.sh; }
t04() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; '"'"'m*dir'"'"' -p "$d" 2>/dev/null || :; printf "%s" "$d"; }
X=$(fx a)
echo "$X"'; git add tests/probes/probe-a.sh; }
t05() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
spec=a:b
fx() { local d="$T/$1"; : "${spec%%:*}"; x=${spec##*:}; printf "%s" "$d"; }
X=$(fx a)
echo "$X"'; git add tests/probes/probe-a.sh; }
t06() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; [[ "$d" =~ ^/.*[/[:space:]](ba|z)?sh([[:space:]]|$) ]] || :; printf "%s" "$d"; }
X=$(fx a)
echo "$X"'; git add tests/probes/probe-a.sh; }
t07() { probe probe-a.sh 'T=$(mktemp -d) || exit 1
fx() { local d="$T/$1"; true; rc=$?; printf "%s" "$d"; }
X=$(fx a)
echo "$X"'; git add tests/probes/probe-a.sh; }
# run_pwned <setup-fn> — echoes "<FAIL>|<PWNED file created yes/no>"
run_pwned() {
  local setup_fn="$1" repo
  repo=$(mktemp -d)
  [[ -n "$repo" && -d "$repo" ]] || { echo "FIXTURE-ERROR-mktemp"; return; }
  (
    cd "$repo" || exit 99
    git init -q; git config user.email t@e; git config user.name t
    mkdir -p tests/probes/lib docs
    "$setup_fn"
    FAIL=0; lint_probe_mktemp_gates >/dev/null 2>&1
    echo "$FAIL|$([ -e "$repo/PWNED" ] && echo yes || echo no)"
  )
  rm -rf "$repo"
}
t_builder() { probe probe-a.sh "$ROOT
$FX"'
echo one
X=$(mkfx a)
cd "$X"'; }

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
expect "26 T=\$(mk) of a builder that runs mktemp BLOCKS (was an advisory)" 1 "$(run_case s24)"
expect "27 a plain gated assignment still passes"                         0 "$(run_case s02)"
echo "=== \$( )-called fixture builders (2026-09-26) ==="
expect "b01 (b) ungated X=\$(mkdir-helper) then cd BLOCKS"                1 "$(run_case b01)"
expect "b02 (a) the same site gated in the probe's shell passes"           0 "$(run_case b02)"
expect "b03 a '# mkdir-gate: <why>' marker passes"                         0 "$(run_case b03)"
expect "b04 (b) a helper that prints only on mkdir success, ungated, BLOCKS" 1 "$(run_case b04)"
expect "b05 a helper that mkdirs through a callee (transitive) BLOCKS"      1 "$(run_case b05)"
expect "b06 a helper from tests/probes/lib/, ungated, BLOCKS"              1 "$(run_case b06)"
expect "b07 staging ONLY a lib edit that makes a helper mkdir re-checks its callers — BLOCKS" 1 "$(run_case b07)"
expect "b08 a mktemp builder behind a SKIP the host takes, gated, still BLOCKS" 1 "$(run_case b08)"
expect "b09 an ungated mkdir helper behind a SKIP BLOCKS"                   1 "$(run_case b09)"
expect "b10 a \$( ) split across lines BLOCKS even when gated"              1 "$(run_case b10)"
expect "b11 a backtick call, ungated, BLOCKS"                             1 "$(run_case b11)"
expect "b12 an unassigned \"\$(helper)\" argument BLOCKS"                   1 "$(run_case b12)"
expect "b13 a probe bash cannot parse BLOCKS"                             1 "$(run_case b13)"
expect "b14 a stray } cannot break out of the parse wrapper: blocked, nothing ran" "1|no" "$(run_pwned b14)"
expect "b15 the INDEX blob decides: ungated staged, gated only in the worktree, BLOCKS" 1 "$(run_case b15)"
expect "b16 calls inside a quoted heredoc or single quotes are text — passes" 0 "$(run_case b16)"
expect "b17 a mktemp-gate marker does not excuse a mktemp builder in \$( )" 1 "$(run_case b17)"
expect "b18 a local X then X=\$(helper) gated inside a function passes"      0 "$(run_case b18)"
expect "b19 honest return: an ungated builder site → function returns 1"   1 "$(run_case b01 poison)"
expect "b20 whole-tree: an ungated builder site returns 1, named file:line" "1|tests/probes/probe-a.sh:11" "$(run_tree t_builder)"
expect "p01 an INVERTED gate ([[ ! -d ]] || exit) on a SKIP-branch mkdir helper BLOCKS" 1 "$(run_case p01)"
expect "p02 [[ -z \"\$t\" ]] || exit 1 is inverted — BLOCKS"                1 "$(run_case p02)"
expect "p03 if [[ -d \"\$t\" ]]; then exit — inverted — BLOCKS"             1 "$(run_case p03)"
expect "p04 if ! [[ -d \"\$t\" ]]; then exit passes"                        0 "$(run_case p04)"
expect "p05 [[ ! -z \"\$t\" && -d \"\$t\" ]] || exit passes (double negation is a present-test)" 0 "$(run_case p05)"
expect "q01 [[ -n X || -d X ]] || exit behind a SKIP — a disjunction proves nothing — BLOCKS" 1 "$(run_case q01)"
expect "q02 a builder gate on -n alone (the path prints anyway) BLOCKS"      1 "$(run_case q02)"
expect "q03 X=\$(helper) || exit — the helper's printf status — BLOCKS"     1 "$(run_case q03)"
expect "q04 a use of X before its gate BLOCKS"                              1 "$(run_case q04)"
expect "q05 a trap between a builder site and its gate — for a builder only the canonical gate, NEXT, passes — BLOCKS" 1 "$(run_case q05)"
expect "q06 a parenthesised test is not recognised — BLOCKS"                1 "$(run_case q06)"
expect "q07 if [[ ! -d X && -n X ]]; then exit — a conjunction in form N — BLOCKS" 1 "$(run_case q07)"
expect "q08 mktemp: [[ -n \"\$t\" ]] || exit 1 still passes (empty exactly on failure)" 0 "$(run_case q08)"
expect "q09 a quoted \"]] || exit 1\" does not fake a gate — BLOCKS"          1 "$(run_case q09)"
expect "q10 || some_function (not exit/return) is not recognised — BLOCKS"   1 "$(run_case q10)"
expect "r01 if ! [[ -d X ]]; then … with no exit is not a gate — BLOCKS"     1 "$(run_case r01)"
expect "r02 a builder gate that only returns (the caller carries on) BLOCKS" 1 "$(run_case r02)"
expect "r03 t=\$(mktemp -d) || true does not stop — BLOCKS"                   1 "$(run_case r03)"
expect "r04 t=\$(mktemp -d) || return 1 does not stop the probe — BLOCKS"     1 "$(run_case r04)"
expect "u01 || { echo \"exit 1\"; } — a quoted exit is text — BLOCKS"        1 "$(run_case u01)"
expect "u02 if [[ ! -d X ]]; then :; else exit 1; fi — exit on the wrong branch — BLOCKS" 1 "$(run_case u02)"
expect "u03 a builder gated by if [[ ! -d X ]]; then …; exit 1; fi — not the canonical gate — BLOCKS" 1 "$(run_case u03)"
expect "u04 || { …; false && exit 1; } — a conditional exit — BLOCKS"        1 "$(run_case u04)"
expect "u05 X=\$(cd \"\$T\" && mkfx a), ungated — a call after && — BLOCKS"    1 "$(run_case u05)"
expect "u06 the same call gated passes"                                     0 "$(run_case u06)"
expect "u07 a trailing comment mentioning exit does not matter — passes"    0 "$(run_case u07)"
expect "u08 || { echo \"FAIL; exit 1\"; } — a quoted ; exit — BLOCKS"        1 "$(run_case u08)"
expect "u09 a multi-line if whose exit is in the else-branch BLOCKS"        1 "$(run_case u09)"
expect "v01 [ -d \$X ] unquoted — with X empty it is [ -d ], TRUE — BLOCKS" 1 "$(run_case v01)"
expect "v02 a builder gated by [ -d \"\$X\" ] — not the canonical gate — BLOCKS" 1 "$(run_case v02)"
expect "v03 t=\$(mktemp -d) || { …; false && exit 1; } — rule (a) needs an exit that runs — BLOCKS" 1 "$(run_case v03)"
expect "v04 [[ -d \"\${X:-/tmp}\" ]] — a defaulted operand proves nothing — BLOCKS" 1 "$(run_case v04)"
expect "v05 || { echo … >&2; exit 99; } — a redirection is not a control operator — passes" 0 "$(run_case v05)"
expect "v06 a pipe inside the stop group is not reasoned about — BLOCKS (fails closed)" 1 "$(run_case v06)"
expect "w01 then f() { :; exit 1; } — the round-4 plant: a definition, not an exit — BLOCKS" 1 "$(run_case w01)"
expect "w02 || { (:; exit 1); } — a subshell exit — BLOCKS" 1 "$(run_case w02)"
expect "w03 then (echo x; exit 1) — a subshell exit — BLOCKS" 1 "$(run_case w03)"
expect "w04 site + canonical gate inside a multi-line ( ) — BLOCKS" 1 "$(run_case w04)"
expect "w05 site + gate in a { } block piped to cat — BLOCKS" 1 "$(run_case w05)"
expect "w06 site + gate in an if block run with & — BLOCKS" 1 "$(run_case w06)"
expect "w07 site + gate in a while loop on the right of a pipe — BLOCKS" 1 "$(run_case w07)"
expect "w08 site + gate in a coproc — BLOCKS" 1 "$(run_case w08)"
expect "w09 a function holding a gated site, called as ( setup ) — BLOCKS" 1 "$(run_case w09)"
expect "w10 the same function called as setup | cat — BLOCKS" 1 "$(run_case w10)"
expect "w11 the same function called plainly, as an if condition and in || — passes" 0 "$(run_case w11)"
expect "w12 a function whose body is a ( ) subshell — BLOCKS" 1 "$(run_case w12)"
expect "w13 X=\$(mkfx a); cd \"\$X\" — a use on the site line runs before the gate — BLOCKS" 1 "$(run_case w13)"
expect "w14 X=\"\$(mkfx a)\" + the canonical gate passes" 0 "$(run_case w14)"
expect "w15 local X=\$(mkfx a) + the gate, in a function called plainly, passes" 0 "$(run_case w15)"
expect "w16 a function named exit — BLOCKS" 1 "$(run_case w16)"
expect "w17 shopt -s expand_aliases — BLOCKS" 1 "$(run_case w17)"
expect "w18 enable -n exit — BLOCKS" 1 "$(run_case w18)"
expect "w19 shopt -s extdebug — BLOCKS" 1 "$(run_case w19)"
expect "w20 a gate message holding \$( ) — BLOCKS" 1 "$(run_case w20)"
expect "w21 mktemp: t=\$(mktemp -d) || { (:; exit 1); } — BLOCKS" 1 "$(run_case w21)"
expect "w22 mktemp: if [[ -z t ]]; then f() { exit 1; }; fi — BLOCKS" 1 "$(run_case w22)"
expect "w23 Y=\$(setup_y) where setup_y holds a gated site, itself gated — passes" 0 "$(run_case w23)"
expect "w24 a site on a LATER line of a multi-line ( ) — BLOCKS" 1 "$(run_case w24)"
expect "w25 X=\$(mkfx a) && cd \"\$X\" — the use runs before the gate — BLOCKS" 1 "$(run_case w25)"
expect "w26 mktemp: then (echo x; exit 1) — a subshell exit — BLOCKS" 1 "$(run_case w26)"
expect "w27 a site on a later line of a function whose body is ( ) — BLOCKS" 1 "$(run_case w27)"
expect "x01 env mkdir in the helper — the round-5 plant — BLOCKS" 1 "$(run_case x01)"
expect "x02 xargs mkdir — BLOCKS" 1 "$(run_case x02)"
expect "x03 timeout 5 mkdir — BLOCKS" 1 "$(run_case x03)"
expect "x04 nice mkdir — BLOCKS" 1 "$(run_case x04)"
expect "x05 a split literal \"mk\"\"dir\" — BLOCKS" 1 "$(run_case x05)"
expect "x06 bash -c \"mkdir …\" — BLOCKS" 1 "$(run_case x06)"
expect "x07 bash -c with an expanded string — BLOCKS" 1 "$(run_case x07)"
expect "x08 M=mkdir at top level, \"\$M\" in the helper — BLOCKS" 1 "$(run_case x08)"
expect "x09 M=mk; M+=dir — BLOCKS" 1 "$(run_case x09)"
expect "x10 M=\$( … ) — a value no reader can see — BLOCKS" 1 "$(run_case x10)"
expect "x11 a variable never assigned in the file (from the environment) — BLOCKS" 1 "$(run_case x11)"
expect "x12 an array whose first element is mkdir — BLOCKS" 1 "$(run_case x12)"
expect "x13 read M — BLOCKS" 1 "$(run_case x13)"
expect "x14 eval — BLOCKS" 1 "$(run_case x14)"
expect "x15 source of a file the probe wrote — BLOCKS" 1 "$(run_case x15)"
expect "x16 a heredoc fed to bash — BLOCKS" 1 "$(run_case x16)"
expect "x17 eval \"\${c}dir …\" — only the eval says so — BLOCKS" 1 "$(run_case x17)"
expect "n01 \"\$HOOK\" bound to a literal file — every run-time command word is a possible mkdir since round 6 — BLOCKS" 1 "$(run_case n01)"
expect "n02 \"\${BW[@]}\" with BW=(bwrap …) — a run-time command word — BLOCKS" 1 "$(run_case n02)"
expect "n03 an operand after && inside [[ ]] is not a command — passes" 0 "$(run_case n03)"
expect "n04 a case pattern is not a command — passes" 0 "$(run_case n04)"
expect "x01g the env-mkdir helper WITH the canonical gate passes" 0 "$(run_case x01g)"
expect "y01 run() { \"\$@\"; } called as \$(run mkdir …) — BLOCKS" 1 "$(run_case y01)"
expect "y02 run() { \"\$@\"; } called with an unbound \$MKDIR_BIN — BLOCKS" 1 "$(run_case y02)"
expect "y03 a \"\$@\" runner — a run-time command word, whatever its callers pass — BLOCKS" 1 "$(run_case y03)"
expect "y04 an unknown runner (bash -c \"\$1\") site marked # mkdir-gate: <why> passes" 0 "$(run_case y04)"
expect "n05 \$NF at the start of a line INSIDE a multi-line quoted awk program is not a command — passes" 0 "$(run_case n05)"
expect "z01 if false; then M=printf; fi — a binding that never runs; M=mkdir from the environment — the round-6 plant — BLOCKS" 1 "$(run_case z01)"
expect "z02 a command_not_found_handle — BLOCKS" 1 "$(run_case z02)"
expect "z03 set -T (functrace) — BLOCKS" 1 "$(run_case z03)"
expect "z04 set -o errtrace — BLOCKS" 1 "$(run_case z04)"
expect "z05 declare -t — BLOCKS" 1 "$(run_case z05)"
expect "z06 an eval at top level can define functions no reader sees — BLOCKS" 1 "$(run_case z06)"
expect "z07 source of a file the probe generates, unmarked — BLOCKS" 1 "$(run_case z07)"
expect "z08 the same source line marked # mkdir-gate: <why> passes" 0 "$(run_case z08)"
expect "z09 a tracked scripts/lib file, sourced via \$REPO, whose helper runs mkdir — read and gated — ungated call BLOCKS" 1 "$(run_case z09)"
expect "z10 the same helper with the canonical gate passes" 0 "$(run_case z10)"
expect "z11 a tracked lib that sources a file outside the repo — BLOCKS" 1 "$(run_case z11)"
expect "z12 the staged lib runs mkdir, its worktree copy does not — the index decides — BLOCKS" 1 "$(run_case z12)"
expect "z13 an unmarked source with a marked copy inside a heredoc — the heredoc line is text — BLOCKS" 1 "$(run_case z13)"
expect "z14 two sources of one file, one marked — each needs its own — BLOCKS" 1 "$(run_case z14)"
expect "t01 m\${K}dir — an expansion inside the command word — the round-7 plant — BLOCKS" 1 "$(run_case t01)"
expect "t02 /bin/mk*r — a glob command word — BLOCKS" 1 "$(run_case t02)"
expect "t03 m{k,}dir — brace expansion — BLOCKS" 1 "$(run_case t03)"
expect "t04 a single-quoted 'm*dir' is a literal name — passes" 0 "$(run_case t04)"
expect "t05 \${spec%%:*} / \${spec##*:} are one word, not commands — passes" 0 "$(run_case t05)"
expect "t06 a [[ =~ ]] regex holding ]] and ?sh is not a command — passes" 0 "$(run_case t06)"
expect "t07 rc=\$? is an assignment, not a command — passes" 0 "$(run_case t07)"

print_results
