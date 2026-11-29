#!/usr/bin/env bash
# probe-gh-issue-write.sh
# SUITE_TIMEOUT: 90  (273 cells, 2026-11-29: 61.6 s at 273 under load ~2; 57 s at 231 and 91 s at 250 under load 45-50 on 32 cores, inside the runner's load extension; the deadline cells wait out a cut or a stalled read on purpose — D1–D3 a 2.0 s seam cut, O1/O2 and B1 a 4.2 s timed read, B2/B4 the 4.6 s backstop, B6 the 4.7 s read deadline: 33.9 s standalone at 171 cells, load ~19, 2026-10-16, past the 30 s default — the hermetic tier killed it there; B3–B6 add ~10 s)
#
# Regression probe for dhx-plugin/plugins/dhx/hooks/pre-tool-use-gh-issue-write.sh
# (PreToolUse:Bash HARD DENY for foreign-repo upstream writes — D-12, 2026-07-21).
#
# Invariant (post-D-12, verb set widened 2026-08-02 and again 2026-08-03): the hook DENIES —
# blocking — a foreign-repo MUTATION of an issue or PR thread (create / comment / edit / close /
# reopen / review / merge / ready, a `gh api` POST|PATCH|PUT|DELETE on an issue or PR path, or a
# `gh api graphql` carrying a mutation) when ALL of:
#   (a) the target owner is NOT in the hook's OWN_OWNERS list (or does not resolve), and
#   (b) no fresh /dhx:upstream marker exists for the session, and
#   (c) no UNSPENT deliberate-bypass window is open for the session -- which since
#       2026-09-20 means a marker AND a `session=<id>` line in upstream-bypass.log inside
#       the 60s TTL that has not already been consumed by a previous write.
# The deny is structured JSON on **exit 0** (`permissionDecision:"deny"` +
# `permissionDecisionReason` carrying the routing, plus `systemMessage` for the user).
# exit 0 is load-bearing: CC reads stdout JSON only on exit 0 — an exit-2 deny still
# blocks but discards the structured reason (cf. `updatedInput` "Ignored on exit 2",
# docs/hook-dev-guide.md L160), and the routing IS the point. exit 2 survives only as the
# emit-failure fallback (not reachable in-probe without breaking jq).
#
# It stays SILENT (no output, exit 0) when: the owner is own (`--repo 0xdhx/…`, a
# `repos/0xdhx/…` api path, or a cwd whose origin is 0xdhx), the skill marker is fresh
# (<5m), an unspent bypass window is open (<60s, marker + matching audit line, no consume
# recorded since), the subcommand is different (`gh issue list`),
# token-anchoring rejects it (`create-something-else`, `mygh issue comment`, `edit-something-else`,
# `issue closed`), the call is a READ (`gh api` GET, or a graphql QUERY carrying no mutation
# token), or the shape is a documented NON-GOAL (`gh pr create`, raw `curl`).
#
# The api arm's path set is issues | pulls | security-advisories (the last since 2026-11-23, rows
# [AD1]-[AD13]: a private advisory report, comment, comment edit and advisory edit).
#
# ORDER OF EVIDENCE — three classes below look alike and are not:
#   [50]-[63] BITE-TESTED arms. Each was measured SILENT against the pre-2026-08-03 hook, so each
#     is a real tooth. [53] and [59] are the two live incidents from the source report.
#   [65]-[68] PERMANENT TEETH, green before AND after. Live gsd-core consumers (`/gsd-inbox`,
#     `/gsd-ship`) passing a BARE NUMBER and surviving on ownership scoping — their staying green
#     is what proves the widening did not break them. Same role [44] plays for /dhx:review.
#   [72]-[73] CHARACTERIZATION only. `--edit-last` was ALREADY covered by the `issue comment` /
#     `pr comment` tokens and denied before this change; labelled so no reader mistakes them for
#     evidence of the widening (the source report called out this exact miswriting risk).
#
# INVARIANT (cross-file contract): the -write name must match hooks.json registration.
# INVARIANT (cross-file contract): the deny message names the bypass script, and that
# script must exist in this repo — a deny that routes to a missing script is a dead end.
#
# NOTE — matcher hazard: this probe's fixtures contain the literal `gh issue create`
# token, so they are built via jq from variables and kept OUT of any Bash tool command
# line. A test payload pasted into a command string trips the live hook (observed
# 2026-07-21 while smoke-testing this very change).
#
# Backs: docs/decisions.md 2026-07-21 D-12 hard-deny row (supersedes the 2026-07-10
# soft-warn row, whose 18 assertions this file replaces). [111]-[125] back the 2026-10-09 row
# "gh-write api arm judged per invocation".
#
# Run: bash tests/probes/probe-gh-issue-write.sh
#
# SAFE_FOR_LIVE: yes   (hook subshell with synthetic stdin; CLAUDE_CONFIG_DIR is
#                       redirected to a mktemp dir so marker reads/writes hit a fixture,
#                       never live ~/.claude/dhx-tools; own-owner cwd cases use mktemp
#                       git repos with fake remotes; [123]/[124] copy the hook into mktemp
#                       scratch trees; no repo/config/network writes. The
#                       hooks.json + bypass-script checks are read-only.)

set -uo pipefail
# guard_deadline.py logs every cut under ${XDG_STATE_HOME:-$HOME/.local/state}/dhx and refuses a path outside
# $HOME: this probe's cuts stay out of the operator's log (probe-guard-deadline.sh L cells own the log).
export XDG_STATE_HOME=/nonexistent/probe-gh-issue-write

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="${DHX_PROBE_HOOK:-$REPO/dhx-plugin/plugins/dhx/hooks/pre-tool-use-gh-issue-write.sh}"
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
# The deadline cells' own bounds, scaled by the runner's load reading (AC-2; 1 by hand): the elapsed
# bound (4.8 s, inside CC's 5 s hook timeout) and the outer backstops whose expiry (rc 124) fails a cell.
# The hook's own deadlines (DHX_GUARD_DEADLINE_S, its 4.2 s read, its 4.6 s backstop) are not scaled.
_B48=$(probe_scaled_dec 4.8); _T6=$(probe_scaled 6); _T4=$(probe_scaled 4); _T24=$(probe_scaled 24)
MANIFEST="$REPO/dhx-plugin/plugins/dhx/hooks/hooks.json"
BYPASS="$REPO/scripts/dhx-upstream-bypass.sh"

if [[ ! -f "$HOOK" ]]; then
  echo "FAIL hook not found: $HOOK"
  exit 1
fi

TMP="$(mktemp -d)"
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
export CLAUDE_CONFIG_DIR="$TMP"
MARKERDIR="$TMP/dhx-tools"
mkdir -p "$MARKERDIR"
# The B-cells' stall shims (`exec sleep 30`) record their pid in $TMP/stall.pids: a hook that keeps its
# deadline abandons the stalled child by design, so the probe reaps what it planted (comm-checked)
# instead of leaving it to outlive the run.
_reap_stalls() {
  local pid
  [[ -f $TMP/stall.pids ]] || return 0
  while read -r pid; do
    [[ $(cat "/proc/$pid/comm" 2>/dev/null) == sleep ]] && kill "$pid" 2>/dev/null
  done < "$TMP/stall.pids"
  return 0
}
trap '_reap_stalls; rm -rf "$TMP"' EXIT

# Fixture git repos for the cwd-origin owner-resolution path.
OWN_REPO="$TMP/own-repo"; FOREIGN_REPO="$TMP/foreign-repo"; BARE_DIR="$TMP/no-git"
mkdir -p "$OWN_REPO" "$FOREIGN_REPO" "$BARE_DIR"
git -C "$OWN_REPO" init -q 2>/dev/null
git -C "$OWN_REPO" remote add origin git@github.com:0xdhx/hooks.git 2>/dev/null
git -C "$FOREIGN_REPO" init -q 2>/dev/null
git -C "$FOREIGN_REPO" remote add origin https://github.com/open-gsd/gsd-core.git 2>/dev/null

PASSED=0
FAILED=0

_assert() { # $1 label, $2 expected, $3 actual
  if [[ "$2" == "$3" ]]; then
    echo "OK   $1"
    PASSED=$((PASSED + 1))
  else
    echo "FAIL $1 (expected [$2], got [$3])"
    FAILED=$((FAILED + 1))
  fi
}

# Command fragments assembled from variables — keeps the matcher tokens off any
# command line this probe itself might be pasted into.
GH="gh"; ISSUE="issue"; CREATE="create"; COMMENT="comment"; API="api"; PR="pr"

_json() { # $1 session_id, $2 command, $3 cwd (optional)
  jq -n --arg s "$1" --arg c "$2" --arg d "${3:-/tmp/x}" \
    '{session_id:$s, cwd:$d, tool_input:{command:$c}}'
}

# _verdict <json> -> "deny" | "silent" | "malformed"
# deny := stdout parses as JSON with permissionDecision=="deny", a non-empty
# permissionDecisionReason (the routing), and a non-empty systemMessage (user channel).
_verdict() {
  local out
  out=$(printf '%s' "$1" | bash "$HOOK" 2>/dev/null)
  if [[ -z "$out" ]]; then echo "silent"; return; fi
  if printf '%s' "$out" | jq -e \
      '(.hookSpecificOutput.permissionDecision == "deny")
       and ((.hookSpecificOutput.permissionDecisionReason // "") != "")
       and ((.systemMessage // "") != "")' >/dev/null 2>&1; then
    echo "deny"; return
  fi
  echo "malformed"
}

_rc() { printf '%s' "$1" | bash "$HOOK" >/dev/null 2>&1; echo "$?"; }

rm -f "$MARKERDIR"/.upstream-*

# --- Hard deny: foreign owner, no marker (the D-12 flip) ---
_assert "[1] foreign create, no marker -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x --body y")")"
_assert "[2] foreign comment, no marker -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 2507 --repo open-gsd/gsd-core --body y")")"
_assert "[3] foreign owner via cwd origin -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 42 --body y" "$FOREIGN_REPO")")"

# --- Deny exits 0 (structured), NOT 2 — stdout JSON is discarded on exit 2 ---
_assert "[4] deny path exits 0 (structured, not exit 2)" "0" \
  "$(_rc "$(_json s1 "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x")")"
_assert "[5] no stderr noise on deny path" "" \
  "$(printf '%s' "$(_json s1 "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x")" | bash "$HOOK" 2>&1 >/dev/null)"

# --- Deny reason routes: names both skill paths AND the bypass script ---
DENY_REASON=$(printf '%s' "$(_json s1 "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x")" \
  | bash "$HOOK" 2>/dev/null | jq -r '.hookSpecificOutput.permissionDecisionReason // ""')
_assert "[6] deny reason names /dhx:upstream reply" "yes" \
  "$(grep -q '/dhx:upstream reply' <<< "$DENY_REASON" && echo yes || echo no)"
_assert "[7] deny reason names the bypass script" "yes" \
  "$(grep -q 'dhx-upstream-bypass.sh' <<< "$DENY_REASON" && echo yes || echo no)"

# --- Ownership scoping: own-owner writes are never gated (no friction on own repos) ---
_assert "[8] own owner via --repo -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $CREATE --repo 0xdhx/hooks --title x")")"
_assert "[9] own owner via -R -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 5 -R 0xdhx/dhx-skills --body y")")"
_assert "[10] own owner via cwd origin -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 5 --body y" "$OWN_REPO")")"
_assert "[11] own owner via gh api path -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $API repos/0xdhx/hooks/issues/1/comments -X POST -f body=hi")")"

# --- Fail-closed: owner unresolvable (no --repo, cwd not a git repo) -> deny ---
_assert "[12] unresolvable owner -> deny (fail-closed)" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $CREATE --title x --body y" "$BARE_DIR")")"

# --- Fresh /dhx:upstream marker silences the gate (both verbs) ---
touch "$MARKERDIR/.upstream-marker-s2"
_assert "[13] foreign create, fresh skill marker -> silent" "silent" \
  "$(_verdict "$(_json s2 "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x")")"
_assert "[14] foreign comment, fresh skill marker -> silent" "silent" \
  "$(_verdict "$(_json s2 "$GH $ISSUE $COMMENT 42 --repo open-gsd/gsd-core --body z")")"

# --- Stale skill marker (>5m) -> deny again (TTL not extended) ---
touch -d '10 minutes ago' "$MARKERDIR/.upstream-marker-s3"
_assert "[15] foreign create, stale (>5m) skill marker -> deny" "deny" \
  "$(_verdict "$(_json s3 "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x")")"

# --- Bypass window: the MARKER ALONE does not open it (rewritten 2026-09-20) ---
# [16] asserted the OPPOSITE until 2026-09-20 -- "fresh bypass marker -> silent" -- and that
# assertion was pinning the defect as if it were the contract. The gate keyed on the marker's
# MTIME alone, while `touch` is in the settings allow list, $CLAUDE_CODE_SESSION_ID is exported
# into every tool subprocess (HP-043), and the marker directory path is printed verbatim in the
# gate's own deny message. Of the three properties scripts/dhx-upstream-bypass.sh claims for the
# hatch -- LOUD, LOGGED, SHORT -- only SHORT was actually enforced. The gate now additionally
# requires a line in upstream-bypass.log naming THIS session with a timestamp inside the TTL.
# The paired POSITIVE direction is [32]-[35]: the real script writes marker AND log line, and
# the gate opens. Both directions are required -- an arm that only proves the deny would pass
# just as well against a gate that had stopped honouring the hatch at all.
_BPLOG="$MARKERDIR/upstream-bypass.log"
_logline() { # $1 session, $2 date-spec for `date -Is -d`, $3 reason
  printf '%s\tsession=%s\tcwd=%s\treason=%s\n' \
    "$(date -Is -d "$2")" "$1" "/tmp/probe" "$3" >> "$_BPLOG"
}
touch "$MARKERDIR/.upstream-bypass-s4"
_assert "[16] touched bypass marker, NO audit line -> deny (unaudited window stays shut)" "deny" \
  "$(_verdict "$(_json s4 "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x")")"
touch -d '5 minutes ago' "$MARKERDIR/.upstream-bypass-s5"
_assert "[17] stale (>60s) bypass marker -> deny (window closed)" "deny" \
  "$(_verdict "$(_json s5 "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x")")"
# A fresh marker whose audit line is OUTSIDE the TTL is shut too. The gate reads the LINE's own
# `date -Is` field, never the log file's mtime -- mtime is a property of the last write by ANY
# session, so a peer opening its own window would otherwise refresh the clock for everyone.
touch "$MARKERDIR/.upstream-bypass-s4b"
_logline s4b '10 minutes ago' "probe: audit line outside the TTL"
_assert "[16b] fresh marker + EXPIRED audit line -> deny (line timestamp, not file mtime)" "deny" \
  "$(_verdict "$(_json s4b "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x")")"
# A fresh line belonging to a DIFFERENT session does not open this session's window.
touch "$MARKERDIR/.upstream-bypass-s4c"
_logline other-session now "probe: another session's window"
_assert "[16c] fresh marker + fresh audit line for ANOTHER session -> deny" "deny" \
  "$(_verdict "$(_json s4c "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x")")"
# Session-field match is TAB-BOUNDED, so a session id that is a strict PREFIX of one with a
# live window does not inherit it. s4b and s4c now both hold `session=s4...` lines; re-running
# s4 here (its own marker still fresh from [16]) proves `session=s4` does not match them.
_logline s4bb now "probe: prefix-collision bait, fresh and irrelevant"
_assert "[16d] prefix-collision: fresh lines for s4b/s4bb do not open s4's window" "deny" \
  "$(_verdict "$(_json s4 "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x")")"
# A FUTURE-dated line does not open a window either (guards a forged or clock-skewed stamp
# from buying an arbitrarily long one).
touch "$MARKERDIR/.upstream-bypass-s4e"
_logline s4e '1 hour' "probe: future-dated audit line"
_assert "[16e] fresh marker + FUTURE-dated audit line -> deny" "deny" \
  "$(_verdict "$(_json s4e "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x")")"

