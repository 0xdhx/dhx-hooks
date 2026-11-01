#!/usr/bin/env node
// A health reading nobody refreshed must not keep reading `ok` (2026-09-26).
//
// statusline-wrapper's readHealthCache() used to render ~/.cache/dhx/health.json with no
// age gate, so when the SessionStart check silently failed to run (e.g. a corrupt
// hooks.json on a CC version that reads the live manifest) the previous `ok` kept
// rendering as silence — healthy. The wrapper now judges a reading before trusting it:
// STALE when `checked` predates this CC process's start, or (health.json only) when
// hooks.json was modified after `checked`; unvouched readings render `health:?`
// (machine-wide) / `symlinks:?` (lane sidecar), and a stale reading's FAULTS still render.
// Nothing is judged inside the startup grace (drift-snapshot age < grace) or without a
// session_id.
//
// Controls: DHX_HEALTH_PROC_START_MS pins the process-start anchor (/proc is outside the
// fake $HOME), DHX_HOOKS_MANIFEST points at a fixture manifest whose mtime each case sets,
// DHX_HEALTH_STALE_GRACE_MS=0 judges on the first render. The two grace cases leave the
// grace at its default and drive the REAL anchor: render once (checkDrift writes the
// snapshot), backdate the snapshot, render again.
//
// RED against the pre-change wrapper: every case expecting `health:?`, and the stale-
// sidecar `symlinks:?` case, fail (stale `ok` shown as `ok`).
//
// Backs docs/decisions.md 2026-09-26 statusline health-staleness row.
// Run: node tests/probes/probe-health-stale-unknown.js

// SAFE_FOR_LIVE: yes   (uses `_make-fake-home` (mktemp + HOME + CLAUDE_CONFIG_DIR override per spawn); fixture manifest inside the tmp home; never reads or writes live `~/.cache/dhx`)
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
const S = (ms) => Math.floor(ms / 1000);
const PROC_START = NOW - 3600 * 1000;          // CC process started an hour ago
const FRESH = S(NOW) - 120;                    // checked two minutes ago (after PROC_START)
const STALE = S(PROC_START) - 2 * 3600;        // checked two hours before the process began
const OLD_MANIFEST = NOW - 24 * 3600 * 1000;

const HEALTHY = { worktree_patches: 'patched', read_guard: 'patched', claude_md: 'ok',
                  settings_chain: 'ok', hooks_wiring: 'ok' };
