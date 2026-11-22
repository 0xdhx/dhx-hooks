#!/usr/bin/env node
'use strict';
// scripts/lib/js-expr-bound.js — bound the whole expression that holds an anchor in minified JS,
// by LEXING FORWARD from the start of the source module, never by walking characters backward.
//
// WHY A LEXER. scripts/verify-cc-circuit-breakers.sh check 6 used to find the start of the bypass
// predicate by walking back from its anchor with paren depth and string skipping. Three shapes
// beat that walk in one day (2026-10-14): the nearest-paren cut, an outer group around the whole
// predicate, and a regex literal holding `(`. The last one is not a missing case but a limit: read
// BACKWARD, `/` cannot be told apart as division or the end of a regex literal, and a quote cannot
// be told apart as opening or closing a string. Read FORWARD from a point known to be code, both
// are decidable by the previous significant token, which is how JS tools lex. So this lexes the
// module from its first byte, then bounds the expression on the token stream.
//
// WHERE THE LEX STARTS. A Bun standalone executable stores each module's source as NUL-delimited
// ASCII (2.1.295-2.1.300: the predicate's module starts 3.3-3.7 MB before the anchor, right after a
// NUL, with `// @bun`). The lex starts after the last NUL before the anchor, or at byte 0 when there
// is none (synthetic probe fixtures). Not finding one within MAX_BACK is a failure, not a guess.
//
// THE BOUND. Climb from the anchor through the brackets that are parts of an expression — a group
// `( )`, a call's argument list, `[ ]` — while the anchor's run inside the bracket reaches the
// bracket's edges with nothing between but `,` separators: then the bracket is itself one operand
// of the enclosing expression (`!e.x&&( … )`, `h(e, … )`). The climb stops at a brace, a statement
// paren (`if(` `while(` `for(` `switch(` `catch(` `with(`), a parameter list, a template `${`, or a
// run delimited by anything stronger than `,`. At that level the cut runs between the nearest
// boundaries around the anchor's operand: `,` `;` `=>`, an assignment operator, a colon that closes
// no ternary `?`, a statement keyword (`return` `let` `case` …), a statement paren or a block brace.
// Ternaries and `??` stay inside the cut, so `c?P:!1` cannot hide `c`.
//
// BRACE KINDS. A `}` that ends an EXPRESSION — an object literal, or the body of a function or class
// expression (`let x=function(){}/1`) — is followed by division; a `}` that ends a block or a
// declaration is followed by a regex. So the lexer marks each `function` / `class` keyword as a
// declaration (it follows the end of a statement: `;`, a block brace, a statement paren, `else`,
// `do`, `export`, `default`, a label or `case` colon, or the module start) or an expression
// (anything else), and carries the mark to its body brace (2026-10-18; before, every function body
// was a block and the `/` opened a regex that swallowed what followed). A `:` closing a ternary
// `?` at its bracket level is told apart from a label, `case` or property colon, so `c?a:{}` is an
// object literal. Both agree with the TypeScript parser on the predicate's module of every
// installed build (reports/2026-10-18-cc-circuit-breakers-whole-body-evidence/lexer-oracles.log).
//
// NOT MODELLED. Automatic semicolon insertion (a minifier never emits a line break where ASI would
// fire inside an expression). A class whose `extends` clause holds a brace at the class keyword's
// own bracket level (`class extends a?{}:b{}`) takes that brace for its body.
//
// UNIT MODE (--unit <literal>, check 6 since 2026-10-18). The expression bound above must hold the
// literal, and what is printed is the whole function DECLARATION that holds the anchor (`async`
// included), its identifiers numbered by first appearance (`_0`, `_1`, …; a repeat reuses its
// number, so a consistent minifier rename reads the same and a changed binding does not; property
// names — object and class keys, method and field names — stay verbatim, a shorthand `{a}` prints
// `a:<number>`). Arrows,
// methods and function expressions in between are part of it, never the unit. It fails when no
// declaration holds the anchor, when the declaration calls `.checkPermissions` (the predicate
// inline in the permission reducer, the <= 2.1.296 shape, which check 2 already fingerprints), or
// when it spans more than MAX_UNIT tokens.
//
// OUTPUT, one line per offset, in argument order:
//   expr <normalized expression>   identifiers -> `_`; property names, keywords, literals verbatim
//   unit <normalized declaration>  (--unit) identifiers numbered; the rest verbatim
//   fail <reason>                  this hit did not bound (anchor inside a string, lex error, …)
// Exit 0 when every line was printed (each may still be `fail`), 2 on usage / IO error.
//
// Usage: node js-expr-bound.js [--unit <required literal>] <file> <anchor-length> <offset>...
//        node js-expr-bound.js --deps     every file it loads, one absolute path per line

