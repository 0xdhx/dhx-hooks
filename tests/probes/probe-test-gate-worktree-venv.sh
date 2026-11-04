#!/usr/bin/env bash
# probe-test-gate-worktree-venv.sh
#
# Regression probe for dhx/dhx-test-gate.sh interpreter resolution in git linked
# worktrees. Backs the docs/decisions.md 2026-09-29 row and
# .planning/backlog/shipped/2026-09-29-test-gate-worktree-falls-back-to-system-python.md.
#
# INVARIANT: the gate runs a worktree's tests under the interpreter that can
# import the WORKTREE's code, chosen for the folder the tests run from. Tiers, first executable wins:
#   own .venv/Scripts/python.exe → own .venv/bin/python
#   → primary checkout's .venv/Scripts/python.exe → its .venv/bin/python
#   → bare `python`.
# The primary is `<git-common-dir>/..`, accepted only when the common dir is
# named `.git` — a bare repo or a --separate-git-dir gitdir has no checkout
# above it, and its parent directory's .venv belongs to something else.
# The session's offset inside its worktree carries over (subproject sessions).
# On the primary tier, the venv's editable roots inside the primary are remapped
# to the worktree and prepended to PYTHONPATH: an editable install points at the
# PRIMARY's source, so without it a src-layout worktree would test the primary's
# code and report green.
#
# Covers:
#   [1] worktree without .venv, primary has bin/python → primary bin
#   [2] worktree with its own bin/python → own (primary ignored)
#   [3] neither → bare python (PATH stub)
#   [4] primary has Scripts/python.exe AND bin/python → primary Scripts (twin order)
#   [5] own bin + primary Scripts → own bin (own tier beats primary tier)
#   [6] own Scripts + own bin → own Scripts (pre-existing order, regression)
#   [7] bare repo + worktree, a .venv beside bare.git → bare python (guard)
#   [8] project dir outside any git repo, no .venv → bare python (git fails open)
#   [9] editable-root remap: on the primary tier, a real venv's .pth root and
#       setuptools finder MAPPING root inside the primary are remapped to the
#       worktree and prepended ahead of an inherited PYTHONPATH; a root with no
#       worktree counterpart and the venv itself are dropped; the own tier and a
#       primary tier with nothing to remap leave PYTHONPATH untouched
#   [10] the log names the tier that resolved
#   [11] a subproject session (<wt>/svc) takes <primary>/svc/.venv, not the root's
#   [12] a session in the primary itself without .venv → bare python
# Run-folder tiers (2026-11-03): the interpreter is chosen for the folder the
# tests run from — a discovered pytest rootdir or a `target` dir — and a
# sub-folder .venv outranks the root's only when the sub-folder carries its own
# lockfile (an independent project; a uv workspace member never has one):
#   [13] plain checkout, sub .venv, no root .venv, no lockfile → sub .venv
#   [14] root + sub .venv, sub has uv.lock → sub .venv; log gives the reason
#   [15] root + sub .venv, no sub lockfile (workspace-member shape) → root .venv
#   [16] worktree, independent sub without a local sub .venv, worktree root .venv
#        present → the primary's sub .venv (borrowed before the local root)
#   [17] worktree, non-independent sub, worktree root .venv present → that root
#        .venv (local before borrowed)
#   [18] worktree, no local venvs → the primary's sub .venv, not the primary root's
#   [19] worktree, no sub venv anywhere → the primary root's .venv (tier 2 kept)
#   [20] remap never maps the borrowed interpreter's own prefix: a borrowed
#        <primary>/sub/.venv whose site-packages has a worktree counterpart dir
#        adds nothing to PYTHONPATH
#   [21] re-resolution restores the inherited PYTHONPATH: a remap prepended for
#        the session-root pick is gone once discovery picks the sub .venv
#   [22] a `target` dir's .venv answers the pytest check (system python has no
#        pytest): tests run, under the target's .venv
#   [23] a `target` resolving outside the checkout → interpreter for the root
# Session-checkout tier (2026-11-03): before every primary borrow, the same .venv
# in the checkout the session sits in (stdin cwd), then the launch checkout —
# the executor-worktree-under-a-lane shape (statforge 2026-11-03). Fixtures nest
# the lane and the executor in <primary>/.claude/worktrees/, as CC does:
#   [24] launch=lane, cwd=lane, write in executor → lane .venv; log names the
#        tier + source; the dependency-file line (identical case)
#   [25] launch=PRIMARY, cwd=lane (the statforge shape) → lane .venv
#   [26] no stdin cwd, launch=lane → lane .venv; log names the launch checkout
#   [27] lane without .venv → the primary's .venv (tier kept)
#   [28] cwd = the executor itself, launch = primary → the ancestor tier picks the
#        lane (the 2026-11-03 close review's witness; once asserted the primary)
#   [29] a candidate nested INSIDE the target is never borrowed
#   [30] independent sub-folder → the lane's sub .venv before the local root
#   [31] non-independent sub-folder with a local root .venv → that root
#   [32] non-independent sub-folder, nothing local → lane sub .venv before the
#        primary's; the dependency-file line walks run folder → checkout root
#   [33] remap over both owners: lane-rooted AND primary-rooted editable roots
#        map to the executor (most specific owner wins)
#   [34] a failing borrowed run with differing dependency files still blocks and
#        names them neutrally; [34b] identical files add nothing to the block
#   [35] REAL venvs + a fake pytest that runs the test file for real: a test in
#        the executor importing a module only the lane's venv has runs and
#        passes under the lane's venv (pre-change: ModuleNotFoundError, block)
# Ancestry fallback (2026-11-03 close review): when neither session checkout has
# a .venv, the sibling worktree whose merge-base with the target is nearest:
#   [36] [35] with cwd = the executor (the reviewer's witness), real venvs
#   [37] the lane advanced past the branch point → still the lane
#   [38] an unrelated lane off main with its own .venv loses to the lane
#   [39] a sibling symlinking the lane's .venv is no tie; [39b] two different
#        interpreters at one distance → none borrowed; [39c] a failing run then
#        names the interpreter used and the tied worktrees; [39d] two real
#        venvs sharing one base binary are two candidates (a tie), not one
#
# Run: bash tests/probes/probe-test-gate-worktree-venv.sh
#      DHX_TEST_GATE_HOOK_UNDER_TEST=<candidate> bash tests/probes/probe-test-gate-worktree-venv.sh
#
# SAFE_FOR_LIVE: yes  (mktemp + HOME / TMPDIR / CLAUDE_PROJECT_DIR / PATH overrides;
#                      per-fixture `git init` + `git worktree add` confine git state
#                      to the sandbox; every interpreter is a stub that records $0
#                      and PYTHONPATH — no real pytest; no live writes.)
# RUNTIME: ~5s

