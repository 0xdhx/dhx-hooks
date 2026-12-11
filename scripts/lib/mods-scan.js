#!/usr/bin/env node
'use strict';
/*
presteer-evidence: reports/2026-12-11-presteer-clodex-multibuild-provenance-evidence/presteer-release-1.json
*/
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
//   node mods-scan.js --session [<config_dir>]  SessionStart payload on stdin: the lane note plus
//        the per-session scan (SESSION SCAN below); writes ~/.cache/dhx/mods-session-<sid>.json
//   node mods-scan.js --log-pass <result> <log> <since_ms>   internal: the deferred log read
// <config_dir> defaults to $CLAUDE_CONFIG_DIR, then ~/.claude. Exit 0 always: a scanner that
// cannot run must not take SessionStart down with it — the caller turns a missing or
// unparseable result into `unknown`, never `ok`.
//
// SCOPE. The LANE scan (scan(), the health check's sidecar): plugins set `true` in
// <config_dir>/settings.json `enabledPlugins` (operator steer 2026-10-01, v1), and since
// 2026-10-02 the MANAGED `enabledPlugins` too (below). The SESSION scan (sessionRun(), since
// 2026-10-03, `--session`): every other source CC merges for one session — cwd project/local
// settings, cwd .claude/skills, --add-dir settings, CLAUDE_CODE_PLUGIN_DIRS, --plugin-dir,
// --settings, the session dev-mods folder — plus CC's own registration verdict from its debug
// log, written per session, never into the lane sidecar. Measured exclusions and the residual
// (anything that loads after SessionStart) are in the SESSION SCAN block. Built-ins are not
// reported. docs/decisions.md "Mod tripwire widened" (2026-10-03).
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
// FOREIGN MANAGED MODS (2026-12-10, docs/decisions.md "Foreign managed surfaces"). A managed mod
// another repo installs (config/foreign-managed.json: cross-repo's clodex mod, marketplace `clodex`
// at /opt/clodex, plus a row pinned to the pre-2.24.0 copy `clodex-managed` while it drains)
// changes build id with each upstream release, so it can have no committed lock row. Its second
// vouching path is the owner's provenance file, read from the marketplace directory managed
// settings declare (`<that dir>/<provenance>`). The mod is `managed` only when ALL hold: the
// provenance file, the plugin folder and every entry under it are lstat'd regular files /
// directories (no symlink anywhere) owned by uid 0 and not group/other-writable; the plugin is
// named `<plugin_prefix><id>` with <id> and the provenance `id` both matching the config's
// `id_pattern`; the folder's regular files equal ONE record's keys exactly and each sha256 equals
// its hex. The record (2026-12-11, multi-build): for <id> == provenance `id` (the installed build)
// it is `files`, only; for any other <id> (an earlier build the owner keeps enabled while running
// sessions use it) it is `builds[<id>].files`, only. One record per build, never a fallback from
// one to the other, so a duplicate entry cannot pass a build its own record fails; a record with
// no `builds` (the single-build format) still vouches its installed build. Anything else stays
// `found`. Root ownership is what makes
// the record worth trusting: only root could have written both it and the bytes it names. Seam:
// DHX_MANAGED_MODS_OWNER_UID (digits; the uid to require instead of 0), for probes, which cannot
// chown to root; anything not all digits is ignored.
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
const FOREIGN_DEFAULT = path.join(__dirname, '..', '..', 'config', 'foreign-managed.json');

// Test seam, honoured only as a uid (header § FOREIGN MANAGED MODS).
function ownerUidDefault() {
  const v = process.env.DHX_MANAGED_MODS_OWNER_UID;
  return typeof v === 'string' && /^\d+$/.test(v) ? Number(v) : 0;
}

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
    let mktDir = null;
    if (src && src.source === 'directory' && typeof src.path === 'string') {
      vouchable = true;
      mktDir = src.path;
      try {
        const entry = (readJson(path.join(src.path, '.claude-plugin', 'marketplace.json')).plugins || [])
          .find((p) => p && p.name === name);
        if (entry && typeof entry.source === 'string' && entry.source.startsWith('./')) {
          const r = path.resolve(src.path, entry.source);
          if (isDir(r)) root = r;
        }
      } catch { root = null; }
    }
    ids.push({ id, name, mkt, root, vouchable, mktDir });
  }
  return { ids, error };
}

function readForeign(foreignPath) {
  try {
    const owners = readJson(foreignPath).owners;
    return Array.isArray(owners) ? owners.filter((o) => o && typeof o === 'object') : [];
  } catch { return []; }
}

const plainObject = (v) => !!v && typeof v === 'object' && !Array.isArray(v);

