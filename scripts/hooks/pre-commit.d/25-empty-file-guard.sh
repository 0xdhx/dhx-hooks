#!/usr/bin/env bash
# ── THIS IS A PORT (2026-10-03), NOT A SHARED FILE ─────────────────────────────────
# Copied from ~/repos/<skills-monorepo>/scripts/hooks/pre-commit.d/25-empty-file-guard.sh. Each repo owns its
# pre-commit chain, so this is a COPY: no symlink, no vendor-sync. Below the `set -uo pipefail` line
# the BODY IS BYTE-IDENTICAL to the skills leaf — `diff` the two files; any body difference is a
# defect. The measurement in WHY THE PREDICATE covered this repo too (the counts below name it).
# scripts/hooks/pre-commit.d/25-empty-file-guard.sh — refuse a candidate that turns a tracked
# NON-EMPTY file into an EMPTY one, unless the caller names that exact path.
#
# WHY THIS EXISTS. skills 0286ebf8a (2026-10-02) landed docs/troubleshooting.md EMPTY — all
# 7,986 lines. Its private-index landing built the blob through
# `git cat-file blob … | python3 … | git hash-object -w --stdin`; the python step asserted, the
# pipeline's status was hash-object's, and an empty stream was hashed and staged. The deletion
# audit (30-) DID fire, printed a patch truncated at 1,500 of 8,412 lines and said "must NOT
# retry this candidate unattended"; the caller reran the identical script 4 s later and the
# audit's token passed it. A deletion surface asks to be READ, and a reader in a hurry is the
# failure mode. This leaf asks nothing: an emptied tracked file is a RED, not a deletion to name.
#
# WHY THE PREDICATE IS EXACTLY "non-empty -> empty". Measured 2026-10-03 over every ref, with
# `git log --all --no-renames --raw` (a modification whose new blob is the empty blob and whose
# old blob is not): skills 1 of 13,239 commits (0286ebf8a itself), cross-repo 0 of 12,004,
# hooks 0 of 3,119. Zero false positives in the repos' whole history, so a hard stop costs
# nothing a legitimate commit ever needed. A SHRINK threshold was considered and rejected: no
# measurement calibrates it, and legitimate splits and rewrites remove nearly everything. A
# failed transform that emits PARTIAL output passes this leaf — that is the landing recipe's
# job to catch (docs/git-peer-safe-landing.md § the blob() exit contract), not this one's.
#
# WHAT IT DOES NOT COVER, stated: a DELETED path (git rm) — the deletion audit's domain; a new
# empty file — an addition, legitimate (e.g. __init__.py, .gitkeep); a rename whose destination
# is empty — git records it as delete + add, so the audit surfaces the delete; a path holding a
# newline cannot be named in the override. BASELINE IS CURRENT HEAD: an `--amend` that re-adds a
# path its parent had non-empty, as an empty file, reads as an addition and passes. COMMITS THAT RUN
# NO pre-commit are outside it: sequencer cherry-picks and rebases, and `git stash` (merge commits
# are covered — install-hooks.sh wires the dispatcher as pre-merge-commit too).
#
# THE OVERRIDE. DHX_ALLOW_EMPTY holds the exact repo-relative paths allowed to go empty, one per
# line. There is deliberately NO blanket off switch: a switch is what the agent that tripped the
# leaf would reach for, and naming each path keeps the decision per-file and visible in the
# command that made it. It is still a self-serve override — this leaf stops an ACCIDENT, it
# cannot stop a caller determined to empty a file.
#
# ORDERING. 25- runs before 30-deletion-audit.sh. A refusal here ends the chain, so the audit
# (report-only since 2026-10-03 — it prints the deletion set and never refuses) does not run
# for this candidate. Nothing retries a refused commit automatically: this leaf emits no
# sentinel, and no consumer of one remains.
#
# READS THE CANDIDATE. `git diff --cached` honours GIT_INDEX_FILE, so a pathspec commit's temp
# index and a private-index landing (`git hook run pre-commit` before commit-tree) are both seen.
# Pure git plumbing, no helper tool — nothing here is loaded from the working tree but this file.
#
# Probe: tests/probes/probe-empty-file-guard.sh
# Ruling: ~/repos/<skills-monorepo>/docs/decisions/2026-10-03-landing-blob-contract-and-truncated-audit-withholds-token.md

set -uo pipefail

git rev-parse --verify -q HEAD >/dev/null 2>&1 || exit 0       # initial commit: nothing to empty
[ -z "$(git ls-files --unmerged 2>/dev/null)" ] || exit 0       # leave a merge in progress alone

EMPTY_BLOB=e69de29bb2d1d6434b8b29ae775ad8c2e48c5391

# --raw -z: ":<oldmode> <newmode> <oldsha> <newsha> <status>\0<path>\0" per entry, real names.
# Read NUL-delimited from a file, never flattened to lines: a path holding a newline must not
# desynchronise the meta/path pairing for every entry after it. The file keeps git's exit status.
RAW_FILE="$(mktemp)" || { echo "pre-commit: empty-file guard: mktemp failed — refusing" >&2; exit 1; }
trap 'rm -f "$RAW_FILE"' EXIT
if ! git diff --cached --no-renames --no-relative --no-abbrev --raw -z HEAD -- > "$RAW_FILE" 2>/dev/null; then
  echo "pre-commit: empty-file guard could not read the candidate (git diff failed) — refusing" >&2
  exit 1
fi
[ -s "$RAW_FILE" ] || exit 0

allowed() {   # allowed <path> — exact line match in DHX_ALLOW_EMPTY
  local want="$1" line
  while IFS= read -r line; do
    [ "$line" = "$want" ] && return 0
  done <<< "${DHX_ALLOW_EMPTY:-}"
  return 1
}

EMPTIED=()
meta=""
while IFS= read -r -d '' tok; do
  if [ -z "$meta" ]; then meta="$tok"; continue; fi
  path="$tok"
  # meta: ":100644 100644 <old> <new> M"
  read -r _om _nm old new status <<< "${meta#:}"
  meta=""
  case "$status" in M|T) : ;; *) continue ;; esac
  [ "$new" = "$EMPTY_BLOB" ] || continue
  [ "$old" != "$EMPTY_BLOB" ] || continue
  allowed "$path" && continue
  EMPTIED+=("$path")
done < "$RAW_FILE"

[ "${#EMPTIED[@]}" -gt 0 ] || exit 0

{
  echo
  echo "pre-commit: EMPTY-FILE GUARD — this commit would EMPTY tracked file(s):"
  for p in "${EMPTIED[@]}"; do
    n="$(git cat-file -p "HEAD:$p" 2>/dev/null | wc -l)"
    printf '  %q   (%s line(s) at HEAD -> 0)\n' "$p" "$n"
  done
  echo
  echo "An emptied tracked file is almost always a failed content producer — a pipeline whose"
  echo "last stage succeeded on empty input (skills 0286ebf8a emptied 7,986 lines this way)."
  echo "Rebuild the blob and check its producer's exit status. If emptying IS intended, name each"
  echo "path:  DHX_ALLOW_EMPTY='<path>' <the same commit>   (one path per line for several)."
} >&2
exit 1
