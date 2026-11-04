#!/usr/bin/env bash
# dhx-read-dedup-compact-marker.sh — PreCompact + PostCompact companion to dhx-read-dedup.sh (log-only)
# Patterns: HP-017, HP-022, HP-023, HP-104
#
# WHAT: the compaction signal the read-dedup measurement was missing (issue #3 of the 2026-06-25
# council, brief 2026-05-24-read-once-content-dedup-restoration §0). dhx-read-dedup.sh is compaction-
# blind — its 1200s wall-clock TTL ≠ context residency, so it can't tell a genuinely still-in-context
# redundant re-read from a necessary post-compaction reload. This hook records WHEN a compaction
# happened, per session, so read-dedup can log `compaction_since_prior` and the Phase-2a check-in can
# confirm (not just hypothesize) which strict re-reads were redundant-in-context.
#
# HOW: registered on BOTH PreCompact (HP-022) and PostCompact (HP-023). Each run appends one
# {ts,trigger,event} line to the per-session compaction log in the read-dedup STATE dir; `event` is
# "pre" | "post" from the payload's hook_event_name ("unknown" when absent), `trigger` (manual|auto)
# defaults to "unknown". WHY BOTH (HP-104, 2026-11-04): PreCompact fires when a summary STARTS. On the
# auto path CC precomputes the summary in the background and swaps it in minutes later (fast
# `compact_boundary`, compactMetadata.precomputed:true) — or discards it, leaving a "pre" line for a
# compaction that never landed. A Read between start and swap made the strict `prior_ts < mts` reader
# miss the compaction: 8 of the 12 misses in the 2026-11-03 join. PostCompact fires at the swap, so its
# "post" line lands after any read that preceded the swap. Both are kept because PostCompact's own
# reliability is unmeasured (six landed compactions had no PostCompact log row): readers stay
# unchanged and treat every line alike; the tag lets a later change prefer "post" once the re-join
# measures it (backlog brief 2026-11-03-read-dedup-compaction-marker-misses-auto-compactions).
# A missing line is still not proof of no compaction: read-dedup's deny also checks the agent's own
# transcript (docs/decisions.md 2026-11-03 Guard-2 witness row).
: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-11-04-presteer-read-dedup-marker-landing-evidence/presteer-release-1.json
PRESTEER_EVIDENCE
#
# CONTRACT (cross-process INVARIANT with dhx-read-dedup.sh): both derive the marker path identically —
#   ${DHX_READ_DEDUP_STATE_DIR:-~/.cache/dhx}/read-dedup/compaction/<session_id>.jsonl
# and both honor DHX_READ_DEDUP_STATE_DIR for fixture injection. probe-read-dedup.sh V-COMPACT-* asserts
# the writer here lands a marker the reader there consumes for `compaction_since_prior`.
# SECOND CONSUMER (XR-43 D-17): cross-repo scripts/triggers/triggers-daemon.cjs (via triggers-dedupe.cjs)
# reads this marker to reset first-touch dedupe and per-session caps on compaction — do not remove this
# writer with read-dedup (docs/decisions.md 2026-10-14 row).
#
# LOG-ONLY: no stdout, and it MUST stay that way — a PreCompact hook's plain stdout is appended to the
# compaction summariser prompt as instructions (HP-067; a `hookSpecificOutput` payload has no channel here).
# Always exit 0: an exit 2 BLOCKS the compaction, and a marker-write failure must never break /compact.
# RETENTION: dhx-read-dedup.sh's hourly housekeeping keeps these files 30 days (not the 1-day reap of
# its other state) through the brief's re-join, which then decides the standing policy.
#
# Fires: PreCompact + PostCompact (both matcher-less). Registered in dhx-plugin/plugins/dhx/hooks/hooks.json — needs a
# session restart / /reload-plugins to take effect (HP-022 registration timing; manifest is NOT hot-
# reloaded mid-session). No config/settings.json drift-sync (manifest is version-controlled inherently).

set -uo pipefail   # NOT -e; a hook error must never break the compaction.

[ "${DHX_READ_DEDUP_DISABLED:-0}" = "1" ] && exit 0

command -v jq >/dev/null 2>&1 || exit 0
INPUT=$(cat)

# One field per line (IFS= read keeps empty fields as empty lines) — session_id, trigger, event name.
{
  IFS= read -r SESSION_ID
  IFS= read -r TRIGGER
  IFS= read -r HOOK_EVENT
} < <(
  printf '%s' "$INPUT" | jq -r '.session_id // "", (.trigger // "unknown"), (.hook_event_name // "")' 2>/dev/null
)

# D-11: session_id is an untrusted filename component. Reject-and-disable (NOT sanitize) if empty /
# path-separator / `..` — never write outside the cache dir or collide IDs. (Mirrors dhx-read-dedup.sh.)
[ -z "${SESSION_ID:-}" ] && exit 0
case "$SESSION_ID" in
  */*|*'\'*|*..*) exit 0 ;;
esac

# Normalize trigger to the known set; anything else → "unknown" (defensive — see header).
case "${TRIGGER:-}" in
  manual|auto) ;;
  *) TRIGGER="unknown" ;;
esac
# Which side of the compaction this line marks: "pre" = summary started, "post" = context swapped (HP-104).
case "${HOOK_EVENT:-}" in
  PreCompact)  EVENT="pre" ;;
  PostCompact) EVENT="post" ;;
  *)           EVENT="unknown" ;;
esac

CACHE_ROOT="${DHX_READ_DEDUP_STATE_DIR:-${HOME}/.cache/dhx}"
COMPACT_DIR="${CACHE_ROOT}/read-dedup/compaction"
COMPACT_FILE="${COMPACT_DIR}/${SESSION_ID}.jsonl"
mkdir -p "$COMPACT_DIR" 2>/dev/null || exit 0

NOW=$(date +%s)

# WR-01: jq escapes the trigger; atomic O_APPEND write (< PIPE_BUF, single logical writer per session).
# `ts` stays first and numeric: triggers-dedupe.cjs lastCompactionTs() reads only the last line's `ts`.
jq -cn --argjson ts "$NOW" --arg trigger "$TRIGGER" --arg event "$EVENT" \
   '{ts:$ts,trigger:$trigger,event:$event}' >> "$COMPACT_FILE" 2>/dev/null || true

exit 0
