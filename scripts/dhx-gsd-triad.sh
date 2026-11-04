#!/usr/bin/env bash
# scripts/dhx-gsd-triad.sh — sha256 triad diagnostic for fork-tracked GSD workflow files.
#
# Walks the canonical mirror itself — every file under ~/.claude/gsd-local-patches/ except
# backup-meta.json and dot-files. backup-meta.json `files[]` is installer state, NOT the fork
# list (skills DEC-2026-09-06, DEC-2026-11-04-fork-lists-reconciled-at-repo-boundary); it is read
# here for validity and the baseline header only. For each file, prints sha256 across three layers:
#
#   live      — ~/.claude/<rel>                          (what CC runs; gsd-core/ and agents/ alike)
#   canonical — ~/.claude/gsd-local-patches/<rel>        (the fork's patched truth)
#   pristine  — ~/.claude/gsd-pristine/<rel>             (clean upstream baseline, CC 1.40.0+)
#
# Classification per row:
#   OK (forked)    — live == canonical AND canonical != pristine   (patch in sync)
#   OK (unforked)  — live == canonical == pristine                 (no patch, all 3 byte-equal)
#   DRIFT          — live != canonical                             (the 2026-05-15 failure mode)
#   PARTIAL        — live == canonical, but pristine layer differs in an unexpected way
#                    (e.g., pristine missing on pre-1.40 CC; or canonical lost patch markers)
#
# Exit code: 0 if all rows OK — OR no mirror files (the steady state once every fork is
#            retired); 2 if any row is DRIFT; 1 on setup failure (backup-meta absent/corrupt).
# Backs Problem 3 from reports/2026-05-18-canonical-mirror-drift-from-unmirrored-edit.md.
#
# HP-031 declared here because this script CONSUMES the gsd-drift-first-seen.json cache
# (producer-consumer surface — see docs/hook-patterns.md § HP-031). Operator scripts that
# neither produce nor consume HP-031 surfaces (e.g., scripts/dhx-draft-buffer.sh) do not declare.
# Patterns: HP-031

set -uo pipefail

PRISTINE_PREFIX="$HOME/.claude/gsd-pristine"
BACKUP_META="${DHX_TRIAD_BACKUP_META:-$HOME/.claude/gsd-local-patches/backup-meta.json}"

# Env overrides (Plan 16-05 probe-triad-duration-enrichment.sh fixture injection):
#   DHX_DRIFT_CACHE       — defaults to $HOME/.cache/dhx/gsd-drift-first-seen.json
#   DHX_TRIAD_LIVE_ROOT   — defaults to $HOME/.claude/gsd-core (per D-32; gsd-core 1.3.1 rename)
#   DHX_TRIAD_CANONICAL_ROOT — defaults to $HOME/.claude/gsd-local-patches/gsd-core (per D-32; gsd-core 1.3.1 rename)
#   DHX_TRIAD_BACKUP_META — defaults to $HOME/.claude/gsd-local-patches/backup-meta.json. Read
#                           for validity (corrupt / non-array files[] → ERROR exit 1) and the
#                           baseline header only; since 2026-11-04 it is NOT the file set (the
#                           mirror is). Fixtures override it to stage a meta shape.
#   DHX_TRIAD_MIRROR_ROOT / DHX_TRIAD_CLAUDE_ROOT — the non-gsd-core mirror families (agents/).
#                           Default to the live roots only when the subtree roots are defaults.
DRIFT_CACHE="${DHX_DRIFT_CACHE:-$HOME/.cache/dhx/gsd-drift-first-seen.json}"
# INVARIANT (gsd-core 1.3.1, 2026-06-05): these defaults MUST track the live gsd
# runtime dir name (which @opengsd/gsd-core @1.3.1 migrated get-shit-done/* → gsd-core/*);
# the subtree walk below displays rows as gsd-core/<rel> and keys the drift cache on <rel>.
# probe-gsd-roots-resolve.sh asserts these literals.
LIVE_ROOT="${DHX_TRIAD_LIVE_ROOT:-$HOME/.claude/gsd-core}"
CANONICAL_ROOT="${DHX_TRIAD_CANONICAL_ROOT:-$HOME/.claude/gsd-local-patches/gsd-core}"
# Outside the gsd-core subtree (agents/ and any other mirror family) a row resolves as
# <CLAUDE_ROOT>/<rel> vs <MIRROR_ROOT>/<rel>. Defaults apply only when the subtree roots are
# defaults too; a fixture that overrides only the subtree roots walks only the subtree, so it
# can never read the live mirror. DHX_TRIAD_MIRROR_ROOT / DHX_TRIAD_CLAUDE_ROOT opt a fixture in.
if [ -z "${DHX_TRIAD_LIVE_ROOT:-}" ] && [ -z "${DHX_TRIAD_CANONICAL_ROOT:-}" ]; then
  MIRROR_ROOT="${DHX_TRIAD_MIRROR_ROOT:-$HOME/.claude/gsd-local-patches}"
  CLAUDE_ROOT="${DHX_TRIAD_CLAUDE_ROOT:-$HOME/.claude}"
