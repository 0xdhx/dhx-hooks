#!/usr/bin/env bash
# scripts/hooks/gate-loader.sh — the installed pre-commit and pre-merge-commit hook of this repo.
#
# COPIED into .git/hooks/ (scripts/install-gate-loader.sh), never linked: a link would read this file from the
# shared working tree, which is the problem it exists to remove. Editing it here changes nothing until a
# reinstall; `scripts/install-gate-loader.sh check` reports an installed copy that differs from HEAD's.
#
# WHY (operator ruling 2026-10-31, commit-tier arc step 1, fork F1): many sessions commit from one working tree,
# and the gate's own scripts (scripts/hooks/pre-commit, its pre-commit.d/ checks, scripts/verify-hook-patterns.sh)
# used to be read from it, so another session's half-saved edit to a check could block or pass your commit
# (reports/2026-10-16-hooks-tier-log-jam/README.md, "One dirty gate leaf refused two sessions at once"). This
# loader extracts the commit's BASE (HEAD) `scripts/` folder into a private temp dir (`git archive`, 31 ms
# measured 2026-10-31) and runs the dispatcher from there; the dispatcher loads every check from beside itself
# and 05-verify-hook-patterns.sh runs its sibling verifier, so all three come from committed bytes. A commit
# that edits a gate script is therefore judged by its base's version.
#
# NOT covered (stated residuals): the frontmatter check (10-) and the backlog-freshness check (20-) still load
# one helper each through `git rev-parse --show-toplevel`; check 8 still runs the working tree's
# scripts/run-probes.sh and probes until the commit-time ruling (docs/prompts/2026-10-21-hooks-commit-tier-design-prompt.md
# step 3). Staged-content checks read the commit's index exactly as before.
#
# FAIL-CLOSED: no HEAD, a failed extraction, or a base with no dispatcher blocks the commit with a setup error;
# it never falls back to the working tree. The escape hatch stays git's own `--no-verify`.
#
# Exports DHX_GATE_SNAPSHOT (the extracted root) and DHX_GATE_BASE (the sha it came from) to the checks.
#
# The shared installer scripts/install-hooks.sh is fleet scaffold payload (cross-repo
# conventions/scaffolds/backlog-frontmatter-gate/); it leaves an executable copy of this file alone at
# pre-commit and pre-merge-commit only from the payload that carries that recognition (operator ruling
# 2026-10-31: fix it in the scaffold source and roll it, never patch hooks' copy). Line 2 above is the
# marker it matches: do not reword it without changing the installer in the same roll.
: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-10-31-presteer-gate-loader-installer-home-evidence/presteer-release-1.json
PRESTEER_EVIDENCE

set -uo pipefail

block() { echo "gate-loader: $1 — the commit gate cannot run from a snapshot, so this commit is refused (git commit --no-verify bypasses every check)." >&2; exit 1; }

base="$(git rev-parse --verify -q HEAD 2>/dev/null)" || block "no HEAD commit to snapshot (a root commit)"
snap="$(mktemp -d -t gate-snapshot.XXXXXX 2>/dev/null)" && [ -n "$snap" ] && [ -d "$snap" ] \
  || block "mktemp -d failed under TMPDIR='${TMPDIR-<unset>}'"
trap 'rm -rf -- "${snap:?}"' EXIT
git archive "$base" scripts 2>/dev/null | tar -x -C "$snap" 2>/dev/null || block "git archive $base scripts failed"
[ -f "$snap/scripts/hooks/pre-commit" ] || block "base $base has no scripts/hooks/pre-commit"

export DHX_GATE_SNAPSHOT="$snap" DHX_GATE_BASE="$base"
bash "$snap/scripts/hooks/pre-commit" "$@"
