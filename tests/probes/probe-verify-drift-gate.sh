#!/usr/bin/env bash
# probe-verify-drift-gate.sh
#
# Regression probe for dhx/dhx-verify-drift-gate.sh — the Phase 12 VERIFY-DRIFT
# UserPromptSubmit gate. The hook detects a missing {phase}-VERIFICATION.md when
# an operator types `/dhx:test {N}` (full-pipeline shape only) and emits a
# top-level {"decision":"block","reason":...} JSON whose `reason` names the
# three exit lanes (A wave-slice / B /dhx:execute wrapper early-exit / C
# operator-bypass closure). Subcommands (`nyquist`/`run`/`sweep`) bypass the
# gate; a dispensation row in docs/decisions.md overrides it; STATE.md parse
# faults fail-open with an exact stderr warning.
#
# Exit-A detection is PHASE-SCOPED: an unfinished `- [ ]` checkbox in any phase
# PLAN.md, OR a phase PLAN.md with no matching SUMMARY.md (#SUMMARY < #PLAN).
# That second signal is a CARDINALITY count, not `phase-plan-index` per-plan
# pairing — scenarios [18]/[19] lock the accepted divergence between the two
# (see the hook's Step 6 banner and the docs/decisions.md 2026-07-22 row).
# It deliberately ignores STATE.md `progress.*` — those counts are
# milestone-cumulative, not phase-scoped. Scenario 10 is the regression test
# for that distinction (the D-06 design flaw the Task 5.5 live-fire surfaced).
#
# Each scenario builds a synthetic UserPromptSubmit payload, runs the hook
# inside a mktemp HOME sandbox (cd $TMP so .planning/-relative resolution
# targets the sandbox, never the live repo), and asserts the outcome.
#
# Scenarios [20]-[20n] cover the Step 5.2 lane lookup (a report committed on
# the phase's single `gsd/phase-{N}-*` branch passes): each builds a throwaway
# repository under $TMP/lanes with one `git fast-import` and checks exit status,
# stdout and stderr. [20l]-[20n] cover where its non-repository walk stops: at a
# GIT_CEILING_DIRECTORIES entry, as git's own discovery does; [20o] a dangling
# .git symlink still counts as an entry; [20p]/[20q] the physical cwd and a
# symlinked ceiling entry, as git resolves both; [20r] an ancestor .git file
# to a missing dir; [20s] a ceiling spelled link/.., resolved physically;
# [20t] the skip line is written verbatim (printf), whatever echo options.
#
# Backs:
#   - docs/decisions.md — 2026-12-06 lane-lookup row ([20]-[20k])
#   - docs/decisions.md — 2026-12-11 git-ceiling row ([20l]-[20n])
#   - docs/decisions.md — 2026-05-15 Phase 12 VERIFY-DRIFT ship row
#   - docs/hook-patterns.md — HP-008 (UserPromptSubmit .prompt field),
#     HP-009 (block-JSON shape), HP-017 (plugin-manifest rewriter-immunity)
#
# Run: bash tests/probes/probe-verify-drift-gate.sh
#
# SAFE_FOR_LIVE: yes   (mktemp HOME isolation; no live .planning/, decisions.md,
#                       or manifest writes — scenario 6 reads the manifest only)

set -u

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$REPO_ROOT/dhx/dhx-verify-drift-gate.sh"
MANIFEST="$REPO_ROOT/dhx-plugin/plugins/dhx/hooks/hooks.json"

if [ ! -r "$HOOK" ]; then echo "FAIL hook not readable: $HOOK"; exit 1; fi
if ! command -v jq >/dev/null 2>&1; then echo "FAIL jq required but not installed"; exit 1; fi
if [ ! -r "$MANIFEST" ]; then echo "FAIL manifest not readable: $MANIFEST"; exit 1; fi

TMP=$(mktemp -d /tmp/probe-verify-drift-gate.XXXXXX)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
# Every runner below inherits a git ceiling at $TMP's parent, so neither git nor
# the hook's own non-repository walk reads a .git above the fixtures: codex's
# sandbox pulses an empty /tmp/.git (cross-repo gotchas §35), which skipped the
# gate in every scenario whose runner had no ceiling (2026-12-11).
export GIT_CEILING_DIRECTORIES
GIT_CEILING_DIRECTORIES="$(dirname "$TMP")"

PASS=0
FAIL=0

# --- Helpers ---

# Build a full empirical UserPromptSubmit stdin payload (6 fields per the
# 2026-05-15 live spike schema).
build_payload() {
  local prompt="$1"
  jq -n --arg p "$prompt" --arg c "$TMP" \
    '{session_id:"probe", transcript_path:"", cwd:$c,
      permission_mode:"default", hook_event_name:"UserPromptSubmit", prompt:$p}'
}

# Run the hook in the sandbox. cd "$TMP" is load-bearing — the hook resolves
# .planning/ and docs/decisions.md relative to its CWD. The subshell parens
# keep the cd local. stderr is discarded for assertion-clean stdout capture.
run_hook() {
  local payload="$1"
  (cd "$TMP" && HOME="$TMP" bash "$HOOK" <<< "$payload") 2>/dev/null
}

# Strict block predicate — decision == "block" with a non-empty reason.
assert_blocks() {
  local label="$1" output="$2"
  if jq -e '.decision == "block" and (.reason | length > 0)' <<< "$output" >/dev/null 2>&1; then
    echo "OK   $label"
    PASS=$((PASS + 1))
  else
    echo "FAIL $label — expected block, got: $(printf '%s' "$output" | head -c 200)"
    FAIL=$((FAIL + 1))
  fi
}

# Block predicate requiring all three lane substrings in the reason text.
assert_blocks_three_lanes() {
  local label="$1" output="$2"
  if jq -e '.decision == "block"
            and (.reason | contains("Lane A"))
            and (.reason | contains("Lane B"))
            and (.reason | contains("Lane C"))' <<< "$output" >/dev/null 2>&1; then
    echo "OK   $label"
    PASS=$((PASS + 1))
  else
    echo "FAIL $label — expected block w/ Lane A/B/C, got: $(printf '%s' "$output" | head -c 200)"
    FAIL=$((FAIL + 1))
  fi
}

# Block predicate requiring an arbitrary substring in the reason text.
assert_blocks_contains() {
  local label="$1" output="$2" substring="$3"
  if jq -e --arg s "$substring" \
       '.decision == "block" and (.reason | contains($s))' <<< "$output" >/dev/null 2>&1; then
    echo "OK   $label"
    PASS=$((PASS + 1))
  else
    echo "FAIL $label — expected block containing '$substring', got: $(printf '%s' "$output" | head -c 200)"
    FAIL=$((FAIL + 1))
  fi
}

# Silent-allow predicate — empty stdout.
assert_silent() {
  local label="$1" output="$2"
  if [ -z "$output" ]; then
    echo "OK   $label"
    PASS=$((PASS + 1))
  else
    echo "FAIL $label — expected no output, got: $(printf '%s' "$output" | head -c 200)"
    FAIL=$((FAIL + 1))
  fi
}

