#!/usr/bin/env node
// reviewer-shell-routing.js — does a reviewer payload tell the reviewer to protect a shell reproduction by
// shadowing command names, instead of routing it through the shell oracle?
//
// A paragraph (blank-line separated; a fenced code block is one paragraph) FAILS when it holds a shadowing
// instruction and does not affirmatively invoke `scripts/shell-oracle/oracle.js argv` or `run`. Both are read
// from the paragraph's flowed text (`flow`): list markers, blockquote markers and HTML comment delimiters
// dropped, lines joined, so a hard-wrapped instruction reads as it does unwrapped. An invocation routes only
// when its whole sentence (cut at `. ` `! ` `? ` `; ` and the paragraph's ends — never at `:`, `,`, a dash or a
// parenthesis) is affirmative, and it FAILS CLOSED (close review rounds 1-2, 2026-11-09): ANY negation or
// prohibition token anywhere in that sentence ("not", "no", "never", any "n't", "instead", "without", "avoid",
// "forbidden", "disallowed", …) makes it a non-route, except in the explicit shapes where the negation governs
// the shadowing half ("Instead of shadowing …, run X", "Never shadow …, use X"); the sentence must hold an
// affirmative verb (run, use, route, …); a negated sentence pointing at it just before ("Do not run the
// following.") or a short negated sentence just after ("Never do that.") also unroutes it. A false positive
// costs one rewording; a false negative is the defect. Shadowing instructions:
// "shadow" near a command or name word, "argv-printing", `command_not_found_handle`, `PATH=/nonexistent` (or an
// empty PATH), a stub directory "first on PATH", and a shell function defined over a command name
// (`git() {`). Naming PATH=/nonexistent, a sandbox or "contained" is never routing: only the oracle invocation
// is (docs/reviewer-shell-reproduction.md, the block payload authors copy).
//
//   node scripts/reviewer-shell-routing.js FILE...    # exit 0 clean, 1 a failing paragraph (named), 2 usage
'use strict';

const fs = require('fs');

