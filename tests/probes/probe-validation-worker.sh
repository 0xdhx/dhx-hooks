#!/usr/bin/env bash
# probe-validation-worker.sh — the validation worker's real attempt path and tier-run.sh's verdicts.
#
# SAFE_FOR_LIVE: yes  (a fixture repo, HOME, DHX_GUARDS_HOME and DHX_WORKER_STATE under one mktemp root,
#                      removed on exit; every GIT_* variable unset first; the sealed runner mounts the
#                      fixture over the FIXTURE's own path; never touches the live repo, ~/.claude or
#                      ~/.local/share/dhx-guards)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (~10 sealed attempts over a 3-probe fixture, ~70 s idle)
# SUITE_TIMEOUT: 240
# CC-STDERR-EXEMPT: spawns no Claude Code child.
#
# INVARIANT (validated activation, 2026-10-31; operator rulings F1-F7 in
# reports/2026-10-31-validated-activation/README.md):
#   [A] scripts/tier-run.sh gives every failure ONE kind from run-probes.sh's own lines — timeout
#       ([TIMED OUT]), outside-kill (a [HOST-MEMORY] "earlyoom SIGTERMed N of its processes" line only;
#       "overlapped"/"inconclusive" do not count), oom (OOM-killed / no memory report), runner-error (no
#       Probes: summary, or rc other than 0/1), assertion (anything else); a filter miss is skip. Verdict:
#       green (none) · env (all timeout/outside-kill) · blocked (anything else); exit 0 / 3 / 1.
#   [B] the worker's REAL attempt (no stub): scripts/sealed-run.sh mounts exactly the recorded commit,
#       tier-run.sh fans out, a red probe makes the verdict blocked and names it, nothing activates;
#   [C] the VALIDATED runner judges, not the candidate's: a commit that rewrites its own run-probes.sh to
#       report a pass is still blocked by its red probe (ruling F1's base-snapshot rule, for the worker);
#   [D] a green commit validates and activates through the smoke probe; the attempt dir keeps results.tsv,
#       verdict and summary; worker.state ends idle with the candidate named.
#   [E] the load brief's AC-4 cell (2), the 2026-10-09 reproducer: a red probe landed ONLY through a
#       private index (commit-tree + `update-ref HEAD NEW OLD`) while the worktree holds the green
#       version is still judged red — the worker reads the commit, never the worktree;
#   [F] AC-4 cell (1): a peer's red probe edit left UNCOMMITTED on disk does not touch an unrelated
#       correct commit — it validates green and goes live.
#   [G]-[M] the carry (2026-11-08; reports/2026-11-08-validation-carry-for-jail-absent-commits/): a commit
#       changing only folders sealed-run.sh's JAIL_ABSENT leaves out of the jail carries the verdict of its
#       nearest TIER-green first-parent ancestor (via=carried base=) with no tier run and activates through the
#       smoke probe [G]; a carried verdict is never a base [H]; plain docs/ runs the tier [I]; an operator
#       retry always runs the tier [K]; a changed environment fingerprint refuses the carry [J]; an
#       unparseable JAIL_ABSENT line disables it [M]. [G0] pins the parsed list to the folders
#       probe-sealed-run.sh (f) proves absent, so widening it is a deliberate two-file edit.
#
# Run: bash tests/probes/probe-validation-worker.sh
set -uo pipefail
for v in $(compgen -e); do case "$v" in GIT_*) unset "$v" ;; esac; done

