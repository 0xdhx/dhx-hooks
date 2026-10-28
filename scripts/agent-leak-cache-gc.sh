#!/usr/bin/env bash
# scripts/agent-leak-cache-gc.sh — janitor for the residue the agent-leak snapshot, check and
# relay leave under ~/.cache/dhx/agent-leak-*.
# Patterns: HP-043 (pid-file sessionId/procStart), HP-072 (transcript mtime runs late)
#
# WHY THIS EXISTS. Since identity pairing (2026-10-27) and the parent relay (2026-10-28),
# consumption no longer bounds the cache: a schema-v1 record is never claimed, a v2 record whose
# agent never reaches a final stop is never claimed, a `.claimed.<pid>` survives a crashed
# claimer, and a verdict `.txt` stays pending forever once its session ends. Nothing removed any
# of them. `.planning/backlog/shipped/2026-05-08-stale-agent-leak-cache-cleanup.md`; the design
# was settled at a 2026-10-28 steer (docs/decisions.md row of that date; evidence
# reports/2026-10-28-presteer-agent-leak-gc-evidence/).
#
# WHO RUNS IT. The SessionStart dispatcher, as a `_dhx_child` under `timeout`, from the deployed
# copy of main. By hand: `bash scripts/agent-leak-cache-gc.sh --dry-run` lists every session's
# verdict and every action it would take, and writes nothing (not even the sweep stamp).
#
# CADENCE (operator choice "Lock pass + 6-hour sweep").
#   - Every run, under the sweep lock: reclaim relay lock dirs (`<verdict>.lock`) whose mtime is
#     over 1 hour old. Safe without an owner record: the relay's manifest entries set no timeout,
#     so CC cancels it at the 600 s command-hook default; a relay cannot take a lock that still
#     exists (its `mkdir` fails); and only the sweep-lock holder removes one.
#   - The full sweep, only when the last COMPLETED sweep is 6+ hours old and no failure was
#     recorded in the last hour. The completion stamp is re-read after the lock is taken and
#     written atomically (temp + rename) only after a complete sweep; a failed or out-of-time
#     sweep records the failure instead, so it is retried, never hidden for 6 hours.
#   - The sweep lock is `flock -n`: a concurrent session start skips instead of waiting.
#   - State lives under ${DHX_HOOKS_CACHE_DIR:-~/.cache/dhx/hooks}/agent-leak-gc/, outside the
#     agent-leak-* names this script reads, ages and removes.
#
# LIVENESS (operator choice "Owner, then activity, 30-day unknown"). A session is LIVE if:
#   1. OWNER — checked first, before any session is judged: some <config-root>/sessions/<pid>.json
#      (CC writes one per process) has `sessionId` == the session and `procStart` == field 22 of
#      /proc/<pid>/stat (the guard against pid-file linger and pid reuse — the same anchor as
#      skills scripts/dhx-history/enumerate-live-sessions.sh). An idle terminal open for weeks
#      is live by this rule; or
#   2. ACTIVITY — the newest mtime over its main transcript <projects>/*/<sid>.jsonl, its
#      subagent transcripts <projects>/*/<sid>/subagents/*.jsonl (every projects root, symlinks
#      deduped) and its own agent-leak files is under 7 days. A transcript's mtime only runs LATE
#      (HP-072: untimestamped metadata appends), which errs toward live. Retirement bookkeeping
#      (`.abandoned` and its kept `.attempts`) is not activity.
#   A session no transcript names (a cwd-hash id, a `probe-<pid>` tag) is judged on its own files
#   with a 30-day floor. If a pid-file dir or a projects root cannot be read, every session is
#   UNKNOWN and nothing of any session is touched (locks excepted).
#   Retained risk: after /clear a pid-file keeps the pre-clear id (CC #53037), so a new id idle
#   over 7 days reads as gone; its pending verdicts are retired, not deleted (below).
#
# PER CLASS, for a session judged gone (operator choice "Retire, relay restores"):
#   - record pairs `agent-leak-<sid>-<ns>.{pre,meta.json,meta.json.claimed.*,meta.json.tmp}`:
#     claimed first by renaming the sidecar (the check's own D-08 move; a lost rename means a
#     consumer has it, so the group is skipped), then removed as one group — a `.claimed.*`
#     alone is never removed, which would orphan its kept `.pre`;
#   - verdict groups `agent-leak-verdict-<sid>-<sha16>.*`: under the relay's own per-verdict
#     `mkdir` lock (held → skipped this sweep). A pending `.txt` becomes `.abandoned`, its
#     `.attempts` kept beside it; both go 7 days after the rename (ctime, which a rename sets).
#     `.confirmed`, `.undelivered` and crashed `.tmp.*` go. dhx-agent-leak-relay.sh renames a
#     session's `.abandoned` back to `.txt` the next time that session runs.
#   Live and unknown sessions are never touched. Names this script cannot parse are left alone.
#
# OUTPUT. Silent on every normal path (stdout reaches the dispatcher's context). --dry-run prints
# a report. Exit 0 always, except a usage error (2): the dispatcher surfaces a child's non-zero
# exit once, and an unwritable cache is not a fault worth that line.
#
# TEST SEAMS (default-preserving; production sets none):
#   DHX_AGENT_LEAK_MAILBOX_DIR   cache dir (shared with the check and relay; default ~/.cache/dhx)
#   DHX_HOOKS_CACHE_DIR          parent of the state dir (shared with the dispatcher)
#   DHX_AGENT_LEAK_GC_CONFIG_ROOTS  colon-separated CC config roots (default: ~/.claude,
#                                ~/.ccs/instances/*, $CLAUDE_CONFIG_DIR)
#   DHX_AGENT_LEAK_GC_PROC       /proc replacement (fixture <dir>/<pid>/stat)
#   DHX_AGENT_LEAK_GC_NOW        epoch seconds used as "now" (ctime cannot be backdated)
#   DHX_AGENT_LEAK_GC_DEADLINE_MS  sweep budget (default 2000)