// An lstat result owned by `uid` and not group/other-writable.
function rootOnly(st, uid) {
  return st.uid === uid && (st.mode & 0o022) === 0;
}

// The provenance path (header § FOREIGN MANAGED MODS). Returns true to vouch, false otherwise;
// any read error is false.
function provenanceVouch(m, owner, uid) {
  try {
    if (typeof owner.provenance !== 'string' || !owner.provenance || owner.provenance.includes('/')) return false;
    if (typeof owner.plugin_prefix !== 'string' || typeof owner.id_pattern !== 'string') return false;
    if (typeof m.mktDir !== 'string' || !m.root) return false;
    const provPath = path.join(m.mktDir, owner.provenance);
    const pst = fs.lstatSync(provPath);
    if (!pst.isFile() || !rootOnly(pst, uid)) return false;
    const prov = JSON.parse(fs.readFileSync(provPath, 'utf8'));
    const idRe = new RegExp(owner.id_pattern);
    if (!prov || typeof prov.id !== 'string' || !idRe.test(prov.id)) return false;
    if (!m.name.startsWith(owner.plugin_prefix)) return false;
    const id = m.name.slice(owner.plugin_prefix.length);
    if (!idRe.test(id)) return false;
    // INVARIANT: exactly one record per build — the installed build against `files`, a kept build
    // against its own `builds` entry — never a second record after the first fails.
    let want;
    if (id === prov.id) want = prov.files;
    else {
      const b = prov.builds;
      if (!plainObject(b) || !Object.prototype.hasOwnProperty.call(b, id) || !plainObject(b[id])) return false;
      want = b[id].files;
    }
    if (!plainObject(want)) return false;
    const rst = fs.lstatSync(m.root);
    if (!rst.isDirectory() || !rootOnly(rst, uid)) return false;
    const have = Object.create(null);
    const walk = (rel) => {
      for (const d of fs.readdirSync(path.join(m.root, rel))) {
        const r = rel ? `${rel}/${d}` : d;
        const st = fs.lstatSync(path.join(m.root, r));
        if (!rootOnly(st, uid)) throw new Error(`not root-only: ${r}`);
        if (st.isDirectory()) walk(r);
        else if (st.isFile()) have[r] = crypto.createHash('sha256').update(fs.readFileSync(path.join(m.root, r))).digest('hex');
        else throw new Error(`not a regular file: ${r}`);
      }
    };
    walk('');
    const keys = Object.keys(want);
    if (keys.length !== Object.keys(have).length) return false;
    return keys.every((k) => Object.prototype.hasOwnProperty.call(have, k) && typeof want[k] === 'string' && want[k] === have[k]);
  } catch { return false; }
}

function scan(configDir, { policyRoot, lockPath = process.env.DHX_MANAGED_MODS_LOCK || LOCK_DEFAULT,
  foreignPath = FOREIGN_DEFAULT, ownerUid = ownerUidDefault() } = {}) {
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
    if (d && lock && lock[m.id] === d) { out.managed.push(m.name); continue; }
    const owner = readForeign(foreignPath).find((o) => o.marketplace === m.mkt);
    if (owner && provenanceVouch(m, owner, ownerUid)) out.managed.push(m.name);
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
  const reg = pluginRegistry(configDir);
  for (const id of enabled) {
    const v = pluginVerdict(id, reg.installed, reg.known);
    const name = splitId(id).name;
    if (v === 'found') out.found.push(name);
    else if (v === 'unknown') out.unknown.push(name);
  }
  return out;
}

function splitId(id) {
  const at = id.lastIndexOf('@');
  return { name: at > 0 ? id.slice(0, at) : id, mkt: at > 0 ? id.slice(at + 1) : '' };
}

function pluginRegistry(configDir) {
  let installed = {};
  let known = {};
  try { installed = readJson(path.join(configDir, 'plugins', 'installed_plugins.json')).plugins || {}; } catch { installed = {}; }
  try { known = readJson(path.join(configDir, 'plugins', 'known_marketplaces.json')) || {}; } catch { known = {}; }
  return { installed, known };
}

// One enabled plugin id → 'found' | 'clean' | 'unknown', resolved through installPath(s) and the
// marketplace entry's relative source (header § WHERE <root> IS). `known` maps a marketplace name
// to {source:{source,path}} or {installLocation} — the known_marketplaces.json shape, which an
// `extraKnownMarketplaces` entry shares.
function pluginVerdict(id, installed, known) {
  const { name, mkt } = splitId(id);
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
  return verdict;
}

