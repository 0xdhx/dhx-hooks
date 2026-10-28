#!/usr/bin/env bash
# probe-trigger-notice-registration.sh
#
# Backs the 2026-10-14 docs/decisions.md row "First-touch trigger notice: every Read and Bash call
# goes to cross-repo's triggers daemon" (XR-43 plan 43-17; cross-repo D-73, D-30, D-84), and the
# 2026-10-28 row that moved its timeout to 0.3 (cross-repo D-144).
#
# WHAT IT PINS. The registration is safe BY SHAPE, so the shape is the contract: exactly one hook
# object in the whole manifest carries url http://127.0.0.1:8936/pretooluse; it sits in PreToolUse,
# in its OWN `Read|Bash` group holding nothing else (never appended into the `Read|Grep|Bash`
# key-read guard group); `type` is `http`; `timeout` is 0.3 (a safety ceiling, D-144 — at D-84's
# 0.1 CC cancelled 7.83 % of Bash and 3.52 % of Read calls under host contention, though the daemon
# answered 99.3 % of the cancelled t3 calls; the retired 0.02 measured CC's own dispatch and
# cancelled 11 of 36 calls); `headers` is exactly the
# `Bearer ${DHX_TRIGGERS_TOKEN}` interpolation template (no token at rest); `allowedEnvVars` is
# exactly ["DHX_TRIGGERS_TOKEN"]; the hook carries exactly those keys plus `url` and the group exactly
# `matcher` and `hooks` (so `onFailure: "block"`, which turns any daemon timeout or refused connection
# into a denied Read/Bash host-wide, cannot ride in); and no `command` anywhere names
# `dhx-trigger-notice` (D-73: one transport, no command-hook fallback).
#
# IT DISCRIMINATES. The same checker runs over seven mutants built FROM the repo's own manifest with
# jq — timeout 0.02, type command, the hook moved into the guard group, allowedEnvVars dropped, a
# literal 64-hex token in the header, a second hook for the same url, `onFailure: "block"` added — and
# each must FAIL. A checker that errors on a mutant FAILs that case; it never counts as a rejection. Each
# mutant is also checked to differ from the manifest it came from, so a mutation that silently did
# not apply cannot read as a rejection.
#
# WIRING CANARY. dhx-health-check.sh's hooks_wiring walk (scripts/lib/hooks-wiring.sh) selects
# only hook objects carrying `.command`, so the http entry is neither linked nor counted. A fixture
# manifest holding the lane's own http group plus one dhx command whose symlink exists must read
# `hooks_wiring=ok`; the same fixture with that symlink removed must read `BROKEN:1` (the positive
# control that the canary really ran over the fixture).
#
# What it does NOT prove: behaviour. That the daemon answers 2xx and never a decision field is
# cross-repo plan 43-20's CAN-03 probe; what live CC records is plan 43-19's preflight.
#
# Run: bash tests/probes/probe-trigger-notice-registration.sh
#
# SAFE_FOR_LIVE: yes   (reads the in-repo manifest; every mutant and the wiring-canary fake HOME,
#                       cache and install dir live in one gated mktemp tree; the health check runs
#                       with HOME / CLAUDE_CONFIG_DIR / DHX_HOOKS_MANIFEST / DHX_HOOKS_REPO_ROOT /
#                       DHX_HOOKS_INSTALL_DIR all redirected into it)
# LIVE_RUNTIME: no   (verdict depends only on the in-repo manifest and health check)
# HERMETIC_TIER: yes

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
MANIFEST="$ROOT/dhx-plugin/plugins/dhx/hooks/hooks.json"
HEALTH_CHECK="$ROOT/dhx/dhx-health-check.sh"

# The contract (cross-repo scripts/triggers/config/http-hook-registration.json, plan 43-13/43-30).
URL="http://127.0.0.1:8936/pretooluse"
MATCHER="Read|Bash"
GUARD_MATCHER="Read|Grep|Bash"

PASS=0; FAIL=0
pass() { printf 'PASS [trigger-registration] %s\n' "$1"; PASS=$((PASS+1)); }
fail() { printf 'FAIL [trigger-registration] %s\n' "$1"; FAIL=$((FAIL+1)); }

