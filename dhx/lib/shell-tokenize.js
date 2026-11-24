// shell-tokenize.js — the shell tokenizer shared by dhx Bash guards.
//
// GENERATED — do not hand-edit. scripts/vendor-dhx-key-read-guard.py slices this section out
// of its dhx/dhx-key-read-guard.js build (vendored from GSD's hooks/gsd-secret-read-guard.js,
// gsd-hook-version 1.19.0, sha256 48bf0a185be5be4b…, plus the dhx per-word `subs` record,
// its `subPos` splice positions, the per-word `expBare` / `expDouble` expansion flags, the per-word
// `braceBare` / `braceQuoted` / `braceEsc` brace flags, its `frags` quoted fragments, opt-in word spans and
// the heredoc token's `tagEscaped`).
// A parser fix goes into that script and both files are rebuilt together.
//
// Consumers: dhx/dhx-key-read-guard.js (key-read scan), dhx/lib/shell-commands.js (the deny
// re-evaluator in that same process, and the CLI dhx/dhx-git-destructive-guard.sh calls).

'use strict';

// ---------------------------------------------------------------------------
// Bash command scan — pass 1: tokenizer
// ---------------------------------------------------------------------------

// Which reading of a heredoc the scan is making (#5513). The guard scans a command that
// opens a heredoc under every reading below and denies if any of them finds a secret read
// (see findKeyReadUnderOtherReadings), so a change of reading can add a denial but
// never remove one.
//  - heredocBodiesSkippedInSpans: bash 5 skips the bodies of heredocs opened inside a
//    `$( )` span when it looks for the closing `)`; bash 3.2.57 (still `/bin/bash` on
//    macOS) does not, so a `)` on a body line closes the substitution and the rest of
//    that line runs as the OUTER command.
//  - heredocTagsAsWords: an unquoted tag is a bash word (a CR and a substitution belong
//    to it). false is the earlier reading, where the tag stopped at any whitespace and at
//    `(`: kept as a reading so nothing the guard denied before is allowed now.
let heredocBodiesSkippedInSpans = true;
let heredocTagsAsWords = true;
// dhx: the key-read guard's findKeyReadUnderOtherReadings switches readings through this; every
// other consumer keeps bash 5's (both true).
function setHeredocReading(bodiesSkipped, tagsAsWords) {
  heredocBodiesSkippedInSpans = bodiesSkipped;
  heredocTagsAsWords = tagsAsWords;
}

// Index of the `'` closing a `$'…'` ANSI-C span whose opening quote is at `i`, or
// str.length when unterminated. A backslash escapes the next character, so `\'`
// and `\\` never close the span.
function ansiCEnd(str, i) {
  i++;
  while (i < str.length && str[i] !== "'") i += str[i] === '\\' ? 2 : 1;
  return i < str.length ? i : str.length;
}

const ANSI_C_ESCAPES = Object.assign(Object.create(null), {
  a: '\x07', b: '\b', e: '\x1b', E: '\x1b', f: '\f', n: '\n', r: '\r', t: '\t', v: '\v',
  '\\': '\\', "'": "'", '"': '"', '?': '?',
});

