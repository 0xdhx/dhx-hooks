// shell-tokenize.js — the shell tokenizer shared by dhx Bash guards.
//
// GENERATED — do not hand-edit. scripts/vendor-dhx-key-read-guard.py slices this section out
// of its dhx/dhx-key-read-guard.js build (vendored from GSD's hooks/gsd-secret-read-guard.js,
// gsd-hook-version 1.22.0, sha256 667651de3c85d8f7…: its dollar-quoting readers and pass-1
// tokenizer, which read a command four ways — false (the plain reading, as before GSD #5255),
// 'bash', 'zsh' and 'dash' — and charge a reader work budget; plus the dhx per-word `subs` record,
// its `subPos` splice positions, the per-word `expBare` / `expDouble` expansion flags, the per-word
// `braceBare` / `braceQuoted` / `braceEsc` brace flags, the per-word `globBare` / `globQuoted` glob flags, its `frags`
// quoted fragments, opt-in word spans, the heredoc token's `tagEscaped`, the case-aware `$( )` end,
// the nested `${…}` end of the plain reading, and, opted into with `cond`, one segment per `[[ … ]]`
// test: its `&&`, `||`, `(` and `)` are words of the test, not separators).
// A parser fix goes into that script and both files are rebuilt together.
//
// Consumers: dhx/dhx-key-read-guard.js (key-read scan, through the internal entry points at the
// end, every reading passed explicitly), dhx/lib/shell-commands.js (the deny re-evaluator in that
// same process, and the CLI dhx/dhx-git-destructive-guard.sh calls) and
// dhx/lib/worktree-write-targets.js, through `tokenize(text, options)` and
// `collectSubstitutions(body, nested)`, which read bash's way.

'use strict';

// ---------------------------------------------------------------------------
// Bash command scan — dollar-quoting (`$'…'`, `$"…"`)
// ---------------------------------------------------------------------------

// #5255: dollar-quoting is read four ways, and which one applies depends on
// the shell that runs the text, which a hook cannot see (zsh is the Bash
// tool's shell on macOS; dash is `sh` on Debian and Ubuntu, and so a `sh -c`
// body there):
//   bash  `$'…'` is ANSI-C quoting — a backslash escapes the next character,
//         so `\'` does not close the span — and the word is the decoded value
//         (`$'.e\x6ev'` is `.env`); `$"…"` is `"…"`.
//   zsh   the same span end, but its own decoding (decodeAnsiCZsh): an unknown
//         escape drops its backslash (`$'.env.\local'` is `.env.local`), a
//         bare `\x` or `\u` is a NUL that cuts the argument (`$'.env\u'` is
//         `.env`), and it decodes heredoc tags, so a tag can end the heredoc
//         on a different line; `$"…"` is `$` and `"…"`. And a run of `$`
//         before `'` always ends in a `$'` opener: `$$'x'` is the PID and a
//         span, where bash reads the PID and a plain 'x' (opensAnsiC); after
//         an even run only `\\` and `\'` are escapes in it, though the zsh
//         reading decodes it in full (opensAnsiC). In `$(( ))`, `(( ))` and
//         `$[ ]` a quote is not one (zshMathEnd).
//   dash  `$` is a literal and the quote after it a plain one, and a run of
//         `$` pairs left to right as bash's does: `$${` is the PID and a `{`.
//   plain the scan as it was before #5255: dash's quoting, but a run is not
//         paired, so `$${` opens a `${…}` at its second `$`.
// Each reading hides what another runs:
//   echo $'x\'y'; cat .env          bash and zsh run `cat .env`; dash's and the
//                                   plain reading see a quote that never closes
//   echo $'x\'; cat .env; echo '\'  dash runs `cat .env`; the ANSI-C readings
//                                   see one quoted word
//   echo $${$'\''}'; cat .env       dash runs `cat .env`; the other three see
//                                   a quote that never closes
// So a command holding either form is scanned under all four and denied on
// any (findKeyRead). The plain reading is the scan as it was before #5255,
// but for a brace in a heredoc tag, which is read both ways (heredocBraceTags),
// so nothing it denied can become allowed. Every scanner below takes `reading`:
// false for the plain reading, or the shell whose reading it is doing —
// 'bash' or 'zsh', which have ANSI-C quoting, or 'dash', which does not.
// Not reached: the word text inside `${…}` is not scanned, so a `$'…'` there is
// not decoded (the `$VAR` indirection gap in the header) — the readings other
// than the plain one read a `${…}` on past a `}` inside a quote, a span, a
// `$( )`, `<( )` or backticks, also within "…", and once it closes scan the
// commands of those last three (ansiCBraceClose). Comments are not read in a
// `$( )`, on any reading: where the shell's grammar outruns that (a `#`
// comment or a `case` pattern's `)` in a `$( )` in a `${…}`) they can end one
// later than the shell does, so the scan is run again with that reader off,
// and its verdict stands (readAsBefore). A command nested deeper than
// MAX_NESTING_DEPTH is not scanned at all. Several thousand levels of `$( )`
// overflow the parser's stack; that fails closed, as `command-too-complex` (findKeyRead). A heredoc tag
// word inside `$( )` holding a `${…}`, `$(…)`, backtick or bare carriage
// return is read by the span-unaware path, so its end can differ from the
// shell's. bash 3.2 (`/bin/bash` on macOS) is not modelled: it has no `\u` /
// `\U` and reads `\c` differently, and on 4,000 generated spans every value
// where it differed from 5.2 still held a backslash or a control byte, which
// no protected name contains.

// The run of `$` starting at `i`: `end` is the index just past it, `last` the
// index of its last `$`, `atQuote` whether a quote follows, and `owned`
// whether a `$` opens that quote. `$$` is the PID and pairs left to right, so
// only an odd `$` left over owns the quote: `$$'x'` is the PID and a plain
// 'x', `$$$'x'` is the PID and `$'x'`. That is bash's and dash's pairing;
// zsh's differs before `'` (opensAnsiC). bash's pairing also decides `{` and
// `(` after a run — `$${` is the PID and a `{` — where zsh's lexer opens a
// `${…}` after any run (tokenize).
// Callers consume the whole run in one step — a megabyte of `$` is read once,
// not once per character.
function dollarRun(str, i) {
  let end = i;
  let last = i;
  let dollars = 0;
  // bash removes `\<newline>` line continuations before it tokenizes, so one
  // does not break a run of `$`: `$\<newline>$'x'` is `$$'x'` to bash, a PID
  // and a plain quote, not ANSI-C quoting. So the run's text is `dollars`
  // `$` characters, never `str.slice(i, end)`, and a caller that does not
  // consume the whole run stops on `last`, never on `end - 1`, which can be
  // the newline of a continuation (`cat $$\<newline> .env` is `cat $$ .env`).
  for (;;) {
    if (str[end] === '$') { dollars++; last = end; end++; }
    else if (str[end] === '\\' && str[end + 1] === '\n') { end += 2; }
    else break;
  }
  const atQuote = str[end] === "'" || str[end] === '"';
  return { end, last, dollars, atQuote, owned: atQuote && dollars % 2 === 1 };
}

// Whether the run's last `$` belongs to the quote after it, under the reading
// `shell`: always for `$'…'`, and for `$"…"` only in bash — zsh keeps the `$`.
// Never under dash's, which has no dollar-quoting.
function ownsQuote(run, str, shell) {
  return shell !== 'dash' && run.owned && (str[run.end] === "'" || shell === 'bash');
}

