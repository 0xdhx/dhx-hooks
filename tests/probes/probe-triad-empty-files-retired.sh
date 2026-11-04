#!/bin/bash
# probe-triad-empty-files-retired.sh — backs the 2026-06-08 triad empty-files[] row.
#
# Asserts scripts/dhx-gsd-triad.sh distinguishes a VALID but empty backup-meta files[]
# (the steady state once every fork is retired → informational, exit 0) from a
# corrupt/missing files[] (genuine setup failure → ERROR, exit 1). Before the fix a
# single guard conflated both into ERROR exit 1, so post-2026-06-05 fork retirement
# (live backup-meta.files[] → []) surfaced a false ERROR on the normal no-forks state.
#
# Uses the DHX_TRIAD_BACKUP_META override (added 2026-06-08) to fixture each meta shape
# under mktemp — never reads the live backup-meta.
#
# INVARIANT: an EMPTY MIRROR → exit 0 + NO "ERROR" + "nothing to triage"; unparseable JSON
# or a missing/non-array .files → exit 1 + "ERROR". Since 2026-11-04 the triad's file set is
# the mirror, not files[] (skills DEC-2026-11-04-fork-lists-reconciled-at-repo-boundary):
# case D pins that a mirrored file is triaged even when files[] is empty (the restored
# installer state), and case E pins that a non-gsd-core mirror path (agents/) resolves
# against <claude root>/<rel>, not under gsd-core/. The triad exit contract is 0=all-OK
# (incl. no-files), 2=DRIFT, 1=setup-failure.
#
# Backs: docs/decisions.md 2026-06-08 "triad empty-files[] classification" row.
# Run: bash tests/probes/probe-triad-empty-files-retired.sh

# SAFE_FOR_LIVE: yes  (mktemp + DHX_TRIAD_BACKUP_META env override; never reads live ~/.claude or the live backup-meta)
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TRIAD="$REPO_ROOT/scripts/dhx-gsd-triad.sh"

