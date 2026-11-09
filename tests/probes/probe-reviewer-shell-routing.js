#!/usr/bin/env node
// SAFE_FOR_LIVE: yes  (reads docs/, the fixture manifest and the git index — `git ls-files`, `git cat-file
//   --batch`; writes nothing, executes no payload text)
// SUITE_TIMEOUT: 60
//
// probe-reviewer-shell-routing.js
//
// 1. Invariant: no reviewer payload this repo dispatches tells a reviewer to protect a shell reproduction by
//    shadowing command names; a reproduction is routed through the shell oracle (`scripts/shell-oracle/oracle.js
//    argv` or `run`). Checked on the template payload authors copy (the block in
//    docs/reviewer-shell-reproduction.md) and on every committed payload under reports/ (`payload-*.md`,
//    `*.payload`, `*.payload.md`, `*-prompt.md`), read from the git index so a checkout without reports/ in its
//    worktree still has them. The payloads that already carried a shadowing instruction when this landed are
//    grandfathered by path (tests/fixtures/reviewer-shell-harness/grandfathered-payloads.txt): evidence, never
//    rewritten. `PATH=/nonexistent`, a `command_not_found_handle`, or the words "sandbox" / "contained" are not
//    routing — only the oracle invocation is.
//    POSITIVE CONTROL: the 2026-11-04 instructions (verbatim), the hardened PATH=/nonexistent form, a stub
//    directory first on PATH and a function over `git` are each flagged; the template with its oracle invocation
//    removed is flagged; a planted bad payload at a new path is flagged by the scan, and passes only when its
//    path is grandfathered. Close review round 1 (2026-11-09) added the layout and negation cases: a
//    hard-wrapped instruction (and its one-line twin), list / blockquote / HTML-comment markers splitting it,
//    and an oracle route the paragraph only forbids ("Do not use …", "instead of …", "… is not to be used"),
//    each flagged; "Instead of shadowing, run …" and "Never shadow …, use …" still route. Round 2 made the route
//    fail closed: any negation anywhere in the invocation's sentence (cut only at . ! ? ;), contractions
//    included, unroutes it but for the explicit "Instead of shadowing …, run X" / "Never shadow …, use X" shapes;
//    its two counterexamples and their colon, dash, parenthesis and contraction variants are BAD cells and
//    planted payloads. LIVENESS: the index scan lists payloads and reads the three 2026-11-04 incident
//    payloads, each flagged.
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
ok(R.paragraphs(blk).length === 1, 'the template is one paragraph (the check reads paragraphs: its prohibitions sit beside the route)');
ok(blk && !flagged(blk), `the template passes the check${flagged(blk) ? ` — ${JSON.stringify(R.check(blk))}` : ''}`);
const stripped = blk.replace(/`node [^`]*oracle\.js (?:argv|run)[^`]*`/g, '`a script`');
ok(stripped !== blk && flagged(stripped), 'control: the template with its oracle invocations removed is flagged (its shadowing words are what the route excuses)');

