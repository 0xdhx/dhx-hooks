#!/usr/bin/env node
// Exercises statusline-wrapper's readWslPressureState() — the wsl-pressure CURRENT-STATE reader
// (2026-12-09). Producer: cross-repo health/scripts/wsl-pressure-check.sh, which overwrites
// ~/.local/state/wsl-stack/wsl-pressure-state (temp-then-rename) on every run that classified and
// leaves it untouched on a probe-BROKEN run. Its guest-disk lines give the statusline its first
// WARN-tier token, an exception to warn classes being log-only by operator ruling (docs/decisions.md
// 2026-12-09); its process tier gates the trip latch's meta-glyph participation (pinned by
// probe-statusline-metaglyph-front-agreement.js, not here). The probe asserts the render contract:
//   - disk warn present (low / growing / both) → orange-208 `wsl:disk <n>` token, the number the
//                                               producer's line names
//   - disk critical                            → RED `⚠ wsl:disk <n>GB` (beside its trip)
//   - disk warn absent (an ok or bash-only run) → no `wsl:disk` token
//   - disk warn beside a trip flag             → both render, distinct, trip FIRST
//   - a typed disk trip beside disk critical   → `⚠ wsl:disk-trip` then `⚠ wsl:disk 110GB`, one GB
//                                               figure on the line (2026-12-09 trip schema)
//   - an unparseable disk line                 → bare `wsl:disk` (never silent on a real line)
//   - pressure producer stale (pressure-dead)  → disk token STILL renders (last reading stays
//     or inside the boot grace (warming)          honest; the liveness token says it is stale)
//   - malformed / oversized / unreadable state → silent, and never a `⚠ wslState?` sigil
//   - the reader opens only the state file     → no pressure.log read on the render path
//                                               (the disk brief's criterion 2; D-14)
//   - the pure parse + token helpers           → null on a malformed body; `fault` is the
//                                               token on the critical tier only
//
// Side-effects on real $HOME are zero — each spawn runs in an isolated tmpdir.
//
// Backs docs/decisions.md 2026-12-09 wsl-pressure current-state row. Same runtime-assumption
// class as readWslProbeBroken / readWslPressure (file-read segment, no new HP). Structural twin of
// probe-statusline-wsl-probe-broken.js.
// Run: node tests/probes/probe-statusline-wsl-pressure-state.js
//
// SAFE_FOR_LIVE: yes   (uses `_make-fake-home` (mktemp + HOME + CLAUDE_CONFIG_DIR override per spawn); state/trip/pressure.log fixtures planted inside the tmp home; pins the boot grace OUT with DHX_WSL_UPTIME_MS so /proc/uptime is never consulted; never touches live ~/.local/state/wsl-stack or ~/.cache/dhx)
const { spawnSync } = require('child_process');
const fs = require('fs');
const path = require('path');
// AC-2 (2026-10-31): a spawn backstop whose expiry fails a cell scales by the runner's load factor
// (DHX_PROBE_LOAD_FACTOR, unset on a hand run → the declared bound).
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));
const _T5000 = scaled(5000);  // wrapper spawn backstop: on expiry stdout is empty and the cell fails

const WRAPPER = path.resolve(__dirname, '..', '..', 'dhx', 'statusline-wrapper.js');
const { makeFakeHome } = require('./_make-fake-home');
const { parseWslPressureState, wslDiskToken } = require(WRAPPER);

const RED = '\x1b[31m';
const ORANGE = '\x1b[38;5;208m';
const RESET = '\x1b[0m';
const DISK_LABEL = 'wsl:disk';
const SIGIL = '⚠ wslState?'; // the forbidden render — must NEVER appear

