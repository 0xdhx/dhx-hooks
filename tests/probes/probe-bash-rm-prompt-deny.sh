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
# and EITHER the command contains an rm/rmdir word (quoted text included; the rm
# card, any thread) OR agent_id is a non-empty string (a subagent's ask, which
# has no auto-deny window in the background; the parse card). It is silent
# otherwise — a main-thread ask with no rm word keeps CC's 120 s prompt — and
# exits 0 on every input (fail-open: silence leaves CC's prompt).
#
# Tooth: assertions are on the emitted decision object, parsed with jq — a
# liveness canary must deny (with the right shape) before any silent arm counts,
# so a dead or mis-shaped hook cannot pass the silent arms.
#
# Scope: this probe covers the hook's gate, output shape and ask log only.
# Whether CC honours the deny on a live dangerousRemoval ask is HP-084's live
# evidence; since 2.1.318 a headless `-p` ask reaches the hook too (HP-084
# Headless bullet; reports/2026-12-12-compiled-build-prompt-feasibility/ on the
# compiled 2.1.346), but no probe here launches CC.
#
# The ask log (2026-12-12, decisions row of that date): every bypass-mode Bash
# ask with a string command appends one row — no command text, the sha256 of
# the exact command bytes, the card chosen (none when the hook stays silent),
# the build from AI_AGENT. The log section asserts the row, that the answer
# bytes and exit status are identical with logging on, off and unwritable, the
# .drops line on a failed append, rotation and the file mode.
#
# Backs: docs/decisions.md 2026-10-08 dhx-bash-rm-prompt-deny section, the
#        2026-12-12 ask-log row; HP-084.
# Run:   bash tests/probes/probe-bash-rm-prompt-deny.sh
#        PROBE_HOOK_OVERRIDE=<mutant.sh> bash tests/probes/probe-bash-rm-prompt-deny.sh
#
# SAFE_FOR_LIVE: yes   (synthetic stdin only; the hook never executes the
#                       command it inspects, and every case points its ask log
#                       at a mktemp dir, so the live log is never written.)
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
HOOK="${PROBE_HOOK_OVERRIDE:-$HERE/../../dhx/dhx-bash-rm-prompt-deny.sh}"
[[ -f "$HOOK" ]] || { echo "PROBE ERROR: hook not found: $HOOK"; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "PROBE ERROR: jq required"; exit 2; }
T=$(mktemp -d) || { echo "PROBE ERROR: mktemp"; exit 2; }
trap 'rm -rf "$T"' EXIT
export DHX_BASH_ASK_LOG="$T/asks.jsonl" AI_AGENT=claude-code_9-8-7_probe
unset DHX_BASH_ASK_LOG_OFF DHX_BASH_ASK_LOG_MAX DHX_RM_PROMPT_DENY_OFF CLAUDE_PID

PASS=0; FAIL=0
ok()   { echo "OK   $*"; PASS=$((PASS+1)); }
bad()  { echo "FAIL $*"; FAIL=$((FAIL+1)); }

# envelope <event> <tool> <mode> <suggestions-json|ABSENT> <command-json> [<agent_id-json|ABSENT>]
# The optional sixth argument is the agent_id field: absent on the main thread,
# a string id on a subagent's ask (shape captured live on CC 2.1.322 — HP-084).
envelope() {
  local ev="$1" tool="$2" mode="$3" sug="$4" cmd="$5" aid="${6:-ABSENT}"
  local base
  if [[ "$sug" == ABSENT ]]; then
    base=$(jq -cn --arg ev "$ev" --arg t "$tool" --arg m "$mode" --argjson c "$cmd" \
      '{session_id:"probe",hook_event_name:$ev,tool_name:$t,permission_mode:$m,tool_input:{command:$c}}')
  else
    base=$(jq -cn --arg ev "$ev" --arg t "$tool" --arg m "$mode" --argjson s "$sug" --argjson c "$cmd" \
      '{session_id:"probe",hook_event_name:$ev,tool_name:$t,permission_mode:$m,permission_suggestions:$s,tool_input:{command:$c}}')
  fi
  if [[ "$aid" == ABSENT ]]; then
    printf '%s\n' "$base"
  else
    jq -c --argjson a "$aid" '. + {agent_id:$a, agent_type:"general-purpose"}' <<<"$base"
  fi
}
SUB='"a3f34f1bd0f32a75c"'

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

