// Probe: dhx-statemd-phase-line-lint.js warns ONLY when gsd-core's parser would
//   harvest a name that differs from current_phase_name at aligned phase numbers,
//   never blocks, and stays silent on every sibling-repo STATE.md shape surveyed
//   in reports/done/2026-06-25-statemd-phase-line-current-phase-name-lint.md.
//   NOT "first-paren-≠-name" any more: gsd-core 1.9.1 (#2736) inverted the
//   parser's precedence to status-keyword-aware dash-over-paren, which fixed the
//   original hazard and created its mirror image. Fixture expectations were
//   re-derived from the live parser 2026-07-31 — 11 of 17 corpus phase-lines
//   changed meaning across that bump. Do not reason from the old threat model.
//
//   Section 4 is a BEHAVIOURAL DIFFERENTIAL, not a set of text pins (replaced
//   2026-07-31). It runs the hook's four mirrored functions and gsd-core's live
//   originals over shared corpora and reds only on behavioural divergence — so
//   a cosmetic upstream reformat no longer blocks every commit in the repo, and
//   a semantic change inside unchanged literals no longer passes silently. One
//   structural pin survives, for the one leg no export reaches. Read section 4's
//   own header before changing it: the gsd-core-absent SKIP and the corpus-size
//   floors are deliberate, and each has a failure mode behind it.
//
//   Section 1b + 4f + 4g were added 2026-08-08 for gsd-core 1.10.0 (#2956). That
//   bump changed NO mirrored function body — it changed the CONTENT handed to
//   stateExtractField for `Phase` (the `## Current Position` section, not the
//   whole body). Every per-function differential stayed green (61/61) while the
//   lint silently disagreed with the harvest it warns about. The lesson is that a
//   body-only oracle cannot see a composition change: 4f mirrors the new scoper
//   behaviourally, 4g pins the call sites that apply it, and 1b carries the
//   first fixtures in this file with TWO `Phase:` lines — a scoping bug is
//   invisible to any fixture that only ever carries one.
//
//   Section 4g is RETIRED (2026-08-19) and replaced by 4h, which RUNS gsd-core's
//   exported write path instead of text-scanning its source. 4g's premise — that
//   both seams are unexported, so text is the only instrument — was simply false:
//   `syncStateFrontmatter` is exported and reaches buildStateFrontmatter. A text
//   pin on a BUILD ARTIFACT reds on any emit change and blocks every commit in
//   the repo, and it can also false-GREEN (its regexes were not function-scoped).
//   Read 4h's own header before touching it; the read-seam assertion was dropped
//   deliberately, not lost.
//
//   Section 1c was added 2026-08-19 for the two-rung write ladder. The hook had
//   mirrored only the PROSE rung since the day it shipped, while upstream reads a
//   whole-body `Current Phase` / `Current Phase Name` FIELD first — leaving the
//   lint wrong in both directions, the phase rung's failure being the BLIND one.
//   The suite was fully green across that entire span because no fixture carried
//   either field. Third instance of one pattern: a rung, a scope, or a caller that
//   no fixture exercises is one no assertion protects. See docs/decisions.md
//   2026-08-19.
//   The 1.19.0 fixtures (2026-10-30) are the fourth instance: upstream began
//   nulling `ready to execute` as a name, the parser differential stayed green
//   because no corpus line carried the phrase, and only the 4e text pin went red.
//   Section 1e + the separating §4b rows (2026-11-03) are the fifth: the
//   stateExtractField mirror kept the pre-1.14.0 unanchored bold rung and the
//   retired tableRowPattern through 1.20.0 under a "VERBATIM" header. §4b was a
//   real differential the whole time, but no corpus row separated the two forms.
//   Each new fixture is a parser cell, a verdict check and a write-seam document
//   at once (operator ruling 2026-10-30: one fixture source, never a side list).
//   gsd-core 1.25.0 (2026-12-12) is the sixth, and the first where the PARSER was
//   unchanged: #6506 gave state.cjs's unexported Phase-field wrapper a rung of its
//   own (a paren attached to the phase id is the name). §4a stayed green; §4e's
//   delegation pin and §4h's write-seam oracle (8 diverge of 55) went red. A
//   changelog read of the write ladder line in buildStateFrontmatter saw no change
//   — the ladder was untouched, its callee was not. §4a' now runs the new helper,
//   §4e pins the wrapper's combining line, and the `N (Real Name) — <multi-word
//   tail>` fixtures flipped WARN → PASS (kept as #6506 witnesses).
// Backs docs/decisions.md 2026-06-25 STATE.md phase-line lint row, the
//   2026-07-31 differential-oracle row and the 2026-10-30 1.19.0 re-mirror row.
// Run: node tests/probes/probe-statemd-phase-line-lint.js
// SAFE_FOR_LIVE: yes   (requires the hook module + writes fixtures only under an
// LIVE_RUNTIME: yes  (section 4h differentials the hook mirror against the LIVE gsd-core write seam; an install can flip it with the repo unchanged)
// LIVE_SUBJECT: dhx/dhx-statemd-phase-line-lint.js
//   mktemp dir; require()s `~/.claude/gsd-core/bin/lib/{phase-id,state-document,
//   frontmatter,markdown-sectionizer,state}.cjs` to differential-test the mirrors, and SKIPS
//   that section cleanly when gsd-core is absent. Those imports are side-effect-free —
//   re-verified 2026-08-19 after state.cjs joined the set for §4h: requiring all
//   five AND calling `syncStateFrontmatter(doc, undefined)` over three documents
//   under a scratch cwd and a fake $HOME created zero files. The undefined second
//   argument is load-bearing — it is what keeps the write seam off every disk path
//   (a `cwd` string through 1.24.0, a ProjectContext since 1.25.0 / #6984; both
//   read `undefined` as "no project"). Note
//   state.cjs has a WIDER footprint than the other four: it resolves
//   `bin/shared/config-defaults.manifest.json` at module load, so a gsd-core tree
//   carrying `bin/lib` alone throws on require. That lands on the deliberate
//   present-but-broken FAIL branch, not the absent-gsd-core SKIP. No live mutation.)

'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');

const HOOK = path.resolve(__dirname, '../../dhx/dhx-statemd-phase-line-lint.js');
const h = require(HOOK);

let passed = 0;
let failed = 0;
let skipped = 0;
function ok(cond, label) {
  if (cond) { passed++; console.log(`OK   ${label}`); }
  else { failed++; console.log(`FAIL ${label}`); }
}
function skip(label) { skipped++; console.log(`SKIP ${label}`); }

// ── Fixtures (synthetic, mirroring the real sibling-repo shapes surveyed) ──────
// Each: { name, fm_phase, fm_name (raw frontmatter, '' = omit key), prose, warn }
const FM = (phase, name) => {
  const lines = ['---'];
  if (phase !== null) lines.push(`current_phase: ${phase}`);
  if (name !== null) lines.push(`current_phase_name: ${name}`);
  lines.push('---', '');
  return lines.join('\n');
};
const STATE = (phase, name, prose) =>
  `${FM(phase, name)}\n## Current Position\n\n${prose}\n`;

