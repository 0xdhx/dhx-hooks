#!/usr/bin/env bash
# probe-deploy-dhx-hooks.sh — commit-bound hook delivery: scripts/deploy-dhx-hooks.sh, its
# reference-transaction trigger, and the readers that judge it (scripts/lib/dhx-delivery.sh
# dd_health, the health check's hooks_delivery and hooks_wiring root, the statusline token).
#
# Backs: docs/decisions.md 2026-10-09 "dhx hooks delivered from a commit-bound deployed copy" row, and
#        the 2026-10-31 "validated activation" row (main = recorded, current = validated).
#
# The validation worker's tier is stubbed (DHX_WORKER_TIER_CMD writes the verdict named in $TIERV, or
# $TIERV.<sha> when present) and started detached by the deployer itself (DHX_WORKER_NO_SYSTEMD=1), as
# the systemd --user service does live; the real sealed tier is exercised by the worker's own probe
# (probe-validation-worker.sh) and the live smoke in reports/2026-10-31-validated-activation/.
#
# A fixture repo carries the code under test (copied from this tree) plus three tiny hooks whose
# output names their version, and is wired through the REAL fleet dispatcher (core.hooksPath) when
# this host has it, so the trigger fires the way it does on the live repo. Cells:
#   [A] deploy: queued, validated and activated by the worker; current names main, stamp + content
#       key, read-only tree, smoke-probe log 9/9
#   [B] install-trigger links .git/hooks/reference-transaction to the deployed trigger
#   [C] a normal `git commit` is recorded, validated and activated; the live copy carries the change
#   [D] a docs-only commit is validated and activated too (current = the newest validated revision);
#       the delivered content is unchanged
#   [E] a private-index landing (commit-tree + `update-ref HEAD NEW OLD`, GIT_INDEX_FILE exported)
#       deploys — post-commit never fires for it, which is why the trigger is reference-transaction
#   [F] a lane-branch commit in a linked worktree deploys nothing
#   [G] an uncommitted (truncated) edit in the working tree leaves the live copy unchanged
#   [H] a validated commit carrying a truncated guard fails the pre-swap smoke probe at activation:
#       current stays, last-failure names it, check exits 1, health reads FAILED, and the fix activates
#   [I] rollback pins an earlier sha; the worker validates but does not activate while pinned;
#       `deploy` clears the pin and activates the validated revision at once; deploy refuses to go back
#   [J] cutover repoints only links into the repo, atomically, and records them; the live link
#       follows commits and ignores worktree edits; the health check writes hooks_wiring ok +
#       hooks_delivery ok, then STALLED / BEHIND / LINKS:1 when made so; uncutover restores the targets
#   [K] cutover refuses (changes nothing) when a link's target is not in the deployed tree
#   [L] three concurrent workers (the trigger's and two by hand) make exactly one attempt per revision
#       and leave one whole current
#   [M] the trigger exits 0 on every state and on garbage stdin (a non-zero `prepared` is a veto)
#   [N] the statusline token: every state's text, and width within the 76-char ceiling
#   [O] `probe` on a tree with a truncated bash guard fails statically (bash -n)
#   [P] a hook registered onFailure:"block" is held to CC's block rules (HP-088): a harmless call
#       per matcher tool must allow, empty/garbage must exit 0 or 2, no malformed decision JSON,
#       inside the DECLARED timeout; the same exit-1 hook without the field still passes
#   [Q] unlink retires a hook's link: refuses while its file is still in the live root (repo when
#       staged, current when delivered), removes the link and its cutover.tsv row (mtime kept) once
#       it is gone, drops a row whose link was already removed by hand, re-runs as a no-op, and
#       refuses a foreign link, a regular file and a path outside the hook dirs
#   [R] a red (blocked) verdict never activates: current stays, health RED, check names the reds;
#       `retry` runs another complete attempt and a green one activates
#   [S] an environmental-only red backs off and re-runs the complete tier; past the retry limit it
#       blocks (operator ruling F2)
#   [T] nominate validates an older recorded revision first and activates it while main's newest is
#       red; refuses a revision not on main and one behind current (ruling F3)
#   [U] pending_since: a newer record never resets the oldest unactivated change's clock (ruling F7);
#       rollback refuses a revision that was never live
#   [W] first activation on a fresh host (scripts/first-activation.sh, operator ruling A 2026-12-05): from
#       an empty DHX_GUARDS_HOME and ~/.claude/hooks every deploy verb refuses naming the procedure, and
#       so does deliver before stage and stage on a dirty checkout (the reordered-step negative
#       controls); stage smoke-probes the checkout and links every hook into it; deliver runs the tier
#       while current is still absent, then ends with the worker timer enabled (a stateful systemctl
#       stub; no real user manager), the trigger linked, every link through current and check exiting
#       0; stage then refuses, and a commit is recorded by the installed trigger
#   [X] scripts/install-dhx-tools.sh: creates the ~/.claude/dhx-tools link when absent, a rerun changes nothing,
#       a foreign link, a dangling link and a real file are refused and left untouched, a linked worktree is
#       refused; stage refuses before any hook link when it does ([W8b]: stage made the link)
#   [Y] scripts/seed-shared-settings.js over the real snapshot and inventory: every entry classified; the seed
#       carries deny, statusLine, load-assert, env and removes only the named machine-bound entries, values
#       unchanged; unclassified entries and planted foreign paths refuse; the merge fills a fresh file (mode
#       kept), is idempotent, refuses a differing deny set / statusLine / env value / profile link / shape /
#       missing file, keeps a reordered equal deny list, target keys and hooks, and adds load-assert once
#
# Run: bash tests/probes/probe-deploy-dhx-hooks.sh
# SAFE_FOR_LIVE: yes   (fixture repo, HOME, CLAUDE_CONFIG_DIR and DHX_GUARDS_HOME all under one mktemp
#                       root, removed on exit; every GIT_* variable is unset first, so a run inside a
#                       pre-commit tier cannot reach the real index; the pre-swap probe's sandbox binds
#                       / read-only)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (~20 activations of a 3-hook fixture + 7 probes, ~90 s idle)
# SUITE_TIMEOUT: 480
# CC-STDERR-EXEMPT: spawns no Claude Code child.
set -uo pipefail

for v in $(compgen -e); do case "$v" in GIT_*) unset "$v" ;; esac; done

REAL="$(cd "$(dirname "$0")/../.." && pwd -P)"
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
PASS=0
FAIL=0
ok()   { echo "OK   $1"; PASS=$((PASS + 1)); }
bad()  { echo "FAIL $1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; FAIL=$((FAIL + 1)); }
ck()   { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3" "expected [$1] got [$2]"; fi; }
finish() { echo; echo "$PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit $?; }

T=$(mktemp -d "${TMPDIR:-/tmp}/dhx-deploy-probe.XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d under ${TMPDIR:-/tmp}"; exit 1; }
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT

for tool in bwrap node jq flock setsid; do
  command -v "$tool" >/dev/null 2>&1 || { bad "capability: $tool on PATH" "the deploy cannot run without it, so this is a FAIL, not a SKIP"; finish; }
done

R="$T/repo" H="$T/home" S="$T/state" ORIG_HOME="$HOME"
mkdir -p "$R/dhx" "$R/config" "$R/scripts/lib" "$R/scripts/hooks" "$R/dhx-plugin/plugins/dhx/hooks" \
         "$H/.claude/hooks" "$T/elsewhere" || { echo "FAIL fixture setup: mkdir"; exit 1; }
echo '{}' > "$H/.claude/settings.json" || { echo "FAIL fixture setup: settings"; exit 1; }
export HOME="$H" CLAUDE_CONFIG_DIR="$H/.claude" DHX_GUARDS_HOME="$S" DHX_DEPLOY_PROBE_JOBS=9
# The deployer reads XDG_CONFIG_HOME (worker-environ, the units): an inherited one points [V] at the
# caller's files (2026-12-05: [V3] and [V7] red under a scratch-HOME run that exported it).
unset XDG_CONFIG_HOME XDG_STATE_HOME
# The worker: started detached by the deployer (as systemd does live), its tier stubbed by a verdict file.
# An inherited worker seam would point the worker under test at someone else's state (2026-11-01: run inside
# a worker started with DHX_WORKER_ENVIRON, [V3] and [V7] read that file instead of the fixture).
unset DHX_WORKER_ENVIRON DHX_WORKER_JOBS DHX_WORKER_ENV_RETRIES DHX_WORKER_BACKOFF_S
export DHX_WORKER_NO_SYSTEMD=1 DHX_WORKER_STATE="$T/wstate" TIERV="$T/tier.verdict"
export DHX_WORKER_TIER_CMD='v=$(cat "$TIERV.$2" 2>/dev/null || cat "$TIERV" 2>/dev/null || echo green)
case "$v" in green) k=pass ;; env) k=timeout ;; *) k=assertion ;; esac
printf "probe-fixture.sh\t%s\t0\n" "$k" > "$3/results.tsv"; printf "%s\n" "$v" > "$3/verdict"'
export GIT_AUTHOR_NAME=probe GIT_AUTHOR_EMAIL=probe@invalid GIT_COMMITTER_NAME=probe GIT_COMMITTER_EMAIL=probe@invalid

cp -p "$REAL/scripts/deploy-dhx-hooks.sh" "$R/scripts/" && cp -p "$REAL/scripts/lib/dhx-delivery.sh" "$R/scripts/lib/" \
  && cp -p "$REAL/scripts/hooks/dhx-deploy-trigger.sh" "$R/scripts/hooks/" && cp -p "$REAL/scripts/first-activation.sh" "$R/scripts/" \
  && cp -p "$REAL/scripts/install-dhx-tools.sh" "$REAL/scripts/dhx-upstream-bypass.sh" "$R/scripts/" \
  || { echo "FAIL fixture setup: copying the code under test"; exit 1; }

