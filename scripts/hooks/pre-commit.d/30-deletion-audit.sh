#!/usr/bin/env bash
# scripts/hooks/pre-commit.d/30-deletion-audit.sh — bind the deletion audit to git's
# real candidate instead of instructing an agent to run it.
#
# ── THIS IS A PORT (2026-09-14), NOT A SHARED FILE ─────────────────────────────────
# Ported from ~/repos/<skills-monorepo>/scripts/hooks/pre-commit.d/30-deletion-audit.sh under the
# hooks repo's own protocol. Each repo owns its pre-commit chain, so this file is a COPY:
# no symlink, no vendor-sync — a coupling between the two copies would be the drift
# source, not a cure for it. Below the `set -uo pipefail` line the BODY IS BYTE-IDENTICAL
# to the skills leaf at its authoring SHA (last re-synced 2026-10-21 to skills 92c4e6672,
# the DHX_LANDING_BASE candidate base and its annotated-tag refusal) except for the comment differences listed here;
# `diff` the two files to check — every difference must be one of these, or a defect:
#   1. THIS block and the WHY THIS EXISTS measurement: the hooks-repo base rate below
#      was re-measured over hooks-repo transcripts, never inherited from skills'.
#   2. The fixture exemption comment (§ Opt-out): the hooks probe suite has no shared
#      tests/lib.sh. Its fixtures COPY THE DISPATCHER PLUS NAMED LEAVES, never the
#      whole tree (probe-backlog-frontmatter-gate.sh copies pre-commit + the 10- leaf;
#      probe-red-debt-pairing.sh writes its own .git/hooks/pre-commit), so no fixture
#      carries this leaf today. scripts/run-probes.sh still exports
#      DHX_DELETION_AUDIT=off for every probe it runs, so a future fixture that installs
#      the WHOLE chain (e.g. via scripts/install-hooks.sh on a clone) stays exempt by
#      construction; tests/probes/probe-deletion-audit-leaf.sh is the one probe that
#      must watch this leaf fire and unsets it.
#   3. The Probe/Ruling pointers at the end of this header.
#   4. Every comment that names a skills file or ruling is qualified as skills': a
#      `~/repos/<skills-monorepo>/` path prefix or a `skills` qualifier (confirm-gate-disposition.md,
#      the u0-patch authority ruling, the report-only DEC and hooks' own 2026-09-14
#      refusal start beside skills' date in § REPORT-ONLY, commit-forwarding-stderr.cjs
#      and git-safe in § CONSUMERS, docs/git-peer-safe-landing.md, the 2026-10-03
#      backlog brief and the landing-base DEC in § The candidate's base).
# INTENTIONAL NON-DIVERGENCES, stated so nobody "fixes" them:
#   - ORDERING. The hooks dispatcher runs 05-verify-hook-patterns.sh FIRST, and that leaf
#     runs the hermetic probe tier (~2.4 min) whenever dhx/*.js or tests/probes/* is
#     staged (check #8). This leaf sits at 30-, AFTER it. It never refuses (report-only
#     since 2026-10-03), so a probe-touching commit pays the tier once and lands. The
#     filename is kept for cross-repo parity with the skills leaf and every ruling.
#
# WHY THIS EXISTS. /dhx:skills Step 5a and /dhx:hooks Step 4a require an agent to
# enumerate every deleted line from a raw zero-context patch and name each by class,
# with an unnamed deletion counting as a red. Check 4 in each verification file pins
# that prose. None of it BINDS: every one of those checks asserts that TEXT EXISTS in
# a markdown file, and the thing deciding whether to execute the instruction is the
# same agent the instruction addresses. RE-MEASURED FOR THIS REPO on 2026-09-14 (the
# skills number was not inherited): over hooks-repo transcripts 2026-08-30..2026-09-14,
# of 42 authored commits to ~/repos/hooks inside /dhx:hooks sessions after Step 4a shipped,
# 17 (40.5%) ran the mandated -U0 enumeration, 3 (7.1%) substituted a bare --stat/--numstat
# count (the anti-pattern the floor names by name), and 22 (52.4%) committed with no
# staged-diff surface at all; every one of the 7 library-generated commits (prompt
# closeout, report close) surfaced nothing. Skills measured 32.5/4.6/62.9 over 151 —
# similar, not materially different, so the port ships at full scope. Evidence:
# ~/repos/<skills-monorepo>/reports/2026-09-14-hooks-deletion-audit-base-rate-evidence/. This leaf
# closes that gap at the only layer that cannot be skipped.
#
# WHAT IT IS NOT. It is not a gate. It REPORTS: every deletion-carrying candidate gets its
# real -U0 deletion patch printed to stderr, and the commit proceeds (exit 0, always).
# There is no refusal, no pass token and no machine-readable sentinel, so there is nothing
# for a caller to rerun or retry. See ~/repos/<skills-monorepo>/dhx-shared/references/confirm-gate-disposition.md —
# the floor it honours is "surface is not silence".
#
# WHAT IT ENFORCES, STATED HONESTLY. It forces the deletion set into the committing
# agent's output at the commit boundary, on every commit. It CANNOT force an agent to read
# it or name each deletion by class — nothing can, and a successful commit's output is the
# easiest kind to skim, which is why the surface opens with a one-line summary and
# /dhx:skills Step 5a / /dhx:hooks Step 4a say to read it on rc 0 too. It converts "the
# deletion set was never shown" into "the deletion set was always shown".
#
# WHY THE CANDIDATE, NOT A RECONSTRUCTION. During a pathspec commit
# (`git commit -- <paths>`) git hands the hook a TEMPORARY index of HEAD plus that
# commit's own pathspec, exported as GIT_INDEX_FILE. Every read below — write-tree,
# numstat, the -U0 patch — therefore describes exactly the tree about to be recorded,
# including the worktree contents a pathspec commit picks up. That closes two defects
# the skill-body recipe cannot: the before/after-staging window, and the worktree-vs-index
# gap (`git commit -- <paths>` records the WORKTREE, not the index an agent audited).
#
# THE AUTHORITY SEMANTICS (~/repos/<skills-monorepo>/docs/decisions/2026-09-06-u0-patch-is-the-deletion-authority.md).
# The -U0 patch is the authority on WHICH lines went; --stat/--shortstat are scale. This
# leaf therefore emits the patch RAW and performs NO mechanical stat-vs-patch comparison.
# A leaf that redded whenever a stat total exceeded the patch's `-` count would
# mechanically re-create the exact false red that ruling removed, and this time the
# author could not clear it by reading. Two structural notes:
#   - SCOPE BOUND: not applicable here, by construction. That bound exists because the
#     skill-body recipe pathspecs the patch while leaving the stat commands unscoped. This
#     leaf audits the WHOLE candidate with no pathspec, so a file staged outside an
#     expected set cannot hide — it appears in the emitted patch like any other.
#   - BINARY BOUND: a path git renders `Binary files ... differ` emits no `-` lines and
#     cannot be named line-wise. Those paths are reported SEPARATELY and by name, as the
#     ruling requires them to be accounted separately rather than silently absorbed.
#
# THE DELETION GATE. Deletion-free candidates exit 0 in silence. Firing is keyed on
# `git diff --cached --numstat <base>` (HEAD, or a landing's DHX_LANDING_BASE — see § The
# candidate's base below), which is a CONSERVATIVE oracle in the safe
# direction: measured over 300 commits of this repo, numstat and the -U0 patch diverge
# on 3 of 1347 file-changes and never in the concealing direction (0 of 435 text
# file-changes carrying deletions hid a removed line from the patch). So numstat >= the
# patch's deletion set — this gate can over-fire, never under-fire.
#
# REPORT-ONLY SINCE 2026-10-03 (skills DEC-2026-10-03-deletion-audit-report-only-conversion). From
# 2026-09-14 (skills: 2026-09-07) this leaf REFUSED the first commit of each (HEAD, candidate tree) pair, kept a
# content-addressed pass token, and emitted a column-0 first-sight sentinel on which
# git-safe (git_safe_commit 1.9-1.11) and the backlog committers retried once. Its firing
# record, read at 1,890 refusals, showed 94.6% landing the surfaced tree unchanged, at most
# 1.5-1.9% changing a surfaced deletion afterwards, and a median 1 s rerun — the refusal
# bought a round trip, and its machinery let a blind rerun land an emptied file and kept a
# private-index landing from converging. Token, sentinel and every retry consumer are gone.
# Emptying a tracked file is still REFUSED, by a separate leaf: 25-empty-file-guard.sh.
#
# CONSUMERS. Anything that runs `git commit` and wants the deletion set to reach a reader
# must forward the commit's stderr on SUCCESS, not only on failure — a report-only surface
# rides on a commit that lands. The backlog committers do it through
# skills scripts/lib/commit-forwarding-stderr.cjs; skills git-safe streams stderr straight through.
#
# Probe (this repo): tests/probes/probe-deletion-audit-leaf.sh
# Ruling (this repo): docs/decisions.md 2026-09-14 row "binding deletion audit ported to the hooks pre-commit chain"
# Source rulings: ~/repos/<skills-monorepo>/docs/decisions/2026-09-07-pre-commit-deletion-audit-binds-at-the-candidate.md
#   (why the candidate); ~/repos/<skills-monorepo> DEC-2026-10-03-deletion-audit-report-only-conversion (why report-only);
#   ~/repos/<skills-monorepo> DEC-2026-10-21-deletion-audit-reads-the-landing-base (why DHX_LANDING_BASE, not the live HEAD).
# Source leaf:   ~/repos/<skills-monorepo>/scripts/hooks/pre-commit.d/30-deletion-audit.sh

