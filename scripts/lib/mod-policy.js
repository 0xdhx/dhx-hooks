#!/usr/bin/env node
'use strict';
// mod-policy.js — is the managed mod policy (allowManagedModsOnly) in force on this machine?
//
// Since 2026-10-01 a root-owned /etc/claude-code/managed-settings.json sets
// pluginConfigs["cc-plugin-sec-default@builtin"].options.allowManagedModsOnly = true, which
// makes CC refuse user-tier mods at plugin.register (measured: reports/2026-10-01-mod-
// prevention-probe/). Mod pilots need it moved aside (`sudo mv …{,.off}`), and nothing else
// notices a forgotten restore: mods-scan.js reads `ok` either way when no enabled plugin ships
// `modules`. This lib answers the one question the status line asks, every render.
//
// Usage:
//   node mod-policy.js [<config_dir>]   prints {"state":"…","files":[…],"windows":"…"}
// <config_dir> defaults to $CLAUDE_CONFIG_DIR, then ~/.claude. The CLI also checks the Windows
// managed root live; the status line does not (see WINDOWS below). Exit 0 always.
//
// WHAT CC 2.1.287 READS (static read of the binary, `rg -a`, 2026-10-02; docs/decisions.md row
// "Mod policy lapse check"):
//   - root /etc/claude-code (`Vy()`; the CLAUDE_CODE_MANAGED_SETTINGS_PATH override is stubbed
//     out in this build: `function b9r(){return}`).
//   - managed-settings.json, then managed-settings.d/* whose name ends `.json` and does not start
//     with `.` (files or symlinks: `B8`/`uns`), in JS .sort() order — `10-x` sorts before `9-x`.
//   - deep-merged, later document wins (`e.merged=D$(e.merged,r,uV)`); arrays concat-unique.
//   - a document that does not parse to a JSON object contributes nothing ("none of its settings
//     are in effect", flagged startupFatal — CC may refuse to start at all).
//   - the option test is `r!==void 0&&r!==!1`. This lib is STRICTER (=== true): any value CC
//     would also accept but this rejects shows as a false alarm, never a false "on".
//   - tiers: remote ($CLAUDE_CONFIG_DIR/remote-settings.json, per lane) > MDM > file; the highest
//     tier with content wins outright. On WSL with wslInheritsWindowsSettings, the folder
//     /mnt/c/Program Files/ClaudeCode replaces /etc/claude-code as the file tier.
//
// STATES (one string; the wrapper's modPolicyToken() renders each):
//   on                  merged option === true (silent)
//   restart             on, but the BASE file (managed-settings.json, where the policy option
//                       lives) changed after this CC process started. Whether a running session
//                       re-applies a restored option to mods it already loaded is unmeasured, so
//                       it says restart. Drop-ins do not arm it: adding or removing one reaches a
//                       running session within ~2s (plugin hooks reload, a late mod gets its
//                       session.start), measured 2026-10-03 (decisions "Managed mods adopted").
//   off:aside           not on, base file absent, managed-settings.json.off present
//   off:absent          not on, base file absent
//   off:option:<file>   files parse, option not true; <file> last set it ('' when none did)
//   ?:parse:<file>      a source does not parse to an object (CC drops it, may refuse to start)
//   ?:remote            this lane's remote cache has content and does not itself set it true
//   ?:windows           the Windows managed root exists (caller-supplied; it may outrank /etc)
//   ?:read              the root could not be read (EACCES, a directory where a file belongs)
//
// NOT SEEN, by construction: whether CC's SCHEMA accepts the file (a schema failure nulls a
// document that JSON.parse accepts), HKLM policy (needs reg.exe), and whether CC trusts a
// non-empty remote cache (it is verified at runtime; non-empty only ever yields `?`).
// Also NOT SEEN: a document CC fails to APPLY. Since 2.1.326 CC rolls such a document back and
// carries on with the next (HP-070, 2026-11-18); here it is still merged. Which contents throw is
// not identified, so this cannot be modelled yet.
//
// WINDOWS: a stat on /mnt/c goes over 9p (0.3 ms measured 2026-10-02) and can stall, so the
// status line never touches it. dhx-health-check.sh records `mod_policy_windows` in health.json
// at session start and the wrapper passes it in as `windows`.
const fs = require('fs');
const os = require('os');
const path = require('path');

const BUILTIN = 'cc-plugin-sec-default@builtin';
const OPTION_PATH = ['pluginConfigs', BUILTIN, 'options', 'allowManagedModsOnly'];
const LINUX_ROOT = '/etc/claude-code';
const WINDOWS_ROOT = '/mnt/c/Program Files/ClaudeCode';

// Test seam, honoured only as a path: probes plant fixtures under mkdtemp and never read /etc.
function policyRoot() {
  return process.env.DHX_MOD_POLICY_ROOT || LINUX_ROOT;
}

const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);

// absent | read | parse | {value}
function readDoc(p) {
  let text;
  try { text = fs.readFileSync(p, 'utf8'); } catch (e) {
    return (e && (e.code === 'ENOENT' || e.code === 'ENOTDIR')) ? 'absent' : 'read';
  }
  try {
    const v = JSON.parse(text);
    return isObj(v) ? { value: v } : 'parse';
  } catch { return 'parse'; }
}