msg_of() { jq -r '.hookSpecificOutput.decision.message' <<<"$OUT" 2>/dev/null; }
# The two cards are told apart by a rewrite only the rm card carries.
is_rm_card()    { is_deny && [[ "$(msg_of)" == *'"${VAR:?}"'* ]]; }
is_parse_card() { is_deny && [[ "$(msg_of)" != *'"${VAR:?}"'* ]] && [[ "$(msg_of)" == *'Write tool'* ]]; }

expect_deny()   { if is_rm_card;    then ok "deny    $1"; else bad "deny    $1 (rc=$RC out=${OUT:0:120})"; fi; }
expect_parse()  { if is_parse_card; then ok "parse   $1"; else bad "parse   $1 (rc=$RC out=${OUT:0:120})"; fi; }
expect_silent() { if is_silent;     then ok "silent  $1"; else bad "silent  $1 (rc=$RC out=${OUT:0:120})"; fi; }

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
for needle in '"${VAR:?}"' 'write the full literal path instead' 'print the path in one call' ': > file' 'script file' "operator's approval" 'Do not route the removal' \
              'create the file with the Write tool, then run it by path' 'must not appear in the Bash command' 'no time limit in a background subagent' \
              'a folder directly under /' 'the working folder or one of its parents: no rewrite clears it' 'full literal absolute path'; do
  if [[ "$MSG" == *"$needle"* ]]; then ok "card    names: $needle"; else bad "card    missing: $needle"; fi
done
# CC 2.1.330's location targets (/, home, top-level, working folder) come before every rewrite: no rewrite clears them.
loc=${MSG%%ordinary variable target*}
if [[ "$loc" == *'no rewrite clears it'* && "$loc" != "$MSG" ]]; then ok "card    orders: location targets before the rewrites"; else bad "card    order: location targets must precede the rewrites"; fi
# The parse-failure bullet and "the command deletes nothing" cannot both stand.
if [[ "$MSG" != *'the command deletes nothing'* ]]; then ok "card    drops: the command deletes nothing"; else bad "card    still says: the command deletes nothing"; fi

# --- the parse card: a subagent's ask with no rm word ---
run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j "/usr/bin/grep -nF '\$\$\$[' /tmp/p.txt")" "$SUB")"
PMSG=$(msg_of)
if is_parse_card; then ok "parse   canary: field asker shape from a background subagent"; else bad "parse   canary (rc=$RC out=${OUT:0:120})"; fi
for needle in 'create the file with the Write tool, then run it by path' 'must not appear in the Bash command' 'node -e' 'heredoc' \
              "can't be sure it read this command the way the shell will" 'plain syntax that bash and zsh both read' 'by rm or any other means' \
              'not sure what it does' 'Do not route' "operator's approval" 'do not retry the same command'; do
  if [[ "$PMSG" == *"$needle"* ]]; then ok "parse   names: $needle"; else bad "parse   missing: $needle"; fi
done
# CC 2.1.327 gives a no-rm ask new wording; the parse card must not quote the old one.
if [[ "$PMSG" != *'could not be checked for dangerous rm operations'* ]]; then ok "parse   drops: could not be checked for dangerous rm operations"; else bad "parse   still quotes: could not be checked for dangerous rm operations"; fi
# The deletion rule comes before every rewrite route (operator ruling 2026-11-18, pre-steer F3).
pre=${PMSG%%resend it in plain syntax*}
if [[ "$pre" == *'by rm or any other means'* && "$pre" != "$PMSG" ]]; then ok "parse   orders: deletion rule before the rewrite routes"; else bad "parse   order: deletion rule must precede the rewrite routes"; fi

# --- deny arms: rm/rmdir words CC's check would inspect ---
for c in 'rm -rf "$C"' '/bin/rm -f x' 'rmdir "$d"' 'python3 -c "import sys" "a && rm -f -- \"$X\""' \
         'bash -c "rm -rf $M/$m"' 'x=$(rm -f a)' 'cd /tmp; rm f' "eval 'rm -f \$t'"; do
  run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j "$c")")"; expect_deny "rm word: $c"
done
run "$(envelope PermissionRequest Bash bypassPermissions ABSENT "$(j 'rm -f "$F"')")"
expect_deny "suggestions field absent (treated as empty)"
run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j 'git rm --cached a')")"
expect_deny "git rm matches the word gate (documented residual: card still honest)"
run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j 'rm -rf "$C"')" "$SUB")"
expect_deny "rm word from a subagent keeps the rm card"

