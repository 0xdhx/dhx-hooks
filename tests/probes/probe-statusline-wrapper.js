// Probe: statusline-wrapper.js helper contracts.
//
// Locks the ccburn segment's stdin→line transform, the duration formatter, the
// pace classifier, and the meta-glyph. 2026-05-29 rewrite: the segment renders
// CC's stdin `rate_limits` directly (no ccburn subprocess, no cache, no
// `collect`), so the contract pinned here is the rate_limits→colored-line
// transform — pace = color, expired-side skip, ≥90% red override, fail-silent.
// These helpers own the visual contract the user reads every refresh
// ("62% (2h35m) · 41% (8h)", number colored by pace).
//
// Pairs with: docs/statusline-wrapper.md § ccburn segment,
// docs/decisions.md 2026-05-29 stdin-render row.

// SAFE_FOR_LIVE: yes   (pure require + helper function tests; § bust latch writes fixtures and its
// telemetry spool only under its own mkdtemp dir, via DHX_CACHE_TELEMETRY_DIR).
// Pins DHX_CCBURN_PALETTE='default' so colour assertions are deterministic
// regardless of the ambient palette env; assumes the default DHX_CCBURN_RED_AT (90).
const path = require('path');
const WRAPPER = path.join(__dirname, '..', '..', 'dhx', 'statusline-wrapper.js');
const { buildCcburnFromStdin, ccburnPace, ccburnResetSecs, formatBurnDuration, computeMetaGlyph, formatBranchSegment,
  parseTranscriptTail, recordCacheTelemetry, getCacheAge, isHumanPrompt, advanceBustTurn } = require(WRAPPER);
const fs = require('fs');
const os = require('os');
// Pin palette to default + point the override-file at a nonexistent path so the
// colour assertions are deterministic regardless of the ambient env or any real
// ~/.config/dhx/ccburn-palette on this machine.
process.env.DHX_CCBURN_PALETTE_FILE = '/nonexistent/dhx-ccburn-palette';
process.env.DHX_CCBURN_PALETTE = 'default';

let pass = 0;
let fail = 0;

function ok(label, got, want) {
  if (got === want) { console.log(`OK   ${label}`); pass++; }
  else { console.log(`FAIL ${label}\n  got:  ${JSON.stringify(got)}\n  want: ${JSON.stringify(want)}`); fail++; }
}

// --- § 1 formatBurnDuration -------------------------------------------------
// Band boundaries: <1m → "<1m"; <60 → "Xm"; <360 → "XhXXm"; <1440 → "Xh"; ≥1440 → "Nd".

ok('duration: null → empty',           formatBurnDuration(null),      '');
ok('duration: undefined → empty',      formatBurnDuration(undefined), '');
ok('duration: negative → empty',       formatBurnDuration(-5),        '');
ok('duration: NaN → empty',            formatBurnDuration(NaN),       '');
ok('duration: 0.4 min → <1m',          formatBurnDuration(0.4),       '<1m');
ok('duration: 1 min',                  formatBurnDuration(1),         '1m');
ok('duration: 47 min',                 formatBurnDuration(47),        '47m');
ok('duration: 59.9 min (under hour)',  formatBurnDuration(59.9),      '59m');
ok('duration: 60 min (1h exact)',      formatBurnDuration(60),        '1h00m');
ok('duration: 118 min (1h58m)',        formatBurnDuration(118),       '1h58m');
ok('duration: 65 min (zero-pad guard)', formatBurnDuration(65),       '1h05m');
ok('duration: 359 min (just under 6h)', formatBurnDuration(359),      '5h59m');
ok('duration: 360 min (6h boundary)',  formatBurnDuration(360),       '6h');
ok('duration: 720 min (12h)',          formatBurnDuration(720),       '12h');
ok('duration: 1439 min (just under 1d)', formatBurnDuration(1439),    '23h');
ok('duration: 1440 min (1d)',          formatBurnDuration(1440),      '1d');
ok('duration: 4320 min (3d)',          formatBurnDuration(4320),      '3d');
ok('duration: 10080 min (7d)',         formatBurnDuration(10080),     '7d');

// --- § 2 ccburnResetSecs + ccburnPace ---------------------------------------
// resets_at accepts epoch-seconds OR an ISO string (CC has emitted both). Pace
// is reconstructed from utilization vs the fraction of the window elapsed —
// budgetPace = 1 - secsToReset/windowSecs. ≥ DHX_CCBURN_RED_AT (default 90%)
// short-circuits to 'ahead' so a near-empty limit never reads calm.

