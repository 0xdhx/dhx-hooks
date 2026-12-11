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
//      F17-F35 (2026-12-10): a FOREIGN managed mod (config/foreign-managed.json: `clodex-managed`)
//      has no lock row and is vouched by its owner's provenance file alone — ok only when the
//      provenance, the plugin folder and every entry in it are owned by the required uid
//      (DHX_MANAGED_MODS_OWNER_UID seam: the probe's own uid) and not group/other-writable, no
//      symlink anywhere, the id matches the plugin name, and the file set and sha256s equal the
//      record. Each condition broken alone → found; the same fixture under another marketplace
//      name → found; the committed config itself is what names `clodex` and `clodex-managed`.
//      F36-F42 (2026-12-11): multi-build records — a kept build vouched by its own `builds` entry,
//      an edited, unlisted or malformed kept build found while the installed one stays managed, a
//      `builds` duplicate never rescuing the installed build, and the clodex-managed row pinned to
//      build 3946861031ca.
//   G. the per-session scan (2026-10-03, `--session`): every source measured to load a mod —
//      cwd project/local settings (incl. a marketplace the same file declares), cwd
//      .claude/skills, --add-dir settings, CLAUDE_CODE_PLUGIN_DIRS, --plugin-dir, --settings
//      (file and inline), dev-mods — each a POSITIVE control; the measured non-loaders (a
//      parent's .claude/skills, an --add-dir's skills, permissions.additionalDirectories) stay
//      silent; a bg-spare argv reads blind; CC's debug-log episode: first episode after the
//      process start, completeness, refused/admitted/not-loaded, a log-only module, the
//      deferred pass; the result lands in its own file and never in the lane sidecar; the
//      wrapper merges admitted/unconfirmed into the mods token and drops refused, another
//      session's file and another process's file; and ONE LOG PER PROCESS (G39-G49): the
//      process record carries the verdict across /clear, compact and rotation, inherited
//      not-loaded reads unconfirmed, a rotated log is never re-read, an episode ends at the
//      next header; and CC 2.1.327's outcome wording (G50-G53): `hooks module left out` reads
//      refused, `; narrowed:` changes nothing, an unknown outcome word stays unconfirmed.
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
// AC-2 (2026-10-31): a spawn backstop whose expiry fails a cell scales by the runner's load factor
// (DHX_PROBE_LOAD_FACTOR, unset on a hand run → the declared bound).
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));
const _T30000 = scaled(30000);  // health-check spawn backstop
const _T10000 = scaled(10000);  // scanner spawn backstop
const _T5000 = scaled(5000);    // wrapper spawn backstop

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
      encoding: 'utf8', timeout: _T30000,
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
      encoding: 'utf8', timeout: _T5000,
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
      encoding: 'utf8', timeout: _T5000,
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

