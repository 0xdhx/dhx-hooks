#!/usr/bin/env bash
# probe-bash-scope-guard.sh
# SUITE_TIMEOUT: 300  (380 cells; the deadline cells each wait out a 2.0 s cut, the guard-deadline seam's floor, and the cost cells re-run pathological inputs: 63.6 s standalone at load ~15 and 142 s at load ~80, 2026-11-07)
# CC-STDERR-EXEMPT: spawns no Claude Code child. The one `claude -p` in this file is the text of cell CD-S154
#   (a corpus shape), handed to the guard on stdin as a command string and never run.
#
# Regression probe for dhx/dhx-bash-scope-guard.sh (+ its .py analyzer),
# PreToolUse:Bash.
#
# Invariant: the hook emits `permissionDecision:"deny"` (exit 0) exactly when
#   A  a recursive rm's target is a loop/positional variable (or one derived from
#      it), a command substitution, or an unassigned unset variable — unless every
#      such variable is written `${VAR:?}`;            [always on]
#   B  a recursive rm's target resolves outside the scratch roots and is not a
#      named artifact inside the repo, or does not resolve — `xargs` / `find -exec`
#      run-time operands excepted (stated residual), and a target at or below the
#      dir a `$(mktemp …)` in the same command made counts as scratch wherever that
#      dir sits (a `..` out of it is judged on its real base, 2026-10-14); a named entry strictly below a
#      configured `scratch_dirs` dir (lexically and by realpath; never the dir itself or a glob) is
#      allowed (2026-11-15, the `SD` cells);  [opt-in config]
#   C  a `git push` lands a path outside `allow_paths` on the protected branch,
#      counting commits the same command creates before the push, inside a
#      wrapper or not;  [opt-in]
# and is silent (exit 0, no stdout) otherwise. The rules hold for a command bash
# runs INSIDE `$( )`, backticks, `bash -c` / `sh -c`, `eval`, a stdin-shell
# heredoc or a case arm in `$( )` exactly as for the bare command (2026-10-09,
# the `inner:` cells); with the extractor missing, the top level is still judged.
# A backslash-newline outside single quotes joins its lines before any rule reads
# the words, as in bash (2026-10-14, the `cont:` cells). The `&` of a redirection
# (`2>&1`, `>&2`, `&>f`) belongs to its simple command and only a lone `&` separates;
# a `$(mktemp …)` whose stdout is redirected away gives no dir (2026-10-14, `fd:` cells).
# The directory a command runs in follows bash's directory state: `cd -` and OLDPWD,
# `pushd` / `popd` / `dirs` and the stack, CDPATH, HOME for a bare `cd`, including the
# values the command itself writes to them; what the pre-change model concluded is
# judged as well (2026-11-07, the `CD-S` cells).
#
# Tooth: assertions are on the emitted DECISION; a cell may also pin the deny
# REASON (extra `_expect` args, each an ERE; `!ERE` must not match), used where
# the reason is the contract — rule A naming a sourced file (2026-10-14). A
# liveness canary must deny before any allow-arm counts, so a dead harness cannot
# pass the silent arms.
#
# Backs: docs/decisions.md 2026-10-01 dhx-bash-scope-guard row, the 2026-10-09
#        Post-Audit Refinements row (inner commands) and the 2026-10-14 rows
#        (rule A names a sourced file; a fresh mktemp dir is scratch wherever it
#        sits; a backslash-newline continuation is removed; a redirection's `&`
#        does not split a command); the 2026-11-07 cd-model row (`CD-S` cells); the 2026-11-15
#        scratch_dirs row (`SD` cells); HP-069.
# Run:   bash tests/probes/probe-bash-scope-guard.sh
#
# Negative controls (2026-11-07): the pre-change guard (b93d1d0d) fails the 141 `CD-S`
# cells labelled FIX or OVER and passes the other 239; with the candidate's cells and the
# pre-change extractor, CD-S146 and CD-S162 fail (they need the extractor's `cdpath` field);
# the guard before each CDPATH value was searched apart (1a0531b7) fails CD-S173..S175 only.
# Negative controls (measured 2026-10-01, via PROBE_HOOK_OVERRIDE=<mutant>): see
# the decisions row — dead harness, rule-A guard-skip removed, rule-C allow-list
# check inverted. 2026-10-09: the pre-fix guard (e135f132) fails every `inner:`
# deny cell (28 red, rule B's and the inner-commit cells included) and passes
# every allow cell. 2026-10-14: the pre-change guard (a07b33f8) fails the three
# cells whose reason must name a sourced file and passes the other 106.
# 2026-10-14 (mktemp dir): see the decisions row for which `mktemp` cells the
# pre-change guard fails and the mutants that red them.
# 2026-10-14 (continuation): the pre-change lexer (e04de092) fails 6 of the 7
# `cont:` cells and passes the single-quote control; a mutant that removes the
# continuation inside single quotes too reds only that control.
# 2026-10-14 (redirection `&`): the pre-change lexer (63f71ba7) fails the 5 `fd:` cells that
# are not controls and passes the 5 controls; per-arm mutants are named in the decisions row.
#
# SAFE_FOR_LIVE: yes   (mktemp fixture repos + a mktemp bare remote; the hook
#                       never executes the command it inspects; fixture git
#                       identity is set with -c, never written to any config.)

set -uo pipefail
# guard_deadline.py logs every cut under ${XDG_STATE_HOME:-$HOME/.local/state}/dhx and refuses a path outside
# $HOME: this probe's cuts stay out of the operator's log (probe-guard-deadline.sh L cells own the log).
export XDG_STATE_HOME=/nonexistent/probe-bash-scope-guard

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="${PROBE_HOOK_OVERRIDE:-$REPO/dhx/dhx-bash-scope-guard.sh}"
[[ -f "$HOOK" ]] || { echo "FAIL hook not found: $HOOK"; exit 1; }
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }

T=$(mktemp -d)
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp"; exit 1; }
trap 'rm -rf "$T"' EXIT
export CLAUDE_JOB_DIR="$T/job"
mkdir -p "$CLAUDE_JOB_DIR/tmp"

G() { git -c user.name=probe -c user.email=probe@example.invalid -c init.defaultBranch=main "$@" >/dev/null 2>&1; }

# ── fixture: bare remote + configured clone ──────────────────────────────────
G init --bare "$T/remote.git"
G clone "$T/remote.git" "$T/repo"
R="$T/repo"
mkdir -p "$R/.claude" "$R/docs" "$R/src" "$R/.planning"
cat > "$R/.claude/bash-scope-guard.json" <<'JSON'
{
  "push_main": {"branch": "main", "allow_paths": ["docs/**", ".planning/**", "**/*.md"]},
  "recursive_rm": {"artifact_names": ["__pycache__", "*.egg-info", "build", ".testmondata*"]}
}
JSON
echo a > "$R/src/a.py"; echo d > "$R/docs/d.md"; echo r > "$R/README.md"
G -C "$R" add -A; G -C "$R" commit -m init; G -C "$R" branch -M main; G -C "$R" push -u origin main
[[ -n "$(git -C "$R" rev-parse -q --verify refs/remotes/origin/main)" ]] || { echo "FAIL fixture setup: remote main"; exit 1; }

# a repo with no config
G clone "$T/remote.git" "$T/bare-repo"
rm -f "$T/bare-repo/.claude/bash-scope-guard.json"
echo x >> "$T/bare-repo/src/a.py"; G -C "$T/bare-repo" commit -am code

PASSED=0; FAILED=0
_run() {  # cwd cmd — the command reaches jq on stdin: an --arg is one argv string, capped at 128 KB
  local input
  input=$(printf '%s' "$2" | jq -cRs --arg d "$1" '{tool_name:"Bash",cwd:$d,tool_input:{command:.}}')
  OUT=$(printf '%s' "$input" | bash "$HOOK" 2>/dev/null); RC=$?
}
_expect() {  # deny|allow label cwd cmd [ERE…] — each ERE must match the deny reason; `!ERE` must not
  _run "$3" "$4"
  _check "$@"
}
_check() {  # judge OUT / RC from the last _run: deny|allow label cwd cmd [ERE…]
  local got=allow miss="" reason pat
  if [[ -n "$OUT" ]]; then
    jq -e '.hookSpecificOutput.permissionDecision == "deny"' <<<"$OUT" >/dev/null 2>&1 && got=deny || got=garbage
  fi
  reason=$(jq -r '.hookSpecificOutput.permissionDecisionReason // ""' <<<"$OUT" 2>/dev/null)
  for pat in "${@:5}"; do
    if [[ "$pat" == '!'* ]]; then
      [[ "$reason" =~ ${pat:1} ]] && miss+=" reason matches /${pat:1}/;"
    else
      [[ "$reason" =~ $pat ]] || miss+=" reason lacks /$pat/;"
    fi
  done
  if [[ "$RC" == 0 && "$got" == "$1" && -z "$miss" ]]; then
    echo "OK   $1  $2"; PASSED=$((PASSED + 1))
  else
    echo "FAIL $1  $2 — got $got rc=$RC${miss} ${OUT:0:300}"; FAILED=$((FAILED + 1))
  fi
}
reset_repo() {
  G -C "$R" reset --hard origin/main; G -C "$R" clean -fdq
}
# A cost cell (2026-10-15, the whole-guard deadline): the verdict, and the CPU the input cost. Once
# an input-caused overrun is refused, a slower extractor still denies, so the verdict alone stops
# catching a cost regression. The guard's deadline helper writes what it measured to DHX_GUARD_TRACE:
# a run that finished reports the whole guard's CPU; a run the 3.5 s wall cut ended (a loaded host)
# reports only a partial count, so the extraction is then measured again by CPU time, unbounded.
# Run-queue wait does not add CPU, but a saturated host still inflates it (shared caches and SMT
# siblings): the 9,100-link cell read 1.009 s against its 1.0 bound at load 128 and reddened the
# hermetic tier for every hooks commit. Each call site's figure is twice the CPU measured 2026-10-15 on
# HEAD f4fde610 + brief 2's C18 at load ~12 (floor 0.5 s), and _expect_cost applies COST_SLACK on top,
# so the bound is three times the calm figure — still a tooth for a 3x cost regression (2026-10-16).
# The 349 KB cell is 1.59 s calm, and HEAD's own lib takes the same 1.4-1.5 s to extract it.
# LOAD FACTOR (2026-11-08, docs/decisions.md row of that date). Three times the calm figure was not
# enough: across the worker's 202 retained attempts four different cells went red seven times, at load1
# 44-185 (the 42,000-subscript cell reads p50 0.25 s, p99 0.56, max 0.81 against its 0.75 bound). CPU
# time is not load-independent on this host, so the bound is also scaled by the runner's load factor
# (tests/probes/lib/load-factor.sh, f = 1 by hand and below load1 16). At f = 1 the tooth is the 3x above;
# under load it widens by f, the cost of keeping a CPU bound in a tier that runs at load 20-60.
COST_SLACK=1.5
# A cut the deadline helper ruled a host stall allows by rule (fail-open, as CC's own timeout does),
# so a cell judging a real input under load passes on that allow — printed with the trace — and
# fails on any other allow: one after a finished run or an input-caused cut is the defect.
_run_traced() {  # cwd cmd — _run with the deadline helper's trace in $T/trace.jsonl
  export DHX_GUARD_TRACE="$T/trace.jsonl"; : > "$DHX_GUARD_TRACE"
  _run "$1" "$2"
  unset DHX_GUARD_TRACE
}
_stall_allowed() {  # label — true (and counted) when the last traced run allowed on a host-stall cut
  local line
  line=$(tail -n 1 "$T/trace.jsonl" 2>/dev/null)
  [[ "$RC" == 0 && -z "$OUT" && "$(jq -r '.outcome // ""' <<<"$line" 2>/dev/null)" == stall ]] || return 1
  echo "OK   deny  $1 (host-stall cut, allowed by rule: $line)"; PASSED=$((PASSED + 1))
}
_expect_judged() {  # label cwd cmd [ERE…] — deny, or allow only on a host-stall cut
  _run_traced "$2" "$3"
  _stall_allowed "$1" || _check deny "$@"
}
_expect_cost() {  # max-cpu-seconds deny|allow label cwd cmd [ERE…]
  local max; max=$(probe_scaled_dec "$(awk -v m="$1" -v k="$COST_SLACK" 'BEGIN { printf "%.2f", m * k }')"); shift
  _run_traced "$3" "$4"
  _stall_allowed "$2" || _check "$@"
  local line out cpu how
  line=$(tail -n 1 "$T/trace.jsonl" 2>/dev/null)
  out=$(jq -r '.outcome // ""' <<<"$line" 2>/dev/null)
  if [[ "$out" == done ]]; then
    cpu=$(jq -r '.cpu' <<<"$line"); how="guard run"
  else
    local TIMEFORMAT='%U %S' t
    t=$( { time node "$REPO/dhx/lib/shell-commands.js" --json <<<"$4" >/dev/null 2>&1; } 2>&1 | tail -n 1)
    cpu=$(awk '{printf "%.3f", $1 + $2}' <<<"$t"); how="extraction re-run after a ${out:-missing} trace"
  fi
  if [[ -n "$cpu" ]] && awk -v c="$cpu" -v m="$max" 'BEGIN { exit !(c <= m) }'; then
    echo "OK   cost  $2 (${cpu} s CPU <= ${max}, f $(probe_lf), $how)"; PASSED=$((PASSED + 1))
  else
    echo "FAIL cost  $2 — ${cpu:-no measure} s CPU > ${max} (f $(probe_lf), $how)"; FAILED=$((FAILED + 1))
  fi
}

# ── liveness canary ──────────────────────────────────────────────────────────
_run /tmp 'rm -rf $ZZ_PROBE_UNSET/x'
if ! jq -e '.hookSpecificOutput.permissionDecision == "deny"' <<<"$OUT" >/dev/null 2>&1; then
  echo "FAIL PROBE ERROR: liveness canary did not deny (dead harness?) rc=$RC out=${OUT:0:120}"; exit 1
fi

# ── A: always on ─────────────────────────────────────────────────────────────
_expect deny  "A loop var"                 /tmp 'M=/tmp/rp; for m in a b; do rm -rf $M/$m; done'
_expect allow "A loop var guarded"         /tmp 'M=/tmp/rp; for m in a b; do rm -rf "${M:?}"/"${m:?}"; done'
_expect deny  "A command substitution"     /tmp 'rm -rf -- "$(cat pathfile)"'
_expect deny  "A backtick substitution"    /tmp 'rm -rf `cat pathfile`'
_expect allow "A literal-assigned var"     /tmp 'S=/tmp/x; rm -rf $S; mkdir -p $S'
_expect allow "A mktemp var + heredoc"     /tmp $'d=$(mktemp -d) && python3 - "$d" <<\'EOF\'\nprint("rm -rf $zz")\nEOF\nrm -rf "$d"'
_expect deny  "A unset var"                /tmp 'rm -rf $ZZ_PROBE_UNSET/foo'
_expect deny  "A positional via function"  /tmp 'mk() { d=$S/$1; rm -rf $d; }; S=/tmp/q; mk a'
_expect deny  "A while-read var"           /tmp 'ls | while read -r f; do rm -rf /tmp/x/$f; done'
_expect allow "A while-read var guarded"   /tmp 'ls | while read -r f; do rm -rf /tmp/x/"${f:?}"; done'
_expect allow "A unset var guarded"        /tmp 'rm -rf "${ZZ_PROBE_UNSET:?}/foo"'
_expect allow "A positional guarded"       /tmp 'mk() { rm -rf /tmp/q/"${1:?}"; }; mk a'
_expect allow "A env var (job dir)"        /tmp 'T=$CLAUDE_JOB_DIR/tmp/p; rm -rf $T 2>/dev/null; mkdir -p $T'
_expect allow "A non-recursive rm"         /tmp 'for f in a b; do rm -f /tmp/q/$f; done'
_expect allow "A rm text in a string"      /tmp 'echo "rm -rf $X"'
_expect deny  "A flag after target"        /tmp 'rm /tmp/$ZZ_PROBE_UNSET -r'
_expect deny  "A --recursive spelling"     /tmp 'rm --recursive --force $ZZ_PROBE_UNSET/y'
# A file the command sources may set the name (2026-10-14, operator fork (c)): still a deny, but the
# reason names the file instead of claiming the name is unset. RED before it: the reason said
# "not set in this command or the environment (each Bash call is a fresh shell)".
SRC_SAYS='sources `/tmp/zz-probe-env\.sh`, which may set it'
_expect deny  "A unset var after \`.\`: reason names the file" /tmp '. /tmp/zz-probe-env.sh; rm -rf "$ZZ_PROBE_UNSET/node_modules"' \
  "$SRC_SAYS" '\$\{ZZ_PROBE_UNSET:\?\}' '!fresh shell'
