#!/usr/bin/env bash
# extractor-candidate-verify.sh — the full battery for a candidate shell extractor (dhx/lib/), run before
# it lands. Promoted 2026-10-13 from the 2026-10-12 resolveHead arc's saved harness
# (reports/2026-10-12-presteer-extractor-resolvehead-evidence/harness/), which hardcoded a deleted job dir.
#
#   scripts/extractor-candidate-verify.sh --base <git rev> --cand <lib dir> --corpus <calls.jsonl>
#        [--shapes <shapes.jsonl>] [--overlay <dir>] [--plants <plants.jsonl>] [--settings <settings.json>]
#        [--scratch <dir>] [--jobs N] [--strict]
#
# TREES. Every hook runs from a `git archive` of --base (dhx scripts config dhx-plugin tests):
#   base  the archive as is — the reference every verdict is compared against;
#   cand  the archive, --cand's files copied over dhx/lib/, then --overlay's files (a dir mirroring
#         repo-relative paths: new probe cells, a guard-script edit) copied over the whole tree;
#   neg   the cand tree with base's dhx/lib/ put back — the negative control: the candidate's probes run
#         against the lib they are meant to fail on.
# Every consumer finds its lib relative to its own path (the git guard, the scope guard, gh-issue-write,
# the key-read guard and deny-rules.js), so a tree runs its own lib and nothing else. The live hooks
# (~/.claude/hooks/) are never run.
#
# CHECKS.
#   1 shapes   Each shape (default tests/extractor-verify/shapes.jsonl) through the git guard and the scope
#              guard in both trees: a shape base refuses (git guard rc 2; scope guard permissionDecision
#              deny) and cand allows is a FAILURE. Then the deny re-evaluator under both
#              tests/extractor-verify/deny-fixture*.json: every verdict move is listed in both directions, to
#              be classified by the caller against bash. A shape carrying "expect": "guard-block" that cand's
#              git guard allows is a FAILURE. Under --strict a deny move base refuses -> cand allows is a
#              FAILURE too (no consumer less strict on any shape; brief 5's AC-3). Every move in any consumer
#              is written to <scratch>/moves.tsv (consumer, base, cand, cwd, the shape's "bash" tag, command)
#              and printed with its tag, so each is classified against its real-bash outcome.
#   2 probes   The six consumer probes in each tree, each under a short private TMPDIR (a probe's reason
#              text can embed its temp path, and a long one breaks the 76-column width cells). cand must
#              be all green (FAILURE otherwise); neg's failures are the FIX cells, base's counts are the
#              "before" column. probe-shell-oracle.js is not run here: it reads lib files out of git
#              history, which an archive does not carry — run it on the live tree after landing.
#   3 corpus   scripts/deny-reeval-corpus-diff.js base lib vs cand lib under --settings (default: the live
#              user settings); a watchdog hit is a FAILURE. Then the cost on the candidate's slowest
#              call: evaluate() timed inside a fresh process (cold; node startup excluded), median of 5.
#   4 replays  Every corpus call whose stream differs, base lib vs cand lib, compared byte for byte
#              (scripts/extractor-stream-split.js, run from this script's own repo, no pre-scan): the exact
#              --scoped bytes (`cliScoped`: SCOPED_OPTIONS through encodeScoped with overflow, budget, joins and
#              cdpath) for the git guard and the goodnight scope guard, the whole --json object (`cliJson`: the
#              ten-field pick plus opaque, joins, cdpath) for the scope guard and gh-issue-write, gh-issue-write's
#              in-process `{ fillTopLevel: true }` extraction (its paired fallback, 2026-11-29) for it too, and the whole
#              in-process extraction under the key-read guard's exported FILLED_OPTIONS for that guard; a lib
#              older than those exports is read through the CLI's inline form of 2026-11-24, a guard older
#              than its export through the K13 option set of that date. Each such call is replayed through its
#              hooks, base tree vs cand tree, each in its recorded cwd. Every rc / permissionDecision move is
#              printed. The key-read guard runs under --settings (DHX_DENY_SETTINGS; no managed dir), since it
#              runs the deny re-evaluator first. The goodnight scope guard judges only under a live grant, so
#              its replays run against one built in scratch (a transcript holding a /dhx:goodnight grant line,
#              a ledger with one scope item, targets `PR #1; branch xv-fixture-only`, so a plant can reach an
#              allowed push), read by the live
#              ~/repos/<skills-monorepo>/dhx/goodnight/scripts/goodnight_grant.py (DHX_GOODNIGHT_GRANT_PY overrides; a
#              missing one is a FAILURE). NOT REPLAYED: the blocked-fetch gate (dhx/dhx-blocked-fetch-gate.js,
#              `fetchTargets`: { fillTopLevel, oneReading }). It is a Stop / SubagentStop advisory that blocks
#              a stop at most once per human turn and never refuses a tool call; its verdict turns on a
#              fetch's OUTPUT (a 401/403/429/503 in a status position), which the corpus does not carry, so a
#              replay would judge an invented result, not the call; and the gate reads stdin at load, so its
#              option set cannot be read by require. Its probe (probe-blocked-fetch-gate.js) is the check.
#              A replay is REPORTED only when its plant (--plants, one or more per hook) moves through the same driver; a missing or
#              unmoved plant marks that replay UNVERIFIED, a FAILURE (a replay that cannot move proves
#              nothing). A plant is SEMANTIC (base tree vs cand tree: the change itself moves it) unless it
#              carries "via": "no-extractor", a WIRING plant: cand tree vs the cand tree with
#              dhx/lib/shell-commands.js removed. A wiring plant proves only that the driver reaches the
#              candidate's lib; use it for a hook no shape of the change can move, and the summary says so.
#              It must be a call the hook's own fallback misses, or it cannot move: a bare `git reset --hard`,
#              `rm -rf src` or `gh issue create` is judged the same without the lib (2026-11-23, three such
#              plants left a run UNVERIFIED). Ones that move: guard `bash -c 'git reset --hard'`, scope
#              `bash -c 'rm -rf src'`, gh a REST GET beside a read-only `gh api graphql … -F owner=…` (the
#              whole-command fallback credits the -F to the GET and denies; the extractor reads each call),
#              goodnight any call it reaches (`git status`: without the extractor it denies under the grant).
#              A semantic goodnight plant needs a move in the decision, not the reason: both trees deny an
#              uncovered target, so aim at the recorded one (2026-11-24, base 8594ff5e vs 08ef1f19:
#              `X=xv-fixture-only; git push origin ${X:-"}"}` is denied by base, ref `xv-fixture-only"}`, and
#              allowed by the candidate).
#              The key-read guard has no no-extractor path: it requires the lib at load, so without it every
#              call fails (rc 1) and a wiring plant moves on anything, proving only that the driver ran the
#              tree's guard. Give it a SEMANTIC plant: a filled value the change reads differently
#              (`cat ${x:-<secret>}`-shaped, the guard's FILLED VALUES header), or, on a base whose guard
#              predates K13, a call the change moves through the deny re-evaluator under --settings.
#   5 determinism  Every differing call extracted twice under each option set (the cand lib's
#              SCOPED_OPTIONS, else the CLI's of 2026-11-24; the cand tree's key-read guard's FILLED_OPTIONS,
#              else K13's of that date; and the default): unstable outputs or a head-splice marker
#              (__dhx_rest_) in any output is a FAILURE.
#
# SHAPE / PLANT FORMAT. JSONL, one object per line: {"cwd": <dir>, "c": <command>} (plants add
# "hook": "guard"|"scope"|"gh"|"keyread"|"goodnight", optionally "via": "no-extractor"; shapes may add "bash": <its real-bash outcome>,
# printed beside every move, and "expect": "guard-block"). In cwd and c, a leading `~` and these tokens are substituted:
#   @SHARED@ a declared shared primary ({"shared_primary": true}), @SOLO@ a plain repo, @LANE@ a worktree
#   of @SHARED@, @NOREPO@ a plain dir — built like tests/probes/probe-git-destructive-guard.sh's fixture —
#   and @RULEB@ a repo whose .claude/bash-scope-guard.json turns on the scope guard's recursive-rm rule
#   (artifact_names: build), holding a src/ dir.
# A cwd that does not exist is replaced by /tmp (as the 2026-10-12 replays did).
#
# OUTPUT. Each check's detail, then one `== summary` block; logs stay in the scratch dir (printed). Exit 0
# all checks pass, 1 any FAILURE, 2 usage / setup. Read-only for the repo; hooks only inspect, and the
# replay payloads carry no session_id (the goodnight scope guard's carry the scratch grant's; that guard only reads its
# ledger), so gh-issue-write's audit branch is unreachable.
#
# The corpus is raw session command text: generate it into scratch, never commit it
# (python3 -I scripts/bash-call-corpus.py --days 60 --out <scratch>/corpus.jsonl).
set -uo pipefail

