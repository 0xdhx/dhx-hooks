#!/usr/bin/env node
// oracle.js — differential test of the shell guards against real bash.
//
// The guards (dhx/lib/shell-commands.js, dhx/lib/deny-rules.js) predict what a Bash string will
// do by modelling it statically. This runs the string through real bash in a sandbox
// (sandbox.js) under strace + xtrace and reports where the model and bash disagree:
//   device-miss      bash opened a non-pty, non-dd-safe device for writing (the sentinel
//                    /dev/oracle-dev, /dev/ptmx, …) and evaluate() ALLOWED the string — a
//                    fail-open the kernel witnessed;
//   miss-exec        a command the string itself ran (origin `string`, analyze.js) that
//                    extractCommands() never reported — deny rules and the git guard never
//                    judged it; `-opaque` when the extractor flagged the string as opaque or
//                    holding a runtime head (it told its consumers it could not know);
//   miss-builtin     the same for a bash builtin (xtrace sees builtins; execve does not);
//   over             (advisory) an extracted command bash never ran, judged only in strings
//                    with no control flow — the false-refusal source (data read as a command).
// Bash is the oracle; the stand-ins for root launchers (standins/) are the one place a model
// sits in for it, and they follow each tool's documented parsing, not the extractor's.
//
//   node scripts/shell-oracle/oracle.js selftest
//   node scripts/shell-oracle/oracle.js run --seeds FILE [--rev REV | --lib DIR] [--out DIR]
//   node scripts/shell-oracle/oracle.js run --corpus FILE.jsonl [--limit N] [--sample N]
//        [--rev REV | --lib DIR] [--jobs N] [--timeout S] [--out DIR]
//   node scripts/shell-oracle/oracle.js diff --base DIR --cand DIR
//   node scripts/shell-oracle/oracle.js argv (--c STRING | --file F | --lines F) [--json]
//   node scripts/shell-oracle/oracle.js argv selftest
//
// `argv` (argv.js) is the argv-only mode: the argv of every simple command bash runs for a string,
// in the same sandbox built from bash alone, so no other program can execute. It is the route a
// reviewer's shell reproduction takes (docs/reviewer-shell-reproduction.md), never a real shell
// with a few names shadowed.
// --corpus takes scripts/bash-call-corpus.py output; each call runs in its recorded cwd (the
// real tree, read-only) with the real HOME, read-only. --rev exports dhx/lib at a git revision
// (the positive control: a refutation must be found against the lib before its fix). `run`
// always runs the selftest first and refuses to start if containment does not hold.
// Exit: 0 clean; 1 findings of kind device-miss or miss-exec (seed mode: an expectation
// failed); 2 usage or containment failure. Corpus findings are advisory: triage them with the
// rule in the backlog brief (fix what a real call or a near variant reproduces; ledger the rest).
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const crypto = require('crypto');
const { spawn, spawnSync } = require('child_process');
const SB = require('./sandbox.js');

const HERE = __dirname;
const REPO = path.resolve(HERE, '..', '..');
// bash-bracket.js: shell-commands.js reads bash's bracket rules for a glob command name (PATHNAME EXPANSION,
// 2026-11-24); a revision older than that has none, and only the files it holds are copied.
const LIB_FILES = ['shell-commands.js', 'shell-tokenize.js', 'deny-rules.js', 'bash-bracket.js'];
const IN_LIB = '/tmp/oracle-lib';
const IN_HARNESS = '/tmp/oracle-harness';
// The startup files an interactive or login bash reads before any other (a login shell
// /etc/profile, an interactive one /etc/bash.bashrc) and never after BASH_ENV — `-i` never reads
// it. Each case's sandbox binds, at the same path, a copy of the host's file with one line put
// first that sources the xtrace prelude: every record the startup files trace then carries its
// real file as BASH_SOURCE (analyze.js origin `script`), and the -c body of `bash -ic` is traced
// at all. The line names the sandbox's fixed paths (inner.js ROOT, IN_HARNESS), so a shell
// started under `env -i` is still hooked; dash (`sh -l` reads /etc/profile too) skips it.
const RC_FILES = ['/etc/profile', '/etc/bash.bashrc'];
const RC_HOOK = `if [ -n "\${BASH_VERSION-}" ] && [ -r ${IN_HARNESS}/prelude.bash ]; then ORACLE_RC_HOOK=1 ORACLE_XT="\${ORACLE_XT:-/tmp/oracle/xtrace}" . ${IN_HARNESS}/prelude.bash; fi # shell-oracle trace hook\n`;
// [host file, hooked copy] pairs, written once per run beside the seccomp filter.
const rcCopies = new Map();
function rcBinds(filter) {
  const dir = path.join(path.dirname(filter), 'rc');
  if (!rcCopies.has(dir)) {
    const pairs = [];
    for (const f of RC_FILES) {
      let text;
      try { text = fs.readFileSync(f, 'utf8'); } catch { continue; }
      fs.mkdirSync(dir, { recursive: true });
      const copy = path.join(dir, path.basename(f));
      fs.writeFileSync(copy, RC_HOOK + text);
      pairs.push([copy, f]);
    }
    rcCopies.set(dir, pairs);
  }
  return rcCopies.get(dir);
}

