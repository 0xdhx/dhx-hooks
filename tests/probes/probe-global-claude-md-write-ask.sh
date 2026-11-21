#!/usr/bin/env bash
# probe-global-claude-md-write-ask.sh
#
# Regression probe for dhx/dhx-global-claude-md-write-ask.sh (PreToolUse:Bash).
#
# Invariant: a Bash command that WRITES to the global instructions — the
# canonical ~/repos/dotfiles/claude/CLAUDE.md and every file its @-imports reach
# (today ~/repos/dotfiles/agents/AGENTS.md), through any spelling: the
# ~/.claude/CLAUDE.md, ~/.ccs/instances/*/CLAUDE.md and ~/.codex/AGENTS.md
# symlinks, or a relative form under a cd — gets `permissionDecision:"ask"` on
# stdout at exit 0. A READ of the same paths, and any write to a PROJECT
# CLAUDE.md or AGENTS.md, produces exit 0 with NO stdout. The protected set is
# derived from the @-import closure (fixture-HOME arms) over a hardcoded floor;
# `--audit` derives the pre-filter's extra names (links like ~/.gemini/GEMINI.md)
# and names a closure file or link the static Edit rules miss.
#
# Tooth: the assertion is on the emitted DECISION, not on the hook's
# vocabulary — an inverted predicate (ask-on-read) reds the silent arms and
# a deleted one reds the ask arms (README § "A guard has two layers").
#
# Backs: docs/decisions.md 2026-09-19 dhx-global-claude-md-write-ask row, the
#        2026-10-01 "per-segment rework" section (companion to the
#        `permissions.ask` Edit(path) rules, hooks 29aacddb), and the 2026-10-14
#        dhx_shlex backslash-newline row: the pre-change lexer fails the two
#        continued-line ask cells and passes the control; and the 2026-10-14
#        redirection-`&` row: the pre-change lexer fails the two ask cells whose
#        write target follows `>&2` / `2>&1` and passes both controls.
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
# Re-measured 2026-10-13 after the AGENTS.md / derived-set / derived-names change (102 arms):
#   dead analyzer   .py removed                                59 red / 102
#   inverted        `if command_writes` → `if not`             93 red / 102
#   pre-filter old  static -e list back to CLAUDE.md only      20 red / 102
#   names unread    .sh ignores the derived names file          2 red / 102
#   links unscanned closure_links() finds nothing               2 red / 102
#   no realpath     is_global() never resolves a link           3 red / 102
#   no closure      CLOSURE = set() (floor only)                8 red / 102
#   no floor        FLOOR = (CANON,)                            1 red / 102
#   spans read      code spans not stripped before @-matching   3 red / 102
#   fences read     fenced blocks not skipped                   3 red / 102
#   audit blind     --audit checks no closure file              2 red / 102
#   audit no rules  --audit parses no ~/ Edit rule              2 red / 102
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

# ── 2026-10-14 backslash-newline continuation (dhx_shlex split_segments) ─────
# RED before it: the word after `\⏎` read `\nsed` / `\n~/repos/…`, so a write on a continued
# line, or a cd continued onto its operand, was silent.
_run $'true && \\\nsed -i "2d" ~/.claude/CLAUDE.md';                                   _assert_ask "write on a continued line"
_run $'cd \\\n~/repos/dotfiles && sed -i "s/a/b/" claude/CLAUDE.md';                    _assert_ask "cd continued onto its operand"
_run $'sed -n \'1p\' ~/.claude/CLAUDE.md && \\\n  wc -l ~/.claude/CLAUDE.md';            _assert_silent "reads on continued lines (control)"

# ── 2026-10-14 a redirection's `&` (dhx_shlex split_segments) ─────────────
# RED before it: the lexer split at the `&` of `>&2` / `2>&1`, so a write target after one
# became a phantom command of its own and the write was silent.
_run 'echo x | tee >&2 ~/.claude/CLAUDE.md';                                           _assert_ask "tee target after >&2"
_run 'sed -i "1d" 2>&1 ~/.claude/CLAUDE.md';                                           _assert_ask "sed -i target after 2>&1"
_run 'echo x &>> ~/.claude/CLAUDE.md';                                                 _assert_ask "&>> append (control)"
_run 'cat ~/.claude/CLAUDE.md 2>&1 >&2';                                               _assert_silent "read with 2>&1 >&2 (control)"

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

