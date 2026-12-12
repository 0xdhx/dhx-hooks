#!/bin/bash
# probe-run-probes-hostmem.sh
#
# SAFE_FOR_LIVE: yes  (mktemp REPO-shaped trees holding copies of scripts/run-probes.sh and
#                      dhx/dhx-cgroup-cap.sh; fixture probes only sleep, record their pid, or
#                      SIGTERM themselves; the earlyoom journal is a fixture command
#                      (RUN_PROBES_EARLYOOM_JOURNAL_CMD); never reads the real journal, never
#                      touches the live repo, ~/.claude, ~/.ccs or ~/.cache)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes
# RUNTIME: ~6s idle (six fixture runs, the longest a 1.2s probe)
#
# INVARIANT: run-probes.sh names a host memory-killer (earlyoom) kill and never changes a verdict
# (2026-10-31, operator ruling F4):
#   (a) a kill of a pid recorded in a probe's scope is named as that probe's, and the probe's own
#       verdict and the run's summary are unchanged (a probe that exited 0 still passes);
#   (b) a kill during a probe's run of a pid NOT recorded in its scope is reported as overlapping
#       and inconclusive, never as the probe's; its red stays red and the run still fails;
#   (c) an exit-143 probe with an unreadable journal reads inconclusive, red unchanged;
#   (d) an exit-143 probe with no kill on record reads inconclusive (the journal may lag);
#   (e) RUN_PROBES_HOSTMEM=off prints no [HOST-MEMORY] line;
#   (f) a clean run with an empty journal prints no [HOST-MEMORY] line (silent on the happy path).
#
# Backs: docs/decisions.md 2026-10-31 "run-probes names earlyoom kills"; incident
#        reports/2026-10-28-tier-mass-sigterm/README.md.
#
# DHX_PROBE_RUN_PROBES=<path> runs the cells against a candidate runner. Needs a host that can cap
# (systemd --user): pids are recorded from the probe's scope; uncapped, (a) and (b) have nothing to read.
#
# Run: bash tests/probes/probe-run-probes-hostmem.sh
#
# CC-STDERR-EXEMPT: spawns no Claude Code child; the copied runner's only CC call is
#   `claude --version 2>/dev/null`, and every capture is run-probes.sh output over fixture probes.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
RUNNER="${DHX_PROBE_RUN_PROBES:-$REPO_DIR/scripts/run-probes.sh}"
LIB="$REPO_DIR/dhx/dhx-cgroup-cap.sh"
PASS=0
FAIL=0
assert() {
  if [[ "$2" == "true" ]]; then echo "OK   $1"; PASS=$((PASS+1)); else echo "FAIL $1"; FAIL=$((FAIL+1)); fi
}
# Static command words only (the fixture-builder lint treats a function that runs "$@" as a builder).
tt() { if test "$@"; then echo true; else echo false; fi; }
tg() { if grep "$@"; then echo true; else echo false; fi; }
tc() { if cmp "$@"; then echo true; else echo false; fi; }

[[ -f "$RUNNER" ]] || { echo "FAIL fixture setup: runner $RUNNER missing"; exit 1; }
ROOT=$(mktemp -d -t probe-rp-hostmem.XXXXXX) || { echo "FAIL fixture setup: mktemp"; exit 1; }
[[ -n "$ROOT" && -d "$ROOT" ]] || { echo "FAIL fixture setup: mktemp"; exit 1; }
trap 'rm -rf "$ROOT"' EXIT
echo "0.10 0.10 0.10 1/100 1" > "$ROOT/loadavg"

