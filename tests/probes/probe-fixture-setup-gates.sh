#!/usr/bin/env bash
# probe-fixture-setup-gates.sh
#
# SAFE_FOR_LIVE: yes  (every probe under test runs from the root of a throwaway
#                      `git clone --shared` under mktemp, never the live tree; the
#                      clone is snapshotted and diffed around each run)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (one local clone + 12 probes that stop at their first gate; ~10s)
# SUITE_TIMEOUT: 120
#
# INVARIANT: a probe whose temp-dir setup fails STOPS, naming the fixture, and leaves
# the repo it runs from byte-identical — HEAD, refs, local git config, index, worktree
# and untracked files.
#
# Why this exists. Most probes run `set -uo pipefail` without `-e`, so a failed
# `x=$(mktemp -d)` leaves x empty and execution continues: `cd ""` stays put and
# `git -C ""` means the current directory. The pre-commit tier runs from the repo root,
# so on a host whose /tmp is read-only or whose per-lane TMPDIR vanished, these probes
# committed peer work on main, set a probe git identity, or ran a real npm install
# (reproduced 2026-09-25 on dirty clones — .planning/backlog/shipped/
# 2026-09-25-probe-unchecked-fixture-setup-writes-to-the-real-repo.md). The fix is a
# setup gate in each probe (the d865fff5 shape) and, for fixtures built by a function,
# an OUT-VAR builder: `sandbox T` instead of `T=$(sandbox)`, because an `exit 1` inside
# $( ) stops only the subshell. This probe is what keeps those gates from regressing —
# e.g. someone reverting one builder to the $( ) form.
#
# Two triggers, because probes reach two roots:
#   A  TMPDIR points at a missing dir (the vanished-lane case). Probes that hardcode a
#      literal /tmp template are unaffected by it and run normally — they must still
#      leave the clone identical, and they are not required to print a gate line.
#   B  / read-only, /tmp included, only the clone writable (bwrap, --unshare-pid so the
#      kernel reaps anything spawned). Every probe must stop at a gate. Where bwrap is
#      absent or cannot create a namespace, B is recorded as SKIP, never PASS.
#
# The runner-level twin of this guard is scripts/run-probes.sh's temp-dir preflight
# (cells P1-P3 in probe-run-probes-convention-a.sh); it covers the tier, this covers
# each probe on its own (a hand run, or a root that fails after the preflight).
#
# Run: bash tests/probes/probe-fixture-setup-gates.sh
set -uo pipefail
# AC-2 (load brief): hang-guard timeouts whose expiry fails a cell scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
_T60=$(probe_scaled 60)

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASS=0; FAIL=0; SKIP=0
ok()  { echo "OK   $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; FAIL=$((FAIL+1)); }

# The hazard set: every SAFE_FOR_LIVE: yes probe the 2026-09-25 sweep reproduced writing
# into the repo. The two SAFE_FOR_LIVE: no members (probe-agent-leak-check.sh,
# probe-agent-registry-session-start-cached.sh) are gated too but are never run from here.
PROBES=(
  probe-red-debt-pairing.sh probe-red-commit-attribution.sh
  probe-gate-rename-visibility.sh probe-backlog-vocab-check.sh probe-stale-worktree-sweep.sh
  probe-conclusion-taxonomy.sh probe-multi-cc-validator-decoupling.sh probe-run-probes-convention-a.sh
  probe-test-gate-phase-aware.sh probe-milestone-close-vocab-parity.sh probe-pkg-install-filter.sh
)
# Hardcode a literal /tmp template, so trigger A does not reach them (see header).
TMP_LITERAL=" probe-test-gate-phase-aware.sh probe-milestone-close-vocab-parity.sh "

ROOT=$(mktemp -d)
[[ -n "$ROOT" && -d "$ROOT" ]] || { echo "FAIL fixture setup: mktemp -d failed (TMPDIR='${TMPDIR-}') — no scratch clone can be built"; exit 1; }
trap 'rm -rf "$ROOT"' EXIT
C="$ROOT/clone"

# A pre-commit hook exports GIT_DIR/GIT_INDEX_FILE; left set, the clone and every git
# read below would operate on the REAL repo. Same scrub as run-probes.sh.
unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX

git clone -q --shared "$REPO" "$C" 2>/dev/null
[[ "$(git -C "$C" rev-parse --show-toplevel 2>/dev/null)" == "$(cd "$C" 2>/dev/null && pwd -P)" ]] \
  || { echo "FAIL fixture setup: scratch clone $C did not build"; exit 1; }
# Test the WORKING-TREE copies (what is about to be committed), not the clone's HEAD.
for p in "${PROBES[@]}"; do
  cp "$REPO/tests/probes/$p" "$C/tests/probes/$p" || { echo "FAIL fixture setup: cannot overlay $p"; exit 1; }
done
cp "$REPO/scripts/run-probes.sh" "$C/scripts/run-probes.sh" || { echo "FAIL fixture setup: cannot overlay run-probes.sh"; exit 1; }
{ mkdir -p "$C/scripts/lib" && cp "$REPO/scripts/lib/probe-budget.sh" "$C/scripts/lib/"; } || { echo "FAIL fixture setup: cannot copy scripts/lib/probe-budget.sh"; exit 1; }
# Peer work of every kind a sweep can take: unstaged edit, staged edit, staged new file,
# untracked file.
echo "peer unstaged edit" >> "$C/docs/backlog.md"
echo "peer staged edit" >> "$C/docs/troubleshooting.md"; git -C "$C" add docs/troubleshooting.md
echo "peer staged new" > "$C/peer-staged.txt"; git -C "$C" add peer-staged.txt
echo "peer untracked" > "$C/peer-untracked.txt"
[[ "$(git -C "$C" status --porcelain | wc -l)" -ge 4 ]] || { echo "FAIL fixture setup: peer work did not stage in the clone"; exit 1; }

snap() {
  echo "== HEAD";      git -C "$C" rev-parse HEAD
  echo "== REFS";      git -C "$C" for-each-ref --format='%(refname) %(objectname)'
  echo "== CONFIG";    git -C "$C" config --local --list
  echo "== STATUS";    git -C "$C" status --porcelain=v1 --untracked-files=all
  echo "== CACHED";    git -C "$C" diff --cached
  echo "== WORKTREE";  git -C "$C" diff
  echo "== UNTRACKED"; ( cd "$C" && git ls-files -o --exclude-standard -z | xargs -0 -r sha256sum )
}

# check_run <trigger> <probe> <rc> <out> <before> <after>
check_run() {
  local trig="$1" p="$2" rc="$3" out="$4" before="$5" after="$6" need_gate=yes
  if [[ "$before" == "$after" ]]; then ok "[$trig] $p leaves the repo it runs from byte-identical"
  else bad "[$trig] $p CHANGED the repo it runs from" "$(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | head -12)"; fi
  [[ "$trig" == A && "$TMP_LITERAL" == *" $p "* ]] && need_gate=no
  if [[ "$need_gate" == yes ]]; then
    if [[ "$rc" -ne 0 ]] && grep -q 'FAIL fixture setup' <<<"$out"; then ok "[$trig] $p stops with a named fixture-setup FAIL (rc=$rc)"
    else bad "[$trig] $p did not stop at a fixture-setup gate (rc=$rc)" "$(tail -4 <<<"$out")"; fi
  fi
}

echo "=== trigger A: TMPDIR points at a missing dir ==="
for p in "${PROBES[@]}"; do
  before=$(snap)
  out=$(cd "$C" && TMPDIR="$ROOT/no-such-dir" timeout "$_T60" bash "tests/probes/$p" 2>&1); rc=$?
  check_run A "$p" "$rc" "$out" "$before" "$(snap)"
done

echo "=== trigger B: / read-only, /tmp included; only the clone writable ==="
# ONE flag set for the capability check and every run. They used to differ (the check omitted
# --unshare-net), so where bwrap can run but cannot build a network namespace — a sandbox that
# denies NETLINK_ROUTE, e.g. the codex reviewer's — the check passed and all 12 runs died before
# their probe started, reading as 12 false FAILs (close review round 1, 2026-09-25).
BW=(bwrap --unshare-pid --die-with-parent --unshare-net --ro-bind / / --dev /dev --proc /proc)
if command -v bwrap >/dev/null 2>&1 && "${BW[@]}" true 2>/dev/null; then
  for p in "${PROBES[@]}"; do
    before=$(snap)
    out=$("${BW[@]}" --bind "$C" "$C" --unsetenv TMPDIR --chdir "$C" timeout "$_T60" bash "tests/probes/$p" 2>&1); rc=$?
    check_run B "$p" "$rc" "$out" "$before" "$(snap)"
  done
else
  echo "SKIP trigger B: bwrap unavailable, or cannot create its pid/net namespaces here — the read-only-/tmp trigger is unverified on this run"
  SKIP=$((SKIP+1))
fi

echo
echo "$PASS passed, $FAIL failed, $SKIP skipped"
[[ "$FAIL" -eq 0 ]]
