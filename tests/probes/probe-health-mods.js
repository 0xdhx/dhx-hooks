#!/usr/bin/env node
// Probe: the mod inventory (2026-10-01) — scanner, producer and renderer.
//
//   A. scripts/lib/mods-scan.js against fixture config dirs: every place CC's plugin schema
//      admits `modules` (hooks/hooks.json, plugin.json `hooks` as path / inline / array, a
//      strict:false marketplace entry), the directory-marketplace root (installPath absent —
//      the measured superpowers@dhx-local shape), and the unknown arms: no resolvable root,
//      unparseable JSON, a dangling hooks path, a missing settings.json. A disabled plugin
//      carrying modules must be ignored. Every found case is a POSITIVE control for the clean
//      case: a resolver that reads nothing reports clean, which is the failure this guards.
//   B. dhx-health-check.sh writes `mods` into THIS lane's sidecar: found / ok, and
//      `unknown:scanner` when the lib is missing (never `ok`).
//   C. statusline-wrapper.js: modsToken() text and width, and an end-to-end spawn rendering
//      the token from a planted sidecar.
//   D. scripts/lib/mod-policy.js (2026-10-02): the managed mod policy's state from fixture
//      roots — in force (the POSITIVE control for silence), absent, moved aside, option false /
//      missing / non-boolean, unparseable base and drop-in, drop-ins overriding and enforcing in
//      CC's sort order, filtered drop-in names, the remote tier, the Windows root, a read error,
//      and the restart hint.
//   E. the producer's `mod_policy_windows` field, and modPolicyToken(): every state's text and
//      width, plus end-to-end spawns showing silence when in force and the token when not.
//   F. managed mods (2026-10-02): mods-scan.js reads managed enabledPlugins in HP-070 order and
//      reports a managed directory-marketplace mod `ok` only when its folder digest equals the
//      committed lock — mismatch, missing row, missing lock, a non-relative entry, a non-directory
//      marketplace and an unparseable drop-in all warn or read unknown; the digest ignores
//      `.claude-plugin/types/`; mod-policy.js still reads `on` beside an enabling drop-in; the
//      producer turns a matched managed mod into `ok` and a drifted one into `found:<name>`.
//
// No arm reads the real /etc/claude-code or /mnt/c: DHX_MOD_POLICY_ROOT and
// DHX_MOD_POLICY_WINDOWS_ROOT point every spawn at fixtures, and this file pins
// DHX_MOD_POLICY_ROOT to an empty-managed fixture itself (below) so a standalone run on a
// machine whose /etc enables managed mods reads the same as a run-probes.sh run.
//
// Candidate testing: DHX_PROBE_HEALTH_CHECK and DHX_PROBE_WRAPPER override the two live
// paths, so a candidate copy can be proven before it is moved over the live file.
// Run: node tests/probes/probe-health-mods.js

// SAFE_FOR_LIVE: yes   (mkdtempSync fixtures + `_make-fake-home` HOME override per spawn; never touches live ~/.cache/dhx or settings)
// LIVE_RUNTIME: no   (every path resolves under a temp dir; no CC binary, no installed plugin is read)
'use strict';
const { spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const ROOT = path.resolve(__dirname, '..', '..');
const SCANNER = process.env.DHX_PROBE_MODS_SCAN || path.join(ROOT, 'scripts', 'lib', 'mods-scan.js');
const HEALTH = process.env.DHX_PROBE_HEALTH_CHECK || path.join(ROOT, 'dhx', 'dhx-health-check.sh');
const WRAPPER = process.env.DHX_PROBE_WRAPPER || path.join(ROOT, 'dhx', 'statusline-wrapper.js');
const NO_MANAGED = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-mods-nomanaged-'));
fs.writeFileSync(path.join(NO_MANAGED, 'managed-settings.json'),
  JSON.stringify({ pluginConfigs: { 'cc-plugin-sec-default@builtin': { options: { allowManagedModsOnly: true } } } }));
process.env.DHX_MOD_POLICY_ROOT = NO_MANAGED;
process.on('exit', () => fs.rmSync(NO_MANAGED, { recursive: true, force: true }));
const { scan, notice, digestDir } = require(SCANNER);
const { makeFakeHome } = require('./_make-fake-home');
const POLICY_LIB = path.join(ROOT, 'scripts', 'lib', 'mod-policy.js');
const ON = { pluginConfigs: { 'cc-plugin-sec-default@builtin': { options: { allowManagedModsOnly: true } } } };
const OPT = (v) => ({ pluginConfigs: { 'cc-plugin-sec-default@builtin': { options: { allowManagedModsOnly: v } } } });
// A policy root holding `files` ({relPath: content}); every spawn below gets one so no arm
// ever reads the machine's real /etc/claude-code.
function policyRoot(files = { 'managed-settings.json': ON }) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-modpol-'));
  for (const [rel, content] of Object.entries(files)) w(path.join(root, rel), content);
  return root;
}
const NO_WINDOWS = path.join(os.tmpdir(), 'probe-modpol-no-windows-root-does-not-exist');

