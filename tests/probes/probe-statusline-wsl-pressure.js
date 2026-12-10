#!/usr/bin/env node
// Exercises statusline-wrapper's readWslPressure() — the consumer half of the
// wsl-pressure.timer tripwire (producer: ~/scripts/health/wsl-pressure-check.sh,
// which writes ~/.local/state/wsl-stack/wsl-pressure-trip.flag on a `!!` bash-leak
// trip). The flag was write-only until this segment; the probe asserts the render
// contract that closes that gap:
//   - flag present w/ `bash=N` line → RED `\x1b[31m⚠ wsl:bash=N\x1b[0m` token renders
//   - flag present w/ no `bash=N`   → RED `\x1b[31m⚠ wsl:pressure\x1b[0m` fallback label
//   - flag present but empty        → fallback renders (flag EXISTENCE is the signal —
//                                     durable until the operator rm's it, NOT content-gated)
//   - absent flag                   → segment is SILENT (no `wsl:` token)
//   - FIRST in front                → with a coexisting fleet token, the wsl token's
//                                     index precedes the fleet token's (placed before
//                                     driftWarning, ahead of all orange-208 members)
//   - the fail-silent invariant     → a `⚠ wslPressure?` sigil NEVER renders, any state
//                                     (mirrors fleet/watch/skillPressure — own try/catch → '')
//
//   - TYPED FLAG (2026-12-09)       → the producer's `class=` key picks the token:
//                                     bash-swarm `wsl:bash=N`, single-rss `wsl:rss=NM`, orphan
//                                     `wsl:orphan=<pid>`, slice `wsl:slice=N%`, disk
//                                     `wsl:disk-trip`; a class missing its number → the bare
//                                     class label; an unknown class → `wsl:pressure`. The
//                                     2026-08-18 case (single-rss, line 1 still says bash=43)
//                                     must NOT render `wsl:bash=43`.
//   - ACK by trip_id                → an ack file whose trip_id equals the flag's silences the
//                                     token; a different id (a newer trip) does not; a legacy
//                                     flag (no trip_id) ignores any ack.
//
// Side-effects on real $HOME are zero — each spawn runs in an isolated tmpdir.
//
// Backs docs/decisions.md 2026-06-15 wsl-pressure statusline alarm row (the
// write-only-flag-gap fix). Same runtime-assumption class as readFleetFeed /
// readWatchHealth / readSkillPressure (cache-read segment, no new HP). Structural
// twin of probe-fleet-statusline-render.js.
// Run: node tests/probes/probe-statusline-wsl-pressure.js
//
// SAFE_FOR_LIVE: yes   (uses `_make-fake-home` (mktemp + HOME + CLAUDE_CONFIG_DIR override per spawn); flag + ack + fleet fixtures planted inside the tmp home; never touches live ~/.local/state/wsl-stack or ~/.cache/dhx)
const { spawnSync } = require('child_process');
const fs = require('fs');
const path = require('path');
// AC-2 (2026-10-31): a spawn backstop whose expiry fails a cell scales by the runner's load factor
// (DHX_PROBE_LOAD_FACTOR, unset on a hand run → the declared bound).
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));
const _T5000 = scaled(5000);  // wrapper spawn backstop: on expiry stdout is empty and the cell fails

const WRAPPER = path.resolve(__dirname, '..', '..', 'dhx', 'statusline-wrapper.js');
const { makeFakeHome } = require('./_make-fake-home');

// The wsl-pressure token is uniquely identified by its `wsl:` label (no other
// segment emits it) wrapped in RED (\x1b[31m) — deliberately NOT the orange-208
// (\x1b[38;5;208m) the other front members use: a !! trip is imminent-OOM, not
// advisory. The forbidden render is the fail-silent-violating sigil.
const WSL_LABEL = 'wsl:';
const RED = '\x1b[31m';
const RESET = '\x1b[0m';
const WSL_SIGIL = '⚠ wslPressure?'; // the forbidden render — must NEVER appear

// Fleet token markers (used only by the FIRST-in-front coexistence case).
const FLEET_GLYPH = '▼';
const FLEET_LABEL = 'conv';
const FRESH = () => new Date().toISOString();

