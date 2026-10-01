#!/usr/bin/env bash
# probe-global-claude-md-write-ask.sh
#
# Regression probe for dhx/dhx-global-claude-md-write-ask.sh (PreToolUse:Bash).
#
# Invariant: a Bash command that WRITES to the global CLAUDE.md through any
# of its three spellings — canonical ~/repos/dotfiles/claude/CLAUDE.md, the
# ~/.claude/CLAUDE.md symlink, a ~/.ccs/instances/*/CLAUDE.md symlink — or the
# relative `claude/CLAUDE.md` form paired with a `dotfiles` mention, gets
# `permissionDecision:"ask"` on stdout at exit 0. A READ of the same paths,
# and any write to a PROJECT CLAUDE.md, produces exit 0 with NO stdout.
#
# Tooth: the assertion is on the emitted DECISION, not on the hook's
# vocabulary — an inverted predicate (ask-on-read) reds the silent arms and
# a deleted one reds the ask arms (README § "A guard has two layers").
#
# Backs: docs/decisions.md 2026-09-19 dhx-global-claude-md-write-ask row, and the
#        2026-10-01 "per-segment rework" section
#        (companion to the `permissions.ask` Edit(path) rules, hooks 29aacddb).
# Companion: probe-git-destructive-guard.sh (same harness shape; orthogonal
#        surface).
#
# Run: bash tests/probes/probe-global-claude-md-write-ask.sh
#
# Negative controls (measured 2026-09-19, via PROBE_HOOK_OVERRIDE=<mutant>):
#   inversion  `is_write || exit 0` → `is_write && exit 0`   26 red / 33
#              (every ASK arm + every global-path READ arm; tokens intact)
#   deletion   `is_global_path || exit 0` removed              3 red / 33
#              (exactly the three PROJECT-CLAUDE.md silent arms)
#   dead harness  hook replaced by `exit 0`                   15 red / 33
#              (every ASK arm — the silent arms alone would not see it)
# Re-measured 2026-10-01 after the per-segment rework (48 arms; mutants are
# copies of the .sh + .py + dhx_shlex.py pair):
#   dead analyzer   .py removed                               22 red / 48
#   whole-text      every segment counts as a write           19 red / 48
#   git flags       git_writes_worktree() always True          5 red / 48
# Re-measured 2026-10-01 after Python write-target resolution (61 arms):
#   resolver dead   dhx_pywrites never parses (text fallback)   7 red / 61
#   never global    resolved write targets never count          6 red / 61
#   unknown silent  unresolved targets never ask                1 red / 61
#   no shell-out    shell-outs not re-analyzed                  2 red / 61
#
# SAFE_FOR_LIVE: yes   (hook subshell with synthetic stdin; the hook never
#                       executes the command it inspects.)

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="${PROBE_HOOK_OVERRIDE:-$REPO/dhx/dhx-global-claude-md-write-ask.sh}"

if [[ ! -x "$HOOK" ]]; then
  echo "FAIL hook not found or not executable: $HOOK"
  exit 1
fi

PASSED=0
FAILED=0

_run() {
  local cmd="$1" input
  input=$(jq -cn --arg x "$cmd" '{tool_name:"Bash",cwd:"/tmp",tool_input:{command:$x}}')
  OUT=$(echo "$input" | bash "$HOOK" 2>&1)
  RC=$?
}

_assert_ask() {
  local name="$1"
  if [[ "$RC" == "0" ]] && jq -e '.hookSpecificOutput.permissionDecision == "ask" and .hookSpecificOutput.hookEventName == "PreToolUse"' <<<"$OUT" >/dev/null 2>&1; then
    echo "OK   ask    $name"; PASSED=$((PASSED + 1))
  else
    echo "FAIL ask    $name — expected exit 0 + permissionDecision:ask, got rc=$RC"
    echo "     output: $OUT"
    FAILED=$((FAILED + 1))
  fi
}

