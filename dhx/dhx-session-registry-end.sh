#!/usr/bin/env bash
# dhx-session-registry-end.sh — SessionEnd hook
# Patterns: HP-042 (SessionEnd fires + provides session_id + is plugin-hostable), HP-017 (plugin manifest), HP-079 (CC neither waits on nor kills a hook's setsid-detached child)
#
# Appends one `end` row to the shared session registry on session exit. A crash
# (kill -9 / power loss) kills the process before SessionEnd fires, so a crashed
# session leaves a `start` with no matching `end`. An `end` row is a SOFT last-seen
# hint only (HP-042): the reader decides liveness from a live PID, never from end rows,
# and one id can collect several ends.
#
# Durability: O_APPEND, then a DETACHED fdatasync (operator ruling 2026-10-05, docs/decisions.md
# "Registry producers: a detached fdatasync after each append"; it supersedes the 2026-10-02
# no-fsync ruling). When a WSL2 distro powers off, every live session ends at once and this
# hook writes their end rows in the last seconds before the VM goes; rows still in the page
# cache keep their size and lose their data, leaving NUL bytes (14 such rows on 2026-10-02).
# A host-crash canary lost 28 rows to plain append and 0 with fdatasync (HP-042).
# `setsid -f sync -d` narrows the window to the sync's own few ms WITHOUT the hook waiting:
# the sync runs in its own session with every fd on /dev/null, so a sync stuck in D state
# (2026-05-25, ~/repos/cross-repo/docs/git/precommit-fd-leak-via-d-state-sync.md) holds no
# pipe, and CC neither waits on nor kills it (HP-079). Measured: +0.8 ms median; 8 ms with
# a sync that never returns. Best effort, not a guarantee: the sync stays in CC's cgroup, so
# a stop can still kill it before it starts. Off switch, effective on the next append in
# every running session: `touch ~/.claude/dhx-registry-skip-sync` (or
# DHX_REGISTRY_SKIP_SYNC=1 in a new session's env). The readers tolerate NUL runs either way.
#
# Contract: ~/repos/cross-repo/.planning/backlog/2026-06-08-alive-session-recovery-registry.md
# Registry path is LITERAL $HOME/.claude (see dhx-session-registry-start.sh header
# for the per-instance-fragmentation rationale).
#
# Row (3-field TSV — end rows need only ts,end,uuid per contract; the consumer
# keys the reduce on uuid, so the trailing instance/slug/repo/tmux fields are
# intentionally omitted, not empty-padded):
#   <iso_ts>\tend\t<uuid>
#
# Fail-open: SessionEnd cannot block termination (confirmed against the live hooks
# doc, 2026-06-08); any error => exit 0 silently. Fires on every end `reason`
# (clear|resume|logout|prompt_input_exit|bypass_permissions_disabled|other) — the
# manifest registers it with no matcher so all reasons record an end.
#
#
# The end `reason` is deliberately NOT recorded. A temporary sidecar measured it
# 2026-09-18..10-02 and was retired once its answer landed in HP-042
# (docs/hook-patterns.md, the reason->continuation amendment). `reason` is
# annotation-grade, never gate-grade: no filter or destructive action may be
# gated on it, and a SessionEnd hook may record but must not destroy.
set -uo pipefail

REGISTRY="$HOME/.claude/dhx-session-registry.tsv"

INPUT=$(cat)

# Silent exit on unparseable JSON.
echo "$INPUT" | jq -e . >/dev/null 2>&1 || exit 0

UUID=$(echo "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)
TRANSCRIPT=$(echo "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null)
if [ -z "$UUID" ] && [ -n "$TRANSCRIPT" ]; then
  UUID=$(basename "$TRANSCRIPT" .jsonl)
fi
[ -n "$UUID" ] || exit 0

TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)

printf '%s\t%s\t%s\n' "$TS" end "$UUID" >> "$REGISTRY" || exit 0

# Durability: a DETACHED fdatasync after the append (see the header). It runs only after a
# successful append, and the hook never waits on it.
if [ "${DHX_REGISTRY_SKIP_SYNC:-0}" != 1 ] && [ ! -e "$HOME/.claude/dhx-registry-skip-sync" ]; then
  setsid -f sync -d "$REGISTRY" </dev/null >/dev/null 2>&1
fi

exit 0
