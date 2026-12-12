#!/bin/bash
# probe-run-probes-load-budget.sh
#
# SAFE_FOR_LIVE: yes  (fully mktemp-isolated; copies run-probes.sh into tmp
#                      REPO-shaped trees; the load source is an injected fixture
#                      file, never the box's /proc/loadavg; never touches the live
#                      repo, ~/.claude, or ~/.cache/dhx)
# RUNTIME: ~10s idle (seven cases run in parallel; the longest sleeps 8s)
#
# INVARIANT: scripts/run-probes.sh extends a probe's budget past its declared
# deadline D only while the box is oversubscribed, and never past BUDGET_CAP x D:
#   - idle (L <= cores / 2, the load line since 2026-10-31): f = 1, the probe dies at D, and the [BUDGET] / [TIMED OUT]
#     lines are byte-for-byte the pre-2026-10-11 shapes (no "effective" anywhere);
#   - L = max(load1, running count), sampled AT THE DEADLINE: f = L / (cores / 2), and
#     the effective budget E = ceil(D * f), so a probe slower than D but faster
#     than E passes;
#   - it re-samples at E and extends again if load rose meanwhile (monotone);
#   - f is capped at 4: a still-running probe dies at 4 x D whatever the load;
#   - every extension prints declared, effective and the load figures that
#     produced it, as a percentage of the DECLARED budget;
#   - a probe that finishes before D never samples and prints nothing new;
#   - an unreadable load source reads as idle (fails toward the declared budget);
#   - the line is HALF the cores (2026-10-31, operator ruling F6): load 6 on 8 cores
#     extends (case H), which the pre-2026-10-31 rule (line = cores) did not;
#   - each probe starts with DHX_PROBE_LOAD_FACTOR = f sampled at its launch (case I),
#     the reading AC-2's in-probe timing cells scale by.
#
# Backs: docs/decisions.md 2026-10-11 "run-probes.sh load-aware deadline extension"
#        reports/2026-10-10-probe-tier-load-census/runner-design.md
#
# Method (black-box, the REAL loop): each case is a mktemp REPO-shaped sandbox
# holding a copy of scripts/run-probes.sh and one fixture probe that sleeps.
# RUN_PROBES_LOADAVG_FILE / RUN_PROBES_NPROC are the runner's test seams; their
# setters are this probe, the idle pin in probe-run-probes-convention-a.sh and the
# idle pin in probe-run-probes-bounds.sh (which also sets RUN_PROBES_KILL_GRACE).
# These fixture trees copy no dhx/, so the runner takes its uncapped path here: one
# [WARN] line, no memory cap, unchanged timing. Cases A and B are a mutation pair:
# identical body and budget, only the injected load differs, opposite outcome.
# DHX_PROBE_RUN_PROBES=<path> runs the cases against a candidate runner instead
# of the live one (the live-script rule in AGENTS.md: probe the scratch copy
# before the mv).
#
# Run: bash tests/probes/probe-run-probes-load-budget.sh
#
# CC-STDERR-EXEMPT: spawns no Claude Code child. Every capture is
#   `bash scripts/run-probes.sh` over mktemp fixture probes that only sleep.
#   Measured 2026-10-11: no `claude -p` in this file.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER="${DHX_PROBE_RUN_PROBES:-$SCRIPT_DIR/../../scripts/run-probes.sh}"
# shellcheck source=tests/probes/lib/load-factor.sh
. "$SCRIPT_DIR/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
PASS=0
FAIL=0

assert() {
  local name="$1" cond="$2"
  if [[ "$cond" == "true" ]]; then
    echo "OK   $name"; PASS=$((PASS+1))
  else
    echo "FAIL $name"; FAIL=$((FAIL+1))
  fi
}

ROOT=$(mktemp -d)
[[ -n "$ROOT" && -d "$ROOT" ]] || { echo "FAIL fixture setup: mktemp -d failed (TMPDIR='${TMPDIR-}') — the cases would run run-probes.sh from the real repo"; exit 1; }
trap 'rm -rf "$ROOT"' EXIT

