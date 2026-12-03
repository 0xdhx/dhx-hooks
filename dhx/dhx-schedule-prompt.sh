#!/usr/bin/env bash
# dhx-schedule-prompt.sh — RETIRED 2026-12-03. Inert stub: drains stdin, exits 0.
# Patterns: HP-012
#
# WHY THIS FILE STILL EXISTS. Hook REGISTRATION is frozen at session start (HP-012) while
# hook BODIES are read at invocation, so every session that was running when the manifest
# entry was removed keeps invoking this path on every prompt until it exits or runs
# /reload-plugins. A missing file would surface as a hook error on each of those prompts; an
# inert file is silent. Delete this stub, take it off probe-tab-ifs-field-collapse-lint.sh's
# [net] list and unlink its ~/.claude/hooks/ entry once no `claude` process older than the
# retirement commit is alive (the /dhx:schedule item filed with the retirement; rulings record
# reports/2026-12-02-presteer-retire-schedule-prompt-leg-evidence/discussion-rulings.md #9).
#
# WHY IT WAS RETIRED. This was the per-prompt delivery leg of /dhx:schedule: it ran the
# cross-repo renderer's `prompt` mode on every UserPromptSubmit (a Node start per prompt,
# 380-590 ms hand-timed) to re-send the due list when it changed. The operator retired it
# (rulings 1, 9 and 10 of the record above): the due list now arrives once per session at
# SessionStart, on all four sources, capped, through dhx-schedule-context.sh. The reference
# record dhx-session-registry-prompt.sh writes per prompt stays: the plugin-load check
# dhx-guard-load-assert.sh reads it. The last implementation is kept byte for byte as the
# probe's control, tests/probes/fixtures/schedule-prompt-shim/dhx-schedule-prompt.7adc88a7f.sh.
#
# Nothing here may start the renderer: probe-schedule-wiring.sh [S1] runs this stub on a valid
# payload and fails on any output, a non-zero exit or a renderer start.
#
# Drain stdin before exiting so the writer never sees EPIPE.
cat >/dev/null 2>&1
exit 0
