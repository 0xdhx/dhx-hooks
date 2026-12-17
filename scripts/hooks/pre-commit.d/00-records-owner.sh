#!/usr/bin/env bash
# scripts/hooks/pre-commit.d/00-records-owner.sh — refuse a commit to the hooks repo's `main` on a machine
# that is not the records owner.
#
# WHY. Two machines (DhxZ790 and Dhx-X870E) share the records, and a machine-local mark
# (~/.config/dhx/records-owner) names the one that may write them. After the cutover the owner pushes `main`
# of cross-repo, skills and hooks on a timer and the other machine only fast-forwards. A commit made on the
# non-owner's hooks `main` forks the two histories and stalls that sync, and hooks delivery follows `main`.
# Operator ruling 2026-12-17 (typed, cross-repo session 8398468c; recorded in cross-repo
# docs/prompts/2026-12-16-dhx-x870e-migration-prompt.md part 2): refuse it, as cross-repo does. Mirror of cross-repo
# scripts/hooks/pre-commit.d/02-records-owner.sh; the mark's contract is the header of cross-repo
# scripts/lib/records-owner.cjs.
#
# WHAT IT DOES. When this machine is not the records owner (or the mark is malformed), HEAD is the branch
# `main`, and the repository's common git dir lies under $HOME/repos/hooks (the primary and every linked
# worktree of it), the commit is refused with exit 68 and the message names the owner, this host, the ssh
# command and the mark. With no mark file it passes silently, which is every commit today.
#
# WHY A TARGET AND NOT THE MARK ALONE. cross-repo's live roots do not include this repo, so the leaf passes
# its own root ($HOME/repos/hooks) and the common git dir as the target. A fixture repository that runs this
# chain from a mktemp clone on `main` (tests/probes/probe-pre-commit-stale-index-guard.sh WIRING clones this
# repo with `git clone --shared` and commits on its `main`) lies outside that root and is never refused; on
# the mark alone it would be, and the probe tier would turn red on the non-owner machine.
#
# WHICH EVENTS. Git reaches this leaf for `pre-commit` and `pre-merge-commit` alike: core.hooksPath is the
# fleet dispatcher (/usr/local/libexec/fleet-machinery/dispatcher/_chain.sh, one link per event), which
# chains to <common-dir>/hooks/<event>; both are copies of scripts/hooks/gate-loader.sh, which runs HEAD's
# scripts/hooks/pre-commit from a snapshot, and that dispatcher runs every leaf in glob order. So a
# one-step `git merge --no-ff lane` on the non-owner's `main` is refused too. The loader runs the dispatcher
# by its own path, so HOOK_EVENT reads `pre-commit` for a merge as well and the message says "commit" for
# both. A FAST-FORWARD (`git pull --ff-only`) creates no commit and runs neither hook, which is how the
# owner's commits reach the other machine's `main`.
#
# WHAT IT DOES NOT COVER (the residual gap, as in cross-repo): a local fast-forward of a lane into `main` on
# the non-owner (`git merge --ff-only lane`, `git branch -f main`, `update-ref`); commits that run no
# pre-commit (cherry-pick, revert, rebase, am, `--no-verify`, plumbing landings); a detached-HEAD commit
# later moved onto `main` by a ref update. Like every leaf here it binds from the commit AFTER the one
# that lands it (the gate runs HEAD's committed leaves).
#
# ORDER. 00-: before every other leaf, so a refused commit costs one source and a read, and nothing
# heavier runs for a commit that cannot land.
#
# THE LIB. The mark is read through cross-repo's shell twin at its primary path,
# $HOME/repos/cross-repo/scripts/lib/records-owner.sh (cross-repo is checked out there on both machines).
# It is sourced, never copied: a third copy of the contract would drift. A missing or incomplete lib passes
# the commit: silently when there is no mark file either (nothing to enforce), with one WARN line when there is.
#
# Escape hatch for a deliberate hand repair: git commit --no-verify (skips every pre-commit check).
#
# Probe: tests/probes/probe-records-owner-leaf.sh

set -uo pipefail

[ -n "${HOME:-}" ] || exit 0
HOOKS_ROOT="$HOME/repos/hooks"
LIB="$HOME/repos/cross-repo/scripts/lib/records-owner.sh"
lib_unusable() {   # $1: why. Passes the commit: silently with no mark, one WARN line with one.
  local mark="${DHX_RECORDS_OWNER_FILE:-$HOME/.config/dhx/records-owner}"
  if [ -e "$mark" ] || [ -L "$mark" ]; then
    echo "pre-commit 00-records-owner: WARN: $LIB $1; the records-owner check did not run" >&2
  fi
  exit 0
}
[ -f "$LIB" ] || lib_unusable "is missing"
# shellcheck source=/dev/null
. "$LIB" 2>/dev/null
# A half-saved lib (an in-place edit on cross-repo's primary, a fast-forward caught mid-write) or a renamed
# function would otherwise read as a refusal (127 from an undefined verdict) and block every commit, the
# owner's and the no-mark machine's included. Treat it as missing.
declare -F records_owner_verdict records_owner_message >/dev/null 2>&1 && [ -n "${RECORDS_OWNER_EXIT:-}" ] \
  || lib_unusable "is incomplete (records_owner_verdict, records_owner_message or RECORDS_OWNER_EXIT undefined)"

# The mark alone first: no mark, or this host owns the records, ends it here with no git call.
records_owner_verdict && exit 0

BRANCH="$(git symbolic-ref -q HEAD 2>/dev/null)" || exit 0   # detached HEAD: not `main`
[ "$BRANCH" = "refs/heads/main" ] || exit 0
COMMON="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || exit 0
[ -n "$COMMON" ] || exit 0

if DHX_RECORDS_LIVE_ROOTS="$HOOKS_ROOT" records_owner_verdict "$COMMON"; then
  exit 0
fi
TOP="$(git rev-parse --show-toplevel 2>/dev/null)" || TOP="$COMMON"
EVENT="commit"
[ "${HOOK_EVENT:-}" = "pre-merge-commit" ] && EVENT="merge commit"
records_owner_message "pre-commit" "a $EVENT to the hooks repo's main in $TOP" >&2
printf '  The owner pushes main; pull it here fast-forward (git pull --ff-only). Escape hatch for a\n' >&2
printf '  deliberate hand repair: git commit --no-verify (skips every pre-commit check).\n' >&2
exit "$RECORDS_OWNER_EXIT"
