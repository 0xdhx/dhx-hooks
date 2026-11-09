#!/usr/bin/env node
// SAFE_FOR_LIVE: yes  (spawns dhx/dhx-key-read-guard.js on synthetic PreToolUse payloads with
//   DHX_DENY_SETTINGS pointed at a mkdtemp fixture settings.json and DHX_KEY_GUARD_CONFIG at a
//   mkdtemp empty key config; the hook reads only those fixtures and never runs the command. The
//   inventory section READS the live settings.json once (never writes it) to copy its Bash rules
//   into a mkdtemp fixture; every cell pins DHX_DENY_MANAGED_DIR to a fixture dir and drops
//   CLAUDE_PROJECT_DIR unless it names a fixture, and DHX_NODE_COMPILE_CACHE to the mkdtemp dir
//   (the host's compile cache never lands in ~/.cache); the settings-source section builds throwaway
//   git repos / a linked worktree / a bare clone inside the same mkdtemp dir)
// SUITE_TIMEOUT: 150  (~550 cells x 2 permission modes, each spawning the real hook: 20.5 s alone at
//   859 results on 2026-10-07; at 503 it took 11 s alone and 30 s under the commit tier's parallel
//   load. 2026-10-09 at 1,103 results: 51 s at load average 46 (HEAD's 1,067: 46 s), 95 s at load 68
//   — 120 left 1.26x there, 150 leaves 1.6x)
//
// probe-deny-rule-reeval.js
//
// 1. Invariant: the deny re-evaluator hosted in dhx/dhx-key-read-guard.js BLOCKS (exit 2,
//    "Deny-rule guard:") every Bash command whose executed form matches a `Bash(...)` deny rule
//    in the settings file — including bash -c / sh -c / eval / xargs sh -c bodies, which Claude
//    Code's own matcher never unwraps, and PATH= prefixes, which it did not match past before
//    CC 2.1.319 (HP-060) — identically under
//    permission_mode default AND bypassPermissions (the hook does not branch on mode, and an
//    exit-2 PreToolUse deny holds in every mode: HP-009, HP-061). Data (grep patterns, commit
//    messages, heredoc bodies) is ALLOWED. Unreadable settings, an opaque body or an internal
//    error fail CLOSED for wrapped commands only. The key-read checks still fire after it.
//    SETTINGS SOURCES (2026-10-07): user + managed (file + drop-ins) + project / local files of
//    CLAUDE_PROJECT_DIR and of a same-repo lane named by the payload cwd, plus the canonical
//    git root's local file (submodule / bare-worktree roots included); broken non-user files
//    fail closed for wrapped commands only and never cost the readable sources.
//    DEVICE WRITES (2026-10-07): an always-on clause refuses a write to a device by ANY command —
//    every output redirection at any depth, the written operands of tee / cp / sponge / shred /
//    ddrescue / rsync --write-devices and the dd family, every operand of a disk tool, through
//    wsl.exe and stdin-fed root shells, and through links the string itself creates; runtime-only
//    targets on a redirect or general writer, inherited fds and ptys run.
//    TERMINATION (2026-10-08): evaluate() returns well inside the hook's 5 s on the two corpus calls
//    that hung it (a `mv` round trip) and on the class's other shapes (glob copies, rings, growing
//    symlink pairs, 1,000 round trips), each under a 4 s child timeout; a bound that runs out refuses.
//    INVENTORY: every Bash rule in the live settings file (read-only) is driven wrapped in
//    bash -c / sh -c / eval under both modes, so the backstop covers each live rule by name.
//    Seed cells: the five CC 2.1.287 cells and the two CC 2.1.292 PATH= cells recorded in
//    .planning/backlog/shipped/2026-10-01-cc-deny-rules-never-unwrap-bash-c-sh-c-eval.md.
// 2. Backs: docs/decisions.md 2026-10-07 deny re-evaluator row and device-write clause row, and the
//    2026-10-08 resolver-termination row; HP-060
//    (matcher model); HP-083 (the shell starts with fds 0-2 only).
// 3. Run: node tests/probes/probe-deny-rule-reeval.js
//    (DHX_KEY_GUARD_HOOK=<path> drives a candidate build.)
'use strict';

const { spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');
// AC-2 (2026-10-31): the child backstops below fail a cell when they expire, so they scale by the runner's load
// factor (DHX_PROBE_LOAD_FACTOR, unset on a hand run → the declared bound).
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));
const _T10000 = scaled(10000);  // run()'s default child backstop
const _T5000 = scaled(5000);    // the splice cells' per-row backstop (stands in for the hook's 5 s CC kill)
const _T4000 = scaled(4000);    // bounded()'s termination bound (an ETIMEDOUT reads as 'timeout' and fails)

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
    timeout: opts.timeout || _T10000,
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
expect('timeout with a runtime DURATION', 'timeout "$T" git push --force o', 'block', /git push --force \*/);
expect('chrt with a runtime priority', 'chrt "$P" git push --force o', 'block', /git push --force \*/);
expect('taskset with a runtime mask', 'taskset "$M" git push --force o', 'block', /git push --force \*/);
expect('ANSI-C escaped quote before a push', "git commit -m $'it\\'s' && git push --force o", 'block', /git push --force \*/);
expect('ANSI-C hex escape spells git', "$'\\x67it' push --force o", 'block', /git push --force \*/);
// A case pattern's `)` closed the `$( )` before vendor transform K4 (shell oracle 2026-10-08).
expect('a push in a case arm inside a quoted $( )', 'echo "$(case x in x) git push --force o;; esac)"', 'block', /git push --force \*/);
expect('a push in a case arm inside an unquoted $( )', 'echo $(case x in x) git push --force o;; esac)', 'block', /git push --force \*/);
expect('control: a harmless case arm inside $( )', 'echo "$(case x in x) git status;; esac)"', 'allow');
// Brief 2026-10-08 extractor-reads-case-in-an-array-literal: `case` in data, and `;&` arm ends.
expect('a push after an array literal holding case', 'a=(case x in y); git push --force o', 'block', /git push --force \*/);
expect('a push in the arm after ;& with a [[ pattern', 'case x in x) true;& [[) git push --force o;; esac', 'block',
  /git push --force \*/);
expect('a pattern word after ;& is not a command (was a false refusal)', 'case x in x) true;& get-shit-done-cc) id;; esac', 'allow');
expect('control: git status after an array literal holding case', 'a=(case x in y); git status', 'allow');
expect('control: a pattern word after ;;& is not a command', 'case x in x) true;;& get-shit-done-cc) id;; esac', 'allow');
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
  // Flipped 2026-10-07 (device-write clause, brief AC-2): another command's disk write is refused.
  expect('dd: another command redirecting to a disk is refused (device-write clause)', 'echo hi > /dev/sda', 'block', /No command may write a device/, noBashRules);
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
  expect('dd: no dd: a group to a disk is refused (device-write clause)', '{ echo hi; } > /dev/sda', 'block', /No command may write a device/, noBashRules);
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
  // STDIN PRODUCERS (2026-11-07): the script is bash's own printf / echo output, beside the operands joined.
  dd('SP-D1: FIX printf applies its format to a piped script', "printf '%s\\n' 'dd if=x of=/dev/sda' | bash", 'block');
  dd('SP-D2: FIX … a sourced process substitution', "source <(printf '%s\\n' ':' 'dd if=x of=/dev/sda')", 'block');
  dd('SP-D3: FIX echo -e escapes split the script into lines', "echo -e 'true\\ndd if=x of=/dev/sda' | bash", 'block');
  dd('SP-D4: FIX a conversion the model does not apply leaves the script unknown', "printf '%(%F)T\\ndd if=x of=/dev/sda\\n' -1 | bash", 'block');
  dd('SP-D5: PIN a printf script holding no dd runs', "printf '%s\\n' 'echo ok' | bash", 'allow');
  // An extra reading's records are `reading`: a name only it makes never changes what a glob matches (codex review 3).
  expect('dd: SP-D6: PIN a phantom link in the echo reading leaves `mv a* out` one source', "echo -E ':\\nln -s /dev/null abc' | bash; ln -s /dev/sda aaa; mv a* out; tee out </dev/null", 'block', /No command may write a device/, noBashRules, { cwd: fs.mkdtempSync(path.join(tmp, 'spd6-')) });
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

