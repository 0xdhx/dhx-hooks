#!/usr/bin/env bash
# probe-posture-watch.sh — scripts/dhx-posture-watch.sh, the hourly posture timer that turns the three
# posture checks' verdicts into hub alerts (producer `posture`). Backs the docs/decisions.md
# 2026-11-21 posture-timer row and design note § 5 "Operator alarms (F3)".
#
# WHAT MUST NOT REGRESS (the ruling's acceptance points, each against the REAL checks on fixtures):
#   [2]-[3]   (a) a changed-SHA guard state fires ONE hub alert whose title and body carry the alert
#             text, high / human; a steady state stays that one alert
#   [4]       a DIFFERENT bad state closes the old alert and fires a new one
#   [5]       (d) a check that cannot decide (baseline gone) leaves the open alert as it was, and the
#             heartbeat says degraded
#   [6]       (c) a healthy run closes the open alert, heartbeat ok
#   [7]       (b) a run killed between the state check and the emit records nothing — no outbox
#             line, no seen-marker — so the next run fires
#   [8]-[9]   key coverage and global-file coverage gaps fire normal / either, and close when fixed
#   [10]      the open-alert reader agrees with the REAL dhx-hub-emit's file format (fire, then a
#             healthy run's close lands) — SKIP when cross-repo's CLI or the posture registration is
#             not on this machine (the sealed jail)
#   [11]-[14] cc-circuit-breakers (2026-11-26), the REAL scripts/verify-cc-circuit-breakers.sh on a
#             synthetic build (tests/probes/lib/cb-synthetic-build.sh, the wiring probe's own builder)
#             against a baseline --print'ed from it: a DRIFT fires normal / human with the monitor's
#             diff as the body; an EMPTY extraction fires; no installed build and a missing baseline
#             are could-not-decide (the open alert stays, heartbeat degraded), not a pass and not a
#             DRIFT; restored, the alert closes
#   [15]-[21] local-backup and local-backup-weekly (2026-11-29), the REAL scripts/local-backup-check.py
#             on a fixture enrollment, a systemctl stub and the shared sample status document
#             tests/probes/fixtures/local-backup-status-v1.json (the writer side tests against the same
#             file): not enrolled is silent ([1]); the sample reads healthy; 36 h without a success
#             fires one normal / either alert whose key holds as time passes; a failed data check
#             fires its own alert, and a fresh snapshot closes the freshness alert without closing the
#             weekly one; a future or empty stamp is could-not-decide; an inactive timer fires and a
#             failed systemctl query is could-not-decide; no weekly result for 8 days fires; a missing
#             status file fires "never succeeded"; a retired enrollment silences and closes both
#   [22]      (2026-12-05) a different bad state whose fire fails keeps the old alert open (no close),
#             heartbeat degraded; the next run fires the new alert and closes the old one
#   [23]-[26] (2026-12-07) extra backup enrollments, one backup-<name> / backup-<name>-weekly pair per
#             <name>.json beside local-backup.json: two enrollments, one 48 h stale, raise exactly one
#             alert naming the stale one; a weekly.last_attempt with rc 11 fires the weekly alert in
#             the next pass, its title carrying the code; retiring closes an enrollment's alert while a
#             bare delete leaves it open (absence never reads as recovery); a badly named or -weekly
#             file makes the listing undecided (heartbeat degraded) while the valid enrollments are
#             still judged, and a missing weekly program fires
#   [27]      (2026-12-12) a compiled Claude Code build (the monitor's exit 4) beside a clean JavaScript
#             build, with a cc-circuit-breakers drift alert open: check reads unmeasured (rc 4); the run
#             leaves the alert open and fires nothing, and the heartbeat is ok with unmeasured counted
#             apart from undecided (before, it was undecided and every heartbeat read degraded); removed,
#             the alert closes
#   [28]      (2026-12-12) cc-bash-ask-volume, the REAL scripts/cc-bash-asks.py on a fixture ask log and
#             threshold: no threshold reads unmeasured (rc 4, heartbeat ok, nothing fired); asks reaching the
#             threshold fire ONE normal / human alert whose text carries no count, so one more ask leaves the
#             same key; a .drops line inside the window is could-not-decide (the alert stays open, heartbeat
#             degraded); a log under the threshold closes it
#   [29]      (2026-12-12) cc-prompt-replay, the REAL scripts/cc-prompt-replay.py judging fixture
#             observations (DHX_PROMPT_REPLAY_NO_RUN=1: nothing is launched): a drifted cell fires one
#             normal / human alert naming the build and cell; the observation gone reads unmeasured (the
#             alert stays open, heartbeat ok); the clean observation restored closes it
#   [30]-[34] (2026-12-15) a snapshots-dir enrollment (x870e-repo's kind), judged from <repo>/snapshots on a
#             fixed clock: a snapshot 2 h old is healthy and lists NO weekly check; newest 37 h old fires ONE
#             high / either alert naming the repo, the 36 h bound and the newest instant, its key holding six
#             hours later; an empty dir fires "has never received a snapshot" (closing the stale one); a
#             missing snapshots dir, a missing repo dir and a future mtime are could-not-decide (the alert
#             stays, heartbeat degraded); a fresh snapshot closes it; retired, silent and closed
#
# THE EMITTER is a stub found FIRST ON PATH ($T/bin/dhx-hub-emit), never a shell function: it writes
# minimal alert/heartbeat records to the --outbox-dir it is handed, with the CLI's documented
# semantics (fire on an open key and close on a closed key append nothing), and logs its argv. HOME is a
# fixture dir, so the driver's fallback (~/.claude/dhx-tools/dhx-hub-emit) cannot reach the real one,
# and DHX_POSTURE_OUTBOX_DIR is always a fixture dir: no live outbox is ever written. [10] runs the
# real CLI against a fixture outbox only.
#
# Run: bash tests/probes/probe-posture-watch.sh
#
# SAFE_FOR_LIVE: yes   (HOME, the outbox, settings, the guard, its baseline, the key-guard config and
#                       the secret-audit root are all under one mktemp dir; the emitter is a PATH stub;
#                       [10] runs the real cross-repo CLI with --outbox-dir in that dir, reading its
#                       committed routes file only. The local-backup cells read a fixture enrollment
#                       dir, a systemctl stub and a fixed clock, never the live user manager or backup
#                       state. No live hub, no network, no writes outside $T.)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (about 60 driver runs, each nine to fourteen checks on tiny fixtures; the circuit-breaker
#                      check extracts each synthetic build once, then reads its cached snapshot)
# SUITE_TIMEOUT: 180

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
DRIVER="$REPO/scripts/dhx-posture-watch.sh"
[[ -f "$DRIVER" ]] || { echo "FAIL driver not found: $DRIVER"; exit 1; }
REAL_CLI="${DHX_PROBE_HUB_EMIT_CLI:-/home/dhx/repos/cross-repo/scripts/signals/dhx-hub-emit.cjs}"

