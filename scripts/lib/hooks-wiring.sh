#!/usr/bin/env bash
# Patterns: HP-017
# scripts/lib/hooks-wiring.sh — THE hooks_wiring classifier (sourced, never executed).
#
# One predicate, two consumers:
#   - dhx/dhx-health-check.sh (SessionStart) counts the rows into health.json `hooks_wiring`.
#   - scripts/hooks-wiring-status.sh prints them, and `/dhx:sym repair` (skills repo,
#     references/sym-repair.md step 2j/6m) acts on exactly that set.
# A repair that carried its own copy of this predicate would drift from the count the statusline
# shows (skills DEC-2026-08-30-sym-interpreter-shape-invoked-file-single-classifier). Change the
# predicate HERE, and both consumers move together.
#
# hw_classify MANIFEST PLUGIN_ROOT DHX_REPO_ROOT HOOKS_DIR
#   Prints one row per NON-ok manifest command, in manifest order, TAB-separated:
#       <cause>\t<link>\t<source>\t<command>
#   No field is ever empty — `-` stands in — because TAB is IFS whitespace and a reader using
#   `IFS=$'\t' read` would collapse an empty field and shift the rest left
#   (tests/probes/probe-tab-ifs-field-collapse-lint.sh). Split rows with parameter expansion.
#   A script referenced by two commands yields two rows (the count stays per-command, as
#   health.json has always reported it); a consumer acting per link de-duplicates.
#   Returns 0 always; prints nothing when every entry is ok or the manifest is absent (a fresh
#   clone that has not generated one yet is not broken wiring).
#   A manifest that is PRESENT but empty or not valid JSON prints exactly one row and nothing else:
#       UNPARSEABLE\t-\t-\t<manifest path>
#   That is the half-saved hooks.json a live edit leaves behind — every dhx hook unregistered on the
#   next load — and before 2026-09-26 it printed nothing, so it read as healthy wiring.
#
# Causes. The first three are ACTIONABLE — a repair relinks <link> to <source>. The last three are
# REPORT-ONLY: there is no trustworthy source to link to.
#   MISSING_LINK   nothing at <link>; <source> exists.
#   WRONG_TARGET   <link> is a symlink that is dangling or resolves anywhere other than <source>.
#   REAL_FILE      <link> is a regular file, not a symlink (e.g. `sed -i` on the link path replaced
#                  it with a copy that may carry edits). Repair backs it up, relinks only if
#                  byte-identical to <source>, and otherwise stops that entry for the operator.
#   SCRIPT_MISSING the script the command runs does not exist, and neither does <source>.
#   UNPARSED       the extracted path is not absolute after expansion (an env prefix, an
#                  interpreter other than bash/node, a `${HOME}` / `~` spelling). Criterion 3 of
#                  the same brief; counted, never guessed at.
#   UNPARSEABLE    the manifest itself cannot be read as JSON. The ONLY row printed: no command in it
#                  can be trusted, so nothing is classified and nothing is repaired from it. The
#                  health check writes this as its own value, never as BROKEN:1.
#
# NAMING CONTRACT (2026-09-25): a dhx hook's link and its source share a basename —
# $HOOKS_DIR/<name> -> $DHX_REPO_ROOT/<name>, 48 of 48 since dhx/poll-guard.sh was renamed
# dhx/dhx-poll-guard.sh. That is what lets a MISSING link name its source at all, and it is what
# makes WRONG_TARGET exact: before, the check accepted a link resolving ANYWHERE under the repo
# root, so a link pointing at a different dhx script read healthy.

hw_classify() {
  local manifest="$1" plugin_root="$2" dhx_repo_root="$3" hooks_dir="$4"
  [[ -f "$manifest" ]] || return 0
  local cmdline path real name link src src_real link_real cause
  # Canonicalise the root ONCE, so a source's real path is its plain path unless the source is
  # itself a symlink. A per-entry `readlink -f "$src"` was measured at +52ms across the 48 live
  # entries (every one of which is a symlink, so it cannot be skipped by branch) — 2026-09-25.
  dhx_repo_root=$(readlink -f "$dhx_repo_root" 2>/dev/null || printf '%s' "$dhx_repo_root")
  # One jq call both parses and extracts: its exit status is the parse verdict, so the check costs
  # no extra fork. `-s` first because jq reads an EMPTY file as zero inputs and exits 0 — a
  # truncate-then-write save caught mid-way would otherwise read as a manifest with no commands.
  local cmds
  if [[ ! -s "$manifest" ]] \
     || ! cmds=$(jq -r '.. | objects | select(.command) | .command' "$manifest" 2>/dev/null); then
    printf 'UNPARSEABLE\t-\t-\t%s\n' "$manifest"
    return 0
  fi
  while IFS= read -r cmdline; do
    [[ -z "$cmdline" ]] && continue
    # The script path is the FIRST token after the interpreter: a quoted path runs to its closing
    # quote, an unquoted one to the first space, so trailing args / redirections / `|| true` are not
    # part of it (4a3b7ea5).
    path="${cmdline#bash }"
    path="${path#node }"
    if [[ "$path" == \"* ]]; then
      path="${path#\"}"
      path="${path%%\"*}"
    else
      path="${path%% *}"
    fi
    # sed for ${CLAUDE_PLUGIN_ROOT}: bash `//` substitution misreads the literal `${...}`.
    path="${path//\$HOME/$HOME}"
    path=$(printf '%s' "$path" | sed "s|\${CLAUDE_PLUGIN_ROOT}|$plugin_root|g")

    if [[ "$path" != /* ]]; then
      printf 'UNPARSED\t-\t-\t%s\n' "$cmdline"
      continue
    fi

    real=""
    [[ -e "$path" ]] && real=$(readlink -f "$path" 2>/dev/null || true)

    # The symlink contract applies when the manifest declares the script under the install dir,
    # OR the declared path resolves into the dhx repo (a manifest that names a dhx script
    # directly). Anything else (the dispatcher under dhx-plugin/, gsd scripts) gets a presence
    # check only.
    if [[ "$path" != "$hooks_dir/"* && "$real" != "$dhx_repo_root/"* ]]; then
      [[ -n "$real" ]] || printf 'SCRIPT_MISSING\t%s\t-\t%s\n' "$path" "$cmdline"
      continue
    fi

    name="${path##*/}"
    link="$hooks_dir/$name"
    src="$dhx_repo_root/$name"
    if [[ ! -f "$src" ]]; then
      # No source to link to. A link that still resolves to SOME existing file keeps the hook
      # firing, but it is not the contract, so it is counted all the same.
      printf 'SCRIPT_MISSING\t%s\t-\t%s\n' "$link" "$cmdline"
      continue
    fi
    cause=""
    if [[ -L "$link" ]]; then
      link_real=$(readlink -f "$link" 2>/dev/null || true)
      src_real="$src"
      [[ -L "$src" ]] && src_real=$(readlink -f "$src" 2>/dev/null || true)
      if [[ ! -e "$link" || -z "$link_real" || "$link_real" != "$src_real" ]]; then
        cause=WRONG_TARGET
      fi
    elif [[ -e "$link" ]]; then
      cause=REAL_FILE
    else
      cause=MISSING_LINK
    fi
    [[ -n "$cause" ]] && printf '%s\t%s\t%s\t%s\n' "$cause" "$link" "$src" "$cmdline"
  done <<<"$cmds"
  return 0
}
