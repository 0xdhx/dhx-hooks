#!/usr/bin/env bash
# Probe: exercises dhx/dhx-restart-plugins-stop.sh against the
# transcript-shape matrix and the session_id sanitization branch.
# Backs the ⚠ restart plugins / `/restart-plugins` rebaseline pipeline
# (Stop variant — replaces the prior UserPromptSubmit-based probe after
# HP-027 established CLI slash commands bypass UserPromptSubmit).
#
# Scope:
#   1. transcript with /reload-plugins command-name → marker present
#   2. transcript with /restart-plugins command-name → marker present
#   3. transcript with prose mention only (no command-name tag) → no marker
#   4. transcript with assistant-only content mentioning command → no marker
#   5. empty transcript → no marker
#   6. missing transcript_path → no marker
#   7. transcript_path points to nonexistent file → no marker
#   8. path-traversal session_id rejected → no escape outside fake HOME's cache dir
#   9. backslash session_id rejected
#  10. empty session_id rejected
#  11. malformed stdin (non-JSON) → exit 0, no marker (graceful degrade)
#  13. CC 2.1.337 plugin turn-on (system/informational "Plugins: <ids> installed and active.") → marker
#  14-16. near-misses: held answer "…: /reload-plugins to activate.", the text in a user/tool_result
#      entry, the text not at the start of the content → no marker
#
# Run: bash tests/probes/probe-restart-plugins-stop-hook.sh
#
# Backs:
#   - docs/decisions.md — restart-plugins Stop-trigger swap row
#   - docs/hook-patterns.md — HP-026, HP-027 (and its 2.1.337 addendum: cases 13-16)
#   - docs/statusline-wrapper.md — Drift Detection § Marker-driven rebaseline

# SAFE_FOR_LIVE: yes   (mktemp + HOME=$TMP per scenario; transcript fixtures synthesized in $TMP)
set -u

HOOK="/home/dhx/repos/hooks/dhx/dhx-restart-plugins-stop.sh"
TMP=$(mktemp -d /tmp/probe-restart-plugins-stop.XXXXXX)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

assert_marker_present() {
  local label="$1" sid="$2"
  local marker="$TMP/.cache/dhx/plugins-rebaseline-${sid}.marker"
  if [ -f "$marker" ]; then
    echo "OK   $label (marker present)"
    PASS=$((PASS + 1))
  else
    echo "FAIL $label (marker absent at $marker)"
    FAIL=$((FAIL + 1))
  fi
}

assert_marker_absent() {
  local label="$1"
  if grep -q . < <(find "$TMP/.cache/dhx" -name 'plugins-rebaseline-*.marker' -print 2>/dev/null); then
    local found
    found=$(find "$TMP/.cache/dhx" -name 'plugins-rebaseline-*.marker' -print 2>/dev/null)
    echo "FAIL $label (unexpected marker: $found)"
    FAIL=$((FAIL + 1))
  else
    echo "OK   $label (no marker)"
    PASS=$((PASS + 1))
  fi
}

assert_no_path_escape() {
  local label="$1"
  local hit
  hit=$(find "$TMP" -name 'plugins-rebaseline-*' -print 2>/dev/null)
  if [ -n "$hit" ]; then
    echo "FAIL $label (path-escape leaked: $hit)"
    FAIL=$((FAIL + 1))
  else
    echo "OK   $label (no marker written; path-traversal session_id rejected)"
    PASS=$((PASS + 1))
  fi
}

run_hook() {
  local payload="$1"
  HOME="$TMP" bash "$HOOK" <<< "$payload"
}

reset_cache() {
  rm -rf "$TMP/.cache"
  rm -f "$TMP/transcript.jsonl"
}

write_transcript() {
  printf '%s\n' "$1" > "$TMP/transcript.jsonl"
}

# [1] /reload-plugins command-name in transcript → marker present
reset_cache
write_transcript '{"type":"user","message":{"role":"user","content":"<command-name>/reload-plugins</command-name>"}}'
run_hook "{\"transcript_path\":\"$TMP/transcript.jsonl\",\"session_id\":\"sess-rl\"}"
rc=$?
[ $rc -eq 0 ] || { echo "FAIL [1] hook exit=$rc"; FAIL=$((FAIL + 1)); }
assert_marker_present "[1] /reload-plugins command-name fires" "sess-rl"

# [2] /restart-plugins command-name in transcript → marker present
reset_cache
write_transcript '{"type":"user","message":{"role":"user","content":"<command-name>/restart-plugins</command-name>"}}'
run_hook "{\"transcript_path\":\"$TMP/transcript.jsonl\",\"session_id\":\"sess-rs\"}"
assert_marker_present "[2] /restart-plugins command-name fires" "sess-rs"

