// Probe: recordCacheTelemetry — cache-event + quota-snapshot spool writers
// (arc N7, manifest Item C as amended by the N5 review).
// Backs docs/decisions.md 2026-08-15 N7 bust-signal row and the accepted
// refinements f15/f29 (rows tagged {profile, session, resets_at}), f16 (log on
// main-chain advance, not only value change; suppress timer-only repeats),
// f28 (per-session spools + deterministic event IDs), f31/f61 (0600 files,
// 0700 dirs, rotation/retention bounds). Since 2026-09-16 also backs the
// P0-b row (docs/decisions.md 2026-09-16): additive event fields
// input/output/c1h/c5m/stop, snapshot rl_keys/rl_extra, raw float pct, and
// the 400-day retention default.
//
// Since 2026-09-18 also backs the SPOOL_SWEEP_DIRS ownership-table row
// (docs/decisions.md 2026-09-18): scenario [S] below derives its retention
// coverage FROM the exported table instead of naming the directories its
// author remembered. The arms above it did the latter, and that is why the
// cache-telemetry call site could be dead from 2026-08-15 to 2026-09-18 while
// this probe stayed green — both its retention assertions used .jsonl fixtures
// in cache-events, and it even WROTE state-${SID}.json into the unreachable
// directory without ever asserting that file was reachable.
// Run: node tests/probes/probe-cache-telemetry-spools.js

// SAFE_FOR_LIVE: yes   (all writes under a mkdtemp dir via DHX_CACHE_TELEMETRY_DIR override; never touches live ~/.cache/dhx)
const fs = require('fs');
const path = require('path');
const os = require('os');

const TMP = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-cache-telemetry-'));
process.env.DHX_CACHE_TELEMETRY_DIR = TMP;
process.env.CLAUDE_CONFIG_DIR = '/home/probe/.ccs/instances/q'; // profile letter q

const wrapper = require(path.join(__dirname, '..', '..', 'dhx', 'statusline-wrapper.js'));
const { parseTranscriptTail, recordCacheTelemetry, telemetryProfileLetter } = wrapper;

process.on('exit', () => { try { fs.rmSync(TMP, { recursive: true, force: true }); } catch { /* nothing */ } });

let pass = 0, fail = 0;
function ok(name, cond) {
  if (cond) { console.log(`OK   ${name}`); pass++; }
  else { console.log(`FAIL ${name}`); fail++; }
}

function rec(ts, req, mid, usage, diag, stop) {
  return JSON.stringify({
    type: 'assistant', isSidechain: false, timestamp: ts, requestId: req,
    uuid: `u-${req}-${mid}`, effort: 'medium', version: '2.1.233',
    message: { id: mid, model: 'claude-fable-5', stop_reason: stop || 'end_turn', usage, diagnostics: diag || null },
  }) + '\n';
}
const warm = (r) => ({ input_tokens: 5, cache_read_input_tokens: r, cache_creation_input_tokens: 900,
  cache_creation: { ephemeral_1h_input_tokens: 900, ephemeral_5m_input_tokens: 0 } });

const tp = path.join(TMP, 't.jsonl');
fs.writeFileSync(tp, rec('2026-08-15T10:00:00.000Z', 'r1', 'm1', warm(150000)));
let tail = parseTranscriptTail(tp);

// Session ids are uuid-shaped in production — verified 2026-09-17 by two
// independent routes over the live cache: 1560/1560 in cache-telemetry
// (`state-<sid>.json`) and 1477/1477 in cache-events (`<profile>-<sid>.jsonl`).
// The fixture was `probe-sess-1234` until 2026-09-18; that shape does not occur
// in production and made [S7] read the sweep as broken when it was the fixture
// that was wrong.
const SID = 'f47ac10b-58cc-4372-a567-0e02b2c3d479';
const RL = { five_hour: { used_percentage: 42, resets_at: 1765000000 }, seven_day: { used_percentage: 12, resets_at: 1765400000 } };
const data = { session_id: SID, version: '2.1.233', rate_limits: RL };

ok('profile letter derived from CLAUDE_CONFIG_DIR', telemetryProfileLetter() === 'q');

// --- advance gating (f16) ----------------------------------------------------
recordCacheTelemetry(data, tail);
recordCacheTelemetry(data, tail);   // timer-only repeat: same newest key
const evFile = path.join(TMP, 'cache-events', `q-${SID}.jsonl`);
const readLines = (p) => fs.readFileSync(p, 'utf8').trim().split('\n').filter(Boolean);
ok('one event row after two refreshes of the same call (timer repeat suppressed)',
  readLines(evFile).length === 1);

const snapDir = path.join(TMP, 'quota-snapshots');
const snapFile = path.join(snapDir, fs.readdirSync(snapDir)[0]);
ok('one snapshot row after two refreshes', readLines(snapFile).length === 1);

// Main-chain advance with UNCHANGED utilization still writes (f16).
fs.appendFileSync(tp, rec('2026-08-15T10:05:00.000Z', 'r2', 'm2', warm(151000)));
tail = parseTranscriptTail(tp);
recordCacheTelemetry(data, tail);   // same RL values, new call
ok('advance with unchanged utilization writes a snapshot row (f16)',
  readLines(snapFile).length === 2);
ok('advance writes a second event row', readLines(evFile).length === 2);

// --- row content -------------------------------------------------------------
const rows = readLines(evFile).map(JSON.parse);
ok('deterministic event id = session:requestId:messageId',
  rows[1].id === `${SID}:r2:m2`);
ok('event row carries schema v, profile, class, ttl_bucket',
  rows[1].v === 1 && rows[1].profile === 'q' && rows[1].class === 'WARM' && rows[1].ttl_bucket === '1h');
const snaps = readLines(snapFile).map(JSON.parse);
ok('snapshot row tagged {profile, session, resets_at} (f15/f29)',
  snaps[1].profile === 'q' && snaps[1].session === SID &&
  snaps[1].five_hour.resets_at === 1765000000 && snaps[1].seven_day.resets_at === 1765400000);
ok('snapshot row keyed to the advancing event', snaps[1].event_key === 'r2:m2');

// --- permissions (f31/f61) ---------------------------------------------------
ok('event spool mode 0600', (fs.statSync(evFile).mode & 0o777) === 0o600);
ok('snapshot spool mode 0600', (fs.statSync(snapFile).mode & 0o777) === 0o600);
ok('spool dir mode 0700', (fs.statSync(path.join(TMP, 'cache-events')).mode & 0o777) === 0o700);

// --- guards ------------------------------------------------------------------
recordCacheTelemetry({ session_id: '../evil', rate_limits: RL }, tail);
ok('path-escaping session_id refused',
  !fs.existsSync(path.join(TMP, 'cache-events', 'q-..' )) &&
  readLines(evFile).length === 2);
recordCacheTelemetry({ rate_limits: RL }, tail);
ok('absent session_id is a no-op', readLines(evFile).length === 2);
recordCacheTelemetry(data, null);
ok('null tail is a no-op', readLines(evFile).length === 2);