const CASES = [
  // ---- SUPPRESSED — the load-bearing guard (body phase ≠ frontmatter phase) ----
  { name: 'SUPPRESSED cross-repo mid-transition (body 32, fm 33)',
    content: STATE(33, 'doctrine-correction',
      'Phase: XR-32 (authorization-floor) — EXECUTING (all 4 plans authored+verified; at final operator gates)'),
    warn: false },

  // ---- PASS — shapes gsd-core #2736 FIXED (these were the original WARN set) ----
  // Re-derived 2026-07-31 against 1.9.1. `N — Name (status aside)` was THE hazard
  // this lint was built for: the pre-#2736 parser took the parenthetical, so the
  // status clobbered the curated name. The 1.9.1 parser prefers the em-dash name
  // unless it reads as a status annotation, so it now harvests the NAME and there
  // is nothing to warn about. Kept (not deleted) as the regression witness: if a
  // future bump reverts the precedence, these three go red first.
  { name: 'PASS #2736-fixed: name after dash, status aside in paren (ttsfilter)',
    content: STATE(16, '"Native Global Hotkey + Selection Capture + Speak"',
      'Phase: 16 — Native Global Hotkey + Selection Capture + Speak (next; Phase 15 landed, UAT deferred)'),
    warn: false },
  { name: 'PASS #2736-fixed: name after dash, parenthesised progress note',
    content: STATE(7, 'auth-foundation',
      'Phase: 7 — auth-foundation (in progress; blocked on operator gate)'),
    warn: false },

  // ---- The 1.9.1 hazard, and its 1.25.0 fix ----
  // 1.9.1 (#2736) made `N (Real Name) — <multi-word status tail>` the hazard: the
  // tail escapes STATUSY_TAIL_RE (multi-word) and the lone-ALL-CAPS rule, so the
  // parser's dash branch harvests the STATUS as the name. 1.25.0 (#6506) fixed it
  // at the write seam, not in the parser: state.cjs's Phase-field reader now takes
  // a parenthetical attached DIRECTLY to the phase id as the name, whatever the
  // dash tail says. The shape survives only where that rung refuses — no paren on
  // the id, or one that starts with a digit or `v<digit>`, or reads as a status
  // word (the WARN 1.25.0 rows below). The three PASS #6506-fixed rows were WARN
  // from 2026-07-31 to 2026-12-12; kept as the regression witness for the rung.
  { name: 'WARN leading-zero body phase aligns via int fallback (05 == 5)',
    // Prose re-shaped TWICE, expectation never merely flipped: this case exists to
    // cover the 05==5 leading-zero alignment path, which is reached only when the
    // lint gets past Gate 1 AND warns. 1.9.1 retired `05 — real-name (aside)`;
    // 1.25.0 retired `05 (real-name) — AWAITING …`. A bare multi-word dash tail
    // with no paren on the id clobbers under both.
    content: STATE(5, 'real-name',
      'Phase: 05 — AWAITING OPERATOR HOST TRIP'),
    warn: true },
  { name: 'PASS #6506-fixed: paren name on the id beats a multi-word ALL-CAPS tail (relater)',
    content: STATE(13, 'speaker-aware-render-integration',
      'Phase: 13 (speaker-aware-render-integration) — AUTONOMOUS SCOPE + LIVE GPU RUNBOOK DONE, human_needed'),
    warn: false },
  { name: 'WARN 1.25.0: a count aside on the id is not a name, so the multi-word tail still clobbers',
    content: STATE(7, 'Real Name', 'Phase: 7 (2 of 3 plans) — AWAITING OPERATOR HOST TRIP'),
    warn: true },
  { name: 'WARN 1.25.0: a paren NOT attached to the id gets no #6506 rung (`7 of 9 (Name)`)',
    content: STATE(7, 'Real Name', 'Phase: 7 of 9 (Real Name) — AWAITING OPERATOR HOST TRIP'),
    warn: true },
  { name: 'PASS markdown-bold phase number (inkling)',
    content: STATE(1, 'Submission Pipeline',
      'Phase: **1 of 4 CLOSED** (Submission Pipeline) — 11/11 plans complete; D-24 exit gate GREEN.'),
    warn: false },
  { name: 'PASS #6506-fixed: decimal phase id, paren name on the id beats a caps tail (xpression-ndi 03.1)',
    content: STATE('03.1', 'accuweather-chrome-removal',
      'Phase: 03.1 (accuweather-chrome-removal) — AWAITING OPERATOR HOST TRIP'),
    warn: false },
  { name: 'WARN dash name wins over the curated paren token (ncaa Slice C)',
    content: STATE(54, 'Slice C',
      'Phase: 54 — Migrate `--remote` Default onto the API — BROADCAST PATH (Slice C)'),
    warn: true },
  { name: 'PASS #6506-fixed: the OLD advisory\'s first-paren shape is safe again (ttsfilter worktree)',
    content: STATE(16, '"Native Global Hotkey + Selection Capture + Speak"',
      'Phase: 16 (Native Global Hotkey + Selection Capture + Speak) — EXECUTED; code-complete; operator UAT pending'),
    warn: false },

  // ---- PASS — terminal / no-harvestable-name shapes ----
  { name: 'PASS milestone-terminal no paren (skills)',
    content: STATE(35, 'Drain + Vet Backstops', 'Phase: Milestone v1.7 complete'),
    warn: false },
  { name: 'PASS milestone-terminal paren junk but misaligned number (forgefinder)',
    content: STATE(52, null,
      'Phase: Milestone v1.8 complete (Phases 43-52 shipped, archived to `milestones/v1.8-*`)'),
    warn: false },
  { name: 'PASS reject-guard drops bare status token in paren (executing)',
    content: STATE(16, '"Native Global Hotkey + Selection Capture + Speak"',
      'Phase: 16 (executing)'),
    warn: false },

  // ---- PASS — no frontmatter to clobber ----
  { name: 'PASS no frontmatter current_phase (shortlist stock form)',
    content: '## Current Position\n\nPhase: 5 of 9 (Design Foundation)\n',
    warn: false },
  { name: 'PASS double-hyphen separator, no frontmatter (sigil)',
    content: '## Current Position\n\nPhase: 21 (Baseball/Softball Pipeline Extraction) -- second of 4 in v2.2\n',
    warn: false },

  // ---- Anchored-parser cases (gsd-core 1.7.0 #2111/#2125 — added 2026-07-16) ----
  // Old unanchored regex mined a stray numeral from these ("v1.8" → "8",
  // "**1 …" → "1") which could coincidentally align with the frontmatter and
  // false-warn; the anchored parser yields phase:null → Gate 1 suppresses,
  // matching gsd-core's own #905 preserve-guard.
  { name: 'PASS anchored: milestone line w/ paren aside, fm coincidentally "aligned" (old parser would false-warn)',
    content: STATE(8, 'curated-name',
      'Phase: Milestone v1.8 complete (junk aside)'),
    warn: false },
  { name: 'PASS anchored: bold-marker phase line w/ mismatched paren (old parser would false-warn)',
    content: STATE(1, 'Submission Pipeline',
      'Phase: **1 of 4 CLOSED** (Some Aside) — wrap-up notes.'),
    warn: false },
  { name: 'WARN anchored: project-code prefix still parses at aligned phase (positive control)',
    content: STATE(32, 'curated-name',
      'Phase: XR-32 — real-name (aside text)'),
    warn: true },

  // ---- gsd-core 1.19.0 (#5369): READY TO EXECUTE is never a phase name ----
  // 1.19.0 added the planned-phase writer's own phrase to the name-nulling filter
  // (isPlannedPhaseStatusPhrase), in EITHER name position and any case. Every
  // spelling below is also a §4a parser cell (its Phase line is single-quoted)
  // and a §4h write-seam document, so one fixture reds at three levels. The
  // neighbours pin what 1.19.0 did NOT change: `ready to plan` is still harvested
  // (the precedence vocabulary is broader than the nulling filter, on purpose).
  { name: 'PASS 1.19.0: dash READY TO EXECUTE is nulled, nothing harvested',
    content: STATE(3, 'Real Name', 'Phase: 3 — READY TO EXECUTE'),
    warn: false },
  { name: 'PASS 1.19.0: lower-case ready to execute is nulled',
    content: STATE(3, 'Real Name', 'Phase: 3 — ready to execute'),
    warn: false },
  { name: 'PASS 1.19.0: title-case Ready To Execute with trailing space is nulled',
    content: STATE(3, 'Real Name', 'Phase: 3 — Ready To Execute '),
    warn: false },
  { name: 'PASS 1.19.0: parenthesised READY TO EXECUTE is nulled',
    content: STATE(3, 'Real Name', 'Phase: 3 (READY TO EXECUTE)'),
    warn: false },
  { name: 'PASS 1.19.0: paren ready to execute behind a lone-caps dash status is nulled',
    content: STATE(3, 'Real Name', 'Phase: 3 (ready to execute) — DONE'),
    warn: false },
  { name: 'WARN 1.19.0 neighbour: ready to plan is still harvested as the name',
    content: STATE(3, 'Real Name', 'Phase: 3 — ready to plan'),
    warn: true },
  { name: 'PASS 1.19.0 neighbour: Executing (title case) was already nulled',
    content: STATE(4, 'Real Name', 'Phase: 4 — Executing'),
    warn: false },
  { name: 'PASS 1.19.0 neighbour: paren name before a lower-case executing tail',
    content: STATE(3, 'Real Name', 'Phase: 3 (Real Name) — executing'),
    warn: false },
  { name: 'PASS 1.19.0 neighbour: paren name before READY TO EXECUTE',
    content: STATE(3, 'Real Name', 'Phase: 3 (Real Name) — READY TO EXECUTE'),
    warn: false },
  { name: 'WARN 1.19.0: a curated name that IS the phrase cannot survive any shape',
    content: STATE(3, 'Ready to execute', 'Phase: 3 (Other Name) — EXECUTING'),
    warn: true },

  // ---- Dash phase ids (milestone-prefixed convention, #5626) are EXCLUDED ----
  // The lint mirrors the write seam's DEFAULT convention, whose phase token is
  // dotted-only, so `3-01` and `3-02` both normalise to `3`. Unexcluded, an
  // unequal pair is a legitimate transition the lint would read as aligned and
  // false-warn on (reproduced by the 2026-10-30 pre-steer pass). Operator ruling
  // 2026-10-30: stay silent whenever any phase id read carries a `-NN` segment.
  // No sibling project sets phase_id_convention (0 of 24 configs, measured
  // 2026-10-30), so this costs nothing today; see the lint header.
  { name: 'PASS dash id: unequal milestone-prefixed ids are a transition, not a clobber',
    content: STATE('3-01', 'Real Name', 'Phase: 3-02 (Other Name) — EXECUTING'),
    warn: false },
  { name: 'PASS dash id: equal milestone-prefixed ids are excluded too',
    content: STATE('3-01', 'Real Name', 'Phase: 3-01 (Other Name) — EXECUTING'),
    warn: false },

  // ---- PASS — frontmatter name absent / null ----
  { name: 'PASS frontmatter current_phase_name: null + bold no-number prose (alembic)',
    content: STATE(58, 'null', '**Phase:** none active — between milestones.'),
    warn: false },
  { name: 'PASS frontmatter name empty → nothing to clobber',
    content: STATE(9, '""', 'Phase: 9 — something real (aside)'),
    warn: false },
];

// ── 1. Pure-logic assertions (lintStateMd) ────────────────────────────────────
for (const c of CASES) {
  const r = h.lintStateMd(c.content);
  ok(r.shouldWarn === c.warn,
    `${c.name} → shouldWarn=${r.shouldWarn} (expected ${c.warn})`);
}

// Warn payload carries the harvested + curated names (operator-actionable text)
{
  const warnCase = CASES.find((c) => c.warn);
  const r = h.lintStateMd(warnCase.content);
  const adv = h.buildAdvisory(r);

  // Round-trip EVERY warn case, not just the first. Sampling one is how a wrong
  // advisory survives: the retired first-paren advice still round-trips against a
  // lone ALL-CAPS status tail (`— EXECUTING`, where the ALL-CAPS rule hands the
  // name back to the parenthetical) and only breaks on MULTI-WORD tails. Checking
  // a single case therefore certifies advice that is wrong for most real STATE.md
  // lines. Measured 2026-07-31 while building this assertion.
  for (const c of CASES.filter((x) => x.warn)) {
    const rc = h.lintStateMd(c.content);
    const advc = h.buildAdvisory(rc);
    const line = advc.split('\n').find((l) => l.includes('Fix:') && l.includes('Phase:'));
    if (!line) {
      ok(advc.includes('cannot survive any prose shape'),
        `${c.name} → advisory offers a shape or explains why none exists`);
      continue;
    }
    // Substitute BOTH a lone ALL-CAPS status and a realistic multi-word tail.
    // Testing only `EXECUTING` certifies the retired first-paren advice as sound:
    // a lone ALL-CAPS token trips the parser's lone-caps rule and hands the name
    // back to the parenthetical, so the bad advice round-trips. It is exactly the
    // multi-word tails that real STATE.md lines carry which break it, so a
    // single friendly placeholder is a false-green generator, not a test.
    for (const status of ['EXECUTING', 'EXECUTED; code-complete; operator UAT pending']) {
      const fixed = c.content.replace(/^Phase:.*$/m,
        line.slice(line.indexOf('Phase:')).replace('<status>', status));
      ok(h.lintStateMd(fixed).shouldWarn === false,
        `${c.name} → advised shape stops the warning [status: ${status.slice(0, 18)}]`);
    }
  }
  ok(adv.includes(r.harvested) && adv.includes(r.curated),
    'advisory text names both the harvested and the curated name');
  // The advisory must not merely be well-formed — the shape it RECOMMENDS has to
  // survive the live parser. The pre-1.9.1 advisory hard-coded "put the name in
  // the FIRST paren", which #2736 turned into the hazard itself: it kept passing
  // a substring assertion while telling operators to do the one thing that
  // clobbers their name. Assert the OUTCOME instead of the wording — extract the
  // suggested Phase line and run it back through the lint.
  // Match on `Fix:` + `Phase:` independently, NOT the literal `Fix: Phase:`.
  // Pinning the joined form makes a reworded advisory (e.g. the retired
  // "Fix: put the name in the FIRST paren — Phase: …") fall out of the finder
  // and silently skip the round-trip below, downgrading a behavioural failure
  // to a presence failure. Loose match keeps the round-trip armed.
  const suggested = adv.split('\n').find((l) => l.includes('Fix:') && l.includes('Phase:'));
  ok(!!suggested, 'advisory carries a concrete suggested Phase line');
  if (suggested) {
    const line = suggested.slice(suggested.indexOf('Phase:')).replace('<status>', 'EXECUTING');
    const fixedState = warnCase.content.replace(/^Phase:.*$/m, line);
    ok(h.lintStateMd(fixedState).shouldWarn === false,
      'the shape the advisory recommends actually stops the warning (round-trip)');
  }
  ok(!adv.includes('FIRST paren'),
    'advisory no longer recommends the retired first-paren shape (now the hazard)');
}

