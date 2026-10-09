#!/usr/bin/env bash
#
# probe-pkg-install-filter.sh — regression probe for the package-install
#   output-reducer (dhx/dhx-pkg-install-filter.sh + dhx/dhx-pkg-install-summarize.sh).
#
# SAFE_FOR_LIVE: yes
#
# Invariants exercised (the reducer's behavioral contract):
#   1. SUMMARIZER (success compactor, stdin fixtures): keeps the success summary,
#      collapses npm `warn deprecated` / yarn `warning` to a count, drops
#      progress/funding/fetch noise, keeps `time` output, ALWAYS emits a positive
#      PASS signal, and tail-dumps unrecognized success output (never silent).
#   2. CLASSIFIER (PostToolUse JSON in, decision out): reduces only a single clean
#      install-class invocation — at the command head after env assignments and
#      the command-prefix wrapper set are peeled — and emits {} for non-installs,
#      run scripts, compound/piped/redirected commands, output-shaping flags, and
#      an install token in argument position.
#   3. OUTPUT CONTRACT (HP-074): the reply is a schema-matching Bash output object
#      — the ORIGINAL tool_response with only .stdout (the summary) and .stderr
#      (cleared; it was folded into the summary) overridden — and it never carries
#      updatedInput or a permission decision, so the call's tool_input (timeout,
#      run_in_background, …) is untouched by construction.
#   4. STRUCTURAL GATES: {} for anything but a foreground, completed PostToolUse:Bash
#      result — a PreToolUse or PostToolUseFailure payload, a backgrounded / interrupted
#      / image / persisted-to-disk result, a non-Bash tool, bad JSON, a missing summarizer.
#   5. WIRING: registered on PostToolUse:Bash only (never PreToolUse, never
#      PostToolUseFailure), and the only updatedToolOutput producer the manifest
#      routes to PostToolUse:Bash (two would race last-write-wins).
#
# The live half — CC actually replacing an exit-0 result and routing a failure raw
# past the hook — is the HP-074 observer, .inactive/probe-posttooluse-updatedtooloutput-contract.sh.
#
# Backs: docs/decisions.md 2026-10-02 "pkg-install reducer moves to PostToolUse" row
#   (+ the 2026-05-31 package-install output-reducer row), HP-040, HP-074.
# Mirrors the forgefinder ff-test-output-filter.test.js assertion template (17 cases).
#
# How to run: bash tests/probes/probe-pkg-install-filter.sh
# Output: OK/FAIL per assertion + "N passed, M failed" summary; non-zero on any fail.
#
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
FILTER="$ROOT/dhx/dhx-pkg-install-filter.sh"
SUMMARIZE="$ROOT/dhx/dhx-pkg-install-summarize.sh"
MANIFEST="$ROOT/dhx-plugin/plugins/dhx/hooks/hooks.json"

PASS=0; FAIL=0
ck() { if [ "$1" -eq 0 ]; then printf 'OK   %s\n' "$2"; PASS=$((PASS+1)); else printf 'FAIL %s\n' "$2"; FAIL=$((FAIL+1)); fi; }

# PostToolUse payload for a completed foreground Bash call. Carries the optional
# Bash input fields every real call can carry, and the Bash output shape CC sends
# (2.1.288: {stdout, stderr, interrupted, isImage, noOutputExpected}).
#   $1 command  $2 stdout  $3 stderr (default empty)
j() {
  jq -nc --arg c "$1" --arg o "${2-added 2 packages, and audited 3 packages in 401ms}" --arg e "${3:-}" '{
    hook_event_name:"PostToolUse", tool_name:"Bash", tool_use_id:"toolu_probe",
    tool_input:{command:$c, timeout:600000, description:"probe payload"},
    tool_response:{stdout:$o, stderr:$e, interrupted:false, isImage:false, noOutputExpected:false}}'
}
reduce() { bash "$FILTER"; }                       # payload on stdin -> hook reply
out_of() { j "$@" | reduce | jq -r '.hookSpecificOutput.updatedToolOutput.stdout // "NOOP"'; }
fires()  { [ "$(out_of "$1" | head -n 1 | cut -c1-26)" = "[pkg-install-filter] PASS:" ]; }
has()  { grep -qF -- "$2" <<<"$1"; }   # literal substring present
hasnt() { ! grep -qF -- "$2" <<<"$1"; }

