'use strict';
// cb-bypass-callers.js — check 6 of scripts/verify-cc-circuit-breakers.sh, second half: every
// function declaration that references the bypass helper, so the helper's WRAPPER is in the
// snapshot as well as the helper.
//
// WHY (2026-10-30, CC 2.1.316). 2.1.312's helper `BJe(e,n,r,s)` held the whole bypass predicate,
// the by-name exclusion `&&!efe(e.name)` included, and the permission reducer called it. 2.1.316
// split it: the inner `x_r(e,n,r,s)` keeps the predicate WITHOUT the name test (the anchor
// `.excludedFromModeBypassAllow?.()!==!0` lands there), and a wrapper
// `JJe(e,n,r,s){return x_r(e,s,r.isBypassPermissionsModeAvailable,n.forRemoteExecution)&&!ome(e.name)}`
// adds it back; the reducer calls the wrapper, and a new file-reference upload check calls `x_r`
// directly. Reading the anchor's declaration alone, the name test simply vanished. Reading every
// declaration that references the helper, it moved: the wrapper prints with it, and a new direct
// caller — one that skips whatever the wrapper adds — is a drift of its own.
//
// WHAT IT PRINTS, one line per distinct declaration, in file order (copies collapse by equality):
//   caller reducer        the referencing declaration is the permission reducer (it calls
//                         `.checkPermissions`): the <= 2.1.312 shape, where the reducer called the
//                         helper directly. Never printed whole — check 2 reads the reducer.
//   caller <unit>         any other referencing declaration, whole, identifiers numbered
//                         (js-expr-bound.js declUnit, the same numbering as the helper's own line).
//   caller none           nothing references a helper (the reducer no longer reaches it, or a
//                         distinct second helper beside the real one): a line, so a drift.
//   fail <reason>         and the check is EMPTY.
//
// BINDING. The helper is the function declaration holding each anchor hit; its name must be declared
// exactly once in its module, and every hit must name the same helper. A reference to that name binds
// to the helper when it sits in the helper's own module, or in a module that imports the name
// unaliased while the helper's module exports it unaliased and no other module exports that name.
// Any other module cannot reach the helper — a module sees another module's binding only through an
// import, so one that does not import the name (it declares its own, `var N=` in 2.1.310's case, or
// imports another binding under it, `y as N`) is not read. Every other case fails, never a guess:
// the helper exported under an alias, the name imported under an alias (`N as y`), a second module
// exporting the name, a member read `ns.N` through a namespace import, a reference outside any
// function declaration.
// Only source modules are read — a NUL-delimited segment that opens with `// @bun`, a helper's own
// module, or the segment at byte 0 (synthetic probe fixtures). Measured on 2.1.310/2.1.312/2.1.316:
// the other segments holding the bare name are the bytecode name tables (3 and 47-151 bytes), and
// the headerless JS segments are Bun runtime internals and bundled scripts, which import nothing
// from `/$bunfs/root/` chunks.
// NOT MODELLED: a local binding that shadows the name inside a module that binds it to the helper
// (minifiers do not reuse an imported name locally; a shadow would print an extra caller, a drift,
// never hide one).
//
// Since 2026-11-25 check 6 runs this file's `collect` from cb-guards.js bypass, which prints the same
// lines with each followed call linked and the callees after them; this CLI prints the unlinked lines.
//
// Usage: node cb-bypass-callers.js <file> <anchor-length> <anchor-offset>...
//        node cb-bypass-callers.js --deps     every file it loads, one absolute path per line

const fs = require('fs');
const crypto = require('crypto');
const { lex, declUnit, readRegion, T_IDENT, T_KW, T_PROP, T_PUNCT } = require('./js-expr-bound.js');

const BLOCK = 64 * 1024 * 1024;
// A CALLER is any declaration that consults the helper, not a helper itself, so it is not held to the
// helper's 500 tokens (js-expr-bound.js MAX_UNIT). 2.1.325's read-permission check calls the inner helper
// directly (`if(H&&!(…&&<helper>(e,<mode>(e,r),r.isBypassPermissionsModeAvailable,!1)&&<read ask rule>))
// return H`) and spans 853 tokens. 2.1.334's Claude in Chrome tool wrapper (the `checkPermissions` factory
// that waives the Chrome classifier floor under bypass) spans 2041, one whole declaration that grew from
// 1986 on 2.1.333, so the bound went 2000 -> 4000 (2026-12-02). Past MAX_CALLER the caller is still
// EMPTY, never skipped.
const MAX_CALLER = 4000;
const CALLER_LIMIT = { max: MAX_CALLER, what: 'the caller\'s', role: 'a bypass helper caller' };

