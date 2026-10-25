#!/usr/bin/env bash
# probe-dispatch-record.sh — regression probe for dhx/dhx-dispatch-record.js
# SAFE_FOR_LIVE: yes
# RUNTIME: ~3s
#
# Invariant exercised: a `gsd-executor` dispatch carrying GSD's `[gsd:dispatch phase plan]` marker
# appends exactly one well-formed record to <git common dir>/dhx/dispatch-record.jsonl — from a
# worktree lane too — and every other dispatch writes nothing. On every path the hook exits 0 with
# empty stdout: it never blocks and never injects context.
#
# Backs: docs/decisions.md 2026-10-24 "dispatch record" row; skills
#        DEC-2026-10-24-footer-spawn-record-and-execute-gate (F1).
#
# Run: bash tests/probes/probe-dispatch-record.sh
#
# Isolation: fixture repos under mktemp. The marker grammar is the REAL
# ~/.claude/hooks/lib/dispatch-identity.js (GSD-owned, never copied); case [8] points
# DHX_DISPATCH_IDENTITY_HOME at an empty dir to model a host without it. Nothing live is written.
#
# MUTATION PROOF (run by hand before commit; results in the decisions row):
#   1. `--git-common-dir` -> `--git-dir`          -> [6] reds (lane record lands in the lane's gitdir)
#   2. drop the EXECUTOR_TYPES check               -> [1] reds
#   3. drop the `.planning` existence check        -> [5] reds
#   4. drop `|| !id.plan`                          -> [4] reds

HOOK="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/dhx/dhx-dispatch-record.js"
IDMOD="$HOME/.claude/hooks/lib/dispatch-identity.js"
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); printf 'OK   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1 ($2)"; else bad "$1 (expected $3, got $2)"; fi; }

command -v node >/dev/null 2>&1 || { printf 'SKIP node unavailable\n\n0 passed, 0 failed\n'; exit 0; }
command -v jq   >/dev/null 2>&1 || { printf 'SKIP jq unavailable\n\n0 passed, 0 failed\n'; exit 0; }
if [ ! -f "$IDMOD" ]; then
  printf 'SKIP GSD dispatch-identity.js not installed at %s — nothing to parse with\n\n0 passed, 0 failed\n' "$IDMOD"
  exit 0
fi

TMPROOT=$(mktemp -d)
[[ -n "$TMPROOT" && -d "$TMPROOT" ]] || { printf 'PROBE ERROR: mktemp -d failed\n\n0 passed, 1 failed\n'; exit 1; }
trap 'rm -rf "$TMPROOT"' EXIT
REPO="$TMPROOT/repo"; PLAIN="$TMPROOT/plain"; LANE="$TMPROOT/lane"
mkg() { mkdir -p "$1" && git -C "$1" init -q && git -C "$1" -c user.email=p@x -c user.name=p commit -q --allow-empty -m init; }
mkg "$REPO"; mkdir -p "$REPO/.planning"
mkg "$PLAIN"
git -C "$REPO" worktree add -q "$LANE" -b lane 2>/dev/null
mkdir -p "$LANE/.planning"
LOG="$REPO/.git/dhx/dispatch-record.jsonl"

# payload <tool> <subagent_type> <prompt> <cwd> [description]
payload() {
  jq -cn --arg t "$1" --arg s "$2" --arg p "$3" --arg c "$4" --arg d "${5:-Execute plan}" \
    '{session_id:"sess-1",cwd:$c,hook_event_name:"PreToolUse",tool_name:$t,tool_use_id:"toolu_X",
      tool_input:{subagent_type:$s,prompt:$p,description:$d,isolation:"worktree",run_in_background:false}}'
}
OUT=""; RC=0
run() { OUT=$(printf '%s' "$1" | node "$HOOK"); RC=$?; }
quiet() { check "$1 rc" "$RC" 0; check "$1 stdout empty" "${#OUT}" 0; }
lines() { if [ -f "$LOG" ]; then wc -l < "$LOG" | tr -d ' '; else echo 0; fi; }
MARK='Execute plan 32 of phase 14-x.
[gsd:dispatch phase="14" plan="14-32"]
Commit each task atomically.'

# Prove the subject runs at all before reading any absence as a pass.
run "$(payload Agent gsd-executor "$MARK" "$REPO")"
[ -f "$LOG" ] || { printf 'PROBE ERROR: the positive case wrote no record — harness or hook dead\n\n%d passed, %d failed\n' "$PASS" "$((FAIL + 1))"; exit 1; }
rm -f "$LOG"

echo "[1] non-executor subagent writes nothing"
run "$(payload Agent general-purpose "$MARK" "$REPO")"; quiet "[1]"; check "[1] lines" "$(lines)" 0

