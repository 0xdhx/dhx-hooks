#!/usr/bin/env bash
# dhx-gsd-canonical-mirror-gate.sh — PreToolUse hook (Write|Edit matcher)
# Patterns: HP-007, HP-009, HP-015, HP-031
#
# Guards direct Edit/Write to gsd-managed files against unmirrored drift.
# Two families of guarded surface, each with its own tier source:
#
#   MIRROR surfaces — the ~/.claude/gsd-core/ subtree plus the prefix-managed
#   dirs gsd-update also clobbers, ~/.claude/{agents,skills,commands}/gsd-*
#   (added 2026-07-15). Tier source: backup-meta.json. With a READABLE
#   backup-meta, blocks (exit 2) every edit that lacks a valid draft-buffer
#   marker: a path with a canonical-mirror copy is flagged load-bearing, all
#   other paths as unmirrored work-in-progress (block-all steady state, ratified
#   2026-07-14; since 2026-11-04 the MIRROR picks the message, not files[]). Corrupt/unreadable
#   backup-meta fails safe to BLOCK; ABSENT backup-meta (fresh install) warns
#   (exit 1). Remediation: draft-buffer marker, or cp into gsd-local-patches/.
#
#   MANIFEST surfaces — ~/.claude/hooks/ and ~/.claude/scripts/ (added
#   2026-10-06). gsd-shipped files there share the directory with dhx-owned
#   ones and follow no naming convention (hooks/ is mixed, scripts/ has no
#   gsd- prefix at all), so the discriminator is membership of REL_PATH in
#   gsd-file-manifest.json `.files`. Listed → BLOCK; not listed → silent;
#   manifest absent → WARN; manifest unparseable / `.files` not an object →
#   fail-safe BLOCK; in those two degraded states a dhx-* basename still
#   passes (the manifest never lists a dhx- name). Remediation: draft-buffer
#   marker, or a REGISTERED FORK — never cp into gsd-local-patches/, which
#   is not how these surfaces survive an update (hooks: parallel file +
#   settings rewire; scripts: build-artifact-patch, whose *.cjs files
#   gsd-update's mirror replay skips).
#
#   THE ORACLE — gsd-file-manifest.json itself (added 2026-10-07). It is the
#   one list the manifest surfaces above trust: un-listing a file there would
#   silence this gate AND the gsd_integrity SessionStart check for it. Its only
#   legitimate writer is the gsd installer (a node process, never a tool call),
#   which regenerates it on every gsd update, so ANY Edit/Write that IS the
#   manifest (same inode, `-ef`, whatever the spelling: a CCS lane's file
#   symlink, `..`, a hardlink) BLOCKS (exit 2), whatever its content or state —
#   the file the gate trusts AND the live ~/.claude default when the
#   DHX_GSD_MANIFEST probe seam points that trust elsewhere.
#   Nothing unlocks it — no draft-buffer marker (there is no hand-edit to
#   authorise) and not DHX_SKIP_DRIFT_GATE=1 either (that switch disables every
#   OTHER arm; a session launched with it set, e.g. a headless child, must still
#   not hand-edit the oracle). Bash, which this gate never sees, stays the
#   operator's emergency route. Remediation: re-run the gsd installer.
#
# Silent (exit 0) outside these families and whenever a valid marker names
# the file. Before any arm is tried, the path's directory is resolved
# PHYSICALLY (2026-10-07): a write whose directory really lives under
# ~/.claude is classified by that ~/.claude spelling, however it was spelled
# (`//`, `.`, `..`, a CCS lane alias, any directory symlink). Then any write
# that IS a listed hooks/ or scripts/ file (same inode, `-ef`) is re-keyed to
# the listed spelling, whatever it was typed as.
#
# Hot path (per D-07/D-27): a single jq parse extracts `tool_input.file_path`
# from the stdin envelope, then a `case` path-prefix check exits 0 immediately
# for writes outside the guarded dirs. The common (non-GSD) write pays the
# envelope jq parse plus ONE `realpath` fork (its directory, ~1 ms; measured
# 2026-10-07: the whole gate ~13 ms/call on an unguarded path before it). That
# fork departs from the D-07/D-27 "fork-free hot path" rule by operator ruling
# 2026-10-07 ("A: fork on every write"): it is what catches a directory alias
# planted anywhere, including outside ~/.claude. The
# identity step forks one jq (the manifest's key list, ~4 ms) and stats. The
# lane-alias readlinks, the
# manifest jq read, and the marker + backup-meta reads run ONLY on their own
# rare branches.
#
# ════════════════════════════════════════════════════════════════════════════
# SCOPE (HP-003 reframe, 2026-04-21): fires for parent AND subagent writes.
# ════════════════════════════════════════════════════════════════════════════
# PreToolUse:Write and PreToolUse:Edit propagate from Agent subprocesses to
# parent-registered hooks. A subagent edit to a fork-tracked GSD file bypasses
# the canonical mirror just as a top-level edit does — uniform enforcement
# intended; the hook does NOT branch on agent_id.
#
# Suppression: DHX_SKIP_DRIFT_GATE=1 — every arm EXCEPT the oracle (see THE ORACLE).
#
# Env overrides (for SAFE_FOR_LIVE probes per Plan 16-05 Task 5.3):
#   DHX_DRAFT_BUFFER_DIR — defaults to $HOME/.cache/dhx
#   DHX_BACKUP_META      — defaults to $HOME/.claude/gsd-local-patches/backup-meta.json
#   DHX_GSD_MANIFEST     — defaults to $HOME/.claude/gsd-file-manifest.json
#
# Source-of-truth: ~/repos/hooks/dhx/dhx-gsd-canonical-mirror-gate.sh
# Symlinked to:    ~/.claude/hooks/dhx-gsd-canonical-mirror-gate.sh
#                  (installed via 'ln -sfn' per D-30 — idempotent; tolerates
#                   pre-existing stale symlinks on re-run)
#
# ────────────────────────────────────────────────────────────────────────────
# INVARIANT (HP-031 — gate hook is the marker-reader half; cross-decl site #3):
#   1. The draft-buffer marker file is the runtime escape valve. A single
#      `[ -f "$MARKER" ]` test gates the hot path BEFORE any jq parse of it.
#   2. backup-meta.json is INSTALLER state (skills DEC-2026-09-06 and
#      DEC-2026-11-04-fork-lists-reconciled-at-repo-boundary), never the fork list:
#      it is jq-read once per invocation, ONLY when the target is in the guarded
#      subtree AND the marker is absent/invalid, and only to pick the TIER
#      (readable → block, corrupt → block fail-safe, absent → WARN). The MESSAGE is
#      picked by the canonical mirror itself: a mirror copy of $REL_PATH beside
#      backup-meta.json = a load-bearing fork-tracked file; none = an unmirrored
#      edit. Under the block-all steady state both messages exit 2.
#   3. Tiered emit (block-all steady state, ratified 2026-07-14): exit 2 for
#      ANY mirror-surface path when backup-meta is readable (member or not) or
#      corrupt (fail-safe); exit 1 ONLY when backup-meta is absent
#      (fresh-install advisory); exit 0 silent for unguarded paths or a
#      valid marker. Manifest surfaces never consult backup-meta: their tier
#      is the manifest state (see the INVARIANT at the manifest read below).
#   4. The oracle (gsd-file-manifest.json itself) is the one exception to 1-3:
#      exit 2 always, decided before the marker test, which it never reaches,
#      and before DHX_SKIP_DRIFT_GATE is honoured.
# ────────────────────────────────────────────────────────────────────────────

