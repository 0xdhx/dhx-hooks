#!/usr/bin/env bash
# payload-format: 2 | sources-sha256: 3369192a7369c8f471f6b762f5e9291c2a5fe2c1497e5b1b57173a0522257801 | GENERATED from cross-repo — do not hand-edit
# scripts/hooks/pre-commit.d/10-backlog-frontmatter.sh
#
# Pre-commit check — backlog brief frontmatter canonicality gate (Phase 06).
#
# The D-16 canonical convention check-path (identical across skills + cross-repo
# so the fleet scan detects it uniformly). cross-repo's content is SELF-CONTAINED
# (D-02): it shells to scripts/lib/backlog-frontmatter-validator.cjs over the
# repo-local parse-frontmatter.cjs — it does NOT delegate to skills'
# backlog-regen.cjs (which cross-repo lacks; a verbatim port would fail-OPEN inert).
#
# Validates the commit's STAGED .planning/backlog/*.md briefs, INCLUDING the
# terminal subdirs shipped/ rejected/ superseded/ (the D-04 net-new half that
# skills' check deliberately skips). Staged-scoped: pre-existing corpus drift
# authored by another session never blocks an unrelated commit.
#
# Fail-mode (D-06):
#   - node absent OR validator absent -> exit 0 (fail-OPEN; never brick the repo).
#   - a staged brief unparseable or violating the contract -> exit 1 (fail-CLOSED,
#     propagated from the validator).
#
# Staged-path capture (D-28): NUL-delimited `git diff -z ... | mapfile -d ''` —
# robust to filenames containing newlines or shell-quoting bytes. A pure-Bash
# `case` glob filters to .planning/backlog/*.md over the NUL stream, so no
# `grep` line-split is reintroduced (which would mis-split unusual filenames).
#
# Escape hatch: `git commit --no-verify`.

set -uo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || exit 0
cd "$REPO_ROOT" || exit 0

VALIDATOR="$REPO_ROOT/scripts/lib/backlog-frontmatter-validator.cjs"   # absolute: validated from a temp staged-tree cwd below
[ -f "$VALIDATOR" ] || exit 0   # fail-OPEN: validator absent (D-06)

command -v node >/dev/null 2>&1 || {
  echo "pre-commit: node not found — skipping backlog frontmatter check." >&2
  exit 0   # fail-OPEN: toolchain absent (D-06)
}

# Shared staged-blob materialization helper (factored from this leaf's former
# inline loop so 10- and 20-conventions share one implementation).
# --- INLINED materialize-staged-tree helper (foreign-tree self-containment) ---
# AUTO-GENERATED into the scaffold payload by generate-payload.sh via
# inline-helper.cjs, from cross-repo:scripts/hooks/lib/materialize-staged-tree.sh.
# Do NOT hand-edit — edit the source helper and regenerate. (The cross-repo source
# leaf SOURCES this helper; the scaffold inlines it because a target repo has no
# copy of cross-repo:scripts/hooks/lib/ to source from. Logic is byte-identical;
# only the dependency is internalized — the parallel of inline-validator.cjs.)
# cross-repo:scripts/hooks/lib/materialize-staged-tree.sh
#
# Shared pre-commit helper — materialize STAGED blobs into a throwaway temp tree
# so a leaf validates the staged *commit* content, not the working-tree files
# (closes the staged-vs-working TOCTOU). Sourced by pre-commit.d/* leaves; not
# executable on its own.
#
# Why a temp tree and NOT `git stash`: cross-repo is a SHARED working tree
# written by concurrent sessions; `refs/stash` is shared across worktrees, so a
# stash/unstash would corrupt a peer session's state (CLAUDE.md § Constraints).
# `git show :<path>` reads the staged blob straight from the index — no
# working-tree mutation, concurrency-safe.
#
# Contract:
#   materialize_staged_paths <dest_dir> <repo-rel-path>...
#     For each repo-relative path, write its STAGED blob to <dest_dir>/<path>
#     (creating parent dirs). The CALLER must already be at the repo root
#     (`git show :<path>` is index-relative to the repo root) and OWNS <dest_dir>
#     creation + the EXIT-trap cleanup. A staged blob that cannot be read is
#     fail-CLOSED: prints a blocking message on stderr and returns 1. Returns 0
#     when every path materialized.
#
# Proven origin: this is 10-backlog-frontmatter.sh's inline staged-blob loop
# (2026-05-22 hotfix) factored into one place so 10- and 20- share one
# implementation instead of two copies.

materialize_staged_paths() {
  local dest="$1"; shift
  local p
  for p in "$@"; do
    mkdir -p "$dest/$(dirname "$p")"
    # A staged blob the gate must inspect that cannot be read is fail-CLOSED.
    git show ":$p" > "$dest/$p" 2>/dev/null || {
      echo "pre-commit: cannot read staged blob for $p — blocking." >&2
      return 1
    }
  done
  return 0
}

