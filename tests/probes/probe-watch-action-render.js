#!/usr/bin/env node
// probe-watch-action-render.js — exercises the AWAITING-US ACTION INBOX section
// of dhx/dhx-watch-digest.sh (the watch board; a SessionStart child until 2026-11-21, now read
// by opsband's `--json` and cross-repo's watch probes). The action section is a
// READ-ONLY, FAIL-SILENT consumer of the cross-repo Phase-21 action-state surface
// in watchlist.json (producer: scripts/watch/dhx-watch-check.cjs computes
// action_state; dhx-watch-driver.cjs writes ack/snooze). It is DISTINCT from the
// Phase-20 12-key health cache (D-05); the board carries no history delta since 2026-11-21.
//
// What this proves (the grep-can't-give-it behavioral proof, D-25):
//   1. TWO-RUN RENDER — the section is LEVEL-triggered: an awaiting_us non-snoozed
//      item renders in BOTH consecutive runs (it persists until ack/snooze
//      clears it).
//   2. FILTER CONTRACT across snooze_until — the D-13 DEFENSIVE parse:
//        null / missing / expired-ISO / malformed  -> RENDER (banner never throws)
//        future-ISO / "perma"                       -> HIDE
//      and WR-04: status != "active" HIDES even when action_state == "awaiting_us"
//      (action_state is not re-cleared on status change).
//   3. GATE TAG — a tag:"gate" awaiting_us non-snoozed item still renders (the banner
//      is a renderer; the gate-confirm guard lives in the driver/skill, not here).
//   4. FAIL-SILENT — absent / empty / non-JSON watchlist renders nothing + exits 0.
//   5. NOT BARE IDS — each rendered item carries the copy-ready ack/snooze shortcuts.
//   6. POLL STAMP SUFFIX — a parseable last_checked_at renders the ABSOLUTE
//      "· polled YYYY-MM-DD HH:MM CDT|CST" in America/Chicago (ms-precision ISO exercised — the producer's real
//      format, which needs the fractional-second strip before fromdateiso8601), never a
//      relative "N ago"; " (overdue)" appends only past the item's cadence_hours (junk ->
//      24) + 2 h; a missing or malformed last_checked_at renders the row BARE.
//   7. UPSTREAM-STATE EXCLUSION (Gap 7 / AC9) — WR-04's upstream twin. An item whose
//      last_seen_state is "closed" or "merged" HIDES even while its stored action_state
//      still reads awaiting_us; "open" and a never-polled item (field absent) RENDER.
//      The banner is level-triggered on the STORED action_state, which the checker only
//      recomputes to `resolved` on that item's next due poll -- so without this clause a
//      closed-upstream item demands action for up to cadence_hours (24h). Both selects
//      (count + rows) carry the clause, asserted together so divergence is caught.
//  11. BYTE-IDENTITY A MINUTE APART (DEC-4) — the banner is prompt bytes, so the same
//      watchlist must render the same stdout when the CLOCK advances 60 s (fresh, mid-
//      cadence and overdue rows, both inbox blocks). The clock is moved by a PATH-shim `jq`
//      that prepends `def now: $DHX_PROBE_NOW;` to each filter (jq 1.7 lets a program
//      shadow a builtin); a negative control straddles the overdue edge and must CHANGE,
//      proving the shim reaches the banner's `now` rather than passing vacuously.
//  12. FIXED ZONE, TZDATA'S LABEL (stamp convergence, 2026-09-26) — literal stamps at both 2026-27
//      DST edges, a year boundary and 1943 war time (CWT, the close review's witness against an
//      offset-to-name map), as `TZ=America/Chicago date` prints them (jq 1.7's strflocaltime %Z
//      labels September CST, so a label pin is the tooth), and byte-identical
//      stdout under caller TZ=Asia/Tokyo / UTC / America/Los_Angeles: the zone is the hook's
//      STAMP_ZONE, never the process TZ (HP-068). A control proves the caller TZ reaches children.
//
// Backs docs/decisions.md 2026-05-28 watch action-required banner-consumer row
// + the 2026-09-04 Gap 7 / AC9 row + the 2026-09-25 DEC-4 absolute-stamp row
// + the 2026-09-26 stamp-convergence row.
// Hermetic: each spawn points DHX_WATCH_DIR at a throwaway mktemp dir holding only a
// fixtured watchlist.json, and DHX_WATCH_HEALTH_CACHE at a nonexistent path — so the
// banner reads ONLY the fixture (no live ~/repos/cross-repo/watch, no live health
// cache). The banner writes no file in either mode ((19)).
// Run: node tests/probes/probe-watch-action-render.js
//
// SAFE_FOR_LIVE: yes   (mktemp watch dir + DHX_WATCH_DIR/DHX_WATCH_HEALTH_CACHE env
//                       overrides; reads only the fixture, never live state)
const { spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');
// AC-2 (2026-10-31): the banner spawn backstops and (19)'s wall-clock bound scale by the runner's load factor
// (DHX_PROBE_LOAD_FACTOR, unset on a hand run → the declared bound).
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));
const _T5000 = scaled(5000);  // banner spawn backstop: its expiry (status null) fails the cell

const BANNER = path.resolve(__dirname, '..', '..', 'dhx', 'dhx-watch-digest.sh');
const SECTION = 'Action required'; // unique header substring
const j = (o) => JSON.stringify(o);
const FUTURE = () => new Date(Date.now() + 8 * 3600 * 1000).toISOString(); // still snoozed
const EXPIRED = () => new Date(Date.now() - 8 * 3600 * 1000).toISOString(); // snooze elapsed

// A fresh `dhx-signals-view/1` document (the producer's ms-precision ISO, so the banner's fraction strip
// is exercised). `actions` maps an item id to its next_action; by default every PR-ready item in `items`
// is listed unheld, the contract's "every pr_ready row has an entry" (no view → the hold-unknown
// fallback, which is section (14)'s case, never the default).
const ISO = (ms) => new Date(ms).toISOString();
const upstreamPr = (it) => ({ kind: 'upstream_pr', state: null, condition: null, handles: [], act_handle: null,
  command: `/dhx:upstream pr ${it.url}`, reason: null, caveat: null, text: `/dhx:upstream pr ${it.url}` });
function viewFor(items, actions, over) {
  const by = {};
  for (const it of items || []) {
    if (!it || typeof it.subject_key !== 'string') continue;
    const a = actions && Object.prototype.hasOwnProperty.call(actions, it.id) ? actions[it.id]
      : ((it.pr_eligible === true || it.pr_ready === true) ? upstreamPr(it) : undefined);
    if (a === undefined) continue;
    by[it.subject_key] = { entries: [], next_action: a };
  }
  return Object.assign({ schema: 'dhx-signals-view/1', schema_minor: 0, run_id: 'run-probe-1',
    generated_at: ISO(Date.now() - 60e3), stale_after: ISO(Date.now() + 3600e3), passes: 1,
    degraded: false, watch: 'loaded', items: {}, by_subject: by }, over || {});
}

// Run the banner against a watchlist.json holding `items` (or, if `raw` is a string,
// that literal file content — for the non-JSON / empty cases). Returns {stdout, status, dir}.
// opts: view (undefined = viewFor(items); null = no file; a string = raw bytes; an object = as is),
// heartbeat (object or raw string; absent by default), health (an object → the health cache),
// args (e.g. ['--json']), keep (leave the dir for the caller to inspect and remove), files (extra
// name → content), stdin (default '').
// The history CLI defaults to a path that does not exist, so every run is hermetic and prints
// `history unavailable` (probe-watch-digest-scan.sh owns the history leg).
function runBanner(items, raw, extraEnv, opts) {
  const o = opts || {};
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'dhx-watch-action-probe-'));
  try {
    const content = raw !== undefined ? raw : j({ schema_version: 1, items });
    fs.writeFileSync(path.join(tmp, 'watchlist.json'), content);
    const view = o.view === undefined ? viewFor(items) : o.view;
    if (view !== null) fs.writeFileSync(path.join(tmp, 'signals-view.json'), typeof view === 'string' ? view : j(view));
    if (o.heartbeat !== undefined) {
      fs.writeFileSync(path.join(tmp, 'signals-heartbeat.json'), typeof o.heartbeat === 'string' ? o.heartbeat : j(o.heartbeat));
    }
    if (o.health !== undefined) fs.writeFileSync(path.join(tmp, 'health.json'), j(o.health));
    for (const [n, c] of Object.entries(o.files || {})) fs.writeFileSync(path.join(tmp, n), c);
    if (o.prepare) o.prepare(tmp);
    const res = spawnSync('bash', [BANNER, ...(o.args || [])], {
      input: o.stdin === undefined ? '' : o.stdin,
      env: {
        ...process.env,
        DHX_WATCH_DIR: tmp,
        DHX_WATCH_HEALTH_CACHE: path.join(tmp, o.health !== undefined ? 'health.json' : 'no-health-cache.json'),
        DHX_WATCH_HISTORY_CLI: path.join(tmp, 'no-history-cli.cjs'),
        ...(extraEnv || {}),
      },
      encoding: 'utf8',
      timeout: _T5000,
    });
    return { stdout: res.stdout || '', status: res.status, dir: o.keep ? tmp : null };
  } finally {
    if (!o.keep) fs.rmSync(tmp, { recursive: true, force: true });
  }
}

// A canonical awaiting_us, never-snoozed, active item.
// Its subject_key is stamped from its id (45-06 stamps every row), so the default view can list it.
const item = (over) => {
  const it = Object.assign({
    id: 'o-r-1', url: 'https://github.com/o/r/issues/1', tag: 'claude-code',
    status: 'active', action_state: 'awaiting_us', snooze_until: null,
    last_seen_labels: ['bug', 'area:core'],
  }, over || {});
  if (!Object.prototype.hasOwnProperty.call(over || {}, 'subject_key')) it.subject_key = `watch:o/r#${it.id}`;
  return it;
};

