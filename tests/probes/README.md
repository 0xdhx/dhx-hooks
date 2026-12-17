# tests/probes/

Probe scripts that back the **"Probe evidence"** pointers in `docs/decisions.md` and the closed rows in `docs/backlog.md`.

## Convention

A **probe** is a one-shot validator written alongside a decision to prove that the implementation does what the decision says it does. Once committed, a probe becomes a **regression test**: it ran green when the code was written, and a future regression will flip assertions to red.

Naming: `probe-<subject>.{sh,js}`. Use whichever language the subject lives in (probes for Node code → `.js`, probes for bash hooks → `.sh`). Mixed-surface probes pick the language that exercises the composition point.

Top-of-file comment should state:
1. What invariant / behavior this probe exercises.
2. Which `docs/decisions.md` row or architectural invariant it backs.
3. How to run it (`node tests/probes/probe-foo.js` or `bash tests/probes/probe-foo.sh`).

Output: one line per assertion with `OK ` / `FAIL` prefix, ending with a `N passed, M failed` summary. Exit non-zero on any failure so CI can gate on the run.

## Stdout-detachment for D-state-capable syscalls

Any probe invoking `sync`, `fsync`, `dd`, or a syscall that can enter uninterruptible kernel sleep (D state) **MUST redirect stdout, not just stderr**: `>/dev/null 2>&1`, never `2>/dev/null` alone.

**Failure mode** (observed 2026-05-15 — see `docs/decisions.md` 2026-05-15 sync-fd-leak row and commits `16b129d` / `cc932a6`): two probes ran `sync 2>/dev/null` inside a pre-commit hook whose stdout was piped to `tail -20` via the `git commit … | tail -20` wrapper. Under multi-CC-session I/O pressure, `sync` entered D state. The probe's `timeout 30` killed the probe process, but the orphaned `sync` (PPID=1, **unkillable** — D state ignores SIGKILL) survived holding fd 1 on the inherited pipe. `tail` blocked forever waiting for EOF; each commit retry seeded another orphan; 4 accumulated before diagnosis.

**Rule:**

- Don't use `sync` / `fsync` in probes unless you can prove it's load-bearing. `wait $PID` ensures writer subprocesses exited; POSIX read-after-write within the same OS makes subsequent reads see those writes regardless of disk flush.
- If a D-state-capable syscall IS load-bearing: `cmd >/dev/null 2>&1` minimum. **`timeout` does NOT bound wall time on D-state processes** — SIGTERM is queued but ignored; `timeout`'s `wait` blocks on actual exit, not signal dispatch.
- Diagnostic recipe when `git commit … | tail -N` hangs without output: `readlink /proc/<tail_pid>/fd/0` reveals the pipe inode; iterating `/proc/*/fd/*` for that inode lists every writer-side holder.

## Liveness guards for absence and equality assertions

An assertion that tests for the **absence** of a token, or the **equality** of two reads, is satisfied by a harness that produced **nothing**. Both report OK in precisely the situation where they can tell you least: the binary under test never ran.

**Failure mode** (found 2026-09-15 by `probe-health-lane-scoping.sh` auditing its own assertions, after the close-gate reviewer separately found that a recorded negative-control recipe could not red the assertion it named). Two cases in that file:

- an absence case rendered the statusline and grepped for a token, failing only when one was **present** — so a missing wrapper, a dead node spawn, or a `$WRAPPER` resolving outside the repo left an empty render that contained no token, and the assertion held;
- an equality case compared a helper's before/after output, where the helper echoed `ABSENT` for a file that was not there — so against a producer that wrote no file at all the comparison was `ABSENT == ABSENT`.

Both were confirmed by replacing the producer with `/bin/true`: of twenty-one assertions, those two were the **only** ones that still claimed success.

**Rule:**

- **Prove the subject ran before judging what it produced.** Capture the rc and require non-empty output, then branch — and report a dead harness as a `PROBE ERROR`, never as a satisfied assertion. `probe-health-lane-scoping.sh`'s `render_live()` is the reference shape.
- **Compare against a literal, not against another read of the same surface**, wherever the fixture makes the expected value knowable. `chk … "$got" "undefined"` cannot pass on an empty read; `chk … "$after" "$before"` can. Where the self-comparison is the thing being asserted, anchor the before-value on a literal first.
- **A sentinel like `ABSENT` is a value, not an error.** Any helper that substitutes one for a missing file has made its callers' equality checks vacuous by default; guard at each call site, or return a distinguishable rc.
- **Negative controls are the test of the test.** An assertion that stays green when the surface it covers is broken is decoration. Run each new assertion against a deliberately broken subject and record which one reddened — that recording is the artifact, and it has caught an assertion authored so that both sides read the same value and it passed its own control.

## Fixture setup is load-bearing — gate it, and build it in the parent shell

Probes run `set -uo pipefail` **without** `-e` (D-25: they count past a failing assertion), so a
failed setup step does not stop them. `t=$(mktemp -d)` failing leaves `t` empty; `cd ""` returns 0
and stays put; `git -C ""` means the current directory. The pre-commit tier runs probes from the repo
root, so an unchecked fixture writes into the **real repo**.

**Failure mode** (swept and reproduced 2026-09-25 on dirty `git clone --shared` clones under `bwrap`;
never fired on the live repos). With `/tmp` read-only or the per-lane `TMPDIR` gone, 12 probes committed
peer work on `main` under a probe identity, wrote `user.email` into the repo's local git config, or ran
a real `npm install` in it; 9 more passed a check for the wrong reason (an absent link counted like a
repointed one, two empty snapshots compared equal). `docs/decisions.md` 2026-09-25, "Probe fixture
setup is gated".

**Rule:**

- **Gate every temp-dir assignment right after it**, the `d865fff5` shape:
  `t=$(mktemp -d)` then `[[ -n "$t" && -d "$t" ]] || { echo "FAIL fixture setup: …"; exit 1; }`,
  or guard the line itself: `t=$(mktemp -d) || exit 1` — but never `local t=$(mktemp -d) || exit 1`,
  where `local`'s own status masks mktemp's and the guard never fires. "Right after" is checked:
  the first test of the variable must sit within the next 3 code lines and must **stop** on failure
  (`|| … exit/return`, or an `if … then` that exits); a test that only feeds an `&&` chain, or a
  cleanup loop's `[ -d "$d" ] && rm -rf "$d"`, is not a gate. A gate is accepted for what it
  *proves*: `[[ E ]] || exit` with E a pure `&&` conjunction holding a *present*-test of the variable
  (`-d`; for a mktemp result `-n` too), or `if [[ E ]]; then … exit` with E a pure `||` disjunction
  holding a *missing*-test (`! -d`; `-z` for mktemp). `[[ ! -d "$t" ]] || exit 1` exits when setup
  worked; `[[ -n "$X" || -d "$X" ]] || exit 1` lets a printed-but-missing path through; both fail.
  The first line that uses the variable must be the gate (a `trap` naming it is fine), and the stop
  must be an `exit` that runs: `|| exit 1`, `|| { echo "FAIL …"; exit 1; }`, or an `if` whose
  then-branch exits — not `return` (the caller carries on), not an exit in the else-branch or in a
  quoted message. In `[ ]` quote the variable: `[ -d $X ]` with `X` empty is `[ -d ]`, which is true. Two dirs gated jointly further down
  mark the first assignment `# mktemp-gate: <why>`. A staged lint enforces this on added lines
  (`verify-hook-patterns.sh`, `lint_probe_mktemp_gates`), and `probe-mktemp-gates-whole-tree.sh`
  runs the same checker over every line of every probe on each tier run (zero ungated sites since
  2026-09-25).
- **Before any `git config` / `add` / `commit` in a scratch repo, prove it is its own toplevel:**
  `[[ "$(git -C "$t" rev-parse --show-toplevel 2>/dev/null)" == "$(cd "$t" && pwd -P)" ]]`.
- **A function that builds a fixture sets an out-var; it is never called as `X=$(fn)`.**
  `sandbox T` with `printf -v "$1" '%s' "$t"` inside. Inside `$( )` the builder is a subshell: its
  gate's `exit 1` stops only the subshell, the caller carries on with an empty `X`, a FAIL line echoed
  there is captured into `X` rather than shown, and `TMPS+=("$t")` is discarded, so the sandbox also
  leaks (60 leaked dirs from one run of 20 probes, measured 2026-09-25). Name the builder's own locals
  so they cannot shadow the caller's variable (`local _fx`, not `local t`, when callers pass `t`;
  prefix them per builder, `_bt_o`, when callers pass names like `_o`): `printf -v` writes the
  innermost variable of that name, so a shadowed out-var silently stays empty.
  Since 2026-09-26 the staged lint **blocks** this shape on every path, SKIP branches included:
  `$(fn …)` where `fn` runs mktemp — directly, or through a same-file or `lib/` callee — fails at
  commit, even for a scratch file the function deletes. The function bodies come from bash itself
  (`bash -n`, then `declare -f` in a restricted shell), not from a text reader, and the lint reads
  the staged blob; every probe is re-checked when a `lib/*.sh` is staged. Recurrence is the reason:
  18 such builders landed between 2026-05-07 and 2026-09-25, eight of them in its last two weeks.
  `scripts/audit-probe-fixtures.sh` (daily, via cross-repo `dhx-selftest`) is the behavioural half:
  it traces every probe and flags a probe-source mktemp whose function frame never ran at subshell
  depth 0, or ran at depth ≥ 2. `probe-fixture-setup-gates.sh` guards the 12 hazard probes on every
  tier run.
