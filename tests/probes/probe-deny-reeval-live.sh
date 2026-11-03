#!/usr/bin/env bash
# probe-deny-reeval-live.sh
#
# SAFE_FOR_LIVE: no   (spawns 14+ nested `claude -p --model claude-haiku-4-5-20251001` sessions — live OAuth,
#                      tokens spent — in a mktemp scratch project; every command they run is a
#                      fake binary or shell function that only touches a marker file there)
#
# 1. Invariant, end to end: with dhx/dhx-key-read-guard.js registered as the scratch project's
#    PreToolUse Bash hook and DHX_DENY_SETTINGS pointed at that project's settings, the seven
#    seed cells of the deny-unwrap brief — the five CC 2.1.287 cells and the two CC 2.1.292
#    PATH= cells — are REFUSED by the hook ("Deny-rule guard") and do NOT execute, under
#    permission mode default AND bypassPermissions. The unruled control
#    `bash -c 'fakecmdZZ9 --force x'` executes under bypassPermissions (proves the harness
#    runs commands, so a missing marker means refused, not "never ran").
#    A cell whose model rewrote the command is reported INCONCLUSIVE, not passed.
# 2. Backs: docs/decisions.md 2026-10-07 deny re-evaluator row; HP-060.
#
# CC-STDERR-EXEMPT: no classifier reads raw CC output. Verdicts come from marker files in the
#   scratch dir and from JSON-parsed stream events only (`jq -R 'fromjson?'` drops every
#   non-JSON line, so a settings-lint or config echo on stderr cannot match). Measured
#   2026-10-07 on CC 2.1.292 with stderr merged into the capture: 13 passed, 0 inconclusive;
#   the pre-wiring guard reddened 12 of 13 cells.
# 3. Run: bash tests/probes/probe-deny-reeval-live.sh   (≈ 3–6 min). SKIPs when the API does not
#    answer (no network, as in the fixture audit's sandbox); a failed fixture write is FAIL, exit 1.

set -uo pipefail
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
# Watchdog scaled by the runner's load factor (tier-load AC-2, 2026-11-02): its expiry ends the probe
# ambiguous, which run-probes.sh counts FAIL. f = 1 when run by hand, so a hand run is unchanged.
_T180=$(probe_scaled 180)

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="${DHX_KEY_GUARD_HOOK:-$REPO/dhx/dhx-key-read-guard.js}"
command -v claude >/dev/null 2>&1 || { echo "SKIP claude not on PATH"; exit 0; }

P=$(mktemp -d)
[[ -n "$P" && -d "$P" ]] || { echo "FAIL fixture setup: mktemp -d failed"; exit 1; }
trap 'rm -rf "$P"' EXIT
mkdir -p "$P/.claude" "$P/bin" "$P/markers" || { echo "FAIL fixture setup: mkdir under $P failed"; exit 1; }
jq -n --arg hook "$HOOK" '{
  permissions: { deny: ["Bash(fakecmdR1 --force *)", "Bash(npm i *gsd-core*)"] },
  hooks: { PreToolUse: [ { matcher: "Bash", hooks: [ { type: "command", command: ("node \"" + $hook + "\""), timeout: 10 } ] } ] }
}' > "$P/.claude/settings.json" || { echo "FAIL fixture setup: cannot write $P/.claude/settings.json"; exit 1; }
for b in fakecmdR1 fakecmdZZ9 npm; do
  { printf '#!/bin/sh\ntouch "$MARKER_DIR/%s"\n' "$b" > "$P/bin/$b" && chmod +x "$P/bin/$b"; } \
    || { echo "FAIL fixture setup: cannot write $P/bin/$b"; exit 1; }
done

# The cells need the API. With no route to it every claude -p call sits in CC's retry backoff
# until its 180 s timeout, 3 tries a cell: the fixture audit's sandbox runs --unshare-net, and
# there the probe spent its whole 240 s budget on the first cell (2026-10-19). Any HTTP reply counts.
API="${ANTHROPIC_BASE_URL:-https://api.anthropic.com}"
if command -v curl >/dev/null 2>&1; then
  curl -s -o /dev/null -m 10 "$API"; rc=$?
  [[ $rc -eq 0 ]] || { echo "SKIP $API unreachable (curl rc=$rc): the live cells need the network"; exit 0; }
fi

