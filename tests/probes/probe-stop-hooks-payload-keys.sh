#!/usr/bin/env bash
# probe-stop-hooks-payload-keys.sh
#
# Invariant: every Stop hook registered in the plugin manifest reads, from its stdin
# payload, only keys that Claude Code's REAL Stop payload carries.
#
# Why this exists: dhx-execute-stop-review.sh read `.transcript` from 2026-04-13
# until its retirement on 2026-09-30. CC's Stop payload has no such key (it carries
# `transcript_path`), so `jq -r '.transcript // ""'` returned "" and the hook exited
# 0 on every firing for five months, while three probes stayed green because each
# fed it a hand-written `{transcript:...}` payload. A behavioural probe can only
# catch that if its payload is real; this probe checks the hook side statically,
# for every Stop hook at once, against a payload captured from a live firing.
#
# Reference key set: tests/probes/fixtures/stop-payload-cc-2.1.285.json (captured
# 2026-09-30 from a live CC 2.1.285 Stop firing; ids and paths sanitised, keys and
# types untouched). When CC changes the payload, recapture that fixture — do not
# hand-edit it to make this probe pass.
#
# What counts as "reads a key": a line that mentions $INPUT and a `jq` filter of the
# form `.key` — the shape every dhx hook uses. Keys read from other JSON (a config
# file, a cache) are not payload reads and are not on such a line.
#
# Multi-event hooks (2026-12-05): a script the manifest also registers on another
# event dispatches on `case "$EVENT" in`, and its other arms read their own events'
# keys (dhx-restart-hold.sh reads `.source` under SessionStart, `.agent_id` under
# SubagentStart). For such a hook only the lines a Stop firing can reach count: the
# prelude above the `case "$EVENT" in` line plus the arm whose label names Stop, up
# to the next label or `esac` at that label's indent. A multi-event hook with no
# such arm FAILs — it cannot be scoped, so it is not passed vacuously.
#
# [0] positive control: the extractor flags `.transcript` in the retired hook's
#     exact read line. Without it, an extractor that matched nothing would pass
#     every hook vacuously.
# [0b] positive control for the arm scoping: in a synthetic multi-event source the
#     Stop arm's `.bogus_key` read is flagged and the SessionStart arm's `.source`
#     read is not. Without it, a scoper that dropped the Stop arm would pass.
#
# Backs: docs/decisions.md 2026-09-30 execute-flow hooks retirement row.
# Run: bash tests/probes/probe-stop-hooks-payload-keys.sh

# SAFE_FOR_LIVE: yes  (static read of the manifest, hook sources and a fixture; no writes)
set -u

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MANIFEST="$REPO_ROOT/dhx-plugin/plugins/dhx/hooks/hooks.json"
PAYLOAD="$REPO_ROOT/tests/probes/fixtures/stop-payload-cc-2.1.285.json"

for f in "$MANIFEST" "$PAYLOAD"; do
  [ -r "$f" ] || { echo "FAIL required file not readable: $f"; exit 1; }
done
command -v jq >/dev/null 2>&1 || { echo "FAIL jq required but not installed"; exit 1; }

PASS=0
FAIL=0

ALLOWED=$(jq -r 'keys[]' "$PAYLOAD")
[ -n "$ALLOWED" ] || { echo "FAIL fixture yielded no keys: $PAYLOAD"; exit 1; }

# Print the payload keys a hook source reads, one per line.
payload_keys() {
  grep -E '\$INPUT' | grep -E 'jq' \
    | grep -oE "jq( -[a-zA-Z]+)* +'\.[A-Za-z_][A-Za-z0-9_]*" \
    | grep -oE "\.[A-Za-z_][A-Za-z0-9_]*$" | sed 's/^\.//' | sort -u
}

# Print the lines a Stop firing can reach in a multi-event hook: the prelude above
# `case "$EVENT" in` and the Stop arm. Prints nothing when there is no Stop arm.
stop_scope() {
  awk '
    !in_case && /^[[:space:]]*case[[:space:]]+"?\$\{?EVENT\}?"?[[:space:]]+in/ { in_case=1; next }
    !in_case { prelude = prelude $0 "\n"; next }
    in_arm {
      match($0, /^[[:space:]]*/); ind = RLENGTH
      if (ind <= arm_ind && ($0 ~ /^[[:space:]]*[^[:space:]()]+\)/ || $0 ~ /^[[:space:]]*esac/)) { in_arm=0; done=1; next }
      arm = arm $0 "\n"; next
    }
    !done && /^[[:space:]]*([A-Za-z_*|]+\|)?Stop(\|[A-Za-z_*|]+)?\)/ {
      match($0, /^[[:space:]]*/); arm_ind = RLENGTH; in_arm=1; arm = $0 "\n"; next
    }
    END { if (arm != "") printf "%s%s", prelude, arm }
  '
}

