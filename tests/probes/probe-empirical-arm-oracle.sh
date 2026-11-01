#!/usr/bin/env bash
# SAFE_FOR_LIVE: yes  (drives lib/empirical-arm-classify.sh on heredoc fixtures under
#   a mktemp root; runs run-empirical-arm.sh only up to its pre-flight / step-5 exits
#   with a STUB `claude` first on PATH and TMPDIR inside the root, so no Claude Code
#   child is ever spawned and the arm's own HOME/CLAUDE_CONFIG_DIR swap lands in the
#   root. Never touches live ~/.claude, ~/.ccs or the plugin cache.)
#
# Regression probe for the D-01 empirical arm's ORACLE (2026-09-19, H5 fork A1).
#
# THE DEFECT. `run-empirical-arm.sh` classified REFUTE from two signals — marker
# absent + SessionStart control fired — and printed its Stop-dispatch trace (8c)
# as advisory prose. Run without credentials, CC dispatches SessionStart, then
# ends the turn at `Could not resolve authentication method` BEFORE any Stop hook
# runs; the cache-only marker therefore CANNOT fire, and the arm still said
# `Suggested: REFUTE` (H5 run 1 on CC 2.1.278: 0 `Hook Stop (Stop)` lines).
# Vacuous-oracle class — the verdict was unreachable by the thing it claimed to
# measure.
#
# Arms:
#   1. fixtures — debug-file excerpts in the 2.1.278 line shape (H5 runs 1 and 2)
#   2. arm_stop_dispatched counts exactly the LINE-START `<ts> [DEBUG|ERROR] "Hook Stop (Stop) …`
#      records: 0 on the unauthenticated log, 6 on the authenticated one (5 error +
#      1 success); a SubagentStop line, a permission-rule ECHO whose rule text spells
#      the Stop line (the one settings-text carrier that reaches the debug file — H3),
#      and another hook record whose EMBEDDED output spells it (close-gate finding 1)
#      all count 0
#   3. arm_auth_failed: yes on run-1 shape, no on run-2 shape
#   4. NEGATIVE CONTROL — the pre-fix two-signal rule, reproduced inline, says
#      REFUTE on the run-1 inputs; the oracle says INCONCLUSIVE and names auth
#   5. POSITIVE — run-2 inputs (Stop lines present) → REFUTE with the exact write-result args
#   6. AFFIRM — a marker line wins regardless of the Stop count
#   7. control absent → INCONCLUSIVE carrying `--control-hook-fired no`
#   8. CREDENTIAL GATE — with the three credential vars unset the arm exits 2
#      before provisioning a sandbox; with a dummy value it passes the gate and
#      reaches its step-5 exit 3 (stub `claude` installs nothing) — the
#      discriminating pair, so the gate is shown to key on the variables
#   9. WIRING — the arm sources the lib, calls arm_classify, carries no inline
#      REFUTE assignment, and is tagged `# CC-STDERR-EXEMPT:` exactly once
#  10. CONTROL (D4, 2026-09-19) — CONTROL_FIRED keys on the dhx plugin's OWN
#      SessionStart beat record (session-start-schedule.sh since 2026-10-06) under $DHX_HOOKS_CACHE_DIR/session-start, never on a debug
#      line: a log carrying the `Hook SessionStart:startup (SessionStart) error:`
#      ENOENT line (what the old control read, satisfied by the sandbox's own
#      dhx-vitals-banner.sh miss — H3 cell E) with no beat → control no →
#      INCONCLUSIVE; a beat record → yes; the arm exports DHX_HOOKS_CACHE_DIR and
#      the beat writer's `_SCH_HB_DIR` honours it with the `/session-start` suffix
#  11. RE-STAMP POLICY (2026-09-24) — arm_restamp_owed's truth table (absent /
#      same / flip / inconclusive / malformed, frontmatter-only read); write-result
#      refuses a no-owed rewrite with rc 3 and writes nothing, judges a D-05-
#      downgraded `no` as inconclusive, writes on --restamp / a flip / no fixture;
#      the tracked fixture is untouched; the arm's Step 9 asks the same function
#  12. 2.1.284+ SHAPE (2026-09-29) — a failed hook logs at `[ERROR]` with a status
#      line; the 2.1.285 run's five Stop dispatches count 5 and classify REFUTE.
#      NEGATIVE CONTROL: the pre-fix `[DEBUG]`-anchored regex, reproduced inline,
#      counts 0 on the same log and classifies INCONCLUSIVE. `[ERROR]`-level
#      distractors (SubagentStop, rule echo, unquoted, embedded, `[WARN]`) count 0
#  13. SANDBOX DISPATCHERS (2026-10-09) — in the sandbox § 8 provisions, the manifest's
#      own SessionStart commands for session-start.sh and session-start-schedule.sh
#      (bash "$HOME/.claude/hooks/<name>" since 54feba99) resolve to the repo's
#      dispatchers, and nothing else is linked. NEGATIVE CONTROL: the pre-fix arm
#      leaves the sandbox home bare, and every resolve cell reds
#
# Backs docs/decisions.md 2026-09-19 "prompt-type Stop hooks block for real on
# 2.1.278; the D-01 arm needs credentials" row, the 2026-09-24 re-stamp-
# only-on-a-verdict-change row (§ 11), and the 2026-09-29 `[ERROR]`-level
# Stop-dispatch row (§ 12).
#
# Run: bash tests/probes/probe-empirical-arm-oracle.sh
set -uo pipefail