# Build sandbox fixtures.
#   $1 = phase dir base (e.g. "12-test" or "10.1-test")
#   $2 = verification_present (true|false)
#   $3 = phase_incomplete (true|false) — "incomplete" means the phase dir holds
#        a *-PLAN.md with NO matching *-SUMMARY.md (the phase-scoped Exit-A
#        signal). "complete" means the phase dir holds a *-PLAN.md AND a
#        *-SUMMARY.md. Either way a *-PLAN.md always exists so the phase dir is
#        scaffolded — the hook's Step 5 phase-dir check passes.
#   $4 = dispensation_present (true|false)
#   $5 = state_md_absent (true|false, optional; default false — when true,
#        STATE.md is NOT written, exercising the D-17 fail-open path)
#
# NOTE: the fixed hook (Step 6) ignores STATE.md `progress.*` entirely for
# Exit-A — those counts are milestone-cumulative, not phase-scoped. Exit-A is
# driven purely by phase-dir contents (`- [ ]` checkbox scan + #PLAN-vs-#SUMMARY
# count). The STATE.md written here only feeds Step 3 phase resolution (and the
# D-17 fail-open path when $5=true). Scenario 10 overrides this STATE.md shape
# to assert the milestone-cumulative counts do NOT mis-fire Exit-A.
refresh_fixtures() {
  local phase_dir="$1" verification="$2" phase_incomplete="$3" dispensation="$4"
  local state_absent="${5:-false}"
  local phase="${phase_dir%-test}"

  rm -rf "$TMP/.planning" "$TMP/docs"
  mkdir -p "$TMP/.planning/phases/$phase_dir"

  if [ "$state_absent" != "true" ]; then
    cat > "$TMP/.planning/STATE.md" <<EOF
---
stopped_at: Phase $phase context gathered
progress:
  total_plans: 1
  completed_plans: 1
---
EOF
  fi

  if [ "$verification" = "true" ]; then
    touch "$TMP/.planning/phases/$phase_dir/${phase}-VERIFICATION.md"
  fi

  # A *-PLAN.md always exists (phase dir is scaffolded). When the phase is
  # "complete" a matching *-SUMMARY.md is written alongside it; when
  # "incomplete" the *-SUMMARY.md is omitted → #SUMMARY < #PLAN → Exit-A.
  cat > "$TMP/.planning/phases/$phase_dir/${phase}-01-PLAN.md" <<EOF
# Plan
some task
EOF
  if [ "$phase_incomplete" != "true" ]; then
    cat > "$TMP/.planning/phases/$phase_dir/${phase}-01-SUMMARY.md" <<EOF
# Summary
plan complete
EOF
  fi

  if [ "$dispensation" = "true" ]; then
    mkdir -p "$TMP/docs"
    cat > "$TMP/docs/decisions.md" <<EOF
| 2026-05-15 | files | Phase $phase VERIFICATION.md drift dispensation — operator override | mechanism | refs |
EOF
  fi
}

# --- Scenario [1]: VERIFICATION.md present → silent allow (happy path) ---
refresh_fixtures 12-test true false false
PAYLOAD=$(build_payload "/dhx:test 12")
OUTPUT=$(run_hook "$PAYLOAD")
assert_silent "[1] VERIFICATION.md present → silent allow" "$OUTPUT"

# --- Scenario [2]: VERIFICATION.md absent, phase complete (PLAN+SUMMARY) →
#     block w/ three lanes A/B/C, no-incomplete (collapsed B/C) wording (D-06) ---
# Phase dir holds a *-PLAN.md AND a matching *-SUMMARY.md → #SUMMARY == #PLAN →
# Exit-A does NOT fire → the collapsed B/C three-lane reason (else-branch) emits.
refresh_fixtures 12-test false false false
PAYLOAD=$(build_payload "/dhx:test 12")
OUTPUT=$(run_hook "$PAYLOAD")
assert_blocks_three_lanes "[2] VERIFICATION.md absent, phase complete → block w/ three lanes A/B/C" "$OUTPUT"
if jq -e '(.reason | contains("Phase has incomplete plans")) | not' <<< "$OUTPUT" >/dev/null 2>&1; then
  echo "OK   [2b] complete phase → no-incomplete wording (reason omits 'Phase has incomplete plans')"
  PASS=$((PASS + 1))
else
  echo "FAIL [2b] complete phase emitted Exit-A wording — expected no-incomplete (collapsed B/C) reason"
  FAIL=$((FAIL + 1))
fi

# --- Scenario [3]: subcommand (/dhx:test nyquist|run|sweep) → silent allow (D-05) ---
refresh_fixtures 12-test false false false
PAYLOAD=$(build_payload "/dhx:test nyquist 12")
OUTPUT=$(run_hook "$PAYLOAD")
assert_silent "[3] /dhx:test nyquist subcommand → silent allow (D-05)" "$OUTPUT"
PAYLOAD=$(build_payload "/dhx:test run 12")
OUTPUT=$(run_hook "$PAYLOAD")
assert_silent "[3b] /dhx:test run subcommand → silent allow (D-05)" "$OUTPUT"
PAYLOAD=$(build_payload "/dhx:test sweep")
OUTPUT=$(run_hook "$PAYLOAD")
assert_silent "[3c] /dhx:test sweep subcommand → silent allow (D-05)" "$OUTPUT"

# --- Scenario [4]: dispensation row present → silent allow (D-12) ---
refresh_fixtures 12-test false false true
PAYLOAD=$(build_payload "/dhx:test 12")
OUTPUT=$(run_hook "$PAYLOAD")
assert_silent "[4] dispensation row present → silent allow (D-12)" "$OUTPUT"

# --- Scenario [5]: incomplete phase (PLAN with no matching SUMMARY) →
#     block w/ Exit-A wording (D-06, phase-scoped #PLAN-vs-#SUMMARY count) ---
# Phase dir holds a *-PLAN.md but NO *-SUMMARY.md → #SUMMARY < #PLAN → Exit-A.
refresh_fixtures 12-test false true false
PAYLOAD=$(build_payload "/dhx:test 12")
OUTPUT=$(run_hook "$PAYLOAD")
assert_blocks_contains "[5] incomplete phase (PLAN, no SUMMARY) → block w/ Exit-A wording (D-06)" \
  "$OUTPUT" "Phase has incomplete plans"

echo "# --- Scenario [6]: manifest registration assertion (D-21 presence-based form) ---"
HOOK_REGISTERED=$(jq '[.hooks.UserPromptSubmit[0].hooks[].command
                       | select(contains("dhx-verify-drift-gate"))] | length' "$MANIFEST")
if [[ "$HOOK_REGISTERED" -eq 1 ]]; then
  echo "OK   [6] manifest registration — UserPromptSubmit array contains dhx-verify-drift-gate (presence-based, D-21)"
  PASS=$((PASS + 1))
else
  echo "FAIL [6] manifest missing dhx-verify-drift-gate entry (expected exactly 1, got $HOOK_REGISTERED)"
  FAIL=$((FAIL + 1))
fi

# --- Scenario [7]: .prompt field extraction (Pitfall 1) ---
# Full empirical 6-field schema; if the hook read .user_prompt instead of
# .prompt, jq returns empty, the hook silent-exits, and this scenario fails.
refresh_fixtures 12-test false false false
PAYLOAD=$(jq -n --arg c "$TMP" \
  '{session_id:"probe", transcript_path:"", cwd:$c, permission_mode:"default",
    hook_event_name:"UserPromptSubmit", prompt:"/dhx:test 12"}')
