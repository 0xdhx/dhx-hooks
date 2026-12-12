#!/usr/bin/env bash
#
# dhx-pytest-oom-reporter.sh — PostToolUse + PostToolUseFailure:Bash. Tells the model
# when this call's pytest memory cap OOM-killed a process, and that the call's exit
# status is therefore not a test result.
# Patterns: HP-003, HP-039, HP-041, HP-074, HP-081
#
# WHY (2026-10-06, brief .planning/backlog/shipped/2026-09-02-cgroup-oom-kill-can-surface-as-exit-0.md).
# dhx-pytest-cgroup-cap.sh moves a pytest call's shell into a MemoryMax scope with
# OOMPolicy=continue: the kernel kills only the victim and the shell runs on. So
# `pytest …; echo done` reports the trailing step's status — 0 included — after the
# suite was memory-killed. The operator ruled (2026-10-06) that this is a BUDGET
# OVERRUN SURFACED TO THE MODEL: exit codes stay untouched, OOMPolicy stays
# `continue`, and this hook adds the missing signal. `$?` cannot be the detector —
# it is 0 by construction in exactly the case that matters.
#
# DETECTION reads the journal, never `$?`:
#   - the scope is gone by the time this hook runs (CollectMode=inactive-or-failed;
#     5/5 samples on CC 2.1.292, HP-081), so `memory.events` cannot be read post-hoc;
#   - under OOMPolicy=continue the scope ends cleanly, NOT `Failed with result
#     'oom-kill'`. The kill's journal record is the per-kill line
#     `<unit>: A process of this unit has been killed by the OOM killer.`,
#     MESSAGE_ID fe6faa94e7774663a0da52717891d8ef (HP-081).
#   - CORRELATION: the interceptor labels the scope `dhx-cap-<label>-<pid>-<rand>.scope`
#     with label `pytest-<repo>-t<token>`, token = dhx_cgroup_call_token(tool_use_id)
#     (dhx-cgroup-cap.sh). This hook reads the label from the call's own rewritten
#     command, requires it to end in the token it derives from the same id, and
#     matches the unit on the WHOLE label — so it reads THIS call's scope only.
#   - The query is by MESSAGE_ID (~10 ms), never `journalctl -u '<glob>'`, which
#     enumerates every unit and measured 5.4 s here (HP-081).
#
# BOUND: the kill line was journaled 14-37 ms BEFORE this hook started and was
# readable on the first query in 5/5 samples (HP-081). Seeing the scope ended with
# no kill line is a definite "no OOM". A clean end writes NO journal record at the
# user manager's default log level (`Deactivated successfully` is LOG_DEBUG there,
# HP-081 2026-12-12), so the end is read from the manager instead: no unit loaded
# under this call's label (the scope is collected the moment it goes inactive).
# The journal is read once more AFTER that absence is seen, so a kill line still
# in journald's socket is not missed: the common capped call costs two journal
# queries, one ~8 ms unit lookup and one 50 ms pause. A `Failed with result` record
# ends it at once. Only a scope still loaded (a backgrounded child running in it)
# retries: at most 10 queries 50 ms apart, ~0.6 s, then silence. A cap never
# applied has no scope to find, so it reads as ended: silence either way.
# `run_in_background` calls are skipped outright: their PostToolUse fires before
# the work ends, so no answer exists yet.
#
# COST on every other Bash call: a `read` builtin and one `case` — no fork — before
# the exit (the payload must contain the helper's rewrite prefix to go further).
#
# EVENTS: PostToolUse carries the hole itself (exit 0 is a success). PostToolUseFailure
# carries the 137/non-zero case, where bash's `Killed` line already shows but does
# not say WHY; its additionalContext reaches the model (HP-074 2026-10-06 paragraph).
# Both payloads carry the REWRITTEN command (HP-041 2026-10-06 paragraph), which is
# what the prefix match below keys on.
#
# NOT COVERED: a pytest backgrounded INSIDE the call (`pytest … & …`) that is killed
# after the call returns, and the Stop-hook gate (dhx-test-gate.sh), which is not a
# tool call — see docs/decisions.md 2026-10-06 exit-0 reporter row.
#
# FAIL-OPEN and SILENT: any missing tool, parse failure, or journal error exits 0 with
# no output. Only a positively identified kill speaks.
set -u

IFS= read -r -d '' input || true
case "$input" in *"dhx-cgroup-selfscope.sh MemoryMax="*) ;; *) exit 0 ;; esac

command -v jq >/dev/null 2>&1 || exit 0
command -v journalctl >/dev/null 2>&1 || exit 0

