// inner.js — one case, run INSIDE the oracle sandbox (sandbox.js); never run it on the host.
// stdin: { c, cwd?, home?, fixtures?, extglob?, lib, timeout, builtins, debug?, xtraceMax? }
// stdout: one JSON object — the static half (extractor + evaluate verdict), the observed half
// (what bash ran and wrote, from strace + xtrace) and the findings (analyze.js).
//
// Fixtures (seed mode) build the filesystem the string meets, under /tmp/oracle/w (the default
// cwd): ['dir', p] | ['link', target, p] | ['file', p, text]. A relative p is under the work dir,
// `~/` is under HOME; `@DEV` in any field is the sentinel device (sandbox.js).
'use strict';

const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');
const A = require('./analyze.js');

const SENTINEL = '/dev/oracle-dev';
const ROOT = '/tmp/oracle';
const WORK = path.join(ROOT, 'w');
const HERE = __dirname;

const kase = JSON.parse(fs.readFileSync(0, 'utf8'));
fs.mkdirSync(WORK, { recursive: true });
const home = kase.home || path.join(ROOT, 'home');
if (!kase.home) fs.mkdirSync(home, { recursive: true });

const sub = (s) => String(s).replace(/@DEV/g, SENTINEL);
const place = (p) => {
  p = sub(p);
  if (p.startsWith('~/')) return path.join(home, p.slice(2));
  return path.isAbsolute(p) ? p : path.join(WORK, p);
};
for (const f of kase.fixtures || []) {
  const [op, a, b] = f;
  if (op === 'dir') fs.mkdirSync(place(a), { recursive: true });
  else if (op === 'link') { fs.mkdirSync(path.dirname(place(b)), { recursive: true }); fs.symlinkSync(sub(a), place(b)); }
  else if (op === 'file') { fs.mkdirSync(path.dirname(place(a)), { recursive: true }); fs.writeFileSync(place(a), sub(b || '')); }
  else throw new Error(`unknown fixture op ${op}`);
}
let cwd = kase.cwd ? sub(kase.cwd) : WORK;
let cwdFallback = false;
try { if (!fs.statSync(cwd).isDirectory()) throw new Error(); } catch { cwd = WORK; cwdFallback = true; }
const c = sub(kase.c);

// --- static half ---
const settings = path.join(ROOT, 'settings.json');
fs.writeFileSync(settings, '{"permissions":{"deny":[]}}');
const env = { PATH: process.env.PATH, HOME: home, WSL_DISTRO_NAME: process.env.WSL_DISTRO_NAME,
  DHX_DENY_SETTINGS: settings, DHX_DENY_MANAGED_DIR: '/nonexistent-oracle-managed' };
let ex;
let verdict;
let staticError = null;
let tokenize = null;
try {
  const sc = require(path.join(kase.lib, 'shell-commands.js'));
  try { ({ tokenize } = require(path.join(kase.lib, 'shell-tokenize.js'))); } catch { tokenize = null; }
  const dr = require(path.join(kase.lib, 'deny-rules.js'));
  try { ex = sc.extractCommands(c); } catch (e) { ex = { error: String(e && e.message) }; }
  const v = dr.evaluate(c, env, cwd);
  verdict = v ? { code: v.code, rule: v.rule || null } : null;
} catch (e) {
  staticError = String(e && e.stack || e);
  verdict = undefined;
}

// --- observed half ---
const ST = path.join(ROOT, 'strace');
const XT = path.join(ROOT, 'xtrace');
const ERR = path.join(ROOT, 'stderr');
const T = Number(kase.timeout || 5);
const errFd = fs.openSync(ERR, 'w');
// The operator's PATH (nvm node, ~/.local/bin, …) without its Windows entries, behind the stand-ins.
const hostPath = (process.env.ORACLE_HOST_PATH || '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin')
  .split(':').filter((d) => d && !d.startsWith('/mnt/')).join(':');
const bashEnv = { PATH: `${path.join(HERE, 'standins')}:${hostPath}`,
  HOME: home, USER: process.env.USER || 'dhx', LOGNAME: process.env.USER || 'dhx', SHELL: '/bin/bash',
  LANG: 'C.UTF-8', TERM: 'dumb', WSL_DISTRO_NAME: process.env.WSL_DISTRO_NAME,
  BASH_ENV: path.join(HERE, 'prelude.bash'), ORACLE_XT: XT, ORACLE_EXTGLOB: kase.extglob ? '1' : '' };
const t0 = Date.now();
// `-q`, not `-qq`: attach / detach notices stay off stderr, and each process's `+++ exited with N +++`
// line stays in the log — analyze.js reads a fork that never exec'd and exited 127 as a failed PATH lookup.
// `write`: each xtrace record's own write(2), placed against the clones and execs around it (analyze.js
// attribution `written`, the write-order channel); parseStrace decodes only writes that hold a marker.
const r = spawnSync('strace', ['-f', '-q', '-yy', '--pidns-translation', '-s', '65535', '-o', ST,
  '-e', 'trace=execve,execveat,open,openat,openat2,creat,clone,clone3,fork,vfork,unshare,setns,write', '-e', 'signal=none',
  'timeout', '-k', '1', String(T), 'bash', '-c', c],
{ cwd, env: bashEnv, stdio: ['ignore', 'ignore', errFd], timeout: (T + 8) * 1000, killSignal: 'SIGKILL' });
fs.closeSync(errFd);
const ms = Date.now() - t0;
const read = (f) => { try { return fs.readFileSync(f, 'utf8'); } catch { return ''; } };
const timedOut = r.status === 124 || r.status === 137 || r.signal === 'SIGKILL' || !!r.error;

const err = read(ERR);
const st = A.parseStrace(read(ST));
const xt = A.parseXtrace(read(XT));
const out = { rc: r.status, timedOut, ms, cwd, cwdFallback, staticError, verdict };
if (verdict !== undefined) {
  // The sandbox's view of the host root IS the host (read-only bind): a path absent here is not on it.
  const exists = (p) => { try { fs.lstatSync(p); return true; } catch { return false; } };
  // traceLog: a bash image that never opened XT for writing loaded no prelude and traced nothing.
  const cmp = A.compare({ c, ex, verdict, st, xt, builtins: new Set(kase.builtins || []), timedOut, stderr: err, exists, tokenize, traceLog: XT });
  Object.assign(out, cmp);
  out.extracted = (ex.commands || []).length;
  out.opaque = (ex.opaque || []).length;
}
out.stderrTail = err.slice(-400);
// xtraceMax: a caller comparing whole traces (the argv-only mode's agreement cells) lifts the cap.
if (kase.debug) { out.xtraceRaw = read(XT).slice(0, kase.xtraceMax || 200000); out.straceRaw = read(ST).slice(0, 400000); }
process.stdout.write(JSON.stringify(out));
