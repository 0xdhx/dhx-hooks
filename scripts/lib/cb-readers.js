'use strict';
// cb-readers.js — check 7 of scripts/verify-cc-circuit-breakers.sh: which functions read Claude
// Code's circuit-breaker flag table, and which of them the permission reducer uses.
//
// WHY (2026-10-27, CC 2.1.312). What a table flag MEANS is decided by the functions that read it,
// not by the table. 2.1.312 added a second reader (`bypassImmune && !waivableInBypass`) beside the
// old one (`bypassImmune`), and the reducer now picks between them with a ternary on minified names
// (`Oe?Gur:F2`). Check 1 saw the new flag and check 2 saw the new property names, but a later build
// that redefined a reader, or swapped which reader the reducer calls, would have changed neither:
// check 2 keeps only literals and property names, and a whole-declaration numbering (check 6)
// numbers each declaration on its own, so `a?A:B` and `a?B:A` read the same.
//
// WHAT IT PRINTS
//   readers read <h> <unit>  every function declaration holding a read of a table flag (`.<flag>`
//                            or `?.<flag>`), whole, identifiers numbered (js-expr-bound.js
//                            declUnit); <h> = the first 8 hex of the unit's sha256.
//   readers call <h> <unit>  every function declared in a reader's module that a reader calls
//                            (2.1.312: the helper joining an ask's primary category and its `also`
//                            list), so changing what a reader reads is a diff too.
//   readers selects <h>...   in the permission reducer — from the last `.checkPermissions` before
//                            `REDUCER_ANCHOR` (verify-cc-circuit-breakers.sh) to the `{behavior:"allow",
//                            updatedInput:` that follows it, in one function declaration — every
//                            identifier naming a reader, in source order, as its <h>. A swapped,
//                            dropped or added reader reference is a diff; a consistent minifier
//                            rename is not. `none` when the window references no reader.
// Copies of the bundle collapse by line equality.
//
// BINDING. A reducer identifier names a reader when the reducer's own module declares that reader,
// or imports the name unaliased (`import{…,F2,…}from"…"`) and exactly one reader body carries that
// name anywhere in the bundle. A reader name the reducer's module imports under an alias
// (`F2 as x`, wherever in the module), a reader name it neither declares nor imports, or a name two
// different reader bodies carry, fails — never a guess. NOT MODELLED: a local binding inside the
// reducer that shadows a reader's name (minifiers do not reuse a module's imported name locally).
//
// NEVER SKIP. Every flag read must bound to a declaration (no string, comment or regex hit, a
// declaration under the lexer's 500-token cap, not the reducer itself), and at least one reducer
// window must be found; any other outcome prints `fail <reason>` and the check is EMPTY.
//
// Usage: node cb-readers.js <file> F:<offset>:<length>... R:<offset>:<length>...
//        node cb-readers.js --deps     every file it loads, one absolute path per line
//   F: a flag-read hit (offset at `.` or `?.`); R: a reducer-anchor hit (REDUCER_ANCHOR in verify-cc-circuit-breakers.sh).

const fs = require('fs');
const crypto = require('crypto');
const { lex, declUnit, readRegion, T_IDENT, T_KW, T_PROP, T_PUNCT, T_STR } = require('./js-expr-bound.js');

const h8 = (s) => crypto.createHash('sha256').update(s).digest('hex').slice(0, 8);

