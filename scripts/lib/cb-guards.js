'use strict';
// cb-guards.js — checks 8 and 9 of scripts/verify-cc-circuit-breakers.sh: the bindings that decide
// whether the permission reducer's bypass-mode allow is reached at all (`gate`), and the function the
// file-read checks consult before their "does not read this file" deny (`readdeny`).
//
// WHY (2026-11-18, CC 2.1.327). Two decisions moved into bindings no check printed:
//  - GATE. 2.1.325's reducer allowed under bypass when `Ne=tkt(e,r,xe,Fe)` held; 2.1.327 made it
//    `Ge=ke&&nRt(e,o,xe,Ie)`, where `ke` is set only after the tool's own `checkPermissions` returns,
//    so a throwing check now asks ("This call has not run: its permission check failed with an
//    error…") where 2.1.325 allowed. Check 2 keeps literals and property names, check 6 the helper and
//    its callers, so `ke&&` printed nothing.
//  - READ JUDGE. 2.1.327's read-approval function returns `{behavior:"deny",message:`${H} Claude Code
//    does not read this file in this session.`…}` whenever `H=sJr(…)` is not undefined. `sJr` is an
//    empty stub today (`function sJr(e){return}`), so the deny never fires; a build that gives it a
//    body changes no other line.
//
// GATE MODE — node cb-guards.js gate <file> <anchor-length> <offset>...
//   The offsets are the REDUCER_ANCHOR hits (checks 2 and 7's anchor, verify-cc-circuit-breakers.sh). A hit is a
//   reducer window when its function declaration calls `.checkPermissions` before it and holds a
//   `return{behavior:"allow",updatedInput:` after it (the bypass-mode allow return, as check 2 bounds
//   it); other hits are the inner rule checker and are not read, as in checks 2 and 7. In a window:
//     gate if(<cond>)     the condition of the `if(` the allow return is the body of (directly, or as
//                         a statement of its block). Any other placement fails.
//     gate set <stmt>     every top-level statement of the reducer that WRITES a binding named in that
//                         condition (`Ge`), then every one that writes a binding named in what those
//                         writes assign (`ke`, `xe`, `Ie` in `Ge=ke&&nRt(e,o,xe,Ie)`), in source order.
//                         A write is `x=` / `x op=` / `x++` / `++x`, a destructuring target, or a
//                         `for(x of|in …)` head. The statement, not the assignment alone, so moving the
//                         setter out of the `try` after `checkPermissions` is a diff too.
//   All lines of one window share one numbering (scripts/lib/ident-numbering.js), so a consistent
//   rename of the gate, its guard and their setters reads the same; adding, dropping or changing the
//   guard, or changing where it is set, does not. Copies collapse by line equality.
//
// READDENY MODE — node cb-guards.js readdeny <file> <message-length> <offset>...
//   The offsets are the hits of the deny message `Claude Code does not read this file in this
//   session.` Hits outside source modules (a NUL-delimited segment that is not `// @bun…` or byte 0:
//   on 2.1.327 the bytecode string tables, one 53-byte segment per copy) are not read, as in
//   cb-bypass-callers.js. Every source hit must sit in a template literal right after a `${X}`
//   substitution of one identifier; the nearest write of X before it in its function declaration must
//   call exactly one plain function J; and J must resolve to one function declaration — in the
//   module, or through an unaliased import of the one module that declares and exports it unaliased.
//     readdeny site <X=…>       the write that feeds the message, numbered on its own line
//     readdeny judge <decl>     J's whole declaration, identifiers numbered
//   No source hit while the message is in the file fails. The caller prints `readdeny absent` when
//   the file holds no hit at all (2.1.325 and older).
//
// NEVER SKIP: anything not covered above prints `fail <reason>` and the check is EMPTY.
// NOT MODELLED: scope. A write to a same-named binding of a nested function prints an extra `gate set`
//   line (a drift, never a hidden one); a write through `Object.assign`, `eval` or a getter is not seen.
//   J's own callees are numbered, not followed (the check-6 residual,
//   .planning/backlog/2026-10-18-cc-circuit-breakers-bypass-helper-callees-numbered-not-followed.md).
//
//        node cb-guards.js --deps     every file it loads, one absolute path per line

const fs = require('fs');
const crypto = require('crypto');
const { lex, numberedText, readRegion, T_IDENT, T_KW, T_PROP, T_PUNCT, T_TMPL, K_STMT, K_BLOCK, K_CALL } = require('./js-expr-bound.js');
const { createNumbering } = require('./ident-numbering.js');
const { tokenAt, bindingFacts } = require('./cb-bypass-callers.js');

