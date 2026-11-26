#!/usr/bin/env bash
# dhx-git-destructive-guard.sh — PreToolUse hook (Bash matcher)
# Patterns: HP-003, HP-009, HP-028, HP-037, HP-049, HP-088, HP-091, HP-094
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
#             UNAFFECTED (the sanctioned creation path).
#   - checkout/switch/reset whole-tree moves (2026-10-16, WHOLE-TREE MOVES): in a SHARED main
#             checkout (enrolled in the fleet ref hook, or declaring a shared tree) a move to a
#             commit, another branch, --detach, a forced whole-tree checkout, or a reset to
#             anything but HEAD is declined; path forms, the current branch and `main` stay.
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
#   5. A subcommand that is not a git builtin may be an alias: resolve it and judge the
#      expansion instead (GIT ALIASES below).
#   6. Dispatch on the subcommand: push / reset / clean / checkout / switch / add, and
#      config (planting an alias).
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
# (`--force-with-lease=main:$(git rev-parse origin/main)`) never block, except in the reset arm
# (RESET: EVERY UNKNOWN ARGUMENT below) and a push word whose value the extractor knows (PUSH HINTS below).
# RESIDUALS (stated): a whole-word substitution whose OUTPUT is `--force` or `+main`; an unquoted
# substitution whose output word-splits into a flag; a subcommand built at run time.
# Word 0 is listed too since 2026-10-11 (the extractor's judgeHead option): see COMMAND WORD.
# WRITTEN WORDS — 2026-10-13 (hooks docs/decisions.md 2026-10-13, brief 1's open question 1,
# operator ruling "narrow, no source"). An argument reading a name that a write the extractor
# does not record as a literal may reach (`read F`, `printf -v F`, `mapfile`, `declare -n`,
# `${F:=…}`, an opaque eval body, …; not a name only a `source` reached) is listed `~i` beside
# `i` (its `written`), in a form where it stays as written. The push and reset arms judge such a
# word a possible `--force` / `--hard` when the value can begin a field or follow a `:` (the
# extractor decides: `$F`, unquoted `prefix$F`, `main:$F`; never `"prefix$F"`), a push option's
# own value included (`--repo $F` can split into a value and a flag). `_written_word`; so
# `F=--soft; read F <<< --hard; git reset $F` blocks. The other arms do not (a stated residual):
# clean / checkout / switch / add still read only the unknown OPTION test above.
# RESET: EVERY UNKNOWN ARGUMENT — 2026-10-14 (hooks docs/decisions.md 2026-10-14, "Brief 1's
# follow-ups ruled", item 1, option (b)). The reset arm judges EVERY unknown word before `--` /
# `--end-of-options` a possible `--hard`, whatever its known text: `_unknown_word`. That covers a
# name only a `source` reached (`F=--soft; source ./env.sh; git reset $F` blocks on its `+` form),
# a copy the extractor keeps as text (`X=--hard; F=$X; git reset $F`, `eval "F=\$X"`) and a
# substitution, which arrives as an EMPTY unknown word (`git reset "$(echo --hard)"`): empty text
# is judged, never read as "nothing dangerous". Accepted cost (2 refusals / 60 days): a revision
# computed at run time (`git reset --soft "$PARENT"`, `git reset "HEAD~$N"`), and a path or any
# other value before `--` (`git reset HEAD "$FILE"`, `--pathspec-from-file "$F"`; 0 in 60 days). The
# reason names both ways out: `git reset HEAD -- "$FILE"`, and `git reset --end-of-options "$REV"`,
# after which words stay unjudged (git 2.54 refuses a `--hard` there: "option '--hard' must come
# before non-option arguments", rc 128, nothing reset). PATH FORM (operator, 2026-10-31): an unknown
# word is not judged when a literal `--` is followed by a known, non-empty word — git dies on any
# mode with a pathspec ("Cannot do hard reset with paths.", builtin/reset.c; git 2.55), so
# `git reset "$C" -- a.txt` runs as the path form it reads as. An unknown or empty word after `--`,
# a word holding a pattern character (`*`, `?`, `[`, `(` — under nullglob an unmatched glob is
# removed, leaving a bare `--`; close review 2026-11-01), a bare `--`, and `--end-of-options` (its
# next word may be a revision) earn nothing; the UNKNOWN
# OPTION and WRITTEN WORDS refusals above keep their own scope. In a shared main checkout the WHOLE-TREE
# MOVES rule judges a refused reset first and its reason wins. The push arm keeps "narrow, no source" for a
# word whose value nothing knows; one whose value the extractor does know is judged (PUSH HINTS below).
# Out of reach (stated): `echo --hard | xargs git reset` (no `@` mark;
# .planning/backlog/2026-10-14-git-guard-xargs-fed-reset-argument-not-judged.md); an unknown word in
# an inline alias VALUE (`git -c "alias.r=reset $F" r` — the mark stays on the `-c` word;
# 2026-10-13-git-guard-inline-alias-value-unknown-words); brace expansion (`--{soft,hard}`;
# 2026-10-12-extractor-brace-glob-tilde-expansion-not-modelled); a default the extractor fills
# (`${F:-HEAD}` reads as HEAD); bodies nested past the extractor's depth limit; the legacy splitter.
#
# COMMAND WORD — 2026-10-11 (hooks docs/decisions.md 2026-10-11; operator rulings F1/F3/F4).
# Until then only a literal `git` word 0 reached an arm, so `/usr/bin/git reset --hard`,
# `$(echo git) reset --hard` and `G=git; $G reset --hard` all passed. Now:
#   - PATH-QUALIFIED: word 0 names git when its basename (after the last `/`, or the whole
#     word) is `git`, or `git.exe` in ANY case — drvfs runs `GIT.EXE` and `Git.Exe` as Git for
#     Windows (measured 2026-10-11), while on a Linux filesystem `GIT` names another file, so
#     plain `git` stays case-sensitive. The block reason names the path.
#   - FILLED: a `$NAME` head naming same-string literals is filled by the extractor (top level
#     and bodies), keeping the other words as tokenized. Values naming different commands
#     (`G=echo` or `G=git`) are each listed as a reading (never as an `alt`, which would drop the
#     unchanged cwd beside a `cd` value) AND the head stays unknown, read as below (brief 4,
#     2026-11-04: `G=echo; if x; then G=git; fi; $G clean -fd` is judged as `git clean -fd`), in a
#     command naming core.hooksPath too since 2026-11-11 (MISSING DIRECTORY judges every link
#     landing at a path, so a reading's `ln` no longer shadows a later one).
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
#     any case, or a push / reset / clean / checkout / switch / add word beside something that
#     can form a command word: a `$` / backtick (2026-10-11: 7,815 more calls in 60 days), a `{`
#     (brace expansion: `{g..g}it reset --hard`) or a printf / echo word (a producer feeding a
#     shell: `printf '\x67it reset --hard' | bash`) (2026-11-12: 2,332 more of 771,333 calls in 60
#     days, median 0.13 s of CPU each; the extractor lists the git command bash runs for both), or a
#     `*`, `?` or `[` (pathname expansion: `/usr/bin/g[i]t reset --hard`, which the extractor reads as
#     each judged name the pattern matches; 2026-11-24: 1,045 more of 909,671 calls in 60 days). The
#     word may also sit beside an escape a producer or `$'…'` decodes, or a printf conversion
#     (`\x67it\x20reset`, `%creset`), which dropping the backslash would glue to it; a call the text
#     does not admit is tried again with its backslash-newlines joined (`gi\<newline>t reset --hard`).
# Census (60 days, 475,462 calls; 10,519 replayed through both versions): 1 allow→block, a
# declared shared primary where a literal `git add -A` blocks the same way; 0 block→allow.
# 2026-11-12: the 2,332 newly extracted calls replayed through both versions, 0 moves.
# RESIDUALS (stated): a substitution printing the WHOLE command (`$(echo git reset --hard)`);
# `$(echo git) checkout -b x` in a primary (unknown dir, ruled F4), and so a brace-built git with a
# quoted part (`{g..g}"it" clean -fd`, a word the extractor keeps unknown by the brace brief's
# operator-ruled clause (d), so its head is completed at run time); a renamed or symlinked git
# (`g reset --hard`); on the legacy splitter, a quoted path holding a space; a `hookspath` key or
# mention only an expansion spells (`-c core.hoo{k..k}sPath=…` after an `ln`) does not turn on the
# MISSING DIRECTORY link table, as before (its extracted words feed the GIT_CONFIG_* tests only); with no `git` text,
# a subcommand outside the six words above (`{g..g}it -c core.hooksPath=/dev/null commit`,
# `$(printf '\x67it') gc --prune=now`) or itself built by an expansion (`{g..g}it re{s..s}et --hard`,
# `printf 'gi\x74 res\x65t --hard' | bash`) or, after an escape, holding a backslash (`printf
# '\x67it\x20re\set --hard' | bash`), or reached through a printf conversion past _PF_ESC's bounds
# (more than 16 flag / width characters, `%00000000000000001c`, or a `%(…)T` format over 256 bytes), or in a
# text over 64 KiB, where the prefilter reads only as before (`{g..g}it reset --hard` behind 64 KiB of comment): the
# prefilter exits before the extractor runs; and a call the extractor fails on (5,000 nested `$(`)
# goes to the legacy splitter, which reads none of these spellings, as with `$(echo git) reset --hard`. PRICE
# (0 corpus calls): a call the `{` / printf / echo test admits meets the analysis's own refusals as
# one holding `git` does — too many readings (`env printf : | bash; echo reset`), the step budget,
# an input-caused deadline cut — and its readings: `set +B` is not modelled (`set +B; {g..g}it
# reset --hard` is judged as git), nor `echo -E` beside an escape (both readings are judged), a
# producer's output redirected away (`printf … >/dev/null | bash`) or `bash -n`.
#
# DIRECTORY JOINS (brief 5, operator rulings F1 / F2, 2026-11-05). The extractor's `--scoped`
# stream carries `0\0<P><<C1>,<C2>…\0` after an isolated reading (a `$G` head's readings, a
# multi-valued head's value readings, a pasted reading of an eval / sourced body) changed
# directory in its own scope C: scope P may also be in C's end state. P's candidate list becomes
# the union of its own and each C's (de-duplicated), and its previous directory the union of its
# own (or, without one, its current list: `cd -` then stays) and each C's — the in-place state
# always stays, so `S='cd <primary>; :'; cd /tmp; eval "$S"; git add -A` is judged in the primary
# as well as where the word-split reading left it. Past JOIN_CAP (64) distinct candidates the scope
# keeps its own list and is marked: any later judged record in it (or a scope under it) is refused,
# fail closed (a git command, or a command of two or more words whose first word is completed at run
# time; the reason says to split the cd and the command). Past 16 (JOIN_RECS_CAP) join records, or past
# 512 (DIR_READS_CAP) weighted reads of records in candidates past the first, the whole string is marked
# the same way. Joins ride strings naming core.hooksPath too since 2026-11-11, when MISSING DIRECTORY began
# judging every link.
# MAY-NOT-RUN STRETCHES (2026-11-11, the extractor's flowJoins): each stretch bash may skip (an `&&` /
# `||` operand, an if / loop body, a case arm, a function body) arrives in a scope whose id ends in an
# `r` step and is joined back the same way, so `[ -d nope ] && cd /tmp; git clean -fd` keeps the primary
# as a candidate. An `r` step is the same shell: stack_var / unset_var read the directory stack and
# OLDPWD through it as they stood (a numeric step may be a `bash -c` child, which reads them as
# possibly absent). Stated prices (operator, 2026-11-11): a function's body joins where it is defined,
# so a call keeps the primary too; a git command after an `&&` / `||` chain holding a cd is judged in
# the primary as well (bash runs it there when the chain stops early).
# CDPATH (brief 5): a leading `^cdpath` record lists the entries the string gives CDPATH (the
# extractor's table, shell-quoted; `\x1f` = known only at run time); with the hook environment's
# own CDPATH, a relative cd target not starting `./` / `../` gains one candidate per entry beside
# the plain one (an unknown entry adds UNKNOWN_DIR, which the primary-gated arms do not judge), folded
# lexically unless the cd says `-P` (stated over-refusal: a shell-wide `set -P` is not read), in a
# string naming core.hooksPath too since 2026-11-11. Every cd's own list is de-duplicated on a key folding `/./`, `//`, a
# root-level `..` and a searchable non-symlink directory's `..`, and bounded by JOIN_CAP (stated
# over-refusal: a symlink's `..` through enough readings fills it).
#
# DIRECTORY STACK (2026-11-09, brief 2026-11-05-git-guard-popd-read-as-cd-minus-loses-a-deeper-pushd-stack).
# Bash keeps a directory stack beside OLDPWD; the guard keeps it per scope (STACKS, top first, each level a
# candidate list), unioned level by level at a join and across an alternative form's outcomes. An alternative
# form's `-` and relative operand are read from the state before its first form (the cd loop reads a later form's
# `-` not at all, and its relative target from the last first-form base); a reading marked JOIN_OVER
# (a cap passed, or GS met by a stack command) marks the scope it joins. `pushd DIR` / bare
# `pushd` / `pushd ±N` / `pushd -n` / `pushd -` / `popd` / `popd ±N` / `popd -n` / `popd --` / `dirs -c` move it,
# the directory and OLDPWD as bash does (`_stk_step`; ground truth through the shell oracle in
# reports/2026-11-09-presteer-git-guard-popd-stack-evidence/). Its directories are ADDED to the pre-change reading
# (`popd` and a bare `pushd` as `cd -`), so every git command is judged in both and nothing that reading refused is
# allowed: `pushd P; pushd /tmp; pushd /; popd; popd; git add -A` from a non-repo dir is refused (bash adds in P).
# A popd on an empty stack stays; `OLDPWD_UNSET` keeps whether bash's OLDPWD may be unset (the pre-change reading
# keeps a previous directory after a pushd bash refuses), so `pushd -` and `cd -` may also stay. A child scope
# inherits the parent's stack with every level possibly absent and its OLDPWD as possibly unset: a `bash -c` child,
# which shares the subshell's scope-id form, starts with an empty stack and, unless exported, no OLDPWD. A run-time
# pushd operand pushes the old directory and the stack keeps both outcomes, while the directory stays UNKNOWN_DIR
# (R1(iii)); `pushd -n ~+` / `~-` are expanded at the push, and `pushd -n -` pushes the word `-` (a popd reaching it
# with OLDPWD maybe unset may be refused). pushd refuses at its first index out of range. A run-time popd word or
# `popd ''` keeps the shell or moves it to the top level, any one level possibly dropped; an index op on a stack of
# uncertain depth, an option-shaped number bash may parse otherwise and `pushd -n ±N` keep every outcome (the shell
# and each level may be any stacked directory). Bounds: past 64 levels the deepest fold into one; a
# merged level past JOIN_CAP candidates becomes MANY, and a popd or rotation reaching it marks the scope (JOIN_OVER);
# past STACK_OPS_CAP (32) pushd / popd / dirs records scope 0 is marked; a scope marked either way skips its later
# directory records (a later judged record there is refused either way, and a join from it marks the scope it joins).
# Stated over-refusals: the pre-change reading's (`popd +1`, `dirs -c` then `popd`, `cd P; cd /tmp; popd` stay
# refused); the stack stepping from candidates that reading adds (long runs of rotations or deep pops can fill
# JOIN_CAP); a popd or `cd -` in a subshell also judged where it started.
# Stated residuals: a DIRSTACK assignment is not read (none executed in the 60-day corpus); a run-time pushd operand
# that is `+N` / `-n` / empty is read as a directory; a `dirs` reached only through a command-word reading is not
# applied (the extractor joins only cd / pushd / popd readings); a loop or function body is read once; a cd / pushd /
# popd target that is not a directory is taken as reached (filed:
# 2026-11-09-git-guard-failed-cd-target-taken-as-reached).
#
# STATE WORDS (2026-11-25, brief 2026-11-24-git-guard-cd-model-reads-tilde-plus-minus-and-user-forms-as-relative-paths).
# Bash fills a leading `~+` (PWD), `~-` (OLDPWD) and `~name` (that user's home) before cd / pushd / git -C see the
# word, and `$PWD` / `$OLDPWD` from the same state. The cd model read the first three as relative directories named
# that way and the last two as unknown, so `cd <P>; cd /tmp; cd ~- && git add -A`, `cd ~user/<P> && git add -A` and
# `cd <P>; cd /tmp; git -C "$OLDPWD" add -A` were judged outside the shared primary bash adds in. Now a cd / pushd
# target in one of those forms (_sv_kind, _cd_land_sw) and every such word of a judged command (the main loop, one
# run_segment per reading) is filled from the scope's state, a `/…` rest kept (a `$PWD` form only with a literal
# rest): `~+` / `$PWD` = each candidate directory; `~-` / `$OLDPWD` = each previous-directory candidate (every such
# word of one command takes the same one); where OLDPWD may be unset (a Bash call starts with it unset; a child
# scope) `~-` also stays as written and `$OLDPWD` is empty (a cd: `$HOME` unquoted, staying put quoted; `git -C ''`
# stays); `~name` = its /etc/passwd home (as the deny check's userHome reads it), an unknown name stays literal.
# The extractor's words carry no quoting record, so the raw text decides (_raw_ctx): a prefix written only quoted or
# escaped (`"~-"`, `'~+'`, `\~-`, `~-"/x"`) stays literal, as bash leaves it; one written both ways is read both
# ways. Stated residuals: the extractor fills a variable assigned `$PWD` / `~-` / `~+` as that text, while bash
# fills it when the assignment runs, so such a value is read as before (unknown, or a literal word) once any cd /
# pushd / popd record has been read (CD_SEEN); `~N` / `~+N` / `~-N` (directory-stack entries) are read as before;
# `--git-dir=~-` stays literal, as bash leaves it.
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
# GIT ALIASES — 2026-10-11 (hooks docs/decisions.md 2026-10-11; operator ruling 2026-10-10,
# "Full closure"). An alias hides the real subcommand, so `git -c alias.x='reset --hard' x`,
# `git config alias.rh 'reset --hard' && git rh` and a persisted `git rh` all passed. Now:
#   - DISPATCH (git.c run_argv, git 2.54): a builtin runs before any alias, and git ignores an
#     alias named like one, except a DEPRECATED builtin (pack-redundant, whatchanged), which an
#     alias overrides; then a dashed external `git-<name>`; then the alias, re-dispatched, with
#     loop detection and no depth limit. So only a subcommand outside GIT_BUILTINS (an embedded
#     list: zero git calls on the builtin path) is looked up. An alias whose name is also an
#     installed `git-<name>` is judged anyway (git runs the external): a conservative block.
#   - LOOKUP (_alias_lookup): inline `-c alias.<n>=<body>` / `-calias.…` first, no git call;
#     else ONE `git <REPLAY prefix> config --get-regexp -z '^alias\.'`, the REPLAY prefix
#     (-C / --git-dir / cd) choosing which repo's config, matched as git's config_alias_cb
#     does: `alias.<n>` and `alias..<n>` case-insensitively, `alias.<n>.command` (any
#     characters) case-sensitively, the last match winning. A failing lookup is "no alias"
#     (fail-open, as is_primary): git's own resolution fails the same way and runs nothing.
#   - EXPANSION: the body is split as git's split_cmdline does (quotes, backslashes, nothing
#     expanded) and judged in place of the subcommand, the invocation's arguments after it,
#     the visible globals before it, recursively (a chain, or a body holding its own `-c
#     alias.…`). Past ALIAS_MAX (8) expansions it blocks. A `!` body is a shell command line:
#     a child run of this hook judges it (the body plus the arguments git appends) through
#     the full extractor, at the repo's top level, where git runs it.
#   - PLANTING (config arm): `git config [<file-option>] [--add|--replace-all] alias.<n>
#     <body>` and `git config set [<options>] alias.<n> <body>` block when <body> would block
#     as an invocation here. Reads, --list, unsets and edit stay allowed.
#   - ENVIRONMENT: `--config-env alias.<n>=<VAR>` for the invoked name blocks (VAR's value is
#     not visible); so does a non-builtin when the command line passes an `alias.` key through
#     GIT_CONFIG_COUNT / KEY_n / VALUE_n or GIT_CONFIG_PARAMETERS.
#   - GIT_DIR / GIT_COMMON_DIR (addendum, same day): a value this command line gives either
#     (`GIT_DIR=<v> git rh`, `env GIT_DIR=<v> …`, `export GIT_DIR=<v>; git rh`) is read from the
#     text (_env_sets: literal, quoted, or a leading ~ / $HOME) and the lookup runs once more
#     under it (`env GIT_DIR=<v> git -C <cwd> config …`, so a relative value resolves as git
#     resolves it); every assignment counts, whichever git it precedes, beside the plain
#     lookup. A value the guard cannot know (`$X`, `$( )`, empty) fails CLOSED for a
#     non-builtin subcommand, except under a command word completed at run time (word 1 is
#     only read as git's subcommand speculatively there: the census's two false blocks were
#     `"$@" git clone …` and `$X bash …`). GIT_WORK_TREE does not change which config is read.
#   - VALUE-TAKING GLOBALS: --config-env, --attr-source and --shallow-file consume their value
#     (`git --attr-source HEAD reset --hard` read `HEAD` as the subcommand before).
# The block reason names the alias chain and body and says to run the expanded command.
# Census (60 days, 476,448 calls; 3,304 with a non-builtin or config subcommand, or alias /
# GIT_CONFIG_ text, replayed through both versions): 0 allow→block, 0 block→allow.
# RESIDUALS (stated): a repo-local alias in a directory this hook cannot know (an unknown cd
# with no absolute -C: system and global config only); a planted body completed at run time
# (judged when the alias runs); `git config edit`, a direct file write and `include.path`
# (judged when the alias runs); GIT_CONFIG_GLOBAL / GIT_CONFIG_SYSTEM naming a planted file;
# an alias in Git for Windows' own config behind `git.exe` (the lookup runs Linux git); a `!`
# body inheriting GIT_DIR from --git-dir (judged at the top level only) or reading its
# arguments through a function's positional parameters (`"$@"`, `$1`, `$*`: `!f() { git reset
# $1; }; f` invoked with --hard); an expansion judged through a GIT_DIR value is judged against
# the shell's cwd, as a literal `GIT_DIR=… git clean -f` is; `help.autocorrect` running a
# misspelled subcommand; on
# the legacy splitter, a quoted inline or planted body (whitespace-split); a subcommand
# completed at run time.
#
# RECOVERY NET — 2026-10-20 (hooks docs/decisions.md 2026-10-20; operator ruling 2026-10-19/20).
# cross-repo's Layer 2 sets `core.fsmonitor=/usr/local/libexec/fleet-machinery/fsmonitor-wip` in each
# enrolled repo's root-owned .git/config: git runs it while loading the index, and before a
# destructive command it snapshots uncommitted work into `refs/wip/<lane>/<session>` (older
# snapshots live in that ref's reflog). Three refusals, any repo, any subcommand:
#   - PER-COMMAND OVERRIDE (recovery-net bypass): `core.fsmonitor`, key matched case-insensitively,
#     through `-c k[=v]` / `-ck[=v]`, `--config-env[=| ]k=VAR`, or GIT_CONFIG_PARAMETERS /
#     GIT_CONFIG_COUNT + KEY_n naming it in the command text (the alias rule's text test).
#   - PERSISTENT WRITE: `git config` writing or unsetting `core.fsmonitor` in any scope or syntax
#     (old, `set`, `unset`); `core.hooksPath` written or unset with `--worktree` or into a
#     `config.worktree` file (Layer-1 worktree override: with extensions.worktreeConfig it beats the
#     immutable .git/config). Reads (`--get`, `get`, one key, `-l`, `--show-origin`) stay allowed.
#   - SNAPSHOT DELETION: `update-ref -d refs/wip…` or to the zero oid; `update-ref --stdin` when the
#     text holds `refs/wip` and `delete` (or a zero oid); `reflog delete` / `drop` of a wip ref
#     (`wip/<x>` too: git resolves it to refs/wip/<x> before refs/heads/<x>) or `drop --all`;
#     `reflog expire` of a wip ref or `--all` with an immediate expiry; `gc --prune=<immediate>`;
#     `git prune` without a non-immediate --expire; per-command `gc.pruneExpire` /
#     `gc.[<pattern>.]reflogExpire[Unreachable]` set to an immediate value on gc / reflog expire.
#     IMMEDIATE (_expiry_immediate): now / all, or a value git's expiry parser puts later than one
#     day ago (`0`, `1.hour.ago`); a value completed at run time counts. Dry runs stay allowed.
# The escape is the guard's own: run git outside Claude's Bash tool. Snapshots expire through
# cross-repo's pruner (scripts/fleet/recovery-net-prune.sh).
# LAYER-1 PER-COMMAND OVERRIDE — 2026-10-20 (hooks docs/decisions.md 2026-10-20, second row;
# operator rulings F1–F3 + env forms, evidence reports/2026-10-20-presteer-hookspath-override-evidence/):
# a per-command `core.hooksPath` (same forms as core.fsmonitor above, key case-insensitive, ANY
# value, ANY subcommand) is refused when the repo the invocation reaches is enrolled
# (`reftxn.enrolled true` in its own <common-dir>/config, primary or linked worktree; never the
# command's `-c`), or when that repo cannot be told: a -C / --git-dir / command word / cd target
# completed at run time, or an unreadable GIT_DIR / GIT_COMMON_DIR value (_target_enrolled). A
# repo that provably is not enrolled, or no repo at all, passes — throwaway fixtures keep their
# `git -C /tmp/x -c core.hooksPath=/dev/null commit`. The GIT_CONFIG_* forms are read from the
# whole command's text (the extractor strips assignments) and, since 2026-11-12, from every
# extracted word joined (EXPANDED WORDS: `export GIT_CONFIG_{COUNT=1,KEY_0=core.hooksPath,…}`), so
# they count against every git in the call, gated by that git's target like the rest; a mention
# counts as in the raw text (`echo GIT_CONFIG_{COUNT=1,KEY_0=core.fsmonitor}; git status`). RESIDUALS
# (stated; .planning/backlog/2026-11-12-git-guard-git-config-override-built-past-both-readings-not-read.md):
# an assignment the extractor strips that an expansion builds — `env GIT_CONFIG_{COUNT=1,KEY_0=…}
# git …`, sudo's NAME=v arguments — and a name or key a parameter operator forms (`${K/X/P}`,
# `${K,,}`) reach neither reading.
# PATH HINTS + MISSING DIRECTORY — 2026-10-20 (hooks docs/decisions.md 2026-10-20, third row; operator
# rulings F1–F4, evidence reports/2026-10-20-presteer-hookspath-temp-words-evidence/). "Cannot be told"
# narrows for this rule only; every other arm still reads UNKNOWN_DIR (R1(iii) untouched). The extractor
# (`--scoped` option pathHints) vouches for a run-time word's shape and ships a `,%<b64>` descriptor:
#   - a leading $CLAUDE_JOB_DIR / $TMPDIR the string never names otherwise (no assignment, export, unset,
#     read, env -u, a mention in text) and not inside a child-shell body: resolved from THIS process's
#     environment by the launcher's rules (HP-094) — CLAUDE_JOB_DIR as is; TMPDIR as is and, when set,
#     CLAUDE_CODE_TMPDIR too (a sandboxed shell's TMPDIR derives from it); an unset TMPDIR stays unknown
#     (CC's backstop); an unquoted value holding whitespace or a glob character stays unknown;
#   - a leading $(mktemp …) (plain `mktemp`; no function, alias, eval, enable or hash text in the string,
#     PATH never written): GNU's directory walk (dhx_shlex.py Env.mktemp_dir), the fresh directory a
#     non-existent FRESH component under it, so a `/../` after it climbs from the fresh dir;
#   - a variable whose one dominating same-string assignment is such a value or a literal chain
#     (`S=/a; X=$S/x`), valued AS OF that assignment: top level, outside if / loops / case / { } /
#     subshells, first in its `;` chain or earlier in the same `&&` chain as the use; one in a list
#     ended by `&` holds inside that list only (a background subshell), as a cd there does.
# _hint_paths decodes it; a cd target keeps "$UNKNOWN_DIR$HINT_SEP<path>" (every UNKNOWN_DIR test is a
# prefix test), a -C word's candidates ride HP_HINT_AT / HP_HINT_VALS, and _hp_judge refuses when any
# candidate is enrolled or cannot be told. MISSING DIRECTORY: a directory git cannot reach at hook time
# (it is made later in the command) is judged by its nearest existing parent, symlinks followed before
# `..` (realpath -m) — so `mkdir <enrolled>/x && git -C <enrolled>/x -c core.hooksPath=…` refuses — except
# where earlier ln / git worktree add records land at or above it (it takes every such source's state:
# enrolled when any is, cannot be told when any is; until 2026-11-11 the first one alone) or a cp / mv /
# rsync naming a .git does (cannot be told). An existing directory whose lookup fails runs nothing (RH31).
# RESIDUALS (stated): a loop variable, a sourced file, a value set by an earlier Bash call; a tar archive's
# contents; `git init <path>` under an enrolled parent is refused though the repo is fresh (safe side);
# a CC release that changes the Bash-tool prelude's TMPDIR branches (HP-094's observer re-checks them).
# PUSH HINTS — 2026-11-02 (hooks docs/decisions.md 2026-11-02; operator rulings F1–F4, evidence
# reports/2026-11-02-presteer-push-arm-literal-ifs-evidence/). A same-string IFS assignment leaves an unquoted
# `$F` unknown, and a copy chain (`X=+main; F=$X`) is kept as text, yet the PATH HINTS descriptor carries the
# value. It now also carries `sfx` (the word's literal rest, which bash never splits) and, when the string
# assigns IFS, `ifs` (every literal value, or null when one is computed: a substitution, `$IFS:`, `IFS+=`).
# The push arm (`_push_hint_judge`) splits the value's expanded part as bash would (`_push_split`: bash's own
# field splitting, globbing off) under bash's default IFS — an IFS assignment may not have run first — and
# under each listed value, joins the literal rest to the last field, and runs every field through the arm's
# literal tests (`_push_word`). With a computed IFS it refuses when SOME delimiters drawn from the value could
# cut a field those tests refuse (`_push_any_split`; a literal rest is never cut). A `$CLAUDE_JOB_DIR` /
# `$TMPDIR` value is read from this process's environment (HP-094); a mktemp name is not a whole value and is
# not read. The core.hooksPath rule (`_hint_paths`) reads the same fields: under a same-string IFS an unquoted
# `-C` / cd word whose expanded part holds an IFS character, whose IFS is computed, or that names a mktemp
# directory cannot be told (a split word can name a second `-C`). Narrow, no source still holds: a word with
# no descriptor — a `source`-only name, a substitution, an unset name — is not judged. ACCEPTED COST (0 of
# 20,938 push and 2,415 IFS calls in 60 days): `F=--force; IFS=f` (the default reading), `F=feature-fix;
# IFS="$IFS:"` (an IFS holding `e` could cut `-fix`), `D=/tmp:x; IFS=:; cd $D` before an override. RESIDUALS
# (stated; .planning/backlog/2026-11-02-git-guard-push-words-no-path-hint-covers.md): a word the descriptor
# never covers — `${F/x/--force}` and other operators, `x$F`, `$F$G`, eval, a `bash -c` body, `git $F`
# building the subcommand, a mktemp name with a `:+main` suffix.
# LIMIT (doctrine): this covers commands typed into the Bash tool only, never scripts or programs.
# RESIDUALS (stated): `-c include.path=<file>` / includeIf pulling core.fsmonitor or core.hooksPath
# in; `core.fsmonitorHookVersion`; a key or ref word completed at run time; `git config --edit`;
# direct file writes or deletes under .git (config.worktree, logs/refs/wip, packed-refs);
# `repack -a -d` and `maintenance run`; `branch -D` (refs/wip are not branches).
#
# HP-028 discipline: all command inspection uses here-strings (`<<<`),
# never `cmd | grep -q`.
: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-11-02-presteer-push-arm-literal-ifs-evidence/presteer-release-1.json
presteer-evidence: reports/2026-11-04-presteer-alternative-readings-directory-state-evidence/presteer-release-1.json
presteer-evidence: reports/2026-11-09-presteer-git-guard-popd-stack-evidence/presteer-release-1.json
PRESTEER_EVIDENCE

