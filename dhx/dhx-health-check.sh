#!/bin/bash
# Patterns: HP-009, HP-016, HP-020, HP-070
# DHX Health Check — SessionStart hook
# Runs fork verification and symlink checks, writes results to cache.
# Clears this session's drift snapshot so wrapper writes a fresh baseline on resume.
# Zero stdout on all paths — purely a cache writer.
# Cost: ~0.9 s of non-prune work measured 2026-11-21 (instrumented read-only copy, two live
# runs at load 12-14): hook delivery ~380 ms, the two dhx-sym.sh fork verifiers ~180 ms, the
# /proc orphan sweep ~170 ms, the rest ~250 ms. The three prune sweeps cost 126-180 s on top
# of that until they were held to -maxdepth 1 the same day: ~/.cache/dhx had grown to 1.34 M
# entries of other tools' scratch, every one walked three times per session start (design
# note docs/research/2026-11-21-sessionstart-latency-design-note.md section 1). The
# destination check added below is ~10ms (two readlink forks per item); the
# one-fork batched form is refused because it costs the PROFILE_LINK_ITEMS list line that
# probe-gsd-roots-resolve.sh pins against list staleness. The plugin_links sweep (2026-12-12)
# adds one subshell and one readlink across every lane — see its block. SessionStart only — the
# repo rule "keep hooks fast" is about per-tool-call hooks and does not bind here.
# No network, no git. Two node calls, each because JSON.parse is the only parser here whose
# accepted language is JSON: the hooks_wiring manifest parse (scripts/lib/hooks-wiring.sh, ~10ms,
# 2026-09-26) and the mod inventory (scripts/lib/mods-scan.js, 10-20ms measured 2026-10-01).

CACHE_DIR="$HOME/.cache/dhx"
CACHE_FILE="$CACHE_DIR/health.json"
DHX_SYM="$HOME/.claude/scripts/dhx-sym.sh"

mkdir -p "$CACHE_DIR"

# --- Lane identity (per-profile cache scoping, 2026-09-15) ---
# $CACHE_FILE is $HOME-anchored and every CCS lane's SessionStart writes it, so
# any field computed against $CLAUDE_CONFIG_DIR was last-writer-wins across lanes:
# a lane holding a real symlink fault wrote missing_symlinks:1 and the next
# SessionStart in ANY healthy lane overwrote it with 0, leaving the faulted lane's
# statusline rendering a count computed for a different directory. Reproduced in a
# two-lane fixture before the fix; see docs/decisions.md 2026-09-15 scoping row.
#
# Split by scope rather than sharding the whole object. Of the fields this script
# emits, TWO are lane-sensitive: missing_symlinks (the loop below reads
# $config_dir) and plugin_keys (both of its branches resolve
# $CLAUDE_CONFIG_DIR). settings_chain, claude_md and hooks_wiring hardcode
# $HOME/.claude paths; worktree_patches and read_guard delegate to dhx-sym.sh,
# whose implementation (skills repo scripts/lib/forks.sh) references
# CLAUDE_CONFIG_DIR nowhere and anchors WORKFLOWS_DIR at "$HOME/.claude". Those
# five stay in $CACHE_FILE with its existing whole-file atomic write — which also
# keeps the skills-repo reader working (sym-gsd-update-report.md steps 12.45(c)
# and 12.5 check 2 jq this file and hard-exit on .settings_chain / .read_guard /
# .hooks_wiring; that reader is why statusline-wrapper.js's old "sole runtime
# reader" claim was false and has been corrected). That reader takes plugin_keys
# from the sidecar instead, selecting it by config_dir stamp — see the sidecar
# write at the foot of this script.
#
# The two lane-sensitive fields go to one sidecar, $LANE_FILE, written with the
# same tmp+mv whole-file atomic write. A sidecar-per-lane needs no read-modify-write
# and therefore no lock: locking $CACHE_FILE itself would be worse than useless,
# since the atomic `mv` that makes the write safe detaches the lock from the inode
# every later writer would go on to take.
#
# ALLOWLIST, not sanitization. $CLAUDE_CONFIG_DIR is UNTRUSTED here — a sandboxed
# CC launched with CLAUDE_CONFIG_DIR=$(mktemp -d) has previously reached live cache
# files through a symlink chain (.planning/backlog/shipped/2026-04-27-heal-hook-
# config-dir-path-dependent-write-hardening.md, shipped 2026-05-19). Deriving a
# lane id from an arbitrary realpath would let any caller mint cache entries; a TTL
# would bound their AGE and not their CARDINALITY. So the id is accepted only from
# $HOME/.claude ("default") or a single-segment child of $HOME/.ccs/instances, and a
# config dir matching neither writes NO sidecar at all — its lane then reads as
# unknown, which is the honest answer. Same allowlist shape the SESSION_ID guard at
# the foot of this script uses (WR-01).
#
# INVARIANT: statusline-wrapper.js::laneIdFor() MUST derive the same id from the
# same config dir. The sidecar stores its own config_dir and the reader compares it,
# so a drift between the two implementations renders unknown rather than serving one
# lane's reading to another. Guarded by tests/probes/probe-health-lane-scoping.sh.
config_dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
config_dir="${config_dir%/}"
config_dir_real="$(readlink -f "$config_dir" 2>/dev/null || echo "$config_dir")"
claude_home_real="$(readlink -f "$HOME/.claude" 2>/dev/null || echo "$HOME/.claude")"
instances_real="$(readlink -f "$HOME/.ccs/instances" 2>/dev/null || echo "$HOME/.ccs/instances")"

lane_id=""
if [[ "$config_dir_real" == "$claude_home_real" ]]; then
  lane_id="default"