T="$(mktemp -d "${TMPDIR:-/tmp}/probe-posture-watch.XXXXXX")"
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d under ${TMPDIR:-/tmp}"; exit 1; }
trap 'rm -rf "$T"' EXIT
PASSED=0; FAILED=0
ok()   { echo "OK   $1"; PASSED=$((PASSED + 1)); }
fail() { echo "FAIL $1"; [ -n "${2:-}" ] && printf '     %s\n' "$2"; FAILED=$((FAILED + 1)); }
chk()  { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1" "expected [$2], got [$3]"; fi; }

H="$T/home"; OB="$T/outbox"; WORK="$T/work"; NOREPOS="$T/norepos"
PCFG="$T/posture-config"; LBS="$T/lb-state"; PNOW=""   # local-backup fixtures: no enrollment until [15]
SAMPLE="$REPO/tests/probes/fixtures/local-backup-status-v1.json"
mkdir -p "$H/.claude" "$H/.ssh" "$H/repos/dotfiles/claude" "$H/repos/dotfiles/agents" "$OB" "$WORK" "$NOREPOS" "$T/bin" \
  || { echo "FAIL fixture setup: fixture dirs under $T"; exit 1; }

# ── The stub emitter ──────────────────────────────────────────────────────────
cat > "$T/bin/dhx-hub-emit" <<'STUB'
#!/usr/bin/env bash
# Probe stub of dhx-hub-emit: <producer> <verb> [key] [--flag=value | --flag value]… --outbox-dir D
set -uo pipefail
producer=$1 verb=$2; shift 2
key=""; declare -A F=()
if [ "$verb" = fire ] || [ "$verb" = close ]; then key=$1; shift; fi
while [ $# -gt 0 ]; do
  case "$1" in
    --*=*) f=${1%%=*}; F[${f#--}]=${1#*=}; shift ;;
    --*)   F[${1#--}]=$2; shift 2 ;;
    *)     echo "stub: stray $1" >&2; exit 64 ;;
  esac
done
D=${F[outbox-dir]:?stub: --outbox-dir required}
jq -nc --args '$ARGS.positional' "$producer" "$verb" "$key" >> "$D/calls.log"
if [ -e "$D/kill-on-next-emit" ]; then rm -f "$D/kill-on-next-emit"; kill -KILL 0; fi
if [ "$verb" = fire ] && [ -e "$D/fail-next-fire" ]; then rm -f "$D/fail-next-fire"; echo "stub: forced fire failure" >&2; exit 1; fi
file="$D/$producer.jsonl"; touch "$file"
# open? → the highest #n for the key, open when its last transition is fired (the CLI's scanFile rule).
# A STABLE sort on the number alone keeps file order inside one #n, so its last-written transition wins:
# a plain `sort -n` breaks the tie by text, ranks "1 fired" after "1 closed", and refuses a re-fire of a
# closed key as already open (2026-12-12, found by [27], the first cell to re-fire a closed key).
state=$(jq -Rr --arg p "$producer:$key#" 'fromjson? | select(.kind == "alert" and (.dedupe_key | startswith($p)))
          | "\(.dedupe_key | ltrimstr($p)) \(.transition)"' "$file" | sort -s -k1,1n | tail -n 1)
n=${state%% *}; last=${state#* }; [ -n "$state" ] || { n=0; last=none; }
case "$verb" in
  fire)
    [ "$last" = fired ] && { echo "already open" >&2; exit 0; }
    jq -nc --arg dk "$producer:$key#$((n + 1))" --arg t "${F[title]}" --arg b "${F[body]:-}" --arg s "${F[severity]}" \
      --arg a "${F[actor]}" --arg r "${F[repo]}" --arg u "${F[url]}" \
      '{kind:"alert", dedupe_key:$dk, transition:"fired", title:$t, body:$b, severity:$s, actor:$a, repo:$r, url:$u}' >> "$file" ;;
  close)
    [ "$last" = fired ] || { echo "not open" >&2; exit 0; }
    jq -nc --arg dk "$producer:$key#$n" '{kind:"alert", dedupe_key:$dk, transition:"closed"}' >> "$file" ;;
  heartbeat)
    jq -nc --arg s "${F[status]}" --argjson c "${F[counts]:-null}" '{kind:"heartbeat", outcome:{status:$s}, counts:$c}' >> "$file" ;;
esac
STUB
chmod +x "$T/bin/dhx-hub-emit" || { echo "FAIL fixture setup: chmod stub"; exit 1; }
# The systemctl stub for the local-backup checks: `--user show -p … <unit>` prints the unit's state
# from $T/timer-<unit> ("<load> <enabled> <active>", default loaded enabled active); exits 1 while
# $T/systemctl-fail exists.
cat > "$T/bin/systemctl-stub" <<STUB
#!/usr/bin/env bash
[ -e "$T/systemctl-fail" ] && { echo "stub: bus unavailable" >&2; exit 1; }
unit="\${@: -1}"; L=loaded U=enabled A=active
[ -f "$T/timer-\$unit" ] && read -r L U A < "$T/timer-\$unit"
printf 'LoadState=%s\nUnitFileState=%s\nActiveState=%s\n' "\$L" "\$U" "\$A"
STUB
chmod +x "$T/bin/systemctl-stub" || { echo "FAIL fixture setup: chmod systemctl stub"; exit 1; }

# ── Fixture machine: every check healthy ──────────────────────────────────────
GUARD="$T/gsd-secret-read-guard.js"; echo 'console.log("fixture guard");' > "$GUARD"
BASE="$T/baseline.json"
jq -n --arg s "$(sha256sum "$GUARD" | cut -c1-16)" '{guard_basename:"gsd-secret-read-guard.js", sha256_16:$s}' > "$BASE" \
  || { echo "FAIL fixture setup: baseline"; exit 1; }
cp "$BASE" "$T/baseline.keep" || { echo "FAIL fixture setup: baseline copy"; exit 1; }
printf 'not-a-key\n' > "$H/.ssh/id_ed25519" && printf 'ssh-ed25519 AAAA fixture\n' > "$H/.ssh/id_ed25519.pub" && : > "$H/.ssh/config" \
  || { echo "FAIL fixture setup: ssh fixture"; exit 1; }
printf '{"ssh_configs":["~/.ssh/config"],"extra_key_basenames":[]}\n' > "$T/keyguard.json"
printf 'fixture global rules\n' > "$H/repos/dotfiles/claude/CLAUDE.md" && printf 'fixture agents\n' > "$H/repos/dotfiles/agents/AGENTS.md" \
  || { echo "FAIL fixture setup: dotfiles fixture"; exit 1; }
# settings <guard matcher> <with ask rules: yes|no> <with key deny: yes|no>
settings() {
  jq -n --arg m "$1" --arg ask "$2" --arg deny "$3" '{
    permissions: {
      deny: (if $deny == "yes" then ["Read(~/.ssh/id_ed25519)"] else [] end),
      ask:  (if $ask == "yes" then ["Edit(~/repos/dotfiles/claude/CLAUDE.md)", "Edit(~/repos/dotfiles/agents/AGENTS.md)"] else [] end) },
    hooks: { PreToolUse: [ { matcher: $m, hooks: [ { type: "command",
      command: "node \"$HOME/.claude/hooks/gsd-secret-read-guard.js\"" } ] } ] } }' > "$H/.claude/settings.json"
}
settings "Read|Grep|Bash" yes yes || { echo "FAIL fixture setup: settings"; exit 1; }
# The circuit-breaker check: one synthetic build and a baseline the real monitor prints from it.
# shellcheck source=tests/probes/lib/cb-synthetic-build.sh
. "$REPO/tests/probes/lib/cb-synthetic-build.sh" || { echo "FAIL fixture setup: cannot source lib/cb-synthetic-build.sh"; exit 1; }
CBV="$T/ccv"; CBB="$T/cb-base.txt"; CBC="$T/cb-cache"; mkdir -p "$CBV" "$CBC" "$T/ccv-empty"
cb_synthetic_build "$CBV/9.0.0" "$REG6" "$GEN_OTHER" || { echo "FAIL fixture setup: synthetic CC build"; exit 1; }
CC_CB_CACHE_DIR="$CBC" bash "$REPO/scripts/verify-cc-circuit-breakers.sh" --print "$CBV/9.0.0" > "$CBB" 2>/dev/null \
  && grep -q '^registry ' "$CBB" || { echo "FAIL fixture setup: --print baseline from the synthetic build"; exit 1; }
cp "$CBB" "$T/cb-base.keep" || { echo "FAIL fixture setup: baseline copy"; exit 1; }
CB_DIR=$CBV   # what drive hands the monitor as CC_VERSIONS_DIR; [13] points it at an empty dir
# The ask-volume check: an empty ask log and a threshold of 3 (healthy). [28] moves both.
ASKLOG="$T/asks.jsonl"; ASKCFG="$T/askvol.json"
printf '{"window_hours":48,"threshold":3}\n' > "$ASKCFG" || { echo "FAIL fixture setup: ask-volume config"; exit 1; }
# The prompt-replay check: one build, three cells, and a clean observation under the key the script
# computes for that build (it judges cached observations only here: DHX_PROMPT_REPLAY_NO_RUN=1).
RPV="$T/rpv"; RPC="$T/rpc"; RPCFG="$T/rpl.json"; RPSET="$T/rpl-settings.json"; mkdir -p "$RPV" "$RPC"
cp "$CBV/9.0.0" "$RPV/9.0.0" && chmod +x "$RPV/9.0.0" && printf '{"permissions":{"deny":[]}}\n' > "$RPSET" \
  || { echo "FAIL fixture setup: replay build"; exit 1; }
jq -n '{cells: [
  {id: "control-ask", role: "control-ask", command: "a", marker: null,
   expect: [{from: "9.0.0", to: null, outcome: "ask", decision_reason_type: "safetyCheck",
             classifier_approvable: false, decision_reason_code: null}]},
  {id: "control-pass", role: "control-pass", command: "b", marker: "m", expect: [{from: "9.0.0", to: null, outcome: "ran"}]},
  {id: "shape", command: "c", marker: "m", expect: [{from: "9.0.0", to: null, outcome: "ran"}]}]}' > "$RPCFG" \
  || { echo "FAIL fixture setup: replay config"; exit 1; }
