#!/usr/bin/env bash
# watch-health-refresh.sh — the single owner of ~/.cache/dhx/dhx-watch-health.json (2026-11-21,
# SessionStart latency brief, operator ruling F3 "Single owner, locked").
#
# The SessionStart dispatcher runs this as its `watch-health` child. It refreshes the upstream-watch
# health verdict that the status line, the operator band (dhx/dhx-watch-digest.sh --json) and the
# cross-repo dashboard read. Before 2026-11-21 the dispatcher ran the computer bare: no timeout, no
# sample, and its shared atomic-write helper used one fixed temp name, so two session starts writing
# at once could publish an empty file.
#
# Contract:
#   - One owner per refresh: a non-blocking flock on <cache>.lock. A start that finds the lock held
#     does nothing and exits 0; the owner's record is what every reader reads. A dead owner's lock
#     is released by the kernel.
#   - The owner runs the computer (cross-repo scripts/watch/dhx-watch-health.cjs) under a timeout
#     into a private candidate file (`--out`). A complete JSON object with schema_version 1 is
#     promoted by rename, with `refresh: "ok"` and `refresh_at`.
#   - On timeout (rc 124/137) or any other failure, the previous verdict stays, keeping its own
#     computed_at, and gains `refresh: "timeout"|"error"` and `refresh_at`; with no previous verdict,
#     a record carrying only schema_version and the refresh state is written. Readers show a non-ok
#     refresh as last-known and degraded. The script then exits non-zero, so the dispatcher's
#     failure surface reports it once.
#   - Every write is temp-in-the-same-directory then rename (mode 0644, as before): the cache file is
#     never torn or empty.
#   - Silent on stdout always (SessionStart stdout reaches the model).
#
# Seams (probes): DHX_WATCH_HEALTH_CACHE, DHX_WATCH_HEALTH_COMPUTER, DHX_WATCH_HEALTH_TIMEOUT (s).
# Probe: tests/probes/probe-watch-health-refresh.sh.

set -uo pipefail
CACHE="${DHX_WATCH_HEALTH_CACHE:-$HOME/.cache/dhx/dhx-watch-health.json}"
COMPUTER="${DHX_WATCH_HEALTH_COMPUTER:-$HOME/.claude/dhx-tools/dhx-watch-health.cjs}"
TMO="${DHX_WATCH_HEALTH_TIMEOUT:-5}"
DIR=$(dirname -- "$CACHE")

[ -e "$COMPUTER" ] || exit 0
mkdir -p -- "$DIR" 2>/dev/null || exit 1
{ exec 9>"$CACHE.lock"; } 2>/dev/null || exit 1
flock -n 9 || exit 0

cand=$(mktemp "$CACHE.cand.XXXXXX" 2>/dev/null) || exit 1
next=$(mktemp "$CACHE.next.XXXXXX" 2>/dev/null) || { rm -f -- "$cand"; exit 1; }
trap 'rm -f -- "$cand" "$next"' EXIT
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)

timeout -k 1 "$TMO" node "$COMPUTER" --out "$cand" >/dev/null 2>&1
rc=$?

if [ "$rc" -eq 0 ] && jq -e 'type == "object" and .schema_version == 1' "$cand" >/dev/null 2>&1; then
  jq --arg at "$now" '. + {refresh: "ok", refresh_at: $at}' "$cand" > "$next" 2>/dev/null \
    && [ -s "$next" ] && chmod 644 "$next" && mv -f -- "$next" "$CACHE" && exit 0
  exit 1
fi

case "$rc" in 124|137) state=timeout ;; *) state=error ;; esac
if jq -e 'type == "object" and .schema_version == 1' "$CACHE" >/dev/null 2>&1; then
  jq --arg s "$state" --arg at "$now" '. + {refresh: $s, refresh_at: $at}' "$CACHE" > "$next" 2>/dev/null
else
  jq -n --arg s "$state" --arg at "$now" '{schema_version: 1, refresh: $s, refresh_at: $at}' > "$next" 2>/dev/null
fi
[ -s "$next" ] && chmod 644 "$next" && mv -f -- "$next" "$CACHE"
exit 3