let pass = 0, fail = 0;
function check(name, cond, detail) {
  if (cond) { console.log(`OK   ${name}`); pass++; }
  else { console.log(`FAIL ${name}`); if (detail) console.log(`      ${detail}`); fail++; }
}

// ── (1) TWO-SESSION RENDER — level-triggered persistence across consecutive runs ──
{
  const items = [item({ id: 'persist-1' })];
  const r1 = runBanner(items);
  const r2 = runBanner(items); // same fixture, second session
  check('(1) session-1 renders Action required section', r1.stdout.includes(SECTION), `s1=${j(r1.stdout)}`);
  check('(1) session-1 renders the awaiting_us item', r1.stdout.includes('persist-1'), `s1=${j(r1.stdout)}`);
  check('(1) session-2 STILL renders it (level-triggered, not edge)',
    r2.stdout.includes(SECTION) && r2.stdout.includes('persist-1'), `s2=${j(r2.stdout)}`);
  check('(1) both sessions exit 0', r1.status === 0 && r2.status === 0, `s1=${r1.status} s2=${r2.status}`);
}

// ── (2) FILTER CONTRACT — every snooze_until disposition + WR-04 status clause ──
const RENDER_CASES = [
  { name: 'null snooze_until',     over: { id: 'render-null', snooze_until: null } },
  { name: 'missing snooze_until',  over: { id: 'render-missing' }, drop: ['snooze_until'] },
  { name: 'expired ISO',           over: { id: 'render-expired', snooze_until: EXPIRED() } },
  { name: 'malformed snooze_until', over: { id: 'render-malformed', snooze_until: 'not-a-date' } },
];
const HIDE_CASES = [
  { name: 'future ISO (still snoozed)', over: { id: 'hide-future', snooze_until: FUTURE() } },
  { name: '"perma" snooze',             over: { id: 'hide-perma', snooze_until: 'perma' } },
  { name: 'awaiting_them (not us)',     over: { id: 'hide-them', action_state: 'awaiting_them' } },
  { name: 'WR-04 status=closed',        over: { id: 'hide-closed', status: 'closed' } },
];
function build(spec) {
  const it = item(spec.over);
  for (const k of (spec.drop || [])) delete it[k];
  return it;
}
for (const c of RENDER_CASES) {
  const r = runBanner([build(c)]);
  check(`(2) RENDER: ${c.name}`,
    r.status === 0 && r.stdout.includes(SECTION) && r.stdout.includes(c.over.id),
    `status=${r.status} out=${j(r.stdout)}`);
}
for (const c of HIDE_CASES) {
  const r = runBanner([build(c)]);
  check(`(2) HIDE: ${c.name}`,
    r.status === 0 && !r.stdout.includes(c.over.id),
    `status=${r.status} out=${j(r.stdout)}`);
}
// Combined fixture: 4 render + 4 hide → count is exactly 4, no hidden id leaks.
{
  const items = [...RENDER_CASES, ...HIDE_CASES].map(build);
  const r = runBanner(items);
  check('(2) combined: header reports count 4', r.stdout.includes('Action required (4)'), `out=${j(r.stdout)}`);
  check('(2) combined: all 4 render ids present',
    RENDER_CASES.every((c) => r.stdout.includes(c.over.id)), `out=${j(r.stdout)}`);
  check('(2) combined: no hide id leaks',
    HIDE_CASES.every((c) => !r.stdout.includes(c.over.id)), `out=${j(r.stdout)}`);
  check('(2) combined: banner does not throw', r.status === 0, `status=${r.status}`);
}

// ── (3) GATE TAG — gate-tagged awaiting_us non-snoozed item still renders ──
{
  const r = runBanner([item({ id: 'gate-item', tag: 'gate' })]);
  check('(3) gate-tagged item renders (banner is a renderer, not the gate-confirm guard)',
    r.stdout.includes(SECTION) && r.stdout.includes('gate-item'), `out=${j(r.stdout)}`);
}

// ── (4) FAIL-SILENT — absent / empty / non-JSON watchlist → silent + exit 0 ──
const SILENT_CASES = [
  { name: 'no items (empty array)', items: [] },
  { name: 'non-JSON garbage', raw: 'not json at all {{{' },
  { name: 'empty file', raw: '' },
  { name: 'object missing items', raw: j({ schema_version: 1 }) },
];
for (const c of SILENT_CASES) {
  const r = runBanner(c.items, c.raw);
  check(`(4) fail-silent: ${c.name} → no section + exit 0`,
    r.status === 0 && !r.stdout.includes(SECTION),
    `status=${r.status} out=${j(r.stdout)}`);
}

// ── (5) NOT BARE IDS — rendered item carries copy-ready ack + snooze shortcuts ──
{
  const r = runBanner([item({ id: 'shortcut-1' })]);
  check('(5) renders copy-ready ack shortcut', r.stdout.includes('ack shortcut-1'), `out=${j(r.stdout)}`);
  check('(5) renders copy-ready snooze shortcut', r.stdout.includes('snooze shortcut-1 8h'), `out=${j(r.stdout)}`);
  check('(5) renders the url (openable identity)',
    r.stdout.includes('https://github.com/o/r/issues/1'), `out=${j(r.stdout)}`);
}

// ── (6) POLL STAMP SUFFIX — absolute last_checked_at, cadence-keyed overdue, D-13 fail-silent ──
{
  // Expected stamp from Node's ICU, an oracle independent of the hook's jq arithmetic.
  const chi = new Intl.DateTimeFormat('en-US', {
    timeZone: 'America/Chicago', hourCycle: 'h23', year: 'numeric', month: '2-digit', day: '2-digit',
    hour: '2-digit', minute: '2-digit', timeZoneName: 'short',
  });
  const stamp = (iso) => {
    const o = {};
    for (const p of chi.formatToParts(new Date(iso))) o[p.type] = p.value;
    return `${o.year}-${o.month}-${o.day} ${o.hour}:${o.minute} ${o.timeZoneName}`;
  };
  const ago = (h) => new Date(Date.now() - h * 3600 * 1000).toISOString();
  // 9h ago, ms-precision ISO (toISOString) — the producer's real format; proves the
  // fractional-second strip works (without it, fromdateiso8601 throws on every real
  // timestamp and the suffix never renders).
  const nineH = ago(9);
  const rH = runBanner([item({ id: 'age-hours', last_checked_at: nineH })]);
  check('(6) renders the absolute poll stamp (ms-precision ISO parsed)',
    rH.stdout.includes(`· polled ${stamp(nineH)}\n`), `out=${j(rH.stdout)}`);
  check('(6) renders no relative age text (" ago") on an inbox row',
    rH.status === 0 && !/polled [^\n]* ago/.test(rH.stdout), `out=${j(rH.stdout)}`);

  // Overdue edge: the item's own cadence_hours (default 24) + 2 h grace.
  const r25 = runBanner([item({ id: 'age-25h', cadence_hours: 24, last_checked_at: ago(25) })]);
  check('(6) 25h on a 24h cadence → within grace, no "(overdue)"',
    r25.stdout.includes('· polled ') && !r25.stdout.includes('(overdue)'), `out=${j(r25.stdout)}`);
  const t27 = ago(27);
  const r27 = runBanner([item({ id: 'age-27h', cadence_hours: 24, last_checked_at: t27 })]);
  check('(6) 27h on a 24h cadence → "· polled <stamp> (overdue)"',
    r27.stdout.includes(`· polled ${stamp(t27)} (overdue)\n`), `out=${j(r27.stdout)}`);
  const r168 = runBanner([item({ id: 'age-27h-weekly', cadence_hours: 168, last_checked_at: t27 })]);
  check('(6) 27h on a 168h cadence → no "(overdue)" (the item\'s own cadence governs)',
    r168.stdout.includes('· polled ') && !r168.stdout.includes('(overdue)'), `out=${j(r168.stdout)}`);
  const rJunk = runBanner([item({ id: 'age-27h-junk', cadence_hours: 'x', last_checked_at: t27 }),
                           item({ id: 'age-27h-absent', last_checked_at: t27 })]);
  check('(6) junk / absent cadence_hours fall back to 24 (normalizeCadence rule) → both overdue',
    (rJunk.stdout.match(/\(overdue\)/g) || []).length === 2, `out=${j(rJunk.stdout)}`);
  const rSkew = runBanner([item({ id: 'age-future', last_checked_at: ago(-0.2) })]);
  check('(6) a future stamp (clock skew) renders its stamp, never "(overdue)"',
    rSkew.stdout.includes('· polled ') && !rSkew.stdout.includes('(overdue)'), `out=${j(rSkew.stdout)}`);
  const rPr = runBanner([item({ id: 'age-pr', pr_eligible: true, cadence_hours: 24, last_checked_at: t27 })]);
  check('(6) the PR-ready block renders the same stamp + overdue suffix',
    rPr.stdout.includes('Ready for your PR (1)') && rPr.stdout.includes(`· polled ${stamp(t27)} (overdue)\n`),
    `out=${j(rPr.stdout)}`);

  // Missing field → row renders bare, no suffix (fail-silent leg).
  const rNone = runBanner([item({ id: 'age-absent' })]);
  check('(6) missing last_checked_at → row renders bare (no "polled")',
    rNone.status === 0 && rNone.stdout.includes('age-absent') && !rNone.stdout.includes('polled'),
    `status=${rNone.status} out=${j(rNone.stdout)}`);

  // Malformed field → same bare render, banner never throws.
  const rBad = runBanner([item({ id: 'age-malformed', last_checked_at: 'not-a-date' })]);
  check('(6) malformed last_checked_at → row renders bare + exit 0',
    rBad.status === 0 && rBad.stdout.includes('age-malformed') && !rBad.stdout.includes('polled'),
    `status=${rBad.status} out=${j(rBad.stdout)}`);
}