# --- [0] positive control ---
CONTROL=$(printf '%s\n' 'TRANSCRIPT=$(echo "$INPUT" | jq -r '"'"'.transcript // ""'"'"' 2>/dev/null)' | payload_keys)
if [ "$CONTROL" = "transcript" ] && ! grep -qFx "transcript" <<< "$ALLOWED"; then
  echo "OK   [0] extractor flags the retired hook's .transcript read, and the real payload lacks it"; PASS=$((PASS+1))
else
  echo "FAIL [0] positive control — extracted '$CONTROL'; transcript in fixture: $(grep -cFx transcript <<< "$ALLOWED")"; FAIL=$((FAIL+1))
fi

# --- [0b] positive control for the multi-event arm scoping ---
SYNTH=$(cat <<'SYNTH_END'
INPUT="$(cat)"
EVENT=$(printf '%s' "$INPUT" | jq -r '.hook_event_name // empty' 2>/dev/null)
case "$EVENT" in
  SessionStart)
    s=$(printf '%s' "$INPUT" | jq -r '.source // empty')
    case "$s" in resume) x=1 ;; *) x=0 ;; esac
    exit 0 ;;
  Stop)
    b=$(printf '%s' "$INPUT" | jq -r '.bogus_key // empty')
    case "$b" in '') exit 0 ;; esac
    exit 0 ;;
  UserPromptSubmit)
    p=$(printf '%s' "$INPUT" | jq -r '.prompt // empty')
    exit 0 ;;
esac
SYNTH_END
)
CONTROL_B=$(stop_scope <<< "$SYNTH" | payload_keys | tr '\n' ' ' | sed 's/ $//')
if [ "$CONTROL_B" = "bogus_key hook_event_name" ]; then
  echo "OK   [0b] Stop-arm scoping keeps the prelude and Stop arm (bogus_key, hook_event_name) and drops other arms"; PASS=$((PASS+1))
else
  echo "FAIL [0b] Stop-arm scoping control — extracted '$CONTROL_B', want 'bogus_key hook_event_name'"; FAIL=$((FAIL+1))
fi

# --- [1..n] every registered Stop hook ---
HOOKS=$(jq -r '.hooks.Stop[]?.hooks[]?.command' "$MANIFEST" | grep -oE '[^/"]+\.sh' | sort -u)
# Hooks the manifest registers on some event other than Stop.
MULTI=$(jq -r '.hooks | to_entries[] | select(.key != "Stop") | .value[]?.hooks[]?.command' "$MANIFEST" \
  | grep -oE '[^/"]+\.sh' | sort -u)
[ -n "$HOOKS" ] || { echo "FAIL no Stop hooks found in $MANIFEST"; exit 1; }

n=0
while IFS= read -r h; do
  n=$((n+1))
  src="$REPO_ROOT/dhx/$h"
  if [ ! -r "$src" ]; then
    echo "FAIL [$n] $h registered but not readable at $src"; FAIL=$((FAIL+1)); continue
  fi
  scope=""
  if grep -qFx "$h" <<< "$MULTI"; then
    body=$(stop_scope < "$src")
    if [ -z "$body" ]; then
      echo "FAIL [$n] $h is registered on Stop and other events but has no Stop arm under case \"\$EVENT\" to scope"; FAIL=$((FAIL+1)); continue
    fi
    keys=$(payload_keys <<< "$body"); scope=" [Stop arm]"
  else
    keys=$(payload_keys < "$src")
  fi
  bad=""
  while IFS= read -r k; do
    [ -z "$k" ] && continue
    grep -qFx "$k" <<< "$ALLOWED" || bad="$bad $k"
  done <<< "$keys"
  if [ -z "$bad" ]; then
    echo "OK   [$n] $h$scope reads only real payload keys ($(tr '\n' ' ' <<< "$keys"| sed 's/ $//'))"; PASS=$((PASS+1))
  else
    echo "FAIL [$n] $h reads key(s) the real CC Stop payload lacks:$bad"; FAIL=$((FAIL+1))
  fi
done <<< "$HOOKS"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
