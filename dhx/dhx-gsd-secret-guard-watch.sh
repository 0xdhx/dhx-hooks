#!/usr/bin/env bash
# dhx-gsd-secret-guard-watch.sh — posture check, run hourly by scripts/dhx-posture-watch.sh (a user
# systemd timer), which turns its verdict into ONE hub alert. Watches the ONE third-party guard the
# secret-file class depends on. Not a SessionStart child since 2026-11-21 (docs/decisions.md row).
# Patterns: HP-012 (settings.json registration hot-reloads, so the live file is the truth)
#
# --- The verdict contract (shared with the other two posture checks) ---
#   exit 0, stdout empty      decided: healthy           -> the driver closes any open alert
#   exit 0, stdout non-empty  decided: a bad state; stdout is the alert (line 1 = its title)
#   exit 3, stdout empty      could not decide (no jq, no baseline, settings unreadable, a sha tool
#                             missing, DHX_SKIP_GSD_GUARD_WATCH=1) -> the driver leaves the alert as it was
# It keeps NO state. Until 2026-11-21 it claimed a once-per-state `mkdir` marker and then wrote the alert
# to stderr, where a SessionStart hook's output reaches nobody: the marker said "seen" for an alert no
# one received (a real SHA-change alert was lost that way on 2026-11-03). Whether an alert was delivered
# is now the hub's to know, never this file's.
#
# --- Why this file exists ---
# Two guards split the credential surface and only one of them is ours:
#   dhx-key-read-guard.js   — SSH private keys + AWS credentials, on Read|Grep|Bash.
#                             Ours, sha-pinned, deliberately detached from /gsd:update.
#   gsd-secret-read-guard.js — the SECRET-FILE class, on Read|Grep|Bash. GSD's. Vendored
#                             by /gsd:update, which replaces it wholesale, and registered
#                             in the live settings.json rather than the dhx plugin manifest.
# The permissions deny list names the secret-file class on the READ tool only, and since
# CC 2.1.273 removed the `denyRulesUnjudged` circuit a Read() deny is defeated by a path
# the model builds at runtime anyway. So on the BASH path — `cat`, `grep`, a heredoc, a
# subshell — the GSD guard is not the belt-and-braces layer. It is the only layer.
# Nothing watched whether it still existed, was still registered, or still fired.
#
# `scripts/vendor-dhx-key-read-guard.py` asserts a sha, but asserts it about the parser it
# COPIED, at the moment of copying: provenance of the copy, not liveness of the original.
# A guard deleted or narrowed by a later /gsd:update passes that assertion trivially,
# because the assertion is not running.
#
# --- What this checks, and what each check can actually fail ---
#   1. PRESENT     — the guard file exists. /gsd:update dropping it is the loud case.
#   2. REGISTERED  — the live settings.json (resolved through $CLAUDE_CONFIG_DIR, never
#                    the possibly-inactive ~/.claude copy) still routes PreToolUse to it.
#   3. MATCHER     — the matcher still covers Bash. This is the QUIET case and the reason
#                    a presence check alone would not have been enough: a matcher narrowed
#                    from `Read|Grep|Bash` to `Read` leaves the file present, the sha
#                    unchanged, every disk-level check green, and the Bash path bare.
#   4. SHA         — the bytes match the recorded baseline. A changed sha is not by itself
#                    a defect; it means "third-party security code changed under you, go
#                    re-run the behavioural probe and re-record deliberately".
#   5. INTERPRETERS — every absolute `/.../bin/node` pinned anywhere in the live settings
#                    file still exists and is executable. The GSD hooks hard-pin nvm
#                    versions (v22.22.2, v24.14.1 as of 2026-09-20); `nvm uninstall` or an
#                    `nvm prune` removes the directory and every hook registered through it
#                    STOPS EXECUTING SILENTLY. Nothing else watches this.
#                    SCOPE NOTE, because this is wider than the file name suggests: the
#                    interpreter is a precondition for the very guard this file watches —
#                    it is invoked through `gsd-node-runner.sh <abs-node> <guard>` — so the
#                    check would be needed here even if it covered nothing else. Having read
#                    the settings file already for check 2, enumerating the rest is free.
#                    MATCHED ANYWHERE IN THE COMMAND, not just at the front: the secret
#                    guard's own node path is the runner's FIRST ARGUMENT, not the command's
#                    first token, so a leading-token scan would miss precisely the one that
#                    matters most here.
#
# --- What this CANNOT check, stated so the green is not over-read ---
# None of the four proves CC actually ROUTES a PreToolUse event into the guard in this
# process. Registration is a declaration; routing is behaviour. Only firing the guard and
# observing the refusal covers that, which is tests/probes/probe-gsd-secret-guard-watch.sh
# § LIVE BEHAVIOURAL arms — and even those prove the guard refuses WHEN INVOKED, not that
# CC invokes it. A sha match proves bytes, never wiring. Do not let this child retire the
# behavioural probe.
#
# --- One alert per bad state, judged afresh every run ---
# The driver keys the hub alert on a digest of this output, so a DIFFERENT bad state closes the old
# alert and opens a new one, a steady one stays one open alert (the hub, not this file, de-duplicates),
# and a return to health closes it. The good state prints nothing.
#
# Suppression: DHX_SKIP_GSD_GUARD_WATCH=1 (reads as "could not decide": an open alert stays open)
# Fixture hooks (probe-only): DHX_GSD_GUARD_PATH, DHX_GSD_GUARD_BASELINE, DHX_GSD_GUARD_SETTINGS

