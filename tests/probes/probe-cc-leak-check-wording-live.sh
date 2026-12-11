#!/usr/bin/env bash
# probe-cc-leak-check-wording-live.sh
#
# The leak-check wording pin's committed baseline against the Claude Code build installed on this
# host. One cell, moved here on 2026-11-26 from probe-cc-leak-check-wording-pin.sh (its [14]): it
# compares the installed build with config/cc-leak-check-wording.txt, so a Claude Code update flips
# it with the repository unchanged, and in the hermetic tier that red held back delivery of every
# later commit until someone re-pinned (35 worker attempts on 9 days). The pin's behaviour on
# synthetic builds stays in probe-cc-leak-check-wording-pin.sh, in the hermetic tier.
#
# Backs: docs/decisions.md 2026-10-28 row (the leak-check CC-wording pin) and the 2026-11-26 row
# moving the installed-build cells out of the tier that blocks delivery.
#
# Cell:
#   [L1] the committed baseline matches the installed build — CLAUDE_CODE_EXECPATH when set, else
#        what ~/.local/bin/claude resolves to. A drift is exit 1 and an unreadable region exit 2;
#        both are red. No installed binary: a NOTE, not measured, not a pass.
#
# Where a red is cleared: re-fit or re-pin per HP-099 (docs/hook-patterns.md), then commit
# config/cc-leak-check-wording.txt — staging it runs this probe (check 8b), so the re-pin commit
# must be green. The operator sees the drift meanwhile through dhx/dhx-cc-wording-banner.sh, a
# SessionStart systemMessage every session until re-pinned.
#
# Run: bash tests/probes/probe-cc-leak-check-wording-live.sh
#
# SAFE_FOR_LIVE: yes   (reads the installed CC binary read-only against the committed baseline, with
#                       the pin's cache redirected under mktemp; no other reads, no writes)
# LIVE_RUNTIME: yes  (a Claude Code update flips it with the repo unchanged: red on 2.1.332 against
#                     the 2.1.330 baseline, 2026-11-26; tests/probes/LIVE_RUNTIME.md roster)
# LIVE_SUBJECT: config/cc-leak-check-wording.txt
# RUNTIME: ~5s (one uncached extraction of the installed build, 3-5 s)
#
# CC-STDERR-EXEMPT: no Claude Code process is invoked; the installed binary is read as bytes by
#   scripts/lib/cc-region-literals.js. Convention: tests/probes/README.md § "A classifier's INPUT is a
#   surface too".

set -uo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
PIN="$REPO/scripts/verify-cc-leak-check-wording.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/probe-lcwl.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT

PASSED=0 FAILED=0
ck() {  # <rc: 0 = pass> <label>
  if [ "$1" -eq 0 ]; then echo "OK   $2"; PASSED=$((PASSED + 1)); else echo "FAIL $2"; FAILED=$((FAILED + 1)); fi
}

BIN=""
for cand in "${CLAUDE_CODE_EXECPATH:-}" "$(readlink -f "$HOME/.local/bin/claude" 2>/dev/null)"; do
  [ -n "$cand" ] && [ -f "$cand" ] && [ -r "$cand" ] && { BIN=$cand; break; }
done
if [ -n "$BIN" ]; then
  out=$(CC_LCW_CACHE_DIR="$TMP/livecache" bash "$PIN" --binary "$BIN" 2>&1); rc=$?
  if [ "$rc" -eq 4 ]; then   # compiled ahead of time: nothing to compare (docs/decisions.md 2026-12-10)
    echo "SKIP [L1] $(basename "$BIN") is compiled ahead of time — the pin is not measured on it (not a pass)"
  else
    [ "$rc" -eq 0 ]; ck $? "[L1] the committed baseline matches the installed build $(basename "$BIN") (rc=$rc)${out:+ — $(head -1 <<<"$out")}"
  fi
else
  echo "NOTE no installed CC binary — live cell [L1] skipped (not measured, not a pass)"
fi

echo "---"
echo "$PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