// ---------------------------------------------------------------------------------------------
// SESSION SCAN (2026-10-03, .planning/backlog/shipped/2026-10-01-mod-tripwire-scope-widening.md).
// The sources CC merges for ONE session, beside the lane scan above, written to a per-session
// file and never into the lane sidecar: one lane serves sessions in different projects.
// Measured 2026-10-03, CC 2.1.288, reports/2026-10-03-mod-tripwire-widening/ — what loads a mod:
//   project  <cwd>/.claude/settings.json enabledPlugins, incl. a directory marketplace the same
//            file declares in extraKnownMarketplaces (loads in place, no install). Trusted cwd.
//   local    <cwd>/.claude/settings.local.json, same. Trusted cwd.
//   skills-dir <cwd>/.claude/skills/<n> carrying modules. Trusted cwd. cwd ONLY: neither
//            settings nor skills walk up to a parent or git root (4 cells).
//   add-dir  argv --add-dir D: D/.claude/settings.json loads on CWD trust alone (D untrusted
//            still loads). D/.claude/skills does NOT. permissions.additionalDirectories does NOT
//            load D's settings at all (2 cells) — so only argv names these dirs.
//   plugin-dirs-env  CLAUDE_CODE_PLUGIN_DIRS (process env or a settings `env` block; CC
//            re-exports the settled value, so this process inherits it). No trust needed.
//   plugin-dir / flag  argv --plugin-dir, --settings (file or inline JSON). No trust needed.
//   dev-mods $CLAUDE_CONFIG_DIR/dev-mods/<session_id>/<n> (HP-011: loads after a consent dialog).
// Trust is NOT read (operator steer F4): a static finding is a CANDIDATE, "loading unconfirmed",
// until CC's own log says otherwise.
//
// ARGV is /proc/$CLAUDE_PID/cmdline. A background session runs in a pre-spawned `--bg-spare`
// process whose argv carries none of the session's flags: coverage.argv = "blind:bg-spare".
//
// CC'S VERDICT comes from its debug log (<CLAUDE_CODE_DEBUG_LOGS_DIR>/<session_id>.txt, or argv
// --debug-file), which exists here only because the shared settings `env` sets that variable;
// `claude -p` writes none. The SessionStart hook runs CONCURRENTLY with plugin registration
// (measured: 2 of 5 hook-time snapshots held no verdict line yet), so the log is read once now
// and, if the episode is not complete, by a detached --log-pass that polls for it. The episode
// is the FIRST `engine.create … $ built for <names>` line stamped at or after this CC process
// started (later ones are reloads listing only what changed, e.g. "built for nobody"); it is
// complete when every listed name has its `plugin.register: <name> (<tier>, <id>), judged by
// …: <outcome>` line. Every non-managed vector measured logs tier `user`; `builtin` and
// `prepend` (managed, digest-checked by the lane scan) are not reported here.
// Outcomes (HP-077): `admitted` and `refused by|at …` (2.1.288+); 2.1.327 adds `hooks module left
// out by|at …` (a judge narrowed the plugin's hooks module away; the plugin's other parts stay on)
// and an `; narrowed: <keys>` suffix on either. A hooks module left out does not run: CC routes it
// through the same not-loaded path as a refusal, so it folds into `refused` here.
// States: admitted | refused | not-loaded (the episode is complete and does not list it) |
// locked | unconfirmed (no complete episode). Nothing that loads AFTER SessionStart is seen:
// hot-reload, /plugin install, a dev-mods folder created mid-session.
// LOCKED (2026-12-11, HP-077): a --plugin-dir or CLAUDE_CODE_PLUGIN_DIRS copy whose NAME managed
// settings enable is dropped before registration — `--plugin-dir copy of "<name>" ignored: plugin
// is locked by managed settings`, logged ahead of the episode header. Such a copy never runs: the
// name's managed copy runs at `prepend`, which the lane scan judges (vouched → silent; otherwise it
// is a lane name and warns there). So a complete episode whose window holds that line makes the
// finding `locked`, which neither the note nor the status line shows. The lock lines are read
// only between the process's start and the episode header, and travel in the process record.
//
// ONE LOG PER PROCESS, NOT PER SESSION (2026-10-03, CC 2.1.288). /clear and /resume hand the hook a
// new session_id, but CC keeps appending to the log named after the id the process had first, and
// holds no fd on it (0 of ~20 live processes), so the new id names no file. At 10 MiB CC renames
// <sid>.txt to <sid>.1.txt and starts a fresh one, taking the startup episode with it. So the first
// SessionStart of a process records the parsed episode and its log in mods-proc-<boot>-<pid>-<ticks>
// .json, and every later SessionStart of that process (clear, resume, compact) reads the record
// instead of the log. An inherited verdict keeps admitted and refused; not-loaded becomes
// unconfirmed, since a mod added mid-process is exactly what a startup verdict misses. A later
// session re-reads the log only when the record holds no complete episode AND the log has not rotated
// since the process started; otherwise unknown:rotated. A process with no record (it predates this)
// stays unconfirmed. HP-077; docs/decisions.md "Mod verdict survives /clear" (2026-10-03).

