#!/usr/bin/env node
// probe-gsd-drift-statusline-cache.js — the GSD canonical drift stays visible to the operator after the
// SessionStart stderr emitter (dhx/dhx-gsd-drift-surface.sh) left the dispatcher (design note F8,
// operator ruling 2026-11-21: its whole output was a stderr block nobody received).
//
// SAFE_FOR_LIVE: yes   (each section runs the REAL dhx/statusline-wrapper.js checkDrift in a child node
//                       whose HOME and CLAUDE_CONFIG_DIR are a mktemp tree; nothing outside it is read or
//                       written; the tree is removed on exit)
// LIVE_RUNTIME: no
// HERMETIC_TIER: yes
// SUITE_TIMEOUT: 60
//
// What it shows, on a fixture GSD tree with one file whose live bytes differ from its fork canonical:
//   [1] the status line's drift segment names the file: `⚠ restart gsd:<file>` (the cache WRITER runs:
//       the first-seen cache holds the file afterwards)
//   [2] with a NON-EMPTY ~/.cache/dhx/gsd-drift-first-seen.json carrying a first-seen 3 days old for it,
//       the segment renders that persistence, ` (3d)`, and the writer preserves the stamp
//   [3] control: the same drift with the cache absent renders no ` (Nd)`, so [2] read the cache
// The triad half (`/dhx:statusline triad`, scripts/dhx-gsd-triad.sh, inspects the same cache) is
// tests/probes/probe-triad-duration-enrichment.sh.
'use strict';
const { spawnSync } = require('child_process');
const fs = require('fs');
const path = require('path');

const WRAPPER = path.resolve(__dirname, '..', '..', 'dhx', 'statusline-wrapper.js');
let pass = 0;
let fail = 0;
const ok = (label, cond, detail) => {
  if (cond) { console.log(`OK   ${label}`); pass++; } else { console.log(`FAIL ${label}${detail ? `\n  ${detail}` : ''}`); fail++; }
};

// The shared wrapper fixture (the renderer link the wrapper requires at load; removed on exit).
const { makeFakeHome } = require(path.join(__dirname, '_make-fake-home.js'));

// One fixture home: a live GSD file and its fork canonical with different bytes.
function home() {
  const h = fs.realpathSync(makeFakeHome('probe-gsd-drift-sl-'));
  const live = path.join(h, '.claude', 'gsd-core', 'workflows');
  const fork = path.join(h, '.claude', 'gsd-local-patches', 'gsd-core', 'workflows');
  fs.mkdirSync(live, { recursive: true });
  fs.mkdirSync(fork, { recursive: true });
  fs.writeFileSync(path.join(live, 'execute-phase.md'), 'live bytes\n');
  fs.writeFileSync(path.join(fork, 'execute-phase.md'), 'canonical bytes\n');
  fs.mkdirSync(path.join(h, '.cache', 'dhx'), { recursive: true });
  return h;
}

// The child: baseline refresh, then the live file moves past the snapshot, then the drift refresh.
const CHILD = `
const fs = require('fs'); const path = require('path');
const w = require(process.env.PROBE_WRAPPER);
(async () => {
  const data = { session_id: 'probe-gsd-drift', cwd: process.env.HOME };
  const first = await w.checkDrift(data);
  const f = path.join(process.env.HOME, '.claude', 'gsd-core', 'workflows', 'execute-phase.md');
  const t = Date.now() / 1000 + 60;
  fs.utimesSync(f, t, t);
  if (process.env.PROBE_CACHE) fs.writeFileSync(path.join(process.env.HOME, '.cache', 'dhx', 'gsd-drift-first-seen.json'), process.env.PROBE_CACHE);
  const second = await w.checkDrift(data);
  process.stdout.write(JSON.stringify({ first, second }));
})().catch((e) => { process.stderr.write(String(e && e.stack || e)); process.exit(3); });
`;
function run(h, cache) {
  const env = { PATH: process.env.PATH, HOME: h, CLAUDE_CONFIG_DIR: path.join(h, '.claude'), PROBE_WRAPPER: WRAPPER };
  if (cache) env.PROBE_CACHE = cache;
  const r = spawnSync(process.execPath, ['-e', CHILD], { env, cwd: h, encoding: 'utf8', timeout: 30000 });
  let out = null;
  try { out = JSON.parse(r.stdout); } catch { out = null; }
  return { r, out };
}
const plain = (s) => String(s || '').replace(/\x1b\[[0-9;]*m/g, '');
const cacheOf = (h) => { try { return JSON.parse(fs.readFileSync(path.join(h, '.cache', 'dhx', 'gsd-drift-first-seen.json'), 'utf8')); } catch { return null; } };

// [1] drift with no prior cache: the segment names the file and the writer records it.
{
  const h = home();
  const { r, out } = run(h, null);
  ok('[1] the wrapper ran both refreshes', r.status === 0 && out !== null, `rc=${r.status} err=${(r.stderr || '').slice(0, 300)}`);
  ok('[1] baseline refresh is clean', out && out.first === '', `first=${JSON.stringify(out && out.first)}`);
  ok('[1] the drift segment names the diverging file', out && plain(out.second) === '⚠ restart gsd:execute-phase.md', `second=${JSON.stringify(out && plain(out.second))}`);
  const c = cacheOf(h);
  ok('[1] the cache writer recorded the file', c && typeof c['workflows/execute-phase.md'] === 'string', `cache=${JSON.stringify(c)}`);
  // [3] control: no cache before the refresh -> no persistence suffix (asserted by the exact match above).
  ok('[3] control: with the cache absent the segment carries no (Nd)', out && !/\(\d+d\)/.test(plain(out.second)));
}

// [2] a non-empty cache with a 3-day-old first-seen: the segment renders it and the stamp is kept.
{
  const h = home();
  const seen = new Date(Date.now() - 3 * 86400000 - 3600000).toISOString();
  const { r, out } = run(h, JSON.stringify({ 'workflows/execute-phase.md': seen }));
  ok('[2] the wrapper ran both refreshes', r.status === 0 && out !== null, `rc=${r.status} err=${(r.stderr || '').slice(0, 300)}`);
  ok('[2] a non-empty first-seen cache renders as the segment\'s persistence', out && plain(out.second) === '⚠ restart gsd:execute-phase.md (3d)', `second=${JSON.stringify(out && plain(out.second))}`);
  const c = cacheOf(h);
  ok('[2] the writer preserved the first-seen stamp', c && c['workflows/execute-phase.md'] === seen, `cache=${JSON.stringify(c)}`);
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exitCode = fail ? 1 : 0;