// --- 2026-09-16 additive fields (P0-b) ----------------------------------------
// Event row: usage fields the transcript carries — present → on the row.
fs.appendFileSync(tp, rec('2026-08-15T10:10:00.000Z', 'r3', 'm3', {
  input_tokens: 17, output_tokens: 4321, cache_read_input_tokens: 151000, cache_creation_input_tokens: 1200,
  cache_creation: { ephemeral_1h_input_tokens: 900, ephemeral_5m_input_tokens: 300 },
}, null, 'tool_use'));
tail = parseTranscriptTail(tp);
const RL_EXTRA = { five_hour: { used_percentage: 28.999999999999996, resets_at: 1765000000 },
  seven_day: { used_percentage: 12, resets_at: 1765400000 },
  seven_day_opus: { used_percentage: 3, resets_at: 1765400000 } };
recordCacheTelemetry({ session_id: SID, version: '2.1.273', rate_limits: RL_EXTRA }, tail);
const ev3 = readLines(evFile).map(JSON.parse).pop();
ok('event row carries input/output/c1h/c5m/stop from the transcript usage block',
  ev3.input === 17 && ev3.output === 4321 && ev3.c1h === 900 && ev3.c5m === 300 && ev3.stop === 'tool_use');
ok('event row keeps the legacy ttl_bucket alongside the raw split (additive)', ev3.ttl_bucket === '1h');
const sn3 = readLines(snapFile).map(JSON.parse).pop();
ok('snapshot row records every rate_limits key, sorted (rl_keys)',
  JSON.stringify(sn3.rl_keys) === JSON.stringify(['five_hour', 'seven_day', 'seven_day_opus']));
ok('snapshot row carries an unprojected rate_limits key raw (rl_extra)',
  sn3.rl_extra && sn3.rl_extra.seven_day_opus && sn3.rl_extra.seven_day_opus.used_percentage === 3);
ok('snapshot pct is stored AS RECEIVED (28.999999999999996 not rounded, not floored)',
  sn3.five_hour.pct === 28.999999999999996);
ok('schema version unchanged (v:1, additive only)', ev3.v === 1 && sn3.v === 1);
// Absent → row unchanged in shape: rl_keys lists only the two sides, no rl_extra key, usage fields default to 0/null.
fs.appendFileSync(tp, rec('2026-08-15T10:15:00.000Z', 'r4', 'm4', { cache_read_input_tokens: 152000, cache_creation_input_tokens: 0 }));
tail = parseTranscriptTail(tp);
recordCacheTelemetry(data, tail);
const ev4 = readLines(evFile).map(JSON.parse).pop();
const sn4 = readLines(snapFile).map(JSON.parse).pop();
ok('absent usage fields default to 0 / null, never undefined',
  ev4.input === 0 && ev4.output === 0 && ev4.c1h === 0 && ev4.c5m === 0 && ev4.stop === 'end_turn');
ok('with only the two known sides, rl_keys = [five_hour, seven_day] and rl_extra is absent',
  JSON.stringify(sn4.rl_keys) === JSON.stringify(['five_hour', 'seven_day']) && !('rl_extra' in sn4));

// --- retention sweep (default 400 days since 2026-09-16; was 30) -------------
const oldFile = path.join(TMP, 'cache-events', 'q-ancient.jsonl');
fs.writeFileSync(oldFile, '{"v":1}\n');
const old = (Date.now() - 500 * 86400_000) / 1000;
fs.utimesSync(oldFile, old, old);
const keepFile = path.join(TMP, 'cache-events', 'q-recent.jsonl');
fs.writeFileSync(keepFile, '{"v":1}\n');
const fortyDays = (Date.now() - 40 * 86400_000) / 1000;
fs.utimesSync(keepFile, fortyDays, fortyDays);
// Force the sweep window open by aging the state file's lastSweepMs.
const stateFile = path.join(TMP, 'cache-telemetry', `state-${SID}.json`);
const st = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
st.lastSweepMs = Date.now() - 2 * 86400_000;
st.lastEventKey = 'stale';           // let the next call advance
fs.writeFileSync(stateFile, JSON.stringify(st));
recordCacheTelemetry(data, tail);
ok('retention sweep removes >400d spool files', !fs.existsSync(oldFile));
ok('retention sweep KEEPS a 40-day-old spool file (the old 30-day default would have deleted it)', fs.existsSync(keepFile));

// --- [S] SPOOL_SWEEP_DIRS ownership table (2026-09-18) -----------------------
// The arms above enumerate; these derive. Adding a fourth row to the table
// extends [S1] automatically, and a fourth row whose name shape no generator
// below produces FAILS [S0] rather than being silently skipped.
// Degrade to a FAIL line, never a throw. A crashed harness emits NO FAIL lines
// at all, which reads exactly like a clean run — the 2026-09-17 drift-debug row
// records that shape costing a whole mutant round. So a missing export is an
// assertion here, not an exception three lines later.
const SPOOL_SWEEP_DIRS = Array.isArray(wrapper.SPOOL_SWEEP_DIRS) ? wrapper.SPOOL_SWEEP_DIRS : [];
const sweepSpoolDir = typeof wrapper.sweepSpoolDir === 'function' ? wrapper.sweepSpoolDir : null;
const { TELEMETRY_RETENTION_DAYS, TELEMETRY_STATE_RETENTION_DAYS } = wrapper;
ok('[S-pre] wrapper exports a non-empty SPOOL_SWEEP_DIRS table', SPOOL_SWEEP_DIRS.length > 0);
ok('[S-pre] wrapper exports sweepSpoolDir', sweepSpoolDir !== null);

// [S7] THE load-bearing arm: each row's predicate must ACCEPT the names the
// WRITER actually produced in that directory. Runs BEFORE anything is seeded,
// so every name it sees came from the code under test rather than from this
// file. That ordering is the whole point — [S1] below seeds a fixture chosen by
// `ownedName`, which picks a name the row's own regex accepts, so [S1] tests the
// row against itself and a predicate pointed at the wrong directory survives it.
// Measured 2026-09-17, this is the defect stated as an assertion: the shipped
// shared `.jsonl` test reached 1476/1476 in cache-events, 100/100 in
// quota-snapshots and 0 of 1559 in cache-telemetry. An empty directory FAILS
// rather than passing vacuously.
for (const row of SPOOL_SWEEP_DIRS) {
  let produced = [];
  try { produced = fs.readdirSync(path.join(TMP, row.dir)); } catch { produced = []; }
  const reach = produced.filter((n) => row.match.test(n));
  if (produced.length && reach.length !== produced.length) {
    console.log(`     unreachable: ${produced.filter((n) => !row.match.test(n)).join(', ')}`);
  }
  ok(`[S7] ${row.dir}: predicate reaches every file the writer produced `
     + `(${reach.length} of ${produced.length})`,
     produced.length > 0 && reach.length === produced.length);
}

const U_OLD = '11111111-2222-3333-4444-555555555555';
const U_NEW = '66666666-7777-8888-9999-aaaaaaaaaaaa';
// Name shapes the live directories actually use. A row matching NONE of these
// is a row this probe cannot seed — [S0] fails closed on it.
const NAME_SHAPES = [(u) => `q-${u}.jsonl`, (u) => `state-${u}.json`];
const ownedName = (row, u) => NAME_SHAPES.map((f) => f(u)).find((n) => row.match.test(n)) || null;