const SESSION_ID_RX = /^[A-Za-z0-9-]{1,64}$/;
const SAFE_NAME = (s) => String(s).replace(/[^A-Za-z0-9_.@-]/g, '');

function sessionDir(env) {
  return env.DHX_MODS_SESSION_DIR || path.join(env.HOME || os.homedir(), '.cache', 'dhx');
}
function sessionFile(env, sid) { return path.join(sessionDir(env), `mods-session-${sid}.json`); }

function readArgv(env) {
  const src = env.DHX_MODS_CMDLINE || (/^\d+$/.test(env.CLAUDE_PID || '') ? `/proc/${env.CLAUDE_PID}/cmdline` : null);
  if (!src) return { argv: null, coverage: 'unavailable' };
  let raw;
  try { raw = fs.readFileSync(src, 'utf8'); } catch { return { argv: null, coverage: 'unreadable' }; }
  const argv = raw.split('\0').filter((x) => x !== '');
  if (argv.includes('--bg-spare') || argv.includes('--bg-pty-host')) return { argv: null, coverage: 'blind:bg-spare' };
  return { argv, coverage: 'read' };
}

// --flag V, --flag=V; `variadic` also takes every following token up to the next `-…`.
function argValues(argv, flag, variadic = false) {
  const out = [];
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a.startsWith(flag + '=')) { out.push(a.slice(flag.length + 1)); continue; }
    if (a !== flag) continue;
    for (let j = i + 1; j < argv.length && !argv[j].startsWith('-'); j++) {
      out.push(argv[j]);
      if (!variadic) break;
    }
  }
  return out;
}

function ccTicks(env) {
  if (env.DHX_MODS_CC_TICKS !== undefined) return /^\d+$/.test(env.DHX_MODS_CC_TICKS) ? env.DHX_MODS_CC_TICKS : null;
  if (!/^\d+$/.test(env.CLAUDE_PID || '')) return null;
  try {
    const stat = fs.readFileSync(`/proc/${env.CLAUDE_PID}/stat`, 'utf8');
    return stat.substring(stat.lastIndexOf(')') + 2).split(' ')[19] || null;
  } catch { return null; }
}
function procStartMs(ticks) {
  if (ticks === null) return null;
  try {
    const m = /^btime (\d+)$/m.exec(fs.readFileSync('/proc/stat', 'utf8'));
    return m ? (parseInt(m[1], 10) + parseInt(ticks, 10) / 100) * 1000 : null;
  } catch { return null; }
}

const expandHome = (p, env) => (p === '~' || p.startsWith('~/') ? path.join(env.HOME || os.homedir(), p.slice(1)) : p);

// The name CC registers a folder plugin under: its plugin.json name, else the folder name.
function folderPluginName(root) {
  try { const n = readJson(path.join(root, '.claude-plugin', 'plugin.json')).name; if (typeof n === 'string' && n) return n; } catch { /* folder name */ }
  return path.basename(root);
}