# The whole-guard deadline counts from here (WHOLE-GUARD DEADLINE below).
[[ -n "${DHX_GUARD_SUPERVISED:-}" ]] || export DHX_GUARD_T0="$EPOCHREALTIME"
set -uo pipefail

# One byte past lib/guard_deadline.py's INPUT_BYTES and no further (SIZE LANE below); the sentinel keeps a
# trailing newline, whose loss would read a cut input as a whole one. A supervised run reads everything.
if [[ -n "${DHX_GUARD_SUPERVISED:-}" ]]; then INPUT=$(cat); else INPUT=$(head -c 524289; echo x); INPUT=${INPUT%x}; fi

# ── WHOLE-GUARD DEADLINE, the run under the helper (2026-10-15; the size lane 2026-11-01) ──
# The watched run of this script, and what its exit means. $1: the --bytes argument, empty below the
# lane; $2: how the refusal names the command. Exit 97 (the INPUT caused the cut, as
# guard_deadline.classify rules it) blocks unjudged; 98 is the HOST's and allows, as CC's own timeout
# does, unless the run had met a core.hooksPath override first: then 96 (OVERRIDE CUT MARK), which blocks
# whatever classify read. Returns 1 only when the helper or python3 is missing, and the guard then runs
# unbounded.
_gd_run() {
  local gd rc self why
  self=$(readlink -f "${BASH_SOURCE[0]}")
  gd="$(dirname "$self")/lib/guard_deadline.py"
  command -v python3 >/dev/null 2>&1 && [[ -f "$gd" ]] || return 1
  if [[ -n "$1" ]]; then
    # The feeder holds no descriptor of the hook's but stdin, so a host that stays on stdin never holds the
    # verdict, and it is opened here, not in the command's redirection: there bash forks it from the process
    # that becomes python, which then waits for it as its own child.
    exec {_gd_in}< <(exec 2>/dev/null; printf '%s' "$INPUT"; exec cat)
    DHX_GUARD_LABEL=git python3 -B "$gd" run --bytes "$1" -- bash "$self" <&"$_gd_in" {_gd_in}<&-
  else
    DHX_GUARD_LABEL=git python3 -B "$gd" run -- bash "$self" <<<"$INPUT"
  fi
  rc=$?
  case "$rc" in
    97)
      why="a command its analysis could not finish on this input (the guard ran out of time computing, not waiting); it is refused unjudged — split the call into smaller commands, or run git directly outside Claude's Bash tool"
      printf 'BLOCKED: git destructive-op guard tripped on %s\n\n  command: %s\n' "$why" "$2" >&2
      echo "BLOCKED: git destructive-op guard tripped on $why"
      exit 2 ;;
    96)
      # OVERRIDE CUT MARK: the cut came after the run met a per-command core.hooksPath override.
      why="a command whose analysis was cut after it met a per-command core.hooksPath override (an override is refused when its repo cannot be told, and a cut leaves it untold, whether the input or a busy host made the cut); it is refused unjudged — run the override as a command of its own, or with less text around it"
      printf 'BLOCKED: git destructive-op guard tripped on %s\n\n  command: %s\n' "$why" "$2" >&2
      echo "BLOCKED: git destructive-op guard tripped on $why"
      exit 2 ;;
    98) exit 0 ;;
    *) exit "$rc" ;;
  esac
}
# SIZE LANE (brief 2026-10-15-extractor-step-budget, § Design A). Every step before the deadline starts
# spends its budget and grows with the input: from 4 MB at load ~90 they left the analysis no room, and
# the guard allowed `git reset --hard` (2026-11-01). Past lib/guard_deadline.py's INPUT_BYTES the run
# starts at once, the unread rest stays on stdin, and the child does the one full read and all the
# parsing, in the window. Bytes, not characters: `local LC_ALL=C` scopes the count, so the child's parse
# locale is unchanged. The parent never read $CMD, so its refusal says only what it knows.
_gd_size() { local LC_ALL=C; _gd_n=${#INPUT}; }
_gd_size
if [[ -z "${DHX_GUARD_SUPERVISED:-}" ]] && (( _gd_n >= 524288 )); then
  _gd_run "$_gd_n" "(over 512 KiB, not read)"
  # Back here only with no helper: the guard runs unbounded on the whole input, so the rest comes in now.
  # Left unread, jq fails on the fragment and a hard reset is allowed.
  INPUT+=$(cat; echo x); INPUT=${INPUT%x}
fi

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
# time (COMMAND WORD below) or formed by an expansion the extractor performs (PREFILTER in the
# header: a brace group, a printf / echo producer's output) followed by a gated subcommand.
# Anything else cannot trip an arm.
# Quotes and backslashes are dropped before matching: `g""it` and `re''set` run as git / reset.
# `tr`, not `${CMD//[\"\'\\]/}`: bash's bracket-class substitution costs 2.7 s on a 71 KB command
# (measured 2026-10-15; the one input-caused deadline cut in 60 days of calls was a benign 71 KB heredoc),
# `tr` 8 ms with the same output but a trailing newline, which neither test below can see.
CMD_BARE=$(tr -d "\"'\\\\" <<<"$CMD")
# Facts about the whole text that inspect_segment reads per record, matched once here: per
# record they cost the length of the command each time (brief 1 pass 36: 2,000 records of a
# 28 KB command took the guard past its hook timeout).
CMD_ENV_ALIAS=0
[[ "$CMD" =~ GIT_CONFIG_(PARAMETERS|COUNT|KEY_[0-9]+|VALUE_[0-9]+)[+]?= && "${CMD,,}" == *alias.* ]] && CMD_ENV_ALIAS=1
CMD_SETS_GIT_DIR=0
[[ "$CMD" == *GIT_DIR=* || "$CMD" == *GIT_COMMON_DIR=* ]] && CMD_SETS_GIT_DIR=1
# RECOVERY NET: the same environment test for the keys _cfg_override judges (core.fsmonitor,
# core.hooksPath and the gc expiry keys), once per run. `+=` counts: `GIT_CONFIG_COUNT+=1` on an unset
# variable (or appended to one) sets it as `=` does, before a command or in export / declare. Read as
# text, so env's `NAME+=v` argument counts too, though env sets a variable named `NAME+` (a price, as a
# mention is: `env GIT_CONFIG_COUNT+=1 GIT_CONFIG_KEY_0+=core.fsmonitor … git status`).
# OVERRIDE CUT MARK (operator ruling 2026-11-12, "Both: A + override cut"; decisions.md § "A deadline cut after
# the git guard meets a core.hooksPath override is refused (2026-11-12)"). Once a supervised run has met a
# per-command core.hooksPath override in any form the LAYER-1 arm reads — the GIT_CONFIG_* environment as
# text or as extracted words (below), or `-c` / `--config-env` in a git command's globals (the arm) — it
# says so on the descriptor lib/guard_deadline.py passes in DHX_GUARD_MARK_FD, before any lookup the arm
# makes. A cut after that exits 96 and is refused whatever guard_deadline.classify reads (input or host
# stall): the arm refuses an override whose repo it cannot tell, and a cut leaves it untold. One write
# per process, by a builtin (no fork); a nested run (an alias body) inherits the descriptor and writes
# its own. Unsupervised, or with no valid descriptor, nothing is written.
GD_MARKED=0
_gd_mark() {
  [[ $GD_MARKED -eq 0 && -n "${DHX_GUARD_SUPERVISED:-}" && "${DHX_GUARD_MARK_FD:-}" =~ ^([3-9]|[1-9][0-9]{1,3})$ ]] || return 0
  GD_MARKED=1
  printf 'hookspath\n' 2>/dev/null >&"$DHX_GUARD_MARK_FD"
  return 0
}
CMD_ENV_FSMON=0 CMD_ENV_GCEXP=0 CMD_ENV_HOOKSPATH=0
if [[ "$CMD" =~ GIT_CONFIG_(PARAMETERS|COUNT|KEY_[0-9]+|VALUE_[0-9]+)[+]?= ]]; then
  [[ "${CMD,,}" == *core.fsmonitor* ]] && CMD_ENV_FSMON=1
  [[ "${CMD,,}" == *gc.*expire* ]] && CMD_ENV_GCEXP=1
  [[ "${CMD,,}" == *core.hookspath* ]] && CMD_ENV_HOOKSPATH=1
fi
[[ $CMD_ENV_HOOKSPATH -eq 1 ]] && _gd_mark
# No `git` text: extracted only beside a gated subcommand word, and only when something in the text
# can form a word bash runs — a `$` / backtick, a `{` (`{g..g}it reset --hard`, `g{i,}t`), or a
# printf / echo word (a producer feeding a shell: `printf '\x67it reset --hard' | bash`). The gated
# word is found with quotes and backslashes dropped, or — when it is in the text at all — with only
# the quotes dropped, beside an escape a producer or `$'…'` decodes (`\x20reset`, `\040reset`,
# `\treset`, `\cIreset`, `\0040reset`, `reset\x20--hard`, `\x2''0reset`) or a printf conversion (`%creset`,
# `%''creset`, `%*sreset`, `%lsreset`, `%(%t)Treset`), where dropping the backslash would glue it to
# its neighbour (one more `tr`, made only then). A call the text does not admit is tried once more
# with every backslash-newline removed, as bash joins a continuation (`gi\<newline>t reset --hard`,
# `pri\<newline>ntf …`): a second chance, so a continuation never takes away a call the text as
# written admits. The retry is bounded as the SIZE GATE bounds the parsed-word pass: only a text of at most
# 65,536 bytes is joined and tried again (_pf_retry_due, byte-wise). Unbounded, its `sed`, `tr` and second
# reading doubled the prefilter's cost, so past 512 KiB, where the prefilter runs inside the deadline's window,
# 7 MiB of text with no git command and one backslash-newline was cut and refused (the thirteenth last pass).
# Price: a continuation-built git in a text over 64 KiB holding no `git` is not read, as before (60-day corpus:
# no call the retry could reach is over 64 KiB, the largest 44,937 bytes).
# Every repeat in _PF_ESC is bounded, and the test reads bytes (_pf_esc, LC_ALL=C): it runs before the deadline
# starts (or, past 512 KiB, inside its window), so its time comes out of the analysis's. An unbounded `\([^)]*\)`
# made 48 KB of `%(` cost 5.6 s of CPU (last-pass review); an unbounded flag / width run made `%` and a million
# spaces run past 60 s (0.09 s bounded; measured 2026-11-12); in a UTF-8 locale glibc's matcher cost 3.4 s on
# 512 KB of `%(` and multibyte text, which cut a `printf '\x67it\x20reset --hard' | bash` behind it as a host
# stall (allowed) and refused a call with no git command (the twelfth last pass; byte-wise 0.011 s, at most
# 0.026 s on the adversarial texts measured). The bounds count bytes: `c.{1,4}` and `[^()]{0,256}` take a
# character of up to four bytes where the UTF-8 test took one, and a byte of a multibyte character is never
# alnum, so byte-wise the test admits every call the UTF-8 one did.
_PF_ESC='(^|[^[:alnum:]_-]|\\(x[0-9A-Fa-f]{1,2}|[0-7]{1,4}|[abefnrtv]|c.{1,4}|u[0-9A-Fa-f]{1,4}|U[0-9A-Fa-f]{1,8})|%[-+ #0-9.*]{0,16}[hlLqjzt]{0,2}[a-zA-Z]|%[-+ #0-9.*]{0,16}\([^()]{0,256}\)T)(push|reset|clean|checkout|switch|add)([^[:alnum:]_-]|$)'
_pf_esc() {  # true when $1 holds a gated word beside an escape or a printf conversion, read byte-wise
  local LC_ALL=C
  [[ "$1" =~ $_PF_ESC ]]
}
# _pf_admit <bare> <text> — true when the call reaches the extractor: <bare> is <text> with quotes and
# backslashes dropped. Everything past base's own test reads only a text of at most 65,536 bytes (_pf_small),
# the bound the SIZE GATE puts on the parsed-word pass: above it the prefilter's tests are base's. What still grows
# with the text there is passing it to these helpers (bash copies an argument: about 0.08 s of CPU per MiB of
# multibyte text), so past the 512 KiB size floor a multi-MiB call with no git command can be cut where base finishes
# (a stated price, 0 corpus calls; the fifteenth last pass). Unbounded, its regexes, read in a UTF-8 locale, cost about 0.8 s per 7 MiB of
# multibyte text, and past 512 KiB, where the prefilter runs inside the deadline's window, a call with no git
# command was cut and refused (the twelfth to fourteenth last passes). Price, stated: a brace- or producer-built git
# in a text over 64 KiB holding no `git` is not read, as before (60-day corpus: no call this test reaches is over
# 64 KiB; the largest is 44,937 bytes). A `$'…'` / `$"…"` quote splitting the gated word (`re$''set`, `re$'s'et`)
# is read with its `$` dropped too, as bash runs it.
_pf_small() {  # true when the text is at most 65,536 bytes
  local LC_ALL=C
  (( ${#1} <= 65536 ))
}
_pf_admit() {
  local noq b
  [[ "${1,,}" == *git* ]] && return 0
  if ! _pf_small "$2"; then
    [[ "$2" == *[\$\`]* && "$1" =~ (^|[^[:alnum:]_-])(push|reset|clean|checkout|switch|add)([^[:alnum:]_-]|$) ]]
    return
  fi
  [[ "$2" == *[\$\`{*?[]* || "$1" =~ (^|[^[:alnum:]_-])(printf|echo)([^[:alnum:]_-]|$) ]] || return 1
  [[ "$1" =~ (^|[^[:alnum:]_-])(push|reset|clean|checkout|switch|add)([^[:alnum:]_-]|$) ]] && return 0
  if [[ "$2" == *\$[\"\']* ]]; then
    b=$(sed "s/[\$]\([\"']\)/\1/g" <<<"$2" | tr -d "\"'\\\\")
    [[ "$b" =~ (^|[^[:alnum:]_-])(push|reset|clean|checkout|switch|add)([^[:alnum:]_-]|$) ]] && return 0
  fi
  [[ "$1" =~ (push|reset|clean|checkout|switch|add) ]] || return 1
  noq=$(tr -d "\"'" <<<"$2")
  _pf_esc "$noq"
}
_pf_retry_due() {  # true when the text is at most 65,536 bytes and holds a backslash-newline
  local LC_ALL=C
  (( ${#CMD} <= 65536 )) && [[ "$CMD" == *$'\\\n'* ]]
}
if ! _pf_admit "$CMD_BARE" "$CMD"; then
  _pf_retry_due || exit 0
  # sed, not ${CMD//…/}: bash's substitution grows quadratically with the matches (2.7 s of CPU for 60,000).
  _pf_j=$(sed -z 's/\\\n//g' <<<"$CMD")
  _pf_admit "$(tr -d "\"'\\\\" <<<"$_pf_j")" "$_pf_j" || exit 0
  unset _pf_j
fi

# ── WHOLE-GUARD DEADLINE (2026-10-15) ────────────────────────────────────
# decisions.md § "Brief 1's follow-ups ruled … (2026-10-14)" item 2. Everything past the prefilter
# runs again as a watched child of lib/guard_deadline.py, cut 3.5 s after the first line above
# (CC kills the hook at 5 s and then allows the call). A cut the INPUT caused (as
# guard_deadline.classify rules it) blocks every command that got this far, unjudged: the guard
# could not finish judging it. Any other cut is the HOST's and allows, as CC's own timeout does.
# Nested runs (an alias body, GIT ALIASES) inherit DHX_GUARD_SUPERVISED and the same deadline.
# No python3 or no helper: the guard runs unbounded, as before.
if [[ -z "${DHX_GUARD_SUPERVISED:-}" ]]; then
  _gd_run "" "$CMD"
fi

# CONTINUATION-JOINED TEXT (2026-11-12, last pass 4 F2): bash removes a backslash-newline before it reads a
# word, so `GIT_CONFIG_KEY_0=core.hoo\<newline>ksPath` sets core.hooksPath. The raw-text GIT_CONFIG_* tests above
# read the text as written, and the extracted words never see a prefix assignment (the extractor strips it from
# its record), so on a call holding a continuation the raw tests run once more over the text with every
# backslash-newline removed (one sed, as the prefilter's retry: bash's substitution grows quadratically). Here,
# past the prefilter and the deadline's start, so a call the guard exits on pays nothing. Bounded as the SIZE GATE
# bounds the parsed-word pass (operator ruling, option B): only a text of at most 65,536 bytes is joined, and the
# tests read bytes (LC_ALL=C) by bracket class, never a lowercased copy, so the pass is one sed and at most five
# byte-wise scans of at most 64 KiB. Unbounded, four lowercased copies of a 516 KB multibyte text cost 0.2 s, and
# under a CPU quota that cut a `git reset --hard` base refused as a host stall (the ninth last pass's F1). Price,
# stated: a key split by a backslash-newline in a text over 64 KiB is not read, as before (60-day corpus: 1 call
# over 64 KiB holds a continuation; its joined text names no GIT_CONFIG_*); and a backslash-newline bash keeps
# (inside single quotes, or after an escaped backslash) is removed too, so text it joins only here counts, as a
# mention does.
_cj_due() {  # true when the text is at most 65,536 bytes and holds a backslash-newline
  local LC_ALL=C
  (( ${#CMD} <= 65536 )) && [[ "$CMD" == *$'\\\n'* ]]
}
_cj_tests() {
  local LC_ALL=C
  [[ "$_cj" =~ GIT_CONFIG_(PARAMETERS|COUNT|KEY_[0-9]+|VALUE_[0-9]+)[+]?= ]] || return 0
  [[ "$_cj" == *[Aa][Ll][Ii][Aa][Ss].* ]] && CMD_ENV_ALIAS=1
  [[ "$_cj" == *[Cc][Oo][Rr][Ee].[Ff][Ss][Mm][Oo][Nn][Ii][Tt][Oo][Rr]* ]] && CMD_ENV_FSMON=1
  [[ "$_cj" == *[Gg][Cc].*[Ee][Xx][Pp][Ii][Rr][Ee]* ]] && CMD_ENV_GCEXP=1
  [[ "$_cj" == *[Cc][Oo][Rr][Ee].[Hh][Oo][Oo][Kk][Ss][Pp][Aa][Tt][Hh]* ]] && CMD_ENV_HOOKSPATH=1
  return 0
}
if _cj_due; then
  _cj=$(sed -z 's/\\\n//g' <<<"$CMD")
  _cj_tests
  unset _cj
  [[ $CMD_ENV_HOOKSPATH -eq 1 ]] && _gd_mark
fi

# ── Split the command into the simple commands that will execute ─────────
# The shared extractor prints `<argc>\0<scope>[+][@i,j…]\0<word>\0…` per command
# (--scoped): <scope> names the shell the command runs in ('0' = this Bash
# call; '0.3' = a subshell, $( ), pipeline stage or child shell inside it),
# `+` marks an alternative form of the previous command (a body's variable with
# several values) and `@i,j…` lists the word indices completed at run time
# (UNKNOWN WORDS; absent when none, and from a CLI older than 2026-10-09); an entry `~i`
# marks word i WRITTEN too (WRITTEN WORDS; from a CLI older than 2026-10-13, none). Inside the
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
# PATH HINTS: a directory the other arms see as UNKNOWN_DIR but the core.hooksPath rule may still
# judge is "$UNKNOWN_DIR$HINT_SEP<path>" (every UNKNOWN_DIR test is a prefix test); FRESH is the
# path component standing for the directory a `$(mktemp …)` makes — it never exists at hook time.
HINT_SEP=$'\x1d'
FRESH=$'\x1cmktemp-fresh'
# The current command's path-hint descriptors (base64 after `,%` in the CLI's `@` list).
SEG_HINT=""
# MISSING DIRECTORY: "<dest>\x1f<source>" per path an earlier ln / git worktree add / .git copy
# creates (source empty = cannot be told), and RT_ANY when one landed somewhere not knowable.
RETARGETS=()
RT_ANY=0
CMD_HP_ANY=0
[[ "${CMD,,}" == *hookspath* ]] && CMD_HP_ANY=1
# EXPANDED WORDS (2026-11-12): bash forms some words only by expansion, so the raw-text tests above
# miss them — `export GIT_CONFIG_{COUNT=1,KEY_0=core.hooksPath,VALUE_0=/dev/null}` exports three
# variables whose names the text never spells. The extractor's records hold every word as bash forms
# it (brace expansion, filled values, a printf / echo producer's output), so the same tests run once
# more over all of them joined, and either reading sets a flag. The stream's count and scope fields
# cannot match a GIT_CONFIG_* test (base64 holds no `_` or `.`). Not read: an assignment the extractor
# strips from a record (`NAME=v git …`, env's and sudo's NAME=v arguments), which reaches no record's
# words.
# Case-insensitive tests by bracket class, never a lowercased copy, and one regex over the join first, so a stream
# holding none of the tested text is scanned once: over the 16 MiB a 19 KB string makes from one value passed 1,024 times,
# `${XW,,}` alone cost 1.1 s of a 2.5 s pass, a second full scan 0.3 s (Codex review 5, the last pass). The
# gc expiry test is a glob, as the raw one is: the regex `[Gg][Cc]\..*…` scans to the end of the join again
# from every `gc.`, so 8,000 of them with no `expire` after cost 1.0 s of CPU (the second last pass).
# SIZE GATE (operator ruling 2026-11-12, option B of the contention relay): the pass runs only on a --scoped stream of
# at most 2,048 fields whose join (one space between fields) is at most 65,536 bytes; above either bound the call is
# read exactly as before (the raw-text tests only). So the pass itself is bounded, about 8 ms of CPU at worst (what a flag it sets turns on is
# bounded at the LAYER-1 arm: SCAN BOUNDS, LOOKUP BUDGET):
# at most 2,048 field lengths read (_xw_small), then up to five regex scans of at most 64 KiB. Unbounded, joining and
# scanning a 16.8 MB stream cost 0.4 s and more, and beside busy processes a string base refused could be cut at the
# deadline and allowed. Price: a brace-built GIT_CONFIG_* override in a call whose parsed words pass either bound is not
# read, as before. 60-day corpus: largest stream 48,658 bytes, most fields 4,642; 0 calls over 64 KiB, 2 over 2,048
# fields (read as before; the pass flags nothing in either).
_xw_small() {  # true when the joined --scoped fields are at most 65,536 bytes and number at most 2,048
  local LC_ALL=C i n=${#FIELDS[@]} s=0
  (( n <= 2048 )) || return 1
  for (( i = 0; i < n; i++ )); do
    (( s += ${#FIELDS[i]} + 1, s <= 65537 )) || return 1
  done
}
if [[ $EXTRACTED -eq 1 ]] && _xw_small; then
  XW="${FIELDS[*]}"
  if [[ "$XW" =~ GIT_CONFIG_(PARAMETERS|COUNT|KEY_[0-9]+|VALUE_[0-9]+)[+]?= ]]; then
    [[ "$XW" =~ [Aa][Ll][Ii][Aa][Ss]\. ]] && CMD_ENV_ALIAS=1
    [[ "$XW" =~ [Cc][Oo][Rr][Ee]\.[Ff][Ss][Mm][Oo][Nn][Ii][Tt][Oo][Rr] ]] && CMD_ENV_FSMON=1
    [[ "$XW" == *[Gg][Cc].*[Ee][Xx][Pp][Ii][Rr][Ee]* ]] && CMD_ENV_GCEXP=1
    [[ "$XW" =~ [Cc][Oo][Rr][Ee]\.[Hh][Oo][Oo][Kk][Ss][Pp][Aa][Tt][Hh] ]] && CMD_ENV_HOOKSPATH=1
  fi
  unset XW
fi
[[ $CMD_ENV_HOOKSPATH -eq 1 ]] && _gd_mark

# ── GIT ALIASES (see the header) ─────────────────────────────────────────────
# GIT_BUILTINS: `git --list-cmds=builtins` minus `git --list-cmds=deprecated` on git 2.54.0.
# git never expands an alias named like a builtin, except a DEPRECATED one (`pack-redundant`,
# `whatchanged`: left out), so a subcommand in this list costs no lookup. The probe diffs it
# against the installed git (cell AL-drift): regenerate it when git gains or loses a builtin.
GIT_BUILTINS='
add am annotate apply archive backfill bisect blame branch bugreport bundle cat-file
check-attr check-ignore check-mailmap check-ref-format checkout checkout--worker
checkout-index cherry cherry-pick clean clone column commit commit-graph commit-tree config
count-objects credential credential-cache credential-cache--daemon credential-store
describe diagnose diff diff-files diff-index diff-pairs diff-tree difftool fast-export
fast-import fetch fetch-pack fmt-merge-msg for-each-ref for-each-repo format-patch format-rev fsck
fsck-objects fsmonitor--daemon gc get-tar-commit-id grep hash-object help history hook
index-pack init init-db interpret-trailers last-modified log ls-files ls-remote ls-tree
mailinfo mailsplit maintenance merge merge-base merge-file merge-index merge-ours
merge-recursive merge-recursive-ours merge-recursive-theirs merge-subtree merge-tree mktag
mktree multi-pack-index mv name-rev notes pack-objects pack-refs patch-id pickaxe prune
prune-packed pull push range-diff read-tree rebase receive-pack reflog refs remote
remote-ext remote-fd repack replace replay repo rerere reset restore rev-list rev-parse
revert rm send-pack shortlog show show-branch show-index show-ref sparse-checkout stage
stash status stripspace submodule--helper switch symbolic-ref tag unpack-file
unpack-objects update-index update-ref update-server-info upload-archive
upload-archive--writer upload-pack url-parse var verify-commit verify-pack verify-tag version
worktree write-tree
'
GIT_BUILTINS=" ${GIT_BUILTINS//$'\n'/ } "
# The most alias expansions one command may take before the guard blocks. git has no depth
# limit, only loop detection ("alias loop detected"); no real chain comes near 8.
ALIAS_MAX=8
# A `!` alias body is judged by a child run of this hook, which inherits the depth here.
ALIAS_DEPTH_BASE="${DHX_GIT_GUARD_ALIAS_DEPTH:-0}"
[[ "$ALIAS_DEPTH_BASE" =~ ^[0-9]+$ ]] || ALIAS_DEPTH_BASE=0
ALIAS_DEPTH=$ALIAS_DEPTH_BASE
# The aliases the current command expanded, as "'name' = 'body'" (the block reason names
# them), and ALIAS_PLANT, the alias a `git config` call defines. run_segment resets both.
ALIAS_TRAIL=()
ALIAS_PLANT=""
ALIAS_REMEDY="; run the expanded command explicitly, not the alias"
SELF_PATH=$(readlink -f "${BASH_SOURCE[0]}")
# The child run judging a `!` body for a parent whose directory is unknown starts unknown too.
[[ "${DHX_GIT_GUARD_UNKNOWN_CWD:-}" == "1" ]] && RUNNING_CWD="$UNKNOWN_DIR"

# _split_cmdline <body> — split an alias body into SPLIT exactly as git's split_cmdline (alias.c)
# does: whitespace separates outside quotes, '…' and "…" quote, a backslash escapes the next
# character outside single quotes, nothing is expanded. Returns 1 where git refuses the body
# (an unclosed quote, a trailing backslash: "bad alias string") — git then runs nothing.
SPLIT=()
_split_cmdline() {
  local s="$1" q="" c cur="" k=0 n=${#1}
  SPLIT=()
  while [[ $k -lt $n ]]; do
    c="${s:k:1}"
    if [[ -z "$q" && "$c" == [[:space:]] ]]; then
      SPLIT+=("$cur"); cur=""
      while [[ $((k + 1)) -lt $n && "${s:k+1:1}" == [[:space:]] ]]; do k=$((k + 1)); done
    elif [[ -z "$q" && ( "$c" == "'" || "$c" == '"' ) ]]; then
      q="$c"
    elif [[ -n "$q" && "$c" == "$q" ]]; then
      q=""
    else
      if [[ "$c" == '\' && "$q" != "'" ]]; then
        k=$((k + 1))
        [[ $k -lt $n ]] || return 1
        c="${s:k:1}"
      fi
      cur+="$c"
    fi
    k=$((k + 1))
  done
  [[ -z "$q" ]] || return 1
  SPLIT+=("$cur")
}

# _alias_key <config-key> — true when the key holds an alias body, as git's config_alias_cb
# (alias.c) reads it: `alias.<name>` and `alias..<name>` match <name> case-insensitively,
# `alias.<name>.command` (the subsection form, any characters) case-sensitively; any other
# `alias.<sub>.<var>` is not an alias. Sets ALIAS_KEY (the name) and ALIAS_KEY_CS (1 = exact).
ALIAS_KEY="" ALIAS_KEY_CS=0
_alias_key() {
  local k="$1" rest sub var
  [[ "${k:0:6}" == [aA][lL][iI][aA][sS]. ]] || return 1
  rest="${k:6}"
  if [[ "$rest" == *.* ]]; then
    sub="${rest%.*}" var="${rest##*.}"
    if [[ -n "$sub" ]]; then
      [[ "${var,,}" == "command" ]] || return 1
      ALIAS_KEY="$sub" ALIAS_KEY_CS=1
      return 0
    fi
    rest="$var"
  fi
  [[ -n "$rest" ]] || return 1
  ALIAS_KEY="$rest" ALIAS_KEY_CS=0
}
_alias_matches() {
  if [[ $ALIAS_KEY_CS -eq 1 ]]; then [[ "$ALIAS_KEY" == "$1" ]]; else [[ "${ALIAS_KEY,,}" == "${1,,}" ]]; fi
}

# _alias_lookup <name> <run-cwd> <global-prefix…> — the body git would expand <name> to, in
# ALIAS_BODY; returns 1 when there is none. Inline `-c` definitions are read first, with no
# git call: git reads command-line config last, so the last inline match beats every file.
# Otherwise ONE `git <REPLAY> config --get-regexp -z '^alias\.'`, where the REPLAY prefix
# (_replay_args, as is_primary uses it) decides which repo's config is read: the same files
# git's own lookup reads, in the same order, the last match winning. A directory this hook
# cannot know, with no absolute -C to re-anchor it, reads system and global config only
# (`-C /`): a repo-local alias there is not seen (stated residual). A failing lookup reads as
# "no alias", the guard's fail-open convention for its git calls (is_primary): git's own
# resolution reads the same config and fails the same way (a bad -C dir, a malformed file).
ALIAS_BODY="" ALIAS_FROM=""
# ALIAS_ENV: `NAME=value` words the lookup runs under (`env …`): a GIT_DIR / GIT_COMMON_DIR
# this command line sets (_env_sets), so the lookup reads the repo the command will.
ALIAS_ENV=()
# The config read per (environment, replay arguments), kept for the run: nothing this guard judges
# runs before it answers, so the config is the same at every record. One read per distinct
# directory, not per record (brief 1 pass 36: 2,000 run-time-headed git records each forked git,
# ~2.7 ms apiece, past the hook timeout). ALIAS_CFG: key -> `<start>:<count>` in ALIAS_CFG_RECS.
declare -A ALIAS_CFG=()
ALIAS_CFG_RECS=()
_alias_lookup() {
  local name="$1" run_cwd="$2"; shift 2
  local -a gp=("$@") rp=() recs=()
  local k=0 kv found=0 body="" r
  ALIAS_BODY=""
  while [[ $k -lt ${#gp[@]} ]]; do
    kv=""
    case "${gp[$k]}" in
      -c) kv="${gp[$((k + 1))]:-}"; k=$((k + 2)) ;;
      -C|--git-dir|--work-tree|--namespace|--super-prefix) k=$((k + 2)); continue ;;
      -c?*) kv="${gp[$k]#-c}"; k=$((k + 1)) ;;
      *) k=$((k + 1)); continue ;;
    esac
    # A value-less `-c alias.x` is refused by git itself (an alias needs a value).
    [[ "$kv" == *=* ]] || continue
    _alias_key "${kv%%=*}" && _alias_matches "$name" || continue
    found=1 body="${kv#*=}"
  done
  if [[ $found -eq 1 ]]; then ALIAS_BODY="$body" ALIAS_FROM=inline; return 0; fi
  ALIAS_FROM=config
  if _replay_args "$run_cwd" "${gp[@]}"; then
    rp=("${REPLAY[@]}")
  else
    rp=(-C /)
    k=0
    while [[ $k -lt ${#gp[@]} ]]; do
      case "${gp[$k]}" in
        -c) rp+=(-c "${gp[$((k + 1))]:-}"); k=$((k + 2)); continue ;;
        -C|--git-dir|--work-tree|--namespace|--super-prefix) k=$((k + 2)); continue ;;
        -c?*) rp+=("${gp[$k]}") ;;
      esac
      k=$((k + 1))
    done
  fi
  # -z: `<key>\n<value>\0` per entry (a value-less entry has no \n).
  local ck
  printf -v ck '%q ' "${ALIAS_ENV[@]}" -- "${rp[@]}"
  if [[ -n "${ALIAS_CFG[$ck]+x}" ]]; then
    recs=("${ALIAS_CFG_RECS[@]:${ALIAS_CFG[$ck]%:*}:${ALIAS_CFG[$ck]#*:}}")
  else
    mapfile -d '' -t recs < <(env "${ALIAS_ENV[@]}" git "${rp[@]}" config --get-regexp -z '^alias\.' 2>/dev/null)
    ALIAS_CFG[$ck]="${#ALIAS_CFG_RECS[@]}:${#recs[@]}"
    ALIAS_CFG_RECS+=("${recs[@]}")
  fi
  for r in "${recs[@]}"; do
    [[ "$r" == *$'\n'* ]] || continue
    _alias_key "${r%%$'\n'*}" && _alias_matches "$name" || continue
    found=1 body="${r#*$'\n'}"
  done
  [[ $found -eq 1 ]] || return 1
  ALIAS_BODY="$body"
}

# _shell_word <text> — read the shell word <text> starts with into SV when its value is fixed in
# the text: unquoted or quoted literal characters, a leading `~` / `$HOME` / `${HOME}`. Returns 1
# for any other expansion (`$X`, `$( )`, a backtick) or a backslash: the value is not known.
SV=""
_shell_word() {
  local t="$1" c q="" k=0 n
  SV=""
  case "$t" in
    '~/'*|'$HOME/'*|'${HOME}/'*) SV="$HOME"; t="/${t#*/}" ;;
    '~'|'$HOME'|'${HOME}') SV="$HOME"; t="" ;;
    '~'[[:space:]\;\&\|\)]*|'$HOME'[[:space:]\;\&\|\)]*|'${HOME}'[[:space:]\;\&\|\)]*)
      SV="$HOME"; t="${t#\~}"; t="${t#\$HOME}"; t="${t#\$\{HOME\}}" ;;
  esac
  n=${#t}
  while [[ $k -lt $n ]]; do
    c="${t:k:1}"
    if [[ -z "$q" ]]; then
      case "$c" in
        [[:space:]]|';'|'&'|'|'|'('|')'|'<'|'>') break ;;
        "'"|'"') q="$c" ;;
        '$'|'`'|'\') return 1 ;;
        *) SV+="$c" ;;
      esac
    elif [[ "$c" == "$q" ]]; then
      q=""
    elif [[ "$q" == '"' && ( "$c" == '$' || "$c" == '`' || "$c" == '\' ) ]]; then
      return 1
    else
      SV+="$c"
    fi
    k=$((k + 1))
  done
  # SW_MAX (the GIT_DIR scan reads a slice): a word that runs to the end of a slice longer than
  # SW_MAX may run on past it, so its value is not known: 3, the scan's bound, not 1. The slice as passed ($1), not t, which a
  # `~/` / `$HOME/` / `${HOME}/` prefix has shortened (the sixth last pass's F1).
  [[ -n "${SW_MAX:-}" && $k -ge $n && ${#1} -gt $SW_MAX ]] && return 3
  [[ -z "$q" ]]
}

# _env_sets — the values this command line gives GIT_DIR / GIT_COMMON_DIR (`NAME=v git …`,
# `export NAME=v`, `NAME=v; …`), which decide which repo's config git reads, as ENV_SETS: one
# `\x1f`-joined set of NAME=value words per lookup. Every assignment counts, whichever git it
# precedes (the text does not say which command a prefix reaches). Returns 1 when one of them
# has a value this guard cannot know (an empty one included).
ENV_SETS=()
# Read once: the answer depends on $CMD alone, and inspect_segment asks per record (pass 36).
ENV_SETS_RC=""
_env_sets() {
  [[ -n "$ENV_SETS_RC" ]] || { _env_sets_scan; ENV_SETS_RC=$?; }
  return "$ENV_SETS_RC"
}
# SCAN BOUNDS (2026-11-12; last pass 4 F1 and the two reviews of it). Past any of these the values cannot
# be told (return 3, apart from an unreadable value's 1: the LAYER-1 override refuses on either, and GIT
# ALIASES refuses a 3 under any command word, where it lets a 1 pass under one completed at run time as
# before; with the same 1 a bound turned base's refusal of `read -r G <<<git; GIT_DIR=<repo>/.git $G
# <alias> # <33 x MY_GIT_DIR=>` into an allow, the seventh last pass's F1): a command over ENV_CMD_MAX bytes
# that holds either name, more than ENV_OCC_CAP occurrences of either name (a longer name such as
# MY_GIT_DIR= counts), a value whose word runs past ENV_VAL_MAX characters of text, more than ENV_VAL_SUM
# characters of values in all, or more than ENV_SETS_CAP sets once repeated values are dropped. Offsets
# are bytes (LC_ALL=C in _env_big / _env_next only: in a UTF-8 locale the strip re-counts the characters
# before every step); a value is read by _shell_word in the caller's locale, as before, so every value
# under the bounds reads exactly as base reads it. Unbounded, the scan grew with the text before its first
# lookup: the old strip `${rest#*"$name="}` quadratic in an occurrence's offset, _shell_word quadratic in
# a value's length, the D·C product unbounded. Under a 30% CPU quota one GIT_DIR= after 300 KB, one 100 KB
# value, 8,000 GIT_DIR= or 1,200 of each name met the deadline with at most one lookup made, and the cut's
# host-stall reading allowed `git reset --hard` that base refused. 60-day corpus (771,333 calls): 494 hold
# either name's text, at most 20 occurrences and a 27,384-byte command; the scan reaches at most 3 sets, a
# 460-character value and 460 characters of values. None passes a bound (a replay of the 4,669 calls whose
# verdict could move moved none).
ENV_CMD_MAX=65536 ENV_OCC_CAP=32 ENV_VAL_MAX=1024 ENV_VAL_SUM=4096 ENV_SETS_CAP=32
_env_big() {  # true when $CMD is over ENV_CMD_MAX bytes
  local LC_ALL=C
  (( ${#CMD} > ENV_CMD_MAX ))
}
_env_next() {  # the next "$name=" in $rest (the caller's locals): pre = the text before it, rest = the text after
  local LC_ALL=C
  [[ "$rest" == *"$name="* ]] || return 1
  pre="${rest%%"$name="*}"
  rest="${rest:${#pre}+${#name}+1}"
}
_env_sets_scan() {
  local name rest pre d c r occ=0 sum=0
  local -a dirs=() commons=()
  local -A seen=()
  ENV_SETS=()
  [[ $CMD_SETS_GIT_DIR -eq 1 ]] || return 0
  _env_big && return 3
  for name in GIT_DIR GIT_COMMON_DIR; do
    rest="$CMD"
    while _env_next; do
      (( ++occ <= ENV_OCC_CAP )) || return 3
      # A longer name (MY_GIT_DIR=) is another variable.
      [[ -n "$pre" && "${pre: -1}" == [[:alnum:]_] ]] && continue
      SW_MAX=$ENV_VAL_MAX _shell_word "${rest:0:ENV_VAL_MAX+1}"; r=$?
      (( r == 3 )) && return 3
      [[ $r -eq 0 && -n "$SV" ]] || return 1
      (( (sum += ${#SV}) <= ENV_VAL_SUM )) || return 3
      [[ -n "${seen[$name=$SV]+x}" ]] && continue
      seen[$name=$SV]=1
      if [[ "$name" == GIT_DIR ]]; then dirs+=("$SV"); else commons+=("$SV"); fi
    done
  done
  (( ${#dirs[@]} + ${#commons[@]} * (1 + ${#dirs[@]}) <= ENV_SETS_CAP )) || return 3
  for d in "${dirs[@]}"; do ENV_SETS+=("GIT_DIR=$d"); done
  for c in "${commons[@]}"; do
    ENV_SETS+=("GIT_COMMON_DIR=$c")
    for d in "${dirs[@]}"; do ENV_SETS+=("GIT_DIR=$d"$'\x1f'"GIT_COMMON_DIR=$c"); done
  done
  return 0
}

# _unknown_remap <index> <delta> <keep-tail> — SEG_UNKNOWN for an argv whose word <index> (the
# alias) became <delta>+1 words: indices below it kept, it dropped, later ones moved by
# <delta> (keep-tail 1) or dropped (0).
_unknown_remap() {
  local cut="$1" delta="$2" tail="$3" x out=""
  local -a xs=()
  local s="${SEG_UNKNOWN#,}"
  s="${s%,}"
  [[ -n "$s" ]] || { printf ''; return 0; }
  IFS=, read -ra xs <<<"$s"
  local m n
  for x in "${xs[@]}"; do
    # `~i` (WRITTEN WORDS) moves with word i.
    m=""; n="$x"
    [[ "$x" == "~"* ]] && { m="~"; n="${x#\~}"; }
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    if [[ $n -lt $cut ]]; then out+=",$m$n"
    elif [[ $n -gt $cut && $tail -eq 1 ]]; then out+=",$m$((n + delta))"
    fi
  done
  [[ -n "$out" ]] && out+=","
  printf '%s' "$out"
}

# _alias_shell <run-cwd> <body> <shell-word…> — judge a `!` alias body (without the `!`) by a
# child run of this hook, through the same extractor path a `bash -c` body takes. The command
# is the body plus the arguments git appends (it runs `sh -c '<body> "$@"'`), already
# shell-quoted by the caller; it runs where git runs it: the repo's top level, else the
# effective dir. A parent directory this hook cannot know stays unknown in the child. The
# global prefix is ALIAS_GP. Returns 1 with BLOCK_REASON set when the child blocks.
ALIAS_GP=()
_alias_shell() {
  local run_cwd="$1" body="$2"; shift 2
  local cmd="$body" a dir="" unk="" input out k=0
  for a in "$@"; do cmd+=" $a"; done
  # A WRITTEN argument (_judge_body): the child reads its variable as written too.
  [[ -n "${ALIAS_WRITTEN:-}" ]] && cmd="read -r __dhx_alias_w; $cmd"
  # A GIT_DIR / GIT_COMMON_DIR the lookup ran under reaches the body's own git calls too.
  for a in "${ALIAS_ENV[@]}"; do printf -v a '%q' "$a"; cmd="export $a; $cmd"; done
  if _replay_args "$run_cwd" "${ALIAS_GP[@]}"; then
    dir=$(git "${REPLAY[@]}" rev-parse --path-format=absolute --show-toplevel 2>/dev/null) || dir=""
    if [[ -z "$dir" ]]; then
      # Not in a work tree: the shell runs in the directory git's -C sequence reached.
      while [[ $k -lt ${#REPLAY[@]} ]]; do
        if [[ "${REPLAY[$k]}" == "-C" ]]; then
          a="${REPLAY[$((k + 1))]:-}"
          case "$a" in /*) dir="$a" ;; ?*) dir="$dir/$a" ;; esac
          k=$((k + 2)); continue
        fi
        k=$((k + 1))
      done
    fi
  else
    unk=1
  fi
  [[ -n "$dir" && -d "$dir" ]] || dir="$HOOK_CWD"
  input=$(jq -cn --arg c "$cmd" --arg d "$dir" '{tool_input:{command:$c},cwd:$d}')
  out=$(DHX_GIT_GUARD_ALIAS_DEPTH=$ALIAS_DEPTH DHX_GIT_GUARD_UNKNOWN_CWD="$unk" \
    bash "$SELF_PATH" <<<"$input" 2>/dev/null)
  [[ $? -eq 2 ]] || return 0
  out="${out%%$'\n'*}"
  out="${out#BLOCKED: git destructive-op guard tripped on }"
  BLOCK_REASON="${out%"$ALIAS_REMEDY"}"
  return 1
}

# _judge_body <body> <tail 0|1> — judge an alias body in place of word sub_i of the CALLER's
# argv (inspect_segment's locals tokens / sub_i / global_prefix / gate_cwd: bash scope is
# dynamic). tail 1 keeps the words after sub_i as the body's arguments (an invocation); tail 0
# drops them (a definition). Returns 1 with BLOCK_REASON set when the expansion blocks.
_judge_body() {
  local body="$1" tail="$2" k q rc saved ALIAS_WRITTEN=""
  local -a args=() argv=()
  if [[ $ALIAS_DEPTH -ge $ALIAS_MAX ]]; then
    BLOCK_REASON="a git alias chain longer than $ALIAS_MAX expansions"
    return 1
  fi
  ALIAS_DEPTH=$((ALIAS_DEPTH + 1))
  if [[ "$body" == '!'* ]]; then
    if [[ $tail -eq 1 ]]; then
      for ((k = sub_i + 1; k < ${#tokens[@]}; k++)); do
        printf -v q '%q' "${tokens[$k]}"
        # A word completed at run time stays one in the child (an unassigned variable). A WRITTEN
        # word (its value can begin a field: the extractor's writtenLeads) stays written AND
        # leading: a variable the child reads, nothing before it (ALIAS_WRITTEN puts a
        # `read __dhx_alias_w;` in front of the child's command).
        if [[ "$SEG_UNKNOWN" == *",~$k,"* ]]; then
          q='"$__dhx_alias_w"'
          ALIAS_WRITTEN=1
        else
          [[ "$SEG_UNKNOWN" == *",$k,"* ]] && q+='"$__dhx_alias_arg"'
        fi
        args+=("$q")
      done
    fi
    ALIAS_GP=("${global_prefix[@]}")
    _alias_shell "$gate_cwd" "${body:1}" "${args[@]}"
    return
  fi
  # A body git refuses to split runs nothing.
  _split_cmdline "$body" || return 0
  argv=("${tokens[@]:0:sub_i}" "${SPLIT[@]}")
  [[ $tail -eq 1 ]] && argv+=("${tokens[@]:sub_i+1}")
  saved="$SEG_UNKNOWN"
  SEG_UNKNOWN=$(_unknown_remap "$sub_i" $((${#SPLIT[@]} - 1)) "$tail")
  inspect_segment "${argv[@]}"
  rc=$?
  SEG_UNKNOWN="$saved"
  return $rc
}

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
  if [[ "$run_cwd" != "$UNKNOWN_DIR"* ]]; then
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
  local b="$1"
  [[ "$b" == *[\"\']* ]] && b="${b//[\"\']/}"
  # Suffix tests, not `${b##*/}`: that is quadratic in the word, and a spliced value can make a
  # word of kilobytes once per record (brief 1 pass 36: 1,500 of 3 KB took 2.3 s).
  [[ "$b" == "git" || "$b" == */git ]] && return 0
  [[ ${#b} -gt 8 ]] && b="${b: -8}"
  b="${b,,}"
  [[ "$b" == "git.exe" || "$b" == "/git.exe" ]]
}

# _unknown_option <index> <word> — true when the extractor listed word <index> as
# completed at run time (SEG_UNKNOWN) AND its known text is an option name: it
# starts with `-` and holds no `=`. A `--name=$(…)` word keeps a literal option
# name, and none of the gated flags takes a value. Parameter expansion only (HP-028).
_unknown_option() {
  [[ -n "$SEG_UNKNOWN" && "$SEG_UNKNOWN" == *",$1,"* ]] || return 1
  [[ "$2" == -* && "$2" != *=* ]]
}

# _written_word <index> — true when the extractor listed word <index> as WRITTEN (`~i`): it
# reads a name an unmodelled write may have set to anything, where that value can begin a field
# or follow a `:` (the extractor's writtenLeads: `$F`, unquoted `prefix$F`, `main:$F`; never
# `"prefix$F"`). WRITTEN WORDS. The push and reset arms only.
_written_word() {
  [[ -n "$SEG_UNKNOWN" && "$SEG_UNKNOWN" == *",~$1,"* ]]
}

# _unknown_word <index> — true when the extractor listed word <index> as completed at run time,
# whatever its known text (empty for a substitution). RESET: EVERY UNKNOWN ARGUMENT. The reset
# arm only.
_unknown_word() {
  [[ -n "$SEG_UNKNOWN" && "$SEG_UNKNOWN" == *",$1,"* ]]
}

# _push_word <word> — 1 (BLOCK_REASON set) when git push reads <word> as a force: a whole-token
# --force, a single-dash short cluster holding f, or a refspec with a `:`-part starting `+`. The
# GIT-SAFE-07 spellings are matched first so the --force test cannot trip on their prefix.
_push_word() {
  local t="$1"
  case "$t" in
    --force-with-lease|--force-with-lease=*|--force-if-includes) return 0 ;;
    --force)
      BLOCK_REASON="--force flag present (use --force-with-lease)"
      return 1 ;;
    -*)
      # -[a-zA-Z]+ requires a single leading dash, so --foo cannot match here.
      if [[ "$t" =~ ^-[a-zA-Z]+$ && "$t" == *f* ]]; then
        BLOCK_REASON="-f short-flag cluster '$t' (use --force-with-lease)"
        return 1
      fi
      return 0 ;;
    *)
      if [[ "$t" == *+* ]]; then
        local IFS_BAK="$IFS" p
        IFS=':'
        local -a parts
        read -ra parts <<<"$t"
        IFS="$IFS_BAK"
        for p in "${parts[@]}"; do
          if [[ "$p" == +* ]]; then
            BLOCK_REASON="refspec '$t' has leading '+' (force-push via refspec; use --force-with-lease)"
            return 1
          fi
        done
      fi
      return 0 ;;
  esac
}

# _push_split <ifs> <value> <sfx> — PS_FIELDS: the fields bash makes of an unquoted expansion whose
# value is <value> followed by the literal <sfx> (never split), field splitting only (globbing off).
_push_split() {
  local -
  set -f
  local ifs="$1" v="$2" sfx="$3" sent=$'\001'
  PS_FIELDS=()
  if [[ -z "$sfx" ]]; then
    local IFS="$ifs"
    PS_FIELDS=($v)
    return 0
  fi
  # A sentinel no IFS value holds marks where the literal rest joins the last field.
  [[ "$ifs" == *"$sent"* ]] && sent=$'\002'
  local IFS="$ifs"
  PS_FIELDS=($v$sent)
  local last="${PS_FIELDS[-1]}"
  PS_FIELDS[-1]="${last%"$sent"}$sfx"
}

# _push_any_split <value> <sfx> — 1 (PS_FIELD, BLOCK_REASON set) when SOME IFS could cut a field
# _push_word refuses out of <value> (then <sfx>): a field starting at a `-` or `+` whose bounding
# characters, the would-be delimiters, do not occur inside it. For an IFS the extractor cannot name.
_push_any_split() {
  local v="$1" sfx="$2" n=${#1} a b s l r
  for ((a = 0; a < n; a++)); do
    [[ "${v:a:1}" == [-+] ]] || continue
    l=""; [[ $a -gt 0 ]] && l="${v:a-1:1}"
    for ((b = a; b < n; b++)); do
      s="${v:a:b-a+1}"
      [[ -n "$l" && "$s" == *"$l"* ]] && break
      r=""; [[ $((b + 1)) -lt $n ]] && r="${v:b+1:1}"
      if [[ -z "$r" ]]; then s+="$sfx"
      elif [[ "$s" == *"$r"* ]]; then continue
      fi
      if ! _push_word "$s"; then PS_FIELD="$s"; return 1; fi
    done
  done
  # The literal rest alone, after a delimiter that ends the value.
  if [[ -n "$sfx" && $n -gt 0 ]] && ! _push_word "$sfx"; then PS_FIELD="$sfx"; return 1; fi
  return 0
}

# _push_hint_judge <index> <word> — 1 (BLOCK_REASON set) when word <index> is completed at run time
# but its PATH HINTS descriptor knows its value, and bash would pass a field from it that _push_word
# refuses. PUSH HINTS in the header. A mktemp descriptor is not a whole value: not read.
_push_hint_judge() {
  local i="$1" t="$2"
  [[ -n "$SEG_HINT" ]] && _unknown_word "$i" || return 0
  local -a f=()
  mapfile -d '' -t f < <(jq -Rj --argjson i "$i" '
    @base64d | fromjson | map(select(.i == $i)) | first // empty |
    if .mk != null then empty else
      [ (.env // ""), (.text // ""), (.sfx // ""), (.u // false | tostring),
        (if has("ifs") | not then "none" elif .ifs == null then "unknown" else "list" end) ]
      + (.ifs // []) | map(. + "\u0000") | add
    end' <<<"$SEG_HINT" 2>/dev/null)
  [[ ${#f[@]} -ge 5 ]] || return 0
  local env="${f[0]}" text="${f[1]}" sfx="${f[2]}" u="${f[3]}" st="${f[4]}" base v ifs fv
  [[ "$text" == *"$sfx" ]] || return 0
  base="${text%"$sfx"}"
  local -a vals=()
  if [[ -n "$env" ]]; then
    _hint_env "$env" || return 0
    for v in "${HV[@]}"; do vals+=("$v$base"); done
  else
    vals=("$base")
  fi
  for v in "${vals[@]}"; do
    if [[ "$u" != true ]]; then
      _push_word "$v$sfx" || { BLOCK_REASON="argument '$t' is '$v$sfx' in bash — $BLOCK_REASON"; return 1; }
      continue
    fi
    # Bash's default IFS always counts: an IFS assignment may not have run before the word.
    local -a readings=($' \t\n')
    [[ "$st" == list ]] && readings+=("${f[@]:5}")
    for ifs in "${readings[@]}"; do
      _push_split "$ifs" "$v" "$sfx"
      for fv in "${PS_FIELDS[@]}"; do
        _push_word "$fv" || { BLOCK_REASON="argument '$t' passes '$fv' when bash expands it — $BLOCK_REASON"; return 1; }
      done
    done
    if [[ "$st" == unknown ]] && ! _push_any_split "$v" "$sfx"; then
      BLOCK_REASON="argument '$t' can split into '$PS_FIELD' under the IFS this command computes — $BLOCK_REASON"
      return 1
    fi
  done
  return 0
}

# ── RECOVERY NET (2026-10-20; see the header) ─────────────────────────────────────────────
RN_HINT="snapshots expire via the cross-repo pruner scripts/fleet/recovery-net-prune.sh; to restore, read 'git reflog refs/wip/<lane>/<session>'"

# _expiry_immediate <value> — true when an expiry value cuts off later than one day ago, so it
# drops (nearly) every entry or object: `now` / `all`, or what git's own expiry parser
# (parse_expiry_date, through `config --type=expiry-date`) puts inside the last day, `0` included
# (it parses as now). `never` / `false`, a day or more back, and a value git refuses are not.
_expiry_immediate() {
  local v="${1,,}" ts now
  case "$v" in
    now|all) return 0 ;;
    never|false|"") return 1 ;;
  esac
  ts=$(git -C / -c "dhx.expiry=$1" config --type=expiry-date --get dhx.expiry 2>/dev/null) || return 1
  [[ "$ts" =~ ^[0-9]+$ ]] || return 1
  now=${EPOCHSECONDS:-$(date +%s)}
  # Past 2^62 is TIME_MAX-class: compare as text before bash's signed arithmetic wraps it.
  [[ ${#ts} -ge 19 ]] && return 0
  (( ts > now - 86400 + 60 ))
}

# _cfg_override <key-glob> [immediate] — true when this git invocation sets a config key matching
# <key-glob> (lower case, a bash glob) for this command only: `-c k[=v]` / `-ck[=v]` in the CALLER's
# global_prefix, `--config-env k=VAR` in its cfg_env (inspect_segment's locals; bash scope is
# dynamic), or the command text's GIT_CONFIG_* environment (CMD_ENV_FSMON / CMD_ENV_GCEXP, chosen
# by the caller as $3). With `immediate`, only a value _expiry_immediate accepts counts, and a value
# this guard cannot see (--config-env, the environment) counts too. CFG_HOW names the form found.
CFG_HOW=""
_cfg_override() {
  local glob="$1" mode="${2:-}" envflag="${3:-0}" k=0 kv e key
  CFG_HOW=""
  while [[ $k -lt ${#global_prefix[@]} ]]; do
    kv=""
    case "${global_prefix[$k]}" in
      -c) kv="${global_prefix[$((k + 1))]:-}"; k=$((k + 2)) ;;
      -C|--git-dir|--work-tree|--namespace|--super-prefix) k=$((k + 2)); continue ;;
      -c?*) kv="${global_prefix[$k]#-c}"; k=$((k + 1)) ;;
      *) k=$((k + 1)); continue ;;
    esac
    key="${kv%%=*}"
    # shellcheck disable=SC2053  # the glob is the point
    [[ "${key,,}" == $glob ]] || continue
    if [[ "$mode" == immediate ]]; then
      [[ "$kv" == *=* ]] || continue
      _expiry_immediate "${kv#*=}" || continue
    fi
    CFG_HOW="-c $kv"
    return 0
  done
  for e in "${cfg_env[@]}"; do
    key="${e%%=*}"
    # shellcheck disable=SC2053
    [[ "${key,,}" == $glob ]] || continue
    CFG_HOW="--config-env $e"
    return 0
  done
  if [[ "$envflag" == 1 ]]; then
    CFG_HOW="GIT_CONFIG_PARAMETERS / GIT_CONFIG_KEY_n in this command"
    return 0
  fi
  return 1
}

# _wip_ref <word> [dwim] — true when the ref word names the recovery-net namespace: `refs/wip` or
# `refs/wip/…`, any `@{…}` selector dropped. With `dwim` (reflog delete / expire / drop, which
# resolve short names) `wip/…` counts too: git tries refs/wip/<x> before refs/heads/wip/<x>.
_wip_ref() {
  local r="${1%%@\{*}"
  [[ "$r" == refs/wip || "$r" == refs/wip/* ]] && return 0
  [[ "${2:-}" == dwim && "$r" == wip/?* ]]
}

# ── WHOLE-TREE MOVES (2026-10-16) ──────────────────────────────────────────────────────────
# In a SHARED main checkout, checkout/switch/reset that would move the whole tree are declined
# before they run: git writes the index (and, for checkout/switch/reset --keep|--merge|--hard, the
# files) BEFORE its ref update, so where the fleet reference-transaction hook then refuses the
# move, the shared index is left reading as a staged revert of HEAD (cross-repo
# docs/git/reference-transaction-head-guard.md §8.9). Ruling: cross-repo
# reports/2026-10-15-presteer-vetoed-detach-residue-evidence/resolution.md F4; scope and
# unreadable-target forks: reports/2026-10-16-presteer-whole-tree-move-guard-scope-evidence/
# (this repo). Declined: checkout/switch to a commit, --detach, any branch but the current one or
# `main`, a forced (-f/--force/--discard-changes) whole-tree checkout or switch, reset to anything
# but HEAD (every mode; reset --hard keeps its own, global, refusal). Allowed: path forms
# (`checkout [<rev>] -- <path>`, `checkout <rev> <path>`, `reset [<rev>] -- <path>`, -p,
# --pathspec-from-file), staying on the current branch, and a plain `checkout main`/`switch main`.
# A target word completed at run time is declined unless the operation is provably a path form
# (F2 "operation-aware"); the hook never runs a substitution.
#
# _shared_tree_primary <running-cwd> <global-prefix-token...> — the scope (F1 "enrolled or
# declared"): the effective checkout is a primary AND its repo declares a shared tree
# (declares_shared_primary, legacy alias included) OR carries `reftxn.enrolled true` in its own
# <common-dir>/config. Read with `git config --file`, never the command's `-c` options: a
# `git -c reftxn.enrolled=false checkout X` cannot switch the scope off.
_shared_tree_primary() {
  is_primary "$@" || return 1
  declares_shared_primary "$@" && return 0
  _replay_args "$@" || return 1
  local common
  common=$(git "${REPLAY[@]}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  [[ -n "$common" && -f "$common/config" ]] || return 1
  [[ "$(git config --file "$common/config" --bool --get reftxn.enrolled 2>/dev/null)" == true ]]
}

# _target_enrolled <running-cwd> <global-prefix-token...> — the LAYER-1 PER-COMMAND OVERRIDE
# scope: 0 when the repo this invocation reaches carries `reftxn.enrolled true` in its own
# <common-dir>/config (primary or linked worktree alike: they share that file), 1 when it
# provably does not (no repo there, or not enrolled), 2 when it cannot be told — a directory
# completed at run time (_replay_args), or a GIT_DIR / GIT_COMMON_DIR value this command line
# gives that the guard cannot read (_env_sets). Every such value counts beside the plain lookup,
# as for aliases. Unlike _shared_tree_primary, a shared-tree declaration does not count, and the
# checkout need not be a primary. The command's own `-c` never decides it.
# LOOKUP BUDGET (2026-11-12; last pass 4 F1). Every process the judgement starts — a set's lookup and its
# config read, the MISSING DIRECTORY step's _hp_eff_dir and realpath, _hp_dir_state's lookups and link
# realpaths — counts against TE_FORK_CAP in one hook run (_te_spend, never inside $( ), whose counts
# are lost), apart from RT_RP_FORK_CAP; past it the state cannot be told (2: refused at once). Facts
# are looked up once per hook run: a set's answer from a replay (TE_MEMO) and the missing directory a
# replay names (TE_EFF), both read from the filesystem, which this hook never changes. A call's
# answer is reused only at the same state of the link table (TE_TOP, keyed as HP_DS_TOP is: an `ln`
# between two judgements changes what a missing directory resolves to). Every key part is length-prefixed
# (`<length>:<text>`): a separator alone is ambiguous, since a word can hold any byte, and `-C $'A-CB'`
# reused the answer for `-C A -C B` (the fifth last pass's F1). Unbounded, 650 `git;` under one
# override made a lookup each (2.9 s of CPU against base's 0.4 s), and 50 GIT_DIR= with 50
# GIT_COMMON_DIR= made 2,601 for one git command; under a 30% CPU quota both met the deadline. 60-day
# corpus: at most 10 processes in one call.
TE_FORK_CAP=64 TE_FORKS=0
declare -A TE_MEMO=() TE_EFF=() TE_TOP=()
_te_spend() {  # _te_spend <n> — count <n> more processes; 1 (none counted) when they pass TE_FORK_CAP
  (( TE_FORKS + $1 <= TE_FORK_CAP )) || return 1
  TE_FORKS=$((TE_FORKS + $1))
}
_target_enrolled() {
  local run_cwd="$1" a key; shift
  # A directory the core.hooksPath rule may resolve (PATH HINTS) carries its path after HINT_SEP.
  [[ "$run_cwd" == "$UNKNOWN_DIR$HINT_SEP"* ]] && run_cwd="${run_cwd#"$UNKNOWN_DIR$HINT_SEP"}"
  key="${#RETARGETS[@]}|$RT_ANY|${#run_cwd}:$run_cwd"
  for a in "$@"; do key+="|${#a}:$a"; done
  if [[ -z "${TE_TOP[$key]+x}" ]]; then
    _target_enrolled_do "$run_cwd" "$@"; TE_TOP[$key]=$?
  fi
  return "${TE_TOP[$key]}"
}
_target_enrolled_do() {
  local run_cwd="$1"; shift
  _replay_args "$run_cwd" "$@" || return 2
  local -a rp=("${REPLAY[@]}") ev=()
  _env_sets || return 2
  local set common r a rk="" k eff raw
  for a in "${rp[@]}"; do rk+="${#a}:$a|"; done
  for set in "" "${ENV_SETS[@]}"; do
    k="$rk|${#set}:$set"
    if [[ -z "${TE_MEMO[$k]+x}" ]]; then
      _te_spend 1 || return 2
      ev=()
      [[ -n "$set" ]] && IFS=$'\x1f' read -ra ev <<<"$set"
      if common=$(env "${ev[@]}" git "${rp[@]}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
        r=1
        if [[ -n "$common" && -f "$common/config" ]]; then
          _te_spend 1 || return 2
          _hp_common_enrolled "$common" && r=0
        fi
        TE_MEMO[$k]=$r
      else
        TE_MEMO[$k]=F
      fi
    fi
    [[ "${TE_MEMO[$k]}" == 0 ]] && return 0
    [[ "${TE_MEMO[$k]}" == 1 ]] && continue
    # A GIT_DIR / GIT_COMMON_DIR value names the repo whatever the directory: as before.
    [[ -z "$set" ]] || continue
    # Only a MISSING directory is judged further: one that exists and still fails the lookup (git
    # refuses the invocation itself, e.g. the attached -ccore.hooksPath= form) runs nothing (RH31).
    if [[ -z "${TE_EFF[$rk]+x}" ]]; then
      _te_spend 2 || return 2
      TE_EFF[$rk]=""
      if raw=$(HP_EFF_RAW=1 _hp_eff_dir "${rp[@]}") && [[ ! -d "$raw" ]]; then
        TE_EFF[$rk]=$(realpath -m -- "$raw")
      fi
    fi
    eff="${TE_EFF[$rk]}"
    [[ -n "$eff" ]] || continue
    _hp_dir_state "$eff" 0; r=$?
    [[ $r -eq 1 ]] || return "$r"
  done
  return 1
}

_hp_common_enrolled() {
  [[ -n "$1" && -f "$1/config" ]] || return 1
  [[ "$(git config --file "$1/config" --bool --get reftxn.enrolled 2>/dev/null)" == true ]]
}

# _hp_eff_dir <replay-args…> — the directory the replayed `-C` chain names (absolute, symlinks in
# its existing part followed before any `..` after them: realpath -m; as written under
# HP_EFF_RAW), or 1 when the replay sets
# --git-dir / --work-tree (they, not the directory, name the repo) or names no absolute start.
_hp_eff_dir() {
  local d="" k=0 v
  local -a a=("$@")
  while [[ $k -lt ${#a[@]} ]]; do
    case "${a[$k]}" in
      -C) v="${a[$((k + 1))]:-}"
          if [[ "$v" == /* ]]; then d="$v"; elif [[ -n "$v" ]]; then d="$d/$v"; fi
          k=$((k + 2)); continue ;;
      --git-dir|--work-tree|--git-dir=*|--work-tree=*) return 1 ;;
      -c|--namespace|--super-prefix) k=$((k + 2)); continue ;;
    esac
    k=$((k + 1))
  done
  [[ "$d" == /* ]] || return 1
  # HP_EFF_RAW: the path as written (whether git can chdir there NOW is the question asked of it).
  if [[ -n "${HP_EFF_RAW:-}" ]]; then printf '%s' "$d"; else realpath -m -- "$d"; fi
}

# _hp_dir_state <abs-dir> <depth> — 0 enrolled, 1 not, 2 cannot be told, for the repo git reaches
# from <abs-dir> (MISSING DIRECTORY): an existing dir is looked up as it stands; a missing one that
# an earlier `ln`, `git worktree add` or `.git` copy in this command lands at or under takes the
# state of EVERY such source (0 when any is enrolled, else 2 when any cannot be told, else 1): the
# command may make several of them, in any order bash runs them (a dead branch, a reading, a join),
# so none can be taken as the one that landed (until 2026-11-11 the first in the string was taken
# alone). Nor can any be taken as made at all: each may sit in a branch bash skips, and a later
# `mkdir` then makes the path where it stands, so the nearest existing parent is judged too (stated
# over-refusal: a certain `ln -s /tmp <enrolled>/L` keeps <enrolled> as a candidate). Any other missing
# one is judged by its nearest existing parent alone — a fresh mktemp dir (FRESH) by the directory it
# is made in. Past HP_DS_CAP lookups in one judgement the state cannot be told; each directory is looked
# up once per hook run (HP_DS_MEMO: a 256-link string forked a git per link and met the deadline), each
# link's resolved path once (HP_RP_MEMO), and each top-level answer once per state of the link table
# (HP_DS_TOP, keyed by its length: entries are only ever appended; 60 links judged by 60 git commands met it).
HP_DS_CAP=64
# A link's source is resolved once (HP_RS_MEMO); where it does not exist, the rest of the path is folded
# lexically (realpath -m resolves nothing past a missing component), so no fork per judged sub-path. Past
# HP_RP_FORK_CAP forks for paths under existing sources in one hook run, a link's state cannot be told
# (review 4: 60 links judged at 60 sub-paths met the deadline). Every entry scanned in one hook run counts
# against HP_DS_SCAN_CAP; past it, cannot be told: refused at once, not at the deadline, whose host-stall
# reading allows (review 5).
HP_RP_FORK_CAP=128 HP_RP_FORKS=0 HP_DS_SCAN_CAP=20000 HP_DS_SCANS=0
declare -A HP_DS_MEMO=() HP_RP_MEMO=() HP_DS_TOP=() HP_RS_MEMO=()
_hp_lookup() {  # _hp_lookup <existing dir> — 0 when the repo git reaches from it is enrolled, else 1; 2 past the LOOKUP BUDGET
  local common
  if [[ -z "${HP_DS_MEMO[$1]+x}" ]]; then
    _te_spend 2 || return 2
    HP_DS_MEMO[$1]=1
    if common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && _hp_common_enrolled "$common"; then
      HP_DS_MEMO[$1]=0
    fi
  fi
  return "${HP_DS_MEMO[$1]}"
}
_hp_dir_state() {
  local dir="$1" depth="$2" r
  if [[ "$depth" -eq 0 ]]; then
    local key="${#RETARGETS[@]}|$RT_ANY|$dir"
    if [[ -z "${HP_DS_TOP[$key]+x}" ]]; then
      _hp_dir_state_at "$dir" 0; HP_DS_TOP[$key]=$?
    fi
    return "${HP_DS_TOP[$key]}"
  fi
  _hp_dir_state_at "$dir" "$depth"
}
_hp_dir_state_at() {
  local dir="$1" depth="$2" e dest src any=0 r st=1 rp
  [[ "$depth" -eq 0 ]] && HP_DS_N=0
  HP_DS_N=$((HP_DS_N + 1))
  (( HP_DS_N > HP_DS_CAP )) && return 2
  if [[ -d "$dir" ]]; then _hp_lookup "$dir"; return $?; fi
  [[ $RT_ANY -eq 1 ]] && return 2
  HP_DS_SCANS=$((HP_DS_SCANS + ${#RETARGETS[@]}))
  (( HP_DS_SCANS > HP_DS_SCAN_CAP )) && return 2
  for e in "${RETARGETS[@]}"; do
    dest="${e%%$'\x1f'*}" src="${e#*$'\x1f'}"
    [[ "$dir" == "$dest" || "$dir" == "$dest/"* ]] || continue
    any=1
    if [[ -z "$src" || $depth -ge 4 ]]; then st=2; continue; fi
    rp="$src${dir#"$dest"}"
    if [[ -z "${HP_RP_MEMO[$rp]+x}" ]]; then
      if [[ -z "${HP_RS_MEMO[$src]+x}" ]]; then
        _te_spend 1 || { st=2; continue; }
        HP_RS_MEMO[$src]=$(realpath -m -- "$src")
      fi
      if [[ "$rp" == "$src" ]]; then HP_RP_MEMO[$rp]="${HP_RS_MEMO[$src]}"
      elif [[ ! -e "${HP_RS_MEMO[$src]}" ]]; then _lexnorm "${HP_RS_MEMO[$src]}${dir#"$dest"}"; HP_RP_MEMO[$rp]="$LEXNORM"
      elif (( HP_RP_FORKS >= HP_RP_FORK_CAP )) || ! _te_spend 1; then st=2; continue
      else HP_RP_FORKS=$((HP_RP_FORKS + 1)); HP_RP_MEMO[$rp]=$(realpath -m -- "$rp")
      fi
    fi
    _hp_dir_state "${HP_RP_MEMO[$rp]}" $((depth + 1)); r=$?
    [[ $r -eq 0 ]] && return 0
    [[ $r -eq 2 ]] && st=2
  done
  while [[ "$dir" != / && ! -d "$dir" ]]; do dir="${dir%/*}"; [[ -n "$dir" ]] || dir=/; done
  # Three-valued: a 2 (the LOOKUP BUDGET spent) is not a 1.
  _hp_lookup "$dir"; r=$?
  [[ $r -eq 1 ]] && return "$st"
  return "$r"
}

# _hp_judge <gate-cwd> — the LAYER-1 PER-COMMAND OVERRIDE state over every candidate the hinted
# `-C` words of global_prefix give (HP_HINT_AT / HP_HINT_VALS): 0 if any is enrolled, else 2 if
# any cannot be told, else 1. More than 8 candidate prefixes cannot be told.
_hp_judge() {
  local gate="$1" k j v r any2=0
  local -a variants=("") next=() cand=()
  local -a gp=("${global_prefix[@]}")
  for ((k = 0; k < ${#gp[@]}; k++)); do
    cand=("${gp[$k]}")
    for ((j = 0; j < ${#HP_HINT_AT[@]}; j++)); do
      if [[ "${HP_HINT_AT[$j]}" == "$k" ]]; then
        IFS="$RS" read -ra cand <<<"${HP_HINT_VALS[$j]}"
      fi
    done
    next=()
    for v in "${variants[@]}"; do
      for j in "${cand[@]}"; do next+=("$v$j"$'\x1f'); done
    done
    [[ ${#next[@]} -le 8 ]] || return 2
    variants=("${next[@]}")
  done
  local -a pre=()
  for v in "${variants[@]}"; do
    pre=()
    [[ -n "$v" ]] && mapfile -d $'\x1f' -t pre <<<"${v%$'\x1f'}"$'\x1f'
    [[ ${#pre[@]} -gt 0 && "${pre[-1]}" == $'\n' ]] && unset 'pre[-1]'
    _target_enrolled "$gate" "${pre[@]}"; r=$?
    [[ $r -eq 0 ]] && return 0
    [[ $r -eq 2 ]] && any2=1
  done
  [[ $any2 -eq 1 ]] && return 2
  return 1
}

# _rt_rp <path> — RTP: realpath -m of <path>, once per path per hook run (RT_RP_MEMO); 1 past
# RT_RP_FORK_CAP forks in one hook run, and the caller reads that as cannot be told (RT_ANY or an
# empty source: refused at judgement). Joined-back cwd candidates times ln operands made hundreds of
# forks, which met the deadline under load, and its host-stall reading allows (review 6).
RT_RP_FORK_CAP=48 RT_RP_FORKS=0
declare -A RT_RP_MEMO=()
_rt_rp() {
  if [[ -z "${RT_RP_MEMO[$1]+x}" ]]; then
    (( RT_RP_FORKS >= RT_RP_FORK_CAP )) && return 1
    RT_RP_FORKS=$((RT_RP_FORKS + 1))
    RT_RP_MEMO[$1]=$(realpath -m -- "$1")
  fi
  RTP="${RT_RP_MEMO[$1]}"
}

# _rt_abs <scope-cwd> <path> — RTA: <path> as an absolute, normalised path from a scope cwd
# entry ("" = the session cwd, absolute, or hinted), or 1 when the cwd cannot be told (or the
# fork budget is spent: _rt_rp).
_rt_abs() {
  local c="$1" p="$2"
  if [[ "$p" != /* ]]; then
    if [[ "$c" == "$UNKNOWN_DIR$HINT_SEP"* ]]; then p="${c#"$UNKNOWN_DIR$HINT_SEP"}/$p"
    elif [[ "$c" == "$UNKNOWN_DIR"* ]]; then return 1
    else p="${c:-$HOOK_CWD}/$p"
    fi
  fi
  _rt_rp "$p" || return 1
  RTA="$RTP"
}

# _rt_files <scope> <word…> — MISSING DIRECTORY for `ln` (each link path takes its target's
# state) and for a cp / mv / rsync naming a `.git` (its destination cannot be told). A word
# completed at run time where a link or destination goes, or a cwd that cannot be told, sets
# RT_ANY. Option values: -t DIR / --target-directory=DIR, -S / --suffix SUFF.
_rt_files() {
  local sc="$1"; shift
  local -a w=("$@") ops=() cw=() links=()
  local head="${w[0]}" k t tdir="" sym=0 gitcopy=0 end=0 c src l tgt rest
  for ((k = 1; k < ${#w[@]}; k++)); do
    t="${w[$k]}"
    if [[ $end -eq 0 && "$t" == -?* ]]; then
      case "$t" in
        --) end=1 ;;
        --target-directory=*) tdir="$k=${t#*=}" ;;
        -t) k=$((k + 1)); tdir="$k=${w[$k]:-}" ;;
        -S|--suffix) k=$((k + 1)) ;;
        --symbolic) sym=1 ;;
        --*) ;;
        *) [[ "$head" == ln && "$t" == *s* ]] && sym=1 ;;
      esac
      continue
    fi
    ops+=("$k")
    [[ "$t" =~ (^|/)\.git/?$ ]] && gitcopy=1
  done
  [[ "$head" == ln || $gitcopy -eq 1 ]] || return 0
  [[ ${#ops[@]} -gt 0 ]] || return 0
  # A scope (or an ancestor) marked JOIN_OVER (_join_over) has given up directories it may be in (a cd there is not
  # read, a join into it is skipped), so where its links land cannot be told (review 10; an absolute destination too:
  # stated).
  if [[ ${#JOIN_OVER[@]} -gt 0 ]] && _join_over "$sc"; then RT_ANY=1; return 0; fi
  # Destination (index=path): -t DIR, else the last operand (ln with one operand: ./basename).
  local didx dpath
  if [[ -n "$tdir" ]]; then didx="${tdir%%=*}" dpath="${tdir#*=}"
  elif [[ "$head" == ln && ${#ops[@]} -eq 1 ]]; then didx="" dpath="."
  else didx="${ops[-1]}" dpath="${w[$didx]}"; unset 'ops[-1]'
  fi
  [[ -n "$didx" && "$SEG_UNKNOWN" == *",$didx,"* ]] && { RT_ANY=1; return 0; }
  scope_cwds_var "$sc"
  rest="$SCOPE_OUT"
  while [[ -n "$rest" ]]; do cw+=("${rest%%"$RS"*}"); [[ "$rest" == *"$RS"* ]] && rest="${rest#*"$RS"}" || rest=""; done
  for c in "${cw[@]}"; do
    [[ "$c" == $'\n' ]] && continue
    _rt_abs "$c" "$dpath" || { RT_ANY=1; return 0; }
    local d="$RTA"
    # A copied `.git` makes the directory holding it a repo nothing here can read.
    if [[ $gitcopy -eq 1 && "$head" != ln ]]; then RETARGETS+=("${d%/.git}"$'\x1f'); continue; fi
    for k in "${ops[@]}"; do
      src="${w[$k]}"
      links=("$d/${src##*/}")
      [[ -z "$tdir" && "$dpath" != . ]] && links+=("$d")
      if [[ "$SEG_UNKNOWN" == *",$k,"* ]]; then tgt=""
      elif [[ $sym -eq 1 ]]; then
        if [[ "$src" == /* ]]; then tgt="$src"; else tgt="${d%/*}/$src"; fi
        _rt_rp "$tgt" && tgt="$RTP" || tgt=""
      else
        _rt_abs "$c" "$src" && tgt="$RTA" || tgt=""
      fi
      for l in "${links[@]}"; do
        # A symlink's relative target is relative to the directory the link sits in.
        if [[ $sym -eq 1 && "$src" != /* && -n "$tgt" ]]; then _rt_rp "${l%/*}/$src" && tgt="$RTP" || tgt=""; fi
        RETARGETS+=("$l"$'\x1f'"$tgt")
      done
    done
  done
  return 0
}

# _rt_worktree <gate-cwd> <index after the subcommand> — MISSING DIRECTORY for `git worktree add
# <path>` (inspect_segment's tokens / global_prefix): <path> takes the state of the repo this
# invocation reaches. Value options: -b / -B / --reason.
_rt_worktree() {
  local gate="$1" j="$2" t path="" pidx="" src=""
  [[ "${tokens[$j]:-}" == add ]] || return 0
  for ((j = j + 1; j < ${#tokens[@]}; j++)); do
    t="${tokens[$j]}"
    case "$t" in
      --) j=$((j + 1)); pidx=$j; break ;;
      -b|-B|--reason) j=$((j + 1)) ;;
      -?*) ;;
      *) pidx=$j; break ;;
    esac
  done
  [[ -n "$pidx" && $pidx -lt ${#tokens[@]} ]] || return 0
  path="${tokens[$pidx]}"
  if _unreadable_word "$pidx"; then
    # A run-time path the extractor names (PATH HINTS), one candidate only; else unknown.
    _hint_paths "$pidx" && [[ ${#HINT_PATHS[@]} -eq 1 ]] || { RT_ANY=1; return 0; }
    path="${HINT_PATHS[0]}"
  fi
  [[ "$gate" == "$UNKNOWN_DIR$HINT_SEP"* ]] && gate="${gate#"$UNKNOWN_DIR$HINT_SEP"}"
  if [[ ${#HP_HINT_AT[@]} -eq 0 ]] && _replay_args "$gate" "${global_prefix[@]}"; then
    src=$(_hp_eff_dir "${REPLAY[@]}") || src=""
  fi
  if [[ "$path" != /* ]]; then
    [[ -n "$src" ]] || { RT_ANY=1; return 0; }
    path="$src/$path"
  fi
  RETARGETS+=("$(realpath -m -- "$path")"$'\x1f'"$src")
}

# _hint_env <NAME> — HV: every value the Bash tool's shell can hold for NAME (PATH HINTS, the
# launcher contract): CLAUDE_JOB_DIR is never rewritten for the shell, so the guard's own value;
# TMPDIR is the guard's own, or in a sandboxed session a directory CC derives from
# CLAUDE_CODE_TMPDIR when that is set. Returns 1 when the guard's value is unset or not absolute
# (an unset TMPDIR becomes a CC backstop the guard cannot compute).
_hint_env() {
  local v
  HV=()
  case "$1" in
    CLAUDE_JOB_DIR) v="${CLAUDE_JOB_DIR:-}"; [[ "$v" == /* ]] || return 1; HV=("$v") ;;
    TMPDIR)
      v="${TMPDIR:-}"; [[ "$v" == /* ]] || return 1; HV=("${v%/}")
      v="${CLAUDE_CODE_TMPDIR:-}"
      [[ "$v" == /* && "${v%/}" != "${HV[0]}" ]] && HV+=("${v%/}")
      ;;
    *) return 1 ;;
  esac
  return 0
}

# _hint_expr <env> <text> <u> — EXP: the values of one hint expression, or 1. An unquoted (`u`)
# value holding whitespace or a glob character would be split or globbed: cannot be told.
_hint_expr() {
  local env="$1" text="$2" u="$3" v
  EXP=()
  if [[ -n "$env" ]]; then
    _hint_env "$env" || return 1
    for v in "${HV[@]}"; do EXP+=("$v$text"); done
  else
    EXP=("$text")
  fi
  if [[ "$u" == true ]]; then
    for v in "${EXP[@]}"; do [[ "$v" == *[[:space:]*?[]* ]] && return 1; done
  fi
  return 0
}

# _hint_paths <index> — HINT_PATHS: the candidate directories word <index> names (the extractor's
# PATH HINTS descriptor, re-checked here), each absolute or relative to the shell's cwd; 1 when the
# word has none or a value it reads is not known here.
HINT_PATHS=()
_hint_paths() {
  HINT_PATHS=()
  [[ -n "$SEG_HINT" ]] || return 1
  local -a f=()
  mapfile -d '' -t f < <(jq -Rj --argjson i "$1" '
    @base64d | fromjson | map(select(.i == $i)) | first // empty |
    [ (.env // ""), (.text // ""), (.u // false | tostring),
      (if .mk == null then "" elif .mk.dir != null then "dir" else "dest" end),
      (.mk.dir.env // .mk.d.env // ""), (.mk.dir.text // .mk.d.text // ""),
      (.mk.dir.u // .mk.d.u // false | tostring), (if .mk.d == null then "0" else "1" end),
      (.mk.t // false | tostring), (.mk.sub // ""), (.sfx // ""),
      (if has("ifs") | not then "none" elif .ifs == null then "unknown" else "list" end) ]
      + (.ifs // []) | map(. + "\u0000") | add' <<<"$SEG_HINT" 2>/dev/null)
  [[ ${#f[@]} -ge 12 ]] || return 1
  local env="${f[0]}" text="${f[1]}" u="${f[2]}" mk="${f[3]}" b c e ifs
  local -a bases=()
  # PUSH HINTS: under a same-string IFS assignment an unquoted word can split into more words (a
  # second -C): cannot be told when its expansion holds an IFS character, the IFS is not a literal,
  # or the value is a mktemp name.
  if [[ "$u" == true && "${f[11]}" != none ]]; then
    [[ "${f[11]}" == list && -z "$mk" ]] || return 1
  fi
  if [[ -z "$mk" ]]; then
    _hint_expr "$env" "$text" "$u" || return 1
    if [[ "$u" == true && "${f[11]}" == list ]]; then
      for e in "${EXP[@]}"; do
        e="${e%"${f[10]}"}"
        for ifs in "${f[@]:12}"; do
          for ((c = 0; c < ${#ifs}; c++)); do [[ "$e" == *"${ifs:c:1}"* ]] && return 1; done
        done
      done
    fi
    HINT_PATHS=("${EXP[@]}")
    return 0
  fi
  if [[ "$mk" == dir ]]; then
    _hint_expr "${f[4]}" "${f[5]}" "${f[6]}" || return 1
    bases=("${EXP[@]}")
  else
    if [[ "${f[8]}" == true ]] && _hint_env TMPDIR; then bases=("${HV[@]}")
    elif [[ "${f[7]}" == 1 && ( -n "${f[4]}" || -n "${f[5]}" ) ]]; then
      _hint_expr "${f[4]}" "${f[5]}" "${f[6]}" || return 1
      bases=("${EXP[@]}")
    elif _hint_env TMPDIR; then bases=("${HV[@]}")
    else return 1
    fi
  fi
  for b in "${bases[@]}"; do
    [[ -n "${f[9]}" && "$mk" == dest ]] && b="$b/${f[9]}"
    b="${b:-/}"
    [[ "$u" == true && "$b$text" == *[[:space:]*?[]* ]] && return 1
    HINT_PATHS+=("${b%/}/$FRESH$text")
  done
  return 0
}

# _unreadable_word <index> — word <index> is completed at run time (the extractor's SEG_UNKNOWN,
# plain or WRITTEN), or on the legacy splitter carries a `$` / backtick.
_unreadable_word() {
  [[ -n "$SEG_UNKNOWN" && ( "$SEG_UNKNOWN" == *",$1,"* || "$SEG_UNKNOWN" == *",~$1,"* ) ]] && return 0
  [[ "${tokens[$1]:-}" == *[\$\`]* ]]
}

# _tm_word_kind <word> — what a bare checkout/switch/reset operand names in the effective repo
# (REPLAY must be set): TM_KIND = branch (TM_NAME = the local branch) | head | commit | path |
# unknown. Order follows git: a local branch wins over a commit-ish, a commit-ish over a path.
# `-` and `@{-N}` resolve through checkout history. A name that is only a remote-tracking branch
# is `unknown` (git would create a local branch and switch to it), as is a word naming nothing
# yet (a branch an earlier command in the same line may create).
TM_KIND=""; TM_NAME=""
_tm_word_kind() {
  local x="$1" sym
  TM_KIND=unknown; TM_NAME=""
  case "$x" in
    HEAD|@) TM_KIND=head; return 0 ;;
    -|@\{-*\})
      [[ "$x" == - ]] && x='@{-1}'
      sym=$(git "${REPLAY[@]}" rev-parse --symbolic-full-name "$x" 2>/dev/null) || sym=""
      if [[ "$sym" == refs/heads/* ]]; then TM_KIND=branch; TM_NAME="${sym#refs/heads/}"; return 0; fi
      git "${REPLAY[@]}" rev-parse --verify -q "$x^{commit}" >/dev/null 2>&1 && TM_KIND=commit
      return 0 ;;
  esac
  if [[ "$x" != refs/* ]] && git "${REPLAY[@]}" show-ref --verify -q "refs/heads/$x" 2>/dev/null; then
    TM_KIND=branch; TM_NAME="$x"; return 0
  fi
  if git "${REPLAY[@]}" rev-parse --verify -q "$x^{commit}" >/dev/null 2>&1; then TM_KIND=commit; return 0; fi
  git "${REPLAY[@]}" ls-files --error-unmatch -- "$x" >/dev/null 2>&1 && TM_KIND=path
  return 0
}

TM_HINT="look with 'git show <rev>:<path>' / 'git log'; restore one path with 'git checkout <rev> -- <path>'; work on another commit in a lane: 'git worktree add -b <branch> <dir> <rev>'"

# _tm_judge <sub> <first-arg-index> — return 1 (BLOCK_REASON set) when this checkout/switch/reset
# moves the whole tree off the current branch's commit in a shared main checkout. Called by the
# three arms after their own create / --hard checks have passed.
_tm_judge() {
  local sub="$1" j="$2" t
  local opts_end=0 ddash=0 detach=0 force=0 pathmode=0
  local -a pos=() posi=() paths=() pathi=()
  while [[ $j -lt ${#tokens[@]} ]]; do
    t="${tokens[$j]}"
    if [[ $ddash -eq 1 ]]; then paths+=("$t"); pathi+=("$j"); j=$((j + 1)); continue; fi
    if [[ $opts_end -eq 0 ]]; then
      case "$t" in
        --) ddash=1; j=$((j + 1)); continue ;;
        --end-of-options) opts_end=1; j=$((j + 1)); continue ;;   # ends options; NOT a path separator
        --detach) detach=1 ;;
        --force|--discard-changes) force=1 ;;
        --patch|--pathspec-from-file=*) pathmode=1 ;;
        --pathspec-from-file) pathmode=1; j=$((j + 1)) ;;
        --*) ;;
        -[!-]*)
          [[ "$t" == *f* ]] && force=1
          [[ "$t" == *p* ]] && pathmode=1
          [[ "$sub" == switch && "$t" == *d* ]] && detach=1 ;;
        *) pos+=("$t"); posi+=("$j") ;;
      esac
    else
      pos+=("$t"); posi+=("$j")
    fi
    j=$((j + 1))
  done
  # switch has no path form: every operand, before or after `--`, is a branch.
  if [[ "$sub" == switch ]]; then pos+=("${paths[@]}"); posi+=("${pathi[@]}"); paths=(); ddash=0; fi

  # Path forms never move HEAD or the rest of the tree.
  [[ $pathmode -eq 1 || ${#paths[@]} -gt 0 ]] && return 0
  [[ "$sub" != switch && $ddash -eq 0 && ${#pos[@]} -ge 2 ]] && return 0   # `<rev> <path>…`

  _shared_tree_primary "$gate_cwd" "${global_prefix[@]}" || return 0
  _replay_args "$gate_cwd" "${global_prefix[@]}" || return 0

  local what="$sub" cur
  if [[ $detach -eq 1 ]]; then
    BLOCK_REASON="whole-tree move '$sub --detach' in a shared main checkout (git rewrites the index and files before the ref update; a refused move leaves them as a staged revert of HEAD) — $TM_HINT"
    return 1
  fi
  if [[ ${#pos[@]} -eq 0 ]]; then
    [[ $force -eq 1 && "$sub" != reset ]] || return 0              # bare reset / checkout: HEAD
    BLOCK_REASON="forced whole-tree '$sub' in a shared main checkout (it discards every staged and unstaged change, a peer's included) — $TM_HINT"
    return 1
  fi
  local x="${pos[0]}"
  if _unreadable_word "${posi[0]}"; then
    BLOCK_REASON="'$sub' target '$x' is completed at run time, so this hook cannot tell a path from a commit or branch in a shared main checkout — write the commit or branch literally, or put paths after '--'"
    return 1
  fi
  _tm_word_kind "$x"
  cur=$(git "${REPLAY[@]}" symbolic-ref -q --short HEAD 2>/dev/null) || cur=""
  case "$sub:$TM_KIND" in
    reset:head) return 0 ;;
    reset:branch|reset:commit)
      local tc hc
      tc=$(git "${REPLAY[@]}" rev-parse --verify -q "$x^{commit}" 2>/dev/null) || tc=""
      hc=$(git "${REPLAY[@]}" rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null) || hc=""
      [[ -n "$tc" && "$tc" == "$hc" ]] && return 0
      what="reset to '$x'" ;;
    reset:path) [[ $ddash -eq 0 ]] && return 0; what="reset to '$x'" ;;
    checkout:head|switch:head)
      [[ $force -eq 0 ]] && return 0; what="forced $sub of the current branch" ;;
    checkout:branch|switch:branch)
      if [[ "$TM_NAME" == "$cur" || "$TM_NAME" == main ]]; then
        [[ $force -eq 0 ]] && return 0
        what="forced $sub of '$TM_NAME'"
      else
        what="$sub to branch '$TM_NAME' (the current branch is '${cur:-detached}')"
      fi ;;
    checkout:path) [[ $ddash -eq 0 ]] && return 0; what="checkout of '$x'" ;;
    *:commit) what="$sub to commit '$x' (a detached HEAD)" ;;
    *) what="$sub to '$x', which names no local branch, commit or tracked path here (git may create a branch from a remote, or one made earlier in this command)" ;;
  esac
  BLOCK_REASON="whole-tree move: $what in a shared main checkout (git rewrites the index and files before the ref update; a refused move leaves them as a staged revert of HEAD) — $TM_HINT"
  return 1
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
  local -a global_prefix=() cfg_env=()
  # A -C / --git-dir value completed at run time: the repo this invocation reaches is unknown
  # (the LAYER-1 PER-COMMAND OVERRIDE refuses on it; replay would read the word as written) —
  # unless it is a `-C` word whose directory the extractor's PATH HINTS name: then the rule judges
  # each candidate (HP_HINT_AT: its index in global_prefix, HP_HINT_VALS: the candidates, RS-joined).
  local gp_dir_unknown=0 hpv
  HP_HINT_AT=() HP_HINT_VALS=()
  while [[ $i -lt ${#tokens[@]} ]]; do
    local t="${tokens[$i]}"
    case "$t" in
      # arg-takers (consume next token) — RETAIN both the flag and its arg
      -C|--git-dir|--work-tree|--namespace|--super-prefix)
        if [[ "$t" == -C || "$t" == --git-dir ]] && _unreadable_word $((i + 1)); then
          if [[ "$t" == -C ]] && _hint_paths $((i + 1)); then
            printf -v hpv "%s$RS" "${HINT_PATHS[@]}"
            HP_HINT_AT+=($((${#global_prefix[@]} + 1))) HP_HINT_VALS+=("${hpv%"$RS"}")
          else
            gp_dir_unknown=1
          fi
        fi
        global_prefix+=("$t" "$(_expand_home "${tokens[$((i + 1))]:-}")")
        i=$((i + 2)); continue ;;
      # -c standalone — consumes next (the k=v pair). NOT gitdir-affecting, but
      # retain it so the replay is byte-faithful.
      -c)
        global_prefix+=("$t" "${tokens[$((i + 1))]:-}")
        i=$((i + 2)); continue ;;
      # =-form globals (self-contained, single token)
      --git-dir=*|--work-tree=*)
        [[ "$t" == --git-dir=* ]] && _unreadable_word "$i" && gp_dir_unknown=1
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
      # Value-taking globals that move no gitdir: consumed, not retained (git.c
      # handle_options, 2.54). Until 2026-10-11 they were skipped as one word, so
      # `git --attr-source HEAD reset --hard` read `HEAD` as the subcommand. --config-env
      # <key>=<env-var> is kept aside for the alias step (GIT ALIASES).
      --config-env)
        cfg_env+=("${tokens[$((i + 1))]:-}")
        i=$((i + 2)); continue ;;
      --config-env=*)
        cfg_env+=("${t#--config-env=}")
        i=$((i + 1)); continue ;;
      --attr-source|--shallow-file)
        i=$((i + 2)); continue ;;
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

  # ── RECOVERY NET: a per-command core.fsmonitor turns the snapshot trigger off for this git run,
  # whatever the subcommand (an alias body's own globals arrive here too, through _judge_body).
  if _cfg_override core.fsmonitor "" "$CMD_ENV_FSMON"; then
    BLOCK_REASON="per-command override of core.fsmonitor ($CFG_HOW) — a recovery-net bypass: core.fsmonitor is the trigger that snapshots uncommitted work into refs/wip before a destructive git command, and this switches it off for the command; run it without the override ($RN_HINT)"
    return 1
  fi

  local sub_i=$i
  local subcommand="${tokens[$i]:-}"
  i=$((i + 1))

  # The directory the primary-gated arms (clean, checkout, switch, add) judge. A command word
  # completed at run time can hide its own globals (`G="git -C $R"; $G add -A`), so its
  # directory is UNKNOWN_DIR, exactly as an unknown cd target's is (R1(iii)): not judged unless
  # an absolute -C in the visible words re-anchors it. So can an unknown wrapper (`env -C`).
  # reset and push do not read it.
  local gate_cwd="$RUNNING_CWD"
  [[ "$HEAD_KIND" == "unknown" || "$HEAD_KIND" == "wrapped" ]] && gate_cwd="$UNKNOWN_DIR"

  # ── LAYER-1 PER-COMMAND OVERRIDE: a per-command core.hooksPath replaces the fleet dispatcher
  # (the reference-transaction guard and the repo's commit gates) for this git run. Refused when
  # the repo it reaches is enrolled, or cannot be told; any value, any subcommand.
  if _cfg_override core.hookspath "" "$CMD_ENV_HOOKSPATH"; then
    _gd_mark  # OVERRIDE CUT MARK, before _hp_judge's lookups
    local hp_how="$CFG_HOW" hp_state=2
    # `clone` writes a new repo: the override reaches the clone, never the directory it runs in.
    if [[ "$subcommand" == clone && "$SEG_UNKNOWN" != *",$sub_i,"* ]]; then hp_state=1
    elif [[ $gp_dir_unknown -eq 0 ]]; then _hp_judge "$gate_cwd"; hp_state=$?; fi
    if [[ $hp_state -eq 0 ]]; then
      BLOCK_REASON="per-command override of core.hooksPath ($hp_how) in an enrolled repo — a Layer-1 per-command override: core.hooksPath names the fleet dispatcher that runs the reference-transaction guard and this repo's commit gates, and this replaces it for the command; run it without the override (to run a gate by hand: git hook run pre-commit)"
      return 1
    elif [[ $hp_state -eq 2 ]]; then
      BLOCK_REASON="per-command override of core.hooksPath ($hp_how) where the repo it reaches cannot be told (a directory or GIT_DIR completed at run time) — a Layer-1 per-command override if that repo is enrolled; name the repo as a literal path (git -C /abs/path …) so it can be judged, or run it without the override"
      return 1
    fi
  fi
  # MISSING DIRECTORY: a `git worktree add <path>` makes <path> a checkout of this invocation's
  # repo, so a LATER hooksPath override there is judged as that repo (RETARGETS).
  [[ $CMD_HP_ANY -eq 1 && "$subcommand" == worktree ]] && _rt_worktree "$gate_cwd" "$i"

  # ── GIT ALIASES: a subcommand that is not a builtin may be an alias; judge what it expands
  # to. No gated arm below names a non-builtin, so the literal word needs no dispatch. A
  # subcommand completed at run time stays a stated residual (UNKNOWN WORDS).
  if [[ -n "$subcommand" && "$GIT_BUILTINS" != *" $subcommand "* && "$SEG_UNKNOWN" != *",$sub_i,"* ]]; then
    local e
    # --config-env <alias key>=<VAR>: the body is VAR in git's environment, unseen here.
    for e in "${cfg_env[@]}"; do
      _alias_key "${e%%=*}" && _alias_matches "$subcommand" || continue
      BLOCK_REASON="git alias '$subcommand' takes its body from environment variable '${e#*=}' (--config-env), which this guard cannot read$ALIAS_REMEDY"
      return 1
    done
    # An alias key passed through the environment in this command line (GIT_CONFIG_COUNT /
    # KEY_n / VALUE_n, GIT_CONFIG_PARAMETERS) is invisible to the lookup below, which runs in
    # this hook's environment. Keyed on `alias.` in the text: the 60-day census found these
    # variables only in test fixtures (GIT_CONFIG_GLOBAL=/dev/null, grep.threads=1).
    if [[ $CMD_ENV_ALIAS -eq 1 ]]; then
      BLOCK_REASON="'$subcommand' is not a git builtin, and this command passes an alias through the environment (GIT_CONFIG_*), which this guard cannot read$ALIAS_REMEDY"
      return 1
    fi
    # Looked up from the shell's cwd even when the command word is completed at run time:
    # finding more aliases only judges more expansions, each still under gate_cwd.
    # GIT_DIR / GIT_COMMON_DIR set in this command line choose the repo whose config git
    # reads: each visible value is looked up too, after the plain lookup; a value this guard
    # cannot know fails closed (GIT ALIASES).
    # Not under a command word completed at run time: there word 1 is read as the subcommand
    # speculatively (`"$@" git clone …` reads `git`), and the census found only such reads.
    # Past a SCAN BOUND (3) under any command word: base read those values and looked each up.
    if [[ $CMD_SETS_GIT_DIR -eq 1 ]]; then
      local esr=0
      _env_sets || esr=$?
      if [[ $esr -eq 3 ]]; then
        BLOCK_REASON="'$subcommand' is not a git builtin, and this command sets GIT_DIR / GIT_COMMON_DIR in more text than this guard reads (a command over 64 KiB, more than 32 occurrences, a value over 1,024 characters, 4,096 characters of values or 32 sets), so it cannot tell which repo's alias runs$ALIAS_REMEDY"
        return 1
      elif [[ $esr -ne 0 && "$HEAD_KIND" != "unknown" ]]; then
        BLOCK_REASON="'$subcommand' is not a git builtin, and this command sets GIT_DIR / GIT_COMMON_DIR to a value this guard cannot read, so it cannot tell which repo's alias runs$ALIAS_REMEDY"
        return 1
      fi
    fi
    local -a env_sets=("" "${ENV_SETS[@]}")
    local es rc
    for es in "${env_sets[@]}"; do
      ALIAS_ENV=()
      [[ -n "$es" ]] && IFS=$'\x1f' read -ra ALIAS_ENV <<<"$es"
      if _alias_lookup "$subcommand" "$RUNNING_CWD" "${global_prefix[@]}"; then
        ALIAS_TRAIL+=("'$subcommand' = '$ALIAS_BODY'")
        _judge_body "$ALIAS_BODY" 1
        rc=$?
        ALIAS_ENV=()
        [[ $rc -eq 0 ]] || return 1
        unset 'ALIAS_TRAIL[-1]'
        # An inline definition wins whatever repo is read: no further lookup changes it.
        [[ "$ALIAS_FROM" == inline ]] && break
      fi
    done
    ALIAS_ENV=()
    return 0
  fi

  case "$subcommand" in
    push)
      # ── Walk push arguments for force-flags and +refspec ──────
      while [[ $i -lt ${#tokens[@]} ]]; do
        local t="${tokens[$i]}"
        # An option word completed at run time may be --force (UNKNOWN WORDS).
        if _unknown_option "$i" "$t"; then
          BLOCK_REASON="option word '$t...' is completed at run time (a \$( ) / backtick substitution or an unresolved variable), so it may be --force; write the flag literally (force-push: --force-with-lease)"
          return 1
        fi
        if _written_word "$i"; then
          BLOCK_REASON="argument '$t' reads a variable a read / printf -v / other runtime write may have set, so it may be --force; write the flag literally (force-push: --force-with-lease)"
          return 1
        fi
        # A word whose value the PATH HINTS descriptor knows is judged as bash will pass it (PUSH HINTS).
        _push_hint_judge "$i" "$t" || return 1
        _push_word "$t" || return 1
        i=$((i + 1))
      done
      return 0
      ;;

    reset)
      # ── RESET one-truth-table arm (D-06 fail-closed, block-ALL-redirected) ─
      # Walk args (stop flag-interpretation at `--`) for a whole-token --hard.
      local has_hard=0 seen_ddash=0 unknown_tok="" written_tok="" any_unknown=0 any_tok="" ddash_path=0
      local j=$i
      while [[ $j -lt ${#tokens[@]} ]]; do
        local t="${tokens[$j]}"
        # An option word completed at run time may be --hard (UNKNOWN WORDS); it is
        # consumed here, so it never counts as the `--` separator.
        if [[ $seen_ddash -eq 0 ]] && _unknown_option "$j" "$t"; then
          [[ -n "$unknown_tok" ]] || unknown_tok="$t"
          j=$((j + 1)); continue
        fi
        # A WRITTEN word may be --hard whatever its text; consumed the same way.
        if [[ $seen_ddash -eq 0 ]] && _written_word "$j"; then
          [[ -n "$written_tok" ]] || written_tok="$t"
          j=$((j + 1)); continue
        fi
        # Any other word completed at run time may be --hard too, empty text included (RESET:
        # EVERY UNKNOWN ARGUMENT); consumed the same way.
        if [[ $seen_ddash -eq 0 ]] && _unknown_word "$j"; then
          [[ $any_unknown -eq 1 ]] || { any_unknown=1; any_tok="$t"; }
          j=$((j + 1)); continue
        fi
        if [[ $seen_ddash -eq 0 && ( "$t" == "--" || "$t" == "--end-of-options" ) ]]; then
          seen_ddash=1; [[ "$t" == "--" ]] && seen_ddash=2; j=$((j + 1)); continue
        fi
        # A known, non-empty word after a literal `--` is a pathspec git keeps (RESET: EVERY UNKNOWN
        # ARGUMENT, path form). Not after `--end-of-options`: the next word there may be a revision.
        # Not a word holding a pattern character: under nullglob an unmatched glob is removed, and
        # `git reset --hard --` runs (close review 2026-11-01).
        if [[ $seen_ddash -eq 2 && -n "$t" && "$t" != *[\*\?\[\(]* ]] && ! _unknown_word "$j" && ! _written_word "$j"; then
          ddash_path=1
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
      if [[ $has_hard -eq 0 && -n "$written_tok" ]]; then
        BLOCK_REASON="reset argument '$written_tok' reads a variable a read / printf -v / other runtime write may have set, so it may be --hard; write the flag literally"
        return 1
      fi
      if [[ $has_hard -eq 0 && $any_unknown -eq 1 && $ddash_path -eq 0 ]]; then
        # In a shared main checkout the whole-tree move rule declines it first, with the hint that
        # works there (an --end-of-options revision is a whole-tree move too).
        _tm_judge reset "$i" || return 1
        # A `!` alias argument carries the alias runner's placeholder, and its reason keeps one line.
        any_tok="${any_tok//\$__dhx_alias_arg/}"
        any_tok="${any_tok//$'\n'/ }"
        [[ -n "$any_tok" ]] && any_tok="'$any_tok'" || any_tok="(a \$( ) / backtick substitution's output)"
        BLOCK_REASON="reset argument $any_tok is completed at run time, so it may be --hard; write the flag literally, put a path after -- (git reset HEAD -- \"\$FILE\"), or pass a revision computed at run time after --end-of-options: git reset --end-of-options \"\$REV\""
        return 1
      fi
      # Not --hard: a reset to anything but HEAD in a shared main checkout (WHOLE-TREE MOVES).
      [[ $has_hard -eq 1 ]] || { _tm_judge reset "$i"; return $?; }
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
      # --orphan[=foo]. A non-create checkout goes to _tm_judge (WHOLE-TREE
      # MOVES). Stop flag-interpretation at `--` (a `checkout -- -b` is a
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
      # Not a create: a whole-tree move in a shared main checkout (WHOLE-TREE MOVES).
      [[ $is_create -eq 1 ]] || { _tm_judge checkout "$i"; return $?; }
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
      # Not a create: a whole-tree move in a shared main checkout (WHOLE-TREE MOVES).
      [[ $is_create -eq 1 ]] || { _tm_judge switch "$i"; return $?; }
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

    config)
      # ── CONFIG arm — planting an alias (GIT ALIASES in the header) ──────────────
      # `git config [<file-option>] [--add|--replace-all] alias.<n> <body>` and `git config
      # set [<options>] alias.<n> <body>` block when <body> would block as the subcommand
      # line it becomes. Reading, listing, unsetting and --edit stay allowed. The new-syntax
      # subcommand is only ever the first word (`git config --local set …` sets a key "set").
      # RECOVERY NET (2026-10-20): a write or unset of core.fsmonitor in any scope, and of
      # core.hooksPath into worktree config (`--worktree`, or a `config.worktree` file), block
      # first; then unsets leave, as before.
      local j=$i ddash=0 unset=0 wt=0 file=""
      local -a pos=() pos_at=()
      case "${tokens[$j]:-}" in
        set) j=$((j + 1)) ;;
        unset) unset=1; j=$((j + 1)) ;;
        get|list|rename-section|remove-section|edit) return 0 ;;
      esac
      while [[ $j -lt ${#tokens[@]} ]]; do
        local t="${tokens[$j]}"
        if [[ $ddash -eq 1 || "$t" != -?* ]]; then
          pos+=("$t"); pos_at+=("$j"); j=$((j + 1)); continue
        fi
        case "$t" in
          --) ddash=1 ;;
          --worktree) wt=1 ;;
          -f|--file) file="${tokens[$((j + 1))]:-}"; j=$((j + 1)) ;;
          --file=*) file="${t#--file=}" ;;
          --blob|-t|--type|--default|--comment|--value|--url) j=$((j + 1)) ;;
          --get|--get-all|--get-regexp|--get-urlmatch|--get-color|--get-colorbool) return 0 ;;
          --unset|--unset-all) unset=1 ;;
          --rename-section|--remove-section|--list|--edit) return 0 ;;
          -f?*) file="${t#-f}" ;;
          --*|-t?*) ;;
          # A short cluster holding -l (list) or -e (edit) reads.
          *) [[ "$t" == *[le]* ]] && return 0 ;;
        esac
        j=$((j + 1))
      done
      # One key and no value reads (`git config core.fsmonitor`); a value or an unset writes.
      if [[ ${#pos[@]} -ge 2 || ( $unset -eq 1 && ${#pos[@]} -ge 1 ) ]]; then
        local lk="${pos[0],,}" verb="writing"
        [[ $unset -eq 1 ]] && verb="unsetting"
        if [[ "$lk" == core.fsmonitor ]]; then
          BLOCK_REASON="$verb core.fsmonitor with git config — a recovery-net bypass: core.fsmonitor is the trigger that snapshots uncommitted work into refs/wip before a destructive git command, and this turns it off or replaces it; leave it as the fleet installs it ($RN_HINT)"
          return 1
        fi
        if [[ "$lk" == core.hookspath ]] && [[ $wt -eq 1 || "${file##*/}" == config.worktree ]]; then
          BLOCK_REASON="$verb core.hooksPath in worktree config — a Layer-1 worktree override: with extensions.worktreeConfig, config.worktree is writable and beats the immutable .git/config, so this disables the fleet reference-transaction guard for the checkout; leave core.hooksPath as the fleet installs it ($RN_HINT)"
          return 1
        fi
      fi
      [[ $unset -eq 0 ]] || return 0
      [[ ${#pos[@]} -ge 2 ]] && _alias_key "${pos[0]}" || return 0
      # A body completed at run time is judged when the alias runs (stated residual).
      [[ "$SEG_UNKNOWN" == *",${pos_at[1]},"* ]] && return 0
      ALIAS_PLANT="'$ALIAS_KEY' = '${pos[1]}'"
      _judge_body "${pos[1]}" 0
      return
      ;;

    update-ref)
      # ── UPDATE-REF arm — RECOVERY NET snapshot deletion ──────────────────────────────────
      # `-d <ref>` and `<ref> <zero-oid>` delete the ref and its reflog, i.e. every snapshot of
      # that lane and session. update-ref takes full names only (`wip/x` is refused by git).
      # --stdin: the instructions arrive on stdin, so the command text is read instead.
      local j=$i ddash=0 del=0 stdin=0 unk="" c
      local -a pos=()
      while [[ $j -lt ${#tokens[@]} ]]; do
        local t="${tokens[$j]}"
        # An option word completed at run time may be -d (UNKNOWN WORDS).
        if [[ $ddash -eq 0 ]] && _unknown_option "$j" "$t"; then
          unk="$t"; j=$((j + 1)); continue
        fi
        if [[ $ddash -eq 1 || "$t" != -?* ]]; then
          pos+=("$t"); j=$((j + 1)); continue
        fi
        case "$t" in
          --) ddash=1 ;;
          --no-stdin) stdin=0 ;;
          --*) [[ ${#t} -ge 3 && "--stdin" == "$t"* ]] && stdin=1 ;;
          *)
            # Short cluster: -d, -z, -0, and -m <reason> (attached, or the next word).
            for ((c = 1; c < ${#t}; c++)); do
              case "${t:c:1}" in
                d) del=1 ;;
                m) [[ $c -eq $((${#t} - 1)) ]] && j=$((j + 1)); break ;;
              esac
            done ;;
        esac
        j=$((j + 1))
      done
      if [[ $stdin -eq 1 ]]; then
        if [[ "$CMD" == *refs/wip* ]] \
           && [[ "$CMD" == *delete* || "$CMD" =~ (^|[^0-9a-fA-F])0{40}([^0-9a-fA-F]|$) ]]; then
          BLOCK_REASON="'update-ref --stdin' with a delete (or zero-oid) instruction and refs/wip in the command — snapshot deletion: refs/wip holds the recovery net's snapshots of uncommitted work ($RN_HINT)"
          return 1
        fi
        return 0
      fi
      [[ ${#pos[@]} -ge 1 ]] && _wip_ref "${pos[0]}" || return 0
      if [[ $del -eq 1 || -n "$unk" ]]; then
        local how="-d"
        [[ $del -eq 1 ]] || how="$unk… (completed at run time, it may be -d)"
        BLOCK_REASON="'update-ref $how ${pos[0]}' — snapshot deletion: refs/wip holds the recovery net's snapshots of uncommitted work, and deleting the ref drops its reflog, every older snapshot with it ($RN_HINT)"
        return 1
      fi
      if [[ "${pos[1]:-}" =~ ^(0{40}|0{64})$ ]]; then
        BLOCK_REASON="'update-ref ${pos[0]} <zero oid>' deletes the ref — snapshot deletion: refs/wip holds the recovery net's snapshots of uncommitted work, and deleting the ref drops its reflog ($RN_HINT)"
        return 1
      fi
      return 0
      ;;

    reflog)
      # ── REFLOG arm — RECOVERY NET snapshot deletion ──────────────────────────────────────
      # Older snapshots live only in a refs/wip ref's reflog. delete / drop of a wip ref (or drop
      # --all), and expire of a wip ref or --all with an immediate expiry (_expiry_immediate, the
      # flag or a per-command gc.*reflogExpire*), delete them. show / list / exists / write read
      # or add. ALLOW-FIRST -n / --dry-run (delete, expire).
      local verb="${tokens[$i]:-}" j=$((i + 1)) ddash=0 all=0 dry=0 wip="" imm="" unk="" v=""
      case "$verb" in delete|drop|expire) ;; *) return 0 ;; esac
      while [[ $j -lt ${#tokens[@]} ]]; do
        local t="${tokens[$j]}"
        # An option word completed at run time may be --all or an immediate --expire.
        if [[ $ddash -eq 0 ]] && _unknown_option "$j" "$t"; then
          unk="$t"; j=$((j + 1)); continue
        fi
        if [[ $ddash -eq 1 || "$t" != -?* ]]; then
          [[ -z "$wip" ]] && _wip_ref "$t" dwim && wip="$t"
          j=$((j + 1)); continue
        fi
        v=""
        case "$t" in
          --) ddash=1 ;;
          --all) all=1 ;;
          -n|--dry-run) dry=1 ;;
          --expire=*) v="${t#*=}"; [[ "$SEG_UNKNOWN" == *",$j,"* ]] && v=$'\x1f' ;;
          --expire) j=$((j + 1)); v="${tokens[$j]:-}"; [[ "$SEG_UNKNOWN" == *",$j,"* ]] && v=$'\x1f' ;;
          --expire-*=*)
            [[ "--expire-unreachable" == "${t%%=*}"* ]] && { v="${t#*=}"; [[ "$SEG_UNKNOWN" == *",$j,"* ]] && v=$'\x1f'; } ;;
          --expire-*)
            if [[ "--expire-unreachable" == "$t"* ]]; then
              j=$((j + 1)); v="${tokens[$j]:-}"; [[ "$SEG_UNKNOWN" == *",$j,"* ]] && v=$'\x1f'
            fi ;;
        esac
        if [[ -n "$v" && -z "$imm" ]]; then
          if [[ "$v" == $'\x1f' ]]; then imm="${t%%=*} <completed at run time>"
          elif _expiry_immediate "$v"; then imm="${t%%=*}=$v"; fi
        fi
        j=$((j + 1))
      done
      [[ $dry -eq 1 && "$verb" != drop ]] && return 0
      case "$verb" in
        delete)
          [[ -n "$wip" ]] || return 0
          BLOCK_REASON="'reflog delete $wip' — snapshot deletion: older recovery-net snapshots of uncommitted work live only in the refs/wip reflog ($RN_HINT)"
          return 1 ;;
        drop)
          local target="$wip"
          [[ -z "$target" && $all -eq 1 ]] && target="--all"
          [[ -z "$target" && -n "$unk" ]] && target="$unk… (completed at run time, it may be --all)"
          [[ -n "$target" ]] || return 0
          BLOCK_REASON="'reflog drop $target' — snapshot deletion: it deletes whole reflogs, and older recovery-net snapshots of uncommitted work live only in the refs/wip reflog ($RN_HINT)"
          return 1 ;;
        expire)
          local target="$wip"
          [[ -z "$target" && $all -eq 1 ]] && target="--all"
          if [[ -z "$imm" ]] && _cfg_override 'gc.*reflogexpire*' immediate "$CMD_ENV_GCEXP"; then
            imm="$CFG_HOW"
          fi
          # One word completed at run time fills whichever half is missing (never both).
          if [[ -n "$unk" ]]; then
            if [[ -z "$imm" ]]; then imm="$unk… (completed at run time, it may be --expire=now)"
            elif [[ -z "$target" ]]; then target="$unk… (completed at run time, it may be --all)"; fi
          fi
          [[ -n "$imm" && -n "$target" ]] || return 0
          BLOCK_REASON="'reflog expire' of $target with an immediate expiry ($imm) — snapshot deletion: older recovery-net snapshots of uncommitted work live only in the refs/wip reflog ($RN_HINT)"
          return 1 ;;
      esac
      return 0
      ;;

    gc|prune)
      # ── GC / PRUNE arm — RECOVERY NET: no immediate prune ────────────────────────────────
      # Pruning unreachable objects at once ends the window in which a deleted snapshot can still
      # be recovered (fsck --lost-found). gc: --prune=<immediate>, or a per-command gc.pruneExpire
      # (when no --prune / --no-prune overrides it) or gc.*reflogExpire* that is immediate. prune:
      # with no --expire it prunes every unreachable object (measured), so only a non-immediate
      # --expire, --no-expire or -n passes. Plain `git gc` stays allowed.
      local j=$i ddash=0 dry=0 pr="" pr_set=0 unk="" v="" has_expire=0
      while [[ $j -lt ${#tokens[@]} ]]; do
        local t="${tokens[$j]}"
        if [[ $ddash -eq 0 ]] && _unknown_option "$j" "$t"; then
          unk="$t"; j=$((j + 1)); continue
        fi
        if [[ $ddash -eq 1 || "$t" != -?* ]]; then j=$((j + 1)); continue; fi
        v=""
        case "$subcommand:$t" in
          *:--) ddash=1 ;;
          prune:-n|prune:--dry-run) dry=1 ;;
          gc:--no-prune) pr="" pr_set=1 ;;
          gc:--prune) pr="" pr_set=1 ;;
          gc:--p*=*)
            if [[ "--prune" == "${t%%=*}"* ]]; then
              pr_set=1; pr=""
              if [[ "$SEG_UNKNOWN" == *",$j,"* ]]; then pr="$t <completed at run time>"
              elif _expiry_immediate "${t#*=}"; then pr="$t"; fi
            fi ;;
          prune:--no-expire) has_expire=1 pr="" ;;
          prune:--exp*=*)
            if [[ "--expire" == "${t%%=*}"* ]]; then
              has_expire=1 pr=""
              if [[ "$SEG_UNKNOWN" == *",$j,"* ]]; then pr="$t <completed at run time>"
              elif _expiry_immediate "${t#*=}"; then pr="$t"; fi
            fi ;;
          prune:--exp*)
            if [[ "--expire" == "$t"* ]]; then
              j=$((j + 1)); has_expire=1 pr=""
              if [[ "$SEG_UNKNOWN" == *",$j,"* ]]; then pr="$t <completed at run time>"
              elif _expiry_immediate "${tokens[$j]:-}"; then pr="$t ${tokens[$j]:-}"; fi
            fi ;;
        esac
        j=$((j + 1))
      done
      if [[ "$subcommand" == prune ]]; then
        [[ $dry -eq 1 ]] && return 0
        [[ $has_expire -eq 1 ]] || pr="no --expire (every unreachable object)"
        [[ -z "$pr" && -n "$unk" ]] && pr="$unk… (completed at run time)"
      else
        if [[ -z "$pr" && $pr_set -eq 0 ]] && _cfg_override gc.pruneexpire immediate "$CMD_ENV_GCEXP"; then
          pr="$CFG_HOW"
        fi
        if [[ -z "$pr" ]] && _cfg_override 'gc.*reflogexpire*' immediate "$CMD_ENV_GCEXP"; then
          pr="$CFG_HOW (gc expires every reflog, refs/wip's included)"
        fi
        [[ -z "$pr" && -n "$unk" ]] && pr="$unk… (completed at run time)"
      fi
      [[ -n "$pr" ]] || return 0
      BLOCK_REASON="'$subcommand' with an immediate prune or expiry ($pr) — snapshot deletion: it removes the reflog entries or unreachable objects a recovery-net snapshot of uncommitted work could still be restored from; plain 'git gc' (default expiry, two weeks for objects) stays allowed ($RN_HINT)"
      return 1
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
  ALIAS_TRAIL=() ALIAS_PLANT="" ALIAS_DEPTH=$ALIAS_DEPTH_BASE
  if inspect_segment "$@"; then
    # A command word completed at run time may also be a WRAPPER (`$W git reset --hard` with
    # W=command): judge again from the first later word naming git (COMMAND WORD).
    [[ "$HEAD_KIND" == "unknown" ]] || return 0
    local k=1 a=("$@")
    while [[ $k -lt ${#a[@]} ]] && ! _is_git_word "${a[$k]}"; do k=$((k + 1)); done
    [[ $k -lt ${#a[@]} ]] || return 0
    HEAD_AT=$k
    ALIAS_TRAIL=() ALIAS_PLANT="" ALIAS_DEPTH=$ALIAS_DEPTH_BASE
    inspect_segment "$@" && return 0
  fi
  # A block reached through an alias names the alias and its body (GIT ALIASES), once.
  if [[ ${#ALIAS_TRAIL[@]} -gt 0 || -n "$ALIAS_PLANT" ]]; then
    BLOCK_REASON="${BLOCK_REASON%"$ALIAS_REMEDY"}"
    if [[ ${#ALIAS_TRAIL[@]} -gt 0 ]]; then
      local trail="${ALIAS_TRAIL[0]}" x
      for x in "${ALIAS_TRAIL[@]:1}"; do trail+=" -> $x"; done
      BLOCK_REASON="git alias $trail: $BLOCK_REASON"
    fi
    if [[ -n "$ALIAS_PLANT" ]]; then
      BLOCK_REASON="defining git alias $ALIAS_PLANT: $BLOCK_REASON; run the expanded command explicitly instead of defining an alias for it"
    else
      BLOCK_REASON+="$ALIAS_REMEDY"
    fi
  fi
  _emit_block
}

# The block itself: the reason (with the command word's kind), the command and segment, exit 2.
_emit_block() {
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
HEAD symref, a whole-index 'add -A' on a declared shared primary, and a
whole-tree checkout/switch/reset in a shared main checkout (a refused move
there leaves the index and files rewritten as a staged revert of HEAD), and
recovery-net bypasses: a core.fsmonitor override or write, a worktree
core.hooksPath write, and deleting refs/wip snapshots.

Safe alternatives:
  - force-push:        --force-with-lease (or --force-if-includes)
  - isolated branch:   git worktree add ../<dir> -b <branch>   (NOT checkout -b
                       in the primary — that moves the shared HEAD for every
                       concurrent session)
  - staging:           git add -- <path> [<path>...]   (name every path; on a
                       shared tree 'add -A' also stages whatever a concurrent
                       session left in the index, and your next commit takes it)
  - recovery net:      leave core.fsmonitor and refs/wip alone; snapshots expire
                       via cross-repo scripts/fleet/recovery-net-prune.sh, and
                       'git reflog refs/wip/<lane>/<session>' lists them to restore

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
# `$( )`, a pipeline stage, a list ended by `&` (a background subshell) or `bash -c`
# never moves the outer shell; the previous directory `cd -` and `popd` return to is
# inherited the same way (prev_cwds_var). A `cd`
# with alternative forms leaves several candidates, and every later git
# command in that scope is checked against each.
RS=$'\x1e'
declare -A SCOPE_CWDS=()
declare -A CD_BASE=()
declare -A PREV_CWDS=()
# The child run judging a `!` alias body for a parent whose directory is unknown (GIT ALIASES).
[[ "${DHX_GIT_GUARD_UNKNOWN_CWD:-}" == "1" ]] && SCOPE_CWDS[0]="$UNKNOWN_DIR$RS"
# scope_cwds without a subshell (the per-record path of the main loop): the same answer in SCOPE_OUT.
scope_cwds_var() {
  local s="$1"
  while :; do
    if [[ -n "${SCOPE_CWDS[$s]+x}" ]]; then SCOPE_OUT="${SCOPE_CWDS[$s]}"; return 0; fi
    [[ "$s" == *.* ]] || { SCOPE_OUT="$RS"; return 0; }
    s="${s%.*}"
  done
}
# The previous directory (`cd -`, `popd`) a scope inherits as it inherits its directory: a subshell
# or a background list starts with its parent's OLDPWD. Sets PREV_OUT; 1 when no scope has one.
prev_cwds_var() {
  local s="$1"
  while :; do
    if [[ -n "${PREV_CWDS[$s]+x}" ]]; then PREV_OUT="${PREV_CWDS[$s]}"; return 0; fi
    [[ "$s" == *.* ]] || return 1
    s="${s%.*}"
  done
}
# DIRECTORY JOINS (brief 5): `0\0<P><<C1>,<C2>…\0` — the commands after this record may also run in the
# state each named reading scope C ended in. P's candidate list (and its previous directory) becomes the
# union of its own and each C's, de-duplicated; the in-place state is always kept. Past JOIN_CAP distinct
# candidates the scope is marked JOIN_OVER (its own list kept), and every later record judged there (a git command,
# or a command of two or more words whose first word is completed at run time) is refused. A cd's own list is
# de-duplicated and bounded the same way (_cd_dedupe).
JOIN_CAP=64
# Past JOIN_RECS_CAP join records in one string the whole string is past the cap (JOIN_OVER on scope 0): every
# record after that point in the stream that reaches judgement — a git command, or a command of two or more words
# whose first word is completed at run time — is refused at once, and no later join is read. A join can cost
# milliseconds (a deep directory stack), so 300 stretches, or 64 over a 30-level stack, met the deadline under
# contention, whose host-stall reading allows (D8 audit follow-ups; answered under the goodnight grant, options B
# then B: 64, then 16; no call in the 60-day corpus holds more than 4 join records).
JOIN_RECS_CAP=16 JOIN_RECS=0
# DIRECTORY READS (the multiplied-candidate follow-up; answered under the goodnight grant, option A): a cd-family or
# judged record is read once per candidate directory of its scope, so a few relative cds that may not run (up to
# JOIN_CAP candidates) times many later records cost many times what the guard before stretches were joined back
# spent on one directory each, and a slow analysis meets the deadline, whose host-stall reading allows. Each such
# record counts its candidates past the first, from the list it would read and before any directory in it is read (a
# judged record counts each DR_W times: see there); past DIR_READS_CAP the whole string is past the cap (JOIN_OVER
# on scope 0), so every later judged record is refused at once and no later directory record is read. The 60-day
# corpus's most is 216 (p99.99 40) over the 216,785 calls that pass the prefilter. The budget counts reads, not
# their cost: a read that runs a nested guard (a `!` alias), walks CDPATH entries, or forks per directory
# (`is_primary`, a rev-parse cd target, an alias lookup, `_rt_worktree` for `git worktree add` in a string naming
# core.hooksPath), and an `ln` / `cp` record read per candidate (_rt_files, not counted), can still cost far more
# (relayed).
DIR_READS_CAP=512 DIR_READS=0 DR_W=1 DR_N=0
# CDPATH entries a relative cd may land under: the hook environment's, then the string's own (the
# `^cdpath` record); "\x1f" = an entry known only at run time.
CDPATH_ENTRIES=()
[[ -n "${CDPATH:-}" ]] && IFS=: read -ra CDPATH_ENTRIES <<<"$CDPATH"
declare -A JOIN_OVER=()
# _dotdot_key <path>: fold each `x/..` whose `x` is a real, searchable directory and no symlink (test builtins, no
# fork): there `cd -L` and `cd -P` land alike and both spellings work, so `sub/..` through seven readings is one
# directory (codex review 5); a symlink's, a missing or an unsearchable directory's `..` stays (that spelling may
# not work where the other does: codex reviews 6 and 7). Stated over-refusal: a symlink's `..` through enough
# readings fills the cap. Sets DOTDOT_KEY.
_dotdot_key() {
  local rest="$1/" p at="" 
  local -a out=()
  while [[ -n "$rest" ]]; do
    p="${rest%%/*}"; rest="${rest#*/}"
    # `/..` is `/` under -L and -P alike (codex review 8: 128 spellings of `/` filled the cap).
    if [[ "$p" == .. && -z "$at" && "$1" == /* ]]; then continue; fi
    if [[ "$p" == .. && ${#out[@]} -gt 0 && "${out[-1]}" != .. && -d "$at" && -x "$at" && ! -L "$at" ]]; then
      unset 'out[${#out[@]}-1]'
      at=""; for q in "${out[@]}"; do [[ -n "$q" ]] && at+="/$q"; done
      continue
    fi
    out+=("$p")
    [[ -n "$p" ]] && at+="/$p"
  done
  DOTDOT_KEY=""
  for p in "${out[@]}"; do [[ -n "$p" ]] && DOTDOT_KEY+="/$p"; done
  [[ "$1" == /* ]] || DOTDOT_KEY="${DOTDOT_KEY#/}"
  [[ -n "$DOTDOT_KEY" ]] || DOTDOT_KEY=/
}
_rs_union() {  # _rs_union <var> <list>… — append each RS-ended entry not already present; sets RS_COUNT
  local -n _acc="$1"; shift
  local l e _k
  for l in "$@"; do
    while [[ -n "$l" ]]; do
      e="${l%%"$RS"*}"; [[ "$l" == *"$RS"* ]] && l="${l#*"$RS"}" || l=""
      # The key folds `/./` and `//` (the same directory under -L and -P alike); `..` stays (a symlink
      # makes `x/..` differ between them). `cd .` through eight readings spelled one directory eight ways.
      _k="$e"
      if [[ "$_k" != "$UNKNOWN_DIR"* ]]; then
        while [[ "$_k" == *//* ]]; do _k="${_k//\/\//\/}"; done
        while [[ "$_k" == */./* ]]; do _k="${_k//\/.\//\/}"; done
        [[ "$_k" == */. ]] && _k="${_k%/.}"
        [[ "$_k" == */ && "$_k" != / ]] && _k="${_k%/}"
        [[ "$_k" == */..* ]] && _dotdot_key "$_k" && _k="$DOTDOT_KEY"
      fi
      [[ -n "${_RS_SEEN[k$_k]+x}" ]] && continue
      _RS_SEEN[k$_k]=1; _acc+="$e$RS"; RS_COUNT=$((RS_COUNT + 1))
    done
  done
}
_join_scopes() {
  local tgt="$1" f acc="" pacc="" own prev_any=0 own_prev=0
  local -a froms
  IFS=, read -ra froms <<<"$2"
  # A reading marked JOIN_OVER (a cap passed, or GS met by a stack command) gave up some of its directories: the
  # scope it joins is marked too.
  for f in "${froms[@]}"; do [[ -n "${JOIN_OVER[$f]+x}" ]] && JOIN_OVER[$tgt]=1; done
  # A scope (or an ancestor) already marked JOIN_OVER refuses every later record judged there (a git command, or a
  # command of two or more words whose first word is completed at run time), and a link recorded there cannot be
  # told (_rt_files), so its directories are not read again: re-unioning its candidates for each later join only
  # spent the deadline (300 stretches each joining a new directory: 2.1 s against 0.6 s before stretches were
  # joined; D8 audit).
  if [[ ${#JOIN_OVER[@]} -gt 0 ]] && _join_over "$tgt"; then return; fi
  local -A _RS_SEEN=()
  RS_COUNT=0
  scope_cwds_var "$tgt"; own="$SCOPE_OUT"
  local -a lists=("$own")
  for f in "${froms[@]}"; do scope_cwds_var "$f"; lists+=("$SCOPE_OUT"); done
  _rs_union acc "${lists[@]}"
  if (( RS_COUNT > JOIN_CAP )); then JOIN_OVER[$tgt]=1; return; fi
  SCOPE_CWDS[$tgt]="$acc"
  # DIRECTORY STACK: the stacks unioned level by level (a level only one of them has may not exist), and
  # OLDPWD may be unset after the join when it may be in any reading (a reading without its own entry left
  # P's as it was). Only a reading's own stack is unioned: one that never moved its stack ends with P's.
  if (( STK_OFF == 0 )); then
    stack_var "$tgt"; local stk="$STACK_OUT" fstk="" unset=0
    for f in "${froms[@]}"; do
      [[ "${OLDPWD_UNSET[$f]:-0}" == 1 ]] && unset=1
      [[ -n "${STACKS[$f]+x}" ]] || continue
      fstk+="${STACKS[$f]}"
      [[ "${STACKS[$f]}" == "$stk" ]] || { _stk_union "$stk" "${STACKS[$f]}"; stk="$STK_UNION"; }
    done
    if (( unset == 1 )); then OLDPWD_UNSET[$tgt]=1; fi
    if [[ -n "$stk$fstk" ]]; then _stk_levels "$stk"; _stk_pack "$tgt" "${STK_LV[@]}"; STACKS[$tgt]="$STK_PACKED"; fi
  fi
  _RS_SEEN=(); RS_COUNT=0
  local -a plists=()
  if prev_cwds_var "$tgt"; then plists+=("$PREV_OUT"); own_prev=1; fi
  for f in "${froms[@]}"; do
    if [[ -n "${PREV_CWDS[$f]+x}" ]]; then plists+=("${PREV_CWDS[$f]}"); prev_any=1; fi
  done
  # A scope with no previous directory stays where it is on `cd -`: keep that answer beside the readings'.
  (( prev_any == 1 && own_prev == 0 )) && plists+=("$own")
  (( prev_any == 1 || own_prev == 1 )) || return
  _rs_union pacc "${plists[@]}"
  if (( RS_COUNT > JOIN_CAP )); then JOIN_OVER[$tgt]=1; return; fi
  PREV_CWDS[$tgt]="$pacc"
}
_lexnorm() {  # _lexnorm <absolute path> — `.` and `..` folded lexically into LEXNORM (bash's logical cd)
  local rest="$1/" p
  local -a out=()
  while [[ -n "$rest" ]]; do
    p="${rest%%/*}"; rest="${rest#*/}"
    case "$p" in
      ''|.) ;;
      ..) if [[ ${#out[@]} -gt 0 ]]; then unset 'out[${#out[@]}-1]'; fi ;;
      *) out+=("$p") ;;
    esac
  done
  LEXNORM=""
  for p in "${out[@]}"; do LEXNORM+="/$p"; done
  [[ -n "$LEXNORM" ]] || LEXNORM=/
}
_cd_dedupe() {  # _cd_dedupe <scope> <list> — store the list de-duplicated; past JOIN_CAP keep its first JOIN_CAP and mark the scope
  local -A _RS_SEEN=()
  local acc=""
  RS_COUNT=0
  _rs_union acc "$2"
  if (( RS_COUNT > JOIN_CAP )); then
    JOIN_OVER[$1]=1
    local e rest="$acc" k=0
    acc=""
    while [[ -n "$rest" && $k -lt $JOIN_CAP ]]; do e="${rest%%"$RS"*}"; rest="${rest#*"$RS"}"; acc+="$e$RS"; k=$((k + 1)); done
  fi
  SCOPE_CWDS[$1]="$acc"
}
# _dir_reads_add <candidates> [weight] — when candidates > 1, adds (candidates - 1) * weight to DIR_READS and returns
# 0 (scope 0 marked JOIN_OVER) if the total is then past DIR_READS_CAP; returns 1 otherwise
_dir_reads_add() {
  (( $1 > 1 )) || return 1
  (( (DIR_READS += ($1 - 1) * ${2:-1}) > DIR_READS_CAP )) || return 1
  JOIN_OVER[0]=1
  return 0
}
_dr_count() {  # _dr_count <list> — DR_N: its candidates (word splitting on RS: one pass, no fork)
  local IFS="$RS" -
  set -f
  local -a a=($1)
  DR_N=${#a[@]}
}
_join_over() {  # 0 when <scope> or an ancestor is marked JOIN_OVER (a cap passed, or GS met by a stack command)
  local s="$1"
  while :; do
    [[ -n "${JOIN_OVER[$s]+x}" ]] && return 0
    [[ "$s" == *.* ]] || return 1
    s="${s%.*}"
  done
}
scope_cwds() {
  local s="$1"
  while :; do
    if [[ -n "${SCOPE_CWDS[$s]+x}" ]]; then printf '%s' "${SCOPE_CWDS[$s]}"; return 0; fi
    [[ "$s" == *.* ]] || { printf '%s' "$RS"; return 0; }
    s="${s%.*}"
  done
}
CDPATH_EXP=()
# Where a cd to <target> lands from directory <b>, appended to the caller's `out` (an absolute target; a relative
# one from b, an unknown b staying unknown; with CDPATH, one candidate per entry beside the plain one). The cd
# loop's target arm, and the arm a `pushd -n` operand takes when a popd or a rotation reaches it.
_cd_land() {
  local b="$1" target="$2" cdP="$3" ce ck
  case "$target" in
    /*) out+="$target$RS" ;;
    *)
      # A relative cd from an unknown directory stays unknown.
      if [[ "$b" == "$UNKNOWN_DIR" ]]; then out+="$UNKNOWN_DIR$RS"; else out+="${b:-$HOOK_CWD}/$target$RS"; fi
      # CDPATH: a target not starting `./` / `../` may land under any entry; the plain one stays
      # a candidate (bash falls back to it), so this only adds.
      if [[ ${#CDPATH_ENTRIES[@]} -gt 0 && "$target" != . && "$target" != .. && "$target" != ./* && "$target" != ../* ]]; then
        # Each entry's `~` / `$HOME` is expanded once per hook run (CDPATH_EXP), not once per candidate: a popd
        # resolving a `pushd -n` word through 60 entries forked thousands of subshells (review 8).
        (( ${#CDPATH_EXP[@]} == ${#CDPATH_ENTRIES[@]} )) || { CDPATH_EXP=(); for ce in "${CDPATH_ENTRIES[@]}"; do CDPATH_EXP+=("$(_expand_home "$ce")"); done; }
        for ((ck = 0; ck < ${#CDPATH_ENTRIES[@]}; ck++)); do
          ce="${CDPATH_ENTRIES[$ck]}"
          if [[ "$ce" == $'\x1f' ]]; then out+="$UNKNOWN_DIR$RS"; continue; fi
          [[ -z "$ce" || "$ce" == . ]] && continue
          ce="${CDPATH_EXP[$ck]}"
          # Normalised lexically, as `cd -L` sets PWD: a relative entry (`CDPATH=..`) otherwise
          # spells one directory a new way per cd and fills the cap (codex review 2 of C2).
          # `cd -P` resolves links physically: no lexical fold there (codex review 6).
          if [[ "$ce" == /* ]]; then LEXNORM="${ce%/}/$target"
          elif [[ "$b" == "$UNKNOWN_DIR" ]]; then out+="$UNKNOWN_DIR$RS"; continue
          else LEXNORM="${b:-$HOOK_CWD}/${ce%/}/$target"; fi
          [[ $cdP -eq 1 ]] || _lexnorm "$LEXNORM"
          out+="$LEXNORM$RS"
        done
      fi ;;
  esac
}

# STATE WORDS (header). A word bash fills from the shell's directory state or a user's home: `~+` / `~-` / `~name`
# (with a `/…` rest) and, completed at run time, `$PWD` / `${PWD}` / `$OLDPWD` / `${OLDPWD}` with a literal rest.
# _sv_kind <word> <unknown 0|1> — 0 when the word is one, setting SW_KIND (plus | minus | user | pwd | oldpwd),
# SW_REST, SW_HOME (user) and SW_LIT (1: the raw text also writes the prefix quoted, so the word as written stays a
# reading); 1 otherwise, the word read as before. The extractor fills a variable's value as text (`R=$PWD; … "$R"`
# reaches here as `$PWD`), while bash fills `$PWD` / `~-` in an assignment when the assignment runs: so when the raw
# text writes the prefix in an assignment value (after `=` / `:`) and a cd / pushd / popd record has been read
# (CD_SEEN), the directory then is not known here and the word is read as before (a stated residual).
SW_RE='^\$(\{PWD\}|PWD|\{OLDPWD\}|OLDPWD)(/[^$`]*)?$'
SV_UNSET=$'\x1foldpwd-unset'
SV_NONE=$'\x1fno-prev'
SW_KIND="" SW_REST="" SW_HOME="" SW_LIT=0 SV_VAL="" SV_STATE=""
SW_PREVS=()
sw=0
CD_SEEN=0
declare -A TL_CACHE=() PASSWD_HOMES=()
PASSWD_READ=0
_sv_kind() {
  local w="$1" pfx name
  SW_KIND="" SW_REST="" SW_HOME="" SW_LIT=0
  if [[ "$2" == 1 ]]; then
    [[ "$w" =~ $SW_RE ]] || return 1
    case "${BASH_REMATCH[1]}" in *OLD*) SW_KIND=oldpwd ;; *) SW_KIND=pwd ;; esac
    SW_REST="${BASH_REMATCH[2]}"
    # Both spellings of the name, so a word the extractor spells the other way is still read.
    name="${BASH_REMATCH[1]#\{}"; name="${name%\}}"
    _raw_ctx "\$$name" 0; local d1=$RC_DIRECT s1=$RC_ASSIGN
    _raw_ctx "\${$name}" 0
    (( RC_ASSIGN == 0 && s1 == 0 || CD_SEEN == 0 )) || return 1
    (( RC_DIRECT == 1 || RC_ASSIGN == 1 || d1 == 1 || s1 == 1 ))
    return
  fi
  [[ "$w" == '~'?* ]] || return 1
  pfx="${w%%/*}"
  SW_REST="${w:${#pfx}}"
  case "$pfx" in
    '~+') SW_KIND=plus ;;
    '~-') SW_KIND=minus ;;
    *)
      # A login name: what /etc/passwd lists (as the deny check's userHome reads it); an unknown one stays literal,
      # as bash leaves it. `~N` / `~+N` / `~-N` (the directory stack) are not read here.
      name="${pfx#\~}"
      [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9._-]*$ ]] || return 1
      if (( PASSWD_READ == 0 )); then
        PASSWD_READ=1
        local n h
        if [[ -r /etc/passwd ]]; then
          while IFS=: read -r n _ _ _ _ h _; do [[ -n "$n" ]] && PASSWD_HOMES[$n]="$h"; done </etc/passwd
        fi
      fi
      [[ -n "${PASSWD_HOMES[$name]:-}" ]] || return 1
      SW_KIND=user SW_HOME="${PASSWD_HOMES[$name]}" ;;
  esac
  _raw_ctx "$pfx" 1
  (( RC_ASSIGN == 0 || CD_SEEN == 0 )) || return 1
  (( RC_DIRECT == 1 || RC_ASSIGN == 1 )) || return 1
  SW_LIT=$RC_QUOTED
  return 0
}
# _raw_ctx <token> <tilde 0|1> — where the raw command text writes <token>: RC_DIRECT (where bash expands it in a
# word), RC_ASSIGN (in an assignment value: right after `=` or `:`, or `="` for a `$` token) and RC_QUOTED (a tilde
# token with a quote or backslash right before or right after it: `"~-"`, `\~-`, `''~-`, `~-"/x"` and `~-""` stay
# literal to bash). A `$` token after a backslash or a single quote is not an expansion, and `$PWDX` names another
# variable. A `~{` anywhere counts as direct for a tilde token (a brace list may form it). Past 64 occurrences the
# token is taken as both direct and assigned. Cached per token.
RC_DIRECT=0 RC_ASSIGN=0 RC_QUOTED=0
_raw_ctx() {
  local p="$1" tl="$2" rest="$CMD" pre c a v k=0 d=0 s=0 q=0 key="$2$1"
  if [[ -n "${TL_CACHE[$key]+x}" ]]; then
    v="${TL_CACHE[$key]}"; RC_DIRECT=${v:0:1} RC_ASSIGN=${v:1:1} RC_QUOTED=${v:2:1}
    return 0
  fi
  [[ $tl -eq 1 && "$CMD" == *'~{'* ]] && d=1
  while [[ "$rest" == *"$p"* ]]; do
    if (( ++k > 64 )); then d=1 s=1; break; fi
    pre="${rest%%"$p"*}"; rest="${rest#*"$p"}"
    c="${pre: -1}"; a="${rest:0:1}"
    if [[ $tl -eq 1 ]]; then
      if [[ "$c" == [\"\'\\] || "$a" == [\"\'\\] ]]; then q=1
      elif [[ "$c" == [=:] ]]; then s=1
      else d=1
      fi
    else
      [[ "$a" == [A-Za-z0-9_] && "$p" != *'}' ]] && continue
      [[ "$c" == [\'\\] ]] && continue
      [[ "$c" == \" ]] && c="${pre: -2:1}"
      if [[ "$c" == [=:] ]]; then s=1; else d=1; fi
    fi
  done
  TL_CACHE[$key]="$d$s$q"
  RC_DIRECT=$d RC_ASSIGN=$s RC_QUOTED=$q
}
# _sv_val <cur> <prev> — the value of the word _sv_kind read, with the shell in <cur> and OLDPWD <prev> (an entry of
# SW_PREVS: a directory, SV_UNSET or SV_NONE). SV_STATE: path (SV_VAL), unknown (SV_VAL the unknown entry), keep (the
# word as written: `~-` with OLDPWD unset) or empty (`$OLDPWD` unset, no rest: the empty word).
_sv_val() {
  local cur="$1" p="$2" d
  case "$SW_KIND" in
    user) SV_VAL="$SW_HOME$SW_REST"; SV_STATE=path; return 0 ;;
    plus|pwd) d="$cur" ;;
    *)
      if [[ "$p" == "$SV_UNSET" ]]; then
        if [[ "$SW_KIND" == minus ]]; then SV_STATE=keep
        elif [[ -n "$SW_REST" ]]; then SV_STATE=path SV_VAL="$SW_REST"
        else SV_STATE=empty SV_VAL=""
        fi
        return 0
      fi
      d="$p" ;;
  esac
  if [[ "$d" == "$UNKNOWN_DIR"* ]]; then SV_STATE=unknown SV_VAL="$d"; return 0; fi
  SV_VAL="${d:-$HOOK_CWD}$SW_REST" SV_STATE=path
}
# _sw_prevs <scope> <alt> — SW_PREVS: the OLDPWD readings a `~-` / `$OLDPWD` word takes in the scope (from the state
# before the record's first form for an alternative form), SV_UNSET among them when OLDPWD may be unset. A Claude
# Code Bash call starts with OLDPWD unset (K24's measurement, 2026-11-25).
_sw_prevs() {
  local sc="$1" pl="" hp
  SW_PREVS=()
  if [[ "$2" == 1 && -n "${STK_B_HASPREV[$sc]+x}" ]]; then
    hp="${STK_B_HASPREV[$sc]}"; pl="${STK_B_PREV[$sc]}"
  elif prev_cwds_var "$sc"; then
    pl="$PREV_OUT"; hp=1
    unset_var "$sc" && hp=2
  else hp=0
  fi
  if [[ "$hp" != 0 ]]; then _rs_items "$pl"; SW_PREVS=("${RS_ITEMS[@]}"); fi
  [[ "$hp" != 1 ]] && SW_PREVS+=("$SV_UNSET")
  return 0
}
# _cd_land_sw <b> — where a cd to the state word `target` lands from base <b>, appended to the caller's `out`:
# each OLDPWD reading for `~-` / `$OLDPWD` (an unset `$OLDPWD` alone: unquoted, a bare cd to $HOME; quoted, `cd ''`,
# which stays), and the word as written too when its prefix is also written quoted.
_cd_land_sw() {
  local b="$1" p
  local -a ps=("$SV_NONE")
  [[ "$SW_KIND" == minus || "$SW_KIND" == oldpwd ]] && ps=("${SW_PREVS[@]}")
  for p in "${ps[@]}"; do
    _sv_val "$b" "$p"
    case "$SV_STATE" in
      path) _cd_land "$b" "$SV_VAL" "$cdP" ;;
      unknown) if [[ -z "$SW_REST" ]]; then out+="$SV_VAL$RS"; else out+="$UNKNOWN_DIR$RS"; fi ;;
      keep) _cd_land "$b" "$target" "$cdP" ;;
      empty) out+="$HOME$RS$b$RS" ;;
    esac
  done
  (( SW_LIT == 0 )) || _cd_land "$b" "$target" "$cdP"
}

# DIRECTORY STACK (header). STACKS[<scope>]: the stack below the scope's directory, top first, each level an
# RS-ended candidate list ended by GS ("" = empty, as at the start of every Bash call; a scope without an entry
# inherits its nearest ancestor's). NOSTACK in a level: on some path the stack ends above it, and a popd reaching
# it stays where it is. REL_MARK<word>: a `pushd -n` operand kept as written, resolved where a popd or rotation
# reaches it, as bash does. MANY: a level of more than JOIN_CAP candidates; reaching it marks the scope.
GS=$'\x1a'
NOSTACK=$'\x1fnostack'
REL_MARK=$'\x1frel\x1f'
MANY=$'\x1fmany'
STACK_DEPTH=64
# STACK_OPS_CAP: past this many pushd / popd / dirs records in one command the model stops and every later judged
# record is refused (JOIN_OVER on scope 0; see DIRECTORY JOINS): each op may add a candidate the next ones carry,
# and a slow analysis meets the deadline, whose host-stall reading allows. No call in the 60-day corpus executes
# more than 9.
STACK_OPS_CAP=32
STK_OPS=0 STK_OFF=0
declare -A STACKS=()
# The state before the first form of a pushd / popd / dirs, per scope, for its alternative forms.
declare -A STK_B_CWD=() STK_B_PREV=() STK_B_HASPREV=() STK_B_STACK=()
# OLDPWD_UNSET[<scope>]=0: bash's OLDPWD is set there (a cd in the scope set it). Unset at the start, and
# maybe unset in a scope that inherits it: a `bash -c` child, which shares the subshell's scope-id form, starts
# without OLDPWD unless it is exported. The pre-change reading keeps a previous directory after a pushd / popd
# bash refuses, so PREV_CWDS alone cannot say it.
declare -A OLDPWD_UNSET=()
unset_var() {  # 0 when bash's OLDPWD may be unset in the scope
  local s="$1"
  # A may-not-run stretch (an `r` step of the scope id, the extractor's MAY-NOT-RUN REGIONS) is the same shell:
  # its OLDPWD is the enclosing scope's.
  while [[ -z "${OLDPWD_UNSET[$s]+x}" && "${s##*.}" == r* && "$s" == *.* ]]; do s="${s%.*}"; done
  [[ "${OLDPWD_UNSET[$s]:-1}" == 1 ]]
}
# stack_var <scope> — the scope's stack in STACK_OUT ("" = empty). A scope without its own inherits its nearest
# ancestor's with every level marked NOSTACK: a subshell starts with its parent's stack, but a `bash -c` child, which
# shares the scope-id form, starts with an empty one, so a popd there may also stay where it is. An `r` step (a
# may-not-run stretch of the same shell) passes the stack on as it is.
stack_var() {
  local s="$1" own=1 r l
  while :; do
    if [[ -n "${STACKS[$s]+x}" ]]; then
      STACK_OUT="${STACKS[$s]}"
      if (( own == 0 )) && [[ -n "$STACK_OUT" ]]; then
        _stk_levels "$STACK_OUT"; STACK_OUT=""
        for l in "${STK_LV[@]}"; do
          _lv_has_nostack "$l" || l+="$NOSTACK$RS"
          STACK_OUT+="$l$GS"
        done
      fi
      return 0
    fi
    [[ "$s" == *.* ]] || { STACK_OUT=""; return 0; }
    [[ "${s##*.}" == r* ]] || own=0
    s="${s%.*}"
  done
}
# Splits are word splits on one non-blank IFS character, globbing off (linear; `${r#*"$GS"}` per level is
# quadratic in bash's matcher): an empty field stays a field, the trailing separator adds none.
_stk_levels() {  # _stk_levels <stack> — its levels, top first, into STK_LV
  local IFS="$GS"; local -; set -f
  STK_LV=($1)
}
_lv_merge() {  # _lv_merge <list>… — one list of the entries, each once (exact strings), in LV_OUT; its length in LV_COUNT
  local -A seen=()
  local acc="" l e IFS="$RS"
  local -a es
  local -; set -f
  LV_COUNT=0
  for l in "$@"; do
    [[ -n "${seen[L$l]+x}" ]] && continue  # an identical list adds nothing (a smeared stack's levels are all one list)
    seen[L$l]=1
    es=($l)
    for e in "${es[@]}"; do
      [[ -n "${seen[k$e]+x}" ]] && continue
      seen[k$e]=1; acc+="$e$RS"; LV_COUNT=$((LV_COUNT + 1))
    done
  done
  LV_OUT="$acc"
}
_lv_has_nostack() { [[ "$RS$1" == *"$RS$NOSTACK$RS"* ]]; }
_stk_union() {  # _stk_union <stack> <stack> — level by level into STK_UNION; a level only one has holds NOSTACK
  if [[ "$1" == "$2" ]]; then STK_UNION="$1"; return 0; fi
  _stk_levels "$1"; local -a a=("${STK_LV[@]}")
  _stk_levels "$2"; local -a b=("${STK_LV[@]}")
  local i n=${#a[@]} acc=""
  (( ${#b[@]} > n )) && n=${#b[@]}
  for ((i = 0; i < n; i++)); do
    _lv_merge "${a[$i]-$NOSTACK$RS}" "${b[$i]-$NOSTACK$RS}"; _lv_cap
    acc+="$LV_OUT$GS"
  done
  STK_UNION="$acc"
}
_stk_pack() {  # _stk_pack <scope> <level>… — the levels as one stack in STK_PACKED; past STACK_DEPTH the deepest fold
  # into one that may not exist. (A caller that merges levels caps each at JOIN_CAP with _lv_cap.)
  shift
  if (( $# > STACK_DEPTH )); then
    local -a lv=("$@")
    _lv_merge "${lv[@]:STACK_DEPTH-1}" "$NOSTACK$RS"; _lv_cap
    set -- "${lv[@]:0:STACK_DEPTH-1}" "$LV_OUT"
  fi
  if (( $# == 0 )); then STK_PACKED=""; return 0; fi
  local IFS="$GS"
  STK_PACKED="$*$GS"
}
# _lv_cap — a merged level (LV_OUT) of more than JOIN_CAP candidates becomes MANY: a popd or rotation that reaches it
# marks the scope (JOIN_OVER), so a later judged record there is refused.
_lv_cap() { (( LV_COUNT > JOIN_CAP )) && LV_OUT="$MANY$RS$NOSTACK$RS"; return 0; }
_rs_items() {  # _rs_items <list> — its entries into RS_ITEMS
  local IFS="$RS"; local -; set -f
  RS_ITEMS=($1)
}
_stk_resolve() {  # _stk_resolve <level> <cwds> <prevs> <hasprev> — where a popd / rotation to the level lands, in RES_OUT
  local C="$2" P="$3" hp="$4" e w b out=""
  local -a es
  _rs_items "$1"; es=("${RS_ITEMS[@]}")
  for e in "${es[@]}"; do
    if [[ "$e" == "$NOSTACK" ]]; then
      out+="$C"  # the stack was empty there: bash refuses and the shell stays
    elif [[ "$e" == "$MANY" ]]; then
      JOIN_OVER[$STK_SC]=1  # more candidates than JOIN_CAP: a later judged record there is refused
    elif [[ "$e" == "$REL_MARK"* ]]; then
      w="${e#"$REL_MARK"}"
      if [[ "$w" == - ]]; then
        # OLDPWD where it is popped (hasprev 1 set, 2 maybe, 0 unset: bash refuses and stays).
        [[ "$hp" == 0 ]] || out+="$P"
        [[ "$hp" == 1 ]] || out+="$C"
      else
        _rs_items "$C"
        for b in "${RS_ITEMS[@]}"; do _cd_land "$b" "$w" 0; done
      fi
    else
      out+="$e$RS"
    fi
  done
  RES_OUT="$out"
}
_stk_ix() {  # _stk_ix <±N> <entries> — the dirs-list index ±N names in STK_IX; 1 when out of range
  local v="$1" n="$2" d="${1:1}"
  d="${d#"${d%%[!0]*}"}"; [[ -n "$d" ]] || d=0
  (( ${#d} > 9 )) && return 1
  if [[ "$v" == +* ]]; then STK_IX=$d; else STK_IX=$((n - 1 - d)); fi
  (( STK_IX >= 0 && STK_IX < n ))
}
_stk_unk() { [[ -n "$SEG_UNKNOWN" && "$SEG_UNKNOWN" == *",$1,"* ]]; }
# _stk_step <cwds> <prevs> <hasprev> <stack> <scope> — bash's step for the pushd / popd / dirs in seg[] (unknown
# word indices in SEG_UNKNOWN) from that state; hasprev is 1 when OLDPWD is set (to one of prevs), 2 when it may
# be unset, 0 when it is. Sets ST_CWD (directories it may move to; "" = only where the pre-change reading puts
# it, for `pushd DIR` and `pushd -`, whose targets the cd loop already computes), ST_PREV (OLDPWD candidates
# after it), ST_UNSET (1: OLDPWD may still be unset) and ST_STACK.
_stk_step() {
  local C="$1" P="$2" hp="$3" stk="$4" sc="$5" verb="${seg[0]}" n=${#seg[@]} i=1 noc=0 dd=0 rot="" w k
  STK_SC="$sc"
  ST_CWD="$C"; ST_PREV="$P"; ST_UNSET=1; [[ "$hp" == 1 ]] && ST_UNSET=0; ST_STACK="$stk"
  # A level is one candidate list ended by GS: a directory or word holding GS cannot be stored, so the scope is
  # marked (a later judged record there is refused).
  if [[ "${seg[*]}$C$P" == *"$GS"* ]]; then JOIN_OVER[$sc]=1; return 0; fi
  _stk_levels "$stk"
  local -a L=("${STK_LV[@]}")
  local exact=1 lv
  if [[ "$verb" == dirs ]]; then
    # `dirs -c` clears the stack; an invalid option changes nothing; nothing here moves the shell. bash takes
    # -c / -l / -p / -v one per word, and ±N.
    local clear=0 idx=0
    for ((i = 1; i < n; i++)); do
      w="${seg[$i]}"
      if _stk_unk "$i"; then clear=2; continue; fi
      case "$w" in
        -c) [[ $clear -eq 0 ]] && clear=1 ;;
        -l|-p|-v) ;;
        --) break ;;  # bash ignores the words after it (`dirs -c -- x` clears, `dirs -- -c` does not)
        # An index: bash's number parser also takes blanks and a second sign (`++0`, `-+1`).
        *) if [[ "$w" =~ ^[+-][[:space:]]*[+-]?[0-9]+[[:space:]]*$ ]]; then idx=1; else return 0; fi ;;
      esac
    done
    (( clear == 1 && idx == 1 )) && clear=2  # an index out of range may stop it first: cleared or not
    if (( clear == 1 )); then ST_STACK=""
    elif (( clear == 2 )); then
      ST_STACK=""
      for lv in "${L[@]}"; do _lv_merge "$lv" "$NOSTACK$RS"; ST_STACK+="$LV_OUT$GS"; done
    fi
    return 0
  fi
  # pushd / popd: `-n` (no cd) anywhere before the operand, `--` ends the options, `±N` an index (the last one
  # wins; pushd fails at the first out of range); popd ignores words after `--`. A run-time word is unknown-but-kept.
  local smear=0 opnd="" have_opnd=0
  local -a rots=()
  for ((i = 1; i < n; i++)); do
    w="${seg[$i]}"
    if _stk_unk "$i"; then
      if [[ "$verb" == pushd && $dd -eq 1 || "$verb" == pushd && "$i" -eq $((n - 1)) && -z "$rot" ]]; then
        opnd="$w"; have_opnd=2; break
      fi
      smear=1; break
    fi
    if (( dd == 1 )); then
      opnd="$w"; have_opnd=1
      # `pushd -- -` is still `pushd -`: OLDPWD, refused when it is unset.
      if [[ "$w" == - ]] && (( noc == 0 )); then [[ "$hp" == 0 ]] && return 0; [[ "$hp" == 2 ]] && have_opnd=2; fi
      break
    fi
    case "$w" in
      -n) noc=1 ;;
      --) [[ "$verb" == popd ]] && break; dd=1 ;;
      # `pushd -` goes to OLDPWD; with none, bash refuses and the shell stays (both, when it may be unset).
      # `pushd -n -` pushes the word `-` itself, whatever OLDPWD is.
      -) [[ "$verb" == popd ]] && return 0
         opnd="-"; have_opnd=1
         if (( noc == 0 )); then [[ "$hp" == 0 ]] && return 0; [[ "$hp" == 2 ]] && have_opnd=2; fi
         break ;;
      ''|[!+-]*)
        if [[ "$verb" == popd ]]; then [[ -z "$w" ]] && smear=1 && break; return 0; fi
        opnd="$w"; have_opnd=1; break ;;
      *)
        if [[ "$w" =~ ^[+-][0-9]+$ ]]; then rot="$w"; rots+=("$w")
        elif [[ "$w" =~ ^[+-][[:space:]]*[+-]?[0-9]+[[:space:]]*$ ]]; then smear=1; break  # `+ 1`, `++1`, `-+0`: bash's number parser takes them
        else return 0  # bash: an invalid option or number; the shell stays
        fi ;;
    esac
  done
  # pushd DIR with more words after it: too many arguments, the shell stays (`pushd -n DIR …` ignores them).
  if (( have_opnd == 1 && noc == 0 && i + 1 < n )) && [[ -z "$rot" ]]; then return 0; fi
  local every=""
  if [[ -n "$rot" ]]; then for lv in "${L[@]}"; do _lv_has_nostack "$lv" && { exact=0; break; }; done; fi
  if [[ "$verb" == popd ]] && { (( smear == 1 )) || { [[ -n "$rot" ]] && (( exact == 0 )); }; }; then
    # A run-time popd word (or `''`), or an index on a stack of uncertain depth: bash pops to the top level, drops
    # one level without a cd, or refuses. The shell stays or reaches the top level; level i may become level i+1.
    (( ${#L[@]} > 0 )) || return 0
    local -a sm=()
    for ((k = 0; k < ${#L[@]}; k++)); do _lv_merge "${L[$k]}" "${L[$((k + 1))]-$NOSTACK$RS}"; _lv_cap; sm+=("$LV_OUT"); done
    _stk_pack "$sc" "${sm[@]}"; ST_STACK="$STK_PACKED"
    if (( noc == 0 )); then
      _stk_resolve "${L[0]}" "$C" "$P" "$hp"; _lv_merge "$C" "$RES_OUT"; ST_CWD="$LV_OUT"
      [[ "$hp" != 0 ]] && { _lv_merge "$P" "$C"; ST_PREV="$LV_OUT"; } || ST_PREV="$C"
    fi
    return 0
  fi
  # An index op needs the stack's exact depth: a level that may be missing (NOSTACK) makes it unknown-but-kept.
  if (( smear == 1 )) || { [[ -n "$rot" ]] && (( exact == 0 )); }; then
    # Unknown-but-kept: the shell and every level may be any directory the stack or the shell holds.
    # Each distinct level is resolved once: after one such step every level is the same list.
    local -a parts=("$C") sm=()
    local -A seen=()
    # A literal operand after the run-time word (`pushd $X DIR`, X=-n) may be pushed or entered too.
    local j out b2
    # bash reads one operand: the first literal non-option word after it.
    for ((j = i + 1; j < n; j++)); do
      _stk_unk "$j" && continue
      [[ -n "${seg[$j]}" && "${seg[$j]}" != -* ]] || continue
      w="$(_expand_home "${seg[$j]}")"
      out=""; _rs_items "$C"; for b2 in "${RS_ITEMS[@]}"; do _cd_land "$b2" "$w" 0; done; parts+=("$out")
      break
    done
    for lv in "${L[@]}"; do
      [[ -n "${seen[L$lv]+x}" ]] && continue
      seen[L$lv]=1
      _stk_resolve "$lv" "$C" "$P" "$hp"; parts+=("$RES_OUT")
    done
    _lv_merge "${parts[@]}"; every="$LV_OUT"
    _lv_merge "$every" "$NOSTACK$RS"; _lv_cap
    for lv in "${L[@]}"; do sm+=("$LV_OUT"); done
    # A run-time pushd word may also push one level (a directory, or `-n` before a literal operand).
    [[ "$verb" == pushd ]] && sm+=("$LV_OUT")
    _stk_pack "$sc" "${sm[@]}"; ST_STACK="$STK_PACKED"
    if (( noc == 0 )); then
      ST_CWD="$every"
      if [[ "$hp" != 0 ]]; then _lv_merge "$P" "$C"; ST_PREV="$LV_OUT"; else ST_PREV="$C"; fi
    fi
    return 0
  fi
  local -a LL=("$C" "${L[@]}")
  local nL=${#LL[@]}
  if [[ "$verb" == popd ]]; then
    k=0
    if [[ -n "$rot" ]]; then _stk_ix "$rot" "$nL" || return 0; k=$STK_IX; fi
    (( nL < 2 )) && return 0  # bash: the directory stack is empty; the shell stays
    if (( k == 0 && noc == 0 )); then
      _stk_resolve "${L[0]}" "$C" "$P" "$hp"
      ST_CWD="$RES_OUT"; ST_PREV="$C"; ST_UNSET=0
      _stk_pack "$sc" "${L[@]:1}"; ST_STACK="$STK_PACKED"
      # A pushed `-` with OLDPWD maybe unset: bash refuses (`OLDPWD not set`) and the stack stays as it was.
      if [[ "$hp" != 1 && "$RS${L[0]}" == *"$RS$REL_MARK-$RS"* ]]; then _stk_union "$ST_STACK" "$stk"; ST_STACK="$STK_UNION"; fi
      # A first level that may be missing (NOSTACK), or that pushed `-`: on that path the pop failed and OLDPWD stayed.
      if _lv_has_nostack "${L[0]}" || [[ "$hp" != 1 && "$RS${L[0]}" == *"$RS$REL_MARK-$RS"* ]]; then
        [[ "$hp" != 0 ]] && { _lv_merge "$C" "$P"; ST_PREV="$LV_OUT"; }
        [[ "$hp" != 1 ]] && ST_UNSET=1
      fi
      return 0
    fi
    (( k == 0 )) && k=1  # `popd -n` drops the first stack level; the shell stays
    _stk_pack "$sc" "${L[@]:0:k-1}" "${L[@]:k}"; ST_STACK="$STK_PACKED"
    return 0
  fi
  # pushd
  if [[ -n "$rot" || $have_opnd -eq 0 ]]; then
    if [[ -z "$rot" ]]; then
      (( nL < 2 )) && return 0  # bash: no other directory; the shell stays
      LL=("${LL[1]}" "${LL[0]}" "${LL[@]:2}")
    else
      # bash checks each index as it reads it and refuses at the first out of range; the last one rotates.
      local r
      for r in "${rots[@]}"; do _stk_ix "$r" "$nL" || return 0; done
      _stk_ix "$rot" "$nL"
      LL=("${LL[@]:STK_IX}" "${LL[@]:0:STK_IX}")
    fi
    if (( noc == 1 )); then
      # Rotated without a cd: the shell stays; the stack is the rotated list without its first entry, or (ground
      # truth not taken for this form) as it was: both are kept.
      _stk_pack "$sc" "${LL[@]:1}"; _stk_union "$STK_PACKED" "$stk"; ST_STACK="$STK_UNION"
      return 0
    fi
    _stk_resolve "${LL[0]}" "$C" "$P" "$hp"
    ST_CWD="$RES_OUT"; ST_PREV="$C"; ST_UNSET=0
    _stk_pack "$sc" "${LL[@]:1}"; ST_STACK="$STK_PACKED"
    # A pushed `-` reached with OLDPWD maybe unset: bash refuses and leaves the stack and OLDPWD as they were.
    if [[ "$hp" != 1 && "$RS${LL[0]}" == *"$RS$REL_MARK-$RS"* ]]; then
      _stk_union "$ST_STACK" "$stk"; ST_STACK="$STK_UNION"
      [[ "$hp" != 0 ]] && { _lv_merge "$C" "$P"; ST_PREV="$LV_OUT"; }
      ST_UNSET=1
    fi
    if [[ -z "$rot" ]] && _lv_has_nostack "${L[0]}"; then
      [[ "$hp" != 0 ]] && { _lv_merge "$C" "$P"; ST_PREV="$LV_OUT"; }
      [[ "$hp" != 1 ]] && ST_UNSET=1
    fi
    return 0
  fi
  if (( noc == 1 )); then
    # `pushd -n DIR`: DIR goes on the stack as written, the shell stays.
    local lvl
    if (( have_opnd == 2 )); then lvl="$UNKNOWN_DIR$RS"
    elif [[ "$opnd" == /* ]]; then lvl="$opnd$RS"
    elif [[ "$opnd" == "~" || "$opnd" == "~/"* ]]; then lvl="$(_expand_home "$opnd")$RS"
    elif [[ "$opnd" == "~+" || "$opnd" == "~+/"* || "$opnd" == "~-" || "$opnd" == "~-/"* ]]; then
      # bash expands `~+` (PWD) and `~-` (OLDPWD) when the pushd runs, not when the popd does; the word as
      # written stays a candidate too (quoted, or `~-` with OLDPWD unset, bash keeps it literal).
      local rest="${opnd:2}" b
      lvl="$REL_MARK$opnd$RS"
      if [[ "$opnd" == "~+"* ]]; then _rs_items "$C"
      elif [[ "$hp" != 0 ]]; then _rs_items "$P"
      else RS_ITEMS=()
      fi
      for b in "${RS_ITEMS[@]}"; do
        if [[ "$b" == "$UNKNOWN_DIR"* ]]; then lvl+="$UNKNOWN_DIR$RS"; else lvl+="${b:-$HOOK_CWD}$rest$RS"; fi
      done
    else lvl="$REL_MARK$opnd$RS"
    fi
    _stk_pack "$sc" "$lvl" "${L[@]}"; ST_STACK="$STK_PACKED"
    return 0
  fi
  # `pushd DIR` / `pushd -`: the cd loop computes where it lands; the old directory goes on the stack.
  ST_CWD=""; ST_PREV="$C"; ST_UNSET=0
  _stk_pack "$sc" "$C" "${L[@]}"; ST_STACK="$STK_PACKED"
  if (( have_opnd == 2 )) || [[ -z "$opnd" ]]; then
    # A run-time operand may name no directory, `pushd ''` stays, and `pushd -` with OLDPWD maybe unset may
    # be refused: the stack and OLDPWD may be as they were. The shell too, except for a run-time operand,
    # whose directory stays UNKNOWN_DIR as for any cd (operator ruling R1(iii), 2026-10-10: never the prior dir).
    [[ "$opnd" == - || -z "$opnd" && $have_opnd -eq 1 ]] && ST_CWD="$C"
    _stk_union "$ST_STACK" "$stk"; ST_STACK="$STK_UNION"
    [[ "$hp" != 0 ]] && { _lv_merge "$C" "$P"; ST_PREV="$LV_OUT"; }
    [[ "$hp" != 1 ]] && ST_UNSET=1
  fi
  return 0
}
# _stk_apply <scope> <alt> — after the cd loop's pre-change reading of a pushd / popd / dirs: add bash's step
# (from the state before the record, or before its first form for an alternative form) to it.
_stk_apply() {
  local sc="$1" a="$2"
  (( STK_OFF == 0 )) || return 0
  [[ -n "${STK_B_CWD[$sc]+x}" ]] || return 0
  local bst
  if [[ "${seg[0]}" == cd ]]; then
    # A cd leaves the stack; as an alternative form of a pushd / popd it keeps the stack it started from (a cd's
    # own first form saved none: the stack is unchanged). It sets OLDPWD (the cd loop takes every cd as run),
    # except `cd -` with none (bash refuses).
    local u=0 hp="${STK_B_HASPREV[$sc]}" add=""
    if [[ "$CD_DASH" == 1 ]]; then
      [[ "$hp" != 1 ]] && u=1
      # `cd -`: OLDPWD, or (maybe unset) where it was. The cd loop reads only a first form's `-`.
      [[ "$hp" != 0 && "$a" -eq 1 ]] && add+="${STK_B_PREV[$sc]}"
      [[ "$hp" != 1 ]] && add+="${STK_B_CWD[$sc]}"
    elif [[ "$a" -eq 1 ]]; then _stk_alt_targets "$sc"; add="$ALT_OUT"
    fi
    if [[ -n "$add" ]]; then scope_cwds_var "$sc"; _cd_dedupe "$sc" "$SCOPE_OUT$add"; fi
    if [[ "$a" -eq 1 ]]; then
      if [[ -n "${STK_B_STACK[$sc]+x}" ]]; then stack_var "$sc"; _stk_union "$STACK_OUT" "${STK_B_STACK[$sc]}"; STACKS[$sc]="$STK_UNION"; fi
      unset_var "$sc" && u=1
    fi
    OLDPWD_UNSET[$sc]=$u
    return 0
  fi
  if (( ++STK_OPS > STACK_OPS_CAP )); then STK_OFF=1; JOIN_OVER[0]=1; return 0; fi
  _stk_bst "$sc"; bst="$STACK_OUT"
  _stk_step "${STK_B_CWD[$sc]}" "${STK_B_PREV[$sc]}" "${STK_B_HASPREV[$sc]}" "$bst" "$sc"
  scope_cwds_var "$sc"
  # `pushd DIR` / `pushd -` leave ST_CWD to the cd loop, which reads a later form's `-` not at all and its
  # relative target from the base of the last first-form cd: an alternative form's targets are added from its own base.
  if [[ -z "$ST_CWD" && "$a" -eq 1 ]]; then _stk_alt_targets "$sc"; ST_CWD="$ALT_OUT"; fi
  if [[ -n "$ST_CWD" ]]; then _cd_dedupe "$sc" "$SCOPE_OUT$ST_CWD"; fi
  local -a pl=()
  prev_cwds_var "$sc" && pl+=("$PREV_OUT")
  [[ -n "$ST_PREV" ]] && pl+=("$ST_PREV")
  if [[ ${#pl[@]} -gt 0 ]]; then
    _lv_merge "${pl[@]}"; PREV_CWDS[$sc]="$LV_OUT"
    (( LV_COUNT > JOIN_CAP )) && JOIN_OVER[$sc]=1
  fi
  if [[ "$a" -eq 1 ]] && unset_var "$sc"; then OLDPWD_UNSET[$sc]=1; else OLDPWD_UNSET[$sc]=$ST_UNSET; fi
  if [[ "$a" -eq 1 ]]; then stack_var "$sc"; _stk_union "$STACK_OUT" "$ST_STACK"; STACKS[$sc]="$STK_UNION"
  else STACKS[$sc]="$ST_STACK"; fi
}
_stk_base() {  # _stk_base <scope> — the state before a pushd / popd / dirs / cd's first form, for _stk_apply
  local sc="$1"
  (( STK_OFF == 0 )) || return 0
  scope_cwds_var "$sc"; STK_B_CWD[$sc]="$SCOPE_OUT"
  # hasprev: 1 OLDPWD set, 2 maybe unset, 0 unset.
  if prev_cwds_var "$sc"; then
    STK_B_PREV[$sc]="$PREV_OUT"; STK_B_HASPREV[$sc]=1
    unset_var "$sc" && STK_B_HASPREV[$sc]=2
  else STK_B_PREV[$sc]=""; STK_B_HASPREV[$sc]=0; fi
  # A cd leaves the stack, so its base is read only when an alternative form needs it (the scope's stack then).
  if [[ "${seg[0]}" == cd ]]; then unset 'STK_B_STACK[$sc]'; else stack_var "$sc"; STK_B_STACK[$sc]="$STACK_OUT"; fi
}
_stk_bst() {  # _stk_bst <scope> — the stack before the record's first form, in STACK_OUT (a cd's: the scope's own now)
  if [[ -n "${STK_B_STACK[$1]+x}" ]]; then STACK_OUT="${STK_B_STACK[$1]}"; else stack_var "$1"; fi
}
# _stk_alt_targets <scope> — where an alternative form's cd / pushd operand lands from the state before the first
# form, in ALT_OUT: `-` OLDPWD (and where it was, OLDPWD maybe unset); a literal target through _cd_land; a run-time
# one nothing (the cd loop's UNKNOWN_DIR stands).
_stk_alt_targets() {
  local sc="$1" b out=""
  ALT_OUT=""
  [[ $tunk -eq 0 ]] || return 0
  # The cd loop already read a literal target from this base when its last first-form base is this one.
  [[ "$target" != - && "${CD_BASE[$sc]-}" == "${STK_B_CWD[$sc]}" ]] && return 0
  if [[ "$target" == - ]]; then
    [[ "${STK_B_HASPREV[$sc]}" != 0 ]] && out+="${STK_B_PREV[$sc]}"
    [[ "${STK_B_HASPREV[$sc]}" != 1 ]] && out+="${STK_B_CWD[$sc]}"
  else
    _rs_items "${STK_B_CWD[$sc]}"
    for b in "${RS_ITEMS[@]}"; do
      if [[ $sw -eq 1 ]]; then _cd_land_sw "$b"; else _cd_land "$b" "$target" "$cdP"; fi
    done
  fi
  ALT_OUT="$out"
}

if [[ $EXTRACTED -eq 1 ]]; then
  idx=0
  while [[ $idx -lt ${#FIELDS[@]} ]]; do
    n="${FIELDS[$idx]}"
    [[ "$n" =~ ^[0-9]+$ ]] || break
    sc="${FIELDS[$((idx + 1))]:-0}"
    SEG_UNKNOWN=""
    SEG_RP=""
    SEG_HINT=""
    sw=0
    # `,#<base64>` closes the `@` list (CD TARGET COMPLETED AT RUN TIME): cut it first; the PATH
    # HINTS payload `,%<base64>` sits just before it.
    if [[ "$sc" == *#* ]]; then SEG_RP="${sc#*#}"; sc="${sc%%#*}"; sc="${sc%,}"; fi
    if [[ "$sc" == *%* ]]; then SEG_HINT="${sc#*%}"; sc="${sc%%"%"*}"; sc="${sc%,}"; fi
    if [[ "$sc" == *@* ]]; then SEG_UNKNOWN=",${sc#*@},"; sc="${sc%%@*}"; fi
    alt=0
    if [[ "$sc" == *+ ]]; then alt=1; sc="${sc%+}"; fi
    # TOO MANY READINGS (brief 2, 2026-10-14, operator F5): a body whose pasted variable values make more
    # readings than the extractor walks leads the stream as a record of no words whose scope ends in `!`.
    # Any of the dropped readings may be the destructive one, so the command is refused (fail closed).
    # STEP BUDGET (2026-11-01): the extractor stopped before the end of the command, `!!`.
    if [[ "$sc" == *'!!' ]]; then
      SEGMENT="(a command past the guard's step budget)" HEAD_KIND="" HEAD_WORD=""
      BLOCK_REASON="a command that takes more steps to read than this guard allows, so what it runs could not all be judged — split the call into smaller commands, or write out what it evals"
      _emit_block
    fi
    if [[ "$sc" == *'!' ]]; then
      SEGMENT="(a shell string whose pasted variable values make too many readings)" HEAD_KIND="" HEAD_WORD=""
      BLOCK_REASON="a shell string the outer shell fills in from variables whose values combine into more readings than this guard walks, so the command that runs cannot be judged — paste fewer values, or write the commands out"
      _emit_block
    fi
    f0=$((idx + 2))
    idx=$((idx + n + 2))
    # CDPATH (brief 5): the extractor's `^cdpath` record lists every entry the string gives CDPATH.
    if [[ "$sc" == '^cdpath' ]]; then
      for ((k = 0; k < n; k++)); do CDPATH_ENTRIES+=("${FIELDS[$((f0 + k))]}"); done
      continue
    fi
    if [[ $n -eq 0 && "$sc" == *'<'* ]]; then
      if (( ++JOIN_RECS > JOIN_RECS_CAP )); then JOIN_OVER[0]=1; continue; fi
      _join_scopes "${sc%%<*}" "${sc#*<}"
      continue
    fi
    [[ $n -gt 0 ]] || continue
    # Only a cd-family record, a record whose first non-empty word names git, or one whose word 0 is
    # completed at run time can change state or be judged (inspect_segment returns at once for any
    # other, in every directory). The rest are skipped before any per-record slice or directory
    # lookup: a bash array slice walks from the array's head, so slicing every record of a
    # record-dense string was quadratic and took the hook past its timeout (brief 1 pass 35; brief
    # 2026-10-14-git-guard-per-record-loop-fails-open-on-record-dense-input). Indexed reads in order
    # are cheap.
    w0="${FIELDS[$f0]}"
    # MISSING DIRECTORY: only a command overriding core.hooksPath reads RETARGETS.
    if [[ $CMD_HP_ANY -eq 1 && ( "$w0" == ln || "$w0" == cp || "$w0" == mv || "$w0" == rsync ) && "$SEG_UNKNOWN" != *",0,"* ]]; then
      seg=()
      for ((k = 0; k < n; k++)); do seg+=("${FIELDS[$((f0 + k))]}"); done
      _rt_files "$sc" "${seg[@]}"
      continue
    fi
    # A lone word completed at run time names no subcommand: inspect_segment returns at once too.
    [[ $n -eq 1 && "$w0" != "cd" && "$w0" != "pushd" && "$w0" != "popd" && "$w0" != "dirs" && "$SEG_UNKNOWN" == *",0,"* ]] && continue
    if [[ "$w0" != "cd" && "$w0" != "pushd" && "$w0" != "popd" && "$w0" != "dirs" && "$SEG_UNKNOWN" != *",0,"* ]]; then
      k=0
      while [[ $k -lt $n && -z "${FIELDS[$((f0 + k))]}" ]]; do k=$((k + 1)); done
      [[ $k -lt $n ]] && _is_git_word "${FIELDS[$((f0 + k))]}" || continue
    fi
    seg=()
    for ((k = 0; k < n; k++)); do seg+=("${FIELDS[$((f0 + k))]}"); done
    # A scope (or an ancestor) marked JOIN_OVER (past JOIN_CAP, STACK_OPS_CAP, JOIN_RECS_CAP or DIR_READS_CAP, or a
    # stack command meeting GS, 0x1A, in its words or directories: _stk_step): every later record there that reaches
    # judgement (a git command, or a command of two or more words whose first word is completed at run time) is
    # refused whatever its directory, and a join from it marks the scope it joins, so no later directory change
    # there is worth reading (reading it is what made the command slow).
    if [[ ${#JOIN_OVER[@]} -gt 0 && ( "${seg[0]}" == cd || "${seg[0]}" == pushd || "${seg[0]}" == popd || "${seg[0]}" == dirs ) ]] && _join_over "$sc"; then continue; fi
    # DIRECTORY STACK: `dirs` moves only the stack.
    if [[ "${seg[0]}" == "dirs" ]]; then
      # DIRECTORY READS: a `dirs` step reads every candidate's stack.
      scope_cwds_var "$sc"; _dr_count "$SCOPE_OUT"
      if _dir_reads_add "$DR_N"; then continue; fi
      [[ $alt -eq 1 ]] || _stk_base "$sc"
      _stk_apply "$sc" "$alt"
      continue
    fi
    if [[ "${seg[0]}" == "cd" || "${seg[0]}" == "pushd" || "${seg[0]}" == "popd" ]]; then
      [[ $alt -eq 1 ]] || _stk_base "$sc"
      CD_DASH=0
      # cd [-L|-P|-e|-@]… [--] [dir]: no dir = $HOME; `cd -`, `popd` and a bare
      # `pushd` go back to the scope's previous directory (OLDPWD, tracked from the
      # last cd in this scope; unknown before it, so the scope stays where it is).
      ci=1
      cdP=0
      while [[ $ci -lt $n && "${seg[$ci]}" =~ ^-[LPe@]+$ ]]; do
        o="${seg[$ci]//[e@-]/}"; [[ -n "$o" ]] && { [[ "${o: -1}" == P ]] && cdP=1 || cdP=0; }
        ci=$((ci + 1))
      done
      [[ "${seg[$ci]:-}" == "--" ]] && ci=$((ci + 1))
      target="${seg[$ci]:-}"
      # A target word completed at run time (CD TARGET COMPLETED AT RUN TIME): with a
      # rev-parse descriptor it is evaluated per candidate dir below; without one every
      # candidate becomes UNKNOWN_DIR — never the empty-target `$HOME` branch.
      tunk=0
      [[ "${seg[0]}" != "popd" && $ci -lt $n && -n "$SEG_UNKNOWN" && "$SEG_UNKNOWN" == *",$ci,"* ]] && tunk=1
      # STATE WORDS: `~+`, `~-`, `~name`, `$PWD`, `$OLDPWD` (and a rest) land where bash's directory state or the
      # user's home puts them (_cd_land_sw), never as a relative word or UNKNOWN_DIR.
      if [[ "${seg[0]}" != "popd" && $ci -lt $n ]] && _sv_kind "$target" "$tunk"; then
        sw=1 tunk=0
        _sw_prevs "$sc" "$alt"
      fi
      CD_SEEN=1
      rp=0
      if [[ $tunk -eq 1 && -n "$SEG_RP" ]] && _rp_decode "$ci"; then rp=1; fi
      # PATH HINTS: an unknown target whose directory the extractor names stays UNKNOWN_DIR for
      # every arm but carries its candidates for the core.hooksPath rule.
      hinted=0
      if [[ $tunk -eq 1 && $rp -eq 0 ]] && _hint_paths "$ci"; then hinted=1; fi
      if [[ $tunk -eq 0 ]]; then
        [[ "${seg[0]}" == "popd" || ( "${seg[0]}" == "pushd" && -z "$target" ) ]] && target="-"
        [[ -n "$target" ]] || target="$HOME"
        if [[ "$target" == "-" ]]; then
          # DIRECTORY READS: `cd -`, `popd` and a bare `pushd` read the whole list too.
          scope_cwds_var "$sc"; _dr_count "$SCOPE_OUT"
          if _dir_reads_add "$DR_N"; then continue; fi
          if [[ $alt -eq 0 ]]; then
            cur="$(scope_cwds "$sc")"
            # Through _cd_dedupe: a joined previous directory may hold many candidates (codex review 4).
            if prev_cwds_var "$sc"; then _cd_dedupe "$sc" "$PREV_OUT"; else SCOPE_CWDS[$sc]="$cur"; fi
            PREV_CWDS[$sc]="$cur"
          fi
          CD_DASH=1
          _stk_apply "$sc" "$alt"
          continue
        fi
        [[ $sw -eq 1 ]] || target="$(_expand_home "$target")"
      fi
      if [[ $alt -eq 0 ]]; then
        CD_BASE[$sc]="$(scope_cwds "$sc")"
        PREV_CWDS[$sc]="${CD_BASE[$sc]}"
        out=""
      else
        out="${SCOPE_CWDS[$sc]-}"
      fi
      mapfile -d "$RS" -t bases <<<"${CD_BASE[$sc]:-$RS}"
      # DIRECTORY READS: counted before any base is read; past the cap the record is skipped.
      nb=${#bases[@]}; [[ $nb -gt 0 && "${bases[nb-1]}" == $'\n' ]] && nb=$((nb - 1))
      if _dir_reads_add "$nb"; then continue; fi
      for b in "${bases[@]}"; do
        [[ "$b" == $'\n' ]] && continue
        if [[ $sw -eq 1 ]]; then _cd_land_sw "$b"; continue; fi
        if [[ $tunk -eq 1 && $rp -eq 0 ]]; then
          if [[ $hinted -eq 1 ]]; then
            for hp in "${HINT_PATHS[@]}"; do
              if [[ "$hp" == /* ]]; then out+="$UNKNOWN_DIR$HINT_SEP$hp$RS"
              elif [[ "$b" == "$UNKNOWN_DIR$HINT_SEP"* ]]; then out+="$b/$hp$RS"
              elif [[ "$b" == "$UNKNOWN_DIR"* ]]; then out+="$UNKNOWN_DIR$RS"
              else out+="$UNKNOWN_DIR$HINT_SEP${b:-$HOOK_CWD}/$hp$RS"
              fi
            done
          else
            out+="$UNKNOWN_DIR$RS"
          fi
          continue
        fi
        if [[ $rp -eq 1 ]]; then
          if [[ "$b" == "$UNKNOWN_DIR"* ]]; then
            out+="$UNKNOWN_DIR$RS"
          elif rpdir="$(_rp_eval "${b:-$HOOK_CWD}")"; then
            out+="$rpdir$RS"
          else
            out+="$UNKNOWN_DIR$RS"
          fi
          continue
        fi
        _cd_land "$b" "$target" "$cdP"
      done
      # De-duplicated, and bounded as a join is (JOIN_CAP): a CDPATH entry or alternative forms per
      # candidate multiply the list (`CDPATH=/; cd tmp; cd tmp; …` doubled it per cd).
      _cd_dedupe "$sc" "$out"
      _stk_apply "$sc" "$alt"
      continue
    fi
    # Split on RS by parameter expansion: no command substitution or here-string per record (brief 1
    # pass 36: ~0.85 ms a record, so thousands of run-time-headed records crossed the hook timeout).
    scope_cwds_var "$sc"
    cwds=()
    rest="$SCOPE_OUT"
    while [[ -n "$rest" ]]; do cwds+=("${rest%%"$RS"*}"); [[ "$rest" == *"$RS"* ]] && rest="${rest#*"$RS"}" || rest=""; done
    # DIRECTORY READS: counted before any directory is judged; past the cap the JOIN_OVER refusal below applies.
    # DR_W is 8 when CMD_ENV_HOOKSPATH is 1 (tests near the top: the text, or every extracted word joined
    # (EXPANDED WORDS), holds a `GIT_CONFIG_(PARAMETERS|COUNT|KEY_n|VALUE_n)=` (or `+=`) substring and "core.hookspath", any case) or this record's
    # words contain "hookspath" (any case); else 1. An override runs the MISSING DIRECTORY lookups per directory,
    # about 4 ms against 0.3–0.6 for another record; neither test tells an override from a mention
    # (`--grep=hooksPath`).
    DR_W=1
    [[ $CMD_ENV_HOOKSPATH -eq 1 || "${seg[*],,}" == *hookspath* ]] && DR_W=8
    # STATE WORDS: each `~+` / `~-` / `~name` / `$PWD` / `$OLDPWD` word is judged as bash fills it, once per OLDPWD
    # reading (SW_P; every `~-` / `$OLDPWD` word of one command takes the same one) per directory, and as written too
    # when its prefix is also written quoted (sw_lit).
    swi=() SWK=() SWR=() SWH=() sw_lit=0 sw_old=0
    if [[ "${seg[*]}" == *[~P]* ]]; then
      for ((k = 0; k < n; k++)); do
        u=0; [[ "$SEG_UNKNOWN" == *",$k,"* ]] && u=1
        [[ "${seg[$k]}" == '~'* || ( $u -eq 1 && "${seg[$k]}" == '$'* ) ]] || continue
        _sv_kind "${seg[$k]}" "$u" || continue
        swi+=("$k"); SWK[$k]="$SW_KIND"; SWR[$k]="$SW_REST"; SWH[$k]="$SW_HOME"
        (( SW_LIT == 0 )) || sw_lit=1
        [[ "$SW_KIND" == minus || "$SW_KIND" == oldpwd ]] && sw_old=1
      done
    fi
    SW_P=("$SV_NONE")
    if [[ ${#swi[@]} -gt 0 && $sw_old -eq 1 ]]; then _sw_prevs "$sc" 0; SW_P=("${SW_PREVS[@]}"); fi
    nvar=1
    [[ ${#swi[@]} -gt 0 ]] && nvar=$(( ${#SW_P[@]} + sw_lit ))
    _dir_reads_add $(( ${#cwds[@]} * nvar )) "$DR_W" || :
    if [[ ${#JOIN_OVER[@]} -gt 0 ]] && _join_over "$sc"; then
      SEGMENT="${seg[*]}" HEAD_KIND="" HEAD_WORD=""
      BLOCK_REASON="a command that may run git, after shell code whose directories it cannot follow (more than 64 possible directories, more than 32 readings of directory-stack commands, more than 16 join records, each a stretch bash may skip or a set of alternative readings such as an eval's joined back, reads of commands in possible directories past the first beyond the guard's budget, or a directory-stack command meeting the control character 0x1A in its words or directories) — run the cd and the command as separate calls"
      _emit_block
    fi
    for RUNNING_CWD in "${cwds[@]}"; do
      [[ "$RUNNING_CWD" == $'\n' ]] && continue
      if [[ ${#swi[@]} -eq 0 ]]; then run_segment "${seg[@]}"; continue; fi
      su0="$SEG_UNKNOWN"
      for p in "${SW_P[@]}"; do
        segv=("${seg[@]}"); su="$su0"
        for k in "${swi[@]}"; do
          SW_KIND="${SWK[$k]}" SW_REST="${SWR[$k]}" SW_HOME="${SWH[$k]}"
          _sv_val "$RUNNING_CWD" "$p"
          case "$SV_STATE" in
            path|empty) segv[$k]="$SV_VAL"; su="${su//,$k,/,}" ;;
          esac
        done
        SEG_UNKNOWN="$su"
        run_segment "${segv[@]}"
      done
      SEG_UNKNOWN="$su0"
      (( sw_lit == 0 )) || run_segment "${seg[@]}"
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