# The guard ends in an if-block, so cutting its last 12 bytes ("fi\nexit 0\n") leaves it unparseable.
guard_sh() { printf '#!/usr/bin/env bash\n# fixture guard\ncat >/dev/null 2>&1\nif true; then\n  echo "guard-sh %s"\nfi\nexit 0\n' "$1" > "$R/dhx/dhx-guard.sh"; }
guard_js() { printf '#!/usr/bin/env node\n// fixture guard\nlet s = "";\nprocess.stdin.on("data", (d) => { s += d; });\nprocess.stdin.on("end", () => { console.log("guard-js %s"); });\n' "$1" > "$R/dhx/dhx-guard.js"; }
guard_sh v1; guard_js v1
printf '#!/usr/bin/env bash\ncat >/dev/null 2>&1\necho child\n' > "$R/dhx/dhx-child.sh"
printf '#!/usr/bin/env bash\ncat >/dev/null 2>&1\nbash "$HOME/.claude/hooks/dhx-child.sh" </dev/null\n' > "$R/dhx-plugin/plugins/dhx/hooks/session-start.sh"
echo '{"k": 1}' > "$R/config/fixture.json"
cat > "$R/dhx-plugin/plugins/dhx/hooks/hooks.json" <<'EOF'
{"hooks": {
  "PreToolUse": [
    {"matcher": "Bash", "hooks": [{"type": "command", "command": "bash \"$HOME/.claude/hooks/dhx-guard.sh\"", "timeout": 5}]},
    {"matcher": "Read", "hooks": [{"type": "command", "command": "node \"$HOME/.claude/hooks/dhx-guard.js\"", "timeout": 5}]}],
  "SessionStart": [
    {"matcher": "startup|resume|clear|compact", "hooks": [{"type": "command", "command": "bash \"$HOME/.claude/hooks/session-start.sh\""}]}]
}}
EOF
chmod +x "$R"/dhx/*.sh "$R"/dhx-plugin/plugins/dhx/hooks/*.sh

g() { git -C "$R" "$@"; }
g init -q -b main 2>/dev/null || { echo "FAIL fixture setup: git init"; exit 1; }
[[ "$(git -C "$R" rev-parse --show-toplevel 2>/dev/null)" == "$R" ]] || { echo "FAIL fixture setup: $R is not its own repo"; exit 1; }
DISPATCHER=/usr/local/libexec/fleet-machinery/dispatcher
if [[ -x "$DISPATCHER/reference-transaction" ]]; then g config core.hooksPath "$DISPATCHER"; VIA="the fleet dispatcher's chain"
else g config core.hooksPath "$R/.git/hooks"; VIA="git's own .git/hooks"; fi
g add -A && g commit -q -m v1 || { echo "FAIL fixture setup: first commit"; exit 1; }

D() { bash "$R/scripts/deploy-dhx-hooks.sh" "$@"; }
stamp() { sed -n "s/^$2=//p" "$1/.dhx-deploy" 2>/dev/null; }
cur_sha() { stamp "$S/current" sha; }
main_sha() { g rev-parse refs/heads/main; }
live_sh() { printf '{}' | bash "$S/current/dhx/dhx-guard.sh" 2>&1; }
# wait_for <seconds> <command...> — poll until the command succeeds. <seconds> is the bound at f=1; it
# scales by the runner's load factor (_WF_PCT = 100 f, read once), rounded up to whole 0.2 s steps.
_WF_PCT=$(probe_scaled 100)
wait_for() { local t=$(( ($1 * 5 * _WF_PCT + 99) / 100 )); shift; while (( t-- > 0 )); do "$@" && return 0; sleep 0.2; done; "$@"; }
deployed() { [[ "$(cur_sha)" == "$1" ]]; }
logged() { grep -q -- "$1" "$S/deploy.log" 2>/dev/null; }
idle() { flock -n "$S/.worker.lock" true 2>/dev/null; }
verdict() { sed -n "s/^$2=//p" "$S/verdicts/$1" 2>/dev/null; }
has_verdict() { [[ "$(verdict "$1" status)" == "$2" ]]; }
dh() { ( . "$REAL/scripts/lib/dhx-delivery.sh"; dd_health ); }  # mkdir-gate: dd_health prints a health token, creates nothing

# [A] -----------------------------------------------------------------------------------------
echo "=== [A] deploy ==="
D deploy >"$T/a.out" 2>&1; rc=$?
ck 0 "$rc" "[A1] deploy exits 0 (queued for the worker)$( [ $rc -ne 0 ] && printf ' — %s' "$(head -c 300 "$T/a.out")")"
wait_for 60 deployed "$(main_sha)" && ok "[A1b] the worker validated main and activated it" || bad "[A1b] worker activated main" "$(tail -4 "$S/deploy.log")"
ck green "$(verdict "$(main_sha)" status)" "[A1c] the verdict file records green"
ck "$(main_sha)" "$(cur_sha)" "[A2] current's stamp names main"
ck "$(main_sha)" "$(readlink "$S/current")" "[A3] current is a link to the <sha> dir"
ck "$R" "$(stamp "$S/current" repo)" "[A4] stamp names the source repo"
k_main=$( . "$R/scripts/lib/dhx-delivery.sh"; dd_content_key "$R" HEAD )  # mkdir-gate: a sha1, never a path; the lib's functions create nothing
[[ -n "$k_main" && "$k_main" == "$(stamp "$S/current" content_key)" ]] \
  && ok "[A5] stamp content_key == dd_content_key(main)" || bad "[A5] stamp content_key == dd_content_key(main)" "main=$k_main stamp=$(stamp "$S/current" content_key)"
[[ "$(stamp "$S/current" content_key)" != da39a3ee5e6b4b0d3255bfef95601890afd80709 ]] \
  && ok "[A6] content key is not the sha1 of empty input" || bad "[A6] content key is not the sha1 of empty input"
[[ ! -w "$S/current/dhx/dhx-guard.sh" && ! -w "$S/current/dhx" ]] && ok "[A7] deployed tree is read-only" || bad "[A7] deployed tree is read-only"
ck "guard-sh v1" "$(live_sh)" "[A8] live copy runs"
grep -q '^runtime: 9 run(s), 9 ok' "$S/probe-logs/$(main_sha).log" 2>/dev/null \
  && ok "[A9] pre-swap probe ran 3 commands x 3 payloads, all ok" || bad "[A9] pre-swap probe 9/9" "$(sed -n 1,4p "$S/probe-logs/$(main_sha).log" 2>/dev/null)"
[[ -L "$S/current/dhx-plugin/plugins/dhx/hooks/hooks.json" || -f "$S/current/dhx-plugin/plugins/dhx/hooks/hooks.json" ]] \
  && [[ -f "$S/current/scripts/deploy-dhx-hooks.sh" && -f "$S/current/config/fixture.json" ]] \
  && ok "[A10] every delivered tree is present (dhx, scripts, config, dhx-plugin)" || bad "[A10] delivered trees present"

# [B] -----------------------------------------------------------------------------------------
echo "=== [B] trigger install ==="
D install-trigger --repo "$R" >/dev/null 2>&1; rc=$?
ck 0 "$rc" "[B1] install-trigger exits 0"
ck "$S/current/scripts/hooks/dhx-deploy-trigger.sh" "$(readlink "$R/.git/hooks/reference-transaction")" "[B2] .git/hooks/reference-transaction -> the DEPLOYED trigger"
D check --repo "$R" >"$T/b.out" 2>&1; ck 0 "$?" "[B3] check is clean in staged mode with the trigger installed"

# [C] -----------------------------------------------------------------------------------------
echo "=== [C] normal commit deploys (via $VIA) ==="
guard_sh v2; g commit -q -am v2 || bad "[C0] fixture commit v2"
C_SHA=$(main_sha)
wait_for 150 deployed "$C_SHA" && ok "[C1] git commit moved main → the trigger deployed it" || bad "[C1] commit deployed" "current=$(cur_sha) want=$C_SHA log: $(tail -3 "$S/deploy.log")"
ck "guard-sh v2" "$(live_sh)" "[C2] the live copy carries the committed change"

# [D] -----------------------------------------------------------------------------------------
echo "=== [D] docs-only commit ==="
echo docs > "$R/README.md"; g add README.md; g commit -q -m docs
D_SHA=$(main_sha)
wait_for 60 deployed "$D_SHA" && ok "[D1] a docs-only commit is validated and activated (current = newest validated)" || bad "[D1] docs-only activated" "$(tail -3 "$S/deploy.log")"
ck "$(stamp "$S/$C_SHA" content_key)" "$(stamp "$S/current" content_key)" "[D2] the delivered content is the previous revision's (same content key)"
D check --repo "$R" >"$T/d.out" 2>&1; ck 0 "$?" "[D3] check is clean ($(grep -m1 '^recorded' "$T/d.out"))"

# [E] -----------------------------------------------------------------------------------------
echo "=== [E] private-index CAS landing ==="
OLD=$(main_sha)
guard_sh v3
PRIV="$T/priv.index"
GIT_INDEX_FILE="$PRIV" g read-tree "$OLD" && GIT_INDEX_FILE="$PRIV" g update-index --add dhx/dhx-guard.sh \
  && TREE=$(GIT_INDEX_FILE="$PRIV" g write-tree) && NEW=$(g commit-tree "$TREE" -p "$OLD" -m v3) \
  && GIT_INDEX_FILE="$PRIV" g update-ref HEAD "$NEW" "$OLD" || bad "[E0] private-index landing"
g read-tree HEAD   # resync the fixture's own index to the landed HEAD
ck "$NEW" "$(main_sha)" "[E1] update-ref HEAD NEW OLD moved main"
wait_for 150 deployed "$NEW" && ok "[E2] the landing (no post-commit) was deployed by reference-transaction" || bad "[E2] CAS landing deployed" "current=$(cur_sha) log: $(tail -3 "$S/deploy.log")"
ck "guard-sh v3" "$(live_sh)" "[E3] the live copy carries it"
E_SHA=$NEW

# [F] -----------------------------------------------------------------------------------------
echo "=== [F] lane commit ==="
g worktree add -q -b lane "$T/lane" 2>/dev/null || bad "[F0] worktree add"
printf '#!/usr/bin/env bash\necho lane\n' > "$T/lane/dhx/dhx-guard.sh"
git -C "$T/lane" commit -q -am lane || bad "[F0] lane commit"
LANE_SHA=$(git -C "$T/lane" rev-parse HEAD)
sleep 3; wait_for 60 idle
ck "$E_SHA" "$(cur_sha)" "[F1] a lane-branch commit deploys nothing"
grep -q "$LANE_SHA" "$S/deploy.log" && bad "[F2] lane sha absent from deploy.log" || ok "[F2] lane sha absent from deploy.log"

# [G] -----------------------------------------------------------------------------------------
echo "=== [G] uncommitted edit ==="
cp -p "$R/dhx/dhx-guard.sh" "$T/guard.bak"
head -c $(( $(stat -c %s "$T/guard.bak") - 12 )) "$T/guard.bak" > "$R/dhx/dhx-guard.sh"
bash -n "$R/dhx/dhx-guard.sh" 2>/dev/null && bad "[G0] the worktree edit really is truncated" || ok "[G0] the worktree guard is truncated (bash -n fails)"
ck "guard-sh v3" "$(live_sh)" "[G1] the live copy is unchanged by an uncommitted, truncated edit"
cp -p "$T/guard.bak" "$R/dhx/dhx-guard.sh"

# [H] -----------------------------------------------------------------------------------------
echo "=== [H] a commit that fails the pre-swap probe ==="
JS_FULL=$(cat "$R/dhx/dhx-guard.js")
head -c $(( ${#JS_FULL} / 2 )) <<<"$JS_FULL" > "$R/dhx/dhx-guard.js"
g commit -q -am broken-js
H_SHA=$(main_sha)
wait_for 150 logged "FAIL smoke sha=$H_SHA" && ok "[H1] the activation of the broken (validated) commit failed its smoke probe" || bad "[H1] smoke failure logged" "$(tail -3 "$S/deploy.log")"
ck "$E_SHA" "$(cur_sha)" "[H2] current stays on the last good tree"
[[ "$(sed -n 's/^sha=//p' "$S/last-failure" 2>/dev/null)" == "$H_SHA" ]] && ok "[H3] last-failure names the failed commit" || bad "[H3] last-failure"
D check --repo "$R" >"$T/h.out" 2>&1; rc=$?
[[ $rc -eq 1 ]] && grep -q 'failure' "$T/h.out" && ok "[H4] check exits 1 and names the failure" || bad "[H4] check names the failure" "rc=$rc $(head -c 400 "$T/h.out")"
[ -d "$S/$H_SHA" ] && bad "[H5] the failed tree is removed" || ok "[H5] the failed tree is removed"
wait_for 60 idle; ck FAILED "$( . "$REAL/scripts/lib/dhx-delivery.sh"; dd_pending_state )" "[H6] the pending state reads FAILED: the newest recorded revision validated but did not activate (dd_health shows it once cut over)"  # mkdir-gate: prints a token, creates nothing
printf '%s\n' "$JS_FULL" > "$R/dhx/dhx-guard.js"; guard_sh v5; g commit -q -am fixed
FIX_SHA=$(main_sha)
wait_for 150 deployed "$FIX_SHA" && ok "[H7] the fix deploys" || bad "[H7] fix deployed" "$(tail -3 "$S/deploy.log")"
# activate() swaps current before it drops last-failure, so [H7]'s `deployed` can return while the
# file still exists: wait on its absence (worker reds 2026-11-01, three attempts, one re-run green).
no_last_failure() { [[ ! -f "$S/last-failure" ]]; }
wait_for 60 no_last_failure && ok "[H8] a success clears last-failure" || bad "[H8] a success clears last-failure"

# [I] -----------------------------------------------------------------------------------------
echo "=== [I] rollback ==="
D rollback "$C_SHA" --repo "$R" >"$T/i.out" 2>&1; rc=$?
ck 0 "$rc" "[I1] rollback exits 0"
ck "$C_SHA" "$(cur_sha)" "[I2] current names the rollback target"
ck "guard-sh v2" "$(live_sh)" "[I3] rollback restores the earlier behaviour"
[ -f "$S/pin" ] && ok "[I4] rollback pins" || bad "[I4] rollback pins"
guard_sh v6; g commit -q -am v6
I_SHA=$(main_sha)
wait_for 60 has_verdict "$I_SHA" green && ok "[I5] the worker validates while pinned" || bad "[I5] validated while pinned" "$(tail -3 "$S/deploy.log")"
wait_for 30 idle
ck "$C_SHA" "$(cur_sha)" "[I6] current stays pinned"
D deploy --repo "$R" >/dev/null 2>&1; ck 0 "$?" "[I7] an explicit deploy exits 0"
ck "$I_SHA" "$(cur_sha)" "[I8] an explicit deploy brings main back"
[ -f "$S/pin" ] && bad "[I9] and clears the pin" || ok "[I9] and clears the pin"
D deploy "$C_SHA" --repo "$R" >"$T/i10.out" 2>&1; rc=$?
[[ $rc -eq 2 ]] && grep -q 'rollback' "$T/i10.out" && [[ "$(cur_sha)" == "$I_SHA" ]] \
  && ok "[I10] deploy refuses to go back (rc 2, names rollback) and changes nothing" || bad "[I10] deploy backwards refused" "rc=$rc $(head -c 200 "$T/i10.out")"

# [J] -----------------------------------------------------------------------------------------
echo "=== [J] cutover ==="
HD="$H/.claude/hooks"
for n in dhx-guard.sh dhx-guard.js dhx-child.sh; do ln -s "$R/dhx/$n" "$HD/$n"; done
ln -s "$R/dhx-plugin/plugins/dhx/hooks/session-start.sh" "$HD/session-start.sh"
echo 'x' > "$T/elsewhere/gsd-x.js"; ln -s "$T/elsewhere/gsd-x.js" "$HD/gsd-x.js"; echo 'y' > "$HD/regular.js"
D cutover --repo "$R" >"$T/j.out" 2>&1; rc=$?
ck 0 "$rc" "[J1] cutover exits 0$( [ $rc -ne 0 ] && printf ' — %s' "$(head -c 300 "$T/j.out")")"
allok=1
for rel in dhx/dhx-guard.sh dhx/dhx-guard.js dhx/dhx-child.sh dhx-plugin/plugins/dhx/hooks/session-start.sh; do
  n=${rel##*/}
  [[ "$(readlink "$HD/$n")" == "$S/current/$rel" && -f "$HD/$n" ]] || { allok=0; bad "[J2] $n -> $S/current/$rel" "got $(readlink "$HD/$n")"; }