set -uo pipefail   # NOT -e: every failure must reach an explicit verdict

UNDECIDED=3
[ "${DHX_SKIP_GSD_GUARD_WATCH:-0}" = "1" ] && exit "$UNDECIDED"
command -v jq >/dev/null 2>&1 || exit "$UNDECIDED"

GUARD="${DHX_GSD_GUARD_PATH:-$HOME/.claude/hooks/gsd-secret-read-guard.js}"
# The baseline ships with the hooks: the copy beside this script in the delivered tree.
BASELINE="${DHX_GSD_GUARD_BASELINE:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../config/gsd-secret-guard-baseline.json}"
SETTINGS="${DHX_GSD_GUARD_SETTINGS:-$(readlink -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" 2>/dev/null)}"

[ -r "$BASELINE" ] || exit "$UNDECIDED"   # no baseline -> nothing to compare against
EXPECT_SHA=$(jq -r '.sha256_16 // empty' "$BASELINE" 2>/dev/null || true)
BASENAME=$(jq -r '.guard_basename // empty' "$BASELINE" 2>/dev/null || true)
[ -n "$EXPECT_SHA" ] && [ -n "$BASENAME" ] || exit "$UNDECIDED"
# Registration, matcher and interpreters are read from the live settings file; one that cannot be
# read is not evidence the guard is unregistered.
[ -n "${SETTINGS:-}" ] && [ -r "$SETTINGS" ] || exit "$UNDECIDED"

# 1. present + 4. sha
PRESENT=no; SHA=none
if [ -f "$GUARD" ]; then
  PRESENT=yes
  if command -v sha256sum >/dev/null 2>&1; then SHA=$(sha256sum "$GUARD" 2>/dev/null | cut -c1-16)
  elif command -v shasum  >/dev/null 2>&1; then SHA=$(shasum -a 256 "$GUARD" 2>/dev/null | cut -c1-16)
  else exit "$UNDECIDED"   # no digest tool: the sha cannot be judged
  fi
  [ -n "$SHA" ] || SHA=unreadable   # present but unreadable: CC cannot run it either -> a bad state
fi