TMPDIR=$(mktemp -d)
[[ -n "$TMPDIR" && -d "$TMPDIR" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMPDIR"; exit 1; }
trap 'rm -rf "$TMPDIR"' EXIT

PASS=0
FAIL=0

assert() {
  local name="$1"; shift
  if "$@"; then
    echo "OK   $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL $name"
    FAIL=$((FAIL + 1))
  fi
}

echo "=== triad empty-vs-corrupt files[] classification (tmpdir-isolated) ==="

# Capability guard — the override is a 2026-06-08 deliverable.
if ! grep -q 'DHX_TRIAD_BACKUP_META' "$TRIAD" 2>/dev/null; then
  echo "SKIP: scripts/dhx-gsd-triad.sh has no DHX_TRIAD_BACKUP_META override yet"
  echo "---"
  echo "0 passed, 0 failed (capability-guard SKIP)"
  exit 0
fi

# Fixture roots: the subtree roots are always overridden, so the triad never walks the live
# mirror (MIRROR_ROOT/CLAUDE_ROOT stay unset unless a case opts in).
LIVE="$TMPDIR/claude/gsd-core"; CANON="$TMPDIR/glp/gsd-core"
mkdir -p "$LIVE" "$CANON"
run_triad() { # <meta-json-file> [mirror-root claude-root] -> prints "exit=<code>" then combined output
  local meta="$1" out code
  out=$(DHX_TRIAD_MIRROR_ROOT="${2:-}" DHX_TRIAD_CLAUDE_ROOT="${3:-}" \
        DHX_TRIAD_BACKUP_META="$meta" DHX_TRIAD_LIVE_ROOT="$LIVE" \
        DHX_TRIAD_CANONICAL_ROOT="$CANON" DHX_DRIFT_CACHE="$TMPDIR/no-cache.json" \
        bash "$TRIAD" 2>&1); code=$?
  printf 'exit=%s\n%s' "$code" "$out"
}

# ---- Case A: VALID meta + EMPTY mirror → informational, exit 0, no ERROR ----
EMPTY="$TMPDIR/empty.json"
printf '{"files":[],"from_version":"x","backed_up_at":"y"}\n' > "$EMPTY"
A=$(run_triad "$EMPTY")
assert "[A1] empty files[] exits 0" \
  bash -c '[ "$(printf "%s" "$1" | sed -n "1s/exit=//p")" = "0" ]' _ "$A"
assert "[A2] empty files[] emits NO 'ERROR'" \
  bash -c '! grep -qF "ERROR" < <(printf "%s" "$1")' _ "$A"
assert "[A3] empty files[] emits the retired/nothing-to-triage notice" \
  bash -c 'grep -qiF "nothing to triage" < <(printf "%s" "$1")' _ "$A"

# ---- Case B: unparseable JSON → ERROR, exit 1 ----
CORRUPT="$TMPDIR/corrupt.json"
printf '{ this is not json\n' > "$CORRUPT"
B=$(run_triad "$CORRUPT")
assert "[B1] corrupt meta exits 1" \
  bash -c '[ "$(printf "%s" "$1" | sed -n "1s/exit=//p")" = "1" ]' _ "$B"
assert "[B2] corrupt meta emits ERROR" \
  bash -c 'grep -qF "ERROR" < <(printf "%s" "$1")' _ "$B"

# ---- Case C: missing .files key → ERROR, exit 1 (not an array) ----
NOKEY="$TMPDIR/nokey.json"
printf '{"from_version":"x"}\n' > "$NOKEY"
C=$(run_triad "$NOKEY")
assert "[C1] missing files key exits 1" \
  bash -c '[ "$(printf "%s" "$1" | sed -n "1s/exit=//p")" = "1" ]' _ "$C"
assert "[C2] missing files key emits ERROR" \
  bash -c 'grep -qF "ERROR" < <(printf "%s" "$1")' _ "$C"

# ---- Case D: VALID empty files[] + one mirrored file → the file is triaged ----
# // Negative control vs the files[]-driven triad, which said "nothing to triage" here.
mkdir -p "$CANON/workflows" "$LIVE/workflows"
printf 'patched\n' > "$CANON/workflows/x.md"; cp "$CANON/workflows/x.md" "$LIVE/workflows/x.md"
D=$(run_triad "$EMPTY")
assert "[D1] mirrored file with empty files[] exits 0" \
  bash -c '[ "$(printf "%s" "$1" | sed -n "1s/exit=//p")" = "0" ]' _ "$D"
assert "[D2] mirrored file is triaged (row printed, not 'nothing to triage')" \
  bash -c 'grep -qF "gsd-core/workflows/x.md" < <(printf "%s" "$1") && ! grep -qiF "nothing to triage" < <(printf "%s" "$1")' _ "$D"

# ---- Case E: agents/ mirror path resolves against <claude root>/<rel> ----
mkdir -p "$TMPDIR/glp/agents" "$TMPDIR/claude/agents"
printf 'agent patch\n' > "$TMPDIR/glp/agents/a.md"; cp "$TMPDIR/glp/agents/a.md" "$TMPDIR/claude/agents/a.md"
E=$(run_triad "$EMPTY" "$TMPDIR/glp" "$TMPDIR/claude")
assert "[E1] agents/ row present" bash -c 'grep -qF "agents/a.md" < <(printf "%s" "$1")' _ "$E"
assert "[E2] agents/ live copy found (not '(missing)'), so no DRIFT" \
  bash -c 'row=$(grep -F "agents/a.md" < <(printf "%s" "$1")); [ -n "$row" ] && [ "$(awk "{print \$2}" <<<"$row")" != "(missing)" ] && ! grep -qF DRIFT <<<"$row"' _ "$E"
assert "[E3] gsd-core subtree not double-counted when MIRROR_ROOT contains it" \
  bash -c '[ "$(grep -c "gsd-core/workflows/x.md" < <(printf "%s" "$1"))" = "1" ]' _ "$E"

echo "---"
echo "$PASS passed, $FAIL failed"
exit $((FAIL > 0 ? 1 : 0))