# start_case <name> <loadavg-line|ABSENT> <tagline> <body>
# Builds $ROOT/<name>/ as a REPO-shaped tree and starts the runner on it in the
# background with 8 injected cores (load line 4). Writes out, rc and elapsed beside it.
start_case() {
  local name="$1" load="$2" tagline="$3" body="$4" t="$ROOT/$1"
  mkdir -p "$t/scripts" "$t/tests/probes"
  cp "$RUNNER" "$t/scripts/run-probes.sh" || { echo "FAIL fixture setup: cannot copy $RUNNER (case $name)"; exit 1; }
  { mkdir -p "$t/scripts/lib" && cp "$SCRIPT_DIR/../../scripts/lib/probe-budget.sh" "$t/scripts/lib/"; } || { echo "FAIL fixture setup: cannot copy scripts/lib/probe-budget.sh"; exit 1; }
  if [[ "$load" == ABSENT ]]; then
    : # the seam points at a file that does not exist
  else
    printf '%s\n' "$load" > "$t/loadavg"
  fi
  { echo '#!/usr/bin/env bash'
    echo '# SAFE_FOR_LIVE: yes'
    [[ -n "$tagline" ]] && echo "$tagline"
    printf '%s\n' "$body"
  } > "$t/tests/probes/probe-fixture-$name.sh"
  (
    s=$(date +%s)
    RUN_PROBES_LOADAVG_FILE="$t/loadavg" RUN_PROBES_NPROC=8 \
      bash "$t/scripts/run-probes.sh" > "$t/out" 2>&1
    echo $? > "$t/rc"
    echo $(( $(date +%s) - s )) > "$t/elapsed"
  ) &
}

# A — idle: load 1 on 8 cores (line 4). D=4, body sleeps 6 -> killed at D, legacy lines.
start_case idle   '1.00 1.00 1.00 1/500 9'   '# SUITE_TIMEOUT: 4' 'sleep 6'
# B — the mutation twin of A: load1 10 on 8 cores, f=10/4=2.50, E=10 -> the same body passes.
start_case scale  '10.00 1.00 1.00 2/500 9'  '# SUITE_TIMEOUT: 4' 'sleep 6'
# C — the running count dominates load1 (lag cover): running 12 -> f=3.00, E=6.
start_case running '1.00 1.00 1.00 12/500 9' '# SUITE_TIMEOUT: 2' 'sleep 3'
# D — cap: load1 400 -> f=100 capped to 4.00, E=8; the body would sleep 30.
start_case cap    '400.00 1.00 1.00 3/500 9' '# SUITE_TIMEOUT: 2' 'sleep 30'
# E — re-sample: f=1.50 at D=4 (E=6); the probe raises load to f=3.00 at 5s, so
#     the re-read at 6s extends to E=12 and the 8s body passes. Without the
#     re-read it would die at 6.
start_case resample '6.00 1.00 1.00 1/500 9' '# SUITE_TIMEOUT: 4' \
  "sleep 5; printf '12.00 1.00 1.00 1/500 9\n' > \"$ROOT/resample/loadavg\"; sleep 3"
# F — fast probe under heavy load: finishes before D, so no sample and no line.
start_case fast   '400.00 1.00 1.00 3/500 9' '' 'exit 0'
# G — unreadable load source: reads as idle, D=2, killed at D with legacy lines.
start_case absent ABSENT                     '# SUITE_TIMEOUT: 2' 'sleep 6'
# H — below the cores: load 6 on 8 cores. The old line (cores) gave f=1 and killed this
#     at D=4; the half-core line gives f=1.50, E=6, and the 5s body passes.
start_case subline '6.00 1.00 1.00 1/500 9'  '# SUITE_TIMEOUT: 4' 'sleep 5'
# I — the launch-time factor reaches the probe: load1 12 on 8 cores -> f=3.00.
start_case factor '12.00 1.00 1.00 1/500 9'  '' 'echo "LF=${DHX_PROBE_LOAD_FACTOR:-unset}"'
wait

