// Probe: agy/statusline.js & scripts/lib/statusline-primitives.js contracts.
//
// Exercises:
//   1. Model compaction (Gemini, Claude delegated to dhx-statusline.js, GPT, unknown passthrough)
//   2. Reasoning effort extraction (stdin model.effort + parenthetical/id fallbacks + unknown)
//   3. Account, mode, sandbox, and task badges
//   4. Context bar (current_usage, soft DHX_AGY_COMPACT_WINDOW cap, used_percentage fallback, ramp)
//   5. Cache hit % + unexpected cold drop detection (same-model drop vs model switch)
//   6. Quota pace rendering (active-family filter, 5h-before-7d sort, pace floors, disabled/expired, live palette file)
//   7. Frozen first user prompt (USER_EXPLICIT, single /clear skip, ANSI strip, conversation_title fallback)
//   8. AGY session drift detection (version + hooks.json, DHX_SKIP_DRIFT, path traversal guard)
//   9. End-to-end render + CLI subprocess smoke (GSD STATE/ROADMAP + R·T·B shared from dhx-statusline.js,
//      narrow terminal_width prompt drop, DHX_STATUSLINE_SINGLELINE=1, malformed JSON exits 0)
//
// How to run:
//   node tests/probes/probe-agy-statusline.js
//
// SAFE_FOR_LIVE: yes   (all fixtures, drift snapshots, transcripts, and error logs live inside a single
//                       mkdtempSync dir cleaned on exit; DHX_CCBURN_PALETTE_FILE / DHX_AGY_CACHE_DIR /
//                       DHX_AGY_ERROR_LOG isolate every read/write from live $HOME)

'use strict';

const { spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const REPO = path.resolve(__dirname, '..', '..');
const AGY_SCRIPT = path.join(REPO, 'agy', 'statusline.js');
const agy = require(AGY_SCRIPT);
const prim = require(path.join(REPO, 'scripts', 'lib', 'statusline-primitives.js'));
const { renderEffort } = require(path.join(REPO, 'dhx', 'dhx-statusline.js'));

const TMP = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-agy-statusline-'));
process.on('exit', () => {
  try { fs.rmSync(TMP, { recursive: true, force: true }); } catch { /* ignore */ }
});

const stripAnsi = (s) => String(s).replace(/\x1b\[[0-9;]*m/g, '');

let pass = 0;
let fail = 0;

function ok(label, got, want) {
  if (got === want) {
    console.log(`OK   ${label}`);
    pass++;
  } else {
    console.log(`FAIL ${label}\n  got:  ${JSON.stringify(got)}\n  want: ${JSON.stringify(want)}`);
    fail++;
  }
}

function okIncludes(label, got, needle) {
  if (typeof got === 'string' && got.includes(needle)) {
    console.log(`OK   ${label}`);
    pass++;
  } else {
    console.log(`FAIL ${label}\n  got:    ${JSON.stringify(got)}\n  wanted: substring ${JSON.stringify(needle)}`);
    fail++;
  }
}

function okNotIncludes(label, got, needle) {
  if (typeof got === 'string' && !got.includes(needle)) {
    console.log(`OK   ${label}`);
    pass++;
  } else {
    console.log(`FAIL ${label}\n  got:        ${JSON.stringify(got)}\n  forbidden:  ${JSON.stringify(needle)}`);
    fail++;
  }
}

const BASE_ENV = {
  DHX_CCBURN_PALETTE_FILE: path.join(TMP, 'no-palette'),
  DHX_CCBURN_PALETTE: 'default',
  DHX_AGY_CACHE_DIR: path.join(TMP, 'cache'),
  DHX_AGY_ERROR_LOG: path.join(TMP, 'errors.jsonl'),
  DHX_AGY_HOST_TICKS: '12345',
};

// --- § 1 Model compaction ---------------------------------------------------

ok('model: Gemini 4 Neon (XHigh) 1M',
  agy.compactAgyModel({ id: 'Gemini 4 Neon (XHigh)', display_name: 'Gemini 4 Neon (XHigh)' }, 1048576),
  'g4n+');
ok('model: Gemini 4 Argon (Medium) 1M',
  agy.compactAgyModel({ display_name: 'Gemini 4 Argon (Medium)' }, 1048576),
  'g4a+');
ok('model: Gemini 3.7 Flash (High) 1M',
  agy.compactAgyModel({ display_name: 'Gemini 3.7 Flash (High)' }, 1048576),
  'g3.7f+');
ok('model: Gemini 2.5 Flash Lite 200k',
  agy.compactAgyModel({ display_name: 'Gemini 2.5 Flash Lite' }, 200000),
  'g2.5fl');
ok('model: raw gemini-4-neon-xhigh 1M',
  agy.compactAgyModel({ id: 'gemini-4-neon-xhigh' }, 1048576),
  'g4n+');
ok('model: Claude Opus 4.7 delegated to dhx-statusline',
  agy.compactAgyModel({ display_name: 'Opus 4.7 (1M context)' }, 1000000),
  'o4.7+');
ok('model: Claude raw id delegated',
  agy.compactAgyModel({ id: 'claude-sonnet-4-6' }, 200000),
  's4.6');
ok('model: GPT-5.2 mini',
  agy.compactAgyModel({ display_name: 'GPT-5.2 mini' }, 200000),
  'gpt5.2m');
ok('model: unknown model passes through verbatim (effort stripped)',
  agy.compactAgyModel({ display_name: 'Orchestrator (High)' }, 200000),
  'Orchestrator');
ok('model: empty falls back to agy',
  agy.compactAgyModel({}, 0),
  'agy');

// --- § 2 Effort extraction + shared renderEffort ----------------------------

ok('effort: direct model.effort',
  agy.extractEffort({ display_name: 'Gemini 4 Neon', effort: 'XHigh' }),
  'xhigh');
ok('effort: parenthetical fallback',
  agy.extractEffort({ display_name: 'Gemini 4 Argon (Medium)' }),
  'medium');
ok('effort: id suffix fallback',
  agy.extractEffort({ id: 'gemini-4-neon-max' }),
  'max');
ok('effort: unknown stays visible via shared renderEffort',
  renderEffort(agy.extractEffort({ effort: 'ultra' })),
  '\x1b[2m?ultra\x1b[0m');
ok('effort: xhigh braille glyph via shared renderEffort',
  renderEffort(agy.extractEffort({ effort: 'xhigh' })),
  '\x1b[38;5;208m⣶\x1b[0m');

// --- § 3 Account / mode / sandbox / task badges -----------------------------

ok('account: unmapped is silent',
  agy.formatAccountBadge({ email: 'me@example.com', plan_tier: 'Pro' }, {}),
  '');
ok('account: exact email map',
  agy.formatAccountBadge({ email: 'me@example.com' }, { DHX_AGY_ACCOUNT_MAP: 'me@example.com=p,work@corp.com=w' }),
  '\x1b[2;33mp\x1b[0m');
ok('account: substring map',
  agy.formatAccountBadge({ email: 'dev@corp.com' }, { DHX_AGY_ACCOUNT_MAP: 'corp.com=w' }),
  '\x1b[2;33mw\x1b[0m');
ok('account: DHX_AGY_SHOW_TIER=1 fallback',
  agy.formatAccountBadge({ plan_tier: 'Ultra' }, { DHX_AGY_SHOW_TIER: '1' }),
  '\x1b[2;33multra\x1b[0m');
ok('mode: default/act hidden', agy.formatModeBadge('default') + agy.formatModeBadge('act'), '');
ok('mode: plan cyan', agy.formatModeBadge('plan'), '\x1b[36mplan\x1b[0m');
ok('mode: auto yellow', agy.formatModeBadge('auto'), '\x1b[33mauto\x1b[0m');
ok('mode: accept-edits dim edits', agy.formatModeBadge('accept-edits'), '\x1b[2medits\x1b[0m');
ok('sandbox: true → dim green sbx', agy.formatSandboxBadge({ enabled: true }), '\x1b[2;32msbx\x1b[0m');
ok('sandbox: false → empty', agy.formatSandboxBadge({ enabled: false }), '');
ok('tasks: 0 → empty', agy.formatTaskBadge(0), '');
ok('tasks: 2 → bold ⚙2', agy.formatTaskBadge(2), '\x1b[1m⚙2\x1b[0m');

// --- § 4 Context bar --------------------------------------------------------

ok('ctx: current_usage computes consistent % and Nk',
  stripAnsi(agy.agyContextMeter({
    context_window_size: 1_000_000,
    used_percentage: 99,
    current_usage: { input_tokens: 100_000, cache_read_input_tokens: 300_000, cache_creation_input_tokens: 0 },
  }, {})),
  '██░░░ 40% 400k');
ok('ctx: AGY_CLI_AUTO_COMPACT_OVERRIDE 0.5M shorthand scales bar',
  stripAnsi(agy.agyContextMeter({
    context_window_size: 1_000_000,
    current_usage: { input_tokens: 50_000, cache_read_input_tokens: 200_000, cache_creation_input_tokens: 0 },
  }, { AGY_CLI_AUTO_COMPACT_OVERRIDE: '0.5M' })),
  '███░░ 50% 250k');
ok('ctx: AGY_CLI_AUTO_COMPACT_OVERRIDE 80% percentage scales bar',
  stripAnsi(agy.agyContextMeter({
    context_window_size: 1_000_000,
    current_usage: { input_tokens: 100_000, cache_read_input_tokens: 300_000, cache_creation_input_tokens: 0 },
  }, { AGY_CLI_AUTO_COMPACT_OVERRIDE: '80%' })),
  '███░░ 50% 400k');
ok('ctx: AGY_CLI_AUTO_COMPACT_OVERRIDE capped at model windowSize',
  agy.parseCompactOverride('2M', 1_000_000),
  1_000_000);
ok('ctx: AGY_CLI_AUTO_COMPACT_OVERRIDE raw token count beats DHX_AGY_COMPACT_WINDOW',
  stripAnsi(agy.agyContextMeter({
    context_window_size: 1_000_000,
    current_usage: { input_tokens: 50_000, cache_read_input_tokens: 300_000, cache_creation_input_tokens: 0 },
  }, { AGY_CLI_AUTO_COMPACT_OVERRIDE: '700000', DHX_AGY_COMPACT_WINDOW: '256k' })),
  '███░░ 50% 350k');
ok('ctx: DHX_AGY_COMPACT_WINDOW scales 100% to soft ceiling (red+skull at >=80%)',
  agy.agyContextMeter({
    context_window_size: 1_000_000,
    current_usage: { input_tokens: 20_000, cache_read_input_tokens: 200_000, cache_creation_input_tokens: 0 },
  }, { DHX_AGY_COMPACT_WINDOW: '256k' }),
  '\x1b[5;31m💀 ████░ 85%\x1b[0m \x1b[2m220k\x1b[0m');
ok('ctx: used_percentage fallback when current_usage absent',
  stripAnsi(agy.agyContextMeter({ context_window_size: 1_000_000, used_percentage: 55.4 }, {})),
  '███░░ 55% 554k');

// --- § 5 Cache hit % + unexpected cold drop ---------------------------------

ok('cache: fresh turn <30k with 0 cache_read is silent',
  agy.getCacheSignal({ context_window: { current_usage: { input_tokens: 16_000, cache_read_input_tokens: 0 } } }),
  '');
ok('cache: high hit ratio renders green',
  agy.getCacheSignal({ context_window: { current_usage: { input_tokens: 9_000, cache_read_input_tokens: 141_000 } } }),
  '\x1b[32mc94%\x1b[0m');
ok('cache: mid hit ratio renders yellow',
  agy.getCacheSignal({ context_window: { current_usage: { input_tokens: 50_000, cache_read_input_tokens: 50_000 } } }),
  '\x1b[33mc50%\x1b[0m');

const txDrop = path.join(TMP, 'tx-drop.jsonl');
fs.writeFileSync(txDrop, [
  JSON.stringify({ type: 'PLANNER_RESPONSE', model: 'gemini-4-neon-xhigh', input_tokens: 10_000, cache_read_tokens: 120_000 }),
  JSON.stringify({ type: 'PLANNER_RESPONSE', model: 'gemini-4-neon-xhigh', input_tokens: 130_000, cache_read_tokens: 5_000 }),
].join('\n') + '\n');
ok('cache: same-model collapse fires red ✸cold',
  agy.getCacheSignal({
    transcript_path: txDrop,
    context_window: { current_usage: { input_tokens: 130_000, cache_read_input_tokens: 5_000 } },
  }),
  '\x1b[38;5;208mc4%\x1b[0m \x1b[31m✸cold\x1b[0m');

const txSwitch = path.join(TMP, 'tx-switch.jsonl');
fs.writeFileSync(txSwitch, [
  JSON.stringify({ type: 'PLANNER_RESPONSE', model: 'gemini-4-neon-xhigh', input_tokens: 10_000, cache_read_tokens: 120_000 }),
  JSON.stringify({ type: 'PLANNER_RESPONSE', model: 'claude-opus-4-7', input_tokens: 130_000, cache_read_tokens: 5_000 }),
].join('\n') + '\n');
ok('cache: model switch does NOT fire ✸cold',
  agy.getCacheSignal({
    transcript_path: txSwitch,
    context_window: { current_usage: { input_tokens: 130_000, cache_read_input_tokens: 5_000 } },
  }),
  '\x1b[38;5;208mc4%\x1b[0m');

// --- § 6 Quota pace rendering -----------------------------------------------

const NOW = 1780000000;
const CY = '\x1b[36m', RD = '\x1b[31m', DM = '\x1b[2m', RS = '\x1b[0m';

ok('quota: filters to active family & sorts 5h before weekly',
  agy.buildAgyQuota({
    model: { id: 'gemini-4-neon-xhigh' },
    quota: {
      'gemini-weekly': { remaining_fraction: 0.96, reset_in_seconds: 6 * 86400 },
      'gemini-5h': { remaining_fraction: 0.15, reset_in_seconds: 9000 },
      'claude-weekly': { remaining_fraction: 0.50, reset_in_seconds: 3 * 86400 },
    },
  }, NOW, BASE_ENV),
  `${RD}85%${RS} ${DM}(2h30m)${RS} ${DM}·${RS} ${CY}4%${RS} ${DM}(6d)${RS}`);

ok('quota: skips disabled and expired buckets',
  agy.buildAgyQuota({
    model: { id: 'gemini-4-neon-xhigh' },
    quota: {
      'gemini-5h': { remaining_fraction: 0.5, reset_in_seconds: 0 },
      'gemini-weekly': { remaining_fraction: 0.5, reset_in_seconds: 86400, disabled: true },
    },
  }, NOW, BASE_ENV),
  '');

const palFile = path.join(TMP, 'palette');
fs.writeFileSync(palFile, 'traffic\n');
ok('quota: honors live palette override file',
  agy.buildAgyQuota({
    model: { id: 'gemini-4-neon-xhigh' },
    quota: { 'gemini-weekly': { remaining_fraction: 0.97, reset_in_seconds: 5 * 86400 } },
  }, NOW, { ...BASE_ENV, DHX_CCBURN_PALETTE_FILE: palFile }),
  `\x1b[32m3%${RS} ${DM}(5d)${RS}`);

// --- § 7 First user prompt --------------------------------------------------

const txPrompt = path.join(TMP, 'tx-prompt.jsonl');
fs.writeFileSync(txPrompt, [
  JSON.stringify({ type: 'USER_INPUT', source: 'SYSTEM', content: 'ignored system prompt' }),
  JSON.stringify({ type: 'USER_INPUT', source: 'USER_EXPLICIT', content: '/clear' }),
  JSON.stringify({ type: 'USER_INPUT', source: 'USER_EXPLICIT', content: '\x1b[31mFix statusline\nport cleanly now' }),
  JSON.stringify({ type: 'USER_INPUT', source: 'USER_EXPLICIT', content: 'later prompt' }),
].join('\n') + '\n');

ok('prompt: skips non-explicit + single /clear, strips ANSI, truncates at 20',
  agy.formatFirstPrompt({ transcript_path: txPrompt, conversation_title: 'Fallback Title' }),
  `${DM}[31mFix statusline …${RS}`);

const txWrapped = path.join(TMP, 'tx-wrapped.jsonl');
fs.writeFileSync(txWrapped, JSON.stringify({
  type: 'USER_INPUT',
  source: 'USER_EXPLICIT',
  content: '<USER_REQUEST>\ntake a look at my statusline\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\ntime\n</ADDITIONAL_METADATA>',
}) + '\n');
ok('prompt: unwraps <USER_REQUEST> envelope from AGY transcript',
  agy.formatFirstPrompt({ transcript_path: txWrapped }),
  `${DM}take a look at my s…${RS}`);

const txDoubleClear = path.join(TMP, 'tx-double-clear.jsonl');
fs.writeFileSync(txDoubleClear, [
  JSON.stringify({ type: 'USER_INPUT', source: 'USER_EXPLICIT', content: '/clear' }),
  JSON.stringify({ type: 'USER_INPUT', source: 'USER_EXPLICIT', content: '/clear' }),
].join('\n') + '\n');
ok('prompt: two /clear entries keeps second',
  agy.readAgyFirstPromptText({ transcript_path: txDoubleClear }),
  '/clear');

ok('prompt: falls back to conversation_title when transcript absent',
  agy.formatFirstPrompt({ conversation_title: 'Explain the factorial function' }),
  `${DM}Explain the factori…${RS}`);

// --- § 8 Session drift detection --------------------------------------------

const driftProj = path.join(TMP, 'drift-proj');
fs.mkdirSync(path.join(driftProj, '.agents'), { recursive: true });
const driftHooks = path.join(driftProj, '.agents', 'hooks.json');
fs.writeFileSync(driftHooks, '{"a":{}}\n');
const driftPayload = {
  session_id: 'sess-drift-1',
  version: '1.5.24',
  workspace: { current_dir: driftProj, project_dir: driftProj },
};

ok('drift: first invocation baselines cleanly',
  agy.checkAgyDrift(driftPayload, BASE_ENV, NOW * 1000),
  '');
ok('drift: unchanged second invocation stays silent',
  agy.checkAgyDrift(driftPayload, BASE_ENV, (NOW + 120) * 1000),
  '');

// Mutate hooks.json and bump version
fs.writeFileSync(driftHooks, '{"a":{},"b":{}}\n');
const future = new Date((NOW + 10) * 1000);
fs.utimesSync(driftHooks, future, future);
okIncludes('drift: detects hooks+version drift with orange restart token',
  agy.checkAgyDrift({ ...driftPayload, version: '1.5.25' }, BASE_ENV, (NOW + 300) * 1000),
  '\x1b[38;5;208m⚠ restart hooks+version (');
ok('drift: DHX_SKIP_DRIFT=1 disables',
  agy.checkAgyDrift({ ...driftPayload, version: '1.5.25' }, { ...BASE_ENV, DHX_SKIP_DRIFT: '1' }, (NOW + 300) * 1000),
  '');
ok('drift: path-traversal session_id rejected silently',
  agy.checkAgyDrift({ ...driftPayload, session_id: '../evil' }, BASE_ENV, NOW * 1000),
  '');

// --- § 9 End-to-end render + shared GSD/R·T·B + CLI smoke -------------------

async function runAsyncTests() {
  const repoDir = path.join(TMP, 'sample-repo');
  fs.mkdirSync(path.join(repoDir, '.git'), { recursive: true });
  fs.mkdirSync(path.join(repoDir, 'reports'), { recursive: true });
  fs.mkdirSync(path.join(repoDir, '.planning', 'todos', 'pending'), { recursive: true });
  fs.mkdirSync(path.join(repoDir, '.planning', 'backlog'), { recursive: true });
  fs.writeFileSync(path.join(repoDir, 'reports', 'r1.md'), '# report\n');
  fs.writeFileSync(path.join(repoDir, '.planning', 'todos', 'pending', 't1.md'), '# todo\n');
  fs.writeFileSync(path.join(repoDir, '.planning', 'backlog', 'b1.md'), '# backlog\n');
  fs.writeFileSync(path.join(repoDir, '.planning', 'STATE.md'), [
    '---',
    'milestone: v1.4',
    'status: executing',
    '---',
    'Phase: 24.1 (Statusline Port)',
    '',
  ].join('\n'));
  fs.writeFileSync(path.join(repoDir, '.planning', 'ROADMAP.md'), [
    '| Phase | Milestone | Status |',
    '|-------|-----------|--------|',
    '| 1. Init | v1.4 | Complete |',
    '| 24.1 Statusline Port | v1.4 | Executing |',
    '',
  ].join('\n'));

  const fullData = {
    session_id: 'e2e-clean',
    version: '1.5.24',
    cwd: repoDir,
    workspace: { current_dir: repoDir, project_dir: repoDir },
    conversation_title: 'Port statusline to agy',
    model: { id: 'Gemini 4 Neon (XHigh)', display_name: 'Gemini 4 Neon (XHigh)', effort: 'xhigh' },
    cycle_mode: 'plan',
    sandbox: { enabled: true },
    task_count: 1,
    terminal_width: 140,
    context_window: {
      context_window_size: 1_048_576,
      current_usage: { input_tokens: 10_000, cache_read_input_tokens: 190_000, cache_creation_input_tokens: 0 },
    },
    quota: { 'gemini-weekly': { remaining_fraction: 0.94, reset_in_seconds: 6 * 86400 } },
    vcs: { type: 'git' },
  };

  const out = await agy.renderAgyStatusline(fullData, {
    env: BASE_ENV,
    nowMs: NOW * 1000,
    gitInfo: prim.formatBranchSegment('feat/agy-statusline'),
  });
  const lines = out.split('\n');
  ok('e2e: emits 2 lines on wide terminal', lines.length, 2);
  const plain1 = stripAnsi(lines[0]);
  const plain2 = stripAnsi(lines[1]);
  okIncludes('e2e L1: clean meta-glyph ∙', lines[0], '\x1b[2;38;5;70m∙\x1b[0m');
  okIncludes('e2e L1: compact model + effort', plain1, 'g4n+ ⣶');
  okIncludes('e2e L1: mode + sandbox + task badges', plain1, '│ plan │ sbx │ ⚙1 │ sample-repo');
  okIncludes('e2e L1: context bar + tokens', plain1, '█░░░░ 19% 200k');
  okIncludes('e2e L1: cache hit %', plain1, 'c95%');
  okIncludes('e2e L1: off-main magenta branch', lines[0], '\x1b[35mfeat/agy-statusline\x1b[0m');
  okIncludes('e2e L1: shared R·T·B repo signals', plain1, 'R1·T1·B1');
  okIncludes('e2e L2: quota pace', plain2, '6% (6d)');
  okIncludes('e2e L2: conversation title prompt', plain2, 'Port statusline to …');
  okIncludes('e2e L2: shared GSD state + ROADMAP progress', plain2, 'v1.4 (1/2) · exec · 24.1 Statusline Port');

  // Narrow terminal drops prompt on line 2
  const narrowOut = await agy.renderAgyStatusline({ ...fullData, terminal_width: 72 }, {
    env: BASE_ENV,
    nowMs: NOW * 1000,
    gitInfo: '',
  });
  okNotIncludes('e2e narrow: drops prompt when terminal_width < 80', stripAnsi(narrowOut), 'Port statusline');
  okIncludes('e2e narrow: keeps GSD state', stripAnsi(narrowOut), 'v1.4 (1/2)');

  // Single-line collapse
  const singleOut = await agy.renderAgyStatusline(fullData, {
    env: { ...BASE_ENV, DHX_STATUSLINE_SINGLELINE: '1' },
    nowMs: NOW * 1000,
    gitInfo: '',
  });
  ok('e2e single-line: no newline emitted', singleOut.includes('\n'), false);
  okIncludes('e2e single-line: keeps quota + GSD inline', stripAnsi(singleOut), '6% (6d)');

  // Drift turns meta-glyph yellow ⌃
  const driftedOut = await agy.renderAgyStatusline({ ...fullData, version: '1.5.25' }, {
    env: BASE_ENV,
    nowMs: (NOW + 60) * 1000,
    gitInfo: '',
  });
  okIncludes('e2e drift: meta-glyph turns bright yellow ⌃', driftedOut, '\x1b[38;5;220m⌃\x1b[0m');
  okIncludes('e2e drift: restart warning in front', stripAnsi(driftedOut), '⚠ restart version');

  // CLI subprocess smoke: valid payload & malformed JSON both exit 0
  const sub = spawnSync(process.execPath, [AGY_SCRIPT], {
    input: JSON.stringify(fullData),
    encoding: 'utf8',
    env: { ...process.env, ...BASE_ENV, DHX_SKIP_DRIFT: '1' },
    timeout: 5000,
  });
  ok('cli smoke: valid payload exits 0', sub.status, 0);
  okIncludes('cli smoke: valid payload renders non-empty output', stripAnsi(sub.stdout), 'g4n+ ⣶');

  const badSub = spawnSync(process.execPath, [AGY_SCRIPT], {
    input: '{not valid json',
    encoding: 'utf8',
    env: { ...process.env, ...BASE_ENV, DHX_SKIP_DRIFT: '1' },
    timeout: 5000,
  });
  ok('cli smoke: malformed stdin still exits 0 (fail-safe)', badSub.status, 0);
  okIncludes('cli smoke: malformed stdin renders fallback model agy', stripAnsi(badSub.stdout), 'agy');

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail === 0 ? 0 : 1);
}

runAsyncTests().catch((err) => {
  console.error('PROBE ERROR:', err);
  process.exit(1);
});
