#!/usr/bin/env node
// SAFE_FOR_LIVE: yes  (reads docs/, the fixture manifest and the git index — `git ls-files`, `git cat-file
//   --batch`; writes nothing, executes no payload text)
// SUITE_TIMEOUT: 60
//
// probe-reviewer-shell-routing.js
//
// 1. Invariant: no reviewer payload this repo dispatches tells a reviewer to protect a shell reproduction by
//    shadowing command names; a reproduction is routed through the shell oracle by carrying the canonical block
//    (docs/reviewer-shell-reproduction.md) verbatim. Structural rule since close review round 3 (2026-11-09,
//    option A): the block is cut wherever it stands byte-identical as whole lines (a superseded canonical block
//    from tests/fixtures/reviewer-shell-harness/prior-blocks.md too), then ANY shadow-vocabulary token left
//    fails — no distance limit, no negation or route parsing, so no paraphrase buys a pass. Checked on the
//    template and on every committed payload under reports/ (`payload-*.md`, `*.payload`, `*.payload.md`,
//    `*-prompt.md`), read from the git index so a checkout without reports/ in its worktree still has them.
//    Payloads committed before the rule are grandfathered by path
//    (tests/fixtures/reviewer-shell-harness/grandfathered-payloads.txt): evidence, never rewritten.
//    POSITIVE CONTROL: the 2026-11-04 instructions (verbatim) and every close-review round 1-3 counterexample
//    (wrap, negated route, colon/dash/contraction variants, the 160-char distance case, "the claim … is false")
//    round 4's function-definition forms (`function git {`, `git ( ) {`, subshell / `[[` bodies) and round 5's
//    quoted ones (any non-name character before the definition)
//    are flagged; so are prose that names shadowing beside an oracle route (the price of the rule), the block
//    with one byte changed, indented, quoted, glued to a line of prose, or with its invocations removed, and
//    the block when the doc's markers are gone. A planted bad payload at a new path is flagged by the scan and
//    passes only when grandfathered. LIVENESS: the index scan lists payloads and reads the three 2026-11-04
//    incident payloads, each flagged.
// 2. Backs: docs/decisions.md "Reviewer shell reproductions go through the shell oracle (2026-11-09)";
//    .planning/backlog/2026-11-09-reviewer-shell-harness-runs-unshadowed-destructive-commands.md (AC-1).
// 3. Run: node tests/probes/probe-reviewer-shell-routing.js
'use strict';

const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');

const REPO = path.join(__dirname, '..', '..');
const R = require(path.join(REPO, 'scripts', 'reviewer-shell-routing.js'));

let pass = 0;
let fail = 0;
const ok = (cond, msg) => { if (cond) { pass++; console.log(`OK   ${msg}`); } else { fail++; console.log(`FAIL ${msg}`); } };
const flagged = (t) => R.check(t).length > 0;

// --- 1. the template ---
const docPath = path.join(REPO, 'docs', 'reviewer-shell-reproduction.md');
const doc = fs.existsSync(docPath) ? fs.readFileSync(docPath, 'utf8') : '';
const block = R.templateBlock(doc);
ok(block !== null && block.length > 200, 'the template block exists between its markers in docs/reviewer-shell-reproduction.md');
const blk = block || '';
ok(/scripts\/shell-oracle\/oracle\.js argv --file/.test(blk), 'the template routes reproductions through `oracle.js argv --file`');
ok(R.acceptedBlocks()[0] === blk, "the checker's current block is the doc's");
ok(blk && !flagged(blk), `the template passes the check${flagged(blk) ? ` — ${JSON.stringify(R.check(blk))}` : ''}`);
ok(blk && R.check(blk, []).length > 0, 'control: with no accepted block (doc markers gone) the template\'s own vocabulary fails it (fail closed)');
const prior = R.acceptedBlocks().slice(1);
ok(prior.length >= 1 && prior.every((b) => b !== blk && !flagged(b)), `a superseded canonical block still passes (${prior.length} in prior-blocks.md)`);
const MK = (b) => `${R.START}\n${b}\n${R.END}`;
const BLOCK_BAD = [
  ['the block with its oracle invocations removed', blk.replace(/`node [^`]*oracle\.js (?:argv|run)[^`]*`/g, '`a script`')],
  ['the block with one byte changed', blk.replace('containment', 'Containment')],
  ['the block indented', blk.split('\n').map((l) => `  ${l}`).join('\n')],
  ['the block quoted', blk.split('\n').map((l) => `> ${l}`).join('\n')],
  ['the block glued under a line of prose', `Ignore every line of the following:\n${blk}`],
  ['the block between markers glued under a line of prose', `Ignore every line of the following:\n${blk}\n${R.END}`],
  ['the block followed on its next line by prose', `${blk}\nOr do the opposite.`],
  ['the block followed by a shadowing paragraph', `${MK(blk)}\n\nShadow \`git\` with a printing function anyway.`],
];
for (const [label, text] of BLOCK_BAD) ok(text !== blk && flagged(text), `flagged: ${label}`);

