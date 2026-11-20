#!/usr/bin/env node
'use strict';
// cc-managed-settings-fingerprint.js — rename-proof fingerprint of how one Claude Code build
// reads MANAGED settings: the facts HP-070 records and scripts/lib/mod-policy.js mirrors.
//
// WHY. mod-policy.js re-implements CC's managed-settings read (root, drop-in filter and order,
// deep merge, tier precedence, the allowManagedModsOnly predicate) so the status line can say
// whether the mod policy is in force. A CC release that changes any of those leaves every probe
// green while the token lies. This fingerprint is diffed per installed build by
// scripts/verify-cc-managed-settings.sh, which /ccup's per-bump checks run at install time.
//
// HOW. Each SECTION starts from a stable literal anchor (a real string or property name, never a
// minified identifier), takes the enclosing `function`, and follows minified calls by name where
// the fact lives in a helper (the override stub, the drop-in filter, the merge customizer). The
// code is then NORMALIZED: keywords, property accesses (`.name`, `?.name`) and object keys
// (`{key:` / `,key:`) stay as written, and every other identifier is NUMBERED by first appearance
// within the one emitted function (`_0`, `_1`, …; template interpolations share the function's
// numbering; allocator: scripts/lib/ident-numbering.js). A consistent minifier rename therefore
// reads identical, while a changed binding (`P===up` → `P===P`, `r(B)` → `r(up)`) or a changed
// operator or literal does not. Output is one line per statement, `<section> <normalized
// statement>`, so a drift diff reads as code. User-facing message text stays in on purpose.
//
// LINKS. A swapped callee is invisible to numbering when the old name was used once. So every
// reference from one watched function to another emits a name-free line, `link <a> calls <b>`
// (or `reads` for a non-call reference), and only after resolving the reference to the very
// definition the other section fingerprints. `filetier` calling a different transform drops
// `link filetier calls transform` and reads as DRIFT. Calls to functions no section watches are
// covered by numbering only.
//
// RESOLUTION, FAIL CLOSED. A name is looked up in its RESOLUTION WINDOW: the module it is used in
// (CC ships ES-module chunks, each opening with a `// @bun` header) within its bundle copy (one
// COPY_ANCHOR hit per copy; copies split at the module header ending the widest gap between two
// hits, which in a real build is the bytecode blob between the two source regions). A name the
// module imports is followed to the one module of that copy that exports it. A second
// definition of the name in
// the window (`function NAME(`, `var|let|const NAME=`, `,NAME=`), no definition, or an export
// found in more or fewer than one module is an EMPTY result (exit 2), never a guess. Residual:
// one wrong definition (the call names a parameter that shadows a module-level function) still
// resolves; only a real parser settles that.
//
// SECTIONS (CC 2.1.302 names in brackets, for orientation only — they change every build):
//   root        the managed-root resolver; Linux falls through to "/etc/claude-code"      [jE]
//   override    the env-override helper that resolver calls first; stubbed                [HUo]
//   loader      the file tier: base file, then the sorted, filtered managed-settings.d    [r9n]
//   filter      the drop-in dirent filter, and the name filter it calls                   [R7s, bne]
//   apply       the per-document wrapper between loader and merge (2.1.327+: snapshot, merge,
//               roll back a document whose apply throws); absent while the loader calls merge  [Ds]
//   merge       one document merged into the accumulator                                  [Ss]
//   customizer  the deep-merge customizer (arrays concat-unique, named exceptions)        [S3]
//   predicate   the allowManagedModsOnly test, the path helper it calls (followed by name,
//               across an import since 2.1.327), that helper's step, and the path literal   [xe]
//   wsl         WSL inheritance: the Windows root replaces /etc when it has content       [Xu]
//   filetier    the file tier's entry point: the diskless guard, the org-only restrict-only
//               transform and the held-document merge around the wsl function             [mTe]
//               Reached three ways — the fallback `<ctx>.file?.()??NAME(<ctx>)`, and the
//               context factory's `file=()=>NAME(` / `file:()=>NAME(` — and EVERY such site in
//               a copy must resolve to the same function. A `filetier site` line counts each
//               site shape, so an inline binding that bypasses the function reads as DRIFT.
//   tiers       the tier-order expression and the resolver (first wins unless "merge")   [Sp]
//   transform   the org-session restrict-only transform of one document                   [Uw]
//   transformdiff  which keys the transform changed; none means the document is kept      [zw]
//   optcollect  the policy-option collector the transform calls                           [bqs]
//   optplugins  the plugin identities whose options are gathered, `[...id,vt]`, taken from
//               optcollect through 2.1.325 and from optfilter since 2.1.327     [id, vt, cHe]
//   optfilter   the loop over the option-name table that keeps accepted values            [br]
//   optaccept   the acceptance test (`false` is dropped), as the option rules hold it     [ld]
//   optnames    the option-name table (`policyModOptions` holds allowManagedModsOnly)     [Zn]
//   orgask      the organization-session answer the context exposes as asksOrganization   [hun]
//   orgflag     the feature-flagged ask installed into that answer, and its installer    [Cq, A]
//   orgsource   the entrypoint test behind the answer                          [dm, cS, uN, H3]
//   entrylist   the entrypoint list that test reads, and the set built from it        [i, HXn]
//   heldselect  the held-document selection that checks the answer                   [rne, I3n]
//               2.1.325 reaches it through zero-argument hops behind a constant guard; every hop
//               and the guard are fingerprinted here (the file tier's own constant guard under filetier)
//   link        the name-free call / read edges between the sections above
//   literal     presence of the Windows root, the remote cache name, the parse-drop message
//
// ONE EXECUTABLE MAY HOLD THE BUNDLE MORE THAN ONCE (2.1.270 onward; 2.1.302 twice). Every
// occurrence of an anchor is fingerprinted and identical results collapse; a DIFFERENT copy is
// emitted too, so it surfaces as a drift rather than being silently dropped. Distinct results
// are emitted in sorted order, so two copies swapping places is not a drift.
//
// Usage: node cc-managed-settings-fingerprint.js <exe>
//        node cc-managed-settings-fingerprint.js --deps   (every file this extractor loads, one
//        per line — the verifier hashes them into its cached-verdict key)
// Exit 0 with the snapshot on stdout; exit 2 when any anchor stops matching or a name does not
// resolve to exactly one definition (stderr names it) — never a clean result.
// The 2.1.327 re-anchor and the `apply` section carry out the decision this release records:
/*
presteer-evidence: reports/2026-11-18-presteer-cc-2-1-327-adoption-evidence/presteer-release-1.json
*/
const fs = require('fs');
const { createNumbering } = require('./ident-numbering');

