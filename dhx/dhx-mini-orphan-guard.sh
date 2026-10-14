#!/usr/bin/env bash
# dhx-mini-orphan-guard.sh — PreToolUse hook (AskUserQuestion matcher)
# Patterns: HP-009, HP-061, HP-090
#
# Refuses, once, a `/dhx:discuss mini` DECIDE widget that asks a fork the brief's
# assumption sweep never routed (an ORPHAN: a widget question opening `F<n>` whose
# id no sweep row names). Measured 2026-10-09..13: 5 of 54 mini widgets reached
# the operator orphaned, and 4 of the 5 briefs printed `orphan-scan  0` — the
# self-report meant to catch it. The first AskUserQuestion hook in this repo.
#
# This wrapper only pre-filters: python3 starts only when some question opens
# `F<n>`, which no CONFIRM brief and no non-mini widget does. The analysis is the
# sibling dhx-mini-orphan-guard.py over dhx/dhx_orphan_scan.py, the parser the
# corpus replay (scripts/orphan-scan-replay.py) also runs.
# Decision: `permissionDecision:"deny"` JSON on stdout, exit 0 (HP-061). Silent
# otherwise. Fails open on anything it cannot read.
set -uo pipefail

INPUT=$(cat)
[[ -z "$INPUT" ]] && exit 0

jq -e '[.tool_input.questions[]?.question | strings | test("^\\s*F[0-9]+")] | any' \
  >/dev/null 2>&1 <<<"$INPUT" || exit 0

SELF=$(readlink -f "${BASH_SOURCE[0]}")
ANALYZER="${SELF%.sh}.py"
[[ -f "$ANALYZER" ]] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

python3 -B "$ANALYZER" <<<"$INPUT"
exit 0
