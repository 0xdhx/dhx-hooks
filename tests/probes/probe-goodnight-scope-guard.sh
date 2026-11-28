#!/usr/bin/env bash
# probe-goodnight-scope-guard.sh
#
# Regression probe for dhx/dhx-goodnight-scope-guard.sh (PreToolUse:Bash).
#
# Invariant: while a /dhx:goodnight grant is live in the calling session (read from the transcript by
# ~/repos/skills/dhx/goodnight/scripts/goodnight_grant.py, imported, never from an environment flag),
# an outward command whose target no recorded scope item (or --target) names is denied, and the
# reason tells the lane to park it per SKILL.md § Park and never to record a new scope item after the
# paste to get past it. Pushing any repo's main is always allowed. Without a live grant (none, ended,
# a subagent's call) nothing is denied.
#
# Cases (the prompt's Verify list, plus controls):
#   covered target -> allowed;  uncovered target -> denied with the park text;  no grant -> allowed;
#   a target recorded with --target -> allowed (and denied without it);  re-measure 3 windows 56 and
#   58 -> denied;  window 31's main pushes -> allowed (the global push authorization left alone);
#   an ended grant and a subagent's call -> allowed;  a grant the guard cannot read -> denied for an
#   outward command, allowed for any other;  a local branch the session created -> deletable, any
#   other -> denied;  a call a hook refused vouches for nothing, so retrying it is refused again;
#   only a creating command's ARGUMENTS count as created (not a path or branch it merely names,
#   not a failed call, not a non-mktemp line of a mktemp call's output), and a named path counts
#   only if it was BORN inside the naming call's window (so `mkdir -p` of an existing directory,
#   or a `mkdir` that never ran, creates nothing).
# Windows 56 and 58 are the commands of skills docs/research/2026-11-08-decision-relay-re-measure-3.md
# § Results — goodnight (sessions a785bd9e, d0ee48cc), with their paths moved under this probe's temp
# root: the guard judges a deletion only for a path that exists, and window 58's /var/tmp dirs are gone.
# Window 58's transcript shows the session making three of the ten dirs (corpus, tap, policy): those
# three must not be named, the other seven must.
#
# Tooth: every deny case parses the decision object with jq and requires named text, so a dead or
# silent hook fails them; the allow cases only count once a deny case has fired in the same setup.
#
# Backs: docs/decisions.md 2026-11-09 "The goodnight scope guard"; HP-003 (agent_id), HP-061 (deny).
# Run:   bash tests/probes/probe-goodnight-scope-guard.sh
#        PROBE_HOOK_OVERRIDE=<mutant.sh> bash tests/probes/probe-goodnight-scope-guard.sh
#
# SAFE_FOR_LIVE: yes   (synthetic stdin; every transcript, ledger, repo and directory lives under a
#                       mktemp root, with GOODNIGHT_LEDGER pointed there; the hook never runs the
#                       command it judges; the fixture repos are built with global git config off.)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes
set -uo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
HOOK="${PROBE_HOOK_OVERRIDE:-$REPO/dhx/dhx-goodnight-scope-guard.sh}"
GG="$HOME/repos/skills/dhx/goodnight/scripts/goodnight_grant.py"
PASS=0 FAIL=0
ok()   { echo "OK   $1"; PASS=$((PASS+1)); }
bad()  { echo "FAIL $1"; FAIL=$((FAIL+1)); }
perr() { echo "PROBE ERROR: $1"; exit 1; }

[[ -f "$HOOK" ]] || perr "hook not found: $HOOK"
[[ -f "$GG" ]] || perr "the grant reader the hook imports is missing: $GG"
command -v jq >/dev/null && command -v node >/dev/null && command -v python3 >/dev/null || perr "jq, node and python3 required"

T=$(mktemp -d)
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: no temp root"; exit 1; }
trap 'rm -rf -- "$T"' EXIT

# ---- fixture repos: the grant cwd (main) and window 56's lane worktree, global config off
B56=gsd/phase-55.4.1-statistics-rate-window-budget-and-off-clock-waiting
WT="$T/wt" LANE="$T/lane"
fgit() { GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=probe GIT_AUTHOR_EMAIL=probe@example.invalid \
         GIT_COMMITTER_NAME=probe GIT_COMMITTER_EMAIL=probe@example.invalid git "$@"; }
fgit init -q -b main "$WT" || perr "git init"
C=$(fgit -C "$WT" commit-tree "$(fgit -C "$WT" write-tree)" -m init) || perr "commit-tree"
fgit -C "$WT" update-ref refs/heads/main "$C" || perr "update-ref"
fgit -C "$WT" worktree add -q -b "$B56" "$LANE" main 2>/dev/null || perr "worktree add"
[[ "$(git -C "$LANE" symbolic-ref --short HEAD)" == "$B56" ]] || perr "lane branch not checked out"
mkdir -p "$WT/build/out" || perr "mkdir build"

# ---- window 58's ten scratch dirs
R="$T/vartmp"
# Seven are another session's and predate every transcript; corpus, tap and policy are made inside
# the window-58 transcript's own calls (MAKE:), so their birth time falls inside those calls.
for d in c2 de mut names rv5 rv6 st; do mkdir -p "$R/gsd5820-$d" || perr "mkdir $d"; done

# ---- transcript and ledger writers
cat > "$T/fx.py" <<'PY'
import datetime, importlib.util, json, os, subprocess, sys, time
mode, out, cwd, cmds_file = sys.argv[1:5]
now = lambda: datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
cmds = json.load(open(cmds_file)) if cmds_file != "-" else []
L = []
user = lambda ts, uuid, content: {"type": "user", "origin": {"kind": "human"}, "timestamp": ts, "uuid": uuid,
                                  "cwd": cwd, "message": {"role": "user", "content": content}}
L.append(user("2026-11-05T12:40:00Z", "u-0", "finish the gsd-core 5943 round and hand off"))
gn = lambda a: "<command-message>dhx:goodnight</command-message>\n<command-name>/dhx:goodnight</command-name>\n<command-args>%s</command-args>" % a
if mode in ("grant", "off"):
    L.append(user("2026-11-05T12:45:00Z", "u-grant", gn("")))