PROBE_ID="probe-empirical-arm-oracle"
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
ARM="$HERE/run-empirical-arm.sh"
LIB="$HERE/lib/empirical-arm-classify.sh"

PASS=0
FAIL=0
ok()  { printf 'OK   %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf 'FAIL %s\n' "$1"; FAIL=$((FAIL + 1)); }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$3', got '$2')"; fi; }

ROOT=$(mktemp -d -t "$PROBE_ID-XXXXXX")
[[ -n "$ROOT" && -d "$ROOT" ]] || { echo "FAIL fixture setup: mktemp -d failed for ROOT (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$ROOT"' EXIT

# shellcheck source=lib/empirical-arm-classify.sh
source "$LIB"

# ---------------------------------------------------------------------------
echo "### 1. fixtures (2.1.278 debug-file line shape, from H5 runs 1 and 2)"
# ---------------------------------------------------------------------------
SB='/tmp/claude-lane-0/dhx-cache-probe-FIXTUR/home'
UNAUTH="$ROOT/debug-unauth.log"
AUTH="$ROOT/debug-auth.log"
cat > "$UNAUTH" <<EOF
2026-09-20T01:43:15.001Z [DEBUG] Read hooks.json for plugin dhx (enabled=true): $REPO/dhx-plugin/plugins/dhx/hooks/hooks.json
2026-09-20T01:43:15.002Z [DEBUG] Registered 49 hooks from 1 plugins
2026-09-20T01:43:16.100Z [DEBUG] "Hook SessionStart:startup (SessionStart) error:\nbash: $SB/.claude/hooks/dhx-vitals-banner.sh: No such file or directory"
2026-09-20T01:43:16.400Z [DEBUG] "Hook SessionStart:startup (SessionStart) success:\n⚠ session-start child cc-circuit-breakers failed (rc=2)"
2026-09-20T01:43:19.000Z [DEBUG] [engine] turn 1 start
2026-09-20T01:43:19.100Z [DEBUG] "Hook UserPromptSubmit (UserPromptSubmit) error:\nbash: $SB/.claude/hooks/dhx-routing.sh: No such file or directory"
2026-09-20T01:43:19.382Z [ERROR] API error (attempt 1/11): Could not resolve authentication method. Expected one of apiKey, authToken, credentials, config, or profile to be set.
2026-09-20T01:43:19.390Z [DEBUG] [engine] turn 1 end (turns=1 usage in=0 out=0 api=0ms)
2026-09-20T01:43:19.500Z [DEBUG] "Hook SessionEnd (SessionEnd) error:\nbash: $SB/.claude/hooks/dhx-session-end.sh: No such file or directory"
EOF
{
  sed -n '1,6p' "$UNAUTH" | sed 's/01:43:1/01:46:5/'
  echo '2026-09-20T01:46:57.700Z [DEBUG] [engine] turn 1 end (turns=1 usage in=12 out=9 api=2388ms stop=end_turn resultLen=39)'
  for h in dhx-deferred-check dhx-test-gate dhx-milestone-close-blocker-check dhx-restart-plugins-stop dhx-execute-stop-review; do
    printf '2026-09-20T01:46:57.783Z [DEBUG] "Hook Stop (Stop) error:\\nbash: %s/.claude/hooks/%s.sh: No such file or directory"\n' "$SB" "$h"
  done
  echo '2026-09-20T01:46:57.800Z [DEBUG] "Hook Stop (Stop) success:\n"'
  echo '2026-09-20T01:46:58.000Z [DEBUG] "Hook SessionEnd (SessionEnd) error:\nbash: x: No such file or directory"'
} > "$AUTH"
# Distractors: a SubagentStop dispatch line, and the H3 carrier — a permission
# rule whose TEXT spells the Stop line, echoed verbatim on load.
DISTRACT="$ROOT/debug-distractors.log"
cat > "$DISTRACT" <<'EOF'
2026-09-20T01:46:50.000Z [DEBUG] Applying permission update: Adding 1 allow rule(s) to destination 'localSettings': ["Bash([DEBUG] \"Hook Stop (Stop) error: *)"]
2026-09-20T01:46:57.783Z [DEBUG] "Hook SubagentStop (SubagentStop) error:\nbash: x: No such file or directory"
2026-09-20T01:46:57.784Z [DEBUG] Hook Stop (Stop) error: not quoted, not a dispatch line
2026-09-20T01:46:55.234Z [DEBUG] "Hook SessionStart:startup (SessionStart) success:\n⚠ child printed: [DEBUG] \"Hook Stop (Stop) success:\" verbatim"
2026-09-20T01:46:55.235Z [DEBUG] "Hook SessionStart:startup (SessionStart) success:\n[DEBUG] "Hook Stop (Stop) success:\n (reviewer's constructed shape: inner quote NOT escaped)"
EOF
MARKER_ABSENT="$ROOT/marker-absent.log"       # never created
MARKER_FIRED="$ROOT/marker-fired.log"
echo '[2026-09-20T01:47:18Z] dhx-cache-probe-marker FIRED pid=1 cc_pid=2' > "$MARKER_FIRED"
chk "fixture: unauthenticated log has 0 verbatim Stop lines" "$(grep -c '"Hook Stop (Stop) ' "$UNAUTH")" 0
chk "fixture: authenticated log has 6 verbatim Stop lines (5 error + 1 success)" "$(grep -c '"Hook Stop (Stop) ' "$AUTH")" 6
chk "fixture: both logs carry the SessionStart error line (the old control's carrier)" \
    "$(cat "$UNAUTH" "$AUTH" | grep -c 'Hook SessionStart:startup (SessionStart) error:')" 2
chk "fixture: the rule-echo distractor spells the Stop line inside rule text (positive control for arm 2)" \
    "$(grep -c 'Hook Stop (Stop) error:' "$DISTRACT")" 2
chk "fixture: SessionStart records EMBED the Stop success line in their hook output (close-gate finding 1; CC-escaped and reviewer-literal shapes)" \
    "$(grep -c 'Hook Stop (Stop) success:' "$DISTRACT")" 2
chk "positive control: the PRE-fix unanchored regex counts the reviewer's embedded shape" \
    "$(grep -cE '\[DEBUG\] "Hook Stop \(Stop\) (success|error):' "$DISTRACT")" 1

# ---------------------------------------------------------------------------
echo "### 2. arm_stop_dispatched counts only the anchored 2.1.278 dispatch line"
# ---------------------------------------------------------------------------
chk "unauthenticated log → 0" "$(arm_stop_dispatched "$UNAUTH")" 0
chk "authenticated log → 6" "$(arm_stop_dispatched "$AUTH")" 6
chk "SubagentStop + rule-echo + unquoted + embedded-in-another-record distractors → 0" "$(arm_stop_dispatched "$DISTRACT")" 0
chk "missing file → 0, no error" "$(arm_stop_dispatched "$ROOT/nope.log" 2>&1)" 0

# ---------------------------------------------------------------------------
echo "### 3. arm_auth_failed"
# ---------------------------------------------------------------------------
chk "unauthenticated log → yes" "$(arm_auth_failed "$UNAUTH")" yes
chk "authenticated log → no"    "$(arm_auth_failed "$AUTH")" no
chk "arm_marker_fired absent → no"  "$(arm_marker_fired "$MARKER_ABSENT")" no
chk "arm_marker_fired present → yes" "$(arm_marker_fired "$MARKER_FIRED")" yes

# ---------------------------------------------------------------------------
echo "### 4. NEGATIVE CONTROL — the pre-fix two-signal rule vs the oracle, run-1 inputs"
# ---------------------------------------------------------------------------
# The rule the arm carried until 2026-09-19, verbatim in substance: it never
# looked at the Stop trace. If this ever stops saying REFUTE the fixture no
# longer reproduces the defect and arm 4 is measuring nothing.
legacy_classify() {  # <marker> <control>
  if [ "$1" = yes ]; then echo AFFIRM
  elif [ "$1" = no ] && [ "$2" = yes ]; then echo REFUTE
  else echo INCONCLUSIVE; fi
}
m=$(arm_marker_fired "$MARKER_ABSENT"); st=$(arm_stop_dispatched "$UNAUTH"); au=$(arm_auth_failed "$UNAUTH")
chk "pre-fix rule on run-1 inputs (marker=no, control=yes) → REFUTE  [the vacuous verdict]" "$(legacy_classify "$m" yes)" REFUTE
arm_classify "$m" yes "$st" "$au"
chk "oracle on the same inputs → INCONCLUSIVE" "$CLASS_VERDICT" INCONCLUSIVE
chk "oracle args carry inconclusive + control yes" "$CLASS_ARGS" "--cache-read-path inconclusive --control-hook-fired yes"
case "$CLASS_LABEL" in *authenticate*) ok "oracle label names the auth failure as the cause" ;; *) bad "oracle label does not name auth: $CLASS_LABEL" ;; esac
arm_classify no yes 0 no
chk "0 Stop lines without an auth line → still INCONCLUSIVE (Stop simply never dispatched)" "$CLASS_VERDICT" INCONCLUSIVE
case "$CLASS_LABEL" in *"0 Stop-dispatch lines"*) ok "label names the 0 Stop-dispatch count" ;; *) bad "label does not name the Stop count: $CLASS_LABEL" ;; esac