# --- no rm word: the main thread keeps CC's prompt, a subagent gets the parse card ---
for c in 'ls -la' 'docker run --rm img' 'echo confirm farm' 'cat rm.txt' 'cp a b_rm' 'npm run rmx' 'grep -e --rm x' \
         "node -e 'require(\"fs\").writeFileSync(\"x\",\"\$\$\$[\")'" "cat > x.cjs <<'EOF'
console.log('\$\$\$[')
EOF"; do
  run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j "$c")")";        expect_silent "main thread, no rm word: ${c%%$'\n'*}"
  run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j "$c")" "$SUB")"; expect_parse  "subagent, no rm word: ${c%%$'\n'*}"
done
run "$(envelope PermissionRequest Bash bypassPermissions ABSENT "$(j 'ls -la')" "$SUB")"
expect_parse "subagent, suggestions field absent (treated as empty)"

# --- silent arms: not the ask this hook answers ---
for mode in default acceptEdits plan auto dontAsk; do
  run "$(envelope PermissionRequest Bash "$mode" '[]' "$(j 'rm -f "$F"')")"; expect_silent "mode $mode"
done
run "$(envelope PermissionRequest Bash bypassPermissions '[{"type":"addRules","rules":[{"toolName":"Bash"}],"behavior":"allow","destination":"session"}]' "$(j 'rm -f "$F"')")"
expect_silent "CC offered suggestions (not a safety-check ask)"
for mode in default acceptEdits plan auto dontAsk; do
  run "$(envelope PermissionRequest Bash "$mode" '[]' "$(j 'ls -la')" "$SUB")"; expect_silent "subagent, no rm word, mode $mode"
done
run "$(envelope PermissionRequest Bash bypassPermissions '[{"type":"addRules","rules":[{"toolName":"Bash"}],"behavior":"allow","destination":"session"}]' "$(j 'ls -la')" "$SUB")"
expect_silent "subagent, no rm word, CC offered suggestions"
run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j 'ls -la')" '""')";    expect_silent "agent_id empty string (not a subagent mark)"
run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j 'ls -la')" 'null')";  expect_silent "agent_id null"
run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j 'ls -la')" '42')";    expect_silent "agent_id not a string"
run "$(envelope PermissionRequest Write bypassPermissions '[]' "$(j 'ls -la')" "$SUB")"; expect_silent "subagent, tool Write"
run "$(envelope PreToolUse Bash bypassPermissions '[]' "$(j 'ls -la')" "$SUB")";         expect_silent "subagent, event PreToolUse"
run "$(envelope PermissionRequest Bash bypassPermissions '[]' 'null' "$SUB")";           expect_silent "subagent, command null"
run_env DHX_RM_PROMPT_DENY_OFF=1 "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j 'ls -la')" "$SUB")"
expect_silent "subagent, kill switch DHX_RM_PROMPT_DENY_OFF=1"
run "$(envelope PermissionRequest Write bypassPermissions '[]' "$(j 'rm -f x')")";   expect_silent "tool Write"
run "$(envelope PreToolUse Bash bypassPermissions '[]' "$(j 'rm -f x')")";           expect_silent "event PreToolUse"
run "$(envelope PermissionRequest Bash bypassPermissions '[]' 'null')";              expect_silent "command null"
run "$(envelope PermissionRequest Bash bypassPermissions '[]' '["rm","-f"]')";       expect_silent "command not a string"
run_env DHX_RM_PROMPT_DENY_OFF=1 "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j 'rm -f "$F"')")"
expect_silent "kill switch DHX_RM_PROMPT_DENY_OFF=1"
run 'not json {';  expect_silent "garbage stdin (fail-open)"
run '';            expect_silent "empty stdin"

# --- the ask log ---
L=$DHX_BASH_ASK_LOG
last_row() { tail -n 1 "$L" 2>/dev/null; }
rows() { [[ -f "$L" ]] && wc -l < "$L" | tr -d ' ' || echo 0; }
lchk() { if [[ "$2" == "$3" ]]; then ok "log     $1"; else bad "log     $1 (want '$2', got '$3')"; fi; }

RMC='B=/tmp/x; S=$(echo f); F="$B/$S"; rm -f "$F"'
rm -f "$L"; run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j "$RMC")")"
R=$(last_row); want_sha=$(printf '%s' "$RMC" | sha256sum | cut -d' ' -f1)
lchk "rm card ask: one row, card rm, build from AI_AGENT, sugg 0, no agent" "1|rm|9.8.7|0|null" \
  "$(rows)|$(jq -r .card <<<"$R")|$(jq -r .ver <<<"$R")|$(jq -r .sugg <<<"$R")|$(jq -r .agent_id <<<"$R")"
