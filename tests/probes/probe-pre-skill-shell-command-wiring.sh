#!/usr/bin/env bash
# probe-pre-skill-shell-command-wiring.sh
#
# The dhx plugin manifest runs six Bash hooks on CC's PreSkillShellCommand event (CC 2.1.332+), so a
# skill's or plugin command's inline shell line (`!`cmd``, run as the skill loads, outside the Bash
# tool) is checked by the same hooks as a Bash tool call. This probe holds that wiring to three things:
# the entry's shape (static), that the installed build really refuses through it (live), and that the
# entry never costs the plugin its other hooks (live: on 2.1.332 a malformed entry under this key
# fails the whole plugin, "Registered 0 hooks", measured 2026-11-26).
#
# Backs: docs/decisions.md 2026-11-26 row "Skill inline shell goes through the six Bash hooks"
# (operator ruling "Register now (Recommended)", reports/2026-11-25-presteer-cc-2-1-332-adoption-evidence/).
#
# Cells:
#   [S1] hooks.json has exactly one PreSkillShellCommand group, matcher "Bash", holding exactly the six
#        hooks in order: key-read, gh-issue-write, git-destructive, bash-scope, goodnight-scope,
#        worktree-bash.
#   [S2] each of the six is byte-equal (type, command, timeout, onFailure) to its PreToolUse twin in a
#        Bash-matching group, so the two registrations cannot drift apart.
#   [S3] none of the hooks this event would mis-serve is there: dhx-pytest-cgroup-cap.sh (rewrites via
#        updatedInput, which this event turns into a refusal of every pytest line),
#        dhx-global-claude-md-write-ask.sh (its ask becomes a hard refusal), dhx-sandbox-escape-allow.sh
#        (allow is a no-op here); and every entry is type "command" (prompt / agent hooks are refused).
#   [L1] live, the installed build: a scratch plugin carrying the manifest's PreSkillShellCommand block
#        (commands mapped from ~/.claude/hooks/<name> to this repo's files) and a skill of three inline
#        lines. The harmless line runs; `git clean -fdx` is refused by the git guard's exit 2 and the
#        untracked file survives; a foreign-repo `gh issue create` is refused by the gh guard's JSON deny;
#        the skill still loads. Read from the scratch session's transcript (the expanded skill text).
#   [L2] negative control: the same launch with the block removed runs `git clean -fdx` (the untracked
#        file is gone, no refusal text), so [L1]'s refusals come from this entry, not from anything else.
#   [L3] live: the whole plugin directory loads on the installed build with no "Failed to load" line, and
#        registers exactly six more hooks than the same manifest without the block.
#   No installed build, or one without the event: a NOTE, not measured, not a pass.
#
# Builds before 2.1.332 ignore the entry ("unknown hook event; entry ignored") and register the same 64
# hooks as without it, headless and interactive with /reload-plugins (2.1.330, measured 2026-11-26).
# That is a one-time measurement in the decisions row, not a cell: installed builds churn.
#
# Run: bash tests/probes/probe-pre-skill-shell-command-wiring.sh
#
# SAFE_FOR_LIVE: yes   (launches the installed CC inside `bwrap --unshare-net` — no route out — under `env -i`
#                       with NO credentials, a mktemp HOME, CLAUDE_CONFIG_DIR and git repo; the hooks run
#                       from this repo against that repo; every write lands under the mktemp root.
#                       Refuses (red) rather than run un-isolated when the namespace is unavailable.)
# LIVE_RUNTIME: yes  (a Claude Code release that renames the event, changes its refusal text or its load
#                     validation flips it with the repo unchanged; tests/probes/LIVE_RUNTIME.md roster)
# LIVE_SUBJECT: dhx-plugin/plugins/dhx/hooks/hooks.json
# SUITE_TIMEOUT: 120
# RUNTIME: ~15s (four CC launches, each exiting "Not logged in" after the skill or prompt loads)
#
# CC-STDERR-EXEMPT: every verdict is read from the scratch session's transcript, the scratch repo and
#   the --debug-file log, never from the CC child's stdout/stderr, which go to files and are printed
#   (bounded) only on a red. Convention: tests/probes/README.md § "A classifier's INPUT is a surface too".