REAL="$(cd "$(dirname "$0")/../.." && pwd -P)"
PASS=0 FAIL=0
ok()  { echo "OK   $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL $1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; FAIL=$((FAIL + 1)); }
ck()  { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3" "expected [$1] got [$2]"; fi; }
finish() { echo; echo "$PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit $?; }

T=$(mktemp -d "${TMPDIR:-/tmp}/probe-validation-worker.XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
for tool in bwrap jq node flock setsid; do
  command -v "$tool" >/dev/null 2>&1 || { bad "capability: $tool on PATH" "the worker cannot run without it"; finish; }
done

# ----- [A] tier-run.sh classification, against a fake runner -------------------------------------
echo "=== [A] tier-run.sh kinds and verdicts ==="
FR="$T/fake"; mkdir -p "$FR/tests/probes"
for n in p-pass p-skip p-assert p-timeout p-oom p-kill p-overlap p-rerr; do : > "$FR/tests/probes/probe-$n.sh"; done
cat > "$T/fake-runner.sh" <<'EOF'
#!/usr/bin/env bash
# Prints what run-probes.sh prints for one probe, by the probe's name.
n=""; while [ $# -gt 0 ]; do [ "$1" = --only ] && n="$2"; shift; done
case "$n" in
  probe-p-pass.sh)    echo "Probes: 1 passed, 0 failed (incl. 0 timed out, 0 skipped)"; exit 0 ;;
  probe-p-skip.sh)    echo "[SKIP] $n — LIVE_RUNTIME filter (looking for no)"; echo "Probes: 0 passed, 0 failed (incl. 0 timed out, 1 skipped)"; exit 0 ;;
  probe-p-assert.sh)  echo "[FAIL] $n — exited 1 (Convention B: exit 0 means pass)"; echo "Probes: 0 passed, 1 failed"; echo "  red: $n"; exit 1 ;;
  probe-p-timeout.sh) echo "[TIMED OUT] $n — exceeded 30s"; echo "Probes: 0 passed, 1 failed (incl. 1 timed out)"; exit 1 ;;
  probe-p-oom.sh)     echo "[FAIL] $n — OOM-killed under its 4G memory cap (oom_kill=1)"; echo "Probes: 0 passed, 1 failed"; exit 1 ;;
  probe-p-kill.sh)    echo "[FAIL] $n — exited 143"; echo "[HOST-MEMORY] $n — earlyoom SIGTERMed 2 of its processes (pid 1 2) while host memory was low; its verdict above is unchanged"; echo "Probes: 0 passed, 1 failed"; exit 1 ;;
  probe-p-overlap.sh) echo "[FAIL] $n — exited 143"; echo "[HOST-MEMORY] $n — earlyoom sent 1 SIGTERM(s) during its run to pid(s) not recorded in its scope (9): inconclusive"; echo "Probes: 0 passed, 1 failed"; exit 1 ;;
  probe-p-rerr.sh)    echo "run-probes: something broke" >&2; exit 2 ;;
esac
EOF
bash "$REAL/scripts/tier-run.sh" --repo "$FR" --runner "$T/fake-runner.sh" --out "$T/a" --jobs 4 >/dev/null 2>&1; rc=$?
kind() { awk -F'\t' -v n="probe-$1.sh" '$1 == n { print $2 }' "$T/a/results.tsv"; }
ck pass "$(kind p-pass)" "[A1] a pass is pass"
ck skip "$(kind p-skip)" "[A2] a filter miss is skip"
ck assertion "$(kind p-assert)" "[A3] a counted failure is assertion"
ck timeout "$(kind p-timeout)" "[A4] [TIMED OUT] is timeout"
ck oom "$(kind p-oom)" "[A5] an in-cap OOM kill is oom (blocking)"
ck outside-kill "$(kind p-kill)" "[A6] an earlyoom kill recorded in the probe's own scope is outside-kill"
ck assertion "$(kind p-overlap)" "[A7] an 'overlapped' earlyoom line does NOT excuse the failure"
ck runner-error "$(kind p-rerr)" "[A8] no Probes: summary / rc 2 is runner-error"
ck "blocked 1" "$(cat "$T/a/verdict") $rc" "[A9] any blocking kind → verdict blocked, exit 1"
rm -f "$FR"/tests/probes/probe-p-{assert,oom,overlap,rerr}.sh
bash "$REAL/scripts/tier-run.sh" --repo "$FR" --runner "$T/fake-runner.sh" --out "$T/a2" --jobs 4 >/dev/null 2>&1; rc=$?
ck "env 3" "$(cat "$T/a2/verdict") $rc" "[A10] only timeouts and outside kills → verdict env, exit 3"
rm -f "$FR"/tests/probes/probe-p-{timeout,kill}.sh
bash "$REAL/scripts/tier-run.sh" --repo "$FR" --runner "$T/fake-runner.sh" --out "$T/a3" --jobs 4 --progress "$T/a3.prog" >/dev/null 2>&1; rc=$?
ck "green 0" "$(cat "$T/a3/verdict") $rc" "[A11] no failure → verdict green, exit 0"
ck 2 "$(wc -l < "$T/a3.prog")" "[A12] one progress line per finished probe"

