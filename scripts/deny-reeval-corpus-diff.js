#!/usr/bin/env node
// deny-reeval-corpus-diff.js — the deny re-evaluator's verdict, BEFORE vs AFTER a change, over every
// call in a Bash-call corpus (scripts/bash-call-corpus.py). A guard change is measured here before it
// ships: every call whose verdict moves is a new refusal to justify or a refusal it no longer makes.
//
//   node scripts/deny-reeval-corpus-diff.js --base <libdir> --cand <libdir> --corpus <file.jsonl[.gz]>
//        [--settings <settings.json>] [--examples 8] [--jobs N] [--timeout 20]
//
// <libdir> holds deny-rules.js and its siblings (shell-commands.js, shell-tokenize.js) — e.g. a
// `git show <rev>:dhx/lib/<f>` export for the baseline and a scratch candidate dir. --settings is the
// user settings file whose Bash deny rules apply (default: $CLAUDE_CONFIG_DIR/settings.json, else
// ~/.claude/settings.json); managed settings are pinned off so both sides judge the same rule set.
// Each call is judged in its recorded cwd. Prints the corpus size, then one entry per verdict
// transition ("allow -> dd-device", "rule Bash(x) -> allow", …) with a count and examples; `{}` means
// nothing moved. Examples are the lowest-numbered calls of each transition, so a rerun prints the same.
//
// WATCHDOG (2026-10-08). Calls are judged in --jobs worker threads (default: CPUs - 2, at most 16),
// each call under a --timeout second watchdog (default 20; the live hook gets 5). A call that
// overruns is killed with its worker, listed under `watchdog:` with its 1-based stream number and the
// side that hung, and the pass goes on; a call that hung on side A is then judged on side B alone, so
// the entry says what the candidate made of it (`other`). `slowest:` names each side's slowest call. Exit 3 when the
// watchdog fired: a hang in evaluate() is a fail-open in the live hook (CC kills it at its timeout
// and the call runs unjudged), so a pass with one is never a clean `{}`. Before 2026-10-08 the pass
// ran in-process with no watchdog, and the K4 measurement stalled on two calls for hours.
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const readline = require('readline');
const zlib = require('zlib');
const { Worker, isMainThread, parentPort, workerData } = require('worker_threads');

const key = (v) => (v ? v.code + (v.rule ? ` ${v.rule}` : '') : 'allow');

if (!isMainThread) {
  // One call at a time: side A, then side B, each reported as it finishes, so a hang names its side.
  const { base, cand, env } = workerData;
  const A = require(path.resolve(base, 'deny-rules.js'));
  const B = require(path.resolve(cand, 'deny-rules.js'));
  parentPort.on('message', ({ i, c, cwd, only }) => {
    for (const [side, lib] of [['A', A], ['B', B]].filter(([s]) => !only || s === only)) {
      const t = process.hrtime.bigint();
      const k = key(lib.evaluate(c, env, cwd));
      parentPort.postMessage({ i, side, k, ms: Number(process.hrtime.bigint() - t) / 1e6 });
    }
  });
  return;
}

