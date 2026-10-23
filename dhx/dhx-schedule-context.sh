#!/usr/bin/env bash
# dhx-schedule-context.sh — SessionStart child script for the /dhx:schedule context leg.
# Patterns: HP-015
#
# OUTPUT CONTRACT: PLAIN TEXT ONLY, NEVER JSON. This is the one child of
# dhx-plugin/plugins/dhx/hooks/session-start-schedule.sh, which prints what it captures as plain
# session context — a JSON emission would reach the model as a raw object. (It was a child of the
# concatenating session-start.sh dispatcher until 2026-10-06; it moved so the due list rides an
# attachment of its own, HP-080.)
#
# This shim holds NONE of that contract itself. The plain-text rule, the suppression semantics
# (this leg has no per-session window, withholds on startup and clear, and drops the reminder
# leg's seen-marker on resume and compact), the RENDER_MAX_CHARS length bound and every section
# it renders live in the cross-repo renderer it delegates to, dhx-schedule-render.cjs `context`
# mode. Change them there, where they are tested.
#
# Thin parent-called shim: drains the stdin envelope (HP-015 — stdin must be drained to
# avoid SIGPIPE upstream), then delegates. Clean path = EMPTY stdout (zero context tokens).
# NEVER blocks session start.
#
# THE RENDERER'S MODE TOKEN IS `context` — the LEG is named session-start, the argv MODE is not.
# cross-repo's dhx-schedule-render.cjs freezes MODES = ['prompt','context','banner'] and answers any
# other token with exit 0 and no output; its test suite pins `session-start` as exactly such an
# UNKNOWN mode. This shim shipped (7f502e0) invoking `session-start`, copied from a cross-repo
# handoff written before plan 40-04 chose the spelling, so the leg was silently inert — corrected
# 2026-08-22 by the /dhx:test 40 security audit. Until ~/.claude/dhx-tools/dhx-schedule-render.cjs
# is provisioned (cross-repo's install-dhx-tools.sh from the primary, post-merge) the guard below
# still returns silently — that absence is designed; a wrong mode token is not.
#
# Suppression: DHX_SKIP_SCHEDULE_CONTEXT=1
# Source-of-truth: ~/repos/hooks/dhx/dhx-schedule-context.sh
# Symlinked to:    ~/.claude/hooks/dhx-schedule-context.sh
set -uo pipefail

if [ "${DHX_SKIP_SCHEDULE_CONTEXT:-0}" = "1" ]; then
  exit 0
fi

INPUT=$(cat 2>/dev/null || true)

SESSION_ID=""
SOURCE=""
CWD=""
if command -v jq >/dev/null 2>&1 && [ -n "$INPUT" ]; then
  SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)
  SOURCE=$(printf '%s' "$INPUT" | jq -r '.source // empty' 2>/dev/null)
  # The session's cwd (HP-015), from which the renderer judges the session's repository.
  CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)
fi
# The SessionStart `source` (startup | resume | clear | compact). The renderer withholds the due
# list on `startup` and `clear` — the prompt leg's first prompt reaches the model in the same first
# request (cross-repo converged spec § Delivery dedupe across the two legs). Lowercase letters only
# or nothing: an empty or odd value makes the renderer render, which is the fail-open floor.
case "$SOURCE" in *[!a-z]*) SOURCE="" ;; esac

# ONE CACHE-ROOT RULE, shared with cross-repo store.resolveCacheDir (2026-09-25): the schedule
# override, else a root DERIVED INSIDE a hooks-only override, else the live default. Exported
# because the renderer reads it — so without the middle case a run that redirected only
# DHX_HOOKS_CACHE_DIR (the 2026-09-20 `dryrun-xyz` dry run of session-start.sh) put its reference
# beat in the temp root and this child's record in the LIVE schedule cache, where health
# reported a session that never existed. Parity with the store: probe-schedule-wiring.sh [B17].
if [ -n "${DHX_SCHEDULE_CACHE_DIR:-}" ]; then CACHE_DIR="$DHX_SCHEDULE_CACHE_DIR"
elif [ -n "${DHX_HOOKS_CACHE_DIR:-}" ]; then CACHE_DIR="$DHX_HOOKS_CACHE_DIR/.schedule"
else CACHE_DIR="$HOME/.cache/dhx/schedule"; fi
export DHX_SCHEDULE_CACHE_DIR="$CACHE_DIR"