// ── (7) UPSTREAM-STATE EXCLUSION (Gap 7 / AC9) — closed/merged never demand action ──
// Negative control: every HIDE case below FAILS against the pre-Gap-7 selects (measured
// 2026-09-04 — a 3-item fixture counted 3, of which only 1 was actionable). The RENDER
// cases pass both before and after; they are the guard that the clause did not become a
// blanket suppression, and the never-polled case pins the jq null-safety (`null != "closed"`
// is true, so an item the checker has never reached still surfaces).
const UPSTREAM_HIDE = [
  { name: 'last_seen_state=closed (the #2140 shape)', over: { id: 'up-closed', last_seen_state: 'closed' } },
  { name: 'last_seen_state=merged',                   over: { id: 'up-merged', last_seen_state: 'merged' } },
];
const UPSTREAM_RENDER = [
  { name: 'last_seen_state=open',            over: { id: 'up-open', last_seen_state: 'open' } },
  { name: 'last_seen_state absent (never polled)', over: { id: 'up-unpolled' } },
];
for (const c of UPSTREAM_HIDE) {
  const r = runBanner([build(c)]);
  check(`(7) HIDE: ${c.name}`,
    r.status === 0 && !r.stdout.includes(c.over.id) && !r.stdout.includes(SECTION),
    `status=${r.status} out=${j(r.stdout)}`);
}
for (const c of UPSTREAM_RENDER) {
  const r = runBanner([build(c)]);
  check(`(7) RENDER: ${c.name}`,
    r.status === 0 && r.stdout.includes(SECTION) && r.stdout.includes(c.over.id),
    `status=${r.status} out=${j(r.stdout)}`);
}
// Combined: the COUNT select and the ROWS select must agree. A clause added to only one
// would show here as a header count that does not match the rows rendered beneath it.
{
  const items = [...UPSTREAM_HIDE, ...UPSTREAM_RENDER].map(build);
  const r = runBanner(items);
  check('(7) combined: header count is 2 (count select carries the clause)',
    r.stdout.includes('Action required (2)'), `out=${j(r.stdout)}`);
  check('(7) combined: exactly the 2 render ids appear (rows select carries it too)',
    UPSTREAM_RENDER.every((c) => r.stdout.includes(c.over.id))
      && UPSTREAM_HIDE.every((c) => !r.stdout.includes(c.over.id)), `out=${j(r.stdout)}`);
  check('(7) combined: banner does not throw', r.status === 0, `status=${r.status}`);
}

// ── (8) PR-READY BLOCK (AC7 / Gap 5) — the two blocks PARTITION ──────────────────────
// The criterion: an approval label must produce a signal meaning "this issue is now eligible for
// OUR PR", DISTINCT from awaiting_us ("they need a reply from us"). Producer: cross-repo's checker
// derives `pr_eligible` level-triggered from current labels. This surfacer is a read-only consumer.
//
// Two clauses, both load-bearing, asserted separately below:
//   · pr_eligible                    — membership in the new block
//   · last_seen_open_closing_pr      — EXCLUDES an issue whose fix is already in flight. Without it
//                                      the block rendered 16 rows on live data, 13 already PR'd.
//
// The partition assertion is the one that matters. Action-required excludes EXACTLY this block's
// membership test, so no item can render in both AND — the trap this guards — no item can fall
// through BOTH. An approved item that also has an in-flight PR and a genuine maintainer question
// must stay in Action required; a naive `.pr_eligible != true` exclusion would vanish it entirely.
const PR_SECTION = 'Ready for your PR';
// Section-scoped fixture: the PR-ready rows render `.url` (the action rows render `.id` in their
// shortcut), so two eligible items sharing the helper's constant url render byte-identically and
// nothing downstream can tell them apart. Overriding url HERE keeps that need local — an earlier
// attempt to derive url from id in the shared helper above broke case (5), which asserts the
// literal constant url. Shared fixture semantics are load-bearing for the 35 assertions above it.
const prItem = (over) => item(Object.assign({ url: `https://github.com/o/r/issues/${over.id}` }, over));
{
  // Eligible, no in-flight PR → PR block, and OUT of Action required.
  const r = runBanner([prItem({ id: 'prready-1', pr_eligible: true })]);
  check('(8) eligible item renders in the PR-ready block',
    r.stdout.includes(PR_SECTION) && r.stdout.includes('prready-1'), `out=${j(r.stdout)}`);
  check('(8) ...and is NOT also in Action required (blocks are exclusive)',
    !r.stdout.includes(SECTION), `out=${j(r.stdout)}`);
  check('(8) PR-ready row offers the pr verb, never ack (ack sets awaiting_them — the burying bug)',
    r.stdout.includes('/dhx:upstream pr') && !r.stdout.includes('ack prready-1'), `out=${j(r.stdout)}`);
  check('(8) banner does not throw', r.status === 0, `status=${r.status}`);
}
{
  // THE NO-VANISH CASE. Eligible AND a closing PR already open AND awaiting_us: excluded from the
  // PR block by the closing-PR clause, so it MUST remain in Action required. If this row ever goes
  // red, the Action-required exclusion has been widened to bare `.pr_eligible` and this item is
  // rendering nowhere at all.
  const r = runBanner([prItem({ id: 'novanish-1', pr_eligible: true, last_seen_open_closing_pr: true })]);
  check('(8) eligible + in-flight PR is EXCLUDED from the PR-ready block',
    !r.stdout.includes('Ready for your PR (1)'), `out=${j(r.stdout)}`);
  check('(8) NO-VANISH: it stays in Action required rather than disappearing from both',
    r.stdout.includes(SECTION) && r.stdout.includes('novanish-1'), `out=${j(r.stdout)}`);
}
{
  // A snoozed eligible item hides — the snooze clause is carried here byte-identically with the
  // action pair, so silencing works on these rows even though the row does not advertise the verb.
  const r = runBanner([prItem({ id: 'prsnooze-1', pr_eligible: true, snooze_until: FUTURE() })]);
  check('(8) snoozed eligible item hides from the PR-ready block',
    !r.stdout.includes('prsnooze-1'), `out=${j(r.stdout)}`);
}
{
  // Non-eligible items are untouched — the clause must be null-safe, not merely correct on `true`.
  const cases = [
    { name: 'pr_eligible absent', over: { id: 'noel-absent' } },
    { name: 'pr_eligible false',  over: { id: 'noel-false', pr_eligible: false } },
    { name: 'pr_eligible null',   over: { id: 'noel-null', pr_eligible: null } },
  ];
  for (const c of cases) {
    const r = runBanner([prItem(c.over)]);
    check(`(8) unchanged for ${c.name}: still Action required, not PR-ready`,
      r.stdout.includes(SECTION) && r.stdout.includes(c.over.id) && !r.stdout.includes(PR_SECTION),
      `out=${j(r.stdout)}`);
  }
}
{
  // Combined: count and rows selects must agree, exactly as section (7) asserts for the action pair.
  // A clause added to only one select shows up here as a header count that contradicts the rows.
  const items = [
    prItem({ id: 'mix-eligible-a', pr_eligible: true }),
    prItem({ id: 'mix-eligible-b', pr_eligible: true }),
    prItem({ id: 'mix-inflight', pr_eligible: true, last_seen_open_closing_pr: true }),
    prItem({ id: 'mix-plain' }),
  ];
  const r = runBanner(items);
  check('(8) combined: PR-ready header count is 2 (count select carries both clauses)',
    r.stdout.includes('Ready for your PR (2)'), `out=${j(r.stdout)}`);
  check('(8) combined: exactly the 2 eligible ids appear under it (rows select agrees)',
    r.stdout.includes('mix-eligible-a') && r.stdout.includes('mix-eligible-b'), `out=${j(r.stdout)}`);
  check('(8) combined: Action required count is 2 (the in-flight + the plain item)',
    r.stdout.includes('Action required (2)'), `out=${j(r.stdout)}`);
  // Membership, not occurrence count: an id appears TWICE inside its own row (once in the url, once
  // in the shortcut argument), so counting raw substrings measures row shape rather than placement.
  // Split at the PR header and ask which side each id landed on — exactly one, never both, never none.
  const [actionHalf, prHalf] = r.stdout.split(PR_SECTION);
  check('(8) combined: every item renders in exactly one block — none lost, none doubled',
    items.every((it) => (actionHalf.includes(it.id) ? 1 : 0) + ((prHalf || '').includes(it.id) ? 1 : 0) === 1),
    `out=${j(r.stdout)}`);
  check('(8) combined: banner does not throw', r.status === 0, `status=${r.status}`);
}
{
  // Silent-on-no-deltas: a session whose ONLY output is the PR-ready block must still emit it. The
  // early-exit guard lists every section by name, and a block omitted from it is swallowed entirely —
  // the failure is silent, which is why it is pinned rather than inferred.
  const r = runBanner([prItem({ id: 'onlyblock-1', pr_eligible: true, action_state: 'awaiting_them' })]);
  check('(8) PR-ready block survives the silent-on-no-deltas guard as the sole output',
    r.stdout.includes(PR_SECTION) && r.stdout.includes('onlyblock-1'), `out=${j(r.stdout)}`);
  check('(8) ...and it renders independently of action_state (ack no longer buries it)',
    !r.stdout.includes(SECTION), `out=${j(r.stdout)}`);
}

