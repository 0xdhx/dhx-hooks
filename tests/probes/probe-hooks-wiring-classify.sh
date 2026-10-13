#!/bin/bash
# Probe: the hooks_wiring classifier NAMES what it counts — scripts/lib/hooks-wiring.sh rows,
# read through scripts/hooks-wiring-status.sh and counted by dhx/dhx-health-check.sh.
#
# Backs: docs/decisions.md 2026-09-25 hooks_wiring classifier-lib row (the /dhx:sym repair arc).
# Companion: tests/probes/probe-hooks-wiring.sh pins the COUNT contract; this probe pins the ROWS,
# the causes, and that the two consumers agree. The repair round trip (plant → name → repair →
# clear) runs the shipped repair block and lives in the skills repo:
# ~/repos/skills/tests/probe-sym-repair-hooks-wiring-roundtrip.sh.
#
# Invariants exercised:
#   [1] Every cause is named: MISSING_LINK, WRONG_TARGET, REAL_FILE, SCRIPT_MISSING, UNPARSED —
#       with the right link and source columns, and the lister exits 1.
#   [2] EXACT target: a link resolving to a DIFFERENT script inside the dhx repo is WRONG_TARGET.
#       The pre-2026-09-25 predicate accepted any target under the repo root and read this ok.
#   [3] Healthy wiring prints nothing and exits 0; the health check writes ok.
#   [4] Agreement: the health check's BROKEN:N equals the classifier's per-command row count, and
#       the lister de-duplicates two commands sharing one script to ONE row.
#   [5] No row carries an empty field (TAB-IFS collapse class): exactly 4 fields, none empty.
#   [6] A missing classifier lib is LOUD: the health check writes LIB_MISSING (never ok) and the
#       lister exits 2.
#   [7] An unparseable manifest (present, invalid JSON) is ONE row — UNPARSEABLE, naming the
#       manifest — with the lister exiting 1 (never 0, "nothing broken") and the health check
#       writing UNPARSEABLE (never ok, never BROKEN:1). No other row: nothing is classified, so
#       nothing is ever relinked, from a manifest that cannot be read.
#   [8] Invalid means what JSON.parse rejects: concatenated values (`{…}\n{}`) — jq exits 0 on it
#       — are that same lone UNPARSEABLE row. The per-form matrix is probe-hooks-wiring.sh O-T.
#   [9] The classifier cannot run without `node` (it parses with JSON.parse): hw_classify returns
#       2 and prints nothing, the lister exits 2, and a classifier returning 2 makes the health
#       check write LIB_MISSING — never ok, never UNPARSEABLE.
#  [10] A launcher command (`bash "$H/dhx-node-run.sh" "$H/<guard>"`, 2026-10-13) is judged for BOTH
#       scripts: the guard's missing link is a MISSING_LINK row, not silence; the pre-launcher lib
#       (pinned 31e6dfd4) reads the same tree as healthy (negative control).
#
# Fixture isolation: fake $HOME under mktemp plus the env overrides both consumers honour
# (DHX_HOOKS_MANIFEST, DHX_HOOKS_REPO_ROOT, DHX_HOOKS_INSTALL_DIR, DHX_HOOKS_WIRING_LIB). Resolves
# the lib, lister and health check from this probe's own checkout, so a worktree tests its WIP.
#
# How to run:
#   bash tests/probes/probe-hooks-wiring-classify.sh

# SAFE_FOR_LIVE: yes   (mktemp + full env-var override (HOME, DHX_HOOKS_MANIFEST, DHX_HOOKS_REPO_ROOT, DHX_HOOKS_INSTALL_DIR, DHX_HOOKS_WIRING_LIB); never touches live repo or ~/.claude/hooks)
set -u

PROBE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT="$(cd "$PROBE_DIR/../.." && pwd)"
HEALTH_CHECK="$ROOT/dhx/dhx-health-check.sh"
LISTER="$ROOT/scripts/hooks-wiring-status.sh"
LIB="$ROOT/scripts/lib/hooks-wiring.sh"
for f in "$HEALTH_CHECK" "$LISTER" "$LIB"; do
  [[ -f "$f" ]] || { echo "FATAL: missing $f" >&2; exit 99; }
done