const ASSIGN = new Set('= += -= *= /= %= **= <<= >>= >>>= &= |= ^= &&= ||= ??='.split(' '));
const MAX_STMT = 2000;   // tokens: a `gate set` statement or a judge longer than this is re-derived, not printed
const BLOCK = 64 * 1024 * 1024;

function openFile(file) {
  try { const fd = fs.openSync(file, 'r'); return { fd, size: fs.fstatSync(fd).size }; } catch (e) {
    process.stderr.write(`cb-guards: ${e.message}\n`); process.exit(2);
  }
}

// Lexed modules by start offset. A bundle copy byte-identical to one already lexed reuses its tokens
// (positions are module-relative): 2.1.327 holds the reducer's 6 MB module three times, two identical.
function moduleCache(fd, size) {
  const mods = new Map(), bySha = new Map();
  return (off, len) => {
    const r = readRegion(fd, size, off, len);
    if (!r) return { fail: 'no module start (NUL) within reach' };
    let m = mods.get(r.start);
    if (m) return m;
    if (!r.complete) m = { fail: 'the module does not end within the read region' };
    else {
      const sha = crypto.createHash('sha256').update(r.text).digest('hex');
      const T = bySha.get(sha) || lex(r.text);
      bySha.set(sha, T);
      if (T.err) m = { fail: `lex: ${T.err}` };
      else if (T.open) m = { fail: `lex: ${T.open} bracket(s) still open at the module end` };
      else m = { start: r.start, src: r.text, T, sha };
    }
    mods.set(r.start, m);
    return m;
  };
}

const isSource = (fd, start) => {
  if (start === 0) return true;
  const h = Buffer.alloc(7); fs.readSync(fd, h, 0, 7, start);
  return h.toString('latin1') === '// @bun';
};

// The body brace of the function DECLARATION holding token a (through arrows and expressions), or -1.
function declBody(T, a) {
  let f = T.par[a];
  while (f >= 0 && !(T.own[f] >= 0 && T.val(f) === '{' && T.val(T.own[f]) === 'function' && !T.fx[T.own[f]])) f = T.par[f];
  return f;
}
const declStart = (T, kw) => (kw > 0 && T.tt[kw - 1] === T_IDENT && T.val(kw - 1) === 'async' ? kw - 1 : kw);

// Last token of the assigned expression that starts at token `first`, whose operator is token `op`:
// up to the next `,` or `;` at the operator's own bracket level, or that level's closer.
function rhsEnd(T, op, first) {
  const o = T.par[op], close = o >= 0 ? T.mat[o] : T.n;
  let j = first;
  for (; j < T.n && j !== close; j++) {
    if (T.par[j] !== o) continue;
    const v = T.val(j);
    if (T.tt[j] === T_PUNCT && (v === ',' || v === ';')) break;
  }
  return j - 1;
}

// Does identifier token i WRITE its binding? Returns { rhs: [first, last] | null } or null.
function writeAt(T, i) {
  const nx = i + 1 < T.n ? T.val(i + 1) : '', pv = i > 0 ? T.val(i - 1) : '';
  if (i + 1 < T.n && T.tt[i + 1] === T_PUNCT && ASSIGN.has(nx)) return { rhs: [i + 2, rhsEnd(T, i + 1, i + 2)] };
  if (T.tt[i + 1] === T_PUNCT && (nx === '++' || nx === '--')) return { rhs: null };
  if (i > 0 && T.tt[i - 1] === T_PUNCT && (pv === '++' || pv === '--')) return { rhs: null };
  const o = T.par[i];
  if (o >= 0 && T.kind[o] === K_STMT && T.val(o - 1) === 'for' && (nx === 'of' || nx === 'in')) return { rhs: null };
  // A destructuring target: in value position of an object or array pattern whose outermost closer
  // is followed by `=` (or `of`/`in` in a for head).
  if (!(['{', ',', ':', '[', '...'].includes(pv) && ['}', ',', ']', '='].includes(nx))) return null;
  for (let p = o; p >= 0;) {
    const v = T.val(p), before = p > 0 ? T.val(p - 1) : '';
    if (v === '{' && T.kind[p] === K_BLOCK) return null;
    if (v === '[' && p > 0 && (T.tt[p - 1] === T_IDENT || T.tt[p - 1] === T_PROP || [')', ']', '}'].includes(before))) return null;   // an index
    if (v !== '{' && v !== '[') return null;
    const c = T.mat[p], after = c + 1 < T.n ? T.val(c + 1) : '';
    if (after === '=' && T.tt[c + 1] === T_PUNCT) return { rhs: [c + 2, rhsEnd(T, c + 1, c + 2)] };
    if (after === 'of' || after === 'in') return { rhs: null };
    if (![',', '}', ']', '='].includes(after)) return null;
    p = T.par[p];
  }
  return null;
}

