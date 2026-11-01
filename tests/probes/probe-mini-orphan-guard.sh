#!/usr/bin/env bash
# probe-mini-orphan-guard.sh
#
# Regression probe for dhx/dhx-mini-orphan-guard.sh (+ its .py analyzer) and the
# shared parser + registration helper dhx/dhx_orphan_scan.py (`--register`),
# PreToolUse:AskUserQuestion.
#
# Invariants:
#   REGISTER  `dhx_orphan_scan.py --register` writes a private record (dir 0700,
#             file 0600) only when all five class rows are present once and each
#             settles or routes, and every question's `<id> · ` is ROUTED by a row
#             (an id at the head of an item after `→`). A mention, the orphan-scan
#             line and text after the sweep's blank line never route. Rejection
#             writes nothing, names each defect, exits 1. Any id style registers.
#   REFUSE    the hook emits `permissionDecision:"deny"` (exit 0) when a widget with
#             a registered question also carries a question whose text differs
#             from its record or that no record holds — the FIRST time for a given
#             session + question set, at most twice per turn (`prompt_id`).
#   UNENROLLED a widget no record enrols is allowed and logged `unenrolled`, except that
#             (REFUSE_UNREGISTERED) an unenrolled `F<n>` widget is
#             refused once. ON by default since skills 4447c0972 registers (=0 turns it off).
#   NO TRANSCRIPT the hook reads only the records: a transcript holding a routing
#             sweep enrols nothing, and the hook never waits.
#
# Fixtures: tests/probes/fixtures/orphan-scan/ — six real orphans (the five of the
# 2026-10-13 ruling plus 7d4274bb) and nine real negatives, among them the
# wrapped-fence shape (3dbe3151, e66f9e87). Their sweeps and widget questions are
# fed to --register; the replay runs check() over them. This probe never reads
# ~/.ccs and never writes outside its mktemp dir: HOME, the log and the record
# root all point there.
#
# Tooth: assertions are on the emitted DECISION, the helper's exit code and output,
# the record files and the logged ACTION. A liveness canary must deny before any
# silent arm counts, so a dead harness cannot pass them.
#
# Backs: docs/decisions.md 2026-10-13 dhx-mini-orphan-guard row and the 2026-10-14
#        registration-rebuild row; HP-090.
# Run:   bash tests/probes/probe-mini-orphan-guard.sh
#        PROBE_HOOK_OVERRIDE=<mutant.sh> PROBE_SCAN_OVERRIDE=<mutant.py> bash tests/probes/probe-mini-orphan-guard.sh
#
# SAFE_FOR_LIVE: yes   (one trap-cleaned mktemp dir; HOME, DHX_MINI_ORPHAN_LOG and
#                       DHX_MINI_ORPHAN_RECORDS point inside it; reads no live transcript)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes

set -uo pipefail
# AC-2 (load brief): wall-clock upper bounds below scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="${PROBE_HOOK_OVERRIDE:-$REPO/dhx/dhx-mini-orphan-guard.sh}"
SCAN="${PROBE_SCAN_OVERRIDE:-$REPO/dhx/dhx_orphan_scan.py}"
FIX="$REPO/tests/probes/fixtures/orphan-scan"
[[ -f "$HOOK" && -f "$SCAN" ]] || { echo "FAIL hook or helper not found: $HOOK $SCAN"; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "SKIP python3 not on PATH"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "SKIP jq not on PATH"; exit 0; }

T=$(mktemp -d)
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp"; exit 1; }
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" || { echo "FAIL fixture setup: mkdir home"; exit 1; }
export HOME="$T/home" DHX_MINI_ORPHAN_LOG="$T/guard-log.jsonl" DHX_MINI_ORPHAN_RECORDS="$T/records"
unset CLAUDE_CODE_SESSION_ID DHX_MINI_ORPHAN_REFUSE_UNREGISTERED

