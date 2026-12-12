#!/usr/bin/env node
// dhx-statemd-phase-line-lint.js — PostToolUse hook (Write|Edit matcher)
// Patterns: HP-003, HP-009, HP-017, HP-038, HP-039
//
// WARN-only lint for GSD `.planning/STATE.md` writes. Catches the shape that
// silently corrupts the curated frontmatter `current_phase_name`: one where
// gsd-core's frontmatter rebuild harvests a DIFFERENT name out of the
// `## Current Position` `Phase:` prose line than the one curated in frontmatter.
// See reports/done/2026-06-25-statemd-phase-line-current-phase-name-lint.md.
//
// WHICH shape that is has INVERTED — 2026-07-31, gsd-core 1.9.1 (#2736). It was
// `N — Name (status aside)`, because the old parser took the first parenthetical.
// The current parser prefers the em-dash name unless it reads as a status
// annotation, so that shape is now parsed correctly and the hazard is its mirror:
// `N (Real Name) — <multi-word status tail>`, where the tail escapes both the
// status-word vocabulary and the lone-ALL-CAPS rule and is harvested as the name.
// FIXED AGAIN — 2026-12-12, gsd-core 1.25.0 (#6506). The parser is unchanged, but
// state.cjs's Phase-field reader now takes a parenthetical attached DIRECTLY to the
// phase id (`N (Real Name) — …`) as the name, so that mirror-image hazard is gone
// too. What still clobbers: a multi-word dash tail with no name-like paren on the
// id (`N — AWAITING OPERATOR HOST TRIP`, `N (2 of 3 plans) — …`, `N of M (Name) — …`),
// a paren name that differs from the curated one, and a stale body field.
// The lint tracks whatever the mirrored reader does — it does not encode a fixed
// shape — but any PROSE here that names a specific hazard shape is version-bound.
// Re-derive against the live parser before trusting it; do not hand-edit the
// mirror to match a remembered threat model.
//
// WARNS, NEVER BLOCKS. PostToolUse cannot block (HP-009); always exit 0. STATE.md
// prose is human-authored and mid-transition states are legitimate.
//
// LOAD-BEARING GUARD — phase-number alignment.  The naive check
// (first-paren ≠ current_phase_name → warn) FALSE-POSITIVES on legitimate
// forward-transition states where the frontmatter has already advanced past the
// body (cross-repo at audit time: body `Phase: XR-32 …`, frontmatter
// `current_phase: 33`). The name compare ONLY fires when the body Phase number
// equals the frontmatter `current_phase`. A lint that fired on the forward
// transition would train the operator to ignore it — worse than no lint.
//
// MIRROR PROVENANCE (last re-verified against gsd-core 1.20.0, 2026-11-03 —
// re-verify on gsd-core bumps; every block was audited that day, and each block's
// own header records its outcome. 2026-12-12: the parser and the Phase-field reader
// re-mirrored against 1.25.0 — a 1.25.0-ONLY change, see parseProsePhaseField). Resolve every entry by SYMBOL, never by line
// number: these modules are build artifacts compiled from src/*.cts and replaced
// wholesale on every install, so a line cite here is stale the moment it is
// written. `grep -n '<symbol>' <file>` is the resolution step.
//   parsePhaseFromProse   @ ~/.claude/gsd-core/bin/lib/phase-id.cjs (canonical,
//                           #2121/#2125; STATUSY_TAIL_RE hoisted to module level
//                           in 1.25.0, body otherwise unchanged)
//   parenNameAfterPhaseId @ ~/.claude/gsd-core/bin/lib/phase-id.cjs (NEW in
//                           1.25.0, #6506)
//   parseProsePhaseField  @ ~/.claude/gsd-core/bin/lib/state.cjs (unexported; a
//                           one-line delegation to parsePhaseFromProse through
//                           1.24.0, parser + parenNameAfterPhaseId override since
//                           1.25.0 — the write seam's Phase-field reader)
//   isPlannedPhaseStatusPhrase @ ~/.claude/gsd-core/bin/lib/phase-id.cjs (NEW in
//                           1.19.0, #5369 — the name filter's fourth phrase)
//   PHASE_PROSE_RE, PHASE_PROSE_MILESTONE_PREFIXED_RE @ phase-id.cjs (1.19.0,
//                           #5626 — the convention-selected phase-id regexes)
//   stateExtractField     @ ~/.claude/gsd-core/bin/lib/state-document.cjs
//                           (bold rung line-anchored since 1.14.0; re-mirrored
//                           2026-11-03 for 1.20.0)
//   locateFieldRow, fieldNameMatchesRawCell, canonicalizeForCaselessCompare,
//   canonicalizeCharForCaselessCompare, countLeading, isTableSeparatorRow
//                         @ ~/.claude/gsd-core/bin/lib/state-document.cjs (the
//                           table rung's line scanner; replaced tableRowPattern,
//                           which no 1.20.0 module defines)
//   splitTableRow         @ ~/.claude/gsd-core/bin/lib/markdown-table.cjs
//   escapeRegex           @ ~/.claude/gsd-core/bin/lib/pattern.cjs (moved out of
//                           state-document.cjs; upstream prefers RegExp.escape)
//   locateFrontmatterFence @ ~/.claude/gsd-core/bin/lib/frontmatter-fence.cjs
//                           (NEW in 1.16.0 — the one owner of where a frontmatter
//                           block starts and stops; both entries below read it)
//   stripFrontmatter      @ ~/.claude/gsd-core/bin/lib/frontmatter.cjs (rebuilt
//                           on locateFrontmatterFence in 1.16.0; was a regex loop)
//   extractFrontmatter    @ ~/.claude/gsd-core/bin/lib/frontmatter.cjs (scalar
//                           form; fence via frontmatterRegion → the locator)
//   stripFencedCode       @ ~/.claude/gsd-core/bin/lib/markdown-sectionizer.cjs
//   tokenizeHeadings      @ ~/.claude/gsd-core/bin/lib/markdown-sectionizer.cjs
//   collectSection        @ ~/.claude/gsd-core/bin/lib/markdown-sectionizer.cjs
//   matchCurrentPositionSection @ ~/.claude/gsd-core/bin/lib/state.cjs (#2956,
//                           added 1.10.0) — now a one-line delegation to
//   stateCurrentPositionSlice @ ~/.claude/gsd-core/bin/lib/state-document.cjs,
//                           which owns the body this hook mirrors (see the
//                           sectionizer mirror block below)
// The regexes below are COPIED VERBATIM — the lint MUST agree with the
// reader it protects. Do NOT "improve" them (e.g. teach dashName to accept `--`):
// any divergence makes the lint disagree with the very harvest it warns about.
// tests/probes/probe-statemd-phase-line-lint.js asserts the copies still match
// the live gsd-core source per-module (skips when gsd-core is absent) — a
// gsd-core bump that changes or moves them flips that assertion red, forcing a
// re-verify (fired 2026-07-16 on the 1.6.0→1.7.0 #2125 rewrite, as designed).
//
// A MIRROR IS NOT ONLY ITS FUNCTION BODIES — it is also the COMPOSITION at the
// call site. gsd-core 1.10.0 (#2956) changed no mirrored function body at all;
// it changed which CONTENT `stateExtractField` is handed for `Phase` (the
// `## Current Position` section, not the whole body). Every per-function
// differential stayed green through that bump while the lint silently disagreed
// with the harvest it warns about. The probe now pins the composition too
// (§4f/§4g) — when adding a mirror, ask what CALLS it, not just what it is.
//
// AND A SHARED HELPER UPSTREAM REACHES EVERY MIRROR THAT CALLS IT. gsd-core 1.16.0
// moved fence location into one module (frontmatter-fence.cjs). Only the
// stripFrontmatter differential went red — the scalar reader also found its fence
// by hand (`indexOf('\n---')`) and silently disagreed on a BOM-prefixed STATE.md,
// invisible because no corpus entry carried a BOM. Both now read the mirrored
// locator; on a bump, grep the new lib for helpers the mirrored symbols import.
//
// CHANNEL (dual, per HP-038/HP-039): stderr (human, terminal) + stdout JSON
// {hookSpecificOutput:{hookEventName:"PostToolUse",additionalContext}} (Claude
// inline as <system-reminder>). Same text on both. Silent on every non-warn path.
//
// The 1.19.0 re-mirror's choices — exclude dash phase ids, one fixture source in
// the probe, record the dropped-name trace rather than track it — were ruled at
// the steer point this release records:
/*
presteer-evidence: reports/2026-10-30-presteer-statemd-lint-1-19-0-evidence/presteer-release-1.json
*/

