#!/usr/bin/env bash
# scripts/hooks/dhx-deploy-trigger.sh — git reference-transaction handler: RECORD main for the validation
# worker when refs/heads/main moves (validated activation, 2026-10-31: main means recorded, current means
# validated; a commit never waits on, and never directly causes, a swap of the live hooks).
#
# Installed by `scripts/deploy-dhx-hooks.sh install-trigger` as
#   <git-common-dir>/hooks/reference-transaction -> ~/.local/share/dhx-guards/current/scripts/hooks/dhx-deploy-trigger.sh
# so it runs from the DEPLOYED copy (a half-saved edit of this file in the working tree never
# fires), and the fleet dispatcher (core.hooksPath) chains it for every ref transaction in the repo.
# It must not be named scripts/hooks/reference-transaction: the dispatcher skips that target (D-16).
#
# Why reference-transaction and not post-commit: the shared tree's sanctioned private-index landing
# (`commit-tree` + `update-ref HEAD NEW OLD`, cross-repo docs/git/scoped-commit-traps.md §7) moves
# main without firing post-commit. Both a `git commit` and that landing report
# `<old> <new> refs/heads/main` in the `committed` state (measured 2026-10-09, git 2.54).
#
# CONTRACT: exit 0 on every path. The dispatcher propagates a non-zero rc from the `prepared` state
# as a VETO of the ref update — a failing trigger would block every commit in the repo. `record` runs
# detached (setsid) with the incumbent deployer (the one in the tree this file lives in): it writes the
# desired revision and starts the systemd --user worker, which runs the probe tier on exactly that commit
# and activates it only when green. Outcomes land in ~/.local/share/dhx-guards/deploy.log and in
# `deploy-dhx-hooks.sh check` / health.json `hooks_delivery`. (Until 2026-10-31 this ran `deploy --auto`,
# a smoke-probed swap of main's tip; the deployer still accepts that spelling as `record`.)

[ "${1:-}" = committed ] || { cat >/dev/null 2>&1; exit 0; }

moved=0
while read -r _old new ref; do
  [ "$ref" = refs/heads/main ] && [ "$new" != 0000000000000000000000000000000000000000 ] && moved=1
done
[ "$moved" = 1 ] || exit 0

self=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null) || exit 0
root=${self%/scripts/hooks/*}
deployer="$root/scripts/deploy-dhx-hooks.sh"
[ -f "$deployer" ] || exit 0
common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || exit 0
state=$(dirname "$root")
(
  for v in $(compgen -e); do case "$v" in GIT_*) unset "$v" ;; esac; done
  DHX_GUARDS_HOME="$state" setsid -f bash "$deployer" record --repo "$(dirname "$common")" \
    </dev/null >>"$state/deploy.log" 2>&1
) >/dev/null 2>&1
exit 0