TMP=$(mktemp -d)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed (TMPDIR='${TMPDIR-}') — the missing-summarizer case would write a hook copy into the current directory"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

# ============================ (1) SUMMARIZER ===============================
echo "=== summarizer: npm small install (already terse — both lines kept) ==="
NPM_SMALL=$'added 2 packages, and audited 3 packages in 401ms\n\nfound 0 vulnerabilities'
out=$(printf '%s\n' "$NPM_SMALL" | bash "$SUMMARIZE")
has "$out" "PASS:";                       ck $? "npm-small: announces PASS"
has "$out" "added 2 packages";            ck $? "npm-small: keeps the added/audited summary"
has "$out" "found 0 vulnerabilities";     ck $? "npm-small: keeps the vulnerabilities line"

echo "=== summarizer: npm large install (collapse deprecations, drop funding) ==="
NPM_LARGE=$'npm warn deprecated rimraf@3.0.2: no longer supported\nnpm warn deprecated inflight@1.0.6: leaks memory\nnpm warn deprecated glob@7.2.3: no longer supported\n\nadded 215 packages, and audited 216 packages in 12s\n\n47 packages are looking for funding\n  run `npm fund` for details\n\nfound 0 vulnerabilities'
out=$(printf '%s\n' "$NPM_LARGE" | bash "$SUMMARIZE")
has "$out" "added 215 packages";          ck $? "npm-large: keeps the summary line"
has "$out" "found 0 vulnerabilities";     ck $? "npm-large: keeps the vulnerabilities line"
has "$out" "npm warn deprecated (x3)";    ck $? "npm-large: collapses 3 deprecations to a count"
hasnt "$out" "rimraf@3.0.2";              ck $? "npm-large: individual deprecated lines NOT surfaced"
hasnt "$out" "looking for funding";       ck $? "npm-large: funding noise dropped"
hasnt "$out" "npm fund";                  ck $? "npm-large: 'run npm fund' noise dropped"

echo "=== summarizer: pip install (keep Successfully, drop Collecting/cached) ==="
PIP_OK=$'Collecting six\n  Using cached six-1.17.0-py2.py3-none-any.whl.metadata (1.7 kB)\nUsing cached six-1.17.0-py2.py3-none-any.whl (11 kB)\nInstalling collected packages: six\nSuccessfully installed six-1.17.0'
out=$(printf '%s\n' "$PIP_OK" | bash "$SUMMARIZE")
has "$out" "Successfully installed six-1.17.0"; ck $? "pip: keeps Successfully installed"
hasnt "$out" "Collecting six";            ck $? "pip: drops Collecting"
hasnt "$out" "Using cached";              ck $? "pip: drops Using cached"
hasnt "$out" "Installing collected packages"; ck $? "pip: drops Installing collected packages"

echo "=== summarizer: pip WARNING kept ==="
PIP_WARN=$'Collecting six\nWARNING: You are using pip version 24.0; however, version 25.0 is available.\nSuccessfully installed six-1.17.0'
out=$(printf '%s\n' "$PIP_WARN" | bash "$SUMMARIZE")
has "$out" "WARNING: You are using pip";  ck $? "pip: keeps ^WARNING: advisory"
has "$out" "Successfully installed";      ck $? "pip: still keeps Successfully installed"

echo "=== summarizer: \`time <install>\` keeps the timing the caller asked for ==="
TIMED=$'Collecting six\nSuccessfully installed six-1.17.0\n\nreal\t0m1.234s\nuser\t0m0.901s\nsys\t0m0.100s'
out=$(printf '%s\n' "$TIMED" | bash "$SUMMARIZE")
has "$out" $'real\t0m1.234s';             ck $? "time: keeps real"
has "$out" $'sys\t0m0.100s';              ck $? "time: keeps sys"
hasnt "$out" "Collecting six";            ck $? "time: still drops the install noise"

echo "=== summarizer: unrecognized success output -> raw tail, never silent ==="
WEIRD=$'some unmodeled tool output\nthat matches no summary shape\nfinal line'
out=$(printf '%s\n' "$WEIRD" | bash "$SUMMARIZE")
has "$out" "no recognized summary line";  ck $? "unrecognized: warns + dumps raw tail"
has "$out" "final line";                  ck $? "unrecognized: surfaces the raw tail content"