done
(( allok )) && ok "[J2] every repo link now reads \$DHX_GUARDS_HOME/current/<rel> and resolves"
ck "$T/elsewhere/gsd-x.js" "$(readlink "$HD/gsd-x.js")" "[J3] a link outside the repo is untouched"
[[ -f "$HD/regular.js" && ! -L "$HD/regular.js" ]] && ok "[J4] a regular file is untouched" || bad "[J4] regular file untouched"
ck 4 "$(grep -c . "$S/cutover.tsv" 2>/dev/null)" "[J5] cutover.tsv records the 4 repointed links"
grep -qF "dhx-guard.sh"$'\t'"$R/dhx/dhx-guard.sh"$'\t'"$S/current/dhx/dhx-guard.sh" "$S/cutover.tsv" \
  && ok "[J6] a row carries <name> <pre-cutover target> <new target>" || bad "[J6] cutover row shape"
D check --repo "$R" >"$T/j7.out" 2>&1; ck 0 "$?" "[J7] check is clean once delivered"
# deploy.log stamps UTC; the mode line's cutover time must share the zone. TZ east of UTC so a
# local-time render cannot pass by coincidence.
grep -qF "delivered (cut over $(date -u -r "$S/cutover.tsv" +%Y-%m-%dT%H:%M:%SZ))" < <(TZ=Pacific/Kiritimati D check --repo "$R" 2>/dev/null) \
  && ok "[J7b] the cutover time prints in UTC (ISO-8601 Z), the deploy.log zone" || bad "[J7b] cutover time not UTC: $(grep -m1 '^mode' "$T/j7.out")"