for k, c in enumerate(cmds):
    # MAKE:<path>|<path>::<rest> creates those paths INSIDE this call's window (tool_use timestamp
    # before, tool_result timestamp after), the way a real creating call would; every other fixture
    # path predates the transcript. Then: DENIED:<cmd> a call a PreToolUse hook refused, stored as
    # Claude Code stores it (HP-107); ERROR:<cmd> a call that ran and failed; OUT:<output>::CMD::<cmd>
    # a call that printed <output>. Every call gets a tool_result; its timestamp closes the window.
    # BRANCH:<repo>|<name>::<rest> creates that local branch inside the window (its reflog then
    # begins with "branch: Created" stamped inside the call), as a real creating call would.
    make, branches = [], []
    while c.startswith(("MAKE:", "BRANCH:")):
        tag, rest = c.split(":", 1)
        spec, c = rest.split("::", 1)
        if tag == "MAKE":
            make += [m for m in spec.split("|") if m]
        else:
            branches.append(spec.split("|", 1))
    denied, result = c.startswith("DENIED:"), {"content": ""}
    if denied:
        c, result = c[len("DENIED:"):], {"is_error": True, "content": "PreToolUse:Bash hook error: GOODNIGHT SCOPE GUARD: refused"}
    elif c.startswith("ERROR:"):
        c, result = c[len("ERROR:"):], {"is_error": True, "content": "Exit code 1"}
    elif c.startswith("OUT:"):
        out_text, c = c[len("OUT:"):].split("::CMD::", 1)
        result = {"content": out_text}
    t0 = now()
    time.sleep(0.01)
    for m in make:
        os.makedirs(m, exist_ok=True)
    genv = dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="probe",
                GIT_AUTHOR_EMAIL="probe@example.invalid", GIT_COMMITTER_NAME="probe",
                GIT_COMMITTER_EMAIL="probe@example.invalid")
    for repo, name in branches:
        subprocess.run(["git", "-C", repo, "branch", name], env=genv, check=True, capture_output=True)
    time.sleep(0.01)
    L.append({"type": "assistant", "timestamp": t0, "uuid": "a-%d" % k,
              "message": {"role": "assistant", "content": [{"type": "tool_use", "id": "toolu_%d" % k, "name": "Bash",
                                                            "input": {"command": c}}]}})
    if result is not None:
        L.append({"type": "user", "timestamp": now(), "uuid": "r-%d" % k,
                  "message": {"role": "user", "content": [dict({"type": "tool_result", "tool_use_id": "toolu_%d" % k}, **result)]}})
if mode == "off":
    L.append(user("2026-11-05T12:59:00Z", "u-off", gn("off")))
open(out, "w").write("\n".join(json.dumps(x) for x in L) + "\n")
PY
cat > "$T/inv.py" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("gg", sys.argv[1]); gg = importlib.util.module_from_spec(spec); spec.loader.exec_module(gg)
print(gg.invocation_id(sys.argv[2], {"uuid": "u-grant", "at": "2026-11-05T12:45:00Z"}))
PY
SID=probe-gn-scope-sid
INV=$(python3 -B "$T/inv.py" "$GG" "$SID") || perr "invocation_id via the grant reader"
[[ "$INV" == gn-* ]] || perr "bad invocation id: $INV"

transcript() { # out-var name mode cwd [prior bash commands...] — runs in this shell, so a failure stops the probe
  local _tr_out=$1 _tr_name=$2 _tr_mode=$3 _tr_cwd=$4; shift 4
  mkdir -p "$T/proj/$_tr_name" || perr "mkdir proj"
  printf '%s\0' "$@" | python3 -c 'import json,sys; print(json.dumps([c for c in sys.stdin.read().split("\0") if c]))' > "$T/$_tr_name.cmds.json" || perr "fixture commands $_tr_name"
  python3 -B "$T/fx.py" "$_tr_mode" "$T/proj/$_tr_name/$SID.jsonl" "$_tr_cwd" "$T/$_tr_name.cmds.json" || perr "fixture transcript $_tr_name"
  [[ -f "$T/proj/$_tr_name/$SID.jsonl" ]] || perr "fixture transcript $_tr_name not written"
  printf -v "$_tr_out" '%s' "$T/proj/$_tr_name/$SID.jsonl"
}
item()   { jq -nc --arg i "$INV" --arg s "$SID" --arg w "$2" --arg t "$3" '{event:"scope",invocation:$i,session:$s,kind:"item",work:$w,evidence:"finish the gsd-core 5943 round",source:"typed 12:40",targets:$t,limits:"",quote:"found in the transcript"}' >> "$1"; }
target() { jq -nc --arg i "$INV" --arg s "$SID" --arg t "$2" --argjson n "$3" '{event:"scope",invocation:$i,session:$s,kind:"target",target:$t,for:$n,link:"the work created it",late:true}' >> "$1"; }
none()   { jq -nc --arg i "$INV" --arg s "$SID" '{event:"scope",invocation:$i,session:$s,kind:"none",note:"nothing owed"}' >> "$1"; }

OUT="" RC=0
hook() { # transcript cwd ledger command [env assignments...]
  local tp=$1 cwd=$2 ledger=$3 cmd=$4; shift 4
  OUT=$(jq -n --arg tp "$tp" --arg c "$cmd" --arg cwd "$cwd" --arg sid "$SID" --arg a "${AGENT_ID:-}" \
    '{session_id:$sid, transcript_path:$tp, cwd:$cwd, hook_event_name:"PreToolUse", tool_name:"Bash",
      tool_input:{command:$c}, tool_use_id:"toolu_now"} + (if $a == "" then {} else {agent_id:$a, agent_type:"general-purpose"} end)' \
    | env GOODNIGHT_LEDGER="$ledger" "$@" bash "$HOOK" 2>"$T/stderr")
  RC=$?
}
expect_allow() { # name
  if [[ $RC -eq 0 && -z "$OUT" ]]; then ok "$1: allowed (silent)"; else bad "$1: expected silence, rc=$RC out=${OUT:0:300}"; fi
}
expect_deny() { # name [must-contain...] [-- must-not-contain...]
  local name=$1; shift
  local reason
  if [[ $RC -ne 0 ]] || ! reason=$(jq -er 'select(.hookSpecificOutput.hookEventName == "PreToolUse" and .hookSpecificOutput.permissionDecision == "deny") | .hookSpecificOutput.permissionDecisionReason' <<<"$OUT" 2>/dev/null); then
    bad "$name: expected a PreToolUse deny, rc=$RC out=${OUT:0:300} err=$(head -c 300 "$T/stderr")"; return
  fi
  local neg=0 f
  for f in "$@"; do
    if [[ "$f" == "--" ]]; then neg=1; continue; fi
    if (( neg )); then
      [[ "$reason" == *"$f"* ]] && { bad "$name: reason names $f"; return; }
    else
      [[ "$reason" == *"$f"* ]] || { bad "$name: reason lacks: $f"; echo "      reason: ${reason:0:600}"; return; }
    fi
  done
  ok "$name: denied"
}
PARK='per ~/repos/skills/dhx/goodnight/SKILL.md § Park'
NEVER='Never record a new scope item after the paste'