echo "=== summarizer: empty input -> explicit message, never silent ==="
out=$(printf '' | bash "$SUMMARIZE")
has "$out" "no output";                   ck $? "empty: explicit 'no output' message"

# ============================ (2) CLASSIFIER ===============================
echo "=== classifier: candidates across managers (bare, path-prefixed, env/whitespace-prefixed) ==="
for c in "npm install" "npm i" "npm ci" "pnpm install" "pnpm add lodash" "yarn" "yarn add react" \
         "yarn --frozen-lockfile" \
         "pip install requests" "pip3 install -r requirements.txt" \
         "python3 -m pip install six" "uv pip install ruff" \
         "/home/u/.venv/bin/pip install six" "./venv/bin/pip install -r reqs.txt" \
         "../env/bin/pip3 install ruff" "/opt/py/bin/python3 -m pip install six" \
         "/usr/local/bin/npm install" \
         "FOO=bar pip install six" "FOO=bar BAZ=qux npm ci" "  pip install six"; do
  fires "$c"; ck $? "candidate reduces: $c"
done

echo "=== classifier: command-prefix wrappers are peeled (coverage restored 2026-10-02) ==="
# The ten shapes measured regressing on 2026-08-23, when head-anchoring was
# introduced for producer disjointness and only env assignments were stripped
# (.planning/backlog/2026-08-23-pkg-install-filter-command-prefix-coverage.md).
# On the output side the reducer emits no updatedInput, so peeling a wrapper can
# no longer create a race with dhx-pytest-cgroup-cap.sh.
for c in "sudo pip install six" "timeout 600 pip install six" "time pip install six" \
         "env pip install six" "nice -n 10 npm install" "nohup npm install" \
         "command pip install six" "stdbuf -oL pip install six" \
         "poetry run pip install six" "uv run pip install six"; do
  fires "$c"; ck $? "wrapper peeled (measured regression restored): $c"
done
# Each wrapper's own argument grammar: an option that takes a value consumes the
# next word; clustered/attached values and `--opt=value` are one word.
for c in "sudo -E pip install six" "sudo -u root -H pip install six" "sudo --preserve-env=PATH npm ci" \
         "sudo -- pip install six" \
         "timeout --preserve-status 600 pip install six" "timeout -k 5 -s KILL 10m npm ci" \
         "timeout 1.5h pip install six" \
         "time -p npm install" "/usr/bin/time -o /tmp/t pip install six" \
         "env -i FOO=1 pip install six" "env -u PYTHONPATH pip install six" \
         "nice -5 npm install" "nice --adjustment=5 npm install" \
         "command -p pip install six" "stdbuf -o L pip install six" "stdbuf -i0 -oL -eL npm install" \
         "uv run --with ruff pip install six" "uv run -p 3.12 python -m pip install six" \
         "/usr/bin/sudo pip install six" \
         "FOO=1 sudo -E BAR=2 timeout 60 nice -n 5 pip install six"; do
  fires "$c"; ck $? "wrapper grammar: $c"
done
# Short-option clusters are read letter by letter, as getopt reads them: the
# first value-taking letter takes the rest of the word, or the NEXT word when it
# ends the cluster. Close review round 1 of the 2026-08-23 prefix brief found
# `/usr/bin/time -po FILE` and `sudo -Eu root` dropping the cluster without its
# value, so FILE / root blocked the install head.
for c in "/usr/bin/time -po /dev/null pip install six" "/usr/bin/time -ao /tmp/t npm install" \
         "sudo -Eu root pip install six" "sudo -Eu root -H pip install six" "sudo -uroot pip install six" \
         "sudo -Eg wheel npm ci" "timeout -sKILL 60 pip install six" "nice -n10 npm install" \
         "env -iu PYTHONPATH pip install six"; do
  fires "$c"; ck $? "clustered option takes its value: $c"
