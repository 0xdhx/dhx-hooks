#!/usr/bin/env node
'use strict';
// mods-scan.js — does any plugin enabled in THIS lane ship a Claude Code mod?
//
// A mod is a plugin hooks file naming `"modules": [...]`: in-process TypeScript hooks that
// CC runs ABOVE every non-managed command hook, dhx's guards included (CC 2.1.287 declaration
// file: "[managed settings hooks, ...hooks modules, the other settings hooks as core]";
// measured 2026-10-01, a mod's tool.call deny kept a settings PreToolUse hook from running —
// reports/2026-10-01-mod-prevention-probe/). This is INVENTORY, not protection: a loaded mod
// has $.fs and could edit the cache this result lands in.
//
// Usage:
//   node mods-scan.js [<config_dir>]            prints {"found":[...],"unknown":[...]}
//   node mods-scan.js --notice [<config_dir>]   prints the model-facing note, or nothing
//   node mods-scan.js --digest <plugin_dir>     prints the folder digest the lock records
// <config_dir> defaults to $CLAUDE_CONFIG_DIR, then ~/.claude. Exit 0 always: a scanner that
// cannot run must not take SessionStart down with it — the caller turns a missing or
// unparseable result into `unknown`, never `ok`.
//
// SCOPE (operator steer 2026-10-01, v1): plugins set `true` in <config_dir>/settings.json
// `enabledPlugins`, and since 2026-10-02 the MANAGED `enabledPlugins` too (below). NOT covered:
// project/local settings enablement, a project's .claude/skills/<name> plugins, --plugin-dir /
// CLAUDE_CODE_PLUGIN_DIRS, the session dev-mods folder, built-ins. Widening is filed as
// .planning/backlog/2026-10-01-mod-tripwire-scope-widening.md.
//
// MANAGED MODS (2026-10-02, docs/decisions.md "Managed mods adopted"). The adopted dhx mods load
// from managed settings (HP-070 file tier, read through mod-policy.js managedDoc so the order
// lives in one place): `enabledPlugins` there, resolved through the managed
// `extraKnownMarketplaces` directory source — the vouched, tier-prepend shape (HP-071). A managed
// plugin that ships `modules` is `ok` (listed under `managed`, no warning) only when the sha256
// digest of its deployed folder equals the committed lock (config/managed-mods.lock: plugin id ->
// digest), which binds the exemption to identity AND content (tripwire brief criterion 3). Any
// other managed mod — no lock row, a different digest, an unreadable folder — lands in `found`
// and warns. A managed id whose marketplace is not a managed directory source cannot be vouched,
// so it is scanned as a user plugin would be. Seams: DHX_MOD_POLICY_ROOT (the managed root, as
// mod-policy.js) and DHX_MANAGED_MODS_LOCK (the lock).
//
// WHERE `modules` CAN SIT — every place CC 2.1.287's plugin schema admits a hooks object
// (binary strings: "Path to file with additional hooks (in addition to those in
// hooks/hooks.json, if it exists)", inline objects, arrays of either; marketplace
// `strict: false` "the marketplace entry provides the manifest"):
//   1. <root>/hooks/hooks.json
//   2. <root>/.claude-plugin/plugin.json `hooks`: a path, an inline object, or an array of both
//   3. the marketplace.json entry's own `hooks` (strict:false entries)
// Whether CC actually LOADS modules from 2 and 3 is unmeasured (Codex pre-steer, 2026-10-01);
// scanning them anyway errs toward a warning, which is the safe direction.
//
// WHERE <root> IS. Measured 2026-10-01: installPath (installed_plugins.json) holds no
// hooks/hooks.json for any enabled plugin here, and superpowers@dhx-local's installPath does
// not exist — a directory marketplace runs from its SOURCE (HP-020). So every candidate root
// is scanned: each installPath that exists, plus the marketplace entry's relative `source`
// under the marketplace dir (directory source path, else installLocation). A plugin with NO
// resolvable root is `unknown` — never clean.

const crypto = require('crypto');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { managedDoc } = require('./mod-policy.js');

const LOCK_DEFAULT = path.join(__dirname, '..', '..', 'config', 'managed-mods.lock');

function readJson(p) {
  return JSON.parse(fs.readFileSync(p, 'utf8'));
}

function isDir(p) {
  try { return fs.statSync(p).isDirectory(); } catch { return false; }
}