# ----- the fixture repo for the worker ------------------------------------------------------------
R="$T/repo" S="$T/state" H="$T/home"
mkdir -p "$R/dhx" "$R/scripts/lib" "$R/scripts/hooks" "$R/config" "$R/tests/probes" \
         "$R/dhx-plugin/plugins/dhx/hooks" "$H/.claude/hooks" || { echo "FAIL fixture setup: mkdir"; exit 1; }
echo '{}' > "$H/.claude/settings.json"
export HOME="$H" CLAUDE_CONFIG_DIR="$H/.claude" DHX_GUARDS_HOME="$S" DHX_WORKER_STATE="$T/wstate"
export DHX_WORKER_NO_SYSTEMD=1 DHX_WORKER_JOBS=3 DHX_DEPLOY_PROBE_JOBS=3
export GIT_AUTHOR_NAME=p GIT_AUTHOR_EMAIL=p@invalid GIT_COMMITTER_NAME=p GIT_COMMITTER_EMAIL=p@invalid
for f in scripts/deploy-dhx-hooks.sh scripts/lib/dhx-delivery.sh scripts/run-probes.sh scripts/tier-run.sh \
         scripts/sealed-run.sh scripts/hooks/dhx-deploy-trigger.sh dhx/dhx-cgroup-cap.sh scripts/verify-hooks.sh; do
  cp -p "$REAL/$f" "$R/$f" || { echo "FAIL fixture setup: copy $f"; exit 1; }
done
printf '#!/usr/bin/env bash\ncat >/dev/null 2>&1\necho ok\n' > "$R/dhx/dhx-x.sh"; chmod +x "$R/dhx/dhx-x.sh"
cat > "$R/dhx-plugin/plugins/dhx/hooks/hooks.json" <<'EOF'
{"hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "bash \"$HOME/.claude/hooks/dhx-x.sh\"", "timeout": 5}]}]}}
EOF
echo '{}' > "$R/config/c.json"
probe() {  # probe <name> <rc>
  printf '#!/bin/bash\n# SAFE_FOR_LIVE: yes\n# LIVE_RUNTIME: no\n# HERMETIC_TIER: yes\nexit %s\n' "$2" > "$R/tests/probes/$1"
  chmod +x "$R/tests/probes/$1"
}
probe probe-one.sh 0; probe probe-two.sh 0
g() { git -C "$R" "$@"; }
g init -q -b main && g config core.hooksPath "$R/.git/hooks" && g add -A && g commit -q -m base \
  || { echo "FAIL fixture setup: git"; exit 1; }
D() { bash "$R/scripts/deploy-dhx-hooks.sh" "$@"; }
verdict() { sed -n "s/^$2=//p" "$S/verdicts/$1" 2>/dev/null; }
# Bootstrap: the base is live already (a pre-existing validated copy), as on the real host.
mkdir -p "$S/verdicts"; printf 'status=green\n' > "$S/verdicts/$(g rev-parse HEAD)"
D deploy >/dev/null 2>&1 || { echo "FAIL fixture setup: bootstrap deploy: $(D deploy 2>&1 | tail -2)"; exit 1; }
BASE=$(g rev-parse HEAD)
[[ "$(readlink "$S/current")" == "$BASE" ]] || { echo "FAIL fixture setup: base not live"; exit 1; }

# ----- [B] a red probe blocks, through the real sealed attempt -------------------------------------
echo "=== [B] real attempt: a red probe blocks ==="
probe probe-two.sh 1; g commit -q -am red-two; B_SHA=$(g rev-parse HEAD)
D record --no-start >/dev/null 2>&1; D worker >"$T/b.out" 2>&1
ck blocked "$(verdict "$B_SHA" status)" "[B1] the verdict is blocked"
ck probe-two.sh "$(verdict "$B_SHA" reds)" "[B2] it names exactly the red probe"
ck "assertion:1" "$(verdict "$B_SHA" kinds)" "[B3] and its kind"
ck "$BASE" "$(readlink "$S/current")" "[B4] nothing activated"
B_DIR="$T/wstate/attempts/$(verdict "$B_SHA" last_attempt)"
grep -q 'probe-one.sh	pass' "$B_DIR/results.tsv" 2>/dev/null && ok "[B5] the attempt ran the whole roster (the green probe too)" || bad "[B5] roster" "$(cat "$B_DIR/results.tsv" 2>/dev/null; tail -5 "$B_DIR/run.log" 2>/dev/null)"