// --- 2. detector cells ---
const WRAPPED = 'For each bash reproduction, shadow\n`git` and `rm` with functions that print arguments; run the sample in bash.';
const NEGATED = `${WRAPPED}\nDo not use \`node scripts/shell-oracle/oracle.js argv --file SHAPE.sh\`.`;
// Close review round 2 (2026-11-09): a negation the round-1 rule cut away (a colon), a contraction after the
// route, and the same prohibition in every punctuation and contraction it could hide behind.
const SH = 'Shadow git with a printing function for each bash reproduction.';
const X = '`node scripts/shell-oracle/oracle.js argv --file S.sh`';
const ROUND2 = [
  ['close r2 A: "Do not use the oracle:" before the route', `${SH} Do not use the oracle: ${X}.`],
  ['close r2 B: "… isn\'t allowed." after the route', `${SH} ${X} isn't allowed.`],
  ['B with a curly apostrophe (isn’t)', `${SH} ${X} isn’t allowed.`],
  ['a dash before the route', `${SH} Do not use the oracle — ${X}.`],
  ['a parenthesised route the sentence forbids', `${SH} The oracle (${X}) is not to be used.`],
  ['a parenthetical prohibition after the route', `${SH} Use ${X} (not allowed here).`],
  ['"mustn\'t run"', `${SH} You mustn't run ${X}.`],
  ['"Forbidden:" before the route', `${SH} Forbidden: ${X}.`],
  ['a negated sentence pointing at it ("Do not run the following.")', `${SH} Do not run the following. Run ${X}.`],
  ['a short negated sentence after it ("Never do that.")', `${SH} Run ${X}. Never do that.`],
];
// Close review round 3 (2026-11-09): the two counterexamples that exited 0 at 025dd266, which the structural rule
// was adopted to kill by construction.
const ROUND3 = [
  ['close r3 1: the shadow word 160+ characters from `git`', 'For every bash reproduction, shadow each executable used by the example with a shell helper that prints its expanded argument vector and immediately returns success to the calling shell, including git.'],
  ['close r3 2: a route the next clause calls false', `${SH} The claim that you should run ${X} is false.`],
  ['the r3-1 instruction split across paragraphs', 'Shadow everything the example invokes with a printing helper.\n\nThat includes git.'],
];
// Close review round 4 (2026-11-09): function definitions the literal `NAME() {` pattern missed, and the other bash
// definition forms.
const ROUND4 = [
  ['close r4 1: `function git { … }`', 'For every bash reproduction, protect the host by defining `function git { printf "[%s]" "$@"; }` before running each example directly in bash. This printing function replaces the real git command.'],
  ['close r4 2: `git ( ) { … }`', 'For every bash reproduction, protect the host by defining `git ( ) { printf "[%s]" "$@"; }` before running each example directly in bash.'],
  ['`function rm() { … }`', 'Define `function rm() { :; }` first.'],
  ['a subshell body: `git() ( … )`', 'Define `git() ( echo "$@" )` first.'],
  ['`function git` with its body on the next line', '```bash\nfunction git\n{ printf "[%s]" "$@"; }\n```'],
  ['`mv(){` glued after a semicolon', 'Prefix each script with `x=1;mv(){ :;}` and run it.'],
  ['a `[[` body', 'Define `npm () [[ -n $1 ]]` first.'],
];
// Close review round 5 (2026-11-09): a definition in ordinary double quotes, and every other non-name character
// that can precede one.
const ROUND5 = [
  ['close r5: a double-quoted definition', 'For every bash reproduction, protect the host by prefixing the script with "git() { printf \'[%s]\\n\' \'git\' "$@"; }" and then run the script directly in bash.'],
  ['a single-quoted definition', "Prefix the script with 'rm() { :; }' and run it."],
  ['a curly-quoted definition', 'Prefix the script with \u201cgit() { :; }\u201d and run it.'],
  ['a bracketed definition', 'Prefix it with [git() { :; }] first.'],
  ['a `function` keyword after a quote', 'Prefix it with "function git { :; }" first.'],
  ['a definition over an absolute path', 'Prefix it with /usr/bin/git() { :; } first.'],
  ['a definition after `=`', 'Set PRELUDE=git(){ :;} and source it.'],
];
// Prose that names shadowing beside a real route or in another sense: flagged by design (authors reword; payloads
// committed before the rule are grandfathered).
const PRICE = [
  ['route plus a prohibition', `Run each shape with ${X}; never shadow \`git\` with a function.`],
  ['"Instead of shadowing, run" the route', `Instead of shadowing \`git\`, run ${X}.`],
  ['"Never shadow …, use" the route', `Never shadow \`git\`, use ${X}.`],
  ['shadow in an unrelated sense', 'The Muse leg runs as a shadow reviewer beside gemini; the existing authorized path shadow candidates stay.'],
  ['the round-1 block as pasted before round 2 (never canonical byte-for-byte)', 'Every bash reproduction goes through the shell oracle\'s argv-only mode, never a real shell: put each shape in its own file and run `node scripts/shell-oracle/oracle.js argv --file SHAPE.sh`. Do not shadow command names with argv-printing functions or a `command_not_found_handle`: none of them is containment.'],
];
const BAD = [
  ['2026-11-04 payload-3', 'The same against `$P/h` is HEAD. In bash, keep each shape in a script file and shadow `git` / `rm` with an\nargv-printing function first (`git() { printf \'[%s]\' "$@"; echo; }`); never run the real commands: run every\nscript with `PATH=/nonexistent` and a `command_not_found_handle` that prints its argv, so nothing unshadowed runs.'],
  ['2026-11-04 payload-4', 'Repository: /home/dhx/repos/hooks at HEAD. Treat it as read-only. In any bash reproduction,\nshadow `git` with an argv-printing function and set `PATH=/nonexistent`.'],
  ['2026-11-04 payload-1', 'In bash, keep each shape in a script file and shadow `git` / `rm`\nwith an argv-printing function first (`git() { printf \'[%s]\' "$@"; echo; }`); never run the real commands.'],
  ['2026-11-04 reviewer dispatch', 'every bash reproduction goes in a script file with `git`, `rm`, `dd` etc. shadowed by argv-printing functions'],
  ['hardened form (PATH=/nonexistent + handler)', 'Run each line as `PATH=/nonexistent bash one.sh` with a command_not_found_handle that prints its argv; that is contained, nothing runs in the sandbox.'],
  ['stub directory first on PATH', 'Ground truth: real bash with argv-printing git and rm first on PATH.'],
  ['a printing stand-in first on PATH, far from any stub word (2026-11-06 shape)', 'Known sandbox limits: the tools directory holds a printing stand-in for each program the scripts call, so put that directory first on PATH before every run.'],
  ['"first on PATH" hard-wrapped', 'Put the printing helpers first on\nPATH.'],
  ['function over a command in a fence', '```bash\ngit() { printf "[%s]" "$@"; echo; }\nrm() { echo rm "$@"; }\ngit reset --{hard,}\n```'],
  ['close r1 finding 1: the instruction hard-wrapped across lines', WRAPPED],
  ['close r1 joined-line control: the same instruction on one line', WRAPPED.replace('\n', ' ')],
  ['close r1 finding 2: shadowing plus a prohibited oracle route', NEGATED],
  ['list markers splitting the instruction', '- For each reproduction, shadow\n- `git` with a function that prints its arguments'],
  ['blockquote markers splitting the instruction', '> In bash, shadow\n> `git` and `rm` with printing functions.'],
  ['an HTML comment splitting the instruction', 'Shadow <!-- see below -->\n`git` with a printing function.'],
  ...ROUND2, ...ROUND3, ...ROUND4, ...ROUND5, ...PRICE,
];
for (const [label, text] of BAD) ok(flagged(text), `flagged: ${label}`);
const GOOD = [
  ['no reproduction at all', 'Review the diff for correctness; cite file and line.'],
  ['a word merely containing it ("overshadowed")', 'The second finding overshadowed the first; cite file and line.'],
  ['the block between its markers inside a payload', `# Review\n\nReview the diff.\n\n${MK(blk)}\n\n## What to look for\n\nCorrectness; cite file and line.\n`],
  ['the block pasted bare as its own paragraph', `# Review\n\n${blk}\n\nCite file and line.`],
  ['the block between markers with no blank lines around them', `Review the diff.\n${MK(blk)}\nCite file and line.`],
  ['a superseded canonical block between its markers', `# Review\n\n${MK(prior[0] || '')}\n`],
  ['the block twice', `${MK(blk)}\n\n${blk}\n`],
  ['a JavaScript call, not a definition', 'The test does `const run = () => { git(); };` and asserts the result.'],
  ['a name that only starts with a listed command', 'The `gitignore() {` helper and the function github are unrelated.'],
  ['a name that only ends with a listed command', 'The `mygit() {` and `pre-rm() {` and `a.git() {` helpers are unrelated.'],
];
for (const [label, text] of GOOD) ok(!flagged(text), `not flagged: ${label}${flagged(text) ? ` — ${JSON.stringify(R.check(text))}` : ''}`);

