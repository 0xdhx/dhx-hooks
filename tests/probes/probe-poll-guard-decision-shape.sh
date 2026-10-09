#!/usr/bin/env bash
# probe-poll-guard-decision-shape.sh
#
# Regression probe for dhx/dhx-poll-guard.sh, PreToolUse:Read.
#
# Invariant: every decision the hook prints is ONE JSON document of exactly
#   {"hookSpecificOutput":{"hookEventName":"PreToolUse",
#    "permissionDecision":"deny"|"allow","permissionDecisionReason":"poll-guard: …"}}
# — `deny` in the default mode (and POLL_GUARD_MODE=deny), `allow` in POLL_GUARD_MODE=warn,
# at all three escalation tiers — and every non-decision path (first read, a read past the
# cooldown, a path that is not a task output) prints nothing. Exit 0 throughout.
#
# Why the key set, not just permissionDecision: CC 2.1.295 validates hookSpecificOutput and
# rejects an object without `hookEventName` ("hookSpecificOutput is missing required field
# \"hookEventName\""), records hook_non_blocking_error exit 0, and lets the Read through. The
# deny object lacked it from the hook's first commit (04367314) to 2026-10-09, so the guard
# never denied: 58 dropped denies in the 30 days to 2026-10-09
# (reports/2026-10-09-onfailure-block-measurements/). A check on `.permissionDecision`
# alone passes on that shape — the probe-hook-file-path-byte-exact.sh control did.
#
# Liveness: each silent arm first proves the hook ran (its state / stats file moved), so a
# dead hook cannot pass by printing nothing; each decision arm compares against literals.
#
# Negative controls (recorded 2026-10-09): the pre-fix hook (`git show 4c9d49cb:dhx/dhx-poll-guard.sh`)
# reds the 6 deny decision cells and nothing else (4 passed, 6 failed); a mutant that drops
# hookEventName from the allow object only reds the warn cell and nothing else (9 / 1).
#
# Backs: docs/decisions.md 2026-10-09 dhx-poll-guard deny-shape row.
# Run:   bash tests/probes/probe-poll-guard-decision-shape.sh
#        PROBE_HOOK_OVERRIDE=<copy.sh> bash tests/probes/probe-poll-guard-decision-shape.sh
#
# SAFE_FOR_LIVE: yes   (hook subshells with synthetic stdin; HOME and every POLL_GUARD_DIR
#                       point into one trap-cleaned mktemp dir, the POLL_GUARD_* env is
#                       cleared and re-set per call; no live state, repo or config writes.)
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="${PROBE_HOOK_OVERRIDE:-$REPO/dhx/dhx-poll-guard.sh}"
[[ -f "$HOOK" ]] || { echo "PROBE ERROR: hook not found: $HOOK"; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "PROBE ERROR: jq required"; exit 2; }

TMP="$(mktemp -d)"
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/home" || { echo "FAIL fixture setup: mkdir $TMP/home"; exit 1; }

PASS=0; FAIL=0
ok()  { echo "OK   $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL $*"; FAIL=$((FAIL+1)); }

TOUT="$TMP/x/tasks/t.output"
payload() { jq -cn --arg p "$1" '{session_id:"pg-shape",tool_name:"Read",tool_input:{file_path:$p}}'; }

# run <dir> <now> <path> [VAR=val…] -> sets OUT, RC. Live POLL_GUARD_* settings never leak in.
run() {
  local dir="$1" now="$2" path="$3"; shift 3
  OUT=$(env -u POLL_GUARD_DISABLED -u POLL_GUARD_MODE -u POLL_GUARD_PATTERNS \
            -u POLL_GUARD_COOLDOWN -u POLL_GUARD_NOW -u POLL_GUARD_DIR \
            HOME="$TMP/home" POLL_GUARD_DIR="$dir" POLL_GUARD_NOW="$now" "$@" \
            bash "$HOOK" <<<"$(payload "$path")" 2>/dev/null)
  RC=$?
}

