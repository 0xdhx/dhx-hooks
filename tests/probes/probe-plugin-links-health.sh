#!/usr/bin/env bash
# probe-plugin-links-health.sh — scripts/lib/plugin-links.sh + health.json `plugin_links` + its
# statusline token.
#
# Backs docs/decisions.md 2026-12-12 plugin-links ambient-warning row. Claude Code writes
# installed_plugins.json by temp file + rename(2), which replaces a CCS lane's managed
# `plugins/<entry>` link with a private file; CCS then reconciles newer-wins at that lane's next
# launch and lanes silently diverge. Before this, only `/dhx:sym` audit ran the detector.
#
# INVARIANTS pinned here:
#   - every set-up lane fully linked (instance-local known_marketplaces.json and the informational
#     .last_inuse_sweep private, as live) → ok
#   - a set-up lane with a private installed_plugins.json → DIVERGED naming the lane, and the
#     classifier row names the entry
#   - a canary-shaped lane (holds none of PROFILE_LINK_ITEMS: NOT-SET-UP, skills' rule) whose
#     plugins/ is private → still ok; the SAME lane given one item → DIVERGED (the positive control
#     that the filter, not a blind sweep, is what kept it out)
#   - a dangling link is MISSING, a link to a decoy WRONG_TARGET
#   - a shared dir absent, unreadable, or readable with zero managed entries → UNREADABLE, never ok
#   - an unloadable classifier → LIB_MISSING, never ok
#   - the token: silent on ok, names lanes + the operator recipe (never `/dhx:sym repair`), ≤76 chars
#
# Run: bash tests/probes/probe-plugin-links-health.sh
# Negative control (2026-12-12): against the pre-change dhx-health-check.sh (a969a0c5f) every
# health.json case reds on a missing field (`ABSENT`); with the lib's set-up filter removed, the
# canary case reds (DIVERGED:9:canary); with the zero-entry guard removed, the empty-shared case
# reds (ok) — recorded in the decisions row.
#
# SAFE_FOR_LIVE: yes  (one mktemp root holding every fake $HOME, removed on EXIT; the hook and the
#   wrapper run with HOME + CLAUDE_CONFIG_DIR inside it, so the live ~/.ccs, ~/.claude and
#   ~/.cache/dhx are never read or written)
# LIVE_RUNTIME: no   (every path resolves under the fake $HOME)
# HERMETIC_TIER: yes (8 hook runs + 2 wrapper spawns; ~5s)
set -uo pipefail
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
_T10=$(probe_scaled 10)

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="$REPO_ROOT/scripts/lib/plugin-links.sh"
HEALTH_CHECK="$REPO_ROOT/dhx/dhx-health-check.sh"
WRAPPER="$REPO_ROOT/dhx/statusline-wrapper.js"
ITEMS=(gsd-core hooks gsd-file-manifest.json gsd-local-patches dhx-tools)

TMP=$(mktemp -d)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
trap 'chmod -R u+rwx "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
chk() { # chk <name> <got> <want> — literal comparison, never against another read
  if [[ "$2" == "$3" ]]; then echo "OK   $1 -> $2"; PASS=$((PASS+1));
  else echo "FAIL $1"; echo "     got:  $2"; echo "     want: $3"; FAIL=$((FAIL+1)); fi
}

