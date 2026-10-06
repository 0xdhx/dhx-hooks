#!/usr/bin/env bash
# test-context-gate-decision-ids.sh — Check 1 of dhx/dhx-context-gate.sh
# Run: bash tests/test-context-gate-decision-ids.sh
# Exit: 0 = all pass, 1 = any failure
#
# Pins the 2026-10-05 fix: decision IDs follow gsd-core's DECISION_ID_SOURCE
# (phase-qualified `D-12-01:` accepted) and are searched inside <decisions> only,
# so a stray citation elsewhere no longer satisfies the check.

set -euo pipefail

HOOK="$(cd "$(dirname "$0")/.." && pwd)/dhx/dhx-context-gate.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/.planning/phases/12-x"

FAILS=0

# body <decisions-body> <elsewhere-line>
body() {
  cat <<EOF
<domain>
x
</domain>

<decisions>
$1
</decisions>

<specifics>
$2
</specifics>

<canonical_refs>
No external specs
</canonical_refs>

<code_context>
x
</code_context>

<deferred>
None — discussion stayed within phase scope
</deferred>
EOF
}

# run <name> <expected-rc> <content>
run() {
  local name=$1 want=$2 content=$3 rc
  local input
  input=$(jq -n --arg fp "$WORK/.planning/phases/12-x/12-CONTEXT.md" --arg c "$content" --arg cwd "$WORK" \
    '{cwd: $cwd, tool_input: {file_path: $fp, content: $c}}')
  set +e
  bash "$HOOK" <<< "$input" >/dev/null 2>&1
  rc=$?
  set -e
  if [ "$rc" = "$want" ]; then
    echo "PASS: $name (rc=$rc)"
  else
    echo "FAIL: $name (rc=$rc, want $want)"
    FAILS=$((FAILS + 1))
  fi
}

run "plain D-01 bullet passes" 0 "$(body '- **D-01:** a decision' 'x')"
run "phase-qualified D-12-01 bullet passes" 0 "$(body '- **D-12-01:** a decision' 'x')"
run "phase-qualified heading passes" 0 "$(body '### D-12-03: a decision' 'x')"
# Planted reds: the old whole-file grep passed both of these.
run "no IDs in decisions, stray D-03: in specifics -> blocked" 2 "$(body '- a decision with no ID' 'see D-03: elsewhere')"
run "no IDs anywhere -> blocked" 2 "$(body '- a decision with no ID' 'x')"
run "ID embedded in a word does not count" 2 "$(body '- see FOOD-1: not an ID' 'x')"

if [ "$FAILS" -ne 0 ]; then
  echo "$FAILS failure(s)"
  exit 1
fi
echo "all passed"
