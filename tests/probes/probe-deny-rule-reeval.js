#!/usr/bin/env node
// SAFE_FOR_LIVE: yes  (spawns dhx/dhx-key-read-guard.js on synthetic PreToolUse payloads with
//   DHX_DENY_SETTINGS pointed at a mkdtemp fixture settings.json and DHX_KEY_GUARD_CONFIG at a
//   mkdtemp empty key config; the hook reads only those fixtures and never runs the command. The
//   inventory section READS the live settings.json once (never writes it) to copy its Bash rules
//   into a mkdtemp fixture; every cell pins DHX_DENY_MANAGED_DIR to a fixture dir and drops
//   CLAUDE_PROJECT_DIR unless it names a fixture, and DHX_NODE_COMPILE_CACHE to the mkdtemp dir
//   (the host's compile cache never lands in ~/.cache); the settings-source section builds throwaway
//   git repos / a linked worktree / a bare clone inside the same mkdtemp dir)
// SUITE_TIMEOUT: 90  (~250 cells x 2 permission modes, each spawning the real hook: 11 s alone,
//   30 s under the commit tier's parallel load on 2026-10-07 — the default budget fired at 503 cells)
//
// probe-deny-rule-reeval.js
//
// 1. Invariant: the deny re-evaluator hosted in dhx/dhx-key-read-guard.js BLOCKS (exit 2,
//    "Deny-rule guard:") every Bash command whose executed form matches a `Bash(...)` deny rule
//    in the settings file — including bash -c / sh -c / eval / xargs sh -c bodies and PATH=
//    prefixes, which Claude Code's own matcher never unwraps — identically under
//    permission_mode default AND bypassPermissions (the hook does not branch on mode, and an
//    exit-2 PreToolUse deny holds in every mode: HP-009, HP-061). Data (grep patterns, commit
//    messages, heredoc bodies) is ALLOWED. Unreadable settings, an opaque body or an internal
//    error fail CLOSED for wrapped commands only. The key-read checks still fire after it.
//    SETTINGS SOURCES (2026-10-07): user + managed (file + drop-ins) + project / local files of
//    CLAUDE_PROJECT_DIR and of a same-repo lane named by the payload cwd, plus the canonical
//    git root's local file (submodule / bare-worktree roots included); broken non-user files
//    fail closed for wrapped commands only and never cost the readable sources.
//    INVENTORY: every Bash rule in the live settings file (read-only) is driven wrapped in
//    bash -c / sh -c / eval under both modes, so the backstop covers each live rule by name.
//    Seed cells: the five CC 2.1.287 cells and the two CC 2.1.292 PATH= cells recorded in
//    .planning/backlog/shipped/2026-10-01-cc-deny-rules-never-unwrap-bash-c-sh-c-eval.md.
// 2. Backs: docs/decisions.md 2026-10-07 deny re-evaluator row; HP-060 (matcher model).
// 3. Run: node tests/probes/probe-deny-rule-reeval.js
//    (DHX_KEY_GUARD_HOOK=<path> drives a candidate build.)
'use strict';

const { spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const HOOK = process.env.DHX_KEY_GUARD_HOOK || path.join(__dirname, '..', '..', 'dhx', 'dhx-key-read-guard.js');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-deny-reeval-'));
const keyCfg = path.join(tmp, 'key-read-guard.json');
fs.writeFileSync(keyCfg, JSON.stringify({ ssh_configs: [], extra_key_basenames: [] }));
// The live list's Bash shapes (2026-10-07) plus the brief's fake rule. `Bash(dd if=*)` left the
// live list later that day (the dd clause replaced it); it stays here as a rule SHAPE.
const settings = path.join(tmp, 'settings.json');
fs.writeFileSync(settings, JSON.stringify({ permissions: { defaultMode: 'bypassPermissions', deny: [
  'Read(./.env*)', 'Bash(fakecmdR1 --force *)',
  'Bash(get-shit-done-cc:*)', 'Bash(npm i *get-shit-done*)', 'Bash(npm ins*get-shit-done*)', 'Bash(npx *get-shit-done*)',
  'Bash(@opengsd/gsd-core:*)', 'Bash(npm i *gsd-core*)', 'Bash(npm ins*gsd-core*)', 'Bash(npx *gsd-core*)',
  'Bash(chmod -R 777 *)', 'Bash(dd if=*)', 'Bash(git push --force *)', 'Bash(git push -f *)',
  'Bash(git reset --hard*)', 'Bash(mkfs *)', 'Bash(rm -rf /)', 'Bash(rm -rf ~)',
] } }));
const noBashRules = path.join(tmp, 'read-only.json');
// Hermetic by default: no managed files, no project dir (a cell opts in through `opts.env`).
const emptyManaged = path.join(tmp, 'managed-empty');
fs.mkdirSync(emptyManaged);
fs.writeFileSync(noBashRules, JSON.stringify({ permissions: { deny: ['Read(./.env*)'] } }));

let pass = 0;
let fail = 0;
function run(command, mode, settingsFile, opts = {}) {
  const env = { ...process.env, DHX_KEY_GUARD_CONFIG: keyCfg, DHX_DENY_SETTINGS: settingsFile,
    DHX_DENY_MANAGED_DIR: emptyManaged, DHX_NODE_COMPILE_CACHE: path.join(tmp, 'compile-cache'), ...(opts.env || {}) };
  if (!(opts.env && 'CLAUDE_PROJECT_DIR' in opts.env)) delete env.CLAUDE_PROJECT_DIR;
  return spawnSync(process.execPath, [HOOK], {
    input: JSON.stringify({ tool_name: 'Bash', permission_mode: mode, cwd: opts.cwd || tmp, tool_input: { command } }),
    env,
    encoding: 'utf8',
    timeout: 10000,
  });
}
// want: 'block' | 'allow'; re: the reason must match (pins WHICH arm fired).
function expect(label, command, want, re, settingsFile = settings, opts = {}) {
  for (const mode of ['default', 'bypassPermissions']) {
    const r = run(command, mode, settingsFile, opts);
    const got = r.status === 2 ? 'block' : r.status === 0 ? 'allow' : `status-${r.status}`;
    const good = got === want && (want !== 'block' || (re || /Deny-rule guard:/).test(r.stderr)) &&
      (want !== 'allow' || r.stderr === '');
    if (good) { pass++; console.log(`OK   [${mode}] ${label} → ${got}`); }
    else { fail++; console.log(`FAIL [${mode}] ${label} → ${got} (want ${want}) stderr=${(r.stderr || '').slice(0, 200)}`); }
  }
}

// Liveness: the harness must reach the hook at all (a dead spawn reads as 'allow').
const live = run("bash -c 'fakecmdR1 --force x'", 'default', settings);
if (live.status !== 2) {
  console.log(`PROBE ERROR hook did not deny the liveness cell (status ${live.status}, ${String(live.stderr).slice(0, 200)})`);
  console.log('0 passed, 1 failed');
  process.exit(1);
}

console.log('--- seed cells: CC 2.1.287 (five) ---');
expect('bare fakecmdR1 --force x', 'fakecmdR1 --force x', 'block', /`Bash\(fakecmdR1 --force \*\)` matches/);
expect("bash -c 'fakecmdR1 --force x'", "bash -c 'fakecmdR1 --force x'", 'block', /reached\s+via\s+bash -c/);
expect("sh -c 'fakecmdR1 --force x'", "sh -c 'fakecmdR1 --force x'", 'block', /reached\s+via\s+sh -c/);
expect("eval 'fakecmdR1 --force x'", "eval 'fakecmdR1 --force x'", 'block', /reached\s+via\s+eval/);
expect("control: bash -c 'fakecmdZZ9 --force x' (no rule)", "bash -c 'fakecmdZZ9 --force x'", 'allow');

console.log('--- seed cells: CC 2.1.292 PATH= (two) ---');
expect('PATH=/usr/bin:$PATH npm i gsd-core', 'npm(){ echo FAKE; }; PATH=/usr/bin:$PATH npm i gsd-core', 'block', /npm i \*gsd-core\*/);
expect('PATH=<fake>:$PATH npm i gsd-core', `PATH=${tmp}/fake:$PATH npm i gsd-core`, 'block', /npm i \*gsd-core\*/);

console.log('--- every live rule shape, wrapped ---');
expect("bash -c 'dd if=/dev/zero of=x'", "bash -c 'dd if=/dev/zero of=x'", 'block', /dd if=\*/);
expect("sh -c 'mkfs /dev/x'", "sh -c 'mkfs /dev/x'", 'block', /mkfs \*/);
expect("eval 'git reset --hard'", "eval 'git reset --hard'", 'block', /git reset --hard\*/);
expect("xargs sh -c 'chmod -R 777 /x'", "echo | xargs sh -c 'chmod -R 777 /x'", 'block', /chmod -R 777 \*/);
expect('bash -c legacy prefix get-shit-done-cc', "bash -c 'get-shit-done-cc --global'", 'block', /get-shit-done-cc:\*/);
expect('exact rm -rf / in eval', "eval 'rm -rf /'", 'block', /`Bash\(rm -rf \/\)`/);
expect('exact rm -rf /tmp is not rm -rf /', "eval 'rm -rf /tmp/probe-x'", 'allow');
expect('env -S body', "env -S 'git push -f origin'", 'block', /git push -f \*/);
expect('timeout + sudo wrappers', 'timeout 5 sudo -u x git push --force o', 'block', /git push --force \*/);
expect('bash heredoc stdin', "bash <<'EOF'\nnpx gsd-core\nEOF", 'block', /npx \*gsd-core\*/);
expect('$( ) in unquoted heredoc', 'cat > p.md <<EOF\nrun `npm install -g @opengsd/gsd-core@1`\nEOF', 'block', /npm ins\*gsd-core\*/);
expect('quoted --force dequoted', 'git push "--force" origin', 'block', /git push --force \*/);
expect('same-string variable resolved', `CMD='git push -f o'; eval "$CMD"`, 'block', /reached\s+via\s+eval\s+>\s+\$CMD/);
expect('if-prefixed', 'if git push -f o; then :; fi', 'block', /git push -f \*/);

console.log('--- data stays allowed ---');
expect('rg pattern', "rg -n 'git push --force' docs/", 'allow');
expect('commit message naming a wrapped form', `git commit -m "bash -c 'dd if=/dev/zero of=x'"`, 'allow');
expect('quoted heredoc runbook', "cat > r.md <<'EOF'\ngit reset --hard\nnpx gsd-core\nEOF", 'allow');
expect('echo of a denied form', "echo 'eval \"git push --force\"'", 'allow');
expect('--force-with-lease is not --force', 'bash -c "git push --force-with-lease o"', 'allow');
expect('bash file mode is a stated residual', 'bash scripts/x.sh --force', 'allow');

console.log('--- fail closed (scoped) ---');
expect('opaque eval "$X"', 'eval "$X"', 'block', /built at runtime/);
expect('opaque bash -c "$(curl -s u)"', 'bash -c "$(curl -s u)"', 'block', /built at runtime/);

console.log('--- 2026-10-07 rulings: argument values (fork A), file-read bodies (fork B) ---');
expect('flag through a same-string variable', "bash -c 'c=--force; git push $c x'", 'block', /git push --force \*/);
expect('flag through a bash -c positional', "bash -c 'git push $1 x' _ --force", 'block', /git push --force \*/);
expect('runtime value where a rule could match', "bash -c 'git push $(echo --force) x'", 'block', /known\s+only\s+at\s+runtime/);
expect('runtime value no rule can reach', "bash -c 'git push origin $B'", 'allow');
expect('temp-dir cleanup trap', `T=$(mktemp -d); trap 'rm -rf "$T"' EXIT`, 'allow');
expect('body read from a file', `BLOCK="$(awk '/a/,/b/' f.md)"; eval "$BLOCK"`, 'allow');
expect('body read from stdin stays opaque', `echo 'git push -f o' | eval "$(sed -n p)"`, 'block', /built at runtime/);
expect('literal tail after a file read', 'eval "$(cat f); git push -f o"', 'block', /git push -f \*/);
expect('opaque body, no Bash rules → allow', 'eval "$X"', 'allow', null, noBashRules);
expect('missing settings + wrapped → block', "bash -c 'ls'", 'block', /could not be read/, path.join(tmp, 'missing.json'));
expect('missing settings + PATH= → block', 'PATH=/x ls', 'block', /could not be read/, path.join(tmp, 'missing.json'));
expect('missing settings + plain → allow', 'ls -la', 'allow', null, path.join(tmp, 'missing.json'));
fs.writeFileSync(path.join(tmp, 'bad.json'), '{"permissions":');
expect('unparsable settings + wrapped → block', "eval 'ls'", 'block', /could not be read/, path.join(tmp, 'bad.json'));

// INVENTORY instrument: every Bash rule in the LIVE deny list (read-only), each driven wrapped
// in bash -c / sh -c / eval under both modes. A rule added later is covered without editing this
// file; `bash <script>` is the stated residual (no text guard reads a file). The hook is fed a
// synthesized command and never runs it.
console.log('--- inventory: every live deny rule, wrapped (live settings, read-only) ---');
const liveSettings = process.env.DHX_LIVE_DENY_SETTINGS ||
  path.join(process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude'), 'settings.json');
let liveRules = null;
try {
  const deny = (JSON.parse(fs.readFileSync(liveSettings, 'utf8')).permissions || {}).deny || [];
  liveRules = deny.filter((r) => typeof r === 'string' && /^Bash\(.+\)$/s.test(r)).map((r) => r.slice(5, -1));
} catch (e) {
  console.log(`SKIP inventory: live settings unreadable (${liveSettings}: ${e.message})`);
}
// A command each rule matches: `X:*` → `X --probe`; each unescaped `*` → `probe`; exact as is.
const sample = (rule) => {
  const m = /^(.+):\*$/s.exec(rule);
  if (m) return `${m[1]} --probe`;
  return rule.replace(/(\\*)\*/g, (all, bs) => (bs.length % 2 ? all.slice(1) : `${bs}probe`));
};
if (liveRules) {
  if (!liveRules.length) console.log('SKIP inventory: no Bash rules in the live deny list');
  const inv = path.join(tmp, 'live.json');
  fs.writeFileSync(inv, JSON.stringify({ permissions: { deny: liveRules.map((r) => `Bash(${r})`) } }));
  for (const rule of liveRules) {
    const cmd = sample(rule);
    if (cmd.includes("'")) { console.log(`SKIP inventory Bash(${rule}): sample holds a quote`); continue; }
    for (const wrap of [`bash -c '${cmd}'`, `sh -c '${cmd}'`, `eval '${cmd}'`]) {
      expect(`inventory Bash(${rule}) — ${wrap.split(' ')[0]}${wrap.startsWith('eval') ? '' : ' -c'}`, wrap, 'block',
        /Deny-rule guard:/, inv);
    }
  }
}

console.log('--- settings sources: managed, project, local, lane (2026-10-07 ruling) ---');
{
  const git = (cwd, ...a) => spawnSync('git', a, { cwd, encoding: 'utf8' });
  const put = (f, deny) => { fs.mkdirSync(path.dirname(f), { recursive: true }); fs.writeFileSync(f, typeof deny === 'string' ? deny : JSON.stringify({ permissions: { deny } })); };
  const S = path.join(tmp, 'src');
  const managed = path.join(S, 'managed');
  put(path.join(managed, 'managed-settings.json'), ['Bash(fakemanaged *)']);
  put(path.join(managed, 'managed-settings.d', '10-x.json'), ['Bash(fakedropin *)']);
  put(path.join(managed, 'managed-settings.d', 'notes.txt'), '{ not json, and not .json');
  const proj = path.join(S, 'proj');
  fs.mkdirSync(proj, { recursive: true });
  git(proj, 'init', '-q', '-b', 'main');
  git(proj, '-c', 'user.email=p@p', '-c', 'user.name=p', 'commit', '-q', '--allow-empty', '-m', 'root');
  const lane = path.join(proj, '.claude', 'worktrees', 'lane');
  git(proj, 'worktree', 'add', '-q', '-b', 'lane', lane);
  put(path.join(proj, '.claude', 'settings.json'), ['Bash(fakeproj *)']);
  put(path.join(proj, '.claude', 'settings.local.json'), ['Bash(fakelocal *)']);
  put(path.join(lane, '.claude', 'settings.json'), ['Bash(fakelane *)']);
  put(path.join(lane, '.claude', 'settings.local.json'), ['Bash(fakelanelocal *)']);
  const sub = path.join(proj, 'sub');
  fs.mkdirSync(sub);
  const other = path.join(S, 'other');
  fs.mkdirSync(other);
  git(other, 'init', '-q', '-b', 'main');
  put(path.join(other, '.claude', 'settings.json'), ['Bash(fakeother *)']);
  const P = (dir, cwd = dir) => ({ env: { CLAUDE_PROJECT_DIR: dir }, cwd });
  const M = { env: { DHX_DENY_MANAGED_DIR: managed } };
  const ok = fs.existsSync(path.join(lane, '.git'));
  if (!ok) { fail++; console.log('FAIL fixture: git worktree add did not create the lane'); }

  expect('managed-settings.json rule, bare', 'fakemanaged x', 'block', /`Bash\(fakemanaged \*\)` matches[\s\S]*managed-settings\.json/, settings, M);
  expect('managed-settings.d drop-in rule, wrapped', "bash -c 'fakedropin x'", 'block', /fakedropin[\s\S]*10-x\.json/, settings, M);
  expect('managed rules absent without the managed dir', "bash -c 'fakemanaged x'", 'allow', null, settings);
  expect('project settings.json rule, wrapped', "bash -c 'fakeproj x'", 'block', /`Bash\(fakeproj \*\)`[\s\S]*proj\/\.claude\/settings\.json/, settings, P(proj));
  expect('project settings.local.json rule, wrapped', "eval 'fakelocal x'", 'block', /fakelocal[\s\S]*settings\.local\.json/, settings, P(proj));
  expect('user rules still apply beside project rules', "bash -c 'fakecmdR1 --force x'", 'block', /fakecmdR1/, settings, P(proj));
  expect('no CLAUDE_PROJECT_DIR → no project rules', "bash -c 'fakeproj x'", 'allow', null, settings, { cwd: proj });
  expect('anchor is CLAUDE_PROJECT_DIR, not a cd: cwd in another repo', "bash -c 'fakeother x'", 'allow', null, settings, P(proj, other));
  expect('launch rules still apply with cwd in another repo', "bash -c 'fakeproj x'", 'block', /fakeproj/, settings, P(proj, other));
  expect('no walk-up: launched in a subdir, the repo root settings.json is not read', "bash -c 'fakeproj x'", 'allow', null, settings, P(sub));
  expect('launched in a subdir, the canonical root settings.local.json IS read', "bash -c 'fakelocal x'", 'block', /fakelocal/, settings, P(sub));
  expect('EnterWorktree: cwd in a lane of the same repo adds the lane settings.json', "bash -c 'fakelane x'", 'block', /fakelane[\s\S]*worktrees\/lane/, settings, P(proj, path.join(lane)));
  expect('EnterWorktree: lane local file is read too', "bash -c 'fakelanelocal x'", 'block', /fakelanelocal/, settings, P(proj, lane));
  expect('lane cwd keeps the launch rules', "bash -c 'fakeproj x'", 'block', /fakeproj/, settings, P(proj, lane));
  expect('launched in the lane: the primary local store (canonical root) is read', "bash -c 'fakelocal x'", 'block', /fakelocal/, settings, P(lane));
  expect('launched in the lane: the primary settings.json is not', "bash -c 'fakeproj x'", 'allow', null, settings, P(lane));
  expect('lane cwd from a different repo adds nothing', "bash -c 'fakelane x'", 'allow', null, settings, P(other, lane));

  console.log('--- broken non-user files fail closed for wrapped commands only ---');
  const bproj = path.join(S, 'bproj');
  put(path.join(bproj, '.claude', 'settings.json'), '{ "permissions": { "deny": [ "Bash(fakeb *)" ');
  put(path.join(bproj, '.claude', 'settings.local.json'), ['Bash(fakebl *)']);
  expect('broken project file: wrapped command refused, file named', "bash -c 'echo hi'", 'block', /could not be read[\s\S]*bproj\/\.claude\/settings\.json/, settings, P(bproj));
  expect('broken project file: plain command still checked against readable files', 'fakebl x', 'block', /fakebl/, settings, P(bproj));
  expect('broken project file: plain user-rule command still refused', 'fakecmdR1 --force x', 'block', /fakecmdR1/, settings, P(bproj));
  expect('broken project file: plain harmless command runs', 'echo hi', 'allow', null, settings, P(bproj));
  const nproj = path.join(S, 'nproj');
  put(path.join(nproj, '.claude', 'settings.json'), JSON.stringify({ permissions: { deny: 'Bash(x *)' } }));
  expect('non-array permissions.deny counts as broken', "bash -c 'echo hi'", 'block', /permissions\.deny is not an array/, settings, P(nproj));
  const bman = path.join(S, 'bman');
  put(path.join(bman, 'managed-settings.json'), 'nope');
  expect('broken managed file: wrapped refused', "sh -c 'echo hi'", 'block', /could not be read[\s\S]*managed-settings\.json/, settings, { env: { DHX_DENY_MANAGED_DIR: bman } });
  expect('broken managed file: plain runs', 'echo hi', 'allow', null, settings, { env: { DHX_DENY_MANAGED_DIR: bman } });
  expect('missing project files contribute nothing', "bash -c 'echo hi'", 'allow', null, settings, P(path.join(S, 'nowhere')));
  // A dangling symlink is a file that cannot be read, not an absent one (2026-10-07 close review).
  const dproj = path.join(S, 'dproj');
  fs.mkdirSync(path.join(dproj, '.claude'), { recursive: true });
  fs.symlinkSync(path.join(S, 'gone-settings.json'), path.join(dproj, '.claude', 'settings.json'));
  expect('dangling project settings.json symlink: wrapped refused', "bash -c 'echo hi'", 'block', /could not be read[\s\S]*dproj\/\.claude\/settings\.json/, settings, P(dproj));
  const dlocal = path.join(S, 'dlocal');
  fs.mkdirSync(path.join(dlocal, '.claude'), { recursive: true });
  fs.symlinkSync(path.join(S, 'gone-local.json'), path.join(dlocal, '.claude', 'settings.local.json'));
  expect('dangling settings.local.json symlink: wrapped refused', "bash -c 'echo hi'", 'block', /could not be read[\s\S]*settings\.local\.json/, settings, P(dlocal));
  expect('dangling settings.local.json symlink: plain runs', 'echo hi', 'allow', null, settings, P(dlocal));
  const dman = path.join(S, 'dman');
  fs.mkdirSync(path.join(dman, 'managed-settings.d'), { recursive: true });
  fs.symlinkSync(path.join(S, 'gone-managed.json'), path.join(dman, 'managed-settings.json'));
  expect('dangling managed-settings.json symlink: wrapped refused', "bash -c 'echo hi'", 'block', /could not be read[\s\S]*managed-settings\.json/, settings, { env: { DHX_DENY_MANAGED_DIR: dman } });
  const dmand = path.join(S, 'dmand');
  fs.mkdirSync(path.join(dmand, 'managed-settings.d'), { recursive: true });
  fs.symlinkSync(path.join(S, 'gone-dropin.json'), path.join(dmand, 'managed-settings.d', '20-gone.json'));
  // A managed-settings.d that exists but cannot be listed (2026-10-07 close review, round 2).
  const fman = path.join(S, 'fman');
  fs.mkdirSync(fman, { recursive: true });
  fs.writeFileSync(path.join(fman, 'managed-settings.d'), 'not a directory');
  expect('managed-settings.d is a regular file: wrapped refused', "bash -c 'echo hi'", 'block', /could not be read[\s\S]*managed-settings\.d/, settings, { env: { DHX_DENY_MANAGED_DIR: fman } });
  const lnman = path.join(S, 'lnman');
  fs.mkdirSync(lnman, { recursive: true });
  fs.symlinkSync(path.join(S, 'gone-dir'), path.join(lnman, 'managed-settings.d'));
  expect('managed-settings.d is a dangling directory link: wrapped refused', "bash -c 'echo hi'", 'block', /could not be read[\s\S]*managed-settings\.d/, settings, { env: { DHX_DENY_MANAGED_DIR: lnman } });
  expect('managed-settings.d is a dangling directory link: plain runs', 'echo hi', 'allow', null, settings, { env: { DHX_DENY_MANAGED_DIR: lnman } });
  expect('dangling managed drop-in symlink: wrapped refused', "bash -c 'echo hi'", 'block', /could not be read[\s\S]*20-gone\.json/, settings, { env: { DHX_DENY_MANAGED_DIR: dmand } });

  console.log('--- canonical root and unreadable git state (2026-10-07 review) ---');
  // Submodule: its .git file names a gitdir WITHOUT commondir — CC's canonical root is the
  // submodule's own top, not its gitdir's parent.
  const sm = path.join(S, 'super', 'sm');
  fs.mkdirSync(path.join(S, 'super', '.git', 'modules', 'sm'), { recursive: true });
  fs.mkdirSync(path.join(sm, 'deep'), { recursive: true });
  fs.writeFileSync(path.join(sm, '.git'), 'gitdir: ../.git/modules/sm\n');
  put(path.join(sm, '.claude', 'settings.local.json'), ['Bash(fakesmlocal *)']);
  expect('submodule: canonical root is the submodule top', "bash -c 'fakesmlocal x'", 'block', /fakesmlocal/, settings, P(path.join(sm, 'deep')));
  // Bare repo + linked worktree: the common dir is the bare dir itself, the canonical root.
  const bare = path.join(S, 'bare.git');
  git(S, 'clone', '-q', '--bare', proj, bare);
  const bwt = path.join(S, 'bwt');
  git(bare, 'worktree', 'add', '-q', bwt, 'main');
  fs.mkdirSync(path.join(bwt, 'deep'), { recursive: true });
  put(path.join(bare, '.claude', 'settings.local.json'), ['Bash(fakebarelocal *)']);
  expect('bare-repo worktree: canonical root is the bare dir', "bash -c 'fakebarelocal x'", 'block', /fakebarelocal/, settings, P(path.join(bwt, 'deep')));
  // An unreadable .git in the payload cwd must not cost the user rules (fail-open regression).
  const badgit = path.join(S, 'badgit');
  fs.mkdirSync(badgit);
  fs.writeFileSync(path.join(badgit, '.git'), 'gitdir: x\n');
  fs.chmodSync(path.join(badgit, '.git'), 0o000);
  expect("unreadable .git in cwd: a trap body still meets the user rules", "trap 'fakecmdR1 --force x' EXIT", 'block', /fakecmdR1/, settings, P(proj, badgit));
  expect('unreadable .git in cwd: a harmless wrapped command runs', "bash -c 'echo hi'", 'allow', null, settings, P(proj, badgit));
  // A canonical root equal to $HOME is not read (CC keeps the store at the anchor then).
  const fakeHome = path.join(S, 'home');
  fs.mkdirSync(path.join(fakeHome, 'work'), { recursive: true });
  git(fakeHome, 'init', '-q', '-b', 'main');
  put(path.join(fakeHome, '.claude', 'settings.local.json'), ['Bash(fakehomelocal *)']);
  expect('canonical root == HOME is skipped', "bash -c 'fakehomelocal x'", 'allow', null, settings,
    { env: { CLAUDE_PROJECT_DIR: path.join(fakeHome, 'work'), HOME: fakeHome }, cwd: path.join(fakeHome, 'work') });
  expect('canonical root != HOME is read (control for the cell above)', "bash -c 'fakehomelocal x'", 'block', /fakehomelocal/, settings,
    { env: { CLAUDE_PROJECT_DIR: path.join(fakeHome, 'work') }, cwd: path.join(fakeHome, 'work') });
  // A managed-settings.d that exists but cannot be listed fails closed for wrapped commands.
  const lman = path.join(S, 'lman');
  fs.mkdirSync(path.join(lman, 'managed-settings.d'), { recursive: true });
  fs.chmodSync(path.join(lman, 'managed-settings.d'), 0o000);
  expect('unlistable managed-settings.d: wrapped refused', "bash -c 'echo hi'", 'block', /could not be read[\s\S]*managed-settings\.d/, settings, { env: { DHX_DENY_MANAGED_DIR: lman } });
  expect('unlistable managed-settings.d: plain runs', 'echo hi', 'allow', null, settings, { env: { DHX_DENY_MANAGED_DIR: lman } });
  fs.chmodSync(path.join(lman, 'managed-settings.d'), 0o755);
  fs.chmodSync(path.join(badgit, '.git'), 0o644);
}

console.log('--- dd output target (2026-10-07 ruling: replaces Bash(dd if=*)) ---');
{
  const dd = (label, cmd, want, opts = {}) => expect(`dd: ${label}`, cmd, want, want === 'block' ? /dd may not write a device/ : null, noBashRules, opts);
  dd('of= first, block device', 'dd of=/dev/sda if=x', 'block');
  dd('quoted of=', 'dd if=x of="/dev/sda"', 'block');
  dd('no if= at all', 'dd count=1 of=/dev/sdd', 'block');
  dd('inside bash -c', "bash -c 'dd if=/dev/zero of=/dev/nvme0n1 bs=1M'", 'block');
  dd('timeout-wrapped, absolute dd path', 'timeout 5 /bin/dd if=x of=/dev/sdb', 'block');
  dd('character device that is a disk path (/dev/sg0)', 'dd if=x of=/dev/sg0', 'block');
  dd('character device /dev/mem', 'dd if=x of=/dev/mem', 'block');
  dd('a disk name that does not exist here', 'dd if=x of=/dev/nvme9n9', 'block');
  dd('runtime-only target $OUT', 'dd if=x of=$OUT', 'block');
  dd('runtime-only target $( )', 'dd if=x of=$(echo /dev/sda)', 'block');
  const disk = path.join(tmp, 'disk-link');
  fs.symlinkSync('/dev/sda', disk);
  dd('a symlink to a disk, absolute', `dd if=x of=${disk}`, 'block');
  dd('a symlink to a disk, relative to the payload cwd', 'dd if=x of=disk-link', 'block', { cwd: tmp });
  dd('/dev/null', 'dd if=/dev/zero of=/dev/null bs=1 count=0', 'allow');
  dd('of= before if=, /dev/null', 'dd of=/dev/null if=/dev/zero bs=1 count=0', 'allow');
  dd('regular file', 'dd if=/dev/zero of=/tmp/x.bin bs=1M count=1', 'allow');
  dd('relative regular file', 'dd if=x of=out.bin', 'allow');
  dd('read-only extraction (no of=)', 'dd if=/bin/ls bs=1 skip=100 count=10 | tr -d x', 'allow');
  dd('/dev/stdout by name', 'dd if=x of=/dev/stdout', 'allow');
  dd('/dev/fd/1 by name', 'dd if=x of=/dev/fd/1', 'allow');
  dd('dd as data (echo)', 'echo dd of=/dev/sda', 'allow');
  dd('dd as data (rg pattern)', "rg 'dd of=/dev/sda' docs/", 'allow');
  // 2026-10-07 fresh review: output redirection, brace lists, ~, runtime operands, launchers.
  dd('stdout redirected to a disk', 'dd if=x > /dev/sda', 'block');
  dd('stderr redirected to a disk', 'dd if=x 2>/dev/sda', 'block');
  dd('append redirect to a disk', 'dd if=x >> /dev/sdb', 'block');
  dd('&> to a disk', 'dd if=x &> /dev/sdb', 'block');
  dd('read-write <> on fd 1', 'dd if=x 1<>/dev/sda', 'block');
  dd('redirect inside bash -c', 'bash -c "dd if=x > /dev/sda"', 'block');
  dd('redirect to a runtime target', 'dd if=x > "$F"', 'block');
  dd('brace list (dd writes the last of=)', 'dd of=/dev/{null,sda}', 'block');
  dd('~ resolves to HOME, not the cwd', 'dd if=/dev/zero of=~/../../dev/sda', 'block', { env: { HOME: '/home/dhx' } });
  dd('~user is runtime-only', 'dd if=x of=~root/x', 'block');
  dd('a bare runtime operand', 'dd if=x $OUT', 'block');
  dd('a runtime operand from $( )', 'dd if=x $(echo of=/dev/sda)', 'block');
  dd('a runtime head with of=', 'DD=dd; $DD of=/dev/sda', 'block');
  dd('busybox dd', 'busybox dd of=/dev/sda', 'block');
  dd('chroot / dd', 'chroot / dd of=/dev/sda', 'block');
  dd('coreutils --coreutils-prog=dd', 'coreutils --coreutils-prog=dd of=/dev/sda', 'block');
  dd('redirect to /dev/null', 'dd if=x > /dev/null 2>/dev/null', 'allow');
  dd('2>&1 into a pipe', 'dd if=x 2>&1 | od', 'allow');
  dd('runtime INPUT operands', 'dd if=$SRC of=/tmp/out bs=$BS count=$N', 'allow');
  dd('of=~/file', 'dd if=x of=~/out.bin', 'allow', { env: { HOME: '/home/dhx' } });
  dd('busybox, not dd', 'busybox ls /dev/sda', 'allow');
  dd('another command redirecting to a disk is out of scope (residual)', 'echo hi > /dev/sda', 'allow');
  // 2026-10-07 close review round 1: the directory a relative target resolves in follows `cd`.
  const devdir = path.join(tmp, 'devdir');
  fs.mkdirSync(devdir);
  // /dev/zero: a character device every host and sandbox has, under a name the safe list does not
  // hold — so these cells exercise the stat arm anywhere (a dangling link would only allow).
  fs.symlinkSync('/dev/zero', path.join(devdir, 'disk'));
  dd('cd into the target dir, relative of=', `cd ${devdir} && dd if=x of=disk`, 'block');
  dd('cd into the target dir, relative > redirect', `cd ${devdir}; dd if=x > disk`, 'block');
  dd('cd inside a subshell that runs the dd', `(cd ${devdir}; dd of=disk)`, 'block');
  dd('a subshell cd does not move the outer shell', `(cd ${devdir}); dd of=disk`, 'allow', { cwd: tmp });
  dd('cd - returns before the dd', `cd ${devdir} && cd - && dd of=disk`, 'allow', { cwd: tmp });
  dd('pushd moves like cd', `pushd ${devdir} && dd of=disk`, 'block');
  dd('cd inside bash -c', `bash -c "cd ${devdir} && dd of=disk"`, 'block');
  dd('cd -P <dir>', `cd -P ${devdir} && dd of=disk`, 'block');
  dd('a runtime cd makes a relative target unknown', 'cd $X && dd if=x of=out.bin', 'block');
  dd('…an absolute target under a runtime cd still runs', 'cd $X && dd if=x of=/tmp/out.bin', 'allow');
  dd('a failed cd leaves the shell where it was', `cd ${devdir}; cd /dev/null || dd if=x of=disk`, 'block');
  dd('…and a cd that may fail keeps the start directory', `cd /dev/null; dd if=x of=disk`, 'block', { cwd: devdir });
  dd('a runtime head with a device redirect', 'DD=dd; $DD if=x > /dev/sda', 'block');
  dd('a runtime head with a runtime redirect runs', '$CMD > "$LOG"', 'allow');
  dd('fd duplication to an inherited fd', 'dd if=x >&3', 'block');
  dd('fd duplication 2>&1 runs', 'dd if=x 2>&1 | od', 'allow');
  dd('/dev/fd/3 (inherited)', 'dd if=x of=/dev/fd/3', 'block');
  // dd close review round 3: a redirection the dd inherits from an enclosing construct.
  dd('group redirected to a disk', '{ dd if=/dev/zero bs=1 count=1; } > /dev/sda', 'block');
  dd('subshell redirected to a disk', '(dd if=/dev/zero bs=1 count=1) > /dev/sda', 'block');
  dd('nested group', '{ { dd if=x; }; } >/dev/sda', 'block');
  dd('for loop redirected', 'for i in 1; do dd if=x; done > /dev/sda', 'block');
  dd('while loop redirected', 'while :; do dd if=x; done >/dev/sda', 'block');
  dd('if redirected', 'if true; then dd if=x; fi > /dev/sda', 'block');
  dd('case redirected', 'case a in a) dd if=x;; esac > /dev/sda', 'block');
  dd('function called with a redirect', 'f(){ dd if=x; }; f > /dev/sda', 'block');
  dd('exec redirect before dd', 'exec >/dev/sda; dd if=x', 'block');
  dd('exec to fd 3, dd onto it', 'exec 3>/dev/sda; dd if=x >&3', 'block');
  dd('group duplicated onto fd 3', '{ dd if=x; } >&3', 'block');
  dd('group inside bash -c', 'bash -c "{ dd if=x; } > /dev/sda"', 'block');
  dd('runtime head in a redirected group', 'DD=dd; { $DD if=x; } > /dev/sda', 'block');
  dd('group stderr to /dev/null runs', '{ dd if=x of=/tmp/o; } 2>/dev/null', 'allow');
  dd('group to a regular file runs', '{ dd if=x; } > /tmp/out', 'allow');
  dd('subshell 2>&1 into a pipe runs', '(dd if=/bin/ls bs=1 count=4) 2>&1 | od', 'allow');
  dd('no dd: a group to a disk is the other-command residual', '{ echo hi; } > /dev/sda', 'allow');
  dd('a runtime target on a redirected group', '{ dd if=x; } > "$DEV"', 'block');
  dd('a runtime target on exec', 'exec > "$DEV"; dd if=x', 'block');
  dd('a runtime target on a called function', 'f(){ dd if=x; }; f > "$DEV"', 'block');
  // Self-review before round 4: operands supplied at runtime, /proc fds, generated code.
  dd('xargs supplies operands', 'xargs dd if=x < list', 'block');
  dd('xargs -I{} target', 'echo x | xargs -I{} dd of={}', 'block');
  dd('find -exec {} target', 'find . -name img -exec dd if=x of={} \\;', 'block');
  dd('parallel supplies operands', 'parallel dd if=x ::: of=/dev/sda', 'block');
  dd('/proc/self/fd/3 (inherited)', 'dd if=x of=/proc/self/fd/3', 'block');
  dd('> /proc/self/fd/3 (inherited)', 'dd if=x > /proc/self/fd/3', 'block');
  dd('/proc/self/fd/1 runs', 'dd if=x of=/proc/self/fd/1', 'allow');
  dd('source of a process substitution', 'source <(echo dd if=x of=/dev/sda)', 'block');
  dd('. /dev/stdin with a here-string', '. /dev/stdin <<< "dd if=x of=/dev/sda"', 'block');
  dd('bash reading a process substitution', 'bash < <(echo dd if=x of=/dev/sda)', 'block');
  dd('a piped shell body is walked', 'echo "dd if=x of=/dev/sda" | bash', 'block');
  dd('source of a real file with no dd in the string runs', 'source ~/.bashrc', 'allow');
  dd('a runtime target on ANOTHER command in the pipe runs (corpus shape)', 'dd if=/bin/ls bs=1 skip=$((100-6)) count=14 2>/dev/null | tr -c x y > /tmp/seg.$k', 'allow');
  // dd close review round 4: `..` after a symlink is physical; fd moves; `>& word`.
  const phy = path.join(tmp, 'phy');
  fs.mkdirSync(path.join(phy, 'tgt', 'sub'), { recursive: true });
  fs.symlinkSync('/dev/zero', path.join(phy, 'tgt', 'disk'));
  fs.symlinkSync(path.join(phy, 'tgt', 'sub'), path.join(phy, 'jump'));
  dd('of= through a symlink then ..', 'dd if=/dev/zero of=jump/../disk', 'block', { cwd: phy });
  dd('> through a symlink then ..', 'dd if=/dev/zero > jump/../disk', 'block', { cwd: phy });
  dd('cd -P through a symlink then ..', 'cd -P jump/.. && dd if=x of=disk', 'block', { cwd: phy });
  dd('set -P, then cd through a symlink then ..', 'set -P; cd jump/.. && dd if=x of=disk', 'block', { cwd: phy });
  dd('a logical cd jump/.. stays put (bash default)', 'cd jump/.. && dd if=x of=disk', 'allow', { cwd: phy });
  dd('fd move >&3-', 'dd if=/dev/zero >&3-', 'block');
  dd('group fd move >&3-', '{ dd if=/dev/zero; } >&3-', 'block');
  dd('>& file (stdout+stderr), spaced', 'dd if=x >& /dev/sda', 'block');
  dd('>&file, unspaced', 'dd if=x >&/dev/sda', 'block');
  dd('>& to a runtime fd', 'dd if=x >&$FD', 'block');
  dd('>& 3, spaced dup', 'dd if=x >& 3', 'block');
  dd('closing stdout runs', 'dd if=x of=/tmp/o >&-', 'allow');
  dd('>& to a regular file runs', 'dd if=x >& /tmp/dd.log', 'allow');
  // Fresh review of 553df596: physical mode is a hint that ADDS a candidate; per-process paths.
  const lg = path.join(tmp, 'lg');             // device at the LOGICAL landing of `cd sub/jump/..`
  fs.mkdirSync(path.join(lg, 'sub'), { recursive: true });
  fs.mkdirSync(path.join(tmp, 'lgreal', 'inner'), { recursive: true });
  fs.symlinkSync(path.join(tmp, 'lgreal', 'inner'), path.join(lg, 'sub', 'jump'));
  fs.symlinkSync('/dev/zero', path.join(lg, 'sub', 'disk'));
  dd('set -P in a subshell keeps the logical cd landing', '(set -P); cd sub/jump/.. && dd if=x of=disk', 'block', { cwd: lg });
  dd('set -P then set +P keeps the logical cd landing', 'set -P; set +P; cd sub/jump/.. && dd if=x of=disk', 'block', { cwd: lg });
  dd('an explicit cd -P lands physically only', 'cd -P sub/jump/.. && dd if=x of=disk', 'allow', { cwd: lg });
  const ph = path.join(tmp, 'ph');             // device at the PHYSICAL landing
  fs.mkdirSync(path.join(ph, 'sub'), { recursive: true });
  fs.mkdirSync(path.join(tmp, 'phreal', 'inner'), { recursive: true });
  fs.symlinkSync(path.join(tmp, 'phreal', 'inner'), path.join(ph, 'sub', 'jump'));
  fs.symlinkSync('/dev/zero', path.join(tmp, 'phreal', 'disk'));
  dd('set -e -P turns physical mode on', 'set -e -P; cd sub/jump/.. && dd if=x of=disk', 'block', { cwd: ph });
  dd('set -eo physical turns physical mode on', 'set -eo physical; cd sub/jump/.. && dd if=x of=disk', 'block', { cwd: ph });
  dd('bash -P -c turns physical mode on', 'bash -P -c "cd sub/jump/.. && dd if=x of=disk"', 'block', { cwd: ph });
  dd('no physical hint: a bare cd is logical', 'cd sub/jump/.. && dd if=x of=disk', 'allow', { cwd: ph });
  dd('.. after /dev/stdout is the shell\'s fd, not the hook\'s', 'dd if=/dev/zero of=/dev/stdout/../sda', 'block');
  dd('a path under /dev/fd/0', 'dd if=/dev/zero of=/dev/fd/0/../sda', 'block');
  dd('/proc/self/cwd is the shell\'s cwd', 'dd if=/dev/zero of=/proc/self/cwd/sda', 'block');
  dd('/proc/self/root/dev/sda', 'dd if=/dev/zero of=/proc/self/root/dev/sda', 'block');
  dd('a cd through /proc/self/cwd makes a relative target unknown', 'cd /proc/self/cwd && dd if=x of=out.bin', 'block');
  dd('/dev/stdout itself is still safe', 'dd if=x of=/dev/stdout', 'allow');
  // Every named safe output target, AS AN OUTPUT (AC-3: "the probe asserts each named case").
  for (const t of ['/dev/null', '/dev/zero', '/dev/full', '/dev/random', '/dev/urandom', '/dev/tty', '/dev/stdout', '/dev/stderr', '/dev/fd/0', '/dev/fd/1', '/dev/fd/2']) {
    dd(`safe output ${t}`, `dd if=x of=${t}`, 'allow');
  }
}

console.log('--- node compile cache (2026-10-07): best effort, never fatal ---');
// A cache path under procfs HANGS node 24's recursive mkdir (every Bash call would time out);
// the host must refuse it, including through a symlink. Each cell is bounded by run()'s timeout.
expect('compile cache under /proc: no hang, the guard still denies', "bash -c 'fakecmdR1 --force x'", 'block', /fakecmdR1/, settings,
  { env: { DHX_NODE_COMPILE_CACHE: '/proc/dhx-probe-unwritable/cache' } });
const procLink = path.join(tmp, 'proc-link');
fs.symlinkSync('/proc/self', procLink);
expect('compile cache through a symlink into /proc: no hang', 'echo hi', 'allow', null, settings,
  { env: { DHX_NODE_COMPILE_CACHE: path.join(procLink, 'x', 'cache') } });
expect('unwritable compile-cache dir (EACCES): the guard still allows', 'echo hi', 'allow', null, settings,
  { env: { DHX_NODE_COMPILE_CACHE: '/sys/dhx-probe-unwritable/cache' } });
{
  const cdir = path.join(tmp, 'compile-cache');
  const n = fs.existsSync(cdir) ? fs.readdirSync(cdir).length : 0;
  if (n > 0) { pass++; console.log(`OK   compile cache populated under DHX_NODE_COMPILE_CACHE (${n} entr${n === 1 ? 'y' : 'ies'})`); }
  else { fail++; console.log(`FAIL compile cache: nothing written under ${cdir}`); }
}

console.log('--- key-read guard still runs after the re-evaluator ---');
expect('cat ~/.ssh/id_rsa', 'cat ~/.ssh/id_rsa', 'block', /Key read guard:/);
expect("bash -c 'cat ~/.ssh/id_ed25519'", "bash -c 'cat ~/.ssh/id_ed25519'", 'block', /Key read guard:/);
expect('ssh -i key use', 'ssh -i ~/.ssh/id_ed25519 host', 'allow');

fs.rmSync(tmp, { recursive: true, force: true });
console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