set -u

HOOK="${DHX_TEST_GATE_HOOK_UNDER_TEST:-/home/dhx/repos/hooks/dhx/dhx-test-gate.sh}"
# Every pytest run carries the gate's run-record plugin (2026-10-14), whose dir
# the gate puts at the FRONT of PYTHONPATH; the [9] cells pin what the remap adds
# behind it.
TG_PLUGIN="$(dirname "$(readlink -f "$HOOK")")/lib/pytest-plugin"
TMP=$(mktemp -d /tmp/probe-test-gate-wtvenv.XXXXXX)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
HOOK_OUT=""
HOOK_EXIT=0
RECORD="$TMP/interp.log"
BAREBIN="$TMP/barebin"

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------

# stub PATH — an interpreter stub that records its own path and PYTHONPATH.
stub() {
  mkdir -p "$(dirname "$1")" || { echo "FAIL fixture setup: cannot create $(dirname "$1")"; exit 1; }
  cat > "$1" <<EOF
#!/usr/bin/env bash
case "\$*" in *"--version"*) echo "pytest 0.0.0 (probe stub)"; exit 0 ;; esac
[ "\${1-}" = "-c" ] && exit 0   # the gate's editable-root remap: nothing to remap
printf '%s|%s\n' "\$0" "\${PYTHONPATH-<unset>}" >> "$RECORD"
echo "no tests ran"
exit 0
EOF
  chmod +x "$1"
}

stub "$BAREBIN/python"

# git_q ARGS — git with a fixed sandbox identity, unsigned.
git_q() { git -c user.email=probe@example -c user.name=probe -c commit.gpgsign=false "$@"; }

# new_pair <out-primary> <out-worktree> NAME — a primary checkout with a
# committed pytest config and a linked worktree beside it.
new_pair() {
  local _op="$1" _ow="$2" name="$3"
  local p="$TMP/$name/primary" w="$TMP/$name/wt"
  mkdir -p "$p" || { echo "FAIL fixture setup: cannot create $p"; exit 1; }
  (
    cd "$p" || exit 1
    git_q init -q
    [[ "$(git rev-parse --show-toplevel 2>/dev/null)" == "$(pwd -P)" ]] || exit 1
    printf '[tool.pytest.ini_options]\n' > pyproject.toml
    git_q add pyproject.toml && git_q commit -qm baseline
    git_q worktree add -q "$w" 2>/dev/null
  ) || { echo "FAIL fixture setup: $name did not build as primary + worktree — refusing to go on"; exit 1; }
  [ -f "$w/pyproject.toml" ] || { echo "FAIL fixture setup: worktree $w missing"; exit 1; }
  mkdir -p "$w/.claude/hooks/logs"
  printf -v "$_op" '%s' "$p"
  printf -v "$_ow" '%s' "$w"
}

# run_hook PROJ SID [PYTHONPATH] — fire the gate at PROJ with a set source flag.
run_hook() {
  local proj="$1" sid="$2" pp="${3-}"
  : > "$RECORD"
  rm -f "$TMP"/claude-stop-*.count
  touch "$TMP/claude-source-dirty-$sid.flag"
  HOOK_EXIT=0
  local -a envv=("HOME=$TMP" "TMPDIR=$TMP" "CLAUDE_PROJECT_DIR=$proj" "PATH=$BAREBIN:$PATH")
  [ -n "$pp" ] && envv+=("PYTHONPATH=$pp")
  HOOK_OUT=$(env -u PYTHONPATH "${envv[@]}" \
    bash "$HOOK" <<< "{\"session_id\":\"$sid\",\"stop_hook_active\":false}" 2>&1) || HOOK_EXIT=$?
}

last_interp() { tail -n 1 "$RECORD" 2>/dev/null | cut -d'|' -f1; }
last_pypath() { tail -n 1 "$RECORD" 2>/dev/null | cut -d'|' -f2-; }

assert_eq() {
  local got="$1" want="$2" label="$3"
  if [ "$got" = "$want" ]; then echo "OK   $label"; PASS=$((PASS+1))
  else echo "FAIL $label (want '$want', got '$got'; exit $HOOK_EXIT; out: $(tail -n2 <<<"$HOOK_OUT"))"; FAIL=$((FAIL+1)); fi
}

assert_log() {
  local proj="$1" pat="$2" label="$3"
  if grep -qF -- "$pat" "$proj/.claude/hooks/logs/test-gate.log" 2>/dev/null; then echo "OK   $label"; PASS=$((PASS+1))
  else echo "FAIL $label (log missing '$pat')"; FAIL=$((FAIL+1)); fi
}

# ----------------------------------------------------------------------------
# [1] worktree without .venv → primary bin
# ----------------------------------------------------------------------------
new_pair P W s1
stub "$P/.venv/bin/python"
run_hook "$W" s1
assert_eq "$(last_interp)" "$P/.venv/bin/python" "[1] worktree without .venv ran the primary's .venv/bin/python"

# [10] the log names the tier (same fixture)
assert_log "$W" "Interpreter: primary checkout .venv ($P/.venv/bin/python)" "[10] log names the primary tier"

# ----------------------------------------------------------------------------
# [2] worktree with its own .venv → own
# ----------------------------------------------------------------------------
new_pair P W s2
stub "$P/.venv/bin/python"
stub "$W/.venv/bin/python"
run_hook "$W" s2
assert_eq "$(last_interp)" "$W/.venv/bin/python" "[2] worktree's own .venv beats the primary's"
assert_log "$W" "Interpreter: own .venv ($W/.venv/bin/python)" "[2] log names the own tier"

# ----------------------------------------------------------------------------
# [3] neither → bare python
# ----------------------------------------------------------------------------
new_pair P W s3
run_hook "$W" s3
assert_eq "$(last_interp)" "$BAREBIN/python" "[3] no .venv anywhere → bare python from PATH"
assert_log "$W" "Interpreter: bare python" "[3] log names the bare tier"

# ----------------------------------------------------------------------------
# [4] primary Scripts + bin → primary Scripts (Windows twin first)
# ----------------------------------------------------------------------------
new_pair P W s4
stub "$P/.venv/bin/python"
stub "$P/.venv/Scripts/python.exe"
run_hook "$W" s4
assert_eq "$(last_interp)" "$P/.venv/Scripts/python.exe" "[4] primary tier checks Scripts/python.exe before bin/python"

