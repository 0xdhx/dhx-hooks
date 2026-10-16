#!/usr/bin/env bash
# probe-test-gate-ambient-gitignored.sh
# SUITE_TIMEOUT: 120  (55-59 s standalone at load ~51 and 87 s at load ~114, 2026-10-16 — past the 30 s default; it timed out the hermetic pre-commit tier twice that night, at 30 s and at its 120 s load-extended cap)
#
# Regression probe for dhx/dhx-test-gate.sh's AMBIENT pytest branch (no pytest
# config): inside a git work tree the run loads
# dhx/lib/pytest-plugin/dhx_test_gate_ignore.py, so scratch, fixture and cache
# trees under a gitignored path are not collected; and subdir discovery never
# anchors on a gitignored config.
# Backs docs/decisions.md 2026-10-14 ambient-pytest gitignored-paths row.
#
# Real pytest (SKIP when the host has none — the recorder arms still run):
#   [1] a gitignored tree with a broken __init__.py + test module does not block
#       (the 2026-10-14 incident: 18 collection errors, all under tmp/).
#   [2] positive control: a failing TRACKED test still blocks, named.
#   [3] a failing untracked, NOT ignored test still blocks, named.
#   [4] a failing test force-added (tracked) under the ignored dir still blocks.
#   [5] an ignored directory SYMLINK (git prints it without a slash) is skipped.
#   [6] a tracked conftest.py collecting *.case files: an ignored broken .case
#       is skipped, a tracked failing .case still blocks.
#   [7] a nested repository: its ignored scratch is skipped, its tracked
#       failing test still blocks.
#   [8] an ancestor pytest.ini (the gate cannot see it; pytest can): the plugin
#       stays inert, so the run behaves as before (blocks on the scratch).
#   [9] a gitignored tmp/x/pytest.ini is not promoted by subdir discovery: the
#       broken scratch beside it does not block; a tracked failure still blocks.
#  [17] conftest policy: an ignored conftest.py under an ignored dir never loads;
#       an ignored ROOT conftest.py still loads (initial conftest) — the stated
#       residual, pinned so a change to it is seen.
#  [18] an ignored entry whose name holds a newline and non-ASCII is skipped.
#  [19] a test re-included by a negated ignore rule (`!out/keep/`) still blocks.
#  [20] a stale lastfailed naming only now-ignored paths: the sweep still runs
#       the whole suite and a new tracked failure blocks.
#  [21] the plugin alone, git failing: nothing excluded, one stderr line.
#  [5b] a failing test reached through a TRACKED symlink still blocks.
#  [7c] a gitlink (submodule-style) repo: its ignored scratch is skipped;
#  [7d] its failing test still blocks.
#  [17c] beside the ignored conftest, a tracked failure still blocks.
#  [20b] a mixed cache (a remembered failure now fixed + a new failure) blocks
#        on the new failure. Before 2026-10-14 the --last-failed branch ran only
#        the remembered test and allowed; this cell pinned that and flipped with
#        the verification-outcomes fix.
#  [22] the plugin run from a subdirectory: ignored paths below it skipped, a
#       force-added failing descendant still collected.
#  [16b] discovery: a gitlink repo's own ignored config is skipped (the parent
#        errors "is in submodule"; the owning repo answers).
#  [16c] discovery: a fixture repo's TRACKED config under a parent-ignored dir
#        is skipped.
# Recorder (a stub python records argv + PYTHONPATH; always runs):
#  [10] outside a git work tree: no plugin.
#  [11] git work tree: `-p dhx_test_gate_ignore` and the plugin dir on PYTHONPATH.
#  [12] root pytest.ini / root tox.ini [pytest]: no plugin.
#  [13] a file target and a directory target: no plugin (explicit scope).
#  [14] ambiguous subdir configs, then a directory target: no plugin.
#  [15] a cached run (the sweep, --failed-first) carries both gate plugins.
#  [16] a config force-added (tracked) under an ignored dir is still discovered.
#
# INVARIANT: the ambient run never collects what the repository's own ignore
# rules say is not its own, and never hides a tracked or untracked-unignored
# test; a run with a config or an explicit target keeps its own scope.
#
# Run: bash tests/probes/probe-test-gate-ambient-gitignored.sh
#      DHX_TEST_GATE_HOOK_UNDER_TEST=<gate> bash tests/probes/probe-test-gate-ambient-gitignored.sh
#
# SAFE_FOR_LIVE: yes  (mktemp + HOME / TMPDIR / CLAUDE_PROJECT_DIR overrides;
#                      per-fixture `git init` confines git state to the sandbox;
#                      [1]-[9] run real pytest on a few trivial files under the
#                      gate's own transient cgroup scope; no live state touched.)
# RUNTIME: ~25s

set -u

HOOK="${DHX_TEST_GATE_HOOK_UNDER_TEST:-/home/dhx/repos/hooks/dhx/dhx-test-gate.sh}"

