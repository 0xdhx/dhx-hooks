#!/usr/bin/env node
'use strict';
// scripts/lib/cc-region-literals.js — what the Claude Code code regions that
// dhx/dhx-agent-leak-check.sh's live_background_work depends on say, read from the installed binary.
//
// WHY. The leak check's interim-notification rule matches CC's <note> wording, and its launch and
// notification rules read structured fields CC builds beside that wording. A CC release that
// rewords the note, renames a notification tag, adds a launch kind or moves the origin marker
// changes nothing the hook can see, so it misreads in silence. This prints what those regions say;
// scripts/verify-cc-leak-check-wording.sh compares it with the pinned set, so a reworded, ADDED or
// removed line reds (a presence list never sees an addition beside the old wording).
//
// A REGION is the innermost function around an anchor literal — its parameter list and body; a
// declaration, an expression, a method or an arrow. Anchors are CC's own text, never minified names,
// which change per build. The other anchors of a region must sit inside it, or that site fails.
// Per region it prints:
//   - `lit`: every string and template literal (a template's substitutions print as `${}`);
//   - `field`: each structural field the hook reads, present as a token of the region;
//   - `const`: each required module-level string constant the region names, in its own module or
//     one it imports from (Bun stores each chunk as an ES module). The XML tag names
//     (`note`, `task-id`, `status`, `task-notification`) are module constants the builder and the
//     serializer interpolate (`<${u1}>` with `u1="note"`), so a renamed tag leaves the region's
//     literals unchanged; requiring the region to name a constant OF THAT VALUE makes it a drift.
//     Values only: resolving every name instead would pull in unrelated top-level constants that
//     share a minified name with a local (2.1.312's builder has a parameter `w`, and the module a
//     `w="artifact-room-view"`), a collision that moves every build.
//   - a followed callee, pinned as a region of its own: the call in the region whose object
//     argument holds all the named keys, resolved to the one top-level `function <name>(` of its
//     module or of the module that exports it. The notification builder hands its XML to such a serializer.
// An INVENTORY lists every site of its anchor in code, in every bundle copy: the bracket (an object
// literal, a group) holding it with the five significant tokens before it, identifiers erased to `_`, and the code
// of the function around it (at top level, of that declarator alone), as a fingerprint (below). The origin
// marker the hook reads is built or rewritten at four sites per copy, so one changed site reds
// while another identical one stays. A new route that builds the marker without the anchor is
// not seen.
//
// A FINGERPRINT is the sha256 of a function's token stream with identifiers numbered by first
// appearance (scripts/lib/ident-numbering.js: a consistent minifier rename reads the same, a
// changed binding does not), object keys and other property names verbatim, and build-hashed
// chunk paths erased.
//
// The binary holds the bundle more than once, and a length-prefixed string pool beside it: every
// hit is lexed from its module start (scripts/lib/js-expr-bound.js, forward from the last NUL), a
// hit that does not lex as code is counted in `notsrc`, and sites whose text is identical are one
// site. An inventory keeps each copy's list and prints it once when every copy agrees, every
// distinct list otherwise. Build-hashed chunk import paths ("/$bunfs/root/chunk-*.js") are dropped:
// they are renamed every build and say nothing about wording.
//
// OUTPUT, one line each, per region and inventory in table order (sorted within each):
//   region <name> reads=<launch|notification> sites=<n> notsrc=<n>
//                                           informational, never compared: what the hook reads there
//   lit <name> <json>                       one literal of the region
//   field <name> <field> [ABSENT]           a structural field the hook reads
//   const <name> <json value> [ABSENT]      a required module-level string constant
//   code <name> <fingerprint>/<tokens>      the region's code (regions with `code: true`)
//   site <name> <json rendering> <fingerprint>/<tokens>   one inventory site
//   empty <name> <reason>                   nothing extracted — never a pass
// Exit 0 when everything printed (an `empty` or ABSENT line included), 2 on usage / IO error.
//
// Usage: node cc-region-literals.js <binary>
//        node cc-region-literals.js --deps   every file it loads, one absolute path per line

