#!/usr/bin/env bash
# probe-cc-matcher-routing-live.sh
#
# 1. Invariant: the Claude Code executable under test routes every hook `matcher` this repo ships, and
#    every form in tests/fixtures/cc/matcher-routing-vectors.json, onto a Bash tool call exactly as the
#    production jq selector BASH_MATCHER_FILTER (routes_bash, in
#    tests/probes/probe-updatedinput-producer-disjointness.sh) says it does. Measured, not read: the
#    exact executable runs one headless turn against a loopback-only fake Messages API that serves one
#    inert Bash call, with one marker hook per matcher; the markers for that call are compared with the
#    selector run over the same scratch settings file. Build-agnostic — the same cells run on a
#    JavaScript bundle (2.1.337) and on a build compiled ahead of time (2.1.341), where the routing
#    fingerprint (probe-cc-matcher-routing-fingerprint.sh section C) has no source to read and exits
#    UNMEASURED.
#      FAIL  a matcher whose firing differs from the selector (or, for a vector, from its fixture
#            expectation) — named, with which side said what. Negative controls (Write, lowercase bash,
#            an MCP-shaped regex, …) are cells like any other. Also FAIL: no network namespace (below).
#      SKIP  UNMEASURED: the CLI timed out, the fake API was never hit, no startup marker, or no
#            PostToolUse result for the served call. Never a pass, never a fail; no cell is counted.
# 2. Backs: operator pick "Local fake-API differential" (2026-12-10,
#    reports/2026-12-10-presteer-aot-blind-verifiers-evidence/presteer-resolution-2.json), reviewer
#    clauses F1.1.1–F1.1.4; the fingerprint ledger stays for resolved JavaScript fingerprints.
# 3. Run: bash tests/probes/probe-cc-matcher-routing-live.sh
#         CC_BINARY=~/.local/share/claude/versions/2.1.337 bash tests/probes/probe-cc-matcher-routing-live.sh
#    CC_BINARY names the executable (a bad path FAILS, never falls back); otherwise the newest build under
#    ${CC_VERSIONS_DIR:-~/.local/share/claude/versions}. Seams (mutation runs): MRL_VECTORS (vector file),
#    MRL_ROUTES_SOURCE (the file BASH_MATCHER_FILTER is lifted from), MRL_CLI_TIMEOUT (seconds, default 60).
#
# SAFE_FOR_LIVE: yes   (runs the whole harness, fake API and CLI, inside `bwrap --unshare-net`: a network
#                       namespace whose only interface is loopback, which bwrap brings up. Checked before the
#                       run — loopback connects, an outbound connect gets ENETUNREACH — and a refused or
#                       missing bwrap FAILS the probe, never runs it un-isolated (2026-12-11 row; bwrap
#                       since 2026-12-17, as `unshare -rn` is refused under Ubuntu's AppArmor). Inside it,
#                       launches the selected CC executable under a minimal explicit env: a mktemp HOME,
#                       CLAUDE_CONFIG_DIR, TMPDIR and project, ANTHROPIC_BASE_URL on a kernel-picked
#                       127.0.0.1 port served by tests/probes/lib/matcher-routing-live-api.py, the dummy
#                       credential ANTHROPIC_API_KEY=local-fixture, CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1,
#                       DHX_MODS_OFF=1; the only tool is Bash and the only command run is `printf %s <nonce>`;
#                       the marker hooks write under the mktemp root; CLI and fake API are each killed by
#                       process group in a finally. No live config, cache or repo writes)
# LIVE_RUNTIME: yes    (a Claude Code release that changes matcher routing flips it with the repo unchanged)
# LIVE_SUBJECT: tests/probes/probe-updatedinput-producer-disjointness.sh tests/fixtures/cc/matcher-routing-vectors.json tests/probes/lib/matcher-routing-live.py tests/probes/lib/matcher-routing-live-api.py
# SUITE_TIMEOUT: 120
# RUNTIME: ~2-6s (one headless turn; measured 2026-12-10 on 2.1.337 and 2.1.341)
#
# CC-STDERR-EXEMPT: every verdict is read from marker files the hooks write and from the fake API's
#   request log, never from the CC child's stdout/stderr, which go to files and are quoted (bounded) only
#   in an UNMEASURED reason. Convention: tests/probes/README.md § "A classifier's INPUT is a surface too".
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
VERSIONS_DIR="${CC_VERSIONS_DIR:-$HOME/.local/share/claude/versions}"
HARNESS="$REPO/tests/probes/lib/matcher-routing-live.py"
VECTORS="${MRL_VECTORS:-$REPO/tests/fixtures/cc/matcher-routing-vectors.json}"
ROUTES="${MRL_ROUTES_SOURCE:-$REPO/tests/probes/probe-updatedinput-producer-disjointness.sh}"
TIMEOUT_S="${MRL_CLI_TIMEOUT:-60}"
# shellcheck source=lib/resolve-cc-binary.sh
source "$REPO/tests/probes/lib/resolve-cc-binary.sh"

pass=0; fail=0
summary() { echo "---"; echo "$pass passed, $fail failed"; }

for tool in python3 jq; do
  command -v "$tool" >/dev/null 2>&1 || { echo "FAIL PROBE ERROR: $tool is required"; fail=$((fail+1)); summary; exit 1; }
done

EXE=""; LIVE=""
if [ -n "${CC_BINARY:-}" ]; then
  EXE=$(resolve_cc_binary "$CC_BINARY") || {
    echo "FAIL CC_BINARY=$CC_BINARY does not resolve to an executable — refusing to run another build in its place"
    fail=$((fail+1)); summary; exit 1; }
  LIVE=$(resolve_cc_version "$EXE" || basename -- "$EXE")  # mkdir-gate: prints a version string or nothing, never a path