REAL_PY=$(command -v python3 || true)
HAVE_PYTEST=0
if [ -n "$REAL_PY" ] && "$REAL_PY" -m pytest --version >/dev/null 2>&1; then HAVE_PYTEST=1; fi
# The probe moves HOME, which hides a user-site pytest (~/.local); the wrapper
# pins the host's user base so the gate's interpreter still imports it.
REAL_USERBASE=""
[ "$HAVE_PYTEST" = 1 ] && REAL_USERBASE=$("$REAL_PY" -m site --user-base 2>/dev/null || true)
[ "$HAVE_PYTEST" = 1 ] || echo "SKIP [1]-[9] [17]-[21] python3 with pytest not available — the real-pytest arms cannot measure"
[ "$HAVE_PYTEST" = 1 ] && echo "INFO $(git --version), $("$REAL_PY" -m pytest --version 2>&1 | tail -n 1), $("$REAL_PY" --version 2>&1)"
PLUGIN_DIR="$(cd "$(dirname "$HOOK")" && pwd)/lib/pytest-plugin"

TMP=$(mktemp -d /tmp/probe-test-gate-ambient.XXXXXX)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
HOOK_OUT=""
HOOK_EXIT=0

# new_project OUTVAR NAME [git] — project dir with the gate's log dir and a
# .venv/bin; `git` also runs `git init`. Path returned through OUTVAR.
new_project() {
  local _np_proj="$TMP/$2"
  mkdir -p "$_np_proj/.claude/hooks/logs" "$_np_proj/.venv/bin" || { echo "FAIL fixture setup: mkdir $_np_proj"; exit 1; }
  if [ "${3:-}" = git ]; then
    git -C "$_np_proj" init -q . || { echo "FAIL fixture setup: git init $_np_proj"; exit 1; }
  fi
  printf -v "$1" '%s' "$_np_proj"
}

# real_python PROJ — .venv/bin/python execs the host python3 (which has pytest).
real_python() {
  printf '#!/usr/bin/env bash\nexport PYTHONUSERBASE=%q\nexec %q "$@"\n' "$REAL_USERBASE" "$REAL_PY" > "$1/.venv/bin/python"
  chmod +x "$1/.venv/bin/python"
}

# stub_python PROJ — --version answers; otherwise record argv, PYTHONPATH.
stub_python() {
  local proj="$1"
  cat > "$proj/.venv/bin/python" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"--version"*) echo "pytest 0.0.0 (probe stub)"; exit 0 ;;
esac
printf '%s\n' "\$*" >> "$proj/.runner-argv.log"
printf '%s\n' "\${PYTHONPATH-}" >> "$proj/.runner-pythonpath.log"
exit 0
EOF
  chmod +x "$proj/.venv/bin/python"
}

run_hook() {
  local proj="$1" sid="$2"
  touch "$TMP/claude-source-dirty-$sid.flag"
  HOOK_EXIT=0
  HOOK_OUT=$(env \
    "HOME=$TMP" "TMPDIR=$TMP" "CLAUDE_PROJECT_DIR=$proj" \
    bash "$HOOK" <<< "{\"session_id\":\"$sid\",\"stop_hook_active\":false}" 2>&1) || HOOK_EXIT=$?
}

clear_state() { rm -f "$TMP"/claude-source-dirty-*.flag "$TMP"/claude-stop-*.count; }

ok()   { echo "OK   $1"; PASS=$((PASS+1)); }
bad()  { echo "FAIL $1"; FAIL=$((FAIL+1)); }

# The gate exits 0 for both an allow and a JSON block: read the decision.
assert_allows() {
  if [ "$HOOK_EXIT" -eq 0 ] && ! grep -qF '"decision":"block"' <<< "$HOOK_OUT"; then ok "$1"
  else bad "$1 (exit $HOOK_EXIT; out: $(tail -c 600 <<< "$HOOK_OUT" | tr '\n' ' '))"; fi
}
# assert_blocks_on NAME LABEL — blocked, and the reason names the failing test.
assert_blocks_on() {
  if grep -qF '"decision":"block"' <<< "$HOOK_OUT" && grep -qF -- "$1" <<< "$HOOK_OUT"; then ok "$2"
  else bad "$2 (no block naming '$1'; exit $HOOK_EXIT; out: $(tail -c 600 <<< "$HOOK_OUT" | tr '\n' ' '))"; fi
}
# assert_ran_pytest PROJ LABEL — the gate's log shows a pytest run, not the
# unittest fallback (a block from the wrong runner would make a control hollow).
assert_ran_pytest() {
  local _arp_runs
  _arp_runs=$(grep -F 'Running:' "$1/.claude/hooks/logs/test-gate.log" 2>/dev/null)
  if grep -qF -- '-m pytest' <<< "$_arp_runs"; then ok "$2"
  else bad "$2 (log shows no pytest run: $(tail -n 1 <<< "$_arp_runs"))"; fi
}
argv_of()   { cat "$1/.runner-argv.log" 2>/dev/null; }
assert_argv_has()   { if grep -qF -- "$2" "$1/.runner-argv.log" 2>/dev/null; then ok "$3"; else bad "$3 (argv lacks '$2'; argv: $(argv_of "$1" | tr '\n' '|'))"; fi; }
assert_argv_lacks() { if grep -qF -- "$2" "$1/.runner-argv.log" 2>/dev/null; then bad "$3 (argv has '$2'; argv: $(argv_of "$1" | tr '\n' '|'))"; else ok "$3"; fi; }