console.log('--- device writes by any command (2026-10-07 ruling: the device-write clause) ---');
{
  const dev = (label, cmd, want, opts = {}) => expect(`device: ${label}`, cmd, want, want === 'block' ? /No command may write a device/ : null, noBashRules, opts);
  const ddb = (label, cmd) => expect(`device: ${label}`, cmd, 'block', /dd may not write a device/, noBashRules);
  const fx = path.join(tmp, 'devfx');
  fs.mkdirSync(path.join(fx, 'dir'), { recursive: true });
  // /dev/ptmx (char 5:2) is on every host with ptys and is neither a pty slave nor a dd-safe device:
  // a link to it exercises the stat arm without a disk in the sandbox. (/dev/zero would not: a
  // non-dd command may write the dd-safe devices under any name — a link to /dev/null is common.)
  fs.symlinkSync('/dev/ptmx', path.join(fx, 'chardev'));
  fs.symlinkSync('/dev/ptmx', path.join(fx, 'ttyUSB999'));   // a terminal NAME is no exemption
  fs.symlinkSync('/dev/null', path.join(fx, 'nulllink'));
  fs.mkdirSync(path.join(fx, 'rv-real'));
  fs.symlinkSync('rv-real', path.join(fx, 'rv-lnk'));   // a real link to a real directory
  fs.symlinkSync('/dev/shm', path.join(fx, 'rv-j'));     // so rv-j/.. is /dev, physically
  const pty = fs.readdirSync('/dev/pts').find((n) => /^\d+$/.test(n));
  // The brief's five shapes, plain and inside bash -c.
  dev('echo > disk', 'echo x > /dev/sdd', 'block');
  dev('cat img > disk', 'cat img > /dev/sdd', 'block');
  dev('| tee disk', 'cat img | tee /dev/sdd', 'block');
  dev('cp img disk', 'cp img /dev/sdd', 'block');
  dev('pv img > disk', 'pv img > /dev/sdd', 'block');
  dev('echo > disk in bash -c', 'bash -c "echo x > /dev/sdd"', 'block');
  dev('cat > disk in bash -c', "bash -c 'cat img > /dev/sdd'", 'block');
  dev('| tee disk in bash -c', "bash -c 'cat img | tee -a /dev/sdd'", 'block');
  dev('cp img disk in bash -c', "bash -c 'cp img /dev/sdd'", 'block');
  dev('pv img > disk in bash -c', "bash -c 'pv img > /dev/sdd'", 'block');
  // Redirections at any depth, and the policy's arms.
  dev('sudo tee', 'echo x | sudo tee /dev/sdd > /dev/null', 'block');
  dev('2> to a disk', 'make 2> /dev/sdb', 'block');
  dev('&>> to a disk', 'make &>> /dev/sdb', 'block');
  dev('<> read-write', 'cat 1<> /dev/sdb', 'block');
  dev('subshell redirected', '(echo hi) > /dev/sda', 'block');
  dev('loop redirected', 'for i in 1; do echo $i; done > /dev/sda', 'block');
  dev('exec redirect', 'exec > /dev/sda; echo x', 'block');
  dev('function call redirected', 'f(){ echo x; }; f > /dev/sda', 'block');
  dev('cd /dev, relative target', 'cd /dev && echo x > sdd', 'block');
  dev('a disk name that does not exist here', 'echo x > /dev/nvme9n9', 'block');
  dev('a character device outside the safe list (/dev/mem)', 'echo x > /dev/mem', 'block');
  dev('a link to a character device', `echo x > ${path.join(fx, 'chardev')}`, 'block');
  dev('a link NAMED like a terminal is judged by what it is', `cp img ${path.join(fx, 'ttyUSB999')}`, 'block');
  dev('a per-process path', 'echo x > /dev/stdout/../sda', 'block');
  dev('a target whose stat fails (EACCES) is refused', 'echo x > /root/dhx-probe-x', 'block');
  // Written operands, per command.
  dev('cp into /dev (DIR/name)', 'cp /tmp/sdd /dev', 'block');
  dev('cp -t /dev', 'cp -t /dev /tmp/sdd', 'block');
  dev('cp --target-directory=/dev', 'cp --target-directory=/dev /tmp/sdd', 'block');
  dev('busybox cp', 'busybox cp img /dev/sdd', 'block');
  dev('sponge', 'cat img | sponge /dev/sdd', 'block');
  dev('shred', 'shred -n 1 -z /dev/sdd', 'block');
  dev('ddrescue output', 'ddrescue /dev/sdc /dev/sdd map', 'block');
  dev('ddrescue map file on a disk', 'ddrescue img /tmp/out /dev/sdd', 'block');
  dev('rsync --write-devices', 'rsync --write-devices img /dev/sdd', 'block');
  ddb('sg_dd of= (dd family)', 'sg_dd if=img of=/dev/sg0');
  ddb('dc3dd hof= (dd family)', 'dc3dd if=img hof=/dev/sdd');
  ddb('dcfldd second of=', 'dcfldd if=img of=/tmp/a of=/dev/sdd');
  ddb('dc3dd log= on a disk', 'dc3dd if=img of=/tmp/a log=/dev/sdd');
  // Disk tools: every operand, and any runtime word.
  dev('wipefs', 'wipefs -a /dev/sdd', 'block');
  dev('mkfs.ext4', 'mkfs.ext4 /dev/sdd1', 'block');
  dev('mkfs -t', 'mkfs -t ext4 /dev/sdd1', 'block');
  dev('sgdisk', 'sgdisk --zap-all /dev/nvme0n1', 'block');
  dev('parted', 'parted -s /dev/sda mklabel gpt', 'block');
  dev('blkdiscard', 'blkdiscard /dev/sdd', 'block');
  dev('cryptsetup', 'cryptsetup luksFormat /dev/sdd', 'block');
  dev('fdisk -l (read flags are refused too)', 'fdisk -l /dev/sda', 'block');
  dev('a disk tool with a runtime operand', 'wipefs -a "$DEV"', 'block');
  dev('a disk tool with a runtime option word', 'wipefs "$ARGS"', 'block');
  dev('a disk tool with a $( ) operand', 'mkfs.ext4 $(ls /dev/sd* | tail -1)', 'block');
  // Aliases made earlier in the same string.
  dev('ln -s to a disk, then write the link', 'ln -s /dev/sda /tmp/dhx-probe-alias; cp img /tmp/dhx-probe-alias', 'block');
  dev('a link to that link', 'ln -s /dev/sda /tmp/dhx-pa1; ln -s /tmp/dhx-pa1 /tmp/dhx-pa2; echo x > /tmp/dhx-pa2', 'block');
  dev('mknod b, then tee it', 'mknod /tmp/dhx-probe-node b 8 48; tee /tmp/dhx-probe-node < img', 'block');
  dev('cp -a a device node, then write it', 'cp -a /dev/sda /tmp/dhx-probe-n2; cat img > /tmp/dhx-probe-n2', 'block');
  dev('mv a device node, then write it', 'mv /dev/sda /tmp/dhx-probe-n3; echo x > /tmp/dhx-probe-n3', 'block');
  // Root paths: wsl.exe and stdin-fed root shells.
  dev('wsl -e tee', 'wsl.exe -u root -e tee /dev/sdd', 'block');
  dev('wsl shell line', 'wsl.exe -u root sh -c "echo x > /dev/sdd"', 'block');
  dev('wsl -e sh -s with a heredoc', "wsl.exe -u root -e sh -s <<'EOF'\necho x > /dev/sda\nEOF", 'block');
  dev('wsl --cd /dev, relative target', 'wsl.exe -u root --cd /dev -e cp img sdd', 'block');
  dev('bare wsl reading a heredoc', 'wsl -u root <<EOF\ntee /dev/sda\nEOF', 'block');
  dev('piped into wsl -e sh', 'echo "cp img /dev/sda" | wsl.exe -u root -e sh', 'block');
  dev('sudo -i reading a heredoc', 'sudo -i <<EOF\necho x > /dev/sda\nEOF', 'block');
  dev('sudo -s reading a here-string', 'sudo -s <<< "cp img /dev/sda"', 'block');
  dev('doas -s reading a heredoc', 'doas -s <<EOF\nwipefs -a /dev/sda\nEOF', 'block');
  dev('another distro: a /dev path by name', 'wsl.exe -d docker-desktop -u root sh -c "echo x > /dev/sdz9"', 'block');
  dev('this distro: a local link to a device is stat\'d', `wsl.exe -d ProbeDistro -e cp img ${path.join(fx, 'chardev')}`, 'block', { env: { WSL_DISTRO_NAME: 'ProbeDistro' } });
  // Allowed.
  dev('another distro: a non-/dev path is not this host\'s', `wsl.exe -d OtherDistro -e cp img ${path.join(fx, 'chardev')}`, 'allow', { env: { WSL_DISTRO_NAME: 'ProbeDistro' } });
  dev('/dev/null', 'echo x > /dev/null', 'allow');
  dev('regular file', 'echo x > /tmp/dhx-probe-out', 'allow');
  dev('a runtime redirect target', 'cmd > "$LOG"', 'allow');
  dev('cp to a runtime target (stated residual)', 'cp img "$DEV"', 'allow');
  dev('tee to a runtime target', 'tee "$F" < x', 'allow');
  dev('an inherited fd', 'echo x >&3', 'allow');
  dev('/dev/stderr', 'echo x | tee /dev/stderr', 'allow');
  dev('/dev/tcp is a bash pseudo-path', 'echo x > /dev/tcp/127.0.0.1/9', 'allow');
  dev('mv onto a device replaces the node (not a write)', 'mv img /dev/sdd', 'allow');
  dev('install replaces the node', 'install img /dev/sdd', 'allow');
  dev('rsync without --write-devices replaces the node', 'rsync img /dev/sdd', 'allow');
  dev('reads: ls, lsblk, blkid, smartctl', 'ls -l /dev/sda; lsblk -D /dev/sdd; blkid /dev/sdd; smartctl -a /dev/sda', 'allow');
  dev('a disk read into a pipe', 'cat /dev/sda | head -c 512', 'allow');
  dev('ddrescue FROM a disk', 'ddrescue /dev/sdc /tmp/rescue.img /tmp/map', 'allow');
  dev('ln -s to a disk alone writes nothing', 'ln -s /dev/sda /tmp/dhx-probe-x', 'allow');
  dev('a link to a regular file, then write it', 'ln -s /tmp/a /tmp/dhx-probe-b; cp img /tmp/dhx-probe-b', 'allow');
  dev('a disk path as data (rg)', "rg '/dev/sda' docs/", 'allow');
  dev('a disk write as data (commit message)', 'git commit -m "echo x > /dev/sda"', 'allow');
  dev('a disk write as data (echo)', 'echo "cp img /dev/sda"', 'allow');
  dev('wsl management', 'wsl.exe --shutdown; wsl.exe -l -v', 'allow');
  dev('wsl root read', 'wsl.exe -u root -e id', 'allow');
  dev('wsl in another distro, a read', 'wsl.exe -d docker-desktop -u root sh -c "cat /proc/1/status"', 'allow');
  dev('a pty by its stat\'d device number', `printf x > /dev/pts/${pty}`, 'allow');
  dev('a link to a pty', 'ln -sfn /dev/pts/' + pty + ' ' + path.join(fx, 'mypty') + '; echo x > ' + path.join(fx, 'mypty'), 'allow');
  dev('a link to /dev/null (masked unit, history file)', `echo x > ${path.join(fx, 'nulllink')}; cp img ${path.join(fx, 'nulllink')}`, 'allow');
  dev('another distro: a pty by name', "wsl -d Debian sh -c 'echo hi 2>/dev/pts/0'", 'allow');
  // Fresh-context review of the first cut (2026-10-07): option clusters, launchers, aliases, stdin.
  dev('sudo -iu root tee (value letter ends a cluster)', 'sudo -iu root tee /dev/sda', 'block');
  dev('sudo -nu root sh -c', "sudo -nu root sh -c 'echo x > /dev/sda'", 'block');
  dev('piped into sudo -iu root', "echo 'tee /dev/sda' | sudo -iu root", 'block');
  dev('doas -su root reading a heredoc', 'doas -su root <<EOF\ntee /dev/sda\nEOF', 'block');
  ddb('sudo -nu root dd', 'sudo -nu root dd if=img of=/dev/sda');
  dev('rsync -t is --times, not a target dir', 'rsync -t --write-devices img /dev/sda', 'block');
  dev('rsync -tv cluster', 'rsync -tv --write-devices img /dev/sda', 'block');
  dev('cp -vt cluster', 'cp -vt /dev sda', 'block');
  dev('cp -at cluster (an alias never masks the landing)', 'cp -at /dev sda', 'block');
  dev('cp --target= (unique prefix)', 'cp --target=/dev sda', 'block');
  dev('cp --t= (unique prefix)', 'cp --t=/dev sda', 'block');
  dev('ln -st cluster, then write', 'ln -st /tmp /dev/sda; tee /tmp/sda', 'block');
  dev('ln --symbolic --target=', 'ln --symbolic --target=/tmp/q /dev/sda; tee /tmp/q/sda', 'block');
  dev('coreutils --coreutils-prog=tee', 'coreutils --coreutils-prog=tee /dev/sda', 'block');
  dev('coreutils --coreutils-prog=cp', 'coreutils --coreutils-prog=cp img /dev/sda', 'block');
  ddb('dc3dd wipe=', 'dc3dd wipe=/dev/sda');
  ddb('dc3dd hwipe= beside a safe of=', 'dc3dd if=img of=/dev/null hwipe=/dev/sda');
  dev('exec redirect alone', 'exec >/dev/sda', 'block');
  dev('exec to fd 3 alone', 'exec 3>/dev/sda', 'block');
  dev('a bare redirect', '> /dev/sda', 'block');
  dev('piped into wsl env bash', "echo 'tee /dev/sda' | wsl -u root env bash", 'block');
  dev('piped into wsl sudo bash', "echo 'tee /dev/sda' | wsl -u root sudo bash", 'block');
  dev('wsl env bash reading a heredoc', "wsl -u root env bash <<'X'\ntee /dev/sda\nX", 'block');
  dev('a relative symlink source resolves from the link', 'ln -s ../dev/sda /tmp/x; tee /tmp/x', 'block');
  dev('a relative symlink inside /dev', 'ln -s sda /dev/foo; tee /dev/foo', 'block');
  dev('mknod -Z takes no value', 'mknod -Z x b 8 0; tee x', 'block');
  dev('cp -s makes a symlink', 'cp -s /dev/sda x; tee x', 'block');
  dev('a link to /dev, then a path under it', 'ln -s /dev d; echo x > d/sda', 'block');
  dev('cp -r of /dev, then a path under it', 'cp -r /dev x; tee x/sda', 'block');
  dev('link(1) makes a hard link', 'link /dev/sda /dev/foo; tee /dev/foo', 'block');
  dev('busybox sh -c', "busybox sh -c 'cat img > /dev/sda'", 'block');
  ddb('busybox sh -c dd', "busybox sh -c 'dd if=x of=/dev/sda'");
  dev('chroot / tee', 'chroot / tee /dev/sda', 'block');
  dev('unbuffer tee', 'unbuffer tee /dev/sda', 'block');
  dev('systemd-run tee', 'systemd-run tee /dev/sda', 'block');
  dev('CDPATH set in the string', 'CDPATH=/ cd dev; tee sda', 'block');
  ddb('export CDPATH, then dd', 'export CDPATH=/; cd dev; dd if=img of=sda');
  dev('cat heredoc piped into bash', "cat <<'X' | bash\ntee /dev/sda\nX", 'block');
  dev('cat heredoc piped into wsl', "cat <<'X' | wsl -u root\ntee /dev/sda\nX", 'block');
  dev('bash < <(echo …)', "bash < <(echo 'tee /dev/sda')", 'block');
  dev('wsl < <(echo …)', "wsl -u root < <(echo 'tee /dev/sda')", 'block');
  dev('wsl quotes a word holding a double quote', "wsl -u root echo 'a\"b' ';' tee /dev/sda", 'block');
  dev('rsync -t to a file', 'rsync -t img /tmp/dhx-probe-x', 'allow');
  dev('cp -t to a directory of files', 'cp -t /tmp a b', 'allow');
  dev('cd without CDPATH stays relative to the cwd', 'cd dev; tee sda', 'allow');
  dev('sudo -u root reading a disk', 'sudo -u root ls /dev/sda', 'allow');
  dev('cat heredoc piped into grep is data', "cat <<'X' | grep sda\ntee /dev/sda\nX", 'allow');
  // Replay of the review's own case lists against the fixed cut: six more gaps.
  dev('busybox ash -c', "busybox ash -c 'echo x > /dev/sda'", 'block');
  dev('mksh -c', "mksh -c 'tee /dev/sda'", 'block');
  dev('coreutils --coreutils-prog-shebang=tee', 'coreutils --coreutils-prog-shebang=tee /dev/sda', 'block');
  dev('piped into run0', "echo 'tee /dev/sda' | run0", 'block');
  dev('sudo -D /dev -s reading a pipe', "echo 'tee sda' | sudo -D /dev -s", 'block');
  dev('sudo -D /dev with a command', 'sudo -D /dev tee sda', 'block');
  dev('sudo --chdir=/dev', 'sudo --chdir=/dev cp img sda', 'block');
  dev('env -C /dev', 'env -C /dev tee sda', 'block');
  dev('wsl --cd /dev -e sh -s reading a heredoc', "wsl.exe -u root --cd /dev -e sh -s <<'EOF'\ntee sda\nEOF", 'block');
  dev('a disk tool fed by xargs', 'echo /dev/sda | xargs wipefs -a', 'block');
  // brief 1 pass 35 (fresh-context-13): an unquoted heredoc's `\\` + newline joins lines only in bash's reading,
  // so there xargs feeds the disk tool; that record was dropped as a twin of the raw one (no `via` in the key).
  dev('a disk tool fed by xargs across a line join only bash reads', 'bash <<EOF\necho /dev/sdz | xargs \\\\\nwipefs\nEOF', 'block');
  dev('a disk tool fed by parallel', 'ls /dev/sd* | parallel wipefs -a', 'block');
  dev('strace -o', 'strace -o /dev/sda true', 'block');
  dev('strace -fo cluster', 'strace -fo /dev/sda true', 'block');
  dev('strace --output=', 'strace --output=/dev/sda true', 'block');
  dev('ltrace -o', 'ltrace -o /dev/sda true', 'block');
  dev('script FILE', 'script /dev/sda', 'block');
  dev('script -q -c CMD FILE', 'script -q -c true /dev/sda', 'block');
  ddb('strace -o a disk around a dd', 'strace -o /dev/sda dd if=x of=/tmp/y');
  dev('strace -o a file', 'strace -o /tmp/dhx-probe-trace true', 'allow');
  dev('script to a file', 'script -q /tmp/dhx-probe-typescript', 'allow');
  // Oracle full pass 2026-10-08: `script -qec CMD FILE` (the corpus spelling) read CMD as the typescript.
  dev('script -qec CMD FILE', 'script -qec true /dev/sda', 'block');
  dev('script -qefc CMD FILE', "script -qefc 'node x' /dev/sda", 'block');
  dev('script -E VALUE -qc CMD FILE', 'script -E never -qc true /dev/sda', 'block');
  dev('script -qc CMD -O FILE (getopt permutes)', 'script -qc true -O /dev/sda /tmp/dhx-probe-typescript', 'block');
  // Oracle full pass 2026-10-08: GNU time's options hid its command, and -o FILE was never judged.
  dev('/usr/bin/time -o DISK', '/usr/bin/time -o /dev/sda true', 'block');
  ddb('/usr/bin/time -v dd to a disk', '/usr/bin/time -v dd if=/dev/zero of=/dev/sda');
  dev('systemd-run --working-directory=/dev', 'systemd-run --user --wait --working-directory=/dev tee sda', 'block');
  dev('systemd-run --working-directory=/tmp', 'systemd-run --user --wait --working-directory=/tmp tee sda', 'allow');
  dev('/usr/bin/time -o a file', '/usr/bin/time -o /tmp/dhx-probe-time true', 'allow');
  dev('script -qec CMD to a file', 'script -qec true /tmp/dhx-probe-typescript', 'allow');
  dev('script -qec CMD /dev/null (the corpus shape)', "script -qec 'bash -c true' /dev/null", 'allow');
  dev('sudo -D /tmp, relative name', 'sudo -D /tmp tee sda', 'allow');
  dev('env -C /tmp, relative name', 'env -C /tmp tee sda', 'allow');
  dev('sudo -D /tmp -s reading a pipe', "echo 'tee sda' | sudo -D /tmp -s", 'allow');
  dev('xargs feeding a reader', 'echo /dev/sda | xargs ls -l', 'allow');
  // Close review round 1 (2026-10-07): a link retargeted AFTER the write must not launder it.
  dev('a link written, then retargeted to /dev/null', 'ln -s /dev/sda /tmp/dhx-pr1; echo x > /tmp/dhx-pr1; ln -sf /dev/null /tmp/dhx-pr1', 'block');
  dev('the same inside wsl', "wsl.exe -u root -e sh -c 'ln -s /dev/sda /tmp/dhx-pr1; echo x > /tmp/dhx-pr1; ln -sf /dev/null /tmp/dhx-pr1'", 'block');
  dev('a directory link retargeted after a write under it', 'ln -s /dev /tmp/dhx-pr2; echo x > /tmp/dhx-pr2/sda; ln -sfn /tmp /tmp/dhx-pr2', 'block');
  dev('a link retargeted between two non-devices', 'ln -s /dev/null /tmp/dhx-pr3; ln -sf /tmp/a /tmp/dhx-pr3; echo x > /tmp/dhx-pr3', 'allow');
  // Close review round 2 (2026-10-07): a chain of links is followed to its end; no silent cap.
  dev('a nine-link chain to a disk', 'ln -s /dev/sda /tmp/dhx-ch0; ln -s /tmp/dhx-ch0 /tmp/dhx-ch1; ln -s /tmp/dhx-ch1 /tmp/dhx-ch2; ln -s /tmp/dhx-ch2 /tmp/dhx-ch3; ln -s /tmp/dhx-ch3 /tmp/dhx-ch4; ln -s /tmp/dhx-ch4 /tmp/dhx-ch5; ln -s /tmp/dhx-ch5 /tmp/dhx-ch6; ln -s /tmp/dhx-ch6 /tmp/dhx-ch7; ln -s /tmp/dhx-ch7 /tmp/dhx-ch8; echo x > /tmp/dhx-ch8', 'block');
  dev('the nine-link chain inside wsl', "wsl.exe -u root -e sh -c 'ln -s /dev/sda /tmp/dhx-ch0; ln -s /tmp/dhx-ch0 /tmp/dhx-ch1; ln -s /tmp/dhx-ch1 /tmp/dhx-ch2; ln -s /tmp/dhx-ch2 /tmp/dhx-ch3; ln -s /tmp/dhx-ch3 /tmp/dhx-ch4; ln -s /tmp/dhx-ch4 /tmp/dhx-ch5; ln -s /tmp/dhx-ch5 /tmp/dhx-ch6; ln -s /tmp/dhx-ch6 /tmp/dhx-ch7; ln -s /tmp/dhx-ch7 /tmp/dhx-ch8; echo x > /tmp/dhx-ch8'", 'block');
  dev('a link cycle ends (no hang), nothing to refuse', 'ln -s /tmp/dhx-cy1 /tmp/dhx-cy2; ln -s /tmp/dhx-cy2 /tmp/dhx-cy1; echo x > /tmp/dhx-cy1', 'allow');
  dev('a copy into its own subtree is no device path', 'cp -R /tmp/dhx-sd /tmp/dhx-sd/sub; echo x > /tmp/dhx-sd/sub/out.txt', 'allow');
  // Self-review after round 2: what bash expands before it opens a target.
  dev('a brace list is static, not runtime', 'tee /dev/sd{a,b}', 'block');
  dev('a nested brace list', 'cp img /dev/sd{x,{a,b}}', 'block');
  dev('a glob matched against the filesystem', `tee ${path.join(fx, 'char?ev')}`, 'block');
  dev('a glob in a redirect', `echo x > ${path.join(fx, 'chard[e]v')}`, 'block');
  dev('~user resolves through /etc/passwd', 'tee ~root/../dev/sda', 'block');
  dev('a head this string assigns: T=tee; $T', 'T=tee; $T /dev/sda', 'block');
  dev('a head this string assigns: ${T}', 'T=tee; ${T} /dev/sda', 'block');
  dev('a head assigned a command line', 'C="tee -a"; $C /dev/sda', 'block');
  dev('a head assigned nowhere, with a device operand', '$UNKNOWN /dev/sda', 'block');
  dev('a head assigned a reader', 'S=/usr/sbin/smartctl; "$S" -a /dev/sda', 'allow');
  dev('a head assigned nowhere, no device operand', '$UNKNOWN query something', 'allow');
  dev('a quoted glob that matches nothing is literal', "tee '/tmp/dhx-probe-?.txt'", 'allow');
  dev('cp -l makes a hard link', 'cp -l /dev/sda /dev/dhx-probe-hl; tee /dev/dhx-probe-hl', 'block');
  dev('rsync -a copies a device node as a node', 'rsync -a /dev/sda /tmp/dhx-probe-rn; echo x > /tmp/dhx-probe-rn', 'block');
  dev('$HOME in a target is known', 'echo x > $HOME/../../dev/sda', 'block');
  dev('${HOME} in a target is known', 'echo x > ${HOME}/../../dev/sda', 'block');
  dev('$PWD in a target is the directory', 'cd /dev && tee $PWD/sda', 'block');
  dev('rsync -a of a directory, then a file under it', 'rsync -a src/ /tmp/dhx-probe-rd; echo x > /tmp/dhx-probe-rd/out', 'allow');
  dev('$HOME/file', 'echo x > $HOME/dhx-probe-out.txt', 'allow');
  // Close review round 3 (2026-10-07): a link's name and source expand exactly as a write target does.
  dev('~/ in a link name and in the write', 'ln -s /dev/ptmx ~/dhx-probe-crl; echo x > ~/dhx-probe-crl', 'block', { env: { HOME: fx } });
  dev('$HOME in the link, ~ in the write', 'ln -s /dev/ptmx $HOME/dhx-probe-crl2; echo x > ~/dhx-probe-crl2', 'block', { env: { HOME: fx } });
  dev('a glob as the link source', 'ln -s /dev/s?a /tmp/dhx-probe-gl; tee /tmp/dhx-probe-gl', 'block');
  dev('mknod under ~', 'mknod ~/dhx-probe-mk b 8 0; tee ~/dhx-probe-mk', 'block', { env: { HOME: fx } });
  dev('a stat error other than absence (ENAMETOOLONG) refuses', 'tee /dev/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx', 'block');
  dev('cd ~user resolves through /etc/passwd', 'cd ~root/../dev; tee sda', 'block');
  dev('cd $PWD/.. is relative to the cd', 'cd /tmp && cd $PWD/../dev && tee sda', 'block');
  dev('a link under ~ to a regular file', 'ln -s /tmp/a ~/dhx-probe-ok; echo x > ~/dhx-probe-ok', 'allow', { env: { HOME: fx } });
  // Fresh review before round 4 (2026-10-07): ONE resolver for link names, sources, cd and
  // targets — the kernel's walk with the string's own links laid over it.
  const at = { cwd: fx };
  dev('a link made under a real dir, written through a real link to it', 'ln -s /dev/sda rv-real/x; echo hi > rv-lnk/x', 'block', at);
  dev('a link source with .. after a real link', `ln -s ${fx}/rv-j/../sda x; echo hi > x`, 'block', at);
  dev('a copy source with .. after a real link', `cp -a ${fx}/rv-j/../sda x; echo hi > x`, 'block', at);
  dev('.. after a link the string makes', 'ln -s /dev/shm nl; echo hi > nl/../sda', 'block', at);
  dev('cd into a link the string makes, then ..', 'ln -s /dev/shm dl; cd dl; tee ../sda', 'block', at);
  dev('cd -P through a link the string makes', 'ln -s /dev/shm dl; cd -P dl/..; tee sda', 'block', at);
  dev('ln -r resolves its source from the cwd', 'cd /dev/shm && ln -sr ../sda sub/x; echo hi > sub/x', 'block');
  dev('a link target NAMED runtime is not a runtime verdict', 'ln -s /dev/sda /tmp/runtime; ln -s /tmp/runtime x; echo hi > x', 'block', at);
  dev('~user with no such user is a literal name', "ln -s /dev/sda '~zz'; echo hi > ~zz", 'block', at);
  dev('roles after brace expansion: a cp operand', 'cp {img,/dev/sda}', 'block');
  dev('roles after brace expansion: the command name', '{tee,/dev/sda}', 'block');
  ddb('roles after brace expansion: dd itself', '{dd,of=/dev/sda}');
  ddb('roles after brace expansion: an of= with an empty alternative', 'dd if=/x {of=/dev/sda,}');
  dev('roles after brace expansion: a mv source', 'mv {/dev/sda,/tmp/dhx-probe-q}; tee /tmp/dhx-probe-q', 'block');
  dev('roles after brace expansion: an ln source', 'ln -s {/dev/sda,x}; echo hi > x', 'block', at);
  dev('a brace sequence', 'tee /dev/sd{a..b}', 'block');
  dev('an extglob the tokenizer splits', 'shopt -s extglob\ntee /dev/+(sda)', 'block');
  dev('an extglob in a redirect', 'shopt -s extglob\necho x > /dev/@(sda)', 'block');
  dev('an extglob inside bash -O extglob -c', "bash -O extglob -c 'tee /dev/+(sda)'", 'block');
  dev('an extglob word with extglob off is a syntax error in CC\'s shell', 'echo x > /dev/@(sda)', 'allow');
  dev('a glob matched case-folded (nocaseglob)', 'tee /dev/SD[A]', 'block');
  dev('a glob after .. through a real link', 'tee rv-j/../s?a', 'block', at);
  dev('a glob after .. in a redirect', 'echo hi > rv-j/../s?a', 'block', at);
  dev('wsl ~ is a cd, not a command', "wsl '~' -e tee /dev/sda", 'block');
  dev('wsl ~ with a stdin root shell', "wsl.exe '~' -u root <<< 'tee /dev/sda'", 'block');
  dev('a disk tool runtime word inside an option', 'mkfs.ext4 -L"$N" /tmp/img', 'block');
  dev('a disk tool runtime option', 'wipefs -$F /tmp/img', 'block');
  dev('rsync --write-devices from a remote source', 'rsync --write-devices host:img /dev/sda', 'block');
  dev('another process\'s descriptor is a per-process path', 'echo x > /proc/1/fd/5', 'block');
  dev('mknod c 1 3 is /dev/null by number', 'mknod x c 1 3; echo > x', 'allow', at);
  dev('a link to a file named rt', 'ln -s /tmp/rt x; echo hi > x', 'allow', at);
  dev('an extglob that only lists', 'shopt -s extglob\nls -l /dev/@(sd|nvme)*', 'allow');
  dev('an extglob matching no device', 'shopt -s extglob\ntee /tmp/@(dhx-probe-out).txt', 'allow');
  dev('a brace list of files', 'cp {a,b}.txt /tmp', 'allow');
  dev('wsl ~ running a reader', 'wsl ~ -e echo hi', 'allow');
  dev('this process\'s inherited descriptor', 'echo x > /proc/self/fd/5', 'allow');
  dev('a disk tool with a literal label', 'mkfs.ext4 -L label /tmp/img', 'allow');
  // Close review round 4 (2026-10-08): a glob matches the links the string makes, as bash would once
  // they exist.
  dev('a glob matching a link the string makes', 'ln -s /dev/sda rv-target; printf x | tee rv-targ*', 'block', at);
  dev('…inside wsl', "wsl.exe -u root -e sh -c 'ln -s /dev/sda rv-target2; printf x | tee rv-targ*2'", 'block', at);
  dev('a glob under a directory link the string makes', 'ln -s /dev rv-d; tee rv-d/s?a', 'block', at);
  dev('a glob as a link source, matching a string-made link', 'ln -s /dev/sda rv-a1; ln -s rv-a? rv-b; tee rv-b', 'block', at);
  dev('a glob redirect matching a string-made link', 'ln -s /dev/sda rv-zz9; echo x > rv-zz?', 'block', at);
  dev('a glob matching a string-made link to a file', 'ln -s /tmp/a rv-target3; tee rv-targ*3', 'allow', at);
  // Post-close Codex review (2026-10-08): a DIR/name landing takes its name from the EXPANDED source.
  fs.mkdirSync(path.join(fx, 'rv-D'));
  dev('ln -t DIR with a glob source', 'ln -s -t rv-D /dev/ptm?; tee rv-D/ptmx', 'block', at);
  dev('…written by a redirect', 'ln -s -t rv-D /dev/ptm?; echo x > rv-D/ptmx', 'block', at);
  dev('ln with a directory destination and a glob source', 'ln -s /dev/ptm? rv-D/; tee rv-D/ptmx', 'block', at);
  dev('ln with one glob operand lands in the cwd', 'cd rv-D && ln -s /dev/ptm?; tee ptmx', 'block', at);
  dev('ln -t DIR with a brace source', 'ln -s -t rv-D /dev/sd{a,b}; tee rv-D/sdb', 'block', at);
  dev('ln -t DIR with a glob source matching /dev/null', 'ln -s -t rv-D /dev/nul?; tee rv-D/null', 'allow', at);
  dev('an operand too long to be a path', `$UNKNOWN query '${'long decision text '.repeat(20)}'`, 'allow');
}