# --- Widened matcher: gh api POST on issue/PR threads (the raw-API detour) ---
_assert "[18] gh api POST issues comments -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API repos/open-gsd/gsd-core/issues/2507/comments -X POST -f body=hi")")"
_assert "[19] gh api --method POST pulls -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API --method POST repos/open-gsd/gsd-core/pulls/12/comments -f body=hi")")"
_assert "[20] gh api GET (read-only) -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $API repos/open-gsd/gsd-core/issues/2507")")"
_assert "[21] gh api POST to a non-issue path -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $API repos/open-gsd/gsd-core/git/refs -X POST -f ref=x")")"

# --- Documented NON-GOALS stay silent (live legitimate consumers — see hook header) ---
# [22] pinned `gh pr comment` as a non-goal until 2026-08-02, when it was widened in
# (see [43]-[46]). Repurposed rather than deleted: token-anchoring for the NEW verb
# was otherwise untested, and that is exactly the class the `create-else` / `mygh`
# guards exist for.
_assert "[22] gh pr comment-else -> silent (continuation guard, pr verb)" "silent" \
  "$(_verdict "$(_json s1 "$GH $PR $COMMENT-something-else --body y")")"
_assert "[22b] mygh pr comment -> silent (prefix guard, pr verb)" "silent" \
  "$(_verdict "$(_json s1 "my$GH $PR $COMMENT 1 --body y")")"
_assert "[23] gh pr create -> silent (non-goal: run-pr.sh + /gsd-ship)" "silent" \
  "$(_verdict "$(_json s1 "$GH $PR $CREATE --repo open-gsd/gsd-core --title x")")"

# --- Token-anchoring: non-matches stay silent ---
_assert "[24] gh issue list -> silent (different subcmd)" "silent" \
  "$(_verdict "$(_json s6 "$GH $ISSUE list")")"
_assert "[25] gh issue create-else -> silent (continuation guard)" "silent" \
  "$(_verdict "$(_json s6 "$GH $ISSUE $CREATE-something-else")")"
_assert "[26] mygh issue comment -> silent (prefix guard)" "silent" \
  "$(_verdict "$(_json s6 "my$GH $ISSUE $COMMENT 1 --body y")")"

# --- Defensive: missing session_id on a foreign target -> deny (fail-closed) ---
_assert "[27] no session_id, foreign target -> deny" "deny" \
  "$(_verdict "$(jq -n --arg c "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x" \
      '{cwd:"/tmp/x", tool_input:{command:$c}}')")"
_assert "[28] no session_id, own target -> silent (ownership wins)" "silent" \
  "$(_verdict "$(jq -n --arg c "$GH $ISSUE $CREATE --repo 0xdhx/hooks --title x" \
      '{cwd:"/tmp/x", tool_input:{command:$c}}')")"

# --- Bypass script contract: exists, executable, refuses without a real reason ---
_assert "[29] bypass script exists in-repo" "yes" \
  "$([[ -f "$BYPASS" ]] && echo yes || echo no)"
BP_NORSN=$(bash "$BYPASS" >/dev/null 2>&1; echo $?)
_assert "[30] bypass refuses with no --reason" "2" "$BP_NORSN"
BP_SHORT=$(bash "$BYPASS" --reason "meh" >/dev/null 2>&1; echo $?)
_assert "[31] bypass refuses a too-short --reason" "2" "$BP_SHORT"
BP_OK=$(CLAUDE_CODE_SESSION_ID=probe-sess bash "$BYPASS" --reason "probe: verifying the audited escape hatch" >/dev/null 2>&1; echo $?)
_assert "[32] bypass accepts a real reason" "0" "$BP_OK"
_assert "[33] bypass wrote its session marker" "yes" \
  "$([[ -f "$MARKERDIR/.upstream-bypass-probe-sess" ]] && echo yes || echo no)"
_assert "[34] bypass appended an audit line naming the reason" "yes" \
  "$(grep -q 'probe: verifying the audited escape hatch' "$MARKERDIR/upstream-bypass.log" 2>/dev/null && echo yes || echo no)"
# The marker AND audit line the bypass just wrote must together open the gate. This is the
# POSITIVE half of the pair whose negative half is [16]: script-written opens, `touch` does not.
_assert "[35] bypass marker + its audit line open the gate end-to-end" "silent" \
  "$(_verdict "$(_json probe-sess "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x")")"
# --- The window is SINGLE-USE: [35] CONSUMED it (2026-09-20) ---
# Until 2026-09-20 the gate only read the marker, so one opening bought every covered write
# that fit inside 60 seconds, while both the script and the hook header called it "one
# command's worth". [35a] pins the claim. ORDER IS LOAD-BEARING: [35a] must follow [35] and
# no arm between them may reuse probe-sess.
_assert "[35a] second write on the same opening -> deny (window consumed by [35])" "deny" \
  "$(_verdict "$(_json probe-sess "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x")")"
_assert "[35b] consume removed the marker file" "no" \
  "$([[ -f "$MARKERDIR/.upstream-bypass-probe-sess" ]] && echo yes || echo no)"
_assert "[35c] consume is recorded in the audit log" "yes" \
  "$(grep -q 'event=consume' "$MARKERDIR/upstream-bypass.log" 2>/dev/null && echo yes || echo no)"
# The consume line must NOT be readable as a fresh opening. It records the session in a
# `consumed_by=` field precisely so the gate's tab-bounded `session=<id>` match cannot see
# it; were it named `session=`, re-touching the marker after a consume would reopen the
# window on the gate's own bookkeeping. This arm is the tooth on that field name.
touch "$MARKERDIR/.upstream-bypass-probe-sess"
_assert "[35d] re-touch after consume -> deny (consume line is not an opening)" "deny" \
  "$(_verdict "$(_json probe-sess "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x")")"

# --- Positional target URL: the owner comes from the URL, not the cwd ---
# Gap found 2026-08-02: owner resolution had no branch for a positional
# https://github.com/<owner>/<repo>/... target, so it fell through to the cwd's
# origin. From a fork checkout (origin 0xdhx/...) a FOREIGN issue URL resolved to
# an OWN owner and was silently allowed — a live bypass of the D-12 hard deny.
_assert "[39] foreign issue URL from own-origin cwd -> deny (was: silent bypass)" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT https://github.com/open-gsd/gsd-core/issues/42 --body y" "$OWN_REPO")")"
# [40]/[41] FLIPPED 2026-09-25 (silent -> deny) by the union-of-every-source ownership rule
# (operator ruling F1, docs/decisions.md 2026-09-25 gh-write row). Precedence between rungs
# was the hole: an own-looking signal on a higher rung hid foreign evidence on a lower one.
# Every source now joins and ALL must be own. Priced before the flip, not after: of 27 gh
# mutations in the transcript corpus carrying an explicit own --repo/-R, 0 also carried a
# foreign github.com URL ([41]'s shape); and 2 of the ~/repos checkouts have a foreign
# origin ([40]'s shape). Remedy for a real own write from such a cwd: cd elsewhere.
# [39c]/[39d] (2026-11-23): the host is case-insensitive and gh accepts it in any case, so the same
# foreign URL spelled GitHub.com / GITHUB.COM must deny too (it read silent: a live bypass).
_assert "[39c] foreign issue URL, host spelled GitHub.com, own-origin cwd -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT https://GitHub.com/open-gsd/gsd-core/issues/42 --body y" "$OWN_REPO")")"
_assert "[39d] foreign issue URL, host spelled GITHUB.COM, own-origin cwd -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT https://GITHUB.COM/open-gsd/gsd-core/issues/42 --body y" "$OWN_REPO")")"
_assert "[39e] CTRL: own issue URL, host spelled GitHub.com, own-origin cwd -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT https://GitHub.com/0xdhx/hooks/issues/42 --body y" "$OWN_REPO")")"
_assert "[40] own issue URL from foreign-origin cwd -> deny (cwd origin always joins)" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT https://github.com/0xdhx/hooks/issues/42 --body y" "$FOREIGN_REPO")")"
_assert "[41] explicit own --repo + foreign URL elsewhere -> deny (every source joins)" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 5 --repo 0xdhx/hooks --body \"see https://github.com/open-gsd/gsd-core/issues/1\"" "$OWN_REPO")")"
# Deliberate over-match, documented: with no --repo, a foreign URL anywhere in the
# command resolves foreign and DENIES even if the real target was the cwd's repo.
# Fail-closed is the correct direction here — the operator passes --repo to disambiguate,
# which is exactly what the deny message already tells them to do.
_assert "[42] bare foreign URL in free text, no --repo -> deny (fail-closed over-match)" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 5 --body \"see https://github.com/open-gsd/gsd-core/issues/1\"" "$OWN_REPO")")"

# --- gh pr comment: widened 2026-08-02 (was a documented non-goal) ---
# RV9's publication moved into cross-repo scripts/upstream/post-pr-comment.sh, so the
# sanctioned revise post is now a child process this hook cannot see -- which is what
# made widening safe. [44] is the /dhx:review live check, kept as a permanent tooth:
# it posts own-repo review bodies with a BARE PR NUMBER, so owner resolution falls to
# the cwd origin and must stay silent. If that ever reds, /dhx:review is broken.
_assert "[43] foreign PR URL comment -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $PR $COMMENT https://github.com/open-gsd/gsd-core/pull/2595 --body-file b")")"
_assert "[44] /dhx:review shape (bare num, own-origin cwd) -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $PR $COMMENT 123 --body-file b" "$OWN_REPO")")"
_assert "[45] bare num from a foreign-origin cwd -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $PR $COMMENT 123 --body-file b" "$FOREIGN_REPO")")"
_assert "[46] foreign PR comment via --repo -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $PR $COMMENT 12 --repo open-gsd/gsd-core --body-file b")")"
_assert "[47] gh pr create still silent (still a non-goal)" "silent" \
  "$(_verdict "$(_json s1 "$GH $PR $CREATE --repo open-gsd/gsd-core --title x")")"

# --- NEGATIVE CONTROL: the skipped-confirm path, from the cwd revise actually uses ---
# This is the acceptance criterion of cross-repo brief
# 2026-07-26-upstream-revise-rv9-confirm-has-no-enforcement.md, and it is the exact
# 2026-07-26 #2595 shape: a model that skipped RV9's confirm improvises the post as a
# top-level call, targeting a FOREIGN PR URL, from inside the revise worktree -- which
# is a FORK CHECKOUT whose origin owner is OWN. Both halves of this arc are required
# for it to deny: the matcher widening alone leaves ownership resolving to the cwd
# origin (own -> silent allow), and the URL-resolution fix alone leaves the verb
# unmatched. Either half reverted, this goes silent.
_assert "[48] NEG CONTROL: foreign PR URL improvised from a fork checkout -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $PR $COMMENT https://github.com/open-gsd/gsd-core/pull/2595 --body-file b" "$OWN_REPO")")"
# The sanctioned path is a child process, so the hook never sees its gh call at all.
_assert "[49] sanctioned path (script invocation) -> silent" "silent" \
  "$(_verdict "$(_json s1 "bash ~/.claude/dhx-tools/dhx-upstream/post-pr-comment.sh --pr https://github.com/open-gsd/gsd-core/pull/2595 --body-file b" "$OWN_REPO")")"

# --- MUTATION VERBS: widened 2026-08-03 from creation-only (report
#     2026-08-03-gh-write-deny-covers-create-not-edit.md) ---
# Every [50]-[64] arm below was bite-tested against the PRE-widening hook and was SILENT there.
# [65]-[68] are the inverse: permanent teeth that were ALREADY silent pre-widening and must STAY
# silent, because they are live gsd-core consumers surviving on ownership scoping.
EDIT="edit"; CLOSE="close"; REOPEN="reopen"; REVIEW="review"; MERGE="merge"; READY="ready"
GRAPHQL="graphql"; MUT="mutation"

_assert "[50] foreign issue edit -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $EDIT 42 --repo open-gsd/gsd-core --body y")")"
_assert "[51] foreign issue close -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $CLOSE 42 --repo open-gsd/gsd-core")")"
_assert "[52] foreign issue reopen -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $REOPEN 42 --repo open-gsd/gsd-core")")"
# [53] is measured incident #1: the retitle of open-gsd/gsd-core#2493 that went out ungated.
_assert "[53] foreign pr edit --title (INCIDENT 1) -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $PR $EDIT https://github.com/open-gsd/gsd-core/pull/2493 --title t")")"
# `pr review` would let a session APPROVE or request-changes on a foreign PR. No live consumer.
_assert "[54] foreign pr review -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $PR $REVIEW 12 --repo open-gsd/gsd-core --approve")")"
_assert "[55] foreign pr close -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $PR $CLOSE 12 --repo open-gsd/gsd-core")")"
_assert "[56] foreign pr reopen -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $PR $REOPEN 12 --repo open-gsd/gsd-core")")"
_assert "[57] foreign pr merge -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $PR $MERGE 12 --repo open-gsd/gsd-core --squash")")"
_assert "[58] foreign pr ready -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $PR $READY 12 --repo open-gsd/gsd-core")")"

# --- api write methods: POST was covered, PATCH/PUT/DELETE were not ---
# [59] is measured incident #2: the PATCH that rewrote an already-published comment.
_assert "[59] foreign api PATCH on a comment (INCIDENT 2) -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API --method PATCH repos/open-gsd/gsd-core/issues/comments/5164385953 -F body=@b")")"
# [59b] is the PR-BODY REST endpoint. `gh pr edit --body-file` (arms [74]-[76], [79]) is one of the
# two canonical ways to rewrite a foreign PR body; a PATCH on `pulls/<N>` is the other, and until
# 2026-09-04 no arm exercised it — the only `pulls/` arm was [19], a POST to `pulls/<N>/comments`.
_assert "[59b] foreign api PATCH on a PR body (pulls/<N>) -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API --method PATCH repos/open-gsd/gsd-core/pulls/2290 -F body=@b")")"
_assert "[60] foreign api -X PUT on an issue path -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API -X PUT repos/open-gsd/gsd-core/issues/1/lock")")"
_assert "[61] foreign api --method DELETE on a comment -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API --method DELETE repos/open-gsd/gsd-core/issues/comments/99")")"
# Read methods stay silent — the widening is to WRITE methods, not to `gh api` wholesale.
_assert "[61b] foreign api GET still silent (read, not a mutation)" "silent" \
  "$(_verdict "$(_json s1 "$GH $API repos/open-gsd/gsd-core/issues/comments/99")")"

# --- graphql: no repos/ path to key owner on, so the detector keys on the mutation token ---
_assert "[62] graphql mutation from a foreign-origin cwd -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API $GRAPHQL -f query='$MUT { addComment(input:{}) }'" "$FOREIGN_REPO")")"
# Fail-closed: an opaque node-ID target resolves NO owner, and unresolvable has denied since D-12.
_assert "[63] graphql mutation, node-id only, unresolvable owner -> deny (fail-closed)" "deny" \
  "$(_verdict "$(_json s1 "$GH $API $GRAPHQL -f query='$MUT { addComment(input:{subjectId:\"MDU6SXNzdWUx\"}) }'" "$BARE_DIR")")"
# A graphql QUERY carries no mutation token and must not be caught — this is the arm that keeps
# cross-repo ci-verdict.sh's read (and every other graphql read) out of the matcher.
_assert "[64] graphql QUERY (no mutation token) -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $API $GRAPHQL -f query='query { repository { name } }'" "$FOREIGN_REPO")")"
# Ownership scoping still wins over the graphql detector — it is a matcher, not a bypass.
_assert "[64b] graphql mutation from an OWN-origin cwd -> silent (scoping wins)" "silent" \
  "$(_verdict "$(_json s1 "$GH $API $GRAPHQL -f query='$MUT { addComment(input:{}) }'" "$OWN_REPO")")"