# ----- [C] the validated runner judges ---------------------------------------------------------
echo "=== [C] a candidate cannot validate itself by breaking its own runner ==="
printf '#!/usr/bin/env bash\necho "Probes: 1 passed, 0 failed (incl. 0 timed out, 0 skipped)"\nexit 0\n' > "$R/scripts/run-probes.sh"
g commit -q -am sabotage-runner; C_SHA=$(g rev-parse HEAD)
g checkout -q "$BASE" -- scripts/run-probes.sh   # the VALIDATED copy (SELF_ROOT) keeps the real runner
D record --no-start >/dev/null 2>&1; D worker >"$T/c.out" 2>&1
ck blocked "$(verdict "$C_SHA" status)" "[C1] still blocked: the candidate's always-pass runner never judged it"
ck probe-two.sh "$(verdict "$C_SHA" reds)" "[C2] the red probe is still named"
ck "$BASE" "$(readlink "$S/current")" "[C3] nothing activated"

# ----- [D] green validates and activates ---------------------------------------------------------
echo "=== [D] green activates ==="
probe probe-two.sh 0
cp -p "$R/dhx/dhx-x.sh" "$R/dhx/dhx-y.sh"   # a hook this revision adds: the post-swap report's PEND
g add -A; g commit -q -m fixed; D_SHA=$(g rev-parse HEAD)
D record --no-start >/dev/null 2>&1; D worker >"$T/d.out" 2>&1
ck green "$(verdict "$D_SHA" status)" "[D1] the verdict is green"
ck "$D_SHA" "$(readlink "$S/current")" "[D2] and that exact commit is live"
D_DIR="$T/wstate/attempts/$(verdict "$D_SHA" last_attempt)"
[[ -s "$D_DIR/results.tsv" && "$(cat "$D_DIR/verdict" 2>/dev/null)" == green && -s "$D_DIR/summary.txt" ]] \
  && ok "[D3] the attempt dir keeps results.tsv, verdict and summary" || bad "[D3] attempt dir" "$(ls "$D_DIR" 2>&1)"
ck "idle $D_SHA" "$(sed -n 's/^phase=//p' "$S/worker.state") $(sed -n 's/^candidate=//p' "$S/worker.state")" "[D4] worker.state ends idle, naming the candidate"
grep -q "activated sha=$D_SHA" "$S/deploy.log" && ok "[D5] deploy.log records the activation" || bad "[D5] activation logged"
# [D6]-[D8] the post-swap report (2026-12-11): it judges the swapped copy, which has no .git, against
# the revision the swap replaced. dhx-y.sh is new in D_SHA → PEND; dhx-x.sh was in BASE and has no
# link in this HOME → MISS, rc 1. Before the fix every source read PEND and the report exited 0.
ck "$BASE" "$(sed -n 's/^base=//p' "$S/post-swap" 2>/dev/null)" "[D6] the post-swap report names the replaced revision as its base"
ck "1 1 1" "$(sed -n 's/^rc=//p' "$S/post-swap" 2>/dev/null) $(grep -c '^|   PEND  dhx-y\.sh (added since' "$S/post-swap" 2>/dev/null) $(grep -c '^|   MISS  dhx-x\.sh' "$S/post-swap" 2>/dev/null)" \
  "[D7] rc 1: the added hook reads PEND, the base's unlinked hook MISS"
# Two MISS: dhx-x.sh and dhx/dhx-cgroup-cap.sh (copied into the base above), neither linked here.
D8_OUT=$(D check 2>/dev/null)   # captured: grep -q's early exit would SIGPIPE check under pipefail
grep -q '^install   verify-hooks rc 1 .*: 2 missing, 0 orphan' <<<"$D8_OUT" \
  && ok "[D8] check counts the report's MISS lines (2: dhx-x, dhx-cgroup-cap)" || bad "[D8] check install line" "$(grep '^install' <<<"$D8_OUT")"

