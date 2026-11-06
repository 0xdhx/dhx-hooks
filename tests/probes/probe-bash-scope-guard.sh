#!/usr/bin/env bash
# probe-bash-scope-guard.sh
# SUITE_TIMEOUT: 90  (173 cells; the seven deadline cells each wait out a 2.0 s cut, the guard-deadline seam's floor, and the cost cells re-run pathological extractions: 42.6 s standalone at load ~81, 2026-10-15, past the 30 s default)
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
#      dir sits (a `..` out of it is judged on its real base, 2026-10-14);  [opt-in config]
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
#        does not split a command); HP-069.
# Run:   bash tests/probes/probe-bash-scope-guard.sh
#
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
  local max; max=$(awk -v m="$1" -v k="$COST_SLACK" 'BEGIN { printf "%.2f", m * k }'); shift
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
    echo "OK   cost  $2 (${cpu} s CPU <= ${max}, $how)"; PASSED=$((PASSED + 1))
  else
    echo "FAIL cost  $2 — ${cpu:-no measure} s CPU > ${max} ($how)"; FAILED=$((FAILED + 1))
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

echo
echo "$PASSED passed, $FAILED failed"
[[ "$FAILED" == 0 ]]
