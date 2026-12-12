#!/usr/bin/env bash
# scripts/lib/plugin-links.sh — THE plugin_links classifier: is every set-up CCS lane's managed
# `plugins/<entry>` still the symlink into the shared plugins dir, or has a private file replaced it?
#
# Sourced by dhx/dhx-health-check.sh (SessionStart), which summarises the rows into health.json
# `plugin_links` for the statusline (machine-wide: the sweep covers EVERY lane and reads $HOME paths
# only, so every lane computes the same answer and last-writer-wins is correct).
#
# WHY (2026-12-12): Claude Code writes installed_plugins.json (and its siblings) by temp file +
# rename(2) — on `claude plugin update`, and at launch when managed settings enable a plugin the
# registry lacks — which replaces the lane's link with a private regular file. CCS then reconciles
# at that lane's next launch, wholesale newer-wins and never a merge, so lanes silently diverge or
# roll each other back. On 2026-12-12 all four GSD lanes held private copies (fixed by hand) and
# nothing ambient said so: only `/dhx:sym` audit ran the detector. There is NO repair here and none
# is to be added (skills sym SKILL.md, "`plugins/` has a detector and deliberately NO repair half"):
# the recovery is the operator recipe in skills docs/troubleshooting.md § "`claude plugin update`
# reported success and the other instances still show the old version".
#
# MIRRORS skills scripts/lib/sym-core.sh cmd_verify_plugin_links — same managed set, same skips,
# same four states, same comparison — with ONE deliberate difference: only SET-UP lanes count. The
# skills verb sweeps every instance, so ~/.ccs/instances/canary (a bare model-drift canary whose
# plugins/ is private by design) reads 9 actionable rows there forever (measured 2026-12-12); an
# ambient token built on it would never clear. "Set up" is skills' own rule from
# cmd_repair_profile_links: a lane holding at least one of the ccs-profiles.links items
# (symlinks.yaml) — the caller passes those items, which dhx-health-check.sh already keeps as
# PROFILE_LINK_ITEMS for its missing_symlinks loop (guarded by probe-gsd-roots-resolve.sh), so
# there is one list in this repo, not two. Never a hand-kept lane list.
#
# pl_classify HOME ITEM...
#   Lanes: every dir HOME/.ccs/instances/* (glob: dot-dirs excluded, as skills) that has a
#   plugins/ dir, is not canonical HOME/.claude by realpath, and holds at least one ITEM.
#   Managed set: every name in HOME/.ccs/shared/plugins (dot-names included), DERIVED, never
#   hand-listed, minus skills' skips: known_marketplaces.json (instance-local by design), CCS
#   adoption/recovery/claim/write artifacts, *.bak-* / *.tmp.*, and the informational
#   .last_inuse_sweep (CC's in-use marker, diverges by design).
#   Prints one TAB-separated row per diverged entry, nothing when all is well:
#       MISSING\t<lane>\t<name>        lane entry absent or dangling
#       REAL_FILE\t<lane>\t<name>      a private file/dir stands where the link belongs
#       WRONG_TARGET\t<lane>\t<name>   a link resolving anywhere but the canonical entry
#       UNREADABLE\t<shared dir>       alone: a set-up lane exists but the shared dir is absent or
#                                      unreadable, or readable and yields ZERO entries (a reader
#                                      break on a reshaped layout — a silent zero would green
#                                      every lane; skills exits 2 on the same input)
#   No instances dir, or no set-up lane → no rows (nothing that can diverge).
#   Returns 0 when it classified, 2 when it could not run (readlink missing).
#
# The comparison is the skills classifier's: realpath of the lane entry against realpath of the
# canonical HOME/.claude/plugins/<name>, `! -e` tested FIRST (a dangling link is MISSING, not
# WRONG_TARGET), then `! -L`.
#
# Cost: no node, no per-entry subprocess. The -e/-L tests are builtins and every realpath — the
# canonical names and every lane link — comes from ONE `readlink -mz` call (NUL-framed, one record
# per argument: -m never fails or skips an argument, so the records stay aligned).

