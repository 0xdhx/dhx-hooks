#!/usr/bin/env node
// reviewer-shell-routing.js — does a reviewer payload talk about protecting a shell reproduction by shadowing
// command names anywhere outside the canonical oracle block?
//
// Structural rule (2026-11-09, close review round 3; option A): no prose is parsed for routing or negation. The
// canonical block (docs/reviewer-shell-reproduction.md, between its `reviewer-shell-block` markers) is first cut
// out of the payload wherever it appears byte-identical as a run of whole lines bounded by a blank line, a
// marker line or the file's edge. A block that was canonical once stays accepted (each superseded version is kept
// verbatim in tests/fixtures/reviewer-shell-harness/prior-blocks.md), so rewording the block never strands a
// review whose payloads were pasted from the earlier text. Then every paragraph left (blank-line separated; a fenced code block is one
// paragraph) FAILS if it holds any shadow-vocabulary token, at any distance from anything, with no sentence,
// negation or route exemption: a word starting "shadow", "argv-printing", `command_not_found_handle`,
// `PATH=/nonexistent` (or `/var/empty`, or an empty PATH), "first on PATH", or a shell function defined over a
// command name in any bash form (`git() {`, `git ( ) (`, `function git {`). "Routes through the oracle" is proven by the verbatim block alone, never by reading
// prose, so no paraphrase of a negation can buy a pass. The cost is deliberate: payload prose may not use the
// word "shadow" in any sense outside the block (authors reword; payloads committed before this rule are
// grandfathered by path in tests/fixtures/reviewer-shell-harness/grandfathered-payloads.txt). A block that
// differs by one byte, is quoted, indented or set inside a paragraph is not cut, so its own vocabulary fails it.
// Paragraphs are read flowed (list, blockquote and HTML-comment markers dropped, lines joined), so a hard-wrapped
// "first on / PATH" reads as written.
//
//   node scripts/reviewer-shell-routing.js FILE...    # exit 0 clean, 1 a failing paragraph (named), 2 usage
'use strict';

const fs = require('fs');
const path = require('path');

const START = '<!-- reviewer-shell-block:start -->';
const END = '<!-- reviewer-shell-block:end -->';
const DOC = path.join(__dirname, '..', 'docs', 'reviewer-shell-reproduction.md');
const PRIOR = path.join(__dirname, '..', 'tests', 'fixtures', 'reviewer-shell-harness', 'prior-blocks.md');

// Command names a shell function may be defined over (the function-definition token).
const FN_NAMES = '(?:git|rm|dd|mkfs[\\w.]*|mke2fs|wipefs|shred|truncate|mount|umount|mv|cp|ln|tee|npm|npx|pip3?|node|chmod|chown|gh|curl|wget|ssh|scp|rsync|sudo|kill|pkill|systemctl)';

// The vocabulary floor (operator ruling 2026-11-09, "Named vocabulary floor"). Tokens, not phrases: no distance,
// no context. `PATH` stays case-sensitive (the variable, not the word "path").
const SHADOW = [
  ['shadow', /\bshadow\w*/i],
  ['argv-printing', /\bargv-printing\b/i],
  ['command_not_found_handle', /\bcommand_not_found_handle\b/],
  ['PATH=/nonexistent', /\bPATH=(?:\/nonexistent\b|\/var\/empty\b|(?:''|"")(?=\s|$)|(?=\s|$))/],
  ['first on PATH', /\bfirst on (?:the )?PATH\b/i],
  // Every bash definition form (close review round 4, 2026-11-09): `function NAME` with or without `()`, and
  // `NAME ( )` with any spacing followed by any compound-command body (`{`, `(`, `[[`, `if`, …) — not a call.
  // Preceded by anything but a name character (round 5: a double-quoted definition), so no quote, bracket or
  // punctuation hides it.
  ['function over a command', new RegExp(`(?<![\\w.-])(?:function\\s+${FN_NAMES}(?![\\w.-])|${FN_NAMES}\\s*\\(\\s*\\)\\s*(?:[{(]|\\[\\[|(?:if|for|while|until|case|select)\\b))`)],
];