ck ok "$(dh)" "[J8] dd_health ok"  # mkdir-gate: dh prints a health token, never a path
# SOURCE (2026-10-12): settings declaring the dhx-local marketplace anywhere but current/dhx-plugin.
printf '{"extraKnownMarketplaces":{"dhx-local":{"source":{"source":"directory","path":"%s"}}}}' "$R/dhx-plugin" > "$T/set-repo.json"
printf '{"extraKnownMarketplaces":{"dhx-local":{"source":{"source":"directory","path":"%s/"}}}}' "$S/current/dhx-plugin" > "$T/set-cur.json"
printf '{"model":"x"}' > "$T/set-none.json"
ck SOURCE "$(DHX_DELIVERY_SETTINGS="$T/set-repo.json" dh)" "[J8b] settings loading the manifest from the repo → SOURCE"  # mkdir-gate: dh prints a health token, never a path
ck ok "$(DHX_DELIVERY_SETTINGS="$T/set-cur.json" dh)" "[J8c] settings through current (trailing slash too) → ok"  # mkdir-gate: dh prints a health token, never a path
ck ok "$(DHX_DELIVERY_SETTINGS="$T/set-none.json" dh)" "[J8d] dhx-local not declared → ok (the keys heal's job, not delivery's)"  # mkdir-gate: dh prints a health token, never a path
DHX_DELIVERY_SETTINGS="$T/set-repo.json" D check --repo "$R" >"$T/j8e.out" 2>&1; rc=$?
ck 1 "$rc" "[J8e] check exits 1 on it"
grep -qF "plugin    settings loads the manifest from $R/dhx-plugin" "$T/j8e.out" && ok "[J8f] and names the path and the keys heal" || bad "[J8f] check plugin line: $(grep '^.*plugin' "$T/j8e.out" | head -c 200)"
DHX_DELIVERY_SETTINGS="$T/set-cur.json" D check --repo "$R" >"$T/j8g.out" 2>&1; ck 0 "$?" "[J8g] check is clean with the manifest through current"
guard_sh v7; g commit -q -am v7
wait_for 150 deployed "$(main_sha)" || true
ck "guard-sh v7" "$(printf '{}' | bash "$HD/dhx-guard.sh" 2>&1)" "[J9] after a commit, the LIVE LINK carries the change"
printf '#!/usr/bin/env bash\necho worktree-only\n' > "$R/dhx/dhx-guard.sh"
ck "guard-sh v7" "$(printf '{}' | bash "$HD/dhx-guard.sh" 2>&1)" "[J10] an uncommitted worktree edit does not reach the live link"
g checkout -q -- dhx/dhx-guard.sh
# The real health check, pointed at the fixture (its own repo root is this tree, its delivery state
# the fixture's): hooks_wiring through current, hooks_delivery from dd_health.
hc() { DHX_HOOKS_MANIFEST="$R/dhx-plugin/plugins/dhx/hooks/hooks.json" bash "$REAL/dhx/dhx-health-check.sh" <<<'{"session_id":"probe"}' >/dev/null 2>&1; jq -r "[.hooks_wiring, .hooks_delivery] | join(\" \")" "$H/.cache/dhx/health.json" 2>/dev/null; }
ck "ok ok" "$(hc)" "[J11] health check: hooks_wiring ok against current, hooks_delivery ok"
D uninstall-trigger --repo "$R" >/dev/null 2>&1
echo '{"k": 2}' > "$R/config/fixture.json"; g commit -q -am drift
D record --no-start --repo "$R" >/dev/null 2>&1; sleep 2
ck ok "$(dh)" "[J12a] recorded, no worker yet, inside the stall window → ok (silent while validation is due)"  # mkdir-gate: dh prints a health token, never a path
ck STALLED "$(DHX_DELIVERY_STALL_S=1 dh)" "[J12] pending and nothing moved past the stall window → STALLED"  # mkdir-gate: dh prints a health token, never a path
ck "ok STALLED" "$(DHX_DELIVERY_STALL_S=1 hc)" "[J13] the health check writes it"
ck BEHIND "$(DHX_DELIVERY_BEHIND_S=1 dh)" "[J13b] the oldest unactivated change past the age limit → BEHIND"  # mkdir-gate: dh prints a health token, never a path
D deploy --repo "$R" >/dev/null 2>&1; wait_for 60 deployed "$(main_sha)"; D install-trigger --repo "$R" >/dev/null 2>&1
ck ok "$(dh)" "[J14] deploy (validated + activated) + reinstall → ok"  # mkdir-gate: dh prints a health token, never a path
ln -sfn "$R/dhx/dhx-guard.sh" "$HD/dhx-guard.sh"
ck LINKS:1 "$(dh)" "[J15] a link pointed back into the repo → LINKS:1 (one link, counted once)"  # mkdir-gate: dh prints a health token, never a path
D check --repo "$R" >"$T/j16.out" 2>&1; ck 1 "$?" "[J16] check exits 1 on it"
ln -sfn "$S/current/dhx/dhx-guard.sh" "$HD/dhx-guard.sh"
D uncutover --repo "$R" >"$T/j17.out" 2>&1; ck 0 "$?" "[J17] uncutover exits 0"
allok=1
for rel in dhx/dhx-guard.sh dhx/dhx-guard.js dhx/dhx-child.sh dhx-plugin/plugins/dhx/hooks/session-start.sh; do
  n=${rel##*/}; [[ "$(readlink "$HD/$n")" == "$R/$rel" ]] || { allok=0; bad "[J18] $n restored" "got $(readlink "$HD/$n")"; }
done
(( allok )) && ok "[J18] uncutover restores every pre-cutover target exactly"
[ -f "$S/cutover.tsv" ] && bad "[J19] the record is retired" || ok "[J19] the record is retired (staged again)"
ck "$T/elsewhere/gsd-x.js" "$(readlink "$HD/gsd-x.js")" "[J20] uncutover leaves the foreign link alone"

# [K] -----------------------------------------------------------------------------------------
echo "=== [K] cutover refuses an undeployed target ==="
printf '#!/usr/bin/env bash\necho new\n' > "$R/dhx/dhx-new.sh"; ln -s "$R/dhx/dhx-new.sh" "$HD/dhx-new.sh"
D cutover --repo "$R" >"$T/k.out" 2>&1; rc=$?
ck 2 "$rc" "[K1] cutover refuses (rc 2) when a link's target is not deployed"
grep -q 'dhx-new.sh' "$T/k.out" && ok "[K2] and names it" || bad "[K2] names the offender" "$(head -c 300 "$T/k.out")"
ck "$R/dhx/dhx-guard.sh" "$(readlink "$HD/dhx-guard.sh")" "[K3] nothing was repointed"
[ -f "$S/cutover.tsv" ] && bad "[K4] no record written" || ok "[K4] no record written"
rm -f "$HD/dhx-new.sh" "$R/dhx/dhx-new.sh"

# [L] -----------------------------------------------------------------------------------------
echo "=== [L] concurrent workers ==="
wait_for 60 idle
guard_sh v8; g commit -q -am v8
L_SHA=$(main_sha)
D worker --repo "$R" >"$T/l1.out" 2>&1 & p1=$!
D worker --repo "$R" >"$T/l2.out" 2>&1 & p2=$!
wait $p1; r1=$?; wait $p2; r2=$?
ck "0 0" "$r1 $r2" "[L1] concurrent workers exit 0"
wait_for 60 deployed "$L_SHA" && wait_for 30 idle
ck 1 "$(verdict "$L_SHA" attempts)" "[L2] exactly one attempt for the revision (three workers started)"
D check --repo "$R" >"$T/l3.out" 2>&1; grep -q '^tree      intact' "$T/l3.out" && ok "[L3] current is whole and intact" || bad "[L3] current intact" "$(grep -E '^(tree|validated)' "$T/l3.out")"
left=$(ls -d "$S"/.staging.* "$S"/.rebuild.* "$S"/.current.* 2>/dev/null)
[ -z "$left" ] && ok "[L4] no staging leftovers" || bad "[L4] no staging leftovers" "$left"

# [M] -----------------------------------------------------------------------------------------
echo "=== [M] trigger contract ==="
TRG="$S/current/scripts/hooks/dhx-deploy-trigger.sh"
allz=1
for st in preparing prepared committed aborted ''; do
  for input in "garbage" "" "0000 1111 refs/heads/other"; do
    (cd "$R" && printf '%s\n' "$input" | bash "$TRG" $st >/dev/null 2>&1) || { allz=0; bad "[M1] state=${st:-none} input=${input:-empty} exits 0"; }
  done
done
(( allz )) && ok "[M1] exit 0 for every state x {garbage, empty, other ref}"

# [N] -----------------------------------------------------------------------------------------
echo "=== [N] statusline token ==="
# The wrapper resolves its renderer through ~/.claude/hooks at require time: the real HOME.
HOME="$ORIG_HOME" node -e '
const t = require(process.argv[1]).hooksDeliveryToken;
const strip = (s) => s.replace(/\x1b\[[0-9;]*m/g, "");
const want = {
  ok: "", MISSING: "⚠ delivery:missing — ~/repos/hooks/scripts/deploy-dhx-hooks.sh check",
  "LINKS:3": "⚠ delivery:links:3 — ~/repos/hooks/scripts/deploy-dhx-hooks.sh check",
  SOURCE: "⚠ delivery:source — ~/repos/hooks/scripts/deploy-dhx-hooks.sh check",
  FAILED: "⚠ delivery:failed — ~/repos/hooks/scripts/deploy-dhx-hooks.sh check",
  PINNED: "⚠ delivery:pinned — ~/repos/hooks/scripts/deploy-dhx-hooks.sh check",
  DRIFT: "⚠ delivery:behind-main — ~/repos/hooks/scripts/deploy-dhx-hooks.sh check",
  RED: "⚠ delivery:red — ~/repos/hooks/scripts/deploy-dhx-hooks.sh check",
  STALLED: "⚠ delivery:stalled — ~/repos/hooks/scripts/deploy-dhx-hooks.sh check",
  BEHIND: "⚠ delivery:behind-main — ~/repos/hooks/scripts/deploy-dhx-hooks.sh check",
  LIB_MISSING: "⚠ delivery:? — ~/repos/hooks/scripts/deploy-dhx-hooks.sh check",
  "LINKS:99999": "⚠ delivery:? — ~/repos/hooks/scripts/deploy-dhx-hooks.sh check",
};
let bad = 0;
for (const [s, w] of Object.entries(want)) { const g = strip(t(s)); if (g !== w) { bad++; console.log(`  ${s}: ${JSON.stringify(g)}`); } }
if (strip(t(undefined)) !== "") { bad++; console.log("  undefined renders"); }
const widest = Math.max(...["MISSING", "LINKS:9999", "SOURCE", "FAILED", "PINNED", "DRIFT", "RED", "STALLED", "BEHIND", "x"].map((s) => [...strip(t(s))].length));
console.log(`widest=${widest}`);
process.exit(bad === 0 && widest <= 76 ? 0 : 1);' "$REAL/dhx/statusline-wrapper.js" > "$T/n.out" 2>&1 </dev/null
ck 0 "$?" "[N1] every state's text, ok/absent silent, widest $(sed -n 's/^widest=//p' "$T/n.out") <= 76$( grep -v '^widest' "$T/n.out" | head -c 300)"

# [O] -----------------------------------------------------------------------------------------
echo "=== [O] probe on a truncated bash guard ==="
M="$T/mutant"; cp -a "$S/current/" "$M" && chmod -R u+w "$M"
f="$M/dhx/dhx-guard.sh"; printf '#!/usr/bin/env bash\nif true; then\n  echo half\n' > "$f"
D probe "$M" >"$T/o.out" 2>&1; rc=$?
ck 1 "$rc" "[O1] probe exits 1 on a tree with an unterminated bash guard"
grep -q 'bash -n dhx/dhx-guard.sh' "$T/o.out" && ok "[O2] and names the static failure" || bad "[O2] names bash -n failure" "$(head -c 400 "$T/o.out")"

# [P] -----------------------------------------------------------------------------------------
echo "=== [P] lockout gate for fail-closed hooks ==="
# fc_tree <name> <onFailure|-> <timeout> <js body run on stdin end, `s` = stdin text>
fc_tree() {
  FC="$T/fc-$1"; rm -rf "$FC"; cp -a "$S/current/" "$FC" && chmod -R u+w "$FC" || { FC=""; return 1; }
  printf 'let s = "";\nprocess.stdin.on("data", (d) => { s += d; });\nprocess.stdin.on("end", () => { %s });\n' "$4" > "$FC/dhx/dhx-fc.js"
  jq --arg of "$2" --argjson to "$3" '.hooks.PreToolUse += [{matcher: "Read|Grep|Bash", hooks: [({type: "command",
      command: "node \"$HOME/.claude/hooks/dhx-fc.js\"", timeout: $to} + (if $of == "-" then {} else {onFailure: $of} end))]}]' \
    "$FC/dhx-plugin/plugins/dhx/hooks/hooks.json" > "$FC/h.tmp" && mv "$FC/h.tmp" "$FC/dhx-plugin/plugins/dhx/hooks/hooks.json"
}
fc_run() {  # fc_run <cell> <name> <onFailure|-> <timeout> <want rc> <want text or -> <js body>
  fc_tree "$2" "$3" "$4" "$7" || { bad "$1 fixture setup: copy of current"; return; }
  D probe "$FC" > "$T/p-$2.out" 2>&1; local rc=$?
  if [ "$rc" = "$5" ] && { [ "$6" = - ] || grep -qF -- "$6" "$T/p-$2.out"; }; then ok "$1"
  else bad "$1" "rc=$rc (want $5); $(grep -m3 -E 'FAIL|fail-closed' "$T/p-$2.out" | head -c 400)"; fi
}
fc_run "[P1] a well-behaved fail-closed guard passes" good block 5 0 - 'process.exit(0);'
fc_run "[P2] a fail-closed guard exiting 1 fails the probe" exit1 block 5 1 'fail-closed hook denied a harmless' 'process.exit(1);'
fc_run "[P3] negative control: the same exit-1 guard WITHOUT onFailure passes (old bar)" exit1-open - 5 0 - 'process.exit(1);'
fc_run "[P4] a fail-closed guard denying only Bash fails (one harmless fixture per matcher tool)" bashonly block 5 1 'harmless Bash call' \
  'let t = ""; try { t = JSON.parse(s).tool_name; } catch {} if (t === "Bash") { process.stderr.write("no"); process.exit(2); } process.exit(0);'
fc_run "[P5] a fail-closed guard over its declared timeout fails (5 s cap, 6 s run)" slow block 5 1 'over its declared 5 s timeout' \
  'setTimeout(() => process.exit(0), 6000);'
fc_run "[P6] hookSpecificOutput without hookEventName fails (CC rejects it)" badjson block 5 1 'without hookEventName' \
  'console.log(JSON.stringify({ hookSpecificOutput: { permissionDecision: "allow" } })); process.exit(0);'
fc_run "[P7] a fail-closed guard exiting 3 on empty input fails" empty3 block 5 1 'exited 3 on empty input' \
  'process.exit(s === "" ? 3 : 0);'

# [Q] -----------------------------------------------------------------------------------------
echo "=== [Q] unlink a retired hook ==="
# State on entry: staged again ([J] uncutover), the repo links back in place, trigger installed.
for n in dhx-old.sh dhx-old2.sh; do
  printf '#!/usr/bin/env bash\ncat >/dev/null 2>&1\nexit 0\n' > "$R/dhx/$n"; chmod +x "$R/dhx/$n"; ln -s "$R/dhx/$n" "$HD/$n"