T=$(mktemp -d)
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d failed for T (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok()  { echo "  OK   $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL $1"; FAIL=$((FAIL + 1)); }

# fixture <name> <manifest-json>: fresh home, dhx repo with a.sh b.sh c.sh. An ARGUMENT, not stdin:
# `manifest … | fixture …` would run fixture in a pipeline subshell and lose $F.
fixture() {
  F="$T/$1"; mkdir -p "$F/home/.claude/hooks" "$F/home/.cache/dhx" "$F/repo/dhx"
  for s in a b c; do printf '#!/bin/bash\necho %s\n' "$s" > "$F/repo/dhx/$s.sh"; done
  printf "%s\n" "$2" > "$F/hooks.json"
}
link() { ln -s "$F/repo/dhx/$2" "$F/home/.claude/hooks/$1"; }
# `env`, not bare assignment words: `${LIBOVR:+VAR=…}` expands AFTER assignment parsing, so bash
# would run it as a command name (rc=127).
fx_env() {
  env HOME="$F/home" DHX_HOOKS_MANIFEST="$F/hooks.json" DHX_HOOKS_REPO_ROOT="$F/repo/dhx" \
    DHX_HOOKS_INSTALL_DIR="$F/home/.claude/hooks" CLAUDE_CONFIG_DIR="$F/home/.claude" \
    ${LIBOVR:+"DHX_HOOKS_WIRING_LIB=$LIBOVR"} "$@"
}
lister() { fx_env bash "$LISTER" 2>/dev/null; }
health() {
  fx_env bash "$HEALTH_CHECK" <<<'{"session_id":"probe-hwc"}' >/dev/null 2>&1
  jq -r '.hooks_wiring // "absent"' "$F/home/.cache/dhx/health.json" 2>/dev/null || echo unreadable
}
manifest() {  # manifest <command>... → a SessionStart block carrying each command
  local cmds='[]' c
  for c in "$@"; do cmds=$(jq --arg c "$c" '. + [{"type":"command","command":$c}]' <<<"$cmds"); done
  jq -n --argjson h "$cmds" '{hooks:{SessionStart:[{hooks:$h}]}}'
}
H='$HOME/.claude/hooks'
LIBOVR=""

echo "[1] every cause named"
fixture causes "$(manifest "bash \"$H/a.sh\"" "bash \"$H/b.sh\" pre 2>/dev/null || true" "bash $H/c.sh" \
  "bash \"$H/gone.sh\"" 'FOO=1 bash "$HOME/.claude/hooks/a.sh"')"
printf 'local edit\n' > "$F/home/.claude/hooks/b.sh"        # REAL_FILE
ln -s "$F/nowhere.sh" "$F/home/.claude/hooks/c.sh"          # WRONG_TARGET (dangling)
out=$(lister); rc=$?                                         # a.sh: no link → MISSING_LINK  # mkdir-gate: prints the lister rows, never a path
[[ $rc -eq 1 ]] && ok "lister rc=1 with rows" || bad "lister rc=$rc, expected 1"
for want in "MISSING_LINK	$F/home/.claude/hooks/a.sh	$F/repo/dhx/a.sh" \
            "REAL_FILE	$F/home/.claude/hooks/b.sh	$F/repo/dhx/b.sh" \
            "WRONG_TARGET	$F/home/.claude/hooks/c.sh	$F/repo/dhx/c.sh" \
            "SCRIPT_MISSING	$F/home/.claude/hooks/gone.sh	-" \
            "UNPARSED	-	-"; do
  grep -qF "$want" <<<"$out" && ok "row: ${want%%	*}" || bad "missing row: $want"
done

echo "[2] exact target — a link to ANOTHER dhx script is WRONG_TARGET"
fixture exact "$(manifest "bash \"$H/a.sh\"" "bash \"$H/b.sh\"")"
link a.sh a.sh; link b.sh a.sh                               # b.sh → dhx/a.sh: inside the repo, wrong file
out=$(lister)  # mkdir-gate: prints the lister rows, never a path
grep -qF "WRONG_TARGET	$F/home/.claude/hooks/b.sh	$F/repo/dhx/b.sh" <<<"$out" \
  && ok "link to a sibling dhx script caught" || bad "sibling-target link not caught: [$out]"