// ── (9) ORIGIN-REPORT CONTEXT LINE (v2.6 Signals R1, 2026-09-25) ──
// The checker stamps origin_report {path, linked_at} — the report whose **Watchlist:** line filed
// the item. Both ask-blocks render it as ONE context sub-line between the row and its `›` command,
// only when .origin_report.path is a non-empty string. Context only: membership, counts and the `›`
// line are byte-identical with or without it. Fail-silent on a malformed pointer (never a throw —
// a jq error here would blank the WHOLE block, not just the line).
{
  // Undated fixture names on purpose: scripts/sync-public-mirror.sh refuses to publish a dated
  // reports/<date>-<slug>.md path on a code line (it reads as a private report reference).
  const LINK = { path: 'reports/origin-x.md', linked_at: '2026-09-24T00:00:00.000Z' };
  const CTX = (p) => `\n      ↳ from ${p}\n      › `;
  const r = runBanner([
    prItem({ id: 'orl-ready', pr_eligible: true, origin_report: LINK }),
    item({ id: 'orl-action', url: 'https://github.com/o/r/issues/77', origin_report: { ...LINK, path: 'reports/done/origin-y.md' } }),
    prItem({ id: 'orl-bare-ready', pr_eligible: true, origin_report: null }),
    item({ id: 'orl-bare-action', url: 'https://github.com/o/r/issues/78' }),
  ]);
  const [actionHalf, prHalf] = r.stdout.split(PR_SECTION);
  check('(9) a linked Ready row carries "↳ from <path>" directly above its › line',
    (prHalf || '').includes(`issues/orl-ready${CTX('reports/origin-x.md')}/dhx:upstream pr https://github.com/o/r/issues/orl-ready`),
    `out=${j(r.stdout)}`);
  check('(9) a linked Action row carries "↳ from <path>" (reports/done/ path as stored)',
    actionHalf.includes(`issues/77${CTX('reports/done/origin-y.md')}/dhx:watch ack orl-action`), `out=${j(r.stdout)}`);
  check('(9) exactly two context lines — unlinked rows (null / absent) render none',
    (r.stdout.match(/↳ from /g) || []).length === 2, `out=${j(r.stdout)}`);
  check('(9) unlinked rows keep the bare row → › shape',
    (prHalf || '').includes('issues/orl-bare-ready\n      › /dhx:upstream pr ')
      && actionHalf.includes('issues/78\n      › /dhx:watch ack orl-bare-action'), `out=${j(r.stdout)}`);
  check('(9) context line never moves counts (Action 2, Ready 2)',
    r.stdout.includes('Action required (2)') && r.stdout.includes('Ready for your PR (2)'), `out=${j(r.stdout)}`);
}
{
  // Malformed pointers the validator would refuse, if a hand edit ever landed one: the row still
  // renders, bare. A throwing clause would silently empty the whole block instead.
  const bad = [
    { id: 'orl-str', origin_report: 'reports/x.md' },
    { id: 'orl-nopath', origin_report: { linked_at: '2026-09-24T00:00:00Z' } },
    { id: 'orl-numpath', origin_report: { path: 7 } },
    { id: 'orl-empty', origin_report: { path: '' } },
  ];
  const r = runBanner(bad.map((o) => prItem({ ...o, pr_eligible: true })));
  check('(9) malformed origin_report: every row still renders, none with a context line',
    bad.every((o) => r.stdout.includes(`/dhx:watch snooze ${o.id} 8h`)) && !r.stdout.includes('↳'),
    `out=${j(r.stdout)}`);
  check('(9) malformed origin_report: banner exits 0', r.status === 0, `status=${r.status}`);
}

// ── (10) ROW TAG = getTags(item)[0] || 'untagged' (2026-09-25) ──
// The row programs read the legacy single `.tag` alone, so every tags[]-only item rendered a BLANK
// tag slot (live: gsd-core #4936). primary_tag mirrors cross-repo dhx-watch-shared.cjs getTags rule
// for rule — an ARRAY tags wins even when empty; members trimmed, lowercased, non-strings and blanks
// dropped; else a non-empty string tag; else 'untagged' (the checker's digest-event tag fallback).
{
  const cases = [
    { id: 'tg-array',   over: { tags: ['gsd', 'gsd-core'] },                 want: 'gsd' },
    { id: 'tg-messy',   over: { tags: [7, '  ', ' GSD-Core '] },             want: 'gsd-core' },
    { id: 'tg-legacy',  over: { tag: 'claude-code' },                        want: 'claude-code' },
    { id: 'tg-emptyarr', over: { tags: [], tag: 'ignored-legacy' },          want: 'untagged' },
    { id: 'tg-none',    over: {}, drop: ['tag'],                             want: 'untagged' },
  ];
  const mk = (c, extra) => { const o = item(Object.assign({ id: c.id, url: `https://github.com/o/r/issues/${c.id}` }, c.over, extra));
    for (const k of c.drop || []) delete o[k]; if (!('tag' in c.over)) delete o.tag; return o; };
  const r = runBanner(cases.map((c) => mk(c)).concat(cases.map((c) => mk({ ...c, id: `${c.id}-pr` }, { pr_eligible: true }))));
  for (const c of cases) {
    for (const id of [c.id, `${c.id}-pr`]) {
      check(`(10) ${id}: row leads with tag "${c.want}"`,
        r.stdout.includes(`\n    ${c.want} · bug, area:core · https://github.com/o/r/issues/${id}`), `out=${j(r.stdout)}`);
    }
  }
  check('(10) no row renders a blank tag slot', !/\n     · /.test(r.stdout), `out=${j(r.stdout)}`);
  check('(10) both blocks still count every row (5 + 5)',
    r.stdout.includes('Action required (5)') && r.stdout.includes('Ready for your PR (5)'), `out=${j(r.stdout)}`);
}

// ── (11) BYTE-IDENTITY A MINUTE APART (DEC-4) — this stdout is prompt bytes ──
{
  const realJq = spawnSync('bash', ['-c', 'command -v jq'], { encoding: 'utf8' }).stdout.trim();
  const bin = fs.mkdtempSync(path.join(os.tmpdir(), 'dhx-watch-clock-shim-'));
  try {
    // Prepend `def now: <DHX_PROBE_NOW>;` to the first non-option argument (the filter).
    fs.writeFileSync(path.join(bin, 'jq'), `#!/usr/bin/env bash
REAL=${JSON.stringify(realJq)}
[ -n "\${DHX_PROBE_NOW:-}" ] || exec "$REAL" "$@"
out=(); done=0
while [ $# -gt 0 ]; do
  if [ $done = 1 ]; then out+=("$1"); shift; continue; fi
  case "$1" in
    --arg|--argjson|--slurpfile|--rawfile) out+=("$1" "$2" "$3"); shift 3 ;;
    -*) out+=("$1"); shift ;;
    *) out+=("def now: \${DHX_PROBE_NOW}; $1"); done=1; shift ;;
  esac
done
exec "$REAL" "\${out[@]}"
`, { mode: 0o755 });
    const T0 = Math.floor(Date.now() / 1000);
    const at = (secs) => new Date((T0 - secs) * 1000 + 123).toISOString();
    const clock = (t) => ({ PATH: `${bin}:${process.env.PATH}`, DHX_PROBE_NOW: String(t) });
    const pair = (items) => [runBanner(items, undefined, clock(T0)), runBanner(items, undefined, clock(T0 + 60))];
    const cases = [
      { name: 'fresh (30m → 31m)', secs: 30 * 60, overdue: false },
      { name: 'mid-cadence (3h10m → 3h11m)', secs: 190 * 60, overdue: false },
      { name: 'overdue (30h → 30h01m)', secs: 30 * 3600, overdue: true },
    ];
    for (const c of cases) {
      const items = [item({ id: 'bi-act', cadence_hours: 24, last_checked_at: at(c.secs) }),
                     item({ id: 'bi-pr', pr_eligible: true, cadence_hours: 24, last_checked_at: at(c.secs) })];
      const [a, b] = pair(items);
      check(`(11) ${c.name}: both inbox blocks render, stdout byte-identical a minute apart`,
        a.status === 0 && b.status === 0 && a.stdout.includes('bi-act') && a.stdout.includes('Ready for your PR (1)')
          && a.stdout.includes('(overdue)') === c.overdue && a.stdout === b.stdout,
        `a=${j(a.stdout)} b=${j(b.stdout)}`);
    }
    // Negative control: 30 s short of the overdue edge (26 h) at T0, 30 s past it at T0+60.
    const [e1, e2] = pair([item({ id: 'bi-edge', cadence_hours: 24, last_checked_at: at(26 * 3600 - 30) })]);
    check('(11) negative control: crossing the overdue edge DOES change stdout (the clock shim reaches `now`)',
      !e1.stdout.includes('(overdue)') && e2.stdout.includes('(overdue)'), `t0=${j(e1.stdout)} t60=${j(e2.stdout)}`);
  } finally {
    fs.rmSync(bin, { recursive: true, force: true });
  }
}

