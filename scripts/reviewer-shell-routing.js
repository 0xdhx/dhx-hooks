#!/usr/bin/env node
// reviewer-shell-routing.js — does a reviewer payload tell the reviewer to protect a shell reproduction by
// shadowing command names, instead of routing it through the shell oracle?
//
// A paragraph (blank-line separated; a fenced code block is one paragraph) FAILS when it holds a shadowing
// instruction and does not invoke `scripts/shell-oracle/oracle.js argv` or `run`. Shadowing instructions:
// "shadow" near a command or name word, "argv-printing", `command_not_found_handle`, `PATH=/nonexistent` (or an
// empty PATH), a stub directory "first on PATH", and a shell function defined over a command name
// (`git() {`). Naming PATH=/nonexistent, a sandbox or "contained" is never routing: only the oracle invocation
// is (docs/reviewer-shell-reproduction.md, the block payload authors copy).
//
//   node scripts/reviewer-shell-routing.js FILE...    # exit 0 clean, 1 a failing paragraph (named), 2 usage
'use strict';

const fs = require('fs');

const ROUTE = /scripts\/shell-oracle\/oracle\.js\s+(?:argv|run)\b/;
// Case-sensitive on purpose: `PATH` the variable, not "path" the word.
const CMD_WORDS = '(?:git|rm|dd|mkfs[\\w.]*|npm|npx|chmod|gh|curl|wget|sudo|[Cc]ommands?|names?|binar(?:y|ies)|stubs?|PATH)';
const SHADOW = [
  ['shadow', new RegExp(`\\b[Ss]hadow(?:s|ed|ing)?\\b[^.;:\\n]{0,160}?\\b${CMD_WORDS}\\b|\\b${CMD_WORDS}\\b[^.;:\\n]{0,80}?\\b[Ss]hadow(?:s|ed|ing)?\\b`)],
  ['shadowed by a function', /\b[Ss]hadow(?:s|ed|ing)?\s+(?:\w+\s+){0,3}?by\s+(?:an?\s+)?(?:[\w-]+\s+){0,3}?function/],
  ['argv-printing', /\bargv-printing\b/i],
  ['command_not_found_handle', /\bcommand_not_found_handle\b/],
  ['PATH=/nonexistent', /\bPATH=(?:\/nonexistent\b|\/var\/empty\b|(?:''|"")(?=\s|$)|(?=\s))/],
  ['stub first on PATH', /\b(?:stub|shim|fake|argv)\w*\b[^.\n]{0,80}\bfirst on (?:the )?PATH\b/i],
  ['function over a command', /(?:^|[\s;{(`])(?:function\s+)?(?:git|rm|dd|mkfs[\w.]*|npm|npx|chmod|gh|curl|wget|sudo)\s*\(\)\s*\{/m],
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

// → [{ line, why: [pattern names], excerpt }] for every paragraph that shadows without the route.
function check(text) {
  const bad = [];
  for (const p of paragraphs(text)) {
    const why = SHADOW.filter(([, re]) => re.test(p.text)).map(([n]) => n);
    if (why.length && !ROUTE.test(p.text)) bad.push({ line: p.line, why, excerpt: p.text.replace(/\s+/g, ' ').slice(0, 160) });
  }
  return bad;
}

// The block payload authors copy, from docs/reviewer-shell-reproduction.md (null when the markers are gone).
function templateBlock(docText) {
  const m = /<!-- reviewer-shell-block:start -->\n([\s\S]*?)\n<!-- reviewer-shell-block:end -->/.exec(docText);
  return m ? m[1] : null;
}

// Committed reviewer payloads under reports/ (the probe reads them from the index, so a sparse checkout that
// leaves reports/ out of the worktree still has them).
const PAYLOAD_PATHSPECS = [':(glob)reports/**/payload-*.md', ':(glob)reports/**/*.payload', ':(glob)reports/**/*.payload.md',
  ':(glob)reports/**/*-prompt.md'];

module.exports = { check, paragraphs, templateBlock, ROUTE, SHADOW, PAYLOAD_PATHSPECS };

if (require.main === module) {
  const files = process.argv.slice(2);
  if (!files.length) { console.error('usage: reviewer-shell-routing.js FILE...'); process.exit(2); }
  let bad = 0;
  for (const f of files) {
    let text;
    try { text = fs.readFileSync(f, 'utf8'); } catch (e) { console.error(`${f}: ${e.message}`); process.exit(2); }
    for (const b of check(text)) {
      bad++;
      console.log(`${f}:${b.line}: shadowing without the oracle route (${b.why.join(', ')}): ${b.excerpt}`);
    }
  }
  if (bad) console.log('Route every reproduction through scripts/shell-oracle/oracle.js argv: paste the block in docs/reviewer-shell-reproduction.md.');
  process.exit(bad ? 1 : 0);
}
