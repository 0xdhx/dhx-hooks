#!/usr/bin/env bash
# dhx-cc-wording-banner.sh — SessionStart operator banner for the leak check's Claude Code drift pin.
# Patterns: HP-009, HP-015
#
# Runs scripts/verify-cc-leak-check-wording.sh --banner on the build this session runs and, when the
# build no longer matches config/cc-leak-check-wording.txt, emits {"systemMessage": "..."} so the
# OPERATOR sees which Claude Code code region dhx/dhx-agent-leak-check.sh's live_background_work
# depends on has changed. A SessionStart systemMessage is shown to the person, not the model: upstream's
# hooks reference ("Warning message shown to the user") and dhx-vitals-banner.sh, on this event. No HP
# records the SessionStart sighting; HP-055 is the UserPromptSubmit one. It shows in
# every session until someone reads the drift and re-pins — never first-sight: the dispatcher's
# child-failure notice is once per machine into model context, so a headless session starting first
# after an update would consume it (operator decision 2026-10-28, docs/decisions.md).
#
# OUTPUT CONTRACT: ONLY the systemMessage JSON, or NOTHING when the build matches. A SEPARATE
# SessionStart hook, not a dispatcher child: the dispatcher concatenates its children's plain stdout,
# which would corrupt this JSON (the same reason as dhx-vitals-banner.sh).
#
# HP-015: SessionStart (startup|resume|clear|compact). HP-009: exit 0 always — advisory, never blocks
# a session; a pin that cannot run says so in the banner rather than staying silent — except without
# jq (or without the pin script), when the hook exits silently before running it, as the jq-gated dhx
# hooks do. An unchanged
# build costs a stat and a cached snapshot read; the first session on a new build extracts once
# (3.6-5.4 s on 2.1.309-2.1.312), peers waiting on its lock.

set -uo pipefail

# QW_CELL=1: a measured quota cell's client (qw-call.sh) — no banner, as dhx-vitals-banner.sh.
[ "${QW_CELL:-}" = "1" ] && exit 0
cat >/dev/null 2>&1 || true   # SessionStart payload: not read

ROOT=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." 2>/dev/null && pwd -P) || exit 0
PIN="$ROOT/scripts/verify-cc-leak-check-wording.sh"
[ -f "$PIN" ] && command -v jq >/dev/null 2>&1 || exit 0

msg=$(timeout 60 bash "$PIN" --banner 2>/dev/null); rc=$?
# 4: the build is compiled ahead of time, so the pin measured nothing (docs/decisions.md 2026-12-10).
# Not a drift and not a failure to run: the update run reports it, and every session start would
# otherwise repeat a banner nobody can act on.
[ "$rc" -eq 0 ] || [ "$rc" -eq 4 ] && exit 0
if [ -z "$msg" ]; then   # usage, baseline or node missing, a timeout: the pin did not run
  msg=$(printf '⚠ leak-check wording pin could not run (exit %s).\nCheck: bash ~/repos/hooks/scripts/verify-cc-leak-check-wording.sh' "$rc")
fi
jq -nc --arg m "$msg" '{systemMessage: $m}'
exit 0