_expect deny  "A unset var after \`source\`: reason names the file" /tmp 'source /tmp/zz-probe-env.sh && rm -rf $ZZ_PROBE_UNSET/x' \
  "$SRC_SAYS" '!fresh shell'
_expect deny  "A unset var, nothing sourced: reason unchanged" /tmp 'rm -rf $ZZ_PROBE_UNSET/foo' \
  'is not set in this command or the environment \(each Bash call is a fresh shell\)' '!sources'
_expect deny  "A source AFTER the rm: reason unchanged" /tmp 'rm -rf $ZZ_PROBE_UNSET/x; . /tmp/zz-probe-env.sh' \
  'fresh shell' '!sources'
_expect allow "A sourced + guarded"        /tmp '. /tmp/zz-probe-env.sh; rm -rf "${ZZ_PROBE_UNSET:?}/x"'

# inner commands (2026-10-09): the same verdict inside $( ), backticks, bash -c, eval, stdin shells
_expect deny  "A inner: quoted \$( )"      /tmp 'echo "$(rm -rf $ZZ_PROBE_UNSET/x)"'
_expect deny  "A inner: unquoted \$( )"    /tmp 'echo $(rm -rf $ZZ_PROBE_UNSET/x)'
_expect deny  "A inner: assignment \$( )"  /tmp 'y=$(rm -rf $ZZ_PROBE_UNSET/x)'
_expect deny  "A inner: backticks"         /tmp 'echo `rm -rf $ZZ_PROBE_UNSET/x`'
_expect deny  "A inner: bash -c"           /tmp 'bash -c "rm -rf \$ZZ_PROBE_UNSET/x"'
_expect deny  "A inner: sh -c"             /tmp "sh -c 'rm -rf \$ZZ_PROBE_UNSET/x'"
_expect deny  "A inner: eval"              /tmp 'eval "rm -rf \$ZZ_PROBE_UNSET/x"'
_expect deny  "A inner: case arm in \$( )" /tmp 'echo "$(case x in (x) rm -rf $ZZ_PROBE_UNSET/x;; esac)"'
_expect deny  "A inner: loop var in \$( )" /tmp 'echo "$(for d in $(ls); do rm -rf /tmp/$d; done)"'
_expect deny  "A inner: substitution target in bash -c" /tmp "bash -c 'rm -rf \$(cat pathfile)/x'"
_expect deny  "A inner: substitution target in \$( )" /tmp 'echo "$(rm -rf `cat pathfile`)"'
_expect deny  "A inner: substitution target in eval" /tmp "eval 'rm -rf \$(cat pathfile)'"
_expect deny  "A inner: stdin-shell heredoc" /tmp $'bash <<\'EOF\'\nrm -rf $ZZ_PROBE_UNSET/q\nEOF'
_expect deny  "A inner: substitution spliced into a bash -c body" /tmp 'bash -c "rm -rf $(cat pathfile)"'
_expect deny  "A inner: substitution after a single-quoted fragment" /tmp ": \$(rm -rf '/tmp/x'\$(printf y))"
_expect allow "A inner: guarded"           /tmp 'echo "$(rm -rf "${ZZ_PROBE_UNSET:?}"/x)"'
_expect allow "A inner: literal"           /tmp 'echo "$(rm -rf /tmp/x)"'
_expect allow "A inner: body-assigned literal" /tmp "bash -c 'X=/tmp/q; rm -rf \$X'"
_expect allow "A inner: rm text in a commit-message heredoc" /tmp $'git commit -m "$(cat <<\'EOF\'\nrm -rf $X\nEOF\n)"'
_expect allow "A inner: find -exec, no config" /tmp 'find . -name nm -exec rm -rf {} +'
_expect allow "A inner: runtime-built head fails open" /tmp 'eval "$PRE rm -rf $ZZ_PROBE_UNSET/q"'
_expect deny  "A inner: a name reassigned from a positional" /tmp "X=/tmp/q; bash -c 'X=\$1; rm -rf \$X/y' _ a"
_expect deny  "A inner: unset var after a source in bash -c" /tmp "bash -c '. /tmp/zz-probe-env.sh; rm -rf \$ZZ_PROBE_UNSET/x'" \
  "$SRC_SAYS" 'inside `bash -c`' '!fresh shell'
# the extractor is additive: missing, it leaves the top-level verdicts (stated fallback)
OUT_FB=$(jq -cn --arg x 'echo "$(rm -rf $ZZ_PROBE_UNSET/x)"' '{tool_name:"Bash",cwd:"/tmp",tool_input:{command:$x}}' | DHX_SHELL_COMMANDS_CLI=/nonexistent/shell-commands.js bash "$HOOK" 2>/dev/null)
OUT_FB2=$(jq -cn --arg x 'rm -rf $ZZ_PROBE_UNSET/y' '{tool_name:"Bash",cwd:"/tmp",tool_input:{command:$x}}' | DHX_SHELL_COMMANDS_CLI=/nonexistent/shell-commands.js bash "$HOOK" 2>/dev/null)
if [[ -z "$OUT_FB" ]] && jq -e '.hookSpecificOutput.permissionDecision == "deny"' <<<"$OUT_FB2" >/dev/null 2>&1; then
  echo "OK   allow A no extractor: inner rm unseen, top-level rm still denied"; PASSED=$((PASSED + 1))
else
  echo "FAIL A no extractor fallback — inner=${OUT_FB:0:80} top=${OUT_FB2:0:80}"; FAILED=$((FAILED + 1))
fi

# ── B: scratch-only recursive rm (configured repo) ───────────────────────────
_expect allow "B /tmp literal + glob"      "$R" 'rm -rf /tmp/rv-cca /tmp/rv-*'
_expect allow "B job dir"                  "$R" 'rm -rf "$CLAUDE_JOB_DIR/tmp/x"'
_expect allow "B in-repo artifact"         "$R" 'rm -rf build src/__pycache__ pkg.egg-info .testmondata-shm'
_expect deny  "B in-repo source dir"       "$R" 'rm -rf src'
_expect deny  "B home scratch"             "$R" 'rm -rf /home/someone/tmrev-scratch'
_expect deny  "B scratch root itself"      "$R" 'rm -rf /tmp'
_expect deny  "B dotdot escape"            "$R" 'rm -rf /tmp/../etc/x'
_expect deny  "B worktree dir"             "$R" 'rm -rf .claude/worktrees/x'
_expect allow "B cd into scratch, relative" "$R" 'cd /tmp/x && rm -rf sub'
_expect deny  "B cd unresolvable"          "$R" 'cd "$(git rev-parse --show-toplevel)" && rm -rf src'
_expect allow "B mktemp -d var"            "$R" 'D=$(mktemp -d); rm -rf "$D"'
# The mktemp dir operand is dequoted by a GNU option walk (2026-10-13, dhx/dhx_shlex.py
# Env.mktemp_dir). RED before it: a quoted -p kept its quotes and resolved relative to the repo,
# a clustered -dp fell back to $TMPDIR, a quoted operand with a space was cut at the space.
# Since 2026-10-14 the mktemp dir itself is scratch wherever it sits, so these cells step out of it
# (`$D/../x`) to keep asserting where the walk put it.
_expect allow "B mktemp -p quoted job dir" "$R" 'D=$(mktemp -d -p "$CLAUDE_JOB_DIR/tmp"); rm -rf "$D/../x"'
_expect allow "B mktemp --tmpdir= quoted, operand with a space" "$R" 'D=$(mktemp -d --tmpdir="$CLAUDE_JOB_DIR/tmp/a b"); rm -rf "$D/../x"'
_expect deny  "B mktemp -dp clustered into the repo" "$R" 'D=$(mktemp -dp src); rm -rf "$D/../x"'
_expect deny  "B mktemp -p quoted repo dir (control)" "$R" 'D=$(mktemp -d -p "src"); rm -rf "$D/../x"'
_expect allow "B mktemp --tmpdir takes no operand" "$R" 'D=$(mktemp -d --tmpdir src.XXXX); rm -rf "$D/../x"'
# The mktemp dir is where GNU makes it, and is scratch wherever that is (2026-10-14, dhx/dhx_shlex.py
# Env.mktemp_dir / mktemp_body_dir, rule B's marker check). RED before it: a template without
# -p/-t/--tmpdir resolved to $TMPDIR, so a `..` out of a dir made in the repo read as scratch; a fresh
# dir under /dev/shm was denied; an exported TMPDIR earlier in the command was ignored.
_expect deny  "B mktemp bare template in the repo, .. escape" "$R" 'D=$(mktemp -d x.XXXX); rm -rf "$D/../src"' 'inside the repo'
_expect allow "B mktemp bare template in the repo, the dir itself" "$R" 'D=$(mktemp -d x.XXXX); rm -rf "$D"'
_expect allow "B mktemp bare template, below the dir"  "$R" 'D=$(mktemp -d x.XXXX); rm -rf "$D/sub/.."'
_expect deny  "B mktemp absolute template in the repo, .. escape" "$R" "D=\$(mktemp -d $R/x.XXXX); rm -rf \"\$D/../src\"" 'inside the repo'
_expect deny  "B mktemp absolute template, .. .. escape" "$R" 'D=$(mktemp -d /dev/shm/x.XXXX); rm -rf "$D/../../etc"'
_expect allow "B mktemp -p /dev/shm, the dir itself" "$R" 'T=$(mktemp -d -p /dev/shm); rm -rf "$T"'
_expect allow "B mktemp /dev/shm template, the dir itself" "$R" 'T=$(mktemp -d /dev/shm/x.XXXX); rm -rf "$T"'
_expect deny  "B mktemp exported TMPDIR, .. escape" "$R" 'export TMPDIR=/home/someone/t; D=$(mktemp -d); rm -rf "$D/../x"' '/home/someone/t/x'  # mktemp-gate: inspected command text, never run
_expect allow "B mktemp || fallback, the dir itself" "$R" 'D=$(mktemp -d "$CLAUDE_JOB_DIR/tmp/x.XXXX" 2>/dev/null || mktemp -d); rm -rf "$D"'
_expect deny  "B mktemp || fallbacks disagree, .. escape" "$R" 'D=$(mktemp -d /dev/shm/x.XXXX 2>/dev/null || mktemp -d); rm -rf "$D/../x"' 'does not resolve here'
_expect allow "B mktemp || fallbacks agree, .. into a scratch root" "$R" 'D=$(mktemp -d -p "$CLAUDE_JOB_DIR/tmp" 2>/dev/null || { mkdir -p "$CLAUDE_JOB_DIR/tmp"; mktemp -d -p "$CLAUDE_JOB_DIR/tmp"; }); rm -rf "$D/../x"'
_expect allow "B mktemp with no arguments (a file), the file itself" "$R" 'F=$(mktemp); rm -rf "$F"'
_expect allow "B mktemp || true, the dir itself" "$R" 'T=$(mktemp -d /dev/shm/x.XXXX || true); rm -rf "$T"'
_expect deny  "B mktemp || with a non-mktemp fallback" "$R" 'D=$(mktemp -d || echo src); rm -rf "$D"' 'does not resolve'
_expect allow "B inner: mktemp bare template in bash -c" "$R" "bash -c 'd=\$(mktemp -d x.XXXX); rm -rf \"\$d\"'"
_expect deny  "B inner: mktemp bare template .. escape in bash -c" "$R" "bash -c 'd=\$(mktemp -d x.XXXX); rm -rf \"\$d/../src\"'"
_expect allow "B no config, source dir"    "$T/bare-repo" 'rm -rf src'
_expect deny  "B inner: source dir in \$( )" "$R" 'echo "$(rm -rf src)"'
_expect deny  "B inner: source dir in bash -c" "$R" 'bash -c "rm -rf src"'
_expect allow "B inner: scratch in bash -c" "$R" 'bash -c "rm -rf /tmp/rv-x"'
_expect allow "B inner: cd into scratch in \$( )" "$R" 'echo "$(cd /tmp/x && rm -rf sub)"'
_expect allow "B inner: mktemp var in a bash -c trap" "$R" "bash -c 'd=\$(mktemp -d); trap \"rm -rf \\\$d\" EXIT; true'"
_expect deny  "B inner: unresolvable var in bash -c" "$R" "bash -c 'd=\$(pwd); rm -rf \$d'"
# A body `$G` cd head (2026-10-12, dhx/lib/shell-commands.js HEAD READINGS): a reading that changes
# directory keeps the directory this guard computed before, so a quoted target that does not exist
# (bash's cd fails and the rm runs in the repo) never moves the guard to it. Negative control
# 2026-10-12: both cells allowed under a draft that ran a single reading in place.
_expect deny  "B inner: a \$G cd to a missing quoted dir stays in the repo" "$R" "bash -c 'G=cd; \$G \"$R missing\"; rm -rf src'"
_expect deny  "B inner: a \$G pushd to a missing quoted dir stays in the repo" "$R" "bash -c 'G=pushd; \$G \"$R missing\"; rm -rf src'"
_expect deny  "B inner: control — a \$G cd into the repo is judged there" /tmp "bash -c 'G=cd; \$G \"$R\"; rm -rf src'"
# Runtime writes (2026-10-13, dhx/lib/shell-commands.js RUNTIME WRITES): a cd target whose variable
# some unmodelled write reached keeps its literal directory — a first draft added an unknown cd
# reading, which this guard took as its directory, losing rules B and C (fresh-context review,
# finding 1). Both cells pass on the f7ecd54d lib; they pin the regression.
_expect deny  "B inner: a cd target a \${D:=…} reached stays the repo" /tmp "bash -c 'D=$R; : \${D:=/x}; cd \$D; rm -rf src'"
_expect deny  "B inner: … and a nameref" /tmp "bash -c 'D=$R; declare -n Q=D; cd \$D; rm -rf src'"
_expect deny  "B inner: an rm target a read reached is unknown" /tmp "bash -c 'D=/tmp/zz-scratch; read D < f; rm -rf \$D'"
# Codex pass 9: a 9,100-link backward chain before the write took P11's closure ~2 s, past this
# guard's 2 s extractor budget, so the inner rm went unjudged (allow). Linear closure: well inside.
_chain=""; for ((_i = 0; _i < 9100; _i++)); do _chain+="A$_i=\$A$((_i + 1)); "; done
_expect_cost 1.0 deny "inner rm after a 9,100-link backward chain stays judged (extraction inside the budget)" /tmp "bash -c '${_chain}read A9100 <<< x; rm -rf \"\$UNSET_P12\"/sentinel'"
# Codex pass 11: P13 taught the table a wrapped (display-mode) IFS, which dropped the \$R head's
# known reading, so the inner rm went unjudged. A wrapped write is never a table literal.
_expect_cost 0.5 deny "inner rm through a \$R head after a wrapped declare -p IFS=x stays judged" /tmp "bash -c 'R=\"rm -rf \"; time declare -p IFS=x; \$R \"\$UNSET/foo\"'"
# Codex pass 20: P22 removed a let target's nested subscripts once per level (quadratic), so 42,000
# levels in an unreachable branch took ~2.2 s and the later rm went unjudged. One linear scan now.
_nest=""; _close=""; for ((_i = 0; _i < 42000; _i++)); do _nest+="A["; _close+="]"; done
_expect_cost 0.5 deny "inner rm after a let with 42,000 nested subscripts stays judged (linear subscript scan)" /tmp "if false; then let '${_nest}0${_close}=0'; fi; bash -c 'rm -rf \"\$UNSET_P23\"'"
# Codex pass 21: nested readers `eval "$(… eval "$(cat /dev/null)" …)"` — fileReadOnly re-extracted every
# level once per walk of every level above it, exponential in depth (HEAD itself took 8 s at 20 levels;
# brief 1's second walk brought the edge to 12). Its answer is kept per substitution text for the
# top-level extraction: linear.
_nr="cat /dev/null"; for ((_i = 0; _i < 20; _i++)); do _nr="if false; then read F; fi; eval \"\$($_nr)\""; done
_expect_cost 0.5 deny "inner rm after 20 nested eval readers stays judged (memoised file-read check)" /tmp "$_nr; bash -c 'rm -rf \"\$UNSET_P24\"'"
# Pass 29: P31 / P32 walked both readings of an unquoted heredoc at every nesting level (2^depth):
# eight nested heredocs with a backslash run took the extractor past the 2 s budget at ~50 KB and the
# inner rm went unjudged. Inside an unescaped reading a nested heredoc is walked unescaped only.
_hd="bash <<E1"$'\n''rm -rf "$UNSET_P29/"'
for ((_i = 2; _i <= 8; _i++)); do _hd+=$'\n'"bash <<E$_i"; done
_hd+=$'\n'"echo $(printf '%.0s\\' {1..256})x"
for ((_i = 0; _i < 3000; _i++)); do _hd+=$'\n'": line$_i a b c"; done
for ((_i = 8; _i >= 1; _i--)); do _hd+=$'\n'"E$_i"; done
_expect_cost 0.6 deny "inner rm in eight nested heredocs with a backslash run stays judged (polynomial walks)" /tmp "$_hd"
# Codex pass 31: P34's indirectPlain rescanned N's whole value history at every `${!N}` (12,000 x 3,000
# took 3.4 s, past the 2 s budget, and the inner rm went unjudged). Summaries per value list: linear.
_ind="bash -c '"; for ((_i = 0; _i < 12000; _i++)); do _ind+='N=A;'; done
for ((_i = 0; _i < 3000; _i++)); do _ind+=': "${!N}";'; done
_ind+="rm -rf \"\$UNSET_P35/\"'"
_expect_cost 0.9 deny "inner rm after 3,000 indirect uses over 12,000 values stays judged (summarised value lists)" /tmp "$_ind"
# Fresh-context review 9: P33–P35 walked an unescaped reading off every raw nesting level, depth squared
# walks, and a runtime write re-walks the string: eight nested heredocs at 349 KB took 2.1 s, past the
# 2 s budget, so the inner rm went unjudged (HEAD ~0.4 s, P36 ~1 s). Two chains, raw and bash's, never mixed.
_hd='A=$B; G=$F; $G x; read F <<< y'$'\n''bash <<E1'$'\n''rm -rf "$UNSETVAR/"'
for ((_i = 2; _i <= 8; _i++)); do _hd+=$'\n'"bash <<E$_i"; done
_hd+=$'\n'"echo $(printf '%.0s\\' {1..256})x"
for ((_i = 0; _i < 20000; _i++)); do _hd+=$'\n'": line$_i a b c"; done
for ((_i = 8; _i >= 1; _i--)); do _hd+=$'\n'"E$_i"; done
_expect_cost 3.2 deny "inner rm in eight nested heredocs at 349 KB after a runtime write stays judged (linear chains)" /tmp "$_hd"
# Fresh-context review 11: P37 rolled bash's heredoc chain back by marking the whole table, per
# heredoc: 6,000 names and 3,000 heredocs (58 KB) took 2.1 s and the inner rm went unjudged (HEAD and
# P38 ~0.2 s: the chain journals its own assignments).
_mk=""; for ((_i = 0; _i < 6000; _i++)); do _mk+="v$_i=;"; done
for ((_g = 0; _g < 3000; _g += 16)); do _mk+=$'\n''sh'; for ((_i = 0; _i < 16; _i++)); do _mk+=' <<E'; done; for ((_i = 0; _i < 16; _i++)); do _mk+=$'\n''#\\'$'\n''E'; done; done
_mk+=$'\n'"bash -c 'rm -rf \"\$UNSET_P38/\"'"
_expect_cost 0.6 deny "inner rm after 3,000 heredocs over 6,000 names stays judged (journalled rollback)" /tmp "$_mk"
# Fresh-context review 15: the library default walked each spliced value as code per use in bash's
# reading of a quote-fenced body escaping a `$`; 150 values that assign W, used 150 times (2 KB), grew
# the table at every use, the extractor passed the 2 s budget and the eval'd rm went unjudged (HEAD
# ~60 ms: its raw reading never sees the lines). P42 declines the head there, its writes scanned.
_m1=""; for ((_i = 0; _i < 150; _i++)); do _m1+="W='W=1;:'"$'\n'; done
_m1+='bash <<EOF'$'\n'": \\\\'"; for ((_i = 0; _i < 150; _i++)); do _m1+=$'\n''$W'; done
_m1+=$'\n'": \\\\'"$'\n''echo \$X'$'\n''EOF'$'\n'"eval 'rm -rf \"\$UNSET_P42\"/build'"
_expect_cost 0.5 deny "an eval'd rm after 150 uses of 150 self-assigning spliced values stays judged (declined head)" /tmp "$_m1"
_expect allow "B inner: find -exec {} (stated residual)" "$R" 'find . -name build -exec rm -rf {} +'
_expect allow "B inner: xargs (stated residual)" "$R" 'ls | xargs rm -rf'
_expect deny  "B inner: xargs with a literal source dir" "$R" 'echo | xargs rm -rf src'
_expect deny  "B inner: runtime-built body" "$R" 'eval "$PRE rm -rf src"'