set -uo pipefail

# ── Opt-out ────────────────────────────────────────────────────────────────────────
# A fixture commit is not an authored work commit and has no audit to bind. In THIS repo
# no probe fixture carries this leaf today (fixtures copy the dispatcher plus named
# leaves — see the PORT block above), but scripts/run-probes.sh exports
# DHX_DELETION_AUDIT=off for every probe it runs so a future whole-chain fixture stays
# exempt by construction. That runner export is the ONLY sanctioned use;
# tests/probes/probe-deletion-audit-leaf.sh unsets it because it must watch this leaf fire.
case "${DHX_DELETION_AUDIT:-}" in
  off|0|skip) exit 0 ;;
esac

# ── Guards: nothing to audit ───────────────────────────────────────────────────────
# Initial commit — no HEAD, so every path is an addition and no deletion is possible.
git rev-parse --verify -q HEAD >/dev/null 2>&1 || exit 0

# Unmerged index — `git write-tree` cannot produce a candidate and a partial commit is
# refused by git anyway. Leave the merge machinery alone.
if [ -n "$(git ls-files --unmerged 2>/dev/null)" ]; then
  exit 0
fi

TREE="$(git write-tree 2>/dev/null)" || exit 0
[ -n "$TREE" ] || exit 0
HEAD_SHA="$(git rev-parse --verify HEAD 2>/dev/null)" || exit 0

