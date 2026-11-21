#!/usr/bin/env node
'use strict';
/*
 * cc-matcher-routing-inert.js — is a change to CC's hook-matcher routing provably harmless?
 *
 * Usage:
 *   node cc-matcher-routing-inert.js <old> <new>          verdict + certificate
 *   node cc-matcher-routing-inert.js --batch <pairs.tsv>  one verdict per `<label>\t<old>\t<new>` line
 *   node cc-matcher-routing-inert.js --capture <binary> <build> <outdir>   write a hermetic fixture
 *   node cc-matcher-routing-inert.js --bundle <fixture-dir> <out.js>       concatenate a fixture's modules
 *                                                          (in table order) for the v5 fingerprint lib
 * An input is a CC native binary (a bun single-file executable), a fixture directory written by
 * --capture (`modules.json` + gzipped module sources), or a plain .js file (one pseudo-module; the
 * dependency and byte checks cannot run on it, so it reads UNRESOLVED unless a hunk is found first).
 *
 * EXIT: 0 harmless (`VERDICT harmless`) · 1 not harmless (`VERDICT not-harmless`, every offending hunk
 * printed as `HUNK …`) · 2 cannot decide (`VERDICT unresolved`, `UNRESOLVED …` lines: an input missing
 * or unreadable, an anchor that does not resolve, a module the verdict needs that a fixture did not
 * capture, a construct the analysis refuses) · 64 usage. A hunk wins over an unresolved item: exit 1.
 * In --batch the process exits 0 and each verdict is the `VERDICT` line of its block.
 *
 * WHAT "HARMLESS" MEANS. The routine CC routes a hook matcher through — the seven roles the v6
 * fingerprint hashes (tests/probes/lib/cc-matcher-routing-fingerprint.py: S splitter, R router,
 * C predicate, N normalizer, A alias, D dispatch caller, X compile) — and everything those functions read are compared
 * old against new, and the change is harmless only when every difference is an instance of a
 * catalogued rewrite whose side condition this tool proves. Fail-closed: anything else, and
 * anything it cannot resolve, is not harmless. Operator ruling 2026-10-20 (docs/decisions.md row
 * of that date): a wrong "not harmless" costs one hooks session, a wrong "harmless" lets
 * BASH_MATCHER_FILTER silently diverge from CC's routing.
 *
 * COMPARISON. Both builds are parsed with acorn (vendor/acorn, pinned). Two functions are equal when
 * their syntax trees are equal modulo a consistent renaming of local bindings, and every free name
 * resolves — by lexical scope, then through the module table's real `import{..}from"<module>"` paths —
 * to a definition PAIRED with the other build's, consistently (a bijection), whose own definition is
 * compared the same way. So the closure is compared as a graph: a reference rebound to another
 * definition is compared as that definition. Resolution steps that are not comparisons: an import
 * (named, or a dynamic `await import(..)` destructured by plain keys — any other dynamic use of a module
 * exporting a name of interest is UNRESOLVED); an alias hop (a module binding whose only definition is
 * another module binding, `l=g`, never reassigned elsewhere, IS that binding); a node builtin
 * (`import{basename}from"path"`) is a global named `path.basename`, pinned by name like `Object`.
 * BOUNDARIES — five functions whose own body is compared old against new (any change there is a hunk)
 * but whose callees are NOT followed, each found by its anchor (operator rulings 2026-10-20: the tool
 * lookup at F2; the other three at the boundary correction, after a closure cut at the tool lookup alone
 * passed 400 definitions on 2.1.302 into logging, environment and model-name code):
 *   tool-lookup          the alias role's `<p2>===void 0?void 0:F(<p2>,<p1>)`; residual: the tool
 *                        registry behind it (which tools exist, their family names, mcpInfo)
 *   tool-name-accessor   the caller role's first statement `let <s>=F(<event>)`; residual: what it calls,
 *                        which for 2.1.301-2.1.304 is model-name canonicalisation for Pre/PostModelSwitch.
 *                        Absent from 2.1.316 on: the caller is a predicate factory and its callers read
 *                        the tool name (no boundary, nothing to bound)
 *   logger               the router's catch-path `return F(<template>),!1` (value discarded); residual: a
 *                        logger that throws, or writes routing state
 *   gate                 the compile role's `if(!G())return new RegExp(m)`, also pinned as v5 pins it
 *                        (`return <x>().host.launchOptions.diskless()`, directly or via one nullary delegate)
 *   diskless-engine      the compile role's next statement `let <n>=F(<m>)`, reached only on the diskless
 *                        branch; residual: CC's regex subset engine (v5 states the same non-coverage)
 *
 * THE CATALOGUE (each application is printed as a `RULE` line with its proof):
 *   R1 or-false-inserted   `a||!1||b` vs `a||b`: a non-last `!1` operand of an `||` chain is removed.
 *                          Value-preserving for any operands; no condition.
 *   R2 or-false-trailing   `x||!1` vs `x`: equal values iff x is never a falsy value other than
 *                          `false` ("falsy=>false", proved below). Otherwise not harmless.
 *   R3 iife-wrap           `((p)=>B)(x)` vs B[p:=x]: x a local binding declared before the call and
 *                          never reassigned, p a plain parameter used in B, a non-async non-generator
 *                          arrow with an expression body and no `eval` in B.
 *   R4 early-return        `return a1||..||ak||rest` vs `if(a1||..||ak)return!0;return rest'`: each
 *                          ai strictly boolean (a comparison, `!x`, a boolean literal, or `&&`/`||`/`?:`
 *                          of those), so the old value was `true` whenever the chain was truthy.
 *   R5 unused-param        a new trailing parameter `p=<literal>`: every scope-resolved reference to
 *                          the function in its module and every importer is a direct call with no
 *                          spread and at most the old parameter count, p is never assigned, and the
 *                          body with p folded to its default (`lit?a:b`, `!lit`, `lit&&x`, `lit||x`,
 *                          `if(lit)`) equals the old body.
 * falsy=>false (R2) holds for: a boolean literal, `!x`, a comparison, `a||b` with b proved, `a&&b`
 * with both proved, `?:` with both branches proved, a sequence whose last is proved, an IIFE whose
 * body is proved, a call to a resolved function every one of whose returns is proved and which cannot
 * finish without returning, and `<r>.some(..)`/`.every(..)`/`.includes(..)` on a receiver proved to be
 * an array (an `[...]` literal, a never-reassigned local initialised from one, or a call to a function
 * that only returns those) — that last step pins the intrinsic assumption `Array.prototype.some /
 * every / includes are unmodified`, printed as an `ASSUME` line.
 *
 * EFFECTS (operator ruling F2). Every scope-resolved reference, in its module and every importer, to
 * a data definition in the closure (a table, set, regex, options object) must be a read: a member read,
 * `.has/.get/.test/.includes/.indexOf` (a regex `.test` only without g/y), `Object.hasOwn/entries/keys/
 * values`, `in`, a comparison, an alias into another closure binding, a default parameter value, or an
 * argument to a closure function whose parameter is itself only read. A write, a mutating call, or the
 * object escaping anywhere else is a hunk. Values read OUT of a table (its entries) are not tracked
 * further: a residual, stated. Closure functions must never be assigned. A parameter whose default is a
 * name (2.1.304's options object `DG`) must reach every call through that default: each call omits it,
 * passes `void 0`, or passes the caller's own parameter defaulted the same way.
 *
 * PARSER. acorn 8.18.0, vendored and pinned (vendor/acorn/VENDOR.md), through an extension that swaps
 * its quadratic name bookkeeping for Sets with the same checks and errors (see FastParser). Scope analysis
 * is the tool's own (module code is strict: no `with`); a direct `eval(` in a module whose references
 * must be enumerated is UNRESOLVED.
 *
 * MEMORY (docs/decisions.md 2026-10-21 inert-verdict memory row). A binary is read by position through one
 * open descriptor, never held whole, and a module is indexed once and analysed only in the top-level
 * statements a verdict reads, once per verdict (see "Partial analysis" below). One real-binary verdict
 * peaked at 1,682-1,763 MiB before and 330-350 MiB after (cgroup memory.peak). The previous whole-file
 * loader and whole-module analysis stay selectable, INERT_LOADER=whole and INERT_ANALYSIS=whole, as the
 * oracles the fingerprint probe's section F and the inert probe's section A2 compare against.
 *
 * BYTES (operator ruling F5, amended 2026-10-24: docs/decisions.md section "The inert verdict's bytes check
 * compares a linked-bytecode build with its pristine copy"). For every module the verdict reads, both embedded
 * module tables must carry it with identical source, bytecode bytes, module-info bytes, origin path and flag bytes,
 * and a non-zero per-module source hash, identical in both. A locally edited module (the patcher clears its bytecode
 * and source hash) is therefore a hunk. The verdict reads source from the first table (the lower file offset): clodex
 * builds it as its repack candidate, and the published table, the one the binary's blob scan finds from the end of
 * the file, is the later one (taken from clodex's comments; which table bun loads is not measured).
 * LINKED BYTECODE PAYLOAD (table flag bit 13, first set by CC 2.1.310). Every module's bytecode is then one entry in
 * a shared payload whose ranges overlap, and clodex >= 2.21.4 zeroes every bytecode range in the repack candidate,
 * so the first table carries no bytecode and nothing inside the binary can vouch for the published table's. When
 * both tables carry the flag and a module's copies differ only in that the first has no bytecode, the published
 * copy is compared on every field with the pristine build tweakcc kept (pristineFor: `claude-<version>-<sha16>.orig`,
 * the version being the input's file name; accepted only if its sha256 starts with <sha16> and, when the clodex
 * patch state names that version, equals its pristineSha256). The source stays tied to it: the two copies must still
 * agree on everything but bytecode. No accepted pristine build is UNRESOLVED (review by hand); a fixture carries the
 * pristine metadata --capture recorded. RESIDUAL, printed on every verdict: the certificate proves the READABLE source
 * changed harmlessly; it trusts bun and the vendor that the cached bytecode beside it is a compile of that source. The
 * first table, and under a linked payload the pristine build, stand for the vendor's copy, so a mismatch the vendor
 * shipped passes this check, as it passes manual review. A verdict that used a pristine build prints it on an
 * `ORACLE` line, with a second residual: that the pristine build is the vendor's rests on its name-bound hash and the
 * patch state, both local records.
 */
const fs = require('fs');
const os = require('os');
const path = require('path');
const zlib = require('zlib');
const crypto = require('crypto');
const acorn = require('./vendor/acorn/acorn.js');

// acorn's redeclaration bookkeeping looks names up with Array.indexOf over every name in a scope, which is
// quadratic in a minified module of ~13k top-level declarations (~2 s of a 5 MB module's ~4 s). This
// extension keeps the SAME checks and errors (pp$3.declareName / checkLocalExport in acorn 8.18.0, line
// for line) with Set lookups beside the arrays. The probe's harness cell compares its ASTs and errors with
// stock acorn's. Flag values are acorn 8.18.0's: SCOPE_TOP 1, SCOPE_FUNCTION 2, SCOPE_SIMPLE_CATCH 32,
// SCOPE_CLASS_STATIC_BLOCK 256; BIND_LEXICAL 2, BIND_FUNCTION 3, BIND_SIMPLE_CATCH 4.
const FastParser = acorn.Parser.extend((Base) => class extends Base {
  declareName(name, bindingType, pos) {
    const sets = (sc) => sc.__sets || (sc.__sets = { lexical: new Set(sc.lexical), var: new Set(sc.var), functions: new Set(sc.functions) });
    const push = (sc, k) => { sc[k].push(name); sets(sc)[k].add(name); };
    const has = (sc, k) => sets(sc)[k].has(name);
    let redeclared = false;
    if (bindingType === 2) {
      const scope = this.currentScope();
      redeclared = has(scope, 'lexical') || has(scope, 'functions') || has(scope, 'var');
      push(scope, 'lexical');
      if (this.inModule && (scope.flags & 1)) delete this.undefinedExports[name];
    } else if (bindingType === 4) {
      push(this.currentScope(), 'lexical');
    } else if (bindingType === 3) {
      const scope = this.currentScope();
      redeclared = this.treatFunctionsAsVar ? has(scope, 'lexical') : has(scope, 'lexical') || has(scope, 'var');
      push(scope, 'functions');
    } else {
      for (let i = this.scopeStack.length - 1; i >= 0; --i) {
        const scope = this.scopeStack[i];
        if ((has(scope, 'lexical') && !((scope.flags & 32) && scope.lexical[0] === name)) || (!this.treatFunctionsAsVarInScope(scope) && has(scope, 'functions'))) { redeclared = true; break; }
        push(scope, 'var');
        if (this.inModule && (scope.flags & 1)) delete this.undefinedExports[name];
        if (scope.flags & (1 | 2 | 256)) break;
      }
    }
    if (redeclared) this.raiseRecoverable(pos, `Identifier '${name}' has already been declared`);
  }
  checkLocalExport(id) {
    const sc = this.scopeStack[0];
    const sets = sc.__sets || (sc.__sets = { lexical: new Set(sc.lexical), var: new Set(sc.var), functions: new Set(sc.functions) });
    if (!sets.lexical.has(id.name) && !sets.var.has(id.name)) this.undefinedExports[id.name] = id;
  }
});

