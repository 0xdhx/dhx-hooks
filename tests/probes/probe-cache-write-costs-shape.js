#!/usr/bin/env node
// Probe: the cache-write cost file is whole and well-formed.
//
// Backs: docs/decisions.md 2026-11-10 N15 row (one cache-write cost model, read from
//        config/cache-write-costs.json by the cold-return gate mod; operator ruling N15 F2:
//        structure is checked here, in the validation worker, freshness in the live tier by
//        probe-cache-write-costs-fresh.js).
//
// Invariants:
//   1. The file holds exactly the seven keys the N15 build prompt names, and nothing else:
//      W, base, postCompactWrite, measuredOn, ccmineCutoff, ccVersion, deposit.
//   2. W, base and postCompactWrite are positive integers (token counts), base < W and
//      postCompactWrite < W (W is read + write + input of the same request).
//   3. measuredOn is a date, ccmineCutoff an ISO instant, ccVersion a semver, deposit a path.
//   A broken file can only arrive by a commit, so a red here belongs in the gate that keeps a
//   commit from going live. The mod fails open on a bad file (drops its figures), so this is the
//   one place a malformed file turns red instead of quiet.
//
// Run: node tests/probes/probe-cache-write-costs-shape.js

// SAFE_FOR_LIVE: yes   (reads one repo file; no writes)
// LIVE_RUNTIME: no
'use strict';
const fs = require('fs');
const path = require('path');

const FILE = path.join(__dirname, '..', '..', 'config', 'cache-write-costs.json');
const KEYS = ['W', 'base', 'postCompactWrite', 'measuredOn', 'ccmineCutoff', 'ccVersion', 'deposit'];

let pass = 0, fail = 0;
function ok(label, cond, detail) {
  if (cond) { console.log(`OK   ${label}`); pass++; }
  else { console.log(`FAIL ${label}${detail ? `\n  ${detail}` : ''}`); fail++; }
}

// Returns the list of defects; empty means well-formed.
function defects(v) {
  const out = [];
  if (v === null || typeof v !== 'object' || Array.isArray(v)) return ['not a JSON object'];
  const have = Object.keys(v).sort().join(',');
  if (have !== [...KEYS].sort().join(',')) out.push(`keys are [${have}], want exactly [${KEYS.join(',')}]`);
  const tok = (n) => Number.isInteger(n) && n > 0;
  for (const k of ['W', 'base', 'postCompactWrite']) if (!tok(v[k])) out.push(`${k} is not a positive integer: ${JSON.stringify(v[k])}`);
  if (tok(v.W) && tok(v.base) && !(v.base < v.W)) out.push(`base ${v.base} is not below W ${v.W}`);
  if (tok(v.W) && tok(v.postCompactWrite) && !(v.postCompactWrite < v.W)) out.push(`postCompactWrite ${v.postCompactWrite} is not below W ${v.W}`);
  if (typeof v.measuredOn !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(v.measuredOn) || !Number.isFinite(Date.parse(v.measuredOn))) out.push('measuredOn is not a YYYY-MM-DD date');
  if (typeof v.ccmineCutoff !== 'string' || !/^\d{4}-\d{2}-\d{2}T[\d:.]+Z$/.test(v.ccmineCutoff) || !Number.isFinite(Date.parse(v.ccmineCutoff))) out.push('ccmineCutoff is not an ISO instant');
  if (typeof v.ccVersion !== 'string' || !/^\d+\.\d+\.\d+$/.test(v.ccVersion)) out.push('ccVersion is not a semver');
  if (typeof v.deposit !== 'string' || v.deposit.trim() === '') out.push('deposit is empty');
  return out;
}

// --- the committed file ----------------------------------------------------
let text = null, live = null;
try { text = fs.readFileSync(FILE, 'utf8'); } catch (e) { /* reported below */ }
ok('[1] config/cache-write-costs.json is readable', text !== null && text.length > 0, `cannot read ${FILE}`);
try { live = JSON.parse(text); } catch { live = undefined; }
ok('[1] it parses as JSON', live !== undefined && live !== null);
const d = live ? defects(live) : ['unparsed'];
ok('[1-3] it is whole and well-formed', d.length === 0, d.join('; '));

// --- negative controls: the checker must refuse each broken shape ------------
// Built from the committed file when it is good, else from a literal of the 2026-11-10 shape,
// so a broken file never also breaks its own controls.
const good = d.length === 0 ? live : { W: 85751, base: 10832, postCompactWrite: 73736, measuredOn: '2026-11-10',
  ccmineCutoff: '2026-11-10T23:02:35.432Z', ccVersion: '2.1.322', deposit: '~/deposit/README.md' };
ok('[ctl] the control baseline is itself well-formed', defects(good).length === 0, defects(good).join('; '));
for (const k of KEYS) {
  const { [k]: _, ...rest } = good;
  ok(`[ctl] missing ${k} is refused`, defects(rest).length > 0);
}
ok('[ctl] an extra key is refused', defects({ ...good, note: 'x' }).length > 0);
ok('[ctl] base at W is refused', defects({ ...good, base: good.W }).length > 0);
ok('[ctl] postCompactWrite at W is refused', defects({ ...good, postCompactWrite: good.W }).length > 0);
ok('[ctl] a numeric string is refused', defects({ ...good, W: String(good.W) }).length > 0);
ok('[ctl] a fractional count is refused', defects({ ...good, base: good.base + 0.5 }).length > 0);
ok('[ctl] a non-semver ccVersion is refused', defects({ ...good, ccVersion: '2.1' }).length > 0);
ok('[ctl] a non-date measuredOn is refused', defects({ ...good, measuredOn: 'today' }).length > 0);
ok('[ctl] an array is refused', defects([good]).length > 0);

console.log(`${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
