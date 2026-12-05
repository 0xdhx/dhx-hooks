#!/usr/bin/env bash
# dhx-restart-hold.sh — SessionStart + SubagentStart + UserPromptSubmit + Stop hook
# Patterns: HP-015, HP-046, HP-077, HP-100, HP-117
#
# Holds the background subagents Claude Code restarts by itself when a session resumes after a
# long gap, until the operator has steered. A resumed background session (`claude attach` after
# `claude stop`, `claude respawn`) restarts every subagent that was mid-work, from its saved
# transcript, within seconds and with no parent message (reports/2026-12-05-subagent-resume-after-
# restart-repro). Past the 5-minute subagent tier each one first rewrites its whole prefix cold, and
# it acts on a plan that may be hours old (brief 2026-12-04-resumed-sessions-restart-stale-
# subagents-before-the-operator: a 340 k cold write and a commit into a gated lane, 25 s after the
# restart). No person wins that race.
#
# Mechanism (HP-117, reports/2026-12-05-restart-hold-probe): Claude Code waits for a SubagentStart
# command hook before the subagent's first model request, on both restart paths (exit handoff and
# orphan resume). A restarted agent's SubagentStart input carries no `prompt_id`; a fresh spawn's
# does. TaskStop on a held agent SIGTERMs this hook and the agent never sends a request. When the
# hook's manifest `timeout` expires, the agent goes on (fail-open).
#
# States, one directory per Claude Code PROCESS (CLAUDE_PID + its start ticks), never per session
# id: a /clear mints a new session id inside the same process (HP-077), and the field episode
# cleared right after resuming. Directory: ${DHX_RESTART_HOLD_DIR:-~/.cache/dhx/restart-hold}/<pid>-<ticks>/
#   decision   written by SessionStart(resume): {"armed":true|false,"gap":<s>,"at":<epoch>}
#   held/<id>  one per held agent (content: agent_type), removed when its hold ends
#   prompted   the first typed prompt arrived while agents were held (its turn lists them)
#   released   that turn ended (Stop); every hold returns within a second
#
# Events:
#   SessionStart  source "resume" only. Arms when seconds_since_last_response >= MIN_GAP, else
#                 records a disarmed decision. Prunes directories of dead processes.
#   SubagentStart a fresh spawn (prompt_id present) passes. A restart waits up to WAIT seconds for
#                 this process's decision (SessionStart is not awaited and runs concurrently,
#                 finding 7), then holds while armed and not released: polling every second, up to
#                 MAX seconds. SIGTERM/SIGINT (TaskStop, the manifest timeout) end the hold cleanly.
#   UserPromptSubmit  a typed prompt (one not opening with `<task-notification>`, HP-100) while agents are held marks
#                 `prompted` and tells the model which agents are held, by id, and how to cancel.
#   Stop          the turn that `prompted` opened has ended: write `released`.
#
# Env seams: DHX_RESTART_HOLD_OFF=1 (pass everything), DHX_RESTART_HOLD_MIN_GAP (seconds, default
# 300; 0 = arm on every resume), DHX_RESTART_HOLD_MAX (seconds a hold lasts, default 86000, under the
# manifest timeout), DHX_RESTART_HOLD_WAIT (seconds to wait for the decision, default 5),
# DHX_RESTART_HOLD_DIR (state root), DHX_RESTART_HOLD_POLL (seconds between checks, default 1).
#
# Silent on the happy path; the only output is UserPromptSubmit's additionalContext. Always exits 0.

[ "${DHX_RESTART_HOLD_OFF:-}" = 1 ] && exit 0
command -v jq >/dev/null 2>&1 || exit 0

ROOT="${DHX_RESTART_HOLD_DIR:-$HOME/.cache/dhx/restart-hold}"
num() { case "$1" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac; }
MIN_GAP=$(num "${DHX_RESTART_HOLD_MIN_GAP:-}" 300)
MAX=$(num "${DHX_RESTART_HOLD_MAX:-}" 86000)
WAIT=$(num "${DHX_RESTART_HOLD_WAIT:-}" 5)
POLL=$(num "${DHX_RESTART_HOLD_POLL:-}" 1)