# ---------------------------------------------------------------------------
echo "### 5. POSITIVE — run-2 inputs (Stop dispatched) → REFUTE"
# ---------------------------------------------------------------------------
st=$(arm_stop_dispatched "$AUTH"); au=$(arm_auth_failed "$AUTH")
arm_classify "$m" yes "$st" "$au"
chk "oracle → REFUTE" "$CLASS_VERDICT" REFUTE
chk "REFUTE args are the write-result args" "$CLASS_ARGS" "--cache-read-path no --control-hook-fired yes"
case "$CLASS_LABEL" in *"6 source Stop hook(s) dispatched"*) ok "label carries the dispatched count" ;; *) bad "label lacks the count: $CLASS_LABEL" ;; esac
arm_classify no yes 1 no
chk "exactly 1 Stop line is enough (>= 1)" "$CLASS_VERDICT" REFUTE

# ---------------------------------------------------------------------------
echo "### 6. AFFIRM — marker wins"
# ---------------------------------------------------------------------------
arm_classify "$(arm_marker_fired "$MARKER_FIRED")" yes 6 no
chk "marker + Stop → AFFIRM" "$CLASS_VERDICT" AFFIRM
chk "AFFIRM args" "$CLASS_ARGS" "--cache-read-path yes --control-hook-fired yes"
arm_classify yes no 0 no
chk "marker without control → still AFFIRM (marker is the primary observable, D-04)" "$CLASS_VERDICT" AFFIRM
chk "…and the args report control no" "$CLASS_ARGS" "--cache-read-path yes --control-hook-fired no"