const CERT = 'inert-v1';
const SPLIT_ANCHOR = '?/^[a-zA-Z0-9_|, -]+$/:/^[a-zA-Z0-9_|]+$/';
const NORM_ANCHOR = '!=="PreModelSwitch"&&';
const ALIAS_RE = /\.\.\.[\w$]+\.hookMatcherFamilyNames\?\.\(/g;
// getMatchingHooks' log line, as code: the backtick and `${` are not in the bytecode string table's copy.
const DISPATCH_ANCHOR = '`Getting matching hook commands for ${';
const TRAILER = Buffer.from('\n---- Bun! ----\n');
const HAS_SOURCE_HASHES = 1 << 5;
const STRUCT = 52;
const FIXTURE_FORMAT = 'cc-mrf-inert-fixture-1';
const MAX_MEMBERS = 400;
const READ_METHODS = new Set(['has', 'get', 'test', 'includes', 'indexOf', 'startsWith', 'endsWith', 'at']);
const OBJECT_READS = new Set(['hasOwn', 'entries', 'keys', 'values']);
const COMPARISON = new Set(['===', '!==', '==', '!=', '<', '>', '<=', '>=', 'instanceof', 'in']);

class Unresolved extends Error {}

const sha = (b) => crypto.createHash('sha256').update(b).digest('hex');
const shaFile = (file) => { // streamed: the capture's whole-binary hash without holding the binary
  const h = crypto.createHash('sha256'); const fd = fs.openSync(file, 'r'); const buf = Buffer.allocUnsafe(16 << 20);
  try { for (let n; (n = fs.readSync(fd, buf, 0, buf.length, null));) h.update(buf.subarray(0, n)); } finally { fs.closeSync(fd); }
  return h.digest('hex');
};

// ---------------------------------------------------------------------------------------------
// Inputs. A Store answers: the module names (table order), a module's text, its per-table metadata,
// and which modules mention a module's path (its importer candidates). Every access is recorded, so
// --capture writes exactly what a verdict read.

// A binary is read through a Reader, never held whole: two ~440 MiB builds held as Buffers were 858 MiB of a
// 1,763 MiB verdict (docs/decisions.md 2026-10-21 inert-verdict memory row). The positional reader keeps one
// descriptor per input, so every later read comes from the file that was opened, and returns owned copies, so no
// slice can pin a larger allocation. INERT_LOADER=whole selects the whole-file reader: the oracle that the
// fingerprint probe's section F diffs against, on the same table logic below.
function bufferReader(buf) {
  return {
    size: buf.length,
    u32: (o) => buf.readUInt32LE(o),
    u64: (o) => Number(buf.readBigUInt64LE(o)),
    slice: (o, l) => buf.subarray(o, o + l),
    findAll(needle) { // every occurrence, ascending (the original backward lastIndexOf walk)
      const hits = [];
      for (let i = buf.lastIndexOf(needle); i >= 0; i = i > 0 ? buf.lastIndexOf(needle, i - 1) : -1) hits.unshift(i);
      return hits;
    },
  };
}
function fileReader(file) {
  const fd = fs.openSync(file, 'r');
  const size = fs.fstatSync(fd).size;
  // Buffer.subarray semantics: clamped to the file, empty when the range starts past its end.
  const slice = (o, l) => {
    const a = Math.min(Math.max(o, 0), size);
    const e = Math.min(Math.max(o + l, a), size);
    const out = Buffer.allocUnsafe(e - a);
    for (let got = 0; got < out.length;) { const n = fs.readSync(fd, out, got, out.length - got, a + got); if (!n) throw new Unresolved(`${file}: short read at ${a + got}`); got += n; }
    return out;
  };
  const fixed = (o, n) => { if (!Number.isInteger(o) || o < 0 || o + n > size) throw new RangeError(`offset ${o} out of range for ${file}`); return slice(o, n); };
  return {
    size,
    u32: (o) => fixed(o, 4).readUInt32LE(0),
    u64: (o) => Number(fixed(o, 8).readBigUInt64LE(0)),
    slice,
    findAll(needle) { // forward, in chunks overlapping by needle.length-1, so a hit across a boundary is found once
      const CH = 16 << 20;
      const hits = [];
      for (let base = 0; base < size; base += CH) {
        const buf = slice(base, CH + needle.length - 1);
        for (let i = buf.indexOf(needle); i >= 0 && i < CH; i = buf.indexOf(needle, i + 1)) hits.push(base + i);
      }
      return hits;
    },
  };
}

// A module's source, bytecode and module-info are hashed on the first read of its `meta`, not when the table is
// opened, for the inputs and the pristine oracle alike (operator ruling 2026-10-24, amending F2: docs/decisions.md
// section "The inert verdict's memory follows the compared code" (2026-10-21)). Under HAS_LINKED_BYTECODE_PAYLOAD
// every module's bytecode range runs to the end of one shared ~100 MB payload, so hashing every module of a 2.1.310
// build read ~127 GB (211 s per open, measured 2026-10-24), and a verdict reads the metadata of a few modules
// (byteChecks: the modules it compared; --capture: the modules it captured).
function parseTable(R, offsetsAt) {
  if (offsetsAt < 0) return null;
  const byteCount = R.u64(offsetsAt);
  const mo = R.u32(offsetsAt + 8);
  const ml = R.u32(offsetsAt + 12);
  const flags = R.u32(offsetsAt + 28);
  if (byteCount <= 0 || byteCount > offsetsAt || ml <= 0 || ml % STRUCT !== 0) return null;
  const blobAt = offsetsAt - byteCount;
  if (mo + ml > byteCount) return null;
  const n = ml / STRUCT;
  const order = [];
  const mods = new Map();
  const entries = R.slice(blobAt + mo, ml);
  if (entries.length !== ml) return null;
  const hashes = flags & HAS_SOURCE_HASHES ? R.slice(blobAt + mo + ml, 4 * n) : null;
  for (let k = 0; k < n; k++) {
    const f = [];
    for (let j = 0; j < 12; j++) f.push(entries.readUInt32LE(k * STRUCT + 4 * j));
    const at = (o, l) => R.slice(blobAt + o, l);
    const name = at(f[0], f[1]).toString('utf8');
    if (!/^[\x20-\x7e]+$/.test(name)) return null;
    const flagHex = entries.subarray(k * STRUCT + 48, k * STRUCT + 52).toString('hex');
    const sh = hashes ? hashes.readUInt32LE(4 * k) : null;
    const mkMeta = () => ({
      src: sha(at(f[2], f[3])),
      bc: f[7] ? sha(at(f[6], f[7])) : '-',
      mi: f[9] ? sha(at(f[8], f[9])) : '-',
      origin: at(f[10], f[11]).toString('utf8'),
      flags: flagHex,
      sh,
    });
    order.push(name);
    const ent = { source: [blobAt + f[2], f[3]] };
    Object.defineProperty(ent, 'meta', { configurable: true, enumerable: true, get() { const v = mkMeta(); Object.defineProperty(ent, 'meta', { value: v, enumerable: true }); return v; } });
    mods.set(name, ent);
  }
  return { flags, order, mods };
}

function binaryStore(file) {
  const R = process.env.INERT_LOADER === 'whole' ? bufferReader(fs.readFileSync(file)) : fileReader(file);
  const tables = [];
  for (const i of R.findAll(TRAILER)) {
    const t = parseTable(R, i - 32);
    if (t) tables.push(t);
  }
  if (!tables.length) throw new Unresolved(`${file}: no bun module table found`);
  const t0 = tables[0];
  const source = (m) => R.slice(m.source[0], m.source[1]);
  const store = {
    label: file, kind: 'binary', tables, order: t0.order, accessed: new Set(), importerIdx: new Map(),
    has: (name) => t0.mods.has(name),
    text(name) {
      const m = t0.mods.get(name);
      if (!m) throw new Unresolved(`module ${name} is not in ${file}`);
      store.accessed.add(name);
      return source(m).toString('utf8');
    },
    // a module's source bytes in the first table, for the anchor searches (not an access)
    sourceOf: (name) => source(t0.mods.get(name)),
    metas(name) { return tables.map((t) => (t.mods.get(name) || {}).meta || null); },
    // the pristine build of this one's version (its path's basename), or Unresolved; see pristineFor
    pristine: () => pristineFor(path.basename(file)),
    importers(name) {
      if (store.importerIdx.has(name)) return store.importerIdx.get(name);
      const needle = Buffer.from(`"${name}"`);
      const out = [];
      for (const [k, m] of t0.mods) {
        if (k === name) continue;
        const src = source(m);
        if (src.indexOf(needle) >= 0) out.push({ module: k, links: importLinks(src.toString('utf8'), name, k) });
      }
      store.importerIdx.set(name, out);
      return out;
    },
  };
  return store;
}

// The pristine oracle (operator ruling 2026-10-24, amending F5; header "BYTES"). tweakcc keeps the unpatched build
// clodex patched as `<dir>/claude-<version>-<first 16 hex of its sha256>.orig` (dir: INERT_PRISTINE_DIR, default
// ~/.tweakcc). A candidate is accepted only if its full sha256 starts with the 16 hex its name carries and, when the
// clodex patch state (INERT_PATCH_STATE, default ~/.clodex/patch-state.json) names this version, equals its
// pristineSha256. Exactly one accepted candidate is the oracle; none, or more than one, is Unresolved. The patch state
// names only the build clodex patched last, so the name-bound hash is what keeps an older build's oracle usable.
// Every hash and every oracle is computed once per process (keyed by file identity and loader).
const HAS_LINKED_BYTECODE_PAYLOAD = 1 << 13;
const fileShaCache = new Map();
function fileSha(file) {
  const s = fs.statSync(file);
  const key = `${s.dev}:${s.ino}:${s.size}:${s.mtimeMs}`;
  const c = fileShaCache.get(file);
  if (c && c.key === key) return c.sha;
  const v = shaFile(file);
  fileShaCache.set(file, { key, sha: v });
  return v;
}
const pristineCache = new Map();
function pristineFor(version) {
  const dir = process.env.INERT_PRISTINE_DIR || path.join(os.homedir(), '.tweakcc');
  const ps = process.env.INERT_PATCH_STATE || path.join(os.homedir(), '.clodex', 'patch-state.json');
  const key = [process.env.INERT_LOADER || '', dir, ps, version].join('\0');
  if (!pristineCache.has(key)) {
    try { pristineCache.set(key, openPristine(version, dir, ps)); } catch (e) { if (!(e instanceof Unresolved)) throw e; pristineCache.set(key, e); }
  }
  const v = pristineCache.get(key);
  if (v instanceof Unresolved) throw v;
  return v;
}
function openPristine(version, dir, ps) {
  if (!/^\d+\.\d+\.\d+$/.test(version)) throw new Unresolved(`no pristine build: the input's file name ${JSON.stringify(version)} is not a version`);
  let want = null;
  let state;
  try { state = fs.readFileSync(ps, 'utf8'); } catch (e) { if (e.code !== 'ENOENT') throw new Unresolved(`patch state ${ps} unreadable (${e.code || e.message}), so whether it names ${version} is unknown`); }
  if (state !== undefined) {
    let j;
    try { j = JSON.parse(state); } catch (e) { throw new Unresolved(`patch state ${ps} is not JSON, so whether it names ${version} is unknown`); }
    if (j && j.claudeVersion === version) {
      if (!/^[0-9a-f]{64}$/.test(String(j.pristineSha256))) throw new Unresolved(`patch state ${ps} names ${version} with no valid pristineSha256`);
      want = j.pristineSha256;
    }
  }
  let names;
  try { names = fs.readdirSync(dir); } catch (e) { throw new Unresolved(`no pristine build for ${version}: ${dir} unreadable (${e.code || e.message})`); }
  const re = new RegExp(`^claude-${version.replace(/\./g, '\\.')}-([0-9a-f]{16})\\.orig$`);
  const ok = [];
  const refused = [];
  for (const nm of names.sort()) {
    const m = re.exec(nm);
    if (!m) continue;
    const file = path.join(dir, nm);
    let st;
    try { st = fs.statSync(file); } catch (e) { refused.push(`${nm} unreadable (${e.code})`); continue; }
    if (!st.isFile()) { refused.push(`${nm} is not a file`); continue; }
    const h = fileSha(file);
    if (!h.startsWith(m[1])) refused.push(`${nm}'s sha256 ${h.slice(0, 16)}… does not start with its name's ${m[1]}`);
    else if (want && h !== want) refused.push(`${nm}'s sha256 ${h.slice(0, 16)}… is not the pristineSha256 ${want.slice(0, 16)}… that ${ps} records for ${version}`);
    else ok.push({ file, sha256: h });
  }
  if (ok.length !== 1) {
    const why = ok.length ? `${ok.length} candidates pass (${ok.map((c) => path.basename(c.file)).join(', ')}), which is ambiguous` : refused.length ? refused.join('; ') : 'none present';
    throw new Unresolved(`no pristine build for ${version} in ${dir}: ${why}`);
  }
  const st = binaryStore(ok[0].file);
  if (st.tables.length !== 1) throw new Unresolved(`pristine build ${ok[0].file}: ${st.tables.length} embedded module table(s), 1 expected`);
  const t = st.tables[0];
  return { label: ok[0].file, sha256: ok[0].sha256, flags: t.flags, meta: (name) => (t.mods.get(name) || {}).meta || null };
}

function fixtureStore(dir) {
  const j = JSON.parse(fs.readFileSync(path.join(dir, 'modules.json'), 'utf8'));
  if (j.format !== FIXTURE_FORMAT) throw new Unresolved(`${dir}: not a ${FIXTURE_FORMAT} fixture`);
  const cache = new Map();
  const store = {
    label: dir, kind: 'fixture', build: j.build, order: j.order, accessed: new Set(), tables: j.tableFlags.map((flags) => ({ flags })),
    has: (name) => j.order.includes(name),
    text(name) {
      const m = j.modules[name];
      if (!m || !m.file) throw Object.assign(new Unresolved(`module ${name} was not captured in ${dir}`), { uncaptured: true });
      store.accessed.add(name);
      if (!cache.has(name)) {
        const raw = zlib.gunzipSync(fs.readFileSync(path.join(dir, m.file)));
        if (!m.meta[0] || sha(raw) !== m.meta[0].src) throw new Unresolved(`fixture ${dir}: ${name}'s text does not match the source hash recorded for it`);
        cache.set(name, raw.toString('utf8'));
      }
      return cache.get(name);
    },
    metas(name) { const m = j.modules[name]; return m ? m.meta : j.tableFlags.map(() => null); },
    // the pristine build's metadata as --capture recorded it (its acceptance was checked then; see pristineFor)
    pristine() {
      const p = j.pristine;
      if (!p) throw new Unresolved(`fixture ${dir} records no pristine build`);
      if (!/^[0-9a-f]{64}$/.test(String(p.sha256)) || p.file !== `claude-${j.build}-${p.sha256.slice(0, 16)}.orig`) throw new Unresolved(`fixture ${dir}: its pristine record ${JSON.stringify(p.file)} is not bound to build ${j.build} and sha256 ${String(p.sha256).slice(0, 16)}…`);
      return {
        label: `${p.file} (recorded in ${dir})`, sha256: p.sha256, flags: p.tableFlags[0],
        meta(name) {
          if (!Object.prototype.hasOwnProperty.call(p.modules, name)) throw Object.assign(new Unresolved(`the pristine metadata of ${name} was not captured in ${dir}`), { uncaptured: true });
          return p.modules[name];
        },
      };
    },
    importers(name) {
      const idx = j.importers[name];
      if (!idx) throw new Unresolved(`the importers of ${name} were not captured in ${dir}`);
      return idx;
    },
  };
  return store;
}

function rawStore(file) {
  const text = fs.readFileSync(file, 'utf8');
  const name = `<raw:${path.basename(file)}>`;
  return {
    label: file, kind: 'raw', order: [name], accessed: new Set(), tables: [],
    has: (n) => n === name,
    text(n) { if (n !== name) throw new Unresolved(`module ${n}: a plain .js input has no module table`); return text; },
    metas: () => [],
    importers: () => { throw new Unresolved(`${file}: a plain .js input has no module table, so importers cannot be enumerated`); },
  };
}

function openStore(p) {
  let st;
  try { st = fs.statSync(p); } catch (e) { throw new Unresolved(`unreadable input ${p}: ${e.code || e.message}`); }
  if (st.isDirectory()) return fixtureStore(p);
  return p.endsWith('.js') ? rawStore(p) : binaryStore(p);
}

// `import{a,b as c}from"<target>"`, `import*as n from"<target>"`, `export{a as b}from"<target>"`,
// `export*from"<target>"`, `import"<target>"` — bun's emitted shapes. Every occurrence of the quoted
// path in the importer must be one of these; anything else is UNRESOLVED (an unaccounted reference).
function importLinks(src, target, who) {
  const q = JSON.stringify(target).replace(/[.*+?^${}()|[\]\\/]/g, '\\$&');
  const re = new RegExp(`(?:import\\s*\\{([^}]*)\\}\\s*from\\s*|import\\s*\\*\\s*as\\s*([\\w$]+)\\s*from\\s*|export\\s*\\{([^}]*)\\}\\s*from\\s*|(export\\s*\\*\\s*from\\s*)|(import\\s*\\(\\s*)|(import\\s*))${q}`, 'g');
  const links = { imports: [], namespace: false, reexports: [], star: false, dynamic: 0 };
  let seen = 0;
  for (let m; (m = re.exec(src));) {
    seen++;
    if (m[1] !== undefined) for (const it of specs(m[1])) links.imports.push(it);
    else if (m[2] !== undefined) links.namespace = true;
    else if (m[3] !== undefined) for (const it of specs(m[3])) links.reexports.push(it);
    else if (m[4] !== undefined) links.star = true;
    else if (m[5] !== undefined) links.dynamic++;
  }
  const total = src.split(JSON.stringify(target)).length - 1;
  if (seen !== total) throw new Unresolved(`${who} mentions ${target} ${total} time(s) but ${seen} are import/export declarations`);
  return links;
}

function decodeIdent(s) {
  return s.replace(/\\u\{([0-9a-fA-F]+)\}|\\u([0-9a-fA-F]{4})/g, (_, a, b) => String.fromCodePoint(parseInt(a || b, 16)));
}

function specs(body) {
  const out = [];
  for (const raw of body.split(',')) {
    const it = raw.trim();
    if (!it) continue;
    const m = /^([\w$\\{}]+)(?:\s+as\s+([\w$\\{}]+))?$/.exec(it);
    if (!m) throw new Unresolved(`unreadable import/export item ${JSON.stringify(it.slice(0, 60))}`);
    out.push({ imported: decodeIdent(m[1]), local: decodeIdent(m[2] || m[1]) });
  }
  return out;
}

// ---------------------------------------------------------------------------------------------
// Parsing and scope analysis (module code: strict, so no `with` and no sloppy-mode hoisting).

// The whole-module analysis (INERT_ANALYSIS=whole, the oracle; the default is the partial analysis below).
// Analysed modules, keyed by source sha and bounded by SOURCE BYTES, not entries: an analysed 5 MB module
// holds several hundred MB, so a count bound let a batch hold eight of them (~2.4 GB per worker, 2026-10-21).
// A verdict's own modules stay pinned in Side.mods whatever this evicts.
const parseCache = new Map();
const PARSE_CACHE_BYTES = Number(process.env.INERT_PARSE_CACHE_BYTES) || 8e6;
let parseCacheBytes = 0;

function moduleInfoWhole(store, name) {
  const text = store.text(name);
  const key = sha(text);
  if (parseCache.has(key)) { const v = parseCache.get(key); parseCache.delete(key); parseCache.set(key, v); } // LRU touch
  else {
    // An analysed 5 MB module holds a few hundred MB; a batch keeps only the most recent few.
    while (parseCache.size && parseCacheBytes + text.length > PARSE_CACHE_BYTES) {
      const [k, v] = parseCache.entries().next().value;
      parseCache.delete(k);
      parseCacheBytes -= v.text.length;
    }
    let ast;
    try {
      ast = FastParser.parse(text, { ecmaVersion: 'latest', sourceType: 'module' });
    } catch (e) {
      throw new Unresolved(`module ${name} does not parse: ${e.message}`);
    }
    parseCache.set(key, analyze(ast, text));
    parseCacheBytes += text.length;
  }
  return Object.assign(Object.create(parseCache.get(key)), { name, store });
}

const META = new Set(['type', 'start', 'end', 'loc', 'range', 'raw', '__p', '__s', '__b', '__decl', '__seen', '_w']);

function children(node, fn) {
  for (const k of Object.keys(node)) {
    if (META.has(k)) continue;
    const v = node[k];
    if (Array.isArray(v)) { for (const c of v) if (c && typeof c.type === 'string') fn(c, k); }
    else if (v && typeof v.type === 'string') fn(v, k);
  }
}

function isFunction(n) { return n.type === 'FunctionDeclaration' || n.type === 'FunctionExpression' || n.type === 'ArrowFunctionExpression'; }

function analyze(ast, text) {
  // One walk: parent links, scopes on the nodes that create them, declarations, and an index of every
  // identifier by name. References are resolved lazily (most of a 5 MB module is never asked about).
  const info = { ast, text, exportsMap: new Map(), reexports: [], star: [] };
  let sid = 0;
  const mkScope = (parent, kind, node) => ({ id: sid++, parent, kind, node, vars: new Map() });
  const moduleScope = mkScope(null, 'module', ast);
  info.moduleScope = moduleScope;
  const byName = new Map();
  const refCache = new Map();
  const mkBinding = (name, kind, scope) => {
    const b = { name, kind, scope, decls: [], idNodes: [] };
    Object.defineProperty(b, 'writes', { get() { if (!this._w) this._w = refsOf(this).filter(isWrite); return this._w; } });
    return b;
  };
  const declare = (scope, idNode, kind, decl) => {
    const name = idNode.name;
    if (!scope.vars.has(name)) scope.vars.set(name, mkBinding(name, kind, scope));
    const b = scope.vars.get(name);
    b.decls.push(decl);
    b.idNodes.push(idNode);
    idNode.__decl = b;
    return b;
  };
  const patternIds = (p, out) => {
    if (!p) return out;
    switch (p.type) {
      case 'Identifier': out.push(p); break;
      case 'AssignmentPattern': patternIds(p.left, out); break;
      case 'RestElement': patternIds(p.argument, out); break;
      case 'ArrayPattern': for (const e of p.elements) patternIds(e, out); break;
      case 'ObjectPattern': for (const q of p.properties) patternIds(q.type === 'RestElement' ? q.argument : q.value, out); break;
      default: break;
    }
    return out;
  };
  const fnScopeOf = (sc) => { while (sc.kind !== 'function' && sc.kind !== 'module') sc = sc.parent; return sc; };
  ast.__s = moduleScope;
  (function walk(node, parent, scope) {
    if (node.__seen) return; // acorn shares one node between `local` and `exported` of `export{a}`
    node.__seen = true;
    node.__p = parent;
    if (node.type === 'Identifier') {
      let l = byName.get(node.name);
      if (!l) byName.set(node.name, (l = []));
      l.push(node);
      return;
    }
    let inner = scope;
    if (isFunction(node)) {
      if (node.type === 'FunctionDeclaration' && node.id) declare(scope, node.id, 'function', node);
      let outer = scope;
      if (node.type === 'FunctionExpression' && node.id) { outer = mkScope(scope, 'fname', node); declare(outer, node.id, 'fname', node); }
      inner = mkScope(outer, 'function', node);
      node.__s = inner;
      for (const p of node.params) for (const id of patternIds(p, [])) declare(inner, id, 'param', p);
      if (node.id) walk(node.id, node, scope);
      for (const p of node.params) walk(p, node, inner);
      if (node.body.type === 'BlockStatement') {
        node.body.__seen = true;
        node.body.__p = node;
        for (const st of node.body.body) walk(st, node.body, inner);
      } else walk(node.body, node, inner);
      return;
    }
    if (node.type === 'ClassDeclaration' && node.id) declare(scope, node.id, 'class', node);
    if (node.type === 'ClassExpression' && node.id) { inner = mkScope(scope, 'class', node); node.__s = inner; declare(inner, node.id, 'class', node); }
    if (node.type === 'BlockStatement' || node.type === 'ForStatement' || node.type === 'ForInStatement' || node.type === 'ForOfStatement' || node.type === 'SwitchStatement' || node.type === 'StaticBlock') {
      inner = mkScope(scope, 'block', node);
      node.__s = inner;
    }
    if (node.type === 'CatchClause') {
      inner = mkScope(scope, 'catch', node);
      node.__s = inner;
      for (const id of patternIds(node.param, [])) declare(inner, id, 'catch', node);
    }
    if (node.type === 'VariableDeclaration') {
      const target = node.kind === 'var' ? fnScopeOf(scope) : scope;
      for (const d of node.declarations) for (const id of patternIds(d.id, [])) declare(target, id, node.kind, d);
    }
    if (node.type === 'ImportDeclaration') {
      for (const sp of node.specifiers) {
        const b = declare(moduleScope, sp.local, 'import', sp);
        b.importFrom = node.source.value;
        b.imported = sp.type === 'ImportNamespaceSpecifier' ? '*' : sp.type === 'ImportDefaultSpecifier' ? 'default' : sp.imported.name ?? sp.imported.value;
      }
    }
    children(node, (c) => walk(c, node, inner));
  })(ast, null, moduleScope);
  // Exports.
  for (const st of ast.body) {
    if (st.type === 'ExportNamedDeclaration') {
      if (st.source) { for (const sp of st.specifiers) info.reexports.push({ from: st.source.value, local: sp.local.name, exported: sp.exported.name ?? sp.exported.value }); continue; }
      if (st.declaration) {
        const ids = st.declaration.type === 'VariableDeclaration' ? st.declaration.declarations.flatMap((d) => patternIds(d.id, [])) : [st.declaration.id];
        for (const id of ids) info.exportsMap.set(id.name, id.name);
      }
      for (const sp of st.specifiers) info.exportsMap.set(sp.exported.name ?? sp.exported.value, sp.local.name);
    } else if (st.type === 'ExportAllDeclaration') info.star.push(st.source.value);
    else if (st.type === 'ExportDefaultDeclaration') info.exportsMap.set('default', null);
  }
  const isRefPosition = (id) => {
    const p = id.__p;
    if (!p) return false;
    if (id.__decl && !(p.type === 'Property' && p.shorthand && p.value === id && p.__p.type === 'ObjectExpression')) return false;
    switch (p.type) {
      case 'MemberExpression': return p.object === id || p.computed;
      case 'Property': case 'MethodDefinition': case 'PropertyDefinition': return p.value === id || p.computed;
      case 'LabeledStatement': case 'BreakStatement': case 'ContinueStatement': return false;
      case 'ImportSpecifier': case 'ImportDefaultSpecifier': case 'ImportNamespaceSpecifier': return false;
      case 'ExportSpecifier': return p.local === id && !p.__p.source;
      case 'MetaProperty': return false;
      default: return true;
    }
  };
  // The scope a reference is looked up in: its nearest scope-owning ancestor — except that a switch's
  // discriminant is evaluated outside the switch's block, and a parameter list (defaults included)
  // sees the function's parameters but not its body's declarations.
  const resolve = (id) => {
    if (id.__b !== undefined) return id.__b;
    let c = id;
    let n = id.__p;
    let paramsOf = null;
    while (n) {
      if (n.__s && !(n.type === 'SwitchStatement' && n.discriminant === c)) {
        if (isFunction(n) && n.params.includes(c)) paramsOf = n.__s;
        break;
      }
      c = n;
      n = n.__p;
    }
    let b = null;
    for (let q = n ? n.__s : moduleScope; q; q = q.parent) {
      const v = q.vars.get(id.name);
      if (q === paramsOf) { if (v && v.kind === 'param') { b = v; break; } continue; }
      if (v) { b = v; break; }
    }
    id.__b = b;
    return b;
  };
  const isWrite = (id) => {
    let c = id;
    let p = c.__p;
    while (p && (p.type === 'ObjectPattern' || p.type === 'ArrayPattern' || p.type === 'RestElement' || (p.type === 'Property' && p.__p && p.__p.type === 'ObjectPattern') || (p.type === 'AssignmentPattern' && p.left === c))) { c = p; p = p.__p; }
    if (!p) return false;
    if (p.type === 'AssignmentExpression' && p.left === c) return true;
    if (p.type === 'UpdateExpression') return true;
    if ((p.type === 'ForInStatement' || p.type === 'ForOfStatement') && p.left === c) return true;
    return false;
  };
  const refsOf = (b) => {
    if (refCache.has(b)) return refCache.get(b);
    const out = (byName.get(b.name) || []).filter((id) => isRefPosition(id) && resolve(id) === b);
    refCache.set(b, out);
    return out;
  };
  info.refs = { get: refsOf };
  info.bindingOf = {
    get: (id) => (id.__decl && !isRefPosition(id) ? id.__decl : isRefPosition(id) ? resolve(id) : undefined),
    has: (id) => !!id.__decl || isRefPosition(id),
  };
  Object.defineProperty(info, 'directEval', {
    get() { return (byName.get('eval') || []).some((id) => isRefPosition(id) && resolve(id) === null && id.__p.type === 'CallExpression' && id.__p.callee === id); },
  });
  return info;
}

// ---------------------------------------------------------------------------------------------
// Partial analysis (docs/decisions.md 2026-10-21 inert-verdict memory row, operator ruling F3). A verdict reads
// a few dozen definitions, but whole-module analysis held each module it touched fully analysed (271 MiB for one
// 5 MB module, two at once). Here a module is INDEXED once: one parser runs acorn's own top-level loop over the
// whole module, so every cross-statement check still fires, and each top-level statement is walked once and
// dropped, leaving its span, the names of every identifier in it, the module-level names it declares, and
// whether it holds an `import(..)`. A statement is MATERIALISED (re-parsed at its own offset by the same parser,
// then analysed by the same walk) only when the verdict asks for it, and once per verdict: bindings and
// references are compared by object identity, so a verdict keeps one module state per source text, shared by
// both sides as the old parse cache shared it, and one record per statement. Scope ids count across the whole
// module. A reference query for a module binding materialises exactly the statements whose identifier names
// include its name — every statement that could hold a reference, including one that declares the binding
// itself (`for(var qFt;;)qFt.Bash={}`), which a free-name index would miss. INERT_ANALYSIS=whole selects
// moduleInfoWhole above: the oracle the inert probe runs every fixture pair through (its section A2).

const PARSE_OPTS = { ecmaVersion: 'latest', sourceType: 'module' };

function patternIdsOf(p, out) {
  if (!p) return out;
  switch (p.type) {
    case 'Identifier': out.push(p); break;
    case 'AssignmentPattern': patternIdsOf(p.left, out); break;
    case 'RestElement': patternIdsOf(p.argument, out); break;
    case 'ArrayPattern': for (const e of p.elements) patternIdsOf(e, out); break;
    case 'ObjectPattern': for (const q of p.properties) patternIdsOf(q.type === 'RestElement' ? q.argument : q.value, out); break;
    default: break;
  }
  return out;
}

// analyze()'s walk, per top-level statement. S: { moduleScope, mkScope, mkBinding, declareModule }. A local
// binding remembers the statement record it was declared in (all its references are inside that statement).
function makeWalk(S) {
  let rec = null;
  const declare = (scope, idNode, kind, decl) => {
    if (scope === S.moduleScope) return S.declareModule(idNode, kind, decl, rec);
    const name = idNode.name;
    if (!scope.vars.has(name)) { const nb = S.mkBinding(name, kind, scope); nb.rec = rec; scope.vars.set(name, nb); }
    const b = scope.vars.get(name);
    b.decls.push(decl);
    b.idNodes.push(idNode);
    idNode.__decl = b;
    return b;
  };
  const fnScopeOf = (sc) => { while (sc.kind !== 'function' && sc.kind !== 'module') sc = sc.parent; return sc; };
  function walk(node, parent, scope) {
    if (node.__seen) return; // acorn shares one node between `local` and `exported` of `export{a}`
    node.__seen = true;
    node.__p = parent;
    if (node.type === 'Identifier') {
      let l = rec.byName.get(node.name);
      if (!l) rec.byName.set(node.name, (l = []));
      l.push(node);
      return;
    }
    if (node.type === 'ImportExpression') rec.dyn = true;
    let inner = scope;
    if (isFunction(node)) {
      if (node.type === 'FunctionDeclaration' && node.id) declare(scope, node.id, 'function', node);
      let outer = scope;
      if (node.type === 'FunctionExpression' && node.id) { outer = S.mkScope(scope, 'fname', node); declare(outer, node.id, 'fname', node); }
      inner = S.mkScope(outer, 'function', node);
      node.__s = inner;
      for (const p of node.params) for (const id of patternIdsOf(p, [])) declare(inner, id, 'param', p);
      if (node.id) walk(node.id, node, scope);
      for (const p of node.params) walk(p, node, inner);
      if (node.body.type === 'BlockStatement') {
        node.body.__seen = true;
        node.body.__p = node;
        for (const st of node.body.body) walk(st, node.body, inner);
      } else walk(node.body, node, inner);
      return;
    }
    if (node.type === 'ClassDeclaration' && node.id) declare(scope, node.id, 'class', node);
    if (node.type === 'ClassExpression' && node.id) { inner = S.mkScope(scope, 'class', node); node.__s = inner; declare(inner, node.id, 'class', node); }
    if (node.type === 'BlockStatement' || node.type === 'ForStatement' || node.type === 'ForInStatement' || node.type === 'ForOfStatement' || node.type === 'SwitchStatement' || node.type === 'StaticBlock') {
      inner = S.mkScope(scope, 'block', node);
      node.__s = inner;
    }
    if (node.type === 'CatchClause') {
      inner = S.mkScope(scope, 'catch', node);
      node.__s = inner;
      for (const id of patternIdsOf(node.param, [])) declare(inner, id, 'catch', node);
    }
    if (node.type === 'VariableDeclaration') {
      const target = node.kind === 'var' ? fnScopeOf(scope) : scope;
      for (const d of node.declarations) for (const id of patternIdsOf(d.id, [])) declare(target, id, node.kind, d);
    }
    if (node.type === 'ImportDeclaration') {
      for (const sp of node.specifiers) {
        const b = declare(S.moduleScope, sp.local, 'import', sp);
        b.importFrom = node.source.value;
        b.imported = sp.type === 'ImportNamespaceSpecifier' ? '*' : sp.type === 'ImportDefaultSpecifier' ? 'default' : sp.imported.name ?? sp.imported.value;
      }
    }
    children(node, (c) => walk(c, node, inner));
  }
  return (st, root, r) => { rec = r; try { walk(st, root, S.moduleScope); } finally { rec = null; } };
}

function exportScan(st, exportsMap, reexports, star) {
  if (st.type === 'ExportNamedDeclaration') {
    if (st.source) { for (const sp of st.specifiers) reexports.push({ from: st.source.value, local: sp.local.name, exported: sp.exported.name ?? sp.exported.value }); return; }
    if (st.declaration) {
      const ids = st.declaration.type === 'VariableDeclaration' ? st.declaration.declarations.flatMap((d) => patternIdsOf(d.id, [])) : [st.declaration.id];
      for (const id of ids) exportsMap.set(id.name, id.name);
    }
    for (const sp of st.specifiers) exportsMap.set(sp.exported.name ?? sp.exported.value, sp.local.name);
  } else if (st.type === 'ExportAllDeclaration') star.push(st.source.value);
  else if (st.type === 'ExportDefaultDeclaration') exportsMap.set('default', null);
}

// Indexes, keyed by source sha and bounded by source bytes (they are small; the bound keeps a long batch flat).
const indexCache = new Map();
const INDEX_CACHE_BYTES = Number(process.env.INERT_PARSE_CACHE_BYTES) || 8e6;
let indexCacheBytes = 0;

function buildIndex(text, name) {
  const root = { type: 'Program' };
  const modVars = new Map(); // first declaration order, as the module scope's Map was filled
  const S = {
    moduleScope: null,
    mkScope: (parent, kind, node) => ({ parent, kind, node, vars: new Map() }),
    mkBinding: (n, kind, scope) => ({ name: n, kind, scope, decls: [], idNodes: [] }),
    declareModule(idNode, kind, decl, rec) {
      const n = idNode.name;
      if (!modVars.has(n)) modVars.set(n, { name: n, kind });
      rec.decl.add(n);
      return modVars.get(n);
    },
  };
  S.moduleScope = S.mkScope(null, 'module', root);
  root.__s = S.moduleScope;
  const walkTop = makeWalk(S);
  const starts = [];
  const ends = [];
  const names = new Map();
  const declares = new Map();
  const dynamic = [];
  const exportsMap = new Map();
  const reexports = [];
  const star = [];
  const add = (m, k, i) => { let l = m.get(k); if (!l) m.set(k, (l = [])); if (l[l.length - 1] !== i) l.push(i); };
  const parsed = (f) => { try { return f(); } catch (e) { throw new Unresolved(`module ${name} does not parse: ${e.message}`); } };
  // acorn's Parser.prototype.parse + parseTopLevel, driven one statement at a time.
  const p = parsed(() => { const q = new FastParser(PARSE_OPTS, text); q.nextToken(); return q; });
  const acc = Object.create(null);
  let prologue = 0;
  for (let i = 0; p.type !== acorn.tokTypes.eof; i++) {
    const st = parsed(() => p.catchStackOverflow(() => p.parseStatement(null, true, acc)));
    if (prologue === i && p.isDirectiveCandidate(st)) prologue = i + 1;
    starts.push(st.start);
    ends.push(st.end);
    const rec = { byName: new Map(), decl: new Set(), dyn: false };
    walkTop(st, root, rec);
    for (const k of rec.byName.keys()) add(names, k, i);
    for (const k of rec.decl) add(declares, k, i);
    if (rec.dyn) dynamic.push(i);
    exportScan(st, exportsMap, reexports, star);
  }
  parsed(() => { if (p.inModule) for (const n of Object.keys(p.undefinedExports)) p.raiseRecoverable(p.undefinedExports[n].start, `Export '${n}' is not defined`); });
  return { starts: Int32Array.from(starts), ends: Int32Array.from(ends), prologue, names, declares, modVars: [...modVars.values()], dynamic, exportsMap, reexports, star };
}

function indexFor(key, text, name) {
  if (indexCache.has(key)) { const v = indexCache.get(key); indexCache.delete(key); indexCache.set(key, v); return v.idx; }
  while (indexCache.size && indexCacheBytes + text.length > INDEX_CACHE_BYTES) {
    const [k, v] = indexCache.entries().next().value;
    indexCache.delete(k);
    indexCacheBytes -= v.bytes;
  }
  const idx = buildIndex(text, name);
  indexCache.set(key, { idx, bytes: text.length });
  indexCacheBytes += text.length;
  return idx;
}

// One module's state for one verdict: its module scope with every module-level binding (declarations filled
// lazily from the statements that declare them, in source order), the statements materialised so far, and
// analyze()'s reference queries over them.
function partialState(text, idx, name, key, stats) {
  let sid = 0;
  const mkScope = (parent, kind, node) => ({ id: sid++, parent, kind, node, vars: new Map() });
  const root = { type: 'Program' };
  const moduleScope = mkScope(null, 'module', root);
  root.__s = moduleScope;
  const info = { ast: root, text, exportsMap: idx.exportsMap, reexports: idx.reexports, star: idx.star, moduleScope };
  const recs = new Map();
  const refCache = new Map();
  const writesGetter = { get() { if (!this._w) this._w = refsOf(this).filter(isWrite); return this._w; } };
  const S = {
    moduleScope,
    mkScope,
    mkBinding: (n, kind, scope) => { const b = { name: n, kind, scope, decls: [], idNodes: [] }; Object.defineProperty(b, 'writes', writesGetter); return b; },
    declareModule(idNode, kind, decl, rec) {
      const b = moduleScope.vars.get(idNode.name);
      if (!b) throw new Error(`${name}: ${idNode.name} is declared at module level by statement ${rec.i} but not in the index`);
      rec.mods.push([b, decl, idNode]);
      idNode.__decl = b;
      return b;
    },
  };
  const walkTop = makeWalk(S);
  const mat = (i) => {
    const have = recs.get(i);
    if (have) return have;
    if (stats) { const k = `${key}:${i}`; stats.parses.set(k, (stats.parses.get(k) || 0) + 1); }
    let st;
    try {
      const p = new FastParser(PARSE_OPTS, text, idx.starts[i]);
      p.nextToken();
      st = p.catchStackOverflow(() => p.parseStatement(null, true, Object.create(null)));
    } catch (e) { throw new Unresolved(`module ${name}: top-level statement ${i} does not re-parse at its offset: ${e.message}`); }
    if (st.start !== idx.starts[i] || st.end !== idx.ends[i]) throw new Unresolved(`module ${name}: top-level statement ${i} re-parses as [${st.start},${st.end}), indexed [${idx.starts[i]},${idx.ends[i]})`);
    if (i < idx.prologue) st.directive = st.expression.raw.slice(1, -1); // parseTopLevel's directive prologue
    const rec = { i, node: st, byName: new Map(), mods: [], decl: new Set(), dyn: false };
    recs.set(i, rec);
    walkTop(st, root, rec);
    return rec;
  };
  for (const v of idx.modVars) {
    const b = { name: v.name, kind: v.kind, scope: moduleScope };
    if ('importFrom' in v) { b.importFrom = v.importFrom; b.imported = v.imported; }
    let built = null;
    const build = () => {
      if (built) return built;
      const d = [];
      const ids = [];
      for (const i of idx.declares.get(v.name) || []) for (const [bb, decl, id] of mat(i).mods) if (bb === b) { d.push(decl); ids.push(id); }
      built = { d, ids };
      return built;
    };
    Object.defineProperty(b, 'decls', { get: () => build().d });
    Object.defineProperty(b, 'idNodes', { get: () => build().ids });
    Object.defineProperty(b, 'writes', writesGetter);
    moduleScope.vars.set(v.name, b);
  }
  // From here on, analyze()'s queries, unchanged except where they read the whole module's identifier index.
  const isRefPosition = (id) => {
    const p = id.__p;
    if (!p) return false;
    if (id.__decl && !(p.type === 'Property' && p.shorthand && p.value === id && p.__p.type === 'ObjectExpression')) return false;
    switch (p.type) {
      case 'MemberExpression': return p.object === id || p.computed;
      case 'Property': case 'MethodDefinition': case 'PropertyDefinition': return p.value === id || p.computed;
      case 'LabeledStatement': case 'BreakStatement': case 'ContinueStatement': return false;
      case 'ImportSpecifier': case 'ImportDefaultSpecifier': case 'ImportNamespaceSpecifier': return false;
      case 'ExportSpecifier': return p.local === id && !p.__p.source;
      case 'MetaProperty': return false;
      default: return true;
    }
  };
  const resolve = (id) => {
    if (id.__b !== undefined) return id.__b;
    let c = id;
    let n = id.__p;
    let paramsOf = null;
    while (n) {
      if (n.__s && !(n.type === 'SwitchStatement' && n.discriminant === c)) {
        if (isFunction(n) && n.params.includes(c)) paramsOf = n.__s;
        break;
      }
      c = n;
      n = n.__p;
    }
    let b = null;
    for (let q = n ? n.__s : moduleScope; q; q = q.parent) {
      const v = q.vars.get(id.name);
      if (q === paramsOf) { if (v && v.kind === 'param') { b = v; break; } continue; }
      if (v) { b = v; break; }
    }
    id.__b = b;
    return b;
  };
  const isWrite = (id) => {
    let c = id;
    let p = c.__p;
    while (p && (p.type === 'ObjectPattern' || p.type === 'ArrayPattern' || p.type === 'RestElement' || (p.type === 'Property' && p.__p && p.__p.type === 'ObjectPattern') || (p.type === 'AssignmentPattern' && p.left === c))) { c = p; p = p.__p; }
    if (!p) return false;
    if (p.type === 'AssignmentExpression' && p.left === c) return true;
    if (p.type === 'UpdateExpression') return true;
    if ((p.type === 'ForInStatement' || p.type === 'ForOfStatement') && p.left === c) return true;
    return false;
  };
  // The identifiers named <n> in every statement that holds one, in source order (the whole-module index).
  const named = (n) => { const out = []; for (const i of idx.names.get(n) || []) for (const id of mat(i).byName.get(n) || []) out.push(id); return out; };
  const refsOf = (b) => {
    if (refCache.has(b)) return refCache.get(b);
    const ids = b.scope === moduleScope ? named(b.name) : (b.rec && b.rec.byName.get(b.name)) || [];
    const out = ids.filter((id) => isRefPosition(id) && resolve(id) === b);
    refCache.set(b, out);
    return out;
  };
  info.refs = { get: refsOf };
  info.bindingOf = {
    get: (id) => (id.__decl && !isRefPosition(id) ? id.__decl : isRefPosition(id) ? resolve(id) : undefined),
    has: (id) => !!id.__decl || isRefPosition(id),
  };
  Object.defineProperty(info, 'directEval', {
    get() { return named('eval').some((id) => isRefPosition(id) && resolve(id) === null && id.__p.type === 'CallExpression' && id.__p.callee === id); },
  });
  // The top-level statement whose span holds <offset> (statements do not overlap), materialised.
  info.topAt = (offset) => {
    let lo = 0;
    let hi = idx.starts.length - 1;
    while (lo <= hi) {
      const m = (lo + hi) >> 1;
      if (offset < idx.starts[m]) hi = m - 1;
      else if (offset >= idx.ends[m]) lo = m + 1;
      else return mat(m).node;
    }
    return null;
  };
  // Every node of every statement holding an `import(..)`, in source order (dynamicRefs' whole-module walk).
  info.eachDynamic = (fn) => { for (const i of idx.dynamic) walkNodes(mat(i).node, fn); };
  return info;
}

// A verdict's modules: one state per source text for the whole verdict, shared by both sides.
function moduleInfo(store, name, shared) {
  if (process.env.INERT_ANALYSIS === 'whole') return moduleInfoWhole(store, name);
  const text = store.text(name);
  const key = sha(text);
  let st = shared.states.get(key);
  if (!st) {
    if (shared.stats) shared.stats.states.set(key, (shared.stats.states.get(key) || 0) + 1);
    st = partialState(text, indexFor(key, text, name), name, key, shared.stats);
    shared.states.set(key, st);
  }
  return Object.assign(Object.create(st), { name, store });
}

// The statement a top-level definition write sits in, when it sits at module top level.
function topStatement(node, ast) {
  let c = node;
  while (c.__p && c.__p !== ast) {
    if (isFunction(c.__p) || c.__p.type === 'ClassBody') return null;
    c = c.__p;
  }
  return c.__p === ast ? c : null;
}

// ---------------------------------------------------------------------------------------------
// A side: one build, with module resolution across its store.

class Side {
  constructor(store, tag, shared) { this.store = store; this.tag = tag; this.shared = shared; this.read = new Set(); this.code = new Set(); this.mods = new Map(); }
  // One analysed module per name for the whole verdict: bindings and references are compared by object
  // identity, so a module must never be re-parsed mid-verdict (the shared cache below may evict).
  mod(name) {
    this.read.add(name);
    if (!this.mods.has(name)) this.mods.set(name, moduleInfo(this.store, name, this.shared));
    return this.mods.get(name);
  }
  // The binding an identifier node resolves to, followed through imports to its definition.
  // -> { kind:'global', name } | { kind:'local', b } | { kind:'def', mod, b, key }
  resolveId(mi, id) {
    const b = mi.bindingOf.get(id);
    if (!b) return { kind: 'global', name: id.name };
    if (b.scope.kind !== 'module') return { kind: 'local', b };
    return this.followBinding(mi, b, 0);
  }
  followBinding(mi, b, depth) {
    if (depth > 20) throw new Unresolved(`import chain too deep at ${mi.name}:${b.name}`);
    if (b.kind !== 'import') {
      // an alias hop: the binding's only definition is another module binding, never reassigned elsewhere
      const defs = definitionsOf({ mod: mi, b });
      const vals = defs.map((d) => (d.type === 'VariableDeclarator' ? d.init : d.type === 'AssignmentExpression' ? d.right : undefined)).filter((v) => v !== null);
      if (vals.length === 1 && vals[0] && vals[0].type === 'Identifier' && b.writes.every((w) => topStatement(w, mi.ast))) {
        const t = mi.bindingOf.get(vals[0]);
        if (t && t.scope.kind === 'module' && t !== b) {
          this.hops = (this.hops || 0) + 1;
          return this.followBinding(mi, t, depth + 1);
        }
      }
      return { kind: 'def', mod: mi, b, key: `${mi.name}#${b.name}` };
    }
    if (!this.store.has(b.importFrom) && /^(node:)?[a-z_]+(\/[a-z_]+)?$/.test(b.importFrom)) return { kind: 'global', name: `${b.importFrom.replace(/^node:/, '')}.${b.imported}` };
    if (b.imported === '*' || b.imported === 'default') throw new Unresolved(`${mi.name} imports ${b.imported === '*' ? 'a namespace' : 'a default'} from ${b.importFrom} as ${b.name}`);
    if (!this.store.has(b.importFrom)) throw new Unresolved(`${mi.name} imports ${b.imported} from ${b.importFrom}, which is not a module of ${this.store.label}`);
    return this.followExport(this.mod(b.importFrom), b.imported, depth + 1);
  }
  followExport(mi, exported, depth) {
    if (mi.exportsMap.has(exported)) {
      const local = mi.exportsMap.get(exported);
      const b = local && mi.moduleScope.vars.get(local);
      if (!b) throw new Unresolved(`${mi.name} exports ${exported} with no local binding`);
      return this.followBinding(mi, b, depth);
    }
    const re = mi.reexports.find((r) => r.exported === exported);
    if (re) return this.followExport(this.mod(re.from), re.local, depth + 1);
    if (mi.star.length) throw new Unresolved(`${mi.name} re-exports * and does not name ${exported} itself`);
    throw new Unresolved(`${mi.name} does not export ${exported}`);
  }
  // Every reference node to a module-level binding, in its module and in every importer (followed
  // through re-exports). Returns [{mi, id}] or throws Unresolved.
  allRefs(mi, b, seen = new Set()) {
    const key = `${mi.name}#${b.name}`;
    if (seen.has(key)) return [];
    seen.add(key);
    if (mi.directEval) throw new Unresolved(`${mi.name} calls eval directly, so references to ${b.name} cannot be enumerated`);
    this.code.add(mi.name);
    const out = (mi.refs.get(b) || []).map((id) => ({ mi, id }));
    const exportedAs = [...mi.exportsMap].filter(([, local]) => local === b.name).map(([e]) => e);
    if (!exportedAs.length) return out;
    if (this.store.kind === 'raw') throw new Unresolved(`${b.name} is exported, and a plain .js input cannot enumerate importers`);
    for (const imp of this.store.importers(mi.name)) {
      const L = imp.links;
      if (L.namespace) throw new Unresolved(`${imp.module} imports ${mi.name} as a namespace, so references to ${b.name} cannot be enumerated`);
      if (L.star) throw new Unresolved(`${imp.module} re-exports * from ${mi.name}`);
      for (const s of L.imports) if (exportedAs.includes(s.imported)) {
        const im = this.mod(imp.module);
        const ib = im.moduleScope.vars.get(s.local);
        if (!ib) throw new Unresolved(`${imp.module} imports ${s.imported} as ${s.local} but declares no such binding`);
        out.push(...this.allRefs(im, ib, seen));
      }
      if (L.dynamic) out.push(...this.dynamicRefs(this.mod(imp.module), mi.name, exportedAs, seen));
      // A re-export creates no local binding: its importers are importers of the re-exporting module.
      for (const s of L.reexports) if (exportedAs.includes(s.imported)) out.push(...this.reexportRefs(this.mod(imp.module), s.local, seen));
    }
    return out;
  }
  reexportRefs(mi, exported, seen) {
    const key = `${mi.name}#export:${exported}`;
    if (seen.has(key)) return [];
    seen.add(key);
    const out = [];
    for (const imp of this.store.importers(mi.name)) {
      const L = imp.links;
      if (L.namespace) throw new Unresolved(`${imp.module} imports ${mi.name} as a namespace (re-export of ${exported})`);
      if (L.star) throw new Unresolved(`${imp.module} re-exports * from ${mi.name}`);
      for (const s of L.imports) if (s.imported === exported) {
        const im = this.mod(imp.module);
        const ib = im.moduleScope.vars.get(s.local);
        if (!ib) throw new Unresolved(`${imp.module} imports ${exported} but declares no binding`);
        out.push(...this.allRefs(im, ib, seen));
      }
      for (const s of L.reexports) if (s.imported === exported) out.push(...this.reexportRefs(this.mod(imp.module), s.local, seen));
      if (L.dynamic) out.push(...this.dynamicRefs(this.mod(imp.module), mi.name, [exported], seen));
    }
    return out;
  }
  // `await import("<target>")` destructured by plain keys is a named import of those keys; any other
  // use of a dynamic import of a module that exports a name of interest is UNRESOLVED.
  dynamicRefs(im, target, names, seen) {
    const out = [];
    (im.eachDynamic || ((fn) => walkNodes(im.ast, fn)))((n) => {
      if (n.type !== 'ImportExpression' || n.source.type !== 'Literal' || n.source.value !== target) return;
      const aw = n.__p;
      const decl = aw && aw.type === 'AwaitExpression' ? aw.__p : null;
      const pat = decl && decl.type === 'VariableDeclarator' && decl.init === aw ? decl.id : null;
      if (!pat || pat.type !== 'ObjectPattern' || pat.properties.some((q) => q.type !== 'Property' || q.computed || q.value.type !== 'Identifier')) {
        throw new Unresolved(`${im.name} imports ${target} dynamically other than by destructuring plain keys, and it exports ${names.join(', ')}`);
      }
      for (const q of pat.properties) {
        const key = q.key.type === 'Identifier' ? q.key.name : q.key.value;
        if (!names.includes(key)) continue;
        const b = im.bindingOf.get(q.value);
        if (!b) throw new Unresolved(`${im.name}: the destructured ${key} has no binding`);
        if (!seen.has(`${im.name}#dyn:${b.scope.id}:${b.name}`)) {
          seen.add(`${im.name}#dyn:${b.scope.id}:${b.name}`);
          for (const id of im.refs.get(b) || []) out.push({ mi: im, id });
        }
      }
    });
    this.code.add(im.name);
    return out;
  }
}

// The definition nodes of a module-level binding: its declarations plus every write at module top
// level, in source order. A write inside a function is not a definition (the effects check reports it).
function definitionsOf(def) {
  const { mod: mi, b } = def;
  const nodes = [];
  for (const d of b.decls) nodes.push(d);
  for (const w of b.writes) {
    const top = topStatement(w, mi.ast);
    if (top) nodes.push(w.__p.type === 'AssignmentExpression' ? w.__p : w);
  }
  return nodes.sort((x, y) => x.start - y.start);
}

// ---------------------------------------------------------------------------------------------
// Role resolution (the v5 lib's anchors, by AST and scope instead of text offsets).

function topFunctionAt(mi, offset, what) {
  if (mi.topAt) {
    const st = mi.topAt(offset);
    const fn = st && (st.type === 'ExportNamedDeclaration' && st.declaration ? st.declaration : st);
    if (fn && fn.type === 'FunctionDeclaration' && fn.start <= offset && offset < fn.end) return fn;
    throw new Unresolved(`${what}: the anchor in ${mi.name} is not inside a top-level function declaration`);
  }
  for (const st of mi.ast.body) {
    const fn = st.type === 'ExportNamedDeclaration' && st.declaration ? st.declaration : st;
    if (fn.type === 'FunctionDeclaration' && fn.start <= offset && offset < fn.end) return fn;
  }
  throw new Unresolved(`${what}: the anchor in ${mi.name} is not inside a top-level function declaration`);
}

function findAnchor(side, needle, what) {
  const hits = [];
  for (const name of side.store.order) {
    if (side.store.kind === 'binary') {
      if (side.store.sourceOf(name).indexOf(needle) < 0) continue;
    } else if (side.store.kind === 'fixture') {
      let t;
      try { t = side.store.text(name); } catch (e) { if (e.uncaptured) continue; throw e; }
      if (!t.includes(needle)) continue;
    }
    const mi = side.mod(name);
    for (let i = mi.text.indexOf(needle); i >= 0; i = mi.text.indexOf(needle, i + 1)) hits.push({ mi, offset: i });
  }
  if (hits.length !== 1) throw new Unresolved(`${what}: anchor ${JSON.stringify(needle)} found ${hits.length} times (exactly one expected)`);
  return hits[0];
}

function walkNodes(node, fn) { fn(node); children(node, (c) => walkNodes(c, fn)); }

function defOfFunction(side, mi, fnNode) {
  const b = mi.bindingOf.get(fnNode.id);
  return { kind: 'def', mod: mi, b, key: `${mi.name}#${b.name}` };
}

// D: the one top-level function holding DISPATCH_ANCHOR is getMatchingHooks. Every call in it whose first argument
// is `<id>.matcher` must resolve, by binding, to one function declaration, and exactly one of those must call the
// router R (by binding: the pin the v6 fingerprint checks by name within the module) — that one is D. 2.1.330 added a
// second callee that does not call R (`wot`, a word test of the matcher against REPL / Eval / Poll): getMatchingHooks'
// own selection, located through and not compared, as the fingerprint lib treats it.
function resolveDispatch(side, R) {
  const a = findAnchor(side, DISPATCH_ANCHOR, 'dispatch caller (getMatchingHooks)');
  const mFn = topFunctionAt(a.mi, a.offset, 'dispatch caller (getMatchingHooks)');
  const callees = new Map();
  walkNodes(mFn.body, (n) => {
    if (n.type !== 'CallExpression' || n.callee.type !== 'Identifier') return;
    const a0 = n.arguments[0];
    if (!a0 || a0.type !== 'MemberExpression' || a0.computed || a0.property.name !== 'matcher') return;
    const d = side.resolveId(a.mi, n.callee);
    const k = d.kind === 'def' ? d.key : `${d.kind}:${n.callee.name}`;
    if (!callees.has(k)) callees.set(k, d);  // insertion order = first call site in getMatchingHooks
  });
  if (callees.size === 0) throw new Unresolved('dispatch caller: getMatchingHooks has 0 distinct `F(<id>.matcher,…)` callee(s) (at least one expected)');
  for (const d of callees.values()) {
    if (d.kind !== 'def' || d.b.decls.length !== 1 || d.b.decls[0].type !== 'FunctionDeclaration') throw new Unresolved('dispatch caller: getMatchingHooks\' matcher callee is not one function declaration');
  }
  const callsRouter = (d) => {
    let callsR = false;
    walkNodes(d.b.decls[0].body, (n) => {
      if (n.type === 'CallExpression' && n.callee.type === 'Identifier') { const t = side.resolveId(d.mod, n.callee); if (t.kind === 'def' && t.key === R.key) callsR = true; }
    });
    return callsR;
  };
  const all = [...callees.values()];
  const pinned = all.filter(callsRouter);
  if (all.length === 1 && pinned.length === 0) throw new Unresolved(`dispatch caller ${all[0].b.name}: does not call the resolved router ${R.b.name}`);
  if (pinned.length !== 1) throw new Unresolved(`dispatch caller: getMatchingHooks has ${all.length} distinct \`F(<id>.matcher,…)\` callee(s) (${all.map((d) => d.b.name).join(',')}), ${pinned.length} of them calling the resolved router ${R.b.name} (exactly one expected)`);
  return { d: pinned[0], others: all.filter((d) => d !== pinned[0]) };
}

function resolveRoles(side) {
  const roles = {};
  let a = findAnchor(side, SPLIT_ANCHOR, 'splitter');
  roles.S = defOfFunction(side, a.mi, topFunctionAt(a.mi, a.offset, 'splitter'));
  a = findAnchor(side, NORM_ANCHOR, 'normalizer');
  roles.N = defOfFunction(side, a.mi, topFunctionAt(a.mi, a.offset, 'normalizer'));
  // alias: the one `...<id>.hookMatcherFamilyNames?.(` spread
  const aliasHits = [];
  for (const name of side.store.order) {
    let t;
    if (side.store.kind === 'binary') { if (side.store.sourceOf(name).indexOf('.hookMatcherFamilyNames?.(') < 0) continue; t = null; }
    else { try { t = side.store.text(name); } catch (e) { if (e.uncaptured) continue; throw e; } if (!t.includes('.hookMatcherFamilyNames?.(')) continue; }
    const mi = side.mod(name);
    for (const m of mi.text.matchAll(ALIAS_RE)) aliasHits.push({ mi, offset: m.index });
  }
  if (aliasHits.length !== 1) throw new Unresolved(`alias: ${aliasHits.length} \`...<id>.hookMatcherFamilyNames?.(\` spreads (exactly one expected)`);
  roles.A = defOfFunction(side, aliasHits[0].mi, topFunctionAt(aliasHits[0].mi, aliasHits[0].offset, 'alias'));
  // caller: the call R(<x>, N(<id>.hook_event_name, ..)) — N resolved by binding, not by name
  const cands = [];
  const nRefs = side.allRefs(roles.N.mod, roles.N.b);
  for (const { mi, id } of nRefs) {
    const call = id.__p;
    if (call.type !== 'CallExpression' || call.callee !== id) continue;
    const a0 = call.arguments[0];
    if (!a0 || a0.type !== 'MemberExpression' || a0.computed || a0.property.name !== 'hook_event_name' || a0.object.type !== 'Identifier') continue;
    const outer = call.__p;
    if (outer.type !== 'CallExpression' || outer.arguments[1] !== call || outer.callee.type !== 'Identifier') continue;
    cands.push({ mi, outer });
  }
  if (cands.length !== 1) throw new Unresolved(`caller: ${cands.length} call sites \`R(<x>,N(<id>.hook_event_name,…)\` (exactly one expected)`);
  roles.C = defOfFunction(side, cands[0].mi, topFunctionAt(cands[0].mi, cands[0].outer.start, 'caller'));
  const r = side.resolveId(cands[0].mi, cands[0].outer.callee);
  if (r.kind !== 'def' || r.b.decls.length !== 1 || r.b.decls[0].type !== 'FunctionDeclaration') throw new Unresolved('router: the caller\'s callee is not one function declaration');
  roles.R = r;
  // coherence gate: R calls S and A
  const rFn = r.b.decls[0];
  const calls = new Set();
  walkNodes(rFn.body, (n) => {
    if (n.type === 'CallExpression' && n.callee.type === 'Identifier') { const t = side.resolveId(r.mod, n.callee); if (t.kind === 'def') calls.add(t.key); }
  });
  if (!calls.has(roles.S.key) || !calls.has(roles.A.key)) throw new Unresolved(`router ${r.b.name}: does not call both the splitter and the alias (coherence gate)`);
  // dispatch caller D (fingerprint v6): the gate getMatchingHooks runs every settings / plugin hook's matcher
  // through. Deferred, not thrown: a D that does not resolve is an unresolved item (verdictIn), so a hunk found
  // in the other roles still decides, and the verdict is never harmless without D compared.
  // P (2026-11-21): getMatchingHooks' OTHER matcher callees, the ones that do not call R (2.1.330 `wot`, its
  // REPL / Eval / Poll pre-filter), in first-call order. Not fingerprinted, but compared: a pre-filter that
  // appears, goes, or changes can stop a hook matching, so it is never harmless by omission.
  try { const dp = resolveDispatch(side, r); roles.D = dp.d; roles.P = dp.others; } catch (e) { if (!(e instanceof Unresolved)) throw e; roles.D = null; roles.P = []; roles.dMissing = e.message; }
  // compile: `try{let <id>=X(<R's matcher param>)` | `try{let <id>=new RegExp(<matcher>)`
  const mParam = rFn.params[1];
  let site = null;
  walkNodes(rFn.body, (n) => {
    if (site || n.type !== 'TryStatement') return;
    const st = n.block.body[0];
    if (!st || st.type !== 'VariableDeclaration' || st.declarations.length !== 1) return;
    const init = st.declarations[0].init;
    if (init && (init.type === 'CallExpression' || init.type === 'NewExpression') && init.arguments.length === 1 && init.arguments[0].type === 'Identifier' && mParam && mParam.type === 'Identifier' && init.arguments[0].name === mParam.name) site = init;
  });
  if (!site) throw new Unresolved(`compile: router ${r.b.name} has no \`try{let <id>=<X>(<matcher>)\` site`);
  if (site.type === 'NewExpression') {
    if (site.callee.type !== 'Identifier' || site.callee.name !== 'RegExp') throw new Unresolved('compile: the router constructs something other than RegExp');
    roles.X = null;
  } else {
    const x = side.resolveId(r.mod, site.callee);
    if (x.kind !== 'def' || x.b.decls.length !== 1 || x.b.decls[0].type !== 'FunctionDeclaration' || !x.mod.text.slice(x.b.decls[0].start, x.b.decls[0].end).includes('new RegExp(')) throw new Unresolved('compile: the router\'s compile callee is not one function containing new RegExp(');
    roles.X = x;
  }
  // boundaries
  side.boundary = new Map();
  const aFn = roles.A.b.decls[0];
  const [p1, p2] = aFn.params;
  walkNodes(aFn.body, (n) => {
    if (n.type !== 'ConditionalExpression' || !p1 || !p2) return;
    const t = n.test;
    const c = n.alternate;
    if (t.type === 'BinaryExpression' && t.operator === '===' && t.left.type === 'Identifier' && t.left.name === p2.name && isVoid0(t.right) && isVoid0(n.consequent) &&
      c.type === 'CallExpression' && c.callee.type === 'Identifier' && c.arguments.length === 2 && c.arguments[0].type === 'Identifier' && c.arguments[0].name === p2.name && c.arguments[1].type === 'Identifier' && c.arguments[1].name === p1.name) {
      const d = side.resolveId(roles.A.mod, c.callee);
      if (d.kind === 'def') side.boundary.set(d.key, 'tool-lookup');
      else if (side.store.kind === 'raw') side.boundary.set(`global:${c.callee.name}`, 'tool-lookup');
    }
  });
  if (![...side.boundary.values()].includes('tool-lookup')) throw new Unresolved(`alias ${roles.A.b.name}: no \`<p2>===void 0?void 0:F(<p2>,<p1>)\` tool lookup`);
  // the caller's tool-name accessor: C's first statement `let <s>=F(<p1>)`. 2.1.316 made C a predicate
  // factory, `return(<s>)=>R(<s>,N(<p1>.hook_event_name,…),…)` as its whole body: the accessor moved to
  // C's callers, so C calls no accessor and there is no boundary to set. Any other shape is UNRESOLVED.
  const cFn = roles.C.b.decls[0];
  const c0 = cFn.body.body[0];
  const factory = cFn.body.body.length === 1 && c0 && c0.type === 'ReturnStatement' && c0.argument && c0.argument.type === 'ArrowFunctionExpression' &&
    c0.argument.body === cands[0].outer;
  if (c0 && c0.type === 'VariableDeclaration' && c0.declarations.length === 1 && c0.declarations[0].init && c0.declarations[0].init.type === 'CallExpression' &&
    c0.declarations[0].init.callee.type === 'Identifier' && c0.declarations[0].init.arguments.length === 1 && cFn.params[0] && c0.declarations[0].init.arguments[0].name === cFn.params[0].name) {
    const d = side.resolveId(roles.C.mod, c0.declarations[0].init.callee);
    if (d.kind === 'def') side.boundary.set(d.key, 'tool-name-accessor');
  } else if (!factory) throw new Unresolved(`caller ${roles.C.b.name}: its first statement is not \`let <s>=F(<event>)\` (the tool-name accessor), nor its whole body \`return(<s>)=>R(<s>,N(…),…)\` (the 2.1.316 predicate factory)`);
  // the router's invalid-regex logger: in R's catch, `return F(<template>),!1` — its value discarded
  walkNodes(rFn.body, (n) => {
    if (n.type !== 'CatchClause') return;
    walkNodes(n.body, (q) => {
      if (q.type === 'ReturnStatement' && q.argument && q.argument.type === 'SequenceExpression' && q.argument.expressions.length === 2 && isFalse(q.argument.expressions[1]) &&
        q.argument.expressions[0].type === 'CallExpression' && q.argument.expressions[0].callee.type === 'Identifier') {
        const d = side.resolveId(r.mod, q.argument.expressions[0].callee);
        if (d.kind === 'def') side.boundary.set(d.key, 'logger');
      }
    });
  });
  if (roles.X) {
    const xFn = roles.X.b.decls[0];
    const xp = xFn.params[0];
    walkNodes(xFn.body, (n) => {
      if (n.type === 'IfStatement' && n.test.type === 'UnaryExpression' && n.test.operator === '!' && n.test.argument.type === 'CallExpression' && n.test.argument.arguments.length === 0 && n.test.argument.callee.type === 'Identifier' &&
        n.consequent.type === 'ReturnStatement' && n.consequent.argument && n.consequent.argument.type === 'NewExpression' && n.consequent.argument.callee.name === 'RegExp' && xp && n.consequent.argument.arguments[0] && n.consequent.argument.arguments[0].name === xp.name) {
        const g = side.resolveId(roles.X.mod, n.test.argument.callee);
        if (g.kind !== 'def') throw new Unresolved('compile gate: does not resolve to a module definition');
        pinGate(side, g);
        side.boundary.set(g.key, 'gate');
        // the diskless engine: X's next statement `let <n>=F(<p>)`, reached only when the gate is true
        const blk = n.__p.type === 'BlockStatement' ? n.__p.body : [];
        const nx = blk[blk.indexOf(n) + 1];
        if (nx && nx.type === 'VariableDeclaration' && nx.declarations.length === 1 && nx.declarations[0].init && nx.declarations[0].init.type === 'CallExpression' && nx.declarations[0].init.callee.type === 'Identifier') {
          const e = side.resolveId(roles.X.mod, nx.declarations[0].init.callee);
          if (e.kind === 'def') side.boundary.set(e.key, 'diskless-engine');
        }
      }
    });
  }
  return roles;
}

function sameDefault(side, mi, node, defMi, defNode) {
  if (node.type !== 'Identifier' || defNode.type !== 'Identifier') return false;
  const a = side.resolveId(mi, node);
  const b = side.resolveId(defMi, defNode);
  return a.kind === 'def' && b.kind === 'def' && a.key === b.key;
}

function isVoid0(n) { return n && n.type === 'UnaryExpression' && n.operator === 'void' && n.argument.type === 'Literal' && n.argument.value === 0; }

const DISKLESS = /^function [\w$]+\(\)\{return (?:[\w$]+\(\)|[\w$]+)\.host\.launchOptions\.diskless\(\)\}$/;
function pinGate(side, g) {
  const fn = g.b.decls[0];
  if (g.b.decls.length !== 1 || fn.type !== 'FunctionDeclaration') throw new Unresolved(`compile gate ${g.b.name}: not one function declaration`);
  const text = g.mod.text.slice(fn.start, fn.end);
  if (DISKLESS.test(text)) return;
  const m = /^function [\w$]+\(\)\{return ([\w$]+)\(\)\}$/.exec(text);
  if (m) {
    const call = fn.body.body[0].argument.callee;
    const h = side.resolveId(g.mod, call);
    if (h.kind === 'def' && h.b.decls.length === 1 && h.b.decls[0].type === 'FunctionDeclaration' && DISKLESS.test(h.mod.text.slice(h.b.decls[0].start, h.b.decls[0].end))) return;
  }
  throw new Unresolved(`compile gate ${g.b.name}: not \`return <x>().host.launchOptions.diskless()\` directly or via one nullary delegate: ${text.slice(0, 120)}`);
}

// ---------------------------------------------------------------------------------------------
// Proofs used by the rules.

function strictBool(n) {
  switch (n.type) {
    case 'Literal': return typeof n.value === 'boolean';
    case 'UnaryExpression': return n.operator === '!';
    case 'BinaryExpression': return COMPARISON.has(n.operator);
    case 'LogicalExpression': return strictBool(n.left) && strictBool(n.right);
    case 'ConditionalExpression': return strictBool(n.consequent) && strictBool(n.alternate);
    default: return false;
  }
}

function returnsOf(fn) {
  if (fn.type === 'ArrowFunctionExpression' && fn.expression) return [{ argument: fn.body }];
  const out = [];
  (function walk(n) {
    if (n !== fn && isFunction(n)) return;
    if (n.type === 'ReturnStatement') out.push(n);
    children(n, walk);
  })(fn.body);
  return out;
}

function terminates(st) {
  if (!st) return false;
  switch (st.type) {
    case 'ReturnStatement': case 'ThrowStatement': return true;
    case 'BlockStatement': return st.body.length > 0 && terminates(st.body[st.body.length - 1]);
    case 'IfStatement': return !!st.alternate && terminates(st.consequent) && terminates(st.alternate);
    case 'TryStatement': return !st.finalizer && terminates(st.block) && (!st.handler || terminates(st.handler.body));
    default: return false;
  }
}

function cannotFallOff(fn) {
  if (fn.type === 'ArrowFunctionExpression' && fn.expression) return true;
  return terminates(fn.body);
}

class Prover {
  constructor(side) { this.side = side; this.ffMemo = new Map(); this.arrMemo = new Map(); this.assume = new Set(); }
  calleeFn(mi, callee) {
    if (callee.type === 'ArrowFunctionExpression' || callee.type === 'FunctionExpression') return { mi, fn: callee };
    if (callee.type !== 'Identifier') return null;
    const r = this.side.resolveId(mi, callee);
    if (r.kind === 'def' && r.b.decls.length === 1 && r.b.decls[0].type === 'FunctionDeclaration' && !r.b.writes.length) return { mi: r.mod, fn: r.b.decls[0] };
    return null;
  }
  fnFF(mi, fn) {
    if (this.ffMemo.has(fn)) return this.ffMemo.get(fn);
    this.ffMemo.set(fn, false); // recursion: least fixed point
    const ok = cannotFallOff(fn) && returnsOf(fn).every((r) => r.argument && this.ff(mi, r.argument));
    this.ffMemo.set(fn, ok);
    return ok;
  }
  // falsy => false
  ff(mi, n) {
    switch (n.type) {
      case 'Literal': return typeof n.value === 'boolean';
      case 'UnaryExpression': return n.operator === '!';
      case 'BinaryExpression': return COMPARISON.has(n.operator);
      case 'LogicalExpression': return n.operator === '||' ? this.ff(mi, n.right) : n.operator === '&&' ? this.ff(mi, n.left) && this.ff(mi, n.right) : false;
      case 'ConditionalExpression': return this.ff(mi, n.consequent) && this.ff(mi, n.alternate);
      case 'SequenceExpression': return this.ff(mi, n.expressions[n.expressions.length - 1]);
      case 'CallExpression': {
        if (n.callee.type === 'MemberExpression' && !n.callee.computed && ['some', 'every', 'includes'].includes(n.callee.property.name)) {
          if (this.isArray(mi, n.callee.object)) { this.assume.add(`Array.prototype.${n.callee.property.name} is unmodified`); return true; }
          return false;
        }
        const c = this.calleeFn(mi, n.callee);
        return !!c && this.fnFF(c.mi, c.fn);
      }
      default: return false;
    }
  }
  isArray(mi, n) {
    switch (n.type) {
      case 'ArrayExpression': return true;
      case 'Identifier': {
        const b = mi.bindingOf.get(n);
        if (!b || b.scope.kind === 'module' || b.writes.length || b.decls.length !== 1) return false;
        const d = b.decls[0];
        return d.type === 'VariableDeclarator' && d.id === b.idNodes[0] && !!d.init && this.isArray(mi, d.init);
      }
      case 'CallExpression': {
        const c = this.calleeFn(mi, n.callee);
        if (!c) return false;
        if (this.arrMemo.has(c.fn)) return this.arrMemo.get(c.fn);
        this.arrMemo.set(c.fn, false);
        const ok = cannotFallOff(c.fn) && returnsOf(c.fn).every((r) => r.argument && this.isArray(c.mi, r.argument));
        this.arrMemo.set(c.fn, ok);
        return ok;
      }
      default: return false;
    }
  }
}

// ---------------------------------------------------------------------------------------------
// The comparison.

function src(mi, n) { const s = mi.text.slice(n.start, n.end); return s.length > 160 ? s.slice(0, 157) + '...' : s; }

function orList(n) {
  if (n.type === 'LogicalExpression' && n.operator === '||') return [...orList(n.left), n.right];
  return [n];
}
function isFalse(n) { return (n.type === 'UnaryExpression' && n.operator === '!' && n.argument.type === 'Literal' && n.argument.value === 1) || (n.type === 'Literal' && n.value === false); }

function literalValue(n) {
  if (n.type === 'Literal' && n.regex === undefined) return { v: n.value };
  if (n.type === 'UnaryExpression' && n.operator === '!' && n.argument.type === 'Literal') return { v: !n.argument.value };
  if (isVoid0(n)) return { v: undefined };
  return null;
}

class Comparison {
  constructor(oldSide, newSide) {
    this.o = oldSide; this.n = newSide;
    this.pairs = new Map(); this.rpairs = new Map(); this.queue = [];
    this.hunks = []; this.rules = []; this.unresolved = []; this.globals = new Set();
    this.po = new Prover(oldSide); this.pn = new Prover(newSide);
    this.compared = new Set();
  }
  hunk(where, om, o, nm, n, why) {
    this.hunks.push(`${where}: ${why}${o ? ` | old: ${src(om, o)}` : ''}${n ? ` | new: ${src(nm, n)}` : ''}`);
    return false;
  }
  pairDefs(od, nd) {
    const a = this.pairs.get(od.key);
    const b = this.rpairs.get(nd.key);
    if (a === undefined && b === undefined) {
      this.pairs.set(od.key, nd.key); this.rpairs.set(nd.key, od.key);
      this.queue.push([od, nd]);
      return true;
    }
    return a === nd.key && b === od.key;
  }
  // Compare one definition pair (any module-level binding).
  compareDef(od, nd) {
    const where = `${od.b.name}~${nd.b.name}`;
    this.o.code.add(od.mod.name);
    this.n.code.add(nd.mod.name);
    const ob = this.o.boundary.get(od.key);
    const nb = this.n.boundary.get(nd.key);
    if (ob !== nb) return this.hunk(where, od.mod, od.b.decls[0], nd.mod, nd.b.decls[0], `one side is the ${ob || nb} boundary and the other is not`);
    if (od.b.writes.some((w) => !topStatement(w, od.mod.ast)) || nd.b.writes.some((w) => !topStatement(w, nd.mod.ast))) {
      const w = (od.b.writes.find((x) => !topStatement(x, od.mod.ast)) && od) || nd;
      const node = w.b.writes.find((x) => !topStatement(x, w.mod.ast));
      return this.hunk(where, w.mod, node.__p, w.mod, null, 'a closure binding is assigned inside a function');
    }
    const ods = definitionsOf(od);
    const nds = definitionsOf(nd);
    if (ods.length !== nds.length) return this.hunk(where, od.mod, ods[0], nd.mod, nds[0], `${ods.length} vs ${nds.length} definition(s)`);
    const ctx = { where, om: od.mod, nm: nd.mod, locals: new Map(), rlocals: new Map(), alias: new Map(), fold: new Map(), boundary: ob || null };
    let ok = true;
    for (let i = 0; i < ods.length; i++) ok = this.defNode(ctx, ods[i], nds[i]) && ok;
    return ok;
  }
  defNode(ctx, o, n) {
    // A declarator / assignment's binding name is the pair itself; compare the value side.
    if (o.type === 'VariableDeclarator' && n.type === 'VariableDeclarator') return this.opt(ctx, o.init, n.init);
    if (o.type === 'AssignmentExpression' && n.type === 'AssignmentExpression') return o.operator === n.operator ? this.node(ctx, o.right, n.right) : this.hunk(ctx.where, ctx.om, o, ctx.nm, n, 'different assignment operator');
    if (o.type === 'FunctionDeclaration' && n.type === 'FunctionDeclaration') return this.fn(ctx, o, n);
    if (o.type === 'ClassDeclaration' && n.type === 'ClassDeclaration') return this.opt(ctx, o.superClass, n.superClass) && this.node(ctx, o.body, n.body);
    if (o.type === 'ImportSpecifier' || n.type === 'ImportSpecifier') return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, 'an import that resolves to itself');
    return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, `definition kinds differ (${o.type} vs ${n.type})`);
  }
  opt(ctx, o, n) {
    if (!o && !n) return true;
    if (!o || !n) return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, 'present on one side only');
    return this.node(ctx, o, n);
  }
  fn(ctx, o, n) {
    if (o.async !== n.async || o.generator !== n.generator) return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, 'async/generator differs');
    // R5: one new trailing `p=<literal>`
    const topLevel = (fnNode, mi) => fnNode.type === 'FunctionDeclaration' && fnNode.id && mi.bindingOf.get(fnNode.id).scope.kind === 'module';
    if (n.params.length === o.params.length + 1 && topLevel(n, ctx.nm) && topLevel(o, ctx.om) && ctx.boundary === null) {
      const last = n.params[n.params.length - 1];
      if (last.type === 'AssignmentPattern' && last.left.type === 'Identifier' && literalValue(last.right)) {
        for (let i = 0; i < o.params.length; i++) if (!this.node(ctx, o.params[i], n.params[i])) return false;
        if (!this.r5callers(ctx, n, o.params.length)) return false;
        const pb = ctx.nm.bindingOf.get(last.left);
        if (pb.writes.length) return this.hunk(ctx.where, ctx.om, null, ctx.nm, pb.writes[0], 'R5: the new parameter is assigned');
        ctx.fold.set(pb, literalValue(last.right));
        this.rules.push(`RULE R5 unused-param ${ctx.where}: new trailing \`${src(ctx.nm, last)}\`; every reference is a direct call with <= ${o.params.length} arguments; body folded on its default`);
        return this.node(ctx, o.body, n.body);
      }
    }
    if (o.params.length !== n.params.length) return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, `${o.params.length} vs ${n.params.length} parameters`);
    for (let i = 0; i < o.params.length; i++) if (!this.node(ctx, o.params[i], n.params[i])) return false;
    // Non-literal defaults (an options object) must reach every call through the default.
    if (ctx.boundary === null && topLevel(o, ctx.om) && topLevel(n, ctx.nm)) {
      this.defaultFlow(ctx, o, this.o, ctx.om);
      this.defaultFlow(ctx, n, this.n, ctx.nm);
    }
    return this.node(ctx, o.body, n.body);
  }
  r5callers(ctx, fnNode, maxArgs) {
    if (!fnNode.id) return this.hunk(ctx.where, null, null, ctx.nm, fnNode, 'R5: anonymous function');
    const b = ctx.nm.bindingOf.get(fnNode.id);
    let refs;
    try { refs = this.n.allRefs(ctx.nm, b); } catch (e) { if (e instanceof Unresolved) { this.unresolved.push(`R5 ${ctx.where}: ${e.message}`); return false; } throw e; }
    for (const { mi, id } of refs) {
      const p = id.__p;
      if (p.type === 'ExportSpecifier') continue;
      if (p.type !== 'CallExpression' || p.callee !== id) return this.hunk(ctx.where, null, null, mi, p, `R5: a reference to ${b.name} in ${mi.name} is not a direct call`);
      if (p.arguments.some((x) => x.type === 'SpreadElement')) return this.hunk(ctx.where, null, null, mi, p, 'R5: a call spreads its arguments');
      if (p.arguments.length > maxArgs) return this.hunk(ctx.where, null, null, mi, p, `R5: a call passes ${p.arguments.length} arguments (old parameter count ${maxArgs})`);
    }
    return true;
  }
  defaultFlow(ctx, fnNode, side, mi) {
    fnNode.params.forEach((p, i) => {
      if (p.type !== 'AssignmentPattern' || p.right.type !== 'Identifier') return;
      const dr = side.resolveId(mi, p.right);
      if (dr.kind !== 'def') return;
      const fb = mi.bindingOf.get(fnNode.id);
      const memo = new Set();
      const check = (fmi, fbinding, idx, defaultNode, defMi) => {
        const key = `${fmi.name}#${fbinding.name}#${idx}`;
        if (memo.has(key)) return true;
        memo.add(key);
        let refs;
        try { refs = side.allRefs(fmi, fbinding); } catch (e) { if (e instanceof Unresolved) { this.unresolved.push(`default flow ${ctx.where}: ${e.message}`); return false; } throw e; }
        for (const { mi: rmi, id } of refs) {
          const c = id.__p;
          if (c.type === 'ExportSpecifier') continue;
          if (c.type !== 'CallExpression' || c.callee !== id) return this.hunk(ctx.where, null, null, rmi, c, `options default: ${fbinding.name} is referenced other than by a direct call`);
          if (c.arguments.some((x) => x.type === 'SpreadElement')) return this.hunk(ctx.where, null, null, rmi, c, 'options default: a call spreads its arguments');
          const arg = c.arguments[idx];
          if (!arg || isVoid0(arg)) continue;
          if (arg.type === 'Identifier') {
            const ab = rmi.bindingOf.get(arg);
            const encl = ab && ab.kind === 'param' ? ab.scope.node : null;
            const ap = encl && encl.params.find((q) => q.type === 'AssignmentPattern' && q.left.type === 'Identifier' && q.left.name === arg.name);
            if (ap && !ab.writes.length && sameDefault(side, rmi, ap.right, defMi, defaultNode)) {
              if (encl.type !== 'FunctionDeclaration' || !encl.id) return this.hunk(ctx.where, null, null, rmi, c, 'options default: threaded through a function with no name');
              if (!check(rmi, rmi.bindingOf.get(encl.id), encl.params.indexOf(ap), ap.right, rmi)) return false;
              continue;
            }
          }
          return this.hunk(ctx.where, null, null, rmi, c, `options default: a call passes argument ${idx + 1} explicitly, so ${fbinding.name} can run with a non-default options object`);
        }
        return true;
      };
      check(mi, fb, i, p.right, mi);
    });
  }
  ident(ctx, o, n) {
    const ro = this.o.resolveId(ctx.om, o);
    let rn = this.n.resolveId(ctx.nm, n);
    if (rn.kind === 'local' && ctx.alias.has(rn.b)) rn = ctx.alias.get(rn.b);
    if (ro.kind !== rn.kind) return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, `a ${ro.kind} name vs a ${rn.kind} name`);
    if (ro.kind === 'global') { if (ro.name !== rn.name) return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, `different global (${ro.name} vs ${rn.name})`); this.globals.add(ro.name); return true; }
    if (ro.kind === 'local') {
      const a = ctx.locals.get(ro.b);
      const b = ctx.rlocals.get(rn.b);
      if (a === undefined && b === undefined) { ctx.locals.set(ro.b, rn.b); ctx.rlocals.set(rn.b, ro.b); return true; }
      return a === rn.b && b === ro.b ? true : this.hunk(ctx.where, ctx.om, o, ctx.nm, n, 'a local reference is rebound');
    }
    if (ctx.boundary) {
      // Inside a boundary body: free names are paired by binding but not followed.
      const k = `B:${ro.key}`;
      const a = this.pairs.get(k);
      if (a === undefined) { this.pairs.set(k, rn.key); return true; }
      return a === rn.key ? true : this.hunk(ctx.where, ctx.om, o, ctx.nm, n, 'a boundary-body name is rebound');
    }
    return this.pairDefs(ro, rn) ? true : this.hunk(ctx.where, ctx.om, o, ctx.nm, n, `rebound: old ${ro.key} is paired with ${this.pairs.get(ro.key) || '(nothing)'}, new ${rn.key} with ${this.rpairs.get(rn.key) || '(nothing)'}`);
  }
  // R5 fold view of a new-side node.
  view(ctx, n) {
    if (!ctx.fold.size || !n) return n;
    const v = this.constOf(ctx, n);
    if (v) return { type: 'Literal', value: v.v, start: n.start, end: n.end, __folded: true };
    if (n.type === 'ConditionalExpression') { const t = this.constOf(ctx, n.test); if (t) return this.view(ctx, t.v ? n.consequent : n.alternate); }
    if (n.type === 'LogicalExpression') {
      const l = this.constOf(ctx, n.left);
      if (l) {
        if (n.operator === '||') return l.v ? { type: 'Literal', value: l.v, start: n.start, end: n.end } : this.view(ctx, n.right);
        if (n.operator === '&&') return l.v ? this.view(ctx, n.right) : { type: 'Literal', value: l.v, start: n.start, end: n.end };
      }
    }
    return n;
  }
  constOf(ctx, n) {
    if (n.type === 'Identifier') { const b = ctx.nm.bindingOf.get(n); return b && ctx.fold.has(b) ? ctx.fold.get(b) : null; }
    if (n.type === 'UnaryExpression' && n.operator === '!') { const a = this.constOf(ctx, n.argument); return a ? { v: !a.v } : null; }
    return null;
  }
  node(ctx, o, n0) {
    const n = this.view(ctx, n0);
    if (n.__folded) {
      const ov = literalValue(o);
      return ov && ov.v === n.value ? true : this.hunk(ctx.where, ctx.om, o, ctx.nm, n0, 'differs from the folded default');
    }
    // R1/R2 on `||` chains
    if ((o.type === 'LogicalExpression' && o.operator === '||') || (n.type === 'LogicalExpression' && n.operator === '||')) {
      const ol = orList(o);
      const nl = orList(n).map((x) => this.view(ctx, x));
      if (ol.length !== nl.length || ol.some((x, i) => isFalse(x) !== isFalse(nl[i]))) return this.orLists(ctx, o, n, ol, nl);
    }
    // R3: an IIFE on one side
    const iife = (x) => x.type === 'CallExpression' && x.callee.type === 'ArrowFunctionExpression' && x.arguments.length === 1 && x.callee.params.length === 1;
    if (iife(n) && !iife(o)) return this.r3(ctx, o, n, 'new');
    if (iife(o) && !iife(n)) return this.r3(ctx, o, n, 'old');
    if (o.type !== n.type) return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, `${o.type} vs ${n.type}`);
    if (o.type === 'Identifier') return this.ident(ctx, o, n);
    if (o.type === 'Literal') {
      if (o.regex || n.regex) return (o.regex && n.regex && o.regex.pattern === n.regex.pattern && o.regex.flags === n.regex.flags) ? true : this.hunk(ctx.where, ctx.om, o, ctx.nm, n, 'regex differs');
      return Object.is(o.value, n.value) && typeof o.value === typeof n.value ? true : this.hunk(ctx.where, ctx.om, o, ctx.nm, n, 'literal differs');
    }
    if (o.type === 'TemplateElement') return o.value.cooked === n.value.cooked && o.tail === n.tail ? true : this.hunk(ctx.where, ctx.om, o, ctx.nm, n, 'template text differs');
    if (isFunction(o)) return this.fn(ctx, o, n);
    if (o.type === 'BlockStatement' || o.type === 'Program' || o.type === 'StaticBlock') return this.stmts(ctx, o.body, n.body, o, n);
    if (o.type === 'SwitchCase') return this.opt(ctx, o.test, n.test) && this.stmts(ctx, o.consequent, n.consequent, o, n);
    let ok = true;
    for (const k of Object.keys(o)) {
      if (META.has(k)) continue;
      const a = o[k];
      const b = n[k];
      if (Array.isArray(a)) {
        if (!Array.isArray(b) || a.length !== b.length) return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, `${k}: ${a.length} vs ${Array.isArray(b) ? b.length : '-'} items`);
        for (let i = 0; i < a.length; i++) {
          if (!a[i] || !b[i]) { if (a[i] !== b[i]) return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, `${k}[${i}] hole`); continue; }
          ok = this.child(ctx, o, k, a[i], b[i]) && ok;
        }
      } else if (a && typeof a.type === 'string') {
        if (!b || typeof b.type !== 'string') return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, `${k} missing on one side`);
        ok = this.child(ctx, o, k, a, b) && ok;
      } else if (a !== b && !(a == null && b == null)) return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, `${k}: ${JSON.stringify(a)} vs ${JSON.stringify(b)}`);
      if (!ok) return false;
    }
    return ok;
  }
  // Identifier children that are names, not references, compare by spelling.
  child(ctx, parent, key, a, b) {
    if (a.type === 'Identifier' && b.type === 'Identifier') {
      const nameSlot = (parent.type === 'MemberExpression' && key === 'property' && !parent.computed) ||
        ((parent.type === 'Property' || parent.type === 'MethodDefinition' || parent.type === 'PropertyDefinition') && key === 'key' && !parent.computed) ||
        ((parent.type === 'LabeledStatement' || parent.type === 'BreakStatement' || parent.type === 'ContinueStatement') && key === 'label');
      if (nameSlot) return a.name === b.name ? true : this.hunk(ctx.where, ctx.om, a, ctx.nm, b, 'property name differs');
      if (ctx.om.bindingOf.has(a) && ctx.om.bindingOf.get(a) && ctx.om.bindingOf.get(a).idNodes.includes(a)) return this.declId(ctx, a, b);
    }
    return this.node(ctx, a, b);
  }
  declId(ctx, a, b) {
    const ba = ctx.om.bindingOf.get(a);
    const bb = ctx.nm.bindingOf.get(b);
    if (!bb || !bb.idNodes.includes(b)) return this.hunk(ctx.where, ctx.om, a, ctx.nm, b, 'a declaration vs a reference');
    if (ba.scope.kind === 'module' || bb.scope.kind === 'module') return true; // a module-level declaration id: the def pair itself
    const x = ctx.locals.get(ba);
    const y = ctx.rlocals.get(bb);
    if (x === undefined && y === undefined) { ctx.locals.set(ba, bb); ctx.rlocals.set(bb, ba); return true; }
    return x === bb && y === ba ? true : this.hunk(ctx.where, ctx.om, a, ctx.nm, b, 'a local declaration is paired twice');
  }
  stmts(ctx, oa, na, op, np) {
    const n = Math.min(oa.length, na.length);
    let i = 0;
    for (; i < n; i++) {
      if (oa.length !== na.length && i === oa.length - 1 && oa[i].type === 'ReturnStatement' && na.length === oa.length + 1) break;
      if (!this.node(ctx, oa[i], na[i])) return false;
    }
    if (oa.length === na.length) return true;
    // R4: old `return a1||..||ak||rest` vs new `if(a1||..||ak)return!0;return rest'`
    const ret = oa[oa.length - 1];
    const iff = na[na.length - 2];
    const ret2 = na[na.length - 1];
    if (i === oa.length - 1 && na.length === oa.length + 1 && ret.type === 'ReturnStatement' && ret.argument && iff.type === 'IfStatement' && !iff.alternate && ret2.type === 'ReturnStatement' && ret2.argument) {
      const cons = iff.consequent.type === 'BlockStatement' && iff.consequent.body.length === 1 ? iff.consequent.body[0] : iff.consequent;
      const tv = cons.type === 'ReturnStatement' && cons.argument && literalValue(cons.argument);
      const ol = orList(ret.argument);
      const tl = orList(iff.test);
      if (tv && tv.v === true && tl.length < ol.length) {
        for (let j = 0; j < tl.length; j++) {
          if (!strictBool(ol[j])) return this.hunk(ctx.where, ctx.om, ol[j], ctx.nm, tl[j], 'R4: an early-return operand is not strictly boolean');
          if (!this.node(ctx, ol[j], tl[j])) return false;
        }
        const restOld = ol.slice(tl.length);
        const rl = orList(ret2.argument).map((x) => this.view(ctx, x));
        this.rules.push(`RULE R4 early-return ${ctx.where}: \`${src(ctx.om, ret)}\` -> \`${src(ctx.nm, iff)}\` (operands strictly boolean)`);
        return this.orLists(ctx, ret.argument, ret2.argument, restOld, rl);
      }
    }
    return this.hunk(ctx.where, ctx.om, oa[i] || op, ctx.nm, na[i] || np, `${oa.length} vs ${na.length} statements`);
  }
  orLists(ctx, o, n, ol, nl) {
    const strip = (l) => l.filter((x, i) => !(isFalse(x) && i < l.length - 1));
    const so = strip(ol);
    const sn = strip(nl);
    if (so.length !== ol.length || sn.length !== nl.length) this.rules.push(`RULE R1 or-false-inserted ${ctx.where}: \`${src(ctx.om, o)}\` vs \`${src(ctx.nm, n)}\` (a non-last \`!1\` operand is value-preserving)`);
    let a = so;
    let b = sn;
    const tailFalse = (l) => l.length > 1 && isFalse(l[l.length - 1]);
    if (tailFalse(b) && !tailFalse(a)) {
      b = b.slice(0, -1);
      if (!this.chainFF(this.pn, ctx.nm, b)) return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, 'R2: `x||!1` vs `x` and x is not proved falsy=>false');
      this.rules.push(`RULE R2 or-false-trailing ${ctx.where}: \`${src(ctx.nm, n)}\` (operand proved falsy=>false)`);
    } else if (tailFalse(a) && !tailFalse(b)) {
      a = a.slice(0, -1);
      if (!this.chainFF(this.po, ctx.om, a)) return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, 'R2: `x||!1` vs `x` and x is not proved falsy=>false');
      this.rules.push(`RULE R2 or-false-trailing ${ctx.where}: \`${src(ctx.om, o)}\` (operand proved falsy=>false)`);
    }
    if (a.length !== b.length) return this.hunk(ctx.where, ctx.om, o, ctx.nm, n, `\`||\` chain of ${a.length} vs ${b.length} operands`);
    for (let i = 0; i < a.length; i++) if (!this.node(ctx, a[i], b[i])) return false;
    return true;
  }
  chainFF(prover, mi, list) { return prover.ff(mi, list[list.length - 1]); }
  r3(ctx, o, n, wrapped) {
    const [mi, call, other] = wrapped === 'new' ? [ctx.nm, n, o] : [ctx.om, o, n];
    const arrow = call.callee;
    const p = arrow.params[0];
    const x = call.arguments[0];
    const fail = (why) => this.hunk(ctx.where, ctx.om, o, ctx.nm, n, `R3: ${why}`);
    if (arrow.async || arrow.generator || !arrow.expression) return fail('the arrow is async, a generator, or has a block body');
    if (p.type !== 'Identifier' || x.type !== 'Identifier') return fail('the parameter or the argument is not a plain name');
    const pb = mi.bindingOf.get(p);
    const xb = mi.bindingOf.get(x);
    if (!xb || xb.scope.kind === 'module') return fail('the argument is not a local binding');
    if (xb.writes.length) return fail('the argument binding is reassigned');
    if (xb.kind !== 'param' && !(xb.decls[0].end <= call.start)) return fail('the argument is not declared before the call');
    if (pb.writes.length) return fail('the parameter is assigned');
    let uses = 0;
    let evalSeen = false;
    walkNodes(arrow.body, (q) => { if (q.type === 'Identifier') { if (mi.bindingOf.get(q) === pb) uses++; if (q.name === 'eval') evalSeen = true; } });
    if (!uses || evalSeen) return fail(uses ? 'the body calls eval' : 'the parameter is unused');
    const side = wrapped === 'new' ? 'n' : 'o';
    if (side === 'n') {
      ctx.alias.set(pb, this.n.resolveId(mi, x));
      this.rules.push(`RULE R3 iife-wrap ${ctx.where}: \`${src(mi, call)}\` (argument ${x.name}: local, declared before, never reassigned)`);
      return this.node(ctx, other, arrow.body);
    }
    // old side wrapped: map old p to old x by pairing locals
    const xr = this.o.resolveId(mi, x);
    if (xr.kind !== 'local') return fail('the argument is not local');
    const nx = ctx.locals.get(xr.b);
    if (!nx) return fail('the argument has no paired new binding yet');
    ctx.locals.set(pb, nx);
    this.rules.push(`RULE R3 iife-wrap ${ctx.where}: \`${src(mi, call)}\` (old side)`);
    return this.node(ctx, arrow.body, other);
  }
  run(oRoles, nRoles) {
    for (const k of ['S', 'R', 'C', 'N', 'A', 'D', 'X']) {
      const a = oRoles[k];
      const b = nRoles[k];
      if (!a && !b) continue;
      if (!a || !b) { this.hunks.push(`role ${k}: present in ${a ? 'old' : 'new'} only`); continue; }
      if (!this.pairDefs(a, b)) this.hunks.push(`role ${k}: ${a.key} / ${b.key} already paired otherwise`);
    }
    const oP = oRoles.P || [], nP = nRoles.P || [];
    if (oP.length !== nP.length) this.hunks.push(`role P: getMatchingHooks calls ${oP.length} old / ${nP.length} new matcher function(s) besides D (${[...oP, ...nP].map((d) => d.b.name).join(',') || 'none'})`);
    else oP.forEach((a, i) => { if (!this.pairDefs(a, nP[i])) this.hunks.push(`role P${i}: ${a.key} / ${nP[i].key} already paired otherwise`); });
    while (this.queue.length) {
      if (this.compared.size > MAX_MEMBERS) { this.unresolved.push(`closure exceeds ${MAX_MEMBERS} definitions; frontier: ${this.queue.slice(0, 5).map(([a, b]) => `${a.key}~${b.key}`).join(', ')}`); break; }
      const [od, nd] = this.queue.shift();
      this.compared.add(`${od.key}~${nd.key}`);
      try { this.compareDef(od, nd); } catch (e) { if (e instanceof Unresolved) this.unresolved.push(`${od.b.name}~${nd.b.name}: ${e.message}`); else throw e; }
    }
  }
}