const strip = (s) => s.replace(/\x1b\[[0-9;]*m/g, '');

function render(tmp, envExtra, sessionId = 'probe-stale') {
  const env = { ...process.env, HOME: tmp, CLAUDE_CONFIG_DIR: path.join(tmp, '.claude'),
                DHX_HOOKS_MANIFEST: path.join(tmp, 'hooks.json') };
  delete env.DHX_HEALTH_STALE_GRACE_MS;
  delete env.DHX_HEALTH_PROC_START_MS;
  // The wrapper reads the managed mod policy live (2026-10-02); pin it in force so a policy
  // moved aside for a mods pilot cannot add a token to these renders. The fixture's ctime is
  // "now" and PROC_START above is an hour ago, so the restart hint is switched off too.
  env.DHX_MOD_POLICY_ROOT = path.join(__dirname, 'fixtures', 'mod-policy-in-force');
  env.DHX_MOD_POLICY_PROC_START_MS = 'none';
  Object.assign(env, envExtra);
  const input = sessionId ? { session_id: sessionId, version: '2.1.112' } : { version: '2.1.112' };
  const res = spawnSync(process.execPath, [WRAPPER], {
    input: JSON.stringify(input), env, encoding: 'utf8', timeout: _T10000,
  });
  return strip(res.stdout || '');
}

// c.health: object | null (no file) ; c.lane: {count, checked} ; c.manifestMtime: ms | null
function runCase(c) {
  const tmp = makeFakeHome('dhx-probe-stale-');
  try {
    const cacheDir = path.join(tmp, '.cache', 'dhx');
    if (c.health !== null) fs.writeFileSync(path.join(cacheDir, 'health.json'), JSON.stringify(c.health));
    const lane = c.lane || { count: 0, checked: FRESH };
    fs.writeFileSync(path.join(cacheDir, 'health-lane-default.json'), JSON.stringify({
      config_dir: fs.realpathSync(path.join(tmp, '.claude')),
      missing_symlinks: lane.count, plugin_keys: 'ok', checked: lane.checked,
    }));
    const manifest = path.join(tmp, 'hooks.json');
    fs.writeFileSync(manifest, '{"hooks":{}}');
    const mt = (c.manifestMtime ?? OLD_MANIFEST) / 1000;
    fs.utimesSync(manifest, mt, mt);

    const env = { DHX_HEALTH_PROC_START_MS: String(PROC_START) };
    if (c.grace === undefined) env.DHX_HEALTH_STALE_GRACE_MS = '0';
    let out = render(tmp, env, c.noSession ? null : 'probe-stale');
    if (c.agedSnapshot) {
      const snaps = fs.readdirSync(cacheDir).filter((f) => f.startsWith('drift-snapshot-probe-stale'));
      if (snaps.length === 0) return { out, setupFail: 'no drift snapshot written by the first render' };
      const t = (NOW - 5 * 60 * 1000) / 1000;
      for (const f of snaps) fs.utimesSync(path.join(cacheDir, f), t, t);
      out = render(tmp, env);
    }
    return { out };
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

const cases = [
  { name: 'fresh ok reading renders unchanged (no warning at all)',
    health: { ...HEALTHY, checked: FRESH },
    expect: [], reject: ['health:?', 'symlinks:?', '⚠'] },
  { name: 'stale ok (checked before process start) → health:?',
    health: { ...HEALTHY, checked: STALE },
    expect: ['health:?', '— /dhx:sym repair'] },
  { name: 'manifest modified after checked → health:?',
    health: { ...HEALTHY, checked: FRESH }, manifestMtime: NOW - 60 * 1000,
    expect: ['health:?'] },
  { name: 'manifest edit in the same second as the check is NOT stale',
    health: { ...HEALTHY, checked: FRESH }, manifestMtime: FRESH * 1000 + 700,
    expect: [], reject: ['health:?'] },
  { name: 'stale reading keeps its faults AND says health:?',
    health: { ...HEALTHY, hooks_wiring: 'BROKEN:2', checked: STALE },
    expect: ['hooks-wiring:BROKEN:2', 'health:?'] },
  { name: 'stale lane sidecar with 0 → symlinks:? (machine reading fresh)',
    health: { ...HEALTHY, checked: FRESH }, lane: { count: 0, checked: STALE },
    expect: ['symlinks:?'], reject: ['health:?'] },
  { name: 'stale lane sidecar with a fault keeps symlinks:3',
    health: { ...HEALTHY, checked: FRESH }, lane: { count: 3, checked: STALE },
    expect: ['symlinks:3'], reject: ['symlinks:?', 'health:?'] },
  { name: 'absent health.json, judged → health:?',
    health: null,
    expect: ['health:?'] },
  { name: 'health.json without a checked stamp, judged → health:?',
    health: { ...HEALTHY },
    expect: ['health:?'] },
  { name: 'checked within the clock-skew allowance of process start is NOT stale',
    health: { ...HEALTHY, checked: S(PROC_START) - 60 },
    expect: [], reject: ['health:?'] },
  { name: 'no session_id → not judged',
    health: { ...HEALTHY, checked: STALE }, noSession: true,
    expect: [], reject: ['health:?'] },
  { name: 'startup grace (default): first render is not judged',
    health: { ...HEALTHY, checked: STALE }, grace: 'default',
    expect: [], reject: ['health:?'] },
  { name: 'startup grace (default) elapsed: backdated drift snapshot → health:?',
    health: { ...HEALTHY, checked: STALE }, grace: 'default', agedSnapshot: true,
    expect: ['health:?'] },
];

let pass = 0, fail = 0;
for (const c of cases) {
  let { out, setupFail } = runCase(c);
  // A reject-only case passes vacuously on an empty render; an empty render is a fault.
  if (!setupFail && out.trim() === '') setupFail = 'wrapper rendered nothing';
  const missing = c.expect.filter((t) => !out.includes(t));
  const present = (c.reject || []).filter((t) => out.includes(t));
  if (!setupFail && missing.length === 0 && present.length === 0) {
    console.log(`  ✓ ${c.name}`);
    pass++;
  } else {
    console.log(`  ✗ ${c.name}`);
    if (setupFail) console.log(`      FAIL fixture setup: ${setupFail}`);
    if (missing.length) console.log(`      missing: ${JSON.stringify(missing)}`);
    if (present.length) console.log(`      must NOT contain: ${JSON.stringify(present)}`);
    console.log(`      output: ${JSON.stringify(out)}`);
    fail++;
  }
}

console.log('---');
console.log(`PASS: ${pass}  FAIL: ${fail}`);
process.exit(fail);