const fs = require('fs');
const { createNumbering } = require('./ident-numbering.js');

const MAX_BACK = 32 * 1024 * 1024;   // a module start further back than this is a failure
const MAX_FWD = 16 * 1024 * 1024;    // the module must end (NUL or EOF) within this past the anchor
const MAX_UNIT = 500;                // tokens: a function declaration longer than this is no bypass helper

const KEYWORDS = new Set(('break case catch class const continue debugger default delete do else ' +
  'export extends finally for function if import in instanceof new return super switch this throw ' +
  'try typeof var void while with yield let await null true false').split(' '));
const REGEX_AFTER_KW = new Set('return typeof instanceof in new delete void throw case do else yield await extends'.split(' '));
const OBJECT_AFTER_KW = new Set('return typeof instanceof in new delete void throw case yield await extends let const var'.split(' '));
const STMT_PAREN_KW = new Set('if while for with switch catch'.split(' '));
const BOUNDARY_KW = new Set(('return throw case default yield else do let const var if while for switch ' +
  'with try catch finally break continue import export debugger').split(' '));
const ASSIGN = new Set('= += -= *= /= %= **= <<= >>= >>>= &= |= ^= &&= ||= ??='.split(' '));

// token types
const T_IDENT = 1, T_KW = 2, T_PROP = 3, T_PUNCT = 4, T_STR = 5, T_TMPL = 6, T_REGEX = 7, T_NUM = 8, T_PRIV = 9;
// bracket kinds (on the opener)
const K_GROUP = 1, K_CALL = 2, K_STMT = 3, K_PARAMS = 4, K_INDEX = 5, K_BLOCK = 6, K_OBJECT = 7, K_SUBST = 8;
const CLIMBABLE = new Set([K_GROUP, K_CALL, K_INDEX]);