# incident_tree PROJ — tracked passing test + gitignored tmp/ holding a broken
# __init__.py and a test module beneath it (the 2026-10-14 shape).
incident_tree() {
  local p="$1"
  mkdir -p "$p/tests" "$p/tmp/fixture/tests" || { echo "FAIL fixture setup: mkdir incident tree in $p"; exit 1; }
  printf 'tmp/\n.claude/\n.venv/\n.pytest_cache/\n__pycache__/\n' > "$p/.gitignore"
  printf 'def test_ok():\n    assert True\n' > "$p/tests/test_ok.py"
  printf '// bench fixture\n' > "$p/tmp/fixture/tests/__init__.py"
  printf 'def test_x():\n    pass\n' > "$p/tmp/fixture/tests/test_x.py"
  git -C "$p" add .gitignore tests/test_ok.py || { echo "FAIL fixture setup: git add in $p"; exit 1; }
}

GIT_ID=(-c user.email=probe@example.invalid -c user.name=probe)

if [ "$HAVE_PYTEST" = 1 ]; then
# ----------------------------------------------------------------------------
# [1] incident shape → allows.
# ----------------------------------------------------------------------------
clear_state
new_project P r1 git
incident_tree "$P"
real_python "$P"
if (cd "$P" && "$REAL_PY" -m pytest -q --tb=no -p no:cacheprovider >/dev/null 2>&1); then
  bad "[1] fixture shape: bare pytest should error on the gitignored tree"
else ok "[1] fixture shape: bare pytest errors on the gitignored tree"; fi
run_hook "$P" r1
assert_ran_pytest "$P" "[1] the gate ran pytest (not the unittest fallback)"
assert_allows "[1] gitignored tree with collection errors does not block the stop"
if grep -qF 'Tests passed' "$P/.claude/hooks/logs/test-gate.log" 2>/dev/null; then ok "[1] the tracked test ran and passed (not an empty run)"
else bad "[1] log shows no 'Tests passed'"; fi

# ----------------------------------------------------------------------------
# [2] failing tracked test → blocks, named.
# ----------------------------------------------------------------------------
clear_state
new_project P r2 git
incident_tree "$P"
real_python "$P"
printf 'def test_tracked_fail():\n    assert 0\n' > "$P/tests/test_fail.py"
git -C "$P" add tests/test_fail.py || { echo "FAIL fixture setup: git add r2"; exit 1; }
run_hook "$P" r2
assert_ran_pytest "$P" "[2] the gate ran pytest"
assert_blocks_on "test_tracked_fail" "[2] a failing tracked test still blocks"

# ----------------------------------------------------------------------------
# [3] failing untracked, NOT ignored test → blocks, named.
# ----------------------------------------------------------------------------
clear_state
new_project P r3 git
incident_tree "$P"
real_python "$P"
printf 'def test_new_untracked():\n    assert 0\n' > "$P/tests/test_new.py"
run_hook "$P" r3
assert_ran_pytest "$P" "[3] the gate ran pytest"
assert_blocks_on "test_new_untracked" "[3] a new untracked, unignored failing test is still collected"

# ----------------------------------------------------------------------------
# [4] failing test force-added under the ignored dir → blocks, named.
# ----------------------------------------------------------------------------
clear_state
new_project P r4 git
incident_tree "$P"
real_python "$P"
printf 'def test_forced_in():\n    assert 0\n' > "$P/tmp/test_forced.py"
git -C "$P" add -f tmp/test_forced.py || { echo "FAIL fixture setup: git add -f r4"; exit 1; }
run_hook "$P" r4
assert_ran_pytest "$P" "[4] the gate ran pytest"
assert_blocks_on "test_forced_in" "[4] a tracked failing test under an ignored dir is still collected"

# ----------------------------------------------------------------------------
# [5] ignored directory symlink → skipped.
# ----------------------------------------------------------------------------
clear_state
new_project P r5 git
incident_tree "$P"
real_python "$P"
mkdir -p "$TMP/r5-outside/tests" || { echo "FAIL fixture setup: mkdir r5-outside"; exit 1; }
printf 'def test_y():\n    pass\n' > "$TMP/r5-outside/tests/test_y.py"
printf '// broken\n' > "$TMP/r5-outside/tests/__init__.py"
ln -s "$TMP/r5-outside" "$P/alias" || { echo "FAIL fixture setup: ln -s r5"; exit 1; }
printf 'alias\n' >> "$P/.gitignore"
git -C "$P" add .gitignore || { echo "FAIL fixture setup: git add r5"; exit 1; }
_r5_list=$(git -C "$P" ls-files --others --ignored --exclude-standard --directory)
if grep -qx 'alias' <<< "$_r5_list"; then ok "[5] fixture shape: git lists the symlink as 'alias' (no slash)"
else bad "[5] fixture shape: git does not list the symlink as 'alias' ($(tr '\n' ' ' <<< "$_r5_list"))"; fi
run_hook "$P" r5
assert_ran_pytest "$P" "[5] the gate ran pytest"
assert_allows "[5] an ignored directory symlink is not collected"
clear_state
mkdir -p "$TMP/r5b-real" || { echo "FAIL fixture setup: mkdir r5b-real"; exit 1; }
printf 'def test_link_fail():\n    assert 0\n' > "$TMP/r5b-real/test_link.py"
ln -s "$TMP/r5b-real" "$P/linked" || { echo "FAIL fixture setup: ln -s r5b"; exit 1; }
git -C "$P" add linked || { echo "FAIL fixture setup: git add r5b"; exit 1; }
rm -rf "$P/.pytest_cache"
run_hook "$P" r5b
assert_blocks_on "test_link_fail" "[5b] a failing test through a tracked symlink still blocks"

