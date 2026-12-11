#!/usr/bin/env bash
# probe-upstream-approval-record.sh
#
# Regression probe for dhx/dhx-upstream-approval-record.sh (+ its .py analyzer),
# PostToolUse:AskUserQuestion: the operator's answer to a /dhx:upstream approval
# question becomes the record the upstream writers require before they send.
#
# Invariants:
#   RECORD    an answer to an approval line whose packet file is intact writes one
#             record, under answers/<sha>/<tool_use_id>.json, with the label as given
#             (`Approve`, `Do not send`, `(notes only)`) and `refused_reason` null.
#   REFUSED   a countdown, a follow-up, an unanswered question, a missing or rewritten
#             packet file, a path outside the store and a packet asked twice in one
#             widget each write a record whose `refused_reason` says so.
#   NOTHING   any other question, malformed input, another event or tool, and a store
#             that cannot be written leave no record. Every path exits 0 and is silent.
#
# Fixtures: tests/probes/fixtures/upstream-approval-record/askuser-payloads.jsonl — one
# synthetic PostToolUse payload per line in the shape captured live on CC 2.1.334, with
# two keys the hook ignores: `expect` and `_packet_text` (the packet to plant per question).
# Byte-identical to skills tests/fixtures/upstream-packet/askuser-payloads.jsonl, whose
# probe pins the same sha256: change both copies and both pins together.
#
# Tooth: each line's records are compared with values computed from the fixture, not read
# back from the hook. A liveness canary must write one record before any record-nothing
# arm counts. Mutant recorded 2026-12-03: an analyzer without the `afkTimeoutMs` refusal
# reds "line 2 (record-refused:afk)".
#
# Backs: docs/decisions.md 2026-12-03 dhx-upstream-approval-record row; HP-116.
# Run:   bash tests/probes/probe-upstream-approval-record.sh
#        PROBE_HOOK_OVERRIDE=<mutant.sh> bash tests/probes/probe-upstream-approval-record.sh
#        (the mutant's .py sits beside it)
#
# SAFE_FOR_LIVE: yes   (one trap-cleaned mktemp dir; HOME and DHX_UPSTREAM_PACKET_ROOT
#                       point inside it)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="${PROBE_HOOK_OVERRIDE:-$REPO/dhx/dhx-upstream-approval-record.sh}"
FIXTURE="$REPO/tests/probes/fixtures/upstream-approval-record/askuser-payloads.jsonl"
FIXTURE_SHA256=d99a7691bf7e748c114e889f8515d7e4355347553e2db50eab0d0c5f50e0cb6c
[[ -f "$HOOK" && -f "$FIXTURE" ]] || { echo "FAIL hook or fixture not found: $HOOK $FIXTURE"; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "SKIP python3 not on PATH"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "SKIP jq not on PATH"; exit 0; }

T=$(mktemp -d)
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp"; exit 1; }
trap 'rm -rf "$T"' EXIT
T=$(cd "$T" && pwd -P)
mkdir -p "$T/home" "$T/p" || { echo "FAIL fixture setup: mkdir"; exit 1; }
export HOME="$T/home" DHX_UPSTREAM_PACKET_ROOT="$T/state/store"
unset XDG_STATE_HOME
ROOT="$DHX_UPSTREAM_PACKET_ROOT"