const fs = require('fs');
const crypto = require('crypto');
const { lex, readRegion, T_IDENT, T_KW, T_PROP, T_PUNCT, T_STR } = require('./js-expr-bound.js');
const { createNumbering } = require('./ident-numbering.js');
const T_TMPL = 6, K_CALL = 2, K_PARAMS = 4, K_BLOCK = 6, K_OBJECT = 7, K_SUBST = 8;   // js-expr-bound.js kinds

const REGIONS = [
  { name: 'bash-background-renderer', reads: 'launch',
    anchors: ['Command was manually backgrounded by user with ID: ${', 'Output is being written to: ${'],
    fields: ['backgroundTaskId'] },
  { name: 'agent-notification-builder', reads: 'notification',
    anchors: ['A task-notification fires each time this agent', 'is waiting on its own background work'],
    consts: ['note'],
    follow: { name: 'notification-serializer', reads: 'notification', keys: ['taskId', 'status', 'body'],
              consts: ['task-notification', 'task-id', 'status'] } },
  { name: 'async-agent-launch-result', reads: 'launch',
    anchors: ['Async agent launched successfully.'],
    fields: ['async_launched', 'agentId'] },
  // 2.1.332 moved `Resuming agent ${…}` into a one-line helper outside the SendMessage call, so the
  // region is found from a resume-path literal that stays in the function that sets resumedAgentId.
  { name: 'sendmessage-resume', reads: 'launch',
    anchors: [' is already being resumed, so this message was not delivered.', 'resumedAgentId'],
    fields: ['resumedAgentId'] },
];
const INVENTORIES = [
  { name: 'origin-session-task', reads: 'notification', anchor: 'producer:"session-task"' },
  // the merge that hands a queued notification's origin to its transcript row (2.1.312: `{kind}`
  // when the queued command has none, then its runId)
  { name: 'origin-merge', reads: 'notification', anchor: '==="task-notification"?{kind:"task-notification"}:void 0',
    callers: true },
];
// Code sites that set or read a field the hook's launch rules read, counted over the distinct
// module texts (identical bundle copies count once; a copy that differs adds its own sites): a
// producer that stops setting its field lowers the count (a one-for-one replacement does not).
const COUNTS = [
  { name: 'field-sites', reads: 'launch', anchors: ['backgroundTaskId:', 'status:"async_launched"', 'resumedAgentId:'] },
];
const DROP = /^"\/\$bunfs\/root\/chunk-[A-Za-z0-9]+\.js"$/;
const CONTEXT = 5;   // significant tokens printed before an inventory site's object

// Offsets of every needle, from ONE pass over the binary per batch: a needle already scanned is
// answered from the cache (the binary is ~470 MB; a pass per needle was most of the run time).
function makeScanner(fd, size) {
  const cache = new Map();
  const scan = (needles) => {
    const todo = [...new Set(needles)].filter((x) => !cache.has(x)).map((x) => [x, Buffer.from(x, 'latin1'), []]);
    if (!todo.length) return;
    const CH = 64 << 20, pad = Math.max(...todo.map((t) => t[1].length));
    const b = Buffer.alloc(CH + pad);
    for (let pos = 0; pos < size; pos += CH) {
      const len = fs.readSync(fd, b, 0, Math.min(CH + pad - 1, size - pos), pos);
      for (const [, n, out] of todo)
        for (let i = b.indexOf(n, 0); i >= 0 && i + n.length <= len; i = b.indexOf(n, i + 1)) if (i < CH) out.push(pos + i);
    }
    for (const [x, , out] of todo) cache.set(x, out);
  };
  return { scan, get: (x) => { scan([x]); return cache.get(x); } };
}

// The module (NUL-bounded chunk) holding byte off, read once; lexed on first use.
function segmentAt(fd, size, off, len, modules) {
  let m = modules.find((x) => off >= x.start && off < x.start + x.text.length);
  if (!m) {
    const r = readRegion(fd, size, off, len);
    if (!r) return null;
    m = { start: r.start, text: r.text, Lx: null, consts: null, imports: null, exports: null };
    Object.defineProperty(m, 'L', { get() { return this.Lx || (this.Lx = lex(this.text)); } });
    modules.push(m);
  }
  return m;
}
function moduleAt(fd, size, off, len, modules) {
  const m = segmentAt(fd, size, off, len, modules);
  return m && !m.L.err ? m : null;
}

