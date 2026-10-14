#!/usr/bin/env bash
# dhx-mini-orphan-guard.sh — PreToolUse hook (AskUserQuestion matcher)
# Patterns: HP-009, HP-061, HP-090
#
# Refuses, once, a `/dhx:discuss mini` DECIDE widget that does not match the
# sweep its brief registered (a question whose text differs from its record, or
# one no record holds: an ORPHAN, a fork no sweep row routes). Measured
# 2026-10-09..13: 5 of 54 mini widgets reached the operator orphaned, and 4 of the
# 5 briefs printed `orphan-scan  0` — the self-report meant to catch it. The
# first AskUserQuestion hook in this repo.
#
# HP-090: the brief's text is not on disk while this hook runs, so the brief
# registers first (`dhx_orphan_scan.py --register`) and the analysis — the
# sibling dhx-mini-orphan-guard.py over dhx/dhx_orphan_scan.py — reads only that
# record and the widget's tool_input. No transcript read, no wait. Every widget
# is logged; widgets no record enrols are allowed.
# Decision: `permissionDecision:"deny"` JSON on stdout, exit 0 (HP-061). Silent
# otherwise. Fails open on anything it cannot read.
set -uo pipefail

INPUT=$(cat)
[[ -z "$INPUT" ]] && exit 0

SELF=$(readlink -f "${BASH_SOURCE[0]}")
ANALYZER="${SELF%.sh}.py"
[[ -f "$ANALYZER" ]] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

python3 -B "$ANALYZER" <<<"$INPUT"
exit 0
