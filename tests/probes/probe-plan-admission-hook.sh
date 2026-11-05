#!/usr/bin/env bash
# probe-plan-admission-hook.sh — regression probe for dhx/dhx-plan-admission.js
# SAFE_FOR_LIVE: yes
# RUNTIME: ~20s
#
# Invariant exercised: a tagged executor dispatch of a marked plan is refused with exit 2 and a reason
# on stderr; a tag that conflicts or cannot be resolved is refused with a diagnostic; a dispatch with NO
# tag is always allowed, because quick.md, quick-batch and audit-fix.md spawn gsd-executor untagged; a
# tag on a non-executor is allowed; every allow is silent. A routed specialist counts as an executor
# through the plan's own agent_hint.
#
# Backs: docs/decisions.md 2026-11-05 "plan admission" row; skills
#        DEC-2026-11-05-plan-placement-and-hold-admission (F4).
#
# Run: bash tests/probes/probe-plan-admission-hook.sh
#
# Isolation: fixture repos under mktemp. The evaluator is the REAL
# ~/.claude/dhx-shared/lib/plan-admission.cjs, the tag grammar the REAL
# ~/.claude/hooks/lib/dispatch-identity.js and the plan index the REAL gsd-core; [12] and [13] model a
# host missing each module. Nothing live is written.
#
# MUTATION PROOF (run by hand before commit; results in the decisions row):
#   1. drop the `tags.length > 1` conflict arm        -> [6a] [6b] red
#   2. allow when the phase cannot be read            -> [8] reds
#   3. refuse when no tag is present                  -> [1] [12b] red
#   4. drop the `routed` check                        -> [10a] reds
#   5. drop the executor-type filter                  -> [11a] [11b] red
#   6. read a tag to the end of the text, not the next tag -> [9b] reds

HOOK="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/dhx/dhx-plan-admission.js"
IDMOD="$HOME/.claude/hooks/lib/dispatch-identity.js"
LIBF="$HOME/.claude/dhx-shared/lib/plan-admission.cjs"
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); printf 'OK   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1 ($2)"; else bad "$1 (expected $3, got $2)"; fi; }
has()  { case "$2" in *"$3"*) ok "$1";; *) bad "$1 (missing [$3] in: $2)";; esac; }

command -v node >/dev/null 2>&1 || { printf 'SKIP node unavailable\n\n0 passed, 0 failed\n'; exit 0; }
command -v jq   >/dev/null 2>&1 || { printf 'SKIP jq unavailable\n\n0 passed, 0 failed\n'; exit 0; }
if [ ! -f "$IDMOD" ] || [ ! -f "$LIBF" ]; then
  printf 'SKIP dispatch-identity.js or plan-admission.cjs not installed — nothing to judge with\n\n0 passed, 0 failed\n'
  exit 0
fi

TMPROOT=$(mktemp -d)
[[ -n "$TMPROOT" && -d "$TMPROOT" ]] || { printf 'PROBE ERROR: mktemp -d failed\n\n0 passed, 1 failed\n'; exit 1; }
trap 'rm -rf "$TMPROOT"' EXIT
REPO="$TMPROOT/repo"; LANE="$TMPROOT/lane"; PD=.planning/phases/37-fixture-phase
mkdir -p "$REPO/$PD"
git -C "$REPO" init -q -b main
git -C "$REPO" config user.email p@x; git -C "$REPO" config user.name p; git -C "$REPO" config maintenance.auto false
plan() { printf -- '---\nphase: 37-fixture-phase\nplan: %s\ntype: execute\nwave: 1\ndepends_on: []\nautonomous: true\nfiles_modified: []\n%s---\n\n# Plan\n' "$1" "${2:+$2$'\n'}" > "$REPO/$PD/37-$1-PLAN.md"; }
plan 01
plan 02 $'placement:\n  run: inline\n  reason: "the grader is an Agent dispatch"'
plan 03 $'hold:\n  plans: [37-03]\n  instruction: "wait"\n  release_when: "after the lane merges to main"\n  release_by: operator'
plan 04 $'agent_hint: gsd-specialist\nhold:\n  plans: [37-04]\n  instruction: "wait"\n  release_when: "after deploy"\n  release_by: operator'
plan 05 $'placement:\n  run: any\n  reason: "it needs this lane\'s own HEAD"\n  branch: gsd/lane'
git -C "$REPO" add -A; git -C "$REPO" commit -qm base
git -C "$REPO" worktree add -q "$LANE" -b gsd/lane

tag() { printf '[gsd:dispatch phase="%s" plan="%s"]' "$1" "$2"; }
# payload <tool> <subagent_type> <prompt> <cwd> [description]
payload() {
  jq -cn --arg t "$1" --arg s "$2" --arg p "$3" --arg c "$4" --arg d "${5:-Execute plan}" \
    '{session_id:"s",cwd:$c,hook_event_name:"PreToolUse",tool_name:$t,tool_use_id:"t",
      tool_input:{subagent_type:$s,prompt:$p,description:$d}}'
}
OUT=""; ERR=""; RC=0
run() { OUT=$(printf '%s' "$1" | node "$HOOK" 2>"$TMPROOT/err"); RC=$?; ERR=$(cat "$TMPROOT/err"); }
silent() { check "$1 exit" "$RC" 0; check "$1 silent" "$OUT$ERR" ""; }
refused() { check "$1 exit" "$RC" 2; check "$1 stdout empty" "$OUT" ""; has "$1 reason" "$ERR" "$2"; }