# ── 2026-10-13: the global AGENTS.md (dotfiles 92abf1c moved the rules there) ──
# Every spelling resolving to ~/repos/dotfiles/agents/AGENTS.md asks; reads of it and
# writes to a PROJECT AGENTS.md stay silent (the widened pre-filter lets every project
# AGENTS.md command reach the analyzer — the 2026-10-01 false-ask class, guarded here).
for T in '~/repos/dotfiles/agents/AGENTS.md' '~/.codex/AGENTS.md'; do
  _run "sed -i 's/a/b/' $T";                                                            _assert_ask "AGENTS: sed -i on $T"
  _run "echo x >> $T";                                                                  _assert_ask "AGENTS: >> redirect onto $T"
  _run "echo x | tee $T";                                                               _assert_ask "AGENTS: tee onto $T"
  _run "python3 -c \"open('${T/#\~/$HOME}','w').write('x')\"";                          _assert_ask "AGENTS: python3 -c open(w) on $T"
  _run "cp /tmp/x $T";                                                                  _assert_ask "AGENTS: cp over $T (dest)"
done
_run "cd ~/repos/dotfiles && sed -i 's/a/b/' agents/AGENTS.md";                         _assert_ask "AGENTS: cd dotfiles + relative agents/AGENTS.md"
_run "cd ~/repos/dotfiles/agents && echo x >> AGENTS.md";                               _assert_ask "AGENTS: cd dotfiles/agents + relative AGENTS.md"
_run "cd ~/.codex && sed -i 's/a/b/' AGENTS.md";                                        _assert_ask "AGENTS: cd ~/.codex + relative AGENTS.md"
_run 'cd ~/repos/dotfiles && git checkout -- agents/AGENTS.md';                         _assert_ask "AGENTS: git checkout -- in dotfiles"
_run 'git -C ~/repos/dotfiles restore agents/AGENTS.md';                                _assert_ask "AGENTS: git -C dotfiles restore"
_run 'cat ~/repos/dotfiles/agents/AGENTS.md';                                           _assert_silent "AGENTS: cat global"
_run 'grep -n Security ~/.codex/AGENTS.md';                                             _assert_silent "AGENTS: grep global via ~/.codex"
_run 'sed -n "1,40p" ~/repos/dotfiles/agents/AGENTS.md';                                _assert_silent "AGENTS: sed -n (read) global"
_run 'cp ~/repos/dotfiles/agents/AGENTS.md /tmp/agents.bak';                            _assert_silent "AGENTS: cp FROM global (source)"
_run "sed -i 's/a/b/' ~/repos/hooks/AGENTS.md";                                         _assert_silent "AGENTS: sed -i on PROJECT ~/repos/hooks/AGENTS.md"
_run "cd ~/repos/hooks && echo x >> AGENTS.md";                                         _assert_silent "AGENTS: cd project + >> onto relative AGENTS.md"
_run $'cat > AGENTS.md <<EOF\nproject\nEOF';                                            _assert_silent "AGENTS: heredoc onto PROJECT AGENTS.md (cwd /tmp)"
_run 'git -C ~/repos/hooks checkout -- AGENTS.md';                                      _assert_silent "AGENTS: git checkout -- of a PROJECT AGENTS.md"