_assert_silent() {
  local name="$1"
  if [[ "$RC" == "0" ]] && [[ -z "$OUT" ]]; then
    echo "OK   silent $name"; PASSED=$((PASSED + 1))
  else
    echo "FAIL silent $name — expected exit 0 + no output, got rc=$RC"
    echo "     output: $OUT"
    FAILED=$((FAILED + 1))
  fi
}

# ── writes → ASK ──────────────────────────────────────────────────────────
_run 'sed -i "2d" ~/repos/dotfiles/claude/CLAUDE.md';                                  _assert_ask "sed -i on canonical (~)"
_run 'sed -i "2{/probe/d}" /home/dhx/repos/dotfiles/claude/CLAUDE.md';                 _assert_ask "sed -i on canonical (/home/<u>)"
_run 'cd ~/repos/dotfiles && sed -i "s/a/b/" claude/CLAUDE.md && git status';          _assert_ask "cd dotfiles + relative claude/CLAUDE.md"
_run $'cat >> ~/.claude/CLAUDE.md <<EOF\n- new rule\nEOF';                              _assert_ask "heredoc append onto ~/.claude symlink"
_run $'cat > "$HOME/.ccs/instances/a/CLAUDE.md" <<\'EOF\'\nx\nEOF';                     _assert_ask "heredoc overwrite onto \$HOME/.ccs instance symlink"
_run 'echo x | tee -a ~/.claude/CLAUDE.md';                                             _assert_ask "tee -a"
_run 'cp /tmp/x ~/repos/dotfiles/claude/CLAUDE.md';                                     _assert_ask "cp over canonical (dest)"
_run 'cd /tmp && mv x ~/.claude/CLAUDE.md';                                             _assert_ask "mv onto symlink (dest, 2nd segment)"
_run 'git -C ~/repos/dotfiles checkout -- claude/CLAUDE.md';                            _assert_ask "git -C checkout --"
_run 'cd ~/repos/dotfiles && git restore claude/CLAUDE.md';                             _assert_ask "git restore after cd"
_run $'python3 - ~/repos/dotfiles/claude/CLAUDE.md <<EOF\nopen(sys.argv[1],"w")\nEOF';  _assert_ask "python3 interpreter with path arg"
_run 'perl -pi -e "s/a/b/" ~/.claude/CLAUDE.md';                                        _assert_ask "perl -pi"
_run 'sed --in-place "s/a/b/" ~/repos/dotfiles/claude/CLAUDE.md';                       _assert_ask "sed --in-place"
_run 'f=~/repos/dotfiles/claude/CLAUDE.md; sed -i "1d" "$f"';                           _assert_ask "same-command variable indirection"
_run 'rm ~/.ccs/instances/b/CLAUDE.md';                                                 _assert_ask "rm of an instance symlink"

# ── reads and project files → SILENT ──────────────────────────────────────
_run 'cat ~/repos/dotfiles/claude/CLAUDE.md';                                           _assert_silent "cat canonical"
_run 'sed -n "1,60p" ~/repos/dotfiles/claude/CLAUDE.md';                                _assert_silent "sed -n (read) canonical"
_run 'grep -n Security ~/.claude/CLAUDE.md 2>/dev/null';                                _assert_silent "grep with 2>/dev/null"
_run 'head -3 ~/.ccs/instances/a/CLAUDE.md >/dev/null 2>&1';                            _assert_silent "head with >/dev/null 2>&1"
_run 'git -C ~/repos/dotfiles diff -- claude/CLAUDE.md';                                _assert_silent "git diff"
_run 'git -C ~/repos/dotfiles log -3 -- claude/CLAUDE.md';                              _assert_silent "git log"
_run 'readlink -f ~/.claude/CLAUDE.md';                                                 _assert_silent "readlink"
_run 'sed -i "s/a/b/" ./CLAUDE.md';                                                     _assert_silent "sed -i on PROJECT ./CLAUDE.md"
_run 'sed -i "s/a/b/" .claude/CLAUDE.md';                                               _assert_silent "sed -i on PROJECT .claude/CLAUDE.md (not home-anchored)"
_run $'cat > CLAUDE.md <<EOF\nproject\nEOF';                                            _assert_silent "heredoc onto PROJECT CLAUDE.md"
_run 'ls -la ~/.claude/CLAUDE.md';                                                      _assert_silent "ls -la"
_run 'cp ~/.claude/CLAUDE.md /tmp/bak';                                                 _assert_silent "cp FROM global (source, not dest)"
_run 'cp ~/repos/dotfiles/claude/CLAUDE.md ~/repos/dotfiles/claude/CLAUDE.md.bak';      _assert_silent "cp to a .bak sibling (dest is not CLAUDE.md)"
_run 'wc -l ~/repos/dotfiles/claude/CLAUDE.md';                                         _assert_silent "wc -l"
_run 'ls';                                                                              _assert_silent "unrelated command"