pl_classify() {
  local home="$1"; shift
  local -a items=("$@")
  command -v readlink >/dev/null 2>&1 || return 2
  local instances="$home/.ccs/instances" shared="$home/.ccs/shared/plugins" canon="$home/.claude/plugins"
  [ -d "$instances" ] || return 0

  local claude_real="" lane item setup
  local -a lanes=()
  for lane in "$instances"/*; do
    [ -d "$lane/plugins" ] || continue
    # A lane that IS canonical ~/.claude holds the real thing, never links (skills
    # _proflink_lanes skips it the same way). Only a symlinked lane dir can be that, so the
    # realpath fork is paid only there.
    if [ -L "$lane" ]; then
      [ -n "$claude_real" ] || claude_real=$(readlink -f "$home/.claude" 2>/dev/null || echo "$home/.claude")
      [ "$(readlink -f "$lane" 2>/dev/null)" = "$claude_real" ] && continue
    fi
    setup=0
    for item in "${items[@]}"; do
      if [ -e "$lane/$item" ] || [ -L "$lane/$item" ]; then setup=1; break; fi
    done
    [ "$setup" = 1 ] && lanes+=("$lane")
  done
  [ "${#lanes[@]}" -gt 0 ] || return 0

  local -a names=()
  local p name
  if [ -d "$shared" ] && [ -r "$shared" ] && [ -x "$shared" ]; then
    for p in "$shared"/* "$shared"/.[!.]* "$shared"/..?*; do
      [ -e "$p" ] || [ -L "$p" ] || continue
      name="${p##*/}"
      case "$name" in
        known_marketplaces.json|.last_inuse_sweep) continue ;;
        *.bak-ccs-adopt|*.bak-ccs-adopt-*) continue ;;
        *.ccs-adopt-recovery|*.ccs-adopt-recovery-*) continue ;;
        *.ccs-adopted-recovery|*.ccs-adopted-recovery-*) continue ;;
        *.ccs-adopt-claim-*|*.ccs-canonical-claim-*) continue ;;
        *.ccs-canonical-recovery|*.ccs-canonical-recovery-*) continue ;;
        *.ccs-write-*) continue ;;
        *.bak-*|*.tmp.*) continue ;;
      esac
      names+=("$name")
    done
  fi
  if [ "${#names[@]}" -eq 0 ]; then
    printf 'UNREADABLE\t%s\n' "$shared"
    return 0
  fi

  # Pass 1 (builtins only): settle MISSING / REAL_FILE; queue every live link for the one readlink.
  local -a rows=() q_lane=() q_name=() args=()
  for name in "${names[@]}"; do args+=("$canon/$name"); done
  for lane in "${lanes[@]}"; do
    for name in "${names[@]}"; do
      p="$lane/plugins/$name"
      if [ ! -e "$p" ]; then rows+=("MISSING"$'\t'"${lane##*/}"$'\t'"$name")
      elif [ ! -L "$p" ]; then rows+=("REAL_FILE"$'\t'"${lane##*/}"$'\t'"$name")
      else q_lane+=("${lane##*/}"); q_name+=("$name"); args+=("$p")
      fi
    done
  done

  # Pass 2: one fork resolves the canonical names and every queued link.
  local -a real=()
  mapfile -d '' -t real < <(readlink -mz -- "${args[@]}" 2>/dev/null)
  if [ "${#real[@]}" -ne "${#args[@]}" ]; then
    return 2
  fi
  local -A want=()
  local i n="${#names[@]}"
  for ((i = 0; i < n; i++)); do want["${names[i]}"]="${real[i]}"; done
  for ((i = 0; i < ${#q_name[@]}; i++)); do
    [ "${real[n + i]}" = "${want[${q_name[i]}]}" ] || rows+=("WRONG_TARGET"$'\t'"${q_lane[i]}"$'\t'"${q_name[i]}")
  done

  [ "${#rows[@]}" -eq 0 ] || printf '%s\n' "${rows[@]}"
  return 0
}

# pl_summary ROWS — the one-token health.json value: ok | UNREADABLE | DIVERGED:<n>:<lanes>.
# <n> counts diverged entries; <lanes> is the comma-joined, sorted, de-duplicated lane names.
# A lane name outside [A-Za-z0-9_-] renders as `?`: the value is interpolated into JSON unescaped.
pl_summary() {
  local text="$1"
  [ -n "$text" ] || { echo ok; return; }
  case "$text" in UNREADABLE$'\t'*) echo UNREADABLE; return ;; esac
  local n lanes
  n=$(grep -c . <<<"$text")
  lanes=$(cut -f2 <<<"$text" | sed 's/^.*[^A-Za-z0-9_-].*$/?/' | sort -u | paste -sd, -)
  echo "DIVERGED:$n:$lanes"
}