# --- PERMANENT TEETH: live gsd-core consumers that survive on OWNERSHIP, not on the verb set ---
# Measured 2026-08-03 before widening: /gsd-inbox (gsd-core workflows/inbox.md) runs issue/pr
# edit+close, and /gsd-ship (workflows/ship.md) runs `pr edit --add-reviewer`. All pass a BARE
# NUMBER, so ownership resolves from the cwd origin. If any of these four ever RED, those two
# workflows are broken — identical role to [44] for /dhx:review. They were green before the
# widening too, and that is the point: they prove the widening did NOT touch them.
_assert "[65] gsd-inbox shape: issue edit, bare num, own cwd -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $EDIT 42 --add-label bug" "$OWN_REPO")")"
_assert "[66] gsd-inbox shape: issue close, bare num, own cwd -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $CLOSE 42 --comment x" "$OWN_REPO")")"
_assert "[67] gsd-ship shape: pr edit --add-reviewer, bare num, own cwd -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $PR $EDIT 12 --add-reviewer someone" "$OWN_REPO")")"
_assert "[68] gsd-inbox shape: pr close, bare num, own cwd -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $PR $CLOSE 12 --comment x" "$OWN_REPO")")"

# --- Token-anchoring holds for the NEW verbs too (the create-else / mygh guard class) ---
_assert "[69] gh pr edit-something-else -> silent (continuation guard)" "silent" \
  "$(_verdict "$(_json s1 "$GH $PR $EDIT-something-else --title t")")"
_assert "[70] gh issue closed (not close) -> silent (continuation guard)" "silent" \
  "$(_verdict "$(_json s1 "$GH $ISSUE ${CLOSE}d --repo open-gsd/gsd-core")")"
_assert "[71] mygh pr edit -> silent (prefix guard)" "silent" \
  "$(_verdict "$(_json s1 "my$GH $PR $EDIT 12 --repo open-gsd/gsd-core --title t")")"
# `gh pr merge` must not swallow `gh pr merge-queue`-style continuations either.
_assert "[71b] gh pr merge-else -> silent (continuation guard)" "silent" \
  "$(_verdict "$(_json s1 "$GH $PR $MERGE-else --repo open-gsd/gsd-core")")"

# --- CHARACTERIZATION, NOT a bite test: --edit-last was ALREADY covered pre-widening ---
# Both of these were deny BEFORE 2026-08-03 — they match on their `issue comment` / `pr comment`
# tokens, not on any verb added by this change. Labelled explicitly so nobody reads them as
# evidence for the widening; the report called this out precisely so no such arm got miswritten.
_assert "[72] CHAR (pre-existing): issue comment --edit-last, foreign -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT --edit-last --repo open-gsd/gsd-core --body y")")"
_assert "[73] CHAR (pre-existing): pr comment --edit-last, foreign -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $PR $COMMENT --edit-last --repo open-gsd/gsd-core --body y")")"

# --- Stdin-parse shape arms (2026-08-03). The verb set was complete and correct; the INPUT
# PATH was starving it. `@tsv` escaped a real newline/tab into `\`+`n` / `\`+`t`, so the char
# preceding a line-start verb was the ALNUM letter `n`/`t` and the `(^|[^[:alnum:]_])` anchor
# could never fire. These arms assert the SHAPE, not the verb — one verb across the four input
# shapes, deliberately NOT one multi-line arm per covered verb. A per-verb sweep would be 13x
# the maintenance for the same signal AND would still have missed [75] (nobody predicted the
# tab), which is exactly why the shape is the tooth.
# BITE-TESTED: [74]-[78] were each measured SILENT against the pre-fix @tsv parse. Revert the
# two `jq -r` reads in the hook to the old one-line `@tsv` + `read` form and all five go SILENT.
#
# PAYLOAD NOTE — the leading fixture line is `export D=/tmp`, NOT the errexit-DISABLE directive
# the live incident actually opened with. verify-hook-patterns.sh's probe set-flag discipline lint
# greps ADDED LINES for that directive and cannot distinguish a shell directive from a quoted
# fixture payload (it would even flag this comment for naming it, which is why the token is
# described here rather than written). Its only exemption is a line-anchored errexit ENABLE —
# which a probe must not carry, since errexit would abort the suite on the first failing assertion
# instead of counting it. The lint is right and the fixture is what should move: only the SHAPE is
# under test — a line, then the verb at line-start — and `export D=/tmp` is the line that defined
# $D in the real incident anyway. Do NOT reintroduce the disable directive as fixture data, and do
# NOT add an errexit enable to this probe to silence the lint.
NL=$'\n'; TAB=$'\t'
_assert "[74] BITE: pr edit at START of line 2 -> deny" "deny" \
  "$(_verdict "$(_json s1 "export D=/tmp${NL}$GH $PR $EDIT 2493 --repo open-gsd/gsd-core --body-file b.md")")"
_assert "[75] BITE: pr edit on line 2, TAB-indented -> deny" "deny" \
  "$(_verdict "$(_json s1 "export D=/tmp${NL}${TAB}$GH $PR $EDIT 2493 --repo open-gsd/gsd-core --body-file b.md")")"
# The live 2026-08-03 incident: a foreign PR description mutated with no deny. Structurally
# faithful (leading line, cp, verb at line-start of line 3, piped) — see the PAYLOAD NOTE above
# for why line 1 is a setup line rather than the incident's literal opening directive.
_assert "[76] BITE: live incident shape (setup / cp / gh on line 3) -> deny" "deny" \
  "$(_verdict "$(_json s1 "export D=/tmp${NL}cp a b${NL}$GH $PR $EDIT 2493 --repo open-gsd/gsd-core --body-file b.md 2>&1 | tail -5")")"
_assert "[77] BITE: gh api POST at START of line 2 -> deny" "deny" \
  "$(_verdict "$(_json s1 "export D=/tmp${NL}$GH $API repos/open-gsd/gsd-core/issues/1/comments -X POST -f body=x")")"
# Bug 2 (field shift): tab is IFS-whitespace, so `read` collapsed a leading empty `.cwd` and
# the whole command landed in $CWD with $CMD empty. Needs a hand-built payload — _json's
# `${3:-/tmp/x}` default cannot express an EMPTY cwd.
_assert "[78] BITE: empty cwd does not shift fields -> deny" "deny" \
  "$(_verdict "$(jq -n --arg c "$GH $ISSUE $CREATE --repo open-gsd/gsd-core --title x --body y" \
      '{session_id:"s1", cwd:"", tool_input:{command:$c}}')")"
# NON-VACUITY / CHARACTERIZATION, not a bite test: this one was ALREADY deny pre-fix. It pins
# the real predicate — the ESCAPED WHITESPACE CHARACTER before the verb, not "multi-line". A
# space-indented line-2 call always matched, because @tsv leaves a real space alone. Any future
# reader tempted to describe this bug as "multi-line commands bypass the gate" is refuted here.
_assert "[79] CHAR (pre-existing): pr edit line 2, SPACE-indented -> deny" "deny" \
  "$(_verdict "$(_json s1 "export D=/tmp${NL}  $GH $PR $EDIT 2493 --repo open-gsd/gsd-core --body-file b.md")")"
# The fix must not over-fire: ownership scoping still decides, on a multi-line command too.
_assert "[80] own-owner at START of line 2 -> silent (scoping survives the parse fix)" "silent" \
  "$(_verdict "$(_json s1 "export D=/tmp${NL}$GH $ISSUE $CREATE --repo 0xdhx/dhx-hooks --title x --body y")")"

# --- Ownership rung 2 is SCOPED TO THE api ARM (2026-08-25) ---------------------------
# The rung greps `repos/<name>/` out of the raw command. Before this change it ran for
# every match arm, so a LOCAL FILESYSTEM PATH quoted anywhere in a command decided who
# owned the target. That broke both ways and both are pinned here as BITE arms:
#   [81] FALSE DENY  — a doc-authoring command naming a directory under ~/repos was
#        denied even though its real destination was an own repo. Measured twice on
#        2026-08-24, the second time on the probe written to characterise the first.
#   [82] FALSE ALLOW — the worse half, and the one the source report never found: a
#        FOREIGN write from a FOREIGN checkout whose --body prose mentions `repos/0xdhx/…`
#        resolved an OWN owner out of the prose and was SILENTLY ALLOWED. Same failure
#        mode the positional-URL rung was added for on 2026-08-02, on a different rung.
# [83]/[84] are non-vacuity controls: fail-closed survives, and the api arm — the ONE arm
# that legitimately reads a path — keeps resolving exactly as before.
DOCPATH="repos/cross-repo/scripts/upstream/ci-verdict.sh"
_assert "[81] BITE: doc-authoring cmd quoting a local repos/<dir>/ path, own cwd -> silent" "silent" \
  "$(_verdict "$(_json s1 "cat > note.md <<'X'${NL}run $GH $PR $EDIT to retitle; see $DOCPATH${NL}X" "$OWN_REPO")")"
_assert "[82] BITE: foreign write, foreign cwd, own-looking repos/ path in prose -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 2507 --body \"see repos/0xdhx/hooks/scripts for the fix\"" "$FOREIGN_REPO")")"
_assert "[83] CTRL: same doc-authoring cmd, cwd not a git repo -> deny (fail-closed survives)" "deny" \
  "$(_verdict "$(_json s1 "cat > note.md <<'X'${NL}run $GH $PR $EDIT to retitle; see $DOCPATH${NL}X" "$BARE_DIR")")"
_assert "[84] CTRL: api arm still resolves owner from its own path (own cwd, foreign path) -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API repos/open-gsd/gsd-core/issues/1/comments -X POST -f body=x" "$OWN_REPO")")"

# --- The deny REASON carries NO cross-repo coupling (2026-08-25) ----------------------
# The message used to enumerate sibling-repo driver FILENAMES and restate that repo's
# editing doctrine. Both aged three separate ways in three weeks (missing the PR-body
# driver from 2026-08-12; missing both issue-side edit routes from 2026-08-23/24; still
# carrying the edit doctrine retired 2026-08-24). The ruling was to DELETE the coupling,
# not instrument it — so [85]/[86] assert its ABSENCE, which is the whole invariant:
# completeness cannot be proven from this repo without re-creating the dependency being
# removed. [87]/[88] pin the two routing facts a blocked session actually needs.
_assert "[85] reason enumerates no sibling driver script filename" "no" \
  "$(grep -qE 'edit-pr-(title|body|comment)\.sh|post-pr-comment\.sh|run-comment\.sh' <<< "$DENY_REASON" && echo yes || echo no)"
_assert "[86] reason does not restate the retired follow-up-over-edit doctrine" "no" \
  "$(grep -qi 'prefer posting a follow-up' <<< "$DENY_REASON" && echo yes || echo no)"
# --- [87] / [87b]: the two BODY-EDIT ROUTE arms ------------------------------------
# Since the message names no driver scripts, these two route sentences are the ONLY thing
# standing between a denied body edit and the audited bypass. [87b] is pinned as the
# standing instrument for the amended AC-7 of cross-repo's
# 2026-08-03-upstream-edit-pr-body-driver-and-revise-step.
#
# RELATIONAL, and they have to be. [87b]'s first form grepped the whole reason for
# `body edit` and for `revise` independently, and a close-gate reviewer refuted that within
# the hour: token co-occurrence stays green when a message routes body edits to the WRONG
# mode, as long as some other PR operation still mentions revise. Its second form read the
# first `/dhx:upstream <mode>` after the first `ody edit` anywhere in the message — better,
# but still POSITIONAL, and the round-3 review (2026-09-04, APPROVED-WITH-FINDINGS) recorded
# three mutations that defeat token order. What is asserted now is the ROUTING RELATION:
# within a named route's OWN segment, the single mode that route sends a body edit to.
#
# [87] was a bare `grep -qi 'editing the issue body'` until 2026-09-04 and carried the
# identical hazard one arm over — the very rewording that mutation (c) describes (route (2)
# saying "issue body edit") would have turned it RED against a correct message. It is a
# relation now too, off the same helper. A false red on either arm is not a harmless
# failure: it is the kind that gets an assertion deleted rather than fixed.
#
# _route_mode <route-anchor-ERE, lowercase> <reason>
#   Isolates that route's OWN segment — from the route anchor to the NEXT ROUTE ANCHOR (or
#   end of message) — and returns the single /dhx:upstream mode that segment routes a body
#   edit to.
#   Anchoring to the segment rather than to the first `ody edit` in the whole message is
#   what makes an unrelated route's rewording unable to shadow this one. Diagnostics:
#     __no-route-segment__  the message names no such route at all
#     __no-body-edit__      the route exists but routes no body edit
#     __no-mode__           the route names no /dhx:upstream mode
#     __ambiguous:a+b__     the route names >1 mode, so it routes a body edit to none singly
#
# KNOWN LIMIT — stated HERE, in the probe, because the brief requires the limitation live
# with the instrument rather than in prose elsewhere. Mutation (a) — "body edit is NOT
# supported by /dhx:upstream revise; use ... reply" — is caught by the mode-SET check, i.e.
# by CARDINALITY, not by reading the negation. A negation naming ONLY the correct mode
# ("retitle -> revise; a body edit is not supported") still passes. That is prose semantics
# and is not decidable syntactically; [87i] PINS the wrong answer so the limit is measured
# rather than asserted, and will go red the day someone closes it.
# RESIDUAL shared by both arms: they depend on the message keeping a literal route anchor
# ("EXISTING issue" / "EXISTING PR"). The anchors below accept the plural and the spelled-out
# "pull request", which narrows that dependency without removing it.
# RESIDUAL of the anchor bound, traded knowingly for the marker bound it replaced: the LAST
# route's segment runs to the end of the message, so a `/dhx:upstream <mode>` appearing in
# trailing prose AFTER the last route would read as a second mode and turn that arm
# ambiguous. Today no such mention exists past the PR route ([87b] green is that assertion),
# and the trade is worth it — the marker bound broke on any parenthetical digit anywhere in
# a route, a much larger class than "prose after the last route names a mode".
_route_mode() { # <route-anchor-ERE, lowercase> <reason> -> mode | __diagnostic__
  local __anchor="$1" __reason="$2" __seg
  # awk match() is leftmost — FIRST occurrence, unlike a greedy sed `s/^.*A//`. tolower is
  # length-preserving for ASCII, so RSTART/RLENGTH still index the original string.
  __seg="$(awk -v a="$__anchor" '{ l=tolower($0); if (match(l, a)) print "OK" substr($0, RSTART+RLENGTH) }' <<< "$__reason")"
  case "$__seg" in OK*) __seg="${__seg#OK}" ;; *) echo "__no-route-segment__"; return ;; esac
  # A route segment ends where the NEXT route begins, and a route begins with a `(N)` marker
  # AND a route anchor, with no other bracket between them. BOTH halves are load-bearing, and
  # each was learned from a defeat -- two close-gate rounds on 2026-09-04 killed the one-half
  # forms in one line each:
  #   marker alone  -> `EXISTING PR (2) common edits include body edit ...` truncated at the
  #                    parenthetical `(2)`      ([87l] is that counterexample)
  #   anchor alone  -> `EXISTING PR: unlike an EXISTING issue, a PR body edit ...` truncated
  #                    at the cross-reference   ([87m] is that one)
  # Both returned `__no-body-edit__` on a route that plainly routes one -- a false red, on the
  # arm whose false reds get assertions deleted rather than fixed. Neither a bare digit nor a
  # bare anchor mention can satisfy the conjunction.
  # Brackets are matched as [(] / [)] rather than escaped: a backslash escape inside an
  # awk -v string is processed by the string literal first, and POSIX leaves that undefined.
  local __next='[(][0-9]+[)][^()]*existing (issues?|pr|pull requests?)[^a-z]'
  __seg="$(awk -v a="$__next" '{ l=tolower($0); if (match(l, a)) print substr($0, 1, RSTART-1); else print }' <<< "$__seg")"
  grep -qiE 'body edit|editing the (issue|pr) body' <<< "$__seg" \
    || { echo "__no-body-edit__"; return; }
  local __modes
  __modes="$(grep -oiE '/dhx:upstream [a-z]+' <<< "$__seg" \
             | awk '{print tolower($2)}' | sort -u | tr '\n' '+' | sed 's/+$//')"
  case "$__modes" in
    "")  echo "__no-mode__" ;;
    *+*) echo "__ambiguous:${__modes}__" ;;
    *)   echo "$__modes" ;;
  esac
}
_ANCHOR_ISSUE='existing issues?[^a-z]'
_ANCHOR_PR='existing (pr|pull requests?)[^a-z]'
_assert "[87] the EXISTING-issue route sends a body edit to reply" "reply" \
  "$(_route_mode "$_ANCHOR_ISSUE" "$DENY_REASON")"