RPKEY=$(DHX_PROMPT_REPLAY_CONFIG="$RPCFG" DHX_PROMPT_REPLAY_SETTINGS="$RPSET" DHX_PROMPT_REPLAY_CACHE="$RPC" \
  python3 -B "$REPO/scripts/cc-prompt-replay.py" key "$RPV/9.0.0") && [[ $RPKEY =~ ^[0-9a-f]{16}$ ]] \
  || { echo "FAIL fixture setup: replay key"; exit 1; }
RPOBS="$RPC/obs/9.0.0/$RPKEY.json"; mkdir -p "${RPOBS%/*}"
rpl_obs() { # <shape outcome> → writes the observation for 9.0.0
  jq -n --arg o "$1" '{v:1, build:{ver:"9.0.0"}, cells:{
    "control-ask": {outcome:"ask", decision_reason_type:"safetyCheck", classifier_approvable:false, decision_reason_code:null},
    "control-pass": {outcome:"ran"},
    shape: (if $o == "ask" then {outcome:"ask", decision_reason_type:"safetyCheck", classifier_approvable:false,
                                 decision_reason_code:null, reason:"fixture reason"} else {outcome:$o} end)}}' > "$RPOBS"
}
rpl_obs ran || { echo "FAIL fixture setup: replay observation"; exit 1; }

# drive <verb> → the driver's rc; stdout+stderr in $T/last.out. cwd is a scratch dir; CLAUDE_CONFIG_DIR
# and DHX_WATCH_DIR are dropped so nothing resolves to a live path.
drive() {
  (cd "$WORK" && env -u CLAUDE_CONFIG_DIR -u DHX_WATCH_DIR PATH="$T/bin:$PATH" HOME="$H" \
     DHX_POSTURE_OUTBOX_DIR="$OB" DHX_GSD_GUARD_PATH="$GUARD" DHX_GSD_GUARD_BASELINE="$BASE" \
     DHX_KEY_GUARD_CONFIG="$T/keyguard.json" DHX_SECRET_AUDIT_ROOT="$NOREPOS" \
     CC_VERSIONS_DIR="$CB_DIR" CC_CB_BASELINE="$CBB" CC_CB_CACHE_DIR="$CBC" \
     DHX_BASH_ASK_LOG="$ASKLOG" DHX_BASH_ASK_VOLUME_CONFIG="$ASKCFG" \
     DHX_PROMPT_REPLAY_VERSIONS_DIR="$RPV" DHX_PROMPT_REPLAY_CONFIG="$RPCFG" DHX_PROMPT_REPLAY_CACHE="$RPC" \
     DHX_PROMPT_REPLAY_SETTINGS="$RPSET" DHX_PROMPT_REPLAY_NO_RUN=1 \
     DHX_POSTURE_CONFIG_DIR="$PCFG" DHX_POSTURE_SYSTEMCTL="$T/bin/systemctl-stub" DHX_POSTURE_NOW="$PNOW" \
     setsid -w bash "$DRIVER" "$1" > "$T/last.out" 2>&1) 2>/dev/null  # [7]'s kill: no job notice
  echo $?
}
F="$OB/posture.jsonl"
nrec()   { [ -f "$F" ] && jq -c "select($1)" "$F" | wc -l | tr -d ' ' || echo 0; }
nlines() { [ -f "$F" ] && wc -l < "$F" | tr -d ' ' || echo 0; }
last_hb() { [ -f "$F" ] && jq -r 'select(.kind == "heartbeat") | .outcome.status' "$F" | tail -n 1; }
open_of() { # <check prefix> → the open keys the stub's file shows, space-joined
  [ -f "$F" ] || return 0
  jq -r '"\(.dedupe_key) \(.transition)"' "$F" 2>/dev/null | awk '$1 ~ /^posture:/ { split($1, a, "#"); last[a[1]] = $2 }
    END { for (k in last) if (last[k] == "fired") print substr(k, 9) }' | grep "^$1" | sort | tr '\n' ' ' | sed 's/ $//'
}

# ── [1] baseline: every check healthy → no alert, heartbeat ok ────────────────
chk "[1] check: all nine fixture checks decide healthy (the baseline the arms move from; the census
#     sees no cache under the fixture HOME, healthy at zero; no local-backup enrollment, so both silent)" \
  "gsd-secret-guard: ok (rc 0)|key-coverage: ok (rc 0)|global-canon-coverage: ok (rc 0)|cache-census: ok (rc 0)|cc-circuit-breakers: ok (rc 0)|cc-bash-ask-volume: ok (rc 0)|cc-prompt-replay: ok (rc 0)|local-backup: ok (rc 0)|local-backup-weekly: ok (rc 0)" \
  "$(drive check >/dev/null; tr '\n' '|' < "$T/last.out" | sed 's/|$//')"
rc=$(drive run)
chk "[1] run on a healthy machine: rc 0, no alert, one heartbeat ok" "0|0|ok" "$rc|$(nrec '.kind == "alert"')|$(last_hb)"

# ── [2]-[3] (a) a changed SHA fires one alert carrying the alert text ─────────
echo 'console.log("changed under you");' > "$GUARD"
NEWSHA=$(sha256sum "$GUARD" | cut -c1-16)
rc=$(drive run)
REC=$(jq -c 'select(.kind == "alert" and .transition == "fired")' "$F" 2>/dev/null | tail -n 1)
chk "[2] changed SHA: rc 0 and exactly one fired alert" "0|1" "$rc|$(nrec '.kind == "alert" and .transition == "fired"')"
chk "[2] ...keyed posture:gsd-secret-guard.<digest12>#1, severity high, actor human, repo hooks" "yes|high|human|hooks" \
  "$([[ "$(jq -r '.dedupe_key' <<<"$REC")" =~ ^posture:gsd-secret-guard\.[0-9a-f]{12}#1$ ]] && echo yes || echo no)|$(jq -r .severity <<<"$REC")|$(jq -r .actor <<<"$REC")|$(jq -r .repo <<<"$REC")"