OUTPUT=$(run_hook "$PAYLOAD")
assert_blocks "[7] .prompt field extraction works (Pitfall 1)" "$OUTPUT"

# --- Scenario [8]: dot-phase 10.1 resolution (Pitfall 3 + D-13) ---
refresh_fixtures 10.1-test false false false
PAYLOAD=$(build_payload "/dhx:test 10.1")
OUTPUT=$(run_hook "$PAYLOAD")
assert_blocks_contains "[8] dot-phase 10.1 resolves correctly (Pitfall 3 + D-13)" \
  "$OUTPUT" "phase 10.1"

echo "# --- Scenario [9]: D-17 fail-open path (STATE.md missing + bare /dhx:test) ---"
refresh_fixtures 12-test false false false true   # 5th arg = state_md_absent
PAYLOAD=$(build_payload "/dhx:test")              # bare, no args — forces fallback
# Capture stdout and stderr to separate vars to assert both halves of the contract.
OUT=$( (cd "$TMP" && HOME="$TMP" bash "$HOOK" <<< "$PAYLOAD") 2>/dev/null )
ERR=$( (cd "$TMP" && HOME="$TMP" bash "$HOOK" <<< "$PAYLOAD") 2>&1 >/dev/null )
EXPECTED_STDERR="dhx-verify-drift-gate: STATE.md unreadable; gate skipped"
if [ -z "$OUT" ] && [[ "$ERR" == *"$EXPECTED_STDERR"* ]]; then
  echo "OK   [9] D-17 fail-open: empty stdout + exact stderr warning (D-19 path coverage)"
  PASS=$((PASS + 1))
else
  echo "FAIL [9] D-17 fail-open expected empty stdout + stderr containing '$EXPECTED_STDERR'; got stdout='$(printf '%s' "$OUT" | head -c 100)' stderr='$(printf '%s' "$ERR" | head -c 200)'"
  FAIL=$((FAIL + 1))
fi

# --- Scenario [10]: milestone-cumulative STATE.md must NOT mis-fire Exit-A ---
# Regression test for the D-06 design flaw surfaced by the Task 5.5 live-fire.
# The phase dir is COMPLETE (a *-PLAN.md AND a matching *-SUMMARY.md, no `- [ ]`
# checkbox, VERIFICATION.md absent). The STATE.md carries the REAL
# milestone-cumulative `progress` shape — total_plans/completed_plans span the
# whole milestone (9 of 12 done), NOT this phase. The original hook parsed those
# counts as the Exit-A fallback, so `9 < 12` forced "Phase has incomplete plans"
# for every in-progress milestone. The fixed hook is phase-scoped: it ignores
# `progress.*` entirely and counts #PLAN vs #SUMMARY in the phase dir → #SUMMARY
# == #PLAN → Exit-A does NOT fire → no-incomplete (collapsed B/C) wording.
refresh_fixtures 12-test false false false   # complete phase (PLAN+SUMMARY)
cat > "$TMP/.planning/STATE.md" <<'EOF'
---
current_phase: 12
stopped_at: Phase 12 context gathered
progress:
  total_phases: 9
  completed_phases: 5
  total_plans: 12
  completed_plans: 9
---
EOF
PAYLOAD=$(build_payload "/dhx:test 12")
OUTPUT=$(run_hook "$PAYLOAD")
if jq -e '.decision == "block"
          and (.reason | contains("Lane A"))
          and (.reason | contains("Lane B"))
          and (.reason | contains("Lane C"))
          and ((.reason | contains("Phase has incomplete plans")) | not)' \
     <<< "$OUTPUT" >/dev/null 2>&1; then
  echo "OK   [10] milestone-cumulative STATE.md (9<12) does NOT mis-fire Exit-A — phase-scoped count holds"
  PASS=$((PASS + 1))
else
  echo "FAIL [10] milestone-cumulative STATE.md mis-fired Exit-A — phase-scoped count regressed; got: $(printf '%s' "$OUTPUT" | head -c 200)"
  FAIL=$((FAIL + 1))
fi

# --- Scenario [11]: WR-01 — /dhx:test-prefixed but NOT /dhx:test → silent allow ---
# The prefix filter is word-boundary anchored: `/dhx:test` must be followed by
# whitespace or end-of-string. /dhx:testify and /dhx:test-harness start with the
# literal `/dhx:test` but are different commands — the gate must NOT fire.
refresh_fixtures 12-test false false false
PAYLOAD=$(build_payload "/dhx:testify 12")
OUTPUT=$(run_hook "$PAYLOAD")
assert_silent "[11] /dhx:testify 12 → silent allow (WR-01 prefix-glob anchor)" "$OUTPUT"
PAYLOAD=$(build_payload "/dhx:test-harness 12")
OUTPUT=$(run_hook "$PAYLOAD")
assert_silent "[11b] /dhx:test-harness 12 → silent allow (WR-01 prefix-glob anchor)" "$OUTPUT"

# --- Scenario [12]: WR-02 — run-prefixed but NOT the `run` subcommand → BLOCK ---
# The subcommand filter is word-boundary anchored too. `/dhx:test runner` is NOT
# the `run` subcommand — with no resolvable phase arg and a STATE.md current_phase
# the hook must proceed to the gate and BLOCK, not bypass as a subcommand.
refresh_fixtures 12-test false false false
cat > "$TMP/.planning/STATE.md" <<'EOF'
---
current_phase: 12
---
EOF
PAYLOAD=$(build_payload "/dhx:test runner")
OUTPUT=$(run_hook "$PAYLOAD")
assert_blocks "[12] /dhx:test runner → BLOCK, not run-subcommand bypass (WR-02)" "$OUTPUT"

# --- Scenario [13]: CR-01 — annotated current_phase must resolve to bare phase ---
# `current_phase: 12 (wave 3 in progress)` must parse as phase 12. The earlier
# `awk gsub(/[^0-9.]/,"")` corrupted this to `123` (no 123-* dir → silent skip).
# The fixed bash-native [[ =~ ]] extraction takes the leading N token → block 12.
refresh_fixtures 12-test false false false
cat > "$TMP/.planning/STATE.md" <<'EOF'
---
current_phase: 12 (wave 3 in progress)
stopped_at: Phase 12 context gathered
---
EOF
PAYLOAD=$(build_payload "/dhx:test")   # bare — forces STATE.md resolution
OUTPUT=$(run_hook "$PAYLOAD")
assert_blocks_contains "[13] annotated current_phase '12 (wave 3 in progress)' → block phase 12 (CR-01)" \
  "$OUTPUT" "phase 12"

# --- Scenario [14]: WR-03 — two dirs matching ${PHASE}-* → fail-open ---
# A renamed-but-not-removed stale phase dir leaves two ${PHASE}-* matches. The
# fixed hook collects all matches, detects ambiguity, and fails open with a
# one-line stderr warning (D-17 stance) rather than silently picking one.
refresh_fixtures 12-test false false false
mkdir -p "$TMP/.planning/phases/12-alpha" "$TMP/.planning/phases/12-beta"
PAYLOAD=$(build_payload "/dhx:test 12")
OUT=$( (cd "$TMP" && HOME="$TMP" bash "$HOOK" <<< "$PAYLOAD") 2> "$TMP/err14" )
ERR=$(cat "$TMP/err14")
EXPECTED_AMBIG="dhx-verify-drift-gate: phase 12 matches"
if [ -z "$OUT" ] && [[ "$ERR" == *"$EXPECTED_AMBIG"* ]]; then
  echo "OK   [14] ambiguous phase-dir glob → fail-open: empty stdout + stderr warning (WR-03)"
  PASS=$((PASS + 1))