// Whether the `'` after the run opens a `$'…'` span under the reading `shell`.
// bash pairs the run left to right, so only an odd run does. zsh opens one
// after any run, so `echo $$'\''; cat .env` runs the read under zsh, but after
// an even run it takes only `\\` and `\'` as escapes: `$$'\x41'` is the PID
// and `\x41`, `$$$'\x41'` the PID and `A` (zsh 5.9; a heredoc tag after an
// even run is decoded in full). The zsh reading decodes the span in full
// there too: the bash reading takes the same text as a plain quote, whose
// value is zsh's but for those two escapes. dash never does.
function opensAnsiC(run, str, shell) {
  return str[run.end] === "'" && shell !== 'dash' && (shell === 'zsh' ? run.dollars > 0 : run.owned);
}

// A run of 2+ `$` at `i` inside "…" under any reading but the plain one, or
// null.
// bash, zsh and dash all pair it left to right there: `"$$(x)"` is the PID
// and `(x)`, and `"$$$(…)"` the PID and a `$(…)`. So the "…" ends at its own
// `"`: zsh and dash run `echo "$$(" ; cat .env`, and bash, whose expansion of
// that word fails, drops the rest of its line but runs the next one, so
// `echo $${"$$("` then a newline and `cat .env` runs the read in bash too.
// Returns the PIDs' text and where reading resumes: past an even run, or on
// an odd run's last `$`, for the `$(` test after it.
function quotedRun(str, i) {
  const run = dollarRun(str, i);
  if (run.dollars < 2) return null;
  const odd = run.dollars % 2 === 1;
  return { text: '$'.repeat(odd ? run.dollars - 1 : run.dollars), next: odd ? run.last : run.end };
}

// Index of the `'` closing a `$'…'` span whose opening quote is at `i`, or -1
// when it never closes. A backslash escapes the next character, so `\'` and
// `\\` never close the span. The one definition of where a span ends, shared
// by tokenize, findParenClose and readHeredocTag.
function ansiCQuoteEnd(str, i) {
  i++;
  while (i < str.length && str[i] !== "'") i += str[i] === '\\' ? 2 : 1;
  return i < str.length ? i : -1;
}

// Index of the `}` closing a `${` opened just before `i`, under the reading
// `shell`, or -1 when none does. `inDq` is set for a `${…}` inside "…". The
// shells read quoting inside `${…}`, so a `}` inside "…", a `$( )`, `<( )`
// or backticks, or after a backslash, does not end it, nor one inside '…' or
// a `$'…'` span: the `'` closing a plain quote opens no span, so `${x#'$'}`
// ends at its own `}` and `cat $'.env'` after it is read. Within "…" a `'`
// is a quote to bash, to dash only after a pattern operator (`#`, `##`, `%`,
// `%%`), and text to zsh: `"${x:-'}'}"` ends at the first `}` in dash and
// zsh, where bash reads on (bracePatternOp). A `${` inside is read the same
// way, by its own operator, and a `$(` opens a substitution, each after a run
// of `$` paired as the reading pairs one (tokenize), except that zsh opens a
// `${` after any run outside "…". bash also skips a `<( )` or `>( )` within
// "…" whole, and can run it there. The commands of each `$( )`, `<( )` and
// backtick span inside go to `nested`, when given: the shell runs them when
// it expands the `${…}` (`echo ${x:-`cat .env`}`); tokenize keeps them only
// when the `${…}` closes. The rest of its text is not scanned
// (`cat ${x:-.env}` is the `$VAR` gap in the header). The shell runs nothing
// from a line whose `${` never closes, and one reading's shell can fail where
// another's runs (dash has no `$'…'`), so tokenize then ends the `${…}` at
// its first `}`, as the plain reading does, rather than read the rest of the
// line as its text: a read after it is seen.
function ansiCBraceClose(str, i, shell, nested, inDq) {
  if (asBefore) return ansiCBraceCloseBefore(str, i, shell);
  const quotes = !inDq || shell === 'bash' || (shell === 'dash' && bracePatternOp(str, i));
  const span = (from, to) => { if (nested) nested.push(str.slice(from, to)); return to + 1; };
  let read = i;
  while (i < str.length) {
    chargeReader(i + 1 - read);
    read = i + 1;
    const ch = str[i];
    if (ch === '}') {
      return i;
    } else if (ch === '\\') {
      i += 2;
    } else if ((ch === "'" && quotes) || ch === '`') {
      const j = str.indexOf(ch, i + 1);
      if (j === -1) return unclosed(str, read);
      i = ch === '`' ? span(i + 1, j) : j + 1;
    } else if (ch === '"') {
      const j = doubleQuoteEnd(str, i + 1, shell, nested);
      if (j >= str.length) return unclosed(str, read);
      i = j + 1;
    } else if ((ch === '<' || ch === '>') && str[i + 1] === '(' && (!inDq || shell === 'bash')) {
      const e = findParenClose(str, i + 2, shell);
      if (e >= str.length) return unclosed(str, read);
      i = span(i + 2, e);
    } else if (ch !== '$') {
      i++;
    } else {
      const run = dollarRun(str, i);
      const math = str[run.end] === '[' ? zshMathEnd(str, run.end, shell) : -1;
      if (math !== -1) {
        if (nested) collectSubstitutions(str.slice(run.end + 1, math), nested, shell);
        i = math + 1;
      } else if (quotes && opensAnsiC(run, str, shell)) {
        const end = ansiCQuoteEnd(str, run.end);
        if (end === -1) return unclosed(str, read);
        i = end + 1;
      } else if (run.dollars % 2 === 1 && str[run.end] === '(') {
        const e = findParenClose(str, run.end + 1, shell);
        if (e >= str.length) return unclosed(str, read);
        i = span(run.end + 1, e);
      } else if ((run.dollars % 2 === 1 || (shell === 'zsh' && !inDq)) && str[run.end] === '{') {
        const e = ansiCBraceClose(str, run.end + 1, shell, nested, inDq);
        if (e === -1) return unclosed(str, read);
        i = e + 1;
      } else {
        i = run.end; // a quote or `$"…"` after the run: the branches above read it
      }
    }
  }
  return unclosed(str, read);
}

// The simple end of a `${…}`, for readAsBefore:
// it skips only `$'…'` spans, and a span that never closes ends at the next `}`.
function ansiCBraceCloseBefore(str, i, shell) {
  while (i < str.length && str[i] !== '}') {
    if (str[i] !== '$') { i++; continue; }
    const run = dollarRun(str, i);
    if (opensAnsiC(run, str, shell)) {
      const end = ansiCQuoteEnd(str, run.end);
      if (end === -1) return str.indexOf('}', i);
      i = end + 1;
    } else {
      i = run.end;
    }
  }
  return i < str.length ? i : -1;
}

// Whether the `${…}` whose text starts at `i` removes a pattern: its name
// (dash has no arrays, so no subscript), then `#` or `%` (`${x#…}`,
// `${x%%…}`; `${#x}` is a length). dash removes a line continuation before it
// reads any of it, so `${x\<newline>%…` removes a pattern too.
function bracePatternOp(str, i) {
  const skip = (p) => { while (str[p] === '\\' && str[p + 1] === '\n') p += 2; return p; };
  const next = (p, re) => { while (p < str.length && re.test(str[p])) p = skip(p + 1); return p; };
  const start = skip(i);
  const ch = str[start] || '';
  let end;
  if (/[A-Za-z_]/.test(ch)) end = next(start, /[A-Za-z0-9_]/);
  else if (/[0-9]/.test(ch)) end = next(start, /[0-9]/);
  else if (ch !== '' && '@*#?$!-'.includes(ch)) end = skip(start + 1);
  else return false;
  return str[end] === '#' || str[end] === '%';
}

// The index of the `{` of a `${` at `i` inside "…", or -1: bash and dash remove
// a line continuation first, so `"$\<newline>{x}"` is `"${x}"`. zsh keeps it as
// text there.
function quotedBraceOpen(str, i, shell) {
  if (str[i + 1] === '{') return i + 1;
  if (shell === 'zsh') return -1;
  const run = dollarRun(str, i);
  return run.dollars === 1 && str[run.end] === '{' ? run.end : -1;
}

