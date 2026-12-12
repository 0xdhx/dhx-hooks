#!/usr/bin/env node
// Probe: the cache-write cost file was measured on a recent enough Claude Code.
//
// Backs: docs/decisions.md 2026-11-10 N15 row (operator ruling N15 F2: structure in the
//        validation worker — probe-cache-write-costs-shape.js — and a re-measure cadence here,
//        in the live tier, where a red never blocks hook delivery).
//
// Invariant: the installed Claude Code build (what ~/.local/bin/claude resolves to, read the way
// scripts/lib/live-tier-record.sh reads it) is at most RELEASE_BOUND patch releases past the
// file's ccVersion, on the same major.minor. An older installed build passes.
//
// The bound is a RE-MEASURE SCHEDULE, not an accuracy guarantee (the 2026-11-10 pre-steer pass:
// "a maintenance budget, not an accuracy bound"). Why 20: the shared base held between 10.6k and
// 16.1k across the fifteen releases 2.1.307–2.1.322, while the earlier move from 31.5k to 11.8k
// spanned about twenty-seven releases (alembic docs/research/ccmine-n15-compact-signal-2026-11-10/);
// at the observed pace (2.1.307 on 2026-10-22, 2.1.322 on 2026-11-10) 20 releases is three to four
// weeks. A step change inside the 20 goes unnoticed. The re-measure is free and takes minutes:
//   cd ~/repos/alembic && python -m ccmine refresh
//   copy the newest docs/research/ccmine-n15-compact-signal-*/ to a new dated deposit, set CUTOFF to
//   the new last_refresh_at and MANUAL_SINCE to the previous deposit's PREV_CUTOFF, run it, and commit M1m's
//   W / base / write into config/cache-write-costs.json. M1m is manual /compact only, the action the cold-return
//   message prices; auto compactions' W swings ~80k <-> ~150k by CC release (operator, 2026-12-12).
//
// Run: node tests/probes/probe-cache-write-costs-fresh.js
//   (HOME and CC_VERSIONS_DIR are honoured, as in live-tier-record.sh, so a scratch HOME can stand in
//   for the install — the roster's flip demonstration uses exactly that.)

// SAFE_FOR_LIVE: yes   (reads one repo file and resolves one symlink; no writes)
// LIVE_RUNTIME: yes  (a Claude Code install past the bound flips it with the repo unchanged)
// LIVE_SUBJECT: config/cache-write-costs.json
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');

const RELEASE_BOUND = 20;
const FILE = path.join(__dirname, '..', '..', 'config', 'cache-write-costs.json');

let pass = 0, fail = 0;
function ok(label, cond, detail) {
  if (cond) { console.log(`OK   ${label}`); pass++; }
  else { console.log(`FAIL ${label}${detail ? `\n  ${detail}` : ''}`); fail++; }
}

const semver = (s) => (typeof s === 'string' && /^\d+\.\d+\.\d+$/.test(s) ? s.split('.').map(Number) : null);

// null when fresh enough, else the reason.
function staleness(stamp, installed) {
  const a = semver(stamp), b = semver(installed);
  if (!a) return `the file's ccVersion ${JSON.stringify(stamp)} is not a semver`;
  if (!b) return `the installed version ${JSON.stringify(installed)} is not a semver`;
  if (b[0] < a[0] || (b[0] === a[0] && b[1] < a[1]) || (b[0] === a[0] && b[1] === a[1] && b[2] <= a[2])) return null;
  if (b[0] !== a[0] || b[1] !== a[1]) return `installed ${installed} is a later minor than the measured ${stamp}`;
  const gap = b[2] - a[2];
  return gap > RELEASE_BOUND ? `installed ${installed} is ${gap} releases past the measured ${stamp} (bound ${RELEASE_BOUND})` : null;
}

// The build ~/.local/bin/claude resolves to: a versions-dir entry's name, as live-tier-record.sh reads it.
function installedVersion() {
  const home = process.env.HOME || os.homedir();
  const vd = process.env.CC_VERSIONS_DIR || path.join(home, '.local', 'share', 'claude', 'versions');
  const link = path.join(home, '.local', 'bin', 'claude');
  let t, vdr;
  try { t = fs.realpathSync(link); } catch { return null; }
  try { vdr = fs.realpathSync(vd); } catch { vdr = null; }
  const name = path.basename(t);
  return vdr && path.dirname(t) === vdr && semver(name) ? name : null;
}

// --- controls on the comparator (always run) ---------------------------------
ok('[ctl] same build is fresh', staleness('2.1.322', '2.1.322') === null);
ok('[ctl] an older installed build is fresh', staleness('2.1.322', '2.1.300') === null);
ok('[ctl] 20 releases past is fresh', staleness('2.1.322', '2.1.342') === null);
ok('[ctl] 21 releases past is stale', staleness('2.1.322', '2.1.343') !== null);
ok('[ctl] a later minor is stale', staleness('2.1.322', '2.2.0') !== null);
ok('[ctl] a later major is stale', staleness('2.1.322', '3.0.0') !== null);
ok('[ctl] a non-semver stamp is stale', staleness('2.1', '2.1.322') !== null);

// --- the live cell -------------------------------------------------------------
let stamp = null;
try { stamp = JSON.parse(fs.readFileSync(FILE, 'utf8')).ccVersion; } catch { /* reported below */ }
ok('[1] the cost file carries a ccVersion', typeof stamp === 'string', `cannot read ccVersion from ${FILE}`);
const inst = installedVersion();
if (inst === null) {
  console.log('SKIP [2] no installed Claude Code build resolves from ~/.local/bin/claude into the versions dir');
} else {
  const why = staleness(stamp, inst);
  ok(`[2] the cost file (measured on ${stamp}) is fresh for installed ${inst}`, why === null,
    `${why} — re-measure (see this probe's header) and commit config/cache-write-costs.json`);
}

console.log(`${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
