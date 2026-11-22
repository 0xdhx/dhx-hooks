#!/bin/bash
# Probe: dhx-health-check.sh's three age-based cache prunes stay at the top level of
# ~/.cache/dhx — they delete the same target files as before and never descend into a
# nested tree (SessionStart latency brief, 2026-11-21).
#
# Bug class: `find "$CACHE_DIR" -name <pattern> -mtime +N -delete` with no -maxdepth walked
# the whole cache. On 2026-11-21 the cache held 1.34 M entries, 99.3% of them below depth 1 in
# other tools' scratch trees, and the three walks were 99.3% of a 126-180 s health-check run
# (instrumented read-only copy, docs/research/2026-11-21-sessionstart-latency-design-note.md
# section 1). Every target file is written at depth 1 by construction, so the depth limit loses
# nothing.
#
# Strategy: run the REAL hook under a fake HOME whose cache holds expired and fresh targets at
# depth 1 plus expired targets inside a nested scratch tree. A `find` first on the hook's PATH
# records GNU find's own traversal (`-D search`, one `fts_level= N` line per entry visited) and
# then does the real work, so the probe sees whether any walk entered depth 2.
#   1. Expired depth-1 targets of all three patterns are deleted.
#   2. Fresh depth-1 targets survive.
#   3. Expired targets inside the nested tree survive.
#   4. The traversal log shows the sweeps ran (positive control) and visited nothing below depth 1.
#   5. Static: each of the three prune lines carries -maxdepth 1.
#
# Run: bash tests/probes/probe-health-check-prune-depth.sh
# SAFE_FOR_LIVE: yes   (mktemp HOME only; never touches $HOME or the live cache)
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="${DHX_PROBE_HOOK:-$REPO/dhx/dhx-health-check.sh}"

PASS=0; FAIL=0
check() {
  local name="$1" got="$2"  # got: 1 = pass, 0 = fail
  if [[ "$got" == "1" ]]; then echo "OK   $name"; PASS=$((PASS+1));
  else echo "FAIL $name"; FAIL=$((FAIL+1)); fi
}

T=$(mktemp -d)
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d failed (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "${T:?}"' EXIT
H="$T/home"; C="$H/.cache/dhx"; LOG="$T/find.log"
mkdir -p "$H/.claude" "$C/scratch/run/x" "$T/bin"
: > "$LOG"

old30() { : > "$1"; touch -d '40 days ago' "$1"; }
old1()  { : > "$1"; touch -d '3 days ago' "$1"; }
old30 "$C/drift-snapshot-old.json"
old1  "$C/partial-read-seen-old-p1.jsonl"
old30 "$C/health-lane-old.json"
: > "$C/drift-snapshot-new.json"
: > "$C/partial-read-seen-new-p2.jsonl"
: > "$C/health-lane-new.json"
old30 "$C/scratch/run/x/drift-snapshot-deep.json"
old1  "$C/scratch/run/x/partial-read-seen-deep.jsonl"
old30 "$C/scratch/run/x/health-lane-deep.json"

# The traversal recorder: GNU find's -D search writes one line per entry it considers, to
# stderr; the hook discards find's stderr, so the recorder sends it to the log itself.
cat > "$T/bin/find" <<EOF
#!/bin/bash
exec /usr/bin/find -D search "\$@" 2>>"$LOG"
EOF
chmod +x "$T/bin/find"

printf '{"session_id":"probe-prune-depth"}' \
  | HOME="$H" CLAUDE_CONFIG_DIR="$H/.claude" PATH="$T/bin:$PATH" bash "$HOOK" >/dev/null 2>&1
RC=$?
check "hook exits 0 under the fixture HOME (rc=$RC)" "$([[ $RC == 0 ]] && echo 1 || echo 0)"

# --- 1. Expired depth-1 targets are deleted ---
GONE=1
for f in drift-snapshot-old.json partial-read-seen-old-p1.jsonl health-lane-old.json; do
  [[ -e "$C/$f" ]] && { GONE=0; echo "     still present: $f"; }
done
check "expired depth-1 targets of all three patterns are deleted" "$GONE"

# --- 2. Fresh depth-1 targets survive ---
KEPT=1
for f in drift-snapshot-new.json partial-read-seen-new-p2.jsonl health-lane-new.json; do
  [[ -e "$C/$f" ]] || { KEPT=0; echo "     deleted: $f"; }
done
check "fresh depth-1 targets survive" "$KEPT"

# --- 3. Expired targets inside the nested tree survive ---
DEEP=1
for f in drift-snapshot-deep.json partial-read-seen-deep.jsonl health-lane-deep.json; do
  [[ -e "$C/scratch/run/x/$f" ]] || { DEEP=0; echo "     deleted nested: $f"; }
done
check "expired targets inside a nested scratch tree survive" "$DEEP"

# --- 4. The walks ran, and none went below depth 1 ---
# INVARIANT: the three prune walks visit $CACHE_DIR's own entries only (fts_level <= 1).
SAW=$(grep -c "fts_path=‘$C’" "$LOG" 2>/dev/null); SAW=${SAW:-0}
check "positive control: the recorder saw the cache walked ($SAW root visits; want 3)" "$([[ $SAW -ge 3 ]] && echo 1 || echo 0)"
DEEPER=$(grep "fts_path=‘$C/" "$LOG" 2>/dev/null | grep -cE 'fts_level= *([2-9]|[1-9][0-9])'); DEEPER=${DEEPER:-0}
check "no walk visited an entry below depth 1 ($DEEPER deeper visits)" "$([[ $DEEPER == 0 ]] && echo 1 || echo 0)"

# --- 5. Static: each prune line carries -maxdepth 1 ---
N=$(grep -cE '^find "\$CACHE_DIR" -maxdepth 1 -name '\''(drift-snapshot-\*\.json|partial-read-seen-\*\.jsonl|health-lane-\*\.json)'\'' -mtime \+[0-9]+ -delete' "$HOOK")
check "all three prune lines carry -maxdepth 1 ($N of 3)" "$([[ $N == 3 ]] && echo 1 || echo 0)"

echo
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