ok('resetSecs: epoch number passthrough', ccburnResetSecs(1780000000), 1780000000);
ok('resetSecs: ISO string → epoch secs',  ccburnResetSecs('2026-05-29T08:20:00Z'),
   Math.floor(Date.parse('2026-05-29T08:20:00Z') / 1000));
ok('resetSecs: garbage string → null',    ccburnResetSecs('not-a-date'), null);
ok('resetSecs: null → null',              ccburnResetSecs(null), null);
ok('resetSecs: NaN → null',               ccburnResetSecs(NaN), null);

// windowSecs 18000 (5h), secsToReset 9000 → budgetPace 0.5, tol ±0.05.
ok('pace: under clock → behind',          ccburnPace(0.10, 9000, 18000), 'behind');
ok('pace: at clock → on',                 ccburnPace(0.50, 9000, 18000), 'on');
ok('pace: within +tol → on',              ccburnPace(0.54, 9000, 18000), 'on');
ok('pace: over clock → ahead',            ccburnPace(0.80, 9000, 18000), 'ahead');
// 95% util with budgetPace 0.95 would be 'on' by pace alone — override forces 'ahead'.
ok('pace: ≥90% override beats on-pace',   ccburnPace(0.95, 900, 18000), 'ahead');
// 3% util at a fresh window (budgetPace ~0.028) would be 'on' by pace — ≤5% floor forces 'behind'.
ok('pace: ≤5% override beats on-pace',    ccburnPace(0.03, 17500, 18000), 'behind');
ok('pace: 0% → behind (floor)',           ccburnPace(0, 17999, 18000), 'behind');
ok('pace: just above floor stays paced',  ccburnPace(0.06, 17500, 18000), 'on');
ok('pace: degenerate window → on',        ccburnPace(0.5, 100, 0), 'on');

// --- § 3 buildCcburnFromStdin -----------------------------------------------
// Default palette: behind = cyan (36), on = dim (2), ahead = red (31). Number
// coloured by pace; duration always dim. nowSecs injected for determinism.
const NOW = 1780000000;
const CY = '\x1b[36m', RD = '\x1b[31m', DM = '\x1b[2m', RS = '\x1b[0m';

// five_hour 62%, 9300s left (2h35m), 5h window → budgetPace .483, util .62 → ahead (red).
// seven_day 41%, 28800s left (8h), 7d window → budgetPace .952, util .41 → behind (cyan).
ok('stdin: canonical session+weekly',
   buildCcburnFromStdin(JSON.stringify({ rate_limits: {
     five_hour: { used_percentage: 62, resets_at: NOW + 9300 },
     seven_day: { used_percentage: 41, resets_at: NOW + 28800 },
   }}), NOW),
   `${RD}62%${RS} ${DM}(2h35m)${RS} ${DM}·${RS} ${CY}41%${RS} ${DM}(8h)${RS}`);

// Expired session side (resets_at in the past) → skipped; weekly renders alone.
// This is the cross-profile "stale 100%" guard — never show a window-expired side.
ok('stdin: expired session side skipped',
   buildCcburnFromStdin(JSON.stringify({ rate_limits: {
     five_hour: { used_percentage: 100, resets_at: NOW - 100 },
     seven_day: { used_percentage: 41, resets_at: NOW + 28800 },
   }}), NOW),
   `${CY}41%${RS} ${DM}(8h)${RS}`);

// ≥90% override → red even where pace (budgetPace .95, util .95) would be 'on'.
ok('stdin: ≥90% override → red',
   buildCcburnFromStdin(JSON.stringify({ rate_limits: {
     five_hour: { used_percentage: 95, resets_at: NOW + 900 },
   }}), NOW),
   `${RD}95%${RS} ${DM}(15m)${RS}`);

// ≤5% override → behind (cyan): 0% in a freshly-reset window reads as conserving,
// not neutral-dim. budgetPace ~0 here, so without the floor it would be 'on' (dim).
ok('stdin: 0% fresh window → behind (cyan)',
   buildCcburnFromStdin(JSON.stringify({ rate_limits: {
     five_hour: { used_percentage: 0, resets_at: NOW + 17999 },
   }}), NOW),
   `${CY}0%${RS} ${DM}(4h59m)${RS}`);

// ISO resets_at string tolerated (forward-compat).
ok('stdin: ISO resets_at string',
   buildCcburnFromStdin(JSON.stringify({ rate_limits: {
     five_hour: { used_percentage: 30, resets_at: new Date((NOW + 9300) * 1000).toISOString() },
   }}), NOW),
   `${CY}30%${RS} ${DM}(2h35m)${RS}`);

