#!/usr/bin/env bash
# probe-mktemp-gates-whole-tree.sh — every mktemp assignment in tests/probes/**/*.sh is gated.
#
# The staged lint (scripts/verify-hook-patterns.sh, lint_probe_mktemp_gates) sees only lines a
# commit adds or rewrites, so an untouched file, a `--no-verify` commit or an edit to the rule
# itself could leave an ungated `x=$(mktemp …)` behind unseen. This probe runs the SAME
# per-file checker over every line of every tracked tests/probes/**/*.sh and requires zero
# violations. Two controls keep a zero from meaning "the checker read nothing": a synthetic
# ungated line must be flagged, and a real probe with its gate lines stripped must be flagged.
#
# Backs docs/decisions.md "Probe mktemp residual gated" row (2026-09-25).
# SAFE_FOR_LIVE: yes   (reads tracked files and in-memory strings only; writes nothing)
# HERMETIC_TIER: yes   (grep-speed, ~1 s)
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
lintfn declare -F lint_probe_mktemp_gates_tree _mktemp_site_violations >/dev/null \
  || { echo "FAIL fixture setup: the mktemp lint functions are not defined by scripts/verify-hook-patterns.sh"; exit 1; }

# Control 1 — the checker flags an ungated assignment and passes a gated one.
got=$(lintfn _mktemp_site_violations $'t=$(mktemp -d)\ncd "$t"' ALL)
[[ "$got" == "1: t=\$(mktemp -d)" ]] && ok "control: an ungated t=\$(mktemp -d) is flagged" \
  || bad "control: an ungated assignment was not flagged" "got: [$got]"
got=$(lintfn _mktemp_site_violations $'t=$(mktemp -d)\n[[ -n "$t" && -d "$t" ]] || { echo "FAIL fixture setup: x"; exit 1; }' ALL)
[[ -z "$got" ]] && ok "control: the d865fff5 gate passes" || bad "control: a gated assignment was flagged" "got: [$got]"

# Control 2 — a REAL probe, gates stripped, is flagged (the checker handles real-world shapes).
REAL=tests/probes/probe-red-debt-pairing.sh
if [[ -f "$REAL" ]]; then
  stripped=$(grep -v 'FAIL fixture setup' "$REAL")
  n=$(lintfn _mktemp_site_violations "$stripped" ALL | grep -c . || true)
  [[ "$n" -ge 1 ]] && ok "control: $REAL with its gate lines removed yields $n violation(s)" \
    || bad "control: stripping $REAL's gates produced no violation — the checker cannot see real probes"
else
  bad "control: $REAL is missing — pick another gated probe for this control"
fi

# The net — how many files the whole-tree path reads; a tiny number means a broken pathspec.
nfiles=$(git ls-files -- 'tests/probes/*.sh' | grep -c . || true)
[[ "$nfiles" -ge 100 ]] && ok "the whole-tree path covers $nfiles tracked tests/probes/**/*.sh files" \
  || bad "only $nfiles tracked tests/probes/**/*.sh files found — the pathspec or the checkout is wrong"

# The assertion.
out=$(lintfn lint_probe_mktemp_gates_tree); rc=$?
if [[ "$rc" -eq 0 && -z "$out" ]]; then
  ok "zero ungated mktemp assignments across tests/probes/**/*.sh"
else
  bad "ungated mktemp assignments (gate each within 3 code lines with a test that stops — tests/probes/README.md, \"Fixture setup is load-bearing\"):" \
    "${out:-<rc $rc with no output>}"
fi

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