// bash's value of an ANSI-C span (the text between `$'` and its closing quote):
// C escapes, `\xHH` (1-2 hex digits), `\uHHHH` / `\UHHHHHHHH`, `\nnn` octal
// (1-3 digits), `\cX`. An unknown escape keeps its backslash; a NUL ends the
// value, while the span itself still runs to its closing quote.
function ansiCDecode(s) {
  let out = '';
  let k = 0;
  while (k < s.length) {
    if (s[k] !== '\\' || k + 1 >= s.length) { out += s[k++]; continue; }
    const c = s[k + 1];
    k += 2;
    let v = -1;
    let m;
    if (ANSI_C_ESCAPES[c] !== undefined) { out += ANSI_C_ESCAPES[c]; continue; }
    if (c >= '0' && c <= '7') {
      m = /^[0-7]{0,2}/.exec(s.slice(k))[0];
      k += m.length;
      v = parseInt(c + m, 8) & 0xff;
    } else if (c === 'x' && (m = /^[0-9a-fA-F]{1,2}/.exec(s.slice(k)))) {
      k += m[0].length;
      v = parseInt(m[0], 16);
    } else if ((c === 'u' || c === 'U') && (m = (c === 'u' ? /^[0-9a-fA-F]{1,4}/ : /^[0-9a-fA-F]{1,8}/).exec(s.slice(k)))) {
      k += m[0].length;
      v = parseInt(m[0], 16);
      if (v > 0x10ffff) v = 0x3f;
    } else if (c === 'c' && k < s.length) {
      const x = s[k++];
      if (x === '\\' && s[k] === '\\') k++;
      v = x === '?' ? 0x7f : x.charCodeAt(0) & 0x1f;
    } else {
      out += '\\' + c;
      continue;
    }
    if (v === 0) return out;
    out += String.fromCodePoint(v);
  }
  return out;
}

// Reserved words after which the next word is still in command position.
const CMD_POSITION_KEEP = new Set(['if', 'then', 'else', 'elif', 'while', 'until', 'do', '!', '{', 'time']);

// Index of the `)` closing a `$(` / `<(` / `>(` opened just before `i`, or
// str.length when unterminated. Quote- and heredoc-aware so a `)` inside a
// quoted string or a heredoc body never closes the span early, and case-aware
// the way bash's parse_comsub is: the `)` ending a `case` pattern never does.
function findParenClose(str, i) {
  return scanParenClose(str, i, []);
}