// ── 1b. Section scoping — ## Current Position (#2956, gsd-core 1.10.0) ────────
// 1.10.0 stopped harvesting `Phase:` from the whole body and scoped it to the
// `## Current Position` section, at the write seam (buildStateFrontmatter) and
// the read seam (inline in cmdStateSnapshot then, resolveStatePhase since 1.11.0).
// Resolve both by SYMBOL — state.cjs is a build artifact and line cites go stale.
// Until the hook followed, a historical `Phase:` line in an archive section was
// harvested instead of the live one, failing in TWO directions — both reproduced
// live on 1.10.0 before the fix, both fixtured here:
//   FALSE WARN — archive phase == current_phase but an older name: the lint
//                reported a clobber that could not happen.
//   BLIND      — archive phase != current_phase: Gate 1's alignment check
//                suppressed, so a GENUINE clobber on the Current Position line
//                was never examined. Silent, and indistinguishable from a pass.
//
// Every fixture in CASES above is built by STATE(), which already nests its prose
// under `## Current Position` — which is precisely why the whole suite stayed
// green through the break. These are the first fixtures in this file carrying TWO
// `Phase:` lines. Keep that property: a scoping bug cannot be seen by a fixture
// that only ever carries one.
const ARCHIVE = (proseLine) => `## Session Continuity Archive\n\n${proseLine}\n\n`;
const TWO_PHASE = (fmPhase, fmName, archiveLine, currentLine) =>
  `${FM(fmPhase, fmName)}\n${ARCHIVE(archiveLine)}## Current Position\n\n${currentLine}\n`;

const SCOPE_CASES = [
  { name: 'archive line at the SAME phase with a stale name → no false warn',
    content: TWO_PHASE(7, 'Loupe Detachable',
      'Phase: 7 (Stale Renamed Thing) — COMPLETE',
      'Phase: 7 (Loupe Detachable) — EXECUTING'),
    warn: false },
  { name: 'archive line at a DIFFERENT phase must not blind a genuine clobber',
    content: TWO_PHASE(7, 'Loupe Detachable',
      'Phase: 3 (Ghost Key Feel) — COMPLETE',
      'Phase: 7 (Wrong Name) — EXECUTING'),
    warn: true },
  { name: 'archive line at a DIFFERENT phase, Current Position agrees → silent',
    content: TWO_PHASE(7, 'Loupe Detachable',
      'Phase: 3 (Ghost Key Feel) — COMPLETE',
      'Phase: 7 (Loupe Detachable) — EXECUTING'),
    warn: false },
  // Level-flexible: canonical template is h2, bootstrap template h3 (state.cjs:1189).
  { name: 'h3 ### Current Position is scoped too (bootstrap template)',
    content: `${FM(7, 'Loupe Detachable')}\n${ARCHIVE('Phase: 7 (Stale) — COMPLETE')}### Current Position\n\nPhase: 7 (Loupe Detachable) — EXECUTING\n`,
    warn: false },
  // The fallback leg: no such section → whole body, i.e. pre-1.10.0 behaviour.
  { name: 'no Current Position section → full-body fallback still warns',
    content: `${FM(7, 'Loupe Detachable')}\nPhase: 7 (Wrong Name) — EXECUTING\n`,
    warn: true },
  // Why the verbatim fence-aware tokenizer is load-bearing rather than ceremony:
  // a regex heading scan would match the FENCED heading first and harvest
  // "Doc Example", producing a false warn on a STATE.md that merely documents a
  // template. This fixture reds under any non-fence-aware slicer.
  { name: 'a ## Current Position inside a fenced block is not a real heading',
    content: `${FM(7, 'Loupe Detachable')}\n## Notes\n\n\`\`\`markdown\n## Current Position\n\nPhase: 7 (Doc Example) — EXECUTING\n\`\`\`\n\n## Current Position\n\nPhase: 7 (Loupe Detachable) — EXECUTING\n`,
    warn: false },
];

for (const c of SCOPE_CASES) {
  ok(h.lintStateMd(c.content).shouldWarn === c.warn,
    `[scope] ${c.name}`);
}

// The scoper's own contract, asserted directly rather than only through the lint.
ok(h.matchCurrentPositionSection('## Other\n\nbody\n') === null,
  '[scope] matchCurrentPositionSection returns null when the section is absent');
ok((h.matchCurrentPositionSection('## Current Position\n\nPhase: 7 (X) — GO\n') || '')
     .includes('Phase: 7 (X) — GO'),
  '[scope] matchCurrentPositionSection returns the section body when present');
ok(!(h.matchCurrentPositionSection(
       '## Current Position\n\nPhase: 7 (X) — GO\n\n## Later\n\nPhase: 9 (Y) — NO\n') || '')
     .includes('Phase: 9'),
  '[scope] section body is level-bounded — stops at the next h2');

// ── 1c. The two-rung write ladder — whole-body FIELDS (2026-08-19) ───────────
// buildStateFrontmatter resolves BOTH values through a two-rung ladder:
//     currentPhase     = stateExtractField(bodyContent, 'Current Phase')      ?? prosePhase.phase
//     currentPhaseName = stateExtractField(bodyContent, 'Current Phase Name') ?? prosePhase.name
// The first rung reads the WHOLE body; only the prose `Phase:` line is scoped to
// `## Current Position`. The hook mirrored the prose rung ONLY, from the day it
// shipped (2026-06-25) until 2026-08-19 — and the whole suite stayed green the
// entire time, because NO fixture above carries either field. Same structural
// blindness as §1b: a rung no fixture exercises is a rung no assertion protects.
//
// Both failure directions are reproduced live against gsd-core 1.11.0 (see
// docs/decisions.md 2026-08-19); the BLIND one is the reason this section exists.
// Keep the property that every fixture here carries a `Current Phase` or a
// `Current Phase Name` field — that is what makes the section load-bearing.
const FIELD_CASES = [
  // THE FALSE NEGATIVE. Upstream takes the FIELD for phase (7 — aligned) and the
  // PROSE for name ("Wrong"), so it clobbers. The pre-fix lint compared
  // frontmatter 7 against the PROSE phase 9, read a forward transition, and went
  // silent — a genuine clobber, invisible. RED against the pre-fix hook.
  { name: 'BLIND: Current Phase field aligns while the prose phase does not',
    content: `${FM(7, 'Curated')}\n## Session Continuity Archive\n\nPhase: 9 (Wrong) — NO\n\n`
      + '## Current Position\n\nCurrent Phase: 7\nPhase: 9 (Wrong) — DEFERRED PENDING REVIEW\n',
    warn: true },
  // THE FALSE WARN. Upstream takes the Current Phase Name FIELD, which already
  // equals the curated value, so nothing is clobbered. The pre-fix lint read the
  // prose dash-tail and warned. RED against the pre-fix hook.
  { name: 'Current Phase Name field already matches curated → nothing to clobber',
    content: `${FM(7, 'Curated')}\n## Current Position\n\n`
      + 'Current Phase Name: Curated\nPhase: 7 (Different) — AWAITING OPERATOR HOST TRIP\n',
    warn: false },
  // The field rung is WHOLE-BODY, not section-scoped: a field OUTSIDE
  // ## Current Position still wins. Scoping the field rung to the section (the
  // obvious wrong fix) turns this green-by-accident, so it is the control that
  // pins the ladder's scope ASYMMETRY rather than merely its existence.
  { name: 'Current Phase Name field OUTSIDE the section still wins (whole-body rung)',
    content: `${FM(3, 'Curated')}\n## Meta\n\nCurrent Phase Name: FromField\n\n`
      + '## Current Position\n\nPhase: 3 (Prose) — AWAITING OPERATOR HOST TRIP\n',
    warn: true },
  // Control — the field rung must not resurrect the forward-transition warn that
  // Gate 1 deliberately suppresses. Field phase 32 vs frontmatter 33: still silent.
  { name: 'Current Phase field at a DIFFERENT phase stays a forward transition',
    content: `${FM(33, 'doctrine-correction')}\n## Current Position\n\n`
      + 'Current Phase: 32\nPhase: 32 (authorization-floor) — AWAITING OPERATOR HOST TRIP\n',
    warn: false },
  // Control — absent fields must leave the prose rung's behaviour untouched.
  // This is the regression guard on §1/§1b: if mirroring the ladder had changed
  // the no-field path, this fixture would flip.
  // Prose re-shaped 2026-12-12: the paren-on-id form stopped warning in 1.25.0.
  { name: 'no fields present → prose rung unchanged (regression guard)',
    content: STATE(13, 'speaker-aware-render-integration',
      'Phase: 13 — AUTONOMOUS SCOPE + LIVE GPU RUNBOOK DONE, human_needed'),
    warn: true },
];

for (const c of FIELD_CASES) {
  ok(h.lintStateMd(c.content).shouldWarn === c.warn,
    `[field-rung] ${c.name}`);
}

