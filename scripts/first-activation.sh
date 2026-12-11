#!/usr/bin/env bash
# scripts/first-activation.sh — bring dhx hooks live on a host that has never had them.
#
# Validated activation (scripts/deploy-dhx-hooks.sh) sets `current` only from a green probe tier, and
# that tier judges the HOST as well as the commit: it runs ~/.claude/hooks/<x> links, reads the live
# settings, GSD's installed files and the skills tools. On a fresh host none of that exists yet, and
# GSD and the lane settings arrive only through Claude Code sessions (`/dhx:sym gsd-update`), which the
# new-host runbook allows only once hooks are live. Measured 2026-12-05 in a scratch HOME: 44 reds on a
# bare HOME, 8 once the links came first (the live worker passed the same commit green). So the first
# activation runs in two phases with a STAGED interim between them (operator ruling A, 2026-12-05,
# docs/decisions.md):
#
#   stage     the hooks go live from this clean checkout of main: preflight, the pre-swap smoke probe
#             on the checkout itself, this repo's ~/.claude/dhx-tools links (scripts/install-dhx-tools.sh),
#             then a ~/.claude/hooks link for every hook file, into the repo
#             (deploy-dhx-hooks.sh link, staged mode). The next wrapped launch's pre-launch heal
#             registers the dhx plugin from the checkout, so sessions are guarded from the first one.
#   (between) provision the host in those guarded sessions: CCS lanes, scripts/install-plugin.sh,
#             /dhx:sym setup, /dhx:sym gsd-update, the shared settings. Do NO hooks work in this
#             window: staged hooks run the checkout's working-tree bytes.
#   deliver   validate and deliver: record main, run the worker in the foreground (the full probe tier
#             on main, then the smoke probe, then `current`), install the worker units and the
#             trigger, cut the links over to `current`, re-route the plugin manifest, and `check`.
#
# Full procedure, with the steps around it: docs/scripts-reference.md § First activation on a fresh host.
#
# Usage: first-activation.sh stage|deliver   (always from the primary checkout it lives in)
# Exit: 0 done · 1 a step failed (it says which, and what to run) · 2 refused (wrong state for the phase)
# Env: DHX_GUARDS_HOME as deploy-dhx-hooks.sh. Never run as root.
set -uo pipefail

TAG=first-activation
SELF_ROOT=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd -P)
D="$SELF_ROOT/scripts/deploy-dhx-hooks.sh"
DOC="docs/scripts-reference.md § First activation on a fresh host"
die()  { echo "$TAG: $*" >&2; exit 2; }
fail() { echo "$TAG: $*" >&2; exit 1; }
step() { echo "== $*"; }