# ----------------------------------------------------------------------------
# [6] tracked conftest collecting *.case: ignored broken case skipped, tracked
#     failing case blocks.
# ----------------------------------------------------------------------------
clear_state
new_project P r6 git
incident_tree "$P"
real_python "$P"
mkdir -p "$P/cases" "$P/scratch" || { echo "FAIL fixture setup: mkdir r6"; exit 1; }
# Version-agnostic collector: pytest >= 7 passes `file_path` (pathlib), < 7
# only the legacy py.path `path` — a hook naming an argument the running spec
# lacks fails conftest load, and even `pytest --version` then fails.
cat > "$P/conftest.py" <<'PY'
import pathlib
import pytest

def _file(node):
    return pathlib.Path(str(getattr(node, "path", None) or node.fspath))

if int(pytest.__version__.split(".")[0]) >= 7:
    def pytest_collect_file(parent, file_path):
        if file_path.suffix == ".case":
            return CaseFile.from_parent(parent, path=file_path)
else:
    def pytest_collect_file(parent, path):
        if path.ext == ".case":
            return CaseFile.from_parent(parent, fspath=path)

class CaseFile(pytest.File):
    def collect(self):
        yield CaseItem.from_parent(self, name=_file(self).stem)

class CaseItem(pytest.Item):
    def runtest(self):
        assert _file(self).read_text().strip() == "ok", "case " + self.name + " is not ok"
PY
printf 'ok\n' > "$P/cases/good.case"
printf 'broken\n' > "$P/scratch/junk.case"
printf 'scratch/\n' >> "$P/.gitignore"
git -C "$P" add .gitignore conftest.py cases/good.case || { echo "FAIL fixture setup: git add r6"; exit 1; }
run_hook "$P" r6
assert_ran_pytest "$P" "[6] the gate ran pytest"
assert_allows "[6] an ignored non-.py file a tracked collector would read is skipped"
clear_state
printf 'bad\n' > "$P/cases/tracked_bad.case"
git -C "$P" add cases/tracked_bad.case || { echo "FAIL fixture setup: git add r6 bad"; exit 1; }
# The first run left a .pytest_cache. Cleared so the cell keeps testing the
# ignore plugin alone, independent of the cache (which only reorders the sweep
# with --failed-first since 2026-10-14).
rm -rf "$P/.pytest_cache"
run_hook "$P" r6b
assert_blocks_on "tracked_bad" "[6] a tracked failing non-.py case still blocks"

# ----------------------------------------------------------------------------
# [7] nested repository: its ignored scratch skipped, its tracked failure blocks.
# ----------------------------------------------------------------------------
clear_state
new_project P r7 git
incident_tree "$P"
real_python "$P"
mkdir -p "$P/nested/tests" "$P/nested/out" || { echo "FAIL fixture setup: mkdir r7"; exit 1; }
git -C "$P/nested" init -q . || { echo "FAIL fixture setup: git init r7 nested"; exit 1; }
printf 'out/\n' > "$P/nested/.gitignore"
printf 'def test_nested_ok():\n    assert True\n' > "$P/nested/tests/test_nested.py"
printf '// broken\n' > "$P/nested/out/test_gen.py"
git -C "$P/nested" add .gitignore tests/test_nested.py || { echo "FAIL fixture setup: git add r7 nested"; exit 1; }
run_hook "$P" r7
assert_ran_pytest "$P" "[7] the gate ran pytest"
assert_allows "[7] a nested repo's ignored scratch is not collected"
clear_state
printf 'def test_nested_fail():\n    assert 0\n' > "$P/nested/tests/test_nested_fail.py"
git -C "$P/nested" add tests/test_nested_fail.py || { echo "FAIL fixture setup: git add r7 fail"; exit 1; }
# The first run left a .pytest_cache. Cleared so the cell keeps testing the
# ignore plugin alone, independent of the cache (which only reorders the sweep
# with --failed-first since 2026-10-14).
rm -rf "$P/.pytest_cache"
run_hook "$P" r7b
assert_blocks_on "test_nested_fail" "[7] a nested repo's tracked failing test still blocks"
clear_state
new_project P r7c git
incident_tree "$P"
real_python "$P"
mkdir -p "$P/sub/tests" "$P/sub/out" || { echo "FAIL fixture setup: mkdir r7c"; exit 1; }
git -C "$P/sub" init -q . || { echo "FAIL fixture setup: git init r7c sub"; exit 1; }
printf 'out/\n' > "$P/sub/.gitignore"
printf 'def test_sub_ok():\n    assert True\n' > "$P/sub/tests/test_sub.py"
git -C "$P/sub" add .gitignore tests/test_sub.py || { echo "FAIL fixture setup: git add r7c sub"; exit 1; }
git "${GIT_ID[@]}" -C "$P/sub" commit -qm init || { echo "FAIL fixture setup: commit r7c sub"; exit 1; }
git -C "$P" add sub 2>/dev/null || { echo "FAIL fixture setup: git add gitlink r7c"; exit 1; }
printf '// broken\n' > "$P/sub/out/test_gen.py"
_r7c_mode=$(git -C "$P" ls-files -s sub)
if [ "${_r7c_mode%% *}" = "160000" ]; then ok "[7c] fixture shape: sub is a gitlink in the parent index"
else bad "[7c] fixture shape: sub is not a gitlink ($_r7c_mode)"; fi
run_hook "$P" r7c
assert_ran_pytest "$P" "[7c] the gate ran pytest"
assert_allows "[7c] a gitlink repo's ignored scratch is not collected"
clear_state
rm -rf "$P/.pytest_cache"
printf 'def test_sub_fail():\n    assert 0\n' > "$P/sub/tests/test_sub_fail.py"
run_hook "$P" r7d
assert_blocks_on "test_sub_fail" "[7d] a gitlink repo's failing test still blocks"

