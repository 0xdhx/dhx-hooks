#!/usr/bin/env node
// scripts/seed-shared-settings.js — seed a fresh host's ~/.ccs/shared/settings.json with this repo's settings.
//
// A new host's shared settings file is created by CCS (`ccs auth add`) nearly empty, and nothing else writes
// the dhx content: the permission deny rules, the statusLine, the dhx-guard-load-assert.sh hook entries and the
// env block. Three settings-reading probes then red `first-activation.sh deliver`'s tier (measured 2026-12-05).
// The only full copy is config/settings.json, the snapshot of DhxZ790's live file, which also carries entries
// bound to that machine. This script projects the snapshot through config/settings-seed.json (the inventory:
// every top-level key, env key and marketplace classified copy or drop; hook commands and permission rules
// filtered by pattern) and merges the result into the shared file.
//
// Operator rulings of 2026-12-11 (docs/decisions.md; reports/2026-12-11-presteer-fresh-host-prereqs-evidence/):
//   F2 the inventory decides what is copied; an unlisted snapshot key is an error, never a silent copy.
//   F3 the machine-bound integrations are dropped on every host (processWrapper, the ttsfilter Stop hook, the
//      chrome-devtools fork marketplace and its plugin, every GSD hook entry): the output is host-independent.
//   F4 the merge fills what is missing and refuses a conflict on what is required:
//      - an existing permissions.deny must equal the seed's as a set (an empty one included), else REFUSE;
//        an equal one keeps its own order;
//      - an existing statusLine or env value that differs from the seed's: REFUSE;
//      - the load-assert hook entries are added where missing, matched by event, matcher and command;
//      - every other key the target already has keeps the target's value, and is listed;
//      - nothing is written when nothing changes; otherwise the file is re-read just before writing (REFUSE if it
//        changed since it was read) and replaced atomically, its mode kept.
//   Before any of that: the active profile's settings (${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json) must
//   resolve to the shared file, the file must be a JSON object with permissions / hooks / env of the right
//   types, and the projection must pass the leak scan (no /mnt/<drive>/, .nvm/, wsl, Windows drive path, or a
//   /home/<user>/ path of another user than the inventory's `home`).
// Run it with no Claude Code session open (§ First activation step 4): a session may rewrite the file under it;
// the re-read before writing narrows that window but cannot close it.
//
// Usage: node scripts/seed-shared-settings.js           merge into ~/.ccs/shared/settings.json
//        node scripts/seed-shared-settings.js --print   print the seed (the projection) and exit
//        node scripts/seed-shared-settings.js --check   inventory coverage + leak scan only
// Exit:  0 done (or unchanged) · 1 refused or a check failed (it says which) · 2 usage
// Test seams: DHX_SEED_SNAPSHOT, DHX_SEED_INVENTORY (default: this checkout's config/ files).
// Probe: tests/probes/probe-deploy-dhx-hooks.sh [Y1]-[Y13].
//
// presteer-evidence: reports/2026-12-11-presteer-fresh-host-prereqs-evidence/presteer-release-1.json
'use strict';
const fs = require('fs');
const path = require('path');
const os = require('os');

const TAG = 'seed-shared-settings';
const ROOT = path.resolve(__dirname, '..');
const SNAPSHOT = process.env.DHX_SEED_SNAPSHOT || path.join(ROOT, 'config', 'settings.json');
const INVENTORY = process.env.DHX_SEED_INVENTORY || path.join(ROOT, 'config', 'settings-seed.json');

const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const clone = (v) => JSON.parse(JSON.stringify(v));
function deepEqual(a, b) {
  if (a === b) return true;
  if (Array.isArray(a) !== Array.isArray(b) || typeof a !== typeof b || a === null || b === null || typeof a !== 'object') return false;
  if (Array.isArray(a)) return a.length === b.length && a.every((x, i) => deepEqual(x, b[i]));
  const ka = Object.keys(a), kb = Object.keys(b);
  return ka.length === kb.length && ka.every((k) => Object.prototype.hasOwnProperty.call(b, k) && deepEqual(a[k], b[k]));
}
function readJson(file, what) {
  let raw;
  try { raw = fs.readFileSync(file, 'utf8'); } catch (e) { throw new Error(`cannot read ${what} ${file}: ${e.code || e.message}`); }
  try { return { raw, json: JSON.parse(raw) }; } catch (e) { throw new Error(`${what} ${file} is not valid JSON: ${e.message}`); }
}

