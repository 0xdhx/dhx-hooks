# LIVE_RUNTIME Classification

Authored 2026-08-20. Companion to `SAFE_FOR_LIVE.md`, answering a different
question about the same probe set.

## The three axes

| tag | question it answers | untagged means |
|---|---|---|
| `SAFE_FOR_LIVE` | *May this probe touch live state?* | **refused** — never assume safety |
| `LIVE_RUNTIME` | *Can an upstream install flip this probe's verdict with the repository unchanged?* | **`no`** — assume hermetic, keep gating on it |
| `HERMETIC_TIER` | *Is this probe cheap enough to run on every commit?* | **`yes`** — assume cheap, keep gating on it |

The defaults point in different directions on purpose. Each fails toward the
safe side of its own question: an unclassified probe must not be *run* against
live state, and an unclassified probe must not be *dropped* from the commit gate.
A new live probe that forgets its tag therefore lands in the tier that runs more
often, never the one that runs less. The same holds for cost — a probe that
forgets `HERMETIC_TIER` keeps gating commits.

### Why cost needed its own axis (2026-09-05)

`probe-sync-mirror-publish-gate.sh` blocked two unrelated commits by timing out
at the 30s per-probe cap: it runs the real publisher five times, each doing a
full-history `git filter-repo`, so it measures 28s idle / 50s under load and is
**O(commits)** — it worsens permanently as history grows.

Neither existing tag could express that without lying. `SAFE_FOR_LIVE: no` would
claim the probe is unsafe to run (it is not — it pushes to a mktemp bare repo and
its network read is read-only). `LIVE_RUNTIME: yes` would claim an upstream
install can flip its verdict (it cannot). Either would have been a false answer
written to buy a scheduling outcome — and a tag that lies is precisely the defect
`probe-hermetic-tier-contract-parity.sh` was built to prevent, after an
over-claiming summary corrupted a downstream design in 2026-08.

Cost is a genuinely third question, so it got a third tag. **Reclassifying is not
deleting:** a `HERMETIC_TIER: no` probe must be given a home that actually runs
it, named in its own header. The mirror probe's home is the weekly rehearsal in
`.github/workflows/publish-mirror.yml`, which already checks out full history and
installs `git-filter-repo` for the same reasons the probe is slow.

## Why the tier exists

`scripts/verify-hook-patterns.sh` check #8 used to run the whole suite whenever a
commit staged `dhx/*.js` or `tests/probes/*` — 223 of 1245 tracked files. Six of
those probes assert against the installed `~/.claude/gsd-core`, so a
`/dhx:sym gsd-update` in another session could flip a commit's verdict without the
repository changing. On 2026-08-19 exactly that happened: a `statusline-wrapper.js`
version bump sat blocked behind an unrelated statemd mirror red, on a shared tree
with concurrent sessions.

Measured over 120 days: 1659 commits, ~450 arming the trigger, against **21
gsd-core reconciliations since April — one per ~6 days**. The gate was checking an
install-triggered invariant at commit time, ~22 times per breakage it could catch.

Commit time is the wrong event for an install-triggered check. The split moves the
live differentials to the event that can actually break them, and keeps them
un-skippable with a version stamp rather than with a blast radius.

## The rule

> A probe belongs in the live tier iff a `/dhx:sym gsd-update` alone can change its
> verdict with the repository unchanged. **Time-to-green is explicitly NOT the
> axis** — see `docs/decisions.md` 2026-08-20 for why that hypothesis was tested
> and rejected.

`LIVE_SUBJECT` declares the repo files whose staging should make the probe gate a
commit. Staging any of them arms check 8b wherever the file lives (2026-10-30;
before then only `dhx/*.js` and `tests/probes/*` did). A commit that stages such a
subject and nothing under `dhx/*.js` or `tests/probes/*` runs the live probe without
the hermetic tier or the live-tier freshness check (sealed against the commit's own index since
2026-11-02, so the bytes it runs are the bytes being committed); staging the probe file itself,
which lives under `tests/probes/`, still arms both. An empty `LIVE_SUBJECT` is meaningful, not an omission: it marks a probe
whose red is cleared by a **live-state action**, never by a repo edit, so no commit
should ever be held for it.

## What this tier does NOT guarantee

Added 2026-08-23, after a consumer was built on the wrong reading of it.

The rule above is **narrow on purpose**: one axis, one event class. The hermetic tier's
only guarantee is that a `/dhx:sym gsd-update` cannot flip a verdict in it. It is
**not** a guarantee that a probe's verdict is a pure function of the repository, and
nothing here has ever promised that. Two things a hermetic probe may legitimately do:

