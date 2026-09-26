#!/bin/bash
# Probe: dhx-health-check.sh CLAUDE.md symlink-integrity detection (producer half).
# Runs the real SessionStart health-check in an isolated fake $HOME across four
# CLAUDE.md states and asserts the claude_md field it writes to health.json:
#   intact symlink -> ok          regular file       -> REAL_FILE
#   missing        -> MISSING      symlink->elsewhere -> WRONG_TARGET
#
# Pairs with the render half in probe-health-suffix.js (its claude_md cases assert
# the advisory tail token). Together they cover the brief's acceptance: a broken
# config symlink surfaces, an intact one stays silent.
#
# Backs docs/decisions.md 2026-06-15 "claude_md config-symlink integrity" row.
# Motivating incident: $HOME/.claude/CLAUDE.md silently became a regular file and
# drifted the dotfiles backup ~8 weeks undetected.
# Run: bash tests/probes/probe-claude-md-link-check.sh
#
# SAFE_FOR_LIVE: yes  (mktemp fake $HOME per case + HOME override; the script's
#   only writes/rm land under the fake $HOME/.cache/dhx — never touches live $HOME)
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$REPO/dhx/dhx-health-check.sh"

pass=0; fail=0
assert_eq() {
  local name="$1" got="$2" want="$3"
  if [[ "$got" == "$want" ]]; then
    echo "OK   $name -> claude_md=$got"
    pass=$((pass+1))
  else
    echo "FAIL $name"
    echo "     got:  claude_md=$got"
    echo "     want: claude_md=$want"
    fail=$((fail+1))
  fi
}

# Run dhx-health-check.sh in a fake $HOME whose ~/.claude/CLAUDE.md state is set up
# by $1 (a function receiving the fake-home path). The dotfiles canonical always
# exists; cases vary only the ~/.claude/CLAUDE.md side. Sets the claude_md field into the out-var $1.
# Out-var, never `x=$(run_case …)`: inside $( ) the gate below could not stop the probe
# (tests/probes/README.md, "Fixture setup is load-bearing").
run_case() {
  local _out="$1" setup="$2" home state
  home="$(mktemp -d)"
  [[ -n "$home" && -d "$home" ]] || { echo "FAIL fixture setup: mktemp -d failed for the fake HOME (TMPDIR='${TMPDIR-}')"; exit 1; }
  mkdir -p "$home/.claude" "$home/.cache/dhx" "$home/repos/dotfiles/claude"
  echo "canonical" > "$home/repos/dotfiles/claude/CLAUDE.md"
  "$setup" "$home"
  HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" \
    bash "$SCRIPT" <<<'{"session_id":"probe-claude-md"}' >/dev/null 2>&1
  state="$(jq -r '.claude_md // "ABSENT"' "$home/.cache/dhx/health.json" 2>/dev/null)"
  rm -rf "$home"
  printf -v "$_out" '%s' "$state"
}

setup_intact()   { ln -s "$1/repos/dotfiles/claude/CLAUDE.md" "$1/.claude/CLAUDE.md"; }
setup_realfile() { echo "drifted regular file" > "$1/.claude/CLAUDE.md"; }
setup_missing()  { : ; }   # leave ~/.claude/CLAUDE.md absent
setup_wrong()    { echo other > "$1/elsewhere.md"; ln -s "$1/elsewhere.md" "$1/.claude/CLAUDE.md"; }

run_case got setup_intact; assert_eq "intact symlink"          "$got" "ok"
run_case got setup_realfile; assert_eq "regular file (drifted)"  "$got" "REAL_FILE"
run_case got setup_missing; assert_eq "missing entirely"        "$got" "MISSING"
run_case got setup_wrong; assert_eq "symlink -> wrong target" "$got" "WRONG_TARGET"

echo
echo "PASS: $pass  FAIL: $fail"
exit $fail