// findParenClose's scan. `heredocTags` is shared with the scan of an enclosing
// unquoted `$( )`, so a heredoc opened in a nested one is consumed at the next
// newline wherever it falls.
function scanParenClose(str, i, heredocTags) {
  let depth = 1;
  // One frame per open `case`: st 'subj' (its word), 'in' (expects `in`), 'pat'
  // (a pattern list; pd = extglob `(` depth, start = no token of the list yet)
  // or 'body'. Only the top frame acts, and only at its own paren depth.
  const frames = [];
  let cmdPos = true;    // the next word is in command position
  let braceOk = false;  // `{` is reserved off command position (`f() {`, `function f {`)
  let fnName = false;   // the next word names a function (`function f`)
  let word = null;      // the word being read: { raw, quoted, first }
  const active = () => {
    const f = frames[frames.length - 1];
    return f && f.depth === depth ? f : null;
  };
  // A word part: `quoted` for a quoted, escaped or expanded part (never a keyword).
  const wordPart = (quoted) => {
    if (!word) {
      const f = active();
      word = { raw: '', quoted: false, first: !!(f && f.st === 'pat' && f.start) };
      if (f && f.st === 'pat') f.start = false;
    }
    if (quoted) word.quoted = true;
  };
  const endWord = () => {
    if (!word) return;
    const kw = word.quoted ? '' : word.raw;
    const first = word.first;
    word = null;
    let f = active();
    if (f && f.st === 'subj') { f.st = 'in'; return; }
    if (f && f.st === 'in') {
      if (kw === 'in') { f.st = 'pat'; f.start = true; f.pd = 0; return; }
      frames.pop();
      f = active();
    }
    if (f && f.st === 'pat') {
      if (first && kw === 'esac') { frames.pop(); cmdPos = false; }
      return;
    }
    if (fnName) { fnName = false; braceOk = true; cmdPos = false; return; }
    const brace = braceOk;
    braceOk = false;
    if (kw === '{' && brace) { cmdPos = true; return; }
    if (!cmdPos) return;
    if (kw === 'esac' && f && f.st === 'body') { frames.pop(); cmdPos = false; return; }
    if (kw === 'case') { frames.push({ depth, st: 'subj', pd: 0, start: false }); cmdPos = false; return; }
    if (kw === 'function') { fnName = true; cmdPos = false; return; }
    if (!CMD_POSITION_KEEP.has(kw)) cmdPos = false;
  };
  while (i < str.length) {
    const ch = str[i];
    if (ch === '\\') {
      if (str[i + 1] !== '\n') wordPart(true); // a backslash-newline is a line continuation
      i += 2;
      continue;
    }
    if (ch === '$' && str[i + 1] === '$') { wordPart(false); word.raw += '$$'; i += 2; continue; }
    if (ch === '$' && str[i + 1] === "'") { wordPart(true); i = ansiCEnd(str, i + 1) + 1; continue; }
    if (ch === "'") {
      wordPart(true);
      const j = str.indexOf("'", i + 1);
      i = j === -1 ? str.length : j + 1;
      continue;
    }
    if (ch === '"') {
      wordPart(true);
      i++;
      while (i < str.length && str[i] !== '"') {
        if (str[i] === '\\') { i += 2; continue; }
        if (str[i] === '$' && str[i + 1] === '(') { i = findParenClose(str, i + 2) + 1; continue; }
        if (str[i] === '`') {
          const j = str.indexOf('`', i + 1);
          i = j === -1 ? str.length : j + 1;
          continue;
        }
        i++;
      }
      i++;
      continue;
    }
    if (ch === '`') {
      wordPart(true);
      const j = str.indexOf('`', i + 1);
      i = j === -1 ? str.length : j + 1;
      continue;
    }
    if (ch === '$' && str[i + 1] === '(') {
      wordPart(true);
      i = scanParenClose(str, i + 2, heredocTags) + 1;
      continue;
    }
    const blank = ch === ' ' || ch === '\t';
    if (!blank && ch !== '\n' && !';&|()<>'.includes(ch)) {
      wordPart(false);
      word.raw += ch;
      i++;
      continue;
    }
    // A delimiter: end the word first, then read the delimiter under the resulting state.
    const arrayOpen = ch === '(' && word !== null && !word.quoted && /^[A-Za-z_][A-Za-z0-9_]*\+?=$/.test(word.raw);
    endWord();
    if (blank) { i++; continue; }
    let f = active();
    if (f && (f.st === 'subj' || f.st === 'in')) {
      if (ch === '\n' && f.st === 'in') { i++; continue; }
      frames.pop(); // bash rejects this; fall back to plain counting
    } else if (f && f.st === 'pat') {
      if (ch === '\n' || ch === '|') { i++; continue; }
      if (ch === '(') {
        if (f.start) f.start = false; else f.pd++;
        i++;
        continue;
      }
      if (ch === ')') {
        if (f.pd > 0) f.pd--;
        else { f.st = 'body'; cmdPos = true; }
        i++;
        continue;
      }
      frames.pop();
    } else if (f && f.st === 'body' && ch === ';') {
      const n = str.startsWith(';;&', i) ? 3 : str.startsWith(';;', i) || str.startsWith(';&', i) ? 2 : 0;
      if (n) {
        f.st = 'pat'; f.start = true; f.pd = 0;
        i += n;
        continue;
      }
    }
    if (heredocBodiesSkippedInSpans && ch === '<' && str[i + 1] === '<' && str[i + 2] !== '<') {
      const tag = readHeredocTag(str, i + 2);
      heredocTags.push(tag);
      i = tag.end;
      cmdPos = false;
      continue;
    }
    if (ch === '\n') {
      cmdPos = true;
      if (heredocTags.length) {
        i = consumeHeredocBodies(str, i + 1, heredocTags).end;
        heredocTags.length = 0;
        continue;
      }
      i++;
      continue;
    }
    if (ch === '<' || ch === '>' || (ch === '&' && str[i + 1] === '>')) {
      // A redirection operator, whole. `<<<`'s first `<` alone: the `<<` after it is
      // then read as above, as the depth counter always read it.
      let n = 1;
      if (ch === '&') n = str[i + 2] === '>' ? 3 : 2;
      else if (ch === '<' && (str[i + 1] === '&' || str[i + 1] === '>')) n = 2;
      else if (ch === '>' && (str[i + 1] === '>' || str[i + 1] === '&' || str[i + 1] === '|')) n = 2;
      cmdPos = false;
      i += n;
      continue;
    }
    if (ch === ';' || ch === '&' || ch === '|') {
      cmdPos = true;
      i += ch !== ';' && (str[i + 1] === ch || (ch === '|' && str[i + 1] === '&')) ? 2 : 1;
      continue;
    }
    if (ch === '(') {
      depth++;
      cmdPos = !arrayOpen;
      braceOk = false;
      i++;
      continue;
    }
    // ch === ')'
    depth--;
    if (depth === 0) return i;
    while (frames.length && frames[frames.length - 1].depth > depth) frames.pop();
    cmdPos = false;
    braceOk = true;
    i++;
  }
  return str.length;
}