# ---------------------------------------------------------------------------
echo "### 7. control absent → INCONCLUSIVE"
# ---------------------------------------------------------------------------
arm_classify no no 6 no
chk "marker no + control no + Stop 6 → INCONCLUSIVE" "$CLASS_VERDICT" INCONCLUSIVE
chk "args carry control no" "$CLASS_ARGS" "--cache-read-path inconclusive --control-hook-fired no"
arm_classify no no 0 yes
chk "nothing fired → INCONCLUSIVE" "$CLASS_VERDICT" INCONCLUSIVE
arm_classify no yes garbage no
chk "non-numeric Stop count is treated as 0 → INCONCLUSIVE, never REFUTE" "$CLASS_VERDICT" INCONCLUSIVE

# ---------------------------------------------------------------------------
echo "### 8. CREDENTIAL GATE — the arm refuses before provisioning a sandbox"
# ---------------------------------------------------------------------------
STUB="$ROOT/stubbin"; mkdir -p "$STUB"
cat > "$STUB/claude" <<'EOF'
#!/usr/bin/env bash
# stub: answers --version; installs nothing; never spawns a session
case "${1:-}" in --version) echo "0.0.0 (stub)";; esac
exit 0
EOF
chmod +x "$STUB/claude"
export TMPDIR="$ROOT/tmp"; mkdir -p "$TMPDIR"
out=$(cd "$REPO" && PATH="$STUB:$PATH" env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u CLAUDE_CODE_OAUTH_TOKEN \
      bash "$ARM" 2>"$ROOT/gate.err"); rc=$?
chk "no credential → exit 2" "$rc" 2
case "$(cat "$ROOT/gate.err")" in *"no credential"*) ok "stderr names the missing credential" ;; *) bad "stderr does not name the credential: $(head -c 300 "$ROOT/gate.err")" ;; esac
case "$out" in *"=== 1. Sandbox"*) bad "a sandbox was provisioned before the gate" ;; *) ok "no sandbox banner — refused before provisioning" ;; esac
chk "no sandbox directory created under TMPDIR" "$(find "$TMPDIR" -maxdepth 1 -name 'dhx-cache-probe-*' | wc -l)" 0
# Discriminating pair: a (dummy) credential passes the gate and the arm proceeds
# to its step-5 exit 3 — the stub installed no cache manifest.
out=$(cd "$REPO" && PATH="$STUB:$PATH" ANTHROPIC_API_KEY=probe-dummy-not-a-key \
      bash "$ARM" 2>"$ROOT/pass.err"); rc=$?
chk "dummy credential → passes the gate, reaches step 5 (exit 3: no cache hooks.json)" "$rc" 3
case "$out" in *"=== 1. Sandbox"*) ok "sandbox banner printed — the gate keyed on the variable, not on the rest of pre-flight" ;; *) bad "no sandbox banner with a credential set" ;; esac
chk "the arm's sandbox landed under the probe's TMPDIR (cleaned by trap)" "$(find "$TMPDIR" -maxdepth 1 -name 'dhx-cache-probe-*' | wc -l)" 1
unset TMPDIR