# ----------------------------------------------------------------------------
# [8] ancestor pytest.ini → plugin inert → behaves as before (blocks).
# ----------------------------------------------------------------------------
clear_state
mkdir -p "$TMP/r8" || { echo "FAIL fixture setup: mkdir r8"; exit 1; }
printf '[pytest]\n' > "$TMP/r8/pytest.ini"
new_project P r8/repo git
incident_tree "$P"
real_python "$P"
run_hook "$P" r8
assert_ran_pytest "$P" "[8] the gate ran pytest"
assert_blocks_on "tmp/fixture" "[8] a config pytest resolves (an ancestor's) keeps its own scope"

# ----------------------------------------------------------------------------
# [9] gitignored tmp/x/pytest.ini is not promoted by discovery.
# ----------------------------------------------------------------------------
clear_state
new_project P r9 git
incident_tree "$P"
real_python "$P"
mkdir -p "$P/tmp/x" || { echo "FAIL fixture setup: mkdir r9"; exit 1; }
printf '[pytest]\n' > "$P/tmp/x/pytest.ini"
printf '// broken\n' > "$P/tmp/x/test_scratch.py"
run_hook "$P" r9
assert_ran_pytest "$P" "[9] the gate ran pytest"
assert_allows "[9] a gitignored subdir config is not anchored on"
if grep -qF 'Subdir pytest config skipped (gitignored): tmp/x/pytest.ini' "$P/.claude/hooks/logs/test-gate.log" 2>/dev/null; then
  ok "[9] log names the skipped config"
else bad "[9] log does not name the skipped config"; fi
clear_state
rm -rf "$P/.pytest_cache"
printf 'def test_r9_fail():\n    assert 0\n' > "$P/tests/test_r9.py"
git -C "$P" add tests/test_r9.py || { echo "FAIL fixture setup: git add r9b"; exit 1; }
run_hook "$P" r9b
assert_blocks_on "test_r9_fail" "[9b] beside a skipped ignored config, a tracked failure still blocks"

# ----------------------------------------------------------------------------
# [17] conftest policy.
# ----------------------------------------------------------------------------
clear_state
new_project P r17a git
incident_tree "$P"
real_python "$P"
printf 'raise RuntimeError("scratch conftest loaded")\n' > "$P/tmp/fixture/conftest.py"
run_hook "$P" r17a
assert_ran_pytest "$P" "[17] the gate ran pytest"
assert_allows "[17] an ignored conftest.py under an ignored dir is never loaded"
clear_state
rm -rf "$P/.pytest_cache"
printf 'def test_r17_fail():\n    assert 0\n' > "$P/tests/test_r17.py"
git -C "$P" add tests/test_r17.py || { echo "FAIL fixture setup: git add r17c"; exit 1; }
run_hook "$P" r17c
assert_blocks_on "test_r17_fail" "[17c] beside an ignored conftest, a tracked failure still blocks"
clear_state
new_project P r17b git
incident_tree "$P"
real_python "$P"
printf 'conftest.py\n' >> "$P/.gitignore"
printf 'raise RuntimeError("root_conftest_loaded")\n' > "$P/conftest.py"
git -C "$P" add .gitignore || { echo "FAIL fixture setup: git add r17b"; exit 1; }
run_hook "$P" r17b
assert_blocks_on "root_conftest_loaded" "[17] residual pinned: an ignored ROOT conftest.py still loads"

# ----------------------------------------------------------------------------
# [18] newline + non-ASCII in an ignored name.
# ----------------------------------------------------------------------------
clear_state
new_project P r18 git
incident_tree "$P"
real_python "$P"
_r18_dir="$P/scr"$'\n'"é"
mkdir -p "$_r18_dir" || { echo "FAIL fixture setup: mkdir r18"; exit 1; }
printf '// broken\n' > "$_r18_dir/test_odd.py"
printf 'scr*/\n' >> "$P/.gitignore"
git -C "$P" add .gitignore || { echo "FAIL fixture setup: git add r18"; exit 1; }
if (cd "$P" && "$REAL_PY" -m pytest -q --tb=no -p no:cacheprovider --ignore=tmp >/dev/null 2>&1); then
  bad "[18] fixture shape: bare pytest should error on the odd-named dir"