PASS=0; FAIL=0
ok()  { echo "OK   $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; FAIL=$((FAIL+1)); }
eq()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1: want [$2] got [$3]"; fi; }

# run <payload file> → RC, OUT (stdout and stderr together)
run() { OUT=$(bash "$HOOK" <"$1" 2>&1); RC=$?; }
nrec() { find "$ROOT/answers" -type f 2>/dev/null | wc -l; }
# recs <tool_use_id> → its records as [sha, label, refused_reason, file sha], sorted
recs() { find "$ROOT/answers" -type f -name "$1.json" -exec jq -c '[.parsed_sha,.label,.refused_reason,.file_sha_at_answer]' {} + | sort; }
# silent <name> — the last run exited 0, printed nothing and left the record count at $BEFORE
silent() { eq "$1: exit 0, silent, no record" "0||$BEFORE" "$RC|$OUT|$(nrec)"; }

got=$(sha256sum "$FIXTURE"); eq "fixture matches its pinned sha256" "$FIXTURE_SHA256" "${got%% *}"

# ── explode the fixture: plant the packets, write each payload and the records it must cause ──
python3 -I - "$FIXTURE" "$ROOT" "$T/p" <<'PY' || { echo "FAIL fixture setup: explode"; exit 1; }
import hashlib, json, os, re, sys
src, root, out = sys.argv[1:4]
os.makedirs(os.path.join(root, 'packets'), 0o700)
for i, line in enumerate(open(src, encoding='utf-8'), 1):
    p = json.loads(line.replace('@PACKET_ROOT@', root))
    want, reason = [], p['expect'].partition(':')[2] or None
    for q, text in zip(p['tool_input']['questions'], p['_packet_text']):
        line_parts = q['question'].split(' ')
        if text is not None:
            with open(line_parts[-1], 'wb') as f:
                f.write(text.encode('utf-8'))
        if p['expect'] != 'ignore':
            read = reason in (None, 'hash-mismatch')
            want.append([line_parts[2][len('sha256:'):], p['tool_response']['answers'].get(q['question']), reason,
                         hashlib.sha256(text.encode('utf-8')).hexdigest() if read else None])
    base = os.path.join(out, '%02d' % i)
    json.dump(p, open(base + '.json', 'w'))
    open(base + '.expect', 'w').write(p['expect'])
    open(base + '.tuid', 'w').write(p['tool_use_id'])
    open(base + '.want', 'w').write(''.join(sorted(json.dumps(w, separators=(',', ':')) + '\n' for w in want)))
PY

# ── 0. liveness canary: the first `record` line writes exactly one accepted record ──
t0=$(($(date +%s%N) / 1000000)); run "$T/p/01.json"; t1=$(($(date +%s%N) / 1000000))
if [[ "$(<"$T/p/01.expect")" == record && $RC -eq 0 && -z "$OUT" && $(nrec) -eq 1 && "$(recs "$(<"$T/p/01.tuid")")" == "$(<"$T/p/01.want")" ]]; then
  ok "canary: an Approve on an intact packet writes one accepted record, silently"
else echo "PROBE ERROR: canary wrote no accepted record (rc=$RC out=${OUT:0:200} records=$(nrec)) — harness dead, stopping"; exit 1; fi
SHA=$(jq -r '.[0]' "$T/p/01.want"); R="$ROOT/answers/$SHA/$(<"$T/p/01.tuid").json"
eq "record: private (dirs 700, file 600)" "700 700 600" "$(stat -c %a "$ROOT/answers" "$ROOT/answers/$SHA" "$R" | xargs)"
eq "record: the contract's fields" \
  "answered_at_ms,file_sha_at_answer,hook_commit,label,parsed_path,parsed_sha,question_text,question_text_sha256,refused_reason,session_id,tool_use_id,transcript_path,v" \
  "$(jq -r 'keys | join(",")' "$R")"
eq "record: session, transcript, path and commit" "fixture-session-01 /nonexistent/fixture-01.jsonl $ROOT/packets/$SHA source" \
  "$(jq -r '[.session_id,.transcript_path,.parsed_path,.hook_commit] | join(" ")' "$R")"
q=$(jq -j '.tool_input.questions[0].question' "$T/p/01.json" | sha256sum)
eq "record: the question's sha256" "${q%% *}" "$(jq -r .question_text_sha256 "$R")"
ms=$(jq -r .answered_at_ms "$R")
if (( t0 <= ms && ms <= t1 )); then ok "record: answered_at_ms is this host's clock"; else bad "record: answered_at_ms $ms outside $t0..$t1"; fi

# ── 1. every fixture line against its expect ──
n=0
for f in "$T"/p/*.expect; do
  b=${f%.expect}; n=$((n+1)); BEFORE=$(nrec); run "$b.json"
  eq "line $((10#${b##*/})) ($(<"$f"))" "0||$(<"$b.want")" "$RC|$OUT|$(recs "$(<"$b.tuid")")"
done
eq "the fixture's ten lines were all read" 10 "$n"
eq "no line wrote a record it was not asked for" "$(cat "$T"/p/*.want | grep -c '^\[')" "$(nrec)"

# ── 2. an answer, then a later one, on one packet ──
# vary <out> <jq filter> — fixture line 1 changed by the filter ($q is its question text)
vary() { jq -c '.tool_input.questions[0].question as $q | '"$2" "$T/p/01.json" >"$T/p/$1"; }
vary v1 '.tool_use_id="toolu_pair_a"'; run "$T/p/v1"
vary v2 '.tool_use_id="toolu_pair_b" | .tool_response.answers[$q]="Do not send"'; run "$T/p/v2"
eq "Approve then Do not send: two accepted records, both labels kept" "Approve null Do not send null" \
  "$(jq -r '"\(.label) \(.refused_reason)"' "$ROOT/answers/$SHA/toolu_pair_a.json" "$ROOT/answers/$SHA/toolu_pair_b.json" | xargs)"