[[ "$(id -u)" != 0 ]] || die "refusing to run as root"
phase="${1:-}"; shift || true
(( $# == 0 )) || die "unexpected argument $1"
# The repo is the checkout this script lives in: deploy-dhx-hooks.sh beside it resolves the same one.
REPO="$SELF_ROOT"
# shellcheck source=scripts/lib/dhx-delivery.sh
. "$SELF_ROOT/scripts/lib/dhx-delivery.sh" || exit 3
HD="${HOME:?}/.claude/hooks"

# The files a session reaches through ~/.claude/hooks: every hook and dispatcher, plus dhx/*.cjs
# (dhx-skill-desc-audit.sh runs ~/.claude/hooks/dhx-skill-desc-audit.cjs).
hook_files() {
  local f
  shopt -s nullglob
  for f in "$REPO"/dhx/*.sh "$REPO"/dhx/*.js "$REPO"/dhx/*.cjs "$REPO"/dhx-plugin/plugins/dhx/hooks/*.sh; do
    echo "${f#"$REPO"/}"
  done
  shopt -u nullglob
}

preflight_common() {
  local t
  for t in git bwrap node jq timeout flock setsid; do
    command -v "$t" >/dev/null 2>&1 || fail "$t is not on PATH (the probe tier and the smoke probe need it; runbook § 2)"
  done
  # The smoke probe's own sandbox test, as this user. Ubuntu 24.04+ refuses it under the AppArmor
  # user-namespace restriction ("bwrap: setting up uid map: Permission denied"); the fix is in $DOC.
  bwrap --ro-bind / / --dev /dev --proc /proc --unshare-net true 2>/dev/null \
    || fail "bwrap cannot build a sandbox as $(id -un) — see the bwrap step in $DOC"
  git -C "$REPO" rev-parse --verify -q refs/heads/main >/dev/null || die "$REPO has no main branch"
  [[ "$(git -C "$REPO" rev-parse --git-dir)" == "$(git -C "$REPO" rev-parse --git-common-dir)" ]] \
    || die "$REPO is a linked worktree; run from the primary checkout"
}

cmd_stage() {
  preflight_common
  [[ -e "$DD_HOME/current" ]] && die "$DD_HOME/current exists: this host has had a first activation. Use deploy-dhx-hooks.sh (check, deploy, link)"
  dd_active && die "delivery is already cut over ($DD_HOME/cutover.tsv); nothing to stage"
  [[ "$(git -C "$REPO" symbolic-ref -q --short HEAD)" == main ]] || die "$REPO is not on main (staged hooks run its working tree)"
  [[ -z "$(git -C "$REPO" status --porcelain --untracked-files=no)" ]] || die "$REPO has uncommitted changes (staged hooks would run them); commit or restore them first"
  step "1/3 smoke probe on the checkout ($(git -C "$REPO" rev-parse --short HEAD))"
  bash "$D" probe "$REPO" || fail "the checkout failed the pre-swap smoke probe; nothing linked. Fix it on main, pull, re-run stage"
  # The tools this repo owns, which the tier's probes reach through ~/.claude/dhx-tools (the bypass link,
  # probe-gh-issue-write.sh [38]). Before the hook links, so a refusal leaves nothing half-staged.
  step "2/3 link this repo's tools into ~/.claude/dhx-tools"
  bash "$SELF_ROOT/scripts/install-dhx-tools.sh" || fail "install-dhx-tools.sh refused (above); nothing else linked. Clear what it names and re-run stage"
  step "3/3 link every hook into the checkout (staged)"
  local rel n=0 out
  mkdir -p "$HD" || fail "cannot create $HD"
  while IFS= read -r rel; do
    out=$(bash "$D" link "$rel" 2>&1) || fail "link $rel: $out"
    n=$((n + 1))
  done < <(hook_files)
  echo "$TAG: staged — $n hook links resolve into $REPO. Next: provision the host in a wrapped launch (lanes, install-plugin.sh, /dhx:sym setup, /dhx:sym gsd-update, settings), with no hooks edits; then: bash $SELF_ROOT/scripts/first-activation.sh deliver"
}

cmd_deliver() {
  preflight_common
  dd_active && die "delivery is already cut over; run: bash $D check"
  local rel missing=0 sha st
  while IFS= read -r rel; do
    [[ "$(readlink "$HD/${rel##*/}" 2>/dev/null)" == "$REPO/$rel" ]] || missing=$((missing + 1))
  done < <(hook_files)
  (( missing == 0 )) || die "$missing hook link(s) are not staged; run stage first: bash $SELF_ROOT/scripts/first-activation.sh stage"
  sha=$(git -C "$REPO" rev-parse 'refs/heads/main^{commit}')
  if [[ "$(readlink "$DD_HOME/current" 2>/dev/null)" != "$sha" ]]; then
    step "1/6 record main ${sha:0:12}"
    bash "$D" record --no-start || fail "record failed"
    [[ "$(dd_kv "$DD_HOME/verdicts/$sha" status 2>/dev/null)" == blocked ]] && { bash "$D" retry --no-start "$sha" >/dev/null || fail "retry failed"; }
    step "2/6 validate: the full probe tier on ${sha:0:12}, then the smoke probe, then current (~4-9 min)"
    bash "$D" worker || fail "the worker failed; see: bash $D check"
    st=$(dd_kv "$DD_HOME/verdicts/$sha" status 2>/dev/null)
    if [[ "$(readlink "$DD_HOME/current" 2>/dev/null)" != "$sha" ]]; then
      bash "$D" check >&2
      fail "${sha:0:12} was not activated (verdict ${st:-none}). The reds above name what this host still lacks (GSD, settings, a skills or dotfiles step); provision it and re-run deliver"
    fi
  else
    step "1-2/6 current already names main ${sha:0:12}"
  fi
  step "3/6 worker units"
  bash "$D" install-worker || fail "install-worker failed"
  step "4/6 reference-transaction trigger"
  bash "$D" install-trigger || fail "install-trigger failed"
  step "5/6 cut the links over to current"
  bash "$D" cutover || fail "cutover failed (it changed nothing, or restored what it moved)"
  step "6/6 route the plugin manifest to current, then check"
  if [[ -e "$HD/dhx-prelaunch.sh" ]]; then bash "$HD/dhx-prelaunch.sh"
  else echo "$TAG: no $HD/dhx-prelaunch.sh; the next wrapped launch routes the manifest"; fi
  bash "$D" check || fail "check is not clean (above)"
  echo "$TAG: delivered. Last step: start a NEW wrapped session, then: jq -r '.hooks_delivery, .hooks_wiring' ~/.cache/dhx/health.json  (both 'ok', written after now)"
}

case "$phase" in
  stage)   cmd_stage ;;
  deliver) cmd_deliver ;;
  ''|-h|--help|help) sed -n '2,/^# Env:/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die "unknown phase '$phase' (stage, deliver)" ;;
esac