else ok "[18] fixture shape: bare pytest errors on the odd-named dir"; fi
run_hook "$P" r18
assert_ran_pytest "$P" "[18] the gate ran pytest"
assert_allows "[18] an ignored name with a newline and non-ASCII is skipped"

# ----------------------------------------------------------------------------
# [19] negated ignore re-includes a test.
# ----------------------------------------------------------------------------
clear_state
new_project P r19 git
incident_tree "$P"
real_python "$P"
mkdir -p "$P/out/keep" "$P/out/junk" || { echo "FAIL fixture setup: mkdir r19"; exit 1; }
printf 'out/*\n!out/keep/\n' >> "$P/.gitignore"
printf 'def test_keep_fail():\n    assert 0\n' > "$P/out/keep/test_keep.py"
printf '// broken\n' > "$P/out/junk/test_junk.py"
git -C "$P" add .gitignore || { echo "FAIL fixture setup: git add r19"; exit 1; }
run_hook "$P" r19
assert_ran_pytest "$P" "[19] the gate ran pytest"
assert_blocks_on "test_keep_fail" "[19] a test re-included by a negated rule still blocks"
if grep -qF 'test_junk' <<< "$HOOK_OUT"; then bad "[19] the ignored sibling out/junk was collected"
else ok "[19] the ignored sibling out/junk was not collected"; fi

# ----------------------------------------------------------------------------
# [20] stale lastfailed naming only ignored paths.
# ----------------------------------------------------------------------------
clear_state
new_project P r20 git
incident_tree "$P"
real_python "$P"
mkdir -p "$P/.pytest_cache/v/cache" || { echo "FAIL fixture setup: mkdir r20 cache"; exit 1; }
printf '{"tmp/fixture/tests/test_x.py": true}\n' > "$P/.pytest_cache/v/cache/lastfailed"
printf 'def test_r20_new_fail():\n    assert 0\n' > "$P/tests/test_r20.py"
git -C "$P" add tests/test_r20.py || { echo "FAIL fixture setup: git add r20"; exit 1; }
run_hook "$P" r20
_r20_runs=$(grep -F 'Running:' "$P/.claude/hooks/logs/test-gate.log" 2>/dev/null)
if grep -qF -- '--failed-first' <<< "$_r20_runs" && ! grep -qF -- '--last-failed' <<< "$_r20_runs"; then
  ok "[20] the cached sweep ran (--failed-first, no --last-failed)"
else bad "[20] the cached sweep did not run as expected (runs: $_r20_runs)"; fi
if grep -qF 'tmp/fixture' <<< "$_r20_runs"; then bad "[20] the stale ignored lastfailed entry was passed as a path"
else ok "[20] the stale ignored lastfailed entry was not selected"; fi
assert_blocks_on "test_r20_new_fail" "[20] stale ignored-only lastfailed: a new tracked failure still blocks"
clear_state
new_project P r20b git
incident_tree "$P"
real_python "$P"
mkdir -p "$P/.pytest_cache/v/cache" || { echo "FAIL fixture setup: mkdir r20b cache"; exit 1; }
printf 'def test_old():\n    assert True\n' > "$P/tests/test_old.py"
printf '{"tests/test_old.py::test_old": true}\n' > "$P/.pytest_cache/v/cache/lastfailed"
printf 'def test_r20b_new_fail():\n    assert 0\n' > "$P/tests/test_r20b.py"
git -C "$P" add tests/test_old.py tests/test_r20b.py || { echo "FAIL fixture setup: git add r20b"; exit 1; }
run_hook "$P" r20b
assert_blocks_on "test_r20b_new_fail" "[20b] mixed cache: the remembered test passes, the new failure still blocks"

# ----------------------------------------------------------------------------
# [21] the plugin alone with git failing: nothing excluded, stderr line.
# ----------------------------------------------------------------------------
new_project P r21 git
incident_tree "$P"
mkdir -p "$TMP/r21-bin" || { echo "FAIL fixture setup: mkdir r21-bin"; exit 1; }
printf '#!/bin/sh\nexit 1\n' > "$TMP/r21-bin/git"; chmod +x "$TMP/r21-bin/git"
_r21_out=$(cd "$P" && env "PATH=$TMP/r21-bin:$PATH" "PYTHONUSERBASE=$REAL_USERBASE" "PYTHONPATH=$PLUGIN_DIR" \
  "$REAL_PY" -m pytest -q --tb=no -p no:cacheprovider -p dhx_test_gate_ignore 2>&1) && _r21_rc=0 || _r21_rc=$?