chk "[2] ...its title is the watch's first line" "GSD secret-read guard: SHA CHANGED" "$(jq -r .title <<<"$REC")"
BASESHA=$(jq -r .sha256_16 "$BASE")
chk "[2] ...its body carries the alert text (both shas, the probe to run)" "yes" \
  "$(B=$(jq -r .body <<<"$REC"); [[ "$B" == *"SHA CHANGED:  $NEWSHA, baseline $BASESHA"* && "$B" == *probe-gsd-secret-guard-watch.sh* ]] && echo yes || echo no)"
KEY1=$(jq -r '.dedupe_key | sub("^posture:"; "") | sub("#[0-9]+$"; "")' <<<"$REC")
CALLS=$(wc -l < "$OB/calls.log")
rc=$(drive run)
chk "[3] the same state next hour: the driver fires again, the hub (stub) appends nothing new" "0|1|$KEY1" \
  "$rc|$(nrec '.kind == "alert" and .transition == "fired"')|$(open_of gsd-secret-guard)"
chk "[3] ...the driver did call fire (it judges afresh, keeps no seen-state)" "yes" \
  "$([[ "$(tail -n +"$((CALLS + 1))" "$OB/calls.log")" == *"\"fire\",\"$KEY1\""* ]] && echo yes || echo no)"

# ── [4] a different bad state closes the old alert and opens a new one ─────────
settings "Read" yes yes
rc=$(drive run)
KEY2=$(open_of gsd-secret-guard)
chk "[4] SHA changed AND matcher narrowed: old key closed, one new open key" "0|1|yes" \
  "$rc|$(nrec ".transition == \"closed\" and .dedupe_key == \"posture:$KEY1#1\"")|$([[ -n "$KEY2" && "$KEY2" != "$KEY1" && "$KEY2" != *' '* ]] && echo yes || echo no)"
chk "[4] ...the new alert's title names both states" "GSD secret-read guard: BASH UNCOVERED, SHA CHANGED" \
  "$(jq -r 'select(.transition == "fired") | .title' "$F" | tail -n 1)"

# ── [5] (d) could not decide → the alert stays as it was ──────────────────────
rm -f "$BASE"
N0=$(nrec '.kind == "alert"')
rc=$(drive run)
chk "[5] baseline gone (guard watch rc 3): no fire, no close, the open alert unchanged" "0|$N0|$KEY2" \
  "$rc|$(nrec '.kind == "alert"')|$(open_of gsd-secret-guard)"
chk "[5] ...and the heartbeat says degraded, with undecided counted" "degraded|1" \
  "$(last_hb)|$(jq -r 'select(.kind == "heartbeat") | .counts.undecided' "$F" | tail -n 1)"

# ── [6] (c) healthy again → the open alert closes ─────────────────────────────
echo 'console.log("fixture guard");' > "$GUARD"; cp "$T/baseline.keep" "$BASE"; settings "Read|Grep|Bash" yes yes
rc=$(drive run)
chk "[6] guard restored: rc 0, its open alert closed, none open, heartbeat ok" "0|1||ok" \
  "$rc|$(nrec ".transition == \"closed\" and .dedupe_key == \"posture:$KEY2#1\"")|$(open_of gsd-secret-guard)|$(last_hb)"

# ── [7] (b) killed between the check and the emit → nothing recorded, next run fires ──
echo 'console.log("changed again");' > "$GUARD"
LINES0=$(nlines); : > "$OB/kill-on-next-emit"
rc=$(drive run)
chk "[7] a run killed at its first emit dies (non-zero) and appends no outbox line" "yes|$LINES0" \
  "$([ "$rc" -ne 0 ] && echo yes || echo "no(rc=$rc)")|$(nlines)"
chk "[7] ...and leaves no seen-marker anywhere under HOME (the legacy mkdir-marker dir included)" "0" \
  "$(find "$H" -path '*gsd-secret-guard-watch*' 2>/dev/null | wc -l | tr -d ' ')"
rc=$(drive run)
chk "[7] the next run fires the alert" "0|1" "$rc|$(open_of gsd-secret-guard | wc -w | tr -d ' ')"
echo 'console.log("fixture guard");' > "$GUARD"; drive run >/dev/null

# ── [8] key coverage: a gap fires normal / either, a fix closes it ────────────
settings "Read|Grep|Bash" yes no
rc=$(drive run)
KREC=$(jq -c 'select(.transition == "fired" and (.dedupe_key | startswith("posture:key-coverage.")))' "$F" | tail -n 1)
chk "[8] key deny rule removed: one key-coverage alert, normal / either, body names the key and the paste line" "0|normal|either|yes" \
  "$rc|$(jq -r .severity <<<"$KREC")|$(jq -r .actor <<<"$KREC")|$([[ "$(jq -r .body <<<"$KREC")" == *'permissions.deny += "Read(~/.ssh/id_ed25519)"'* ]] && echo yes || echo no)"
settings "Read|Grep|Bash" yes yes; drive run >/dev/null
chk "[8] ...restored: the key-coverage alert closes" "" "$(open_of key-coverage)"

# ── [9] global-file coverage: a gap fires, a fix closes it ────────────────────
settings "Read|Grep|Bash" no yes
rc=$(drive run)
GREC=$(jq -c 'select(.transition == "fired" and (.dedupe_key | startswith("posture:global-canon-coverage.")))' "$F" | tail -n 1)
chk "[9] Edit ask rules removed: one global-canon-coverage alert, normal, title from the audit line" "0|normal|yes" \
  "$rc|$(jq -r .severity <<<"$GREC")|$([[ "$(jq -r .title <<<"$GREC")" == 'global-instructions guard: '* ]] && echo yes || echo no)"
settings "Read|Grep|Bash" yes yes; drive run >/dev/null
chk "[9] ...restored: nothing open for any check, heartbeat ok" "|ok" "$(open_of '')|$(last_hb)"

# ── [10] the open-alert reader against the REAL emitter's file format ─────────
ROUTES="$(dirname "$REAL_CLI")/hub-routes.json"
if [[ -f "$REAL_CLI" ]] && command -v node >/dev/null 2>&1 \
   && [[ "$(jq -r '.producers.posture.keepalive_hours // empty' "$ROUTES" 2>/dev/null)" =~ ^[0-9]+$ ]]; then
  RB="$T/realbin"; ROB="$T/real-outbox"
  mkdir -p "$RB" "$ROB" && ln -s "$REAL_CLI" "$RB/dhx-hub-emit" || { echo "FAIL fixture setup: real-CLI link"; exit 1; }
  rdrive() {
    (cd "$WORK" && env -u CLAUDE_CONFIG_DIR -u DHX_WATCH_DIR -u DHX_HUB_ROUTES PATH="$RB:$PATH" HOME="$H" \
       DHX_POSTURE_OUTBOX_DIR="$ROB" DHX_GSD_GUARD_PATH="$GUARD" DHX_GSD_GUARD_BASELINE="$BASE" \
       DHX_KEY_GUARD_CONFIG="$T/keyguard.json" DHX_SECRET_AUDIT_ROOT="$NOREPOS" \
       CC_VERSIONS_DIR="$CB_DIR" CC_CB_BASELINE="$CBB" CC_CB_CACHE_DIR="$CBC" \
       bash "$DRIVER" run > "$T/real.out" 2>&1)
    echo $?
  }
  echo 'console.log("real-cli sha");' > "$GUARD"
  r1=$(rdrive)
  r1f=$(jq -c 'select(.kind == "alert" and .transition == "fired")' "$ROB/posture.jsonl" 2>/dev/null | wc -l | tr -d ' ')
  echo 'console.log("fixture guard");' > "$GUARD"
  r2=$(rdrive)
  r2c=$(jq -c 'select(.kind == "alert" and .transition == "closed")' "$ROB/posture.jsonl" 2>/dev/null | wc -l | tr -d ' ')
  chk "[10] real dhx-hub-emit: a bad run fires (1), the healthy run's reader finds it open and closes it (1)" "0|1|0|1" \
    "$r1|$r1f|$r2|$r2c"
  [[ "$r1|$r2" == "0|0" ]] || echo "     real-CLI output: $(tr '\n' '|' < "$T/real.out" | head -c 400)"