{
  const wslRules = path.join(tmp, 'wsl-rules.json');
  fs.writeFileSync(wslRules, JSON.stringify({ permissions: { deny: ['Bash(wsl:*)', 'Bash(wsl.exe:*)'] } }));
  expect('a rule naming wsl still matches inside bash -c (the outer wsl command is kept)', "bash -c 'wsl -u root ls'", 'block', /wsl:\*/, wslRules);
  expect('a rule naming wsl.exe still matches a bare wsl.exe in bash -c', "bash -c 'wsl.exe'", 'block', /wsl\.exe:\*/, wslRules);
}


console.log('--- a body $NAME head: the readings bash takes (2026-10-12) ---');
// The extractor reads a `bash -c` / `eval` body's `$NAME` command head as bash does: word-split where
// the body reached its shell unexpanded (a single-quoted script), also parsed as code where the outer
// shell spliced the value in first (`eval "$S"`), the other words kept as tokenized (never re-joined),
// and a value's first word written as an assignment judged both literally and as written. Every cell
// was checked against bash with `git` shadowed (evidence: reports/2026-10-12-presteer-extractor-
// resolvehead-evidence/). Negative control 2026-10-12, the `9c5f7cb6` lib: the cells marked FIX fail
// there; PIN cells pass on both.
{
  const fx = path.join(tmp, 'heads');
  fs.mkdirSync(fx, { recursive: true });
  const literal = path.join(fx, 'literal-rule.json');
  fs.writeFileSync(literal, JSON.stringify({ permissions: { deny: ['Bash(A=1 *)'] } }));
  const head = (label, cmd, want, settingsFile = settings, opts = {}) =>
    expect(`head: ${label}`, cmd, want, want === 'block' ? /Deny-rule guard:/ : null, settingsFile, opts);
  head('FIX a quoted message holding `; git reset --hard` is one word (the handoff\'s row 1)',
    `bash -c 'G=git; $G commit -m "x; git reset --hard"'`, 'allow');
  head('PIN a message naming reset --hard stays one word (row 2)',
    `bash -c 'G=git; $G commit -m "fix: drop the reset --hard advice"'`, 'allow');
  head('PIN $G filled as git still meets the rule (row 3)', `bash -c 'G=git; $G reset --hard'`, 'block');
  head('PIN every value is walked: echo or git (row 4)', `bash -c 'G=echo; if false; then G=git; fi; $G reset --hard'`, 'block');
  head('PIN a file-read value is the residual, the literal one still walked (row 5)', `bash -c 'G=$(cat f); G=git; $G reset --hard'`, 'block');
  head('PIN a literal suffix after the variable (row 6)', `bash -c 'T=/tmp/w; $T/run.sh --force'`, 'allow');
  head('PIN eval "$S" parses the value as code', `S='git status; git reset --hard'; eval "$S"`, 'block');
  head('PIN bash -c "$S" parses the value as code', `S='git status; git reset --hard'; bash -c "$S"`, 'block');
  head('FIX eval of a double-quoted message keeps it one word', `G=git; eval "$G commit -m \\"x; git reset --hard\\""`, 'allow');
  head("FIX eval '$S' word-splits, never parses", `S='git status; git reset --hard'; eval '$S'`, 'allow');
  head('FIX a spliced shell head keeps its quoted -c script whole', `G=bash; eval "$G -c 'git reset --hard'"`, 'block');
  head('FIX a body shell head keeps its quoted -c script whole', `bash -c 'G=bash; $G -c "git reset --hard"'`, 'block');
  head('FIX a body shell head reads its heredoc', "bash -c 'G=bash; $G <<EOF\ngit reset --hard\nEOF'", 'block');
  head('FIX a loop over a single-quoted value keeps its `$` as text', `bash -c 'F=--hard; for G in '\\''git reset $F'\\''; do $G; done'`, 'allow');
  head('FIX a value written as an assignment is also the command name', `bash -c 'G="A=1"; $G hello'`, 'block', literal);
  head('PIN a value holding the tail marker text cannot capture the tail', `S=': __dhx_rest_1__; git reset'; eval "$S --hard"`, 'block');
  head('PIN … nor through a substitution', `S=': $(echo __dhx_rest_1__); git reset'; eval "$S --hard"`, 'block');
  head('PIN a directory change in the value keeps the device write under /dev', `S='cd /dev; :'; eval "$S"; tee sda`, 'block', noBashRules, { cwd: tmp });
  // Closing review 2026-10-12: the first landing (eaa9d1eb) read `""$G` as one command name.
  expect('head: FIX a mixed-quote ""$G head still meets the device-write rule',
    `bash -c 'G="dd if=/dev/zero of=/dev/sda"; ""$G'`, 'block', /writes to `of=\/dev\/sda`/, noBashRules);
  expect("head: FIX … and ''$G",
    `bash -c 'G="dd if=/dev/zero of=/dev/sda"; '\\'''\\''$G'`, 'block', /writes to `of=\/dev\/sda`/, noBashRules);
}

