#!/usr/bin/env bash
# dhx-git-destructive-guard.sh — PreToolUse hook (Bash matcher)
# Patterns: HP-003, HP-009, HP-028, HP-037, HP-049
#
# Closes the SYNTACTIC bypass surface that the existing
# `Bash(git push --force *)` / `Bash(git push -f *)` / `Bash(git reset --hard*)`
# deny strings structurally cannot catch. The H1 enforcement-backstop for the
# skills-repo v1.3 /dhx:git (cross-repo
# docs/git/destructive-op-enforcement-backstop.md).
#
# ════════════════════════════════════════════════════════════════════════════
# WHY THIS HOOK EXISTS (HP-037 anchor)
# ════════════════════════════════════════════════════════════════════════════
# HP-037 verified empirically (2026-05-25, CC 2.1.150): the deny-glob
# `Bash(cmd *)` matches the BARE `cmd` form. So bare `git push --force`
# and `git push -f` are ALREADY blocked by the existing deny rules —
# this hook MUST NOT add bare-form deny entries (redundant) and MUST NOT
# tighten the deny-glob (would over-block --force-with-lease).
#
# Two bypasses are SYNTACTIC — no prefix-anchored deny string can see
# them, regardless of trailing-glob behavior — and were verified to slip
# the live CC matcher in
# cross-repo/reports/done/2026-05-25-git-force-push-deny-rule-bypass-vectors.md:
#
#   #1  Refspec with leading `+`     git push origin +main
#                                    git push origin +HEAD:main
#                                    git push origin src:+dst
#   #2  Leading-token redirection    git -C <path> push --force
#                                    git --git-dir=<path> push --force
#                                    git -c k=v push --force
#
# Permission eval order (canonical:
# cross-repo/docs/research/2026-05-08-git-reset-hard-worktree-deny-history.md):
#   Hooks → Deny rules → mode check → Allow → canUseTool
# Hooks run BEFORE deny rules → this PreToolUse:Bash guard can block on
# INTENT before the deny-string check. Deny holds even under
# defaultMode: bypassPermissions, so this hook + the existing deny
# strings together are the entire firewall for the force-push surface.
#
# ════════════════════════════════════════════════════════════════════════════
# AUTHZ-01 EXTENSION — agent-surface command interception (XR-32)
# ════════════════════════════════════════════════════════════════════════════
# The reference-transaction layer (Layer-1, XR-29) structurally CANNOT see
# command intent: `reset --hard` / `clean -f` are commit-shaped /
# indistinguishable at the ref layer, and `checkout -b` is byte-identical to
# a sanctioned `worktree add -b` at the ref-txn layer (XR-31 empirical
# falsification of GUARD-03 at Layer-1). This hook is the agent-surface
# command-layer leg of the authorization floor (the OS-boundary half is the
# `+i` immutable-bit backstop, provisioned separately).
#
# THREAT MODEL (accident-class, D-08): a cooperative-but-buggy agent at the
# operator UID issues a git command via the Bash tool that would corrupt the
# SHARED primary checkout (the common gitdir) — e.g. a redirected
# `reset --hard`/`clean -f` aimed at the common dir, or an off-base
# `checkout -b`/`switch -c` in the primary that retargets the shared HEAD
# symref. This hook is an accident TRIPWIRE, not an unforgeable boundary
# against a malicious actor (an agent can invoke git outside the Bash tool;
# that out-of-band path is the OS-boundary half's job).
#
# EFFECTIVE-DIR DISCRIMINATION (the council-caught blanket-allow bug):
# the discriminator is the EFFECTIVE post-redirection gitdir, NOT "is the
# hook running in a worktree." A redirected command FROM a lane that targets
# the common dir (`git -C <common> reset --hard`, `cd <common> && git …`)
# must still BLOCK. is_primary() therefore resolves the effective dir by
# REPLAYING the retained ordered global-option prefix (-C/--git-dir/...) AND
# the running effective-cwd across `cd` segments, then compares
# `rev-parse --absolute-git-dir` == `rev-parse --git-common-dir`
# (resolution shape copied from install-hooks.sh:76–82).
#
# THE RESET RULE (D-06 fail-closed; widened 2026-10-07): the hook BLOCKS every
# `reset --hard`, bare or redirected (-C/--git-dir/--work-tree/cd), primary,
# lane or scratch repo alike — `--hard` is found in ANY position before `--`.
# Until 2026-10-07 the bare form was left to the `Bash(git reset --hard*)` deny
# string, which is position-literal: `git reset -q --hard` (45 calls in 60 days,
# one in a real checkout) slipped it. A `--hard` after `--` is a pathspec and is
# not a hard reset. Operator ruling: hooks docs/decisions.md 2026-10-07.
#
# clean / checkout / switch arms are scoped to GITDIR==COMMON (the primary):
#   - clean : BLOCK any force form (`-f`/`-fd`/`-fdx`/`-ff`/`--force`/any
#             `^-[a-zA-Z]+$` cluster containing f) when effective == COMMON;
#             ALLOW-FIRST `-n`/`--dry-run` (non-destructive escape).
#   - checkout/switch : BLOCK the off-base branch-CREATE in ALL git-2.54
#             accepted forms when effective == COMMON — separated
#             (`-b`/`-B`/`-c`/`-C`/`--create`/`--force-create`), ATTACHED-arg
#             (`-bfoo`/`-Bfoo`/`-cfoo`/`-Cfoo`), `=value` alias
#             (`--create=foo`/`--force-create=foo`), and `--orphan[=foo]`.
#             `worktree add -b` does NOT route through these subcommands and is
#             UNAFFECTED (the sanctioned creation path). Plain
#             `checkout <path>`/`checkout <branch>` is left alone.
#   switch's `-C` is its `--force-create` (the global `-C <path>` was already
#   consumed/retained by the skipper before landing on the subcommand) — a
#   future editor must not mis-handle the collision.
#
# The `add` arm is scoped to GITDIR==COMMON *and* a DECLARED shared primary:
#   - add : BLOCK the whole-index sweep (`-A` / `--all` / `--no-ignore-removal`
#           — three git synonyms — incl. single-dash clusters like `-Av`) when
#           effective == COMMON *and* the effective repo's
#           `.planning/config.json` declares `shared_primary` (or the legacy
#           `primary_must_stay_on_main`). ALLOW-FIRST `-n`/`--dry-run`.
#
# WHY THE add ARM IS DECLARATION-GATED AND THE OTHERS ARE NOT (the over-block
# trap): `checkout -b` in a primary is wrong in EVERY repo — the sanctioned
# alternative (`worktree add -b`) is always available, so `is_primary()` alone is
# the right predicate. `git add -A` is the OPPOSITE: in a solo repo the primary is
# exactly where you are supposed to run it. Gating the add arm on `is_primary()`
# alone would refuse it in all 16 non-shared repos — which is precisely the
# over-block that rules out a `Bash(git add -A*)` deny string, reproduced one layer
# down. Verified 2026-07-09: `is_primary()` reads only git state and returns 0 for
# ANY primary, solo or shared. The discriminator for THIS hazard is
# writer-concurrency, and only the repo can declare that.
#
# Keyed on `shared_primary` ALONE — never the (shared_primary x branching_strategy)
# pair. Concurrency of writers is orthogonal to branching strategy; pairing them
# would exempt the ONE repo that declares the flag today (`~/repos/cross-repo`,
# which sets `git.branching_strategy: phase`). That decoupling is the whole finding
# of skills `docs/decisions/2026-07-09-commit-mode-branching-none-scoped.md`.
#
# KNOWN RESIDUAL (deliberate, not an oversight): `git add .` from the repo root is
# an equivalent sweep but is NOT blocked — from a subdirectory it is legitimately
# scoped, so a whole-token match would false-positive. Named paths remain the rule;
# see `docs/backlog.md`.
#
# `--` PATHSPEC GUARD: every arm STOPS flag interpretation at the first bare
# `--` token; anything after `--` is a pathspec, never a flag. So
# `git clean -- -f` (pathspec literally `-f`) is NOT a force flag,
# `git checkout -- -b` is NOT a branch-create, and `git add -- -A` stages a
# pathspec literally named `-A`.
#
# (GUARD-03 / AUTHZ-01 / D-06 lineage. The full both-backend command matrix
# incl. these bypass forms is re-asserted by the XR-32 enrollment canary; this
# hook is the agent-surface leg.)
#
# ════════════════════════════════════════════════════════════════════════════
# WHAT THIS HOOK DOES NOT TOUCH (decoupling — council-locked)
# ════════════════════════════════════════════════════════════════════════════
# `git reset --hard` enforcement is council-locked D-1..D-7 (2026-05-08;
# cross-repo/docs/research/2026-05-08-git-reset-hard-worktree-deny-history.md):
# the agent-runtime layer stays fail-closed and NOT intent-aware; legitimate
# worktree-base correction was relocated to the orchestrator layer, NOT by
# loosening enforcement. The AUTHZ-01 extension ADDS redirection-bypass
# coverage (the forms the bare deny-string structurally cannot see) and MUST
# NOT relax the bare `reset --hard` / `clean -f` posture.
#
# ════════════════════════════════════════════════════════════════════════════
# SUBAGENT COVERAGE (HP-003 v2)
# ════════════════════════════════════════════════════════════════════════════
# PreToolUse:Bash propagates from subagents with full agent context (verified
# 2026-04-21, CC 2.1.112+). So this guard covers BOTH parent and subagent git
# commands — precisely the autonomous-runtime threat the deny rule guards
# (#7232). No branching on agent_id; uniform enforcement.
#
# Detection (each simple command is parsed independently, with a running
# effective-cwd carried ACROSS commands for `cd` redirection):
#   1. Split the command into the simple commands that will EXECUTE with the shared
#      shell tokenizer (dhx/lib/shell-commands.js CLI, 2026-10-07): quotes honoured,
#      heredoc bodies and quoted text kept as data, `NAME=` / env / command / timeout /
#      sudo / nice wrappers and if / then / do / ! stripped, and bash -c / sh -c /
#      eval / xargs / find -exec bodies, ( … ) subshells, `&`, $( … ) and backticks
#      unwrapped. Only invoked when the command passes the PREFILTER (COMMAND WORD). If node or the CLI is
#      unavailable, the legacy whitespace / sed splitter runs instead. It is
#      DEGRADED in both directions — quote- and wrapper-blind, so it misses
#      `env A=1 git push --force` and blocks a quoted pattern like
#      `grep 'git push origin +main' f` (close review 2026-10-07). The rc sentinel
#      only stops an extractor FAILURE from passing as "no commands".
#   2. A `cd <path>` updates the running effective-cwd OF THE SHELL IT RUNS IN (the
#      extractor's scope: a `( )` subshell, $( ), pipeline stage or bash -c is its own
#      shell and inherits the enclosing one's cwd); subsequent `git` commands in that
#      shell resolve their effective dir against it (catches `cd /common && git
#      checkout -b x`, not `(cd /common); git checkout -b x`). A body `cd` with several
#      filled-in values leaves several candidates and git is checked against each. A
#      target that is a `git … rev-parse <path flag>` substitution is EVALUATED per
#      candidate dir (CD TARGET COMPLETED AT RUN TIME below).
#   3. If the command word does not name git (COMMAND WORD: `git`, a path to git or
#      git.exe, or a word completed at run time read as git), segment is non-git — ALLOW.
#   4. Skip git global options to find the subcommand, RETAINING the ordered
#      prefix (-C path, --git-dir[=], --work-tree[=], -c k=v / -c<k=v>, ...).
#      Arg-takers consume the next token.
#   5. Dispatch on the subcommand: push / reset / clean / checkout / switch / add.
#
# A quoted `"+tag"` refspec IS a force refspec once unquoted — git receives `+tag` —
# so blocking it is correct, not a false positive.
#
# COMMAND SUBSTITUTION — closed 2026-10-07. A `git` inside `$( … )` or backticks used to
# be invisible (the first token of `echo "x $(git add -A) y"` is `echo`); a session once
# executed `echo "  \`git add -A\` -> rc=$?"` against the skills primary that way. The
# extractor now returns the substitution as its own command (probe cells T17/T18).
# RESIDUALS (stated): a script run from a FILE (`bash x.sh`, `cat x | bash`, or a body
# spliced from a file read such as `eval "$(sed -n … f)"`) is not read; a body built at
# runtime (`eval "$X"` with X not assigned literally in the same string) is not seen here —
# the deny re-evaluator in dhx-key-read-guard.js refuses those when a Bash deny rule exists;
# push-option VALUES are not parsed. Argument values a body fixes in the same string
# (`bash -c 'f=-b; git checkout $f x'`, `bash -c '…' _ args`) arrive filled in.
#
# UNKNOWN WORDS — 2026-10-09. The extractor lists, per command, the words whose value
# is completed at run time (its `unknown`: every word a `$( )` / backtick / `<( )` was
# spliced into, whatever the word's first quote style, and a body word holding an
# unresolved variable). An unknown word whose known text starts with `-` and holds no
# `=` is an unknown OPTION: in the push arm it blocks as `--force` would, so
# `'--'$(printf force)`, `"--"$(printf force)`, `--$(printf force)` and
# `bash -c 'git push origin main -$F'` all block. The same test runs before `--` in
# the reset arm (as `--hard`, any location), clean (as a force flag), checkout and
# switch (as a create flag) and add (as `-A`) — each keeping its own location
# predicate. The word is consumed by the test, so it never counts as the `--` /
# `--end-of-options` separator, as `-n` / `--dry-run`, or as a negator. The commit
# arm (warn only) is unchanged. Since the tokenizer's K5 flags, a MIXED-quote word
# (`'-'$F` in a body or at top level) is unknown too, and so is `-$F` when F is not a
# same-string literal; since 2026-10-10 (R2) top-level words are filled from same-string
# literals before any arm reads them (TOP-LEVEL FILL below).
# BOUNDARY: an unknown word whose known
# text is empty or does not start with `-` (a ref from `$(git branch --show-current)`,
# `HEAD:$(…)`, a message) and an unknown `--name=…` word
# (`--force-with-lease=main:$(git rev-parse origin/main)`) never block. RESIDUALS
# (stated): a whole-word substitution whose OUTPUT is `--force` or `+main`; an unquoted
# substitution whose output word-splits into a flag; a subcommand built at run time.
# Word 0 is listed too since 2026-10-11 (the extractor's judgeHead option): see COMMAND WORD.
#
# COMMAND WORD — 2026-10-11 (hooks docs/decisions.md 2026-10-11; operator rulings F1/F3/F4).
# Until then only a literal `git` word 0 reached an arm, so `/usr/bin/git reset --hard`,
# `$(echo git) reset --hard` and `G=git; $G reset --hard` all passed. Now:
#   - PATH-QUALIFIED: word 0 names git when its basename (after the last `/`, or the whole
#     word) is `git`, or `git.exe` in ANY case — drvfs runs `GIT.EXE` and `Git.Exe` as Git for
#     Windows (measured 2026-10-11), while on a Linux filesystem `GIT` names another file, so
#     plain `git` stays case-sensitive. The block reason names the path.
#   - FILLED: a `$NAME` head naming same-string literals is filled by the extractor (top level
#     and bodies), keeping the other words as tokenized; values naming different commands
#     (`G=echo` or `G=cd`) are not filled, since an `alt` cd would drop the unchanged cwd.
#   - COMPLETED AT RUN TIME: word 0 in the `@` list (a `$( )` / backtick, whole or partial, or
#     an unresolved `$VAR`; not a head whose last path component is fixed, such as
#     `"$(dirname "$0")/deploy.sh"`) is read AS git: words 1.. are judged as git's arguments
#     and the reason says to write `git` literally. It may also be a WRAPPER (`$W git reset
#     --hard` with W=command), so when that reading allows, the first later git word is judged
#     as the command word (HEAD_KIND=wrapped). Either way the command word can hide its own
#     globals (`G="git -C $R"`) or a chdir (`env -C`), so the primary-gated arms (clean,
#     checkout, switch, add) judge UNKNOWN_DIR, as for an unknown cd target (R1(iii)): not
#     judged unless an absolute -C in the visible words re-anchors it; reset and push block
#     anywhere; the commit warn is skipped. `$EDITOR f`, `$(which python3) x.py` stay allowed.
#   - PREFILTER: a call is extracted when, quotes and backslashes dropped, it holds `git` in
#     any case, or a `$` / backtick plus a push / reset / clean / checkout / switch / add word
#     (60-day corpus: 7,815 more calls, ~23 ms each).
# Census (60 days, 475,462 calls; 10,519 replayed through both versions): 1 allow→block, a
# declared shared primary where a literal `git add -A` blocks the same way; 0 block→allow.
# RESIDUALS (stated): a substitution printing the WHOLE command (`$(echo git reset --hard)`);
# `$(echo git) checkout -b x` in a primary (unknown dir, ruled F4); a renamed or symlinked git
# (`g reset --hard`); on the legacy splitter, a quoted path holding a space.
#
# CD TARGET COMPLETED AT RUN TIME (2026-10-10, operator ruling R1(i), "Resolve, else
# unjudged"). A cd / pushd target that is ONE command substitution whose body is exactly
# `git [globals] rev-parse <--show-toplevel | --git-dir | --git-common-dir |
# --absolute-git-dir>` (optionally `--path-format=absolute`), plus literal text around
# it (`"$(git rev-parse --show-toplevel)"/sub`, `"$(git rev-parse --git-common-dir)/.."`),
# is EVALUATED: for each candidate dir of the scope the guard runs that rev-parse
# (read-only) as `git -C <dir> <the substitution's argv>`, then applies the prefix and
# suffix. The globals admitted are `-C <p>`, `--git-dir[=]<p>`, `--work-tree[=]<p>`,
# `--no-pager`, `-P` and `--no-optional-locks`; `-c` and every other global are never
# replayed (they would run model-chosen git config in this process), so such a target is
# not evaluated. The extractor recognises the shape structurally (revParseDescriptor, the
# tokenizer's K6 splice position) and ships it on the `--scoped` scope field as
# `,#<base64 JSON>`; this hook re-validates the argv grammar before running anything. A
# rev-parse that fails or prints nothing leaves the directory UNKNOWN (UNKNOWN_DIR: the
# primary-gated arms do not judge it as a primary). An UNQUOTED substitution whose
# output holds whitespace or a glob character (`* ? [`) is unknown too: bash would split
# or glob it. A relative result resolves against the shell's cwd, as the shell does.
# R1(ii): a target `$NAME` / `${NAME}` naming a same-string literal is FILLED (top level
# included, below). R1(iii): ANY other unknown target (`cd "$(mktemp -d)"`, `cd "$S"` with
# S from the environment) makes the scope's directory UNKNOWN_DIR, never `$HOME` and never
# a literal remainder: is_primary and declares_shared_primary return 1 for it, so clean,
# checkout, switch, add and the commit warn do not judge it; the reset arm is unchanged
# (every --hard blocks). A later absolute cd makes the scope known again, a relative cd
# from it stays unknown, `cd -` restores the previous dir; an ABSOLUTE global `-C` on the
# git command overrides the cwd, so `cd "$(mktemp -d)" && git -C <primary> checkout -b x`
# is still judged (the replay starts at the last absolute -C). Rejected for R1, with the
# measured 60-day cost: keep the prior dir (292 false blocks) and unknown = primary (432,
# all scratch fixtures such as `S="$CLAUDE_JOB_DIR/tmp/mut"; cd "$S"; git init; git add -A`).
# TOP-LEVEL FILL (R2, 2026-10-10): the CLI runs with --scoped only for this hook, and
# --scoped fills same-string literal assignments into TOP-LEVEL words exactly as bodies
# are, alternative values riding the `+` marker: `F=--force; git push origin main $F`
# reads `--force` and blocks. Positionals and names this string never assigns stay
# unknown; a word-leading `$HOME` stays as written (the extractor's homeKnown option) and
# _expand_home resolves it.
# RESIDUALS (stated): an env- or mktemp-sourced path that happens to be the primary is
# unjudged (the operator's ruled residual); a WRAPPED rev-parse (`dirname "$(git rev-parse
# --git-common-dir)"`, `2>/dev/null` inside the substitution) and a `-c` inside it are not
# evaluated; an absolute --git-dir after an unknown cd (no absolute -C) is unjudged; an
# unquoted substitution whose output holds whitespace or a glob character is unknown. (A
# `$NAME` head is filled since 2026-10-11: COMMAND WORD.)
#
# HP-028 discipline: all command inspection uses here-strings (`<<<`),
# never `cmd | grep -q`.