else
  echo "FAIL [14] ambiguous phase-dir expected empty stdout + stderr containing '$EXPECTED_AMBIG'; got stdout='$(printf '%s' "$OUT" | head -c 100)' stderr='$(printf '%s' "$ERR" | head -c 200)'"
  FAIL=$((FAIL + 1))
fi

# --- Scenario [15]: garbage / non-JSON stdin → graceful exit 0 (silent) ---
# The hook reads stdin via `jq -r '.prompt // empty'`; non-JSON input makes jq
# fail, the `2>/dev/null` swallows the diagnostic, PROMPT is empty → silent exit.
refresh_fixtures 12-test false false false
OUTPUT=$( (cd "$TMP" && HOME="$TMP" bash "$HOOK" <<< 'this is not json at all {{{') 2>/dev/null )
assert_silent "[15] garbage non-JSON stdin → graceful silent exit 0" "$OUTPUT"
OUTPUT=$( (cd "$TMP" && HOME="$TMP" bash "$HOOK" <<< '') 2>/dev/null )
assert_silent "[15b] empty stdin → graceful silent exit 0" "$OUTPUT"

# --- Scenario [16]: Exit-D awaiting-upstream lane — recognized → silent allow ---
# Closure class: {phase}-UAT.md status:complete + upstream-routing marker
# (CONTEXT.md phase_status OR ROADMAP.md `Closed `awaiting-upstream`` line) →
# Exit-D fires silently without operator intervention. Fixture mirrors Phase 11
# shape: 3 *-PLAN.md files + 1 *-SUMMARY.md → #SUMMARY (1) < #PLAN (3) so
# without Exit-D, Exit-A would fire with "Phase has incomplete plans".
#
# [16] = ROADMAP.md marker route (the live Phase 11 shape on this repo).

refresh_fixtures 99-test false true false   # PLAN+no-SUMMARY for plan 99-01
# Add the extra by-design non-executing plans (no matching SUMMARY) — gets
# #SUMMARY (1) < #PLAN (3) shape the bare Exit-A signal trips on.
cat > "$TMP/.planning/phases/99-test/99-02-PLAN.md" <<EOF
# Plan
non-executing per D-08 contingency
EOF
cat > "$TMP/.planning/phases/99-test/99-03-PLAN.md" <<EOF
# Plan
non-executing per D-08 contingency
EOF
cat > "$TMP/.planning/phases/99-test/99-UAT.md" <<EOF
---
phase: 99
type: uat
status: complete
created: 2026-05-17
verifier: /dhx:test 99
scope: plan-1-only-spot-check
---
# Phase 99 UAT
EOF
cat > "$TMP/.planning/ROADMAP.md" <<'EOF'
# Roadmap
- [x] **Phase 99: Foo (FOO-99)** — Closed `awaiting-upstream` 2026-05-17
EOF
PAYLOAD=$(build_payload "/dhx:test 99")
OUTPUT=$(run_hook "$PAYLOAD")
assert_silent "[16] Exit-D via ROADMAP.md marker → silent allow (UAT.md status:complete + Closed awaiting-upstream)" "$OUTPUT"

# [16b] = CONTEXT.md marker route — drop ROADMAP.md, add CONTEXT.md frontmatter
refresh_fixtures 99-test false true false
cat > "$TMP/.planning/phases/99-test/99-02-PLAN.md" <<EOF
# Plan
non-executing
EOF
cat > "$TMP/.planning/phases/99-test/99-03-PLAN.md" <<EOF
# Plan
non-executing
EOF
cat > "$TMP/.planning/phases/99-test/99-UAT.md" <<EOF
---
phase: 99
type: uat
status: complete
---
EOF
cat > "$TMP/.planning/phases/99-test/99-CONTEXT.md" <<EOF
---
phase: 99
phase_status: awaiting-upstream
---
# Phase 99 CONTEXT
EOF
PAYLOAD=$(build_payload "/dhx:test 99")
OUTPUT=$(run_hook "$PAYLOAD")
assert_silent "[16b] Exit-D via CONTEXT.md phase_status marker → silent allow" "$OUTPUT"

# [16c] = real-world Phase 11 shape — phase 11 + line text verbatim from
# .planning/ROADMAP.md:54 (single-quoted HEREDOC keeps the backticks literal).
refresh_fixtures 11-test false true false
cat > "$TMP/.planning/phases/11-test/11-02-PLAN.md" <<EOF
# Plan
non-executing per D-08
EOF
cat > "$TMP/.planning/phases/11-test/11-03-PLAN.md" <<EOF
# Plan
non-executing per D-08
EOF
cat > "$TMP/.planning/phases/11-test/11-UAT.md" <<EOF
---
phase: 11
type: uat
status: complete
created: 2026-05-15
verifier: /dhx:test 11
scope: plan-1-only-spot-check
---
EOF
cat > "$TMP/.planning/ROADMAP.md" <<'EOF'
# Roadmap
- [x] **Phase 11: Sandboxed-CC harness library + SCHEMA-02 main matrix (SCHEMA-02)** — Closed `awaiting-upstream` 2026-05-15. Plan 11-01 tractability spike returned **NO** on CC 2.1.142.
EOF
PAYLOAD=$(build_payload "/dhx:test 11")
OUTPUT=$(run_hook "$PAYLOAD")
assert_silent "[16c] Exit-D real-world Phase 11 shape → silent allow (verbatim ROADMAP.md L54 marker)" "$OUTPUT"

# --- Scenario [17]: Exit-D fall-through paths → Exit-A wave-slice block ---
# Locks the fail-open invariant: missing UAT.md, status:incomplete, OR missing
# routing marker → Exit-D does NOT fire; falls through to Exit-A which sees
# #SUMMARY (1) < #PLAN (3) and emits "Phase has incomplete plans" block-JSON.

# [17] = UAT.md status:incomplete (with valid marker) → fall through to Exit-A
refresh_fixtures 99-test false true false
cat > "$TMP/.planning/phases/99-test/99-02-PLAN.md" <<EOF
# Plan
EOF
cat > "$TMP/.planning/phases/99-test/99-03-PLAN.md" <<EOF
# Plan
EOF
cat > "$TMP/.planning/phases/99-test/99-UAT.md" <<EOF
---
phase: 99
type: uat
status: incomplete
---
EOF
cat > "$TMP/.planning/ROADMAP.md" <<'EOF'
# Roadmap
- [x] **Phase 99: Foo (FOO-99)** — Closed `awaiting-upstream` 2026-05-17
EOF
PAYLOAD=$(build_payload "/dhx:test 99")
OUTPUT=$(run_hook "$PAYLOAD")
assert_blocks_contains "[17] UAT.md status:incomplete → fall through to Exit-A (fail-open)" \
  "$OUTPUT" "Phase has incomplete plans"