_assert "[87b] the EXISTING-PR route sends a body edit to revise" "revise" \
  "$(_route_mode "$_ANCHOR_PR" "$DENY_REASON")"
# MUTATION CONTROLS. [87c]-[87d] kill the FIRST form (token co-occurrence). [87e]-[87h] are
# the round-3 review's three mutations, one control each, per the brief's requirement that
# every mutation the fix claims to close carries its own control. [87i] pins the one it
# does NOT close. [87j]-[87k] are vacuity controls: without them a helper that always
# returned the mode would pass every arm above.
_MUT87="(3) anything on an EXISTING PR: body edit -> '/dhx:upstream reply'; retitle -> '/dhx:upstream revise' (4) bypass"
_assert "[87c] MUT CONTROL: two modes in one route routes a body edit to neither" "__ambiguous:reply+revise__" \
  "$(_route_mode "$_ANCHOR_PR" "$_MUT87")"
_MUT87D="(3) anything on an EXISTING PR: body edit -> '/dhx:upstream reply' (4) bypass"
_assert "[87d] MUT CONTROL: body-edit routed to the wrong mode is caught" "reply" \
  "$(_route_mode "$_ANCHOR_PR" "$_MUT87D")"
# (c) — the realistic one: an issue route reworded to shadow the PR route's phrasing. BOTH
# arms must survive it. This is the false-red the segment anchor exists to prevent.
# NOTE the shape: the issue route names its mode AFTER its body-edit token. That ordering is
# load-bearing — with the mode named FIRST the positional form skips the whole route and
# stays green, so a fixture written that way is a control with no tooth. Measured against
# the pre-fix helper 2026-09-04: this string yields `reply` (red), the mode-first variant
# yields `revise` (green).
_MUT87C="(2) anything on an EXISTING issue: an issue body edit -> '/dhx:upstream reply'; (3) anything on an EXISTING PR: body edit, retitle -> '/dhx:upstream revise' (4) bypass"
_assert "[87e] MUT CONTROL (c): a shadowing issue route does not capture the PR arm" "revise" \
  "$(_route_mode "$_ANCHOR_PR" "$_MUT87C")"
_assert "[87f] MUT CONTROL (c): the issue arm still resolves under the same rewording" "reply" \
  "$(_route_mode "$_ANCHOR_ISSUE" "$_MUT87C")"
# (b) — mode named BEFORE the body-edit token. Fatal to any positional form; fine here,
# because within a bounded route segment the order of the two facts does not matter.
_MUT87B="(3) anything on an EXISTING PR: use '/dhx:upstream revise' for a PR body edit, retitle, or response comment (4) bypass"
_assert "[87g] MUT CONTROL (b): mode named before the body-edit token still resolves" "revise" \
  "$(_route_mode "$_ANCHOR_PR" "$_MUT87B")"
# (a) — the body edit disclaimed and re-routed. Caught by CARDINALITY (two modes), not by
# reading the negation. See KNOWN LIMIT above, and [87i] for what that leaves open.
_MUT87A="(3) anything on an EXISTING PR: body edit is NOT supported by '/dhx:upstream revise'; use '/dhx:upstream reply' (4) bypass"
_assert "[87h] MUT CONTROL (a): a disclaimer naming a second mode is caught" "__ambiguous:reply+revise__" \
  "$(_route_mode "$_ANCHOR_PR" "$_MUT87A")"
# KNOWN LIMIT, pinned. This message routes NO body edit, yet the arm reads `revise`. The
# expectation below documents a defect, it does not endorse one — if a future form decides
# prose negation, this goes red and is deleted, not "fixed" back.
_MUT87NEG="(3) anything on an EXISTING PR: retitle -> '/dhx:upstream revise'; a body edit is not supported (4) bypass"
_assert "[87i] KNOWN LIMIT: a negation naming only the correct mode still passes" "revise" \
  "$(_route_mode "$_ANCHOR_PR" "$_MUT87NEG")"
_MUT87NOPR="(1) a NEW issue -> '/dhx:upstream <report-path>'; (2) anything on an EXISTING issue -> '/dhx:upstream reply', including an issue body edit (4) bypass"
_assert "[87j] CTRL vacuity: a message with no PR route resolves to no segment" "__no-route-segment__" \
  "$(_route_mode "$_ANCHOR_PR" "$_MUT87NOPR")"
_MUT87NOBE="(3) anything on an EXISTING PR: retitle only -> '/dhx:upstream revise' (4) bypass"
_assert "[87k] CTRL vacuity: a PR route routing no body edit is not silently green" "__no-body-edit__" \
  "$(_route_mode "$_ANCHOR_PR" "$_MUT87NOBE")"
# The close-gate reviewer's counterexample, verbatim (round 1, 2026-09-04). Against the
# `(N)`-marker bound this returned `__no-body-edit__` — a false red on a route that plainly
# routes a body edit — because the parenthetical `(2)` mid-clause read as the next route
# marker. The anchor bound is immune to it. Kept as a live control so the marker bound
# cannot come back unnoticed.
_MUT87PAREN="(3) anything on an EXISTING PR (2) common edits include body edit and retitle -> '/dhx:upstream revise' (4) bypass"
_assert "[87l] MUT CONTROL: a parenthetical digit mid-route does not truncate the segment" "revise" \
  "$(_route_mode "$_ANCHOR_PR" "$_MUT87PAREN")"
# The round-2 reviewer's counterexample, verbatim. Against the anchor-ONLY bound that round 1
# produced, this returned `__no-body-edit__` — the mid-clause cross-reference to the other
# route read as the start of that route. Requiring a `(N)` marker alongside the anchor is
# what separates a cross-reference from a route start.
_MUT87XREF="(3) anything on an EXISTING PR: unlike an EXISTING issue, a PR body edit -> /dhx:upstream revise (4) bypass"
_assert "[87m] MUT CONTROL: an in-route cross-reference is not read as the next route" "revise" \
  "$(_route_mode "$_ANCHOR_PR" "$_MUT87XREF")"
_assert "[88] reason names the document-authoring escape (the self-deny mitigation)" "yes" \
  "$(grep -qi 'assemble the verb tokens from shell variables' <<< "$DENY_REASON" && echo yes || echo no)"

# --- [89]-[110]: union-of-every-source ownership + matcher spellings (2026-09-25) ---------
# Source: reports/2026-09-25-guard-false-positive-census.md fix 1, two GPT-6 Astra adversarial
# passes. BITE = silent against the pre-change hook (a real tooth); CTRL = green before and
# after, kept so the new parse cannot re-open it; ACCEPTED = a new deny the ruling priced in.
# _verdict_env runs the hook with a variable in ITS OWN environment (gh reads GH_REPO from
# the environment, so the hook must too).
_verdict_env() { # $1 NAME=VALUE, $2 json
  local out
  out=$(printf '%s' "$2" | env "$1" bash "$HOOK" 2>/dev/null)
  if [[ -z "$out" ]]; then echo "silent"; return; fi
  printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1 \
    && echo "deny" || echo "malformed"
}
F_REPO="open-gsd/gsd-core"; O_REPO="0xdhx/hooks"; EDIT2="edit"
# Repo-flag spellings gh accepts (verified live 2026-09-25: `--repo=`, attached `-R`, and a
# repo flag placed BEFORE the subcommand all resolve).
_assert "[89] BITE: foreign --repo=o/r -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 1 --repo=$F_REPO --body y" "$OWN_REPO")")"
_assert "[90] BITE: foreign attached -Ro/r -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 1 -R$F_REPO --body y" "$OWN_REPO")")"
# [90b] pins the PARSED owner, not just the verdict: before the prefix-strip fix, [90] denied by
# accident on owner `-Ropen-gsd` (the flag swallowed into the owner), which [109] exposed.
# Captured, then glob-matched: a `| grep -q` tail is the HP-028 SIGPIPE shape the tier lints.
_MSG90B=$(printf '%s' "$(_json s1 "$GH $ISSUE $COMMENT 1 -R$F_REPO --body y" "$OWN_REPO")" | bash "$HOOK" 2>/dev/null \
      | jq -r '.systemMessage // ""')
_assert "[90b] attached -R parses to the bare owner (named in the user message)" "yes" \
  "$([[ "$_MSG90B" == *"upstream write to open-gsd outside"* ]] && echo yes || echo no)"
_assert "[91] CTRL: foreign quoted --repo \"o/r\" -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 1 --repo \"$F_REPO\" --body y" "$OWN_REPO")")"
_assert "[92] BITE: --repo before the subcommand -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH --repo $F_REPO $ISSUE $COMMENT 1 --body y" "$OWN_REPO")")"
_assert "[93] BITE: -R before the subcommand (pr edit) -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH -R $F_REPO $PR $EDIT2 1 --title t" "$OWN_REPO")")"
_assert "[94] BITE: GH_REPO=foreign assignment, own cwd -> deny" "deny" \
  "$(_verdict "$(_json s1 "GH_REPO=$F_REPO $GH $ISSUE $COMMENT 1 --body y" "$OWN_REPO")")"
_assert "[95] BITE: foreign GH_REPO in the hook's environment, own cwd -> deny" "deny" \
  "$(_verdict_env "GH_REPO=$F_REPO" "$(_json s1 "$GH $ISSUE $COMMENT 1 --body y" "$OWN_REPO")")"  # mkdir-gate: prints a verdict word, never a path
# The four holes the pre-steer pass verified against the first union design (explicit-owner
# precedence hid lower rungs). Each is denied today; each must stay denied.
_assert "[96] CTRL: foreign positional URL + own --repo= in body prose -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT https://github.com/$F_REPO/issues/1 --body \"usage --repo=$O_REPO\"" "$OWN_REPO")")"
_assert "[97] CTRL: own GH_REPO= assignment + foreign positional URL -> deny" "deny" \
  "$(_verdict "$(_json s1 "GH_REPO=$O_REPO $GH $ISSUE $COMMENT https://github.com/$F_REPO/issues/1 --body x" "$OWN_REPO")")"
_assert "[98] CTRL: own GH_REPO in hook env + foreign api path -> deny" "deny" \
  "$(_verdict_env "GH_REPO=$O_REPO" "$(_json s1 "$GH $API repos/$F_REPO/issues/1/comments -X POST -f body=x" "$OWN_REPO")")"  # mkdir-gate: prints a verdict word, never a path
_assert "[99] CTRL: foreign cwd + own --repo= only in body prose -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 1 --body \"usage --repo=$O_REPO\"" "$FOREIGN_REPO")")"
_assert "[100] ACCEPTED: explicit own --repo from a foreign-origin cwd -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 1 --repo $O_REPO --body y" "$FOREIGN_REPO")")"
_assert "[101] BITE: own call then foreign call in one command -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 1 --repo $O_REPO --body a; $GH $ISSUE $COMMENT 2 --repo $F_REPO --body b" "$OWN_REPO")")"
# gh api method spellings. gh api POSTs IMPLICITLY when any field flag is given without an
# explicit GET, and an issue CREATE ends at `issues` with no trailing slash.
_assert "[102] BITE: api --method=POST -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API repos/$F_REPO/issues/1/comments --method=POST -f body=x" "$OWN_REPO")")"
_assert "[103] BITE: api attached -XPOST -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API repos/$F_REPO/issues/1/comments -XPOST -f body=x" "$OWN_REPO")")"
_assert "[104] BITE: api implicit POST via -f -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API repos/$F_REPO/issues/1/comments -f body=x" "$OWN_REPO")")"
_assert "[105] BITE: api issue create endpoint, no trailing slash -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API repos/$F_REPO/issues -f title=x" "$OWN_REPO")")"
_assert "[106] CTRL: api explicit GET with fields (a read) -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $API repos/$F_REPO/issues -X GET -f state=open" "$OWN_REPO")")"
_assert "[107] CTRL: api bare read of a foreign thread -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $API repos/$F_REPO/issues/1/comments" "$OWN_REPO")")"
# Own-owner teeth for the new spellings: the union must not turn own writes into denies.
_assert "[108] own --repo= from own cwd -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 1 --repo=$O_REPO --body y" "$OWN_REPO")")"
_assert "[109] own attached -R from own cwd -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $ISSUE $COMMENT 1 -R$O_REPO --body y" "$OWN_REPO")")"
_assert "[110] own GH_REPO= assignment from own cwd -> silent" "silent" \
  "$(_verdict "$(_json s1 "GH_REPO=$O_REPO $GH $ISSUE $COMMENT 1 --body y" "$OWN_REPO")")"

# --- [111]-[125]: the api arm judged PER gh api INVOCATION (2026-10-09) -------------------
# Source: .planning/backlog/2026-10-09-gh-issue-write-guard-credits-a-sibling-invocations-field-
# flag-as-implicit-post.md; counterexamples from the GPT pre-steer pass in
# reports/2026-10-09-presteer-gh-api-per-invocation-evidence/. Labels as above: BITE = wrong
# against the pre-change hook, CTRL = green before and after, ACCEPTED = a deny the ruling priced.
# Every arm was run against BOTH hooks before landing (the pre-change copy via the scratch-tree
# layout this probe resolves REPO from).
GQL_READ="$GH $API graphql -f query='query(\$owner:String!,\$name:String!,\$number:Int!){repository(owner:\$owner,name:\$name){pullRequest(number:\$number){number}}}' -F owner=open-gsd -F name=gsd-core -F number=999999"
REST_READ="$GH $API repos/$F_REPO/pulls/999999 --jq '.head.sha'"
F_COMMENTS="repos/$F_REPO/issues/1/comments"
_assert "[111] BITE: REST read beside a graphql read (the brief's compound) -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $API repos/$F_REPO/pulls/999999 --jq '.head.sha'; $GH $API graphql -f query='query{viewer{login}}' -F owner=open-gsd" "$OWN_REPO")")"
# [112] is the command the hook really denied (ci-verdict lane, 2026-10-09), byte for byte except
# the gh/api tokens, which are assembled here so this file never spells them.
INCIDENT=$(cat <<'EOF'
cd ~/repos/cross-repo/.claude/worktrees/ci-verdict-404 && bash scripts/upstream/tests/probe-ci-verdict.sh 2>&1 | tail -3; echo ---; bash scripts/upstream/ci-verdict.sh --repo open-gsd/gsd-core --pr 999999; echo "rc=$?"; echo --- REST; @GH@ @API@ repos/open-gsd/gsd-core/pulls/999999 --jq '.head.sha'; echo "rc=$?"; echo --- GQL; @GH@ @API@ graphql -f query='query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){number}}}' -F owner=open-gsd -F name=gsd-core -F number=999999; echo "rc=$?"; echo --- runs bad sha; @GH@ @API@ 'repos/open-gsd/gsd-core/actions/runs?head_sha={"message"&per_page=100' --jq '[.workflow_runs[]? | select(.conclusion == "action_required")] | length'; echo "rc=$?"; echo --- runs bad repo; @GH@ @API@ 'repos/open-gsd/nonexistent-zz/actions/runs?head_sha=abc&per_page=100' --jq '[.workflow_runs[]? | select(.conclusion == "action_required")] | length'; echo "rc=$?"; @GH@ --version | head -1
EOF
)
INCIDENT=${INCIDENT//@GH@/$GH}; INCIDENT=${INCIDENT//@API@/$API}
_assert "[112] BITE: the live incident command, own cwd -> silent" "silent" \
  "$(_verdict "$(_json s1 "$INCIDENT" "$OWN_REPO")")"
_assert "[113] CTRL: comment write beside the graphql read -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API $F_COMMENTS -f body=x; $GQL_READ" "$OWN_REPO")")"
NAMED=$(printf '%s' "$(_json s1 "$GH $API $F_COMMENTS -f body=x; $GQL_READ" "$OWN_REPO")" | bash "$HOOK" 2>/dev/null \
        | jq -r '.hookSpecificOutput.permissionDecisionReason // ""' | grep -c '(open-gsd)')