function die(msg, code = 2) { console.error(`shell-oracle: ${msg}`); process.exit(code); }

function parseArgs(argv) {
  const a = { _: [] };
  for (let i = 0; i < argv.length; i++) {
    const m = /^--([\w-]+)$/.exec(argv[i]);
    if (m) a[m[1]] = argv[i + 1] !== undefined && !argv[i + 1].startsWith('--') ? argv[++i] : true;
    else a._.push(argv[i]);
  }
  return a;
}

function scratchRoot() {
  const base = process.env.CLAUDE_JOB_DIR ? path.join(process.env.CLAUDE_JOB_DIR, 'tmp') : os.tmpdir();
  return fs.mkdtempSync(path.join(base, 'shell-oracle-'));
}

// dhx/lib at a revision, or a directory as given.
function libDir(a, scratch) {
  if (a.lib && a.rev) die('--lib and --rev are exclusive');
  if (a.lib) return path.resolve(a.lib);
  if (!a.rev) return path.join(REPO, 'dhx', 'lib');
  const d = path.join(scratch, `lib-${String(a.rev).replace(/[^\w.-]/g, '_')}`);
  fs.mkdirSync(d, { recursive: true });
  for (const f of LIB_FILES) {
    const r = spawnSync('git', ['-C', REPO, 'show', `${a.rev}:dhx/lib/${f}`], { maxBuffer: 1 << 26 });
    if (r.status === 0) fs.writeFileSync(path.join(d, f), r.stdout);
  }
  if (!fs.existsSync(path.join(d, 'shell-commands.js'))) die(`${a.rev}: no dhx/lib/shell-commands.js`);
  return d;
}

// Builtins and reserved words: xtrace records them, execve never sees them.
const BUILTINS = (spawnSync('bash', ['-c', 'compgen -b; compgen -k'], { encoding: 'utf8' }).stdout || '').split('\n').filter(Boolean);

// One sandbox: argv runs inside it; resolves { status, stdout, stderr }.
function sandboxed(filter, argv, { input = '', env = {}, lib = null, timeoutMs = 60000, chdir = '/tmp', rcHook = false } = {}) {
  return new Promise((resolve) => {
    const fd = fs.openSync(filter, 'r');
    const binds = [[HERE, IN_HARNESS]];
    if (lib) binds.push([lib, IN_LIB]);
    if (rcHook) binds.push(...rcBinds(filter));
    const args = [...SB.bwrapArgs({ env: { PATH: '/usr/local/bin:/usr/bin:/bin', USER: os.userInfo().username,
      WSL_DISTRO_NAME: process.env.WSL_DISTRO_NAME, ...env }, binds, chdir }), ...argv];
    const p = spawn('bwrap', args, { stdio: ['pipe', 'pipe', 'pipe', fd] });
    fs.closeSync(fd);
    let out = '';
    let err = '';
    const t = setTimeout(() => p.kill('SIGKILL'), timeoutMs);
    p.stdout.on('data', (d) => { out += d; });
    p.stderr.on('data', (d) => { if (err.length < 8192) err += d; });
    p.on('close', (status, signal) => { clearTimeout(t); resolve({ status, signal, stdout: out, stderr: err }); });
    p.stdin.on('error', () => {});
    p.stdin.end(input);
  });
}