else
  echo "SKIP [10] the real dhx-hub-emit ($REAL_CLI) or the posture registration in its routes file is not here"
fi

# ── [11]-[14] cc-circuit-breakers: the real monitor on a synthetic build ────────
drive run >/dev/null   # whatever [10] left, a clean slate for the check below
sed '0,/^registry /{/^registry /d}' "$T/cb-base.keep" > "$CBB"   # the baseline loses one registry key
rc=$(drive run)
CREC=$(jq -c 'select(.transition == "fired" and (.dedupe_key | startswith("posture:cc-circuit-breakers.")))' "$F" | tail -n 1)
CKEY=$(open_of cc-circuit-breakers)
chk "[11] a registry key the baseline lacks: one cc-circuit-breakers alert, normal / human, titled DRIFT on 9.0.0" "0|1|normal|human|yes" \
  "$rc|$(wc -w <<<"$CKEY" | tr -d ' ')|$(jq -r .severity <<<"$CREC")|$(jq -r .actor <<<"$CREC")|$([[ "$(jq -r .title <<<"$CREC")" == '[cc-circuit-breakers] DRIFT on 9.0.0'* ]] && echo yes || echo no)"
chk "[11] ...its body is the monitor's diff naming the key, then the review line" "yes" \
  "$(B=$(jq -r .body <<<"$CREC"); [[ "$B" == *'> registry '* && "$B" == *'Review: bash ~/repos/hooks/scripts/verify-cc-circuit-breakers.sh --no-cache'* ]] && echo yes || echo no)"
CB_DIR="$T/ccv-empty"; N0=$(nrec '.kind == "alert"')
rc=$(drive run)
chk "[12] no installed build (the monitor's own exit 2, 'nothing was inspected'): undecided — the drift alert stays open, nothing fired or closed, heartbeat degraded" \
  "0|$N0|$CKEY|degraded" "$rc|$(nrec '.kind == "alert"')|$(open_of cc-circuit-breakers)|$(last_hb)"
CB_DIR=$CBV; mv "$CBB" "$T/cb-base.away"
rc=$(drive run)
chk "[12] a missing baseline (monitor exit 3): undecided the same way" "0|$N0|$CKEY|degraded" \
  "$rc|$(nrec '.kind == "alert"')|$(open_of cc-circuit-breakers)|$(last_hb)"
cp "$T/cb-base.keep" "$CBB"; rm -f "$T/cb-base.away"
rc=$(drive run)
chk "[13] baseline restored: the drift alert closes, heartbeat ok" "0|1||ok" \
  "$rc|$(nrec ".transition == \"closed\" and .dedupe_key == \"posture:$CKEY#1\"")|$(open_of cc-circuit-breakers)|$(last_hb)"
printf 'a build with none of the anchors\n' > "$CBV/9.9.9"
rc=$(drive run)
EREC=$(jq -c 'select(.transition == "fired" and (.dedupe_key | startswith("posture:cc-circuit-breakers.")))' "$F" | tail -n 1)
chk "[14] a newer build none of whose anchors match (monitor exit 2): it fires, naming that build" "0|1|yes" \
  "$rc|$(open_of cc-circuit-breakers | wc -w | tr -d ' ')|$([[ "$(jq -r .body <<<"$EREC")" == *'9.9.9'* ]] && echo yes || echo no)"
rm -f "$CBV/9.9.9"; drive run >/dev/null
chk "[14] ...that build removed: nothing open, heartbeat ok" "|ok" "$(open_of cc-circuit-breakers)|$(last_hb)"

# ── [15]-[21] local-backup / local-backup-weekly: the real checker on fixtures ──
lbstatus() { jq "$1" "$SAMPLE" > "$LBS/status-v1.json"; }   # <jq filter over the shared sample>
lbt() { printf '%s %s %s\n' "$2" "$3" "$4" > "$T/timer-$1"; }  # <unit> <load> <enabled> <active>
lbrec() { jq -c --arg p "posture:$1." 'select(.transition == "fired" and (.dedupe_key | startswith($p)))' "$F" | tail -n 1; }
mkdir -p "$PCFG" "$LBS" && printf '#!/bin/sh\n' > "$T/lb-program" && chmod +x "$T/lb-program" \
  && jq -n --arg p "$T/lb-program" --arg s "$LBS" '{version: 1, status: "active", program: $p, state_dir: $s,
       timer: "local-backup.timer", weekly_timer: "local-prune.timer", enrolled_at: "2026-11-29T00:30:00-06:00"}' \
     > "$PCFG/local-backup.json" && cp "$SAMPLE" "$LBS/status-v1.json" || { echo "FAIL fixture setup: local-backup enrollment"; exit 1; }
PNOW="2026-11-29T05:00:00-06:00"; drive run >/dev/null
chk "[15] enrolled, the shared sample status document, timers active: both checks healthy, nothing open, heartbeat ok" \
  "local-backup: ok (rc 0)|local-backup-weekly: ok (rc 0)||ok" \
  "$(drive check >/dev/null; grep '^local-backup' "$T/last.out" | tr '\n' '|')$(open_of local-backup)|$(last_hb)"
PNOW="2026-11-30T13:00:00-06:00"; rc=$(drive run); LREC=$(lbrec local-backup); LKEY=$(open_of 'local-backup\.')
chk "[16] 36 h without a success: one local-backup alert, normal / either, titled with the last success; weekly quiet" \
  "0|1|normal|either|yes|" \
  "$rc|$(wc -w <<<"$LKEY" | tr -d ' ')|$(jq -r .severity <<<"$LREC")|$(jq -r .actor <<<"$LREC")|$([[ "$(jq -r .title <<<"$LREC")" == *'local backup stale: no snapshot since 2026-11-29T00:44:12-06:00'* ]] && echo yes || echo no)|$(open_of 'local-backup-weekly\.')"
PNOW="2026-11-30T19:00:00-06:00"; N0=$(nrec '.kind == "alert"'); drive run >/dev/null
chk "[16] ...six hours later, still stale: the same key, nothing new fired (the text carries no running age)" \
  "$N0|$LKEY" "$(nrec '.kind == "alert"')|$(open_of 'local-backup\.')"
lbstatus '.weekly.last_attempt.rc = 1 | .weekly.last_check.rc = 1'; drive run >/dev/null; WKEY=$(open_of 'local-backup-weekly\.')
chk "[17] a failed data check while stale: its own weekly alert fires; the freshness alert stays open" \
  "1|$LKEY|yes" "$(wc -w <<<"$WKEY" | tr -d ' ')|$(open_of 'local-backup\.')|$([[ "$(jq -r .title <<<"$(lbrec local-backup-weekly)")" == *'data check failed at 2026-11-29T04:41:03-06:00'* ]] && echo yes || echo no)"
lbstatus '.weekly.last_attempt.rc = 1 | .weekly.last_check.rc = 1 | .last_success = "2026-11-30T18:30:00-06:00"'; drive run >/dev/null
chk "[17] ...a fresh snapshot: the freshness alert closes, the weekly alert stays open, heartbeat ok" \
  "|$WKEY|ok" "$(open_of 'local-backup\.')|$(open_of 'local-backup-weekly\.')|$(last_hb)"
