#!/usr/bin/env bash
# Patterns: HP-017
# scripts/hooks-wiring-status.sh — name what `hooks_wiring: BROKEN:N` counted. Read-only.
#
# Prints the rows of scripts/lib/hooks-wiring.sh `hw_classify` — the SAME predicate
# dhx/dhx-health-check.sh counts — for the live manifest and install dir:
#     <cause>\t<link>\t<source>\t<command>
# Causes and the naming contract are documented in the lib header. MISSING_LINK / WRONG_TARGET /
# REAL_FILE are actionable; SCRIPT_MISSING / UNPARSED / UNPARSEABLE are report-only (no trustworthy
# source). UNPARSEABLE is a lone row naming the manifest itself — present but empty or invalid JSON —
# and exits 1 like any other row, so a consumer can neither read it as "nothing broken" (exit 0)
# nor relink from a manifest it cannot read (it is not an actionable cause).
#
# Consumer: `/dhx:sym repair` (skills repo, dhx/sym/references/sym-repair.md steps 2j + 6m) runs
# this LIVE rather than reading the SessionStart cache, and dispatches by absolute path behind a
# [ -x ] guard. Also the operator's answer to "which two?" when the statusline says BROKEN:2.
#
# Rows are printed de-duplicated per (cause, link): the manifest can run one script from two
# commands (the compaction hook's pre/post), which health.json counts twice but repair fixes once.
# So the row count here can be LOWER than the N in BROKEN:N — never higher.
#
# Exit: 0 = nothing broken (no output) · 1 = rows printed · 2 = the classifier lib is missing
# or cannot run — `node` absent, since the lib parses the manifest with JSON.parse (the same
# condition dhx-health-check.sh reports as LIB_MISSING).
# The same three env overrides as the health check isolate fixtures:
#   DHX_HOOKS_MANIFEST, DHX_HOOKS_REPO_ROOT, DHX_HOOKS_INSTALL_DIR; plus DHX_HOOKS_WIRING_LIB.

set -uo pipefail

HERE="$(cd -- "$(dirname -- "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd -P)"
manifest_default="/home/dhx/repos/hooks/dhx-plugin/plugins/dhx/hooks/hooks.json"
manifest="${DHX_HOOKS_MANIFEST:-$manifest_default}"
# The DELIVERED tree's dhx/ — the root the health check counts against: the deployed copy once
# delivery is cut over, else the repo (scripts/lib/dhx-delivery.sh dd_live_root). A repair relinks
# to the <source> rows name, so this is what keeps it pointing through `current`.
dd_root="/home/dhx/repos/hooks"
if [[ -r "$HERE/lib/dhx-delivery.sh" ]] && source "$HERE/lib/dhx-delivery.sh" 2>/dev/null; then
  dd_root=$(dd_live_root "$(dd_source_repo "$(dirname "$HERE")")")
  # The manifest Claude Code loads is the delivered tree's too (2026-10-12).
  declare -F dd_manifest >/dev/null && manifest_default=$(dd_manifest "$(dd_source_repo "$(dirname "$HERE")")")
  manifest="${DHX_HOOKS_MANIFEST:-$manifest_default}"
fi
dhx_repo_root="${DHX_HOOKS_REPO_ROOT:-$dd_root/dhx}"
hooks_dir="${DHX_HOOKS_INSTALL_DIR:-$HOME/.claude/hooks}"
hw_lib="${DHX_HOOKS_WIRING_LIB:-$HERE/lib/hooks-wiring.sh}"

command -v node >/dev/null 2>&1 || { echo "hooks-wiring-status: node not found (the classifier parses with JSON.parse)" >&2; exit 2; }
if [[ ! -r "$hw_lib" ]] || ! source "$hw_lib" || ! declare -F hw_classify >/dev/null; then
  echo "hooks-wiring-status: classifier lib unavailable at $hw_lib" >&2
  exit 2
fi

# pipefail carries hw_classify's rc 2 (could not run) through the awk; it is exit 2, never "clean".
rows=$(hw_classify "$manifest" "$(dirname "$(dirname "$manifest_default")")" "$dhx_repo_root" "$hooks_dir" \
  | awk -F'\t' '!seen[$1 FS ($2 == "-" ? $4 : $2)]++') \
  || { echo "hooks-wiring-status: the classifier could not run" >&2; exit 2; }   # UNPARSED has no link: key it on its command
[[ -z "$rows" ]] && exit 0
printf '%s\n' "$rows"
exit 1