// Rounding: 61.6 → 62%.
ok('stdin: used_percentage rounds',
   buildCcburnFromStdin(JSON.stringify({ rate_limits: {
     seven_day: { used_percentage: 61.6, resets_at: NOW + 28800 },
   }}), NOW),
   `${CY}62%${RS} ${DM}(8h)${RS}`);

// Fail-silent: missing / malformed / fully-expired → '' (segment hides).
ok('stdin: no rate_limits → empty',        buildCcburnFromStdin('{}', NOW), '');
ok('stdin: malformed JSON → empty',        buildCcburnFromStdin('{not json', NOW), '');
ok('stdin: null → empty',                  buildCcburnFromStdin(null, NOW), '');
ok('stdin: both sides expired → empty',
   buildCcburnFromStdin(JSON.stringify({ rate_limits: {
     five_hour: { used_percentage: 50, resets_at: NOW - 1 },
   }}), NOW), '');
ok('stdin: non-numeric used_percentage skipped → empty',
   buildCcburnFromStdin(JSON.stringify({ rate_limits: {
     five_hour: { used_percentage: 'x', resets_at: NOW + 9300 },
   }}), NOW), '');

// --- § 4 computeMetaGlyph (2026-04-26 #2b; signature re-derived 2026-08-15) -
// Aggregates {currentFaults[], healthTail, sigilCount} into a single leftmost
// glyph: dim green ∙ (color 70) when ALL inputs clean, bright yellow ⌃ (220)
// when ANY fires. Purely additive — does not replace existing front
// composition. Color non-collision: 70/220 distinct from critical 208 and
// advisory red 31. Per docs/decisions.md 2026-04-26 meta-glyph row (hairline
// glyphs locked 2026-04-26) + the 2026-08-15 input-set row.
//
// SIGNATURE NOTE (2026-08-15). This was `(driftWarning, healthFront, healthTail,
// sigilCount)` — four positional scalars enumerating a front stack that then grew
// to nine members. `currentFaults` is now an ARRAY of the participating front-member
// SOURCE values, so drift and health.front are two entries in it rather than named
// parameters. These are TRUTH-TABLE assertions on the helper; they are deliberately
// NOT the negative control for the wiring change — over the normal input domain the
// old and new calls are observationally equivalent, so a helper assertion cannot tell
// them apart. The behavioral control lives in
// probe-statusline-metaglyph-front-agreement.js, which spawns the wrapper.

const GREEN_DOT  = '\x1b[2;38;5;70m∙\x1b[0m';
const YELLOW_TRI = '\x1b[38;5;220m⌃\x1b[0m';

ok('meta-glyph: all clear → dim green ∙',         computeMetaGlyph([], '', 0),                           GREEN_DOT);
ok('meta-glyph: drift fires → yellow ⌃',          computeMetaGlyph(['drift-text'], '', 0),               YELLOW_TRI);
ok('meta-glyph: critical fires → yellow ⌃',       computeMetaGlyph(['critical-text'], '', 0),            YELLOW_TRI);
ok('meta-glyph: advisory fires → yellow ⌃',       computeMetaGlyph([], 'advisory-text', 0),              YELLOW_TRI);
ok('meta-glyph: 1 sigil → yellow ⌃',              computeMetaGlyph([], '', 1),                           YELLOW_TRI);
ok('meta-glyph: many sigils → yellow ⌃',          computeMetaGlyph([], '', 6),                           YELLOW_TRI);
ok('meta-glyph: mixed (fault+adv+sigil) → yellow ⌃',
   computeMetaGlyph(['drift', 'crit'], 'adv', 2), YELLOW_TRI);
// The 2026-08-15 wsl/seam members arrive as ordinary array entries — a current fault
// anywhere in the array warns, which is the whole contract.
ok('meta-glyph: a wsl current-fault alone → yellow ⌃',
   computeMetaGlyph(['', '', '\x1b[31m⚠ wsl:monitor-dead 2h\x1b[0m', '', ''], '', 0), YELLOW_TRI);
ok('meta-glyph: all-empty fault array → dim green ∙ (empty strings are falsy)',
   computeMetaGlyph(['', '', '', '', ''], '', 0), GREEN_DOT);
ok('meta-glyph: null/undefined entries → dim green ∙ (Boolean coerces)',
   computeMetaGlyph([null, undefined, null], null, 0), GREEN_DOT);