set -uo pipefail

INPUT=$(cat)

if ! command -v jq >/dev/null 2>&1; then exit 0; fi

CMD=$(jq -r '.tool_input.command // ""' <<<"$INPUT" 2>/dev/null || echo "")
[[ -n "$CMD" ]] || exit 0
# The session's cwd (stdin .cwd): every arm and every relative `cd` resolves
# against it, never the hook PROCESS cwd. The two differ for a propagated fire
# from an isolated subagent (HP-003: .cwd = the agent worktree, the hook runs at
# the parent's cwd). Absent, or not a directory → the process cwd.
HOOK_CWD=$(jq -r '.cwd // ""' <<<"$INPUT" 2>/dev/null || echo "")
[[ -n "$HOOK_CWD" && -d "$HOOK_CWD" ]] || HOOK_CWD="$PWD"
# Every arm needs a git command word: `git` in any case (`GIT.EXE`), or one completed at run
# time (COMMAND WORD below) followed by a gated subcommand. Anything else cannot trip an arm.
# Quotes and backslashes are dropped before matching: `g""it` and `re''set` run as git / reset.
CMD_BARE="${CMD//[\"\'\\]/}"
if [[ "${CMD_BARE,,}" != *git* ]]; then
  [[ "$CMD" == *[\$\`]* && "$CMD_BARE" =~ (^|[^[:alnum:]_-])(push|reset|clean|checkout|switch|add)([^[:alnum:]_-]|$) ]] || exit 0
fi

# ── Split the command into the simple commands that will execute ─────────
# The shared extractor prints `<argc>\0<scope>[+][@i,j…]\0<word>\0…` per command
# (--scoped): <scope> names the shell the command runs in ('0' = this Bash
# call; '0.3' = a subshell, $( ), pipeline stage or child shell inside it),
# `+` marks an alternative form of the previous command (a body's variable with
# several values) and `@i,j…` lists the word indices completed at run time
# (UNKNOWN WORDS; absent when none, and from a CLI older than 2026-10-09). Inside the
# `@` list a trailing `,#<base64>` carries the cd-target rev-parse descriptors (CD TARGET
# COMPLETED AT RUN TIME; base64 of a JSON array, read into SEG_RP; absent from a CLI
# older than 2026-10-10). Its exit code is appended as one more NUL field so an
# extractor failure cannot pass for "no commands": anything but `__rc=0` drops
# to the legacy splitter below.
SELF_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
SHELL_COMMANDS_CLI="${DHX_SHELL_COMMANDS_CLI:-$SELF_DIR/lib/shell-commands.js}"
FIELDS=()
EXTRACTED=0
if command -v node >/dev/null 2>&1 && [[ -f "$SHELL_COMMANDS_CLI" ]]; then
  mapfile -d '' -t FIELDS < <(node "$SHELL_COMMANDS_CLI" --scoped <<<"$CMD" 2>/dev/null; printf '__rc=%s\0' "$?")
  if [[ ${#FIELDS[@]} -gt 0 && "${FIELDS[-1]}" == "__rc=0" ]]; then
    unset 'FIELDS[-1]'
    EXTRACTED=1
  fi
fi

BLOCK_REASON=""
# The current command word's kind (COMMAND WORD): "" = literal `git`, `path` = a path to
# git, `unknown` = completed at run time, `wrapped` = a git word after an unknown one (the
# index run_segment sets in HEAD_AT); HEAD_WORD is the word as extracted.
HEAD_KIND="" HEAD_WORD="" HEAD_AT=""
# The current command's unknown word indices as ",i,j," (from the CLI's `@` list;
# empty on the legacy splitter path). See UNKNOWN WORDS in the header.
SEG_UNKNOWN=""
# The current command's rev-parse cd-target descriptors: the base64 payload after `,#` in
# the CLI's `@` list (empty when none). See CD TARGET COMPLETED AT RUN TIME.
SEG_RP=""
# WARN channel (commit arm, v1): non-blocking advisory on exit 0 — HP-049:
# systemMessage → user, hookSpecificOutput.additionalContext → model; plain
# stdout on exit 0 is debug-log-only for PreToolUse:Bash, so these are the
# only two visible paths short of a block.
WARN_REASON=""

# Running effective-cwd, carried across segments so a bare `cd <path>` segment
# redirects subsequent `git` segments (shell-state redirection). Empty = the
# session cwd ($HOOK_CWD) — no redirection.
RUNNING_CWD=""

# A directory this hook cannot know (CD TARGET COMPLETED AT RUN TIME): a cd whose target
# rev-parse failed. Every KNOWN entry of a scope's cwd list is "" (the session cwd) or an
# absolute path, so a value that is non-empty and does not start with `/` can never be one;
# the leading \x1f also keeps it out of any real relative path. Compare it quoted.
UNKNOWN_DIR=$'\x1funknown-dir'

# _expand_home <path> — the shell's own expansion of a leading `~`, `~/`, `$HOME` or
# `${HOME}` (the extractor keeps them literal); anything else is printed unchanged.
_expand_home() {
  local p="$1"
  case "$p" in
    "~") p="$HOME" ;;
    "~/"*) p="$HOME/${p#\~/}" ;;
    '$HOME'|'${HOME}') p="$HOME" ;;
    '$HOME/'*) p="$HOME/${p#\$HOME/}" ;;
    '${HOME}/'*) p="$HOME/${p#\$\{HOME\}/}" ;;
  esac
  printf '%s' "$p"
}

# _replay_args <running-cwd> <global-prefix-token...> — sets REPLAY to the git argument
# prefix that reaches the EFFECTIVE dir, shared by is_primary and declares_shared_primary.
# A known running cwd: `-C <cwd>` (or the session cwd) then the retained prefix, as before.
# UNKNOWN_DIR (CD TARGET COMPLETED AT RUN TIME): an absolute `-C` in the prefix overrides
# the cwd, so the prefix from the LAST absolute -C on is replayed (earlier -C pairs dropped,
# every other option kept in order); with none, return 1 — the dir is not judged. An
# absolute --git-dir with no absolute -C stays unjudged (stated residual).
REPLAY=()
_replay_args() {
  local run_cwd="$1"; shift
  local -a gp=("$@")
  local k=0 last=-1
  REPLAY=()
  if [[ "$run_cwd" != "$UNKNOWN_DIR" ]]; then
    REPLAY=(-C "${run_cwd:-$HOOK_CWD}" "${gp[@]}")
    return 0
  fi
  while [[ $k -lt ${#gp[@]} ]]; do
    case "${gp[$k]}" in
      -C) [[ "${gp[$((k + 1))]:-}" == /* ]] && last=$k; k=$((k + 2)); continue ;;
      --git-dir|--work-tree|--namespace|--super-prefix|-c) k=$((k + 2)); continue ;;
    esac
    k=$((k + 1))
  done
  [[ $last -ge 0 ]] || return 1
  k=0
  while [[ $k -lt ${#gp[@]} ]]; do
    case "${gp[$k]}" in
      -C)
        [[ $k -ge $last ]] && REPLAY+=(-C "${gp[$((k + 1))]:-}")
        k=$((k + 2)); continue ;;
      --git-dir|--work-tree|--namespace|--super-prefix|-c)
        REPLAY+=("${gp[$k]}" "${gp[$((k + 1))]:-}"); k=$((k + 2)); continue ;;
    esac
    REPLAY+=("${gp[$k]}")
    k=$((k + 1))
  done
  return 0
}

# is_primary <running-cwd> <global-prefix-token...> — true (return 0) when the
# EFFECTIVE post-redirection gitdir is the common gitdir (the primary). Resolve
# the effective dir by REPLAYING the retained ordered global prefix AND the
# running effective-cwd, then compare --absolute-git-dir == --git-common-dir
# (resolution shape copied from install-hooks.sh:76–82). CRITICAL anti-pattern
# (RESEARCH Pitfall 3 / the council-caught blanket-allow bug): test the
# EFFECTIVE dir, NOT the hook cwd — a redirected command from a lane that
# resolves to the common dir must report primary=true and BLOCK.
is_primary() {
  # An unknown directory is not judged as a primary (R1(iii)) unless an absolute -C
  # re-anchors it (_replay_args).
  _replay_args "$@" || return 1
  local -a rp=("${REPLAY[@]}")
  local absdir commondir
  # Replay the running-cwd redirection (cdopt) FIRST, then the retained git
  # global prefix (gp) — git applies -C/--git-dir in order; an empty effective
  # resolution (not a repo) is treated as NOT-primary (fail-open here is safe:
  # a non-repo target cannot corrupt the shared primary).
  # Use --path-format=absolute (git ≥2.31; host is 2.54) for BOTH rev-parses so
  # neither result is relative to git's effective working dir — this sidesteps
  # the "primary returns a bare relative .git for --git-common-dir" ambiguity
  # entirely, regardless of how many -C are composed in the prefix. (Resolution
  # shape is the install-hooks.sh:76–82 --absolute-git-dir == --git-common-dir
  # test, hardened to absolute path-format.)
  absdir=$(git "${rp[@]}" rev-parse --path-format=absolute --absolute-git-dir 2>/dev/null) || return 1
  commondir=$(git "${rp[@]}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  [[ -n "$absdir" && -n "$commondir" ]] || return 1
  local abs_real common_real
  abs_real=$(readlink -f "$absdir" 2>/dev/null || echo "$absdir")
  common_real=$(readlink -f "$commondir" 2>/dev/null || echo "$commondir")
  [[ "$abs_real" == "$common_real" ]]
}

# declares_shared_primary <running-cwd> <global-prefix-token...> — true (return 0)
# when the EFFECTIVE post-redirection repo declares itself a shared working tree in
# its `.planning/config.json`. Resolves the effective toplevel by replaying the SAME
# (cdopt, global-prefix) pair `is_primary` uses, so a redirected
# `git -C <shared> add -A` reads <shared>'s config, not the hook's cwd config.
#
# The key expression MIRRORS the four dhx skill binders byte-for-byte
# (`dhx/{discuss,disc-test}/references/discuss-finalize.md`, `dhx/review/references/
# review-workflow.md`, `dhx/test/SKILL.md`), which resolve SHARED_PRIMARY as
# `c.shared_primary || c.primary_must_stay_on_main || false`. jq's `//` treats
# `false` as empty and falls through, giving the same short-circuit as JS `||` —
# intentional parity. If the two ever diverge, the hook blocks a staging op the
# skills think is fine (or the reverse), which is worse than either behavior alone.
#
# FAIL-OPEN by design: no repo (bare gitdir, non-repo target), no
# `.planning/config.json`, unparseable JSON, or an undeclared repo all return 1 =>
# ALLOW. A repo that has not declared writer-concurrency is not this arm's concern,
# and `git add -A` cannot corrupt a tree nobody else is writing.
declares_shared_primary() {
  _replay_args "$@" || return 1
  local -a rp=("${REPLAY[@]}")
  local toplevel
  toplevel=$(git "${rp[@]}" rev-parse --path-format=absolute --show-toplevel 2>/dev/null) || return 1
  [[ -n "$toplevel" ]] || return 1
  local cfg="$toplevel/.planning/config.json"
  [[ -f "$cfg" ]] || return 1
  jq -e '(.shared_primary // .primary_must_stay_on_main // false) == true' "$cfg" >/dev/null 2>&1
}

# _skip_arg <start-index> <token...> — echo the index just past a flag's
# ARGUMENT, honoring a leading quote. The tokenizer is whitespace-split, so a
# quoted message spans many tokens; consuming only one would let the message's
# interior be parsed as command syntax (the `-m "... -- pkg ..."` false-pathspec
# class). An unquoted argument is exactly one token. An UNTERMINATED quote
# consumes the remainder — deliberately fail-SILENT: for a warn-only advisory a
# missed warn beats a warn that misquotes the command back at the user.
_skip_arg() {
  local idx="$1"; shift
  local -a toks=("$@")
  local t="${toks[$idx]:-}"
  [[ -n "$t" ]] || { printf '%s' "$idx"; return; }
  local q=""
  case "$t" in
    \"*) q='"' ;;
    \'*) q="'" ;;
  esac
  if [[ -z "$q" ]]; then printf '%s' "$((idx + 1))"; return; fi
  # Fully-quoted single token (`"msg"`) — closes on itself. Length>1 guards the
  # degenerate lone-quote token.
  if [[ ${#t} -gt 1 && "$t" == *"$q" ]]; then printf '%s' "$((idx + 1))"; return; fi
  idx=$((idx + 1))
  while [[ $idx -lt ${#toks[@]} ]]; do
    if [[ "${toks[$idx]}" == *"$q" ]]; then printf '%s' "$((idx + 1))"; return; fi
    idx=$((idx + 1))
  done
  printf '%s' "$idx"
}

# is_redirected <global-prefix-token...> — the reset truth-table predicate:
# true when a gitdir redirection is present (any retained global option that
# changes the effective gitdir: -C / --git-dir / --work-tree). A running `cd`
# also counts (handled separately at the call site via RUNNING_CWD).
is_redirected() {
  local t
  for t in "$@"; do
    case "$t" in
      -C|--git-dir|--git-dir=*|--work-tree|--work-tree=*) return 0 ;;
    esac
  done
  return 1
}

# _is_git_word <word> — true when the word names git: its basename (after the last `/`, or the
# whole word) is `git`, or `git.exe` in any case (drvfs resolves case-insensitively: GIT.EXE
# runs Git for Windows; measured 2026-10-11). Plain `git` stays case-sensitive: on a Linux
# filesystem `GIT` names a different file. See COMMAND WORD in the header.
_is_git_word() {
  # Quote characters only survive on the legacy splitter's raw tokens (`"/usr/bin/git"`).
  local b="${1//[\"\']/}"
  b="${b##*/}"
  [[ "$b" == "git" || "${b,,}" == "git.exe" ]]
}

# _unknown_option <index> <word> — true when the extractor listed word <index> as
# completed at run time (SEG_UNKNOWN) AND its known text is an option name: it
# starts with `-` and holds no `=`. A `--name=$(…)` word keeps a literal option
# name, and none of the gated flags takes a value. Parameter expansion only (HP-028).
_unknown_option() {
  [[ -n "$SEG_UNKNOWN" && "$SEG_UNKNOWN" == *",$1,"* ]] || return 1
  [[ "$2" == -* && "$2" != *=* ]]
}

# _rp_valid_argv <argv…> — the cd-target rev-parse grammar (CD TARGET COMPLETED AT RUN
# TIME), re-checked here before anything runs: path / no-arg globals, `rev-parse`, then
# exactly one path flag plus at most one `--path-format=absolute`, nothing else.
_rp_valid_argv() {
  local -a a=("$@")
  local n=${#a[@]} k=0 flags=0 pf=0
  while [[ $k -lt $n && "${a[$k]}" != "rev-parse" ]]; do
    case "${a[$k]}" in
      -C|--git-dir|--work-tree) [[ $((k + 1)) -lt $n ]] || return 1; k=$((k + 2)) ;;
      --git-dir=*|--work-tree=*|--no-pager|-P|--no-optional-locks) k=$((k + 1)) ;;
      *) return 1 ;;
    esac
  done
  [[ "${a[$k]:-}" == "rev-parse" ]] || return 1
  k=$((k + 1))
  while [[ $k -lt $n ]]; do
    case "${a[$k]}" in
      --show-toplevel|--git-dir|--git-common-dir|--absolute-git-dir) flags=$((flags + 1)) ;;
      --path-format=absolute) pf=$((pf + 1)) ;;
      *) return 1 ;;
    esac
    k=$((k + 1))
  done
  [[ $flags -eq 1 && $pf -le 1 ]]
}

