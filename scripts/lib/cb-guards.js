'use strict';
// cb-guards.js — checks 8, 9 and 10 of scripts/verify-cc-circuit-breakers.sh: the bindings that decide
// whether the permission reducer's bypass-mode allow is reached at all (`gate`), the function the
// file-read checks consult before their "does not read this file" deny (`readdeny`), and the functions
// the reducer consults ahead of that allow (`helpers`); and check 6's lines, the bypass helper, its
// callers and the functions they call around it (`bypass`).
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
// HELPERS MODE — node cb-guards.js helpers <file> <anchor-length> <offset>...   (2026-11-21, CC 2.1.330)
//   WHY. 2.1.329 split the reducer: the ask-rule ask, the requiresUserInteraction ask, the org-limit ask,
//   the crash ask and the three result transforms moved into helpers (2.1.330 `Sjo` `kjo` `wjo` `g9e`
//   `_jo`), so check 2 lost their literals and a new ask inside one read clean. Following only the calls
//   whose result is returned missed two more: `b9e` decides whether an existing ask is returned early,
//   and 2.1.330's `$C` (2.1.329 `dP`, `return e`) now hands the mode resolver the serving MCP server's
//   info for an ask from an MCP-served skill — a change no check printed.
//   Same offsets and reducer windows as GATE MODE. Each window is read as two spans, each on its own:
//     pre    declaration start to just before `.checkPermissions`: its text, identifiers numbered, and
//            the functions its returned values use (returns, then writes to the names they read,
//            transitively, inside the span). On its own because 2.1.330 binds `Ot` before the check and
//            again in the catch after it: read as one span the later binding pulls the earlier one in.
//     post   `.checkPermissions` to just before the allow return (check 2's span): EVERY plain call.
//   Then, inside each post-span function whose result reaches a returned decision, the functions its own
//   returned values use (one level further; deeper calls stay numbered only).
//     helper pre <text>          the pre-check span, each followed call written `@k`
//     helper post @a @b …        every post-span call site in order (`none` if there is none)
//     helper @k <decl>           the k-th followed function's whole declaration, numbered; inside a
//                                decision-value function its followed calls are `@k` too
//   k counts distinct declarations (module content + position) in the order first followed, so two
//   byte-identical helpers stay two, and a call moved to another existing function changes a link.
//   A name binds to the one declaration in the caller's module, or through an unaliased import to the
//   one source module that declares it once and exports it unaliased, found by ONE scan of the file for
//   every imported name (2.1.330: 7.5 s, 400 MB for three copies; a per-name scan took 73 s). Not
//   followed: parameters, locals, catch bindings, anything the function writes, and builtins (BUILTINS).
//   Copies collapse only as whole blocks. A function over MAX_STMT tokens, more than MAX_UNITS functions,
//   a name declared twice, imported under an alias, exported by none or by 2+ modules whose declarations
//   print differently, or declared nowhere and imported nowhere, is EMPTY. Exporters that all print the
//   same declaration resolve as one (resolveMany's `agreeing`, adopted here 2026-11-30 when CC 2.1.333's
//   reducer imported the stub `hm` that two module copies export).
//   NOT MODELLED: scope (a nested function's same-named binding is one name); classes (`new X(` of an
//   undeclared function is EMPTY); calls three levels down; calls in the pre-check span's conditions;
//   which module an import specifier names (the name is matched against every exporting module, and
//   two exporters that print differently are EMPTY). Residuals: .planning/backlog/2026-11-21-cc-circuit-breakers-reducer-helpers-residuals.md.
//
// BYPASS MODE — node cb-guards.js bypass <file> <anchor-length> <offset>...   (2026-11-25, CC 2.1.330)
//   WHY. Check 6 printed the helper and its callers whole with every identifier numbered, so a call to
//   an outside function was a number: the helper calling CL and the helper calling a different existing
//   ALT both printed `_5(…)`, and a changed body inside the called function printed nothing (2.1.327 ->
//   2.1.329 changed the allow-rule lookup one caller consults; no line moved).
//   The offsets are check 6's anchor hits. cb-bypass-callers.js collect finds the helper and every
//   declaration referencing it (same binding rules, same `caller reducer` / `caller none` lines). Then:
//     the helper        every plain call in its declaration is followed;
//     each caller       every plain call in the expression that consumes the helper's answer: climbing
//                       from the reference out through calls, groups, indexes, objects and template
//                       substitutions, the first statement head met (`if(…)` / `while(…)` / `for(…)`), or
//                       else the `,`/`;`-delimited part of the statement holding it in the first block
//                       (a `return` value, one declarator, one expression statement).
//   Not followed: the helper's own name, parameters, locals and anything the function writes (localsIn),
//   builtins, method definitions (`a(){…}` lexes as a call; a call is never followed by `{`).
//     <declaration>               the helper, whole, numbered, each followed call written `@k`
//     caller <declaration>        a caller, the same way (`caller reducer` / `caller none` as before)
//     callee @k <declaration>     the k-th followed function, whole and numbered; its own calls stay numbered,
//                                 except under SECOND LEVEL
//   SECOND LEVEL (2026-11-25, CC 2.1.332): a callee a caller calls NEGATED (`!X(`) inside the expression
//   that consumes the helper's answer is a condition taking the call out of bypass (2.1.316's wrapper
//   `return <helper>(…)&&!<by-name test>(e.name)`). Every plain call in such a callee is followed too, as
//   further `callee @k` lines, and the callee's own line writes them `@k`. 2.1.332 moved the WebFetch /
//   WebSearch test's disjunction into `aJi()`, one level below the callee line, where a widening read
//   clean. On 2.1.332 it reaches `qUe` and one more negated callee (4 extra lines); on 2.1.330 it reaches
//   the inline form of the same test.
//   k counts distinct callees in the order first followed; identity is the name AND the numbered text,
//   so bundle copies of one function are one callee. Names resolve as in HELPERS MODE, with two of
//   resolveMany's options: `scoped` — only a module-top-level declaration binds (a same-named function
//   nested inside another function is not the callee; a name declared only there is EMPTY unless
//   imported), and `agreeing` — an import exported by several modules resolves when every candidate
//   prints the same declaration, and is EMPTY when they differ. A helper or caller that is itself
//   nested inside another function or block is EMPTY when a scope around it may bind a followed name.
//   NOT MODELLED: calls a caller makes outside that expression; the callees' own calls (outside SECOND
//   LEVEL); a function passed as a value rather than called; a negation written other than `!X(` (e.g.
//   `X(…)===!1`, or through a local).
//
// NEVER SKIP: anything not covered above prints `fail <reason>` and the check is EMPTY.
// NOT MODELLED: scope. A write to a same-named binding of a nested function prints an extra `gate set`
//   line (a drift, never a hidden one); a write through `Object.assign`, `eval` or a getter is not seen.
//   J's own callees are numbered, not followed.
//
//        node cb-guards.js --deps     every file it loads, one absolute path per line
//
// Check 10's design was settled by a /dhx:discuss mini pre-steer release; the commit-time evidence gate
// reads the pointer line in the block comment below as a line of its own. BYPASS MODE carries out
// .planning/backlog/shipped/2026-10-18-cc-circuit-breakers-bypass-helper-callees-numbered-not-followed.md
// (its evidence: reports/2026-11-25-cc-circuit-breakers-bypass-callees-evidence/).
/*
presteer-evidence: reports/2026-11-21-presteer-cc-circuit-breakers-reducer-helpers-evidence/presteer-release-1.json
*/