# ── C: push to main (configured repo) ────────────────────────────────────────
reset_repo; echo more >> "$R/docs/d.md"; G -C "$R" commit -am docs
_expect allow "C docs-only push"           "$R" 'git fetch -q origin && git push origin main 2>&1 | tail -1'
_expect allow "C docs-only bare push"      "$R" 'git push -q'
reset_repo; echo more >> "$R/README.md"; G -C "$R" commit -am readme
_expect allow "C root *.md"                "$R" 'git push origin main'
reset_repo; echo more >> "$R/src/a.py"; G -C "$R" commit -am code
_expect deny  "C code push"                "$R" 'git push origin main'
_expect deny  "C code bare push"           "$R" 'git push'
_expect deny  "C code HEAD:main"           "$R" 'git push origin HEAD:main'
_expect deny  "C code refs/heads/main"     "$R" 'git push origin HEAD:refs/heads/main'
_expect allow "C dry-run"                  "$R" 'git push --dry-run origin main'
_expect allow "C feature branch"           "$R" 'git push -u origin HEAD:feat'
_expect deny  "C cd from elsewhere"        /tmp "cd $R && git push origin main"
_expect deny  "C git -C from elsewhere"    /tmp "git -C $R push origin main"
_expect deny  "C delete main"              "$R" 'git push origin --delete main'
_expect deny  "C --all"                    "$R" 'git push --all origin'
_expect allow "C no config, code push"     "$T/bare-repo" 'git push origin main'

# same-command commits (the hook runs before them)
reset_repo; echo w >> "$R/src/a.py"
_expect deny  "C predicted: add+commit code" "$R" 'git add src/a.py && git commit -m x && git push origin main'
_expect deny  "C predicted: commit -am"    "$R" 'git commit -am x && git push origin main'
_expect allow "C predicted: docs pathspec, code dirt left alone" "$R" $'echo n >> docs/d.md; dhx-commit -- docs/d.md <<\'EOF\'\nmsg\nEOF\ngit push -q origin main 2>&1 | tail -1'
_expect deny  "C predicted: add -A"        "$R" 'git add -A && git commit -m all && git push origin main'
_expect deny  "C predicted: pathspec from a variable" "$R" $'FILES=$(git diff --name-only); dhx-commit -- $FILES <<\'EOF\'\nm\nEOF\ngit push origin main'
_expect deny  "C predicted: merge local"   "$R" 'git merge feat && git push origin main'
_expect allow "C predicted: rebase upstream (docs)" "$R" 'git fetch -q origin && git rebase origin/main && git commit -m d -- docs/d.md && git push origin main'

# inner pushes (2026-10-09): the bare-push deny above is the control
reset_repo; echo w >> "$R/src/a.py"; echo n >> "$R/docs/d.md"
_expect deny  "C inner: quoted \$( )"      "$R" 'git add src/a.py && git commit -m x && echo "$(git push origin main)"'
_expect deny  "C inner: assignment \$( )"  "$R" 'git add src/a.py && git commit -m x && y=$(git push origin main 2>&1)'
_expect deny  "C inner: bash -c"           "$R" 'git add src/a.py && git commit -m x && bash -c "git push origin main"'
_expect deny  "C inner: eval"              "$R" 'git add src/a.py && git commit -m x && eval "git push origin main"'
_expect deny  "C inner: commit in bash -c, top-level push" "$R" 'bash -c "git add src/a.py && git commit -m x" && git push origin main'
_expect deny  "C inner: commit and push in bash -c" "$R" "bash -c 'git commit -am x && git push origin main'"
_expect deny  "C inner: runtime-built body" "$R" 'bash -c "cd $(git rev-parse --show-toplevel) && git push origin main"'
_expect allow "C inner: docs pathspec, code dirt left alone" "$R" 'git commit -m d -- docs/d.md && echo "$(git push origin main)"'
_expect allow "C inner: feature branch"    "$R" 'git commit -am x && echo "$(git push -u origin HEAD:feat)"'
reset_repo; echo more >> "$R/src/a.py"; G -C "$R" commit -am code
_expect deny  "C inner: committed code, cd from elsewhere" /tmp "echo \"\$(cd $R && git push origin main)\""
_expect allow "C inner: no config"         "$T/bare-repo" 'bash -c "git push origin main"'

# ── backslash-newline continuation (2026-10-14, dhx/dhx_shlex.py split_segments) ──
# Bash removes `\⏎` outside single quotes, double quotes included, before it splits words.
# RED before it: the lexer kept `\⏎` as text, so the word after it read `\nX=…`, `\nrm`,
# `\ngit`, and an assignment, a cd, an rm or a push on a continued line went unseen.
_expect allow "cont: assignment on a continued line (rule A)" /tmp $'true && \\\nX=/tmp/q\nrm -rf "$X"'
_expect deny  "cont: continued cd moves rule B's cwd" "$R" $'cd \\\nsrc && rm -rf sub' '/src/sub'
_expect deny  "cont: rm on a continued line is judged" "$R" $'true && \\\nrm -rf src' 'inside the repo'
_expect allow "cont: removed inside double quotes" "$R" $'rm -rf "bui\\\nld"'
_expect allow "cont: removed mid-word, unquoted" "$R" $'rm -rf bui\\\nld'
_expect deny  "cont: kept inside single quotes (control)" "$R" $'rm -rf \'bui\\\nld\''
reset_repo; echo w >> "$R/src/a.py"
_expect deny  "cont: commit and push on continued lines (rule C)" "$R" $'git commit -am x && \\\n  git push origin main'
# The wrapper's grep pre-filter reads lines; RED before it joined continuations: a flag or a
# `push` continued off its command's line never reached the analyzer.
_expect deny  "cont: rm flag on a continued line reaches the analyzer" "$R" $'rm \\\n  -rf src'
G -C "$R" commit -am code
_expect deny  "cont: push on a continued line reaches the analyzer" "$R" $'git \\\n  push origin main'

# ── a redirection's `&` (2026-10-14, dhx/dhx_shlex.py split_segments, Env.mktemp_body_dir) ──
# `>&`, `<&`, `&>` and `&>>` redirect the same simple command; only a lone `&` backgrounds it.
# RED before it: the lexer split at the redirection's `&`, so a word after `2>&1`, `>&2` or
# `&>f` became a phantom command and an rm target there went unjudged; and a `$(mktemp …)`
# body read no redirection, so one sending stdout away still gave a dir.
_expect deny  "fd: rm target after 2>&1 is judged" "$R" 'rm -rf /tmp/fdx 2>&1 src' 'inside the repo'
_expect deny  "fd: rm target after >&2 is judged" "$R" 'rm -rf /tmp/fdx >&2 src' 'inside the repo'
_expect deny  "fd: rm target after &>/dev/null is judged" "$R" 'rm -rf /tmp/fdx &>/dev/null src' 'inside the repo'
_expect deny  "fd: rm target after an fd swap is judged" "$R" 'rm -rf /tmp/fdx 3>&1 1>&2 2>&3 src' 'inside the repo'
_expect allow "fd: cd with >&2 still moves rule B's cwd (control)" "$R" 'cd /tmp/x >&2 && rm -rf sub'
_expect deny  "fd: a lone & still separates (control)" "$R" 'sleep 1 & rm -rf src' 'inside the repo'
_expect deny  "fd: push with &>/dev/null (control)" "$R" 'git push origin main &>/dev/null'
_expect deny  "fd: mktemp stdout to /dev/null leaves the value empty" "$R" 'D=$(mktemp -d >/dev/null); rm -rf "$D/x"' 'does not resolve'
_expect deny  "fd: mktemp stdout to stderr (control)" "$R" 'D=$(mktemp -d >&2); rm -rf "$D/x"' 'does not resolve'
_expect allow "fd: mktemp 2>&1 keeps the dir (control)" "$R" 'D=$(mktemp -d 2>&1); rm -rf "$D"'

# linked worktree whose checkout lacks the config: falls back to the main worktree's
reset_repo
G -C "$R" worktree add -b old "$T/wt" HEAD~0
rm -f "$T/wt/.claude/bash-scope-guard.json"
echo z >> "$T/wt/src/a.py"; G -C "$T/wt" commit -am wtcode
_expect deny  "C worktree falls back to main config" "$T/wt" 'git push origin old:main'

# ── deadline: the whole-guard deadline (2026-10-15) ─────────────────────────
# decisions.md § "Brief 1's follow-ups ruled … (2026-10-14)" item 2: the analysis is cut 3.5 s
# after the hook's first line (here 2.0 s, DHX_GUARD_DEADLINE_S's floor); a cut the INPUT caused (a
# watched process ran >= 1.5 s on a CPU: an eight-thread busy-looping stub extractor) denies a recursive rm in a
# wrapper in every repo and a wrapped push only where push_main is configured; a cut the HOST
# caused (a sleeping stub) keeps only the denies already found. Stubs, not input size: a size cell
# moves with host load.
_DL="$REPO/tests/fixtures/guard-deadline"
_dl() {  # busy|sleep deny|allow label cwd cmd [ERE…]
  local st="$1"; shift
  DHX_GUARD_DEADLINE_S=2.0,2.6 DHX_SHELL_COMMANDS_CLI="$_DL/stub-$st.js" _expect "$@"
}
_dl busy  deny  "deadline: input-caused cut denies a recursive rm inside bash -c (no config)" "$T/bare-repo" "bash -c 'rm -rf /tmp/dl-x'" 'ran out of time' 'recursive `rm`'
_dl busy  deny  "deadline: input-caused cut denies a recursive rm inside \$( )" /tmp 'echo "$(rm -rf /tmp/dl-y)"' 'ran out of time'
_dl busy  allow "deadline: input-caused cut leaves a top-level literal rm alone (no wrapper, walk finished)" /tmp 'rm -rf /tmp/dl-z'
_dl busy  deny  "deadline: input-caused cut denies a wrapped push where push_main is configured" "$R" "bash -c 'git push origin main'" 'ran out of time' 'push_main'
_dl busy  allow "deadline: input-caused cut leaves a wrapped push alone where push_main is not configured" "$T/bare-repo" "bash -c 'git push origin main'"
_dl sleep allow "deadline: host-stall cut allows a recursive rm inside bash -c (fail-open)" /tmp "bash -c 'rm -rf /tmp/dl-x'"
_dl sleep deny  "deadline: host-stall cut keeps a top-level deny found before it" /tmp 'rm -rf $ZZ_PROBE_UNSET_DL/x; bash -c ":"' 'ZZ_PROBE_UNSET_DL' '!ran out of time'
# The real input (no stub): a self-assigning value spliced by 400 evals took the extractor past the old
# 2 s cut and the inner rm went unjudged (4.4 KB, 2.56 s at f3057f30). Denied whether the analysis
# finishes or the input overruns it; allowed only when the host stalled it (_stall_allowed): at load ~66
# with swap nearly full it was, once, on 2026-10-15.
_ev="W='W=1;:'"; for ((_i = 0; _i < 400; _i++)); do _ev+="; eval \"\$W\""; done
_expect_judged "deadline: an inner rm after 400 self-assigning evals is judged or refused, allowed only on a host stall" /tmp "$_ev; bash -c 'rm -rf \"\$ZZ_PROBE_UNSET_EV\"/x'"