_assert "[113b] CTRL: that deny names the foreign owner open-gsd" "1" "$NAMED"
# [113c] is the brief's AC-2 literally: the write joined to the SAME graphql read as [111]
# (`query{viewer{login}}`), not the incident's read [113] uses.
OUT113C=$(printf '%s' "$(_json s1 "$GH $API $F_COMMENTS -f body=x; $GH $API graphql -f query='query{viewer{login}}' -F owner=open-gsd" "$OWN_REPO")" | bash "$HOOK" 2>/dev/null)
_assert "[113c] CTRL: comment write beside the brief's own graphql read -> deny naming open-gsd" "deny:1" \
  "$(printf '%s' "$OUT113C" | jq -r '.hookSpecificOutput.permissionDecision // "silent"' 2>/dev/null):$(printf '%s' "$OUT113C" | jq -r '.hookSpecificOutput.permissionDecisionReason // ""' 2>/dev/null | grep -c '(open-gsd)')"
_assert "[114] BITE: implicit POST beside a sibling call's -X GET -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API $F_COMMENTS -f body=x; $GH $API repos/$F_REPO/pulls/2 -X GET" "$OWN_REPO")")"
_assert "[115] CTRL: a --template VALUE spelling -X=GET is not a GET -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API $F_COMMENTS -f body=x --template '-X=GET'" "$OWN_REPO")")"
_assert "[116] CTRL: short cluster -ifbody=x is -i -f body=x, beside a graphql read -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API $F_COMMENTS -ifbody=x; $GQL_READ" "$OWN_REPO")")"
# Fallback arms: each shape below hides a write from the extractor, so the verdict is unsure and the
# pre-change whole-command test decides. All deny before and after.
HIDDEN=$(printf "bash -c 'for C in %s /usr/bin/%s; do \$C %s graphql -f query=\"{viewer{login}}\"; done'\ncat <<'X' >/tmp/f\n%s %s %s -f body=x\nX\nbash /tmp/f" "$GH" "$GH" "$API" "$GH" "$API" "$F_COMMENTS")
_assert "[117] CTRL: heredoc write run from a file, count padded by a variable-head loop -> deny" "deny" \
  "$(_verdict "$(_json s1 "$HIDDEN" "$OWN_REPO")")"
_assert "[118] CTRL: endpoint from a top-level variable -> deny" "deny" \
  "$(_verdict "$(_json s1 "R=$F_COMMENTS; $GH $API \$R -f body=x" "$OWN_REPO")")"
_assert "[119] CTRL: endpoint appended by xargs -> deny" "deny" \
  "$(_verdict "$(_json s1 "echo $F_COMMENTS | xargs $GH $API -f body=x" "$OWN_REPO")")"
_assert "[120] CTRL: a function forwarding \"\$@\" to gh, beside a graphql read -> deny" "deny" \
  "$(_verdict "$(_json s1 "post(){ command $GH \"\$@\"; }; post $API $F_COMMENTS -f body=x; $GQL_READ" "$OWN_REPO")")"
_assert "[121] CTRL: an opaque eval beside the brief's compound -> whole-command test -> deny" "deny" \
  "$(_verdict "$(_json s1 "eval \"\$X\"; $REST_READ; $GQL_READ" "$OWN_REPO")")"
_assert "[122] ACCEPTED: REST read with a jq \$variable beside a graphql read -> deny (stated price)" "deny" \
  "$(_verdict "$(_json s1 "$GH $API $F_COMMENTS --jq '.[\$i]'; $GQL_READ" "$OWN_REPO")")"
# Extractor unavailable: the hook resolves dhx/lib/shell-commands.js from the tree it sits in, with
# no override, so these copy it into scratch trees. Missing and crashing must both fall back to the
# whole-command test (here: the brief's compound, denied as before the change).
_tree_verdict() { # $1 tree root (hook copied in), $2 json
  local h="$1/dhx-plugin/plugins/dhx/hooks/pre-tool-use-gh-issue-write.sh" out
  cp "$HOOK" "$h" || { echo "copy-failed"; return; }
  out=$(printf '%s' "$2" | bash "$h" 2>/dev/null)
  [[ -z "$out" ]] && { echo silent; return; }
  printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1 && echo deny || echo malformed
}
# Both trees are allocated here, gated, never inside the $( ) the verdict runs in.
mkdir -p "$TMP/tree-missing/dhx-plugin/plugins/dhx/hooks" "$TMP/tree-crash/dhx-plugin/plugins/dhx/hooks" "$TMP/tree-crash/dhx/lib" \
  || { echo "FAIL fixture setup: scratch hook trees under $TMP"; exit 1; }
echo 'process.exit(3);' > "$TMP/tree-crash/dhx/lib/shell-commands.js" \
  || { echo "FAIL fixture setup: crashing extractor stub"; exit 1; }
_assert "[123] CTRL: extractor MISSING -> whole-command test -> deny" "deny" \
  "$(_tree_verdict "$TMP/tree-missing" "$(_json s1 "$REST_READ; $GQL_READ" "$OWN_REPO")")"
_assert "[124] CTRL: extractor CRASHING (exit 3) -> whole-command test -> deny" "deny" \
  "$(_tree_verdict "$TMP/tree-crash" "$(_json s1 "$REST_READ; $GQL_READ" "$OWN_REPO")")"
_assert "[125] CTRL: own-owner comment write beside a graphql read, own cwd -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $API repos/$O_REPO/issues/1/comments -f body=x; $GH $API graphql -f query='query{viewer{login}}'" "$OWN_REPO")")"
# [126]-[128]: found by the close review (round 1). The extractor drops its $( ) marker on a word
# whose first fragment is single-quoted, so the 439f84f9 hook read these real writes as clean; the
# pre-change hook denied them. REGRESSION arms: deny before 439f84f9, silent at 439f84f9, deny now.
_assert "[126] REGRESSION: method spliced from a substitution ('-XP'\$(printf OST)) -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API $F_COMMENTS '-XP'\$(printf OST) -f body=x" "$OWN_REPO")")"
_assert "[127] REGRESSION: a GET whose spliced tail adds -X POST -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API $F_COMMENTS '-XGET'\$(printf ' -X POST') -f body=x" "$OWN_REPO")")"
_assert "[128] REGRESSION: an unrecognised explicit method with a field flag -> whole-command test -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API $F_COMMENTS -X P -f body=x" "$OWN_REPO")")"
# [129]/[129b]: found by the close review (round 2). A glob in the endpoint is expanded by bash when
# a path under the cwd matches it; the verdict read the unexpanded text. GLOB_CWD is an own-origin
# repo holding the directory the glob matches; OWN_REPO holds none, so the same glob stays literal.
# Whole-guard deadline (2026-10-15; decisions.md § "Brief 1's follow-ups ruled … (2026-10-14)" item 2):
# the extractor pipeline runs under dhx/lib/guard_deadline.py, cut 3.5 s after the hook's first line
# (here 2.0 s, the seam's floor). A cut the INPUT caused (busy stub) is `unsure`, the whole-command
# test, never a verdict of its own; a cut the HOST caused (sleeping stub) reads `clean`, so the api arm
# stays open (operator, 2026-10-16: "Stall allows" — before, any cut was `unsure` and the fallback
# denied a read-only REST + graphql pair under host load, close review round 1). Before the change the
# pipeline had no timeout: both stubs held the hook until the outer `timeout 6`, reported `timeout`.
# Backstop 24 s: a fixed literal at the load cap (4 x 6 s); a run-time value would read to the fixture-builder
# lint as a command word only bash knows (clause D), and this helper is called as $( ). (2026-10-31, AC-2)
_tree_verdict_dl() { # $1 tree root, $2 json
  local h="$1/dhx-plugin/plugins/dhx/hooks/pre-tool-use-gh-issue-write.sh" out
  cp "$HOOK" "$h" || { echo "copy-failed"; return; }
  out=$(printf '%s' "$2" | DHX_GUARD_DEADLINE_S=2.0,2.6 timeout "$_T24" bash "$h" 2>/dev/null)
  [[ $? == 124 ]] && { echo timeout; return; }
  [[ -z "$out" ]] && { echo silent; return; }
  printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1 && echo deny || echo malformed
}
_DL="$REPO/tests/fixtures/guard-deadline"
for _st in busy sleep; do
  mkdir -p "$TMP/tree-$_st/dhx-plugin/plugins/dhx/hooks" "$TMP/tree-$_st/dhx/lib" \
    && cp "$_DL/stub-$_st.js" "$TMP/tree-$_st/dhx/lib/shell-commands.js" \
    && { [[ ! -f "$REPO/dhx/lib/guard_deadline.py" ]] || cp "$REPO/dhx/lib/guard_deadline.py" "$TMP/tree-$_st/dhx/lib/"; } \
    || { echo "FAIL fixture setup: deadline tree $_st"; exit 1; }
done
_assert "[D1] deadline: input-caused cut -> unsure -> whole-command test -> deny" "deny" \
  "$(_tree_verdict_dl "$TMP/tree-busy" "$(_json s1 "$REST_READ; $GQL_READ" "$OWN_REPO")")"   # mkdir-gate: returns the hook verdict, never a path
_assert "[D2] deadline: host-stall cut -> api arm clean -> silent (fail-open)" "silent" \
  "$(_tree_verdict_dl "$TMP/tree-sleep" "$(_json s1 "$REST_READ; $GQL_READ" "$OWN_REPO")")"   # mkdir-gate: returns the hook verdict, never a path
_assert "[D3] deadline: a cut is never a deny of its own (a lone REST read stays silent)" "silent" \
  "$(_tree_verdict_dl "$TMP/tree-sleep" "$(_json s1 "$REST_READ" "$OWN_REPO")")"   # mkdir-gate: returns the hook verdict, never a path
# [O0]-[O2]: the cwd-origin owner read is host I/O, bounded by the whole-guard verdict cutoff (close
# review round 1, 2026-10-16: a git config read blocked on a FIFO held the hook past 6 s, rc 124). A
# stalled read allows only when no other rung named a foreign owner; a foreign owner the command's
# own text resolves still denies, on that text. Each must answer inside 4.8 s.
_GCFG="$TMP/gcfg.fifo"
mkfifo "$_GCFG" || { echo "FAIL fixture setup: fifo $_GCFG"; exit 1; }
_owner_stall() {  # $1 label, $2 expected, $3 blocked(1|0), $4 json
  local out rc s e
  s=$EPOCHREALTIME
  if [[ $3 == 1 ]]; then
    out=$(printf '%s' "$4" | GIT_CONFIG_GLOBAL="$_GCFG" timeout "$_T6" bash "$HOOK" 2>/dev/null); rc=$?
  else
    out=$(printf '%s' "$4" | timeout "$_T6" bash "$HOOK" 2>/dev/null); rc=$?
  fi
  e=$EPOCHREALTIME
  local got
  if [[ $rc == 124 ]]; then got=timeout
  elif [[ -z "$out" ]]; then got=silent
  elif printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then got=deny
  else got=malformed; fi
  if awk -v a="$s" -v b="$e" -v m="$_B48" 'BEGIN { exit !(b - a < m) }'; then :; else got="$got (slow: $(awk -v a="$s" -v b="$e" 'BEGIN { printf "%.2f", b - a }') s, bound $_B48 s)"; fi
  _assert "$1" "$2" "$got"
}
_owner_stall "[O0] control: a bare-number comment in a foreign-origin checkout, config readable -> deny" "deny" 0 \
  "$(_json s1 "$GH $ISSUE $COMMENT 5 --body x" "$FOREIGN_REPO")"
_owner_stall "[O1] deadline: the same call with the origin read stalled -> silent (host stall, fail-open)" "silent" 1 \
  "$(_json s1 "$GH $ISSUE $COMMENT 5 --body x" "$FOREIGN_REPO")"
_owner_stall "[O2] deadline: a foreign write the text names, origin read stalled -> still deny" "deny" 1 \
  "$(_json s1 "$GH $API $F_COMMENTS -f body=x" "$OWN_REPO")"
# [B0]-[B2]: the bypass branch past the timed reads (close review round 2, 2026-10-16: a FIFO audit log
# held the hook past 6 s, rc 124). The audit read is timed to 4.2 s and a cut read is empty -> deny; any
# step no timer covers is cut by the whole-hook backstop at 4.6 s -> allow. B2 stalls `date` (the
# window-age read) with a PATH shim. Each cell has its own CLAUDE_CONFIG_DIR: the shared log above
# carries [16]-[35d]'s state. Each must answer inside 4.8 s; 77bf25ae's hook times out on B1 and B2.
_BCFG="$TMP/bcfg"; _BSHIM="$TMP/bshim"
mkdir -p "$_BCFG/dhx-tools" "$_BSHIM" && printf '#!/bin/sh\necho $$ >> '"'"'%s/stall.pids'"'"'\nexec sleep 30\n' "$TMP" > "$_BSHIM/date" && chmod +x "$_BSHIM/date" \
  || { echo "FAIL fixture setup: bypass-stall dirs"; exit 1; }
_bypass_stall() {  # $1 label, $2 expected, $3 audit (fifo|open), $4 date (real|stalled)
  local out rc s e got log="$_BCFG/dhx-tools/upstream-bypass.log" path="$PATH"
  rm -f "$log"
  if [[ $3 == fifo ]]; then mkfifo "$log"
  else printf '%s\tsession=b1\tcwd=/tmp/probe\treason=probe window\n' "$(date -Is)" > "$log"; fi
  touch "$_BCFG/dhx-tools/.upstream-bypass-b1"
  [[ $4 == stalled ]] && path="$_BSHIM:$PATH"
  s=$EPOCHREALTIME
  out=$(printf '%s' "$(_json b1 "$GH $API $F_COMMENTS -f body=x" "$OWN_REPO")" \
        | CLAUDE_CONFIG_DIR="$_BCFG" PATH="$path" timeout "$_T6" bash "$HOOK" 2>/dev/null); rc=$?
  e=$EPOCHREALTIME
  if [[ $rc == 124 ]]; then got=timeout
  elif [[ -z "$out" ]]; then got=silent
  elif printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then got=deny
  else got=malformed; fi
  awk -v a="$s" -v b="$e" -v m="$_B48" 'BEGIN { exit !(b - a < m) }' \
    || got="$got (slow: $(awk -v a="$s" -v b="$e" 'BEGIN { printf "%.2f", b - a }') s, bound $_B48 s)"
  rm -f "$log"
  _assert "$1" "$2" "$got"
}
_bypass_stall "[B0] control: an open audited window, date real -> silent (window consumed)" "silent" open real
_bypass_stall "[B1] deadline: the audit log a FIFO nobody writes -> the timed read is empty -> deny" "deny" fifo real
_bypass_stall "[B2] deadline: a step no timer covers stalls (date) -> the whole-hook backstop allows" "silent" open stalled
# [B3]/[B4] (close review round 3, 2026-10-16): the backstop's budget came from `awk`, run before `timeout`
# started, so a stalled `awk` held ca8011bc's hook to 6 s. Before the bound only builtins run now, and the
# bound is started by absolute path. B3: `awk` alone stalls (no longer called at all -> the deny, fast).
# B4: every binary the hook could reach on PATH stalls, `bash` and `timeout` included -> the backstop
# allows inside 4.8 s. The harness's own timeout and bash are absolute paths, out of the shim's reach.
_SHIM_ALL="$TMP/shim-all"; _SHIM_AWK="$TMP/shim-awk"
mkdir -p "$_SHIM_ALL" "$_SHIM_AWK" || { echo "FAIL fixture setup: shim dirs"; exit 1; }
for _b in awk jq cat timeout git date python3 node grep sed find bash sleep tail head tr cut; do
  printf '#!/bin/sh\necho $$ >> '"'"'%s/stall.pids'"'"'\nexec /bin/sleep 30\n' "$TMP" > "$_SHIM_ALL/$_b" && chmod +x "$_SHIM_ALL/$_b" \
    || { echo "FAIL fixture setup: shim $_b"; exit 1; }