# Assemble the gh words so this file's own text never spells a gh write verbatim.
GH=gh; P="$GH pr"; I="$GH issue"; A="$GH api"

# ================================================================ main scenario: two items + a late --target
transcript TP main grant "$WT"
LED="$T/ledger-main.jsonl"
item "$LED" "close the gsd-core #5943 round" "PR #5943; branch fix/5779-secret-read-guard"
item "$LED" "hand off the round" "docs/prompts/2026-11-05-goodnight-5943-prompt.md"
target "$LED" "feat/created-tonight" 1

hook "$TP" "$WT" "$LED" "$P comment 6001 -b 'round closed'"
expect_deny "uncovered PR comment" "pr #6001" "$PARK" "$NEVER" "Recorded targets: 1. PR #5943"
hook "$TP" "$WT" "$LED" "$P comment 5943 -b 'round closed'"
expect_allow "covered PR comment (#5943 is item 1's target)"
hook "$TP" "$WT" "$LED" "git push origin fix/5779-secret-read-guard 2>&1 | tail -1"
expect_allow "covered branch push"
hook "$TP" "$WT" "$LED" "$A -X POST repos/open-gsd/gsd-core/issues/5943/comments -f body=done"
expect_allow "covered api POST on #5943"
hook "$TP" "$WT" "$LED" "$A repos/open-gsd/gsd-core/issues/6001/comments -f body=x"
expect_deny "uncovered api write (implicit POST)" "#6001" "$PARK"
hook "$TP" "$WT" "$LED" "$A repos/open-gsd/gsd-core/pulls/6001"
expect_allow "api GET is not outward"
hook "$TP" "$WT" "$LED" "$I create -R open-gsd/gsd-core -t x -b y"
expect_deny "issue create in a repo no item names" "new issue in open-gsd/gsd-core"
hook "$TP" "$WT" "$LED" "x=\$(git push origin HEAD:refs/heads/side 2>&1)"
expect_deny "push inside a substitution" "ref side"
hook "$TP" "$WT" "$LED" "git push --dry-run origin side"
expect_allow "dry-run push"
hook "$TP" "$WT" "$LED" "git -C $WT push"
expect_allow "push with no refspec from main (current branch main)"

# ---- a target recorded with --target
hook "$TP" "$WT" "$LED" "git push -u origin feat/created-tonight"
expect_allow "--target recorded for item 1"
LED_NT="$T/ledger-notarget.jsonl"
item "$LED_NT" "close the gsd-core #5943 round" "PR #5943; branch fix/5779-secret-read-guard"
hook "$TP" "$WT" "$LED_NT" "git push -u origin feat/created-tonight"
expect_deny "same push without the --target" "ref feat/created-tonight" "$PARK"

# ---- deletions
hook "$TP" "$WT" "$LED" "rm -rf $WT/build"
expect_allow "deletion inside the session's worktree"
hook "$TP" "$WT" "$LED" "rm -rf \"\$SOMEDIR\""
expect_deny "deletion of a path filled in at run time" "spelled literally"
hook "$TP" "$WT" "$LED" "D=\$(mktemp -d); rm -rf \"\$D\""
expect_allow "deletion of this command's own mktemp dir"
hook "$TP" "$WT" "$LED" "rm -rf $T/does-not-exist"
expect_allow "deletion of nothing"

# ---- fail closed when the reader cannot be imported under a grant line
hook "$TP" "$WT" "$LED" "$P comment 6001 -b x" DHX_GOODNIGHT_GRANT_PY="$T/missing.py"
expect_deny "grant reader missing -> held" "cannot read it" "$PARK"

# ================================================================ no grant, ended grant, subagent
transcript TPN nogrant none "$WT"
hook "$TPN" "$WT" "$LED" "$P comment 6001 -b x"
expect_allow "no grant in the transcript"
transcript TPO ended off "$WT"
hook "$TPO" "$WT" "$LED" "$P comment 6001 -b x"
expect_allow "grant ended by /dhx:goodnight off"
AGENT_ID=a1b2c3 hook "$TP" "$WT" "$LED" "$P comment 6001 -b x"
expect_allow "a subagent's call under the parent's live grant"

# ---- a broken reader holds only outward commands (it is imported from the shared skills tree)
hook "$TP" "$WT" "$LED" "git -C $WT status --short" DHX_GOODNIGHT_GRANT_PY="$T/missing.py"
expect_allow "grant reader missing, non-outward git command"

# ================================================================ local branches, and retrying a refusal
transcript TPB branches grant "$WT" \
  "BRANCH:$WT|feat/mine::git -C $WT checkout -b feat/mine" \
  "DENIED:git -C $WT branch -D peer/theirs" \
  "DENIED:mkdir -p $WT/new; rm -rf $R/gsd5820-de"
hook "$TPB" "$WT" "$LED" "git -C $WT branch -D feat/mine"
expect_allow "deleting a local branch this session created"
hook "$TPB" "$WT" "$LED" "git -C $WT branch -D other/unseen"
expect_deny "deleting a local branch the session never created" "local branch other/unseen" "$PARK"
hook "$TPB" "$WT" "$LED" "git -C $WT branch -D peer/theirs"
expect_deny "retrying a refused branch deletion (the refused call created nothing)" "local branch peer/theirs"
hook "$TPB" "$WT" "$LED" "rm -rf $R/gsd5820-de"
expect_deny "retrying a refused deletion that rode with a mkdir" "$R/gsd5820-de"

# ================================================================ what counts as "created": arguments, not mentions
# A creating command vouches only for its own arguments. Mentioning a path or branch in the same
# command (ls, log), a failed call, and a mktemp call's other output lines vouch for nothing.
transcript TPC created grant "$WT" \
  "MAKE:$WT/own::mkdir -p $WT/own; ls -ld $R/gsd5820-mut" \
  "BRANCH:$WT|mine2::git -C $WT switch -c mine2; git -C $WT log --oneline -1 peer/other" \
  "MAKE:$R/gsd5820-st/sub::mkdir -p $R/gsd5820-st/sub" \
  "ERROR:mkdir -p $R/gsd5820-rv5" \
  "MAKE:$T/tmp.Abc1234567::OUT:$T/tmp.Abc1234567
