'use strict';
// bash-bracket.js — bash's bracket-expression syntax (`[…]` in a glob), parsed once for every dhx
// glob-to-regex translator. It reports what bash would test; each caller owns its regex flags and
// output, because their contracts differ (the key-read guard emits `[^/]` under `u`; the deny
// re-evaluator's globRegex uses `.` under `is`). Both callers want a regex that matches AT LEAST
// what bash matches, so the parser is exact where bash is measurable and THROWS where it is not:
// every caller's catch answers "may match".
// Rules, measured against bash 5 in C.UTF-8 on 2026-10-27 (hooks docs/decisions.md row of that date):
//   - `[!` and `[^` negate.
//   - a `]` right after `[`, `[!` or `[^` is a member; the class ends at the next `]`.
//   - `a-z` is a range; a reversed range (`o-e`) matches nothing, so it is dropped (the other
//     members stay: `[z-ar]` is `r`). A `-` first or last is a member.
//   - `\x` is the member `x`.
//   - `[:name:]` adds the class's ASCII members, exactly as bash reads them (POSIX_ASCII), and
//     sets `nonAscii`: bash's class may also hold non-ASCII characters (`é`, `ß` are alpha), so a
//     caller adds every non-ASCII character to a positive class and none to a negated one.
//   - `[.c.]` with a single character is the member `c`.
//   - THROWS where bash has no single reading: `[=c=]` anywhere (a character the equivalence
//     class matches closes the bracket at the next `]`; one it misses reads on past that `]` as a
//     member, so `[[=a=]]r[]` matches `ar[]` and also `]` `r` `[` alone, never `a` alone); a class
//     form starting or ending a range (`[*z_-[:digit:][]` matches `z` alone; `[.r.]-x` is a
//     range from `r`, not the member `-`), including an escaped `\[` before
//     `.` (bash unescapes the range end first, then reads `[.`: `i[[-\[.r.]zr]` matches `id`); an
//     unknown class name (`[:foo:]` matches nothing); a named collating symbol (`[.space.]` is a
//     space); and an unterminated `[:` or `[.` (`x[[:alpha]` matches `xa` and `x:`, not `x[`).
//   - no closing `]`: null — bash reads the `[` as a literal character.

const isClassForm = (cps, j) => cps[j] === '[' && (cps[j + 1] === ':' || cps[j + 1] === '=' || cps[j + 1] === '.');

// ASCII members of each class bash knows, as [lo, hi] code-point pairs (measured over 0x00-0x7F).
const R = (lo, hi) => [String.fromCodePoint(lo), String.fromCodePoint(hi)];
const UPPER = [R(0x41, 0x5a)];
const LOWER = [R(0x61, 0x7a)];
const DIGIT = [R(0x30, 0x39)];
const PUNCT = [R(0x21, 0x2f), R(0x3a, 0x40), R(0x5b, 0x60), R(0x7b, 0x7e)];
const POSIX_ASCII = {
  alpha: [...UPPER, ...LOWER],
  digit: DIGIT,
  alnum: [...DIGIT, ...UPPER, ...LOWER],
  upper: UPPER,
  lower: LOWER,
  space: [R(0x09, 0x0d), R(0x20, 0x20)],
  blank: [R(0x09, 0x09), R(0x20, 0x20)],
  punct: PUNCT,
  print: [R(0x20, 0x7e)],
  graph: [R(0x21, 0x7e)],
  cntrl: [R(0x00, 0x1f), R(0x7f, 0x7f)],
  xdigit: [...DIGIT, R(0x41, 0x46), R(0x61, 0x66)],
  word: [...DIGIT, ...UPPER, R(0x5f, 0x5f), ...LOWER],
};

const untranslatable = (why) => new Error(`bash-bracket: ${why} has no single reading`);

// `cps`: the pattern as an array of code points; `i`: the index of its `[`.
// Returns { end, negated, members, ranges, nonAscii } — `end` is the index after the closing `]`,
// `members` single code points, `ranges` ascending [lo, hi] pairs — or null when nothing closes it.
function parseBracket(cps, i) {
  const n = cps.length;
  let j = i + 1;
  let negated = false;
  if (cps[j] === '!' || cps[j] === '^') { negated = true; j++; }
  const members = [];
  const ranges = [];
  let nonAscii = false;
  let first = true;
  for (;;) {
    if (j >= n) return null;
    let c = cps[j];
    if (c === ']' && !first) break;
    first = false;
    if (isClassForm(cps, j)) {
      const kind = cps[j + 1];
      if (kind === '=') throw untranslatable('an equivalence class');
      let k = j + 2;
      while (k + 1 < n && !(cps[k] === kind && cps[k + 1] === ']')) k++;
      if (k + 1 >= n) throw untranslatable(`an unterminated [${kind}`);
      const name = cps.slice(j + 2, k);
      if (kind === ':') {
        const set = POSIX_ASCII[name.join('')];
        if (!set) throw untranslatable(`the class name [:${name.join('')}:]`);
        ranges.push(...set);
        nonAscii = true;
      } else if (name.length === 1) members.push(name[0]);
      else throw untranslatable(`the collating symbol [.${name.join('')}.]`);
      j = k + 2;
      if (cps[j] === '-' && j + 1 < n && cps[j + 1] !== ']') throw untranslatable('a range starting at a class form');
      continue;
    }
    if (c === '\\' && j + 1 < n) { c = cps[j + 1]; j += 2; } else j++;
    if (cps[j] === '-' && j + 1 < n && cps[j + 1] !== ']') {
      if (isClassForm(cps, j + 1)) throw untranslatable('a class form ending a range');
      let hi = cps[j + 1];
      if (hi === '\\' && j + 2 < n) {
        hi = cps[j + 2];
        if (hi === '[' && cps[j + 3] === '.') throw untranslatable('an escaped [ opening a collating range end');
        j += 3;
      } else j += 2;
      if (c.codePointAt(0) <= hi.codePointAt(0)) ranges.push([c, hi]);
      continue;
    }
    members.push(c);
  }
  return { end: j + 1, negated, members, ranges, nonAscii };
}

// bash's nocaseglob / nocasematch fold: each code point lowered on its own, as glibc towlower does
// (`İ` → `i`, where String#toLowerCase gives two code points). Range ends fold too, so `[e-R]`
// folds to `[e-r]` and `[Z-a]` to the empty `[z-a]`; class names are already lower case, and bash
// does not fold a class's members (`[[:upper:]]` under nocasematch still misses `r`).
function foldCase(s) {
  return Array.from(s, (c) => (c === 'İ' ? 'i' : c.toLowerCase())).join('');
}

module.exports = { parseBracket, foldCase, POSIX_ASCII };
