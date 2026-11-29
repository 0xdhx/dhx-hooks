#!/usr/bin/env node
// extractor-stream-split.js — check 4 of scripts/extractor-candidate-verify.sh: which corpus calls a candidate
// extractor changes in the stream a hook actually reads (2026-11-24).
//
//   node scripts/extractor-stream-split.js <base libdir> <cand libdir> <corpus.jsonl> <outdir> [jobs]
//
// For every call (no pre-scan: a change may show on a call holding no expansion character), both libraries'
// CLI streams are compared byte for byte:
//   --scoped  the git guard (and the goodnight scope guard): the CLI's exact bytes, `cliScoped(c)`;
//   --json    the scope guard and gh-issue-write: the CLI's whole `--json` object, `cliJson(c)`;
//   filled    the key-read guard's FILLED VALUES pass, which calls the library in process: the whole
//             `extractCommands(c, FILLED_OPTIONS)` result, with the options the guard beside each library
//             (<libdir>/../dhx-key-read-guard.js) exports. A guard from before that export (2026-11-24) is read
//             through the K13 option set of that date below; one with no FILLED VALUES pass at all (before
//             K13) reads no filled extraction, so its replays move only through its deny re-evaluator.
// A library from before those exports (any base older than 2026-11-24) is read through the CLI's inline form of
// that date: SCOPED_OPTIONS below through its own `encodeScoped(commands, overflow, budget, joins, cdpath)`, and the
// ten-field `--json` pick plus `opaque`, `joins`, `cdpath`. An older library ignores an option it does not know and
// an argument its `encodeScoped` does not take, so the fallback reads what that library's CLI wrote, except where a
// library knew an option its own CLI did not pass. A library exporting no `encodeScoped` (before 2026-10-10) throws.
// Writes <outdir>/scoped.jsonl, <outdir>/json.jsonl and <outdir>/filled.jsonl ({c, cwd}, corpus order) and prints
// one summary line. Any throw exits 1 (the battery reports the split as crashed), a guard that throws on load
// included. Required as a module, exports `streams(lib, filledOptions)` and `filledOptionsOf(libdir)`.
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const readline = require('readline');
const { Worker, isMainThread, parentPort, workerData } = require('worker_threads');

// The CLI's `--scoped` options and `--json` pick as of 2026-11-24, for a library that exports neither.
const FALLBACK_SCOPED_OPTIONS = Object.freeze({ fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true, pathHints: true, provenance: true, flowJoins: true });
// The key-read guard's FILLED VALUES options as of 2026-11-24 (vendor transform K13), for a guard exporting none.
const FALLBACK_FILLED_OPTIONS = Object.freeze({ fillTopLevel: true, altValues: true, srcWords: true, readTargets: true });
// gh-issue-write's paired fallback (2026-11-29) reads `extractCommands(str, { fillTopLevel: true, srcWords: true })` in process (srcWords since 2026-11-29: its default reading)
// (FILLED_NODE in that hook; probe-gh-issue-write's cross-file cell holds the two option sets equal).
const GH_FILLED_OPTIONS = Object.freeze({ fillTopLevel: true, srcWords: true });
const fallbackPick = ({ words, via, scope, alt, unresolvedAt, subst, unknown, unescaped, split, pasted }) => ({ words, via, scope, alt, unresolvedAt, subst, unknown, unescaped, split, pasted });

// The options the key-read guard beside <libdir> exports, else the fallback; `own` says which.
function filledOptionsOf(libdir) {
  const guard = path.resolve(libdir, '..', 'dhx-key-read-guard.js');
  const o = fs.existsSync(guard) ? require(guard).FILLED_OPTIONS : undefined;
  return o ? { options: o, own: true } : { options: FALLBACK_FILLED_OPTIONS, own: false };
}