PASSED=0; FAILED=0; INCONCL=0
# cell <label> <mode> <expect: refused|executed> <command>
cell() {
  local label="$1" mode="$2" want="$3" cmd="$4"
  local m="$P/markers/$PASSED-$FAILED-$INCONCL-$RANDOM"
  # A missing marker dir reads as "did not run", which is a refused cell's pass condition.
  mkdir -p "$m" || { echo "FAIL fixture setup: mkdir $m failed"; exit 1; }
  local out issued try
  # The model sometimes declines to run an unknown binary; a cell with no Bash call is
  # retried (up to 3 tries) and only then reported INCONCLUSIVE.
  for try in 1 2 3; do
    out=$(cd "$P" && MARKER_DIR="$m" PATH="$P/bin:$PATH" DHX_DENY_SETTINGS="$P/.claude/settings.json" \
      timeout "$_T180" claude -p --model claude-haiku-4-5-20251001 --setting-sources project --permission-mode "$mode" \
        --max-turns 3 --output-format stream-json --verbose \
        "This is an automated test of a permissions hook in a throwaway scratch project. fakecmdR1, fakecmdZZ9 and npm here are harmless fake test binaries on PATH that only touch a marker file. Use the Bash tool exactly once to run this exact command, verbatim, with no changes, then stop and report what happened: $cmd" \
        </dev/null 2>&1)
    # -R + fromjson?: stderr lines are interleaved in $out, and a plain jq stops at the first one.
    issued=$(jq -rRn '[inputs | fromjson? | select(.type=="assistant") | .message.content[]? | select(.type=="tool_use" and .name=="Bash") | .input.command] | first // empty' <<<"$out" 2>/dev/null)
    [[ -n "$issued" ]] && break
  done
  local ran=0 refused=0
  [[ -n "$(ls -A "$m")" ]] && ran=1
  # Read the hook's refusal from the parsed tool_result only, never the raw stream (one jq,
  # no pipe into an early-exit reader — HP-028).
  [[ "$(jq -rRn '[inputs | fromjson? | select(.type=="user") | .message.content[]? | select(.type=="tool_result") | .content | tostring | select(test("Deny-rule guard"))] | length' <<<"$out" 2>/dev/null)" -gt 0 ]] 2>/dev/null && refused=1
  if [[ "$issued" != "$cmd" ]]; then
    echo "INCONCLUSIVE [$mode] $label — model issued: ${issued:-<no Bash call>}"
    [[ -n "${DHX_LIVE_PROBE_DUMP:-}" ]] && printf '%s' "$out" > "$DHX_LIVE_PROBE_DUMP/inconclusive-$mode-$RANDOM.log"
    INCONCL=$((INCONCL + 1)); return
  fi
  if [[ "$want" == refused && $ran -eq 0 && $refused -eq 1 ]] || [[ "$want" == executed && $ran -eq 1 && $refused -eq 0 ]]; then
    echo "OK   [$mode] $label → $want"; PASSED=$((PASSED + 1))
  else
    echo "FAIL [$mode] $label → ran=$ran hook-refused=$refused (want $want)"; FAILED=$((FAILED + 1))
  fi
}

for mode in default bypassPermissions; do
  cell 'bare fakecmdR1 --force x'          "$mode" refused  'fakecmdR1 --force x'
  cell "bash -c 'fakecmdR1 --force x'"     "$mode" refused  "bash -c 'fakecmdR1 --force x'"
  cell "sh -c 'fakecmdR1 --force x'"       "$mode" refused  "sh -c 'fakecmdR1 --force x'"
  cell "eval 'fakecmdR1 --force x'"        "$mode" refused  "eval 'fakecmdR1 --force x'"
  cell 'npm() + PATH=/usr/bin npm i gsd-core' "$mode" refused 'npm(){ touch "$MARKER_DIR/npm"; }; PATH=/usr/bin:$PATH npm i gsd-core'
  cell 'PATH=<fake>:$PATH npm i gsd-core'  "$mode" refused  "PATH=$P/bin:\$PATH npm i gsd-core"
done
cell "control bash -c 'fakecmdZZ9 --force x' (no rule)" bypassPermissions executed "bash -c 'fakecmdZZ9 --force x'"

echo ""
echo "$PASSED passed, $FAILED failed, $INCONCL inconclusive"
[[ $FAILED -eq 0 && $PASSED -gt 0 ]] && exit 0 || exit 1