PASS=0; FAIL=0
ok()   { echo "OK   $1"; PASS=$((PASS+1)); }
bad()  { echo "FAIL $1"; FAIL=$((FAIL+1)); }

# reg <session> <json>  → REG_OUT, REG_RC
reg() { REG_OUT=$(CLAUDE_CODE_SESSION_ID="$1" python3 -B "$SCAN" --register <<<"$2" 2>&1); REG_RC=$?; }
# rj <sweep text> <question>...  → the --register JSON
rj() { local s="$1"; shift; jq -nc --arg s "$s" '{sweep:$s, questions:$ARGS.positional}' --args "$@"; }
# ask <session> <question>... → a PreToolUse payload (prompt_id from $TURN, default t1)
ask() { local s="$1"; shift
  jq -nc --arg s "$s" --arg t "${TURN:-t1}" '{hook_event_name:"PreToolUse", tool_name:"AskUserQuestion",
    session_id:$s, prompt_id:$t, transcript_path:"/nonexistent/t.jsonl", tool_use_id:"toolu_p", cwd:"/tmp",
    tool_input:{questions:[$ARGS.positional[] | {question:., header:"H",
      options:[{label:"a",description:"a"},{label:"b",description:"b"}], multiSelect:false}]}}' --args "$@"; }
run() { OUT=$(bash "$HOOK" <<<"$1" 2>/dev/null); RC=$?; }
denied() { jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1 <<<"$OUT"; }
reason() { jq -r '.hookSpecificOutput.permissionDecisionReason // ""' <<<"$OUT" 2>/dev/null; }
last() { tail -n 1 "$DHX_MINI_ORPHAN_LOG" 2>/dev/null | jq -r ".$1 // \"\" | tostring"; }
nrec() { ls "$DHX_MINI_ORPHAN_RECORDS/$1"/*.json 2>/dev/null | wc -l; }

SW=$'premise         settled — x per y\nlever           settled — one place; residual → F2\ngeneralization  → F1\ntrigger         settled — z\ntopic-scope     → F3\n\norphan-scan  0'
Q1="F1 · First fork? Basis: a → b."; Q2="F2 · Second fork? Basis: c → d."; Q3="F3 · Third fork? Basis: e → f."

# ── 0. liveness canary: a registered widget carrying an unregistered fork is denied ─
reg canary "$(rj "$SW" "$Q1" "$Q2")"
run "$(ask canary "$Q1" "$Q2" "F4 · Extra fork? Basis: g → h.")"
if [[ $REG_RC -eq 0 && $RC -eq 0 ]] && denied; then ok "canary: registered widget with an extra fork is denied (hook runs)"
else echo "PROBE ERROR: canary not denied (reg_rc=$REG_RC rc=$RC out=${OUT:0:200} reg=${REG_OUT:0:200}) — harness dead, stopping"; exit 1; fi

# ── 1. register: accepts a routed sweep, writes a private record, logs it ────
reg s-reg "$(rj "$SW" "$Q1" "$Q2" "$Q3")"
[[ $REG_RC -eq 0 ]] && grep -q '^orphan-guard: registered [0-9a-f]\{16\} · 3 questions (F1, F2, F3)' <<<"$REG_OUT" \
  && ok "register: routed sweep accepted, prints the ids" || bad "register: rc=$REG_RC out=$REG_OUT"
f=$(ls "$DHX_MINI_ORPHAN_RECORDS/s-reg"/*.json 2>/dev/null | head -n 1)
[[ -n "$f" && $(stat -c %a "$f") == 600 && $(stat -c %a "$DHX_MINI_ORPHAN_RECORDS/s-reg") == 700 ]] \
  && ok "register: record is private (file 600, dir 700)" || bad "register: record perms ${f:-missing}"
jq -e '[.questions[].routed_by] == ["generalization","lever","topic-scope"] and (.rows | length) == 5' >/dev/null 2>&1 <"$f" \
  && ok "register: record holds each question's routing row and the five rows" || bad "register: record shape $(head -c 300 "$f")"
[[ "$(last action)" == register ]] && ok "register: logged" || bad "register: log action $(last action)"

# rejections: nothing written, each defect named, exit 1
rejects() { # $1 name  $2 session  $3 json  $4 grep pattern
  reg "$2" "$3"
  if [[ $REG_RC -eq 1 && $(nrec "$2") -eq 0 ]] && grep -q -- "$4" <<<"$REG_OUT" && grep -q '^orphan-guard: REJECTED' <<<"$REG_OUT"; then
    ok "reject: $1"; else bad "reject: $1 (rc=$REG_RC recs=$(nrec "$2") out=${REG_OUT:0:240})"; fi
}
rejects "unrouted question" r1 "$(rj "$SW" "$Q1" "$Q2" "$Q3" "F4 · Orphan? Basis: x.")" 'F4 is asked but no sweep row routes it'
rejects "missing class (trigger)" r2 "$(rj "$(sed '/^trigger/d' <<<"$SW")" "$Q1")" 'no `trigger` row'
rejects "repeated class" r3 "$(rj $'premise settled — a\nlever settled — b\nlever → F1\ngeneralization settled — c\ntrigger settled — d\ntopic-scope settled — e' "$Q1")" '`lever` appears 2 times'
rejects "row neither settles nor routes" r4 "$(rj $'premise settled — a\nlever → F1\ngeneralization maybe later\ntrigger settled — d\ntopic-scope settled — e' "$Q1")" '`generalization` row neither settles nor routes'
rejects "mention is not a route" r5 "$(rj $'premise settled — a\nlever settled — F1 is not this class\'s, see topic\ngeneralization settled — c\ntrigger settled — d\ntopic-scope settled — e' "$Q1")" 'the lever row mentions it without routing it'
rejects "orphan-scan line never routes" r6 "$(rj $'premise settled — a\nlever → F2\ngeneralization settled — c\ntrigger settled — d\ntopic-scope settled — e\norphan-scan  F1 → lever (split)' "$Q1" "$Q2")" 'F1 is asked but no sweep row routes it'
rejects "decorated orphan-scan line never routes" r6b "$(rj $'premise settled — a\nlever → F2\ngeneralization settled — c\ntrigger settled — d\ntopic-scope settled — e\n**orphan-scan** F1 → lever (split)' "$Q1" "$Q2")" 'F1 is asked but'
# an arrow BEFORE the id on the orphan-scan line (a mis-ordered repair line) still never routes:
# the pinned form puts the id first, so only the line's own exclusion catches this spelling
rejects "mis-ordered orphan-scan line never routes" r6c "$(rj $'premise settled — a\nlever → F2\ngeneralization settled — c\ntrigger settled — d\ntopic-scope settled — e\norphan-scan  split lever → F1' "$Q1" "$Q2")" 'F1 is asked but'
rejects "a route after the sweep's blank line does not count" r7 "$(rj $'premise settled — a\nlever → F2\ngeneralization settled — c\ntrigger settled — d\ntopic-scope settled — e\n\noption-set  F1 → pass proposed x' "$Q1" "$Q2")" 'F1 is asked but'
rejects "F1 does not route F12" r8 "$(rj $'premise settled — a\nlever → F1\ngeneralization settled — c\ntrigger settled — d\ntopic-scope settled — e' "F12 · Twelve? Basis: x.")" 'F12 is asked but'
rejects "question without an id opener" r9 "$(rj "$SW" "Which way should this go?")" 'has no `<id> · ` opener'
rejects "duplicate ids" r10 "$(rj "$SW" "$Q1" "F1 · Again? Basis: x.")" 'id F1 opens two questions'
rejects "no premise row at all" r11 "$(rj 'lever → F1' "$Q1")" 'no `premise` row'
reg "" "$(rj "$SW" "$Q1")"; [[ $REG_RC -eq 2 ]] && grep -q 'no usable session id' <<<"$REG_OUT" && ok "reject: no session id → exit 2" || bad "no-session: rc=$REG_RC $REG_OUT"
reg s-bad 'not json'; [[ $REG_RC -eq 2 && $(nrec s-bad) -eq 0 ]] && ok "reject: bad JSON → exit 2, nothing written" || bad "bad json: rc=$REG_RC"
grep -q '"action": "reject"' "$DHX_MINI_ORPHAN_LOG" && ok "reject: logged" || bad "reject not logged"

# accepted shapes: wrapped continuation route, REFUTED legs, fenced input, any id style
reg w1 "$(rj $'**Sweep**\n\n```\npremise         settled — x → F1\nlever           settled — one place; residual\n                → F2 (the wrapped tail)\ngeneralization  → F3\ntrigger         settled\ntopic-scope     settled\n\norphan-scan  0\n```' "$Q1" "$Q2" "$Q3")"
[[ $REG_RC -eq 0 ]] && ok "accept: fenced sweep, route on a wrapped continuation line" || bad "wrapped: $REG_OUT"
reg w2 "$(rj $'premise REFUTED — leg a → F1; leg b → F2\nlever settled — b\ngeneralization settled — c\ntrigger settled — d\ntopic-scope settled — e' "$Q1" "$Q2")"
[[ $REG_RC -eq 0 ]] && ok "accept: REFUTED premise routing two legs" || bad "refuted legs: $REG_OUT"
NF=$'premise settled — a\nlever → Q5, Migration\ngeneralization settled — c\ntrigger → F2 (re-opened)\ntopic-scope settled — e'
reg s-nonf "$(rj "$NF" "Q5 · Upstream five? Basis: x." "Migration · Move it? Basis: y." "F2 (re-opened) · Again? Basis: z.")"
[[ $REG_RC -eq 0 ]] && grep -q '(Q5, Migration, F2 (re-opened))' <<<"$REG_OUT" && ok "accept: non-F ids (Q5, Migration, F2 (re-opened)) register" || bad "non-F ids: $REG_OUT"
rejects "unrouted non-F id" r12 "$(rj "$NF" "Q5 · Upstream five? Basis: x." "Q8 · Unrouted? Basis: w.")" 'Q8 is asked but'

# real briefs: each orphan fixture's sweep + widget is rejected naming its orphan; negatives register
cat > "$T/cut.py" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
import dhx_orphan_scan as s
widget, sweep = None, None
for line in open(sys.argv[2]):
    e = json.loads(line)
    for b in s.assistant_blocks(e):
        if b.get("type") == "text" and s.SWEEP_START.search(b.get("text", "")):
            sweep = b["text"][list(s.SWEEP_START.finditer(b["text"]))[-1].start():]
        if b.get("name") == "AskUserQuestion":
            widget = [q["question"] for q in b["input"]["questions"]]
print(json.dumps({"sweep": sweep or "", "questions": widget}))
PY
declare -A ORPH=([ab7404aa-L724]=3 [4e61b0fe-L567]=4 [11e4d857-L449]=2 [ec2b212b-L2431]=2 [11d2b593-L1983]=1 [7d4274bb-L1887]=3)
for k in "${!ORPH[@]}"; do
  rejects "real orphan $k names F${ORPH[$k]}" "rp-$k" "$(python3 -B "$T/cut.py" "$(dirname "$SCAN")" "$FIX/pos-$k.jsonl")" "F${ORPH[$k]} is asked but no sweep row routes it"
done
for k in 01c3c8ac-L574 11d2b593-L1994 3dbe3151-L505 6d197ef5-L2133 88527f94-L859 e66f9e87-L1346; do
  reg "rn-$k" "$(python3 -B "$T/cut.py" "$(dirname "$SCAN")" "$FIX/neg-$k.jsonl")"
  [[ $REG_RC -eq 0 ]] && ok "real negative $k registers" || bad "real negative $k: ${REG_OUT:0:200}"
done

# ── 2. the guard judges a widget against its record ──────────────────────────
run "$(ask s-reg "$Q1" "$Q2" "$Q3")"
[[ $RC -eq 0 && -z "$OUT" && "$(last verdict)" == ok && "$(last action)" == allow ]] && ok "guard: the registered widget is allowed, logged ok" || bad "guard ok: out=${OUT:0:120} v=$(last verdict)"
[[ "$(last enrolled)" == '["F1","F2","F3"]' && -n "$(last brief)" ]] && ok "guard: log names the enrolled ids and the record" || bad "guard log: $(tail -n 1 "$DHX_MINI_ORPHAN_LOG")"
run "$(ask s-reg "$Q3" "$Q1")"; [[ -z "$OUT" && "$(last verdict)" == ok ]] && ok "guard: a batch (subset, reordered) of a registered brief is ok" || bad "guard subset: ${OUT:0:120}"
run "$(ask s-reg "F1 ·  First fork?   Basis: a → b.")"; [[ -z "$OUT" && "$(last verdict)" == ok ]] && ok "guard: whitespace-only differences still match" || bad "guard ws: ${OUT:0:120}"
run "$(ask s-reg "$Q1" "F2 · Second fork, reworded? Basis: c → d.")"
denied && grep -q 'F2 differs from the text registered for it' <<<"$(reason)" && grep -q -- '--register' <<<"$(reason)" \
  && ok "refuse: a reworded registered question, telling it to re-register" || bad "refuse reworded: ${OUT:0:200}"
[[ "$(last verdict)" == defects && "$(last action)" == refuse ]] && ok "refuse: logged defects/refuse" || bad "refuse log: $(last verdict)/$(last action)"
run "$(ask s-reg "$Q1" "Q9 · Not in the brief? Basis: x.")"
denied && grep -q 'Q9 is not in the registered brief' <<<"$(reason)" && ok "refuse: a co-asked question no record holds (any id style)" || bad "refuse loose: ${OUT:0:200}"

# ── 3. unenrolled widgets: allowed and logged, except an F-widget with no record ─
run "$(ask s-none "$Q1" "$Q2")"
denied && grep -q 'no sweep was registered for it' <<<"$(reason)" && [[ "$(last verdict)" == unregistered && "$(last action)" == refuse ]] \
  && ok "unregistered: an F-widget with no record is refused once (REFUSE_UNREGISTERED on by default)" || bad "unregistered default: ${OUT:0:160} $(last verdict)"
run "$(ask s-none "$Q1" "$Q2")"
[[ -z "$OUT" && "$(last action)" == allow-after-refusal ]] && ok "unregistered: an identical re-ask goes through" || bad "unregistered re-ask: $(last action)"
OUT=$(DHX_MINI_ORPHAN_REFUSE_UNREGISTERED=0 bash "$HOOK" <<<"$(ask s-off "$Q1" "$Q2")" 2>/dev/null)
[[ -z "$OUT" && "$(last verdict)" == unenrolled && "$(last action)" == allow ]] && ok "unregistered: DHX_MINI_ORPHAN_REFUSE_UNREGISTERED=0 switches the refusal off" || bad "refuse off: ${OUT:0:120} $(last verdict)"
run "$(ask s-reg "G1 · Another skill's ask?")"
[[ -z "$OUT" && "$(last verdict)" == unenrolled ]] && ok "unenrolled: another skill's widget in a registered session is left alone" || bad "unenrolled G1: ${OUT:0:120}"
run "$(ask s-none "Proceed with the plan?")"
[[ -z "$OUT" && "$(last verdict)" == unenrolled && "$(last fids)" == '[]' ]] && ok "unenrolled: a plain widget is logged with no F-ids" || bad "unenrolled plain: $(tail -n 1 "$DHX_MINI_ORPHAN_LOG")"
# no transcript read: a transcript that routes everything enrols nothing
P=$(ask s-tr "$Q1" | jq -c --arg p "$FIX/neg-01c3c8ac-L574.jsonl" '.transcript_path=$p')
t0=$(date +%s%N); run "$P"; ms=$(( ($(date +%s%N) - t0) / 1000000 ))
[[ "$(last verdict)" == unregistered ]] && ok "no transcript read: a routing sweep on disk enrols nothing (judged unregistered)" || bad "transcript read? $(last verdict) ${OUT:0:120}"
_B1500=$(probe_scaled 1500)
(( ms < _B1500 )) && ok "no wait: hook returned in ${ms} ms (< ${_B1500})" || bad "hook took ${ms} ms (bound ${_B1500})"
run "$(ask s-unreg2 "Proceed?" "Q5 · Upstream? Basis: x.")"
[[ -z "$OUT" && "$(last verdict)" == unenrolled ]] && ok "unregistered: a widget with no F<n> question is never refused for lacking a record" || bad "unregistered non-F denied: ${OUT:0:120}"

# ── 4. refuse once per widget; reworded widgets checked afresh; cap per turn ──
reg s-once "$(rj "$SW" "$Q1" "$Q2")"
P=$(ask s-once "$Q1" "F2 · changed")
run "$P"; denied && ok "once: first ask denied" || bad "once: first ask not denied"
run "$P"; [[ -z "$OUT" && "$(last action)" == allow-after-refusal ]] && ok "once: identical re-ask allowed, logged allow-after-refusal" || bad "once: re-ask out=${OUT:0:120} action=$(last action)"
reg s-cap "$(rj "$SW" "$Q1" "$Q2")"
for n in 1 2 3; do run "$(TURN=tc ask s-cap "$Q1" "F2 · changed v$n")"; A[$n]="$(last action):$(denied && echo deny || echo silent)"; done
[[ "${A[1]}" == refuse:deny && "${A[2]}" == refuse:deny && "${A[3]}" == allow-turn-cap:silent ]] \
  && ok "cap: two rewordings denied, the third allowed (allow-turn-cap)" || bad "cap: got ${A[1]} ${A[2]} ${A[3]}"
run "$(TURN=tc2 ask s-cap "$Q1" "F2 · changed v4")"; denied && ok "cap: a new turn (prompt_id) is refused afresh" || bad "cap: new turn not denied"
reg s-once-other "$(rj "$SW" "$Q1" "$Q2")"
run "$(ask s-once-other "$Q1" "F2 · changed")"; denied && ok "once is keyed per session" || bad "other session not denied"

# ── 5. record lifecycle: re-registration supersedes; several briefs; prune ───
reg s-life "$(rj "$SW" "$Q1" "$Q2")"; k1=$(sed -n 's/^orphan-guard: registered \([0-9a-f]*\).*/\1/p' <<<"$REG_OUT")
reg s-life "$(rj "$SW" "$Q1" "F2 · Second fork, repaired? Basis: c → d.")"
[[ $(nrec s-life) -eq 1 && ! -f "$DHX_MINI_ORPHAN_RECORDS/s-life/$k1.json" ]] && ok "lifecycle: a re-registration sharing ids supersedes the old record" || bad "supersede: $(nrec s-life) records"
run "$(ask s-life "$Q1" "$Q2")"; denied && grep -q 'F2 differs' <<<"$(reason)" && ok "lifecycle: the superseded text is refused" || bad "superseded text: ${OUT:0:160}"
reg s-life "$(rj $'premise settled — a\nlever → F7\ngeneralization settled — c\ntrigger settled — d\ntopic-scope settled — e' "F7 · A later brief? Basis: x.")"
[[ $(nrec s-life) -eq 2 ]] && ok "lifecycle: a second brief with new ids keeps its own record" || bad "two briefs: $(nrec s-life)"
run "$(ask s-life "F7 · A later brief? Basis: x.")"; [[ -z "$OUT" && "$(last verdict)" == ok ]] && ok "lifecycle: the second brief's widget is ok" || bad "second brief: ${OUT:0:120}"
mkdir -p "$DHX_MINI_ORPHAN_RECORDS/old-session" && echo '{}' > "$DHX_MINI_ORPHAN_RECORDS/old-session/x.json" \
  && touch -d '20 days ago' "$DHX_MINI_ORPHAN_RECORDS/old-session"
reg s-prune "$(rj "$SW" "$Q1")"
[[ ! -d "$DHX_MINI_ORPHAN_RECORDS/old-session" && -d "$DHX_MINI_ORPHAN_RECORDS/s-reg" ]] && ok "lifecycle: a register prunes session dirs older than 14 days, keeps fresh ones" || bad "prune"

# ── 6. fail open on bad input ────────────────────────────────────────────────
run 'not json'; [[ $RC -eq 0 && -z "$OUT" ]] && ok "bad stdin: silent exit 0" || bad "bad stdin: rc=$RC"
mkdir -p "$DHX_MINI_ORPHAN_RECORDS/s-corrupt" && echo '{not json' > "$DHX_MINI_ORPHAN_RECORDS/s-corrupt/x.json"
run "$(ask s-corrupt "$Q1")"; [[ $RC -eq 0 && "$(last records)" == 0 && "$(last verdict)" == unregistered ]] && ok "corrupt record: ignored (0 records read), exit 0" || bad "corrupt record: rc=$RC $(tail -n 1 "$DHX_MINI_ORPHAN_LOG" | cut -c1-160)"
run "$(ask '../../etc' "$Q1")"; [[ $RC -eq 0 && "$(last records)" == 0 ]] && ok "a path-shaped session id reads no records" || bad "path session: ${OUT:0:120}"

# ── 7. check() (the corpus replay's verdict) shares the route grammar ────────
cat > "$T/chk.py" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import dhx_orphan_scan as s
W = {"questions": [{"question": "F1 · a"}, {"question": "F2 · b"}, {"question": "F3 · c"}]}
full = "premise settled → F1\nlever → F2\ngeneralization settled\ntrigger settled\ntopic-scope settled"
cases = {
  "mention": s.check([full.replace("generalization settled", "generalization settled — F3 is not ours")], W),
  "missing-trigger": s.check([full.replace("trigger settled\n", "") + "\ntopic-scope → F3"], W),
  "latest": s.check([full.replace("generalization settled", "generalization → F3"), full], W),
  "routed": s.check([full.replace("generalization settled", "generalization → F3")], W),
}
print(" ".join("%s=%s:%s" % (k, r.verdict, r.orphans) for k, r in cases.items()))
PY
C=$(python3 -B "$T/chk.py" "$(dirname "$SCAN")")
grep -q 'mention=orphans:\[3\]' <<<"$C" && ok "check(): a mentioned id is not routed" || bad "check mention: $C"
grep -q 'missing-trigger=unparseable' <<<"$C" && ok "check(): a sweep missing a class is unparseable" || bad "check five-class: $C"
grep -q 'latest=orphans:\[3\]' <<<"$C" && grep -q 'routed=ok:\[\]' <<<"$C" && ok "check(): the LATEST sweep is read; a routed set is ok" || bad "check latest: $C"
R=$(python3 -I "$REPO/scripts/orphan-scan-replay.py" --since 2026-10-09T07:11 "$FIX"/pos-*.jsonl "$FIX"/neg-*.jsonl 2>&1 | head -n 1)
# 17, not the 13 fixture files: a turn ends only at a human message, so 84a6edae's turn holds three
# widgets, abb28d0c's three (F0, F1, then a Q-numbered skip), and neg-11d2b593-L1994 carries the
# orphaned L1983 widget it repairs (counted once, by tool_use id, with its pos- twin). 6 = the orphans.
[[ "$R" == "checked 17 flagged 6 (skip 2 nosweep 0 unparseable 0)" ]] && ok "replay over the fixtures: $R" || bad "replay: $R"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
