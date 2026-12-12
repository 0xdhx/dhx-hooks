#!/usr/bin/env bash
# probe-updatedinput-producer-disjointness.sh
#
# Backs the 2026-08-23 decisions.md row "PreToolUse:Bash updatedInput producers
# made structurally disjoint (head-anchored classifiers + compound bail widened
# to bare `&`, `(`, `)` and NEWLINE)" and
# closes acceptance criterion 2 of
# `.planning/backlog/shipped/2026-08-18-pretooluse-bash-updatedinput-producer-race.md`.
#
# THE PREMISE THIS GUARDS
# -----------------------
# CC resolves competing `hookSpecificOutput.updatedInput` returns from
# same-matcher PreToolUse hooks in COMPLETION ORDER — the last hook process to
# finish wins, nondeterministically. Verified by direct source read of the CC
# 2.1.241 bundle: the PreToolUse runner consumes per-hook async generators via an
# unbounded `Promise.race` merge (`rOi`, called with no concurrency argument) and
# both consumers do a bare reassignment per `hookUpdatedInput` event. Manifest
# order in hooks.json decides NOTHING for spawned command hooks, so "documented
# precedence via ordering" is not an available remedy. Full chain with symbols:
# the brief's § Resolution of the semantics (2026-08-23).
# Re-read on CC 2.1.327 (2026-11-18), after 2.1.326's changelog "updatedInput is
# kept when more than one hook answers": still completion order. The merge (`Fzt`,
# 2.1.325's `BNt` up to names) is the same unbounded `Promise.race` for command
# hooks (only prompt/agent hooks take the slotted path), and each hook's result is
# emitted as before. The consumer changed: it remembers the last rewrite carried by
# an `allow`/`ask` answer and, when a LATER `allow`/`ask` answer carries none,
# re-emits it after the loop (`isKept`) instead of letting the bare decision erase
# it. A deny, an ask with a host display, or a later decision-less rewrite drops
# the remembered one. So a decision-only `allow` that finishes last no longer
# drops a rewrite, but two REWRITES still race: last completed rewrite wins,
# replacing the earlier one wholesale, and this probe's invariant is unchanged.
#
# And because `updatedInput` REPLACES the whole tool-input object rather than
# merging (HP-041), the losing producer's rewrite does not degrade — it vanishes
# wholesale, silently. A memory cap losing that race to an output reducer means a
# runaway pytest runs UNCAPPED with no signal that anything was dropped.
#
# The remedy shipped is STRUCTURAL, not a pairwise yield: every producer
# classifies at the COMMAND HEAD, so two producers can only collide if they claim
# the same head. No hook carries knowledge of any other hook. This probe is what
# keeps that true.
#
# ONE PRODUCER SINCE 2026-10-02. The output reducer (dhx-pkg-install-filter.sh)
# moved to PostToolUse `updatedToolOutput` — it no longer touches the command —
# so dhx-pytest-cgroup-cap.sh is the only registered input producer and the
# disjointness assertion currently holds by construction. The probe stays because
# the next input rewriter is swept in the moment it is registered, and the install
# rows stay because they are exactly the shapes an install-side rewriter would
# claim (docs/decisions.md 2026-10-02 "pkg-install reducer moves to PostToolUse").
#
# INVARIANT: no single Bash command may draw an `updatedInput` rewrite from more
# than one hook registered on the PreToolUse:Bash matcher. If this reds, the
# completion-order race is LIVE again for the named command — fix the classifier
# that over-matched; do not delete the corpus row.
#
# WHAT IT DOES
# ------------
# 1. Enumerates the PreToolUse:Bash hooks FROM the plugin manifest at runtime
#    (never a hardcoded producer list), so a future third rewriter is swept in
#    automatically the moment it is registered — under ANY matcher style that
#    routes Bash calls: exact `"Bash"`, an alternation member (`"Bash|BashOutput"`,
#    `"Edit|Bash"`), a matcher-less entry, or `"*"`. Exact-string matching alone
#    was a round-3 false-green; see the selector comment below. Decision-only
#    guards cost nothing here: they simply never emit `updatedInput`.
# 2. Feeds each corpus command to EVERY enumerated hook as a real PreToolUse
#    payload on stdin, and records which ones claim it. The HOOK is the unit under
#    test — the classifiers are never re-implemented here, because a copied regex
#    would drift from the thing it claims to describe. No hook is excluded on any
#    heuristic: an earlier version enrolled only hooks whose OWN source spelled
#    `updatedInput` on a non-comment line, and adversarial review broke it by
#    registering a rewriter that emitted through a sourced helper — the split
#    classed it decision-only, and the probe went green while an all-hooks run
#    found five real `pnpm`/`yarn` overlaps. Enrollment by source-text heuristic is
#    therefore banned here; the only cost it ever bought was ~1.7s.
# 3. FAILS on any command claimed by two or more producers.
#
# The corpus carries every command measured OVERLAPPING on 2026-08-23, in three
# families. All three are the SAME root cause wearing different clothes: the two
# classifiers disagreed about where a command head is.
#   (A) separator disagreement — `pip install six & pytest`. is_pytest split
#       segments on bare `&`/`(`/`)`; the reducer's compound bail-list carried
#       `&&` but not `&`. Realistic, and the reducer's rewrite of such a command
#       was independently wrong (it summarized pytest's output as install noise).
#   (B) install token in ARGUMENT position — `pytest tests/ pip install`,
#       `pytest --rootdir=/x/npm i`. The reducer matched an install token
#       anywhere space/slash-anchored while the cap matched only at segment
#       heads, so any pytest-headed command carrying such a token drew both.
#   (C) NEWLINE as a separator — `$'pytest\npip install six'`. Found by
#       adversarial review OF the (A)+(B) fix, which is the point worth
#       remembering: head-anchoring alone did not close the class, because
#       `grep -E` anchors `^` at every LINE start, not at the start of the
#       string. A head-anchored matcher therefore still claimed an install on
#       line 2 of a command whose real head was `pytest`. ~Half of all Bash tool
#       calls in the operator's transcript corpus are multi-line, so this was a
#       mainstream shape held disjoint only by the coincidence that nobody had
#       yet split an install and a pytest across two lines of one call.
#
# LIVENESS: a disjointness assertion passes trivially if nothing produces at all
# (a fail-open host, a broken classifier, a renamed script). So the probe also
# asserts that every hook whose own source identifies it as a rewriter actually
# produced at least once. This is a per-hook check and deliberately not a count:
# a bare `>= 2` threshold clears with three rewriters registered and one failing
# open silently, which is precisely the case the rule exists for. A vacuous green
# would be worse than a red.
#
# Static source-text capability survives HERE and only here — as the roster for
# this assertion, never as an enrollment filter for the sweep above. The failure
# modes it must be read against are distinct: a source-identified rewriter that
# emits nothing is either failing open on this host, OR is a newly registered
# producer for which nobody has added corpus rows yet. The second case is meant
# to hard-red: rows are the deliverable, not an optional extra.
#
# Run: bash tests/probes/probe-updatedinput-producer-disjointness.sh