# ----------------------------------------------------------------------------
# [5] own bin + primary Scripts → own bin
# ----------------------------------------------------------------------------
new_pair P W s5
stub "$P/.venv/Scripts/python.exe"
stub "$W/.venv/bin/python"
run_hook "$W" s5
assert_eq "$(last_interp)" "$W/.venv/bin/python" "[5] own tier (bin) beats primary tier (Scripts)"

# ----------------------------------------------------------------------------
# [6] own Scripts + own bin → own Scripts (pre-existing order)
# ----------------------------------------------------------------------------
new_pair P W s6
stub "$W/.venv/bin/python"
stub "$W/.venv/Scripts/python.exe"
run_hook "$W" s6
assert_eq "$(last_interp)" "$W/.venv/Scripts/python.exe" "[6] own tier keeps Scripts/python.exe before bin/python"

# ----------------------------------------------------------------------------
# [7] bare repo + worktree, .venv beside bare.git → bare python
# ----------------------------------------------------------------------------
B="$TMP/s7"
mkdir -p "$B" || { echo "FAIL fixture setup: cannot create $B"; exit 1; }
(
  cd "$B" || exit 1
  git_q init -q seed && printf '[tool.pytest.ini_options]\n' > seed/pyproject.toml \
    && git_q -C seed add pyproject.toml && git_q -C seed commit -qm baseline \
    && git_q clone -q --bare seed bare.git \
    && git_q -C bare.git worktree add -q ../wt 2>/dev/null
) || { echo "FAIL fixture setup: bare layout did not build — refusing to go on"; exit 1; }
W="$B/wt"
[ -f "$W/pyproject.toml" ] || { echo "FAIL fixture setup: bare-layout worktree missing"; exit 1; }
mkdir -p "$W/.claude/hooks/logs"
stub "$B/.venv/bin/python"   # <common-dir>/.. = $B — an unrelated venv
run_hook "$W" s7
assert_eq "$(last_interp)" "$BAREBIN/python" "[7] bare-repo layout does not borrow the .venv beside bare.git"

# ----------------------------------------------------------------------------
# [8] non-git project dir, no .venv → bare python
# ----------------------------------------------------------------------------
N="$TMP/s8/plain"
mkdir -p "$N/.claude/hooks/logs" || { echo "FAIL fixture setup: cannot create $N"; exit 1; }
printf '[tool.pytest.ini_options]\n' > "$N/pyproject.toml"
run_hook "$N" s8
assert_eq "$(last_interp)" "$BAREBIN/python" "[8] outside any git repo → bare python (git failure falls through)"

# ----------------------------------------------------------------------------
# [9] editable-root remap (primary tier only). The primary .venv is a REAL venv
# (--without-pip, ~30ms) so the remap runs against real `site` machinery: a .pth
# editable (the ttsfilter shape) and a setuptools finder MAPPING (the statforge
# shape) both point into the primary. bin/python is then swapped for a stub that
# records the runner call and hands the remap's `-c` to the venv's real python3.
# ----------------------------------------------------------------------------
new_pair P W s9
python3 -m venv --without-pip "$P/.venv" \
  || { echo "FAIL fixture setup: python3 -m venv failed"; exit 1; }
SP=$("$P/.venv/bin/python3" -c 'import site; print(site.getsitepackages()[0])')
[[ -n "$SP" && "$SP" == "$P/.venv/"* && -d "$SP" ]] \
  || { echo "FAIL fixture setup: venv site-packages '$SP' not inside $P/.venv"; exit 1; }
printf '%s\n' "$P/src" "$P/only-primary" > "$SP/_editable_impl_fixture.pth"
printf "MAPPING: dict[str, str] = {'ypkg': '%s'}\n" "$P/lib2/ypkg" > "$SP/__editable___fixture_finder.py"
mkdir -p "$P/src" "$P/only-primary" "$P/lib2/ypkg" "$W/src" "$W/lib2"
rm -f "$P/.venv/bin/python"
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'case "$*" in *"--version"*) echo "pytest 0.0.0 (probe stub)"; exit 0 ;; esac' \
  "[ \"\${1-}\" = \"-c\" ] && exec \"$P/.venv/bin/python3\" \"\$@\"" \
  "printf '%s|%s\\n' \"\$0\" \"\${PYTHONPATH-<unset>}\" >> \"$RECORD\"" \
  'echo "no tests ran"' \
  'exit 0' > "$P/.venv/bin/python"
chmod +x "$P/.venv/bin/python"
run_hook "$W" s9a "/inherited"
assert_eq "$(last_interp)" "$P/.venv/bin/python" "[9a] primary tier selected for the remap fixture"
assert_eq "$(last_pypath)" "$TG_PLUGIN:$W/src:$W/lib2:/inherited" "[9a] .pth + finder roots remapped to the worktree ahead of the inherited PYTHONPATH (primary-only root and the venv dropped)"
assert_log "$W" "PYTHONPATH prepend (primary editable roots → worktree): $W/src:$W/lib2" "[9a] log records the prepend"
run_hook "$W" s9b
assert_eq "$(last_pypath)" "$TG_PLUGIN:$W/src:$W/lib2" "[9b] no inherited PYTHONPATH → exactly the remapped roots (behind the plugin dir)"
stub "$W/.venv/bin/python"
run_hook "$W" s9c "/inherited"
assert_eq "$(last_pypath)" "$TG_PLUGIN:/inherited" "[9c] own tier → no remap, the inherited PYTHONPATH kept behind the plugin dir"
new_pair P W s9d
stub "$P/.venv/bin/python"
run_hook "$W" s9d
assert_eq "$(last_pypath)" "$TG_PLUGIN" "[9d] primary tier, nothing to remap → only the plugin dir (no remap entry, no empty entry)"

# ----------------------------------------------------------------------------
# [11] subproject session: the offset inside the worktree carries to the primary
# ----------------------------------------------------------------------------
S="$TMP/s11"
mkdir -p "$S/primary/svc" || { echo "FAIL fixture setup: cannot create $S"; exit 1; }
(
  cd "$S/primary" || exit 1
  git_q init -q
  [[ "$(git rev-parse --show-toplevel 2>/dev/null)" == "$(pwd -P)" ]] || exit 1
  printf '[tool.pytest.ini_options]\n' > pyproject.toml
  printf '[tool.pytest.ini_options]\n' > svc/pyproject.toml
  git_q add pyproject.toml svc/pyproject.toml && git_q commit -qm baseline
  git_q worktree add -q "$S/wt" 2>/dev/null
) || { echo "FAIL fixture setup: s11 did not build — refusing to go on"; exit 1; }
[ -f "$S/wt/svc/pyproject.toml" ] || { echo "FAIL fixture setup: s11 worktree missing"; exit 1; }
mkdir -p "$S/wt/svc/.claude/hooks/logs"
stub "$S/primary/.venv/bin/python"
stub "$S/primary/svc/.venv/bin/python"
run_hook "$S/wt/svc" s11
assert_eq "$(last_interp)" "$S/primary/svc/.venv/bin/python" "[11] subproject session takes the primary's same subproject .venv, not the root's"