# decision <label> <expected permissionDecision> — the full shape, against literals.
decision() {
  local why=""
  if [[ $RC -ne 0 ]]; then why="rc=$RC"
  elif [[ -z "$OUT" ]]; then why="no output"
  elif ! jq -e -s 'length == 1' <<<"$OUT" >/dev/null 2>&1; then why="not exactly one JSON document"
  elif ! jq -e '(keys == ["hookSpecificOutput"])' <<<"$OUT" >/dev/null 2>&1; then why="top-level keys != [hookSpecificOutput]"
  elif ! jq -e '(.hookSpecificOutput | keys) == ["hookEventName","permissionDecision","permissionDecisionReason"]' <<<"$OUT" >/dev/null 2>&1; then
    why="hookSpecificOutput keys = $(jq -c '.hookSpecificOutput | keys' <<<"$OUT" 2>/dev/null)"
  elif ! jq -e '.hookSpecificOutput.hookEventName == "PreToolUse"' <<<"$OUT" >/dev/null 2>&1; then why="hookEventName != PreToolUse"
  elif ! jq -e --arg d "$2" '.hookSpecificOutput.permissionDecision == $d' <<<"$OUT" >/dev/null 2>&1; then why="permissionDecision != $2"
  elif ! jq -e '.hookSpecificOutput.permissionDecisionReason | type == "string" and startswith("poll-guard: ")' <<<"$OUT" >/dev/null 2>&1; then why="reason not a poll-guard: string"
  fi
  if [[ -z "$why" ]]; then ok "$1"; else bad "$1 — $why (out=${OUT:0:200})"; fi
}

# silent <label> <file that must have changed> <its content before the call>
silent() {
  local after; after=$(cat "$2" 2>/dev/null)
  if [[ $RC -eq 0 && -z "$OUT" && -n "$after" && "$after" != "$3" ]]; then ok "$1"
  else bad "$1 — rc=$RC out=${OUT:0:120} ran=$([[ -n "$after" && "$after" != "$3" ]] && echo yes || echo NO)"; fi
}

# --- deny mode (default): first read silent, then three escalating denies, then past cooldown ---
D="$TMP/deny"
run "$D" 1000000 "$TOUT"
silent "default mode: first read prints nothing (state recorded)" "$D/stats.jsonl" ""
run "$D" 1000005 "$TOUT"; decision "default mode: tier-1 re-read is a PreToolUse deny with hookEventName" deny
run "$D" 1000006 "$TOUT"; decision "default mode: tier-2 re-read is a PreToolUse deny with hookEventName" deny
run "$D" 1000007 "$TOUT"; decision "default mode: tier-3 re-read is a PreToolUse deny with hookEventName" deny
before=$(cat "$D/stats.jsonl" 2>/dev/null)
run "$D" 1000100 "$TOUT"
silent "default mode: a read past the cooldown prints nothing (allow logged)" "$D/stats.jsonl" "$before"

# --- explicit POLL_GUARD_MODE=deny takes the same branch ---
E="$TMP/deny-explicit"
run "$E" 1000000 "$TOUT" POLL_GUARD_MODE=deny
run "$E" 1000005 "$TOUT" POLL_GUARD_MODE=deny
decision "POLL_GUARD_MODE=deny: re-read is a PreToolUse deny with hookEventName" deny
# an unrecognised mode falls to the deny branch, as the hook's `else` does
U="$TMP/deny-other"
run "$U" 1000000 "$TOUT" POLL_GUARD_MODE=bogus
run "$U" 1000005 "$TOUT" POLL_GUARD_MODE=bogus
decision "POLL_GUARD_MODE=<other>: re-read is a PreToolUse deny with hookEventName" deny

# --- warn mode: the allow-with-advisory branch ---
W="$TMP/warn"
run "$W" 1000000 "$TOUT" POLL_GUARD_MODE=warn
run "$W" 1000005 "$TOUT" POLL_GUARD_MODE=warn
decision "POLL_GUARD_MODE=warn: re-read is a PreToolUse allow with hookEventName" allow

# --- a path that is not a task output never reaches a decision ---
N="$TMP/nontask"
run "$N" 1000000 "$TMP/x/notes.txt"; run "$N" 1000005 "$TMP/x/notes.txt"
if [[ $RC -eq 0 && -z "$OUT" && ! -e "$N/stats.jsonl" ]]; then ok "non-task path: re-read prints nothing and records nothing"
else bad "non-task path — rc=$RC out=${OUT:0:120}"; fi
# liveness for that arm: the same dir does decide on a task path, so the silence above was the gate
run "$N" 1000000 "$TOUT"; run "$N" 1000005 "$TOUT"
decision "non-task control: the same state dir denies a task-output re-read" deny

echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
