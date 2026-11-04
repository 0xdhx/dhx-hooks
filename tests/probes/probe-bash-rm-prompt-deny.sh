#!/usr/bin/env bash
# probe-bash-rm-prompt-deny.sh
#
# Regression probe for dhx/dhx-bash-rm-prompt-deny.sh, PermissionRequest:Bash.
#
# Invariant: the hook prints exactly one PermissionRequest deny
#   {"hookSpecificOutput":{"hookEventName":"PermissionRequest",
#    "decision":{"behavior":"deny","message":<rewrite card>}}}
# when (and only when) hook_event_name is PermissionRequest, tool_name is Bash,
# permission_mode is bypassPermissions, permission_suggestions is empty or absent,
# and the command contains an rm/rmdir word (quoted text included); it is silent
# otherwise, and exits 0 on every input (fail-open: silence leaves CC's prompt).
#
# Tooth: assertions are on the emitted decision object, parsed with jq — a
# liveness canary must deny (with the right shape) before any silent arm counts,
# so a dead or mis-shaped hook cannot pass the silent arms.
#
# Scope: this probe covers the hook's gate and output shape only. Whether CC
# honours the deny on a live dangerousRemoval ask is HP-084's live evidence
# (a background-session run recorded there); headless `-p` cannot reach that
# ask (CC denies it before the PermissionRequest stage), so no probe here does.
#
# Backs: docs/decisions.md 2026-10-08 dhx-bash-rm-prompt-deny section; HP-084.
# Run:   bash tests/probes/probe-bash-rm-prompt-deny.sh
#        PROBE_HOOK_OVERRIDE=<mutant.sh> bash tests/probes/probe-bash-rm-prompt-deny.sh
#
# SAFE_FOR_LIVE: yes   (synthetic stdin only; the hook reads no files and never
#                       executes the command it inspects.)
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
HOOK="${PROBE_HOOK_OVERRIDE:-$HERE/../../dhx/dhx-bash-rm-prompt-deny.sh}"
[[ -f "$HOOK" ]] || { echo "PROBE ERROR: hook not found: $HOOK"; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "PROBE ERROR: jq required"; exit 2; }

PASS=0; FAIL=0
ok()   { echo "OK   $*"; PASS=$((PASS+1)); }
bad()  { echo "FAIL $*"; FAIL=$((FAIL+1)); }

# env <event> <tool> <mode> <suggestions-json|ABSENT> <command-json>
envelope() {
  local ev="$1" tool="$2" mode="$3" sug="$4" cmd="$5"
  if [[ "$sug" == ABSENT ]]; then
    jq -cn --arg ev "$ev" --arg t "$tool" --arg m "$mode" --argjson c "$cmd" \
      '{session_id:"probe",hook_event_name:$ev,tool_name:$t,permission_mode:$m,tool_input:{command:$c}}'
  else
    jq -cn --arg ev "$ev" --arg t "$tool" --arg m "$mode" --argjson s "$sug" --argjson c "$cmd" \
      '{session_id:"probe",hook_event_name:$ev,tool_name:$t,permission_mode:$m,permission_suggestions:$s,tool_input:{command:$c}}'
  fi
}

# run <stdin> -> sets OUT, RC
run() { OUT=$(bash "$HOOK" <<<"$1" 2>/dev/null); RC=$?; }
run_env() { OUT=$(env "$1" bash "$HOOK" <<<"$2" 2>/dev/null); RC=$?; }

is_deny() {
  [[ $RC -eq 0 ]] && [[ -n "$OUT" ]] && jq -e '
    (keys == ["hookSpecificOutput"])
    and .hookSpecificOutput.hookEventName == "PermissionRequest"
    and .hookSpecificOutput.decision.behavior == "deny"
    and (.hookSpecificOutput.decision.message | type == "string" and length > 200)' <<<"$OUT" >/dev/null 2>&1
}
is_silent() { [[ $RC -eq 0 ]] && [[ -z "$OUT" ]]; }

expect_deny()   { if is_deny;   then ok "deny    $1"; else bad "deny    $1 (rc=$RC out=${OUT:0:120})"; fi; }
expect_silent() { if is_silent; then ok "silent  $1"; else bad "silent  $1 (rc=$RC out=${OUT:0:120})"; fi; }

j() { jq -cn --arg s "$1" '$s'; }

# --- liveness canary: must deny with the right shape before anything counts ---
run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j 'B=/tmp/d; S=$(cat /dev/null); F="$B/${S##*/}.class"; rm -f "$F"')")"
if ! is_deny; then
  echo "PROBE ERROR: liveness canary did not deny (rc=$RC out=${OUT:0:200}) — harness or hook dead"
  exit 2
fi
ok "deny    canary: derived non-recursive rm (CC refuses it as derived_var)"

# --- the card carries the rewrites the operator ruled in ---
MSG=$(jq -r '.hookSpecificOutput.decision.message' <<<"$OUT")
for needle in '"${VAR:?}"' 'write the full literal path instead' 'print the path in one call' ': > file' 'script file' "operator's approval" 'Do not route the removal'; do
  if [[ "$MSG" == *"$needle"* ]]; then ok "card    names: $needle"; else bad "card    missing: $needle"; fi
done

# --- deny arms: rm/rmdir words CC's check would inspect ---
for c in 'rm -rf "$C"' '/bin/rm -f x' 'rmdir "$d"' 'python3 -c "import sys" "a && rm -f -- \"$X\""' \
         'bash -c "rm -rf $M/$m"' 'x=$(rm -f a)' 'cd /tmp; rm f' "eval 'rm -f \$t'"; do
  run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j "$c")")"; expect_deny "rm word: $c"
done
run "$(envelope PermissionRequest Bash bypassPermissions ABSENT "$(j 'rm -f "$F"')")"
expect_deny "suggestions field absent (treated as empty)"
run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j 'git rm --cached a')")"
expect_deny "git rm matches the word gate (documented residual: card still honest)"

# --- silent arms: not the ask this hook answers ---
for mode in default acceptEdits plan auto dontAsk; do
  run "$(envelope PermissionRequest Bash "$mode" '[]' "$(j 'rm -f "$F"')")"; expect_silent "mode $mode"
done
run "$(envelope PermissionRequest Bash bypassPermissions '[{"type":"addRules","rules":[{"toolName":"Bash"}],"behavior":"allow","destination":"session"}]' "$(j 'rm -f "$F"')")"
expect_silent "CC offered suggestions (not a safety-check ask)"
for c in 'ls -la' 'docker run --rm img' 'echo confirm farm' 'cat rm.txt' 'cp a b_rm' 'npm run rmx' 'grep -e --rm x'; do
  run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j "$c")")"; expect_silent "no rm word: $c"
done
run "$(envelope PermissionRequest Write bypassPermissions '[]' "$(j 'rm -f x')")";   expect_silent "tool Write"
run "$(envelope PreToolUse Bash bypassPermissions '[]' "$(j 'rm -f x')")";           expect_silent "event PreToolUse"
run "$(envelope PermissionRequest Bash bypassPermissions '[]' 'null')";              expect_silent "command null"
run "$(envelope PermissionRequest Bash bypassPermissions '[]' '["rm","-f"]')";       expect_silent "command not a string"
run_env DHX_RM_PROMPT_DENY_OFF=1 "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j 'rm -f "$F"')")"
expect_silent "kill switch DHX_RM_PROMPT_DENY_OFF=1"
run 'not json {';  expect_silent "garbage stdin (fail-open)"
run '';            expect_silent "empty stdin"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
