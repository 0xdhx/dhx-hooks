#!/usr/bin/env node
// SAFE_FOR_LIVE: yes  (reads two committed files, config/managed-settings.d/70-dhx-deny-rules.json and
//   config/settings.json; spawns dhx/dhx-key-read-guard.js on synthetic Bash PreToolUse payloads with
//   DHX_DENY_SETTINGS at a mkdtemp `{}` file, DHX_DENY_MANAGED_DIR at a mkdtemp managed root and
//   DHX_KEY_GUARD_CONFIG at a mkdtemp empty key config, CLAUDE_PROJECT_DIR dropped; the hook never runs
//   the command; requires scripts/lib/mod-policy.js and calls it on mkdtemp roots only. Never reads
//   /etc/claude-code or the live settings chain)
//
// probe-managed-deny-floor.js
//
// 1. Invariant: the managed-settings drop-in config/managed-settings.d/70-dhx-deny-rules.json is a
//    FLOOR copy of the user-level deny list (operator ruling 2026-11-17, "the managed copy is a floor,
//    not a move"):
//    A. it is a JSON object whose only key is `permissions`, whose only key is `deny`, an array of
//       distinct strings — nothing else reaches the policy tier through it (no allow, no defaultMode);
//    B. its rule SET equals config/settings.json's `permissions.deny` (the committed snapshot of
//       ~/.ccs/shared/settings.json). A rule added to or narrowed in the user list without the drop-in
//       (or the reverse) reds here, naming each rule on one side only;
//    C. with the user settings file reduced to `{}` (what CCS 8.11.0 seeds when ~/.claude/settings.json
//       is missing at a `ccs <profile>` launch — cross-repo docs/research/
//       2026-11-17-ccs-settings-chain-measurements.md § 4), the deny re-evaluator in
//       dhx-key-read-guard.js still refuses the drop-in's Bash rules, wrapped and plain, naming the
//       drop-in; with the drop-in absent the same commands are allowed (negative control: the floor is
//       what refused them);
//    D. adding the drop-in changes neither the mod policy state nor the merged managed enabledPlugins /
//       extraKnownMarketplaces that scripts/lib/mod-policy.js reports (brief item 3).
//    E. (2026-12-15) the committed floor alone refuses every agy / gemini launch spelling in a fixed
//       table (bare, wrappers, bash -c / sh -c / eval bodies, the two exact agy path spellings),
//       naming the rule and the drop-in, and leaves the sanctioned driver, gemini-review and plain
//       mentions of the names running; with no floor the bare launch is allowed (negative control).
//       The table is fixed text, so a rule deleted from BOTH committed lists still reds here.
//       Residuals, by design: $HOME/.local/bin/agy, `./agy` after a cd, a name assembled from
//       variables, and a script file the agent writes and runs.
//    What this does NOT prove: that Claude Code itself enforces `permissions.deny` from a
//    managed-settings.d drop-in. That needs root and is the operator's post-install check
//    (docs/decisions.md 2026-11-17 managed deny floor row).
// 2. Backs: docs/decisions.md 2026-11-17 managed deny floor row and 2026-12-15 agy/gemini deny row;
//    HP-070 (managed read order).
/*
presteer-evidence: reports/2026-12-15-presteer-agy-deny-evidence/presteer-release-1.json
*/
// 3. Run: node tests/probes/probe-managed-deny-floor.js
'use strict';

const { spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));
const _T10000 = scaled(10000); // per-hook-call backstop

const REPO = path.resolve(__dirname, '..', '..');
const DROPIN_NAME = '70-dhx-deny-rules.json';
const DROPIN = path.join(REPO, 'config', 'managed-settings.d', DROPIN_NAME);
const SNAPSHOT = path.join(REPO, 'config', 'settings.json');
const HOOK = process.env.DHX_KEY_GUARD_HOOK || path.join(REPO, 'dhx', 'dhx-key-read-guard.js');
const { fileTier, managedDoc } = require(path.join(REPO, 'scripts', 'lib', 'mod-policy.js'));

let pass = 0;
let fail = 0;
function check(label, ok, detail = '') {
  if (ok) { pass++; console.log(`OK   ${label}`); } else { fail++; console.log(`FAIL ${label}${detail ? ` — ${detail}` : ''}`); }
}

let tmp;
try {
  tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-managed-deny-floor-'));
} catch (e) {
  console.log(`FAIL fixture setup: mkdtemp — ${e.message}`);
  process.exit(1);
}

