#!/usr/bin/env bash
#
# dhx-monitor-pytest-deny.sh — PreToolUse:Monitor deny for a pytest the DHX-7 memory cap cannot reach.
# Patterns: HP-003, HP-028, HP-061, HP-102
#
# WHY. dhx-pytest-cgroup-cap.sh caps a pytest by REWRITING the Bash call (updatedInput + allow,
# HP-041). From CC 2.1.314 every Bash hook also runs on a command the Monitor tool starts, but
# CC drops a rewrite and an allow on those calls (HP-102), so a pytest started through Monitor
# runs without the MemoryMax cap — and the cap hook cannot tell it from a Bash call, because CC
# hands it `tool_name:"Bash"` and only `{command, description}`. A deny or an ask is the only
# lever left, and only a hook registered on matcher `Monitor` sees the call as Monitor. Operator
# ruling 2026-10-31 (option B of the CC 2.1.316 adoption relay): deny, with the steer to run the
# suite as background Bash (capped) and Monitor its output file.
#
# WHAT IT DENIES. Exactly the commands the cap would have capped as a Bash call: it runs the cap
# hook itself on a Bash-shaped copy of the input and denies when the cap answers with a rewrite.
# So the classifier, the already-wrapped bypass (`systemd-run` / `MemoryMax`), the host-support
# check and the project budget config are the cap's own, never a copy that can drift. A command
# the cap leaves alone (not pytest, already capped, no user cgroup support) is left alone here.
#
# FAIL-OPEN, as the cap is: emits {} on any parse error, missing jq, missing cap hook, a cap that
# fails or answers anything but a rewrite. A broken guard leaves a Monitor pytest exactly as
# uncapped as it was before this hook existed; it never blocks a non-pytest Monitor command.
# Silent on the happy path: {} on stdout, nothing on stderr.
#
set -uo pipefail

emit_noop() { printf '{}'; exit 0; }

command -v jq >/dev/null 2>&1 || emit_noop
input=$(cat) || emit_noop
tool=$(jq -r '.tool_name // empty' <<< "$input" 2>/dev/null) || emit_noop
[ "$tool" = "Monitor" ] || emit_noop
cmd=$(jq -r '.tool_input.command // empty' <<< "$input" 2>/dev/null) || emit_noop
[ -n "$cmd" ] || emit_noop
# Fast path, the cap's own INVARIANT: every shape it classifies contains the literal `pytest`.
case "$cmd" in *pytest*) ;; *) emit_noop ;; esac

self_dir=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")") || emit_noop
cap="${DHX_MONITOR_PYTEST_CAP_HOOK:-$self_dir/dhx-pytest-cgroup-cap.sh}"   # test seam
[ -f "$cap" ] || emit_noop

bash_input=$(jq -c '{session_id, cwd, hook_event_name: "PreToolUse", tool_name: "Bash",
                      tool_use_id, tool_input: {command: .tool_input.command}}' <<< "$input" 2>/dev/null) || emit_noop
verdict=$(bash "$cap" <<< "$bash_input" 2>/dev/null) || emit_noop
jq -e '.hookSpecificOutput.updatedInput.command | strings' <<< "$verdict" >/dev/null 2>&1 || emit_noop

reason="dhx-monitor-pytest-deny: this pytest would run WITHOUT the DHX-7 memory cap. Claude Code drops a Bash hook's command rewrite on Monitor-started commands, so dhx-pytest-cgroup-cap.sh cannot cap it here. Run it as background Bash instead (Bash tool, run_in_background: true; the cap applies there), then Monitor the output file it reports, e.g. tail -f <output file> | grep --line-buffered -E 'passed|failed|error|Killed'."
jq -nc --arg r "$reason" \
  '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}' 2>/dev/null \
  || emit_noop
exit 0