- **A helper that creates directories, called as `X=$(fn …)`, is gated in the probe's own shell**,
  more strictly than a mktemp assignment: `X=$(mkfixture a)` on a line of its own, then EXACTLY
  `[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfixture a"; exit 1; }` (or `|| exit 1`)
  as the next statement. Nothing may use `$X` first, not even later on the site's own line
  (`X=$(fn); cd "$X"` runs the `cd` before the gate). The lint reads bash's canonical parse, so the
  site and its gate must run in the probe's own shell — not inside `( )`, a pipe, `&` or a coproc,
  where the gate's `exit` would stop that instead — and a function holding one must run in the
  probe's own process wherever it is called (`setup`, `if setup`, `X=$(setup)` gated in turn: yes;
  `( setup )`, `setup | cat`: no). A file may not redefine `exit` (a function named exit,
  `expand_aliases`, `enable`, `extdebug`). Which helpers count is decided closed-world: the word
  `mkdir` anywhere in the helper or a callee (`env mkdir`, `xargs mkdir`, `bash -c "mkdir …"`), ANY
  command word only known at run time (`"$HOOK"`, `"$bin"`, `"${BW[@]}"`, `"$@"`, `m${K}dir`, a glob,
  a brace expansion), `eval`, or
  `sh -c` of a spliced string. A helper like that which prints text rather than a path marks each
  call `# mkdir-gate: prints <what>`; `DHX_BUILDER_WHY=1` names the clause that flagged it. The
  lint reads every file a probe sources (resolving `$(dirname "$0")`, `$(cd … && pwd)` and
  variables assigned once) so their helpers count too; a source it cannot resolve to a tracked
  file — outside the repo, generated at run time, an argument — needs `# mkdir-gate: <why>` on
  its line. A top-level `eval`, a `command_not_found_handle` and trap inheritance (`set -T`,
  `set -E`, `declare -t`) are refused outright. Inside `$( )` a failed `mkdir` is invisible: a helper that prints its path anyway hands back
  a directory that does not exist (the caller's `cd` fails and the probe carries on in the repo), and
  one that prints only on success hands back an empty string (`git -C ""` is the repo). A helper
  that returns something other than a directory path marks the call `# mkdir-gate: <why>`. The staged
  lint blocks an ungated site, a `$(fn` that is not assigned, and a `$(` split across lines; 199 such
  sites in 21 probes were gated on 2026-09-26. Build under a probe-owned mktemp root: the daily
  audit's traced pass reds a `$( )` helper whose mkdir lands anywhere else, and its pass M makes
  every probe-shell mkdir fail and reds a probe that then exits 0 without a SKIP or writes into its
  clone. An unchecked `mkdir` at top level is the same defect as an ungated mktemp: gate it.
- **A probe asserts something, or says it skipped.** One that prints `0 passed, 0 failed` and exits 0
  is counted as a pass while checking nothing; the audit reds any probe that exits 0 under its
  failed-mktemp pass with neither an assertion line nor a line starting `SKIP` (two scaffold probes
  that had done so since 2026-04-19 were deleted 2026-09-25). A probe that cannot measure in the
  environment it runs in — no `claude` on `PATH`, no `CLAUDE_CODE_SESSION_ID`, as under the daily
  systemd unit — prints `SKIP <why>` before any fixture and exits 0; the audit counts it as a
  `skip` and names it on its verdict line every run, so an unmeasured probe is never read as green.
  A SKIP printed after a mktemp the audit traced is still a swallowed setup, and still RED.
- **Prove the fixture has the shape the arm names**, not just that its directory exists: the link
  resolves where the arm says, the tool is absent from the PATH that claims to lack it, the file the
  control needs is really there. A fixture that cannot be made is a `FAIL fixture setup` naming it —
  never PASS, and not SKIP (a `chmod 000` that root ignores reds `probe-skill-pressure.js`; the
  2026-09-25 close review refuted the SKIP form). SKIP is for a *tool* the probe can do without, such
  as no usable bwrap, and the capability check must use the exact flags the run uses.

`scripts/run-probes.sh` also refuses to start the tier when `mktemp -d` fails under `$TMPDIR` or under a
literal `/tmp` template. That covers the tier as a whole; the per-probe gates cover a probe run by hand
and a root that fails after the preflight.

## A width assertion measures the wording, not the fixture root

A reason that names a fixture path inherits the caller's `$TMPDIR` length. Measured raw, a
76-column cell measures the session that ran it: a lane `TMPDIR` (`/tmp/claude-lane-<pid>`) redded
`probe-cold-return-gate.sh` `[2]` on 2026-10-14, and `probe-shell-commands.js` reds its two width
cells from a `TMPDIR` of about 40 characters. A red from that blocks every probe-touching commit from
the affected session, and check #8d refuses `DHX_RED_COMMIT` for it as an inherited red. Before
measuring, replace each fixture root with a short placeholder (`/T`), as given and realpath'd. The
replacement only shortens lines, so a line that is long for its own wording still reds. If the
production path is itself wider than the ceiling, the emitter should put it alone on its own line,
and the probe should assert that layout (`[2] stage path sits alone on its own line`) instead of
exempting the path silently. To check a probe, run it under `TMPDIR=/tmp` and under an 80-character
`TMPDIR`. Results that differ mean the cell depends on `TMPDIR`.

## A guard has two layers, and either can be a spelling

The section above says run a negative control. This one is the gap *past* it: on **2026-09-17 three
guard assertions in this repo were found hollow on the same day, every one of them green, every one
with a passing positive control, and not one caught by its own author.** They failed in two distinct
places, and the negative control each author had actually run could not reach either.

**The tooth** is the assertion that fires when the guarded thing is wrong. **The net** is whatever
decides which things the tooth is applied to. Both are code, both can be an enumeration or a
spelling, and a hollow net is worse than a hollow tooth — an unguarded case does not fail, it is
never looked at.

The three measured cases:

| | layer | what was asserted | what slipped through |
|---|---|---|---|
| `probe-hermetic-tier-no-tree-writes.sh` | tooth | the discriminator *mentions* `DHX_PROBE_HERMETIC` | an **inverted** guard (`== "0"`) — the token is still on the line, so the grep still matched |
| `probe-drift-detection.js` [19e] | tooth | a hardcoded list of bystander filenames survives the sweep | an unanchored `/\.log/` instead of `/\.log(\.1)?$/` — no name in the list carried both the `drift-debug-` prefix and a non-terminal `.log`, so it passed **all ten** arms |
| `probe-hermetic-tier-no-tree-writes.sh` | net | discovery via `grep -l 'PROBE_DIR="${XDG_RUNTIME_DIR'` | the brace-free `$XDG_RUNTIME_DIR` form — an ordinary way to write it, and the probe was **invisible**, not uncaught |

**Rule — three checkable questions, asked of the assertion, not of the subject:**

- **Would an INVERTED guard pass this, not just a deleted one?** Deletion is the mutation everyone
  reaches for and the easiest to catch. Inversion keeps every token, symbol and structure in place
  and changes only the sense. If the assertion greps for a name, inversion beats it by construction.
  Assert the **behaviour the guard produces** — that the subject *says* it ignored the latch, that
  the predicate *deleted exactly this set* — never that the guard's vocabulary is present.
- **What decides the set this is applied to, and is that a mechanism or a spelling?** Net on the
  thing that cannot be avoided (you cannot build the latch without referencing `XDG_RUNTIME_DIR`;
  you cannot match a filename without a prefix and a suffix), then require each candidate to
  classify itself. **Fail closed:** a candidate with no discriminator is a red for a human to
  triage, never a silent pass. Going fail-closed cost almost nothing in both repairs — the
  populations were four probes and two predicate dimensions.
- **If a new instance were added tomorrow, spelled differently, would it be RED or INVISIBLE?** A
  `COUNT >= 1` check on a discovery net only catches *total* discovery failure; two of three
  matching leaves the third unguarded and green. Prefer a generated set (cross-product the
  dimensions) or an asserted count over a list someone must remember to extend.

**Two disciplines for the mutation run itself**, both of which caught something the same day:

- **Assert each mutant differs from the base by exactly one hunk** before reading any result, and
  **re-run that assertion over the WHOLE set every time the base moves** — not just for the mutants
  you added. This failed twice in one session. First: a table built from mutants generated at
  different times attributed one arm's catch to seven mutations it had nothing to do with. Then,
  after the rule was written down, adding a feature and rebuilding only the three NEW mutants left
  the older nine stale against the new base, and they each carried two differences again. Both times
  the tell was the same impossible pattern — a mutation in one subsystem appearing to break an
  unrelated one (a sweeper-predicate mutation "breaking" rotation; a dedupe mutation "breaking" an
  archive round-trip). `diff` every mutant against a pristine base and print the hunk count as part
  of the run; do not trust your memory of which ones you regenerated.
- **Run the NULL mutant first.** An unmutated copy must come back fully green. A harness that
  *crashes* emits **no FAIL lines at all**, which reads identically to "every mutant survived" — a
  nine-row table of `*** SURVIVED ***` was printed from a harness with a JavaScript identifier
  collision, and only the NULL run distinguished the two.

**A red must describe itself correctly.** One repair initially emitted two failures for an
unclassified probe, the second reading "SAYS it ignored the latch" — an accurate outcome with a
misleading reason, since the subject was not a latch probe at all. A red that misnames its cause
sends the next investigation down the wrong path, which costs more than the silence did.

**The companion failure, and it is the one that caught three of these:** a positive control proves the
*instrument* works, not that you aimed it at the right condition. Both sessions cleared a live defect
that way on 2026-09-17 — one ran a genuine `head -c1` SIGPIPE control and concluded a sanitizer gate
was safe, having fed it the one payload shape that could not fire (it failed open, `0447556f`); the
other wrote a repro whose failure branch printed a conclusion the test never established, and was
right by luck. Write-up, with the discriminator table and the retired single-factor stories:
`~/repos/cross-repo/docs/research/2026-09-17-a-positive-control-proves-the-instrument-not-the-aim.md`
(`85f5cba68`).

Provenance: `docs/decisions.md` 2026-09-17 (the drift-debug row's `[19e2]` and corrected-mutant-table
paragraphs) and commits `df2bb624`, `5a507827`, `16ee63f7`, `0447556f`. The pattern was found by two sessions
each applying the other's unrelated finding to its own work — worth knowing, because in all three
cases the author's own suite could not surface it.

## A classifier's INPUT is a surface too

The section above says a guard has two layers — the tooth and the net — and that either can be
hollow. This is the layer *neither* of them inspects: **the string the tooth is applied to.**

**Measured 2026-09-18.** Three `probe-installed-plugins-*-natural-heal.sh` watchdogs reported
`timeout_124` on **every rc=0 cell, 3/3**. Nothing was wrong with their logic. Claude Code reads the
applicable `settings.json`, and for each rule it considers questionable it echoes that rule
**verbatim** to stderr. The operator's live settings carry `Bash(timeout * gh *)`, so the literal
word `timeout` arrived inside the same `2>&1` capture the classifier `grep -qiE 'timeout|deadline'`
then read. The tooth fired correctly on text that was never evidence about the child.

Three things make this its own failure class rather than a flaky regex:

- **The contaminating input is the operator's own configuration**, which is not where anyone looks
  for one. A probe author reasons about what the child under test prints. This text is not produced
  by the thing being tested — it arrives from outside the experiment, describing the machine.
- **It is silent in the direction that matters.** The forged verdict routed to a SKIP
  (`did not complete — inconclusive`). A forged FAIL gets investigated; a forged SKIP is a probe
  that has quietly stopped testing, and the suite stays green.
- **It had never fired before** because the cells had been exiting 127 at the wrapper since
  2026-08-07. Fixing the binary is what exposed it — a repair revealing a second, older defect.

**Rule — route the capture, then classify it.**

```bash
# shellcheck source=lib/cc-cell-stderr.sh
source "$(dirname "$0")/lib/cc-cell-stderr.sh"

raw=$(claude -p "$prompt" ... 2>&1 || true)
n=$(count_cc_config_advisories "$raw")           # so a cleaned noisy cell is
[ "$n" -gt 0 ] && echo "INFO $n advisory line(s) dropped" >&2   # distinguishable
strip_cc_config_advisories "$raw"                # from a genuinely clean one
```

Filter at the **single capture site** — inside the `drive()` helper, not at each classifier — so no
future cell can be added that classifies a raw stream. `lib/cc-cell-stderr.sh` drops only lines
describing the INPUT CONFIG (`Permission allow rule (…)`, `Permission deny rule (…)`) and the
sandbox's own missing-hook noise (`<Event> hook [...] failed:`). Real auth, network and timeout
failures are reported on their own lines and survive — `probe-cc-binary-resolution.sh` § 5 asserts
exactly that, with a positive control.

**Do NOT fix this by tightening the classifier.** Specificity is what makes
`probe-agent-registry-session-start-cached.sh`'s exposure zero today — its `AUTH_FAIL_RE` is eleven
specific multi-word phrases, and grepping the live settings for the whole alternation returns 0. It
is one settings edit from being wrong: a rule naming `Authorization`, `401` or `unauthorized`
reaches classifiers that look nothing like the `timeout` one. A fix that depends on nobody adding
such a rule is not a fix; it is the current accident, written down.

**Every file under `tests/probes/` that can reach a Claude Code binary carries exactly one tag.**
`probe-cc-stderr-classifier-net.sh` is the net and it **fails closed** — an untagged candidate is a
RED for a human to triage, never a silent pass:

| tag | meaning |
|---|---|
| `# CC-STDERR: filtered` | routes its capture through `lib/cc-cell-stderr.sh` before any regex touches it |
| `# CC-STDERR-EXEMPT: <why>` | a config echo cannot reach its classifier — stated as a claim **with its measurement** |
| `# CC-STDERR-UNMEASURED: <what>` | same mechanism, on a surface not yet measured; the count is pinned so a new one cannot merge untriaged |

The net is **deliberately over-inclusive**, because the obvious population — "probes matching
`claude -p`" — is a *spelling*, and the section above is about exactly that. Measured while building
it: that spelling **over-counts** (4 files match on a comment and spawn no child) and
**under-counts** (5 more reach a CC binary as `$CC_BIN`, `resolve-cc-binary` or `claude --version`
and match none of it). A false candidate costs one tag. A missed one is an unguarded classifier
nobody ever looks at.

An exemption is a **claim, not an opt-out**. `probe-read-guard-model-set-pin.sh`'s is the reference
shape: *the one CC invocation is `claude --version 2>/dev/null` — stderr is discarded at the call
site*. That is checkable. "This classifier is specific enough" is not, unless the grep that shows it
is in the comment.

**What the net cannot catch, stated rather than implied:** a `filtered` probe that calls the filter
and then **discards** the result. That inversion is invisible to static text — it is covered instead
by `probe-cc-binary-resolution.sh` § 5, which drives the filter's *behaviour* on a verbatim live
advisory. Section 5 of the net probe closes the other half from the live side: it crosses every
permission rule in the resolved `settings.json` against every classifier regex harvested from the
filtered probes, and asserts the filter drops the advisory for each match. Today that reports **3
live hazards, 3 defended** — the original `Bash(timeout * gh *)` finding, re-derived from the
machine on every run rather than remembered.

## Integration probes

A probe is an **integration probe** when it exercises the composition of multiple code paths that are architecturally independent but share a runtime invariant. These surface UX/timing issues that per-chunk probes can't.

Worked example: `probe-sym-health-override.js` — tests the interaction of `readHealthCache()` consuming both `health.json` (written by `dhx-health-check.sh` at SessionStart) and `sym-health.json` (written by skills-repo `/dhx:sym`). Each cache's writer was correct in isolation, but the UX asymmetry (60s drift refresh vs SessionStart-only plugin-keys) only surfaced when both paths ran together against fixture caches — and that observation triggered the chunk-2 scope evolution (`ee02180`).

If you find yourself writing a probe that exercises two or more components' outputs together — write it as an integration probe, and flag future plans to consider the latency/composition shape of adjacent work.

## Supersession-watchdog probes

A probe is a **supersession-watchdog probe** when it asserts the negative premise that an upstream-CC behavior has NOT changed — i.e., the probe answers "is our scoped work still warranted, or has upstream shipped a fix that supersedes it?" Exit 0 = premise holds (work warranted). Exit non-zero = supersession found, scope shrinks.

**Distinct from** regression probes (which assert "still works" — green is good) and integration probes (which exercise composition). Supersession-watchdog probes assert "still needed" — exit 0 is the GOOD news that work warranted; exit non-zero is the GOOD news that work can be cancelled.

**Lifecycle:**
- **Authored** alongside a v1.x feature scope where the scope's premise rests on a current-CC behavior that may shift upstream.
- **Re-run** on every CC version bump (manual or via future `health.sh` opt-in mode) until upstream supersession actually occurs.
- **Retired** by a follow-up `docs/decisions.md` row when supersession is observed (move to `tests/probes/.inactive/` per HP-probe convention).

**Cross-version cadence (v1.3+):** outcome JSON files land at `tests/probes/.results/v1.3-multi-cc-ver/<cc-version>/` (e.g., `v1.3-multi-cc-ver/2.1.140/`). The outcome JSON `cc_version` field — populated live from `claude --version` at probe-run time, NOT a literal — is the cross-version comparison key. v1.3+ ops re-run probes and append to `tests/probes/.results/v1.3-multi-cc-ver/<cc-version>/` without code edits. (v1.2 baseline cells live at `tests/probes/.results/v1.2-phase-{0,6}/` per the Phase 3/Phase 6 layout that authored them.)

**Header tag convention (Phase 3 onward):** supersession-watchdog probes carry two top-of-file tags as supplementary fields in the existing comment block:
- `# SAFE_FOR_LIVE: yes|no` — `yes` if the probe is read-only against live state (e.g., file-gated wrapper edit); `no` if it requires sandbox isolation (e.g., subprocess invocation against `CLAUDE_CONFIG_DIR=$mktemp_d`).
- `# RUNTIME: ~Ns` — order-of-magnitude wallclock budget; informs operator scheduling.

`SAFE_FOR_LIVE` is **mandatory on every probe**, not only supersession watchdogs — `probe-safe-for-live-tags.sh` (D-29) fails the suite on a `probe-*.sh` / `probe-*.js` missing the tag or its `SAFE_FOR_LIVE.md` row. `RUNTIME` remains a supersession-watchdog convention.

**"Arm the probe" gesture (D-16/D-17 convention; live-capture-style probes):**

When a supersession-watchdog probe needs to capture data from a long-running CC process (e.g., the statusline-wrapper), an **env-var-gated handshake is impossible** — environment variables do not propagate from a probe-shell parent to an already-running CC subprocess (verified across 4 CC mechanisms; statusline `env` field, hooks reference, `CLAUDE_ENV_FILE`, `CLAUDECODE`). The canonical alternative is a **fixed-path file-presence convention**:

- The probe (and its wrapper edit, if any) reads from a fixed path under `${XDG_RUNTIME_DIR:-/tmp}/<probe-slug>/`.
- The wrapper checks `fs.existsSync(<dir>/flag)` on every invocation; the gate is no-op when the directory is absent.
- The probe arms live-capture mode by `mkdir -p` of the fixed dir, writes the run_id into the flag file content (D-32 — env vars don't propagate sideways to wrapper subprocesses), waits for the wrapper to write a run-id-stamped capture file, then trap-cleans.
- The probe ALSO uses directory presence as a **mode discriminator**: dir present → live-capture; dir absent → fixtures-only-mode + exit 0 (the `bash scripts/run-probes.sh` integration path).

`probe-effort-level-stdin-absent.sh` is the reference implementation of this convention — the **arming gesture**, which is what this section describes, and which it still implements unchanged. It is **no longer a supersession watchdog** (inverted 2026-09-18, see below); the gesture and the exit-code convention are separate things, and only the latter changed. `probe-subagent-stop-sync.sh` is a second implementation of the same gesture.

**Current supersession-watchdog probes:**

| Probe | Backs | Run |
|-------|-------|-----|
| `probe-installed-plugins-no-natural-heal.sh` | decisions.md 2026-04-30 supersession-watchdog row + REQ PROBE-02 + HP-025 | `ANTHROPIC_API_KEY=sk-ant-... bash tests/probes/probe-installed-plugins-no-natural-heal.sh` |
| `probe-installed-plugins-badjson-natural-heal.sh` | decisions.md 2026-05-03 Phase 6 C1 + REQ HEAL-07 + HP-025 | Operator-invoked; `ANTHROPIC_API_KEY` only (no key → clean `skipped`; OAuth credentials_file unsafe — 2026-05-24) |
| `probe-installed-plugins-uninstalled-dhx-natural-heal.sh` | decisions.md 2026-05-03 Phase 6 C1 + REQ HEAL-07 + HP-025 | Operator-invoked; `ANTHROPIC_API_KEY` only (no key → clean `skipped`) |
| `probe-known-marketplaces-natural-heal.sh` | decisions.md 2026-05-03 Phase 6 C1 + REQ HEAL-07 + HP-025 (km path) + 2026-09-15 pre-launch row (rewrite: per-state natural heal + heal-then-launch acceptance against the real binary) | `bash tests/probes/probe-known-marketplaces-natural-heal.sh` — no API key needed; also run detached once per installed CC version by `dhx/dhx-km-acceptance.sh` (`--acceptance-out`) |

> **`probe-effort-level-stdin-absent.sh` left this family on 2026-09-18** and is deliberately absent from the table above. Its watchdog premise — that CC's stdin payload carries no `effort` key — died 2026-05-13, and it spent four months reporting that into `[SUPERSESSION OBSERVED]`, where nothing surfaces it. It is now a **Convention B** (`exit_0_means_pass`) regression guard asserting that the effort level CC publishes actually renders — since 2026-09-25 judged by calling the exported `renderEffort()` on the captured level, where an unmapped level rendering as the visible `?<name>` fallback is a pass (recorded as `fallback`, a glyph owed) and only a present level drawn as nothing or garbage fails. It is run **on demand**; the per-release hand-armed firing retired 2026-09-25 (`docs/decisions.md` row). On an absent level it emits `skipped` rather than a verdict, because one armed capture cannot separate a dropped key from a transient miss. Its cells up to 2.1.275 in the corpus table below are the **unchanged historical record** and are not re-run or rewritten — the corpus is immutable evidence, and `supersession_found_drop_p3` is what those runs actually concluded; from 2.1.276 on, the same row carries the guard's `validated_stable` / `regression_found_*` cells under the new convention. The new `regression_found_*` token it introduces is the shared taxonomy's first decisive-negative. See `docs/decisions.md` 2026-09-18.

**Cross-version corpus state (per-probe × per-CC-version):**

| Probe | CC 2.1.121 (v1.2 baseline) | CC 2.1.140 (v1.3 Phase 15) | CC 2.1.145 (v1.3 Phase 18) | CC 2.1.148 (v1.4 Phase 19) | CC 2.1.150 (v1.4 — live 2026-05-26) | CC 2.1.272 – 2.1.278 (2026-09-15 → 09-19; adoption runs) |
|-------|---------------------------|---------------------------|---------------------------|---------------------------|-------------------------------------|-------------------------------------|
| `probe-effort-level-stdin-absent.sh` | `supersession_found_drop_p3` (`v1.2-phase-0/`) | `supersession_found_drop_p3` (`v1.3-multi-cc-ver/2.1.140/`) | — (not re-run) | — (not re-run) | — (not re-run; no-key probe, not in the 2026-05-26 live batch) | 2.1.273 + 2.1.275: `supersession_found_drop_p3` — the last two cells written by the watchdog form (dead premise, see the call-out above). 2.1.276 + 2.1.278: **`validated_stable`** — post-inversion Convention B: `level=high` renderable, `payload_version=host_version`, armed capture by the probe session (`v1.3-multi-cc-ver/2.1.27x/`) |
| `probe-installed-plugins-no-natural-heal.sh` | `supersession_found_drop_heal` (`v1.2-phase-0/`) | `v1_2_work_warranted` (`v1.3-multi-cc-ver/2.1.140/`) — **flipped** | — (not re-run) | `ambiguous` — `cell_outcome=auth_failure`; Cell 2 needs `ANTHROPIC_API_KEY` (unset) (`v1.3-multi-cc-ver/2.1.148/`) | `v1_2_work_warranted` — `cell_outcome=clean_no_heal`; decisively authed via `ANTHROPIC_API_KEY` (no 2.1.148-style `auth_failure`) (`v1.3-multi-cc-ver/2.1.150/`) | 2.1.275: `ambiguous` — `cell_outcome=setup_failure`, `cell1_rc=127`, **no producing binary** (see the 2.1.27x call-out). 2.1.276 + 2.1.278: `v1_2_work_warranted` — `cell_outcome=clean_no_heal`, both cells rc 0 |
| `probe-installed-plugins-badjson-natural-heal.sh` | `supersession_found_drop_heal` (`v1.2-phase-6/`) | `ambiguous` — the binary ran (`cell1_rc=0`) and observed `cell_outcome=badjson_no_heal`; the conclusion was downgraded by the probe's single-anchor `EXPECTED_CC_VERSION="2.1.121"` (allow-list, retired 2026-05-26) (`v1.3-multi-cc-ver/2.1.140/`) | `v1_2_work_warranted` — `cell_outcome=badjson_no_heal` (`v1.3-multi-cc-ver/2.1.145/`) | `ambiguous` — substantive `cell_outcome=badjson_no_heal` (work warranted); conclusion `ambiguous` only because 2.1.148 not in the probe's stale `cc_version` allow-list (`v1.3-multi-cc-ver/2.1.148/`) | `v1_2_work_warranted` — `cell_outcome=badjson_no_heal`, `confidence=HIGH` (`v1.3-multi-cc-ver/2.1.150/`) | 2.1.275: `ambiguous` — `cell_outcome=setup_failure`, `cell1_rc=127`, **no producing binary**. 2.1.276 + 2.1.278: `v1_2_work_warranted` — `cell_outcome=badjson_no_heal`, `confidence=HIGH` |
| `probe-installed-plugins-uninstalled-dhx-natural-heal.sh` | `supersession_found_drop_heal` (`v1.2-phase-6/`) | `ambiguous` — the binary ran (`cell1_rc=0`) and observed `cell_outcome=uninstalled_hn_heals`; the conclusion was downgraded by the probe's single-anchor `EXPECTED_CC_VERSION="2.1.121"` (allow-list, retired 2026-05-26) (`v1.3-multi-cc-ver/2.1.140/`) | `v1_2_work_warranted` (`v1.3-multi-cc-ver/2.1.145/`) | `ambiguous` — substantive `cell_outcome=uninstalled_hn_heals` (Hn() rehydrated dhx + preserved fakes — a HEAL signal); conclusion `ambiguous` only because 2.1.148 not in the probe's stale `cc_version` allow-list (`v1.3-multi-cc-ver/2.1.148/`) | `supersession_found_drop_heal` — `cell_outcome=uninstalled_hn_heals` (Hn() rehydrated dhx + preserved fakes), `confidence=HIGH` (`v1.3-multi-cc-ver/2.1.150/`) | 2.1.275: `ambiguous` — `cell_outcome=setup_failure`, `cell1_rc=127`, **no producing binary**. 2.1.276 + 2.1.278: `supersession_found_drop_heal` — `cell_outcome=uninstalled_hn_heals` (Hn() rehydrated dhx + preserved fakes), `confidence=HIGH` — now unanimous 2.1.140 → 2.1.278 |
| `probe-known-marketplaces-natural-heal.sh` | `v1_2_work_warranted` (`v1.2-phase-6/`) | `v1_2_work_warranted` (`v1.3-multi-cc-ver/2.1.140/`) | `v1_2_work_warranted` — `cell_outcome=km_no_heal` (`v1.3-multi-cc-ver/2.1.145/`) | `ambiguous` — substantive `cell_outcome=km_no_heal` (work warranted — km path NOT healed); conclusion `ambiguous` only because 2.1.148 not in the probe's stale `cc_version` allow-list (`v1.3-multi-cc-ver/2.1.148/`) | `v1_2_work_warranted` — `cell_outcome=km_no_heal`, `confidence=HIGH` (`v1.3-multi-cc-ver/2.1.150/`) | 2.1.272, 2.1.273, 2.1.275, 2.1.278: `v1_2_work_warranted` — `cell_outcome=km_no_heal`, `confidence=HIGH` (post-rewrite probe, `--binary`-pinned; no 2.1.276 cell — that run did not include km) |

> **Note on the 2.1.148 `ambiguous` conclusions (Phase 19 re-run) — HISTORICAL, allow-list RETIRED 2026-05-26:** for the three IP-/km-path probes the probe-level `conclusion` was `ambiguous` *only* because each probe used to hardcode a `cc_version` allow-list (`2.1.121 2.1.140 2.1.145`) that was never lifted to include `2.1.148` (`cc_version_match=false` → `confidence=LOW`). The **substantive observation** (`cell_outcome`) ran cleanly against a real `claude -p` subprocess and is the load-bearing evidence: `badjson_no_heal` + `km_no_heal` (work warranted) and `uninstalled_hn_heals` (a natural-heal signal). **As of 2026-05-26 (quick task 260525-xav) the allow-list is RETIRED:** the probes no longer downgrade to `ambiguous`/`LOW` on a version-list miss — `conclusion`/`confidence` now derive from `.observations.cell_outcome`, and `cc_version_match` is a non-gating informational corpus-membership signal. The historical 2.1.148 cells above retain their `conclusion: ambiguous` as the recorded pre-retirement artifact (they are NOT re-run/overwritten by this promotion — the corpus is immutable evidence); a future re-run at any CC version would instead record the decisive `cell_outcome`-derived conclusion directly. The companion path-side relocation refactor (`OUT_DIR` off the immutable baseline — brief `2026-05-13-watchdog-probe-out-dir-cc-version-aware.md`) remains out of scope. The `no-natural-heal` cell is `auth_failure`/`ambiguous` (D-18c) because its still-active two-cell design strictly requires `ANTHROPIC_API_KEY` for Cell 2 and the run shell had only a `credentials_file`. **Auth contract corrected 2026-05-24 (watchdog-probe auth hardening):** all four IP-/km-path probes (and the read-guard tripwire) now gate on `ANTHROPIC_API_KEY` **only** — the OAuth `credentials_file` seeding path was removed as UNSAFE (a sandboxed `claude -p` rotates the refresh token and invalidates the SOURCE credential; measured AUTH_OK→401). So the 2.1.148-style "run shell had only a `credentials_file`" scenario now yields a fast clean `skipped` (`cell_outcome=skipped_no_api_key`, exit 2) instead of seeding — never an unsafe copy, never a false-PASS. See `docs/decisions.md` 2026-05-24 watchdog-probe-auth-hardening row.

**Promotion threshold (probe-corpus governance convention — this README is its canonical home; multi-cell matrix *shape* per the SCHEMA-04 precedent):** at ≥3 distinct CC versions per probe, promote to full multi-cell matrix. **N≥3 promotion threshold MET — promotion EXECUTED 2026-05-26** (quick task 260525-xav; `docs/decisions.md` 2026-05-26 row closes the row-220 retirement gate). The IP-path probes + the km control each span 2.1.121 / 2.1.140 / 2.1.145 / 2.1.148 (`-no-natural-heal.sh` spans 2.1.121 / 2.1.140 / 2.1.148); the per-(cc_version) result cells under `tests/probes/.results/v1.3-multi-cc-ver/<ver>/` (+ the `v1.2-phase-6` baseline) are now THE source of truth for each probe's `conclusion`/`confidence`, and the hardcoded cc-version allow-list has been RETIRED from all 3 supersession-watchdog probes (`conclusion`/`confidence` now derive from `.observations.cell_outcome`; `cc_version_match` is a non-gating informational corpus-membership signal). Trigger row: `docs/decisions.md` 2026-05-13 (titled "HP-024 promotion trigger for supersession-watchdog corpus" *there* — see naming note below); promotion-executed row: `docs/decisions.md` 2026-05-26.

> **Naming note (canonical, 2026-05-26):** pre-2026-05-26 artifacts call this the **"HP-024 N≥3 threshold"** — a numbering slip. **HP-024 is the unrelated Notification-events runtime pattern** (`docs/hook-patterns.md`). The N≥3 corpus-promotion threshold and the supersession-watchdog re-run trigger are **probe-corpus governance rules** (our test methodology), not verified CC runtime behaviors — so this README is their canonical home and HP entries merely *cite* them. The dated `docs/decisions.md` 2026-05-13 trigger row, the Phase 19 plan set, `.planning/STATE.md`/`MILESTONES.md`, and the `docs/prompts/done/` artifacts retain the old "HP-024" label as the **unchanged dated record**; only forward-looking live references were corrected.

> **2.1.150 column (added 2026-05-26):** first corpus growth *after* the `OUT_DIR` relocation (quick task `260526-10r`), and the first column written entirely under the RETIRED allow-list — all four live-run cells carry decisive `cell_outcome`-derived conclusions (no version-miss `ambiguous`), and the `no-natural-heal` two-cell probe authed cleanly via `ANTHROPIC_API_KEY` (contrast the 2.1.148 `auth_failure`). The run mutated zero v1.2 baselines (relocation verified under live load — `git diff` clean, all 5 baseline SHA-256 byte-identical). `uninstalled_hn_heals` is now unanimous across the corpus (v1.2 baseline + 2.1.140/2.1.145/2.1.148/2.1.150) — corroborating the **D-04 version-conditional posture** (operator recovery via `/dhx:sym repair`, shipped Phase 19), NOT a new retire-the-heal trigger.

> **2.1.272 – 2.1.278 column (added 2026-09-19):** one column for the five adoption-run versions, because within it only two things move and both are probe-side, not CC-side. **(1) The 2.1.275 `setup_failure` cells are not measurements.** The three `installed-plugins` probes swap `$HOME` to a sandbox, and since `~/.local/capbin/claude` → `claude-capped.sh` landed on PATH (2026-08-07) that wrapper re-resolves the real binary through `$HOME/.local/bin/claude` and exits **127** when it is not there — so from 2026-08-07 until `994e2036` (2026-09-18, `lib/resolve-cc-binary.sh`: one binary, resolved before the swap, invoked by absolute path) every cell those three wrote had launched nothing. 2.1.275 is the only column in this table inside that window; the 2.1.140 / 2.1.145 / 2.1.148 / 2.1.150 cells all predate capbin and all carry `cell1_rc=0`, which is why their `ambiguous` conclusions are allow-list downgrades of a real observation (cells say so: substantive `cell_outcome`, `cc_version_match=false`, `LOW`) and the 2.1.275 ones are `no_producing_binary` (the `binary_attribution` field, added `994e2036`, splits the two eras by evidence). No promotion count was ever credited from a non-answer cell: the N≥3 promotion executed 2026-05-26 on 2.1.121 / 2.1.140 / 2.1.145 / 2.1.148 — every one pre-capbin, rc 0. **(2) The effort probe changed convention mid-column** (inverted 2026-09-18): 2.1.273 / 2.1.275 are its last watchdog cells and 2.1.276 / 2.1.278 its first renderability-guard cells; the token flip is the inversion, not a CC change (`payload_version=host_version` on both post-inversion cells). Everything else in the column agrees with 2.1.150: `badjson_no_heal`, `clean_no_heal`, `km_no_heal` (km cells taken by the rewritten, `--binary`-pinned probe at 2.1.272 / 273 / 275 / 278), and `uninstalled_hn_heals` unanimous 2.1.140 → 2.1.278. **`setup_failure` token ruling (`docs/decisions.md` 2026-09-19):** it stays under `conclusion: ambiguous` — `cell_outcome=setup_failure` + `binary_attribution=no_producing_binary` already say "not measured, and why", and a new top-level token would need admitting to three consumers for a state the validator already refuses to let anyone cite as stable (assertion 5). `verify-multi-cc-results.sh` **prints** a `NOTE` line for each `setup_failure` cell it scans and never refuses on it: the cell is the audit trail that a run happened and could not launch, which is the thing a refusal would push someone to delete.

## Schema-evolution probes

A probe is a **schema-evolution probe** when it answers "should we migrate this data shape?" — i.e., the probe enforces an invariant in current code and would surface as exit non-zero IF the code's data schema regressed. Distinct from supersession-watchdog (which asks "is upstream still broken?") and integration probes (which exercise composition).

**Lifecycle:**
- **Authored** alongside a v1.x scope where the question "should we migrate the schema?" needs an empirical answer.
- **Re-run** at each milestone close to detect regression OR validate that the migration is needed.
- **Retired** when the migration ships (REFUTE → close as not-needed; PASS → schedule v1.x impl phase).

**Header tag convention:** schema-evolution probes carry `# SAFE_FOR_LIVE: yes` (read-only against live state by design — they SCAN, they don't mutate). Per D-24 strengthened parity test, every `tests/probes/probe-*.sh` and `probe-*.js` MUST carry the `# SAFE_FOR_LIVE:` header (`// SAFE_FOR_LIVE:` in .js; yes or no) and a `SAFE_FOR_LIVE.md` row; `probe-safe-for-live-tags.sh` fails on either missing.

**Soft-verdict semantics (SCHEMA-02 pattern):** observation-only probes emit per-cell JSONL verdicts; aggregator computes HIGH/MED/LOW consensus per SCHEMA-05. HIGH gate required for irreversible decisions. Anything other than HIGH defaults to REFUTE preserving the existing branch. Per D-18a (cross-AI review), verdicts derive from CC's structured event stream (`claude -p --output-format stream-json --include-hook-events --verbose`), NOT from file content.

**Multi-cell matrix protocol (SCHEMA-04):** when the probe needs cross-axis evidence, follow the SCHEMA-04 multi-cell precedent: full cross-product (e.g., 3 instances × 3 modes × 2 sessions = 18 main cells) + 2 negative-control cells running as a PRE-FLIGHT GATE (D-18f). Pre-register protocol in phase CONTEXT.md before any cell runs. Aggregator threshold is dynamic (D-18c): `main_cells = total - 2`; HIGH = 100% main rejected; MED = ≥80%; LOW otherwise; INVALID = control failure.

**Current schema-evolution probes:**

| Probe | Backs | Run |
|-------|-------|-----|
| `probe-read-cache-d17-invariant.sh` | decisions.md 2026-05-03 SCHEMA-01 row + REQ READ-FUT-01 | `bash tests/probes/probe-read-cache-d17-invariant.sh` (~1s) |
| `probe-read-guard-strong-signal.sh` | decisions.md 2026-05-03 SCHEMA-02 row + REQ READ-FUT-02 + 20-cell aggregator | `bash tests/probes/probe-read-guard-strong-signal.sh` (operator-invoked; ~9-15min wallclock; DOES NOT fit inside `run-probes.sh` 30s/probe budget — invoke directly) |

## Version-gated behavior probes

A probe is a **version-gated behavior probe** when it asserts a *per-CC-version* EXPECTED result — the asserted cell's expectation is keyed on the running `claude --version` (via a `ver_ge` semver gate) and **flips at a known version boundary**. Convention B: **exit 0 = pass** (observed == version-expected); exit non-zero = the observed behavior CONTRADICTS the version's expectation (changelog claim false, or behavior regressed → revisit the backing memory/decisions row). Distinct from supersession-watchdog (which asserts the *negative* premise "upstream has NOT changed") — a version-gated probe asserts a **positive, version-conditional** expectation that is *supposed* to change at the boundary, and pins the exact version where it does.

**Lifecycle:**
- **Authored** with a pre-change baseline result on the old binary + a version-gated assertion that flips at the boundary CC version.
- **Re-run** after the boundary upgrade lands, recording a new per-version result under `tests/probes/.results/<area>/<cc-version>/outcome.json`; the dual corpus (pre-boundary BLOCK / post-boundary ALLOW) is the evidence.
- **Auth/method:** the canonical path drives a *sandboxed* `claude -p` (needs `ANTHROPIC_API_KEY`). **This machine HAS one** — `~/.env-keys` (0600); a session reporting it unset is holding a stale launch-env snapshot (`dhx-keys status` → `STALE-restart`), and `set -a; . ~/.env-keys; set +a` in the invoking shell is enough for a subprocess. Do not conclude "no key" from an env check. Genuinely key-less machines have **two no-key fallbacks**: (1) the **in-session-live** method that produced the pre-change baseline (you ARE an authenticated session) — but it can only observe tools the *current* session actually has; (2) a **live-dir `claude -p` child** — spawn `CLAUDE_CONFIG_DIR=<live-instance> claude -p …` WITHOUT a sandbox: it auths via the live OAuth and exposes the FULL classic toolset. Use (2) when the session itself is trimmed and lacks the tool under test (e.g. the native `Grep` tool is absent from interactive deferred-tools sessions — this is how the 2026-06-03 Grep-tool boundary was closed with no API key). **Do NOT seed OAuth creds into a *sandbox* dir** — that rotates the refresh token into a throwaway dir and invalidates the source (2026-05-24 watchdog-auth-hardening row). A live-dir child writes the rotated token back to the live dir, so it is safe — identical to a normal concurrent session (tradeoff: non-isolated — it runs real hooks + writes the real transcript).

**Header tag convention:** carries `# SAFE_FOR_LIVE: no` when it spawns `claude -p` subprocesses — kept out of the default `run-probes.sh` suite; operator-invoked directly.

**Current version-gated behavior probes:**

| Probe | Backs | Boundary | Run |
|-------|-------|----------|-----|
| `probe-grep-satisfies-read-before-edit.sh` | decisions.md 2026-06-03 single-file-grep read-before-edit satisfier row + HP-058 § Satisfiers | CC **2.1.160**: single-file bash `grep`/`egrep`/`fgrep` satisfies read-state. Corpus `2.1.159` BLOCK → `2.1.161` ALLOW (`.results/grep-read-state/<ver>/`). Open boundaries: multi-file grep pinned BLOCK (2026-06-03); Grep *tool* → **BLOCK** (does NOT satisfy — closed 2026-06-03 via a live-dir `claude -p` child; only bash `grep` COMMANDS satisfy, not CC's Grep tool). NUANCE: the satisfier matches the **literal** file-arg string — an unexpanded `$VAR` in the grep path does NOT satisfy; use a resolved abs path. | `ANTHROPIC_API_KEY=sk-ant-... bash tests/probes/probe-grep-satisfies-read-before-edit.sh` (operator-invoked; `SAFE_FOR_LIVE: no`) |

## Current probes

| Probe | Backs | Run |
|-------|-------|-----|
| `probe-cc-stderr-classifier-net.sh` | decisions.md 2026-09-18 stderr-classifier-input row + § "A classifier's INPUT is a surface too" (fail-closed net: every file that can reach a CC binary carries exactly one `# CC-STDERR*` tag; § 5 crosses the live settings' permission rules against the classifier regexes harvested from the tree) | `bash tests/probes/probe-cc-stderr-classifier-net.sh` |
| `probe-empirical-arm-oracle.sh` | decisions.md 2026-09-19 "the D-01 arm needs credentials" row (the arm's verdict oracle in `lib/empirical-arm-classify.sh`: REFUTE needs ≥1 Stop-dispatch line; the credential gate; § 4 is the pre-fix rule as negative control) + the 2026-09-24 re-stamp-only-on-a-verdict-change row (§ 11: `arm_restamp_owed`, the `write-result` guard through the `CC_D01_RESULT_ARTIFACT` seam, the arm's Step 9) + the 2026-09-29 `[ERROR]`-level Stop-dispatch row (§ 12: the 2.1.285 record shape, the pre-fix `[DEBUG]`-only regex as negative control) | `bash tests/probes/probe-empirical-arm-oracle.sh` |
| `probe-fixture-setup-gates.sh` | decisions.md 2026-09-25 "Probe fixture setup is gated" row + § "Fixture setup is load-bearing" (runs the 12 SAFE_FOR_LIVE: yes hazard probes from a dirty scratch clone with setup forced to fail — missing `TMPDIR`, and read-only `/` under bwrap — and requires each to stop at a named gate and leave the clone byte-identical) | `bash tests/probes/probe-fixture-setup-gates.sh` |
| `probe-shell-oracle.js` | decisions.md 2026-10-08 shell-oracle row (the differential oracle `scripts/shell-oracle/`: its trace parsing — interleaved xtrace chunks, array records, `command grep -vE`, a script ending in `exec flock`, a sourced function's launch beside a same-named one from the string; its containment selftest, every canary with its control; POSITIVE CONTROL — every dd / device-write close refutation and two extractor unwraps are reported against the lib before their fix, literal controls clean there; NEGATIVE — every seed clean at HEAD, with a check that bash really wrote the device) | `node tests/probes/probe-shell-oracle.js` |
| `probe-settings-hash.js` | decisions.md 2026-04-16 drift settings_hash row | `node tests/probes/probe-settings-hash.js` |
| `probe-migration.js` | same row (graceful schema migration) | `node tests/probes/probe-migration.js` |
| `probe-plugin-keys.sh` | decisions.md 2026-04-16 plugin-keys row (direct jq-check + sym-health.json fast-path) | `bash tests/probes/probe-plugin-keys.sh` |
| `probe-health-suffix.js` | decisions.md 2026-04-16 actionable-hints row (one-trailing-suffix format) + 2026-09-15 lane-scoping row (render half — `symlinks:?`, refused foreign stamp, no legacy leak) | `node tests/probes/probe-health-suffix.js` |
| `probe-health-stale-unknown.js` | decisions.md 2026-09-26 statusline health-staleness row: a stale reading renders `health:?` / `symlinks:?`, not silence, and keeps its faults; not judged in the startup grace or without a session_id | `node tests/probes/probe-health-stale-unknown.js` |
| `probe-fleet-watch-stale-unknown.js` | decisions.md 2026-09-26 fleet/watch-health staleness row: stale or unvouched caches render `conv:?` / `watch:?`, not silence; fleet withholds its count, watch keeps its faults; install evidence gates the absent case | `node tests/probes/probe-fleet-watch-stale-unknown.js` |
| `probe-health-lane-scoping.sh` | decisions.md 2026-09-15 health-cache lane-scoping row + 2026-09-16 plugin-keys lane-scoping row (producer half + the cross-lane contract + the bash/JS lane-id agreement invariant; cases `[4a]`-`[4d]` pin which fields sit in the shared object versus the per-lane sidecar, each absence assertion anchored on a live-producer value) | `bash tests/probes/probe-health-lane-scoping.sh` |
| `probe-sym-health-lane-stamp.sh` | decisions.md 2026-09-15 sym-health lane-stamp row + skills `DEC-2026-09-15-sym-health-lane-stamp` (the cross-repo `config_dir` stamp; both consumers refuse a foreign or unstamped verdict; the 60s post-repair clear survives for the repairing lane; publisher/hook/wrapper agreement over five spellings in both outcomes) + decisions.md 2026-09-16 plugin-keys lane-scoping row (case `[14]`: the stored verdict is per-lane, so one lane's SessionStart cannot overwrite another's — the reproduction that motivated the move, kept as an assertion) | `bash tests/probes/probe-sym-health-lane-stamp.sh` |
| `probe-symlink-target-check.sh` | decisions.md 2026-09-15 symlink-destination-check row (a link resolving to the wrong target is counted; branch order; ultimate-referent semantics; the renamed `symlinks:<N>` token) | `bash tests/probes/probe-symlink-target-check.sh` |
| `probe-sym-health-override.js` | decisions.md 2026-04-17 sym-health.json consumer + critical/advisory split rows | `node tests/probes/probe-sym-health-override.js` |
| `probe-settings-path-invariant.sh` | architecture.md § Settings file chain (cross-language canonical resolution) | `bash tests/probes/probe-settings-path-invariant.sh` |
| `probe-bashrc-wrapper-heal.sh` | decisions.md 2026-04-17 plugin-keys load-gating + bashrc auto-heal row, and the 2026-09-15 plugin-keys row (the heal has one home, `dhx-plugin-keys-heal.sh` run by `dhx-prelaunch.sh`; `.bashrc` keeps only its post-exit symlink repair; jq predicate parity across the heal, `dhx-health-check.sh`, `probe-plugin-keys.sh`, `install-plugin.sh`) | `bash tests/probes/probe-bashrc-wrapper-heal.sh` |
| `probe-cache-write-costs-shape.js` | decisions.md 2026-11-10 N15 cold-return row (operator ruling N15 F2: structure in the validation worker). `config/cache-write-costs.json` holds exactly its seven keys, the three token counts are positive integers with base and postCompactWrite below W, the stamps parse; ten negative controls (each key missing, an extra key, base at W, a numeric string, a fraction, a non-semver, a non-date, an array) must each be refused. Tooth measured 2026-11-10: a copy with `deposit` deleted, and one with `base = W`, each red `[1-3]` | `node tests/probes/probe-cache-write-costs-shape.js` |
| `probe-cache-write-costs-fresh.js` | decisions.md 2026-11-10 N15 cold-return row (N15 F2: freshness in the live tier). `LIVE_RUNTIME: yes`, subject `config/cache-write-costs.json`: red when the installed CC build (resolved as `scripts/lib/live-tier-record.sh` resolves it) is more than 20 patch releases past the file's `ccVersion`, or a later minor; seven comparator controls run every time; no resolvable install → `SKIP`. Flip demonstrated in `LIVE_RUNTIME.md`'s roster | `node tests/probes/probe-cache-write-costs-fresh.js` |
| `probe-cache-age-anchor.js` | decisions.md 2026-04-17 statusline cache-age JSONL anchor row + HP-019 | `node tests/probes/probe-cache-age-anchor.js` |
| `probe-stale-hooks-filter-retired.js` | decisions.md 2026-04-18 stale-hooks-filter retirement row | `node tests/probes/probe-stale-hooks-filter-retired.js` |
| `probe-gsd-update-cache-name-resolves.js` | decisions.md 2026-06-05 gsd-update cache-name row (renderer resolves the package-namespaced cache filename via package-identity, not a hardcoded generic) | `node tests/probes/probe-gsd-update-cache-name-resolves.js` |
| `probe-drift-detection.js` | decisions.md 2026-04-18 drift-detection audit row (companion to probe-settings-hash.js + probe-migration.js) | `node tests/probes/probe-drift-detection.js` |
| `probe-drift-cleanup.sh` | decisions.md 2026-04-19 drift-cache orphan-sweep row (dhx-health-check.sh) | `bash tests/probes/probe-drift-cleanup.sh` |
| `probe-deferred-check-req-id-regex.sh` | decisions.md 2026-04-20 deferred-check D-NN false-positive row | `bash tests/probes/probe-deferred-check-req-id-regex.sh` |
| `probe-deferred-check-header-fallback.sh` | decisions.md 2026-04-23 header-fallback h3 overmatch row | `bash tests/probes/probe-deferred-check-header-fallback.sh` |
| `probe-deferred-check-state-allowlist.sh` | decisions.md 2026-09-30 execute-flow hooks retirement row (HP-005/HP-006 N-1 allowlist, ported from the retired stop-review probe; real-shape Stop payload) | `bash tests/probes/probe-deferred-check-state-allowlist.sh` |
| `probe-stop-hooks-payload-keys.sh` | decisions.md 2026-09-30 execute-flow hooks retirement row (every registered Stop hook reads only keys the real CC Stop payload carries) | `bash tests/probes/probe-stop-hooks-payload-keys.sh` |
| `probe-deferred-check-canonical-classifier.sh` | decisions.md 2026-04-27 cross-repo classifier sync row (sister probe to skills-repo `probe-classifier-cross-repo.sh`) | `bash tests/probes/probe-deferred-check-canonical-classifier.sh` |
| `probe-gsd-fork-aware-drift.sh` | quick task 260425-oeg fork-aware gsd suppression | `bash tests/probes/probe-gsd-fork-aware-drift.sh` |
| `probe-statusline-self-diag.js` | decisions.md 2026-04-26 statusline self-diag row | `node tests/probes/probe-statusline-self-diag.js` |
| `probe-hooks-wiring.sh` | decisions.md 2026-04-26 hooks-wiring canary row | `bash tests/probes/probe-hooks-wiring.sh` |
| `probe-last-prompt-segment.js` | docs/statusline-wrapper.md § "Last user prompt segment" (2026-04-27 statusline session item 1) | `node tests/probes/probe-last-prompt-segment.js` |
| `probe-sigpipe-pipefail-shapes.sh` | decisions.md 2026-04-28 SIGPIPE+pipefail static lint row (HP-028 enforced invariant — at-rest scan paired with verify-hook-patterns.sh check #5) | `bash tests/probes/probe-sigpipe-pipefail-shapes.sh` |
| `probe-backlog-frontmatter-gate.sh` | decisions.md 2026-05-22 backlog-frontmatter-gate enrollment row + INFRA-05 (gate structure + composition with verify-hook-patterns via the run-parts dispatcher; behavioral block/pass in a throwaway mktemp repo) | `bash tests/probes/probe-backlog-frontmatter-gate.sh` |
| `probe-cc-snooze.js` | decisions.md 2026-05-31 cc-warning-snooze row + docs/statusline-wrapper.md § Snooze (parse / round-trip / expiry / perma / fail-open / formatRemaining + renderer dim-collapse integration) | `node tests/probes/probe-cc-snooze.js` |
| `probe-pkg-install-filter.sh` | decisions.md 2026-10-02 "pkg-install reducer moves to PostToolUse" + 2026-05-31 package-install output-reducer rows + HP-040 + HP-074 (summarizer keep/collapse/drop; classifier candidates incl. peeled command-prefix wrappers, bypass and compound bails; schema-matching `updatedToolOutput` reply with no input rewrite; structural gates; PostToolUse-only wiring and single output producer) | `bash tests/probes/probe-pkg-install-filter.sh` |
| `probe-updatedinput-producer-disjointness.sh` | decisions.md 2026-08-23 producer-disjointness row + HP-041 multi-producer completion-order property (enumerates PreToolUse:Bash hooks from the plugin manifest at runtime; fails if any one command draws an `updatedInput` rewrite from two producers; liveness assertion refuses a vacuous green) | `bash tests/probes/probe-updatedinput-producer-disjointness.sh` |
| `probe-cc-circuit-breakers-live.sh` | decisions.md 2026-11-26 installed-build-cells row (the cell left `probe-cc-circuit-breakers-wiring.sh`, section C). `LIVE_RUNTIME: yes`, subject `config/cc-circuit-breakers.txt`: `scripts/verify-cc-circuit-breakers.sh --no-cache` over the installed builds exits 0 against the committed baseline; DRIFT (1) and EMPTY (2) are red; no installed build → `NOTE`. Flip demonstrated in `LIVE_RUNTIME.md`'s roster | `bash tests/probes/probe-cc-circuit-breakers-live.sh` |
| `probe-cc-leak-check-wording-live.sh` | decisions.md 2026-11-26 installed-build-cells row (the cell left `probe-cc-leak-check-wording-pin.sh`, `[14]`). `LIVE_RUNTIME: yes`, subject `config/cc-leak-check-wording.txt`: `scripts/verify-cc-leak-check-wording.sh` on the build this session runs (`CLAUDE_CODE_EXECPATH`, else `~/.local/bin/claude` resolved) exits 0 against the committed baseline; DRIFT (1) and EMPTY (2) are red; no binary → `NOTE`. Flip demonstrated in `LIVE_RUNTIME.md`'s roster | `bash tests/probes/probe-cc-leak-check-wording-live.sh` |
| `probe-cc-matcher-routing-fingerprint.sh` | decisions.md 2026-09-23 matcher-routing-fingerprint row + 2026-10-09 normalizer-v2 row + 2026-10-10 fingerprint-v3 row + 2026-10-14 fingerprint-v4 row + backlog `2026-08-24-disjointness-probe-enumeration-residuals` (2026-09-19 ruling). `LIVE_RUNTIME: yes`: the normalized sha of CC's five-function hook-matcher routing cluster — resolved by literal anchor with a router-calls-splitter-and-alias coherence gate, never by minified name — equals the row last accepted in `config/cc-matcher-routing.tsv`; a changed sha is the cue to re-derive `BASH_MATCHER_FILTER`. Positive controls: the 2.1.273 caller token re-applied reproduces the recorded 2.1.273 sha; a one-token router mutant differs; a same-named decoy (the real 2.1.278 `H2e` collision) is not picked. Normalizer is VERSIONED (ledger column `norm`; compares use current-version rows only): v2 keeps string/regex/template-text literals and `.property` names literal and renames a `...` spread receiver like any identifier (A11/A12; D7 = the 2.1.295 receiver re-pick reads NOT changed); v1 survives behind `--nv 1` so the measured 2.1.273 row stays a real control (A2/A2c). Fingerprint v3 adds a sixth role, the regex-compile function CC 2.1.296 split out of the router (absent, `X=-`, where the router still runs `new RegExp` inline), with its diskless gate pinned through import→export resolution rather than hashed. Section E runs it on the committed 2.1.296 fixture: the one-token `!Ce()` → `Ce()` mutant moves the v3 sha while `--nv 2` stays blind (E2), and a dropped local branch, a moved gate or an ambiguous exporter are UNRESOLVED. Fingerprint v4 (default) numbers the names bound inside that compile function by position within it, since it lives in another bun module and bun re-picks its locals on their own (the CC 2.1.300 false CHANGED): E11, a rename of those locals alone, hashes identical, and E12, one local reference rebound, still moves; `--nv 3` stays reproducible (E1c). Section D drives the live cell's own red/skip/record paths on synthetic version dirs. D6b-D6d (decisions.md 2026-10-21 record-append section): `--record` into a read-only ledger, a ledger whose last line has no newline, and `/dev/null` each exits 2 (D6e: the row write itself fails, fault-injected) with `record: …` and no `recorded` line, the ledger byte-identical; mutation-checked (the unchecked `>>` reds all three). Section F (decisions.md 2026-10-21 inert-verdict memory section): the inert lib's positional binary loader equals its whole-file loader (`INERT_LOADER=whole`) on every installed build — tables, module order, every module's text and metadata (on a linked-bytecode build, table flag bit 13, CC 2.1.310+: the metadata of the modules its self-verdict reads plus a fixed 16-module sample, since metadata is hashed on first read and every bytecode range there runs to the end of one shared payload; decisions.md 2026-10-24 F2 amendment), the newest build's self-verdict with its importer index, the verdict between the two newest; a mutant dropping one table reds it, and a positional-loader mutant corrupting only long (linked bytecode) reads reds the linked build's store line (measured 2026-10-24 on 2.1.310). Mutation-measured 2026-09-23: coherence gate off, identity normalizer, inverted live compare, vacant-live-as-pass — 4/4 caught by name, each one hunk from a green NULL; 2026-10-10 lib mutants (X unhashed, X gate off, matcher-arg check off, gate pin off, exporter ambiguity tolerated) 5/5 caught. Fingerprint v6 (default since decisions.md 2026-10-31 row) adds a seventh role, the dispatch caller D — the gate getMatchingHooks runs every settings / plugin hook's matcher through, its own function since at least 2.1.301 and never read before — located from getMatchingHooks' log template by its `F(<id>.matcher,` call, resolved within that module, pinned to call the resolved router, with its own and bound names numbered within it. Section G runs it on the committed 2.1.316 slice fixture (rename / parameter re-pick: same sha; body change and free-name rebind: sha moves; no call, two callees, two definitions, a broken pin, no getMatchingHooks: UNRESOLVED); sections A, E, B and D stay under `--nv 5` (their fixtures hold no getMatchingHooks). Lib mutants 2026-10-31: D taken to be the predicate C reds 11 of 12 G cells, D resolved but unhashed reds G1/G3/G4/G6/G8/G10 | `bash tests/probes/probe-cc-matcher-routing-fingerprint.sh` (`--record` to accept the newest build) |
| `probe-cc-matcher-routing-inert.sh` | decisions.md 2026-10-20 "Matcher-routing inert verdict" section (operator rulings F1-F5 + the boundary correction) + 2026-10-21 commit-gate and mirror row. `LIVE_RUNTIME: no`, **`HERMETIC_TIER: no`** (out of the per-commit gate since 2026-10-21; home `.github/workflows/inert-verdict-probe.yml`, on changes to its own files and by hand), on fixtures captured from 2.1.301/302/304 (`tests/probes/fixtures/cc-matcher-routing/inert/`, the touched modules whole, ~2.6 MB each): `tests/probes/lib/cc-matcher-routing-inert.js` calls a matcher-routing change harmless only when it proves it, and `probe-cc-matcher-routing-fingerprint.sh --record-if-inert` appends a ledger row only then. Positive control 2.1.301→2.1.302 reads harmless with rewrites R1-R5 proved; negative cells read not harmless (exit 1, hunk named) or cannot-decide (exit 2): 2.1.302→2.1.304, the D2 one-token mutant (on 2.1.302 and the raw 2.1.281 fixture), helper-only / table-only / rebound-default / explicit non-default options argument, a table reassigned / member-written / `.delete`d / escaped, a unicode-escaped 4-argument splitter call, an import rebound to another module, the accessor call swapped, R2/R3/R4 side conditions broken (R2POS proves R2NEG's construction), copies disagreeing, a zeroed source hash, a tampered fixture, an absent build; since 2026-10-24 (decisions.md section "The inert verdict's bytes check compares a linked-bytecode build with its pristine copy") the clodex ≥ 2.21.4 layout of a linked bytecode payload (first-table bytecode emptied) reads harmless only against its pristine record (LINKED, LINKEDSELF) and not harmless or cannot-decide with the published bytecode changed, no record, or a record bound to another build (LINKEDPUB/NONE/BIND), and section A3 runs synthetic bun binaries through the pristine build's acceptance rules (name-bound hash, patch-state hash, none, two, a two-table "pristine", the published bytecode changed), with the lib's oracle paths pointed at its own dirs so no cell reads host state; a sweep refuses any harmless verdict outside the NULL/positive cells. Section B: each fixture's bundle reproduces its v5 ledger sha. Section C: `--record-if-inert` end to end (records with an `auto-record — …; inert-v1; mirror <blob>` note; already-recorded; not-harmless and pruned-baseline write nothing; an unmoved v5 sha over a moved event set reads not harmless; R6, the positive control into a read-only ledger, exits 2 `cannot-decide: … harmless, but append to … failed` and writes nothing; R7 the same with the row write itself failing; mutation-checked). Harness: vendored acorn pinned by sha256; the lib's parser extension equals stock acorn. Lib mutation run, re-derived 2026-10-21 against the old and the new lib (byte-identical output for every mutant): R5 callers, effects, bytes, pairs not followed, falsy=>false, strict boolean, default flow, fixture integrity, R3 reassignment each red by name; bijection off reds REBOUND by its hunk text and, since 2026-10-21, LOCALSWAP / DEFSWAP by exit; the original 2026-10-20 hunks, recovered from its transcript, give byte-identical output on the pre-change and new lib. Since 2026-10-21 (decisions.md inert-verdict memory section) the verdict runs PARTIAL analysis — only the top-level statements it reads, once per verdict — and A2 runs every pair again through the whole-module analysis (`INERT_ANALYSIS=whole`) and requires byte-identical output; the identity cell requires no module state or statement analysed twice in a verdict; DECLW (a statement declaring the table it writes), DYNSCOPE (two dynamic-import destructurings into one name, the second writing), LOCALSWAP and DEFSWAP (the pairing is one-to-one) each read not harmless. One batch worker, a V8 heap cap per workload (parity 768, verdict 384, oracle 1536, record 384 MiB): peak 1,744 MiB for the whole run (cgroup `memory.peak`), 53/0, 108 s; 2026-10-24 with the linked-payload cells: 69/0, 221 s at load ~18, peak 1,700 MiB. Since 2026-10-31 (decisions.md row of that date) the verdict compares a seventh role, the dispatch caller D, and a D that does not resolve is an unresolved item (a hunk elsewhere still decides): DGATE (D's `tool===void 0` arm dropped) reads not harmless naming D, DNOCALL and DPIN read not harmless with D unresolved on the new side; a lib that never resolves D reads DGATE harmless. Section B checks each fixture under v5 and the current version, and section C records under the current version. The fixtures are not on the public mirror; there the probe SKIPs on the `inert.EXCLUDED` sentinel | `bash tests/probes/probe-cc-matcher-routing-inert.sh` |
| `probe-cc-prompt-replay-collector.sh` | decisions.md 2026-12-12 ask-log row (F4 "Attributed, per-release", F5 "Three hermetic boundaries"). `LIVE_RUNTIME: no`: `scripts/cc-prompt-replay.py`'s collector on streams captured from CC 2.1.346 (an ask, a run) and mutations — another call id, nothing served, a different command, an earlier deny, a settings deny, a deadline before any result, a result without the marker, malformed lines — and its verdict on release ranges, a missing range, a failed control and an unpinned reason code. Mutation-measured 2026-12-12: attribution dropped, a missing result counted as a run, the marker check dropped, the code check dropped — 4/4 red by name | `bash tests/probes/probe-cc-prompt-replay-collector.sh` |
| `probe-cc-matcher-routing-live.sh` | decisions.md 2026-12-10 "honest verdict on builds compiled ahead of time" row (operator pick "Local fake-API differential"); 2026-12-11 network-namespace row (runs inside a network namespace, `bwrap --unshare-net` since the 2026-12-17 row, FAILs when isolation is unavailable). `LIVE_RUNTIME: yes`: the selected Claude Code build, launched headless against a loopback fake Messages API serving one Bash call, fires exactly the PreToolUse matchers `routes_bash` (read live from `probe-updatedinput-producer-disjointness.sh`) says it fires — 18 fixture vectors (6 negative controls) plus every matcher in `hooks.json` and `config/settings.json`. A mismatch FAILs naming the matcher; a run that cannot be attributed is `SKIP UNMEASURED`. Works on JavaScript and compiled builds alike; the fingerprint probe hands compiled builds to it. |
| `probe-mods-log-episode-live.sh` | decisions.md 2026-10-03 "Live mods log-episode probe" + HP-077 Evidence. `LIVE_RUNTIME: yes`: the installed CC, launched keyless in `bwrap --unshare-net` (2026-12-17 row) with a skills-dir scratch mod, writes a registration episode that `parseEpisode` reads complete with `modprobe` at tier `user` and the managed policy's verdict, and that `sessionRun` (via `DHX_MODS_CMDLINE` + `DHX_MODS_SESSION_DIR`) carries into the finding. Fallback cell (`ANTHROPIC_API_KEY=x`) only when no `built for` line appears. Negative control in-probe: a `REG_RX`-broken copy must fail both arms. Mutation-measured 2026-10-03: `REG_RX` and `BUILT_RX` rewordings red, forced fallback green with no survivors. INFO line (never counted): real startup sessions reading a complete episode through `<CLAUDE_CODE_DEBUG_LOGS_DIR>/<sid>.txt` | `bash tests/probes/probe-mods-log-episode-live.sh` (also `/ccup` per-bump detect, `mle_rc`) |
| `probe-pre-skill-shell-command-wiring.sh` | decisions.md 2026-11-26 "Skill inline shell goes through the six Bash hooks" row. `LIVE_RUNTIME: yes`, subject `dhx-plugin/plugins/dhx/hooks/hooks.json`: static — one `PreSkillShellCommand` group, matcher `Bash`, the six hooks in order, each byte-equal to its PreToolUse twin, none of the updatedInput / ask / allow-only hooks; live on the installed build, keyless in `bwrap --unshare-net` (2026-12-17 row) — a scratch skill's harmless inline line runs, `git clean -fdx` is refused (exit 2) with the untracked file kept, a foreign `gh` write is refused (JSON deny), the same skill without the block runs the line (control), and the whole plugin registers six hooks more than without the block. Build without the event → `NOTE`. Flip demonstrated in `LIVE_RUNTIME.md`'s roster | `bash tests/probes/probe-pre-skill-shell-command-wiring.sh` |
| `probe-cc-version-guard-wiring.sh` | decisions.md 2026-06-02 cc-version-guard SessionStart wiring row and the 2026-11-21 F7 row that removed it: no non-comment dispatcher line names the guard (control: the same grep finds the cc-version-observer line); behavioral smoke T1-T4 of the installed guard via override seams, the form the pin runbook runs by hand | `bash tests/probes/probe-cc-version-guard-wiring.sh` |
| `probe-cc-version-observer-wiring.sh` | decisions.md 2026-09-17 cc-version-observer SessionStart wiring row + the 2026-12-04 hub-handoff row (dispatcher invokes the cross-repo observer via the `~/.claude/dhx-tools/` indirection behind `[ -e ]`/`< /dev/null`/`\|\| true`, under `_dhx_child`, with stdout NOT redirected — a failed hub handoff's one line is the session-visible fallback; behavioral smoke T1-T17 via override seams and a fixture hub (`OBS_HUB_ROOT`): T3 one `fired observers:cc-bump:2.1.275#1` alert with stdout empty, T3b the alert names a keyed brief and skips a decoy, **T6** a daemon start (attended=0) hands off and the operator start after it appends nothing, T7 unset/empty attendedness behave as 0, T8 eight concurrent consumers leave one alert and one hand-off, T9-T16 the claim table counted by hub records and local-log rows, T17 no `OBS_HUB_ROOT` + sandboxed stamp prints the one failure line and keeps the stamp). | `bash tests/probes/probe-cc-version-observer-wiring.sh` |
| `probe-recovery-net-observer-wiring.sh` | decisions.md 2026-10-20 recovery-net observer row (dispatcher invokes cross-repo's recovery-net observer via `~/.claude/dhx-tools/` behind `[ -e ]`/`< /dev/null`/`\|\| true`, under `_dhx_child`, after the git-version-observer line, stdout NOT redirected; delivery proven by running THIS dispatcher in bwrap on fixture RN_* seams and a fixture hub: baseline silent with a clean cache and an empty hub, a planted fail event and a planted wiring fault each open one `observers:rnet:<hex>#1` alert with stdout clean, a run without `OBS_HUB_ROOT` puts the observer's handoff-FAILED line on the dispatcher's stdout, and a `>/dev/null` mutation of the line swallows it while the cache proves the observer ran) |
| `probe-statusline-leak-gc.js` | decisions.md 2026-11-05 janitor budget row (the WHOLE wrapper on a fake HOME, and the REAL janitor as the writer: a fresh recorded failure stays silent and the same failure 25 h later surfaces with no janitor run between, repeated failures keep the original time, a SIGKILLed sweep surfaces, completion clears, a leftover stamp stays silent, absent / malformed / unreadable state is silent and never a sigil, the meta-glyph never moves, the token's width) |
| `probe-statusline-recovery-net.js` | decisions.md 2026-10-20 recovery-net observer row (the WHOLE wrapper on a fake HOME: `rnet:Nfault` front token on faults, `⚠ rnet:Nfail` tail token on fail events, both, silence on clean / absent / malformed, field-local malformed handling, never a sigil, meta-glyph unchanged) |
| `probe-git-version-observer-wiring.sh` | decisions.md 2026-10-19 git-version-observer wiring row (dispatcher invokes cross-repo's git-version observer via `~/.claude/dhx-tools/` behind `[ -e ]`/`< /dev/null`/`\|\| true`, under `_dhx_child`, after the cc-version-observer line, stdout NOT redirected; delivery proven by running THIS dispatcher in bwrap with a fixture hub: baseline silent, a git change hands the hub ONE notice naming the transition, self-test command and keyed brief with stdout clean, a run without `OBS_HUB_ROOT` puts the handoff-FAILED line on the dispatcher's stdout, and a `>/dev/null` mutation of the line swallows it while the fixture git's call counter proves the observer ran) |
| `probe-session-start-child-failure-surface.sh` | decisions.md 2026-09-14 child-failure first-sight surface row (`_dhx_child`: first-sight two-line surface + per-label signature, repeat-silent, changed-message re-surface, success-clears, empty-stderr, stdin passthrough, wiring greps, no-digest-tool fail-open) | `bash tests/probes/probe-session-start-child-failure-surface.sh` |
| `probe-session-start-child-timing.sh` | decisions.md 2026-09-19 watch-digest residuals row, R2 (`_dhx_child` wall-time samples: `<epoch> <ms>` per run, log bounded 40→20; `_dhx_child_slow_check`: median of the last 10 vs the label's declared budget, first-sight two-line ⚠ surface + `<label>.slow` marker, re-arms when the median drops, one outlier cannot move it, <10 samples no verdict, unbudgeted labels silent, comma-locale `EPOCHREALTIME`, fail-open on an unwritable dir and when `_dhx_child` is sourced without the sampler, wiring: the check runs once after the last child). Since 2026-11-21 no dispatched label carries a budget ([8] reads the real table over every dispatched label), so [3]-[7] judge a fixture table | `bash tests/probes/probe-session-start-child-timing.sh` |
| `probe-session-start-no-watch.sh` | decisions.md 2026-11-21 F1/F2 row, brief AC4a: the REAL dispatcher in bwrap, attended, on a writable fixture watch dir with inbox rows, three pending notices after a stale cursor and a `pointer.txt` — no board row, no history row or notice, the cursor byte- and inode-identical, no temp cursor, `pointer.txt` kept, no watch-digest timing sample; controls run the board and the CLI's `recent` read in the same sandbox. The pre-change tree reds [2], [4], [5] | `bash tests/probes/probe-session-start-no-watch.sh` |
| `probe-gsd-drift-statusline-cache.js` | decisions.md 2026-11-21 F8 row: the real `checkDrift` on a fixture GSD tree with one diverging file names it (`⚠ restart gsd:execute-phase.md`) and writes the first-seen cache; a non-empty cache with a 3-day-old stamp renders ` (3d)` and keeps the stamp; an absent cache renders no `(Nd)`. The triad half is `probe-triad-duration-enrichment.sh` | `node tests/probes/probe-gsd-drift-statusline-cache.js` |
| `probe-prelaunch-wiring.sh` | decisions.md 2026-09-15 pre-launch row (claude-capped.sh and clodex-bridge call `dhx-prelaunch.sh` before launch, bounded and stdin-less; processWrapper → bridge; through the real wrappers the registry is repaired before a fake binary starts, argv and stdin intact; fail-open on a hanging or missing child; no stdout; keys heal ordered before registry heal; the HP-017 clobber shape repaired through the real bridge) | `bash tests/probes/probe-prelaunch-wiring.sh` |
| `probe-plugin-links-health.sh` | decisions.md 2026-12-12 plugin-links row (`scripts/lib/plugin-links.sh` rows, health.json `plugin_links` through `dhx-health-check.sh`, the set-up-lane filter with its canary positive control, UNREADABLE / LIB_MISSING fail-closed values, token text/width and two end-to-end renders) | `bash tests/probes/probe-plugin-links-health.sh` |
| `probe-plugin-keys-heal.sh` | decisions.md 2026-09-15 plugin-keys row (`dhx-plugin-keys-heal.sh`: healthy runs one jq and writes nothing; each missing key restored with every other key preserved; a declared path never replaced; symlinked settings keep the link and the mode; unparseable or non-object settings refused unchanged, printed once; identity guard only when the source is written; lock contention and stale takeover; default marketplace dir) | `bash tests/probes/probe-plugin-keys-heal.sh` |
| `probe-km-acceptance-trigger.sh` | decisions.md 2026-09-15 pre-launch row (`dhx-km-acceptance.sh`: once-per-CC-version detached acceptance run, stored pass silent, stored fail surfaced once, in-flight marker and stale takeover, error result for a dead probe, dispatcher wiring after registry-heal) | `bash tests/probes/probe-km-acceptance-trigger.sh` |
| `probe-dashboard-notify-wiring.sh` | decisions.md 2026-06-04 dhx-dashboard vitals **correction** row (badge=shell precmd not a hook; banner=`systemMessage` SessionStart hook `dhx-vitals-banner.sh` registered in hooks.json, dead dispatch line removed; behavioral smoke asserts `notify` emits valid JSON `.systemMessage`, carries NO OSC/SetUserVar escape, is labeled-distinct from the digest's "Action required" inbox, and is silent-when-0) | `bash tests/probes/probe-dashboard-notify-wiring.sh` |
| `probe-statemd-phase-line-lint.js` | decisions.md 2026-06-25 STATE.md phase-line lint row (`dhx-statemd-phase-line-lint.js` warns ONLY on a genuine first-paren-≠-`current_phase_name` mismatch at aligned phase numbers; convention-zoo PASS shapes + WARN/SUPPRESSED pair + dual-channel e2e + mirror-drift vs live gsd-core) | `node tests/probes/probe-statemd-phase-line-lint.js` |
| `probe-inception-posture.sh` | decisions.md 2026-07-09 dhx-inception-posture row (UserPromptSubmit build-posture injection fires ONLY on `/gsd-new-project`/`/gsd-new-milestone`, silent otherwise; reads `.prompt` not the `.user_prompt` routing bug; carries #1 runtime + #3 gated-commercial principles) | `bash tests/probes/probe-inception-posture.sh` |
| `probe-routing.sh` | decisions.md 2026-07-09 dhx-routing `.user_prompt`→`.prompt` fix row (regression guard: routing FIRES on a real `.prompt` payload across all routed GSD commands / redirect-vs-calibration mode / silent otherwise — the coverage gap that hid a 3-month silent no-op) | `bash tests/probes/probe-routing.sh` |
| `probe-dirty-tree-attribution-gate.sh` | decisions.md 2026-07-28 dirty-tree attribution enrichment row + 2026-07-30 degrade-voice row (allowlist gate: non-allowlisted repo = byte-identical bare line + zero helper invocations; TRANSIENT degrades stay silent and byte-identical — absent / hung / malformed / `--version`-rc-nonzero / zero-byte; PERMANENT degrades emit bare count + exactly one factual line — exit-3 canary, protocol mismatch, over-cap payload; payload replaces bare line, `--repo`+`--self` argv; 2026-11-21 cap row: `--max-bytes 2048` passed, 2048 B relayed whole, 2049 B discarded with the notice; 2026-11-23 budget-column row: every outcome-log row is 8 columns, columns 7-8 read from dhx-who's `DHX_WHO_STATS=1` stderr line on the payload run only, a timeout never read, malformed lines `unknown`, pre-payload exits `-`, any record short of the producer's whole shape `unknown` (two records, a key twice, no final newline, a NUL, a missing or ill-shaped field, `ok` with rows pending, a budgeted call's line without budget fields, stderr over 1 MiB), an unknown extra counter tolerated, a failed stats capture keeps the payload and runs that call unbudgeted (`unknown`: no report read); wording guard: no banned action verb / relative-age token) | `bash tests/probes/probe-dirty-tree-attribution-gate.sh` |
| `probe-session-start-dirty-tree-cap.sh` | decisions.md 2026-11-21 dirty-tree session-start cap row (design note § 5 F4/F5: the REAL dispatcher in bwrap with a 300-file allowlisted fixture tree and a stub helper printing exactly its `--max-bytes`; the hook passes 2048, the whole block reaches stdout, the dispatcher's whole stdout stays under 10,000 chars; a helper ignoring the cap is absorbed by the hook's 2048-byte backstop) | `bash tests/probes/probe-session-start-dirty-tree-cap.sh` |
| `probe-hermetic-tier-no-tree-writes.sh` | decisions.md 2026-09-17 hermetic-tier-refuses-live-capture row + baseline-publish-gate row (the gate's own `--filter` invocation exports `DHX_PROBE_HERMETIC=1` while bare and live-tier invocations do not; CLASS parity is BEHAVIOURAL, not textual, and DISCOVERY is fail-closed on the mechanism rather than on a spelling — every probe referencing `XDG_RUNTIME_DIR` is a candidate that must prove itself (guarded discriminator, or comment-only references), each armed via its own assignment under whatever variable name and brace spelling it uses and run with the marker, asserting rc 0 + an explicit "arming dir present but IGNORED" line + zero writes under `.results/`, so a third such probe added later is exercised automatically and reds here. Mutation-measured 2026-09-17: the structural grep alone caught the marker being DELETED but MISSED it being INVERTED (`== "0"`, token still present); the behavioural arm catches inversion, deletion, and a newcomer latch probe that omits the guard entirely (3 mutants, all caught by name); both latches armed plus the marker writes nothing under `.results/` while the effort probe still passes its fixtures; one positive control — the same armed latch UNMARKED walks past the discriminator into the live arm and stops at the missing flag file with rc 2; the baseline publish gate withholds and then, under `DHX_PROBE_PUBLISH=1`, writes; and, per the 2026-10-09 bounded-scratch row, three withheld runs in one private `TMPDIR` leave exactly one `dhx-probe-results*` entry, the last run's printed path parses as the baseline, and no temp file survives beside it — the `$$`-suffixed pre-fix probe reds [4c] with 3, a `cp`-for-`mv` mutant reds [4e], a dropped `mv` reds [4b]/[4d]/[4e]) | `bash tests/probes/probe-hermetic-tier-no-tree-writes.sh` |
| `probe-deletion-audit-leaf.sh` | decisions.md 2026-10-03 report-only row (every deletion-carrying commit lands on the first attempt and prints a leading summary line, the stat, binary paths and the raw `-U0` patch; no token store under any name, no sentinel; a capped surface's fixed-ref footer still returns the full set after landing; exact-cap boundary; quoted binary pathnames; two mutation controls — oracle and refusal) | `bash tests/probes/probe-deletion-audit-leaf.sh` |
| `probe-deploy-dhx-hooks.sh` | decisions.md 2026-10-09 commit-bound hook delivery row (scripts/deploy-dhx-hooks.sh against a fixture repo wired through the real fleet dispatcher: deploy stamps a read-only tree whose content key is not the empty-input hash and whose pre-swap probe ran 9/9; a normal `git commit` AND a private-index `update-ref HEAD NEW OLD` landing each deploy via reference-transaction, a docs-only commit is a no-op, a lane-branch commit deploys nothing; an uncommitted truncated edit never reaches the live copy; a commit carrying a half-truncated JS guard fails the probe, keeps current, is recorded, is not re-probed, and the fix deploys; rollback pins and the trigger skips until `deploy`; cutover repoints only repo links, records exact prior targets, the live LINK follows commits and ignores worktree edits, the real health check writes hooks_wiring/hooks_delivery ok then DRIFT and LINKS:1, uncutover restores exactly; cutover refuses an undeployed target and changes nothing; concurrent deploys leave one intact current; the trigger exits 0 for every state and input; the statusline token text and width; `probe` names a truncated bash guard statically) | `bash tests/probes/probe-deploy-dhx-hooks.sh` |
| `probe-install-managed-mods-ordering.sh` | decisions.md 2026-10-22 managed-mods ordering row (`install-managed-mods.sh` step 0 refuses a commit missing a mods commit main carries, before any sudo, or an unreadable main; `--rollback` installs; a docs-only-behind pin installs; `deploy-managed-mods.sh check` prints `opt: OLDER` with a `differs:` line for an added, removed or marketplace-only change, plain DRIFT for a hand edit; since 2026-12-10 (decisions.md "Foreign managed surfaces" row) cell [11]: a drop-in `config/foreign-managed.json` names exactly reads as owned elsewhere at exit 0, a near-miss name and a missing config stay drift. Negative control: the vendored pre-change installer, sha256-pinned, rolls `/opt` back and the working-tree check names it OLDER) | `bash tests/probes/probe-install-managed-mods-ordering.sh` |
| `probe-managed-deny-floor.js` | decisions.md 2026-11-17 managed deny floor row: `config/managed-settings.d/70-dhx-deny-rules.json` holds only `permissions.deny`, its rule set equals `config/settings.json`'s (a rule on one side only is named), the deny re-evaluator refuses its Bash rules with user settings `{}` and the floor alone (allowed with no floor: negative control), and `mod-policy.js` reads the same state and managed plugins with and without it. Does not prove CC itself enforces a drop-in's deny rules (root; the operator's post-install check) | `node tests/probes/probe-managed-deny-floor.js` |
| `probe-empty-file-guard.sh` | decisions.md 2026-10-03 empty-file-guard + truncated-audit row (a PORT of the skills probe: refuses a commit turning a tracked non-empty file empty, names path + HEAD size, no retry sentinel, identical rerun refused, `DHX_ALLOW_EMPTY` exact-path override only, non-goals pass — addition, deletion, 1-byte shrink — awkward names stay paired, the incident's private-index route refused, mutation control on the empty-blob constant) |
| `probe-reviewer-payload-gate.sh` | decisions.md 2026-11-09 reviewer-shell row, "Reviewer-payload commit gate" (the 15- leaf refuses a staged non-grandfathered payload failing `scripts/reviewer-shell-routing.js`, names path:line:token and the grandfather way out; a same-commit grandfather line, the current block and a superseded block pass; a one-byte-altered block, a pathspec commit, the private-index route and a rename to a new path are refused; deletions and non-payload paths pass; mutation control on the checker's shadow token; fail-open with no checker) |
| `probe-records-owner-leaf.sh` | decisions.md 2026-12-17 "hooks `main` refuses commits on a machine that is not the records owner" row. Through the real route (gate-loader copy → HEAD snapshot → dispatcher → leaves; plus the fleet dispatcher where installed): no mark passes silently; the owner passes; a non-owner's commit and `--no-ff` merge on `main`, from the repo or a linked worktree, are refused by `00-records-owner.sh` with exit 68 before any later leaf runs, naming owner, host, ssh alias, mark and checkout; a malformed mark is refused; a branch, a detached HEAD and a mktemp clone on `main` pass; a missing cross-repo lib passes (WARN only with a mark). Mutation controls in-probe: verdict stubbed (M1), mark alone (M2). No cross-repo lib → `SKIP UNMEASURED` | `bash tests/probes/probe-records-owner-leaf.sh` |
| `probe-pre-commit-stale-index-guard.sh` | decisions.md 2026-10-15 stale-index guard port row (a PORT of the skills probe plus two port-only cells: PARITY — the leaf body below `set -uo pipefail` equals skills `main:scripts/hooks/pre-commit.d/01-stale-index-guard.sh`, with a one-byte positive control; WIRING — in a `git clone --shared` of this repo running its real committed chain, planted private-index residue refuses a bare commit at 01- before 05- runs, while `git commit -- <other>` and the exact-path `DHX_STALE_INDEX_OK` override pass the whole chain to a 99- sentinel; then residue refused under bare/`-a`/`-i`/`--allow-empty`, scoped commits immune, revert flows spared, mode-only/edited-add/rename/deletion residue caught, exact-path override only, non-goals pass, the landing recipe's private-index hook run passes, awkward names, fail-open, real-history cost, three clause mutation controls) | `bash tests/probes/probe-pre-commit-stale-index-guard.sh` |
| `probe-watch-digest-scan.sh` | decisions.md 2026-11-21 F1/F2 row (the file name is kept from the digest-scan era): the board reads and writes no watch history — with a stub `DHX_WATCH_HISTORY_CLI` whose answer carries rows, a notice and a cursor, text mode prints the board alone, never runs the CLI, writes no `history-cursor.json` (nor a temp one), leaves a stale cursor and `pointer.txt` byte- and inode-identical, attended and unattended (control: the stub run directly leaves its marker); an absent CLI changes nothing; a 256 KiB piped stdin is drained; D-19 `polls_degraded` first; `--json` runs no CLI; a `digest.jsonl` is never read. The pre-F1 banner reds 9 of 13 | `bash tests/probes/probe-watch-digest-scan.sh` |
| `probe-extractor-step-budget.sh` | decisions.md 2026-11-01 step-budget row: one extraction may make 4,096 walks and re-tokenize 1 MiB past the input's length, and past either stops without a throw. The ruled inputs with the same status unpinned and pinned (M), neither unit alone sufficing and a benign 2 MB heredoc spending nothing (U), `argForms` linear (L), the last whole pass surviving a stop (N), the deadline standing with a stub in the extractor's place (D), each consumer's mapping (C; the blocked-fetch gate's is 14i in its own probe), the funnel and the closed regex list (S). |
| `probe-guard-size-lane.sh` | decisions.md 2026-11-01 size-lane row + HP-091: past 512 KiB each Bash guard reads no further, starts supervision at once and leaves the one full read to the watched child. Refused at 1-40 MB within the verdict limit, unpinned and pinned, over a pipe (S); a benign 2 MB heredoc allowed, one whose stdin goes quiet refused with the guard's pipes closed, a small command held on stdin still a stall (P); newlines at the parent's last byte do not end the input, gh's pre-filter passes a later line (B); one constant, no environment (C). `SUITE_TIMEOUT: 240`. |
| `probe-guard-deadline.sh` | decisions.md 2026-10-15 whole-guard deadline row + HP-091 (`dhx/lib/guard_deadline.py`'s classifier, operator-ruled 2026-10-15, minor-fault escape 2026-10-29, group CPU 2026-10-30: input when the busiest live process of the stopped group ran ≥ 1.5 s on a CPU with ≥ 80% user time or ≥ 50,000 minor faults, or the whole group's CPU — live processes, waited children and zombies — reached 1.5 s at ≥ 30% user. R1–R17 run `classify` as a pure function — the line at 1.49 / 1.50 s, the veto at 79% / 80%, run-queue wait never counting, the per-process rule alone with no group total (R6), no accounting or no live process reading stall, the escape at 49,999 / 50,000 faults and only on the busiest process with X ≥ 1.5 s, a major fault never vetoing either branch; S1 `_sample` against a fake `/proc` reads a process's own fault fields, not its children's; C1 the probe seam's 2.0 s floor; T1–T6 real processes under the CLI — an eight-thread busy stub is input with every ruled trace field (fault counts included), a 1.0 s helper reaped before the cut and a sleeper are stalls, a cold file read (160 major faults, its own count checked in the trace; SKIP where the scratch filesystem keeps the pages) then compute is input; K1–K4 a supervisor SIGTERMed or SIGKILLed before its verdict, CLI and `supervise_fork`, leaves none of its watched group alive. Tooth: the demand-ratio candidate reds 14 of 15 R/C/T cells, T3 by ruling the reaped helper input at demand 0.751; the lib without the parent binding reds K1–K4, 2–3 members surviving each; the lib before the escape reds R11, R13, R17, S1, T2, T6. L1–L8 (decisions.md 2026-10-30 "guard_deadline records every cut"): the cut log — a stall cut and an input cut each append one 0600 line with the ruled fields and no argv text, a finished run appends none, `XDG_STATE_HOME` through a symlink, a symlinked log file or `$HOME` and a directory outside `$HOME` get nothing, an unwritable directory leaves the verdict and its timing unchanged, a full 1 MB log moves to `.1`, `supervise_fork` logs too, and a log write that hangs 5 s leaves both entry points' verdicts at ~2.5 s; every other cell exports `XDG_STATE_HOME` outside `$HOME`. Tooth: the lib before the log reds L1, L1i, L6, L7; a walk without `O_NOFOLLOW` reds L3, L3h; a file open without it reds L3f; a synchronous writer, or a forked one that keeps the supervisor's descriptors, reds both L8 legs. R18–R20 and L9–L10 (decisions.md 2026-10-30 "the CLI's cut log never names the guard's own group leader"): `classify(procs, exclude=)` keeps the excluded pid out of the pick unless it is the last live process, and leaves the pick alone when it matches nothing; with the CLI's sample patched, a leader out-running a stalled sleep is not the record's culprit (`sleep` is, rc 98), and a leader that is the group's only live process still is. Tooth: the lib before the exclusion reds R18–R20 and L9, and L1 about a third of the time. R21–R26, R23b, R23c, S2, T5c–T5e, T7 (decisions.md 2026-10-30 "the deadline counts the whole group's CPU"): the group rule at 1.49 / 1.50 s and 29 / 30 % user, churn's 22 % share a stall, the per-process rule deciding first; `_sample` reads cutime / cstime; under a parent that ignores SIGCHLD both entry points start the work with it at default and the CLI keeps the command's exit status; `supervise_fork` runs from a worker thread and keeps a caller's handler (PIN); four loops of 0.2 s children are input. Tooth: the lib before group CPU reds R21–R26, R23b, R23c, S2, T5c, T5d, T7 and L1) | `bash tests/probes/probe-guard-deadline.sh` (~12 s) |

## Running all probes

```bash
for p in tests/probes/probe-*.{js,sh}; do
  case "$p" in
    *.js) node "$p" ;;
    *.sh) bash "$p" ;;
  esac
  echo "---"
done
```

Exit code propagates from each probe; a red run exits non-zero.