[[ "$(health)" == "BROKEN:1" ]] && ok "health reads BROKEN:1" || bad "health=$(health), expected BROKEN:1"  # mkdir-gate: prints the health.json verdict, never a path

echo "[3] healthy wiring is silent"
fixture healthy "$(manifest "bash \"$H/a.sh\"" "node \"$H/b.sh\" x")"
link a.sh a.sh; link b.sh b.sh
out=$(lister); rc=$?  # mkdir-gate: prints the lister rows, never a path
[[ $rc -eq 0 && -z "$out" ]] && ok "lister silent, rc=0" || bad "lister rc=$rc out=[$out]"
[[ "$(health)" == "ok" ]] && ok "health reads ok" || bad "health=$(health), expected ok"  # mkdir-gate: prints the health.json verdict, never a path

echo "[4] count and rows agree; lister de-duplicates per link"
fixture agree "$(manifest "bash \"$H/a.sh\" pre" "bash \"$H/a.sh\" post" "bash \"$H/b.sh\"")"
link b.sh b.sh                                               # a.sh missing, run by TWO commands
rows=$(HOME="$F/home"; source "$LIB"; hw_classify "$F/hooks.json" /nonexistent "$F/repo/dhx" "$F/home/.claude/hooks" | grep -c .)
[[ "$(health)" == "BROKEN:$rows" && $rows -eq 2 ]] && ok "health BROKEN:$rows == classifier rows" || bad "health=$(health) classifier rows=$rows (want BROKEN:2 / 2)"  # mkdir-gate: prints the health.json verdict, never a path
[[ $(lister | grep -c .) -eq 1 ]] && ok "lister prints one row for the shared script" || bad "lister printed $(lister | grep -c .) rows, expected 1"  # mkdir-gate: prints the lister rows, never a path

echo "[5] no empty fields"
F="$T/causes"; out=$(lister); badrow=0  # mkdir-gate: prints the lister rows, never a path
while IFS= read -r row; do
  n=$(awk -F'\t' '{print NF}' <<<"$row")
  empty=$(awk -F'\t' '{for(i=1;i<=NF;i++) if($i=="") {print 1; exit}}' <<<"$row")
  [[ $n -eq 4 && -z "$empty" ]] || { badrow=1; echo "    bad row: [$row]"; }
done <<<"$out"
[[ $badrow -eq 0 && -n "$out" ]] && ok "every row has 4 non-empty fields" || bad "row shape violated"

echo "[6] missing lib is loud"
fixture nolib "$(manifest "bash \"$H/a.sh\"")"
link a.sh a.sh
LIBOVR="$F/no-such-lib.sh"
[[ "$(health)" == "LIB_MISSING" ]] && ok "health reads LIB_MISSING" || bad "health=$(health), expected LIB_MISSING"  # mkdir-gate: prints the health.json verdict, never a path
lister >/dev/null; rc=$?
[[ $rc -eq 2 ]] && ok "lister rc=2" || bad "lister rc=$rc, expected 2"
LIBOVR=""

echo "[7] unparseable manifest is one named row, never healthy"
fixture badjson '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"bash \"$HOME/.claude/hooks/a.sh\""'
link a.sh a.sh
jq -e . "$F/hooks.json" >/dev/null 2>&1 && { echo "FAIL fixture setup: badjson manifest parses"; exit 1; }
out=$(lister); rc=$?  # mkdir-gate: prints the lister rows, never a path
[[ $rc -eq 1 ]] && ok "lister rc=1 (not 0)" || bad "lister rc=$rc, expected 1"
[[ "$out" == "UNPARSEABLE	-	-	$F/hooks.json" ]] && ok "lone UNPARSEABLE row names the manifest" \
  || bad "lister out=[$out]"
[[ "$(health)" == "UNPARSEABLE" ]] && ok "health reads UNPARSEABLE" || bad "health=$(health), expected UNPARSEABLE"  # mkdir-gate: prints the health.json verdict, never a path