// Each spawn plants `flag` (string) at <home>/.local/state/wsl-stack/wsl-pressure-trip.flag
// unless `flag === null` (absent state — nothing written), and optionally a fresh fleet
// feed at <home>/.cache/dhx/fleet-statusline.json when `fleet` is provided.
function runWith(flag, fleet, ack) {
  const tmp = makeFakeHome('dhx-wsl-pressure-probe-');
  try {
    const dir = path.join(tmp, '.local', 'state', 'wsl-stack');
    if (flag !== null || ack) fs.mkdirSync(dir, { recursive: true });
    if (flag !== null) {
      fs.writeFileSync(path.join(dir, 'wsl-pressure-trip.flag'), flag);
    }
    if (ack) fs.writeFileSync(path.join(dir, 'wsl-pressure-trip.ack'), ack);
    if (fleet) {
      fs.writeFileSync(path.join(tmp, '.cache', 'dhx', 'fleet-statusline.json'), fleet);
    }
    const res = spawnSync(process.execPath, [WRAPPER], {
      input: JSON.stringify({ session_id: 'probe-wsl-pressure', version: '2.1.177' }),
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
const TRIP = (n) => `2026-06-15T09:14:02-04:00 !! WSL process-pressure CRITICAL: bash=${n} (>400) climbing toward .wslconfig ceiling`;
// A flag in the producer's 2026-12-09 shape: the old headline, the two prose lines, then keys.
const TRIP_ID = '20261209T195510Z-4321';
const TYPED = (marker, n, cls, keys) => [
  `2026-12-09T19:55:10Z !! WSL process-pressure CRITICAL: !! ${marker} (bash=${n})`,
  'Read + clear this alarm:  /dhx:infra wsl   — surfaces the frozen capture, then acknowledges this trip (the file stays as the record).',
  'Raw fallback (frozen parentage + swarm histogram + top consumers): tail -60 /x/pressure.log',
  `trip_id=${TRIP_ID}`, 'trip_ts=2026-12-09T19:55:10Z', `class=${cls}`, keys, '',
].join('\n');

const cases = [
  // --- trip present: RED token with the leaked-bash count ---
  { name: 'trip fresh (bash=447)',
    flag: TRIP(447),
    expectToken: `${RED}⚠ wsl:bash=447${RESET}` },
  { name: 'trip fresh (bash=405, just over the 400 gate)',
    flag: TRIP(405),
    expectToken: `${RED}⚠ wsl:bash=405${RESET}` },

  // --- trip present but no `bash=N` on line 1 → fallback label ---
  { name: 'trip line without bash=N → wsl:pressure fallback',
    flag: '2026-06-15T09:14:02-04:00 !! WSL process-pressure CRITICAL (count unavailable)',
    expectToken: `${RED}⚠ wsl:pressure${RESET}` },

  // --- flag exists but empty → existence is the signal (durable, content-agnostic) ---
  { name: 'empty flag file → wsl:pressure (flag EXISTENCE is the alarm)',
    flag: '',
    expectToken: `${RED}⚠ wsl:pressure${RESET}` },

  // --- absent flag → SILENT ---
  { name: 'absent flag → segment silent',
    flag: null,
    expectToken: null },

  // --- typed flags (2026-12-09): the class picks the token ---
  { name: 'typed bash-swarm → wsl:bash=<bash_count>',
    flag: TYPED('bash process count critical (>400)', 451, 'bash-swarm', 'bash_count=451'),
    expectToken: `${RED}⚠ wsl:bash=451${RESET}` },
  { name: 'typed single-rss (the 2026-08-18 case: line 1 says bash=43) → wsl:rss=10333M, never wsl:bash=43',
    flag: TYPED('single-process rss critical (>8827 MB)', 43, 'single-rss', 'bash_count=43\ntrigger_pid=32760\ntrigger_rss_mb=10333'),
    expectToken: `${RED}⚠ wsl:rss=10333M${RESET}`, forbid: 'wsl:bash=43' },
  { name: 'typed orphan → wsl:orphan=<trigger_pid>',
    flag: TYPED('orphan process holding >2048 MB', 20, 'orphan', 'bash_count=20\ntrigger_rss_mb=3000\ntrigger_pid=4242'),
    expectToken: `${RED}⚠ wsl:orphan=4242${RESET}`, forbid: 'wsl:bash=20' },
  { name: 'typed slice → wsl:slice=<slice_pct>%',
    flag: TYPED('claude slice throttle critical (34000 MB >= 33792 MB, 110% of memory.high)', 20, 'slice', 'bash_count=20\nslice_mb=34000\nslice_high_mb=30720\nslice_pct=110'),
    expectToken: `${RED}⚠ wsl:slice=110%${RESET}`, forbid: 'wsl:bash=20' },
  { name: 'typed disk → wsl:disk-trip (no number: the live GB renders beside it from the state file)',
    flag: TYPED('WSL guest disk critical: 110.0 GB available on /', 20, 'disk', 'bash_count=20\nguest_avail_bytes=110000000000'),
    expectToken: `${RED}⚠ wsl:disk-trip${RESET}`, forbid: 'wsl:bash=20' },
  { name: 'typed single-rss missing its number → bare wsl:rss',
    flag: TYPED('single-process rss critical (>8827 MB)', 43, 'single-rss', 'bash_count=43'),
    expectToken: `${RED}⚠ wsl:rss${RESET}`, forbid: 'wsl:bash=43' },
  { name: 'typed unknown class → wsl:pressure, never the bash count',
    flag: TYPED('some future class', 43, 'unknown', 'bash_count=43'),
    expectToken: `${RED}⚠ wsl:pressure${RESET}`, forbid: 'wsl:bash=43' },

  // --- ack keyed on trip_id ---
  { name: 'ack with the flag\'s trip_id → silent',
    flag: TYPED('orphan process holding >2048 MB', 20, 'orphan', 'bash_count=20\ntrigger_pid=4242'),
    ack: `trip_id=${TRIP_ID}\nacked_ts=2026-12-09T20:00:00Z\n`,
    expectToken: null },
  { name: 'ack with an OLDER trip_id (a newer trip landed) → still renders',
    flag: TYPED('orphan process holding >2048 MB', 20, 'orphan', 'bash_count=20\ntrigger_pid=4242'),
    ack: 'trip_id=20261209T190000Z-111\n',
    expectToken: `${RED}⚠ wsl:orphan=4242${RESET}` },
  { name: 'legacy flag (no trip_id) ignores an ack file',
    flag: TRIP(447),
    ack: 'trip_id=\n',
    expectToken: `${RED}⚠ wsl:bash=447${RESET}` },
];

let pass = 0, fail = 0;

function check(name, ok, detail) {
  if (ok) { console.log(`  ✓ ${name}`); pass++; }
  else { console.log(`  ✗ ${name}`); if (detail) console.log(`      ${detail}`); fail++; }
}

for (const c of cases) {
  const out = runWith(c.flag, null, c.ack);
  // The forbidden sigil must NEVER appear, in EVERY state (fail-silent invariant).
  const sigilAbsent = !out.includes(WSL_SIGIL);
  let ok, detail;
  if (c.expectToken) {
    ok = out.includes(c.expectToken) && sigilAbsent && !(c.forbid && out.includes(c.forbid));
    detail = `expected token ${JSON.stringify(c.expectToken)} present${c.forbid ? `, ${JSON.stringify(c.forbid)} absent` : ''} + no sigil; output: ${JSON.stringify(out)}`;
  } else {
    // Silent: no `wsl:` label anywhere, and no sigil.
    ok = !out.includes(WSL_LABEL) && sigilAbsent;
    detail = `expected NO wsl: token + no sigil; output: ${JSON.stringify(out)}`;
  }
  check(c.name, ok, ok ? '' : detail);
}

// --- FIRST in front: with a coexisting fleet token (a known orange-208 front
// member, placed 5th), the wsl token must render BEFORE the fleet token. The
// wsl push is the FIRST line of the front[] assembly (before driftWarning), so
// its join-index precedes every other front member. ---
{
  const out = runWith(TRIP(512), j({ schema_version: 1, required_newly_missing: 3, computed_at: FRESH() }));
  const wslIdx = out.indexOf(`${RED}⚠ wsl:bash=512${RESET}`);
  const fleetIdx = out.indexOf(`${FLEET_GLYPH}3 ${FLEET_LABEL}`);
  const sigilAbsent = !out.includes(WSL_SIGIL);
  const ok = wslIdx >= 0 && fleetIdx >= 0 && wslIdx < fleetIdx && sigilAbsent;
  check('FIRST in front (wsl token precedes coexisting fleet token)', ok,
    ok ? '' : `wslIdx=${wslIdx} fleetIdx=${fleetIdx} sigilAbsent=${sigilAbsent}; output: ${JSON.stringify(out)}`);
}

console.log('---');
console.log(`PASS: ${pass}  FAIL: ${fail}`);
process.exit(fail);