// Top-level statements of the block whose opener is f: [[firstTok, lastTok], …].
function statements(T, f) {
  const kids = [];
  for (let k = f + 1; k < T.mat[f]; k++) if (T.par[k] === f) kids.push(k);
  const out = [];
  let s = 0;
  for (let q = 0; q < kids.length; q++) {
    const i = kids[q], v = T.val(i), nx = q + 1 < kids.length ? kids[q + 1] : -1;
    const nv = nx >= 0 ? T.val(nx) : '', startsDo = T.val(kids[s]) === 'do';
    let end = false;
    if (nx < 0) end = true;
    else if (T.tt[i] === T_PUNCT && v === ';') end = true;
    else if (T.tt[i] === T_PUNCT && v === '}' && T.kind[T.mat[i]] === K_BLOCK && !T.fx[T.mat[i]])
      end = T.tt[nx] === T_IDENT || T.tt[nx] === T_KW || (T.tt[nx] === T_PUNCT && nv === '{');
    if (end && nx >= 0 && (nv === 'else' || nv === 'catch' || nv === 'finally' || (nv === 'while' && startsDo) || nv === 'in' || nv === 'instanceof')) end = false;
    if (end) { out.push([kids[s], i]); s = q + 1; }
  }
  return out;
}

// ---------------------------------------------------------------------------------------------
function gate(file, alen, offs) {
  const { fd, size } = openFile(file);
  const moduleAt = moduleCache(fd, size);
  const out = [], fails = [];
  let windows = 0;
  for (const s of offs) {
    const off = Number(s);
    if (!Number.isInteger(off) || off < 0 || off + alen > size) { fails.push(`bad offset ${s}`); continue; }
    const m = moduleAt(off, alen);
    if (m.fail) { fails.push(`reducer anchor at ${off}: ${m.fail}`); continue; }
    const T = m.T, src = m.src;
    const a = tokenAt(T, off - m.start);
    if (a < 0) continue;                   // check 2 reads only the anchors it can bound (as check 7)
    const f = declBody(T, a);
    if (f < 0) continue;
    const kw = T.own[f], end = T.mat[f];
    let allow = -1;
    for (let i = a; i + 8 < end; i++) {
      if (T.val(i) === 'return' && T.val(i + 1) === '{' && T.val(i + 2) === 'behavior' && T.val(i + 3) === ':'
          && T.val(i + 4) === '"allow"' && T.val(i + 5) === ',' && T.val(i + 6) === 'updatedInput' && T.val(i + 7) === ':') { allow = i; break; }
    }
    if (allow < 0) continue;               // the inner rule checker: no bypass-mode allow return
    let cp = -1;
    for (let i = a; i > f; i--) if (T.tt[i] === T_PROP && T.val(i) === 'checkPermissions') { cp = i; break; }
    if (cp < 0) continue;
    windows++;
    // The if( the allow return is the body of.
    let close = -1;
    const pr = allow - 1, ob = T.par[allow];
    if (T.val(pr) === ')' && T.mat[pr] >= 0 && T.kind[T.mat[pr]] === K_STMT && T.val(T.mat[pr] - 1) === 'if') close = pr;
    else if (ob >= 0 && T.val(ob) === '{' && T.kind[ob] === K_BLOCK && T.val(ob - 1) === ')' && T.mat[ob - 1] >= 0
             && T.kind[T.mat[ob - 1]] === K_STMT && T.val(T.mat[ob - 1] - 1) === 'if') close = ob - 1;
    if (close < 0) { fails.push(`reducer at ${off}: the bypass-mode allow return is not the body of an if(`); continue; }
    const condFirst = T.mat[close] + 1, condLast = close - 1;
    if (condLast < condFirst) { fails.push(`reducer at ${off}: the allow's if( is empty`); continue; }
    const namesIn = (x, y) => { const n = new Set(); for (let i = x; i <= y; i++) if (T.tt[i] === T_IDENT) n.add(T.val(i)); return n; };
    const writes = (name) => {
      const w = [];
      for (let i = kw; i <= end; i++) if (T.tt[i] === T_IDENT && T.val(i) === name) { const r = writeAt(T, i); if (r) w.push({ i, rhs: r.rhs }); }
      return w;
    };
    const stmts = statements(T, f);
    const stmtOf = (i) => stmts.find(([x, y]) => x <= i && i <= y);
    const chosen = new Map();               // first token -> last token
    const add = (i) => { const st = stmtOf(i); if (!st) return false; chosen.set(st[0], st[1]); return true; };
    const l1 = namesIn(condFirst, condLast), l2 = new Set();
    let bad = '';
    for (const nm of l1) for (const w of writes(nm)) {
      if (!add(w.i)) bad = `a write to ${nm} sits in no statement of the reducer body`;
      if (w.rhs) for (const x of namesIn(w.rhs[0], w.rhs[1])) if (!l1.has(x)) l2.add(x);
    }
    for (const nm of l2) for (const w of writes(nm)) if (!add(w.i)) bad = `a write to ${nm} sits in no statement of the reducer body`;
    if (bad) { fails.push(`reducer at ${off}: ${bad}`); continue; }
    const num = createNumbering();
    const lines = [`gate if(${numberedText(T, src, condFirst, condLast, num)})`];
    let big = false;
    for (const [x, y] of [...chosen].sort((p, q) => p[0] - q[0])) {
      if (y - x + 1 > MAX_STMT) { fails.push(`reducer at ${off}: a gate statement spans ${y - x + 1} tokens, over ${MAX_STMT}; re-derive the check`); big = true; break; }
      lines.push(`gate set ${numberedText(T, src, x, y, num)}`);
    }
    if (big) continue;
    out.push(...lines);
  }
  if (!windows && !fails.length) fails.push('no permission-reducer window found');
  return { out, fails };
}