else
  MIRROR_ROOT="${DHX_TRIAD_MIRROR_ROOT:-}"
  CLAUDE_ROOT="${DHX_TRIAD_CLAUDE_ROOT:-}"
fi

# D-26: Surface corrupt cache out-of-band; triad is operator-invoked so a WARN is actionable.
# The SessionStart emitter (dhx-gsd-drift-surface.sh) stays silent-on-corrupt (HP-015 hot-path discipline).
if [ -f "$DRIFT_CACHE" ] && command -v jq >/dev/null 2>&1 && ! jq -e . "$DRIFT_CACHE" >/dev/null 2>&1; then
  printf 'WARN: drift-cache corrupt, run: rm "%s"; restart claude\n' "$DRIFT_CACHE" >&2
fi

if [ ! -f "$BACKUP_META" ]; then
  echo "ERROR: $BACKUP_META not found — fork mirror not installed." >&2
  exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "ERROR: jq required but not found in PATH." >&2
  exit 1
fi

if ! command -v sha256sum >/dev/null 2>&1; then
  echo "ERROR: sha256sum required but not found in PATH." >&2
  exit 1
fi

# Distinguish a corrupt/missing files[] (genuine setup failure → ERROR exit 1) from a
# VALID but empty files[] (the expected steady state once every fork is retired —
# backup-meta.files[] → []). The old single guard conflated both into ERROR exit 1, so
# post-2026-06-05 retirement it surfaced a false ERROR on the normal no-forks-tracked
# state. jq -e fails (non-zero) on unparseable JSON AND on a non-array/missing .files.
if ! jq -e '.files | type == "array"' "$BACKUP_META" >/dev/null 2>&1; then
  echo "ERROR: $BACKUP_META is unparseable or its files[] is not an array." >&2
  exit 1
fi

# The file set is the MIRROR, not files[]. Each entry is "<display rel>|<live>|<canonical>|
# <pristine>|<drift-cache key>". globstar, not find: deterministic over a symlinked root.
shopt -s globstar nullglob
ROWS=()
canon_real="$(readlink -f "$CANONICAL_ROOT" 2>/dev/null || true)"
for f in "$CANONICAL_ROOT"/**/*; do
  [ -f "$f" ] || continue
  sub="${f#"$CANONICAL_ROOT"/}"
  case "/$sub" in */.*) continue ;; esac
  ROWS+=("gsd-core/$sub|$LIVE_ROOT/$sub|$f|$PRISTINE_PREFIX/gsd-core/$sub|$sub")
