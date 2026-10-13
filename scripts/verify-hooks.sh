#!/usr/bin/env bash
# scripts/verify-hooks.sh — post-install sanity check for dhx hook wiring.
#
# Confirms each dhx/*.{sh,js} source file — and each dispatcher in dhx-plugin/plugins/dhx/hooks/ —
# has at least one symlink in ~/.claude/hooks/ resolving to its copy in the DELIVERED tree: the
# deployed copy (~/.local/share/dhx-guards/current) once delivery is cut over, else this repo
# (scripts/lib/dhx-delivery.sh dd_live_root; scripts/deploy-dhx-hooks.sh). Name-agnostic: resolves
# symlinks by target, so a source symlinked under a different link name still matches (none does
# since the 2026-09-25 naming contract — scripts/lib/hooks-wiring.sh; the check stays name-agnostic
# anyway).
# Reports:
#   - OK      source is wired (shows the link name)
#   - PEND    source is not on main yet (a new hook before its first commit) — informational,
#             never a failure: nothing can deploy it until it is committed (2026-10-13)
#   - MISS    source is on main, no symlink resolves to its delivered copy — prints the fix
#   - ORPHAN  symlink in hooks/ points into dhx/ or the deployed tree but the target is gone
#   - COUNT   settings.json dhx hook command references (jq-resolved)
#
# Does NOT verify runtime behavior. After wiring is green, dispatch an
# Agent/Write and check ~/.cache/dhx/ to confirm the hook fires — dhx hooks
# register via the plugin manifest, which does not passively hot-reload
# (HP-020, re-confirmed 2026-09-05), so newly-installed hooks require
# /reload-plugins or a session restart before they execute.
#
# Exit codes: 0 = all green, 1 = at least one missing source or orphan link.
#
# Usage: bash scripts/verify-hooks.sh

set -uo pipefail

# Resolve REPO to the canonical main-repo root, even when invoked from a worktree.
# The live ~/.claude/hooks/*  symlinks point at main-repo `dhx/` paths, so verifying
# wiring from a worktree must compare against the same path namespace — otherwise every
# source reports MISS (worktree-vs-main symlink-target mismatch) even when correctly
# installed. `git rev-parse --git-common-dir` returns the path to the shared .git dir
# (absolute in worktrees, relative in the main repo); its parent is the main-repo root.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if GCD=$(git -C "$SCRIPT_DIR" rev-parse --git-common-dir 2>/dev/null); then
  REPO="$(cd "$SCRIPT_DIR" && cd "$GCD/.." && pwd)"
else
  REPO="$(cd "$SCRIPT_DIR/.." && pwd)"
fi
DHX_DIR="$REPO/dhx"
PLUGIN_HOOKS_DIR="$REPO/dhx-plugin/plugins/dhx/hooks"
HOOKS_DIR="$HOME/.claude/hooks"
LIVE="$REPO"
DD_HOME_SHOWN=""
if [[ -r "$REPO/scripts/lib/dhx-delivery.sh" ]] && source "$REPO/scripts/lib/dhx-delivery.sh" 2>/dev/null; then
  LIVE=$(dd_live_root "$REPO")
  DD_HOME_SHOWN="$DD_HOME"
fi
SETTINGS="$(readlink -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" 2>/dev/null || true)"

MISSING=0
ORPHAN=0
OK=0
PENDING=0

# Paths on main (the primary's HEAD), read once: a source absent from it is PEND, not MISS.
declare -A ON_MAIN
while IFS= read -r p; do ON_MAIN["$p"]=1; done < <(git -C "$REPO" ls-tree -r --name-only HEAD -- dhx dhx-plugin/plugins/dhx/hooks 2>/dev/null)