const RE_WS = /(?:\s+|\/\/[^\n\r]*|\/\*[\s\S]*?\*\/)+/y;
const RE_IDENT = /(?:[A-Za-z_$\x80-\uffff]|\\u[0-9a-fA-F]{4}|\\u\{[0-9a-fA-F]+\})(?:[\w$\x80-\uffff]|\\u[0-9a-fA-F]{4}|\\u\{[0-9a-fA-F]+\})*/y;
const RE_PRIV = /#[A-Za-z_$][\w$]*/y;
const RE_NUM = /(?:0[xX][\da-fA-F_]+|0[oO][0-7_]+|0[bB][01_]+)n?|(?:\d[\d_]*(?:\.[\d_]*)?|\.\d[\d_]*)(?:[eE][+-]?\d[\d_]*)?n?/y;
const RE_STR_D = /"(?:[^"\\\n\r]|\\[\s\S])*"/y;
const RE_STR_S = /'(?:[^'\\\n\r]|\\[\s\S])*'/y;
const RE_TMPL = /(?:[^`\\$]|\\[\s\S]|\$(?!\{))*(`|\$\{)/y;    // after the opening ` or a closing }
const RE_REGEX = /\/(?:[^\/\\\[\n\r]|\\[^\n\r]|\[(?:[^\]\\\n\r]|\\[^\n\r])*\])+\/[A-Za-z]*/y;
const RE_PUNCT = />>>=|\.\.\.|===|!==|\*\*=|<<=|>>=|>>>|&&=|\|\|=|\?\?=|=>|==|!=|<=|>=|&&|\|\||\?\?|\?\.(?!\d)|\+\+|--|\+=|-=|\*=|%=|&=|\|=|\^=|\*\*|<<|>>|[{}()[\];,<>+\-*%&|^!~?:=.@]/y;

function readRegion(fd, size, off, anchorLen) {
  // Back from the anchor to the last NUL (module start), in 1 MB steps.
  let start = -1;
  const step = 1 << 20;
  for (let hi = off; hi > 0 && off - hi < MAX_BACK;) {
    const lo = Math.max(0, hi - step);
    const b = Buffer.alloc(hi - lo);
    fs.readSync(fd, b, 0, b.length, lo);
    const k = b.lastIndexOf(0);
    if (k >= 0) { start = lo + k + 1; break; }
    hi = lo;
    if (lo === 0) { start = 0; break; }
  }
  if (off === 0) start = 0;
  if (start < 0) return null;
  const end = Math.min(size, off + anchorLen + MAX_FWD);
  const b = Buffer.alloc(end - start);
  fs.readSync(fd, b, 0, b.length, start);
  const z = b.indexOf(0, off - start + anchorLen);   // the module ends at the next NUL
  return { start, complete: z >= 0 || end === size, text: b.toString('latin1', 0, z >= 0 ? z : b.length) };
}

function lex(src) {
  // Arrays grow by doubling; the predicate's module is ~1M tokens.
  let cap = 1 << 16, n = 0;
  let ts = new Int32Array(cap), te = new Int32Array(cap), tt = new Uint8Array(cap);
  let par = new Int32Array(cap), mat = new Int32Array(cap), kind = new Uint8Array(cap);
  // fx: on a `function`/`class` keyword, 1 when it starts an EXPRESSION (not a declaration); on a
  // body brace, 1 when its `}` ends that expression, so a `/` after it divides. own: on a function's
  // parameter paren and body brace, and on a class body brace, the index of its keyword (else -1).
  // tq: on a `:`, 1 when it closes a ternary `?` at the same bracket level.
  let fx = new Uint8Array(cap), own = new Int32Array(cap), tq = new Uint8Array(cap);
  const grow = () => {
    cap *= 2;
    const g = (A, C) => { const x = new C(cap); x.set(A); return x; };
    ts = g(ts, Int32Array); te = g(te, Int32Array); tt = g(tt, Uint8Array);
    par = g(par, Int32Array); mat = g(mat, Int32Array); kind = g(kind, Uint8Array);
    fx = g(fx, Uint8Array); own = g(own, Int32Array); tq = g(tq, Uint8Array);
  };
  const stack = [];          // opener token indices
  const qs = [0];            // open ternary `?` count per bracket level (qs[k]: inside stack[k-1])
  const pendClass = [];      // class keywords awaiting their body brace: { d: stack depth, k: keyword }
  const val = (i) => src.slice(ts[i], te[i]);
  let prev = -1;             // previous significant token
  const push = (s, e, t) => {
    if (n === cap) grow();
    ts[n] = s; te[n] = e; tt[n] = t; par[n] = stack.length ? stack[stack.length - 1] : -1; mat[n] = -1; kind[n] = 0;
    fx[n] = 0; own[n] = -1; tq[n] = 0;
    prev = n; return n++;
  };
  const prevIs = (t, v) => prev >= 0 && tt[prev] === t && (v === undefined || val(prev) === v);
  const regexAllowed = () => {
    if (prev < 0) return true;
    const t = tt[prev];
    if (t === T_TMPL) return kind[prev] === K_SUBST;   // `${` opens an expression
    if (t === T_KW) return REGEX_AFTER_KW.has(val(prev));
    // `of` is a contextual keyword: right after a for-of binding (`for(let k of/^\s*/.exec(u))`, 2.1.330)
    // it starts an expression, so a `/` there opens a regex. Anywhere else `of` is a plain name.
    if (t === T_IDENT && val(prev) === 'of' && par[prev] > 0 && kind[par[prev]] === K_STMT && val(par[prev] - 1) === 'for'
        && prev - 1 > par[prev]) return true;
    if (t !== T_PUNCT) return false;
    const v = val(prev);
    if (v === ')') return mat[prev] >= 0 && kind[mat[prev]] === K_STMT;
    if (v === '}') return mat[prev] >= 0 && kind[mat[prev]] === K_BLOCK && !fx[mat[prev]];
    if (v === ']' || v === '++' || v === '--') return false;
    return true;
  };
  // The `function` keyword a `(` here would open the parameter list of, or -1.
  const fnKwBefore = () => {
    if (prev < 0) return -1;
    const isFn = (j) => j >= 0 && tt[j] === T_KW && val(j) === 'function';
    const isStar = (j) => j >= 0 && tt[j] === T_PUNCT && val(j) === '*';
    if (isFn(prev)) return prev;
    if (isStar(prev) && isFn(prev - 1)) return prev - 1;
    if (tt[prev] === T_IDENT) {
      if (isFn(prev - 1)) return prev - 1;
      if (isStar(prev - 1) && isFn(prev - 2)) return prev - 2;
    }
    return -1;
  };
  // Does token p end a statement (or is p = -1, the module start), so that a `function` or `class`
  // after it is a DECLARATION? Anything else puts the keyword in an expression.
  const stmtEndsAt = (p) => {
    if (p < 0) return true;
    const t = tt[p], v = val(p);
    if (t === T_KW) return v === 'else' || v === 'do' || v === 'export' || v === 'default';
    if (t !== T_PUNCT) return true;            // an identifier or literal: only ASI can follow it
    if (v === ';') return true;
    if (v === '{') return kind[p] === K_BLOCK;
    if (v === '}') return mat[p] >= 0 && kind[mat[p]] === K_BLOCK && !fx[mat[p]];
    if (v === ')') return mat[p] >= 0 && kind[mat[p]] === K_STMT;
    if (v === ':') return !tq[p] && (par[p] < 0 || kind[par[p]] === K_BLOCK);   // label or case
    return false;
  };
  const startsExpr = (k) => {                  // k: a `function` or `class` keyword
    let p = k - 1;
    if (p >= 0 && tt[p] === T_IDENT && val(p) === 'async') p--;
    return !stmtEndsAt(p);
  };
  const parenKind = () => {
    if (prev < 0) return K_GROUP;
    const t = tt[prev], v = val(prev);
    if (t === T_TMPL && kind[prev] === K_SUBST) return K_GROUP;
    if (t === T_KW && STMT_PAREN_KW.has(v)) return K_STMT;
    if (t === T_KW && v === 'function') return K_PARAMS;
    if (t === T_PUNCT && v === '*' && prev >= 1 && tt[prev - 1] === T_KW && val(prev - 1) === 'function') return K_PARAMS;
    if (t === T_IDENT && prev >= 1) {
      const p = prev - 1;
      if (tt[p] === T_KW && val(p) === 'function') return K_PARAMS;
      if (tt[p] === T_PUNCT && val(p) === '*' && p >= 1 && tt[p - 1] === T_KW && val(p - 1) === 'function') return K_PARAMS;
    }
    if (t === T_IDENT || t === T_PROP || t === T_PRIV || t === T_STR || t === T_TMPL) return K_CALL;
    if (t === T_KW && (v === 'super' || v === 'import' || v === 'this')) return K_CALL;
    if (t === T_PUNCT && v === '?.') return K_CALL;
    if (t === T_PUNCT && (v === ')' || v === ']')) return K_CALL;
    return K_GROUP;
  };
  const braceKind = () => {
    if (prev < 0) return K_BLOCK;
    const t = tt[prev], v = val(prev);
    if (v === ':' && t === T_PUNCT && tq[prev]) return K_OBJECT;   // `c?a:{` — an operand
    if (t === T_TMPL && kind[prev] === K_SUBST) return K_OBJECT;
    if (t === T_KW) return OBJECT_AFTER_KW.has(v) ? K_OBJECT : K_BLOCK;
    if (t !== T_PUNCT) return K_BLOCK;
    if (v === ')' || v === ']' || v === '}' || v === '=>' || v === ';') return K_BLOCK;
    if (v === ':') {
      const o = stack.length ? stack[stack.length - 1] : -1;
      return (o < 0 || kind[o] === K_BLOCK) ? K_BLOCK : K_OBJECT;
    }
    return K_OBJECT;
  };
  const close = (i) => {
    const o = stack.pop(); mat[o] = i; mat[i] = o; par[i] = par[o]; qs.pop();
    while (pendClass.length && pendClass[pendClass.length - 1].d > stack.length) pendClass.pop();
  };
  const open = (i) => { stack.push(i); qs.push(0); };

  let pos = 0;
  const L = src.length;
  const fin = (err) => ({ n, ts, te, tt, par, mat, kind, fx, own, tq, val, err, open: stack.length });
  while (pos < L) {
    RE_WS.lastIndex = pos;
    if (RE_WS.exec(src)) { pos = RE_WS.lastIndex; if (pos >= L) break; }
    const c = src.charCodeAt(pos);
    let m;
    if (c === 0x22 || c === 0x27) {                       // " '
      const re = c === 0x22 ? RE_STR_D : RE_STR_S;
      re.lastIndex = pos; if (!re.exec(src)) return fin(`unterminated string at ${pos}`);
      push(pos, re.lastIndex, T_STR); pos = re.lastIndex; continue;
    }
    if (c === 0x60) {                                     // `
      RE_TMPL.lastIndex = pos + 1; m = RE_TMPL.exec(src);
      if (!m) return fin(`unterminated template at ${pos}`);
      const i = push(pos, RE_TMPL.lastIndex, T_TMPL); pos = RE_TMPL.lastIndex;
      if (m[1] === '${') { kind[i] = K_SUBST; open(i); }
      continue;
    }
    if (c === 0x7d && stack.length && kind[stack[stack.length - 1]] === K_SUBST) {   // } ending ${
      RE_TMPL.lastIndex = pos + 1; m = RE_TMPL.exec(src);
      if (!m) return fin(`unterminated template at ${pos}`);
      const i = push(pos, RE_TMPL.lastIndex, T_TMPL); close(i); pos = RE_TMPL.lastIndex;
      if (m[1] === '${') { kind[i] = K_SUBST; mat[i] = -1; open(i); }
      continue;
    }
    if (c === 0x2f && regexAllowed()) {                   // /
      RE_REGEX.lastIndex = pos; if (!RE_REGEX.exec(src)) return fin(`bad regex literal at ${pos}`);
      push(pos, RE_REGEX.lastIndex, T_REGEX); pos = RE_REGEX.lastIndex; continue;
    }
    if (c === 0x2f) {
      const e = src.charCodeAt(pos + 1) === 0x3d ? pos + 2 : pos + 1;
      push(pos, e, T_PUNCT); pos = e; continue;
    }
    if ((c >= 0x30 && c <= 0x39) || (c === 0x2e && src.charCodeAt(pos + 1) >= 0x30 && src.charCodeAt(pos + 1) <= 0x39)) {
      RE_NUM.lastIndex = pos; if (!RE_NUM.exec(src)) return fin(`bad number at ${pos}`);
      push(pos, RE_NUM.lastIndex, T_NUM); pos = RE_NUM.lastIndex; continue;
    }
    if (c === 0x23) {
      RE_PRIV.lastIndex = pos; if (!RE_PRIV.exec(src)) return fin(`bad character # at ${pos}`);
      push(pos, RE_PRIV.lastIndex, T_PRIV); pos = RE_PRIV.lastIndex; continue;
    }
    RE_IDENT.lastIndex = pos;
    if (RE_IDENT.exec(src)) {
      const e = RE_IDENT.lastIndex, w = src.slice(pos, e);
      const afterDot = prev >= 0 && tt[prev] === T_PUNCT && (val(prev) === '.' || val(prev) === '?.');
      const i = push(pos, e, afterDot ? T_PROP : (KEYWORDS.has(w) ? T_KW : T_IDENT)); pos = e;
      if (tt[i] === T_KW && (w === 'function' || w === 'class')) {
        fx[i] = startsExpr(i) ? 1 : 0;
        if (w === 'class') pendClass.push({ d: stack.length, k: i });
      }
      continue;
    }
    RE_PUNCT.lastIndex = pos;
    if (!RE_PUNCT.exec(src)) return fin(`unexpected character ${JSON.stringify(src[pos])} at ${pos}`);
    const e = RE_PUNCT.lastIndex, v = src.slice(pos, e);
    // `class` used as a property key or shorthand is not a class: drop it at the next token.
    if (pendClass.length && pendClass[pendClass.length - 1].k === prev && !(v === '{' || v === '['))
      pendClass.pop();
    if (v === '(' || v === '[' || v === '{') {
      let k, ow = -1;
      if (v === '(') {
        k = parenKind();
        if (k === K_PARAMS) ow = fnKwBefore();
        // `function(` in statement position with no name is no declaration (only `export default
        // function(` may omit it): it is a member NAMED `function` — a class method, `get` /
        // `static` / `async` included. Take it as a property name and the paren as a call's.
        if (ow >= 0 && ow === prev && !fx[ow]) {
          let q = ow - 1;
          if (q >= 0 && tt[q] === T_IDENT && val(q) === 'async') q--;
          if (!(q >= 0 && tt[q] === T_KW && val(q) === 'default')) { tt[ow] = T_PROP; k = K_CALL; ow = -1; }
        }
      } else if (v === '[') k = K_INDEX;
      else if (prev >= 0 && tt[prev] === T_PUNCT && val(prev) === ')' && mat[prev] >= 0 && kind[mat[prev]] === K_PARAMS) {
        k = K_BLOCK; ow = own[mat[prev]];                         // a function body
      } else if (pendClass.length && pendClass[pendClass.length - 1].d === stack.length) {
        k = K_BLOCK; ow = pendClass.pop().k;                      // a class body
      } else k = braceKind();
      const i = push(pos, e, T_PUNCT); kind[i] = k; own[i] = ow;
      if (v === '{' && ow >= 0) fx[i] = fx[ow];
      open(i);
    } else if (v === ')' || v === ']' || v === '}') {
      if (!stack.length) return fin(`unbalanced ${v} at ${pos}`);
      const o = stack[stack.length - 1], ov = val(o);
      if ((v === ')') !== (ov === '(') || (v === ']') !== (ov === '[') || (v === '}') !== (ov === '{'))
        return fin(`mismatched ${v} at ${pos} (opened ${ov} at ${ts[o]})`);
      close(push(pos, e, T_PUNCT));
    } else {
      const i = push(pos, e, T_PUNCT), q = qs.length - 1;
      if (v === '?') qs[q]++;
      else if (v === ':' && qs[q] > 0) { qs[q]--; tq[i] = 1; }
    }
    pos = e;
  }
  return fin(null);
}

// The tokens directly inside opener o (o = -1: the module's top level), in order, between its
// edges. A nested bracket contributes its opener and its closer, both with parent o.
function children(T, o) {
  const out = [];
  const from = o < 0 ? 0 : o + 1, to = o < 0 ? T.n : T.mat[o];
  if (to < 0) return null;                       // the opener never closed inside the read region
  for (let i = from; i < to; i++) if (T.par[i] === o) out.push(i);
  return out;
}

function isBoundary(T, i) {
  const t = T.tt[i];
  if (t === T_KW) return BOUNDARY_KW.has(T.val(i));
  if (t !== T_PUNCT) return false;
  const v = T.val(i);
  if (v === ',' || v === ';' || v === '=>' || ASSIGN.has(v)) return true;
  // A statement paren or a block brace delimits; its interior is a different level.
  const o = T.mat[i] >= 0 && (v === ')' || v === '}') ? T.mat[i] : i;
  return (v === '(' || v === ')' || v === '{' || v === '}') && (T.kind[o] === K_STMT || T.kind[o] === K_BLOCK);
}

// Segment of level o around its direct child `atom`: [first, last] child indices (token
// indices) plus what delimits each side ('edge', ',' or 'other').
function segment(T, o, atom) {
  const kids = children(T, o);
  if (!kids) return null;
  let segStart = 0, startBy = 'edge', q = 0, at = -1;
  for (let k = 0; k < kids.length; k++) {
    const i = kids[k];
    if (i === atom) { at = k; break; }
    const v = T.tt[i] === T_PUNCT ? T.val(i) : '';
    if (v === '?') { q++; continue; }
    if (v === ':' && q > 0) { q--; continue; }
    if (v === ':' || isBoundary(T, i)) { segStart = k + 1; startBy = v === ',' ? ',' : 'other'; q = 0; }
  }
  if (at < 0) return null;
  let segEnd = kids.length - 1, endBy = 'edge';
  for (let k = at + 1; k < kids.length; k++) {
    const i = kids[k];
    const v = T.tt[i] === T_PUNCT ? T.val(i) : '';
    if (v === '?') { q++; continue; }
    if (v === ':' && q > 0) { q--; continue; }
    if (v === ':' || isBoundary(T, i)) { segEnd = k - 1; endBy = v === ',' ? ',' : 'other'; break; }
  }
  if (segStart > at || segEnd < at) return null;
  // A nested bracket's closer is a child too: the cut ends at the last child's own last token.
  return { first: kids[segStart], last: kids[segEnd], startBy, endBy };
}

function bound(src, aStart, aEnd, complete, unit) {
  // The whole module must lex, end to end, with every bracket closed. A mis-lexed string or
  // regex literal anywhere flips what follows and almost always leaves a bracket open or
  // mismatched; demanding a clean module turns that into a failed hit instead of a wrong cut.
  if (!complete) return { fail: 'the module does not end within the read region' };
  const T = lex(src);
  if (T.err) return { fail: `lex: ${T.err}` };
  if (T.open) return { fail: `lex: ${T.open} bracket(s) still open at the module end` };
  let a = -1;
  for (let lo = 0, hi = T.n - 1; lo <= hi;) {       // the token that starts exactly at the anchor
    const mid = (lo + hi) >> 1;
    if (T.ts[mid] < aStart) lo = mid + 1; else if (T.ts[mid] > aStart) hi = mid - 1; else { a = mid; break; }
  }
  if (a < 0) return { fail: 'anchor is not at a token start (inside a string, comment, regex or template)' };
  let z = a; while (z < T.n && T.te[z] < aEnd) z++;
  if (z >= T.n || T.te[z] !== aEnd) return { fail: 'anchor does not end at a token end' };
  for (let i = a; i <= z; i++) if (T.par[i] !== T.par[a]) return { fail: 'anchor spans a bracket edge' };
  let o = T.par[a], atom = a, seg;
  for (;;) {
    seg = segment(T, o, atom);
    if (!seg) return { fail: 'the anchor level did not close inside the read region' };
    if (o >= 0 && CLIMBABLE.has(T.kind[o]) && seg.startBy !== 'other' && seg.endBy !== 'other') {
      atom = o; o = T.par[o]; continue;
    }
    break;
  }
  const first = seg.first, last = T.mat[seg.last] >= 0 && T.mat[seg.last] > seg.last ? T.mat[seg.last] : seg.last;
  const expr = text(T, src, first, last, () => '_');
  if (!unit) return { expr };
  // UNIT MODE: the expression must hold the required literal, and the fingerprint is the whole
  // function DECLARATION that holds the anchor — the nearest enclosing `function` keyword in
  // statement position, through any arrow, method or function expression in between — so a
  // statement beside the expression, a callback or IIFE around it, and every operator the climb
  // stops at (`,` `=` `${` an object literal) are inside it. Identifiers are numbered by first
  // appearance within the unit (scripts/lib/ident-numbering.js), not erased.
  if (!expr.includes(unit.require)) return { fail: `the cut holds no ${unit.require}` };
  return declUnit(T, src, a);
}

// The whole function DECLARATION holding token a, identifiers numbered: `{ unit, name, kw, end }`
// (name: the declared identifier; kw..end: its token span), or `{ fail }`. Shared by --unit above
// and scripts/lib/cb-readers.js (check 7), so both fingerprint a declaration the same way.
// `limit` bounds its token span: MAX_UNIT for a helper or reader; scripts/lib/cb-bypass-callers.js
// passes a wider one, since a caller of the helper is any function that consults it.
function declUnit(T, src, a, limit = { max: MAX_UNIT, what: "the predicate's", role: 'a bypass helper' }) {
  let f = T.par[a];
  while (f >= 0 && !(T.own[f] >= 0 && T.val(f) === '{' && T.val(T.own[f]) === 'function' && !T.fx[T.own[f]])) f = T.par[f];
  if (f < 0) return { fail: 'the predicate sits in no function declaration' };
  const kw = T.own[f], end = T.mat[f];
  const start = kw > 0 && T.tt[kw - 1] === T_IDENT && T.val(kw - 1) === 'async' ? kw - 1 : kw;
  for (let i = start; i <= end; i++) {
    if (T.tt[i] === T_PROP && T.val(i) === 'checkPermissions')
      return { fail: 'the predicate sits inline in the permission reducer (its function declaration calls .checkPermissions); the whole-body cut needs the helper shape (2.1.300+), re-derive the unit' };
  }
  if (end - start + 1 > limit.max)
    return { fail: `${limit.what} function declaration spans ${end - start + 1} tokens, over the ${limit.max} ${limit.role} may take; re-derive the unit` };
  return { unit: numberedText(T, src, start, end, createNumbering()), name: T.tt[kw + 1] === T_IDENT ? T.val(kw + 1) : '', kw, end };
}

// Tokens first..last as text with every identifier numbered through `num` (an ident-numbering.js
// numbering), property NAMES kept verbatim. declUnit's own rendering; exported so the reducer-gate and
// read-judge checks (scripts/lib/cb-reducer-gate.js, cb-read-judge.js) render a statement or a call
// the same way, and can share one numbering across several lines.
function numberedText(T, src, first, last, num) {
  // A property NAME — an object literal's or a class body's key, method or field name, and the
  // `get` / `set` / `async` / `static` before one — is kept verbatim, as a `.name` is: the
  // minifier keeps those names, and numbering them would read `{a(){…}}` and `{b(){…}}`, or two
  // class methods with their names swapped, as the same code. A shorthand `{a}` is a key AND a
  // binding, so it prints as `a:<number>`.
  const MODIFIER = new Set(['get', 'set', 'async', 'static']);
  const v = (k) => (k >= 0 && k < T.n ? T.val(k) : '');
  const nameStartsAt = (k, o, inClass) => {
    while (k > o && ((T.tt[k] === T_IDENT && MODIFIER.has(T.val(k))) || (T.tt[k] === T_PUNCT && T.val(k) === '*'))) k--;
    const w = v(k);
    return k === o || w === ',' || (inClass && (w === ';' || (w === '}' && T.par[k] === o)));
  };
  const nameKind = (i) => {            // 'key' | 'short' | '' for an identifier token i
    const o = T.par[i];
    if (o < 0 || T.val(o) !== '{') return '';
    const inObj = T.kind[o] === K_OBJECT, inClass = T.own[o] >= 0 && T.val(T.own[o]) === 'class';
    if (!inObj && !inClass) return '';
    const nx = v(i + 1);
    if (MODIFIER.has(T.val(i)) && i + 1 < T.n && T.par[i + 1] === o
        && (T.tt[i + 1] === T_IDENT || T.tt[i + 1] === T_KW || T.tt[i + 1] === T_STR || T.tt[i + 1] === T_NUM || nx === '[' || nx === '*' || T.tt[i + 1] === T_PRIV)
        && nameStartsAt(i - 1, o, inClass)) return 'key';
    if (!nameStartsAt(i - 1, o, inClass)) return '';
    if (nx === '(' || (nx === ':' && !T.tq[i + 1] && inObj)) return 'key';
    if (inClass && (nx === '=' || nx === ';' || nx === '}')) return 'key';
    if (inObj && (nx === ',' || nx === '}' || nx === '=')) return 'short';
    return '';
  };
  return text(T, src, first, last, (name, i) => {
    const k = nameKind(i);
    return k === 'key' ? name : k === 'short' ? `${name}:${num(name)}` : num(name);
  });
}

// Tokens first..last as text: the source between tokens kept but for line breaks, identifiers
// replaced by ident(name, token index), everything else verbatim.
function text(T, src, first, last, ident) {
  let out = '';
  for (let i = first; i <= last; i++) {
    if (i > first) out += src.slice(T.te[i - 1], T.ts[i]).replace(/[\r\n]/g, '');
    out += T.tt[i] === T_IDENT ? ident(T.val(i), i) : T.val(i);
  }
  return out;
}

function main() {
  let args = process.argv.slice(2), unit = null;
  if (args[0] === '--deps') {   // every file this extractor loads, for the caller's cache key
    process.stdout.write(Object.keys(require.cache).filter((f) => f.startsWith('/')).sort().join('\n') + '\n');
    process.exit(0);
  }
  if (args[0] === '--unit') { unit = { require: args[1] || '' }; args = args.slice(2); }
  const [file, alen, ...offs] = args;
  const anchorLen = Number(alen);
  if (!file || !Number.isInteger(anchorLen) || anchorLen < 1 || !offs.length || (unit && !unit.require)) {
    process.stderr.write('usage: js-expr-bound.js [--unit <required literal>] <file> <anchor-length> <offset>... | --deps\n'); process.exit(2);
  }
  let fd, size;
  try { fd = fs.openSync(file, 'r'); size = fs.fstatSync(fd).size; } catch (e) {
    process.stderr.write(`js-expr-bound: ${e.message}\n`); process.exit(2);
  }
  const lines = [];
  for (const s of offs) {
    const off = Number(s);
    if (!Number.isInteger(off) || off < 0 || off + anchorLen > size) { lines.push(`fail bad offset ${s}`); continue; }
    const r = readRegion(fd, size, off, anchorLen);
    if (!r) { lines.push('fail no module start (NUL) within reach'); continue; }
    const b = bound(r.text, off - r.start, off - r.start + anchorLen, r.complete, unit);
    lines.push(b.fail !== undefined ? `fail ${b.fail}` : unit ? `unit ${b.unit}` : `expr ${b.expr}`);
  }
  process.stdout.write(lines.join('\n') + '\n');
}

if (require.main === module) main();
else module.exports = { lex, bound, declUnit, numberedText, readRegion, T_IDENT, T_KW, T_PROP, T_PUNCT, T_STR, T_TMPL, K_STMT, K_BLOCK, K_CALL, K_PARAMS };