# SUITE_TIMEOUT: 180   (a STALL bound, not a speed target. 104 corpus rows x 8
#   hooks = 832 serial `bash` spawns. Measured 2026-10-10: idle median 5.1 s (10
#   quiet-gated runs, 5.07-5.44); under synthetic busy loops 29.7 s at 32 loops
#   (load1 19.9), 34.9 s at 64 (load1 37.2), 42.8 / 47.3 s at 128 (load1 89.2 /
#   86.7). The worst figure seen is 142.7 s at a PEER load of 147-162 (2026-10-10
#   04:05Z), which fork-heavy peers produce and busy loops do not. 180 s covers
#   that 1.26x and the 128-loop max by 3.8x, and is 35x the idle median: what it
#   exempts is oversubscription, never a hang — a hung run still dies at 180 s)
# SAFE_FOR_LIVE: yes   (read-only: drives the in-repo hooks as subshells with
#   synthetic stdin and cwd=/tmp; the two producers only PRINT a rewritten command
#   string and never execute it; no fixtures, no repo/config/cache writes)
# LIVE_RUNTIME: no   (verdict depends only on in-repo hook sources + the in-repo
#   plugin manifest; no gsd-core surface is read, so an upstream install cannot
#   flip it)

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
MANIFEST="$ROOT/dhx-plugin/plugins/dhx/hooks/hooks.json"

PASS=0; FAIL=0
ck() { if [ "$1" -eq 0 ]; then printf 'OK   %s\n' "$2"; PASS=$((PASS+1)); else printf 'FAIL %s\n' "$2"; FAIL=$((FAIL+1)); fi; }
die() { printf 'FAIL %s\n' "$1"; echo "0 passed, 1 failed"; exit 1; }

command -v jq >/dev/null 2>&1 || die "jq is required to enumerate the manifest"
[ -f "$MANIFEST" ] || die "plugin manifest not found: $MANIFEST"