// The harvested value itself, not just the warn/suppress verdict — a lint that
// warns for the right reason but reports the wrong name emits a useless advisory.
// `Wrong`, not the dash tail, since 1.25.0: the paren on the id is the name (#6506).
ok(h.lintStateMd(FIELD_CASES[0].content).harvested === 'Wrong',
  '[field-rung] BLIND case reports the name upstream would actually write');
ok(h.lintStateMd(FIELD_CASES[2].content).harvested === 'FromField',
  '[field-rung] whole-body field rung reports the FIELD value, not the prose tail');

// ── 1d. Repair contracts — what each advised edit must PRODUCE (2026-10-30) ───
// The §1 loop only checks that the lint goes silent after the advised edit, and
// silence is not a kept name: stripping `(INSERTED)` from `Ready to execute
// (INSERTED)` leaves a name the parser nulls, and Gate 2 stays silent on a null
// harvest. So each fixture here states the name its repair must produce, written
// by hand, applies ONLY the edits the advice names (this block's own edit code,
// not the hook's), and asserts that exact name and the unchanged phase. §4i
// rebuilds every repaired document through the live write seam.
//   category    unrepresentable — no Phase: line keeps the name
//               field-update    — a stale body field supplies the harvested name
//               phase-line      — a Phase: line repair exists (control)
//   reserved    the status-phrase wording is expected (parser rejects the name)
//   field       the name the Current Phase Name field repair must produce
//   rename      the bracket-free name the rename must produce, or null = none offered
const REPAIR_CASES = [
  { name: 'marker plus parenthetical (gsd-core phase insert, cross-repo 46.1)',
    content: STATE('46.1', 'Warmpath rows (INSERTED)',
      'Phase: 46.1 (Warmpath rows (INSERTED)) — EXECUTING'),
    category: 'unrepresentable', reserved: false,
    field: 'Warmpath rows (INSERTED)', rename: 'Warmpath rows' },
  { name: 'middle parenthetical',
    content: STATE(7, 'Foo (bar) baz', 'Phase: 7 (Foo (bar) baz) — EXECUTING'),
    category: 'unrepresentable', reserved: false,
    field: 'Foo (bar) baz', rename: 'Foo baz' },
  { name: 'marker strip would leave a rejected phrase',
    content: STATE(3, 'Ready to execute (INSERTED)', 'Phase: 3 (Other Name) — EXECUTING'),
    category: 'unrepresentable', reserved: false,
    field: 'Ready to execute (INSERTED)', rename: null },
  { name: 'marker strip would leave nothing',
    content: STATE(5, '(INSERTED)', 'Phase: 5 (Other) — EXECUTING'),
    category: 'unrepresentable', reserved: false,
    field: '(INSERTED)', rename: null },
  // Fails both shapes with no parenthetical and no status word: the parser's
  // captures stop at 200 characters. The counterexample to "otherwise reserved".
  { name: '201-character name is not reserved',
    content: STATE(8, 'x'.repeat(201), 'Phase: 8 (Other) — EXECUTING'),
    category: 'unrepresentable', reserved: false,
    field: 'x'.repeat(201), rename: null },
  { name: 'a genuinely rejected phrase keeps the status wording',
    content: STATE(3, 'Ready to execute', 'Phase: 3 (Other Name) — EXECUTING'),
    category: 'unrepresentable', reserved: true,
    field: 'Ready to execute', rename: null },
  { name: 'stale whole-body field: the Phase: line cannot repair it',
    content: FIELD_CASES[2].content,
    category: 'field-update', reserved: false, field: 'Curated', rename: null },
  { name: 'Phase: line repair (control)',
    content: STATE(13, 'speaker-aware-render-integration',
      'Phase: 13 — AUTONOMOUS SCOPE + LIVE GPU RUNBOOK DONE, human_needed'),
    category: 'phase-line', reserved: false, field: null, rename: null },
];
const REPAIR_STATUSES = ['EXECUTING', 'EXECUTED; code-complete; operator UAT pending'];
// { label, doc, name, phase } — every repaired document, rebuilt live in §4i.
const LIVE_REPAIRS = [];

const fmScalars = (doc) => [h.extractFrontmatterScalar(doc, 'current_phase'),
  h.extractFrontmatterScalar(doc, 'current_phase_name')];
// The name and phase the mirrored ladder reads out of a document.
const ladderRead = (doc) => {
  const body = h.stripFrontmatter(doc);
  const prose = h.parseProsePhaseField(
    h.stateExtractField(h.matchCurrentPositionSection(body) ?? body, 'Phase'));
  return {
    name: h.stateExtractField(body, 'Current Phase Name') ?? prose.name,
    phase: h.normalizePhaseToken(h.stateExtractField(body, 'Current Phase') ?? prose.phase),
  };
};

for (const c of REPAIR_CASES) {
  const tag = `[repair] ${c.name}`;
  const r = h.lintStateMd(c.content);
  ok(r.shouldWarn, `${tag} → warns`);
  if (!r.shouldWarn) continue;
  const adv = h.buildAdvisory(r);
  const lines = adv.split('\n');
  const [fmPhase, fmName] = fmScalars(c.content);
  const wantPhase = h.normalizePhaseToken(fmPhase);

  ok(adv.includes('status phrase gsd-core') === c.reserved,
    `${tag} → status-phrase wording ${c.reserved ? 'present' : 'absent'}`);
  ok(!adv.includes('reserved status vocabulary') && !adv.includes('rename the phase'),
    `${tag} → retired "rename the phase" fallback is gone`);
  ok(adv.includes('cannot survive any prose shape') === (c.category === 'unrepresentable'),
    `${tag} → "cannot survive any prose shape" only when no Phase: line keeps the name`);

  const phaseFix = lines.find((l) => l.includes('Fix:') && l.includes('Phase:'));
  if (c.category === 'phase-line') {
    ok(!!phaseFix, `${tag} → offers a Phase: line`);
    for (const status of phaseFix ? REPAIR_STATUSES : []) {
      const doc = c.content.replace(/^Phase:.*$/m,
        () => phaseFix.slice(phaseFix.indexOf('Phase:')).replace('<status>', status));
      const read = ladderRead(doc);
      ok(read.name === fmName && read.phase === wantPhase && !h.lintStateMd(doc).shouldWarn
        && JSON.stringify(fmScalars(doc)) === JSON.stringify([fmPhase, fmName]),
      `${tag} → Phase: line keeps "${fmName}" at phase ${wantPhase} [status: ${status.slice(0, 18)}]`);
      LIVE_REPAIRS.push({ label: `${c.name} [${status.slice(0, 18)}]`, doc, name: fmName, phase: wantPhase });
    }
  } else {
    ok(!phaseFix, `${tag} → offers no Phase: line repair`);
  }

  const fieldFix = lines.find((l) => l.includes('Fix:') && l.includes('`Current Phase Name: '));
  if (c.field !== null) {
    const m = fieldFix && fieldFix.match(/`(Current Phase Name: [^`]*)`/);
    ok(!!m, `${tag} → offers a Current Phase Name field`);
    if (m) {
      // Replace the existing field line, else insert after the Phase: line —
      // a different placement from the hook's own check, on purpose.
      const doc = /^Current Phase Name:.*$/m.test(c.content)
        ? c.content.replace(/^Current Phase Name:.*$/m, () => m[1])
        : c.content.replace(/^Phase:.*$/m, (p) => `${p}\n${m[1]}`);
      const read = ladderRead(doc);
      ok(read.name === c.field && read.phase === wantPhase && !h.lintStateMd(doc).shouldWarn
        && JSON.stringify(fmScalars(doc)) === JSON.stringify([fmPhase, fmName]),
      `${tag} → field repair keeps "${c.field.slice(0, 40)}" at phase ${wantPhase}, frontmatter untouched`);
      LIVE_REPAIRS.push({ label: `${c.name} [field]`, doc, name: c.field, phase: wantPhase });
    }
    ok(lines.some((l) => l.includes('update or remove it at the next phase change')),
      `${tag} → field repair carries its maintenance warning`);
  } else {
    ok(!fieldFix, `${tag} → offers no field repair`);
  }

  const renameLine = lines.find((l) => l.includes('Or rename:'));
  if (c.rename !== null) {
    const spans = renameLine ? [...renameLine.matchAll(/`([^`]*)`/g)].map((s) => s[1]) : [];
    ok(spans.length === 2 && spans[1] === `current_phase_name: ${c.rename}`,
      `${tag} → offers the rename "${c.rename}" in both places`);
    for (const status of spans.length === 2 ? REPAIR_STATUSES : []) {
      const doc = c.content
        .replace(/^Phase:.*$/m, () => spans[0].replace('<status>', status))
        .replace(/^current_phase_name:.*$/m, () => spans[1]);
      const read = ladderRead(doc);
      ok(read.name === c.rename && read.phase === wantPhase && !h.lintStateMd(doc).shouldWarn,
        `${tag} → rename keeps "${c.rename}" at phase ${wantPhase} [status: ${status.slice(0, 18)}]`);
      LIVE_REPAIRS.push({ label: `${c.name} [rename, ${status.slice(0, 18)}]`, doc, name: c.rename, phase: wantPhase });
    }
  } else {
    ok(!renameLine, `${tag} → offers no rename`);
  }
}
// 8 fixtures: 2 phase-line + 7 field + 4 rename repairs at authoring. Fewer means
// an advice line stopped matching its finder and the block went quiet.
ok(LIVE_REPAIRS.length >= 13, `[repair] repaired-document corpus is non-vacuous (${LIVE_REPAIRS.length} >= 13)`);