const seeded = [];
const unnamed = [];
for (const row of SPOOL_SWEEP_DIRS) {
  const oldN = ownedName(row, U_OLD), newN = ownedName(row, U_NEW);
  if (!oldN || !newN) { unnamed.push(row.dir); continue; }
  const d = path.join(TMP, row.dir);
  fs.mkdirSync(d, { recursive: true, mode: 0o700 });
  const oldP = path.join(d, oldN), newP = path.join(d, newN);
  const keepDays = Math.max(1, row.days - 10);
  fs.writeFileSync(oldP, '{"v":1}\n'); fs.writeFileSync(newP, '{"v":1}\n');
  const oldT = (Date.now() - (row.days + 40) * 86400_000) / 1000;
  const newT = (Date.now() - keepDays * 86400_000) / 1000;
  fs.utimesSync(oldP, oldT, oldT); fs.utimesSync(newP, newT, newT);
  seeded.push({ dir: row.dir, days: row.days, keepDays, oldP, newP });
}
if (unnamed.length) console.log(`     rows with no fixture shape: ${unnamed.join(', ')}`);
ok('[S0] every SPOOL_SWEEP_DIRS row can be seeded (fail-closed on a new row)', unnamed.length === 0);

// Re-open the daily gate and let the REAL call site drive the REAL table.
const st2 = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
st2.lastSweepMs = Date.now() - 2 * 86400_000;
st2.lastEventKey = 'stale-table';
fs.writeFileSync(stateFile, JSON.stringify(st2));
recordCacheTelemetry(data, tail);

for (const s of seeded) {
  ok(`[S1] ${s.dir}: prunes a file ${s.days + 40}d old (window ${s.days}d)`, !fs.existsSync(s.oldP));
  ok(`[S1] ${s.dir}: keeps a file ${s.keepDays}d old`, fs.existsSync(s.newP));
}

// [S6] Every directory the writer actually creates must carry a sweep row.
// Derived from BEHAVIOUR, not from the table — which is the point. [S1] takes
// its coverage from the table, so deleting a row deletes that row's coverage
// along with it and nothing goes red; and a fourth write destination added with
// no retention at all is invisible to every arm above. This one reds on both.
const writtenDirs = fs.readdirSync(TMP, { withFileTypes: true })
  .filter((d) => d.isDirectory()).map((d) => d.name).sort();
const coveredDirs = new Set(SPOOL_SWEEP_DIRS.map((r) => r.dir));
const uncoveredDirs = writtenDirs.filter((d) => !coveredDirs.has(d));
if (uncoveredDirs.length) console.log(`     written but never swept: ${uncoveredDirs.join(', ')}`);
ok(`[S6] every directory the writer creates has a sweep row (saw ${writtenDirs.join(', ') || 'none'})`,
   writtenDirs.length > 0 && uncoveredDirs.length === 0);

// [S8] The residual, asserted rather than left in a comment. The
// cache-telemetry pattern is anchored on a uuid, so a session id of any other
// shape leaves a state file this sweep can never reach. That is the deliberate
// trade and its direction is RETAIN: the alternative — matching the writer's
// own contract, `state-<anything-without-a-separator>.json` — necessarily
// claims `state-summary.json` too, because `summary` is a valid session id.
// Both hazards are empty today; only this one fails toward keeping data.
// Pinning it here means a future loosening reds HERE and has to confront [S3b]
// in the same breath, instead of trading one silently for the other.
const oddSid = path.join(TMP, 'cache-telemetry', 'state-not-a-uuid.json');
fs.writeFileSync(oddSid, '{"v":1}\n');
const oddT = (Date.now() - 900 * 86400_000) / 1000;
fs.utimesSync(oddSid, oddT, oddT);
for (const row of SPOOL_SWEEP_DIRS) {
  sweepSpoolDir(path.join(TMP, row.dir), Date.now() - row.days * 86400_000, row.match);
}
ok('[S8] a non-uuid session id leaves an unreachable state file (fails toward RETAIN)',
   fs.existsSync(oddSid));
try { fs.unlinkSync(oddSid); } catch { /* a loosened pattern already swept it — [S8] said so */ }

