#!/usr/bin/env bash
# scripts/hooks/pre-commit.d/30-deletion-audit.sh — bind the deletion audit to git's
# real candidate instead of instructing an agent to run it.
#
# ── THIS IS A PORT (2026-09-14), NOT A SHARED FILE ─────────────────────────────────
# Ported from ~/repos/skills/scripts/hooks/pre-commit.d/30-deletion-audit.sh under the
# hooks repo's own protocol. Each repo owns its pre-commit chain, so this file is a COPY:
# no symlink, no vendor-sync — a coupling between the two copies would be the drift
# source, not a cure for it. Below the `set -uo pipefail` line the BODY IS BYTE-IDENTICAL
# to the skills leaf at its authoring SHA except for the two comment blocks named here;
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
# INTENTIONAL NON-DIVERGENCES, stated so nobody "fixes" them:
#   - ORDERING COST. The hooks dispatcher runs 05-verify-hook-patterns.sh FIRST, and
#     that leaf runs the hermetic probe tier (~2.4 min) whenever dhx/*.js or
#     tests/probes/* is staged (check #8). This leaf sits at 30-, AFTER it, so a
#     first-sight refusal on a probe-touching commit arrives after the tier. Since
#     2026-09-14 the byte-identical rerun does NOT pay it again: check #8a leaves a
#     green token keyed on the candidate PLUS a forced worktree snapshot and git-meta
#     (the tier reads the worktree, so this leaf's candidate-only key would be the
#     wrong key there) and the retry prints a hit line instead of running. The
#     filename is kept for cross-repo parity: git-safe.sh, the backlog committers'
#     retry helper, and every ruling name `30-deletion-audit.sh`.
#   - THE SENTINEL CONTRACT IS THE CONSUMER'S, NOT THIS LEAF'S. The line, its column-0
#     anchoring and its parent= field are pinned by dhx-shared/lib/git-safe.sh
#     (git_safe_commit ≥ 1.9, which `dhx-commit -C ~/repos/hooks` sources) and by the
#     skills-repo backlog committers' shared helper — the same consumers that retry a
#     commit in THIS repo. Emit the same bytes or every scripted commit here blocks on
#     first sight with no retry.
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
# ~/repos/skills/reports/2026-09-14-hooks-deletion-audit-base-rate-evidence/. This leaf
# closes that gap at the only layer that cannot be skipped.
#
# WHAT IT IS NOT. It is not a confirm gate. It asks no question and accepts an
# unchanged rerun with no input: on FIRST SIGHT of a given (HEAD, write-tree) pair it
# prints git's real candidate patch and exits non-zero; rerun the identical commit and
# it proceeds automatically. A CHANGED candidate is a new pair and is surfaced again.
# See ~/repos/skills/dhx-shared/references/confirm-gate-disposition.md — the two floors it honours are
# "never auto-proceed on a red" and "surface is not silence".
#
# WHAT IT ENFORCES, STATED HONESTLY. It forces the deletion set into context at the
# commit boundary, on every commit, before the commit is durable. It CANNOT force an
# agent to name each deletion by class — nothing can. It converts "the deletion set was
# never seen" into "the deletion set was always seen", which is a bounded gain, not the
# whole floor.
#
# WHY THE CANDIDATE, NOT A RECONSTRUCTION. During a pathspec commit
# (`git commit -- <paths>`) git hands the hook a TEMPORARY index of HEAD plus that
# commit's own pathspec, exported as GIT_INDEX_FILE. Every read below — write-tree,
# numstat, the -U0 patch — therefore describes exactly the tree about to be recorded,
# including the worktree contents a pathspec commit picks up. That closes two defects
# the skill-body recipe cannot: the before/after-staging window, and the worktree-vs-index
# gap (`git commit -- <paths>` records the WORKTREE, not the index an agent audited).
#
# THE AUTHORITY SEMANTICS (~/repos/skills/docs/decisions/2026-09-06-u0-patch-is-the-deletion-authority.md).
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
# `git diff --cached --numstat HEAD`, which is a CONSERVATIVE oracle in the safe
# direction: measured over 300 commits of this repo, numstat and the -U0 patch diverge
# on 3 of 1347 file-changes and never in the concealing direction (0 of 435 text
# file-changes carrying deletions hid a removed line from the patch). So numstat >= the
# patch's deletion set — this gate can over-fire, never under-fire.
#
# CONCURRENCY (this repo runs many sessions against one worktree). The token is
# CONTENT-ADDRESSED on (HEAD, candidate tree), so two concurrent sessions holding
# different candidates compute different keys and cannot wedge each other; there is no
# lock and nothing to contend. An abandoned commit leaves a token that green-lights only
# a BYTE-IDENTICAL candidate on the same parent, and a TTL (default 900s) expires it far
# inside the window in which HEAD moves on this tree anyway. Stale tokens are pruned on
# every run.
#
# RULED REPORT-ONLY, CONVERSION PENDING (2026-10-03). The firing record this leaf kept from
# 2026-09-07 was read once at 1,890 `surfaced` events: 94.6% landed the surfaced tree
# unchanged, at most 1.5-1.9% changed a surfaced deletion afterwards, and 65% of reruns came
# within 3 s through the scripted single retry. The leaf is ruled REPORT-ONLY — print the
# surface on every deletion-carrying commit, never refuse — and the record, its writer and
# its record-only inputs are retired
# (DEC-2026-10-03-deletion-audit-ruled-report-only-firing-record-retired). Everything below
# still describes the DEPLOYED refusing behaviour until that conversion lands.
#
# THE FIRST-SIGHT SENTINEL — a PINNED CONTRACT, not incidental output.
# A SCRIPTED caller cannot do what an interactive agent does (read the patch, rerun). It
# commits once and branches on the return code, so it reports a failed transition and hands
# the operator something that reads like a git fault. Three channels were tried and two are
# dead: a reserved EXIT CODE cannot reach any caller because git NORMALIZES hook exit status
# (a hook exiting 42 yields `git commit` rc 1; control: exit 0 yields rc 0), and bare TOKEN
# EXISTENCE cannot attribute a failure, because this leaf exits 0 on second sight so later
# leaves run — a surviving token plus a LATER leaf's refusal is indistinguishable from a
# first-sight refusal here. What survives is stderr, and it is attributable BY CONSTRUCTION:
# each `git commit` is its own process with its own stderr, so a sentinel on it cannot be
# confused with a later leaf's failure or a concurrent session's candidate.
#
# THE LINE, exactly:   DHX-DELETION-AUDIT-FIRST-SIGHT parent=<40-hex HEAD sha>
#
# THE MATCHER CONTRACT consumers pin: a stderr line whose START is the literal
# `DHX-DELETION-AUDIT-FIRST-SIGHT ` (trailing space included). ANCHORING AT COLUMN 0 IS
# LOAD-BEARING, not style: this leaf's own surface embeds a raw patch, and a commit that
# DELETES a line quoting the sentinel renders it as `-DHX-DELETION-AUDIT-FIRST-SIGHT …`.
# Every content and header line of a -U0 patch carries a prefix byte, so a bare sentinel at
# column 0 is producible by nothing but this leaf. An unanchored substring match would let a
# documentation edit forge a refusal.
#
# WHY `parent=` AND NOT `tree=`. The consumer needs two facts: that THIS leaf refused, and
# that HEAD has not moved under it. `parent` carries the second, so the retry's precondition
# reads off the one line. The candidate TREE is deliberately absent: a faithful retry re-runs
# the IDENTICAL commit with no re-staging, which presents the same tree implicitly, and a
# worktree that moved between attempts is a NEW candidate this leaf surfaces afresh — which a
# bounded single retry then correctly declines. Carrying it would add 46 chars, wrap the line,
# and answer nothing.
#
# EMITTED AFTER THE PATCH, AND THAT ORDERING IS A GUARANTEE. The sentinel is the final line
# THIS LEAF writes, so its presence implies the whole surface — scope, binary accounting,
# patch — was written. A sentinel reaching a caller WITHOUT its patch would license a retry of
# a commit whose deletion set never reached anyone, which is the exact failure the token's
# write-after-emit ordering below exists to prevent. Truncation therefore fails CLOSED: no
# sentinel, no retry.
#   AND IT IS SUPPRESSED ENTIRELY WHEN THE PATCH IS TRUNCATED (DHX_DELETION_AUDIT_CAP).
#   The sentinel licenses an unattended retry, which is only sound while the emitted surface
#   IS the deletion set; a truncated patch is not. Measured 2026-09-12 before the guard:
#   at CAP=3 on a 59-deletion candidate the retry fired, the commit LANDED, and ZERO deletion
#   lines reached the caller. The audit was automated past on exactly the big sweeps it exists
#   for. And NO TOKEN is written either (2026-10-03): a truncated candidate is refused on
#   EVERY rerun until one rerun prints the whole set — `DHX_DELETION_AUDIT_CAP=<patch lines>`
#   — which records the token like any complete first sight, so the rerun after it passes.
#   Writing the token on a truncated emission let skills 0286ebf8a land an EMPTIED 7,986-line
#   file: the leaf said "must NOT retry unattended", the caller reran the identical script
#   4 s later, and the token passed it. Ruling: DEC-2026-10-03-landing-blob-contract-and-
#   truncated-audit-withholds-token.
#
#   NOT the last line of the COMMIT's stderr, and a consumer must not assume it is. The
#   run-parts dispatcher (scripts/hooks/pre-commit) appends its own
#   `pre-commit: blocked by <leaf> (exit N)` line after whichever leaf refused, so anything
#   downstream of this leaf adds lines this leaf does not control. Match the sentinel
#   ANYWHERE in stderr, anchored at column 0 — never by reading the tail. (Measured
#   2026-09-12: a last-line probe arm went RED on the dispatcher's trailer while the leaf
#   was behaving correctly; the arm now asserts the sentinel FOLLOWS the final patch line.)
#
# EMITTED ON FIRST-SIGHT REFUSAL ONLY — never on the passing second sight. A sentinel on the
# `passed` path would assert a refusal that did not happen and break attribution outright.
#
# CONSUMERS (a reword must break all of them loudly, which the probe enforces). All of
# them live in ~/repos/skills and commit into THIS repo through the shared tooling:
#   ~/repos/skills/dhx-shared/lib/git-safe.sh          git_safe_commit >= 1.9 (dhx-commit -C ~/repos/hooks)
#   ~/repos/skills/scripts/lib/deletion-audit-retry.cjs  all FOUR backlog committers (.planning/backlog/ here)
#   ~/repos/skills/tests/probe-deletion-audit-scripted-retry.sh   pins these exact bytes
# Ruling: ~/repos/skills/docs/decisions/2026-09-12-deletion-audit-first-sight-sentinel-bounded-retry.md
#
# Probe (this repo): tests/probes/probe-deletion-audit-leaf.sh
# Ruling (this repo): docs/decisions.md 2026-09-14 row "binding deletion audit ported to the hooks pre-commit chain"
# Source ruling: ~/repos/skills/docs/decisions/2026-09-07-pre-commit-deletion-audit-binds-at-the-candidate.md
# Source leaf:   ~/repos/skills/scripts/hooks/pre-commit.d/30-deletion-audit.sh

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