// Defensive: a missing array must not throw on the render hot path.
ok('meta-glyph: undefined currentFaults → dim green ∙ (no throw)',
   computeMetaGlyph(undefined, '', 0), GREEN_DOT);
// Edge: sigilCount = 0 falsy. 0 → dim green ∙.
ok('meta-glyph: sigilCount = 0 (zero is falsy) → dim green ∙', computeMetaGlyph([], '', 0), GREEN_DOT);

// --- § 5 formatBranchSegment (off-main magenta signal + GSD compaction) ------
// Line-1 git branch token. On the default branch (main/master) → cyan, full
// name (calm). Off it → bright magenta `\x1b[35m` as an "off-main" cue; GSD
// phase lanes compact to gsd/phase-NN[.M] (phase name already on line 2), other
// long branches truncate at BRANCH_NAME_MAX=20 with `…`. Pure string contract;
// pairs with docs/decisions.md 2026-06-10 off-main-magenta row + the segment-9 /
// color-semantics rows in docs/statusline-wrapper.md.
const CYAN = '\x1b[36m', MAG = '\x1b[35m', RST = '\x1b[0m';
ok('branch: main → cyan, full',          formatBranchSegment('main'),    `${CYAN}main${RST}`);
ok('branch: master → cyan, full',        formatBranchSegment('master'),  `${CYAN}master${RST}`);
ok('branch: gsd/phase-06 lane → magenta, compacted',
   formatBranchSegment('gsd/phase-06-lifted-regex-corrections-near-miss-test-corpus'),
   `${MAG}gsd/phase-06${RST}`);
ok('branch: gsd/phase-24.1 lane → magenta, decimal kept',
   formatBranchSegment('gsd/phase-24.1-hub-eviction'), `${MAG}gsd/phase-24.1${RST}`);
ok('branch: long non-gsd → magenta, truncated at 20',
   formatBranchSegment('feature/really-long-name-here'), `${MAG}feature/really-long…${RST}`);
ok('branch: short non-main → magenta, full', formatBranchSegment('dev'), `${MAG}dev${RST}`);
ok('branch: empty → empty',              formatBranchSegment(''),        '');