done
g add dhx/dhx-old.sh dhx/dhx-old2.sh && g commit -q -m old
D deploy --repo "$R" >/dev/null 2>&1; wait_for 150 deployed "$(main_sha)" || true
ln -s "$R/dhx/dhx-gone.sh" "$HD/dhx-gone.sh"
D unlink dhx/dhx-gone.sh >"$T/q1.out" 2>&1; ck 0 "$?" "[Q1] staged: unlink exits 0 on a repo link whose file is gone"
[[ ! -e "$HD/dhx-gone.sh" && ! -L "$HD/dhx-gone.sh" ]] && ok "[Q2] and removes it" || bad "[Q2] staged link removed" "$(readlink "$HD/dhx-gone.sh")"
D unlink dhx/dhx-old.sh >"$T/q3.out" 2>&1; ck 2 "$?" "[Q3] staged: refuses (rc 2) while the file is still in the repo"
ck "$R/dhx/dhx-old.sh" "$(readlink "$HD/dhx-old.sh")" "[Q4] and leaves the link"
D cutover --repo "$R" >"$T/q5.out" 2>&1; ck 0 "$?" "[Q5] fixture: cutover (records both old hooks)"
D unlink dhx/dhx-old.sh >"$T/q6.out" 2>&1; ck 2 "$?" "[Q6] delivered: refuses (rc 2) while the file is still in current"
if [[ "$(readlink "$HD/dhx-old.sh")" == "$S/current/dhx/dhx-old.sh" ]] && grep -q "^dhx-old.sh"$'\t' "$S/cutover.tsv"; then
  ok "[Q7] and changes nothing (link and row kept)"; else bad "[Q7] refusal changed nothing" "$(readlink "$HD/dhx-old.sh")"; fi
g rm -q dhx/dhx-old.sh dhx/dhx-old2.sh && g commit -q -m retire
D deploy --repo "$R" >/dev/null 2>&1; wait_for 150 deployed "$(main_sha)" || true
D check --repo "$R" >"$T/q8.out" 2>&1; ck 1 "$?" "[Q8] fixture: the retired hooks' links dangle and check faults"
grep -qF "retired hook? clear it: bash $S/current/scripts/deploy-dhx-hooks.sh unlink dhx/dhx-old.sh" "$T/q8.out" \
  && ok "[Q8b] and names the unlink that clears a dangling link" || bad "[Q8b] dangling hint" "$(grep -A4 '^links' "$T/q8.out" | head -c 400)"
# dhx-old2.sh takes the shape that needed this verb: link removed by hand, its row left recorded.
rm -f "$HD/dhx-old2.sh"
D check --repo "$R" >"$T/q8c.out" 2>&1
grep -qF "unlink dhx/dhx-old2.sh" "$T/q8c.out" && grep -qF "dhx-old2.sh -> <missing>" "$T/q8c.out" \
  && ok "[Q8c] a recorded link removed by hand: check names the same unlink" || bad "[Q8c] missing hint" "$(grep -A4 '^links' "$T/q8c.out" | head -c 400)"
touch -d @1000000000 "$S/cutover.tsv"; before=$(stat -c %Y "$S/cutover.tsv")
grep -v -e "^dhx-old.sh"$'\t' -e "^dhx-old2.sh"$'\t' "$S/cutover.tsv" > "$T/q-want.tsv"
D unlink dhx/dhx-old.sh >"$T/q9.out" 2>&1; ck 0 "$?" "[Q9] delivered: unlink exits 0 once the file is gone from current"
[[ ! -e "$HD/dhx-old.sh" && ! -L "$HD/dhx-old.sh" ]] && ok "[Q10] the link is removed" || bad "[Q10] link removed" "$(readlink "$HD/dhx-old.sh")"
D unlink dhx-old2.sh >"$T/q11.out" 2>&1; rc=$?
ck "0 deploy-dhx-hooks: unlinked dhx-old2.sh — removed: cutover.tsv row" "$rc $(cat "$T/q11.out")" "[Q11] a bare name whose link is already gone: drops the row alone"
cmp -s "$T/q-want.tsv" "$S/cutover.tsv" && ok "[Q12] cutover.tsv loses exactly those two rows, every other byte kept" \
  || bad "[Q12] cutover.tsv rows" "$(diff "$T/q-want.tsv" "$S/cutover.tsv" | head -c 300)"
ck "$before" "$(stat -c %Y "$S/cutover.tsv")" "[Q13] the record's mtime is carried over (check's cut-over date reads it)"
D check --repo "$R" >"$T/q14.out" 2>&1 && ok "[Q14] check is clean again" || bad "[Q14] check is clean again" "$(grep -A2 '^links' "$T/q14.out" | head -c 300)"
D unlink dhx/dhx-old.sh >"$T/q15.out" 2>&1; rc=$?
[[ $rc -eq 0 ]] && grep -q 'nothing to do' "$T/q15.out" && ok "[Q15] a re-run exits 0 and says nothing to do" || bad "[Q15] re-run" "rc=$rc $(head -c 200 "$T/q15.out")"
D unlink dhx/gsd-x.js >"$T/q16.out" 2>&1; rc=$?
[[ $rc -eq 2 && "$(readlink "$HD/gsd-x.js")" == "$T/elsewhere/gsd-x.js" ]] && ok "[Q16] refuses a link that points elsewhere, and keeps it" || bad "[Q16] foreign link" "rc=$rc"
D unlink dhx/regular.js >"$T/q17.out" 2>&1; rc=$?
[[ $rc -eq 2 && -f "$HD/regular.js" && ! -L "$HD/regular.js" ]] && ok "[Q17] refuses a regular file, and keeps it" || bad "[Q17] regular file" "rc=$rc"
D unlink scripts/x.sh >"$T/q18.out" 2>&1; ck 2 "$?" "[Q18] refuses a path outside dhx/ and the plugin hooks dir"

# [R] -----------------------------------------------------------------------------------------
echo "=== [R] a red verdict never activates ==="
wait_for 60 idle
R_PREV=$(cur_sha)
echo blocked > "$TIERV"; guard_sh v9; g commit -q -am v9-red; R_SHA=$(main_sha)
wait_for 60 has_verdict "$R_SHA" blocked && ok "[R1] the worker records the revision blocked" || bad "[R1] blocked verdict" "$(cat "$S/verdicts/$R_SHA" 2>/dev/null | tr '\n' ' ')"
wait_for 30 idle
ck "$R_PREV" "$(cur_sha)" "[R2] current stays on the last validated revision"
ck RED "$(dh)" "[R3] health reads RED"  # mkdir-gate: dh prints a health token, never a path
D check --repo "$R" >"$T/r4.out" 2>&1; rc=$?
[[ $rc -eq 1 ]] && grep -q 'reds: probe-fixture.sh' "$T/r4.out" && ok "[R4] check exits 1 and names the red probe" || bad "[R4] check names reds" "rc=$rc $(grep -E '^(recorded|verdict|  )' "$T/r4.out" | head -c 300)"
echo green > "$TIERV"
D retry --repo "$R" >"$T/r5.out" 2>&1; ck 0 "$?" "[R5] retry exits 0"
wait_for 60 deployed "$R_SHA" && ok "[R6] a green retry activates the revision" || bad "[R6] retry activated" "$(tail -3 "$S/deploy.log")"

# [S] -----------------------------------------------------------------------------------------
echo "=== [S] environmental reds: back off, re-run the complete tier, then block ==="
wait_for 60 idle
echo env > "$TIERV"; guard_sh v10; g commit -q -am v10-env; S_SHA=$(main_sha)
wait_for 60 has_verdict "$S_SHA" env && ok "[S1] an env-only red is recorded env (not blocked) with a backoff" || bad "[S1] env verdict" "$(cat "$S/verdicts/$S_SHA" 2>/dev/null | tr '\n' ' ')"
wait_for 30 idle
[[ "$(verdict "$S_SHA" next_try_at)" =~ ^[0-9]+$ ]] && ok "[S2] next_try_at is set" || bad "[S2] next_try_at"
D worker --repo "$R" >/dev/null 2>&1
ck 1 "$(verdict "$S_SHA" attempts)" "[S3] inside the backoff the worker does not re-run"
sed -i 's/^next_try_at=.*/next_try_at=0/' "$S/verdicts/$S_SHA"
DHX_WORKER_ENV_RETRIES=1 D worker --repo "$R" >/dev/null 2>&1
ck blocked "$(verdict "$S_SHA" status)" "[S4] past the retry limit an env red blocks"
[[ "$(verdict "$S_SHA" attempts)" -ge 2 ]] && ok "[S5] each retry was a complete attempt (attempts $(verdict "$S_SHA" attempts))" || bad "[S5] attempts"

# [T] -----------------------------------------------------------------------------------------
echo "=== [T] nominate ==="
echo green > "$TIERV"; D retry --repo "$R" >/dev/null 2>&1; wait_for 60 deployed "$S_SHA"; wait_for 30 idle
D uninstall-trigger --repo "$R" >/dev/null 2>&1
guard_sh v11; g commit -q -am v11-fix; FIXN=$(main_sha)
guard_sh v12; g commit -q -am v12-red; REDN=$(main_sha)
echo blocked > "$TIERV.$REDN"
D record --repo "$R" >/dev/null 2>&1
wait_for 60 has_verdict "$REDN" blocked; wait_for 30 idle
ck "$S_SHA" "$(cur_sha)" "[T1] the newest (red) revision is not activated, and the fix under it was never validated"
D nominate "$FIXN" --repo "$R" >"$T/t2.out" 2>&1; ck 0 "$?" "[T2] nominate exits 0"
wait_for 60 deployed "$FIXN" && ok "[T3] the nominated fix is validated and activated while main's newest is red" || bad "[T3] nominated activated" "$(tail -3 "$S/deploy.log")"
wait_for 30 idle
[ -f "$S/nominated" ] && bad "[T4] the request is consumed" || ok "[T4] the request is consumed"
D nominate "$C_SHA" --repo "$R" >"$T/t5.out" 2>&1; ck 2 "$?" "[T5] refuses a revision behind current"
LANE2=$(git -C "$T/lane" rev-parse HEAD)
D nominate "$LANE2" --repo "$R" >"$T/t6.out" 2>&1; ck 2 "$?" "[T6] refuses a revision not on main"
D install-trigger --repo "$R" >/dev/null 2>&1; rm -f "$TIERV.$REDN"

# [U] -----------------------------------------------------------------------------------------
echo "=== [U] pending clock, rollback eligibility ==="
D uninstall-trigger --repo "$R" >/dev/null 2>&1
guard_sh v13; g commit -q -am v13; D record --no-start --repo "$R" >/dev/null 2>&1
P1=$(sed -n 's/^pending_since=//p' "$S/desired")
sleep 1.2; guard_sh v14; g commit -q -am v14; D record --no-start --repo "$R" >/dev/null 2>&1
ck "$P1" "$(sed -n 's/^pending_since=//p' "$S/desired")" "[U1] a newer record keeps the oldest unactivated change's clock"
ck "$(main_sha)" "$(sed -n 's/^sha=//p' "$S/desired")" "[U2] and moves the desired revision to the newest"
D rollback "$LANE2" --repo "$R" >"$T/u3.out" 2>&1; rc=$?
[[ $rc -eq 2 ]] && grep -q 'never been live' "$T/u3.out" && ok "[U3] rollback refuses a revision that was never live" || bad "[U3] rollback refusal" "rc=$rc $(head -c 200 "$T/u3.out")"
D deploy --repo "$R" >/dev/null 2>&1; wait_for 60 deployed "$(main_sha)" && ok "[U4] deploy drains it" || bad "[U4] drained"
wait_for 30 idle
ck "" "$(sed -n 's/^pending_since=//p' "$S/desired")" "[U5] activation of the desired revision clears the clock"
D install-trigger --repo "$R" >/dev/null 2>&1