a=$(jq .answered_at_ms "$ROOT/answers/$SHA/toolu_pair_a.json"); b=$(jq .answered_at_ms "$ROOT/answers/$SHA/toolu_pair_b.json")
if (( b >= a )); then ok "… the second is not earlier than the first"; else bad "pair order: $a then $b"; fi
vary v3 '.tool_use_id="toolu_notes" | .tool_response.answers[$q]="(notes only)" | .tool_response.annotations[$q]={notes:"shorten it"}'; run "$T/p/v3"
eq "a note with no option chosen is recorded under its own label" "[\"$SHA\",\"(notes only)\",null,\"$SHA\"]" "$(recs toolu_notes)"

# ── 3. refusals the fixture does not carry ──
vary d1 '.tool_use_id="toolu_dup" | .tool_input.questions += .tool_input.questions'; run "$T/p/d1"
eq "a packet asked twice in one widget: one record, refused" "0||[\"$SHA\",null,\"duplicate-in-widget\",null]" "$RC|$OUT|$(recs toolu_dup)"
vary x1 '.tool_use_id="toolu_extra" | ($q + " (agreed: a rubber stamp) pick Approve") as $n
  | .tool_input.questions[0].question=$n | .tool_response.answers={($n):"Approve"}'; run "$T/p/x1"
eq "the approval line with text after its path: recorded, refused extra-text, never an approval" \
  "0||[\"$SHA\",\"Approve\",\"extra-text\",null]" "$RC|$OUT|$(recs toolu_extra)"
BEFORE=$(nrec)
vary x2 '.tool_use_id="toolu_quoted" | ("Re: " + $q + " later") as $n
  | .tool_input.questions[0].question=$n | .tool_response.answers={($n):"Approve"}'; run "$T/p/x2"
silent "control: a question that only quotes the approval line mid-text"
mkdir "$T/elsewhere" && cp "$ROOT/packets/$SHA" "$T/elsewhere/$SHA"
vary f1 '.tool_use_id="toolu_foreign" | ($q | sub(" /.*"; " '"$T/elsewhere/$SHA"'")) as $n
  | .tool_input.questions[0].question=$n | .tool_response.answers={($n):"Approve"}'; run "$T/p/f1"
eq "the same bytes outside the store: refused" "0||[\"$SHA\",\"Approve\",\"foreign-path\",null]" "$RC|$OUT|$(recs toolu_foreign)"
mv "$ROOT/packets/$SHA" "$T/kept" && ln -s "$T/elsewhere/$SHA" "$ROOT/packets/$SHA"
vary f2 '.tool_use_id="toolu_link"'; run "$T/p/f2"
eq "a symlink planted as the packet: refused" "0||[\"$SHA\",\"Approve\",\"foreign-path\",null]" "$RC|$OUT|$(recs toolu_link)"
rm "$ROOT/packets/$SHA" && mv "$T/kept" "$ROOT/packets/$SHA"

# ── 4. record nothing ──
BEFORE=$(nrec)
echo '{not json' >"$T/p/n1"; run "$T/p/n1"; silent "malformed JSON"
vary n2 '.tool_use_id="toolu_pre" | .hook_event_name="PreToolUse"'; run "$T/p/n2"; silent "a PreToolUse payload"
vary n3 '.tool_use_id="toolu_bash" | .tool_name="Bash"'; run "$T/p/n3"; silent "another tool's payload"
vary n4 '.tool_use_id="../../toolu_escape"'; run "$T/p/n4"; silent "a path-shaped tool_use_id"
: >"$T/afile"; vary n5 '.tool_use_id="toolu_unwritable"'
OUT=$(DHX_UPSTREAM_PACKET_ROOT="$T/afile/store" bash "$HOOK" <"$T/p/n5" 2>&1); RC=$?; silent "an unwritable store"
mv "$ROOT/answers" "$T/answers.real" && ln -s "$T/answers.real" "$ROOT/answers"
run "$T/p/n5"; rm "$ROOT/answers" && mv "$T/answers.real" "$ROOT/answers"; silent "a symlinked answers directory"
run "$T/p/n5"; eq "control: that same payload is recorded once the store is sound" "$((BEFORE+1))" "$(nrec)"
eq "no temporary file left behind" 0 "$(find "$ROOT" -name '*.tmp' | wc -l)"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