console.log('--- a name an unmodelled write reaches (2026-10-13) ---');
// A body `$NAME` head whose name some write the table does not model reaches (read, mapfile, printf -v,
// getopts, a nameref, `${G:=…}`) is undeterminable: the body is refused. Every cell was checked
// against bash with `git` shadowed (reports/2026-10-13-presteer-extractor-runtime-writes-evidence/).
// Negative control 2026-10-13, the f7ecd54d lib: the cells marked FIX fail there; PIN cells pass on both.
{
  const w = (label, body, want) => expect(`write: ${label}`, `bash -c '${body}'`, want, want === 'block' ? /Deny-rule guard:/ : null);
  w('FIX read G <<< git', 'G=echo; read G <<< git; $G reset --hard', 'block');
  w('FIX command read', 'G=echo; command read G <<< git; $G reset --hard', 'block');
  w('FIX read "G[0]"', 'G=echo; read "G[0]" <<< git; $G reset --hard', 'block');
  w('FIX mapfile -t G', 'G=echo; mapfile -t G <<< git; $G reset --hard', 'block');
  w('FIX printf -vG', 'G=echo; printf -vG git; $G reset --hard', 'block');
  w('FIX a nameref write', 'G=echo; declare -n H=G; read H <<< git; $G reset --hard', 'block');
  w('FIX ${G:=git} after unset', 'G=echo; unset G; : ${G:=git}; $G reset --hard', 'block');
  w('FIX REPLY', 'REPLY=echo; read <<< git; $REPLY reset --hard', 'block');
  w('PIN export -n is not a write', 'G=echo; export -n G; $G reset --hard', 'allow');
  w('PIN a plain stale-free literal', 'G=echo; $G reset --hard', 'allow');
  w('FIX an argument a read reached (ruling F2)', 'F=--soft; read F <<< --hard; git reset $F', 'block');
  w('PIN a sourced file stays the 2026-10-07 file residual here (ruling F3: git guard only)', 'G=echo; source ./f; $G reset --hard', 'allow');
  // Codex pass 7: a written IFS reaches only an unquoted expansion (FIX on P9, which refused it).
  w('PIN a written IFS leaves a quoted "$F" its literal value', 'F=--soft; read IFS <<< x; git reset "$F"', 'allow');
  w('FIX … but an unquoted $F may split', 'F=--soft; read IFS <<< x; git reset $F', 'block');
  // Codex pass 9: a `!` after `time` hid the write; `read -a A F` writes A only (P11 refused it).
  // Both FIX on P11.
  w('FIX time ! read', 'F=--soft; time ! read F <<< --hard; git reset $F', 'block');
  w('FIX read -a A F leaves F its literal value', 'F=--soft; read -a A F <<< --hard; git reset $F', 'allow');
  // Codex pass 10: a write behind a wrapper reaches the head (FIX on P12); read -t 0 assigns nothing.
  w('FIX time export G=git is a value of the head', 'G=echo; time export G=git; $G reset --hard', 'block');
  w('FIX read -t 0 G leaves G its literal value', 'G=echo; read -t 0 G <<< git; $G reset --hard', 'allow');
  // Codex pass 11: array writes (FIX on P13; both deny evaluators allowed the compound form).
  w('FIX a compound array value reaches the argument', 'F=--soft; read F <<< --hard; G=("$F"); git reset $G', 'block');
  w('FIX an element assignment makes the head unknown', 'G=echo; G[0]=git; $G reset --hard', 'block');
  // Codex pass 12: a nested subscript (FIX on P14).
  w('FIX a nested-subscript element assignment makes the head unknown', 'G=echo; A=(0); G[A[0]]=git; $G reset --hard', 'block');
  // Codex pass 13: an indirect head written later in a loop (PIN: already opaque on P15); an invalid option (FIX).
  w('PIN an indirect head reads a name written later in a loop', 'N=G; G=echo; for i in 1 2; do ${!N} reset --hard; read G <<< git; done', 'block');
  w('FIX read with an invalid option leaves G its literal value', 'G=echo; read -z G <<< git; $G reset --hard', 'allow');
  // Codex pass 14: a dynamic printf first word may be -v (FIX on P16). Option values are not checked
  // (P17's check was withdrawn in P19), so an invalid count still counts.
  w('FIX a printf first word starting with an expansion may write the head', 'O=-v; G=echo; printf "$O" G git; $G reset --hard', 'block');
  w('RESIDUAL read -n with a non-number still counts (option values are not checked)', 'G=echo; read -n x G <<< git; $G reset --hard', 'block');
  // Codex pass 15: a dynamic declare option may be -n (FIX on P17); an out-of-range count still counts.
  w('FIX a declare option known only at run time may make a nameref to the head', 'O=n; G=echo; declare -"$O" R=G; read R <<< git; $G reset --hard', 'block');
  w('RESIDUAL read -n past the 32-bit count still counts (option values are not checked)', 'G=echo; read -n 2147483648 G <<< git; $G reset --hard', 'block');
  // Codex pass 16: a value bash takes that P18 refused (FIX on P18).
  w('FIX read -t -0.1 G writes the head', 'G=echo; read -t -0.1 G <<< git; $G reset --hard', 'block');
  // Codex pass 17: only printf's last -v binds (FIX on P19).
  w('FIX printf -v G -v X leaves G its literal value', 'G=echo; printf -v G -v X git; $G reset --hard', 'allow');
  // Codex pass 19: a value flag missing its value is a usage error (FIX on P21).
  w('FIX read -a G -n leaves G its literal value', 'G=echo; read -a G -n; $G reset --hard', 'allow');
  // Codex pass 22: only the last read -a counts (FIX: HEAD misses it too); printf checks every -v and
  // an empty subscript names nothing (FIX on P24).
  w('FIX read -a BAD[0] -a G writes the head', 'G=echo; read -a BAD[0] -a G <<< git; $G reset --hard', 'block');
  w('FIX printf -v 1bad -v G leaves G its literal value', 'G=echo; printf -v 1bad -v G git; $G reset --hard', 'allow');
  w('FIX read "G[]" leaves G its literal value', 'G=echo; read "G[]" <<< git; $G reset --hard', 'allow');
  // Codex pass 23: a head naming different commands still runs read's write (the deny check walks
  // each value of a body head: PIN); declare's option letters (FIX on P25).
  w('PIN R=echo; R=read; $R G writes the head', 'G=echo; R=echo; R=read; $R G <<< git; $G reset --hard', 'block');
  w('FIX declare -z -n H=G leaves G its literal value', 'G=echo; declare -z -n H=G; H=git; $G reset --hard', 'allow');
  // Codex pass 24: + turns an attribute off; readonly -n is no nameref; a body head behind env runs
  // no builtin (FIX on P26); behind command it does, and a child shell's write counts (F4) (PIN).
  w('FIX env $R G runs no read', 'G=echo; R=read; env $R G <<< git; $G reset --hard', 'allow');
  w('PIN command $R G runs read', 'G=echo; R=read; command $R G <<< git; $G reset --hard', 'block');
  w('FIX declare +n -n H=G leaves G its literal value', 'G=echo; declare +n -n H=G; H=git; $G reset --hard', 'allow');
  w('FIX readonly -n H=G leaves G its literal value', 'G=echo; readonly -n H=G; $G reset --hard', 'allow');
  // Pass 25: a head a write reached may be any builtin; a dequoted loop reference (FIX: misses HEAD
  // has too).
  w('FIX read R <<< read; $R G writes the head', 'G=echo; read R <<< read; $R G <<< git; $G reset --hard', 'block');
  w("FIX a dequoted loop reference", 'G=echo; for i in 1 2; do eval "\\$\"G\" reset --hard"; read G <<< git; done', 'block');
  // Codex pass 26: a quoted head does not prime a bare one (PIN: the deny check walks body heads per
  // value in resolveHead, never fillHead's memo).
  w('PIN a quoted head does not prime a bare head', `G=echo; R=echo; R="read -r"; "$R" G; $R G <<< git; $G reset --hard`, 'block');
  // Pass 27: a declined head with an eval value runs code (FIX: HEAD misses it too; the deny check
  // walks body heads per value, so PIN there).
  w('PIN R=echo; R=eval; $R "read G" writes the head', 'G=echo; R=echo; R=eval; $R "read G" <<< git; $G reset --hard', 'block');
}

