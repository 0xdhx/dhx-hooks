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
const SCANNER = path.join(ROOT, 'scripts', 'lib', 'mods-scan.js');
const HEALTH = process.env.DHX_PROBE_HEALTH_CHECK || path.join(ROOT, 'dhx', 'dhx-health-check.sh');
const WRAPPER = process.env.DHX_PROBE_WRAPPER || path.join(ROOT, 'dhx', 'statusline-wrapper.js');
const { scan, notice } = require(SCANNER);
const { makeFakeHome } = require('./_make-fake-home');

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
function run(opts) {
  const f = fixture(opts);
  try { return scan(f.cfg); } finally { fs.rmSync(f.base, { recursive: true, force: true }); }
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
  check('A15 CLI: exit 0 and JSON on stdout', r.status === 0 && same(JSON.parse(r.stdout), { found: ['p'], unknown: [] }), r.stderr);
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
      env: { ...process.env, HOME: home, CLAUDE_CONFIG_DIR: cfg, ...env },
      encoding: 'utf8', timeout: 30000,
    });
    fs.rmSync(f.base, { recursive: true, force: true });
    let lane = null;
    try { lane = JSON.parse(fs.readFileSync(path.join(home, '.cache', 'dhx', 'health-lane-default.json'), 'utf8')); } catch { lane = null; }
    return { lane, stdout: res.stdout };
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
    const res = spawnSync(process.execPath, [WRAPPER], {
      input: JSON.stringify({ session_id: 'probe-mods', version: '2.1.287' }),
      env: { ...process.env, HOME: tmp, CLAUDE_CONFIG_DIR: cfg },
      encoding: 'utf8', timeout: 5000,
    });
    const out = strip(res.stdout || '');
    check('C7 end to end: a planted found:p renders the token', out.includes('mods:p — review or /plugin disable'), out.slice(0, 300));
    check('C8 end to end: the mods token does not carry the sym-repair suffix', !/mods:p[^\n]*\/dhx:sym repair/.test(out));
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