// The producer's marker lines, verbatim shapes from cross-repo health/scripts/wsl-stack.py.
const LOW = '! WSL guest disk low: 180.0 GB available on / - find what grew (du -xh / --max-depth=2, ~/.local/state/wsl-stack/cgroup-io.jsonl)';
const LOW_EDGE = '! WSL guest disk low: 199.9 GB available on / - find what grew (du -xh / --max-depth=2, ~/.local/state/wsl-stack/cgroup-io.jsonl)';
const GROW = '! WSL guest disk growing: 25.3 GiB/day sustained over 3 days; 760 GiB available lasts ~30 days at that rate - find the writer (du -xh / --max-depth=3, ~/.local/state/wsl-stack/cgroup-io.jsonl)';
const CRIT = '!! WSL guest disk critical: 110.0 GB available on / - the capped image fills to ENOSPC for every session; find the writer now (du -xh / --max-depth=2, ~/.local/state/wsl-stack/cgroup-io.jsonl)';
const STATE = (cls, proc, ...disk) => ['wsl-pressure-state v1', 'ts 2026-12-09T20:48:18Z', `class ${cls}`,
  `process ${proc}`, ...disk.map(d => `disk ${d}`)].join('\n') + '\n';
const TRIP = (n) => `2026-12-09T09:14:02Z !! WSL process-pressure CRITICAL: !! bash process count critical (>400) (bash=${n})`;
const TRIP_TOKEN = (n) => `${RED}⚠ wsl:bash=${n}${RESET}`;
const DEAD_MS = 95 * 60 * 1000; // mirrored from the wrapper's WSL_MONITOR_DEAD_MS, deliberately

