#!/usr/bin/env node
// synth-cc-exe.js — write a synthetic Claude Code executable that scripts/lib/cc-build-kind.js
// classifies as `aot` or `js-bundle`, for hermetic probe cells of the binary-reading monitors.
//
// Layout (the one cc-build-kind.js reads, documented in its header): junk bytes, then a blob of
// module names + module sources + a 52-byte-per-record module table, then the 32-byte offsets
// struct and Bun's trailer "\n---- Bun! ----\n". One JavaScript-loader module per call.
//   aot        the module's source is empty (0 bytes): every JavaScript anchor finds nothing
//   js-bundle  the module's source is the bytes of --source <file> (default: 64 bytes of `a`)
// --prefix <file> puts that file's bytes in front of the blob instead of junk, so a monitor's own
// synthetic JavaScript fixture can be wrapped: with `aot`, its anchors are still in the file but
// the table says the build is compiled — the case that must SKIP, never extract.
//
// Use: node tests/probes/lib/synth-cc-exe.js <out> aot|js-bundle [--prefix <file>] [--source <file>]
// Exit 0 on success, 2 on usage or an unreadable input. Writes only <out>.
'use strict';
const fs = require('fs');
const path = require('path');
const { TRAILER } = require(path.join(__dirname, '..', '..', '..', 'scripts', 'lib', 'cc-build-kind.js'));

const RECORD = 52;
const LOADER_JS = 1;

function synth(out, kind, { prefix = null, source = null } = {}) {
  if (kind !== 'aot' && kind !== 'js-bundle') throw new Error(`kind must be aot or js-bundle, got ${kind}`);
  const name = Buffer.from('/$bunfs/root/claude\0');
  const src = kind === 'aot' ? Buffer.alloc(0) : (source || Buffer.alloc(64, 0x61));
  const parts = [name, src];
  const nameAt = 0, srcAt = name.length;
  const table = Buffer.alloc(RECORD);
  table.writeUInt32LE(nameAt, 0);
  table.writeUInt32LE(name.length - 1, 4);
  table.writeUInt32LE(srcAt, 8);
  table.writeUInt32LE(src.length, 12);
  table.writeUInt8(LOADER_JS, RECORD - 3);
  const modulesOffset = name.length + src.length;
  parts.push(table);
  const blob = Buffer.concat(parts);
  const offs = Buffer.alloc(32);
  offs.writeBigUInt64LE(BigInt(blob.length), 0);
  offs.writeUInt32LE(modulesOffset, 8);
  offs.writeUInt32LE(table.length, 12);
  offs.writeUInt32LE(kind === 'aot' ? 0x417f : 0x3bef, 28);
  fs.writeFileSync(out, Buffer.concat([prefix || Buffer.alloc(4096, 0x90), blob, offs, TRAILER]));
}

module.exports = { synth };

if (require.main === module) {
  const a = process.argv.slice(2);
  const opt = (flag) => { const i = a.indexOf(flag); return i < 0 ? null : a.splice(i, 2)[1]; };
  try {
    const prefix = opt('--prefix'), source = opt('--source');
    if (a.length !== 2) throw new Error('usage: synth-cc-exe.js <out> aot|js-bundle [--prefix <file>] [--source <file>]');
    synth(a[0], a[1], { prefix: prefix && fs.readFileSync(prefix), source: source && fs.readFileSync(source) });
  } catch (e) {
    process.stderr.write(`synth-cc-exe: ${e.message}\n`);
    process.exit(2);
  }
}