command -v jq >/dev/null 2>&1 || { fail "jq is required"; echo "0 passed, 1 failed"; exit 1; }
[ -f "$MANIFEST" ] || { fail "manifest not found: $MANIFEST"; echo "0 passed, 1 failed"; exit 1; }

TMP=$(mktemp -d)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

# violations <manifest> -> prints each violated clause, one per line; empty output = conforming.
violations() {
  jq -r --arg url "$URL" --arg matcher "$MATCHER" '
    [ .. | objects | select(.url? == $url) ] as $all
    | [ (.hooks // {}) | to_entries[] | .key as $ev | (.value // [])[] as $g
        | ($g.hooks // [])[] | select(type == "object" and .url? == $url)
        | {ev: $ev, g: $g, h: .} ] as $hits
    | [ (if ($all | length) != 1 then "url count is \($all | length), want exactly 1" else empty end),
        (if ($hits | length) == 1 then
           $hits[0] as $x
           | (if $x.ev != "PreToolUse" then "event is \($x.ev), want PreToolUse" else empty end),
             (if $x.g.matcher != $matcher then "group matcher is \($x.g.matcher | tojson), want \($matcher | tojson)" else empty end),
             (if ($x.g.hooks | length) != 1 then "group holds \($x.g.hooks | length) hooks, want only this one" else empty end),
             (if $x.h.type != "http" then "type is \($x.h.type | tojson), want \"http\"" else empty end),
             (if $x.h.timeout != 0.3 then "timeout is \($x.h.timeout | tojson), want 0.3" else empty end),
             (if $x.h.headers != {"Authorization": "Bearer ${DHX_TRIGGERS_TOKEN}"} then "headers are \($x.h.headers | tojson), want the Bearer ${DHX_TRIGGERS_TOKEN} template" else empty end),
             (if $x.h.allowedEnvVars != ["DHX_TRIGGERS_TOKEN"] then "allowedEnvVars is \($x.h.allowedEnvVars | tojson), want [\"DHX_TRIGGERS_TOKEN\"]" else empty end),
             (if ($x.h | keys) != ["allowedEnvVars","headers","timeout","type","url"] then "hook keys are \($x.h | keys | tojson), want exactly allowedEnvVars/headers/timeout/type/url" else empty end),
             (if ($x.g | keys) != ["hooks","matcher"] then "group keys are \($x.g | keys | tojson), want exactly hooks/matcher" else empty end)
         else empty end),
        (if ([ .. | objects | select((.command? // "") | type == "string" and test("dhx-trigger-notice")) ] | length) != 0
         then "a command hook names dhx-trigger-notice (D-73: no command-hook fallback)" else empty end)
      ] | .[]' "$1" 2>"$TMP/violations.err"
}
# A jq failure is "could not evaluate", never a rejection: callers check the rc separately.

# --- 1. the repo's own manifest conforms ----------------------------------------
V=$(violations "$MANIFEST"); VRC=$?
if [ "$VRC" -ne 0 ]; then
  fail "lane manifest: the checker could not evaluate it (jq rc=$VRC: $(head -c 200 "$TMP/violations.err"))"
elif [ -z "$V" ]; then
  pass "lane manifest: one $URL hook, own $MATCHER group, http, timeout 0.3, token template, allowedEnvVars"
else
  fail "lane manifest violates the registration contract:"
  printf '       %s\n' "$V"
fi

# --- 2. seven mutants built from it must each be rejected ------------------------
HIT='(.hooks.PreToolUse[] | .hooks[] | select(.url? == $url))'
mutant() {  # mutant <name> <jq program>
  local name="$1" prog="$2" out="$TMP/mutant-$1.json" v vrc
  if ! jq --arg url "$URL" --arg gm "$GUARD_MATCHER" --arg m "$MATCHER" "$prog" "$MANIFEST" > "$out" 2>"$out.err"; then
    fail "mutant $name: could not be built ($(head -c 200 "$out.err"))"; return
  fi
  if [ "$(jq -S . "$out")" = "$(jq -S . "$MANIFEST")" ]; then
    fail "mutant $name: the mutation did not apply (identical to the manifest) — a rejection would be vacuous"; return
  fi
  v=$(violations "$out"); vrc=$?
  if [ "$vrc" -ne 0 ]; then
    fail "mutant $name: the checker could not evaluate it (jq rc=$vrc: $(head -c 200 "$TMP/violations.err")) — not a rejection"
  elif [ -n "$v" ]; then
    pass "mutant $name rejected: $(head -n 1 <<<"$v")"
  else
    fail "mutant $name ACCEPTED — the checker does not discriminate this shape"
  fi
}
mutant "timeout-0.02" "$HIT.timeout = 0.02"
mutant "type-command" "$HIT |= {type: \"command\", command: \"bash \\\"\$HOME/.claude/hooks/dhx-trigger-notice.sh\\\"\", timeout: 0.3}"
mutant "in-guard-group" '
  ([.hooks.PreToolUse[] | select(.matcher == $m) | .hooks[]]) as $h
  | .hooks.PreToolUse |= (map(select(.matcher != $m)) | map(if .matcher == $gm then .hooks += $h else . end))'
mutant "no-allowedEnvVars" "$HIT |= del(.allowedEnvVars)"
mutant "literal-token" "$HIT.headers.Authorization = \"Bearer $(printf 'a%.0s' $(seq 1 64))\""
mutant "second-hook-same-url" '
  ([.hooks.PreToolUse[] | .hooks[] | select(.url? == $url)][0]) as $h
  | if $h == null then error("no registered hook to duplicate")
    else .hooks.PreToolUse |= map(if .matcher == "Bash" then .hooks += [$h] else . end) end'
mutant "onfailure-block" "$HIT += {onFailure: \"block\"}"

# --- 3. the hooks_wiring canary ignores the http entry -----------------------------
# run_wiring <name> <keep-symlink:yes|no> -> sets WIRING to the hooks_wiring verdict. Called plainly,
# never inside $( ): it builds its fixture under the already-gated $TMP.
WIRING=""
run_wiring() {
  local name="$1" keep="$2"
  local home="$TMP/home-$name" repo="$TMP/repo-$name" manifest="$TMP/wiring-$name.json"
  local hooks_dir="$home/.claude/hooks"
  mkdir -p "$home/.cache/dhx" "$hooks_dir" "$repo"
  touch "$repo/alpha.sh"
  [ "$keep" = yes ] && ln -s "$repo/alpha.sh" "$hooks_dir/alpha.sh"
  jq --arg m "$MATCHER" --arg cmd "bash \"$hooks_dir/alpha.sh\"" '
    { hooks: { PreToolUse: [ .hooks.PreToolUse[] | select(.matcher == $m) ],
               SessionStart: [ { matcher: "startup", hooks: [ { type: "command", command: $cmd } ] } ] } }' \
    "$MANIFEST" > "$manifest"
  HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" DHX_HOOKS_MANIFEST="$manifest" \
    DHX_HOOKS_REPO_ROOT="$repo" DHX_HOOKS_INSTALL_DIR="$hooks_dir" \
    bash "$HEALTH_CHECK" <<<'{"session_id":"probe-trigger-registration-'"$name"'"}' >/dev/null 2>&1
  WIRING=$(jq -r '.hooks_wiring // "ERR"' "$home/.cache/dhx/health.json" 2>/dev/null) || WIRING=ERR
  [ -n "$WIRING" ] || WIRING=ERR
}
if [ ! -f "$HEALTH_CHECK" ]; then
  fail "wiring canary: health check not found at $HEALTH_CHECK"
else
  # The fixture must actually carry the http group, or both rows below would pass vacuously.
  NG=$(jq --arg m "$MATCHER" '[.hooks.PreToolUse[] | select(.matcher == $m) | .hooks[] | select(.type == "http")] | length' "$MANIFEST")
  if [ "$NG" != 1 ]; then
    fail "wiring canary: the manifest's $MATCHER group carries $NG http hooks, want 1 (fixture would be vacuous)"
  else
    run_wiring ok yes; W=$WIRING
    [ "$W" = ok ] && pass "wiring canary: http group + one linked dhx command -> hooks_wiring=ok" \
                  || fail "wiring canary: http group + one linked dhx command -> hooks_wiring=$W, want ok"
    run_wiring broken no; W=$WIRING
    [ "$W" = "BROKEN:1" ] && pass "wiring canary positive control: same fixture, symlink removed -> hooks_wiring=BROKEN:1" \
                          || fail "wiring canary positive control: symlink removed -> hooks_wiring=$W, want BROKEN:1"
  fi
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