// ── (12) FIXED ZONE, DST-CORRECT LABEL — America/Chicago from the hook, not the caller ──
{
  // Literals verified against `TZ=America/Chicago date '+%Y-%m-%d %H:%M %Z'` (2026-09-26).
  const cases = [
    ['2026-09-26T02:50:12.345Z', '2026-09-25 21:50 CDT'], // the jq %Z trap: strflocaltime says CST
    ['2026-12-26T02:50:00.000Z', '2026-12-25 20:50 CST'],
    ['2026-11-01T06:59:00.000Z', '2026-11-01 01:59 CDT'], // fall back: the repeated hour, first pass
    ['2026-11-01T07:00:00.000Z', '2026-11-01 01:00 CST'], //            ... second pass
    ['2027-03-14T07:59:00.000Z', '2027-03-14 01:59 CST'], // spring forward: last minute before the gap
    ['2027-03-14T08:00:00.000Z', '2027-03-14 03:00 CDT'], //                 first minute after it
    ['2027-01-01T03:00:00.000Z', '2026-12-31 21:00 CST'], // still the old year in Chicago
    ['1943-07-01T12:00:00.000Z', '1943-07-01 07:00 CWT'], // war time: same offset as CDT, different name
    ['1883-11-18T18:00:00.000Z', '1883-11-18 12:00 CST'], // the switch to standard time: date's %s echo differs here
  ];
  const items = cases.map(([iso], i) => item({ id: `zone-${i}`, cadence_hours: 24, last_checked_at: iso }));
  const base = runBanner(items);
  for (const [iso, want] of cases) {
    check(`(12) ${iso} renders "· polled ${want}"`, new RegExp(`· polled ${want}( \\(overdue\\))?\\n`).test(base.stdout),
      `out=${j(base.stdout)}`);
  }
  for (const tz of ['Asia/Tokyo', 'UTC', 'America/Los_Angeles']) {
    const r = runBanner(items, undefined, { TZ: tz });
    check(`(12) caller TZ=${tz}: stdout byte-identical to the default run`,
      r.status === 0 && base.status === 0 && r.stdout === base.stdout, `base=${j(base.stdout)} tz=${j(r.stdout)}`);
  }
  // Control: the caller TZ does reach a child, so the identity above is the hook pinning its zone.
  const ctl = spawnSync('date', ['-d', '2026-09-26T02:50:12Z', '+%Z'], { env: { ...process.env, TZ: 'Asia/Tokyo' }, encoding: 'utf8' });
  check('(12) control: a child given TZ=Asia/Tokyo renders JST (the env reaches it)', (ctl.stdout || '').trim() === 'JST',
    `got=${j(ctl.stdout)}`);
}

// ── (13) THE SIX D-10 FORMS, JSON → TEXT (cross-repo 45.1 D-06, D-10, D-01) ──
// Every expected string is copied from cross-repo scripts/lib/signals-view.cjs (formatAction,
// VIEW_FALLBACK); the cross-check at the end of this section re-derives them from that file when it
// is present, so a contract change reds here instead of drifting. A ready row is rewritten, never
// hidden; only the unheld forms carry `/dhx:upstream pr`.
const SV_LIB = '/home/dhx/repos/cross-repo/scripts/lib/signals-view.cjs';
const FALLBACK = 'hold state unknown — /dhx:schedule health';
const held = (state, condition, handles) => ({ kind: 'held', state, condition, handles, act_handle: null, command: null,
  reason: null, caveat: null,
  text: state === 'waiting' ? `waiting on ${condition} → ${handles.join(', ')}`
    : state === 'snoozed' ? `snoozed until ${condition} → ${handles.join(', ')}`
      : `waiting (source unavailable) → ${handles.join(', ')}` });
const D10 = (() => {
  const u = (id) => prItem({ id, pr_eligible: true, action_state: 'awaiting_them' });
  const items = [u('d10-unheld'), u('d10-caveat'), u('d10-waiting'), u('d10-snoozed'), u('d10-unavail'), u('d10-unknown')];
  const caveat = Object.assign(upstreamPr(items[1]), { reason: 'third_party_pr_open',
    caveat: 'third-party fix PR open: https://github.com/x/y/pull/9 (+1 more)' });
  const actions = {
    'd10-caveat': caveat,
    'd10-waiting': held('waiting', 'pr_merged on o/r#5285', ['cross-repo/fix-5441']),
    'd10-snoozed': held('snoozed', '2026-11-01 15:00Z', ['cross-repo/a', 'cross-repo/b']),
    'd10-unavail': held('unavailable', null, ['cross-repo/c']),
  };
  // d10-unknown is deliberately absent from the view: a pr-ready row a fresh view does not list.
  const view = viewFor(items.filter((i) => i.id !== 'd10-unknown'), actions);
  const want = {
    'd10-unheld': `/dhx:upstream pr ${items[0].url} · /dhx:watch snooze d10-unheld 8h`,
    'd10-caveat': `/dhx:upstream pr ${items[1].url} · /dhx:watch snooze d10-caveat 8h · ${caveat.caveat}`,
    'd10-waiting': 'waiting on pr_merged on o/r#5285 → cross-repo/fix-5441 · /dhx:watch snooze d10-waiting 8h',
    'd10-snoozed': 'snoozed until 2026-11-01 15:00Z → cross-repo/a, cross-repo/b · /dhx:watch snooze d10-snoozed 8h',
    'd10-unavail': 'waiting (source unavailable) → cross-repo/c · /dhx:watch snooze d10-unavail 8h',
    'd10-unknown': `${FALLBACK} · /dhx:watch snooze d10-unknown 8h`,
  };
  return { items, view, actions, want };
})();
const readyHalf = (out) => (out.split(PR_SECTION)[1] || '');
const prLines = (out) => readyHalf(out).split('\n').filter((l) => l.startsWith('      › '));
{
  const t = runBanner(D10.items, undefined, undefined, { view: D10.view });
  const jr = runBanner(D10.items, undefined, undefined, { view: D10.view, args: ['--json'] });
  let doc = null; try { doc = JSON.parse(jr.stdout); } catch (_) { /* reported below */ }
  check('(13) --json prints one dhx-watch-banner/1 document, view ok, exit 0',
    jr.status === 0 && doc && doc.schema === 'dhx-watch-banner/1' && doc.view.status === 'ok', `out=${j(jr.stdout)}`);
  for (const [id, line] of Object.entries(D10.want)) {
    check(`(13) ${id} renders "› ${line.slice(0, 48)}…"`, t.stdout.includes(`\n      › ${line}\n`) || t.stdout.endsWith(`\n      › ${line}`),
      `out=${j(t.stdout)}`);
  }
  check('(13) ready block: header counts all six rows, none hidden', t.stdout.includes('Ready for your PR (6)'), `out=${j(t.stdout)}`);
  check('(13) exactly the two unheld rows carry /dhx:upstream pr (held and unknown never do)',
    (readyHalf(t.stdout).match(/› \/dhx:upstream pr /g) || []).length === 2, `out=${j(t.stdout)}`);
  // JSON → text agreement: each pr row's › line is rebuilt from its JSON action alone.
  const prRows = doc ? doc.rows.filter((r) => r.block === 'pr') : [];
  const rebuilt = prRows.map((r) => `      › ${r.action.text} · /dhx:watch snooze ${r.id} 8h${r.action.caveat ? ` · ${r.action.caveat}` : ''}`);
  check('(13) JSON → text: every ready row\'s › line is its JSON action, in JSON order',
    prRows.length === 6 && j(rebuilt) === j(prLines(t.stdout)), `json=${j(rebuilt)} text=${j(prLines(t.stdout))}`);
  const byId = Object.fromEntries(prRows.map((r) => [r.id, r.action]));
  check('(13) JSON: held and hold-unknown rows carry command null; unheld rows carry the PR command',
    ['d10-waiting', 'd10-snoozed', 'd10-unavail', 'd10-unknown'].every((id) => byId[id] && byId[id].command === null)
      && byId['d10-unheld'] && byId['d10-unheld'].command === `/dhx:upstream pr ${D10.items[0].url}`, `json=${j(byId)}`);
  check('(13) JSON: the unlisted row is the fallback with view_status row-missing',
    byId['d10-unknown'] && byId['d10-unknown'].text === FALLBACK && byId['d10-unknown'].view_status === 'row-missing', `json=${j(byId['d10-unknown'])}`);
  check('(13) JSON: the caveat rides the action (reason third_party_pr_open), never the command',
    byId['d10-caveat'] && byId['d10-caveat'].reason === 'third_party_pr_open' && byId['d10-caveat'].command === `/dhx:upstream pr ${D10.items[1].url}`,
    `json=${j(byId['d10-caveat'])}`);
  // The act form (outstanding work item) — kept out of D10 because the interim band parser reads only
  // `/dhx:upstream pr` as a PR command (Task 3's D-56 gate reads D10).
  const actItem = prItem({ id: 'd10-act', pr_eligible: true, action_state: 'awaiting_them' });
  const act = { kind: 'act', state: 'outstanding', condition: null, handles: ['cross-repo/x'], act_handle: 'cross-repo/x',
    command: '/dhx:schedule act cross-repo/x', reason: null, caveat: null, text: '/dhx:schedule act cross-repo/x' };
  const ra = runBanner([actItem], undefined, undefined, { view: viewFor([actItem], { 'd10-act': act }) });
  check('(13) act/outstanding renders "› /dhx:schedule act <handle> · /dhx:watch snooze <id> 8h"',
    ra.stdout.includes('\n      › /dhx:schedule act cross-repo/x · /dhx:watch snooze d10-act 8h'), `out=${j(ra.stdout)}`);
  // Stale: the last-known action plus " (stale)" in the JSON text (contract); the › line moves the
  // marker into its own ` · ` segment so a parser cutting at the first ` · ` reads the bare command.
  const stale = viewFor(D10.items.slice(0, 1), {}, { stale_after: ISO(Date.now() - 60e3) });
  const rs = runBanner(D10.items.slice(0, 1), undefined, undefined, { view: stale });
  const rsj = runBanner(D10.items.slice(0, 1), undefined, undefined, { view: stale, args: ['--json'] });
  let sdoc = null; try { sdoc = JSON.parse(rsj.stdout); } catch (_) { /* below */ }
  check('(13) stale view: › line is "<command> · (stale) · /dhx:watch snooze <id> 8h"',
    rs.stdout.includes(`\n      › /dhx:upstream pr ${D10.items[0].url} · (stale) · /dhx:watch snooze d10-unheld 8h`), `out=${j(rs.stdout)}`);
  check('(13) stale view: JSON text carries " (stale)", the command is kept, view.status stale',
    sdoc && sdoc.view.status === 'stale' && sdoc.rows[0].action.text.endsWith(' (stale)')
      && sdoc.rows[0].action.command === `/dhx:upstream pr ${D10.items[0].url}`, `json=${j(sdoc)}`);
  if (fs.existsSync(SV_LIB)) {
    const SV = require(SV_LIB);
    const mk = (a, row) => SV.formatAction(a, row).text;
    const same = SV.VIEW_FALLBACK.missing === FALLBACK
      && mk({ kind: 'upstream_pr' }, { url: 'https://github.com/o/r/issues/1' }) === '/dhx:upstream pr https://github.com/o/r/issues/1'
      && mk({ kind: 'held', state: 'waiting', condition: 'pr_merged on o/r#5285', handles: ['cross-repo/fix-5441'] }) === D10.actions['d10-waiting'].text
      && mk({ kind: 'held', state: 'snoozed', condition: '2026-11-01 15:00Z', handles: ['cross-repo/a', 'cross-repo/b'] }) === D10.actions['d10-snoozed'].text
      && mk({ kind: 'held', state: 'unavailable', handles: ['cross-repo/c'] }) === D10.actions['d10-unavail'].text
      && mk({ kind: 'act', state: 'outstanding', act_handle: 'cross-repo/x', handles: ['cross-repo/x'] }) === act.text
      && SV.VIEW_FALLBACK.staleSuffix === ' (stale)';
    check('(13) the copied strings equal cross-repo signals-view.cjs formatAction / VIEW_FALLBACK', same);
  } else {
    console.log(`NOTE (13) ${SV_LIB} absent: the copied-string cross-check did not run (not counted)`);
  }
  // DHX_PROBE_KEEP_DIR seam for 45.1-14 Task 3's D-56 gate: the six-form fixture's text and --json
  // output, read there through the DEPLOYED band parser. Unset, nothing is written outside the temp dir.
  const keep = process.env.DHX_PROBE_KEEP_DIR;
  if (keep) {
    fs.mkdirSync(keep, { recursive: true });
    fs.writeFileSync(path.join(keep, 'd10.txt'), t.stdout);
    fs.writeFileSync(path.join(keep, 'd10.json'), jr.stdout);
    fs.writeFileSync(path.join(keep, 'd10-stale.txt'), rs.stdout);
    fs.writeFileSync(path.join(keep, 'd10-stale.json'), rsj.stdout);
    console.log(`NOTE (13) DHX_PROBE_KEEP_DIR: wrote d10.txt, d10.json, d10-stale.txt, d10-stale.json to ${keep}`);
  }
}