# [3] prose mention without command-name tag → no marker
reset_cache
write_transcript '{"type":"user","message":{"role":"user","content":"the user wrote /reload-plugins in prose, but it was not a command"}}'
run_hook "{\"transcript_path\":\"$TMP/transcript.jsonl\",\"session_id\":\"sess-prose\"}"
assert_marker_absent "[3] prose mention without tag does not fire"

# [4] assistant content mentioning command (no user command-name) → no marker
reset_cache
write_transcript '{"type":"assistant","message":{"role":"assistant","content":"please run /reload-plugins"}}'
run_hook "{\"transcript_path\":\"$TMP/transcript.jsonl\",\"session_id\":\"sess-asst\"}"
assert_marker_absent "[4] assistant-only mention does not fire"

# [5] empty transcript → no marker
reset_cache
write_transcript ''
run_hook "{\"transcript_path\":\"$TMP/transcript.jsonl\",\"session_id\":\"sess-empty\"}"
assert_marker_absent "[5] empty transcript does not fire"

# [6] missing transcript_path → no marker
reset_cache
run_hook '{"session_id":"sess-no-path"}'
assert_marker_absent "[6] missing transcript_path does not fire"

# [7] nonexistent transcript file → no marker
reset_cache
run_hook "{\"transcript_path\":\"$TMP/does-not-exist.jsonl\",\"session_id\":\"sess-no-file\"}"
assert_marker_absent "[7] nonexistent transcript file does not fire"

# [8] path-traversal session_id rejected
reset_cache
write_transcript '{"type":"user","message":{"role":"user","content":"<command-name>/reload-plugins</command-name>"}}'
run_hook "{\"transcript_path\":\"$TMP/transcript.jsonl\",\"session_id\":\"../../etc/passwd\"}"
assert_no_path_escape "[8] path-traversal session_id rejected"

# [9] backslash session_id rejected
reset_cache
write_transcript '{"type":"user","message":{"role":"user","content":"<command-name>/reload-plugins</command-name>"}}'
run_hook "{\"transcript_path\":\"$TMP/transcript.jsonl\",\"session_id\":\"a\\\\b\"}"
assert_no_path_escape "[9] backslash session_id rejected"

# [10] empty session_id rejected
reset_cache
write_transcript '{"type":"user","message":{"role":"user","content":"<command-name>/reload-plugins</command-name>"}}'
run_hook "{\"transcript_path\":\"$TMP/transcript.jsonl\",\"session_id\":\"\"}"
assert_marker_absent "[10] empty session_id does not fire"

# [11] malformed stdin → exit 0, no marker
reset_cache
run_hook 'not even json{{'
rc=$?
[ $rc -eq 0 ] || { echo "FAIL [11] hook exit=$rc on malformed stdin"; FAIL=$((FAIL + 1)); }
assert_marker_absent "[11] malformed stdin → exit 0, no marker"

# [bonus] command-name buried in transcript with surrounding noise still matches
reset_cache
{
  echo '{"type":"user","message":{"role":"user","content":"earlier message"}}'
  echo '{"type":"assistant","message":{"role":"assistant","content":"some reply"}}'
  echo '{"type":"user","message":{"role":"user","content":"<command-name>/reload-plugins</command-name>\n            <command-message>reload-plugins</command-message>"}}'
} > "$TMP/transcript.jsonl"
run_hook "{\"transcript_path\":\"$TMP/transcript.jsonl\",\"session_id\":\"sess-bonus\"}"
assert_marker_present "[bonus] command-name in mixed transcript fires" "sess-bonus"

