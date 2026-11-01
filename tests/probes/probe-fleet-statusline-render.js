#!/usr/bin/env node
// Exercises statusline-wrapper's readFleetFeed() (SURF-02 render half, phase-10)
// against fixture fleet-statusline.json feeds by spawning the wrapper with HOME
// pointed at a temp dir. Verifies the always-visible fleet-drift segment:
//   - newly-missing fresh → orange-208 ▼N conv token renders, NEVER a ⚠ fleet? sigil
//   - zero-drift / stale / absent / malformed → no `▼N conv` count token, NEVER a sigil
//     (since 2026-09-26 stale, and absent/malformed with a timer stamp, render `conv:?` —
//     asserted by probe-fleet-watch-stale-unknown.js; this fake HOME has no stamp)
// Side-effects on real $HOME are zero — each spawn runs in an isolated tmpdir.
//
// Backs docs/decisions.md phase-10 SURF-02 render-half row + the D-14 resource-
// safety + D-03d fail-silent invariants on dhx/statusline-wrapper.js::readFleetFeed.
// Feed contract producer: cross-repo scripts/fleet/emit-statusline-feed.cjs.
// Run: node tests/probes/probe-fleet-statusline-render.js
//
// SAFE_FOR_LIVE: yes   (uses `_make-fake-home` (mktemp + HOME override per spawn); fully sandboxed)
const { spawnSync } = require('child_process');
const fs = require('fs');
const path = require('path');
// AC-2 (2026-10-31): a spawn backstop whose expiry fails a cell scales by the runner's load factor
// (DHX_PROBE_LOAD_FACTOR, unset on a hand run → the declared bound).
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));
const _T5000 = scaled(5000);  // wrapper spawn backstop: on expiry stdout is empty and the cell fails

const WRAPPER = path.resolve(__dirname, '..', '..', 'dhx', 'statusline-wrapper.js');
const { makeFakeHome } = require('./_make-fake-home');

// The fleet token is uniquely identified by its `conv` label (no other segment
// emits it) and the ▼ glyph. The orange code \x1b[38;5;208m alone is NOT a
// reliable marker — drift and critical-health also use orange-208.
const FLEET_LABEL = 'conv';
const FLEET_GLYPH = '▼'; // ▼ U+25BC
const ORANGE_208 = '\x1b[38;5;208m';
const FLEET_SIGIL = '⚠ fleet?'; // ⚠ fleet? — the forbidden render
// The rendered token is `▼<n> conv`. Match THAT, never the bare label: the wrapper also prints
// the cwd and branch, so a bare `conv` substring reds every silent case when the caller stands
// in a `*conv*` directory (a `stamp-convergence` worktree did, 2026-09-26).
const FLEET_TOKEN = new RegExp(`${FLEET_GLYPH}\\d+ ${FLEET_LABEL}\\b`);

const FRESH = () => new Date().toISOString();
const STALE = () => new Date(Date.now() - 49 * 3600 * 1000).toISOString(); // 49h > ~48h gate

// Each spawn plants `feed` (string) at <home>/.cache/dhx/fleet-statusline.json,
// unless `feed === null` (absent state — nothing written).
function runWith(feed) {
  const tmp = makeFakeHome('dhx-fleet-probe-');
  try {
    if (feed !== null) {
      fs.writeFileSync(path.join(tmp, '.cache', 'dhx', 'fleet-statusline.json'), feed);
    }
    const res = spawnSync(process.execPath, [WRAPPER], {
      input: JSON.stringify({ session_id: 'probe-fleet', version: '2.1.112' }),
      env: { ...process.env, HOME: tmp, CLAUDE_CONFIG_DIR: path.join(tmp, '.claude') },
      encoding: 'utf8',
      timeout: _T5000,
    });
    return res.stdout || '';
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

const j = (o) => JSON.stringify(o);

const cases = [
  // --- state 1: newly-missing fresh → token RENDERS ---
  { name: 'newly-missing fresh (count 3)',
    feed: j({ schema_version: 1, required_newly_missing: 3, computed_at: FRESH() }),
    expectToken: true, expectCount: '3' },

  { name: 'newly-missing fresh (count 1)',
    feed: j({ schema_version: 1, required_newly_missing: 1, computed_at: FRESH() }),
    expectToken: true, expectCount: '1' },

  // --- state 2: zero-drift → SILENT ---
  { name: 'zero-drift fresh',
    feed: j({ schema_version: 1, required_newly_missing: 0, computed_at: FRESH() }),
    expectToken: false },

  // --- state 3: stale → SILENT ---
  { name: 'stale (computed_at 49h old, count 5)',
    feed: j({ schema_version: 1, required_newly_missing: 5, computed_at: STALE() }),
    expectToken: false },

  // --- state 4: absent → SILENT ---
  { name: 'absent feed file',
    feed: null, expectToken: false },

  // --- state 5: malformed (several sub-variants) → SILENT ---
  { name: 'malformed: non-JSON garbage',
    feed: 'not json at all {{{', expectToken: false },
  { name: 'malformed: wrong schema_version (2)',
    feed: j({ schema_version: 2, required_newly_missing: 4, computed_at: FRESH() }),
    expectToken: false },
  { name: 'malformed: missing schema_version',
    feed: j({ required_newly_missing: 4, computed_at: FRESH() }),
    expectToken: false },
  { name: 'malformed: negative count',
    feed: j({ schema_version: 1, required_newly_missing: -2, computed_at: FRESH() }),
    expectToken: false },
  { name: 'malformed: non-integer count',
    feed: j({ schema_version: 1, required_newly_missing: 2.5, computed_at: FRESH() }),
    expectToken: false },
  { name: 'malformed: count as string',
    feed: j({ schema_version: 1, required_newly_missing: '3', computed_at: FRESH() }),
    expectToken: false },
  { name: 'malformed: NaN date (unparseable computed_at)',
    feed: j({ schema_version: 1, required_newly_missing: 3, computed_at: 'not-a-date' }),
    expectToken: false },
  { name: 'malformed: missing computed_at',
    feed: j({ schema_version: 1, required_newly_missing: 3 }),
    expectToken: false },
  { name: 'malformed: empty object',
    feed: j({}), expectToken: false },
];

let pass = 0, fail = 0;
for (const c of cases) {
  const out = runWith(c.feed);
  // The forbidden sigil must NEVER appear, in EVERY state.
  const sigilAbsent = !out.includes(FLEET_SIGIL);
  // Token presence: the unique `conv` label AND the ▼ glyph AND the orange code.
  const tokenPresent = FLEET_TOKEN.test(out) && out.includes(ORANGE_208);
  let ok;
  if (c.expectToken) {
    const countOk = out.includes(`${FLEET_GLYPH}${c.expectCount} ${FLEET_LABEL}`);
    ok = tokenPresent && countOk && sigilAbsent;
  } else {
    // Silent: no `▼<n> conv` token anywhere, and no sigil.
    ok = !FLEET_TOKEN.test(out) && sigilAbsent;
  }
  if (ok) {
    console.log(`  ✓ ${c.name}`);
    pass++;
  } else {
    console.log(`  ✗ ${c.name}`);
    console.log(`      expectToken=${c.expectToken} tokenPresent=${tokenPresent} sigilAbsent=${sigilAbsent}`);
    console.log(`      output: ${JSON.stringify(out)}`);
    fail++;
  }
}

console.log('---');
console.log(`PASS: ${pass}  FAIL: ${fail}`);
process.exit(fail);