# Brief 2 (2026-10-14): an argument value the outer shell splices into a body is read as code. The rm in a
# pasted value is judged like the same text written into the body (its literal twin, two cells up from
# here in spirit: `bash -c "echo a; rm -rf \"$U\"/x"` denies); FIX fails on the e41408e0 lib. The xargs twin
# pins that a pasted reading keeps the route tag (`xargs`) last, so its verdict equals the literal form's.
_expect deny  "AS-SG1 FIX an rm in a value pasted into bash -c \"…\" is judged (rule A unset var)" /tmp "X='a; rm -rf \"\$ZZ_PROBE_UNSET\"/x'; bash -c \"echo \$X\""
_expect allow "AS-SG2 PIN an inner assignment the inner shell expands stays one echo" /tmp "bash -c 'X=\"a; rm -rf \$ZZ_PROBE_UNSET/x\"; echo \$X'"
_expect allow "AS-SG3 PIN a pasted xargs rm keeps the literal form's verdict (route tag stays last)" /tmp "X='a; echo q | xargs rm -rf'; bash -c \"echo \$X\""
# Pass 2 (Astra, F1.1): a pasted reading's assignments must not leak into the baseline — a kept IFS or a
# substitution-bearing value made a later `eval "$G"` unreadable in the library default, and the rm in G
# went unjudged (HEAD denies). Undone and marked written since C3.
_expect deny  "AS-SG4 PIN a pasted IFS assignment does not hide a later rm" /tmp "G='rm -rf \$ZZ_PROBE_UNSET/x'; X='a; IFS=:'; bash -c \"echo \$X\"; eval \"\$G\""
_expect deny  "AS-SG5 PIN a pasted substitution-bearing assignment does not hide a later rm" /tmp "G='rm -rf \$ZZ_PROBE_UNSET/x'; X='a; G=\$(echo true)'; bash -c \"echo \$X\"; eval \"\$G\""
# Pass 6 (F2.1): a redirect target is an argument occurrence; the pasted reading lists the inner rm.
_expect deny  "AS-SG6 FIX a non-plain value only in a redirect target is pasted (inner rm judged)" /tmp "X='/dev/null; rm -rf \"\$ZZ_PROBE_UNSET\"/x'; bash -c \"echo hi > \$X\""

# ── directory joins (brief 5, 2026-11-05; operator F1/F2): a pasted reading's cd reaches the inner rm ──────
# Bash runs each FIX rm inside the configured repo R. DJ-S1–DJ-S3 FAIL on the pre-change guard + lib.
_SX=$(mktemp -d /tmp/probe-scope-djx.XXXXXX)
[[ -n "$_SX" && -d "$_SX" ]] || { echo "FAIL fixture setup: mktemp -d failed"; exit 1; }
_expect deny  "DJ-S1 FIX a pasted reading's cd into R reaches a later inner rm" "$_SX" "X='a; cd $R'; cd $_SX; eval \"echo \$X\"; bash -c 'rm -rf src'"
_expect deny  "DJ-S2 FIX … inside the same eval" "$_SX" "X='a; cd $R'; cd $_SX; eval \"echo \$X; rm -rf src\""
_expect deny  "DJ-S3 FIX source /dev/stdin runs its cd in this shell" "$_SX" "source /dev/stdin <<<'cd $R'; bash -c 'rm -rf src'"
_expect allow "DJ-S4 PIN a pasted cd into scratch keeps the rm in scratch" "$_SX" "X='a; cd $_SX'; cd $_SX; eval \"echo \$X\"; bash -c 'rm -rf src'"
_expect deny  "DJ-S5 PIN a sourced cd bash may not run keeps R (the last stdin redirect wins; C1 allowed)" "$R" "source /dev/stdin <<<'cd $_SX' <<< ':'; bash -c 'rm -rf src'"
_expect deny  "DJ-S6 PIN a sourced IFS never hides a later eval body's unset rm target (C2 allowed)" /tmp "S='rm -rf \$ZZ_PROBE_UNSET/c2-victim'; source /dev/stdin <<<'return; IFS=x'; eval \"\$S\""
_expect allow "CW-S1 PIN a quoted word holding \$ behind env -C stays as written" "$_SX" "env -C $_SX echo '\$F'"
_expect allow "CW-S2 PIN a quoted word holding \$ as an rm target stays a literal name" "$_SX" "env -C $_SX bash -c 'echo ok' '\$F'"
_expect deny  "CW-S3 PIN the directory word behind env -C reaches the rm (the body's unknown directory denies at HEAD too)" "$_SX" "D=$R; env -C \$D bash -c 'rm -rf src'"
_expect deny  "CW-S5 PIN a reading's records are not charged to the enclosing pasted reading's budget (C12 allowed)" /tmp "S='x; rm -rf \$ZZ_PROBE_UNSET/victim'; bash -c \"echo \$S; $(python3 -I -c "print('env -C /tmp echo \\\\\$X; ' * 220, end='')")\""
_expect allow "CW-S4 PIN a directory word into scratch stays allowed" "$_SX" "D=$_SX; env -C \$D bash -c 'rm -rf src'"
rm -rf "$_SX"