// ── 1e. The bold rung is LINE-ANCHORED (gsd-core 1.14.0; mirrored 2026-11-03) ──
// Upstream's bold pattern became `^[ \t]*\*\*Field:\*\*` (flags `im`) in v1.14.0.
// The hook kept the unanchored `i` form through 1.20.0 under a comment calling it
// "unchanged since 1.7.0", so any `**Phase:**` that is not at the start of its line
// was a Phase field to the lint and not to gsd-core. Every expectation below was
// measured against the live write seam (syncStateFrontmatter) on 1.20.0, and every
// fixture but the closing control is RED against the pre-fix hook for the reason
// its comment gives (the control passes either way; it guards the opposite
// mutation, an anchor too tight for upstream's leading-whitespace tolerance). These
// documents join the §4h oracle corpus, so the seam re-judges them on every run.
const BOLD_CASES = [
  // FALSE WARN. A prose mention is the only `**Phase:**` in the section; upstream
  // harvests no phase at all, so there is nothing to clobber. Pre-fix: the lint read
  // `9 (Other) — EXECUTING` out of the sentence and warned that "Other" would land.
  { name: 'prose mention of **Phase:** is not the Phase field',
    content: STATE(9, 'Real', 'Note: see **Phase:** 9 (Other) — EXECUTING'),
    warn: false },
  // FALSE WARN. The same through a list bullet, the likeliest hand-written shape.
  { name: 'list-bullet **Phase:** is not the Phase field',
    content: STATE(9, 'Real', '- **Phase:** 9 (Other) — EXECUTING'),
    warn: false },
  // MISSED WARN. The mid-line mention carries the curated name; the real `Phase:`
  // line below it carries a multi-word status tail that upstream writes over the
  // curated name. Pre-fix: the lint read the mention, saw agreement, stayed silent.
  { name: 'mid-line mention agreeing with curated must not mask a clobbering Phase: line',
    content: STATE(9, 'Real', 'Carried over from **Phase:** 9 — Real\nPhase: 9 (Wrong) — AWAITING OPERATOR HOST TRIP'),
    // `Wrong` since 1.25.0 (#6506): the paren on the id, not the multi-word tail.
    warn: true, harvested: 'Wrong' },
  // WRONG NAME. Both readers warn, but pre-fix the advisory named the mid-line
  // sentence tail ("EXECUTING above.") instead of the name upstream writes.
  { name: 'mid-line mention must not supply the harvested name',
    content: STATE(9, 'Real', 'See **Phase:** 9 (Real) — EXECUTING above.\nPhase: 9 (Wrong) — EXECUTING'),
    warn: true, harvested: 'Wrong' },
  // Control: an INDENTED line-start bold field is still the field. Upstream's
  // `^[ \t]*` tolerates leading same-line whitespace; an over-tight anchor (`^\*\*`)
  // would turn this silent.
  { name: 'indented line-start **Phase:** is still the field (control)',
    content: STATE(9, 'Real', '  **Phase:** 9 (Other) — EXECUTING'),
    warn: true, harvested: 'Other' },
];
for (const c of BOLD_CASES) {
  const r = h.lintStateMd(c.content);
  ok(r.shouldWarn === c.warn, `[bold-anchor] ${c.name}`);
  if (c.harvested !== undefined)
    ok(r.harvested === c.harvested, `[bold-anchor] ${c.name} → reports "${c.harvested}"`);
}

// ── 2. Path matcher ───────────────────────────────────────────────────────────
ok(h.isStateMdPath('/x/y/.planning/STATE.md'), 'isStateMdPath matches absolute .planning/STATE.md');
ok(h.isStateMdPath('.planning/STATE.md'), 'isStateMdPath matches relative .planning/STATE.md');
ok(!h.isStateMdPath('/x/.planning/STATE.md.bak'), 'isStateMdPath rejects STATE.md.bak');
ok(!h.isStateMdPath('/x/milestones/v1.8/STATE.md'), 'isStateMdPath rejects archived milestone STATE.md');
ok(!h.isStateMdPath('/x/.planning/ROADMAP.md'), 'isStateMdPath rejects sibling .planning file');

// ── 3. End-to-end channel (subprocess; real stdin/stdout/exit) ────────────────
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-statemd-'));
function runHook(filePath, toolName) {
  const stdin = JSON.stringify({ tool_name: toolName || 'Write', tool_input: { file_path: filePath } });
  let stdout = '';
  let status = 0;
  try {
    stdout = execFileSync('node', [HOOK], { input: stdin, encoding: 'utf8', stdio: ['pipe', 'pipe', 'ignore'] });
  } catch (e) {
    status = e.status == null ? 1 : e.status;
    stdout = e.stdout || '';
  }
  return { stdout, status };
}
function writeState(sub, content) {
  const dir = path.join(tmp, sub, '.planning');
  fs.mkdirSync(dir, { recursive: true });
  const p = path.join(dir, 'STATE.md');
  fs.writeFileSync(p, content);
  return p;
}
try {
  // 3a. WARN → exit 0 + stdout additionalContext envelope
  const warnPath = writeState('warn', CASES.find((c) => c.warn).content);
  const warnRun = runHook(warnPath);
  ok(warnRun.status === 0, 'e2e WARN exits 0 (never blocks — HP-009)');
  let env = null;
  try { env = JSON.parse(warnRun.stdout); } catch { /* leave null */ }
  ok(env && env.hookSpecificOutput && env.hookSpecificOutput.hookEventName === 'PostToolUse',
    'e2e WARN stdout is the PostToolUse hookSpecificOutput envelope (HP-039)');
  ok(env && /statemd-phase-line/.test(env.hookSpecificOutput.additionalContext || ''),
    'e2e WARN additionalContext carries the ⚠ statemd-phase-line advisory');

  // 3b. SUPPRESSED → exit 0 + empty stdout (silent)
  const supPath = writeState('suppress', CASES.find((c) => /SUPPRESSED/.test(c.name)).content);
  const supRun = runHook(supPath);
  ok(supRun.status === 0 && supRun.stdout.trim() === '', 'e2e SUPPRESSED is silent (exit 0, no stdout)');

  // 3c. Edit tool on a warn fixture also fires (post-edit disk read; HP-039 inherits)
  const editRun = runHook(warnPath, 'Edit');
  ok(editRun.status === 0 && /statemd-phase-line/.test(editRun.stdout), 'e2e Edit tool fires on STATE.md');

  // 3d. Non-STATE.md path → silent
  const otherDir = path.join(tmp, 'other', '.planning');
  fs.mkdirSync(otherDir, { recursive: true });
  const otherPath = path.join(otherDir, 'ROADMAP.md');
  fs.writeFileSync(otherPath, CASES.find((c) => c.warn).content);
  const otherRun = runHook(otherPath);
  ok(otherRun.status === 0 && otherRun.stdout.trim() === '', 'e2e non-STATE.md path is silent');

  // 3e. Non-Write/Edit tool → silent
  const readRun = runHook(warnPath, 'Read');
  ok(readRun.status === 0 && readRun.stdout.trim() === '', 'e2e non-Write/Edit tool is silent');

  // 3f. Bad JSON on stdin → silent exit 0
  let badStatus = 0;
  let badOut = '';
  try { badOut = execFileSync('node', [HOOK], { input: 'not json', encoding: 'utf8', stdio: ['pipe', 'pipe', 'ignore'] }); }
  catch (e) { badStatus = e.status == null ? 1 : e.status; badOut = e.stdout || ''; }
  ok(badStatus === 0 && badOut.trim() === '', 'e2e malformed stdin → silent exit 0');
} finally {
  fs.rmSync(tmp, { recursive: true, force: true });
}

// ── 4. Behavioural mirror-drift differential against live gsd-core ────────────
// Replaced the text-literal MIRROR_PINS array 2026-07-31 (see docs/decisions.md).
//
// A pin fires on TEXTUAL upstream change, which is wrong in both directions: too
// loud (a cosmetic reformat or a renamed local inside an unchanged regex reds the
// gate and blocks every commit in the repo for no behavioural reason) and too
// quiet (a semantic change that leaves the pinned literals intact passes
// silently). What this hook actually owes gsd-core is BEHAVIOURAL parity on the
// surfaces it mirrors, so assert that directly: run both implementations over a
// corpus and compare results.
//
// Design decisions — deliberate, do not "fix" by reflex:
//
//  * gsd-core ABSENT → SKIP, not FAIL. The hook is a standalone runtime mirror
//    with zero require() of gsd-core, so on a machine without gsd-core there is
//    nothing to diverge FROM and the lint still works. A hard FAIL would be
//    correct only under the REJECTED require()-at-runtime design, where an
//    absent gsd-core means a silently dead lint.
//  * gsd-core PRESENT but a module or export is missing → FAIL, not SKIP. That
//    is real drift (a rename or a reorg), and a SKIP would swallow exactly the
//    signal this section exists to raise.
//  * A green differential proves the hook AGREES with gsd-core. It does NOT
//    prove the lint is CORRECT. Whether the fixtures and the advisory still
//    encode a live threat model is a separate question — and it is the one that
//    actually went wrong at the 1.9.1 bump, where the pins went red, the
//    re-copy made them green, and the entire warn set had silently inverted
//    underneath. Sections 1-3 carry that half; this section cannot.
//
// One structural pin SURVIVES (below): state.cjs's delegation to the canonical
// parser. state.cjs does not export its own parseProsePhaseField wrapper, so no
// differential can reach it — a divergent re-inlining there would keep every
// behavioural check green while the actual STATE.md reader drifts.
const GSD_LIB = path.join(os.homedir(), '.claude/gsd-core/bin/lib');

// Compare hook vs upstream across a corpus; report every divergence, assert zero.
// `pick` returns [hookResult, upstreamResult] for one corpus entry.
function differential(label, corpus, minSize, pick) {
  ok(corpus.length >= minSize,
    `${label} corpus is non-vacuous (${corpus.length} >= ${minSize})`);
  let diverged = 0;
  for (const entry of corpus) {
    let a, b;
    try { [a, b] = pick(entry); }
    catch (e) { diverged++; console.log(`  THREW [${label}] ${entry.label}: ${e.message}`); continue; }
    if (JSON.stringify(a) !== JSON.stringify(b)) {
      diverged++;
      console.log(`  DIVERGE [${label}] ${entry.label}`);
      console.log(`     hook = ${JSON.stringify(a)}`);
      console.log(`     ups  = ${JSON.stringify(b)}`);
    }
  }
  ok(diverged === 0,
    `${label}: hook mirror agrees with live gsd-core (${diverged} diverge of ${corpus.length})`);
}