const KW = new Set(('function let const var return if else for of in while do switch case default '
  + 'break continue try catch finally throw new typeof instanceof void delete async await yield '
  + 'class extends this null true false undefined').split(' '));
const TOKEN = /\s+|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`|[A-Za-z_$][\w$]*|\d[\w.]*|\?\.|\.\.\.|[=!]==|&&|\|\||\?\?=?|=>|[<>]=|\+\+|--|[-+*/%&|^]=|[\s\S]/y;

function tokenize(src) {
  const out = [];
  TOKEN.lastIndex = 0;
  let m;
  while (TOKEN.lastIndex < src.length && (m = TOKEN.exec(src))) {
    if (!/^\s+$/.test(m[0])) out.push(m[0]);
  }
  return out;
}

const isIdent = (tok) => /^[A-Za-z_$][\w$]*$/.test(tok) && !KW.has(tok);

// An identifier in a NAME position: not a property access and not an object key.
function isNameAt(t, i) {
  if (!isIdent(t[i])) return false;
  const prev = t[i - 1];
  if (prev === '.' || prev === '?.') return false;
  if ((prev === '{' || prev === ',') && t[i + 1] === ':') return false;
  return true;
}

// Identifiers inside a template literal's `${…}` are minified names too (2.1.286 → 2.1.287
// renamed one and read as a drift until this was added), so interpolations normalize as well,
// with the enclosing function's numbering. An interpolation is bounded by brace depth, not by
// the first `}`: 2.1.309 renamed the local in `${i.map(({key:c})=>c).join(", ")}`, and the old
// `[^{}]*` pattern skipped any interpolation holding a brace, so the rename read as a drift. An
// escaped `\${` is template text. An interpolation that does not close stays as written.
function interpolationEnd(s, from) {
  let depth = 1;
  for (let i = from; i < s.length; i++) {
    const c = s[i];
    if (c === '"' || c === "'") {
      for (i++; i < s.length && s[i] !== c; i++) if (s[i] === '\\') i++;
    } else if (c === '{') depth++;
    else if (c === '}' && --depth === 0) return i;
  }
  return -1;
}

function normalizeTemplate(tok, num) {
  let out = '';
  for (let i = 0; i < tok.length;) {
    if (tok[i] === '\\') { out += tok.slice(i, i + 2); i += 2; continue; }
    if (tok[i] === '$' && tok[i + 1] === '{') {
      const end = interpolationEnd(tok, i + 2);
      if (end < 0) return out + tok.slice(i);
      out += '${' + normalizeTokens(tokenize(tok.slice(i + 2, end)), num).join(' ') + '}';
      i = end + 1;
      continue;
    }
    out += tok[i++];
  }
  return out;
}

function normalizeTokens(t, num) {
  return t.map((tok, i) => {
    if (tok[0] === '`') return normalizeTemplate(tok, num);
    return isNameAt(t, i) ? num(tok) : tok;
  });
}