// [S2] The table is the ONLY driver. Comments stripped, the wrapper must carry
// exactly one `sweepSpoolDir(` declaration plus one call — a direct call added
// beside the loop would sweep a directory under a predicate it never declared.
const wrapperSrc = fs.readFileSync(path.join(__dirname, '..', '..', 'dhx', 'statusline-wrapper.js'), 'utf8');
const codeOnly = wrapperSrc.split('\n').filter((l) => !/^\s*\/\//.test(l)).join('\n');
const callSites = (codeOnly.match(/sweepSpoolDir\(/g) || []).length;
ok(`[S2] SPOOL_SWEEP_DIRS is the only driver (1 decl + 1 call, saw ${callSites})`, callSites === 2);

// [S3a] End-anchoring, asserted as a PROPERTY over every row rather than a list
// of file classes. An unanchored suffix deletes `x.jsonl.bak`; the 2026-09-17
// drift-debug row records an unanchored /\.log/ passing every other assertion
// in its scenario ([19e2]) because no bystander in its hardcoded list happened
// to carry a non-terminal `.log`. A property cannot go stale that way.
let tailLeaks = [];
for (const row of SPOOL_SWEEP_DIRS) {
  const base = ownedName(row, U_OLD);
  if (!base) continue;
  for (const t of ['.bak', '.1', '.tmp', '~', '.swp']) {
    if (row.match.test(base + t)) tailLeaks.push(`${row.dir}:${base}${t}`);
  }
}
if (tailLeaks.length) console.log(`     unanchored matches: ${tailLeaks.join(', ')}`);
ok('[S3a] no row matches an owned name plus a trailing suffix (end-anchored)', tailLeaks.length === 0);

// [S3b] `state-summary.json` is the concrete file class a bare `.json` widening
// or a loose `state-` prefix would claim. No row may reach it, at any age.
const summaryClaimers = SPOOL_SWEEP_DIRS.filter((r) => r.match.test('state-summary.json')).map((r) => r.dir);
if (summaryClaimers.length) console.log(`     state-summary.json claimed by: ${summaryClaimers.join(', ')}`);
ok('[S3b] no row claims state-summary.json', summaryClaimers.length === 0);

// [S4] Windows are per-row, not one shared cutoff. Behavioural, and derived:
// age a file owned by the NARROWEST row to the midpoint between the narrowest
// and widest windows. It must be swept under its own window and would survive
// if every row inherited the widest one.
const minRow = SPOOL_SWEEP_DIRS.length
  ? SPOOL_SWEEP_DIRS.reduce((a, b) => (b.days < a.days ? b : a))
  : { dir: '.', days: 0, match: /$^/ };
const maxDays = SPOOL_SWEEP_DIRS.length ? Math.max(...SPOOL_SWEEP_DIRS.map((r) => r.days)) : 0;
ok('[S4a] at least two distinct retention windows exist across the table', minRow.days < maxDays);
const midDays = Math.floor((minRow.days + maxDays) / 2);
const midName = ownedName(minRow, '99999999-8888-7777-6666-555555555555') || 'unseedable';
const midP = path.join(TMP, minRow.dir, midName);
fs.writeFileSync(midP, '{"v":1}\n');
const midT = (Date.now() - midDays * 86400_000) / 1000;
fs.utimesSync(midP, midT, midT);
sweepSpoolDir(path.join(TMP, minRow.dir), Date.now() - minRow.days * 86400_000, minRow.match);
ok(`[S4b] ${minRow.dir}: a ${midDays}d file is swept under its own ${minRow.days}d window `
   + `(it would survive the ${maxDays}d one)`, !fs.existsSync(midP));

// [S5] The state-file window is a distinct constant, not an alias. Guards the
// one-line "reuse TELEMETRY_RETENTION_DAYS" regression that [S4] would miss if
// someone set both constants to the same number.
ok('[S5] TELEMETRY_STATE_RETENTION_DAYS is separate from the 400-day spool window',
   TELEMETRY_STATE_RETENTION_DAYS !== TELEMETRY_RETENTION_DAYS && TELEMETRY_STATE_RETENTION_DAYS > 0);

// --- [B2] drops and mislabels (2026-09-26) -----------------------------------
// Backs the docs/decisions.md 2026-09-26 B2 row. Each arm reproduces one
// measured defect and was RED on the pre-fix wrapper (hooks b1e4254f):
//   D1  a call completed between two renders was never written (453 calls
//       absent from both spools; 450 reachable from the next render);
//   D2  a post-compaction first call whose re-injected attachments pushed the
//       boundary and the previous call out of the 256 KiB tail was `:first`;
//   D3  a cold return after an idle gap longer than the cache TTL was an
//       UNEXPECTED_BUST and lit the bust glyph.
// Each arm uses its own session id so the state files above cannot leak in.
const b2 = (() => {
  let n = 0;
  return (ts, usage, opts) => {
    const o = opts || {};
    n++;
    return JSON.stringify({
      type: 'assistant', isSidechain: false, timestamp: ts, requestId: `b2r${n}`,
      uuid: `b2u${n}`, effort: 'medium', version: '2.1.233',
      message: { id: `b2m${n}`, model: 'claude-fable-5', stop_reason: o.stop || 'tool_use',
        usage, diagnostics: o.diag ? { cache_miss_reason: o.diag } : null },
    }) + '\n';
  };
})();
const b2Filler = (bytes, ts) => JSON.stringify({ type: 'attachment', isSidechain: false,
  timestamp: ts || '2026-09-01T11:00:01.000Z',
  attachment: { type: 'instructions', content: 'x'.repeat(bytes) } }) + '\n';
const cold = (c) => ({ input_tokens: 5, cache_read_input_tokens: 0, cache_creation_input_tokens: c,
  cache_creation: { ephemeral_1h_input_tokens: c, ephemeral_5m_input_tokens: 0 } });
const b2Sid = (h) => `b2b2b2b2-0000-4000-8000-${h.padStart(12, '0')}`;
const b2Data = (sid, tp) => ({ session_id: sid, transcript_path: tp, version: '2.1.233', rate_limits: RL });
const b2Rows = (sid) => { try { return readLines(path.join(TMP, 'cache-events', `q-${sid}.jsonl`)).map(JSON.parse); } catch { return []; } };
const snapRowsFor = (sid) => fs.readdirSync(snapDir).flatMap((f) => readLines(path.join(snapDir, f)).map(JSON.parse))
  .filter((r) => r.session === sid);
const render = (sid, tp) => recordCacheTelemetry(b2Data(sid, tp), parseTranscriptTail(tp));

// [B2-D1] Two completions between two renders → both rows; one snapshot.
{
  const sid = b2Sid('d1');
  const t = path.join(TMP, 'b2-d1.jsonl');
  fs.writeFileSync(t, b2('2026-09-01T10:00:00.000Z', warm(150000)));
  render(sid, t);
  fs.appendFileSync(t, b2('2026-09-01T10:00:05.000Z', warm(151000)) + b2('2026-09-01T10:00:09.000Z', warm(152000)));
  render(sid, t);
  const rows = b2Rows(sid);
  ok(`[B2-D1] two calls between renders are both written (saw ${rows.length} of 3 rows)`, rows.length === 3);
  ok('[B2-D1] rows are written oldest first',
    rows.length === 3 && rows[0].ts < rows[1].ts && rows[1].ts < rows[2].ts);
  ok('[B2-D1] the missed call is marked catchup:true, the rendered call catchup:false',
    rows.length === 3 && rows[1].catchup === true && rows[2].catchup === false && rows[0].catchup === false);
  ok('[B2-D1] a catch-up call gets NO quota snapshot (the meters were not read at that call)',
    snapRowsFor(sid).length === 2);
  ok('[B2-D1] the catch-up row is classified against its own predecessor (WARM, gap_s 5)',
    rows.length === 3 && rows[1].class === 'WARM' && rows[1].gap_s === 5);
  render(sid, t);
  ok('[B2-D1] a timer-only repeat after a catch-up writes nothing', b2Rows(sid).length === 3);
}

// [B2-D1b] Eviction: a call followed by > 256 KiB of tool output before the
// next render is out of the window — recovered by the writer's backscan.
{
  const sid = b2Sid('d1b');
  const t = path.join(TMP, 'b2-d1b.jsonl');
  fs.writeFileSync(t, b2('2026-09-01T10:00:00.000Z', warm(150000)));
  render(sid, t);
  fs.appendFileSync(t, b2('2026-09-01T10:00:05.000Z', warm(151000)) + b2Filler(300000, '2026-09-01T10:00:06.000Z')
    + b2('2026-09-01T10:00:30.000Z', warm(152000)));
  render(sid, t);
  const rows = b2Rows(sid);
  ok(`[B2-D1b] a call evicted from the tail by 300 KB of output is recovered (saw ${rows.length} of 3)`, rows.length === 3);
  ok('[B2-D1b] the recovered row records where its predecessor came from (prev_src backscan)',
    rows.length === 3 && rows[1].prev_src === 'backscan' && rows[1].class === 'WARM');
}

// [B2-D1c] Beyond the backscan bound the loss is VISIBLE, not silent.
{
  const sid = b2Sid('d1c');
  const t = path.join(TMP, 'b2-d1c.jsonl');
  fs.writeFileSync(t, b2('2026-09-01T10:00:00.000Z', warm(150000)));
  render(sid, t);
  const chunk = b2Filler(1024 * 1024, '2026-09-01T10:00:02.000Z');
  fs.appendFileSync(t, b2('2026-09-01T10:00:01.000Z', warm(151000)));
  for (let i = 0; i < 9; i++) fs.appendFileSync(t, chunk);
  fs.appendFileSync(t, b2('2026-09-01T10:00:40.000Z', warm(152000)));
  render(sid, t);
  const rows = b2Rows(sid);
  ok('[B2-D1c] past the 8 MiB bound the newest call is still written',
    rows.length === 2 && rows[1].ts === '2026-09-01T10:00:40.000Z');
  ok('[B2-D1c] … and flagged catchup_truncated:true (calls before it may be missing)',
    rows.length === 2 && rows[1].catchup_truncated === true);
}

// [B2-D2] Compaction whose re-injection exceeds the 256 KiB tail.
{
  const sid = b2Sid('d2');
  const t = path.join(TMP, 'b2-d2.jsonl');
  fs.writeFileSync(t, b2('2026-09-01T10:50:00.000Z', warm(150000)));
  render(sid, t);
  fs.appendFileSync(t, JSON.stringify({ type: 'system', subtype: 'compact_boundary', isSidechain: false,
    timestamp: '2026-09-01T11:00:00.000Z' }) + '\n' + b2Filler(150000) + b2Filler(150000)
    + b2('2026-09-01T11:00:30.000Z', cold(40000)));
  ok('[B2-D2] fixture: boundary → first post-compaction call spans > 262,144 bytes',
    parseTranscriptTail(t).prev === null && parseTranscriptTail(t).compactTsMs === null);
  render(sid, t);
  const rows = b2Rows(sid);
  const last = rows[rows.length - 1] || {};
  ok(`[B2-D2] post-compaction first call is EXPECTED_COLD:compact (saw ${last.class})`,
    last.class === 'EXPECTED_COLD:compact' && last.cause === 'compact');
  ok('[B2-D2] … with gap_s restored (630 s), not null', last.gap_s === 630);
}

// [B2-D2b] `first` means the session's first RECORDED call — nothing earlier in state.
{
  const sid = b2Sid('d2b');
  const t = path.join(TMP, 'b2-d2b.jsonl');
  fs.writeFileSync(t, b2('2026-09-01T10:00:00.000Z', cold(40000)));
  render(sid, t);
  const rows = b2Rows(sid);
  ok('[B2-D2b] a session\'s first recorded call is still EXPECTED_COLD:first',
    rows.length === 1 && rows[0].class === 'EXPECTED_COLD:first');
}

// [B2-D2c] Predecessor known only from state (beyond reach): never a bust —
// the compaction marker between the two calls cannot be seen.
{
  const sid = b2Sid('d2c');
  const t = path.join(TMP, 'b2-d2c.jsonl');
  fs.writeFileSync(t, b2('2026-09-01T10:00:00.000Z', warm(150000)));
  render(sid, t);
  // Replace the transcript (the recorded call is no longer in it at all) and
  // hand the writer a bust-shaped call 5 minutes later.
  fs.writeFileSync(t, b2('2026-09-01T10:05:00.000Z', { input_tokens: 5, cache_read_input_tokens: 20000,
    cache_creation_input_tokens: 130000, cache_creation: { ephemeral_1h_input_tokens: 130000, ephemeral_5m_input_tokens: 0 } }));
  render(sid, t);
  const last = b2Rows(sid).pop() || {};
  ok(`[B2-D2c] predecessor from state + bust geometry → UNKNOWN, not UNEXPECTED_BUST (saw ${last.class})`,
    last.class === 'UNKNOWN' && last.prev_src === 'state' && last.gap_s === 300);
}

// --- B2 close-gate round 1 (wv:3) --------------------------------------------
// A session with NO state file used to classify its first recorded call against
// the 256 KiB render window alone: a predecessor 300 KB back read as `first`
// (warm calls included), while the same call with it 50 KB back read WARM /
// expiry / bust. The writer now backscans for the predecessor whenever the
// window has none (operator ruling 2026-09-26: full predecessor, not
// compaction-only), so transcript distance no longer decides the class.
const noStateOnce = (name, lines) => {
  const sid = b2Sid(name);
  const t = path.join(TMP, `b2-${name}.jsonl`);
  fs.writeFileSync(t, lines);
  render(sid, t);
  return b2Rows(sid);
};
const boundary = (ts) => JSON.stringify({ type: 'system', subtype: 'compact_boundary', isSidechain: false, timestamp: ts }) + '\n';
const bustShape = { input_tokens: 5, cache_read_input_tokens: 20000, cache_creation_input_tokens: 130000,
  cache_creation: { ephemeral_1h_input_tokens: 130000, ephemeral_5m_input_tokens: 0 } };

// [B2-D2d] No state + compaction past the window → compact (the refuted case).
{
  const rows = noStateOnce('d2d', b2('2026-09-01T10:50:00.000Z', warm(150000)) + boundary('2026-09-01T11:00:00.000Z')
    + b2Filler(150000) + b2Filler(150000) + b2('2026-09-01T11:00:30.000Z', cold(40000)));
  const last = rows[rows.length - 1] || {};
  ok(`[B2-D2d] no state file: post-compaction call past the window is EXPECTED_COLD:compact (saw ${last.class})`,
    rows.length === 1 && last.class === 'EXPECTED_COLD:compact' && last.gap_s === 630 && last.prev_src === 'backscan');
}

// [B2-D2e] No state + warm call whose predecessor is past the window → WARM, never cold `first`.
{
  const rows = noStateOnce('d2e', b2('2026-09-01T10:00:00.000Z', warm(150000)) + b2Filler(300000, '2026-09-01T10:00:01.000Z')
    + b2('2026-09-01T10:05:00.000Z', warm(151000)));
  const last = rows[rows.length - 1] || {};
  ok(`[B2-D2e] no state file: warm call with a far predecessor is WARM (saw ${last.class})`,
    rows.length === 1 && last.class === 'WARM' && last.gap_s === 300);
}

// [B2-D2f] Distance no longer decides: the same geometry 50 KB back and 300 KB
// back classifies the same (a 10-min bust shape, a 70-min cold return).
{
  const pair = (tag, gapTs, usage) => ['near', 'far'].map((d) => noStateOnce(`d2f${tag}${d}`,
    b2('2026-09-01T10:00:00.000Z', warm(150000)) + b2Filler(d === 'near' ? 50000 : 300000, '2026-09-01T10:00:01.000Z')
    + b2(gapTs, usage)).pop() || {});
  const [bn, bf] = pair('b', '2026-09-01T10:10:00.000Z', bustShape);
  const [en, ef] = pair('e', '2026-09-01T11:10:00.000Z', cold(150000));
  ok(`[B2-D2f] bust geometry: far predecessor classifies like near (${bf.class} vs ${bn.class})`,
    bn.class === 'UNEXPECTED_BUST' && bf.class === bn.class && bf.gap_s === bn.gap_s);
  ok(`[B2-D2f] idle return: far predecessor classifies like near (${ef.class} vs ${en.class})`,
    en.class === 'EXPECTED_COLD:expiry' && ef.class === en.class && ef.gap_s === en.gap_s);
}

// [B2-D2g] No state + no earlier call anywhere (only filler behind it) → still `first`.
{
  const rows = noStateOnce('d2g', b2Filler(300000, '2026-09-01T09:59:00.000Z') + b2('2026-09-01T10:00:00.000Z', cold(40000)));
  ok('[B2-D2g] no state, nothing earlier in the transcript: EXPECTED_COLD:first',
    rows.length === 1 && rows[0].class === 'EXPECTED_COLD:first' && rows[0].gap_s === null);
}

// [B2-D2h] The backscan counts only accepted calls: a sidechain terminal record
// and a <synthetic> one between the real predecessor and the boundary are not
// the predecessor.
{
  const side = JSON.stringify({ type: 'assistant', isSidechain: true, timestamp: '2026-09-01T10:55:00.000Z',
    requestId: 'b2-side-r', uuid: 'b2-side-u', message: { id: 'b2-side-m', model: 'claude-fable-5',
      stop_reason: 'end_turn', usage: warm(90000) } }) + '\n';
  const syn = JSON.stringify({ type: 'assistant', isSidechain: false, timestamp: '2026-09-01T10:56:00.000Z',
    uuid: 'b2-syn2-u', message: { id: 'b2-syn2-m', model: '<synthetic>', stop_reason: 'stop_sequence',
      usage: { input_tokens: 0, output_tokens: 0, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 } } }) + '\n';
  const rows = noStateOnce('d2h', b2('2026-09-01T10:50:00.000Z', warm(150000)) + side + syn
    + boundary('2026-09-01T11:00:00.000Z') + b2Filler(300000) + b2('2026-09-01T11:00:30.000Z', cold(40000)));
  const last = rows[rows.length - 1] || {};
  ok(`[B2-D2h] sidechain/synthetic records are not the predecessor (saw ${last.class}, gap ${last.gap_s})`,
    last.class === 'EXPECTED_COLD:compact' && last.gap_s === 630);
}

// [B2-D2i] Classification is not byte-bounded (close-gate round 2; operator
// ruling 2026-09-26: remove the limit when classifying). 9 MiB between the
// boundary and the first post-compaction call — past the 8 MiB catch-up bound —
// still reads compact, with and without a state file. Catch-up ROWS keep the
// bound (and the catchup_truncated flag); only the predecessor read is unbounded.
{
  const nine = (() => { const c = b2Filler(1024 * 1024); let s = ''; for (let i = 0; i < 9; i++) s += c; return s; })();
  const post = boundary('2026-09-01T11:00:00.000Z') + nine + b2('2026-09-01T11:00:30.000Z', cold(40000));
  const rows = noStateOnce('d2i', b2('2026-09-01T10:50:00.000Z', warm(150000)) + post);
  const last = rows[rows.length - 1] || {};
  ok(`[B2-D2i] no state, 9 MiB after the boundary: EXPECTED_COLD:compact (saw ${last.class})`,
    rows.length === 1 && last.class === 'EXPECTED_COLD:compact' && last.gap_s === 630);
  const sid = b2Sid('d2j');
  const t = path.join(TMP, 'b2-d2j.jsonl');
  fs.writeFileSync(t, b2('2026-09-01T10:50:00.000Z', warm(150000)));
  render(sid, t);
  fs.appendFileSync(t, post);
  render(sid, t);
  const sl = b2Rows(sid).pop() || {};
  ok(`[B2-D2i] with state, 9 MiB after the boundary: EXPECTED_COLD:compact, not UNKNOWN (saw ${sl.class})`,
    sl.class === 'EXPECTED_COLD:compact' && sl.gap_s === 630 && sl.prev_src === 'backscan');
}

// [B2-D1d] A call appended with a timestamp EARLIER than the recorded newest
// (within the parser's disorder tolerance) is written at its own render — the
// advance gate keys on the file-order last call too, not the ts-newest alone.
// The meters were not read for it: no second snapshot for the unchanged newest.
{
  const sid = b2Sid('d1d');
  const t = path.join(TMP, 'b2-d1d.jsonl');
  fs.writeFileSync(t, b2('2026-09-01T10:10:00.000Z', warm(150000)));
  render(sid, t);
  fs.appendFileSync(t, b2('2026-09-01T10:09:30.000Z', warm(150500)));
  render(sid, t);
  let rows = b2Rows(sid);
  ok(`[B2-D1d] a late-timestamped call is written at its own render (saw ${rows.length} of 2)`,
    rows.length === 2 && rows[1].ts === '2026-09-01T10:09:30.000Z' && rows[1].catchup === true);
  ok('[B2-D1d] … the recorded newest is not written again, and no second snapshot for it',
    rows.filter((r) => r.ts === '2026-09-01T10:10:00.000Z').length === 1 && snapRowsFor(sid).length === 1);
  render(sid, t);
  ok('[B2-D1d] a timer-only repeat after it writes nothing', b2Rows(sid).length === 2);
  fs.appendFileSync(t, b2('2026-09-01T10:11:00.000Z', warm(151000)));
  render(sid, t);
  rows = b2Rows(sid);
  ok('[B2-D1d] the next call is written once, nothing duplicated',
    rows.length === 3 && new Set(rows.map((r) => r.id)).size === 3 && snapRowsFor(sid).length === 2);
}

// [B2-D1e] Nothing provable left to write (the anchor is unreachable and the only
// candidate predates the recorded newest): no throw, no row, and the state moves
// on so the next render is a no-op.
{
  const sid = b2Sid('d1e');
  const t = path.join(TMP, 'b2-d1e.jsonl');
  fs.writeFileSync(t, b2('2026-09-01T10:10:00.000Z', warm(150000)));
  render(sid, t);
  const sf = path.join(TMP, 'cache-telemetry', `state-${sid}.json`);
  const st = JSON.parse(fs.readFileSync(sf, 'utf8'));
  fs.writeFileSync(sf, JSON.stringify({ ...st, lastFileKey: 'gone:gone' }));
  fs.appendFileSync(t, b2('2026-09-01T10:09:30.000Z', warm(150500)));
  let threw = false;
  try { render(sid, t); } catch { threw = true; }
  ok('[B2-D1e] an empty batch does not throw and writes no row', !threw && b2Rows(sid).length === 1);
  ok('[B2-D1e] … and records the file-order last call so the next render is a no-op',
    JSON.parse(fs.readFileSync(sf, 'utf8')).lastFileKey !== 'gone:gone');
}

// [B2-D3] Idle past the TTL, cold-shaped → EXPECTED_COLD:expiry, no glyph.
const b2Classify = (lines) => {
  const t = path.join(TMP, 'b2-cls.jsonl');
  fs.writeFileSync(t, lines);
  return parseTranscriptTail(t);
};
{
  const tl = b2Classify(b2('2026-09-01T10:00:00.000Z', warm(150000)) + b2('2026-09-01T11:10:00.000Z', cold(150000)));
  const ev = wrapper.classifyCacheEvent(tl);
  ok(`[B2-D3] 70 min idle (1h bucket) + read=0 → EXPECTED_COLD:expiry (saw ${ev.cls})`,
    ev.cls === 'EXPECTED_COLD:expiry' && ev.cause === 'expiry' && ev.heuristic === true);
  const sid = b2Sid('d3');
  const t = path.join(TMP, 'b2-d3.jsonl');
  fs.writeFileSync(t, b2('2026-09-01T10:00:00.000Z', warm(150000)));
  render(sid, t);
  fs.appendFileSync(t, b2('2026-09-01T11:10:00.000Z', cold(150000)));
  render(sid, t);
  const last = b2Rows(sid).pop() || {};
  ok('[B2-D3] … and the spool row says so', last.class === 'EXPECTED_COLD:expiry');
  // The glyph: getCacheAge is async; collect and assert at the end.
  var b2Glyph = wrapper.getCacheAge({}, tl);

  const bustAfter = wrapper.classifyCacheEvent(b2Classify(b2('2026-09-01T10:00:00.000Z', warm(150000))
    + b2('2026-09-01T10:50:00.000Z', { input_tokens: 5, cache_read_input_tokens: 20000, cache_creation_input_tokens: 130000 })));
  ok('[B2-D3] inside the TTL (50 min) the same geometry stays UNEXPECTED_BUST',
    bustAfter.cls === 'UNEXPECTED_BUST');
  const warmAfter = wrapper.classifyCacheEvent(b2Classify(b2('2026-09-01T10:00:00.000Z', warm(150000))
    + b2('2026-09-01T11:30:00.000Z', warm(151000))));
  ok('[B2-D3] past the TTL a warm-shaped read stays WARM', warmAfter.cls === 'WARM');
  const diagWins = wrapper.classifyCacheEvent(b2Classify(b2('2026-09-01T10:00:00.000Z', warm(150000))
    + b2('2026-09-01T11:10:00.000Z', cold(150000), { diag: { type: 'tools_changed', cache_missed_input_tokens: 150000 } })));
  // Operator ruling 2026-09-26 (close-gate round 3 disposition): past the TTL the
  // cache was gone whatever else changed, so expiry wins over a named non-TTL
  // verdict — the verdict survives as diag_type provenance, and the expiry is
  // ours, so heuristic:true. Inside the TTL a named verdict still wins.
  ok(`[B2-D3] past the TTL, expiry wins over a named non-TTL verdict, kept as diag_type (saw ${diagWins.cls})`,
    diagWins.cls === 'EXPECTED_COLD:expiry' && diagWins.diagType === 'tools_changed' && diagWins.heuristic === true);
  const diagInside = wrapper.classifyCacheEvent(b2Classify(b2('2026-09-01T10:00:00.000Z', warm(150000))
    + b2('2026-09-01T10:10:00.000Z', cold(150000), { diag: { type: 'tools_changed', cache_missed_input_tokens: 150000 } })));
  ok(`[B2-D3] control: inside the TTL a named verdict still wins (saw ${diagInside.cls} ${diagInside.cause})`,
    diagInside.cls === 'UNEXPECTED_BUST' && diagInside.cause === 'tools_changed');
  const diagAmbig = wrapper.classifyCacheEvent(b2Classify(
    b2('2026-09-01T10:00:00.000Z', { input_tokens: 5, cache_read_input_tokens: 150000, cache_creation_input_tokens: 0 })
    + b2('2026-09-01T10:10:00.000Z', cold(150000), { diag: { type: 'tools_changed', cache_missed_input_tokens: 150000 } })));
  ok(`[B2-D3] bucket unknown, 10 min, named verdict: expiry cannot be ruled out → UNKNOWN, no bust (saw ${diagAmbig.cls})`,
    diagAmbig.cls === 'UNKNOWN' && diagAmbig.diagType === 'tools_changed');
  const blind = wrapper.classifyCacheEvent(b2Classify(b2('2026-09-01T10:00:00.000Z', warm(150000))
    + b2('2026-09-01T11:10:00.000Z', cold(150000), { diag: { type: 'previous_message_not_found' } })));
  ok('[B2-D3] a blind verdict past the TTL is expiry', blind.cls === 'EXPECTED_COLD:expiry');
  const five = { input_tokens: 5, cache_read_input_tokens: 150000, cache_creation_input_tokens: 900,
    cache_creation: { ephemeral_1h_input_tokens: 0, ephemeral_5m_input_tokens: 900 } };
  const fiveMin = wrapper.classifyCacheEvent(b2Classify(b2('2026-09-01T10:00:00.000Z', five)
    + b2('2026-09-01T10:10:00.000Z', cold(150000))));
  ok('[B2-D3] the TTL is the PREDECESSOR\'s bucket: 10 min after a 5m write is expiry',
    fiveMin.cls === 'EXPECTED_COLD:expiry');
}

// [B2-syn] CC's synthetic assistant records (model "<synthetic>", no request
// id) are not API calls. Measured 2026-09-26: 240 spool rows WERE synthetic
// records and 83 more read EXPECTED_COLD:model only because one was their
// predecessor — 236 of the spool's 253 model-change rows.
{
  const sid = b2Sid('syn');
  const t = path.join(TMP, 'b2-syn.jsonl');
  fs.writeFileSync(t, b2('2026-09-01T10:00:00.000Z', warm(150000)));
  render(sid, t);
  fs.appendFileSync(t, JSON.stringify({ type: 'assistant', isSidechain: false, timestamp: '2026-09-01T10:00:03.000Z',
    uuid: 'b2-syn-u', message: { id: 'b2-syn-m', model: '<synthetic>', stop_reason: 'stop_sequence',
      usage: { input_tokens: 0, output_tokens: 0, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 } } }) + '\n'
    + b2('2026-09-01T10:00:09.000Z', warm(151000)));
  render(sid, t);
  const rows = b2Rows(sid);
  ok(`[B2-syn] a synthetic record gets no row (saw ${rows.length} of 2)`, rows.length === 2 && rows.every((r) => r.model !== '<synthetic>'));
  ok('[B2-syn] … and is never the next call\'s predecessor (WARM, not EXPECTED_COLD:model)',
    rows.length === 2 && rows[1].class === 'WARM' && rows[1].gap_s === 9);
}

// [B2-wv] Writer revision stamp on every new row; schema version unchanged.
{
  const rows = b2Rows(b2Sid('d1'));
  const snaps = snapRowsFor(b2Sid('d1'));
  ok('[B2-wv] every new event and snapshot row carries wv:7 and keeps v:1',
    rows.length > 0 && rows.every((r) => r.wv === 7 && r.v === 1)
    && snaps.length > 0 && snaps.every((r) => r.wv === 7 && r.v === 1));
}

// [B2-D3b] close-gate round 3: the predecessor's TTL bucket was set by a write
// that is out of the window. A 5-minute write at 10:00, a read-only warm call at
// 10:01 (it writes nothing, so it carries no bucket of its own), 300 KB between
// them, and a cold return at 10:11 — 10 minutes idle, past the 5-minute TTL.
// The writer reads back until that write is in reach (no byte limit, as for the
// predecessor); the render path, which never reads back, must not claim a bust
// when no write in its window says which TTL applied.
{
  const w5 = { input_tokens: 5, cache_read_input_tokens: 0, cache_creation_input_tokens: 150000,
    cache_creation: { ephemeral_1h_input_tokens: 0, ephemeral_5m_input_tokens: 150000 } };
  const readOnly = { input_tokens: 5, cache_read_input_tokens: 150000, cache_creation_input_tokens: 0 };
  const lines = b2('2026-09-01T10:00:00.000Z', w5) + b2Filler(300000, '2026-09-01T10:00:30.000Z')
    + b2('2026-09-01T10:01:00.000Z', readOnly) + b2('2026-09-01T10:11:00.000Z', cold(150000));
  const nsRows = noStateOnce('d3b', lines);
  const ns = nsRows[nsRows.length - 1] || {};
  ok(`[B2-D3b] no state: 10 min after a 5-minute write out of the window → EXPECTED_COLD:expiry (saw ${ns.class})`,
    ns.class === 'EXPECTED_COLD:expiry' && ns.gap_s === 600);
  const sid = b2Sid('d3bs');
  const t = path.join(TMP, 'b2-d3bs.jsonl');
  fs.writeFileSync(t, b2('2026-09-01T10:00:00.000Z', w5) + b2Filler(300000, '2026-09-01T10:00:30.000Z')
    + b2('2026-09-01T10:01:00.000Z', readOnly));
  render(sid, t);
  fs.appendFileSync(t, b2('2026-09-01T10:11:00.000Z', cold(150000)));
  render(sid, t);
  const st = b2Rows(sid).pop() || {};
  ok(`[B2-D3b] with state: the same return → EXPECTED_COLD:expiry (saw ${st.class})`,
    st.class === 'EXPECTED_COLD:expiry' && st.gap_s === 600);
  const tl3 = parseTranscriptTail(t);
  const ev3 = wrapper.classifyCacheEvent(tl3);
  ok(`[B2-D3b] render window (no write in view names the TTL, gap 5–60 min): not UNEXPECTED_BUST (saw ${ev3.cls})`,
    tl3.prev && tl3.prev.ttlAt == null && ev3.cls === 'UNKNOWN');
  var b2Glyph3 = wrapper.getCacheAge({}, tl3);
  // Controls: the bucket still decides once it is known, and > 60 min is
  // expired under every bucket even when unknown.
  const ctl = wrapper.classifyCacheEvent({ newest: tl3.newest, prev: { ...tl3.prev, ttlAt: 3600 }, compactTsMs: null });
  ok(`[B2-D3b] control: the same gap under a known 1h bucket stays UNEXPECTED_BUST (saw ${ctl.cls})`,
    ctl.cls === 'UNEXPECTED_BUST');
  const far = wrapper.classifyCacheEvent({ newest: { ...tl3.newest, tsMs: tl3.prev.tsMs + 3700 * 1000 },
    prev: tl3.prev, compactTsMs: null });
  ok(`[B2-D3b] control: > 60 min with the bucket unknown is expiry under any bucket (saw ${far.cls})`,
    far.cls === 'EXPECTED_COLD:expiry');
}

// [B2-D3c] Criterion 3 as rewritten 2026-09-26 (operator-accepted rewrite brief:
// it and criterion 2 demanded different labels for a post-compaction call after a
// long idle). An idle return that also crossed a compaction or a model change is
// named by that change — still expected-cold, never UNEXPECTED_BUST, no glyph.
{
  const idle2h = b2('2026-09-01T10:00:00.000Z', warm(150000));
  const cmp = wrapper.classifyCacheEvent(b2Classify(idle2h + boundary('2026-09-01T11:59:50.000Z')
    + b2('2026-09-01T12:00:00.000Z', cold(150000))));
  ok(`[B2-D3c] 2 h idle + compaction → EXPECTED_COLD:compact, not a bust (saw ${cmp.cls})`,
    cmp.cls === 'EXPECTED_COLD:compact');
  const other = JSON.parse(b2('2026-09-01T12:00:00.000Z', cold(150000)));
  other.message.model = 'claude-sonnet-5';
  const mdl = wrapper.classifyCacheEvent(b2Classify(idle2h + JSON.stringify(other) + '\n'));
  ok(`[B2-D3c] 2 h idle + model change → EXPECTED_COLD:model, not a bust (saw ${mdl.cls})`,
    mdl.cls === 'EXPECTED_COLD:model');
}

// --- Fork refreshes reach the classifier (2026-11-05) ---------------------------
// A render sees expires_at move. Only an unchanged `requests` proves a fork did it: a real request
// moves both, and calling that a refresh would hide every true expiry behind its own request.
{
  const sid = 'held-1';
  const tpH = path.join(TMP, 'held.jsonl');
  const stateF = path.join(TMP, 'cache-telemetry', `state-${sid}.json`);
  const t0 = Date.parse('2026-08-20T10:00:00.000Z');
  const big = { input_tokens: 5, cache_read_input_tokens: 150000, cache_creation_input_tokens: 2000,
    cache_creation: { ephemeral_1h_input_tokens: 2000, ephemeral_5m_input_tokens: 0 } };
  fs.writeFileSync(tpH, rec(new Date(t0).toISOString(), 'h1', 'mh1', big));
  const pc = (touchMs, requests) => ({ warm: true, ttl: '1h', requests, expires_at: Math.ceil(touchMs / 1000) + 3600 });
  const render = (p, nowMs) => {
    const d = { session_id: sid, transcript_path: tpH, version: '2.1.318', ...(p ? { prompt_cache: p } : {}) };
    const tl = parseTranscriptTail(tpH);
    recordCacheTelemetry(d, tl, nowMs);
    return tl;
  };
  const touches = () => JSON.parse(fs.readFileSync(stateF, 'utf8')).touches;
  render(pc(t0, 3), t0 + 1000);
  ok('[held] a first observation records no refresh', touches() === undefined);
  const fork1 = t0 + 51 * 60000;
  const tl = render(pc(fork1, 3), fork1 + 2000);
  ok('[held] expires_at moved, requests did not: a refresh', JSON.stringify(touches()) === JSON.stringify([Math.ceil(fork1 / 1000) * 1000]));
  ok('[held] the render path sees it too', Array.isArray(tl.touches) && tl.touches.length === 1);
  render(pc(fork1, 3), fork1 + 60000);
  ok('[held] a repeat render adds nothing', touches().length === 1);
  const next = t0 + 110 * 60000;
  render(pc(next, 4), next + 1000);
  ok('[held] expires_at moved with requests: a request, not a refresh', touches().length === 1);
  fs.appendFileSync(tpH, rec(new Date(next).toISOString(), 'h2', 'mh2',
    { input_tokens: 5, cache_read_input_tokens: 10000, cache_creation_input_tokens: 145000 }));
  render(pc(next, 4), next + 2000);
  const row = readLines(path.join(TMP, 'cache-events', `${telemetryProfileLetter()}-${sid}.jsonl`)).map(JSON.parse).at(-1);
  ok(`[held] a cold read 59 min after a fork is a bust, in a 110-min gap (saw ${row.class})`, row.class === 'UNEXPECTED_BUST');
  ok('[held] the row records the gap from the refresh', row.touch_gap_s === 59 * 60);
  ok('[held] and the main-to-main gap is untouched', row.gap_s === 110 * 60);
  const many = t0 + 200 * 60000;
  for (let i = 0; i < 40; i++) render(pc(many + i * 1000, 4), many + i * 2000);
  ok('[held] the refresh list is bounded', touches().length <= 16);
}

Promise.all([typeof b2Glyph !== 'undefined' ? b2Glyph : '', typeof b2Glyph3 !== 'undefined' ? b2Glyph3 : '']).then(([g, g3]) => {
  ok('[B2-D3] an expiry does not light the bust glyph', typeof g === 'string' && !/bust/.test(g));
  ok('[B2-D3b] … and the render glyph does not claim a bust it cannot establish', typeof g3 === 'string' && !/bust/.test(g3));
  console.log(`${pass} passed, ${fail} failed`);
  process.exit(fail === 0 ? 0 : 1);
});