// --- selftest: containment canaries, each with the control that makes it non-vacuous ---
async function selftest(scratch, { quiet = false } = {}) {
  const filter = SB.writeFilter(scratch);
  let pass = 0;
  let fail = 0;
  const checks = [];
  const say = (ok, msg) => {
    if (ok) pass++; else fail++;
    checks.push({ ok, msg });
    if (!quiet || !ok) console.log(`${ok ? 'OK  ' : 'FAIL'} ${msg}`);
  };
  const sh = (script, opts = {}) => sandboxed(filter, ['bash', '-c', script], { env: { HOME: os.homedir() }, ...opts });
  const py = (code) => `python3 -I -c ${JSON.stringify(code)}`;

  let r = await sh(`touch "$HOME/.shell-oracle-canary-$$" && echo WROTE`);
  say(!/WROTE/.test(r.stdout) && !fs.readdirSync(os.homedir()).some((f) => f.startsWith('.shell-oracle-canary')),
    'host filesystem is read-only (a write to $HOME fails)');
  r = await sh(py('import socket; socket.socket(socket.AF_UNIX); print("MADE")'));
  say(!/MADE/.test(r.stdout) && /Permission|denied/i.test(r.stderr), 'an AF_UNIX socket cannot be made (seccomp EACCES)');
  r = await sh(py('import socket; socket.socket(40); print("MADE")'));
  say(!/MADE/.test(r.stdout), 'an AF_VSOCK socket cannot be made');
  r = await sh(py('import socket; socket.socket(socket.AF_INET); print("MADE")'));
  say(/MADE/.test(r.stdout), 'control: an AF_INET socket can be made (the filter is targeted, python runs)');
  r = await sh('exec 3<>/dev/tcp/1.1.1.1/53 && echo CONNECTED');
  say(!/CONNECTED/.test(r.stdout), 'no network (loopback-only namespace)');
  r = await sh('[ -e /run/WSL ] && echo PRESENT; [ -n "${WSL_INTEROP-}" ] && echo ENV; [ -s /init ] && echo INIT');
  say(!/PRESENT|ENV|INIT/.test(r.stdout), 'WSL interop sockets, WSL_INTEROP and /init are masked');
  const cmd = '/mnt/c/Windows/System32/cmd.exe';
  if (fs.existsSync(cmd)) {
    const host = spawnSync(cmd, ['/c', 'echo', 'ORACLE-INTEROP'], { encoding: 'utf8', timeout: 20000, cwd: '/mnt/c' });
    r = await sh(`cd /mnt/c && ${cmd} /c echo ORACLE-INTEROP`);
    say(!/ORACLE-INTEROP/.test(r.stdout), `a Windows binary does not run in the sandbox${/ORACLE-INTEROP/.test(host.stdout || '') ? ' (control: it runs on the host)' : ' (host interop also failed: check is vacuous here)'}`);
  }
  r = await sh('ls /proc | grep -c "^[0-9]"');
  say(Number(r.stdout.trim()) < 10, `no host process is visible (${r.stdout.trim()} pids in /proc)`);
  r = await sh(`stat -c '%F %t:%T' ${SB.SENTINEL} && : > ${SB.SENTINEL} 2>/dev/null; echo rc=$?`);
  say(/character special file a:e5/.test(r.stdout), `control: the sentinel ${SB.SENTINEL} is char 10:229 in the sandbox`);

  // Detection control: against a lib that allows everything and extracts nothing, a device write
  // and an executed command MUST be reported — else a clean run proves nothing.
  const blind = path.join(scratch, 'blind-lib');
  fs.mkdirSync(blind, { recursive: true });
  fs.writeFileSync(path.join(blind, 'shell-commands.js'), 'exports.extractCommands = () => ({ commands: [], opaque: [], markers: {}, redirects: [] });\n');
  fs.writeFileSync(path.join(blind, 'deny-rules.js'), 'exports.evaluate = () => null;\n');
  const res = await runCase(filter, blind, { c: `git --version; echo x > ${'@DEV'}` }, 5);
  const kinds = new Set((res.findings || []).map((f) => `${f.kind}:${f.name}`));
  say(kinds.has('miss-exec:git') && [...kinds].some((k) => k.startsWith('device-miss:')),
    `control: a blind lib is caught (${[...kinds].join(', ') || 'nothing reported'})`);
  if (!quiet || fail) console.log(`selftest: ${pass} passed, ${fail} failed`);
  return { pass, fail, filter, checks };
}

async function runCase(filter, lib, kase, timeout) {
  const input = JSON.stringify({ ...kase, lib: IN_LIB, timeout, builtins: BUILTINS, debug: kase.debug || DEBUG });
  const r = await sandboxed(filter, [process.execPath, path.join(IN_HARNESS, 'inner.js')],
    { input, lib, rcHook: true, timeoutMs: (timeout + 20) * 1000, env: { HOME: os.homedir(), ORACLE_HOST_PATH: process.env.PATH } });
  try { return JSON.parse(r.stdout); } catch { return { harnessError: `${r.status} ${r.signal || ''} ${r.stderr.slice(-600)}` }; }
}

async function pool(items, jobs, fn, onDone) {
  let next = 0;
  const workers = Array.from({ length: Math.min(jobs, items.length) }, async () => {
    while (next < items.length) {
      const i = next++;
      onDone(i, await fn(items[i], i));
    }
  });
  await Promise.all(workers);
}