# ---------------------------------------------------------------------------
echo "### 9. WIRING — the arm uses the lib and carries the measured tag"
# ---------------------------------------------------------------------------
chk "arm sources lib/empirical-arm-classify.sh" "$(grep -cE '^source .*lib/empirical-arm-classify.sh"?$' "$ARM")" 1
chk "arm calls arm_classify with four observations" "$(grep -cE '^arm_classify "\$MARKER_FIRED" "\$CONTROL_FIRED" "\$STOPS_DISPATCHED" "\$AUTH_FAILED"' "$ARM")" 1
chk "arm carries no inline REFUTE assignment (the pre-fix rule is gone)" "$(grep -c 'CLASS_LABEL="REFUTE' "$ARM")" 0
chk "arm is tagged # CC-STDERR-EXEMPT: exactly once" "$(grep -c '^# CC-STDERR-EXEMPT:' "$ARM")" 1
chk "arm no longer carries # CC-STDERR-UNMEASURED:" "$(grep -c '^# CC-STDERR-UNMEASURED:' "$ARM")" 0
chk "lib pins the LINE-ANCHORED Stop regex (DEBUG or ERROR level)" "$(grep -cF "ARM_STOP_RE='^[^ ]+ \\[(DEBUG|ERROR)\\] \"Hook Stop \\(Stop\\) (success|error):'" "$LIB")" 1
chk "arm's informational SessionStart listing reads both levels (a 2.1.284+ failed dispatcher logs at [ERROR])" \
    "$(grep -cF "grep -E '\\[(DEBUG|ERROR)\\] \"Hook SessionStart' \"\$DEBUG_LOG\"" "$ARM")" 1

# ---------------------------------------------------------------------------
echo "### 10. CONTROL (D4) — the beat record is the control, the debug line is not"
# ---------------------------------------------------------------------------
# The beat writer: the schedule pair hook, split out of session-start.sh on 2026-10-06
# (same manifest, same cache root, same record — only the file that writes it moved).
BEAT_WRITER="$REPO/dhx-plugin/plugins/dhx/hooks/session-start-schedule.sh"
BEAT="$ROOT/hooks-cache/session-start"
chk "no cache dir → no" "$(arm_control_fired "$BEAT")" no
mkdir -p "$BEAT/058549d3851b258a"
chk "session dir without a record → no" "$(arm_control_fired "$BEAT")" no
printf '{"schema_version":2,"kind":"event","leg":"session-start","fired_at":"2026-09-20T02:13:52Z","event_hash":"ba591e36da01e388","session_hash_stdin":"058549d3851b258a","session_hash_env":"058549d3851b258a"}\n' \
  > "$BEAT/058549d3851b258a/ba591e36da01e388.1789870432005.4242.17.json"
chk "beat record present → yes" "$(arm_control_fired "$BEAT")" yes
chk "empty arg → no" "$(arm_control_fired "")" no
# The H3 cell-E carrier: the sandbox's own ENOENT line is in BOTH fixture logs,
# and the old control read it as yes. With no beat the oracle says control no.
chk "fixture logs carry the old control's carrier (positive control for this arm)" \
    "$(grep -c 'Hook SessionStart:startup (SessionStart) error:' "$UNAUTH")" 1
arm_classify "$(arm_marker_fired "$MARKER_ABSENT")" "$(arm_control_fired "$ROOT/no-such-cache")" "$(arm_stop_dispatched "$AUTH")" no
chk "SessionStart error line + 6 Stop lines + NO beat → INCONCLUSIVE (control no)" "$CLASS_VERDICT" INCONCLUSIVE
chk "…args carry control no" "$CLASS_ARGS" "--cache-read-path inconclusive --control-hook-fired no"
case "$CLASS_LABEL" in *"beat record"*) ok "label names the missing beat record" ;; *) bad "label does not name the beat: $CLASS_LABEL" ;; esac
arm_classify no "$(arm_control_fired "$BEAT")" "$(arm_stop_dispatched "$AUTH")" no
chk "same log WITH the beat → REFUTE" "$CLASS_VERDICT" REFUTE
# wiring: arm ↔ beat writer agree on the env var and the suffix
chk "arm exports DHX_HOOKS_CACHE_DIR into the sandbox" "$(grep -cE '^export DHX_HOOKS_CACHE_DIR="\$SANDBOX/hooks-cache"$' "$ARM")" 1
chk "arm reads CONTROL_DIR=\$DHX_HOOKS_CACHE_DIR/session-start" "$(grep -cE '^CONTROL_DIR="\$DHX_HOOKS_CACHE_DIR/session-start"$' "$ARM")" 1
chk "arm sets CONTROL_FIRED from arm_control_fired only" "$(grep -cE '^CONTROL_FIRED=\$\(arm_control_fired "\$CONTROL_DIR"\)$' "$ARM")" 1
chk "arm no longer derives CONTROL_FIRED from a debug-file grep" "$(grep -cE 'grep -q?E "session-start\|SessionStart"' "$ARM")" 0
chk "beat writer's root honours DHX_HOOKS_CACHE_DIR first (the arm's export wins)" \
    "$(grep -cF 'if [ -n "${DHX_HOOKS_CACHE_DIR:-}" ]; then _SCH_HB_ROOT="$DHX_HOOKS_CACHE_DIR"' "$BEAT_WRITER")" 1