out()  { cat "$ROOT/$1/out" 2>/dev/null; }
rc()   { cat "$ROOT/$1/rc" 2>/dev/null; }
secs() { cat "$ROOT/$1/elapsed" 2>/dev/null || echo 999; }

# Elapsed windows. The runner under test reads the injected loadavg, so every budget it applies (D, E,
# the 4x cap) is fixed and its arithmetic is asserted literally; real host load only lengthens the
# probe's own run past its body. So each window keeps its LOWER end (the body, or the kill point) and
# scales only the slack above it, by this run's load factor, capped one second below the next value
# that would mean something else (the effective deadline E, or the body's natural exit). The runner's
# [BUDGET] figures are whole seconds (date +%s) and pct = elapsed * 100 / D, so a window is written as
# the explicit list of seconds and the list of the percentages they produce.
# _win LO SLACK CAP → "LO..HI" with HI = min(LO + ceil(SLACK * f), CAP)
_win() { local hi=$(( $1 + $(probe_scaled "$2") )); (( hi > $3 )) && hi=$3; echo "$1 $hi"; }
# _alt LO HI → (LO|LO+1|…|HI)   _palt LO HI D → (pct of LO|…|pct of HI)
_alt()  { local i o=; for (( i = $1; i <= $2; i++ )); do o+="${o:+|}$i"; done; echo "($o)"; }
_palt() { local i o=; for (( i = $1; i <= $2; i++ )); do o+="${o:+|}$(( i * 100 / $3 ))"; done; echo "($o)"; }
# A (killed at D=4, body exits at 6) and H (body 5, E=6) keep their LOWER end only (tier-load AC-2,
#   2026-11-02: their fixed upper ends were refuted as neither scaled nor load-independent). A lower bound
#   is only helped by load. What the upper ends stood for is asserted load-independently beside them: A's
#   kill by its [TIMED OUT] line and non-zero rc (a body left to its natural exit prints neither), H's pass
#   by "1 passed, 0 failed" (past E the runner kills it, which reds that line).
read -r _B_LO _B_HI < <(_win 6 1 9)    # B: body 6, E=10        (f=1: 6..7)
read -r _C_LO _C_HI < <(_win 3 1 5)    # C: body 3, E=6         (f=1: 3..4)
read -r _D_LO _D_HI < <(_win 8 4 29)   # D: killed at 8, body 30 (f=1: 8..12)
read -r _E_LO _E_HI < <(_win 8 2 11)   # E: body 8, final E=12  (f=1: 8..10)
has()  { grep -qE -- "$2" <<<"$(out "$1")" && echo true || echo false; }
hasnt(){ grep -qE -- "$2" <<<"$(out "$1")" && echo false || echo true; }

# A — idle is today's behaviour, byte for byte.
assert "A idle: killed no earlier than D (>= 4s) and [BUDGET] is the legacy shape" \
  "$(has idle '^\[BUDGET\] probe-fixture-idle\.sh — ([4-9]|[1-9][0-9]+)s of 4s \(([1-9][0-9]{2,})%\)$')"
assert "A idle: [TIMED OUT] is the legacy line, byte for byte" \
  "$(has idle '^\[TIMED OUT\] probe-fixture-idle\.sh — exceeded 4s \(per-probe SUITE_TIMEOUT budget; default 30s\)$')"
assert "A idle: no 'effective' anywhere (f = 1 extends nothing)" "$(hasnt idle 'effective')"
assert "A idle: runner exits non-zero" "$([[ "$(rc idle)" != 0 ]] && echo true || echo false)"

