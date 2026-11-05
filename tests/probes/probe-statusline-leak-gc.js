#!/usr/bin/env node
// Exercises the status line's `⚠ leak-gc:stale <N>d` token (decisions.md 2026-11-05 janitor budget
// row, operator choice "Token on refresh") by spawning the WHOLE wrapper on a fake HOME, and, for
// the end-to-end cells, the REAL janitor against the same state dir, so the writer and the reader
// are held to one contract rather than to a stamp this probe invented.
//   - a stale recorded failure surfaces; a fresh one stays silent
//   - retries keep the original time, so repeated failures still age into the token
//   - a sweep killed before it could record anything still surfaces (SIGKILL by a stat shim)
//   - a completed sweep clears it; a stamp a completed sweep failed to remove stays silent
//   - absent or malformed state is silent, never a `⚠ leakGc?` sigil
//   - the token never lights the meta-glyph: same glyph as the clean case in every cell
// Reader time advances with no janitor run: the janitor writes under DHX_AGENT_LEAK_GC_NOW and the
// wrapper reads with the real clock, so 25 h pass between them without a sleep.
// Side-effects on real $HOME are zero: each spawn runs in an isolated tmpdir.
// Run: node tests/probes/probe-statusline-leak-gc.js
//
// SAFE_FOR_LIVE: yes   (uses `_make-fake-home` (mktemp + HOME override per spawn); fully sandboxed)
// HERMETIC_TIER: yes
// LIVE_RUNTIME: no
const { spawnSync } = require('child_process');
const fs = require('fs');
const path = require('path');
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));
const _T5000 = scaled(5000);   // wrapper spawn backstop: on expiry stdout is empty and the cell fails
const _T10000 = scaled(10000); // janitor spawn backstop

const REPO = path.resolve(__dirname, '..', '..');
const WRAPPER = process.env.DHX_PROBE_WRAPPER || path.join(REPO, 'dhx', 'statusline-wrapper.js');
const GC = path.join(REPO, 'scripts', 'agent-leak-cache-gc.sh');
const { makeFakeHome } = require('./_make-fake-home');
const { leakGcToken } = require(WRAPPER);

const TOKEN = /⚠ leak-gc:stale (\d+)d/;
const SIGIL = '⚠ leakGc?';
const GREEN_DOT = '\x1b[2;38;5;70m∙\x1b[0m';
const YELLOW_UP = '\x1b[38;5;220m⌃\x1b[0m';
const NOW = Math.floor(Date.now() / 1000);
const H = 3600;

let pass = 0;
let fail = 0;
function check(name, ok, detail) {
  if (ok) { console.log(`OK   ${name}`); pass += 1; } else { console.log(`FAIL ${name}${detail ? ` (${detail})` : ''}`); fail += 1; }
}