lbstatus '.last_success = "2026-12-09T00:00:00-06:00"'; N0=$(nrec '.kind == "alert"'); drive run >/dev/null
chk "[18] a future success stamp: could not decide — nothing fired or closed, heartbeat degraded" \
  "$N0|$WKEY|degraded" "$(nrec '.kind == "alert"')|$(open_of local-backup)|$(last_hb)"
lbstatus '.last_success = ""'; drive check >/dev/null
chk "[18] ...an empty success stamp: could not decide (rc 3), never healthy" "local-backup: undecided (rc 3)" \
  "$(grep '^local-backup:' "$T/last.out")"
lbstatus '.last_success = "2026-11-30T18:30:00-06:00"'; drive run >/dev/null    # data check passes again below
lbt local-backup.timer loaded enabled inactive; rc=$(drive run)
chk "[19] the daily timer inactive: local-backup fires, naming it" "0|yes" \
  "$rc|$([[ "$(jq -r .title <<<"$(lbrec local-backup)")" == *'timer local-backup.timer is not running (load=loaded, enabled=enabled, active=inactive)'* ]] && echo yes || echo no)"
: > "$T/systemctl-fail"; N0=$(nrec '.kind == "alert"'); drive run >/dev/null
chk "[19] ...a failed systemctl query: could not decide — nothing fired or closed, heartbeat degraded" "$N0|degraded" \
  "$(nrec '.kind == "alert"')|$(last_hb)"
rm -f "$T/systemctl-fail" "$T/timer-local-backup.timer"
lbstatus '.last_success = "2026-11-30T18:30:00-06:00" | .weekly.last_attempt.ended = "2026-11-22T04:30:00-06:00" | .weekly.last_check.ended = "2026-11-22T04:30:00-06:00" | .installed_at = "2026-11-20T00:00:00-06:00"'
drive run >/dev/null
chk "[20] no weekly result for 8 days (data check passing): the failed-check alert closes and an overdue alert opens" "1|yes" \
  "$(open_of 'local-backup-weekly\.' | wc -w | tr -d ' ')|$([[ "$(jq -r .title <<<"$(lbrec local-backup-weekly)")" == *'weekly maintenance has not run since 2026-11-22T04:30:00-06:00'* ]] && echo yes || echo no)"
rm -f "$LBS/status-v1.json"; drive check >/dev/null
chk "[21] enrolled with no status file: local-backup says never succeeded; weekly leaves it to fresh" "yes|local-backup-weekly: ok (rc 0)" \
  "$(grep -q 'local backup has never succeeded: no status file' "$T/last.out" && echo yes || echo no)|$(grep '^local-backup-weekly:' "$T/last.out")"
drive run >/dev/null
jq '.status = "retired"' "$PCFG/local-backup.json" > "$T/enr.tmp" && mv "$T/enr.tmp" "$PCFG/local-backup.json"; drive run >/dev/null
chk "[21] ...enrollment retired: both checks silent, every local-backup alert closed, heartbeat ok" "|ok" \
  "$(open_of local-backup)|$(last_hb)"
PNOW=""

# ── [22] a failed fire never closes the alert it would replace ────────────────
echo 'console.log("fire-fail one");' > "$GUARD"; drive run >/dev/null
KA=$(open_of gsd-secret-guard)
echo 'console.log("fire-fail two");' > "$GUARD"; : > "$OB/fail-next-fire"
rc=$(drive run)
chk "[22] a different bad state whose fire fails: rc 0, the old alert stays open and unclosed, heartbeat degraded" \
  "0|yes|$KA|0|degraded" \
  "$rc|$([ -n "$KA" ] && echo yes || echo no)|$(open_of gsd-secret-guard)|$(nrec ".transition == \"closed\" and .dedupe_key == \"posture:$KA#1\"")|$(last_hb)"
rc=$(drive run)
KB=$(open_of gsd-secret-guard)
chk "[22] ...the next run fires the new alert and then closes the old one" "0|yes|1" \
  "$rc|$([[ -n "$KB" && "$KB" != "$KA" && "$KB" != *' '* ]] && echo yes || echo no)|$(nrec ".transition == \"closed\" and .dedupe_key == \"posture:$KA#1\"")"
echo 'console.log("fixture guard");' > "$GUARD"; drive run >/dev/null

# ── [23]-[26] extra backup enrollments (2026-12-07): one backup-<name> pair per enrollment file ──
# local-backup.json stays retired from [21]; two more files join it in the same config dir.
enroll_x() {  # <name> <state dir> [weekly program]
  mkdir -p "$2" && jq -n --arg p "$T/lb-program" --arg s "$2" --arg w "${3:-}" '{version: 1, status: "active",
    program: $p, state_dir: $s, timer: "personal-backup.timer", weekly_timer: "personal-prune.timer"}
    + (if $w != "" then {weekly_program: $w} else {} end)' > "$PCFG/$1.json"
}
xstatus() { jq "$2" "$SAMPLE" > "$1/status-v1.json"; }   # <state dir> <jq filter over the shared sample>
xlines() { drive check >/dev/null; grep '^backup-' "$T/last.out" | tr '\n' '|' | sed 's/|$//'; }
R2S="$T/st-r2"; MIS="$T/st-mirror"
enroll_x r2 "$R2S" "$T/lb-program" && xstatus "$R2S" . \
  && enroll_x r2-mirror "$MIS" && xstatus "$MIS" '.last_success = "2026-11-27T05:00:00-06:00"' \
  || { echo "FAIL fixture setup: extra enrollments"; exit 1; }
PNOW="2026-11-29T05:00:00-06:00"
chk "[23] check: a verdict line per extra enrollment's pair; the mirror, 48 h without a success, bad; R2 healthy" \
  "backup-r2: ok (rc 0)|backup-r2-weekly: ok (rc 0)|backup-r2-mirror: bad (rc 0)|backup-r2-mirror-weekly: ok (rc 0)" "$(xlines)"
N0=$(nrec '.kind == "alert" and .transition == "fired"')
rc=$(drive run); XREC=$(lbrec backup-r2-mirror)
chk "[23] run: exactly one new alert, keyed backup-r2-mirror, normal / either, its title naming the enrollment and its last success; nothing open for R2" \
  "0|$((N0 + 1))|normal|either|yes||ok" \
  "$rc|$(nrec '.kind == "alert" and .transition == "fired"')|$(jq -r .severity <<<"$XREC")|$(jq -r .actor <<<"$XREC")|$([[ "$(jq -r .title <<<"$XREC")" == 'backup r2-mirror stale: no success since 2026-11-27T05:00:00-06:00' ]] && echo yes || echo no)|$(open_of 'backup-r2\.')$(open_of 'backup-r2-weekly\.')|$(last_hb)"
xstatus "$R2S" '.weekly.last_attempt = {ended: "2026-11-29T04:50:00-06:00", step: "forget", rc: 11}'
rc=$(drive run); WKEY=$(open_of 'backup-r2-weekly\.')
chk "[24] a weekly.last_attempt with rc 11 (a held restic lock): the next pass fires backup-r2-weekly, titled with the step and the code" \
  "0|1|yes" \
  "$rc|$(wc -w <<<"$WKEY" | tr -d ' ')|$([[ "$(jq -r .title <<<"$(lbrec backup-r2-weekly)")" == 'backup r2 weekly maintenance failed at 2026-11-29T04:50:00-06:00: retention forget/prune failed before the data check (rc 11)' ]] && echo yes || echo no)"