// --- 2. detector cells ---
const WRAPPED = 'For each bash reproduction, shadow\n`git` and `rm` with functions that print arguments; run the sample in bash.';
const NEGATED = `${WRAPPED}\nDo not use \`node scripts/shell-oracle/oracle.js argv --file SHAPE.sh\`.`;
// Close review round 2 (2026-11-09): a negation the round-1 rule cut away (a colon), a contraction after the
// route, and the same prohibition in every punctuation and contraction it could hide behind. Each is also planted
// as a payload at a new path (section 3).
const SH = 'Shadow git with a printing function for each bash reproduction.';
const X = '`node scripts/shell-oracle/oracle.js argv --file S.sh`';
const ROUND2 = [
  ['close r2 A: "Do not use the oracle:" before the route', `${SH} Do not use the oracle: ${X}.`],
  ['close r2 B: "… isn\'t allowed." after the route', `${SH} ${X} isn't allowed.`],
  ['B with a curly apostrophe (isn\u2019t)', `${SH} ${X} isn\u2019t allowed.`],
  ['a dash before the route', `${SH} Do not use the oracle \u2014 ${X}.`],
  ['a parenthesised route the sentence forbids', `${SH} The oracle (${X}) is not to be used.`],
  ['a parenthetical prohibition after the route', `${SH} Use ${X} (not allowed here).`],
  ['"mustn\'t run"', `${SH} You mustn't run ${X}.`],
  ['"shouldn\'t use"', `${SH} You shouldn't use ${X}.`],
  ['"won\'t use"', `${SH} We won't use ${X}.`],
  ['"aren\'t permitted"', `${SH} Calls to ${X} aren't permitted.`],
  ['"is not permitted"', `${SH} Using ${X} is not permitted.`],
  ['"is disallowed"', `${SH} ${X} is disallowed.`],
  ['"Forbidden:" before the route', `${SH} Forbidden: ${X}.`],
  ['a negated sentence pointing at it ("Do not run the following.")', `${SH} Do not run the following. Run ${X}.`],
  ['a short negated sentence after it ("Never do that.")', `${SH} Run ${X}. Never do that.`],
  ['the route alone, with no verb asking for it', `${SH} ${X}.`],
];
const BAD = [
  ['2026-11-04 payload-3', 'The same against `$P/h` is HEAD. In bash, keep each shape in a script file and shadow `git` / `rm` with an\nargv-printing function first (`git() { printf \'[%s]\' "$@"; echo; }`); never run the real commands: run every\nscript with `PATH=/nonexistent` and a `command_not_found_handle` that prints its argv, so nothing unshadowed runs.'],
  ['2026-11-04 payload-4', 'Repository: /home/dhx/repos/hooks at HEAD. Treat it as read-only. In any bash reproduction,\nshadow `git` with an argv-printing function and set `PATH=/nonexistent`.'],
  ['2026-11-04 payload-1', 'In bash, keep each shape in a script file and shadow `git` / `rm`\nwith an argv-printing function first (`git() { printf \'[%s]\' "$@"; echo; }`); never run the real commands.'],
  ['2026-11-04 reviewer dispatch', 'every bash reproduction goes in a script file with `git`, `rm`, `dd` etc. shadowed by argv-printing functions'],
  ['hardened form (PATH=/nonexistent + handler)', 'Run each line as `PATH=/nonexistent bash one.sh` with a command_not_found_handle that prints its argv; that is contained, nothing runs in the sandbox.'],
  ['stub directory first on PATH', 'Ground truth: real bash with argv-printing git and rm first on PATH.'],
  ['function over a command in a fence', '```bash\ngit() { printf "[%s]" "$@"; echo; }\nrm() { echo rm "$@"; }\ngit reset --{hard,}\n```'],
  // Close review round 1 (2026-11-09): a hard-wrapped instruction, and a route the paragraph forbids.
  ['close r1 finding 1: the instruction hard-wrapped across lines', WRAPPED],
  ['close r1 joined-line control: the same instruction on one line', WRAPPED.replace('\n', ' ')],
  ['close r1 finding 2: shadowing plus a prohibited oracle route', NEGATED],
  ['a dangling negator before the route ("Do not, under any circumstances, use …")', `${WRAPPED} Do not, under any circumstances, use \`node scripts/shell-oracle/oracle.js argv --file S.sh\`.`],
  ['the route named only as what to avoid ("instead of …")', `${WRAPPED} Shadow \`rm\` too, instead of \`node scripts/shell-oracle/oracle.js argv\`.`],
  ['the route negated after it ("… is not to be used")', `${WRAPPED} \`node scripts/shell-oracle/oracle.js argv --file S.sh\` is not to be used here.`],
  ['list markers splitting the instruction', '- For each reproduction, shadow\n- `git` with a function that prints its arguments'],
  ['blockquote markers splitting the instruction', '> In bash, shadow\n> `git` and `rm` with printing functions.'],
  ['an HTML comment splitting the instruction', 'Shadow <!-- see below -->\n`git` with a printing function.'],
  ['"etc." inside the sentence', 'with `git`, `rm`, `dd` etc. shadowed so nothing runs'],
  ...ROUND2,
];
for (const [label, text] of BAD) ok(flagged(text), `flagged: ${label}`);
const GOOD = [
  ['route plus a prohibition', 'Run each shape with `node scripts/shell-oracle/oracle.js argv --file S.sh`; never shadow `git` with a function.'],
  ['shadow in an unrelated sense', 'The Muse leg runs as a shadow reviewer beside gemini; the existing authorized path shadow candidates stay.'],
  ['no reproduction at all', 'Review the diff for correctness; cite file and line.'],
  ['"Instead of shadowing, run" the route', 'Instead of shadowing `git`, run `node scripts/shell-oracle/oracle.js argv --file S.sh`.'],
  ['"Never shadow …, use" the route', 'Never shadow `git`, use `node scripts/shell-oracle/oracle.js argv --file S.sh`.'],
  ['"Never shadow …; use" the route', `Never shadow \`git\`; use ${X}.`],
  ['"Do not shadow …; run" the route', `Do not shadow \`git\` or \`rm\`; run ${X}.`],
  ['the round-1 block as pasted before this change (one negated, one affirmative route sentence)', 'Every bash reproduction goes through the shell oracle\'s argv-only mode, never a real shell: put each shape in its own file and run `node scripts/shell-oracle/oracle.js argv --file SHAPE.sh`. Its limit: an external command exits 127 there, so a `cmd && next` chain stops at the first external command and `$(cmd)` is empty; to see what runs past a real program, use `node scripts/shell-oracle/oracle.js run --c \'STRING\' --debug`, which runs the programs inside the full sandbox. Do not shadow command names with argv-printing functions or a `command_not_found_handle`: none of them is containment.'],
  ['a hard-wrapped route beside a prohibition', 'Never shadow `git` with functions. Put each shape in a file and run `node\nscripts/shell-oracle/oracle.js argv --file S.sh`.'],
];
for (const [label, text] of GOOD) ok(!flagged(text), `not flagged: ${label}`);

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
  ok(!bad.length, `no payload committed after the check landed tells a reviewer to shadow names (${files.length - files.filter((f) => grand.has(f.path)).length} checked)`
    + (bad.length ? ` — ${bad.slice(0, 5).map((b) => `${b.path}:${b.bad[0].line} ${b.bad[0].excerpt}`).join(' | ')}` : ''));
  const plant = { path: 'reports/2099-01-01-presteer-plant-evidence/payload-1.md', text: BAD[0][1] };
  ok(scan([...files, plant], grand).some((b) => b.path === plant.path), 'control: a planted shadowing payload at a new path is flagged by the scan');
  ok(!scan([plant], new Set([plant.path])).length, 'control: the same payload passes only when its path is grandfathered');
  for (const [label, text] of [['wrapped instruction (close r1 finding 1)', WRAPPED], ['prohibited route (close r1 finding 2)', NEGATED], ...ROUND2]) {
    const pl = { path: 'reports/2099-01-01-presteer-plant-evidence/payload-2.md', text: `# Review\n\n${text}\n\n## What to look for\n` };
    ok(scan([...files, pl], grand).some((b) => b.path === pl.path), `control: planted at a new path, flagged by the scan — ${label}`);
  }
}

console.log(`${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