// The readings a command holding dollar-quoting, or a run of `$` before `{`
// or `(`, is scanned under before the plain one (findKeyRead).
const READINGS = ['bash', 'zsh', 'dash'];

// Single-character escapes of bash's `$'…'`, as byte values.
const ANSI_C_ESCAPES = new Map([
  ['a', 0x07], ['b', 0x08], ['e', 0x1b], ['E', 0x1b], ['f', 0x0c], ['n', 0x0a], ['r', 0x0d],
  ['t', 0x09], ['v', 0x0b], ['\\', 0x5c], ["'", 0x27], ['"', 0x22], ['?', 0x3f],
].map(([ch, byte]) => [ch.charCodeAt(0), byte]));

// Bytes that are not UTF-8 decode lossily, in both readings: a U+FFFD can
// neither spell nor hide a secret name, and every ASCII byte keeps its place
// (the decoder never swallows a byte that follows a bad sequence).
const UTF8_LOSSY = new TextDecoder('utf-8', { ignoreBOM: true });

function hexDigit(byte) {
  if (byte >= 0x30 && byte <= 0x39) return byte - 0x30;
  if (byte >= 0x61 && byte <= 0x66) return byte - 0x57;
  if (byte >= 0x41 && byte <= 0x46) return byte - 0x37;
  return -1;
}

// The value `shell` ('bash' or 'zsh') gives the text between `$'` and its
// closing quote, in a UTF-8 locale, or null when it has none: the text holds a
// literal NUL (bash drops it from a script it reads and no shell can take it
// in an argument), or zsh refuses the line (below). Both readings
// are measured against the shells themselves in
// tests/fixtures/ansi-c-decode-oracle.json.
function decodeAnsiC(raw, shell) {
  if (raw.includes('\0')) return null;
  return shell === 'zsh' ? decodeAnsiCZsh(raw) : decodeAnsiCBash(raw);
}

// bash 5.2's value (ansicstr, lib/sh/strtrans.c). Works on bytes because bash
// does: `$'\xc3\xa9'` is one character, and `$'\xff'` is the byte 0xff, read
// here as U+FFFD. Escapes: the
// single characters above, `\nnn` (one to three octal digits), `\xHH`, and
// `\x{H…}` (every hex digit, the low byte kept — bash's own form since 4.3,
// not zsh's: zsh reads `\x{` as a NUL), `\uHHHH`, `\UHHHHHHHH`, `\cX`; any
// other escape keeps its backslash. A NUL ends the value while the span still
// runs to its quote, and the word goes on after it: `$'.env\0'x` is `.envx`.
function decodeAnsiCBash(raw) {
  if (!raw.includes('\\')) return raw;
  const s = Buffer.from(raw, 'utf8');
  const out = [];
  let k = 0;
  while (k < s.length) {
    let c = s[k++];
    if (c !== 0x5c || k === s.length) { out.push(c); continue; }
    c = s[k++];
    const simple = ANSI_C_ESCAPES.get(c);
    if (simple !== undefined) { out.push(simple); continue; }
    if (c >= 0x30 && c <= 0x37) {
      let v = c - 0x30;
      for (let n = 0; n < 2 && s[k] >= 0x30 && s[k] <= 0x37; n++) v = v * 8 + (s[k++] - 0x30);
      out.push(v & 0xff);
      continue;
    }
    if (c === 0x78) { // x
      if (s[k] === 0x7b) { // `\x{H…}`: every hex digit, the low byte kept
        k++;
        let v = 0;
        while (hexDigit(s[k]) !== -1) v = ((v << 4) | hexDigit(s[k++])) & 0xff;
        if (s[k] === 0x7d) k++;
        out.push(v);
        continue;
      }
      let v = 0;
      let n = 0;
      while (n < 2 && hexDigit(s[k]) !== -1) { v = v * 16 + hexDigit(s[k++]); n++; }
      if (n === 0) out.push(0x5c, c);
      else out.push(v);
      continue;
    }
    if (c === 0x75 || c === 0x55) { // u, U
      const max = c === 0x75 ? 4 : 8;
      let v = 0;
      let n = 0;
      while (n < max && hexDigit(s[k]) !== -1) { v = v * 16 + hexDigit(s[k++]); n++; }
      if (n === 0) out.push(0x5c, c);
      else out.push(...bashCodePointBytes(v));
      continue;
    }
    if (c === 0x63 && k < s.length) { // `\cX`; `\c\\` is one control character
      const x = s[k++];
      if (x === 0x5c && s[k] === 0x5c) k++;
      out.push(x === 0x3f ? 0x7f : x & 0x1f);
      continue;
    }
    out.push(0x5c, c);
  }
  const cut = out.indexOf(0);
  return UTF8_LOSSY.decode(Uint8Array.from(cut === -1 ? out : out.slice(0, cut)));
}

// The bytes bash 5.2 writes for `\u` / `\U`: the UTF-8 pattern extended to
// every value below 2^31, surrogates and values past U+10FFFF included (`\ud800`
// is ed a0 80, `\U7fffffff` six bytes), and nothing at or above 2^31.
function bashCodePointBytes(v) {
  if (v < 0x80) return [v];
  if (v >= 0x80000000) return [];
  const len = v < 0x800 ? 2 : v < 0x10000 ? 3 : v < 0x200000 ? 4 : v < 0x4000000 ? 5 : 6;
  const bytes = new Array(len);
  for (let n = len - 1; n > 0; n--) { bytes[n] = 0x80 | (v & 0x3f); v = Math.floor(v / 64); }
  bytes[0] = ((0xff00 >> len) & 0xff) | v;
  return bytes;
}

// Single-character escapes of zsh's `$'…'` that are not the character itself.
const ZSH_ANSI_C_ESCAPES = new Map([
  ['a', 0x07], ['b', 0x08], ['e', 0x1b], ['E', 0x1b], ['f', 0x0c], ['n', 0x0a], ['r', 0x0d],
  ['t', 0x09], ['v', 0x0b],
].map(([ch, byte]) => [ch.charCodeAt(0), byte]));