console.log('F. foreign managed mods (provenance-vouched: config/foreign-managed.json)');
// A managed root whose drop-in enables `clodex-<ID>@<mktName>` from a directory marketplace, the
// plugin folder clodex ships (dist/claude-mod's five files) and the owner's provenance file beside
// it. Every knob breaks ONE vouching condition, so each arm differs from F17 by one thing.
const ID = 'a1b2c3d4e5f6';
const UID = typeof process.getuid === 'function' ? process.getuid() : 0;
const sha = (b) => require('crypto').createHash('sha256').update(b).digest('hex');
function foreign({ mktName = 'clodex', provId = ID, pluginId = ID, extra = null, drop = null, listGone = false,
  tamper = null, chmod = null, symlinkProv = false, symlinkFile = false, symlinkRoot = false, noProv = false,
  badFiles = false, kept = null, builds, dupInstalled = false } = {}) {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-mods-foreign-'));
  const mkt = path.join(base, 'opt');
  const proot = path.join(base, 'etc');
  const name = `clodex-${pluginId}`;
  const files = {
    '.claude-plugin/plugin.json': JSON.stringify({ name }),
    'env.sh': 'export CLODEX_MOD_ID=' + pluginId + '\n',
    'hooks/hooks.json': JSON.stringify({ modules: ['./register.ts'] }),
    'hooks/register.ts': 'export const register = () => {}\n',
    'hooks/tag.ts': 'export const tag = 1\n',
  };
  w(path.join(mkt, '.claude-plugin', 'marketplace.json'), { name: mktName, plugins: [{ name, source: `./${name}` }] });
  const pdir = symlinkRoot ? path.join(base, 'real-plugin') : path.join(mkt, name);
  for (const [rel, body] of Object.entries(files)) w(path.join(pdir, rel), body);
  if (symlinkRoot) fs.symlinkSync(pdir, path.join(mkt, name));
  const rec = {};
  for (const [rel, body] of Object.entries(files)) rec[rel] = sha(body);
  if (listGone) rec['hooks/gone.ts'] = sha('gone');
  if (drop) fs.rmSync(path.join(pdir, drop));
  if (extra) w(path.join(pdir, extra), 'not in the record\n');
  if (tamper) fs.appendFileSync(path.join(pdir, tamper), '// edited after the record\n');
  if (symlinkFile) { fs.rmSync(path.join(pdir, 'hooks/tag.ts')); fs.symlinkSync(path.join(base, 'tag-target.ts'), path.join(pdir, 'hooks/tag.ts')); w(path.join(base, 'tag-target.ts'), files['hooks/tag.ts']); }
  // kept: {id, tamper, notListed} — a second, earlier build the owner keeps enabled in the same
  // marketplace, recorded under `builds` (2026-12-11 multi-build format). `builds` overrides the
  // whole field; dupInstalled records the installed build's CURRENT (edited) bytes under builds[provId].
  const knames = [];
  let bld;
  if (kept) {
    const kname = `clodex-${kept.id}`;
    knames.push(kname);
    const kfiles = { ...files, '.claude-plugin/plugin.json': JSON.stringify({ name: kname }), 'env.sh': 'export CLODEX_MOD_ID=' + kept.id + '\n' };
    const krec = {};
    for (const [rel, body] of Object.entries(kfiles)) { w(path.join(mkt, kname, rel), body); krec[rel] = sha(body); }
    if (kept.tamper) fs.appendFileSync(path.join(mkt, kname, kept.tamper), '// edited after the record\n');
    bld = { [provId]: { files: rec } };
    if (!kept.notListed) bld[kept.id] = { files: krec };
    w(path.join(mkt, '.claude-plugin', 'marketplace.json'), { name: mktName, plugins: [name, kname].map((n) => ({ name: n, source: `./${n}` })) });
  }
  if (dupInstalled) {
    const disk = {};
    for (const rel of Object.keys(files)) disk[rel] = sha(fs.readFileSync(path.join(pdir, rel)));
    bld = { ...(bld || {}), [provId]: { files: disk } };
  }
  if (builds !== undefined) bld = builds;
  const prov = JSON.stringify({ id: provId, clodex_version: '2.24.0', source: '/pkg', installed_at: 'now', files: badFiles ? [] : rec, ...(bld !== undefined ? { builds: bld } : {}) });
  const provPath = path.join(mkt, '.dhx-clodex-mod.json');
  if (!noProv) {
    if (symlinkProv) { w(path.join(base, 'prov-target.json'), prov); fs.symlinkSync(path.join(base, 'prov-target.json'), provPath); }
    else w(provPath, prov);
  }
  // Everything 0644/0755 first (a umask of 002 would otherwise make every arm group-writable).
  const norm = (p) => { const st = fs.lstatSync(p); if (st.isSymbolicLink()) return; fs.chmodSync(p, st.isDirectory() ? 0o755 : 0o644); if (st.isDirectory()) for (const e of fs.readdirSync(p)) norm(path.join(p, e)); };
  norm(base);
  if (chmod) fs.chmodSync(path.join(chmod[0] === 'prov' ? provPath : chmod[0] === 'root' ? pdir : path.join(pdir, chmod[0])), chmod[1]);
  w(path.join(proot, 'managed-settings.json'), ON);
  w(path.join(proot, 'managed-settings.d', '57-clodex-mod.json'), {
    extraKnownMarketplaces: { [mktName]: { source: { source: 'directory', path: mkt }, autoUpdate: false } },
    enabledPlugins: Object.fromEntries([name, ...knames].map((n) => [`${n}@${mktName}`, true])),
  });
  const lock = path.join(base, 'managed-mods.lock');
  w(lock, { plugins: {} });
  const cfg = path.join(base, 'cfg');
  w(path.join(cfg, 'settings.json'), { enabledPlugins: {} });
  return { base, cfg, proot, lock, mkt, name };
}
function frun(opts = {}, uid = UID) {
  const m = foreign(opts);
  try { return scan(m.cfg, { policyRoot: m.proot, lockPath: m.lock, ownerUid: uid }); } finally { fs.rmSync(m.base, { recursive: true, force: true }); }
}
const FN = `clodex-${ID}`;
const VOUCHED = { found: [], unknown: [], managed: [FN] };
const FOUND = { found: [FN], unknown: [], managed: [] };
const fcase = (label, opts, uid) => { const r = frun(opts, uid); check(label, same(r, FOUND), JSON.stringify(r)); };
{
  const r = frun();
  check('F17 foreign mod, every provenance condition holds → managed, no warning (positive control)', same(r, VOUCHED), JSON.stringify(r));
}
fcase('F18 wrong owner (provenance, folder and files not owned by the required uid) → found', {}, UID + 1);
fcase('F19 provenance group-writable → found', { chmod: ['prov', 0o664] });
fcase('F20 plugin folder group-writable → found', { chmod: ['root', 0o775] });
fcase('F21 one plugin file group-writable → found', { chmod: ['hooks/register.ts', 0o664] });
fcase('F22 one plugin file other-writable → found', { chmod: ['hooks/tag.ts', 0o646] });
fcase('F23 provenance id names another build → found', { provId: 'ffffffffffff' });
fcase('F24 an extra file the record does not list → found', { extra: 'hooks/extra.ts' });
fcase('F25 a recorded file missing from the folder → found', { drop: 'hooks/tag.ts' });
fcase('F26 the record lists a file that never existed → found', { listGone: true });
fcase('F27 a file whose sha256 differs from the record → found', { tamper: 'hooks/register.ts' });
fcase('F28 provenance is a symlink to a well-formed record → found', { symlinkProv: true });
fcase('F29 a plugin file is a symlink to the recorded bytes → found', { symlinkFile: true });
fcase('F30 the plugin folder is a symlink to a well-formed copy → found', { symlinkRoot: true });
fcase('F31 no provenance file → found', { noProv: true });
fcase('F32 provenance `files` not an object → found', { badFiles: true });
{
  const r = frun({ provId: 'not-hex', pluginId: 'not-hex' });
  check('F33 an id the config pattern rejects (plugin named to match it) → found', same(r, { found: ['clodex-not-hex'], unknown: [], managed: [] }), JSON.stringify(r));
}
{
  const r = frun({ mktName: 'other-managed' });
  check('F34 the same well-formed fixture under a marketplace the config does not name → found (only clodex and clodex-managed are foreign)',
    same(r, { found: ['clodex-' + ID], unknown: [], managed: [] }), JSON.stringify(r));
}
// F36-F42 (2026-12-11): multi-build records. The owner keeps an earlier build enabled while running
// sessions use it and records it under `builds`; each build is checked against exactly ONE record.
const K = 'b2c3d4e5f6a1';
const KN = `clodex-${K}`;
const both = (label, opts, want) => { const r = frun(opts); check(label, same(r, want), JSON.stringify(r)); };
both('F36 a kept build recorded under builds → managed beside the installed build (positive control)',
  { kept: { id: K } }, { found: [], unknown: [], managed: [FN, KN] });