// ---------------------------------------------------------------------------------------------
function readdeny(file, mlen, offs) {
  const { fd, size } = openFile(file);
  const moduleAt = moduleCache(fd, size);
  const out = [], fails = [];
  let source = 0, other = 0;
  for (const s of offs) {
    const off = Number(s);
    if (!Number.isInteger(off) || off < 0 || off + mlen > size) { fails.push(`bad offset ${s}`); continue; }
    const r = readRegion(fd, size, off, mlen);
    if (!r) { fails.push(`message at ${off}: no module start (NUL) within reach`); continue; }
    if (!isSource(fd, r.start)) { other++; continue; }   // a bytecode string table, not code
    source++;
    const m = moduleAt(off, mlen);
    if (m.fail) { fails.push(`message at ${off}: ${m.fail}`); continue; }
    const T = m.T, src = m.src, pos = off - m.start;
    let t = -1;
    for (let lo = 0, hi = T.n - 1; lo <= hi;) {           // the token holding pos
      const mid = (lo + hi) >> 1;
      if (T.ts[mid] <= pos) { t = mid; lo = mid + 1; } else hi = mid - 1;
    }
    if (t < 0 || T.tt[t] !== T_TMPL || T.te[t] < pos + mlen) { fails.push(`message at ${off}: not inside a template literal`); continue; }
    if (src[T.ts[t]] !== '}' || !/^\s*$/.test(src.slice(T.ts[t] + 1, pos))) { fails.push(`message at ${off}: does not follow a \${…} substitution`); continue; }
    const x = t - 1;
    if (T.tt[x] !== T_IDENT || T.tt[t - 2] !== T_TMPL || !src.slice(T.ts[t - 2], T.te[t - 2]).endsWith('${')) {
      fails.push(`message at ${off}: the substitution before it is not one identifier`); continue;
    }
    const X = T.val(x), f = declBody(T, x);
    if (f < 0) { fails.push(`message at ${off}: sits in no function declaration`); continue; }
    let w = null, wi = -1;
    for (let i = x - 1; i > f; i--) if (T.tt[i] === T_IDENT && T.val(i) === X) { const r2 = writeAt(T, i); if (r2) { w = r2; wi = i; break; } }
    if (!w || !w.rhs) { fails.push(`message at ${off}: no assignment to ${X} before it in its function`); continue; }
    const callees = [];
    for (let i = w.rhs[0]; i <= w.rhs[1]; i++) {
      if (T.tt[i] === T_IDENT && T.val(i + 1) === '(' && T.kind[i + 1] === K_CALL) callees.push(T.val(i));
      if ((T.tt[i] === T_PROP || T.val(i) === ')' || T.val(i) === ']') && T.val(i + 1) === '(' && T.kind[i + 1] === K_CALL) callees.push(`(${T.val(i)})`);
    }
    if (callees.length !== 1 || callees[0].startsWith('(')) { fails.push(`message at ${off}: the value of ${X} calls ${callees.length} functions (${callees.join(', ') || 'none'}), not one plain function`); continue; }
    const J = callees[0];
    const site = `readdeny site ${numberedText(T, src, wi, w.rhs[1], createNumbering())}`;
    const judge = resolveJudge(fd, size, moduleAt, m, J);
    if (judge.fail) { fails.push(`message at ${off}: judge ${J}: ${judge.fail}`); continue; }
    out.push(site, `readdeny judge ${judge.unit}`);
  }
  if (!source && !fails.length) fails.push(`the message is in the file ${other} time(s), but in no source module`);
  return { out, fails };
}