# ── 2026-10-13: the protected set is DERIVED from the @-import closure ───────
# Fixture HOMEs only — never the real dotfiles. The analyzer follows @-imports from
# <HOME>/repos/dotfiles/claude/CLAUDE.md (recursively, relative to the importing file,
# skipping code spans and fenced blocks), unioned with a hardcoded floor.
PY="${HOOK%.sh}.py"
FIXROOT=$(mktemp -d "${TMPDIR:-/tmp}/probe-gcmwa.XXXXXX") || { echo "FAIL fixture setup: mktemp"; exit 1; }
trap 'rm -rf "$FIXROOT"' EXIT
_fix_home() {  # <home>: canon → agents → ~/team (2 hops) → ./sub (3 hops, cycles back)
  local h="$1"
  mkdir -p "$h/repos/dotfiles/claude" "$h/repos/dotfiles/agents" "$h/team/sub" "$h/decoy" "$h/fence" "$h/.codex" "$h/.gemini" || return 1
  printf '@~/repos/dotfiles/agents/AGENTS.md\n\n## Claude Code\n' > "$h/repos/dotfiles/claude/CLAUDE.md" || return 1
  printf '# Rules\nSee `cat @~/decoy/AGENTS.md` for nothing.\n```\n@~/fence/AGENTS.md\n```\n@~/team/AGENTS.md\n' > "$h/repos/dotfiles/agents/AGENTS.md" || return 1
  printf 'team rules\n@./sub/CLAUDE.md\n' > "$h/team/AGENTS.md" || return 1
  printf 'sub rules, cycle: @~/team/AGENTS.md\n' > "$h/team/sub/CLAUDE.md" || return 1
  : > "$h/decoy/AGENTS.md" && : > "$h/fence/AGENTS.md" || return 1
  ln -s ../repos/dotfiles/agents/AGENTS.md "$h/.codex/AGENTS.md" || return 1
  ln -s ../repos/dotfiles/agents/AGENTS.md "$h/.gemini/GEMINI.md" || return 1   # a link under another name
}
FIX="$FIXROOT/home"
_fix_home "$FIX" || { echo "FAIL fixture setup: $FIX"; exit 1; }
_run_h() {  # <home> <cmd>
  local input
  input=$(jq -cn --arg x "$2" '{tool_name:"Bash",cwd:"/tmp",tool_input:{command:$x}}')
  OUT=$(echo "$input" | HOME="$1" bash "$HOOK" 2>&1)
  RC=$?
}
_run_h "$FIX" "sed -i 's/a/b/' ~/team/AGENTS.md";                                       _assert_ask "derive: 2-hop import (~/team/AGENTS.md)"
_run_h "$FIX" 'echo x >> ~/team/sub/CLAUDE.md';                                         _assert_ask "derive: 3-hop relative import (./sub/CLAUDE.md), cycle terminates"
_run_h "$FIX" "cd ~/team && sed -i 's/a/b/' AGENTS.md";                                 _assert_ask "derive: cd + relative onto an imported file"
_run_h "$FIX" "sed -i 's/a/b/' ~/decoy/AGENTS.md";                                      _assert_silent "derive: @path inside a code span is not an import"
_run_h "$FIX" "sed -i 's/a/b/' ~/fence/AGENTS.md";                                      _assert_silent "derive: @path inside a fenced block is not an import"
_run_h "$FIX" 'echo x >> ~/elsewhere/AGENTS.md';                                        _assert_silent "derive: an AGENTS.md nothing imports"
mkdir -p "$FIXROOT/elsewhere" && ln -s "$FIX/repos/dotfiles/agents/AGENTS.md" "$FIXROOT/elsewhere/AGENTS.md" \
  && ln -s "$FIX/repos/dotfiles/agents/AGENTS.md" "$FIXROOT/elsewhere/CLAUDE.md" || { echo "FAIL fixture setup: elsewhere"; exit 1; }
_run_h "$FIX" "sed -i 's/a/b/' $FIXROOT/elsewhere/AGENTS.md";                          _assert_ask "derive: a link named AGENTS.md outside HOME into the set"
_run_h "$FIX" "echo x >> $FIXROOT/elsewhere/CLAUDE.md";                                 _assert_ask "derive: a link named CLAUDE.md outside HOME into the set"
FIX2="$FIXROOT/nocanon"
mkdir -p "$FIX2" || { echo "FAIL fixture setup: $FIX2"; exit 1; }
_run_h "$FIX2" "sed -i 's/a/b/' ~/repos/dotfiles/agents/AGENTS.md";                     _assert_ask "floor: canon unreadable, global AGENTS.md still asks"
_run_h "$FIX2" 'echo x >> ~/.codex/AGENTS.md';                                          _assert_ask "floor: canon unreadable, ~/.codex/AGENTS.md still asks"