// ── (14) NO VIEW → THE FALLBACK, NEVER A PR COMMAND (OUT-02) ──
{
  const items = [prItem({ id: 'nv-1', pr_eligible: true, action_state: 'awaiting_them' }),
                 prItem({ id: 'nv-2', pr_eligible: true, action_state: 'awaiting_them' })];
  const fresh = runBanner(items);
  const none = runBanner(items, undefined, undefined, { view: null });
  const nonej = runBanner(items, undefined, undefined, { view: null, args: ['--json'] });
  check('(14) positive control: a fresh view renders /dhx:upstream pr on the unheld rows',
    (readyHalf(fresh.stdout).match(/\/dhx:upstream pr/g) || []).length === 2, `out=${j(fresh.stdout)}`);
  check('(14) missing view: 0 /dhx:upstream pr in the ready block, both rows still listed as the fallback',
    none.status === 0 && (readyHalf(none.stdout).match(/\/dhx:upstream pr/g) || []).length === 0
      && none.stdout.includes('Ready for your PR (2)')
      && (none.stdout.match(new RegExp(`› ${FALLBACK} · /dhx:watch snooze nv-[12] 8h`, 'g')) || []).length === 2,
    `out=${j(none.stdout)}`);
  check('(14) missing view: --json view.status missing, every action command null',
    (() => { try { const d = JSON.parse(nonej.stdout); return d.view.status === 'missing' && d.rows.every((r) => r.action.command === null); } catch (_) { return false; } })(),
    `out=${j(nonej.stdout)}`);
}

// ── (15) D-55 VIEW FAULTS — one fixture per class, each beside the healthy control ──
// Each must exit 0, render the affected ready rows as the fallback with no /dhx:upstream pr, and keep
// every other block intact (the Action required row and the drift line below are the witnesses).
// A slurp-file read of the malformed case exits 2 with no banner at all — the RED this guards.
{
  const ready = prItem({ id: 'vf-ready', pr_eligible: true, action_state: 'awaiting_them' });
  const other = prItem({ id: 'vf-other', pr_eligible: true, action_state: 'awaiting_them' });
  const ask = item({ id: 'vf-ask', url: 'https://github.com/o/r/issues/901', subject_key: null });
  const drift = item({ id: 'vf-drift', url: 'https://github.com/o/r/issues/902', action_state: 'awaiting_them', last_seen_state: 'closed' });
  const items = [ready, other, ask, drift];
  const healthy = runBanner(items);
  check('(15) healthy control: both ready rows carry /dhx:upstream pr, the ask and drift lines render',
    (readyHalf(healthy.stdout).match(/› \/dhx:upstream pr /g) || []).length === 2
      && healthy.stdout.includes('Action required (1)') && healthy.stdout.includes('1 item(s) closed upstream'),
    `out=${j(healthy.stdout)}`);
  const good = viewFor(items);
  const teleport = viewFor(items, { 'vf-ready': Object.assign(upstreamPr(ready), { kind: 'teleport' }) });
  const badState = viewFor(items, { 'vf-ready': Object.assign(upstreamPr(ready), { state: 'sideways' }) });
  const rowStr = viewFor(items); rowStr.by_subject[ready.subject_key] = 'not an object';
  const none = viewFor(items, { 'vf-ready': { kind: 'none', state: null, condition: null, handles: [], act_handle: null, command: null, reason: null, caveat: null, text: '' } });
  const classes = [
    { name: 'malformed view ("{")', view: '{', rows: 2, status: 'unparseable' },
    { name: 'wrong-type view ([])', view: '[]', rows: 2, status: 'invalid' },
    { name: 'wrong major (dhx-signals-view/2)', view: Object.assign({}, good, { schema: 'dhx-signals-view/2' }), rows: 2, status: 'invalid' },
    { name: 'unknown action kind (teleport)', view: teleport, rows: 1, status: 'ok', vs: 'row-unknown-enum' },
    { name: 'unknown action state (sideways)', view: badState, rows: 1, status: 'ok', vs: 'row-unknown-enum' },
    { name: 'by_subject not an object', view: Object.assign({}, good, { by_subject: 'x' }), rows: 2, status: 'invalid' },
    { name: 'row not an object', view: rowStr, rows: 1, status: 'ok', vs: 'row-invalid' },
    { name: 'header malformed (no run_id)', view: Object.assign({}, good, { run_id: 7 }), rows: 2, status: 'invalid' },
    { name: 'degraded view', view: Object.assign({}, good, { degraded: true }), rows: 2, status: 'degraded' },
    { name: 'none on a ready row', view: none, rows: 1, status: 'ok', vs: 'row-none' },
  ];
  for (const c of classes) {
    const r = runBanner(items, undefined, undefined, { view: c.view });
    const rj = runBanner(items, undefined, undefined, { view: c.view, args: ['--json'] });
    let d = null; try { d = JSON.parse(rj.stdout); } catch (_) { /* below */ }
    const fb = (r.stdout.match(new RegExp(`› ${FALLBACK} · /dhx:watch snooze vf-(ready|other) 8h`, 'g')) || []).length;
    const prCmds = (readyHalf(r.stdout).match(/› \/dhx:upstream pr /g) || []).length;
    check(`(15) D-55 ${c.name}: exit 0, ${c.rows} row(s) fall back, ${2 - c.rows} keep the PR command, other blocks intact`,
      r.status === 0 && fb === c.rows && prCmds === 2 - c.rows && r.stdout.includes('Ready for your PR (2)')
        && r.stdout.includes('Action required (1)') && r.stdout.includes('1 item(s) closed upstream'),
      `fb=${fb} pr=${prCmds} out=${j(r.stdout)}`);
    const vr = d && d.rows.find((x) => x.id === 'vf-ready');
    check(`(15) D-55 ${c.name}: --json view.status ${c.status}, the row's view_status ${c.vs || c.status}`,
      rj.status === 0 && d && d.view.status === c.status && vr && vr.action.command === null && vr.action.view_status === (c.vs || c.status),
      `json=${j(d && { view: d.view, row: vr })}`);
  }
  // An unreadable view (exists, cannot be read) is unparseable, not missing — and still never a crash.
  const ur = runBanner(items, undefined, undefined, { prepare: (dir) => fs.chmodSync(path.join(dir, 'signals-view.json'), 0) });
  const urj = runBanner(items, undefined, undefined, { args: ['--json'], prepare: (dir) => fs.chmodSync(path.join(dir, 'signals-view.json'), 0) });
  const uro = (() => { try { return JSON.parse(urj.stdout).view.status; } catch (_) { return null; } })();
  if (process.getuid && process.getuid() === 0) {
    console.log('NOTE (15) running as root: an unreadable-file fixture cannot be built (not counted)');
  } else {
    check('(15) unreadable view: exit 0, both rows fall back, view.status unparseable',
      ur.status === 0 && (readyHalf(ur.stdout).match(/\/dhx:upstream pr/g) || []).length === 0 && uro === 'unparseable',
      `status=${uro} out=${j(ur.stdout)}`);
  }
  // Heartbeat (contract Reader rule 7): a view the last announcer run did not publish falls back.
  const hbOk = { run_id: good.run_id, view: { status: 'ok', run_id: good.run_id } };
  const hbs = [
    { name: 'heartbeat matches (control)', hb: hbOk, rows: 0, vs: 'ok' },
    { name: 'heartbeat write-failed', hb: { run_id: good.run_id, view: { status: 'write-failed' } }, rows: 2, vs: 'write-failed' },
    { name: 'heartbeat names a later run (drift)', hb: { run_id: 'run-probe-2', view: { status: 'ok', run_id: 'run-probe-2' } }, rows: 2, vs: 'drift' },
    { name: 'heartbeat unreadable JSON proves nothing', hb: '{', rows: 0, vs: 'ok' },
  ];
  for (const c of hbs) {
    const r = runBanner(items, undefined, undefined, { heartbeat: c.hb });
    const rj = runBanner(items, undefined, undefined, { heartbeat: c.hb, args: ['--json'] });
    let d = null; try { d = JSON.parse(rj.stdout); } catch (_) { /* below */ }
    const fb = (r.stdout.match(new RegExp(`› ${FALLBACK} · `, 'g')) || []).length;
    check(`(15) ${c.name}: ${c.rows} ready row(s) fall back, view.status ${c.vs}`,
      r.status === 0 && fb === c.rows && d && d.view.status === c.vs, `fb=${fb} json=${j(d && d.view)}`);
  }
  // A ready row with no stamped subject_key cannot be looked up: the fallback, never a jq crash.
  const unstamped = prItem({ id: 'vf-nokey', pr_eligible: true, action_state: 'awaiting_them', subject_key: null });
  const rk = runBanner([unstamped, other], undefined, undefined, { view: viewFor([other]), args: ['--json'] });
  const kd = (() => { try { return JSON.parse(rk.stdout); } catch (_) { return null; } })();
  check('(15) unstamped ready row: fallback with view_status no-subject-key; the stamped row is unaffected',
    kd && kd.rows.find((x) => x.id === 'vf-nokey').action.view_status === 'no-subject-key'
      && kd.rows.find((x) => x.id === 'vf-other').action.kind === 'upstream_pr', `json=${j(kd)}`);
}