set -uo pipefail   # NOT -e: must tolerate jq failures in the optional marker-read path

# Suppression escape valve (matches dhx-watch-digest.sh convention). Since 2026-10-07 it
# is honoured right AFTER the oracle check (below), not here: the switch silences every
# arm but the manifest itself. Cost when set: the path work up to that check.
SKIP_GATE=0
[ "${DHX_SKIP_DRIFT_GATE:-0}" = "1" ] && SKIP_GATE=1

# Stdin envelope (HP-009 + HP-015 graceful-degrade — never block on a bad envelope)
INPUT=$(cat 2>/dev/null || true)
[ -z "$INPUT" ] && exit 0
echo "$INPUT" | jq -e . >/dev/null 2>&1 || exit 0

# jq precondition — if jq is missing the gate cannot reason; fail open (exit 0)
command -v jq >/dev/null 2>&1 || exit 0

# Single field-extraction parse (per D-27; the `jq -e .` above is the only other parse):
# file_path + session_id, NUL-framed (the 2026-09-25 envelope-parse ruling). BYTE-EXACT
# since 2026-10-07: `$(jq -r …)` stripped trailing newlines, so a distinct file named
# `gsd-file-manifest.json<LF>` was classified as the manifest and `hooks/<listed><LF>` was
# re-keyed onto the listed file — false BLOCKs (backlog brief 2026-10-07-mirror-gate-
# trailing-newline-path-misidentified) — while a HARDLINK of a guarded file named with a
# trailing <LF> was stripped to a name that does not exist, missed identity, and PASSED.
# NUL policy per field: file_path DROPS a NUL, exactly
# as the old `$( )` did, so a guard decision never loosens on one; session_id ESCAPES it to
# the two chars `\0`, which the sanitizer below empties (no marker possible — fail-safe).
# Exactly ONE envelope: `jq -e .` above accepts a JSON STREAM, and per-envelope reads would
# take the first object's fields and block where the old joined `$(jq -r)` string matched
# nothing (close review round 1) — a bad envelope never blocks, so a stream errors here.
# The fallback catches a parse that dies before the delimiters (a stream, a non-object
# tool_input); `read` cannot see a jq failure after both were written, and none exists here.
{ IFS= read -r -d '' FILE; IFS= read -r -d '' SESSION_ID; } < <(printf '%s' "$INPUT" | jq -n -j '
  [inputs] | if length != 1 then error("not one envelope") else .[0] end |
  (.tool_input.file_path // "" | tostring | gsub("\u0000"; "")), "\u0000",
  (.session_id // "" | tostring | gsub("\u0000"; "\\0")), "\u0000"' 2>/dev/null) || { FILE=""; SESSION_ID=""; }
[ -z "$FILE" ] && exit 0

# Session-id sanitization (T-16-06 marker-path-injection defense). This guard
# INTENTIONALLY diverges from the statusline-wrapper.js:1136 JS guard
# `!/[/\\]|\.\./.test(sessionId)`: the JS guard is reached only inside an
# `if (sessionId && ...)` truthiness pre-check, so the empty/missing case never
# reaches it. Bash has no such short-circuit here, so the empty case is folded
# in explicitly below. An empty/missing id cannot key a marker file — normalize
# it (and any traversal-bearing id) to "" so it is treated as un-annotatable:
# the gate still fires its tier (fail-safe), it just can never present a valid
# marker. The downstream `[ -n "$SESSION_ID" ]` at the marker check then skips
# the marker lookup entirely for the normalized-empty case.
case "$SESSION_ID" in
  ''|*[/\\]*|*..*) SESSION_ID="" ;;   # normalize: no valid marker possible
esac

# Physical location (2026-10-07). Every arm below — and the manifest key REL_PATH —
# is a LITERAL string match, so the gate must classify the spelling the KERNEL
# writes, not the one the tool call typed. Three close-review rounds of the
# manifest arms each found a spelling that reached a listed file past every
# arm: `hooks//lib/git-cmd.js`; `hooks/alias/../git-cmd.js` with `alias ->
# lib/nested` (the kernel follows `alias` BEFORE applying `..`, so no lexical
# collapse is right); and `hooks/direct/git-cmd.js` with `direct -> lib`. Chasing
# spellings does not converge; resolving where the write physically lands does.
#   The DIRECTORY is resolved with `realpath -m` (every component, symlinks
#   followed in the kernel's order; a missing tail lexical, since the kernel
#   would ENOENT and a Write creating it makes the lexical result the real one).
#   The FINAL component is re-appended unresolved: Claude Code 2.1.292's Edit and
#   Write refuse a file_path whose final component is a symlink ("it is a
#   symbolic link"), and following it would turn a ~/.claude/hooks/dhx-* link
#   into its ~/repos target.
#   A result under the physical ~/.claude is classified by its ~/.claude spelling
#   (a ~/.claude that is itself a link maps back). One with a `..` segment is
#   classified physically wherever it lands. Anything else keeps its spelling with
#   `//` and `/./` collapsed lexically (`realpath -ms`; exact, they never meet a
#   symlink) — so a guarded spelling whose physical home is OUTSIDE ~/.claude (a
#   linked gsd skill dir) stays guarded.
# Cost: the one `realpath` fork; a second only for `//`/`/./` spellings or a
# linked ~/.claude. A failed resolution leaves FILE unchanged.
# Every resolution is read NUL-terminated (`realpath -z` + `read -d ''`), never `$( )`:
# command substitution strips trailing newlines, so a directory segment ending in one
# (`~/.claude<LF>/gsd-file-manifest.json`) resolved onto the manifest (2026-10-07).
# (Spelling-independent membership for the hooks/ + scripts/ surfaces is the File
# identity step below; this block serves the prefix arms and the arm routing.)
# `if [[ ]]`, never a `case "$FILE"` block: the arm block below must stay the FIRST
# `case "$FILE" in` (probe-draft-buffer-gate-key-parity.sh discovers arms from it).
_base=${FILE##*/}
if [[ "$FILE" == */* ]]; then _dir=${FILE%/*}; else _dir=.; fi
if [ -z "$_base" ] || [ "$_base" = "." ] || [ "$_base" = ".." ]; then
  IFS= read -r -d '' _phys < <(realpath -mz -- "$FILE" 2>/dev/null) || _phys=""
else
  IFS= read -r -d '' _pd < <(realpath -mz -- "${_dir:-/}" 2>/dev/null) || _pd=""
  _phys=""; [ -n "$_pd" ] && _phys="${_pd%/}/$_base"
fi
_hc="$HOME/.claude"
if [ -L "$_hc" ]; then IFS= read -r -d '' _phc < <(realpath -mz -- "$_hc" 2>/dev/null) || _phc=""; else _phc="$_hc"; fi
if [ -n "$_phys" ] && [ -n "$_phc" ] && [[ "$_phys" == "$_phc/"* ]]; then
  FILE="$_hc/${_phys#"$_phc"/}"
elif [ -n "$_phys" ] && [[ "$FILE" == */../* || "$FILE" == */.. ]]; then
  FILE="$_phys"
elif [[ "$FILE" == *//* || "$FILE" == */./* || "$FILE" == */. ]]; then
  IFS= read -r -d '' _norm < <(realpath -msz -- "$FILE" 2>/dev/null) || _norm=""
  [ -n "$_norm" ] && FILE="$_norm"
fi

# CCS lane-alias rewrite (2026-10-06). Every lane dir carries symlinks
# ~/.ccs/instances/<lane>/{hooks,gsd-core,agents,…} → ~/.claude/<same>, and
# "$CLAUDE_CONFIG_DIR/gsd-core/…" spells exactly that alias — so before this a
# write through it missed every literal arm below and exited 0 (reproduced
# against the 2026-10-06 gate on a lane gsd-core workflow). The draft-buffer
# writer also rejects the alias spelling, so it could not be authorised either.
# INVARIANT: the rewrite is decided by RESOLUTION, never by spelling — lanes b
# and d keep a REAL scripts/ dir of their own, which must stay unguarded; only a
# lane top-level dir whose realpath equals that of ~/.claude/<same> is rewritten.
# Cost: two readlink forks, paid only on writes under ~/.ccs/instances/.
# (Since 2026-10-07 the physical-location block above already maps a lane alias
# that resolves into ~/.claude; this rewrite is kept as the explicit, probed form.)
# (An `if [[ ]]`, not a `case "$FILE"` block, on purpose: the arm block below must
# stay the FIRST `case "$FILE" in` — probe-draft-buffer-gate-key-parity.sh
# discovers the guarded arms from exactly that block.)
if [[ "$FILE" == "$HOME/.ccs/instances/"*/*/* ]]; then
  _lane_rest="${FILE#"$HOME/.ccs/instances/"}"        # <lane>/<top>/<rest>
  _lane="${_lane_rest%%/*}"
  _below="${_lane_rest#*/}"                             # <top>/<rest>
  _top="${_below%%/*}"
  case "$_lane/$_top" in
    *..*|./*|*/.) ;;                                    # never resolve a traversal-bearing spelling
    *)
      _alias_real=$(readlink -f "$HOME/.ccs/instances/$_lane/$_top" 2>/dev/null)
      _canon_real=$(readlink -f "$HOME/.claude/$_top" 2>/dev/null)
      if [ -n "$_alias_real" ] && [ "$_alias_real" = "$_canon_real" ]; then
        FILE="$HOME/.claude/$_below"
      fi
      ;;
  esac
fi

# File identity (2026-10-07). A write is to a listed hooks/ or scripts/ file iff it
# IS that file — same device + inode (`-ef`, a builtin: no fork) — whatever the
# spelling. Four close-review rounds each found a spelling that reached a listed
# file past the string arms (`//`; `alias/../`; a key whose OWN directory is a
# link; then that link pointing OUT of ~/.claude, where no arm could see it);
# identity has no spelling to miss, and catches a hardlink under any name too. A
# target that does not exist yet is the listed file iff a listed file of that
# basename lives in the same directory (`-ef` on the parent dirs) — the listed
# file is then necessarily missing too, or the target would exist.
# A match re-keys FILE to the listed spelling, so the arms, the message, the
# `add` path and the marker key all see the canonical one.
# Cost: one jq read of the manifest's 57 hooks/ + scripts/ keys per Write/Edit
# (~4 ms), plus up to 57 `-ef` tests (no fork). There is deliberately NO cache: a
# cache is a second oracle with states of its own: 107ad0c1's cache failed open when
# ~/.cache/dhx was unwritable (close review round 5), and 2a74b0a9's `-nt` freshness
# test would trust a stale cache after a WSL2 clock lag gave a reinstalled manifest
# an OLDER mtime (closer's own audit). Read the oracle itself.
# An absent manifest, an unparseable one, or `.files` not an object yields no keys;
# the arms' degraded-state tiers below still apply.
GSD_MANIFEST="${DHX_GSD_MANIFEST:-$HOME/.claude/gsd-file-manifest.json}"
_keys=()
# Keys are read NUL-delimited (`--raw-output0`, jq >= 1.7) so a key containing a
# newline stays ONE key: close review round 6 split `hooks/aaa<LF>z` into a phantom
# `hooks/aaa`, which — hardlinked to a listed file — re-keyed that file's CANONICAL
# path onto an unlisted spelling and let the write through. A key containing NUL
# cannot name a file and is dropped. On an older jq the flag fails; the fallback is
# newline-delimited with every newline-bearing key DROPPED (no phantom possible; such
# a key is then checked by its exact spelling only).
_kf='if (.files | type) == "object" then (.files | keys[] | select(startswith("hooks/") or startswith("scripts/")) | select(test("\u0000") | not)) else empty end'
if [ -f "$GSD_MANIFEST" ]; then
  mapfile -d '' -t _keys < <(jq --raw-output0 "$_kf" "$GSD_MANIFEST" 2>/dev/null)
  wait "$!" 2>/dev/null; _krc=$?          # jq's own status (bash >= 4.4 waits on a process substitution)
  if [ "$_krc" != 0 ]; then
    _keys=()
    mapfile -t _keys < <(jq -r "$_kf"' | select(test("\n") | not)' "$GSD_MANIFEST" 2>/dev/null)
  fi
fi
# A spelling that is ITSELF a listed key is never re-keyed: identity only maps an
# UNLISTED spelling onto a listed file, so the canonical path never depends on it.
_listed_as_is=0
if [[ "$FILE" == "$HOME/.claude/"* ]]; then
  for _k in "${_keys[@]}"; do [ "$_k" = "${FILE#"$HOME/.claude/"}" ] && { _listed_as_is=1; break; }; done
fi
if [ "${#_keys[@]}" -gt 0 ] && [ "$_listed_as_is" = 0 ]; then
  if [ -e "$FILE" ]; then
    for _k in "${_keys[@]}"; do
      [ -n "$_k" ] && [ "$FILE" -ef "$HOME/.claude/$_k" ] && { FILE="$HOME/.claude/$_k"; break; }
    done
  else
    _b=${FILE##*/}
    for _k in "${_keys[@]}"; do
      [ "${_k##*/}" = "$_b" ] || continue
      [ "${FILE%/*}" -ef "$HOME/.claude/${_k%/*}" ] && { FILE="$HOME/.claude/$_k"; break; }
    done
  fi
fi

# Manifest identity (2026-10-07). The oracle itself is recognised the same way the
# listed files are: by identity, never by spelling. A write that IS the manifest
# (same inode — so `$CLAUDE_CONFIG_DIR/gsd-file-manifest.json`, each CCS lane's file
# symlink to it, a `..` route, a hardlink under any name all match) is re-keyed to
# $GSD_MANIFEST for the arm below. With the manifest absent, a write that would
# CREATE it (same basename, parent `-ef` its parent) is re-keyed too. Runs after the
# hooks/ + scripts/ identity step so the oracle has the last word. The live default
# ~/.claude/gsd-file-manifest.json is guarded even while DHX_GSD_MANIFEST points the
# gate's trust elsewhere (a probe seam): both are oracles. Cost: one `-e` and one `-ef`
# per oracle (builtins, no fork) on every write.
GSD_MANIFEST_DEFAULT="$HOME/.claude/gsd-file-manifest.json"
_oracles=("$GSD_MANIFEST")
[ "$GSD_MANIFEST" != "$GSD_MANIFEST_DEFAULT" ] && _oracles+=("$GSD_MANIFEST_DEFAULT")
for _o in "${_oracles[@]}"; do
  [ "$FILE" = "$_o" ] && break
  if [ -e "$_o" ]; then
    [ "$FILE" -ef "$_o" ] && { FILE="$_o"; break; }
  elif [ "${FILE##*/}" = "${_o##*/}" ] && [ "${FILE%/*}" -ef "${_o%/*}" ]; then
    FILE="$_o"; break
  fi
done

# D-07 happy path — case-statement path-prefix check; sub-millisecond, no fork,
# no further jq for non-GSD paths (per D-27 reword).
# INVARIANT (gsd-core 1.3.1, 2026-06-05): this literal MUST track the live gsd
# runtime dir name. @opengsd/gsd-core@1.3.1 renamed get-shit-done/ → gsd-core/;
# a stale name points the subtree gate at a MISSING dir, so every write to the
# live runtime silently passes the case-check → exit 0 → the write-protection
# gate is dead with no error. probe-gsd-roots-resolve.sh asserts this literal.
#
# INVARIANT (prefix-managed dirs, 2026-07-15): the three gsd-* arms below MUST
# track gsd-core's GSD_PREFIX_MANAGED_DIRS contract (gsd-tools.cjs ~:2353 —
# agents/skills/commands iterated with `startsWith('gsd-')`; verified against
# gsd-core@1.6.1). gsd-update overwrites (agents) or sweep-DELETES (skills,
# commands) exactly these prefix-matched entries, so an unmirrored direct edit
# there is clobbered on update just like an in-subtree edit — the 2026-07-15
# agents/ blind-spot closure (dotfiles c91968f registered the first fork-tracked
# agent; this gate arm makes the discipline reach it). REL_PATH derivation and
# backup-meta membership are prefix-agnostic and work unchanged for these arms.
# The draft-buffer escape valve was NOT, until 2026-10-06: the writer stored only
# gsd-core/-prefixed keys, so no `add` spelling could authorise an agents/,
# skills/ or commands/ file (reports/done/2026-08-01-draft-buffer-escape-valve-
# unreachable-outside-gsd-core.md). The writer now strips $HOME/.claude/ exactly
# as REL_PATH does, and the BLOCKED message below prescribes the absolute path,
# so a new arm needs no writer change — probe-draft-buffer-gate-key-parity.sh
# reads these arms and pins them. probe-gsd-roots-resolve.sh asserts every arm
# literal; probe-gsd-canonical-mirror-gate-tiered-outcome.sh pins block + dhx-* pass.
#
# INVARIANT (manifest surfaces, 2026-10-06): the hooks/ and scripts/ arms are
# DIRECTORY arms on purpose, and are NOT a guard by themselves — they only route
# the write to the manifest-membership test below, which exits 0 for anything
# gsd-file-manifest.json does not list. A prefix arm cannot express these
# surfaces (gsd 1.16.0 ships 33 hooks/ files, 5 without a gsd- prefix, and 24
# scripts/ files with none) and a directory-wide block would catch the 93 dhx-
# owned and stale cohabitants (every dhx-* hook symlink, scripts/dhx-sym.sh).
# They live INSIDE this case block so probe-draft-buffer-gate-key-parity.sh's
# arm discovery sees them.
#
# INVARIANT (the oracle, 2026-10-07): the "$GSD_MANIFEST" and "$GSD_MANIFEST_DEFAULT"
# arms are EXACT-FILE arms (no trailing `*`; the same string unless DHX_GSD_MANIFEST is
# set) and the only arms nothing opens — they block below, before the marker read.
# probe-draft-buffer-gate-key-parity.sh discovers exact-file arms separately from
# the prefix arms and pins that a marker naming either does NOT pass.
GSD_LIVE_ROOT="$HOME/.claude/gsd-core"
MANIFEST_SURFACE=""
ORACLE=0
case "$FILE" in
  "$GSD_MANIFEST") ORACLE=1 ;;           # the manifest itself — blocked outright (below)
  "$GSD_MANIFEST_DEFAULT") ORACLE=1 ;;   # the live default, even under a DHX_GSD_MANIFEST seam
  "$GSD_LIVE_ROOT/"*) ;;                 # in guarded subtree — continue to gate check
  "$HOME/.claude/agents/gsd-"*) ;;       # gsd-shipped agent (34 live) — overwritten on update
  "$HOME/.claude/skills/gsd-"*) ;;       # gsd-shipped skill dir — sweep-dir prune on update
  "$HOME/.claude/commands/gsd-"*) ;;     # gsd-staged command — sweep-dir prune on update
  "$HOME/.claude/hooks/"*) MANIFEST_SURFACE=hooks ;;      # guarded iff manifest-listed (below)
  "$HOME/.claude/scripts/"*) MANIFEST_SURFACE=scripts ;;  # guarded iff manifest-listed (below)
  *) exit 0 ;;             # not gsd-managed — silent pass