// zsh 5.9's value (getkeystring with GETKEYS_DOLLARS_QUOTE, Src/utils.c), or
// null for a code point zsh cannot encode (a surrogate, or past U+10FFFF): zsh
// stops the line at that word, after running the commands before it. Where
// it differs from bash: any other escape drops its backslash (`\.` is `.`,
// `\c` is `c`, `\8` is `8`); `\x` and an octal escape are read by zstrtol
// over a three-byte window, so `\x` skips blanks and takes a sign before up
// to two hex digits and `\x` with none (or `\x{`) is a NUL; `\u` / `\U` with
// no digit is a NUL; `\M` and `\C` (the dash after them optional) set the meta
// bit and mask the control bits of the next character written, `\C-?` being
// DEL. The value keeps its NULs: a command gets the word cut at the first one
// (tokenize), a heredoc tag keeps it. Bytes that are not UTF-8 decode lossily,
// as bash's do.
function decodeAnsiCZsh(raw) {
  if (!raw.includes('\\')) return raw;
  const s = Buffer.from(raw, 'utf8');
  const out = [];
  let meta = 0; // 2: `\M` written after `\C`, applied first
  let control = 0;
  const modify = () => {
    const t = out.length - 1;
    if (meta === 2) { out[t] |= 0x80; meta = 0; }
    if (control) { out[t] = out[t] === 0x3f ? 0x7f : out[t] & 0x9f; control = 0; }
    if (meta) { out[t] |= 0x80; meta = 0; }
  };
  let k = 0;
  while (k < s.length) {
    const c = s[k++];
    if (c !== 0x5c || k === s.length) { out.push(c); modify(); continue; }
    const e = s[k++];
    const simple = ZSH_ANSI_C_ESCAPES.get(e);
    if (simple !== undefined) { out.push(simple); modify(); continue; }
    if (e === 0x4d || e === 0x43) { // M, C
      if (s[k] === 0x2d) k++;
      if (e === 0x4d) meta = 1 + control;
      else control = 1;
      continue;
    }
    if (e === 0x75 || e === 0x55) { // u, U
      const max = e === 0x75 ? 4 : 8;
      let v = 0;
      let n = 0;
      while (n < max && hexDigit(s[k]) !== -1) { v = v * 16 + hexDigit(s[k++]); n++; }
      if (v > 0x10ffff || (v >= 0xd800 && v <= 0xdfff)) return null; // "character not in range"
      out.push(...Buffer.from(String.fromCodePoint(v), 'utf8'));
      continue; // a pending `\M` / `\C` waits for the next character
    }
    if ((e >= 0x30 && e <= 0x37) || e === 0x78) { // octal digit, x
      const hex = e === 0x78;
      let p = hex ? k : k - 1;
      const stop = Math.min(k + 2, s.length);
      while (p < stop && (s[p] === 0x20 || s[p] === 0x09 || s[p] === 0x0a)) p++;
      let neg = false;
      if (p < stop && (s[p] === 0x2d || s[p] === 0x2b)) { neg = s[p] === 0x2d; p++; }
      let v = 0;
      for (; p < stop; p++) {
        const d = hex ? hexDigit(s[p]) : (s[p] >= 0x30 && s[p] <= 0x37 ? s[p] - 0x30 : -1);
        if (d === -1) break;
        v = v * (hex ? 16 : 8) + d;
      }
      k = p;
      out.push((neg ? -v : v) & 0xff);
      modify();
      continue;
    }
    out.push(e);
    modify();
  }
  return UTF8_LOSSY.decode(Uint8Array.from(out));
}

// A shell metacharacter that ends a heredoc TAG word (ansiCTagWord). Not `\r`,
// which bash keeps inside the word, and spelled out rather than `\s`, which
// also matches a no-break space the shell keeps.
const TAG_WORD_END_RE = /[ \t\n;&|<>()]/;

// The start of a `$'…'` word, bounded, for the block payload's `path`.
function quoteExcerpt(str, i) {
  return str.length - i > 40 ? `${str.slice(i, i + 40)}…` : str.slice(i);
}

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
//  - heredocBraceTags: a `{` or `}` where a tag is due is the tag, and a `${` there is its
//    text to dash and the plain reading, since a tag is not expanded. false is the earlier
//    reading, where the brace was a group and the `${` an expansion. A command that met
//    such a tag at any depth (braceTagRead) is scanned that way too, so nothing it denied
//    is allowed. The flag is per command, so findKeyRead keeps it through a pass.
let heredocBodiesSkippedInSpans = true;
let heredocTagsAsWords = true;
let heredocBraceTags = true;
let braceTagRead = false;
// dhx: the key-read guard's findKeyReadUnderOtherReadings switches readings through these; every
// other consumer keeps bash 5's (all three true; the compat entry points force them, see the end
// of this module).
function setHeredocReading(bodiesSkipped, tagsAsWords, braceTags = true) {
  heredocBodiesSkippedInSpans = bodiesSkipped;
  heredocTagsAsWords = tagsAsWords;
  heredocBraceTags = braceTags;
}
function braceTagSeen() { return braceTagRead; }
function clearBraceTagRead() { braceTagRead = false; }

// Reserved words after which the next word is still in command position.
const CMD_POSITION_KEEP = new Set(['if', 'then', 'else', 'elif', 'while', 'until', 'do', '!', '{', 'time']);

// Index of the `)` closing a `$(` / `<(` / `>(` opened just before `i`, or
// str.length when unterminated. Quote- and heredoc-aware so a `)` inside a
// quoted string or a heredoc body never closes the span early, and case-aware
// the way bash's parse_comsub is: the `)` ending a `case` pattern never does.
function findParenClose(str, i, reading) {
  if (str[i] === '(' && str[i - 2] === '$') {
    const math = zshMathEnd(str, i, reading);
    if (math !== -1) return math;
  }
  return scanParenClose(str, i, [], reading);
}