# ----------------------------------------------------------------------------
# [12] session in the primary itself, no .venv → bare python (no self-loop)
# ----------------------------------------------------------------------------
new_pair P W s12
mkdir -p "$P/.claude/hooks/logs"
run_hook "$P" s12
assert_eq "$(last_interp)" "$BAREBIN/python" "[12] primary checkout without .venv → bare python"


# ----------------------------------------------------------------------------
# Run-folder tiers (2026-11-03). Fixtures have NO root pytest config, so cascade
# step 7 discovers sub/'s config and runs from there.
# ----------------------------------------------------------------------------

# new_sub_repo <out-primary> <out-worktree> NAME [LOCK] — a primary whose only
# pytest config is sub/pyproject.toml (LOCK=1 also commits sub/uv.lock), plus a
# linked worktree. Session logs are enabled in both.
new_sub_repo() {
  local _op="$1" _ow="$2" name="$3" lock="${4-0}"
  local p="$TMP/$name/primary" w="$TMP/$name/wt"
  mkdir -p "$p/sub" || { echo "FAIL fixture setup: cannot create $p"; exit 1; }
  (
    cd "$p" || exit 1
    git_q init -q
    [[ "$(git rev-parse --show-toplevel 2>/dev/null)" == "$(pwd -P)" ]] || exit 1
    printf '[tool.pytest.ini_options]\n' > sub/pyproject.toml
    git_q add sub/pyproject.toml
    if [ "$lock" = 1 ]; then printf 'version = 1\n' > sub/uv.lock; git_q add sub/uv.lock; fi
    git_q commit -qm baseline
    git_q worktree add -q "$w" 2>/dev/null
  ) || { echo "FAIL fixture setup: $name did not build — refusing to go on"; exit 1; }
  [ -f "$w/sub/pyproject.toml" ] || { echo "FAIL fixture setup: $name worktree missing"; exit 1; }
  mkdir -p "$p/.claude/hooks/logs" "$w/.claude/hooks/logs"
  printf -v "$_op" '%s' "$p"
  printf -v "$_ow" '%s' "$w"
}

new_sub_repo P W s13
stub "$P/sub/.venv/bin/python"
run_hook "$P" s13
assert_eq "$(last_interp)" "$P/sub/.venv/bin/python" "[13] no root .venv → the discovered sub-folder's .venv (not system python)"
assert_log "$P" "Interpreter: run-folder .venv ($P/sub/.venv/bin/python) — checkout root has no .venv" "[13] log names the run-folder tier and why"

new_sub_repo P W s14 1
stub "$P/.venv/bin/python"
stub "$P/sub/.venv/bin/python"
run_hook "$P" s14
assert_eq "$(last_interp)" "$P/sub/.venv/bin/python" "[14] sub-folder with its own uv.lock → its .venv beats the root's"
assert_log "$P" "— run folder has its own lockfile" "[14] log gives the lockfile reason"

new_sub_repo P W s15
stub "$P/.venv/bin/python"
stub "$P/sub/.venv/bin/python"
run_hook "$P" s15
assert_eq "$(last_interp)" "$P/.venv/bin/python" "[15] sub-folder without a lockfile (workspace-member shape) → the root's .venv"
assert_log "$P" "run folder .venv skipped: no lockfile of its own" "[15] log says why the sub .venv was skipped"

new_sub_repo P W s16 1
stub "$W/.venv/bin/python"
stub "$P/sub/.venv/bin/python"
run_hook "$W" s16
assert_eq "$(last_interp)" "$P/sub/.venv/bin/python" "[16] independent sub, worktree has only a root .venv → the primary's sub .venv is borrowed first"
assert_log "$W" "Interpreter: primary checkout run-folder .venv ($P/sub/.venv/bin/python)" "[16] log names the borrowed run-folder tier"

new_sub_repo P W s17
stub "$W/.venv/bin/python"
stub "$P/sub/.venv/bin/python"
run_hook "$W" s17
assert_eq "$(last_interp)" "$W/.venv/bin/python" "[17] non-independent sub → the worktree's own root .venv before any borrow"

new_sub_repo P W s18
stub "$P/.venv/bin/python"
stub "$P/sub/.venv/bin/python"
run_hook "$W" s18
assert_eq "$(last_interp)" "$P/sub/.venv/bin/python" "[18] no local venvs → the primary's same sub-folder .venv, not the primary root's"

new_sub_repo P W s19
stub "$P/.venv/bin/python"
run_hook "$W" s19
assert_eq "$(last_interp)" "$P/.venv/bin/python" "[19] no sub .venv anywhere → the primary root's .venv (tier 2 unchanged)"

# [20] remap exclusion: a REAL venv at <primary>/sub/.venv; its site-packages
# path gets a worktree counterpart directory (but no interpreter, so the local
# sub tier does not fire). Before 2026-11-03 the remap prepended that dir.
new_sub_repo P W s20
python3 -m venv --without-pip "$P/sub/.venv" \
  || { echo "FAIL fixture setup: python3 -m venv failed"; exit 1; }
SP=$("$P/sub/.venv/bin/python3" -c 'import site; print(site.getsitepackages()[0])')
[[ -n "$SP" && "$SP" == "$P/sub/.venv/"* && -d "$SP" ]] \
  || { echo "FAIL fixture setup: s20 site-packages '$SP' not inside $P/sub/.venv"; exit 1; }
mkdir -p "$W/sub/.venv/${SP#"$P/sub/.venv/"}"
rm -f "$P/sub/.venv/bin/python"
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'case "$*" in *"--version"*) echo "pytest 0.0.0 (probe stub)"; exit 0 ;; esac' \
  "[ \"\${1-}\" = \"-c\" ] && exec \"$P/sub/.venv/bin/python3\" \"\$@\"" \
  "printf '%s|%s\\n' \"\$0\" \"\${PYTHONPATH-<unset>}\" >> \"$RECORD\"" \
  'echo "no tests ran"' \
  'exit 0' > "$P/sub/.venv/bin/python"
chmod +x "$P/sub/.venv/bin/python"
run_hook "$W" s20
assert_eq "$(last_interp)" "$P/sub/.venv/bin/python" "[20] borrowed primary sub .venv selected"
assert_eq "$(last_pypath)" "$TG_PLUGIN" "[20] the borrowed interpreter's own site-packages is not remapped into PYTHONPATH"

