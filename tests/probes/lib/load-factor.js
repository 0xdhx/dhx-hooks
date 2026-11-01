'use strict';
// tests/probes/lib/load-factor.js — scale a probe's own wall-clock bound by the runner's load reading.
// Same contract as tests/probes/lib/load-factor.sh (read its header for the why): scripts/run-probes.sh
// exports DHX_PROBE_LOAD_FACTOR at each probe's launch, f = clamp(L / (nproc / 2), 1, 4); unset or
// malformed reads as 1, so a hand run keeps the declared bound. Scale UPPER bounds only.
//
//   loadFactor()      → f, a number in [1, 4]
//   scaled(bound)     → Math.ceil(bound * f)   (integer bounds: ms, or a spawnSync `timeout:`)
//   scaledDec(bound)  → bound * f              (decimal bounds)
//
// Asserted by tests/probes/probe-load-factor-lib.sh.

function loadFactor() {
  const raw = process.env.DHX_PROBE_LOAD_FACTOR;
  if (typeof raw !== 'string' || !/^[0-9]+(\.[0-9]+)?$/.test(raw)) return 1;
  const f = Number(raw);
  return Math.min(4, Math.max(1, f));
}

function scaled(bound) { return Math.ceil(bound * loadFactor()); }
function scaledDec(bound) { return bound * loadFactor(); }

module.exports = { loadFactor, scaled, scaledDec };
