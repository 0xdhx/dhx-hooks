#!/usr/bin/env bash
# scripts/hooks/pre-commit.d/15-reviewer-payload-routing.sh — refuse a candidate that stages a reviewer
# payload carrying shell-shadowing vocabulary outside the canonical oracle block.
#
# WHY THIS EXISTS. tests/probes/probe-reviewer-shell-routing.js fails the tier when a committed,
# non-grandfathered payload under reports/ fails scripts/reviewer-shell-routing.js (the structural rule,
# 2026-11-09: any shadow-vocabulary token outside a verbatim block fails). But a commit that changes only
# reports/ carries its nearest tier-green ancestor's verdict and never runs that probe, so such a payload
# reached `main` silently and turned the tier red on the NEXT unrelated commit — someone else's — stalling
# validated delivery until a fix commit. Payloads land ~30/day (765 in the 30 days to 2026-11-09) and ~4%
# of pre-rule payloads used the vocabulary in another sense ("shadow mode", "shadow cohort"), so that was
# about one misattributed red a day. This leaf moves the refusal to the commit that stages the payload.
#
# WHAT IT JUDGES. Every path the candidate adds or modifies (renames read as adds) that matches the
# checker's PAYLOAD_PATHSPECS (`reports/**/payload-*.md`, `*.payload`, `*.payload.md`, `*-prompt.md`)
# and is not listed in tests/fixtures/reviewer-shell-harness/grandfathered-payloads.txt. Deletions pass.
# The checker CODE comes from the gate snapshot (HEAD's scripts/, like every leaf); its INPUTS — each
# payload, the canonical block in docs/reviewer-shell-reproduction.md, the superseded blocks in
# tests/fixtures/reviewer-shell-harness/prior-blocks.md and the grandfather list — are read from the
# CANDIDATE INDEX (`git cat-file --batch` on `:<path>`, which honours GIT_INDEX_FILE), so a commit that
# stages a payload together with its grandfather line, or a reworded block with its prior-blocks entry,
# is judged as it will land. Same rule as the probe, so the probe and this leaf cannot disagree on bytes.
#
# THE WAY OUT. Reword the payload (paste the block byte-identical as its own lines; keep the vocabulary
# out of the rest), or — for a payload that must stay byte-identical as evidence — add its path to the
# grandfather list IN THE SAME COMMIT, under a comment saying why. There is deliberately no environment
# override: the list is committed and reviewable, a switch would be what a hurried caller reaches for.
#
# FAILS OPEN (notice, exit 0) when node is absent or the snapshot has no checker (a base before it
# landed): never brick the repo. FAILS CLOSED (exit 1) when the candidate cannot be read.
# Commits that run no pre-commit (sequencer picks, rebases) are outside it; the probe still catches those.
#
# Probe: tests/probes/probe-reviewer-payload-gate.sh
# Ruling: docs/decisions.md "Reviewer shell reproductions go through the shell oracle (2026-11-09)"

set -uo pipefail

git rev-parse --verify -q HEAD >/dev/null 2>&1 || exit 0       # root commit: nothing to compare against
[ -z "$(git ls-files --unmerged 2>/dev/null)" ] || exit 0       # leave a merge in progress alone

SELF="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
CHECKER="$(dirname "$SELF")/../../reviewer-shell-routing.js"
[ -f "$CHECKER" ] || exit 0
command -v node >/dev/null 2>&1 || {
  echo "pre-commit: node not found — skipping the reviewer-payload routing check." >&2
  exit 0
}

node - "$CHECKER" <<'JS'
'use strict';
const { spawnSync } = require('child_process');
const R = require(process.argv[2]);
const MANIFEST = 'tests/fixtures/reviewer-shell-harness/grandfathered-payloads.txt';
const DOC = 'docs/reviewer-shell-reproduction.md';
const PRIOR = 'tests/fixtures/reviewer-shell-harness/prior-blocks.md';
const refuse = (msg) => { process.stderr.write(`pre-commit: reviewer-payload routing check: ${msg} — refusing\n`); process.exit(1); };

const diff = spawnSync('git', ['diff', '--cached', '--no-renames', '--no-relative', '--name-only', '-z', '--diff-filter=AM', 'HEAD', '--',
  ...R.PAYLOAD_PATHSPECS], { encoding: 'utf8', maxBuffer: 1 << 26 });
if (diff.status !== 0) refuse(`could not read the candidate (git diff: ${(diff.stderr || '').trim()})`);
const staged = diff.stdout.split('\0').filter(Boolean);
if (!staged.length) process.exit(0);

// Blobs from the candidate index; a path absent there reads as null.
function blobs(paths) {
  const cat = spawnSync('git', ['cat-file', '--batch'], { input: paths.map((p) => `:${p}\n`).join(''), maxBuffer: 1 << 30 });
  if (cat.status !== 0) refuse(`could not read the candidate (git cat-file: ${String(cat.stderr).trim()})`);
  const buf = cat.stdout;
  const out = new Map();
  let i = 0;
  for (const p of paths) {
    const nl = buf.indexOf(10, i);
    const head = buf.slice(i, nl).toString();
    if (/ missing$/.test(head)) { out.set(p, null); i = nl + 1; continue; }
    const m = /^\S+ blob (\d+)$/.exec(head);
    if (!m) refuse(`could not read ${p} from the candidate (${head})`);
    const n = Number(m[1]);
    out.set(p, buf.slice(nl + 1, nl + 1 + n).toString('utf8'));
    i = nl + 1 + n + 1;
  }
  return out;
}

const got = blobs([MANIFEST, DOC, PRIOR, ...staged]);
const grand = new Set((got.get(MANIFEST) || '').split('\n').filter((l) => l && !l.startsWith('#')));
const cur = got.get(DOC) ? R.templateBlock(got.get(DOC)) : null;
// No current block in the candidate: nothing is cut, so a pasted block fails on its own words (fail closed).
const blocks = cur ? [cur, ...R.allBlocks(got.get(PRIOR) || '')] : [];

const bad = [];
for (const p of staged) {
  if (grand.has(p)) continue;
  const text = got.get(p);
  if (text == null) continue;
  for (const b of R.check(text, blocks)) bad.push(`  ${p}:${b.line}: ${b.why.join(', ')}: ${b.excerpt.slice(0, 110)}`);
}
if (!bad.length) process.exit(0);
process.stderr.write([
  '',
  'pre-commit: REVIEWER-PAYLOAD ROUTING — staged payload(s) carry shell-shadowing vocabulary outside the canonical block:',
  ...bad,
  '',
  'Any word starting "shadow" (in any sense or negation), "argv-printing", command_not_found_handle,',
  'PATH=/nonexistent, "first on PATH" or a shell function over a command fails outside the block.',
  `Reword it (paste the block in ${DOC} byte-identical as its own lines, and keep the vocabulary out`,
  'of the rest), or, for a payload kept byte-identical as evidence, add its path to',
  `${MANIFEST} in this same commit, under a comment saying why.`,
  `Check one file: node scripts/reviewer-shell-routing.js <payload>${cur ? '' : `   (NOTE: the candidate's ${DOC} has no block markers)`}`,
  '',
].join('\n'));
process.exit(1);
JS