# [21] PYTHONPATH restore across re-resolution: the session root (the worktree)
# first borrows a REAL primary root venv whose .pth points at <primary>/src
# (counterpart exists → remap prepends <wt>/src); discovery then picks the
# primary's sub .venv (a plain stub), so the root's remap must not survive.
new_sub_repo P W s21
python3 -m venv --without-pip "$P/.venv" \
  || { echo "FAIL fixture setup: python3 -m venv failed"; exit 1; }
SP=$("$P/.venv/bin/python3" -c 'import site; print(site.getsitepackages()[0])')
printf '%s\n' "$P/src" > "$SP/_editable_impl_fixture.pth"
mkdir -p "$P/src" "$W/src"
rm -f "$P/.venv/bin/python"
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'case "$*" in *"--version"*) echo "pytest 0.0.0 (probe stub)"; exit 0 ;; esac' \
  "[ \"\${1-}\" = \"-c\" ] && exec \"$P/.venv/bin/python3\" \"\$@\"" \
  "printf '%s|%s\\n' \"\$0\" \"\${PYTHONPATH-<unset>}\" >> \"$RECORD\"" \
  'exit 0' > "$P/.venv/bin/python"
chmod +x "$P/.venv/bin/python"
stub "$P/sub/.venv/bin/python"
run_hook "$W" s21 "/inherited"
assert_eq "$(last_interp)" "$P/sub/.venv/bin/python" "[21] discovery re-resolved to the primary's sub .venv"
assert_eq "$(last_pypath)" "$TG_PLUGIN:/inherited" "[21] the session-root pick's remap ($W/src) was discarded; inherited PYTHONPATH kept"
assert_log "$W" "PYTHONPATH prepend (primary editable roots → worktree): $W/src" "[21] control: the session-root pick did prepend before re-resolution"

# [22] `target` dir: system python has NO pytest, the target folder's .venv does.
# Before 2026-11-03 the cascade asked system python, found no pytest and ran
# nothing under pytest; now the target's interpreter answers.
new_sub_repo P W s22
mkdir -p "$P/tgt"
stub "$P/tgt/.venv/bin/python"
printf '{"target":"tgt"}\n' > "$P/.claude/test-gate.json"
rm -f "$P/sub/pyproject.toml"   # no discoverable config: the target alone anchors
NOPY="$TMP/nopytest-bin"; mkdir -p "$NOPY"
printf '%s\n' '#!/usr/bin/env bash' 'case "$*" in *"--version"*) exit 1 ;; esac' "printf '%s|%s\\n' \"\$0\" \"\${PYTHONPATH-<unset>}\" >> \"$RECORD\"" 'exit 0' > "$NOPY/python"
chmod +x "$NOPY/python"
_SAVED_BAREBIN="$BAREBIN"; BAREBIN="$NOPY"
run_hook "$P" s22
BAREBIN="$_SAVED_BAREBIN"
assert_eq "$(last_interp)" "$P/tgt/.venv/bin/python" "[22] a target folder's .venv answers the pytest check and runs the tests"

# [23] `target` that resolves outside the checkout → interpreter for the root.
new_sub_repo P W s23
mkdir -p "$TMP/s23/outside"
stub "$TMP/s23/outside/.venv/bin/python"
printf '{"target":"../outside"}\n' > "$P/.claude/test-gate.json"
run_hook "$P" s23
assert_eq "$(last_interp)" "$BAREBIN/python" "[23] a target outside the checkout borrows nothing from there"
assert_log "$P" "resolves outside the checkout" "[23] log says the run folder was outside"

# ----------------------------------------------------------------------------
# Session-checkout tier (2026-11-03): an executor worktree with no .venv,
# branched from a lane that has one. The session's writes land in the executor,
# so the executor is the target; the lane is where the session sits (stdin cwd)
# or where it was launched (CLAUDE_PROJECT_DIR). Lanes and executors are nested
# in the primary (<primary>/.claude/worktrees/*), as CC creates them.
# ----------------------------------------------------------------------------

# new_lane <out-primary> <out-lane> <out-exec> NAME [SUB [LOCK]] — a primary, a
# lane worktree from it and an executor worktree from the lane. SUB=1 puts the
# pytest config in sub/ under a root pyproject.toml with no pytest section
# (LOCK=1 also commits sub/uv.lock); SUB=0 puts it at the root. Logs enabled in
# all three.
new_lane() {
  local _op="$1" _ol="$2" _oe="$3" name="$4" sub="${5-0}" lock="${6-0}"
  local p="$TMP/$name/primary"
  local l="$p/.claude/worktrees/lane" e="$p/.claude/worktrees/agent-1"
  mkdir -p "$p" || { echo "FAIL fixture setup: cannot create $p"; exit 1; }
  (
    cd "$p" || exit 1
    git_q init -q
    [[ "$(git rev-parse --show-toplevel 2>/dev/null)" == "$(pwd -P)" ]] || exit 1
    if [ "$sub" = 1 ]; then
      mkdir -p sub
      printf '[project]\nname = "ws"\n' > pyproject.toml
      printf '[tool.pytest.ini_options]\n' > sub/pyproject.toml
      git_q add pyproject.toml sub/pyproject.toml
      if [ "$lock" = 1 ]; then printf 'version = 1\n' > sub/uv.lock; git_q add sub/uv.lock; fi
    else
      printf '[tool.pytest.ini_options]\n' > pyproject.toml
      git_q add pyproject.toml
    fi
    git_q commit -qm baseline
    git_q worktree add -q -b lane "$l" 2>/dev/null
    git_q -C "$l" worktree add -q -b exec "$e" 2>/dev/null
  ) || { echo "FAIL fixture setup: $name did not build as primary + lane + executor — refusing to go on"; exit 1; }
  [ -f "$e/pyproject.toml" ] || { echo "FAIL fixture setup: $name executor worktree missing"; exit 1; }
  mkdir -p "$p/.claude/hooks/logs" "$l/.claude/hooks/logs" "$e/.claude/hooks/logs"
  printf -v "$_op" '%s' "$p"
  printf -v "$_ol" '%s' "$l"
  printf -v "$_oe" '%s' "$e"
}