# B — scale-up; the pair with A proves the load figure is causal.
assert "B scale: same body as A now passes (1 passed, 0 failed)" "$(has scale 'Probes: 1 passed, 0 failed')"
assert "B scale: no [TIMED OUT]" "$(hasnt scale 'TIMED OUT')"
assert "B scale: [BUDGET] shows declared 4s, effective 10s, f=2.50 from load1 10.00, cores 8 (line 4) (ran ${_B_LO}-${_B_HI}s)" \
  "$(has scale '^\[BUDGET\] probe-fixture-scale\.sh — '"$(_alt "$_B_LO" "$_B_HI")"'s of 4s declared, 10s effective \(f=2\.50 from load1 10\.00, running 2, 8 cores \(line 4\); cap 4x\) \('"$(_palt "$_B_LO" "$_B_HI" 4)"'%\)$')"

# C — the running count stands in for a lagging load1.
assert "C running: f taken from the running count (f=3.00, effective 6s) and the probe passes" \
  "$(has running '^\[BUDGET\] probe-fixture-running\.sh — '"$(_alt "$_C_LO" "$_C_HI")"'s of 2s declared, 6s effective \(f=3\.00 from load1 1\.00, running 12, 8 cores \(line 4\); cap 4x\)')"
assert "C running: 1 passed, 0 failed" "$(has running 'Probes: 1 passed, 0 failed')"

# D — the cap.
assert "D cap: f clamps to 4.00 and the probe dies at 4 x D = 8s" \
  "$(has cap '^\[TIMED OUT\] probe-fixture-cap\.sh — exceeded 8s effective \(2s declared, load-extended: f=4\.00 from load1 400\.00, running 3, 8 cores \(line 4\); cap 4x\)$')"
assert "D cap: died within the cap (${_D_LO}-${_D_HI}s, body wanted 30s); % is of the DECLARED budget" \
  "$(has cap '^\[BUDGET\] probe-fixture-cap\.sh — '"$(_alt "$_D_LO" "$_D_HI")"'s of 2s declared, 8s effective .* \('"$(_palt "$_D_LO" "$_D_HI" 2)"'%\)$')"

# E — re-sample at the effective deadline.
assert "E resample: the re-read extended to 12s and the 8s body passed (ran ${_E_LO}-${_E_HI}s)" \
  "$(has resample '^\[BUDGET\] probe-fixture-resample\.sh — '"$(_alt "$_E_LO" "$_E_HI")"'s of 4s declared, 12s effective \(f=3\.00 from load1 12\.00')"
assert "E resample: 1 passed, 0 failed" "$(has resample 'Probes: 1 passed, 0 failed')"

# F — a fast probe never samples.
assert "F fast: untagged fast probe stays quiet under heavy load (no [BUDGET])" "$(hasnt fast '\[BUDGET\]')"
assert "F fast: 1 passed, 0 failed" "$(has fast 'Probes: 1 passed, 0 failed')"

# G — unreadable source fails toward the declared budget.
assert "G absent: unreadable load source = idle: legacy [TIMED OUT] at 2s" \
  "$(has absent '^\[TIMED OUT\] probe-fixture-absent\.sh — exceeded 2s \(per-probe SUITE_TIMEOUT budget; default 30s\)$')"
assert "G absent: no 'effective' anywhere" "$(hasnt absent 'effective')"

# H — the half-core line.
assert "H subline: load 6 on 8 cores extends (f=1.50, effective 6s) and the 5s body passes" \
  "$(has subline '^\[BUDGET\] probe-fixture-subline\.sh — ([5-9]|[1-9][0-9]+)s of 4s declared, 6s effective \(f=1\.50 from load1 6\.00, running 1, 8 cores \(line 4\); cap 4x\)')"
assert "H subline: 1 passed, 0 failed" "$(has subline 'Probes: 1 passed, 0 failed')"

# I — the probe sees the runner's reading.
assert "I factor: DHX_PROBE_LOAD_FACTOR=3.00 reaches the probe (load1 12, line 4)" "$(has factor '^LF=3\.00$')"

if [[ "$FAIL" -ne 0 ]]; then
  for c in idle scale running cap resample fast absent subline factor; do
    echo "--- case $c (rc=$(rc "$c"), run $(secs "$c")s):"
    grep -E '^\[(BUDGET|TIMED OUT)\]|^Probes:' <<<"$(out "$c")" | sed 's/^/     /'
  done
fi
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