elif [ -d "$VERSIONS_DIR" ]; then
  LIVE=$(ls -1 "$VERSIONS_DIR" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1)
  [ -n "$LIVE" ] && [ -f "$VERSIONS_DIR/$LIVE" ] && [ -x "$VERSIONS_DIR/$LIVE" ] && EXE="$VERSIONS_DIR/$LIVE"
fi
if [ -z "$EXE" ]; then
  echo "SKIP UNMEASURED: no installed Claude Code build under $VERSIONS_DIR — routing NOT measured (not a pass)"
  summary; exit 0
fi
KIND=$(node "$REPO/scripts/lib/cc-build-kind.js" "$EXE" 2>/dev/null | cut -f1)
echo "     build: $LIVE ($EXE, ${KIND:-kind unread}) — the cells below do not depend on the kind"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/probe-mrl.XXXXXX") || { echo "FAIL fixture setup: mktemp -d failed (TMPDIR='${TMPDIR-}')"; exit 1; }
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d gave '$TMP'"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/work" || { echo "FAIL fixture setup: mkdir $TMP/work"; exit 1; }

# No route out: the fake API and the CLI share one `bwrap --unshare-net` namespace (loopback only; bwrap
# brings it up — a namespace starts with it DOWN, and a CLI that cannot reach the fake API only SKIPs,
# silently, which the loopback half of the check below catches). The check runs in a namespace built by
# the same wrapper; 192.0.2.1 is TEST-NET-1, so even a broken namespace sends nothing anywhere real (it
# times out instead of ENETUNREACH, and fails). `--dev-bind / /` keeps the filesystem exactly as outside;
# `--die-with-parent` takes the sandboxed child down with bwrap. bwrap, not `unshare -rn`: Ubuntu's
# AppArmor (kernel.apparmor_restrict_unprivileged_userns=1) refuses the latter and allows the former
# (decisions.md 2026-12-17). Nothing here needs the root mapping `-r` gave: the harness passes no
# --dangerously-skip-permissions, and `ip link set lo up` was its only use. Precedent:
# probe-mods-log-episode-live.sh (decisions.md 2026-10-03).
netns() { bwrap --dev-bind / / --unshare-net --die-with-parent -- "$@"; }
NETNS_CHECK='
import errno, socket, sys
try:
    s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(1)
    socket.create_connection(s.getsockname(), timeout=2).close()
except OSError as e:
    print(f"loopback unreachable inside the namespace: {e!r}"); sys.exit(3)
try:
    socket.create_connection(("192.0.2.1", 443), timeout=2)
except OSError as e:
    if e.errno == errno.ENETUNREACH:
        print("isolated"); sys.exit(0)
    print(f"outbound connect failed with {e!r}, not ENETUNREACH"); sys.exit(3)
print("outbound connect SUCCEEDED"); sys.exit(3)'
command -v bwrap >/dev/null 2>&1 || { echo "FAIL PROBE ERROR: bwrap is required for network isolation — not running un-isolated"; fail=$((fail+1)); summary; exit 1; }
iso=$(netns python3 -I -c "$NETNS_CHECK" 2>&1); iso_rc=$?
if [ "$iso_rc" -ne 0 ] || [ "$iso" != isolated ]; then
  case "$iso_rc" in 3) why="$iso" ;; *) why="bwrap --unshare-net refused (rc $iso_rc): $(tr '\n' ' ' <<<"$iso" | head -c 200)" ;; esac
  echo "FAIL PROBE ERROR: no network isolation — $why — not running un-isolated"; fail=$((fail+1)); summary; exit 1
fi
echo "OK   [netns] isolation checked: loopback up, outbound connect ENETUNREACH (counted on a measured run)"

out=$(netns python3 "$HARNESS" run --exe "$EXE" --label "$LIVE" --work "$TMP/work" --vectors "$VECTORS" \
        --routes-source "$ROUTES" --timeout "$TIMEOUT_S" \
        --manifest "$REPO/dhx-plugin/plugins/dhx/hooks/hooks.json" --manifest "$REPO/config/settings.json" 2>&1); rc=$?
printf '%s\n' "$out"
pass=$(grep -c '^OK ' <<<"$out"); fail=$(grep -c '^FAIL ' <<<"$out")
case "$rc" in
  0) [ "$fail" -eq 0 ] && [ "$pass" -gt 1 ] \
       || { echo "FAIL PROBE ERROR: harness exit 0 with $pass OK / $fail FAIL lines (a measured run prints the liveness OK plus one OK per matcher)"; fail=$((fail+1)); } ;;
  4) grep -q '^SKIP UNMEASURED ' <<<"$out" && [ "$pass" -eq 0 ] && [ "$fail" -eq 0 ] \
       || { echo "FAIL PROBE ERROR: harness exit 4 without a lone SKIP UNMEASURED line"; fail=$((fail+1)); } ;;
  1) [ "$fail" -gt 0 ] || { echo "FAIL PROBE ERROR: harness exit 1 with no FAIL line"; fail=$((fail+1)); } ;;
  *) [ "$fail" -gt 0 ] || { echo "FAIL PROBE ERROR: harness exit $rc"; fail=$((fail+1)); } ;;
esac
# The isolation line counts only on a measured run: an UNMEASURED SKIP stays 0 passed.
[ "$rc" -ne 4 ] && pass=$((pass+1))
summary
[ "$fail" -eq 0 ]