run "$(payload Agent gsd-executor 'Execute plan 01 of phase 37, no tag at all' "$REPO")"; silent "[1] no tag"
run "$(payload Agent gsd-executor "x $(tag 37 37-01) y" "$REPO")"; silent "[2] tagged, unmarked"
run "$(payload Agent gsd-executor "x $(tag 37 37-02) y" "$REPO")"; refused "[3] tagged, inline" 'inline: runs inline: the grader is an Agent dispatch'
run "$(payload Agent gsd-executor "x $(tag 37 37-03) y" "$REPO")"; refused "[4] tagged, held" 'held: Release: operator, after the lane merges to main'
run "$(payload Task gsd-executor "x $(tag 37 37-02) y" "$REPO")"; refused "[5] the Task tool name" 'refused the executor dispatch of 37-02'
run "$(payload Agent gsd-executor "$(tag 37 37-01) and $(tag 37 37-02)" "$REPO")"; refused "[6a] two tags in the prompt" 'tags conflict'
run "$(payload Agent gsd-executor "$(tag 37 37-01)" "$REPO" "$(tag 37 37-02)")"; refused "[6b] prompt against description" 'tags conflict'
run "$(payload Agent gsd-executor "$(tag 37 37-01) again $(tag 37 37-01)" "$REPO")"; silent "[6c] the same tag twice is no conflict"
run "$(payload Agent gsd-executor "$(tag 37 37-99)" "$REPO")"; refused "[7] a plan the phase lacks" 'unresolved: 37-99 is not a plan in phase 37'
run "$(payload Agent gsd-executor "$(tag 99 99-01)" "$REPO")"; refused "[8] a phase that does not exist" 'cannot be read'
run "$(payload Agent gsd-executor '[gsd:dispatch phase="37"] then [gsd:dispatch' "$REPO")"; refused "[9a] a tag with no plan" 'names no phase and plan'
run "$(payload Agent gsd-executor "[gsd:dispatch phase=\"37\" $(tag 37 37-01)" "$REPO")"; refused "[9b] a broken tag cannot borrow the next one" 'names no phase and plan'
run "$(payload Agent gsd-specialist "$(tag 37 37-04)" "$REPO")"; refused "[10a] a routed specialist is an executor" 'held: Release: operator, after deploy'
run "$(payload Agent gsd-reviewer "$(tag 37 37-04)" "$REPO")"; silent "[11a] a tag quoted to a non-executor"
run "$(payload Agent gsd-reviewer "$(tag 99 99-01)" "$REPO")"; silent "[11b] an unresolved tag quoted to a non-executor"
run "$(payload Agent gsd-reviewer '[gsd:dispatch broken' "$REPO")"; silent "[11c] a malformed tag quoted to a non-executor"
run "$(payload Agent gsd-executor "$(tag 37 37-05)" "$REPO")"; refused "[14a] the wrong branch" 'needs branch gsd/lane'
run "$(payload Agent gsd-executor "$(tag 37 37-05)" "$LANE")"; silent "[14b] the lane's own branch"
run "$(payload Agent gsd-executor "$(tag 37 37-02)" "$REPO/$PD")"; refused "[15] a cwd below the repo root" 'inline: runs inline'
OUT=$(DHX_PLAN_ADMISSION=0 node "$HOOK" <<<"$(payload Agent gsd-executor "$(tag 37 37-02)" "$REPO")" 2>&1); RC=$?; check "[16] kill switch" "$RC:$OUT" "0:"
OUT=$(printf 'not json' | node "$HOOK" 2>&1); RC=$?; check "[17] unparseable stdin" "$RC:$OUT" "0:"
run "$(jq -cn --arg p "$(tag 37 37-02)" '{tool_name:"Bash",tool_input:{command:$p}}')"; silent "[18] another tool"

P="$(payload Agent gsd-executor "$(tag 37 37-01)" "$REPO")"
ERR=$(DHX_PLAN_ADMISSION_LIB="$TMPROOT/none.cjs" node "$HOOK" <<<"$P" 2>&1 >/dev/null); RC=$?; check "[12a] evaluator absent, tagged" "$RC" 2; has "[12a] reason" "$ERR" 'will not load'
OUT=$(DHX_PLAN_ADMISSION_LIB="$TMPROOT/none.cjs" node "$HOOK" <<<"$(payload Agent gsd-executor 'untagged' "$REPO")" 2>&1); RC=$?; check "[12b] evaluator absent, untagged" "$RC:$OUT" "0:"
ERR=$(DHX_DISPATCH_IDENTITY_HOME="$TMPROOT/nohome" node "$HOOK" <<<"$P" 2>&1 >/dev/null); RC=$?; check "[13] identity module absent, tagged" "$RC" 2; has "[13] reason" "$ERR" 'dispatch-identity.js will not load'

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