// One line per statement: break after a `;`, `{` or `}` TOKEN (never inside a string). One
// numbering scope per call — callers pass one function (or one declaration) at a time.
function normalize(src) {
  const out = normalizeTokens(tokenize(src), createNumbering());
  const lines = [];
  let cur = '';
  for (let i = 0; i < out.length; i++) {
    const a = out[i];
    const b = out[i + 1];
    cur += a;
    if (a === ';' || a === '{' || a === '}') { lines.push(cur.trim()); cur = ''; continue; }
    if (b !== undefined && /[\w$"'`]$/.test(a) && /^[\w$"'`]/.test(b)) cur += ' ';
  }
  if (cur.trim()) lines.push(cur.trim());
  return lines.filter(Boolean);
}

// Every offset of `needle` in `buf`, optionally within [lo, hi).
function offsets(buf, needle, lo = 0, hi = buf.length) {
  const out = [];
  const n = Buffer.from(needle, 'latin1');
  for (let i = buf.indexOf(n, lo); i !== -1 && i < hi; i = buf.indexOf(n, i + 1)) out.push(i);
  return out;
}

const WINDOW = 96 * 1024;
const text = (buf, a, b) => buf.toString('latin1', Math.max(0, a), Math.min(buf.length, b));
// One hit per bundle copy (the loader's accumulator literal); see copyOf for the split.
const COPY_ANCHOR = '{merged:{},found:!1';
const MODULE_HEADER = '// @bun';

// Brace-walk one function from `start` (the `f` of `function`); returns its source or null.
function functionAt(buf, start) {
  const src = text(buf, start, start + WINDOW);
  let depth = 0;
  let seen = false;
  TOKEN.lastIndex = 0;
  let m;
  while (TOKEN.lastIndex < src.length && (m = TOKEN.exec(src))) {
    if (m[0] === '{') { depth++; seen = true; }
    else if (m[0] === '}' && seen && --depth === 0) return src.slice(0, TOKEN.lastIndex);
  }
  return null;
}

// One declarator from `start` (the first character of NAME in `NAME=`): up to the `,` or `;` at
// depth 0, or the bracket that closes its enclosing list. Returns `NAME=<initializer>` or null.
function declaratorAt(buf, start) {
  const src = text(buf, start, start + WINDOW);
  let depth = 0;
  TOKEN.lastIndex = 0;
  let m;
  let end = -1;
  while (TOKEN.lastIndex < src.length && (m = TOKEN.exec(src))) {
    const tok = m[0];
    if (tok === '(' || tok === '[' || tok === '{') depth++;
    else if (tok === ')' || tok === ']' || tok === '}') { if (--depth < 0) { end = m.index; break; } }
    else if (depth === 0 && (tok === ',' || tok === ';')) { end = m.index; break; }
  }
  return end > 0 ? src.slice(0, end) : null;
}

const fnName = (src) => (/^function ([\w$]+)\(/.exec(src) || [])[1] || null;

// The innermost `function` that encloses offset `at`, as a definition record.
function enclosingFunction(buf, at) {
  const head = text(buf, at - WINDOW, at);
  const base = Math.max(0, at - WINDOW);
  for (let i = head.lastIndexOf('function '); i !== -1; i = head.lastIndexOf('function ', i - 1)) {
    const fn = functionAt(buf, base + i);
    if (fn && base + i + fn.length > at) return { off: base + i, src: fn, name: fnName(fn) };
    if (i === 0) break;
  }
  return null;
}

const reEsc = (s) => s.replace(/[$]/g, '\\$');

// Per-buffer lookup state: module bounds, copy bounds, cached module text, import and export tables.
function context(buf) {
  const headers = offsets(buf, MODULE_HEADER);
  const copies = offsets(buf, COPY_ANCHOR);
  const textCache = new Map();
  const importCache = new Map();
  const exportCache = new Map();

  function moduleOf(at) {
    let lo = 0;
    let hi = buf.length;
    let a = 0;
    let b = headers.length - 1;
    while (a <= b) {
      const mid = (a + b) >> 1;
      if (headers[mid] <= at) { lo = headers[mid]; a = mid + 1; } else { hi = headers[mid]; b = mid - 1; }
    }
    return [lo, hi];
  }
  // Where copy k ends and copy k+1 begins: the module header that ends the widest gap between
  // copy k's anchor and the headers before copy k+1's anchor (in a real build, the bytecode blob
  // between the two source regions; in a fixture, the rest of the first copy). With no header
  // between them, the midpoint.
  const bounds = [0];
  for (let k = 0; k + 1 < copies.length; k++) {
    const a = copies[k];
    const b = copies[k + 1];
    let best = -1;
    let bestGap = -1;
    let prev = a;
    for (const h of headers) {
      if (h <= a) continue;
      if (h >= b) break;
      if (h - prev > bestGap) { bestGap = h - prev; best = h; }
      prev = h;
    }
    bounds.push(best === -1 ? (a + b) >> 1 : best);
  }
  bounds.push(buf.length);
  function copyOf(at) {
    for (let k = 0; k + 1 < bounds.length; k++) if (at < bounds[k + 1]) return [bounds[k], bounds[k + 1]];
    return [bounds[bounds.length - 2], buf.length];
  }
  function windowOf(at) {
    const [a, b] = moduleOf(at);
    const [c, d] = copyOf(at);
    return [Math.max(a, c), Math.min(b, d)];
  }
  function textOf(lo, hi) {
    const k = `${lo}:${hi}`;
    if (!textCache.has(k)) textCache.set(k, text(buf, lo, hi));
    return textCache.get(k);
  }
  // Every definition of `name` in [lo, hi): `function NAME(`, `var|let|const NAME=`, `,NAME=`.
  function defsIn(lo, hi, name) {
    const t = textOf(lo, hi);
    const e = reEsc(name);
    const re = new RegExp(`(?:^|[^\\w$.])(function )${e}\\(|(?:^|[^\\w$.])(?:var|let|const) (${e})=(?![=>])|,(${e})=(?![=>])`, 'g');
    const out = [];
    let m;
    while ((m = re.exec(t))) {
      if (m[1]) out.push({ kind: 'function', off: lo + m.index + m[0].indexOf('function ') });
      else out.push({ kind: 'var', off: lo + m.index + m[0].lastIndexOf(name + '=') });
      re.lastIndex = m.index + 1;
    }
    return out;
  }
  function materialize(d, name) {
    const src = d.kind === 'function' ? functionAt(buf, d.off) : declaratorAt(buf, d.off);
    return src ? { name, kind: d.kind, off: d.off, src } : null;
  }
  function importsOf(lo, hi) {
    const k = `${lo}:${hi}`;
    if (!importCache.has(k)) {
      const map = new Map();
      for (const m of textOf(lo, hi).matchAll(/import\{([^}]*)\}from"/g)) {
        for (const spec of m[1].split(',')) {
          const [exp, local] = spec.trim().split(/\s+as\s+/);
          if (exp) map.set((local || exp).trim(), exp.trim());
        }
      }
      importCache.set(k, map);
    }
    return importCache.get(k);
  }
  function exportsOf(lo, hi) {
    const k = `${lo}:${hi}`;
    if (!exportCache.has(k)) {
      const map = new Map();
      for (const at of offsets(buf, 'export{', lo, hi)) {
        const close = buf.indexOf('}', at);
        if (close === -1 || close - at > 65536) continue;
        for (const spec of text(buf, at + 7, close).split(',')) {
          const [local, exp] = spec.trim().split(/\s+as\s+/);
          if (!local) continue;
          const key = (exp || local).trim();
          if (!map.has(key)) map.set(key, []);
          map.get(key).push({ at, local: local.trim() });
        }
      }
      exportCache.set(k, map);
    }
    return exportCache.get(k);
  }
  const resolved = new Map();
  // The one definition `name` refers to when used at `at`: { def } or { err }.
  function resolve(name, at) {
    const [lo, hi] = windowOf(at);
    const key = `${name}@${lo}:${hi}`;
    if (resolved.has(key)) return resolved.get(key);
    let r;
    const local = defsIn(lo, hi, name);
    if (local.length > 1) r = { err: `${name} is defined ${local.length} times in its window` };
    else if (local.length === 1) {
      const def = materialize(local[0], name);
      r = def ? { def } : { err: `${name}: its definition does not bound` };
    } else {
      const exp = importsOf(lo, hi).get(name);
      if (!exp) r = { err: `${name} has no definition in its window and is not imported` };
      else {
        const [clo, chi] = copyOf(at);
        const from = (exportsOf(clo, chi).get(exp) || []);
        if (from.length !== 1) r = { err: `${name} is imported, and ${from.length} modules of this copy export ${exp}` };
        else {
          const [mlo, mhi] = windowOf(from[0].at);
          const defs = defsIn(mlo, mhi, from[0].local);
          const def = defs.length === 1 && materialize(defs[0], from[0].local);
          r = def ? { def } : { err: `${name} is imported, and its exporting module defines ${from[0].local} ${defs.length} times` };
        }
      }
    }
    resolved.set(key, r);
    return r;
  }
  return { resolve, copyOf };
}

const MISSING = [];
function need(v, what) { if (!v) MISSING.push(what); return v; }

function sectionsAt(buf) {
  MISSING.length = 0;
  const ctx = context(buf);
  const lines = [];
  const watched = [];
  const emit = (section, src) => { for (const l of normalize(src)) lines.push(`${section} ${l}`); };
  // Emit one definition and remember it, so links can be checked against it. A definition is
  // emitted once per anchor occurrence even when two paths reach it.
  let emittedHere = new Set();
  let hereDefs = [];
  const emitDef = (section, def) => {
    if (!def || emittedHere.has(`${section}@${def.off}`)) return def;
    emittedHere.add(`${section}@${def.off}`);
    emit(section, def.src);
    const w = { section, ...def };
    watched.push(w);
    hereDefs.push(w);
    return def;
  };
  const resolveNeed = (name, at, what) => {
    const r = ctx.resolve(name, at);
    return need(r.def, `${what}: ${r.err}`) || null;
  };
  const each = (anchor, what, fn) => {
    const offs = offsets(buf, anchor);
    if (!need(offs.length, `${what}: anchor ${JSON.stringify(anchor)}`)) return;
    const blocks = new Set();
    for (const off of offs) {
      const before = lines.length;
      emittedHere = new Set();
      hereDefs = [];
      fn(off);
      const got = lines.splice(before).join('\n');
      if (got) blocks.add(got);
    }
    for (const b of [...blocks].sort()) lines.push(...b.split('\n'));
  };
  // Calls named in a function body, in order of first appearance.
  const callees = (src) => {
    const t = tokenize(src);
    const out = [];
    for (let i = 1; i < t.length; i++) if (t[i + 1] === '(' && isNameAt(t, i) && !out.includes(t[i])) out.push(t[i]);
    return out;
  };
  // The declarations a declaration's initializer names (one level), resolved where it sits.
  // Unresolvable names (globals such as Set) are skipped; a lost one reads as a missing line.
  const followDecl = (section, def) => {
    if (!def || def.kind !== 'var') return;
    const t = tokenize(def.src.slice(def.name.length + 1));
    const names = [];
    for (let i = 0; i < t.length; i++) {
      if (t[i][0] === '`') for (const m of t[i].matchAll(/\$\{([\w$]+)\}/g)) names.push(m[1]);
      else if (isNameAt(t, i)) names.push(t[i]);
    }
    for (const n of names) {
      const r = ctx.resolve(n, def.off);
      if (r.def && r.def.kind === 'var') emitDef(section, r.def);
    }
  };

  each('return"/etc/claude-code"', 'root', (off) => {
    const root = need(enclosingFunction(buf, off), 'root: enclosing function');
    if (!root) return;
    emitDef('root', root);
    const callee = need((/\{let [\w$]+=([\w$]+)\(\);if\(/.exec(root.src) || [])[1], 'override: callee name in root');
    if (callee) emitDef('override', resolveNeed(callee, root.off, 'override'));
  });

  each('{merged:{},found:!1', 'loader', (off) => {
    const loader = need(enclosingFunction(buf, off), 'loader: enclosing function');
    if (!loader) return;
    emitDef('loader', loader);
    // How each document reaches the merge. Through 2.1.325 the loader calls it directly; 2.1.327
    // routes every document through a wrapper that snapshots the accumulator, merges, and on a throw
    // rolls back and records the document as not applied (the 2.1.326 fix). That wrapper decides
    // which documents contribute, so it is fingerprinted as `apply`. One hop at most; none is EMPTY.
    const isMerge = (d) => !!d && d.src.includes('.floors.has(') && d.src.includes('.merged=');
    let reaches = false;
    for (const n of callees(loader.src).filter((x) => x !== loader.name)) {
      const d = ctx.resolve(n, loader.off).def;
      if (!d || d.kind !== 'function') continue;
      if (isMerge(d)) { reaches = true; continue; }
      if (callees(d.src).some((m) => m !== d.name && isMerge(ctx.resolve(m, d.off).def))) { emitDef('apply', d); reaches = true; }
    }
    need(reaches, 'apply: the loader reaches no merge, directly or through one wrapper');
    // Keyed on the readdirSync call, not on a trailing `.map(`: 2.1.292 binds the filtered
    // listing to a local (`let S=…readdirSync(p).filter(F);h=S.map(…)`) to also collect the
    // non-regular names for its link check, and `.filter(F).map(` stopped matching.
    const f1 = need((/\.readdirSync\([\w$]+\)\.filter\(([\w$]+)\)/.exec(loader.src) || [])[1], 'filter: dirent filter name in loader');
    const dirent = f1 && emitDef('filter', resolveNeed(f1, loader.off, 'filter'));
    if (!dirent) return;
    const f2 = need((/&&([\w$]+)\([\w$]+\.name\)/.exec(dirent.src) || [])[1], 'filter: name filter in dirent filter');
    if (f2) emitDef('filter', resolveNeed(f2, dirent.off, 'filter'));
  });

  each('.floors.has(', 'merge', (off) => {
    const merge = need(enclosingFunction(buf, off), 'merge: enclosing function');
    if (!merge || !merge.src.includes('.merged=')) return;
    emitDef('merge', merge);
    const c = need((/\.merged=[\w$]+\([\w$]+\.merged,[\w$]+,([\w$]+)\)/.exec(merge.src) || [])[1], 'customizer: name in merge');
    if (c) emitDef('customizer', resolveNeed(c, merge.off, 'customizer'));
  });

  // The option path is reached by name, not by distance: the predicate's `NAME(e,"allowManagedModsOnly")`,
  // that helper's `[...PATH,t].reduce(STEP,e)`, PATH's array literal. Through 2.1.325 all three sat
  // within a few hundred bytes; 2.1.327 moved the predicate into a module of its own that imports the
  // helper, and a byte-window search found nothing. The helper and STEP are fingerprinted as well:
  // they decide what the path reaches (one identity, own keys only), not just the literal.
  each('"allowManagedModsOnly");return', 'predicate', (off) => {
    const pred = need(enclosingFunction(buf, off), 'predicate: enclosing function');
    if (!pred) return;
    const via = need((/=([\w$]+)\([\w$]+,"allowManagedModsOnly"\);return/.exec(pred.src) || [])[1], 'predicate: helper call in the predicate');
    const helper = via && resolveNeed(via, pred.off, 'predicate');
    const [, pathName, step] = (helper && /\[\.\.\.([\w$]+),[^\]]*\]\.reduce\(([\w$]+),/.exec(helper.src)) || [];
    need(!helper || pathName, 'predicate: `[...PATH,key].reduce(` in the helper');
    const pathDef = pathName && resolveNeed(pathName, helper.off, 'predicate');
    const path = pathDef && need(pathDef.kind === 'var' && (/^[\w$]+=(\["pluginConfigs",[^\]]*\])$/.exec(pathDef.src) || [])[1], 'predicate: option path literal');
    if (path) emit('predicate', `${path};`);
    emitDef('predicate', pred);
    if (helper) emitDef('predicate', helper);
    if (step) emitDef('predicate', resolveNeed(step, helper.off, 'predicate'));
  });

  each('wslInherits?.()){', 'wsl', (off) => {
    emitDef('wsl', need(enclosingFunction(buf, off), 'wsl: enclosing function'));
  });

  // The file tier's entry point, reached as the fallback `<ctx>.file?.()??NAME(<ctx>)` and through
  // the context factory's `file=()=>NAME(` / `file:()=>NAME(` binding (in 2.1.302 a normal session
  // reads the factory's binding; the fallback runs only for contexts built elsewhere). Every such
  // site in a copy must name one function: a fallback that calls no named function, a name that
  // does not resolve, or two sites resolving to different functions is EMPTY. A binding that is an
  // inline arrow is legitimate (sub-contexts override the read) and is counted, not followed, so
  // the factory binding turning inline reads as DRIFT in the `filetier site` lines.
  {
    const FALLBACK = '.file?.()??';
    const fallbacks = offsets(buf, FALLBACK);
    if (need(fallbacks.length, `filetier: anchor ${JSON.stringify(FALLBACK)}`)) {
      const sites = fallbacks.map((o) => ({ o, shape: FALLBACK, skip: FALLBACK.length }));
      for (const b of ['file=()=>', 'file:()=>']) {
        for (const o of offsets(buf, b)) {
          const p = text(buf, o - 1, o);
          if (p === '.' || p === ',' || p === '{') sites.push({ o, shape: p + b, skip: b.length, binding: true });
        }
      }
      const byCopy = new Map();
      for (const s of sites) {
        const k = ctx.copyOf(s.o)[0];
        if (!byCopy.has(k)) byCopy.set(k, []);
        byCopy.get(k).push(s);
      }
      const blocks = new Set();
      for (const group of byCopy.values()) {
        if (!group.some((s) => !s.binding)) continue;
        let def = null;
        let bad = false;
        const shapes = new Map();
        for (const s of group) {
          const name = (/^([\w$]+)\(/.exec(text(buf, s.o + s.skip, s.o + s.skip + 64)) || [])[1];
          let shape;
          if (!name) {
            if (!s.binding) { bad = true; need(false, `filetier: no named function after a ${JSON.stringify(FALLBACK)} call site (${JSON.stringify(text(buf, s.o, s.o + 40))})`); continue; }
            shape = `${s.shape}<inline>`;
          } else {
            const r = ctx.resolve(name, s.o);
            if (!r.def) { bad = true; need(false, `filetier: ${r.err}`); continue; }
            if (def && def.off !== r.def.off) { bad = true; need(false, 'filetier: its call sites and factory binding resolve to different functions'); continue; }
            def = r.def;
            shape = `${s.shape}<filetier>(`;
          }
          shapes.set(shape, (shapes.get(shape) || 0) + 1);
        }
        if (bad || !def) continue;
        const before = lines.length;
        emittedHere = new Set();
        hereDefs = [];
        emitDef('filetier', def);
        // 2.1.325 adds an early return ahead of the file read, `if(G(ctx))return LOAD(ctx.parentManaged??{},…)`
        // (the managed documents a host passes in), with G a constant `return!1`. The guard's body
        // decides whether /etc/claude-code is read at all, so it is fingerprinted: flipping it is a drift.
        for (const g of def.src.matchAll(/\bif\(([\w$]+)\([\w$]+\)\)return\b/g)) emitDef('filetier', resolveNeed(g[1], def.off, 'filetier'));
        for (const [shape, n] of [...shapes].sort()) lines.push(`filetier site ${shape} x${n}`);
        blocks.add(lines.splice(before).join('\n'));
      }
      for (const b of [...blocks].sort()) lines.push(...b.split('\n'));
    }
  }

  each('?["remote"]:[],', 'tiers', (off) => {
    // The tier-order array: `=[...<remote>?["remote"]:[],...<mdm>?[…]:[],...<file>?["file"]:[],…]`.
    const near = text(buf, off - 64, off + 512);
    const i = near.lastIndexOf('=[...', 64);
    let end = -1;
    for (let k = i + 1, depth = 0; i !== -1 && k < near.length; k++) {
      if (near[k] === '[') depth++;
      else if (near[k] === ']' && --depth === 0) { end = k + 1; break; }
    }
    if (need(end !== -1, 'tiers: order expression')) emit('tiers', `${near.slice(i + 1, end)};`);
  });

  each('let{managedSourcesBehavior:', 'tiers', (off) => {
    emitDef('tiers', need(enclosingFunction(buf, off), 'tiers: resolver function'));
  });

  // --- The organization-session option chain (2.1.302+). In a session that takes its managed
  // settings from its organization, filetier passes each user-writable document through
  // `transform`, which keeps only what `optcollect` → `optfilter` → `optaccept` let through for the
  // names in `optnames`. Each function has its own anchor; the links tie the call chain together.
  each('a managed settings file may only restrict there`', 'transform', (off) => {
    emitDef('transform', need(enclosingFunction(buf, off), 'transform: enclosing function'));
  });

  each('\'was taken as "allowManagedHooksOnly"\'', 'transformdiff', (off) => {
    emitDef('transformdiff', need(enclosingFunction(buf, off), 'transformdiff: enclosing function'));
  });

  // `[...id,vt].flatMap(…)`: the plugin identities whose options are collected. Through 2.1.325 the
  // list sits in optcollect, which hands the gathered options to optfilter; 2.1.327 moved the
  // gathering into optfilter (one function now reads every identity, keeps `false` and accepted
  // values, then keeps the policy names). Taken from whichever function holds it; neither is EMPTY.
  const identities = (def) => {
    const list = def && (/\[((?:\.\.\.)?[\w$]+(?:,(?:\.\.\.)?[\w$]+)*)\]\.flatMap\(/.exec(def.src) || [])[1];
    for (const n of (list || '').split(',').map((s) => s.replace(/^\.\.\./, '')).filter(Boolean)) {
      const d = emitDef('optplugins', resolveNeed(n, def.off, 'optplugins'));
      followDecl('optplugins', d);
    }
  };

  // Anchored on the parent-behavior carry-over, not on the `({pluginConfigs:{[` wrapper it built
  // through 2.1.325: 2.1.327 assigns optfilter's result directly and the wrapper is gone.
  each('.parentSettingsBehavior="merge"', 'optcollect', (off) => {
    const collect = need(enclosingFunction(buf, off), 'optcollect: enclosing function');
    if (!collect) return;
    emitDef('optcollect', collect);
    identities(collect);
  });

  each('.policyModOptions){', 'optfilter', (off) => {
    identities(emitDef('optfilter', need(enclosingFunction(buf, off), 'optfilter: enclosing function')));
  });
  if (!lines.some((l) => l.startsWith('optplugins '))) need(false, 'optplugins: no identity list in optcollect or optfilter');

  // The option rules' own reference to the acceptance test: `….policyModOptions.map((e)=>({path:
  // [...],holds:NAME}))`. optfilter's call must reach the same function (`link optfilter calls
  // optaccept`).
  each('.policyModOptions.map(', 'optaccept', (off) => {
    const name = need((/^[^;]{0,256}?holds:([\w$]+)\}/.exec(text(buf, off, off + 320)) || [])[1], 'optaccept: holds name in the option rules');
    if (name) emitDef('optaccept', resolveNeed(name, off, 'optaccept'));
  });

  each('policyModOptions:Object.freeze(', 'optnames', (off) => {
    const head = text(buf, off - 4096, off);
    const all = [...head.matchAll(/([\w$]+)=Object\.freeze\(\{/g)];
    const name = need(all.length && all[all.length - 1][1], 'optnames: table declaration');
    const def = name && resolveNeed(name, off, 'optnames');
    if (def && need(def.kind === 'var' && def.off < off && off < def.off + def.src.length, 'optnames: the anchor is not inside the table it names')) emitDef('optnames', def);
  });

  // --- Whether a session is an organization session. The context factory exposes the answer as
  // `asksOrganization:()=>NAME()`; every such named binding in a copy must be the same function.
  each('asksOrganization:()=>', 'orgask', (off) => {
    const name = (/^asksOrganization:\(\)=>([\w$]+)\(\)/.exec(text(buf, off, off + 64)) || [])[1];
    if (!name) return;
    const ask = resolveNeed(name, off, 'orgask');
    if (!ask) return;
    emitDef('orgask', ask);
    // The default answer (`readAs??=NAME()`): the entrypoint test.
    const src = need((/\.readAs\?\?=([\w$]+)\(\)/.exec(ask.src) || [])[1], 'orgsource: default answer in orgask');
    const top = src && emitDef('orgsource', resolveNeed(src, ask.off, 'orgsource'));
    if (top) {
      for (const n of callees(top.src).filter((x) => x !== top.name)) {
        const d = emitDef('orgsource', resolveNeed(n, top.off, 'orgsource'));
        const inner = d && (/\?void 0:([\w$]+)\(\)/.exec(d.src) || [])[1];
        if (inner) emitDef('orgsource', resolveNeed(inner, d.off, 'orgsource'));
      }
      // The entrypoint set those tests read (`&&NAME.has(`), and the list it is built from.
      for (const w of hereDefs.filter((x) => x.section === 'orgsource')) {
        for (const m of w.src.matchAll(/&&([\w$]+)\.has\(/g)) {
          const set = emitDef('entrylist', resolveNeed(m[1], w.off, 'entrylist'));
          followDecl('entrylist', set);
        }
      }
      need(hereDefs.some((x) => x.section === 'entrylist'), 'entrylist: no entrypoint set read by orgsource');
    }
    // The feature-flagged ask: `<state>.asks=NAME` installs NAME as the answer's source. Every
    // such assignment in the copy must name the same function; its installer is watched too.
    const state = need((/let ([\w$]+)=([\w$]+);if\(\1\.isAsking\)/.exec(ask.src) || [])[2], 'orgflag: answer state in orgask');
    if (!state) return;
    const [lo, hi] = ctx.copyOf(ask.off);
    let flag = null;
    for (const at of offsets(buf, `${state}.asks=`, lo, hi)) {
      const p = text(buf, at - 1, at);
      if (/[\w$.]/.test(p)) continue;
      const name2 = (/^([\w$]+)[;,)]/.exec(text(buf, at + state.length + 6, at + state.length + 70)) || [])[1];
      if (!name2 || name2 === 'void') continue;
      const d = resolveNeed(name2, at, 'orgflag');
      if (!d) continue;
      if (flag && flag.off !== d.off) { need(false, 'orgflag: two different asks are installed'); continue; }
      flag = d;
      emitDef('orgflag', enclosingFunction(buf, at));
    }
    if (need(flag, `orgflag: no ${state}.asks= installs a function`)) emitDef('orgflag', flag);
  });

  // The held-document selection: the factory's `mdm:()=>NAME()` reader picks the documents held
  // back for an organization session only when the answer says so.
  each('mdm:()=>', 'heldselect', (off) => {
    const p = text(buf, off - 1, off);
    if (p !== ',' && p !== '{') return;
    const name = (/^mdm:\(\)=>([\w$]+)\(\)/.exec(text(buf, off, off + 64)) || [])[1];
    if (!name) return;
    // Through 2.1.323 the reader is `return SEL(STATE()).mdm??D`. 2.1.325 reaches the same selection
    // through zero-argument hops — `if(G())return D;return W().mdm` -> `return S()` ->
    // `let{mdm:e,…}=SEL(STATE());return{mdm:e??D,…}` — so the walk follows `return NAME()` hops (at
    // most HOPS) until a body selects, and every hop is fingerprinted as heldselect. A zero-argument
    // guard `if(NAME())return` in a hop decides whether the selection is read at all (2.1.325's is a
    // constant `return!1`), so its definition is fingerprinted too: flipping it is a drift.
    const HOPS = 4;
    let cur = emitDef('heldselect', resolveNeed(name, off, 'heldselect'));
    let sel;
    for (let hop = 0; cur && hop <= HOPS; hop++) {
      for (const g of cur.src.matchAll(/\bif\(([\w$]+)\(\)\)return\b/g)) emitDef('heldselect', resolveNeed(g[1], cur.off, 'heldselect'));
      sel = (/return ([\w$]+)\([\w$]+\(\)\)\.mdm/.exec(cur.src) || /let\{mdm:[\w$]+[^}]*\}=([\w$]+)\([\w$]+\(\)\)/.exec(cur.src) || [])[1];
      if (sel) break;
      // 2.1.329 turns the middle hop into a hold: `let e=CUR();{let r=LAST();if(r!==void 0&&HAS(r))
      // return MERGE(r,e)}return e`: when the newest OS read went unanswered, the last answered
      // admin-owned document stands in, with the new read's errors merged in. The walk goes on
      // through CUR, and every other plain call in that hop (LAST, HAS, MERGE) is fingerprinted, since
      // each decides which document the reader returns.
      const held = /^function [\w$]+\(\)\{let ([\w$]+)=([\w$]+)\(\);/.exec(cur.src);
      const next = hop < HOPS && ((/return ([\w$]+)\(\)(?:\.mdm)?[;}]/.exec(cur.src) || [])[1] || (held && held[2]));
      if (held && next === held[2]) {
        const own = (/^function ([\w$]+)\(/.exec(cur.src) || [])[1];
        const seen = new Set([own, next]);
        for (const c of cur.src.matchAll(/(?<![\w$.])([\w$]+)\(/g)) {
          if (seen.has(c[1]) || /^(function|if|return|for|while|switch|catch)$/.test(c[1])) continue;
          seen.add(c[1]);
          emitDef('heldselect', resolveNeed(c[1], cur.off, 'heldselect'));
        }
      }
      cur = next ? emitDef('heldselect', resolveNeed(next, cur.off, 'heldselect')) : undefined;
    }
    need(sel, 'heldselect: selection in the mdm reader');
    if (sel) emitDef('heldselect', resolveNeed(sel, cur.off, 'heldselect'));
  });
  for (const s of ['orgask', 'heldselect']) if (!lines.some((l) => l.startsWith(`${s} `))) need(false, `${s}: no named binding resolved`);

  // Links: every reference from one watched definition to another, resolved to the very
  // definition the target section fingerprints. One block per bundle copy; identical collapse.
  {
    const target = new Map();
    for (const w of watched) if (!target.has(w.off)) target.set(w.off, w.section);
    const names = new Set(watched.map((w) => w.name).filter(Boolean));
    const byCopy = new Map();
    const done = new Set();
    for (const w of watched) {
      if (done.has(`${w.section}@${w.off}`)) continue;
      done.add(`${w.section}@${w.off}`);
      const k = ctx.copyOf(w.off)[0];
      if (!byCopy.has(k)) byCopy.set(k, new Set());
      const set = byCopy.get(k);
      const t = tokenize(w.src);
      for (let i = 0; i < t.length; i++) {
        if (!names.has(t[i]) || !isNameAt(t, i)) continue;
        const r = ctx.resolve(t[i], w.off);
        const to = r.def && target.get(r.def.off);
        if (to === undefined || to === w.section) continue;
        set.add(`link ${w.section} ${t[i + 1] === '(' ? 'calls' : 'reads'} ${to}`);
      }
    }
    const blocks = new Set([...byCopy.values()].map((s) => [...s].sort().join('\n')).filter(Boolean));
    for (const b of [...blocks].sort()) lines.push(...b.split('\n'));
  }

  for (const lit of ['"/mnt/c/Program Files/ClaudeCode"', '"remote-settings.json"', 'none of its settings are in effect']) {
    lines.push(`literal ${lit} ${offsets(buf, lit).length > 0 ? 'present' : 'absent'}`);
  }
  return lines;
}

if (require.main === module) {
  const exe = process.argv[2];
  if (exe === '--deps') {
    process.stdout.write(Object.keys(require.cache).filter((f) => f.startsWith('/')).sort().join('\n') + '\n');
    process.exit(0);
  }
  if (!exe) { process.stderr.write('usage: cc-managed-settings-fingerprint.js <exe> | --deps\n'); process.exit(3); }
  let buf;
  try { buf = fs.readFileSync(exe); } catch (e) { process.stderr.write(`cannot read ${exe}: ${e.message}\n`); process.exit(3); }
  const lines = sectionsAt(buf);
  if (MISSING.length) {
    process.stderr.write(`EMPTY EXTRACTION: ${[...new Set(MISSING)].join('; ')}\n`);
    process.exit(2);
  }
  process.stdout.write(lines.join('\n') + '\n');
}

module.exports = { normalize, tokenize, sectionsAt, MISSING };