const args = {};
for (let i = 2; i < process.argv.length; i += 2) args[process.argv[i].replace(/^--/, '')] = process.argv[i + 1];
for (const k of ['base', 'cand', 'corpus']) {
  if (!args[k]) { console.error(`deny-reeval-corpus-diff: --${k} is required (see header)`); process.exit(2); }
}
const settings = args.settings ||
  path.join(process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude'), 'settings.json');
const examples = Number(args.examples || 8);
const jobs = Math.max(1, Number(args.jobs || Math.min(16, Math.max(1, os.cpus().length - 2))));
const timeoutMs = Number(args.timeout || 20) * 1000;
if (fs.realpathSync(path.resolve(args.base, 'deny-rules.js')) === fs.realpathSync(path.resolve(args.cand, 'deny-rules.js'))) {
  console.error('deny-reeval-corpus-diff: --base and --cand resolve to the same module'); process.exit(2);
}
const env = { ...process.env, DHX_DENY_SETTINGS: settings, DHX_DENY_MANAGED_DIR: '/nonexistent-dhx-managed' };
delete env.CLAUDE_PROJECT_DIR;

const moved = {};
const hung = [];
const tasks = new Map();   // the full call behind each hung entry (the entry keeps 160 chars)
const slowest = { A: { ms: 0 }, B: { ms: 0 } };
const show = (c) => c.replace(/\s+/g, ' ').slice(0, 160);
let n = 0;
let done = 0;

function record(task, ka, kb) {
  done++;
  if (ka === kb) return;
  const t = (moved[`${ka} -> ${kb}`] ||= { n: 0, ex: [] });
  t.n++;
  t.ex.push({ i: task.i, s: `${task.cwd || ''} :: ${show(task.c)}` });
  t.ex.sort((x, y) => x.i - y.i);
  if (t.ex.length > examples) t.ex.length = examples;
}

const idle = [];
const waiters = [];
function spawn() {
  const w = new Worker(__filename, { workerData: { base: args.base, cand: args.cand, env } });
  w.task = null;
  w.on('message', (m) => {
    const task = w.task;
    if (!task || m.i !== task.i) return;
    if (m.ms > slowest[m.side].ms) slowest[m.side] = { ms: Math.round(m.ms), i: task.i };
    if (m.side === 'A') { task.ka = m.k; task.started = Date.now(); return; }
    record(task, task.ka, m.k);
    release(w);
  });
  w.on('error', (err) => {
    const task = w.task;
    if (task) { hung.push({ i: task.i, side: task.ka === undefined ? 'A' : 'B', error: String(err && err.message || err), cwd: task.cwd, c: show(task.c) }); tasks.set(task.i, task); done++; }
    w.task = null;
    workers.delete(w);
    const fresh = spawn();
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
const workers = new Set();
for (let k = 0; k < jobs; k++) { const w = spawn(); workers.add(w); idle.push(w); }

// The watchdog: a side running past the timeout is killed with its worker; a fresh one takes its place.
const dog = setInterval(() => {
  const now = Date.now();
  for (const w of [...workers]) {
    const task = w.task;
    if (!task || now - task.started <= timeoutMs) continue;
    hung.push({ i: task.i, side: task.ka === undefined ? 'A' : 'B', cwd: task.cwd, c: show(task.c) });
    tasks.set(task.i, task);
    done++;
    w.task = null;
    w.removeAllListeners('error');
    w.terminate();
    workers.delete(w);
    const fresh = spawn();
    workers.add(fresh);
    release(fresh);
  }
}, 250);
const progress = setInterval(() => process.stderr.write(`deny-reeval-corpus-diff: ${done}/${n} judged, ${hung.length} hung\n`), 30000);

(async () => {
  const raw = fs.createReadStream(args.corpus);
  const input = /\.gz$/.test(args.corpus) ? raw.pipe(zlib.createGunzip()) : raw;
  for await (const line of readline.createInterface({ input, crlfDelay: Infinity })) {
    if (!line.trim()) continue;
    const o = JSON.parse(line);
    const c = typeof o === 'string' ? o : o.c;
    const cwd = (o && o.cwd) || undefined;
    const task = { i: ++n, c, cwd, started: 0 };
    let w = await take();
    while (!workers.has(w)) w = await take();   // a worker that died idle is never handed a call
    w.task = task;
    task.started = Date.now();
    w.postMessage({ i: task.i, c, cwd });
  }
  while (done < n) await new Promise((r) => setTimeout(r, 100));
  // A call killed on side A never reached side B: judge B alone, so every hung call still pairs (or
  // says that B hung too) and "nothing moved" covers the corpus (2026-10-09 close review, round 1).
  for (const h of hung.filter((x) => x.side === 'A')) {
    const task = tasks.get(h.i);
    h.other = await new Promise((resolve) => {
      const w = new Worker(__filename, { workerData: { base: args.base, cand: args.cand, env } });
      const t = setTimeout(() => { w.terminate(); resolve({ side: 'B', hung: true }); }, timeoutMs);
      w.on('message', (m) => { clearTimeout(t); w.terminate(); resolve({ side: 'B', k: m.k, ms: Math.round(m.ms) }); });
      w.on('error', (err) => { clearTimeout(t); resolve({ side: 'B', error: String(err && err.message || err) }); });
      w.postMessage({ i: task.i, c: task.c, cwd: task.cwd, only: 'B' });
    });
  }
  clearInterval(dog);
  clearInterval(progress);
  for (const w of workers) w.terminate();
  if (n === 0) { console.error(`deny-reeval-corpus-diff: ${args.corpus} holds no calls`); process.exit(1); }
  for (const t of Object.values(moved)) t.ex = t.ex.map((x) => `#${x.i} ${x.s}`);
  console.log(`${n} calls`);
  console.log(JSON.stringify(moved, null, 1));
  console.log(`watchdog (${timeoutMs / 1000} s): ${JSON.stringify(hung.sort((x, y) => x.i - y.i), null, 1)}`);
  console.log(`slowest: A ${slowest.A.ms} ms (#${slowest.A.i || '-'}), B ${slowest.B.ms} ms (#${slowest.B.i || '-'})`);
  process.exit(hung.length ? 3 : 0);
})();
