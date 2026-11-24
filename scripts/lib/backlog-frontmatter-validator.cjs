#!/usr/bin/env node
// scripts/lib/backlog-frontmatter-validator.cjs
//
// Self-contained backlog-brief frontmatter validator (Phase 06 D-02/D-04/D-05/D-06).
//
// The enforcement core of cross-repo's [XR] backlog-frontmatter pre-commit gate.
// Invoked by scripts/hooks/pre-commit.d/10-backlog-frontmatter.sh with the
// commit's staged .planning/backlog/*.md paths as argv. Validates each against
// the active-brief rule (D-05) or the terminal-subdir rule (D-04) and exits 1
// on any violation, 0 if every staged brief is clean.
//
// "Self-contained" here means NO runtime dependency on the skills repo (D-02 —
// skills' leaf delegates to backlog-regen.cjs, which cross-repo lacks, and would
// fail-OPEN inert). It DOES require the repo-local ./parse-frontmatter.cjs; the
// foreign-tree self-containment (inline parser) is Plan 02's scaffold concern
// (D-20), not this file's.
//
// Fail-mode discipline (D-06):
//   - parseFrontmatter(raw) === null (malformed/empty delimiters) -> BLOCK
//     (fail-CLOSED — an unparseable staged brief is exactly the drift the gate
//      exists to catch).
//   - a parseable brief that violates the contract (missing/empty required
//     field, or status not matching) -> BLOCK (fail-CLOSED).
//   - the wrapper handles fail-OPEN on toolchain absence (no node / no
//     validator) before this file ever runs.
//
// Parser contract (VERIFIED): an ABSENT key reads as `undefined`; an empty
// value (e.g. `status:`) reads as `''`. Both fail the present-and-non-empty
// check below. parse-frontmatter.cjs aliases target_milestone -> scope; this
// validator reads fm.target_milestone (the real field), NEVER fm.scope
// (Pitfall 4) — so a brief that sets `scope:` directly but omits
// `target_milestone:` is correctly BLOCKED.
//
// !! EDITING THIS FILE HAS A FLEET TAIL. It is the source of the validator that
// conventions/scaffolds/backlog-frontmatter-gate/generate-payload.sh inlines and
// that 14 consumer repos run in their commit gate. Edit it here, regenerate the
// payload, never hand-edit the payload copy. Every relative (dot-slash) require
// below must keep its exact one-line shape — `const <binding> = require(<single-
// quoted dot-slash name>);` — because the generator's inliner replaces each one
// with the module's source and fails loud when the number of relative requires
// it counts differs from the number it replaced. (This comment deliberately
// does not spell a require call: the inliner's count reads every line.)
//
// WARNINGS PASS (Phase 43, CAN-10 — D-12/D-14/D-54/D-69). After the violation
// loop, and only when the calling leaf exports BACKLOG_GATE_ADDED (a NUL-
// separated file listing the briefs ADDED in this commit), the validator reads
// each added top-level active brief's `trigger_when` through the one extractor
// (trigger-paths.cjs) and prints `backlog-frontmatter: WARN …` lines:
//   - a trigger using an edit verb (touch/edit/modify/change/rework/extend/
//     refactor, any inflection, ASCII word boundaries) from which no path was
//     extracted — nothing mechanical can ever fire it;
//   - the dead-key report, ONLY when BACKLOG_GATE_INDEX_FILE is a readable
//     regular file (a missing index makes `git ls-files` succeed with an empty
//     set, so every path would read "untracked" — brief 2026-08-08): untracked,
//     denylisted, a bare filename (with tracked basename suggestions), a
//     `$HOME/` prefix (with the `~/` rewrite), an unsupported-scalar trigger
//     (with the rewrite hint), and for explicit `<repo>:` / `~/repos/<repo>/` /
//     `/home/dhx/repos/<repo>/` paths a check against THAT repo's default
//     branch (`untracked in <repo>`, or `unverifiable` when the repo or its
//     default branch is unknown — never `untracked`).
// It can never BLOCK a commit: it runs after the violations are printed, it is
// wrapped in try/catch (any throw means no warnings, never a violation), and
// the exit code is decided from the violations alone. It can never SLOW a
// commit: everything that reaches beyond the committing repo — the fleet
// discovery (spawn-free: it reads each sibling's `.git` entry, it never runs
// git per directory) and every foreign default-branch read — shares one wall-
// clock budget of 200 ms per run, and each foreign git spawn is killed at the
// budget's remainder, so one slow or hung git cannot outlast it.
// BACKLOG_GATE_SUGGEST_BUDGET_MS may lower it,
// never raise it. At the cap the pass stops and prints one
// `backlog-frontmatter: WARN suggestions truncated (200 ms budget)` line.
//
// RENAME RULE (Phase 46, D-04). When the leaf exports BACKLOG_GATE_RENAMES, a
// staged rename that changes a brief's filename stem BLOCKS unless the renamed
// brief carries the subject key it had before (its old `id:`, else its old
// stem); an enumeration the leaf could not run or that does not parse BLOCKS
// too (fail-CLOSED). Detail at renameViolations below.

'use strict';
// payload-format: 2 | sources-sha256: 17a4a7ad4d74f18cca5a58e0e828d06c924da53b43e1a5985fd84bcdf4279af5 | GENERATED from cross-repo — do not hand-edit

const fs = require('fs');
const path = require('path');
const childProcess = require('child_process');
// ----------------------------------------------------------------------------
// INLINED parse-frontmatter.cjs (Phase 06 D-20 — scaffold self-containment).
// GENERATED by cross-repo:conventions/scaffolds/backlog-frontmatter-gate/generate-payload.sh
// from cross-repo:scripts/lib/parse-frontmatter.cjs — DO NOT hand-edit; edit
// the source and re-run generate-payload.sh. The validator logic in this file is
// identical to cross-repo:scripts/lib/backlog-frontmatter-validator.cjs; its
// relative requires (this one and each INLINED block below) have been
// internalized so the validator runs self-contained in a foreign target tree.
// ----------------------------------------------------------------------------
// cross-repo:scripts/lib/parse-frontmatter.cjs
//
// !! EDITING THIS FILE HAS A FLEET TAIL. It is INLINED (not required) into the
// !! backlog-frontmatter gate payload and vendored into 13 repos, so a change
// !! here must be carried outward BY HAND in three steps, and only the first is
// !! probe-guarded: (1) regenerate + COMMIT the payload; (2) re-install per
// !! consuming repo, after a preflight diff of every payload path; (3) prove the
// !! gate still FIRES — it fails OPEN, so a green scan cannot see a broken one.
// !! Full recipe: ~/repos/cross-repo/docs/decisions.md § "parse-frontmatter
// !! source -> payload -> installed" (that repo owns this file; the path is not
// !! resolvable from a consuming tree). skills:scripts/lib/parse-frontmatter.cjs
// !! is a SEPARATE, DRIFTED copy — fix both, and keep both probed.
//
// (Terse on purpose: every line is spliced verbatim into all 13 vendored copies,
// where cross-repo-local instructions would be the same false-in-every-copy-but-
// one header that WR-05 / d70afd0c had just finished removing.)
//
// Shared YAML-frontmatter parser. Extracted from backlog-regen.cjs to close
// drift surface C16/F5 (cross-repo-reindex.cjs previously lifted this verbatim).
//
// Contract:
//   - Expects raw markdown content that starts with `---` on its own line.
//   - Returns null if no opening `---` or no closing `---` is found.
//   - Returns an object mapping `key -> value` for every line matching
//     `^([a-zA-Z_][a-zA-Z0-9_-]*):\s*(.*)$` between the delimiters.
//     (Key regex accepts hyphenated keys — `disable-model-invocation`,
//     `argument-hint`, etc. — per Phase 10 D-07, 2026-05-11. Non-breaking
//     against the 7 existing consumers which read underscored backlog
//     keys exclusively.)
//   - Strips matching outer quotes AND applies YAML scalar unescaping ('' -> '
//     for single-quoted, backslash escapes for double-quoted), but ONLY when the
//     value is a WELL-FORMED quoted scalar. Test: remove every escaped pair; if a
//     lone quote of the same type remains, it was never a quoted scalar but a
//     plain value that merely begins and ends with one, so it is left verbatim
//     (so `'a' or 'b'` is preserved — Phase 10 WR-03, now by construction).
//   - Lines that do not match the regex are silently skipped (preserves
//     behavior on blank lines, comments, list items, AND malformed YAML
//     such as empty-key `: value` lines or lines without a colon). This
//     helper is permissive by design — call YAML.parse() if strict
//     validation is required by the consumer. Phase 10 IN-04 (2026-05-11).
//
// EXPLICITLY DEFERRED (Phase 10 D-07): multiline `description:` values are
// NOT supported. Parser is line-by-line. No current skill or backlog brief
// uses multiline descriptions (verified pre-commit 2026-05-11). If a
// multiline use case appears, capture as a backlog brief — multiline
// support requires a state-machine rewrite, invasive without current trigger.

// Field-resolution alias map for brief-shape frontmatter (Phase 4 D-23 + D-25, 2026-05-20).
// Brief frontmatter uses `created` (ISO-8601) and `target_milestone` where the INDEX
// render() function reads `date` and `scope`. Map at parse time so callers see a
// uniform schema regardless of which frontmatter shape the source uses.
const ALIASES = {
  created: 'date',           // ISO-8601 timestamp → INDEX date field (T-split inline)
  target_milestone: 'scope', // milestone string → INDEX scope field
  // status enum (captured/active/done) passes through unchanged
};