// ---------------------------------------------------------------------------------------------
// Effects: every reference to a closure data definition is a read.

class Effects {
  constructor(side, cmp, tag) { this.side = side; this.cmp = cmp; this.tag = tag; this.paramMemo = new Map(); this.fnKeys = new Set(); this.checked = 0; }
  isFnDef(def) {
    const fnish = (v) => v && (isFunction(v) || v.type === 'ClassExpression');
    const ds = definitionsOf(def);
    return ds.length >= 1 && ds.every((d) => d.type === 'FunctionDeclaration' || d.type === 'ClassDeclaration' ||
      (d.type === 'VariableDeclarator' && (fnish(d.init) || (!d.init && ds.length > 1))) || (d.type === 'AssignmentExpression' && fnish(d.right)));
  }
  run(defs) {
    for (const d of defs) if (this.isFnDef(d)) this.fnKeys.add(d.key);
    for (const d of defs) {
      if (this.side.boundary.has(d.key)) continue;
      if (this.isFnDef(d)) continue;
      if (this.isPrimitiveConst(d)) continue;
      let refs;
      try { refs = this.side.allRefs(d.mod, d.b); } catch (e) { if (e instanceof Unresolved) { this.cmp.unresolved.push(`effects ${this.tag} ${d.key}: ${e.message}`); continue; } throw e; }
      for (const { mi, id } of refs) { this.checked++; this.ref(mi, id, d, 0); }
    }
  }
  bad(mi, node, d, why) { this.cmp.hunks.push(`effects ${this.tag} ${d.b.name} (${d.mod.name}): ${why} | at ${mi.name}: ${src(mi, node)}`); }
  // A reference node `id` to the table object itself.
  ref(mi, id, d, depth) {
    if (depth > 12) return this.bad(mi, id, d, 'value flow too deep to follow');
    if (topStatement(id, mi.ast) && this.isDefinitionWrite(mi, id)) return;
    let c = id;
    let p = c.__p;
    if (p.type === 'ExportSpecifier') return;
    // member chain rooted at the table
    let chain = 0;
    while (p.type === 'MemberExpression' && p.object === c) { chain++; c = p; p = c.__p; }
    if (chain) {
      if (p.type === 'AssignmentExpression' && p.left === c) return this.bad(mi, p, d, 'a member of it is assigned');
      if (p.type === 'UpdateExpression' || (p.type === 'UnaryExpression' && p.operator === 'delete')) return this.bad(mi, p, d, 'a member of it is updated or deleted');
      if (p.type === 'CallExpression' && p.callee === c) {
        const m = c.computed ? null : c.property.name;
        if (!m || !READ_METHODS.has(m)) return this.bad(mi, p, d, `a method other than a read is called on it (${m || 'computed'})`);
        if (m === 'test' && chain === 1 && this.regexWithState(d)) return this.bad(mi, p, d, '`.test` on a g/y regex mutates its lastIndex');
        return;
      }
      if (chain === 1 && c.computed === false && c.property.name === 'test') return this.bad(mi, c, d, '`.test` taken as a value');
      return; // an entry read out of the table: not tracked further (stated residual)
    }
    switch (p.type) {
      case 'CallExpression': {
        if (p.callee === c) return this.bad(mi, p, d, 'it is called');
        const callee = p.callee;
        if (callee.type === 'MemberExpression' && !callee.computed && callee.object.type === 'Identifier' && callee.object.name === 'Object' && !mi.bindingOf.get(callee.object) && OBJECT_READS.has(callee.property.name) && p.arguments[0] === c) return;
        if (callee.type === 'Identifier') {
          const r = this.side.resolveId(mi, callee);
          const idx = p.arguments.indexOf(c);
          if (r.kind === 'def' && this.fnKeys.has(r.key) && r.b.decls.length === 1 && r.b.decls[0].type === 'FunctionDeclaration' && idx >= 0 && !p.arguments.some((x) => x.type === 'SpreadElement')) {
            if (this.paramReadOnly(r.mod, r.b.decls[0], idx, d, depth)) return;
            return this.bad(mi, p, d, `passed to ${r.b.name}, whose parameter ${idx + 1} is not only read`);
          }
        }
        return this.bad(mi, p, d, 'passed to a function outside the closure');
      }
      case 'BinaryExpression': if (COMPARISON.has(p.operator)) return; return this.bad(mi, p, d, `used with ${p.operator}`);
      case 'TemplateLiteral': return; // interpolated: converted to a string
      case 'UnaryExpression': if (p.operator === '!' || p.operator === 'typeof' || p.operator === 'void') return; return this.bad(mi, p, d, `operator ${p.operator}`);
      case 'AssignmentPattern':
        if (p.right === c) {
          const fn = p.__p;
          if (isFunction(fn) && fn.params.includes(p) && p.left.type === 'Identifier') return this.localReadOnly(mi, mi.bindingOf.get(p.left), d, depth);
        }
        return this.bad(mi, p, d, 'used in a destructuring default');
      case 'VariableDeclarator':
        if (p.init === c && p.id.type === 'Identifier') {
          const b = mi.bindingOf.get(p.id);
          if (b.scope.kind === 'module') return this.moduleAlias(mi, b, p, d, depth);
          return this.localReadOnly(mi, b, d, depth);
        }
        return this.bad(mi, p, d, 'destructured');
      case 'AssignmentExpression':
        if (p.right === c && p.left.type === 'Identifier' && topStatement(p, mi.ast)) {
          const b = mi.bindingOf.get(p.left);
          if (b && b.scope.kind === 'module') return this.moduleAlias(mi, b, p, d, depth);
        }
        return this.bad(mi, p, d, 'assigned into another binding');
      case 'SpreadElement': if (p.__p.type === 'ArrayExpression') return; return this.bad(mi, p, d, 'spread into a call or object');
      case 'Property': case 'ArrayExpression': {
        // inside an object/array literal: allowed only when that literal is (part of) the initializer
        // of another closure data binding, whose own references are checked in turn
        let q = c;
        while (q.__p && (q.__p.type === 'Property' && q.__p.value === q || q.__p.type === 'ObjectExpression' || q.__p.type === 'ArrayExpression')) q = q.__p;
        const host = q.__p;
        const target = host && host.type === 'VariableDeclarator' && host.init === q ? host.id : host && host.type === 'AssignmentExpression' && host.right === q && topStatement(host, mi.ast) ? host.left : null;
        if (target && target.type === 'Identifier') {
          const b = mi.bindingOf.get(target);
          if (b && b.scope.kind === 'module' && this.isClosureKey(`${mi.name}#${b.name}`)) return;
        }
        return this.bad(mi, p, d, 'placed in an object or array literal outside the closure');
      }
      default: return this.bad(mi, p, d, `used as ${p.type}`);
    }
  }
  // `alias=table` at module level: allowed when the alias resolves (as an alias hop) to this very
  // definition, and then every reference to the alias is checked as a reference to the table.
  moduleAlias(mi, b, at, d, depth) {
    const key = `${mi.name}#${b.name}`;
    if (this.isClosureKey(key)) return;
    let canon;
    try { canon = this.side.followBinding(mi, b, 0); } catch (e) { if (e instanceof Unresolved) return this.bad(mi, at, d, `aliased into ${b.name}, which does not resolve: ${e.message}`); throw e; }
    if (canon.key !== d.key) return this.bad(mi, at, d, `aliased into ${b.name}, which is not in the closure`);
    this.aliasSeen = this.aliasSeen || new Set();
    if (this.aliasSeen.has(key)) return;
    this.aliasSeen.add(key);
    let refs;
    try { refs = this.side.allRefs(mi, b); } catch (e) { if (e instanceof Unresolved) { this.cmp.unresolved.push(`effects ${this.tag} alias ${key}: ${e.message}`); return; } throw e; }
    for (const r of refs) { this.checked++; this.ref(r.mi, r.id, d, depth + 1); }
  }
  // A binding declared once with a primitive literal (string, number, boolean, null, or a template with no `${}`) and
  // never written in its own module: no reference can change it — a primitive is copied, not shared, and an ESM import
  // is a read-only view, so the only writes possible are the defining module's, which `writes` lists (2026-11-21: 2.1.330's
  // REPL / Eval / Poll name constants `Eo` / `_Z` / `Ko`, reached through the pre-filter P, read as 70 false hunks).
  // A RegExp literal is an object and stays checked. Its VALUE is still compared by the pairing.
  isPrimitiveConst(d) {
    const { mod: mi, b } = d;
    if (mi.directEval || b.decls.length !== 1 || b.writes.length) return false;
    const x = b.decls[0];
    if (x.type !== 'VariableDeclarator' || x.id.type !== 'Identifier' || !x.init) return false;
    const v = x.init;
    return (v.type === 'Literal' && !v.regex && !(typeof v.value === 'object' && v.value !== null) && v.bigint === undefined)
      || (v.type === 'TemplateLiteral' && v.expressions.length === 0);
  }
  isDefinitionWrite(mi, id) { const p = id.__p; return (p.type === 'AssignmentExpression' && p.left === id) || (p.type === 'VariableDeclarator' && p.id === id); }
  isClosureKey(key) { return this.cmp.pairs.has(key) || this.cmp.rpairs.has(key); }
  regexWithState(d) {
    const ds = definitionsOf(d);
    return ds.some((x) => { const v = x.type === 'VariableDeclarator' ? x.init : x.right; return v && v.type === 'Literal' && v.regex && /[gy]/.test(v.regex.flags); });
  }
  paramReadOnly(mi, fn, idx, d, depth) {
    const key = `${mi.name}#${fn.start}#${idx}`;
    if (this.paramMemo.has(key)) return this.paramMemo.get(key);
    this.paramMemo.set(key, true);
    const p = fn.params[idx];
    const id = p && (p.type === 'Identifier' ? p : p.type === 'AssignmentPattern' && p.left.type === 'Identifier' ? p.left : null);
    if (!id) { this.paramMemo.set(key, false); return false; }
    const before = this.cmp.hunks.length;
    this.localReadOnly(mi, mi.bindingOf.get(id), d, depth + 1);
    const ok = this.cmp.hunks.length === before;
    this.paramMemo.set(key, ok);
    return ok;
  }
  localReadOnly(mi, b, d, depth) {
    if (b.writes.length) return this.bad(mi, b.writes[0], d, `its local alias ${b.name} is reassigned`);
    for (const id of mi.refs.get(b) || []) this.ref(mi, id, d, depth + 1);
  }
}