# mkcase NAME — a REPO-shaped tree with the runner and the cap lib
mkcase() {
  local d="$ROOT/$1"
  mkdir -p "$d/scripts" "$d/dhx" "$d/tests/probes"
  cp "$RUNNER" "$d/scripts/run-probes.sh"
  { mkdir -p "$d/scripts/lib" && cp "$REPO_DIR/scripts/lib/probe-budget.sh" "$d/scripts/lib/"; } || { echo "FAIL fixture setup: cannot copy scripts/lib/probe-budget.sh"; exit 1; }
  cp "$LIB" "$d/dhx/dhx-cgroup-cap.sh"
  echo "$d"
}
# probe NAME BODY — a fixture probe tagged into the hermetic tier
probe() {
  printf '#!/bin/bash\n# SAFE_FOR_LIVE: yes\n# SUITE_TIMEOUT: 10\n%s\n' "$3" > "$1/tests/probes/$2"
}
runc() {   # runc DIR [env...] — run the copied runner; output to DIR/out, rc to DIR/rc
  local d="$1"; shift
  ( cd "$d" && env RUN_PROBES_LOADAVG_FILE="$ROOT/loadavg" RUN_PROBES_NPROC=4 "$@" \
      bash scripts/run-probes.sh --filter SAFE_FOR_LIVE=yes > "$d/out" 2>&1; echo $? > "$d/rc" )
}
# journal line in journalctl -o short-unix shape
JL='printf "%s.000000 host earlyoom[283]: sending SIGTERM to process %s uid 1000 \"bash\": badness 1000, VmRSS 3 MiB\n"'

# (a)-(d) read the annotation, and run-probes.sh samples scope pids and reads the journal only
# when it caps (HM_DIR is set under CAPPED=1 alone). It caps when its own gate passes:
# dhx_cgroup_available from the cap lib each case copies — `systemctl --user is-active
# default.target`, which needs a reachable user systemd manager. The memory controller showing
# in /sys does not prove that (a sandbox with an empty /run/user, measured 2026-12-12), so test
# exactly the runner's gate, on the same lib file. A lib that does not define it is a broken
# fixture. (e) and (f) assert silence and run either way.
bash -c '. "$1" 2>/dev/null && declare -F dhx_cgroup_available' _ "$LIB" >/dev/null 2>&1 \
  || { echo "FAIL fixture setup: $LIB does not define dhx_cgroup_available"; exit 1; }
CASES="e f"
if bash -c '. "$1" 2>/dev/null && dhx_cgroup_available' _ "$LIB" >/dev/null 2>&1; then
  CASES="a b c d e f"
else
  UM_EV=$(systemctl --user is-active default.target 2>&1 | head -1)
  echo "SKIP (a) (b) (c) (d): user systemd manager unavailable — the runner's cap gate dhx_cgroup_available fails, so it runs uncapped with no [HOST-MEMORY] sampling: systemctl --user is-active default.target: '${UM_EV:-no output}'; systemd-run: $(command -v systemd-run || echo missing)"
fi

if [[ "$CASES" == "a b c d e f" ]]; then
# (a) a recorded pid: named as the probe's, verdict unchanged
A=$(mkcase a)
[[ -n "$A" && -d "$A" ]] || { echo "FAIL fixture setup: mkcase a"; exit 1; }
probe "$A" probe-own.sh "echo \$\$ > '$A/pid'; sleep 1.2; exit 0"
runc "$A" RUN_PROBES_EARLYOOM_JOURNAL_CMD="$JL \"\$(date +%s)\" \"\$(cat '$A/pid')\""
assert "(a) the kill of a recorded pid is named as the probe's" \
  "$(tg -q '^\[HOST-MEMORY\] probe-own.sh — earlyoom SIGTERMed 1 of its processes (pid '"$(cat "$A/pid" 2>/dev/null)"')' "$A/out")"
assert "(a) the verdict is unchanged: 1 passed, 0 failed, rc 0" \
  "$(tt "$(cat "$A/rc")" = 0 -a -n "$(grep '^Probes: 1 passed, 0 failed' "$A/out")")"