// The names module m lists in `export{…}` (an `x as y` exports y; only unrenamed exports count).
function moduleExports(m) {
  if (m.exports) return m.exports;
  const set = new Set();
  for (const x of m.text.matchAll(/export\{([^}]*)\}/g))
    for (const p of x[1].split(',')) { const [loc, as] = p.trim().split(/\s+as\s+/); if (!as && loc) set.add(loc); }
  return (m.exports = set);
}

function tokenAt(L, rel) {   // the token whose span holds byte rel, or -1
  let lo = 0, hi = L.n - 1, a = -1;
  while (lo <= hi) { const mid = (lo + hi) >> 1; if (L.ts[mid] <= rel) { a = mid; lo = mid + 1; } else hi = mid - 1; }
  return a >= 0 && L.te[a] > rel ? a : -1;
}

// The innermost function around token a: [first token of its parameters, closing brace of its body].
function enclosingFunction(L, a) {
  for (let o = L.par[a]; o >= 0; o = L.par[o]) {
    if (L.val(o) !== '{' || L.kind[o] !== K_BLOCK || o < 1 || L.mat[o] < 0) continue;
    const p = o - 1, pv = L.val(p);
    if (L.tt[p] !== T_PUNCT) continue;
    if (pv === ')' && L.mat[p] >= 0 && (L.kind[L.mat[p]] === K_PARAMS || L.kind[L.mat[p]] === K_CALL))
      return [L.mat[p], L.mat[o]];
    if (pv === '=>') {
      const q = p - 1;
      return [q >= 0 && L.val(q) === ')' && L.mat[q] >= 0 ? L.mat[q] : q, L.mat[o]];
    }
  }
  return null;
}

// An identifier that is an object-literal key (`{kind:…}`): a property name, which the minifier
// never renames, so it prints verbatim. A shorthand `{a}` is a binding and stays an identifier.
function isKey(L, i) {
  return L.val(i + 1) === ':' && L.par[i] >= 0 && L.kind[L.par[i]] === K_OBJECT && !L.tq[i + 1];
}

function fingerprint(L, from, to) {
  const num = createNumbering(), parts = [];
  for (let i = from; i <= to; i++) {
    const v = L.val(i);
    parts.push(L.tt[i] === T_IDENT && !isKey(L, i) ? num(v) : L.tt[i] === T_STR && DROP.test(v) ? '"chunk"' : v);
  }
  return crypto.createHash('sha256').update(parts.join(' ')).digest('hex').slice(0, 16) + '/' + (to - from + 1);
}

// Module-level `name = "string"` bindings: value -> Set(names). Top level only (par -1).
function moduleConsts(m) {
  if (m.consts) return m.consts;
  const L = m.L, map = new Map();
  for (let i = 0; i + 3 < L.n; i++) {
    if (L.tt[i] !== T_IDENT || L.par[i] !== -1 || L.val(i + 1) !== '=' || L.tt[i + 2] !== T_STR) continue;
    const nx = L.val(i + 3);
    if (nx !== ',' && nx !== ';') continue;
    const v = L.val(i + 2).slice(1, -1);
    if (!map.has(v)) map.set(v, new Set());
    map.get(v).add(L.val(i));
  }
  return (m.consts = map);
}

// A Bun executable stores each chunk as its own ES module; a chunk names another chunk's top-level
// bindings through `import{a,b as c}from"/$bunfs/root/chunk-….js"`, and the owner lists them in
// `export{…}`. local name -> imported name, for module m.
function moduleImports(m) {
  if (m.imports) return m.imports;
  const map = new Map();
  for (const x of m.text.matchAll(/import\{([^}]*)\}from"[^"]*"/g))
    for (const part of x[1].split(',')) {
      const [imp, loc] = part.trim().split(/\s+as\s+/);
      if (imp) map.set(loc || imp, imp);
    }
  return (m.imports = map);
}

