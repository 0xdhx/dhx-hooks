'use strict';
// bash-bracket.js — bash's bracket-expression syntax (`[…]` in a glob), parsed once for every dhx
// glob-to-regex translator. It reports what bash would test; each caller owns its regex flags and
// output, because their contracts differ (the key-read guard emits `[^/]` under `u`; the deny
// re-evaluator's globRegex uses `.` under `is`). Both callers want a regex that matches AT LEAST
// what bash matches, so the parser widens wherever it cannot be exact and never narrows.
// Rules, measured against bash 5 on 2026-10-27 (hooks docs/decisions.md row of that date):
//   - `[!` and `[^` negate.
//   - a `]` right after `[`, `[!` or `[^` is a member; the class ends at the next `]`.
//   - `a-z` is a range; a reversed range (`o-e`) matches nothing, so it is dropped (the other
//     members stay: `[z-ar]` is `r`). A `-` first or last is a member.
//   - `\x` is the member `x`.
//   - `[:name:]` and `[.c.]` are locale-dependent: the class is reported `widen` (any one
//     character), negated or not. An unterminated one widens too.
//   - THROWS on `[=c=]` anywhere, and on `[:`, `[=` or `[.` ending a range: bash scans those two
//     ways. A character the form matches closes the bracket at the next `]`; one it misses reads
//     on past that `]` as a member, so `[[=a=]]r[]` matches `ar[]` and also the single characters
//     `]` `r` `[`, never `a` alone, and `[*z_-[:digit:][]` matches `z` alone. No regex states a
//     class whose end depends on the character tested; every caller's catch answers "may match".
//   - no closing `]`: null — bash reads the `[` as a literal character.

const isClassForm = (cps, j) => cps[j] === '[' && (cps[j + 1] === ':' || cps[j + 1] === '=' || cps[j + 1] === '.');

// `cps`: the pattern as an array of code points; `i`: the index of its `[`.
// Returns { end, negated, members, ranges, widen } — `end` is the index after the closing `]`,
// `members` single code points, `ranges` ascending [lo, hi] pairs — or null when nothing closes it.
function parseBracket(cps, i) {
  const n = cps.length;
  let j = i + 1;
  let negated = false;
  if (cps[j] === '!' || cps[j] === '^') { negated = true; j++; }
  const members = [];
  const ranges = [];
  let widen = false;
  let first = true;
  for (;;) {
    if (j >= n) return null;
    let c = cps[j];
    if (c === ']' && !first) break;
    first = false;
    if (isClassForm(cps, j)) {
      const kind = cps[j + 1];
      if (kind === '=') throw new Error('bash-bracket: an equivalence class has no single reading');
      let k = j + 2;
      while (k + 1 < n && !(cps[k] === kind && cps[k + 1] === ']')) k++;
      widen = true;
      j = k + 1 < n ? k + 2 : j + 1;   // unterminated: the `[` is a member, already covered by widen
      continue;
    }
    if (c === '\\' && j + 1 < n) { c = cps[j + 1]; j += 2; } else j++;
    if (cps[j] === '-' && j + 1 < n && cps[j + 1] !== ']') {
      if (isClassForm(cps, j + 1)) throw new Error('bash-bracket: a class form ending a range has no single reading');
      let hi = cps[j + 1];
      if (hi === '\\' && j + 2 < n) { hi = cps[j + 2]; j += 3; } else j += 2;
      if (c.codePointAt(0) <= hi.codePointAt(0)) ranges.push([c, hi]);
      continue;
    }
    members.push(c);
  }
  return { end: j + 1, negated, members, ranges, widen };
}

// bash's nocaseglob / nocasematch fold: each code point lowered on its own, as glibc towlower does
// (`İ` → `i`, where String#toLowerCase gives two code points). Range ends fold too, so `[e-R]`
// folds to `[e-r]` and `[Z-a]` to the empty `[z-a]`.
function foldCase(s) {
  return Array.from(s, (c) => (c === 'İ' ? 'i' : c.toLowerCase())).join('');
}

module.exports = { parseBracket, foldCase };