// ── (16) A HELD ROW'S INBOUND ASK STILL SURFACES (D-10, brief 1 AC3; operator ruling F1) ──
// Holding suppresses only the PR invitation, never the reply signal: a held or hold-unknown ready row
// awaiting our reply renders in BOTH blocks; an unheld one keeps the old partition (PR block only).
{
  const h = prItem({ id: 'ib-held', pr_eligible: true, action_state: 'awaiting_us' });
  const u = prItem({ id: 'ib-unheld', pr_eligible: true, action_state: 'awaiting_us' });
  const k = prItem({ id: 'ib-unknown', pr_eligible: true, action_state: 'awaiting_us' });
  const view = viewFor([h, u], { 'ib-held': held('waiting', 'pr_merged on o/r#1', ['cross-repo/h']) });
  const r = runBanner([h, u, k], undefined, undefined, { view });
  const [actionHalf, prHalf] = r.stdout.split(PR_SECTION);
  check('(16) held + awaiting_us: in Action required with ack/snooze AND in Ready with its held form',
    actionHalf.includes('› /dhx:watch ack ib-held · snooze ib-held 8h')
      && (prHalf || '').includes('› waiting on pr_merged on o/r#1 → cross-repo/h · /dhx:watch snooze ib-held 8h'), `out=${j(r.stdout)}`);
  check('(16) hold-unknown + awaiting_us: in both blocks too (unknown may be held)',
    actionHalf.includes('ack ib-unknown') && (prHalf || '').includes(`› ${FALLBACK} · /dhx:watch snooze ib-unknown 8h`), `out=${j(r.stdout)}`);
  check('(16) unheld + awaiting_us: Ready only (its ask IS the PR), never Action required',
    !actionHalf.includes('ib-unheld') && (prHalf || '').includes('› /dhx:upstream pr https://github.com/o/r/issues/ib-unheld'), `out=${j(r.stdout)}`);
  check('(16) counts: Action required (2), Ready for your PR (3)',
    r.stdout.includes('Action required (2)') && r.stdout.includes('Ready for your PR (3)'), `out=${j(r.stdout)}`);
  // Stamped membership (D-14): a stamp holding a verdict wins, null included; an off-domain stamp is absent.
  const st = [
    prItem({ id: 'st-false', pr_eligible: true, pr_ready: false }),
    prItem({ id: 'st-null', pr_eligible: true, pr_ready: null }),
    prItem({ id: 'st-true', pr_eligible: false, pr_ready: true }),
    prItem({ id: 'st-yes', pr_eligible: true, pr_ready: 'yes' }),
  ];
  const rs = runBanner(st, undefined, undefined, { view: viewFor(st, { 'st-true': upstreamPr(st[2]), 'st-yes': upstreamPr(st[3]) }) });
  const [ah, ph] = rs.stdout.split(PR_SECTION);
  check('(16) D-14: stamped false and null are not ready (Action required); stamped true and an off-domain stamp over pr_eligible are',
    ah.includes('ack st-false') && ah.includes('ack st-null') && (ph || '').includes('snooze st-true 8h')
      && (ph || '').includes('snooze st-yes 8h') && !(ph || '').includes('st-false') && !(ph || '').includes('st-null'),
    `out=${j(rs.stdout)}`);
}

// ── (17) D-19 POSITIVE CONTROL — an auth failure is the health line, never a delta line ──
{
  const hc = { schema_version: 1, computed_at: new Date().toISOString(), timer_stale: false, polls_degraded: true, failing_items: [] };
  const r = runBanner([item({ id: 'pd-1' })], undefined, undefined, { health: hc });
  check('(17) polls_degraded renders "[!] watch polls degraded · …" ahead of the inbox',
    r.stdout.startsWith('[!] watch polls degraded · last run accomplished nothing (auth failure / rate-limit halt / no items processed).\n⚠ Action required (1):'),
    `out=${j(r.stdout)}`);
  const r0 = runBanner([item({ id: 'pd-1' })], undefined, undefined, { health: Object.assign({}, hc, { polls_degraded: false }) });
  check('(17) control: polls_degraded false → no such line', !r0.stdout.includes('polls degraded'), `out=${j(r0.stdout)}`);
}

// ── (18) D-47 — a non-empty audit_pending is one health line ──
{
  const wl = (extra) => j(Object.assign({ schema_version: 1, items: [item({ id: 'ap-1' })] }, extra));
  const r = runBanner(undefined, wl({ audit_pending: [{ a: 1 }, { b: 2 }] }));
  const rj = runBanner(undefined, wl({ audit_pending: [{ a: 1 }, { b: 2 }] }), undefined, { args: ['--json'] });
  check('(18) audit_pending [2 records] → "[!] watch audit pending · 2 record(s) — …" and health.audit_pending 2',
    r.stdout.includes('[!] watch audit pending · 2 record(s) — the next /dhx:watch ack, snooze or remove exports them\n')
      && (() => { try { return JSON.parse(rj.stdout).health.audit_pending === 2; } catch (_) { return false; } })(),
    `out=${j(r.stdout)} json=${j(rj.stdout)}`);
  const r0 = runBanner(undefined, wl({}));
  const re = runBanner(undefined, wl({ audit_pending: [] }));
  check('(18) control: absent or empty audit_pending → no line', !r0.stdout.includes('audit pending') && !re.stdout.includes('audit pending'),
    `absent=${j(r0.stdout)} empty=${j(re.stdout)}`);
}

// ── (19) NEITHER MODE TOUCHES WATCH HISTORY (D-06; design note F1, 2026-11-21): no file written, no CLI run ──
{
  // A stub history CLI that answers a real cursor and leaves a marker, so a mode that still read history
  // would have something to persist and would leave the marker.
  const stub = `require('fs').writeFileSync(__dirname + '/stub.ran', '1'); process.stdout.write(JSON.stringify({schema:'dhx-watch-history/1',status:'ok',rows:[],next_cursor:{offset:42},notice:null}) + '\\n');\n`;
  const snap = (dir) => fs.readdirSync(dir).sort().map((n) => { const st = fs.statSync(path.join(dir, n));
    return `${n}:${st.size}:${st.mtimeMs}:${st.mode}`; }).join('|');
  const env = { CLAUDE_CODE_SESSION_ATTENDED: '1', QW_CELL: '' };
  let before = '', after = '', ctl = null;
  // Build the fixture dir (kept), then run --json and text against it with the stub wired in.
  const kj = runBanner([item({ id: 'pj-1' })], undefined, env, { args: ['--json'], keep: true, files: { 'stub-cli.cjs': stub, 'pointer.txt': '12' },
    prepare: (dir) => { before = snap(dir); } });
  const kdir = kj.dir;
  try {
    const res = spawnSync('bash', [BANNER, '--json'], { input: '', encoding: 'utf8', timeout: _T5000,
      env: { ...process.env, ...env, DHX_WATCH_DIR: kdir, DHX_WATCH_HEALTH_CACHE: path.join(kdir, 'none'), DHX_WATCH_HISTORY_CLI: path.join(kdir, 'stub-cli.cjs') } });
    after = snap(kdir);
    check('(19) --json with a live history CLI and a pointer.txt: no file in the watch dir changes',
      res.status === 0 && before === after && !fs.existsSync(path.join(kdir, 'history-cursor.json')), `before=${before} after=${after}`);
    ctl = spawnSync('bash', [BANNER], { input: '', encoding: 'utf8', timeout: _T5000,
      env: { ...process.env, ...env, DHX_WATCH_DIR: kdir, DHX_WATCH_HEALTH_CACHE: path.join(kdir, 'none'), DHX_WATCH_HISTORY_CLI: path.join(kdir, 'stub-cli.cjs') } });
    check('(19) text mode in the same dir writes nothing either and never runs the history CLI',
      ctl.status === 0 && snap(kdir) === before && !fs.existsSync(path.join(kdir, 'stub.ran')), `before=${before} after=${snap(kdir)}`);
    const direct = spawnSync(process.execPath, [path.join(kdir, 'stub-cli.cjs')], { encoding: 'utf8', timeout: _T5000 });
    check('(19) control: the stub, run directly, leaves its marker (the absence above is the banner\'s)',
      direct.status === 0 && fs.existsSync(path.join(kdir, 'stub.ran')), `status=${direct.status}`);
  } finally {
    fs.rmSync(kdir, { recursive: true, force: true });
  }
  // No stdin read: stdin held open by a writer that never closes must not block --json. (The writer's
  // stderr goes to /dev/null, or it would hold spawnSync's pipe open and time the writer, not the banner;
  // the writer is killed by pid afterwards so no process outlives the check.)
  // AC-2: the bound scales by load, and the writer's life and the backstop scale with it, so a banner that
  // does read stdin (blocking until the writer exits at _S4 s) still lands past the bound at any factor.
  const _B2000 = scaled(2000), _S4 = scaled(4), _T8000 = scaled(8000);
  const t0 = Date.now();
  const sr = spawnSync('bash', ['-c', `exec 3< <(exec sleep ${_S4} 2>/dev/null); w=$!; bash "$0" --json <&3; rc=$?; kill "$w" 2>/dev/null; exit "$rc"`, BANNER], { encoding: 'utf8', timeout: _T8000,
    env: { ...process.env, DHX_WATCH_DIR: os.tmpdir() + '/dhx-probe-nonexistent-watch', DHX_WATCH_HEALTH_CACHE: '/nonexistent' } });
  check(`(19) --json never reads stdin: an open, silent stdin does not block it (< ${_B2000} ms)`,
    sr.status === 0 && Date.now() - t0 < _B2000, `ms=${Date.now() - t0} bound=${_B2000} status=${sr.status}`);
}