# Build reverse index: canonical target -> link path, for every symlink in hooks/.
declare -A WIRED
if [[ -d "$HOOKS_DIR" ]]; then
  for link in "$HOOKS_DIR"/*; do
    [[ -L "$link" ]] || continue
    target=$(readlink -f "$link" 2>/dev/null || true)
    [[ -n "$target" ]] && WIRED["$target"]="$link"
  done
fi

echo "Checking dhx/*.{sh,js} wiring against ${HOOKS_DIR} (delivered tree: ${LIVE})..."

shopt -s nullglob
for src in "$DHX_DIR"/*.sh "$DHX_DIR"/*.js "$PLUGIN_HOOKS_DIR"/*.sh; do
  rel=${src#"$REPO"/}
  name=$(basename "$src")
  if [[ -z "${ON_MAIN[$rel]:-}" ]]; then
    echo "  PEND  $name (not on main yet — commit it; the trigger deploys it; then: bash $REPO/scripts/deploy-dhx-hooks.sh link $rel)"
    PENDING=$((PENDING+1))
    continue
  fi
  canonical=$(readlink -f "$LIVE/$rel" 2>/dev/null || true)
  if [[ -z "$canonical" || ! -f "$canonical" ]]; then
    echo "  MISS  $name (not in the delivered tree $LIVE — commit it to main; the trigger deploys it)"
    MISSING=$((MISSING+1))
    continue
  fi

  if [[ -n "${WIRED[$canonical]:-}" ]]; then
    link_name=$(basename "${WIRED[$canonical]}")
    if [[ "$link_name" == "$name" ]]; then
      echo "  OK    $name"
    else
      echo "  OK    $name (linked as $link_name)"
    fi
    OK=$((OK+1))
  else
    echo "  MISS  $name"
    echo "        fix:  bash $REPO/scripts/deploy-dhx-hooks.sh link $rel"
    MISSING=$((MISSING+1))
  fi
done
shopt -u nullglob

# Orphan check: symlinks in hooks/ pointing into dhx/ with missing targets.
if [[ -d "$HOOKS_DIR" ]]; then
  for link in "$HOOKS_DIR"/*; do
    [[ -L "$link" ]] || continue
    raw_target=$(readlink "$link")
    case "$raw_target" in
      */repos/hooks/dhx/*|*/hooks/dhx/*|*/repos/hooks/dhx-plugin/*|${DD_HOME_SHOWN:-/nonexistent}/*)
        if [[ ! -e "$link" ]]; then
          echo "  ORPHAN $(basename "$link") -> $raw_target (target missing)"
          ORPHAN=$((ORPHAN+1))
        fi
        ;;
    esac
  done
fi

echo ""

if [[ -n "$SETTINGS" && -f "$SETTINGS" ]] && command -v jq >/dev/null 2>&1; then
  DHX_COUNT=$(jq -r '
    [.hooks // {} | to_entries[] | .value[] | .hooks[]? | .command // ""]
    | map(select(test("dhx-|dhx/")))
    | length
  ' "$SETTINGS" 2>/dev/null || echo "?")
  echo "settings.json dhx hook command references: ${DHX_COUNT}"
  echo "  (resolved path: $SETTINGS)"
else
  echo "settings.json: not readable or jq missing"
fi

echo ""
if [[ $MISSING -eq 0 && $ORPHAN -eq 0 ]]; then
  echo "All ${OK} dhx hook sources wired."
  (( PENDING > 0 )) && echo "${PENDING} new source(s) not on main yet (PEND above) — not a failure."
  echo ""
  if [[ "$LIVE" != "$REPO" ]]; then
    echo "A saved hook edit is not live: it reaches sessions once committed to"
    echo "main and deployed to $LIVE."
  fi
  echo "If you just installed new hooks, run /reload-plugins or restart the"
  echo "session — the plugin manifest does not hot-reload (HP-020). Then"
  echo "dispatch an Agent or Write to confirm the hook fires:"
  echo "  ls ~/.cache/dhx/"
  exit 0
else
  echo "Issues: ${OK} ok, ${MISSING} missing, ${ORPHAN} orphan, ${PENDING} pending."
  echo ""
  echo "After fixing, run /reload-plugins or restart the session — the"
  echo "plugin manifest does not hot-reload (HP-020)."
  exit 1
fi