# ── 2026-10-01 per-segment rework: census false positives (silent) ──────────
_run $'python3 - <<\'PY\'\nprint(open("/home/dhx/.ccs/instances/d/CLAUDE.md").read()[:10])\nPY'; _assert_silent "interpreter heredoc that only READS the global file"
_run "python3 analyze.py out.json --needle 'claudeMd=Contents of /home/dhx/.ccs/instances/d/CLAUDE.md' > /tmp/analysis.md"; _assert_silent "global path inside a quoted argument string"
_run 'cp ~/repos/dotfiles/claude/CLAUDE.md /tmp/a/global-CLAUDE.md && python3 /tmp/rw.py /tmp'; _assert_silent "cp FROM global into a *-CLAUDE.md copy, then a script on the copy"
_run 'cd ~/repos/dotfiles; F=claude/CLAUDE.md; (cd /tmp && patch -s g.after < ~/p/02-global-CLAUDE.md.patch)'; _assert_silent "patch applied to a temp copy"
_run $'dhx-commit -C ~/repos/dotfiles -- claude/CLAUDE.md <<\'EOF\'\nfix: python3 node rm tee patch\nEOF'; _assert_silent "commit whose message body names write verbs"
_run 'git -C ~/repos/dotfiles apply --check ~/p/02-global-CLAUDE.md.patch'; _assert_silent "git apply --check (dry run) in dotfiles"
_run 'git -C ~/repos/dotfiles restore --staged claude/CLAUDE.md';      _assert_silent "git restore --staged (index only)"
_run 'git -C ~/repos/dotfiles reset -- claude/CLAUDE.md';              _assert_silent "git reset without --hard (index only)"

# ── 2026-10-01: census false negatives and adversarial-review shapes (ask) ──
_run 'sed -i "s/a/b/" "$CLAUDE_CONFIG_DIR/CLAUDE.md"';                  _assert_ask "\$CLAUDE_CONFIG_DIR spelling"
_run 'cd ~/.claude && sed -i "s/a/b/" CLAUDE.md';                       _assert_ask "cd ~/.claude + relative CLAUDE.md"
_run 'p=$(readlink -f ~/.claude/CLAUDE.md); sed -i "s/a/b/" "$p"';      _assert_ask "variable from a substitution naming the file"
_run "python3 -c \"import subprocess; subprocess.run(['sed','-i','s/a/b/','/home/dhx/.claude/CLAUDE.md'])\""; _assert_ask "interpreter -c shelling out to sed -i"
_run "bash -c 'echo x >> ~/.claude/CLAUDE.md'";                         _assert_ask "bash -c redirect (recursive)"
_run 'cd ~/repos/dotfiles && git reset --hard && wc -l claude/CLAUDE.md'; _assert_ask "git reset --hard in dotfiles"
_run $'python3 - <<\'PY\'\nopen("/home/dhx/.claude/CLAUDE.md","a").write("x")\nPY'; _assert_ask "interpreter heredoc that WRITES the global file"