# [17b] = UAT.md missing entirely → fall through to Exit-A
refresh_fixtures 99-test false true false
cat > "$TMP/.planning/phases/99-test/99-02-PLAN.md" <<EOF
# Plan
EOF
cat > "$TMP/.planning/phases/99-test/99-03-PLAN.md" <<EOF
# Plan
EOF
cat > "$TMP/.planning/ROADMAP.md" <<'EOF'
# Roadmap
- [x] **Phase 99: Foo (FOO-99)** — Closed `awaiting-upstream` 2026-05-17
EOF
PAYLOAD=$(build_payload "/dhx:test 99")
OUTPUT=$(run_hook "$PAYLOAD")
assert_blocks_contains "[17b] UAT.md missing → fall through to Exit-A (fail-open)" \
  "$OUTPUT" "Phase has incomplete plans"

# [17c] = UAT.md status:complete BUT no routing marker (no ROADMAP line, no
# CONTEXT.md phase_status) → structural marker required, not optional.
refresh_fixtures 99-test false true false
cat > "$TMP/.planning/phases/99-test/99-02-PLAN.md" <<EOF
# Plan
EOF
cat > "$TMP/.planning/phases/99-test/99-03-PLAN.md" <<EOF
# Plan
EOF
cat > "$TMP/.planning/phases/99-test/99-UAT.md" <<EOF
---
phase: 99
type: uat
status: complete
---
EOF
# Intentionally NO ROADMAP.md and NO CONTEXT.md with phase_status — Exit-D
# must NOT fire on UAT alone.
PAYLOAD=$(build_payload "/dhx:test 99")
OUTPUT=$(run_hook "$PAYLOAD")
assert_blocks_contains "[17c] UAT.md complete but no routing marker → fall through to Exit-A (structural marker required)" \
  "$OUTPUT" "Phase has incomplete plans"

# --- Scenarios [18]/[19]: cardinality-vs-pairing divergence (2026-07-22) ------
#
# CHARACTERIZATION TESTS, not bug reproductions. They lock a deliberately
# ACCEPTED trade-off, so they pass against the hook as it stands — there is no
# behavioural fix they precede. Their job is to make the next session that tries
# to "fix" Step 6 into per-plan pairing watch [19] go red.
#
# [18] and [19] build directories with the SAME FILENAME-LEVEL shape — k
# summaries with no matching plan + k plans with no matching summary — and
# opposite correct answers. The hook returns the same verdict for both, because
# no filename-level rule can tell them apart. (Frontmatter CAN: a summary's
# `plan:` key, a plan's `files_modified`. Parsing it is out of scope here — see
# the hook's Step 6 banner.)
#
# ATTRIBUTION DISCIPLINE — read before citing these as real-world classes:
#   [19] is OBSERVED. Real instances: cross-repo XR-24, relater v0.40/12.1,
#     alembic v3.0/48 — all genuinely complete, all cardinality-RIGHT.
#   [18] is HYPOTHETICAL. It has NO confirmed real-world instance. An earlier
#     version of this comment attributed it to alembic v2.0/32 and relater
#     v0.40/12.4; both attributions were WRONG — in each the "stray" summary is
#     a plan's declared output (`32-06-PLAN.md` files_modified names
#     `32-SUMMARY.md`; `12.4-VERIFICATION.md` reconciles PLAN-06 as executed),
#     so the hook is RIGHT on both. Corrected 2026-07-22 after external review.
#   The one OBSERVED cardinality-wrong dir is forgefinder v1.4/25, and it is the
#     OPPOSITE direction from [18] (Exit-A over-fires on a complete phase), so
#     [18] is not its regression test either.
#
# Both scenarios remain worth keeping: [19] is the guard that reddens if Step 6
# is switched to pairing, and [18] pins the accepted behaviour for a shape that
# is constructible even if unobserved. Neither is reachable in the gate's real
# firing domain — every observed divergence sits in a phase that HAS a
# VERIFICATION.md, so the hook exits at Step 5 before Exit-A runs.

# [18] = stray rollup summary masks an unsummarized plan (HYPOTHETICAL shape —
# no confirmed real-world instance; see the attribution note above).
# 2 plans (12-01, 12-02), 2 summaries — but one is the phase-level rollup
# `12-SUMMARY.md`, so plan 12-02 is unexecuted while cardinality reads 2 == 2.
# ACCEPTED-WRONG: the operator gets the short reason when the three-step
# ("run /gsd-execute-phase first") would have been correct.
refresh_fixtures 12-test false false false
cat > "$TMP/.planning/phases/12-test/12-02-PLAN.md" <<EOF
# Plan
some task
EOF
cat > "$TMP/.planning/phases/12-test/12-SUMMARY.md" <<EOF
# Phase 12 rollup
status: COMPLETE
EOF
PAYLOAD=$(build_payload "/dhx:test 12")
OUTPUT=$(run_hook "$PAYLOAD")
if jq -e '.decision == "block" and ((.reason | contains("Phase has incomplete plans")) | not)' \
     <<< "$OUTPUT" >/dev/null 2>&1; then
  echo "OK   [18] rollup summary masks unsummarized plan → Exit-A does NOT fire (hypothetical accepted-WRONG; cardinality 2==2)"
  PASS=$((PASS + 1))
else
  echo "FAIL [18] expected block without Exit-A wording, got: $(printf '%s' "$OUTPUT" | head -c 200)"
  FAIL=$((FAIL + 1))
fi

# [18b] = negative control for [18]. Identical dir MINUS the rollup summary →
# cardinality 1 < 2 → Exit-A fires. Proves the rollup is what flips the verdict
# and that [18] is not passing vacuously.
refresh_fixtures 12-test false false false
cat > "$TMP/.planning/phases/12-test/12-02-PLAN.md" <<EOF
# Plan
some task
EOF
PAYLOAD=$(build_payload "/dhx:test 12")
OUTPUT=$(run_hook "$PAYLOAD")
assert_blocks_contains "[18b] control: same dir minus the rollup → Exit-A fires (cardinality 1<2)" \
  "$OUTPUT" "Phase has incomplete plans"

# [19] = prefix drift, phase genuinely complete (XR-24 / relater-12.1 shape).
# 2 plans (12-01, 12-02) and 2 summaries (01-, 02-) whose stems do not match any
# plan. Cardinality 2 == 2 → no Exit-A, which is CORRECT: both plans executed.
# Per-plan pairing would report both plans incomplete and fire Exit-A wrongly —
# this assertion is the guard that goes red if Step 6 is switched to pairing.
refresh_fixtures 12-test false true false
cat > "$TMP/.planning/phases/12-test/12-02-PLAN.md" <<EOF
# Plan
some task
EOF
cat > "$TMP/.planning/phases/12-test/01-SUMMARY.md" <<EOF
# Summary
plan complete
EOF
cat > "$TMP/.planning/phases/12-test/02-SUMMARY.md" <<EOF
# Summary
plan complete
EOF
PAYLOAD=$(build_payload "/dhx:test 12")
OUTPUT=$(run_hook "$PAYLOAD")
if jq -e '.decision == "block" and ((.reason | contains("Phase has incomplete plans")) | not)' \
     <<< "$OUTPUT" >/dev/null 2>&1; then
  echo "OK   [19] prefix-drifted summaries, phase complete → Exit-A does NOT fire (accepted-RIGHT; pairing would mis-fire)"
  PASS=$((PASS + 1))
else
  echo "FAIL [19] expected block without Exit-A wording, got: $(printf '%s' "$OUTPUT" | head -c 200)"
  FAIL=$((FAIL + 1))