'use strict';

// ── MIRROR: gsd-core parsePhaseFromProse (phase-id.cjs) — VERBATIM, ONE BRANCH OUT
// Audited 2026-11-03 against gsd-core 1.20.0: identical except ONE deliberate
// omission. 1.20.0 (#5186) added a third `context` argument (the write seam passes
// `phaseDirectoryOptions(cwd)` as `directoryContext`), read only when
// `context.phaseNaming === 'custom'`: it then takes the leading word as the phase
// id if the roadmap lists it or a writer recorded it. That branch and the
// `custom ? candidate :` select in the return are NOT mirrored. Every call this
// hook makes passes no context, where upstream's branch is inert, and no local
// project uses custom naming (measured 2026-11-02: 10 `sequential`, 14 unset).
// Re-open if one adopts it. Probe §4a compares the two over the shared corpus.
// Re-harvested 2026-10-30 for gsd-core 1.19.0: the name filter gained the
// planned-phase writer's own phrase (`ready to execute`, #5369, via
// isPlannedPhaseStatusPhrase), and the function gained a `convention` argument
// whose `milestone-prefixed` value lets the phase id carry one `-NN` segment
// (#5626). The lint never passes a convention — it mirrors the write seam's
// default and EXCLUDES dash ids instead (carriesDashPhaseId, below) — but the
// branch is copied so the next re-harvest stays a pure diff; probe §4a runs it.
// Re-harvested 2026-07-31 for gsd-core 1.9.1 (#2736). The precedence INVERTED:
// it was paren-over-dash, it is now status-keyword-aware dash-over-paren — the
// em-dash name wins unless it reads as a status annotation (STATUSY_TAIL_RE, a
// `Milestone:` prefix, or a lone ALL-CAPS token when a parenthetical exists).
// The dash is searched on a paren-STRIPPED copy, so an em-dash inside a
// parenthetical name can no longer be mistaken for the separator.
// #2111/#2125: the phase token is ANCHORED to the start of the value (after an
// optional `Phase ` label and optional project-code prefix), so a narrative line
// like `Milestone v0.5 complete` or a bold-marked `**1 of 4 CLOSED**` yields
// { phase: null } instead of mining a stray numeral. Name quantifiers are
// length-capped {1,200} upstream (regex-backtracking DoS hardening).
//
// THE THREAT MODEL INVERTED WITH IT — do not reason from the old one. The shape
// this lint was built for (`N — name (status aside)`) is now parsed CORRECTLY
// upstream and is no longer a clobber hazard. Its mirror image,
// `N (Real Name) — <multi-word status tail>`, was the hazard from 1.9.1 to 1.24.0;
// 1.25.0 fixed it in the Phase-field reader (parseProsePhaseField below), not in
// this parser. Measured 2026-07-31: 11 of 17 corpus phase-lines changed meaning
// across 1.9.1; 2026-12-12: 8 of 55 write-seam documents across 1.25.0. Any
// fixture expectation predating a bump is stale by default.
// True when `value` is the planned-phase writer's own status phrase
// (`READY TO EXECUTE`), which can sit in the name position of a `Phase:` line but is
// never a phase name (#5369). The one owner of that phrase: the prose parser and the
// planned-phase writers both ask here.
function isPlannedPhaseStatusPhrase(value) {
  return typeof value === 'string' && /^ready to execute$/i.test(value.trim());
}
// The leading phase id of a prose field. #5626: under `milestone-prefixed` the id is the whole `M-NN`
// (`3-01`), so the number capture takes one optional `-NN` segment; every other convention (and an absent
// one) keeps the dotted-only capture, where `3-01` reads as phase `3` exactly as before.
const PHASE_PROSE_RE = /^\s*(?:Phase\s+)?(?:[A-Z][A-Z0-9_]*-)?(\d+[A-Z]?(?:\.\d+)*)\b/i;
const PHASE_PROSE_MILESTONE_PREFIXED_RE = /^\s*(?:Phase\s+)?(?:[A-Z][A-Z0-9_]*-)?(\d+(?:-\d+)?[A-Z]?(?:\.\d+)*)\b/i;
// Module-level since gsd-core 1.25.0 (hoisted out of parsePhaseFromProse so
// parenNameAfterPhaseId can share it); the pattern itself is unchanged.
const STATUSY_TAIL_RE = /^(?:completed?|executing|not started|planning|planned|ready(?:\s+to\s+\S.{0,50})?|done|in progress|blocked|paused|verifying)$/i;
/**
 * #6506: the name in a parenthetical attached directly to the phase id (`01.1 (Hotfix pass) — not planned yet`), or
 * null. A status word, a version (`v1.0`), a count (`2 of 3 plans`) or a planned-phase phrase there is an aside, not a
 * name. `parsePhaseFromProse` is shared by every prose reader and keeps its #2821 dash-name precedence; only the
 * STATE.md `Phase` field reader (`parseProsePhaseField`) asks this, so a status note after the dash never becomes
 * `current_phase_name`.
 */
function parenNameAfterPhaseId(value) {
    if (!value)
        return null;
    const name = /^\s*(?:Phase\s+)?(?:[A-Z][A-Z0-9_]*-)?\d+[A-Z]?(?:\.\d+)*[ \t]*\(([^)]{1,200})\)/i.exec(String(value))?.[1]?.trim();
    if (name === undefined || !/^[A-Za-z]/.test(name) || /^v\d/i.test(name))
        return null;
    return STATUSY_TAIL_RE.test(name) || isPlannedPhaseStatusPhrase(name) ? null : name;
}
function parsePhaseFromProse(value, convention) {
  if (!value)
    return { phase: null, name: null };
  // Coerce defensively so a non-string caller cannot throw on this canonical
  // surface (mirrors the sibling #2121 functions' String(...) handling).
  const str = String(value);
  const phaseMatch = str.match(convention === 'milestone-prefixed' ? PHASE_PROSE_MILESTONE_PREFIXED_RE : PHASE_PROSE_RE);
  // The name-extraction quantifiers are length-bounded so a crafted long
  // unterminated run (many `(` or `—`) in an untrusted STATE.md field value
  // cannot drive O(n^2) regex backtracking (CPU-exhaustion DoS). A real phase
  // name is far shorter than the cap.
  const parenName = str.match(/\(([^)]{1,200})\)/);
  // #2736 (the #1695 AC #3 residual): status-keyword-aware precedence. The
  // first-party writer shapes are `N — Name (aside)` (completePhaseCore),
  // `N (Name) — EXECUTING` (beginPhaseCore), `N — COMPLETE`, and the
  // gsd2-import `N (slug) — Milestone: Title`. A blind paren-first read
  // harvests the aside as the name on the first shape; a blind dash-first
  // read harvests the status keyword on the others. Prefer the em-dash name
  // when it is a genuine name, else fall back to the parenthetical. Still
  // lossy for names that themselves contain a parenthetical — transitions
  // that hold the exact name bypass this parser entirely via the
  // syncStateFrontmatter authoritative override.
  //
  // The em-dash separator is searched on a paren-stripped copy, so an em-dash
  // INSIDE a parenthetical name (`16 (Native — Global Hotkey) — EXECUTING`)
  // can never be mistaken for the name separator.
  const strNoParens = str.replace(/\([^)\n]{0,200}\)/g, ' ');
  const dashName = strNoParens.match(/—\s*([^(\n]{1,200}?)\s*$/);
  // The precedence-decision vocabulary is deliberately broader than the final
  // name-nulling filter below: a dash tail that merely LOOKS like a status
  // annotation should lose to a parenthetical name, without changing which
  // extracted names are nulled (that set is the long-standing three plus the
  // planned-phase writer's own `READY TO EXECUTE`, #5369: with no parenthetical
  // name to prefer it was otherwise harvested as the phase name).
  const STATUS_WORD_RE = /^(?:complete|executing|not started)$/i;
  const dashRaw = dashName?.[1]?.trim() ?? null;
  const dashIsName = dashRaw !== null && dashRaw.length > 0
    && !STATUSY_TAIL_RE.test(dashRaw)
    && !/^milestone\s*:/i.test(dashRaw)
    // A lone ALL-CAPS token after the dash reads as a status marker whenever a
    // parenthetical name exists to prefer (the beginPhase writer's systematic
    // `(Name) — STATUS` shape); with no parenthetical it stays the best guess.
    && !(parenName && /^[A-Z][A-Z0-9_-]*$/.test(dashRaw));
  const rawName = dashIsName ? dashRaw : (parenName?.[1] ?? dashRaw ?? null);
  const name = rawName && !STATUS_WORD_RE.test(rawName.trim()) && !isPlannedPhaseStatusPhrase(rawName)
    ? rawName.trim()
    : null;
  return {
    phase: phaseMatch ? phaseMatch[1] : null,
    name,
  };
}