- **Read live configuration.** `probe-v1-1-1-gate.sh` reads live state in three of its
  four gates (a git-log epoch, `~/.claude/read-once/reads.jsonl`, and the process table via
  one `ps` snapshot). It is correctly tiered: no gsd-core install flips any
  of them. Every one of those gates carries a runnable seam
  (`DHX_PROBE_LEGACY_FILE` and friends) — the seams exist for callers that need
  determinism, and are deliberately **not** defaulted, because a probe that stubs out
  every live read asserts nothing about the machine while still reporting green.
- **Assert on an absolute path.** `scripts/verify-hooks.sh` checks that `~/.claude/hooks/*`
  resolve into the delivered tree's `dhx/` at its absolute path: the deployed copy
  `/home/dhx/.local/share/dhx-guards/current/dhx/` (`scripts/lib/dhx-delivery.sh` `dd_live_root`).
  That is a fact about the installation: no copy of the tree at another path satisfies it, and
  the sealed runner's pinned delivery view (below) does.

### The consequence: a copy at another path false-passes; a same-path jail is the supported place

This is the practical bite, and it is not obvious until you try. On 2026-08-23 the
`DHX_RED_COMMIT` work needed to answer *"was the tier green at the parent commit?"*.
Four ways of reconstructing that tree were measured against a live tree the tier
reports **GREEN** (a record of that day; the conclusion below supersedes its reading):

| oracle | result |
|---|---|
| `git archive HEAD` | 4 false reds |
| `git worktree add --detach` | **VETOED** by the XR-29 reference-transaction guard |
| `git clone --shared` | 2 false reds |
| `git clone --shared` + `install-hooks.sh` | 1 false red, **irreducible** |

The gate shipped using **staged attribution** instead — deciding from what the commit
stages, which needs no reconstruction at all. See `docs/decisions.md` 2026-08-23 and the
header of `tests/probes/probe-red-commit-attribution.sh`.

The 2026-10-22 commit-tier design round (`reports/2026-10-22-commit-tier-design-round/README.md`)
found the worse failure those reds hid: **a copy of the tree at any other path false-PASSES.**
22 probes name `/home/dhx/repos/hooks/...` by absolute path, so a clone elsewhere tests the
primary's hooks rather than its own — a break planted in a clone's hook read 17/0, the same
break mounted over the real path read 4/13. So `git archive`, a neutral-path clone and the
deployed archive are not places to run this tier at all, however their red counts look.
A linked worktree is the same kind of copy. Measured there on 2026-12-12: of the 39 tier probes that
mention this repository's path, 16 name a file under it as their subject, and all 16 stayed green on a
worktree commit that broke every one of those files; inside the jail all 16 went red.
**From a linked worktree run `bash scripts/worktree-tier.sh`** (`docs/scripts-reference.md`).

**The supported place is `scripts/sealed-run.sh`** (2026-10-31): the candidate mounted over
`/home/dhx/repos/hooks` in a private mount namespace, HEAD at the base and the index at the
candidate (so a hook the candidate adds reads PEND, not MISS, in `verify-hooks.sh`), the
primary's objects read-only, the candidate's own git hooks linked, and the delivery folder
replaced by a pinned view whose `current` holds exactly the candidate's code trees, so
`~/.claude/hooks/*` reaches candidate bytes and still resolves into `dd_live_root` at its
absolute path. The 2026-08-23 "irreducible"
red (`probe-v1-1-1-gate.sh`) is gone there while delivery is cut over (`dd_active` reads
`cutover.tsv`). Its `--trace` mode fails a run that reads outside the candidate; it is an
audit, not a per-commit step (strace roughly doubled wall time on 2026-10-31). Which runs
commit time sends through it is the commit-tier ruling's call
(`docs/prompts/2026-10-21-hooks-commit-tier-design-prompt.md` step 3). Cells:
`tests/probes/probe-sealed-run.sh`.

### Considered and rejected: making the tier actually repo-pure

