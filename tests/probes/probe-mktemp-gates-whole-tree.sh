#!/usr/bin/env bash
# probe-mktemp-gates-whole-tree.sh — every fixture allocation in tests/probes/**/*.sh is gated.
#
# The staged lint (scripts/verify-hook-patterns.sh, lint_probe_mktemp_gates) sees only lines a
# commit adds or rewrites, so an untouched file, a `--no-verify` commit or an edit to the rule
# itself could leave an ungated `x=$(mktemp …)` behind unseen. This probe runs the SAME
# per-file checker over every line of every tracked tests/probes/**/*.sh and requires zero
# violations. Two controls keep a zero from meaning "the checker read nothing": a synthetic
# ungated line must be flagged, and a real probe with its gate lines stripped must be flagged.
# Since 2026-09-26 the same holds for the builder rule (_builder_file_violations): a `$(fn …)`
# call of a function that runs mktemp, or an ungated `X=$(fn …)` of one that creates a
# directory, is a violation on every path — including branches this host SKIPs, which the
# daily traced audit cannot see — with the same two kinds of control.
#
# Backs docs/decisions.md "Probe mktemp residual gated" row (2026-09-25) and "Probe fixture
# builders blocked on every path" row (2026-09-26).
# SAFE_FOR_LIVE: yes   (reads tracked files and in-memory strings only; writes nothing)
# HERMETIC_TIER: yes   (~3 s: bash parses every probe once, 8 at a time — measured 2026-09-26)
set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO" || { echo "FAIL fixture setup: cannot cd to $REPO"; exit 1; }
PASS=0 FAIL=0
ok()  { echo "OK   $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; FAIL=$((FAIL + 1)); }

# lintfn <function> [args…] — calls a lint function in a CHILD bash that sources the gate
# (DHX_SKIP_SET_FLAG_LINT_TESTS=1 returns before any check runs — the seam
# tests/test-probe-mktemp-gate-lint.sh uses). A child, because the gate script runs
# `set -euo pipefail`: sourced here it would give this probe errexit (D-25 says no), and the
# first non-zero checker call would end the probe before it could say what failed.
lintfn() {
  DHX_SKIP_SET_FLAG_LINT_TESTS=1 bash -c 'source "$1/scripts/verify-hook-patterns.sh" || exit 97; shift; "$@"' _ "$REPO" "$@"
}
lintfn declare -F lint_probe_mktemp_gates_tree _mktemp_site_violations _builder_file_violations >/dev/null \
  || { echo "FAIL fixture setup: the mktemp lint functions are not defined by scripts/verify-hook-patterns.sh"; exit 1; }

# Control 1 — the checker flags an ungated assignment and passes a gated one.
src=$'t=$(mktemp -d)\ncd "$t"'
got=$(lintfn _mktemp_site_violations "$src" ALL)  # mkdir-gate: prints lint output, never a path
[[ "$got" == "1: t=\$(mktemp -d)" ]] && ok "control: an ungated t=\$(mktemp -d) is flagged" \
  || bad "control: an ungated assignment was not flagged" "got: [$got]"
src=$'t=$(mktemp -d)\n[[ -n "$t" && -d "$t" ]] || { echo "FAIL fixture setup: x"; exit 1; }'
got=$(lintfn _mktemp_site_violations "$src" ALL)  # mkdir-gate: prints lint output, never a path
[[ -z "$got" ]] && ok "control: the d865fff5 gate passes" || bad "control: a gated assignment was flagged" "got: [$got]"

# Control 2 — a REAL probe, gates stripped, is flagged (the checker handles real-world shapes).
REAL=tests/probes/probe-red-debt-pairing.sh
if [[ -f "$REAL" ]]; then
  stripped=$(grep -v 'FAIL fixture setup' "$REAL")
  n=$(lintfn _mktemp_site_violations "$stripped" ALL | grep -c . || true)  # mkdir-gate: prints lint output, never a path
  [[ "$n" -ge 1 ]] && ok "control: $REAL with its gate lines removed yields $n violation(s)" \
    || bad "control: stripping $REAL's gates produced no violation — the checker cannot see real probes"
else
  bad "control: $REAL is missing — pick another gated probe for this control"
fi

# Control 3 — the builder rule: an ungated X=$(mkdir-helper) is flagged, the gated one is not,
# and a REAL probe with its builder gates stripped is flagged.
FX=$'T=$(mktemp -d) || exit 1\nmkfx() { local d="$T/$1"; mkdir -p "$d"; printf "%s" "$d"; }\nX=$(mkfx a)'
src="$FX"$'\ncd "$X"'
got=$(lintfn _builder_file_violations synthetic "$src" "")  # mkdir-gate: prints lint output, never a path
[[ "$got" == "3: X=\$(mkfx a)  ["* ]] && ok "control: an ungated X=\$(mkdir-helper) is flagged" \
  || bad "control: an ungated builder site was not flagged" "got: [$got]"
src="$FX"$'\n[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: x"; exit 1; }'
got=$(lintfn _builder_file_violations synthetic "$src" "")  # mkdir-gate: prints lint output, never a path
[[ -z "$got" ]] && ok "control: the same site gated in the probe's shell passes" || bad "control: a gated builder site was flagged" "got: [$got]"
REAL2=tests/probes/probe-health-lane-scoping.sh
if [[ -f "$REAL2" ]]; then
  stripped=$(grep -v 'make_lane did not create a directory' "$REAL2")
  n=$(lintfn _builder_file_violations "$REAL2" "$stripped" "" | grep -c . || true)  # mkdir-gate: prints lint output, never a path
  [[ "$n" -ge 3 ]] && ok "control: $REAL2 with its builder gates removed yields $n violation(s)" \
    || bad "control: stripping $REAL2's builder gates produced $n violation(s), want >= 3 — the builder rule cannot see real probes"
else
  bad "control: $REAL2 is missing — pick another probe with a gated mkdir helper for this control"
fi

# The net — how many files the whole-tree path reads; a tiny number means a broken pathspec.
nfiles=$(git ls-files -- 'tests/probes/*.sh' | grep -c . || true)
[[ "$nfiles" -ge 100 ]] && ok "the whole-tree path covers $nfiles tracked tests/probes/**/*.sh files" \
  || bad "only $nfiles tracked tests/probes/**/*.sh files found — the pathspec or the checkout is wrong"

# The assertion.
out=$(lintfn lint_probe_mktemp_gates_tree); rc=$?  # mkdir-gate: prints lint output, never a path
if [[ "$rc" -eq 0 && -z "$out" ]]; then
  ok "zero ungated mktemp assignments and fixture-builder sites across tests/probes/**/*.sh"
else
  bad "ungated fixture allocations (gate each within 3 code lines with a test that stops; build mktemp fixtures with an out-var — tests/probes/README.md, \"Fixture setup is load-bearing\"):" \
    "${out:-<rc $rc with no output>}"
fi

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