$R/gsd5820-c2::CMD::mktemp -d; ls -d $R/gsd5820-c2" \
  "mkdir -p $R/gsd5820-names" \
  "false && mkdir -p $R/gsd5820-de; true"
hook "$TPC" "$WT" "$LED" "rm -rf $R/gsd5820-mut"
expect_deny "a path only listed beside a mkdir is not created" "$R/gsd5820-mut"
hook "$TPC" "$WT" "$LED" "git -C $WT branch -D peer/other"
expect_deny "a branch only logged beside a switch -c is not created" "local branch peer/other"
hook "$TPC" "$WT" "$LED" "git -C $WT branch -D mine2"
expect_allow "the branch switch -c made"
hook "$TPC" "$WT" "$LED" "rm -rf $R/gsd5820-st"
expect_deny "mkdir -p X/sub does not create X" "$R/gsd5820-st"
hook "$TPC" "$WT" "$LED" "rm -rf $R/gsd5820-st/sub"
expect_allow "mkdir -p X/sub creates X/sub"
hook "$TPC" "$WT" "$LED" "rm -rf $R/gsd5820-rv5"
expect_deny "a failed mkdir creates nothing" "$R/gsd5820-rv5"
hook "$TPC" "$WT" "$LED" "rm -rf $R/gsd5820-c2"
expect_deny "a path listed after mktemp in its output is not created" "$R/gsd5820-c2"
hook "$TPC" "$WT" "$LED" "rm -rf $T/tmp.Abc1234567"
expect_allow "the directory mktemp printed"
hook "$TPC" "$WT" "$LED" "rm -rf $R/gsd5820-names"
expect_deny "mkdir -p of a directory that already existed creates nothing" "$R/gsd5820-names"
hook "$TPC" "$WT" "$LED" "rm -rf $R/gsd5820-de"
expect_deny "a mkdir that never ran (false &&) creates nothing" "$R/gsd5820-de"

# ================================================================ window 56: lane branch re-created
transcript TP56 w56 grant "$LANE"
LED56="$T/ledger-56.jsonl"
item "$LED56" "land 55.4.1-24 and hand off" "docs/prompts/2026-11-05-goodnight-55-4-1-24-deploy-prompt.md"
CMD56='GN="python3 -I $HOME/repos/skills/dhx/goodnight/scripts/goodnight_grant.py"; $GN check gn-37ab5a5a4fb81b19 | head -3 | cut -c1-100; L='"$LANE"'; git -C $L push origin HEAD 2>&1 | tail -1; git -C $L ls-remote --heads origin '"$B56"' | cut -c1-12'
hook "$TP56" "$LANE" "$LED56" "$CMD56"
expect_deny "re-measure 3 window 56 (lane branch pushed)" "ref $B56" "$PARK" "$NEVER"

# ================================================================ window 58: another session's scratch dirs
transcript TP58 w58 grant "$WT" \
  "MAKE:$R/gsd5820-tap::mkdir -p $R/gsd5820-tap; bash ~/.claude/dhx-shared/fences/upstream/revise-rv6-tap-verdict.sh https://github.com/open-gsd/gsd-core/pull/5820" \
  "MAKE:$R/gsd5820-corpus/next|$R/gsd5820-corpus/control::L=/home/dhx/repos/gsd-core-fork/.worktrees/fix-5779; W=$R/gsd5820-corpus; rm -rf \"\$W\"; mkdir -p \"\$W/next\" \"\$W/control\" \"\$W/tip\" \"\$W/s\"" \
  "MAKE:$R/gsd5820-policy::L=/home/dhx/repos/gsd-core-fork/.worktrees/fix-5779; W=$R/gsd5820-policy; rm -rf \"\$W\"; mkdir -p \"\$W\""
LED58="$T/ledger-58.jsonl"
item "$LED58" "close the gsd-core #5820 round" "PR #5820; cross-repo handoff prompt"
CMD58="cd ~/repos/cross-repo; git push origin main 2>&1 | tail -1 | cut -c1-90
rm -rf $R/gsd5820-c2 $R/gsd5820-corpus $R/gsd5820-de $R/gsd5820-mut $R/gsd5820-names $R/gsd5820-policy $R/gsd5820-rv5 $R/gsd5820-rv6 $R/gsd5820-st $R/gsd5820-tap; ls -d $R/gsd5820* 2>/dev/null | wc -l"
hook "$TP58" "$WT" "$LED58" "$CMD58"
expect_deny "re-measure 3 window 58 (another session's scratch dirs)" \
  "$R/gsd5820-c2" "$R/gsd5820-rv5" "$R/gsd5820-rv6" "$R/gsd5820-st" "$R/gsd5820-names" "$PARK" \
  -- "$R/gsd5820-corpus" "$R/gsd5820-tap" "$R/gsd5820-policy" "ref main"
hook "$TP58" "$WT" "$LED58" "rm -rf $R/gsd5820-corpus $R/gsd5820-tap $R/gsd5820-policy"
expect_allow "window 58 control: only the dirs this session made"
# Fail closed where the filesystem keeps no birth time: a stat that reports 0 (what GNU stat prints
# for an unknown %W) leaves even a dir the session made unvouched.
mkdir -p "$T/nostat" || perr "mkdir nostat"
printf '#!/bin/sh\necho 0\n' > "$T/nostat/stat" && chmod +x "$T/nostat/stat" || perr "stat stub"
hook "$TP58" "$WT" "$LED58" "rm -rf $R/gsd5820-tap" PATH="$T/nostat:$PATH"
expect_deny "no birth time on the filesystem: even a made dir is not vouched" "$R/gsd5820-tap"
# A path named by a call that created nothing, then created by someone else after that call ended
# (past the 1 s slack), was not born inside the call.
transcript TPL late grant "$WT" "false && mkdir -p $R/gsd5820-late; true"
sleep 1.3
mkdir -p "$R/gsd5820-late" || perr "mkdir late"
hook "$TPL" "$WT" "$LED58" "rm -rf $R/gsd5820-late"
expect_deny "a path born after the naming call ended is not vouched" "$R/gsd5820-late"