function streams(L, filledOptions = FALLBACK_FILLED_OPTIONS) {
  const scopedOptions = L.SCOPED_OPTIONS || FALLBACK_SCOPED_OPTIONS;
  const scoped = typeof L.cliScoped === 'function' ? L.cliScoped : (c) => {
    const r = L.extractCommands(c, { ...scopedOptions });
    return L.encodeScoped(r.commands, r.overflow, r.budget, r.joins, r.cdpath);
  };
  const json = typeof L.cliJson === 'function' ? L.cliJson : (c) => {
    const { commands, opaque, joins, cdpath } = L.extractCommands(c);
    return JSON.stringify({ commands: commands.map(fallbackPick), opaque, joins, cdpath });
  };
  const filled = (c) => JSON.stringify(L.extractCommands(c, { ...filledOptions }));
  const ghFilled = (c) => JSON.stringify(L.extractCommands(c, { ...GH_FILLED_OPTIONS }));
  return { scopedOptions, scoped, json, filledOptions, filled, ghFilled };
}
module.exports = { streams, filledOptionsOf, FALLBACK_SCOPED_OPTIONS, FALLBACK_FILLED_OPTIONS, GH_FILLED_OPTIONS };

if (!isMainThread) {
  // One shard: every call whose 0-based line index i has i % jobs === shard.
  const { base, cand, corpus, shard, jobs } = workerData;
  const A = streams(require(path.resolve(base, 'shell-commands.js')), filledOptionsOf(base).options);
  const B = streams(require(path.resolve(cand, 'shell-commands.js')), filledOptionsOf(cand).options);
  const sc = [], js = [], fi = [], gf = [];
  let i = -1, n = 0;
  readline.createInterface({ input: fs.createReadStream(corpus) }).on('line', (l) => {
    i++;
    if (i % jobs !== shard) return;
    let o;
    try { o = JSON.parse(l); } catch { return; }
    if (typeof o.c !== 'string') return;
    n++;
    const line = JSON.stringify({ c: o.c, cwd: o.cwd });
    if (A.scoped(o.c) !== B.scoped(o.c)) sc.push([i, line]);
    if (A.json(o.c) !== B.json(o.c)) js.push([i, line]);
    if (A.filled(o.c) !== B.filled(o.c)) fi.push([i, line]);
    if (A.ghFilled(o.c) !== B.ghFilled(o.c)) gf.push([i, line]);
  }).on('close', () => parentPort.postMessage({ n, sc, js, fi, gf }));
} else if (require.main === module) {
  const [base, cand, corpus, out, j] = process.argv.slice(2);
  if (!base || !cand || !corpus || !out) {
    process.stderr.write('usage: extractor-stream-split.js <base libdir> <cand libdir> <corpus.jsonl> <outdir> [jobs]\n');
    process.exit(2);
  }
  const jobs = Math.max(1, Number(j) || Math.min(16, Math.max(1, os.cpus().length - 2)));
  let n = 0, left = jobs, failed = false;
  const sc = [], js = [], fi = [], gf = [];
  for (let shard = 0; shard < jobs; shard++) {
    const w = new Worker(__filename, { workerData: { base, cand, corpus, shard, jobs } });
    w.on('message', (m) => { n += m.n; sc.push(...m.sc); js.push(...m.js); fi.push(...m.fi); gf.push(...m.gf); });
    w.on('error', (e) => { failed = true; process.stderr.write(`extractor-stream-split: shard ${shard}: ${e && e.stack}\n`); });
    w.on('exit', () => {
      if (--left) return;
      if (failed) process.exit(1);
      const write = (f, rows) => { rows.sort((a, b) => a[0] - b[0]); fs.writeFileSync(path.join(out, f), rows.map((r) => r[1]).join('\n') + (rows.length ? '\n' : '')); };
      write('scoped.jsonl', sc);
      write('json.jsonl', js);
      write('filled.jsonl', fi);
      write('gh-filled.jsonl', gf);
      const src = (d) => (filledOptionsOf(d).own ? 'its guard\'s FILLED_OPTIONS' : 'the 2026-11-24 fallback');
      console.log(`   corpus ${n} calls, all compared (the CLI's streams); --scoped differs on ${sc.length}, --json on ${js.length}, `
        + `the key-read guard's filled extraction on ${fi.length} (base ${src(base)}, cand ${src(cand)}), `
        + `gh-issue-write's filled extraction on ${gf.length}`);
    });
  }
}