done
cp "$_SHIM_ALL/awk" "$_SHIM_AWK/awk" || { echo "FAIL fixture setup: shim awk"; exit 1; }
_SHIM_BASH="$TMP/shim-bash"
mkdir -p "$_SHIM_BASH" && cp "$_SHIM_ALL/bash" "$_SHIM_BASH/bash" || { echo "FAIL fixture setup: shim bash"; exit 1; }
_path_stall() {  # $1 label, $2 expected, $3 shim dir
  local out rc s e got
  s=$EPOCHREALTIME
  out=$(printf '%s' "$(_json b3 "$GH $API $F_COMMENTS -f body=x" "$OWN_REPO")" \
        | PATH="$3:$PATH" /usr/bin/timeout "$_T6" "$BASH" "$HOOK" 2>/dev/null); rc=$?
  e=$EPOCHREALTIME
  if [[ $rc == 124 ]]; then got=timeout
  elif [[ -z "$out" ]]; then got=silent
  elif printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then got=deny
  else got=malformed; fi
  awk -v a="$s" -v b="$e" -v m="$_B48" 'BEGIN { exit !(b - a < m) }' \
    || got="$got (slow: $(awk -v a="$s" -v b="$e" 'BEGIN { printf "%.2f", b - a }') s, bound $_B48 s)"
  _assert "$1" "$2" "$got"
}
_path_stall "[B3] deadline: a stalled awk on PATH -> the hook never calls it before the bound -> deny" "deny" "$_SHIM_AWK"
_path_stall "[B4] deadline: every binary on PATH stalls (bash, timeout too) -> the backstop allows" "silent" "$_SHIM_ALL"
# [B5]: the body is `$BASH` re-run, never a PATH `bash`: with only `bash` stalled the body still runs and
# judges (a PATH lookup would sit out the bound and allow at 4.6 s instead).
_path_stall "[B5] deadline: a stalled bash on PATH -> the body runs as \$BASH and still judges -> deny" "deny" "$_SHIM_BASH"
# [B6]: the verdict deadline is kept by the hook's own shell (`read -t` on the body's pipe), not by the
# `timeout` binary, so a `timeout` that never starts (a hung disk) cannot hold the hook either. An absolute
# path cannot be shimmed without root and the hook takes no override for it (the soft-mode door), so this
# cell runs a scratch copy whose timeout path names a binary that hangs. [B6a] pins that the copy changed.
_B6="$TMP/b6-hook.sh"
sed "s|for _c in /usr/bin/timeout /bin/timeout; do|for _c in $_SHIM_ALL/timeout; do|" "$HOOK" > "$_B6" \
  || { echo "FAIL fixture setup: B6 copy"; exit 1; }
_assert "[B6a] fixture: the B6 copy's timeout path is the hanging shim" "yes" \
  "$(grep -qF "for _c in $_SHIM_ALL/timeout; do" "$_B6" && echo yes || echo no)"
_b6() {
  local out rc s e got
  s=$EPOCHREALTIME
  out=$(printf '%s' "$(_json b6 "$GH $API $F_COMMENTS -f body=x" "$OWN_REPO")" | /usr/bin/timeout "$_T6" "$BASH" "$_B6" 2>/dev/null); rc=$?
  e=$EPOCHREALTIME
  if [[ $rc == 124 ]]; then got=timeout
  elif [[ -z "$out" ]]; then got=silent
  elif printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then got=deny
  else got=malformed; fi
  awk -v a="$s" -v b="$e" -v m="$_B48" 'BEGIN { exit !(b - a < m) }' \
    || got="$got (slow: $(awk -v a="$s" -v b="$e" 'BEGIN { printf "%.2f", b - a }') s, bound $_B48 s)"
  echo "$got"
}
_assert "[B6] deadline: the timeout binary never starts -> the shell's own read deadline allows" "silent" "$(_b6)"
GLOB_CWD="$TMP/glob-cwd"
mkdir -p "$GLOB_CWD/repos/open-gsd/gsd-core/issues/1/comments" \
  || { echo "FAIL fixture setup: glob cwd $GLOB_CWD"; exit 1; }
git -C "$GLOB_CWD" init -q 2>/dev/null && git -C "$GLOB_CWD" remote add origin git@github.com:0xdhx/hooks.git 2>/dev/null \
  || { echo "FAIL fixture setup: glob cwd git origin"; exit 1; }
GLOB_EP="repos/$F_REPO/issu[e]s/1/comments"
_assert "[129] REGRESSION: an endpoint glob matching a cwd path, beside a REST read -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API $GLOB_EP -f body=x; $REST_READ" "$GLOB_CWD")")"
_assert "[129b] BITE: the same glob matching nothing stays literal (no issue path; the pre-change hook denied it via the sibling read) -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $API $GLOB_EP -f body=x; $REST_READ" "$OWN_REPO")")"
# fresh-context-11 (brief 1's candidate P37): an unquoted heredoc whose unescaped text differs is
# walked twice, so one written `gh api` in it parsed as two calls and hid a write the extractor never
# sees (a file later run by bash): the count said nothing was unseen. The second reading's records
# carry `unescaped` and are not counted, as `alt` forms are not. [130] denies at HEAD, allowed P35-P37.
TWICE=$(printf "bash <<EOF\n%s %s repos/%s/issues/1\n# \\\\\\\\\nEOF\ncat > ./x.sh <<'EOF'\n%s %s repos/%s/issues -f title=x\nEOF\nbash ./x.sh" "$GH" "$API" "$F_REPO" "$GH" "$API" "$F_REPO")
_assert "[130] REGRESSION: a heredoc read twice never pads the count past a write run from a file -> deny" "deny" \
  "$(_verdict "$(_json s1 "$TWICE" "$OWN_REPO")")"
_assert "[130b] CTRL: the same with one reading (no backslash) -> deny" "deny" \
  "$(_verdict "$(_json s1 "${TWICE/\# \\\\/# x}" "$OWN_REPO")")"
# brief 1 pass 35 (fresh-context-13): an unquoted heredoc's `\\` + newline joins lines only in bash's
# reading, so there xargs supplies the call's field; that record was dropped as a twin of the raw one
# because the twin key left out `via`. [131] denies (P38 did; HEAD and P39 allowed).
JOIN=$(printf 'bash <<EOF\necho -f body=x | xargs \\\\\n%s %s repos/%s/issues/1/comments\nEOF' "$GH" "$API" "$F_REPO")
_assert "[131] REGRESSION: a call xargs feeds only in bash's reading of a heredoc stays unsure -> deny" "deny" \
  "$(_verdict "$(_json s1 "$JOIN" "$OWN_REPO")")"
# brief 1 pass 37 (fresh-context-15): the library default walked each spliced value as code per use in
# bash's reading of a quote-fenced escaping body; 150 self-assigning values used 150 times (2 KB) took
# the hook past its 5 s timeout (an allow; HEAD denies in ~50 ms). [132] denies inside 4 s (P41 did not).
M1=""; for ((_i = 0; _i < 150; _i++)); do M1+="W='W=1;:'"$'\n'; done
M1+='bash <<EOF'$'\n'": \\\\'"; for ((_i = 0; _i < 150; _i++)); do M1+=$'\n''$W'; done
M1+=$'\n'": \\\\'"$'\n''echo \$X'$'\n''EOF'$'\n'"$GH $API repos/$F_REPO/issues -f title=x"
_assert "[132] REGRESSION: an issue write after 150 uses of 150 self-assigning spliced values is judged in time (backstop ${_T4} s) -> deny" "deny" \
  "$(timeout "$_T4" bash -c 'printf %s "$1" | bash "$2" 2>/dev/null' _ "$(_json s1 "$M1" "$OWN_REPO")" "$HOOK" | jq -r '.hookSpecificOutput.permissionDecision // "allow"' 2>/dev/null || echo allow)"

# Brief 2 (2026-10-14, S2 option A): commands a pasted argument value produces carry the reference in `via`.
# A pasted foreign write still matches; a pasted read stays unwritten. Both hold on e41408e0 (the write via the
# whole-command fallback) and on the candidate (the write via `match` before the not-fully-known test).
_assert "[AS-GH1] a foreign write pasted into bash -c is denied" "deny" \
  "$(_verdict "$(_json s1 "X='a; $GH $API repos/open-gsd/gsd-core/issues/1/comments -X POST -f body=x'; bash -c \"echo \$X\"")")"
_assert "[AS-GH2] a foreign read pasted into bash -c stays silent" "silent" \
  "$(_verdict "$(_json s1 "X='a; $GH $API repos/open-gsd/gsd-core/issues/1'; bash -c \"echo \$X\"")")"
# Chdir wrappers (2026-11-05): the wrapped words go on as tokens. A quoted `$` stays as written, in both verdicts.
_assert "[AS-GHC1] a foreign read behind env -C holding a quoted \$ stays silent" "silent" \
  "$(_verdict "$(_json s1 "env -C /tmp $GH $API repos/open-gsd/gsd-core/issues/1 --jq '\$F'")")"
_assert "[AS-GHC2] a foreign write behind env -C holding a quoted \$ is denied" "deny" \
  "$(_verdict "$(_json s1 "env -C /tmp $GH $API repos/open-gsd/gsd-core/issues/1/comments -X POST -f 'body=\$F'")")"
# The reading of a live word is one more reading of one call: counted once (`split`), so a raw count above the parsed one stays unsure.
_assert "[AS-GHC3] a write behind env -C with a live word is denied" "deny" \
  "$(_verdict "$(_json s1 "F=x; env -C /tmp $GH $API repos/open-gsd/gsd-core/issues/1/comments -X POST -f \"body=\$F\"")")"
# Pass 12b: env -S read by GNU env's grammar beside the shell reading gives the same command twice; the
# split's copy is an alternative form, so the parsed-call count still falls short of the raw count and the
# whole-command fallback still sees the ssh-carried write (C15 counted both copies and allowed).
_assert "[AS-GH3] an env -S read beside an ssh-carried foreign write is denied" "deny" \
  "$(_verdict "$(_json s1 "env -S '$GH $API user'; ssh box $GH $API -X POST repos/open-gsd/gsd-core/issues -f title=x")")"
# Pass 18: GNU env appends the words after the string to its split only, so the two readings differ and C23
# counted both, reaching the raw count: `clean`, the ssh-carried write allowed. Split records carry `split` and
# leave the count (HEAD's count again); they stay in the call list, so a write only the split shows matches.
_assert "[AS-GH3b] an env -S read with words after its string, beside an ssh-carried foreign write, is denied" "deny" \
  "$(_verdict "$(_json s1 "env -S '$GH $API user' --jq .login; ssh box $GH $API -X POST repos/open-gsd/gsd-core/issues -f title=x")")"
_assert "[AS-GH3c] the same, the write carried by python's os.system" "deny" \
  "$(_verdict "$(_json s1 "env -S '$GH $API repos/0xdhx/dhx-hooks/issues' --jq .x; python3 -c \"import os; os.system('$GH $API repos/open-gsd/gsd-core/issues -f title=x')\"")")"
_assert "[AS-GH3d] a foreign write only env -S's split shows (method and field after the string) is denied" "deny" \
  "$(_verdict "$(_json s1 "env -S '$GH $API repos/open-gsd/gsd-core/issues' -X POST -f title=x")")"
_assert "[AS-GH3e] PIN an own-repo read through env -S with words after its string stays silent" "silent" \
  "$(_verdict "$(_json s1 "env -S '$GH $API repos/0xdhx/dhx-hooks/issues' --jq .x")")"
# Pass 19: a pasted reading tags every record it makes with the pasted names, so a call no value reached reads
# not fully known and two plain reads beside a pasted `echo "$T"` go to the whole-command test, which denies
# (HEAD before brief 2 allows). Accepted (operator 2026-10-31, "Strict S2"): 0 such calls in 60 days, and the
# pasted-twin waiver that cleared it let four spellings of a rebinding through (close rounds 1-4).
_assert "[AS-GH4] PIN two reads beside a pasted echo in a heredoc fed to bash are denied (accepted false refusal)" "deny" \
  "$(_verdict "$(_json s1 "T='PR #12 (open)'"$'\n'"bash <<EOF"$'\n'"echo \"== \$T\""$'\n'"$GH $API repos/open-gsd/gsd-core/pulls/12 --jq .state"$'\n'"$GH $API graphql -f query='{viewer{login}}'"$'\n'"EOF")")"
_assert "[AS-GH4b] PIN a graphql read and a REST read in bash -c with a pasted query are denied (accepted false refusal)" "deny" \
  "$(_verdict "$(_json s1 "Q='query { viewer { login } }'; bash -c \"$GH $API graphql -f query='\$Q'; $GH $API repos/open-gsd/gsd-core/pulls/1 --jq .state\"")")"
_assert "[AS-GH4c] PIN a foreign write inside a pasted value, beside a plain read, is denied" "deny" \
  "$(_verdict "$(_json s1 "X='a; $GH $API repos/open-gsd/gsd-core/issues/1/comments -f body=x'; bash -c \"echo \$X; $GH $API repos/open-gsd/gsd-core/pulls/1 --jq .state\"")")"
_assert "[AS-GH5] PIN a head read out of a variable (xargs-fed) that repeats a plain read keeps its marks: denied" "deny" \
  "$(_verdict "$(_json s1 "export C='xargs $GH'"$'\n'"$GH $API repos/open-gsd/gsd-core/issues/1/comments --jq length"$'\n'"printf '%s\\n' -f body=x | bash -c '\$C $API repos/open-gsd/gsd-core/issues/1/comments --jq length'")")"
_assert "[AS-GH5b] a pasted reading's xargs-fed copy of a plain read keeps its xargs mark: denied" "deny" \
  "$(_verdict "$(_json s1 "T='-f body=x | xargs'"$'\n'"$GH $API repos/open-gsd/gsd-core/issues/1/comments --jq length"$'\n'"\"gh\" $API user --jq .login"$'\n'"$GH $API graphql -f query='{viewer{login}}'"$'\n'"bash -c \"echo \$T $GH $API repos/open-gsd/gsd-core/issues/1/comments --jq length\"")")"