done
# A value is one SHELL word: quotes and backslash escapes keep its spaces inside
# it (round 2 of the same close: `time -pf "%e seconds"` consumed only `"%e`).
# Long options may be abbreviated to any unambiguous prefix, as getopt_long
# accepts (`--form` is `--format`).
for c in '/usr/bin/time -pf "%e seconds" pip install six' "/usr/bin/time -f '%e s' npm install" \
         '/usr/bin/time -f %e\ s pip install six' '/usr/bin/time --format="%e s" pip install six' \
         '/usr/bin/time -o "/tmp/my log" pip install six' 'FOO="a b" pip install six' \
         'sudo -u "root" pip install six' "sudo --prompt 'pw for %u: ' pip install six" \
         '/usr/bin/time --form "%e s" pip install six' "timeout --sig KILL 60 pip install six" \
         "stdbuf --out L pip install six" "nice --adj 5 npm install"; do
  fires "$c"; ck $? "quoted value / abbreviated long option: $c"
done

echo "=== classifier: no-op cases (emit {}) ==="
for c in "ls -la" "npm test" "npm run build" "npm run install" "pip download six" \
         "npm install foo | tail -5" "npm install > out.txt" "cd app && npm install" \
         "npm install --silent" "pip install --dry-run six" "pip install --help" \
         "npm install --json" "echo \$(npm install)" \
         "/opt/py/bin/python3 script.py" "/home/u/.venv/bin/pip download six" \
         "pip install six 2>&1" "/home/u/.venv/bin/pip install six 2>&1" "/usr/bin/yarn"; do
  [ "$(out_of "$c")" = "NOOP" ]; ck $? "no-op: $c"
done

echo "=== classifier: compound commands are never summarized (bare & / parens / newline) ==="
# The summarizer models install output only: a compound command's other half would
# be summarized as install noise. A newline separates commands exactly like `;`.
for c in "pip install six & pytest" "npm install & pytest" \
         "pip install -e . & pytest tests/" "(pip install six)" \
         "pip install six ( x )" "npm install &" \
         "$(printf 'pytest\npip install six')" "$(printf 'pip install -e .\npytest')" \
         "$(printf 'set -e\npip install six\npytest')" "$(printf 'npm install\npytest tests/')"; do
  [ "$(out_of "$c")" = "NOOP" ]; ck $? "compound bail: $(printf '%s' "$c" | tr '\n' '|')"
done

echo "=== classifier: an install token in ARGUMENT position is not an install ==="
for c in "echo pip install six" "pytest tests/ pip install" \
         "pytest --rootdir=/x/npm i" "pytest /x/yarn add" \
         "pytest --basetemp=/tmp/pip install" "python -m pytest pip install"; do
  [ "$(out_of "$c")" = "NOOP" ]; ck $? "head-anchored: $c"
done

echo "=== classifier: wrappers stop the peel where they must ==="
# Peeling never turns a non-install into an install: a wrapper around pytest is
# still pytest; `command -v` is a lookup; `env -S` re-splits a string; `xargs`
# builds the install from stdin (its output is not the summarizer's shape);
# `timeout` without a duration is not timeout's grammar; `poetry install` is not
# in the matcher set.
for c in "sudo pytest" "timeout 600 pytest" "nice -n 10 python -m pytest" "env pytest" \
         "time pytest tests/" "uv run pytest" "poetry run pytest" \
         "command -v pip install six" "command -p -v pip install" "command -pv pip install" \
         "command -V pip install six" "env -S 'pip install six'" "xargs pip install" \
         "timeout pip install six" "poetry install" "sudo echo pip install six"; do
  [ "$(out_of "$c")" = "NOOP" ]; ck $? "peel stops: $c"
done
# Lookup modes exit 0 WITHOUT running the command, so a PASS summary would report
# an install that never happened (the `command -v` class, extended to every peeled
# wrapper that has one): sudo -l/-ll/-V/-v/-K list/version/validate/kill, sudo -e
# is sudoedit, and each wrapper's --version (time and uv also spell it -V).
for c in "sudo -l pip install six" "sudo -ll pip install six" "sudo -V pip install six" \
         "sudo -v pip install six" "sudo -K pip install six" "sudo -e pip install six" \
         "sudo -El pip install six" "sudo -lU root pip install six" "sudo --list pip install six" \
         "sudo --version pip install six" "sudo -E --validate pip install six" \
         "env --version pip install six" "nice --version npm install" "stdbuf --version pip install six" \
         "timeout --version pip install six" "nohup --version npm install" \
         "/usr/bin/time -V pip install six" "/usr/bin/time --version pip install six" \
         "uv run -V pip install six" "uv run --version pip install six" "env -iS 'pip install six'"; do
  [ "$(out_of "$c")" = "NOOP" ]; ck $? "lookup mode is not an install: $c"