// ── (20) NO HISTORY LINE OF ANY KIND (design note F1, 2026-11-21) ──
{
  const r = runBanner([item({ id: 'hu-1' })]);
  check('(20) no history CLI configured: no "history unavailable" line, banner exit 0',
    r.status === 0 && !r.stdout.includes('history') && r.stdout.startsWith('⚠ Action required (1):'), `out=${j(r.stdout)}`);
}

// ── (21) THE BOARD KEY (2026-11-24): the published board snapshot's revise set and activity rows ──
// `--json` carries `board: {status, generated_at, revise[], activity[]}` derived from the cross-repo
// board snapshot (status-board.json). Revise = our own PRs at ranks 0-2; activity = rank-3 ball-ours rows
// with an actionable event, ours or watched, not already an action row or a revise row; both drop rows
// the watchlist has snoozed or closed (joined on the board's watch_id). Text mode never renders it.
{
  const NOW = Date.now();
  const snap = (rows, over) => j(Object.assign({ schema_version: 1, scope: 'mine', generated_at: ISO(NOW - 60000), rows,
    bounds: { authored_truncated: false }, snapshot: { schema: 'dhx-watch-board-snapshot/1', published_at: ISO(NOW - 30000), stale_after_s: 7200 } }, over || {}));
  const prRow = (n, rank, over) => Object.assign({ kind: 'pr', url: `https://github.com/o/r/pull/${n}`, ref: `⇅ o/r#${n}`, title: `pr ${n}`,
    authored: true, court: rank === 1 ? 'ball_ours' : 'ball_theirs', urgency_rank: rank, verdict: `v${rank}`, next_action: `n${rank}`,
    actionable_event: null, watch_id: `o-r-${n}` }, over || {});
  const isRow = (n, over) => Object.assign({ kind: 'issue', url: `https://github.com/o/r/issues/${n}`, ref: `⇅ o/r#${n}`, title: `issue ${n}`,
    authored: true, court: 'ball_ours', urgency_rank: 3, verdict: 'comment · ball ours', next_action: 'read the comment',
    actionable_event: 'new_comment', watch_id: `o-r-${n}` }, over || {});
  const quietItem = (id, over) => item(Object.assign({ id, url: `https://github.com/o/r/issues/${id}`, action_state: 'none' }, over || {}));
  const bj = (items, board, opts) => {
    const r = runBanner(items, undefined, {}, Object.assign({ args: ['--json'], files: board === null ? {} : { 'status-board.json': board } }, opts || {}));
    let d = null; try { d = JSON.parse(r.stdout); } catch (_) { d = null; }
    return { r, d, b: d && d.board };
  };
  const urls = (xs) => (xs || []).map((x) => x.url.split('/').pop());

  const rows = [prRow(1, 0), prRow(2, 1), prRow(3, 2), prRow(4, 4), prRow(5, 1, { authored: false, watch_id: null }),
    prRow(6, 2, { watch_id: 'snoozed-6' }), isRow(10), isRow(11, { actionable_event: null }), isRow(12, { authored: false, watch_id: null }),
    isRow(13, { authored: false, watch_id: 'o-r-13' }), isRow(14, { watch_id: 'act-14' }), isRow(15, { watch_id: 'closed-15' }),
    { kind: 'error', urgency_rank: -1, ref: 'x' }];
  const items = [quietItem('o-r-13'), quietItem('snoozed-6', { snooze_until: 'perma' }), quietItem('closed-15', { status: 'closed' }),
    item({ id: 'act-14', url: 'https://github.com/o/r/issues/14' })];
  const H = bj(items, snap(rows));
  check('(21a) ok board: status ok, generated_at in seconds, revise = own PRs ranked 0-2 less the snoozed one, in board order',
    !!H.b && H.b.status === 'ok' && /Z$/.test(H.b.generated_at) && j(urls(H.b.revise)) === j(['1', '2', '3']), `board=${j(H.b)}`);
  check('(21b) a revise row carries url, ref, title, watch_id, rank, verdict, next_action',
    !!H.b && j(Object.keys(H.b.revise[0])) === j(['url', 'ref', 'title', 'watch_id', 'rank', 'verdict', 'next_action']) && H.b.revise[1].rank === 1, `rv0=${j(H.b && H.b.revise[0])}`);
  check('(21c) [DISCRIMINATING] activity = rank-3 ball-ours rows with an event, ours or watched; not the event-less, unwatched foreign, action-row or closed ones',
    !!H.b && j(urls(H.b.activity)) === j(['10', '13']) && H.b.activity[0].event === 'new_comment', `activity=${j(H.b && H.b.activity)}`);
  check('(21d) the rows block is untouched by the board: one action row (act-14), no board row in it',
    !!H.d && j(H.d.rows.map((r) => r.id)) === j(['act-14']), `rows=${j(H.d && H.d.rows)}`);
  const T = runBanner(items, undefined, {}, { files: { 'status-board.json': snap(rows) } });
  const T0 = runBanner(items, undefined, {}, {});
  check('(21e) text mode is byte-identical with and without a board snapshot', T.status === 0 && T.stdout === T0.stdout && T.stdout.length > 0, `with=${j(T.stdout)} without=${j(T0.stdout)}`);

  const states = [
    ['missing', null, 'missing'],
    ['unparseable', '{not json', 'unparseable'],
    ['wrong schema', snap(rows, { snapshot: { schema: 'dhx-watch-board-snapshot/2' } }), 'invalid'],
    ['no rows array', snap(rows, { rows: null }), 'invalid'],
    ['no generated_at', snap(rows, { generated_at: 'never' }), 'invalid'],
    ['older than stale_after_s', snap(rows, { generated_at: ISO(NOW - 3 * 3600 * 1000) }), 'stale'],
    ['partial fetch', snap(rows, { partial: true }), 'partial'],
    ['truncated authored search', snap(rows, { bounds: { authored_truncated: true } }), 'partial'],
  ];
  for (const [name, board, want] of states) {
    const S = bj(items, board);
    const keepsRows = want === 'stale' || want === 'partial';
    check(`(21f) ${name} → board.status ${want}; ${keepsRows ? 'rows kept for a stale marker' : 'no rows'}; the action rows unchanged`,
      S.r.status === 0 && !!S.b && S.b.status === want && (keepsRows ? S.b.revise.length === 3 : (S.b.revise.length === 0 && S.b.activity.length === 0 && S.b.generated_at === null))
        && j(S.d.rows.map((r) => r.id)) === j(['act-14']), `board=${j(S.b)} rc=${S.r.status}`);
  }
  const W = runBanner([], '{not json', {}, { args: ['--json'], files: { 'status-board.json': snap(rows) } });
  let wd = null; try { wd = JSON.parse(W.stdout); } catch (_) { wd = null; }
  check('(21h) an unreadable watchlist → board.status unjoined and no rows: a snoozed row could not be dropped',
    W.status === 0 && !!wd && wd.board.status === 'unjoined' && wd.board.revise.length === 0 && wd.board.activity.length === 0, `board=${j(wd && wd.board)}`);
  // A row whose own fields are junk is dropped, never a thrown derivation: the rest of the board stands.
  const J = bj(items, snap([prRow(1, 0), prRow(2, 1, { url: 7 }), 'junk', null, isRow(10, { urgency_rank: '3' })]));
  check('(21g) junk board rows are skipped one by one; the well-formed one stands', !!J.b && J.b.status === 'ok' && j(urls(J.b.revise)) === j(['1']) && J.b.activity.length === 0, `board=${j(J.b)}`);
}

console.log('');
console.log(`${pass} passed, ${fail} failed`);
process.exit(fail);
