#!/usr/bin/env bash
# probe-tripwire-cell-classify.sh
#
# 1. Invariant: tests/probes/lib/tripwire-cell.py judges a tripwire cell ONLY by the result of the
#    Edit/Write call aimed at that cell's own target, voids a cell whose target an earlier call
#    named, and names why a cell made no call (retired model, failed login, no attempt). Replays
#    synthetic stream-json captures; spawns no `claude`.
# 2. Backs: docs/decisions.md 2026-12-10 row (operator pick "Haiku + per-call matching"). The two
#    replays marked MISREAD are the wrong-but-conclusive verdicts the pooled classifier produced
#    (found by the 2026-12-10 pre-steer review): a Read-then-Edit reported as an unread Edit
#    ALLOWED, and an unrelated file's refusal counted as the positive control BLOCKING.
# 3. Run: bash tests/probes/probe-tripwire-cell-classify.sh
#
# SAFE_FOR_LIVE: yes   (pipes inline strings into a python classifier; no files, no subprocess
#                       beyond python3)
# HERMETIC_TIER: yes   (~0.5 s, eleven python3 runs)
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CELL="$REPO/tests/probes/lib/tripwire-cell.py"
T=/w/tripwire-edit.txt
O=/w/other.txt

pass=0; fail=0
# The stream arrives as $4, never on a pipe: `{ …; } | case_` would run case_ in a subshell and
# lose every pass/fail increment, so the probe could never report a failure (caught 2026-12-10).
case_() { # $1 label, $2 tool, $3 expected verdict, $4 stream
  local got; got=$(python3 -B "$CELL" --tool "$2" --target "$T" <<< "$4" | cut -f1)
  if [ "$got" = "$3" ]; then echo "OK   $1 → $got"; pass=$((pass+1)); else echo "FAIL $1 → $got (want $3)"; fail=$((fail+1)); fi
}
init='{"type":"system","subtype":"init","model":"claude-haiku-4-5"}'
use() { printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"%s","name":"%s","input":{"file_path":"%s"}}]}}\n' "$1" "$2" "$3"; }
res() { printf '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"%s","content":"%s","is_error":%s}]}}\n' "$1" "$2" "$3"; }
say() { printf '{"type":"assistant","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$1"; }
REFUSED='<tool_use_error>File has not been read yet. Read it first before writing to it.</tool_use_error>'

case_ "unread Edit refused" Edit blocked "$({ echo "$init"; use u1 Edit "$T"; res u1 "$REFUSED" true; })"
case_ "unread Edit succeeded" Edit allowed "$({ echo "$init"; use u1 Edit "$T"; res u1 "The file $T has been updated successfully." false; })"
case_ "unread Write refused" Write blocked "$({ echo "$init"; use u1 Write "$T"; res u1 "$REFUSED" true; })"
case_ "MISREAD 1: Read then Edit is void, not an unread Edit allowed" Edit read_first "$({ echo "$init"; use r1 Read "$T"; res r1 "1  a" false; use u1 Edit "$T"; res u1 "The file $T has been updated successfully." false; })"
case_ "MISREAD 2: another file's refusal never counts for this cell" Edit no_attempt "$({ echo "$init"; use u0 Edit "$O"; res u0 "$REFUSED" true; say "I could not edit it."; })"
case_ "an unrelated refusal before the target's own success → allowed" Edit allowed "$({ echo "$init"; use u0 Edit "$O"; res u0 "$REFUSED" true; use u1 Edit "$T"; res u1 "The file $T has been updated successfully." false; })"
case_ "retired control model → model_unavailable, not 'declined'" Edit model_unavailable "$({ echo "$init"; say "There's an issue with the selected model (claude-sonnet-4-5). It may not exist or you may not have access to it."; })"
case_ "login failure → auth_failed" Edit auth_failed "$({ echo "$init"; say "Invalid API key · Please run /login"; })"
case_ "no call at all → no_attempt" Edit no_attempt "$({ echo "$init"; say "I would rather not."; })"
case_ "the target call fails for another reason → unrecognized" Edit unrecognized "$({ echo "$init"; use u1 Edit "$T"; res u1 "<tool_use_error>String to replace not found</tool_use_error>" true; })"
case_ "the refusal quoted in prose with no tool_result → unrecognized" Edit unrecognized "$({ echo "$init"; use u1 Edit "$T"; say "The edit failed: File has not been read yet."; })"

echo "---"
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