# Staged .planning/backlog/*.md briefs (A/C/M — deletions skipped), captured
# NUL-delimited via `git diff -z ... | mapfile -d ''` and filtered with a
# pure-Bash `case` glob so terminal subdirs (shipped/ rejected/ superseded/)
# are INCLUDED (D-04 net-new) and unusual filenames (newlines, quoting bytes)
# are not mis-split (D-28). The `case` glob avoids reintroducing a `grep`
# line-split over the NUL stream.
# --no-renames is LOAD-BEARING: a `git mv` of a brief into a terminal subdir is
# the PRIMARY drift vector this gate exists to catch (manual close bypassing the
# tool). With rename detection ON, that move shows as R (excluded by ACM) and the
# moved brief would slip through unvalidated. --no-renames decomposes it into
# D (old, skipped) + A (new) so the moved brief is validated. (2026-05-22 hotfix.)
mapfile -d '' -t all_staged < <(git diff -z --cached --name-only --diff-filter=ACM --no-renames -- .planning/backlog/)
staged=()
for p in "${all_staged[@]}"; do
  case "$p" in
    .planning/backlog/*.md) staged+=("$p") ;;
  esac
done

[ "${#staged[@]}" -eq 0 ] && exit 0   # no backlog brief staged — no-op

# Validate the STAGED blob content, NOT the working-tree file (TOCTOU, 2026-05-22
# hotfix). The validator reads files by path; feeding it working files lets a bad
# STAGED brief through whenever the working copy differs (e.g. `git mv` of an
# unstaged-edited brief stages the OLD blob while the working copy looks clean).
# `git stash` is shared-tree-unsafe (refs/stash is shared across worktrees per
# CLAUDE.md), so instead mirror each staged blob into a temp tree at its
# repo-relative path (via the shared materialize_staged_paths helper) and
# validate THAT — running the validator FROM the temp tree so violations still
# report the real repo-relative path.
STAGED_TREE="$(mktemp -d)" || exit 0   # fail-OPEN: cannot make temp dir (D-06)
trap 'rm -rf "$STAGED_TREE"' EXIT
materialize_staged_paths "$STAGED_TREE" "${staged[@]}" || exit 1   # fail-CLOSED

# Non-brief-pool markers. A directory under .planning/backlog/ that is not a
# brief pool declares itself with a `.not-a-brief-pool` marker, and the
# validator's classify() skips everything under it (see NON_BRIEF_MARKER there).
# The validator runs FROM the hermetic staged tree, which holds only the staged
# briefs, so a marker that is not materialized here is invisible and the
# declaration silently does nothing. Resolved from the INDEX first — so a marker
# added in this very commit counts — falling back to HEAD for the usual case
# where it is already committed. The marker's CONTENT is not part of the
# contract; only its existence is, so an empty file is materialized.
for p in "${staged[@]}"; do
  sub="${p#.planning/backlog/}"
  case "$sub" in */*) sub="${sub%%/*}" ;; *) continue ;; esac
  marker=".planning/backlog/$sub/.not-a-brief-pool"
  [ -e "$STAGED_TREE/$marker" ] && continue
  if git cat-file -e ":$marker" 2>/dev/null || git cat-file -e "HEAD:$marker" 2>/dev/null; then
    mkdir -p "$STAGED_TREE/$(dirname "$marker")" && : > "$STAGED_TREE/$marker"
  fi
done