// Every module of the binary that exports `name` and declares `needle` at its top level.
function ownersOf(fd, size, modules, scanner, needle, name) {
  const out = [];
  for (const off of scanner.get(needle)) {
    const m = segmentAt(fd, size, off, needle.length, modules);
    if (!m || !moduleExports(m).has(name) || m.L.err) continue;   // export list first: lex only an owner
    const a = tokenAt(m.L, off - m.start);
    if (a >= 0 && m.L.ts[a] === off - m.start && m.L.par[a] === -1) out.push({ m, a });
  }
  return out;
}

const IDCH = /[A-Za-z0-9_$]/;
// Does the region name a module-level string constant whose value is v — its own module's, or one
// it imports: `<name>="v"` at the top level of a module that exports <name>? Found from the value
// side (`="v"`, one needle per value, scanned with the anchors), then the name read back.
function namesConst(fd, size, modules, scanner, m, idents, v) {
  const own = moduleConsts(m).get(v);
  if (own && [...idents].some((id) => own.has(id))) return true;
  const imports = moduleImports(m), wanted = new Set([...idents].map((id) => imports.get(id)).filter(Boolean));
  const needle = `=${JSON.stringify(v)}`;
  for (const off of scanner.get(needle)) {
    const o = segmentAt(fd, size, off, needle.length, modules);
    if (!o) continue;
    let k = off - o.start;
    while (k > 0 && IDCH.test(o.text[k - 1])) k--;
    const name = o.text.slice(k, off - o.start);
    if (!wanted.has(name) || !moduleExports(o).has(name) || o.L.err) continue;
    const a = tokenAt(o.L, k);
    if (a >= 0 && o.L.ts[a] === k && o.L.par[a] === -1 && o.L.val(a + 1) === '=') return true;
  }
  return false;
}

// Add the lit / field / const / code lines of the function spanning tokens [from, to] of module m.
function readFunction(fd, size, modules, scanner, m, from, to, spec, acc) {
  const L = m.L, idents = new Set();
  for (let i = from; i <= to; i++) {
    const t = L.tt[i], v = L.val(i);
    if (t === T_STR) { if (!DROP.test(v)) acc.lits.add(v); }
    else if (t === T_TMPL && v[0] === '`') {
      let s = v;
      for (let j = i; L.kind[j] === K_SUBST && L.mat[j] >= 0;) { j = L.mat[j]; s += L.val(j); }
      acc.lits.add(s);
    }
    const bare = t === T_STR ? v.slice(1, -1) : v;
    if ((spec.fields || []).includes(bare)) acc.fields.add(bare);
    if (t === T_IDENT) idents.add(v);
  }
  for (const c of spec.consts || []) if (namesConst(fd, size, modules, scanner, m, idents, c)) acc.consts.add(c);
  if (spec.code) acc.code.add(fingerprint(L, from, to));
}

// The callee of the call in [from, to] whose object argument holds every key, resolved to the one
// top-level `function <name>(` of its own module or of the module it imports <name> from.
function followCall(fd, size, modules, scanner, m, from, to, keys) {
  const L = m.L, names = new Set();
  for (let i = from; i + 2 <= to; i++) {
    if (L.tt[i] !== T_IDENT || L.val(i + 1) !== '(' || L.val(i + 2) !== '{' || L.kind[i + 2] !== K_OBJECT) continue;
    const o = i + 2, have = new Set();
    for (let j = o + 1; j < L.mat[o]; j++)
      if (L.par[j] === o && (L.tt[j] === T_IDENT || L.tt[j] === T_PROP || L.tt[j] === T_KW) && L.val(j + 1) === ':') have.add(L.val(j));
    if (keys.every((k) => have.has(k))) names.add(L.val(i));
  }
  if (names.size !== 1) return { fail: `${names.size} calls with keys ${keys.join(',')}` };
  const local = [...names][0], imp = moduleImports(m).get(local) || local;
  const found = new Map();
  const consider = (mm, k) => {   // k: the `function` keyword token
    if (mm.L.val(k + 1) !== imp || mm.L.val(k + 2) !== '(' || mm.L.kind[k + 2] !== K_PARAMS) return;
    const b = mm.L.mat[k + 2] + 1;
    if (mm.L.val(b) !== '{' || mm.L.mat[b] < 0) return;
    const span = [k + 2, mm.L.mat[b]], text = mm.text.slice(mm.L.ts[span[0]], mm.L.te[span[1]]);
    if (!found.has(text)) found.set(text, { m: mm, span });
  };
  if (moduleImports(m).has(local)) for (const o of ownersOf(fd, size, modules, scanner, `function ${imp}(`, imp)) consider(o.m, o.a);
  else for (let k = 0; k + 2 < L.n; k++) if (L.tt[k] === T_KW && L.val(k) === 'function' && L.par[k] === -1) consider(m, k);
  return found.size === 1 ? [...found.values()][0] : { fail: `${found.size} distinct declarations of the callee` };
}