// Index of the `}` closing a `${` opened just before `i` (str.length - 1 when unterminated).
// Nested `${ … }`, quoted spans, backslash escapes and `$( … )` are skipped, so
// `${A[@]+"${A[@]}"}` closes at its own brace.
function findBraceClose(str, i) {
  let depth = 1;
  while (i < str.length) {
    const ch = str[i];
    if (ch === '\\') { i += 2; continue; }
    if (ch === '$' && str[i + 1] === '$') { i += 2; continue; }
    if (ch === '$' && str[i + 1] === "'") { i = ansiCEnd(str, i + 1) + 1; continue; }
    if (ch === "'") {
      const j = str.indexOf("'", i + 1);
      i = j === -1 ? str.length : j + 1;
      continue;
    }
    if (ch === '"') {
      i++;
      while (i < str.length && str[i] !== '"') {
        if (str[i] === '\\') { i += 2; continue; }
        if (str[i] === '$' && str[i + 1] === '(') { i = findParenClose(str, i + 2) + 1; continue; }
        if (str[i] === '$' && str[i + 1] === '{') { i = findBraceClose(str, i + 2) + 1; continue; }
        i++;
      }
      i++;
      continue;
    }
    if (ch === '$' && str[i + 1] === '(') { i = findParenClose(str, i + 2) + 1; continue; }
    if (ch === '$' && str[i + 1] === '{') { depth++; i += 2; continue; }
    if (ch === '}') {
      depth--;
      if (depth === 0) return i;
    }
    i++;
  }
  return str.length - 1;
}

// Reads the tag word after `<<` / `<<-` starting at `i`.
function readHeredocTag(str, i) {
  let stripTabs = false;
  if (str[i] === '-') { stripTabs = true; i++; }
  while (str[i] === ' ' || str[i] === '\t') i++;
  let quoted = false;
  let tag = '';
  if (str[i] === '$' && str[i + 1] === "'") {
    const e = ansiCEnd(str, i + 1);
    return { tag: ansiCDecode(str.slice(i + 2, e)), quoted: true, stripTabs, end: Math.min(e + 1, str.length) };
  }
  if (str[i] === "'" || str[i] === '"') {
    const q = str[i];
    const j = str.indexOf(q, i + 1);
    tag = str.slice(i + 1, j === -1 ? str.length : j);
    quoted = true;
    i = j === -1 ? str.length : j + 1;
  } else {
    if (str[i] === '\\') { quoted = true; i++; }
    // #5513: an unquoted tag is a bash WORD. It ends only at a metacharacter (space, tab,
    // newline, `;&|<>()`): a carriage return is not one, so `EOF` + CR is the tag and the
    // CRLF terminator line matches it; and a substitution inside the word belongs to it,
    // taken literally (`E$(x)F` waits for the line `E$(x)F`).
    while (i < str.length && !(heredocTagsAsWords ? /[ \t\n;&|<>()]/ : /[\s;&|<>()]/).test(str[i])) {
      if (!heredocTagsAsWords) { tag += str[i++]; continue; }
      if (str[i] === '$' && str[i + 1] === '(') {
        const e = findParenClose(str, i + 2);
        tag += str.slice(i, e + 1);
        i = e + 1;
        continue;
      }
      if (str[i] === '$' && str[i + 1] === '{') {
        const j = str.indexOf('}', i);
        const e = j === -1 ? str.length - 1 : j;
        tag += str.slice(i, e + 1);
        i = e + 1;
        continue;
      }
      if (str[i] === '`') {
        const j = str.indexOf('`', i + 1);
        const e = j === -1 ? str.length - 1 : j;
        tag += str.slice(i, e + 1);
        i = e + 1;
        continue;
      }
      tag += str[i++];
    }
  }
  return { tag, quoted, stripTabs, end: i };
}