# ── The candidate's base: DHX_LANDING_BASE, else HEAD ───────────────────────────────
# A private-index landing (~/repos/<skills-monorepo>/docs/git-peer-safe-landing.md) builds its candidate on the HEAD it
# read at the top of an attempt and runs this chain itself, handing that base over as
# DHX_LANDING_BASE. A peer that commits while the chain runs moves the LIVE HEAD past it, and a
# `… HEAD` read would then diff the candidate against the peer's tree: the surface printed the
# peers' commits reversed as this landing's own deletions (measured 2026-10-03, 9 files / 89
# deletions for a 16-deletion landing; ~/repos/<skills-monorepo>/.planning/backlog/2026-10-03-private-index-landing-does-
# not-converge-behind-a-slow-pre-commit-tier.md). So EVERY candidate read below diffs against
# BASE. DHX_LANDING_BASE is honoured only when it is a full object id (40 or 64 lowercase hex)
# naming a commit that is HEAD or an ancestor of HEAD; set but unusable, it is IGNORED with one
# warning line on stderr (printed even for a deletion-free candidate) and BASE is HEAD — today's
# behaviour. Unset or empty: BASE is HEAD, silently. The leaf never refuses on it (report-only).
# Contract: skills DEC-2026-10-21-deletion-audit-reads-the-landing-base.
BASE="$HEAD_SHA"
if [ -n "${DHX_LANDING_BASE:-}" ]; then
  _lb="$DHX_LANDING_BASE"; _why=""
  case "${#_lb}:$_lb" in
    *:*[!0-9a-f]*) _why="not a full commit id" ;;
    40:*|64:*)
      if [ "$(git cat-file -t "$_lb" 2>/dev/null)" != commit ]; then _why="names no commit in this repository"   # -t, not -e ^{commit}: that peels an annotated tag
      elif ! git merge-base --is-ancestor "$_lb" "$HEAD_SHA" 2>/dev/null; then _why="is not HEAD or an ancestor of HEAD ${HEAD_SHA}"
      else BASE="$_lb"; fi ;;
    *) _why="not a full commit id" ;;
  esac
  [ -z "$_why" ] || printf 'pre-commit: deletion audit: DHX_LANDING_BASE=%q ignored (%s) - the candidate is read against HEAD %s\n' \
    "$_lb" "$_why" "$HEAD_SHA" >&2