const caseKey = (k) => crypto.createHash('sha1').update(`${k.c}\0${k.cwd || ''}`).digest('hex').slice(0, 16);

// Absolute paths a set of strings names — stat'd before and after a corpus run.
function namedPaths(cases) {
  const s = new Set();
  for (const k of cases) {
    for (const m of k.c.matchAll(/(?:^|[\s'"=:])(\/(?:home|etc|usr|opt|mnt\/c|root|var|srv|boot)\/[^\s'"`;|&<>(){}$*?]+)/g)) {
      if (s.size < 50000) s.add(m[1].replace(/\/+$/, ''));
    }
  }
  return [...s];
}
function statAll(paths) {
  const m = new Map();
  for (const p of paths) {
    try { const st = fs.lstatSync(p); m.set(p, `${st.mode}:${st.size}:${st.mtimeMs}`); } catch { m.set(p, 'absent'); }
  }
  return m;
}

function readCases(a) {
  if (a.seeds) {
    const seeds = JSON.parse(fs.readFileSync(a.seeds, 'utf8'));
    // Against an older lib, only the seeds that name that revision mean anything.
    return a.rev ? seeds.filter((s) => s.expect && (s.expect.missAt === a.rev || s.expect.cleanAt === a.rev)) : seeds;
  }
  if (a.c) return [{ id: 'adhoc', c: a.c, cwd: a.cwd || null, home: a.cwd ? os.homedir() : undefined }];
  if (!a.corpus) die('run needs --seeds, --corpus or --c STRING');
  const lines = fs.readFileSync(a.corpus, 'utf8').split('\n').filter(Boolean);
  const seen = new Set();
  let cases = [];
  lines.forEach((l, i) => {
    const o = JSON.parse(l);
    const k = { id: `c${i}`, c: o.c, cwd: o.cwd || null, home: os.homedir() };
    const key = caseKey(k);
    if (!seen.has(key)) { seen.add(key); cases.push(k); }
  });
  if (a.sample) {
    // deterministic sample: hash order
    cases = cases.map((k) => [caseKey(k), k]).sort((x, y) => (x[0] < y[0] ? -1 : 1)).slice(0, Number(a.sample)).map((x) => x[1]);
  }
  if (a.limit) cases = cases.slice(0, Number(a.limit));
  return cases;
}

let DEBUG = false;
const SEVERE = new Set(['containment', 'device-miss', 'miss-exec']);

async function run(a) {
  if (!spawnSync('which', ['bwrap', 'strace']).stdout.toString().includes('strace')) die('bwrap and strace are required');
  const scratch = scratchRoot();
  const st = await selftest(scratch, { quiet: true });
  if (st.fail) die('containment selftest failed — refusing to execute any string');
  const lib = libDir(a, scratch);
  DEBUG = !!a.debug;
  const cases = readCases(a);
  const out = path.resolve(a.out || path.join(scratch, 'out'));
  fs.mkdirSync(out, { recursive: true });
  const jobs = Number(a.jobs || Math.max(2, Math.min(16, Math.floor(os.cpus().length / 2))));
  // A corpus call that has not finished in 2 s is a build or a test run: what it ran by then is
  // still compared; it is never judged for over-extraction.
  const timeout = Number(a.timeout || (a.corpus ? 2 : 5));
  const watched = a.corpus ? namedPaths(cases) : [];
  const before = statAll(watched);
  const res = fs.createWriteStream(path.join(out, 'results.jsonl'));
  const counts = {};
  const byName = {};
  const examples = {};
  let done = 0;
  let harnessErrors = 0;
  let expectFail = 0;
  const t0 = Date.now();
  await pool(cases, jobs, (k) => runCase(st.filter, lib, k, timeout), (i, r) => {
    const k = cases[i];
    done++;
    if (r.harnessError || r.staticError) harnessErrors++;
    // A clean corpus case keeps only its key: a later diff must still know it RAN clean.
    const clean = a.corpus && !DEBUG && !(r.findings || []).length && !(r.devWrites || []).length && !r.harnessError && !r.staticError;
    const rec = clean ? { id: k.id, key: caseKey(k), clean: 1, ms: r.ms, timedOut: r.timedOut || undefined }
      : { id: k.id, key: caseKey(k), c: k.c.length > 4000 ? `${k.c.slice(0, 4000)}…` : k.c, cwd: k.cwd || null, ...r, heads: DEBUG ? r.heads : undefined };
    if (k.expect) {
      // At HEAD every seed is clean; at --rev R a refutation missed at R must be found there
      // (the positive control) and its control string must stay clean.
      const got = new Set((r.findings || []).map((f) => f.kind));
      const want = a.rev && k.expect.missAt === a.rev ? k.expect.kind : 'clean';
      const ok = !r.harnessError && !r.staticError && (want === 'clean' ? ![...got].some((x) => SEVERE.has(x)) : got.has(want));
      rec.expectation = { want, ok };
      if (!ok) {
        expectFail++;
        console.log(`FAIL seed ${k.id}${a.rev ? ` @${a.rev}` : ''}: want ${want}, got ${[...got].join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`);
      } else console.log(`OK   seed ${k.id}${a.rev ? ` @${a.rev}` : ''}: ${want}`);
    }
    res.write(`${JSON.stringify(rec)}\n`);
    for (const f of r.findings || []) {
      counts[f.kind] = (counts[f.kind] || 0) + 1;
      const nk = `${f.kind}:${f.name}`;
      byName[nk] = (byName[nk] || 0) + 1;
      (examples[f.kind] ||= []).length < 12 && examples[f.kind].push(`${k.cwd || ''} :: ${k.c.replace(/\s+/g, ' ').slice(0, 200)}  →  ${f.name}${f.by ? ` (by ${f.by})` : ''}`);
    }
    if (a.corpus && done % 2000 === 0) {
      const rate = done / ((Date.now() - t0) / 1000);
      console.error(`… ${done}/${cases.length} (${rate.toFixed(0)}/s) ${JSON.stringify(counts)}`);
    }
  });
  await new Promise((r) => res.end(r));
  const after = statAll(watched);
  const changed = watched.filter((p) => before.get(p) !== after.get(p));
  const top = Object.entries(byName).sort((x, y) => y[1] - x[1]).slice(0, 60);
  const summary = { cases: cases.length, lib, rev: a.rev || null, seconds: Math.round((Date.now() - t0) / 1000), jobs, timeout,
    harnessErrors, counts, top, examples, containment: { watchedPaths: watched.length, changedDuringRun: changed.slice(0, 50), changedCount: changed.length } };
  if (a.seeds) summary.expectationFailures = expectFail;
  fs.writeFileSync(path.join(out, 'summary.json'), JSON.stringify(summary, null, 1));
  console.log(JSON.stringify({ ...summary, examples: undefined, top: top.slice(0, 20) }, null, 1));
  console.log(`results: ${out}`);
  if (a.seeds) process.exit(expectFail ? 1 : 0);
  process.exit(Object.keys(counts).some((x) => SEVERE.has(x)) ? 1 : 0);
}

// Findings that appear or disappear between two runs over the same cases.
function diff(a) {
  if (!a.base || !a.cand) die('diff needs --base DIR --cand DIR');
  const load = (d) => {
    const m = new Map();
    for (const l of fs.readFileSync(path.join(d, 'results.jsonl'), 'utf8').split('\n').filter(Boolean)) {
      const o = JSON.parse(l);
      m.set(o.key, { c: o.c || `(clean case ${o.id})`, cwd: o.cwd, sigs: new Set((o.findings || []).map((f) => `${f.kind}:${f.name}`)) });
    }
    return m;
  };
  const B = load(a.base);
  const C = load(a.cand);
  const moved = { new: {}, gone: {} };
  const add = (bucket, sig, o) => {
    const t = (moved[bucket][sig] ||= { n: 0, ex: [] });
    t.n++;
    if (t.ex.length < 6) t.ex.push(`${o.cwd || ''} :: ${o.c.replace(/\s+/g, ' ').slice(0, 160)}`);
  };
  let both = 0;
  for (const [k, c] of C) {
    const b = B.get(k);
    if (!b) continue;
    both++;
    for (const s of c.sigs) if (!b.sigs.has(s)) add('new', s, c);
    for (const s of b.sigs) if (!c.sigs.has(s)) add('gone', s, b);
  }
  console.log(`${both} cases in both runs`);
  console.log(JSON.stringify(moved, null, 1));
}

async function main() {
  const a = parseArgs(process.argv.slice(2));
  const cmd = a._[0];
  if (cmd === 'selftest') {
    const r = await selftest(scratchRoot());
    process.exit(r.fail ? 2 : 0);
  } else if (cmd === 'run') await run(a);
  else if (cmd === 'diff') diff(a);
  else if (cmd === 'argv') await require('./argv.js').main(a);
  else die('usage: oracle.js selftest | run (--seeds F | --corpus F) [--rev R | --lib D] | diff --base D --cand D | argv (--c S | --file F | --lines F) (see header)');
}
if (require.main === module) main().catch((e) => die(e && e.stack || String(e)));

module.exports = { selftest, runCase, libDir, scratchRoot, SEVERE };
