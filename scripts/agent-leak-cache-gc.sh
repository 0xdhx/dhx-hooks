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
#     exists (its `mkdir` fails); and only the sweep-lock holder removes one. A due run does this
#     after its reads return, so a run killed before then has acted on nothing; a run with no
#     sweep due does it and exits.
#   - The full sweep, only when the last COMPLETED sweep is 6+ hours old and no failure was
#     recorded in the last hour. The completion stamp is re-read after the lock is taken and
#     written atomically (temp + rename) only after a complete sweep; a failed or out-of-time
#     sweep records the failure instead, so it is retried, never hidden for 6 hours.
#   - The sweep lock is `flock -n`: a concurrent session start skips instead of waiting.
#   - State lives under ${DHX_HOOKS_CACHE_DIR:-~/.cache/dhx/hooks}/agent-leak-gc/, outside the
#     agent-leak-* names this script reads, ages and removes.
#
# COST (2026-11-05, operator choice "Prune, batch, fair resume"). Host contention multiplies every
# process start, so a sweep's wall time follows its spawn count, not its work. Keep the sweep's
# spawns constant in the session count: judging reads with one grep and one stat, the sweep's
# bookkeeping with builtins, and spawn per group only to act.
#
# BUDGET. A wall budget, checked before each group acted on after the first (an admitted group
# finishes) and once more before stamping, so an overrun has acted on what it reached and never
# stamps. Budget 0 admits nothing. `visited` in the state dir lists the groups this unfinished
# pass attempted: the next run takes the others first, so an overrun repeated on eligible retries
# empties a set of gone sessions. It orders work and authorizes nothing: every run re-judges. It
# holds for retries that reach the action phase; setup alone can outlast the dispatcher's 5 s
# kill, and a lock-held group runs behind newer ones (docs/decisions.md 2026-11-05 row).
#
# UNRESOLVED STAMP. On a run with a sweep due, `first-unresolved` is written under the lock when
# none stands, before any read of the cache's contents, pid-files or transcripts, relay locks
# included: only state files come first, so a run killed on any of those reads leaves one. It is
# kept across retries and removed after a completed sweep. A run with no sweep due never writes
# one. dhx/statusline-wrapper.js reads it on each refresh and shows `⚠ leak-gc:stale <N>d` once it
# is 24 h old and newer than `last-complete`. Its absence is not proof of health.
# `sweeps.log` holds one `<epoch> <ms> <complete|deadline> <sessions> <gone> <acted>` row per
# finished sweep, bounded like the dispatcher's timing logs; a killed sweep gets no row.
#
# LIVENESS (operator choice "Owner, then activity, 30-day unknown"). A session is LIVE if either:
#   1. OWNER — some <config-root>/sessions/<pid>.json (CC writes one per process) has `sessionId`
#      == the session and `procStart` == field 22 of /proc/<pid>/stat (the guard against pid-file
#      linger and pid reuse — the same anchor as skills scripts/dhx-history/enumerate-live-sessions.sh).
#      An idle terminal open for weeks is live by this rule; or
#   2. ACTIVITY — the newest mtime over its main transcript <projects>/*/<sid>.jsonl, its
#      subagent transcripts <projects>/*/<sid>/subagents/*.jsonl (every projects root, symlinks
#      deduped) and its own agent-leak files is under 7 days. A transcript's mtime only runs LATE
#      (HP-072: untimestamped metadata appends), which errs toward live. Retirement bookkeeping
#      (`.abandoned` and its kept `.attempts`) is not activity.
#   A session no transcript names (a cwd-hash id, a `probe-<pid>` tag) is judged on its own files
#   with a 30-day floor. If a pid-file dir or a projects root cannot be read, every session is
#   UNKNOWN and nothing of any session is touched (locks excepted).
#   THE PRUNE. Own files inside 7 days satisfy rule 2 whatever the transcripts say, and the
#   unnamed floor is longer, so such a session is live with neither read. Only the rest are
#   CANDIDATES, read in one pass. INCOMPLETE COVERAGE never reads as gone: a grep status other
#   than 0 or 1 (`wait` can also report a value grep never returned) leaves every candidate it did
#   not name as an owner UNKNOWN, and a file found but not reported by `stat` makes its session
#   UNKNOWN.
#   Retained risk: after /clear a pid-file keeps the pre-clear id (CC #53037), so a new id idle
#   over 7 days reads as gone; its pending verdicts are retired, not deleted (below).
#
# PER CLASS, for a session judged gone (operator choice "Retire, relay restores"):
#   - record pairs `agent-leak-<sid>-<ns>.{pre,meta.json,meta.json.claimed.*,meta.json.tmp}`, with
#     the check's recheck marker `.deferred` (and its `.deferred.tmp.*` / `.deferred.stale.*`):
#     claimed first by renaming the sidecar (the check's own D-08 move; a lost rename means a
#     consumer has it, so the group is skipped), then removed as one group — a `.claimed.*`
#     alone is never removed, which would orphan its kept `.pre`;
#   - verdict groups `agent-leak-verdict-<sid>-<sha16>.*`: under the relay's own per-verdict
#     `mkdir` lock (held → skipped this sweep). A pending `.txt` becomes `.abandoned`, its
#     `.attempts` kept beside it; both go 7 days after the rename (ctime, which a rename sets).
#     `.confirmed`, `.undelivered` and crashed `.tmp.*` go. dhx-agent-leak-relay.sh renames a
#     session's `.abandoned` back to `.txt` the next time that session runs. A group holding only
#     a retained `.abandoned` has nothing due: it is no work, takes no lock and starts no process.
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
#   DHX_AGENT_LEAK_GC_WORK_LIMIT   overrun after this many groups (default 0, none): trips the
#                                budget deterministically mid-sweep