const newAcc = () => ({ lits: new Set(), fields: new Set(), consts: new Set(), code: new Set() });

function emit(name, spec, acc, sites, notsrc, fails) {
  const out = [`region ${name} reads=${spec.reads} sites=${sites} notsrc=${notsrc}`];
  if (!sites) out.push(`empty ${name} ${fails[0] || 'no site found'}`);
  else if (fails.length) out.push(`empty ${name} ${fails[0]}`);   // a site that would not bound is never skipped
  for (const f of spec.fields || []) out.push(acc.fields.has(f) ? `field ${name} ${f}` : `field ${name} ${f} ABSENT`);
  for (const c of spec.consts || []) out.push(`const ${name} ${JSON.stringify(c)}${acc.consts.has(c) ? '' : ' ABSENT'}`);
  for (const c of [...acc.code].sort()) out.push(`code ${name} ${c}`);
  for (const l of [...acc.lits].sort()) out.push(`lit ${name} ${JSON.stringify(l)}`);
  return out;
}

function region(fd, size, R, modules, scanner) {
  const acc = newAcc(), facc = newAcc();
  const texts = new Set(), ftexts = new Set(), fails = [], ffails = [];
  let notsrc = 0;
  const hits = scanner.get(R.anchors[0]);
  if (!hits.length) fails.push(`first anchor ${JSON.stringify(R.anchors[0])} not found`);
  for (const off of hits) {
    const m = moduleAt(fd, size, off, R.anchors[0].length, modules);
    const a = m ? tokenAt(m.L, off - m.start) : -1;
    if (a < 0 || (m.L.tt[a] !== T_STR && m.L.tt[a] !== T_TMPL)) { notsrc++; continue; }
    const fn = enclosingFunction(m.L, a);
    if (!fn) { fails.push(`no enclosing function at byte ${off}`); continue; }
    const text = m.text.slice(m.L.ts[fn[0]], m.L.te[fn[1]]);
    const miss = R.anchors.slice(1).find((x) => !text.includes(x));
    if (miss !== undefined) { fails.push(`anchor ${JSON.stringify(miss)} outside the region at byte ${off}`); continue; }
    if (texts.has(text)) continue;
    texts.add(text);
    readFunction(fd, size, modules, scanner, m, fn[0], fn[1], R, acc);
    if (R.follow) {
      const f = followCall(fd, size, modules, scanner, m, fn[0], fn[1], R.follow.keys);
      if (f.fail) { ffails.push(`${f.fail} in ${R.name} at byte ${off}`); continue; }
      const ft = f.m.text.slice(f.m.L.ts[f.span[0]], f.m.L.te[f.span[1]]);
      if (!ftexts.has(ft)) { ftexts.add(ft); readFunction(fd, size, modules, scanner, f.m, f.span[0], f.span[1], R.follow, facc); }
    }
  }
  const out = emit(R.name, R, acc, texts.size, notsrc, fails);
  if (R.follow) {
    if (!texts.size && !ffails.length) ffails.push(`${R.name} has no site to follow from`);
    out.push(...emit(R.follow.name, R.follow, facc, ftexts.size, 0, ffails));
  }
  return out;
}