function judgeUnit(m, kw) {
  const T = m.T;
  let open = -1;
  for (let k = kw + 2; k < T.n; k++) if (T.val(k) === '{' && T.own[k] === kw) { open = k; break; }
  if (open < 0) return { fail: 'no body found' };
  const st = declStart(T, kw), end = T.mat[open];
  if (end - st + 1 > MAX_STMT) return { fail: `its declaration spans ${end - st + 1} tokens, over ${MAX_STMT}; re-derive the check` };
  return { unit: numberedText(T, m.src, st, end, createNumbering()) };
}

function declsOf(T, name) {
  const at = [];
  for (let i = 0; i + 1 < T.n; i++) if (T.tt[i] === T_KW && T.val(i) === 'function' && !T.fx[i] && T.tt[i + 1] === T_IDENT && T.val(i + 1) === name) at.push(i);
  return at;
}

function resolveJudge(fd, size, moduleAt, m, J) {
  const f = bindingFacts(m.T, J), own = declsOf(m.T, J);
  if (own.length > 1) return { fail: `declared ${own.length} times in the caller's module` };
  if (own.length === 1) return judgeUnit(m, own[0]);
  if (f.importsAliasedFrom || f.importsAliasedTo) return { fail: 'imported under an alias' };
  if (!f.importsPlain) return { fail: 'neither declared as a function nor imported in the caller\'s module' };
  // Imported unaliased: the one source module (by content) that declares it once and exports it unaliased.
  const pat = Buffer.from(`function ${J}(`, 'latin1');
  const buf = Buffer.alloc(BLOCK + pat.length + 1);
  const found = new Map();      // module sha -> { m, kw }
  for (let base = 0; base < size; base += BLOCK) {
    const lo = Math.max(0, base - 1), n = fs.readSync(fd, buf, 0, Math.min(buf.length, size - lo), lo);
    for (let k = buf.indexOf(pat, 0); k >= 0 && k < n; k = buf.indexOf(pat, k + 1)) {
      const abs = lo + k;
      if (abs < base || abs >= base + BLOCK || k + pat.length > n) continue;
      const c = abs > 0 ? buf[k - 1] : 0x20;
      if ((c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c === 95 || c === 36) continue;
      const r = readRegion(fd, size, abs, pat.length);
      if (!r || !isSource(fd, r.start)) continue;
      const om = moduleAt(abs, pat.length);
      if (om.fail) return { fail: `a module declaring it does not lex (${om.fail})` };
      const okw = tokenAt(om.T, abs - om.start);
      if (okw < 0 || om.T.tt[okw] !== T_KW || om.T.fx[okw]) continue;   // in a string, or an expression
      const of = bindingFacts(om.T, J);
      if (of.declares !== 1 || !of.exportsPlain) continue;
      found.set(om.sha, { m: om, kw: okw });
    }
  }
  if (found.size !== 1) return { fail: `imported, and ${found.size} modules declare and export it unaliased` };
  const [{ m: om, kw }] = found.values();
  return judgeUnit(om, kw);
}

function main() {
  const [mode, file, alen, ...offs] = process.argv.slice(2);
  if (mode === '--deps') {
    process.stdout.write(Object.keys(require.cache).filter((f) => f.startsWith('/')).sort().join('\n') + '\n');
    process.exit(0);
  }
  const n = Number(alen);
  if ((mode !== 'gate' && mode !== 'readdeny') || !file || !Number.isInteger(n) || n < 1 || !offs.length) {
    process.stderr.write('usage: cb-guards.js gate|readdeny <file> <anchor-length> <offset>... | --deps\n'); process.exit(2);
  }
  const { out, fails } = mode === 'gate' ? gate(file, n, offs) : readdeny(file, n, offs);
  if (fails.length) { process.stdout.write(fails.map((x) => `fail ${x}`).join('\n') + '\n'); return; }
  const seen = new Set();
  process.stdout.write(out.filter((x) => (seen.has(x) ? false : seen.add(x))).join('\n') + '\n');
}

main();