# --- Enumerate producers from the manifest -----------------------------------
# Registered command strings look like:
#   bash "$HOME/.claude/hooks/<script>"          -> $ROOT/dhx/<script>, else the plugin dir's
#                                                  dispatcher $ROOT/dhx-plugin/plugins/dhx/hooks/<script>
#   bash "${CLAUDE_PLUGIN_ROOT}/hooks/<script>"  -> $ROOT/dhx-plugin/plugins/dhx/hooks/<script>
# Resolving to the IN-REPO source (not the ~/.claude symlink) keeps the probe
# hermetic and makes it test what is committed, not what happens to be installed.
# MATCHER SELECTION — mirrors CC's OWN routing routine, not the manifest's syntax.
# ------------------------------------------------------------------------------
# The routine is a five-function cluster (read from CC 2.1.281, 2026-09-23; first
# derived from 2.1.241, restructured by 2.1.273), plus from 2.1.296 the compile
# function, plus (fingerprint v6, 2026-10-31) the dispatch gate below. Minified names
# change every build, so they are given as ROLES —
# tests/probes/lib/cc-matcher-routing-fingerprint.py resolves each by literal anchor
# and `--raw <build>` prints the current text:
#   caller      keeps a hook when `tool_name === void 0 || !matcher ||
#               router(tool_name, normalizer(event, matcher), PERMISSIVE.has(event),
#                      aliases, void 0, tool_input)` — and PERMISSIVE CONTAINS
#               "PreToolUse", so the comma/space branch is always live here.
#               2.1.316 (read 2026-10-30): the caller is a predicate factory,
#               `return tool => router(tool, normalizer(event, matcher), …)`; the
#               `tool_name === void 0 || !matcher` test moved to its callers, and the
#               per-hook selection in getMatchingHooks calls the router through its own
#               entry (`tool === void 0 || !matcher || router(…)`, same arguments). Bash
#               routing is unchanged.
#               2026-10-31: that entry is the DISPATCH GATE every settings / plugin hook
#               passes, and it has been a function of its own since at least 2.1.301
#               (`HVr` … 2.1.316 `Qxn`, identical up to names); the caller above serves
#               only CC's other matcher paths. Fingerprint v6 hashes the gate as role D.
#               Its two match-all arms against this mirror, checked on 2.1.316's `Qxn`:
#               `!matcher` (undefined, null, false, "") is `routes_bash`'s
#               `.matcher // ""` -> "" -> true; `tool === void 0` never applies, since a
#               Bash call carries its tool name. The mirror agrees; no change. NEW beside it: a hook whose matcher misses the
#               tool's own name but meets one of its OTHER names is routed too, tagged
#               `throughFamilyOnly`. The other names are MCP former names and, for a
#               Monitor call with a string `command` (PreToolUse / PermissionRequest
#               only), "Bash" — so every Bash-routed hook below also runs on Monitor
#               commands, seeing tool_name "Bash". Rewrite-inert: for such a hook CC
#               clears `updatedInput` and drops `allow` before applying any decision, so
#               no two producers can race on a Monitor command and the enumeration
#               needs no Monitor arm.
#               2.1.330 (read 2026-11-21): getMatchingHooks gained a pre-filter before the
#               dispatch gate. When the call's tool name is REPL, Eval or Poll (and a
#               print-mode output format is set, and the tool_use_id is not a plugin's), a
#               hook is kept only if its matcher names that tool as a word (REPL and Eval
#               stand for each other), or its matcher would not match an arbitrary name
#               (`NoSuchTool`: a specific matcher, left to the gate), or one of its `if`
#               conditions names it, or it is internal (plus PostToolUse carve-outs); so a
#               match-all matcher ("", "*", ".*") stops running on those three tools in
#               print mode. It only narrows, and only for those names: a Bash
#               call never sets the filter's tool, so Bash routing is unchanged and the
#               mirror needs no change.
#               2.1.333 (read 2026-11-30): the dispatch gate tests the router once per name
#               in `namesOf(name, matcher)` (`gSa`), true if any matches. For a
#               SubagentStart / SubagentStop event that list holds a plugin agent's short
#               and plugin-qualified type. It drops the asked name only when the matcher
#               holds `(?!`, `(?<!` or `[^`; no Subagent* matcher here does. Every other
#               event gets `[name]`, so Bash routing is unchanged, and so is the mirror.
#   normalizer  strips a trailing [1m]/[2m] for Pre/PostModelSwitch only.
#   router      (tool, matcher, permissive, aliases, _, tool_input):
#
#     if (!matcher || matcher === "*") return true;
#     let members = splitter(matcher, permissive, aliases),
#         fam = alias(tool, _, tool_input);
#     if (members !== void 0) return members.includes(tool) || fam.some(f => members.includes(f));
#     try { let re = compile(matcher); if (re.test(tool)) return true;
#           /* + family names, CLI-owned and stand-in MCP family names, name variants,
#              tool_input-derived names */ return false }
#     catch (e) { if (e instanceof CloudMatcherError) throw e; return false }
#
#               2.1.318 (read 2026-11-03): CC added the alias Eval -> REPL, behind a flag
#               (the alias table is `flag() ? {...legacy, Eval: "REPL"} : legacy`), and
#               two router arms that apply only to the names Eval / REPL (the predicate
#               is `(name === "Eval" || name === "REPL") && name is an alias key`). The
#               splitter path also matches when the matcher's members, split WITHOUT alias
#               expansion, contain the tool's literal name; the variant loop skips such a
#               variant unless the matcher names it as a word. The tool lookup prefers
#               the tool whose exact name is "Eval" over the REPL tool that lists it as
#               an alias. No alias maps to Bash and "Bash" is neither name, so Bash
#               routing is unchanged; no manifest or settings matcher names Eval or REPL.
#
#   compile    (2.1.296+; through 2.1.295 the router called `new RegExp(matcher)` inline
#               and had a bare catch). Read from its 2.1.296 definition, 2026-10-09:
#               `if (!diskless()) return new RegExp(matcher)`, where diskless() is
#               `host.launchOptions.diskless()`, a launch-option boolean that defaults to
#               false. Only in a diskless session does it use CC's own linear-time regex
#               subset (literals, `.`, classes, groups, `|`, `* + ?`, `^ $ \b \B`, an
#               optional leading `^(?!…)`), searched unanchored like RegExp.test. There
#               it throws CloudMatcherError for a matcher outside that subset, and for a
#               tested name over 512 chars. (Through 2.1.317 any matcher over 2048 chars
#               threw; from 2.1.318 the subset engine reads one inside the subset up to 16384
#               chars, so only a matcher outside the subset, or longer, throws.)
#               2.1.325 (read 2026-11-15): the tested-name limit is per matcher, a work
#               budget `min(512, floor(6*(len+1)*513 / compiled.size) - 1)`, where it was
#               a flat 512; diskless only, the `new RegExp` branch is byte-identical, so
#               Bash routing is unchanged. The router rethrows
#               that error; what its callers do with it was not read. Not mirrored, and
#               nothing to mirror: this probe models a local session, which takes the
#               `new RegExp` branch, and every PreToolUse matcher in the manifest takes
#               the splitter path, which never compiles a regex. Since fingerprint v3
#               (2026-10-10) compile's body is IN the fingerprinted cluster and its gate is
#               pinned to diskless(), so a change to either reds
#               probe-cc-matcher-routing-fingerprint.sh. The regex subset engine itself,
#               reached only on the diskless branch, is not fingerprinted.
#
#   splitter    if (!(permissive ? /^[a-zA-Z0-9_|, -]+$/ : /^[a-zA-Z0-9_|]+$/).test(m)) return;
#               return m.split(permissive ? /[|,]/ : "|").map(s => s.trim())
#                       .filter(Boolean).flatMap(s => <alias-expand>(s, aliases));
#   alias       the tool's family names (hookMatcherFamilyNames) or an input-derived name.
#               The helpers read three module tables directly: legacy tool names,
#               family parent, family child by verb. 2.1.304-2.1.307 passed them as one
#               defaulted `opts` argument; 2.1.309 dropped it (read 2026-10-23: the tables
#               are byte-identical to 2.1.307's, each helper is 2.1.307's body with its
#               table bound, and no 2.1.307 caller passed anything but the default).
#               Since 2.1.304 an MCP tool whose mcpInfo.cliOwned is true also matches by
#               its family names on both paths; since 2.1.310 so does one whose
#               mcpInfo.standsInForBuiltIn is true (one predicate tests both). Read
#               2026-10-24: CC sets that flag only on the Artifacts MCP server's tools in a
#               self-hosted-runner child session, and their family names are Artifact,
#               ArtifactComments, ArtifactData and ArtifactCheck. That only widens, and only
#               for MCP tools, so Bash routing is unchanged and there is nothing to mirror.
#               The tables, the helpers and the predicate sit OUTSIDE the fingerprinted
#               cluster.
#
# Any change to that cluster reds probe-cc-matcher-routing-fingerprint.sh, which is the
# cue to re-read it and re-check the two properties below.
#
# Two properties any selector here MUST reproduce, both of which cost us a review
# round when guessed instead of read:
#   1. The "simple" fast path splits on `|` AND `,`, and TRIMS each member — so
#      "Bash, Edit" and "Bash | Edit" both route Bash.
#   2. Anything not matching that character class falls through to an UNANCHORED
#      `new RegExp(matcher).test("Bash")`. So ".*", "Bash.*", "^Bash$", "Ba.h" and
#      "(Bash|Edit)" all route Bash — and CC's own diagnostics RECOMMEND the regex
#      style ("To match all tools from this server, use `mcp__...__.*`"), so this
#      is the encouraged form, not an exotic one.
#
# THE LESSON, earned across three review rounds and stated once: every "the probe
# sweeps it in automatically" claim is really a claim about the ENUMERATION, and an
# enumeration narrower than the platform's own routing is a FALSE GREEN. Audit what
# CC routes — from CC source — never what the manifest string looks like. Two
# earlier selectors (exact-equality, then hand-rolled alternation) each shipped a
# demonstrable false green for exactly this reason.
#
# Conservative by construction: the splitter additionally alias-expands each member,
# the simple path also accepts the tool's family names, and the regex path also tests
# family names, name variants and tool_input-derived names. All of these can only
# WIDEN what CC routes, never narrow it, so
# mirroring the core without alias expansion under-enrolls at worst — and this
# probe's failure direction for under-enrollment is a missed sweep, so if a live
# alias-routed rewriter ever appears, widen this to match.
#
# HOOKS WITH NO `command` (2026-10-14, XR-43 plan 43-17). A `type: "http"` hook has a
# `url`, not a `command`, and this probe can only DRIVE a hook it can spawn. But CC
# parses an http hook's 2xx JSON body exactly like a command hook's stdout, so an
# http hook CAN return `updatedInput` and race a command producer. Dropping it from
# the sweep silently would be THE LESSON's false green by another route. So the
# routing selection is split, never narrowed: command hooks are driven below, and
# every NON-command hook that routes Bash must be NAMED in NON_PRODUCERS with the
# contract that keeps it out of the race. One that is not named FAILs.
ROUTES_BASH_DEF='
def routes_bash($m):
  if $m == "" or $m == "*" then true
  elif ($m | test("^[a-zA-Z0-9_|, -]+$")) then
    ([$m | splits("[|,]")]
       | map(sub("^\\s+";"") | sub("\\s+$";""))
       | map(select(length > 0))
       | index("Bash")) != null
  else (try ("Bash" | test($m)) catch false)
  end;'