# fire_at LAUNCH SID CWD WRITTEN [PYTHONPATH] — the gate as a session launched at
# LAUNCH, sitting in CWD ("" omits stdin .cwd), whose turn wrote WRITTEN.
fire_at() {
  local launch="$1" sid="$2" cwd="$3" w="$4" pp="${5-}" stdin
  : > "$RECORD"
  rm -f "$TMP"/claude-stop-*.count
  mkdir -p "${w%/*}" && touch "$w"
  printf '%s\n' "$w" > "$TMP/claude-source-dirty-$sid.flag"
  if [ -n "$cwd" ]; then
    stdin=$(jq -nc --arg s "$sid" --arg c "$cwd" '{session_id:$s, stop_hook_active:false, cwd:$c}')
  else
    stdin=$(jq -nc --arg s "$sid" '{session_id:$s, stop_hook_active:false}')
  fi
  HOOK_EXIT=0
  local -a envv=("HOME=$TMP" "TMPDIR=$TMP" "CLAUDE_PROJECT_DIR=$launch" "PATH=$BAREBIN:$PATH")
  [ -n "$pp" ] && envv+=("PYTHONPATH=$pp")
  HOOK_OUT=$(env -u PYTHONPATH "${envv[@]}" bash "$HOOK" <<< "$stdin" 2>&1) || HOOK_EXIT=$?
}

# failing_stub PATH — a stub whose test run fails (exit 1 → the gate blocks).
failing_stub() {
  stub "$1"
  sed -i 's/^exit 0$/exit 1/' "$1"
}

assert_out_has() {
  local pat="$1" label="$2"
  if grep -qF -- "$pat" <<< "$HOOK_OUT"; then echo "OK   $label"; PASS=$((PASS+1))
  else echo "FAIL $label (output missing '$pat'; exit $HOOK_EXIT; out: $(head -c 300 <<<"$HOOK_OUT"))"; FAIL=$((FAIL+1)); fi
}
assert_out_lacks() {
  local pat="$1" label="$2"
  if grep -qF -- "$pat" <<< "$HOOK_OUT"; then echo "FAIL $label (output has '$pat')"; FAIL=$((FAIL+1))
  else echo "OK   $label"; PASS=$((PASS+1)); fi
}

# [24] launched in the lane, sitting in it, wrote in the executor → the lane's .venv
new_lane P L E s24
stub "$P/.venv/bin/python"; stub "$L/.venv/bin/python"
fire_at "$L" s24 "$L" "$E/app.py"
assert_eq "$(last_interp)" "$L/.venv/bin/python" "[24] launch=lane, cwd=lane, write in executor → the lane's .venv, not the primary's"
assert_log "$L" "Interpreter: session checkout .venv ($L/.venv/bin/python) — the session's current checkout" "[24] log names the session tier and its source"
assert_log "$L" "Dependency files ($L vs $E, run folder up to the checkout root): identical: pyproject.toml — identical files do not prove identical installs" "[24] manifest line: identical case"

# [25] launched in the PRIMARY, moved into the lane (the statforge 2026-11-03 shape)
new_lane P L E s25
stub "$P/.venv/bin/python"; stub "$L/.venv/bin/python"
fire_at "$P" s25 "$L" "$E/app.py"
assert_eq "$(last_interp)" "$L/.venv/bin/python" "[25] launch=primary, cwd=lane, write in executor → the lane's .venv (launch dir alone would give the primary's)"

# [26] launched in the lane, no stdin cwd → the launch checkout answers
new_lane P L E s26
stub "$P/.venv/bin/python"; stub "$L/.venv/bin/python"
fire_at "$L" s26 "" "$E/app.py"
assert_eq "$(last_interp)" "$L/.venv/bin/python" "[26] no stdin cwd, launch=lane → the lane's .venv"
assert_log "$L" "Interpreter: session checkout .venv ($L/.venv/bin/python) — the launch checkout" "[26] log names the launch checkout as the source"

# [27] the lane has no .venv → the primary tier as before
new_lane P L E s27
stub "$P/.venv/bin/python"
fire_at "$P" s27 "$L" "$E/app.py"
assert_eq "$(last_interp)" "$P/.venv/bin/python" "[27] lane without .venv → the primary's .venv (tier kept)"

# [28] the session sits in the executor itself, launched from the primary: no
# session checkout names the lane, so the nearest-ancestor worktree answers —
# the 2026-11-03 close review's witness (before the ancestry fallback this cell
# asserted the primary's .venv, and the executor's test went plainly red).
new_lane P L E s28
stub "$P/.venv/bin/python"; stub "$L/.venv/bin/python"
fire_at "$P" s28 "$E" "$E/app.py"
assert_eq "$(last_interp)" "$L/.venv/bin/python" "[28] cwd = the target, launch = primary → the nearest-ancestor worktree (the lane), not the primary"
assert_log "$P" "Interpreter: ancestor worktree .venv ($L/.venv/bin/python) — the nearest ancestor worktree, merge-base 0 commit(s) behind the target" "[28] log names the ancestor tier and its distance"

# [29] a candidate nested INSIDE the target is never borrowed: its editable roots
# all sit under the target, so the remap would skip them and the run would test
# the candidate's own code (reproduced by the 2026-11-03 pre-steer pass).
new_lane P L E s29
git_q -C "$E" worktree add -q -b nested "$E/.claude/worktrees/nested" 2>/dev/null \
  || { echo "FAIL fixture setup: nested worktree"; exit 1; }
N="$E/.claude/worktrees/nested"
stub "$P/.venv/bin/python"; stub "$N/.venv/bin/python"
fire_at "$P" s29 "$N" "$E/app.py"
assert_eq "$(last_interp)" "$P/.venv/bin/python" "[29] a session checkout nested inside the target is skipped → the primary's .venv"

# [30] independent sub-folder (own uv.lock): the lane's same-folder .venv is
# borrowed before the executor's local root .venv and the primary's sub .venv,
# the slot the primary's same-folder borrow holds (cell [16]).
new_lane P L E s30 1 1
stub "$E/.venv/bin/python"; stub "$P/sub/.venv/bin/python"; stub "$L/sub/.venv/bin/python"
fire_at "$P" s30 "$L" "$E/sub/app.py"
assert_eq "$(last_interp)" "$L/sub/.venv/bin/python" "[30] independent sub-folder → the lane's sub .venv first"

# [31] non-independent sub-folder with a local root .venv → local first (cell [17])
new_lane P L E s31 1 0
stub "$E/.venv/bin/python"; stub "$L/sub/.venv/bin/python"
fire_at "$P" s31 "$L" "$E/sub/app.py"
assert_eq "$(last_interp)" "$E/.venv/bin/python" "[31] non-independent sub-folder, executor root .venv present → that root, never a borrow"

# [32] non-independent sub-folder, nothing local → the lane's sub .venv before the
# primary's; the comparison walks from the run folder up to the checkout root.
new_lane P L E s32 1 0
stub "$P/sub/.venv/bin/python"; stub "$L/sub/.venv/bin/python"
printf '# executor edit\n' >> "$E/pyproject.toml"
fire_at "$P" s32 "$L" "$E/sub/app.py"
assert_eq "$(last_interp)" "$L/sub/.venv/bin/python" "[32] no local venv → the lane's sub .venv before the primary's"
assert_log "$P" "Dependency files ($L vs $E, run folder up to the checkout root): identical: sub/pyproject.toml; different: pyproject.toml — identical files do not prove identical installs" "[32] manifest line covers the run folder and the governing root"