const stateDir = (home) => path.join(home, '.cache', 'dhx', 'hooks', 'agent-leak-gc');
function plant(home, files) {
  fs.mkdirSync(stateDir(home), { recursive: true });
  for (const [name, body] of Object.entries(files)) fs.writeFileSync(path.join(stateDir(home), name), body);
}
function render(home) {
  const res = spawnSync(process.execPath, [WRAPPER], {
    input: JSON.stringify({ session_id: 'probe-leak-gc', version: '2.1.112' }),
    env: { ...process.env, HOME: home, CLAUDE_CONFIG_DIR: path.join(home, '.claude') },
    encoding: 'utf8',
    timeout: _T5000,
  });
  return res.stdout || '';
}
const glyph = (out) => (out.startsWith(YELLOW_UP) ? 'up' : out.startsWith(GREEN_DOT) ? 'dot' : '?');
// A CLEAN lane sidecar: without one the advisory tail reads `symlinks:?`, which lights the glyph on
// its own, and a "same glyph as the clean case" cell could never fail (the front-agreement probe's
// note on this). [0] holds that fixture to ∙, so the glyph cells below can go red.
function withHome(fn) {
  const home = makeFakeHome('dhx-leakgc-probe-');
  try {
    fs.writeFileSync(path.join(home, '.cache', 'dhx', 'health-lane-default.json'), JSON.stringify({
      config_dir: fs.realpathSync(path.join(home, '.claude')),
      missing_symlinks: 0,
      checked: 0,
    }));
    return fn(home);
  } finally { fs.rmSync(home, { recursive: true, force: true }); }
}
function janitor(home, env, extra) {
  // A fixture cache and config root inside the fake HOME, one gone session, and no pid-files.
  const cache = path.join(home, '.cache', 'dhx');
  const cfg = path.join(home, 'cfg');
  fs.mkdirSync(path.join(cfg, 'sessions'), { recursive: true });
  fs.mkdirSync(path.join(cfg, 'projects', '-repo'), { recursive: true });
  const sid = '00000001-0000-4000-8000-000000000001';
  const old = new Date((NOW - 40 * 24 * H) * 1000);
  const transcript = path.join(cfg, 'projects', '-repo', `${sid}.jsonl`);
  if (!fs.existsSync(transcript)) { fs.writeFileSync(transcript, '{}\n'); fs.utimesSync(transcript, old, old); }
  const rec = path.join(cache, `agent-leak-${sid}-1000000001.pre`);
  if (!fs.existsSync(rec)) { fs.writeFileSync(rec, ''); fs.utimesSync(rec, old, old); }
  const scrubbed = { ...process.env };
  delete scrubbed.DHX_HOOKS_CACHE_DIR;
  delete scrubbed.DHX_AGENT_LEAK_MAILBOX_DIR;
  return spawnSync(extra ? extra.cmd : 'bash', extra ? extra.args : [GC], {
    env: {
      ...scrubbed,
      ...(extra ? extra.env : {}),
      HOME: home,
      DHX_AGENT_LEAK_GC_CONFIG_ROOTS: cfg,
      DHX_AGENT_LEAK_GC_PROC: path.join(home, 'noproc'),
      ...env,
    },
    encoding: 'utf8',
    timeout: _T10000,
  });
}

const CLEAN = withHome((home) => glyph(render(home)));
check('[0] fixture: the clean case renders ∙, so a lit glyph is visible', CLEAN === 'dot', `clean=${CLEAN}`);

// --- reader cells: planted state, the wrapper alone ----------------------------------------------
const cells = [
  { name: '[1a] no state dir → silent', files: null, token: null },
  { name: '[1b] a fresh failure (1 h) → silent', files: { 'first-unresolved': `${NOW - H}\n` }, token: null },
  { name: '[1c] just under 24 h → silent', files: { 'first-unresolved': `${NOW - 24 * H + 120}\n` }, token: null },
  { name: '[1d] a stale failure (25 h) → token', files: { 'first-unresolved': `${NOW - 25 * H}\n` }, token: '1' },
  { name: '[1e] 3 days → the age reads 3d', files: { 'first-unresolved': `${NOW - 73 * H}\n` }, token: '3' },
  { name: '[1f] stale stamp, older than last-complete → silent (a completion whose rm failed)', files: { 'first-unresolved': `${NOW - 50 * H}\n`, 'last-complete': `${NOW - 2 * H}\n` }, token: null },
  { name: '[1g] stale stamp, newer than last-complete → token', files: { 'first-unresolved': `${NOW - 50 * H}\n`, 'last-complete': `${NOW - 60 * H}\n` }, token: '2' },
  { name: '[1h] malformed stamp → silent', files: { 'first-unresolved': 'not-a-time\n' }, token: null },
  { name: '[1i] empty stamp → silent', files: { 'first-unresolved': '' }, token: null },
  { name: '[1j] a torn stamp with a trailing fragment → silent', files: { 'first-unresolved': `${NOW - 25 * H}\n17` }, token: null },
  { name: '[1k] malformed last-complete reads as no completion → token', files: { 'first-unresolved': `${NOW - 25 * H}\n`, 'last-complete': 'junk' }, token: '1' },
  { name: '[1l] a future stamp → silent', files: { 'first-unresolved': `${NOW + 30 * H}\n` }, token: null },
];
for (const c of cells) {
  const out = withHome((home) => { if (c.files) plant(home, c.files); return render(home); });
  const m = TOKEN.exec(out);
  const got = m ? m[1] : null;
  check(c.name, got === c.token && !out.includes(SIGIL) && glyph(out) === CLEAN, `token=${got} want=${c.token} glyph=${glyph(out)} clean=${CLEAN}`);
}
withHome((home) => {
  fs.mkdirSync(path.join(stateDir(home), 'first-unresolved'), { recursive: true });   // a dir where a file belongs
  const out = render(home);
  check('[1m] an unreadable stamp (a directory) → silent, no sigil', !TOKEN.test(out) && !out.includes(SIGIL), out.slice(0, 80));
});