done
# GNU long options abbreviate: `env --ver` IS `env --version` and exits 0 without
# running the command (round 2 of the same close found these summarized as PASS).
for c in "env --ver pip install six" "nice --ver npm install" "stdbuf --ver pip install six" \
         "nohup --ver npm install" "/usr/bin/time --vers pip install six" "timeout --vers pip install six" \
         "sudo --li pip install six" "sudo --vers pip install six" "sudo --val pip install six" \
         "sudo --ed pip install six" "env --split-str 'pip install six'" \
         '/usr/bin/time -f "%e pip install six' 'sudo -u root\'; do
  [ "$(out_of "$c")" = "NOOP" ]; ck $? "abbreviated lookup / unterminated quote is not an install: $c"
done

# ============================ (3) OUTPUT CONTRACT ===========================
echo "=== output contract: schema-matching Bash object, original fields kept, no input rewrite ==="
reply=$(jq -nc '{hook_event_name:"PostToolUse", tool_name:"Bash",
  tool_input:{command:"npm install", timeout:600000, description:"d"},
  tool_response:{stdout:"added 3 packages\n47 packages are looking for funding",
                 stderr:"npm warn deprecated a@1: x\nnpm warn deprecated b@2: y",
                 interrupted:false, isImage:false, noOutputExpected:false,
                 returnCodeInterpretation:"probe-extra-field"}}' | reduce)
[ "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$reply")" = "PostToolUse" ]; ck $? "contract: hookEventName PostToolUse"
[ "$(jq -r '.hookSpecificOutput.updatedToolOutput | type' <<<"$reply")" = "object" ]; ck $? "contract: updatedToolOutput is an OBJECT (a string is not applied — HP-074)"
[ "$(jq -c '.hookSpecificOutput.updatedToolOutput | keys' <<<"$reply")" = '["interrupted","isImage","noOutputExpected","returnCodeInterpretation","stderr","stdout"]' ]; \
                                          ck $? "contract: every original tool_response field re-emitted (incl. an extra one)"
[ "$(jq -r '.hookSpecificOutput.updatedToolOutput.returnCodeInterpretation' <<<"$reply")" = "probe-extra-field" ]; \
                                          ck $? "contract: extra field value preserved"
[ "$(jq -c '.hookSpecificOutput.updatedToolOutput | [.interrupted,.isImage,.noOutputExpected]' <<<"$reply")" = '[false,false,false]' ]; \
                                          ck $? "contract: interrupted/isImage/noOutputExpected preserved"
[ "$(jq -r '.hookSpecificOutput.updatedToolOutput.stderr' <<<"$reply")" = "" ]; ck $? "contract: stderr cleared (folded into the summary)"
sout=$(jq -r '.hookSpecificOutput.updatedToolOutput.stdout' <<<"$reply")
has "$sout" "added 3 packages";           ck $? "contract: stdout carries the summary"
has "$sout" "npm warn deprecated (x2)";   ck $? "contract: stderr deprecations counted in the summary"
hasnt "$sout" "looking for funding";      ck $? "contract: stdout noise dropped"
[ "$(jq -r '[.. | objects | has("updatedInput") or has("permissionDecision")] | any' <<<"$reply")" = "false" ]; \
                                          ck $? "contract: no updatedInput / permissionDecision anywhere (tool_input untouched by construction)"
reply=$(j "pip install six" "" "" | reduce)
has "$(jq -r '.hookSpecificOutput.updatedToolOutput.stdout' <<<"$reply")" "no output"; \
                                          ck $? "contract: empty success output -> explicit 'no output' summary"

