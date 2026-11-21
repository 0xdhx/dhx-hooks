#!/usr/bin/env bash
# SAFE_FOR_LIVE: yes  (read-only grep of the in-repo dispatcher; behavioral smoke
#   runs the guard with CC_* override seams pointed at a mktemp sandbox — never
#   reads or writes live ~/.local/bin/claude or ~/.ccs/shared/cc-pinned-version)
#
# The fleet CC version-LOCK guard (cross-repo scripts/fleet/cc-version-guard.sh,
# provisioned as ~/.claude/dhx-tools/cc-version-guard.sh). From 2026-06-02 the hooks
# dispatcher ran it at every session start; since 2026-11-21 (design note F7) it does
# not, and the pin runbook (cross-repo docs/ccs/auto-update-suppression-coupling.md)
# runs it by hand when deliberately pinning or repairing drift.
#
# Two assertion groups:
#   A. NOT WIRED (unconditional): no non-comment dispatcher line names the guard;
#      control: the same grep finds the sibling cc-version-observer line.
#   B. BEHAVIORAL SMOKE (conditional — runs only when the installed guard at
#      ~/.claude/dhx-tools/cc-version-guard.sh is present & executable): T1 on-pin
#      silent no-op, T2 drift->repoint, T3 missing-pinned-binary WARNING+no-crash,
#      T4 missing lock-file silent. Sandboxed via CC_PINNED_VERSION_FILE /
#      CC_BIN_LINK / CC_VERSIONS_DIR seams. Skipped (not failed) when the guard
#      isn't provisioned, so the probe stays green in a fresh hooks clone with no
#      cross-repo checkout — matching the dispatcher's own [ -e ] graceful no-op.
#
# Backs docs/decisions.md 2026-06-02 "cc-version-guard SessionStart wiring
# (dhx-tools indirection)" row and the 2026-11-21 F6-F8 row that removed it.
# Run: bash tests/probes/probe-cc-version-guard-wiring.sh

#
# CC-STDERR-EXEMPT: spawns no Claude Code child. `$SB/bin/claude` is a symlink
#   PASSED to the dhx guard as CC_BIN_LINK and never executed; the classified
#   string is `$SB/err`, the guard script's own stderr, captured from
#   `bash "$INSTALLED_GUARD" < /dev/null 2>"$SB/err"`.
#   Convention: tests/probes/README.md § "A classifier's INPUT is a surface too".
#

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DISPATCHER="$REPO_ROOT/dhx-plugin/plugins/dhx/hooks/session-start.sh"
INSTALLED_GUARD="$HOME/.claude/dhx-tools/cc-version-guard.sh"

PASS=0
FAIL=0
check() {
  local name="$1" cond="$2"
  if [ "$cond" = "ok" ]; then echo "OK   $name"; PASS=$((PASS + 1))
  else echo "FAIL $name${3:+ ($3)}"; FAIL=$((FAIL + 1)); fi
}

echo "=== A. The dispatcher no longer runs the guard (design note F7, 2026-11-21) ==="

if [ ! -f "$DISPATCHER" ]; then
  check "dispatcher present at $DISPATCHER" "fail" "file missing"
  echo "---"; echo "$PASS passed, $FAIL failed"; exit 1
fi

# Any non-comment line naming the guard is an invocation that came back.
GUARD_LINE=$(grep -nE 'cc-version-guard' "$DISPATCHER" | grep -v '^[0-9]*:[[:space:]]*#' || true)
[ -z "$GUARD_LINE" ] && check "dispatcher does not invoke cc-version-guard.sh (it is run by hand when pinning)" ok \
  || check "dispatcher does not invoke cc-version-guard.sh (it is run by hand when pinning)" "fail" "$GUARD_LINE"
# Positive control: the same grep finds the sibling observer's live invocation, so an absence
# above is not a pattern that can never match.
OBS_LINE=$(grep -nE 'cc-version-observer' "$DISPATCHER" | grep -v '^[0-9]*:[[:space:]]*#' || true)
[ -n "$OBS_LINE" ] \
  && check "control: the same grep finds the cc-version-observer invocation" ok \
  || check "control: the same grep finds the cc-version-observer invocation" "fail"

echo "=== B. Behavioral smoke via override seams (sandboxed) ==="