set -uo pipefail

DRY=0
case "${1:-}" in
  '') ;;
  --dry-run) DRY=1 ;;
  *) echo "usage: agent-leak-cache-gc.sh [--dry-run]" >&2; exit 2 ;;
esac

CACHE="${DHX_AGENT_LEAK_MAILBOX_DIR:-$HOME/.cache/dhx}"
STATE="${DHX_HOOKS_CACHE_DIR:-$HOME/.cache/dhx/hooks}/agent-leak-gc"
PROC="${DHX_AGENT_LEAK_GC_PROC:-/proc}"
NOW="${DHX_AGENT_LEAK_GC_NOW:-$(date +%s)}"
DEADLINE_MS="${DHX_AGENT_LEAK_GC_DEADLINE_MS:-2000}"
LOCK_FLOOR=3600            # 1 h: past CC's 600 s command-hook default
SWEEP_EVERY=21600          # 6 h between completed sweeps
RETRY_AFTER=3600           # 1 h after a recorded failure
LIVE_WINDOW=604800         # 7 d of activity keeps a session live
UNNAMED_WINDOW=2592000     # 30 d for an id no transcript names
ABANDONED_KEEP=604800      # 7 d after retirement

[[ "$NOW" =~ ^[0-9]+$ && "$DEADLINE_MS" =~ ^[0-9]+$ ]] || exit 0
[[ -d "$CACHE" ]] || exit 0
command -v flock >/dev/null 2>&1 || exit 0
command -v jq >/dev/null 2>&1 || exit 0

say() { (( DRY )) && printf '%s\n' "$*"; return 0; }
mtime() { stat -c %Y -- "$1" 2>/dev/null; }
ctime() { stat -c %Z -- "$1" 2>/dev/null; }
now_ms() { local t=${EPOCHREALTIME/,/.}; printf '%s' "$(( ${t%.*} * 1000 + 10#${t#*.} / 1000 ))"; }

if (( DRY )); then
  LOCKFD_PATH=/dev/null
else
  mkdir -p "$STATE" 2>/dev/null || exit 0
  LOCKFD_PATH="$STATE/sweep.lock"
fi
exec 9>>"$LOCKFD_PATH" 2>/dev/null || exit 0
(( DRY )) || flock -n 9 || exit 0

shopt -s nullglob

# --- lock pass: every run --------------------------------------------------------------------
for lock in "$CACHE"/agent-leak-verdict-*.lock; do
  [[ -d "$lock" ]] || continue
  m=$(mtime "$lock") || continue
  (( NOW - m > LOCK_FLOOR )) || continue
  say "lock      reclaim ${lock##*/}"
  (( DRY )) || rmdir -- "$lock" 2>/dev/null
done

# --- is a full sweep due? ----------------------------------------------------------------------
if (( ! DRY )); then
  last_ok=$(cat "$STATE/last-complete" 2>/dev/null); [[ "$last_ok" =~ ^[0-9]+$ ]] || last_ok=0
  last_fail=$(cut -d' ' -f1 "$STATE/last-failure" 2>/dev/null); [[ "$last_fail" =~ ^[0-9]+$ ]] || last_fail=0
  (( NOW - last_ok >= SWEEP_EVERY )) || exit 0
  (( last_fail > last_ok && NOW - last_fail < RETRY_AFTER )) && exit 0
