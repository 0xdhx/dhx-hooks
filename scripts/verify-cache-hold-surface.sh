#!/usr/bin/env bash
# verify-cache-hold-surface.sh — P3 for mods/cache-hold: on every Claude Code bump, check that the
# untyped facts the mod reads still stand in the new build. `scripts/check-mods.sh` (tsc against the
# build's claude-code.d.ts) already catches a typed API that moved; this covers what tsc cannot:
#   binary  the background-task label map the eligibility allowlist reads (CC 2.1.310 `lLr`), and
#           the bg-Bash result template a launch record parses its output path from, and the
#           statusline stdin `prompt_cache` key dhx/statusline-wrapper.js reads as the fork-aware
#           cache clock (HP-106): the wrapper falls back to the transcript silently if it goes,
#           so EXPIRED over a held cache would return with no other signal
#           and the two facts the subagent hold's absorb reads in the parent's notice for an
#           agent that ended its turn with background work of its own (hooks/subhold.ts
#           waitingNotice): the summary's words, and the `toolu_plugin_` tool-use id a turn a
#           plugin's send caused carries. Either one changed, the absorb silently takes nothing
#           and the parent takes a turn for every ping
#   types   (when a claude-code.d.ts for the build is found) the exact SessionCompactTrigger set the
#           idle-compaction veto distinguishes by circumstance: a NEW trigger (an `idle` one, say) is
#           a FAULT to review, since the veto could then name idle compaction directly; then
#   tsc     the cache-hold mod compiled against that same declaration file (scripts/check-mods.sh
#           --tsc-only, a scratch copy, ~3 s): every call the mod makes is checked against the build's
#           typed API, which a pinned line cannot do (a pin cut short would match a changed return type)
#
# COMPILED BUILDS (docs/decisions.md 2026-12-10, operator pick "Skip + type-check"). From 2.1.339
# Claude Code is compiled ahead of time: the binary half's facts are JavaScript source spellings, and
# finding the bare words proves nothing ('failed' occurs 5,314 times in 2.1.341). On a build
# scripts/lib/cc-build-kind.js calls `aot` the binary half prints UNMEASURED instead; the types and
# tsc halves run as on any build. The replacement for the binary half, replaying real event samples
# through the mod, is .planning/backlog/2026-12-10-event-sample-replay-for-compiled-cc-builds.md.
#
# usage: scripts/verify-cache-hold-surface.sh [<cc binary>]   (default: the newest installed build)
#   DHX_CC_TYPES=<claude-code.d.ts>  the types file (default: the newest written for that build); a
#                                    file from another build's bundled-skills folder is not used
# exit 0 clean · 1 FAULT (each miss named) · 2 unreadable binary · 4 nothing FAULTed but a half
#   went UNMEASURED (a compiled binary, no types file for the build, or the compile stage could not run)
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERS="$HOME/.local/share/claude/versions"
BIN="${1:-$VERS/$(ls "$VERS" 2>/dev/null | sort -V | tail -1)}"
[[ -r "$BIN" && -f "$BIN" ]] || { echo "verify-cache-hold-surface: no CC build at $BIN" >&2; exit 2; }
VER=$(basename "$BIN")

BINARY_FACTS=(
  'local_agent:"subagent"'
  'local_workflow:"workflow"'
  'local_bash:"shell"'
  'monitor_mcp:"monitor"'
  'mcp_task:"MCP task"'
  'remote_agent:"cloud session"'
  'Output is being written to: '
  'prompt_cache:{warm:'
  'caching_observed:'
  '"is waiting on its own background work"'
  'toolu_plugin_'
)
TYPES_FACTS=(
  "export type SessionCompactTrigger = 'manual' | 'auto' | 'plugin' | 'precompute';"
  'background_tasks?: BackgroundTaskSummary[];'
  'session_crons?: SessionCronSummary[];'
  'fork: (request: ModelForkRequest, options?: ModelCompleteOptions) => Promise<ModelForkResult>;'
  'status: "async_launched"'
  'backgroundTaskId?: string'
)

fault=0; unmeasured=0
KIND=$(node "$REPO/scripts/lib/cc-build-kind.js" "$BIN" 2>/dev/null | cut -f1); KIND=${KIND:-unknown}
if [[ "$KIND" == aot ]]; then
  echo "binary: UNMEASURED in $VER: compiled ahead of time — the label map, the cache fields and the notice wording are not readable as source text (docs/decisions.md 2026-12-10); replacement filed: .planning/backlog/2026-12-10-event-sample-replay-for-compiled-cc-builds.md"
  unmeasured=1
else
  # One pass over the binary: print each fact it holds, then compare.
  found=$(printf '%s\n' "${BINARY_FACTS[@]}" | LC_ALL=C /usr/bin/grep -a -o -F -f - "$BIN" | sort -u)
  for f in "${BINARY_FACTS[@]}"; do
    if /usr/bin/grep -q -x -F -- "$f" <<<"$found"; then echo "binary: ok   $f"; else echo "binary: FAULT missing in $VER: $f"; fault=1; fi
  done
fi

TYPES="${DHX_CC_TYPES:-$(ls -t /tmp/claude-*/claude-*/bundled-skills/"$VER"/*/plugin-authoring/types/claude-code.d.ts 2>/dev/null | head -1)}"
mismatched=0
case "$TYPES" in
  */bundled-skills/"$VER"/*|'') ;;
  */bundled-skills/*) echo "types:  UNMEASURED — $TYPES belongs to another build, not $VER; tsc not run"; TYPES=""; unmeasured=1; mismatched=1 ;;
esac
if [[ -n "$TYPES" && -r "$TYPES" ]]; then
  for f in "${TYPES_FACTS[@]}"; do
    if /usr/bin/grep -q -F -- "$f" "$TYPES"; then echo "types:  ok   $f"; else echo "types:  FAULT missing in $VER: $f"; fault=1; fi
  done
  out=$(DHX_CC_TYPES="$TYPES" CC_VER="$VER" bash "$REPO/scripts/check-mods.sh" --tsc-only cache-hold 2>&1); rc=$?
  case $rc in
    0) echo "tsc:    ok   cache-hold compiles against $VER's declarations" ;;
    1) echo "tsc:    FAULT cache-hold does not compile against $VER's declarations:"; printf '%s\n' "$out" | sed -n 's/^    /        /p' | head -20; fault=1 ;;
    *) echo "tsc:    UNMEASURED — the compile stage could not run (rc $rc): $(printf '%s\n' "$out" | tail -1)"; unmeasured=1 ;;
  esac
elif [[ $mismatched -eq 0 ]]; then
  echo "types:  UNMEASURED — no claude-code.d.ts for $VER (load the plugin-authoring skill once, or set DHX_CC_TYPES); tsc not run"
  unmeasured=1
fi
[[ $fault -eq 1 ]] && exit 1
[[ $unmeasured -eq 1 ]] && exit 4
exit 0