if [ "$_r21_rc" -ne 0 ] && grep -qF 'error' <<< "$_r21_out"; then ok "[21] git failing: nothing excluded (the scratch errors, rc $_r21_rc)"
else bad "[21] git failing: expected the scratch to error (rc $_r21_rc)"; fi
if grep -qF 'git ignored-path listing failed' <<< "$_r21_out"; then ok "[21] git failing: one stderr line says so"
else bad "[21] git failing: no stderr line ($(tail -n 3 <<< "$_r21_out" | tr '\n' ' '))"; fi

# ----------------------------------------------------------------------------
# [22] the plugin run from a subdirectory.
# ----------------------------------------------------------------------------
new_project P r22 git
mkdir -p "$P/svc/tests" "$P/svc/tmp/fx" || { echo "FAIL fixture setup: mkdir r22"; exit 1; }
printf 'tmp/\n' > "$P/.gitignore"
printf 'def test_svc_ok():\n    assert True\n' > "$P/svc/tests/test_svc.py"
printf '// broken\n' > "$P/svc/tmp/fx/test_bad.py"
printf 'def test_r22_forced():\n    assert 0\n' > "$P/svc/tmp/test_r22.py"
git -C "$P" add .gitignore svc/tests/test_svc.py || { echo "FAIL fixture setup: git add r22"; exit 1; }
git -C "$P" add -f svc/tmp/test_r22.py || { echo "FAIL fixture setup: git add -f r22"; exit 1; }
_r22_out=$(cd "$P/svc" && env "PYTHONUSERBASE=$REAL_USERBASE" "PYTHONPATH=$PLUGIN_DIR" \
  "$REAL_PY" -m pytest -q --tb=no -p no:cacheprovider -p dhx_test_gate_ignore 2>&1) || true
if grep -qF 'test_r22_forced' <<< "$_r22_out" && grep -qF '1 failed, 1 passed' <<< "$_r22_out"; then
  ok "[22] from svc/: the ignored svc/tmp/fx skipped, the force-added descendant collected"
else bad "[22] from svc/: unexpected result ($(tail -n 2 <<< "$_r22_out" | tr '\n' ' '))"; fi
fi

# ----------------------------------------------------------------------------
# [10] outside git → no plugin.
# ----------------------------------------------------------------------------
clear_state
new_project P s10
mkdir -p "$P/tmp/x" || { echo "FAIL fixture setup: mkdir s10"; exit 1; }
stub_python "$P"
run_hook "$P" s10
assert_argv_has   "$P" "-m pytest" "[10] outside git: the ambient pytest branch ran"
assert_argv_lacks "$P" "dhx_test_gate_ignore" "[10] outside git: no plugin"

# ----------------------------------------------------------------------------
# [11] git work tree → plugin + PYTHONPATH.
# ----------------------------------------------------------------------------
clear_state
new_project P s11 git
incident_tree "$P"
stub_python "$P"
run_hook "$P" s11
assert_argv_has "$P" "-p dhx_test_gate_ignore" "[11] git work tree: plugin loaded"
if grep -qF "lib/pytest-plugin" "$P/.runner-pythonpath.log" 2>/dev/null; then ok "[11] plugin dir on PYTHONPATH"
else bad "[11] plugin dir not on PYTHONPATH ($(cat "$P/.runner-pythonpath.log" 2>/dev/null))"; fi

# ----------------------------------------------------------------------------
# [12] root pytest.ini / root tox.ini [pytest] → no plugin.
# ----------------------------------------------------------------------------
clear_state
new_project P s12a git
incident_tree "$P"
printf '[pytest]\n' > "$P/pytest.ini"
stub_python "$P"
run_hook "$P" s12a
assert_argv_has   "$P" "-m pytest" "[12] pytest.ini repo: pytest ran"
assert_argv_lacks "$P" "dhx_test_gate_ignore" "[12] pytest.ini repo: no plugin"
clear_state
new_project P s12b git
incident_tree "$P"
printf '[pytest]\naddopts = -x\n' > "$P/tox.ini"
stub_python "$P"
run_hook "$P" s12b
assert_argv_has   "$P" "-m pytest" "[12] tox.ini repo: pytest ran"
assert_argv_lacks "$P" "dhx_test_gate_ignore" "[12] tox.ini repo: no plugin"

# ----------------------------------------------------------------------------
# [13] file target / directory target → no plugin.
# ----------------------------------------------------------------------------
clear_state
new_project P s13a git
incident_tree "$P"
echo '{"target": "tests/test_ok.py"}' > "$P/.claude/test-gate.json"
stub_python "$P"
run_hook "$P" s13a
assert_argv_has   "$P" "tests/test_ok.py" "[13] file target: target passed"
assert_argv_lacks "$P" "dhx_test_gate_ignore" "[13] file target: no plugin"
clear_state
new_project P s13b git
incident_tree "$P"
echo '{"target": "tests"}' > "$P/.claude/test-gate.json"
stub_python "$P"
run_hook "$P" s13b
assert_argv_has   "$P" "-m pytest" "[13] dir target: pytest ran"
assert_argv_lacks "$P" "dhx_test_gate_ignore" "[13] dir target: no plugin"