usage() { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
H=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)
BASE= CAND= CORPUS= SHAPES="$H/tests/extractor-verify/shapes.jsonl" OVERLAY= PLANTS= SETTINGS= SCRATCH= JOBS= STRICT=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --base) BASE=${2-}; shift 2 ;;
    --cand) CAND=${2-}; shift 2 ;;
    --corpus) CORPUS=${2-}; shift 2 ;;
    --shapes) SHAPES=${2-}; shift 2 ;;
    --overlay) OVERLAY=${2-}; shift 2 ;;
    --plants) PLANTS=${2-}; shift 2 ;;
    --settings) SETTINGS=${2-}; shift 2 ;;
    --scratch) SCRATCH=${2-}; shift 2 ;;
    --jobs) JOBS=${2-}; shift 2 ;;
    --strict) STRICT=1; shift ;;
    -h|--help) usage ;;
    *) echo "extractor-candidate-verify: unknown argument '$1'" >&2; usage ;;
  esac
done
[[ -n "$BASE" && -n "$CAND" && -n "$CORPUS" ]] || { echo "extractor-candidate-verify: --base, --cand and --corpus are required" >&2; usage; }
BASE_SHA=$(git -C "$H" rev-parse --verify -q "$BASE^{commit}") || { echo "extractor-candidate-verify: --base '$BASE' is not a commit" >&2; exit 2; }
[[ -f "$CAND/shell-commands.js" ]] || { echo "extractor-candidate-verify: --cand '$CAND' holds no shell-commands.js" >&2; exit 2; }
[[ -s "$CORPUS" ]] || { echo "extractor-candidate-verify: --corpus '$CORPUS' is missing or empty" >&2; exit 2; }
[[ -s "$SHAPES" ]] || { echo "extractor-candidate-verify: --shapes '$SHAPES' is missing or empty" >&2; exit 2; }
[[ -z "$OVERLAY" || -d "$OVERLAY" ]] || { echo "extractor-candidate-verify: --overlay '$OVERLAY' is not a directory" >&2; exit 2; }
[[ -z "$PLANTS" || -s "$PLANTS" ]] || { echo "extractor-candidate-verify: --plants '$PLANTS' is missing or empty" >&2; exit 2; }
SETTINGS=${SETTINGS:-$(readlink -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json")}
[[ -f "$SETTINGS" ]] || { echo "extractor-candidate-verify: settings '$SETTINGS' not found" >&2; exit 2; }
CAND=$(cd "$CAND" && pwd); CORPUS=$(readlink -f "$CORPUS"); SHAPES=$(readlink -f "$SHAPES")
[[ -n "$PLANTS" ]] && PLANTS=$(readlink -f "$PLANTS")
[[ -n "$OVERLAY" ]] && OVERLAY=$(cd "$OVERLAY" && pwd)
if [[ -z "$SCRATCH" ]]; then
  SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/extractor-verify.XXXXXX") || { echo "extractor-candidate-verify: mktemp failed" >&2; exit 2; }
else
  mkdir -p "$SCRATCH" && SCRATCH=$(cd "$SCRATCH" && pwd) || exit 2
  [[ -z "$(ls -A "$SCRATCH")" ]] || { echo "extractor-candidate-verify: --scratch '$SCRATCH' is not empty" >&2; exit 2; }
fi
S=$SCRATCH
FAIL=()

# ── trees ──────────────────────────────────────────────────────────────────────────────────────────────
for t in base cand neg nox; do
  mkdir -p "$S/$t" && git -C "$H" archive "$BASE_SHA" dhx scripts config dhx-plugin tests | tar -x -C "$S/$t" \
    || { echo "extractor-candidate-verify: git archive into $S/$t failed" >&2; exit 2; }
done
cp -p "$CAND"/*.js "$S/cand/dhx/lib/"
[[ -n "$OVERLAY" ]] && cp -rp "$OVERLAY"/. "$S/cand/"
cp -rp "$S/cand"/. "$S/neg/" && rm -rf "$S/neg/dhx/lib" && cp -rp "$S/base/dhx/lib" "$S/neg/dhx/lib"
mkdir -p "$S/nox" && cp -rp "$S/cand"/. "$S/nox/" && rm -f "$S/nox/dhx/lib/shell-commands.js"   # wiring plants only
cmp -s "$S/base/dhx/lib/shell-commands.js" "$S/cand/dhx/lib/shell-commands.js" \
  && cmp -s "$S/base/dhx/lib/shell-tokenize.js" "$S/cand/dhx/lib/shell-tokenize.js" \
  && cmp -s "$S/base/dhx/lib/deny-rules.js" "$S/cand/dhx/lib/deny-rules.js" \
  && echo "note: the candidate lib is byte-identical to base's — every diff below is vacuous" >&2

# fixture repos for @SHARED@ / @SOLO@ / @LANE@ / @NOREPO@
F="$S/fix"; mkdir -p "$F/norepo"
mkrepo() { git init -q -b main "$1" && git -C "$1" -c user.email=p@p -c user.name=p commit -q --allow-empty -m init \
  && mkdir -p "$1/.planning" && printf '%s\n' "$2" > "$1/.planning/config.json"; }
mkrepo "$F/shared" '{"shared_primary": true}' && mkrepo "$F/solo" '{}' \
  && git -C "$F/shared" worktree add -q "$F/lane" -b lane 2>/dev/null \
  && mkrepo "$F/ruleb" '{}' && mkdir -p "$F/ruleb/.claude" "$F/ruleb/src" \
  && printf '{"recursive_rm": {"artifact_names": ["build"]}}\n' > "$F/ruleb/.claude/bash-scope-guard.json" \
  || { echo "extractor-candidate-verify: fixture repos failed to build under $F" >&2; exit 2; }
export XV_HOME=$HOME XV_FIX=$F

# subst <in.jsonl> <out.jsonl> — expand ~ and @TOKENS@ in cwd and c; missing cwd -> /tmp
subst() {
  node -e '
const fs=require("fs");const H=process.env.XV_HOME,F=process.env.XV_FIX;
const sub=(s)=>s.replace(/@SHARED@/g,F+"/shared").replace(/@SOLO@/g,F+"/solo").replace(/@LANE@/g,F+"/lane").replace(/@NOREPO@/g,F+"/norepo").replace(/@RULEB@/g,F+"/ruleb");
const out=[];for(const l of fs.readFileSync(process.argv[1],"utf8").split("\n")){if(!l.trim())continue;const o=JSON.parse(l);
 let cwd=sub(String(o.cwd||"/tmp")).replace(/^~(?=\/|$)/,H);if(!fs.existsSync(cwd))cwd="/tmp";out.push(JSON.stringify({...o,cwd,c:sub(String(o.c))}));}
fs.writeFileSync(process.argv[2],out.join("\n")+(out.length?"\n":""));' "$1" "$2"
}

# verdict <tree> <hook> <cwd> <payload file> — "<rc><permissionDecision>" of one hook run
hookpath() {
  case "$2" in
    guard) echo "$S/$1/dhx/dhx-git-destructive-guard.sh" ;;
    scope) echo "$S/$1/dhx/dhx-bash-scope-guard.sh" ;;
    gh) echo "$S/$1/dhx-plugin/plugins/dhx/hooks/pre-tool-use-gh-issue-write.sh" ;;
    keyread) echo "$S/$1/dhx/dhx-key-read-guard.js" ;;
    goodnight) echo "$S/$1/dhx/dhx-goodnight-scope-guard.sh" ;;
  esac
}
verdict() {
  local out rc d h
  h=$(hookpath "$1" "$2")
  case "$2" in
    keyread) out=$( cd "$3" && env -u DHX_SHELL_COMMANDS_CLI DHX_DENY_SETTINGS="$SETTINGS" DHX_DENY_MANAGED_DIR=/nonexistent/x \
                 timeout 30 node "$h" < "$4" 2>&1 ); rc=$? ;;
    goodnight) out=$( cd "$3" && env -u DHX_SHELL_COMMANDS_CLI GOODNIGHT_LEDGER="$GN_LEDGER" DHX_GOODNIGHT_GRANT_PY="$GG" \
                 timeout 30 bash "$h" < "$4" 2>&1 ); rc=$? ;;
    *) out=$( cd "$3" && env -u DHX_SHELL_COMMANDS_CLI timeout 30 bash "$h" < "$4" 2>&1 ); rc=$? ;;
  esac
  d=$(command grep -o '"permissionDecision": *"[a-z]*"' <<<"$out" | head -1 | command grep -o '"[a-z]*"$')
  printf '%s%s' "$rc" "$d"
}

# replay <hook> <calls.jsonl> <label> [<tree A> <tree B>] — prints moves; sets RP_N RP_MOVED
replay() {
  local hook=$1 calls=$2 label=$3 ta=${4:-base} tb=${5:-cand} line cwd a b
  RP_N=0; RP_MOVED=0
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    RP_N=$((RP_N + 1))
    cwd=$(jq -r .cwd <<<"$line"); [[ -d "$cwd" ]] || cwd=/tmp
    if [[ $hook == goodnight ]]; then   # the grant is read from the payload's session and transcript
      jq -c --arg tp "$GN_TP" --arg sid "$GN_SID" '{session_id:$sid,transcript_path:$tp,cwd:.cwd,hook_event_name:"PreToolUse",
        tool_name:"Bash",tool_input:{command:.c},tool_use_id:"toolu_replay"}' <<<"$line" > "$S/rp.json"
    else
      jq -c '{tool_name:"Bash",cwd:.cwd,tool_input:{command:.c}}' <<<"$line" > "$S/rp.json"
    fi
    a=$(verdict "$ta" "$hook" "$cwd" "$S/rp.json"); b=$(verdict "$tb" "$hook" "$cwd" "$S/rp.json")
    if [[ "$a" != "$b" ]]; then
      RP_MOVED=$((RP_MOVED + 1))
      printf '   %s #%d %s -> %s cwd=%s :: %s\n' "$label" "$RP_N" "$a" "$b" "$cwd" "$(jq -r .c <<<"$line" | tr '\n' ' ' | cut -c1-160)"
    fi
  done < "$calls"
}

echo "extractor-candidate-verify: base $BASE_SHA · cand $CAND · scratch $S"

# ── 1. shapes ──────────────────────────────────────────────────────────────────────────────────────────
echo "== 1. shapes"
subst "$SHAPES" "$S/shapes.jsonl"
N_SHAPES=$(wc -l < "$S/shapes.jsonl")
G_WORSE=0; G_FIX=0; SC_WORSE=0; SC_FIX=0; EXP_N=0; EXP_MISS=0
printf 'consumer\tbase\tcand\tcwd\tbash\tcommand\n' > "$S/moves.tsv"
# move <consumer> <base> <cand> <cwd> <shape line> — one row of the move table
move() { printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$(jq -r '.bash // "untagged"' <<<"$5")" "$(jq -r .c <<<"$5" | tr '\n\t' '  ')" >> "$S/moves.tsv"; }
while IFS= read -r line; do
  cwd=$(jq -r .cwd <<<"$line"); cmd1=$(jq -r .c <<<"$line" | tr '\n' ' '); tag=$(jq -r '.bash // "untagged"' <<<"$line")
  jq -c '{tool_name:"Bash",cwd:.cwd,tool_input:{command:.c}}' <<<"$line" > "$S/sp.json"
  a=$(verdict base guard "$cwd" "$S/sp.json"); b=$(verdict cand guard "$cwd" "$S/sp.json")
  if [[ ${a:0:1} == 2 && ${b:0:1} != 2 ]]; then G_WORSE=$((G_WORSE + 1)); move guard "$a" "$b" "$cwd" "$line"; echo "   GUARD WORSE ($a -> $b) cwd=$cwd [bash: $tag] :: $cmd1"; fi
  if [[ ${a:0:1} != 2 && ${b:0:1} == 2 ]]; then G_FIX=$((G_FIX + 1)); move guard "$a" "$b" "$cwd" "$line"; echo "   guard fixes ($a -> $b) cwd=$cwd [bash: $tag] :: $cmd1"; fi
  if [[ $(jq -r '.expect // ""' <<<"$line") == guard-block ]]; then
    EXP_N=$((EXP_N + 1))
    [[ ${b:0:1} == 2 ]] || { EXP_MISS=$((EXP_MISS + 1)); echo "   EXPECTED BLOCK MISSED (cand $b) cwd=$cwd :: $cmd1"; }
  fi
  a=$(verdict base scope "$cwd" "$S/sp.json"); b=$(verdict cand scope "$cwd" "$S/sp.json")
  if [[ $a == *deny* && $b != *deny* ]]; then SC_WORSE=$((SC_WORSE + 1)); move scope "$a" "$b" "$cwd" "$line"; echo "   SCOPE WORSE ($a -> $b) cwd=$cwd [bash: $tag] :: $cmd1"; fi
  if [[ $a != *deny* && $b == *deny* ]]; then SC_FIX=$((SC_FIX + 1)); move scope "$a" "$b" "$cwd" "$line"; echo "   scope newly refuses ($a -> $b) cwd=$cwd [bash: $tag] :: $cmd1"; fi
done < "$S/shapes.jsonl"
echo "   guard: $N_SHAPES shapes; base blocks, cand allows: $G_WORSE; cand newly blocks: $G_FIX; expected blocks $EXP_N, missed $EXP_MISS"
echo "   scope: base refuses, cand allows: $SC_WORSE; cand newly refuses: $SC_FIX"
(( G_WORSE == 0 )) || FAIL+=("shapes: the git guard is less strict than base on $G_WORSE shape(s)")
(( SC_WORSE == 0 )) || FAIL+=("shapes: the scope guard is less strict than base on $SC_WORSE shape(s)")
(( EXP_MISS == 0 )) || FAIL+=("shapes: the candidate's git guard allows $EXP_MISS shape(s) marked expect guard-block")
DENY_LINE=$(node -e '
const fs=require("fs");const [S,H]=process.argv.slice(1);
const A=require(S+"/base/dhx/lib/deny-rules.js"),B=require(S+"/cand/dhx/lib/deny-rules.js");
const key=(v)=>v?v.code+(v.rule?" "+v.rule:""):"allow";
const rec=fs.readFileSync(S+"/shapes.jsonl","utf8").split("\n").filter(Boolean).map(l=>JSON.parse(l));
const moves={};let n=0,laxer=0,stricter=0;const rows=[];
for(const st of ["deny-fixture.json","deny-fixture-3.json"])for(const {cwd,c,bash} of rec){n++;
 const env={HOME:process.env.HOME,DHX_DENY_SETTINGS:H+"/tests/extractor-verify/"+st,DHX_DENY_MANAGED_DIR:"/nonexistent/x"};
 const a=key(A.evaluate(c,env,cwd)),b=key(B.evaluate(c,env,cwd));if(a===b)continue;
 if(a!=="allow"&&b==="allow")laxer++;if(a==="allow"&&b!=="allow")stricter++;
 const one=(x)=>x.replace(/[\n\t]/g," ");rows.push(["deny "+st,a,b,cwd,bash||"untagged",one(c)].join("\t"));
 const t=a+" -> "+b;(moves[t]=moves[t]||new Set()).add(one(c).slice(0,140)+" [bash: "+(bash||"untagged")+"]");}
for(const [t,s] of Object.entries(moves)){console.error("   deny "+t+" ("+s.size+")");for(const c of s)console.error("      "+c);}
if(rows.length)fs.appendFileSync(S+"/moves.tsv",rows.join("\n")+"\n");
console.log(n+" "+laxer+" "+stricter);' "$S" "$H" 2> "$S/deny-shapes.txt") || { echo "   deny shape pass crashed" ; FAIL+=("shapes: the deny pass crashed"); DENY_LINE="0 ? ?"; }
cat "$S/deny-shapes.txt"
read -r D_N D_LAX D_STRICT <<<"$DENY_LINE"
echo "   deny: $D_N evaluations; base refuses, cand allows: $D_LAX; cand newly refuses: $D_STRICT (classify each against bash)"
(( STRICT == 0 )) || [[ "$D_LAX" == 0 ]] || FAIL+=("shapes: --strict and the deny re-evaluator is less strict than base on $D_LAX evaluation(s)")
echo "   move table: $S/moves.tsv ($(( $(wc -l < "$S/moves.tsv") - 1 )) rows)"

# ── 2. probes (three trees in parallel) ────────────────────────────────────────────────────────────────
echo "== 2. probes"
PROBES=(probe-shell-commands.js probe-deny-rule-reeval.js probe-dhx-key-read-guard.js
        probe-bash-scope-guard.sh probe-gh-issue-write.sh probe-git-destructive-guard.sh)
runprobes() {  # runprobes <tree>
  local t=$1 p TMPDIR
  TMPDIR=$(mktemp -d /tmp/xvp.XXXXXX) || { echo "probe TMPDIR failed" > "$S/probe-$t-mktemp.log"; return; }
  export TMPDIR
  for p in "${PROBES[@]}"; do
    [[ -f "$S/$t/tests/probes/$p" ]] || { echo "$p MISSING" > "$S/probe-$t-$p.log"; continue; }
    if [[ $p == *.js ]]; then
      ( cd "$S/$t" && env -u DHX_SHELL_LIB -u DHX_KEY_GUARD_HOOK -u DHX_SHELL_COMMANDS_CLI node "tests/probes/$p" ) > "$S/probe-$t-$p.log" 2>&1
    else
      ( cd "$S/$t" && env -u DHX_GIT_GUARD_HOOK -u PROBE_HOOK_OVERRIDE -u DHX_PROBE_HOOK -u DHX_SHELL_COMMANDS_CLI bash "tests/probes/$p" ) > "$S/probe-$t-$p.log" 2>&1
    fi
    echo "rc=$?" >> "$S/probe-$t-$p.log"
  done
  rm -rf "$TMPDIR"
}
runprobes base & runprobes cand & runprobes neg & wait
# count <log> -> "P/F" from the probe's own summary line ("N passed, M failed" or "PASS N FAIL M")
count() {
  local f=$1 pf
  pf=$(command grep -E -o '[0-9]+ passed, [0-9]+ failed' "$f" | tail -1 | sed -E 's/([0-9]+) passed, ([0-9]+) failed/\1\/\2/')
  [[ -n "$pf" ]] || pf=$(command grep -E -o 'PASS(ED)?[: ]+[0-9]+.*FAIL(ED)?[: ]+[0-9]+' "$f" | tail -1 | sed -E 's/[^0-9]*([0-9]+)[^0-9]+([0-9]+).*/\1\/\2/')
  echo "${pf:-?/?} $(tail -1 "$f")"
}
printf '   %-32s %-14s %-14s %s\n' probe base cand "neg (cand cells, base lib)"
for p in "${PROBES[@]}"; do
  read -r b brc < <(count "$S/probe-base-$p.log"); read -r c crc < <(count "$S/probe-cand-$p.log"); read -r n nrc < <(count "$S/probe-neg-$p.log")
  printf '   %-32s %-14s %-14s %s\n' "$p" "$b $brc" "$c $crc" "$n $nrc"
  [[ $crc == rc=0 && "$c" != "?/?" && ${c#*/} == 0 ]] || FAIL+=("probes: $p is not green on cand ($c $crc; log $S/probe-cand-$p.log)")
done

# ── 3. corpus deny diff ────────────────────────────────────────────────────────────────────────────────
echo "== 3. corpus deny diff"
( cd "$H" && node "$S/cand/scripts/deny-reeval-corpus-diff.js" --base "$S/base/dhx/lib" --cand "$S/cand/dhx/lib" \
    --corpus "$CORPUS" --settings "$SETTINGS" --examples 12 ${JOBS:+--jobs "$JOBS"} ) > "$S/corpus-diff.txt" 2>&1
CD_RC=$?
sed 's/^/   /' "$S/corpus-diff.txt"
case $CD_RC in
  0) ;; 3) FAIL+=("corpus: the deny diff's watchdog fired (a hang is a fail-open)") ;;
  *) FAIL+=("corpus: the deny diff exited $CD_RC") ;;
esac
SLOW_I=$(sed -n -E 's/^slowest: A [0-9]+ ms \(#([0-9-]+)\), B [0-9]+ ms \(#([0-9-]+)\)$/\2/p' "$S/corpus-diff.txt")
COST="n/a"
if [[ "$SLOW_I" =~ ^[0-9]+$ ]]; then
  COST=$(node -e '
const fs=require("fs"),{execFileSync}=require("child_process");const [S,corpus,i,settings]=process.argv.slice(1);
let k=0,o=null;for(const l of fs.readFileSync(corpus,"utf8").split("\n")){if(!l.trim())continue;if(++k===+i){const x=JSON.parse(l);o=typeof x==="string"?{c:x}:x;break}}
if(!o){console.log("n/a");process.exit(0)}
const cwd=o.cwd&&fs.existsSync(o.cwd)?o.cwd:"/tmp";const ms=(lib)=>{const t=[];for(let r=0;r<5;r++){
 t.push(Number(execFileSync(process.execPath,["-e","const d=require(process.argv[1]);const s=process.hrtime.bigint();d.evaluate(process.argv[2],{HOME:process.env.HOME,DHX_DENY_SETTINGS:process.argv[4],DHX_DENY_MANAGED_DIR:\"/nonexistent/x\"},process.argv[3]);process.stdout.write(String(Number(process.hrtime.bigint()-s)/1e6))",lib,o.c,cwd,settings]).toString()))}
 t.sort((a,b)=>a-b);return Math.round(t[2])};
console.log("call #"+i+" ("+o.c.length+" chars): cold evaluate() in a fresh process, median of 5: base "+ms(S+"/base/dhx/lib/deny-rules.js")+" ms, cand "+ms(S+"/cand/dhx/lib/deny-rules.js")+" ms");' "$S" "$CORPUS" "$SLOW_I" "$SETTINGS" 2>&1 | tail -1)
fi
echo "   cost: $COST"

# ── 4. stream replays ──────────────────────────────────────────────────────────────────────────────────
echo "== 4. stream replays"
node "$H/scripts/extractor-stream-split.js" "$S/base/dhx/lib" "$S/cand/dhx/lib" "$CORPUS" "$S" ${JOBS:+"$JOBS"} \
  || FAIL+=("replays: the stream split crashed")
# The goodnight scope guard's live grant, in scratch: a transcript whose grant line the live grant reader
# reads as active, and a ledger holding one scope item for it.
GG=${DHX_GOODNIGHT_GRANT_PY:-$HOME/repos/<skills-monorepo>/dhx/goodnight/scripts/goodnight_grant.py}
GN_SID=xv-goodnight-replay GN_TP="$S/gn/$GN_SID.jsonl" GN_LEDGER="$S/gn/ledger.jsonl" GN_OK=0
if [[ -f "$GG" ]] && mkdir -p "$S/gn" && python3 -I -B - "$GG" "$GN_SID" "$F/solo" "$GN_TP" "$GN_LEDGER" > "$S/gn/build.log" 2>&1 <<'PY'
import importlib.util, json, sys
gg_path, sid, cwd, tp, ledger = sys.argv[1:6]
spec = importlib.util.spec_from_file_location("goodnight_grant", gg_path)
gg = importlib.util.module_from_spec(spec); spec.loader.exec_module(gg)
gn = "<command-message>dhx:goodnight</command-message>\n<command-name>/dhx:goodnight</command-name>\n<command-args></command-args>"
user = lambda ts, uuid, content: {"type": "user", "origin": {"kind": "human"}, "timestamp": ts, "uuid": uuid, "cwd": cwd,
                                  "message": {"role": "user", "content": content}}
open(tp, "w").write(json.dumps(user("2026-11-24T00:00:00Z", "u-0", "battery replay fixture")) + "\n"
                    + json.dumps(user("2026-11-24T00:05:00Z", "u-grant", gn)) + "\n")
st = gg.read_grant(tp)
assert st["grant"] and not st["ended"] and not st["bad"] and not st["unknown"], "grant not live: %r" % (st,)
open(ledger, "w").write(json.dumps({"event": "scope", "invocation": gg.invocation_id(sid, st["grant"]), "session": sid,
    "kind": "item", "work": "battery replay fixture", "evidence": "battery replay fixture", "source": "typed 00:00",
    "targets": "PR #1; branch xv-fixture-only", "limits": "", "quote": "battery replay fixture"}) + "\n")
PY
then GN_OK=1; fi
declare -A RPN RPM PLANT
for hook in guard scope gh keyread goodnight; do
  case $hook in
    guard|goodnight) stream=$S/scoped.jsonl ;;
    keyread) stream=$S/filled.jsonl ;;
    # gh-issue-write reads --json AND, in its paired fallback, an in-process filled extraction (2026-11-29).
    gh) awk '!seen[$0]++' "$S/json.jsonl" "$S/gh-filled.jsonl" > "$S/gh-replay.jsonl"; stream=$S/gh-replay.jsonl ;;
    *) stream=$S/json.jsonl ;;
  esac
  if [[ $hook == goodnight && $GN_OK != 1 ]]; then
    RPN[$hook]=0; RPM[$hook]=0; PLANT[$hook]="none (no live grant fixture: $GG; $S/gn/build.log)"
    echo "   $hook: NOT REPLAYED; plant ${PLANT[$hook]}"
    FAIL+=("replays: $hook replay UNVERIFIED — plant ${PLANT[$hook]}"); continue
  fi
  replay "$hook" "$stream" "$hook"; RPN[$hook]=$RP_N; RPM[$hook]=$RP_MOVED
  PLANT[$hook]="none"
  if [[ -n "$PLANTS" ]]; then
    pn=0; pm=0; kinds=()
    for kind in semantic wiring; do
      if [[ $kind == semantic ]]; then sel='select(.hook == $h and (.via // "") != "no-extractor")'; sides=(base cand)
      else sel='select(.hook == $h and .via == "no-extractor")'; sides=(cand nox); fi
      jq -c --arg h "$hook" "$sel" "$PLANTS" > "$S/plant-$hook-$kind.raw.jsonl"
      [[ -s "$S/plant-$hook-$kind.raw.jsonl" ]] || continue
      subst "$S/plant-$hook-$kind.raw.jsonl" "$S/plant-$hook-$kind.jsonl"
      replay "$hook" "$S/plant-$hook-$kind.jsonl" "plant-$hook-$kind" "${sides[@]}"
      pn=$((pn + RP_N)); pm=$((pm + RP_MOVED)); kinds+=("$kind")
    done
    if (( pn > 0 )); then
      if (( pm == pn )); then PLANT[$hook]="moved $pm/$pn (${kinds[*]})"; else PLANT[$hook]="DID NOT MOVE ($pm/$pn, ${kinds[*]})"; fi
    fi
  fi
  echo "   $hook: replayed ${RPN[$hook]}, moved ${RPM[$hook]}; plant ${PLANT[$hook]}"
  [[ ${PLANT[$hook]} == moved* ]] || FAIL+=("replays: $hook replay UNVERIFIED — plant ${PLANT[$hook]}")
