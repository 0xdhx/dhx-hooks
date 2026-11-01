#!/usr/bin/env bash
# tests/probes/lib/load-factor.sh — scale a probe's own wall-clock bound by the runner's load reading.
# Sourced, never executed.
#
# WHY (the load brief's AC-2, 2026-10-31,
# .planning/backlog/2026-10-16-hermetic-tier-reds-under-peer-load-below-the-oversubscription-line.md).
# scripts/run-probes.sh stretches a probe's DEADLINE under load, but a cell that times something itself
# ("returned in < 1500 ms", `timeout 5 <hook>` whose expiry fails the cell) fails on its own assertion,
# which no runner budget can reach. Under validated activation such a red blocks a revision from going
# live, so a cell like that must either scale its bound by the reading the runner uses, or assert a
# load-independent quantity (CPU time, a count) instead. This lib is the first route.
#
# THE READING. run-probes.sh exports DHX_PROBE_LOAD_FACTOR at each probe's launch: f = clamp(L /
# (nproc / 2), 1, 4), L = max(load1, running count) — the same f its deadline extension uses. A probe
# run by hand has no such variable and gets f = 1, i.e. exactly its declared bound.
#
# Scale UPPER bounds only ("took less than X"). A lower bound ("waited at least X") is only helped by
# load and must not be scaled.
#
# API
#   probe_lf               print f (two decimals), 1.00 when unset or malformed, clamped to [1, 4]
#   probe_scaled N         print ceil(N * f) for an integer N (ms or s — the unit is the caller's)
#   probe_scaled_dec X     print X * f with three decimals, for a decimal bound such as 4.8 (seconds)
#
# Companion: tests/probes/lib/load-factor.js (same contract for node probes);
# tests/probes/probe-load-factor-lib.sh asserts both.

# _probe_lf_raw — the clamped factor at full precision (scaling uses this, so bash and node agree).
_probe_lf_raw() {
  local f="${DHX_PROBE_LOAD_FACTOR:-1}"
  [[ "$f" =~ ^[0-9]+(\.[0-9]+)?$ ]] || f=1
  awk -v f="$f" 'BEGIN { if (f < 1) f = 1; if (f > 4) f = 4; printf "%.6f\n", f }'
}

probe_lf() { awk -v f="$(_probe_lf_raw)" 'BEGIN { printf "%.2f\n", f }'; }

probe_scaled() {
  local n="${1:?probe_scaled: need an integer bound}"
  [[ "$n" =~ ^[0-9]+$ ]] || { echo "probe_scaled: '$n' is not an integer" >&2; echo "$n"; return 1; }
  awk -v b="$n" -v f="$(_probe_lf_raw)" 'BEGIN { e = b * f; printf "%d\n", (e == int(e)) ? e : int(e) + 1 }'
}

probe_scaled_dec() {
  local x="${1:?probe_scaled_dec: need a bound}"
  [[ "$x" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "probe_scaled_dec: '$x' is not a number" >&2; echo "$x"; return 1; }
  awk -v b="$x" -v f="$(_probe_lf_raw)" 'BEGIN { printf "%.3f\n", b * f }'
}