fi
START_MS=$(now_ms)

fail() {   # <reason> — record, never stamp
  say "sweep     INCOMPLETE: $1"
  (( DRY )) && return 0
  printf '%s %s\n' "$NOW" "$1" > "$STATE/last-failure.tmp" 2>/dev/null && mv -f "$STATE/last-failure.tmp" "$STATE/last-failure" 2>/dev/null
  return 0
}

# --- config roots: pid-file dirs and deduped projects roots ------------------------------------
ROOTS=()
if [[ -n "${DHX_AGENT_LEAK_GC_CONFIG_ROOTS:-}" ]]; then
  IFS=: read -r -a ROOTS <<<"$DHX_AGENT_LEAK_GC_CONFIG_ROOTS"
else
  ROOTS=("$HOME/.claude" "$HOME"/.ccs/instances/*)
  [[ -n "${CLAUDE_CONFIG_DIR:-}" ]] && ROOTS+=("$CLAUDE_CONFIG_DIR")
fi
SESS_DIRS=(); PROJ_DIRS=(); SCAN_OK=1
declare -A SEEN=()
for r in "${ROOTS[@]}"; do
  [[ -n "$r" && -d "$r" ]] || continue
  for kind in sessions projects; do
    d="$r/$kind"
    [[ -e "$d" ]] || continue
    if [[ ! -d "$d" || ! -r "$d" || ! -x "$d" ]]; then SCAN_OK=0; continue; fi
    real=$(readlink -f -- "$d" 2>/dev/null) || { SCAN_OK=0; continue; }
    [[ -n "${SEEN[$real]:-}" ]] && continue
    SEEN[$real]=1
    if [[ "$kind" == sessions ]]; then SESS_DIRS+=("$real"); else PROJ_DIRS+=("$real"); fi
  done
done

# --- index the cache by session ---------------------------------------------------------------
# Record:  agent-leak-<sid>-<ns>.pre | .meta.json | .meta.json.claimed.<x> | .meta.json.tmp
# Verdict: agent-leak-verdict-<sid>-<sha16>.txt|confirmed|undelivered|abandoned|attempts|tmp.<x>
REC_RE='^agent-leak-(.+)-([0-9]{10,})\.(pre|meta\.json|meta\.json\.claimed\..+|meta\.json\.tmp)$'
VER_RE='^agent-leak-verdict-(.+)-([0-9a-f]{16})\.(txt|confirmed|undelivered|abandoned|attempts|tmp\..+)$'
declare -A ACT=() GROUPS_R=() GROUPS_V=()
for f in "$CACHE"/agent-leak-*; do
  [[ -f "$f" ]] || continue
  n=${f##*/}
  if [[ "$n" =~ $VER_RE ]]; then
    sid=${BASH_REMATCH[1]}; key="$CACHE/agent-leak-verdict-$sid-${BASH_REMATCH[2]}"; suf=${BASH_REMATCH[3]}
    GROUPS_V[$key]=$sid
    # Retirement bookkeeping is not activity: an .abandoned and the .attempts kept beside it.
    [[ "$suf" == abandoned ]] && continue
    [[ "$suf" == attempts && -e "$key.abandoned" ]] && continue
  elif [[ "$n" =~ $REC_RE ]]; then
    sid=${BASH_REMATCH[1]}; key="$CACHE/agent-leak-$sid-${BASH_REMATCH[2]}"
    GROUPS_R[$key]=$sid
  else
    say "skip      unparsed $n"
    continue
  fi
  m=$(mtime "$f") || continue
  (( m > ${ACT[$sid]:-0} )) && ACT[$sid]=$m
  [[ -n "${ACT[$sid]+x}" ]] || ACT[$sid]=0
done
for key in "${!GROUPS_V[@]}"; do sid=${GROUPS_V[$key]}; [[ -n "${ACT[$sid]+x}" ]] || ACT[$sid]=0; done