esac

# Derive REL_PATH for backup-meta membership + cp suggestion.
# e.g. /home/dhx/.claude/gsd-core/workflows/execute-phase.md
#   →  gsd-core/workflows/execute-phase.md
REL_PATH="${FILE#$HOME/.claude/}"

# The oracle: block outright — no marker read, no tier source, no draft-buffer
# prescription (a marker would not open it, so printing `add` would mislead).
if [ "$ORACLE" = 1 ]; then
  {
    echo "BLOCKED: edit of $REL_PATH — the gsd install manifest, the list this gate trusts to tell gsd-shipped hooks/ + scripts/ files from local ones."
    echo "It is regenerated by the gsd installer on every gsd update; never hand-edit it."
    echo "To change it, re-run the installer:"
    echo "  /dhx:sym gsd-update"
    echo "No draft-buffer marker unlocks this file."
  } >&2
  exit 2
fi
[ "$SKIP_GATE" = 1 ] && exit 0           # the suppression switch — every arm but the oracle

# Manifest membership (manifest surfaces only — hooks/, scripts/). One jq fork,
# reached only by writes under those two dirs.
# INVARIANT (2026-10-06): gsd-file-manifest.json `.files` is an OBJECT keyed by
# the ~/.claude-relative path — the same dialect as REL_PATH — so membership is
# `.files | has(REL_PATH)`. Four states, kept distinct:
#   listed    → guarded; continue to the marker check, then BLOCK (exit 2).
#   unlisted  → a dhx-owned or stale cohabitant → silent pass (exit 0) HERE,
#               before any marker read.
#   absent    → WARN (exit 1): cannot tell gsd-shipped from local.
#   corrupt   → unparseable JSON, or `.files` not an object → fail-safe BLOCK.
# In the two degraded states (absent, corrupt) membership is unknowable, so a
# dhx-* basename still passes: gsd never ships a dhx- name (0 of 57 hooks/ +
# scripts/ manifest keys, gsd-core 1.16.0, 2026-10-06), and without this carve-
# out a corrupt manifest would block every dhx hook edit through ~/.claude/hooks/
# — 11 of the 14 direct edits ever made under these dirs. A symlink is NOT an
# exemption: link type proves no fork registration, and `ln -sf` was the
# 2026-07-14 clobber itself.
MANIFEST_STATE=""
if [ -n "$MANIFEST_SURFACE" ]; then
  if [ ! -f "$GSD_MANIFEST" ]; then
    MANIFEST_STATE=absent
  else
    MANIFEST_STATE=$(jq -r --arg p "$REL_PATH" \
      'if (.files | type) == "object" then (if .files | has($p) then "listed" else "unlisted" end) else "corrupt" end' \
      "$GSD_MANIFEST" 2>/dev/null) || MANIFEST_STATE=corrupt
    case "$MANIFEST_STATE" in listed|unlisted) ;; *) MANIFEST_STATE=corrupt ;; esac
  fi
  [ "$MANIFEST_STATE" = unlisted ] && exit 0
  if [ "$MANIFEST_STATE" != listed ]; then
    case "${REL_PATH##*/}" in dhx-*) exit 0 ;; esac
  fi