# ----------------------------------------------------------------------------
# [14] ambiguous subdir configs + directory target → no plugin.
# ----------------------------------------------------------------------------
clear_state
new_project P s14 git
incident_tree "$P"
mkdir -p "$P/svc" "$P/other" || { echo "FAIL fixture setup: mkdir s14"; exit 1; }
printf '[pytest]\n' > "$P/svc/pytest.ini"
printf '[pytest]\n' > "$P/other/pytest.ini"
git -C "$P" add svc/pytest.ini other/pytest.ini || { echo "FAIL fixture setup: git add s14"; exit 1; }
echo '{"target": "svc"}' > "$P/.claude/test-gate.json"
stub_python "$P"
run_hook "$P" s14
assert_argv_has   "$P" "-m pytest" "[14] ambiguous + dir target: pytest ran"
assert_argv_lacks "$P" "dhx_test_gate_ignore" "[14] ambiguous + dir target: configured run keeps its scope"

# ----------------------------------------------------------------------------
# [15] a cached run (the sweep, --failed-first) carries both gate plugins.
# ----------------------------------------------------------------------------
clear_state
new_project P s15 git
incident_tree "$P"
mkdir -p "$P/.pytest_cache" || { echo "FAIL fixture setup: mkdir s15 cache"; exit 1; }
stub_python "$P"
run_hook "$P" s15
assert_argv_has "$P" "--failed-first" "[15] the cached sweep ran"
_s15_lf=$(grep -F -- "--failed-first" "$P/.runner-argv.log" 2>/dev/null)
if grep -qF -- "-p dhx_test_gate_ignore" <<< "$_s15_lf" && grep -qF -- "-p dhx_test_gate_observer" <<< "$_s15_lf"; then
  ok "[15] the cached sweep carries the ignore and run-record plugins"
else bad "[15] the cached sweep lacks a plugin (argv: $(argv_of "$P" | tr '\n' '|'))"; fi

# ----------------------------------------------------------------------------
# [16] tracked config under an ignored dir → still discovered.
# ----------------------------------------------------------------------------
clear_state
new_project P s16 git
incident_tree "$P"
mkdir -p "$P/tmp/svc" || { echo "FAIL fixture setup: mkdir s16"; exit 1; }
printf '[pytest]\n' > "$P/tmp/svc/pytest.ini"
git -C "$P" add -f tmp/svc/pytest.ini || { echo "FAIL fixture setup: git add -f s16"; exit 1; }
stub_python "$P"
run_hook "$P" s16
if grep -qF 'Subdir pytest config discovered at tmp/svc' "$P/.claude/hooks/logs/test-gate.log" 2>/dev/null; then
  ok "[16] a tracked config under an ignored dir is still discovered"
else bad "[16] tracked config under an ignored dir not discovered"; fi

# ----------------------------------------------------------------------------
# [16b] gitlink repo's own ignored config → skipped by discovery.
# ----------------------------------------------------------------------------
clear_state
new_project P s16b git
incident_tree "$P"
mkdir -p "$P/sub/scratch" || { echo "FAIL fixture setup: mkdir s16b"; exit 1; }
git -C "$P/sub" init -q . || { echo "FAIL fixture setup: git init s16b"; exit 1; }
printf 'scratch/\n' > "$P/sub/.gitignore"
git -C "$P/sub" add .gitignore || { echo "FAIL fixture setup: git add s16b sub"; exit 1; }
git "${GIT_ID[@]}" -C "$P/sub" commit -qm init || { echo "FAIL fixture setup: commit s16b"; exit 1; }
git -C "$P" add sub 2>/dev/null || { echo "FAIL fixture setup: git add gitlink s16b"; exit 1; }
printf '[pytest]\n' > "$P/sub/scratch/pytest.ini"
stub_python "$P"
run_hook "$P" s16b
if grep -qF 'Subdir pytest config skipped (gitignored): sub/scratch/pytest.ini' "$P/.claude/hooks/logs/test-gate.log" 2>/dev/null; then
  ok "[16b] a gitlink repo's ignored config is skipped"
else bad "[16b] gitlink repo's ignored config not skipped ($(grep -F 'Subdir' "$P/.claude/hooks/logs/test-gate.log" 2>/dev/null | tail -n 1))"; fi

# ----------------------------------------------------------------------------
# [16c] fixture repo's tracked config under a parent-ignored dir → skipped.
# ----------------------------------------------------------------------------
clear_state
new_project P s16c git
incident_tree "$P"
mkdir -p "$P/tmp/repo" || { echo "FAIL fixture setup: mkdir s16c"; exit 1; }
git -C "$P/tmp/repo" init -q . || { echo "FAIL fixture setup: git init s16c"; exit 1; }
printf '[pytest]\n' > "$P/tmp/repo/pytest.ini"
git -C "$P/tmp/repo" add pytest.ini || { echo "FAIL fixture setup: git add s16c"; exit 1; }
stub_python "$P"
run_hook "$P" s16c
if grep -qF 'Subdir pytest config skipped (gitignored): tmp/repo/pytest.ini' "$P/.claude/hooks/logs/test-gate.log" 2>/dev/null; then
  ok "[16c] a fixture repo's tracked config under an ignored dir is skipped"
else bad "[16c] fixture repo config not skipped ($(grep -F 'Subdir' "$P/.claude/hooks/logs/test-gate.log" 2>/dev/null | tail -n 1))"; fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