# ── 2026-10-01 Python write-target resolution (dhx_pywrites.py) ─────────────
# A Python inline script writes the global file only when a write's TARGET resolves
# to it; the path quoted as data next to a write of another file stays silent.
_py() { _run "python3 - <<'PY'"$'\n'"$1"$'\n'"PY"; }
_py "$(cat <<'X'
p = 'hook.sh'
s = open(p).read()
s = s.replace('x', '# resolves to ~/repos/dotfiles/claude/CLAUDE.md')
open(p, 'w').write(s)
X
)"; _assert_silent "py: global path in text written to ANOTHER file (live FP 2026-10-01)"
_py "$(cat <<'X'
import json, os, subprocess
hook = os.path.expanduser('~/repos/hooks/h.sh')
for c in ['sed -i s/a/b/ "$CLAUDE_CONFIG_DIR/CLAUDE.md"']:
    subprocess.run(['bash', hook], input=json.dumps({'c': c}), text=True)
X
)"; _assert_silent "py: write shapes as test DATA, shell-out runs another script (live FP)"
_run "python3 -c \"print('~/.claude/CLAUDE.md'); open('/tmp/x', 'w').write('y')\""; _assert_silent "py -c: prints the path, writes /tmp/x"
_py "$(cat <<'X'
import shutil
shutil.copy('/home/dhx/.claude/CLAUDE.md', '/tmp/g.md')
X
)"; _assert_silent "py: shutil.copy FROM the global file"
_py "$(cat <<'X'
from pathlib import Path
print(Path.home().joinpath('.claude', 'CLAUDE.md').read_text())
X
)"; _assert_silent "py: Path.joinpath read"

_py "$(cat <<'X'
p = '/home/dhx/.claude/CLAUDE.md'
with open(p, mode='w') as f:
    f.write('x')
X
)"; _assert_ask "py: name bound to the path, opened mode='w' on a later line"
_py "$(cat <<'X'
from pathlib import Path
(Path.home() / '.claude' / 'CLAUDE.md').write_text('x')
X
)"; _assert_ask "py: Path.home() / … write_text (no global spelling in the text)"
_py "$(cat <<'X'
import os
open(os.path.join(os.path.expanduser('~'), '.claude', 'CLAUDE.md'), 'a').write('x')
X
)"; _assert_ask "py: os.path.join assembled path opened 'a'"
CLAUDE_CONFIG_DIR="$HOME/.claude" _py "$(cat <<'X'
import os
open(f"{os.environ['CLAUDE_CONFIG_DIR']}/CLAUDE.md", 'w').write('x')
X
)"; _assert_ask "py: f-string over os.environ['CLAUDE_CONFIG_DIR']"
_py "$(cat <<'X'
def w(p):
    open(p, 'w').write('x')
w('/home/dhx/.claude/CLAUDE.md')
X
)"; _assert_ask "py: unresolved write target + global spelling in text (fail toward ask)"
_py "$(cat <<'X'
import os
os.system('echo x >> ~/.claude/CLAUDE.md')
X
)"; _assert_ask "py: os.system shell-out analyzed as a command"
_py "$(cat <<'X'
import shutil
shutil.copy('/tmp/g.md', '/home/dhx/.claude/CLAUDE.md')
X
)"; _assert_ask "py: shutil.copy TO the global file"
_run "python3 -c \"open('/home/dhx/.claude/CLAUDE.md', 'w').write(x\""; _assert_ask "py -c that does not parse falls back to text co-occurrence"

# ── stdin robustness → SILENT exit 0 ──────────────────────────────────────
OUT=$(printf '' | bash "$HOOK" 2>&1); RC=$?;                                            _assert_silent "empty stdin"
OUT=$(echo 'not json' | bash "$HOOK" 2>&1); RC=$?;                                      _assert_silent "non-JSON stdin"
OUT=$(echo '{"tool_name":"Edit","tool_input":{"file_path":"/home/dhx/repos/dotfiles/claude/CLAUDE.md"}}' | bash "$HOOK" 2>&1); RC=$?
                                                                                        _assert_silent "non-Bash tool_name (fail open)"

echo ""
echo "$PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]]