# [33] remap covers both owners: the lane's real venv carries an editable root in
# the lane (src) and one in the primary (psrc); both map to the executor. A
# lane root is also under the primary, so the most specific owner must win.
new_lane P L E s33
python3 -m venv --without-pip "$L/.venv" \
  || { echo "FAIL fixture setup: python3 -m venv failed"; exit 1; }
SP=$("$L/.venv/bin/python3" -c 'import site; print(site.getsitepackages()[0])')
printf '%s\n' "$L/src" "$P/psrc" > "$SP/_editable_impl_fixture.pth"
mkdir -p "$L/src" "$P/psrc" "$E/src" "$E/psrc"
rm -f "$L/.venv/bin/python"
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'case "$*" in *"--version"*) echo "pytest 0.0.0 (probe stub)"; exit 0 ;; esac' \
  "[ \"\${1-}\" = \"-c\" ] && exec \"$L/.venv/bin/python3\" \"\$@\"" \
  "printf '%s|%s\\n' \"\$0\" \"\${PYTHONPATH-<unset>}\" >> \"$RECORD\"" \
  'exit 0' > "$L/.venv/bin/python"
chmod +x "$L/.venv/bin/python"
fire_at "$P" s33 "$L" "$E/app.py"
assert_eq "$(last_interp)" "$L/.venv/bin/python" "[33] lane's real venv selected"
assert_eq "$(last_pypath)" "$TG_PLUGIN:$E/src:$E/psrc" "[33] lane-rooted and primary-rooted editable roots both remapped to the executor"

# [34] a failing run under a borrowed venv whose dependency files differ: the block
# names them, neutrally; identical files add nothing to the block.
new_lane P L E s34
failing_stub "$L/.venv/bin/python"
printf '# executor edit\n' >> "$E/pyproject.toml"
printf 'version = 1\n' > "$E/uv.lock"
fire_at "$P" s34 "$L" "$E/app.py"
assert_out_has '"decision":"block"' "[34] a failure under a borrowed venv still blocks"
assert_out_has "dependency files differ from this checkout's: pyproject.toml, uv.lock (only in this checkout). This comparison does not establish why the run failed." "[34] the block names the differing files and disclaims cause"
assert_log "$P" "different: pyproject.toml, uv.lock (only in target)" "[34] log: one-sided file reads as different"
new_lane P L E s34b
failing_stub "$L/.venv/bin/python"
fire_at "$P" s34b "$L" "$E/app.py"
assert_out_has '"decision":"block"' "[34b] control: identical files, the failure blocks"
assert_out_lacks "This comparison does not establish" "[34b] identical files add no line to the block"

# [35] the dependency really imports: REAL venvs (--without-pip) for the primary
# and the lane, a module `lanedep` installed in the LANE's venv only, and a test
# in the executor that imports it. A fake `pytest` package in each venv runs the
# tests/ files for real and records (interpreter | file | result), so the cell
# proves the test RAN and under which interpreter — the 2026-10-30 brief's
# criterion 1. Before 2026-11-03 the gate chose the primary's venv: ImportError,
# exit 1, a block on work that is green under the lane's environment.
# real_venvs DEP_VENV VENV... — REAL --without-pip venvs, each with a fake `pytest`
# package that runs tests/test_*.py for real and appends (interpreter | file |
# result) to $PROBE_FAKE_PYTEST_RECORD; module `lanedep` goes into DEP_VENV only.
real_venvs() {
  local dep_venv="$1" v sp; shift
  for v in "$@"; do
    python3 -m venv --without-pip "$v" || { echo "FAIL fixture setup: python3 -m venv failed"; exit 1; }
    sp=$("$v/bin/python3" -c 'import site; print(site.getsitepackages()[0])')
    [[ -n "$sp" && "$sp" == "$v/"* && -d "$sp" ]] || { echo "FAIL fixture setup: site-packages '$sp' not inside $v"; exit 1; }
    mkdir -p "$sp/pytest"
    : > "$sp/pytest/__init__.py"
    cat > "$sp/pytest/__main__.py" <<'PY'
import os, runpy, sys
if "--version" in sys.argv:
    print("pytest 0.0.0 (probe fake)"); sys.exit(0)
rec, ok = os.environ.get("PROBE_FAKE_PYTEST_RECORD"), True
for f in sorted(os.listdir("tests")):
    if not (f.startswith("test_") and f.endswith(".py")):
        continue
    try:
        ns = runpy.run_path(os.path.join("tests", f))
        for k, fn in ns.items():
            if k.startswith("test_") and callable(fn):
                fn()
        res = "pass"
    except BaseException as e:
        ok, res = False, "fail " + type(e).__name__
    if rec:
        with open(rec, "a") as fh:
            fh.write("%s|%s|%s\n" % (sys.executable, f, res))
sys.exit(0 if ok else 1)
PY
    [ "$v" = "$dep_venv" ] && printf 'X = 1\n' > "$sp/lanedep.py"
  done
}

new_lane P L E s35
FAKE_REC="$TMP/s35-fake-pytest.rec"; : > "$FAKE_REC"
real_venvs "$L/.venv" "$P/.venv" "$L/.venv"
mkdir -p "$E/tests"
printf 'import lanedep\ndef test_dep():\n    assert lanedep.X == 1\n' > "$E/tests/test_dep.py"
export PROBE_FAKE_PYTEST_RECORD="$FAKE_REC"
fire_at "$P" s35 "$L" "$E/tests/test_dep.py"
unset PROBE_FAKE_PYTEST_RECORD
assert_out_lacks '"decision":"block"' "[35] the executor's test importing a lane-only dependency is not blocked"
_runs=$(grep -c . "$FAKE_REC"); _lane_pass=$(grep -c "^$L/.venv/bin/python[0-9.]*|test_dep.py|pass\$" "$FAKE_REC")
assert_eq "$([ "$_runs" -ge 1 ] && [ "$_lane_pass" = "$_runs" ] && echo yes)" "yes" "[35] the test ran (selection and sweep), every run under the lane's real venv, and passed (record: $(tr '\n' ' ' < "$FAKE_REC"))"
assert_eq "$(grep -c '|fail ' "$FAKE_REC")" "0" "[35] no run of the test failed (no primary-venv ImportError)"

