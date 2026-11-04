#!/bin/bash
# probe-gate-6-canonical-mirror-discipline.sh — Phase 16 (REQ-DRIFT-ACTION-04).
#
# Backs REQ-DRIFT-ACTION-04. Asserts byte-equality between every canonical-mirror file
# under ~/.claude/gsd-local-patches/ (minus backup-meta.json and dot-files) and its live
# ~/.claude/<rel> copy. Mirrors the Gate 6 "Pass criterion" assertion logic at
# docs/upstream-proposal-discipline.md — this probe IS the executable form of that doc
# snippet. The file set is the MIRROR ITSELF, so a newly mirrored fork joins the check the
# moment it is mirrored. Until 2026-11-04 it was backup-meta.json files[], which is installer
# state, not the fork list (skills DEC-2026-09-06, DEC-2026-11-04-fork-lists-reconciled-at-
# repo-boundary): it had silently skipped 3 of the 6 live mirror files.
#
# Backs: 16-SPEC.md REQ-DRIFT-ACTION-04 + docs/upstream-proposal-discipline.md
#        § Gate 6 Pass criterion.
# Run: bash tests/probes/probe-gate-6-canonical-mirror-discipline.sh
#
# Exit: 0 when every fork-tracked file is byte-equal live ↔ canonical; 2 on any
#       byte-divergence (per SPEC AC "exits 2 on byte-divergence"); 0-with-SKIP
#       when the fork mirror is not installed (backup-meta.json / jq absent).

# SAFE_FOR_LIVE: yes  (read-only diff -q against live ~/.claude/ trees; never writes; walks the canonical mirror to derive the file set so newly mirrored forks propagate)
# LIVE_RUNTIME: yes  (diffs live ~/.claude/<f> against the gsd-local-patches mirror; an install overwrites fork-tracked files. NO repo subject — its red is cleared by a LIVE-STATE action (re-apply the fork), never by a repo edit, so it must never gate a commit)
# LIVE_SUBJECT:
set -uo pipefail

MIRROR="$HOME/.claude/gsd-local-patches"

# SKIP cleanly when the fork mirror isn't installed — the probe is a no-op in
# environments without the gsd-local-patches mirror (fresh CC install, CI).
[ -d "$MIRROR" ] || { echo "SKIP: $MIRROR absent (fork mirror not installed)"; exit 0; }

# Derive the file set from the mirror (globstar, not find: deterministic over the
# symlinked mirror root).
shopt -s globstar nullglob
FILES=()
for f in "$MIRROR"/**/*; do
  [ -f "$f" ] || continue
  rel="${f#"$MIRROR"/}"
  [ "$rel" = "backup-meta.json" ] && continue
  case "/$rel" in */.*) continue ;; esac
  FILES+=("$rel")
done
shopt -u globstar nullglob
[ "${#FILES[@]}" -gt 0 ] || { echo "SKIP: canonical mirror is empty (every fork retired)"; exit 0; }

PASS=0
FAIL=0

echo "=== Gate 6 canonical-mirror byte-equality (${#FILES[@]} mirror files) ==="

# // INVARIANT: live ~/.claude/<f> MUST be byte-equal to its canonical mirror at
# // ~/.claude/gsd-local-patches/<f> for every mirror file. Any divergence is the
# // 2026-05-15 / 2026-05-12 unmirrored-edit failure mode.
for f in "${FILES[@]}"; do
  if diff -q "$HOME/.claude/$f" "$HOME/.claude/gsd-local-patches/$f" >/dev/null 2>&1; then
    echo "OK   $f byte-equal"
    PASS=$((PASS + 1))
  else
    echo "FAIL $f diverges (live != canonical)"
    diff "$HOME/.claude/$f" "$HOME/.claude/gsd-local-patches/$f" 2>&1 | head -20
    FAIL=$((FAIL + 1))
  fi
done

echo "---"
echo "$PASS passed, $FAIL failed"
# Exit 2 on divergence per SPEC AC ("exits 2 on byte-divergence"); 0 on full pass.
exit $((FAIL > 0 ? 2 : 0))