# Resolve the installed guard the pin runbook runs by hand. Skip the behavioral group
# (not fail) when cross-repo hasn't provisioned the symlink — mirrors the
# dispatcher's old [ -e ] graceful no-op so the probe is green in a bare hooks clone.
if [ ! -e "$INSTALLED_GUARD" ] || [ ! -x "$(readlink -f "$INSTALLED_GUARD" 2>/dev/null)" ]; then
  echo "SKIP behavioral smoke — $INSTALLED_GUARD not provisioned (run cross-repo install-dhx-tools.sh)"
else
  SB=$(mktemp -d)
  [[ -n "$SB" && -d "$SB" ]] || { echo "FAIL fixture setup: mktemp -d failed for SB (TMPDIR='${TMPDIR-}')"; exit 1; }
  trap 'rm -rf "$SB"' EXIT
  mkdir -p "$SB/versions" "$SB/bin"
  printf '#!/bin/sh\necho 2.1.159\n' > "$SB/versions/2.1.159"; chmod +x "$SB/versions/2.1.159"
  printf '#!/bin/sh\necho 2.1.153\n' > "$SB/versions/2.1.153"; chmod +x "$SB/versions/2.1.153"
  LOCK="$SB/cc-pinned-version"; LINK="$SB/bin/claude"; VDIR="$SB/versions"
  run_guard() {
    CC_PINNED_VERSION_FILE="$LOCK" CC_BIN_LINK="$LINK" CC_VERSIONS_DIR="$VDIR" \
      bash "$INSTALLED_GUARD" < /dev/null 2>"$SB/err"; echo "$?"
  }

  # T1: on-pin -> silent no-op, exit 0, link unchanged
  echo 2.1.159 > "$LOCK"; ln -sfn "$VDIR/2.1.159" "$LINK"
  rc=$(run_guard); errsz=$(wc -c < "$SB/err")
  [ "$rc" = "0" ] && [ "$errsz" -eq 0 ] && [ "$(basename "$(readlink "$LINK")")" = "2.1.159" ] \
    && check "[T1] on-pin -> silent no-op (rc=0, no stderr, link unchanged)" ok \
    || check "[T1] on-pin -> silent no-op (rc=0, no stderr, link unchanged)" "fail" "rc=$rc errsz=$errsz link=$(basename "$(readlink "$LINK")")"

  # T2: drift -> repoint to pinned, exit 0, stderr advisory present
  echo 2.1.159 > "$LOCK"; ln -sfn "$VDIR/2.1.153" "$LINK"
  rc=$(run_guard)
  [ "$rc" = "0" ] && [ "$(basename "$(readlink "$LINK")")" = "2.1.159" ] && grep -q 'repointed' "$SB/err" \
    && check "[T2] drift -> repoint to pinned (rc=0, link=2.1.159, stderr advisory)" ok \
    || check "[T2] drift -> repoint to pinned (rc=0, link=2.1.159, stderr advisory)" "fail" "rc=$rc link=$(basename "$(readlink "$LINK")")"

  # T3: drift but pinned binary missing -> WARNING, no crash (rc=0), link unchanged
  echo 2.1.999 > "$LOCK"; ln -sfn "$VDIR/2.1.153" "$LINK"
  rc=$(run_guard)
  [ "$rc" = "0" ] && [ "$(basename "$(readlink "$LINK")")" = "2.1.153" ] && grep -q 'WARNING' "$SB/err" \
    && check "[T3] missing pinned binary -> WARNING, fail-open (rc=0), link unchanged" ok \
    || check "[T3] missing pinned binary -> WARNING, fail-open (rc=0), link unchanged" "fail" "rc=$rc link=$(basename "$(readlink "$LINK")")"

  # T4: no lock file -> exit 0, silent, link unchanged
  rm -f "$LOCK"; ln -sfn "$VDIR/2.1.153" "$LINK"
  rc=$(run_guard); errsz=$(wc -c < "$SB/err")
  [ "$rc" = "0" ] && [ "$errsz" -eq 0 ] \
    && check "[T4] missing lock file -> exit 0 silent" ok \
    || check "[T4] missing lock file -> exit 0 silent" "fail" "rc=$rc errsz=$errsz"
fi

echo "---"
echo "$PASS passed, $FAIL failed"
exit $((FAIL > 0 ? 1 : 0))