elif [[ "$config_dir_real" == "$instances_real"/* ]]; then
  candidate="${config_dir_real#"$instances_real"/}"
  # `default` is RESERVED for canonical $HOME/.claude, so an instance literally named
  # `default` would share its sidecar filename. The reader's config_dir stamp still stops
  # one being SERVED the other's reading, but they would clobber each other and whichever
  # wrote second would leave the other rendering `symlinks:?` — a silent loss of signal for
  # a name collision nothing else announces. Refusing writes no sidecar, so that lane reads
  # as unknown always, which is at least the honest and STABLE answer. Surfaced by the
  # close-gate reviewer, 2026-09-15; probe case [14].
  [[ "$candidate" =~ ^[A-Za-z0-9_-]+$ && "$candidate" != "default" ]] && lane_id="$candidate"
fi

LANE_FILE=""
[[ -n "$lane_id" ]] && LANE_FILE="$CACHE_DIR/health-lane-$lane_id.json"

# Read stdin — session_id available since CC added it to SessionStart events
INPUT=$(cat)
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)

# --- Worktree patches ---
wt_state="patched"
if [[ -x "$DHX_SYM" ]]; then
  "$DHX_SYM" verify-worktree-patches >/dev/null 2>&1
  case $? in
    0) wt_state="patched" ;;
    1) wt_state="REGRESSED" ;;
    2) wt_state="REVIEW" ;;
    3) wt_state="DRIFT" ;;
  esac
fi

# --- Read-guard fork ---
rg_state="patched"
if [[ -x "$DHX_SYM" ]]; then
  "$DHX_SYM" verify-read-guard-fork >/dev/null 2>&1
  case $? in
    0) rg_state="patched" ;;
    1) rg_state="REGRESSED" ;;
    2) rg_state="REVIEW" ;;
    3) rg_state="DRIFT" ;;
  esac
fi

# --- Symlink health (active profile only) ---
# In a CCS profile, items must be symlinks to ~/.claude. In ~/.claude itself,
# they're the real thing. A real dir where a symlink belongs means invisible
# drift — e.g., a botched GSD install writing into the profile instead of
# following the symlink to ~/.claude.
#
# ONE of the two lane-sensitive fields in this script (plugin_keys is the other).
# It is written to $LANE_FILE, not to $CACHE_FILE — see the lane-identity block at
# the head of the file. $config_dir is derived there.
missing=0
# INVARIANT: the gsd runtime item below MUST track the live gsd install dir name.
# 2026-06-05 `@opengsd/gsd-core@1.3.1` renamed `get-shit-done/` -> `gsd-core/`; the
# stale `get-shit-done` entry counted a permanently-missing dir and surfaced a false
# `patches:DRIFT 1 broken symlink` token. A future rename does the same silently —
# guarded by tests/probes/probe-gsd-roots-resolve.sh. See docs/decisions.md
# 2026-06-05 gsd-core rename row.
# 2026-08-08: `package.json` dropped from the list — gsd-core 1.10.0 (#2544)
# removed the config-root package.json outright (CommonJS marker moved to
# hooks/package.json + plugin dirs, which ride the `hooks` item above), so the
# old entry was another permanently-missing false `1 broken symlink` token —
# the same failure mode as the 2026-06-05 rename row above.
# 2026-09-15: `dhx-tools` ADDED — it is in symlinks.yaml `ccs-profiles.links` (so
# `/dhx:sym setup|repair` creates it) but was absent here, and the dashboard's
# parity check cannot see it either: dhx-dashboard.cjs `readSymlinks()` diffs every
# instance against the DEFAULT profile and skips that profile itself (`e.name !==
# ref`), so a `dhx-tools` lost from the reference lane was invisible to both. This
# item is a BACKSTOP, not a break detector: consumers are $HOME-anchored per
# install-dhx-tools.sh, so a missing lane link no longer breaks them (the skills-side
# `/dhx:upstream` call sites were repointed 2026-09-15); ~/repos/cross-repo
# scripts/upstream/* still lane-anchor MARKER_DIR/WATCH_DRIVER and would break.
# REALPATH, not the lexical spelling — both operands, both tests. The lane identity
# above is realpath-normalized, so a lexical comparison here decided the CCS-vs-canonical
# RULE on a different basis than the one that picked the sidecar to write it into, and the
# two disagree whenever $CLAUDE_CONFIG_DIR names canonical by any spelling other than
# "$HOME/.claude" exactly. Two measured spellings, both reported missing_symlinks:5 where
# canonical reports 0 — a lane symlinked at $HOME/.ccs/instances/<n> -> $HOME/.claude, and
# a plain internal double slash ($HOME//.claude). In both the reading was then SERVED to
# canonical, because the stamp the reader checks is the realpath and it matched. Found by
# the close-gate reviewer, 2026-09-15; probe cases [11]-[13].
# 2026-09-15 (second edit, same day): the loop read a link's EXISTENCE and TYPE but never
# its DESTINATION, so a link that exists, is a symlink, and resolves to a decoy — a stale
# instance dir, an old `get-shit-done` path, another lane — was indistinguishable from a
# healthy one. That is the quiet fault of the three: a missing item means something never
# ran and a real dir means an install wrote to the wrong place, both loud, while a
# wrong-target link resolves cleanly and silently serves a different tree. Reproduced in a
# fixture lane before the fix: `dhx-tools` repointed at an existing decoy reported
# missing_symlinks:0, and repointed at a nonexistent path reported 1 — so `-e` already
# covered dangling and only "resolves elsewhere" was blind.
#
# The expected target is DERIVED, never tabulated: every item here links to
# ~/.claude/<same basename>, verified across all 25 live lane links plus symlinks.yaml
# `ccs-profiles.links`, so this is one comparison rather than a per-item map that becomes
# the next thing to go stale. The membership of this list has already gone stale twice for
# exactly that reason.
#
# ULTIMATE REFERENT, not the immediate target — and this is forced, not preferred. The
# repair primitive (skills scripts/lib/sym-core.sh cmd_link) decides "already correct" by
# comparing `readlink -f` on both operands, so a hook comparing one-level targets would
# count links that repair calls correct and refuses to touch: a permanent false count, the
# same cry-wolf failure the 2026-06-05 rename and the 2026-08-08 package.json removal each
# produced. Realpath on BOTH operands for the same reason the CCS-vs-canonical test above
# uses it, with a live proof: canonical's own `gsd-local-patches` is itself a symlink into
# ~/repos/dotfiles, so a lexical compare against "$HOME/.claude/$item" flags a healthy lane.
#
# BRANCH ORDER IS LOAD-BEARING. `-e` must stay first: two paths resolve EQUAL when both
# name the same NONEXISTENT final component, so a lane link pointing at an absent canonical
# item passes the target comparison and is caught only by the existence test. The `! -L`
# branch stays too — subsuming it into the comparison (a real dir resolves to itself, so it
# would be counted either way) would collapse "real dir standing in" and "link to the wrong
# place" into one indistinguishable state, and the diagnose snippet names them separately.
#
# RECOVERY: `/dhx:sym repair` clears every cause this branch counts. Its collector is skills
# `dhx-sym.sh repair-profile-links`, which classifies each item with `check <lane>/<item>
# ~/.claude/<item>` — `wrong-target` for a decoy-pointing link, decided by the same realpath
# comparison as this loop and as its link primitive — and repoints it. Proven by the skills
# round trip tests/probe-sym-repair-roundtrip-missing-symlinks.sh, which plants all four causes
# and asks THIS hook for the count (skills 2026-09-25).
# 2026-12-12: the list is named so the plugin_links sweep below can reuse it as skills' "set up"
# rule (a lane holding none of these is NOT-SET-UP); one list in this repo, not two.
PROFILE_LINK_ITEMS=(gsd-core hooks gsd-file-manifest.json gsd-local-patches dhx-tools)
for item in "${PROFILE_LINK_ITEMS[@]}"; do
  p="$config_dir_real/$item"
  expected_real="$(readlink -f "$claude_home_real/$item" 2>/dev/null || echo "$claude_home_real/$item")"
  if [[ ! -e "$p" ]]; then
    missing=$((missing + 1))
  elif [[ "$config_dir_real" != "$claude_home_real" && ! -L "$p" ]]; then
    missing=$((missing + 1))
  elif [[ "$(readlink -f "$p" 2>/dev/null || echo "")" != "$expected_real" ]]; then
    missing=$((missing + 1))
  fi
done

# --- Settings chain integrity ---
# Canonical: ~/.claude/settings.json -> ~/.ccs/shared/settings.json (real file).
# The .bashrc claude() wrapper enforces this on session exit, but can be
# bypassed (subshells, repair scripts using `mv tmp target` on the symlink).
# When the chain breaks, ~/.claude/settings.json silently stops tracking CCS
# changes — no user-visible error, just drift.
# States: ok | MISSING | REAL_FILE | WRONG_TARGET | SHARED_MISSING. MISSING is bare
# `! -e`, tested before `! -L` like the claude_md block below, so an absent path, a
# dangling link and a self-loop all read MISSING (not REAL_FILE / WRONG_TARGET) — the
# same predicate order as the repair side's classifier (skills scripts/lib/sym-core.sh
# _classify_config_symlink), so detector and repair name every input alike.
settings_chain="ok"
claude_settings="$HOME/.claude/settings.json"
shared_settings="$HOME/.ccs/shared/settings.json"
if [[ ! -f "$shared_settings" ]] || [[ -L "$shared_settings" ]]; then
  settings_chain="SHARED_MISSING"
elif [[ ! -e "$claude_settings" ]]; then
  settings_chain="MISSING"
elif [[ ! -L "$claude_settings" ]]; then
  settings_chain="REAL_FILE"
elif [[ "$(readlink -f "$claude_settings")" != "$(readlink -f "$shared_settings")" ]]; then
  settings_chain="WRONG_TARGET"
fi

# --- CLAUDE.md symlink integrity ---
# install.sh (lines 31-34: `for file in CLAUDE.md settings.json … ln -sf`) links
# $HOME/.claude/CLAUDE.md -> the dotfiles canonical. On 2026-06-15 it was found
# to be a REGULAR FILE: the symlink had silently broken and live edits piled up
# in the orphaned file while the versioned dotfiles backup stayed ~8 weeks stale
# (canonical last touched 2026-04-21). CC reads the regular file fine, so the
# session still works — this is an ADVISORY drift signal, not a wiring break
# (tier set in scripts/lib/tiers.json). Fixed-target check mirrors settings_chain
# above; hardcodes the canonical the way settings_chain hardcodes ~/.ccs/shared.
# $HOME/.claude (not CLAUDE_CONFIG_DIR) because install.sh links that exact path.
# Recovery: /dhx:sym repair restores the symlink (skills 5547627c; a diverged
# regular file is backed up + operator-gated). States: ok | MISSING | REAL_FILE | WRONG_TARGET.
claude_md_state="ok"
claude_md="$HOME/.claude/CLAUDE.md"
claude_md_canonical="$HOME/repos/dotfiles/claude/CLAUDE.md"
if [[ ! -e "$claude_md" ]]; then
  claude_md_state="MISSING"
elif [[ ! -L "$claude_md" ]]; then
  claude_md_state="REAL_FILE"
elif [[ "$(readlink -f "$claude_md")" != "$(readlink -f "$claude_md_canonical")" ]]; then
  claude_md_state="WRONG_TARGET"
fi

# --- Plugin keys (HP-017 residual risk) ---
# enabledPlugins["dhx@dhx-local"] + extraKnownMarketplaces["dhx-local"] live in
# settings.json and are clobber-vulnerable per the 2026-04-16 rewriter
# investigation. Missing either → plugin hooks stop firing and /dhx:sym repair
# is the recovery path.
#
# Two-source resolution: the skills-repo `/dhx:sym` publisher writes
# ~/.cache/dhx/sym-health.json on every status/audit/repair invocation. That
# file is the authoritative signal (single source of truth — same process that
# runs `claude plugin enable` publishes the result). If fresh (<1h via
# checked_at) AND STAMPED FOR THIS LANE, prefer its plugin_keys field. Otherwise
# fall back to the direct jq check below — defense-in-depth when the cache goes
# stale, the skills repo moves, or the publisher breaks. Resolution of
# settings.json via CLAUDE_CONFIG_DIR + realpath matches
# statusline-wrapper.js::hashWarnSettings().
#
# THE LANE STAMP, and why the freshness gate alone was not enough (2026-09-15).
# The publisher computes its verdict from a PER-LANE input —
# $CLAUDE_CONFIG_DIR/settings.json — but writes it to one $HOME-anchored file
# every CCS lane shares. Before it carried `config_dir`, a fresh verdict was
# simply believed, so the last lane to run /dhx:sym won and this hook served a
# foreign answer. The failure is a FALSE-CLEAN, the bad direction: all lanes
# normally link settings.json to the same ~/.ccs/shared/settings.json and agree,
# so the gap costs nothing until the one case the detector exists for — a lane
# whose OWN link has broken, whose real MISSING is then masked by a healthy
# lane's `ok`. The symlink loop below cannot cover it either: settings.json is
# not one of the five items it walks.
#
# Compared as REALPATHS on both sides. $config_dir_real is the same normalised
# value the lane-identity block derives, and the publisher stamps
# `readlink -f`. That is the round-1 lesson from the health.json arc, where a
# lexical-vs-realpath split let a lane symlinked to canonical compare unequal to
# itself. An UNSTAMPED file is refused, not trusted — written before this
# change, unknown provenance, and unknown provenance is what the stamp ends.
# Refusal costs nothing: it falls through to the lane-local jq check below.
# Producer + schema: ~/repos/skills/docs/decisions/2026-09-15-sym-health-lane-stamp.md
plugin_keys=""
sym_health="$CACHE_DIR/sym-health.json"
if [[ -f "$sym_health" ]]; then
  # ONE read of the file; all three fields parsed from the SAME bytes.
  #
  # This block used to run three separate `jq` invocations — stamp, then freshness, then
  # verdict — and a close-gate reviewer refuted the close on it: each `jq` opens the
  # pathname again, so an atomic replacement landing between them let the stamp be checked
  # against one object and the verdict taken from another. The publisher writing atomically
  # does not help; atomicity makes each read see SOME whole file, never the same one.
  # Demonstrated by swapping in a fresh, foreign-stamped `ok` immediately after the stamp
  # read, in a lane whose own settings require MISSING: the accepted verdict was `ok`.
  #
  # Checking a value and then re-reading it is the same defect the publisher was refuted
  # for one round earlier (two resolutions of one thing, free to disagree). The rule that
  # covers the class, rather than these three lines: decide from one read.
  # NUL-framed, NOT `@tsv` + `IFS=$'\t' read` (TAB is IFS whitespace: an empty field collapsed
  # and shifted the later ones left — docs/decisions.md 2026-09-25 row). Still ONE read of the
  # file; a failed or NUL-bearing parse leaves all three empty, which adopts nothing.
  { IFS= read -r -d '' sym_config_dir; IFS= read -r -d '' checked_at; IFS= read -r -d '' sym_plugin_keys; } < <(jq -j '
    def f: (. // "") | tostring | if (explode | index(0)) != null then error("NUL in field") else . end;
    (.config_dir | f), "\u0000", (.checked_at | f), "\u0000", (.plugin_keys | f), "\u0000"' "$sym_health" 2>/dev/null) \
    || { sym_config_dir=""; checked_at=""; sym_plugin_keys=""; }
  if [[ -n "${sym_config_dir:-}" && "$sym_config_dir" == "$config_dir_real" ]]; then
    if [[ -n "${checked_at:-}" ]]; then
      checked_epoch=$(date -u -d "$checked_at" +%s 2>/dev/null || echo 0)
      age_sec=$(( $(date +%s) - checked_epoch ))
      if (( checked_epoch > 0 && age_sec >= 0 && age_sec < 3600 )); then
        plugin_keys="${sym_plugin_keys:-}"
      fi
    fi
  fi
fi
if [[ -z "$plugin_keys" ]]; then
  plugin_keys="ok"
  # $config_dir_real, NOT a fresh read of $CLAUDE_CONFIG_DIR. This line re-resolved the env
  # var, and a close-gate reviewer refuted the close on it: the stamp comparison above and
  # the lane-identity block that wrote this run's sidecar both use $config_dir_real, so a
  # $CLAUDE_CONFIG_DIR that retargets mid-run let ONE invocation classify itself as lane
  # `good`, write good's sidecar, and take its supposedly lane-local fallback verdict from
  # `bad`. The stamp gate and the fallback have to mean the same thing by "this lane".
  #
  # That was the FOURTH member of one class found by three review rounds — publisher, hook
  # cache reads, wrapper lane read, and here — the last two after the class was declared
  # swept. The claim is no longer prose: probe-sym-health-lane-stamp.sh case [12] greps this
  # file and fails on any functional $CLAUDE_CONFIG_DIR read outside the one at the head.
  settings_real=$(readlink -f "$config_dir_real/settings.json" 2>/dev/null)
  if [[ ! -f "$settings_real" ]] || \
     ! jq -e '.enabledPlugins["dhx@dhx-local"] == true and (.extraKnownMarketplaces["dhx-local"].source.path // empty) != ""' "$settings_real" >/dev/null 2>&1; then
    plugin_keys="MISSING"
  fi
fi

# --- Hooks-json wiring canary (HP-017 residual class — manifest→symlink drift) ---
# HP-017 made plugin-manifest hook entries rewriter-safe (they live outside
# settings.json), but the manifest still references scripts via paths under
# $HOME/.claude/hooks/<basename> — and those are symlinks back to dhx/<basename>.
# A missing or wrong-target symlink means the hook silently fails to fire even
# though the manifest entry is intact. plugin_keys catches the settings-side
# clobber; this canary catches the symlink-side drift.
#
# The predicate lives in scripts/lib/hooks-wiring.sh (hw_classify), NOT here, since
# 2026-09-25: `/dhx:sym repair` acts on the same rows through scripts/hooks-wiring-status.sh,
# and a repair carrying its own copy would drift from the count this writes. This block only
# counts rows. The lib header documents the causes and the naming contract that makes a
# wrong-target link detectable (a link must resolve to exactly $DHX_HOOKS_REPO_ROOT/<its name>).
#
# A MISSING LIB IS LOUD, never `ok`: the value becomes LIB_MISSING — also when the lib is present
# but cannot run (hw_classify returns 2: `node` is not on PATH) — which the statusline renders
# as a critical token and sym-gsd-update-report.md check 2 refuses. Silence here would be the
# canary reporting that its own detector did not run as "all clear".
#
# Three env-var indirections enable fixture isolation in tests/probes/probe-hooks-wiring.sh and
# probe-hooks-wiring-classify.sh; DHX_HOOKS_WIRING_LIB overrides the lib path for the missing-lib
# arm. The lib path otherwise resolves from THIS file's real location, so a worktree copy under
# test sources the worktree lib and the live symlink sources main's.
#
# INVARIANT: Manifest ABSENT → hooks_wiring="ok". Don't false-positive a
# fresh-clone state where the manifest hasn't been generated yet; the
# SessionStart-only execution cadence means a single noisy "broken" reading
# would persist across the entire session.
# INVARIANT: Manifest PRESENT but empty or invalid JSON → hooks_wiring="UNPARSEABLE",
# never ok and never BROKEN:1. That is a half-saved live edit, not a fresh clone,
# and it unregisters every dhx hook on the next load. The lib prints it as a lone
# UNPARSEABLE row; this block names it rather than counting it.
hooks_wiring="ok"
manifest_default="/home/dhx/repos/hooks/dhx-plugin/plugins/dhx/hooks/hooks.json"
manifest="${DHX_HOOKS_MANIFEST:-$manifest_default}"
# --- Hook delivery (2026-10-09) ---
# The links must resolve into the DELIVERED tree: ~/.local/share/dhx-guards/current once delivery
# is cut over, else the repo — scripts/lib/dhx-delivery.sh dd_live_root, the root verify-hooks.sh
# and hooks-wiring-status.sh use too. hooks_delivery is that lib's dd_health: are the live hooks
# the deployed copy of main (ok | MISSING | LINKS:<n> | FAILED | PINNED | DRIFT)? A lib that
# cannot load reads LIB_MISSING, never ok — the hooks_wiring rule below — and the root falls back
# to the repo. Machine-wide: it reads $HOME paths and the repo only.
hooks_delivery="LIB_MISSING"
_hc_root=$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")
dd_lib="${DHX_DELIVERY_LIB:-$_hc_root/scripts/lib/dhx-delivery.sh}"
dhx_live_root="/home/dhx/repos/hooks"
if [[ -r "$dd_lib" ]] && source "$dd_lib" 2>/dev/null && declare -F dd_health >/dev/null; then
  dhx_live_root=$(dd_live_root "$(dd_source_repo "$_hc_root")")
  hooks_delivery=$(dd_health)
  # The manifest Claude Code loads is the delivered tree's too (2026-10-12): judge wiring against it.
  if declare -F dd_manifest >/dev/null; then
    manifest_default=$(dd_manifest "$(dd_source_repo "$_hc_root")")
    manifest="${DHX_HOOKS_MANIFEST:-$manifest_default}"
  fi
fi
dhx_repo_root="${DHX_HOOKS_REPO_ROOT:-$dhx_live_root/dhx}"
hooks_dir="${DHX_HOOKS_INSTALL_DIR:-$HOME/.claude/hooks}"
hw_lib="${DHX_HOOKS_WIRING_LIB:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../scripts/lib/hooks-wiring.sh}"

if [[ -f "$manifest" ]]; then
  if [[ -r "$hw_lib" ]] && source "$hw_lib" 2>/dev/null && declare -F hw_classify >/dev/null; then
    # ${CLAUDE_PLUGIN_ROOT} resolves to the plugin dir two levels up from hooks/hooks.json.
    # Default uses the canonical path; fixture manifests don't reference it.
    hw_rows=$(hw_classify "$manifest" "$(dirname "$(dirname "$manifest_default")")" "$dhx_repo_root" "$hooks_dir")
    hw_rc=$?
    if (( hw_rc != 0 )); then
      hooks_wiring="LIB_MISSING"
    elif [[ "$hw_rows" == UNPARSEABLE$'\t'* ]]; then
      hooks_wiring="UNPARSEABLE"
    else
      broken=$(grep -c . <<<"$hw_rows")
      (( broken > 0 )) && hooks_wiring="BROKEN:$broken"
    fi
  else
    hooks_wiring="LIB_MISSING"
  fi
fi

# --- gsd-shipped file integrity (machine-wide, 2026-10-06) ---
# Do the manifest-listed gsd files under ~/.claude/hooks/ + scripts/ still hold the bytes the
# installer wrote? The canonical-mirror gate guards these paths against Edit/Write, but a shell
# write (the 2026-07-14 dotfiles `ln -sf` clobber, silent ~2 days) is invisible to it, and the
# statusline drift trees re-baseline each session. The classifier is scripts/lib/gsd-integrity.sh
# (raw-bytes-first, sym's version-stamp tolerated, symlinks flagged); this block only summarises
# its rows. A lib that cannot run reads LIB_MISSING, never ok — the hooks_wiring rule above.
# Machine-wide: it reads $HOME/.claude only. ~5ms at gsd-core 1.16.0 (57 files, 2026-10-06).
gsd_integrity="ok"
gi_lib="${DHX_GSD_INTEGRITY_LIB:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../scripts/lib/gsd-integrity.sh}"
if [[ -r "$gi_lib" ]] && source "$gi_lib" 2>/dev/null && declare -F gi_classify >/dev/null; then
  gi_rows=$(gi_classify "$HOME/.claude"); gi_rc=$?
  if (( gi_rc != 0 )); then gsd_integrity="LIB_MISSING"; else gsd_integrity=$(gi_summary "$gi_rows"); fi
else
  gsd_integrity="LIB_MISSING"
fi

# --- CCS lanes' managed plugins/ links (machine-wide, 2026-12-12) ---
# Has any set-up CCS lane's `plugins/<entry>` link into ~/.ccs/shared/plugins been replaced by a
# private file? Claude Code writes installed_plugins.json by temp file + rename(2) — on `claude plugin
# update`, and at launch when managed settings enable a plugin the registry lacks — and CCS then
# reconciles wholesale newer-wins at that lane's next launch, so lanes silently diverge or roll each
# other back (all four GSD lanes held private copies on 2026-12-12; nothing ambient said so). The
# classifier is scripts/lib/plugin-links.sh (it mirrors skills `dhx-sym.sh verify-plugin-links`
# but counts only set-up lanes, so the bare `canary` instance cannot hold the token forever); this
# block only summarises its rows. A lib that cannot run reads LIB_MISSING, never ok — the
# hooks_wiring rule above.
#
# HOOKS-NATIVE, not a consumer of the skills verb or of sym-health.json (decided 2026-12-12, see
# docs/decisions.md row): the verb has no set-up filter (it reports canary's 9 rows today and its
# text rows are not a contract), costs ~0.27 s of bash startup per call against ~30 ms here, and
# the sym-health.json publish is fresh only for an hour after a /dhx:sym run, so it is not ambient.
# MACHINE-WIDE, so health.json and no lane stamp: the sweep covers every lane and reads $HOME paths
# only, so every lane computes the same answer — the reason sym-health.json needed a config_dir
# stamp (a per-lane input) does not arise. No repair: there is none by design (skills sym SKILL.md);
# the statusline token points at the operator recipe.
plugin_links="LIB_MISSING"
pl_lib="${DHX_PLUGIN_LINKS_LIB:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../scripts/lib/plugin-links.sh}"
if [[ -r "$pl_lib" ]] && source "$pl_lib" 2>/dev/null && declare -F pl_classify >/dev/null; then
  pl_rows=$(pl_classify "$HOME" "${PROFILE_LINK_ITEMS[@]}"); pl_rc=$?
  (( pl_rc == 0 )) && plugin_links=$(pl_summary "$pl_rows")
fi

# --- Write MACHINE-WIDE health cache (atomic via temp + mv) ---
# Every field here is computed against a hardcoded $HOME path, so whichever lane
# wrote last, the reading is valid for all of them — last-writer-wins is CORRECT
# for this object and the existing whole-file write is kept unchanged.
#
# TWO fields are deliberately absent, both because they are computed against
# $CLAUDE_CONFIG_DIR and therefore belong to a lane rather than to the machine:
# missing_symlinks and plugin_keys. Both moved to $LANE_FILE below. Do NOT
# reinstate either here as a mirror — a second copy with different semantics is
# the stale trap this split removes, and statusline-wrapper.js now overwrites any
# legacy missing_symlinks it finds so an old cache can never leak one.
#
# plugin_keys moved on 2026-09-16, later than missing_symlinks and by a separate
# decision, because the reason it could not move earlier expired. That reason was
# real: its fast path takes a verdict from sym-health.json, which the skills-repo
# /dhx:sym publishes from whatever lane the operator was in, and which at the time
# carried NO lane identity — so a per-lane slot would still have been stamped with
# a foreign lane's answer, and sharding a destination cannot fix an unstamped
# source. That source is stamped now: it carries config_dir, and the fast path
# above accepts it only on a realpath match, falling back to this lane's own
# settings.json otherwise. Both branches resolve $CLAUDE_CONFIG_DIR, so the field
# was always mechanically per-lane; once the source was stamped, nothing was left
# holding it here. Reversing docs/decisions.md 2026-09-15 AC-3 ("fields that are
# genuinely machine-wide (plugin_keys, hooks_wiring) stay shared") is deliberate:
# that classification was wrong for plugin_keys and remains correct for
# hooks_wiring, which walks $HOME/.claude/hooks paths only.
# See docs/decisions.md 2026-09-16 plugin-keys lane-scoping row.
# --- Windows managed-settings root (machine-wide, 2026-10-02) ---
# On WSL, CC 2.1.287 lets "/mnt/c/Program Files/ClaudeCode" REPLACE /etc/claude-code as the
# managed file tier when wslInheritsWindowsSettings is on, so the mod policy seated in /etc could
# be outranked without /etc changing. statusline-wrapper.js reads the policy live every render
# (scripts/lib/mod-policy.js) but must not stat /mnt/c there: it is 9p and can stall. So this
# one existence test runs here, at session start, and the wrapper renders `mod-policy:?` on
# `present`. Existence only — whether inheritance is on lives in that folder or in HKLM, and
# HKLM needs reg.exe. Absent today (measured 2026-10-02). See docs/decisions.md row
# "Mod policy lapse check".
mod_policy_windows="absent"
[[ -e "${DHX_MOD_POLICY_WINDOWS_ROOT:-/mnt/c/Program Files/ClaudeCode}" ]] && mod_policy_windows="present"

tmp="$CACHE_FILE.tmp.$$"
cat > "$tmp" <<EOF
{"worktree_patches":"$wt_state","read_guard":"$rg_state","claude_md":"$claude_md_state","settings_chain":"$settings_chain","hooks_wiring":"$hooks_wiring","hooks_delivery":"$hooks_delivery","gsd_integrity":"$gsd_integrity","plugin_links":"$plugin_links","mod_policy_windows":"$mod_policy_windows","checked":$(date +%s)}
EOF
mv -f "$tmp" "$CACHE_FILE"

# --- Mod inventory (lane-sensitive, 2026-10-01) ---
# Does any plugin enabled in THIS lane ship a Claude Code mod (a hooks file naming
# `"modules"`)? A mod runs above every non-managed command hook, dhx's guards included, and
# can rewrite or answer a tool call before they see it (measured 2026-10-01:
# reports/2026-10-01-mod-prevention-probe/). INVENTORY, not protection — a loaded mod has
# $.fs and could rewrite this very cache. The scope, the three places `modules` can sit and
# the root resolution live in the lib header (scripts/lib/mods-scan.js); this block only
# turns its JSON into one token. Plain scan every start, no change gate: a gate must read the
# same files to know they changed (operator steer 2026-10-01, docs/decisions.md row).
#
# THIRD lane-sensitive field (after missing_symlinks and plugin_keys): enabledPlugins comes
# from $config_dir/settings.json, so the reading goes to $LANE_FILE, never $CACHE_FILE.
#
# States: ok | found:<names> | unknown:<names>. A missing lib, a missing node, a scanner that
# times out or prints garbage all land on `unknown:scanner` — never `ok`, the same rule the
# hooks_wiring block above follows for LIB_MISSING. found outranks unknown. The value is
# allowlisted to [A-Za-z0-9_.,:@?-] before it is interpolated into JSON, because plugin
# names come from a settings file's keys and nothing else bounds them.
mods_state="unknown:scanner"
mods_lib="${DHX_MODS_SCAN_LIB:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../scripts/lib/mods-scan.js}"
if [[ -r "$mods_lib" ]] && command -v node >/dev/null 2>&1; then
  mods_json=$(timeout 5 node "$mods_lib" "$config_dir" 2>/dev/null)
  mods_parsed=$(jq -r 'if (.found|length)>0 then "found:" + (.found|join(","))
                       elif (.unknown|length)>0 then "unknown:" + (.unknown|join(","))
                       else "ok" end' <<<"$mods_json" 2>/dev/null)
  mods_parsed=$(tr -cd 'A-Za-z0-9_.,:@?-' <<<"$mods_parsed")
  [[ -n "$mods_parsed" ]] && mods_state="$mods_parsed"
fi

# --- Write PER-LANE health sidecar (atomic via temp + mv) ---
# Empty $LANE_FILE means the config dir failed the allowlist at the head of this
# script (a sandbox tmpdir, an unexpected root). Writing nothing is deliberate:
# the reader then finds no reading for that lane and renders `symlinks:?` rather
# than a count, which is the honest answer and keeps the key space bounded.
#
# SINCE 2026-09-16 THAT REFUSAL ALSO COSTS plugin_keys, and the cost was weighed
# rather than discovered: a lane the allowlist refuses now has no plugin_keys
# reading anywhere, where before it had one in the shared object. That is the
# same posture missing_symlinks already took, and the value it loses was another
# lane's answer whenever two lanes disagreed. The cross-repo reader fails CLOSED
# on the absence (sym-gsd-update-report.md step 12.5 check 2) rather than
# treating "no reading" as healthy — the false-clean direction this whole arc
# exists to close.
#
# config_dir_real is safe to interpolate into JSON without escaping because the
# allowlist above admits only $HOME/.claude or $HOME/.ccs/instances/<[A-Za-z0-9_-]+>.
# $plugin_keys carries NO such guarantee and never did: on the fast path it is
# whatever string sym-health.json held. It is interpolated here exactly as it was
# interpolated into $CACHE_FILE before the move — unchanged exposure, moved
# destination — so this line is not the place to fix it if it ever matters.
if [[ -n "$LANE_FILE" ]]; then
  ltmp="$LANE_FILE.tmp.$$"
  cat > "$ltmp" <<EOF
{"config_dir":"$config_dir_real","missing_symlinks":$missing,"plugin_keys":"$plugin_keys","mods":"$mods_state","checked":$(date +%s)}
EOF
  mv -f "$ltmp" "$LANE_FILE"
fi

# --- Clear THIS session's drift snapshots (scoped, not global) ---
# Wrapper now keys snapshots by (session_id, process_start_ticks), so /resume
# into a new process gets a fresh file without needing this hook to run. Hook
# still earns its keep for /clear and /compact events where process identity is
# unchanged but the user wants a fresh drift baseline. Glob matches both the
# process-stamped format (`-p<ticks>.json`) and the legacy session-id-only
# format (for macOS fallback + migration). Other sessions' snapshots intact.
# WR-01 (Phase 20 code-review follow-up): SESSION_ID is untrusted (read from
# stdin JSON). The second rm arg interpolates it UNQUOTED into a glob, so a
# session_id of `*` would expand to `drift-snapshot-*-*.json` and delete EVERY
# session's snapshots — the same untrusted-input-as-filename class the read-guard
# hardened against (D-11). Allowlist the UUID shape (hex + hyphens + underscore)
# before the rm; a non-conforming id skips the targeted prune (the -mtime +30
# catchall below still reclaims it). Allowlist, not denylist: one check rejects
# /, \, .. and every glob metachar (*, ?, [), while the intentional trailing `-*`
# glob stays outside the variable.
if [[ -n "$SESSION_ID" && "$SESSION_ID" =~ ^[A-Za-z0-9_-]+$ ]]; then
  rm -f "$CACHE_DIR/drift-snapshot-${SESSION_ID}.json" "$CACHE_DIR"/drift-snapshot-${SESSION_ID}-*.json
fi

# --- Prune orphan drift snapshots (Linux: live-tick cross-check) ---
# Fast path: a snapshot filename carries `-p<ticks>` (HP-016 field 22) and any
# ticks value not present in a live CC process is an orphan. 1h mtime grace
# handles newly-started CC processes whose hook just fired (this session or a
# sibling coming up in the same minute). Non-Linux (no /proc) skips this block
# and relies on the 30d sweep below.
#
# Keeps the cache scannable during debugging — `ls ~/.cache/dhx/` stays a
# handful of files instead of hundreds. Not a correctness fix; hygiene only.
# Each live session still keys on its own (session_id, ticks), so no probe
# cares which dead sessions' snapshots survived.
if [[ -d /proc ]]; then
  live_ticks=$(for pid in $(pgrep -f 'bin/claude' 2>/dev/null); do
    awk '{print $22}' /proc/"$pid"/stat 2>/dev/null
  done | sort -u)
  now=$(date +%s)
  for f in "$CACHE_DIR"/drift-snapshot-*-p*.json; do
    [[ -f "$f" ]] || continue
    ticks=$(basename "$f" | sed -nE 's/^drift-snapshot-.*-p([0-9]+)\.json$/\1/p')
    [[ -z "$ticks" ]] && continue
    mtime=$(stat -c '%Y' "$f" 2>/dev/null || echo 0)
    (( now - mtime < 3600 )) && continue
    if ! grep -Fxq "$ticks" <<<"$live_ticks"; then
      rm -f "$f"
    fi
  done
fi

# --- Prune stale drift cache files (>30 days) ---
# Every prune below is held to -maxdepth 1 (2026-11-21): all three target names are written at
# depth 1 by construction (statusline-wrapper.js, dhx-read-guard.js, this script), and an
# unbounded walk scaled with whatever other tools left under ~/.cache/dhx. INVARIANT: a writer
# that ever puts one of these names below depth 1 must get its own prune.
# Probe: tests/probes/probe-health-check-prune-depth.sh.
# Catchall for non-Linux (no /proc orphan sweep above) and for legacy files
# without `-p<ticks>` suffix (macOS fallback path from HP-016, pre-2026-04-16
# snapshots). Defense-in-depth: any file the orphan sweep missed, the 30d TTL
# eventually collects. session-start-*.json and session-version-*.txt were
# prior drift designs obsoleted by the snapshot-comparison scheme; nothing
# writes them anymore — one-time purge happened 2026-04-16 under the drift-fix
# orchestration.
find "$CACHE_DIR" -maxdepth 1 -name 'drift-snapshot-*.json' -mtime +30 -delete 2>/dev/null

# --- Prune stale PARTIAL-READ NOTE seen-sets (CAL-POLISH-02, D-05) ---
# Per-session seen-set JSONLs keyed on (session_id, CC-process-start-ticks) gate
# the dhx-read-guard.js PARTIAL-READ NOTE to once-per-(session,file). They are
# ephemeral — a /resume rotates the ticks suffix and abandons the old file — so a
# 1-day TTL is intentional (much tighter than the 30d drift-snapshot catchall).
find "$CACHE_DIR" -maxdepth 1 -name 'partial-read-seen-*.jsonl' -mtime +1 -delete 2>/dev/null

# --- Prune sidecars for lanes that stopped starting sessions (>30 days) ---
# Cardinality is already bounded by the allowlist (one entry per CCS instance
# plus `default`), so this is hygiene, not a safety bound — it collects the
# sidecar of an instance that was deleted, matching the 30d catchall two blocks
# up and the file's own "keep the cache scannable during debugging" discipline.
# Deleting a dormant lane's reading is CORRECT, not lossy: the reader then
# renders `symlinks:?` for that lane, which is true — nothing has checked it for
# a month. 30d (not 1d) because a lane legitimately goes weeks between sessions.
find "$CACHE_DIR" -maxdepth 1 -name 'health-lane-*.json' -mtime +30 -delete 2>/dev/null

exit 0