// From `i` (start of the line after the heredoc-opening line), consume one
// body per pending tag in order. Returns every body with its `quoted`/`seg`
// (the caller emits a token per body and recurses substitutions only for
// unquoted ones) and the index just past the last terminator line. An
// unterminated body consumes to end of input.
function consumeHeredocBodies(str, i, tags) {
  const bodies = [];
  for (const t of tags) {
    let body = '';
    let terminated = false;
    while (i < str.length) {
      const nl = str.indexOf('\n', i);
      const lineEnd = nl === -1 ? str.length : nl;
      const line = str.slice(i, lineEnd);
      i = nl === -1 ? str.length : nl + 1;
      const probe = t.stripTabs ? line.replace(/^\t+/, '') : line;
      if (probe === t.tag) { terminated = true; break; }
      body += line + '\n';
    }
    bodies.push({ body, quoted: t.quoted, tagEscaped: !!t.tagEscaped, seg: t.seg });
    if (!terminated) break;
  }
  return { bodies, end: i };
}

// `$( )` and backtick spans inside an unquoted heredoc body.
function collectSubstitutions(body, nested) {
  let i = 0;
  while (i < body.length) {
    if (body[i] === '$' && body[i + 1] === '(') {
      const e = findParenClose(body, i + 2);
      nested.push(body.slice(i + 2, e));
      i = e + 1;
      continue;
    }
    if (body[i] === '`') {
      const j = body.indexOf('`', i + 1);
      const e = j === -1 ? body.length : j;
      nested.push(body.slice(i + 1, e));
      i = e + 1;
      continue;
    }
    i++;
  }
}

