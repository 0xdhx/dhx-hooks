#!/usr/bin/env node
// SAFE_FOR_LIVE: yes  (spawns dhx/dhx-key-read-guard.js on synthetic PreToolUse payloads with
//   DHX_DENY_SETTINGS pointed at a mkdtemp fixture settings.json and DHX_KEY_GUARD_CONFIG at a
//   mkdtemp empty key config; the hook reads only those fixtures and never runs the command. The
//   inventory section READS the live settings.json once (never writes it) to copy its Bash rules
//   into a mkdtemp fixture)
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
// The live list's Bash shapes (2026-10-07) plus the brief's fake rule.
const settings = path.join(tmp, 'settings.json');
fs.writeFileSync(settings, JSON.stringify({ permissions: { defaultMode: 'bypassPermissions', deny: [
  'Read(./.env*)', 'Bash(fakecmdR1 --force *)',
  'Bash(get-shit-done-cc:*)', 'Bash(npm i *get-shit-done*)', 'Bash(npm ins*get-shit-done*)', 'Bash(npx *get-shit-done*)',
  'Bash(@opengsd/gsd-core:*)', 'Bash(npm i *gsd-core*)', 'Bash(npm ins*gsd-core*)', 'Bash(npx *gsd-core*)',
  'Bash(chmod -R 777 *)', 'Bash(dd if=*)', 'Bash(git push --force *)', 'Bash(git push -f *)',
  'Bash(git reset --hard*)', 'Bash(mkfs *)', 'Bash(rm -rf /)', 'Bash(rm -rf ~)',
] } }));
const noBashRules = path.join(tmp, 'read-only.json');
fs.writeFileSync(noBashRules, JSON.stringify({ permissions: { deny: ['Read(./.env*)'] } }));

let pass = 0;
let fail = 0;
function run(command, mode, settingsFile) {
  return spawnSync(process.execPath, [HOOK], {
    input: JSON.stringify({ tool_name: 'Bash', permission_mode: mode, cwd: tmp, tool_input: { command } }),
    env: { ...process.env, DHX_KEY_GUARD_CONFIG: keyCfg, DHX_DENY_SETTINGS: settingsFile },
    encoding: 'utf8',
    timeout: 10000,
  });
}
// want: 'block' | 'allow'; re: the reason must match (pins WHICH arm fired).
function expect(label, command, want, re, settingsFile = settings) {
  for (const mode of ['default', 'bypassPermissions']) {
    const r = run(command, mode, settingsFile);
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

console.log('--- key-read guard still runs after the re-evaluator ---');
expect('cat ~/.ssh/id_rsa', 'cat ~/.ssh/id_rsa', 'block', /Key read guard:/);
expect("bash -c 'cat ~/.ssh/id_ed25519'", "bash -c 'cat ~/.ssh/id_ed25519'", 'block', /Key read guard:/);
expect('ssh -i key use', 'ssh -i ~/.ssh/id_ed25519 host', 'allow');

fs.rmSync(tmp, { recursive: true, force: true });
console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
