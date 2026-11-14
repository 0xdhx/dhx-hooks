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
#           a FAULT to review, since the veto could then name idle compaction directly
#
# usage: scripts/verify-cache-hold-surface.sh [<cc binary>]   (default: the newest installed build)
#   DHX_CC_TYPES=<claude-code.d.ts>  the types file (default: the newest written for that build)
# exit 0 clean · 1 FAULT (each miss named) · 2 unreadable binary
set -uo pipefail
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
  'fork: (request: ModelForkRequest) => Promise<ModelForkResult>;'
  'status: "async_launched"'
  'backgroundTaskId?: string'
)

fault=0
# One pass over the binary: print each fact it holds, then compare.
found=$(printf '%s\n' "${BINARY_FACTS[@]}" | LC_ALL=C /usr/bin/grep -a -o -F -f - "$BIN" | sort -u)
for f in "${BINARY_FACTS[@]}"; do
  if /usr/bin/grep -q -x -F -- "$f" <<<"$found"; then echo "binary: ok   $f"; else echo "binary: FAULT missing in $VER: $f"; fault=1; fi
done

TYPES="${DHX_CC_TYPES:-$(ls -t /tmp/claude-*/claude-*/bundled-skills/"$VER"/*/plugin-authoring/types/claude-code.d.ts 2>/dev/null | head -1)}"
if [[ -n "$TYPES" && -r "$TYPES" ]]; then
  for f in "${TYPES_FACTS[@]}"; do
    if /usr/bin/grep -q -F -- "$f" "$TYPES"; then echo "types:  ok   $f"; else echo "types:  FAULT missing in $VER: $f"; fault=1; fi
  done
else
  echo "types:  skipped — no claude-code.d.ts for $VER (load the plugin-authoring skill once, or set DHX_CC_TYPES)"
fi
exit $fault