chk "beat writer's _SCH_HB_DIR is that root with the /session-start suffix" \
    "$(grep -cF '_SCH_HB_DIR="$_SCH_HB_ROOT/session-start"' "$BEAT_WRITER")" 1
chk "beat writer writes the record as <dir>/<session16>/<event>.<ms>.<pid>.<nonce>.json" \
    "$(grep -cF '_SCH_REC_F="$_SCH_REC_DIR/$_SCH_REC_STEM.json"' "$BEAT_WRITER")" 1
chk "beat writer's file stem is <event>.<ms>.<pid>.<nonce>" \
    "$(grep -cF '_SCH_REC_STEM="$_SCH_EV_NAME.$_SCH_MS.$$.$RANDOM"' "$BEAT_WRITER")" 1

# ---------------------------------------------------------------------------
echo "### 11. RE-STAMP POLICY (2026-09-24) — the fixture records the last verdict CHANGE"
# ---------------------------------------------------------------------------
STALE="$HERE/probe-plugin-cache-staleness.sh"
REAL_FIX="$REPO/tests/probes/fixtures/10.1-D-01-RESULT.md"
REAL_SHA=$(sha256sum "$REAL_FIX" | cut -d' ' -f1)
# The body quotes a DIFFERENT value in prose: the lib must read the frontmatter key only.
mkfix() { printf -- '---\ncache_read_path: %s\ncc_version: 2.1.281 (Claude Code)\n---\nprose: cache_read_path: yes\n' "$2" > "$1"; }
restamp() { arm_restamp_owed "$1" "$2"; echo "$?:$RESTAMP_OWED/$RESTAMP_RECORDED"; }
F="$ROOT/fixture.md"
chk "no fixture → owed (first write)" "$(restamp "$ROOT/none.md" no)" "0:yes/absent"
mkfix "$F" no
chk "recorded no, run no → not owed (frontmatter read, body prose ignored)" "$(restamp "$F" no)" "0:no/no"
chk "recorded no, run yes → owed (a real flip)" "$(restamp "$F" yes)" "0:yes/no"
chk "recorded no, run inconclusive → not owed (instrument failure, not a verdict)" "$(restamp "$F" inconclusive)" "0:no/no"
mkfix "$F" inconclusive
chk "recorded inconclusive, run no → owed (first conclusive verdict)" "$(restamp "$F" no)" "0:yes/inconclusive"
chk "recorded inconclusive, run inconclusive → not owed" "$(restamp "$F" inconclusive)" "0:no/inconclusive"
mkfix "$F" maybe
chk "malformed recorded value → owed (the rewrite repairs it)" "$(restamp "$F" no)" "0:yes/malformed"
chk "bad new value → rc 2" "$(restamp "$F" maybe | cut -d: -f1)" 2

# End to end: write-result's guard, through the CC_D01_RESULT_ARTIFACT test seam.
wr() {
  CC_D01_RESULT_ARTIFACT="$1" bash "$STALE" write-result --cache-read-path "$2" --control-hook-fired "$3" \
    --cc-version "9.9.9 (Claude Code)" --evidence e --evidence-debug d --cache-manifest-path c \
    --live-manifest-path l --marker-log-path m "${@:4}" >/dev/null 2>"$ROOT/wr.err"
  echo $?
}
mkfix "$F" no; cp "$F" "$ROOT/before.md"
chk "write-result, same verdict → refused rc 3" "$(wr "$F" no yes)" 3
chk "…and wrote nothing" "$(cmp -s "$F" "$ROOT/before.md" && echo same)" same
chk "…and says why" "$(grep -c 'REFUSED — no write owed' "$ROOT/wr.err")" 1
chk "write-result, 'no' with control NOT fired (D-05 downgrades it to inconclusive) → refused rc 3" "$(wr "$F" no no)" 3
chk "write-result, inconclusive over a recorded verdict → refused rc 3" "$(wr "$F" inconclusive yes)" 3
chk "…fixture still unchanged after all three refusals" "$(cmp -s "$F" "$ROOT/before.md" && echo same)" same
chk "write-result --restamp, same verdict → written rc 0" "$(wr "$F" no yes --restamp)" 0
chk "…with the new cc_version" "$(grep -c '^cc_version: 9.9.9 (Claude Code)$' "$F")" 1
mkfix "$F" no
chk "write-result, a real flip (no → yes) → written rc 0" "$(wr "$F" yes yes)" 0
chk "…records the flip" "$(awk '/^---$/{n++; next} n==1 && /^cache_read_path: /{print $2; exit}' "$F")" yes
rm -f "$F"
chk "write-result, no fixture → written rc 0" "$(wr "$F" no yes)" 0
chk "…and the written body states the last-verdict-CHANGE contract" "$(grep -c 'records the last verdict CHANGE' "$F")" 1
chk "the tracked fixture was never touched (the seam did not leak)" "$(sha256sum "$REAL_FIX" | cut -d' ' -f1)" "$REAL_SHA"
# The sha cell alone passes when a leak rewrites byte-identical content (a prior leak in the
# same second — observed in the negative control); the probe's own stamp cannot be there.
chk "…and carries none of this section's cc_version stamp" "$(grep -c '^cc_version: 9.9.9' "$REAL_FIX")" 0
# Wiring: one rule, two consumers, and the guard judges the post-override value.
chk "arm maps REFUTE → no before asking" "$(grep -cF 'REFUTE) NEW_CRP=no' "$ARM")" 1
chk "arm's Step 9 asks arm_restamp_owed" "$(grep -cF 'arm_restamp_owed "$RESULT_FIXTURE" "$NEW_CRP"' "$ARM")" 1
chk "arm no longer prints the unconditional write-result step" "$(grep -c 'run write-result (substitute classification if needed)' "$ARM")" 0
g_line=$(grep -nF 'arm_restamp_owed "$RESULT_ARTIFACT" "$cache_read_path"' "$STALE" | cut -d: -f1)
o_line=$(grep -nF 'cache_read_path="inconclusive"' "$STALE" | head -1 | cut -d: -f1)
chk "write-result's guard sits AFTER the D-05 downgrade" "$([ -n "$g_line" ] && [ -n "$o_line" ] && [ "$g_line" -gt "$o_line" ] && echo after)" after