function sessionScan({ cwd, configDir, sid, env, argv }) {
  const found = [];
  const unknown = [];
  const add = (name, via, verdict) => {
    if (verdict === 'found') found.push({ name: SAFE_NAME(name), via, state: 'unconfirmed' });
    else if (verdict === 'unknown') unknown.push(`${SAFE_NAME(name)}(${via})`);
  };
  const reg = pluginRegistry(configDir);
  let userExtra = {};
  try { userExtra = readJson(fs.realpathSync(path.join(configDir, 'settings.json'))).extraKnownMarketplaces || {}; } catch { userExtra = {}; }

  // A settings document: its enabledPlugins, resolved through its own and the user's declared
  // marketplaces and the lane's known ones. Relative directory paths resolve against `base`.
  const settingsDoc = (doc, via, base) => {
    const own = {};
    for (const [k, v] of Object.entries((doc && doc.extraKnownMarketplaces) || {})) {
      const src = v && v.source;
      own[k] = src && src.source === 'directory' && typeof src.path === 'string'
        ? { source: { source: 'directory', path: path.resolve(base, expandHome(src.path, env)) } } : v;
    }
    const known = { ...reg.known, ...userExtra, ...own };
    for (const [id, on] of Object.entries((doc && doc.enabledPlugins) || {})) {
      if (on === true) add(splitId(id).name, via, pluginVerdict(id, reg.installed, known));
    }
  };
  const settingsFile = (file, via, base) => {
    if (!fs.existsSync(file)) return;
    let doc;
    try { doc = readJson(file); } catch { unknown.push(`${path.basename(file)}(${via})`); return; }
    settingsDoc(doc, via, base);
  };
  const folder = (root, via) => {
    if (!isDir(root)) return;
    add(folderPluginName(root), via, scanRoot(root));
  };
  const subfolders = (dir, via) => {
    let ents = [];
    try { ents = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
    for (const d of ents) if (d.isDirectory() || d.isSymbolicLink()) folder(path.join(dir, d.name), via);
  };

  if (cwd && path.isAbsolute(cwd)) {
    settingsFile(path.join(cwd, '.claude', 'settings.json'), 'project', cwd);
    settingsFile(path.join(cwd, '.claude', 'settings.local.json'), 'local', cwd);
    subfolders(path.join(cwd, '.claude', 'skills'), 'skills-dir');
  }
  const delim = path.delimiter;
  for (const p of String(env.CLAUDE_CODE_PLUGIN_DIRS || '').split(delim).map((x) => x.trim()).filter(Boolean)) {
    folder(path.resolve(cwd || '/', expandHome(p, env)), 'plugin-dirs-env');
  }
  if (sid) subfolders(path.join(configDir, 'dev-mods', sid), 'dev-mods');
  if (argv) {
    const rel = (p) => path.resolve(cwd || '/', expandHome(p, env));
    for (const p of argValues(argv, '--plugin-dir')) folder(rel(p), 'plugin-dir');
    for (const d of argValues(argv, '--add-dir', true)) {
      const D = rel(d);
      settingsFile(path.join(D, '.claude', 'settings.json'), 'add-dir', D);
      settingsFile(path.join(D, '.claude', 'settings.local.json'), 'add-dir', D);
    }
    for (const v of argValues(argv, '--settings')) {
      if (v.trim().startsWith('{')) {
        try { settingsDoc(JSON.parse(v), 'flag', cwd || '/'); } catch { unknown.push('inline(flag)'); }
      } else settingsFile(rel(v), 'flag', path.dirname(rel(v)));
    }
  }
  return { found, unknown };
}

const TS_RX = /^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d+Z) /;
const BUILT_RX = /engine\.create:.*\$ built for (\S+)\s*$/;
const REG_RX = /plugin\.register: (\S+) \((\w+), (\S+)\), judged by .*?: (admitted|refused|hooks module left out)\b/;
const VERDICT = { admitted: 'admitted', refused: 'refused', 'hooks module left out': 'refused' };
const LOCK_RX = /--plugin-dir copy of "([^"]+)" ignored: plugin is locked by managed settings/;
// The only vectors CC's lock speaks for: it names the "--plugin-dir copy", and CC loads
// CLAUDE_CODE_PLUGIN_DIRS through the same path ("--plugin-dir <dir> is one plugin").
const LOCKABLE = new Set(['plugin-dir', 'plugin-dirs-env']);

// The startup registration episode in a debug log's text → { complete, modules:[{name,tier,id,verdict}],
// locked:[name] } or null when no episode line at or after `sinceMs` exists yet. `locked` holds the
// names of --plugin-dir copies CC ignored as locked by managed settings at THIS start: those lines
// precede the episode header, so only lines stamped in the process's window and before it count.
function parseEpisode(text, sinceMs) {
  const lines = text.split('\n');
  const inWindow = (line) => {
    if (sinceMs === null) return true;
    const t = TS_RX.exec(line);
    return t ? Date.parse(t[1]) >= sinceMs - 2000 : false;
  };
  let start = -1;
  let names = null;
  const locked = new Set();
  for (let i = 0; i < lines.length; i++) {
    const k = LOCK_RX.exec(lines[i]);
    if (k && inWindow(lines[i])) { locked.add(k[1]); continue; }
    const b = BUILT_RX.exec(lines[i]);
    if (!b) continue;
    if (!inWindow(lines[i])) { locked.clear(); continue; }
    start = i;
    names = b[1] === 'nobody' ? [] : b[1].split(',').filter(Boolean);
    break;
  }
  if (start < 0) return null;
  const seen = new Map();
  for (let i = start + 1; i < lines.length && seen.size < names.length; i++) {
    // A later header opens a reload; its register lines must not complete this episode.
    if (BUILT_RX.test(lines[i])) break;
    const r = REG_RX.exec(lines[i]);
    if (r && names.includes(r[1]) && !seen.has(r[1])) seen.set(r[1], { name: r[1], tier: r[2], id: r[3], verdict: VERDICT[r[4]] });
  }
  return { complete: names.every((n) => seen.has(n)), listed: names, modules: [...seen.values()], locked: [...locked] };
}