# ── Deletion oracle ────────────────────────────────────────────────────────────────
# numstat: "<added>\t<deleted>\t<path>", with "-\t-\t<path>" for binary.
NUMSTAT="$(git diff --cached --no-ext-diff --no-textconv --numstat HEAD 2>/dev/null)"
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
  done < <(git diff --cached --no-ext-diff --no-textconv --name-status -z HEAD 2>/dev/null)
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
  done < <(git diff --cached --no-ext-diff --no-textconv --numstat -z HEAD 2>/dev/null)
fi

# Deletion-gated: a candidate that removes nothing has nothing for this leaf to surface.
if [ "$TEXT_DELETIONS" -eq 0 ] && [ -z "$BINARY_CHANGED" ]; then
  exit 0
fi

# ── Two-phase token, content-addressed on (HEAD, candidate tree) ───────────────────
TTL="${DHX_DELETION_AUDIT_TTL:-900}"
TOKEN_DIR="$(git rev-parse --git-path dhx-deletion-audit 2>/dev/null)"
[ -n "$TOKEN_DIR" ] || TOKEN_DIR=".git/dhx-deletion-audit"
mkdir -p "$TOKEN_DIR" 2>/dev/null || true

KEY="$(printf '%s %s' "$HEAD_SHA" "$TREE" | sha1sum 2>/dev/null | cut -d' ' -f1)"
[ -n "$KEY" ] || KEY="${HEAD_SHA}-${TREE}"
TOKEN="${TOKEN_DIR}/${KEY}"