// Tokens: { kind: 'word'|'op'|'sep', text, quoted: 'none'|'single'|'double', seg }.
// opts.spans (2026-10-13, the worktree Bash guard's text-rule allowlist): each word token also
// carries `start` / `end`, the indexes of its first character and of the character after its
// last in `str`, quotes included. Only that guard's top-level tokenization asks for it.
// `op` tokens carry `read` (an input redirect) and `dup` (`>&N`, consumes no
// target). `>&word` / `<&word` with a non-digit word is an op `>&` / `<&` that
// takes the word as its target (`>& file` = `&> file`; `>&$FD` names an fd at
// runtime) — never a `>` followed by the `&` separator. Nested command strings
// are collected separately.
function tokenize(str, opts = {}) {
  const spans = Boolean(opts.spans);
  let wstart = 0;
  let wend = 0;
  const tokens = [];
  const nested = [];
  let buf = '';
  let wordSubs = [];
  let wordSubPos = [];
  let expBare = false;
  let expDouble = false;
  let braceBare = false;
  let braceQuoted = false;
  let braceEsc = false;
  let dollarLen = -1;
  let frags = null;
  const frag = (from, kind) => { (frags || (frags = [])).push([from, buf.length, kind]); };
  let quoted = 'none';
  let hasWord = false;
  let seg = 0;
  let heredocs = [];
  let expectTag = null;

  const flush = () => {
    if (!hasWord) return;
    if (expectTag) {
      // Record the current seg (still the `<<` segment — flush runs before the
      // newline sep increments it) so pass 2 can attach the body to the shell.
      heredocs.push({ tag: buf, quoted: quoted !== 'none', tagEscaped: !!expectTag.escaped, stripTabs: expectTag.stripTabs, seg });
      expectTag = null;
    } else {
      const tok = { kind: 'word', text: buf, quoted, seg, subs: wordSubs, subPos: wordSubPos, expBare, expDouble };
      if (spans) { tok.start = wstart; tok.end = wend; }
      if (frags) Object.defineProperty(tok, 'frags', { value: { of: buf, list: frags, raw: str.slice(wstart, wend) } });
      if (braceBare) { tok.braceBare = true; if (braceQuoted) tok.braceQuoted = true; if (braceEsc) tok.braceEsc = true; }
      tokens.push(tok);
    }
    buf = '';
    wordSubs = [];
    wordSubPos = [];
    expBare = false;
    expDouble = false;
    braceBare = false;
    braceQuoted = false;
    braceEsc = false;
    dollarLen = -1;
    frags = null;
    quoted = 'none';
    hasWord = false;
  };
  // The operator text ends segment `seg`; pass 2 reads it to tell `a | bash`
  // (pipe inference) from `a || bash` and to skip grouping seps.
  const sep = (text) => {
    flush();
    tokens.push({ kind: 'sep', text, quoted: 'none', seg });
    seg++;
  };
  const op = (text, read, dup) => {
    tokens.push({ kind: 'op', text, quoted: 'none', seg, read, dup });
  };

  let i = 0;
  while (i < str.length) {
    const ch = str[i];
    // A word opens on the first iteration that sets hasWord and closes on the first that sees it
    // set and ends it (a separator can advance i before flushing, so the end is taken here).
    if (hasWord) wend = i; else wstart = i;

    if (ch === '$' && str[i + 1] === '$') {
      hasWord = true;
      expBare = true;
      buf += '$$';
      dollarLen = buf.length;
      i += 2;
      continue;
    }

    if (ch === '$' && str[i + 1] === "'") {
      hasWord = true;
      if (quoted === 'none') quoted = 'single';
      const e = ansiCEnd(str, i + 1);
      { const v = ansiCDecode(str.slice(i + 2, e)); const from = buf.length; if (/[{},]/.test(v)) braceQuoted = true; buf += v; frag(from, 'S'); if (v.endsWith('$')) dollarLen = buf.length; }
      i = e + 1;
      continue;
    }

    if (ch === '$' && str[i + 1] === '"') { i++; continue; } // `$"…"` is "…" outside a translation locale

    if (ch === "'") {
      hasWord = true;
      if (quoted === 'none') quoted = 'single';
      const j = str.indexOf("'", i + 1);
      const end = j === -1 ? str.length : j;
      if (/[{},]/.test(str.slice(i + 1, end))) braceQuoted = true;
      { const from = buf.length; buf += str.slice(i + 1, end); frag(from, end === i + 1 && j !== -1 ? 'E' : 'S'); }
      if (end > i + 1 && str[end - 1] === '$') dollarLen = buf.length;
      i = end + 1;
      continue;
    }

    if (ch === '"') {
      hasWord = true;
      if (quoted === 'none') quoted = 'double';
      i++;
      const dqFrom = buf.length;
      const dqAt = i;
      let dqParam = 0;
      while (i < str.length && str[i] !== '"') {
        const c = str[i];
        if (c === '\\' && i + 1 < str.length && '"\\$`\n'.includes(str[i + 1])) {
          if (str[i + 1] !== '\n') { const from = buf.length; buf += str[i + 1]; frag(from, 'S'); if (str[i + 1] === '$') dollarLen = buf.length; }
          i += 2;
          continue;
        }
        if (c === '$' && str[i + 1] === '(') {
          const e = findParenClose(str, i + 2);
          { const sub = str.slice(i + 2, e); nested.push(sub); wordSubs.push(sub); wordSubPos.push({ at: buf.length, dq: true }); }
          i = e + 1;
          continue;
        }
        if (c === '`') {
          const j = str.indexOf('`', i + 1);
          const e = j === -1 ? str.length : j;
          { const sub = str.slice(i + 1, e); nested.push(sub); wordSubs.push(sub); wordSubPos.push({ at: buf.length, dq: true }); }
          i = e + 1;
          continue;
        }
        if (c === '$') expDouble = true;
        if (c === '{' && (dqParam > 0 || str[i - 1] === '$')) dqParam++;
        else if (c === '}' && dqParam > 0) dqParam--;
        else if (c === '{' || c === '}' || (c === ',' && dqParam === 0)) braceQuoted = true;
        buf += c;
        if (c === '$') dollarLen = buf.length;
        i++;
      }
      if (dqParam > 0) braceQuoted = true;
      frag(dqFrom, i === dqAt && str[i] === '"' ? 'E' : 'D');
      i++;
      continue;
    }

    if (ch === '\\') {
      if (str[i + 1] === '\n') { i += 2; continue; } // line continuation
      hasWord = true;
      if (expectTag) expectTag.escaped = true;
      braceEsc = true;
      if (str[i + 1] === '{' || str[i + 1] === '}' || str[i + 1] === ',') braceQuoted = true;
      if (i + 1 < str.length) { const from = buf.length; buf += str[i + 1]; frag(from, 'S'); if (str[i + 1] === '$') dollarLen = buf.length; }
      i += 2;
      continue;
    }

    if (ch === '$' && str[i + 1] === '(') {
      hasWord = true;
      const e = findParenClose(str, i + 2);
      { const sub = str.slice(i + 2, e); nested.push(sub); wordSubs.push(sub); wordSubPos.push({ at: buf.length, dq: false }); }
      if (expectTag && heredocTagsAsWords) buf += str.slice(i, e + 1); // #5513: the tag is taken literally
      i = e + 1;
      continue;
    }

    if (ch === '$' && str[i + 1] === '{') {
      hasWord = true;
      expBare = true;
      const e = findBraceClose(str, i + 2);
      const inner = str.slice(i + 2, e);
      const innerSubs = [];
      collectSubstitutions(inner, innerSubs);
      for (const sub of innerSubs) { nested.push(sub); wordSubs.push(sub); wordSubPos.push({ at: -1, dq: false }); }
      buf += str.slice(i, e + 1);
      i = e + 1;
      continue;
    }

    if (ch === '`') {
      hasWord = true;
      const j = str.indexOf('`', i + 1);
      const e = j === -1 ? str.length : j;
      { const sub = str.slice(i + 1, e); nested.push(sub); wordSubs.push(sub); wordSubPos.push({ at: buf.length, dq: false }); }
      if (expectTag && heredocTagsAsWords) buf += str.slice(i, e + 1); // #5513: the tag is taken literally
      i = e + 1;
      continue;
    }

    if ((ch === '<' || ch === '>') && str[i + 1] === '(') {
      flush();
      const e = findParenClose(str, i + 2);
      const inner = str.slice(i + 2, e);
      nested.push(inner);
      // Emit a word carrying the inner script so a shell / `source` operand
      // (`sh <(echo 'cat .env')`) can reconstruct it; the bare nested recursion
      // above only sees `echo …`, whose operands are not read.
      tokens.push({ kind: 'word', text: str.slice(i, e + 1), quoted: 'none', seg, procsub: inner });
      i = e + 1;
      continue;
    }

    if (ch === '\n') {
      sep('\n');
      i++;
      if (heredocs.length) {
        const r = consumeHeredocBodies(str, i, heredocs);
        for (const b of r.bodies) {
          // Emit a heredoc token per body (quoted included) — the body is the
          // stdin script only a shell interpreter runs. Kept out of `words`.
          tokens.push({ kind: 'heredoc', text: b.body, quoted: b.quoted, tagEscaped: b.tagEscaped, seg: b.seg });
          if (!b.quoted) collectSubstitutions(b.body, nested); // bash expands $( ) here
        }
        heredocs = [];
        i = r.end;
      }
      continue;
    }

    // #5513: a CR is not a bash metacharacter, so inside a heredoc tag it is part of the word
    // (a CRLF command's terminator line is `EOF` + CR).
    if (ch === '\r' && expectTag && hasWord && heredocTagsAsWords) {
      buf += ch;
      i++;
      continue;
    }

    if (ch === ' ' || ch === '\t' || ch === '\r') {
      flush();
      i++;
      continue;
    }

    if (ch === '#' && !hasWord) {
      const j = str.indexOf('\n', i);
      i = j === -1 ? str.length : j;
      continue;
    }

    if (ch === '<' || ch === '>' || (ch === '&' && str[i + 1] === '>')) {
      let fd = '';
      if (hasWord && quoted === 'none' && /^\d+$/.test(buf)) {
        fd = buf;
        buf = '';
        frags = null;
        hasWord = false;
      } else {
        flush();
      }
      let j = i;
      let text;
      if (str.startsWith('<<<', j)) { text = '<<<'; j += 3; }
      else if (str.startsWith('<<-', j)) { text = '<<-'; j += 3; }
      else if (str.startsWith('<<', j)) { text = '<<'; j += 2; }
      else if (str.startsWith('&>>', j)) { text = '&>>'; j += 3; }
      else if (str.startsWith('&>', j)) { text = '&>'; j += 2; }
      else if (str.startsWith('>>', j)) { text = '>>'; j += 2; }
      else if (str.startsWith('>|', j)) { text = '>|'; j += 2; }
      else { text = ch; j += 1; }
      if (text === '<<' || text === '<<-') {
        expectTag = { stripTabs: text === '<<-' };
        i = j;
        continue;
      }
      let dup = false;
      if ((text === '<' || text === '>') && str[j] === '&' && /[\d-]/.test(str[j + 1] || '')) {
        let k = j + 1;
        while (k < str.length && /[\d-]/.test(str[k])) k++;
        text += str.slice(j, k);
        j = k;
        dup = true;
      } else if ((text === '<' || text === '>') && str[j] === '&') {
        text += '&';
        j += 1;
      }
      op(fd + text, text[0] === '<' && text !== '<<<', dup);
      i = j;
      continue;
    }

    // Lookahead first, THEN record the full operator, so `a || bash` reports
    // `||` (no pipe inference) and `a | bash` reports `|` (pipe inference).
    if (ch === ';') {
      let text = ';';
      i++;
      if (str[i] === ';') { text = ';;'; i++; }
      sep(text);
      continue;
    }
    if (ch === '|') {
      let text = '|';
      i++;
      if (str[i] === '|') { text = '||'; i++; }
      else if (str[i] === '&') { text = '|&'; i++; }
      sep(text);
      continue;
    }
    if (ch === '&') {
      let text = '&';
      i++;
      if (str[i] === '&') { text = '&&'; i++; }
      sep(text);
      continue;
    }
    if (ch === '(' || ch === ')') {
      sep(ch);
      i++;
      continue;
    }
    if ((ch === '{' || ch === '}') && !hasWord && (i + 1 >= str.length || /[\s;&|)]/.test(str[i + 1]))) {
      sep(ch);
      i++;
      continue;
    }

    hasWord = true;
    if (ch === '$') expBare = true;
    if (ch === '{') { braceBare = true; if (buf.length === dollarLen) braceQuoted = true; }
    buf += ch;
    if (ch === '$') dollarLen = buf.length;
    i++;
  }
  if (hasWord) wend = str.length;
  flush();
  return { tokens, nested };
}


module.exports = { findParenClose, findBraceClose, readHeredocTag, consumeHeredocBodies, collectSubstitutions, tokenize, setHeredocReading };