// --- the rendered token itself -------------------------------------------------------------------
const tok = leakGcToken(NOW - 3650 * 24 * H, 0, NOW);
const visible = tok.replace(/\x1b\[[0-9;]*m/g, '');
check('[2a] the token is one red span under 40 visible columns at 10 years', tok.startsWith('\x1b[31m⚠ ') && tok.endsWith('\x1b[0m') && visible.length < 40, visible);
check('[2b] the boundary is inclusive at exactly 24 h', leakGcToken(NOW - 24 * H, 0, NOW) !== '' && leakGcToken(NOW - 24 * H + 1, 0, NOW) === '');
check('[2c] a stamp equal to last-complete is resolved', leakGcToken(NOW - 30 * H, NOW - 30 * H, NOW) === '');

// --- end to end: the real janitor writes, the wrapper reads ---------------------------------------
withHome((home) => {
  const r = janitor(home, { DHX_AGENT_LEAK_GC_NOW: String(NOW), DHX_AGENT_LEAK_GC_DEADLINE_MS: '0' });
  check('[3a] a fresh recorded failure from the real janitor stays silent', r.status === 0 && !TOKEN.test(render(home)) && fs.existsSync(path.join(stateDir(home), 'last-failure')));
});
withHome((home) => {
  const r = janitor(home, { DHX_AGENT_LEAK_GC_NOW: String(NOW - 25 * H), DHX_AGENT_LEAK_GC_DEADLINE_MS: '0' });
  const m = TOKEN.exec(render(home));
  check('[3b] the same failure 25 h later surfaces, with no janitor run between', r.status === 0 && m && m[1] === '1');
});
withHome((home) => {
  // Hourly retries, each overwriting last-failure: the warning must not be postponed by them.
  for (const age of [30, 20, 10, 1]) {
    janitor(home, { DHX_AGENT_LEAK_GC_NOW: String(NOW - age * H), DHX_AGENT_LEAK_GC_DEADLINE_MS: '0' });
  }
  const failed = Number(fs.readFileSync(path.join(stateDir(home), 'last-failure'), 'utf8').split(' ')[0]);
  const m = TOKEN.exec(render(home));
  check('[3c] repeated failures keep the original time: a failure 1 h old still surfaces a 30 h episode', failed === NOW - H && m && m[1] === '1', `failed=${failed}`);
});
withHome((home) => {
  // SIGKILL by a stat shim, before the janitor can record anything: no failure, no row, one stamp.
  const shim = path.join(home, 'shim');
  fs.mkdirSync(shim);
  const pidf = path.join(home, 'gc.pid');
  fs.writeFileSync(path.join(shim, 'stat'), `#!/bin/sh\nkill -KILL "$(/bin/cat '${pidf}')"\nexit 1\n`, { mode: 0o755 });
  // A relay lock dir, so the kill lands on the very first read a due run makes (close review, round 2).
  fs.mkdirSync(path.join(home, '.cache', 'dhx', 'agent-leak-verdict-00000001-0000-4000-8000-000000000001-aaaaaaaaaaaaaaaa.lock'));
  const r = janitor(home, { DHX_AGENT_LEAK_GC_NOW: String(NOW - 25 * H) }, {
    cmd: 'bash',
    args: ['-c', 'echo $$ > "$1"; exec bash "$2"', '_', pidf, GC],
    env: { PATH: `${shim}:${process.env.PATH}` },
  });
  const killed = r.signal === 'SIGKILL' || r.status === 137;
  const noFailure = !fs.existsSync(path.join(stateDir(home), 'last-failure'));
  check('[3d] a sweep killed before it could record a failure surfaces too', killed && noFailure && TOKEN.test(render(home)), `signal=${r.signal} status=${r.status} noFailure=${noFailure}`);
  const r2 = janitor(home, { DHX_AGENT_LEAK_GC_NOW: String(NOW) });
  const out = render(home);
  check('[3e] a completed sweep clears the token and removes the stamp', r2.status === 0 && !TOKEN.test(out) && !fs.existsSync(path.join(stateDir(home), 'first-unresolved')));
});

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
