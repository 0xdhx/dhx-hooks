#!/usr/bin/env bash
# probe-deferred-check-state-allowlist.sh
#
# Regression probe for the STATE.md phase allowlist in dhx/dhx-deferred-check.sh
# (HP-005 parsing + the HP-006 N-1 union). Ported 2026-09-30 from
# probe-execute-stop-review-state-allowlist.sh when dhx-execute-stop-review.sh was
# retired: that probe was the only guard on the N-1 invariant, and deferred-check
# is the surviving consumer of the same allowlist logic.
#
# Why this exists (HP-006): `gsd-sdk query phase.complete X` advances Current
# Phase to X+1 before the Stop hook fires, and moved the completion string onto
# `stopped_at:` + `Current focus:`. The parser must still allowlist the just-
# completed phase X, or the deferred review for phase X is silently skipped.
#
# The payload is the REAL CC 2.1.285 Stop payload shape
# (tests/probes/fixtures/stop-payload-cc-2.1.285.json, captured from a live firing
# 2026-09-30), with only `cwd` substituted. A synthetic payload is how the retired
# stop-review hook's probes stayed green on a hook that read a key CC never sends.
#
# Scenarios (STATE.md says: just completed phase 27, Current Phase now 28). Each
# fixture holds one CONTEXT.md with one unassessed <deferred> bullet:
#   [A] full SDK shape (stopped_at names "Phase 27 complete" AND Current Phase
#       advanced to 28); CONTEXT.md in phase 27 → deferred review BLOCKS.
#   [B] same STATE; CONTEXT.md only in UNRELATED phase 5 → hook is SILENT.
#       Negative control: the allowlist filters rather than always firing.
#   [C] N-1 route ISOLATED — stopped_at does not name the phase, only
#       `Current Phase: 28` carries the advance; CONTEXT.md in phase 27 → BLOCKS.
#       This is the load-bearing invariant.
#
# Backs:
#   - docs/hook-patterns.md — HP-005, HP-006
#   - docs/decisions.md — 2026-09-30 execute-flow hooks retirement row
#
# Run: bash tests/probes/probe-deferred-check-state-allowlist.sh

# SAFE_FOR_LIVE: yes  (per-scenario mktemp fixture; the hook's only write is /tmp/dhx-deferred-review-<md5 of the fixture cwd>, removed per scenario)
set -u

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$REPO_ROOT/dhx/dhx-deferred-check.sh"
PAYLOAD="$REPO_ROOT/tests/probes/fixtures/stop-payload-cc-2.1.285.json"

for f in "$HOOK" "$PAYLOAD"; do
  [ -r "$f" ] || { echo "FAIL required file not readable: $f"; exit 1; }
done
command -v jq >/dev/null 2>&1 || { echo "FAIL jq required but not installed"; exit 1; }
if [ ! -f "${DHX_TOOLS:-$HOME/.claude/dhx-tools}/dhx-classify-deferred.sh" ]; then
  # The hook exits 0 silently without its classifier, which would make [A]/[C]
  # fail for the wrong reason. Name the cause instead.
  echo "FAIL dhx-classify-deferred.sh not provisioned under ${DHX_TOOLS:-$HOME/.claude/dhx-tools}"
  exit 1
fi

PASS=0
FAIL=0

write_sdk_state() {
  local dir="$1" mode="$2" stopped
  if [ "$mode" = "n1only" ]; then
    stopped="session ended"
  else
    stopped="Phase 27 complete (2/2) — ready to discuss Phase 28"
  fi
  cat > "$dir/.planning/STATE.md" <<EOF
---
status: ready_to_plan
milestone: v1
total_phases: 30
completed_phases: 27
last_updated: 2026-09-30T00:00:00.000Z
stopped_at: $stopped
---

# Project State

**Current Phase:** 28 of 30 (next-thing)
**Status:** Ready to plan
**Current focus:** Phase 28 — next-thing
**Last Activity Description:** earlier project work recorded (stale, no phase ref)
EOF
}

# $1=out-var  $2=phase-dir-name  $3=plan-id  $4=state-mode. Out-var, never
# `X=$(build_fixture …)`: inside $( ) the setup gate could not stop the probe.
build_fixture() {
  local _out="$1" phase_dir_name="$2" plan_id="$3" mode="$4" _fx pdir
  _fx=$(mktemp -d /tmp/probe-deferred-allowlist.XXXXXX)
  [[ -n "$_fx" && -d "$_fx" ]] || { echo "FAIL fixture setup: mktemp -d under /tmp failed"; exit 1; }
  pdir="$_fx/.planning/phases/$phase_dir_name"
  mkdir -p "$pdir" || { echo "FAIL fixture setup: could not create $pdir"; exit 1; }
  cat > "$pdir/${plan_id}-CONTEXT.md" <<'EOF'
# Phase Context

<deferred>
- Add retry logic to the fetcher once the API stabilises
</deferred>
EOF
  write_sdk_state "$_fx" "$mode"
  printf -v "$_out" '%s' "$_fx"
}

run_hook() {
  local cwd="$1"
  jq --arg c "$cwd" '.cwd = $c' "$PAYLOAD" | bash "$HOOK"
}

cleanup_fixture() {
  local cwd="$1"
  rm -f "/tmp/dhx-deferred-review-$(echo "$cwd" | md5sum | cut -d' ' -f1)"
  rm -rf "$cwd"
}

assert_blocks() {
  local label="$1" output="$2"
  if grep -q '"decision": *"block"' <<< "$output" \
     && grep -q 'DEFERRED ITEM REVIEW' <<< "$output"; then
    echo "OK   $label (block JSON emitted)"; PASS=$((PASS+1))
  else
    echo "FAIL $label — expected block JSON, got: $(printf '%s' "$output" | head -c 200)"; FAIL=$((FAIL+1))
  fi
}

assert_silent() {
  local label="$1" output="$2"
  if [ -z "$output" ]; then
    echo "OK   $label (no output)"; PASS=$((PASS+1))
  else
    echo "FAIL $label — expected no output, got: $(printf '%s' "$output" | head -c 200)"; FAIL=$((FAIL+1))
  fi
}

# --- [A] just-completed phase 27, full SDK shape → BLOCKS ---
build_fixture CWD_A "27-test-phase" "27" "full"
OUT_A=$(run_hook "$CWD_A")
assert_blocks "[A] SDK STATE (Current Phase=28); CONTEXT.md in just-completed phase 27 → blocks (27 in allowlist: stopped_at + N-1)" "$OUT_A"
cleanup_fixture "$CWD_A"

# --- [B] unrelated phase 5 → SILENT (negative control) ---
build_fixture CWD_B "05-old-phase" "05" "full"
OUT_B=$(run_hook "$CWD_B")
assert_silent "[B] same SDK STATE; CONTEXT.md only in unrelated phase 5 → silent (5 not in {26,27,28})" "$OUT_B"
cleanup_fixture "$CWD_B"

# --- [C] N-1 route isolated (stopped_at silent on phase) → BLOCKS ---
build_fixture CWD_C "27-test-phase" "27" "n1only"
OUT_C=$(run_hook "$CWD_C")
assert_blocks "[C] stopped_at does NOT name phase; only Current Phase=28 → blocks (27 recovered via N-1 union alone — load-bearing invariant)" "$OUT_C"
cleanup_fixture "$CWD_C"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