fi

# ── Deletion oracle ────────────────────────────────────────────────────────────────
# numstat: "<added>\t<deleted>\t<path>", with "-\t-\t<path>" for binary.
NUMSTAT="$(git diff --cached --no-ext-diff --no-textconv --numstat "$BASE" 2>/dev/null)"
[ -n "$NUMSTAT" ] || exit 0

TEXT_DELETIONS=0
BINARY_PATHS=""
while IFS=$'\t' read -r added deleted path; do
  [ -n "${path:-}" ] || continue
  if [ "$added" = "-" ] || [ "$deleted" = "-" ]; then
    BINARY_PATHS="${BINARY_PATHS}${path}"$'\n'
  else
    case "$deleted" in
      ''|*[!0-9]*) : ;;
      *) TEXT_DELETIONS=$(( TEXT_DELETIONS + deleted )) ;;
    esac
  fi
done <<< "$NUMSTAT"

# A binary path only matters here if it can CARRY a deletion — a pure addition cannot.
#
# REAL PATHNAMES ONLY, via -z. The numstat read above is NOT -z, so git QUOTES any path it
# deems unsafe for a terminal — a non-ASCII byte, a double quote, a backslash, a control
# byte — and renders it as "caf\303\251.bin". That rendered string is not a pathspec: fed
# back to git it matches nothing, the status reads EMPTY, and the branch below files the
# binary as a pure addition. Measured 2026-09-14 (close-gate refutation of the hooks-repo
# port, executed counterexample): a MODIFIED binary named café.bin committed at rc 0 with
# no surface at all, while plain.bin in the same candidate was caught. So the status map and
# the binary set are both read -z, one pass each, and joined by the real name. A rename in
# -z output carries its two paths as the two tokens after the status / count token.
BINARY_CHANGED=""
if [ -n "$BINARY_PATHS" ]; then
  declare -A _bst=()
  _st=""; _p1=""
  while IFS= read -r -d '' _tok; do
    if [ -z "$_st" ]; then _st="$_tok"; _p1=""; continue; fi
    case "$_st" in
      R*|C*)
        if [ -z "$_p1" ]; then _p1="$_tok"; continue; fi
        _bst["$_p1"]="$_st"; _bst["$_tok"]="$_st"; _st=""; _p1="" ;;
      *) _bst["$_tok"]="$_st"; _st="" ;;
    esac
  done < <(git diff --cached --no-ext-diff --no-textconv --name-status -z "$BASE" 2>/dev/null)
  # EVERY token is read RAW (IFS empty, -r, NUL delimiter). Under -z the only byte a pathname
  # cannot contain is NUL, so a TAB, a newline, a quote, a backslash, a DEL or a leading space
  # are all legal path bytes here — and `IFS=$'\t' read` would split a path on its tab, which
  # is exactly how the round-2 close-gate counterexample ($'sub\té.bin', a pure rename) got
  # past this oracle. Only the COUNT token is structured: `<add>\t<del>\t<path>` for an
  # ordinary entry, `<add>\t<del>\t` (empty path) followed by two bare path tokens for a
  # rename or copy. The counts never contain a tab, so the path is everything after the
  # SECOND tab, taken by prefix-strip rather than by field splitting.
  _rn=0; _bina=""; _bind=""
  while IFS= read -r -d '' _tok; do
    if [ "$_rn" -gt 0 ]; then
      # rename/copy continuation: this whole token IS a path (source first, then destination)
      _rn=$(( _rn - 1 ))
      [ "$_rn" -eq 0 ] || continue          # skip the source; the destination is the live path
      _p="$_tok"; _a="$_bina"; _d="$_bind"
    else
      _a="${_tok%%$'\t'*}"; _rest="${_tok#*$'\t'}"
      _d="${_rest%%$'\t'*}"; _p="${_rest#*$'\t'}"
      if [ -z "$_p" ]; then _rn=2; _bina="$_a"; _bind="$_d"; continue; fi
    fi
    [ "$_a" = "-" ] || [ "$_d" = "-" ] || continue
    st="${_bst[$_p]:-}"
    case "$st" in
      A|'') : ;;
      *)
        # Name it UNAMBIGUOUSLY. The surface is newline-delimited, so a path carrying a
        # control byte (TAB, LF, DEL, …) is rendered in bash's $'…' form; every other name
        # is printed raw, as the operator would type it.
        case "$_p" in
          *[[:cntrl:]]*) _disp="$(printf '%q' "$_p")" ;;
          *)             _disp="$_p" ;;
        esac
        BINARY_CHANGED="${BINARY_CHANGED}${_disp} (${st})"$'\n' ;;
    esac
  done < <(git diff --cached --no-ext-diff --no-textconv --numstat -z "$BASE" 2>/dev/null)
