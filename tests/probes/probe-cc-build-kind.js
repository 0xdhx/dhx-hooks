#!/usr/bin/env node
// Probe: scripts/lib/cc-build-kind.js classifies a Claude Code executable from Bun's embedded
// module table, positively in both directions, and never returns `aot` for anything else.
//
// Backs: docs/decisions.md 2026-12-10 row "binary-reading probes skip only on a positive
// ahead-of-time verdict" (operator picks F1 "Skip when compiled", F2 "1 split").
//
// Invariant: `aot` only when the table parses AND carries ≥1 JavaScript-loader module AND every
// such module has zero source bytes. A JavaScript build, a file with no table, a table with no
// JavaScript module, a truncated table and a corrupt name length are never `aot` — callers skip
// only on `aot`, so a wrong `aot` is the silent failure (a broken anchor turned into a quiet
// SKIP). Every case is a synthetic executable built here; no installed build is read.
//
// Run: node tests/probes/probe-cc-build-kind.js
//
// SAFE_FOR_LIVE: yes   (writes synthetic files under mkdtemp only; reads no installed build)
// HERMETIC_TIER: yes   (~0.1 s, one node process)
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const lib = require(path.join(__dirname, '..', '..', 'scripts', 'lib', 'cc-build-kind.js'));

let pass = 0, fail = 0;
const ok = (c, label) => { if (c) { pass++; console.log(`OK   ${label}`); } else { fail++; console.log(`FAIL ${label}`); } };

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-cc-build-kind-'));
process.on('exit', () => fs.rmSync(dir, { recursive: true, force: true }));

// Build a synthetic executable: <prefix junk><blob: names, sources, module table><offsets><trailer>.
// mods: [{name, loader, src}] — src is a byte count of source text (0 = stripped).
function build(file, mods, { recordBytes = 52, junk = 4096, corruptNameLen = false, truncate = 0, trailer = true } = {}) {
  const parts = [];
  let cursor = 0;
  const push = (b) => { parts.push(b); const at = cursor; cursor += b.length; return at; };
  const recs = mods.map((m) => {
    const nameAt = push(Buffer.from(m.name + '\0'));
    const srcAt = push(Buffer.alloc(m.src, 0x61));
    return { nameAt, nameLen: m.name.length, srcAt, src: m.src, loader: m.loader };
  });
  const table = Buffer.alloc(recs.length * recordBytes);
  recs.forEach((r, i) => {
    const b = i * recordBytes;
    table.writeUInt32LE(r.nameAt, b);
    table.writeUInt32LE(corruptNameLen ? 999999 : r.nameLen, b + 4);
    table.writeUInt32LE(r.srcAt, b + 8);
    table.writeUInt32LE(r.src, b + 12);
    table.writeUInt8(r.loader, b + recordBytes - 3);
  });
  const modulesOffset = push(table);
  const blob = Buffer.concat(parts);
  const offs = Buffer.alloc(32);
  offs.writeBigUInt64LE(BigInt(blob.length), 0);
  offs.writeUInt32LE(modulesOffset, 8);
  offs.writeUInt32LE(table.length, 12);
  offs.writeUInt32LE(0, 16);
  offs.writeUInt32LE(0x417f, 28);
  let out = Buffer.concat([Buffer.alloc(junk, 0x90), blob, offs, trailer ? lib.TRAILER : Buffer.alloc(0)]);
  if (truncate) out = out.subarray(0, out.length - truncate);
  fs.writeFileSync(file, out);
  return file;
}
const f = (n) => path.join(dir, n);
const kind = (p) => lib.classify(p).kind;

const jsMods = [{ name: '/$bunfs/root/cli.js', loader: 1, src: 2048 }, { name: '/$bunfs/root/a.node', loader: 7, src: 64 }];
const aotMods = [{ name: '/$bunfs/root/cli.js', loader: 1, src: 0 }, { name: '/$bunfs/root/b.js', loader: 1, src: 0 }, { name: '/$bunfs/root/a.node', loader: 7, src: 64 }];

ok(kind(build(f('js'), jsMods)) === 'js-bundle', 'JavaScript modules with source → js-bundle');
ok(kind(build(f('aot'), aotMods)) === 'aot', 'JavaScript modules, all zero source bytes → aot');
const mixed = [{ name: '/$bunfs/root/cli.js', loader: 1, src: 0 }, { name: '/$bunfs/root/b.js', loader: 1, src: 10 }];
ok(kind(build(f('mixed'), mixed)) === 'js-bundle', 'one JavaScript module with source among empty ones → js-bundle, never aot');
ok(kind(build(f('nojs'), [{ name: '/$bunfs/root/a.node', loader: 7, src: 0 }])) === 'unknown', 'table with no JavaScript-loader module → unknown, never aot');
ok(kind(build(f('notrailer'), aotMods, { trailer: false })) === 'unknown', 'no Bun trailer → unknown');
ok(kind(build(f('trunc'), aotMods, { truncate: 40 })) === 'unknown', 'truncated offsets/trailer → unknown');
ok(kind(build(f('badname'), aotMods, { corruptNameLen: true })) === 'unknown', 'corrupt module name length → unknown, never aot');
ok(kind(build(f('legacy'), aotMods, { recordBytes: 36 })) === 'aot', 'legacy 36-byte records parse (aot)');
fs.writeFileSync(f('plain'), Buffer.alloc(1 << 16, 0x7f));
ok(kind(f('plain')) === 'unknown', 'a file with no module table at all → unknown');
// A later trailer that fails to parse must not hide an earlier good table (Bun's loader reads the last valid one).
const good = fs.readFileSync(build(f('tmp-aot'), aotMods));
fs.writeFileSync(f('twotrailers'), Buffer.concat([good, Buffer.alloc(32, 0xff), lib.TRAILER]));
ok(kind(f('twotrailers')) === 'aot', 'an unparseable later trailer falls back to the earlier valid table');

// The CLI's contract: one line per path, exit 2 on an unreadable path.
const { spawnSync } = require('child_process');
const cli = path.join(__dirname, '..', '..', 'scripts', 'lib', 'cc-build-kind.js');
const r = spawnSync(process.execPath, [cli, f('aot'), f('js')], { encoding: 'utf8' });
ok(r.status === 0 && /^aot\t/.test(r.stdout.split('\n')[0]) && /^js-bundle\t/.test(r.stdout.split('\n')[1]), 'CLI prints <kind>\\t<path> per file, exit 0');
const r2 = spawnSync(process.execPath, [cli, f('does-not-exist')], { encoding: 'utf8' });
ok(r2.status === 2 && r2.stdout === '', 'CLI exits 2 and prints no verdict for an unreadable path');

console.log('---');
console.log(`${pass} passed, ${fail} failed`);
process.exitCode = fail === 0 ? 0 : 1;