function tokenAt(T, off) {          // index of the token starting exactly at off, or -1
  for (let lo = 0, hi = T.n - 1; lo <= hi;) {
    const mid = (lo + hi) >> 1;
    if (T.ts[mid] < off) lo = mid + 1; else if (T.ts[mid] > off) hi = mid - 1; else return mid;
  }
  return -1;
}

// The `function` keyword of the declaration holding token a (through arrows, methods and function
// expressions), or -1. The same climb as js-expr-bound.js declUnit.
function enclosingDecl(T, a) {
  let f = T.par[a];
  while (f >= 0 && !(T.own[f] >= 0 && T.val(f) === '{' && T.val(T.own[f]) === 'function' && !T.fx[T.own[f]])) f = T.par[f];
  return f < 0 ? -1 : T.own[f];
}

// import / export statement facts for one module, keyed to `name`.
function bindingFacts(T, name) {
  const f = { declares: 0, importsPlain: false, importsAliasedFrom: false, importsAliasedTo: false,
    exportsPlain: false, exportsAliased: false, specifierTok: new Set(), namespaces: new Set() };
  for (let i = 0; i + 1 < T.n; i++) {
    if (T.tt[i] === T_KW && T.val(i) === 'function' && !T.fx[i] && T.tt[i + 1] === T_IDENT && T.val(i + 1) === name) {
      f.declares++;
      if (i > 0 && T.tt[i - 1] === T_KW && T.val(i - 1) === 'export') f.exportsPlain = true;
    }
    if (T.tt[i] !== T_KW || (T.val(i) !== 'import' && T.val(i) !== 'export')) continue;
    const isImport = T.val(i) === 'import';
    let j = i + 1;
    // import*as ns from"…"
    if (isImport && T.val(j) === '*' && T.val(j + 1) === 'as' && T.tt[j + 2] === T_IDENT) { f.namespaces.add(T.val(j + 2)); continue; }
    // import X,{…} / import X,*as ns
    if (isImport && T.tt[j] === T_IDENT && T.val(j + 1) === ',') {
      j += 2;
      if (T.val(j) === '*' && T.val(j + 1) === 'as' && T.tt[j + 2] === T_IDENT) { f.namespaces.add(T.val(j + 2)); continue; }
    }
    if (T.val(j) !== '{' || T.mat[j] < 0) continue;
    const end = T.mat[j];
    for (let k = j + 1; k < end; k++) {
      if (T.par[k] !== j || (T.tt[k] !== T_IDENT && T.tt[k] !== T_KW)) continue;
      const first = k === j + 1 || T.val(k - 1) === ',';
      if (!first) continue;
      const aliased = T.val(k + 1) === 'as';
      const local = aliased ? T.val(k + 2) : T.val(k);
      const remote = T.val(k);
      if (remote === name) f.specifierTok.add(k);
      if (aliased && local === name) f.specifierTok.add(k + 2);
      if (isImport) {
        if (remote === name && !aliased) f.importsPlain = true;
        else if (remote === name && aliased) f.importsAliasedFrom = true;
        else if (aliased && local === name) f.importsAliasedTo = true;
      } else {
        // export{local as exported}: `remote` is the local binding here, `local` the exported name.
        if (remote === name && !aliased) f.exportsPlain = true;
        else if (remote === name && aliased) f.exportsAliased = true;
        else if (aliased && local === name) f.exportsAliased = true;   // another binding exported AS the name
      }
    }
  }
  return f;
}