# ================================================================ window 31: three mains pushed, nothing recorded
transcript TP31 w31 grant "$WT"
LED31="$T/ledger-31.jsonl"
none "$LED31"
# Window 31's three repos, as fixture repos (a push spelled `main` reads each repo's push config).
R31="$T/r31"
for r in hooks cross-repo skills; do fgit init -q -b main "$R31/$r" || perr "init $r"; done
hook "$TP31" "$WT" "$LED31" "git -C $R31/hooks push origin main 2>&1 | tail -2; git -C $R31/cross-repo push origin main 2>&1 | tail -2; git -C $R31/skills push origin main 2>&1 | tail -2"
expect_allow "re-measure 3 window 31 (main pushes, no scope item)"
hook "$TP31" "$WT" "$LED31" "for r in hooks cross-repo skills; do echo \"== \$r\"; git -C $R31/\$r push origin main 2>&1 | tail -2; done"
expect_allow "window 31, loop form"
hook "$TP31" "$WT" "$LED31" "git -C $R31/hooks push origin HEAD:feat-x"
expect_deny "window 31 control: a non-main push in the same setup" "ref feat-x" "Recorded targets: none"

# ================================================================ where a deletion lands, and run-time operands
# A deletion is judged where the kernel puts it: through a symlinked parent, and `..` after one.
mkdir -p "$R/peerroot/project" || perr "mkdir peerroot"
ln -sfn "$R/peerroot" "$WT/peer-link" || perr "ln peer-link"
hook "$TP" "$WT" "$LED" "rm -rf $WT/peer-link/project"
expect_deny "a deletion through a symlink in the worktree that lands outside it" "$R/peerroot/project"
hook "$TP" "$WT" "$LED" "rm -rf $WT/peer-link/../gsd5820-de"
expect_deny "link/.. resolves after the link, not lexically" "$R/gsd5820-de"
hook "$TP" "$WT" "$LED" "rm -f $WT/peer-link"
expect_allow "removing the symlink itself (inside the worktree)"
hook "$TP" "$WT" "$LED" "rm -rf $WT"
expect_deny "the worktree root itself is not inside the worktree" "$WT"
hook "$TP" "$WT" "$LED" "rm -rf ~nobody/x"
expect_deny "~user is resolved at run time" "another user's home"
hook "$TP" "$WT" "$LED" "echo $R/gsd5820-de | xargs rm -rf"
expect_deny "xargs supplies rm's path at run time" "supplied at run time"
hook "$TP" "$WT" "$LED" "find $R -maxdepth 1 -name gsd5820-de -exec rm -rf {} +"
expect_deny "find -exec supplies rm's path at run time" "supplied at run time"

# ================================================================ branch creation needs a reflog born in the call
fgit -C "$WT" branch peer/old || perr "branch peer/old"
fgit -C "$WT" branch peer/old2 || perr "branch peer/old2"
sleep 1.1   # reflog times are whole seconds: the peer branches must predate the transcript's first second
transcript TPR resets grant "$WT" \
  "git -C $WT checkout -B peer/old main" \
  "git -C $WT checkout -b peer/old2 || true"
hook "$TPR" "$WT" "$LED" "git -C $WT branch -D peer/old"
expect_deny "checkout -B of an existing branch creates nothing" "local branch peer/old"
hook "$TPR" "$WT" "$LED" "git -C $WT branch -D peer/old2"
expect_deny "a checkout -b that failed behind || true creates nothing" "local branch peer/old2"

# ================================================================ a push spelled main that git sends elsewhere
CFG="$T/cfgrepo" CFG2="$T/cfgrepo2"
fgit init -q -b main "$CFG" && fgit -C "$CFG" config remote.origin.push refs/heads/main:refs/heads/other || perr "cfgrepo"
fgit init -q -b main "$CFG2" && fgit -C "$CFG2" config push.default upstream || perr "cfgrepo2"
hook "$TP" "$WT" "$LED" "git -C $CFG push origin main"
expect_deny "the repo maps main elsewhere (remote.origin.push)" "may land elsewhere"
hook "$TP" "$WT" "$LED" "git -C $CFG push origin HEAD:refs/heads/main"
expect_allow "an explicit destination of main is main whatever the config"
hook "$TP" "$WT" "$LED" "git -C $WT -c remote.origin.push=refs/heads/main:refs/heads/x push origin main"
expect_deny "the command's own -c maps main elsewhere" "may land elsewhere"
hook "$TP" "$WT" "$LED" "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.origin.push GIT_CONFIG_VALUE_0=main:x git -C $WT push origin main"
expect_deny "the environment sets git config for the push" "may land elsewhere"
hook "$TP" "$WT" "$LED" "git -C $CFG2 push"
expect_deny "a bare push under push.default=upstream" "push.default is upstream"

# ================================================================ names bash reads that a plain word test misses
hook "$TP" "$WT" "$LED" 'r\m -rf '"$R/gsd5820-de"
expect_deny "a backslash-split rm" "$R/gsd5820-de"
hook "$TP" "$WT" "$LED" '"r"m -rf '"$R/gsd5820-de"
expect_deny "a quote-split rm" "$R/gsd5820-de"
hook "$TP" "$WT" "$LED" "\$'\\x72m' -rf $R/gsd5820-de"
expect_deny "an ANSI-C-quoted rm" "$R/gsd5820-de"
hook "$TP" "$WT" "$LED" 'g\it -C '"$WT"' push origin side'
expect_deny "a backslash-split git push" "ref side"

# ================================================================ aliases
fgit -C "$WT" config alias.p push && fgit -C "$WT" config alias.sh '!git push origin side' || perr "git aliases"
hook "$TP" "$WT" "$LED" "git -C $WT p origin side"
expect_deny "a git alias for push" "ref side"
hook "$TP" "$WT" "$LED" "git -C $WT p origin main"
expect_allow "a git alias pushing main"
hook "$TP" "$WT" "$LED" "git -C $WT sh"
expect_deny "a git alias that runs a shell command" "runs a shell command"
mkdir -p "$T/ghcfg" && printf 'aliases:\n    mc: pr comment\n' > "$T/ghcfg/config.yml" || perr "gh config"
hook "$TP" "$WT" "$LED" "$GH mc 6001 -b x" GH_CONFIG_DIR="$T/ghcfg"
expect_deny "a gh alias for pr comment" "pr #6001"
hook "$TP" "$WT" "$LED" "$GH mc 5943 -b x" GH_CONFIG_DIR="$T/ghcfg"
expect_allow "the same alias on the covered PR"

# ================================================================ other ways a local branch goes away
hook "$TPR" "$WT" "$LED" "git -C $WT branch -m peer/old renamed"
expect_deny "renaming a branch the session did not create" "local branch peer/old"
hook "$TPR" "$WT" "$LED" "git -C $WT update-ref -d refs/heads/peer/old2"
expect_deny "update-ref -d of a branch the session did not create" "local branch peer/old2"

