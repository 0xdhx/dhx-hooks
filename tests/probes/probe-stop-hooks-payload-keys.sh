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
# [0] positive control: the extractor flags `.transcript` in the retired hook's
#     exact read line. Without it, an extractor that matched nothing would pass
#     every hook vacuously.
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

# --- [0] positive control ---
CONTROL=$(printf '%s\n' 'TRANSCRIPT=$(echo "$INPUT" | jq -r '"'"'.transcript // ""'"'"' 2>/dev/null)' | payload_keys)
if [ "$CONTROL" = "transcript" ] && ! grep -qFx "transcript" <<< "$ALLOWED"; then
  echo "OK   [0] extractor flags the retired hook's .transcript read, and the real payload lacks it"; PASS=$((PASS+1))
else
  echo "FAIL [0] positive control — extracted '$CONTROL'; transcript in fixture: $(grep -cFx transcript <<< "$ALLOWED")"; FAIL=$((FAIL+1))
fi

# --- [1..n] every registered Stop hook ---
HOOKS=$(jq -r '.hooks.Stop[]?.hooks[]?.command' "$MANIFEST" | grep -oE '[^/"]+\.sh' | sort -u)
[ -n "$HOOKS" ] || { echo "FAIL no Stop hooks found in $MANIFEST"; exit 1; }

n=0
while IFS= read -r h; do
  n=$((n+1))
  src="$REPO_ROOT/dhx/$h"
  if [ ! -r "$src" ]; then
    echo "FAIL [$n] $h registered but not readable at $src"; FAIL=$((FAIL+1)); continue
  fi
  keys=$(payload_keys < "$src")
  bad=""
  while IFS= read -r k; do
    [ -z "$k" ] && continue
    grep -qFx "$k" <<< "$ALLOWED" || bad="$bad $k"
  done <<< "$keys"
  if [ -z "$bad" ]; then
    echo "OK   [$n] $h reads only real payload keys ($(tr '\n' ' ' <<< "$keys"| sed 's/ $//'))"; PASS=$((PASS+1))
  else
    echo "FAIL [$n] $h reads key(s) the real CC Stop payload lacks:$bad"; FAIL=$((FAIL+1))
  fi
done <<< "$HOOKS"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