// ── The projection: snapshot × inventory → seed, plus every unclassified entry as an error ───────────────
function project(snap, inv) {
  const errors = [];
  const seed = {};
  const keys = inv.keys || {}, envMap = inv.env || {}, mkts = inv.marketplaces || {};
  const healOwned = new Set(inv.heal_owned_marketplaces || []);
  const hookCopy = (inv.hook_commands || {}).copy || [], hookDrop = (inv.hook_commands || {}).drop || [];
  const permDrops = inv.permission_drops || [];
  for (const k of Object.keys(keys)) if (!(k in snap)) errors.push(`inventory lists key "${k}", which the snapshot no longer has`);
  for (const k of Object.keys(envMap)) if (!isObj(snap.env) || !(k in snap.env)) errors.push(`inventory lists env "${k}", which the snapshot no longer has`);
  for (const k of Object.keys(snap)) {
    const cls = keys[k];
    if (cls !== 'copy' && cls !== 'drop') { errors.push(`snapshot key "${k}" is not classified copy or drop in the inventory`); continue; }
    if (cls === 'drop') continue;
    const v = snap[k];
    if (k === 'env' && isObj(v)) {
      seed.env = {};
      for (const [e, ev] of Object.entries(v)) {
        const c = envMap[e];
        if (c !== 'copy' && c !== 'drop') errors.push(`snapshot env "${e}" is not classified copy or drop in the inventory`);
        else if (c === 'copy') seed.env[e] = clone(ev);
      }
    } else if (k === 'extraKnownMarketplaces' && isObj(v)) {
      seed[k] = {};
      for (const [m, mv] of Object.entries(v)) {
        const c = mkts[m];
        if (c !== 'copy' && c !== 'drop') errors.push(`snapshot marketplace "${m}" is not classified copy or drop in the inventory`);
        else if (c === 'copy') seed[k][m] = clone(mv);
      }
    } else if (k === 'enabledPlugins' && isObj(v)) {
      seed[k] = {};
      for (const [p, pv] of Object.entries(v)) {
        const m = p.includes('@') ? p.slice(p.lastIndexOf('@') + 1) : '';
        if (mkts[m] === 'drop' && !healOwned.has(m)) continue;   // a dropped marketplace takes its plugins
        seed[k][p] = clone(pv);
      }
    } else if (k === 'hooks' && isObj(v)) {
      seed.hooks = {};
      for (const [ev, groups] of Object.entries(v)) {
        const kept = [];
        for (const g of Array.isArray(groups) ? groups : []) {
          const hs = [];
          for (const h of Array.isArray(g.hooks) ? g.hooks : []) {
            const cmd = String(h.command || '');
            const c = hookCopy.some((s) => cmd.includes(s)), d = hookDrop.some((s) => cmd.includes(s));
            if (c === d) errors.push(`snapshot ${ev} hook command matches ${c ? 'both copy and drop' : 'no'} pattern in the inventory: ${cmd.slice(0, 120)}`);
            else if (c) hs.push(clone(h));
          }
          if (hs.length) kept.push({ ...clone(g), hooks: hs });
        }
        if (kept.length) seed.hooks[ev] = kept;
      }
    } else if (k === 'permissions' && isObj(v)) {
      seed.permissions = {};
      for (const [pk, pv] of Object.entries(v)) {
        seed.permissions[pk] = Array.isArray(pv) ? pv.filter((r) => !permDrops.some((s) => String(r).includes(s))) : clone(pv);
      }
    } else {
      seed[k] = clone(v);
    }
  }
  return { seed, errors };
}

