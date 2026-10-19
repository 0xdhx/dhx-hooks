#!/usr/bin/env bash
# dhx-cold-return-gate.sh — RETIRED 2026-10-19. Inert stub: drains stdin, exits 0.
# Patterns: HP-012
#
# WHY THIS FILE STILL EXISTS. Hook REGISTRATION is frozen at session start (HP-012) while
# hook BODIES are read at invocation, so every session that was running when the manifest
# entry was removed keeps invoking this path on every prompt until it exits or runs
# /reload-plugins. A missing file would surface as a hook error on each of those prompts; an
# inert file is silent. Delete this stub and its ~/.claude/hooks/ symlink once no `claude`
# process older than the retirement commit is alive (the /dhx:schedule item filed with it).
#
# WHY IT WAS RETIRED. A command hook gets the prompt's text and no origin, so it told machine
# input from a person by the text's opening, and each opening Claude Code added was a miss until
# listed (2026-10-16: two held machine prompts nobody resent). The managed mod
# mods/cold-return-gate holds by the engine's own `e.origin.kind` instead, drops before every
# command hook, and the box keeps the draft (HP-093). docs/decisions.md 2026-10-19 row. The full
# implementation is in git history (`git show HEAD~1:dhx/dhx-cold-return-gate.sh` at the
# retirement commit).
#
# Drain stdin before exiting so the writer never sees EPIPE.
cat >/dev/null 2>&1
exit 0
