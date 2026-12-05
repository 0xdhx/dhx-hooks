#!/usr/bin/env bash
# install-git-hooks.sh — RETIRED 2026-12-05. It linked .git/hooks/pre-commit straight to
# scripts/verify-hook-patterns.sh, the commit gate before 2026-10-31. Since then the gate is
# scripts/hooks/gate-loader.sh, installed as copies by install-gate-loader.sh, and that link is what
# install-gate-loader.sh refuses as FOREIGN: run first on a fresh clone, this script left the
# gate uninstallable (measured 2026-12-05). It now changes nothing and names the two installers.
# docs/decisions.md 2026-12-05 "fresh-host first activation" row.
echo "install-git-hooks.sh is retired. Install this repo's git hooks with:" >&2
echo "  bash scripts/install-hooks.sh && bash scripts/install-gate-loader.sh install" >&2
exit 2
