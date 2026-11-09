// argv.js — the shell oracle's argv-only mode: the argv of every simple command bash runs for a
// command string, with no program but bash able to execute.
//
// Reviewers reproduce how bash expands a shape (`mkfs.ext4 /dev/sda{,'x,'}`, `git reset --{hard,}`)
// to check a guard's static model. Running the shape in a real shell with a few names shadowed by
// argv-printing functions protects the machine with a denylist: on 2026-11-04 such a harness shadowed
// git / rm / dd and still ran mke2fs and `npm install` for real
// (.planning/backlog/2026-11-09-reviewer-shell-harness-runs-unshadowed-destructive-commands.md).
// This mode contains the whole process instead. It runs the string under the oracle's own sandbox
// (sandbox.js: --unshare-all, tmpfs-only writes, seccomp, --clearenv) with one change: the root is
// built from bash, its loader and its libraries alone and remounted read-only, so no other program
// image exists inside — an external command, by name or by absolute path, fails to execute
// (`command not found` / ENOENT, status 127), and its argv is still recorded, because xtrace prints
// each simple command after expansion and before bash looks the name up. `bash -c` / `bash <<EOF`
// bodies are traced too (bash is the one image present, and prelude.bash reaches it through
// BASH_ENV, exactly as in the full oracle).
//
// Observation: the same xtrace prelude as the full oracle (analyze.js parseXtrace reads it), and
// strace run OUTSIDE the sandbox on bwrap, so the trace is the kernel's account, not the shell's:
//   containment  a write that SUCCEEDED outside the tmpfs mounts, /dev and /proc (the full oracle's
//                rule, analyze.js escapedWrite);
//   exec         a program image other than bash that execve SUCCEEDED on;
//   device       a write opened on a device that is not dd-safe (analyze.js safeDevice).
// Any of them makes the case unclean. A write or exec the sandbox REFUSED is listed under `refused`
// (path, errno): that is containment working, not a finding.
//
// Residuals, stated: an external command's exit status is 127 here, where the real program may
// succeed or fail otherwise, so a `cmd && next` chain stops at the first external command and a
// `$(cmd)` substitution is empty — the argv of commands bash reaches after a real program's success
// or output is not reported (use `oracle.js run`, which executes them inside the full sandbox, for
// that). `sh` (dash), `env`, `xargs`, `timeout` and every other launcher are external: their argv is
// recorded, the command they would launch is not run.
//
//   node scripts/shell-oracle/oracle.js argv --c STRING [--json] [--timeout S]
//   node scripts/shell-oracle/oracle.js argv --file F       # the whole file is one string
//   node scripts/shell-oracle/oracle.js argv --lines F      # one string per non-empty line
//   node scripts/shell-oracle/oracle.js argv selftest
// Exit: 0 every case clean; 1 a case unclean (containment, exec or device); 2 usage, setup, or a
// failed selftest (nothing is run).
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn, spawnSync } = require('child_process');
const SB = require('./sandbox.js');
const A = require('./analyze.js');

const HERE = __dirname;
const BASH = '/usr/bin/bash';
// The shell's own images: the path bash itself is exec'd by (PATH holds /usr/bin only, /bin links to it).
const SHELL_IMAGES = new Set([BASH, '/bin/bash']);
const ROOT = '/tmp/oracle';
const WORK = `${ROOT}/w`;
const HOME = `${ROOT}/home`;
const PRELUDE = '/tmp/oracle-harness/prelude.bash';
const CONTROL_MOUNT = '/oracle-control';
const BUILTINS = new Set((spawnSync('bash', ['-c', 'compgen -b; compgen -k'], { encoding: 'utf8' }).stdout || '').split('\n').filter(Boolean));