// Deep merge, later wins: objects recurse, arrays concat-unique, anything else replaces.
function merge(a, b) {
  if (isObj(a) && isObj(b)) {
    const out = { ...a };
    for (const [k, v] of Object.entries(b)) out[k] = k in out ? merge(out[k], v) : v;
    return out;
  }
  if (Array.isArray(a) && Array.isArray(b)) return [...new Set([...a, ...b])];
  return b;
}

const at = (doc, keys) => keys.reduce((o, k) => (isObj(o) ? o[k] : undefined), doc);

function ctimeMs(p) {
  try { return fs.statSync(p).ctimeMs; } catch { return null; }
}

// Evaluate the file tier under `root`. Returns { state, files } where files are the sources read.
function fileTier(root) {
  const base = path.join(root, 'managed-settings.json');
  const dropDir = path.join(root, 'managed-settings.d');
  let names = [];
  try {
    names = fs.readdirSync(dropDir, { withFileTypes: true })
      .filter((d) => (d.isFile() || d.isSymbolicLink()) && d.name.endsWith('.json') && !d.name.startsWith('.'))
      .map((d) => d.name).sort();
  } catch (e) {
    if (!(e && (e.code === 'ENOENT' || e.code === 'ENOTDIR'))) return { state: '?:read', files: [] };
  }
  const sources = [{ name: 'managed-settings.json', p: base }, ...names.map((n) => ({ name: n, p: path.join(dropDir, n) }))];
  let merged = {};
  let setter = '';
  let baseAbsent = false;
  const files = [];
  for (const s of sources) {
    const d = readDoc(s.p);
    if (d === 'absent') { if (s.p === base) baseAbsent = true; continue; }
    if (d === 'read') return { state: '?:read', files };
    if (d === 'parse') return { state: `?:parse:${s.name}`, files };
    files.push(s.p);
    if (at(d.value, OPTION_PATH) !== undefined) setter = s.name;
    merged = merge(merged, d.value);
  }
  if (at(merged, OPTION_PATH) === true) return { state: 'on', files };
  if (baseAbsent) {
    return { state: fs.existsSync(`${base}.off`) ? 'off:aside' : 'off:absent', files };
  }
  return { state: `off:option:${setter}`, files };
}

// The merged managed document of the file tier, in the same HP-070 read order fileTier uses —
// for readers that need more than the policy option (mods-scan.js reads the managed
// enabledPlugins and extraKnownMarketplaces from it). { merged, error } where error is
// 'read' | 'parse:<file>' | null; on error `merged` holds what was read before it.
function managedDoc(root = policyRoot()) {
  const dropDir = path.join(root, 'managed-settings.d');
  let names = [];
  try {
    names = fs.readdirSync(dropDir, { withFileTypes: true })
      .filter((d) => (d.isFile() || d.isSymbolicLink()) && d.name.endsWith('.json') && !d.name.startsWith('.'))
      .map((d) => d.name).sort();
  } catch (e) {
    if (!(e && (e.code === 'ENOENT' || e.code === 'ENOTDIR'))) return { merged: {}, error: 'read' };
  }
  let merged = {};
  for (const n of ['managed-settings.json', ...names.map((x) => path.join('managed-settings.d', x))]) {
    const d = readDoc(path.join(root, n));
    if (d === 'absent') continue;
    if (d === 'read') return { merged, error: 'read' };
    if (d === 'parse') return { merged, error: `parse:${path.basename(n)}` };
    merged = merge(merged, d.value);
  }
  return { merged, error: null };
}

// The whole answer. `configDir` locates this lane's remote cache; `windows` is 'present' when
// the caller knows the Windows managed root exists; `procStartMs` (epoch ms, or null) arms the
// restart hint, with `skewMs` of slack for the wall-clock steps WSL takes.
function policyState({ root = policyRoot(), configDir, windows, procStartMs = null, skewMs = 0 } = {}) {
  if (configDir) {
    const r = readDoc(path.join(configDir, 'remote-settings.json'));
    if (r !== 'absent') {
      if (r === 'read' || r === 'parse') return '?:remote';
      if (Object.keys(r.value).length > 0) return at(r.value, OPTION_PATH) === true ? 'on' : '?:remote';
    }
  }
  if (windows === 'present') return '?:windows';
  const { state, files } = fileTier(root);
  if (state === 'on' && Number.isFinite(procStartMs)) {
    const base = path.join(root, 'managed-settings.json');
    const changed = files.includes(base) ? ctimeMs(base) : null;
    if (Number.isFinite(changed) && changed > procStartMs + skewMs) return 'restart';
  }
  return state;
}

if (require.main === module) {
  const configDir = process.argv[2] || process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude');
  let out;
  try {
    const windows = fs.existsSync(WINDOWS_ROOT) ? 'present' : 'absent';
    const root = policyRoot();
    out = { state: policyState({ root, configDir, windows }), root, files: fileTier(root).files, windows };
  } catch (e) { out = { state: '?:read', error: String(e && e.message) }; }
  process.stdout.write(JSON.stringify(out) + '\n');
}

module.exports = { policyState, fileTier, managedDoc, policyRoot, merge, BUILTIN, LINUX_ROOT, WINDOWS_ROOT };
