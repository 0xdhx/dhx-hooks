#!/usr/bin/env node
// key-guard-corpus-diff.js — the key-read guard's verdict, BEFORE vs AFTER a change, over every call
// in a Bash-call corpus (scripts/bash-call-corpus.py). A guard change is measured here before it
// ships: every call whose verdict moves is a new refusal to justify or a refusal it no longer makes.
//
//   node scripts/key-guard-corpus-diff.js --base <hook.js> --cand <hook.js> --corpus <file.jsonl[.gz]>
//        [--config <key-read-guard.json>] [--settings <settings.json>] [--prefilter]
//        [--examples 8] [--jobs N] [--timeout 20]
//
// <hook.js> is a whole dhx-key-read-guard.js build with its ./lib beside it — e.g. a
// `git show <rev>:dhx/dhx-key-read-guard.js` export next to a copy of dhx/lib/, and a scratch
// candidate from `scripts/vendor-dhx-key-read-guard.py --out`. Each call is judged the way Claude
// Code judges it: the hook is SPAWNED with the PreToolUse payload on stdin, in the call's recorded
// cwd (a cwd that no longer exists is replaced by `/` for the spawn and counted; the payload keeps
// the recorded one). Both sides read the same inventory: --config (default: this repo's
// config/key-read-guard.json, passed as DHX_KEY_GUARD_CONFIG — a scratch build would otherwise
// resolve ../config beside itself and find none). --settings is the user settings file whose Bash
// deny rules the hosted deny re-evaluator applies (default: $CLAUDE_CONFIG_DIR/settings.json, else
// ~/.claude/settings.json); managed settings are pinned off so both sides judge one rule set.
//
// A verdict is `allow`, or `block:<class>` from the deny text — key, secret, container-read,
// container-broad-mount, container-readback, too-large, internal, guard-other, or deny-rule (the
// hosted re-evaluator) — or `rc<N>` / `allow+output` for anything else the hook did. Prints the
// corpus size, then one entry per verdict transition ("block:secret -> allow", …) with a count and
// the lowest-numbered examples; `{}` means nothing moved. Calls whose verdict held but whose deny
// target changed are listed apart (`same verdict, new target`), so a moved target never hides.
// `latency:` is each side's median / p95 spawn wall time over the judged calls (sides alternate
// first-run by call number, so neither always pays a cold cache).
//
// --prefilter judges only calls one of the two builds' own Bash gates could pass. A build exporting
// `prefilterPasses` (vendor transform K17, 2026-11-24) is loaded in-process with --config and asked at
// each call's recorded cwd (`/` when none), so its pattern and cwd halves count; an older build is
// modelled by its word list: the BASH_PREFILTER_RE words (id_, .ssh, .aws, docker, podman, nerdctl),
// /run/secrets, and every inventory word derived from --config (secret_dirs entry NAMES and basenames,
// secret_files basenames), case-insensitive. Both hooks allow any other call right after the deny
// re-evaluator, so a call no gate passes cannot move — provided an older build's gate really is that
// word list (diff it before trusting a prefiltered `{}`). Off by default.
//
// WATCHDOG. Calls are judged in --jobs worker threads (default: CPUs - 2, at most 16); each spawn
// runs under a --timeout second watchdog (default 20; the live hook gets 5) and is SIGKILLed when it
// overruns. A hung side is listed under `watchdog:` with its 1-based stream number, and the other
// side's verdict is still recorded there. Exit 3 when the watchdog fired: a hang is a fail-open in
// the live hook (CC kills it at its timeout and the call runs unjudged), so a pass with one is never
// a clean `{}`. Exit 2 on a usage error or when --base and --cand resolve to the same file; exit 1
// when the corpus holds no calls, or none survives --prefilter.
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const readline = require('readline');
const zlib = require('zlib');
const { spawnSync } = require('child_process');
const { Worker, isMainThread, parentPort, workerData } = require('worker_threads');