fi

# --- Scenarios [20]-[20n]: lane lookup (Step 5.2, 2026-12-06; [20l]-[20n] 2026-12-11)
#
# In a phase-lane repo the report is committed on `gsd/phase-{N}-{slug}` while
# the primary checkout holds the phase dir without it (observed: skills phase
# 60.5, 2026-12-06). Each case builds a throwaway repository under $TMP/lanes and
# checks exit status, stdout and stderr. Every allow case first proves its
# fixture took (the report is NOT in the checked-out tree, so Step 5 cannot be
# what allowed it); every decoy proves it really carries a report.
LANES="$TMP/lanes"
mkdir -p "$LANES"
# The hook and fixtures run with no inherited git redirection (a commit hook
# exports GIT_DIR / GIT_INDEX_FILE) and no global or system config.
GIT_ENV_UNSET=(-u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY
               -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_COMMON_DIR -u GIT_NAMESPACE)
probe_git() {
  env "${GIT_ENV_UNSET[@]}" HOME="$TMP" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    git -c user.name=probe -c user.email=probe@example.invalid -c commit.gpgsign=false \
        -c core.hooksPath=/dev/null "$@"
}
# make_phase_tree <dir> <phase>: a complete phase (PLAN + SUMMARY), no report.
make_phase_tree() {
  local dir="$1" phase="$2"
  rm -rf "$dir"
  mkdir -p "$dir/.planning/phases/${phase}-test"
  printf '# Plan\nsome task\n' > "$dir/.planning/phases/${phase}-test/${phase}-01-PLAN.md"
  printf '# Summary\nplan complete\n' > "$dir/.planning/phases/${phase}-test/${phase}-01-SUMMARY.md"
  printf -- '---\ncurrent_phase: %s\n---\n' "$phase" > "$dir/.planning/STATE.md"
}
# make_lane_repo <dir> <phase>: the phase tree on disk; add_lane queues lanes;
# build_lanes commits main (the on-disk tree) and every queued lane with one
# `git fast-import` (a checkout/add/commit per lane cost ~5x the run time).
make_lane_repo() {
  make_phase_tree "$1" "$2"
  LANE_SPECS=()
}
# add_lane <repo> <branch> <kind> <path>: queue a branch off main with one commit.
#   kind report  — a regular file at <path>; dir — a directory at <path>;
#   symlink — a dangling symlink at <path>; none — unrelated lane work only.
add_lane() { LANE_SPECS+=("$2|$3|$4"); }
build_lanes() {
  local repo="$1" spec b kind path f
  probe_git -C "$repo" init -q -b main
  {
    printf 'commit refs/heads/main\ncommitter probe <probe@example.invalid> 0 +0000\ndata 4\nbase\n'
    while IFS= read -r f; do
      printf 'M 100644 inline %s\ndata %d\n' "${f#"$repo"/}" "$(wc -c < "$f")"
      cat "$f"; printf '\n'
    done < <(find "$repo/.planning" -type f | sort)
    for spec in "${LANE_SPECS[@]}"; do
      IFS='|' read -r b kind path <<< "$spec"
      printf 'commit refs/heads/%s\ncommitter probe <probe@example.invalid> 0 +0000\ndata 4\nlane\nfrom refs/heads/main\n' "$b"
      case "$kind" in
        report)  printf 'M 100644 inline %s\ndata 15\nstatus: passed\n\n' "$path" ;;
        dir)     printf 'M 100644 inline %s/inner.md\ndata 2\nx\n\n' "$path" ;;
        symlink) printf 'M 120000 inline %s\ndata 7\nnowhere\n' "$path" ;;
        none)    printf 'M 100644 inline .planning/lane-work.md\ndata 10\nlane work\n\n' ;;
      esac
    done
  } | probe_git -C "$repo" fast-import --quiet
}
# carries <repo> <branch> <path>: the plant took — <branch>'s tip holds <path>.
carries() {
  [[ -n "$(probe_git -C "$1" ls-tree "refs/heads/$2" -- "$3" 2>/dev/null)" ]]  # mkdir-gate: prints ls-tree entries, never a directory path
}
# run_hook_in <dir> <prompt> [VAR=value ...] → H_OUT, H_ERR, H_RC. Ceiling at
# $TMP's parent so a non-git fixture never discovers a repository above $TMP.
# RUN_NO_CEILING=1 runs the hook with GIT_CEILING_DIRECTORIES unset ([20n]).
run_hook_in() {
  local dir="$1" prompt="$2"; shift 2
  local payload unset=("${GIT_ENV_UNSET[@]}") ceil=(GIT_CEILING_DIRECTORIES="$(dirname "$TMP")")
  if [[ "${RUN_NO_CEILING:-}" == 1 ]]; then unset+=(-u GIT_CEILING_DIRECTORIES); ceil=(); fi
  payload=$(jq -n --arg p "$prompt" --arg c "$dir" \
    '{session_id:"probe", transcript_path:"", cwd:$c, permission_mode:"default",
      hook_event_name:"UserPromptSubmit", prompt:$p}')
  H_OUT=$(cd "$dir" && env "${unset[@]}" HOME="$TMP" GIT_CONFIG_NOSYSTEM=1 \
            GIT_CONFIG_GLOBAL=/dev/null "${ceil[@]}" "$@" \
            "$BASH" "$HOOK" <<< "$payload" 2> "$TMP/lane.err")
  H_RC=$?
  H_ERR=$(cat "$TMP/lane.err")
}
# check_run <label> <empty|block> <empty|stderr substring>
check_run() {
  local label="$1" want_out="$2" want_err="$3" ok=1 why=""
  if [[ "$H_RC" -ne 0 ]]; then ok=0; why+=" rc=$H_RC"; fi
  if [[ "$want_out" == empty && -n "$H_OUT" ]]; then ok=0; why+=" stdout='$(printf '%s' "$H_OUT" | head -c 80)'"; fi
  if [[ "$want_out" == block ]] && ! jq -e '.decision == "block" and (.reason | length > 0)' \
       <<< "$H_OUT" >/dev/null 2>&1; then ok=0; why+=" no block"; fi
  if [[ "$want_err" == empty && -n "$H_ERR" ]]; then ok=0; why+=" stderr='$(printf '%s' "$H_ERR" | head -c 160)'"; fi
  if [[ "$want_err" != empty && "$H_ERR" != *"$want_err"* ]]; then
    ok=0; why+=" stderr lacks '$want_err' (got '$(printf '%s' "$H_ERR" | head -c 160)')"
  fi
  if [[ "$ok" -eq 1 ]]; then echo "OK   $label"; PASS=$((PASS + 1))
  else echo "FAIL $label —$why"; FAIL=$((FAIL + 1)); fi
}
fixture_fail() { echo "FAIL $1 — fixture did not take: $2"; FAIL=$((FAIL + 1)); }

# Non-git references: the same trees with no repository, for the byte-identical
# reason comparison (the lookup must leave the block text untouched).
make_phase_tree "$LANES/ref-12" 12
make_phase_tree "$LANES/ref-12.1" 12.1
run_hook_in "$LANES/ref-12" "/dhx:test 12";     REF_12="$H_OUT"
run_hook_in "$LANES/ref-12.1" "/dhx:test 12.1"; REF_121="$H_OUT"