// collect(fd, size, moduleAt, anchorLen, offs): the helpers and every reference to them, without
// printing — the CLI below prints it, and cb-guards.js `bypass` (check 6 since 2026-11-25) follows the
// calls around each reference. `moduleAt(off, len)` returns { start, src, T, sha } or { fail } (this
// file's own cache, or cb-guards.js moduleCache). Returns { fail } or
//   { helpers: Map(name -> Map(module start -> `function` token)),
//     refs: [{ kind: 'reducer' } | { kind: 'none' } | { kind: 'caller', m, t, kw, start, end, unit }] }
// in print order, one entry per distinct printed line (copies collapse by line equality, as before).
function collect(fd, size, moduleAt, anchorLen, offs) {
  class Fail { constructor(msg) { this.msg = msg; } }
  const say = (msg) => { throw new Fail(msg); };
  try {
    return collectInner();
  } catch (e) {
    if (e instanceof Fail) return { fail: e.msg };
    throw e;
  }

  function collectInner() {
    // 1. The helpers: the declaration holding each anchor hit, grouped by declared name.
    const helpers = new Map();    // name -> Map(module start -> the helper's `function` token)
    for (const s of offs) {
      const off = Number(s);
      if (!Number.isInteger(off) || off < 0 || off + anchorLen > size) say(`bad offset ${s}`);
      const m = moduleAt(off, anchorLen);
      if (m.fail) say(`anchor at ${off}: ${m.fail}`);
      const a = tokenAt(m.T, off - m.start);
      if (a < 0) say(`anchor at ${off} is not at a token start`);
      const kw = enclosingDecl(m.T, a);
      if (kw < 0 || m.T.tt[kw + 1] !== T_IDENT) say(`anchor at ${off} sits in no named function declaration`);
      const nm = m.T.val(kw + 1);
      if (!helpers.has(nm)) helpers.set(nm, new Map());
      helpers.get(nm).set(m.start, kw);
    }
    const refs = [], seen = new Set();
    const emit = (line, ref) => { if (!seen.has(line)) { seen.add(line); refs.push(ref); } };
    for (const [name, helperKw] of helpers) {
      const before = refs.length;
      callersOf(name, helperKw, emit);
      if (refs.length === before) emit('caller none', { kind: 'none' });   // nothing reaches this helper: a line, so a drift
    }
    return { helpers, refs };
  }

  function callersOf(name, helperKw, emit) {
    const facts = new Map();    // module start -> bindingFacts for this name
    const factsOf = (m) => { if (!facts.has(m.start)) facts.set(m.start, bindingFacts(m.T, name)); return facts.get(m.start); };
    for (const start of helperKw.keys()) {
      const f = factsOf(modAtStart(start));
      if (f.declares !== 1) say(`the helper's module declares ${name} ${f.declares} times`);
      if (f.exportsAliased) say(`the helper's module exports ${name} under an alias`);
    }
    const helperSha = new Set([...helperKw.keys()].map((s) => modAtStart(s).sha));
    const helperExported = [...helperKw.keys()].every((s) => factsOf(modAtStart(s)).exportsPlain);

    // 2. Every occurrence of the name in the file, at identifier boundaries.
    const pat = Buffer.from(name, 'latin1');
    const isId = (c) => (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c === 95 || c === 36 || c >= 128;
    const hits = [];
    const buf = Buffer.alloc(BLOCK + pat.length + 2);
    for (let base = 0; base < size; base += BLOCK) {
      const lo = Math.max(0, base - 1);
      const n = fs.readSync(fd, buf, 0, Math.min(buf.length, size - lo), lo);
      for (let k = buf.indexOf(pat, 0); k >= 0 && k < n; k = buf.indexOf(pat, k + 1)) {
        const abs = lo + k;
        if (abs < base || abs >= base + BLOCK || k + pat.length > n) continue;
        if (abs > 0 && isId(buf[k - 1])) continue;
        if (k + pat.length < n && isId(buf[k + pat.length])) continue;
        hits.push(abs);
      }
    }

    // 3. Classify each module the name occurs in, then each code reference in the bound ones.
    const byModule = new Map();
    for (const h of hits) {
      const r = readRegion(fd, size, h, pat.length);
      if (!r) say(`reference at ${h}: no module start (NUL) within reach`);
      if (!byModule.has(r.start)) byModule.set(r.start, []);
      byModule.get(r.start).push(h);
    }
    const exporters = new Set();
    const plan = [];
    for (const [start, list] of byModule) {
      const head = Buffer.alloc(7); fs.readSync(fd, head, 0, 7, start);
      if (start !== 0 && !helperKw.has(start) && head.toString('latin1') !== '// @bun') continue;   // not a source module
      const m = moduleAt(list[0], pat.length);
      if (m.fail) say(`module at ${start} holding ${name}: ${m.fail}`);
      const f = factsOf(m);
      if (f.exportsPlain || f.exportsAliased) exporters.add(m.sha);
      plan.push([m, list]);
    }
    for (const s of helperSha) exporters.delete(s);
    for (const [m, list] of plan) {
      const T = m.T, f = factsOf(m), own = helperKw.has(m.start);
      let bound;
      if (own) bound = true;
      else if (f.declares > 0 || f.importsAliasedTo) bound = false;             // a binding of its own
      else if (f.importsAliasedFrom) say(`a module at ${m.start} imports ${name} under an alias`);
      else if (f.importsPlain) {
        if (!helperExported) bound = false;                                     // it imports someone else's
        else if (exporters.size > 0) say(`${name} is exported by another module too (at ${m.start} imported, binding ambiguous)`);
        else bound = true;
      } else bound = false;     // neither imports nor is the helper's: ES module scope keeps the helper out
      for (const h of list) {
        const t = tokenAt(T, h - m.start);
        if (t < 0) continue;                                                    // inside a string, comment, regex or template
        if (T.tt[t] === T_PROP) {
          if (t >= 2 && T.tt[t - 2] === T_IDENT && f.namespaces.has(T.val(t - 2)))
            say(`${name} is read through the namespace import ${T.val(t - 2)} in the module at ${m.start}`);
          continue;                                                             // a property name, not a binding
        }
        if (T.tt[t] !== T_IDENT || T.val(t) !== name) continue;
        if (f.specifierTok.has(t)) continue;                                    // the import / export statement itself
        if (own && t === helperKw.get(m.start) + 1) continue;                   // the helper's own name
        if (!bound) continue;
        const kw = enclosingDecl(T, t);
        if (kw < 0) say(`a reference to ${name} at ${h} sits in no function declaration`);
        if (own && kw === helperKw.get(m.start)) continue;                      // the helper calling itself
        const u = declUnit(T, m.src, t, CALLER_LIMIT);
        if (u.fail !== undefined) {
          if (/\.checkPermissions/.test(u.fail)) { emit('caller reducer', { kind: 'reducer' }); continue; }
          say(`the declaration referencing ${name} at ${h}: ${u.fail}`);
        }
        const start = kw > 0 && T.tt[kw - 1] === T_IDENT && T.val(kw - 1) === 'async' ? kw - 1 : kw;
        emit(`caller ${u.unit}`, { kind: 'caller', m, t, kw, start, end: u.end, unit: u.unit });
      }
    }
  }

  // The module that starts at `start` (a helper's), from the cache moduleAt fills.
  function modAtStart(start) {
    const m = moduleAt(start, 1);
    if (m.fail || m.start !== start) say(`the helper's module at ${start} could not be re-read`);
    return m;
  }
}

function main() {
  if (process.argv[2] === '--deps') {
    process.stdout.write(Object.keys(require.cache).filter((f) => f.startsWith('/')).sort().join('\n') + '\n');
    process.exit(0);
  }
  const [file, alen, ...offs] = process.argv.slice(2);
  const anchorLen = Number(alen);
  if (!file || !Number.isInteger(anchorLen) || anchorLen < 1 || !offs.length) {
    process.stderr.write('usage: cb-bypass-callers.js <file> <anchor-length> <anchor-offset>...\n'); process.exit(2);
  }
  let fd, size;
  try { fd = fs.openSync(file, 'r'); size = fs.fstatSync(fd).size; } catch (e) {
    process.stderr.write(`cb-bypass-callers: ${e.message}\n`); process.exit(2);
  }
  const mods = new Map();   // module start -> { start, src, T, sha } | { fail }
  const moduleAt = (off, len) => {
    const r = readRegion(fd, size, off, len);
    if (!r) return { fail: 'no module start (NUL) within reach' };
    let m = mods.get(r.start);
    if (m) return m;
    if (!r.complete) m = { fail: 'the module does not end within the read region' };
    else {
      const T = lex(r.text);
      if (T.err) m = { fail: `lex: ${T.err}` };
      else if (T.open) m = { fail: `lex: ${T.open} bracket(s) still open at the module end` };
      else m = { start: r.start, src: r.text, T, sha: crypto.createHash('sha256').update(r.text).digest('hex') };
    }
    mods.set(r.start, m);
    return m;
  };
  const r = collect(fd, size, moduleAt, anchorLen, offs);
  const lines = r.fail !== undefined ? [`fail ${r.fail}`]
    : r.refs.map((x) => (x.kind === 'caller' ? `caller ${x.unit}` : `caller ${x.kind}`));
  process.stdout.write(lines.join('\n') + '\n');
}

// The binding helpers, for checks 8-10 (cb-guards.js gate / readdeny / helpers), and collect, for check 6's
// callee following (cb-guards.js bypass). Exported before main runs, so a lib this file loads may load it back.
module.exports = { tokenAt, enclosingDecl, bindingFacts, collect };
if (require.main === module) main();