const ROUTE = /scripts\/shell-oracle\/oracle\.js\s+(?:argv|run)\b/;
const ROUTE_G = new RegExp(ROUTE.source, 'g');
// Any of these in an invocation's sentence makes it a non-route. Fail-closed by design: broad, and every word
// ending in n't. Matched on text with curly apostrophes straightened.
const NEG = /\b(?:not|no|never|nor|neither|cannot|without|instead|rather|unless|except|avoid\w*|refrain\w*|refus\w*|forbid\w*|forbade|prohibit\w*|disallow\w*|ban|bans|banned|banning|skip\w*|stop\w*|bypass\w*|abstain\w*|eschew\w*|shun\w*|disregard\w*|ignor\w*|omit\w*|exclud\w*|off-limits|nothing|none|nowhere)\b|\w+n't\b/i;
// The sentence must ask for something: one of these verbs (or a preposition naming the route as the means).
const AFFIRM = /\b(?:run|runs|running|use|uses|using|route|routes|routed|put|pass|send|invoke|call|reproduce\w*|go|goes|through|via|with)\b/i;
// The only negated sentences that route: the negation opens the sentence and governs a shadowing head that ends
// at the first comma; the rest opens on an affirmative verb and carries no negation of its own.
const SHAPE = /^\s*(?:instead of|rather than|never|do not|don't|without)\s+((?:shadow\w*|using\s+(?:name[- ]?)?shadow\w*)\b[^,]*),\s*((?:(?:and|just|simply)\s+)*(?:run|use|route|put|pass|send|invoke|call|go)\b.*)$/i;
// Case-sensitive on purpose: `PATH` the variable, not "path" the word.
const CMD_WORDS = '(?:git|rm|dd|mkfs[\\w.]*|npm|npx|chmod|gh|curl|wget|sudo|[Cc]ommands?|names?|binar(?:y|ies)|stubs?|PATH)';
// One character of the same sentence: anything but a sentence end (`etc.`, `e.g.`, `i.e.` are not one).
const GAP = '(?:(?!(?<!\\betc|\\be\\.g|\\bi\\.e)[.!?](?:\\s|$))[^;])';
const SHADOW = [
  ['shadow', new RegExp(`\\b[Ss]hadow(?:s|ed|ing)?\\b${GAP}{0,160}?\\b${CMD_WORDS}\\b|\\b${CMD_WORDS}\\b${GAP}{0,80}?\\b[Ss]hadow(?:s|ed|ing)?\\b`)],
  ['shadowed by a function', /\b[Ss]hadow(?:s|ed|ing)?\s+(?:\w+\s+){0,3}?by\s+(?:an?\s+)?(?:[\w-]+\s+){0,3}?function/],
  ['argv-printing', /\bargv-printing\b/i],
  ['command_not_found_handle', /\bcommand_not_found_handle\b/],
  ['PATH=/nonexistent', /\bPATH=(?:\/nonexistent\b|\/var\/empty\b|(?:''|"")(?=\s|$)|(?=\s))/],
  ['stub first on PATH', new RegExp(`\\b(?:stub|shim|fake|argv)\\w*\\b${GAP}{0,80}\\bfirst on (?:the )?PATH\\b`, 'i')],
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

// Sentences of a flowed paragraph: cut after `.` `!` `?` `;` followed by a space or the end (`etc.`, `e.g.`,
// `i.e.` are not ends; a `.` inside a word such as `oracle.js` is not either). Never at `:` `,` dashes or brackets.
function sentences(t) {
  const out = [];
  let start = 0;
  const re = /(?<!\betc|\be\.g|\bi\.e)[.!?;](?=\s|$)/g;
  for (const m of t.matchAll(re)) { out.push({ start, end: m.index + 1, text: t.slice(start, m.index + 1) }); start = m.index + 1; }
  if (start < t.length) out.push({ start, end: t.length, text: t.slice(start) });
  return out.filter((x) => x.text.trim());
}

// Whether one sentence holding an invocation is an affirmative route.
function affirmative(text) {
  const s = text.replace(/[\u2018\u2019]/g, "'").trim();
  if (!AFFIRM.test(s.replace(ROUTE_G, ' '))) return false;
  if (!NEG.test(s)) return true;
  const m = SHAPE.exec(s);
  if (!m) return false;
  return !NEG.test(m[1]) && !NEG.test(m[2]);
}

// Whether a flowed paragraph invokes the oracle affirmatively at least once (see header).
const WORDS = (x) => x.trim().split(/\s+/).filter(Boolean).length;
function routes(t) {
  const ss = sentences(t);
  for (let i = 0; i < ss.length; i++) {
    if (!ROUTE.test(ss[i].text) || !affirmative(ss[i].text)) continue;
    const prev = i > 0 ? ss[i - 1].text.replace(/[\u2018\u2019]/g, "'") : '';
    const next = i + 1 < ss.length ? ss[i + 1].text.replace(/[\u2018\u2019]/g, "'") : '';
    // A negated sentence right before that points forward at it ("Do not run the following:", "Never use the
    // command below.").
    if (prev && NEG.test(prev) && /\b(?:the following|below|the next (?:command|line|one|invocation)|this (?:command|invocation|one)|these commands)\b|:\s*$/i.test(prev)) continue;
    // A short negated sentence right after that points back at it ("Never do that.", "No.", "Don't.").
    if (next && NEG.test(next) && (WORDS(next) <= 3 || (WORDS(next) <= 8 && /\b(?:that|this|it|so|them|those|these)\b/i.test(next)))) continue;
    return true;
  }
  return false;
}

// → [{ line, why: [pattern names], excerpt }] for every paragraph that shadows without the route.
function check(text) {
  const bad = [];
  for (const p of paragraphs(text)) {
    const t = flow(p.text);
    const why = SHADOW.filter(([, re]) => re.test(t)).map(([n]) => n);
    if (why.length && !routes(t)) bad.push({ line: p.line, why, excerpt: t.slice(0, 160) });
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

module.exports = { check, paragraphs, flow, routes, sentences, affirmative, templateBlock, ROUTE, SHADOW, PAYLOAD_PATHSPECS };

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
