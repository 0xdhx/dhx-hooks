#!/usr/bin/env node
// The fleet and watch-health statusline readers must not render an unvouched cache as
// health (2026-09-26).
//
// readFleetFeed() and readWatchHealth() used to return '' for a stale cache — the same
// render as zero drift / a healthy watch verdict, so a producer that stopped running
// looked like an all-clear. Now:
//   fleet  — stale (>= 48h) renders `conv:?` and withholds the count (D-03d: "newly"
//            decays); absent / malformed renders `conv:?` only with install evidence
//            (the dhx-fleet.timer systemd stamp); without it, silent.
//   watch  — stale when computed_at predates this CC process (the health.json rule,
//            healthReadingStale), renders `watch:?` AND keeps its faults; a cache older
//            than 1h but written after the process started is NOT stale (a quiet hour);
//            absent / malformed renders `watch:?` only when the computer is installed
//            (~/.claude/dhx-tools/dhx-watch-health.cjs); nothing is judged inside the
//            startup grace.
//
// Controls: DHX_HEALTH_PROC_START_MS pins the process-start anchor (/proc is outside
// the fake $HOME); DHX_HEALTH_STALE_GRACE_MS=0 judges on the first render, except the
// grace case, which leaves it at its default.
//
// RED against the pre-change wrapper: every case expecting `conv:?` or `watch:?`, and
// the stale-with-faults watch case.
//
// Backs docs/decisions.md 2026-09-26 fleet/watch-health staleness row.
// Run: node tests/probes/probe-fleet-watch-stale-unknown.js

// SAFE_FOR_LIVE: yes   (uses `_make-fake-home` (mktemp + HOME + CLAUDE_CONFIG_DIR override per spawn); the fleet timer stamp and the watch computer marker are planted inside the tmp home; never reads or writes live `~/.cache/dhx`)
const { spawnSync } = require('child_process');
const fs = require('fs');
const path = require('path');
// AC-2 (2026-10-31): a spawn backstop whose expiry fails a cell scales by the runner's load factor
// (DHX_PROBE_LOAD_FACTOR, unset on a hand run → the declared bound).
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));
const _T10000 = scaled(10000);  // wrapper spawn backstop: on expiry stdout is empty and the cell fails

const WRAPPER = path.resolve(__dirname, '..', '..', 'dhx', 'statusline-wrapper.js');
const { makeFakeHome } = require('./_make-fake-home');