// ── The leak scan: no string in the seed may name another machine's paths ─────────────────────────────────
function leaks(seed, inv) {
  const homeUser = path.basename(String(inv.home || ''));
  const found = [];
  const rules = [
    [/\/mnt\/[a-z]\//i, 'a /mnt/<drive>/ path'],
    [/\.nvm\//, 'a pinned .nvm/ path'],
    [/\bwsl\b/i, 'a wsl reference'],
    [/\b[A-Za-z]:\\/, 'a Windows drive path'],
  ];
  (function walk(v, at) {
    if (typeof v === 'string') {
      for (const [rx, what] of rules) if (rx.test(v)) found.push(`${at}: ${what}: ${v.slice(0, 100)}`);
      for (const m of v.matchAll(/\/home\/([^/\s"'()]+)/g)) if (m[1] !== homeUser) found.push(`${at}: another user's home (/home/${m[1]}): ${v.slice(0, 100)}`);
    } else if (Array.isArray(v)) v.forEach((x, i) => walk(x, `${at}[${i}]`));
    else if (isObj(v)) for (const [k, x] of Object.entries(v)) { walk(k, `${at}{key}`); walk(x, at ? `${at}.${k}` : k); }
  })(seed, '');
  return found;
}

// ── The merge (ruling F4) ─────────────────────────────────────────────────────────────────────────────────
function merge(target, seed) {
  const out = clone(target), filled = [], kept = [], refusals = [];
  // permissions.deny: exact set equality or refuse.
  const sDeny = (seed.permissions || {}).deny;
  if (Array.isArray(sDeny)) {
    out.permissions = out.permissions || {};
    if (!('deny' in out.permissions)) { out.permissions.deny = clone(sDeny); filled.push('permissions.deny'); }
    else {
      const t = new Set(out.permissions.deny), s = new Set(sDeny);
      const missing = [...s].filter((x) => !t.has(x)), extra = [...t].filter((x) => !s.has(x));
      if (missing.length || extra.length) refusals.push(`permissions.deny differs from the seed's (${missing.length} missing${missing.length ? ': ' + missing.slice(0, 3).join(', ') : ''}; ${extra.length} extra${extra.length ? ': ' + extra.slice(0, 3).join(', ') : ''}). Reconcile it by hand, then re-run`);
    }
  }
  // statusLine: required, must match.
  if ('statusLine' in seed) {
    if (!('statusLine' in out)) { out.statusLine = clone(seed.statusLine); filled.push('statusLine'); }
    else if (!deepEqual(out.statusLine, seed.statusLine)) refusals.push(`statusLine differs from the seed's (target: ${JSON.stringify(out.statusLine).slice(0, 100)})`);
  }
  // env: every seeded variable required; a differing value refuses.
  if (isObj(seed.env)) {
    out.env = out.env || {};
    for (const [k, v] of Object.entries(seed.env)) {
      if (!(k in out.env)) { out.env[k] = v; filled.push(`env.${k}`); }
      else if (out.env[k] !== v) refusals.push(`env.${k} is ${JSON.stringify(out.env[k])}, the seed's is ${JSON.stringify(v)}`);
    }
  }
  // hooks: add each seeded command where no group of that event and matcher already runs it.
  if (isObj(seed.hooks)) {
    out.hooks = out.hooks || {};
    for (const [ev, groups] of Object.entries(seed.hooks)) {
      const tg = Array.isArray(out.hooks[ev]) ? out.hooks[ev] : (out.hooks[ev] = []);
      for (const g of groups) {
        const missing = g.hooks.filter((h) => !tg.some((x) => x.matcher === g.matcher && (x.hooks || []).some((y) => y.command === h.command)));
        if (missing.length) { tg.push({ ...clone(g), hooks: clone(missing) }); filled.push(`hooks.${ev}${g.matcher !== undefined ? `[${g.matcher}]` : ''}`); }
      }
    }
  }
  // everything else: fill what is absent; keep and list what differs.
  const handled = new Set(['statusLine', 'env', 'hooks']);
  (function fill(o, s, at) {
    for (const [k, v] of Object.entries(s)) {
      const p = at ? `${at}.${k}` : k;
      if (!at && handled.has(k)) continue;
      if (p === 'permissions.deny') continue;
      if (!(k in o)) { o[k] = clone(v); filled.push(p); }
      else if (isObj(o[k]) && isObj(v)) fill(o[k], v, p);
      else if (!deepEqual(o[k], v)) kept.push(p);
    }
  })(out, seed, '');
  return { out, filled, kept, refusals };
}

function checkShape(t) {
  const bad = [];
  if (!isObj(t)) return ['the file is not a JSON object'];
  if ('permissions' in t && !isObj(t.permissions)) bad.push('permissions is not an object');
  if (isObj(t.permissions) && 'deny' in t.permissions && !(Array.isArray(t.permissions.deny) && t.permissions.deny.every((x) => typeof x === 'string'))) bad.push('permissions.deny is not an array of strings');
  if ('hooks' in t && !isObj(t.hooks)) bad.push('hooks is not an object');
  if (isObj(t.hooks) && Object.values(t.hooks).some((g) => !Array.isArray(g))) bad.push('a hooks event is not an array');
  if ('env' in t && !isObj(t.env)) bad.push('env is not an object');
  if ('statusLine' in t && !isObj(t.statusLine)) bad.push('statusLine is not an object');
  return bad;
}

function main(argv) {
  const mode = argv[0] || 'merge';
  if (!['merge', '--print', '--check'].includes(mode) || argv.length > 1) { console.error(`usage: ${TAG}.js [--print|--check]`); return 2; }
  let snap, inv;
  try { snap = readJson(SNAPSHOT, 'snapshot').json; inv = readJson(INVENTORY, 'inventory').json; }
  catch (e) { console.error(`${TAG}: ${e.message}`); return 1; }
  const { seed, errors } = project(snap, inv);
  const leak = leaks(seed, inv);
  if (errors.length || leak.length) {
    console.error(`${TAG}: REFUSED — the inventory does not cover the snapshot, or the seed would carry another machine's paths:`);
    for (const e of errors) console.error(`  - unclassified: ${e}`);
    for (const l of leak) console.error(`  - leak: ${l}`);
    console.error(`  Classify the entry in ${path.relative(process.cwd(), INVENTORY) || INVENTORY} (copy or drop), or add a drop rule, then re-run.`);
    return 1;
  }
  if (mode === '--print') { process.stdout.write(JSON.stringify(seed, null, 2) + '\n'); return 0; }
  if (mode === '--check') { console.log(`${TAG}: inventory covers the snapshot; no leaks (${Object.keys(seed).length} keys seeded)`); return 0; }

  const home = process.env.HOME || os.homedir();
  const shared = path.join(home, '.ccs', 'shared', 'settings.json');
  const active = path.join(process.env.CLAUDE_CONFIG_DIR || path.join(home, '.claude'), 'settings.json');
  let target;
  try { target = fs.realpathSync(shared); } catch { console.error(`${TAG}: REFUSED — ${shared} does not exist. CCS creates it (ccs auth add <id>, then a first launch); run that first.`); return 1; }
  let activeReal = '';
  try { activeReal = fs.realpathSync(active); } catch { /* reported below */ }
  if (activeReal !== target) { console.error(`${TAG}: REFUSED — the active profile's settings (${active}) resolve to ${activeReal || 'nothing'}, not the shared file ${target}. Fix the CCS link (/dhx:sym) first.`); return 1; }
  let raw, cur;
  try { ({ raw, json: cur } = readJson(target, 'settings file')); } catch (e) { console.error(`${TAG}: REFUSED — ${e.message}`); return 1; }
  const shape = checkShape(cur);
  if (shape.length) { console.error(`${TAG}: REFUSED — ${target}: ${shape.join('; ')}`); return 1; }
  const { out, filled, kept, refusals } = merge(cur, seed);
  if (refusals.length) {
    console.error(`${TAG}: REFUSED — ${target} was left as it is:`);
    for (const r of refusals) console.error(`  - ${r}`);
    return 1;
  }
  const keptNote = kept.length ? `; kept the target's value for ${kept.length}: ${kept.join(', ')}` : '';
  if (deepEqual(out, cur)) { console.log(`${TAG}: ${target} already carries the seed — unchanged${keptNote}`); return 0; }
  const body = JSON.stringify(out, null, 2) + '\n';
  JSON.parse(body);   // the candidate must parse before it can replace anything
  if (fs.readFileSync(target, 'utf8') !== raw) { console.error(`${TAG}: REFUSED — ${target} changed while it was being merged (a session writing settings?). Close sessions and re-run.`); return 1; }
  const mode0 = fs.statSync(target).mode & 0o7777;
  const tmp = path.join(path.dirname(target), `.${path.basename(target)}.seed-${process.pid}`);
  try {
    fs.writeFileSync(tmp, body, { mode: mode0 });
    fs.chmodSync(tmp, mode0);
    fs.renameSync(tmp, target);
  } catch (e) { try { fs.unlinkSync(tmp); } catch { /* gone */ } console.error(`${TAG}: write failed: ${e.message}`); return 1; }
  console.log(`${TAG}: ${target}: filled ${filled.length} (${filled.join(', ')})${keptNote}`);
  return 0;
}

if (require.main === module) process.exit(main(process.argv.slice(2)));
module.exports = { project, leaks, merge, checkShape };