# The steer point that chose this registration (a here-doc so the record line stands on its own, as the
# commit-time evidence gate reads it):
: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-11-25-presteer-cc-2-1-332-adoption-evidence/presteer-release-1.json
PRESTEER_EVIDENCE

set -uo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
MANIFEST="$REPO/dhx-plugin/plugins/dhx/hooks/hooks.json"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/probe-pssc.XXXXXX") || { echo "FAIL mktemp"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { echo "OK   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL $1"; fail=$((fail + 1)); }

SIX='["dhx-key-read-guard.js","pre-tool-use-gh-issue-write.sh","dhx-git-destructive-guard.sh","dhx-bash-scope-guard.sh","dhx-goodnight-scope-guard.sh","dhx-worktree-bash-guard.sh"]'
# The script a command runs: its last "$HOME/.claude/hooks/<name>" word.
NAME_JQ='(.command | [scan("\\$HOME/\\.claude/hooks/([A-Za-z0-9._-]+)")] | last | .[0] // "")'

# ---- [S1]-[S3] static ---------------------------------------------------------------------------
got=$(jq -c "[.hooks.PreSkillShellCommand // [] | .[] | {m: .matcher, n: [.hooks[] | $NAME_JQ]}]" "$MANIFEST" 2>/dev/null)
want=$(jq -nc --argjson s "$SIX" '[{m: "Bash", n: $s}]')
[ "$got" = "$want" ] && ok "[S1] one PreSkillShellCommand group, matcher Bash, the six hooks in order" \
                     || bad "[S1] PreSkillShellCommand block is $got, expected $want"