// Any `modules` key at any depth. Over-inclusive on purpose: a false warning costs a look,
// a missed module is the failure this exists to prevent.
function hasModules(v, depth = 0) {
  if (depth > 12 || v === null || typeof v !== 'object') return false;
  if (Array.isArray(v)) return v.some((x) => hasModules(x, depth + 1));
  if (Object.prototype.hasOwnProperty.call(v, 'modules')) return true;
  return Object.values(v).some((x) => hasModules(x, depth + 1));
}

// Returns 'found' | 'clean' | 'unknown' for one plugin root.
function scanRoot(root) {
  let found = false;
  const hooksJson = path.join(root, 'hooks', 'hooks.json');
  if (fs.existsSync(hooksJson)) {
    try { if (hasModules(readJson(hooksJson))) found = true; } catch { return 'unknown'; }
  }
  const pluginJson = path.join(root, '.claude-plugin', 'plugin.json');
  if (fs.existsSync(pluginJson)) {
    let manifest;
    try { manifest = readJson(pluginJson); } catch { return 'unknown'; }
    const hooks = manifest && manifest.hooks;
    const entries = hooks === undefined ? [] : Array.isArray(hooks) ? hooks : [hooks];
    for (const h of entries) {
      if (typeof h === 'string') {
        const ref = path.resolve(root, h);
        try { if (hasModules(readJson(ref))) found = true; } catch { return 'unknown'; }
      } else if (hasModules(h)) {
        found = true;
      }
    }
  }
  return found ? 'found' : 'clean';
}

// Digest of a deployed plugin folder: sha256 over the sorted lines "<sha256 of file>  <relpath>",
// every regular file (a symlink hashes its target string), skipping `.claude-plugin/types/`,
// which CC writes into a mod folder it can write to. One definition: the lock is generated and
// checked through this function (scripts/deploy-managed-mods.sh calls --digest).
function digestDir(root) {
  const lines = [];
  const walk = (rel) => {
    for (const d of fs.readdirSync(path.join(root, rel), { withFileTypes: true })) {
      const r = rel ? `${rel}/${d.name}` : d.name;
      if (r === '.claude-plugin/types') continue;
      const abs = path.join(root, r);
      if (d.isDirectory()) walk(r);
      else if (d.isSymbolicLink()) lines.push(`${crypto.createHash('sha256').update(`symlink:${fs.readlinkSync(abs)}`).digest('hex')}  ${r}`);
      else if (d.isFile()) lines.push(`${crypto.createHash('sha256').update(fs.readFileSync(abs)).digest('hex')}  ${r}`);
      else throw new Error(`unsupported entry ${r}`);
    }
  };
  walk('');
  lines.sort((a, b) => (a.slice(66) < b.slice(66) ? -1 : a.slice(66) > b.slice(66) ? 1 : 0));
  return 'sha256:' + crypto.createHash('sha256').update(lines.join('\n') + '\n').digest('hex');
}

function readLock(lockPath) {
  try { return (readJson(lockPath).plugins) || {}; } catch { return null; }
}

// Managed enabledPlugins (HP-070 order). Returns { ids: [{id,name,mkt,root|null}], error }.
function managedPlugins(policyRoot) {
  const { merged, error } = managedDoc(policyRoot);
  const ids = [];
  for (const [id, on] of Object.entries((merged && merged.enabledPlugins) || {})) {
    if (on !== true) continue;
    const at = id.lastIndexOf('@');
    const name = at > 0 ? id.slice(0, at) : id;
    const mkt = at > 0 ? id.slice(at + 1) : '';
    const src = merged.extraKnownMarketplaces && merged.extraKnownMarketplaces[mkt]
      && merged.extraKnownMarketplaces[mkt].source;
    let root = null;
    let vouchable = false;
    if (src && src.source === 'directory' && typeof src.path === 'string') {
      vouchable = true;
      try {
        const entry = (readJson(path.join(src.path, '.claude-plugin', 'marketplace.json')).plugins || [])
          .find((p) => p && p.name === name);
        if (entry && typeof entry.source === 'string' && entry.source.startsWith('./')) {
          const r = path.resolve(src.path, entry.source);
          if (isDir(r)) root = r;
        }
      } catch { root = null; }
    }
    ids.push({ id, name, mkt, root, vouchable });
  }
  return { ids, error };
}