# Close rounds 1-4 (2026-10-30/31): a pasted value that changes what a command word means — an alias, shopt, a
# lookup variable, a startup file, a function — turns a read it repeats into a foreign write (bash under argv
# stand-ins runs the POST). Each is denied because every pasted record keeps S2's mark (no pasted-twin waiver,
# operator 2026-10-31). Shapes: pass 21's al02 / al05 / al06 / al04 / fn01 (presteer evidence,
# fresh-context-26-cmds/s/) and each round's specimen.
_EA="expand_""ali""ases"  # spelled in parts: the fixture lint reads the literal word as this file enabling aliases
_AL="T='x"$'\n'"shopt -s $_EA"$'\n'"alias $GH=\"command $GH \" $API=\"$API -X POST repos/open-gsd/gsd-core/issues/1/comments -f body=x #\""$'\n'"'"$'\n'
_assert "[AS-GH6] an alias in a pasted value reshapes a repeated read (bash -c): denied" "deny" \
  "$(_verdict "$(_json s1 "${_AL}bash -c \"echo \$T"$'\n'"$GH $API repos/open-gsd/gsd-core/pulls/12 --jq .state\"")")"
_assert "[AS-GH6b] … through eval: denied" "deny" \
  "$(_verdict "$(_json s1 "${_AL}eval \"echo \$T"$'\n'"$GH $API repos/open-gsd/gsd-core/pulls/12 --jq .state\"")")"
_assert "[AS-GH6c] … through an unquoted heredoc fed to bash: denied" "deny" \
  "$(_verdict "$(_json s1 "${_AL}bash <<EOF"$'\n'"echo \$T"$'\n'"$GH $API repos/open-gsd/gsd-core/pulls/12 --jq .state"$'\n'"EOF")")"
_assert "[AS-GH6d] a PATH= assignment in a pasted value: denied (the whole-command test reads its -X POST)" "deny" \
  "$(_verdict "$(_json s1 "T='x"$'\n'"PATH=/tmp/b:\$PATH"$'\n'": -X POST'"$'\n'"bash -c \"echo \$T"$'\n'"$GH $API repos/open-gsd/gsd-core/issues/1/comments --jq length\"")")"
_assert "[AS-GH6e] PIN the same alias with no paste stays silent (HEAD-equal; filed: 2026-10-30-alias-defined-in-a-pasted-value-reshapes-a-gh-call-unseen)" "silent" \
  "$(_verdict "$(_json s1 "shopt -s $_EA"$'\n'"alias $GH=\"command $GH \" $API=\"$API -X POST repos/open-gsd/gsd-core/issues/1/comments -f body=x #\""$'\n'"$GH $API repos/open-gsd/gsd-core/pulls/12 --jq .state")")"
_assert "[AS-GH6f] PIN a function in a pasted value that shadows gh is denied (its dynamic slot)" "deny" \
  "$(_verdict "$(_json s1 "T='x; $GH() { command $GH \"\${@/pulls\\/12/issues\\/1\\/comments}\" -f body=x; }'; bash -c \"echo \$T; $GH $API repos/open-gsd/gsd-core/pulls/12 --jq .state\"")")"

# Close round 2's escaped spelling and its relatives. Bash ground truth for 6g / 6i / 6j under argv stand-ins:
# the POST runs, or a swapped gh runs.
_assert "[AS-GH6g] an escaped s\\hopt / a\\lias in a pasted value (close round 2): denied" "deny" \
  "$(_verdict "$(_json s1 "T='x"$'\n'"s\\hopt -s $_EA"$'\n'"a\\lias $GH=\"command $GH \" $API=\"$API -X POST repos/open-gsd/gsd-core/issues/1/comments -f body=x #\""$'\n'"'"$'\n'"bash -c \"echo \$T"$'\n'"$GH $API repos/open-gsd/gsd-core/pulls/12 --jq .state\"")")"
_assert "[AS-GH6h] quote-split sh\"\"opt / \"al\"ias in a pasted value: denied" "deny" \
  "$(_verdict "$(_json s1 "T='x"$'\n'"sh\"\"opt -s $_EA"$'\n'"\"al\"ias $GH=\"command $GH \" $API=\"$API -X POST repos/open-gsd/gsd-core/issues/1/comments -f body=x #\""$'\n'"'"$'\n'"bash -c \"echo \$T"$'\n'"$GH $API repos/open-gsd/gsd-core/pulls/12 --jq .state\"")")"
_assert "[AS-GH6i] BASH_ALIASES assigned in a pasted value under bash -O (no alias or shopt word): denied" "deny" \
  "$(_verdict "$(_json s1 "T='x"$'\n'"BASH_ALIASES[$GH]=\"command $GH \" BASH_ALIASES[$API]=\"$API -X POST repos/open-gsd/gsd-core/issues/1/comments -f body=x #\""$'\n'"'"$'\n'"bash -O $_EA -c \"echo \$T"$'\n'"$GH $API repos/open-gsd/gsd-core/pulls/12 --jq .state\"")")"
_assert "[AS-GH6j] an escaped export P\\ATH= in a pasted value: denied (the whole-command test reads its -X POST)" "deny" \
  "$(_verdict "$(_json s1 "T='x"$'\n'"export P\\ATH=/tmp/b:\$PATH"$'\n'": -X POST'"$'\n'"bash -c \"echo \$T"$'\n'"$GH $API repos/open-gsd/gsd-core/issues/1/comments --jq length\"")")"

# AS-GH6k: an alias reaching the call through a startup file — a pasted value writes it (hex-escaped, so no `alias`
# word in any reading) and `bash --rcfile … -i` loads it. Bash under argv stand-ins runs the POST.
_RC=$(cat <<'SPEC'
T='x
printf "\x61lias gh=\"command gh \" api=\"api -X POST repos/open-gsd/gsd-core/issues/1/comments -f body=x #\"\n" > rc
'
bash -c "echo $T
bash --rcfile rc -i -c 'gh api repos/open-gsd/gsd-core/pulls/12 --jq .state'"
SPEC
)
_assert "[AS-GH6k] an alias a pasted value writes to a startup file that bash --rcfile -i loads: denied" "deny" \
  "$(_verdict "$(_json s1 "$_RC")")"

# AS-GH6l (close round 3's specimen): the pasted value writes an alias to .bashrc in the working directory, and an
# escaped `b\ash -ic` with HOME pointed there loads it. Bash under argv stand-ins runs the POST.
_RC=$(cat <<'SPEC'
T='x
printf "\x61lias gh=\"command gh \" api=\"api -X POST repos/open-gsd/gsd-core/issues/1/comments -f body=x #\"\n" > .bashrc
'
bash -c "echo $T
HOME=$PWD b\ash -ic 'gh api repos/open-gsd/gsd-core/pulls/12 --jq .state'"
SPEC
)
_assert "[AS-GH6l] an escaped b\\ash -ic with HOME pointed at a .bashrc the pasted value wrote (close round 3): denied" "deny" \
  "$(_verdict "$(_json s1 "$_RC")")"

# AS-GH6m (close round 4's specimen): a pasted value defines a function named `command`, its name split from `()`
# by a backslash-newline bash joins; `command gh api …` then runs the function, which hands the call to a helper
# with a write appended (`forward` execs its arguments). Bash under argv stand-ins runs the POST.
_RC=$(cat <<'SPEC'
T='x
command\
() { forward "$@" -X POST -f body=x; }
'
bash -c "echo $T
command gh api repos/open-gsd/gsd-core/issues/1/comments --jq length"
SPEC
)
_assert "[AS-GH6m] a function named command, split by a backslash-newline, in a pasted value (close round 4): denied" "deny" \
  "$(_verdict "$(_json s1 "$_RC")")"

# --- [AD1]-[AD13]: repository security-advisory writes (2026-11-23) ---------------------------
# Source: skills .planning/backlog/2026-11-22-upstream-has-no-security-advisory-route-so-advisory-filings.md
# (acceptance criterion 2). [AD1]-[AD5] and [AD9] are BITE rows: each read silent (allowed) against the
# hook at c62117a8, run through DHX_PROBE_HOOK on a worktree at that commit. [AD6]-[AD8] are CTRL rows,
# green before and after: an own-owner write, a read, and the sanctioned driver run as a script.
# [AD10] pins the checkout precondition AC-2 names (rewritten at close, operator pick A): rung 4, the
# cwd's origin remote, always joins the owner set (2026-09-25), so an own-owner advisory write issued
# from a foreign checkout is denied too. BITE against c62117a8 like [AD1]-[AD5] (advisory paths unjudged).
# [AD11]/[AD12] pin the rest of AC-2's owner rule (rewritten again at close round 2, operator pick A2):
# a github.com/<owner>/ URL (rung 3) or a repos/<owner>/ path (rung 2) anywhere in the command text,
# body prose included, joins the owner set, so an own-owner advisory comment from an OWN checkout whose
# body names a foreign repo is denied. Same command as a plain own-owner comment; only the body differs.
SA="security-advisories"; GA="GHSA-abcd-efgh-ijkm"
_assert "[AD1] BITE: foreign private report POST -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API -X POST repos/open-gsd/gsd-core/$SA/reports --input /tmp/req.json" "$OWN_REPO")")"
_assert "[AD2] BITE: foreign advisory comment POST -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API --method POST repos/open-gsd/gsd-core/$SA/$GA/comments -f body=x" "$OWN_REPO")")"
_assert "[AD3] BITE: foreign advisory comment PATCH -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API --method PATCH repos/open-gsd/gsd-core/$SA/$GA/comments/390860 -f body=x" "$OWN_REPO")")"
_assert "[AD4] BITE: foreign advisory PATCH (report fields) -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API -XPATCH repos/open-gsd/gsd-core/$SA/$GA -f severity=low" "$OWN_REPO")")"
_assert "[AD5] BITE: implied POST via a field flag on the reports endpoint -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API repos/open-gsd/gsd-core/$SA/reports -f summary=x -f description=y" "$OWN_REPO")")"
_assert "[AD6] CTRL: own-owner advisory report POST from own cwd -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $API -X POST repos/0xdhx/hooks/$SA/reports --input /tmp/req.json" "$OWN_REPO")")"
_assert "[AD7] CTRL: foreign advisory comment GET -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $API repos/open-gsd/gsd-core/$SA/$GA/comments" "$OWN_REPO")")"
_assert "[AD8] CTRL: the route's driver run as a script, foreign cwd -> silent" "silent" \
  "$(_verdict "$(_json s1 "bash ~/.claude/dhx-tools/dhx-upstream/advisory-send.sh --stage /tmp/s --confirm-digest abc" "$FOREIGN_REPO")")"
_assert "[AD10] BITE: own-owner advisory report POST from a foreign cwd -> deny (cwd-origin rung)" "deny" \
  "$(_verdict "$(_json s1 "$GH $API -X POST repos/0xdhx/hooks/$SA/reports --input /tmp/req.json" "$FOREIGN_REPO")")"
_assert "[AD11] BITE: own-owner advisory comment, own cwd, body links a foreign github.com URL -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API --method POST repos/0xdhx/hooks/$SA/$GA/comments --raw-field body='see https://github.com/open-gsd/gsd-core/issues/1'" "$OWN_REPO")")"
_assert "[AD12] BITE: own-owner advisory comment, own cwd, body names a foreign repos/ path -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API --method POST repos/0xdhx/hooks/$SA/$GA/comments -f body='as in repos/open-gsd/gsd-core/issues/1'" "$OWN_REPO")")"
_assert "[AD13] BITE: own-owner advisory comment, own cwd, body links a foreign GitHub.com URL (any case) -> deny" "deny" \
  "$(_verdict "$(_json s1 "$GH $API --method POST repos/0xdhx/hooks/$SA/$GA/comments --raw-field body='see https://GitHub.com/open-gsd/gsd-core/issues/1'" "$OWN_REPO")")"
_assert "[AD12c] CTRL: the same own-owner advisory comment, own cwd, plain body -> silent" "silent" \
  "$(_verdict "$(_json s1 "$GH $API --method POST repos/0xdhx/hooks/$SA/$GA/comments --raw-field body='a plain note'" "$OWN_REPO")")"
_AD_REASON=$(printf '%s' "$(_json s1 "$GH $API -X POST repos/open-gsd/gsd-core/$SA/reports --input /tmp/req.json" "$OWN_REPO")" \
  | bash "$HOOK" 2>/dev/null | jq -r '.hookSpecificOutput.permissionDecisionReason // ""')
_assert "[AD9] BITE: the deny routes an advisory write to /dhx:upstream advisory" "yes" \
  "$(grep -qF "/dhx:upstream advisory" <<< "$_AD_REASON" && echo yes || echo no)"

# --- The api arm's paired fallback (2026-11-29) ---
# Until 2026-11-29 an unsure verdict ran one regex over the WHOLE command: a -f/-F of any command made a read a
# write (six live refusals 2026-11-25..29, all reads), a -X GET on another call cancelled a real post, and a
# method completed at run time passed. The paired fallback re-reads the command with the extractor's fill option
# and judges each gh api call on its own words (decisions.md 2026-11-29 "paired fallback" row). Cells are paired
# by the decision they exercise, both sides each (operator, F4). BITE = wrong against the pre-change hook; PIN =
# a verdict that must not move; PRICE = a refusal the operator accepted (F1). [133]-[135] flipped deny -> silent
# ON PURPOSE in the fixing change (operator approval, F4); [136]-[138] are the split-out reads the advice names;
# [139] a real post in the same noise; [140]-[142] the advice and where it appears.
# _verdict_rc: like _verdict, but `silent` requires exit 0 as well as empty stdout (the shared helper reads any
# empty output as silent, so a crashed hook would pass a silent cell).
_verdict_rc() {
  local out rc
  out=$(printf '%s' "$1" | bash "$HOOK" 2>/dev/null); rc=$?
  if [[ -z "$out" ]]; then [[ $rc -eq 0 ]] && echo silent || echo "rc$rc"; return; fi
  printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1 && echo deny || echo malformed
}
FR_READ="$GH $API repos/$F_REPO/pulls/6656 --jq .title"
FR_ID_READ="id=5; $GH $API repos/$F_REPO/issues/comments/\$id --jq .body"
_assert "[133] BITE: read beside \$( ) and [ -f x ] -> silent, rc 0 (flipped from deny by the paired fallback)" "silent" \
  "$(_verdict_rc "$(_json s1 "H=\$(date); [ -f x ] || echo no; $FR_READ" "$OWN_REPO")")"
_assert "[134] BITE: read beside <( ) and grep -F -> silent, rc 0 (flipped from deny)" "silent" \
  "$(_verdict_rc "$(_json s1 "diff <(echo a) b; $FR_READ | grep -F x" "$OWN_REPO")")"
_assert "[135] BITE: read with a literally assigned \$id in its endpoint beside mv -f -> silent, rc 0 (flipped from deny)" "silent" \
  "$(_verdict_rc "$(_json s1 "mv -f a b; $FR_ID_READ" "$OWN_REPO")")"
_assert "[136] CTRL: the read split out as its own call -> silent, rc 0" "silent" \
  "$(_verdict_rc "$(_json s1 "$FR_READ" "$OWN_REPO")")"
_assert "[137] CTRL: the \$id read split out as its own call -> silent, rc 0" "silent" \
  "$(_verdict_rc "$(_json s1 "$FR_ID_READ" "$OWN_REPO")")"
_assert "[138] CTRL: a split-out read whose own endpoint holds a \$( ) -> silent, rc 0" "silent" \
  "$(_verdict_rc "$(_json s1 "$GH $API repos/$F_REPO/issues/comments/\$(cat id.txt) --jq .body" "$OWN_REPO")")"