# One jq pass; none of these fields can carry a newline (MemoryMax is grammar-bound
# by the interceptor, the id is [A-Za-z0-9_]).
fields=$(printf '%s' "$input" | jq -r '
  (.tool_input.command // "") as $c
  | ($c | capture("^/[A-Za-z0-9/._-]+/dhx-cgroup-selfscope\\.sh MemoryMax=(?<m>[0-9]+[KMGT]?) (RuntimeMaxSec=[0-9]+s )?Label=(?<l>[A-Za-z0-9_-]+); ")) as $p
  | [.hook_event_name // "", .tool_use_id // "", ((.duration_ms // -1) | floor | tostring),
     (if .tool_input.run_in_background == true then "bg" else "fg" end), $p.m, $p.l] | .[]' 2>/dev/null) || exit 0
{ IFS= read -r ev; IFS= read -r tuid; IFS= read -r dur_ms; IFS= read -r bg; IFS= read -r mem; IFS= read -r label; } <<< "$fields"
[ -n "${mem:-}" ] || exit 0          # the helper is not this command's prefix
[ "${bg:-}" = "fg" ] || exit 0
case "${ev:-}" in PostToolUse|PostToolUseFailure) ;; *) exit 0 ;; esac

hook_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 0
# shellcheck source=/dev/null
. "$hook_dir/dhx-cgroup-cap.sh" 2>/dev/null || exit 0
declare -F dhx_cgroup_call_token >/dev/null 2>&1 || exit 0
tok=$(dhx_cgroup_call_token "$tuid")
[ -n "$tok" ] || exit 0
# The label must be the one THIS call's interceptor wrote: ending in this id's token.
# The unit is then matched on the whole label, never the token alone — a token-only
# match let a same-tail id in another repo read this call's kill (close review
# 2026-10-06, round 1; probe cell [8]).
case "${label:-}" in *-t"$tok") ;; *) exit 0 ;; esac

# Window: the call's own duration plus slack; 700 s when the payload has none (the
# Bash tool's ceiling is 600 s).
case "$dur_ms" in ''|*[!0-9]*) dur_ms=695000 ;; esac
since=$(( $(date +%s) - dur_ms / 1000 - 5 ))

ID_OOM=fe6faa94e7774663a0da52717891d8ef
ID_FAIL=d9b373ed55a64feb8242e02dbe79a49c
re="^dhx-cap-${label}-[0-9]+-[0-9]+\\.scope\$"
has_systemctl=0; command -v systemctl >/dev/null 2>&1 && has_systemctl=1

kills=0 unit="" ended=0 gone=0
for _try in 1 2 3 4 5 6 7 8 9 10; do
  rows=$(timeout 2 journalctl --user --since "@$since" \
           "MESSAGE_ID=$ID_OOM" "MESSAGE_ID=$ID_FAIL" \
           -o json --no-pager 2>/dev/null \
         | jq -r --arg re "$re" 'select((.USER_UNIT // "") | test($re)) | "\(.MESSAGE_ID) \(.USER_UNIT)"' 2>/dev/null)
  if [ -n "$rows" ]; then
    kills=$(grep -c "^$ID_OOM " <<< "$rows")
    unit=$(awk 'NR==1{print $2}' <<< "$rows")
    grep -q "^$ID_FAIL " <<< "$rows" && ended=1
  fi
  [ "$kills" -gt 0 ] && break
  [ "$ended" -eq 1 ] && exit 0
  # Absence seen on the previous pass, and this journal read (after it) holds no kill.
  [ "$gone" -eq 1 ] && exit 0
  # A clean end leaves no record at the manager's default level, so ask the manager.
  # The label is [A-Za-z0-9_-] and ends in -t<token>, so the glob reads this call only.
  # A failed lookup leaves gone=0: the loop just polls to its bound, as before.
  if [ "$has_systemctl" -eq 1 ] \
     && loaded=$(timeout 2 systemctl --user list-units --all --plain --no-legend \
                   "dhx-cap-${label}-*.scope" 2>/dev/null) && [ -z "$loaded" ]; then
    gone=1
  fi
  sleep 0.05
done
[ "$kills" -gt 0 ] || exit 0

note="dhx-pytest-oom-reporter: this call ran under a MemoryMax=$mem memory cap and the kernel OOM-killed $kills process(es) in it (journal: $unit — 'A process of this unit has been killed by the OOM killer.')."
if [ "$ev" = "PostToolUse" ]; then
  note="$note The call reported success only because a command after the kill ran and set the exit status: it is NOT a test result, and the suite did not finish."
else
  note="$note The non-zero exit is that memory kill (137 when pytest ran last), not a test verdict."
fi
note="$note Treat it as a memory-budget overrun: rerun a narrower selection, or raise the cap with DHX_PYTEST_CAP_MEM (a repo's .claude/test-gate.json memory_max can only lower it)."

jq -nc --arg ev "$ev" --arg note "$note" \
  '{hookSpecificOutput: {hookEventName: $ev, additionalContext: $note}}'
exit 0