function scan(configDir, { policyRoot, lockPath = process.env.DHX_MANAGED_MODS_LOCK || LOCK_DEFAULT } = {}) {
  const out = { found: [], unknown: [], managed: [] };
  const managedIds = new Set();
  const userScanned = [];
  const mp = managedPlugins(policyRoot);
  if (mp.error) out.unknown.push(`managed:${mp.error}`);
  const lock = mp.ids.length ? readLock(lockPath) : {};
  for (const m of mp.ids) {
    if (!m.vouchable) { userScanned.push(m.id); continue; }
    managedIds.add(m.id);
    if (!m.root) { out.unknown.push(m.name); continue; }
    const v = scanRoot(m.root);
    if (v === 'clean') continue;
    if (v === 'unknown') { out.unknown.push(m.name); continue; }
    let d = null;
    try { d = digestDir(m.root); } catch { d = null; }
    if (d && lock && lock[m.id] === d) out.managed.push(m.name);
    else out.found.push(m.name);
  }
  return scanUser(configDir, out, managedIds, userScanned);
}

// The user-enabled scan (v1), plus managed ids that cannot be vouched, minus the vouched ones.
function scanUser(configDir, out, managedIds, extra) {
  let settings;
  try { settings = readJson(fs.realpathSync(path.join(configDir, 'settings.json'))); } catch {
    out.unknown.push('settings.json');
    return out;
  }
  const enabled = [...new Set([...Object.entries((settings && settings.enabledPlugins) || {})
    .filter(([, on]) => on === true).map(([id]) => id), ...extra])].filter((id) => !managedIds.has(id));
  if (enabled.length === 0) return out;

  let installed = {};
  let known = {};
  try { installed = readJson(path.join(configDir, 'plugins', 'installed_plugins.json')).plugins || {}; } catch { installed = {}; }
  try { known = readJson(path.join(configDir, 'plugins', 'known_marketplaces.json')) || {}; } catch { known = {}; }

  for (const id of enabled) {
    const at = id.lastIndexOf('@');
    const name = at > 0 ? id.slice(0, at) : id;
    const mkt = at > 0 ? id.slice(at + 1) : '';
    const roots = new Set();
    let verdict = 'clean';

    for (const rec of [].concat(installed[id] || [])) {
      if (rec && typeof rec.installPath === 'string' && isDir(rec.installPath)) roots.add(fs.realpathSync(rec.installPath));
    }

    const m = known[mkt];
    const src = m && m.source;
    const mktDir = src && src.source === 'directory' && typeof src.path === 'string' ? src.path
      : (m && typeof m.installLocation === 'string' ? m.installLocation : null);
    if (mktDir && isDir(mktDir)) {
      const mf = path.join(mktDir, '.claude-plugin', 'marketplace.json');
      if (fs.existsSync(mf)) {
        let entry;
        try {
          entry = (readJson(mf).plugins || []).find((p) => p && p.name === name);
        } catch { verdict = 'unknown'; }
        if (entry) {
          if (entry.hooks !== undefined && hasModules(entry.hooks)) verdict = 'found';
          if (typeof entry.source === 'string') {
            const r = path.resolve(mktDir, entry.source);
            if (isDir(r)) roots.add(fs.realpathSync(r));
          }
        }
      }
    }

    if (roots.size === 0 && verdict !== 'found') verdict = 'unknown';
    for (const r of roots) {
      const v = scanRoot(r);
      if (v === 'found') verdict = 'found';
      else if (v === 'unknown' && verdict !== 'found') verdict = 'unknown';
    }
    if (verdict === 'found') out.found.push(name);
    else if (verdict === 'unknown') out.unknown.push(name);
  }
  return out;
}

function notice(r) {
  if (r.found.length === 0 && r.unknown.length === 0) return '';
  const lines = [];
  if (r.found.length > 0) {
    lines.push(`⚠ mods: ${r.found.join(', ')} ships a Claude Code mod (in-process hook code that runs`
      + ' before the dhx guards and can rewrite or answer a tool call first).'
      + ' Treat guard decisions as possibly pre-empted until the operator reviews it.');
  }
  if (r.unknown.length > 0) {
    lines.push(`⚠ mods:? could not read the hooks of: ${r.unknown.join(', ')}`
      + ' — whether they ship a mod is unknown.');
  }
  return lines.join('\n') + '\n';
}

if (require.main === module) {
  const args = process.argv.slice(2);
  if (args[0] === '--digest') {
    try { process.stdout.write(digestDir(args[1]) + '\n'); } catch (e) { process.stderr.write(`digest: ${e.message}\n`); process.exit(1); }
    process.exit(0);
  }
  const wantNotice = args[0] === '--notice';
  const dirArg = wantNotice ? args[1] : args[0];
  const configDir = dirArg || process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude');
  let r;
  try { r = scan(configDir); } catch { r = { found: [], unknown: ['scanner'] }; }
  process.stdout.write(wantNotice ? notice(r) : JSON.stringify(r) + '\n');
}

module.exports = { scan, scanRoot, hasModules, notice, digestDir, managedPlugins };