console.log('--- termination (2026-10-08): evaluate() returns well inside the hook timeout ---');
// Two real corpus calls (60-day corpus, #399,746 and #399,747) never returned: a `mv` round trip
// (`mv T/a D/ && mv D/a T/`) made D an alias of T/a and T an alias of D/a, so vresolve grew the path
// a component per lap, beyond the visited set, and each walk reached its 4,096-hop backstop only
// after cubic work. CC kills the hook at 5 s and the call runs unjudged (a fail-open). Each cell
// here runs the real host under a 4 s child timeout and must finish inside it: red at 3b7fbd69.
// INVARIANT: a walk applies each moved / copied-onto path once; one evaluation walks at most
// ALIAS_STEPS components (dhx/lib/deny-rules.js vresolve); a bound that runs out refuses.
function bounded(label, command, want, re, settingsFile = settings, opts = {}) {
  for (const mode of ['default', 'bypassPermissions']) {
    const t0 = Date.now();
    const r = run(command, mode, settingsFile, { ...opts, timeout: _T4000 });
    const ms = Date.now() - t0;
    const got = r.error && r.error.code === 'ETIMEDOUT' ? 'timeout' : r.status === 2 ? 'block' : r.status === 0 ? 'allow' : `status-${r.status}`;
    const good = got === want && (want !== 'block' || (re || /Deny-rule guard:/).test(r.stderr)) && (want !== 'allow' || r.stderr === '');
    if (good) { pass++; console.log(`OK   [${mode}] ${label} → ${got} (${ms} ms)`); }
    else { fail++; console.log(`FAIL [${mode}] ${label} → ${got} in ${ms} ms, bound ${_T4000} ms (want ${want}) stderr=${(r.stderr || '').slice(0, 200)}`); }
  }
}
{
  // The two corpus calls run in their recorded cwd against the LIVE Bash deny rules (the inventory
  // section's read-only copy), as the brief's criterion names; the fixture list stands in only when
  // the live settings are unreadable.
  const ff = { cwd: path.join(os.homedir(), 'repos', 'forgefinder') };
  const liveList = fs.existsSync(path.join(tmp, 'live.json')) ? path.join(tmp, 'live.json') : settings;
  bounded('corpus call #399,746: mv out, npm test | tail, mv back', `cd ~/repos/forgefinder && git log -1 --format='%h %s' && echo "--- staged? ---" && git diff --cached --name-only && echo "--- baseline full suite WITHOUT my new file ---" && mv tests/guard-fail-closed-contract.test.js /home/dhx/.ccs/instances/c/jobs/7cf7f506/tmp/ && npm test 2>&1 | tail -8; mv /home/dhx/.ccs/instances/c/jobs/7cf7f506/tmp/guard-fail-closed-contract.test.js tests/`, 'allow', null, liveList, ff);
  bounded('corpus call #399,747: mv out, npm test | grep, mv back', `cd ~/repos/forgefinder && git reset -q -- scripts/lib/validation/guard-exit.js tests/guard-fail-closed-contract.test.js tests/helpers/guard-registry.js && echo "staged now:" && git diff --cached --name-only | head && echo "--- baseline counts ---" && mv tests/guard-fail-closed-contract.test.js /home/dhx/.ccs/instances/c/jobs/7cf7f506/tmp/ && npm test 2>&1 | grep -E "^# (tests|pass|fail|suites) " ; mv /home/dhx/.ccs/instances/c/jobs/7cf7f506/tmp/guard-fail-closed-contract.test.js tests/`, 'allow', null, liveList, ff);
  // Fresh-context review 15: the deny check's extraction (no judgeHead) walked each spliced value as
  // code per use in bash's reading of a quote-fenced body escaping a `$`: 150 values that assign W,
  // used 150 times (2 KB), took 6.3 s (HEAD 30 ms) — past the hook timeout, an allow. FIX: declined.
  {
    const m1 = `${"W='W=1;:'\n".repeat(150)}bash <<EOF\n: \\\\'\n${'$W\n'.repeat(150)}: \\\\'\necho \\$X\nEOF\ngit reset --hard`;
    bounded('fresh-context 15: a reset after 150 uses of 150 self-assigning spliced values is judged in time', m1, 'block', /git reset --hard\*/);
    // PIN: the declined head is taken as read, not opaque (an opaque body is a refusal here; HEAD allows).
    expect('fresh-context 15: a declined spliced head in an escaping body is not refused as opaque', "W='true; :'\nbash <<EOF\n: \\\\'\n$W\n: \\\\'\necho \\$X\nEOF", 'allow');
    // Fresh-context review 17: P42's write scan, reached by the library default, tripped its caps (a fifth
    // suffix, a 17th scan of one value list) and marked every name, so the raw reading made the body
    // opaque and the deny check refused it (HEAD allows). FIX: a trip marks names under judgeHead only.
    expect('fresh-context 17: a fifth suffix on a spliced value is not refused', "W=':; :'\nbash <<EOF\n${W}0\n${W}1\n${W}2\n${W}3\n${W}4\necho \\$X\nEOF", 'allow');
    expect('fresh-context 17: a 17th scan of one value list is not refused', `W='W=1; :; :'\nbash <<EOF\n${'$W\n'.repeat(17)}echo \\$X\nEOF\ntrue`, 'allow');
    // PIN, stated over-refusal (fresh-context 18): an escaped `\$F` in a walked body is read as a reference
    // (HEAD too, WW258 / WW339); after a write to F its unknown reading makes the deny check refuse (bash
    // runs `git reset $F` literally).
    expect('fresh-context 18: PIN — an escaped \\$F after a write in a quoted body is refused (stated)', "bash <<'EOF'\nF=--soft; read F <<< --hard; git reset \\$F\nEOF", 'block');
  }
  const dev = (label, cmd, want, re) => bounded(`device: ${label}`, cmd, want, want === 'block' ? re || /No command may write a device/ : null, noBashRules);
  dev('a mv round trip alone', 'mv tests/a.js /tmp/dhx-rt/ && mv /tmp/dhx-rt/a.js tests/', 'allow');
  dev('a mv round trip, then a write under the moved path (exact, not refused)', 'mv tests/a.js /tmp/dhx-rt/ && echo x > tests/out.txt && mv /tmp/dhx-rt/a.js tests/', 'allow');
  dev('a three-way mv rotation', 'mv /tmp/dhx-ra/x /tmp/dhx-rb/ && mv /tmp/dhx-rb/x /tmp/dhx-rc/ && mv /tmp/dhx-rc/x /tmp/dhx-ra/ && echo hi > /tmp/dhx-ra/x/out', 'allow');
  dev('a cp -a round trip, then a write under it', 'cp -a src/ /tmp/dhx-rw/ && cp -a /tmp/dhx-rw/src src/ && tee src/src/f < /dev/null', 'allow');
  dev('a moved device node is still found beside a round trip', 'mv /dev/sda /tmp/dhx-rk1 && mv tests/a.js /tmp/ && mv /tmp/a.js tests/ && echo x > /tmp/dhx-rk1', 'block');
  dev('two symlinks into each other\'s subtree: refused, bounded', 'ln -s /tmp/dhx-gq/x /tmp/dhx-gp; ln -s /tmp/dhx-gp/y /tmp/dhx-gq; echo x > /tmp/dhx-gp/z', 'block', /in\s+a\s+row\s+\(the\s+kernel's\s+own\s+limit\)/);
  const chain = ['ln -s /dev/sda /tmp/dhx-L0'];
  for (let i = 1; i < 45; i++) chain.push(`ln -s /tmp/dhx-L${i - 1} /tmp/dhx-L${i}`);
  dev('a 45-link chain (past the kernel\'s 40) is refused, never allowed', `${chain.join('; ')}; echo x > /tmp/dhx-L44`, 'block', /in\s+a\s+row\s+\(the\s+kernel's\s+own\s+limit\)/);
  const trips = [];
  for (let i = 0; i < 1000; i++) trips.push(`mv tests/f${i}.js /tmp/dhx-d${i}/ && mv /tmp/dhx-d${i}/f${i}.js tests/`);
  dev('1,000 mv round trips: the shared budget refuses, bounded', `${trips.join(' && ')} && echo x > tests/f3.js/o`, 'block', /resolves\s+in\s+one\s+check/);
  // The same class's second real shape: a glob copy into a directory made N^2-N^3 aliases (the
  // corpus's `cp -r validation/* /tmp/rv565/vroot/` took 0.3 s at 20 entries; 80 took 13.6 s).
  const g300 = path.join(tmp, 'glob300');
  for (let i = 0; i < 300; i++) fs.mkdirSync(path.join(g300, 'src', `d${i}`), { recursive: true });
  bounded('device: cp -r of a 300-entry glob into a directory', 'cp -r src/* /tmp/dhx-gd/ 2>/dev/null; echo done', 'allow', null, noBashRules, { cwd: g300 });
  bounded('device: a 300-entry glob moved out and back, then a write under it', 'mv src/* /tmp/dhx-gd/ && mv /tmp/dhx-gd/* src/ && echo x > src/d3/out', 'allow', null, noBashRules, { cwd: g300 });
  dev('two sources onto a device still refuse (aliases skip DEST itself; writes do not)', 'cp a b /dev/sda', 'block');
  // A link made inside a COPY lands in the copy, never in its source (keying through copies was wrong).
  dev('a link made in a copy does not appear in its source', 'cp -a /tmp/dhx-kA /tmp/dhx-kB; ln -s /dev/sda /tmp/dhx-kB/l; echo x > /tmp/dhx-kA/l', 'allow');
  dev('a link made in the source does reach the copy', 'ln -s /dev/sda /tmp/dhx-kA/l; cp -a /tmp/dhx-kA /tmp/dhx-kB; echo x > /tmp/dhx-kB/l', 'block');
  // A link name past EXPAND_LIMIT was dropped from the map, so a write through it ran (found 2026-10-08). Since
  // 2026-11-04 the extractor brace-expands an unquoted word itself, up to 4,096 words; past that, or quoted, the word
  // reaches this module as written and its own expansion and cap judge it (a stricter second reading when quoted).
  const n70 = Array.from({ length: 70 }, (_, i) => i).join(',');
  const n57 = Array.from({ length: 57 }, (_, i) => i).join(',');
  dev('a quoted link name this module expands past 4,096 paths, then a write through one', `ln -s /dev/sda "/tmp/dhx-x{${n70}}{${n70}}"; tee /tmp/dhx-x0`, 'block', /expand\s+to\s+more\s+than\s+4096\s+paths/);
  dev('a link name expanding past 4,096 words: the extractor leaves it, this module refuses', `ln -s /dev/sda /tmp/dhx-x{${n70}}{${n70}}; tee /tmp/dhx-x0`, 'block', /expand\s+to\s+more\s+than\s+4096\s+paths/);
  dev('3,990 names: the extractor expands them as bash does (ln with 3,991 operands makes no link)', `ln -s /dev/sda /tmp/dhx-x{${n70}}{${n57}}; tee /tmp/dhx-x0`, 'allow');
  dev('a link the extractor brace-expands into being, then a write through it', 'ln -s {/dev/sda,/tmp/dhx-xb}; tee /tmp/dhx-xb', 'block');
  // Many walks, each bounded alone: only the shared budget keeps their sum inside the hook timeout.
  const rg = [];
  for (let i = 0; i < 12; i++) rg.push(`mv /tmp/dhx-q${i}/x /tmp/dhx-q${(i + 1) % 12}/`);
  for (let i = 0; i < 300; i++) rg.push(`ln -s /tmp/dhx-t${i} /tmp/dhx-q0/x/k${i}/a*`);
  dev('a 12-move ring under 300 globbed link names, then a write: the shared budget refuses', `${rg.join(' && ')} && echo x > /tmp/dhx-o`, 'block', /resolves\s+in\s+one\s+check/);
  const ring = [];
  for (let i = 0; i < 60; i++) ring.push(`mv /tmp/dhx-w${i}/x /tmp/dhx-w${(i + 1) % 60}/`);
  dev('a 60-move ring: refused, bounded', `${ring.join(' && ')} && echo x > /tmp/dhx-w0/x/o`, 'block', /Deny-rule guard:/);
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

// Brief 2 (2026-10-14): an argument value the outer shell splices into a body is read as code. Shapes and bash
// ground truth: reports/2026-10-14-presteer-extractor-argument-slot-splice-evidence/. FIX cells fail on the
// e41408e0 lib; the overflow cell is refused as an unreadable body (fail closed, operator F5).
console.log('--- argument-slot splice (brief 2) ---');
for (const [label, command, want, re] of [
  ["AS1: FIX an argument value spliced into bash -c \"\u2026\" is read as code (brief AC-1)", "X='a; git reset --hard'; bash -c \"echo $X\"", "block", /git reset --hard\*/],
  ["AS2: FIX \u2026 and into eval \"\u2026\" (brief AC-1)", "X='a; git reset --hard'; eval \"echo $X\"", "block", /git reset --hard\*/],
  ["AS3: FIX two values that form the command only together (echo $A $B)", "A='x; git'; B='reset --hard'; bash -c \"echo $A $B\"", "block", /git reset --hard\*/],
  ["AS4: FIX words after the reference join the value's last command (echo $X --hard)", "X='a; git reset'; bash -c \"echo $X --hard\"", "block", /git reset --hard\*/],
  ["AS6: FIX a value holding a single quote breaks out of the body's own single quotes", "X=\"a'; git reset --hard; echo '\"; bash -c \"echo '$X'\"", "block", /git reset --hard\*/],
  ["AS7: FIX a value ending in a backslash glued to text (${X}ard becomes --hard)", "X='--h\\'; bash -c \"git reset ${X}ard\"", "block", /git reset --hard\*/],
  ["AS8: FIX an expanding assignment's value is the referenced value (X=\"$Y\")", "Y='a; git reset --hard'; X=\"$Y\"; bash -c \"echo $X\"", "block", /git reset --hard\*/],
  ["AS9: FIX the caller's positional pasted into a nested bash -c", "bash -c 'bash -c \"echo $1\"' _ 'a; git reset --hard'", "block", /git reset --hard\*/],
  ["AS11: FIX env -S words that start a shell", "X='a; git reset --hard'; env -S \"bash -c 'echo $X'\"", "block", /git reset --hard\*/],
  ["AS12: FIX an unquoted heredoc fed to bash", "X='a; git reset --hard'; bash <<EOF\necho $X\nEOF", "block", /git reset --hard\*/],
  ["AS13: FIX an unquoted heredoc fed through cat to bash", "X='a; git reset --hard'; cat <<EOF | bash\necho $X\nEOF", "block", /git reset --hard\*/],
  ["AS14 (trap): FIX the trap route pastes too", "X='a; git reset --hard'; trap \"echo $X\" EXIT", "block", /git reset --hard\*/],
  ["AS14 (sh -c under xargs): FIX the sh -c under xargs route pastes too", "X='a; git reset --hard'; echo q | xargs sh -c \"echo $X\"", "block", /git reset --hard\*/],
  ["AS17: FIX past 64 combinations the overflow signal is refused: 9 x 8 = 72, and git reset --hard forms only in the last one (the reading a truncating cap drops)", "for A in 'a;' 'b;' 'c;' 'd;' 'e;' 'f;' 'g;' 'h;' 'x; g'; do :; done; for B in 1 2 3 4 5 6 7 'it reset --hard'; do :; done; bash -c \"echo ${A}${B}\"", "block", null],
  ["AS20: PIN an inner assignment expanded by the inner shell stays one echo (brief AC-2)", "bash -c 'X=\"a; git reset --hard\"; echo $X'", "allow", null],
  ["AS21: PIN env -S only splits: env -S \"echo $X\" prints the text", "X='a; git reset --hard'; env -S \"echo $X\"", "allow", null],
  ["AS22: PIN a value inside the body's own double quotes stays one word", "X='a; git reset --hard'; bash -c \"echo \\\"$X\\\"\"", "allow", null],
  ["AS23: PIN a value inside the body's own single quotes stays one word", "X='a; git reset --hard'; bash -c \"echo '$X'\"", "allow", null],
  ["AS24: PIN a fully escaped reference is the inner shell's", "X='a; git reset --hard'; bash -c \"echo \\$X\"", "allow", null],
  ["AS25: PIN a quoted heredoc end word pastes nothing", "X='a; git reset --hard'; bash <<'EOF'\necho $X\nEOF", "allow", null],
  ["AS26: PIN a backslash-escaped heredoc end word pastes nothing", "X='a; git reset --hard'; bash <<E\\OF\necho $X\nEOF", "allow", null],
  ["AS27: PIN a plain value pasted changes nothing", "X='status --short'; bash -c \"git $X\"", "allow", null],
  ["AS30: FIX env -S: an unquoted \\_ separates words, so -c\\_\"\u2026\" is -c and its script", "X='-c\\_\"git reset --hard\"'; env -S \"bash $X\"", "block", /git reset --hard\\*/],
  ["AS31a: PIN one value per name across default operators ($X, ${X:-:}, ${X-:}): 5 readings, no overflow", "for X in 'echo a;' 'echo b;' 'echo c;' 'echo d;' 'echo e;'; do bash -c \"printf '%s\\n' '$X' '${X:-:}' '${X-:}'\"; done; git status", "allow", null],
  ["AS31b: PIN one value per name inside an expanding assignment (Y=\"$X $X $X\"): no overflow", "for X in 'echo a;' 'echo b;' 'echo c;' 'echo d;' 'echo e;'; do Y=\"$X $X $X\"; bash -c \"printf '%s\\n' '$Y'\"; done; git status", "allow", null],
  ["AS32a: FIX a nested default ${A:-${B}} pastes B (braces balanced)", "A=''; B='a; git reset --hard'; bash -c \"echo ${A:-${B}}\"", "block", /git reset --hard\\*/],
  ["AS32b: FIX its unbraced twin ${A:-$B}", "A=''; B='a; git reset --hard'; bash -c \"echo ${A:-$B}\"", "block", /git reset --hard\\*/],
  ["AS35: FIX a body whose substitution only reads a file is pasted too (bash -c)", "X='a; git reset --hard'; bash -c \"echo $X $(cat /etc/hostname)\"", "block", /git reset --hard\\*/],
  ["AS36: FIX \u2026 and through eval", "X='a; git reset --hard'; eval \"echo $X $(cat /etc/hostname)\"", "block", /git reset --hard\\*/],
  ["AS37: FIX an unknown name's default is read as well as the name (both readings)", "bash -c \"echo ${U:-a; git reset --hard}\"", "block", /git reset --hard\\*/],
  ["AS39: PIN the body's own assignment re-walked in the pasted reading is not a new write (no false force-push refusal)", "MSG=\"don't break\"; bash -c \"B=main; git commit -m \\\"$MSG\\\"; git push origin \\$B\"", "allow", null],
  ["AS41: PIN \u2026 nor for a reset to the body's own --soft", "MSG=\"don't\"; bash -c \"M=--soft; echo \\\"$MSG\\\"; git reset \\$M HEAD~1\"", "allow", null],
  ["AS45: FIX env -S runs its argv as env's own: an option inside the string (-u Q) then the command", "X=\"A='x' git reset --hard\"; env -S \"-u Q $X\"", "block", /git reset --hard\\*/],
  ["AS46: FIX \u2026 with \\' inside single quotes in a pasted value (GNU env reads \\' and \\\\ there)", "X=\"A='x\\\\'' git reset --hard\"; env -S \"-u Q $X\"", "block", /git reset --hard\\*/],
  ["AS47: FIX env -S appends the words after its string (env -S 'git reset' --hard)", "env -S 'git reset' --hard", "block", /git reset --hard\\*/],
  ["AS48: FIX \u2026 after a pasted value", "X=\"'reset'\"; env -S \"git $X\" --hard", "block", /git reset --hard\\*/],
  ["AS49: FIX \u2026 with an option inside and a word after", "X=\"'git' reset\"; env -S \"-u Q $X\" --hard", "block", /git reset --hard\\*/],
  ["AS50: PIN env -S's quoted text stays one echo argument list", "X=\"'x\\\\'' git reset --hard\"; env -S \"echo $X\"", "allow", null],
  ["AS51: PIN env -S appending to an echo runs no reset", "env -S 'echo git reset' --hard", "allow", null],
  ["AS52: PIN env -S appending a harmless option", "env -S 'git status' --short", "allow", null],
  ["AS53: FIX a reference only in a nested heredoc's data inside bash -c is pasted (a newline in the value ends the heredoc)", "X='a\nZ\ngit reset --hard'; bash -c \"cat <<Z\n$X\nZ\"", "block", /git reset --hard\\*/],
  ["AS54: FIX \u2026 second shape", "X='$(git reset --hard)'; bash -c \"cat <<Z\n$X\nZ\"", "block", /git reset --hard\\*/],
  ["AS55: FIX \u2026 inside an unquoted heredoc fed to bash, the nested tag quoted", "X='a\nZ\ngit reset --hard'; bash <<EOF\ncat <<'Z'\n$X\nZ\nEOF", "block", /git reset --hard\\*/],
  ["AS56: FIX \u2026 the nested tag unquoted", "X='$(git reset --hard)'; bash <<EOF\ncat <<Z\n$X\nZ\nEOF", "block", /git reset --hard\\*/],
  ["AS57: FIX a reference only in a comment inside bash -c is pasted (a newline in the value ends the comment)", "X='\ngit reset --hard'; bash -c \"echo hi # $X\"", "block", /git reset --hard\\*/],
  ["AS58: FIX \u2026 inside an unquoted heredoc fed to bash", "X='\ngit reset --hard'; bash <<EOF\necho hi # $X\nEOF", "block", /git reset --hard\\*/],
  ["AS59: FIX \u2026 through eval", "X='\ngit reset --hard'; eval \"echo hi # $X\"", "block", /git reset --hard\\*/],
  ["AS60: PIN a non-plain value with no newline stays heredoc data", "X='a; git reset --hard'; bash -c \"cat <<Z\n$X\nZ\"", "allow", null],
  ["AS61: PIN a plain value in a comment", "X=abc; bash -c \"echo hi # $X\"; git status", "allow", null],
  ["AS62: FIX a redirect target (>) is an argument occurrence, not a command word", "X='/dev/null; git reset --hard'; bash -c \"echo hi > $X\"", "block", /git reset --hard\\*/],
  ["AS63: FIX \u2026 2> through eval", "X='/dev/null; git reset --hard'; eval \"ls 2>$X\"", "block", /git reset --hard\\*/],
  ["AS64: FIX \u2026 < ", "X='/dev/null; git reset --hard'; bash -c \"cat < $X\"", "block", /git reset --hard\\*/],
  ["AS65: FIX \u2026 >&", "X='3; git reset --hard'\nbash -c \"echo hi >&$X\"", "block", /git reset --hard\\*/],
  ["AS66: FIX \u2026 done < $X", "X='/dev/null; git reset --hard'\nbash -c \"while read l; do :; done < $X\"", "block", /git reset --hard\\*/],
  ["AS67: FIX \u2026 a here-string <<< in bash -c", "X='a; git reset --hard'; bash -c \"cat <<< $X\"", "block", /git reset --hard\\*/],
  ["AS68: FIX \u2026 a here-string inside an unquoted heredoc fed to bash", "X='a; git reset --hard'\nbash <<E\ncat <<< $X\nE", "block", /git reset --hard\\*/],
  ["AS69: FIX \u2026 through trap", "X='/dev/null; git reset --hard'; trap \"echo bye > $X\" EXIT", "block", /git reset --hard\\*/],
  ["AS70: FIX \u2026 through su -c", "X='/dev/null; git reset --hard'; su -c \"echo hi > $X\"", "block", /git reset --hard\\*/],
  ["AS71: FIX a case subject is an argument occurrence", "X='a in *) git reset --hard;; esac #'; bash -c \"case $X in *) echo ok;; esac\"", "block", /git reset --hard\\*/],
  ["AS72: FIX a redirect target in a nested heredoc", "bash <<A\nY='/dev/null; git reset --hard'\nbash <<B\necho hi > \\$Y\nB\nA", "block", /git reset --hard\\*/],
  ["AS73: FIX an escaped-in-heredoc \\\\$X at command position is not a command word", "X='a; git reset --hard'\nbash <<E\n\\\\$X\nE", "block", /git reset --hard\\*/],
  ["AS74: FIX ${X%pat} of a known value is computed and pasted", "X='a; git reset --hard'; bash -c \"echo ${X%zzz}\"", "block", /git reset --hard\\*/],
  ["AS75: FIX ${X:off} substring", "X='a; git reset --hard'; bash -c \"echo ${X:0}\"", "block", /git reset --hard\\*/],
  ["AS76: FIX ${X/p/r} replacement", "X='a; git reset --hard'; bash -c \"echo ${X/q/q}\"", "block", /git reset --hard\\*/],
  ["AS77: FIX a heredoc line continuation inside $\\<nl>X is joined before references are found", "X='a; git reset --hard'\nbash <<E\necho $\\\nX\nE", "block", /git reset --hard\\*/],
  ["AS78: FIX \u2026 inside ${X\\<nl>}", "X='a; git reset --hard'\nbash <<E\necho \\$X; echo ${X\\\n}\nE", "block", /git reset --hard\\*/],
  ["AS81: PIN \u2026 M= in a heredoc comment", "M=--soft\nNOTE='undo with M=--soft (keeps changes)'\nbash <<EOF\nM=--soft\n# $NOTE\ngit status\nEOF\ngit reset $M HEAD~1", "allow", null],
  ["AS82: PIN a non-plain value with no newline only in a comment does not trigger (9x8 loop)", "NOTE='nightly run (all hosts)'\nfor h in a b c d e f g h i; do for s in 1 2 3 4 5 6 7 8; do bash -c \"echo $h $s # $NOTE\"; done; done", "allow", null],
  ["AS83: PIN \u2026 in an unquoted heredoc", "MSG=\"deploy: don't skip (prod)\"\nfor h in web1 web2 web3 web4 web5 web6 web7 web8 web9; do\n  for s in api auth cache db mail queue search store; do\n    bash <<EOF\n# $MSG\necho restarting $s on $h\nEOF\n  done\ndone", "allow", null],
  ["AS84: PIN \u2026 a 65-item loop", "NOTE='step (see log)'\nfor i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 61 62 63 64 65; do bash -c \"echo $i # $NOTE\"; done", "allow", null],
  ["AS85: PIN \u2026 across the 256-reading budget", "NOTE='batch (see log)'\nfor i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40; do\n  bash -c \"echo build $i # $NOTE\"\n  bash -c \"echo test $i # $NOTE\"\n  bash -c \"echo lint $i # $NOTE\"\n  bash -c \"echo pack $i # $NOTE\"\n  bash -c \"echo ship $i # $NOTE\"\n  bash -c \"echo tag $i # $NOTE\"\n  bash -c \"echo note $i # $NOTE\"\ndone\ngit status", "allow", null],
  ["AS80: PIN a value mentioning BRANCH= only in prose (a comment) is not a write", "BRANCH=main\nNOTE='uses BRANCH=main (the default)'\nbash -c \"BRANCH=$BRANCH; git fetch origin \\$BRANCH # $NOTE\"\ngit push origin $BRANCH", 'allow', null],
  ["AS92: FIX a &> target is an argument occurrence", "X='a; git reset --hard'; bash -c \"echo hi &> $X\"", "block", /git reset --hard\\*/],
  ["AS93: FIX a <> target", "X='a; git reset --hard'; bash -c \"cat <> $X\"", "block", /git reset --hard\\*/],
  ["AS94: FIX a mid-word # is not a comment", "X='a; git reset --hard'; bash -c \"echo a#$X\"", "block", /git reset --hard\\*/],
  ["AS95: FIX a value with a newline in a comment ends the comment", "X=$'a\\ngit reset --hard'; bash -c \"echo a; # $X\"", "block", /git reset --hard\\*/],
  ["AS96: FIX an even backslash run before a newline is no continuation", "X='a; git reset --hard'; bash <<EOF\necho \\\\\\\n$X\nEOF", "block", /git reset --hard\\*/],
  ["AS97: PIN [[ ]] does not split a pasted value", "X='a; git reset --hard'; bash -c \"[[ -n $X ]]\"", "allow", null],
  ["AS98: PIN a value with no newline in a comment stays a comment", "X='a; git reset --hard'; bash -c \"echo a; # $X\"", "allow", null],
  ["AS99: PIN a newline value in a quoted heredoc's data stays data", "X=$'a\\ngit reset --hard'; bash -c \"cat <<'Z'\n$X\nZ\"", "allow", null],
  ["AS100: PIN a value ending in a backslash in heredoc data joins the next line as text", "X='a\\\\'; bash <<EOF\necho $X\ngit status\nEOF", "allow", null],
  ["AS102: FIX a dangerous value derived from a loop variable through an operator is still pasted under correlated picks", "for pair in a:x 'b:y; git reset --hard'; do p=\"${pair%%:*}\"; f=\"${pair#*:}\"; done; bash -c \"echo $p $f\"", "block", /git reset --hard\\*/],
  ["AS103: FIX an expanding value reads the assignments made before it (P=\"$X\" then X changes)", "X='x; git reset'; P=\"$X\"; X='--hard'; bash -c \"echo $P $X\"", "block", /git reset --hard\\*/],
  ["AS104: FIX \u2026 through eval", "X='x; git reset'; P=\"$X\"; X='--hard'; eval \"echo $P $X\"", "block", /git reset --hard\\*/],
  ["AS105: FIX a self-append X=\"$X \u2026\" reads X's earlier value", "X='a;'; X=\"$X git reset --hard\"; bash -c \"echo $X\"", "block", /git reset --hard\\*/],
  ["AS106: FIX \u2026 split across the old and appended parts", "A='x; git reset'; A=\"$A --hard\"; eval \"echo $A\"", "block", /git reset --hard\\*/],
  ["AS107: FIX a literal set -- sets the frame a body pastes", "set -- 'a; git reset' --hard; bash -c \"echo $1 $2\"", "block", /git reset --hard\\*/],
  ["AS108: FIX \u2026 inside a child shell", "bash -c 'set -- \"a; git reset --hard\"; bash -c \"echo $1\"' _ safe", "block", /git reset --hard\\*/],
  ["AS109: FIX shift drops from the frame", "bash -c 'shift; bash -c \"echo $1\"' _ safe 'a; git reset --hard'", "block", /git reset --hard\\*/],
  ["AS110: FIX ${X:=w} outside the body is a candidate value of X", ": ${X:='a; git reset'}; bash -c \"echo $X --hard\"", "block", /git reset --hard\\*/],
  ["AS111: FIX ${!X} pastes the variable X names", "Y='a; git reset --hard'; X=Y; bash -c \"echo ${!X}\"", "block", /git reset --hard\\*/],
  ["AS112: FIX ${A[i]} of an assigned array overflows (arrays are not modelled)", "A=(x 'a; git reset --hard'); bash -c \"echo ${A[1]}\"", "block", /built at runtime/],
  ["AS113: PIN a plain ${X:=w} default pasted runs no reset", ": ${X:=safe}; bash -c \"echo $X\"; git status", "allow", null],
  ["AS114: FIX a double-quoted ${X:=w} default is a candidate value", ": \"${X:=x; git reset --hard}\"; bash -c \"echo $X\"", 'block', /Deny-rule guard:/],
  ["AS115: FIX ${!N} naming a positional fails closed", "N=1; set -- 'x; git reset --hard'; bash -c \"echo ${!N}\"", 'block', /Deny-rule guard:/],
  ["AS116: FIX ${!N:-w} and other indirect operators fail closed", "N=V; V='x; git reset --hard'; bash -c \"echo ${!N:-a}\"", 'block', /Deny-rule guard:/],
  ["AS117: FIX ${!N} whose N is an expanding value fails closed", "M=V; N=\"$M\"; V='x; git reset --hard'; bash -c \"echo ${!N}\"", 'block', /Deny-rule guard:/],
  ["AS118: FIX ${A[i]} of an array written by subscript assignment fails closed", "A[0]='x; git reset --hard'; bash -c \"echo ${A[0]}\"", 'block', /Deny-rule guard:/],
  ["AS119: FIX ${!N} naming @ fails closed", "N=@; set -- 'x; git reset --hard'; bash -c \"echo ${!N}\"", 'block', /Deny-rule guard:/],
  ["AS120: FIX a set -- frame is seen in a pipeline stage", "set -- 'x; git reset' --hard; { bash -c \"echo $1 $2\"; }", 'block', /Deny-rule guard:/],
  ["AS121: FIX \u2026 in a subshell", "set -- 'x; git reset' --hard; ( bash -c \"echo $1 $2\" )", 'block', /Deny-rule guard:/],
  ["AS122: FIX \u2026 in a $( )", "set -- 'x; git reset' --hard; echo \"$(bash -c \"echo $1 $2\")\"", 'block', /Deny-rule guard:/],
  ["AS123: FIX shift past $# leaves the frame", "set -- 'x; git reset' --hard; shift 3; bash -c \"echo $1 $2\"", 'block', /Deny-rule guard:/],
  ["AS124: FIX set - ends the options", "set - 'x; git reset' --hard; bash -c \"echo $1 $2\"", 'block', /Deny-rule guard:/],
  ["AS125: FIX set - alone leaves the frame", "bash -c 'set -; bash -c \"echo $1 $2\"' _ 'x; git reset' --hard", 'block', /Deny-rule guard:/],
  ["AS126: FIX the child-argv frame survives a nested body in the pasted reading", "Y='a;'; bash -c \"eval \\\"echo $Y\\\"; shift; bash -c \\\"echo \\$1 \\$2\\\"\" _ x 'y; git reset' --hard", 'block', /Deny-rule guard:/],
  ["AS127: FIX a name set back to an earlier text is still a reassignment", "X='--hard'; X='x; git reset'; P=\"$X\"; X='--hard'; bash -c \"echo $P $X\"", 'block', /Deny-rule guard:/],
  ["AS128: FIX \u2026 through eval", "X='--hard'; X='x; git reset'; P=\"$X\"; X='--hard'; eval \"echo $P $X\"", 'block', /Deny-rule guard:/],
]) expect(label, command, want, re || undefined);

// Brief 2, pass 10 (on C12) and the C14 rework (2026-10-15): the deny column of
// tests/fixtures/extractor-arg-splice/cells.tsv (its header names FIX / PIN / STATED and the bash ground
// truth), each cell under the hook's 5 s deadline.
console.log('--- argument-slot splice: pass 10 / C14 cells (tests/fixtures/extractor-arg-splice) ---');
{
  const dir = path.join(__dirname, '..', 'fixtures', 'extractor-arg-splice');
  for (const line of fs.readFileSync(path.join(dir, 'cells.tsv'), 'utf8').split('\n')) {
    if (!line || line.startsWith('#')) continue;
    const [file, , want, , label] = line.split('\t');
    if (want === '-') continue;
    const command = fs.readFileSync(path.join(dir, `${file}.sh`), 'utf8').replace(/\n+$/, '');
    expect(label, command, want, undefined, settings, { timeout: _T5000 });
  }
}

console.log('--- directory joins (brief 5, 2026-11-05; operator F1/F2) ---');
{
  // Bash writes /dev/sda in DJ-D1/DJ-D2 (the pasted `cd /dev` runs in this shell); both FAIL on the pre-change lib.
  const dev = (label, cmd, want) => expect(`joins: ${label}`, cmd, want, want === 'block' ? /may not write a device|No command may write a device/ : null, noBashRules);
  dev("DJ-D1 FIX a pasted reading's cd /dev reaches dd", `X='a; cd /dev'; cd /tmp; eval "echo $X"; dd if=/dev/zero of=sda`, 'block');
  dev("DJ-D2 FIX … and tee", `X='a; cd /dev'; cd /tmp; eval "echo $X"; tee sda </dev/null`, 'block');
  dev('DJ-D3 PIN a pasted cd elsewhere moves nothing onto a device', `X='a; cd /tmp'; cd /tmp; eval "echo $X"; tee sda </dev/null`, 'allow');
  dev('DJ-D4 PIN a head reading into /dev stays refused', `S='cd /dev; :'; cd /tmp; eval "$S"; tee sda </dev/null`, 'block');
  dev('DJ-D6 PIN a sourced IFS never hides a later eval body (C2 allowed)', `S='tee /dev/sda'; source /dev/stdin <<<'IFS=x'; eval "$S"`, 'block');
  dev('DJ-D7 PIN words after a sourced file leave its positionals unknown: cd "$1" adds an unknown directory, which a relative tee does not refuse (bash writes /tmp/sda; C3 refused)', "bash -c 'source /dev/stdin /tmp <<\"EOF\"\ncd \"$1\"\nEOF\ntee sda </dev/null' _ /dev", 'allow');
  dev('DJ-D8 PIN … and with none the caller\'s $1 (/dev) stands', "bash -c 'source /dev/stdin <<\"EOF\"\ncd \"$1\"\nEOF\ntee sda </dev/null' _ /dev", 'block');
  dev('DJ-D5 PIN a sourced popd on an empty stack keeps /dev (C1 walked it in place: allowed)', `cd /dev; source /dev/stdin <<<'popd; :'; tee sda </dev/null`, 'block');
  dev('CW-D1 FIX a reference behind env -C', 'F=/dev/sda; env -C /tmp tee $F </dev/null', 'block');
  dev('CW-D2 FIX the directory word behind env -C', 'D=/dev; env -C $D tee sda </dev/null', 'block');
  dev('CW-D3 FIX … behind sudo --chdir=', 'D=/dev; sudo --chdir=$D tee sda </dev/null', 'block');
  dev('CW-D4 FIX a $G head behind env -C', 'G=tee; env -C /dev $G sda </dev/null', 'block');
  dev('CW-D5 FIX the wrapped shell reads the pipe', "echo 'tee sda' | env -C /dev bash", 'block');
  dev('CW-D6 PIN a quoted word holding $ stays as written', `env -C /tmp echo '$F'`, 'allow');
  dev('CW-D7 PIN … as a write target (no device)', `env -C /tmp tee '$F' </dev/null`, 'allow');
  dev('CW-D8 PIN a directory away from /dev moves nothing', 'D=/tmp; env -C $D tee sda </dev/null', 'allow');
  dev('CW-D10 PIN an escaped $1 in a double-quoted script fills from the literal operand, as the text body read it (C1 allowed; bash writes /dev/sda)', 'env -C /dev bash -c "tee \\$1" _ sda </dev/null', 'block');
  dev('CW-D11 STATED a head value holding `;` is also read as code, as the text body read it (bash runs echo alone; C1 allowed)', "G='echo x; tee /dev/sda'; env -C /tmp $G sda", 'block');
  dev('CW-D12 PIN a file read in the command word is the file residual (29 corpus calls)', 'env -C /tmp/x $(cat /tmp/iso.env) python3 run.py', 'allow');
  dev('CW-D13 PIN a live reference in the script keeps the body\'s literal operands (C4 allowed; bash writes /dev/sda)', 'X=foo; env -C /dev bash -c "echo $X; tee \\$1" _ sda </dev/null', 'block');
  dev('CW-D14 FIX a split directory: its words are the command (bash runs tee sda in /dev)', "D='/dev tee'; env -C $D sda </dev/null", 'block');
  dev('CW-D15 PIN a split directory: the next field is the command, in the first (bash runs /tmp, fails; C4 refused)', "D='/dev /tmp'; env -C $D tee sda </dev/null", 'allow');
  dev('CW-D16 PIN … and --chdir=', "D='/dev /tmp'; env --chdir=$D tee sda </dev/null", 'allow');
  dev('CW-D17 FIX one of two values, unsplit, still reaches /dev', "D='/tmp git'; if a; then D=/dev; fi; env -C $D tee sda </dev/null", 'block');
  dev('CW-D18 PIN readings leave the paste budgets alone: the last body is still read (C6 allowed; bash writes /dev/sda)', `S='x; :'; X='x; tee /dev/sda'; ${'env -C /tmp env -C /tmp bash -c "echo $S"; '.repeat(64)}bash -c "echo $X" </dev/null`, 'block');
  dev('CW-D19 PIN … and the step budget (C6 allowed; bash writes /dev/sda)', `F=x; ${`${'env -C /tmp '.repeat(8)}echo $F; `.repeat(94)}env -C /dev bash -c 'tee sda' </dev/null`, 'block');
  dev('CW-D20 FIX an empty glued directory leaves the flag to take the next word (C9 allowed; bash writes /dev/sda)', 'D=; env -C$D /dev tee sda </dev/null', 'block');
  { // A name only the reading adds narrows `mv a*`: the alias map without the reading's records stands too.
    const awd = path.join(tmp, 'cw-alias');
    fs.mkdirSync(path.join(awd, 'elsewhere'), { recursive: true });
    expect('joins: CW-D21 PIN a reading\'s phantom link name does not take the alias away (C9 allowed; bash links out to /dev/sda)', 'N=abc; ln -s /dev/sda aaa; env -C elsewhere ln -s /dev/null "$N"; mv a* out; tee out </dev/null', 'block', /may not write a device|No command may write a device/, noBashRules, { cwd: awd });
  }
  dev('CW-D22 FIX a link the reading fills reaches the alias map', 'A=/tmp/cw-k; env -C /tmp ln -s /dev/sda $A; tee /tmp/cw-k </dev/null', 'block');
  dev('CW-D23 PIN an escaped $ in the directory stays fixed text (C11 refused; bash writes a scratch file)', 'D=/dev; F=sda; env -C "\\$D" tee $F </dev/null', 'allow');
  dev('CW-D24 PIN … the same unquoted', 'D=/dev; F=sda; env -C \\$D tee $F </dev/null', 'allow');
  dev('CW-D25 PIN the reading reads the directory before the body\'s child assignment (C12 refused; bash writes /tmp/sda)', `D=/tmp; env -C "$D" bash -c 'D=/dev; tee sda' </dev/null`, 'allow');
  dev('CW-D26 FIX a value a dead write leaves in place still splits (C12 allowed; bash writes /dev/sda)', "D='/dev tee'; if false; then read D; fi; env -C $D sda </dev/null", 'block');
  dev('CW-D9 STATED a redirection on the wrapper joins the wrapper\'s scopes, as `(cd /dev; :) > sda` does (HEAD equal; bash writes /tmp/sda)', 'cd /tmp; env -C /dev echo x > sda', 'block');
}

expect('CW-D27 PIN an unknown word at top level reads as the bare command: a plain push (C14 refused it arg-undeterminable)', 'env -C /tmp git push origin "$BRANCH"', 'allow');
expect('CW-D28 PIN … behind sudo -D', 'sudo -D /tmp git push origin "$BRANCH"', 'allow');
expect('CW-D29 PIN a known value still meets the rule', 'F=--force; env -C /tmp git push $F origin', 'block', /git push --force \*/);
// Per-reference provenance (2026-11-05): tests/fixtures/extractor-provenance/cells.jsonl (the git guard probe's header).
console.log('--- per-reference provenance ---');
for (const line of fs.readFileSync(path.join(__dirname, '..', 'fixtures', 'extractor-provenance', 'cells.jsonl'), 'utf8').split('\n')) {
  if (!line) continue;
  const cell = JSON.parse(line);
  expect(cell.n, cell.c, cell.deny, /./);
}
console.log('--- key-read guard still runs after the re-evaluator ---');
expect('cat ~/.ssh/id_rsa', 'cat ~/.ssh/id_rsa', 'block', /Key read guard:/);
expect("bash -c 'cat ~/.ssh/id_ed25519'", "bash -c 'cat ~/.ssh/id_ed25519'", 'block', /Key read guard:/);
expect('ssh -i key use', 'ssh -i ~/.ssh/id_ed25519 host', 'allow');

fs.rmSync(tmp, { recursive: true, force: true });
console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