const parseFrontmatter = function (raw) {
  if (typeof raw !== 'string') return null;
  // Expect YAML block delimited by `---` on its own line at the top.
  if (!raw.startsWith('---')) return null;
  // Split on \r?\n so CRLF-line-ending input (Windows-authored markdown,
  // git core.autocrlf=true on fresh clone) does not leave a trailing \r
  // on each line — which would cause the closing-delim scan below to
  // never match `'---'` (it would see `'---\r'`) and silently return null.
  // Phase 10 WR-02 (2026-05-11).
  const lines = raw.split(/\r?\n/);
  let end = -1;
  for (let i = 1; i < lines.length; i++) {
    if (lines[i] === '---') { end = i; break; }
  }
  if (end === -1) return null;
  const fm = {};
  for (const line of lines.slice(1, end)) {
    const m = line.match(/^([a-zA-Z_][a-zA-Z0-9_-]*):\s*(.*)$/);
    if (!m) continue;
    const key = m[1];
    let val = m[2].trim();
    // Strip outer quotes and apply YAML scalar UNESCAPING, but only for a
    // WELL-FORMED quoted scalar. Test: strip every escaped pair first; if a lone
    // quote of the same type survives, this was never a quoted scalar (it is a
    // plain value that merely begins and ends with a quote), so leave it verbatim.
    // That preserves `'a' or 'b'` — Phase 10 WR-03 (2026-05-11) — by construction
    // rather than by refusing to unescape.
    //
    // Before 2026-07-27 this stripped NOTHING whenever the interior held another
    // quote of the same type, conflating the two cases: a correctly escaped scalar
    // (`'RV1''s x'`) kept BOTH its outer quotes and its escape, and the pair leaked
    // verbatim into rendered markdown link text. Measured: 6 distinct broken titles
    // in BACKLOG.md between 2026-05-13 and 2026-07-27, one brief hit twice by an
    // author switching quote style to dodge it. yaml.safe_load parses those titles
    // correctly, so validating the YAML never caught it and never will.
    if (val.length >= 2) {
      const q = val[0];
      if ((q === '"' || q === "'") && val[val.length - 1] === q) {
        const inner = val.slice(1, -1);
        // single-quoted: '' is the ONLY escape. double-quoted: backslash escapes.
        const bare = q === "'" ? inner.replace(/''/g, '') : inner.replace(/\\./g, '');
        if (!bare.includes(q)) {
          val = q === "'"
            ? inner.replace(/''/g, "'")
            : inner.replace(/\\([\\"/])/g, '$1').replace(/\\n/g, '\n').replace(/\\t/g, '\t');
        }
      }
    }
    fm[key] = val;
  }
  // D-25 (locked 2026-05-20): inline date-portion split inside the EXISTING ALIASES loop.
  // No separate ALIASES_TRANSFORM map. No conditional inspection of rendered output.
  // Only if target key not already present (don't clobber explicit values).
  for (const [src, dst] of Object.entries(ALIASES)) {
    if (fm[src] !== undefined && fm[dst] === undefined) {
      fm[dst] = (dst === 'date' && typeof fm[src] === 'string' && fm[src].includes('T'))
        ? fm[src].split('T')[0]
        : fm[src];
    }
  }
  return fm;
};

// ----------------------------------------------------------------------------
// INLINED trigger-paths.cjs (Phase 43 D-13 — scaffold self-containment).
// GENERATED by cross-repo:conventions/scaffolds/backlog-frontmatter-gate/generate-payload.sh
// from cross-repo:scripts/lib/trigger-paths.cjs — DO NOT hand-edit; edit the source
// and re-run generate-payload.sh.
// ----------------------------------------------------------------------------
const triggerPaths = (function () {
  const module = { exports: {} };
  const exports = module.exports;
// scripts/lib/trigger-paths.cjs — the ONE trigger_when path extractor (Phase 43, D-12/D-13/D-54).
//
// WHY THIS EXISTS: a backlog brief can say "when someone next touches file X, reconsider this" in
// its `trigger_when:` field. The executable-triggers machinery turns that sentence into lookup keys
// (`<repo>:<repo-relative path>`), so a commit or a first touch of X can surface the brief. This
// module is the single place that reads a trigger and decides which tokens are paths.
//
// IT IS THE ONLY EXTRACTOR. The fleet index builder (scripts/triggers/triggers-index-build.cjs)
// loads it, and the frontmatter-gate payload generator INLINES it into the distributed gate leaf
// (plan 43-10). Two copies would drift, and a drifted copy means a brief the gate accepts is keyed
// differently by the index. Never fork it; extend it here.
//   Relationship to skills' extractors (D-13): skills `scripts/backlog-cross-repo-paths.cjs`
//   (citation liveness, `~/repos/` prefixes only) and `scripts/backlog-liveness.cjs` (`PATH_RE`)
//   serve a different consumer and stay as they are. This module supersedes them for TRIGGERS only;
//   its token hygiene is ported from the first (see cleanToken below).
//
// IT MUST STAY DEPENDENCY-FREE: it loads no module at all — no fs, no child_process, no sibling
// helper — and exports a plain object, so the payload generator can wrap the source text in a
// module-scope IIFE. It never decides tracked-ness either: whether a path exists is the builder's
// and the validator's question, answered against git.
//
// ── Reading the scalar (the supported subset, D-54) ─────────────────────────────────────────────
// The field is the column-0 `trigger_when:` key line plus every following line that is blank or
// indented (the line parser in parse-frontmatter.cjs would read a folded trigger as the literal `>`
// and lose its paths). That slice is classified BEFORE it is interpreted. Supported:
//   - plain scalars, single- or multi-line (lines folded: one break -> space, N blank lines -> N
//     newlines);
//   - single-quoted scalars (`''` -> `'`), single- or multi-line;
//   - double-quoted scalars with exactly the escapes \" \\ \n \t, single- or multi-line;
//   - block scalars `>` / `|` with an optional chomping indicator (`-` / `+`) and an optional header
//     comment, whose content indentation is the first content line's: `>` folds per YAML and every
//     content line must sit at exactly that indentation; `|` strips that common indentation and
//     keeps the rest verbatim, so a deeper line (a wrapped bullet) keeps its extra spaces as YAML
//     does — measured 2026-10-07, 25 active sideline briefs write their trigger that way.
// Everything else returns `triggerText: null`, no paths, and one rejection
// `{ token: <the key line>, reason: 'unsupported-scalar' }` for plan 43-10's dead-key report:
// an explicit indentation indicator (`>2`, `|1-`, `>+2`), a more-indented line (or a whitespace-only
// line deeper than the content) inside a FOLDED block, a less-indented or tab-indented block line,
// any other double-quoted escape, a flow collection,
// an anchor, alias or tag on the value, a tab in a plain scalar, content after a closed quoted
// scalar on a later line, and a plain scalar whose comment is followed by a continuation line
// (PyYAML raises a ParserError on that shape). WHY REPORT INSTEAD OF GUESS: a misread trigger
// either silently fires on paths the author never named or silently never fires, and nobody sees
// either; a reported one shows up in the dead-key report where the author can rewrite it.
//
// The comment rule follows YAML, so this reader and PyYAML agree: in a PLAIN scalar a `#` preceded
// by whitespace starts a comment and the text ends before it (`when window #2 …` reads as
// `when window`); `docs/x.md#section` is not a comment; quoted and block scalars keep every `#`.
// A trigger truncated this way is an authoring defect; this reader reproduces what YAML reads
// rather than repairing it (the D-14 authoring warning may flag it on an added brief).
//
// Quoted scalars mirror scripts/lib/parse-frontmatter.cjs on BOTH halves of its contract (brief
// 2026-07-27): (1) a WELL-FORMED quoted scalar is stripped and unescaped (`'it''s x'` -> `it's x`,
// `"say \"x\""` -> `say "x"`), and interior quotes of the other type survive; (2) a value that only
// LOOKS quoted — the closing quote is followed by more text, as in `'a' or 'b'`, or the quote never
// closes — was never a quoted scalar and is read verbatim as plain text. The goldens pin each half
// against the other (scripts/triggers/tests/goldens/paths/cases.json).
//
// ── Finding paths (D-12) ─────────────────────────────────────────────────────────────────────────
// The trigger text is split on whitespace; a backtick-, double- or single-quote-delimited span is
// kept whole when it reads as one file path with spaces (first word has `/`, no later word has `/`
// or starts with `-`, ends in a `.ext`) — the only way a space survives inside a path — and is
// otherwise split into words. Per token, in order:
//   1. a token beginning `$HOME/` or `${HOME}/` is rejected `unsupported-prefix` (before the
//      placeholder test, so the dead-key report can suggest the `~/repos/` rewrite, OD-10);
//   2. hygiene: leading brackets/quotes, trailing punctuation, a `#anchor` and a `:NNN` line suffix
//      are removed; a token needs a `/` and >= 5 characters (the measured idx2.py rule); URLs skip;
//   3. a placeholder-shaped token (`<>{}*?$%…`, `...`, YYYY/MMDD/XX/NNN stand-ins) is rejected
//      `placeholder`;
//   4. exactly three prefixes name a repo (PREFIX_FORMS): `~/repos/<repo>/<rel>` (home),
//      `/home/dhx/repos/<repo>/<rel>` (abs), `<repo>:<rel>` (colon, a path character must follow
//      the colon). An unprefixed token is `repo: null` (bare) — the caller assigns the brief's own
//      repo; no match-time guessing. Any other `~/…` or `/…` token is not a repo path and is skipped;
//   5. `.` and `..` resolve lexically (normalizeRel); a result that leaves the repo root is rejected
//      `escapes-repo`. Paths compare as exact byte strings: no Unicode normalisation.
// Symbols: `name()` tokens and backticked bare identifiers.

'use strict';

// ── the D-12 prefix forms ───────────────────────────────────────────────────────────────────────
const PREFIX_FORMS = Object.freeze([
  Object.freeze({ form: 'home', spelling: '~/repos/<repo>/<rel>' }),
  Object.freeze({ form: 'abs', spelling: '/home/dhx/repos/<repo>/<rel>' }),
  Object.freeze({ form: 'colon', spelling: '<repo>:<rel>' }),
]);
const HOME_RE = /^~\/repos\/([A-Za-z0-9._-]+)\/(.*)$/;
const ABS_RE = /^\/home\/dhx\/repos\/([A-Za-z0-9._-]+)\/(.*)$/;
const COLON_RE = /^([A-Za-z0-9._-]+):(?=[A-Za-z0-9._-])(.*)$/;
const DOLLAR_HOME_RE = /^\$(?:HOME|\{HOME\})\//;

// ── the D-28 generated-file denylist defaults (one copy; 43-07 and 43-10 extend, never restate) ──
const DEFAULT_DENYLIST = Object.freeze([
  'INDEX.md',
  '.planning/BACKLOG.md',
  '.planning/STATE.md',
  '.planning/ROADMAP.md',
  'tests/safe-for-ci.tsv',
  'docs/decisions/INDEX.md',
  'docs/decisions/index.jsonl',
]);

/** Exact repo-relative match against the D-28 defaults plus `extra` (e.g. config/denylist.txt). */
function isDenylisted(rel, extra) {
  if (typeof rel !== 'string') return false;
  if (DEFAULT_DENYLIST.indexOf(rel) !== -1) return true;
  return Array.isArray(extra) && extra.indexOf(rel) !== -1;
}

// ── token hygiene ────────────────────────────────────────────────────────────────────────────────
// Ported, with attribution, from skills `scripts/backlog-cross-repo-paths.cjs` (`PLACEHOLDER_RE`,
// `cleanToken`) — not required from it: this module must stay dependency-free. The left anchor of
// that file is honoured by construction: a prefix is only recognised at the START of a token.
const PLACEHOLDER_RE = /[<>{}*?$%…]|\.\.\.|Y{4}|M{2}-?D{2}|X{2,}|N{3,}/;
const CALL_SYMBOL_RE = /([A-Za-z_][A-Za-z0-9_]*)\(\)/g;
const TICK_SYMBOL_RE = /`([A-Za-z_][A-Za-z0-9_]*)`/g;

function cleanToken(tok) {
  let t = tok.replace(/^[([{"'`]+/, '');
  for (;;) {
    const before = t;
    t = t.replace(/[.,:;!?)\]}"'`]+$/, '');
    t = t.replace(/#[^/]*$/, '');
    t = t.replace(/:\d+(?:[-–/]+:?\d+)*$/, '');
    if (t === before) return t;
  }
}

/** Resolve `.`/`..` lexically. Returns the normalised path, or null when it escapes the root. */
function normalizeRel(rel) {
  if (typeof rel !== 'string') return null;
  const out = [];
  for (const seg of rel.split('/')) {
    if (seg === '' || seg === '.') continue;
    if (seg === '..') {
      if (out.length === 0) return null;
      out.pop();
      continue;
    }
    out.push(seg);
  }
  return out.join('/');
}

// ── reading the frontmatter slice ────────────────────────────────────────────────────────────────
const KEY_RE = /^trigger_when:(?=[ \t]|$)[ \t]*(.*)$/;
const BLOCK_HEADER_RE = /^([>|])([+-]?)(?:[ \t]+#.*)?[ \t]*$/;
const YAML_NULLS = new Set(['~', 'null', 'Null', 'NULL']);
const UNSUPPORTED = { unsupported: true };

const isBlank = (line) => line.trim() === '';
const isCommentLine = (line) => line.trim().startsWith('#');
const leadWs = (line) => /^[ \t]*/.exec(line)[0];

// The frontmatter body: the text between the opening `---` and the closing `---` when the input is
// a whole file, else the input as given (callers may pass the frontmatter alone).
function frontmatterBody(text) {
  const lines = text.split(/\r?\n/);
  if (lines[0] !== '---') return lines;
  for (let i = 1; i < lines.length; i++) {
    if (lines[i] === '---') return lines.slice(1, i);
  }
  return lines.slice(1);
}

// Fold already-trimmed lines the way YAML folds plain and quoted scalars: a single line break is a
// space, and each blank line between two content lines is a newline. Leading and trailing blank
// lines are not part of the value.
function foldTrimmed(parts) {
  let out = '';
  let started = false;
  let blanks = 0;
  for (const p of parts) {
    if (p === '') { if (started) blanks++; continue; }
    if (!started) { out = p; started = true; }
    else { out += blanks === 0 ? ' ' + p : '\n'.repeat(blanks) + p; }
    blanks = 0;
  }
  return out;
}

// Plain scalar: `first` is the value's first line (from its first character), `rest` the raw
// continuation lines.
function readPlain(first, rest) {
  if (first.indexOf('\t') !== -1 || rest.some((l) => l.indexOf('\t') !== -1)) return UNSUPPORTED;
  let commented = false;
  const parts = [];
  const cut = /[ \t]#/.exec(first);
  if (cut) { parts.push(first.slice(0, cut.index).trim()); commented = true; }
  else parts.push(first.trim());
  for (const line of rest) {
    if (isBlank(line)) { if (!commented) parts.push(''); continue; }
    if (isCommentLine(line)) { commented = true; continue; }
    if (commented) return UNSUPPORTED; // a continuation line after a comment: YAML ParserError
    const c = /[ \t]#/.exec(line);
    if (c) { parts.push(line.slice(0, c.index).trim()); commented = true; }
    else parts.push(line.trim());
  }
  const text = foldTrimmed(parts);
  if (text === '' || YAML_NULLS.has(text)) return { text: null };
  return { text };
}

const DQ_ESCAPES = { '"': '"', '\\': '\\', n: '\n', t: '\t' };

// Quoted scalar. Returns { text }, UNSUPPORTED, or { fallback: true } when the value only looks
// quoted (parse-frontmatter.cjs's verbatim half) and must be read as plain text instead.
function readQuoted(first, rest) {
  const q = first[0];
  const lines = [first].concat(rest);
  let out = '';
  let pendingWs = '';
  let badEscape = false;
  let li = 0;
  let col = 1;
  for (;;) {
    const line = lines[li];
    if (col >= line.length) {
      // Line break inside the scalar: trailing whitespace before it is dropped; blank lines that
      // follow each become a newline, none becomes a single space; leading whitespace is dropped.
      pendingWs = '';
      let blanks = 0;
      li++;
      while (li < lines.length && isBlank(lines[li])) { blanks++; li++; }
      if (li >= lines.length) return { fallback: true }; // never closed
      out += blanks === 0 ? ' ' : '\n'.repeat(blanks);
      col = leadWs(lines[li]).length;
      continue;
    }
    const ch = line[col];
    if (q === '"' && ch === '\\') {
      const nx = line[col + 1];
      if (nx !== undefined && Object.prototype.hasOwnProperty.call(DQ_ESCAPES, nx)) {
        out += pendingWs + DQ_ESCAPES[nx];
      } else {
        badEscape = true; // an escaped line break or any unlisted escape
      }
      pendingWs = '';
      col += nx === undefined ? 1 : 2;
      continue;
    }
    if (ch === q) {
      if (q === "'" && line[col + 1] === "'") { out += pendingWs + "'"; pendingWs = ''; col += 2; continue; }
      const remainder = line.slice(col + 1);
      if (!(remainder.trim() === '' || /^[ \t]+#/.test(remainder))) return { fallback: true };
      for (let k = li + 1; k < lines.length; k++) {
        if (!isBlank(lines[k]) && !isCommentLine(lines[k])) return UNSUPPORTED;
      }
      if (badEscape) return UNSUPPORTED;
      return { text: out + pendingWs };
    }
    if (ch === ' ' || ch === '\t') pendingWs += ch;
    else { out += pendingWs + ch; pendingWs = ''; }
    col++;
  }
}

// Block scalar: `rest` are the raw lines after the header.
function readBlock(style, chomp, rest) {
  let ci = -1;
  for (const line of rest) {
    if (isBlank(line)) continue;
    const ws = leadWs(line);
    if (ws.indexOf('\t') !== -1) return UNSUPPORTED;
    ci = ws.length;
    break;
  }
  if (ci === -1) return { text: '' };
  // `null` marks an empty line (a line break only). For `|` a line indented deeper than the content
  // keeps its extra indentation verbatim, exactly as YAML does; for `>` YAML would leave such a line
  // unfolded, a rule this reader does not implement, so it is reported instead.
  const body = [];
  let seenContent = false;
  for (const line of rest) {
    if (isBlank(line)) {
      if (line.indexOf('\t') !== -1) return UNSUPPORTED;
      if (line.length <= ci) { body.push(null); continue; }
      // whitespace deeper than the content: a leading one is a YAML error, a later one is content
      if (style === '>' || !seenContent) return UNSUPPORTED;
      body.push(line.slice(ci));
      continue;
    }
    const ws = leadWs(line);
    if (ws.length < ci || ws.slice(0, ci).indexOf('\t') !== -1) return UNSUPPORTED; // less-indented
    if (style === '>' && ws.length !== ci) return UNSUPPORTED; // more-indented inside a folded block
    body.push(line.slice(ci));
    seenContent = true;
  }
  let lead = 0;
  while (body[lead] === null) lead++;
  let end = body.length;
  while (body[end - 1] === null) end--;
  const trail = body.length - end;
  const content = body.slice(lead, end);
  let core;
  if (style === '|') {
    core = content.map((l) => (l === null ? '' : l)).join('\n');
  } else {
    core = '';
    let blanks = 0;
    content.forEach((l, i) => {
      if (l === null) { blanks++; return; }
      core += i === 0 ? l : blanks === 0 ? ' ' + l : '\n'.repeat(blanks) + l;
      blanks = 0;
    });
  }
  const text = '\n'.repeat(lead) + core;
  if (chomp === '-') return { text };
  if (chomp === '+') return { text: text + '\n' + '\n'.repeat(trail) };
  return { text: text + '\n' };
}

// Returns null when there is no trigger_when key, else { keyLine, text } (text null for a YAML
// null) or { keyLine, unsupported: true }.
function readTrigger(lines) {
  let at = -1;
  for (let i = 0; i < lines.length; i++) if (KEY_RE.test(lines[i])) at = i; // YAML keeps the last
  if (at === -1) return null;
  const keyLine = lines[at];
  const cont = [];
  for (let i = at + 1; i < lines.length; i++) {
    const line = lines[i];
    if (!isBlank(line) && !/^[ \t]/.test(line)) break; // column-0 content ends the value
    cont.push(line);
  }

  let first = KEY_RE.exec(keyLine)[1];
  let rest = cont;
  if (first === '' || first.startsWith('#')) {
    // The value starts on a later line (blank and comment-only lines before it are not content).
    let k = 0;
    while (k < cont.length && (isBlank(cont[k]) || isCommentLine(cont[k]))) k++;
    if (k >= cont.length) return { keyLine, text: null };
    first = cont[k].replace(/^[ \t]+/, '');
    rest = cont.slice(k + 1);
  }

  let r;
  const c0 = first[0];
  if (c0 === '>' || c0 === '|') {
    const h = BLOCK_HEADER_RE.exec(first);
    r = h ? readBlock(h[1], h[2], rest) : UNSUPPORTED; // indentation indicators and stray text
  } else if (c0 === '[' || c0 === '{' || c0 === '&' || c0 === '*' || c0 === '!') {
    r = UNSUPPORTED; // flow collection, anchor, alias, tag
  } else if (c0 === '"' || c0 === "'") {
    r = readQuoted(first, rest);
    if (r.fallback) r = readPlain(first, rest);
  } else {
    r = readPlain(first, rest);
  }
  if (r.unsupported) return { keyLine, unsupported: true };
  return { keyLine, text: r.text };
}

// ── tokenising the trigger text ──────────────────────────────────────────────────────────────────
const SPAN_CLOSE_FOLLOW = /^(?:$|[\s.,;:!?)\]}])/;

function spanIsOnePath(s) {
  const words = s.trim().split(/\s+/);
  return words[0].indexOf('/') !== -1
    && words.slice(1).every((w) => w.indexOf('/') === -1 && !w.startsWith('-'))
    && /\.[A-Za-z0-9]{1,8}$/.test(s.trim());
}

function tokenize(text) {
  const out = [];
  let i = 0;
  const n = text.length;
  while (i < n) {
    while (i < n && /\s/.test(text[i])) i++;
    if (i >= n) break;
    let j = i;
    while (j < n && '([{'.indexOf(text[j]) !== -1) j++;
    const ch = text[j];
    if (ch === '`' || ch === '"' || ch === "'") {
      let close = -1;
      for (let k = j + 1; k < n; k++) {
        if (text[k] !== ch) continue;
        if (ch === '`' || SPAN_CLOSE_FOLLOW.test(text.slice(k + 1, k + 2))) { close = k; break; }
      }
      if (close !== -1) {
        const span = text.slice(j + 1, close);
        if (/\s/.test(span) && !spanIsOnePath(span)) {
          for (const w of span.split(/\s+/)) if (w) out.push(w);
        } else if (span) {
          out.push(span);
        }
        i = close + 1;
        continue;
      }
    }
    let k = i;
    while (k < n && !/\s/.test(text[k])) k++;
    out.push(text.slice(i, k));
    i = k;
  }
  return out;
}

function classify(tok) {
  let m = HOME_RE.exec(tok);
  if (m) return { repo: m[1], rel: m[2], form: 'home' };
  m = ABS_RE.exec(tok);
  if (m) return { repo: m[1], rel: m[2], form: 'abs' };
  m = COLON_RE.exec(tok);
  if (m) return { repo: m[1], rel: m[2], form: 'colon' };
  if (tok[0] === '/' || tok[0] === '~') return null; // absolute, but not a fleet repo path
  return { repo: null, rel: tok, form: 'bare' };
}

function extractPaths(text) {
  const paths = [];
  const rejected = [];
  const seenPath = new Set();
  const seenRej = new Set();
  const reject = (token, reason) => {
    const id = reason + '\u0000' + token;
    if (!seenRej.has(id)) { seenRej.add(id); rejected.push({ token, reason }); }
  };
  for (const raw of tokenize(text)) {
    const lead = raw.replace(/^[([{"'`]+/, '');
    if (DOLLAR_HOME_RE.test(lead)) { reject(cleanToken(lead), 'unsupported-prefix'); continue; }
    const tok = cleanToken(lead);
    if (tok.length < 5 || tok.indexOf('/') === -1) continue;
    if (tok.indexOf('://') !== -1) continue;
    if (PLACEHOLDER_RE.test(tok)) { reject(tok, 'placeholder'); continue; }
    const p = classify(tok);
    if (!p) continue;
    const rel = normalizeRel(p.rel);
    if (rel === null) { reject(tok, 'escapes-repo'); continue; }
    if (rel === '') continue;
    const id = (p.repo === null ? '' : p.repo) + '\u0000' + rel;
    if (seenPath.has(id)) continue;
    seenPath.add(id);
    paths.push({ repo: p.repo, rel, form: p.form });
  }
  return { paths, rejected };
}

function extractSymbols(text) {
  const out = [];
  const seen = new Set();
  for (const re of [CALL_SYMBOL_RE, TICK_SYMBOL_RE]) {
    re.lastIndex = 0;
    let m;
    while ((m = re.exec(text)) !== null) {
      if (!seen.has(m[1])) { seen.add(m[1]); out.push(m[1]); }
    }
  }
  return out;
}

/**
 * @param {string} frontmatterText  a brief's whole text or its frontmatter body
 * @returns {{ triggerText: string|null,
 *             paths: {repo: string|null, rel: string, form: 'home'|'abs'|'colon'|'bare'}[],
 *             symbols: string[],
 *             rejected: {token: string, reason: 'unsupported-prefix'|'escapes-repo'|'placeholder'|'unsupported-scalar'}[] }}
 *   triggerText is null when the key is absent, its value is a YAML null, or the scalar is outside
 *   the supported subset (then `rejected` carries one `unsupported-scalar` entry).
 */
function extractTrigger(frontmatterText) {
  const none = () => ({ triggerText: null, paths: [], symbols: [], rejected: [] });
  if (typeof frontmatterText !== 'string') return none();
  const r = readTrigger(frontmatterBody(frontmatterText));
  if (r === null) return none();
  if (r.unsupported) {
    return { triggerText: null, paths: [], symbols: [], rejected: [{ token: r.keyLine, reason: 'unsupported-scalar' }] };
  }
  if (r.text === null) return none();
  const found = extractPaths(r.text);
  return { triggerText: r.text, paths: found.paths, symbols: extractSymbols(r.text), rejected: found.rejected };
}

module.exports = { extractTrigger, normalizeRel, PREFIX_FORMS, DEFAULT_DENYLIST, isDenylisted };
  return module.exports;
})();
// ----------------------------------------------------------------------------
// INLINED git-ref-read.cjs (Phase 43 D-13 — scaffold self-containment).
// GENERATED by cross-repo:conventions/scaffolds/backlog-frontmatter-gate/generate-payload.sh
// from cross-repo:scripts/lib/git-ref-read.cjs — DO NOT hand-edit; edit the source
// and re-run generate-payload.sh.
// ----------------------------------------------------------------------------
const gitRefRead = (function () {
  const module = { exports: {} };
  const exports = module.exports;
// scripts/lib/git-ref-read.cjs — default-branch, ref and blob reads through git plumbing (D-27).
//
// WHY THIS EXISTS: the trigger index must say what each repo's briefs say ON ITS DEFAULT BRANCH —
// not what a peer session's working tree happens to hold, and not whatever branch a primary
// checkout is parked on (measured 2026-10-04: gsd-core-fork and piero-uxp primaries sit on feature
// branches; default branches are main, develop, next). Owned here, consumed later by Phase 46.
//
// Contract, every function: a failure returns null or `{ unknown: <reason> }`; nothing throws.
// Absent means UNKNOWN — never "unchanged", never a guessed main/master, never HEAD. Every caller
// treats an unknown answer as "rebuild / report", never as "nothing changed".
//
// COMPATIBILITY TABLE (the paragraph Phase 46 reads; argument orders are stable):
//
//   function                              plumbing                                          unknown shape
//   scrubbedEnv()                         git rev-parse --local-env-vars (once)             never unknown: falls
//                                                                                           back to git 2.54's list
//   fleetRepos(fleetRoot)                 git -C <child> rev-parse --path-format=absolute   [] (unreadable root);
//                                           --git-common-dir, per child holding `.git`      a child that fails is
//                                                                                           left out
//   refStorage(commonDir)                 git config --get extensions.refStorage            null (not a git dir);
//                                                                                           key absent -> 'files'
//   defaultBranch(commonDir[, opts])      git symbolic-ref -q refs/remotes/origin/HEAD      { unknown: 'no-origin-
//                                                                                           HEAD' | 'unexpected-
//                                                                                           origin-HEAD' |
//                                                                                           'timeout' }
//   resolveRef(commonDir, ref)            git rev-parse --verify -q <exact full ref>        null
//   refStamp(commonDir, ref)              stat only (no spawn beyond refStorage):           '-' (whole stamp), or
//                                           files: <c>/<ref> | <c>/packed-refs;             '-' per missing
//                                           reftable: <c>/reftable/tables.list;             component
//                                           each `mtimeNs:size:ino`
//   readBlobs(commonDir, treeish[, paths]) git ls-tree -z + one git cat-file --batch          null; a missing entry
//                                                                                           is left out
//   readIndexBlobs(worktreeRoot, spec)    git ls-files -s -z + git cat-file --batch          null
//                                           (CALLER env and cwd: see below)
//   listWorktrees(commonDir)              git worktree list --porcelain                     null
//   trackedSet(commonDir, oid[, opts])    git ls-tree -r -z --name-only <oid>               null
//
// opts (optional, trailing — existing argument orders unchanged): { timeoutMs } bounds that one git
// spawn's wall time; a spawn still running at the bound is SIGKILLed and the call answers its unknown
// shape. A caller with a wall-clock budget (the frontmatter gate's 200 ms warnings pass, D-69) passes
// its remaining budget, so one slow or hung git cannot outlast the budget (43-REVIEW P6-WR-02).
//
// THIS FILE REQUIRES ONLY BUILT-INS (child_process, fs, path) and never a sibling module: plan 43-10
// inlines it into the distributed frontmatter-gate validator, where a relative require fails open.
//
// ENV SCRUBBING (Research Pitfall 1). git exports GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE and more
// into every hook it runs. A child spawned from a pre-commit leaf that reads ANOTHER repo with that
// env inherited silently reads the committing repo instead. Every spawn below runs with
// scrubbedEnv(): process.env minus every name `git rev-parse --local-env-vars` prints, plus
// GIT_OPTIONAL_LOCKS=0 so a read never takes the index lock, and GIT_NO_LAZY_FETCH=1 (git >= 2.44)
// so a read in a partial clone answers unknown instead of fetching missing objects over the network
// (no fleet repo was a partial clone on 2026-10-15: no promisor in any ~/repos/*/.git/config). The ONE exception is readIndexBlobs,
// which reads the COMMITTING repo's index from inside its hook and must keep the caller's env and
// cwd so a partial commit's temporary GIT_INDEX_FILE (often a relative path) is honoured.

'use strict';

const { execFileSync } = require('child_process');
const fs = require('fs');
const path = require('path');

// Fallback for the (never yet observed) case where `git rev-parse --local-env-vars` cannot run:
// git 2.54's own list, so scrubbing never silently degrades to a no-op.
const FALLBACK_LOCAL_ENV_VARS = [
  'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_CONFIG', 'GIT_CONFIG_PARAMETERS', 'GIT_CONFIG_COUNT',
  'GIT_OBJECT_DIRECTORY', 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_IMPLICIT_WORK_TREE', 'GIT_GRAFT_FILE',
  'GIT_INDEX_FILE', 'GIT_NO_REPLACE_OBJECTS', 'GIT_REPLACE_REF_BASE', 'GIT_PREFIX',
  'GIT_SHALLOW_FILE', 'GIT_COMMON_DIR',
];

const MAX_BUFFER = 1 << 28;
let scrubbedCache = null;

/** process.env minus git's repo-local env names, plus GIT_OPTIONAL_LOCKS=0 and GIT_NO_LAZY_FETCH=1. Computed once. */
function scrubbedEnv() {
  if (scrubbedCache === null) {
    let names = null;
    try {
      const out = execFileSync('git', ['rev-parse', '--local-env-vars'], {
        encoding: 'utf8',
        cwd: '/',
        stdio: ['ignore', 'pipe', 'ignore'],
      });
      names = out.split('\n').map((s) => s.trim()).filter(Boolean);
    } catch (_) {
      names = null;
    }
    if (!names || names.length === 0) names = FALLBACK_LOCAL_ENV_VARS;
    const env = Object.assign({}, process.env);
    for (const n of names) delete env[n];
    env.GIT_OPTIONAL_LOCKS = '0';
    env.GIT_NO_LAZY_FETCH = '1';
    scrubbedCache = env;
  }
  return Object.assign({}, scrubbedCache);
}

// Run git against an explicit common dir with the scrubbed env. Returns stdout (string, or Buffer
// when `binary`), or null on any failure — including a spawn killed at `timeoutMs` (a positive
// number of ms; absent or non-positive means unbounded).
function gitAt(commonDir, args, opts) {
  const o = opts || {};
  if (typeof commonDir !== 'string' || !commonDir.startsWith('/')) return null;
  // `encoding` is omitted (not 'buffer') for binary reads: current Node rejects 'buffer' as an
  // encoding name, and no encoding is how execFileSync returns a Buffer.
  const spawnOpts = {
    cwd: commonDir,
    env: scrubbedEnv(),
    input: o.input,
    stdio: [o.input === undefined ? 'ignore' : 'pipe', 'pipe', 'ignore'],
    maxBuffer: MAX_BUFFER,
  };
  if (!o.binary) spawnOpts.encoding = 'utf8';
  if (Number.isFinite(o.timeoutMs) && o.timeoutMs > 0) {
    spawnOpts.timeout = Math.max(1, Math.ceil(o.timeoutMs));
    spawnOpts.killSignal = 'SIGKILL';
  }
  try {
    return execFileSync('git', ['--git-dir=' + commonDir].concat(args), spawnOpts);
  } catch (e) {
    if (e && e.code === 'ETIMEDOUT') o.timedOut = true;
    return null;
  }
}

/**
 * The repo's default branch, from refs/remotes/origin/HEAD only. A read killed at opts.timeoutMs
 * answers { unknown: 'timeout' }, never a guessed branch.
 * @returns {{name: string, ref: string, source: 'origin-HEAD'} | {unknown: string}}
 */
function defaultBranch(commonDir, opts) {
  const g = { timeoutMs: opts && opts.timeoutMs };
  const out = gitAt(commonDir, ['symbolic-ref', '-q', 'refs/remotes/origin/HEAD'], g);
  if (out === null) return { unknown: g.timedOut ? 'timeout' : 'no-origin-HEAD' };
  const m = /^refs\/remotes\/origin\/(.+)$/.exec(out.trim());
  if (!m) return { unknown: 'unexpected-origin-HEAD' };
  return { name: m[1], ref: 'refs/heads/' + m[1], source: 'origin-HEAD' };
}

/**
 * The oid of EXACTLY the full ref name given, or null (unknown).
 *
 * WHY rev-parse --verify (D-51): a ref-listing pattern query matches the requested name AND every
 * `<ref>/<child>` below it, so asking for refs/heads/feature when only refs/heads/feature/a exists
 * would return the child's oid as if it were the parent's. rev-parse --verify resolves one name or
 * fails. A name not starting with `refs/` is refused, so an abbreviated name or a bare oid can
 * never be mistaken for a ref.
 */
function resolveRef(commonDir, ref) {
  if (typeof ref !== 'string' || !ref.startsWith('refs/') || ref.startsWith('refs/-')) return null;
  const out = gitAt(commonDir, ['rev-parse', '--verify', '-q', '--end-of-options', ref]);
  if (out === null) return null;
  const oid = out.trim();
  return /^[0-9a-f]{40}([0-9a-f]{24})?$/.test(oid) ? oid : null;
}

/**
 * The ref backend of a common dir: 'files' or 'reftable' (the `extensions.refStorage` value; absent
 * means files). null when `commonDir` is not a git directory.
 */
function refStorage(commonDir) {
  if (typeof commonDir !== 'string' || !commonDir.startsWith('/')) return null;
  let isGitDir = false;
  try { isGitDir = fs.statSync(path.join(commonDir, 'HEAD')).isFile(); } catch (_) { isGitDir = false; }
  if (!isGitDir) return null;
  const out = gitAt(commonDir, ['config', '--get', 'extensions.refStorage']);
  const v = out === null ? '' : out.trim().toLowerCase();
  return v === '' ? 'files' : v;
}

// `mtimeNs:size:ino` of one file, or '-' when it cannot be stat'ed.
function statStamp(p) {
  try {
    const st = fs.statSync(p, { bigint: true });
    return st.mtimeNs + ':' + st.size + ':' + st.ino;
  } catch (_) {
    return '-';
  }
}

/**
 * A cheap "did this ref possibly move?" stamp, read with stat only, so a hot-path caller (the
 * daemon's staleness check, the commit leaf) can compare it with the S row the builder recorded
 * without spawning git. files: `<c>/<ref>` and `<c>/packed-refs`, each `mtimeNs:size:ino` or `-`,
 * joined by `|` (a packed-only repo reads `-|<packed>`); reftable: `<c>/reftable/tables.list`.
 * The whole stamp is `-` when nothing could be read — a caller treats `-` as STALE, never fresh.
 */
function refStamp(commonDir, ref) {
  if (typeof ref !== 'string' || !ref.startsWith('refs/') || ref.split('/').some((s) => s === '' || s === '.' || s === '..')) return '-';
  const storage = refStorage(commonDir);
  if (storage === 'files') {
    const parts = [statStamp(path.join(commonDir, ref)), statStamp(path.join(commonDir, 'packed-refs'))];
    return parts.every((p) => p === '-') ? '-' : parts.join('|');
  }
  if (storage === 'reftable') return statStamp(path.join(commonDir, 'reftable', 'tables.list'));
  return '-';
}

// The repo-identity rule (same as triggers-core.cjs repoNameFromCommonDir, restated here because
// this file may not require a sibling): `<x>/.git` names the repo `basename(<x>)`; a bare
// `<name>.git` names it `<name>`. Never a lane directory's name.
function nameFromCommonDir(commonDir) {
  const base = path.basename(commonDir);
  if (base === '.git') return path.basename(path.dirname(commonDir));
  return base.replace(/\.git$/, '');
}

/**
 * Every direct child of `fleetRoot` that is a git checkout (holds a `.git` entry), resolved to its
 * common dir with the scrubbed env, deduplicated by common dir. Children are visited in byte order;
 * a sibling-directory lane folds into its repo's record as another checkout.
 * @returns {{name: string, commonDir: string, checkouts: string[], aliases: string[]}[]}
 */
function fleetRepos(fleetRoot) {
  let names;
  try { names = fs.readdirSync(fleetRoot); } catch (_) { return []; }
  names.sort((a, b) => Buffer.compare(Buffer.from(a, 'utf8'), Buffer.from(b, 'utf8')));
  const byCommon = new Map();
  for (const n of names) {
    const dir = path.join(fleetRoot, n);
    try { fs.lstatSync(path.join(dir, '.git')); } catch (_) { continue; }
    let common;
    try {
      common = execFileSync('git', ['-C', dir, 'rev-parse', '--path-format=absolute', '--git-common-dir'], {
        encoding: 'utf8',
        env: scrubbedEnv(),
        stdio: ['ignore', 'pipe', 'ignore'],
      }).trim();
    } catch (_) {
      continue;
    }
    if (!common || !common.startsWith('/')) continue;
    try { common = fs.realpathSync(common); } catch (_) { /* keep git's spelling */ }
    let checkout = dir;
    try { checkout = fs.realpathSync(dir); } catch (_) { /* keep the joined path */ }
    let rec = byCommon.get(common);
    if (!rec) {
      rec = { name: nameFromCommonDir(common), commonDir: common, checkouts: [], aliases: [] };
      byCommon.set(common, rec);
    }
    if (!rec.checkouts.includes(checkout)) rec.checkouts.push(checkout);
    rec.aliases.push(n);
  }
  return Array.from(byCommon.values());
}

// Parse `git cat-file --batch` output for the requested oids, in order. Missing entries -> null.
function parseBatch(buf, count) {
  const out = [];
  let pos = 0;
  for (let i = 0; i < count; i++) {
    const nl = buf.indexOf(0x0a, pos);
    if (nl === -1) break;
    const header = buf.slice(pos, nl).toString('utf8');
    pos = nl + 1;
    const parts = header.split(' ');
    if (parts.length !== 3 || parts[1] === 'missing') { out.push(null); continue; }
    const size = Number(parts[2]);
    if (!Number.isInteger(size) || size < 0 || pos + size > buf.length) break;
    out.push(buf.slice(pos, pos + size).toString('utf8'));
    pos += size + 1;
  }
  while (out.length < count) out.push(null);
  return out;
}

function catBlobs(commonDir, oids) {
  if (oids.length === 0) return [];
  const buf = gitAt(commonDir, ['cat-file', '--batch'], { binary: true, input: oids.join('\n') + '\n' });
  if (buf === null) return null;
  return parseBatch(buf, oids.length);
}

/**
 * Top-level `.planning/backlog/*.md` briefs in a tree-ish, read in ONE cat-file --batch call.
 * Subdirectories (shipped/, superseded/) never count (D-24).
 *
 * With `exactPaths` (an array of repo-relative paths), reads exactly those tracked blobs instead —
 * the index builder reads the D-09 sentinel fixture brief this way. A path the tree-ish does not
 * track is left out.
 * @returns {{path: string, oid: string, text: string}[] | null}
 */
function readBlobs(commonDir, treeish, exactPaths) {
  if (typeof treeish !== 'string' || !treeish || treeish.startsWith('-')) return null;
  const exact = Array.isArray(exactPaths)
    ? exactPaths.filter((p) => typeof p === 'string' && p && !p.startsWith('/') && !p.startsWith('-'))
    : null;
  if (exact !== null && exact.length === 0) return [];
  const spec = exact === null ? ['.planning/backlog/'] : exact.map((p) => ':(literal)' + p);
  const ls = gitAt(commonDir, ['ls-tree', '-z', treeish, '--'].concat(spec));
  if (ls === null) return null;
  const want = exact === null ? null : new Set(exact);
  const entries = [];
  for (const rec of ls.split('\0')) {
    if (!rec) continue;
    const tab = rec.indexOf('\t');
    if (tab === -1) continue;
    const meta = rec.slice(0, tab).split(' ');
    const p = rec.slice(tab + 1);
    if (meta[1] !== 'blob') continue;
    if (want === null ? !/^\.planning\/backlog\/[^/]+\.md$/.test(p) : !want.has(p)) continue;
    entries.push({ path: p, oid: meta[2] });
  }
  const texts = catBlobs(commonDir, entries.map((e) => e.oid));
  if (texts === null) return null;
  const out = [];
  entries.forEach((e, i) => {
    if (texts[i] !== null) out.push({ path: e.path, oid: e.oid, text: texts[i] });
  });
  return out;
}

/**
 * Stage-0 index entries under a pathspec in the COMMITTING repo, with their blob text.
 *
 * The only function that keeps the caller's env: inside a pre-commit hook git exports the index
 * the commit is being built from (a temporary GIT_INDEX_FILE for `git commit <paths>`, possibly a
 * relative path), so neither the env nor the cwd may change. Outside a hook (no GIT_DIR and no
 * GIT_INDEX_FILE exported) it runs in `worktreeRoot`.
 * @returns {{path: string, oid: string, text: string}[] | null}
 */
function readIndexBlobs(worktreeRoot, pathspec) {
  const inHook = Boolean(process.env.GIT_DIR || process.env.GIT_INDEX_FILE);
  const cwd = inHook || typeof worktreeRoot !== 'string' || !worktreeRoot ? process.cwd() : worktreeRoot;
  const spec = typeof pathspec === 'string' && pathspec ? pathspec : '.planning/backlog/';
  const run = (args, input, binary) => {
    const spawnOpts = {
      cwd,
      input,
      stdio: [input === undefined ? 'ignore' : 'pipe', 'pipe', 'ignore'],
      maxBuffer: MAX_BUFFER,
    };
    if (!binary) spawnOpts.encoding = 'utf8';
    try {
      return execFileSync('git', args, spawnOpts);
    } catch (_) {
      return null;
    }
  };
  const ls = run(['ls-files', '-s', '-z', '--', spec]);
  if (ls === null) return null;
  const entries = [];
  for (const rec of ls.split('\0')) {
    if (!rec) continue;
    const tab = rec.indexOf('\t');
    if (tab === -1) continue;
    const meta = rec.slice(0, tab).split(' ');
    if (meta[2] !== '0') continue;
    entries.push({ path: rec.slice(tab + 1), oid: meta[1] });
  }
  if (entries.length === 0) return [];
  const buf = run(['cat-file', '--batch'], entries.map((e) => e.oid).join('\n') + '\n', true);
  if (buf === null) return null;
  const texts = parseBatch(buf, entries.length);
  const out = [];
  entries.forEach((e, i) => {
    if (texts[i] !== null) out.push({ path: e.path, oid: e.oid, text: texts[i] });
  });
  return out;
}

/**
 * Absolute roots of every non-bare worktree of the repo (primary + linked lanes).
 * @returns {string[] | null}
 */
function listWorktrees(commonDir) {
  const out = gitAt(commonDir, ['worktree', 'list', '--porcelain']);
  if (out === null) return null;
  const roots = [];
  let cur = null;
  const flush = () => { if (cur && !cur.bare && cur.path.startsWith('/')) roots.push(cur.path); };
  for (const line of out.split('\n')) {
    if (line.startsWith('worktree ')) { flush(); cur = { path: line.slice(9), bare: false }; }
    else if (line === 'bare' && cur) cur.bare = true;
  }
  flush();
  return roots;
}

/**
 * Every path tracked in a tree-ish.
 * @returns {Set<string> | null}
 */
function trackedSet(commonDir, oid, opts) {
  if (typeof oid !== 'string' || !oid || oid.startsWith('-')) return null;
  const out = gitAt(commonDir, ['ls-tree', '-r', '-z', '--name-only', oid], { timeoutMs: opts && opts.timeoutMs });
  if (out === null) return null;
  const set = new Set();
  for (const p of out.split('\0')) if (p) set.add(p);
  return set;
}

module.exports = {
  scrubbedEnv,
  fleetRepos,
  refStorage,
  refStamp,
  defaultBranch,
  resolveRef,
  readBlobs,
  readIndexBlobs,
  listWorktrees,
  trackedSet,
};
  return module.exports;
})();

// Bounded active-status enum (D-05 / A1). Mirrors the cross-repo backlog-status
// convention the two authoritative lifecycle tools already encode —
// skills:scripts/backlog-close.cjs CLOSEABLE_STATUSES and backlog-regen.cjs
// CANONICAL_STATUS are both {'captured','in-progress',''} (see
// skills:docs/decisions.md § "Backlog Terminal States — Cross-Repo Convention"). `in-progress`
// is a real active state (a partially-built brief); the gate was the lone outlier
// rejecting it. Empty/absent status is handled separately as a soft signal, so it
// is not listed here. Trivial to extend further — add values to this allowlist,
// then run conventions/scaffolds/backlog-frontmatter-gate/generate-payload.sh: the
// scaffold payload is GENERATED from this file, and pre-commit does not catch a stale one.
const ALLOWED_ACTIVE_STATUS = ['captured', 'in-progress'];

// Terminal subdirs (D-04 — fixed to the subdir name, not discretion).
const TERMINAL_SUBDIRS = ['shipped', 'rejected', 'superseded'];

// A directory under .planning/backlog/ that is NOT a brief pool declares itself
// by carrying this marker file (frozen records, tombstoned history, an index —
// anything that is not a brief). Its CONTENT is ignored; existence is the whole
// signal. This is the third category IN-01 previously lacked: before it, a
// subdir was either a recognized terminal pool or an unrecognized typo, so a
// legitimate non-brief directory had no way to say so and its files were
// refused as malformed briefs. The marker does NOT weaken IN-01 — an
// UNDECLARED unknown subdir still blocks fail-CLOSED, which is what catches
// `ship/` for `shipped/`.
const NON_BRIEF_MARKER = '.not-a-brief-pool';

// present-and-non-empty: absent (undefined) and empty-string ('') both fail.
function present(v) {
  return typeof v === 'string' && v.trim() !== '';
}

// Classify a staged path (IN-01 — explicit, fail-CLOSED on an unknown subdir):
//   - { kind: 'terminal', subdir } for .planning/backlog/{shipped,rejected,
//     superseded}/<name>.md (a recognized terminal subdir).
//   - { kind: 'unknown-subdir', subdir } for a brief nested under ANY OTHER
//     subdir of .planning/backlog/ (e.g. a typo `ship/` for `shipped/`). This
//     is treated as a VIOLATION by main() rather than silently validated as
//     active — a mis-filed brief under an unrecognized subdir is exactly the
//     drift the gate exists to catch (fail-CLOSED, consistent with D-06). The
//     escape hatch for an intentional new subdir is to add it to
//     TERMINAL_SUBDIRS (then re-run generate-payload.sh) or `git commit
//     --no-verify`.
//   - { kind: 'active' } for a top-level .planning/backlog/<name>.md.
function classify(relPath) {
  // Normalize to forward slashes for a stable match regardless of platform.
  const norm = relPath.split(path.sep).join('/');

  // Declared-non-brief check FIRST, and at ANY depth. Unlike the classification
  // below it is not anchored to a single level, so a file nested arbitrarily
  // deep under a declared directory is skipped too. The marker is resolved
  // relative to the process cwd, which the calling leaf sets to the hermetic
  // staged tree — the leaf is responsible for materializing the marker there.
  const first = norm.match(/(?:^|\/)\.planning\/backlog\/([^/]+)\//);
  if (first && !TERMINAL_SUBDIRS.includes(first[1])) {
    const marker = path.join('.planning', 'backlog', first[1], NON_BRIEF_MARKER);
    if (fs.existsSync(marker)) {
      return { kind: 'non-brief-pool', subdir: first[1] };
    }
  }

  const m = norm.match(/(?:^|\/)\.planning\/backlog\/([^/]+)\/[^/]+\.md$/);
  if (m) {
    if (TERMINAL_SUBDIRS.includes(m[1])) {
      return { kind: 'terminal', subdir: m[1] };
    }
    return { kind: 'unknown-subdir', subdir: m[1] };
  }
  return { kind: 'active' };
}

// ── warnings pass (visibility only; see the header) ──────────────────────────

const WARN = 'backlog-frontmatter: WARN';
const BUDGET_CAP_MS = 200;
// D-14 edit verbs, any inflection. JavaScript's \b (no `u` flag) is an ASCII
// word boundary, so `retouch` or `touchstone` never match.
const EDIT_VERB_RE = /\b(?:touch(?:es|ed|ing)?|edit(?:s|ed|ing)?|modif(?:y|ies|ied|ying)|chang(?:e|es|ed|ing)|rework(?:s|ed|ing)?|extend(?:s|ed|ing)?|refactor(?:s|ed|ing)?)\b/i;
// A token that names a file without a directory (`generate-payload.sh`). The
// extractor needs a `/` to call a token a path, so such a name can never key
// the trigger index; the report suggests the tracked repo-relative path.
const BARE_FILE_RE = /^[A-Za-z0-9_][A-Za-z0-9_.-]*\.[A-Za-z][A-Za-z0-9]{0,7}$/;

function nowMs() {
  return Number(process.hrtime.bigint()) / 1e6;
}

function budgetMs() {
  const raw = process.env.BACKLOG_GATE_SUGGEST_BUDGET_MS;
  if (typeof raw === 'string' && /^\d+$/.test(raw) && Number(raw) <= BUDGET_CAP_MS) return Number(raw);
  return BUDGET_CAP_MS; // an override may only shorten the budget
}

// `<x>/.git` names the repo `basename(<x>)`; a bare `<name>.git` names it
// `<name>` — the same rule git-ref-read's fleetRepos applies.
function repoNameFromCommonDir(commonDir) {
  const base = path.basename(commonDir);
  if (base === '.git') return path.basename(path.dirname(commonDir));
  return base.replace(/\.git$/, '');
}

// The common dir of the checkout at `dir`, read from its `.git` entry without
// spawning git: a directory is the git dir; a file holds `gitdir: <path>`
// (relative to the file's directory); the common dir is that git dir's
// `commondir` file when present (a linked worktree), else the git dir itself.
function commonDirOf(dir) {
  const dotGit = path.join(dir, '.git');
  let st;
  try { st = fs.statSync(dotGit); } catch (_) { return null; }
  let gitDir;
  if (st.isDirectory()) {
    gitDir = dotGit;
  } else if (st.isFile()) {
    let text;
    try { text = fs.readFileSync(dotGit, 'utf8'); } catch (_) { return null; }
    const m = /^gitdir:[ \t]*(.+?)[ \t]*$/m.exec(text);
    if (!m) return null;
    gitDir = path.resolve(dir, m[1]);
  } else {
    return null;
  }
  let common = gitDir;
  try {
    const rel = fs.readFileSync(path.join(gitDir, 'commondir'), 'utf8').trim();
    if (rel) common = path.resolve(gitDir, rel);
  } catch (_) { /* no commondir file: the git dir is the common dir */ }
  try { common = fs.realpathSync(common); } catch (_) { return null; }
  return common;
}

// The committing repo's tracked set, read from the index the leaf named. null
// (skip the dead-key report) unless that index is a readable regular file and
// `git ls-files` succeeds against it.
function ownTrackedSet(repoRoot, indexFile) {
  if (!repoRoot || !indexFile) return null;
  const idx = path.isAbsolute(indexFile) ? indexFile : path.resolve(repoRoot, indexFile);
  try {
    if (!fs.statSync(idx).isFile()) return null;
    fs.accessSync(idx, fs.constants.R_OK);
  } catch (_) {
    return null;
  }
  let out;
  try {
    out = childProcess.execFileSync('git', ['ls-files', '-z'], {
      cwd: repoRoot,
      env: Object.assign(gitRefRead.scrubbedEnv(), { GIT_INDEX_FILE: idx }),
      stdio: ['ignore', 'pipe', 'ignore'],
      encoding: 'utf8',
      maxBuffer: 1 << 28,
    });
  } catch (_) {
    return null;
  }
  const set = new Set();
  for (const p of out.split('\0')) if (p) set.add(p);
  return set;
}

// Bare filename tokens of a trigger text (no `/`), punctuation stripped.
function bareFileTokens(text) {
  const out = [];
  for (const raw of text.split(/\s+/)) {
    const t = raw.replace(/^[([{"'`]+/, '').replace(/[.,:;!?)\]}"'`]+$/, '');
    if (t.indexOf('/') !== -1 || !BARE_FILE_RE.test(t)) continue;
    if (!out.includes(t)) out.push(t);
  }
  return out;
}

function q(s) {
  return `'${s}'`;
}

function warningsPass(staged) {
  const addedFile = process.env.BACKLOG_GATE_ADDED;
  if (!addedFile) return [];
  let addedRaw;
  try { addedRaw = fs.readFileSync(addedFile, 'utf8'); } catch (_) { return []; }
  const added = new Set(addedRaw.split('\0').filter(Boolean));
  const repoRoot = process.env.BACKLOG_GATE_REPO_ROOT || '';
  // Read before the timed window: the committing repo's own index is not part
  // of the fleet budget, and its spawn cost is not the pass's own time.
  const own = ownTrackedSet(repoRoot, process.env.BACKLOG_GATE_INDEX_FILE || '');

  const t0 = nowMs();
  const budget = budgetMs();
  let truncated = false;
  const withinBudget = () => {
    if (truncated) return false;
    if (nowMs() - t0 >= budget) { truncated = true; return false; }
    return true;
  };

  // Fleet discovery, lazy and spawn-free. The fleet root is the parent of the
  // committing repo's primary checkout (the common dir's parent), so a commit
  // from a linked worktree lane still walks the fleet, not its sibling lanes.
  const ownCommon = repoRoot ? commonDirOf(repoRoot) : null;
  let fleet = null; // { repos: Map name -> commonDir, complete: bool }
  const discover = () => {
    if (fleet !== null) return fleet;
    fleet = { repos: new Map(), complete: false };
    if (!ownCommon) return fleet;
    const fleetRoot = path.basename(ownCommon) === '.git'
      ? path.dirname(path.dirname(ownCommon))
      : path.dirname(repoRoot);
    let names;
    try { names = fs.readdirSync(fleetRoot); } catch (_) { return fleet; }
    names.sort((a, b) => Buffer.compare(Buffer.from(a, 'utf8'), Buffer.from(b, 'utf8')));
    const seen = new Set();
    for (const n of names) {
      if (!withinBudget()) return fleet;
      const common = commonDirOf(path.join(fleetRoot, n));
      if (!common || seen.has(common)) continue;
      seen.add(common);
      const name = repoNameFromCommonDir(common);
      if (!fleet.repos.has(name)) fleet.repos.set(name, common);
    }
    fleet.complete = true;
    return fleet;
  };

  // Default-branch tracked sets, read only for the repo a lookup needs, each
  // read inside the budget. Value: { set } or { unknown: reason }.
  // Each git spawn is handed the budget's REMAINDER as its own timeout and is
  // killed there (43-REVIEW P6-WR-02): checking the budget only between spawns
  // let one slow or hung git — a lazy fetch, a stalled 9p or NFS mount — hold
  // the commit for as long as it ran. A read that ends past the budget is the
  // truncation (null), never an `unknown` answer: the budget, not the repo, cut it.
  const remaining = () => Math.max(1, budget - (nowMs() - t0));
  const trackedCache = new Map();
  const foreignTracked = (common) => {
    if (trackedCache.has(common)) return trackedCache.get(common);
    if (!withinBudget()) return null;
    const db = gitRefRead.defaultBranch(common, { timeoutMs: remaining() });
    if (!withinBudget()) return null;
    let res;
    if (db.unknown) {
      res = { unknown: db.unknown };
    } else {
      const set = gitRefRead.trackedSet(common, db.ref, { timeoutMs: remaining() });
      if (!withinBudget()) return null;
      res = set === null ? { unknown: `default branch ${db.name} unreadable` } : { set, branch: db.name };
    }
    trackedCache.set(common, res);
    return res;
  };

  // A bare path untracked in its own repo: which OTHER fleet repos track it?
  // { repos: [...] } when every repo was consulted, null when the budget ran out.
  const fleetHolders = (rel) => {
    const f = discover();
    if (!f.complete) return null;
    const holders = [];
    for (const [name, common] of f.repos) {
      if (common === ownCommon) continue;
      const t = foreignTracked(common);
      if (t === null) return null;
      if (t.set && t.set.has(rel)) holders.push(name);
    }
    return holders;
  };

  const lines = [];
  for (const p of staged) {
    if (!added.has(p) || classify(p).kind !== 'active') continue;
    let text;
    try { text = fs.readFileSync(p, 'utf8'); } catch (_) { continue; }
    const ex = triggerPaths.extractTrigger(text);
    const out = [];
    if (ex.triggerText !== null && EDIT_VERB_RE.test(ex.triggerText) && ex.paths.length === 0) {
      out.push(`${WARN} ${p}: path-touch trigger names no repo-relative path (visibility only; see CAN-10)`);
    }
    if (own !== null) {
      const dead = (token, finding) => out.push(`${WARN} ${p}: dead key ${q(token)}: ${finding}`);
      for (const r of ex.rejected) {
        if (r.reason === 'unsupported-scalar') {
          dead(r.token, "unsupported-scalar — rewrite trigger_when as a plain or '>' scalar so its paths can be read");
        } else if (r.reason === 'unsupported-prefix') {
          dead(r.token, `unsupported prefix — rewrite as ${q(r.token.replace(/^\$(?:HOME|\{HOME\})\//, '~/'))}`);
        }
      }
      for (const pth of ex.paths) {
        if (pth.repo === null) {
          if (triggerPaths.isDenylisted(pth.rel)) { dead(pth.rel, 'denylisted (a generated file; a commit to it never means this brief)'); continue; }
          if (own.has(pth.rel)) continue;
          const holders = fleetHolders(pth.rel);
          if (holders !== null && holders.length === 1) {
            dead(pth.rel, `untracked in this repo — tracked in ${holders[0]}; did you mean ${q(holders[0] + ':' + pth.rel)}?`);
          } else if (holders !== null && holders.length > 1) {
            dead(pth.rel, `untracked in this repo — ambiguous: tracked in ${holders.join(', ')}; no suggestion`);
          } else {
            dead(pth.rel, 'untracked in this repo');
          }
          continue;
        }
        const token = `${pth.repo}:${pth.rel}`;
        if (triggerPaths.isDenylisted(pth.rel)) { dead(token, 'denylisted (a generated file; a commit to it never means this brief)'); continue; }
        const f = discover();
        if (!f.repos.has(pth.repo)) {
          if (f.complete) dead(token, `unverifiable (no fleet repo named ${pth.repo})`);
          continue; // discovery truncated: unknown, reported only by the truncation line
        }
        const t = foreignTracked(f.repos.get(pth.repo));
        if (t === null) continue; // budget ran out before the lookup
        if (t.unknown) { dead(token, `unverifiable (${pth.repo}: ${t.unknown})`); continue; }
        if (!t.set.has(pth.rel)) dead(token, `untracked in ${pth.repo} (default branch ${t.branch})`);
      }
      for (const name of bareFileTokens(ex.triggerText || '')) {
        if (triggerPaths.isDenylisted(name)) { dead(name, 'denylisted (a generated file; a commit to it never means this brief)'); continue; }
        const matches = [];
        for (const f of own) if (path.posix.basename(f) === name) matches.push(f);
        if (matches.length === 0) continue;
        matches.sort();
        dead(name, `bare filename — the trigger index needs a repo-relative path; tracked: ${matches.slice(0, 3).map(q).join(', ')}`);
      }
    }
    for (const l of out) lines.push(l);
  }
  if (truncated) lines.push(`${WARN} suggestions truncated (${BUDGET_CAP_MS} ms budget)`);
  if (process.env.BACKLOG_GATE_DEBUG_TIMING === '1') {
    // Test-only: the pass's own elapsed time (node startup and the own-repo
    // index read excluded) and the budget it ran under.
    lines.push(`BACKLOG_GATE_TIMING warnings_ms=${Math.round(nowMs() - t0)}`);
    lines.push(`BACKLOG_GATE_BUDGET budget_ms=${budget}`);
  }
  return lines;
}

// ── rename rule (Phase 46, D-04 — BLOCKS) ────────────────────────────────────
//
// A brief's subject key is its frontmatter `id:` when present, else its filename
// stem; subscriptions join on it. A staged rename that changes the stem must
// carry the key the brief had BEFORE the rename: the old blob's `id:` when it had
// one, else the old stem. A renamed brief with no `id:` is refused naming the
// line to add; one whose `id:` differs from that key is refused naming the
// expected value. The id-equality half is stricter than D-04's original text
// (which only asked an id-less brief to record its old stem) — the operator
// ratified it 2026-10-25, because a changed id re-keys the subject and orphans
// its subscribers. A deliberate id change is two commits: the retitle keeping the
// id, then an id-only edit (not a rename, so this rule never sees it). A folder
// move that keeps the stem is not a retitle and passes.
//
// Inputs, from the calling leaf (absent BACKLOG_GATE_RENAMES = an older leaf or
// a direct invocation: the rule does not run):
//   BACKLOG_GATE_RENAMES       NUL-separated `git diff -z --cached --name-status
//                              -M --diff-filter=R` records: R<score>, old, new.
//   BACKLOG_GATE_RENAMES_RC    that git call's exit status.
//   BACKLOG_GATE_RENAMED_FROM  sidecar root holding each old blob at its old
//                              repo-relative path.
// FAIL-CLOSED: a non-zero or missing status, an unreadable list, a record that
// does not parse, or an unreadable old blob is a violation, never a skip — an
// enumeration the gate cannot trust must not read as "no renames".
// LIMIT: git's default 50 % similarity. A retitle that rewrites most of the body
// stages as delete + add, is validated as an added brief, and is not seen here.
// SCOPE: exactly the leaf's sidecar glob `.planning/backlog/*.md` — the prefix, any
// run of characters INCLUDING NONE (`.planning/backlog/.md` is a brief path), then
// `.md`. `[\s\S]*`, never `.+` or `[\s\S]+`: `.` stops at a newline and `+` demands
// one character, and a path the scope test cannot match is skipped, not refused.
const RENAME_SCOPE_RE = /^\.planning\/backlog\/[\s\S]*\.md$/;

// The stem's bytes of an in-scope path: after the last `/`, without the trailing `.md`.
function stemBytes(bytes) {
  return bytes.subarray(bytes.lastIndexOf(0x2f) + 1, bytes.length - 3);
}

// A path's bytes for a refusal line: printable ASCII as-is, every other byte (and `\`, `"`) as \xHH.
function escapePathBytes(bytes) {
  let s = '';
  for (const b of bytes) {
    s += b >= 0x20 && b < 0x7f && b !== 0x5c && b !== 0x22 ? String.fromCharCode(b) : `\\x${b.toString(16).padStart(2, '0')}`;
  }
  return s;
}

function renameViolations(paths) {
  const listFile = process.env.BACKLOG_GATE_RENAMES;
  if (!listFile) return [];
  const out = [];
  const rc = process.env.BACKLOG_GATE_RENAMES_RC;
  if (rc !== '0') {
    out.push(`rename enumeration failed: \`git diff --cached --name-status -M --diff-filter=R\` exited ${rc === undefined || rc === '' ? '<unknown>' : rc} — refusing, because a retitle the gate cannot see could orphan a brief's subscribers`);
    return out;
  }
  let buf;
  try {
    buf = fs.readFileSync(listFile);
  } catch (err) {
    out.push(`rename enumeration unreadable (${err.code || err.message}) — refusing, because a retitle the gate cannot see could orphan a brief's subscribers`);
    return out;
  }
  // Git's paths are bytes. Each token is decoded and kept only with its round-trip
  // verdict: a path that is not valid UTF-8 decodes lossily (0xff -> U+FFFD), and a
  // lossy name can open a DIFFERENT file (46-15 close review round 3), so such a path
  // is refused below rather than read.
  const tokens = [];
  for (let start = 0; start <= buf.length; ) {
    let end = buf.indexOf(0, start);
    if (end === -1) end = buf.length;
    const bytes = buf.subarray(start, end);
    const text = bytes.toString('utf8');
    tokens.push({ text, utf8: Buffer.from(text, 'utf8').equals(bytes), bytes });
    start = end + 1;
  }
  if (tokens.length > 0 && tokens[tokens.length - 1].bytes.length === 0) tokens.pop();
  const pairs = [];
  for (let i = 0; i < tokens.length; i += 3) {
    const status = tokens[i] && tokens[i].text;
    const oldT = tokens[i + 1];
    const newT = tokens[i + 2];
    if (!/^R\d+$/.test(status || '') || !oldT || !oldT.text || !newT || !newT.text) {
      out.push(`rename enumeration returned an unparseable record ${JSON.stringify(tokens.slice(i, i + 3).map((t) => t.text))} (expected R<score>, old path, new path) — refusing`);
      return out;
    }
    pairs.push([oldT, newT]);
  }
  const sidecarRoot = process.env.BACKLOG_GATE_RENAMED_FROM || '';
  for (const [oldT, newT] of pairs) {
    const oldP = oldT.text;
    const newP = newT.text;
    if (!RENAME_SCOPE_RE.test(oldP) || !RENAME_SCOPE_RE.test(newP)) continue;
    // Stems compared as BYTES, before the UTF-8 refusal: a folder move keeps the stem
    // whatever its directories' bytes, so it passes (46-15 close review round 4).
    const oldStemB = stemBytes(oldT.bytes);
    if (oldStemB.equals(stemBytes(newT.bytes))) continue; // folder move, not a retitle
    if (!oldT.utf8 || !newT.utf8) {
      const oldStemText = oldStemB.toString('utf8');
      const fix = Buffer.from(oldStemText, 'utf8').equals(oldStemB)
        ? `add 'id: ${oldStemText}'`
        : `its old stem is the bytes "${escapePathBytes(oldStemB)}", which an id: line cannot record`;
      out.push(`"${escapePathBytes(newT.bytes)}": renamed from "${escapePathBytes(oldT.bytes)}", and a path that is not valid UTF-8 cannot be read by name — refusing; rename it to a UTF-8 name, and ${fix}`);
      continue;
    }
    if (classify(newP).kind === 'non-brief-pool') continue;
    const oldStem = path.posix.basename(oldP, '.md');

    let newRaw;
    try {
      newRaw = fs.readFileSync(newP, 'utf8');
    } catch (err) {
      out.push(`${newP}: renamed from ${oldP} but the renamed brief cannot be read (${err.code || err.message}) — refusing`);
      continue;
    }
    const newFm = parseFrontmatter(newRaw);
    if (newFm === null) {
      // The main loop already refuses it as unparseable when it is in argv.
      if (!paths.includes(newP)) out.push(`${newP}: renamed from ${oldP} with unparseable frontmatter — its id: cannot be read`);
      continue;
    }

    let oldRaw;
    try {
      if (!sidecarRoot) throw new Error('no BACKLOG_GATE_RENAMED_FROM');
      oldRaw = fs.readFileSync(path.join(sidecarRoot, oldP), 'utf8');
    } catch (err) {
      out.push(`${newP}: renamed from ${oldP} but the brief's pre-rename blob cannot be read (${err.code || err.message}) — refusing, because its subject key is unknown`);
      continue;
    }
    const oldFm = parseFrontmatter(oldRaw);
    const expected = oldFm !== null && present(oldFm.id) ? oldFm.id.trim() : oldStem;

    // 46-REVIEW WR-04: the id preserves the brief's subject key, which its relations and the
    // trigger_for subscriptions it OWNS join on. It does NOT preserve a due_when brief member in
    // another item that waits on this brief: a member names its target by PATH, and neither the
    // locator nor `repoint` follows a retitle, so the message says so rather than promising it.
    if (!present(newFm.id)) {
      out.push(`${newP}: renamed from ${oldP} without an id: — add 'id: ${expected}' to its frontmatter (its subject key and `
        + `the trigger_for subscriptions it owns key on it; a schedule item whose due_when brief member waits on this brief `
        + `names it by path, not id, so that member reads brief-missing after the rename until the item is re-authored `
        + `with the new path)`);
    } else if (newFm.id.trim() !== expected) {
      out.push(`${newP}: renamed from ${oldP} with id: ${newFm.id.trim()}; its subject key is ${expected} — set 'id: ${expected}' (to change the id on purpose, retitle with the id unchanged, then change it in its own commit)`);
    }
  }
  return out;
}

function main() {
  const paths = process.argv.slice(2);
  const violations = [];

  for (const p of paths) {
    // Classified BEFORE the file is read or parsed: a tombstone README in a
    // declared non-brief directory has no frontmatter to parse, so deferring
    // this until after parseFrontmatter would refuse it as unparseable — which
    // is exactly the failure this category exists to remove.
    const cls = classify(p);
    if (cls.kind === 'non-brief-pool') continue;

    let raw;
    try {
      raw = fs.readFileSync(p, 'utf8');
    } catch (err) {
      // Cannot read a path that git reported as staged — treat as a violation
      // (fail-CLOSED): a brief the gate cannot inspect must not slip through.
      violations.push(`${p}: cannot read staged brief (${err.code || err.message})`);
      continue;
    }

    const fm = parseFrontmatter(raw);
    if (fm === null) {
      // Malformed/empty delimiters — the null fail-CLOSED path (D-06),
      // distinct from a parseable-but-missing-key violation.
      violations.push(`${p}: unparseable frontmatter (no/invalid --- delimiters)`);
      continue;
    }

    const { kind, subdir } = cls;

    if (kind === 'unknown-subdir') {
      // IN-01 fail-CLOSED: a brief nested under an UNRECOGNIZED backlog subdir
      // (likely a typo, e.g. `ship/` for `shipped/`) is a violation, not a
      // silently-active brief. Add the subdir to TERMINAL_SUBDIRS (and re-run
      // generate-payload.sh) if it is a legitimate new terminal state.
      violations.push(
        `${p}: unrecognized backlog subdir '${subdir}/' — expected one of [${TERMINAL_SUBDIRS.join(', ')}] or a top-level active brief (typo? add '${subdir}' to TERMINAL_SUBDIRS if intentional)`);
    } else if (kind === 'terminal') {
      // D-04 terminal-subdir rule.
      if (fm.status !== subdir) {
        violations.push(
          `${p}: status must be '${subdir}' to match its subdir (got '${fm.status === undefined ? '<absent>' : fm.status}')`);
      }
      if (!present(fm.closed)) {
        violations.push(`${p}: terminal brief under ${subdir}/ requires a non-empty 'closed:' date`);
      }
      if (subdir === 'superseded' && !present(fm.superseded_by)) {
        violations.push(`${p}: superseded brief requires a non-empty 'superseded_by:'`);
      }
    } else {
      // D-05 active-brief rule.
      if (!ALLOWED_ACTIVE_STATUS.includes(fm.status)) {
        violations.push(
          `${p}: active status must be one of [${ALLOWED_ACTIVE_STATUS.join(', ')}] (got '${fm.status === undefined ? '<absent>' : fm.status}')`);
      }
      // Read target_milestone, NEVER the aliased scope (Pitfall 4).
      if (!present(fm.target_milestone)) {
        violations.push(`${p}: active brief requires a non-empty 'target_milestone:'`);
      }
    }
  }

  // The rename rule (D-04). Its own throw is a violation, never a pass.
  try {
    for (const v of renameViolations(paths)) violations.push(v);
  } catch (err) {
    violations.push(`rename rule failed (${err && err.message ? err.message : err}) — refusing`);
  }

  for (const v of violations) {
    process.stderr.write(`backlog-frontmatter: ${v}\n`);
  }

  // Warnings print AFTER every violation and never touch the exit code: a
  // throw anywhere in the pass means no warnings, never a violation.
  let warnings = [];
  try { warnings = warningsPass(paths); } catch (_) { warnings = []; }
  for (const w of warnings) process.stderr.write(`${w}\n`);

  process.exitCode = violations.length > 0 ? 1 : 0; // fail-CLOSED on any violation (D-06)
}

main();