function verdictOf(r) {
  if (r.error || r.signal) return { hung: true, why: r.error ? r.error.code || String(r.error) : r.signal };
  const err = String(r.stderr || '').trim();
  const out = String(r.stdout || '').trim();
  if (r.status === 0) return { k: err || out ? 'allow+output' : 'allow' };
  if (r.status !== 2) return { k: `rc${r.status}` };
  let cls = 'deny-rule';
  if (err.startsWith('Key read guard:')) {
    if (/, a configured secret file \(/.test(err)) cls = 'secret';
    else if (/, which matches a protected credential \(/.test(err)) cls = 'key';
    else if (/^Key read guard: this container command hands /.test(err)) cls = 'container-read';
    else if (/^Key read guard: this container command mounts /.test(err)) cls = 'container-broad-mount';
    else if (/^Key read guard: `compose config` /.test(err)) cls = 'container-readback';
    else if (/^Key read guard: this Bash command is over /.test(err)) cls = 'too-large';
    else if (/^Key read guard: internal error/.test(err)) cls = 'internal';
    else cls = 'guard-other';
  }
  const m = /would read '([\s\S]*?)', (?:a configured secret file|which matches a protected credential)/.exec(err);
  return { k: `block:${cls}`, target: m ? m[1] : null };
}

if (!isMainThread) {
  // One call at a time, both sides; the side that runs first alternates with the call number.
  const { base, cand, env, timeoutMs } = workerData;
  const judge = (hook, payload, cwd) => {
    const t = process.hrtime.bigint();
    const r = spawnSync(process.execPath, [hook], {
      input: payload, cwd, env, timeout: timeoutMs, killSignal: 'SIGKILL', encoding: 'utf8',
      maxBuffer: 16 * 1024 * 1024,
    });
    return Object.assign(verdictOf(r), { ms: Number(process.hrtime.bigint() - t) / 1e6 });
  };
  parentPort.on('message', ({ i, c, cwd }) => {
    let spawnCwd = '/';
    let gone = false;
    if (cwd) {
      try { if (fs.statSync(cwd).isDirectory()) spawnCwd = cwd; else gone = true; } catch { gone = true; }
    }
    const payload = JSON.stringify(Object.assign({ session_id: 'key-guard-corpus-diff', hook_event_name: 'PreToolUse',
      tool_name: 'Bash', tool_input: { command: c } }, cwd ? { cwd } : {}));
    const order = i % 2 ? [['A', base], ['B', cand]] : [['B', cand], ['A', base]];
    const res = {};
    for (const [side, hook] of order) res[side] = judge(hook, payload, spawnCwd);
    parentPort.postMessage({ i, A: res.A, B: res.B, gone });
  });
  return;
}

const args = {};
for (let i = 2; i < process.argv.length; i++) {
  const a = process.argv[i];
  if (a === '--prefilter') { args.prefilter = true; continue; }
  if (!a.startsWith('--') || i + 1 >= process.argv.length) {
    console.error(`key-guard-corpus-diff: bad argument '${a}' (see header)`); process.exit(2);
  }
  args[a.slice(2)] = process.argv[++i];
}
for (const k of ['base', 'cand', 'corpus']) {
  if (!args[k]) { console.error(`key-guard-corpus-diff: --${k} is required (see header)`); process.exit(2); }
}
for (const k of ['base', 'cand']) {
  if (!fs.existsSync(args[k])) { console.error(`key-guard-corpus-diff: --${k} ${args[k]} does not exist`); process.exit(2); }
}
if (fs.realpathSync(args.base) === fs.realpathSync(args.cand)) {
  console.error('key-guard-corpus-diff: --base and --cand resolve to the same file'); process.exit(2);
}
const config = path.resolve(args.config || path.join(__dirname, '..', 'config', 'key-read-guard.json'));
if (!fs.existsSync(config)) { console.error(`key-guard-corpus-diff: --config ${config} does not exist`); process.exit(2); }
const settings = args.settings ||
  path.join(process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude'), 'settings.json');
const examples = Number(args.examples || 8);
const jobs = Math.max(1, Number(args.jobs || Math.min(16, Math.max(1, os.cpus().length - 2))));
const timeoutMs = Number(args.timeout || 20) * 1000;
const env = { ...process.env, DHX_KEY_GUARD_CONFIG: config, DHX_DENY_SETTINGS: settings,
  DHX_DENY_MANAGED_DIR: '/nonexistent-dhx-managed' };
delete env.CLAUDE_PROJECT_DIR;

// The guard's prefilter words, derived from --config the way secretInventory() derives them.
let prefilterRe = null;
if (args.prefilter) {
  const cfg = JSON.parse(fs.readFileSync(config, 'utf8'));
  const strings = (v) => (Array.isArray(v) ? v.filter((s) => typeof s === 'string') : []);
  const home = (p) => (p.startsWith('~/') ? path.join(os.homedir(), p.slice(2)) : p);
  const words = new Set(['id_', '.ssh', '.aws', 'docker', 'podman', 'nerdctl', '/run/secrets']);
  for (const d of strings(cfg.secret_dirs)) {
    const abs = path.resolve(home(d));
    words.add(path.basename(abs));
    try { for (const n of fs.readdirSync(abs)) words.add(n); } catch { /* an absent dir protects only its path */ }
  }
  for (const f of strings(cfg.secret_files)) words.add(path.basename(path.resolve(home(f))));
  words.delete('');
  prefilterRe = new RegExp([...words].map((w) => w.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('|'), 'i');
}
// A build that exports its own Bash gate (`prefilterPasses`, vendor transform K17 — the gate also passes
// pattern words and cwd-dependent calls no word list sees) is asked directly, in-process, at the call's
// cwd; a build without the export falls back to the word list above. A call is judged when EITHER side's
// gate passes it, so a gate change on one side never hides a moved verdict.
const gates = [];
if (args.prefilter) {
  process.env.DHX_KEY_GUARD_CONFIG = config;
  for (const k of ['base', 'cand']) {
    let m = null;
    try { m = require(path.resolve(args[k])); } catch (e) {
      console.error(`key-guard-corpus-diff: --${k} could not be loaded for --prefilter: ${e.message}`); process.exit(2);
    }
    const own = m !== null && typeof m.prefilterPasses === 'function';
    gates.push(own ? (c, cwd) => m.prefilterPasses(c, cwd || '/') : (c) => prefilterRe.test(c));
    console.error(`key-guard-corpus-diff: --${k} gate: ${own ? 'its own prefilterPasses' : 'the word list'}`);
  }
}

const moved = {};
const retargeted = { n: 0, ex: [] };
const hung = [];
const lat = { A: [], B: [] };
const slowest = { A: { ms: 0 }, B: { ms: 0 } };
const show = (c) => c.replace(/\s+/g, ' ').slice(0, 160);
let n = 0;
let judged = 0;
let skipped = 0;
let gone = 0;
let done = 0;

function push(bucket, task) {
  bucket.n++;
  bucket.ex.push({ i: task.i, s: `${task.cwd || ''} :: ${show(task.c)}` });
  bucket.ex.sort((x, y) => x.i - y.i);
  if (bucket.ex.length > examples) bucket.ex.length = examples;
}

function record(task, m) {
  done++;
  if (m.gone) gone++;
  for (const side of ['A', 'B']) {
    const v = m[side];
    if (v.hung) hung.push({ i: task.i, side, why: v.why, other: m[side === 'A' ? 'B' : 'A'].k || 'hung', cwd: task.cwd, c: show(task.c) });
    else {
      lat[side].push(v.ms);
      if (v.ms > slowest[side].ms) slowest[side] = { ms: Math.round(v.ms), i: task.i };
    }
  }
  if (m.A.hung || m.B.hung) return;
  if (m.A.k !== m.B.k) push(moved[`${m.A.k} -> ${m.B.k}`] ||= { n: 0, ex: [] }, task);
  else if (m.A.target !== m.B.target) push(retargeted, task);
}

const idle = [];
const waiters = [];
const workers = new Set();
function spawnWorker() {
  const w = new Worker(__filename, { workerData: { base: path.resolve(args.base), cand: path.resolve(args.cand), env, timeoutMs } });
  w.task = null;
  w.on('message', (m) => {
    const task = w.task;
    if (!task || m.i !== task.i) return;
    record(task, m);
    release(w);
  });
  w.on('error', (err) => {
    // A worker that dies takes its call with it: listed as hung on both sides, never dropped.
    const task = w.task;
    if (task) {
      hung.push({ i: task.i, side: 'worker', why: String(err && err.message || err), cwd: task.cwd, c: show(task.c) });
      done++;
    }
    w.task = null;
    workers.delete(w);
    const fresh = spawnWorker();
    workers.add(fresh);
    release(fresh);
  });
  return w;
}
function release(w) {
  w.task = null;
  const next = waiters.shift();
  if (next) next(w); else idle.push(w);
}
const take = () => (idle.length ? Promise.resolve(idle.pop()) : new Promise((r) => waiters.push(r)));
for (let k = 0; k < jobs; k++) { const w = spawnWorker(); workers.add(w); idle.push(w); }
const progress = setInterval(() => process.stderr.write(`key-guard-corpus-diff: ${done}/${judged} judged, ${hung.length} hung\n`), 30000);

const pct = (xs, p) => {
  if (!xs.length) return '-';
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.floor(p * s.length))].toFixed(1);
};

(async () => {
  const raw = fs.createReadStream(args.corpus);
  const input = /\.gz$/.test(args.corpus) ? raw.pipe(zlib.createGunzip()) : raw;
  for await (const line of readline.createInterface({ input, crlfDelay: Infinity })) {
    if (!line.trim()) continue;
    const o = JSON.parse(line);
    const c = typeof o === 'string' ? o : o.c;
    const cwd = (o && typeof o === 'object' && o.cwd) || undefined;
    n++;
    if (typeof c !== 'string' || c === '') continue;
    if (gates.length && !gates.some((g) => g(c, cwd))) { skipped++; continue; }
    judged++;
    const task = { i: n, c, cwd };
    let w = await take();
    while (!workers.has(w)) w = await take();   // a worker that died idle is never handed a call
    w.task = task;
    w.postMessage({ i: task.i, c, cwd });
  }
  while (done < judged) await new Promise((r) => setTimeout(r, 100));
  clearInterval(progress);
  for (const w of workers) w.terminate();
  if (n === 0) { console.error(`key-guard-corpus-diff: ${args.corpus} holds no calls`); process.exit(1); }
  if (judged === 0) { console.error(`key-guard-corpus-diff: no call of ${n} survives --prefilter`); process.exit(1); }
  for (const t of [...Object.values(moved), retargeted]) t.ex = t.ex.map((x) => `#${x.i} ${x.s}`);
  console.log(`${n} calls: ${judged} judged, ${skipped} skipped by --prefilter, ${gone} spawned in / (recorded cwd gone)`);
  console.log(JSON.stringify(moved, null, 1));
  console.log(`same verdict, new target: ${JSON.stringify(retargeted, null, 1)}`);
  console.log(`watchdog (${timeoutMs / 1000} s): ${JSON.stringify(hung.sort((x, y) => x.i - y.i), null, 1)}`);
  console.log(`latency (spawn wall, ms): A median ${pct(lat.A, 0.5)} p95 ${pct(lat.A, 0.95)}; ` +
    `B median ${pct(lat.B, 0.5)} p95 ${pct(lat.B, 0.95)}`);
  console.log(`slowest: A ${slowest.A.ms} ms (#${slowest.A.i || '-'}), B ${slowest.B.ms} ms (#${slowest.B.i || '-'})`);
  process.exit(hung.length ? 3 : 0);
})();