# ---------------------------------------------------------------------------
echo "### 12. 2.1.284+ SHAPE — a failed hook logs at [ERROR] with a status line (2.1.285 run)"
# ---------------------------------------------------------------------------
# 2.1.284: "failed hooks now also log their status code". A failed hook's record moved
# from `[DEBUG] "Hook Stop (Stop) error:\nbash: …` to `[ERROR] "Hook Stop (Stop) error:
# status code 127\nstderr:\nbash: …`. The 2.1.285 credentialed run dispatched five source
# Stop hooks in exactly that shape, the `[DEBUG]`-anchored regex counted 0, and the arm
# printed INCONCLUSIVE on a run whose hand-read was REFUTE
# (reports/2026-09-29-cc-2.1.285-version-triggers/, debug-file lines 299-307). Excerpt
# below keeps the run's shape: `[ERROR]` failures, `[DEBUG]` successes, and the
# `Hook output does not start with {` line CC writes before each record.
AUTH285="$ROOT/debug-auth-2.1.285.log"
SB285='/tmp/claude-lane-3937/dhx-cache-probe-1QVe2l/home'
{
  printf '2026-09-29T20:05:41.066Z [ERROR] "Hook SessionStart:startup (SessionStart) error: status code 127\\nstderr:\\nbash: %s/.claude/hooks/dhx-vitals-banner.sh: No such file or directory"\n' "$SB285"
  echo '2026-09-29T20:05:41.385Z [DEBUG] "Hook SessionStart:startup (SessionStart) success:\nstdout:\nWorking tree has 164 uncommitted changes (0 modified, 164 untracked)"'
  printf '2026-09-29T20:05:41.428Z [ERROR] "Hook UserPromptSubmit (UserPromptSubmit) error: status code 127\\nstderr:\\nbash: %s/.claude/hooks/dhx-routing.sh: No such file or directory"\n' "$SB285"
  for h in dhx-deferred-check dhx-milestone-close-blocker-check dhx-execute-stop-review dhx-test-gate dhx-restart-plugins-stop; do
    echo '2026-09-29T20:05:43.629Z [DEBUG] Hook output does not start with {, treating as plain text'
    printf '2026-09-29T20:05:43.629Z [ERROR] "Hook Stop (Stop) error: status code 127\\nstderr:\\nbash: %s/.claude/hooks/%s.sh: No such file or directory"\n' "$SB285" "$h"
  done
  echo '2026-09-29T20:05:43.638Z [DEBUG] [engine] turn 1 end (turns=1 usage in=10 out=114 cost=$0.0397 api=2157ms stop=end_turn resultLen=75)'
} > "$AUTH285"
# Distractors in the 2.1.285 shape: the same five non-dispatch carriers as § 1, now at
# [ERROR], plus a `[WARN]` record — the level set is pinned to the two MEASURED levels, so
# an unmeasured one reads 0 → INCONCLUSIVE (the safe direction) until it is measured.
DISTRACT285="$ROOT/debug-distractors-2.1.285.log"
cat > "$DISTRACT285" <<'EOF'
2026-09-29T20:05:40.000Z [DEBUG] Applying permission update: Adding 1 allow rule(s) to destination 'localSettings': ["Bash([ERROR] \"Hook Stop (Stop) error: status code *)"]
2026-09-29T20:05:43.629Z [ERROR] "Hook SubagentStop (SubagentStop) error: status code 127\nstderr:\nbash: x: No such file or directory"
2026-09-29T20:05:43.630Z [ERROR] Hook Stop (Stop) error: status code 127, not quoted, not a dispatch line
2026-09-29T20:05:41.429Z [ERROR] "Hook UserPromptSubmit (UserPromptSubmit) error: status code 1\nstderr:\n[ERROR] "Hook Stop (Stop) error: status code 127\n (embedded, inner quote NOT escaped)"
2026-09-29T20:05:43.631Z [WARN] "Hook Stop (Stop) error: status code 127\nstderr:\nbash: x: No such file or directory"
EOF
PRE285_RE='^[^ ]+ \[DEBUG\] "Hook Stop \(Stop\) (success|error):'   # ARM_STOP_RE until 2026-09-29, verbatim
chk "fixture: the 2.1.285 log has 5 verbatim [ERROR] Stop dispatch lines" \
    "$(grep -c '^[^ ]* \[ERROR\] "Hook Stop (Stop) error: status code 127' "$AUTH285")" 5