const NOW = Date.now();
const PROC_START = NOW - 6 * 3600 * 1000;              // CC process started 6h ago
const iso = (ms) => new Date(ms).toISOString();
const strip = (s) => s.replace(/\x1b\[[0-9;]*m/g, '');
const j = (o) => JSON.stringify(o);

// c.fleet / c.watch: string (file body) | null (absent) | undefined (leave absent, don't care)
function run(c) {
  const tmp = makeFakeHome('dhx-probe-fw-stale-');
  try {
    const cacheDir = path.join(tmp, '.cache', 'dhx');
    if (typeof c.fleet === 'string') fs.writeFileSync(path.join(cacheDir, 'fleet-statusline.json'), c.fleet);
    if (typeof c.watch === 'string') fs.writeFileSync(path.join(cacheDir, 'dhx-watch-health.json'), c.watch);
    if (c.fleetStamp) {
      const d = path.join(tmp, '.local', 'share', 'systemd', 'timers');
      fs.mkdirSync(d, { recursive: true });
      fs.writeFileSync(path.join(d, 'stamp-dhx-fleet.timer'), '');
    }
    if (c.watchInstalled) {
      const d = path.join(tmp, '.claude', 'dhx-tools');
      fs.mkdirSync(d, { recursive: true });
      fs.writeFileSync(path.join(d, 'dhx-watch-health.cjs'), '// marker\n');
    }
    const env = { ...process.env, HOME: tmp, CLAUDE_CONFIG_DIR: path.join(tmp, '.claude'),
                  DHX_HEALTH_PROC_START_MS: String(PROC_START) };
    delete env.DHX_HEALTH_STALE_GRACE_MS;
    if (!c.defaultGrace) env.DHX_HEALTH_STALE_GRACE_MS = '0';
    const res = spawnSync(process.execPath, [WRAPPER], {
      input: j({ session_id: 'probe-fw-stale', version: '2.1.112' }),
      env, encoding: 'utf8', timeout: _T10000,
    });
    return strip(res.stdout || '');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

const fleet = (n, ageH) => j({ schema_version: 1, required_newly_missing: n, computed_at: iso(NOW - ageH * 3600 * 1000) });
const watch = (computedMs, extra = {}) => j({ schema_version: 1, computed_at: iso(computedMs),
  timer_stale: false, polls_degraded: false, failing_items: [], ...extra });
const FAIL2 = { timer_stale: true, failing_items: [{ url: 'a' }, { url: 'b' }] };
const AFTER = PROC_START + 60 * 1000;                    // written just after the process started
const BEFORE = PROC_START - 3 * 3600 * 1000;             // written 3h before it

const cases = [
  // ── fleet ──
  { name: 'fleet fresh zero → silent', fleet: fleet(0, 1), fleetStamp: true,
    expect: [], reject: ['conv:?', '▼'] },
  { name: 'fleet fresh count 3 → ▼3 conv, no unknown', fleet: fleet(3, 1), fleetStamp: true,
    expect: ['▼3 conv'], reject: ['conv:?'] },
  { name: 'fleet stale (49h, count 5) → conv:?, count withheld', fleet: fleet(5, 49),
    expect: ['conv:?'], reject: ['▼5'] },
  { name: 'fleet absent + timer stamp → conv:?', fleet: null, fleetStamp: true,
    expect: ['conv:?'] },
  { name: 'fleet absent, never installed (no stamp) → silent', fleet: null,
    expect: [], reject: ['conv:?'] },
  { name: 'fleet malformed + timer stamp → conv:?', fleet: 'not json {{', fleetStamp: true,
    expect: ['conv:?'] },
  // ── watch-health ──
  { name: 'watch fresh healthy → silent', watch: watch(AFTER), watchInstalled: true,
    expect: [], reject: ['watch:'] },
  // Carries faults so it discriminates: the retired 1h window hid them (silent), the
  // process rule shows them without an unknown marker. A healthy cache here would
  // pass against both wrappers.
  { name: 'watch >1h old but written after process start → NOT stale, faults show',
    watch: watch(NOW - 3 * 3600 * 1000, FAIL2), watchInstalled: true,
    expect: ['watch:2fail'], reject: ['watch:?'] },
  { name: 'watch predates process start, healthy → watch:?', watch: watch(BEFORE), watchInstalled: true,
    expect: ['watch:?'] },
  { name: 'watch predates process start with faults → watch:? + faults kept', watch: watch(BEFORE, FAIL2),
    watchInstalled: true, expect: ['watch:?', 'watch:stale', 'watch:2fail'] },
  { name: 'watch fresh with a failing item → watch:2fail, no unknown', watch: watch(AFTER, FAIL2),
    watchInstalled: true, expect: ['watch:2fail'], reject: ['watch:?'] },
  { name: 'watch absent + computer installed → watch:?', watch: null, watchInstalled: true,
    expect: ['watch:?'] },
  { name: 'watch absent, computer not installed → silent', watch: null,
    expect: [], reject: ['watch:'] },
  { name: 'watch malformed + computer installed → watch:?', watch: 'not json {{', watchInstalled: true,
    expect: ['watch:?'] },
  { name: 'watch startup grace (default): first render not judged', watch: watch(BEFORE),
    watchInstalled: true, defaultGrace: true, expect: [], reject: ['watch:?'] },
];

let pass = 0, fail = 0;
for (const c of cases) {
  const out = run(c);
  const problems = [];
  // A reject-only case passes vacuously on an empty render.
  if (out.trim() === '') problems.push('wrapper rendered nothing');
  if (out.includes('⚠ fleet?') || out.includes('⚠ watch?')) problems.push('segment sigil rendered');
  const missing = c.expect.filter((t) => !out.includes(t));
  const present = (c.reject || []).filter((t) => out.includes(t));
  if (missing.length) problems.push(`missing ${JSON.stringify(missing)}`);
  if (present.length) problems.push(`must NOT contain ${JSON.stringify(present)}`);
  if (problems.length === 0) {
    console.log(`  ✓ ${c.name}`);
    pass++;
  } else {
    console.log(`  ✗ ${c.name}`);
    console.log(`      ${problems.join('; ')}`);
    console.log(`      output: ${JSON.stringify(out)}`);
    fail++;
  }
}

console.log('---');
console.log(`PASS: ${pass}  FAIL: ${fail}`);
process.exit(fail);
