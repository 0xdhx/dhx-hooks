#!/usr/bin/env bash
# dhx-gsd-drift-surface.sh — RETIRED 2026-11-21 (design note F8): an inert stub.
# Patterns: HP-009, HP-015
# The SessionStart dispatcher no longer runs it; its whole output was a stderr block
# that reached no one. The status line's drift segment and /dhx:statusline triad carry
# the GSD drift (tests/probes/probe-gsd-drift-statusline-cache.js).
# Kept as a stub until the validated copy no longer needs its ~/.claude/hooks link:
# `git rm` it, then `deploy-dhx-hooks.sh unlink dhx/dhx-gsd-drift-surface.sh` after that
# activation (docs/hook-dev-guide.md "Retired hook").
cat >/dev/null 2>&1 || true
exit 0