fi

# Deletion-gated: a candidate that removes nothing has nothing for this leaf to surface.
if [ "$TEXT_DELETIONS" -eq 0 ] && [ -z "$BINARY_CHANGED" ]; then
  exit 0
fi

PATCH_CAP="${DHX_DELETION_AUDIT_CAP:-1500}"
PATCH="$(git diff --cached --no-color --no-ext-diff --no-textconv --unified=0 "$BASE" 2>/dev/null)"
PATCH_LINES="$(printf '%s\n' "$PATCH" | wc -l)"
FILES_TOUCHED="$(git diff --cached --no-ext-diff --no-textconv --name-only "$BASE" 2>/dev/null | wc -l)"

{
  echo
  # THE SUMMARY LINE leads, because the commit LANDS: a successful commit's output is the
  # one most likely to be skimmed, and this line is the part a skim still reads.
  echo "pre-commit: deletion audit (report-only, the commit proceeds) — ${TEXT_DELETIONS} deleted line(s) across ${FILES_TOUCHED} file(s); read the set below"
  if [ "$BASE" = "$HEAD_SHA" ]; then
    echo "  parent HEAD    ${HEAD_SHA}"
  else
    echo "  parent base    ${BASE} (DHX_LANDING_BASE: the commit this candidate was built on)"
    echo "  live HEAD      ${HEAD_SHA} ($(git rev-list --count "${BASE}..${HEAD_SHA}" 2>/dev/null || echo '?') commit(s) past the base, landed while this chain ran; their changes are NOT in the set below)"
  fi
  echo "  candidate tree ${TREE}"
  echo
  echo "-- scope: every path in the candidate --"
  git diff --cached --no-color --no-ext-diff --no-textconv --stat "$BASE" 2>/dev/null

  if [ -n "$BINARY_CHANGED" ]; then
    echo
    echo "-- binary paths: CANNOT be named line-wise, account for these separately --"
    printf '%s' "$BINARY_CHANGED" | sed 's/^/  /'
  fi

  echo
  echo "-- which lines went: raw -U0 patch, the authority on WHICH lines went --"
  if [ "$PATCH_LINES" -gt "$PATCH_CAP" ]; then
    head -n "$PATCH_CAP" <<<"$PATCH"
    echo
    # THE FOOTER NAMES IMMUTABLE REFS. The commit lands right after this leaf, so a
    # `git diff --cached` recipe would be EMPTY by the time anyone runs it. The parent sha
    # and the candidate tree (written by `git write-tree` above) stay valid afterwards.
    echo "  !! TRUNCATED at ${PATCH_CAP} of ${PATCH_LINES} lines. The full set, still valid after this commit lands:"
    echo "  !!   git diff --no-color --no-ext-diff --no-textconv --unified=0 ${BASE} ${TREE}"
  else
    printf '%s\n' "$PATCH"
  fi

  echo
  echo "Name every '-' line above by class. A deletion is a defect until named — and this"
  echo "commit is landing, so an unnamed deletion is fixed with a NEW commit, not a rerun."
} >&2

exit 0