// --- § bust latch (N15, 2026-11-10) -------------------------------------------
// The red ✸bust glyph stays from the first bust of a turn until the next TYPED prompt (a main-chain
// user record stamped origin.kind "human", not meta). Warm calls, tool results and task notices leave
// it up. ×N from two busts on; N k = the cache tokens the busted calls wrote. Backs: docs/decisions.md
// 2026-11-10 N15 row; the latch lives in the writer's state file (recordCacheTelemetry `turn`).
async function bustLatch() {
  const TMP = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-bust-latch-'));
  if (!TMP || !fs.existsSync(TMP)) { console.log('FAIL fixture setup: mkdtemp'); fail++; return; }
  process.env.DHX_CACHE_TELEMETRY_DIR = path.join(TMP, 'telemetry');
  const t0 = Date.now() - 20 * 60 * 1000;
  const iso = (m) => new Date(t0 + m * 60 * 1000).toISOString();
  const call = (m, read, creation, diag) => JSON.stringify({ type: 'assistant', isSidechain: false, timestamp: iso(m),
    requestId: `req-${m}`, uuid: `u-${m}`, effort: 'medium', version: '2.1.322',
    message: { id: `msg-${m}`, model: 'claude-fable-5', stop_reason: 'end_turn',
      usage: { input_tokens: 5, cache_read_input_tokens: read, cache_creation_input_tokens: creation,
        cache_creation: { ephemeral_1h_input_tokens: creation, ephemeral_5m_input_tokens: 0 } },
      diagnostics: diag ? { cache_miss_reason: diag } : null } }) + '\n';
  const prompt = (m, origin, extra = {}) => JSON.stringify({ type: 'user', isSidechain: false, timestamp: iso(m),
    uuid: `p-${m}`, ...(origin ? { origin } : {}), ...extra, message: { role: 'user', content: 'go' } }) + '\n';
  const warm = (m, ctx) => call(m, ctx, 300);
  const bust = (m, creation) => call(m, 19000, creation, { type: 'messages_changed', cache_missed_input_tokens: creation - 5000 });
  const data = (sid, p) => ({ session_id: sid, transcript_path: p, version: '2.1.322',
    model: { id: 'claude-fable-5' }, effort: { level: 'medium' } });
  // Render once per appended chunk, the way the statusline refreshes after each record.
  async function session(sid, chunks) {
    const p = path.join(TMP, `${sid}.jsonl`);
    fs.writeFileSync(p, '');
    let seg = '';
    for (const c of chunks) {
      fs.appendFileSync(p, c);
      const d = data(sid, p);
      const tail = parseTranscriptTail(p);
      recordCacheTelemetry(d, tail);
      seg = await getCacheAge(d, tail);
    }
    return seg;
  }
  const RED = (x) => `\x1b[31m${x}\x1b[0m`;
  const human = { kind: 'human' };

  let seg = await session('s1', [prompt(0, human), warm(1, 150000), bust(2, 140000), warm(3, 160000), warm(4, 161000)]);
  ok('latch: a bust then warm calls in the same turn — glyph stays', seg.includes(RED('✸bust:140k')), true);

  seg = await session('s2', [prompt(0, human), warm(1, 150000), bust(2, 140000), warm(3, 160000), prompt(4, human)]);
  ok('latch: a new typed prompt clears it at once, before any call', seg.includes('✸'), false);
  seg = await session('s2b', [prompt(0, human), warm(1, 150000), bust(2, 140000), prompt(4, human), warm(5, 162000)]);
  ok('latch: the typed prompt\'s turn starts clean once its first call lands', seg.includes('✸'), false);

  seg = await session('s3', [prompt(0, human), warm(1, 150000), bust(2, 140000),
    prompt(3, { kind: 'task-notification' }), warm(4, 161000)]);
  ok('latch: a task notification after a bust — glyph stays', seg.includes(RED('✸bust:140k')), true);
  seg = await session('s3b', [prompt(0, human), warm(1, 150000), bust(2, 140000),
    prompt(3, human, { isMeta: true }), prompt(3.5, null), warm(4, 161000)]);
  ok('latch: a meta record or a tool result after a bust — glyph stays', seg.includes(RED('✸bust:140k')), true);

  seg = await session('s4', [prompt(0, human), warm(1, 150000), bust(2, 140000), warm(3, 160000),
    bust(4, 110000), warm(5, 162000)]);
  ok('latch: two busts in one turn — count and the writes of both', seg.includes(RED('✸bust×2:250k')), true);

  // No writer state (e.g. the writer failed or had no session id): today's newest-call reading.
  const pf = path.join(TMP, 'nowriter.jsonl');
  fs.writeFileSync(pf, prompt(0, human) + warm(1, 150000) + bust(2, 140000));
  seg = await getCacheAge(data('nw', pf), parseTranscriptTail(pf));
  ok('fallback: without writer state the newest bust shows, in writes', seg.includes(RED('✸bust:140k')), true);
  fs.appendFileSync(pf, prompt(3, human));
  seg = await getCacheAge(data('nw', pf), parseTranscriptTail(pf));
  ok('fallback: a typed prompt newer than the bust clears it', seg.includes('✸'), false);

  // The turn boundary itself.
  ok('turn: origin human is a typed prompt', isHumanPrompt({ type: 'user', origin: { kind: 'human' } }), true);
  ok('turn: a meta human record is not', isHumanPrompt({ type: 'user', isMeta: true, origin: { kind: 'human' } }), false);
  ok('turn: a task notification is not', isHumanPrompt({ type: 'user', origin: { kind: 'task-notification' } }), false);
  ok('turn: a tool result (no origin) is not', isHumanPrompt({ type: 'user', message: { content: [{ type: 'tool_result' }] } }), false);
  ok('turn: a sidechain human record is not', isHumanPrompt({ type: 'user', isSidechain: true, origin: { kind: 'human' } }), false);
  const kept = advanceBustTurn({ humanMs: 1000, busts: 1, writes: 50000, lastBustMs: 5000 }, 3000, []);
  ok('turn: a prompt older than a latched bust keeps that bust', kept.busts, 1);
  const fresh = advanceBustTurn({ humanMs: 1000, busts: 1, writes: 50000, lastBustMs: 2000 }, 3000, []);
  ok('turn: a prompt newer than every latched bust resets it', fresh.busts, 0);
  ok('turn: a malformed latch is replaced, never trusted', advanceBustTurn({ busts: 'x' }, null, []).busts, 0);

  fs.rmSync(TMP, { recursive: true, force: true });
}

bustLatch().then(() => {
  console.log();
  console.log(`${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
}, (e) => { console.log(`FAIL bust latch section threw: ${e && e.stack}`); process.exit(1); });