N=0
# fleet — a fresh fake HOME: canonical ~/.claude/plugins, ~/.ccs/shared/plugins -> it, and set-up
# lanes a + b (each holds the `hooks` profile item) whose managed entries all link into shared.
fleet() {
  N=$((N+1)); H="$TMP/h$N"
  local c="$H/.claude/plugins" lane
  mkdir -p "$c/cache" "$c/marketplaces" "$H/.claude/hooks" "$H/.ccs/shared" "$H/.ccs/instances" "$H/.cache/dhx"
  echo '{}' > "$c/installed_plugins.json"; echo '[]' > "$c/blocklist.json"
  echo '{}' > "$c/known_marketplaces.json"; echo 2026-12-12T00:00:00.000Z > "$c/.last_inuse_sweep"
  echo '{}' > "$c/installed_plugins.json.ccs-adopt-recovery-3"   # bookkeeping: never managed
  ln -s "$c" "$H/.ccs/shared/plugins"
  for lane in a b; do mklane "$lane" set-up; done
}
mklane() { # mklane NAME set-up|bare
  local l="$H/.ccs/instances/$1" e
  mkdir -p "$l/plugins"
  [[ "$2" == set-up ]] && ln -s "$H/.claude/hooks" "$l/hooks"
  for e in installed_plugins.json blocklist.json cache marketplaces; do ln -s "$H/.ccs/shared/plugins/$e" "$l/plugins/$e"; done
  echo '{}' > "$l/plugins/known_marketplaces.json"            # instance-local by design
  echo 2026-12-11T00:00:00.000Z > "$l/plugins/.last_inuse_sweep"  # diverges by design
}
privatize() { rm "$H/.ccs/instances/$1/plugins/$2"; echo '{"private":true}' > "$H/.ccs/instances/$1/plugins/$2"; }
# hc [VAR=val…] — run the hook against $H; set R to health.json plugin_links, or to a sentinel
# naming what broke (out-var, never $( ): the fixture-builder lint).
hc() {
  R=""
  HOME="$H" CLAUDE_CONFIG_DIR="$H/.claude" env "$@" bash "$HEALTH_CHECK" <<<'{"session_id":"probe-pl"}' >/dev/null 2>&1
  [[ -s "$H/.cache/dhx/health.json" ]] || { R="PROBE-ERROR:no-health.json"; return; }
  R=$(jq -r '.plugin_links // "ABSENT"' "$H/.cache/dhx/health.json" 2>/dev/null) || R="PROBE-ERROR:bad-json"
}
# rows — set R to the classifier's rows for $H. A lib that did not load or did not classify prints a
# sentinel, so an expected-empty case ([canonical]) cannot pass on a dead harness.
rows() {
  R=$(bash -c 'source "$1" 2>/dev/null && declare -F pl_classify >/dev/null || { echo "PROBE-ERROR:lib"; exit 0; }
           out=$(pl_classify "$2" "${@:3}") || { echo "PROBE-ERROR:rc=$?"; exit 0; }; printf "%s" "$out"' _ "$LIB" "$H" "${ITEMS[@]}")
}

# ---- the health.json field, end to end through dhx-health-check.sh ----
fleet
hc; chk "[ok] every set-up lane linked (private known_marketplaces + .last_inuse_sweep, as live)" "$R" "ok"

fleet; privatize a installed_plugins.json
hc; chk "[real-file] lane a's installed_plugins.json private → DIVERGED naming lane a" "$R" "DIVERGED:1:a"
rows; chk "[real-file] the classifier row names the entry" "$R" "$(printf 'REAL_FILE\ta\tinstalled_plugins.json')"

fleet; mklane canary bare
for e in installed_plugins.json cache marketplaces; do rm "$H/.ccs/instances/canary/plugins/$e"; mkdir -p "$H/.ccs/instances/canary/plugins/$e"; done
hc; chk "[canary] a NOT-SET-UP lane with a private plugins/ → still ok" "$R" "ok"
ln -s "$H/.claude/hooks" "$H/.ccs/instances/canary/hooks"
hc; chk "[canary control] the same lane once set up → DIVERGED:3:canary" "$R" "DIVERGED:3:canary"

fleet; privatize a installed_plugins.json; privatize b blocklist.json
rm "$H/.ccs/instances/b/plugins/cache"; ln -s "$H/nowhere/cache" "$H/.ccs/instances/b/plugins/cache"
mkdir -p "$H/decoy"; rm "$H/.ccs/instances/a/plugins/marketplaces"; ln -s "$H/decoy" "$H/.ccs/instances/a/plugins/marketplaces"
hc; chk "[mixed] two lanes, four entries → DIVERGED:4:a,b" "$R" "DIVERGED:4:a,b"
rows; chk "[mixed] dangling → MISSING, decoy → WRONG_TARGET" "$(sort <<<"$R" | tr '\t\n' ' |')" \
  "MISSING b cache|REAL_FILE a installed_plugins.json|REAL_FILE b blocklist.json|WRONG_TARGET a marketplaces|"

fleet; rm "$H/.ccs/shared/plugins"
hc; chk "[unreadable] shared dir absent → UNREADABLE, never ok" "$R" "UNREADABLE"
fleet; rm "$H/.ccs/shared/plugins"; mkdir "$H/.ccs/shared/plugins"
hc; chk "[unreadable] shared dir readable but zero managed entries → UNREADABLE" "$R" "UNREADABLE"
if [[ $(id -u) -ne 0 ]]; then
  fleet; chmod 000 "$H/.claude/plugins"
  rows; chk "[unreadable] shared dir mode 000 → UNREADABLE" "$(cut -f1 <<<"$R")" "UNREADABLE"
  chmod 755 "$H/.claude/plugins"
else
  echo "SKIP [unreadable] mode 000 (running as root reads it anyway)"
fi

fleet; ln -s "$H/.claude" "$H/.ccs/instances/zcanon"
rows; chk "[canonical] a lane that IS ~/.claude (real files by design) is not counted" "$R" ""

fleet; rm -rf "$H/.ccs/instances"
hc; chk "[no-ccs] no instances dir → ok (nothing can diverge)" "$R" "ok"

fleet; privatize a installed_plugins.json
hc DHX_PLUGIN_LINKS_LIB="$TMP/no-such-lib.sh"
chk "[lib-missing] an unloadable classifier reads LIB_MISSING, never ok" "$R" "LIB_MISSING"

# ---- the statusline token ----
# tok — the stripped token. A missing export prints a sentinel, so the silent cases cannot pass on it.
tok() { node -e 'const t=require(process.argv[1]).pluginLinksToken; if (typeof t !== "function") { process.stdout.write("PROBE-ERROR:no-export"); process.exit(0); } process.stdout.write(t(process.argv[2]==="__undef__"?undefined:process.argv[2]).replace(/\x1b\[[0-9;]*m/g,""))' "$WRAPPER" "$1" 2>/dev/null || echo "PROBE-ERROR:node"; }
chk "[token] ok → silent" "$(tok ok)" ""
chk "[token] no field (legacy health.json) → silent" "$(tok __undef__)" ""
chk "[token] DIVERGED names count, lanes and the recipe" "$(tok DIVERGED:2:a,c)" "⚠ plugin-links:2 a,c — skills troubleshooting § plugin update"
chk "[token] UNREADABLE" "$(tok UNREADABLE)" "⚠ plugin-links:? — shared plugins dir unreadable"
chk "[token] LIB_MISSING" "$(tok LIB_MISSING)" "⚠ plugin-links:? — check could not run"
chk "[token] unrecognised → plugin-links:?, never silence" "$(tok whatever)" "⚠ plugin-links:?"
chk "[token] lanes past 15 chars render as a count" "$(tok DIVERGED:5:alpha,bravo,charlie)" "⚠ plugin-links:5 3-lanes — skills troubleshooting § plugin update"
w1=$(tok DIVERGED:9999:abcdefg,hijklmn); w2=$(tok DIVERGED:9999:abcdefghijklmnop)
chk "[token] worst cases render and stay within the 76-char ceiling" \
  "$([[ $w1 == '⚠ plugin-links:9999 '* && $w2 == '⚠ plugin-links:9999 '* ]] && echo $(( ${#w1} <= 76 && ${#w2} <= 76 )))" "1"
# shellcheck disable=SC2016  # the backticks are literal heading text
recipe=$(grep -c '^## `claude plugin update` reported success and the other instances still show the old version' "$HOME/repos/skills/docs/troubleshooting.md" 2>/dev/null)
if [[ -n "$recipe" && "$recipe" != 0 ]]; then
  chk "[token] the recipe section the token names exists in skills docs/troubleshooting.md" "$recipe" "1"
else
  echo "SKIP [token] recipe section check (skills repo not on this host)"
fi

E=$(DHX_KEEP_FAKE_HOME=1 node -e 'process.stdout.write(require(process.argv[1]).makeFakeHome("probe-pl-render-"))' "$REPO_ROOT/tests/probes/_make-fake-home.js")
[[ -n "$E" && -d "$E" ]] || { echo "FAIL fixture setup: makeFakeHome"; exit 1; }
trap 'chmod -R u+rwx "$TMP" 2>/dev/null; rm -rf "$TMP" "$E"' EXIT
mkdir -p "$E/.claude" "$E/.cache/dhx"
render() { # render STATE — plant health.json, set OUT to the stripped statusline (out-var)
  jq -n --arg v "$1" '{plugin_links:$v, hooks_wiring:"ok", settings_chain:"ok", checked:0}' > "$E/.cache/dhx/health.json"
  OUT=$(printf '%s' '{"session_id":"probe-pl-render","version":"2.1.292"}' | HOME="$E" CLAUDE_CONFIG_DIR="$E/.claude" \
    timeout "$_T10" node "$WRAPPER" 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g')
}
render DIVERGED:1:a
chk "[e2e] a planted DIVERGED:1:a renders on the real statusline" \
  "$(grep -cF 'plugin-links:1 a — skills troubleshooting § plugin update' <<<"$OUT")" "1"
render ok
chk "[e2e] ok → the statusline renders and carries no plugin-links token" \
  "$([[ -n "$OUT" ]] && grep -c '⚠ plugin-links:' <<<"$OUT")" "0"

echo "---"
echo "$PASS passed, $FAIL failed"
exit $((FAIL > 0 ? 1 : 0))