function logPath(env, argv, sid) {
  const df = argv ? argValues(argv, '--debug-file') : [];
  if (df.length) return path.resolve(df[df.length - 1]);
  if (env.CLAUDE_CODE_DEBUG_LOGS_DIR && sid) return path.join(env.CLAUDE_CODE_DEBUG_LOGS_DIR, `${sid}.txt`);
  return null;
}

// CC rotated this log after the process started: the startup episode left with <sid>.1.txt, and a
// reload header in the live file would read as the episode. Unknown start time → any .1 counts.
function rotatedSince(file, sinceMs) {
  const seg = file.replace(/\.txt$/, '.1.txt');
  if (seg === file) return false;
  try { return fs.statSync(seg).mtimeMs >= (sinceMs === null ? 0 : sinceMs - 2000); } catch { return false; }
}

function readEpisode(file, sinceMs) {
  let st;
  try { st = fs.statSync(file); } catch { return { state: 'absent' }; }
  if (rotatedSince(file, sinceMs)) return { state: 'unknown:rotated' };
  if (st.size > 32 * 1024 * 1024) return { state: 'unknown:size' };
  let text;
  try { text = fs.readFileSync(file, 'utf8'); } catch { return { state: 'unknown:read' }; }
  const ep = parseEpisode(text, sinceMs);
  if (!ep) return { state: 'pending' };
  return ep.complete ? { state: 'complete', modules: ep.modules, locked: ep.locked } : { state: 'pending' };
}

// Fold the log verdict into a session result (pure: returns a new object).
function applyLog(result, log) {
  const r = { ...result, log: log.inherited ? { state: log.state, inherited: true } : { state: log.state } };
  const userMods = log.state === 'complete'
    ? log.modules.filter((m) => m.tier !== 'builtin' && m.tier !== 'prepend') : [];
  const byName = new Map(userMods.map((m) => [m.name, m]));
  // A record written before 2026-12-11 carries no `locked`: those copies stay as they were.
  const locked = new Set(log.state === 'complete' && Array.isArray(log.locked) ? log.locked : []);
  const seen = new Set();
  r.found = result.found.map((f) => {
    seen.add(f.name);
    if (log.state !== 'complete') return { ...f, state: 'unconfirmed' };
    // CC ignored this copy before registration: whatever runs under the name is the managed copy,
    // which the lane scan judges (vouched → silent; otherwise a lane name, warned there).
    if (LOCKABLE.has(f.via) && locked.has(f.name)) return { ...f, state: 'locked' };
    const m = byName.get(f.name);
    // A startup verdict cannot speak for a mod added since: absent from it is not "not loaded".
    if (!m) return { ...f, state: log.inherited ? 'unconfirmed' : 'not-loaded' };
    return { ...f, state: m.verdict };
  });
  // A module CC registered that no static source names: a vector the scan does not model, or an
  // argv source a bg spare hides. Lane-scope plugins are the lane token's, not repeated here.
  for (const m of userMods) {
    if (seen.has(m.name) || (result.lane_names || []).includes(m.name)) continue;
    r.found.push({ name: SAFE_NAME(m.name), via: `log:${SAFE_NAME(m.id)}`, state: m.verdict });
  }
  if (log.state.startsWith('unknown')) r.unknown = [...new Set([...(result.unknown || []), 'debug-log'])];
  return r;
}

