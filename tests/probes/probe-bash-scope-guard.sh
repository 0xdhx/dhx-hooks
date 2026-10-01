#!/usr/bin/env bash
# probe-bash-scope-guard.sh
#
# Regression probe for dhx/dhx-bash-scope-guard.sh (+ its .py analyzer),
# PreToolUse:Bash.
#
# Invariant: the hook emits `permissionDecision:"deny"` (exit 0) exactly when
#   A  a recursive rm's target is a loop/positional variable (or one derived from
#      it), a command substitution, or an unassigned unset variable — unless every
#      such variable is written `${VAR:?}`;            [always on]
#   B  a recursive rm's target resolves outside the scratch roots and is not a
#      named artifact inside the repo, or does not resolve;  [opt-in config]
#   C  a `git push` lands a path outside `allow_paths` on the protected branch,
#      counting commits the same command creates before the push;  [opt-in]
# and is silent (exit 0, no stdout) otherwise.
#
# Tooth: assertions are on the emitted DECISION. A liveness canary must deny
# before any allow-arm counts, so a dead harness cannot pass the silent arms.
#
# Backs: docs/decisions.md 2026-10-01 dhx-bash-scope-guard row; HP-069.
# Run:   bash tests/probes/probe-bash-scope-guard.sh
#
# Negative controls (measured 2026-10-01, via PROBE_HOOK_OVERRIDE=<mutant>): see
# the decisions row — dead harness, rule-A guard-skip removed, rule-C allow-list
# check inverted.
#
# SAFE_FOR_LIVE: yes   (mktemp fixture repos + a mktemp bare remote; the hook
#                       never executes the command it inspects; fixture git
#                       identity is set with -c, never written to any config.)

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="${PROBE_HOOK_OVERRIDE:-$REPO/dhx/dhx-bash-scope-guard.sh}"
[[ -f "$HOOK" ]] || { echo "FAIL hook not found: $HOOK"; exit 1; }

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
_run() {  # cwd cmd
  local input
  input=$(jq -cn --arg x "$2" --arg d "$1" '{tool_name:"Bash",cwd:$d,tool_input:{command:$x}}')
  OUT=$(printf '%s' "$input" | bash "$HOOK" 2>/dev/null); RC=$?
}
_expect() {  # deny|allow label cwd cmd
  _run "$3" "$4"
  local got=allow
  if [[ -n "$OUT" ]]; then
    jq -e '.hookSpecificOutput.permissionDecision == "deny"' <<<"$OUT" >/dev/null 2>&1 && got=deny || got=garbage
  fi
  if [[ "$RC" == 0 && "$got" == "$1" ]]; then
    echo "OK   $1  $2"; PASSED=$((PASSED + 1))
  else
    echo "FAIL $1  $2 — got $got rc=$RC ${OUT:0:200}"; FAILED=$((FAILED + 1))
  fi
}
reset_repo() {
  G -C "$R" reset --hard origin/main; G -C "$R" clean -fdq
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
_expect allow "B no config, source dir"    "$T/bare-repo" 'rm -rf src'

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

# linked worktree whose checkout lacks the config: falls back to the main worktree's
reset_repo
G -C "$R" worktree add -b old "$T/wt" HEAD~0
rm -f "$T/wt/.claude/bash-scope-guard.json"
echo z >> "$T/wt/src/a.py"; G -C "$T/wt" commit -am wtcode
_expect deny  "C worktree falls back to main config" "$T/wt" 'git push origin old:main'

echo
echo "$PASSED passed, $FAILED failed"
[[ "$FAILED" == 0 ]]