// ---------------------------------------------------------------------------------------------
// Bytes (F5).

const META_KEYS = ['src', 'bc', 'mi', 'origin', 'flags', 'sh'];
function byteChecks(side, cmp) {
  const st = side.store;
  if (st.kind === 'raw') { cmp.unresolved.push(`bytes ${side.tag}: a plain .js input carries no module table, so the cross-copy checks cannot run`); return; }
  if (st.tables.length !== 2) { cmp.unresolved.push(`bytes ${side.tag}: ${st.tables.length} embedded module table(s), 2 expected`); return; }
  if (!st.tables.every((t) => t.flags & HAS_SOURCE_HASHES)) { cmp.unresolved.push(`bytes ${side.tag}: a module table carries no per-module source hashes`); return; }
  // Linked bytecode payload (both tables flag it): the repack candidate (the first table) may carry no bytecode at
  // all, so a module whose two copies differ ONLY in that the first has none is compared, published copy against
  // the pristine build instead, on every field.
  const linked = st.tables.every((t) => t.flags & HAS_LINKED_BYTECODE_PAYLOAD);
  let oracle;
  const viaOracle = [];
  const waiting = [];
  for (const name of [...side.code].sort()) {
    const [a, b] = st.metas(name);
    if (!a || !b) { cmp.hunks.push(`bytes ${side.tag} ${name}: present in ${a ? 'the first' : 'the second'} module table only`); continue; }
    const diff = META_KEYS.filter((k) => a[k] !== b[k]);
    if (linked && a.bc === '-' && b.bc !== '-' && diff.length === 1 && diff[0] === 'bc') {
      if (oracle === undefined) {
        try { oracle = st.pristine(); } catch (e) { if (!(e instanceof Unresolved) || e.uncaptured) throw e; oracle = e; }
      }
      if (oracle instanceof Unresolved) { waiting.push(name); continue; }
      const p = oracle.meta(name);
      if (!p) { cmp.hunks.push(`bytes ${side.tag} ${name}: absent from the pristine build ${oracle.label}`); continue; }
      const pd = META_KEYS.filter((k) => b[k] !== p[k]);
      if (pd.length) cmp.hunks.push(`bytes ${side.tag} ${name}: the published module table and the pristine build ${oracle.label} differ in ${pd.join(', ')} (a locally edited module?)`);
      else if (!b.sh) cmp.hunks.push(`bytes ${side.tag} ${name}: zeroed per-module source hash`);
      else viaOracle.push(name);
      continue;
    }
    if (diff.length) cmp.hunks.push(`bytes ${side.tag} ${name}: the two embedded module tables differ in ${diff.join(', ')} (a locally edited module?)`);
    else if (!a.sh) cmp.hunks.push(`bytes ${side.tag} ${name}: zeroed per-module source hash`);
  }
  if (waiting.length) cmp.unresolved.push(`bytes ${side.tag}: ${waiting.length} module(s) carry bytecode only in the published table (linked bytecode payload) and need the pristine build to compare: ${oracle.message}`);
  if (viaOracle.length) (cmp.oracles || (cmp.oracles = [])).push(`ORACLE ${side.tag} pristine ${oracle.label} sha256 ${oracle.sha256.slice(0, 16)}… matched the published table on ${viaOracle.length} module(s) whose first-table copy carries no bytecode`);
}