# [20] decimal phase, its lane carries the report, decoys 12.10 / 12x1 present
#      (they must not count as a second lane) → silent allow.
R="$LANES/r20"; P=".planning/phases/12.1-test/12.1-VERIFICATION.md"
make_lane_repo "$R" 12.1
add_lane "$R" gsd/phase-12.1-test report "$P"
add_lane "$R" gsd/phase-12.10-x none "$P"
add_lane "$R" gsd/phase-12x1-x none "$P"
build_lanes "$R"
if [[ -e "$R/$P" ]]; then fixture_fail "[20]" "report is in the checked-out tree"
elif ! carries "$R" gsd/phase-12.1-test "$P"; then fixture_fail "[20]" "lane lacks the report"
else run_hook_in "$R" "/dhx:test 12.1"; check_run "[20] decimal lane carries the report (decoys 12.10, 12x1 present) → silent allow" empty empty; fi

# [20b] one lane WITHOUT the report; decoys for phases 120 and 12.1 DO carry a
#       12-VERIFICATION.md at phase 12's path → block, reason byte-identical.
R="$LANES/r20b"; P=".planning/phases/12-test/12-VERIFICATION.md"
make_lane_repo "$R" 12
add_lane "$R" gsd/phase-12-test none "$P"
add_lane "$R" gsd/phase-120-x report "$P"
add_lane "$R" gsd/phase-12.1-x report "$P"
build_lanes "$R"
if ! carries "$R" gsd/phase-120-x "$P" || ! carries "$R" gsd/phase-12.1-x "$P"; then
  fixture_fail "[20b]" "a decoy lane lacks the report"
else
  run_hook_in "$R" "/dhx:test 12"
  check_run "[20b] lane without the report, report-carrying decoys 120 / 12.1 → block" block empty
  if [[ -n "$REF_12" && "$H_OUT" == "$REF_12" ]]; then
    echo "OK   [20b'] block output byte-identical to the same tree outside git"; PASS=$((PASS + 1))
  else
    echo "FAIL [20b'] block output differs from the non-git run"; FAIL=$((FAIL + 1))
  fi
fi

# [20c] decimal phase, lane WITHOUT the report; decoys 12.10 / 12x1 carry one at
#       phase 12.1's path (a literal-dot check) → block, reason byte-identical.
R="$LANES/r20c"; P=".planning/phases/12.1-test/12.1-VERIFICATION.md"
make_lane_repo "$R" 12.1
add_lane "$R" gsd/phase-12.1-test none "$P"
add_lane "$R" gsd/phase-12.10-x report "$P"
add_lane "$R" gsd/phase-12x1-x report "$P"
build_lanes "$R"
if ! carries "$R" gsd/phase-12.10-x "$P" || ! carries "$R" gsd/phase-12x1-x "$P"; then
  fixture_fail "[20c]" "a decoy lane lacks the report"
else
  run_hook_in "$R" "/dhx:test 12.1"
  check_run "[20c] decimal lane without the report, report-carrying decoys 12.10 / 12x1 → block" block empty
  if [[ -n "$REF_121" && "$H_OUT" == "$REF_121" ]]; then
    echo "OK   [20c'] block output byte-identical to the same tree outside git"; PASS=$((PASS + 1))
  else
    echo "FAIL [20c'] block output differs from the non-git run"; FAIL=$((FAIL + 1))
  fi
fi

# [20d] two lanes for the phase (one carries the report) → fail open with a note.
R="$LANES/r20d"; P=".planning/phases/12-test/12-VERIFICATION.md"
make_lane_repo "$R" 12
add_lane "$R" gsd/phase-12-a report "$P"
add_lane "$R" gsd/phase-12-b none "$P"
build_lanes "$R"
run_hook_in "$R" "/dhx:test 12"
check_run "[20d] two lane branches → fail open, stderr names them" empty "phase 12 has 2 lane branches"

# [20e] git not found → fail open with a note. The search path holds only what
#       the hook needs besides git; the control proves git is really absent.
NOGIT="$TMP/nogit-bin"; mkdir -p "$NOGIT"
for _t in jq cat grep timeout; do
  _p=$(command -v "$_t") && ln -sf "$_p" "$NOGIT/$_t"
done
if PATH="$NOGIT" command -v git >/dev/null 2>&1; then
  fixture_fail "[20e]" "git still reachable on the reduced search path"
else
  run_hook_in "$LANES/r20b" "/dhx:test 12" PATH="$NOGIT"
  check_run "[20e] git not found → fail open, stderr names it" empty "git not found"
fi

# [20f] / [20g] a directory, or a dangling symlink, at the report path on the
#       lane is not a report → block.
R="$LANES/r20f"; P=".planning/phases/12-test/12-VERIFICATION.md"
make_lane_repo "$R" 12
add_lane "$R" gsd/phase-12-test dir "$P"
build_lanes "$R"
if ! carries "$R" gsd/phase-12-test "$P"; then fixture_fail "[20f]" "lane lacks the directory"
else run_hook_in "$R" "/dhx:test 12"; check_run "[20f] directory at the report path on the lane → block" block empty; fi
R="$LANES/r20g"
make_lane_repo "$R" 12
add_lane "$R" gsd/phase-12-test symlink "$P"
build_lanes "$R"
if ! carries "$R" gsd/phase-12-test "$P"; then fixture_fail "[20g]" "lane lacks the symlink"
else run_hook_in "$R" "/dhx:test 12"; check_run "[20g] dangling symlink at the report path on the lane → block" block empty; fi

# [20h] a repository git refuses to open (its ownership check, via git's own
#       test switch) → fail open, not "no repository".
run_hook_in "$LANES/r20b" "/dhx:test 12" GIT_TEST_ASSUME_DIFFERENT_OWNER=1
check_run "[20h] untrusted repository (dubious ownership) → fail open, stderr names it" empty "could not open the repository"

# [20i] a broken .git pointer → fail open, not "no repository".
R="$LANES/r20i"
make_phase_tree "$R" 12
printf 'gitdir: %s/nowhere\n' "$LANES" > "$R/.git"
run_hook_in "$R" "/dhx:test 12"
check_run "[20i] broken .git pointer → fail open, stderr names it" empty "could not open the repository"

# [20j] a lane whose tip cannot be read (its root tree object removed) → fail
#       open; again with errexit inherited through SHELLOPTS → still exit 0.
R="$LANES/r20j"
make_lane_repo "$R" 12
add_lane "$R" gsd/phase-12-test none ".planning/phases/12-test/12-VERIFICATION.md"
build_lanes "$R"
_tree=$(probe_git -C "$R" rev-parse "refs/heads/gsd/phase-12-test^{tree}")  # mkdir-gate: prints a tree object id, never a directory path
rm -f "$R/.git/objects/${_tree:0:2}/${_tree:2}"
if probe_git -C "$R" ls-tree "$_tree" >/dev/null 2>&1; then fixture_fail "[20j]" "lane tree still readable"
else
  run_hook_in "$R" "/dhx:test 12"
  check_run "[20j] unreadable lane tip → fail open, stderr names the lane" empty "could not read gsd/phase-12-test"
  run_hook_in "$R" "/dhx:test 12" SHELLOPTS=errexit
  check_run "[20j'] same, with errexit inherited → still exit 0" empty "could not read gsd/phase-12-test"