both('F37 a kept build with a file edited after its record → found; the installed build stays managed',
  { kept: { id: K, tamper: 'hooks/register.ts' } }, { found: [KN], unknown: [], managed: [FN] });
both('F38 a kept build the record does not list (neither id nor builds) → found',
  { kept: { id: K, notListed: true } }, { found: [KN], unknown: [], managed: [FN] });
both('F39 builds not an object (an array) → the kept build is found; the installed build still managed (malformed builds touch only the kept path)',
  { kept: { id: K }, builds: [] }, { found: [KN], unknown: [], managed: [FN] });
both('F40 a builds entry that is not an object → found',
  { kept: { id: K }, builds: { [ID]: {}, [K]: 'x' } }, { found: [KN], unknown: [], managed: [FN] });
both('F41 the installed build fails its own record; a builds duplicate matching its edited bytes does not rescue it → found',
  { tamper: 'hooks/register.ts', dupInstalled: true }, { found: [FN], unknown: [], managed: [] });
{
  const pinned = 'clodex-3946861031ca';
  const a = frun({ mktName: 'clodex-managed' });
  const b = frun({ mktName: 'clodex-managed', provId: '3946861031ca', pluginId: '3946861031ca' });
  check('F42 the clodex-managed row is pinned to build 3946861031ca: another build there → found, that build → managed',
    same(a, FOUND) && same(b, { found: [], unknown: [], managed: [pinned] }), JSON.stringify([a, b]));
}
{
  const m = foreign();
  try {
    const env = { DHX_MOD_POLICY_ROOT: m.proot, DHX_MANAGED_MODS_LOCK: m.lock };
    const ok = produce({ files: { 'hooks/hooks.json': { hooks: {} } }, env: { ...env, DHX_MANAGED_MODS_OWNER_UID: String(UID) } });
    const root = produce({ files: { 'hooks/hooks.json': { hooks: {} } }, env: { ...env, DHX_MANAGED_MODS_OWNER_UID: 'x' } });
    check('F35 producer: provenance-vouched under the uid seam → "ok"; a non-digit seam is ignored (uid 0 required) → "found"',
      ok.lane && ok.lane.mods === 'ok' && root.lane && (UID === 0 || root.lane.mods === `found:${FN}`),
      JSON.stringify([ok.lane && ok.lane.mods, root.lane && root.lane.mods]));
  } finally { fs.rmSync(m.base, { recursive: true, force: true }); }
}