Sweeping every hermetic probe until the name is literally true was rejected. It fights
an axis that was chosen on measured evidence rather than by omission; it is unbounded
(a screening grep flags candidates but cannot separate "reads live state" from "reads
live state in a way that can flip"); it would subtract coverage from the commit gate to
make a description accurate; and the only consumer that ever needed purity — the
parent-reconstruction oracle — is abandoned. If a future consumer needs a repo-pure
tier, it needs a **new** tag and a new roster, not a redefinition of this one.

## Roster

| Probe | LIVE_SUBJECT | Flip demonstrated by | What clears a red |
|---|---|---|---|
| `probe-gsd-secret-guard-watch.sh` | `dhx/dhx-gsd-secret-guard-watch.sh`, `config/gsd-secret-guard-baseline.json` | a comment line appended to a scratch-`$HOME` copy of `gsd-secret-read-guard.js` (its `lib/` copied beside it) → [18] red, rc=1, 22/1; the faithful copy 23/0 (2026-11-08). Live: [18] red in five worker attempts on 2026-11-03 and 2026-11-05 | repo, **minutes** — confirm [15]-[17], [23] still refuse, then re-record `config/gsd-secret-guard-baseline.json` from `bash dhx/lib/gsd-guard-pin.sh --record ~/.claude/hooks/gsd-secret-read-guard.js`. A release that moves only the version line stays green (2026-11-30) |
| `probe-cc-circuit-breakers-live.sh` | `config/cc-circuit-breakers.txt` | live: the installed CC 2.1.332 against the 2.1.330 baseline → rc=1, `DRIFT on 2.1.332` (2026-11-26); a baseline `--print`ed from 2.1.332 → rc=0. Worker: red in 42 attempts on 8 days while the cell sat in `probe-cc-circuit-breakers-wiring.sh` (section C). The flipping install is a **CC** release | repo, **session** — read the drift, record the operator's acceptance in `docs/decisions.md`, re-cut `config/cc-circuit-breakers.txt` with `--print`; a build compiled ahead of time is a named SKIP (the monitor's exit 4, 2026-12-10), never a pass and never a red |
| `probe-cc-leak-check-wording-live.sh` | `config/cc-leak-check-wording.txt` | live: the installed CC 2.1.332 against the 2.1.330 baseline → rc=2, EMPTY on `sendmessage-resume`, the six other regions DRIFT (2026-11-26); `CLAUDE_CODE_EXECPATH` at the pinned 2.1.330 → rc=0. Worker: red in 35 attempts on 9 days while the cell sat in `probe-cc-leak-check-wording-pin.sh` (`[14]`). The flipping install is a **CC** release | repo, **minutes** for a reworded literal (re-pin with `--print`), a **session** for an EMPTY region (re-fit the anchor per HP-099 first); a build compiled ahead of time is a named SKIP (the monitor's exit 4, 2026-12-10), never a pass and never a red |
| `probe-gsd-hook-version-mirrors-runtime.sh` | `dhx/statusline-wrapper.js` | copied `VERSION` 1.11.0 → 1.12.0 → rc=1 | repo, **seconds** — one-line marker bump |
| `probe-statemd-phase-line-lint.js` | `dhx/dhx-statemd-phase-line-lint.js` | dropped the name field-rung from copied `state.cjs` → 2 diverge of 30, rc=1 | repo, **session** — re-derive the mirror |
| `probe-deferred-gate-disjointness.sh` | `dhx/dhx-deferred-check.sh`, `dhx/dhx-milestone-close-blocker-pretooluse.sh`, `dhx/dhx-milestone-close-blocker-check.sh` | renamed `scanDeferredItems` in copied `audit.cjs` → rc=1 | repo, **session** — re-open the decisions row |
| `probe-stale-hooks-filter-retired.js` | `dhx/statusline-wrapper.js` | dropped a `# gsd-hook-version:` header from a copied installed hook → rc=1 | upstream/repo, session |
| `probe-gsd-roots-resolve.sh` | `dhx/dhx-gsd-canonical-mirror-gate.sh`, `scripts/dhx-gsd-triad.sh`, `scripts/dhx-draft-buffer.sh` | demonstrated by absence of `skills/gsd-*` (weaker: not a faithful install simulation); manifest staleness demonstrated 2026-10-06 against a fixture HOME (non-object `.files`, missing member, `.version` 1.16.0 vs VERSION 1.15.0 — 5/5 red) | repo, session |
| `probe-gate-6-canonical-mirror-discipline.sh` | *(none — deliberate)* | appended a line to the copied live `ui-review.md` → rc=2 | **live state** — re-apply the fork |
| `probe-cc-matcher-routing-fingerprint.sh` | `tests/probes/probe-updatedinput-producer-disjointness.sh`, `tests/probes/lib/cc-matcher-routing-fingerprint.py`, `config/cc-matcher-routing.tsv` | a one-token router mutant presented as the newest build under a synthetic `CC_VERSIONS_DIR` → rc=1 CHANGED (section D2, runs every time). The flipping install is a **CC** release, not a gsd-core one | repo, **session** — re-derive `BASH_MATCHER_FILTER` against the new cluster, then `--record`; a compiled build is a section-C SKIP (UNMEASURED) — measured by `probe-cc-matcher-routing-live.sh` |
| `probe-cc-matcher-routing-live.sh` | `tests/probes/probe-updatedinput-producer-disjointness.sh`, `tests/fixtures/cc/matcher-routing-vectors.json`, `tests/probes/lib/matcher-routing-live.py`, `tests/probes/lib/matcher-routing-live-api.py` | live, 2026-12-10: 31/0 on `CC_BINARY=…/2.1.337` (js-bundle) and on 2.1.341 (aot) at the same tree; a selector-source copy with routes_bash's `"*"` arm dropped (`MRL_ROUTES_SOURCE`) → `[v-star]` FAIL, rc=1, 30/1 on both; the `neg-case` vector flipped (`MRL_VECTORS`) → `[v-neg-case]` FAIL, rc=1; `MRL_CLI_TIMEOUT=0.3` and `CC_BINARY=/bin/true` → `SKIP UNMEASURED`, 0/0. The flipping install is a **CC** release (its matcher routing) | repo, **session** — re-derive `BASH_MATCHER_FILTER` against the measured routing (the FAIL names the matcher and which side said what), re-run; a fixture-column FAIL is a fixture fix (minutes); UNMEASURED is cleared by no edit — read the named reason and re-run |
| `probe-cc-tweaks-qualify-live.sh` | `scripts/cc-tweaks-qualify.py`, `mods/dhx-tweaks/hooks/register.ts`, `config/managed-settings.d/58-dhx-tweaks.json` | opt-in, 2026-12-17: 6/0 on 2.1.345, 2.1.349 and 2.1.351 at the same tree; a qualifier whose cache key left out the managed policy → [5] red (a cached PASS with the mod not enabled). The flipping install is a **CC** release: one that stops composing `act_dont_rederive` or rewords the `plugin.register: … admitted` debug line reds [1] | upstream, **minutes** — re-pick the section (never loosen the verdict), or re-measure the admission line and update `ADMIT_RE` |
| `probe-mods-log-episode-live.sh` | `scripts/lib/mods-scan.js` | `REG_RX` reworded to `plugin.registered:` and `BUILT_RX` to `assembled for` in copied `mods-scan.js` → rc=1 each; an in-probe `REG_RX`-broken copy must also fail on every run. The flipping install is a **CC** release (its debug-log wording), not a gsd-core one | repo, **session** — re-fit `BUILT_RX`/`REG_RX` to the new lines, re-run the HP-077 cells |
| `probe-pre-skill-shell-command-wiring.sh` | `dhx-plugin/plugins/dhx/hooks/hooks.json` | measured 2026-11-26: the manifest without its `PreSkillShellCommand` block → `[S1]`, `[L1b]`, `[L1c]`, `[L3]` red while the `[L2]` control stays green; a malformed block (`hooks:"oops"`) → `[L3]` red on CC's own `Failed to load session plugin` line; a drifted twin (`timeout` 5 → 9) → `[S2]` red; an installed build without the event (2.1.330) → `NOTE`. The flipping install is a **CC** release (the event's routing, refusal text or load validation) | repo, **session** — read the event's contract on the new build (payload, `[not run: …]` text, load errors), re-fit the cell, re-run the mutants |
| `probe-cache-write-costs-fresh.js` | `config/cache-write-costs.json` | a scratch `HOME` whose `.local/bin/claude` resolves to a versions-dir entry `2.1.343` (21 releases past the file's `2.1.322`) → `[2]` red, rc=1; `2.1.342` (exactly the 20-release bound) → rc=0 (2026-11-10). The flipping install is a **CC** release; the bound is a re-measure schedule, not an accuracy guarantee (N15 F2, 2026-11-10) | repo, **minutes** — re-run the free ccmine re-measure in the probe's header and commit `config/cache-write-costs.json` |
| `probe-read-guard-model-set-pin.sh` | `scripts/lib/cc-build-kind.js` | live: the same commit is 5/5 on `CC_BINARY=…/2.1.337` and red at [2] on 2.1.341 (2026-12-10, before the `aot` skip) | **upstream** — a set change: re-run the tripwire, update HP-058, re-pin `PINNED_SET` (repo, minutes); a compiled build SKIPs |
| `probe-cc-grep-operand-extractor-live.sh` | `tests/fixtures/cc/grep-operand-vectors.json`, `tests/probes/lib/grep-operand-run.js`, `scripts/lib/cc-build-kind.js` | live: 19/0 on `CC_BINARY=…/2.1.337`, 7 anchor cells red on 2.1.341 at the same commit (2026-12-10, before the `aot` skip) | **upstream/repo** — re-derive the structural anchors (session); census NOTEs are never reds; a compiled build SKIPs |

Every flip above was produced by mutating a **copy** of `~/.claude/gsd-core` under a
scratch `$HOME`. The live runtime was never mutated.

### Considered and excluded

`probe-gsd-canonical-mirror-gate-tiered-outcome.sh` references
`~/.claude/gsd-core/...` and `~/.claude/agents/gsd-ui-auditor.md`, but uses them as
**path strings only** — its backup-meta is a mktemp fixture and
`dhx-gsd-canonical-mirror-gate.sh` never stats the target file. Referencing a live
path is not the same as asserting on live content.

The remaining probes that read live paths without a fake `$HOME` (29 of the 35
surveyed) depend on `~/.claude/dhx-tools/*` or `~/.ccs/shared/settings.json`. They
carry a real and *measured* version of this hazard — five of them flip, and one
(`c90d734`, 2026-05-22) already blocked a clean-HEAD commit — but **they cannot join
this roster, and that is a ruling, not a backlog item.**

`~/.claude/dhx-tools/` is 33 symlinks into `~/repos/<skills-monorepo>/scripts/` and
`~/repos/cross-repo/scripts/` — live working trees, not an installed snapshot. There
is no install event and no version file, so there is nothing for a freshness stamp to
key on; a content hash over two peer repos' `scripts/` trees would go stale on every
keystroke in either. The tier's safety comes entirely from `#8c` being able to ask
"has the live tier run against the *currently installed* gsd-core and Claude Code?", and
that question has no counterpart here.

The answer for that class is to **de-pin** — those probes assert on upstream *source
text*, and one reds on a pure `headerFor` → `headerLabel` rename with zero behavioural
change. See `docs/decisions.md` § 2026-08-20 "The non-gsd live-dependent probes…" and
`.planning/backlog/2026-08-20-non-gsd-live-dependent-probes-untiered.md`.

The tag is still named `LIVE_RUNTIME` rather than `GSD_FLIPPABLE` — a naming choice made
before the ruling above, kept because it costs nothing. Do not read it as a reserved slot
for that class.

## Invocation

```bash
# hermetic tier — what pre-commit check #8a runs
bash scripts/run-probes.sh --filter SAFE_FOR_LIVE=yes --filter LIVE_RUNTIME=no

# live tier + stamp — run after a gsd-core install; clears the 8c block
bash scripts/run-probes.sh --filter SAFE_FOR_LIVE=yes --filter LIVE_RUNTIME=yes --stamp

# bare — UNCHANGED, still the whole suite (health.sh --probes, sync-public-mirror.sh)
bash scripts/run-probes.sh
```

`--stamp` writes `tests/probes/.results/live-tier/status.json` (gitignored,
machine-local) recording the key the tier **ran against** and which probes were red.
It is written on failure too — gating the write on success would reinstate the deadlock
this split removes. Since 2026-10-30 (`scripts/lib/live-tier-record.sh`, the one reader
and writer):

- **One record per repository** (2026-12-12). A linked worktree reads and writes its
  primary checkout's file: the key describes the box, never a checkout, so one run from
  any of them clears 8c for all. The run covers the live probes of the checkout it ran
  in, so prefer the primary: a lane behind `main` clears 8c without running a live probe
  `main` has gained. `failing` holds that run's verdicts and only feeds 8c's NOTE; 8b
  re-runs a probe on the committing bytes.
- **The key** is gsd-core `VERSION`, every installed Claude Code build (enumerated as the
  fingerprint probe does) and the build `~/.local/bin/claude` resolves to, captured when
  the run *starts* — an install landing mid-run leaves the record stale, so 8c asks again.
  A versions dir that cannot be listed or a link that resolves nowhere records `unknown`,
  which never matches; an absent link records `none`, which does.
- **A stale key refuses** with the one command, for either input (steer-point
  2026-10-30). The tier does not run inline at commit time.
- **A pass clears a red.** A live probe green under 8b moves from `failing` to `cleared`,
  on the 8b-only arming path too, while the record's key matches the installed one. A
  commit-time red is never written. `--stamp` and the clear share one lock, and a full run
  keeps out of `failing` any probe cleared after it started. Age never clears.

Enforced by `tests/probes/probe-live-runtime-tier.sh`.