fi

# [20k] a directory outside git, errexit inherited → the failed discovery read
#       still reaches today's block, exit 0.
run_hook_in "$LANES/ref-12" "/dhx:test 12" SHELLOPTS=errexit
check_run "[20k] non-git directory with errexit inherited → block, exit 0" block empty

# [20l]-[20n] the walk stops at the git ceiling (2026-12-11). An empty .git sits
#       in OUTER, above a non-git phase tree in OUTER/inner — the shape of
#       codex's sandbox pulsing an empty /tmp/.git above every /tmp fixture
#       (cross-repo gotchas §35). git skips an empty .git and climbs on, so its
#       discovery says "not a repository" in all three cases; only the hook's
#       own walk decides.
#   [20l] OUTER is a ceiling → git never reads OUTER/.git → block.
#   [20m] the same through a list: a relative entry (ignored, as git does), a
#         missing dir, and OUTER with a trailing slash → block.
#   [20n] AC2 control: no ceiling → the walk reaches OUTER/.git → fail open,
#         stderr names it. Same plant, so the ceiling is the only variable.
W="$LANES/w-ceil"
mkdir -p "$W/outer"
make_phase_tree "$W/outer/inner" 12
mkdir "$W/outer/.git"
if [[ ! -d "$W/outer/.git" || -n "$(ls -A "$W/outer/.git")" ]]; then
  fixture_fail "[20l]-[20n]" "no empty .git planted at $W/outer"
else
  run_hook_in "$W/outer/inner" "/dhx:test 12" GIT_CEILING_DIRECTORIES="$W/outer"
  check_run "[20l] empty .git above a ceiling, non-git fixture below → block" block empty
  run_hook_in "$W/outer/inner" "/dhx:test 12" GIT_CEILING_DIRECTORIES="rel/dir:$W/nowhere:$W/outer/"
  check_run "[20m] same, ceiling in a list with a relative entry and a trailing slash → block" block empty
  RUN_NO_CEILING=1 run_hook_in "$W/outer/inner" "/dhx:test 12"
  check_run "[20n] same plant, no ceiling set → fail open, stderr names the .git" empty "git found no repository but $W/outer/.git exists"
fi
# [20o] a DANGLING .git symlink above the fixture, no ceiling → fail open like
#       [20n]: `-e` is false on a dangling link, so the walk tests `-L` too
#       (close-review round 1, 2026-12-11). git reports no repository here.
W2="$LANES/w-dangle"
mkdir -p "$W2/outer"
make_phase_tree "$W2/outer/inner" 12
ln -s "$W2/nowhere" "$W2/outer/.git"
if [[ ! -L "$W2/outer/.git" || -e "$W2/outer/.git" ]]; then
  fixture_fail "[20o]" "no dangling .git symlink planted at $W2/outer"
else
  RUN_NO_CEILING=1 run_hook_in "$W2/outer/inner" "/dhx:test 12"
  check_run "[20o] dangling .git symlink above, no ceiling → fail open, stderr names it" empty "git found no repository but $W2/outer/.git exists"
fi
# [20p] / [20q] symlinks: git walks the PHYSICAL cwd and resolves ceiling
#       entries (close-review round 2, 2026-12-11).
#   [20p] cwd entered through an alias of outer/inner ($PWD names the alias),
#         empty .git in the physical parent outer, no ceiling → fail open.
#   [20q] the ceiling names a symlink to outer; cwd outer/inner, empty .git in
#         outer → git does not read it, so → block.
W3="$LANES/w-link"
mkdir -p "$W3/outer"
make_phase_tree "$W3/outer/inner" 12
mkdir "$W3/outer/.git"
ln -s "$W3/outer/inner" "$W3/alias"
ln -s "$W3/outer" "$W3/ceil-link"
if [[ ! -d "$W3/outer/.git" || ! -L "$W3/alias" || ! -L "$W3/ceil-link" ]]; then
  fixture_fail "[20p]-[20q]" "symlink fixture did not take at $W3"
else
  RUN_NO_CEILING=1 run_hook_in "$W3/alias" "/dhx:test 12"
  check_run "[20p] cwd through a symlink alias, .git above the physical dir, no ceiling → fail open" empty "git found no repository but $W3/outer/.git exists"
  run_hook_in "$W3/outer/inner" "/dhx:test 12" GIT_CEILING_DIRECTORIES="$W3/ceil-link"
  check_run "[20q] ceiling names a symlink to the .git's dir → block" block empty
fi
# [20r] an ancestor .git FILE pointing at a missing dir (a moved worktree or
#       submodule), no ceiling: git reports "not a git repository: …" → fail
#       open, stderr names that .git (close-review round 3, 2026-12-11).
#       git 2.56 names the .git file in its own line ("gitfile does not point to
#       a valid repository: <path>"); 2.55 names only the missing target, so there
#       the path can come from the hook's walk alone. The cell asks for the path.
# [20s] a ceiling spelled through a symlink then "..": git resolves it
#       physically (link → outer/sub, so link/.. is outer); the .git in outer
#       is above the ceiling → block.
W5="$LANES/w-gitfile"
mkdir -p "$W5/outer"
make_phase_tree "$W5/outer/inner" 12
printf 'gitdir: %s/nowhere\n' "$W5" > "$W5/outer/.git"
W6="$LANES/w-dotdot"
mkdir -p "$W6/outer/sub" "$W6/outer/.git"
make_phase_tree "$W6/outer/sub/inner" 12
ln -s "$W6/outer/sub" "$W6/link"
if [[ ! -f "$W5/outer/.git" || -e "$W5/nowhere" || ! -L "$W6/link" || ! -d "$W6/outer/.git" ]]; then
  fixture_fail "[20r]-[20s]" "gitfile / ceiling-link fixture did not take"
else
  RUN_NO_CEILING=1 run_hook_in "$W5/outer/inner" "/dhx:test 12"
  check_run "[20r] ancestor .git file to a missing dir, no ceiling → fail open, stderr names it" empty "$W5/outer/.git"
  run_hook_in "$W6/outer/sub/inner" "/dhx:test 12" GIT_CEILING_DIRECTORIES="$W6/link/.."
  check_run "[20s] ceiling link/.. resolves physically to outer, .git in outer → block" block empty
fi
# [20t] the skip line is written verbatim: the PHYSICAL ancestor is named with a
#       backslash escape ("out\cut"), the cwd is entered through an alias with
#       none (a backslash in the payload's own cwd is a different input), and
#       xpg_echo is inherited through BASHOPTS, no ceiling → fail open, stderr
#       names the whole path (close-review round 4, 2026-12-11).
W7="$LANES/w-escape"
D7="$W7/out\\cut"
mkdir -p "$D7"
make_phase_tree "$D7/inner" 12
mkdir "$D7/.git"
ln -s "$D7/inner" "$W7/alias"
if [[ ! -d "$D7/.git" || "$D7" != *'\cut' || ! -L "$W7/alias" ]]; then
  fixture_fail "[20t]" "no backslash-named ancestor at $D7"
else
  RUN_NO_CEILING=1 run_hook_in "$W7/alias" "/dhx:test 12" BASHOPTS=xpg_echo
  check_run "[20t] backslash in an ancestor name, xpg_echo inherited → stderr names the whole path" empty "git found no repository but $D7/.git exists; gate skipped"
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