console.log('G. per-session scan (mods-scan.js --session) + status-line merge');
{
  const M = require(SCANNER);
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-mods-sess-'));
  const cfg = path.join(base, 'cfg');
  w(path.join(cfg, 'settings.json'), {});
  const plug = (dir, name, mod = true) => {
    w(path.join(dir, '.claude-plugin', 'plugin.json'), { name });
    w(path.join(dir, 'hooks', 'hooks.json'), mod ? MOD : { hooks: {} });
    return dir;
  };
  const mkt = (dir, mktName, name, mod = true) => {
    w(path.join(dir, '.claude-plugin', 'marketplace.json'), { name: mktName, plugins: [{ name, source: `./${name}` }] });
    plug(path.join(dir, name), name, mod);
    return dir;
  };
  const declare = (mktName, dir, id) => ({ extraKnownMarketplaces: { [mktName]: { source: { source: 'directory', path: dir } } }, enabledPlugins: { [id]: true } });
  let n = 0;
  const env0 = { HOME: base, DHX_MODS_SESSION_DIR: path.join(base, 'out'), DHX_MODS_CC_TICKS: '' };
  // One session run. `argv` (array) is planted as the CC process cmdline; `log` as its debug log.
  const sess = ({ cwd, argv = null, log = null, env = {}, source = 'startup' }) => {
    const sid = `probe-sess-${++n}`;
    const e = { ...env0, ...env };
    if (argv) { const f = path.join(base, `cmd-${n}`); fs.writeFileSync(f, argv.join('\0') + '\0'); e.DHX_MODS_CMDLINE = f; }
    if (log !== null) { const f = path.join(base, `log-${n}.txt`); fs.writeFileSync(f, log); e.CLAUDE_CODE_DEBUG_LOGS_DIR = base; fs.renameSync(f, path.join(base, `${sid}.txt`)); }
    const r = M.sessionRun({ session_id: sid, cwd, source }, cfg, e, { spawnPass: false });
    return { ...r, sid, file: M.sessionFile(e, sid) };
  };
  const names = (r) => r.session.found.map((f) => `${f.name}@${f.via}:${f.state}`).sort().join(' ');

  // Static sources.
  const p1 = path.join(base, 'p1');
  mkt(path.join(p1, 'mkt'), 'pm', 'm1');
  w(path.join(p1, '.claude', 'settings.json'), declare('pm', path.join(p1, 'mkt'), 'm1@pm'));
  check('G1 project settings declaring a directory marketplace + enabling a mod → found (project)', names(sess({ cwd: p1 })) === 'm1@project:unconfirmed', names(sess({ cwd: p1 })));
  const p2 = path.join(base, 'p2');
  mkt(path.join(p2, 'mkt'), 'pl', 'm2');
  w(path.join(p2, '.claude', 'settings.local.json'), declare('pl', path.join(p2, 'mkt'), 'm2@pl'));
  check('G2 settings.local.json → found (local)', names(sess({ cwd: p2 })) === 'm2@local:unconfirmed');
  const p3 = path.join(base, 'p3');
  mkt(path.join(base, 'umkt'), 'um', 'm3');
  w(path.join(cfg, 'settings.json'), { extraKnownMarketplaces: { um: { source: { source: 'directory', path: path.join(base, 'umkt') } } } });
  w(path.join(p3, '.claude', 'settings.json'), { enabledPlugins: { 'm3@um': true } });
  check('G3 project enables a plugin from a marketplace only the USER settings declare → found', names(sess({ cwd: p3 })) === 'm3@project:unconfirmed');
  w(path.join(cfg, 'settings.json'), {});
  const p4 = path.join(base, 'p4');
  plug(path.join(p4, '.claude', 'skills', 'sk'), 'sk');
  plug(path.join(p4, '.claude', 'skills', 'plain'), 'plain', false);
  w(path.join(p4, '.claude', 'skills', 'doc', 'SKILL.md'), '# a plain skill\n');
  check('G4 cwd .claude/skills/<n> carrying modules → found; a module-free and a plain skill stay silent', names(sess({ cwd: p4 })) === 'sk@skills-dir:unconfirmed', names(sess({ cwd: p4 })));
  const p4sub = path.join(p4, 'sub');
  fs.mkdirSync(p4sub, { recursive: true });
  check('G5 a PARENT folder\'s .claude/skills is not scanned (measured: no walk-up)', names(sess({ cwd: p4sub })) === '');
  const e1 = plug(path.join(base, 'envA'), 'envmod');
  const e2 = plug(path.join(base, 'envB'), 'envclean', false);
  check('G6 CLAUDE_CODE_PLUGIN_DIRS (two dirs, one mod) → found once',
    names(sess({ cwd: p4sub, env: { CLAUDE_CODE_PLUGIN_DIRS: `${e1}${path.delimiter}${e2}` } })) === 'envmod@plugin-dirs-env:unconfirmed');
  const pd = plug(path.join(base, 'pdir'), 'pdmod');
  check('G7 argv --plugin-dir and --plugin-dir=<dir> → found',
    names(sess({ cwd: p4sub, argv: ['claude', '--plugin-dir', pd] })) === 'pdmod@plugin-dir:unconfirmed'
    && names(sess({ cwd: p4sub, argv: ['claude', `--plugin-dir=${pd}`] })) === 'pdmod@plugin-dir:unconfirmed');
  const ad = path.join(base, 'added');
  mkt(path.join(ad, 'mkt'), 'am', 'm8');
  w(path.join(ad, '.claude', 'settings.json'), declare('am', path.join(ad, 'mkt'), 'm8@am'));
  plug(path.join(ad, '.claude', 'skills', 'adsk'), 'adsk');
  check('G8 argv --add-dir D: D\'s settings mod → found; D\'s .claude/skills is NOT (measured not to load)',
    names(sess({ cwd: p4sub, argv: ['claude', '--add-dir', ad, '-p', 'hi'] })) === 'm8@add-dir:unconfirmed');
  const p9 = path.join(base, 'p9');
  w(path.join(p9, '.claude', 'settings.json'), { permissions: { additionalDirectories: [ad] } });
  check('G9 permissions.additionalDirectories does NOT pull in D\'s settings (measured)', names(sess({ cwd: p9 })) === '');
  const fl = path.join(base, 'flag.json');
  mkt(path.join(base, 'fmkt'), 'fm', 'm10');
  w(fl, declare('fm', path.join(base, 'fmkt'), 'm10@fm'));
  check('G10 argv --settings <file> and inline JSON → found (flag)',
    names(sess({ cwd: p4sub, argv: ['claude', '--settings', fl] })) === 'm10@flag:unconfirmed'
    && names(sess({ cwd: p4sub, argv: ['claude', '--settings', JSON.stringify(declare('fm', path.join(base, 'fmkt'), 'm10@fm'))] })) === 'm10@flag:unconfirmed');
  const blind = sess({ cwd: p4sub, argv: ['/bin/claude', '--bg-spare', '/tmp/x.sock'] });
  check('G11 a bg-spare cmdline reads coverage.argv = blind:bg-spare, never as an empty flag set', blind.session.coverage.argv === 'blind:bg-spare');
  {
    const r = sess({ cwd: p4sub });
    plug(path.join(cfg, 'dev-mods', `probe-sess-${n + 1}`, 'dm'), 'dm');
    check('G12 the session\'s dev-mods folder → found (dev-mods)', names(sess({ cwd: p4sub })) === 'dm@dev-mods:unconfirmed' && names(r) === '');
  }
  const bad = path.join(base, 'bad');
  w(path.join(bad, '.claude', 'settings.json'), '{"enabledPlugins": {');
  check('G13 unparseable project settings → unknown names it, never clean', sess({ cwd: bad }).session.unknown.includes('settings.json(project)'));

  // CC's debug-log verdict.
  const T = (ms) => new Date(ms).toISOString();
  const t0 = Date.parse('2026-10-03T06:00:00.000Z');
  const L = (ms, msg) => `${T(ms)} [DEBUG] ${msg}`;
  const built = (ms, list) => L(ms, `engine.create: no plugin-provided interfaces; $ built for ${list}`);
  const reg = (ms, name, tier, id, v) => L(ms, `plugin.register: ${name} (${tier}, ${id}), judged by ${v === 'admitted' ? 'core alone' : 'cc-plugin-sec-default'}: ${v}${v === 'refused' ? ' by cc-plugin-sec-default: mods are limited' : ''}`);
  const fullLog = (v) => [built(t0, 'cc-plugin-sec-default,sk,cc-plugin-telemetry'),
    reg(t0 + 1, 'cc-plugin-sec-default', 'prepend', 'cc-plugin-sec-default@builtin', 'admitted'),
    reg(t0 + 2, 'cc-plugin-telemetry', 'builtin', 'cc-plugin-telemetry@builtin', 'admitted'),
    reg(t0 + 3, 'sk', 'user', 'sk@skills-dir', v)].join('\n') + '\n';
  const st = (r) => r.session.found.map((f) => f.state).join(',');
  check('G14 complete episode, refused → state refused (note-only)', st(sess({ cwd: p4, log: fullLog('refused') })) === 'refused');
  check('G15 complete episode, admitted → state admitted', st(sess({ cwd: p4, log: fullLog('admitted') })) === 'admitted');
  // CC 2.1.327 wording (HP-077): a judge that narrows the hooks module away logs `hooks module left
  // out by|at …`, and either outcome may carry `; narrowed: <keys>`. G50's tail is a real 2.1.327 line.
  const reg327 = (tail) => [built(t0, 'cc-plugin-sec-default,sk'),
    reg(t0 + 1, 'cc-plugin-sec-default', 'prepend', 'cc-plugin-sec-default@builtin', 'admitted'),
    L(t0 + 2, `plugin.register: sk (user, sk@skills-dir), judged by cc-plugin-sec-default: ${tail}`)].join('\n') + '\n';
  check('G50 2.1.327 `hooks module left out by <judge>` → refused (the hooks module does not run)', st(sess({ cwd: p4, log: reg327('hooks module left out by cc-plugin-sec-default') })) === 'refused');
  check('G51 2.1.327 `hooks module left out at plugin.register; narrowed: …` → refused', st(sess({ cwd: p4, log: reg327('hooks module left out at plugin.register; narrowed: skills') })) === 'refused');
  check('G52 2.1.327 `admitted; narrowed: …` → admitted (the hooks module was kept)', st(sess({ cwd: p4, log: reg327('admitted; narrowed: skills, commands') })) === 'admitted');
  check('G53 an outcome word the parser does not know → episode incomplete, finding unconfirmed, never refused or clean', st(sess({ cwd: p4, log: reg327('hooks module set aside by cc-plugin-sec-default') })) === 'unconfirmed');
  // A --plugin-dir / CLAUDE_CODE_PLUGIN_DIRS copy whose NAME managed settings enable is ignored before
  // registration (measured 2026-10-03 cells/a-neg, and live on 2.1.341 2026-12-11: the clodex launcher's
  // env copy beside the vouched managed one). The managed copy registers at `prepend`, which the lane scan
  // judges, so the shadowed copy is `locked`: silent, never unconfirmed.
  const lock = (ms, name) => L(ms, `Plugin loading errors: --plugin-dir copy of "${name}" ignored: plugin is locked by managed settings`);
  const lockedLog = (lockName, regName, { complete = true } = {}) => [lock(t0, lockName),
    built(t0 + 5, `cc-plugin-sec-default,${regName}`),
    reg(t0 + 6, 'cc-plugin-sec-default', 'prepend', 'cc-plugin-sec-default@builtin', 'admitted'),
    ...(complete ? [reg(t0 + 7, regName, 'prepend', `${regName}@mgd`, 'admitted')] : [])].join('\n') + '\n';
  {
    const r = sess({ cwd: p4sub, env: { CLAUDE_CODE_PLUGIN_DIRS: e1 }, log: lockedLog('envmod', 'envmod') });
    check('G54 CLAUDE_CODE_PLUGIN_DIRS copy CC ignored as locked by managed settings → locked, and the session note is silent',
      names(r) === 'envmod@plugin-dirs-env:locked' && M.sessionNotice(r.session) === '', names(r) + ' | ' + M.sessionNotice(r.session));
  }
  check('G55 argv --plugin-dir copy locked by managed settings → locked',
    names(sess({ cwd: p4sub, argv: ['claude', '--plugin-dir', pd], log: lockedLog('pdmod', 'pdmod') })) === 'pdmod@plugin-dir:locked');
  check('G56 a lock line naming ANOTHER plugin does not speak for this one',
    names(sess({ cwd: p4sub, env: { CLAUDE_CODE_PLUGIN_DIRS: e1 }, log: lockedLog('other', 'other') })) === 'envmod@plugin-dirs-env:not-loaded');
  check('G57 the lock speaks only for --plugin-dir copies: a project-settings finding of that name is not locked',
    names(sess({ cwd: p1, log: lockedLog('m1', 'm1') })) === 'm1@project:not-loaded');
  check('G58 a lock line but no complete episode → unconfirmed (nothing settled yet)',
    names(sess({ cwd: p4sub, env: { CLAUDE_CODE_PLUGIN_DIRS: e1 }, log: lockedLog('envmod', 'envmod', { complete: false }) })) === 'envmod@plugin-dirs-env:unconfirmed');
  {
    const text = [lock(t0 - 3600e3, 'envmod'), ...lockedLog('x', 'x').trim().split('\n').slice(1)].join('\n') + '\n';
    const ep = M.parseEpisode(text, t0);
    check('G59 a lock line stamped before this process started is not read', ep && ep.complete && ep.locked.length === 0, JSON.stringify(ep));
  }
  check('G60 sessionNotice prints nothing for a locked finding',
    M.sessionNotice({ found: [{ name: 'envmod', via: 'plugin-dirs-env', state: 'locked' }], unknown: [], lane_names: [] }) === '');
  const partial = fullLog('refused').split('\n').slice(0, 3).join('\n') + '\n';
  {
    const r = sess({ cwd: p4, log: partial });
    check('G16 episode missing the mod\'s verdict (the hook-time race) → pending, finding stays unconfirmed, a pass is owed',
      r.session.log.state === 'pending' && st(r) === 'unconfirmed' && r.pass === true, JSON.stringify(r.session.log));
  }
  const notListed = [built(t0, 'cc-plugin-telemetry'), reg(t0 + 1, 'cc-plugin-telemetry', 'builtin', 'x@builtin', 'admitted')].join('\n') + '\n';
  check('G17 complete episode that does not list the candidate → not-loaded', st(sess({ cwd: p4, log: notListed })) === 'not-loaded');
  const logOnly = [built(t0, 'ghost'), reg(t0 + 1, 'ghost', 'user', 'ghost@inline', 'admitted')].join('\n') + '\n';
  check('G18 a module CC registered that no static source names → reported from the log',
    names(sess({ cwd: p4sub, log: logOnly })) === 'ghost@log:ghost@inline:admitted', names(sess({ cwd: p4sub, log: logOnly })));
  {
    // Episode selection: an earlier process's episode and a later reload ("built for nobody").
    const old = [built(t0 - 3600e3, 'sk'), reg(t0 - 3600e3 + 1, 'sk', 'user', 'sk@skills-dir', 'admitted')];
    const mine = fullLog('refused').trim().split('\n');
    const reload = [built(t0 + 60e3, 'nobody')];
    const text = [...old, ...mine, ...reload].join('\n') + '\n';
    const ep = M.parseEpisode(text, t0);
    check('G19 the FIRST episode at/after this process\'s start is the one read (not an older process\'s, not a later reload)',
      ep && ep.complete && ep.modules.find((m) => m.name === 'sk').verdict === 'refused', JSON.stringify(ep));
    check('G20 with no process-start anchor the first episode in the file is read', M.parseEpisode(text, null).modules.find((m) => m.name === 'sk').verdict === 'admitted');
  }
  {
    const r = sess({ cwd: p4sub, argv: ['claude', '-p', 'hi'], env: { CLAUDE_CODE_DEBUG_LOGS_DIR: path.join(base, 'nolog') } });
    check('G21 claude -p with no log on disk → log off:print, no pass owed (measured: -p writes none)', r.session.log.state === 'off:print' && r.pass === false);
    const r2 = sess({ cwd: p4sub });
    check('G22 no debug-log setting → log off, no pass', r2.session.log.state === 'off' && r2.pass === false);
  }
  {
    // The deferred pass: CLI with a log that completes while it polls.
    const sid = 'probe-sess-pass';
    const out = path.join(base, 'out');
    const logf = path.join(base, `${sid}.txt`);
    fs.writeFileSync(logf, partial);
    const e = { ...process.env, ...env0, CLAUDE_CODE_DEBUG_LOGS_DIR: base, DHX_MODS_LOG_WAIT_MS: '4000', DHX_MODS_LOG_POLL_MS: '50' };
    delete e.CLAUDE_PID;
    const res = spawnSync(process.execPath, [SCANNER, '--session', cfg], { input: JSON.stringify({ session_id: sid, cwd: p4, source: 'startup' }), env: e, encoding: 'utf8', timeout: _T10000 });
    const f = path.join(out, `mods-session-${sid}.json`);
    const before = JSON.parse(fs.readFileSync(f, 'utf8'));
    fs.writeFileSync(logf, fullLog('refused'));
    let after = before;
    // AC-2: the poll's 80 x 50 ms wait for the detached pass scales by load (its expiry fails G24).
    for (let i = 0, n = scaled(80); i < n && after.log.state === 'pending'; i++) {
      spawnSync('sleep', ['0.05']);
      try { after = JSON.parse(fs.readFileSync(f, 'utf8')); } catch { /* mid-rename */ }
    }
    check('G23 CLI --session: exit 0, the unconfirmed note now, the file pending', res.status === 0 && /whether CC loaded it is unconfirmed/.test(res.stdout) && before.log.state === 'pending', res.stdout + res.stderr);
    check('G24 the detached --log-pass merges the verdict once the episode lands on disk', after.log.state === 'complete' && after.found[0].state === 'refused', JSON.stringify(after));
    const stale = path.join(base, 'stale-res.json');
    fs.writeFileSync(stale, JSON.stringify({ session_id: 'x', found: [{ name: 'sk', via: 'skills-dir', state: 'unconfirmed' }], unknown: [] }));
    const frozen = path.join(base, 'frozen.txt');
    fs.writeFileSync(frozen, partial);
    M.logPass(stale, frozen, null, { DHX_MODS_LOG_WAIT_MS: '150', DHX_MODS_LOG_POLL_MS: '50' });
    const sr = JSON.parse(fs.readFileSync(stale, 'utf8'));
    check('G25 a pass that times out → unknown:incomplete and debug-log under unknown, never clean', sr.log.state === 'unknown:incomplete' && sr.unknown.includes('debug-log') && sr.found[0].state === 'unconfirmed');
  }
  {
    // The lane sidecar is untouched and the notes read right.
    const r = sess({ cwd: p4, log: fullLog('refused') });
    check('G26 the session result lands in its own file and names its session', JSON.parse(fs.readFileSync(r.file, 'utf8')).session_id === r.sid && !fs.existsSync(path.join(base, '.cache', 'dhx', 'health-lane-default.json')));
    const note = M.sessionNotice(r.session);
    check('G27 a refused mod gets the ℹ note, not the pre-emption warning', /^ℹ mods: sk \(\.claude\/skills\) ships .* refused/.test(note) && !/pre-empted/.test(note), note);
    check('G28 a clean session → no note at all', M.sessionNotice(sess({ cwd: p4sub }).session) === '');
    const dup = M.sessionNotice({ found: [{ name: 'p', via: 'project', state: 'unconfirmed' }], unknown: [], lane_names: ['p'] });
    check('G29 a plugin the lane note already names is not repeated', dup === '');
  }
  {
    // One log per CC PROCESS (2026-10-03): /clear hands the hook a new session id while CC keeps
    // writing the log named after the process's first id. The first SessionStart records the
    // episode per process (boot id + pid + start ticks); later ones read the record.
    const pdir = fs.mkdtempSync(path.join(base, 'proc-'));
    const out = path.join(pdir, 'out');
    const cmd = path.join(pdir, 'cmd');
    fs.writeFileSync(cmd, 'claude\0');
    const now = Date.now();
    const live = (v, list = 'cc-plugin-telemetry,sk') => [built(now, list),
      reg(now + 1, 'cc-plugin-telemetry', 'builtin', 'cc-plugin-telemetry@builtin', 'admitted'),
      ...(list.includes('sk') ? [reg(now + 2, 'sk', 'user', 'sk@skills-dir', v)] : [])].join('\n') + '\n';
    const penv = (pid, extra = {}) => ({ HOME: base, DHX_MODS_SESSION_DIR: out, DHX_MODS_CMDLINE: cmd, CLAUDE_CODE_DEBUG_LOGS_DIR: pdir,
      CLAUDE_PID: pid, DHX_MODS_CC_TICKS: '777', DHX_MODS_BOOT_ID: 'boot-probe', ...extra });
    const run = (sid, source, pid) => M.sessionRun({ session_id: sid, cwd: p4, source }, cfg, penv(pid), { spawnPass: false }).session;
    const recOf = (pid) => { try { return JSON.parse(fs.readFileSync(M.procFile(penv(pid), { boot_id: 'boot-probe', pid, cc_ticks: '777' }), 'utf8')); } catch { return null; } };

    fs.writeFileSync(path.join(pdir, 'pa.txt'), live('refused'));
    const a = run('pa', 'startup', '4001');
    const ra = recOf('4001');
    check('G39 the first SessionStart of a process records its log and the parsed episode',
      st({ session: a }) === 'refused' && ra && ra.log_file === path.join(pdir, 'pa.txt') && ra.episode && ra.episode.state === 'complete', JSON.stringify(ra));
    const b = run('pb', 'clear', '4001');
    check('G40 /clear: the new id names no log, the verdict comes from the process record (refused, complete)',
      !fs.existsSync(path.join(pdir, 'pb.txt')) && b.log.state === 'complete' && b.log.inherited === true && st({ session: b }) === 'refused'
      && b.log_file === path.join(pdir, 'pa.txt'), JSON.stringify(b));
    fs.renameSync(path.join(pdir, 'pa.txt'), path.join(pdir, 'pa.1.txt'));
    fs.writeFileSync(path.join(pdir, 'pa.txt'), built(now + 9e3, 'nobody') + '\n');
    const c = run('pa', 'compact', '4001');
    check('G41 compact after the log rotated: the record still answers, the live segment\'s reload header is never read as the episode',
      c.log.state === 'complete' && st({ session: c }) === 'refused', JSON.stringify(c));

    fs.writeFileSync(path.join(pdir, 'qa.txt'), live('admitted', 'cc-plugin-telemetry'));
    const qa = run('qa', 'startup', '4002');
    const qb = run('qb', 'clear', '4002');
    check('G42 a mod the startup episode does not list: not-loaded at startup, unconfirmed once inherited (it may have been added since)',
      st({ session: qa }) === 'not-loaded' && st({ session: qb }) === 'unconfirmed', `${st({ session: qa })} / ${st({ session: qb })}`);

    const orphan = run('ob', 'clear', '4003');
    check('G43 /clear in a process with no record (it predates the record): honest absent/pending, unconfirmed, and no record is bound to a missing log',
      ['absent', 'pending'].includes(orphan.log.state) && st({ session: orphan }) === 'unconfirmed' && recOf('4003') === null, JSON.stringify(orphan));
    const other = M.sessionRun({ session_id: 'pb2', cwd: p4, source: 'clear' }, cfg, penv('4001', { DHX_MODS_BOOT_ID: 'boot-other' }), { spawnPass: false }).session;
    check('G44 the same pid and start ticks under another boot id do not read the record',
      other.log.state !== 'complete' && st({ session: other }) === 'unconfirmed', JSON.stringify(other.log));

    // The record holds no episode yet (the startup pass never completed).
    fs.writeFileSync(path.join(pdir, 'ra.txt'), live('refused').split('\n').slice(0, 2).join('\n') + '\n');
    const ra0 = run('ra', 'startup', '4004');
    fs.writeFileSync(path.join(pdir, 'ra.txt'), live('refused'));
    const rb = run('rb', 'clear', '4004');
    check('G45 no episode in the record, log not rotated → a later session re-reads it, and the record gains the episode',
      ra0.log.state === 'pending' && rb.log.state === 'complete' && st({ session: rb }) === 'refused' && recOf('4004').episode !== null, JSON.stringify(rb.log));

    // The lock survives /clear through the record (the shape that fired the false ⚠ on 2.1.341).
    fs.writeFileSync(path.join(pdir, 'la.txt'), [lock(now, 'envmod'), built(now + 5, 'cc-plugin-telemetry,envmod'),
      reg(now + 6, 'cc-plugin-telemetry', 'builtin', 'cc-plugin-telemetry@builtin', 'admitted'),
      reg(now + 7, 'envmod', 'prepend', 'envmod@mgd', 'admitted')].join('\n') + '\n');
    const lrun = (sid, source) => M.sessionRun({ session_id: sid, cwd: p4sub, source }, cfg, penv('4105', { CLAUDE_CODE_PLUGIN_DIRS: e1 }), { spawnPass: false }).session;
    const la = lrun('la', 'startup');
    const lb = lrun('lb', 'clear');
    check('G61 a locked copy stays locked after /clear (the record carries the lock), never unconfirmed',
      st({ session: la }) === 'locked' && lb.log.inherited === true && st({ session: lb }) === 'locked', `${st({ session: la })} / ${st({ session: lb })}`);
    fs.writeFileSync(path.join(pdir, 'sa.txt'), live('refused').split('\n').slice(0, 2).join('\n') + '\n');
    run('sa', 'startup', '4005');
    fs.renameSync(path.join(pdir, 'sa.txt'), path.join(pdir, 'sa.1.txt'));
    fs.writeFileSync(path.join(pdir, 'sa.txt'), [built(now + 9e3, 'sk'), reg(now + 9e3 + 1, 'sk', 'user', 'sk@skills-dir', 'admitted')].join('\n') + '\n');
    const sb = run('sb', 'clear', '4005');
    check('G46 no episode in the record and the log rotated since the process started → unknown:rotated, never the reload as a verdict',
      sb.log.state === 'unknown:rotated' && sb.unknown.includes('debug-log') && st({ session: sb }) === 'unconfirmed', JSON.stringify(sb));
    fs.writeFileSync(path.join(pdir, 'ta.1.txt'), 'old process\n');
    fs.utimesSync(path.join(pdir, 'ta.1.txt'), 1000, 1000);
    fs.writeFileSync(path.join(pdir, 'ta.txt'), live('refused'));
    const ta = run('ta', 'resume', '4006');
    check('G47 a .1 segment older than the process (a resume appending to an old log) is not a rotation',
      ta.log.state === 'complete' && st({ session: ta }) === 'refused', JSON.stringify(ta.log));

    const split = [built(t0, 'sk'), built(t0 + 60e3, 'sk'), reg(t0 + 60e3 + 1, 'sk', 'user', 'sk@skills-dir', 'admitted')].join('\n') + '\n';
    const ep = M.parseEpisode(split, t0);
    check('G48 an episode ends at the next header: a reload\'s register line never completes it', ep && ep.complete === false, JSON.stringify(ep));

    // The detached pass, through its CLI, binds the record once the episode lands.
    const ua = path.join(pdir, 'ua.txt');
    fs.writeFileSync(ua, live('refused'));
    const uf = path.join(out, 'mods-session-ua.json');
    fs.writeFileSync(uf, JSON.stringify({ session_id: 'ua', found: [{ name: 'sk', via: 'skills-dir', state: 'unconfirmed' }], unknown: [] }));
    const key = { boot_id: 'boot-probe', pid: '4007', cc_ticks: '777' };
    const pr = spawnSync(process.execPath, [SCANNER, '--log-pass', uf, ua, '', M.procFile(penv('4007'), key), JSON.stringify(key), ''],
      { env: { ...process.env, DHX_MODS_LOG_WAIT_MS: '500', DHX_MODS_LOG_POLL_MS: '50' }, encoding: 'utf8', timeout: _T10000 });
    check('G49 --log-pass writes the process record (log + episode) and the session verdict',
      pr.status === 0 && recOf('4007') && recOf('4007').episode && JSON.parse(fs.readFileSync(uf, 'utf8')).found[0].state === 'refused', pr.stderr);
  }
  // Status-line merge.
  const wrap = require(WRAPPER);
  check('G30 wrapper exports readSessionMods + mergeModsState', typeof wrap.readSessionMods === 'function' && typeof wrap.mergeModsState === 'function');
  const merge = typeof wrap.mergeModsState === 'function' ? wrap.mergeModsState : () => 'NO-FN';
  check('G31 merge: lane ok + session names → found:<names>', merge('ok', { names: ['a'], unknown: false }) === 'found:a');
  check('G32 merge: lane found + session → union, lane first', merge('found:x', { names: ['a', 'x'], unknown: false }) === 'found:x,a');
  check('G33 merge: no session reading → lane state unchanged', merge('ok', null) === 'ok' && merge(undefined, null) === undefined);
  check('G34 merge: session unknown only → unknown', merge('ok', { names: [], unknown: true }) === 'unknown:session');
  {
    const home = makeFakeHome('probe-mods-sessrender-');
    try {
      const c = path.join(home, '.claude');
      w(path.join(home, '.cache', 'dhx', 'health-lane-default.json'),
        { config_dir: fs.realpathSync(c), missing_symlinks: 0, plugin_keys: 'ok', mods: 'ok', checked: 0 });
      const plant = (sid, found, extra = {}) => w(path.join(home, '.cache', 'dhx', `mods-session-${sid}.json`), { session_id: sid, found, unknown: [], ...extra });
      plant('s-admit', [{ name: 'projmod', via: 'project', state: 'admitted' }]);
      plant('s-refused', [{ name: 'projmod', via: 'project', state: 'refused' }]);
      plant('s-other', [{ name: 'projmod', via: 'project', state: 'admitted' }], { session_id: 'someone-else' });
      plant('s-proc', [{ name: 'projmod', via: 'project', state: 'admitted' }], { cc_ticks: '1' });
      const proot = policyRoot();
      const render = (sid) => strip(spawnSync(process.execPath, [WRAPPER], {
        input: JSON.stringify({ session_id: sid, version: '2.1.288' }),
        env: { ...process.env, HOME: home, CLAUDE_CONFIG_DIR: c, DHX_MOD_POLICY_ROOT: proot }, encoding: 'utf8', timeout: _T5000,
      }).stdout || '');
      const admit = render('s-admit');
      check('G35 end to end: an admitted per-session mod renders the mods token', admit.includes('⚠ mods:projmod — review or /plugin disable'), admit.slice(0, 300));
      check('G36 end to end: a refused one renders no mods token', !render('s-refused').includes('mods:projmod'));
      check('G37 end to end: a file naming another session is ignored', !render('s-other').includes('mods:projmod'));
      check('G38 end to end: a file from another CC process (start ticks differ) is ignored when both are known',
        typeof wrap.readSessionMods !== 'function' || !render('s-proc').includes('mods:projmod') || wrap.readSessionMods('s-proc') === null);
      fs.rmSync(proot, { recursive: true, force: true });
    } finally { fs.rmSync(home, { recursive: true, force: true }); }
  }
  fs.rmSync(base, { recursive: true, force: true });
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