set -uo pipefail
unset CDPATH               # a CDPATH hit makes `cd` print, and stdout reaches the context

DRY=0
case "${1:-}" in
  '') ;;
  --dry-run) DRY=1 ;;
  *) echo "usage: agent-leak-cache-gc.sh [--dry-run]" >&2; exit 2 ;;
esac

CACHE="${DHX_AGENT_LEAK_MAILBOX_DIR:-$HOME/.cache/dhx}"
STATE="${DHX_HOOKS_CACHE_DIR:-$HOME/.cache/dhx/hooks}/agent-leak-gc"
PROC="${DHX_AGENT_LEAK_GC_PROC:-/proc}"
NOW="${DHX_AGENT_LEAK_GC_NOW:-${EPOCHSECONDS:-$(date +%s)}}"
DEADLINE_MS="${DHX_AGENT_LEAK_GC_DEADLINE_MS:-2000}"
WORK_LIMIT="${DHX_AGENT_LEAK_GC_WORK_LIMIT:-0}"
LOCK_FLOOR=3600            # 1 h: past CC's 600 s command-hook default
SWEEP_EVERY=21600          # 6 h between completed sweeps
RETRY_AFTER=3600           # 1 h after a recorded failure
LIVE_WINDOW=604800         # 7 d of activity keeps a session live
UNNAMED_WINDOW=2592000     # 30 d for an id no transcript names
ABANDONED_KEEP=604800      # 7 d after retirement
LOG_MAX=40                 # sweeps.log trims to its last 20 past this (the dispatcher's shape)

[[ "$NOW" =~ ^[0-9]+$ && "$DEADLINE_MS" =~ ^[0-9]+$ && "$WORK_LIMIT" =~ ^[0-9]+$ ]] || exit 0
[[ -d "$CACHE" ]] || exit 0
command -v flock >/dev/null 2>&1 || exit 0
command -v jq >/dev/null 2>&1 || exit 0