# ============================ (4) STRUCTURAL GATES ==========================
echo "=== structural gates: only a foreground, completed PostToolUse:Bash result is reduced ==="
base=$(j "npm install")
gate() { [ "$(jq -c "$1" <<<"$base" | reduce)" = "{}" ]; }
gate '.hook_event_name = "PreToolUse" | del(.tool_response)'; ck $? "gate: PreToolUse payload (stale registration) -> {}"
gate '.hook_event_name = "PreToolUse"';                       ck $? "gate: PreToolUse event name even with a tool_response -> {}"
gate '.hook_event_name = "PostToolUseFailure" | del(.tool_response) | .error = "Exit code 1\nnpm error 404"'; \
                                                              ck $? "gate: PostToolUseFailure payload -> {} (failure output is never touched)"
gate '.tool_input.run_in_background = true';                  ck $? "gate: run_in_background -> {}"
gate '.tool_response.backgroundTaskId = "b1"';                ck $? "gate: backgroundTaskId -> {}"
gate '.tool_response.interrupted = true';                     ck $? "gate: interrupted -> {}"
gate '.tool_response.isImage = true';                         ck $? "gate: isImage -> {}"
gate '.tool_response.persistedOutputPath = "/x/tool-results/t"'; ck $? "gate: persisted-to-disk output -> {}"
gate '.tool_name = "Read"';                                   ck $? "gate: non-Bash tool -> {}"
gate '.tool_response = "added 2 packages"';                   ck $? "gate: non-object tool_response -> {}"
[ "$(printf 'not json' | reduce)" = "{}" ];                   ck $? "gate: malformed stdin -> {}"
mkdir -p "$TMP/lonely" && cp "$FILTER" "$TMP/lonely/" && [ -f "$TMP/lonely/dhx-pkg-install-filter.sh" ] \
  || { echo "FAIL fixture setup: could not stage the missing-summarizer copy under $TMP"; exit 1; }
[ "$(printf '%s' "$base" | bash "$TMP/lonely/dhx-pkg-install-filter.sh")" = "{}" ]; ck $? "gate: summarizer missing -> {} (fail-open)"

# ============================ (5) WIRING ==================================
echo "=== wiring: PostToolUse:Bash only, and the only output producer there ==="
reg() { jq -r --arg ev "$1" '.hooks[$ev] // [] | .[] | select((.matcher // "") | test("^(|\\*|.*\\bBash\\b.*)$")) | .hooks[].command' "$MANIFEST"; }
has "$(reg PostToolUse)" 'dhx-pkg-install-filter.sh';          ck $? "wiring: registered on PostToolUse:Bash"
hasnt "$(reg PreToolUse)" 'dhx-pkg-install-filter.sh';         ck $? "wiring: NOT registered on PreToolUse (no updatedInput producer left behind)"
hasnt "$(reg PostToolUseFailure)" 'dhx-pkg-install-filter.sh'; ck $? "wiring: NOT registered on PostToolUseFailure (CC drops the rewrite there anyway)"
# Two PostToolUse updatedToolOutput producers on one call race last-write-wins
# (CC 2.1.288 schema text: "hooks run in parallel on the ORIGINAL output"). Roster
# from source text: a non-comment line naming updatedToolOutput. Covers the plugin
# manifest only — the live settings.json channel (gsd-* hooks) is not in-repo.
producers=()
while IFS= read -r entry; do
  script=$(printf '%s' "$entry" | sed -E 's/.*hooks\/([^"]+)".*/\1/')
  # $HOME/.claude/hooks/<x> is dhx/<x>, or the plugin dir's dispatcher of that name.
  case "$entry" in *CLAUDE_PLUGIN_ROOT*) path="$ROOT/dhx-plugin/plugins/dhx/hooks/$script" ;; *) path="$ROOT/dhx/$script" ;; esac
  [ -f "$path" ] || path="$ROOT/dhx-plugin/plugins/dhx/hooks/$script"
  [ -f "$path" ] && awk '/updatedToolOutput/ && $0 !~ /^[[:space:]]*#/ {f=1} END{exit !f}' "$path" && producers+=("$script")
done < <(reg PostToolUse)
[ "${#producers[@]}" -eq 1 ] && [ "${producers[0]}" = "dhx-pkg-install-filter.sh" ]; \
  ck $? "wiring: exactly one PostToolUse:Bash updatedToolOutput producer (${producers[*]:-none})"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