# Prune expired tokens so an abandoned candidate cannot green-light a later identical one.
if [ -d "$TOKEN_DIR" ]; then
  find "$TOKEN_DIR" -maxdepth 1 -type f -mmin "+$(( (TTL + 59) / 60 ))" -delete 2>/dev/null || true
fi

# Second sight of an UNCHANGED candidate: the audit was surfaced, proceed with no input.
#
# The token is NOT consumed here, and its mtime is NOT refreshed. Consuming it would
# re-surface this same candidate on every retry whenever a LATER leaf (40-, 50-) blocks
# after this one passed — an audit loop with no new information in it. Leaving it lets
# TTL expire it from the moment of first sight. Nothing unrelated is green-lit by this:
# the key is content-addressed, so the only candidate a surviving token admits is a
# BYTE-IDENTICAL tree on the same parent, which is the very content already surfaced.
if [ -f "$TOKEN" ]; then
  exit 0
fi

PATCH_CAP="${DHX_DELETION_AUDIT_CAP:-1500}"
PATCH_TRUNCATED=0   # never inherited from the environment: only the emission below sets it

{
  echo
  echo "pre-commit: deletion audit — FIRST SIGHT of this candidate"
  echo "  parent HEAD    ${HEAD_SHA}"
  echo "  candidate tree ${TREE}"
  echo "  text deletions ${TEXT_DELETIONS} (numstat; conservative — never under-reports the patch)"
  echo
  echo "-- scope: every path in the candidate --"
  git diff --cached --no-color --no-ext-diff --no-textconv --stat HEAD 2>/dev/null

  if [ -n "$BINARY_CHANGED" ]; then
    echo
    echo "-- binary paths: CANNOT be named line-wise, account for these separately --"
    printf '%s' "$BINARY_CHANGED" | sed 's/^/  /'
  fi

  echo
  echo "-- which lines went: raw -U0 patch, the authority on WHICH lines went --"
  PATCH="$(git diff --cached --no-color --no-ext-diff --no-textconv --unified=0 HEAD 2>/dev/null)"
  PATCH_LINES="$(printf '%s\n' "$PATCH" | wc -l)"
  if [ "$PATCH_LINES" -gt "$PATCH_CAP" ]; then
    head -n "$PATCH_CAP" <<<"$PATCH"
    echo
    echo "  !! TRUNCATED at ${PATCH_CAP} of ${PATCH_LINES} lines — this is NOT a clean read."
    echo "  !! See the rest before committing:"
    echo "  !!   git diff --cached --no-color --no-ext-diff --no-textconv --unified=0 HEAD"
    PATCH_TRUNCATED=1
  else
    printf '%s\n' "$PATCH"
  fi

  echo
  echo "Name every '-' line above by class before proceeding. A deletion is a defect"
  if [ "${PATCH_TRUNCATED:-0}" -eq 0 ]; then
    echo "until named. This is a SURFACE, not a question: rerun the identical commit and"
    echo "it proceeds with no input. Change the candidate and it is surfaced again."
  else
    echo "until named. This candidate was NOT fully surfaced, so no rerun at this cap passes"
    echo "it. Rerun with DHX_DELETION_AUDIT_CAP=${PATCH_LINES} to print the whole set; the rerun"
    echo "after THAT complete surface proceeds."
  fi

  # THE SENTINEL — the machine-readable half, emitted AFTER the patch so its presence
  # implies the whole surface above it was written. See THE FIRST-SIGHT SENTINEL in the
  # header for the matcher contract, the column-0 anchoring requirement and the consumer
  # list. Do not reword, reorder, or emit on the `passed` path without updating every
  # consumer.
  #
  # SUPPRESSED WHEN THE PATCH WAS TRUNCATED, and this is the guarantee, not an edge case.
  # The sentinel licenses a scripted caller to retry ONCE without human input. That is only
  # sound while the emitted surface IS the deletion set — and a truncated patch is by
  # definition not. Measured 2026-09-12 before this guard existed: at
  # DHX_DELETION_AUDIT_CAP=3 on a 59-deletion candidate, the retry fired, the commit LANDED,
  # and ZERO deletion lines reached the caller — only the `NOT a clean read` warning. The
  # audit had been fully automated past on exactly the sweeps it exists for. So: no complete
  # surface, no sentinel, no retry. The caller reports a failed commit, the warning above
  # says why, and a human reads the rest. Interactive callers get the same refusal: the
  # token is withheld below too (2026-10-03), so only a COMPLETE surface opens the rerun.
  if [ "${PATCH_TRUNCATED:-0}" -eq 0 ]; then
    echo
    printf 'DHX-DELETION-AUDIT-FIRST-SIGHT parent=%s\n' "$HEAD_SHA"
  else
    echo
    echo "  !! NO first-sight sentinel emitted: the patch above is TRUNCATED, so a scripted"
    echo "  !! caller must NOT retry this candidate unattended — and no pass token was"
    echo "  !! recorded, so an identical rerun is refused again. Print the whole set with"
    echo "  !!   DHX_DELETION_AUDIT_CAP=${PATCH_LINES} <the same commit>"
    echo "  !! then rerun once more after reading it."
  fi
} >&2

# Write the token only AFTER the surface has actually been emitted, and only when that
# surface was COMPLETE. Writing it first, or after a truncated emission, means a crashed
# or truncated emission still green-lights the rerun — a commit that never saw its own
# deletion set, recorded as though it had. Until 2026-10-03 the truncated case did exactly
# that, and an identical rerun 4 s later landed skills 0286ebf8a with a 7,986-line file
# emptied. A truncated candidate stays refused until a rerun with the cap raised prints it
# whole (DEC-2026-10-03-landing-blob-contract-and-truncated-audit-withholds-token).
if [ "${PATCH_TRUNCATED:-0}" -eq 0 ]; then
  : > "$TOKEN" 2>/dev/null || true
fi

exit 1