# --- judge each session -------------------------------------------------------------------------
owner_live() {   # <sid> → 0 when a guarded pid-file names it
  local sid=$1 d pf pid ps st
  local -a files
  for d in "${SESS_DIRS[@]}"; do
    files=("$d"/*.json)
    (( ${#files[@]} )) || continue      # never hand grep zero files: it would read stdin
    while IFS= read -r pf; do
      [[ -n "$pf" ]] || continue
      read -r pid ps < <(jq -r --arg s "$sid" 'select(.sessionId == $s) | "\(.pid) \(.procStart)"' "$pf" 2>/dev/null) || continue
      [[ "$pid" =~ ^[0-9]+$ && -n "$ps" ]] || continue
      st=$(cat "$PROC/$pid/stat" 2>/dev/null) || continue
      # field 22 counted after the ")" that closes comm (comm may hold spaces)
      st=${st##*) }
      read -r -a F <<<"$st"
      [[ "${F[19]:-}" == "$ps" ]] && return 0
    done < <(command grep -l -F -- "$sid" "${files[@]}" 2>/dev/null)
  done
  return 1
}
transcript_mtime() {   # <sid> → newest mtime of its transcripts; empty when none exists
  local sid=$1 d f m best=""
  for d in "${PROJ_DIRS[@]}"; do
    for f in "$d"/*/"$sid".jsonl "$d"/*/"$sid"/subagents/*.jsonl; do
      m=$(mtime "$f") || continue
      [[ -z "$best" ]] || (( m > best )) && best=$m
    done
  done
  printf '%s' "$best"
}

declare -A GONE=()
for sid in "${!ACT[@]}"; do
  if (( $(now_ms) - START_MS > DEADLINE_MS )); then fail "deadline ${DEADLINE_MS}ms"; exit 0; fi
  if (( ! SCAN_OK )); then say "session   $sid unknown (a pid-file dir or projects root is unreadable)"; continue; fi
  if owner_live "$sid"; then say "session   $sid live (owner)"; continue; fi
  tm=$(transcript_mtime "$sid"); act=${ACT[$sid]}
  if [[ -n "$tm" ]]; then
    (( tm > act )) && act=$tm
    window=$LIVE_WINDOW
  else
    window=$UNNAMED_WINDOW
  fi
  if (( NOW - act <= window )); then say "session   $sid live (activity $(( (NOW - act) / 3600 )) h ago, window $(( window / 86400 )) d)"; continue; fi
  say "session   $sid gone (no owner, activity $(( (NOW - act) / 86400 )) d ago, window $(( window / 86400 )) d)"
  GONE[$sid]=1
done

# --- act on gone sessions ------------------------------------------------------------------------
for key in "${!GROUPS_R[@]}"; do
  [[ -n "${GONE[${GROUPS_R[$key]}]:-}" ]] || continue
  if (( DRY )); then say "record    remove ${key##*/}.*"; continue; fi
  if [[ -e "$key.meta.json" ]]; then
    mv -- "$key.meta.json" "$key.meta.json.claimed.gc$$" 2>/dev/null || continue   # a consumer has it
  fi
  rm -f -- "$key.pre" "$key.meta.json.tmp" "$key.meta.json.claimed."* 2>/dev/null
done
for key in "${!GROUPS_V[@]}"; do
  [[ -n "${GONE[${GROUPS_V[$key]}]:-}" ]] || continue
  if (( DRY )); then
    [[ -e "$key.txt" ]] && say "verdict   retire ${key##*/}.txt → .abandoned"
    [[ -e "$key.abandoned" ]] && (( NOW - $(ctime "$key.abandoned") > ABANDONED_KEEP )) && say "verdict   remove ${key##*/}.abandoned (retired over 7 d)"
    continue
  fi
  mkdir -- "$key.lock" 2>/dev/null || continue          # the relay holds it: next sweep
  if [[ -e "$key.txt" ]]; then
    mv -f -- "$key.txt" "$key.abandoned" 2>/dev/null
  elif [[ -e "$key.abandoned" ]]; then
    c=$(ctime "$key.abandoned") && (( NOW - c > ABANDONED_KEEP )) && rm -f -- "$key.abandoned" 2>/dev/null
  fi
  rm -f -- "$key.confirmed" "$key.undelivered" "$key.tmp."* 2>/dev/null
  [[ -e "$key.txt" || -e "$key.abandoned" ]] || rm -f -- "$key.attempts" 2>/dev/null
  rmdir -- "$key.lock" 2>/dev/null
done

if (( $(now_ms) - START_MS > DEADLINE_MS )); then fail "deadline ${DEADLINE_MS}ms"; exit 0; fi
(( DRY )) && { say "sweep     complete (dry run: nothing written)"; exit 0; }
printf '%s\n' "$NOW" > "$STATE/last-complete.tmp" 2>/dev/null && mv -f "$STATE/last-complete.tmp" "$STATE/last-complete" 2>/dev/null
rm -f -- "$STATE/last-failure" 2>/dev/null
exit 0
