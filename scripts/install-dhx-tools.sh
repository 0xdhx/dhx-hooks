#!/usr/bin/env bash
# scripts/install-dhx-tools.sh — link the tools this repo owns into ~/.claude/dhx-tools/.
#
# One tool today: scripts/dhx-upstream-bypass.sh, which the skills repo's /dhx:upstream path runs as
# ~/.claude/dhx-tools/dhx-upstream-bypass.sh. Before this script the link existed only because someone
# made it by hand (docs/decisions.md 2026-07-21), so a fresh host lacked it and
# tests/probes/probe-gh-issue-write.sh [38] went red in first-activation.sh deliver's tier.
#
# Why its own script, not scripts/install-hooks.sh: that file is fleet scaffold payload, byte-identical to
# cross-repo's canonical copy and compared by the fleet scanner, so it is never patched here
# (docs/scripts-reference.md § gate-loader; docs/decisions.md 2026-12-11 row). The siblings
# (cross-repo's and skills' install-dhx-tools.sh) each link their own repo's tools the same way.
#
# Per entry, create / leave / refuse:
#   absent                                   -> ln -s, "created"
#   a link resolving to this checkout's file -> left alone, "present" (a rerun changes nothing)
#   anything else (a link to another file, a dangling link, a real file)
#                                            -> REFUSED and left untouched, exit 1, with the path and
#                                               what to do. Unlike the siblings, which repoint a foreign
#                                               link: the link brief's bar asks for a refusal.
#   the backing file missing in this checkout -> REFUSED (a manifest bug).
# Refusals are collected, so one obstruction does not stop the other entries.
#
# Run from the primary checkout, as the session user. first-activation.sh stage runs it on a fresh host
# (after its smoke probe, before it writes any hook link); run it alone to repair a lost link later.
# It refuses a linked worktree (its absolute targets would dangle once the worktree is removed) and a
# copy git disagrees about.
#
# Exit: 0 every entry present or created · 1 a refusal or a guard (it says which).
# Probe: tests/probes/probe-deploy-dhx-hooks.sh [W8b] and [X1]-[X7].
set -euo pipefail
: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-12-11-presteer-fresh-host-prereqs-evidence/presteer-release-1.json
PRESTEER_EVIDENCE

TAG=install-dhx-tools
# The tools this repo owns: "<source, repo-relative>:<name under ~/.claude/dhx-tools>".
MANIFEST=(
  "scripts/dhx-upstream-bypass.sh:dhx-upstream-bypass.sh"
)

[[ "$(id -u)" != 0 ]] || { echo "$TAG: refusing to run as root" >&2; exit 1; }

# The root comes from this script's own location, never the caller's cwd or an inherited GIT_DIR (the
# same two-signal rule as the siblings and install-hooks.sh, XR-40 B-09).
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
      GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_CEILING_DIRECTORIES 2>/dev/null || true
SCRIPT_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$SCRIPT_ROOT"
if ! GIT_TOPLEVEL=$(git rev-parse --show-toplevel 2>/dev/null); then
  echo "$TAG: $SCRIPT_ROOT is not a git checkout" >&2; exit 1
fi
GIT_TOPLEVEL="$(cd -- "$GIT_TOPLEVEL" && pwd -P)"
if [[ "$GIT_TOPLEVEL" != "$SCRIPT_ROOT" ]]; then
  echo "$TAG: refusing — git reports $GIT_TOPLEVEL, this script lives in $SCRIPT_ROOT." >&2
  echo "  Run it from the checkout it belongs to, with no GIT_DIR/GIT_WORK_TREE in the environment." >&2
  exit 1
fi
_gdir=$(git rev-parse --absolute-git-dir 2>/dev/null || true)
_cdir=$(git rev-parse --git-common-dir 2>/dev/null || echo "$_gdir")
case "$_cdir" in /*) : ;; *) _cdir="$GIT_TOPLEVEL/$_cdir" ;; esac
_cdir=$(realpath "$_cdir" 2>/dev/null || echo "$_cdir")
if [[ -z "$_gdir" || "$_gdir" != "$_cdir" ]]; then
  echo "$TAG: refusing to run from a linked worktree ($GIT_TOPLEVEL)." >&2
  echo "  Its links are absolute and would dangle once the worktree is removed. Run it from the primary checkout." >&2
  exit 1
fi

TOOLS_DIR="${HOME:?}/.claude/dhx-tools"
mkdir -p "$TOOLS_DIR"
present=0 created=0
REFUSALS=()
for entry in "${MANIFEST[@]}"; do
  src="$GIT_TOPLEVEL/${entry%%:*}"
  target="$TOOLS_DIR/${entry#*:}"
  if [[ ! -f "$src" ]]; then
    REFUSALS+=("${entry%%:*}: the backing file is missing from $GIT_TOPLEVEL (a manifest bug)")
    continue
  fi
  if [[ -L "$target" ]]; then
    if [[ "$(readlink -f "$target" 2>/dev/null || true)" == "$(readlink -f "$src")" ]]; then
      present=$((present + 1))
      continue
    fi
    REFUSALS+=("$target is a link to $(readlink "$target") — not this checkout's file; left as it is. If that is stale, remove it (rm '$target') and re-run")
    continue
  fi
  if [[ -e "$target" ]]; then
    REFUSALS+=("$target exists and is not a link — left as it is. Move it aside and re-run")
    continue
  fi
  ln -s "$src" "$target"
  created=$((created + 1))
done

echo "$TAG: $present present, $created created (of ${#MANIFEST[@]}) in $TOOLS_DIR"
if (( ${#REFUSALS[@]} > 0 )); then
  echo "$TAG: ${#REFUSALS[@]} REFUSED:" >&2
  for r in "${REFUSALS[@]}"; do echo "  - $r" >&2; done
  exit 1
fi
exit 0