function renderAt(L, from, to) {   // tokens [from, to], identifiers erased, object keys kept
  const parts = [];
  for (let i = from; i <= to; i++) {
    const v = L.tt[i] === T_IDENT && !isKey(L, i) ? '_' : L.val(i), prev = parts.length ? parts[parts.length - 1] : '';
    parts.push(/[\w$]$/.test(prev) && /^[\w$]/.test(v) ? ' ' + v : v);
  }
  return parts.join('');
}

// Every call of a site's function, in its own module and in modules that import it by that name:
// `caller <name> <the call with the tokens before it>`, per copy.
function callers(fd, size, I, modules, scanner, callees) {
  const perCopy = new Map(), fails = [], seen = new Set();
  const owners = new Map();   // name -> the module starts that declare it
  for (const key of callees) {
    const i = key.indexOf(':'), name = key.slice(i + 1);
    if (!owners.has(name)) owners.set(name, new Set());
    owners.get(name).add(Number(key.slice(0, i)));
  }
  for (const [name, starts] of owners)
    for (const off of scanner.get(`${name}(`)) {
      if (seen.has(off)) continue;
      seen.add(off);
      const m = segmentAt(fd, size, off, name.length + 1, modules);
      if (!m || (!starts.has(m.start) && moduleImports(m).get(name) !== name) || m.L.err) continue;
      const a = tokenAt(m.L, off - m.start), L = m.L;
      if (a < 0 || L.ts[a] !== off - m.start || L.tt[a] !== T_IDENT || (a > 0 && /^(function|\.|\?\.)$/.test(L.val(a - 1)))) continue;
      const c = a + 1;
      if (L.mat[c] < 0) { fails.push(`unclosed call at byte ${off}`); continue; }
      if (!perCopy.has(m.start)) perCopy.set(m.start, []);
      perCopy.get(m.start).push(JSON.stringify(renderAt(L, Math.max(0, a - CONTEXT), L.mat[c])));
    }
  return { perCopy, fails };
}

function copyLines(kind, name, perCopy) {   // each copy's sorted list, printed once when copies agree
  const lists = new Set([...perCopy.values()].map((l) => JSON.stringify(l.sort())));
  const lines = [];
  for (const l of lists) for (const x of JSON.parse(l)) lines.push(`${kind} ${name} ${x}`);
  return lines.sort();
}

function inventory(fd, size, I, modules, scanner) {
  const perCopy = new Map(), fails = [], callees = new Set();
  let notsrc = 0;
  const hits = scanner.get(I.anchor);
  if (!hits.length) fails.push(`anchor ${JSON.stringify(I.anchor)} not found`);
  for (const off of hits) {
    const m = moduleAt(fd, size, off, I.anchor.length, modules);
    const a = m ? tokenAt(m.L, off - m.start) : -1;
    if (a < 0 || m.L.ts[a] !== off - m.start || m.L.tt[a] === T_STR || m.L.tt[a] === T_TMPL) { notsrc++; continue; }
    const L = m.L, o = L.par[a];
    let from, to, span;
    if (o >= 0) {
      if (L.mat[o] < 0) { fails.push(`unclosed bracket around byte ${off}`); continue; }
      from = Math.max(0, o - CONTEXT); to = L.mat[o];
      span = enclosingFunction(L, a) || [from, to];
    } else {   // top level (2.1.312: `var Ra=(e)=>e.mode==="task-notification"?{…}:void 0;`): its declarator
      from = a; to = a;
      while (from > 0 && !(L.par[from - 1] === -1 && /^[;,}]$/.test(L.val(from - 1)))) from--;
      while (to + 1 < L.n && !(L.par[to + 1] === -1 && (L.val(to + 1) === ';' || L.val(to + 1) === ','))) to++;
      span = [from, to];
    }
    const parts = [];
    for (let i = from; i <= to; i++) {
      const v = L.tt[i] === T_IDENT && !isKey(L, i) ? '_' : L.val(i), prev = parts.length ? parts[parts.length - 1] : '';
      parts.push(/[\w$]$/.test(prev) && /^[\w$]/.test(v) ? ' ' + v : v);
    }
    const render = parts.join('');
    if (I.callers) {   // the declared name of the site's function, for the call-site pass below
      const fn = enclosingFunction(L, a);
      const k = fn && fn[0] >= 2 && L.val(fn[0] - 2) === 'function' && L.par[fn[0] - 2] === -1 ? fn[0] - 1 : -1;
      if (k >= 0) callees.add(`${m.start}:${L.val(k)}`);
    }
    if (!perCopy.has(m.start)) perCopy.set(m.start, []);
    perCopy.get(m.start).push(`${JSON.stringify(render)} ${fingerprint(L, span[0], span[1])}`);
  }
  const out = [`region ${I.name} reads=${I.reads} sites=${[...perCopy.values()].reduce((s, l) => s + l.length, 0)} notsrc=${notsrc}`];
  if (!perCopy.size) out.push(`empty ${I.name} ${fails[0] || 'no site found'}`);
  else if (fails.length) out.push(`empty ${I.name} ${fails[0]}`);
  const lines = copyLines('site', I.name, perCopy);
  if (I.callers) {
    const c = callers(fd, size, I, modules, scanner, callees);
    if (!c.perCopy.size) out.push(`empty ${I.name} no caller of the site's function found`);
    else if (c.fails.length) out.push(`empty ${I.name} ${c.fails[0]}`);
    lines.push(...copyLines('caller', I.name, c.perCopy));
  }
  return out.concat(lines);
}