fi

# D-08 marker check — single `[ -f ... ]` test gates the hot path; jq parse runs
# only on the marker-exists branch. DHX_DRAFT_BUFFER_DIR override lets Plan 5
# Task 5.3 inject a fixture marker dir for SAFE_FOR_LIVE: yes probe posture.
#
# INVARIANT (cross-process, cross-repo — gate↔buffer marker-key parity; this is the
# READER half; the WRITER is scripts/dhx-draft-buffer.sh):
#   $SESSION_ID here is this hook's stdin `.session_id`. The buffer resolves the SAME
#   id out-of-band (it has no stdin envelope) via $CLAUDE_CODE_SESSION_ID / pid-file
#   .sessionId — see dhx-shared/lib/session-identity.sh. Both build the marker name
#   below from it; they MUST agree or an operator-authorized edit silently fails to
#   suppress this gate. CC stamps ONE session UUID into both the hook envelope and the
#   tool-subprocess env — incl. bridged sessions (local UUID, never bridgeSessionId;
#   verified 2026-06-13). Enforced by tests/probes/probe-draft-buffer-gate-key-parity.sh.
DRAFT_BUFFER_DIR="${DHX_DRAFT_BUFFER_DIR:-$HOME/.cache/dhx}"
MARKER="$DRAFT_BUFFER_DIR/draft-buffer-${SESSION_ID}.json"
MARKER_VALID=0
if [ -n "$SESSION_ID" ] && [ -f "$MARKER" ]; then
  EXPIRES=$(jq -r '.expires_at // empty' "$MARKER" 2>/dev/null)
  if [ -n "$EXPIRES" ]; then
    # Uses GNU date -d; portable across WSL2/Linux (project requirement); not POSIX-portable.
    EXPIRES_EPOCH=$(date -u -d "$EXPIRES" +%s 2>/dev/null || echo 0)
    NOW=$(date -u +%s)
    # 60s clock-skew grace per RESEARCH.md Pitfall 3 — defends against minor host
    # clock drift / NTP slew on the marker-write/read boundary.
    if [ "$((EXPIRES_EPOCH + 60))" -gt "$NOW" ]; then
      # Explicit '!= null' check per D-29 — defends against jq index()-returns-0-truthy subtlety.
      if jq -e --arg p "$REL_PATH" '(.paths // []) | index($p) != null' "$MARKER" >/dev/null 2>&1; then
        MARKER_VALID=1
      fi
    fi
  fi