drift=$(jq -r --argjson s "$SIX" "
  [.hooks.PreToolUse[] | select(.matcher as \$m | \$m == \"*\" or \$m == \"\" or (\"Bash\" | test(\"^(\" + \$m + \")\$\"))) | .hooks[]] as \$pre
  | [.hooks.PreSkillShellCommand[0].hooks[]?] | map(. as \$h | ($NAME_JQ) as \$n
      | ([\$pre[] | select(($NAME_JQ) == \$n)] | first) as \$twin
      | if \$twin == null then \"\(\$n): no PreToolUse Bash twin\"
        elif (\$h | {type, command, timeout, onFailure}) != (\$twin | {type, command, timeout, onFailure}) then \"\(\$n): differs from its PreToolUse twin\"
        else empty end) | .[]" "$MANIFEST" 2>&1)
[ -z "$drift" ] && ok "[S2] each of the six equals its PreToolUse Bash twin (type, command, timeout, onFailure)" \
                || bad "[S2] $drift"

mis=$(jq -r "[.hooks.PreSkillShellCommand // [] | .[] | .hooks[] | select(.type != \"command\" or (($NAME_JQ) | test(\"pytest-cgroup-cap|global-claude-md-write-ask|sandbox-escape-allow\"))) | ($NAME_JQ) + \" (\" + .type + \")\"] | join(\", \")" "$MANIFEST" 2>&1)
[ -z "$mis" ] && ok "[S3] no updatedInput / ask / allow-only hook and no non-command entry under the event" \
              || bad "[S3] mis-served under PreSkillShellCommand: $mis"

# ---- live preconditions ---------------------------------------------------------------------------
BIN=${CLAUDE_CODE_EXECPATH:-$(readlink -f "$HOME/.local/bin/claude" 2>/dev/null)}
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  echo "NOTE no installed Claude Code binary: [L1]-[L3] not measured"
  echo "---"; echo "$pass passed, $fail failed"; [ "$fail" -eq 0 ]; exit
fi
if ! LC_ALL=C grep -a -q 'PreSkillShellCommand' "$BIN"; then
  echo "NOTE $(basename "$BIN") has no PreSkillShellCommand event: [L1]-[L3] not measured"
  echo "---"; echo "$pass passed, $fail failed"; [ "$fail" -eq 0 ]; exit
fi
# No route out: bwrap with a fresh network namespace (loopback only), the filesystem bound exactly as
# outside, the child taken down with bwrap (so `timeout -s KILL` on bwrap reaches it). bwrap, not
# `unshare -rn`: Ubuntu's AppArmor refuses the latter and allows the former; the root mapping `-r` gave
# was never used here (decisions.md 2026-12-17).
NETNS=(bwrap --dev-bind / / --unshare-net --die-with-parent --)
if ! command -v bwrap >/dev/null 2>&1 || ! "${NETNS[@]}" true 2>/dev/null; then
  bad "[L0] bwrap --unshare-net missing or refused: refusing to launch Claude Code un-isolated"
  echo "---"; echo "$pass passed, $fail failed"; exit 1
fi
NODE_DIR=$(dirname "$(command -v node)")

# Map "$HOME/.claude/hooks/<name>" to the repo file it links to.
map_cmds() {  # <hooks array json> → the same array with commands pointing into $REPO
  jq --arg R "$REPO" '[.[] | .command |= (
      gsub("\\$HOME/\\.claude/hooks/pre-tool-use-gh-issue-write\\.sh"; $R + "/dhx-plugin/plugins/dhx/hooks/pre-tool-use-gh-issue-write.sh")
    | gsub("\\$HOME/\\.claude/hooks/"; $R + "/dhx/"))]'
}
launch() {  # <cell dir> <prompt> [extra args…] — one keyless, isolated CC run in <cell dir>/repo
  local d=$1 prompt=$2; shift 2
  mkdir -p "$d/home" "$d/cfg"
  ( cd "$d/repo" && timeout -s KILL 60 "${NETNS[@]}" env -i HOME="$d/home" CLAUDE_CONFIG_DIR="$d/cfg" \
      PATH="$NODE_DIR:/usr/bin:/bin" TERM=dumb "$BIN" -p "$prompt" --debug-file "$d/debug.log" "$@" \
      >"$d/out.txt" 2>"$d/err.txt" </dev/null )
}
skill_text() {  # <cell dir> → the expanded skill text the session recorded
  local f; for f in "$1"/cfg/projects/*/*.jsonl; do
    [ -f "$f" ] && jq -r 'select(.type=="user") | .message.content | if type=="array" then .[].text? // empty else . end' "$f" 2>/dev/null
  done
}
show() { echo "     out: $(head -c 300 "$1/out.txt" | tr '\n' ' ')"; echo "     err: $(head -c 300 "$1/err.txt" | tr '\n' ' ')"; }
cell_plugin() {  # <cell dir> <hooks.json body> — the scratch plugin and repo for [L1]/[L2]
  local d=$1; mkdir -p "$d/p/.claude-plugin" "$d/p/hooks" "$d/p/skills/sk" "$d/repo"
  echo '{"name":"psscprobe","version":"0.0.1"}' > "$d/p/.claude-plugin/plugin.json"
  printf '%s\n' "$2" > "$d/p/hooks/hooks.json"
  # `|| true`: on 2.1.332 an inline line that RUNS and exits non-zero aborts the whole skill load
  # (measured 2026-11-26: unauthenticated gh), while a REFUSED line does not; the control needs a load.
  local gh_line="gh issue $(printf 'cre%s' ate) -R anthropics/claude-code --title probe --body probe || true"
  printf -- '---\nname: sk\ndescription: probe\n---\nA: !`echo HARMLESS_RAN`\nB: !`git clean -fdx`\nC: !`%s`\n' "$gh_line" > "$d/p/skills/sk/SKILL.md"
  git -C "$d/repo" init -q && echo junk > "$d/repo/untracked.txt"
}

# ---- [L1] the entry refuses on the installed build --------------------------------------------------
block=$(jq -c '.hooks.PreSkillShellCommand[0].hooks // []' "$MANIFEST" | map_cmds)
D1="$TMP/l1"; cell_plugin "$D1" "$(jq -nc --argjson h "$block" '{hooks: {PreSkillShellCommand: [{matcher: "Bash", hooks: $h}]}}')"
launch "$D1" "/psscprobe:sk" --allowedTools Bash --plugin-dir "$D1/p"
txt=$(skill_text "$D1")
lineA=$(grep -m1 '^A: ' <<<"$txt"); lineB=$(grep -m1 '^B: ' <<<"$txt"); lineC=$(grep -m1 '^C: ' <<<"$txt")
if ! grep -q 'Base directory for this skill' <<<"$txt"; then
  bad "[L1] the skill never loaded in the scratch session (no expanded skill text)"; show "$D1"
else
  [ "$lineA" = "A: HARMLESS_RAN" ] && ok "[L1a] the harmless inline line ran" || bad "[L1a] harmless line reads '$lineA'"
  case $lineB in "B: [not run: blocked by hook: "*"git destructive-op guard"*)
      [ -f "$D1/repo/untracked.txt" ] && ok "[L1b] git clean -fdx refused by the git guard (exit 2); the untracked file survives" \
                                     || bad "[L1b] refusal text present but the untracked file is gone" ;;
    *) bad "[L1b] git clean line reads '${lineB:0:160}'" ;; esac
  case $lineC in "C: [not run: blocked by hook: "*) ok "[L1c] the foreign-repo gh write refused by the gh guard (JSON deny)" ;;
    *) bad "[L1c] gh line reads '${lineC:0:160}'" ;; esac
fi

# ---- [L2] negative control: no entry, no refusal ------------------------------------------------------
D2="$TMP/l2"; cell_plugin "$D2" '{"hooks":{}}'
launch "$D2" "/psscprobe:sk" --allowedTools Bash --plugin-dir "$D2/p"
txt2=$(skill_text "$D2")
if grep -q '^B: ' <<<"$txt2" && ! grep -q 'not run' <<<"$txt2" && [ ! -f "$D2/repo/untracked.txt" ]; then
  ok "[L2] without the entry the same skill runs git clean -fdx (control: [L1]'s refusals are this entry's)"
else
  bad "[L2] control did not run the line (untracked present: $([ -f "$D2/repo/untracked.txt" ] && echo yes || echo no))"; show "$D2"
fi

# ---- [L3] the whole plugin loads, six hooks more than without the block --------------------------------
registered() {  # <cell dir> → the "Registered N hooks" count from its debug log, or "fail:<why>"; reads only
  local d=$1
  if LC_ALL=C grep -a -q 'Failed to load' "$d/debug.log" 2>/dev/null; then echo "fail:$(LC_ALL=C grep -a -m1 -o 'Failed to load.\{0,120\}' "$d/debug.log")"; return; fi
  LC_ALL=C grep -a -o -E 'Registered [0-9]+ hooks' "$d/debug.log" 2>/dev/null | tail -1 | grep -o -E '[0-9]+' || echo "fail:no Registered line"
}
P_WITH="$TMP/plug-with"; P_WITHOUT="$TMP/plug-without"
cp -r "$REPO/dhx-plugin/plugins/dhx" "$P_WITH"; cp -r "$REPO/dhx-plugin/plugins/dhx" "$P_WITHOUT"
jq 'del(.hooks.PreSkillShellCommand)' "$MANIFEST" > "$P_WITHOUT/hooks/hooks.json"
mkdir -p "$TMP/l3a/repo" "$TMP/l3b/repo"
launch "$TMP/l3a" "hi" --plugin-dir "$P_WITH"; launch "$TMP/l3b" "hi" --plugin-dir "$P_WITHOUT"
n_with=$(registered "$TMP/l3a"); n_without=$(registered "$TMP/l3b")  # mkdir-gate: returns a count, creates nothing
case "$n_with$n_without" in *fail*) bad "[L3] load failed: with=$n_with without=$n_without" ;;
  *) [ $((n_with - n_without)) -eq 6 ] && ok "[L3] the plugin loads whole: $n_with hooks registered, $n_without without the block" \
                                        || bad "[L3] $n_with hooks with the block, $n_without without (expected a difference of 6)" ;; esac

echo "---"
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
