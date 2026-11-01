#!/usr/bin/env node
// Exercises statusline-wrapper's readRecoveryNet() (decisions.md 2026-10-20 recovery-net observer
// row, operator decision S5) by spawning the WHOLE wrapper with HOME pointed at a temp dir holding a
// fixture ~/.cache/dhx/recovery-net.json (producer: cross-repo scripts/fleet/recovery-net-observer.sh).
//   - faults non-empty          → orange-208 front token `rnet:<N>fault`, left of the renderer line
//   - fail_events_7d > 0        → red tail token `⚠ rnet:<N>fail`
//   - both                      → both
//   - clean / absent / malformed → neither token, and NEVER a `⚠ rnet?` sigil (fail-silent)
//   - a non-array faults or non-integer count reads as absent for that field only
// The meta-glyph is NOT lit by either token (cross-repo machinery, its own channel): the fake HOME
// is otherwise identical across cases, so the glyph must equal the clean case's in every case.
// Side-effects on real $HOME are zero — each spawn runs in an isolated tmpdir.
// Run: node tests/probes/probe-statusline-recovery-net.js
//
// SAFE_FOR_LIVE: yes   (uses `_make-fake-home` (mktemp + HOME override per spawn); fully sandboxed)
const { spawnSync } = require('child_process');
const fs = require('fs');
const path = require('path');
// AC-2 (2026-10-31): a spawn backstop whose expiry fails a cell scales by the runner's load factor
// (DHX_PROBE_LOAD_FACTOR, unset on a hand run → the declared bound).
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));
const _T5000 = scaled(5000);  // wrapper spawn backstop: on expiry stdout is empty and the cell fails

const WRAPPER = process.env.DHX_PROBE_WRAPPER
  || path.resolve(__dirname, '..', '..', 'dhx', 'statusline-wrapper.js');
const { makeFakeHome } = require('./_make-fake-home');

const ORANGE_208 = '\x1b[38;5;208m';
const RED = '\x1b[31m';
const FRONT = /rnet:(\d+)fault/;
const TAIL = /⚠ rnet:(\d+)fail/;
const SIGIL = '⚠ rnet?';
const GREEN_DOT = '∙';
const YELLOW_UP = '⌃';

function runWith(feed) {
  const tmp = makeFakeHome('dhx-rnet-probe-');
  try {
    if (feed !== null) fs.writeFileSync(path.join(tmp, '.cache', 'dhx', 'recovery-net.json'), feed);
    const res = spawnSync(process.execPath, [WRAPPER], {
      input: JSON.stringify({ session_id: 'probe-rnet', version: '2.1.112' }),
      env: { ...process.env, HOME: tmp, CLAUDE_CONFIG_DIR: path.join(tmp, '.claude') },
      encoding: 'utf8',
      timeout: _T5000,
    });
    return res.stdout || '';
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}
const glyph = (out) => (out.includes(YELLOW_UP) ? 'up' : out.includes(GREEN_DOT) ? 'dot' : '?');
const j = (o) => JSON.stringify(o);
const base = { ts: '2026-10-20T00:00:00Z', enrolled: 11, wired: 0, trigger: 'absent' };
const F2 = ['alembic:  extensions.worktreeConfig true (x)', 'skills:  extensions.worktreeConfig true (x)'];

const cases = [
  { name: 'absent file → silent', feed: null, front: null, tail: null },
  { name: 'clean (no faults, 0 fail events) → silent', feed: j({ ...base, fail_events_7d: 0, faults: [] }), front: null, tail: null },
  { name: 'faults (2) → critical front rnet:2fault', feed: j({ ...base, fail_events_7d: 0, faults: F2 }), front: '2', tail: null },
  { name: 'fail events (3) → advisory tail ⚠ rnet:3fail', feed: j({ ...base, wired: 2, trigger: 'ok', fail_events_7d: 3, faults: [] }), front: null, tail: '3' },
  { name: 'both → front and tail', feed: j({ ...base, fail_events_7d: 1, faults: F2.slice(0, 1) }), front: '1', tail: '1' },
  { name: 'malformed: not JSON → silent', feed: 'not json {{{', front: null, tail: null },
  { name: 'malformed: empty file → silent', feed: '', front: null, tail: null },
  { name: 'malformed: JSON array → silent', feed: j([1, 2]), front: null, tail: null },
  { name: 'malformed: faults is a string, count a string → silent', feed: j({ ...base, fail_events_7d: '4', faults: 'x' }), front: null, tail: null },
  { name: 'malformed: negative / fractional count → no tail', feed: j({ ...base, fail_events_7d: -2, faults: [] }), front: null, tail: null },
  { name: 'field-local: bad count, good faults → front only', feed: j({ ...base, fail_events_7d: 2.5, faults: F2 }), front: '2', tail: null },
];

let pass = 0, fail = 0;
const cleanGlyph = glyph(runWith(j({ ...base, fail_events_7d: 0, faults: [] })));
for (const c of cases) {
  const out = runWith(c.feed);
  const fm = out.match(FRONT), tm = out.match(TAIL);
  const problems = [];
  if (out.includes(SIGIL)) problems.push('sigil rendered');
  if (!out) problems.push('wrapper printed nothing');
  if (c.front === null ? fm : !(fm && fm[1] === c.front && out.includes(`${ORANGE_208}rnet:${c.front}fault`))) problems.push(`front=${fm && fm[1]}`);
  if (c.tail === null ? tm : !(tm && tm[1] === c.tail && out.includes(`${RED}⚠ rnet:${c.tail}fail`))) problems.push(`tail=${tm && tm[1]}`);
  // Front placement: the critical token sits LEFT of the renderer's first line (front-of-stack).
  if (fm && out.indexOf(fm[0]) > out.indexOf('\n') && out.indexOf('\n') !== -1) problems.push('front token not on line 1');
  if (glyph(out) !== cleanGlyph) problems.push(`meta-glyph ${glyph(out)} != clean ${cleanGlyph}`);
  if (problems.length === 0) { console.log(`OK   ${c.name}`); pass++; }
  else { console.log(`FAIL ${c.name} — ${problems.join('; ')}`); console.log(`     output: ${JSON.stringify(out)}`); fail++; }
}
console.log('');
console.log(`${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