// ── MIRROR: gsd-core state.cjs parseProsePhaseField — the Phase FIELD reader ───
// Mirrored 2026-12-12 against gsd-core 1.25.0. THIS IS NOT A DELEGATION ANY MORE.
// Through 1.24.0 state.cjs's wrapper was the one line
// `return parsePhaseFromProse(value, convention, directoryContext);`, so the hook
// called the parser mirror directly. 1.25.0 (#6506, PR #7125) gives the wrapper a
// rung of its own: a parenthetical attached DIRECTLY to the phase id
// (`N (Name) — …`) is the name whenever the parser found a phase, whatever follows
// the dash. The canonical parser is unchanged (probe §4a stays green), so only a
// reader of the WRITE SEAM could see this — the §4h oracle did, 8 diverge of 55.
// The wrapper is unexported upstream; probe §4e pins its two-line body, §4a' runs
// parenNameAfterPhaseId against the exported original, and §4h runs the whole
// composition through syncStateFrontmatter. `directoryContext` is not threaded:
// it is read only under `phaseNaming: 'custom'`, which this hook does not mirror
// (see the parsePhaseFromProse block above).
function parseProsePhaseField(value, convention) {
  const parsed = parsePhaseFromProse(value, convention);
  // #6506: `01.1 (Hotfix pass) — not planned yet`: the parenthetical on the id is the name, the prose after the dash a note.
  const parenName = parenNameAfterPhaseId(value);
  return parenName !== null && parsed.phase !== null ? { phase: parsed.phase, name: parenName } : parsed;
}