// Per COUNTS entry: how many code sites (not string text) each anchor has in each bundle copy.
function counts(fd, size, C, modules, scanner) {
  const out = [`region ${C.name} reads=${C.reads}`], lines = [];
  for (const anchor of C.anchors) {
    const perText = new Map();   // module text digest -> code sites in it: identical copies count once
    for (const off of scanner.get(anchor)) {
      const m = moduleAt(fd, size, off, anchor.length, modules);
      const a = m ? tokenAt(m.L, off - m.start) : -1;
      if (a < 0 || m.L.ts[a] !== off - m.start || m.L.tt[a] === T_STR || m.L.tt[a] === T_TMPL) continue;
      if (!m.digest) m.digest = crypto.createHash('sha256').update(m.text, 'latin1').digest('hex');
      const e = perText.get(m.digest) || perText.set(m.digest, { start: m.start, n: 0 }).get(m.digest);
      if (e.start === m.start) e.n++;   // a second copy of the same text adds nothing
    }
    const total = [...perText.values()].reduce((s, e) => s + e.n, 0);
    if (!total) out.push(`empty ${C.name} anchor ${JSON.stringify(anchor)} has no code site`);
    lines.push(`count ${C.name} ${JSON.stringify(anchor)} ${total}`);
  }
  return out.concat(lines);
}

function main() {
  const args = process.argv.slice(2);
  if (args[0] === '--deps') {
    process.stdout.write(Object.keys(require.cache).filter((f) => f.startsWith('/')).sort().join('\n') + '\n');
    process.exit(0);
  }
  if (args.length !== 1) { process.stderr.write('usage: cc-region-literals.js <binary> | --deps\n'); process.exit(2); }
  let fd, size;
  try { fd = fs.openSync(args[0], 'r'); size = fs.fstatSync(fd).size; } catch (e) {
    process.stderr.write(`cc-region-literals: ${e.message}\n`); process.exit(2);
  }
  const modules = [], lines = [], scanner = makeScanner(fd, size);
  const values = (spec) => (spec.consts || []).map((v) => `=${JSON.stringify(v)}`);
  scanner.scan([...REGIONS.flatMap((R) => [R.anchors[0], ...values(R), ...(R.follow ? values(R.follow) : [])]),
    ...INVENTORIES.map((I) => I.anchor), ...COUNTS.flatMap((C) => C.anchors)]);
  for (const R of REGIONS) lines.push(...region(fd, size, R, modules, scanner));
  for (const I of INVENTORIES) lines.push(...inventory(fd, size, I, modules, scanner));
  for (const C of COUNTS) lines.push(...counts(fd, size, C, modules, scanner));
  process.stdout.write(lines.join('\n') + '\n');
}

if (require.main === module) main();
else module.exports = { REGIONS, INVENTORIES, COUNTS };
