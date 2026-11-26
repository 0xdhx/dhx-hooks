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
#                       committed routes file only. No live hub, no network, no writes outside $T.)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (about 20 driver runs, each five checks on tiny fixtures; the circuit-breaker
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
file="$D/$producer.jsonl"; touch "$file"
# open? → the highest #n for the key, open when its last transition is fired (the CLI's scanFile rule)
state=$(jq -Rr --arg p "$producer:$key#" 'fromjson? | select(.kind == "alert" and (.dedupe_key | startswith($p)))
          | "\(.dedupe_key | ltrimstr($p)) \(.transition)"' "$file" | sort -n | tail -n 1)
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

# drive <verb> → the driver's rc; stdout+stderr in $T/last.out. cwd is a scratch dir; CLAUDE_CONFIG_DIR
# and DHX_WATCH_DIR are dropped so nothing resolves to a live path.
drive() {
  (cd "$WORK" && env -u CLAUDE_CONFIG_DIR -u DHX_WATCH_DIR PATH="$T/bin:$PATH" HOME="$H" \
     DHX_POSTURE_OUTBOX_DIR="$OB" DHX_GSD_GUARD_PATH="$GUARD" DHX_GSD_GUARD_BASELINE="$BASE" \
     DHX_KEY_GUARD_CONFIG="$T/keyguard.json" DHX_SECRET_AUDIT_ROOT="$NOREPOS" \
     CC_VERSIONS_DIR="$CB_DIR" CC_CB_BASELINE="$CBB" CC_CB_CACHE_DIR="$CBC" \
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
chk "[1] check: all five fixture checks decide healthy (the baseline the arms move from; the census
#     sees no cache under the fixture HOME, healthy at zero)" \
  "gsd-secret-guard: ok (rc 0)|key-coverage: ok (rc 0)|global-canon-coverage: ok (rc 0)|cache-census: ok (rc 0)|cc-circuit-breakers: ok (rc 0)" \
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

echo "---"
echo "$PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