// ── MIRROR: gsd-core escapeRegex (pattern.cjs) — BEHAVIOURALLY EQUAL ──────────
// Upstream's sole owner of regex escaping moved to pattern.cjs (#3212) and now
// prefers the built-in RegExp.escape when the runtime has it (Node 24+, #3498),
// falling back to escapeMetachars. This body IS that fallback, byte for byte.
// The two SPELL the escape differently (RegExp.escape writes `P` as `\x50`, a
// space as `\x20`) but compile to regexes that match the same text, which is
// all a field-name pattern consumes. Re-verified against gsd-core 1.20.0,
// 2026-11-03; probe §4b exercises it through the regex-special field-name row.
function escapeRegex(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

// ── MIRROR: gsd-core stateExtractField + its table scanner — VERBATIM ─────────
// Re-mirrored 2026-11-03 against gsd-core 1.20.0. Sources, by symbol:
//   splitTableRow                    @ markdown-table.cjs (a leaf: no imports)
//   isTableSeparatorRow, countLeading, canonicalizeCharForCaselessCompare,
//   canonicalizeForCaselessCompare, fieldNameMatchesRawCell, locateFieldRow,
//   stateExtractField                @ state-document.cjs
// VERBATIM except the module qualifiers (`(0, markdown_table_cjs_1.splitTableRow)`
// → `splitTableRow`, `(0, pattern_cjs_1.escapeRegex)` → `escapeRegex`).
//
// THIS MIRROR WAS STALE FOR SIX RELEASES. Its comment claimed "unchanged since
// 1.7.0" while upstream changed both outer rungs:
//   - BOLD rung, since v1.14.0: line-anchored (`^[ \t]*\*\*Field:\*\*`, flags
//     `im`). The old unanchored `i` form matched `**Phase:**` ANYWHERE on a line,
//     so a prose mention (`Note: see **Phase:** 9 …`), a list bullet
//     (`- **Phase:** …`) or a blockquote read as the Phase field to the lint but
//     not to gsd-core. Measured against the live write seam: a FALSE WARN (upstream
//     harvests nothing), a MISSED WARN (the mid-line mention carries the curated
//     name while a later `Phase:` line clobbers it), and a warn naming the wrong
//     value. Probe §1e pins all three.
//   - TABLE rung: the whole-document `tableRowPattern` regex was replaced by
//     locateFieldRow, a line scanner. `tableRowPattern` exists in no 1.20.0 module.
//     The scanner splits lines on \r\n, \r and \n only, so it disagrees with the
//     old `m`-flag regex on a lone \r inside a value cell and on U+2028/U+2029
//     around a row. Probe §4b carries those rows.
// Mirrored whole rather than approximated (steer, 2026-11-02): the closure is six
// leaf functions plus splitTableRow, and a regex that merely agreed on a corpus
// would be exactly the false green this re-mirror exists to close.
//
// What changed in gsd-core 1.10.0 (#2956) is the SCOPE callers hand this for
// `Phase`: the `## Current Position` section, not the whole body. See
// matchCurrentPositionSection below; the scoping lives at the CALL SITE in
// lintStateMd.
/**
 * Split one GFM table row line into trimmed cell strings.
 * Strips one leading and one trailing `|`, splits on unescaped `|`, trims
 * each cell, and unescapes `\\` back to `\` and `\|` back to `|` (the exact
 * reverse of `escapeCell`'s `\`->`\\` then `|`->`\|` order below), so cell
 * values round-trip exactly — including literal backslashes.
 */
function splitTableRow(line) {
    let stripped = line.trim();
    if (stripped.startsWith('|'))
        stripped = stripped.slice(1);
    if (stripped.endsWith('|'))
        stripped = stripped.slice(0, -1);
    return stripped.split(/(?<!\\)\|/).map((cell) => cell.trim().replace(/\\([\\|])/g, '$1'));
}
/**
 * Return true if a pipe-table row's first cell is a separator cell (`---`
 * variants) rather than a field name.  Prevents the separator row
 * `| --- | --- |` from being treated as a field named "---".
 */
function isTableSeparatorRow(firstCell) {
    // A separator cell contains only dashes, colons (alignment hints), and whitespace.
    return /^[\s\-:]+$/.test(firstCell.trim());
}
function countLeading(str) {
    const match = /^[ \t]*/.exec(str);
    return match ? match[0].length : 0;
}
/**
 * Canonicalize one UTF-16 code unit per the ECMAScript non-unicode
 * `Canonicalize` abstract operation, which governs how a case-insensitive
 * (`/i`, no `u` flag) RegExp compares characters: take `ch.toUpperCase()`.
 * The uppercasing is REJECTED (the original character is kept as-is) in
 * either of two cases: (1) `ch.toUpperCase()` does not produce exactly one
 * character (e.g. "ß" -> "SS" — a multi-character case-fold can never be a
 * per-character regex match, so Canonicalize leaves it alone), or (2) it
 * produces exactly one character but the original character's code point is
 * >= 128 while the uppercased character's code point is < 128 (this is what
 * stops a non-ASCII character from folding onto an ASCII one under `/i` —
 * e.g. KELVIN SIGN U+212A uppercases to ASCII "K" (U+004B), so this rule
 * rejects the fold and keeps U+212A, meaning `/k/i`/`/K/i` do NOT match
 * U+212A). Otherwise, the uppercased character is used. Plain
 * `.toLowerCase()`/`.toUpperCase()` folds both of these cases, which is
 * exactly why they diverge from real regex `/i` semantics.
 */
function canonicalizeCharForCaselessCompare(ch) {
    const upper = ch.toUpperCase();
    if (upper.length !== 1) {
        return ch;
    }
    if (ch.charCodeAt(0) >= 128 && upper.charCodeAt(0) < 128) {
        return ch;
    }
    return upper;
}
/**
 * Canonicalize a whole string, one UTF-16 code unit at a time, per the
 * ECMAScript non-unicode `Canonicalize` rule (see
 * canonicalizeCharForCaselessCompare) so that two strings compare equal
 * under this function iff a non-`u`-flag `/i` RegExp would treat them as
 * the same literal text. This is the correct replacement for
 * `.toLowerCase()` when replicating a non-`u` `/i` regex: `.toLowerCase()`
 * folds some non-ASCII characters (e.g. KELVIN SIGN U+212A) onto their
 * ASCII counterparts, which real `/i` regex semantics do not. Iteration is
 * by UTF-16 code unit (not code point) to match how a non-`u` regex engine
 * itself operates on surrogate halves individually.
 */
function canonicalizeForCaselessCompare(str) {
    let result = '';
    for (let i = 0; i < str.length; i++) {
        result += canonicalizeCharForCaselessCompare(str[i]);
    }
    return result;
}
/**
 * Return true when the caller's raw (untrimmed) `fieldName` may be considered
 * to match a row's raw (untrimmed) field cell text. Faithfully replicates the
 * backtracking of the regex this function replaced: `^(\|[ \t]*)(FieldName)
 * ([ \t]*\|...)`. Group 1 (`\|[ \t]*`, greedy but backtrackable) can hand any
 * PREFIX of the cell's leading `[ \t]` run over to group 2 (the literal,
 * case-insensitive `fieldName` text) — so `fieldName` is tried at every offset
 * `j` from 0 up to the length of that leading run. For a given `j` to be a
 * genuine match, two things must hold: `rawCell.slice(j, j + fieldName.length)`
 * must equal `fieldName` case-insensitively (group 2), AND everything left
 * over after it — `rawCell.slice(j + fieldName.length)` — must be entirely
 * `[ \t]` characters, because group 3 (`[ \t]*\|`) must consume that leftover
 * as whitespace before it can reach the delimiter pipe.
 *
 * A simple count-of-leading/trailing-whitespace comparison is NOT equivalent:
 * it ignores that group 2 is a literal-character match, not a whitespace-
 * class match, so it can produce false positives whenever `fieldName`'s own
 * padding is a different run of `[ \t]` characters than the cell's (e.g.
 * `fieldName` padded with spaces against a cell padded with tabs) — caught by
 * differential fuzzing against the regex this replaces.
 *
 * The case-insensitive comparison itself is done via
 * canonicalizeForCaselessCompare, NOT `.toLowerCase()`: the replaced regex
 * used `/i` WITHOUT the `u` flag, whose case-folding is the ECMAScript
 * non-unicode `Canonicalize` operation. `.toLowerCase()` folds some non-ASCII
 * characters onto ASCII ones (e.g. KELVIN SIGN U+212A -> "k") that `/i`
 * (no `u`) does NOT fold, so `.toLowerCase()` alone would NOT faithfully
 * replicate the old regex's semantics; canonicalizeForCaselessCompare does.
 */
function fieldNameMatchesRawCell(fieldName, rawCell) {
    const n = fieldName.length;
    const cellLength = rawCell.length;
    if (n > cellLength)
        return false;
    const leadingRun = countLeading(rawCell);
    const maxOffset = Math.min(leadingRun, cellLength - n);
    const canonicalFieldName = canonicalizeForCaselessCompare(fieldName);
    for (let j = 0; j <= maxOffset; j++) {
        if (canonicalizeForCaselessCompare(rawCell.slice(j, j + n)) !== canonicalFieldName)
            continue;
        if (/^[ \t]*$/.test(rawCell.slice(j + n)))
            return true;
    }
    return false;
}
/**
 * Locate the value cell of a pipe-table row `| FieldName | value |` for the
 * given field name, by scanning `content` line by line (no whole-document
 * regex). Only a strict two-column row (exactly 3 `|` chars, starting the
 * line, ending the line after trailing space/tab is stripped) is considered;
 * this is what makes a 3-column row or an unescaped-pipe-bearing value cell
 * fail to match, mirroring the previous regex's behaviour. Separator rows
 * (`| --- | --- |`) are skipped, not matched. The match is case-insensitive.
 * A line terminator is `\r\n`, a lone `\r`, or a lone `\n` — matching the `m`
 * flag semantics of the regex this function replaced. Returns the byte range
 * of the value cell (after trimming surrounding space/tab) so the caller can
 * splice it directly.
 */
function locateFieldRow(content, fieldName) {
    let lineStart = 0;
    while (lineStart <= content.length) {
        // A line terminator is `\r\n`, a lone `\r`, or a lone `\n` (JS treats a
        // bare `\r` as a line terminator too — the regex this replaced used the
        // `m` flag, which honors all three). Scan for whichever of `\r`/`\n`
        // occurs first; if it's `\r` immediately followed by `\n`, the terminator
        // is 2 chars wide, otherwise 1.
        let terminatorIndex = -1;
        let terminatorLength = 0;
        for (let i = lineStart; i < content.length; i++) {
            const ch = content[i];
            if (ch === '\n') {
                terminatorIndex = i;
                terminatorLength = 1;
                break;
            }
            if (ch === '\r') {
                terminatorIndex = i;
                terminatorLength = content[i + 1] === '\n' ? 2 : 1;
                break;
            }
        }
        const lineEnd = terminatorIndex === -1 ? content.length : terminatorIndex;
        const line = content.slice(lineStart, lineEnd);
        if (line.startsWith('|')) {
            const pipeCount = (line.match(/\|/g) || []).length;
            const trimmedEnd = line.replace(/[ \t]+$/, '');
            if (pipeCount === 3 && trimmedEnd.endsWith('|')) {
                const cells = splitTableRow(line);
                if (cells.length === 2 && !isTableSeparatorRow(cells[0])) {
                    // Line has exactly 3 pipes (enforced above): opening pipe, the
                    // field/value separator pipe, and the row-closing pipe.
                    const fieldValueSeparatorPipe = line.indexOf('|', line.indexOf('|') + 1);
                    const rawCell = line.slice(1, fieldValueSeparatorPipe);
                    if (fieldNameMatchesRawCell(fieldName, rawCell)) {
                        const rowClosingPipe = line.indexOf('|', fieldValueSeparatorPipe + 1);
                        let valueStart = lineStart + fieldValueSeparatorPipe + 1;
                        while (content[valueStart] === ' ' || content[valueStart] === '\t')
                            valueStart++;
                        let valueEnd = lineStart + rowClosingPipe;
                        while (valueEnd - 1 >= valueStart && (content[valueEnd - 1] === ' ' || content[valueEnd - 1] === '\t'))
                            valueEnd--;
                        return { valueStart, valueEnd, rawValue: content.slice(valueStart, valueEnd) };
                    }
                }
            }
        }
        if (terminatorIndex === -1)
            break;
        lineStart = terminatorIndex + terminatorLength;
    }
    return null;
}
function stateExtractField(content, fieldName) {
    const escaped = escapeRegex(fieldName);
    // Bold line-start format: **FieldName:** value. Leading same-line whitespace
    // matches the writer's established indented-field tolerance.
    const boldPattern = new RegExp(`^[ \\t]*\\*\\*${escaped}:\\*\\*[ \\t]*(.+)`, 'im');
    const boldMatch = content.match(boldPattern);
    if (boldMatch)
        return boldMatch[1].trim();
    // Plain line-start format: FieldName: value
    const plainPattern = new RegExp(`^${escaped}:[ \\t]*(.+)`, 'im');
    const plainMatch = content.match(plainPattern);
    if (plainMatch)
        return plainMatch[1].trim();
    // Pipe-table format: | FieldName | value |
    // (Separator rows such as `| --- | --- |` are excluded.)
    const hit = locateFieldRow(content, fieldName);
    if (hit)
        return hit.rawValue.trim();
    return null;
}

// ── MIRROR: gsd-core locateFrontmatterFence (frontmatter-fence.cjs) — VERBATIM ─
// gsd-core 1.16.0's single owner of fence location (ADR-5057 one-owner rule).
// Audited 2026-11-03 against 1.20.0: textually identical, both regexes included.
// Upstream it is a genuine leaf — zero imports — so it mirrors whole, options and
// lenient closer included, rather than only the branches this lint reaches.
/** A closing fence is a WHOLE line: three dashes, then only spaces or tabs. */
const CLOSING_FENCE_LINE = /^---[ \t]*$/;
/** The lenient closer: four or more dashes; closes only when no exact closer follows. */
const LENIENT_CLOSING_FENCE_LINE = /^-{4,}[ \t]*$/;
function locateFrontmatterFence(text, options = {}) {
    if (typeof text !== 'string') {
        throw new TypeError(`locateFrontmatterFence: expected a string, got ${typeof text}`);
    }
    const bom = text.charCodeAt(0) === 0xfeff ? String.fromCharCode(0xfeff) : '';
    const openingEolAt = (at) => {
        if (text.startsWith('---\r\n', at))
            return '\r\n';
        if (text.startsWith('---\n', at))
            return '\n';
        return null;
    };
    let start = bom.length;
    let found = openingEolAt(start);
    if (found === null && options.allowPreamble === true) {
        for (let newline = text.indexOf('\n', start); newline !== -1; newline = text.indexOf('\n', newline + 1)) {
            found = openingEolAt(newline + 1);
            if (found !== null) {
                start = newline + 1;
                break;
            }
        }
    }
    if (found === null)
        return null;
    const eol = found;
    const openEnd = start + 3 + eol.length;
    const closedAt = (lineStart, lineEnd) => {
        let bodyEnd = openEnd;
        if (lineStart > openEnd) {
            // Back over the line ending that ends the last content line.
            bodyEnd = lineStart - 1;
            if (bodyEnd > openEnd && text[bodyEnd - 1] === '\r')
                bodyEnd -= 1;
        }
        return { bom, eol, openEnd, closed: true, closingStart: lineStart, closingFenceEnd: lineEnd, bodyEnd };
    };
    let lenient = null;
    let lineStart = openEnd;
    while (lineStart <= text.length) {
        const newline = text.indexOf('\n', lineStart);
        const lineEnd = newline === -1 ? text.length : newline > lineStart && text[newline - 1] === '\r' ? newline - 1 : newline;
        const line = text.slice(lineStart, lineEnd);
        if (CLOSING_FENCE_LINE.test(line))
            return closedAt(lineStart, lineEnd);
        if (lenient === null && LENIENT_CLOSING_FENCE_LINE.test(line))
            lenient = [lineStart, lineEnd];
        if (newline === -1)
            break;
        lineStart = newline + 1;
    }
    if (lenient !== null)
        return closedAt(lenient[0], lenient[1]);
    return { bom, eol, openEnd, closed: false, closingStart: -1, closingFenceEnd: -1, bodyEnd: text.length };
}

// ── MIRROR: gsd-core stripFrontmatter (frontmatter.cjs, 1.16.0) — VERBATIM ─────
// Audited 2026-11-03 against 1.20.0: textually identical.
// Rebuilt in 1.16.0 on locateFrontmatterFence. The 1.15.0 form was a regex loop
// (`/^\s*---\r?\n[\s\S]*?\r?\n---\s*/`) that needed a newline before the closing
// fence, so an empty `---\n---\n` block never stripped. Leading whitespace goes
// only when a CLOSED block follows it; `opts.once` stops after one block.
function stripFrontmatter(content, opts = {}) {
    let result = content;
    const unindented = content.replace(/^\s+/, '');
    if (unindented !== content && locateFrontmatterFence(unindented)?.closed)
        result = unindented;
    for (;;) {
        const fence = locateFrontmatterFence(result);
        if (!fence || !fence.closed)
            break;
        result = result.slice(fence.closingFenceEnd).replace(/^\s*/, '');
        if (opts.once)
            break;
    }
    return result;
}

// ── MIRROR: gsd-core section scoping (#2956, gsd-core 1.10.0) — VERBATIM ───────
// Audited 2026-11-03 against gsd-core 1.20.0: stripFencedCode, tokenizeHeadings
// and collectSection are textually identical to markdown-sectionizer.cjs; the
// scoper's body moved to state-document.cjs (see matchCurrentPositionSection).
// 1.10.0 stopped reading `Phase:` from the whole STATE.md body and scoped it to
// the `## Current Position` section, at BOTH seams:
//   buildStateFrontmatter — the WRITE seam, and the ONLY one this lint mirrors
//   resolveStatePhase     — the READ seam (called by cmdStateSnapshot and
//                           cmdStateValidate; it lived inline in cmdStateSnapshot
//                           until gsd-core 1.11.0 / #3208 extracted it)
// Both still spell the scope `matchCurrentPositionSection(<body>) ?? <body>`, so
// one mirrored scoper serves both — but they no longer share a CALL shape, and
// more importantly they no longer share a PRECEDENCE. resolveStatePhase reads
// frontmatter FIRST (`current_phase` / `current_phase_name`), falling through to
// the scoped prose only when frontmatter is absent; buildStateFrontmatter reads
// the body ONLY, because frontmatter is its output. This lint mirrors the WRITE
// seam deliberately and must keep doing so: a lint that followed the read seam's
// ladder would compare `current_phase_name` against itself, always agree, and
// never warn. The precedence split is also WHY the lint still earns its keep —
// a body/frontmatter disagreement is invisible to every read until the next
// frontmatter rebuild flips it. Do not "re-sync" this to the read seam.
// gsd-core also carries a THIRD scoped `Phase` read, resolveCurrentPhaseId
// (#3208), which is strict (no `?? body` fallback) because its callers persist
// durable records. It is not a seam this lint mirrors; state.cjs documents the
// divergence as deliberate.
//
// Without the scope the lint reads a historical `Phase:` line out of an archive
// section and fails in one of two directions:
//   FALSE WARN — archive phase number happens to equal current_phase but carries
//                an older name: the lint reports a clobber that cannot happen.
//   BLIND      — archive phase differs from current_phase: Gate 1's alignment
//                check suppresses, and the real Current Position line is never
//                examined. Silent, and indistinguishable from a clean pass.
//
// collectSection + tokenizeHeadings + stripFencedCode are copied VERBATIM from
// markdown-sectionizer.cjs (a pure, dependency-free seam — zero require()s).
// stripFencedCode is unreachable on this hook's only call path:
// matchCurrentPositionSection passes {levelBounded:true}, leaving collectSection's
// `stripFences` default false. It is mirrored anyway because collectSection's
// verbatim body references it — omitting it would leave a latent ReferenceError
// for any future caller. Do NOT "simplify" the three into a regex heading scan:
// one that disagrees on fenced-code headings or ATX closing hashes reintroduces
// precisely the divergence class this lint exists to warn about.

function stripFencedCode(content) {
    if (typeof content !== 'string') {
        return { text: '', unterminatedFence: false };
    }
    const lines = content.split('\n');
    const kept = [];
    let openFence = null;
    // Matches: optional indent (≤3 spaces per CommonMark), fence run, optional info string
    const delimRe = /^( {0,3})(`{3,}|~{3,})(.*)$/;
    for (const rawLine of lines) {
        // Strip trailing \r for delimiter matching (CRLF safety)
        const line = rawLine.replace(/\r$/, '');
        const m = delimRe.exec(line);
        if (m) {
            const char = m[2][0];
            const len = m[2].length;
            const trailing = m[3];
            if (openFence === null) {
                // CommonMark §4.5: backtick fence info string must not contain a backtick.
                // If it does, this line is NOT a valid fence opener (treat as ordinary content).
                if (char === '`' && trailing.includes('`')) {
                    kept.push(rawLine);
                    continue;
                }
                // Opening delimiter — record fence state, drop this line
                openFence = { char, len };
            }
            else if (char === openFence.char && len >= openFence.len && /^\s*$/.test(trailing)) {
                // Closing delimiter (same char, sufficient length, no trailing content) — close and drop
                openFence = null;
            }
            // else: mismatched delimiter inside fence — treat as content, still drop (it's a fence line)
            continue; // all delimiter lines are dropped
        }
        if (openFence === null) {
            kept.push(rawLine); // non-fence content: keep as-is (preserve original \r if any)
        }
        // Lines inside a fence are silently dropped
    }
    return { text: kept.join('\n'), unterminatedFence: openFence !== null };
}

function tokenizeHeadings(content) {
    if (typeof content !== 'string' || content.length === 0)
        return [];
    // Strip fences first so headings inside code blocks are ignored.
    // We need the original line positions, so we map stripped-text line numbers
    // back to original by tracking which original lines survived stripping.
    const originalLines = content.split('\n');
    const tokens = [];
    // We re-run the fence state machine to know which lines are "kept", so we
    // can map line index in original to whether it survived.
    const delimRe = /^( {0,3})(`{3,}|~{3,})(.*)$/;
    let openFence = null;
    // Accumulate character offset as we iterate lines
    let charOffset = 0;
    for (let i = 0; i < originalLines.length; i++) {
        const rawLine = originalLines[i];
        const line = rawLine.replace(/\r$/, '');
        const dm = delimRe.exec(line);
        if (dm) {
            const char = dm[2][0];
            const len = dm[2].length;
            const trailing = dm[3];
            if (openFence === null) {
                // CommonMark §4.5: backtick fence info string must not contain a backtick.
                if (char === '`' && trailing.includes('`')) {
                    // Not a valid fence opener — check for heading on this line (will fall through)
                }
                else {
                    openFence = { char, len };
                    charOffset += rawLine.length + 1;
                    continue;
                }
            }
            else if (char === openFence.char && len >= openFence.len && /^\s*$/.test(trailing)) {
                openFence = null;
                charOffset += rawLine.length + 1;
                continue;
            }
            else {
                // Mismatched/invalid delimiter inside fence — treat as content (still inside fence), skip heading check
                charOffset += rawLine.length + 1;
                continue;
            }
        }
        if (openFence === null) {
            // This line is outside any fence — check for ATX heading.
            // CommonMark: ≤3 leading spaces, then 1–6 `#`, then either EOF (empty heading)
            // or at least one space/tab followed by optional text, with optional closing `#` sequence.
            const headingMatch = /^( {0,3})(#{1,6})([ \t]+.*|[ \t]*)?$/.exec(line);
            if (headingMatch) {
                const hashes = headingMatch[2];
                const rest = headingMatch[3] ?? '';
                // Strip optional closing `#` sequence: trailing whitespace + one or more `#` + optional whitespace
                const rawText = rest.replace(/^[ \t]+/, '').replace(/[ \t]+#+[ \t]*$/, '').replace(/^#+[ \t]*$/, '');
                tokens.push({
                    level: hashes.length,
                    text: rawText.trim(),
                    line: i + 1, // 1-based
                    offset: charOffset,
                });
            }
        }
        charOffset += rawLine.length + 1;
    }
    return tokens;
}

function collectSection(content, headingPredicate, opts = {}) {
    if (typeof content !== 'string' || content.length === 0)
        return null;
    const { levelBounded = true, stopAtLevel, stripFences = false } = opts;
    const headings = tokenizeHeadings(content);
    const targetIdx = headings.findIndex(headingPredicate);
    if (targetIdx === -1)
        return null;
    const target = headings[targetIdx];
    const lines = content.split('\n');
    // Determine which headings act as stops after the target
    const bodyStartLine = target.line + 1; // 1-based, first line of body
    let bodyEndLine = lines.length + 1; // 1-based, exclusive (default: EOF+1)
    for (let j = targetIdx + 1; j < headings.length; j++) {
        const next = headings[j];
        let isStop;
        if (stopAtLevel !== undefined) {
            // stopAtLevel: stop at the next heading whose level <= stopAtLevel
            isStop = next.level <= stopAtLevel;
        }
        else {
            isStop = levelBounded ? next.level <= target.level : true;
        }
        if (isStop) {
            bodyEndLine = next.line; // stop before this line (1-based)
            break;
        }
    }
    // Compute character offsets for bodyStart.
    // lineOffsets[i] = character offset of line (i+1) in content (1-based).
    const lineOffsets = new Array(lines.length);
    let acc = 0;
    for (let i = 0; i < lines.length; i++) {
        lineOffsets[i] = acc;
        acc += lines[i].length + 1; // +1 for the '\n' separator
    }
    const eofOffset = acc; // byte offset past the last line
    // bodyStart: character offset of first line of body (bodyStartLine is 1-based)
    const bodyStartOffset = bodyStartLine <= lines.length ? lineOffsets[bodyStartLine - 1] : eofOffset;
    // Slice body lines (0-based array: bodyStartLine-1 to bodyEndLine-2 inclusive)
    const bodyRaw = lines.slice(bodyStartLine - 1, bodyEndLine - 1).join('\n').trimEnd();
    const body = stripFences ? stripFencedCode(bodyRaw).text : bodyRaw;
    // INVARIANT: content.slice(bodyStart, bodyEnd) === body
    // bodyEnd is derived from body.length so that replaceSection(content, section, section.body) === content.
    return { heading: target, body, bodyStart: bodyStartOffset, bodyEnd: bodyStartOffset + body.length };
}

// matchCurrentPositionSection — VERBATIM body of stateCurrentPositionSlice
// (state-document.cjs), except the module qualifier on collectSection, which
// cannot survive extraction into a standalone file (same adaptation the other
// mirrors make). In gsd-core 1.20.0 state.cjs's matchCurrentPositionSection is a
// one-line delegation to that function, so the body lives there now; the name is
// kept because it is the one every write-seam call site spells. Probe §4f
// differentials it against the exported stateCurrentPositionSlice itself.
function matchCurrentPositionSection(body) {
    const isCurrentPosition = (h) => (h.level === 2 || h.level === 3) && h.text.trim().toLowerCase() === 'current position';
    const section = collectSection(body, isCurrentPosition, { levelBounded: true });
    return section ? section.body : null;
}

// ── Minimal frontmatter scalar reader ─────────────────────────────────────────
// NOT a verbatim mirror. As of gsd-core 1.16.0, extractFrontmatter (frontmatter.cjs)
// locates the block via frontmatterRegion → locateFrontmatterFence and parses it
// with vendored js-yaml (parseGuardedYamlRegion). We need two top-level scalars,
// so only the FENCE is mirrored (the locator above); inside it this reads
// top-level `key: value` lines and strips one leading/trailing quote
// (`value.replace(/^["']|["']$/g, '')`). It does no YAML, so YAML-semantic shapes
// still differ by design — e.g. a `--- x` line inside the block makes js-yaml
// fail (upstream reads nothing) while this still reads the key. The probe's §4d
// differential is normalized for exactly that reason.
function extractFrontmatterScalar(content, key) {
  // WHERE the block is comes from the mirrored locator — the same region upstream's
  // frontmatterRegion hands its YAML parser (openEnd..bodyEnd, closed blocks only),
  // so BOM, whole-line closer and lenient `----` closer agree by construction.
  const fence = locateFrontmatterFence(content);
  if (!fence || !fence.closed)
    return null;
  const yaml = content.slice(fence.openEnd, fence.bodyEnd);
  for (const line of yaml.split(/\r?\n/)) {
    // top-level keys only (no leading indent) — current_phase / current_phase_name
    // are always top-level scalars.
    const m = line.match(/^([a-zA-Z0-9_-]+):\s*(.*)$/);
    if (m && m[1] === key) {
      const raw = m[2].trim();
      if (raw === '' || raw === '[')
        return null;
      return raw.replace(/^["']|["']$/g, '');
    }
  }
  return null;
}

// ── Phase-number normalization + alignment ────────────────────────────────────
// Normalize both sides through the SAME anchored token regex gsd-core uses for
// prose AND frontmatter phase values (state.cjs's syncStateFrontmatter runs
// frontmatter `Current Phase` raws through parsePhaseFromProse too), so `XR-32` → `32`,
// `03.1` → `03.1` — and junk like `Milestone v1.4` → null (no longer `1.4`),
// which lands on Gate 1's suppress side, matching gsd-core's own #905 guard.
function normalizePhaseToken(value) {
  if (value == null)
    return null;
  const m = String(value).match(/^\s*(?:Phase\s+)?(?:[A-Z][A-Z0-9_]*-)?(\d+[A-Z]?(?:\.\d+)*)\b/i);
  return m ? m[1] : null;
}

function phasesAligned(a, b) {
  if (a == null || b == null)
    return false;
  if (a === b)
    return true;
  // leading-zero / number-vs-string tolerance for pure-integer phases (5 == 05)
  if (/^\d+$/.test(a) && /^\d+$/.test(b))
    return Number(a) === Number(b);
  return false;
}

// YAML null literals — a frontmatter name of `null` / `~` / empty means "no
// curated name", so there is nothing for a rebuild to clobber → stay silent.
function isPresentName(name) {
  if (name == null)
    return false;
  const t = name.trim();
  return t !== '' && !/^(?:null|~)$/i.test(t);
}

// ── Dash phase ids are EXCLUDED (operator ruling 2026-10-30) ─────────────────
// gsd-core's `milestone-prefixed` convention (#5626) writes phase ids like `3-01`.
// This lint mirrors the write seam's DEFAULT convention, whose phase token is
// dotted-only, and normalizePhaseToken keeps only the leading integer — so `3-01`
// and `3-02` both read as phase `3`, and a legitimate move from one to the next
// would pass Gate 1 as "aligned" and false-warn. Full support would mean resolving
// phase_id_convention per project (a hand copy of resolvePhaseIdConvention, with
// its workstream fallback) and teaching the normaliser, the alignment check and
// the advisory the whole id; no sibling project sets the key (0 of 24 configs, 0
// of 22 STATE.md Phase lines carry such an id, measured 2026-10-30). So the lint
// goes SILENT whenever any phase id it reads carries a `-NN` segment — missed
// warnings on such a project, never false ones. Re-open if a project adopts the
// convention. Exported so probe §4h can encode the same deliberate divergence.
function carriesDashPhaseId(content) {
  if (!content)
    return false;
  const body = stripFrontmatter(content);
  const scope = matchCurrentPositionSection(body) ?? body;
  return [
    extractFrontmatterScalar(content, 'current_phase'),
    stateExtractField(body, 'Current Phase'),
    stateExtractField(scope, 'Phase'),
  ].some((raw) => {
    const id = parseProsePhaseField(raw, 'milestone-prefixed').phase;
    return id !== null && id.includes('-');
  });
}

// ── Core lint ─────────────────────────────────────────────────────────────────
// Returns { shouldWarn, harvested, curated, phase } — shouldWarn true ONLY for a
// genuine first-paren-≠-current_phase_name mismatch at aligned phase numbers.
function lintStateMd(content) {
  const result = { shouldWarn: false, harvested: null, curated: null, phase: null };
  if (!content)
    return result;

  const body = stripFrontmatter(content);
  // #2956 (gsd-core 1.10.0): scope `Phase` to ## Current Position, falling back
  // to the whole body when no such section exists — byte-for-byte the policy at
  // gsd-core's write seam (buildStateFrontmatter). Reading the
  // whole body here is what made this lint disagree with the harvest it warns
  // about; see the mirror block above for the two failure directions.
  const currentPositionScope = matchCurrentPositionSection(body) ?? body;
  const prose = parseProsePhaseField(stateExtractField(currentPositionScope, 'Phase'));
  const fmPhase = normalizePhaseToken(extractFrontmatterScalar(content, 'current_phase'));
  const fmNameRaw = extractFrontmatterScalar(content, 'current_phase_name');

  // THE WRITE-SEAM LADDER — mirrored whole, including its SCOPE ASYMMETRY.
  // buildStateFrontmatter resolves BOTH values through a two-rung ladder whose
  // first rung is a whole-BODY field and whose second is the SCOPED prose line:
  //     currentPhase     = stateExtractField(bodyContent, 'Current Phase')      ?? prosePhase.phase
  //     currentPhaseName = stateExtractField(bodyContent, 'Current Phase Name') ?? prosePhase.name
  // Do NOT scope the field rungs to ## Current Position — upstream reads them
  // from the whole body, and only the prose `Phase:` line is section-scoped.
  //
  // Mirroring only the prose rung (the shape shipped 2026-06-25 through
  // 2026-08-19) left the lint wrong in BOTH directions, and the phase rung's
  // failure was the BLIND one — verified live against gsd-core 1.11.0:
  //   FALSE NEGATIVE (phase rung): frontmatter current_phase 7, a whole-body
  //     `Current Phase: 7` field, and a scoped `Phase: 9 (Wrong)` line. Upstream
  //     takes the FIELD for the phase (7, aligned) and the PROSE for the name,
  //     writing current_phase_name="Wrong" over the curated value — a real
  //     clobber. The lint compared frontmatter 7 against the PROSE phase 9, read
  //     it as a forward transition, and stayed silent. Silent, and
  //     indistinguishable from a clean pass — the same failure class as the
  //     2026-08-08 section-scope blind.
  //   FALSE POSITIVE (name rung): a whole-body `Current Phase Name:` field that
  //     already matches the curated name. Upstream takes the field and clobbers
  //     nothing; the lint read the prose tail and warned about a clobber that
  //     cannot happen.
  // Probe section 4h differentials this composition against the live exported
  // syncStateFrontmatter, so a future ladder change reds there rather than here.
  const harvestedPhase = normalizePhaseToken(
    stateExtractField(body, 'Current Phase') ?? prose.phase);
  const harvestedName = stateExtractField(body, 'Current Phase Name') ?? prose.name;

  // Gate 1 — phase-number alignment (the load-bearing guard). Both sides must
  // resolve to a phase number and they must align. A forward transition
  // (harvested phase ≠ frontmatter phase) is legitimate → suppress. This is a
  // DELIBERATE divergence from upstream: gsd-core would still rewrite the name
  // there, but a lint that fired on every legitimate transition would be trained
  // away. The alignment side must use the HARVESTED phase, not the prose phase —
  // that substitution is the false-negative fix above.
  if (!harvestedPhase || !fmPhase || !phasesAligned(harvestedPhase, fmPhase))
    return result;
  // Gate 1b — dash phase ids are out of scope (see carriesDashPhaseId).
  if (carriesDashPhaseId(content))
    return result;

  // Gate 2 — a name was actually harvested (reject-guard already applied in
  // parseProsePhaseField), and the frontmatter carries a curated name to clobber.
  // A NULL harvest stays silent even though upstream's bare rebuild
  // (syncStateFrontmatter with no sanctioned fallback) then writes no name at all.
  // Traced 2026-10-30 against 1.19.0, operator-ruled "record and close": every
  // first-party write path keeps the curated name there — writeStateMd's rebuild
  // passes sanctionedPermanentEmptyFallback, which restores an existing
  // current_phase_name when derivation yields none; applyPostSyncPreservation keeps
  // it whenever the write leaves the `Phase:` line unchanged; cmdStatePlannedPhase,
  // the writer of `READY TO EXECUTE`, passes the name in as authoritative. A
  // state-writing path outside those three is untraced, not proven safe.
  if (!harvestedName || !isPresentName(fmNameRaw))
    return result;

  const curated = fmNameRaw.trim();
  if (harvestedName.trim() === curated)
    return result; // names agree — nothing a rebuild would clobber

  result.shouldWarn = true;
  result.harvested = harvestedName.trim();
  result.curated = curated;
  result.phase = fmPhase;
  // For suggestFixLine: a repair is only offered after it is checked against the
  // whole document, and a body field (not the Phase: line) may be what supplied
  // the harvested name.
  result.content = content;
  result.nameFromField = stateExtractField(body, 'Current Phase Name') !== null;
  return result;
}

// Emit a fix the CURRENT parser actually honors, verified per-call rather than
// asserted. The pre-1.9.1 advisory hard-coded "put the name in the FIRST paren";
// #2736 inverted the precedence and that shape became the hazard it was meant to
// cure, so the wrong advice outlived the correct parser by a whole release. No
// fixed string is safe here: which shape round-trips depends on the curated name
// itself (a name that reads as status vocabulary — `Planning`, `DONE` — loses the
// em-dash branch and needs the parenthetical form instead). So propose, run the
// real parser over the proposal, and only suggest what survives.
//
// WHEN NO PHASE LINE CAN CARRY THE NAME (2026-10-30). The fallback used to blame
// gsd-core's reserved status vocabulary for every such name and say "rename the
// phase". That cause is one of three: a parenthetical anywhere in the name (the
// dash form deletes every parenthetical, the paren form stops at the first `)` —
// gsd-core's `phase insert` writes names ending `(INSERTED)`), a name over the
// parser's 200-character capture, or a genuinely rejected phrase. No cause is
// guessed now: the advice prints what each prose shape keeps, keeps the status
// wording for names the parser rejects outright, and offers only repairs checked
// against this file's mirrored ladder — a whole-body `Current Phase Name:` field
// (the ladder's first rung, which carries any name), then a bracket-free rename
// that round-trips. Probe §1d rebuilds each repair through the live write seam.
// Ruled at the steer point this release records:
/*
presteer-evidence: reports/2026-10-30-presteer-statemd-lint-fallback-cause-evidence/presteer-release-1.json
*/
function phaseShapes(phase, name) {
  return [
    `Phase: ${phase} — ${name} (<status>)`,   // preferred post-#2736: dash name wins
    // For names that read as status words. Since 1.25.0 (#6506) this shape also
    // keeps any name the paren-on-id rung accepts, whatever the status tail.
    `Phase: ${phase} (${name}) — <status>`,
  ];
}

function keptName(shape) {
  return parseProsePhaseField(shape.replace('Phase: ', '').replace('<status>', 'EXECUTING')).name;
}

// The parser's final filter drops the name itself (complete / executing / not
// started, and since 1.19.0 ready to execute). Asked positively, on a bare dash
// line, so a name that fails for any other reason — a parenthetical, the
// 200-character capture cap — is never reported as reserved.
function nameRejectedByParser(name) {
  const t = name.trim();
  return !/[()]/.test(t) && t.length >= 1 && t.length <= 200
    && parseProsePhaseField(`0 — ${t}`).name === null;
}

// The document with its effective `Current Phase Name:` field set to `name`:
// the line the mirrored reader would return is replaced (bold before plain, its
// own order), else a plain line is appended. Replacer functions keep `$` in a
// name literal.
function withCurrentPhaseNameField(content, name) {
  const line = `Current Phase Name: ${name}`;
  for (const re of [/^.*\*\*Current Phase Name:\*\*.*$/im, /^Current Phase Name:.*$/im]) {
    if (re.test(content))
      return content.replace(re, () => line);
  }
  return `${content.replace(/\n*$/, '\n')}${line}\n`;
}

function fieldRepairHolds(content, curated) {
  const repaired = withCurrentPhaseNameField(content, curated);
  return stateExtractField(stripFrontmatter(repaired), 'Current Phase Name') === curated
    && !lintStateMd(repaired).shouldWarn;
}

function suggestFixLine(result) {
  const { phase, curated, content, nameFromField } = result;
  const shapes = phaseShapes(phase, curated);
  // A Phase: line repair is moot while a body field supplies the name: the field
  // is the ladder's first rung and overrides whatever the line says.
  if (!nameFromField) {
    for (const shape of shapes) {
      if (keptName(shape) === curated)
        return `  Fix: ${shape}`;
    }
  }

  const lines = [];
  if (nameFromField) {
    lines.push(`  A whole-body Current Phase Name field supplies "${result.harvested}" and overrides the Phase: line.`);
  } else {
    const kept = (shape) => {
      const name = keptName(shape);
      return name === null ? 'no name' : `"${name}"`;
    };
    lines.push(nameRejectedByParser(curated)
      ? `  "${curated}" is a status phrase gsd-core's parser drops, so it cannot survive any prose shape (dash form keeps ${kept(shapes[0])}, paren form keeps ${kept(shapes[1])}).`
      : `  "${curated}" cannot survive any prose shape: the dash form keeps ${kept(shapes[0])}, the paren form keeps ${kept(shapes[1])}.`);
  }

  // Offered only once the mirrored ladder has been run over the repaired
  // document; a result without its document gets no field repair.
  if (content && !curated.includes('`') && fieldRepairHolds(content, curated)) {
    lines.push(`  Fix: put \`Current Phase Name: ${curated}\` in the STATE.md body (replace the existing line if there is one); leave frontmatter current_phase_name as is.`);
    lines.push('  That line outranks the Phase: line until removed — update or remove it at the next phase change.');
  } else {
    lines.push('  No checked repair found — edit the name or the Phase: line by hand.');
  }

  // A bracket-free rename, only when it round-trips: stripping can leave a
  // rejected phrase (`Ready to execute (INSERTED)`) or nothing at all.
  const bare = curated.replace(/\([^)]*\)/g, ' ').replace(/\s+/g, ' ').trim();
  if (!nameFromField && bare && bare !== curated && !bare.includes('`')) {
    const shape = phaseShapes(phase, bare).find((s) => keptName(s) === bare);
    if (shape)
      lines.push(`  Or rename: \`${shape}\` with frontmatter \`current_phase_name: ${bare}\`.`);
  }
  return lines.join('\n');
}

function buildAdvisory(result) {
  return [
    `⚠ statemd-phase-line: Current Position harvests "${result.harvested}" but frontmatter current_phase_name is "${result.curated}" (phase ${result.phase})`,
    `  A frontmatter rebuild (gsd-core's STATE.md Phase-field reader) will clobber the curated name.`,
    suggestFixLine(result),
  ].join('\n');
}

function isStateMdPath(filePath) {
  return typeof filePath === 'string' && /(^|\/)\.planning\/STATE\.md$/.test(filePath);
}

// ── Hook entrypoint ───────────────────────────────────────────────────────────
function runHook() {
  let input = '';
  process.stdin.on('data', (d) => { input += d; });
  process.stdin.on('end', () => {
    let data;
    try { data = JSON.parse(input); } catch { process.exit(0); }

    const toolName = data && data.tool_name;
    if (toolName !== 'Write' && toolName !== 'Edit') process.exit(0);

    const filePath = data.tool_input && data.tool_input.file_path;
    if (!isStateMdPath(filePath)) process.exit(0);

    // PostToolUse fires AFTER the write — read the post-edit content from disk so
    // Write (full content) and Edit (old/new string) are handled uniformly.
    let content;
    try { content = require('fs').readFileSync(filePath, 'utf8'); } catch { process.exit(0); }

    let result;
    try { result = lintStateMd(content); } catch { process.exit(0); }
    if (!result.shouldWarn) process.exit(0);

    const advisory = buildAdvisory(result);
    process.stderr.write(advisory + '\n'); // human, terminal (HP-038: Claude-invisible alone)
    process.stdout.write(JSON.stringify({
      hookSpecificOutput: {
        hookEventName: 'PostToolUse',
        additionalContext: advisory,
      },
    })); // Claude inline as <system-reminder> (HP-039)
    process.exit(0);
  });
}

if (require.main === module) {
  runHook();
} else {
  module.exports = {
    parsePhaseFromProse,
    parenNameAfterPhaseId,
    parseProsePhaseField,
    stateExtractField,
    locateFrontmatterFence,
    stripFrontmatter,
    tokenizeHeadings,
    collectSection,
    matchCurrentPositionSection,
    extractFrontmatterScalar,
    normalizePhaseToken,
    phasesAligned,
    carriesDashPhaseId,
    isPresentName,
    lintStateMd,
    buildAdvisory,
    isStateMdPath,
  };
}