xstatus "$R2S" '.weekly.last_check = {ended: "2026-11-29T04:41:03-06:00", rc: 1} | .weekly.last_attempt = {ended: "2026-11-29T04:41:03-06:00", step: "check", rc: 1}'
drive run >/dev/null; CKEY=$(open_of 'backup-r2-weekly\.')
xstatus "$R2S" '.weekly.last_check = {ended: "2026-11-29T04:41:03-06:00", rc: 1} | .weekly.last_attempt = {ended: "2026-11-29T04:55:00-06:00", step: "forget", rc: 11}'
N0=$(nrec '.kind == "alert" and .transition == "fired"'); drive run >/dev/null; WKEY=$(open_of 'backup-r2-weekly\.')
chk "[24] ...a failed data check already open, then a LATER rc 11 at forget: the next pass fires a new alert naming both, and closes the old one" \
  "$((N0 + 1))|yes|yes|1" \
  "$(nrec '.kind == "alert" and .transition == "fired"')|$([[ -n "$WKEY" && "$WKEY" != "$CKEY" && "$WKEY" != *' '* ]] && echo yes || echo no)|$([[ "$(jq -r .title <<<"$(lbrec backup-r2-weekly)")" == 'backup r2 data check failed at 2026-11-29T04:41:03-06:00 (rc 1); weekly maintenance failed again at 2026-11-29T04:55:00-06:00: retention forget/prune failed before the data check (rc 11)' ]] && echo yes || echo no)|$(nrec ".transition == \"closed\" and .dedupe_key == \"posture:$CKEY#1\"")"
jq '.status = "retired"' "$PCFG/r2-mirror.json" > "$T/enr.tmp" && mv "$T/enr.tmp" "$PCFG/r2-mirror.json"; drive run >/dev/null
chk "[25] r2-mirror retired: its alert closes on the next pass; the R2 weekly alert stays open" "|$WKEY" \
  "$(open_of 'backup-r2-mirror')|$(open_of 'backup-r2-weekly\.')"
mv "$PCFG/r2.json" "$T/r2.json.away"; N0=$(nrec '.kind == "alert"'); drive run >/dev/null
chk "[25] r2.json deleted outright: no backup-r2 check runs, and its open alert stays open (absence never reads as recovery); heartbeat ok" \
  "$N0|$WKEY|ok|0" "$(nrec '.kind == "alert"')|$(open_of 'backup-r2-weekly\.')|$(last_hb)|$(drive check >/dev/null; grep -c '^backup-r2:' "$T/last.out")"
enroll_x r2 "$R2S" "$T/no-such-prune.sh"; xstatus "$R2S" .
printf '{}\n' > "$PCFG/Bad_Name.json"; printf '{}\n' > "$PCFG/r2-weekly.json"
chk "[26] a badly named file and a -weekly name: the listing reads undecided while the valid enrollments are still judged (R2's missing weekly program fires)" \
  "backup-r2: ok (rc 0)|backup-r2-weekly: bad (rc 0)|backup-r2-mirror: ok (rc 0)|backup-r2-mirror-weekly: ok (rc 0)|backup-enrollments: undecided (rc 3)" "$(xlines)"
rc=$(drive run)
chk "[26] run: heartbeat degraded for the listing; the weekly alert moves to the missing-program text (old key closed)" \
  "0|degraded|yes|1" \
  "$rc|$(last_hb)|$([[ "$(jq -r .title <<<"$(lbrec backup-r2-weekly)")" == "backup r2 is enrolled but its weekly program is missing: $T/no-such-prune.sh" ]] && echo yes || echo no)|$(nrec ".transition == \"closed\" and .dedupe_key == \"posture:$WKEY#1\"")"
rm -f "$PCFG/Bad_Name.json" "$PCFG/r2-weekly.json" "$PCFG/r2.json" "$PCFG/r2-mirror.json" "$T/r2.json.away"
PNOW=""

# ── [27] a compiled build: unmeasured, the open alert kept, the heartbeat not degraded ──
# 9.0.2 wraps the clean synthetic 9.0.0 in a module table whose one JavaScript module is empty (the
# wiring probe's section F fixture), so the real monitor exits 4 and only the build kind stops it.
cp "$T/cb-base.keep" "$CBB"; CB_DIR=$CBV; drive run >/dev/null
sed '0,/^registry /{/^registry /d}' "$T/cb-base.keep" > "$CBB"; drive run >/dev/null
UKEY=$(open_of cc-circuit-breakers)
cp "$T/cb-base.keep" "$CBB"
if node "$REPO/tests/probes/lib/synth-cc-exe.js" "$CBV/9.0.2" aot --prefix "$CBV/9.0.0" 2>"$T/syn.err"; then
  N0=$(nrec '.kind == "alert"')
  chk "[27] check: a compiled build beside a clean one reads unmeasured (rc 4)" "cc-circuit-breakers: unmeasured (rc 4)" \
    "$(drive check >/dev/null; grep '^cc-circuit-breakers:' "$T/last.out")"
  rc=$(drive run)
  chk "[27] run: the open drift alert stays open, nothing fired or closed, heartbeat ok with unmeasured 1 and undecided 0" \
    "0|1|$N0|$UKEY|ok|1|0" \
    "$rc|$(wc -w <<<"$UKEY" | tr -d ' ')|$(nrec '.kind == "alert"')|$(open_of cc-circuit-breakers)|$(last_hb)|$(jq -r 'select(.kind == "heartbeat") | .counts.unmeasured' "$F" | tail -n 1)|$(jq -r 'select(.kind == "heartbeat") | .counts.undecided' "$F" | tail -n 1)"
  rm -f "$CBV/9.0.2"; drive run >/dev/null
  chk "[27] ...the compiled build removed: the alert closes, heartbeat ok" "|ok" "$(open_of cc-circuit-breakers)|$(last_hb)"
else
  fail "[27] fixture: synth-cc-exe.js could not build the compiled fixture" "$(head -c 300 "$T/syn.err")"
fi

# ── [28] cc-bash-ask-volume: threshold, one stable alert, lost rows hold it open, recovery closes ──
askrow() { printf '{"v":1,"ts":%s,"ver":"9.0.0","agent_id":null,"sugg":0,"card":"none","feats":[],"id":"r%s","sha256":null}\n' "$(( $(date +%s) * 1000 ))" "$1" >> "$ASKLOG"; }
hbc() { jq -r "select(.kind == \"heartbeat\") | .counts.$1" "$F" | tail -n 1; }
printf '{"window_hours":48,"threshold":null}\n' > "$ASKCFG"
N0=$(nrec '.kind == "alert"')
chk "[28] no threshold set: check unmeasured (rc 4)" "cc-bash-ask-volume: unmeasured (rc 4)" \
  "$(drive check >/dev/null; grep -E '^cc-bash-ask-volume: [a-z]+ \(rc' "$T/last.out")"
rc=$(drive run)
chk "[28] ...run: nothing fired, heartbeat ok, unmeasured 1" "0|$N0|ok|1" "$rc|$(nrec '.kind == "alert"')|$(last_hb)|$(hbc unmeasured)"
printf '{"window_hours":48,"threshold":3}\n' > "$ASKCFG"; askrow 1; askrow 2; askrow 3
rc=$(drive run)
AREC=$(jq -c 'select(.transition == "fired" and (.dedupe_key | startswith("posture:cc-bash-ask-volume.")))' "$F" | tail -n 1)
AKEY=$(open_of cc-bash-ask-volume)
chk "[28] three asks at threshold 3: one alert, normal / human, its text without the count" "0|1|normal|human|yes|no" \
  "$rc|$(wc -w <<<"$AKEY" | tr -d ' ')|$(jq -r .severity <<<"$AREC")|$(jq -r .actor <<<"$AREC")|$([[ "$(jq -r .title <<<"$AREC")" == *'at least 3 Bash commands'* ]] && echo yes || echo no)|$([[ "$(jq -r '.title + .body' <<<"$AREC")" == *' 3 ask'* ]] && echo yes || echo no)"
