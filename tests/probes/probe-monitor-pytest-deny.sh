#!/usr/bin/env bash
# probe-monitor-pytest-deny.sh
#
# SAFE_FOR_LIVE: yes   (runs the hook and the real cap hook on synthetic stdin; the cap only
#                       builds a command string, with a PATH stub standing in for systemd-run /
#                       systemctl, never executed; stub caps and fixtures under a per-run mktemp)
# LIVE_RUNTIME: no
#
# 1. Invariant: dhx/dhx-monitor-pytest-deny.sh denies a Monitor-started command exactly when
#    dhx/dhx-pytest-cgroup-cap.sh would have capped it as a Bash call (CC drops that cap's
#    rewrite on Monitor commands, HP-102), with a steer to background Bash + Monitor; and it
#    fails open — {} — on anything else: a non-Monitor tool, no `pytest` in the command, a cap
#    that answers {} / fails / prints garbage / is missing, unparseable stdin.
#    A: stub caps through the DHX_MONITOR_PYTEST_CAP_HOOK seam (the decision logic).
#    B: the REAL cap, one corpus of commands: the hook's deny set equals the cap's rewrite set
#       (a liveness guard requires both sets non-empty, so an all-{} cap is not a pass).
#    C: wiring — the manifest registers the hook on PreToolUse matcher `Monitor`.
# 2. Backs: docs/decisions.md 2026-10-31 "Monitor-started pytest is denied" row; HP-102.
# 3. Run: bash tests/probes/probe-monitor-pytest-deny.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="$REPO/dhx/dhx-monitor-pytest-deny.sh"
CAP="$REPO/dhx/dhx-pytest-cgroup-cap.sh"
MANIFEST="$REPO/dhx-plugin/plugins/dhx/hooks/hooks.json"
TMP=$(mktemp -d)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()  { echo "OK   $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }
ck()  { if [ "$1" -eq 0 ]; then ok "$2"; else bad "$2"; fi; }

AVAIL_BIN="$TMP/avail-bin"; mkdir -p "$AVAIL_BIN" || { echo "FAIL fixture setup: $AVAIL_BIN"; exit 1; }
printf '#!/usr/bin/env bash\nexit 0\n' > "$AVAIL_BIN/systemd-run"
printf '#!/usr/bin/env bash\nexit 0\n' > "$AVAIL_BIN/systemctl"
chmod +x "$AVAIL_BIN/systemd-run" "$AVAIL_BIN/systemctl" || { echo "FAIL fixture setup: stub bins"; exit 1; }

payload() {  # payload <tool> <command> — a PreToolUse stdin
  jq -nc --arg t "$1" --arg c "$2" '{session_id:"probe", cwd:"/tmp/probe-repo", hook_event_name:"PreToolUse",
    tool_name:$t, tool_use_id:"toolu_01ProbeMonitorPytest", tool_input:{command:$c, description:"probe", timeout_ms:60000}}'
}
run() {  # run <stdin> [<stub cap path>] — prints the hook's stdout; no stub: the real cap
  if [ -n "${2:-}" ]; then
    printf '%s' "$1" | env PATH="$AVAIL_BIN:$PATH" DHX_MONITOR_PYTEST_CAP_HOOK="$2" bash "$HOOK" 2>"$TMP/err"
  else
    printf '%s' "$1" | env PATH="$AVAIL_BIN:$PATH" bash "$HOOK" 2>"$TMP/err"
  fi
}
is_deny() { jq -e '.hookSpecificOutput.permissionDecision == "deny" and .hookSpecificOutput.hookEventName == "PreToolUse"' <<< "$1" >/dev/null 2>&1; }

echo "--- A. decision logic, stub caps ---"
REWRITE="$TMP/cap-rewrite.sh"; NOOP="$TMP/cap-noop.sh"; FAILCAP="$TMP/cap-fail.sh"; JUNK="$TMP/cap-junk.sh"; SPY="$TMP/cap-spy.sh"
printf '#!/usr/bin/env bash\ncat >/dev/null\nprintf %%s %q\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","updatedInput":{"command":"capped; pytest"}}}' > "$REWRITE"
printf '#!/usr/bin/env bash\ncat >/dev/null\nprintf {}\n' > "$NOOP"
printf '#!/usr/bin/env bash\ncat >/dev/null\nexit 1\n' > "$FAILCAP"
printf '#!/usr/bin/env bash\ncat >/dev/null\necho not-json\n' > "$JUNK"
printf '#!/usr/bin/env bash\ncat > %q\necho {}\n' "$TMP/spy.in" > "$SPY"
chmod +x "$REWRITE" "$NOOP" "$FAILCAP" "$JUNK" "$SPY"