lchk "rm card ask: sha256 of the exact command bytes" "$want_sha" "$(jq -r .sha256 <<<"$R")"
lchk "rm card ask: no command text anywhere in the row" "no" "$([[ "$R" == *'rm -f'* || "$R" == *'$B/$S'* ]] && echo yes || echo no)"
lchk "rm card ask: feature tokens" '["rm","subst","dq-dollar","var","chain"]' "$(jq -c .feats <<<"$R")"
lchk "log file is private (600)" "600" "$(stat -c %a "$L")"

rm -f "$L"; run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j 'ls -la')")"
lchk "main-thread no-rm ask: silent answer, row card none" "0||1|none" "$RC|$OUT|$(rows)|$(last_row | jq -r .card)"
rm -f "$L"; run "$(envelope PermissionRequest Bash bypassPermissions '[{"type":"addRules","rules":[{"toolName":"Bash"}],"behavior":"allow","destination":"session"}]' "$(j 'rm -f "$F"')")"
lchk "ask with suggestions: silent answer, row card none, sugg 1" "0||1|none|1" "$RC|$OUT|$(rows)|$(last_row | jq -r .card)|$(last_row | jq -r .sugg)"
rm -f "$L"; run "$(envelope PermissionRequest Bash bypassPermissions ABSENT "$(j 'ls')" "$SUB")"
lchk "subagent ask, suggestions absent: parse card, agent id kept, sugg null" "parse|a3f34f1bd0f32a75c|null" \
  "$(last_row | jq -r .card)|$(last_row | jq -r .agent_id)|$(last_row | jq -r .sugg)"
rm -f "$L"
for mode in default acceptEdits plan; do run "$(envelope PermissionRequest Bash "$mode" '[]' "$(j 'rm -f x')")"; done
run "$(envelope PermissionRequest Write bypassPermissions '[]' "$(j 'rm -f x')")"
run "$(envelope PermissionRequest Bash bypassPermissions '[]' 'null')"
lchk "not a bypass-mode Bash ask with a string command: no row" "0" "$(rows)"
rm -f "$L"; run_env DHX_RM_PROMPT_DENY_OFF=1 "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j 'rm -f x')")"
lchk "kill switch: silent answer, still logged as card off" "0||off" "$RC|$OUT|$(last_row | jq -r .card)"
rm -f "$L"; AI_AGENT= run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j 'rm -f x')")"
lchk "no AI_AGENT and no CLAUDE_PID: build unknown" "unknown" "$(last_row | jq -r .ver)"

# The answer is byte-identical, exit 0, with logging on, off and unwritable (a directory in the log's place).
mkdir -p "$T/dirlog"
for spec in "rm|$RMC|ABSENT" "parse|ls -la|$SUB" "silent|ls -la|ABSENT"; do
  IFS='|' read -r name cmd aid <<<"$spec"
  in=$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j "$cmd")" "$aid")
  a=$(DHX_BASH_ASK_LOG="$T/on.jsonl" bash "$HOOK" <<<"$in" | sha256sum); ra=${PIPESTATUS[0]}
  b=$(DHX_BASH_ASK_LOG_OFF=1 bash "$HOOK" <<<"$in" | sha256sum); rb=${PIPESTATUS[0]}
  c=$(DHX_BASH_ASK_LOG="$T/dirlog" bash "$HOOK" <<<"$in" 2>/dev/null | sha256sum); rc=${PIPESTATUS[0]}
  lchk "$name answer identical with logging on / off / unwritable, exit 0" "0 0 0|yes" "$ra $rb $rc|$([[ "$a" == "$b" && "$b" == "$c" ]] && echo yes || echo no)"
done
lchk "unwritable log: each failed append leaves one .drops line" "3" "$(wc -l < "$T/dirlog.drops" | tr -d ' ')"
lchk "log off writes nothing" "no" "$([[ -e "$T/off.jsonl" ]] && echo yes || echo no)"

# Rotation: past DHX_BASH_ASK_LOG_MAX the log moves to .1 and the new file opens with a rotated row.
rm -f "$L" "$L.1"; printf '{"v":1,"old":true}\n' > "$L"
DHX_BASH_ASK_LOG_MAX=1 run "$(envelope PermissionRequest Bash bypassPermissions '[]' "$(j 'rm -f x')")"
lchk "rotation: old rows in .1, new file = rotated row + the row" "1|true|rm" \
  "$(jq -r 'select(.old) | 1' "$L.1" 2>/dev/null)|$(head -n 1 "$L" | jq -r .rotated)|$(last_row | jq -r .card)"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