# Ancestry fallback (2026-11-03 close review, operator ruling): when neither the
# stdin-cwd nor the launch checkout has a .venv, the sibling worktree whose
# merge-base with the target is nearest the target's HEAD answers.

# [36] the reviewer's witness, real venvs: [35]'s fixture with the session sitting
# in the EXECUTOR (launch = primary). The test imports the lane-only module.
new_lane P L E s36
FAKE_REC="$TMP/s36-fake-pytest.rec"; : > "$FAKE_REC"
real_venvs "$L/.venv" "$P/.venv" "$L/.venv"
mkdir -p "$E/tests"
printf 'import lanedep\ndef test_dep():\n    assert lanedep.X == 1\n' > "$E/tests/test_dep.py"
export PROBE_FAKE_PYTEST_RECORD="$FAKE_REC"
fire_at "$P" s36 "$E" "$E/tests/test_dep.py"
unset PROBE_FAKE_PYTEST_RECORD
assert_out_lacks '"decision":"block"' "[36] cwd = executor, launch = primary: the lane-only import is not blocked"
_runs=$(grep -c . "$FAKE_REC"); _lane_pass=$(grep -c "^$L/.venv/bin/python[0-9.]*|test_dep.py|pass\$" "$FAKE_REC")
assert_eq "$([ "$_runs" -ge 1 ] && [ "$_lane_pass" = "$_runs" ] && echo yes)" "yes" "[36] every run under the lane's real venv, and passed (record: $(tr '\n' ' ' < "$FAKE_REC"))"

# [37] the lane ADVANCED after the executor branched (an earlier executor merged
# back): the lane's tip is no longer an ancestor of the executor's, but their
# merge-base is still the nearest → the lane.
new_lane P L E s37
stub "$P/.venv/bin/python"; stub "$L/.venv/bin/python"
( cd "$L" && printf 'x\n' > merged.txt && git_q add merged.txt && git_q commit -qm "lane advances" ) \
  || { echo "FAIL fixture setup: lane commit"; exit 1; }
( cd "$E" && printf 'y\n' > work.txt && git_q add work.txt && git_q commit -qm "executor work" ) \
  || { echo "FAIL fixture setup: executor commit"; exit 1; }
fire_at "$P" s37 "$E" "$E/app.py"
assert_eq "$(last_interp)" "$L/.venv/bin/python" "[37] lane advanced past the branch point → still the lane (merge-base distance, not tip ancestry)"

# [38] another lane off main, with its own .venv, forked BEFORE this lane's
# commits: its merge-base with the executor is further back → this lane wins.
new_lane P L E s38
stub "$P/.venv/bin/python"; stub "$L/.venv/bin/python"
( cd "$L" && printf 'l\n' > lane.txt && git_q add lane.txt && git_q commit -qm "lane work" ) \
  || { echo "FAIL fixture setup: lane commit"; exit 1; }
git_q -C "$L" worktree add -q -b exec2 "$P/.claude/worktrees/agent-2" 2>/dev/null \
  || { echo "FAIL fixture setup: executor 2"; exit 1; }
E2="$P/.claude/worktrees/agent-2"
git_q -C "$P" worktree add -q -b other "$P/.claude/worktrees/other" 2>/dev/null \
  || { echo "FAIL fixture setup: other lane"; exit 1; }
stub "$P/.claude/worktrees/other/.venv/bin/python"
fire_at "$P" s38 "$E2" "$E2/app.py"
assert_eq "$(last_interp)" "$L/.venv/bin/python" "[38] an unrelated lane off main (further merge-base) loses to the executor's own lane"

# [39] two worktrees at the same distance with DIFFERENT interpreters: ambiguous,
# nothing borrowed from either → the primary's; a sibling whose .venv is a
# symlink to the lane's is the same interpreter and is no tie (statforge
# executors symlink their lane's .venv).
new_lane P L E s39
stub "$P/.venv/bin/python"; stub "$L/.venv/bin/python"
git_q -C "$L" worktree add -q -b twin "$P/.claude/worktrees/twin" 2>/dev/null \
  || { echo "FAIL fixture setup: twin"; exit 1; }
T2="$P/.claude/worktrees/twin"
ln -s "$L/.venv" "$T2/.venv"
fire_at "$P" s39 "$E" "$E/app.py"
assert_eq "$(last_interp)" "$L/.venv/bin/python" "[39] a sibling symlinking the lane's .venv is the same interpreter → no tie, the lane"
rm "$T2/.venv"; stub "$T2/.venv/bin/python"
fire_at "$P" s39b "$E" "$E/app.py"
assert_eq "$(last_interp)" "$P/.venv/bin/python" "[39b] two different interpreters at the nearest distance → none borrowed, the primary's"
assert_log "$P" "Ancestor worktree .venv: two or more worktrees at 0 commits behind the target hold different interpreters → none borrowed" "[39b] log names the ambiguity"
rm "$P/.venv/bin/python"; failing_stub "$P/.venv/bin/python"
fire_at "$P" s39c "$E" "$E/app.py"
assert_out_has "Interpreter used: $P/.venv/bin/python (primary checkout .venv); worktrees " "[39c] a failing run after an ambiguous ancestry search names the interpreter it used"
assert_out_has "hold different .venv interpreters at the same ancestry distance, so none of them was used." "[39c] … and why no lane .venv was used"

# [39d] two SEPARATE real venvs built from one base python (their bin/python both
# resolve to the same system binary) are two candidates, not one: a tie, nothing
# borrowed. Before the fix the gate de-duplicated by the binary and took the
# first one met (2026-11-03 close review round 2).
new_lane P L E s39d
stub "$P/.venv/bin/python"
git_q -C "$L" worktree add -q -b twin "$P/.claude/worktrees/twin" 2>/dev/null \
  || { echo "FAIL fixture setup: twin"; exit 1; }
T2="$P/.claude/worktrees/twin"
python3 -m venv --without-pip "$L/.venv" && python3 -m venv --without-pip "$T2/.venv" \
  || { echo "FAIL fixture setup: python3 -m venv failed"; exit 1; }
[ "$(realpath "$L/.venv/bin/python")" = "$(realpath "$T2/.venv/bin/python")" ] \
  || { echo "FAIL fixture setup: the two venvs do not share a base binary — the cell would test nothing"; exit 1; }
fire_at "$P" s39d "$E" "$E/app.py"
assert_eq "$(last_interp)" "$P/.venv/bin/python" "[39d] two separate venvs sharing one base binary at one distance → a tie, none borrowed"
assert_log "$P" "Ancestor worktree .venv: two or more worktrees at 0 commits behind the target hold different interpreters → none borrowed" "[39d] log names the tie"

# ----------------------------------------------------------------------------
echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