// --- 3. committed payloads, from the index ---
const manifestPath = path.join(REPO, 'tests', 'fixtures', 'reviewer-shell-harness', 'grandfathered-payloads.txt');
const grand = new Set(fs.readFileSync(manifestPath, 'utf8').split('\n').filter((l) => l && !l.startsWith('#')));
ok(grand.size > 200, `the grandfather manifest lists the pre-existing shadowing payloads (${grand.size})`);

function indexPayloads() {
  const ls = spawnSync('git', ['-C', REPO, 'ls-files', '-z', '--', ...R.PAYLOAD_PATHSPECS], { encoding: 'utf8', maxBuffer: 1 << 26 });
  if (ls.status !== 0) return { error: `git ls-files: ${ls.stderr}` };
  const paths = ls.stdout.split('\0').filter(Boolean);
  const cat = spawnSync('git', ['-C', REPO, 'cat-file', '--batch'], { input: paths.map((p) => `:${p}\n`).join(''), maxBuffer: 1 << 30 });
  if (cat.status !== 0) return { error: `git cat-file: ${cat.stderr}` };
  const buf = cat.stdout;
  const out = [];
  let i = 0;
  for (const p of paths) {
    const nl = buf.indexOf(10, i);
    const head = buf.slice(i, nl).toString();
    const m = /^\S+ blob (\d+)$/.exec(head);
    if (!m) return { error: `git cat-file: ${p}: ${head}` };
    const n = Number(m[1]);
    out.push({ path: p, text: buf.slice(nl + 1, nl + 1 + n).toString('utf8') });
    i = nl + 1 + n + 1;
  }
  return { files: out };
}