chk "fixture: every 2.1.285 distractor spells the Stop record (positive control for the 0 below)" \
    "$(grep -c 'Hook Stop (Stop) error: status code' "$DISTRACT285")" 4
chk "NEGATIVE CONTROL: the pre-fix [DEBUG]-anchored regex counts 0 on the 2.1.285 log" \
    "$(grep -cE "$PRE285_RE" "$AUTH285")" 0
arm_classify no yes "$(grep -cE "$PRE285_RE" "$AUTH285")" "$(arm_auth_failed "$AUTH285")"
chk "…and so classifies the run INCONCLUSIVE  [the 2.1.285 break]" "$CLASS_VERDICT" INCONCLUSIVE
chk "arm_stop_dispatched on the 2.1.285 log → 5" "$(arm_stop_dispatched "$AUTH285")" 5
chk "arm_auth_failed on the 2.1.285 log → no" "$(arm_auth_failed "$AUTH285")" no
arm_classify "$(arm_marker_fired "$MARKER_ABSENT")" yes "$(arm_stop_dispatched "$AUTH285")" "$(arm_auth_failed "$AUTH285")"
chk "oracle on the 2.1.285 inputs → REFUTE (matches the recorded hand-read)" "$CLASS_VERDICT" REFUTE
case "$CLASS_LABEL" in *"5 source Stop hook(s) dispatched"*) ok "label carries the 5 dispatched" ;; *) bad "label lacks the count: $CLASS_LABEL" ;; esac
chk "[ERROR]-level SubagentStop + rule-echo + unquoted + embedded + [WARN] distractors → 0" \
    "$(arm_stop_dispatched "$DISTRACT285")" 0
cat "$AUTH" "$AUTH285" > "$ROOT/debug-mixed.log"
chk "both levels in one file (2.1.278 [DEBUG] 6 + 2.1.285 [ERROR] 5) → 11" "$(arm_stop_dispatched "$ROOT/debug-mixed.log")" 11

# ---------------------------------------------------------------------------
echo "### 13. SANDBOX DISPATCHERS (2026-10-09) — the manifest's SessionStart dispatchers resolve in the sandbox home"
# ---------------------------------------------------------------------------
# 54feba99 re-registered the plugin dir's two dispatchers as bash "$HOME/.claude/hooks/<name>". The
# arm swaps HOME for a bare sandbox home, so the control's beat writer exited 127 and the 2.1.296 run
# was INCONCLUSIVE by construction. Judged on the sandbox § 8's dummy-credential run provisioned and
# left under the probe's TMPDIR, against the manifest's OWN SessionStart command strings, so a future
# re-wiring is followed rather than restated.
MANIFEST13="$REPO/dhx-plugin/plugins/dhx/hooks/hooks.json"
SB13=$(find "$ROOT/tmp" -maxdepth 1 -name 'dhx-cache-probe-*' 2>/dev/null | head -1)
chk "§ 8 left one arm sandbox home to inspect" "$( [ -n "$SB13" ] && [ -d "$SB13/home" ] && echo yes || echo no)" yes
for d13 in session-start.sh session-start-schedule.sh; do
  cmd13=$(jq -r --arg d "$d13" '.hooks.SessionStart[].hooks[].command | select(endswith("/hooks/" + $d + "\""))' "$MANIFEST13")
  chk "manifest registers $d13 exactly once" "$(printf '%s\n' "$cmd13" | grep -c .)" 1
  p13=$(printf '%s' "$cmd13" | sed -E 's/^bash "(.*)"$/\1/')
  p13=${p13//'$HOME'/$SB13/home}
  p13=${p13//'${CLAUDE_PLUGIN_ROOT}'/$REPO/dhx-plugin/plugins/dhx}
  chk "$d13: the manifest's command resolves inside the sandbox home" "$( [ -f "$p13" ] && echo yes || echo no)" yes
  chk "$d13: …to the repo's dispatcher (what a real home's link names)" \
      "$(readlink -f "$p13")" "$(readlink -f "$REPO/dhx-plugin/plugins/dhx/hooks/$d13")"
done
chk "the sandbox home links nothing else (8c counts the absent hooks' Stop records)" \
    "$(find "$SB13/home/.claude/hooks" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')" 2

echo "---"
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
