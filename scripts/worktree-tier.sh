#!/usr/bin/env bash
# scripts/worktree-tier.sh — run the hermetic probe tier, or a command you name, against the commit checked
# out in THIS linked worktree.
#
# WHY. Sixteen of the tier's probes name a file of the primary checkout as their subject
# (HOOK="/home/dhx/repos/hooks/dhx/...") and more reach the deployed copy through ~/.claude/hooks, so
# `scripts/run-probes.sh` started in a linked worktree tests those files and not the worktree's. A broken hook
# reads green there (observed 2026-12-12: an early `exit 0` committed in a worktree's dhx-grep-fn-cap.sh).
# This runs the worktree's HEAD inside scripts/sealed-run.sh, mounted over the primary's path, so both routes
# reach the worktree's committed bytes. The primary's files are never touched.
#
# Usage, from anywhere inside the worktree:
#   bash scripts/worktree-tier.sh                      the hermetic tier, 8 probes at a time, as the validation
#                                                      worker runs it (4 to 9 minutes); waits its turn in the
#                                                      box-wide suite queue first (SUITE_QUEUE=off skips it)
#   bash scripts/worktree-tier.sh -- <command> [args]  that command instead, in the jail, cwd = the repo root;
#                                                      no queue, so name a light one, e.g.
#       ... -- bash scripts/run-probes.sh --filter SAFE_FOR_LIVE=yes --only probe-grep-fn-cap.sh
#
# REFUSES a dirty worktree, untracked files included: the jail holds a commit, so an uncommitted edit would go
# untested. A file git is told not to watch (assume-unchanged, skip-worktree) is refused too. Checked again after
# a queue wait. It also refuses when the current directory belongs to another
# checkout than this copy of the script, since either could be the one you meant.
#
# THE BASE is where the worktree's branch left the primary's HEAD (their merge base), so inside the jail HEAD is
# that commit and the staged set ($DHX_SEALED_STAGED, `git diff --cached`) is everything the branch changes, as a
# merge would bring it. With sealed-run.sh's default base, HEAD^1, a hook added two commits ago reads MISS in
# scripts/verify-hooks.sh instead of pending (reproduced 2026-12-12).
#
# The worktree's own runner judges (the worker judges main with the validated copy, so a commit that breaks the
# runner into always passing is caught there, not here).
#
# Exit: the command's status; for the tier 0 green, 1 blocked, 3 only timeouts or outside kills (tier-run.sh).
#       2 refused, nothing run. 75 the suite queue refused, nothing run. The last stderr line names the commit.
# Cells: tests/probes/probe-sealed-run.sh (j).
set -uo pipefail
TAG=worktree-tier
refuse() { echo "$TAG: $1; nothing was run" >&2; exit 2; }

if [ $# -gt 0 ]; then
  [ "$1" = -- ] && [ $# -gt 1 ] || refuse "unexpected argument '$1' (usage: worktree-tier.sh [-- <command> [args...]])"
  shift
fi

# A caller's GIT_* would point every lookup below at the caller's repository.
unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_PREFIX

TOP="$(git rev-parse --show-toplevel 2>/dev/null)" || refuse "the current directory is not in a git checkout"
SELF="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel 2>/dev/null)" || SELF=""
[ "$TOP" = "$SELF" ] || refuse "this script belongs to ${SELF:-no git checkout} but the current directory is in $TOP; run the copy in the worktree you want tested"
COMMON="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || refuse "cannot read the common git dir"
case "$COMMON" in
  */.git) PRIMARY="${COMMON%/.git}" ;;
  *) refuse "the common git dir $COMMON is not <primary>/.git, so the primary's path is unknown" ;;
esac

# require_clean — HEAD into $SHA, or refuse naming every path to commit or remove, both kinds in one message.
require_clean() {
  local dirty hidden
  dirty="$(git -C "$TOP" status --porcelain --untracked-files=all)" || refuse "git status failed in $TOP"
  # A file flagged assume-unchanged (a lowercase tag) or skip-worktree (S) can be edited with status still silent.
  hidden="$(git -C "$TOP" ls-files -v | grep -E '^([a-z]|S) ')"
  if [ -n "$dirty" ]; then
    echo "$TAG: $TOP has changes no commit holds, and only its HEAD commit would be tested. Commit or remove:" >&2
    printf '%s\n' "$dirty" >&2
  fi
  if [ -n "$hidden" ]; then
    echo "$TAG: git status never reports an edit to these files in $TOP. Clear the flag (S: git update-index --no-skip-worktree <file>; a lowercase letter: --no-assume-unchanged), then commit or remove any edit git status shows:" >&2
    printf '%s\n' "$hidden" >&2
  fi
  [ -z "$dirty$hidden" ] || refuse "the worktree is not clean"
  SHA="$(git -C "$TOP" rev-parse --verify -q 'HEAD^{commit}')" || refuse "$TOP has no HEAD commit"
}
require_clean

OUT=""
if [ $# -eq 0 ]; then
  SQ_LIB="$HOME/.claude/dhx-shared/lib/suite-queue.sh"
  # Taken in this shell, never in $( ): the lock lives as long as the shell that took it.
  # shellcheck source=/dev/null
  if [ -f "$SQ_LIB" ] && . "$SQ_LIB" && declare -F sq_acquire >/dev/null; then
    np="$(git -C "$TOP" ls-files tests/probes | grep -cE '^tests/probes/probe-[^/]*\.(js|sh)$')"
    sq_acquire "hooks: worktree tier" - - "$np" 8
    if [ "${SQ_STATUS:-}" = refused ]; then
      echo "$TAG: the suite queue refused: ${SQ_REFUSAL:-no reason given}; nothing was run" >&2
      exit 75
    fi
  else
    echo "$TAG: $SQ_LIB not usable; running without the box-wide queue" >&2
  fi
  require_clean
  OUT="$(mktemp -d -t worktree-tier.XXXXXX)" && [ -d "$OUT" ] || refuse "mktemp -d failed under TMPDIR"
  trap 'rm -rf -- "${OUT:?}"' EXIT
  set -- bash scripts/tier-run.sh --repo "$PRIMARY" --runner scripts/run-probes.sh --out "$OUT" --jobs 8
fi

# No base of our own (a branch with no commit yet, unrelated histories): sealed-run.sh's default.
BASE_ARG=()
BASE="$(git -C "$TOP" merge-base "$SHA" "$(git -C "$PRIMARY" rev-parse HEAD 2>/dev/null)" 2>/dev/null)" || BASE=""
if [ -n "$BASE" ] && [ "$BASE" != "$SHA" ]; then BASE_ARG=(--base "$BASE"); fi

bash "$TOP/scripts/sealed-run.sh" --primary "$PRIMARY" --commit "$SHA" ${BASE_ARG[@]+"${BASE_ARG[@]}"} -- "$@"
RC=$?
# The per-probe files go at exit, so a red's own output is printed now.
if [ -n "$OUT" ] && [ "$RC" -ne 0 ] && [ -f "$OUT/results.tsv" ]; then
  awk -F'\t' '$2 != "pass" && $2 != "skip" { print $1 }' "$OUT/results.tsv" | while IFS= read -r name; do
    printf '\n===== %s =====\n' "$name"
    cat "$OUT/p/$name.out"
  done
fi
echo "$TAG: exit $RC for commit $SHA of $TOP" >&2
exit "$RC"