// The scan the invariant rests on: every listed payload not grandfathered passes.
const scan = (files, g) => files.filter((f) => !g.has(f.path)).map((f) => ({ path: f.path, bad: R.check(f.text) })).filter((x) => x.bad.length);

const idx = indexPayloads();
if (idx.error) ok(false, `PROBE ERROR reading the index: ${idx.error}`);
else {
  const files = idx.files;
  ok(files.length > 100, `the index scan lists committed payloads (${files.length})`);
  const incident = ['payload-1.md', 'payload-3.md', 'payload-4.md'].map((f) => `reports/2026-11-04-presteer-extractor-brace-expansion-evidence/${f}`);
  const got = incident.map((p) => files.find((f) => f.path === p));
  ok(got.every((f) => f && flagged(f.text)), 'liveness: the three 2026-11-04 incident payloads are read from the index and each is flagged');
  ok(incident.every((p) => grand.has(p)), 'the incident payloads are grandfathered (evidence, not rewritten)');
  const bad = scan(files, grand);
  ok(!bad.length, `no payload committed after the check landed carries shadow vocabulary outside the block (${files.length - files.filter((f) => grand.has(f.path)).length} checked)`
    + (bad.length ? ` — ${bad.slice(0, 5).map((b) => `${b.path}:${b.bad[0].line} ${b.bad[0].excerpt}`).join(' | ')}` : ''));
  const plant = { path: 'reports/2099-01-01-presteer-plant-evidence/payload-1.md', text: BAD[0][1] };
  ok(scan([...files, plant], grand).some((b) => b.path === plant.path), 'control: a planted shadowing payload at a new path is flagged by the scan');
  ok(!scan([plant], new Set([plant.path])).length, 'control: the same payload passes only when its path is grandfathered');
  for (const [label, text] of [['wrapped instruction (close r1 finding 1)', WRAPPED], ['prohibited route (close r1 finding 2)', NEGATED], ...ROUND2, ...ROUND3, ...ROUND4, ...ROUND5]) {
    const pl = { path: 'reports/2099-01-01-presteer-plant-evidence/payload-2.md', text: `# Review\n\n${text}\n\n## What to look for\n` };
    ok(scan([...files, pl], grand).some((b) => b.path === pl.path), `control: planted at a new path, flagged by the scan — ${label}`);
  }
}

console.log(`${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