# [V] -----------------------------------------------------------------------------------------
# 2026-11-01: under systemd the worker blocked correct commits — its lock fd reached a probe's detached
# child, and its bare environment had no native node and no settings env. It now runs the tier with fds
# 8 and 9 closed, in worker-environ's environment with settings.json's env applied over it.
echo "=== [V] the worker judges in a session's environment, holding no lock fd ==="
D uninstall-trigger --repo "$R" >/dev/null 2>&1
mkdir -p "$H/.config/dhx-guards" "$T/envbin" || { echo "FAIL fixture setup: [V] dirs"; exit 1; }
printf 'PATH=%s\nDHX_PROBE_FROM_FILE=file\nDHX_PROBE_BOTH=file\nnot a pair\n9BAD=x\n' "$T/envbin:$PATH" > "$H/.config/dhx-guards/worker-environ"
printf '{"env":{"DHX_PROBE_FROM_SETTINGS":"settings","DHX_PROBE_BOTH":"settings","DHX_PROBE_NL":"a\\nb"}}\n' > "$H/.claude/settings.json"
OLD_TIER=$DHX_WORKER_TIER_CMD
export VSEEN="$T/v.seen"
export DHX_WORKER_TIER_CMD="$OLD_TIER"$'\n''{ for n in 8 9; do [ -e "/proc/$$/fd/$n" ] && echo "fd$n=open"; done
  echo "file=${DHX_PROBE_FROM_FILE:-}"; echo "settings=${DHX_PROBE_FROM_SETTINGS:-}"; echo "both=${DHX_PROBE_BOTH:-}"
  echo "nl=${DHX_PROBE_NL-unset}"; echo "bad=$(env | grep -c "^9BAD=")"; echo "path0=${PATH%%:*}"; } > "$VSEEN"'
guard_sh v15; g commit -q -am v15-env; V_SHA=$(main_sha)
D record --repo "$R" >/dev/null 2>&1
wait_for 60 deployed "$V_SHA" && ok "[V1] a green tier still activates" || bad "[V1] activated" "$(tail -3 "$S/deploy.log")"
wait_for 30 idle
seen() { sed -n "s/^$1=//p" "$VSEEN" 2>/dev/null; }
grep -q '^fd[89]=open' "$VSEEN" 2>/dev/null && bad "[V2] the tier holds neither lock fd (8, 9)" "$(grep '^fd' "$VSEEN")" \
  || { [ -s "$VSEEN" ] && ok "[V2] the tier holds neither lock fd (8, 9)" || bad "[V2] the stub tier ran" "no $VSEEN"; }
ck file "$(seen file)" "[V3] worker-environ reaches the tier"
ck settings "$(seen settings)" "[V4] settings.json's env reaches the tier"
ck settings "$(seen both)" "[V5] the settings env wins over worker-environ, as in a session"
ck unset "$(seen nl)" "[V6] a multi-line settings value is not imported"
ck 0 "$(seen bad)" "[V6b] a line whose name is not a shell identifier is not imported"
ck "$T/envbin" "$(seen path0)" "[V7] PATH comes from worker-environ"
mkdir -p "$T/sysbin" && printf '#!/usr/bin/env bash\nexit 0\n' > "$T/sysbin/systemctl" && chmod +x "$T/sysbin/systemctl"
PATH="$T/sysbin:$PATH" XDG_CONFIG_HOME="$T/xdg" D install-worker --repo "$R" >"$T/v8.out" 2>&1; rc=$?
ck 0 "$rc" "[V8] install-worker exits 0 (systemctl stubbed)"
ck "PATH=$T/sysbin:$PATH" "$(sed -n '/^PATH=/p' "$T/xdg/dhx-guards/worker-environ" 2>/dev/null)" "[V9] install-worker records the installing session's PATH in worker-environ"
export DHX_WORKER_TIER_CMD='exit 127'
guard_sh v16; g commit -q -am v16-noverdict; NV_SHA=$(main_sha)
D record --repo "$R" >/dev/null 2>&1; wait_for 60 has_verdict "$NV_SHA" blocked; wait_for 30 idle
ck "runner-error:1" "$(verdict "$NV_SHA" kinds)" "[V10] a tier that leaves no verdict blocks as one runner-error, named in kinds"
export DHX_WORKER_TIER_CMD="$OLD_TIER"; echo '{}' > "$H/.claude/settings.json"; rm -f "$H/.config/dhx-guards/worker-environ"
D install-trigger --repo "$R" >/dev/null 2>&1

# [W] -----------------------------------------------------------------------------------------
# A host that has never had a `current`: its own HOME, delivery folder, XDG config and a clean clone of
# the fixture, and a systemctl stub that keeps unit state in a file (start refuses until the unit file
# exists), so install-worker and check's unit line run for real against no real user manager.
echo "=== [W] first activation on a fresh host ==="
H2="$T/w-home" S2="$T/w-home/.local/share/dhx-guards" R2="$T/w-repo"
mkdir -p "$H2/.claude" "$T/w-bin" || { echo "FAIL fixture setup: [W] dirs"; exit 1; }
echo '{}' > "$H2/.claude/settings.json" && git clone -q "$R" "$R2" || { echo "FAIL fixture setup: [W] clone"; exit 1; }
cat > "$T/w-bin/systemctl" <<'STUB' || { echo "FAIL fixture setup: [W] systemctl stub"; exit 1; }
#!/usr/bin/env bash
d="${W_SYSTEMD:?}"; mkdir -p "$d"; echo "$*" >> "$d/calls.log"
a=("$@"); [[ "${a[0]}" == --user ]] && a=("${a[@]:1}")
u="${XDG_CONFIG_HOME:?}/systemd/user"
case "${a[0]}" in
  enable) [[ -f "$u/${a[-1]}" ]] && touch "$d/enabled.${a[-1]}" ;;
  is-enabled) [[ -f "$d/enabled.${a[-1]}" ]] ;;
  start) [[ -f "$u/${a[-1]}" ]] ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$T/w-bin/systemctl"
# The tier stub records whether current existed while it ran (criterion 3: validation before current).
W_TIER='[ -e "$DHX_GUARDS_HOME/current" ] && echo present > "$4.current" || echo absent > "$4.current"
printf "probe-fixture.sh\tpass\t0\n" > "$3/results.tsv"; echo green > "$3/verdict"'
W() { ( cd "$R2" && env -u DHX_WORKER_NO_SYSTEMD HOME="$H2" CLAUDE_CONFIG_DIR="$H2/.claude" DHX_GUARDS_HOME="$S2" \
        XDG_CONFIG_HOME="$H2/.config" DHX_WORKER_STATE="$T/w-wstate" W_SYSTEMD="$T/w-systemd" PATH="$T/w-bin:$PATH" \
        DHX_WORKER_TIER_CMD="$W_TIER" "$@" ); }
WD() { W bash "$R2/scripts/deploy-dhx-hooks.sh" "$@"; }
WF() { W bash "$R2/scripts/first-activation.sh" "$@"; }
names_fa() { [[ $1 -eq $2 ]] && grep -q 'first-activation.sh' "$3"; }
WD install-worker >"$T/w1.out" 2>&1; rc=$?
names_fa "$rc" 2 "$T/w1.out" && ok "[W1] install-worker from empty refuses, naming first-activation.sh" || bad "[W1] install-worker refusal" "rc=$rc $(head -c 300 "$T/w1.out")"
WD install-trigger >"$T/w2.out" 2>&1; rc=$?
names_fa "$rc" 2 "$T/w2.out" && ok "[W2] install-trigger from empty refuses, naming first-activation.sh" || bad "[W2] install-trigger refusal" "rc=$rc $(head -c 300 "$T/w2.out")"
WD check >"$T/w3.out" 2>&1; rc=$?
names_fa "$rc" 1 "$T/w3.out" && ok "[W3] check from empty exits 1, naming first-activation.sh" || bad "[W3] check from empty" "rc=$rc $(head -c 300 "$T/w3.out")"
WD deploy >"$T/w4.out" 2>&1; rc=$?
names_fa "$rc" 1 "$T/w4.out" && ok "[W4] deploy from empty records but says the procedure, not 'install-worker'" || bad "[W4] deploy from empty" "rc=$rc $(head -c 300 "$T/w4.out")"
rm -rf "$S2"   # back to empty: deploy above wrote desired/records
WF deliver >"$T/w5.out" 2>&1; rc=$?
[[ $rc -eq 2 ]] && grep -q 'run stage first' "$T/w5.out" && ok "[W5] deliver before stage refuses (rc 2): links not staged" || bad "[W5] deliver before stage" "rc=$rc $(head -c 300 "$T/w5.out")"
echo dirty >> "$R2/dhx/dhx-guard.sh"
WF stage >"$T/w6.out" 2>&1; rc=$?
[[ $rc -eq 2 ]] && grep -q 'uncommitted' "$T/w6.out" && [ -z "$(ls -A "$H2/.claude/hooks" 2>/dev/null)" ] \
  && ok "[W6] stage refuses a dirty checkout and links nothing" || bad "[W6] stage on a dirty checkout" "rc=$rc $(head -c 300 "$T/w6.out")"
git -C "$R2" checkout -q -- dhx/dhx-guard.sh
WF stage >"$T/w7.out" 2>&1; ck 0 "$?" "[W7] stage exits 0$( [ -s "$T/w7.out" ] && grep -q 'probe: PASS' "$T/w7.out" || printf ' (no probe PASS: %s)' "$(head -c 200 "$T/w7.out")")"
n_want=0 n_staged=0
for f in "$R2"/dhx/*.sh "$R2"/dhx/*.js "$R2"/dhx-plugin/plugins/dhx/hooks/*.sh; do
  [[ -f "$f" ]] || continue; n_want=$((n_want + 1))
  [[ "$(readlink "$H2/.claude/hooks/${f##*/}")" == "$f" ]] && n_staged=$((n_staged + 1))
done
[[ $n_want -gt 0 && $n_staged -eq $n_want ]] && ok "[W8] every hook file is linked into the checkout ($n_staged)" || bad "[W8] staged links" "$n_staged of $n_want"
ck "$R2/scripts/dhx-upstream-bypass.sh" "$(readlink -f "$H2/.claude/dhx-tools/dhx-upstream-bypass.sh" 2>/dev/null)" \
  "[W8b] stage linked ~/.claude/dhx-tools/dhx-upstream-bypass.sh to the checkout's script (install-dhx-tools.sh)"