function writeAtomic(file, obj) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.tmp.${process.pid}`;
  fs.writeFileSync(tmp, JSON.stringify(obj) + '\n');
  fs.renameSync(tmp, file);
}

function pruneSessions(dir, maxAgeMs = 7 * 24 * 3600e3) {
  let ents = [];
  try { ents = fs.readdirSync(dir); } catch { return; }
  const now = Date.now();
  for (const n of ents) {
    if (!/^mods-(session|proc)-[A-Za-z0-9-]+\.json$/.test(n)) continue;
    try { const p = path.join(dir, n); if (now - fs.statSync(p).mtimeMs > maxAgeMs) fs.rmSync(p, { force: true }); } catch { /* next */ }
  }
}

// The CC process across its sessions: boot id + pid + start ticks (pid and ticks each recur after
// a reboot). null when any part is unknown — then no record is read or written.
function procKey(env, ticks) {
  const pid = /^\d+$/.test(env.CLAUDE_PID || '') ? env.CLAUDE_PID : null;
  let boot = env.DHX_MODS_BOOT_ID;
  if (boot === undefined) {
    try { boot = fs.readFileSync('/proc/sys/kernel/random/boot_id', 'utf8').trim(); } catch { boot = null; }
  }
  if (!pid || ticks === null || !SESSION_ID_RX.test(boot || '')) return null;
  return { boot_id: boot, pid, cc_ticks: ticks };
}
function procFile(env, key) { return path.join(sessionDir(env), `mods-proc-${key.boot_id}-${key.pid}-${key.cc_ticks}.json`); }
function readProc(file, key) {
  let r;
  try { r = readJson(file); } catch { return null; }
  if (!r || r.boot_id !== key.boot_id || r.pid !== key.pid || r.cc_ticks !== key.cc_ticks) return null;
  return r;
}
// Merge: the first log bound and the first complete episode are never replaced. Callers bind a log
// only once it exists, so a session id that names no file (a cleared session of a process that has
// no record) can never become the process's log.
function writeProc(file, key, { log_file = null, episode = null }) {
  const cur = readProc(file, key) || { ...key, log_file: null, episode: null };
  writeAtomic(file, { ...cur, log_file: cur.log_file || log_file, episode: cur.episode || episode, checked: Math.floor(Date.now() / 1000) });
}
const recordable = (ep) => (ep.state === 'complete' ? { state: 'complete', modules: ep.modules, locked: ep.locked || [] } : null);

// The deferred pass: poll the log until the episode completes or the wait runs out, then merge.
// Only ever rewrites a result file that still names the same session and process.
function logPass(file, log, sinceMs, env, { proc = null, key = null, inherited = false } = {}) {
  const waitMs = Number(env.DHX_MODS_LOG_WAIT_MS) || 15000;
  const pollMs = Number(env.DHX_MODS_LOG_POLL_MS) || 200;
  const until = Date.now() + waitMs;
  let ep = readEpisode(log, sinceMs);
  while ((ep.state === 'pending' || ep.state === 'absent') && Date.now() < until) {
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, pollMs);
    ep = readEpisode(log, sinceMs);
  }
  if (ep.state === 'pending') ep = { state: 'unknown:incomplete' };
  if (ep.state === 'absent') ep = { state: 'absent' };
  if (proc && key && ep.state !== 'absent') {
    try { writeProc(proc, key, { log_file: log, episode: recordable(ep) }); } catch { /* the session file still lands */ }
  }
  let cur;
  try { cur = readJson(file); } catch { return; }
  writeAtomic(file, { ...applyLog(cur, inherited ? { ...ep, inherited: true } : ep), log_checked: Math.floor(Date.now() / 1000) });
}

// SessionStart entry: lane scan + session scan → per-session file + the model note.
function sessionRun(payload, configDir, env, { spawnPass = true } = {}) {
  const sid = typeof payload.session_id === 'string' && SESSION_ID_RX.test(payload.session_id) ? payload.session_id : null;
  const cwd = typeof payload.cwd === 'string' ? payload.cwd : null;
  let lane;
  try { lane = scan(configDir); } catch { lane = { found: [], unknown: ['scanner'], managed: [] }; }
  const { argv, coverage: argvCov } = readArgv(env);
  let s;
  try { s = sessionScan({ cwd, configDir, sid, env, argv }); } catch { s = { found: [], unknown: ['session-scanner'] }; }
  const ticks = ccTicks(env);
  const sinceMs = procStartMs(ticks);
  let result = {
    session_id: sid, cc_ticks: ticks, cwd, source: payload.source || null,
    found: s.found, unknown: s.unknown, lane_names: lane.found,
    coverage: { argv: argvCov }, checked: Math.floor(Date.now() / 1000),
  };
  // The process record, when an earlier SessionStart of this CC process wrote one. clear and
  // compact are never a process's first SessionStart, record or not.
  const key = procKey(env, ticks);
  const proc = key ? procFile(env, key) : null;
  const rec = proc ? readProc(proc, key) : null;
  const inherited = rec !== null || payload.source === 'clear' || payload.source === 'compact';
  const tag = (ep) => (inherited ? { ...ep, inherited: true } : ep);
  if (rec) { try { const now = new Date(); fs.utimesSync(proc, now, now); } catch { /* prune may take it */ } }
  const log = (rec && rec.log_file) || logPath(env, argv, sid);
  if (log) result.log_file = log;
  const printOnly = argv && (argv.includes('-p') || argv.includes('--print'));
  let pass = false;
  if (rec && rec.episode && rec.episode.state === 'complete') result = applyLog(result, tag(rec.episode));
  else if (!log) result = applyLog(result, { state: 'off' });
  else {
    const ep = readEpisode(log, sinceMs);
    if (ep.state === 'complete' || ep.state.startsWith('unknown')) result = applyLog(result, tag(ep));
    else if (ep.state === 'absent' && printOnly) result = applyLog(result, { state: 'off:print' });
    else { result = applyLog(result, tag({ state: 'pending' })); pass = true; }
    if (proc && ep.state !== 'absent') {
      try { writeProc(proc, key, { log_file: log, episode: recordable(ep) }); } catch { /* the session file still lands */ }
    }
  }
  if (sid) {
    const file = sessionFile(env, sid);
    try {
      writeAtomic(file, result);
      pruneSessions(path.dirname(file));
      if (pass && spawnPass) {
        const { spawn } = require('child_process');
        spawn(process.execPath, [__filename, '--log-pass', file, log, String(sinceMs === null ? '' : sinceMs),
          proc || '', key ? JSON.stringify(key) : '', inherited ? '1' : ''],
        { detached: true, stdio: 'ignore', env }).unref();
      }
    } catch { /* the note below still reaches the model */ }
  }
  return { lane, session: result, pass };
}

const VIA = { project: 'project settings', local: 'local settings', 'skills-dir': '.claude/skills',
  'add-dir': '--add-dir settings', 'plugin-dirs-env': 'CLAUDE_CODE_PLUGIN_DIRS', 'plugin-dir': '--plugin-dir',
  flag: '--settings', 'dev-mods': 'dev-mods' };
const via = (f) => `${f.name} (${VIA[f.via] || f.via})`;

function sessionNotice(r) {
  const laneNames = new Set(r.lane_names || []);
  const fs_ = (r.found || []).filter((f) => !laneNames.has(f.name));
  const pick = (st) => fs_.filter((f) => f.state === st).map(via);
  const lines = [];
  const admitted = pick('admitted');
  const unconfirmed = pick('unconfirmed');
  const refused = pick('refused');
  const notLoaded = pick('not-loaded');
  if (admitted.length) {
    lines.push(`⚠ mods: ${admitted.join(', ')} — CC LOADED this Claude Code mod for this session (in-process hook`
      + ' code that runs before the dhx guards). Treat guard decisions as possibly pre-empted until the operator reviews it.');
  }
  if (unconfirmed.length) {
    lines.push(`⚠ mods: ${unconfirmed.join(', ')} ships a Claude Code mod; whether CC loaded it is unconfirmed`
      + ' (it runs once the folder is trusted and the managed mod policy admits it). Treat guard decisions as possibly pre-empted until the operator reviews it.');
  }
  if (refused.length) lines.push(`ℹ mods: ${refused.join(', ')} ships a Claude Code mod the managed policy refused at load, or whose hooks module it left out; it would run if the policy lapsed.`);
  if (notLoaded.length) lines.push(`ℹ mods: ${notLoaded.join(', ')} ships a Claude Code mod CC did not load this session.`);
  const unk = (r.unknown || []).filter((u) => u !== 'debug-log');
  if (unk.length) lines.push(`⚠ mods:? could not read: ${unk.join(', ')} — whether they ship a mod is unknown.`);
  return lines.length ? lines.join('\n') + '\n' : '';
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
  if (args[0] === '--log-pass') {
    try {
      let key = null;
      try { key = args[5] ? JSON.parse(args[5]) : null; } catch { key = null; }
      logPass(args[1], args[2], args[3] ? Number(args[3]) : null, process.env, { proc: args[4] || null, key, inherited: args[6] === '1' });
    } catch { /* best effort */ }
    process.exit(0);
  }
  if (args[0] === '--session') {
    const configDir = args[1] || process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude');
    let payload = {};
    try { payload = JSON.parse(fs.readFileSync(0, 'utf8') || '{}') || {}; } catch { payload = {}; }
    let out = '';
    try {
      const r = sessionRun(payload, configDir, process.env);
      out = notice(r.lane) + sessionNotice(r.session);
    } catch { out = notice({ found: [], unknown: ['scanner'] }); }
    process.stdout.write(out);
    process.exit(0);
  }
  const wantNotice = args[0] === '--notice';
  const dirArg = wantNotice ? args[1] : args[0];
  const configDir = dirArg || process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude');
  let r;
  try { r = scan(configDir); } catch { r = { found: [], unknown: ['scanner'] }; }
  process.stdout.write(wantNotice ? notice(r) : JSON.stringify(r) + '\n');
}

module.exports = {
  scan, scanRoot, hasModules, notice, digestDir, managedPlugins,
  sessionScan, sessionRun, sessionNotice, parseEpisode, applyLog, argValues, logPass, sessionFile,
  procKey, procFile, readEpisode,
};