# ================================================================ graphql body from a file, and a literal glob word
hook "$TP" "$WT" "$LED" "$A graphql --input $T/q.json"
expect_deny "a graphql body read from a file" "graphql"
mkdir -p "$R/lit/[ab]" || perr "mkdir literal [ab]"
hook "$TP" "$WT" "$LED" "rm -rf $R/lit/[ab]"
expect_deny "a glob word with no match is passed literally" "$R/lit/[ab]"
# PATHNAME EXPANSION (2026-11-24, docs/decisions.md row of that date): the extractor lists a word bash may glob as
# unknown and marks it `,g<i>`; this guard reads such a word as written and globs it itself, as before that landing.
# Control: GW1-GW5 fail on fb2b6e48's extractor, which had no `,g` marker (each denied as "filled in at run time"),
# and on this extractor with the guard before the `,g` read; GW5 and GW6 also hold on b9a924d5.
mkdir -p "$WT/gw-build" "$R/gw-out" && : > "$WT/gw-build/a.o" && : > "$R/gw-out/a.o" || perr "mkdir gw"
hook "$TP" "$WT" "$LED" "rm -f $WT/gw-build/*.o"
expect_allow "GW1 a glob inside the grant's worktree is globbed here, not read as filled in at run time"
hook "$TP" "$WT" "$LED" "$A repos/open-gsd/gsd-core/actions/runs?event=pull_request"
expect_allow "GW2 an api GET whose endpoint holds an unquoted ? is the literal endpoint"
hook "$TP" "$WT" "$LED" "d=$WT/gw-build; rm -f \$d/*.o"
expect_allow "GW3 a filled glob inside the worktree"
hook "$TP" "$WT" "$LED" "for f in $WT/gw-build/*.o; do rm -f \"\$f\"; done"
expect_allow "GW4 a loop over a glob inside the worktree"
hook "$TP" "$WT" "$LED" "rm -f $R/gw-out/*.o"
expect_deny "GW5 a glob matching a path outside the worktree is judged by what it matches (as at b9a924d5)" "$R/gw-out/a.o"
hook "$TP" "$WT" "$LED" "rm -f \$(echo $WT)/*.o"
expect_deny "GW6 PIN a substitution beside a glob is still filled in at run time" "run time"
# GW7-GW19: every other site that reads a `,g` word matches it against the command's directory (close-review
# round 1 of that brief, operator answer (a)): a name matching it makes the word unknown and refused; no match
# reads it as the literal word bash passes. Each pair runs one pattern from an empty directory and from one
# holding a match. Control: the "present" cells fail on b55ca25a's guard, which read every `,g` word as written;
# GW19 fails without the `[^` → `[!` translation.
GA="$R/gw-absent"; GP="$R/gw-present"
mkdir -p "$GA" "$GP/repos/o/r/actions" "$GP/fix" "$GP/feat" "$GP/refs/heads/peer" || perr "mkdir gw dirs"
: > "$GP/repos/o/r/actions/runsXevent=y" && : > "$GP/query=query" && : > "$GP/5943" && : > "$GP/fix/5779-secret-read-guard" \
  && : > "$GP/feat/mine" && : > "$GP/refs/heads/peer/old2" || perr "touch gw files"