WF deliver >"$T/w9.out" 2>&1; rc=$?
ck 0 "$rc" "[W9] deliver exits 0$( [ $rc -ne 0 ] && printf ' — %s' "$(tail -c 400 "$T/w9.out")")"
W2SHA=$(git -C "$R2" rev-parse refs/heads/main)
ck "$W2SHA" "$(readlink "$S2/current")" "[W10] current names the clone's main"
w_at=$(cat "$T"/w-wstate/attempts/*/progress.current 2>/dev/null | head -n1)
[[ "$w_at" == absent && "$(sed -n 's/^via=//p' "$S2/verdicts/$W2SHA")" == tier ]] \
  && ok "[W11] the tier ran before current existed, and its verdict set current (via=tier)" || bad "[W11] validated before current" "tier saw current: ${w_at:-<no run>}"
[[ -f "$H2/.config/systemd/user/dhx-guards-validate.service" && -f "$T/w-systemd/enabled.dhx-guards-validate.timer" ]] \
  && ok "[W12] the worker units are written and the timer enabled" || bad "[W12] units" "$(cat "$T/w-systemd/calls.log" 2>/dev/null | tr '\n' ';')"
ck "$S2/current/scripts/hooks/dhx-deploy-trigger.sh" "$(readlink "$R2/.git/hooks/reference-transaction")" "[W13] the trigger links the deployed trigger"
w_bad=0; for l in "$H2"/.claude/hooks/*; do [[ "$(readlink "$l")" == "$S2/current/"* && -e "$l" ]] || w_bad=$((w_bad + 1)); done
ck 0 "$w_bad" "[W14] every hook link resolves through current"
WD check >"$T/w15.out" 2>&1; rc=$?
[[ $rc -eq 0 ]] && grep -q 'dhx-guards-validate.timer enabled' "$T/w15.out" \
  && ok "[W15] check exits 0 with the unit enabled" || bad "[W15] check after deliver" "rc=$rc $(grep -E '^(FAULT|current|unit|links|trigger|plugin)' "$T/w15.out" | head -c 400)"
WF stage >"$T/w16.out" 2>&1; rc=$?
[[ $rc -eq 2 ]] && grep -q 'has had a first activation' "$T/w16.out" && ok "[W16] stage refuses once current exists" || bad "[W16] stage after delivery" "rc=$rc $(head -c 200 "$T/w16.out")"
echo '{"k": 2}' > "$R2/config/fixture.json"; W git commit -q -am w-after
w_recorded() { [[ "$(sed -n 's/^sha=//p' "$S2/desired" 2>/dev/null)" == "$(git -C "$R2" rev-parse refs/heads/main)" ]]; }
wait_for 20 w_recorded && ok "[W17] a commit after delivery is recorded by the installed trigger" || bad "[W17] trigger records" "desired=$(sed -n 's/^sha=//p' "$S2/desired" 2>/dev/null)"

# [X] -----------------------------------------------------------------------------------------
# scripts/install-dhx-tools.sh on its own (the link brief's bars, 2026-11-06): create when absent, leave a
# link to this checkout's script alone, refuse and leave untouched anything else, refuse a linked worktree;
# and stage refusing before it links any hook when the installer refuses.
echo "=== [X] install-dhx-tools.sh: the ~/.claude/dhx-tools links this repo owns ==="
H3="$T/x-home" XL="$T/x-home/.claude/dhx-tools/dhx-upstream-bypass.sh" XSRC="$R2/scripts/dhx-upstream-bypass.sh"
mkdir -p "$H3" || { echo "FAIL fixture setup: [X] home"; exit 1; }
XI() { ( cd "$T" && HOME="$1" bash "$R2/scripts/install-dhx-tools.sh" ); }
XI "$H3" >"$T/x1.out" 2>&1; rc=$?
[[ $rc -eq 0 && -L "$XL" && "$(readlink -f "$XL")" == "$XSRC" ]] && grep -q '0 present, 1 created' "$T/x1.out" \
  && ok "[X1] absent: the link is created and resolves to the checkout's script" || bad "[X1] create" "rc=$rc link=$(readlink "$XL" 2>&1) $(head -c 300 "$T/x1.out")"
x_before="$(stat -c '%i %Y' "$XL" 2>/dev/null) $(readlink "$XL")"
XI "$H3" >"$T/x2.out" 2>&1; rc=$?
[[ $rc -eq 0 && "$(stat -c '%i %Y' "$XL" 2>/dev/null) $(readlink "$XL")" == "$x_before" ]] && grep -q '1 present, 0 created' "$T/x2.out" \
  && ok "[X2] a rerun changes nothing (same inode, mtime and target)" || bad "[X2] idempotent" "rc=$rc $(head -c 300 "$T/x2.out")"
echo other > "$T/elsewhere/other.sh"
x_refuses() {  # <case> <what> — the installer exits 1, says REFUSED, and leaves the occupant as it was
  local want; want="$(stat -c '%i %Y' "$XL" 2>/dev/null) $(readlink "$XL" 2>/dev/null) $(cat "$XL" 2>/dev/null | head -c 40)"
  XI "$H3" >"$T/x.out" 2>&1; local rc=$?
  [[ $rc -eq 1 ]] && grep -q 'REFUSED' "$T/x.out" && grep -q "$XL" "$T/x.out" \
    && [[ "$(stat -c '%i %Y' "$XL" 2>/dev/null) $(readlink "$XL" 2>/dev/null) $(cat "$XL" 2>/dev/null | head -c 40)" == "$want" ]] \
    && ok "$1 $2: refused with the path named, left untouched" || bad "$1 $2" "rc=$rc $(head -c 300 "$T/x.out")"
}
rm -f "$XL"; ln -s "$T/elsewhere/other.sh" "$XL"; x_refuses "[X3]" "a link to another file"
rm -f "$XL"; ln -s "$T/elsewhere/gone.sh" "$XL"; x_refuses "[X4]" "a dangling link"
rm -f "$XL"; echo 'real content' > "$XL"; x_refuses "[X5]" "a real file"
git -C "$R2" worktree add -q "$T/x-lane" 2>/dev/null || { echo "FAIL fixture setup: [X6] worktree"; exit 1; }
H4="$T/x-home2"; mkdir -p "$H4"
( cd "$T" && HOME="$H4" bash "$T/x-lane/scripts/install-dhx-tools.sh" ) >"$T/x6.out" 2>&1; rc=$?
[[ $rc -eq 1 ]] && grep -q 'linked worktree' "$T/x6.out" && [[ ! -e "$H4/.claude/dhx-tools/dhx-upstream-bypass.sh" ]] \
  && ok "[X6] from a linked worktree it refuses and links nothing" || bad "[X6] worktree refusal" "rc=$rc $(head -c 300 "$T/x6.out")"
# [X7] stage on a fresh host whose dhx-tools link is foreign: refuses at step 2, before any hook link.
R3="$T/x-repo" H5="$T/x-home3"; git clone -q "$R" "$R3" && mkdir -p "$H5/.claude/dhx-tools" \
  && ln -s "$T/elsewhere/other.sh" "$H5/.claude/dhx-tools/dhx-upstream-bypass.sh" || { echo "FAIL fixture setup: [X7]"; exit 1; }
( cd "$R3" && HOME="$H5" CLAUDE_CONFIG_DIR="$H5/.claude" DHX_GUARDS_HOME="$H5/.local/share/dhx-guards" \
    bash "$R3/scripts/first-activation.sh" stage ) >"$T/x7.out" 2>&1; rc=$?
[[ $rc -eq 1 ]] && grep -q 'install-dhx-tools.sh refused' "$T/x7.out" && [ -z "$(ls -A "$H5/.claude/hooks" 2>/dev/null)" ] \
  && ok "[X7] stage stops on the installer's refusal and links no hook" || bad "[X7] stage on a foreign tools link" "rc=$rc $(tail -c 400 "$T/x7.out")"

# [Y] -----------------------------------------------------------------------------------------
# scripts/seed-shared-settings.js (operator rulings F2-F4, 2026-12-11): the real snapshot and inventory, run
# against scratch homes laid out as CCS lays them out (~/.claude/settings.json -> ~/.ccs/shared/settings.json).
echo "=== [Y] seed-shared-settings.js: the fresh-host settings seed ==="
SEED="$REAL/scripts/seed-shared-settings.js" SNAP="$REAL/config/settings.json"
y_home() {  # <dir> <initial json> — a CCS-shaped home whose shared settings hold <initial json>, mode 600
  rm -rf "$1"; mkdir -p "$1/.ccs/shared" "$1/.claude" && printf '%s\n' "$2" > "$1/.ccs/shared/settings.json" \
    && chmod 600 "$1/.ccs/shared/settings.json" && ln -s ../.ccs/shared/settings.json "$1/.claude/settings.json"
}
YS() { ( cd "$T" && env -u CLAUDE_CONFIG_DIR HOME="$1" node "$SEED" ); }
ysum() { sha256sum "$1/.ccs/shared/settings.json" 2>/dev/null | cut -c1-16; }
node "$SEED" --check >"$T/y1.out" 2>&1; ck 0 "$?" "[Y1] the inventory classifies every snapshot key, env key, marketplace and hook command; no leak"
# [Y2] the seed against the snapshot: what it must carry, what it must not, and that it changes no value it copies.
node "$SEED" --print >"$T/y.seed" 2>"$T/y2.err" || bad "[Y2] --print" "$(head -c 300 "$T/y2.err")"
node - "$SNAP" "$T/y.seed" >"$T/y2.out" 2>&1 <<'NODE'
const [snap, seed] = process.argv.slice(2).map((f) => JSON.parse(require('fs').readFileSync(f, 'utf8')));
const eq = (a, b) => JSON.stringify(a) === JSON.stringify(b), out = [];
const t = (ok, what) => out.push(`${ok ? 'ok' : 'bad'} ${what}`);
const minus = (a, b) => a.filter((x) => !b.includes(x));
const cmds = (h) => Object.values(h || {}).flat().flatMap((g) => g.hooks.map((x) => x.command));
t(eq(minus(Object.keys(snap), Object.keys(seed)), ['processWrapper']), 'top-level keys removed: processWrapper only');
t(minus(snap.permissions.deny, seed.permissions.deny).length === 2 && minus(snap.permissions.deny, seed.permissions.deny).every((r) => r.startsWith('Read(//mnt/')), 'deny rules removed: the two /mnt/ reads only');
t(eq(seed.permissions.deny, snap.permissions.deny.filter((r) => !r.startsWith('Read(//mnt/'))), 'deny list otherwise whole, in order');
t(eq(minus(snap.permissions.allow, seed.permissions.allow), ['Bash(wsl:*)']), 'allow rules removed: Bash(wsl:*) only');
t(eq(minus(Object.keys(snap.extraKnownMarketplaces), Object.keys(seed.extraKnownMarketplaces)).sort(), ['chrome-devtools-plugins', 'dhx-local']), 'marketplaces removed: chrome-devtools-plugins, dhx-local (heal-owned)');
t(eq(minus(Object.keys(snap.enabledPlugins), Object.keys(seed.enabledPlugins)), ['chrome-devtools-mcp@chrome-devtools-plugins']), 'plugins removed: the chrome-devtools fork plugin only');
t(cmds(seed.hooks).length === 2 && cmds(seed.hooks).every((c) => c.includes('dhx-guard-load-assert.sh')) && Object.keys(seed.hooks).sort().join() === 'SessionStart,UserPromptSubmit', 'hooks: the load-assert entry at SessionStart and UserPromptSubmit, nothing else');
t(minus(cmds(snap.hooks), cmds(seed.hooks)).every((c) => /gsd-|ttsfilter/.test(c)), 'hook commands removed: GSD and ttsfilter only');
t(eq(seed.env, snap.env) && eq(seed.statusLine, snap.statusLine), 'env block and statusLine copied unchanged');
const special = ['env', 'hooks', 'permissions', 'extraKnownMarketplaces', 'enabledPlugins'];
t(Object.keys(seed).filter((k) => !special.includes(k)).every((k) => eq(seed[k], snap[k])), 'every other copied key equals the snapshot value');
t(!/\/mnt\/|\.nvm\/|\bwsl\b|clodex-bridge|ttsfilter|chrome-devtools-mcp-fork/i.test(JSON.stringify(seed)), 'no /mnt, .nvm, wsl, clodex-bridge, ttsfilter or devtools-fork string survives');
console.log(out.join('\n'));
NODE
y2bad=$(grep -c '^bad' "$T/y2.out"); y2ok=$(grep -c '^ok' "$T/y2.out")
[[ $y2bad -eq 0 && $y2ok -eq 11 ]] && ok "[Y2] the seed carries deny, statusLine, load-assert and env; removes only the named entries; copies values unchanged (11 checks)" \
  || bad "[Y2] seed content" "$(grep -v '^ok' "$T/y2.out" | head -c 600)"
# [Y3] an unclassified snapshot entry, at each level the inventory covers, refuses (no silent copy).
y3=0
for plant in '.newKey = 1' '.env.NEW_VAR = "1"' '.extraKnownMarketplaces.newmkt = {"source":{"source":"github","repo":"a/b"}}' \
             '.hooks.Stop += [{"hooks":[{"type":"command","command":"bash new-hook.sh"}]}]'; do
  jq "$plant" "$SNAP" > "$T/y3.snap" && DHX_SEED_SNAPSHOT="$T/y3.snap" node "$SEED" --check >"$T/y3.out" 2>&1
  [[ $? -eq 1 ]] && grep -q 'unclassified' "$T/y3.out" || { y3=$((y3 + 1)); echo "      [Y3] not refused: $plant"; }
done
ck 0 "$y3" "[Y3] an unclassified top-level key, env key, marketplace or hook command refuses"
# [Y4] a machine-bound path the drop rules do not catch is refused by the leak scan (another user's home,
# a /mnt drive, a pinned nvm node, a Windows path), before anything is written.
y4=0
for v in '/home/someoneelse/bin/x' '/mnt/d/tools' '/opt/x/.nvm/versions/node/v1/bin/node' 'C:\Tools\x'; do
  jq --arg v "$v" '.env.DEBUG_SDK = $v' "$SNAP" > "$T/y4.snap" && y_home "$T/y4-home" '{}'
  ( cd "$T" && env -u CLAUDE_CONFIG_DIR HOME="$T/y4-home" DHX_SEED_SNAPSHOT="$T/y4.snap" node "$SEED" ) >"$T/y4.out" 2>&1
  [[ $? -eq 1 ]] && grep -q 'leak' "$T/y4.out" && [[ "$(cat "$T/y4-home/.ccs/shared/settings.json")" == '{}' ]] || { y4=$((y4 + 1)); echo "      [Y4] not refused: $v"; }
done
ck 0 "$y4" "[Y4] a planted foreign path (another home, /mnt, .nvm, a Windows drive) refuses and writes nothing"
# [Y5]-[Y6] a fresh CCS file ({}): seeded, mode kept; a rerun changes nothing.
y_home "$T/y5" '{}'
YS "$T/y5" >"$T/y5.out" 2>&1; rc=$?
[[ $rc -eq 0 && "$(jq -S -c . "$T/y5/.ccs/shared/settings.json")" == "$(jq -S -c . "$T/y.seed")" ]] \
  && [[ "$(stat -c %a "$T/y5/.ccs/shared/settings.json")" == 600 && -L "$T/y5/.claude/settings.json" ]] \
  && ok "[Y5] an empty CCS file is seeded to exactly the seed, mode 600 kept, the profile link intact" || bad "[Y5] seed {}" "rc=$rc $(head -c 300 "$T/y5.out")"
y_before="$(stat -c '%i %Y' "$T/y5/.ccs/shared/settings.json") $(ysum "$T/y5")"
YS "$T/y5" >"$T/y6.out" 2>&1; rc=$?
[[ $rc -eq 0 && "$(stat -c '%i %Y' "$T/y5/.ccs/shared/settings.json") $(ysum "$T/y5")" == "$y_before" ]] && grep -q unchanged "$T/y6.out" \
  && ok "[Y6] a rerun writes nothing (same inode, mtime, content)" || bad "[Y6] idempotent" "rc=$rc $(head -c 300 "$T/y6.out")"
# [Y7] deny lists that differ as a set refuse and leave the file untouched; [Y8] a reordered equal one keeps its order.
DENY=$(jq -c '.permissions.deny' "$T/y.seed")
y7=0
for d in "$(jq -c '.[1:]' <<<"$DENY")" "$(jq -c '. + ["Bash(extra *)"]' <<<"$DENY")" '[]'; do
  y_home "$T/y7" "{\"permissions\":{\"deny\":$d}}"; b=$(ysum "$T/y7")
  YS "$T/y7" >"$T/y7.out" 2>&1
  [[ $? -eq 1 ]] && grep -q 'permissions.deny differs' "$T/y7.out" && [[ "$(ysum "$T/y7")" == "$b" ]] || { y7=$((y7 + 1)); echo "      [Y7] not refused: deny of $(jq length <<<"$d")"; }
done
ck 0 "$y7" "[Y7] a subset, a superset and an empty deny list each refuse, file untouched"
REV=$(jq -c 'reverse' <<<"$DENY"); y_home "$T/y8" "{\"permissions\":{\"deny\":$REV}}"
YS "$T/y8" >"$T/y8.out" 2>&1; rc=$?
[[ $rc -eq 0 && "$(jq -c '.permissions.deny' "$T/y8/.ccs/shared/settings.json")" == "$REV" ]] \
  && ok "[Y8] a reordered equal deny list passes and keeps its own order" || bad "[Y8] reordered deny" "rc=$rc $(head -c 300 "$T/y8.out")"
# [Y9] a conflicting required value (statusLine, an env value) refuses, file untouched.
y9=0
for init in '{"statusLine":{"type":"command","command":"other"}}' '{"env":{"DISABLE_AUTOUPDATER":"0"}}'; do
  y_home "$T/y9" "$init"; b=$(ysum "$T/y9")
  YS "$T/y9" >"$T/y9.out" 2>&1
  [[ $? -eq 1 ]] && grep -q REFUSED "$T/y9.out" && [[ "$(ysum "$T/y9")" == "$b" ]] || { y9=$((y9 + 1)); echo "      [Y9] not refused: $init"; }
done
ck 0 "$y9" "[Y9] a conflicting statusLine or env value refuses, file untouched"
# [Y10] unrelated target keys, a differing non-required value, other env vars and existing hooks stay; the
# load-assert entry is not duplicated where it already runs.
LA='{"type":"command","command":"bash \"$HOME/.claude/hooks/dhx-guard-load-assert.sh\""}'
y_home "$T/y10" "{\"theme\":\"light\",\"ccsOwn\":{\"a\":1},\"env\":{\"MINE\":\"x\"},\"hooks\":{\"UserPromptSubmit\":[{\"matcher\":\"*\",\"hooks\":[$LA]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"gsd-x\"}]}]}}"
YS "$T/y10" >"$T/y10.out" 2>&1; rc=$?
Y10F="$T/y10/.ccs/shared/settings.json"
[[ $rc -eq 0 && "$(jq -r .theme "$Y10F")" == light && "$(jq -c .ccsOwn "$Y10F")" == '{"a":1}' && "$(jq -r .env.MINE "$Y10F")" == x \
   && "$(jq '.hooks.UserPromptSubmit|length' "$Y10F")" == 1 && "$(jq -r '.hooks.Stop[0].hooks[0].command' "$Y10F")" == gsd-x \
   && "$(jq '.hooks.SessionStart|length' "$Y10F")" == 1 ]] && grep -q "kept the target's value for 1: theme" "$T/y10.out" \
  && ok "[Y10] target keys and hooks are kept (theme reported), load-assert added once per event" || bad "[Y10] merge keeps" "rc=$rc $(head -c 400 "$T/y10.out")"
# [Y11] the active profile's settings must resolve to the shared file; [Y12] a malformed target refuses.
y_home "$T/y11" '{}'; rm "$T/y11/.claude/settings.json"; echo '{}' > "$T/y11/.claude/settings.json"
YS "$T/y11" >"$T/y11.out" 2>&1; rc=$?
[[ $rc -eq 1 ]] && grep -q 'resolve to' "$T/y11.out" && [[ "$(cat "$T/y11/.ccs/shared/settings.json")" == '{}' ]] \
  && ok "[Y11] a profile whose settings are not the shared file refuses" || bad "[Y11] profile link" "rc=$rc $(head -c 300 "$T/y11.out")"
y12=0
for init in '[]' '{"permissions":[]}' '{"permissions":{"deny":"x"}}' '{"hooks":{"Stop":{}}}' 'not json'; do
  y_home "$T/y12" "$init"; b=$(ysum "$T/y12")
  YS "$T/y12" >"$T/y12.out" 2>&1
  [[ $? -eq 1 ]] && grep -q REFUSED "$T/y12.out" && [[ "$(ysum "$T/y12")" == "$b" ]] || { y12=$((y12 + 1)); echo "      [Y12] not refused: $init"; }
done
ck 0 "$y12" "[Y12] a target that is not a JSON object of the expected shape refuses, file untouched"
# [Y13] no shared file yet (CCS not run): refuses, creates nothing.
rm -rf "$T/y13"; mkdir -p "$T/y13/.claude"
YS "$T/y13" >"$T/y13.out" 2>&1; rc=$?
[[ $rc -eq 1 ]] && grep -q 'ccs auth add' "$T/y13.out" && [[ ! -e "$T/y13/.ccs/shared/settings.json" ]] \
  && ok "[Y13] no shared settings file: refuses, naming ccs auth add, creates nothing" || bad "[Y13] no shared file" "rc=$rc $(head -c 300 "$T/y13.out")"

finish