# Inputs for the validator's WARNINGS pass (Phase 43, CAN-10 — visibility only;
# it never changes the exit code). Passed by env so the positional argv contract
# above is unchanged:
#   BACKLOG_GATE_ADDED       the briefs ADDED in this commit (--diff-filter=A,
#                            --no-renames as above), NUL-separated, in a file in
#                            the staged tree; only added briefs draw warnings.
#   BACKLOG_GATE_REPO_ROOT   this checkout's toplevel.
#   BACKLOG_GATE_INDEX_FILE  the index the commit is built from, ABSOLUTE:
#                            GIT_INDEX_FILE when set (git may export it relative
#                            to the toplevel, which is our cwd), else this
#                            checkout's index. EMPTY when that file is not
#                            readable — a missing index makes `ls-files` succeed
#                            with an empty set, and every path would read
#                            "untracked" (brief 2026-08-08), so the validator
#                            skips its dead-key report instead.
ADDED_LIST="$STAGED_TREE/.backlog-gate-added"
: > "$ADDED_LIST"
mapfile -d '' -t all_added < <(git diff -z --cached --name-only --diff-filter=A --no-renames -- .planning/backlog/)
for p in "${all_added[@]}"; do
  case "$p" in
    .planning/backlog/*.md) printf '%s\0' "$p" >> "$ADDED_LIST" ;;
  esac
done
INDEX_FILE="${GIT_INDEX_FILE:-}"
if [ -n "$INDEX_FILE" ]; then
  case "$INDEX_FILE" in
    /*) ;;
    *) INDEX_FILE="$REPO_ROOT/$INDEX_FILE" ;;
  esac
else
  INDEX_FILE="$(git rev-parse --path-format=absolute --git-path index 2>/dev/null)" || INDEX_FILE=""
fi
if [ -z "$INDEX_FILE" ] || [ ! -f "$INDEX_FILE" ] || [ ! -r "$INDEX_FILE" ]; then
  INDEX_FILE=""
fi

# Inputs for the validator's RENAME rule (Phase 46, D-04 — this one BLOCKS). A
# brief's subject key is its frontmatter `id:` when it has one, else its filename
# stem, and subscriptions join on that key; a retitle that changes the stem of a
# brief with no `id:` reads to every subscriber exactly like a deletion. So a
# staged rename under .planning/backlog/ that changes the stem must carry the key
# the brief had BEFORE it: an id-less brief records `id: <old stem>`, and a brief
# that already had an id keeps it unchanged. The id-equality half is stricter
# than D-04's original text (which only asked an id-less brief to record its old
# stem); the operator ratified it 2026-10-25. A deliberate id change is two
# commits — the retitle keeping the id, then an id-only edit, which is not a
# rename and which this rule does not see. A folder move that keeps the stem
# (into shipped/ rejected/ superseded/, or back to the active pool) is not a
# retitle and passes this rule; the moved brief is still validated through the
# --no-renames staged list above.
#   BACKLOG_GATE_RENAMES       the staged renames, `git diff -z --name-status -M
#                              --diff-filter=R` records (R<score> NUL old NUL new
#                              NUL), in a file in the staged tree.
#   BACKLOG_GATE_RENAMES_RC    that enumeration's exit status.
#   BACKLOG_GATE_RENAMED_FROM  a sidecar root holding each renamed brief's OLD
#                              blob (from HEAD) at its old repo-relative path.
# This is a SEPARATE git call beside the load-bearing --no-renames list, never a
# change to it (turning rename detection on there would hide the moved brief
# from validation — the hazard that line's comment records). It FAILS CLOSED: a
# non-zero status, an unreadable list, a record that does not parse, or an old
# blob that cannot be read refuses the commit in the validator — a gate that
# cannot see renames must not wave a retitle through as "no renames". The status
# is captured from a plain redirect, never `mapfile < <(...)`, which discards it.
# LIMIT: git's default 50 % similarity. A retitle that also rewrites most of the
# body stages as delete + add, so it is validated as an added brief and this rule
# does not see it.
RENAMES_LIST="$STAGED_TREE/.backlog-gate-renames"
RENAMED_FROM="$STAGED_TREE/.backlog-gate-renamed-from"
git diff -z --cached --name-status -M --diff-filter=R -- .planning/backlog/ > "$RENAMES_LIST"
RENAMES_RC=$?
mkdir -p "$RENAMED_FROM"
if [ "$RENAMES_RC" -eq 0 ]; then
  mapfile -d '' -t rename_recs < "$RENAMES_LIST"
  i=0
  # Walk R<score>, old, new triples. A malformed record stops the walk here and
  # is reported by the validator, which parses the same file.
  while [ $((i + 2)) -lt "${#rename_recs[@]}" ]; do
    rstat="${rename_recs[$i]}"
    rold="${rename_recs[$((i + 1))]}"
    rnew="${rename_recs[$((i + 2))]}"
    case "$rstat" in
      R[0-9]*) ;;
      *) break ;;
    esac
    case "$rold" in
      .planning/backlog/*.md)
        case "$rnew" in
          .planning/backlog/*.md)
            mkdir -p "$RENAMED_FROM/$(dirname "$rold")"
            git cat-file blob "HEAD:$rold" > "$RENAMED_FROM/$rold"
            rblob_rc=$?
            # An old blob that cannot be read leaves NO sidecar, so the validator
            # refuses the rename rather than guessing its key.
            [ "$rblob_rc" -eq 0 ] || rm -f "$RENAMED_FROM/$rold"
            ;;
        esac
        ;;
    esac
    i=$((i + 3))
  done
fi

# The validator names each offending brief + reason on stderr (repo-relative
# paths, because we run it from the staged tree); exit code propagates
# (0 pass, 1 block — fail-CLOSED on violation, D-06).
( cd "$STAGED_TREE" && \
  BACKLOG_GATE_ADDED="$ADDED_LIST" \
  BACKLOG_GATE_REPO_ROOT="$REPO_ROOT" \
  BACKLOG_GATE_INDEX_FILE="$INDEX_FILE" \
  BACKLOG_GATE_RENAMES="$RENAMES_LIST" \
  BACKLOG_GATE_RENAMES_RC="$RENAMES_RC" \
  BACKLOG_GATE_RENAMED_FROM="$RENAMED_FROM" \
  node "$VALIDATOR" "${staged[@]}" )