fi
# Valid marker → silent pass regardless of tier (SPEC AC (b))
[ "$MARKER_VALID" = "1" ] && exit 0

# D-09 backup-meta tier selection — jq-read once. DHX_BACKUP_META override lets
# Plan 5 Task 5.3 inject a fixture backup-meta for SAFE_FOR_LIVE: yes posture.
#
# THREE distinct backup-meta states, kept distinct ON PURPOSE. They used to
# collapse: `jq -r '.files[]' 2>/dev/null` yields EMPTY both when the JSON is
# unreadable AND when it parses cleanly to `[]`, so a `[ -z "$META_FILES" ]`
# test could not tell a corrupt file from the legitimate post-retirement
# steady state — and blocked both under the SAME "load-bearing" message.
# `jq -e '.files | type == "array"'` splits them: exit 0 only when `.files`
# parses to an array; exit 1/>1 on corruption, a missing `.files` key, or a
# non-array value (see the probe's negative control).
#
#   - absent                → legitimate (fresh install, fork mirror not yet
#                             installed) → WARN (advisory; don't obstruct a
#                             not-yet-set-up host).
#   - present, .files NOT a parseable array → WR-02 fail-safe → BLOCK.
#                             Silently downgrading an unreadable backup-meta is
#                             exactly how the 2026-05-15 unmirrored-edit incident
#                             slips through; the mirror state is unverifiable.
#   - present, .files a parseable array → block-all by design (ratified
#                             2026-07-14, see docs/decisions.md). The mirror
#                             selects only the MESSAGE, not block-vs-warn:
#                               · mirror copy exists → "load-bearing" (accurate).
#                               · no mirror copy (whatever files[] says — it is
#                                 installer state, 2026-11-04; incl. the EMPTY-files[] steady
#                                 state) → "no live fork patch registered". With
#                                 no live patches, every direct ~/.claude/gsd-core/
#                                 edit is unmirrored WIP — the CLAUDE.md
#                                 mirror-canonical discipline verbatim. The
#                                 draft-buffer marker is the sanctioned escape
#                                 valve (checked above, before this block).
BACKUP_META="${DHX_BACKUP_META:-$HOME/.claude/gsd-local-patches/backup-meta.json}"
EXIT_CODE=1          # default: backup-meta absent → fresh-install advisory (WARN)
REASON="WARN: edit of $REL_PATH may cause canonical-mirror drift (backup-meta not installed; advisory)."
if [ -n "$MANIFEST_SURFACE" ]; then
  # Manifest surfaces: tier from MANIFEST_STATE (unlisted already exited above).
  case "$MANIFEST_STATE" in
    listed)
      EXIT_CODE=2
      REASON="BLOCKED: edit of $REL_PATH — gsd-shipped file (listed in gsd-file-manifest.json); the next gsd update overwrites it." ;;
    absent)
      EXIT_CODE=1
      REASON="WARN: edit of $REL_PATH — gsd-file-manifest.json not found, so a gsd-shipped file cannot be told from a local one (advisory)." ;;
    *)
      EXIT_CODE=2
      REASON="BLOCKED: edit of $REL_PATH — gsd-file-manifest.json unreadable/corrupt; failing safe (cannot tell gsd-shipped from local)." ;;
  esac