// ---------------------------------------------------------------------------------------------
// Verdict.

// INERT_STATS=1: after each verdict, one stderr line counting module states and statement parses per verdict;
// `dup` counts any made twice (the analysed-once-per-verdict invariant; the inert probe's identity cell reads it).
function verdict(oldPath, newPath) {
  const shared = { states: new Map(), stats: process.env.INERT_STATS ? { states: new Map(), parses: new Map() } : null };
  try { return verdictIn(shared, oldPath, newPath); } finally {
    if (shared.stats) {
      const dup = (m) => [...m.values()].filter((c) => c > 1).length;
      process.stderr.write(`STATS states ${shared.stats.states.size} dup ${dup(shared.stats.states)} parses ${shared.stats.parses.size} dup ${dup(shared.stats.parses)}\n`);
    }
  }
}

function verdictIn(shared, oldPath, newPath) {
  const lines = [`cert ${CERT}`, `old ${oldPath}`, `new ${newPath}`];
  let cmp = null;
  let nRolesKept = null;
  let o = null;
  let n = null;
  try {
    o = new Side(openStore(oldPath), 'old', shared);
    n = new Side(openStore(newPath), 'new', shared);
    const or = resolveRoles(o);
    const nr = resolveRoles(n);
    nRolesKept = nr;
    lines.push(`roles old ${['S', 'R', 'C', 'N', 'A', 'D', 'X'].map((k) => `${k}=${or[k] ? or[k].b.name : '-'}`).join(' ')}`);
    lines.push(`roles new ${['S', 'R', 'C', 'N', 'A', 'D', 'X'].map((k) => `${k}=${nr[k] ? nr[k].b.name : '-'}`).join(' ')}`);
    cmp = new Comparison(o, n);
    for (const [tag, rs] of [['old', or], ['new', nr]]) if (rs.dMissing) cmp.unresolved.push(`${tag} ${rs.dMissing}`);
    cmp.run(or, nr);
    const oDefs = [];
    const nDefs = [];
    for (const [od, nd] of collectPairs(cmp)) { oDefs.push(od); nDefs.push(nd); }
    new Effects(o, cmp, 'old').run(oDefs);
    new Effects(n, cmp, 'new').run(nDefs);
    byteChecks(o, cmp);
    byteChecks(n, cmp);
    lines.push(`closure ${cmp.compared.size} definition pair(s) in ${new Set(nDefs.map((d) => d.mod.name)).size} new module(s); code checked in modules: old ${o.code.size}, new ${n.code.size}`);
    if (cmp.oracles) lines.push(...cmp.oracles);
    for (const [k, v] of n.boundary) lines.push(`BOUNDARY ${v} ${k}`);
    lines.push(...cmp.rules);
    for (const a of new Set([...cmp.po.assume, ...cmp.pn.assume])) lines.push(`ASSUME ${a}`);
    if (cmp.globals.size) lines.push(`ASSUME globals unmodified: ${[...cmp.globals].sort().join(' ')}`);
  } catch (e) {
    if (!(e instanceof Unresolved)) throw e;
    if (!cmp) { lines.push(`UNRESOLVED ${e.message}`, 'RESIDUAL readable-source', 'VERDICT unresolved'); return { code: 2, lines }; }
    cmp.unresolved.push(e.message);
  }
  for (const h of cmp.hunks) lines.push(`HUNK ${h}`);
  for (const u of cmp.unresolved) lines.push(`UNRESOLVED ${u}`);
  lines.push('RESIDUAL readable-source: proves the readable source changed harmlessly; trusts bun and the vendor that the cached bytecode beside it is a compile of that source; the callees of the five boundaries are not followed: the tool registry behind the tool lookup, model-name canonicalisation behind the tool-name accessor (Pre/PostModelSwitch only), a logger that throws or writes routing state, CC\'s regex subset engine (diskless only); values read out of a table are not tracked');
  if (cmp.oracles) lines.push('RESIDUAL pristine-oracle: where the first module table carries no bytecode (a linked bytecode payload), the published table is compared with the pristine build kept beside the patch, trusted as the vendor\'s because its sha256 is bound to its file name and, for the build clodex patched last, to the patch state');
  if (cmp.hunks.length) { lines.push('VERDICT not-harmless'); return { code: 1, lines }; }
  if (cmp.unresolved.length) { lines.push('VERDICT unresolved'); return { code: 2, lines }; }
  lines.push('VERDICT harmless');
  return { code: 0, lines, o, n, cmp, roles: nRolesKept };
}