echo "[8] concatenated JSON values are unparseable, though jq accepts them"
fixture concat "$(manifest "bash \"$H/a.sh\"")
{}"
link a.sh a.sh
jq . "$F/hooks.json" >/dev/null 2>&1 || { echo "FAIL fixture setup: jq rejects the concat manifest — not the jq-accepted class"; exit 1; }
out=$(lister); rc=$?  # mkdir-gate: prints the lister rows, never a path
[[ $rc -eq 1 && "$out" == "UNPARSEABLE	-	-	$F/hooks.json" ]] && ok "lister: lone UNPARSEABLE row, rc=1" \
  || bad "lister rc=$rc out=[$out]"
[[ "$(health)" == "UNPARSEABLE" ]] && ok "health reads UNPARSEABLE" || bad "health=$(health), expected UNPARSEABLE"  # mkdir-gate: prints the health.json verdict, never a path

echo "[9] no node → the classifier cannot run, and says so"
fixture nonode "$(manifest "bash \"$H/a.sh\"")"
link a.sh a.sh
mkdir -p "$T/nonode-bin"
ln -s "$(command -v readlink)" "$T/nonode-bin/readlink"
out=$(PATH="$T/nonode-bin"; source "$LIB"; hw_classify "$F/hooks.json" /x "$F/repo/dhx" "$F/home/.claude/hooks"); rc=$?
[[ $rc -eq 2 && -z "$out" ]] && ok "hw_classify rc=2, no rows, with node off PATH" || bad "hw_classify rc=$rc out=[$out]"
for b in bash dirname awk; do ln -s "$(command -v $b)" "$T/nonode-bin/$b"; done
out=$(fx_env PATH="$T/nonode-bin" bash "$LISTER" 2>/dev/null); rc=$?  # mkdir-gate: prints the command output, never a path
[[ $rc -eq 2 && -z "$out" ]] && ok "lister rc=2 with node off PATH (never 0)" || bad "lister rc=$rc out=[$out]"
printf 'hw_classify() { return 2; }\n' > "$T/rc2-lib.sh"
LIBOVR="$T/rc2-lib.sh"
[[ "$(health)" == "LIB_MISSING" ]] && ok "classifier rc=2 → health LIB_MISSING" || bad "health=$(health), expected LIB_MISSING"  # mkdir-gate: prints the health.json verdict, never a path
LIBOVR=""

echo "[10] a launcher command is judged for the launcher AND the script it runs"
fixture launcher "$(manifest "bash \"$H/dhx-node-run.sh\" \"$H/a.sh\"")"
printf '#!/bin/bash\nexec "$@"\n' > "$F/repo/dhx/dhx-node-run.sh"
link dhx-node-run.sh dhx-node-run.sh                        # launcher linked, a.sh not
out=$(LIBOVR="${HWC_LIB:-$LIB}" lister); rc=$?               # mkdir-gate: prints the lister rows, never a path
[[ $rc -eq 1 ]] && grep -qF "MISSING_LINK	$F/home/.claude/hooks/a.sh	$F/repo/dhx/a.sh" <<<"$out" \
  && ok "[10a] the launched script's missing link is a MISSING_LINK row (rc=1)" || bad "[10a] rc=$rc out=[$out]"
git -C "$ROOT" show 31e6dfd4:scripts/lib/hooks-wiring.sh > "$T/pre-launcher-lib.sh" 2>/dev/null
if [[ -s "$T/pre-launcher-lib.sh" ]] && ! grep -q 'hw_paths' "$T/pre-launcher-lib.sh"; then
  out=$(LIBOVR="$T/pre-launcher-lib.sh" lister); rc=$?       # mkdir-gate: prints the lister rows, never a path
  [[ $rc -eq 0 && -z "$out" ]] && ok "[10c] negative control: the pre-launcher lib reads the same tree as healthy" \
    || bad "[10c] pre-launcher lib rc=$rc out=[$out]"
else
  bad "[10c] fixture setup: pre-launcher lib at 31e6dfd4 unavailable"
fi
link a.sh a.sh
out=$(LIBOVR="${HWC_LIB:-$LIB}" lister); rc=$?               # mkdir-gate: prints the lister rows, never a path
[[ $rc -eq 0 && -z "$out" ]] && ok "[10b] both linked: no rows, rc=0" || bad "[10b] rc=$rc out=[$out]"
LIBOVR=""

echo
echo "PASS: $PASS  FAIL: $FAIL"
[[ $FAIL -eq 0 ]]
