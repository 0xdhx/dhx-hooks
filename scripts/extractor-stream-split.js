#!/usr/bin/env node
// extractor-stream-split.js — check 4 of scripts/extractor-candidate-verify.sh: which corpus calls a candidate
// extractor changes in the stream a hook actually reads (2026-11-24).
//
//   node scripts/extractor-stream-split.js <base libdir> <cand libdir> <corpus.jsonl> <outdir> [jobs]
//
// For every call (no pre-scan: a change may show on a call holding no expansion character), both libraries'
// CLI streams are compared byte for byte:
//   --scoped  the git guard (and the goodnight scope guard): the CLI's exact bytes, `cliScoped(c)`;
//   --json    the scope guard and gh-issue-write: the CLI's whole `--json` object, `cliJson(c)`.
// A library from before those exports (any base older than 2026-11-24) is read through the CLI's inline form of
// that date: SCOPED_OPTIONS below through its own `encodeScoped(commands, overflow, budget, joins, cdpath)`, and the
// ten-field `--json` pick plus `opaque`, `joins`, `cdpath`. An older library ignores an option it does not know and
// an argument its `encodeScoped` does not take, so the fallback reads what that library's CLI wrote, except where a
// library knew an option its own CLI did not pass. A library exporting no `encodeScoped` (before 2026-10-10) throws.
// Writes <outdir>/scoped.jsonl and <outdir>/json.jsonl ({c, cwd}, corpus order) and prints one summary line.
// Any throw exits 1 (the battery reports the split as crashed). Required as a module, exports `streams(lib)`.
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const readline = require('readline');
const { Worker, isMainThread, parentPort, workerData } = require('worker_threads');

// The CLI's `--scoped` options and `--json` pick as of 2026-11-24, for a library that exports neither.
const FALLBACK_SCOPED_OPTIONS = Object.freeze({ fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true, pathHints: true, provenance: true, flowJoins: true });
const fallbackPick = ({ words, via, scope, alt, unresolvedAt, subst, unknown, unescaped, split, pasted }) => ({ words, via, scope, alt, unresolvedAt, subst, unknown, unescaped, split, pasted });

function streams(L) {
  const scopedOptions = L.SCOPED_OPTIONS || FALLBACK_SCOPED_OPTIONS;
  const scoped = typeof L.cliScoped === 'function' ? L.cliScoped : (c) => {
    const r = L.extractCommands(c, { ...scopedOptions });
    return L.encodeScoped(r.commands, r.overflow, r.budget, r.joins, r.cdpath);
  };
  const json = typeof L.cliJson === 'function' ? L.cliJson : (c) => {
    const { commands, opaque, joins, cdpath } = L.extractCommands(c);
    return JSON.stringify({ commands: commands.map(fallbackPick), opaque, joins, cdpath });
  };
  return { scopedOptions, scoped, json };
}
module.exports = { streams, FALLBACK_SCOPED_OPTIONS };

if (!isMainThread) {
  // One shard: every call whose 0-based line index i has i % jobs === shard.
  const { base, cand, corpus, shard, jobs } = workerData;
  const A = streams(require(path.resolve(base, 'shell-commands.js')));
  const B = streams(require(path.resolve(cand, 'shell-commands.js')));
  const sc = [], js = [];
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
  }).on('close', () => parentPort.postMessage({ n, sc, js }));
} else if (require.main === module) {
  const [base, cand, corpus, out, j] = process.argv.slice(2);
  if (!base || !cand || !corpus || !out) {
    process.stderr.write('usage: extractor-stream-split.js <base libdir> <cand libdir> <corpus.jsonl> <outdir> [jobs]\n');
    process.exit(2);
  }
  const jobs = Math.max(1, Number(j) || Math.min(16, Math.max(1, os.cpus().length - 2)));
  let n = 0, left = jobs, failed = false;
  const sc = [], js = [];
  for (let shard = 0; shard < jobs; shard++) {
    const w = new Worker(__filename, { workerData: { base, cand, corpus, shard, jobs } });
    w.on('message', (m) => { n += m.n; sc.push(...m.sc); js.push(...m.js); });
    w.on('error', (e) => { failed = true; process.stderr.write(`extractor-stream-split: shard ${shard}: ${e && e.stack}\n`); });
    w.on('exit', () => {
      if (--left) return;
      if (failed) process.exit(1);
      const write = (f, rows) => { rows.sort((a, b) => a[0] - b[0]); fs.writeFileSync(path.join(out, f), rows.map((r) => r[1]).join('\n') + (rows.length ? '\n' : '')); };
      write('scoped.jsonl', sc);
      write('json.jsonl', js);
      console.log(`   corpus ${n} calls, all compared (the CLI's streams); --scoped differs on ${sc.length}, --json on ${js.length}`);
    });
  }
}