done
if [ -n "$MIRROR_ROOT" ] && [ -n "$CLAUDE_ROOT" ] && [ -d "$MIRROR_ROOT" ]; then
  for f in "$MIRROR_ROOT"/**/*; do
    [ -f "$f" ] || continue
    rel="${f#"$MIRROR_ROOT"/}"
    [ "$rel" = "backup-meta.json" ] && continue
    case "/$rel" in */.*) continue ;; esac
    case "$(readlink -f "$f")" in "$canon_real"/*) continue ;; esac   # already walked above
    [ "${rel%%/*}" = "gsd-core" ] && continue
    ROWS+=("$rel|$CLAUDE_ROOT/$rel|$f|$PRISTINE_PREFIX/$rel|$rel")
  done
fi
shopt -u globstar nullglob
if [ "${#ROWS[@]}" -eq 0 ]; then
  # No mirror files — every fork retired, nothing to triage. Not an error.
  echo "GSD fork-tracked sha256 triad: no fork-tracked files — the canonical mirror is empty."
  echo "  All forks retired; nothing to triage."
  exit 0
fi

FROM_VERSION=$(jq -r '.from_version // "?"' "$BACKUP_META" 2>/dev/null)
BACKED_UP_AT=$(jq -r '.backed_up_at // "?"' "$BACKUP_META" 2>/dev/null)

hash_or_marker() {
  local path="$1"
  if [ -f "$path" ]; then
    sha256sum "$path" 2>/dev/null | awk '{print substr($1,1,12)}'
  else
    printf '%-12s' '(missing)'
  fi
}

# days_unresolved <rel> — emit " (first detected: YYYY-MM-DD, N days unresolved)"
# when DRIFT_CACHE has a matching ISO 8601 timestamp for <rel> and N>=1.
# Silent (empty output) when cache absent, jq absent, no matching entry, or N<1.
# <rel> is the cache key — the bare path under gsd-core/ (e.g. workflows/execute-plan.md).
days_unresolved() {
  local rel="$1"
  [ -f "$DRIFT_CACHE" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  local iso
  iso=$(jq -r --arg p "$rel" '.[$p] // empty' "$DRIFT_CACHE" 2>/dev/null)
  [ -n "$iso" ] || return 0
  local then_s now_s diff_d
  # Uses GNU date -d; portable across WSL2/Linux (project requirement); not POSIX-portable.
  then_s=$(date -u -d "$iso" +%s 2>/dev/null) || return 0
  now_s=$(date -u +%s)
  diff_d=$(( (now_s - then_s) / 86400 ))
  [ "$diff_d" -ge 1 ] || return 0
  printf '%s' "(first detected: ${iso%T*}, ${diff_d} days unresolved)"
}

DIVERGED=0
PARTIAL=0
OK_FORKED=0
OK_UNFORKED=0

echo "GSD fork-tracked sha256 triad (12-char prefix)"
echo "  Backup baseline: from_version=$FROM_VERSION, backed_up_at=$BACKED_UP_AT"
echo "  Roots: live=$LIVE_ROOT  canonical=$CANONICAL_ROOT  pristine=$PRISTINE_PREFIX"
echo
printf '  %-40s  %-12s  %-12s  %-12s  %s\n' "file" "live" "canonical" "pristine" "status"
printf '  %-40s  %-12s  %-12s  %-12s  %s\n' "----------------------------------------" "------------" "------------" "------------" "------"

for row in "${ROWS[@]}"; do
  IFS='|' read -r rel live_path canonical_path pristine_path gsd_rel <<<"$row"
  live_hash=$(hash_or_marker "$live_path")
  canonical_hash=$(hash_or_marker "$canonical_path")
  pristine_hash=$(hash_or_marker "$pristine_path")

  if [ "$live_hash" = "$canonical_hash" ]; then
    if [ "$canonical_hash" = "$pristine_hash" ]; then
      status="OK (unforked)"
      OK_UNFORKED=$((OK_UNFORKED + 1))
    elif [ "$pristine_hash" = "$(printf '%-12s' '(missing)')" ]; then
      status="PARTIAL (no pristine)"
      PARTIAL=$((PARTIAL + 1))
    else
      status="OK (forked)"
      OK_FORKED=$((OK_FORKED + 1))
    fi
  else
    status="DRIFT live!=canonical $(days_unresolved "$gsd_rel")"
    # Trim trailing whitespace so graceful-degrade (cache absent → empty suffix)
    # renders byte-identically to pre-enrichment output (SPEC AC for REQ-06).
    status="${status%"${status##*[![:space:]]}"}"
    DIVERGED=$((DIVERGED + 1))
  fi

  printf '  %-40s  %-12s  %-12s  %-12s  %s\n' "$rel" "$live_hash" "$canonical_hash" "$pristine_hash" "$status"
done

echo
TOTAL="${#ROWS[@]}"
echo "Summary: $TOTAL files | $OK_FORKED forked-ok | $OK_UNFORKED unforked-ok | $PARTIAL partial | $DIVERGED diverged"

if [ "$DIVERGED" -gt 0 ]; then
  echo
  echo "Fix-A: cp the live file(s) to canonical to restore byte-equality:"
  for row in "${ROWS[@]}"; do
    IFS='|' read -r rel live_path canonical_path _ _ <<<"$row"
    if [ "$(hash_or_marker "$live_path")" != "$(hash_or_marker "$canonical_path")" ]; then
      echo "  cp $live_path $canonical_path"
    fi
  done
  echo
  echo "Or investigate why the unmirrored edit happened (cf. 2026-05-15 incident)."
  exit 2
fi

exit 0
