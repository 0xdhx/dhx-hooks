#!/bin/bash
# Probe: dhx-health-check.sh settings-chain detection (producer half).
# Runs the real SessionStart health-check in an isolated fake $HOME across every
# ~/.claude/settings.json state and asserts the settings_chain field it writes to
# health.json:
#   intact symlink -> ok             regular file        -> REAL_FILE
#   absent         -> MISSING        symlink->elsewhere  -> WRONG_TARGET
#   dangling link  -> MISSING        self-loop link      -> MISSING
#   shared canonical absent          -> SHARED_MISSING
#
# Why dangling and self-loop read MISSING, not WRONG_TARGET: the branch is bare
# `! -e`, the same predicate order as the sibling claude_md block and as the repair
# side's classifier (skills scripts/lib/sym-core.sh _classify_config_symlink), so the
# detector and the repair agree on every input. Both relink either way.
#
# Pairs with the render half in probe-health-suffix.js (settings chain cases) and the
# skills round trip tests/probe-sym-repair-roundtrip-settings-chain.sh (plant -> repair
# -> this detector). Backs docs/decisions.md 2026-09-25 settings_chain MISSING row.
# Run: bash tests/probes/probe-settings-chain-check.sh
#   DHX_HEALTH_CHECK_SCRIPT=<path> points it at a candidate copy (it must live in dhx/,
#   because the script resolves scripts/lib/ relative to its own real path).
#
# SAFE_FOR_LIVE: yes  (mktemp fake $HOME per case + HOME/CLAUDE_CONFIG_DIR override; the
#   script's only writes/rm land under the fake $HOME/.cache/dhx — never touches live $HOME)
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="${DHX_HEALTH_CHECK_SCRIPT:-$REPO/dhx/dhx-health-check.sh}"

pass=0; fail=0
assert_eq() {
  local name="$1" got="$2" want="$3"
  if [[ "$got" == "$want" ]]; then
    echo "OK   $name -> settings_chain=$got"
    pass=$((pass+1))
  else
    echo "FAIL $name"
    echo "     got:  settings_chain=$got"
    echo "     want: settings_chain=$want"
    fail=$((fail+1))
  fi
}

# Run the health check in a fake $HOME whose settings state is set up by $1 (a function
# receiving the fake-home path). The shared canonical exists unless the setup removes it.
# Out-var, never `x=$(run_case …)`: inside $( ) the gate below could not stop the probe
# (tests/probes/README.md, "Fixture setup is load-bearing").
run_case() {
  local _out="$1" setup="$2" home state
  home="$(mktemp -d)"
  [[ -n "$home" && -d "$home" ]] || { echo "FAIL fixture setup: mktemp -d failed for the fake HOME (TMPDIR='${TMPDIR-}')"; exit 1; }
  mkdir -p "$home/.claude" "$home/.cache/dhx" "$home/.ccs/shared"
  echo '{"model":"canonical"}' > "$home/.ccs/shared/settings.json"
  "$setup" "$home"
  HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" \
    bash "$SCRIPT" <<<'{"session_id":"probe-settings-chain"}' >/dev/null 2>&1
  state="$(jq -r '.settings_chain // "ABSENT"' "$home/.cache/dhx/health.json" 2>/dev/null)"
  rm -rf "$home"
  printf -v "$_out" '%s' "$state"
}

setup_intact()   { ln -s "$1/.ccs/shared/settings.json" "$1/.claude/settings.json"; }
setup_absent()   { : ; }   # leave ~/.claude/settings.json absent
setup_dangling() { ln -s "$1/nowhere.json" "$1/.claude/settings.json"; }
setup_loop()     { ln -s "$1/.claude/settings.json" "$1/.claude/settings.json"; }
setup_realfile() { echo '{"model":"orphan"}' > "$1/.claude/settings.json"; }
setup_wrong()    { echo '{}' > "$1/elsewhere.json"; ln -s "$1/elsewhere.json" "$1/.claude/settings.json"; }
setup_shared()   { rm -f "$1/.ccs/shared/settings.json"; echo '{}' > "$1/.claude/settings.json"; }

run_case got setup_intact; assert_eq "intact symlink"            "$got" "ok"
run_case got setup_absent; assert_eq "absent entirely"           "$got" "MISSING"
run_case got setup_dangling; assert_eq "dangling symlink"          "$got" "MISSING"
run_case got setup_loop; assert_eq "self-loop symlink"         "$got" "MISSING"
run_case got setup_realfile; assert_eq "regular file"              "$got" "REAL_FILE"
run_case got setup_wrong; assert_eq "symlink -> wrong target"   "$got" "WRONG_TARGET"
run_case got setup_shared; assert_eq "shared canonical absent"   "$got" "SHARED_MISSING"

echo
echo "PASS: $pass  FAIL: $fail"
exit $fail
