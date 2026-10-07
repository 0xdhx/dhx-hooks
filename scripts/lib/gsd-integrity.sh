#!/usr/bin/env bash
# scripts/lib/gsd-integrity.sh — THE gsd_integrity classifier: do the gsd-shipped files under
# ~/.claude/hooks/ and ~/.claude/scripts/ still hold the bytes gsd installed?
#
# Sourced by dhx/dhx-health-check.sh (SessionStart), which summarises the rows into health.json
# `gsd_integrity` for the statusline. Executed directly, it prints the rows — the diagnose
# command the statusline token and docs/troubleshooting.md point at:
#     bash ~/repos/hooks/scripts/lib/gsd-integrity.sh
#
# WHY (2026-10-06): on 2026-07-14 a dotfiles install.sh `ln -sf` replaced live gsd hooks with
# months-old copies and ran silent for ~2 days. The canonical-mirror gate cannot see a shell
# write, and the statusline drift trees re-baseline at every session start, so a fossil that
# survives a restart stops registering. A content check against the installer's own manifest
# is the one reading that stays true across sessions. Scope is the two manifest surfaces the
# gate also guards; gsd-core/ and the prefix dirs carry deliberate local patches (the mirror
# discipline) and have their own drift machinery.
#
# gi_classify [ROOT]   (ROOT defaults to $HOME/.claude; DHX_GSD_INTEGRITY_ROOT overrides)
#   Prints one TAB-separated row per non-ok item, nothing when all is well:
#       MISSING\t<rel>          listed, not on disk
#       SYMLINK\t<rel>\t<target> listed path is a symlink. Flagged, NEVER exempted: link type
#                                proves no fork registration, and `ln -sf` was the 2026-07-14
#                                clobber itself. (No manifest path is a symlink today.)
#       MISMATCH\t<rel>         bytes differ from the manifest sha256
#       STALE_MANIFEST\t<manifest .version>\t<gsd-core/VERSION>
#       UNPARSEABLE\t<manifest path>   alone: unparseable JSON or `.files` not an object
#   Manifest ABSENT → no rows (no gsd install to check; the gate's WARN covers the edit side).
#   Returns 0 when it classified, 2 when it could not run (jq or sha256sum missing).
#
# INVARIANT — compare RAW bytes first. Only on a raw mismatch is one exception tried: a file
# carrying exactly one `(//|#) gsd-hook-version:` line whose bytes WITHOUT that line match the
# manifest is clean — `/dhx:sym gsd-update` step 12.45(b) (skills sym-core.sh
# cmd_stamp_managed_hook_headers) inserts that line into manifest-attested headerless hooks.
# Stripping first would break the 28 files that ship the header upstream (Codex pre-steer
# pass, 2026-10-06: 3 of 3 sampled went false-dirty).
#
# Cost: one jq + one batched `sha256sum -c` over the listed files (57 at gsd-core 1.16.0:
# ~5ms measured 2026-10-06); per-file forks only on the rare mismatch branch.

gi_classify() {
  local root="${1:-${DHX_GSD_INTEGRITY_ROOT:-$HOME/.claude}}"
  local manifest="$root/gsd-file-manifest.json"
  command -v jq >/dev/null 2>&1 && command -v sha256sum >/dev/null 2>&1 || return 2
  [ -f "$manifest" ] || return 0

  local lines
  if ! lines=$(jq -r 'if (.files | type) == "object"
                      then .files | to_entries[] | select(.key | test("^(hooks|scripts)/")) | "\(.value)  \(.key)"
                      else error("files not an object") end' "$manifest" 2>/dev/null); then
    printf 'UNPARSEABLE\t%s\n' "$manifest"
    return 0
  fi

  local hash rel target checkable="" failed=""
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    hash="${line%%  *}"; rel="${line#*  }"
    if [ -L "$root/$rel" ]; then
      target=$(readlink "$root/$rel" 2>/dev/null); printf 'SYMLINK\t%s\t%s\n' "$rel" "${target:--}"
    elif [ ! -f "$root/$rel" ]; then
      printf 'MISSING\t%s\n' "$rel"
    else
      checkable+="$line"$'\n'
    fi
  done <<<"$lines"

  if [ -n "$checkable" ]; then
    failed=$(cd "$root" && printf '%s' "$checkable" | sha256sum -c - 2>/dev/null | sed -n 's/: FAILED.*$//p')
  fi
  local want stamped
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    want=$(jq -r --arg k "$rel" '.files[$k]' "$manifest" 2>/dev/null)
    stamped=$(grep -cE '^(//|#) gsd-hook-version:' "$root/$rel" 2>/dev/null)
    if [ "$stamped" = "1" ] && \
       [ "$(grep -vE '^(//|#) gsd-hook-version:' "$root/$rel" | sha256sum | cut -d' ' -f1)" = "$want" ]; then
      continue    # sym-stamped, otherwise pristine
    fi
    printf 'MISMATCH\t%s\n' "$rel"
  done <<<"$failed"

  local mver lver
  mver=$(jq -r '.version // empty' "$manifest" 2>/dev/null)
  if [ -f "$root/gsd-core/VERSION" ] && [ -n "$mver" ]; then
    lver=$(tr -d '[:space:]' < "$root/gsd-core/VERSION")
    [ "$mver" = "$lver" ] || printf 'STALE_MANIFEST\t%s\t%s\n' "$mver" "$lver"
  fi
  return 0
}

# gi_summary ROWS — the one-token health.json value: ok | UNPARSEABLE | DRIFT:<n> | STALE_MANIFEST.
# File-level drift outranks a version skew (it is the reading that names damage).
gi_summary() {
  local rows="$1" n
  [ -n "$rows" ] || { echo ok; return; }
  case "$rows" in UNPARSEABLE$'\t'*) echo UNPARSEABLE; return ;; esac
  n=$(grep -cE '^(MISSING|SYMLINK|MISMATCH)'$'\t' <<<"$rows")
  if [ "$n" -gt 0 ]; then echo "DRIFT:$n"; else echo STALE_MANIFEST; fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  rows=$(gi_classify "${1:-}"); rc=$?
  [ "$rc" -eq 0 ] || { echo "gsd-integrity: could not run (jq/sha256sum missing)" >&2; exit 2; }
  if [ -z "$rows" ]; then echo "gsd-integrity: ok — every manifest-listed hooks/ + scripts/ file matches"; else printf '%s\n' "$rows"; fi
fi