const fs = require('fs');
const crypto = require('crypto');
const { lex, numberedText, readRegion, T_IDENT, T_KW, T_PROP, T_PUNCT, T_TMPL, K_STMT, K_BLOCK, K_CALL, K_PARAMS } = require('./js-expr-bound.js');
const { createNumbering } = require('./ident-numbering.js');
const { tokenAt, bindingFacts, collect } = require('./cb-bypass-callers.js');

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

// The permission reducer around anchor token a, or null: its declaration body brace f, `function`
// keyword kw, body end, the first bypass-mode allow return after the anchor, and the last
// `.checkPermissions` before it. A hit without either is the inner rule checker (checks 2, 7 and 8
// skip it the same way); an anchor the lexer cannot place at a token start is not read either.
function reducerWindow(T, a) {
  if (a < 0) return null;                  // check 2 reads only the anchors it can bound (as check 7)
  const f = declBody(T, a);
  if (f < 0) return null;
  const kw = T.own[f], end = T.mat[f];
  let allow = -1;
  for (let i = a; i + 8 < end; i++) {
    if (T.val(i) === 'return' && T.val(i + 1) === '{' && T.val(i + 2) === 'behavior' && T.val(i + 3) === ':'
        && T.val(i + 4) === '"allow"' && T.val(i + 5) === ',' && T.val(i + 6) === 'updatedInput' && T.val(i + 7) === ':') { allow = i; break; }
  }
  if (allow < 0) return null;              // the inner rule checker: no bypass-mode allow return
  let cp = -1;
  for (let i = a; i > f; i--) if (T.tt[i] === T_PROP && T.val(i) === 'checkPermissions') { cp = i; break; }
  if (cp < 0) return null;
  return { f, kw, end, allow, cp };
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
    const win = reducerWindow(T, tokenAt(T, off - m.start));
    if (!win) continue;                    // not a reducer window (see reducerWindow)
    const { f, kw, end, allow } = win;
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

// ---------------------------------------------------------------------------------------------
// HELPERS MODE (check 10) — the functions the permission reducer consults ahead of its bypass-mode
// allow return, each printed whole, with every followed call written as a link to the function it
// resolves to. Header § HELPERS MODE has the rules.

// Names a minified module calls without declaring or importing them: the JavaScript and Bun globals.
// Not followed, never EMPTY; any other undeclared, unimported name is EMPTY.
const BUILTINS = new Set(('Array ArrayBuffer AbortController AggregateError BigInt Boolean Buffer DataView Date Error ' +
  'EvalError FinalizationRegistry Function Intl JSON Map Math Number Object Promise Proxy RangeError ReferenceError ' +
  'Reflect RegExp Set String Symbol SyntaxError TextDecoder TextEncoder TypeError URIError URL URLSearchParams ' +
  'Uint8Array WeakMap WeakRef WeakSet atob btoa clearInterval clearTimeout decodeURI decodeURIComponent encodeURI ' +
  'encodeURIComponent eval fetch globalThis isFinite isNaN parseFloat parseInt queueMicrotask require setImmediate ' +
  'setInterval setTimeout structuredClone Bun process console').split(' '));
const MAX_UNITS = 200;    // followed functions per reducer window; past it the check is EMPTY, never truncated

const isCall = (T, i) => T.tt[i] === T_IDENT && i + 1 < T.n && T.val(i + 1) === '(' && T.kind[i + 1] === K_CALL;

// Names bound inside tokens [lo, hi]: parameters (a `function` parameter list, an arrow's `(…)=>` or
// `x=>`), `let`/`const`/`var`/`function`/`class` names, `catch(x)`, and any name written there
// (writeAt). A call to one of them is a call to a local value, not to a module function.
function localsIn(T, lo, hi) {
  const L = new Set();
  for (let i = lo; i <= hi; i++) {
    if (T.tt[i] !== T_IDENT) continue;
    const o = T.par[i], pv = i > 0 ? T.val(i - 1) : '', nm = T.val(i);
    const bindingPos = pv === '(' || pv === ',' || pv === '...';
    if (o >= 0 && T.kind[o] === K_PARAMS && bindingPos) L.add(nm);
    else if (o >= 0 && T.val(o) === '(' && T.mat[o] >= 0 && T.val(T.mat[o] + 1) === '=>' && bindingPos) L.add(nm);
    else if (i + 1 < T.n && T.val(i + 1) === '=>') L.add(nm);
    else if (['let', 'const', 'var', 'function', 'class'].includes(pv)) L.add(nm);
    else if (o >= 0 && T.kind[o] === K_STMT && T.val(o - 1) === 'catch') L.add(nm);
    else if (writeAt(T, i)) L.add(nm);
  }
  return L;
}

// The nearest enclosing function body brace (declaration, expression or arrow body) of token i.
function ownBody(T, i) {
  let f = T.par[i];
  while (f >= 0 && !(T.val(f) === '{' && (T.own[f] >= 0 && T.val(T.own[f]) === 'function' || T.val(f - 1) === '=>'))) f = T.par[f];
  return f;
}

// Decision values in [lo, hi]: the plain calls in a `return` expression (one owned by body `own`, or
// any when own < 0), and in the assigned value of every write, inside [lo, hi], to a name such an
// expression or such a value reads — closed transitively. Names in source order of first sight.
function decisionCalls(T, lo, hi, own) {
  const res = [], follow = [], seen = new Set();
  const take = (x, y) => {
    for (let k = x; k <= y; k++) {
      if (isCall(T, k) && !res.includes(T.val(k))) res.push(T.val(k));
      if (T.tt[k] === T_IDENT) follow.push(T.val(k));
    }
  };
  for (let i = lo; i <= hi; i++) {
    if (T.tt[i] !== T_KW || T.val(i) !== 'return' || (own >= 0 && ownBody(T, i) !== own)) continue;
    const o = T.par[i], close = o >= 0 ? T.mat[o] : T.n;
    let j = i + 1;
    while (j < close && j <= hi && !(T.par[j] === o && T.val(j) === ';')) j++;
    take(i + 1, j - 1);
  }
  while (follow.length) {
    const nm = follow.shift();
    if (seen.has(nm)) continue;
    seen.add(nm);
    for (let i = lo; i <= hi; i++) {
      if (T.tt[i] !== T_IDENT || T.val(i) !== nm) continue;
      const w = writeAt(T, i);
      if (w && w.rhs) take(w.rhs[0], Math.min(w.rhs[1], hi));
    }
  }
  return res;
}

// Every plain call in [lo, hi], in source order, one entry per call site.
function callSites(T, lo, hi) {
  const out = [];
  for (let i = lo; i <= hi; i++) if (isCall(T, i)) out.push(T.val(i));
  return out;
}

// Resolve many (module, name) pairs to one function declaration each, with ONE scan of the file for
// every name that is imported (the per-name scan in resolveJudge read the whole executable once per
// name: about 30 s per 2.1.330 copy for this check). Same rules as resolveJudge: declared once in its
// own module, or imported unaliased from the one source module that declares it once and exports it
// unaliased. Returns Map key `${module start}\0${name}` -> { m, kw } | { builtin: true } | { fail }.
// `memo` carries across calls: resolutions by (module content, name), and the cross-module scan's
// result per imported name, so identical bundle copies cost nothing after the first.
// opts.agreeing (checks 6 and 10): an imported name two or more modules declare and export resolves anyway when
// every one of those declarations prints the same numbered text (bundle copies whose modules differ
// elsewhere: 2.1.327 / 2.1.329 export one caller's callee from two copies) — whichever the import binds
// to, the printed line is the same. Candidates that print differently stay EMPTY. Check 10 passes it
// since 2026-11-30 (CC 2.1.333).
// opts.scoped (check 6): only a declaration at MODULE TOP LEVEL is a module binding — a `function NAME(`
// nested inside another function binds nothing at the call site, so a name declared only there is
// treated as undeclared (an import, or EMPTY), never resolved to the nested one (close review round 1,
// 2026-11-25: `CL` moved inside an unrelated function still printed as the helper's callee). The same
// holds for the exporting module's declaration on the import path. Check 10 does not pass it.
function resolveMany(fd, size, moduleAt, reqs, memo, opts = {}) {
  const out = new Map(), pending = new Map();      // name -> [keys]
  for (const { m, name } of reqs) {
    const key = `${m.start}\0${name}`;
    if (out.has(key)) continue;
    const mk = `${m.sha}\0${name}`;
    if (memo.local.has(mk)) { const v = memo.local.get(mk); out.set(key, v.kw !== undefined ? { m, kw: v.kw } : v); continue; }
    const own = declsOf(m.T, name).filter((kw) => !opts.scoped || m.T.par[kw] === -1);
    const put = (v) => { memo.local.set(mk, v.m ? { kw: v.kw } : v); out.set(key, v); };
    if (own.length > 1) { put({ fail: `${name} is declared ${own.length} times in its caller's module` }); continue; }
    if (own.length === 1) { put({ m, kw: own[0] }); continue; }
    const f = bindingFacts(m.T, name);
    if (f.importsAliasedFrom || f.importsAliasedTo) { put({ fail: `${name} is imported under an alias` }); continue; }
    if (!f.importsPlain) {
      put(BUILTINS.has(name) ? { builtin: true } : { fail: `${name} is neither declared as a function${opts.scoped ? ' at module top level' : ''} nor imported in its caller's module` });
      continue;
    }
    if (memo.imported.has(name)) { out.set(key, memo.imported.get(name)); continue; }
    if (!pending.has(name)) pending.set(name, []);
    pending.get(name).push(key);
  }
  if (!pending.size) return out;
  const pat = Buffer.from('function ', 'latin1');
  const buf = Buffer.alloc(BLOCK + 256);
  const found = new Map();                           // name -> Map(module sha -> { m, kw })
  const idc = (c) => (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c === 95 || c === 36;
  const bad = new Map(), regions = new Map();
  for (let base = 0; base < size; base += BLOCK) {
    const lo = Math.max(0, base - 1), n = fs.readSync(fd, buf, 0, Math.min(buf.length, size - lo), lo);
    for (let k = buf.indexOf(pat, 0); k >= 0 && k < n; k = buf.indexOf(pat, k + 1)) {
      const abs = lo + k;
      if (abs < base || abs >= base + BLOCK) continue;
      if (abs > 0 && idc(buf[k - 1])) continue;
      let e = k + pat.length;
      while (e < n && idc(buf[e])) e++;
      if (e >= n || buf[e] !== 0x28) continue;       // `(`
      const name = buf.toString('latin1', k + pat.length, e);
      if (!pending.has(name)) continue;
      // Module extents are cached: a hit inside a module already read reuses it (most hits fall in a
      // few large modules, and each read walks megabytes to find the module's NUL bounds).
      // The segment around the hit is located in the scan buffer when it can be (NUL to NUL), so the
      // export test reads no file: a hit in a bytecode name table costs a 7-byte header read, and a
      // source module that does not export the name is never read or lexed. Only a segment that runs
      // past the buffer falls back to readRegion.
      const z = buf.lastIndexOf(0, k), zEnd = buf.indexOf(0, e);
      const segStart = z >= 0 ? lo + z + 1 : lo === 0 ? 0 : -1;
      if (segStart > 0 && !isSource(fd, segStart)) continue;
      let r = segStart >= 0 ? regions.get(segStart) : undefined;
      if (!r) {
        if (segStart >= 0 && (zEnd >= 0 && zEnd < n || lo + n === size)) {
          r = { start: segStart, source: true, exports: exportedNames(buf, segStart - lo, zEnd >= 0 && zEnd < n ? zEnd : n) };
        } else {
          const rr = readRegion(fd, size, abs, e - k); if (!rr) continue;
          r = { start: rr.start, source: rr.complete && isSource(fd, rr.start), exports: exportedNames(Buffer.from(rr.text, 'latin1'), 0, rr.text.length) };
        }
        regions.set(r.start, r);
      }
      if (!r.source || !r.exports.has(name)) continue;
      if (!r.mod) r.mod = moduleAt(abs, e - k);       // moduleAt re-reads the region on every call
      const om = r.mod;
      if (om.fail) { bad.set(name, `a module declaring ${name} does not lex (${om.fail})`); continue; }
      const okw = tokenAt(om.T, abs - om.start);
      if (okw < 0 || om.T.tt[okw] !== T_KW || om.T.fx[okw]) continue;   // in a string, or an expression
      if (opts.scoped && om.T.par[okw] !== -1) continue;                  // nested: not the exported binding
      const of = bindingFacts(om.T, name);
      if (of.declares !== 1 || !of.exportsPlain) continue;
      if (!found.has(name)) found.set(name, new Map());
      found.get(name).set(om.sha, { m: om, kw: okw });
    }
  }
  for (const [name, keys] of pending) {
    const hits = found.get(name);
    let v;
    if (bad.has(name)) v = { fail: bad.get(name) };
    else if (hits && hits.size > 1 && opts.agreeing && agreeingText([...hits.values()])) v = [...hits.values()][0];
    else if (!hits || hits.size !== 1) v = { fail: `${name} is imported, and ${hits ? hits.size : 0} modules declare and export it unaliased${hits && hits.size > 1 && opts.agreeing ? ', printing differently' : ''}` };
    else v = [...hits.values()][0];
    memo.imported.set(name, v);
    for (const key of keys) out.set(key, v);
  }
  return out;
}

// Do these resolved declarations ({ m, kw }) all print the same numbered text?
function agreeingText(list) {
  const texts = new Set();
  for (const { m, kw } of list) {
    const r = declRange(m.T, kw);
    if (!r) return false;
    texts.add(numberedText(m.T, m.src, r[0], r[2], createNumbering()));
  }
  return texts.size === 1;
}

// Names a module segment buf[from, to) may export: every name in an `export{…}` clause (both sides of
// `a as b`) and every `export function NAME(` / `export async function NAME(`. A text read, so it can
// only admit too many (bindingFacts decides on the lexed module); a form it misses fails loud, as an
// import no module exports.
function exportedNames(buf, from, to) {
  const out = new Set(), pat = Buffer.from('export', 'latin1');
  const idc = (c) => (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c === 95 || c === 36;
  for (let k = buf.indexOf(pat, from); k >= 0 && k < to; k = buf.indexOf(pat, k + 1)) {
    let j = k + pat.length;
    while (j < to && (buf[j] === 0x20 || buf[j] === 0x0a)) j++;
    if (buf[j] === 0x7b) {                          // export{ … }
      const c = buf.indexOf(0x7d, j);
      if (c < 0 || c >= to || c - j > 1 << 20) continue;
      for (const w of buf.toString('latin1', j + 1, c).split(/[\s,]+/)) if (w && w !== 'as') out.add(w);
      continue;
    }
    const rest = buf.toString('latin1', j, Math.min(to, j + 300));
    const mt = /^(?:async\s+)?function\s*\*?\s*([A-Za-z_$][\w$]*)\s*\(/.exec(rest);
    if (mt) out.add(mt[1]);
    else if (k + pat.length < to && idc(buf[k + pat.length])) continue;
  }
  return out;
}

// The declaration starting at `function` token kw: [first token, body open, last token] or null.
function declRange(T, kw) {
  let open = -1;
  for (let k = kw + 2; k < T.n; k++) if (T.val(k) === '{' && T.own[k] === kw) { open = k; break; }
  return open < 0 ? null : [declStart(T, kw), open, T.mat[open]];
}

function helpers(file, alen, offs) {
  const { fd, size } = openFile(file);
  const moduleAt = moduleCache(fd, size);
  const blocks = [], fails = [], memo = { local: new Map(), imported: new Map() };
  let windows = 0;
  for (const s of offs) {
    const off = Number(s);
    if (!Number.isInteger(off) || off < 0 || off + alen > size) { fails.push(`bad offset ${s}`); continue; }
    const m = moduleAt(off, alen);
    if (m.fail) { fails.push(`reducer anchor at ${off}: ${m.fail}`); continue; }
    const T = m.T;
    const win = reducerWindow(T, tokenAt(T, off - m.start));
    if (!win) continue;
    windows++;
    const r = helpersOf(fd, size, moduleAt, m, win, memo);
    if (r.fail) { fails.push(`reducer at ${off}: ${r.fail}`); continue; }
    blocks.push(r.lines);
  }
  if (!windows && !fails.length) fails.push('no permission-reducer window found');
  // Copies collapse only as whole blocks: two copies that differ in any line both print.
  const seen = new Set(), out = [];
  for (const b of blocks) { const k = b.join('\n'); if (!seen.has(k)) { seen.add(k); out.push(...b); } }
  return { out, fails };
}

function helpersOf(fd, size, moduleAt, m, { f, kw, allow, cp }, memo) {
  const T = m.T, first = declStart(T, kw);
  const RL = localsIn(T, kw, T.mat[f]);
  // Spans: `pre` from the declaration start to just before `.checkPermissions`, `post` from there to
  // just before the bypass-mode allow return (check 2's span). Each span is read on its own, so a
  // binding in one cannot pull a same-named binding of the other into the decision values.
  const preHi = cp - 1, postLo = cp, postHi = allow - 1;
  const preSeeds = decisionCalls(T, first, preHi, -1).filter((n) => !RL.has(n));
  const postSites = callSites(T, postLo, postHi).filter((n) => !RL.has(n));
  const postDecision = new Set(decisionCalls(T, postLo, postHi, -1).filter((n) => !RL.has(n)));
  const units = [];                                  // { m, kw, range, links: Map(name -> index) | null }
  const index = new Map();                           // identity -> index
  // agreeing (2026-11-30, CC 2.1.333): the reducer imports `hm`, a constant-false stub that two module
  // copies declare and export unaliased; both print `function _0(){return!1}`, so whichever the import
  // binds to prints the same line. Exporters that print differently stay EMPTY.
  const resolveAll = (reqs) => resolveMany(fd, size, moduleAt, reqs, memo, { agreeing: true });
  const place = (res) => {                           // a resolved target -> its index (new or existing)
    const id = `${res.m.sha}:${res.kw}`;
    if (index.has(id)) return index.get(id);
    const range = declRange(res.m.T, res.kw);
    if (!range) return { fail: 'a followed declaration has no body' };
    if (range[2] - range[0] + 1 > MAX_STMT) return { fail: `a followed declaration spans ${range[2] - range[0] + 1} tokens, over ${MAX_STMT}; re-derive the check` };
    if (units.length >= MAX_UNITS) return { fail: `more than ${MAX_UNITS} followed functions; re-derive the check` };
    index.set(id, units.length);
    units.push({ m: res.m, kw: res.kw, range, links: null });
    return units.length - 1;
  };
  // Level 1: the pre span's decision values, then every call site of the post span.
  const names1 = [...new Set([...preSeeds, ...postSites])];
  const r1 = resolveAll(names1.map((name) => ({ m, name })));
  const link1 = new Map();                           // name in the reducer -> index
  for (const name of names1) {
    const res = r1.get(`${m.start}\0${name}`);
    if (res.fail) return { fail: res.fail };
    if (res.builtin) continue;
    const k = place(res);
    if (typeof k !== 'number') return k;
    link1.set(name, k);
  }
  // Level 2: inside each post-span decision-value function, its own decision values (returns it owns).
  const level2 = [];
  for (const name of postDecision) if (link1.has(name)) level2.push(link1.get(name));
  const reqs2 = [], want = [];
  for (const k of level2) {
    const u = units[k], UT = u.m.T, [, open, last] = u.range;
    const L = localsIn(UT, u.kw, last);
    for (const name of decisionCalls(UT, open, last, open)) {
      if (L.has(name)) continue;
      reqs2.push({ m: u.m, name }); want.push([k, name]);
    }
  }
  const r2 = resolveAll(reqs2);
  for (const k of level2) units[k].links = new Map();
  for (const [k, name] of want) {
    const res = r2.get(`${units[k].m.start}\0${name}`);
    if (res.fail) return { fail: res.fail };
    if (res.builtin) continue;
    const j = place(res);
    if (typeof j !== 'number') return j;
    units[k].links.set(name, j);
  }
  const linked = (links) => { const num = createNumbering(); return (name) => (links && links.has(name) ? `@${links.get(name)}` : num(name)); };
  const preLinks = new Map(preSeeds.filter((n) => link1.has(n)).map((n) => [n, link1.get(n)]));
  if (preHi - first + 1 > MAX_STMT) return { fail: `the pre-check span is ${preHi - first + 1} tokens, over ${MAX_STMT}; re-derive the check` };
  const lines = [
    `helper pre ${numberedText(T, m.src, first, preHi, linked(preLinks))}`,
    `helper post ${postSites.filter((n) => link1.has(n)).map((n) => `@${link1.get(n)}`).join(' ') || 'none'}`,
  ];
  units.forEach((u, k) => lines.push(`helper @${k} ${numberedText(u.m.T, u.m.src, u.range[0], u.range[2], linked(u.links))}`));
  return { lines };
}

// ---------------------------------------------------------------------------------------------
// BYPASS MODE (check 6, 2026-11-25) — the bypass helper and every declaration that references it
// (cb-bypass-callers.js collect), each printed whole with the calls it makes around the helper written
// as links, then every function those links name. Header § BYPASS MODE has the rules.

// The expression that consumes the reference at token t: climbing out through calls, groups, indexes,
// objects and template substitutions, the contents of the first statement head met (`if(…)`,
// `while(…)`, `for(…)`), or else, in the first block met, the `,`/`;`-delimited part of its statement
// that holds the reference (a `return` value, one declarator, one expression statement). Null when no
// block holds it.
function consumingRange(T, t) {
  for (let x = t; ;) {
    const o = T.par[x];
    if (o < 0) return null;
    if (T.kind[o] === K_STMT) return [o + 1, T.mat[o] - 1];
    if (T.val(o) === '{' && T.kind[o] === K_BLOCK) {
      const st = statements(T, o).find(([a, b]) => a <= x && x <= b);
      if (!st) return null;
      const sep = (k) => T.par[k] === o && T.tt[k] === T_PUNCT && (T.val(k) === ',' || T.val(k) === ';');
      let lo = x, hi = x;
      while (lo > st[0] && !sep(lo - 1)) lo--;
      while (hi < st[1] && !sep(hi + 1)) hi++;
      return [lo, hi];
    }
    x = o;
  }
}

// Names any scope ENCLOSING token `at` may bind: for every block or function body around it, the
// locals of that whole function or block (localsIn: parameters, let/const/var/function/class names,
// catch bindings, written names). An over-approximation — a name bound anywhere in an enclosing
// function counts — so it can only make the check EMPTY, never resolve a shadowed name.
function enclosingNames(T, at) {
  const out = new Set();
  for (let b = T.par[at]; b >= 0; b = T.par[b]) {
    if (T.val(b) !== '{' || T.kind[b] !== K_BLOCK) continue;
    let lo = b;
    if (T.own[b] >= 0) lo = T.own[b];
    else if (b >= 2 && T.val(b - 1) === '=>') lo = T.val(b - 2) === ')' && T.mat[b - 2] >= 0 ? T.mat[b - 2] : b - 2;
    for (const n of localsIn(T, lo, T.mat[b])) out.add(n);
  }
  return out;
}

// Distinct plain-call names in [lo, hi], in source order, skipping `locals` and `self`. A method
// definition (`a(){…}` in a class or object literal) lexes as a call; a call is never followed by `{`,
// a method's parameter list always is, so that shape is a name, not a call.
function callNames(T, lo, hi, locals, self) {
  const out = [];
  for (let i = lo; i <= hi; i++) {
    if (!isCall(T, i)) continue;
    const close = T.mat[i + 1];
    if (close >= 0 && close + 1 < T.n && T.val(close + 1) === '{') continue;
    const n = T.val(i);
    if (n !== self && !locals.has(n) && !out.includes(n)) out.push(n);
  }
  return out;
}

function bypass(file, alen, offs) {
  const { fd, size } = openFile(file);
  const moduleAt = moduleCache(fd, size);
  const r = collect(fd, size, moduleAt, alen, offs);
  if (r.fail !== undefined) return { out: [], fails: [r.fail] };
  // The sites: each helper copy (every call in its body) and each referencing declaration (the calls
  // in the expression that consumes the helper's answer).
  const sites = [];
  for (const [name, byStart] of r.helpers) {
    for (const [start, kw] of byStart) {
      const m = moduleAt(start, 1);
      if (m.fail || m.start !== start) return { out: [], fails: [`the helper's module at ${start} could not be re-read`] };
      const range = declRange(m.T, kw);
      if (!range) return { out: [], fails: [`the helper ${name} has no body`] };
      sites.push({ line: '', m, at: range[0], range, names: callNames(m.T, range[0], range[2], localsIn(m.T, kw, range[2]), name) });
    }
  }
  for (const ref of r.refs) {
    if (ref.kind !== 'caller') { sites.push({ line: `caller ${ref.kind}` }); continue; }
    const T = ref.m.T, cr = consumingRange(T, ref.t);
    if (!cr) return { out: [], fails: [`the reference to ${T.val(ref.t)} at ${ref.m.start + T.ts[ref.t]} sits in no statement of its declaration`] };
    sites.push({ line: 'caller ', m: ref.m, at: ref.start, range: [ref.start, 0, ref.end], cr, names: callNames(T, cr[0], cr[1], localsIn(T, ref.kw, ref.end), T.val(ref.t)) });
  }
  // A site declared inside another function or block reaches a followed name through the scopes around
  // it before the module's; a name one of them may bind is not resolved (scope is not modelled), EMPTY.
  for (const x of sites) {
    if (!x.m || x.m.T.par[x.at] === -1) continue;
    const enc = enclosingNames(x.m.T, x.at);
    const hit = x.names.find((n) => enc.has(n));
    if (hit !== undefined) return { out: [], fails: [`${hit} may be bound by a scope enclosing the declaration that calls it (at ${x.m.start + x.m.T.ts[x.at]}); scope is not modelled`] };
  }
  const memo = { local: new Map(), imported: new Map() }, ropts = { agreeing: true, scoped: true };
  const res = resolveMany(fd, size, moduleAt, sites.filter((x) => x.m).flatMap((x) => x.names.map((name) => ({ m: x.m, name }))), memo, ropts);
  // k counts distinct callees in the order first followed. Identity is the callee's name AND its
  // numbered declaration: bundle copies of one function (same name, same text) are one callee, and two
  // functions whose numbered text agrees but whose names differ stay two.
  const units = [], index = new Map(), unitSrc = [];
  // Follow each name of `names` (called from module m) to its declaration and give it a unit; fills
  // `links` name -> k. Returns a fail string or undefined.
  const follow = (m, names, links, r) => {
    for (const name of names) {
      const v = r.get(`${m.start}\0${name}`);
      if (v.fail) return v.fail;
      if (v.builtin) continue;
      const range = declRange(v.m.T, v.kw);
      if (!range) return `the callee ${name} has no body`;
      if (range[2] - range[0] + 1 > MAX_STMT) return `the callee ${name} spans ${range[2] - range[0] + 1} tokens, over ${MAX_STMT}; re-derive the check`;
      const text = numberedText(v.m.T, v.m.src, range[0], range[2], createNumbering());
      const id = `${name}\0${text}`;
      if (!index.has(id)) {
        if (units.length >= MAX_UNITS) return `more than ${MAX_UNITS} followed functions; re-derive the check`;
        index.set(id, units.length); units.push(text); unitSrc.push({ m: v.m, kw: v.kw, range, name });
      }
      links.set(name, index.get(id));
    }
    return undefined;
  };
  for (const x of sites) {
    if (!x.m) continue;
    x.links = new Map();
    const f = follow(x.m, x.names, x.links, res);
    if (f !== undefined) return { out: [], fails: [f] };
  }
  const linked = (links) => { const num = createNumbering(); return (name) => (links.has(name) ? `@${links.get(name)}` : num(name)); };
  // SECOND LEVEL, for exclusions only (2026-11-25, CC 2.1.332): a callee a caller calls NEGATED (`!X(`)
  // inside the expression that consumes the helper's answer is a condition that takes the call OUT of
  // bypass (2.1.316's wrapper: `return <helper>(…)&&!<by-name test>(e.name)`). 2.1.332 moved that test's
  // disjunction into a function of its own (`aJi`, called from `qUe`), one level below what the callee
  // line prints, so widening it — WebFetch / WebSearch asking under bypass — read clean. Every plain
  // call in such a callee's body is followed too, printed as further `callee @k` lines, and the callee's
  // own line writes those calls as links. Other callees' calls stay numbered (the operator chose this
  // over following every callee two levels; reports/2026-11-25-presteer-cc-2-1-332-circuit-breakers-evidence/).
  const neg = [];
  for (const x of sites) {
    if (!x.cr) continue;
    const T = x.m.T;
    for (let i = x.cr[0]; i <= x.cr[1]; i++) {
      if (!isCall(T, i) || i === 0 || T.val(i - 1) !== '!' || !x.links.has(T.val(i))) continue;
      const k = x.links.get(T.val(i));
      if (!neg.includes(k)) neg.push(k);
    }
  }
  neg.sort((a, b) => a - b);
  for (const k of neg) {
    const u = unitSrc[k], T = u.m.T;
    const names = callNames(T, u.range[0], u.range[2], localsIn(T, u.kw, u.range[2]), u.name);
    const links = new Map();
    const f = follow(u.m, names, links, resolveMany(fd, size, moduleAt, names.map((name) => ({ m: u.m, name })), memo, ropts));
    if (f !== undefined) return { out: [], fails: [f] };
    units[k] = numberedText(T, u.m.src, u.range[0], u.range[2], linked(links));
  }
  const out = [];
  for (const x of sites) out.push(x.m ? `${x.line}${numberedText(x.m.T, x.m.src, x.range[0], x.range[2], linked(x.links))}` : x.line);
  units.forEach((text, k) => out.push(`callee @${k} ${text}`));
  return { out, fails: [] };
}

function main() {
  const [mode, file, alen, ...offs] = process.argv.slice(2);
  if (mode === '--deps') {
    process.stdout.write(Object.keys(require.cache).filter((f) => f.startsWith('/')).sort().join('\n') + '\n');
    process.exit(0);
  }
  const n = Number(alen);
  if (!['gate', 'readdeny', 'helpers', 'bypass'].includes(mode) || !file || !Number.isInteger(n) || n < 1 || !offs.length) {
    process.stderr.write('usage: cb-guards.js gate|readdeny|helpers|bypass <file> <anchor-length> <offset>... | --deps\n'); process.exit(2);
  }
  const run = { gate, readdeny, helpers, bypass }[mode];
  const { out, fails } = run(file, n, offs);
  if (fails.length) { process.stdout.write(fails.map((x) => `fail ${x}`).join('\n') + '\n'); return; }
  const seen = new Set();
  process.stdout.write(out.filter((x) => (seen.has(x) ? false : seen.add(x))).join('\n') + '\n');
}

main();