# (b) an unrecorded pid during the run: overlapping, inconclusive, red stays red
B=$(mkcase b)
[[ -n "$B" && -d "$B" ]] || { echo "FAIL fixture setup: mkcase b"; exit 1; }
probe "$B" probe-red.sh 'sleep 1.2; kill -TERM $$'
runc "$B" RUN_PROBES_EARLYOOM_JOURNAL_CMD="$JL \"\$(( \$(date +%s) - 1 ))\" 999999"
assert "(b) an unrecorded pid is reported as overlapping and inconclusive" \
  "$(tg -q '^\[HOST-MEMORY\] probe-red.sh — earlyoom sent 1 SIGTERM(s) during its run to pid(s) not recorded in its scope (999999).*inconclusive' "$B/out")"
assert "(b) the red stays red: 0 passed, 1 failed, rc non-zero, named in red:" \
  "$(tt "$(cat "$B/rc")" != 0 -a -n "$(grep '^Probes: 0 passed, 1 failed' "$B/out")" -a -n "$(grep '^  red: probe-red.sh' "$B/out")")"

# (c) unreadable journal + exit 143
C=$(mkcase c)
[[ -n "$C" && -d "$C" ]] || { echo "FAIL fixture setup: mkcase c"; exit 1; }
probe "$C" probe-red.sh 'kill -TERM $$'
runc "$C" RUN_PROBES_EARLYOOM_JOURNAL_CMD='exit 5'
assert "(c) an unreadable journal reads inconclusive for an exit-143 probe" \
  "$(tg -q "^\[HOST-MEMORY\] probe-red.sh — exited 143 and earlyoom's journal could not be read (exit 5)" "$C/out")"
assert "(c) the red stays red" "$(tt "$(cat "$C/rc")" != 0 -a -n "$(grep '^Probes: 0 passed, 1 failed' "$C/out")")"

# (d) empty journal + exit 143
D=$(mkcase d)
[[ -n "$D" && -d "$D" ]] || { echo "FAIL fixture setup: mkcase d"; exit 1; }
probe "$D" probe-red.sh 'kill -TERM $$'
runc "$D" RUN_PROBES_EARLYOOM_JOURNAL_CMD='true'
assert "(d) no kill on record reads inconclusive for an exit-143 probe" \
  "$(tg -q "^\[HOST-MEMORY\] probe-red.sh — exited 143 and earlyoom's journal shows no kill in its run" "$D/out")"

fi

# (e) disabled
E=$(mkcase e)
[[ -n "$E" && -d "$E" ]] || { echo "FAIL fixture setup: mkcase e"; exit 1; }
probe "$E" probe-red.sh 'kill -TERM $$'
runc "$E" RUN_PROBES_HOSTMEM=off RUN_PROBES_EARLYOOM_JOURNAL_CMD='true'
assert "(e) RUN_PROBES_HOSTMEM=off prints no [HOST-MEMORY] line" "$(tt -z "$(grep '^\[HOST-MEMORY\]' "$E/out")")"

# (f) happy path is silent
F=$(mkcase f)
[[ -n "$F" && -d "$F" ]] || { echo "FAIL fixture setup: mkcase f"; exit 1; }
probe "$F" probe-ok.sh 'exit 0'
runc "$F" RUN_PROBES_EARLYOOM_JOURNAL_CMD='true'
assert "(f) a clean run with an empty journal prints no [HOST-MEMORY] line" \
  "$(tt -z "$(grep '^\[HOST-MEMORY\]' "$F/out")" -a "$(cat "$F/rc")" = 0)"
assert "(f) and no annotation machinery noise (no awk: or hm_ line) on any case" \
  "$(tt -z "$(for c in $CASES; do cat "$ROOT/$c/out"; done | grep -E '^awk:|hm_(sample|report)')")"

if [[ "$FAIL" -ne 0 ]]; then
  for c in $CASES; do echo "--- case $c (rc=$(cat "$ROOT/$c/rc" 2>/dev/null)):"; sed 's/^/     /' "$ROOT/$c/out" 2>/dev/null | grep -v '^     ---$'; done
fi
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