askrow 4; N1=$(nrec '.kind == "alert"'); drive run >/dev/null
chk "[28] a fourth ask: the same key, nothing new appended" "$AKEY|$N1" "$(open_of cc-bash-ask-volume)|$(nrec '.kind == "alert"')"
printf '{"v":1,"dropped":true,"ts":%s}\n' "$(( $(date +%s) * 1000 ))" > "$ASKLOG.drops"
rc=$(drive run)
chk "[28] a dropped row inside the window: undecided, the alert stays open, heartbeat degraded" "0|$AKEY|degraded" \
  "$rc|$(open_of cc-bash-ask-volume)|$(last_hb)"
rm -f "$ASKLOG.drops"; : > "$ASKLOG"; drive run >/dev/null
chk "[28] ...coverage back and under the threshold: the alert closes, heartbeat ok" "|ok" "$(open_of cc-bash-ask-volume)|$(last_hb)"

# ── [29] cc-prompt-replay: drift fires once, an unreplayed build holds it open, clean closes ──
rpl_obs ask; rc=$(drive run)
RREC=$(jq -c 'select(.transition == "fired" and (.dedupe_key | startswith("posture:cc-prompt-replay.")))' "$F" | tail -n 1)
RKEY=$(open_of cc-prompt-replay)
chk "[29] a cell drifted (ran → ask): one alert, normal / human, naming the build and the cell" "0|1|normal|human|yes" \
  "$rc|$(wc -w <<<"$RKEY" | tr -d ' ')|$(jq -r .severity <<<"$RREC")|$(jq -r .actor <<<"$RREC")|$([[ "$(jq -r .title <<<"$RREC")" == *'9.0.0 changed how it confirms Bash commands'* && "$(jq -r .body <<<"$RREC")" == *'9.0.0 shape: ran → ask'* ]] && echo yes || echo no)"
rm -f "$RPOBS"; N2=$(nrec '.kind == "alert"'); rc=$(drive run)
chk "[29] the observation gone (not yet replayed): unmeasured, alert stays open, nothing new, heartbeat ok" "0|$RKEY|$N2|ok" \
  "$rc|$(open_of cc-prompt-replay)|$(nrec '.kind == "alert"')|$(last_hb)"
rpl_obs ran; drive run >/dev/null
chk "[29] ...the clean observation back: the alert closes, heartbeat ok" "|ok" "$(open_of cc-prompt-replay)|$(last_hb)"

# ── [30]-[34] (2026-12-15) a snapshots-dir enrollment: judged on the RECEIVING side from <repo>/snapshots ──
# A host with no hub of its own (X870E) backs up into an append-only repository here; this host alarms
# when that repository gets no new snapshot for 36 h, never included. Fresh-only: no weekly pair.
XR="$T/rest/x870e"; XS="$XR/snapshots"; mkdir -p "$XS" || { echo "FAIL fixture setup: snapshots dir"; exit 1; }
jq -n --arg r "$XR" '{version: 1, status: "active", kind: "snapshots-dir", repo: $r, severity: "high",
  hint: "Check the sending host"}' > "$PCFG/x870e-repo.json" || { echo "FAIL fixture setup: snapshots-dir enrollment"; exit 1; }
PNOW="2026-12-15T12:00:00-06:00"; PE=$(date -d "$PNOW" +%s)
snap() { touch -d "@$(( PE - $2 * 3600 ))" "$XS/$1"; }   # <file> <hours before PNOW>
snap aaaa 50; snap bbbb 2
chk "[30] a snapshot 2 h old (an older one beside it): backup-x870e-repo healthy, and it is the ONLY backup- line (no weekly pair)" \
  "backup-x870e-repo: ok (rc 0)" "$(xlines)"
rm -f "$XS/bbbb"; snap cccc 37; mkdir -p "$XS/newer-dir"
N0=$(nrec '.kind == "alert" and .transition == "fired"'); rc=$(drive run); SREC=$(lbrec backup-x870e-repo); SKEY=$(open_of 'backup-x870e-repo\.')
chk "[31] newest snapshot 37 h old (a newer DIRECTORY ignored): one alert, high / either, titled with the repo, the 36 h bound and the newest instant" \
  "0|$((N0 + 1))|1|high|either|backup x870e-repo: no new snapshot for over 36 h in $XR (newest $(date -d "@$(( PE - 37 * 3600 ))" -Iseconds))" \
  "$rc|$(nrec '.kind == "alert" and .transition == "fired"')|$(wc -w <<<"$SKEY" | tr -d ' ')|$(jq -r .severity <<<"$SREC")|$(jq -r .actor <<<"$SREC")|$(jq -r .title <<<"$SREC")"
PNOW="2026-12-15T18:00:00-06:00"; N0=$(nrec '.kind == "alert"'); drive run >/dev/null
chk "[31] ...six hours later, still stale: the same (non-empty) key, nothing new appended (no running age in the text)" \
  "yes|$N0|$SKEY" "$([ -n "$SKEY" ] && echo yes || echo no)|$(nrec '.kind == "alert"')|$(open_of 'backup-x870e-repo\.')"
PNOW="2026-12-15T12:00:00-06:00"
rm -f "$XS"/????; rc=$(drive run); SREC=$(lbrec backup-x870e-repo); EKEY=$(open_of 'backup-x870e-repo\.')
chk "[32] an empty snapshots dir: the stale alert closes and a never-received alert fires, high" \
  "0|yes|1|high|backup x870e-repo: $XR has never received a snapshot" \
  "$rc|$([[ -n "$EKEY" && "$EKEY" != "$SKEY" ]] && echo yes || echo no)|$(nrec ".transition == \"closed\" and .dedupe_key == \"posture:$SKEY#1\"")|$(jq -r .severity <<<"$SREC")|$(jq -r .title <<<"$SREC")"
rmdir "$XS/newer-dir"; rmdir "$XS"; N0=$(nrec '.kind == "alert"')
chk "[33] the snapshots dir missing: could not decide (rc 3), never healthy" "backup-x870e-repo: undecided (rc 3)" "$(xlines)"
rc=$(drive run)
chk "[33] ...run: the open (non-empty) alert stays, nothing fired or closed, heartbeat degraded" "0|yes|$N0|$EKEY|degraded" \
  "$rc|$([ -n "$EKEY" ] && echo yes || echo no)|$(nrec '.kind == "alert"')|$(open_of 'backup-x870e-repo\.')|$(last_hb)"
mv "$XR" "$XR.away"
chk "[33] ...the repository dir itself missing (the drive detached): could not decide (rc 3)" "backup-x870e-repo: undecided (rc 3)" "$(xlines)"
mv "$XR.away" "$XR"; mkdir -p "$XS"; touch -d "@$(( PE + 3600 ))" "$XS/ffff"
chk "[33] ...a snapshot stamped an hour in the future: could not decide (rc 3)" "backup-x870e-repo: undecided (rc 3)" "$(xlines)"
rm -f "$XS/ffff"; snap dddd 1; drive run >/dev/null
chk "[34] a fresh snapshot arrives: the never-received alert closes, heartbeat ok" "|ok" "$(open_of 'backup-x870e-repo\.')|$(last_hb)"
rm -f "$XS/dddd"; drive run >/dev/null; EKEY=$(open_of 'backup-x870e-repo\.')
jq '.status = "retired"' "$PCFG/x870e-repo.json" > "$T/enr.tmp" && mv "$T/enr.tmp" "$PCFG/x870e-repo.json"; drive run >/dev/null
chk "[34] retired while empty and alerting: the check reads silent, the alert closes, still no weekly line" \
  "yes||ok|backup-x870e-repo: ok (rc 0)" \
  "$([ -n "$EKEY" ] && echo yes || echo no)|$(open_of 'backup-x870e-repo')|$(last_hb)|$(xlines)"
rm -f "$PCFG/x870e-repo.json"; PNOW=""

echo "---"
echo "$PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
