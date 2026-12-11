#!/usr/bin/env bash
# SUITE_TIMEOUT: 180  (46 s uncached over CC 2.1.327/329/330/332 at load ~75 on 32 cores, 2026-11-26;
#                      the monitor extracts every installed build at or past the baseline's)
#
# probe-cc-circuit-breakers-live.sh
#
# The circuit-breaker monitor's committed baseline against the Claude Code builds installed on this
# host. One cell, moved here on 2026-11-26 from probe-cc-circuit-breakers-wiring.sh (its section C):
# it compares the installed builds with config/cc-circuit-breakers.txt, so a Claude Code update flips
# it with the repository unchanged, and in the hermetic tier that red held back delivery of every
# later commit until someone re-pinned (42 worker attempts on 8 days). The monitor's wiring and its
# behaviour on synthetic executables stay in probe-cc-circuit-breakers-wiring.sh, in the hermetic tier.
#
# Backs: docs/decisions.md 2026-09-04 row (the circuit-breaker drift monitor) and the 2026-11-26 row
# moving the installed-build cells out of the tier that blocks delivery.
#
# Cell:
#   live monitor against the committed baseline — scripts/verify-cc-circuit-breakers.sh --no-cache over
#   ${CC_VERSIONS_DIR:-~/.local/share/claude/versions}. A drift is exit 1 and an EMPTY extraction exit
#   2; both are red. No installed build: a NOTE, not measured, not a pass.
#
# Where a red is cleared: read the drift, record the operator's acceptance in a docs/decisions.md row,
# then commit the re-cut config/cc-circuit-breakers.txt — staging it runs this probe (check 8b), so the
# re-pin commit must be green. Meanwhile the hourly posture watch's cc-circuit-breakers check
# (scripts/dhx-posture-watch.sh, 2026-11-26) sends the drift to the hub as an alert for the operator.
#
# Run: bash tests/probes/probe-cc-circuit-breakers-live.sh
#
# SAFE_FOR_LIVE: yes  (reads the installed executables read-only with the monitor's cache redirected
#                      under mktemp; no other reads, no writes)
# LIVE_RUNTIME: yes  (a Claude Code update flips it with the repo unchanged: red on 2.1.332 against
#                     the 2.1.330 baseline, 2026-11-26; tests/probes/LIVE_RUNTIME.md roster)
# LIVE_SUBJECT: config/cc-circuit-breakers.txt

set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
MON="$REPO/scripts/verify-cc-circuit-breakers.sh"

pass=0; fail=0
ok()  { echo "OK   $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }
ck()  { if [ "$1" -eq 0 ]; then ok "$2"; else bad "$2"; fi; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }

echo "--- the LIVE baseline still matches the installed builds (informational if none) ---"
if ls "${CC_VERSIONS_DIR:-$HOME/.local/share/claude/versions}"/* >/dev/null 2>&1; then
  out=$(CC_CB_CACHE_DIR="$TMP/livecache" bash "$MON" --no-cache 2>&1); rc=$?
  # Exit 4: every readable build matches and only builds compiled ahead of time went unread
  # (docs/decisions.md 2026-12-10). The readable builds pass; each compiled one is a named SKIP.
  [ $rc -eq 0 ] || [ $rc -eq 4 ]; ck $? "live monitor against the committed baseline: exit $rc${out:+ — $out}"
  [ $rc -ne 4 ] || printf '%s\n' "$out" | sed -n 's/^\[cc-circuit-breakers\] UNMEASURED on \([^ ]*\) .*/SKIP \1: compiled ahead of time, registry not measured/p'
else
  echo "NOTE no installed CC builds — live cell skipped"
fi

echo "---"
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