echo "[2] executor + marker writes one record"
run "$(payload Agent gsd-executor "$MARK" "$REPO")"; quiet "[2]"
check "[2] lines" "$(lines)" 1
REC=$(tail -1 "$LOG" 2>/dev/null)
check "[2] plan"        "$(jq -r .plan <<<"$REC")" "14-32"
check "[2] phase"       "$(jq -r .phase <<<"$REC")" "14"
check "[2] session"     "$(jq -r .session <<<"$REC")" "sess-1"
check "[2] tool_use_id" "$(jq -r .tool_use_id <<<"$REC")" "toolu_X"
check "[2] v"           "$(jq -r .v <<<"$REC")" "1"
AT=$(jq -r .at <<<"$REC")
if [[ "$AT" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z$ ]]; then ok "[2] at is ISO-8601 UTC ($AT)"; else bad "[2] at is not ISO-8601 UTC ($AT)"; fi
check "[2] isolation"   "$(jq -r .isolation <<<"$REC")" "worktree"
check "[2] background"  "$(jq -r .background <<<"$REC")" "false"

echo "[3] prose-only dispatch (no marker) writes nothing"
run "$(payload Agent gsd-executor 'Execute plan 32 of phase 14 now.' "$REPO")"; quiet "[3]"; check "[3] lines" "$(lines)" 1

echo "[4] marker with phase but no plan writes nothing"
run "$(payload Agent gsd-executor '[gsd:dispatch phase="14"] go' "$REPO")"; quiet "[4]"; check "[4] lines" "$(lines)" 1

echo "[5] non-GSD repo writes nothing"
run "$(payload Agent gsd-executor "$MARK" "$PLAIN")"; quiet "[5]"
if [ -e "$PLAIN/.git/dhx/dispatch-record.jsonl" ]; then bad "[5] record written outside a GSD project"; else ok "[5] no record outside a GSD project"; fi

echo "[6] a worktree lane appends to the COMMON dir"
run "$(payload Agent gsd-executor '[gsd:dispatch phase="14" plan="14-33"]' "$LANE")"; quiet "[6]"
check "[6] lines in common log" "$(lines)" 2
check "[6] lane plan" "$(tail -1 "$LOG" | jq -r .plan)" "14-33"

echo "[7] Task tool name and description-only marker both count"
run "$(payload Task gsd-executor 'no marker here' "$REPO" '[gsd:dispatch phase="14" plan="14-34"]')"; quiet "[7]"
check "[7] plan" "$(tail -1 "$LOG" | jq -r .plan)" "14-34"
check "[7] every line parses" "$(jq -c . "$LOG" >/dev/null 2>&1 && echo yes || echo no)" "yes"

echo "[8] dispatch-identity.js absent: nothing written, still silent"
mkdir -p "$TMPROOT/nohome"
OUT=$(printf '%s' "$(payload Agent gsd-executor "$MARK" "$REPO")" | DHX_DISPATCH_IDENTITY_HOME="$TMPROOT/nohome" node "$HOOK" 2>/dev/null); RC=$?
quiet "[8]"; check "[8] lines" "$(lines)" 3

echo "[10] payload shapes the template never sends"
# background dispatch: exactly one line, background true; no isolation key: isolation null, still silent
run "$(payload Agent gsd-executor "$MARK" "$REPO" | jq -c '.tool_input.run_in_background=true')"; quiet "[10a]"
check "[10a] lines" "$(lines)" 4
check "[10a] background" "$(tail -1 "$LOG" | jq -r .background)" "true"
run "$(payload Agent gsd-executor "$MARK" "$REPO" | jq -c 'del(.tool_input.isolation)')"; quiet "[10b]"
check "[10b] isolation null" "$(tail -1 "$LOG" | jq -r .isolation)" "null"
# Task tool with the marker in the PROMPT (case [7] covers description-only)
run "$(payload Task gsd-executor '[gsd:dispatch phase="14" plan="14-35"]' "$REPO" 'plain')"; quiet "[10c]"
check "[10c] Task + prompt marker" "$(tail -1 "$LOG" | jq -r .plan)" "14-35"
# a non-Agent tool carrying an executor-shaped input writes nothing
run "$(payload Bash gsd-executor "$MARK" "$REPO")"; quiet "[10d]"; check "[10d] Bash tool lines" "$(lines)" 6
# plan-only marker: recorded, phase null — never invented from the plan prefix
run "$(payload Agent gsd-executor '[gsd:dispatch plan="14-36"]' "$REPO")"; quiet "[10e]"
check "[10e] phase null" "$(tail -1 "$LOG" | jq -r '.plan + " " + (.phase|tostring)')" "14-36 null"
# cwd in a SUBDIRECTORY of the repo: the .planning check is at the toplevel
mkdir -p "$REPO/sub/deeper"
run "$(payload Agent gsd-executor '[gsd:dispatch phase="14" plan="14-37"]' "$REPO/sub/deeper")"; quiet "[10f]"
check "[10f] subdir cwd" "$(tail -1 "$LOG" | jq -r .plan)" "14-37"
# an append that fails (the record dir is a FILE) is still rc 0 and silent
FAILREPO="$TMPROOT/failrepo"; mkg "$FAILREPO"; mkdir -p "$FAILREPO/.planning"; : > "$FAILREPO/.git/dhx"
run "$(payload Agent gsd-executor "$MARK" "$FAILREPO")"; quiet "[10g]"

echo "[9] malformed stdin and kill switch"
run 'not json'; quiet "[9a]"
OUT=$(printf '%s' "$(payload Agent gsd-executor "$MARK" "$REPO")" | DHX_DISPATCH_RECORD=0 node "$HOOK"); RC=$?
quiet "[9b]"; check "[9b] lines" "$(lines)" 8

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