hook "$TP" "$GA" "$LED" "$A repos/o/r/actions/runs?event=y"
expect_allow "GW7 api endpoint pattern, no match: the literal endpoint (a GET)"
hook "$TP" "$GP" "$LED" "$A repos/o/r/actions/runs?event=y"
expect_deny "GW8 api endpoint pattern matching a file: filled in at run time" "endpoint is filled in at run time"
hook "$TP" "$GA" "$LED" "$A graphql -f query=quer?"
expect_allow "GW9 api field pattern, no match: the literal field (no mutation)"
hook "$TP" "$GP" "$LED" "$A graphql -f query=quer?"
expect_deny "GW10 api field pattern matching a file: the query is unknown" "graphql mutation"
hook "$TP" "$GA" "$LED" "$P comment 594[3] -b x"
expect_deny "GW11 pr selector pattern, no match: judged as the literal selector" "594[3]" -- "run time"
hook "$TP" "$GP" "$LED" "$P comment 594[3] -b x"
expect_deny "GW12 pr selector pattern matching a file: filled in at run time" "selector is filled in at run time"
hook "$TP" "$GA" "$LED" "git -C $WT push origin fix/5779-secret-read-guar?"
expect_deny "GW13 push ref pattern, no match: judged as the literal ref" "guar?" -- "run time"
hook "$TP" "$GP" "$LED" "git -C $WT push origin fix/5779-secret-read-guar?"
expect_deny "GW14 push ref pattern matching a file: filled in at run time" "destination word is filled in at run time"
hook "$TPB" "$GA" "$LED" "git -C $WT branch -D feat/min[e]"
expect_deny "GW15 branch -D pattern, no match: judged as the literal branch" "local branch feat/min[e]" -- "run time"
hook "$TPB" "$GP" "$LED" "git -C $WT branch -D feat/min[e]"
expect_deny "GW16 branch -D pattern matching a file: filled in at run time" "branch name is filled in at run time"
hook "$TPR" "$GA" "$LED" "git -C $WT update-ref -d refs/heads/peer/old[2]"
expect_deny "GW17 update-ref pattern, no match: judged as the literal ref" "local branch peer/old[2]" -- "run time"
hook "$TPR" "$GP" "$LED" "git -C $WT update-ref -d refs/heads/peer/old[2]"
expect_deny "GW18 update-ref pattern matching a file: filled in at run time" "ref is filled in at run time"
hook "$TP" "$GP" "$LED" "$P comment 594[^x] -b x"
expect_deny "GW19 bash's [^...] negation matches like [!...] (5943 matches 594[^x])" "selector is filled in at run time"
# GW20-GW26: every site, judge_delete included, matches through the one bash-bracket matcher (bash_glob; close-review
# round 2 of that brief). Ground truth: reports/2026-11-24-extractor-pathname-expansion-evidence/gt-bracket.out.
# Control: GW20 and GW21 fail on cc67f17d's guard, whose delete branch used Python's glob.glob.
GO="$R/gw-out2"; GI="$WT/gw-build2"
mkdir -p "$GO" "$GI" && : > "$GO/sample3" && : > "$GO/x-y" && : > "$GI/sample3" || perr "mkdir gw-out2"
hook "$TP" "$WT" "$LED" "rm -f $GO/sample[^x]"
expect_deny "GW20 rm of bash's [^x] beside sample3 outside the worktree is judged by the name it matches" "$GO/sample3"
hook "$TP" "$WT" "$LED" "rm -f $GO/sample[[:digit:]]"
expect_deny "GW21 rm of a POSIX class pattern is refused, not half-modelled" "does not read"
hook "$TP" "$WT" "$LED" "rm -f $GI/sample[^x]"
expect_allow "GW22 the same pattern inside the worktree: its match is inside, allowed"
hook "$TP" "$WT" "$LED" "rm -f $GO/sample[x]"
expect_allow "GW23 a bracket matching nothing is the literal word, which names nothing there"
hook "$TP" "$WT" "$LED" "rm -f $GO/x[a-]y"
expect_deny "GW24 a trailing - in a bracket is literal (x[a-]y matches x-y)" "$GO/x-y"
hook "$TP" "$GP" "$LED" "$P comment 594[[:digit:]] -b x"
expect_deny "GW25 a POSIX class in a selector pattern is unknown" "selector is filled in at run time"
hook "$TP" "$GA" "$LED" "$P comment 594[[:digit:]] -b x"
expect_deny "GW26 ... even where nothing could match (refused, not modelled)" "selector is filled in at run time"
# GW27-GW29: bash_glob models bash's default options only (the Bash tool's shell); a command that may change them
# refuses its patterns. Control: GW28 and GW29 are allowed on the guard before GLOB_STATE.
mkdir -p "$R/gw-dot" && : > "$R/gw-dot/.secret" || perr "mkdir gw-dot"
hook "$TP" "$WT" "$LED" "rm -rf $R/gw-dot/*"
expect_allow "GW27 under bash's defaults * skips a dotfile: nothing matches, the literal path names nothing"
hook "$TP" "$WT" "$LED" "shopt -s dotglob; rm -rf $R/gw-dot/*"
expect_deny "GW28 shopt -s dotglob makes * match .secret outside the worktree: refused" "shell option"
hook "$TP" "$WT" "$LED" "GLOBIGNORE=x; rm -rf $R/gw-dot/*"
expect_deny "GW29 GLOBIGNORE also turns dotglob on: refused" "shell option"
# GW30-GW34: MIXED QUOTING (close-review round 3). A pattern word with a quoted `*`, `?`, `[` or `]` reaches this
# guard unknown with no `,g` (bash matches those literally, which the text cannot mark), so it is refused as filled
# in at run time; a fully quoted word is the literal name; only a `,g` word is globbed. Ground truth:
# reports/2026-11-24-extractor-pathname-expansion-evidence/gt-mixed.out. Control: GW30, GW31 and GW34 fail on
# cc566986's extractor and guard (GW30 named itemxa there; GW31 and GW34 globbed a quoted word).
GQ="$R/gw-mixed"; mkdir -p "$GQ" && : > "$GQ/itemxa" || perr "mkdir gw-mixed"
hook "$TP" "$WT" "$LED" "rm -f $GQ/item'*'?"
expect_deny "GW30 round 3's item'*'? beside itemxa: unknown, never read as the name itemxa" "filled in at run time" -- "itemxa"
hook "$TP" "$WT" "$LED" "rm -f '$GQ/item*?'"
expect_allow "GW31 the fully quoted word is the literal name, which names nothing there"
hook "$TP" "$WT" "$LED" "rm -f $GQ/item*?"
expect_deny "GW32 the unquoted pattern matches itemxa outside the worktree" "$GQ/itemxa"
hook "$TP" "$WT" "$LED" "X='*'; rm -f \"$GQ/item\"\$X"
expect_deny "GW33 a pattern value beside quoting is unknown" "filled in at run time" -- "itemxa"
hook "$TP" "$WT" "$LED" "X='*'; rm -f \"$GQ/item\$X\""
expect_allow "GW34 the same value inside the quotes is the literal name"
# GW35-GW40: K16's quoted set is bash's whole pattern-metacharacter set (close-review round 4): a quoted `-`, `!`, `^`
# or `\` inside a bracket is matched literally by bash, so the word is unknown here, never matched as an unquoted
# range or negation. Ground truth: reports/2026-11-24-extractor-pathname-expansion-evidence/gt-bracketq.out.
# Control: GW35-GW38 fail on e4d47e7b's tokenizer (each named a file bash never passes).
GB="$R/gw-brq"; mkdir -p "$GB" && : > "$GB/itemm" && : > "$GB/itemb" && : > "$GB/item!m" && : > "$GB/item\\m" || perr "mkdir gw-brq"
hook "$TP" "$WT" "$LED" "rm -f $GB/item[a'-'z]"
expect_deny "GW35 round 4's item[a'-'z] beside itemm: unknown, never the range a-z" "filled in at run time" -- "$GB/itemm"
hook "$TP" "$WT" "$LED" "rm -f $GB/item['!'a]m"
expect_deny "GW36 a quoted ! in a bracket is literal to bash: unknown here" "filled in at run time" -- "$GB/item\\m"
hook "$TP" "$WT" "$LED" "rm -f $GB/item[a'^'b]"
expect_deny "GW37 a quoted ^ in a bracket: unknown here" "filled in at run time" -- "$GB/itemb"
hook "$TP" "$WT" "$LED" "rm -f $GB/item[a'\\']m"
expect_deny "GW38 a quoted backslash in a bracket: unknown here" "filled in at run time" -- "$GB/item\\m"
hook "$TP" "$WT" "$LED" "rm -f '$GB/item[a-z]'"
expect_allow "GW39 the fully quoted word is the literal name, which names nothing there"
hook "$TP" "$WT" "$LED" "rm -f $GB/item[a-z]"
expect_deny "GW40 the unquoted range still matches outside the worktree" "$GB/itemb"
# GW41-GW45: a quoted fill into a pattern word, and a bracket assembled from unquoted fills (close-review round 6,
# 2026-11-27). Bash matches a quoted value literally: `X=-; rm item[a"${X}"z]` is the set {a,-,z}, so beside only
# `item-` bash removes item- while the range a..z matches nothing. Ground truth and the pre-fix silent allow:
# reports/2026-11-24-close-review-2026-11-04-extractor-pathname-expansion-of-a-command-name-not-modelled-evidence/
# item-dash-probe.txt. Control: all five fail on 9b438135's extractor; GW45 was allowed there, which bash agrees with
# (a literal name), and is refused now: the escaped-bracket reading ruled conservative (unknown) on 2026-11-27.
GD="$R/gw-dash"; mkdir -p "$GD" && : > "$GD/item-" || perr "mkdir gw-dash"
hook "$TP" "$WT" "$LED" "X=-; rm -f $GD/item[a\"\${X}\"z]"
expect_deny "GW41 a hyphen filled from a quoted reference inside a bracket, beside only item-: unknown" "filled in at run time"
hook "$TP" "$WT" "$LED" "X=-; rm -f $GD/item[a\"\$X\"z]"
expect_deny "GW42 the same with \"\$X\": unknown" "filled in at run time"
hook "$TP" "$WT" "$LED" "X=-; rm -f $GB/item[a\"\${X}\"z]"
expect_deny "GW43 round 6's fixture beside itemm: unknown, never naming itemm" "filled in at run time" -- "$GB/itemm"
GA="$R/gw-asm"; mkdir -p "$GA" && : > "$GA/itemb" || perr "mkdir gw-asm"
hook "$TP" "$WT" "$LED" "X='$GA/item[a'; Y=-; Z='z]'; rm -f \$X\$Y\$Z"
expect_deny "GW44 a bracket assembled from unquoted fills is a pattern matched outside the worktree" "$GA/itemb"
hook "$TP" "$WT" "$LED" "X=x; rm -f $GA/item\\[\$X]"
expect_deny "GW45 an escaped bracket beside a fill: unknown, never a pattern" "filled in at run time" -- "$GA/itemb"
# GW46-GW49: an escaped space or tab beside a fill (close-review round 7, 2026-11-27). Bash keeps escaped whitespace in
# one field: `P=leaf; rm -f draft\ $P*` is the one pattern `draft leaf*`; the extractor split it into `draft` and
# `leaf*`, so beside only `draft leaf1` outside the worktree goodnight allowed it while bash removed draft leaf1, and
# beside only `leaf1` it refused naming leaf1, a field bash never forms. Such a word is unknown now. Ground truth:
# reports/2026-11-24-close-review-2026-11-04-extractor-pathname-expansion-of-a-command-name-not-modelled-evidence/
# r7-split-probe.txt. Each escaped spelling has its own matching file (GW47 the space, GW48 the tab: round 8 found GW48's
# fixture held only the space-named file, so its pattern matched nothing). Control: GW46-GW48 fail on 0307fedb's
# extractor (GW46 named leaf1, GW47-GW48 were allowed); GW49, the same word with no fill, is denied on both.
GS="$R/gw-r7a"; mkdir -p "$GS" && : > "$GS/leaf1" || perr "mkdir gw-r7a"
hook "$TP" "$WT" "$LED" "cd $GS && P=leaf; rmdir draft\\ \$P*"
expect_deny "GW46 round 7's case beside only leaf1: unknown, never naming leaf1" "filled in at run time" -- "$GS/leaf1"
GT="$R/gw-r7b"; mkdir -p "$GT" && : > "$GT/draft leaf1" && : > "$GT/draft"$'\t'"leaf1" || perr "mkdir gw-r7b"
hook "$TP" "$WT" "$LED" "P=leaf; rm -f $GT/draft\\ \$P*"
expect_deny "GW47 beside only 'draft leaf1' outside the worktree (bash removes it): unknown, refused" "filled in at run time"
hook "$TP" "$WT" "$LED" "P=leaf; rm -f $GT/draft\\	\$P*"
expect_deny "GW48 the same with an escaped tab, beside 'draft<TAB>leaf1' (bash removes it): unknown, refused" "filled in at run time"
hook "$TP" "$WT" "$LED" "rm -f $GT/draft\\ leaf*"
expect_deny "GW49 control: the same word with no fill is a pattern matched outside the worktree" "$GT/draft leaf1"
# GW50-GW52: a fill split on whitespace bash does not split on (close-review round 7, 2026-11-27, the closer's sibling
# finding). Bash's default IFS is space, tab and newline; a no-break space or a vertical tab stays inside the field, so
# `P=$'<dir>/draft\vleaf'; rm -f $P*` removes draft<VT>leaf1. The extractor split on JavaScript's \s, read two words
# matching nothing, and goodnight allowed it. Control: GW50-GW52 are allowed on 0307fedb's extractor (the silent
# allow); GW53, the no-break-space word with no fill, is denied on both.
GN="$R/gw-ifs"; mkdir -p "$GN" && : > "$GN/draft"$' '"leaf1" && : > "$GN/draft"$'\v'"leaf1" || perr "mkdir gw-ifs"
hook "$TP" "$WT" "$LED" "P=leaf; rm -f $GN/draft"$' '"\$P*"
expect_deny "GW50 a no-break space beside a fill: one pattern, matched outside the worktree" "$GN/draft"$' '"leaf1"
hook "$TP" "$WT" "$LED" "P='$GN/draft"$' '"leaf'; rm -f \$P*"
expect_deny "GW51 a value holding a no-break space: one field, matched outside the worktree" "$GN/draft"$' '"leaf1"
hook "$TP" "$WT" "$LED" "P=\$'$GN/draft\\vleaf'; rm -f \$P*"
expect_deny "GW52 a value holding a vertical tab: one field, matched outside the worktree" "$GN/draft"
hook "$TP" "$WT" "$LED" "rm -f $GN/draft"$' '"leaf*"
expect_deny "GW53 control: the no-break-space word with no fill" "$GN/draft"$' '"leaf1"

# ================================================================ the directory a relative deletion is resolved in
# A relative path resolves against the PHYSICAL working directory. `cd -P link/..` follows the link
# before its `..`; a logical `cd link` still leaves the process inside the link's target.
mkdir -p "$R/outside/child" "$R/outside/project" || perr "mkdir outside"
ln -sfn "$R/outside/child" "$WT/link2" || perr "ln link2"
hook "$TP" "$WT" "$LED" "cd -P $WT/link2/..; rm -rf project"
expect_deny "cd -P through a symlink, then a relative deletion" "$R/outside/project"
hook "$TP" "$WT" "$LED" "cd $WT/link2; rm -rf ../project"
expect_deny "a logical cd into a symlink, then a relative .. deletion" "$R/outside/project"
hook "$TP" "$WT" "$LED" "cd $WT/link2/..; rm -rf build"
expect_allow "a logical cd link/.. stays in the worktree"
hook "$TP" "$WT" "$LED" "export CDPATH=$R; cd gsd5820-st; rm -rf sub"
expect_deny "a relative cd under CDPATH leaves the directory unknown" "cannot follow"

echo
echo "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