say() { (( DRY )) && printf '%s\n' "$*"; return 0; }
clock_ms() { local t=${EPOCHREALTIME/,/.}; MS=$(( ${t%.*} * 1000 + 10#${t#*.} / 1000 )); }
over_budget() { clock_ms; (( MS - START_MS > DEADLINE_MS )); }

if (( DRY )); then
  LOCKFD_PATH=/dev/null
else
  [[ -d "$STATE" ]] || mkdir -p "$STATE" 2>/dev/null || exit 0
  LOCKFD_PATH="$STATE/sweep.lock"
fi
exec 9>>"$LOCKFD_PATH" 2>/dev/null || exit 0
(( DRY )) || flock -n 9 || exit 0

shopt -s nullglob

# --- lock pass: every run --------------------------------------------------------------------
lock_pass() {
  local lock f m
  local -a dirs=() rows=()
  for lock in "$CACHE"/agent-leak-verdict-*.lock; do [[ -d "$lock" ]] && dirs+=("$lock"); done
  (( ${#dirs[@]} )) || return 0
  # One read, finished before the first rmdir: a kill inside it has reclaimed nothing.
  mapfile -d '' -t rows < <(stat --printf='%Y %n\0' -- "${dirs[@]}" 2>/dev/null)
  for lock in "${rows[@]}"; do
    m=${lock%% *}; f=${lock#* }
    (( NOW - m > LOCK_FLOOR )) || continue
    say "lock      reclaim ${f##*/}"
    (( DRY )) || rmdir -- "$f" 2>/dev/null
  done
  return 0
}

# --- is a full sweep due? ----------------------------------------------------------------------
# State files only, down to the stamp: nothing here reads the cache's contents, a pid-file or a
# transcript. The cache dir test above stays where it is on purpose: by default the state dir sits
# under the cache dir, so a path walk that stalled there would stall the stamp's write as well.
DUE=1
if (( ! DRY )); then
  last_ok=""; last_fail=""; unresolved=""
  [[ -f "$STATE/last-complete" ]] && read -r last_ok < "$STATE/last-complete"
  [[ -f "$STATE/last-failure" ]] && read -r last_fail _ < "$STATE/last-failure"
  [[ "$last_ok" =~ ^[0-9]+$ ]] || last_ok=0
  [[ "$last_fail" =~ ^[0-9]+$ ]] || last_fail=0
  (( NOW - last_ok >= SWEEP_EVERY )) || DUE=0
  (( last_fail > last_ok && NOW - last_fail < RETRY_AFTER )) && DUE=0
  if (( DUE )); then
    # A stamp a completed sweep failed to remove reads as resolved, and this replaces it.
    [[ -f "$STATE/first-unresolved" ]] && read -r unresolved < "$STATE/first-unresolved"
    if [[ ! "$unresolved" =~ ^[0-9]+$ ]] || (( unresolved <= last_ok )); then
      printf '%s\n' "$NOW" > "$STATE/first-unresolved" 2>/dev/null
    fi
  fi
fi
(( DUE )) || { lock_pass; exit 0; }
clock_ms; START_MS=$MS

declare -A ACT=() GONE=()
ACTED=0

record_sweep() {   # <complete|deadline> — one bounded row, none on a dry run
  local -a rows
  clock_ms
  printf '%s %s %s %s %s %s\n' "$NOW" "$(( MS - START_MS ))" "$1" "${#ACT[@]}" "${#GONE[@]}" "$ACTED" \
    >> "$STATE/sweeps.log" 2>/dev/null || return 0
  mapfile -t rows < "$STATE/sweeps.log" 2>/dev/null || return 0
  if (( ${#rows[@]} > LOG_MAX )); then
    printf '%s\n' "${rows[@]: -20}" > "$STATE/sweeps.log.tmp" 2>/dev/null \
      && mv -f "$STATE/sweeps.log.tmp" "$STATE/sweeps.log" 2>/dev/null
  fi
  return 0
}
fail() {   # <reason> — record, never stamp
  say "sweep     INCOMPLETE: $1"
  (( DRY )) && return 0
  printf '%s %s\n' "$NOW" "$1" > "$STATE/last-failure.tmp" 2>/dev/null && mv -f "$STATE/last-failure.tmp" "$STATE/last-failure" 2>/dev/null
  record_sweep deadline
  return 0
}

# Budget 0 admits nothing, and a dry run has no budget: it reads, and acts on nothing.
(( DRY || DEADLINE_MS )) || { lock_pass; fail "deadline ${DEADLINE_MS}ms"; exit 0; }

# --- config roots: pid-file dirs and deduped projects roots ------------------------------------
ROOTS=()
if [[ -n "${DHX_AGENT_LEAK_GC_CONFIG_ROOTS:-}" ]]; then
  IFS=: read -r -a ROOTS <<<"$DHX_AGENT_LEAK_GC_CONFIG_ROOTS"
else
  ROOTS=("$HOME/.claude" "$HOME"/.ccs/instances/*)
  [[ -n "${CLAUDE_CONFIG_DIR:-}" ]] && ROOTS+=("$CLAUDE_CONFIG_DIR")
fi
SESS_DIRS=(); PROJ_DIRS=(); SCAN_OK=1; START_DIR=$PWD
declare -A SEEN=()
for r in "${ROOTS[@]}"; do
  [[ -n "$r" && -d "$r" ]] || continue
  for kind in sessions projects; do
    d="$r/$kind"
    [[ -e "$d" ]] || continue
    if [[ ! -d "$d" || ! -r "$d" || ! -x "$d" ]]; then SCAN_OK=0; continue; fi
    # In this shell, not `$(readlink -f)`: a dir per root costs 10 spawns on this host.
    cd -P -- "$d" 2>/dev/null || { SCAN_OK=0; continue; }
    real=$PWD
    cd -- "$START_DIR" 2>/dev/null || cd /
    [[ -n "${SEEN[$real]:-}" ]] && continue
    SEEN[$real]=1
    if [[ "$kind" == sessions ]]; then SESS_DIRS+=("$real"); else PROJ_DIRS+=("$real"); fi
  done
done

# --- index the cache by session ---------------------------------------------------------------
# Record:  agent-leak-<sid>-<ns>.pre | .meta.json | .meta.json.claimed.<x> | .meta.json.tmp
#          | .deferred | .deferred.tmp.<x> | .deferred.stale.<x>   (the check's recheck marker, 2026-12-12)
# Verdict: agent-leak-verdict-<sid>-<sha16>.txt|confirmed|undelivered|abandoned|attempts|tmp.<x>
REC_RE='^agent-leak-(.+)-([0-9]{10,})\.(pre|meta\.json|meta\.json\.claimed\..+|meta\.json\.tmp|deferred|deferred\.tmp\..+|deferred\.stale\..+)$'
VER_RE='^agent-leak-verdict-(.+)-([0-9a-f]{16})\.(txt|confirmed|undelivered|abandoned|attempts|tmp\..+)$'
declare -A GROUPS_R=() GROUPS_V=() FILE_M=() FILE_C=() UNREAD=()
CACHE_FILES=("$CACHE"/agent-leak-*)
if (( ${#CACHE_FILES[@]} )); then
  while IFS=' ' read -r -d '' m c f; do FILE_M[$f]=$m; FILE_C[$f]=$c; done \
    < <(stat --printf='%Y %Z %n\0' -- "${CACHE_FILES[@]}" 2>/dev/null)
fi
for f in "${CACHE_FILES[@]}"; do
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
  m=${FILE_M[$f]:-}
  [[ -n "$m" ]] || { UNREAD[$sid]=1; [[ -n "${ACT[$sid]+x}" ]] || ACT[$sid]=0; continue; }
  (( m > ${ACT[$sid]:-0} )) && ACT[$sid]=$m
  [[ -n "${ACT[$sid]+x}" ]] || ACT[$sid]=0
done
for key in "${!GROUPS_V[@]}"; do sid=${GROUPS_V[$key]}; [[ -n "${ACT[$sid]+x}" ]] || ACT[$sid]=0; done

# --- read what judging needs, once ---------------------------------------------------------------
declare -A CAND=() OWNED=() TM=() PATH_SID=() REPORTED=()
OWNER_READ_OK=1
for sid in "${!ACT[@]}"; do
  act=${ACT[$sid]}
  (( NOW - act <= LIVE_WINDOW )) || CAND[$sid]=1
done
if (( SCAN_OK && ${#CAND[@]} )); then
  printf -v cand_list '%s\n' "${!CAND[@]}"
  cand_list=${cand_list%$'\n'}          # `<<<` adds its own, and an empty -F pattern matches all
  for d in "${SESS_DIRS[@]}"; do
    pid_files=("$d"/*.json)
    (( ${#pid_files[@]} )) || continue  # never hand grep zero files: it would read stdin
    mapfile -t hits < <(command grep -l -F -f - -- "${pid_files[@]}" 2>/dev/null <<<"$cand_list")
    wait $!; rc=$?
    case "$rc" in 0|1) ;; *) OWNER_READ_OK=0 ;; esac
    for pf in "${hits[@]}"; do          # one jq per file: jq stops at the first torn one
      IFS=$'\x1f' read -r sid pid ps < <(jq -r '"\(.sessionId)\u001f\(.pid)\u001f\(.procStart)"' "$pf" 2>/dev/null) || continue
      [[ -n "$sid" && -n "${CAND[$sid]:-}" && "$pid" =~ ^[0-9]+$ && -n "$ps" ]] || continue
      st=""
      { read -r -d '' st < "$PROC/$pid/stat"; } 2>/dev/null
      [[ -n "$st" ]] || continue
      # field 22 counted after the ")" that closes comm (comm may hold spaces)
      st=${st##*) }
      read -r -a F <<<"$st"
      [[ "${F[19]:-}" == "$ps" ]] && OWNED[$sid]=1
    done
  done
  paths=()
  for sid in "${!CAND[@]}"; do
    [[ -n "${OWNED[$sid]:-}" ]] && continue
    for d in "${PROJ_DIRS[@]}"; do
      for f in "$d"/*/"$sid".jsonl "$d"/*/"$sid"/subagents/*.jsonl; do PATH_SID[$f]=$sid; paths+=("$f"); done
    done
  done
  if (( ${#paths[@]} )); then
    while IFS=' ' read -r -d '' m f; do
      REPORTED[$f]=1
      sid=${PATH_SID[$f]:-}; [[ -n "$sid" ]] || continue
      (( m > ${TM[$sid]:-0} )) && TM[$sid]=$m
    done < <(stat --printf='%Y %n\0' -- "${paths[@]}" 2>/dev/null)
    for f in "${paths[@]}"; do [[ -n "${REPORTED[$f]:-}" ]] || UNREAD[${PATH_SID[$f]}]=1; done
  fi
fi

# --- judge each session -------------------------------------------------------------------------
for sid in "${!ACT[@]}"; do
  if (( ! SCAN_OK )); then say "session   $sid unknown (a pid-file dir or projects root is unreadable)"; continue; fi
  act=${ACT[$sid]}
  if [[ -z "${CAND[$sid]:-}" ]]; then say "session   $sid live (own files $(( (NOW - act) / 3600 )) h ago, window $(( LIVE_WINDOW / 86400 )) d)"; continue; fi
  if [[ -n "${OWNED[$sid]:-}" ]]; then say "session   $sid live (owner)"; continue; fi
  if (( ! OWNER_READ_OK )); then say "session   $sid unknown (the pid-file read was incomplete)"; continue; fi
  if [[ -n "${UNREAD[$sid]:-}" ]]; then say "session   $sid unknown (a file was found and not reported)"; continue; fi
  tm=${TM[$sid]:-}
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

lock_pass      # every read has returned: from here a kill can find work done

# --- act on gone sessions ------------------------------------------------------------------------
abandoned_due() {   # <verdict key> → 0 when its .abandoned is past retention
  local c=${FILE_C[$1.abandoned]:-}
  [[ -n "$c" ]] && (( NOW - c > ABANDONED_KEEP ))
}
verdict_has_work() {   # <verdict key> → 1 for a group that only waits out its retention
  local key=$1 t
  [[ -e "$key.txt" || -e "$key.confirmed" || -e "$key.undelivered" ]] && return 0
  for t in "$key.tmp."*; do return 0; done
  if [[ -e "$key.abandoned" ]]; then abandoned_due "$key"; return; fi
  [[ -e "$key.attempts" ]]
}
act_record() {
  local key=$1
  if [[ -e "$key.meta.json" ]]; then
    mv -- "$key.meta.json" "$key.meta.json.claimed.gc$$" 2>/dev/null || return 0   # a consumer has it
  fi
  rm -f -- "$key.pre" "$key.meta.json.tmp" "$key.meta.json.claimed."* "$key.deferred" "$key.deferred."* 2>/dev/null
}
act_verdict() {
  local key=$1
  mkdir -- "$key.lock" 2>/dev/null || return 0          # the relay holds it: next sweep
  if [[ -e "$key.txt" ]]; then
    mv -f -- "$key.txt" "$key.abandoned" 2>/dev/null
  elif abandoned_due "$key"; then
    rm -f -- "$key.abandoned" 2>/dev/null
  fi
  rm -f -- "$key.confirmed" "$key.undelivered" "$key.tmp."* 2>/dev/null
  [[ -e "$key.txt" || -e "$key.abandoned" ]] || rm -f -- "$key.attempts" 2>/dev/null
  rmdir -- "$key.lock" 2>/dev/null
}

WORK=()
for key in "${!GROUPS_R[@]}"; do
  [[ -n "${GONE[${GROUPS_R[$key]}]:-}" ]] || continue
  if (( DRY )); then say "record    remove ${key##*/}.*"; continue; fi
  WORK+=("$key")
done
for key in "${!GROUPS_V[@]}"; do
  [[ -n "${GONE[${GROUPS_V[$key]}]:-}" ]] || continue
  if (( DRY )); then
    [[ -e "$key.txt" ]] && say "verdict   retire ${key##*/}.txt → .abandoned"
    [[ ! -e "$key.txt" ]] && abandoned_due "$key" && say "verdict   remove ${key##*/}.abandoned (retired over 7 d)"
    continue
  fi
  verdict_has_work "$key" && WORK+=("$key")
done

if (( ${#WORK[@]} )); then
  declare -A VISITED=()
  if [[ -f "$STATE/visited" ]]; then
    while IFS= read -r key || [[ -n "$key" ]]; do VISITED[$key]=1; done < "$STATE/visited"
  fi
  FRESH=(); AGAIN=()
  for key in "${WORK[@]}"; do
    if [[ -n "${VISITED[$key]:-}" ]]; then AGAIN+=("$key"); else FRESH+=("$key"); fi
  done
  if (( ! ${#FRESH[@]} )); then      # every group had its turn: the next pass starts over
    : > "$STATE/visited" 2>/dev/null
    VISITED=()
  fi
  for key in "${FRESH[@]}" "${AGAIN[@]}"; do
    if (( ACTED )) && { (( WORK_LIMIT && ACTED >= WORK_LIMIT )) || over_budget; }; then
      fail "deadline ${DEADLINE_MS}ms"; exit 0
    fi
    if [[ -n "${GROUPS_R[$key]:-}" ]]; then act_record "$key"; else act_verdict "$key"; fi
    ACTED=$(( ACTED + 1 ))
    # After the attempt, so a kill re-serves the group it interrupted. A torn line matches no
    # key and reads as not visited, the same direction.
    [[ -n "${VISITED[$key]:-}" ]] || printf '%s\n' "$key" >> "$STATE/visited" 2>/dev/null
  done
fi

(( DRY )) && { say "sweep     complete (dry run: nothing written)"; exit 0; }
over_budget && { fail "deadline ${DEADLINE_MS}ms"; exit 0; }
printf '%s\n' "$NOW" > "$STATE/last-complete.tmp" 2>/dev/null && mv -f "$STATE/last-complete.tmp" "$STATE/last-complete" 2>/dev/null
rm -f -- "$STATE/last-failure" "$STATE/visited" "$STATE/first-unresolved" 2>/dev/null
record_sweep complete
exit 0