function main() {
  if (process.argv[2] === '--deps') {   // every file this extractor loads, for the caller's cache key
    process.stdout.write(Object.keys(require.cache).filter((f) => f.startsWith('/')).sort().join('\n') + '\n');
    process.exit(0);
  }
  const [file, ...hits] = process.argv.slice(2);
  if (!file || !hits.length) { process.stderr.write('usage: cb-readers.js <file> F:<off>:<len>... R:<off>:<len>...\n'); process.exit(2); }
  let fd, size;
  try { fd = fs.openSync(file, 'r'); size = fs.fstatSync(fd).size; } catch (e) {
    process.stderr.write(`cb-readers: ${e.message}\n`); process.exit(2);
  }
  const out = [], fails = [];
  const mods = new Map();   // module start offset -> { src, T, decls: Map(name -> [kw...]) }
  const moduleAt = (off, len) => {
    const r = readRegion(fd, size, off, len);
    if (!r) return { fail: 'no module start (NUL) within reach' };
    if (!r.complete) return { fail: 'the module does not end within the read region' };
    let m = mods.get(r.start);
    if (!m) {
      const T = lex(r.text);
      if (T.err) return { fail: `lex: ${T.err}` };
      if (T.open) return { fail: `lex: ${T.open} bracket(s) still open at the module end` };
      const decls = new Map();
      for (let i = 0; i + 1 < T.n; i++) {
        if (T.tt[i] === T_KW && T.val(i) === 'function' && !T.fx[i] && T.tt[i + 1] === T_IDENT) {
          const nm = T.val(i + 1);
          if (!decls.has(nm)) decls.set(nm, []);
          decls.get(nm).push(i);
        }
      }
      m = { start: r.start, src: r.text, T, decls };
      mods.set(r.start, m);
    }
    return { m };
  };
  const tokenAt = (T, pos) => {
    for (let lo = 0, hi = T.n - 1; lo <= hi;) {
      const mid = (lo + hi) >> 1;
      if (T.ts[mid] < pos) lo = mid + 1; else if (T.ts[mid] > pos) hi = mid - 1; else return mid;
    }
    return -1;
  };

  // --- readers -------------------------------------------------------------------------------
  const readers = [];          // { mod, kw, end, name, unit, h }
  const seenReader = new Set();
  const byName = new Map();    // reader name -> Set of hashes
  for (const hit of hits.filter((x) => x.startsWith('F:'))) {
    const [, o, l] = hit.split(':'); const off = Number(o), len = Number(l);
    const r = moduleAt(off, len);
    if (r.fail) { fails.push(`flag read at ${off}: ${r.fail}`); continue; }
    const { m } = r, T = m.T;
    const a = tokenAt(T, off - m.start);
    if (a < 0) { fails.push(`flag read at ${off}: not at a token start (inside a string, comment, regex or template)`); continue; }
    if (!(T.tt[a] === T_PUNCT && (T.val(a) === '.' || T.val(a) === '?.')) || T.tt[a + 1] !== T_PROP) {
      fails.push(`flag read at ${off}: not a property read`); continue;
    }
    const u = declUnit(T, m.src, a + 1);
    if (u.fail) { fails.push(`flag read at ${off}: ${u.fail}`); continue; }
    const key = `${m.start}:${u.kw}`;
    if (seenReader.has(key)) continue;
    seenReader.add(key);
    const rd = { mod: m, kw: u.kw, end: u.end, name: u.name, unit: u.unit, h: h8(u.unit) };
    readers.push(rd);
    if (!byName.has(rd.name)) byName.set(rd.name, new Set());
    byName.get(rd.name).add(rd.h);
  }
  if (!fails.length && !readers.length) fails.push('no flag read found');
  for (const rd of readers) out.push(`readers read ${rd.h} ${rd.unit}`);

  // --- what the readers call -----------------------------------------------------------------
  for (const rd of readers) {
    const T = rd.mod.T;
    for (let i = rd.kw + 2; i < rd.end; i++) {
      if (T.tt[i] !== T_IDENT || T.val(i + 1) !== '(' ) continue;
      if (i > 0 && T.tt[i - 1] === T_PUNCT && (T.val(i - 1) === '.' || T.val(i - 1) === '?.')) continue;
      const nm = T.val(i), at = rd.mod.decls.get(nm);
      if (!at || nm === rd.name) continue;
      if (at.length !== 1) { fails.push(`reader ${rd.name} calls ${nm}, declared ${at.length} times in its module`); continue; }
      const kw = at[0], open = (() => { for (let k = kw + 2; k < T.n; k++) if (T.val(k) === '{' && T.own[k] === kw) return k; return -1; })();
      if (open < 0) { fails.push(`reader ${rd.name} calls ${nm}: no body found`); continue; }
      const u = declUnit(T, rd.mod.src, open + 1);
      if (u.fail) { fails.push(`reader ${rd.name} calls ${nm}: ${u.fail}`); continue; }
      out.push(`readers call ${h8(u.unit)} ${u.unit}`);
    }
  }

  // --- what the reducer selects --------------------------------------------------------------
  let windows = 0;
  for (const hit of hits.filter((x) => x.startsWith('R:'))) {
    const [, o, l] = hit.split(':'); const off = Number(o), len = Number(l);
    const r = moduleAt(off, len);
    if (r.fail) { fails.push(`reducer anchor at ${off}: ${r.fail}`); continue; }
    const { m } = r, T = m.T;
    const a = tokenAt(T, off - m.start);
    if (a < 0) continue;   // check 2 reads only the anchors it can bound; an unbounded one is its call
    let f = T.par[a];
    while (f >= 0 && !(T.own[f] >= 0 && T.val(f) === '{' && T.val(T.own[f]) === 'function' && !T.fx[T.own[f]])) f = T.par[f];
    if (f < 0) continue;
    const end = T.mat[f];
    let allow = -1;
    for (let i = a; i + 5 < end; i++) {
      if (T.val(i) === 'behavior' && T.val(i + 1) === ':' && T.tt[i + 2] === T_STR && T.val(i + 2) === '"allow"'
          && T.val(i + 3) === ',' && T.val(i + 4) === 'updatedInput' && T.val(i + 5) === ':') { allow = i; break; }
    }
    if (allow < 0) continue;   // the inner helper: no bypass-mode allow return (as check 2)
    let s = -1;
    for (let i = a; i > f; i--) if (T.tt[i] === T_PROP && T.val(i) === 'checkPermissions') { s = i; break; }
    if (s < 0) continue;
    windows++;
    // Unaliased imports of this module, and names imported under an alias.
    const imported = new Set(), aliased = new Set();
    for (let i = 0; i + 1 < T.n; i++) {
      if (!(T.tt[i] === T_KW && T.val(i) === 'import' && T.val(i + 1) === '{')) continue;
      const close = T.mat[i + 1];
      for (let k = i + 2; k < close; k++) {
        if (T.tt[k] !== T_IDENT && T.tt[k] !== T_KW) continue;
        if (T.val(k + 1) === 'as') { aliased.add(T.val(k)); k += 2; continue; }
        if (T.val(k - 1) === 'as') continue;
        imported.add(T.val(k));
      }
    }
    // A reader imported under an alias would be referenced by a name no reader carries, and so
    // drop out of the sequence unseen: refuse it wherever in this module it is imported.
    const hidden = [...aliased].filter((nm) => byName.has(nm));
    if (hidden.length) { fails.push(`reducer at ${off}: reader(s) ${hidden.join(', ')} imported under an alias`); continue; }
    const sel = [];
    for (let i = s; i <= allow; i++) {
      if (T.tt[i] !== T_IDENT) continue;
      const nm = T.val(i);
      if (!byName.has(nm)) continue;
      const local = readers.filter((rd) => rd.mod === m && rd.name === nm);
      if (local.length === 1) { sel.push(local[0].h); continue; }
      if (!imported.has(nm)) { fails.push(`reducer at ${off}: ${nm} names a reader but is neither declared nor imported here`); continue; }
      const hs = byName.get(nm);
      if (hs.size !== 1) { fails.push(`reducer at ${off}: ${hs.size} different readers are named ${nm}`); continue; }
      sel.push([...hs][0]);
    }
    out.push(`readers selects ${sel.length ? sel.join(' ') : 'none'}`);
  }
  if (!windows) fails.push('no permission-reducer window found');

  if (fails.length) { process.stdout.write(fails.map((x) => `fail ${x}`).join('\n') + '\n'); return; }
  const seen = new Set();
  process.stdout.write(out.filter((x) => (seen.has(x) ? false : seen.add(x))).join('\n') + '\n');
}

main();