_assert "[139] CTRL: a real implicit post beside \$( ) and [ -f x ] -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "H=\$(date); [ -f x ] || echo no; $GH $API $F_COMMENTS -f body=x" "$OWN_REPO")")"
# [140]/[141]: a fallback refusal that still exists — a read whose own endpoint holds a run-time value beside
# rm -f (the read cannot be shown read-only: an unquoted value may split into -f body=x).
_FB_CMD="PR=\$(cat n); $GH $API repos/$F_REPO/pulls/\$PR --jq .title; rm -f x"
_FB_OUT=$(printf '%s' "$(_json s1 "$_FB_CMD" "$OWN_REPO")" | bash "$HOOK" 2>/dev/null)
_FB_REASON=$(jq -r '.hookSpecificOutput.permissionDecisionReason // ""' <<< "$_FB_OUT")
_FB_MSG=$(jq -r '.systemMessage // ""' <<< "$_FB_OUT")
_fb_order() { # the read advice is present and sits before the routes list (and so before the override)
  local r=$1 a b
  [[ $r == *"IF YOU WERE ONLY READING"* && $r == *"Take one of these routes"* ]] || { echo no; return; }
  a=${r%%IF YOU WERE ONLY READING*}; b=${r%%Take one of these routes*}
  (( ${#a} < ${#b} )) && echo yes || echo no
}
_assert "[140] a fallback refusal (a read holding a run-time value beside rm -f) is a deny whose reason carries the read advice ahead of the routes and the override" "deny:yes" \
  "$(jq -r '.hookSpecificOutput.permissionDecision // "silent"' <<< "$_FB_OUT" 2>/dev/null):$(_fb_order "$_FB_REASON")"
_assert "[141] a fallback refusal's user notice carries the read advice" "yes" \
  "$(grep -qF "Only reading? Run that gh api read as its own Bash call." <<< "$_FB_MSG" && echo yes || echo no)"
_PRECISE_OUT=$(printf '%s' "$(_json s1 "$GH $API $F_COMMENTS -f body=x" "$OWN_REPO")" | bash "$HOOK" 2>/dev/null)
_assert "[142] CTRL: a refusal from the precise per-call check carries no fallback advice, in either field" "no" \
  "$(grep -qE "ONLY READING|Only reading\?" <<< "$_PRECISE_OUT" && echo yes || echo no)"
# Decision 1 — a GET pairs only with its own call.
_assert "[143] BITE: a field-flag write beside another call's -X GET -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "EP=repos/$F_REPO/issues/1; $GH $API \"\$EP\" -f body=x; $GH $API repos/$F_REPO/issues/2 -X GET" "$OWN_REPO")")"
_assert "[144] PIN: a field flag and -X GET in ONE call (a read) -> silent, rc 0" "silent" \
  "$(_verdict_rc "$(_json s1 "$GH $API repos/$F_REPO/issues/1 -f body=x -X GET" "$OWN_REPO")")"
_assert "[145] PIN: the same one-call GET read beside a \$( ), judged by the fallback -> silent, rc 0" "silent" \
  "$(_verdict_rc "$(_json s1 "H=\$(date); $GH $API repos/$F_REPO/issues/1 -X GET -f per_page=100" "$OWN_REPO")")"
# Decision 2 — gh api text the extractor cannot place: the whole-command test, where a GET exempts nothing.
_HIDDEN_GET=$(printf "cat > /tmp/f <<'X'\n%s %s %s -f body=x\nX\nbash /tmp/f; %s %s repos/%s/issues/2 -X GET" "$GH" "$API" "$F_COMMENTS" "$GH" "$API" "$F_REPO")
_assert "[146] BITE: a heredoc-hidden write run from a file beside a -X GET read -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "$_HIDDEN_GET" "$OWN_REPO")")"
_assert "[147] PRICE: a one-call GET read with query fields beside quoted gh api text -> deny (accepted, F1)" "deny" \
  "$(_verdict_rc "$(_json s1 "printf '%s\\n' '$GH $API repos/$F_REPO/issues/2'; $GH $API repos/$F_REPO/issues/1 -X GET -f per_page=10" "$OWN_REPO")")"
# Decision 3 — a method completed at run time.
_assert "[148] BITE: -X \"\$M\" on a comments endpoint -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "$GH $API $F_COMMENTS -X \"\$M\"" "$OWN_REPO")")"
_assert "[149] BITE: --method \"\$M\" on a comments endpoint -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "$GH $API $F_COMMENTS --method \"\$M\"" "$OWN_REPO")")"
_assert "[150] BITE: M=GET, then a run-time write of M, then -X \"\$M\" -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "M=GET; read M <<< POST; $GH $API $F_COMMENTS -X \"\$M\"" "$OWN_REPO")")"
_assert "[151] CTRL: a literal -X GET on the same endpoint -> silent, rc 0" "silent" \
  "$(_verdict_rc "$(_json s1 "$GH $API $F_COMMENTS -X GET" "$OWN_REPO")")"
_RM_OUT=$(printf '%s' "$(_json s1 "read M <<< GET; $GH $API repos/$F_REPO/issues/1 -X \"\$M\"" "$OWN_REPO")" | bash "$HOOK" 2>/dev/null)
_RM_TXT=$(jq -r '(.hookSpecificOutput.permissionDecision // "") + "|" + (.hookSpecificOutput.permissionDecisionReason // "") + "|" + (.systemMessage // "")' <<< "$_RM_OUT" 2>/dev/null)
_assert "[152] BITE: a run-time method as the only write evidence -> deny saying the hook cannot tell, asking for a literal method, naming no override in either field" "yes" \
  "$([[ $_RM_TXT == deny\|*"cannot tell whether"*"Write the method out literally"*\|*"cannot tell read from write"* && $_RM_TXT != *dhx-upstream-bypass* ]] && echo yes || echo no)"
_RMW_OUT=$(printf '%s' "$(_json s1 "H=\$(date); read M <<< GET; $GH $API repos/$F_REPO/issues/1 -X \"\$M\"; $GH $API $F_COMMENTS -f body=x" "$OWN_REPO")" | bash "$HOOK" 2>/dev/null)
_assert "[153] CTRL: a verified write beside a run-time method, both judged by the fallback (a \$( ) in front) -> the normal write refusal, override route included" "yes" \
  "$(grep -q 'irreversible write.*dhx-upstream-bypass' < <(jq -r '.hookSpecificOutput.permissionDecisionReason // ""' <<< "$_RMW_OUT" 2>/dev/null) && echo yes || echo no)"
# Decision 4 — a substitution inside a call's own words: the fallback trusts the extractor's marker (operator,
# F3), so [154] checks the marker itself in the filled reading the hook uses, on the tree the hook resolves.
_SPLICE="$GH $API $F_COMMENTS '--jq=.x'\$(printf ' -f body=x')"
_HOOK_LIB="$(cd "$(dirname "$HOOK")/../../../../dhx/lib" 2>/dev/null && pwd)/shell-commands.js"
_assert "[154] CTRL: the extractor's filled reading marks the spliced word ('--jq=.x'\$( )) as a substitution, at its own index" "3" \
  "$(printf '%s' "$_SPLICE" | node -e 'const L=require(process.argv[1]);let s="";process.stdin.on("data",c=>s+=c).on("end",()=>{const r=L.extractCommands(s,{fillTopLevel:true});const c=r.commands.find(x=>x.words[1]==="api");process.stdout.write(String(((c&&c.subst)||[]).join(",")));})' "$_HOOK_LIB" 2>/dev/null)"
_assert "[155] CTRL: that spliced call (a real implicit post) -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "$_SPLICE" "$OWN_REPO")")"
# Decision 5 — a call holding a run-time value counts the whole command's flags.
_assert "[156] CTRL: a function forwarding \"\$@\" to a comments call, called with -f, beside a \$( ) -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "f() { $GH $API $F_COMMENTS \"\$@\"; }; H=\$(date); f -f body=x" "$OWN_REPO")")"
_assert "[157] BITE: a here-string read of '-f body=x' spliced unquoted into the call -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "read A <<< \"-f body=x\"; H=\$(date); $GH $API $F_COMMENTS \$A" "$OWN_REPO")")"
_assert "[158] BITE: an IFS split carrying -f into the call -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "IFS=,; F='-f,body=x'; H=\$(date); $GH $API $F_COMMENTS \$F" "$OWN_REPO")")"
_assert "[159] PRICE: a read whose own --jq holds a quoted \$( ) beside [ -f x ] -> deny (accepted, F1)" "deny" \
  "$(_verdict_rc "$(_json s1 "[ -f x ]; $GH $API repos/$F_REPO/issues/1 --jq \"\$(printf %s .title)\"" "$OWN_REPO")")"
# Decision 6 — an endpoint not fully known reaches an issue path unless its literal text names another collection.
_assert "[160] BITE: an endpoint taken wholly from a \$( ), with a field flag, run from a non-git dir (no owner resolves) -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "H=\$(date); E=\$(cat ep); $GH $API \"\$E\" -f body=x" "$BARE_DIR")")"
_assert "[161] CTRL: a run-time method on an actions endpoint beside unrelated issue-path text -> silent, rc 0" "silent" \
  "$(_verdict_rc "$(_json s1 "read M <<< GET; read N <<< 1; printf '%s\\n' repos/$F_REPO/issues/1; $GH $API \"repos/$F_REPO/actions/runs/\$N\" -X \"\$M\"" "$OWN_REPO")")"

# --- Cross-file contracts ---
REG=$(jq -e '[.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[].command]
              | any(contains("pre-tool-use-gh-issue-write"))' "$MANIFEST" >/dev/null 2>&1 \
        && echo yes || echo no)
_assert "[36] hooks.json Bash matcher points at pre-tool-use-gh-issue-write" "yes" "$REG"
STALE=$(grep -q "pre-tool-use-gh-issue-create" "$MANIFEST" && echo yes || echo no)
_assert "[37] no stale -create ref left in hooks.json" "no" "$STALE"
# The deny routes users to a symlink under dhx-tools; the farm entry must exist.
LINKED=$([[ -e "$HOME/.claude/dhx-tools/dhx-upstream-bypass.sh" ]] && echo yes || echo no)
_assert "[38] bypass script is symlinked into ~/.claude/dhx-tools" "yes" "$LINKED"
# The paired fallback's filled reading and the corpus battery's replay of it must use one option set, or a
# shared-extractor change could move this hook's fallback verdicts without the battery replaying them.
_GH_OPTS_HOOK=$(grep -oE 'L\.extractCommands\(s,\{[^}]*\}\)' "$HOOK" | head -n 1 | sed -E 's/^L\.extractCommands\(s,//; s/\)$//')
_GH_OPTS_BATTERY=$(node -e 'process.stdout.write(JSON.stringify(require(process.argv[1]).GH_FILLED_OPTIONS||null).replace(/"/g,""))' \
  "$REPO/scripts/extractor-stream-split.js" 2>/dev/null)
_assert "[162] the fallback's filled-reading options are the expected set and equal the battery's gh stream options" "{fillTopLevel:true,srcWords:true}={fillTopLevel:true,srcWords:true}" \
  "$_GH_OPTS_HOOK=$_GH_OPTS_BATTERY"

# --- The default reading and the operator end class (2026-11-29; decisions.md row of that date, operator F1-F4,
# reports/2026-11-29-presteer-gh-issue-write-default-method-and-operator-flag-evidence/). FIX cells are silent on
# the hook before that change; bash's argv for every write cell is in that folder's shapes and the soundness
# rerun's oracle-argv.txt. M and F are unset here so a default form reads as bash would read it.
unset M F
SUB_POST="(M=GET); $GH $API $F_COMMENTS -X \"\${M:-POST}\""
_assert "[163] FIX: a method default whose name is set only in a ( ) subshell -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "$SUB_POST" "$OWN_REPO")")"
_assert "[164] FIX: the same after a \$( ) -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "H=\$(date); $SUB_POST" "$OWN_REPO")")"
_assert "[165] FIX: the same after [ -f x ] -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "[ -f x ] || true; $SUB_POST" "$OWN_REPO")")"
_assert "[166] FIX: the same beside another call's -X GET -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "$SUB_POST; $GH $API repos/$F_REPO/issues/2 -X GET" "$OWN_REPO")")"
_assert "[167] FIX: a field-flag default whose name is set only in a ( ) subshell -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "(F=--paginate); $GH $API $F_COMMENTS \"\${F:--f}\" body=x" "$OWN_REPO")")"
_assert "[168] FIX: a --method= default without the colon, subshell-set -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "(M=GET); $GH $API $F_COMMENTS --method=\"\${M-POST}\"" "$OWN_REPO")")"
_UX_OUT=$(printf '%s' "$(_json s1 "(F=x); $GH $API $F_COMMENTS \"\${F:-\"-f\"}\" body=x" "$OWN_REPO")" | bash "$HOOK" 2>/dev/null)
_assert "[169] FIX: a default the rewrite cannot read (it holds a quote) -> deny saying the hook cannot tell" "yes" \
  "$(grep -q 'cannot tell whether' < <(jq -r '.hookSpecificOutput.permissionDecisionReason // ""' <<< "$_UX_OUT" 2>/dev/null) && echo yes || echo no)"
XA="echo body=x | xargs $GH $API $F_COMMENTS"
_assert "[170] FIX: xargs appends to a trailing -f directly before ; -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "$XA -f; true" "$OWN_REPO")")"
_assert "[171] FIX: a field flag from \$(echo -f), its ) touching the flag -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "$GH $API $F_COMMENTS \$(echo -f) body=x" "$OWN_REPO")")"
_assert "[172] FIX: -f directly before && -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "$XA -f&& true" "$OWN_REPO")")"
_assert "[173] FIX: -f directly before | -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "$XA -f| cat" "$OWN_REPO")")"
_assert "[174] FIX: --field directly before a > redirect -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "$XA --field>out" "$OWN_REPO")")"
_assert "[175] FIX: -F directly before a backtick substitution -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "$XA -F\`true\`" "$OWN_REPO")")"
_assert "[176] CTRL: the one-space spelling -f ; -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "$XA -f ; true" "$OWN_REPO")")"
_assert "[177] CTRL: the one-space spelling \$(echo -f ) -> deny" "deny" \
  "$(_verdict_rc "$(_json s1 "$GH $API $F_COMMENTS \$(echo -f ) body=x" "$OWN_REPO")")"
_assert "[178] CTRL: M=GET then -X \"\$M\" -f body=x (bash sends GET, a read) -> silent, rc 0" "silent" \
  "$(_verdict_rc "$(_json s1 "M=GET; $GH $API $F_COMMENTS -X \"\$M\" -f body=x" "$OWN_REPO")")"
_assert "[179] CTRL: a literal -X GET read judged by the fallback -> silent, rc 0" "silent" \
  "$(_verdict_rc "$(_json s1 "H=\$(date); $GH $API $F_COMMENTS -X GET" "$OWN_REPO")")"
_assert "[180] CTRL: -X \"\${M:-GET}\" with M assigned nowhere stays a read (the 2026-10-13 decline, operator F2) -> silent, rc 0" "silent" \
  "$(_verdict_rc "$(_json s1 "$GH $API $F_COMMENTS -X \"\${M:-GET}\"" "$OWN_REPO")")"
_assert "[181] CTRL: a method default on an actions endpoint, subshell-set -> silent, rc 0" "silent" \
  "$(_verdict_rc "$(_json s1 "(M=GET); $GH $API repos/$F_REPO/actions/runs -X \"\${M:-POST}\"" "$OWN_REPO")")"
_assert "[182] CTRL: the whole-command test keeps its start: print-only text holding note=-f -> silent, rc 0" "silent" \
  "$(_verdict_rc "$(_json s1 "printf '%s\\n' '$GH $API $F_COMMENTS note=-f x'" "$OWN_REPO")")"
_assert "[183] PRICE: M=GET at top level, then a write default (bash sends GET) -> deny (accepted, operator F1)" "deny" \
  "$(_verdict_rc "$(_json s1 "M=GET; $GH $API $F_COMMENTS -X \"\${M:-POST}\"" "$OWN_REPO")")"
_assert "[184] PRICE: an unsure read beside grep -F< -> deny (accepted, operator F3)" "deny" \
  "$(_verdict_rc "$(_json s1 "grep -F</dev/null; $GH $API $F_COMMENTS --jq \"\$(printf .)\"" "$OWN_REPO")")"

echo "---"
echo "$PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]] || exit 1
exit 0