# The process key: CLAUDE_PID plus its start ticks (/proc stat field 22), so a reused pid never
# inherits a dead process's state. No CLAUDE_PID, or no /proc entry: no key, no hold.
ticks() { local s; s=$(cat "/proc/$1/stat" 2>/dev/null) || return 1; s=${s##*) }; set -- $s; printf '%s' "${20}"; }
PID="${CLAUDE_PID:-}"
case "$PID" in ''|*[!0-9]*) exit 0 ;; esac
T=$(ticks "$PID") || exit 0
[ -n "$T" ] || exit 0
DIR="$ROOT/$PID-$T"

INPUT="$(cat)"
EVENT=$(printf '%s' "$INPUT" | jq -r '.hook_event_name // empty' 2>/dev/null) || exit 0

armed() { [ -f "$DIR/decision" ] && [ "$(jq -r '.armed // false' "$DIR/decision" 2>/dev/null)" = true ]; }

case "$EVENT" in
  SessionStart)
    [ "$(printf '%s' "$INPUT" | jq -r '.source // empty' 2>/dev/null)" = resume ] || exit 0
    gap=$(printf '%s' "$INPUT" | jq -r '.seconds_since_last_response // empty | floor? // empty' 2>/dev/null)
    gap=$(num "$gap" -1)
    a=false; [ "$gap" -ge 0 ] && [ "$gap" -ge "$MIN_GAP" ] && a=true
    mkdir -p "$DIR" 2>/dev/null || exit 0
    rm -rf "$DIR/held" "$DIR/prompted" "$DIR/released" 2>/dev/null
    jq -cn --argjson a "$a" --argjson g "$gap" --argjson t "$(date +%s)" '{armed:$a,gap:$g,at:$t}' \
      > "$DIR/decision.tmp" 2>/dev/null && mv -f "$DIR/decision.tmp" "$DIR/decision" 2>/dev/null
    # Prune state of processes that are gone (or whose pid was reused).
    for d in "$ROOT"/*-*; do
      [ -d "$d" ] || continue
      k=${d##*/}; p=${k%%-*}; t=${k#*-}
      [ "$(ticks "$p" 2>/dev/null)" = "$t" ] || rm -rf "$d" 2>/dev/null
    done
    exit 0 ;;

  SubagentStart)
    [ -n "$(printf '%s' "$INPUT" | jq -r '.prompt_id // empty' 2>/dev/null)" ] && exit 0
    id=$(printf '%s' "$INPUT" | jq -r '.agent_id // empty' 2>/dev/null)
    case "$id" in ''|*/*|.*) exit 0 ;; esac
    i=0; while [ ! -f "$DIR/decision" ] && [ "$i" -lt "$WAIT" ]; do sleep 1; i=$((i + 1)); done
    armed || exit 0
    [ -e "$DIR/released" ] && exit 0
    mkdir -p "$DIR/held" 2>/dev/null || exit 0
    printf '%s\n' "$(printf '%s' "$INPUT" | jq -r '.agent_type // "agent"' 2>/dev/null)" > "$DIR/held/$id" 2>/dev/null || exit 0
    trap 'rm -f "$DIR/held/$id"; exit 0' TERM INT HUP
    start=$(date +%s)
    while [ ! -e "$DIR/released" ] && [ -d "$DIR" ] && [ $(( $(date +%s) - start )) -lt "$MAX" ]; do
      sleep "$POLL" & wait $!
    done
    rm -f "$DIR/held/$id"
    exit 0 ;;

  UserPromptSubmit)
    armed || exit 0
    [ -e "$DIR/released" ] && exit 0
    # A completion notice OPENS with the tag (10,670 of 10,670 origin task-notification records, 2026-12-05);
    # a typed prompt may quote it mid-text and is still the operator steering (RH-1).
    printf '%s' "$INPUT" | jq -e '(.prompt // "") | test("^\\s*<task-notification>")' >/dev/null 2>&1 && exit 0
    held=$(cd "$DIR/held" 2>/dev/null && for f in *; do [ -f "$f" ] && printf '%s (%s)\n' "$f" "$(cat "$f")"; done)
    [ -n "$held" ] || exit 0
    : > "$DIR/prompted"
    n=$(printf '%s\n' "$held" | wc -l | tr -d ' ')
    msg="Restart hold (dhx-restart-hold): this session resumed after a long gap, and Claude Code restarted $n background agent(s) from their saved transcripts. They are held before their first model request, so nothing they planned before the gap has run yet:
$(printf '%s\n' "$held" | sed 's/^/- /')
They resume when this turn ends. To cancel one instead, call TaskStop with its id during this turn (its name does not resolve). If the operator's message bears on them, act on it before ending the turn."
    jq -cn --arg m "$msg" '{hookSpecificOutput:{hookEventName:"UserPromptSubmit",additionalContext:$m}}'
    exit 0 ;;

  Stop)
    [ -e "$DIR/prompted" ] || exit 0
    [ -e "$DIR/released" ] || : > "$DIR/released"
    exit 0 ;;
esac
exit 0