BASH_MATCHER_FILTER="$ROUTES_BASH_DEF"'
.hooks.PreToolUse[]
  | select(routes_bash(.matcher // ""))
  | .hooks[] | select(.command != null) | .command'
# The complement over the SAME routing selection: every Bash-routing hook object that
# carries no `command`, keyed by its url (or its type when it has no url).
BASH_NONCOMMAND_FILTER="$ROUTES_BASH_DEF"'
.hooks.PreToolUse[]
  | select(routes_bash(.matcher // ""))
  | .hooks[] | select(.command == null)
  | (.url // ("type:" + (.type // "unknown")))'

# Declared non-producers: url -> the contract that excludes `updatedInput`. Add a row
# only with a contract you can cite; never to make a red go away.
declare -A NON_PRODUCERS=(
  ["http://127.0.0.1:8936/pretooluse"]="cross-repo triggers daemon: body is exactly {} or one hookSpecificOutput.additionalContext object (XR-43 plan 43-08); never updatedInput"
)

mapfile -t RAW < <(jq -r "$BASH_MATCHER_FILTER" "$MANIFEST")
[ "${#RAW[@]}" -gt 0 ]; ck $? "manifest: PreToolUse:Bash matcher registers at least one hook"

# Could-not-answer is a FAIL, never "zero non-command hooks": a jq error here would otherwise skip
# the non-producer gate silently.
NONCMD=()
NONCMD_OUT=$(jq -r "$BASH_NONCOMMAND_FILTER" "$MANIFEST" 2>&1); NONCMD_RC=$?
if [ "$NONCMD_RC" -eq 0 ]; then
  ck 0 "manifest: the non-command Bash-routing roster evaluated"
else
  ck 1 "manifest: the non-command Bash-routing roster could not be evaluated (jq rc=$NONCMD_RC: ${NONCMD_OUT:0:160})"
fi
if [ "$NONCMD_RC" -eq 0 ] && [ -n "$NONCMD_OUT" ]; then
  mapfile -t NONCMD <<<"$NONCMD_OUT"
fi
ALLOWED_NONCMD=()
for key in "${NONCMD[@]}"; do
  if [ -n "${NON_PRODUCERS[$key]+set}" ]; then
    ck 0 "non-command Bash-routing hook is a declared non-producer: $key (${NON_PRODUCERS[$key]})"
    ALLOWED_NONCMD+=("$key")
  else
    ck 1 "non-command hook routes Bash with no declared non-producer contract: $key"
  fi
done
echo "     (non-command Bash-routing hooks: ${#NONCMD[@]}; allowed non-producers: ${ALLOWED_NONCMD[*]:-none})"

# Pin the selector against a synthetic manifest covering EVERY routing form found
# in CC's router, so the round-3/round-4 regressions cannot come back silently. Fed on
# stdin, never written to disk (SAFE_FOR_LIVE: no fixtures).
#
# This fixture must DISCRIMINATE, which the first version of it did not: it carried
# only the three styles the then-current selector already handled, so it stayed
# green against a selector that was broken for ten other forms. Every row below is
# a form CC's router was verified to route (or refuse), so a narrowing edit to the filter
# reds here instead of silently shrinking the sweep.
#
# The two http rows (no `command`) pin the split: neither may appear in SEL_WANT (the
# command roster), and the second pin below must admit the declared 8936 url and
# reject the undeclared one.
FIXTURE_JSON=$(cat <<'FIXTURE_JSON'
{"hooks":{"PreToolUse":[
  {"matcher":"Read|Bash",       "hooks":[{"type":"http","url":"http://127.0.0.1:8936/pretooluse"}]},
  {"matcher":"Bash",            "hooks":[{"type":"http","url":"http://127.0.0.1:9/unlisted"}]},
  {"matcher":"Bash",            "hooks":[{"command":"exact.sh"}]},
  {"matcher":"Bash|BashOutput", "hooks":[{"command":"alt-head.sh"}]},
  {"matcher":"Edit|Bash",       "hooks":[{"command":"alt-tail.sh"}]},
  {"matcher":"Bash||Edit",      "hooks":[{"command":"alt-empty.sh"}]},
  {"matcher":"Bash, Edit",      "hooks":[{"command":"comma.sh"}]},
  {"matcher":"Edit , Bash",     "hooks":[{"command":"comma-space.sh"}]},
  {"matcher":"Bash | Edit",     "hooks":[{"command":"pipe-space.sh"}]},
  {                             "hooks":[{"command":"nomatcher.sh"}]},
  {"matcher":"*",               "hooks":[{"command":"wildcard.sh"}]},
  {"matcher":".*",              "hooks":[{"command":"regex-any.sh"}]},
  {"matcher":"Bash.*",          "hooks":[{"command":"regex-prefix.sh"}]},
  {"matcher":"^Bash$",          "hooks":[{"command":"regex-anchored.sh"}]},
  {"matcher":"(Bash|Edit)",     "hooks":[{"command":"regex-group.sh"}]},
  {"matcher":"Ba.h",            "hooks":[{"command":"regex-dot.sh"}]},
  {"matcher":"Edit|Write",      "hooks":[{"command":"NOPE-unrelated.sh"}]},
  {"matcher":"BashOutput",      "hooks":[{"command":"NOPE-bashoutput.sh"}]},
  {"matcher":"bash",            "hooks":[{"command":"NOPE-lowercase.sh"}]}
]}}
FIXTURE_JSON
)
SEL_GOT=$(jq -r "$BASH_MATCHER_FILTER" <<<"$FIXTURE_JSON" | tr '\n' ' ')
SEL_WANT="exact.sh alt-head.sh alt-tail.sh alt-empty.sh comma.sh comma-space.sh pipe-space.sh nomatcher.sh wildcard.sh regex-any.sh regex-prefix.sh regex-anchored.sh regex-group.sh regex-dot.sh "
[ "$SEL_GOT" = "$SEL_WANT" ]; ck $? "matcher selector mirrors CC's matcher router: pipe/comma/space alternation + matcher-less + wildcard + regex enroll; BashOutput/Edit|Write/bash do not"
[ "$SEL_GOT" = "$SEL_WANT" ] || printf '       want: %s\n       got:  %s\n' "$SEL_WANT" "$SEL_GOT"

# Second pin, same fixture: the non-producer gate must REJECT as well as admit, or a
# table lookup that always succeeds would read green.
FX_ALLOWED=""; FX_REJECTED=""
while IFS= read -r key; do
  [ -n "$key" ] || continue
  if [ -n "${NON_PRODUCERS[$key]+set}" ]; then FX_ALLOWED+="$key "; else FX_REJECTED+="$key "; fi
done <<<"$(jq -r "$BASH_NONCOMMAND_FILTER" <<<"$FIXTURE_JSON")"
[ "$FX_ALLOWED" = "http://127.0.0.1:8936/pretooluse " ] && [ "$FX_REJECTED" = "http://127.0.0.1:9/unlisted " ]
ck $? "non-producer gate over the fixture: the declared 8936 row is allowed and the undeclared 'unlisted' row is rejected"
[ "$FX_ALLOWED" = "http://127.0.0.1:8936/pretooluse " ] && [ "$FX_REJECTED" = "http://127.0.0.1:9/unlisted " ] \
  || printf '       allowed: %s\n       rejected: %s\n' "${FX_ALLOWED:-none}" "${FX_REJECTED:-none}"

HOOKS=(); NAMES=()
for entry in "${RAW[@]}"; do
  script=$(printf '%s' "$entry" | sed -E 's/.*hooks\/([^"]+)".*/\1/')
  case "$entry" in
    *'CLAUDE_PLUGIN_ROOT'*) path="$ROOT/dhx-plugin/plugins/dhx/hooks/$script" ;;
    *)                      path="$ROOT/dhx/$script"
                            [ -f "$path" ] || path="$ROOT/dhx-plugin/plugins/dhx/hooks/$script" ;;
  esac
  # A manifest entry whose script is missing from the repo is drift, not a skip:
  # the probe would otherwise silently stop covering a live producer.
  [ -f "$path" ]; ck $? "manifest entry resolves to an in-repo script: $script"
  HOOKS+=("$path"); NAMES+=("$script")
done
echo "     (enumerated ${#HOOKS[@]} PreToolUse:Bash hooks from the manifest)"

# --- Corpus ------------------------------------------------------------------
# Every install-class head the former input-side reducer claimed (its is_install
# until 2026-10-02, now an output-side classifier) and every pytest head
# from the cap's is_pytest (bare, path-prefixed, env-prefixed), the `uv`
# collision candidates that share a head token between `uv pip install` and
# `uv run pytest`, compound forms, and the 17 measured 2026-08-23 overlaps.
CORPUS=(
  # --- install-class heads: bare ---
  "npm install" "npm i" "npm ci" "npm add left-pad"
  "pnpm install" "pnpm add left-pad"
  "yarn" "yarn install" "yarn add left-pad"
  "pip install six" "pip3 install six" "uv pip install six"
  "python -m pip install six" "python3 -m pip install six" "python3.12 -m pip install six"
  # --- install-class heads: path-prefixed ---
  "/usr/local/bin/npm install" "/home/u/.venv/bin/pip install six"
  "./venv/bin/pip install six" "../env/bin/pip3 install ruff"
  "/opt/py/bin/python3 -m pip install six"
  # --- pytest heads: bare / path-prefixed / runner-prefixed ---
  "pytest" "pytest tests/" "pytest --co -q"
  "python -m pytest" "python3 -m pytest tests/" "python3.12 -m pytest"
  "poetry run pytest" "uv run pytest" "uv run python -m pytest"
  "/home/u/.venv/bin/pytest" "./venv/bin/pytest tests/" "poetry run /x/bin/pytest"
  # --- the uv head collision: `uv pip install` vs `uv run pytest` ---
  "uv pip install pytest" "uv pip install pytest-xdist" "uv run pytest tests/"
  # --- env-assignment prefixes (both classifiers strip these) ---
  "FOO=bar pip install six" "FOO=bar pytest" "FOO=bar BAZ=qux python -m pytest"
  "FOO=bar pytest pip install"
  # --- compound forms: the cap wraps the whole thing ---
  "pip install -e . && pytest" "pip install six; pytest" "pytest && pip install six"
  "npm install | tee log" "pip install six > out.txt"
  "(pip install six)" "(pytest)"
  # --- MEASURED OVERLAP family (A): bare & / ( ) separator disagreement ---
  "pip install six & pytest"
  "pytest & pip install six"
  "npm install & pytest"
  "pip install -e . & pytest tests/"
  "pip install six ( pytest )"
  # --- MEASURED OVERLAP family (B): install token in ARGUMENT position ---
  "pytest -k pip install"
  "pytest tests/ pip install"
  "pytest --deselect tests/x.py pip install"
  "pytest -p no:cacheprovider pip install"
  "python -m pytest pip install"
  "uv run pytest pip install"
  "pytest --rootdir=/x/npm i"
  "pytest /x/npm i"
  "pytest /x/yarn add"
  "pytest tests/ npm ci"
  "pytest --basetemp=/tmp/pip install"
  # --- MEASURED OVERLAP family (C): NEWLINE as a separator ---
  # A newline separates commands exactly like `;`, and `grep -E` anchors `^` at
  # every LINE start rather than the start of the string — so a head-anchored
  # matcher will happily claim an install on line 2 of a command whose real head
  # is something else. Found by adversarial review of the head-anchoring change
  # itself; ~half of all Bash tool calls in the operator's transcript corpus are
  # multi-line, so this is a mainstream shape, not an exotic one.
  "pytest
pip install six"
  "pip install -e .
pytest"
  "npm install
pytest tests/"
  "pip install -r requirements.txt
python -m pytest tests/"
  "uv pip install pytest
uv run pytest"
  "set -e
pip install six
pytest"
  "export FOO=1
npm ci
pytest"
  "   pip install six
   pytest"
  # --- cd-compound heads (RETIRED producer, kept as negative rows) ---
  # dhx-cd-compound-read-allow.sh rewrote `cd <abs>; grep ... <rel>` and pipe-consuming grep
  # segments until 2026-09-04, when it was retired (docs/decisions.md row of that date). Its
  # rows stay in the corpus as shapes NO surviving producer may claim: a future rewriter that
  # starts matching a `cd` head would have to collide with the other two here to be caught.
  "cd /etc; grep -n root passwd"
  "cd /etc && grep -n root passwd"
  "cd /usr; grep -rn bin share"
  "cd /etc; grep -n root passwd; pytest"
  "cd /etc; grep -n root passwd && pip install six"
  "cd /etc; grep -n root passwd | tee log"
  "cd /etc; pytest tests/"
  "cd /etc; pip install six"
  "cd /etc; npm install"
  "cd /tmp; grep -n x .env"
  # --- command-prefix wrappers crossed with BOTH heads (2026-10-02) ---
  # The output reducer now peels these wrappers before classifying; it emits no
  # updatedInput, so a wrapped install can never collide with the cap. These rows
  # keep that true if the reducer, or any future install-side rewriter, ever
  # produces input again.
  "sudo pytest" "timeout 600 pytest" "nice -n 10 python -m pytest" "env pytest"
  "time pytest" "nohup pytest" "command pytest" "stdbuf -oL pytest"
  "poetry run pytest" "uv run pytest"
  "sudo pip install six" "timeout 600 pip install six" "nice -n 10 npm install"
  "env pip install six" "time pip install six" "stdbuf -oL pip install six"
  # --- neither should fire ---
  "echo pip install six" "grep pytest dhx/" "cat pytest.ini"
  "npm test" "npm run install" "pip download six"
  "git commit -m \"pip install and pytest\""
  "pytest -k 'pip install'"
)

# --- Drive every command through every hook ----------------------------------
# Process-count discipline: this loop is |CORPUS| x |HOOKS| hook invocations, and
# `scripts/run-probes.sh` caps every probe (30 s default; this one declares its
# own `SUITE_TIMEOUT` above). A `jq` spawn per payload plus one per result put
# an early version at 26s standalone — inside the cap alone,
# over it under load, which surfaces as exit 124 and reads as a FAILED probe.
# So: all payloads are built in ONE jq call up front, and the result test is a
# shell pattern match rather than a jq parse. The hooks emit compact JSON, so a
# literal `"updatedInput"` substring is exactly as decisive as a jq lookup and
# costs no process.
#
# Measured on this box (32 cores), 2026-10-10: 5.1 s idle median (10 quiet-gated
# runs, 5.07-5.44 s); under N synthetic busy loops 29.7 s at 32 (load1 19.9),
# 34.9 s at 64 (load1 37.2), and 42.8 / 47.3 s at 128 (load1 89.2 / 86.7).
# Under real peer load it is worse than under busy loops: 142.7 s standalone at a
# 1-min load of 147-162, which is what the 30 s default could not absorb. If this
# probe ever reports exit 124, suspect host load before suspecting the corpus —
# and check its `[BUDGET]` line, which the runner prints on every run.
mapfile -t PAYLOADS < <(printf '%s\0' "${CORPUS[@]}" | jq -Rc --slurp '
  split("\u0000")[:-1][] |
  {tool_name:"Bash",cwd:"/tmp",tool_input:{command:.,timeout:600000,description:"disjointness probe"}}')
[ "${#PAYLOADS[@]}" -eq "${#CORPUS[@]}" ]; ck $? "payload builder produced one payload per corpus command (${#PAYLOADS[@]}/${#CORPUS[@]})"

# EVERY enumerated hook is driven over EVERY corpus row. No enrollment filter.
# The obvious cost control — skip hooks whose own source never spells
# `updatedInput` outside a comment — is the one thing this probe must not do: a
# rewriter emitting through a sourced helper reads as decision-only under that
# heuristic, and adversarial review demonstrated exactly that, going green on a
# registered producer whose `pnpm`/`yarn` handling overlapped in five places.
# Measured apples-to-apples with the one-shot payload builder below, the split
# bought ~1.9-2.1s against ~3.8s for the full sweep, under a 30s cap. That is
# 1.7s for a known false-green path.
declare -A PRODUCED_BY=()   # script name -> 1 if it ever produced
OVERLAP_ROWS=()
for n in "${!CORPUS[@]}"; do
  cmd="${CORPUS[$n]}"
  payload="${PAYLOADS[$n]}"
  claimers=()
  for i in "${!HOOKS[@]}"; do
    out=$(printf '%s' "$payload" | bash "${HOOKS[$i]}" 2>/dev/null)
    case "$out" in
      *'"updatedInput"'*)
        claimers+=("${NAMES[$i]}")
        PRODUCED_BY["${NAMES[$i]}"]=1
        ;;
    esac
  done
  if [ "${#claimers[@]}" -ge 2 ]; then
    OVERLAP_ROWS+=("$cmd  <-  ${claimers[*]}")
  fi
done

# --- The load-bearing assertion ----------------------------------------------
echo "=== disjointness: ${#CORPUS[@]} commands x ${#HOOKS[@]} manifest-enumerated hooks ==="
if [ "${#OVERLAP_ROWS[@]}" -eq 0 ]; then
  ck 0 "no command draws an updatedInput rewrite from two or more producers"
else
  ck 1 "${#OVERLAP_ROWS[@]} command(s) claimed by 2+ producers — the completion-order race is LIVE:"
  printf '       %s\n' "${OVERLAP_ROWS[@]}"
fi

# --- Liveness: every CAPABLE producer must actually have produced -------------
# Without this a fail-open host, a renamed script, or a classifier that stopped
# matching entirely would render the assertion above vacuously green.
#
# The check is per-hook, NOT a count. A bare `>= 2` threshold was the first
# design and it dies at exactly the moment the rule starts mattering: with three
# rewriters registered, two producing and the third failing open silently still
# clears a `>= 2` bar, so the probe reports green while concealing every overlap
# the silent one would have had. Demonstrated in review, 2026-08-23.
#
# The ROSTER for this assertion is derived statically from each enumerated script
# (a non-comment line mentioning `updatedInput`), so there is still no hardcoded
# producer list. Scope discipline matters: this heuristic decides only WHO MUST
# HAVE SPOKEN, never who gets driven — the sweep above drives all of them. A
# producer that assembles the key name dynamically or emits through a sourced
# helper is therefore still fully swept for overlaps; it merely escapes the
# liveness requirement, which under-asserts rather than false-greens.
#
# HOST-GATED producers (2026-12-12). A capable producer whose own source calls
# dhx_cgroup_available (non-comment line — read from the script, no name list)
# rewrites only when that gate passes, i.e. when a user systemd manager answers
# `systemctl --user is-active default.target`. Where the gate fails here, the
# probe evaluates the same gate from the cap lib beside that script, and a
# silent host-gated producer is a SKIP of its liveness arm naming the evidence,
# not a FAIL — the disjointness verdict above is vacuous for it and the SKIP
# says so. A host-gated producer that is silent while its gate PASSES is still
# a FAIL, and every producer without that gate is judged exactly as before.
CAPABLE=(); SILENT=(); HOSTGATED=(); HG_EV=""
for i in "${!HOOKS[@]}"; do
  awk '/updatedInput/ && $0 !~ /^[[:space:]]*#/ {found=1} END{exit !found}' "${HOOKS[$i]}" || continue
  CAPABLE+=("${NAMES[$i]}")
  [ -n "${PRODUCED_BY[${NAMES[$i]}]:-}" ] && continue
  if awk '/dhx_cgroup_available/ && $0 !~ /^[[:space:]]*#/ {found=1} END{exit !found}' "${HOOKS[$i]}"; then
    _caplib="$(dirname "${HOOKS[$i]}")/dhx-cgroup-cap.sh"
    if bash -c '. "$1" 2>/dev/null && declare -F dhx_cgroup_available' _ "$_caplib" >/dev/null 2>&1 \
       && ! bash -c '. "$1" 2>/dev/null && dhx_cgroup_available' _ "$_caplib" >/dev/null 2>&1; then
      HOSTGATED+=("${NAMES[$i]}")
      [ -n "$HG_EV" ] || HG_EV=$(systemctl --user is-active default.target 2>&1 | head -1)
      continue
    fi
  fi
  SILENT+=("${NAMES[$i]}")
done
if [ "${#HOSTGATED[@]}" -gt 0 ]; then
  echo "SKIP liveness (${HOSTGATED[*]}): user systemd manager unavailable — dhx_cgroup_available fails, so the producer emits nothing on this host and the disjointness verdict is vacuous for it: systemctl --user is-active default.target: '${HG_EV:-no output}'; systemd-run: $(command -v systemd-run || echo missing)"
fi

# The floor of 1 is the CURRENT producer count, not a law (it was 2 until
# 2026-10-02, when dhx-pkg-install-filter.sh moved to the output side). It catches a producer
# silently disappearing (renamed, unregistered, deleted) — which is exactly the
# vacuous-green case — so it is not decoration. But if the last producer is ever
# deliberately retired, this reds for a legitimate reason, and a bare
# red with no explanation is how a correct assertion gets deleted by a hurried
# reader. Say so out loud.
[ "${#CAPABLE[@]}" -ge 1 ]; ck $? "liveness: at least 1 hook is capable of producing updatedInput (${#CAPABLE[@]}: ${CAPABLE[*]:-none})"
[ "${#CAPABLE[@]}" -ge 1 ] || {
  echo "       Either a producer vanished (renamed/unregistered/deleted — investigate),"
  echo "       or one was DELIBERATELY retired. If retired: update this floor in the same"
  echo "       commit as the retirement. Do not delete the assertion — it is the only"
  echo "       thing standing between a vanished producer and a vacuous green."
}

if [ "${#SILENT[@]}" -eq 0 ] && [ "${#HOSTGATED[@]}" -eq 0 ]; then
  ck 0 "liveness: every capable producer actually produced (${#CAPABLE[@]}/${#CAPABLE[@]})"
elif [ "${#SILENT[@]}" -eq 0 ]; then
  _ran=$(( ${#CAPABLE[@]} - ${#HOSTGATED[@]} ))
  [ "$_ran" -eq 0 ] || ck 0 "liveness: every capable producer this host can run actually produced ($_ran/$_ran; host-gated, skipped above: ${HOSTGATED[*]})"
else
  ck 1 "liveness: ${#SILENT[@]} capable producer(s) emitted NOTHING across the whole corpus — disjointness above is VACUOUS for them:"
  printf '       %s\n' "${SILENT[@]}"
  echo "       Two distinct causes, and they need different fixes:"
  echo "       (1) FAILING OPEN — an established producer stopped classifying, or its"
  echo "           host precondition is absent. For dhx-pytest-cgroup-cap.sh that is"
  echo "           usually missing cgroup support (check: . dhx/dhx-cgroup-cap.sh;"
  echo "           dhx_cgroup_available). A host that cannot run the cap cannot prove"
  echo "           the cap is disjoint."
  echo "       (2) NO CORPUS ROWS — a newly registered rewriter whose command shapes"
  echo "           nobody has added to CORPUS yet. This red is INTENTIONAL and the fix"
  echo "           is rows, not an exemption: an unexercised producer is swept for"
  echo "           overlaps only on shapes someone wrote down."
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