// Each spawn plants `state` (a string, or { dir: true } for a directory at the path) unless null,
// plus an optional trip flag and optional producer logs aged by minutes (null = absent: with no
// logs and no stamp the liveness guard is silent with kind null, so nothing is suppressed).
// LAST: the previous spawn's exit status, signal and spawn error, so a check can tell a clean
// silent render from a child that crashed with empty stdout (2026-12-09 close review, AC-1).
let LAST = { status: null, signal: null, error: null };
function runWith({ state, trip = null, pressureMin = null, censusMin = null, uptimeMs = 72 * 3600 * 1000 }) {
  const tmp = makeFakeHome('dhx-wsl-pressure-state-');
  try {
    const dir = path.join(tmp, '.local', 'state', 'wsl-stack');
    fs.mkdirSync(dir, { recursive: true });
    const f = path.join(dir, 'wsl-pressure-state');
    if (state && typeof state === 'object' && state.dir) fs.mkdirSync(f);
    else if (state !== null) fs.writeFileSync(f, state);
    if (trip !== null) fs.writeFileSync(path.join(dir, 'wsl-pressure-trip.flag'), trip);
    const plant = (name, ageMin, body) => {
      if (ageMin === null) return;
      const p = path.join(dir, name);
      fs.writeFileSync(p, body);
      const when = new Date(Date.now() - ageMin * 60 * 1000);
      fs.utimesSync(p, when, when);
    };
    plant('pressure.log', pressureMin, '2026-12-09T11:15:16Z   ok    bash=33\n');
    plant('claude-cap-census.log', censusMin, '2026-12-09 06:15:16   ok    capped=3 uncapped=0 seam=capbin\n');
    const res = spawnSync(process.execPath, [WRAPPER], {
      input: JSON.stringify({ session_id: 'probe-wsl-pressure-state', version: '2.1.177' }),
      // DHX_WSL_UPTIME_MS pins the boot grace OUT (72h) by default, so /proc/uptime is never
      // consulted; the warming case passes a short uptime on purpose.
      env: { ...process.env, HOME: tmp, CLAUDE_CONFIG_DIR: path.join(tmp, '.claude'), DHX_WSL_UPTIME_MS: String(uptimeMs) },
      encoding: 'utf8',
      timeout: _T5000,
    });
    LAST = { status: res.status, signal: res.signal, error: res.error ? String(res.error) : null };
    return res.stdout || '';
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

let pass = 0, fail = 0;
function check(name, ok, detail) {
  if (ok) { console.log(`  ✓ ${name}`); pass++; }
  else { console.log(`  ✗ ${name}`); if (detail) console.log(`      ${detail}`); fail++; }
}
const has = (out, tok) => out.includes(tok) && !out.includes(SIGIL);

// --- the render contract, driven through the whole wrapper ---
{
  const tok = `${ORANGE}${DISK_LABEL} 180GB${RESET}`;
  const out = runWith({ state: STATE('warn', 'none', LOW) });
  check('disk low warn → orange `wsl:disk 180GB`', has(out, tok), `want ${JSON.stringify(tok)}; output: ${JSON.stringify(out)}`);
}
{
  const tok = `${ORANGE}${DISK_LABEL} 199GB${RESET}`;
  const out = runWith({ state: STATE('warn', 'none', LOW_EDGE) });
  check('199.9 GB floors to 199GB (never reads as the 200 bar)', has(out, tok), `output: ${JSON.stringify(out)}`);
}
{
  const tok = `${ORANGE}${DISK_LABEL} +25GiB/d${RESET}`;
  const out = runWith({ state: STATE('warn', 'none', GROW) });
  check('disk growth warn → orange `wsl:disk +25GiB/d`', has(out, tok), `output: ${JSON.stringify(out)}`);
}
{
  const tok = `${ORANGE}${DISK_LABEL} 180GB +25GiB/d${RESET}`;
  const out = runWith({ state: STATE('warn', 'warn', LOW, GROW) });
  check('low + growing (beside a bash-count warn) → one token carrying both numbers', has(out, tok), `output: ${JSON.stringify(out)}`);
}
{
  const tok = `${RED}⚠ ${DISK_LABEL} 110GB${RESET}`;
  const out = runWith({ state: STATE('crit', 'none', CRIT), trip: TRIP(21) });
  check('disk critical → RED `⚠ wsl:disk 110GB` beside its trip', has(out, tok) && out.includes(TRIP_TOKEN(21)), `output: ${JSON.stringify(out)}`);
}
{
  // 2026-12-09, typed flag: the disk trip's own token carries no number, so the live free-space
  // figure renders once, from the state file, beside a trip token that names the class.
  const tok = `${RED}⚠ ${DISK_LABEL} 110GB${RESET}`, trip = `${RED}⚠ wsl:disk-trip${RESET}`;
  const body = ['2026-12-09T09:14:02Z !! WSL process-pressure CRITICAL: !! WSL guest disk critical: 110.0 GB available on / (bash=21)',
    'trip_id=20261209T091402Z-77', 'trip_ts=2026-12-09T09:14:02Z', 'class=disk', 'bash_count=21', 'guest_avail_bytes=110000000000', ''].join('\n');
  const out = runWith({ state: STATE('crit', 'none', CRIT), trip: body });
  const ti = out.indexOf(trip), di = out.indexOf(tok);
  check('typed disk trip + disk critical → `⚠ wsl:disk-trip` then `⚠ wsl:disk 110GB`, one GB figure, no wsl:bash',
    ti >= 0 && di > ti && (out.match(/\d+GB/g) || []).length === 1 && !out.includes('wsl:bash=') && !out.includes(SIGIL),
    `tripIdx=${ti} diskIdx=${di}; output: ${JSON.stringify(out)}`);
}
{
  const out = runWith({ state: STATE('ok', 'none') });
  check('ok run (no disk line) → no wsl:disk token', !out.includes(DISK_LABEL) && !out.includes(SIGIL), `output: ${JSON.stringify(out)}`);
}
{
  const out = runWith({ state: STATE('warn', 'warn') });
  check('bash-only warn run (no disk line) → no wsl:disk token', !out.includes(DISK_LABEL) && !out.includes(SIGIL), `output: ${JSON.stringify(out)}`);
}
{
  const out = runWith({ state: null });
  check('no state file → no wsl:disk token', !out.includes(DISK_LABEL) && !out.includes(SIGIL), `output: ${JSON.stringify(out)}`);
}
{
  const tok = `${ORANGE}${DISK_LABEL} 180GB${RESET}`;
  const out = runWith({ state: STATE('warn', 'none', LOW), trip: TRIP(447) });
  const ti = out.indexOf(TRIP_TOKEN(447)), di = out.indexOf(tok);
  check('disk warn beside a trip flag → both render, DISTINCT, trip FIRST',
    ti >= 0 && di >= 0 && ti < di && !out.includes(SIGIL), `tripIdx=${ti} diskIdx=${di}; output: ${JSON.stringify(out)}`);
}
{
  const tok = `${ORANGE}${DISK_LABEL}${RESET}`;
  const out = runWith({ state: STATE('warn', 'none', '! WSL guest disk low: (format changed upstream)') });
  check('unparseable disk line → bare `wsl:disk` (never silent on a real line)', has(out, tok), `output: ${JSON.stringify(out)}`);
}
{
  const out = runWith({ state: STATE('warn', 'none', LOW), pressureMin: DEAD_MS / 60000 + 10, censusMin: 5 });
  const tok = `${ORANGE}${DISK_LABEL} 180GB${RESET}`;
  check('pressure producer stale → disk token STILL renders, beside wsl:pressure-dead',
    has(out, tok) && out.includes('wsl:pressure-dead'), `output: ${JSON.stringify(out)}`);
}
{
  const tok = `${ORANGE}${DISK_LABEL} 180GB${RESET}`;
  const out = runWith({ state: STATE('warn', 'none', LOW), uptimeMs: 5 * 60 * 1000 });
  check('inside the boot grace (warming) → disk token still renders', has(out, tok), `output: ${JSON.stringify(out)}`);
}
{
  const tok = `${ORANGE}${DISK_LABEL} 180GB${RESET}`;
  const out = runWith({ state: STATE('warn', 'none', LOW), pressureMin: 5, censusMin: 5 });
  check('pressure producer fresh → disk token renders', has(out, tok), `output: ${JSON.stringify(out)}`);
}

// --- malformed / unreadable: silent, never a sigil ---
for (const [name, state] of [
  ['bad header', 'wsl-pressure-state v2\nprocess none\ndisk ' + LOW + '\n'],
  ['no process line', 'wsl-pressure-state v1\nts x\ndisk ' + LOW + '\n'],
  ['empty file', ''],
  ['an empty disk record', STATE('warn', 'none', '')],
  ['a whitespace-only disk record', STATE('warn', 'none', '   ')],
  ['binary garbage', '\u0000\u0001\u0002 disk ! WSL guest disk low: 1.0 GB'],
  ['oversized (past 16 KiB)', STATE('warn', 'none', LOW) + 'x'.repeat(20 * 1024)],
  ['a directory at the path', { dir: true }],
]) {
  const out = runWith({ state });
  // A real render, not a crash: exit 0, no spawn error, and the meta-glyph the wrapper always
  // draws at column 0 (∙ or ⌃) — then no disk token and no sigil.
  const rendered = LAST.status === 0 && !LAST.error && /^\x1b\[[0-9;]*m[∙⌃]/.test(out);
  check(`malformed state (${name}) → renders normally, no disk token, no sigil`,
    rendered && !out.includes(DISK_LABEL) && !out.includes(SIGIL), `last=${JSON.stringify(LAST)} output: ${JSON.stringify(out)}`);
}

// --- the reader opens only the state file (criterion 2: no pressure.log parse on the render path) ---
{
  const src = fs.readFileSync(WRAPPER, 'utf8');
  const m = src.match(/\nfunction readWslPressureState\(\) \{[\s\S]*?\n\}\n/);
  const body = m ? m[0] : '';
  const reads = [...body.matchAll(/fs\.(\w+Sync)\(([^,)]+)/g)].map(r => `${r[1]}(${r[2].trim()})`);
  check('reader body found', !!m);
  check('reader opens only WSL_PRESSURE_STATE (stat + read), never pressure.log',
    reads.length === 2 && reads.every(r => r.endsWith('(WSL_PRESSURE_STATE)')) && !/WSL_PRESSURE_LOG|pressure\.log/.test(body),
    `reads = ${reads.join(', ')}`);
}

// --- the pure helpers ---
{
  check('parse: v1 body → process + disk lines',
    JSON.stringify(parseWslPressureState(STATE('warn', 'warn', LOW))) === JSON.stringify({ process: 'warn', disk: [LOW] }));
  check('parse: a body without a process line → null (unknown, never calm)', parseWslPressureState('wsl-pressure-state v1\n') === null);
  check('parse: a non-string → null', parseWslPressureState(undefined) === null);
  const w = wslDiskToken([LOW]);
  check('token: warn tier → fault is empty (lead time, not a current fault)', w.token !== '' && w.fault === '');
  const c = wslDiskToken([CRIT]);
  check('token: critical tier → fault equals the token', c.token !== '' && c.fault === c.token);
  check('token: no lines → empty token and fault', JSON.stringify(wslDiskToken([])) === JSON.stringify({ token: '', fault: '' }));
}

console.log('---');
console.log(`PASS: ${pass}  FAIL: ${fail}`);
process.exit(fail);