out=$(run "$(payload Monitor 'uv run pytest -x tests')" "$REWRITE")
r=$(jq -r '.hookSpecificOutput.permissionDecisionReason // empty' <<< "$out" 2>/dev/null)
is_deny "$out" && grep -q 'run_in_background' <<< "$r" && grep -q 'Monitor the output file' <<< "$r" && grep -q 'DHX-7' <<< "$r" && [ ! -s "$TMP/err" ]
ck $? "A1 a Monitor pytest the cap would rewrite: deny, the reason names DHX-7 and steers to background Bash + Monitor, stderr silent"
out=$(run "$(payload Monitor 'pytest -q')" "$NOOP")
[ "$out" = '{}' ]; ck $? "A2 the cap answers {} (not pytest / already capped / no cgroup support): {} (got: $out)"
out=$(run "$(payload Monitor 'pytest -q')" "$FAILCAP")
[ "$out" = '{}' ]; ck $? "A3 the cap exits non-zero: fail open, {} (got: $out)"
out=$(run "$(payload Monitor 'pytest -q')" "$JUNK")
[ "$out" = '{}' ]; ck $? "A4 the cap prints garbage: fail open, {} (got: $out)"
out=$(run "$(payload Monitor 'pytest -q')" "$TMP/no-such-cap.sh")
[ "$out" = '{}' ]; ck $? "A5 the cap hook is missing: fail open, {} (got: $out)"
rm -f "$TMP/spy.in"
out=$(run "$(payload Bash 'pytest -q')" "$SPY")
[ "$out" = '{}' ] && [ ! -e "$TMP/spy.in" ]; ck $? "A6 tool_name Bash (the cap's own call): {} and the cap is never run (got: $out)"
out=$(run "$(payload Monitor 'tail -f build.log | grep --line-buffered ERROR')" "$SPY")
[ "$out" = '{}' ] && [ ! -e "$TMP/spy.in" ]; ck $? "A7 no 'pytest' in the command: {} without running the cap (the cap's fast-path INVARIANT)"
out=$(printf 'not json' | env DHX_MONITOR_PYTEST_CAP_HOOK="$REWRITE" bash "$HOOK" 2>/dev/null)
[ "$out" = '{}' ]; ck $? "A8 unparseable stdin: {} (got: $out)"
out=$(run "$(payload Monitor 'python3 -m pytest -k "a and b"')" "$SPY")
jq -e '.tool_name == "Bash" and .hook_event_name == "PreToolUse" and .tool_input == {command: "python3 -m pytest -k \"a and b\""}
       and .cwd == "/tmp/probe-repo" and .tool_use_id == "toolu_01ProbeMonitorPytest"' "$TMP/spy.in" >/dev/null 2>&1
ck $? "A9 the cap is handed a Bash-shaped copy: tool_name Bash, {command} verbatim, cwd and tool_use_id kept"

echo "--- B. the real cap: deny set == the cap's rewrite set ---"
CORPUS=('pytest -q tests' 'cd sub && python3 -m pytest -x' 'uv run pytest' 'FOO=1 poetry run python -m pytest'
        './.venv/bin/pytest tests/a.py' 'grep -rn pytest .' 'pip install pytest' 'cat pytest.ini' 'echo pytest'
        'systemd-run --user --scope -p MemoryMax=2G pytest' 'make test' 'ls -la')
nd=0; nr=0; k=0
for c in "${CORPUS[@]}"; do
  d=0; is_deny "$(run "$(payload Monitor "$c")")" && d=1
  w=0; printf '%s' "$(payload Bash "$c")" | env PATH="$AVAIL_BIN:$PATH" bash "$CAP" 2>/dev/null \
         | jq -e '.hookSpecificOutput.updatedInput.command | strings' >/dev/null 2>&1 && w=1
  nd=$((nd + d)); nr=$((nr + w))
  [ "$d" = "$w" ] || { k=1; echo "     differs: deny=$d cap-rewrite=$w for: $c"; }
done
[ $k -eq 0 ]; ck $? "B1 over ${#CORPUS[@]} commands the hook denies exactly what the real cap rewrites ($nd denied, $nr rewritten)"
[ "$nr" -ge 5 ] && [ "$nr" -lt "${#CORPUS[@]}" ]
ck $? "B2 liveness: the real cap rewrote some but not all of the corpus ($nr of ${#CORPUS[@]}), so B1 compared two live sets"

echo "--- C. wiring ---"
jq -e '.hooks.PreToolUse[] | select(.matcher == "Monitor") | .hooks[] | select(.command == "bash \"$HOME/.claude/hooks/dhx-monitor-pytest-deny.sh\"")' "$MANIFEST" >/dev/null 2>&1
ck $? "C1 hooks.json registers the hook on PreToolUse matcher Monitor"
! jq -e '.hooks.PreToolUse[] | select(.matcher != "Monitor") | .hooks[] | select(.command | tostring | contains("dhx-monitor-pytest-deny"))' "$MANIFEST" >/dev/null 2>&1
ck $? "C2 and on no other matcher (a Bash matcher would see Monitor calls only as Bash, HP-102)"
grep -q '^# Patterns: .*HP-102' "$HOOK"; ck $? "C3 the hook declares HP-102 in its # Patterns: header"

echo "---"
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