// findParenClose's scan. `heredocTags` is shared with the scan of an enclosing
// unquoted `$( )`, so a heredoc opened in a nested one is consumed at the next
// newline wherever it falls. Under a shell reading each step past the last
// charge is charged to the reader budget (by distance, as GSD's scan charges).
function scanParenClose(str, i, heredocTags, reading) {
  let depth = 1;
  // One frame per open `case`: st 'subj' (its word), 'in' (expects `in`), 'pat'
  // (a pattern list; pd = extglob `(` depth, start = no token of the list yet)
  // or 'body'. Only the top frame acts, and only at its own paren depth.
  const frames = [];
  let cmdPos = true;    // the next word is in command position
  let braceOk = false;  // `{` is reserved off command position (`f() {`, `function f {`)
  let fnName = false;   // the next word names a function (`function f`)
  let word = null;      // the word being read: { raw, quoted, first }
  let read = i;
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
    if (reading) {
      chargeReader(i + 1 - read);
      read = i + 1;
    }
    const ch = str[i];
    if (ch === '\\') {
      if (str[i + 1] !== '\n') wordPart(true); // a backslash-newline is a line continuation
      i += 2;
      continue;
    }
    if (reading && ch === '$') {
      // GSD #5255's steps over a run of `$` under a reading; each is an expanded or quoted
      // word part, never a keyword.
      const run = dollarRun(str, i);
      if (run.atQuote) {
        wordPart(true);
        i = run.end; // a plain quote or `$"…"`: the branches below skip it
        if (opensAnsiC(run, str, reading)) {
          const end = ansiCQuoteEnd(str, i);
          i = end === -1 ? str.length : end + 1;
        }
        continue;
      }
      if (!asBefore && (run.dollars % 2 === 1 || reading === 'zsh') && str[run.end] === '{') {
        const j = ansiCBraceClose(str, run.end + 1, reading, null, false);
        if (j !== -1) { wordPart(true); i = j + 1; continue; }
      }
      if (run.last > i) { wordPart(true); i = run.last; continue; }
    }
    if (ch === "'") {
      wordPart(true);
      const j = str.indexOf("'", i + 1);
      i = j === -1 ? str.length : j + 1;
      continue;
    }
    if (ch === '"') {
      wordPart(true);
      i = doubleQuoteEnd(str, i + 1, reading) + 1;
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
      i = scanParenClose(str, i + 2, heredocTags, reading) + 1;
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
      const tag = readHeredocTag(str, i + 2, reading);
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
  if (reading) chargeReader(str.length - read);
  return str.length;
}

// Under zsh's reading, the index of the bracket closing the arithmetic whose
// opener is at `i` — the `[` of `$[`, or the inner `(` of `$((` or `((` — or
// -1 when there is none, under another reading, or with the ${…} reader off.
// zsh takes a `$[ … ]` and a `$(( … ))` as arithmetic before anything else, and
// in arithmetic a quote is not one: `x$(($"));cat .env`,
// `((x' ));cat .env;''` and `echo ${x+$[ } ' ]}; cat $'.env' #'` run the read.
// `$(( … ))` must end in `))`, or it is a `$( )` holding a subshell, and only a
// body holding a quote can read differently, so only that is taken here. Called
// where a caller goes on one character on -1, so each step is charged:
// unclosed openers would otherwise each read to the end.
function zshMathEnd(str, i, reading) {
  if (reading !== 'zsh' || asBefore) return -1;
  const bracket = str[i] === '[';
  const [open, close] = bracket ? '[]' : '()';
  let depth = 0;
  for (let p = i; p < str.length; p++) {
    chargeReader(1);
    if (str[p] === open) depth++;
    else if (str[p] === close && --depth === 0) {
      if (bracket) return p;
      return str[p + 1] === ')' && /["']/.test(str.slice(i, p)) ? p + 1 : -1;
    }
  }
  return -1;
}

// One element of a "…" at `i` (not its closing `"`), read as `reading` reads
// it. tokenize and doubleQuoteEnd both read a "…" through this alone, so they
// cannot end one in different places. Returns where reading resumes and the
// element's text in the word's value. A backslash escapes `"`, a backslash, `$`, a
// backtick and a newline, which it removes; before any other character it is
// text. Under any reading but the plain one a run of `$` is paired first
// (quotedRun), and an odd run's last `$` is then read as a lone one, so zsh's
// `$[ … ]`, a `${…}` and a `$(` are tested after the run: zsh runs the read
// in `echo "$$$[ " ]"; cat .env`. A `${…}` is not opened in a heredoc tag
// (`inTag`), which is not expanded. The commands of a `$( )` or backtick span
// go to `nested`, when given, and so do those inside a `${…}`: once it
// closes when `keepOnClose`, which tokenize passes, else as they are read.
function dqElement(str, i, reading, inTag, nested, keepOnClose) {
  const c = str[i];
  if (c === '\\' && i + 1 < str.length && '"\\$`\n'.includes(str[i + 1])) {
    return { next: i + 2, text: str[i + 1] === '\n' ? '' : str[i + 1], kind: 'esc', pid: '' };
  }
  let text = '';
  if (reading && c === '$') {
    const run = quotedRun(str, i);
    if (run) {
      text = run.text;
      i = run.next;
      if (str[i] !== '$') return { next: i, text, kind: 'pid', pid: text };
    }
  }
  const pid = text;
  if (str[i] === '$' && str[i + 1] === '[') {
    const math = zshMathEnd(str, i + 1, reading);
    if (math !== -1) {
      const subs = nested ? [] : null;
      if (subs) {
        collectSubstitutions(str.slice(i + 2, math), subs, reading);
        for (const sub of subs) nested.push(sub);
      }
      return { next: math + 1, text: text + str.slice(i, math + 1), kind: 'math', pid, subs };
    }
  }
  const brace = reading && !asBefore && !inTag && str[i] === '$' ? quotedBraceOpen(str, i, reading) : -1;
  if (brace !== -1) {
    const inner = keepOnClose ? [] : nested;
    const j = ansiCBraceClose(str, brace + 1, reading, inner, true);
    if (j !== -1) {
      if (keepOnClose && nested) for (const cmd of inner) nested.push(cmd);
      return { next: j + 1, text: text + str.slice(i, j + 1), kind: 'brace', pid, subs: keepOnClose ? inner : null };
    }
  }
  if (str[i] === '$' && str[i + 1] === '(') {
    const e = findParenClose(str, i + 2, reading);
    const sub = str.slice(i + 2, e);
    if (nested) nested.push(sub);
    return { next: e + 1, text, kind: 'sub', pid, sub };
  }
  if (str[i] === '`') {
    const j = str.indexOf('`', i + 1);
    const e = j === -1 ? str.length : j;
    const sub = str.slice(i + 1, e);
    if (nested) nested.push(sub);
    return { next: e + 1, text, kind: 'sub', pid, sub };
  }
  return { next: i + 1, text: text + str[i], kind: 'char', pid };
}

// Index of the `"` closing a "…" whose text starts at `i`, or str.length
// when it never closes, read by dqElement as tokenize reads it. Shared by
// findParenClose and ansiCBraceClose, which also passes `nested` for the
// commands of the spans inside.
function doubleQuoteEnd(str, i, reading, nested) {
  let read = i;
  while (i < str.length && str[i] !== '"') {
    if (reading) {
      chargeReader(i + 1 - read);
      read = i + 1;
    }
    i = dqElement(str, i, reading, false, nested, false).next;
  }
  if (reading) chargeReader(Math.min(i + 1, str.length) - read);
  return Math.min(i, str.length);
}

// A heredoc tag word that holds a `$'…'` span, read whole the way tokenize
// reads a word — plain and double quotes, a backslash escape, the span's
// value under `shell` — so `<<$'E\x4fF'`, `<<E$'O'F` and `<<'E'$'O'F` all wait
// for `EOF`. zsh decodes a tag too, and where its value differs the heredoc
// ends on a different line: `<<$'\.E'` ends at `.E` in zsh, at `\.E` in bash.
// Returns null for a word with no span: readHeredocTag then reads it exactly
// as it did before #5255.
function ansiCTagWord(str, i, shell) {
  let tag = '';
  let sawSpan = false;
  // #5513's earlier reading ends a tag at any whitespace (readHeredocTag).
  const tagEnd = heredocTagsAsWords ? TAG_WORD_END_RE : /[\s;&|<>()]/;
  while (i < str.length && !tagEnd.test(str[i])) {
    const ch = str[i];
    if (ch === '\\') {
      if (i + 1 < str.length && str[i + 1] !== '\n') tag += str[i + 1]; // `\<newline>` continues the line
      i += 2;
    } else if (ch === '$') {
      const run = dollarRun(str, i);
      // A tag is not expanded, so zsh's `$$'EF'` is `$` and the span (`$EF`),
      // not a PID: the opener takes one `$` under either pairing.
      tag += '$'.repeat(run.dollars - (ownsQuote(run, str, shell) || opensAnsiC(run, str, shell) ? 1 : 0));
      i = run.end; // at the quote, when there is one: the branches below read it
      if (opensAnsiC(run, str, shell)) {
        const end = ansiCQuoteEnd(str, i);
        const raw = str.slice(i + 1, end === -1 ? str.length : end);
        const decoded = decodeAnsiC(raw, shell);
        // An unreadable span is denied where tokenize meets it.
        tag += decoded === null ? raw : decoded;
        sawSpan = true;
        i = end === -1 ? str.length : end + 1;
      }
    } else if (ch === "'") {
      const j = str.indexOf("'", i + 1);
      tag += str.slice(i + 1, j === -1 ? str.length : j);
      i = j === -1 ? str.length : j + 1;
    } else if (ch === '"') {
      i++;
      while (i < str.length && str[i] !== '"') {
        if (str[i] === '\\' && str[i + 1] === '\n') { i += 2; continue; } // line continuation: bash drops it
        if (str[i] === '\\' && i + 1 < str.length && '"\\$`'.includes(str[i + 1])) i++;
        tag += str[i++];
      }
      i++;
    } else {
      tag += str[i++];
    }
  }
  return sawSpan ? { tag, end: Math.min(i, str.length) } : null;
}

// dhx, the plain reading's `${` end: the index of the `}` closing a `${` opened just before `i`
// (str.length - 1 when unterminated). Nested `${ … }`, quoted spans, backslash escapes and
// `$( … )` are skipped, so `${A[@]+"${A[@]}"}` closes at its own brace. A shell reading ends a
// `${` with ansiCBraceClose instead.
function findBraceClose(str, i) {
  let depth = 1;
  while (i < str.length) {
    const ch = str[i];
    if (ch === '\\') { i += 2; continue; }
    if (ch === "'") {
      const j = str.indexOf("'", i + 1);
      i = j === -1 ? str.length : j + 1;
      continue;
    }
    if (ch === '"') {
      i++;
      while (i < str.length && str[i] !== '"') {
        if (str[i] === '\\') { i += 2; continue; }
        if (str[i] === '$' && str[i + 1] === '(') { i = findParenClose(str, i + 2, false) + 1; continue; }
        if (str[i] === '$' && str[i + 1] === '{') { i = findBraceClose(str, i + 2) + 1; continue; }
        i++;
      }
      i++;
      continue;
    }
    if (ch === '$' && str[i + 1] === '(') { i = findParenClose(str, i + 2, false) + 1; continue; }
    if (ch === '$' && str[i + 1] === '{') { depth++; i += 2; continue; }
    if (ch === '}') {
      depth--;
      if (depth === 0) return i;
    }
    i++;
  }
  return str.length - 1;
}

// Reads the tag word after `<<` / `<<-` starting at `i`. Under an ANSI-C
// reading a word that holds a `$'…'` span is read whole (ansiCTagWord), and
// bash's `<<$"EOF"` is `<<"EOF"`.
function readHeredocTag(str, i, reading) {
  let stripTabs = false;
  if (str[i] === '-') { stripTabs = true; i++; }
  while (str[i] === ' ' || str[i] === '\t') i++;
  if (reading) {
    const word = ansiCTagWord(str, i, reading);
    if (word !== null) return { tag: word.tag, quoted: true, stripTabs, end: word.end };
  }
  let quoted = false;
  let tag = '';
  if (reading === 'bash' && str[i] === '$' && str[i + 1] === '"') i++;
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
        const e = findParenClose(str, i + 2, reading);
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
function collectSubstitutions(body, nested, reading) {
  let i = 0;
  while (i < body.length) {
    // bash, zsh and dash all pair a `$` run here left to right: in a body
    // `$$( ' $(cat .env) ' )` is the PID, literal text and a `$(cat .env)`
    // they run. Under every reading but the plain one (the `$$(` trigger brings
    // such a command there) an even run is skipped whole, and an odd run's last `$`
    // is read below; the plain reading reads the body as before #5255. A
    // backslash escapes the next character in a body, so `\$` starts no run.
    if (reading && body[i] === '\\') { i += 2; continue; }
    if (reading && body[i] === '$') {
      const run = dollarRun(body, i);
      if (run.dollars > 1) { i = run.dollars % 2 === 1 ? run.last : run.end; continue; }
    }
    if (body[i] === '$' && body[i + 1] === '(') {
      const e = findParenClose(body, i + 2, reading);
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

// K29: the reserved words a `[[` may follow and still open a test (bash: a reserved word is recognised
// only in command position, and these keep it; `time -p` too).
const COND_LEADS = new Set(['if', 'then', 'elif', 'else', 'do', 'while', 'until', '!', 'time', 'coproc']);

// Tokens: { kind: 'word'|'op'|'sep', text, quoted: 'none'|'single'|'double', seg }.
// opts.cond (K29, opt-in): inside a `[[ … ]]` test, `&&`, `||`, `(` and `)` are word tokens of the
// test's segment, not separators; a test ends at its `]]` word, or early at a separator. Ask for it only
// for text a shell with `[[` runs (bash, zsh, ksh): POSIX sh has none, and runs `[[ a || cat f ]]`'s `cat`.
// opts.spans (2026-10-13, the worktree Bash guard's text-rule allowlist): each word token also
// carries `start` / `end`, the indexes of its first character and of the character after its
// last in `str`, quotes included. Only that guard's top-level tokenization asks for it.
// `op` tokens carry `read` (an input redirect) and `dup` (`>&N`, consumes no
// target). `>&word` / `<&word` with a non-digit word is an op `>&` / `<&` that
// takes the word as its target (`>& file` = `&> file`; `>&$FD` names an fd at
// runtime) — never a `>` followed by the `&` separator. Nested command strings
// are collected separately. `unreadable` is
// `{ code, text }` for the first `$'…'` word of the ANSI-C reading that has
// no value to check — it never closes, or it does not decode — else null.
function tokenize(str, reading, opts = {}) {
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
  let globBare = false;
  let globQuoted = false;
  let liveDollar = -1;
  let frags = null;
  const frag = (from, kind) => { (frags || (frags = [])).push([from, buf.length, kind]); };
  const patQ = (s) => /[*?[\]\\]/.test(s) || (/[-!^]/.test(s) && (buf.includes('[') || s.includes('[')));
  let quoted = 'none';
  let hasWord = false;
  let seg = 0;
  let heredocs = [];
  let expectTag = null;
  let unreadable = null;
  // K29 (opts.cond, opt-in): `cmdPos` — no word or redirect yet in this segment but leading reserved words
  // (`timeLead`: the last was `time`, so `-p` keeps it); `cond` — inside a `[[ … ]]` test; `condFresh` —
  // nothing after its `[[` yet.
  const condReading = opts.cond === true;
  let cmdPos = true;
  let timeLead = false;
  let cond = false;
  let condFresh = false;

  const flush = () => {
    if (!hasWord) return;
    if (expectTag) {
      // Record the current seg (still the `<<` segment — flush runs before the
      // newline sep increments it) so pass 2 can attach the body to the shell.
      heredocs.push({ tag: buf, quoted: quoted !== 'none', tagEscaped: !!expectTag.escaped, stripTabs: expectTag.stripTabs, seg });
      expectTag = null;
    } else {
      // zsh keeps a `\0` escape's NUL in the word and hands a command the
      // word cut there: `$'.env\0'x` is `.env` to zsh, `.envx` to bash.
      const nul = reading === 'zsh' ? buf.indexOf('\0') : -1;
      const tok = { kind: 'word', text: nul === -1 ? buf : buf.slice(0, nul), quoted, seg, subs: wordSubs, subPos: wordSubPos, expBare, expDouble };
      if (spans) { tok.start = wstart; tok.end = wend; }
      if (frags) Object.defineProperty(tok, 'frags', { value: { of: buf, list: frags, raw: str.slice(wstart, wend) } });
      if (braceBare) { tok.braceBare = true; if (braceQuoted) tok.braceQuoted = true; if (braceEsc) tok.braceEsc = true; }
      if (globBare) tok.globBare = true;
      if (globQuoted) tok.globQuoted = true;
      condNote();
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
    globBare = false;
    globQuoted = false;
    liveDollar = -1;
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
    cond = false;
    condFresh = false;
    cmdPos = true;
    timeLead = false;
  };
  // K29: a word about to be pushed opens or closes a test, or ends command position.
  const condNote = () => {
    const plain = quoted === 'none' && !frags && wordSubs.length === 0;
    if (cond) {
      condFresh = false;
      if (plain && buf === ']]') cond = false;
    } else if (cmdPos) {
      if (plain && buf === '[[' && condReading) { cond = true; condFresh = true; cmdPos = false; }
      else if (plain && (COND_LEADS.has(buf) || (timeLead && buf === '-p'))) timeLead = buf === 'time';
      else cmdPos = false;
    }
  };
  // K29: inside a test, the `n` characters at `i` (`&&`, `||`, `(`, `)`) are a word of it. The word before
  // them is flushed first, so a `]]` written against them (`]]&&`) ends the test and they separate again.
  const condOp = (n) => {
    if (!cond) return false;
    flush();
    if (!cond || (condFresh && str[i] === ')')) return false;
    buf = str.slice(i, i + n);
    hasWord = true;
    wstart = i;
    wend = i + n;
    flush();
    return true;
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

    // A run of `$` under any reading but the plain one: dollar-quoting (none
    // under dash's), tested before the plain quote branches (see the
    // dollar-quoting section above), then the run's pairing. The plain
    // reading reads `$` as it did before #5255.
    if (reading && ch === '$') {
      const run = dollarRun(str, i);
      if (run.atQuote) {
        // The `$` run up to the quote, without its line continuations; the
        // `$` that owns the quote is dropped, the rest is literal word text
        // (zsh's `$$'x'` keeps both: the PID, then the span). A heredoc tag
        // is not expanded, so there the opener takes one `$` (ansiCTagWord).
        const opener = ownsQuote(run, str, reading) || (expectTag !== null && opensAnsiC(run, str, reading));
        const literal = '$'.repeat(run.dollars - (opener ? 1 : 0));
        if (literal) { hasWord = true; expBare = true; buf += literal; dollarLen = buf.length; }
        if (opensAnsiC(run, str, reading)) {
          hasWord = true;
          if (quoted === 'none') quoted = 'single';
          // A span that bash reads as a plain quote after a PID (an even run,
          // under zsh's reading) never denies for want of a value: `$$'x'` is
          // the PID and a plain quote, as #5255 requires, so the bash reading
          // judges `echo $$'x\'; ls`. Secret reads in the span's word still
          // count (it can still report them).
          const noValue = (code) => {
            if (unreadable === null && run.owned) unreadable = { code, text: quoteExcerpt(str, run.end - 1) };
          };
          const end = ansiCQuoteEnd(str, run.end);
          if (end === -1) {
            noValue('ansi-c-unterminated');
            i = str.length;
            continue;
          }
          const decoded = decodeAnsiC(str.slice(run.end + 1, end), reading);
          if (decoded === null) {
            noValue('ansi-c-undecodable');
          } else {
            const from = buf.length;
            if (/[{},]/.test(decoded)) braceQuoted = true;
            if (patQ(decoded)) globQuoted = true;
            buf += decoded;
            frag(from, 'S');
            if (decoded.endsWith('$')) dollarLen = buf.length;
          }
          i = end + 1;
          continue;
        }
        // A plain quote after the PID, or `$"…"` — `"…"` to bash, `$` and
        // `"…"` to zsh and dash: the quote branches below take it from here.
        i = run.end;
        continue;
      }
      const math = str[run.end] === '[' ? zshMathEnd(str, run.end, reading) : -1;
      if (math !== -1) {
        hasWord = true;
        expBare = true;
        buf += str.slice(i, math + 1);
        const mathSubs = [];
        collectSubstitutions(str.slice(run.end + 1, math), mathSubs, reading); // zsh expands them
        for (const sub of mathSubs) { nested.push(sub); wordSubs.push(sub); wordSubPos.push({ at: -1, dq: false }); }
        i = math + 1;
        continue;
      }
      // Any other run. bash (and dash) pair it left to right, so an even run
      // is all PIDs and the `{` or `(` after it is a literal: bash runs the
      // rest of `echo $${; cat .env`. zsh's lexer instead opens a `${…}` after
      // the run whatever its length and splits it into PID and text only when
      // it expands it: zsh runs the read in `echo $${x #}; cat .env`, where
      // bash and dash read a comment. So bash's and dash's readings pair; under
      // zsh's the last `$` goes to the `$(` / `${` branches below, as before. A
      // line continuation after that `$` is the main loop's to strip.
      if (!run.atQuote && run.dollars > 1) {
        hasWord = true;
        const odd = run.dollars % 2 === 1 || reading === 'zsh';
        expBare = true;
        buf += '$'.repeat(odd ? run.dollars - 1 : run.dollars);
        dollarLen = buf.length;
        i = odd ? run.last : run.end;
        continue;
      }
    }

    if (ch === "'") {
      hasWord = true;
      if (quoted === 'none') quoted = 'single';
      const j = str.indexOf("'", i + 1);
      const end = j === -1 ? str.length : j;
      if (/[{},]/.test(str.slice(i + 1, end))) braceQuoted = true;
      if (patQ(str.slice(i + 1, end))) globQuoted = true;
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
        const el = dqElement(str, i, reading, expectTag !== null, nested, true);
        if (el.kind === 'esc') {
          if (patQ(el.text)) globQuoted = true;
          if (el.text !== '') { const from = buf.length; buf += el.text; frag(from, 'S'); if (el.text === '$') dollarLen = buf.length; }
          i = el.next;
          continue;
        }
        if (el.pid !== '') { expDouble = true; buf += el.pid; dollarLen = buf.length; }
        const rest = el.text.slice(el.pid.length);
        if (el.kind === 'sub') {
          wordSubs.push(el.sub);
          wordSubPos.push({ at: buf.length, dq: true });
        } else if (el.kind === 'math' || el.kind === 'brace') {
          expDouble = true;
          buf += rest;
          if (el.subs) for (const sub of el.subs) { wordSubs.push(sub); wordSubPos.push({ at: -1, dq: false }); }
        } else if (el.kind === 'char') {
          const at = el.next - 1;
          if (rest === '$') expDouble = true;
          if (rest === '{' && (dqParam > 0 || str[at - 1] === '$')) dqParam++;
          else if (rest === '}' && dqParam > 0) dqParam--;
          else if (rest === '{' || rest === '}' || (rest === ',' && dqParam === 0)) braceQuoted = true;
          if (patQ(rest)) globQuoted = true;
          buf += rest;
          if (rest === '$') dollarLen = buf.length;
        }
        i = el.next;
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
      if (i + 1 < str.length && patQ(str[i + 1])) globQuoted = true;
      if (i + 1 < str.length) { const from = buf.length; buf += str[i + 1]; frag(from, 'S'); if (str[i + 1] === '$') dollarLen = buf.length; }
      i += 2;
      continue;
    }

    if (ch === '$' && str[i + 1] === '(') {
      hasWord = true;
      const e = findParenClose(str, i + 2, reading);
      { const sub = str.slice(i + 2, e); nested.push(sub); wordSubs.push(sub); wordSubPos.push({ at: buf.length, dq: false }); }
      if (expectTag && heredocTagsAsWords) buf += str.slice(i, e + 1); // #5513: the tag is taken literally
      i = e + 1;
      continue;
    }

    if (ch === '$' && str[i + 1] === '{') {
      hasWord = true;
      expBare = true;
      // A heredoc tag is not expanded, so dash ends one at the next metacharacter
      // whatever follows (`<<${;cat .env` runs the read, `<<${;cat .env #}` too).
      if (expectTag && heredocTagsAsWords && heredocBraceTags && reading !== 'bash' && reading !== 'zsh') {
        braceTagRead = true;
        buf += '${';
        i += 2;
        continue;
      }
      const innerSubs = [];
      let e;
      if (reading) {
        const j = ansiCBraceClose(str, i + 2, reading, innerSubs, false);
        if (j === -1) innerSubs.length = 0;
        const k = j === -1 && !asBefore ? str.indexOf('}', i) : j;
        e = k === -1 ? str.length - 1 : k;
      } else {
        // dhx: the plain reading matches the brace with nesting (findBraceClose).
        e = findBraceClose(str, i + 2);
        collectSubstitutions(str.slice(i + 2, e), innerSubs, false);
      }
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
      const e = findParenClose(str, i + 2, reading);
      const inner = str.slice(i + 2, e);
      nested.push(inner);
      // Emit a word carrying the inner script so a shell / `source` operand
      // (`sh <(echo 'cat .env')`) can reconstruct it; the bare nested recursion
      // above only sees `echo …`, whose operands are not read.
      tokens.push({ kind: 'word', text: str.slice(i, e + 1), quoted: 'none', seg, procsub: inner });
      cmdPos = false;
      condFresh = false;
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
          if (!b.quoted) collectSubstitutions(b.body, nested, reading); // bash expands $( ) here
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
      cmdPos = false;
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
    if (ch === '|' && str[i + 1] === '|' && condOp(2)) { i += 2; continue; }
    if (ch === '|') {
      let text = '|';
      i++;
      if (str[i] === '|') { text = '||'; i++; }
      else if (str[i] === '&') { text = '|&'; i++; }
      sep(text);
      continue;
    }
    if (ch === '&' && str[i + 1] === '&' && condOp(2)) { i += 2; continue; }
    if (ch === '&') {
      let text = '&';
      i++;
      if (str[i] === '&') { text = '&&'; i++; }
      sep(text);
      continue;
    }
    if ((ch === '(' || ch === ')') && condOp(1)) { i++; continue; }
    if (ch === '(' && str[i + 1] === '(' && !hasWord) {
      const math = zshMathEnd(str, i + 1, reading);
      if (math !== -1) {
        collectSubstitutions(str.slice(i + 2, math - 1), nested, reading);
        i = math + 1;
        continue;
      }
    }
    if (ch === '(' || ch === ')') {
      sep(ch);
      i++;
      continue;
    }
    // A brace where a heredoc tag is due is the tag (`<<}; cat .env` is tag `}`,
    // then the read), never a group: every shell takes a `{` there, and bash
    // and dash a `}`.
    if ((ch === '{' || ch === '}') && !hasWord && (i + 1 >= str.length || /[\s;&|)]/.test(str[i + 1]))) {
      if (expectTag && heredocTagsAsWords && heredocBraceTags) {
        braceTagRead = true;
      } else {
        sep(ch);
        i++;
        continue;
      }
    }

    hasWord = true;
    if (ch === '$') expBare = true;
    if (ch === '{') { braceBare = true; if (buf.length === dollarLen) braceQuoted = true; }
    if ((ch === '*' || ch === '?') ? buf.length !== liveDollar : ch === '[') globBare = true;
    buf += ch;
    if (ch === '$') { dollarLen = buf.length; liveDollar = buf.length; }
    i++;
  }
  if (hasWord) wend = str.length;
  flush();
  return { tokens, nested, unreadable };
}

// ---------------------------------------------------------------------------
// Reader work budget (dhx: GSD declares it in pass 2; the readers above charge it)
// ---------------------------------------------------------------------------

// Its size: the key-read guard's MAX_SCAN_CHARACTERS (8 × the 1 MiB command cap, in UTF-16
// units). The guard sets it per checked command (setReaderBudget); each compat call starts
// with this much of its own.
const MAX_SCAN_CHARACTERS = 8 * 1024 * 1024;

// Set while readAsBefore runs: ansiCBraceClose, findParenClose, doubleQuoteEnd
// and tokenize then end a `${…}` the simple way, and zshMathEnd reads nothing.
let asBefore = false;

// What is left of the characters the readings' readers (ansiCBraceClose,
// zshMathEnd, and findParenClose and doubleQuoteEnd under a reading) may
// pass in the current command, set with scanBudget. They call each
// other, and when a `${`, `$(` or `$[` inside does not close, the one that
// called it goes on through the text after it and reads it again: so each
// `${$(` or `${"${` doubled their work (with `cat .env` on the line before,
// thirty `${$(` took 36 to 135 s to scan, depending on the host, and a few
// more outlast the hook's 120 s timeout, which lets the command run), and
// text after each unclosed `${$(` or `${"}`, or a
// run of unclosed `$[`, made it quadratic. scanBudget charges only
// scanCommand, which never saw that work. So each reader charges by distance,
// not by step: every character between where it last charged and where it now
// stands, however it got there (a helper's jump over a run of `$`, a quote, a
// `$'…'` span, a heredoc, a nested reader's span), and on a `${` that does not
// close, the rest of the string (unclosed). zshMathEnd, which only steps,
// charges each step. A span a nested reader passed is charged again by the
// reader that jumps over it, so one reader's charge covers another's. Spending
// this throws SCAN_BUDGET_SPENT too, so the reading is unfinished: the read on
// the line before is still named by the plain reading (unless the readings
// also spent scanBudget, which stops the plain reading too), and an
// unfinished command with no read found is denied as `command-too-complex`.
// The plain reading reads as before and charges nothing. The most any of the
// 1,384,856 real agent commands above passes is 339,388.
let readerSteps = MAX_SCAN_CHARACTERS;

// Set when a charge would take more than readerSteps holds: every later charge in the same
// command then throws too, so a reading that finds it spent stops at once.
let readerSpent = false;

// Charges `n` characters read to readerSteps, or throws SCAN_BUDGET_SPENT,
// charging nothing, when that is more than is left.
function chargeReader(n) {
  if (n <= 0) return;
  if (readerSpent || n > readerSteps) {
    readerSpent = true;
    throw SCAN_BUDGET_SPENT;
  }
  readerSteps -= n;
}

// A reader's -1 for a `${` that does not close: the text from `read` to the
// end of `str`, which the reader or one it called has read, is charged.
function unclosed(str, read) {
  chargeReader(str.length - read);
  return -1;
}
const SCAN_BUDGET_SPENT = new Error('secret read guard: scan budget spent');

// ---------------------------------------------------------------------------
// Entry points (dhx)
// ---------------------------------------------------------------------------

// The key-read guard's scan state: it passes each reading explicitly, sets the budget once per
// checked command, and switches readAsBefore's `${…}` reader through these.
function setAsBefore(on) { asBefore = on; }
function setReaderBudget(n) { readerSteps = n; readerSpent = false; }
function readerBudget() { return { left: readerSteps, spent: readerSpent }; }

// Every other consumer: bash's reading by default, bash 5's heredoc readings, and a reader budget of
// its own for the length of the call, so no call can spend, or find spent, another call's budget (a
// raw GSD import exhausts its module-wide budget on call 8,129 of a repeated ordinary 1,043-character
// command). The guard's scan state is put back afterwards. A call that spends its own budget throws
// SCAN_BUDGET_SPENT, as a stack overflow throws RangeError.
function compatCall(fn) {
  const held = [readerSteps, readerSpent, asBefore, braceTagRead, heredocBodiesSkippedInSpans, heredocTagsAsWords, heredocBraceTags];
  readerSteps = MAX_SCAN_CHARACTERS;
  readerSpent = false;
  asBefore = false;
  heredocBodiesSkippedInSpans = true;
  heredocTagsAsWords = true;
  heredocBraceTags = true;
  try {
    return fn();
  } finally {
    [readerSteps, readerSpent, asBefore, braceTagRead, heredocBodiesSkippedInSpans, heredocTagsAsWords, heredocBraceTags] = held;
  }
}

// `options`: undefined or an object — `spans: true` (see tokenize), and `reading` (false for the
// plain reading, or 'bash' / 'zsh' / 'dash'; 'bash' when absent).
function compatTokenize(text, options) {
  if (options !== undefined && (options === null || typeof options !== 'object')) {
    throw new TypeError('shell-tokenize: tokenize(text, options) takes an options object');
  }
  const o = options || {};
  const reading = Object.prototype.hasOwnProperty.call(o, 'reading') ? o.reading : 'bash';
  return compatCall(() => tokenize(text, reading, o));
}

function compatCollectSubstitutions(body, nested, reading = 'bash') {
  return compatCall(() => collectSubstitutions(body, nested, reading));
}

module.exports = {
  tokenize: compatTokenize,
  collectSubstitutions: compatCollectSubstitutions,
  findParenClose: (str, i, reading = 'bash') => compatCall(() => findParenClose(str, i, reading)),
  readHeredocTag: (str, i, reading = 'bash') => compatCall(() => readHeredocTag(str, i, reading)),
  // The plain reading's `${…}` end, and the heredoc body reader, which no reading changes.
  findBraceClose,
  consumeHeredocBodies,
  setHeredocReading,
  // The key-read guard's internal entry points.
  tokenizeReading: tokenize,
  READINGS,
  braceTagSeen,
  clearBraceTagRead,
  setAsBefore,
  setReaderBudget,
  readerBudget,
  SCAN_BUDGET_SPENT,
};