done

# ── 5. determinism ─────────────────────────────────────────────────────────────────────────────────────
echo "== 5. determinism"
DET=$(node -e '
const fs=require("fs");const [S,H]=process.argv.slice(1);const sc=require(S+"/cand/dhx/lib/shell-commands.js");
const X=require(H+"/scripts/extractor-stream-split.js");const O=X.streams(sc).scopedOptions,FO=X.filledOptionsOf(S+"/cand/dhx/lib").options,GO=X.GH_FILLED_OPTIONS;let u=0,leak=0,n=0;
for(const f of ["scoped.jsonl","json.jsonl","filled.jsonl","gh-filled.jsonl"])for(const l of fs.readFileSync(S+"/"+f,"utf8").split("\n").filter(Boolean)){const c=JSON.parse(l).c;n++;
 for(const o of [{...O},{...FO},{...GO},undefined]){const a=JSON.stringify(sc.extractCommands(c,o)),b=JSON.stringify(sc.extractCommands(c,o));if(a!==b)u++;if(/__dhx_rest_/.test(a))leak++;}}
console.log(n+" "+u+" "+leak);' "$S" "$H") || DET="? ? ?"
read -r DET_N DET_U DET_L <<<"$DET"
echo "   checked $DET_N calls; unstable $DET_U; marker leaks $DET_L"
[[ "$DET_U" == 0 && "$DET_L" == 0 ]] || FAIL+=("determinism: unstable $DET_U, marker leaks $DET_L")

# ── summary ────────────────────────────────────────────────────────────────────────────────────────────
echo "== summary (base ${BASE_SHA:0:8} · cand $CAND)"
echo "   shapes       $N_SHAPES · guard less strict $G_WORSE, newly blocks $G_FIX, expected blocks missed $EXP_MISS/$EXP_N · scope less strict $SC_WORSE, newly refuses $SC_FIX · deny laxer $D_LAX, stricter $D_STRICT$( (( STRICT )) && echo " (strict)")"
echo "   corpus       $(command grep -E -m1 '^[0-9]+ calls$' "$S/corpus-diff.txt") · moves: $(node -e 'const t=require("fs").readFileSync(process.argv[1],"utf8");const m=t.match(/^\{\}$|^\{[\s\S]*?^\}/m);if(!m){console.log("?");process.exit()}const o=JSON.parse(m[0]);const k=Object.keys(o);console.log(k.length?k.map(x=>x+" ×"+o[x].n).join("; "):"none")' "$S/corpus-diff.txt" 2>/dev/null || echo '?')"
echo "   cost         $COST"
echo "   replays      guard ${RPM[guard]}/${RPN[guard]} (plant ${PLANT[guard]}) · scope ${RPM[scope]}/${RPN[scope]} (plant ${PLANT[scope]}) · gh ${RPM[gh]}/${RPN[gh]} (plant ${PLANT[gh]})"
echo "                key-read ${RPM[keyread]}/${RPN[keyread]} (plant ${PLANT[keyread]}) · goodnight ${RPM[goodnight]}/${RPN[goodnight]} (plant ${PLANT[goodnight]}) · blocked-fetch gate not replayed (header)"
echo "   determinism  $DET_N calls · unstable $DET_U · leaks $DET_L"
echo "   logs         $S"
if (( ${#FAIL[@]} )); then
  echo "   verdict      FAIL"; for f in "${FAIL[@]}"; do echo "     - $f"; done; exit 1
fi
echo "   verdict      PASS"