try {
  // ---- A. shape ----
  let drop = null;
  try { drop = JSON.parse(fs.readFileSync(DROPIN, 'utf8')); } catch (e) { check('A1 drop-in parses as JSON', false, e.message); }
  if (drop !== null) {
    const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
    check('A1 drop-in is a JSON object', isObj(drop));
    check('A2 its only top-level key is permissions', isObj(drop) && JSON.stringify(Object.keys(drop)) === '["permissions"]',
      isObj(drop) ? `keys: ${Object.keys(drop).join(', ')}` : '');
    const perms = isObj(drop) ? drop.permissions : undefined;
    check('A3 permissions holds only deny', isObj(perms) && JSON.stringify(Object.keys(perms)) === '["deny"]',
      isObj(perms) ? `keys: ${Object.keys(perms).join(', ')}` : '');
    const deny = isObj(perms) ? perms.deny : undefined;
    check('A4 deny is a non-empty array of strings', Array.isArray(deny) && deny.length > 0 && deny.every((r) => typeof r === 'string'));
    check('A5 deny has no duplicates', Array.isArray(deny) && new Set(deny).size === deny.length);

    // ---- B. set equality with the committed user-level list ----
    let snap = null;
    try { snap = JSON.parse(fs.readFileSync(SNAPSHOT, 'utf8')); } catch (e) { check('B0 config/settings.json parses', false, e.message); }
    const user = snap && snap.permissions && Array.isArray(snap.permissions.deny) ? snap.permissions.deny : null;
    check('B0 config/settings.json carries a permissions.deny array', Array.isArray(user));
    if (Array.isArray(deny) && Array.isArray(user)) {
      const d = new Set(deny);
      const u = new Set(user);
      const onlyDrop = [...d].filter((r) => !u.has(r));
      const onlyUser = [...u].filter((r) => !d.has(r));
      check('B1 every user-level rule is in the floor', onlyUser.length === 0, `missing from the drop-in: ${onlyUser.join(' · ')}`);
      check('B2 the floor holds no rule the user list lacks', onlyDrop.length === 0, `only in the drop-in: ${onlyDrop.join(' · ')}`);
    }
  }

  // ---- C. the floor reaches the deny re-evaluator with an emptied user file ----
  const empty = path.join(tmp, 'settings-empty.json');
  fs.writeFileSync(empty, '{}\n');
  const keyCfg = path.join(tmp, 'key-read-guard.json');
  fs.writeFileSync(keyCfg, JSON.stringify({ ssh_configs: [], extra_key_basenames: [] }));
  const withFloor = path.join(tmp, 'managed-floor');
  fs.mkdirSync(path.join(withFloor, 'managed-settings.d'), { recursive: true });
  fs.copyFileSync(DROPIN, path.join(withFloor, 'managed-settings.d', DROPIN_NAME));
  const noFloor = path.join(tmp, 'managed-none');
  fs.mkdirSync(noFloor);

  function run(command, managed) {
    const env = { ...process.env, DHX_KEY_GUARD_CONFIG: keyCfg, DHX_DENY_SETTINGS: empty,
      DHX_DENY_MANAGED_DIR: managed, DHX_NODE_COMPILE_CACHE: path.join(tmp, 'compile-cache') };
    delete env.CLAUDE_PROJECT_DIR;
    const r = spawnSync(process.execPath, [HOOK], {
      input: JSON.stringify({ tool_name: 'Bash', permission_mode: 'bypassPermissions', cwd: tmp, tool_input: { command } }),
      env, encoding: 'utf8', timeout: _T10000,
    });
    return { got: r.status === 2 ? 'block' : r.status === 0 ? 'allow' : `status-${r.status}`, stderr: r.stderr || '' };
  }
  const cells = [
    ['C1 wrapped force-push', "bash -c 'git push --force origin main'"],
    ['C2 plain GSD installer', 'npx @opengsd/gsd-core@latest --claude --global'],
    ['C3 wrapped mkfs', "sh -c 'mkfs -t ext4 img'"],
  ];
  for (const [label, cmd] of cells) {
    const a = run(cmd, withFloor);
    check(`${label}: refused by the floor alone, naming ${DROPIN_NAME}`,
      a.got === 'block' && /Deny-rule guard:/.test(a.stderr) && a.stderr.includes(DROPIN_NAME),
      `got ${a.got}: ${a.stderr.slice(0, 200)}`);
    const b = run(cmd, noFloor);
    check(`${label}: allowed with no floor (negative control)`, b.got === 'allow', `got ${b.got}: ${b.stderr.slice(0, 200)}`);
  }

  // ---- E. the agy/gemini launch table, against the COMMITTED floor (2026-12-15) ----
  // A fixed command list, never derived from the rules: a deleted or narrowed rule reds its rows
  // here even when the user list loses it too (B passes on two equal lists). Commands are fed to
  // the guard as text and never run.
  const LAUNCH = [
    ['agy -p hi', 'agy:*'], ['agy', 'agy:*'], ['agy models', 'agy:*'],
    ['env agy -p hi', 'agy:*'], ['timeout 60 agy -p hi', 'agy:*'], ['nohup agy -p hi &', 'agy:*'],
    ['command agy -p hi', 'agy:*'], ['echo hi | xargs agy -p', 'agy:*'],
    ["bash -c 'agy -p hi'", 'agy:*'], ["sh -c 'agy models'", 'agy:*'], ["eval 'agy -p hi'", 'agy:*'],
    ['/home/dhx/.local/bin/agy -p hi', '/home/dhx/.local/bin/agy:*'], ['/home/dhx/.local/bin/agy', '/home/dhx/.local/bin/agy:*'],
    ["bash -c '/home/dhx/.local/bin/agy -p x'", '/home/dhx/.local/bin/agy:*'],
    ['~/.local/bin/agy -p hi', '~/.local/bin/agy:*'], ['~/.local/bin/agy', '~/.local/bin/agy:*'],
    ["sh -c '~/.local/bin/agy -p x'", '~/.local/bin/agy:*'],
    ['gemini -p hi', 'gemini:*'], ['gemini', 'gemini:*'], ["bash -c 'gemini -p hi'", 'gemini:*'],
  ];
  for (const [cmd, rule] of LAUNCH) {
    const a = run(cmd, withFloor);
    check(`E refused by the floor: ${cmd} (Bash(${rule}))`,
      a.got === 'block' && a.stderr.includes(`\`Bash(${rule})\``) && a.stderr.includes(DROPIN_NAME),
      `got ${a.got}: ${a.stderr.slice(0, 200)}`);
  }
  const STILL_RUNS = [
    '~/.claude/dhx-tools/agy-tmux-review --input x --out y', 'gemini-review --help', 'rg agy docs/',
    "git commit -m 'agy notes'", 'ls ~/.gemini/antigravity-cli/log/', 'ls -la ~/.local/bin/agy',
    'sha256sum /home/dhx/.local/bin/agy',
  ];
  for (const cmd of STILL_RUNS) {
    const a = run(cmd, withFloor);
    check(`E still runs under the floor: ${cmd}`, a.got === 'allow' && a.stderr === '', `got ${a.got}: ${a.stderr.slice(0, 200)}`);
  }
  const ctl = run('agy -p hi', noFloor);
  check('E0 agy -p hi allowed with no floor (negative control: the floor is what refused it)', ctl.got === 'allow',
    `got ${ctl.got}: ${ctl.stderr.slice(0, 200)}`);

  // ---- D. mod-policy reads the same with and without the drop-in ----
  const ON = { pluginConfigs: { 'cc-plugin-sec-default@builtin': { options: { allowManagedModsOnly: true } } } };
  const mkRoot = (name, withDrop) => {
    const root = path.join(tmp, name);
    const dd = path.join(root, 'managed-settings.d');
    fs.mkdirSync(dd, { recursive: true });
    fs.writeFileSync(path.join(root, 'managed-settings.json'), JSON.stringify(ON));
    for (const n of fs.readdirSync(path.join(REPO, 'config', 'managed-settings.d'))) {
      if (n === DROPIN_NAME && !withDrop) continue;
      fs.copyFileSync(path.join(REPO, 'config', 'managed-settings.d', n), path.join(dd, n));
    }
    return root;
  };
  const rA = mkRoot('root-without', false);
  const rB = mkRoot('root-with', true);
  const sA = fileTier(rA).state;
  const sB = fileTier(rB).state;
  check('D1 mod policy reads on with the floor installed beside every repo drop-in', sB === 'on', `state ${sB}`);
  check('D2 the floor does not change the mod policy state', sA === sB, `${sA} → ${sB}`);
  const pick = (m) => JSON.stringify({ e: m.enabledPlugins || null, k: m.extraKnownMarketplaces || null });
  const mA = managedDoc(rA);
  const mB = managedDoc(rB);
  check('D3 merged managed enabledPlugins / marketplaces unchanged by the floor',
    mA.error === null && mB.error === null && pick(mA.merged) === pick(mB.merged), `errors ${mA.error}/${mB.error}`);
} catch (e) {
  check('probe body', false, e && e.stack ? e.stack.split('\n').slice(0, 3).join(' | ') : String(e));
} finally {
  try { fs.rmSync(tmp, { recursive: true, force: true }); } catch { /* best effort */ }
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
