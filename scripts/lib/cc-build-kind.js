#!/usr/bin/env node
// cc-build-kind.js — is a Claude Code executable a JavaScript bundle or compiled ahead of time?
//
// WHY. Every binary-reading verifier and probe in this repo anchors on JavaScript source text
// lifted out of the Claude Code executable. From 2.1.339 Claude Code ships compiled ahead of
// time: the executable still embeds Bun's module table, but its JavaScript modules carry no
// source bytes, so every such anchor finds nothing. A reader that finds nothing must be able to
// tell "this build has no JavaScript to read" from "my anchor moved" — the first is a named
// SKIP, the second a red. This file answers that question POSITIVELY in both directions; it
// never infers a kind from an anchor's absence.
//
// HOW. Bun's standalone executables end their embedded module graph with the trailer
// "\n---- Bun! ----\n", preceded by a 32-byte offsets struct:
//   u64 byteCount · u32 modulesOffset · u32 modulesLength · u32 entryPointId ·
//   u32 compileExecArgvOffset · u32 compileExecArgvLength · u32 flags
// The blob starts byteCount bytes before the struct. The module table holds one fixed-size
// record per module (52 bytes; 36 on older Bun): u32 name offset, u32 name length, then
// {offset,length} pairs for contents, sourcemap, bytecode, …; the loader byte sits 3 bytes
// from the record's end (1 = JavaScript). Verdicts:
//   js-bundle  at least one JavaScript-loader module, total source bytes > 0
//   aot        at least one JavaScript-loader module, total source bytes == 0
//   unknown    no parseable table, or no JavaScript-loader module at all
// Callers treat ONLY `aot` as a reason to skip; `unknown` must fall through to whatever the
// caller did before this file existed, so an unparseable future format can never turn a
// broken anchor into a quiet skip.
//
// The record layout and the aot rule ("JavaScript modules present, all empty") follow the
// third-party clodex tool (MIT, src/bun-module-table.ts and src/bun-aot.ts, read 2026-12-10);
// this is an independent implementation. Measured 2026-12-10: 2.1.334/2.1.336/2.1.337 →
// js-bundle (3893–4233 JS modules, 72–76 MB source); 2.1.341 → aot (5 JS modules, 0 bytes,
// flags 0x417f); /bin/ls → unknown. ~0.2 s per executable (reads the last 16 MiB and the table).
//
// Use:  node scripts/lib/cc-build-kind.js <executable>…  → one line per file:
//         <kind>\t<path>\tmodules=<n> js=<n> js_bytes=<n> flags=<hex>
//       exit 0 always when every path was readable; exit 2 on an unreadable path.
//       require('./cc-build-kind.js').classify(path) → {kind, modules, js, jsBytes, flags}
'use strict';
const fs = require('fs');

const TRAILER = Buffer.from('\n---- Bun! ----\n');
const OFFSETS_BYTES = 32;
const TAIL_SCAN = 16 * 1024 * 1024;
const RECORD_CURRENT = 52;
const RECORD_LEGACY = 36;
const CONTENTS_AT = 8;
const LOADER_FROM_END = 3;
const LOADER_JS = 1;
const MAX_NAME = 4096;

function readAt(fd, length, position) {
  if (length <= 0 || position < 0) return null;
  const b = Buffer.alloc(length);
  return fs.readSync(fd, b, 0, length, position) === length ? b : null;
}

function parseAt(fd, offsetsAt) {
  const o = readAt(fd, OFFSETS_BYTES, offsetsAt);
  if (!o) return null;
  const byteCount = o.readBigUInt64LE(0);
  const modulesOffset = o.readUInt32LE(8);
  const modulesLength = o.readUInt32LE(12);
  const flags = o.readUInt32LE(28);
  if (byteCount <= 0n || byteCount > BigInt(offsetsAt)) return null;
  if (modulesLength <= 0 || BigInt(modulesOffset) + BigInt(modulesLength) > byteCount) return null;
  const blobAt = offsetsAt - Number(byteCount);
  const rec = modulesLength % RECORD_LEGACY === 0 && modulesLength % RECORD_CURRENT !== 0
    ? RECORD_LEGACY : RECORD_CURRENT;
  const n = Math.floor(modulesLength / rec);
  if (n <= 0) return null;
  const table = readAt(fd, n * rec, blobAt + modulesOffset);
  if (!table) return null;
  let js = 0, jsBytes = 0;
  for (let i = 0; i < n; i++) {
    const nameLen = table.readUInt32LE(i * rec + 4);
    if (nameLen <= 0 || nameLen > MAX_NAME) return null;
    if (table.readUInt8(i * rec + rec - LOADER_FROM_END) !== LOADER_JS) continue;
    js++;
    jsBytes += table.readUInt32LE(i * rec + CONTENTS_AT + 4);
  }
  return { modules: n, js, jsBytes, flags };
}

function classify(path) {
  const fd = fs.openSync(path, 'r');
  try {
    const size = fs.fstatSync(fd).size;
    const tailLen = Math.min(size, TAIL_SCAN);
    const tail = readAt(fd, tailLen, size - tailLen);
    if (tail) {
      // Last trailer first (the outermost blob is the one Bun's loader reads); fall back to
      // earlier trailers only when a later one does not parse.
      for (let from = tail.length - 1; from >= 0;) {
        const i = tail.lastIndexOf(TRAILER, from);
        if (i < 0) break;
        from = i - 1;
        const t = parseAt(fd, size - tailLen + i - OFFSETS_BYTES);
        if (!t) continue;
        const kind = t.js === 0 ? 'unknown' : (t.jsBytes === 0 ? 'aot' : 'js-bundle');
        return { kind, modules: t.modules, js: t.js, jsBytes: t.jsBytes, flags: t.flags };
      }
    }
    return { kind: 'unknown', modules: 0, js: 0, jsBytes: 0, flags: 0 };
  } finally {
    fs.closeSync(fd);
  }
}

module.exports = { classify, TRAILER, RECORD_CURRENT, LOADER_FROM_END, CONTENTS_AT };

if (require.main === module) {
  const paths = process.argv.slice(2);
  if (paths.length === 0) {
    process.stderr.write('usage: cc-build-kind.js <executable>…\n');
    process.exit(2);
  }
  let rc = 0;
  for (const p of paths) {
    let r;
    try { r = classify(p); } catch (e) {
      process.stderr.write(`cc-build-kind: cannot read ${p}: ${e.code || e.message}\n`);
      rc = 2; continue;
    }
    process.stdout.write(`${r.kind}\t${p}\tmodules=${r.modules} js=${r.js} js_bytes=${r.jsBytes} flags=0x${r.flags.toString(16)}\n`);
  }
  process.exit(rc);
}