// The compared definition pairs, rebuilt from their keys (boundary-body name pairs, `B:`, excluded).
function collectPairs(cmp) {
  const out = [];
  for (const [ok, nk] of cmp.pairs) if (!ok.startsWith('B:')) out.push([cmp.o.defByKey(ok), cmp.n.defByKey(nk)]);
  return out;
}

Side.prototype.defByKey = function defByKey(key) {
  const i = key.lastIndexOf('#');
  const mi = this.mod(key.slice(0, i));
  const b = mi.moduleScope.vars.get(key.slice(i + 1));
  return { kind: 'def', mod: mi, b, key };
};

// ---------------------------------------------------------------------------------------------
// Capture: a fixture holding exactly what a verdict on this build reads.

function capture(binary, build, outdir) {
  const r = verdict(binary, binary);
  if (r.code !== 0) { process.stdout.write(r.lines.join('\n') + '\n'); throw new Unresolved(`capture: the build's self-comparison is not harmless (exit ${r.code})`); }
  const store = r.n.store;
  // A pair verdict can also enumerate the callers of a role function (a new parameter, R5), which a
  // self-comparison never does: read them now so the fixture holds them. Helpers' callers are not
  // captured (repo weight): a cell that changes a helper's parameters reads UNRESOLVED on a fixture.
  for (const role of Object.values(r.roles)) {
    if (!role) continue;
    const d = role;
    if (d.b && d.b.decls.some((x) => x.type === 'FunctionDeclaration')) {
      try { r.n.allRefs(d.mod, d.b); } catch (e) { if (!(e instanceof Unresolved)) throw e; process.stdout.write(`note: callers of ${d.key} not enumerable (${e.message}); a pair verdict that needs them reads unresolved\n`); }
    }
  }
  const names = new Set([...r.o.store.accessed, ...store.accessed]);
  fs.mkdirSync(outdir, { recursive: true });
  const modules = {};
  let i = 0;
  for (const name of store.order) {
    if (!names.has(name)) continue; // metadata is hashed on first read: read only the captured modules'
    const file = `m${String(i++).padStart(3, '0')}.js.gz`;
    fs.writeFileSync(path.join(outdir, file), zlib.gzipSync(Buffer.from(store.text(name), 'utf8'), { level: 9 }));
    modules[name] = { file, meta: store.metas(name) };
  }
  const importers = {};
  for (const [k, v] of store.importerIdx) importers[k] = v;
  const j = { format: FIXTURE_FORMAT, build, binarySha256: shaFile(binary), captured: new Date().toISOString().slice(0, 10), tableFlags: store.tables.map((t) => t.flags), order: store.order, modules, importers };
  // A verdict that compared against the pristine build reads it again on the fixture: record its metadata for every
  // captured module (null: the pristine build lacks it), so the fixture stays hermetic.
  if (r.cmp.oracles) {
    const p = store.pristine();
    j.pristine = { file: path.basename(p.label), sha256: p.sha256, tableFlags: [p.flags], modules: {} };
    for (const name of Object.keys(modules)) j.pristine.modules[name] = p.meta(name);
  }
  fs.writeFileSync(path.join(outdir, 'modules.json'), JSON.stringify(j) + '\n');
  return { written: i };
}

