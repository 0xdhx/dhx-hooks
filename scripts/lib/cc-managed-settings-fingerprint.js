#!/usr/bin/env node
'use strict';
// cc-managed-settings-fingerprint.js — identifier-free fingerprint of how one Claude Code build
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
// code is then NORMALIZED: every identifier becomes `_` except keywords, property accesses
// (`.name`, `?.name`) and object keys (`{key:` / `,key:`), so minifier renames cannot fake a
// drift while an operator change (`!==!1` → `===!0`) or a new literal cannot hide. Output is one
// line per statement, `<section> <normalized statement>`, so a drift diff reads as code.
//
// SECTIONS (CC 2.1.287 names in brackets, for orientation only — they change every build):
//   root        the managed-root resolver; Linux falls through to "/etc/claude-code"      [Vy]
//   override    the env-override helper that resolver calls first; stubbed in 2.1.287     [b9r]
//   loader      the file tier: base file, then the sorted, filtered managed-settings.d    [E9r]
//   filter      the drop-in dirent filter, and the name filter it calls                   [uns, B8]
//   merge       one document merged into the accumulator                                  [Vd]
//   customizer  the deep-merge customizer (arrays concat-unique, named exceptions)        [uV]
//   predicate   the option path literal + the allowManagedModsOnly test                   [w, V]
//   wsl         WSL inheritance: the Windows root replaces /etc when it has content       [iZe]
//   filetier    the file tier's entry point, reached as `<ctx>.file?.()??NAME(<ctx>)`: the
//               diskless guard, and (2.1.302+) the org-only restrict-only transform plus the
//               held-document merge it wraps around the wsl function                      [mTe]
//   tiers       the tier-order expression and the resolver (first wins unless "merge")    [ge=, H_]
//   literal     presence of the Windows root, the remote cache name, the parse-drop message
//
// ONE EXECUTABLE MAY HOLD THE BUNDLE MORE THAN ONCE (2.1.270 onward; 2.1.287 twice). Every
// occurrence of an anchor is fingerprinted and identical results collapse; a DIFFERENT later
// copy is emitted too, so it surfaces as a drift rather than being silently dropped.
//
// Usage: node cc-managed-settings-fingerprint.js <exe>
// Exit 0 with the snapshot on stdout; exit 2 when any anchor stops matching (stderr names it) —
// an empty or partial extraction is never a clean result.
const fs = require('fs');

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

// Identifiers inside a template literal's `${…}` are minified names too (2.1.286 → 2.1.287
// renamed one and read as a drift until this was added), so interpolations normalize as well.
function normalizeTemplate(tok) {
  return tok.replace(/\$\{([^{}]*)\}/g, (_m, inner) => '${' + normalizeTokens(tokenize(inner)).join(' ') + '}');
}

function normalizeTokens(t) {
  return t.map((tok, i) => {
    if (tok[0] === '`') return normalizeTemplate(tok);
    if (!/^[A-Za-z_$][\w$]*$/.test(tok) || KW.has(tok)) return tok;
    const prev = t[i - 1];
    const next = t[i + 1];
    if (prev === '.' || prev === '?.') return tok;
    if ((prev === '{' || prev === ',') && next === ':') return tok;
    return '_';
  });
}