# THE EVENT DIGEST IS FORWARDED BY THE PARENT, NOT RECOMPUTED HERE — and that asymmetry with
# dhx-schedule-prompt.sh is deliberate. The prompt leg's two sides are two INDEPENDENTLY
# REGISTERED hooks, so they genuinely cannot talk and each must hash the payload itself. This
# leg is different: session-start-schedule.sh computes the reference digest and then invokes
# this shim as its own CHILD, in the same process, so the value is already in hand and parent-to-child
# environment is not the forbidden inter-hook channel. Recomputing it here would buy nothing
# and would add a second canonicalisation that could drift from the first.
#
# VALIDATED, NEVER TRUSTED: the parent is the only expected source, but this reads an
# environment variable, so anything could set it. Only a 16-char lowercase-hex digest is
# forwarded; anything else becomes empty, and the renderer then writes NO record (cross-repo
# render.cjs "NO DIGEST, NO RECORD", 2026-10-08 — it once recorded a null digest here).
EVENT_HASH="${DHX_SCHEDULE_EVENT_HASH:-}"
if [ "${#EVENT_HASH}" -ne 16 ] || [ -n "${EVENT_HASH//[0-9a-f]/}" ]; then
  EVENT_HASH=""
fi

# THE SESSION KEY IS FORWARDED FOR THE SAME REASON AND ON THE SAME TERMS (2026-09-03), but it
# matters more than the digest does. The health classifier groups the reference and schedule
# trees per session by DIRECTORY key, so a beat written under any other key is not a weaker
# match — it is a SECOND fault: the reference session stays DEAD and this one surfaces as
# MISSING-REFERENCE. Deriving it here is not sufficient, and that is measured, not theoretical:
# `SESSION_ID` above is empty whenever this copy of the envelope is empty, unparseable, or `jq`
# is absent, and on 2026-09-03 an empty id made the renderer print the full due block and write
# no record at all. Same validation contract as the digest — 16 lowercase hex or nothing —
# because this too is an environment variable that anything could set, and here a forged value
# would choose a whole session DIRECTORY rather than one filename. Empty is the safe floor: the
# renderer falls back to its own stdin derivation, and if that is also empty it stays SILENT
# rather than deliver context no health verb can account for.
SESSION_KEY="${DHX_SCHEDULE_SESSION_KEY:-}"
if [ "${#SESSION_KEY}" -ne 16 ] || [ -n "${SESSION_KEY//[0-9a-f]/}" ]; then
  SESSION_KEY=""
fi

RENDERER="${DHX_SCHEDULE_RENDERER:-$HOME/.claude/dhx-tools/dhx-schedule-render.cjs}"
# Graceful no-op when the symlink is not provisioned yet (the dispatcher's own dhx-tools
# guard shape). A bare `node <absent-path>` would exit non-zero and print to stderr.
[ -e "$RENDERER" ] || exit 0
command -v node >/dev/null 2>&1 || exit 0

# The hook-origin marker, on the same terms as dhx-schedule-prompt.sh (2026-10-08): the renderer
# writes a health record only when it is set. Parity: probe-schedule-wiring.sh [B21].
# `--cwd` goes on EVERY call, the empty string included, exactly as the prompt shim sends it (cross-repo
# 45.1 D-02, D-51): the flag's presence scopes the list to the session's repository, and an empty or
# unresolvable value fails closed to the count line plus `session repo unknown`, where an absent flag
# would list every repository's items. Parity: probe-schedule-wiring.sh [B23].
DHX_SCHEDULE_HOOK_ORIGIN=1 node "$RENDERER" context --session-id "$SESSION_ID" --event-hash "$EVENT_HASH" --session-key "$SESSION_KEY" --source "$SOURCE" --cwd "$CWD" 2>/dev/null </dev/null || true
exit 0