elif [ -f "$BACKUP_META" ]; then
  if ! jq -e '.files | type == "array"' "$BACKUP_META" >/dev/null 2>&1; then
    # present but unreadable / corrupt / missing-key / non-array — WR-02 fail-safe.
    EXIT_CODE=2
    REASON="BLOCKED: edit of $REL_PATH — backup-meta.json unreadable/corrupt; failing safe (mirror state unverifiable)."
  else
    # parseable array → block-all; a mirror copy beside backup-meta.json picks the
    # message (files[] is installer state and is NOT consulted for it — INVARIANT 2).
    EXIT_CODE=2
    if [ -f "$(dirname "$BACKUP_META")/$REL_PATH" ]; then
      REASON="BLOCKED: edit of $REL_PATH bypasses canonical mirror (load-bearing GSD fork-tracked file)."
    else
      REASON="BLOCKED: edit of $REL_PATH bypasses canonical mirror (no live fork patch registered — unmirrored edit under managed ~/.claude/gsd-core/)."
    fi
  fi
fi

# D-10 stderr emit — tier-specific first line (REASON) + shared remediation body.
CANONICAL="$HOME/.claude/gsd-local-patches/$REL_PATH"
# Absolute path to the draft-buffer driver, derived from this script's own
# location (resolving the ~/.claude/hooks symlink back into the repo). The gate
# fires on writes to ~/.claude/gsd-core/ from ANY cwd, so the repo-relative
# form this used to print was unrunnable for the operator who tripped it
# unless they happened to be sitting in the hooks repo (2026-08-06 sweep).
SELF_RESOLVED="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"
DRAFT_BUFFER="$(dirname "$(dirname "$SELF_RESOLVED")")/scripts/dhx-draft-buffer.sh"
{
  echo "$REASON"
  echo "Either annotate the draft buffer first:"
  # The ABSOLUTE path, not $REL_PATH: the writer strips $HOME/.claude/ off it with
  # the same expression that derived REL_PATH, so the prescribed command keys this
  # exact file for every guarded arm — a bare `agents/gsd-x.md` would also work, but
  # 34 agent names exist under gsd-core/agents/ too, and the absolute form cannot
  # be mistaken for either.
  echo "  $DRAFT_BUFFER add $FILE --reason \"<why>\""
  # Remediation forks per surface family (2026-10-06). A cp into gsd-local-patches/
  # is the mirror discipline for gsd-core/ and the gsd-* prefix dirs ONLY: a hook
  # survives an update as a registered fork, and step 8.55's mirror replay skips
  # *.cjs — every scripts/ file gsd ships — so a mirrored copy there is never
  # reapplied. INVARIANT: never print the cp line for a manifest surface.
  case "$MANIFEST_SURFACE" in
    hooks)
      echo "Or, to keep the change, register a fork (NOT a cp into gsd-local-patches/):"
      echo "  a dhx-* parallel file in ~/repos/hooks/dhx/, symlinked into ~/.claude/hooks/,"
      echo "  settings rewired to it, plus a fork-registry entry and a dhx-sym.sh verify verb"
      echo "  see ~/.claude/dhx-shared/references/forks.md (worked example: forks-read-guard.md,"
      echo "  verified by dhx-sym.sh verify-read-guard-fork)"
      ;;
    scripts)
      echo "Or, to keep the change, register a build-artifact-patch fork:"
      echo "  a bare cp into gsd-local-patches/ is NOT reapplied (gsd-update skips *.cjs);"
      echo "  mirror + rebase_proof + fork-registry entry"
      echo "  see ~/.claude/dhx-shared/references/forks.md + fork-registry.md (build-artifact-patch)"
      ;;
    *)
      echo "Or mirror after editing:"
      echo "  cp $FILE $CANONICAL"
      ;;
  esac
} >&2

exit "$EXIT_CODE"