function bundle(dir, out) {
  const st = fixtureStore(dir);
  const captured = JSON.parse(fs.readFileSync(path.join(dir, 'modules.json'), 'utf8')).modules;
  const parts = [];
  for (const name of st.order) if (captured[name]) parts.push(st.text(name));
  fs.writeFileSync(out, parts.join('\n'));
}

function main(argv) {
  try {
    if (argv[0] === '--capture' && argv.length === 4) {
      const r = capture(argv[1], argv[2], argv[3]);
      process.stdout.write(`captured ${r.written} module(s) into ${argv[3]}\n`);
      return 0;
    }
    if (argv[0] === '--bundle' && argv.length === 3) { bundle(argv[1], argv[2]); return 0; }
    if (argv[0] === '--batch' && argv.length === 2) {
      for (const line of fs.readFileSync(argv[1], 'utf8').split('\n')) {
        if (!line.trim() || line.startsWith('#')) continue;
        const [label, a, b] = line.split('\t');
        let r;
        try { r = verdict(a, b); } catch (e) { if (e instanceof Unresolved) r = { code: 2, lines: [`UNRESOLVED ${e.message}`, 'VERDICT unresolved'] }; else throw e; }
        process.stdout.write(`=== ${label}\n${r.lines.join('\n')}\nEXIT ${r.code}\n`);
      }
      return 0;
    }
    if (argv.length !== 2 || argv[0].startsWith('--')) {
      process.stderr.write('usage: cc-matcher-routing-inert.js <old> <new> | --batch <pairs.tsv> | --capture <binary> <build> <outdir> | --bundle <fixture-dir> <out.js>\n');
      return 64;
    }
    const r = verdict(argv[0], argv[1]);
    process.stdout.write(r.lines.join('\n') + '\n');
    return r.code;
  } catch (e) {
    if (e instanceof Unresolved) { process.stdout.write(`UNRESOLVED ${e.message}\nVERDICT unresolved\n`); return 2; }
    throw e;
  }
}

if (require.main === module) process.exitCode = main(process.argv.slice(2));
module.exports = { verdict, openStore, Unresolved, FastParser, acorn, HAS_LINKED_BYTECODE_PAYLOAD };