# ----- [E] a red that exists only in a private index (AC-4 cell 2) ------------------------------
echo "=== [E] private-index landing of a red probe, worktree green ==="
OLD=$(g rev-parse HEAD); PRIV="$T/priv.index"
printf '#!/bin/bash\n# SAFE_FOR_LIVE: yes\n# LIVE_RUNTIME: no\n# HERMETIC_TIER: yes\nexit 1\n' > "$T/red-one.sh"
BLOB=$(g hash-object -w "$T/red-one.sh")
GIT_INDEX_FILE="$PRIV" g read-tree "$OLD" \
  && GIT_INDEX_FILE="$PRIV" g update-index --cacheinfo "100755,$BLOB,tests/probes/probe-one.sh" \
  && E_TREE=$(GIT_INDEX_FILE="$PRIV" g write-tree) && E_SHA=$(g commit-tree "$E_TREE" -p "$OLD" -m priv-red) \
  && g update-ref HEAD "$E_SHA" "$OLD" || bad "[E0] private-index landing"
g read-tree HEAD >/dev/null 2>&1; g checkout -q "$OLD" -- tests/probes/probe-one.sh   # the worktree keeps the GREEN copy
[[ "$(tail -c 2 "$R/tests/probes/probe-one.sh" | head -c 1)" == 0 ]] && ok "[E1] the worktree's probe-one.sh is the green version" || bad "[E1] worktree green"
D record --no-start >/dev/null 2>&1; D worker >"$T/e.out" 2>&1
ck blocked "$(verdict "$E_SHA" status)" "[E2] the landed commit is judged red (the worker read the commit, not the worktree)"
ck probe-one.sh "$(verdict "$E_SHA" reds)" "[E3] and names the red that exists only in the commit"
ck "$D_SHA" "$(readlink "$S/current")" "[E4] nothing activated"

# ----- [F] a peer's uncommitted red does not touch a correct commit (AC-4 cell 1) -----------------
echo "=== [F] a peer's red left on disk, an unrelated correct commit ==="
printf '#!/bin/bash\n# SAFE_FOR_LIVE: yes\n# LIVE_RUNTIME: no\n# HERMETIC_TIER: yes\nexit 0\n' > "$R/tests/probes/probe-one.sh"
g add tests/probes/probe-one.sh && g commit -q -m fix-one
printf '#!/bin/bash\n# SAFE_FOR_LIVE: yes\n# LIVE_RUNTIME: no\n# HERMETIC_TIER: yes\nexit 1\n' > "$R/tests/probes/probe-two.sh"  # the peer's unsaved red
echo '{"k": 2}' > "$R/config/c.json"; g add config/c.json; g commit -q -m unrelated-correct; F_SHA=$(g rev-parse HEAD)
[[ -n "$(g status --porcelain tests/probes/probe-two.sh)" ]] && ok "[F1] the peer's red edit is uncommitted on disk" || bad "[F1] dirty peer edit"
D record --no-start >/dev/null 2>&1; D worker >"$T/f.out" 2>&1
ck green "$(verdict "$F_SHA" status)" "[F2] the correct commit validates green despite the red on disk"
ck "$F_SHA" "$(readlink "$S/current")" "[F3] and goes live"

# ----- [G]-[M] carry: a commit the jail cannot see carries its tier-green base (2026-11-08) ---------
echo "=== [G] a commit changing only jail-absent folders carries, no tier run ==="
ck ".planning reports docs/prompts docs/research" \
  "$(sed -n 's/^JAIL_ABSENT=(\(.*\))$/\1/p' "$REAL/scripts/sealed-run.sh")" \
  "[G0] sealed-run.sh's JAIL_ABSENT line parses to the four folders probe-sealed-run.sh (f) proves absent"