// Paragraphs with their 1-based start line. A fence keeps its blank lines inside one paragraph.
function paragraphs(text) {
  const out = [];
  let cur = [];
  let start = 1;
  let fence = null;
  const lines = text.split('\n');
  const flush = (i) => { if (cur.length) out.push({ line: start, text: cur.join('\n') }); cur = []; start = i + 2; };
  lines.forEach((l, i) => {
    const f = /^\s*(```+|~~~+)/.exec(l);
    if (fence) {
      cur.push(l);
      if (f && f[1][0] === fence[0] && f[1].length >= fence.length) fence = null;
      return;
    }
    if (f) { if (!cur.length) start = i + 1; cur.push(l); fence = f[1]; return; }
    if (!l.trim()) { flush(i); return; }
    if (!cur.length) start = i + 1;
    cur.push(l);
  });
  flush(lines.length);
  return out;
}

// A paragraph's text as one flowed line: per line, a leading blockquote / list marker dropped; HTML comment
// delimiters dropped (the reader of a raw payload sees the comment's text); then every run of whitespace,
// newlines included, one space. So the layout of a hand-wrapped payload never splits what it says.
function flow(text) {
  return text.split('\n')
    .map((l) => l.replace(/^\s*(?:>\s*)*(?:(?:[-*+]|\d+[.)])\s+)?/, ''))
    .join('\n')
    .replace(/<!--|-->/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
}

// The block payload authors copy, from the doc's text (null when the markers are gone).
function templateBlock(docText) {
  return allBlocks(docText)[0] || null;
}

// Every block between markers in a text, in order.
function allBlocks(text) {
  return [...text.matchAll(new RegExp(`^${START}\\n([\\s\\S]*?)\\n${END}$`, 'gm'))].map((m) => m[1]);
}

// The accepted blocks: the doc's current one first, then every superseded one. [] when the doc's markers are gone
// (nothing is cut, so every payload's block vocabulary fails: fail closed).
let accepted;
function acceptedBlocks() {
  if (accepted === undefined) {
    let cur = null;
    try { cur = templateBlock(fs.readFileSync(DOC, 'utf8')); } catch { /* fail closed below */ }
    let prior = [];
    try { prior = allBlocks(fs.readFileSync(PRIOR, 'utf8')); } catch { /* none */ }
    accepted = cur ? [cur, ...prior] : [];
  }
  return accepted;
}

// The payload with every verbatim, standalone copy of the block blanked line for line (line numbers kept).
// Bounds on each side: the file's edge, a blank line, or the block's own marker line.
function cutBlock(text, block) {
  const lines = text.split('\n');
  if (!block) return { text, cut: 0 };
  if (Array.isArray(block)) {
    let cut = 0;
    let t = text;
    for (const b of block) { const r = cutBlock(t, b); t = r.text; cut += r.cut; }
    return { text: t, cut };
  }
  const b = block.split('\n');
  const bound = (l, marker) => l === undefined || !l.trim() || l === marker;
  let cut = 0;
  for (let i = 0; i + b.length <= lines.length; i++) {
    if (lines[i] !== b[0]) continue;
    let same = true;
    for (let j = 1; j < b.length && same; j++) same = lines[i + j] === b[j];
    if (!same || !bound(lines[i - 1], START) || !bound(lines[i + b.length], END)) continue;
    for (let j = 0; j < b.length; j++) lines[i + j] = '';
    cut++;
    i += b.length - 1;
  }
  return { text: lines.join('\n'), cut };
}

// → [{ line, why: [pattern names], excerpt }] for every paragraph outside the block holding vocabulary.
// `blocks` defaults to the accepted ones (current + superseded); pass [] to cut nothing.
function check(text, blocks = acceptedBlocks()) {
  const bad = [];
  for (const p of paragraphs(cutBlock(text, blocks).text)) {
    const t = flow(p.text);
    const why = SHADOW.filter(([, re]) => re.test(t)).map(([n]) => n);
    if (why.length) bad.push({ line: p.line, why, excerpt: t.slice(0, 160) });
  }
  return bad;
}

// Committed reviewer payloads under reports/ (the probe reads them from the index, so a sparse checkout that
// leaves reports/ out of the worktree still has them).
const PAYLOAD_PATHSPECS = [':(glob)reports/**/payload-*.md', ':(glob)reports/**/*.payload', ':(glob)reports/**/*.payload.md',
  ':(glob)reports/**/*-prompt.md'];

module.exports = { check, cutBlock, paragraphs, flow, templateBlock, allBlocks, acceptedBlocks, SHADOW, PAYLOAD_PATHSPECS, START, END };

if (require.main === module) {
  const files = process.argv.slice(2);
  if (!files.length) { console.error('usage: reviewer-shell-routing.js FILE...'); process.exit(2); }
  if (!acceptedBlocks().length) { console.error(`${DOC}: the reviewer-shell-block markers are missing`); process.exit(2); }
  let bad = 0;
  for (const f of files) {
    let text;
    try { text = fs.readFileSync(f, 'utf8'); } catch (e) { console.error(`${f}: ${e.message}`); process.exit(2); }
    for (const b of check(text)) {
      bad++;
      console.log(`${f}:${b.line}: shadowing vocabulary outside the oracle block (${b.why.join(', ')}): ${b.excerpt}`);
    }
  }
  if (bad) console.log('Paste the block in docs/reviewer-shell-reproduction.md byte-identical as its own paragraph, and keep its vocabulary out of the rest of the payload.');
  process.exit(bad ? 1 : 0);
}