let pass = 0;
let fail = 0;
function check(name, ok, detail = '') {
  if (ok) { pass++; console.log(`  PASS ${name}`); } else { fail++; console.log(`  FAIL ${name}${detail ? ' — ' + detail : ''}`); }
}
const strip = (s) => s.replace(/\x1b\[[0-9;]*m/g, '');
const w = (p, v) => { fs.mkdirSync(path.dirname(p), { recursive: true }); fs.writeFileSync(p, typeof v === 'string' ? v : JSON.stringify(v)); };

// Build a config dir with ONE plugin `p@m`. `layout` decides where things live.
//   root: 'install' (installPath exists) | 'mkt' (directory marketplace source) | 'none'
//   files: { relPath: content } written under the plugin root
//   entry: extra fields on the marketplace.json entry
function fixture({ enabled = true, root = 'install', files = {}, entry = {}, settings = true } = {}) {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-mods-'));
  const cfg = path.join(base, 'cfg');
  const install = path.join(base, 'cache', 'p');
  const mktDir = path.join(base, 'mkt');
  const srcRoot = path.join(mktDir, 'plugins', 'p');
  if (settings) w(path.join(cfg, 'settings.json'), { enabledPlugins: { 'p@m': enabled } });
  w(path.join(cfg, 'plugins', 'installed_plugins.json'), { plugins: { 'p@m': [{ scope: 'user', installPath: install }] } });
  w(path.join(cfg, 'plugins', 'known_marketplaces.json'), { m: { source: { source: 'directory', path: mktDir } } });
  w(path.join(mktDir, '.claude-plugin', 'marketplace.json'), {
    name: 'm', plugins: [{ name: 'p', source: './plugins/p', ...entry }],
  });
  const pluginRoot = root === 'install' ? install : root === 'mkt' ? srcRoot : null;
  if (pluginRoot) {
    fs.mkdirSync(pluginRoot, { recursive: true });
    for (const [rel, content] of Object.entries(files)) w(path.join(pluginRoot, rel), content);
  }
  if (root === 'none') {
    // No installPath dir and an entry whose source does not exist.
    fs.rmSync(srcRoot, { recursive: true, force: true });
  }
  return { base, cfg };
}
// The user-scan arms compare found/unknown only; `managed` is section F's.
const fu = (r) => ({ found: r.found, unknown: r.unknown });
function run(opts) {
  const f = fixture(opts);
  try { return fu(scan(f.cfg)); } finally { fs.rmSync(f.base, { recursive: true, force: true }); }
}
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const MOD = { modules: ['./register.ts'] };

console.log('A. scanner');
check('A1 clean plugin (hooks.json without modules) → clean',
  same(run({ files: { 'hooks/hooks.json': { hooks: {} } } }), { found: [], unknown: [] }));
check('A2 modules in hooks/hooks.json → found',
  same(run({ files: { 'hooks/hooks.json': MOD } }), { found: ['p'], unknown: [] }));
check('A3 plugin.json hooks = path to a file naming modules → found',
  same(run({ files: { '.claude-plugin/plugin.json': { name: 'p', hooks: './extra.json' }, 'extra.json': MOD } }), { found: ['p'], unknown: [] }));
check('A4 plugin.json hooks = inline object naming modules → found',
  same(run({ files: { '.claude-plugin/plugin.json': { name: 'p', hooks: MOD } } }), { found: ['p'], unknown: [] }));
check('A5 plugin.json hooks = array [path, inline-with-modules] → found',
  same(run({ files: { '.claude-plugin/plugin.json': { name: 'p', hooks: ['./a.json', MOD] }, 'a.json': { hooks: {} } } }), { found: ['p'], unknown: [] }));
check('A6 strict:false marketplace entry carries modules → found',
  same(run({ entry: { strict: false, hooks: MOD } }), { found: ['p'], unknown: [] }));
check('A7 directory marketplace, installPath absent, source root has modules → found',
  same(run({ root: 'mkt', files: { 'hooks/hooks.json': MOD } }), { found: ['p'], unknown: [] }));
check('A8 no resolvable root at all → unknown, not clean',
  same(run({ root: 'none' }), { found: [], unknown: ['p'] }));
check('A9 unparseable hooks.json → unknown',
  same(run({ files: { 'hooks/hooks.json': '{"modules": [' } }), { found: [], unknown: ['p'] }));
check('A10 plugin.json hooks path that does not exist → unknown',
  same(run({ files: { '.claude-plugin/plugin.json': { name: 'p', hooks: './gone.json' } } }), { found: [], unknown: ['p'] }));
check('A11 disabled plugin carrying modules → ignored',
  same(run({ enabled: false, files: { 'hooks/hooks.json': MOD } }), { found: [], unknown: [] }));
check('A12 settings.json missing → unknown, not clean',
  same(run({ settings: false }), { found: [], unknown: ['settings.json'] }));
check('A13 notice: found → names the plugin and the pre-emption',
  /p ships a Claude Code mod/.test(notice({ found: ['p'], unknown: [] })));
check('A14 notice: clean → empty (silent session start)', notice({ found: [], unknown: [] }) === '');
{
  const f = fixture({ files: { 'hooks/hooks.json': MOD } });
  const r = spawnSync(process.execPath, [SCANNER, f.cfg], { encoding: 'utf8' });
  const n = spawnSync(process.execPath, [SCANNER, '--notice', f.cfg], { encoding: 'utf8' });
  fs.rmSync(f.base, { recursive: true, force: true });
  check('A15 CLI: exit 0 and JSON on stdout', r.status === 0 && same(fu(JSON.parse(r.stdout)), { found: ['p'], unknown: [] }), r.stderr);
  check('A16 CLI --notice: exit 0 and the note', n.status === 0 && /ships a Claude Code mod/.test(n.stdout), n.stderr);
}

console.log('B. producer (dhx-health-check.sh → lane sidecar)');
function produce({ files, env = {} }) {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-mods-home-'));
  try {
    const cfg = path.join(home, '.claude');
    const f = fixture({ files });
    // Re-home the fixture's config into $HOME/.claude so the lane id resolves to `default`.
    fs.cpSync(f.cfg, cfg, { recursive: true });
    const res = spawnSync('bash', [HEALTH], {
      input: JSON.stringify({ session_id: 'probe-mods', source: 'startup' }),
      env: { ...process.env, HOME: home, CLAUDE_CONFIG_DIR: cfg, DHX_MOD_POLICY_WINDOWS_ROOT: NO_WINDOWS, DHX_MODS_SCAN_LIB: SCANNER, ...env },
      encoding: 'utf8', timeout: 30000,
    });
    fs.rmSync(f.base, { recursive: true, force: true });
    let lane = null;
    try { lane = JSON.parse(fs.readFileSync(path.join(home, '.cache', 'dhx', 'health-lane-default.json'), 'utf8')); } catch { lane = null; }
    let machine = null;
    try { machine = JSON.parse(fs.readFileSync(path.join(home, '.cache', 'dhx', 'health.json'), 'utf8')); } catch { machine = null; }
    return { lane, machine, stdout: res.stdout };
  } finally {
    fs.rmSync(home, { recursive: true, force: true });
  }
}
{
  const found = produce({ files: { 'hooks/hooks.json': MOD } });
  check('B1 found → sidecar mods = "found:p"', found.lane && found.lane.mods === 'found:p', JSON.stringify(found.lane));
  check('B2 health check stays zero-stdout with a finding', found.stdout === '', JSON.stringify(found.stdout));
  const clean = produce({ files: { 'hooks/hooks.json': { hooks: {} } } });
  check('B3 clean → sidecar mods = "ok"', clean.lane && clean.lane.mods === 'ok', JSON.stringify(clean.lane));
  const nolib = produce({ files: { 'hooks/hooks.json': { hooks: {} } }, env: { DHX_MODS_SCAN_LIB: '/nonexistent/mods-scan.js' } });
  check('B4 missing scanner lib → "unknown:scanner", never ok', nolib.lane && nolib.lane.mods === 'unknown:scanner', JSON.stringify(nolib.lane));
}

console.log('C. renderer (statusline-wrapper.js)');
const exported = require(WRAPPER).modsToken;
check('C0 wrapper exports modsToken', typeof exported === 'function');
const modsToken = typeof exported === 'function' ? exported : () => '';
check('C1 found:p → "⚠ mods:p — review or /plugin disable"', strip(modsToken('found:p')) === '⚠ mods:p — review or /plugin disable');
check('C2 found with 3 names → two names then a count', strip(modsToken('found:a,b,c')).startsWith('⚠ mods:a,b+1 '));
check('C3 unknown:… → "mods:?"', strip(modsToken('unknown:scanner')) === '⚠ mods:? — a plugin\'s hooks could not be read');
check('C4 ok → no token', modsToken('ok') === '');
check('C5 no field → no token', modsToken(undefined) === '');
{
  const worst = strip(modsToken('found:chrome-devtools-mcp,roslyn-lsp,typescript-lsp'));
  check('C6 worst case stays inside the 76-char content ceiling', [...worst].length <= 76, `${[...worst].length}: ${worst}`);
}
{
  const tmp = makeFakeHome('probe-mods-render-');
  try {
    const cfg = path.join(tmp, '.claude');
    w(path.join(tmp, '.cache', 'dhx', 'health-lane-default.json'),
      { config_dir: fs.realpathSync(cfg), missing_symlinks: 0, plugin_keys: 'ok', mods: 'found:p', checked: 0 });
    const proot = policyRoot();
    const res = spawnSync(process.execPath, [WRAPPER], {
      input: JSON.stringify({ session_id: 'probe-mods', version: '2.1.287' }),
      env: { ...process.env, HOME: tmp, CLAUDE_CONFIG_DIR: cfg, DHX_MOD_POLICY_ROOT: proot },
      encoding: 'utf8', timeout: 5000,
    });
    fs.rmSync(proot, { recursive: true, force: true });
    const out = strip(res.stdout || '');
    check('C7 end to end: a planted found:p renders the token', out.includes('mods:p — review or /plugin disable'), out.slice(0, 300));
    check('C8 end to end: the mods token does not carry the sym-repair suffix', !/mods:p[^\n]*\/dhx:sym repair/.test(out));
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

console.log('D. managed mod policy (scripts/lib/mod-policy.js)');
let policyState = null;
try { ({ policyState } = require(POLICY_LIB)); } catch { policyState = null; }
check('D0 lib exports policyState', typeof policyState === 'function');
function pol(files, opts = {}) {
  if (typeof policyState !== 'function') return 'NO-LIB';
  const root = policyRoot(files);
  try { return policyState({ root, ...opts }); } finally { fs.rmSync(root, { recursive: true, force: true }); }
}
check('D1 in force → on (positive control for silence)', pol({ 'managed-settings.json': ON }) === 'on');
check('D2 no file at all → off:absent', pol({}) === 'off:absent');
check('D3 moved aside to .off → off:aside', pol({ 'managed-settings.json.off': ON }) === 'off:aside');
check('D4 option false → off:option naming the file', pol({ 'managed-settings.json': OPT(false) }) === 'off:option:managed-settings.json');
check('D5 option missing → off:option with no setter', pol({ 'managed-settings.json': { pluginConfigs: {} } }) === 'off:option:');
check('D6 option "true" (a string) → not on (strict, false alarm over false on)', pol({ 'managed-settings.json': OPT('true') }) === 'off:option:managed-settings.json');
check('D7 unparseable base → ?:parse, not off and not on', pol({ 'managed-settings.json': '{"pluginConfigs":' }) === '?:parse:managed-settings.json');
check('D8 base parses to an array → ?:parse', pol({ 'managed-settings.json': [] }) === '?:parse:managed-settings.json');
check('D9 drop-in sets false over a true base → off:option naming the drop-in',
  pol({ 'managed-settings.json': ON, 'managed-settings.d/50-x.json': OPT(false) }) === 'off:option:50-x.json');
check('D10 drop-in enforces with the base moved aside → on',
  pol({ 'managed-settings.json.off': ON, 'managed-settings.d/50-x.json': ON }) === 'on');
check('D11 CC sort order: 9-b.json sorts after 10-a.json, so 9-b wins',
  pol({ 'managed-settings.json': ON, 'managed-settings.d/10-a.json': OPT(false), 'managed-settings.d/9-b.json': OPT(true) }) === 'on'
  && pol({ 'managed-settings.json': ON, 'managed-settings.d/10-a.json': OPT(true), 'managed-settings.d/9-b.json': OPT(false) }) === 'off:option:9-b.json');
check('D12 dotfile and non-.json drop-ins are ignored, as CC ignores them',
  pol({ 'managed-settings.json': ON, 'managed-settings.d/.hidden.json': OPT(false), 'managed-settings.d/x.json.bak': OPT(false) }) === 'on');
check('D13 unparseable drop-in → ?:parse naming it', pol({ 'managed-settings.json': ON, 'managed-settings.d/50-x.json': '{' }) === '?:parse:50-x.json');
check('D14 a directory where the base file belongs → ?:read', pol({ 'managed-settings.json/x': '{}' }) === '?:read');
{
  const cfg = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-modpol-cfg-'));
  try {
    w(path.join(cfg, 'remote-settings.json'), {});
    check('D15 empty remote cache ({}) → the file tier decides', pol({ 'managed-settings.json': ON }, { configDir: cfg }) === 'on');
    w(path.join(cfg, 'remote-settings.json'), { permissions: { deny: [] } });
    check('D16 remote cache with content and no option → ?:remote', pol({ 'managed-settings.json': ON }, { configDir: cfg }) === '?:remote');
    w(path.join(cfg, 'remote-settings.json'), ON);
    check('D17 remote cache setting it true outranks a missing file → on', pol({}, { configDir: cfg }) === 'on');
  } finally { fs.rmSync(cfg, { recursive: true, force: true }); }
}
check('D18 Windows managed root present → ?:windows', pol({ 'managed-settings.json': ON }, { windows: 'present' }) === '?:windows');
check('D19 changed after this process started → restart', pol({ 'managed-settings.json': ON }, { procStartMs: Date.now() - 3600e3 }) === 'restart');
check('D20 changed before this process started → on', pol({ 'managed-settings.json': ON }, { procStartMs: Date.now() + 3600e3 }) === 'on');
check('D21 no process-start anchor → on (the hint never guesses)', pol({ 'managed-settings.json': ON }, { procStartMs: null }) === 'on');
check('D22 restart hint respects the clock-skew slack', pol({ 'managed-settings.json': ON }, { procStartMs: Date.now() - 1000, skewMs: 300e3 }) === 'on');
// A drop-in change reaches a running session live (measured 2026-10-03), so it never arms the hint.
{ const d23 = pol({ 'managed-settings.d/50-x.json': ON }, { procStartMs: Date.now() - 3600e3 });
  check('D23 only a drop-in changed after this process started → on, not restart', d23 === 'on', d23); }

console.log('E. mod-policy producer field + renderer');
{
  const winRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-modpol-win-'));
  const present = produce({ files: { 'hooks/hooks.json': { hooks: {} } }, env: { DHX_MOD_POLICY_WINDOWS_ROOT: winRoot } });
  fs.rmSync(winRoot, { recursive: true, force: true });
  const absent = produce({ files: { 'hooks/hooks.json': { hooks: {} } } });
  check('E1 Windows managed root present → health.json mod_policy_windows = "present"',
    present.machine && present.machine.mod_policy_windows === 'present', JSON.stringify(present.machine));
  check('E2 Windows managed root absent → "absent"',
    absent.machine && absent.machine.mod_policy_windows === 'absent', JSON.stringify(absent.machine));
}
const exportedPol = require(WRAPPER).modPolicyToken;
check('E3 wrapper exports modPolicyToken', typeof exportedPol === 'function');
const mpt = typeof exportedPol === 'function' ? exportedPol : () => 'NO-EXPORT';
const TOKENS = {
  'off:aside': '⚠ mod-policy:off — sudo mv /etc/claude-code/managed-settings.json{.off,}',
  'off:absent': '⚠ mod-policy:off — managed-settings.json missing',
  'off:option:50-x.json': '⚠ mod-policy:off — option not true in 50-x.json',
  'off:option:': '⚠ mod-policy:off — option missing from managed settings',
  '?:parse:managed-settings.json': '⚠ mod-policy:? — managed-settings.json unparseable',
  '?:remote': '⚠ mod-policy:? — remote managed settings outrank /etc',
  '?:windows': '⚠ mod-policy:? — Windows managed settings outrank /etc',
  '?:read': '⚠ mod-policy:? — /etc/claude-code unreadable',
  restart: '⚠ mod-policy:restart — policy changed after this session started',
  '?:lib': '⚠ mod-policy:?',
};
check('E4 on → no token', mpt('on') === '');
for (const [state, text] of Object.entries(TOKENS)) {
  check(`E5 ${state} → "${text}"`, strip(mpt(state)) === text, JSON.stringify(strip(mpt(state))));
}
check('E6 unrecognised state or no state → "mod-policy:?", never silence',
  strip(mpt('weird')) === '⚠ mod-policy:?' && strip(mpt(undefined)) === '⚠ mod-policy:?');
{
  const longest = ['off:option:', '?:parse:'].map((p) => strip(mpt(`${p}${'x'.repeat(200)}.json`)));
  const widths = [...Object.keys(TOKENS).map((s) => strip(mpt(s))), ...longest].map((s) => [...s].length);
  check('E7 every token, worst-case filename included, stays inside the 76-char ceiling',
    Math.max(...widths) <= 76, `max ${Math.max(...widths)}`);
  check('E8 a hostile drop-in name is allowlisted before it renders',
    !/[\x1b;$`]/.test(strip(mpt('?:parse:a\x1b[2J;$(x)`.json')).slice(2)));
}
function renderWith(files, health = {}, envExtra = {}) {
  const tmp = makeFakeHome('probe-modpol-render-');
  const proot = policyRoot(files);
  try {
    const cfg = path.join(tmp, '.claude');
    if (Object.keys(health).length) w(path.join(tmp, '.cache', 'dhx', 'health.json'), health);
    const env = { ...process.env, HOME: tmp, CLAUDE_CONFIG_DIR: cfg, DHX_MOD_POLICY_ROOT: proot, ...envExtra };
    delete env.DHX_MOD_POLICY_PROC_START_MS;
    if (envExtra.DHX_MOD_POLICY_PROC_START_MS !== undefined) env.DHX_MOD_POLICY_PROC_START_MS = envExtra.DHX_MOD_POLICY_PROC_START_MS;
    const res = spawnSync(process.execPath, [WRAPPER], {
      input: JSON.stringify({ session_id: 'probe-modpol', version: '2.1.287' }),
      env,
      encoding: 'utf8', timeout: 5000,
    });
    return strip(res.stdout || '');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
    fs.rmSync(proot, { recursive: true, force: true });
  }
}
{
  const on = renderWith({ 'managed-settings.json': ON });
  const aside = renderWith({ 'managed-settings.json.off': ON });
  const win = renderWith({ 'managed-settings.json': ON }, { mod_policy_windows: 'present', checked: 0 });
  check('E9 end to end: in force → no mod-policy token (positive control)', on.length > 0 && !on.includes('mod-policy'), on.slice(0, 300));
  check('E10 end to end: moved aside → the restore command renders', aside.includes('mod-policy:off — sudo mv /etc/claude-code/managed-settings.json{.off,}'), aside.slice(0, 300));
  check('E11 end to end: health.json mod_policy_windows present → mod-policy:?', win.includes('mod-policy:? — Windows managed settings outrank /etc'), win.slice(0, 300));
  check('E12 end to end: the policy token does not carry the sym-repair suffix', !/mod-policy[^\n]*\/dhx:sym repair/.test(aside));
  const hourAgo = String(Date.now() - 3600e3);
  const restart = renderWith({ 'managed-settings.json': ON }, {}, { DHX_MOD_POLICY_PROC_START_MS: hourAgo });
  const seamOff = renderWith({ 'managed-settings.json': ON }, {}, { DHX_MOD_POLICY_PROC_START_MS: 'none' });
  check('E13 end to end: policy file changed after the process started → restart hint',
    restart.includes('mod-policy:restart — policy changed after this session started'), restart.slice(0, 300));
  check('E14 end to end: DHX_MOD_POLICY_PROC_START_MS=none disables only the hint → silent',
    seamOff.length > 0 && !seamOff.includes('mod-policy'), seamOff.slice(0, 300));
}

console.log('F. managed mods (managed enabledPlugins + digest lock)');
// A managed root whose drop-in enables `p@vm` from a directory marketplace `vm`, a plugin folder
// with a module, and a lock. Every knob is one option so each arm differs from the ok case by one.
function managed({ modules = true, lockRow = 'match', lockFile = true, entrySource = './p',
  mktSource = 'directory', enabled = true, laterOff = false, badDropIn = false, extraFile = null } = {}) {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-mods-managed-'));
  const mkt = path.join(base, 'opt');
  const proot = path.join(base, 'etc');
  w(path.join(mkt, '.claude-plugin', 'marketplace.json'), { name: 'vm', plugins: [{ name: 'p', source: entrySource }] });
  w(path.join(mkt, 'p', '.claude-plugin', 'plugin.json'), { name: 'p' });
  w(path.join(mkt, 'p', 'hooks', 'hooks.json'), modules ? MOD : { hooks: {} });
  w(path.join(mkt, 'p', 'hooks', 'register.ts'), 'export const register = () => {}\n');
  w(path.join(proot, 'managed-settings.json'), ON);
  const src = mktSource === 'directory' ? { source: 'directory', path: mkt } : { source: 'github', repo: 'o/r' };
  w(path.join(proot, 'managed-settings.d', '50-x.json'), { extraKnownMarketplaces: { vm: { source: src } }, enabledPlugins: { 'p@vm': enabled } });
  if (laterOff) w(path.join(proot, 'managed-settings.d', '9-off.json'), { enabledPlugins: { 'p@vm': false } });
  if (badDropIn) w(path.join(proot, 'managed-settings.d', '60-bad.json'), '{');
  const lock = path.join(base, 'managed-mods.lock');
  const digest = digestDir(path.join(mkt, 'p'));
  if (lockFile) w(lock, { plugins: lockRow === 'none' ? {} : { 'p@vm': lockRow === 'match' ? digest : 'sha256:0' } });
  if (extraFile) w(path.join(mkt, 'p', extraFile), 'changed after the lock was cut');
  const cfg = path.join(base, 'cfg');
  w(path.join(cfg, 'settings.json'), { enabledPlugins: {} });
  return { base, cfg, proot, lock, mkt };
}
function mrun(opts) {
  const m = managed(opts);
  try { return scan(m.cfg, { policyRoot: m.proot, lockPath: m.lock }); } finally { fs.rmSync(m.base, { recursive: true, force: true }); }
}
check('F1 managed mod, digest equals the lock → managed:[p], no warning (positive control)',
  same(mrun(), { found: [], unknown: [], managed: ['p'] }), JSON.stringify(mrun()));
check('F2 a file changed after the lock was cut → found:[p]',
  same(mrun({ extraFile: 'hooks/register.ts' }), { found: ['p'], unknown: [], managed: [] }));
check('F3 the lock has no row for the plugin → found', same(mrun({ lockRow: 'none' }), { found: ['p'], unknown: [], managed: [] }));
check('F4 the lock file is missing → found', same(mrun({ lockFile: false }), { found: ['p'], unknown: [], managed: [] }));
check('F5 a lock row with a different digest → found', same(mrun({ lockRow: 'wrong' }), { found: ['p'], unknown: [], managed: [] }));
check('F6 managed plugin without modules → nothing to report', same(mrun({ modules: false }), { found: [], unknown: [], managed: [] }));
check('F7 a later drop-in (CC sort order: 9-off after 50-x) disables it → not scanned',
  same(mrun({ laterOff: true }), { found: [], unknown: [], managed: [] }));
check('F8 a non-relative marketplace entry cannot be vouched → unknown, never ok',
  same(mrun({ entrySource: '/elsewhere/p' }), { found: [], unknown: ['p'], managed: [] }));
check('F9 a non-directory managed marketplace → scanned as a user plugin (unresolvable here → unknown)',
  same(mrun({ mktSource: 'github' }), { found: [], unknown: ['p'], managed: [] }));
check('F10 an unparseable drop-in → unknown names it',
  mrun({ badDropIn: true }).unknown.includes('managed:parse:60-bad.json'));
check('F11 the digest ignores .claude-plugin/types/ (CC writes it into a writable mod folder)',
  same(mrun({ extraFile: '.claude-plugin/types/claude-code/index.d.ts' }), { found: [], unknown: [], managed: ['p'] }));
check('F12 the managed disabled-in-place case (enabled:false) → not scanned', same(mrun({ enabled: false }), { found: [], unknown: [], managed: [] }));
{
  const m = managed();
  try {
    const cli = spawnSync(process.execPath, [SCANNER, '--digest', path.join(m.mkt, 'p')], { encoding: 'utf8' });
    check('F13 CLI --digest prints the lib digest (one definition for lock and scan)',
      cli.status === 0 && cli.stdout.trim() === digestDir(path.join(m.mkt, 'p')), cli.stderr);
    const pol = typeof policyState === 'function' ? policyState({ root: m.proot }) : 'NO-LIB';
    check('F14 mod-policy.js still reads on beside a drop-in that enables a managed mod', pol === 'on', pol);
    const ok = produce({ files: { 'hooks/hooks.json': { hooks: {} } }, env: { DHX_MOD_POLICY_ROOT: m.proot, DHX_MANAGED_MODS_LOCK: m.lock } });
    check('F15 producer: a lock-matched managed mod → sidecar mods = "ok"', ok.lane && ok.lane.mods === 'ok', JSON.stringify(ok.lane));
    w(path.join(m.mkt, 'p', 'hooks', 'register.ts'), 'export const register = (on) => { /* edited */ }\n');
    const drift = produce({ files: { 'hooks/hooks.json': { hooks: {} } }, env: { DHX_MOD_POLICY_ROOT: m.proot, DHX_MANAGED_MODS_LOCK: m.lock } });
    check('F16 producer: the same mod edited in place → sidecar mods = "found:p"', drift.lane && drift.lane.mods === 'found:p', JSON.stringify(drift.lane));
  } finally { fs.rmSync(m.base, { recursive: true, force: true }); }
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