ck "tier" "$(verdict "$F_SHA" via)" "[G1] a tier run records via=tier"
[[ -n "$(verdict "$F_SHA" env)" ]] && ok "[G2] and its environment fingerprint" || bad "[G2] env= recorded"
mkdir -p "$R/reports" "$R/.planning" "$R/docs"
echo r1 > "$R/reports/r.md"; echo p1 > "$R/.planning/p.md"
g add reports/r.md .planning/p.md && g commit -q -m jail-absent-1; G_SHA=$(g rev-parse HEAD)
n0=$(ls "$T/wstate/attempts" | wc -l)
D record --no-start >/dev/null 2>&1; D worker >"$T/g.out" 2>&1
ck "green carried $F_SHA" "$(verdict "$G_SHA" status) $(verdict "$G_SHA" via) $(verdict "$G_SHA" base)" "[G3] green, carried from the tier-green base"
ck "$n0" "$(ls "$T/wstate/attempts" | wc -l)" "[G4] no tier attempt ran"
ck "$G_SHA" "$(readlink "$S/current")" "[G5] and it activated (through the smoke probe)"
grep -q "carry sha=$G_SHA base=$F_SHA paths=2" "$S/deploy.log" && ok "[G6] deploy.log records the carry and its path count" || bad "[G6] carry logged" "$(tail -3 "$S/deploy.log")"
grep -q "^carried-.*	$G_SHA	green	" "$T/wstate/history.tsv" && ok "[G7] history.tsv names it carried" || bad "[G7] history line"

echo "=== [H] a carried verdict is never a base ==="
echo r2 > "$R/reports/r.md"; g add reports/r.md && g commit -q -m jail-absent-2; H_SHA=$(g rev-parse HEAD)
D record --no-start >/dev/null 2>&1; D worker >"$T/h.out" 2>&1
ck "carried $F_SHA" "$(verdict "$H_SHA" via) $(verdict "$H_SHA" base)" "[H1] it carries from the TIER run ($F_SHA), not from the carried $G_SHA"

echo "=== [I] plain docs/ is read by probes: a full run ==="
echo d1 > "$R/docs/d.md"; g add docs/d.md && g commit -q -m plain-docs; I_SHA=$(g rev-parse HEAD)
D record --no-start >/dev/null 2>&1; D worker >"$T/i.out" 2>&1
ck "green tier" "$(verdict "$I_SHA" status) $(verdict "$I_SHA" via)" "[I1] a docs/ change outside the jail-absent folders runs the tier"
ck "$I_SHA" "$(readlink "$S/current")" "[I2] and activates on its own green"

echo "=== [K] an operator retry always runs the tier ==="
echo r3 > "$R/reports/r.md"; g add reports/r.md && g commit -q -m jail-absent-3; K_SHA=$(g rev-parse HEAD)
D record --no-start >/dev/null 2>&1; D worker >"$T/k1.out" 2>&1
ck "carried $I_SHA" "$(verdict "$K_SHA" via) $(verdict "$K_SHA" base)" "[K1] carried first"
D retry --no-start "$K_SHA" >/dev/null 2>&1; D worker >"$T/k2.out" 2>&1
ck "green tier" "$(verdict "$K_SHA" status) $(verdict "$K_SHA" via)" "[K2] after retry it is judged by a tier run"

echo "=== [J] a changed environment refuses the carry ==="
echo r4 > "$R/reports/r.md"; g add reports/r.md && g commit -q -m jail-absent-4; J_SHA=$(g rev-parse HEAD)
D record --no-start >/dev/null 2>&1; DHX_WORKER_ENV_FP=another-cc D worker >"$T/j.out" 2>&1
ck "green tier another-cc" "$(verdict "$J_SHA" status) $(verdict "$J_SHA" via) $(verdict "$J_SHA" env)" "[J1] a new Claude Code / node fingerprint forces a tier run"
grep -q "carry refused sha=$J_SHA base=$K_SHA: environment changed" "$S/deploy.log" && ok "[J2] the refusal is logged with its reason" || bad "[J2] refusal logged" "$(tail -3 "$S/deploy.log")"

echo "=== [M] an unparseable JAIL_ABSENT line disables the carry ==="
cp -p "$R/scripts/sealed-run.sh" "$T/sealed-run.keep"
sed -i 's/^JAIL_ABSENT=(\(.*\))$/JAIL_ABSENT=(\1)  # unparseable on purpose/' "$R/scripts/sealed-run.sh"
echo r5 > "$R/reports/r.md"; g add reports/r.md && g commit -q -m jail-absent-5; M_SHA=$(g rev-parse HEAD)
D record --no-start >/dev/null 2>&1; DHX_WORKER_ENV_FP=another-cc D worker >"$T/m.out" 2>&1
ck "green tier" "$(verdict "$M_SHA" status) $(verdict "$M_SHA" via)" "[M1] no parsed list → a tier run (fail-safe)"
cp -p "$T/sealed-run.keep" "$R/scripts/sealed-run.sh"

finish