# ── 2026-10-13: --audit — derives the pre-filter's extra names, checks the Edit rules ──
# --audit writes <HOME>/.cache/dhx/hooks/global-instructions-names (basenames of closure
# files and of links into the closure under ~/.*/ and ~/.ccs/instances/*/ that the static
# CLAUDE.md|AGENTS.md pre-filter would drop), and names a closure file or found link with
# no Edit ask rule, or a name it could not write. Silent when covered. Two live callers since
# 2026-11-21: the session-start child runs `--audit --quiet` (the names file only), and the
# hourly posture timer runs `--audit` and sends the lines to the hub.
_settings() {  # <file> <rule>... → permissions.ask
  jq -n '{permissions:{ask:$ARGS.positional}}' --args "${@:2}" > "$1"
}
_audit() {  # <home> <settings>
  OUT=$(HOME="$1" python3 -B "$PY" --audit --settings "$2" < /dev/null 2>&1)
  RC=$?
}
_assert_names() {  # <name> <needle>
  if [[ "$RC" == "0" ]] && grep -qF -- "$2" <<<"$OUT"; then
    echo "OK   names  $1"; PASSED=$((PASSED + 1))
  else
    echo "FAIL names  $1 — expected rc 0 + output naming '$2', got rc=$RC"
    echo "     output: $OUT"
    FAILED=$((FAILED + 1))
  fi
}
FULL=(
  'Edit(~/repos/dotfiles/claude/CLAUDE.md)' 'Edit(~/.claude/CLAUDE.md)' 'Edit(~/.ccs/instances/*/CLAUDE.md)'
  'Edit(~/repos/dotfiles/agents/AGENTS.md)' 'Edit(~/.codex/AGENTS.md)' 'Edit(~/team/AGENTS.md)' 'Edit(~/team/sub/CLAUDE.md)'
  'Edit(~/.gemini/GEMINI.md)'
)
_settings "$FIXROOT/full.json" "${FULL[@]}"
_audit "$FIX" "$FIXROOT/full.json";                                                     _assert_silent "audit: every closure file and link covered"
_settings "$FIXROOT/minus-sub.json" "${FULL[@]:0:6}" "${FULL[@]:7}"
_audit "$FIX" "$FIXROOT/minus-sub.json";                                                _assert_names "audit: imported file without an Edit rule" "team/sub/CLAUDE.md"
_settings "$FIXROOT/minus-codex.json" "${FULL[@]:0:4}" "${FULL[@]:5}"
_audit "$FIX" "$FIXROOT/minus-codex.json";                                              _assert_names "audit: link to a closure file without an Edit rule" ".codex/AGENTS.md"
FIX3="$FIXROOT/prefilter"
_fix_home "$FIX3" && printf 'team rules\n@./STYLE.md\n' > "$FIX3/team/AGENTS.md" && : > "$FIX3/team/STYLE.md" \
  || { echo "FAIL fixture setup: $FIX3"; exit 1; }
_settings "$FIXROOT/full-style.json" "${FULL[@]}" 'Edit(~/team/STYLE.md)'
_audit "$FIX3" "$FIXROOT/full-style.json";                                              _assert_silent "audit: STYLE.md import covered once its name is derived"
_run_h "$FIX3" "sed -i 's/a/b/' ~/team/STYLE.md";                                       _assert_ask "derived name: write to an imported STYLE.md asks after --audit"
_audit "$FIX" "$FIXROOT/full.json"
_run_h "$FIX" 'echo x >> ~/.gemini/GEMINI.md';                                          _assert_ask "derived name: link ~/.gemini/GEMINI.md into the set asks after --audit"
_run_h "$FIX" 'cat ~/.gemini/GEMINI.md';                                                _assert_silent "derived name: a read through the link stays silent"
FIX5="$FIXROOT/nocache"
_fix_home "$FIX5" && printf 'team rules\n@./STYLE.md\n' > "$FIX5/team/AGENTS.md" && : > "$FIX5/team/STYLE.md" && : > "$FIX5/.cache" \
  || { echo "FAIL fixture setup: $FIX5"; exit 1; }
_audit "$FIX5" "$FIXROOT/full-style.json";                                              _assert_names "audit: a derived name it cannot write is named" "pre-filter drops STYLE.md"
# --quiet (the session-start call): the same derivation and file write, nothing printed, rc 0. The
# names file is removed first so the write is observed, not inherited from the arms above.
_audit "$FIX3" "$FIXROOT/full.json";                                                    _assert_names "audit --quiet CONTROL: the same call without --quiet names the gap" "team/STYLE.md"
rm -f "$FIX3/.cache/dhx/hooks/global-instructions-names"
OUT=$(HOME="$FIX3" python3 -B "$PY" --audit --quiet --settings "$FIXROOT/full.json" < /dev/null 2>&1); RC=$?
_assert_silent "audit --quiet: a coverage gap prints nothing (session start no longer alarms)"
if grep -qx 'STYLE.md' "$FIX3/.cache/dhx/hooks/global-instructions-names" 2>/dev/null; then
  echo "OK   names  audit --quiet: still writes the pre-filter names file (STYLE.md derived)"; PASSED=$((PASSED + 1))
else
  echo "FAIL names  audit --quiet: still writes the pre-filter names file — STYLE.md missing"; FAILED=$((FAILED + 1))
fi

# ── stdin robustness → SILENT exit 0 ──────────────────────────────────────
OUT=$(printf '' | bash "$HOOK" 2>&1); RC=$?;                                            _assert_silent "empty stdin"
OUT=$(echo 'not json' | bash "$HOOK" 2>&1); RC=$?;                                      _assert_silent "non-JSON stdin"
OUT=$(echo '{"tool_name":"Edit","tool_input":{"file_path":"/home/dhx/repos/dotfiles/claude/CLAUDE.md"}}' | bash "$HOOK" 2>&1); RC=$?
                                                                                        _assert_silent "non-Bash tool_name (fail open)"

echo ""
echo "$PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]]