# 2. registered + 3. matcher. Read the LIVE settings file, and read the MATCHERS of the
# entries that actually name this guard — not merely whether the string occurs somewhere.
MATCHER=$(jq -r --arg b "$BASENAME" '
    [ .hooks.PreToolUse // [] | .[]
      | select( any(.hooks[]?.command // ""; contains($b)) )
      | .matcher // "*" ] | unique | join(",")' "$SETTINGS" 2>/dev/null) || exit "$UNDECIDED"
REGISTERED=no; [ -n "$MATCHER" ] && REGISTERED=yes

# Bash coverage: `*` counts (it matches every tool), otherwise the token must appear.
COVERS_BASH=no
case "$MATCHER" in
  *'*'*)    COVERS_BASH=yes ;;
  *Bash*)   COVERS_BASH=yes ;;
esac

# 5. pinned interpreters. Any absolute path ending in /bin/node, wherever it appears in a
# registered hook command, judged PER COMMAND. A command that tests its candidates itself — GSD's
# fallback chain `for n in "<nvm>/bin/node" "$(command -v node)" /usr/local/bin/node /usr/bin/node;
# do [ -x "$n" ] && … break; done` — runs when ANY candidate is executable, so it has lost its
# interpreter only when none is (until 2026-11-21 every candidate counted alone, and a missing
# /usr/bin/node fallback read as INTERPRETER GONE while the chain's first pin ran). Any other command
# needs every path it names. Sorted+deduped so the alert text is stable across jq ordering.
MISSING=()
_chain_re='for [A-Za-z_][A-Za-z0-9_]* in .*; do \[ -x "\$'
while IFS= read -r -d '' cmd; do
  mapfile -t nodes < <(grep -oE '/[^"'"'"'[:space:]]*/bin/node' <<<"$cmd" | sort -u)
  [ "${#nodes[@]}" -gt 0 ] || continue
  gone=() live=0
  for n in "${nodes[@]}"; do if [ -x "$n" ]; then live=1; else gone+=("$n"); fi; done
  [[ "$cmd" =~ $_chain_re ]] && [ "$live" = 1 ] && continue
  MISSING+=("${gone[@]+"${gone[@]}"}")
done < <(jq -j '.hooks[]?[]?.hooks[]?.command // empty | (., "\u0000")' "$SETTINGS" 2>/dev/null)
MISSING_NODES=""
[ "${#MISSING[@]}" -gt 0 ] && MISSING_NODES=$(printf '%s\n' "${MISSING[@]}" | sort -u | paste -sd' ' -)

HEALTHY=no
if [ "$PRESENT" = yes ] && [ "$REGISTERED" = yes ] && [ "$COVERS_BASH" = yes ] \
   && [ "$SHA" = "$EXPECT_SHA" ] && [ -z "$MISSING_NODES" ]; then HEALTHY=yes; fi

[ "$HEALTHY" = yes ] && exit 0                       # good state: decided, nothing to say

# --- the alert (stdout; the driver sends it to the hub, line 1 as the title) ---
LABELS=()
[ "$PRESENT" = no ] && LABELS+=("ABSENT")
[ "$PRESENT" = yes ] && [ "$REGISTERED" = no ] && LABELS+=("UNREGISTERED")
[ "$REGISTERED" = yes ] && [ "$COVERS_BASH" = no ] && LABELS+=("BASH UNCOVERED")
[ "$PRESENT" = yes ] && [ "$SHA" != "$EXPECT_SHA" ] && LABELS+=("SHA CHANGED")
[ -n "$MISSING_NODES" ] && LABELS+=("INTERPRETER GONE")
labels=$(printf '%s, ' "${LABELS[@]}"); labels=${labels%, }
echo "GSD secret-read guard: ${labels}"
echo "It is the only cover for the secret-file class on the Bash path."
[ "$PRESENT"    = no  ] && echo "  ABSENT:       $GUARD does not exist. /gsd:update most likely removed it."
[ "$PRESENT"    = yes ] && [ "$REGISTERED" = no ] && \
  echo "  UNREGISTERED: the file exists but no PreToolUse entry in $SETTINGS names it."
[ "$REGISTERED" = yes ] && [ "$COVERS_BASH" = no ] && \
  echo "  BASH UNCOVERED: registered on matcher '$MATCHER', which does not include Bash. The file and its sha look fine; the Bash path is not guarded."
[ "$PRESENT" = yes ] && [ "$SHA" != "$EXPECT_SHA" ] && [ "$SHA" != unreadable ] && \
  echo "  SHA CHANGED:  $SHA, baseline $EXPECT_SHA. Third-party security code changed under you."
[ "$PRESENT" = yes ] && [ "$SHA" = unreadable ] && \
  echo "  SHA CHANGED:  the guard file cannot be read, so its bytes match nothing."
[ -n "$MISSING_NODES" ] && \
  echo "  INTERPRETER GONE: $MISSING_NODES -- pinned in the live settings file but not executable. Every hook registered through it, security guards included, silently stops running. Usual cause: nvm uninstall or nvm prune."
echo "  Consequence: secret-file reads issued through Bash (cat, grep, a heredoc, a subshell) are unguarded. dhx-key-read-guard.js still covers SSH keys and AWS credentials; it does NOT cover the secret-file class."
echo "  The permissions deny list is not a fallback here: it names that class on the Read tool only, and since CC 2.1.273 a Read() deny is defeated by a runtime-constructed path."
echo "  Do: bash ~/repos/hooks/tests/probes/probe-gsd-secret-guard-watch.sh   (fires the LIVE guard; a sha match proves bytes, not that it still refuses)"
echo "  Then re-record deliberately: ~/repos/hooks/config/gsd-secret-guard-baseline.json, and commit it (the watch reads the deployed copy)"
echo "  The alert closes by itself on the first hourly run that finds the guard healthy."
exit 0