# _rp_decode <word-index> — read word <index>'s descriptor from SEG_RP into RP_DQ,
# RP_PRE, RP_SUF and RP_ARGV. Returns 1 when there is none or its argv fails the grammar.
RP_DQ="" RP_PRE="" RP_SUF=""
RP_ARGV=()
_rp_decode() {
  local -a f=()
  mapfile -d '' -t f < <(jq -Rj --argjson i "$1" \
    '@base64d | fromjson | map(select(.i == $i)) | first // empty | ((.dq|tostring), .pre, .suf, .argv[]) | (. + "\u0000")' \
    <<<"$SEG_RP" 2>/dev/null)
  [[ ${#f[@]} -ge 4 ]] || return 1
  RP_DQ="${f[0]}"; RP_PRE="${f[1]}"; RP_SUF="${f[2]}"
  RP_ARGV=("${f[@]:3}")
  _rp_valid_argv "${RP_ARGV[@]}"
}

# _rp_eval <dir> — the directory the decoded target names when the shell is in <dir>:
# `git -C <dir> <argv>` (path values through _expand_home, as the global prefix is), then
# prefix + output + suffix, a relative result resolved against <dir> (the shell's cwd).
# Prints it, or returns 1: rev-parse failed or printed nothing, or an unquoted output
# would be word-split or globbed.
_rp_eval() {
  local dir="$1" out v t k=0
  local -a a=()
  while [[ $k -lt ${#RP_ARGV[@]} ]]; do
    t="${RP_ARGV[$k]}"
    case "$t" in
      -C|--git-dir|--work-tree)
        a+=("$t" "$(_expand_home "${RP_ARGV[$((k + 1))]:-}")"); k=$((k + 2)); continue ;;
      --git-dir=*|--work-tree=*) a+=("${t%%=*}=$(_expand_home "${t#*=}")") ;;
      *) a+=("$t") ;;
    esac
    k=$((k + 1))
  done
  out=$(git -C "$dir" "${a[@]}" 2>/dev/null) || return 1
  [[ -n "$out" ]] || return 1
  if [[ "$RP_DQ" != "true" ]] && [[ "$out" == *[[:space:]]* || "$out" == *[*?[]* ]]; then
    return 1
  fi
  v=$(_expand_home "$RP_PRE$out$RP_SUF")
  [[ "$v" == /* ]] || v="$dir/$v"
  printf '%s' "$v"
}

# Returns:
#   0  segment allowed (no block)
#   1  segment blocked; sets BLOCK_REASON
# Reads/updates RUNNING_CWD (a bare `cd <path>` segment updates it).
inspect_segment() {
  # One simple command's words: dequoted by the shared extractor (or, in the
  # degraded legacy path, whitespace-split).
  local -a tokens=("$@")
  [[ ${#tokens[@]} -gt 0 ]] || return 0

  local i=0
  HEAD_KIND="" HEAD_WORD="${tokens[0]}"
  # A command word completed at run time may BE git (COMMAND WORD in the header): judge the
  # rest as git's arguments; run_segment says so in the reason. Never a `cd` (a cd target is
  # word 1), and the empty text it may carry is not shell noise to skip.
  if [[ -n "$HEAD_AT" ]]; then
    # The wrapper reading (run_segment): an unknown word 0 may be a wrapper (`command`, `env`,
    # `sudo`), so the first later word naming git is the command word.
    HEAD_KIND=wrapped
    i=$HEAD_AT
  elif [[ -n "$SEG_UNKNOWN" && "$SEG_UNKNOWN" == *",0,"* ]]; then
    HEAD_KIND=unknown
    i=1
  fi

  # Strip leading shell-noise (a trimmed segment can start with empty token)
  while [[ -z "$HEAD_KIND" && $i -lt ${#tokens[@]} && -z "${tokens[$i]}" ]]; do
    i=$((i + 1))
  done

  # ── Shell-state redirection (legacy splitter only — the extracted path tracks
  # `cd` per shell scope in the main loop and never passes a `cd` here): a bare
  # `cd <path>` segment updates the running effective-cwd so subsequent `git`
  # segments resolve against it. Resolve relative paths against the prior
  # running cwd.
  if [[ -z "$HEAD_KIND" && "${tokens[$i]:-}" == "cd" ]]; then
    local target
    target="$(_expand_home "${tokens[$((i + 1))]:-}")"
    if [[ -n "$target" ]]; then
      case "$target" in
        /*) RUNNING_CWD="$target" ;;
        *)
          local base="${RUNNING_CWD:-$HOOK_CWD}"
          RUNNING_CWD="$base/$target" ;;
      esac
    fi
    return 0
  fi

  # The command word must name git (assignments and wrappers were stripped upstream):
  # `git`, or a path to it — `/usr/bin/git`, `./git`, `.../cmd/git.exe` (_is_git_word).
  if [[ -z "$HEAD_KIND" || "$HEAD_KIND" == "wrapped" ]]; then
    _is_git_word "${tokens[$i]:-}" || return 0
    HEAD_WORD="${tokens[$i]}"
    [[ "$HEAD_KIND" == "wrapped" || "$HEAD_WORD" == "git" ]] || HEAD_KIND=path
    i=$((i + 1))
  fi

  # ── Skip git global options to find the subcommand, RETAINING the ordered
  # prefix (codex HIGH — "skips but does not retain"). Every -C/--git-dir/
  # --work-tree/-c (incl. multiple -C) is appended in order to global_prefix so
  # the rev-parse effective-dir resolution sees exactly what git would.
  local -a global_prefix=()
  while [[ $i -lt ${#tokens[@]} ]]; do
    local t="${tokens[$i]}"
    case "$t" in
      # arg-takers (consume next token) — RETAIN both the flag and its arg
      -C|--git-dir|--work-tree|--namespace|--super-prefix)
        global_prefix+=("$t" "$(_expand_home "${tokens[$((i + 1))]:-}")")
        i=$((i + 2)); continue ;;
      # -c standalone — consumes next (the k=v pair). NOT gitdir-affecting, but
      # retain it so the replay is byte-faithful.
      -c)
        global_prefix+=("$t" "${tokens[$((i + 1))]:-}")
        i=$((i + 2)); continue ;;
      # =-form globals (self-contained, single token)
      --git-dir=*|--work-tree=*)
        global_prefix+=("${t%%=*}=$(_expand_home "${t#*=}")")
        i=$((i + 1)); continue ;;
      --namespace=*|--super-prefix=*|--exec-path=*)
        global_prefix+=("$t")
        i=$((i + 1)); continue ;;
      # -c with key=value bundled (e.g., -chttp.proxy=foo)
      -c?*)
        global_prefix+=("$t")
        i=$((i + 1)); continue ;;
      # no-arg globals
      -p|-P|--paginate|--no-pager|--bare|--no-replace-objects|--no-optional-locks)
        global_prefix+=("$t")
        i=$((i + 1)); continue ;;
      --literal-pathspecs|--glob-pathspecs|--noglob-pathspecs|--icase-pathspecs)
        global_prefix+=("$t")
        i=$((i + 1)); continue ;;
      --exec-path|--html-path|--man-path|--info-path|--version|--help)
        global_prefix+=("$t")
        i=$((i + 1)); continue ;;
      # Any other option is a global git accepts or rejects — never the subcommand
      # (2026-10-07 review: `git --no-advice reset --hard` used to read
      # `--no-advice` as the subcommand and pass every arm). Not retained: none of
      # them moves the gitdir. git's value-taking globals are all listed above.
      -*)
        i=$((i + 1)); continue ;;
      # First non-option token is the subcommand
      *)
        break ;;
    esac
  done

  local subcommand="${tokens[$i]:-}"
  i=$((i + 1))

  # The directory the primary-gated arms (clean, checkout, switch, add) judge. A command word
  # completed at run time can hide its own globals (`G="git -C $R"; $G add -A`), so its
  # directory is UNKNOWN_DIR, exactly as an unknown cd target's is (R1(iii)): not judged unless
  # an absolute -C in the visible words re-anchors it. So can an unknown wrapper (`env -C`).
  # reset and push do not read it.
  local gate_cwd="$RUNNING_CWD"
  [[ "$HEAD_KIND" == "unknown" || "$HEAD_KIND" == "wrapped" ]] && gate_cwd="$UNKNOWN_DIR"

  case "$subcommand" in
    push)
      # ── Walk push arguments for force-flags and +refspec (UNCHANGED) ──────
      while [[ $i -lt ${#tokens[@]} ]]; do
        local t="${tokens[$i]}"
        # An option word completed at run time may be --force (UNKNOWN WORDS).
        if _unknown_option "$i" "$t"; then
          BLOCK_REASON="option word '$t...' is completed at run time (a \$( ) / backtick substitution or an unresolved variable), so it may be --force; write the flag literally (force-push: --force-with-lease)"
          return 1
        fi
        case "$t" in
          # Explicit allow: GIT-SAFE-07 safe variants (matched FIRST so the
          # --force whole-token check below cannot trip on the prefix)
          --force-with-lease|--force-with-lease=*|--force-if-includes)
            i=$((i + 1)); continue ;;
          # BLOCK: bare --force (whole-token, substring-trap safe)
          --force)
            BLOCK_REASON="--force flag present (use --force-with-lease)"
            return 1 ;;
          # BLOCK: single-dash short cluster containing 'f' (e.g., -f, -fu, -uf)
          # The pattern -[a-zA-Z]+ requires a single leading dash, so --foo
          # cannot match here.
          -*)
            if [[ "$t" =~ ^-[a-zA-Z]+$ && "$t" == *f* ]]; then
              BLOCK_REASON="-f short-flag cluster '$t' (use --force-with-lease)"
              return 1
            fi
            # Other unknown flags — skip
            i=$((i + 1)); continue ;;
          # Positional — could be a refspec. Check for leading `+` on any
          # colon-delimited component (`+ref`, `+src:dst`, `src:+dst`).
          *)
            if [[ "$t" == *+* ]]; then
              local IFS_BAK="$IFS"
              IFS=':'
              local -a parts
              read -ra parts <<<"$t"
              IFS="$IFS_BAK"
              local p
              for p in "${parts[@]}"; do
                if [[ "$p" == +* ]]; then
                  BLOCK_REASON="refspec '$t' has leading '+' (force-push via refspec; use --force-with-lease)"
                  return 1
                fi
              done
            fi
            i=$((i + 1)); continue ;;
        esac
      done
      return 0
      ;;

    reset)
      # ── RESET one-truth-table arm (D-06 fail-closed, block-ALL-redirected) ─
      # Walk args (stop flag-interpretation at `--`) for a whole-token --hard.
      local has_hard=0 seen_ddash=0 unknown_tok=""
      local j=$i
      while [[ $j -lt ${#tokens[@]} ]]; do
        local t="${tokens[$j]}"
        # An option word completed at run time may be --hard (UNKNOWN WORDS); it is
        # consumed here, so it never counts as the `--` separator.
        if [[ $seen_ddash -eq 0 ]] && _unknown_option "$j" "$t"; then
          [[ -n "$unknown_tok" ]] || unknown_tok="$t"
          j=$((j + 1)); continue
        fi
        if [[ $seen_ddash -eq 0 && ( "$t" == "--" || "$t" == "--end-of-options" ) ]]; then
          seen_ddash=1; j=$((j + 1)); continue
        fi
        # git accepts any unambiguous prefix: --h, --ha, --har (2026-10-07 review).
        if [[ $seen_ddash -eq 0 && "$t" =~ ^--h(a(r(d)?)?)?$ ]]; then
          has_hard=1
        fi
        j=$((j + 1))
      done
      # A literal --hard keeps its own reason; an unknown option word alone gets this one.
      if [[ $has_hard -eq 0 && -n "$unknown_tok" ]]; then
        BLOCK_REASON="reset option word '$unknown_tok...' is completed at run time, so it may be --hard; write the flag literally"
        return 1
      fi
      [[ $has_hard -eq 1 ]] || return 0
      # Every reset --hard blocks, bare or redirected (see THE RESET RULE).
      if is_redirected "${global_prefix[@]}" || [[ -n "$RUNNING_CWD" ]]; then
        BLOCK_REASON="redirected 'reset --hard' (-C/--git-dir/cd redirection — blocked fail-closed)"
      else
        BLOCK_REASON="'reset --hard' discards uncommitted work (blocked in any flag order — the deny string only matches it written first)"
      fi
      return 1
      ;;

    clean)
      # ── CLEAN arm — ALLOW-FIRST dry-run; else block force when GITDIR==COMMON
      # (stop flag-interpretation at `--` so a `clean -- -f` pathspec is NOT a
      # force flag). Mirror the --force-with-lease-before---force ALLOW-FIRST
      # discipline.
      local has_force=0 has_dryrun=0 seen_ddash=0 force_tok=""
      local j=$i
      while [[ $j -lt ${#tokens[@]} ]]; do
        local t="${tokens[$j]}"
        # An option word completed at run time may be a force flag (UNKNOWN WORDS):
        # consumed here, never a separator, a dry-run or a negator.
        if [[ $seen_ddash -eq 0 ]] && _unknown_option "$j" "$t"; then
          has_force=1; force_tok="$t... (completed at run time)"; j=$((j + 1)); continue
        fi
        if [[ $seen_ddash -eq 0 && ( "$t" == "--" || "$t" == "--end-of-options" ) ]]; then
          seen_ddash=1; j=$((j + 1)); continue
        fi
        if [[ $seen_ddash -eq 0 ]]; then
          case "$t" in
            -n|--dry-run) has_dryrun=1 ;;
            --force) has_force=1; force_tok="$t" ;;
            -*)
              # whole-token short cluster containing 'f' (e.g. -f, -fd, -fdx,
              # -ff, -ffd). The ^-[a-zA-Z]+$ guard means --foo cannot match.
              if [[ "$t" =~ ^-[a-zA-Z]+$ && "$t" == *f* ]]; then
                has_force=1; force_tok="$t"
              fi
              ;;
          esac
        fi
        j=$((j + 1))
      done
      # ALLOW-FIRST: an explicit dry-run is non-destructive regardless.
      [[ $has_dryrun -eq 1 ]] && return 0
      [[ $has_force -eq 1 ]] || return 0
      if is_primary "$gate_cwd" "${global_prefix[@]}"; then
        BLOCK_REASON="'clean $force_tok' force-cleans the common/primary gitdir (deletes untracked files tree-wide on the shared checkout)"
        return 1
      fi
      return 0
      ;;

    checkout)
      # ── CHECKOUT arm — block the off-base branch-CREATE in ALL git-2.54 forms
      # when GITDIR==COMMON. Separated -b/-B, ATTACHED -bfoo/-Bfoo, and
      # --orphan[=foo]. Plain `checkout <path>`/`checkout <branch>` is left
      # alone. Stop flag-interpretation at `--` (a `checkout -- -b` is a
      # pathspec, not a create).
      local is_create=0 create_tok="" seen_ddash=0
      local j=$i
      while [[ $j -lt ${#tokens[@]} ]]; do
        local t="${tokens[$j]}"
        # An option word completed at run time may be a create flag (UNKNOWN WORDS).
        if [[ $seen_ddash -eq 0 ]] && _unknown_option "$j" "$t"; then
          is_create=1; create_tok="$t... (completed at run time)"; j=$((j + 1)); continue
        fi
        if [[ $seen_ddash -eq 0 && ( "$t" == "--" || "$t" == "--end-of-options" ) ]]; then
          seen_ddash=1; j=$((j + 1)); continue
        fi
        if [[ $seen_ddash -eq 0 ]]; then
          case "$t" in
            -b|-B) is_create=1; create_tok="$t" ;;
            --orphan|--orphan=*) is_create=1; create_tok="$t" ;;
            # ATTACHED-argument: -bfoo / -Bfoo (a token matching ^-[bB][^-].*)
            -[bB][!-]*) is_create=1; create_tok="$t" ;;
          esac
        fi
        j=$((j + 1))
      done
      [[ $is_create -eq 1 ]] || return 0
      if is_primary "$gate_cwd" "${global_prefix[@]}"; then
        BLOCK_REASON="off-base branch-create 'checkout $create_tok' in the primary (retargets the shared HEAD symref; use 'worktree add -b' for isolated lanes)"
        return 1
      fi
      return 0
      ;;

    switch)
      # ── SWITCH arm — block the create in ALL git-2.54 forms when
      # GITDIR==COMMON. Separated -c/-C/--create/--force-create, ATTACHED
      # -cfoo/-Cfoo, =value alias --create=foo/--force-create=foo, and
      # --orphan[=foo]. NOTE the `switch -C` collision: -C here is switch's
      # --force-create (the global -C <path> was already consumed/RETAINED by
      # the skipper before landing on the subcommand) — a future editor must
      # not mis-handle it as a global redirection. Stop at `--`.
      local is_create=0 create_tok="" seen_ddash=0
      local j=$i
      while [[ $j -lt ${#tokens[@]} ]]; do
        local t="${tokens[$j]}"
        # An option word completed at run time may be a create flag (UNKNOWN WORDS).
        if [[ $seen_ddash -eq 0 ]] && _unknown_option "$j" "$t"; then
          is_create=1; create_tok="$t... (completed at run time)"; j=$((j + 1)); continue
        fi
        if [[ $seen_ddash -eq 0 && ( "$t" == "--" || "$t" == "--end-of-options" ) ]]; then
          seen_ddash=1; j=$((j + 1)); continue
        fi
        if [[ $seen_ddash -eq 0 ]]; then
          case "$t" in
            -c|-C) is_create=1; create_tok="$t" ;;
            --create|--force-create) is_create=1; create_tok="$t" ;;
            --create=*|--force-create=*) is_create=1; create_tok="$t" ;;
            --orphan|--orphan=*) is_create=1; create_tok="$t" ;;
            # ATTACHED-argument: -cfoo / -Cfoo (a token matching ^-[cC][^-].*)
            -[cC][!-]*) is_create=1; create_tok="$t" ;;
          esac
        fi
        j=$((j + 1))
      done
      [[ $is_create -eq 1 ]] || return 0
      if is_primary "$gate_cwd" "${global_prefix[@]}"; then
        BLOCK_REASON="off-base branch-create 'switch $create_tok' in the primary (retargets the shared HEAD symref; use 'worktree add -b' for isolated lanes)"
        return 1
      fi
      return 0
      ;;

    add)
      # ── ADD arm — block the whole-index sweep on a DECLARED shared primary ───
      # `git add -A` stages EVERY change in the tree, including files a concurrent
      # session staged but has not yet committed. On a shared working tree the index
      # is shared state, so the next `git commit` in EITHER session carries the
      # other's work. Two documented incidents on `~/repos/skills` (2026-06-04,
      # 9 files; 2026-07-07, 4 files). Disjoint file sets do NOT protect you.
      #
      # Synonyms per git-add(1): `-A`, `--all`, `--no-ignore-removal` are the same
      # flag; `--no-all` / `--ignore-removal` negate it (last-wins, as git does).
      # ALLOW-FIRST `-n`/`--dry-run` (stages nothing) mirrors the clean arm's
      # discipline. Stop flag-interpretation at `--`.
      local all_state=0 all_tok="" has_dryrun=0 seen_ddash=0
      local j=$i
      while [[ $j -lt ${#tokens[@]} ]]; do
        local t="${tokens[$j]}"
        # An option word completed at run time may be -A (UNKNOWN WORDS): consumed
        # here, never a separator, a dry-run or a negator.
        if [[ $seen_ddash -eq 0 ]] && _unknown_option "$j" "$t"; then
          all_state=1; all_tok="$t... (completed at run time)"; j=$((j + 1)); continue
        fi
        if [[ $seen_ddash -eq 0 && ( "$t" == "--" || "$t" == "--end-of-options" ) ]]; then
          seen_ddash=1; j=$((j + 1)); continue
        fi
        if [[ $seen_ddash -eq 0 ]]; then
          case "$t" in
            # Negators first — they win when they appear later (git's last-wins).
            --no-all|--ignore-removal) all_state=0 ;;
            -A|--all|--no-ignore-removal) all_state=1; all_tok="$t" ;;
            -n|--dry-run) has_dryrun=1 ;;
            -*)
              # Single-dash cluster (`-Av`, `-vA`, `-nA`). The ^-[a-zA-Z]+$ guard
              # means `--all` cannot reach here. Case-SENSITIVE on purpose: `-N`
              # (intent-to-add) contains no `A`, and `-N` is not a sweep.
              if [[ "$t" =~ ^-[a-zA-Z]+$ ]]; then
                [[ "$t" == *A* ]] && { all_state=1; all_tok="$t"; }
                [[ "$t" == *n* ]] && has_dryrun=1
              fi
              ;;
          esac
        fi
        j=$((j + 1))
      done
      # ALLOW-FIRST: an explicit dry-run stages nothing regardless.
      [[ $has_dryrun -eq 1 ]] && return 0
      [[ $all_state -eq 1 ]] || return 0
      # BOTH predicates, in this order: primary-ness is cheap and rules out lanes
      # (where `add -A` is safe and common); the declaration is what separates a
      # SHARED primary from the 16 solo primaries where `add -A` is routine.
      if is_primary "$gate_cwd" "${global_prefix[@]}" \
         && declares_shared_primary "$gate_cwd" "${global_prefix[@]}"; then
        BLOCK_REASON="'add $all_tok' stages the WHOLE index on a declared shared primary (sweeps a concurrent session's staged-but-uncommitted work into your next commit)"
        return 1
      fi
      return 0
      ;;

    commit)
      # ── COMMIT arm (WARN, not deny — v1) — the dir-pathspec sweep shape ──────
      # `git commit -- <dir>` records the WORKING-TREE content of EVERY changed
      # file under <dir>, including files a concurrent session staged from a
      # different content state — the add-arm's sweep class, one step later and
      # terminal (the commit is durable). Deny lives one layer up: git_safe_commit
      # (git-safe.sh @1.7) REFUSES dir pathspecs outright, and the dhx-commit
      # wrapper routes through it. This arm is the backstop for a raw `git commit`
      # issued outside the lib — WARN via additionalContext (exit 0), so the model
      # sees the hazard and can re-issue with file paths or the wrapper.
      #
      # Gated on the SAME predicate pair as the add arm, for the same over-block
      # reason: committing a directory pathspec is routine and harmless in a solo
      # repo and in a worktree lane (own index). Writer-concurrency is the
      # discriminator, and only the repo can declare that.
      # Pathspec harvest. TWO shapes carry a pathspec, and collecting only the
      # first leaves the identical sweep uncovered:
      #   (1) after a bare `--`            git commit -m msg -- pkg
      #   (2) POSITIONAL, no `--` at all   git commit -m msg pkg   ← equally real
      # Confirmed 2026-07-23: form (2) commits pkg/ exactly like form (1).
      #
      # A message argument must be CONSUMED, not walked: the tokenizer is
      # whitespace-split (v1 floor), so a `--` inside `-m "drop the -- pkg note"`
      # otherwise reads as the separator and fabricates a pathspec that is not in
      # the command at all — a warn asserting something false about what the user
      # typed. This arm is the first to read post-`--` content as meaningful (every
      # other arm STOPS there), so it is the first exposed to that class.
      # _skip_arg follows an opening quote to its closing token; unquoted args
      # consume exactly one token.
      # A command word completed at run time is only judged where it would block (COMMAND WORD).
      [[ "$HEAD_KIND" == "unknown" || "$HEAD_KIND" == "wrapped" ]] && return 0
      local seen_ddash=0
      local -a specs=()
      local j=$i
      while [[ $j -lt ${#tokens[@]} ]]; do
        local t="${tokens[$j]}"
        if [[ $seen_ddash -eq 0 ]]; then
          if [[ "$t" == "--" ]]; then
            seen_ddash=1; j=$((j + 1)); continue
          fi
          case "$t" in
            # git-commit(1) arg-takers. `-C`/`-c` here are reuse/reedit-message
            # (the GLOBAL -C <path> was consumed by the skipper before the
            # subcommand) — a future editor must not mis-handle the collision.
            -m|-F|-C|-c|-t|-S|--message|--file|--reuse-message|--reedit-message|--template|--author|--date|--cleanup|--fixup|--squash|--trailer|--gpg-sign)
              j=$(_skip_arg $((j + 1)) "${tokens[@]}"); continue ;;
            # =-form and attached-arg flags are self-contained single tokens.
            --*=*|-[mFCctS]?*)
              j=$((j + 1)); continue ;;
            -*)
              j=$((j + 1)); continue ;;
            *)
              # Positional → form (2) pathspec.
              specs+=("$t"); j=$((j + 1)); continue ;;
          esac
        fi
        specs+=("$t")
        j=$((j + 1))
      done
      [[ ${#specs[@]} -gt 0 ]] || return 0
      # Resolve each pathspec against the EFFECTIVE working dir: the running cd
      # target (or the session cwd, $HOOK_CWD), then each retained global `-C <path>`
      # applied in order — matching git's own chdir sequence. --git-dir does not
      # chdir, so it deliberately does not participate here.
      local eff="${RUNNING_CWD:-$HOOK_CWD}"
      local k=0
      while [[ $k -lt ${#global_prefix[@]} ]]; do
        if [[ "${global_prefix[$k]}" == "-C" ]]; then
          local carg="${global_prefix[$((k + 1))]:-}"
          case "$carg" in
            /*) eff="$carg" ;;
            ?*) eff="$eff/$carg" ;;
          esac
          k=$((k + 2)); continue
        fi
        k=$((k + 1))
      done
      # Still derived from an unknown directory (no absolute -C re-anchored it): not judged
      # (CD TARGET COMPLETED AT RUN TIME) — no warn.
      [[ "$eff" == "$UNKNOWN_DIR"* ]] && return 0
      local s resolved
      for s in "${specs[@]}"; do
        case "$s" in
          /*) resolved="$s" ;;
          *)  resolved="$eff/$s" ;;
        esac
        # A symlink is a single index entry, never a sweep surface (mirrors the
        # git-safe dir-shape exemption); -d alone would follow it.
        if [[ -d "$resolved" && ! -L "$resolved" ]]; then
          if is_primary "$RUNNING_CWD" "${global_prefix[@]}" \
             && declares_shared_primary "$RUNNING_CWD" "${global_prefix[@]}"; then
            WARN_REASON="'commit -- $s' carries a DIRECTORY pathspec on a declared shared primary: it commits the working-tree content of every changed file under it, including a peer session's staged work. Commit explicit FILE paths (or use ~/.claude/dhx-tools/dhx-commit, which refuses this shape)."
          fi
          return 0
        fi
      done
      return 0
      ;;

    *)
      # Not a subcommand this hook gates (incl. `worktree`, which does NOT route
      # through checkout/switch — `worktree add -b lane` is the sanctioned
      # creation path and is UNAFFECTED; its first token is `worktree`, not `add`,
      # so the add arm above never sees it).
      return 0
      ;;
  esac
}

# Inspect one command's words; on a block, print the refusal and exit 2.
run_segment() {
  SEGMENT="$*"
  HEAD_AT=""
  if inspect_segment "$@"; then
    # A command word completed at run time may also be a WRAPPER (`$W git reset --hard` with
    # W=command): judge again from the first later word naming git (COMMAND WORD).
    [[ "$HEAD_KIND" == "unknown" ]] || return 0
    local k=1 a=("$@")
    while [[ $k -lt ${#a[@]} ]] && ! _is_git_word "${a[$k]}"; do k=$((k + 1)); done
    [[ $k -lt ${#a[@]} ]] || return 0
    HEAD_AT=$k
    inspect_segment "$@" && return 0
  fi
  case "$HEAD_KIND" in
    unknown) BLOCK_REASON="a command word completed at run time (a \$( ) / backtick substitution or an unresolved variable), read as git: $BLOCK_REASON — if git is meant, write \`git\` literally" ;;
    wrapped) BLOCK_REASON="'$HEAD_WORD' after a command word completed at run time (it may be a wrapper such as command / env / sudo): $BLOCK_REASON" ;;
    path) BLOCK_REASON="path-qualified git '$HEAD_WORD': $BLOCK_REASON" ;;
  esac
  cat >&2 <<EOF
BLOCKED: git destructive-op guard tripped on $BLOCK_REASON

  command: $CMD
  segment: $SEGMENT

This guard closes the SYNTACTIC bypasses that prefix-anchored deny strings
structurally cannot see — force-push via +refspec / -f, 'reset --hard' in
any flag order (bare or redirected), and (AUTHZ-01) 'clean -f' aimed at the
shared common gitdir plus
off-base 'checkout -b'/'switch -c' in the primary that retarget the shared
HEAD symref, plus a whole-index 'add -A' on a declared shared primary.

Safe alternatives:
  - force-push:        --force-with-lease (or --force-if-includes)
  - isolated branch:   git worktree add ../<dir> -b <branch>   (NOT checkout -b
                       in the primary — that moves the shared HEAD for every
                       concurrent session)
  - staging:           git add -- <path> [<path>...]   (name every path; on a
                       shared tree 'add -A' also stages whatever a concurrent
                       session left in the index, and your next commit takes it)

No reset / force-move recovery command is offered above — that is doctrine,
not an omission. Agent runtime is verify-only fail-closed, and every command
swap was considered and rejected by cross-AI council (2026-05-08).
The canonical deny-history record is not reachable from this tree; read it at
  /home/dhx/repos/cross-repo/docs/research/2026-05-08-git-reset-hard-worktree-deny-history.md

If this command is genuinely correct, invoke git directly outside Claude's
Bash tool. This guard is an accident tripwire for the shared working tree,
not an unforgeable boundary.
EOF
  echo "BLOCKED: git destructive-op guard tripped on $BLOCK_REASON"
  exit 2
}

# Running `cd` per shell scope: SCOPE_CWDS[<scope>] is the list of directories
# that scope may be in, each entry ending in $RS ("" = the session cwd, $HOOK_CWD). A scope
# without an entry inherits its nearest ancestor's, so a `cd` inside `( )`,
# `$( )`, a pipeline stage or `bash -c` never moves the outer shell. A `cd`
# with alternative forms leaves several candidates, and every later git
# command in that scope is checked against each.
RS=$'\x1e'
declare -A SCOPE_CWDS=()
declare -A CD_BASE=()
declare -A PREV_CWDS=()
scope_cwds() {
  local s="$1"
  while :; do
    if [[ -n "${SCOPE_CWDS[$s]+x}" ]]; then printf '%s' "${SCOPE_CWDS[$s]}"; return 0; fi
    [[ "$s" == *.* ]] || { printf '%s' "$RS"; return 0; }
    s="${s%.*}"
  done
}

if [[ $EXTRACTED -eq 1 ]]; then
  idx=0
  while [[ $idx -lt ${#FIELDS[@]} ]]; do
    n="${FIELDS[$idx]}"
    [[ "$n" =~ ^[0-9]+$ ]] || break
    sc="${FIELDS[$((idx + 1))]:-0}"
    SEG_UNKNOWN=""
    SEG_RP=""
    # `,#<base64>` closes the `@` list (CD TARGET COMPLETED AT RUN TIME): cut it first.
    if [[ "$sc" == *#* ]]; then SEG_RP="${sc#*#}"; sc="${sc%%#*}"; sc="${sc%,}"; fi
    if [[ "$sc" == *@* ]]; then SEG_UNKNOWN=",${sc#*@},"; sc="${sc%%@*}"; fi
    alt=0
    if [[ "$sc" == *+ ]]; then alt=1; sc="${sc%+}"; fi
    seg=("${FIELDS[@]:$((idx + 2)):$n}")
    idx=$((idx + n + 2))
    [[ $n -gt 0 ]] || continue
    if [[ "${seg[0]}" == "cd" || "${seg[0]}" == "pushd" || "${seg[0]}" == "popd" ]]; then
      # cd [-L|-P|-e|-@]… [--] [dir]: no dir = $HOME; `cd -`, `popd` and a bare
      # `pushd` go back to the scope's previous directory (OLDPWD, tracked from the
      # last cd in this scope; unknown before it, so the scope stays where it is).
      ci=1
      while [[ $ci -lt $n && "${seg[$ci]}" =~ ^-[LPe@]+$ ]]; do ci=$((ci + 1)); done
      [[ "${seg[$ci]:-}" == "--" ]] && ci=$((ci + 1))
      target="${seg[$ci]:-}"
      # A target word completed at run time (CD TARGET COMPLETED AT RUN TIME): with a
      # rev-parse descriptor it is evaluated per candidate dir below; without one every
      # candidate becomes UNKNOWN_DIR — never the empty-target `$HOME` branch.
      tunk=0
      [[ "${seg[0]}" != "popd" && $ci -lt $n && -n "$SEG_UNKNOWN" && "$SEG_UNKNOWN" == *",$ci,"* ]] && tunk=1
      rp=0
      if [[ $tunk -eq 1 && -n "$SEG_RP" ]] && _rp_decode "$ci"; then rp=1; fi
      if [[ $tunk -eq 0 ]]; then
        [[ "${seg[0]}" == "popd" || ( "${seg[0]}" == "pushd" && -z "$target" ) ]] && target="-"
        [[ -n "$target" ]] || target="$HOME"
        if [[ "$target" == "-" ]]; then
          if [[ $alt -eq 0 ]]; then
            cur="$(scope_cwds "$sc")"
            SCOPE_CWDS[$sc]="${PREV_CWDS[$sc]-$cur}"
            PREV_CWDS[$sc]="$cur"
          fi
          continue
        fi
        target="$(_expand_home "$target")"
      fi
      if [[ $alt -eq 0 ]]; then
        CD_BASE[$sc]="$(scope_cwds "$sc")"
        PREV_CWDS[$sc]="${CD_BASE[$sc]}"
        out=""
      else
        out="${SCOPE_CWDS[$sc]-}"
      fi
      mapfile -d "$RS" -t bases <<<"${CD_BASE[$sc]:-$RS}"
      for b in "${bases[@]}"; do
        [[ "$b" == $'\n' ]] && continue
        if [[ $tunk -eq 1 && $rp -eq 0 ]]; then
          out+="$UNKNOWN_DIR$RS"
          continue
        fi
        if [[ $rp -eq 1 ]]; then
          if [[ "$b" == "$UNKNOWN_DIR" ]]; then
            out+="$UNKNOWN_DIR$RS"
          elif rpdir="$(_rp_eval "${b:-$HOOK_CWD}")"; then
            out+="$rpdir$RS"
          else
            out+="$UNKNOWN_DIR$RS"
          fi
          continue
        fi
        case "$target" in
          /*) out+="$target$RS" ;;
          *)
            # A relative cd from an unknown directory stays unknown.
            if [[ "$b" == "$UNKNOWN_DIR" ]]; then out+="$UNKNOWN_DIR$RS"; else out+="${b:-$HOOK_CWD}/$target$RS"; fi ;;
        esac
      done
      SCOPE_CWDS[$sc]="$out"
      continue
    fi
    mapfile -d "$RS" -t cwds <<<"$(scope_cwds "$sc")"
    for RUNNING_CWD in "${cwds[@]}"; do
      [[ "$RUNNING_CWD" == $'\n' ]] && continue
      run_segment "${seg[@]}"
    done
  done
else
  # Legacy splitter (degraded): &&, ||, ;, | and newlines, quote-blind; each
  # segment whitespace-split. Here-string into sed — no pipe (HP-028).
  SPLIT=$(sed -e 's/&&/\n/g' -e 's/||/\n/g' -e 's/;/\n/g' -e 's/|/\n/g' <<<"$CMD")
  while IFS= read -r LINE; do
    [[ -n "$LINE" ]] || continue
    read -ra LEGACY_TOKENS <<<"$LINE" || continue
    [[ ${#LEGACY_TOKENS[@]} -gt 0 ]] || continue
    # No unknown list here: a first token holding `$` or a backtick is the command word
    # completed at run time (COMMAND WORD), as far as a quote-blind split can tell.
    SEG_UNKNOWN=""
    [[ "${LEGACY_TOKENS[0]}" == *[\$\`]* ]] && SEG_UNKNOWN=",0,"
    run_segment "${LEGACY_TOKENS[@]}"
  done <<<"$SPLIT"
fi

# Non-blocking WARN (commit dir-pathspec arm). Emitted only when no segment
# blocked; additionalContext reaches the model's context, the command proceeds.
if [[ -n "$WARN_REASON" ]] && command -v jq >/dev/null 2>&1; then
  jq -n --arg c "WARN (git destructive-op guard): $WARN_REASON" \
    '{systemMessage:$c,hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$c}}'
fi

exit 0