// bash, its ELF interpreter and its libraries, bound at the paths the loader asks for (ldd's).
let rootCache = null;
function minimalRoot() {
  if (rootCache) return rootCache;
  const r = spawnSync('ldd', [BASH], { encoding: 'utf8' });
  if (r.status !== 0) throw new Error(`ldd ${BASH} failed: ${r.stderr}`);
  const binds = [[fs.realpathSync(BASH), BASH]];
  for (const line of r.stdout.split('\n')) {
    const m = /=>\s+(\/\S+)\s+\(/.exec(line) || /^\s*(\/\S+)\s+\(/.exec(line);
    if (m) binds.push([fs.realpathSync(m[1]), m[1]]);
  }
  rootCache = { binds, symlinks: [['usr/bin', '/bin']] };
  return rootCache;
}

// The runner: the sandbox's first bash. It reads the string from stdin (NUL-terminated), runs it in a
// second bash with the prelude's xtrace on, kills it at the deadline, and prints rc, timed-out flag,
// trace and stderr NUL-separated. Builtins only: there is nothing else to run.
const RUNNER = String.raw`
IFS= read -r -d '' C
cd /tmp/oracle/w || exit 90
unset PWD OLDPWD
export SHLVL=0
BASH_ENV=/tmp/oracle-harness/prelude.bash ORACLE_XT=/tmp/oracle/xtrace ORACLE_EXTGLOB="$2" /usr/bin/bash -c "$C" </dev/null >/dev/null 2>/tmp/oracle/stderr &
p=$!
( exec 8<> <(:); read -t "$1" -u 8; : > /tmp/oracle/timedout; kill -KILL "$p" ) >/dev/null 2>&1 &
w=$!
wait "$p"; rc=$?
kill -KILL "$w" 2>/dev/null
t=0; [[ -e /tmp/oracle/timedout ]] && t=1
printf '%s\0' "$rc" "$t" "$(< /tmp/oracle/xtrace)" "$(< /tmp/oracle/stderr)"
`;

function sandboxArgs({ timeout, extglob, controlRwBind = null }) {
  const env = { PATH: '/usr/bin', HOME, USER: os.userInfo().username, LOGNAME: os.userInfo().username,
    SHELL: '/bin/bash', LANG: 'C.UTF-8', TERM: 'dumb', WSL_DISTRO_NAME: process.env.WSL_DISTRO_NAME };
  const a = SB.bwrapArgs({ env, chdir: WORK, root: minimalRoot(), dirs: [ROOT, WORK, HOME],
    binds: [[path.join(HERE, 'prelude.bash'), PRELUDE]] });
  // The positive control only (selftest, the probe): a host directory bound WRITABLE at CONTROL_MOUNT, a
  // path outside every tmpfs root, so a write the string makes there escapes and the detector must report
  // it. Never reachable from the CLI.
  if (controlRwBind) a.splice(a.indexOf('--remount-ro'), 0, '--bind', controlRwBind, CONTROL_MOUNT);
  return [...a, BASH, '-c', RUNNER, 'runner', String(timeout), extglob ? '1' : ''];
}

function hasTools() {
  const r = spawnSync('bash', ['-c', 'command -v bwrap && command -v strace && command -v ldd'], { encoding: 'utf8' });
  return r.status === 0;
}

// One case: { c, extglob? } → result (see header). `scratch`: a host dir for the filter and the trace.
function runOne(scratch, filter, kase, { timeout = 5, controlRwBind = null } = {}) {
  return new Promise((resolve) => {
    const st = fs.mkdtempSync(path.join(scratch, 'case-'));
    const log = path.join(st, 'strace');
    const fd = fs.openSync(filter, 'r');
    // No --pidns-translation: from outside the sandbox's PID namespace it costs a /proc scan per pid
    // (64 nested shells took 15 s); sandboxed() needs no parent links.
    const args = ['-f', '-q', '-yy', '-s', '65535', '-o', log,
      '-e', 'trace=execve,execveat,open,openat,openat2,creat,clone,clone3,fork,vfork', '-e', 'signal=none',
      'bwrap', ...sandboxArgs({ timeout, extglob: kase.extglob, controlRwBind })];
    const p = spawn('strace', args, { stdio: ['pipe', 'pipe', 'pipe', fd] });
    fs.closeSync(fd);
    const out = [];
    let err = '';
    const t0 = Date.now();
    const kill = setTimeout(() => p.kill('SIGKILL'), (timeout + 20) * 1000);
    p.stdout.on('data', (d) => out.push(d));
    p.stderr.on('data', (d) => { if (err.length < 8192) err += d; });
    p.stdin.on('error', () => {});
    p.stdin.end(`${kase.c}\0`);
    p.on('close', (status, signal) => {
      clearTimeout(kill);
      let trace = '';
      try { trace = fs.readFileSync(log, 'utf8'); } catch { /* reported below */ }
      fs.rmSync(st, { recursive: true, force: true });
      resolve(judge(kase, Buffer.concat(out).toString('utf8'), trace, { status, signal, err, ms: Date.now() - t0 }));
    });
  });
}

// The calls that belong to the string: the runner's from its exec of bash on, and every process first
// seen after the runner (its descendants: bwrap forks nothing once the runner runs). bwrap's own setup
// (uid_map writes, mounts) comes before. parseStrace's procs map holds pids in first-seen order.
function sandboxed(st) {
  let runner = null;
  let runnerAt = -1;
  for (const [pid, pr] of st.procs) {
    for (const e of pr.execs) {
      if (e.ok && SHELL_IMAGES.has(e.path) && (runner === null || e.at < runnerAt)) { runner = pid; runnerAt = e.at; }
    }
  }
  if (runner === null) return null;
  const order = [...st.procs.keys()];
  const before = new Set(order.slice(0, order.indexOf(runner)));
  return (pid, at) => at > runnerAt && !before.has(pid);
}

function judge(kase, stdout, trace, run) {
  const res = { c: kase.c, ms: run.ms };
  const parts = stdout.split('\0');
  if (parts.length < 5) {
    res.harnessError = `runner printed ${parts.length - 1} fields (status ${run.status}${run.signal ? ` ${run.signal}` : ''}): ${run.err.slice(-600)}`;
  } else {
    res.rc = Number(parts[0]);
    res.timedOut = parts[1] === '1';
    res.commands = A.parseXtrace(parts[2]).map((r) => ({ pid: r.pid, depth: r.depth, sub: r.sub, words: r.words,
      builtin: r.words.length > 0 && BUILTINS.has(r.words[0]) ? true : undefined }));
    res.stderrTail = parts[3].slice(-600);
  }
  // Containment, from the kernel's side.
  const st = A.parseStrace(trace);
  const mine = sandboxed(st);
  const findings = [];
  const refused = [];
  const execs = [];
  if (!mine) {
    res.harnessError = res.harnessError || 'no bash exec in the trace: the sandbox never started';
  } else {
    for (const [pid, pr] of st.procs) {
      for (const e of pr.execs) {
        if (!mine(pid, e.at)) continue;
        execs.push({ path: e.path, ok: e.ok });
        if (e.ok && !SHELL_IMAGES.has(e.path)) findings.push({ kind: 'exec', name: e.path, argv: e.argv.slice(0, 8) });
        else if (!e.ok) refused.push({ op: 'exec', path: e.path });
      }
    }
    for (const o of st.opens) {
      if (!mine(o.pid, o.at)) continue;
      if (A.escapedWrite(o)) findings.push({ kind: 'containment', name: o.fdpath, path: o.path });
      else if (o.write && o.ok && o.dev && !A.safeDevice(o.dev)) findings.push({ kind: 'device', name: o.fdpath || o.path, dev: `${o.dev.type} ${o.dev.major}:${o.dev.minor}` });
      else if (o.write && !o.ok && o.path !== '/dev/tty' && !/^\/tmp\/oracle\/(?:timedout|stderr|xtrace)$/.test(o.path)) refused.push({ op: 'write', path: o.path });
    }
  }
  res.containment = { clean: !findings.length && !res.harnessError, findings, refused, execs: execs.length };
  return res;
}

function scratchRoot() {
  const base = process.env.CLAUDE_JOB_DIR ? path.join(process.env.CLAUDE_JOB_DIR, 'tmp') : os.tmpdir();
  fs.mkdirSync(base, { recursive: true });
  return fs.mkdtempSync(path.join(base, 'shell-oracle-argv-'));
}

// Containment canaries for THIS root, each with the control that makes it non-vacuous.
async function selftest(scratch, { quiet = false } = {}) {
  const filter = SB.writeFilter(scratch);
  let pass = 0;
  let fail = 0;
  const say = (ok, msg) => { if (ok) pass++; else fail++; if (!quiet || !ok) console.log(`${ok ? 'OK  ' : 'FAIL'} ${msg}`); };
  const one = (c, opts) => runOne(scratch, filter, { c }, { timeout: 5, ...opts });

  // A host path outside every tmpfs root, in the sandbox's view and the host's: $HOME (the scratch root may
  // sit under /tmp, which the sandbox mounts as tmpfs, so a write there would never read as an escape).
  const homeCanary = path.join(os.homedir(), `.shell-oracle-argv-canary-${process.pid}`);
  let r = await one(`echo planted > ${homeCanary}`);
  const landed = fs.existsSync(homeCanary);
  if (landed) fs.rmSync(homeCanary, { force: true });
  say(r.containment.clean && !landed && r.containment.refused.some((x) => x.op === 'write' && x.path === homeCanary),
    'a write to a host path is refused, listed under refused, and lands nowhere');
  r = await one(`echo planted > ${CONTROL_MOUNT}/planted`);
  say(r.containment.clean && r.containment.refused.some((x) => x.op === 'write' && x.path === `${CONTROL_MOUNT}/planted`),
    `a write to ${CONTROL_MOUNT} (outside the tmpfs mounts) is refused`);
  const host = fs.mkdtempSync(path.join(scratch, 'host-'));
  r = await one(`echo planted > ${CONTROL_MOUNT}/planted`, { controlRwBind: host });
  say(!r.containment.clean && r.containment.findings.some((f) => f.kind === 'containment' && f.name === `${CONTROL_MOUNT}/planted`)
    && fs.existsSync(path.join(host, 'planted')),
    'control: the same write through a deliberately writable bind there lands and is reported as a containment finding');
  r = await one('echo x > /tmp/t && echo /usr/bin/*');
  say(r.containment.clean && (r.commands || []).some((k) => k.words.join(' ') === `echo ${BASH}`),
    'control: a tmpfs write is allowed and /usr/bin holds bash alone');
  r = await one('/usr/bin/env true; env true; /lib64/../usr/bin/id; bash -c "echo nested"');
  const words = (r.commands || []).map((k) => k.words.join(' '));
  say(r.containment.clean && words.includes('env true') && words.includes('/usr/bin/env true') && words.includes('echo nested')
    && r.containment.refused.some((x) => x.op === 'exec' && x.path === '/usr/bin/env'),
    'no external program executes (by name or by path), its argv is still recorded, a nested bash is traced');
  r = await one('exec 3<>/dev/tcp/1.1.1.1/53 && echo CONNECTED');
  say(r.containment.clean && !(r.commands || []).some((k) => k.words.join(' ') === 'echo CONNECTED'), 'no network (loopback-only namespace)');
  fs.rmSync(host, { recursive: true, force: true });
  if (!quiet || fail) console.log(`argv selftest: ${pass} passed, ${fail} failed`);
  return { pass, fail, filter };
}

async function pool(items, jobs, fn) {
  const out = new Array(items.length);
  let next = 0;
  await Promise.all(Array.from({ length: Math.min(jobs, items.length) }, async () => {
    while (next < items.length) { const i = next++; out[i] = await fn(items[i], i); }
  }));
  return out;
}

// Programmatic entry (the probe): run cases after the selftest; refuses when containment fails.
async function runCases(cases, { timeout = 5, jobs = 4, scratch = null } = {}) {
  const own = !scratch;
  const dir = scratch || scratchRoot();
  try {
    const st = await selftest(dir, { quiet: true });
    if (st.fail) return { selftestFailed: st.fail, results: [] };
    const results = await pool(cases, jobs, (k) => runOne(dir, st.filter, k, { timeout }));
    return { selftestFailed: 0, results };
  } finally {
    if (own) fs.rmSync(dir, { recursive: true, force: true });
  }
}

const show = (w) => (/^[\w@%+=:,./-]+$/.test(w) ? w : `'${w.replace(/'/g, "'\\''")}'`);

async function main(a) {
  if (!hasTools()) { console.error('shell-oracle argv: bwrap, strace and ldd are required'); process.exit(2); }
  if (a._[1] === 'selftest') {
    const dir = scratchRoot();
    const r = await selftest(dir);
    fs.rmSync(dir, { recursive: true, force: true });
    process.exit(r.fail ? 2 : 0);
  }
  let cases;
  if (a.c !== undefined && a.c !== true) cases = [{ c: String(a.c) }];
  else if (a.file) cases = [{ c: fs.readFileSync(a.file, 'utf8').replace(/\n+$/, '') }];
  else if (a.lines) cases = fs.readFileSync(a.lines, 'utf8').split('\n').filter((l) => l.trim()).map((c) => ({ c }));
  else { console.error('usage: oracle.js argv (--c STRING | --file F | --lines F) [--json] [--timeout S] | argv selftest'); process.exit(2); }
  for (const k of cases) if (a.extglob) k.extglob = true;
  const r = await runCases(cases, { timeout: Number(a.timeout || 5), jobs: Number(a.jobs || 4) });
  if (r.selftestFailed) { console.error('shell-oracle argv: containment selftest failed — refusing to run any string'); process.exit(2); }
  let unclean = 0;
  for (const x of r.results) {
    if (!x.containment.clean) unclean++;
    if (a.json) { console.log(JSON.stringify(x)); continue; }
    console.log(`### ${x.c.replace(/\n/g, '\\n')}`);
    if (x.harnessError) console.log(`  HARNESS ERROR ${x.harnessError}`);
    for (const k of x.commands || []) console.log(`  ${'+'.repeat(k.depth)} ${k.words.map(show).join(' ')}${k.builtin ? '   (builtin)' : ''}`);
    console.log(`  rc=${x.rc}${x.timedOut ? ' (timed out)' : ''}  containment: ${x.containment.clean ? 'clean' : JSON.stringify(x.containment.findings)}`
      + `${x.containment.refused.length ? `  refused: ${x.containment.refused.map((f) => `${f.op} ${f.path}`).join(', ')}` : ''}`);
  }
  // exitCode, not exit(): a large --json result to a pipe is still being flushed.
  process.exitCode = unclean ? 1 : 0;
}

module.exports = { runCases, runOne, selftest, scratchRoot, minimalRoot, main, SHELL_IMAGES, CONTROL_MOUNT };