# ── the cd model (2026-11-06, brief 2026-11-05-scope-guard-cd-model-…): previous directory, pushd stack, CDPATH ──
# From an unconfigured scratch dir X, bash runs each FIX rm inside the configured repo R (ground truth:
# reports/2026-11-06-presteer-scope-guard-cd-stack-evidence/ground-truth.out). The CD-S FIX cells FAIL on the
# pre-change guard (b93d1d0d); the PIN cells pass on both; the OVER cell is a stated over-refusal the change adds.
_CX=$(mktemp -d /tmp/probe-scope-cdx.XXXXXX)
[[ -n "$_CX" && -d "$_CX" ]] || { echo "FAIL fixture setup: mktemp -d failed"; exit 1; }
_RP=$(dirname "$R"); _RB=$(basename "$R")
# The hook reads the inherited OLDPWD from its own environment: pin it to the unconfigured dir for these cells.
_OLDPWD_SAVED=${OLDPWD-}; export OLDPWD="$_CX"
_expect deny  "CD-S1 FIX cd -: back to R (AC-1)" "$_CX" "cd $R; cd $_CX; cd -; rm -rf src"
_expect deny  "CD-S2 FIX popd: back to R (AC-1)" "$_CX" "pushd $R; pushd $_CX; popd; rm -rf src"
_expect deny  "CD-S3 FIX CDPATH: a relative cd finds R under its parent (AC-1)" "$_CX" "CDPATH=$_RP; cd $_CX; cd $_RB; rm -rf src"
_expect deny  "CD-S4 FIX cd - inside eval (AC-1)" "$_CX" "eval \"cd $R; cd $_CX; cd -; rm -rf src\""
_expect deny  "CD-S5 FIX popd inside eval (AC-1)" "$_CX" "eval \"pushd $R; pushd $_CX; popd; rm -rf src\""
_expect deny  "CD-S6 FIX CDPATH inside eval (AC-1)" "$_CX" "eval \"CDPATH=$_RP; cd $_CX; cd $_RB; rm -rf src\""
_expect deny  "CD-S7 FIX cd - inside bash -c (AC-1)" "$_CX" "bash -c 'cd $R; cd $_CX; cd -; rm -rf src'"
_expect deny  "CD-S8 FIX popd inside bash -c (AC-1)" "$_CX" "bash -c 'pushd $R; pushd $_CX; popd; rm -rf src'"
_expect deny  "CD-S9 FIX CDPATH inside bash -c (AC-1)" "$_CX" "bash -c 'CDPATH=$_RP; cd $_CX; cd $_RB; rm -rf src'"
_expect allow "CD-S10 PIN cd X; rm stays in X (AC-1)" "$_CX" "cd $_CX; rm -rf src"
_expect deny  "CD-S11 FIX a three-level stack, two popds (AC-2)" "$_CX" "pushd $R; pushd $_CX; pushd /; popd; popd; rm -rf src"
_expect deny  "CD-S12 FIX … inside eval (AC-2)" "$_CX" "eval \"pushd $R; pushd $_CX; pushd /; popd; popd; rm -rf src\""
_expect deny  "CD-S13 FIX … inside bash -c (AC-2)" "$_CX" "bash -c 'pushd $R; pushd $_CX; pushd /; popd; popd; rm -rf src'"
_expect deny  "CD-S14 FIX a pasted cd - in an eval'd value" "$_CX" "cd $R; cd $_CX; S='cd -; :'; eval \"\$S; rm -rf src\""
_expect deny  "CD-S15 FIX a child shell inherits OLDPWD" "$_CX" "cd $R; cd $_CX; bash -c 'cd -; rm -rf src'"
_expect deny  "CD-S16 FIX a subshell inherits the stack" "$_CX" "pushd $R; pushd $_CX; (popd; rm -rf src)"
_expect deny  "CD-S17 FIX cd -- - and cd -P - are cd -" "$_CX" "cd $R; cd $_CX; cd -- -; cd -P -; cd -P -; rm -rf src"
_expect deny  "CD-S18 FIX a variable that expands to -" "$_CX" "F=-; cd $R; cd $_CX; cd \$F; rm -rf src"
_expect deny  "CD-S19 FIX an OLDPWD the command writes" "$_CX" "OLDPWD=$R; cd -; rm -rf src"
_expect deny  "CD-S20 FIX a HOME the command writes (bare cd)" "$_CX" "HOME=$R; cd; rm -rf src"
_expect deny  "CD-S21 FIX bare pushd swaps the top two" "$_CX" "pushd $R; pushd $_CX; pushd; rm -rf src"
_expect deny  "CD-S22 FIX pushd +2 rotates to R" "$_CX" "pushd $R; pushd $_CX; pushd /; pushd +2; rm -rf src"
_expect deny  "CD-S23 FIX pushd - goes to OLDPWD" "$_CX" "cd $R; cd $_CX; pushd -; rm -rf src"
_expect deny  "CD-S24 FIX a write to DIRSTACK before popd is judged unjudgeable" "$_CX" "pushd $R; pushd $_CX; DIRSTACK[1]=$_CX; popd; rm -rf src" 'DIRSTACK'
_expect deny  "CD-S25 FIX rule C: a commit and push after popd land in R" "$_CX" "pushd $R; pushd $_CX; popd; git commit -m x -- src/a.py; git push origin main"
_expect allow "CD-S26 PIN popd -n drops R; the next popd returns to X" "$_CX" "pushd $R; pushd /; popd -n; popd; rm -rf src"
_expect allow "CD-S27 PIN dirs -c empties the stack; popd stays in X" "$_CX" "pushd $R; pushd $_CX; dirs -c; popd; rm -rf src"
_expect allow "CD-S28 PIN cd - with no earlier cd stays judged by the session dir" "$_CX" "cd -; rm -rf src"
_expect allow "CD-S29 PIN popd with an empty stack stays in X" "$_CX" "popd; rm -rf src"
_expect allow "CD-S30 PIN CDPATH does not apply to ./R" "$_CX" "CDPATH=$_RP; cd ./$_RB; rm -rf src"
_expect deny  "CD-S31 PIN the pre-change reading stays: cd - from a configured dir" "$R" "cd /tmp; cd $_CX; cd -; rm -rf build/../src"
_expect deny  "CD-S32 OVER stated over-refusal, newly refused: a child shell's stack starts empty (bash runs the rm in X; the model inherits R)" "$_CX" "pushd $R; pushd $_CX; bash -c 'popd; rm -rf src'"
_expect allow "CD-S33 PIN an invalid cd option leaves the shell in X" "$_CX" "cd $_CX; cd -x; cd -Lx $R; rm -rf src"
# Pre-steer pass 1 (Codex, 2026-11-06): each FIX shape below was accepted by C1, the PIN by HEAD and rejected by C1.
_expect deny  "CD-S34 FIX a saved pushd -n word is looked up through CDPATH when popped" "$_CX" "pushd -n $_RB; CDPATH=$_RP; popd; rm -rf src"
_expect deny  "CD-S35 FIX a failed cd keeps OLDPWD" "$_CX" "cd $R; cd $_CX; cd /nonexistent-probe-scope-zz; cd -; rm -rf src"
_expect deny  "CD-S36 FIX an invalid dirs option clears nothing" "$_CX" "pushd $R; pushd $_CX; dirs -c -z; popd; rm -rf src"
_expect deny  "CD-S37 FIX pushd -n - is resolved when popped" "$_CX" "pushd -n -; cd $R; cd $_CX; popd; rm -rf src"
_expect deny  "CD-S38 FIX an OLDPWD written from a variable" "$_CX" "bash -c 'D=$R; OLDPWD=\$D; cd -; rm -rf src'"
_expect deny  "CD-S39 FIX a failed pushd leaves the stack empty: popd stays in R" "$_CX" "cd $R; pushd /nonexistent-probe-scope-zz; popd; rm -rf src"
_expect allow "CD-S40 PIN HEAD's readings never fill the cap (64 cd -L . from R, then an artifact rm)" "$R" "$(python3 -I -c 'print("cd -L .; " * 64, end="")')rm -rf build"
# Implementation review 1 (Codex, on C2): each FIX shape was accepted by C2; CD-S41 HEAD rejects and C2 lost.
_expect deny  "CD-S41 PIN an oversized stack index raises nothing; the rm stays judged in R (C2 lost it)" "$R" "popd +$(printf '1%.0s' $(seq 4301)); rm -f -r src"
_expect deny  "CD-S42 FIX a failed popd keeps OLDPWD" "$_CX" "cd $R; cd $_CX; pushd -n /nonexistent-probe-scope-zz; popd; cd -; rm -rf src"
_expect deny  "CD-S43 FIX a failed swap keeps OLDPWD" "$_CX" "cd $R; cd $_CX; pushd -n /nonexistent-probe-scope-zz; pushd; cd -; rm -rf src"
_expect deny  "CD-S44 FIX an OLDPWD captured before its source is reassigned (eval)" "$_CX" "eval 'D=$R; OLDPWD=\$D; D=$_CX; cd -; rm -rf src'"
_expect deny  "CD-S45 FIX a HOME captured before its source is reassigned (bash -c, cd ~)" "$_CX" "bash -c 'D=$R; HOME=\$D; D=$_CX; cd ~; rm -rf src'"
_expect deny  "CD-S46 FIX array assignments: OLDPWD, HOME, CDPATH element zero" "$_CX" "OLDPWD=($R); cd -; rm -rf src"
_expect deny  "CD-S47 FIX … HOME" "$_CX" "HOME=($R); cd; rm -rf src"
_expect deny  "CD-S48 FIX … CDPATH" "$_CX" "CDPATH=($_RP); cd $_RB; rm -rf src"
mkdir -p "$_CX/child"
_expect deny  "CD-S49 OVER stated over-refusal: 64 CDPATH entries none holding the target pass the cap (bash runs the rm in X/child; C3 pruned them, review 4 showed pruning loses a directory made later)" "$_CX" "CDPATH=$(python3 -I -c 'print(":".join("/nonexistent-probe-scope/%d" % i for i in range(64)), end="")'); cd child; rm -rf src"
_expect allow "CD-S50 PIN popd ~ and dirs ~ are invalid and leave the shell in X" "$_CX" "popd ~; dirs ~; rm -rf src"
# Implementation review 2 (Codex, on C3): each FIX shape was accepted by C3.
_expect deny  "CD-S51 FIX indexed element zero: HOME[0]=" "$_CX" "HOME[0]=$R; cd; rm -rf src"
_expect deny  "CD-S52 FIX … OLDPWD[0]= inside bash -c" "$_CX" "bash -c 'OLDPWD[0]=$R; cd -; rm -rf src'"
_expect deny  "CD-S53 FIX … CDPATH[0]= inside \$( )" "$_CX" "echo \$(CDPATH[0]=$_RP; cd $_RB; rm -rf src)"
_expect deny  "CD-S54 FIX … the compound HOME=([0]=…)" "$_CX" "HOME=([0]=$R); cd; rm -rf src"
_expect deny  "CD-S55 FIX a chain of references captured before a reassignment" "$_CX" "eval 'E=$R; D=\$E; HOME=\$D; D=$_CX; cd; rm -rf src'"
_expect deny  "CD-S56 FIX a reference in the suffix" "$_CX" "eval 'D=$R; E=.; OLDPWD=\$D/\$E; D=$_CX; cd -; rm -rf src'"
export OLDPWD="$R"
_expect deny  "CD-S57 FIX an inherited, exported OLDPWD" "$_CX" "cd -; rm -rf src"
export OLDPWD="$_CX"
_expect allow "CD-S58 PIN an element other than zero leaves HOME alone" "$_CX" "HOME[1]=$R; cd; rm -rf src"
# Implementation review 3 (Codex, on C4): each FIX shape was accepted by C4; CD-S59/CD-S60 ran past C4's deadline.
mkdir -p "$_CX/$(python3 -I -c 'print("/".join(str(i) for i in range(24)), end="")')"
_expect deny  "CD-S59 PIN a self-referential HOME chain is read one level and judged in time (C4: deadline; C9: rejected unjudged)" "$_CX" "D=$_CX; $(python3 -I -c 'print("; ".join("D=$D/%d" % i for i in range(24)), end="")'); HOME=\$D; cd; cd $R; rm -rf src" 'inside the repo'
_expect deny  "CD-S60 FIX a written value past 64 candidates is rejected unjudged, never truncated" "$_CX" "eval '$(python3 -I -c 'import sys; print("; ".join("D=%s/%d" % (sys.argv[1], i) for i in range(64)), end="")' "$_CX"); D=$R; HOME=\$D; D=$_CX; cd; rm -rf src'"
_expect deny  "CD-S61 FIX index spellings bash evaluates to zero: [00], [1-1], [+0], and [0] after [1]" "$_CX" "HOME[00]=$R; cd; rm -rf src"
_expect deny  "CD-S62 FIX … OLDPWD[1-1]=" "$_CX" "OLDPWD[1-1]=$R; cd -; rm -rf src"
_expect deny  "CD-S63 FIX … CDPATH[+0]=" "$_CX" "CDPATH[+0]=$_RP; cd $_RB; rm -rf src"
_expect deny  "CD-S64 FIX … HOME=([1]=X [0]=R)" "$_CX" "HOME=([1]=$_CX [0]=$R); cd; rm -rf src"
_expect deny  "CD-S65 FIX a five-hop chain of references" "$_CX" "eval 'A=$R; B=\$A; C=\$B; D=\$C; E=\$D; HOME=\$E; A=$_CX; B=$_CX; C=$_CX; D=$_CX; E=$_CX; cd; rm -rf src'"
_expect deny  "CD-S66 FIX a CDPATH directory created by install -d (missing now) stays a candidate" "$_CX" "install -d $R/new-probe-dir; CDPATH=$_RP; cd $_RB/new-probe-dir; cd ..; rm -rf src"
# Implementation review 4 (Codex, on C5): each FIX shape was accepted by C5.
_expect deny  "CD-S67 FIX a quoted indexed value: OLDPWD[0]=\"R\"" "$_CX" "OLDPWD[0]=\"$R\"; cd -; rm -rf src"
_expect deny  "CD-S68 FIX … HOME[0]='R' inside bash -c" "$_CX" "bash -c \"HOME[0]='$R'; cd; rm -rf src\""
_expect deny  "CD-S69 FIX a literal append: HOME=; HOME+=R" "$_CX" "HOME=; HOME+=$R; cd; rm -rf src"
_expect deny  "CD-S70 FIX … OLDPWD+= inside eval" "$_CX" "eval 'OLDPWD=; OLDPWD+=$R; cd -; rm -rf src'"
mkdir -p "$_CX/dec/N"
_expect deny  "CD-S71 FIX CDPATH: a directory missing now before the first one that exists stays a candidate" "$_CX" "mkdir -p $R/N; CDPATH=$R:$_CX/dec; cd N; cd ..; rm -rf src"
mkdir -p "$_CX/-"; git -C "$_CX/-" init -q 2>/dev/null; mkdir -p "$_CX/-/.claude" "$_CX/-/src"; cp "$R/.claude/bash-scope-guard.json" "$_CX/-/.claude/"
_expect deny  "CD-S72 FIX a bare cd with HOME=- goes to the directory named -" "$_CX" "HOME=-; cd; rm -rf src"
_CP=$(for i in $(seq 0 62); do mkdir -p "$_CX/b$i/d0" "$_CX/b$i/d1"; printf '%s:' "$_CX/b$i"; done)
_expect allow "CD-S73 PIN two cds through 63 CDPATH entries that hold them stay unambiguous" "$_CX" "CDPATH=${_CP%:}; cd d0; cd d1; rm -rf src"
# The 60-day corpus replay of C4 (AC-3): eleven pushes newly refused, each after `cd ~/…` or `cd $T` in a command
# whose prose (a heredoc commit message) mentions HOME, or whose cd word the extractor lists unknown — false
# refusals, fixed in C7. These pin them (each passes at HEAD; C4–C6 refused).
_expect deny  "CD-S74 PIN a prose mention of HOME in a cat heredoc is not a write (the rm in R is still judged)" "$_CX" "cd $R; cat >/dev/null <<'EOF'
run it with -E HOME=/var/lib/x and read HOME docs
EOF
cd ~; cd $R; rm -rf src"
_expect allow "CD-S75 PIN … and adds no unknown directory to a later cd ~ (a push there stays judged where bash runs it)" "$_CX" "cat >/dev/null <<'EOF'
-E HOME=/var/lib/x\`
EOF
cd ~/.cache; git push -n origin main"
_expect allow "CD-S76 PIN a cd word the guard expands from its environment keeps its value (CLAUDE_JOB_DIR, corpus shape)" "$_CX" "T=\$CLAUDE_JOB_DIR/tmp; for c in \"git push -n origin main\"; do (cd \$T && bash -c \"\$c\"); done"
# Implementation review 6 (Codex, on C7): FIX shapes accepted by C7; OVER-fixed shapes C7 refused and bash runs in X.
_expect deny  "CD-S77 FIX \${HOME:=R} assigns HOME" "$_CX" "unset HOME; : \${HOME:=$R}; cd; rm -rf src"
_expect deny  "CD-S78 FIX a nameref declared with combined flags (declare -gn) writes DIRSTACK" "$_CX" "pushd -n .; declare -gn ref=DIRSTACK; ref[1]=$R; popd; rm -rf src" 'DIRSTACK'
_expect deny  "CD-S79 FIX a relative OLDPWD resolves from the cwd" "$_CX" "OLDPWD=$(python3 -I -c 'import os, sys; print(os.path.relpath(sys.argv[1], sys.argv[2]), end="")' "$R" "$_CX"); cd -; rm -rf src"
_expect deny  "CD-S80 FIX dirs -cp is an invalid index: the stack stays" "$_CX" "pushd -n $R; dirs -cp; popd; rm -rf src"
_expect allow "CD-S81 PIN dirs -c -- clears the stack (C7 refused)" "$_CX" "pushd -n $R; dirs -c --; popd; rm -rf src"
_expect allow "CD-S82 PIN an unread 127-deep pushd -n stack never marks the scope (C7 refused)" "$_CX" "$(for i in $(seq 0 126); do printf 'pushd -n %s/n%d; ' "$_CX" "$i"; done)rm -rf src"
# Last-pass Claude review (on C8): a model slow enough to reach the deadline before the old model's verdict lost
# HEAD's push refusal (fixed by TWO PASSES), and a quoted mention of HOME read as a write.
for _k in $(seq 0 63); do mkdir -p "$_CX/y$_k"; done
_expect deny  "CD-S83 PIN a slow cd model never costs the pre-change verdict (C8 accepted at the deadline)" "$_CX" "CDPATH=$(for _k in $(seq 0 61); do printf '%s/miss%d:' "$_CX" "$_k"; done)$_CX; $(for _k in $(seq 0 63); do printf 'cd y%d; pushd /tmp; ' "$_k"; done)popd \"\$X\"; git -C $R commit -m x -- src/a.py; git -C $R push origin main"
_expect allow "CD-S84 PIN a quoted mention of HOME is not a write (C8 refused the push)" "$R" "echo 'notes (for HOME users)'; cd ~/.cache && git push -n origin main"
# The C9 last pass: write facts come from real write sites only (outside quotes and comments; a prefix
# assignment before a non-cd command lasts for that command), and the extractor's flow-blind CDPATH table
# stands only when the text writes CDPATH (its unknown entry also marks any run-time body).
mkdir -p "$_CX/sub"
_expect allow "CD-S85 PIN an eval'd run-time body is no CDPATH write (C9 refused the push)" "$_CX" "eval \"\$(ssh-agent -s)\"; cd sub; git push -n origin main"
_expect deny  "CD-S86 OVER an OLDPWD= in a commit message is read as a write (stated; C10-C12 blanked it and lost real writes)" "$_CX" "git commit -m \"restore OLDPWD=$R\"; cd -; rm -rf src"
_expect deny  "CD-S87 OVER an OLDPWD= in a comment is read as a write (stated)" "$_CX" "# was OLDPWD=$R"$'\n'"cd -; rm -rf src"
_expect deny  "CD-S88 OVER a quoted DIRSTACK= is read as a write (stated)" "$_CX" "grep 'DIRSTACK=' /dev/null; popd; rm -rf src"
_expect allow "CD-S89 PIN a prefix HOME= before make lasts for make only (C9 refused)" "$_CX" "HOME=$R make; cd; rm -rf src"
_expect allow "CD-S90 PIN CDPATH=\"\$CDPATH:…\" reads the earlier value (C9 refused: Unmodelled)" "$_CX" "export CDPATH=\"\$CDPATH:/nonexistent-cd-s90\"; cd sub; rm -rf src"
_expect deny  "CD-S91 FIX a prefix HOME= on cd itself" "$_CX" "HOME=$R cd; rm -rf src"
_expect deny  "CD-S92 FIX CDPATH=\"\$CDPATH:<R's parent>\" reaches R" "$_CX" "export CDPATH=\"\$CDPATH:$_RP\"; cd $_RB; rm -rf src"
_expect deny  "CD-S93 FIX an OLDPWD write inside a quoted \$( )" "$_CX" "x=\"\$(OLDPWD=$R; cd -; rm -rf src)\""
_expect deny  "CD-S94 FIX an OLDPWD write in an eval operand is a write" "$_CX" "eval 'OLDPWD=$R; cd -; rm -rf src'"
# The C10 last pass: write sites C10's blanking lost (each accepted by C10, rejected by C9).
_expect deny  "CD-S95 FIX a prefix OLDPWD= before a quoted prefix value and cd" "$_CX" "OLDPWD=$R A=\"x y\" cd -; rm -rf src"
_expect deny  "CD-S96 FIX a later quoted operand of eval is code" "$_CX" "eval : \"; OLDPWD=$R\"; cd -; rm -rf src"
_expect deny  "CD-S97 FIX bash -c -- operand is code" "$_CX" "bash -c -- 'HOME=$R; cd; rm -rf src'"
_expect deny  "CD-S98 FIX a quoted \$( ) holding a quoted paren ends at its own )" "$_CX" "echo \"\$(grep -c '(' /dev/null)\"; case a in a) ;; esac; OLDPWD=$R; cd -; rm -rf src"
_expect deny  "CD-S99 FIX a # right after ) starts a comment" "$_CX" "(true)# it's"$'\n'"OLDPWD=$R; cd -; rm -rf src"
_expect deny  "CD-S100 OVER a quoted OLDPWD= after grep -c is read as a write (stated)" "$_CX" "grep -c 'OLDPWD=$R' /dev/null; cd -; rm -rf src"
# The C11 last pass: guessing which quoted strings are code kept losing writes (C10-C12). Since C13 every write
# site counts, quoted or not, and a mention is a stated over-rejection. Each FIX cell was accepted by C11.
_expect deny  "CD-S101 FIX a reserved word before eval keeps its operand code" "$_CX" "if eval \"OLDPWD=$R\"; then cd -; rm -rf src; fi"
_expect deny  "CD-S102 FIX a quoted prefix value before eval keeps its operand code" "$_CX" "A=\"x y\" eval \"OLDPWD=$R\"; cd -; rm -rf src"
_expect deny  "CD-S103 FIX an expansion between bash and -c keeps the operand code" "$_CX" "bash \${DBG:+-x} -c 'OLDPWD=$R; cd -; rm -rf src'"
_expect deny  "CD-S104 FIX bash -ce and a quoted shell name keep the operand code" "$_CX" "\"bash\" -ce 'OLDPWD=$R; cd -; rm -rf src'"
_expect deny  "CD-S105 FIX a # after a substitution's ) is no comment" "$_CX" "echo \$(true)#x; eval \"OLDPWD=$R\"; cd -; rm -rf src"
_expect deny  "CD-S106 FIX a prefix OLDPWD= before a redirection and cd" "$_CX" "OLDPWD=$R 2>/dev/null cd -; rm -rf src"
_expect deny  "CD-S107 FIX a backtick substitution inside a data string is code" "$_CX" "echo \"\`OLDPWD=$R; cd -; rm -rf src\`\""
_expect deny  "CD-S108 FIX a data string piped into a shell is code" "$_CX" "echo \"OLDPWD=$R; cd -; rm -rf src\" | bash"
_expect deny  "CD-S109 OVER a printf argument HOME= is read as a write (stated)" "$_CX" "printf '%s\n' 'HOME=$R'; cd; rm -rf src"
_expect_cost 1.0 deny "CD-S110 FIX the AC-1 shape padded with 6,000 quoted strings is judged, in linear time (C11: 3.6 s, cut)" "$_CX" "echo $(for _k in $(seq 6000); do printf "bash '' "; done); cd $R; cd $_CX; cd -; rm -rf src" 'inside the repo'
# The C12 last pass (C13 reads every write site; a heredoc a shell reads keeps its body; the prefix filter keeps
# a write before a declaration or special builtin or one of the text's functions). Each FIX was accepted by C12.
_expect deny  "CD-S111 FIX a data string piped into timeout … bash is code" "$_CX" "echo 'OLDPWD=$R; cd -; rm -rf src' | timeout 5 bash"
_expect deny  "CD-S112 FIX a prefix OLDPWD= before export persists" "$_CX" "OLDPWD=$R export OLDPWD; cd -; rm -rf src"
_expect deny  "CD-S113 FIX a prefix OLDPWD= before a call of the text's function lasts through it" "$_CX" "f() { cd -; }; OLDPWD=$R f; rm -rf src"
_expect deny  "CD-S114 FIX an escaped ; then # is no comment" "$_CX" "echo a\;#b; OLDPWD=$R; cd -; rm -rf src"
_expect deny  "CD-S115 FIX a bare assignment in a heredoc bash reads" "$_CX" "bash <<'SHAPE'"$'\n'"OLDPWD=$R"$'\n'"cd -"$'\n'"rm -rf src"$'\n'"SHAPE"
_expect allow "CD-S116 PIN a HOME= in a commit-message heredoc is still no write" "$_CX" "git commit -F- <<'MSG'"$'\n'"fix: restore HOME=$R"$'\n'"MSG"$'\n'"cd sub; git push -n origin main"
_expect allow "CD-S117 PIN env HOME=… before a program is no shell write (C9 refused, corpus)" "$_CX" "env HOME=$R/home USERPROFILE=$R/home node --test x; cd sub; rm -rf src"
_expect deny  "CD-S119 FIX a read HOME inside an eval body counts, through the extractor's record" "$_CX" "eval \"read HOME <<< x\"; cd; git push -n origin main"
_expect_cost 1.0 deny "CD-S120 FIX 2,800 chained OLDPWD prefix writes cost linear time (C13 draft: 3.4 s)" "$_CX" "echo $(for _k in $(seq 2800); do printf 'OLDPWD=$OLDPWD/x '; done); cd $R; cd $_CX; cd -; rm -rf src" 'inside the repo'
# The C13 last pass (C14 classifies each unquoted assignment by its simple command; a heredoc whose opening line
# names a shell or exec keeps its body; loop headers in quoted bodies are read on the raw text). Each FIX was
# accepted by C13.
_expect deny  "CD-S121 FIX a prefix OLDPWD= before a call of f ( ) lasts through it" "$_CX" "f ( ) { cd -; }; OLDPWD=$R f; rm -rf src"
_expect deny  "CD-S122 FIX an export operand after another is a write" "$_CX" "export A=1 HOME=$R B; cd; rm -rf src"
_expect deny  "CD-S123 FIX a heredoc piped into bash keeps its body" "$_CX" "cat <<'SHAPE' | bash"$'\n'"HOME=$R"$'\n'"cd"$'\n'"rm -rf src"$'\n'"SHAPE"
_expect deny  "CD-S124 FIX a heredoc on an exec'd descriptor keeps its body" "$_CX" "exec 3<<SHAPE"$'\n'"HOME=$R"$'\n'"SHAPE"$'\n'"source /dev/fd/3; cd; rm -rf src"
_expect deny  "CD-S125 FIX a for header in an eval body writes CDPATH" "$R" "cd $_CX; eval \"for CDPATH in $_RP; do :; done\"; cd $_RB; rm -rf src"
_expect deny  "CD-S126 FIX a prefix HOME= before a child bash reaches its cd" "$_CX" "HOME=$R bash -c 'cd; rm -rf src'"
_expect allow "CD-S127 PIN a prefix HOME= before make is make's" "$_CX" "HOME=$R make; cd; rm -rf src"
_expect_cost 1.0 deny "CD-S128 FIX the AC-1 shape after 9,000 nested OLDPWD= sites is judged, in linear time (C13: cut, accepted)" "$_CX" ": $(for _k in $(seq 9000); do printf '{OLDPWD='; done)"$'\n'"cd $R; cd $_CX; cd -; rm -rf src"
# The C14 last pass (C15 drops a prefix or env assignment only before an allowlisted program named by a plain
# literal word; every other is kept). Each FIX was accepted by C14.
_expect deny  "CD-S129 FIX a prefix OLDPWD= before nice \"bash\" reaches the child's cd" "$_CX" "OLDPWD=$R nice \"bash\" -c 'cd -; rm -rf src'"
_expect deny  "CD-S130 FIX a prefix OLDPWD= before nice b\\ash reaches the child's cd" "$_CX" "OLDPWD=$R nice b\\ash -c 'cd -; rm -rf src'"
_expect deny  "CD-S131 FIX an env operand before env -S reaches the child's cd" "$_CX" "OLDPWD=$R env -S \"bash -c 'cd -; rm -rf src'\""
_expect deny  "CD-S132 FIX a quoted newline in an env operand ends no command" "$_CX" "OLDPWD=$R env \"MSG=a"$'\n'"b\" bash -c 'cd -; rm -rf src'"
_expect deny  "CD-S133 FIX a value continued across a line in an eval body" "$_CX" "eval 'OLDPWD=$_RP/\\"$'\n'"$_RB; cd -; rm -rf src'"
_expect deny  "CD-S134 FIX a \$'…' value" "$_CX" "bash -c \"OLDPWD=\$'$R'; cd -; rm -rf src\""
_expect deny  "CD-S135 FIX an apostrophe in a comment hides no later printf -v write" "$R" "cd /tmp # don't"$'\n'"printf -v HOME %s $R; cd; rm -rf src"
_expect_cost 1.0 deny "CD-S136 FIX the AC-1 shape after 10,000 nested OLDPWD=\"\\\" sites is judged in time (C14: cut, accepted)" "$_CX" "echo $(for _k in $(seq 10000); do printf 'OLDPWD="\\"'; done); cd $R; cd $_CX; cd -; rm -rf src"
# The C15 last pass (C16: a function or alias named like an allowlisted program never drops; the drop breaks only
# at ; & | newline; the heredoc rule reads a normalised opening line). Each FIX was accepted by C15.
_expect deny  "CD-S137 FIX a function named git takes the prefix HOME= into its cd" "$_CX" "git(){ cd; }; HOME=$R git; rm -rf src"
_expect deny  "CD-S138 FIX an export operand after a \$( ) word is a write" "$_CX" "export D=\$(pwd) HOME=$R git; cd; rm -rf src"
_expect deny  "CD-S139 FIX an export operand after a brace word is a write" "$_CX" "export F{1,2} HOME=$R make; cd; rm -rf src"
_expect deny  "CD-S140 FIX a heredoc piped into bash; keeps its body" "$_CX" "cat <<'SHAPE' | bash; echo done"$'\n'"HOME=$R"$'\n'"cd"$'\n'"rm -rf src"$'\n'"SHAPE"
_expect deny  "CD-S141 FIX a heredoc piped into a quoted 'sh' keeps its body" "$_CX" "cat <<'SHAPE' | 'sh'"$'\n'"HOME=$R"$'\n'"cd"$'\n'"rm -rf src"$'\n'"SHAPE"
_expect allow "CD-S142 PIN a commit message in \$(cat <<EOF) is still no write" "$_CX" "git commit -m \"\$(cat <<'MSG'"$'\n'"fix: HOME=$R"$'\n'"MSG"$'\n'")\"; cd sub; git push -n origin main"
_expect_cost 1.0 deny "CD-S143 FIX the AC-1 shape after 8,000 {read x is judged in linear time (C15: cut)" "$_CX" "cd /tmp; $(for _k in $(seq 8000); do printf '{read x '; done); cd $R; cd $_CX; cd -; rm -rf src"
# The C16 last pass (C17: env counts only when the text does not define it; a substitution's ) starts no
# comment; heredoc bodies are removed only for known data consumers; an escaped $ is also read unescaped).
_expect deny  "CD-S144 FIX a function named env takes the HOME= operand into this shell" "$_CX" "env(){ export \"\$@\"; }; env HOME=$R git; cd; rm -rf src"
_expect deny  "CD-S145 FIX a # after a substitution's ) is no comment for a printf -v write" "$R" "cd $_CX; echo \$(true)#; printf -v HOME %s $R; cd; rm -rf src"
_expect deny  "CD-S146 FIX a heredoc fed to sudo -s keeps its body" "$_CX" "sudo -s <<'SHAPE'"$'\n'"for CDPATH in $_RP; do cd $_RB; rm -rf src; done"$'\n'"SHAPE"
_expect deny  "CD-S147 FIX an escaped \$ in a double-quoted eval body" "$_CX" "H=$R; eval \"OLDPWD=\\\$H\"; cd -; rm -rf src"
_expect allow "CD-S148 PIN a git commit -F- heredoc mention is still no write" "$_CX" "git commit -F- <<'MSG'"$'\n'"fix: OLDPWD=$R"$'\n'"MSG"$'\n'"cd -; rm -rf src"
# C18: $'…' is read as bash reads it (ANSI-C quoting) in the value, quote and break scans.
_expect deny  "CD-S149 PIN a prefix HOME= ahead of an ANSI-C value hiding git stays a write (HEAD: unbalanced)" "$_CX" "HOME=$R A=\$'x\\' git ' ; cd; rm -rf src"
_expect deny  "CD-S150 FIX the same inside bash -c" "$_CX" "bash -c \"HOME=$R A=\\\$'x\\\\' git ' ; cd; rm -rf src\""
# The C18 last pass (C19: heredoc bodies decided one by one, kept bodies parsed apart; definitions in quoted
# bodies count; no comment inside ${…}; dhx-commit heredocs are data; no package runner on the allowlist).
_expect deny  "CD-S151 FIX a git function defined in an eval body takes the prefix HOME=" "$_CX" "eval 'git() { cd; rm -rf src; }'; HOME=$R git"
_expect deny  "CD-S152 FIX a (# inside \${…} starts no comment" "$R" "HOME=$_CX; : \${x/(#/}; read HOME <<<$R; cd; rm -rf src"
_expect deny  "CD-S153 FIX an apostrophe in a data heredoc body hides no later read" "$R" "HOME=$_CX; cat <<'SHAPE' >/dev/null"$'\n'"don't"$'\n'"SHAPE"$'\n'"bash <<'CODE'"$'\n'"true"$'\n'"CODE"$'\n'"read HOME <<<$R; cd; rm -rf src"
_expect allow "CD-S154 PIN a HOME= in a dhx-commit message is no write (C17-C18 refused the push; corpus)" "$_CX" "cd ~/.cache && dhx-commit -- f <<'MSG'"$'\n'"HOME=\"\$TMPROOT\" timeout 30 claude -p noop"$'\n'"MSG"$'\n'"git push -n origin main"
_expect_cost 1.0 deny "CD-S155 FIX the AC-1 shape after 4,000 heredocs opened on one line is judged in time" "$_CX" "echo $(for _k in $(seq 4000); do printf '<<E '; done)"$'\n'"x"$'\n'"$(for _k in $(seq 4000); do printf 'E\n'; done)"$'\n'"cd $R; cd $_CX; cd -; rm -rf src"
# The C19 last pass (C20: an escape-free value reading; no drop past a substitution in a value; an irregular
# heredoc delimiter keeps every body; a consumer defined as a function is code; _defined in linear time).
_expect deny  "CD-S156 FIX an escaped-quote HOME= value in a bash -c body" "$_CX" "bash -c \"HOME=\\\"$R\\\"; cd; rm -rf src\""
_expect deny  "CD-S157 FIX an escaped-semicolon end of an eval'd HOME= value" "$_CX" "eval HOME=$R\;:; cd; rm -rf src"
_expect deny  "CD-S158 FIX a heredoc delimiter that runs on (<<E\"X\") removes no code" "$_CX" "git commit -F- <<E\"X\""$'\n'"msg"$'\n'"EX"$'\n'"HOME=$R"$'\n'":<<E"$'\n'"E"$'\n'"cd; rm -rf src"
_expect deny  "CD-S159 FIX a cat defined as a function reads its heredoc as code" "$_CX" "cat() { source /dev/stdin; }"$'\n'"cat <<SHAPE"$'\n'"HOME=$R"$'\n'"SHAPE"$'\n'"cd; rm -rf src"
_expect_cost 1.0 deny "CD-S160 FIX the AC-1 shape padded with 20,000 /a after a prefix site is judged in linear time (C19: cut)" "$_CX" "cd $R; cd $_CX; cd -; rm -rf src; OLDPWD=/x git status; : $(for _k in $(seq 20000); do printf '/a'; done)"
# The C20 last pass (C21: one parse per redirection; the CDPATH table's directories always count; a quoted <<
# opens no heredoc; the heredoc scan keeps the outer quote state alone).
_expect_cost 1.0 deny "CD-S161 FIX the AC-1 shape padded with 30 redirections is judged in time (C20: cut)" "$_CX" "cd $R; cd $_CX; cd -; $(for _k in $(seq 30); do printf '2>>/dev/null '; done)true; rm -rf src"
_expect deny  "CD-S162 FIX a CDPATH= name split by quotes in an eval body still reaches R through the table" "$_CX" "eval CD\"\"PATH=$_RP; cd $_RB; rm -rf src"
_expect deny  "CD-S163 FIX a quoted <<E opens no heredoc to hide a CDPATH write" "$_CX" "git log --grep \"a <<SHAPE b\""$'\n'"CDPATH=$_RP"$'\n'"SHAPE"$'\n'"cd $_RB; rm -rf src"
_expect allow "CD-S164 PIN an eval'd ssh-agent body is still no CDPATH write" "$_CX" "eval \"\$(ssh-agent -s)\"; cd sub; git push -n origin main"
# The C21 last pass (C22: no command break inside ${…}; $$' is no ANSI-C quote; a heredoc opened on a continued
# line or inside (( )) handled; quoted name operands of printf -v / read / unset read).
_expect deny  "CD-S165 FIX a ; inside \${…} breaks no command before an export operand" "$_CX" "export \${u-a; HOME=$R git }; cd; rm -rf src"
_expect deny  "CD-S166 FIX \$\$' opens no ANSI-C string to hide a ; break" "$_CX" "CDPATH=$_RP:\$\$'\\';git x' git '"$'\n'"cd $_RB >/dev/null; rm -rf src"
_expect deny  "CD-S167 FIX a heredoc opened on a continued source line is code" "$_CX" "source \\"$'\n'"<(cat <<SHAPE"$'\n'"HOME=$R"$'\n'"SHAPE"$'\n'")"$'\n'"cd; rm -rf src"
_expect deny  "CD-S168 FIX a quoted printf -v DIRSTACK operand is a write" "$_CX" "pushd /tmp >/dev/null; printf -v 'DIRSTACK[1]' %s $R; popd >/dev/null; rm -rf src" 'DIRSTACK'
_expect deny  "CD-S169 FIX an arithmetic << opens no heredoc to hide a write" "$_CX" "echo \$(( cat <<true ))"$'\n'"OLDPWD=$R"$'\n'"true"$'\n'"cd - >/dev/null; rm -rf src"
# The C22 last pass (C23: an unquoted heredoc body holding a substitution is code: bash runs it).
_expect deny  "CD-S170 FIX a \$( ) in an unquoted cat heredoc body runs its HOME= and cd" "$_CX" "cat <<SHAPE >/dev/null"$'\n'"\$(HOME=$R; cd; rm -rf src)"$'\n'"SHAPE"
_expect deny  "CD-S171 FIX the same with OLDPWD= and cd - in a git commit message" "$_CX" "git commit -q -F- <<SHAPE"$'\n'"msg \$(OLDPWD=$R; cd -; rm -rf src)"$'\n'"SHAPE"
_expect allow "CD-S172 PIN a quoted-delimiter body's \$( ) is text" "$_CX" "cat <<'SHAPE' >/dev/null"$'\n'"\$(HOME=$R; cd; rm -rf src)"$'\n'"SHAPE"
# The close review, round 1: a CDPATH value no longer set must not hide the target the live one finds (bash
# searches only the value CDPATH holds; the cd model searched one list made of every value). X/R is a decoy.
mkdir -p "$_CX/$_RB"
_expect deny  "CD-S173 FIX an earlier CDPATH value's decoy dir does not hide R under the live value" "$_CX" "CDPATH=$_CX; CDPATH=$_RP; cd $_CX; cd $_RB; rm -rf src"
_expect deny  "CD-S174 FIX … inside eval" "$_CX" "eval \"CDPATH=$_CX; CDPATH=$_RP; cd $_CX; cd $_RB; rm -rf src\""
_expect deny  "CD-S175 FIX … inside bash -c" "$_CX" "bash -c 'CDPATH=$_CX; CDPATH=$_RP; cd $_CX; cd $_RB; rm -rf src'"
_expect allow "CD-S176 PIN the decoy value alone lands in the unconfigured X/R" "$_CX" "CDPATH=$_CX; cd $_RB; rm -rf src"
_c60=$(printf 'x%.0s' $(seq 60))
_expect_cost 0.5 allow "CD-S118 PIN 800 comment lines cost linear time (C12: deadline, refused)" "$R" "cd src"$'\n'"$(for _k in $(seq 800); do printf '# %s\n' "$_c60"; done)"$'\n'"X=\$(date)"$'\n'"cd .."$'\n'"rm -rf build"
if [[ -n "$_OLDPWD_SAVED" ]]; then export OLDPWD="$_OLDPWD_SAVED"; else unset OLDPWD; fi
rm -rf "$_CX"

# Brief 2, pass 10 (on C12) and the C14 rework (2026-10-15): the scope column of
# tests/fixtures/extractor-arg-splice/cells.tsv, each cell under the hook's 5 s deadline.
# The outer `timeout` is the probe's backstop (rc 124 fails the cell), scaled by the runner's load reading
# (AC-2); the hook's own deadline is untouched.
_T5=$(probe_scaled 5)
_PA="$REPO/tests/fixtures/extractor-arg-splice"
while IFS=$'\x1f' read -r _f _g _d _s _n; do
  [[ -z "$_f" || "$_f" == \#* || "$_s" == - ]] && continue
  [[ "$_s" == block ]] && _w=deny || _w=allow
  OUT=$(jq -cRs '{tool_name:"Bash",cwd:"/tmp",tool_input:{command:sub("\n+$";"")}}' "$_PA/$_f.sh" | timeout "$_T5" bash "$HOOK" 2>/dev/null); RC=$?
  _got=allow; [[ -n "$OUT" ]] && { jq -e '.hookSpecificOutput.permissionDecision == "deny"' <<<"$OUT" >/dev/null 2>&1 && _got=deny || _got=garbage; }
  if [[ "$RC" == 0 && "$_got" == "$_w" ]]; then echo "OK   $_w  $_n"; PASSED=$((PASSED + 1))
  else echo "FAIL $_w  $_n — got $_got rc=$RC (backstop ${_T5} s) ${OUT:0:300}"; FAILED=$((FAILED + 1)); fi
done < <(tr '\t' '\037' < "$_PA/cells.tsv")

# QUOTE-ENDED NAMES (2026-11-13, brief 2026-10-13-extractor-quoted-reference-fused-with-following-text): bash ends a
# name at a quote or an escape, so `H=/; rm -rf "$H"x` removes `/x` (shell oracle). Before the change the walk read
# the name `Hx` (unset) and refused everywhere; read as `/x`, an unconfigured directory allows it, as it allows `/x`.
_expect allow "QN-S1 FIX \"\$H\"x reads /x: allowed where rm -rf /x is (unconfigured)" /tmp 'H=/; rm -rf "$H"x'
_expect allow "QN-S2 PIN control: rm -rf \"\$H\" with H=/x (unconfigured)" /tmp 'H=/x; rm -rf "$H"'
_expect deny  "QN-S3 PIN rule B still refuses /x read the right way" "$R" 'H=/; rm -rf "$H"x'
_expect deny  "QN-S4 FIX rule B judges the completed name: \"\$H\"rc is src" "$R" 'H=s; rm -rf "$H"rc' 'src'
_expect allow "QN-S5 FIX … and \$H\"ld\" is the artifact build" "$R" 'H=bui; rm -rf $H"ld"'
_expect deny  "QN-S6 FIX an unset name is refused under its own name" /tmp 'rm -rf "$ZZ_PROBE_UNSET"x' 'ZZ_PROBE_UNSET is not set' '!ZZ_PROBE_UNSETx'
_expect deny  "QN-S7 PIN a name the quotes hold whole is that name (unset)" /tmp 'H=/; rm -rf "$Hx"' 'Hx is not set'
# A `${…}` body is left as written: a brace written inside it would end its operator word early (`build` read `buildx}`).
_expect deny  "QN-S9 PIN a word holding a literal \$ keeps its old reading: \\\$G\"\$H\"ld is \$Gbuild in bash, no artifact (rule B)" "$R" 'G=; H=bui; rm -rf \$G"$H"ld'
_expect deny  "QN-S10 PIN a \$ before a closing quote is literal: \"\$\"G\"\$H\"ld is \$Gbuild in bash, the word keeps its old reading (rule B)" "$R" 'G=; H=bui; rm -rf "$"G"$H"ld'
_expect deny  "QN-S11 PIN a \${…} with an operator ends the pass: \${A:-\"}\$H\"ld} is src in bash (rule B)" "$R" 'A=src; H=/../build/; rm -rf ${A:-"}$H"ld}'
# STATED PRICE (operator ruling "B", 2026-11-14; reports/2026-11-13-presteer-extractor-quoted-reference-fused-evidence/
# stated-price.md): read as bash ends the name, a fused target takes the value the walk's value model holds, which can be
# a literal bash does not hold at the rm, as the unfused twins already are. Bash removes a non-artifact in each; the fix is
# .planning/backlog/2026-11-14-scope-guard-value-models-trust-values-bash-does-not-hold.md, which flips these cells.
_expect allow "QN-S12 PRICE a branch that may not run: bash removes ld (the twin \"\$H\"/src is allowed at HEAD)" "$R" 'if false; then H=bui; fi; rm -rf "$H"ld'
_expect allow "QN-S13 PRICE a command-prefix binding: bash removes srcld" "$R" 'H=src; H=bui rm -rf "$H"ld'
_expect allow "QN-S14 PRICE a shell-set name: bash removes <number>ld" "$R" 'RANDOM=bui; rm -rf "$RANDOM"ld'
_expect allow "QN-S15 PRICE the bash -c form of unset: bash removes ld" "$R" "bash -c 'H=bui; unset H; rm -rf \"\$H\"ld'"
# Runtime writes and unset through a fused assignment (operator answer "Extend B, this landing", 2026-11-14; same file,
# second table): owned by the 2026-10-13 runtime-writes brief (S16) and the 2026-11-14 value-model brief (S17-S19).
_expect allow "QN-S16 PRICE printf -v replaced the literal: bash removes srcld" "$R" 'X=bui; printf -v X %s src; rm -rf "$X"ld'
_expect allow "QN-S17 PRICE printf -v inside bash -c (the extractor table's one unmodelled write): bash removes srcld" "$R" "bash -c 'X=bui; printf -v X %s src; rm -rf \"\$X\"ld'"
_expect allow "QN-S18 PRICE eval replaced the literal: bash removes srcld" "$R" 'X=bui; eval X=src; rm -rf "$X"ld'
_expect allow "QN-S19 PRICE unset through a fused assignment value: bash removes ld" "$R" 'H=b; X="$H"ui; unset X; rm -rf "$X"ld'
_expect allow "QN-S8 PIN \${A:-\"\$H\"x} with A=build is the artifact build (rule B)" "$R" 'A=build; rm -rf ${A:-"$H"x}'

# ── B scratch_dirs (2026-11-15, operator option C): named entries under a configured in-repo scratch dir ──
# docs/decisions.md 2026-11-15 row. A fixture repo whose config lists scratch_dirs ["tmp"]: a target strictly
# below <top>/tmp, lexically and by realpath, is allowed; the dir itself, a glob / brace word, a `..` or
# symlink out of it, and a `tmp` component elsewhere (`src/tmp/x`, paths not patterns) are denied.
# RED before it: every allow cell below (rule B denied all of tmp/ as "not a build artifact").
S="$T/scr-repo"
G init "$S"
mkdir -p "$S/.claude" "$S/src/tmp" "$S/tmp/a" "$T/outside/deep"
printf '%s\n' '{"recursive_rm": {"artifact_names": ["build"], "scratch_dirs": ["tmp"]}}' > "$S/.claude/bash-scope-guard.json"
ln -s "$T/outside" "$S/tmp/lnk"
ln -s "$T/outside/deep" "$S/tmp/sd"
SD_SELF='the repo.s scratch dir tmp/ itself, which concurrent sessions share'
SD_GLOB='glob or brace expansion under the scratch dir tmp/.*List the entries first'
SD_OUT='names an entry of the scratch dir tmp/ but resolves to .*/outside'
SD_NAMED='inside the repo and not a build artifact \(build\) or a named entry under a scratch dir \(tmp/\)'
_expect allow "SD named entry"                      "$S" 'rm -rf tmp/r5581'
_expect allow "SD nested entry"                     "$S" 'rm -r tmp/a/b'
_expect allow "SD ./ spelling"                      "$S" 'rm -rf ./tmp/x'
_expect allow "SD variable assigned a literal"      "$S" 'D=tmp/x; rm -rf "$D"'
_expect allow "SD absolute spelling"                "$S" "rm -rf $S/tmp/x"
_expect allow "SD cd into the scratch dir, named entry" "$S" 'cd tmp && rm -rf x'
_expect allow "SD a .. that stays inside it"        "$S" 'rm -rf tmp/a/../x'
_expect deny  "SD the dir itself"                   "$S" 'rm -rf tmp' "$SD_SELF"
_expect deny  "SD the dir itself, tmp/"             "$S" 'rm -rf tmp/' "$SD_SELF"
_expect deny  "SD the dir itself, ./tmp"            "$S" 'rm -rf ./tmp' "$SD_SELF"
_expect deny  "SD the dir itself, cd tmp && rm -rf ." "$S" 'cd tmp && rm -rf .' "$SD_SELF"
_expect deny  "SD glob tmp/*"                       "$S" 'rm -rf tmp/*' "$SD_GLOB"
_expect deny  "SD glob tmp/?x"                      "$S" 'rm -r tmp/?x' "$SD_GLOB"
_expect deny  "SD glob 'tmp'/* (quoted dir, unquoted star)" "$S" "rm -r 'tmp'/*" "$SD_GLOB"
_expect deny  "SD glob after cd tmp"                "$S" 'cd tmp && rm -rf *' "$SD_GLOB"
# The words reach rule B dequoted, so a quoted literal cannot be told from a glob: denied (decided 2026-11-15).
_expect deny  "SD quoted literal 'tmp/a*b' (quoting not visible)" "$S" "rm -r 'tmp/a*b'" "$SD_GLOB"
_expect deny  "SD brace expansion tmp/{,} is tmp/ itself" "$S" 'rm -rf tmp/{,}' "$SD_GLOB"
_expect deny  "SD .. out of it"                     "$S" 'rm -rf tmp/../src' "$SD_NAMED"
_expect deny  "SD a tmp component elsewhere is not the scratch dir" "$S" 'rm -rf src/tmp/x' "$SD_NAMED"
_expect deny  "SD symlink entry pointing outside"   "$S" 'rm -rf tmp/lnk' "$SD_OUT"
_expect deny  "SD below a symlink pointing outside" "$S" 'rm -rf tmp/lnk/sub' "$SD_OUT"
_expect deny  "SD .. after a symlinked dir leaves it physically" "$S" 'rm -rf tmp/sd/../x' "$SD_OUT"
_expect deny  "SD outside-repo deny unchanged"      "$S" 'rm -rf /home/zz-probe-nonexistent/x' 'outside the scratch roots' '!scratch dir'
_expect allow "SD artifact_names unchanged"         "$S" 'rm -rf build/x'
_expect deny  "SD inside-repo deny names the scratch dirs" "$S" 'rm -rf src' "$SD_NAMED"
_expect allow "SD inner: named entry in bash -c"    "$S" "bash -c 'rm -rf tmp/x'"
_expect deny  "SD inner: the dir itself in bash -c" "$S" "bash -c 'rm -rf tmp'" "$SD_SELF" 'inside `bash -c`'
_expect deny  "SD inner: glob in \$( )"             "$S" 'echo "$(rm -rf tmp/*)"' "$SD_GLOB"
# No scratch_dirs: today's text, byte for byte (the reason names no scratch dir).
_expect deny  "SD unconfigured repo: tmp entry still denied, text unchanged" "$R" 'rm -rf tmp/r5581' \
  'resolves to .*/repo/tmp/r5581, inside the repo and not a build artifact \(__pycache__, \*\.egg-info, build, \.testmondata\*\)\. Deleting tracked or working files is the operator.s to run\.$' '!scratch'
# An entry that is not a relative dir strictly inside the repo ("." / ".." / absolute) is ignored, never the whole repo.
SX="$T/scr-bad"
G init "$SX"
mkdir -p "$SX/.claude" "$SX/src"
printf '%s\n' '{"recursive_rm": {"scratch_dirs": [".", "..", "/tmp", "", "../x"]}}' > "$SX/.claude/bash-scope-guard.json"
_expect deny  "SD a '.' / '..' / absolute entry is ignored" "$SX" 'rm -rf src' 'not a build artifact \(none configured\)\. Deleting' '!scratch dir'

# END OF OPTIONS (2026-11-24): eval drops one `--` before its code
# (.planning/backlog/shipped/2026-11-07-extractor-keeps-evals-double-dash-as-the-bodys-first-word.md).
_expect deny  "ED-S1 FIX eval -- 'rm -rf src' in a rule-B repo (allowed before)" "$R" "eval -- 'rm -rf src'"
_expect deny  "ED-S2 FIX eval -- with unquoted operands" "$R" 'eval -- rm -rf src'
_expect deny  "ED-S4 PIN eval 'rm -rf src' (the form without --)" "$R" "eval 'rm -rf src'"
_expect deny  "ED-S5 PIN sh -c -- 'rm -rf src'" "$R" "sh -c -- 'rm -rf src'"
_expect deny  "ED-S6 PIN bash -c -- 'rm -rf src'" "$R" "bash -c -- 'rm -rf src'"
_expect allow "ED-S7 PIN eval -- 'rm -rf build' (an artifact) stays allowed" "$R" "eval -- 'rm -rf build'"
_expect allow "ED-S8 PIN eval -x 'rm -rf src' runs nothing" "$R" "eval -x 'rm -rf src'"
# WRAPPER OPTIONS (2026-11-24): the top-level walk skips each stripped wrapper's own options and `--`.
_expect deny  "WO-S1 FIX command -- rm -rf src (allowed before: the head was --)" "$R" 'command -- rm -rf src'
_expect deny  "WO-S2 FIX exec -- rm -rf src" "$R" 'exec -- rm -rf src'
_expect deny  "WO-S3 FIX nohup -- and env -- rm -rf src" "$R" 'nohup -- rm -rf src; env -- rm -rf src'
_expect deny  "WO-S4 FIX command -p rm -rf src" "$R" 'command -p rm -rf src'
_expect deny  "WO-S5 FIX exec -cl (combined -c and -l)" "$R" 'exec -cl rm -rf src'
_expect deny  "WO-S6 FIX exec -a NAME -- rm -rf src" "$R" 'exec -a x -- rm -rf src'
_expect deny  "WO-S7 FIX exec -afoo rm -rf src (the name attached)" "$R" 'exec -afoo rm -rf src'
_expect deny  "WO-S8 FIX env -i rm -rf src" "$R" 'env -i rm -rf src'
_expect deny  "WO-S9 FIX env -u NAME / --unset=NAME rm -rf src" "$R" 'env -u X --unset=Y rm -rf src'
_expect deny  "WO-S10 FIX env NAME=v rm -rf src" "$R" 'env X=1 rm -rf src'
_expect deny  "WO-S11 FIX wrappers chained: exec -- env -i X=1 rm -rf src" "$R" 'exec -- env -i X=1 rm -rf src'
_expect deny  "WO-S12 FIX rule A behind command --" /tmp 'command -- rm -rf "$ZZ_PROBE_UNSET"/x'
_expect deny  "WO-S13 FIX a cd behind builtin -- moves the model: from outside the repo into it" "$T" "builtin -- cd $R; rm -rf src"
_expect allow "WO-S14 FIX a cd behind builtin -- takes its plain form's step (denied before: the repo stayed a candidate)" "$R" 'builtin -- cd /tmp; rm -rf src'
_expect allow "WO-S15 PIN command -v / -V / -pv look rm up and run nothing" "$R" 'command -v rm -rf src; command -V rm -rf src; command -pv rm -rf src'
_expect deny  "WO-S16 PIN exec -x is an invalid option and runs nothing: refused since 2026-11-25 (over-refusal: the extractor's record reads rm past -x)" "$R" 'exec -x rm -rf src'
_expect allow "WO-S17 PIN env -C is not skipped (as before)" "$R" 'env -C /tmp rm -rf src'
_expect deny  "WO-S18 PIN env NAME=v -- runs a command named --: refused since 2026-11-25 (over-refusal: the extractor's record reads rm past --)" "$R" 'env X=1 -- rm -rf src'
_expect allow "WO-S19 PIN an artifact behind command -- stays allowed" "$R" 'command -- rm -rf build; env -i rm -rf build'
_expect deny  "WO-S20 PIN a cd behind env -i / nohup -- runs in a program and moves nothing (the models disagree after pushd; popd)" "$R" 'pushd /tmp; popd; env -i cd /tmp; nohup -- cd /tmp; rm -rf src'
_expect allow "WO-S21 FIX a cd behind builtin -- after pushd; popd takes its plain form's step" "$R" 'pushd /tmp; popd; builtin -- cd /tmp; rm -rf src'
_expect allow "WO-S22 PIN a cd behind env -i from outside the repo moves nothing, as bash" "$T" "env -i cd $R; rm -rf src"
# A cd past command / builtin / exec option words takes the step its form without them takes (ruled departure,
# docs/decisions.md 2026-11-24 "a cd past command / builtin / exec option words"): each FIX beside its plain twin (PIN).
_expect allow "WO-S23 PIN plain twin of WO-S14" "$R" 'builtin cd /tmp; rm -rf src'
_expect allow "WO-S24 PIN plain twin of WO-S21" "$R" 'pushd /tmp; popd; builtin cd /tmp; rm -rf src'
_expect allow "WO-S25 FIX command -- cd takes the plain step" "$R" 'command -- cd /tmp; rm -rf src'
_expect allow "WO-S26 FIX command -p cd && rm takes the plain step" "$R" 'command -p cd /tmp && rm -rf src'
_expect allow "WO-S27 FIX command -p -- pushd takes the plain step" "$R" 'command -p -- pushd /tmp; rm -rf src'
_expect allow "WO-S28 PIN plain twin of WO-S25" "$R" 'command cd /tmp; rm -rf src'
_expect allow "WO-S29 PIN plain twin of WO-S26" "$R" 'command cd /tmp && rm -rf src'
_expect allow "WO-S30 PIN plain twin of WO-S27" "$R" 'command pushd /tmp; rm -rf src'
_expect allow "WO-S31 FIX exec -- cd takes the plain step (bash runs nothing after exec)" "$R" 'exec -- cd /tmp; rm -rf src'
_expect allow "WO-S32 FIX exec -a NAME cd takes the plain step" "$R" 'exec -a x cd /tmp; rm -rf src'
_expect allow "WO-S33 PIN plain twin of WO-S31 / WO-S32" "$R" 'exec cd /tmp; rm -rf src'
_expect deny  "WO-S34 FIX exec -- cd from outside into the repo takes the plain step (allowed before: no step)" "$T" "exec -- cd $R; rm -rf src"
_expect deny  "WO-S35 PIN plain twin of WO-S34" "$T" "exec cd $R; rm -rf src"
_expect deny  "WO-S36 PIN command -- cd from outside into the repo (moved before too)" "$T" "command -- cd $R; rm -rf src"
_expect deny  "WO-S37 PIN plain twin of WO-S36" "$T" "command cd $R; rm -rf src"
_expect deny  "WO-S38 PIN a cd behind builtin -- into the repo's src stays refused" "$R" 'builtin -- cd src; rm -rf x'
_expect deny  "WO-S39 PIN plain twin of WO-S38" "$R" 'builtin cd src; rm -rf x'
_expect deny  "WO-S40 PIN env -- cd takes no step (env's cd is a program's)" "$R" 'env -- cd /tmp; rm -rf src'
_expect deny  "WO-S41 PIN a cd behind command -- env takes no step (env's cd is a program's, as bash)" "$R" 'command -- env cd /tmp; rm -rf src'
# A cd behind env or nohup, bare or chained, takes no step (ruled departure, docs/decisions.md 2026-11-24 "A cd behind env or nohup takes no step").
_expect deny  "WO-S42 FIX a bare env cd takes no step: bash runs the rm in the repo (allowed before)" "$R" 'env cd /tmp; rm -rf src'
_expect deny  "WO-S43 FIX a bare nohup cd takes no step (allowed before)" "$R" 'nohup cd /tmp; rm -rf src'
_expect deny  "WO-S44 FIX command env cd takes no step, as WO-S41's command -- env (allowed before)" "$R" 'command env cd /tmp; rm -rf src'
_expect deny  "WO-S45 PIN env NAME=v pushd && rm takes no step (as before: a NAME=v operand was a skipped word)" "$R" 'env X=1 pushd /tmp && rm -rf src'
_expect allow "WO-S46 FIX env cd into the repo from outside moves nothing, as bash (refused before; ruled departure)" "$T" "env cd $R; rm -rf src"
_expect allow "WO-S47 FIX nohup cd - after leaving the repo moves nothing (refused before; ruled departure)" "$R" 'cd /tmp; nohup cd -; rm -rf src'
_expect allow "WO-S48 FIX command env cd back into the repo after leaving it moves nothing (refused before; ruled departure)" "$R" "cd /tmp; command env cd $R; rm -rf src"

# WRAPPED COMMANDS (2026-11-25, brief 2026-11-24-scope-guard-top-level-walk-misses-a-recursive-rm-behind-most-wrappers):
# the walk judges the shared extractor's top-level record for a segment beside its own words, so a recursive rm
# behind any wrapper the extractor unwraps is judged (AC-1, AC-2); a cd the record shows behind a program wrapper
# moves nothing, the live guard's step kept beside it (AC-3). Item 11 and the program-wrapper-cd brief re-run
# WW-S1..WW-S40 when they land.
_expect deny  "WW-S1 FIX sudo before an unset-var rm (rule A; allowed before)" /tmp 'sudo rm -rf "$ZZ_PROBE_UNSET"/x'
_expect deny  "WW-S2 FIX timeout 5 before an unset-var rm (rule A)" /tmp 'timeout 5 rm -rf "$ZZ_PROBE_UNSET"/x'
_expect deny  "WW-S3 FIX nice before an unset-var rm (rule A)" /tmp 'nice rm -rf "$ZZ_PROBE_UNSET"/x'
_expect deny  "WW-S4 FIX setsid before an unset-var rm (rule A)" /tmp 'setsid rm -rf "$ZZ_PROBE_UNSET"/x'
_expect deny  "WW-S5 FIX time -p before an unset-var rm (rule A)" /tmp 'time -p rm -rf "$ZZ_PROBE_UNSET"/x'
_expect deny  "WW-S6 FIX sudo before a loop-variable rm (rule A; item 11 widens this to 17 values)" /tmp 'for d in a0 a1 src; do sudo rm -rf "$d"; done'
_expect deny  "WW-S7 FIX sudo before a substitution target (rule A)" /tmp 'sudo rm -rf "$(cat pathfile)"/y'
_expect deny  "WW-S8 FIX sudo rm -rf src (rule B; allowed before)" "$R" 'sudo rm -rf src'
_expect deny  "WW-S9 FIX timeout 5 rm -rf src (the timeout arm dropped -rf)" "$R" 'timeout 5 rm -rf src'
_expect deny  "WW-S10 FIX timeout -s KILL 5 rm -rf src" "$R" 'timeout -s KILL 5 rm -rf src'
_expect deny  "WW-S11 FIX nice -n 5 rm -rf src" "$R" 'nice -n 5 rm -rf src'
_expect deny  "WW-S12 FIX setsid rm -rf src" "$R" 'setsid rm -rf src'
_expect deny  "WW-S13 FIX stdbuf / ionice / flock / taskset chain" "$R" 'stdbuf -o0 ionice -c3 flock /tmp/l taskset 1 rm -rf src'
_expect deny  "WW-S14 FIX sudo -u root -- rm -rf src" "$R" 'sudo -u root -- rm -rf src'
_expect deny  "WW-S15 FIX timeout --foreground -- 5 / nice -- forms" "$R" 'nice -- timeout --foreground 5 rm -rf src'
_expect deny  "WW-S16 FIX systemd-run --user rm -rf src (judged here and from the unit's unknown directory)" "$R" 'systemd-run --user rm -rf src'
_expect deny  "WW-S17 FIX env - rm -rf src (POSIX -i; the extractor missed it too)" "$R" 'env - rm -rf src'
_expect deny  "WW-S18 FIX env -- - and env -u A - (GNU env reads - there)" "$R" 'env -- - rm -rf src; env -u A - rm -rf src'
_expect deny  "WW-S19 FIX env -v rm -rf src (an option word the walk's strip stops at)" "$R" 'env -v rm -rf src'
_expect deny  "WW-S20 FIX a wrapped rm inside if / a function body / a pipeline" "$R" 'if sudo rm -rf src; then :; fi'
_expect deny  "WW-S21 FIX a wrapped rm in a backgrounded pipeline" "$R" 'echo ok | timeout 5 rm -rf src &'
_expect deny  "WW-S22 FIX timeout 5 cd /tmp; rm -rf src: timeout cannot run cd, bash runs the rm in the repo (AC-3)" "$R" 'timeout 5 cd /tmp; rm -rf src'
_expect deny  "WW-S23 FIX timeout 5 pushd /tmp; rm -rf src (AC-3)" "$R" 'timeout 5 pushd /tmp; rm -rf src'
_expect deny  "WW-S24 PIN pushd /tmp; popd; env cd /tmp; rm -rf src (f81e96cc)" "$R" 'pushd /tmp; popd; env cd /tmp; rm -rf src'
_expect deny  "WW-S25 PIN sudo cd /tmp; rm -rf src" "$R" 'sudo cd /tmp; rm -rf src'
_expect deny  "WW-S26 PIN nice / setsid / nohup / env -i cd" "$R" 'setsid cd /tmp; nice cd /tmp; nohup cd /tmp; env -i cd /tmp; rm -rf src'
_expect deny  "WW-S27 PIN timeout -k 1 5 cd /tmp; rm -rf src" "$R" 'timeout -k 1 5 cd /tmp; rm -rf src'
_expect deny  "WW-S28 PIN timeout cd into the repo from outside: the live guard's step stays a candidate (never less strict)" "$T" "timeout 5 cd $R; rm -rf src"
mkdir -p "$R/sub/src"
_expect deny  "WW-S29 PIN timeout cd through CDPATH into the repo: the model's step stays a candidate (refused before)" "$T" "CDPATH=$R; timeout 5 cd sub; rm -rf src"
_expect deny  "WW-S30 PIN timeout popd back into the repo: the model's step stays a candidate (refused before)" "$T" "pushd $R; pushd $T; timeout 5 popd; rm -rf src"
rm -rf "$R/sub"
_expect allow "WW-S31 PIN rm -rf build behind sudo / timeout / nice (an artifact)" "$R" 'sudo rm -rf build; timeout 5 rm -rf build; nice -n 5 rm -rf build/x'
_expect allow "WW-S32 PIN echo rm -rf src is no rm, beside a wrapped artifact rm" "$R" 'echo rm -rf src; sudo rm -rf build'
_expect allow "WW-S33 PIN echo src | xargs rm -rf (its operand arrives at run time)" "$R" 'echo src | xargs rm -rf'
_expect allow "WW-S34 PIN cd /tmp then a wrapped rm runs in /tmp" "$R" 'cd /tmp; sudo rm -rf src'
_expect allow "WW-S35 PIN builtin / command / time / { } cd moves the shell" "$R" 'builtin cd /tmp; command cd /tmp; time cd /tmp; { cd /tmp; rm -rf src; }'
_expect allow "WW-S36 PIN a scratch target behind sudo" /tmp 'X=/tmp/y; sudo rm -rf "$X"/z'
_expect allow "WW-S37 PIN env X=1 - rm: GNU env runs a command named - there" "$R" 'env X=1 - rm -rf src'
reset_repo; echo w >> "$R/src/a.py"; G -C "$R" commit -am code
_expect deny  "WW-S38 FIX timeout 60 git push origin main (rule C; allowed before)" "$R" 'timeout 60 git push origin main'
_expect deny  "WW-S39 FIX sudo git push behind nice" "$R" 'nice sudo git push origin main'
reset_repo; echo w >> "$R/src/a.py"
_expect deny  "WW-S40 FIX a commit predicted behind a wrapper reaches the push" "$R" 'nice git commit -am x && git push origin main'
reset_repo
_expect allow "WW-S41 PIN a passed-over record ending in the matched words is the segment's own (brace-expanded echo)" "$R" 'echo {a,b} rm -rf src; cd /tmp; rm -rf src'
_expect deny  "WW-S42 FIX the expanded echo does not take the later sudo's record" "$T" "cd /tmp; echo {a,b} rm -rf src; cd $R; sudo rm -rf src"
_expect deny  "WW-S43 FIX sudo before a brace-expanded target (bash: rm -rf src/a src/b)" "$R" 'sudo rm -rf src/{a,b}'
_expect deny  "WW-S44 FIX sudo before an ANSI-C quoted target" "$R" "sudo rm -rf \$'src'"
_expect deny  "WW-S45 FIX sudo in a loop over a brace list" "$R" 'for d in {a,b}; do sudo rm -rf src/$d; done'
_expect allow "WW-S46 PIN env - stops env's options: env - -u X / env - -- run a program named -u / --" "$R" 'env - -u X rm -rf src; env - -- rm -rf src'
_expect deny  "WW-S47 PIN sudo -l lists and runs nothing: refused (stated over-refusal, the record reads rm)" "$R" 'sudo -l rm -rf src'
_expect deny  "WW-S48 PIN a heredoc body line ending in a later command's words takes that record (stated over-refusal; bash runs the rm in /tmp)" "$R" $'cat <<\\EOF\nsudo rm -rf src\nEOF\ncd /tmp && rm -rf src'
_expect allow "WW-S49 PIN a heredoc body line takes a later wrapped rm's record, which then goes unjudged (stated residual, as on the pre-change guard)" "$T" "cat <<\\EOF
nice rm -rf src
EOF
cd $R; sudo rm -rf src"
_expect allow "WW-S50 PIN noglob / nocorrect are zsh-only: bash runs a command by that name, no rm (AC-2: not affected)" "$R" 'noglob rm -rf src; nocorrect rm -rf src'
_expect deny  "WW-S50b PIN a noglob the text defines as a function runs the rm: judged" "$R" 'noglob() { "$@"; }; noglob rm -rf src'
_expect allow "WW-S50c PIN another function the text defines leaves noglob a plain command name (not judged)" "$R" 'f() { :; }; noglob rm -rf src'
_expect deny  "WW-S51 FIX pkexec rm -rf src" "$R" 'pkexec rm -rf src'
_expect deny  "WW-S56 FIX systemd-run --user rm -rf build: an artifact here, not where the unit runs (unresolvable there)" "$R" 'systemd-run --user rm -rf build'
_expect allow "WW-S57 PIN systemd-run before an absolute scratch target" "$R" 'systemd-run --user rm -rf /tmp/wwx'
_expect deny  "WW-S58 PIN systemd-run -d runs the unit here: still judged in the shell's directory" "$T" "cd $R; systemd-run --user -d rm -rf src"
_expect deny  "WW-S59 FIX sudo before a backslashed rm name (the bare \\rm is refused; allowed before)" "$R" 'sudo \rm -rf src'
_expect deny  "WW-S60 FIX timeout before a backslashed rm name" "$R" 'timeout 5 \rm -rf src'
_expect deny  "WW-S61 FIX sudo before a backslashed rm, unset-var target (rule A)" /tmp 'sudo \rm -rf "$ZZ_PROBE_UNSET"/x'
_expect allow "WW-S62 PIN sudo before a backslashed rm of an artifact" "$R" 'sudo \rm -rf build'
# ENV - BEFORE A CD VERB (2026-11-25, audit D8): bash execs no cd behind `env -` (env: 'cd': No such file or
# directory), so the body after it runs in the start directory. Refused before aafcd175 and again since the fix.
_expect deny  "WW-S63 RESTORE env - cd: bash -c body (lost by aafcd175)" "$R" "env - cd /tmp; bash -c 'rm -rf src'"
_expect deny  "WW-S64 RESTORE env - cd: sh -c body (lost by aafcd175)" "$R" "env - cd /tmp; sh -c 'rm -rf src'"
_expect deny  "WW-S65 RESTORE env - cd: assignment substitution (lost by aafcd175)" "$R" 'env - cd /tmp; x=$(rm -rf src)'
_expect deny  "WW-S66 RESTORE env - cd: eval (lost by aafcd175)" "$R" "env - cd /tmp; eval 'rm -rf src'"
_expect deny  "WW-S67 RESTORE env - cd: backticks (lost by aafcd175)" "$R" 'env - cd /tmp; echo `rm -rf src`'
_expect deny  "WW-S68 RESTORE env - cd: argument substitution (lost by aafcd175)" "$R" 'env - cd /tmp; echo $(rm -rf src)'
_expect deny  "WW-S69 RESTORE env - cd: xargs (lost by aafcd175)" "$R" 'env - cd /tmp; xargs rm -rf src </dev/null'
_expect deny  "WW-S70 RESTORE env - cd: find -exec (lost by aafcd175)" "$R" 'env - cd /tmp; find . -exec rm -rf src \;'
_expect deny  "WW-S71 RESTORE env - cd: sudo bash -c (lost by aafcd175)" "$R" "env - cd /tmp; sudo bash -c 'rm -rf src'"
_expect deny  "WW-S72 RESTORE env - cd: timeout bash -c (lost by aafcd175)" "$R" "env - cd /tmp; timeout 5 bash -c 'rm -rf src'"
_expect deny  "WW-S73 RESTORE env - cd &&: bash -c (lost by aafcd175)" "$R" "env - cd /tmp && bash -c 'rm -rf src'"
_expect deny  "WW-S74 RESTORE env -u X - cd: bash -c (lost by aafcd175)" "$R" "env -u X - cd /tmp; bash -c 'rm -rf src'"
_expect deny  "WW-S75 RESTORE env -- - cd: bash -c (lost by aafcd175)" "$R" "env -- - cd /tmp; bash -c 'rm -rf src'"
_expect deny  "WW-S76 RESTORE env - pushd: bash -c (lost by aafcd175)" "$R" "env - pushd /tmp; bash -c 'rm -rf src'"
_expect deny  "WW-S81 RESTORE env - eval 'cd …': bash -c (lost by aafcd175)" "$R" "env - eval 'cd /tmp'; bash -c 'rm -rf src'"
_expect deny  "WW-S82 RESTORE env - trap 'cd …' EXIT: bash -c (lost by aafcd175)" "$R" "env - trap 'cd /tmp' EXIT; bash -c 'rm -rf src'"
# C11: a wrapped name quoted in part or a quoted path, paired once something else passes the pre-filter (bare form refused).
_expect deny  "WW-S83 FIX sudo 'r'm when another rm passes the pre-filter" "$R" "sudo 'r'm -rf src; rm -rf /tmp/wwx"
_expect deny  "WW-S84 FIX sudo '/bin/rm' likewise" "$R" "sudo '/bin/rm' -rf src; rm -rf /tmp/wwx"
_expect deny  "WW-S85 FIX sudo \"/bin/\"rm likewise" "$R" 'sudo "/bin/"rm -rf src; rm -rf /tmp/wwx'
_expect allow "WW-S86 PIN sudo 'r'm of an artifact" "$R" "sudo 'r'm -rf build; rm -rf /tmp/wwx"
_expect deny  "WW-S87 FIX sudo before a quoted path holding a space" "$R" "sudo '/my bin/rm' -rf src; rm -rf /tmp/wwx"
_expect deny  "WW-S88 FIX sudo before r<backslash-newline>m (bash joins the line)" "$R" $'sudo r\\\nm -rf src; rm -rf /tmp/wwx'
# A WRAPPED NAME QUOTED WHOLE OR BACKSLASHED INSIDE (C9): judged once something else passes the pre-filter.
_expect deny  "WW-S77 FIX sudo 'rm' when another rm passes the pre-filter" "$R" "sudo 'rm' -rf src; rm -rf /tmp/wwx"
_expect deny  "WW-S78 FIX sudo \"rm\" likewise" "$R" 'sudo "rm" -rf src; rm -rf /tmp/wwx'
_expect deny  "WW-S79 FIX sudo r\\m likewise" "$R" 'sudo r\m -rf src; rm -rf /tmp/wwx'
_expect allow "WW-S80 PIN sudo 'rm' of an artifact" "$R" "sudo 'rm' -rf build; rm -rf /tmp/wwx"
_expect deny  "WW-S52 FIX nsenter -t 1 -m rm -rf src" "$R" 'nsenter -t 1 -m rm -rf src'
_expect deny  "WW-S53 FIX unshare -r rm -rf src" "$R" 'unshare -r rm -rf src'
_expect deny  "WW-S54 FIX busybox rm -rf src" "$R" 'busybox rm -rf src'
_expect deny  "WW-S55 FIX bwrap --dev-bind / / rm -rf src" "$R" 'bwrap --dev-bind / / rm -rf src'

echo
echo "$PASSED passed, $FAILED failed"
[[ "$FAILED" == 0 ]]