# [12] SIGPIPE+pipefail regression: when tail must write more after grep -q
# matches early, the broken `tail | grep -q` form under `set -o pipefail`
# loses the marker. grep -q exits on first match → tail's next write SIGPIPEs
# (exit 141) → pipefail propagates → if-condition evaluates false.
# Live evidence: 2026-04-28 trace from session fe8a6b58 captured tail50_match=2
# but NO_MATCH from the if-branch in the same script invocation. Fix uses
# process substitution so tail runs in a subshell whose exit doesn't propagate.
#
# Determinism: a single post-match line larger than the Linux pipe buffer
# (64KB) guarantees SIGPIPE. We place the pattern at line 151 (first in the
# tail-50 window) followed by one 256KB line — tail's write of that line
# always blocks/SIGPIPEs once grep -q has closed its read end.
reset_cache
{
  # 150 small prefix lines (outside tail-50 window — content irrelevant)
  for i in $(seq 1 150); do
    printf '{"type":"system","text":"prefix-%d"}\n' "$i"
  done
  # pattern at line 151 = first line of tail -n 50's output
  echo '{"type":"user","message":{"role":"user","content":"<command-name>/reload-plugins</command-name>"}}'
  # One giant line AFTER the match. 1MB, and the size is load-bearing — do NOT
  # trim it for speed. The old comment here said "256KB > 64KB pipe buffer —
  # guarantees SIGPIPE", which is the single-factor story HP-028 already
  # refutes: the buffer figure is not the threshold. Swept 2026-09-18, bulk
  # written after the match, everything else fixed:
  #
  #   after-match   ugrep   GNU grep
  #   64KB          0 0     0 0        <- BOTH silent: writer fits, nothing SIGPIPEs
  #   256KB         0 0     141 0      <- the old fixture lived HERE, engine-dependent
  #   512KB+        141 0   141 0      <- both fire
  #
  # At 256KB this fixture proved the regression only under GNU. Probes run as
  # `bash <probe>.sh` and do get GNU, so it was sound where it runs — but its
  # soundness rode on a threshold nobody had written down, and trimming the
  # filler would have slid it into the 64KB row where BOTH engines go quiet and
  # the fixture passes on broken code. 1MB clears both thresholds with margin.
  printf '{"type":"assistant","text":"giant-line %s"}\n' "$(head -c 1048576 /dev/zero | tr '\0' 'x')"
  # 48 small trailing lines to fill out tail-50
  for i in $(seq 1 48); do
    printf '{"type":"assistant","text":"trailing-%d"}\n' "$i"
  done
} > "$TMP/transcript.jsonl"
run_hook "{\"transcript_path\":\"$TMP/transcript.jsonl\",\"session_id\":\"sess-sigpipe\"}"
assert_marker_present "[12] post-match pipe-buffer overflow does not lose marker (SIGPIPE+pipefail regression)" "sess-sigpipe"

# [13]-[16] CC 2.1.337's in-session plugin turn-on. A plugin installed while a
# session is open raises "Turn on the plugin …? … This reloads your plugins, as
# /reload-plugins does."; "Turn it on" reloads with NO <command-name> tag and
# records one system/informational line instead. [13] is that line as CC wrote
# it (reports/2026-12-04-cc-2.1.337-version-triggers/, user-scope cell; only
# cwd shortened). The near-misses pin the anchor: the held answer ("Not now"
# → "<ids>: /reload-plugins to activate."), the same text outside a system
# entry, and the text not at the start of the content.
reset_cache
{
  echo '{"type":"user","message":{"role":"user","content":"say hi"}}'
  echo '{"parentUuid":"3b5bbdcd-fc7e-45f5-aa75-20b7cf89b2bd","isSidechain":false,"type":"system","subtype":"informational","content":"Plugins: hotload-marker@hotload-mkt installed and active.","isMeta":false,"timestamp":"2026-12-05T03:29:21.366Z","uuid":"f988ba46-f50e-42d4-bbca-2ba917ee7400","level":"notice","userType":"external","entrypoint":"cli","cwd":"/home/u/proj","sessionId":"e45cc3d6-dff8-48ec-adb8-6e422ed2bd64","version":"2.1.337","gitBranch":"HEAD"}'
  echo '{"type":"user","message":{"role":"user","content":"run the bash command true"}}'
} > "$TMP/transcript.jsonl"
run_hook "{\"transcript_path\":\"$TMP/transcript.jsonl\",\"session_id\":\"sess-turnon\"}"
rc=$?
[ $rc -eq 0 ] || { echo "FAIL [13] hook exit=$rc"; FAIL=$((FAIL + 1)); }
assert_marker_present "[13] 2.1.337 plugin turn-on line (system/informational \"Plugins: … installed and active.\") fires" "sess-turnon"

reset_cache
write_transcript '{"type":"system","subtype":"informational","content":"Plugins: hotload-marker@hotload-mkt: /reload-plugins to activate.","level":"notice","version":"2.1.337"}'
run_hook "{\"transcript_path\":\"$TMP/transcript.jsonl\",\"session_id\":\"sess-held\"}"
assert_marker_absent "[14] held answer (\"…: /reload-plugins to activate.\") does not fire"

reset_cache
write_transcript '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"Plugins: hotload-marker@hotload-mkt installed and active."}]}}'
run_hook "{\"transcript_path\":\"$TMP/transcript.jsonl\",\"session_id\":\"sess-quoted\"}"
assert_marker_absent "[15] turn-on text inside a user/tool_result entry does not fire"

reset_cache
write_transcript '{"type":"system","subtype":"informational","content":"Note: Plugins: hotload-marker@hotload-mkt installed and active.","level":"notice"}'
run_hook "{\"transcript_path\":\"$TMP/transcript.jsonl\",\"session_id\":\"sess-unanchored\"}"
assert_marker_absent "[16] turn-on text not at the start of the content does not fire"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