if (!fs.existsSync(GSD_LIB)) {
  skip('gsd-core lib dir absent — behavioural mirror differential skipped');
} else {
  // SMOD (state.cjs) joined this list 2026-08-19 for §4h, which RUNS the exported
  // write path instead of text-scanning it. `syncStateFrontmatter(content, cwd)`
  // is content->content and takes no I/O path when cwd is undefined, which is how
  // §4h calls it — see the SAFE_FOR_LIVE note in this file's header.
  let PI = null, SD = null, FMOD = null, FFENCE = null, MS = null, SMOD = null, loadErr = null;
  try {
    PI = require(path.join(GSD_LIB, 'phase-id.cjs'));
    SD = require(path.join(GSD_LIB, 'state-document.cjs'));
    FMOD = require(path.join(GSD_LIB, 'frontmatter.cjs'));
    // frontmatter-fence.cjs is NEW in gsd-core 1.16.0; the hook mirrors it, so a
    // tree without it is drift (FAIL), not an absent-gsd-core SKIP.
    FFENCE = require(path.join(GSD_LIB, 'frontmatter-fence.cjs'));
    MS = require(path.join(GSD_LIB, 'markdown-sectionizer.cjs'));
    SMOD = require(path.join(GSD_LIB, 'state.cjs'));
  } catch (e) { loadErr = e.message; }
  const exportsPresent = !loadErr
    && typeof (PI || {}).parsePhaseFromProse === 'function'
    // NEW in gsd-core 1.25.0 (#6506): the Phase-field reader's paren-name rung.
    && typeof (PI || {}).parenNameAfterPhaseId === 'function'
    && typeof (SD || {}).stateExtractField === 'function'
    // The scoper's single owner since 1.20.0 (§4f compares against it directly).
    && typeof (SD || {}).stateCurrentPositionSlice === 'function'
    && typeof (FMOD || {}).stripFrontmatter === 'function'
    && typeof (FMOD || {}).parseFrontmatter === 'function'
    && typeof (FFENCE || {}).locateFrontmatterFence === 'function'
    && typeof (MS || {}).collectSection === 'function'
    && typeof (MS || {}).tokenizeHeadings === 'function'
    // The §4h oracle's whole premise: this seam IS reachable. If a future bump
    // un-exports it, FAIL here rather than silently losing the differential.
    && typeof (SMOD || {}).syncStateFrontmatter === 'function';
  ok(exportsPresent,
    `gsd-core is present and still exports every mirrored surface${loadErr ? ` (load error: ${loadErr})` : ''}`);

  if (exportsPresent) {
    // ── 4a. parsePhaseFromProse — the load-bearing parser mirror ──────────────
    // The corpus is HARVESTED OUT OF THIS FILE'S OWN FIXTURE LIST rather than
    // written as a separate named list. That is deliberate: it guarantees the
    // differential and the behavioural fixtures can never fall out of sync, and
    // adding a fixture automatically extends the differential. Keep that
    // property. (Explicit would be clearer to read; harvested cannot silently
    // under-sample. The under-sampling risk is the one that bites.)
    //
    // Compare the FULL parse result, not just `.name`: the retired pins covered
    // the anchored phase-token regex too, so a name-only comparison would drop
    // coverage the pins had.
    const selfSrc = fs.readFileSync(__filename, 'utf8');
    const PHASE_LINE_RE = /'((?:\*\*)?Phase:\*{0,2} ?[^'\n]*)'/g;
    const phaseLines = [...new Set([...selfSrc.matchAll(PHASE_LINE_RE)].map((m) => m[1]))]
      // Drop source strings carrying escape sequences (`\n`, `\r`, `\t`): those
      // are multi-line document fixtures from 4b-4d, not phase-line values, and
      // harvesting them would feed both parsers a literal backslash-n tail.
      .filter((v) => typeof v === 'string' && !/\\[nrt]/.test(v))
      .map((raw) => ({ label: raw, value: raw.replace(/^\*{0,2}Phase:\*{0,2}\s*/, '') }));
    // Floor of 15, not 1. The first version of this harvest used a wrong regex,
    // matched nothing, and reported "0 diverge of 0" — indistinguishable from
    // success. 18 lines at authoring; treat anything under 15 as a BROKEN
    // HARVEST, not a shrunken corpus.
    differential('parsePhaseFromProse', phaseLines, 15,
      (e) => [h.parsePhaseFromProse(e.value), PI.parsePhaseFromProse(e.value)]);
    // The same corpus under the milestone-prefixed convention (#5626, 1.19.0).
    // The lint never CALLS that branch (dash ids are excluded, see the dash-id
    // fixtures), but the mirror copies it verbatim so the next re-copy is a pure
    // diff — and a copied branch no assertion runs is the drift this section
    // exists to catch. The dash-id fixtures are what make it non-vacuous.
    differential('parsePhaseFromProse[milestone-prefixed]', phaseLines, 15,
      (e) => [h.parsePhaseFromProse(e.value, 'milestone-prefixed'),
        PI.parsePhaseFromProse(e.value, 'milestone-prefixed')]);

    // ── 4a'. parenNameAfterPhaseId — the Phase-field reader's own rung (1.25.0) ─
    // gsd-core 1.25.0 (#6506) put a rung IN FRONT of the parser, inside state.cjs's
    // parseProsePhaseField: a parenthetical attached directly to the phase id is
    // the name. The parser itself did not change, so §4a stayed green across the
    // bump while the write seam stopped agreeing with the lint (§4h: 8 diverge of
    // 55). Same harvested corpus, plus rows aimed at each refusal branch — a corpus
    // built for the parser rarely reaches `^[A-Za-z]`, `^v\d` or the 200-char cap.
    const PAREN_ROWS = [
      '7 (v1.2 polish) — EXECUTING', '7 (2 of 3 plans) — EXECUTING', '7 (Executing) — later',
      '7 (ready to execute) — x', '7  \t(Tabbed Name) — x', '7(Tight) — x', 'Phase 7 (Labelled) — x',
      'XR-7 (Coded) — x', '7A (Lettered) — x', '7.1.2 (Deep) — x', '7 of 9 (Not Attached)',
      '7 (' + 'y'.repeat(200) + ') — x', '7 (' + 'y'.repeat(201) + ') — x', '7 (Nested (inner) name) — x',
      '3-01 (Dash Id) — x', '7 ( Padded ) — x', '7 () — x', 'none (Name) — x',
    ].map((v) => ({ label: v.slice(0, 60), value: v }));
    differential('parenNameAfterPhaseId', [...phaseLines, ...PAREN_ROWS], 30,
      (e) => [h.parenNameAfterPhaseId(e.value), PI.parenNameAfterPhaseId(e.value)]);

    // ── 4b. stateExtractField — bold → plain → pipe-table precedence chain ────
    // Covers what three retired pins covered, including the leg that had no
    // literal left to pin: upstream's pipe-table branch is now a delegation to
    // locateFieldRow(), an unexported character scanner. Text-matching could
    // only assert the delegation still existed; this asserts the hook's own
    // table implementation still AGREES with it. Since 2026-11-03 that
    // implementation IS a verbatim mirror of locateFieldRow. Before then it was
    // the retired tableRowPattern regex, and the bold rung was the pre-1.14.0
    // unanchored form. Both drifts passed this differential green for six
    // releases, because no row below separated the two forms. A green here proves
    // agreement on THIS corpus and nothing more: on a bump, read what upstream
    // changed and add the rows that separate old from new BEFORE re-mirroring.
    const FIELD_DOCS = [
      { label: 'bold', doc: '**Phase:** 3 (alpha) — EXECUTING\n', field: 'Phase' },
      { label: 'plain', doc: 'Phase: 4 (beta) — DONE\n', field: 'Phase' },
      { label: 'pipe table', doc: '| Field | Value |\n|---|---|\n| Phase | 7 (tabled) |\n', field: 'Phase' },
      { label: 'precedence bold over plain', doc: 'Phase: plainval\n**Phase:** boldval\n', field: 'Phase' },
      { label: 'precedence plain over table', doc: '| Phase | tableval |\nPhase: plainval\n', field: 'Phase' },
      { label: 'field absent', doc: 'Nothing here\n', field: 'Phase' },
      { label: 'regex-special field name', doc: '**Phase (v1.8):** 9\n', field: 'Phase (v1.8)' },
      { label: 'CRLF bold', doc: '**Phase:** 3 (alpha)\r\n', field: 'Phase' },
      { label: 'CRLF table', doc: '| Phase | 7 |\r\n', field: 'Phase' },
      { label: 'padded table cells', doc: '|   Phase   |   7 (pad)   |\n', field: 'Phase' },
      { label: 'table with extra column', doc: '| Phase | 7 | extra |\n', field: 'Phase' },
      { label: 'value carries em-dashes', doc: 'Phase: 12 — Name — Tail\n', field: 'Phase' },
      { label: 'empty value', doc: 'Phase:\n', field: 'Phase' },
      { label: 'tab after colon', doc: 'Phase:\t8 (tabbed)\n', field: 'Phase' },
      { label: 'suffix must not match prefix', doc: 'Subphase: 3\n', field: 'Phase' },
      { label: 'unterminated bold', doc: '**Phase: 3\n', field: 'Phase' },
      { label: 'first occurrence wins', doc: 'Phase: one\nPhase: two\n', field: 'Phase' },
      { label: 'different field', doc: '**Status:** EXECUTING\n', field: 'Status' },
      // ── Rows that SEPARATE the pre-1.14.0 mirror from upstream (2026-11-03). ──
      // The corpus above agreed with BOTH forms, which is how a six-release drift
      // passed this differential green. Each row below diverged against the pre-fix
      // hook (negative-controlled) and agrees after the re-mirror.
      // Bold rung, line-anchored since v1.14.0 (`^[ \t]*\*\*F:\*\*`, flags `im`):
      { label: 'mid-line bold is not the field', doc: 'Note: see **Phase:** 9 below\n', field: 'Phase' },
      { label: 'list-bullet bold is not the field', doc: '- **Phase:** 9\n', field: 'Phase' },
      { label: 'blockquote bold is not the field', doc: '> **Phase:** 9\n', field: 'Phase' },
      { label: 'triple-star bold is not the field', doc: '***Phase:** 9\n', field: 'Phase' },
      { label: 'line-start bold beats an EARLIER mid-line bold', doc: 'x **Phase:** early\n**Phase:** late\n', field: 'Phase' },
      // Table rung, locateFieldRow's line split (\r\n, \r, \n only) vs the old
      // `m`-flag regex, whose `^`/`$` also broke on U+2028/U+2029 and whose value
      // class `[^|\n]` crossed a lone \r:
      { label: 'lone CR inside a table value splits the row', doc: '| Phase | 3\r4 |\n', field: 'Phase' },
      { label: 'U+2028 before a table row is not a line break', doc: 'x\u2028| Phase | 7 |\n', field: 'Phase' },
      { label: 'U+2028 after a table row is not a line break', doc: '| Phase | 7 |\u2028x\n', field: 'Phase' },
      // Table-rung rules that agreed before AND after — coverage, so a future
      // locateFieldRow change to any of them diverges here rather than nowhere:
      { label: 'indented bold is still the field', doc: '  **Phase:** 3\n', field: 'Phase' },
      { label: 'escaped pipe in a table value (4 pipes) is refused', doc: '| Phase | 7 \\| x |\n', field: 'Phase' },
      { label: 'separator row before the field row', doc: '| --- | --- |\n| Phase | 7 |\n', field: 'Phase' },
      { label: 'indented table row is refused', doc: '  | Phase | 7 |\n', field: 'Phase' },
      { label: 'tab-padded field cell', doc: '|\tPhase\t| 7 |\n', field: 'Phase' },
      { label: 'trailing tab after the closing pipe', doc: '| Phase | 7 |\t\n', field: 'Phase' },
      { label: 'field cell matches case-insensitively', doc: '| phase | 7 |\n', field: 'Phase' },
      { label: 'KELVIN SIGN does not fold onto K (non-u /i)', doc: '| \u212Aey | 7 |\n', field: 'Key' },
      { label: 'empty table value cell', doc: '| Phase |  |\n', field: 'Phase' },
      { label: 'CR-only document', doc: '| A | b |\r| Phase | 7 |\r', field: 'Phase' },
    ];
    differential('stateExtractField', FIELD_DOCS, 15,
      (e) => [h.stateExtractField(e.doc, e.field), SD.stateExtractField(e.doc, e.field)]);

    // ── 4c. stripFrontmatter — the fence ─────────────────────────────────────
    const FENCE_DOCS = [
      { label: 'LF frontmatter', doc: '---\na: 1\n---\n\nbody\n' },
      { label: 'CRLF frontmatter', doc: '---\r\na: 1\r\n---\r\n\r\nbody\r\n' },
      { label: 'no frontmatter', doc: 'just body\n' },
      { label: 'unterminated fence', doc: '---\na: 1\nbody with no close\n' },
      { label: 'empty frontmatter', doc: '---\n---\nbody\n' },
      { label: 'fence-like line in body', doc: '---\na: 1\n---\nbody\n---\nmore\n' },
      { label: 'leading blank line', doc: '\n---\na: 1\n---\nbody\n' },
      { label: 'frontmatter only', doc: '---\na: 1\n---\n' },
      { label: 'empty document', doc: '' },
      { label: 'four dashes is not a fence', doc: '----\na: 1\n----\nbody\n' },
      // 1.16.0 fence rules (frontmatter-fence.cjs) — added with the re-mirror.
      { label: 'BOM before the fence', doc: '\ufeff---\na: 1\n---\nbody\n' },
      { label: 'adjacent blocks strip together', doc: '---\na: 1\n---\n---\nb: 2\n---\nbody\n' },
      { label: 'lenient four-dash closer', doc: '---\na: 1\n----\nbody\n' },
      { label: 'closer with trailing text is not a closer', doc: '---\na: 1\n--- x\nb: 2\n---\nbody\n' },
      { label: 'indented block (writer strips the whitespace)', doc: '  \n---\na: 1\n---\nbody\n' },
      { label: 'CRLF empty frontmatter', doc: '---\r\n---\r\nbody\r\n' },
    ];
    differential('stripFrontmatter', FENCE_DOCS, 8,
      (e) => [h.stripFrontmatter(e.doc), FMOD.stripFrontmatter(e.doc)]);
    differential('stripFrontmatter (opts.once)', FENCE_DOCS, 8,
      (e) => [h.stripFrontmatter(e.doc, { once: true }), FMOD.stripFrontmatter(e.doc, { once: true })]);

    // ── 4c'. locateFrontmatterFence — the shared fence owner (gsd-core 1.16.0) ─
    // Both stripFrontmatter AND the scalar reader (4d) read the fence from this
    // one mirrored function, so it gets its own oracle: compare the WHOLE located
    // record (offsets, bom, eol, closed), with and without allowPreamble.
    const LOCATE_DOCS = FENCE_DOCS.flatMap((e) => [
      { label: e.label, doc: e.doc, opts: {} },
      { label: `${e.label} [allowPreamble]`, doc: e.doc, opts: { allowPreamble: true } },
    ]).concat([{ label: 'preamble then fence [allowPreamble]', doc: 'intro\n---\na: 1\n---\nbody\n', opts: { allowPreamble: true } }]);
    differential('locateFrontmatterFence', LOCATE_DOCS, 16,
      (e) => [h.locateFrontmatterFence(e.doc, e.opts), FFENCE.locateFrontmatterFence(e.doc, e.opts)]);

    // ── 4d. Frontmatter scalar read — the quote-strip leg ─────────────────────
    // NOT a verbatim mirror, so this differential is normalized at the boundary.
    // The hook's extractFrontmatterScalar is a narrow scalar reader with its own
    // deliberate null contract (docs/decisions.md 2026-06-25: a name of
    // null/~/empty means "no curated name" → stay silent, which is what holds
    // false positives at zero). Upstream's parseFrontmatter is a general map
    // builder and spells "no scalar" two other ways: `undefined` for an absent
    // key, and `{}` — its object-list placeholder — for a present-but-empty
    // value. Those are REPRESENTATION differences, not drift.
    //
    // So collapse every "no scalar" spelling on BOTH sides to one sentinel and
    // keep the comparison strict everywhere else. This still reds if either side
    // starts returning a real value where the other returns none; what it will
    // not do is red on the three shapes where the hook's null contract and
    // upstream's placeholder vocabulary have always disagreed on purpose.
    const ABSENT = '<absent>';
    const normScalar = (v) => {
      if (v === null || v === undefined) return ABSENT;
      if (typeof v === 'object') return ABSENT;
      if (typeof v === 'string' && v.trim() === '') return ABSENT;
      return v;
    };
    const SCALAR_DOCS = [
      { label: 'bare scalar', doc: '---\ncurrent_phase: 3\n---\nb\n', key: 'current_phase' },
      { label: 'double-quoted', doc: '---\ncurrent_phase_name: "quoted name"\n---\nb\n', key: 'current_phase_name' },
      { label: 'single-quoted', doc: "---\ncurrent_phase_name: 'sq name'\n---\nb\n", key: 'current_phase_name' },
      { label: 'literal null', doc: '---\ncurrent_phase_name: null\n---\nb\n', key: 'current_phase_name' },
      { label: 'tilde', doc: '---\ncurrent_phase_name: ~\n---\nb\n', key: 'current_phase_name' },
      { label: 'empty value', doc: '---\ncurrent_phase_name:\n---\nb\n', key: 'current_phase_name' },
      { label: 'absent key', doc: '---\na: 1\n---\nb\n', key: 'current_phase_name' },
      { label: 'no frontmatter', doc: 'body only\n', key: 'current_phase_name' },
      { label: 'CRLF', doc: '---\r\ncurrent_phase_name: "crlf"\r\n---\r\nb\r\n', key: 'current_phase_name' },
      { label: 'value contains a colon', doc: '---\ncurrent_phase_name: a: b\n---\nb\n', key: 'current_phase_name' },
      { label: 'trailing spaces', doc: '---\ncurrent_phase_name: name   \n---\nb\n', key: 'current_phase_name' },
      // Fence-location cases (gsd-core 1.16.0 locateFrontmatterFence). The BOM one
      // diverged before the scalar reader was routed through the mirrored locator.
      { label: 'BOM before the fence', doc: '\ufeff---\ncurrent_phase_name: bom\n---\nb\n', key: 'current_phase_name' },
      { label: 'lenient four-dash closer', doc: '---\ncurrent_phase_name: four\n----\nb\n', key: 'current_phase_name' },
      { label: 'closer with trailing spaces', doc: '---\ncurrent_phase_name: sp\n---   \nb\n', key: 'current_phase_name' },
      { label: 'key after an empty block is body', doc: '---\n---\ncurrent_phase_name: nope\n', key: 'current_phase_name' },
      { label: 'unterminated block', doc: '---\ncurrent_phase_name: open\nb\n', key: 'current_phase_name' },
    ];
    differential('frontmatter scalar (normalized)', SCALAR_DOCS, 8, (e) => {
      let map;
      try { map = FMOD.parseFrontmatter(e.doc); } catch { map = {}; }
      return [normScalar(h.extractFrontmatterScalar(e.doc, e.key)),
        normScalar(map ? map[e.key] : undefined)];
    });

    // The normalization above is only safe if the hook's OWN null contract still
    // holds — otherwise a regression there would hide inside the sentinel. Pin
    // it directly, on the exact three shapes 4d normalizes.
    for (const label of ['empty value', 'absent key', 'no frontmatter']) {
      const e = SCALAR_DOCS.find((x) => x.label === label);
      ok(h.extractFrontmatterScalar(e.doc, e.key) === null,
        `hook null contract holds for frontmatter shape: ${label}`);
    }

    // ── 4e. The one surviving structural pin ─────────────────────────────────
    // state.cjs's parseProsePhaseField wrapper is NOT exported, so no
    // differential can reach it. If a future bump re-inlines a divergent regex
    // there, every check above stays green — phase-id.cjs would still agree
    // with the hook — while the module that actually reads STATE.md drifts.
    // Text-matching is the only instrument left for this one leg.
    // Re-pinned 2026-11-02 for gsd-core 1.20.0 (#5186, PR #5756), which threads a
    // third `directoryContext` argument through the wrapper; the two-argument
    // 1.19.0 line (#5626) is what turned this red on the 1.19.0 → 1.20.0 bump, as
    // designed. The argument changes parsing only under `phaseNaming: 'custom'`
    // (phase-id.cjs parsePhaseFromProse), which the hook does not mirror; no local
    // project uses custom naming (measured 2026-11-02: 10 sequential, 14 unset).
    const stateSrc = fs.existsSync(path.join(GSD_LIB, 'state.cjs'))
      ? fs.readFileSync(path.join(GSD_LIB, 'state.cjs'), 'utf8') : null;
    // Re-pinned 2026-12-12 for gsd-core 1.25.0 (#6506, PR #7125): the wrapper is
    // no longer a one-line delegation — it overrides the parser's name with
    // parenNameAfterPhaseId whenever the parser found a phase. The hook mirrors
    // that body as parseProsePhaseField; §4a' differentials the helper and §4h the
    // composition, so this pin guards only the combining line no export reaches.
    ok(stateSrc !== null
      && stateSrc.includes('const parsed = parsePhaseFromProse(value, convention, directoryContext);')
      && stateSrc.includes('const parenName = parenNameAfterPhaseId(value);')
      && stateSrc.includes('return parenName !== null && parsed.phase !== null ? { phase: parsed.phase, name: parenName } : parsed;'),
      'state.cjs Phase-field reader is still parser + parenNameAfterPhaseId override (unexported — no differential reaches this)');

    // ── 4f. matchCurrentPositionSection — the section scope (#2956) ───────────
    // The hook mirrors collectSection + tokenizeHeadings verbatim, so compare the
    // composed scoper against upstream's own collectSection over documents built
    // to hit the parts a naive slicer gets wrong: fenced headings, h2-vs-h3,
    // level bounding, ATX closing hashes, CRLF, and absence.
    const isCP = (x) => (x.level === 2 || x.level === 3)
      && x.text.trim().toLowerCase() === 'current position';
    const F = '```';
    const SECTION_DOCS = [
      { label: 'h2 present', doc: '## Current Position\n\nPhase: 7 (A) — GO\n' },
      { label: 'h3 present', doc: '### Current Position\n\nPhase: 7 (A) — GO\n' },
      { label: 'absent', doc: '## Other\n\nbody\n' },
      { label: 'level-bounded, stops at next h2', doc: '## Current Position\n\nPhase: 7 (A) — GO\n\n## Later\n\nPhase: 9 (B) — NO\n' },
      { label: 'h3 section does NOT stop at a deeper h4', doc: '### Current Position\n\nPhase: 7 (A) — GO\n\n#### Sub\n\nmore\n' },
      { label: 'heading inside a fence is not a heading', doc: '## Notes\n\n' + F + 'md\n## Current Position\n\nPhase: 9 (X) — NO\n' + F + '\n\n## Current Position\n\nPhase: 7 (A) — GO\n' },
      { label: 'preceded by an archive section', doc: '## Session Continuity Archive\n\nPhase: 3 (Old) — DONE\n\n## Current Position\n\nPhase: 7 (A) — GO\n' },
      { label: 'ATX closing hashes', doc: '## Current Position ##\n\nPhase: 7 (A) — GO\n' },
      { label: 'CRLF document', doc: '## Current Position\r\n\r\nPhase: 7 (A) — GO\r\n' },
      { label: 'case-insensitive heading text', doc: '## CURRENT POSITION\n\nPhase: 7 (A) — GO\n' },
      { label: 'similar-but-different heading', doc: '## Current Positions\n\nPhase: 7 (A) — GO\n' },
      { label: 'empty section body', doc: '## Current Position\n\n## Later\n\nx\n' },
      { label: 'empty document', doc: '' },
      { label: 'section is the whole document', doc: '## Current Position\nPhase: 7 (A) — GO' },
    ];
    differential('matchCurrentPositionSection', SECTION_DOCS, 12, (e) => {
      const upsSection = MS.collectSection(e.doc, isCP, { levelBounded: true });
      return [h.matchCurrentPositionSection(e.doc), upsSection ? upsSection.body : null];
    });
    // The differential above hands upstream's collectSection THIS FILE'S copy of
    // the heading predicate, so a change to upstream's own predicate (another
    // heading level, a second accepted title) would keep it green. Since 1.20.0 the
    // scoper has an exported single owner, state-document.cjs's
    // stateCurrentPositionSlice (state.cjs's matchCurrentPositionSection delegates
    // to it), so compare against that too: predicate and options included.
    differential('matchCurrentPositionSection vs stateCurrentPositionSlice', SECTION_DOCS, 12,
      (e) => [h.matchCurrentPositionSection(e.doc), SD.stateCurrentPositionSlice(e.doc)]);

    // ── 4h. The COMPOSITION oracle — behavioural, over the PUBLIC write path ──
    // REPLACES the 4g text pin (retired 2026-08-19). 4g counted call shapes in
    // state.cjs source because the seams were believed unexported. They are not:
    // `syncStateFrontmatter` is exported (module.exports, state.cjs) and reaches
    // buildStateFrontmatter, so the composition this hook mirrors can be checked
    // by RUNNING it. Every objection to the text pin is structural and none of
    // them apply here:
    //   - state.cjs is a BUILD ARTIFACT (compiled from src/*.cts, replaced
    //     wholesale on every install). Any emit change — a helper-import style,
    //     a reflow inside an argument list, a minifier — reds a text pin for no
    //     behavioural reason, and a red here blocks EVERY commit in the repo.
    //   - the counted regexes were not function-scoped: an unrelated helper
    //     reusing the callee and variable names could supply the expected count
    //     while the real call site was gone. A false GREEN, not just a red.
    //   - comment-stripping was required to keep state.cjs's own JSDoc from
    //     satisfying the pin, and a naive stripper can be fed by a template
    //     literal in the emit.
    // The read seam is deliberately NOT asserted any more. This hook mirrors the
    // WRITE seam; whether gsd-core keeps its own read seam scoped the same way is
    // gsd-core's invariant, not one this repo consumes — the same reasoning that
    // already excluded resolveCurrentPhaseId. Pinning it bought a red we could
    // not act on.
    //
    // The corpus is HARVESTED from the fixture arrays above, so adding a fixture
    // automatically extends this differential and the two can never fall out of
    // sync (same design as §4a). The expectation is DERIVED from upstream's own
    // output rather than hand-written — the pre-fix session wrote a wrong literal
    // expectation for exactly this reason.
    const ORACLE_DOCS = [...CASES, ...SCOPE_CASES, ...FIELD_CASES, ...REPAIR_CASES, ...BOLD_CASES].map((c) => c.content);
    ok(ORACLE_DOCS.length >= 20,
      `write-seam oracle corpus is non-vacuous (${ORACLE_DOCS.length} >= 20)`);

    // Asserted, not assumed: a missing export would otherwise throw out of the loop
    // below and turn a behavioural red into a crash. The fallback keeps the loop
    // running so the dash-id documents still diverge by name.
    ok(typeof h.carriesDashPhaseId === 'function',
      'hook exports carriesDashPhaseId (the dash-id exclusion the oracle expects)');
    if (typeof h.carriesDashPhaseId !== 'function') h.carriesDashPhaseId = () => false;

    let oracleDiverge = 0;
    let oracleRan = 0;
    for (const doc of ORACLE_DOCS) {
      let rebuiltName;
      let rebuiltPhase;
      try {
        const synced = SMOD.syncStateFrontmatter(doc, undefined);
        const rebuilt = FMOD.parseFrontmatter(synced);
        rebuiltName = rebuilt ? rebuilt.current_phase_name : undefined;
        rebuiltPhase = rebuilt ? rebuilt.current_phase : undefined;
      } catch {
        // A throw is itself divergence — the hook is pure and never throws.
        oracleDiverge++;
        continue;
      }
      oracleRan++;
      // Re-express the hook's CONTRACT in terms of what upstream actually wrote.
      // Gate 1's alignment guard is a DELIBERATE divergence from upstream (a
      // forward transition is legitimate and must stay silent), so it is part of
      // the expectation rather than something the oracle flags.
      const curatedRaw = h.extractFrontmatterScalar(doc, 'current_phase_name');
      const fmPhaseTok = h.normalizePhaseToken(h.extractFrontmatterScalar(doc, 'current_phase'));
      const wroteTok = h.normalizePhaseToken(rebuiltPhase == null ? null : String(rebuiltPhase));
      const wroteName = rebuiltName == null ? null : String(rebuiltName);
      // The dash-id exclusion (operator ruling 2026-10-30) is a second deliberate
      // divergence: upstream's default-convention rebuild still writes a name
      // there, and the lint stays silent by contract.
      const expectWarn = h.phasesAligned(wroteTok, fmPhaseTok)
        && !h.carriesDashPhaseId(doc)
        && h.isPresentName(curatedRaw)
        && !!wroteName
        && wroteName.trim() !== curatedRaw.trim();
      const actual = h.lintStateMd(doc);
      const verdictAgrees = actual.shouldWarn === expectWarn;
      // When it warns, the NAME it reports must be the name upstream would write.
      // A lint that warns for the right reason but names the wrong value emits an
      // advisory the operator cannot act on.
      const nameAgrees = !expectWarn || actual.harvested === wroteName.trim();
      if (!verdictAgrees || !nameAgrees) {
        oracleDiverge++;
        console.log(`     ↳ oracle divergence: expectWarn=${expectWarn} got=${actual.shouldWarn}`
          + ` upstreamName=${JSON.stringify(wroteName)} harvested=${JSON.stringify(actual.harvested)}`);
      }
    }
    ok(oracleRan === ORACLE_DOCS.length,
      `write-seam oracle ran every corpus document (${oracleRan} of ${ORACLE_DOCS.length})`);
    ok(oracleDiverge === 0,
      `lint agrees with the LIVE write seam over the whole corpus (${oracleDiverge} diverge of ${ORACLE_DOCS.length})`);

    // ── 4i. Repair contracts through the LIVE write seam ─────────────────────
    // §1d checked each advised repair against the mirrored ladder and a
    // hand-written expected name — the two can share one mistake. Here the real
    // frontmatter writer rebuilds each repaired document; the name and phase it
    // writes must equal the expectation §1d recorded.
    let repairMiss = 0;
    for (const rep of LIVE_REPAIRS) {
      let got;
      try {
        got = FMOD.parseFrontmatter(SMOD.syncStateFrontmatter(rep.doc, undefined)) || {};
      } catch (e) {
        repairMiss++;
        console.log(`     ↳ repair rebuild threw [${rep.label}]: ${e.message}`);
        continue;
      }
      const name = got.current_phase_name == null ? null : String(got.current_phase_name);
      const phase = h.normalizePhaseToken(got.current_phase == null ? null : String(got.current_phase));
      if (name !== rep.name || phase !== rep.phase) {
        repairMiss++;
        console.log(`     ↳ repair rebuild [${rep.label}]: wrote name=${JSON.stringify(name)} phase=${phase},`
          + ` expected name=${JSON.stringify(rep.name)} phase=${rep.phase}`);
      }
    }
    ok(LIVE_REPAIRS.length > 0 && repairMiss === 0,
      `every advised repair survives the LIVE rebuild (${repairMiss} miss of ${LIVE_REPAIRS.length})`);
  }
}

// ── Summary ───────────────────────────────────────────────────────────────────
console.log(`\n${passed} passed, ${failed} failed${skipped ? `, ${skipped} skipped` : ''}`);
process.exit(failed > 0 ? 1 : 0);