// One line per statement: break after a `;`, `{` or `}` TOKEN (never inside a string).
function normalize(src) {
  const out = normalizeTokens(tokenize(src));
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

// Every offset of `needle` in `buf`.
function offsets(buf, needle) {
  const out = [];
  const n = Buffer.from(needle, 'latin1');
  for (let i = buf.indexOf(n); i !== -1; i = buf.indexOf(n, i + 1)) out.push(i);
  return out;
}

const WINDOW = 96 * 1024;
const text = (buf, a, b) => buf.toString('latin1', Math.max(0, a), Math.min(buf.length, b));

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

// The innermost `function` that encloses offset `at`.
function enclosingFunction(buf, at) {
  const head = text(buf, at - WINDOW, at);
  const base = Math.max(0, at - WINDOW);
  for (let i = head.lastIndexOf('function '); i !== -1; i = head.lastIndexOf('function ', i - 1)) {
    const fn = functionAt(buf, base + i);
    if (fn && base + i + fn.length > at) return fn;
    if (i === 0) break;
  }
  return null;
}

// `function NAME(` within WINDOW of `near`.
function namedFunction(buf, name, near) {
  const lo = Math.max(0, near - WINDOW);
  const hay = text(buf, lo, near + WINDOW);
  const i = hay.indexOf(`function ${name}(`);
  return i === -1 ? null : functionAt(buf, lo + i);
}

const MISSING = [];
function need(v, what) { if (!v) MISSING.push(what); return v; }

function sectionsAt(buf) {
  const lines = [];
  const emit = (section, src) => { for (const l of normalize(src)) lines.push(`${section} ${l}`); };
  const each = (anchor, what, fn) => {
    const offs = offsets(buf, anchor);
    if (!need(offs.length, `${what}: anchor ${JSON.stringify(anchor)}`)) return;
    const seen = new Set();
    for (const off of offs) {
      const before = lines.length;
      fn(off);
      const got = lines.splice(before).join('\n');
      if (got && !seen.has(got)) { seen.add(got); lines.push(...got.split('\n')); }
    }
  };

  each('return"/etc/claude-code"', 'root', (off) => {
    const root = need(enclosingFunction(buf, off), 'root: enclosing function');
    if (!root) return;
    emit('root', root);
    const callee = need((/\{let [\w$]+=([\w$]+)\(\);if\(/.exec(root) || [])[1], 'override: callee name in root');
    const ov = callee && need(namedFunction(buf, callee, off), `override: function ${callee}`);
    if (ov) emit('override', ov);
  });

  each('{merged:{},found:!1', 'loader', (off) => {
    const loader = need(enclosingFunction(buf, off), 'loader: enclosing function');
    if (!loader) return;
    emit('loader', loader);
    // Keyed on the readdirSync call, not on a trailing `.map(`: 2.1.292 binds the filtered
    // listing to a local (`let S=…readdirSync(p).filter(F);h=S.map(…)`) to also collect the
    // non-regular names for its link check, and `.filter(F).map(` stopped matching.
    const f1 = need((/\.readdirSync\([\w$]+\)\.filter\(([\w$]+)\)/.exec(loader) || [])[1], 'filter: dirent filter name in loader');
    const dirent = f1 && need(namedFunction(buf, f1, off), `filter: function ${f1}`);
    if (!dirent) return;
    emit('filter', dirent);
    const f2 = need((/&&([\w$]+)\([\w$]+\.name\)/.exec(dirent) || [])[1], 'filter: name filter in dirent filter');
    const nameFilter = f2 && need(namedFunction(buf, f2, off), `filter: function ${f2}`);
    if (nameFilter) emit('filter', nameFilter);
  });

  each('.floors.has(', 'merge', (off) => {
    const merge = need(enclosingFunction(buf, off), 'merge: enclosing function');
    if (!merge || !merge.includes('.merged=')) return;
    emit('merge', merge);
    const c = need((/\.merged=[\w$]+\([\w$]+\.merged,[\w$]+,([\w$]+)\)/.exec(merge) || [])[1], 'customizer: name in merge');
    const cust = c && need(namedFunction(buf, c, off), `customizer: function ${c}`);
    if (cust) emit('customizer', cust);
  });

  each('"allowManagedModsOnly");return', 'predicate', (off) => {
    const near = text(buf, off - 2048, off);
    const path = need((/=(\["pluginConfigs",[^\]]*\])/.exec(near) || [])[1], 'predicate: option path literal');
    if (path) emit('predicate', `${path};`);
    const pred = need(enclosingFunction(buf, off), 'predicate: enclosing function');
    if (pred) emit('predicate', pred);
  });

  each('wslInherits?.()){', 'wsl', (off) => {
    const w = need(enclosingFunction(buf, off), 'wsl: enclosing function');
    if (w) emit('wsl', w);
  });

  // Every caller reaches the file tier as `<ctx>.file?.()??NAME(<ctx>)` — the context's own
  // `file` override, else the real read. Anchored on that call shape, not on the wrapper's body,
  // so a move inside the body (2.1.302 moved the diskless guard here out of the wsl function and
  // added the org-only restrict-only transform `(B)=>B===up||org&&B()`) reads as a DRIFT diff
  // rather than an EMPTY. An occurrence not followed by a call is skipped; none resolving at all
  // is EMPTY. Builds before 2.1.302 resolve too (the call names the wsl function itself there).
  each('.file?.()??', 'filetier', (off) => {
    const name = (/^\.file\?\.\(\)\?\?([\w$]+)\(/.exec(text(buf, off, off + 64)) || [])[1];
    const fn = name && namedFunction(buf, name, off);
    if (fn) emit('filetier', fn);
  });
  if (offsets(buf, '.file?.()??').length && !lines.some((l) => l.startsWith('filetier '))) need(false, 'filetier: no `.file?.()??NAME(` resolved to a function');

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
    const r = need(enclosingFunction(buf, off), 'tiers: resolver function');
    if (r) emit('tiers', r);
  });

  for (const lit of ['"/mnt/c/Program Files/ClaudeCode"', '"remote-settings.json"', 'none of its settings are in effect']) {
    lines.push(`literal ${lit} ${offsets(buf, lit).length > 0 ? 'present' : 'absent'}`);
  }
  return lines;
}

if (require.main === module) {
  const exe = process.argv[2];
  if (!exe) { process.stderr.write('usage: cc-managed-settings-fingerprint.js <exe>\n'); process.exit(3); }
  let buf;
  try { buf = fs.readFileSync(exe); } catch (e) { process.stderr.write(`cannot read ${exe}: ${e.message}\n`); process.exit(3); }
  const lines = sectionsAt(buf);
  if (MISSING.length) {
    process.stderr.write(`EMPTY EXTRACTION: ${MISSING.join('; ')}\n`);
    process.exit(2);
  }
  process.stdout.write(lines.join('\n') + '\n');
}

module.exports = { normalize, tokenize, sectionsAt };
