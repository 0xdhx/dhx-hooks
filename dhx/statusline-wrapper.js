#!/usr/bin/env node
// gsd-hook-version: 1.25.0
//   ^ MIRRORS live gsd-core VERSION (~/.claude/gsd-core/VERSION) — do NOT hand-bump
//     on wrapper edits. Only /dhx:sym gsd-update (step 9) sets this; it is a
//     reconciliation-lineage stamp, NOT a wrapper-content version. A hand-bump
//     overshoots the real gsd-core line (1.4.6 overshot live 1.4.5, 2026-06-15).
//     Guard: tests/probes/probe-gsd-hook-version-mirrors-runtime.sh
// Patterns: HP-013, HP-014, HP-016, HP-019, HP-025, HP-026, HP-031, HP-032, HP-034, HP-053, HP-054, HP-056, HP-064, HP-070, HP-077, HP-106
// Statusline wrapper — pipes stdin through dhx-statusline.js, appends git/cache/burn.
// Previously delegated to gsd-statusline.js; switched 2026-04-18 to dhx-owned renderer
// so dhx-specific segments (compact model, CCS letter, conditional line 2, repo signals)
// can evolve without coupling to /gsd-update's install path.

const { execFile, spawn } = require('child_process');
const crypto = require('crypto');
const fs = require('fs');
const path = require('path');
const os = require('os');

// Resolve renderer via ~/.claude/hooks/ (not __dirname, which follows symlinks)
const STATUSLINE_SCRIPT = path.join(os.homedir(), '.claude', 'hooks', 'dhx-statusline.js');

// Repo-signals (R/T/B) computation moved out of the renderer on 2026-04-28 so
// the wrapper can place signals AFTER cache/git on line 1 (live-signal cluster
// reads cache → git → signals left-to-right). require()ing the renderer module
// is safe — its top-level runStatusline() is gated by `require.main === module`.
const { getRepoSignals, formatLine2Signals } = require(STATUSLINE_SCRIPT);

// Gate top-level stdin wiring on direct invocation so probe-harness
// require()s don't hang waiting for stdin to close.
if (require.main === module) runMain();

function runMain() {
let input = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', chunk => input += chunk);
process.stdin.on('end', () => {
  // PROBE-01 capture branch (D-16) — file-gated; no-op when ${XDG_RUNTIME_DIR:-/tmp}/dhx-statusline-stdin-probe absent.
  // Run-id propagation channel: flag file content (env var doesn't reach this sibling subprocess from the probe's bash).
  const probeDir = (process.env.XDG_RUNTIME_DIR || '/tmp') + '/dhx-statusline-stdin-probe';
  const flagPath = probeDir + '/flag';
  //
  // SESSION-TARGETED (2026-09-18). The flag MAY carry a `session=<uuid>` line after
  // the run id. When it does, ONLY the session whose payload `.session_id` matches
  // writes the capture; every other live session on this machine no-ops here.
  //
  // Why: without that predicate this is a machine-global channel, so the probe judged
  // whichever session refreshed first while stamping its corpus cell from the HOST's
  // `claude --version`. Those are the same string only on a single-version host. A
  // session started before an upgrade keeps its own binary for life, so on this box
  // they diverge for that session's whole lifetime — measured 2026-09-18, six
  // consecutive captures landed payloads from five sessions across 2.1.275 and
  // 2.1.276 while `claude --version` read 2.1.276 throughout. The mislabel is
  // unfalsifiable after the fact: the probe's EXIT trap removes the capture and the
  // cell records the payload's key NAMES, never its version VALUE.
  //
  // A flag with NO `session=` line keeps the old any-session behaviour, so an older
  // probe still captures against a newer wrapper.
  if (fs.existsSync(flagPath)) {
    try {
      let runId = 'latest';
      let wantSession = '';
      try {
        const lines = fs.readFileSync(flagPath, 'utf8').split('\n').map(s => s.trim()).filter(Boolean);
        if (lines.length && !lines[0].startsWith('session=')) runId = lines[0];
        const sline = lines.find(s => s.startsWith('session='));
        if (sline) wantSession = sline.slice('session='.length);
      } catch { /* fall back to latest, untargeted */ }

      // An unattributable payload must not be published. A parse failure means we
      // cannot prove whose session produced this, so we decline rather than guess —
      // the host's version is not evidence about a payload it did not produce, and
      // falling back to it recreates the defect exactly where attribution is weakest.
      let eligible = true;
      if (wantSession) {
        eligible = false;
        try { eligible = JSON.parse(input).session_id === wantSession; } catch { eligible = false; }
      }

      if (eligible) {
        // temp-file + rename, not a bare writeFileSync: writeFileSync truncates in
        // place, and the probe polls for a NON-EMPTY file. A torn read therefore
        // surfaces as `captured-payload-not-json` — a malfunction the probe would
        // report as a real finding. rename(2) within one directory is atomic.
        const captureFile = probeDir + '/capture-' + runId + '.json';
        const tmpFile = captureFile + '.' + process.pid + '.tmp';
        fs.writeFileSync(tmpFile, input);
        fs.renameSync(tmpFile, captureFile);
      }
    } catch { /* probe-only */ }
  }

  let data = {};
  let cwd;
  try {
    data = JSON.parse(input);
    cwd = data.workspace?.current_dir || process.cwd();
  } catch {
    cwd = process.cwd();
  }

  // ONE bounded transcript-tail parse per refresh (arc N7, f30) — shared by the
  // cache-TTL segment, the bust classifier, and the telemetry writers. Sync +
  // fail-soft: a parse error yields null (segment hides, telemetry skips).
  let transcriptTail = null;
  try {
    if (data.transcript_path) transcriptTail = parseTranscriptTail(data.transcript_path);
  } catch { transcriptTail = null; }

  // Telemetry writes happen BEFORE the async render fan-out: statusline
  // processes are cancellation-prone and an event lost mid-render is a gap in
  // the spool. Sync, advance-gated (at most one write per completed API call),
  // fail-soft via the statusline error log — never blocks the render.
  try {
    recordCacheTelemetry(data, transcriptTail);
  } catch (e) {
    appendStatuslineError({
      ts: new Date().toISOString(),
      segment: 'cacheTelemetry',
      error_message: String((e && e.message) || e),
      error_stack_first_line: ((e && e.stack) || '').split('\n')[0],
      cwd,
    });
  }

  // Run the dhx renderer, git info, cache-age, ccburn, health cache, and drift check in parallel.
  // ccburn renders synchronously from the stdin rate_limits payload — no subprocess (2026-05-29).
  // Each branch is wrapped via withSegmentDiag so a thrown exception in any one
  // segment yields a red `⚠ <segment>?` sigil + a JSONL log line instead of
  // collapsing the entire statusline to silent empty (2026-04-26 #4 self-diag).
  Promise.all([
    withSegmentDiag('renderer',   runRenderer(input)),
    withSegmentDiag('git',        getGitInfo(cwd)),
    withSegmentDiag('cacheAge',   getCacheAge(data, transcriptTail)),
    withSegmentDiag('ccburn',     buildCcburnFromStdin(input)),
    withSegmentDiag('firstPrompt', getFirstUserPrompt(data)),
    withSegmentDiag('health',     readHealthCache(data && data.session_id)),
    withSegmentDiag('drift',      checkDrift(data)),
    withSegmentDiag('fleet',      readFleetFeed()),
    withSegmentDiag('watch',      readWatchHealth(data && data.session_id)),
    withSegmentDiag('rnet',       readRecoveryNet()),     // recovery-net observer cache: fail-silent, not sigil-generating
    withSegmentDiag('leakGc',     readLeakGcStale()),     // agent-leak janitor unresolved sweep: fail-silent, not sigil-generating
    withSegmentDiag('skillPressure', readSkillPressure()),  // D-01/D-02/D-03: fail-silent, not sigil-generating
    withSegmentDiag('wslPressure',   readWslPressure()),    // wsl-pressure cadence alarm: fail-silent, not sigil-generating
    withSegmentDiag('wslProbeBroken', readWslProbeBroken()), // wsl-pressure PROBE-BROKEN (dead-monitor): fail-silent, not sigil-generating
    withSegmentDiag('wslState', readWslPressureState()),     // wsl-pressure CURRENT state (disk warn + active): fail-silent, not sigil-generating
    withSegmentDiag('claudeCapBypass', readClaudeCapBypass()), // claude-cap bypass (census flag): fail-silent, not sigil-generating
    withSegmentDiag('wslMonitor', readWslMonitorState()),   // wsl-stack producer-liveness: fail-silent, not sigil-generating
  ]).then(([rendererR, gitInfoR, cacheAgeR, burnOutputR, firstPromptR, healthR, driftR, fleetR, watchR, rnetR, leakGcR, skillPressureR, wslPressureR, wslProbeBrokenR, wslStateR, claudeCapBypassR, wslMonitorR]) => {
    // Process each segment — fire the sigil + log if it threw, else pass-through.
    const ts = new Date().toISOString();
    function unwrap(result, fallback) {
      if (!result.error) return result.value;
      appendStatuslineError({
        ts,
        segment: result.segmentName,
        error_message: String((result.error && result.error.message) || result.error),
        error_stack_first_line: ((result.error && result.error.stack) || '').split('\n')[0],
        cwd,
      });
      return fallback(result.segmentName);
    }
    const sigil = computeSegmentSigil;
    const rendererOutput = unwrap(rendererR,   name => sigil(name)); // string carrying the sigil; split below yields [sigil, ''].
    const gitInfo        = unwrap(gitInfoR,    name => sigil(name));
    const cacheAge       = unwrap(cacheAgeR,   name => sigil(name));
    const burnOutput     = unwrap(burnOutputR, name => sigil(name));
    const firstPrompt    = unwrap(firstPromptR, name => sigil(name));
    const health         = unwrap(healthR,     name => ({ front: sigil(name), tail: '' }));
    const driftWarning   = unwrap(driftR,      name => sigil(name));
    // fleet is fail-silent (D-03d): its own try/catch returns '' on ANY error,
    // so the rejection arm here uses a '' fallback (NOT a sigil) as defense in
    // depth. A `⚠ fleet?` sigil would be the OPPOSITE of silence — fleet must
    // never reach the sigil path. Deliberately omitted from sigilCount below so
    // a (theoretically impossible) fleet rejection can't bump the meta-glyph either.
    const fleetWarning   = unwrap(fleetR,      () => '');
    // watch-health is fail-silent (D-09) exactly like fleet: its own try/catch
    // returns '' on ANY error, so the rejection arm uses a '' fallback (NOT a
    // sigil) — a `⚠ watch?` sigil would be the opposite of silence. Deliberately
    // omitted from sigilCount below so a (theoretically impossible) rejection
    // can't bump the meta-glyph either.
    const watchWarning   = unwrap(watchR,      () => '');
    // recovery-net (2026-10-20) is fail-silent exactly like fleet / watch: its own try/catch
    // returns { front: '', tail: '' } on ANY error, so the rejection arm does too (NOT a sigil),
    // and it is omitted from sigilCount. An OBJECT because it feeds both the front (faults) and
    // the red tail (fail events).
    const rnet           = unwrap(rnetR,       () => ({ front: '', tail: '' }));
    const rnetWarning    = rnet.front;
    // The janitor's unresolved sweep is fail-silent the same way: '' on ANY error, omitted from
    // sigilCount, never a current session fault, and it joins the red tail beside rnet's.
    const leakGcWarning  = unwrap(leakGcR, () => '');
    // skillPressure is fail-silent (D-01): own try/catch → '' on ANY error.
    // Do NOT add to sigilCount — a `⚠ skillPressure?` sigil contradicts fail-silent.
    const skillPressureWarning = unwrap(skillPressureR, () => '');
    // wsl-pressure is fail-silent like fleet/watch/skillPressure: own try/catch → '' on ANY
    // error. Deliberately omitted from sigilCount — a `⚠ wslPressure?` sigil would contradict
    // fail-silent (and the segment already renders its own ⚠ on a real trip).
    // An OBJECT since 2026-12-09: `token` renders (empty once acknowledged), `fault` feeds the
    // meta-glyph (ignores the ack), like claudeCapBypass.
    const wslTrip = unwrap(wslPressureR, () => ({ token: '', fault: '' }));
    // wsl-pressure probe-broken (dead-monitor) is fail-silent exactly like the trip reader:
    // own try/catch → '' on ANY error. Deliberately omitted from sigilCount — a
    // `⚠ wslProbeBroken?` sigil would contradict fail-silent (the segment renders its own
    // ⚠ on a real break, and an absent flag is the healthy/silent state).
    const wslProbeBrokenWarning = unwrap(wslProbeBrokenR, () => '');
    // wsl-pressure current state (2026-12-09) is fail-silent the same way: own try/catch →
    // WSL_STATE_UNKNOWN on ANY error, omitted from sigilCount. An OBJECT: `disk` is the guest-disk
    // { token, fault } pair (token renders in front, fault feeds the glyph — they diverge on the
    // warn tier), and `active` gates the trip latch's glyph participation below.
    const wslState = unwrap(wslStateR, () => WSL_STATE_UNKNOWN);
    const wslDisk = wslState.disk;
    // claude-cap bypass is fail-silent exactly like the wsl readers: own try/catch →
    // { token: '', fault: '' } on ANY error. Deliberately omitted from sigilCount — a
    // `⚠ claudeCapBypass?` sigil would contradict fail-silent (the segment renders its own
    // token on a real bypass, and an absent flag is the healthy/silent state). An OBJECT,
    // like wslMonitor, because the token and the meta-glyph fault DIVERGE on one arm: a
    // misplaced-only flag renders a dim token but is not a current session fault.
    const claudeCapBypass = unwrap(claudeCapBypassR, () => ({ token: '', fault: '' }));
    // wsl-stack producer-liveness is fail-silent exactly like the three flag readers: own
    // try/catch → { token: '', kind: null } on ANY error. Deliberately omitted from
    // sigilCount — a `⚠ wslMonitor?` sigil would contradict fail-silent. NOTE the fallback
    // shape: this segment returns an OBJECT (token + state kind), not a bare string, because
    // composeWslFront below needs the kind to arbitrate which stale flags to suppress.
    const wslMonitor = unwrap(wslMonitorR, () => ({ token: '', kind: null }));
    // sigilCount is the count of segments that crashed this refresh — fed to
    // computeMetaGlyph below as one of its OR-aggregated inputs.
    const sigilCount = [rendererR, gitInfoR, cacheAgeR, burnOutputR, firstPromptR, healthR, driftR]
      .filter(r => r.error).length;
    // The renderer may emit one or two lines. Line 1 carries identity +
    // runtime telemetry (model, ctx bar, dir, repo signals); line 2, when
    // present, carries GSD state. Cache/git append to line 1; ccburn now
    // prepends line 2 (2026-04-27 quick task 260427-u89). Advisory health
    // lands on whichever line is last so it never scrolls out of the user's
    // eye line — line 2 when we have one, line 1 otherwise.
    const [rendererLine1, rendererLine2 = ''] = rendererOutput.trimEnd().split('\n');

    // Line 1 append order (locked 2026-04-28):
    //   model → ctx → cache → git → signals
    // - cacheAge BEFORE gitInfo so static budget signal precedes live VCS state.
    // - signals (R/T/B) come from getRepoSignals + formatLine2Signals (imported
    //   from the renderer module so the helpers stay single-source-of-truth).
    //   Placed AFTER git so the live-signal cluster reads left→right by recency.
    // - ccburn (burnOutput) moves OFF line 1 entirely; it prepends line 2
    //   below to group with the other budget/context signals.
    let line1 = rendererLine1;
    if (cacheAge) line1 += ` \x1b[2m│\x1b[0m ${cacheAge}`;
    if (gitInfo)  line1 += ` \x1b[2m│\x1b[0m ${gitInfo}`;
    const signals = formatLine2Signals(getRepoSignals(cwd));
    if (signals)  line1 += ` \x1b[2m│\x1b[0m ${signals}`;

    // Front-of-stack (orange 208, left of Claude/cwd): drift + critical health
    // (session-wiring degraded: plugin_keys, settings_chain). Separate segments
    // keep concerns distinct — drift says "restart", health says "/dhx:sym repair".
    // Order: drift first (session identity), then health (session wiring).
    const front = [];
    // The wsl cluster (trip → producer-liveness → probe-broken → guest-disk → cap-bypass) is composed by
    // the pure composeWslFront() rather than pushed member-by-member, because the liveness
    // state ARBITRATES: a flag whose producer is confirmed stale is an unvouched last-known
    // state and must not keep rendering as a current RED verdict. The trip always survives
    // (durable by decision); pressure-stale suppresses probe-broken; census-stale suppresses
    // cap-bypass; the guest-disk token is never suppressed (last reading stays honest).
    // See composeWslFront for the full rationale and the ordering lock.
    for (const token of composeWslFront({
      trip: wslTrip,
      monitor: wslMonitor,
      broken: wslProbeBrokenWarning,
      disk: wslDisk,
      bypass: claudeCapBypass,
    })) front.push(token);
    if (driftWarning) front.push(driftWarning);
    if (health.front) front.push(health.front);
    // Fleet drift (SURF-02): a third orange-208 front member, additive only.
    // Order: drift (session identity) → health (session wiring) → fleet
    // (cross-repo convention drift). Local-session warnings precede the broader
    // fleet signal. Silent at zero / error; `conv:?` when stale or unvouched.
    if (fleetWarning) front.push(fleetWarning);
    // Watch-health (cross-repo D-08): a fourth orange-208 front member, additive.
    // Order placed after fleet — both are cross-repo signals; watch:stale /
    // watch:Nfail report upstream-watch checker health; `watch:?` when the cache
    // predates this CC process. Silent when healthy / error.
    if (watchWarning) front.push(watchWarning);
    // Recovery net (2026-10-20, S5): `rnet:Nfault` — an enrolled repo's snapshot trigger is off or
    // overridable. After watch: a cross-repo machinery signal like fleet and watch.
    if (rnetWarning) front.push(rnetWarning);
    // Skill-pressure (D-03, R-05): fifth orange-208 front member. Aggregate token
    // ⚑N — silent at zero pressure. Order: drift → health → fleet → watch →
    // skill-pressure (local-session warnings precede cross-repo, then skill state).
    if (skillPressureWarning) front.push(skillPressureWarning);
    if (front.length > 0) {
      line1 = front.join(' \x1b[2m|\x1b[0m ') + ' \x1b[2m|\x1b[0m ' + line1;
    }

    // Meta-glyph (2026-04-26 #2b; input set re-derived from the stated contract
    // 2026-08-15). Leftmost ∙/⌃. Prepend AFTER the front composition above so the
    // full leftmost order is:
    //   meta-glyph SP <front-with-pipes> SP <renderer-line1>...
    // Existing detail unchanged — this only adds one glyph + space at column 0.
    //
    // CLASSIFICATION SITE. Every front contributor is either in this array or named
    // in computeMetaGlyph's "DOES NOT PARTICIPATE" block with a reason — adding a
    // front member without doing one or the other fails
    // probe-statusline-metaglyph-front-agreement.js. Read the contract there first.
    //
    // These are the READER OUTPUTS, not composeWslFront's rendered tokens: that
    // function suppresses probe-broken/cap-bypass when their producer is stale, and
    // a suppressed-but-real fault must still warn. Presentation suppression must
    // never manufacture a false green.
    const currentFaults = [
      wslMonitor.token,        // wsl:monitor-dead    — wsl telemetry unvouchable now
      wslProbeBrokenWarning,   // wsl:probe-broken    — pressure unknowable now
      // wsl trip (wsl:bash=N / rss= / orphan= / slice= / disk-trip) — the LATCH, gated on the
      // producer's current-state field (2026-12-09):
      // a fault only while the latest run is itself critical on a process class. Never on the
      // flag's presence (that would make ⌃ mean "uncleared records"); unknown (no state file)
      // does not raise it, which is the pre-2026-12-09 behaviour, and a dead producer raises
      // ⌃ through wslMonitor.token above. `fault` ignores an acknowledgement: ack hides the
      // token, never a current critical reading. The probe pins this exact gated form.
      wslState.active === true ? wslTrip.fault : '',
      wslDisk.fault,           // wsl:disk (critical tier only) — guest under 120 GB now
      claudeCapBypass.fault,   // claude:seam-broken / uncapped — cap bypassed now ('' for
                               // claude:misplaced: capped by the wrong scope, a tracked
                               // placement gap that moves per daemon restart, not a fault
                               // of this session — lighting ⌃ for days would teach ∙ to lie)
      driftWarning,            // session stale now
      health.front,            // session wiring degraded now
      // NOT fleetWarning         — cross-repo convention drift (boundary held 2026-05-23).
      // NOT watchWarning         — cross-repo watch-checker health, its own channel.
      // NOT rnetWarning          — cross-repo recovery-net wiring (2026-10-20), its own channel;
      //                            its fail-event tail is kept out of health.tail for the same reason.
      // NOT leakGcWarning        — a cache janitor's unresolved sweep (2026-11-05), not this session.
      // NOT skillPressureWarning — workflow backlog, not current session health.
    ];
    const metaGlyph = computeMetaGlyph(currentFaults, health.tail, sigilCount);
    line1 = metaGlyph + ' ' + line1;

    // ccburn (2026-04-27 quick task 260427-u89): moves to line 2 head — the
    // budget/context row groups with GSD state. firstPrompt (2026-05-20 quick
    // task 260520-34p, replaces 2026-04-27 lastPrompt) slots between ccburn and
    // the GSD block — frozen session anchor (first non-synthetic user prompt)
    // next to budget signals, before live GSD state. Gate semantics preserved:
    // line 2 emits when ANY of {burnOutput, firstPrompt, rendererLine2,
    // health.tail} is present. The filter+join idiom keeps an empty piece from
    // leaving a stray dim pipe in front of the next.
    const line2Pieces = [];
    if (burnOutput)    line2Pieces.push(burnOutput);
    if (firstPrompt)   line2Pieces.push(firstPrompt);
    if (rendererLine2) line2Pieces.push(rendererLine2);
    let line2 = line2Pieces.join(' \x1b[2m│\x1b[0m ');

    // Advisory health (fork/symlink state) — red tail, session still works.
    // Prefer line 2 so it sits next to ccburn/GSD rather than crowding line 1.
    // Tail-health falls back to line 1 only when line 2 would otherwise be
    // empty (no ccburn, no GSD content).
    // The recovery-net fail-event token (`⚠ rnet:Nfail`, red) joins the same tail; it is not
    // passed to computeMetaGlyph above (see the NOT rnetWarning line).
    // So does the agent-leak janitor's `⚠ leak-gc:stale <N>d` (see the NOT leakGcWarning line).
    const tailAll = [health.tail, rnet.tail, leakGcWarning].filter(Boolean).join(' ');
    if (tailAll) {
      if (line2) line2 += ` \x1b[2m│\x1b[0m ${tailAll}`;
      else       line1 += ` \x1b[2m│\x1b[0m ${tailAll}`;
    }

    // Single-line collapse for narrow terminals (mobile termius/mosh/tmux):
    // CC reserves N rows above the prompt for statusline; on small mobile screens
    // there isn't enough free height for both rows and line 2 silently drops.
    // Setting DHX_STATUSLINE_SINGLELINE=1 in the shell that launches `claude`
    // joins both lines with the same dim pipe used between segments instead of
    // emitting `\n`. Set per-profile (e.g. mobile CCS profile env) so desktop
    // sessions retain the two-row layout.
    const singleLine = process.env.DHX_STATUSLINE_SINGLELINE === '1';
    const sep = singleLine ? ' \x1b[2m│\x1b[0m ' : '\n';
    process.stdout.write(line2 ? `${line1}${sep}${line2}` : line1);
  }).catch(() => {
    // If everything fails, output nothing — don't break the statusline
  });
});
} // runMain

// Pipe the raw stdin JSON into the dhx renderer and capture stdout
function runRenderer(stdinData) {
  return new Promise((resolve) => {
    const child = spawn(process.execPath, [STATUSLINE_SCRIPT], {
      stdio: ['pipe', 'pipe', 'ignore'],
    });
    let out = '';
    child.stdout.on('data', chunk => out += chunk);
    child.on('close', () => resolve(out));
    child.on('error', () => resolve(''));
    child.stdin.write(stdinData);
    child.stdin.end();
  });
}

// ccburn segment — rendered directly from the statusline stdin's rate_limits.
//
// 2026-05-29 rewrite: dropped the ccburn subprocess + the global
// ~/.cache/dhx/ccburn-json.json cache + `ccburn collect`. Root cause of the
// "wrong / fluctuating between windows" reports: that cache was GLOBAL, but the
// ccburn store it cached is PER-CCS-PROFILE (ccburn keys its data dir on
// CLAUDE_CONFIG_DIR → .ccburna / .ccburnb / .ccburnc). Single-flight meant
// whichever profile's window won the 30s race wrote ITS profile's reading into the
// one shared cache, so every window displayed one random profile's number, flipping
// each refresh. Compounded inside ccburn: it prefers its newest SQLite row when
// <120s old (fed by per-window `collect`) over the live API, so an idle window
// poisoned the shared store with its frozen-stale rate_limits. See
// docs/statusline-wrapper.md § ccburn segment + docs/decisions.md 2026-05-29 row.
//
// CC already ships authoritative usage in stdin's `rate_limits` (same source as
// /usage), so we render it ourselves — no subprocess, no cache, no collect, just
// arithmetic on data runMain already parsed. Each window shows ITS OWN
// account-accurate usage. The 2026-05-25 storm/orphan class (D-14) is now
// structurally impossible for this segment: there is nothing to spawn.
//
//   rate_limits.five_hour = { used_percentage, resets_at }   → session (5h window)
//   rate_limits.seven_day = { used_percentage, resets_at }   → weekly  (7d, all models)
//
// `resets_at` is epoch-seconds today; ISO strings are tolerated for forward-compat
// (ccburn's own collector normalized both, so CC has emitted both across versions).
//
// Pace → color: ccburn derived pace from burn-rate history we don't hold
// in-process, so we reconstruct it as utilization-vs-fraction-of-window-elapsed
// (the 5h / 7d window lengths are fixed by limit type). behind = under the clock
// (conserving), ahead = over it (will deplete early), within tolerance = on pace.
// Two symmetric floor overrides bypass pace: a near-exhausted limit
// (≥ DHX_CCBURN_RED_AT, default 90%) is forced to `ahead` so it never reads calm,
// and a barely-used limit (≤ DHX_CCBURN_BLUE_AT, default 5%) is forced to `behind`
// so low/zero usage always reads as conserving rather than neutral-dim at a fresh
// window's start. A side whose resets_at is already in the past is window-expired
// (an idle window CC hasn't refreshed yet) → skipped, never shown stale.

// Pace palette: behind / on-pace / ahead colors. DHX_CCBURN_PALETTE picks one;
// default is the user-chosen mix (cyan / dim / red). All switchable live, no edit.
const CCBURN_PALETTES = {
  default:    { behind: '\x1b[36m',      on: '\x1b[2m',        ahead: '\x1b[31m' },
  'ice-fire': { behind: '\x1b[36m',      on: '\x1b[2m',        ahead: '\x1b[38;5;208m' },
  traffic:    { behind: '\x1b[32m',      on: '\x1b[33m',       ahead: '\x1b[31m' },
  quiet:      { behind: '\x1b[2;32m',    on: '\x1b[2m',        ahead: '\x1b[31m' },
  gradient:   { behind: '\x1b[38;5;75m', on: '\x1b[38;5;179m', ahead: '\x1b[38;5;203m' },
  'bold-hot': { behind: '\x1b[32m',      on: '\x1b[2m',        ahead: '\x1b[1;31m' },
};
// Utilization at/above this forces `ahead` (red) regardless of pace. 0-100 → fraction.
const CCBURN_RED_AT = (() => {
  const v = Number(process.env.DHX_CCBURN_RED_AT);
  return Number.isFinite(v) && v > 0 && v <= 100 ? v / 100 : 0.90;
})();
// Utilization at/below this forces `behind` (conserving) regardless of pace. 0-100 → fraction.
const CCBURN_BLUE_AT = (() => {
  const v = Number(process.env.DHX_CCBURN_BLUE_AT);
  return Number.isFinite(v) && v >= 0 && v <= 100 ? v / 100 : 0.05;
})();
const CCBURN_PACE_TOL = 0.05;                                  // ± band around budget pace for `on`
const CCBURN_WINDOW_SECS = { five_hour: 5 * 3600, seven_day: 7 * 86400 };

// Palette resolution — file trumps env trumps default. The statusline runs as a
// child of `claude` and inherits its launch-time env, so DHX_CCBURN_PALETTE only
// applies if exported BEFORE `claude` started (a restart). The override file is
// re-read every refresh, so it's the LIVE switch: `echo traffic >
// ~/.config/dhx/ccburn-palette` flips the palette on the next refresh, no restart.
// Both the path-env and the file contents are read per call so the override is
// fully live (and probe-overridable). Unknown names in either source → default.
function resolveCcburnPalette() {
  const file = process.env.DHX_CCBURN_PALETTE_FILE
    || path.join(process.env.XDG_CONFIG_HOME || path.join(os.homedir(), '.config'), 'dhx', 'ccburn-palette');
  try {
    const name = fs.readFileSync(file, 'utf8').trim();
    if (CCBURN_PALETTES[name]) return CCBURN_PALETTES[name];
  } catch { /* no override file (ENOENT) — fall through to env/default */ }
  return CCBURN_PALETTES[process.env.DHX_CCBURN_PALETTE] || CCBURN_PALETTES.default;
}

// resets_at → epoch seconds. Accepts an epoch number (seconds) or an ISO string;
// returns null on anything else so the caller skips that side.
function ccburnResetSecs(v) {
  if (typeof v === 'number' && Number.isFinite(v)) return v;
  if (typeof v === 'string') {
    const t = Date.parse(v);
    if (!Number.isNaN(t)) return Math.floor(t / 1000);
  }
  return null;
}

// Classify pace from utilization (0-1) vs the fraction of the window elapsed.
// Symmetric floor overrides short-circuit pace: ≥ CCBURN_RED_AT → 'ahead'
// (near-exhaustion), ≤ CCBURN_BLUE_AT → 'behind' (barely used / conserving).
// Red is checked first so it wins a (misconfigured) overlap. Returns one of
// 'behind' | 'on' | 'ahead' — the palette keys.
function ccburnPace(util, secsToReset, windowSecs) {
  if (util >= CCBURN_RED_AT) return 'ahead';
  if (util <= CCBURN_BLUE_AT) return 'behind';
  if (!Number.isFinite(windowSecs) || windowSecs <= 0) return 'on';
  const budgetPace = 1 - secsToReset / windowSecs;             // fraction of window elapsed
  if (util > budgetPace + CCBURN_PACE_TOL) return 'ahead';
  if (util < budgetPace - CCBURN_PACE_TOL) return 'behind';
  return 'on';
}

// Render-path entry (sync): build the ccburn line straight from the stdin payload.
// `nowSecs` is injectable for probes; defaults to wall clock. Returns '' when
// rate_limits is absent/empty or every side is window-expired — the segment hides,
// matching the prior no-data behavior. No I/O, no subprocess.
function buildCcburnFromStdin(stdinData, nowSecs) {
  let data;
  try { data = typeof stdinData === 'string' ? JSON.parse(stdinData) : stdinData; }
  catch { return ''; }
  const rl = data && data.rate_limits;
  if (!rl || typeof rl !== 'object') return '';

  const pal = resolveCcburnPalette();
  const now = Number.isFinite(nowSecs) ? nowSecs : Date.now() / 1000;
  const DIM = '\x1b[2m', R = '\x1b[0m';
  const parts = [];

  for (const key of ['five_hour', 'seven_day']) {
    const lim = rl[key];
    if (!lim || typeof lim !== 'object') continue;
    const pctRaw = Number(lim.used_percentage);
    if (!Number.isFinite(pctRaw)) continue;
    const resetSecs = ccburnResetSecs(lim.resets_at);
    // Already reset, but this (idle) window's rate_limits hasn't refreshed → skip.
    // Never render an expired side — that was the cross-profile "100%" staleness bug.
    if (resetSecs == null || resetSecs <= now) continue;
    const secsToReset = resetSecs - now;
    const util = Math.max(0, Math.min(1, pctRaw / 100));
    const pace = ccburnPace(util, secsToReset, CCBURN_WINDOW_SECS[key]);
    const dur = formatBurnDuration(secsToReset / 60);
    parts.push(`${pal[pace]}${Math.round(pctRaw)}%${R}${dur ? ` ${DIM}(${dur})${R}` : ''}`);
  }
  if (parts.length === 0) return '';
  return parts.join(` ${DIM}·${R} `);
}

// --- Per-segment self-diagnosis (2026-04-26 statusline observability bundle #4) ---
//
// Promise.all in runMain previously had a single outer .catch() that swallowed
// any thrown exception inside ANY of the 6 branches and emitted "" — a silent
// empty statusline indistinguishable from "no segments to show." Crash diagnosis
// required mid-incident shell instrumentation. The wrap below converts each
// branch into a {value, error, segmentName} envelope so the wrapper can:
//
//   1. Substitute a red `⚠ <segment>?` sigil where the segment's output would
//      have been (preserves layout — sigil sits in the same column).
//   2. Append a structured JSON line to ~/.cache/dhx/statusline-errors.jsonl
//      so the operator can replay the crash off-line.
//   3. Continue rendering the OTHER 5 segments — a single segment's failure no
//      longer collapses the entire render.
//
// INVARIANT: Log writer failure (mocked appendFile/statSync/renameSync throw)
// MUST NOT propagate out of appendStatuslineError. The outer try/catch swallows
// EVERYTHING — disk-full, permission-denied, or any unforeseen I/O error must
// not block the render path.
//
// INVARIANT: A structured warning that bubbles through readHealthCache (e.g.,
// {front: "plugin-keys:MISSING", tail: ""}) is NOT a thrown exception and MUST
// NOT trigger the sigil — that would be double-reporting the same condition.
// Only thrown rejections inside the Promise.all branch fire the sigil.
//
// Probe: tests/probes/probe-statusline-self-diag.js exercises the rotation,
// log-writer-failure resilience, clean-path no-write, and shape contract.
const STATUSLINE_ERROR_FILE = path.join(os.homedir(), '.cache', 'dhx', 'statusline-errors.jsonl');
const STATUSLINE_ERROR_MAX_BYTES = 1_000_000;

function appendStatuslineError(entry) {
  try {
    const line = JSON.stringify(entry) + '\n';
    try {
      const st = fs.statSync(STATUSLINE_ERROR_FILE);
      if (st.size + line.length > STATUSLINE_ERROR_MAX_BYTES) {
        fs.renameSync(STATUSLINE_ERROR_FILE, STATUSLINE_ERROR_FILE + '.prev');
      }
    } catch { /* first write — file absent, nothing to rotate */ }
    fs.appendFile(STATUSLINE_ERROR_FILE, line, () => {});
  } catch { /* writer failure must never block the statusline */ }
}

// Wrap a segment promise so it always resolves to {value, error, segmentName}.
// Never rejects — caller can destructure without try/catch noise.
function withSegmentDiag(segmentName, promise) {
  return Promise.resolve(promise).then(
    value => ({ value, error: null, segmentName }),
    error => ({ value: null, error, segmentName })
  );
}

// Build the canonical sigil string for a crashed segment. Exposed so probes can
// pin the format without re-parsing the wrapper source. Format:
// `\x1b[31m⚠ <name>?\x1b[0m` — red `⚠ name?` reset.
function computeSegmentSigil(segmentName) {
  return `\x1b[31m⚠ ${segmentName}?\x1b[0m`;
}

// --- Meta-glyph composition (2026-04-26 statusline observability bundle #2b) ---
//
// THE CONTRACT (stated as a proposition, 2026-08-15 — read this before adding an input):
//
//   Dim green ∙  = this session, and the telemetry needed to assess it, are
//                  CURRENTLY trustworthy.
//   Bright yellow ⌃ = a CURRENT condition makes this session unsafe, stale,
//                  degraded, or materially untrustworthy.
//
// Latched history and workflow backlogs DO NOT participate — they keep their own
// front tokens. This is a proposition, not an enumeration, precisely because the
// prior four-input enumeration (drift + health.front + health.tail + sigilCount)
// was written when the front stack had two members and was never revisited as it
// grew to nine. Four members joined the front stack across two later arcs without
// ever being checked against it; three of them belonged. Classify against the
// proposition; `probe-statusline-metaglyph-front-agreement.js` fails the suite if
// a front contributor is left unclassified.
//
// PARTICIPATES (current-truth):
//   wsl:monitor-dead   — the producer vouching for the wsl flags is dead; current
//                        wsl safety state is unknowable
//   wsl:probe-broken   — the pressure probe itself is broken; same
//   wsl trip token     — GATED (2026-12-09): only while the producer's current-state file says
//   (wsl:bash=N, rss=,   the latest run was critical on a process class (`active`). The latch
//   orphan=, slice=,     itself still cannot establish current state; the state file can, so
//   disk-trip)           the trip participates through it and never through the flag's presence.
//                        An ACKED trip renders '' and so drops out too; the next `!!` run writes
//                        a new trip_id, which re-raises both the token and this input.
//   wsl:disk (crit)    — the guest is under the 120 GB critical bar now (the warn tier renders
//                        an orange token but is lead time, not a current fault: fault '')
//   claude:seam-broken — the concurrent-claude cap is bypassed NOW
//   driftWarning       — the CC install advanced under a live session; stale now
//   health.front       — session wiring degraded now
//   health.tail        — session advisory now (renders on line 2, not in front)
//   sigilCount         — a statusline segment threw on THIS refresh
//
// DOES NOT PARTICIPATE, and why (do not re-litigate without reading these):
//   wsl trip token,    — the bare LATCH: readWslPressure() parses a FROZEN capture written at
//   ungated              trip time, so its number is the number AT TRIP. Wired on presence it
//                        would redefine green from "currently healthy" to "no uncleared
//                        records". It participates only through the gate above. Unknown
//                        (no state file yet, malformed) does not raise ⌃: pressure.log stays
//                        mtime-only on the render path (D-14; the 2026-04-26 capture-pane wedge).
//   wsl:disk (warn)    — the 200 GB / 20 GiB-a-day warn: lead time before the critical bar.
//   fleet / watch /    — cross-repo and workflow-backlog signals, not this session's
//   skillPressure        health. Boundary affirmed 2026-05-23; each is its own channel.
//   rnet               — cross-repo recovery-net wiring and fail events (2026-10-20): machinery
//                        state of other repos, not this session's; its own channel, same boundary.
//
// WHY THE INPUTS ARE SOURCE VALUES, NOT RENDERED TOKENS (load-bearing): composeWslFront()
// SUPPRESSES probe-broken/cap-bypass when their producer is stale. Deriving glyph state
// from what got rendered would let presentation suppression manufacture a false green.
// The call site passes the reader outputs, so a suppressed-but-real fault still warns.
//
// Why a meta-glyph at all: a session with no health warnings shows nothing in the
// front-of-stack zone — users can't distinguish "all good" from "statusline broken /
// not running". An explicit dim green ∙ confirms the pipeline is alive AND clean.
// It must therefore RENDER IN EVERY STATE — presence-vs-absence is the only detector
// for "the watcher itself is dead" (2026-04-26; never conditionally emit it).
//
// Color non-collision: meta-glyph green 70 + yellow 220 are distinct from
// critical 208 + advisory red 31 + sigil red 31. (Sigil and advisory share the
// red palette but never co-locate — sigil sits where the segment's normal
// output would have been; advisory sits at the tail.)
//
// `currentFaults` is an ARRAY of participating front-member source values (falsy ==
// not firing) rather than N positional scalars: the seven-argument signature this
// replaces is what made the drift possible, and the array gives the classification a
// single site the probe can assert against.
function computeMetaGlyph(currentFaults, healthTail, sigilCount) {
  const warn = (currentFaults || []).some(Boolean) || !!healthTail || sigilCount > 0;
  // Hairline glyphs: ∙ (U+2219 bullet operator, dim green) for clean / ⌃ (U+2303
  // up arrowhead, bright yellow) for warn. Chosen 2026-04-26 over solid ● / ▲ to
  // recede on the clean path while preserving the third-state distinction —
  // presence-vs-absence still detects "watcher dead." Colors unchanged.
  return warn ? '\x1b[38;5;220m⌃\x1b[0m' : '\x1b[2;38;5;70m∙\x1b[0m';
}

// Minutes → compact duration. Rules:
//   <1m   → "<1m"
//   <1h   → "XXm"        (e.g. "47m")
//   <6h   → "XhXXm"      (e.g. "1h58m") — minute zero-padded for alignment
//   <24h  → "Xh"         (drop minutes, long-tail reads don't need them)
//   ≥24h  → "Nd"         (days, no hours — weekly reset is often multi-day)
// null/undefined/negative → '' so the segment hides the duration entirely.
function formatBurnDuration(minutes) {
  if (minutes == null || !Number.isFinite(minutes) || minutes < 0) return '';
  if (minutes < 1) return '<1m';
  if (minutes < 60) return `${Math.floor(minutes)}m`;
  if (minutes < 360) {
    const h = Math.floor(minutes / 60);
    const m = Math.floor(minutes % 60);
    return `${h}h${String(m).padStart(2, '0')}m`;
  }
  if (minutes < 1440) return `${Math.floor(minutes / 60)}h`;
  return `${Math.floor(minutes / 1440)}d`;
}

// Plugin-registry drift detector. Catches clobber of the downstream registry
// files CC's plugin resolver reads at session start — `plugins/known_marketplaces.json`
// and `plugins/installed_plugins.json` — distinct from the settings-key clobber
// class (HP-017) that `plugin_keys` already covers. Those two registry files
// sit under `$CLAUDE_CONFIG_DIR/plugins/`; settings.json is where the user
// *declares* a marketplace, but the resolver reads the downstream files to
// *locate* it. When they drift out of sync, every new session's plugin hooks
// silently fail to load. The 2026-04-24 incident: dhx-local was absent from
// known_marketplaces.json for ~50 min despite settings declaring it; dhx-plugin
// SessionStart hooks didn't fire; the existing plugin_keys check passed because
// settings was fine.
//
// Runs inline in the statusline — not via a plugin hook — so the detector is
// immune to the exact failure mode it catches (statusline is registered via
// statusLine.command in settings.json and loaded at CC startup, not through
// the plugin resolver). See HP-025.
//
// Scope: dhx-local marketplace + dhx@dhx-local plugin only. Broader coverage
// across all enabled plugins is tempting but noisy — CC sometimes leaves
// official plugins in transient orphan states that heal on the next session.
// Widen after the narrow detector proves stable.
//
// Returns the first-matched state token (priority order below) or '' when
// clean. Simultaneous faults collapse to the highest-priority token;
// recovery is `/dhx:sym repair` regardless.
//
// Priority:
//   1. UNREADABLE:<basename>      ENOENT or EACCES on km or installed_plugins
//   2. BADJSON:<basename>         JSON.parse failure on km or installed_plugins
//   3. MISSING:dhx-local          km lacks the extraKnownMarketplaces entry
//   4. PATH:dhx-local             realpath mismatch across
//                                 settings.extraKnownMarketplaces.dhx-local.source.path,
//                                 km.dhx-local.source.path, km.dhx-local.installLocation
//                                 (only checked when source.source === "directory")
//   5. UNINSTALLED:dhx@dhx-local  installed_plugins.json lacks the plugin
//   6. DISABLED:dhx@dhx-local     settings.enabledPlugins[x] !== true but plugin
//                                 present in installed_plugins
//
// INVARIANT: 6 drift states + clean. Probe:
// tests/probes/probe-plugin-registry.sh exercises every negative state plus a
// clean-state assertion against the live registry files.
//
// STARTUP SUPPRESSION WINDOW (added 2026-04-28). CC's plugin resolver runs
// asynchronously during session-init and may not have written
// known_marketplaces.json by the time the first statusline refresh fires —
// producing a transient `registry:MISSING:dhx-local` warning that resolves
// itself within ~5-15s. Suppress for `REGISTRY_STARTUP_SUPPRESS_MS` (default
// 30s) anchored on the drift snapshot file's mtime (≈ session start; written
// by checkDrift's first invocation). Persistent failures still surface after
// the window — the suppression is bounded, not absolute. Snapshot absent →
// first refresh → in startup → suppress (race fail-safe; self-resolves on
// the next refresh once checkDrift writes the file). Env override
// `DHX_REGISTRY_SUPPRESS_MS=0` disables the window entirely (used by probes
// that test the detector itself; users who want strict immediate firing can
// set it too).
const REGISTRY_STARTUP_SUPPRESS_MS = (() => {
  const raw = parseInt(process.env.DHX_REGISTRY_SUPPRESS_MS, 10);
  return Number.isFinite(raw) && raw >= 0 ? raw : 30_000;
})();
function checkPluginRegistry(configDir, sessionId) {
  const MK = 'dhx-local';
  const PLUGIN = 'dhx@dhx-local';

  // Startup suppression — see REGISTRY_STARTUP_SUPPRESS_MS comment above.
  // Skip the check when sessionId absent (caller didn't pass — probably an
  // ad-hoc invocation; keep historical behavior of firing immediately) or
  // when the env override is 0 (probes/strict mode).
  if (sessionId && REGISTRY_STARTUP_SUPPRESS_MS > 0) {
    const ageMs = driftSnapshotAgeMs(sessionId);
    if (ageMs === null) return ''; // snapshot absent → in startup window
    if (ageMs >= 0 && ageMs < REGISTRY_STARTUP_SUPPRESS_MS) return '';
  }

  // Settings is the declaring source — this is the gate. If settings is
  // unreadable/unparseable, or doesn't declare dhx-local, we skip silently:
  //   (a) settings_chain and plugin_keys already cover settings-side faults,
  //   (b) a fresh environment with no dhx declaration shouldn't trip
  //       UNREADABLE/BADJSON on downstream registry files that wouldn't
  //       matter to a resolver that never looks for dhx-local anyway.
  // This ordering is what makes the detector scope-safe in probe harnesses
  // (probe-health-suffix.js runs with an empty fake HOME + empty
  // CLAUDE_CONFIG_DIR and must not fire registry warnings).
  let settings;
  try {
    const settingsReal = fs.realpathSync(path.join(configDir, 'settings.json'));
    settings = JSON.parse(fs.readFileSync(settingsReal, 'utf8'));
  } catch { return ''; }

  const declared = (settings.extraKnownMarketplaces || {})[MK];
  if (!declared) return ''; // nothing declared — nothing to verify

  const kmPath = path.join(configDir, 'plugins', 'known_marketplaces.json');
  const ipPath = path.join(configDir, 'plugins', 'installed_plugins.json');

  // Distinguish UNREADABLE (file gone / permission denied) from BADJSON (file
  // present, parse fails) — operator needs to know whether to rebuild the
  // file or repair its content.
  let km, ip;
  for (const [p, label] of [[kmPath, 'known_marketplaces.json'], [ipPath, 'installed_plugins.json']]) {
    let raw;
    try { raw = fs.readFileSync(p, 'utf8'); }
    catch { return `UNREADABLE:${label}`; }
    try {
      const parsed = JSON.parse(raw);
      if (p === kmPath) km = parsed; else ip = parsed;
    } catch { return `BADJSON:${label}`; }
  }

  if (!(MK in km)) return `MISSING:${MK}`;

  // Path equality only applies to directory-source marketplaces. Github-source
  // marketplaces are tracked via the repo and installLocation is CC-managed;
  // comparing paths would false-positive on every refresh.
  if (declared.source && declared.source.source === 'directory') {
    const entry = km[MK];
    const settingsPath = declared.source.path;
    const kmSourcePath = entry.source && entry.source.path;
    const kmInstallLocation = entry.installLocation;
    let rSettings, rKmSource, rKmInstall;
    try { rSettings = fs.realpathSync(settingsPath); } catch { rSettings = settingsPath; }
    try { rKmSource = kmSourcePath ? fs.realpathSync(kmSourcePath) : ''; } catch { rKmSource = kmSourcePath; }
    try { rKmInstall = kmInstallLocation ? fs.realpathSync(kmInstallLocation) : ''; } catch { rKmInstall = kmInstallLocation; }
    if (!rSettings || !rKmSource || !rKmInstall ||
        rSettings !== rKmSource || rSettings !== rKmInstall) {
      return `PATH:${MK}`;
    }
  }

  // Enablement side: settings.enabledPlugins declares intent,
  // installed_plugins.json records the install. Both must line up.
  const enabled = settings.enabledPlugins && settings.enabledPlugins[PLUGIN];
  const plugins = (ip && ip.plugins) || {};
  if (!(PLUGIN in plugins)) return `UNINSTALLED:${PLUGIN}`;
  if (enabled !== true) return `DISABLED:${PLUGIN}`;

  return '';
}

// Read health cache written by dhx-health-check.sh (SessionStart).
// Returns { front, tail } — each is a rendered warning segment or empty string.
//
// Two tiers by operational consequence:
//   CRITICAL (orange 208, front-of-stack): session-wiring degraded. plugin_keys
//     MISSING ⇒ plugin hooks silently not firing; settings_chain non-ok ⇒
//     ~/.claude/settings.json stopped tracking CCS. Either of these means the
//     session's mutation pipeline is partially broken — deserves the same
//     visual weight as the drift "restart" warning, next to CC's always-visible
//     permission-bypass banner.
//   ADVISORY (red, appended): fork/symlink state — patches REGRESSED,
//     read-guard REGRESSED, missing_symlinks > 0. The session still works;
//     these are long-term maintenance signals. Appended red matches their
//     lower priority.
// Both tiers share `/dhx:sym repair` as the recovery command, so each gets its
// own trailing suffix — the segments are visually distinct and users may only
// glance at one, so duplicating the direction outweighs the 15-char savings.
//
// Publisher override: sym-health.json is written by the skills-repo `/dhx:sym`
// status/audit/repair commands — the authoritative source for plugin_keys
// (same process that runs `claude plugin enable` publishes the result). When
// fresh (<1h via checked_at) AND STAMPED FOR THIS LANE, its plugin_keys
// replaces health.json's. This lets mid-session `/dhx:sym repair` clear the
// warning within 60s instead of waiting for the next SessionStart.
// Stale/missing/malformed/foreign → defer to health.json, which already carries
// the SessionStart-time direct jq check.
//
// The stamp gate is load-bearing (2026-09-15). That publisher computes its
// verdict from a PER-LANE input — $CLAUDE_CONFIG_DIR/settings.json — and writes
// it to one $HOME-anchored file every CCS lane shares. Freshness alone let the
// last lane to run /dhx:sym win, and this reader applied the foreign answer a
// SECOND time at render, after dhx-health-check.sh had already taken it. The
// failure is a FALSE-CLEAN: lanes normally link settings.json to the same
// ~/.ccs/shared/settings.json and agree, so it costs nothing until the one case
// the detector exists for — a lane whose own link has broken, masked by a
// healthy lane's `ok`.
//
// Deferring to health.json is genuinely lane-local now, which is what makes the
// refusal cheap rather than a downgrade: dhx-health-check.sh applies the same
// stamp gate, so the value it wrote is either this lane's own jq check or a
// publish stamped for this lane. The accepted cost is freshness, not
// correctness — a lane that did not itself run the repair clears at its next
// SessionStart rather than within 60s. Computing a live lane-local verdict here
// instead was considered and rejected: it would mint a SECOND bash/JS predicate
// pair to keep in agreement, to buy back a window the brief deliberately scoped
// to the repairing lane.
// Producer + schema: ~/repos/skills/docs/decisions/2026-09-15-sym-health-lane-stamp.md
//
// CORRECTED 2026-09-15 — this used to read "INVARIANT: sole runtime reader of
// ~/.cache/dhx/health.json", and that was false. A source sweep across both repos
// (anchored on the exact basename, since `health.json` as a substring also matches
// the unrelated dhx-watch-health.json and dhx-selftest-health.json) found a SECOND
// runtime reader: the skills repo's dhx/sym/references/sym-gsd-update-report.md
// runs `jq` against this file in two blocks — step 12.45(c) and step 12.5 check 2 —
// and hard-exits on .settings_chain, .read_guard, .plugin_keys and .hooks_wiring.
// So a schema change here reaches a consumer in another repo.
//
// The live rule, which is what the old invariant was reaching for: the fields that
// reader gates on out of health.json are all MACHINE-WIDE and all stay at the top
// level of it. Removing or renaming any of them breaks `/dhx:sym gsd-update`
// post-install verification in a way no probe in this repo would catch. Before
// extending or moving a field, grep BOTH repos for the exact basename and open
// every hit — a hit count is not a reading.
//
// UPDATED 2026-09-16 — that reader now gates on THREE fields here, not four.
// plugin_keys moved to the per-lane sidecar, because both of its branches resolve
// $CLAUDE_CONFIG_DIR and a shared slot made its value at rest last-writer-wins. The
// runbook reads it from ~/.cache/dhx/health-lane-<id>.json, selected by matching its
// recorded config_dir against one `readlink -f` of this lane's config dir — a stamp
// search, so no lane-id allowlist is reproduced in markdown. It fails CLOSED when no
// sidecar matches. This reverses AC-3 of the 2026-09-15 scoping brief, deliberately:
// that criterion called plugin_keys machine-wide and it never was.
//
// Per-lane fields live in ~/.cache/dhx/health-lane-<id>.json instead; see
// readLaneHealth() below and dhx-health-check.sh's lane-identity block.

// Derive a CCS lane id from a config dir, mirroring dhx-health-check.sh.
//
// INVARIANT: this MUST agree with the lane-identity block in dhx-health-check.sh.
// Two implementations in two languages, so the agreement is enforced two ways —
// the sidecar records the config_dir it was computed for and readLaneHealth()
// refuses a mismatch (a derivation drift renders unknown rather than serving
// another lane's reading), and tests/probes/probe-health-lane-scoping.sh asserts
// the producer and this consumer resolve the same id for the same input.
//
// Allowlist, not sanitization: $CLAUDE_CONFIG_DIR is untrusted (a sandboxed CC has
// previously reached live cache files through a symlink chain — see the shipped
// 2026-04-27 config-dir write-hardening brief). Anything outside $HOME/.claude or
// a single-segment child of $HOME/.ccs/instances resolves to null, and a null id
// reads as "no reading for this lane".
// Does a published sym-health.json verdict belong to THIS lane?
//
// INVARIANT (cross-repo, unenforceable by code): the stamp this compares is written
// by ~/repos/skills/scripts/lib/doctor.sh::cmd_health_export as `readlink -f` of its
// own $CLAUDE_CONFIG_DIR. Both sides must normalise, and both sides do — a lexical
// comparison here would rebuild the exact bug a close-gate reviewer refuted in the
// parallel health.json arc, where a lane symlinked to canonical (or merely named
// with an internal double slash) compared unequal to itself.
//
// Returns false for a missing or empty stamp, which is the deliberate reading of an
// UNSTAMPED file: written before 2026-09-15, provenance unknown, and unknown
// provenance is the thing the stamp exists to end. Refusal is cheap — the caller
// falls back to health.json's lane-local value. realpathSync throws for a config dir
// deleted mid-session; that is also a refusal, not a crash.
// THIS LANE's plugin-keys verdict, computed here rather than inherited.
//
// A close-gate reviewer refuted the claim this replaces. The override above used to fall
// back to health.json's value, and a comment here asserted that value was "genuinely
// lane-local" because the hook applies the same stamp gate. That was FALSE: health.json is
// one $HOME-anchored file every lane's SessionStart overwrites, so a healthy lane starting
// a session cleared a broken lane's rendered warning with no sym-health.json involved at
// all. Deferring to a shared slot is never a lane-local fallback, whatever wrote it.
//
// This is the FIFTH copy of the predicate (dhx-health-check.sh, dhx-plugin-keys-heal.sh,
// install-plugin.sh and probe-plugin-keys.sh carry the other four) and the first in
// JavaScript. That is a real cost, accepted deliberately: the alternative is rendering
// another lane's answer. probe-bashrc-wrapper-heal.sh already pins predicate parity across
// the bash copies and now covers this one, so the divergence is caught by a probe rather
// than by a reader noticing.
//
// An unreadable or dangling settings.json returns 'MISSING', matching the hook's
// `[[ ! -f "$settings_real" ]]` branch. That is not a defensive default — a lane whose own
// settings.json link has broken is exactly the fault this whole arc exists to stop being
// masked, so it must read as a fault here too.
function pluginKeysForThisLane(configDir) {
  try {
    const settingsReal = fs.realpathSync(path.join(configDir, 'settings.json'));
    const s = JSON.parse(fs.readFileSync(settingsReal, 'utf8'));
    const enabled = !!(s && s.enabledPlugins && s.enabledPlugins['dhx@dhx-local'] === true);
    const src = s && s.extraKnownMarketplaces && s.extraKnownMarketplaces['dhx-local']
      && s.extraKnownMarketplaces['dhx-local'].source;
    const mk = src ? src.path : undefined;
    // Match the hook's jq EXACTLY, which is the point of a fallback the criterion calls
    // "the lane-local jq check". `(… .source.path // empty) != ""` fires its alternative
    // only on null and false, so jq accepts a path of 0 — or any non-string — and calls it
    // ok. A `typeof mk === 'string'` test here disagreed with that: driven against
    // {"source":{"path":0}} a close-gate reviewer got hook=ok, wrapper=MISSING. Whether
    // strict typing would be BETTER is a separate question from whether the two copies
    // agree; five copies of one predicate only stay honest if they answer identically, and
    // probe-bashrc-wrapper-heal.sh now carries the non-string fixture that caught it.
    const pathOk = mk !== undefined && mk !== null && mk !== false && mk !== '';
    return (enabled && pathOk) ? 'ok' : 'MISSING';
  } catch {
    return 'MISSING';
  }
}

function symHealthIsForThisLane(symConfigDir, configDir, configDirReal) {
  if (typeof symConfigDir !== 'string' || symConfigDir === '') return false;
  try {
    // configDirReal lets a caller that has ALREADY resolved this pass's config dir hand the
    // result in, so the stamp comparison and whatever runs on the refusal branch cannot end
    // up meaning different directories by "this lane". Round 3 of this brief's close gate
    // refuted exactly that in the hook. Omit it and the function resolves for itself, which
    // is what the probe's direct two-argument calls rely on.
    // `undefined` means the caller did not resolve and this function should. `null` means
    // the caller TRIED AND FAILED — and treating that as "resolve again" is how the second
    // resolution crept back in after the whole arc was about removing it: a path absent at
    // the pass's first resolve but present by the time this ran would be resolved twice,
    // with lint [13c] still reporting zero. A config dir that would not resolve has no
    // identity, so it matches no stamp.
    const real = configDirReal === undefined ? fs.realpathSync(configDir) : configDirReal;
    if (typeof real !== 'string' || real === '') return false;
    return symConfigDir === real;
  } catch { return false; }
}

function laneIdFor(configDir, home) {
  try {
    const real = (p) => { try { return fs.realpathSync(p); } catch { return String(p).replace(/\/+$/, ''); } };
    const cfg = real(configDir);
    if (cfg === real(path.join(home, '.claude'))) return 'default';
    const instances = real(path.join(home, '.ccs', 'instances'));
    if (cfg.startsWith(instances + path.sep)) {
      const candidate = cfg.slice(instances.length + 1);
      // `default` is reserved for canonical ~/.claude — see the producer's matching
      // refusal. This clause exists for the AGREEMENT, not for safety: the config_dir
      // stamp below would already refuse to serve canonical's reading to an instance
      // named `default`. But the producer writes no sidecar for that name, so a reader
      // that still resolved it would disagree with the producer on the same input, and
      // that divergence is exactly what probe case [7] is built to catch.
      if (/^[A-Za-z0-9_-]+$/.test(candidate) && candidate !== 'default') return candidate;
    }
  } catch { /* fall through to null */ }
  return null;
}

// Read the per-lane sidecar for the lane this statusline is rendering for.
// Returns the lane's missing_symlinks count, or undefined when there is no
// trustworthy reading — absent file, malformed JSON, a config dir outside the
// allowlist, a non-integer count, or a sidecar whose recorded config_dir is not
// this lane's. undefined is NOT zero: the advisory handler renders it as
// `symlinks:?` so an absent reading can never present as a clean one.
function readLaneHealth(configDir, home) {
  return readLaneHealthReading(configDir, home).count;
}

// Mod inventory token (2026-10-01). Producer: dhx-health-check.sh via scripts/lib/mods-scan.js,
// field `mods` in THIS lane's sidecar: ok | found:<names> | unknown:<names>.
//   found:a,b,c → `⚠ mods:a,b+1 — review or /plugin disable` (two names, then a count, so a
//                 worst case stays inside the 76-char content ceiling)
//   unknown:…   → `⚠ mods:? — a plugin's hooks could not be read` (never silence: an
//                 unreadable plugin is not a clean one)
//   ok, or no field → '' . No field means no reading from this lane yet (legacy sidecar, or
//                 none at all); that case already renders `symlinks:?` from the same file, so
//                 a second unknown token would only repeat it.
// A found/unknown value renders even from a STALE sidecar, the same rule the tiers follow:
// only an `ok` is unvouched by staleness, never a fault.
function modsToken(state) {
  if (typeof state !== 'string') return '';
  if (state.startsWith('found:')) {
    const names = state.slice('found:'.length).split(',').filter(Boolean);
    const shown = names.slice(0, 2).join(',') + (names.length > 2 ? `+${names.length - 2}` : '');
    return `\x1b[31m⚠ mods:${shown || '?'} — review or /plugin disable\x1b[0m`;
  }
  if (state.startsWith('unknown')) {
    return '\x1b[31m⚠ mods:? — a plugin\'s hooks could not be read\x1b[0m';
  }
  return '';
}

// gsd-shipped file integrity token (2026-10-06). Producer: dhx-health-check.sh via
// scripts/lib/gsd-integrity.sh, health.json `gsd_integrity` (machine-wide):
//   ok | DRIFT:<n> | STALE_MANIFEST | UNPARSEABLE | LIB_MISSING.
// Do the manifest-listed gsd files under ~/.claude/hooks/ + scripts/ still hold the installer's
// bytes? The 2026-07-14 `ln -sf` clobber of gsd hooks ran silent ~2 days because nothing asked.
// Its OWN token, outside the tiers.json advisory tail: that tail's shared `— /dhx:sym repair`
// does not restore a gsd file. Every fault names the classifier, which prints the per-file rows
// (MISSING / SYMLINK / MISMATCH) — the fix depends on which file and why (a reinstall, or a
// registered fork that was never registered). Faults render even from a stale health.json (the
// tier rule: only an `ok` is unvouched by staleness). ok / no field → ''. Unrecognised → `?`.
const GSD_INTEGRITY_CMD = '~/repos/hooks/scripts/lib/gsd-integrity.sh';
function gsdIntegrityToken(state) {
  if (state === undefined || state === null || state === 'ok') return '';
  const red = (s) => `\x1b[31m⚠ ${s}\x1b[0m`;
  if (typeof state === 'string') {
    const m = /^DRIFT:(\d{1,4})$/.exec(state);
    if (m) return red(`gsd-files:${m[1]} — ${GSD_INTEGRITY_CMD}`);
    if (state === 'STALE_MANIFEST') return red(`gsd-manifest:stale — ${GSD_INTEGRITY_CMD}`);
    if (state === 'UNPARSEABLE') return red('gsd-manifest:unparseable — /dhx:sym gsd-update');
    if (state === 'LIB_MISSING') return red('gsd-files:? — integrity check could not run');
  }
  return red('gsd-files:?');
}

// CCS plugin-links token (2026-12-12). Producer: dhx-health-check.sh via scripts/lib/plugin-links.sh,
// health.json `plugin_links` (machine-wide): ok | DIVERGED:<n>:<lanes> | UNREADABLE | LIB_MISSING.
// Has a set-up CCS lane's managed `plugins/<entry>` link been replaced by a private file (Claude
// Code's rename-writes of installed_plugins.json)? Its OWN token for the gsd_integrity reason, and
// more so: there is no repair verb by design (skills sym SKILL.md), so `— /dhx:sym repair` would
// send the operator to a no-op. Every fault names the operator recipe instead: skills
// docs/troubleshooting.md § "`claude plugin update` reported success and the other instances still
// show the old version" (repair the SHARED file, then relink; never the private copy). Lanes over
// 15 chars render as a count, which holds every token within 76. Faults render even from a stale
// health.json (the tier rule). ok / no field → ''. Unrecognised → `plugin-links:?`.
const PLUGIN_LINKS_RECIPE = 'skills troubleshooting § plugin update';
function pluginLinksToken(state) {
  if (state === undefined || state === null || state === 'ok') return '';
  const red = (s) => `\x1b[31m⚠ plugin-links:${s}\x1b[0m`;
  if (typeof state === 'string') {
    const m = /^DIVERGED:(\d{1,4}):([A-Za-z0-9_,?-]+)$/.exec(state);
    if (m) {
      const lanes = m[2].length <= 15 ? m[2] : `${m[2].split(',').length}-lanes`;
      return red(`${m[1]} ${lanes} — ${PLUGIN_LINKS_RECIPE}`);
    }
    if (state === 'UNREADABLE') return red('? — shared plugins dir unreadable');
    if (state === 'LIB_MISSING') return red('? — check could not run');
  }
  return red('?');
}

// Hook delivery token (2026-10-09). Producer: dhx-health-check.sh via scripts/lib/dhx-delivery.sh
// dd_health, health.json `hooks_delivery` (machine-wide): ok | MISSING | LINKS:<n> | SOURCE | FAILED |
// RED | STALLED | PINNED | BEHIND | DRIFT (pre-2026-10-31) | LIB_MISSING (SOURCE: settings loads the plugin manifest from somewhere other than
// the deployed copy, 2026-10-12). Are the hooks every session runs the deployed copy of main
// (scripts/deploy-dhx-hooks.sh)? A failed or skipped deploy otherwise leaves an older guard live
// in silence. Its OWN token for the gsd_integrity reason: the tier tail's `— /dhx:sym repair`
// deploys nothing. Every fault names `check`, which prints the detail and the fix for that state
// (deploy, cutover, a link to restore). ok / no field → ''. Unrecognised → `delivery:?`.
const HOOKS_DELIVERY_CMD = '~/repos/hooks/scripts/deploy-dhx-hooks.sh check';
function hooksDeliveryToken(state) {
  if (state === undefined || state === null || state === 'ok') return '';
  const red = (s) => `\x1b[31m⚠ delivery:${s} — ${HOOKS_DELIVERY_CMD}\x1b[0m`;
  if (typeof state === 'string') {
    const m = /^LINKS:(\d{1,4})$/.exec(state);
    if (m) return red(`links:${m[1]}`);
    // RED / STALLED / BEHIND: validated activation (2026-10-31, ruling F7) — silent while validation makes
    // progress; DRIFT is the pre-2026-10-31 producer's word for the same lag, kept for old health files.
    const WORD = { MISSING: 'missing', SOURCE: 'source', FAILED: 'failed', PINNED: 'pinned', DRIFT: 'behind-main',
                   RED: 'red', STALLED: 'stalled', BEHIND: 'behind-main' };
    if (WORD[state]) return red(WORD[state]);
  }
  return red('?');
}

// Managed mod policy token (2026-10-02). State from scripts/lib/mod-policy.js, read LIVE every
// render (about 7 us, no subprocess) rather than from a session-start cache: the lapse it exists
// to catch is a `sudo mv …{,.off}` for a mods pilot that is never undone, and a cache written at
// session start would miss it in every session already open (operator steer 2026-10-02,
// docs/decisions.md row "Mod policy lapse check"). `on` is silent. Only the moved-aside state
// names a fix — every other state's fix depends on which file or tier is responsible, so it says
// what was seen and `node ~/repos/hooks/scripts/lib/mod-policy.js` prints the detail. An
// unrecognised state renders `mod-policy:?`, never silence. <file> comes from a directory listing
// root controls; it is allowlisted and cut to 24 chars, which keeps every token within 76.
function modPolicyToken(state) {
  if (state === 'on') return '';
  const red = (s) => `\x1b[31m⚠ mod-policy:${s}\x1b[0m`;
  const file = (s) => (s.replace(/[^A-Za-z0-9_.@-]/g, '').slice(0, 24) || '?');
  if (state === 'off:aside') return red('off — sudo mv /etc/claude-code/managed-settings.json{.off,}');
  if (state === 'off:absent') return red('off — managed-settings.json missing');
  if (typeof state === 'string' && state.startsWith('off:option:')) {
    const f = state.slice('off:option:'.length);
    return red(f ? `off — option not true in ${file(f)}` : 'off — option missing from managed settings');
  }
  if (typeof state === 'string' && state.startsWith('?:parse:')) return red(`? — ${file(state.slice('?:parse:'.length))} unparseable`);
  if (state === '?:remote') return red('? — remote managed settings outrank /etc');
  if (state === '?:windows') return red('? — Windows managed settings outrank /etc');
  if (state === '?:read') return red('? — /etc/claude-code unreadable');
  if (state === 'restart') return red('restart — policy changed after this session started');
  return red('?');
}

// Live policy read for THIS render. Any throw (lib missing, a bug) is `?`, never `on`.
// DHX_MOD_POLICY_PROC_START_MS replaces the restart hint's process-start anchor (a finite epoch
// ms) or, set to anything else, disables the hint. It exists because a fixture's ctime is always
// "now" and cannot be backdated, so a probe that fakes an older process start for the staleness
// judge would otherwise see every pinned fixture as restored mid-session. run-probes.sh sets it
// to `none` tier-wide beside DHX_MOD_POLICY_ROOT.
function readModPolicyState({ configDir, windows, procStartMs }) {
  try {
    const { policyState } = require(path.join(__dirname, '..', 'scripts', 'lib', 'mod-policy.js'));
    const seam = process.env.DHX_MOD_POLICY_PROC_START_MS;
    const anchor = seam === undefined ? procStartMs : parseFloat(seam);
    return policyState({ configDir, windows, procStartMs: Number.isFinite(anchor) ? anchor : null, skewMs: HEALTH_CLOCK_SKEW_MS });
  } catch {
    return '?:lib';
  }
}

// The same read, also returning the sidecar's `checked` stamp (epoch seconds, or
// undefined) so readHealthCache can judge its staleness from the ONE observation
// that produced the count — never a second read of a file that can be rewritten
// between the two.
function readLaneHealthReading(configDir, home) {
  const none = { count: undefined, checked: undefined };
  try {
    // ONE resolution of configDir. This used to realpath it inside laneIdFor() to build the
    // path, then realpath it AGAIN for the stamp comparison — two observations of a path
    // that is free to change between them, the same shape a close-gate reviewer refuted in
    // the publisher and in the hook. laneIdFor() is idempotent on an already-real path.
    let real;
    try { real = fs.realpathSync(configDir); } catch { return none; }
    const id = laneIdFor(real, home);
    if (!id) return none;
    const laneFile = path.join(home, '.cache', 'dhx', `health-lane-${id}.json`);
    const lane = JSON.parse(fs.readFileSync(laneFile, 'utf8'));
    if (!lane || lane.config_dir !== real) return none;
    if (!Number.isInteger(lane.missing_symlinks) || lane.missing_symlinks < 0) return none;
    return {
      count: lane.missing_symlinks,
      checked: lane.checked,
      mods: typeof lane.mods === 'string' ? lane.mods : undefined,
    };
  } catch {
    return none;
  }
}

// --- Health-reading staleness (2026-09-26) ---
//
// health.json and the lane sidecar are written by dhx-health-check.sh, which runs from
// the plugin manifest's SessionStart dispatcher. Anything that stops that check from
// running — a corrupt hooks.json on a CC version that reads the live manifest, a broken
// dispatcher, a missing link — leaves the PREVIOUS reading in place, and a previous `ok`
// used to render as silence, i.e. as healthy. A reading is now judged before it is
// trusted, and an unvouched one renders `health:?` (machine-wide file) or `symlinks:?`
// (sidecar) instead. Faults a stale reading carries STILL render: only the `ok` is
// unvouched, and hiding a last-known fault would recreate the silent-ok defect for
// faults. Operator-chosen rule, 2026-09-26 (docs/decisions.md row of that date).
//
// STALE when either holds, once the startup grace has passed:
//   1. `checked` predates this CC process's start. Every session runs the check at its
//      own start and every later writer only moves `checked` forward, so a stamp older
//      than the process means no check ran in this process's life. A pre-spawned
//      `--bg-spare` process starts before its session is claimed, which only makes the
//      rule MORE conservative (the anchor is earlier), never wrong.
//   2. (health.json only) hooks.json was modified after `checked`: the wiring verdict
//      predates the manifest it describes. Catches a manifest edited mid-session, which
//      rule 1 cannot see in a long-lived session. Whole-second compare, because
//      `checked` is floored to seconds and an edit + check in one second is not stale.
// There is deliberately NO fixed-age rule: health.json is machine-wide and a quiet night
// legitimately leaves it hours old, so an age cap would fire on a healthy box.
//
// NOT JUDGED (renders as before) during the startup grace: this session's check ran 5s
// BEFORE its first render on 2026-09-26 but can also land after it, so the first minute
// is left alone. The anchor is the drift snapshot's mtime — the same one
// REGISTRY_STARTUP_SUPPRESS_MS uses, written by checkDrift's first invocation and by no
// hook, so it exists even when the manifest is broken. Snapshot re-baselines move it
// forward, which can only re-open the grace for a minute. No session_id → not judged.
//
// RESIDUAL (stated): rule 1 converts the process's start ticks to wall time through
// /proc/stat btime. A wall-clock STEP after the process started (WSL resyncing after a
// host sleep) shifts that anchor by the step size; HEALTH_CLOCK_SKEW_MS absorbs small
// steps, and a larger one self-heals at the next session start on any lane.
const HEALTH_STALE_GRACE_MS = (() => {
  const raw = parseInt(process.env.DHX_HEALTH_STALE_GRACE_MS, 10);
  return Number.isFinite(raw) && raw >= 0 ? raw : 60_000;
})();
const HEALTH_CLOCK_SKEW_MS = 5 * 60 * 1000;

// Age of this session's drift snapshot in ms, or null when it is absent/unreadable
// (= first refresh, still in startup). Shared by the registry startup suppression and
// the health staleness grace so the two agree on what "session start" means.
function driftSnapshotAgeMs(sessionId) {
  try {
    const ccTicks = findCCTicks(process.ppid);
    const suffix = ccTicks ? `-p${ccTicks}` : '';
    const snapshotFile = path.join(os.homedir(), '.cache', 'dhx', `drift-snapshot-${sessionId}${suffix}.json`);
    return Date.now() - fs.statSync(snapshotFile).mtimeMs;
  } catch {
    return null;
  }
}

// Wall-clock start of the CC process in ms, or null (non-Linux / unreadable). Probe
// override DHX_HEALTH_PROC_START_MS mirrors DHX_WSL_UPTIME_MS: /proc is not under $HOME,
// so a fake-HOME fixture cannot control it. Validated, not blindly trusted.
function ccProcessStartMs() {
  const override = parseFloat(process.env.DHX_HEALTH_PROC_START_MS);
  if (Number.isFinite(override) && override >= 0) return override;
  try {
    const ticks = parseInt(findCCTicks(process.ppid), 10);
    if (!Number.isFinite(ticks)) return null;
    const m = /^btime (\d+)$/m.exec(fs.readFileSync('/proc/stat', 'utf8'));
    if (!m) return null;
    return (parseInt(m[1], 10) + ticks / 100) * 1000; // USER_HZ is 100 on Linux
  } catch {
    return null;
  }
}

// The manifest dhx-health-check.sh measures; same env override it honours. That is the REPO's
// manifest, the one Claude Code loads: a deployed copy of this file (scripts/deploy-dhx-hooks.sh)
// names the repo in its .dhx-deploy stamp, and its own hooks.json is not what CC registered.
function hooksManifestPath() {
  if (process.env.DHX_HOOKS_MANIFEST) return process.env.DHX_HOOKS_MANIFEST;
  let root = path.join(__dirname, '..');
  try {
    const m = /^repo=(.+)$/m.exec(fs.readFileSync(path.join(root, '.dhx-deploy'), 'utf8'));
    if (m) root = m[1];
  } catch { /* a working tree has no stamp: it is its own source */ }
  return path.join(root, 'dhx-plugin', 'plugins', 'dhx', 'hooks', 'hooks.json');
}

// Is a reading stamped `checked` (epoch seconds) too old to vouch for? `ctx` carries
// the per-render inputs so both files are judged against ONE observation of each.
// A missing or non-numeric stamp is unvouched once judged.
function healthReadingStale(checked, ctx, { manifest = false } = {}) {
  if (!ctx.judge) return false;
  if (!Number.isFinite(checked)) return true;
  if (ctx.procStartMs !== null && checked * 1000 < ctx.procStartMs - HEALTH_CLOCK_SKEW_MS) return true;
  if (manifest && ctx.manifestMtimeMs !== null && Math.floor(ctx.manifestMtimeMs / 1000) > checked) return true;
  return false;
}

function healthStaleContext(sessionId) {
  let judge = !!sessionId;
  if (judge && HEALTH_STALE_GRACE_MS > 0) {
    const age = driftSnapshotAgeMs(sessionId);
    judge = age !== null && age >= HEALTH_STALE_GRACE_MS;
  }
  if (!judge) return { judge: false, procStartMs: null, manifestMtimeMs: null };
  let manifestMtimeMs = null;
  try { manifestMtimeMs = fs.statSync(hooksManifestPath()).mtimeMs; } catch { /* absent → rule 2 n/a */ }
  return { judge: true, procStartMs: ccProcessStartMs(), manifestMtimeMs };
}

// Per-session mod reading (2026-10-03). Producer: scripts/lib/mods-scan.js --session, run by the
// session-start dispatcher's `mods-notice` child, writes ~/.cache/dhx/mods-session-<sid>.json:
// the sources CC merges for ONE session (cwd settings, cwd .claude/skills, --add-dir settings,
// CLAUDE_CODE_PLUGIN_DIRS, --plugin-dir, --settings, dev-mods) with CC's own load verdict when
// its debug log gave one. Kept OUT of the lane sidecar: one lane serves sessions in different
// projects. Only `admitted` and `unconfirmed` reach the status line; `refused` and `not-loaded`
// stay in the model note (operator steer F2, 2026-10-03). A missing file renders nothing (no
// result yet, or a pre-change session). The file must name this session, and when both sides
// know it, this CC process (start ticks), so an old result never stands in for a new process.
function readSessionMods(sessionId) {
  if (typeof sessionId !== 'string' || !/^[A-Za-z0-9-]{1,64}$/.test(sessionId)) return null;
  try {
    const r = JSON.parse(fs.readFileSync(path.join(os.homedir(), '.cache', 'dhx', `mods-session-${sessionId}.json`), 'utf8'));
    if (!r || r.session_id !== sessionId) return null;
    const mine = findCCTicks(process.ppid);
    if (r.cc_ticks && mine && String(r.cc_ticks) !== String(mine)) return null;
    const names = (Array.isArray(r.found) ? r.found : [])
      .filter((f) => f && (f.state === 'admitted' || f.state === 'unconfirmed'))
      .map((f) => String(f.name).replace(/[^A-Za-z0-9_.@-]/g, '')).filter(Boolean);
    return { names, unknown: Array.isArray(r.unknown) && r.unknown.length > 0 };
  } catch {
    return null;
  }
}

// Lane `mods` state + the session reading → one state for modsToken(). Names union; a found
// outranks an unknown, as in the producer.
function mergeModsState(lane, sess) {
  if (!sess) return lane;
  const laneNames = typeof lane === 'string' && lane.startsWith('found:') ? lane.slice(6).split(',').filter(Boolean) : [];
  const names = [...new Set([...laneNames, ...sess.names])];
  if (names.length) return `found:${names.join(',')}`;
  if (typeof lane === 'string' && lane.startsWith('unknown')) return lane;
  if (sess.unknown) return 'unknown:session';
  return lane;
}

function readHealthCache(sessionId) {
  return new Promise((resolve) => {
    const cacheFile = path.join(os.homedir(), '.cache', 'dhx', 'health.json');
    fs.readFile(cacheFile, 'utf8', (err, data) => {
      // Start from an empty object so downstream detectors (sym-health
      // override, plugin_registry) still fire even when health.json is missing
      // or unparseable — those paths don't depend on SessionStart having run.
      let h = {};
      if (!err) {
        try { h = JSON.parse(data); } catch { h = {}; }
      }
      if (!h || typeof h !== 'object') h = {};

      // Judge the machine-wide reading BEFORE the lane-local overrides below write
      // into `h` — its own `checked` is the stamp on the fields it carries. Absent or
      // unparseable health.json has no stamp, so past the grace it is unvouched too.
      const staleCtx = healthStaleContext(sessionId);
      const machineStale = healthReadingStale(h.checked, staleCtx, { manifest: true });

      // ONE resolution of this lane's config dir for the whole render pass.
      //
      // Reading the ENV VAR repeatedly is harmless — it cannot change inside a process. What
      // is not harmless is RESOLVING it repeatedly: each realpath walks a symlink chain that
      // can be retargeted between calls. Round 3 of this brief's close gate refuted the hook
      // for that exact shape (stamp compared against one resolution, fallback computed from
      // another), and the same shape was live here: symHealthIsForThisLane resolved the dir,
      // and then pluginKeysForThisLane resolved it again on the refusal branch. Resolve once,
      // pass the result down, so every consumer below means the same directory by "this lane".
      const cfgSpelling = process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude');
      let cfgReal = null;
      try { cfgReal = fs.realpathSync(cfgSpelling); } catch { cfgReal = null; }
      const cfgForLane = cfgReal || cfgSpelling;

      let symApplied = false;
      try {
        const symFile = path.join(os.homedir(), '.cache', 'dhx', 'sym-health.json');
        const sym = JSON.parse(fs.readFileSync(symFile, 'utf8'));
        const ageMs = Date.now() - Date.parse(sym.checked_at || '');
        if (Number.isFinite(ageMs) && ageMs >= 0 && ageMs < 3600 * 1000 && sym.plugin_keys
            && symHealthIsForThisLane(sym.config_dir, cfgSpelling, cfgReal)) {
          h.plugin_keys = sym.plugin_keys;
          symApplied = true;
        }
      } catch { /* absent/malformed/foreign — the lane-local check below decides */ }

      // Not our verdict (absent, malformed, stale, foreign or unstamped) -> compute THIS
      // lane's answer. Never inherit health.json's, which any lane's SessionStart overwrites.
      if (!symApplied) {
        h.plugin_keys = pluginKeysForThisLane(cfgForLane);
      }

      // Plugin-registry drift runs inline every refresh (no SessionStart
      // publisher) — it's the only class of clobber that can take out the
      // plugin hooks that would otherwise write it. See checkPluginRegistry().
      try {
        const configDir = process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude');
        const state = checkPluginRegistry(configDir, sessionId);
        if (state) h.plugin_registry = state;
      } catch { /* detector errors never block the statusline */ }

      // Per-lane reading (2026-09-15). missing_symlinks is computed against
      // $CLAUDE_CONFIG_DIR, so it belongs to the lane that computed it, not to
      // the machine. It now lives in ~/.cache/dhx/health-lane-<id>.json and is
      // resolved for THIS lane here.
      //
      // The assignment is UNCONDITIONAL and that is load-bearing: a legacy
      // health.json still carrying a top-level missing_symlinks (written by a
      // pre-2026-09-15 hook, or by any lane that has not started a session since)
      // must not leak its value into this render. Overwriting with undefined is
      // what makes an old cross-lane count unreachable rather than merely
      // deprioritised — the stale trap the split exists to remove.
      //
      // undefined reaches ADVISORY_HANDLERS.missing_symlinks below and renders
      // `symlinks:?`. It does NOT render as a clean line: an absent reading
      // presenting as healthy is the same silent-zero class as a stale list
      // producing a permanently-false count.
      //
      // A STALE sidecar keeps a fault (`symlinks:N`) but not a clean 0: an unvouched
      // zero becomes undefined, which renders the same `symlinks:?` as no reading.
      const laneReading = readLaneHealthReading(cfgForLane, os.homedir());
      h.missing_symlinks = laneReading.count;
      if (laneReading.count === 0 && healthReadingStale(laneReading.checked, staleCtx)) {
        h.missing_symlinks = undefined;
      }

      // Tier classification — field set comes from scripts/lib/tiers.json (D-07
      // Phase 5 migration; Phase 4 D-02 source-of-truth lock). Comparator + format
      // are heterogeneous per-field, so they live in JS handler tables alongside
      // the JSON-iterated array. The iteration order follows the JSON array
      // order — predictable, parity-checked by probe-tiers-parity.sh.
      // Backward-compat: `h.X && h.X !== 'ok'` guard pattern preserved (legacy
      // health.json files lacking newer fields fall through silently).
      // D-08 try/catch fallback: missing/corrupt tiers.json → empty arrays
      // (iterable default) so `for (const k of TIERS.critical)` is a silent
      // no-op rather than `TypeError: not iterable`. UI hot path stays alive.
      // D-10 runtime guards: critical fails closed if CRITICAL_PREFIX[k] missing
      // (treats unknown field as if absent — no `undefined:<value>` output);
      // advisory skips silently if handler missing. Probe checks current keys
      // only; runtime guard is second-line defense against future tiers.json
      // additions where someone forgets paired handler updates.
      let TIERS = { critical: [], advisory: [] };
      try {
        TIERS = require('../scripts/lib/tiers.json');
      } catch (e) {
        // Fall back gracefully if scripts/lib/tiers.json is missing or unparseable.
        // The empty arrays keep `for (const k of TIERS.critical)` loops below
        // as a silent no-op (NO TypeError: not iterable), so the statusline
        // still renders the rest of the line — just with no tier glyph.
        // This defends the UI hot path on the consumer side; drift detection
        // lives in tests/probes/probe-tiers-parity.sh.
      }
      const CRITICAL_PREFIX = {
        settings_chain:   'settings',
        plugin_keys:      'plugin-keys',
        plugin_registry:  'registry',
        hooks_wiring:     'hooks-wiring',
      };
      const ADVISORY_HANDLERS = {
        worktree_patches: (v) => v && v !== 'patched' ? `patches:${v}` : null,
        read_guard:       (v) => v && v !== 'patched' ? `read-guard:${v}` : null,
        // Three states, not two. `undefined` means no trustworthy reading exists
        // for THIS lane (no sidecar yet, malformed, or one recorded against a
        // different config dir) and renders `symlinks:?` — deliberately NOT null,
        // because null is silence and silence reads as healthy. 0 still renders
        // null: a lane that WAS checked and found clean has nothing to say.
        // `symlinks:?` over a longer phrase on width grounds: the advisory tail
        // joins every token then appends one `— /dhx:sym repair`, and at the 76-char
        // content ceiling a worst-case line carrying two real faults alongside it
        // measures 67 chars with `symlinks:?` and 80 (wrapping, with no hanging
        // indent, so the continuation lands at column 0) with the spelled-out form.
        //
        // `symlinks:N`, NOT `N broken symlink(s)` (renamed 2026-09-15). The producer
        // folds FOUR causes into this one integer — absent item, real dir standing in
        // for a link, link resolving to the wrong target, link dangling — and "broken"
        // names only the last. It was already false for the real-dir case, which is
        // exactly why docs/troubleshooting.md carries a section titled "`missing_symlinks
        // > 0` ... But `find -xtype l` Shows Zero": an operator read the word, ran the
        // matching command, got zero, and had to be told the word was wrong. The
        // destination check added the same day made that a fourth cause, so the wording
        // is now cause-neutral. It also matches the `subject:state` shape every sibling
        // token uses (`patches:`, `read-guard:`, `settings:`, `plugin-keys:`) and makes
        // `symlinks:?` a sibling of `symlinks:2` instead of an odd one out — and it is
        // NARROWER than the phrase it replaces, so the width budget above only improves.
        // Cause detail belongs where it can be acted on: the per-item diagnose snippet
        // names the ITEM, which a count can never do.
        missing_symlinks: (v) => {
          if (v === undefined) return 'symlinks:?';
          return v > 0 ? `symlinks:${v}` : null;
        },
        // config-symlink integrity: $HOME/.claude/CLAUDE.md drifted off its
        // dotfiles-canonical symlink (producer: dhx-health-check.sh; states
        // REAL_FILE | WRONG_TARGET | MISSING). A human phrase (not the raw
        // state) keeps the advisory tail scannable; unknown states fall back to
        // `CLAUDE.md:<state>` so a future producer value never renders blank.
        // Legacy-tolerant `!v || v==='ok'` guard: caches predating this field
        // flow through to null (no warning, no crash) — same contract as the
        // hooks_wiring add (2026-04-26). Recovery shares the tier's trailing
        // `— /dhx:sym repair`, which now restores the link (skills 5547627c — a
        // diverged regular file is backed up + operator-gated, never clobbered).
        claude_md:        (v) => {
          if (!v || v === 'ok') return null;
          const PHRASE = { REAL_FILE: 'CLAUDE.md unlinked', WRONG_TARGET: 'CLAUDE.md mislinked', MISSING: 'CLAUDE.md missing' };
          return PHRASE[v] || `CLAUDE.md:${v}`;
        },
      };

      const critical = [];
      for (const k of TIERS.critical) {
        if (!CRITICAL_PREFIX[k]) continue; // D-10 fail-closed: unknown field treated as absent
        if (h[k] && h[k] !== 'ok') critical.push(`${CRITICAL_PREFIX[k]}:${h[k]}`);
      }

      // `health:?` leads the advisory tail when the machine-wide reading is unvouched
      // (see healthReadingStale). It is not a tiers.json field — it describes the
      // reading, not one of its values — and its faults still render beside it.
      // `/dhx:sym repair` is the right shared suffix: its step 7.5 re-runs the check.
      const advisory = machineStale ? ['health:?'] : [];
      for (const k of TIERS.advisory) {
        if (!ADVISORY_HANDLERS[k]) continue; // D-10 skip silently: unknown advisory field
        const piece = ADVISORY_HANDLERS[k](h[k]);
        if (piece) advisory.push(piece);
      }

      const front = critical.length
        ? `\x1b[38;5;208m⚠ ${critical.join(' ')} — /dhx:sym repair\x1b[0m`
        : '';
      const advisoryTail = advisory.length
        ? `\x1b[31m⚠ ${advisory.join(' ')} — /dhx:sym repair\x1b[0m`
        : '';
      // Mod inventory (2026-10-01): its own token, deliberately OUTSIDE the tier machinery,
      // because every tier token above shares `— /dhx:sym repair` and that cannot remove a mod.
      // Appended to `tail` so the caller's { front, tail } contract is unchanged.
      // Managed mod policy (2026-10-02): a third own-token, read live. `mod_policy_windows` is the
      // health check's session-start stat of the Windows managed root, kept off this hot path
      // because /mnt/c is 9p and can stall. The restart hint uses the same process-start anchor
      // as the staleness judge, so it stays quiet through the startup grace like everything else.
      const modPolicy = readModPolicyState({
        configDir: cfgForLane,
        windows: h.mod_policy_windows,
        procStartMs: staleCtx.procStartMs,
      });
      const modsState = mergeModsState(laneReading.mods, readSessionMods(sessionId));
      const tail = [advisoryTail, gsdIntegrityToken(h.gsd_integrity), pluginLinksToken(h.plugin_links), hooksDeliveryToken(h.hooks_delivery), modsToken(modsState), modPolicyToken(modPolicy)].filter(Boolean).join(' ');
      resolve({ front, tail });
    });
  });
}

// --- Fleet drift front-stack segment (SURF-02 render half, phase-10) ---
//
// Surfaces an always-visible orange-208 token (▼N conv) when `required`-level
// conventions went NEWLY-MISSING in the latest cross-repo fleet scan. Silent at
// zero, silent on stale, silent on ANY error — the always-visible surface stays
// trustworthy by showing nothing when there is nothing to act on. The pull
// surface (/dhx:watch list) shows a clean-state line; the statusline does not.
//
// RESOURCE SAFETY (load-bearing — D-14). A SINGLE synchronous read of one thin
// cache file, cloning the sym-health reader pattern above (readFileSync in a
// try/catch). This path NEVER spawns a subprocess — no tmux, git, node-child,
// and it NEVER invokes the scanner. The 2026-04-26 tmux capture-pane wedge
// (reports/done/2026-04-26-statusline-capture-pane-wedge.md) was caused by a
// subprocess spawned per-refresh across 17 concurrent sessions overwhelming the
// single tmux server; a cache-file read is that report's recommended mitigation,
// not the hazard. The expensive scan stays on the daily systemd cadence (Phase 9),
// fully off this render hot path — this fn only reads a number a daily job
// already computed.
//
// FAIL-SILENT (load-bearing — D-03d). The whole body is wrapped in try/catch and
// returns '' on ANY error path: absent file / malformed JSON / NaN or non-finite
// date / unexpected schema_version / stale / non-integer / negative / zero count.
// A '' RETURN renders nothing. A THROW would land in withSegmentDiag's rejection
// arm → computeSegmentSigil → a red `⚠ fleet?` sigil, the OPPOSITE of silence,
// polluting the always-visible surface. This fn must NEVER throw; the call-site
// unwrap also uses a '' fallback as a second line of defense.
//
// Feed contract (producer: cross-repo scripts/fleet/emit-statusline-feed.cjs):
//   { schema_version: 1, required_newly_missing: <non-neg int>, computed_at: <full ISO-8601> }
// computed_at is the emitter's own write-time (hour-resolution ISO), which is
// what lets the ~48h freshness gate work — NOT SUMMARY.json's date-only stamp.
// Counts required_newly_missing ONLY (D-07): the all-enforce-levels view is the
// watch-list's job (SURF-01); the statusline stays required-only because it is
// always-visible. Probe: tests/probes/probe-fleet-statusline-render.js (5 states).
const FLEET_FEED_FILE = path.join(os.homedir(), '.cache', 'dhx', 'fleet-statusline.json');
// ~48h: covers 2 daily scan cycles + RandomizedDelaySec + a sleep grace, with the
// timer's Persistent=true self-healing on wake. newly_missing is inherently
// per-scan, so a stale feed must not assert "newly" drift that should have aged out.
const FLEET_STALE_MS = 48 * 3600 * 1000;

// UNKNOWN STATE (2026-09-26). A stale feed used to return '' — the same render as zero
// drift, so a fleet timer that stopped firing looked like a clean fleet. It now renders
// `conv:?`: the COUNT is still withheld (D-03d above holds — "newly" decays), but the
// fact that nothing vouches for the fleet is shown. An absent / malformed / unparseable
// feed renders `conv:?` too, but ONLY with install evidence — the dhx-fleet.timer stamp,
// which systemd writes on every trigger — so a machine that never installed the scan
// carries no permanent token. Same class as health:? (docs/decisions.md 2026-09-26).
const FLEET_TIMER_STAMP = path.join(
  os.homedir(), '.local', 'share', 'systemd', 'timers', 'stamp-dhx-fleet.timer');
const FLEET_UNKNOWN = '\x1b[38;5;208mconv:?\x1b[0m';

function readFleetFeed() {
  const unvouched = () => (fs.existsSync(FLEET_TIMER_STAMP) ? FLEET_UNKNOWN : '');
  try {
    let feed;
    try { feed = JSON.parse(fs.readFileSync(FLEET_FEED_FILE, 'utf8')); } catch { return unvouched(); }
    if (!feed || feed.schema_version !== 1) return unvouched();
    const n = feed.required_newly_missing;
    if (!Number.isInteger(n) || n < 0) return unvouched();
    const ageMs = Date.now() - Date.parse(feed.computed_at);
    if (!Number.isFinite(ageMs) || ageMs < 0) return unvouched();
    if (ageMs >= FLEET_STALE_MS) return FLEET_UNKNOWN; // a stale feed proves the install
    if (n === 0) return ''; // silent at zero
    return `\x1b[38;5;208m▼${n} conv\x1b[0m`;
  } catch {
    return '';
  }
}

// Watch-health front-stack tokens (cross-repo D-08 CONTRACT-01 producer:
// scripts/watch/dhx-watch-health.cjs). Reads the precomputed health verdict — NEVER
// recomputes (D-06). Structural twin of readFleetFeed (own try/catch → '' on ANY
// error, schema-version gate, computed_at freshness gate, silent when healthy) so a
// `⚠ watch?` sigil can never render — but its freshness window is DELIBERATELY 1h,
// NOT FLEET_STALE_MS (48h). The cache is recomputed every SessionStart (the
// dispatcher runs the computer), so a cache older than THIS CC PROCESS means the
// computer didn't run for this session / the symlink is broken.
//
// 2026-09-26: that condition renders `watch:?`, not nothing. The old rule was a 1h
// fixed window that returned '' — the same render as a healthy verdict, so the fault
// it diagnosed displayed as health — and a fixed age also mis-fires the other way: any
// quiet hour with no session start anywhere ages a perfectly good cache past 1h. The
// judge is now healthReadingStale() — the health.json rule: stale when computed_at
// predates this CC process (5-min skew allowance), not judged without a session_id or
// inside the 60s startup grace. A stale cache KEEPS its faults (a last-known
// `watch:3fail` stays visible) and adds `watch:?`. Absent / malformed renders `watch:?`
// only when the computer is installed — ~/.claude/dhx-tools/dhx-watch-health.cjs, the
// file the dispatcher itself checks before running it. Distinct from the cache's own
// timer_stale_threshold_hours (3h, cross-repo D-04) verdict we read below: that one
// reports the POLL timer; this one reports the COMPUTER that writes the cache.
const WATCH_HEALTH_FILE = path.join(os.homedir(), '.cache', 'dhx', 'dhx-watch-health.json');
const WATCH_HEALTH_COMPUTER = path.join(os.homedir(), '.claude', 'dhx-tools', 'dhx-watch-health.cjs');
const WATCH_UNKNOWN = 'watch:?';

function readWatchHealth(sessionId) {
  try {
    const ctx = healthStaleContext(sessionId);
    const unvouched = () => (ctx.judge && fs.existsSync(WATCH_HEALTH_COMPUTER)
      ? `\x1b[38;5;208m${WATCH_UNKNOWN}\x1b[0m` : '');
    let feed;
    try { feed = JSON.parse(fs.readFileSync(WATCH_HEALTH_FILE, 'utf8')); } catch { return unvouched(); }
    if (!feed || feed.schema_version !== 1) return unvouched();
    // Records elsewhere (2026-12-17, cross-repo services-split item 5): the producer adds `records_elsewhere`
    // only when this machine is not the records owner (or its owner mark is malformed). The verdict below then
    // judges a frozen copy whose poll timer is off here by design, so it would read `watch:stale` for ever:
    // one dim token names the owner instead (`watch:@?` when none is named), and no other watch token renders.
    // Any non-null value counts, before the computed_at gate, so a malformed field still hides the frozen verdict.
    if (feed.records_elsewhere !== undefined && feed.records_elsewhere !== null) {
      const away = feed.records_elsewhere;
      const owner = away && typeof away === 'object' && typeof away.owner === 'string' ? away.owner : '';
      const short = owner.split('.')[0].replace(/[^A-Za-z0-9_-]/g, '').slice(0, 24);
      return `\x1b[2mwatch:@${short || '?'}\x1b[0m`;
    }
    const computedMs = Date.parse(feed.computed_at);
    if (!Number.isFinite(computedMs) || computedMs > Date.now()) return unvouched();
    const tokens = [];
    // A refresh that timed out or failed leaves the previous verdict with refresh != "ok" (hooks
    // scripts/watch-health-refresh.sh, 2026-11-21): last-known, so its faults stay and `watch:?` joins.
    const degraded = typeof feed.refresh === 'string' && feed.refresh !== 'ok';
    if (degraded || healthReadingStale(computedMs / 1000, ctx)) tokens.push(WATCH_UNKNOWN);
    // timer_stale: the dead-man's-switch verdict (window #2) — read, not recomputed.
    if (feed.timer_stale === true) tokens.push('watch:stale');
    // failing-items: count interpolated (D-22d — NOT the literal `watch:Nfail`).
    const failing = Array.isArray(feed.failing_items) ? feed.failing_items.length : 0;
    if (failing > 0) tokens.push(`watch:${failing}fail`);
    if (tokens.length === 0) return ''; // silent when healthy
    return `\x1b[38;5;208m${tokens.join(' ')}\x1b[0m`;
  } catch {
    return '';
  }
}

// Recovery-net tokens (2026-10-20, operator decision S5). Producer: cross-repo
// scripts/fleet/recovery-net-observer.sh, the SessionStart child `recovery-net-observer`, which
// rewrites ~/.cache/dhx/recovery-net.json on every run:
//   { ts, enrolled, wired, fail_events_7d, trigger, faults: ["<repo>: <fault>", …] }
// CRITICAL (orange 208, front-of-stack): `rnet:Nfault` when `faults` is non-empty — in an enrolled
// repo the snapshot trigger is off or can be overridden (a non-local core.fsmonitor /
// core.hooksPath, extensions.worktreeConfig left set, a trigger off its manifest digest; a non-ok
// trigger is already in `faults` once a repo is wired). ADVISORY (red, line-2 tail):
// `⚠ rnet:Nfail` when `fail_events_7d` > 0 — destructive git ops in the last 7 days whose state was
// NOT saved and that no one has acknowledged yet (`recovery-net-observer.sh --ack` clears read ones,
// 2026-12-11). The token only says "look"; the observer's hub alert names the repos and the selftest.
// FAIL-SILENT, the readFleetFeed rule: absent / unparseable / not an object → nothing, never a
// `⚠ rnet?` sigil; a non-array `faults` or a non-integer / negative count reads as absent for that
// field. No staleness gate: every SessionStart rewrites the file, and a last-known fault stays
// visible (watch's rule). One synchronous read, no subprocess (D-14).
// Probe: tests/probes/probe-statusline-recovery-net.js.
const RNET_FILE = path.join(os.homedir(), '.cache', 'dhx', 'recovery-net.json');
function readRecoveryNet() {
  const none = { front: '', tail: '' };
  try {
    let s;
    try { s = JSON.parse(fs.readFileSync(RNET_FILE, 'utf8')); } catch { return none; }
    if (!s || typeof s !== 'object' || Array.isArray(s)) return none;
    const faults = Array.isArray(s.faults) ? s.faults.length : 0;
    const fails = Number.isInteger(s.fail_events_7d) && s.fail_events_7d > 0 ? s.fail_events_7d : 0;
    return {
      front: faults > 0 ? `\x1b[38;5;208mrnet:${faults}fault\x1b[0m` : '',
      tail: fails > 0 ? `\x1b[31m⚠ rnet:${fails}fail\x1b[0m` : '',
    };
  } catch {
    return none;
  }
}

// Agent-leak janitor, a sweep left unresolved (2026-11-05, operator choice "Token on refresh").
// scripts/agent-leak-cache-gc.sh writes agent-leak-gc/first-unresolved under its sweep lock before
// any sweep work, keeps the original time across retries and removes it after a completed sweep,
// so a retry cannot restart the clock and a sweep killed by the dispatcher's timeout leaves one.
// RED tail token `⚠ leak-gc:stale <N>d` once that stamp is 24 h old and newer than last-complete;
// a stamp a completed sweep failed to remove therefore stays silent. Computed here on each refresh,
// not by the janitor, so it crosses 24 h inside a long session with no new SessionStart.
// FAIL-SILENT, the readFleetFeed rule: absent / unparseable stamp → nothing, never a `⚠ leakGc?`
// sigil. An unparseable last-complete reads as no completion. An absent stamp is not proof of
// health. One synchronous read when healthy, two when a stamp stands, no subprocess (D-14).
// Probe: tests/probes/probe-statusline-leak-gc.js.
const LEAK_GC_DIR = path.join(os.homedir(), '.cache', 'dhx', 'hooks', 'agent-leak-gc');
const LEAK_GC_STALE_S = 86400;
function readLeakGcEpoch(name) {
  let raw;
  try { raw = fs.readFileSync(path.join(LEAK_GC_DIR, name), 'utf8'); } catch { return null; }
  const m = /^(\d{1,12})\s*$/.exec(raw);
  return m ? Number(m[1]) : null;
}
function leakGcToken(stamp, lastComplete, nowS) {
  if (stamp === null || stamp <= (lastComplete || 0)) return '';
  const age = nowS - stamp;
  if (age < LEAK_GC_STALE_S) return '';
  return `\x1b[31m⚠ leak-gc:stale ${Math.floor(age / 86400)}d\x1b[0m`;
}
function readLeakGcStale() {
  try {
    const stamp = readLeakGcEpoch('first-unresolved');
    if (stamp === null) return '';
    return leakGcToken(stamp, readLeakGcEpoch('last-complete'), Math.floor(Date.now() / 1000));
  } catch {
    return '';
  }
}

// wsl-pressure alarm flag: written by cross-repo health/scripts/wsl-pressure-check.sh on
// every `!!` run of any critical class. The flag was write-only until readWslPressure() below
// became its consumer.
const WSL_PRESSURE_FLAG = path.join(os.homedir(), '.local', 'state', 'wsl-stack', 'wsl-pressure-trip.flag');
// The consumer's acknowledgement (2026-12-09): /dhx:infra wsl (skills consume-pressure-flag.sh)
// writes `trip_id=<id>` here after surfacing the frozen capture, and never deletes the flag. The
// name is the flag's with `.flag` → `.ack`, the same derivation the consume helper uses on its
// WSL_PRESSURE_FLAG override, so a fixture flag can never ack against the live file.
const WSL_PRESSURE_ACK = path.join(os.homedir(), '.local', 'state', 'wsl-stack', 'wsl-pressure-trip.ack');

// Pure: the trip flag body (+ the ack body, or null) → the token label, or '' when this trip is
// acknowledged. The producer's TRIP FLAG SCHEMA (its header is the source of truth) keeps the
// old human line 1 and adds one `key=value` per line; `class` names which critical class fired,
// so the token names the subsystem to look at:
//   class=bash-swarm  → `wsl:bash=<bash_count>`
//   class=single-rss  → `wsl:rss=<trigger_rss_mb>M`
//   class=orphan      → `wsl:orphan=<trigger_pid>`
//   class=slice       → `wsl:slice=<slice_pct>%`
//   class=disk        → `wsl:disk-trip` — no number: the live guest figure already renders beside
//                       it as `⚠ wsl:disk <N>GB` (readWslPressureState), and a second, frozen GB
//                       figure would put two different free-space numbers side by side
//   a known class missing its number → the bare class label (`wsl:rss`, …)
//   any other class   → `wsl:pressure`
// No `class` key = a flag from the producer before 2026-12-09: line 1's `bash=N` → `wsl:bash=N`,
// else `wsl:pressure` — the old reading, kept so a latched legacy flag still renders. A legacy
// flag has no trip_id, so it cannot be acked; the consume helper removes it instead.
// Ack: the token is '' only when the flag's trip_id equals the ack's — a trip written after the
// ack has a new id and renders, so an ack can never swallow a newer trip.
function wslTripLabel(body, ackBody) {
  if (typeof body !== 'string') return '';
  const f = {};
  for (const line of body.split('\n')) {
    const m = line.match(/^([a-z_]+)=(.*)$/);
    if (m && !(m[1] in f)) f[m[1]] = m[2];
  }
  if (f.trip_id && typeof ackBody === 'string') {
    const a = ackBody.match(/^trip_id=(.+)$/m);
    if (a && a[1] === f.trip_id) return '';
  }
  const num = (v) => (typeof v === 'string' && /^\d+$/.test(v) ? v : null);
  if (f.class === undefined) {
    const m = (body.split('\n')[0] || '').match(/bash=(\d+)/);
    return m ? `wsl:bash=${m[1]}` : 'wsl:pressure';
  }
  switch (f.class) {
    case 'bash-swarm': return num(f.bash_count) ? `wsl:bash=${f.bash_count}` : 'wsl:bash';
    case 'single-rss': return num(f.trigger_rss_mb) ? `wsl:rss=${f.trigger_rss_mb}M` : 'wsl:rss';
    case 'orphan':     return num(f.trigger_pid) ? `wsl:orphan=${f.trigger_pid}` : 'wsl:orphan';
    case 'slice':      return num(f.slice_pct) ? `wsl:slice=${f.slice_pct}%` : 'wsl:slice';
    case 'disk':       return 'wsl:disk-trip';
    default:           return 'wsl:pressure';
  }
}

// wsl-pressure alarm: consumer for the wsl-pressure.timer tripwire (the flag was
// write-only until this segment). RED front member — a !! trip is imminent-OOM (or, for the
// disk class, imminent ENOSPC), categorically more severe than the orange-208 advisory members.
// DURABLE: no staleness window, shown until the operator acknowledges it (/dhx:infra wsl) after
// reading the frozen capture in ~/.local/state/wsl-stack/pressure.log. Fail-silent: any error → ''.
// One small read per refresh for the flag, and one more for the ack only when the flag carries
// a trip_id; pressure.log is never read here (D-14).
function readWslPressure() {
  try {
    const body = fs.readFileSync(WSL_PRESSURE_FLAG, 'utf8');
    let ack = null;
    if (/^trip_id=/m.test(body)) {
      try { ack = fs.readFileSync(WSL_PRESSURE_ACK, 'utf8'); } catch { ack = null; } // no ack = not acked
    }
    const label = wslTripLabel(body, ack);
    // `fault` ignores the ack (2026-12-09 close review): acknowledging a trip hides its TOKEN,
    // but the meta-glyph's question is whether pressure is critical NOW, which an ack does not
    // answer. The glyph gates `fault` on the state file's process tier (runMain).
    const raw = wslTripLabel(body, null);
    return {
      token: label ? `\x1b[31m⚠ ${label}\x1b[0m` : '',
      fault: raw ? `\x1b[31m⚠ ${raw}\x1b[0m` : '',
    };
  } catch {
    return { token: '', fault: '' }; // no flag = no trip = silent
  }
}

// wsl-pressure PROBE-BROKEN flag: written by ~/scripts/health/wsl-pressure-check.sh when
// the monitor ITSELF fails (probe errored / bash-count unparseable → exit 3, NO trip flag).
// The SECOND distinct wsl signal: the trip reader above says "a real leak was detected";
// this says "the monitor is DEAD — you have no detection at all, drifting blind toward the
// same OOM ceiling." A dead monitor is a pull-only fault (systemctl / pressure.log / unit
// failed-state); this surfaces it on the always-visible push surface within ~60s.
const WSL_PRESSURE_BROKEN_FLAG = path.join(os.homedir(), '.local', 'state', 'wsl-stack', 'wsl-pressure-broken.flag');

// wsl-pressure probe-broken alarm. RED — same imminent-OOM severity class as the trip
// (blind ≥ tripped: a trip means the monitor WORKED). EXISTENCE is the signal (the flag's
// content is forensic only), mirroring the trip reader's empty-flag handling. AUTO-RECOVERS:
// the producer rm's this flag on the next healthy classify (ok/warn/crit), so — unlike the
// durable, operator-cleared trip flag — a recovered monitor self-clears (it is not a forensic
// artifact). Fail-silent: any error → '' (absent flag = healthy monitor = silent).
function readWslProbeBroken() {
  try {
    fs.accessSync(WSL_PRESSURE_BROKEN_FLAG);
    return `\x1b[31m⚠ wsl:probe-broken\x1b[0m`;
  } catch {
    return ''; // no flag = monitor healthy = silent
  }
}

// wsl-pressure CURRENT-STATE file (2026-12-09): written by cross-repo
// health/scripts/wsl-pressure-check.sh on every run that classified (ok/warn/crit), overwritten
// whole via temp-then-rename, left untouched on a probe-BROKEN run. It is the one wsl-pressure
// input that says what the LATEST run found, where the trip flag is a latch written only on `!!`
// and pressure.log is too big for the render path (D-14; the 2026-04-26 capture-pane wedge). Two
// readings come out of it:
//   - the guest-disk token: the first WARN-tier class on the statusline, an exception to warn
//     classes being log-only, by operator ruling (docs/decisions.md 2026-12-09). A full guest
//     stops every session at once, and the 200 GB warn is the only lead time before the 120 GB
//     critical trip.
//   - `active`: whether process pressure is live NOW, the field the meta-glyph's trip gate keys
//     on (hooks brief 2026-08-15-wsl-pressure-active-field).
// Format (the producer's header is the source of truth): line 1 `wsl-pressure-state v1`, then
// `ts <ISO>`, `class ok|warn|crit`, `process none|warn|crit`, and zero or more `disk <marker line>`.
// Staleness is NOT judged here: the file is written by the same run as pressure.log, so the
// producer-liveness guard (readWslMonitorState) already vouches for it. composeWslFront renders
// the disk token even when that producer is stale: the last free-space reading stays true until
// space is freed, and the liveness token beside it says the reading has stopped updating.
const WSL_PRESSURE_STATE = path.join(os.homedir(), '.local', 'state', 'wsl-stack', 'wsl-pressure-state');
// The file is a few hundred bytes; anything past this is not the producer's file.
const WSL_PRESSURE_STATE_MAX_BYTES = 16 * 1024;
// Which process-class tiers count as "pressure active now" for the meta-glyph's trip gate.
// 'crit' only: the 30-min run classifies `! bash process count high` (>100) on roughly half
// of all runs (pressure.log 2026-12-10: 348 warn rows to 314 ok, 306 of them that class), so a
// warn gate would hold ⌃ for as long as any trip stayed latched. A crit run is the condition
// the trip itself latches on, observed now.
const WSL_ACTIVE_TIERS = new Set(['crit']);
const WSL_STATE_UNKNOWN = Object.freeze({ disk: Object.freeze({ token: '', fault: '' }), active: null });

// Pure parse of the state file body. Returns { process, disk: [lines] } or null when the body is
// not a v1 state file with a process line (malformed reads as unknown, never as calm).
function parseWslPressureState(body) {
  if (typeof body !== 'string') return null;
  const lines = body.split('\n');
  if (lines[0] !== 'wsl-pressure-state v1') return null;
  let proc = null;
  const disk = [];
  for (const line of lines.slice(1)) {
    const m = line.match(/^process (none|warn|crit)$/);
    if (m) { proc = m[1]; continue; }
    // An empty `disk ` record is no marker line (the producer never writes one): dropped, so it
    // cannot reach wslDiskToken's never-silent fallback (2026-12-09 close review, round 2, F2).
    if (line.startsWith('disk ') && line.slice(5).trim()) disk.push(line.slice(5));
  }
  if (proc === null) return null;
  return { process: proc, disk };
}

// Pure: the producer's guest-disk marker lines → { token, fault }. The token carries the number
// the line names (free GB, floored so 199.9 never reads as the 200 bar; growth rounded per day):
//   `! WSL guest disk low: 180.0 GB …`         → orange-208 `wsl:disk 180GB`
//   `! WSL guest disk growing: 25.3 GiB/day …` → orange-208 `wsl:disk +25GiB/d`
//   both                                       → orange-208 `wsl:disk 180GB +25GiB/d`
//   `!! WSL guest disk critical: 110.0 GB …`   → RED `⚠ wsl:disk 110GB` (+ the rate if present)
//   a disk line none of these parse            → `wsl:disk` (never silent on a real line)
// The critical tier renders here too, beside the trip it latched: the trip token for the disk
// class is `wsl:disk-trip` with no number, so without this the free-space figure would vanish
// exactly when the disk got worse. `fault` (the meta-glyph input) is the token on the critical tier only: a
// warn is lead time, not a current fault of this session.
function wslDiskToken(diskLines) {
  if (!Array.isArray(diskLines) || diskLines.length === 0) return { token: '', fault: '' };
  let crit = null, low = null, rate = null;
  for (const l of diskLines) {
    let m;
    if ((m = l.match(/^!! WSL guest disk critical: ([0-9]+(?:\.[0-9]+)?) GB\b/))) crit = parseFloat(m[1]);
    else if ((m = l.match(/^! WSL guest disk low: ([0-9]+(?:\.[0-9]+)?) GB\b/))) low = parseFloat(m[1]);
    else if ((m = l.match(/^! WSL guest disk growing: ([0-9]+(?:\.[0-9]+)?) GiB\/day\b/))) rate = parseFloat(m[1]);
  }
  const parts = [];
  const free = crit !== null ? crit : low;
  if (free !== null) parts.push(`${Math.floor(free)}GB`);
  if (rate !== null) parts.push(`+${Math.round(rate)}GiB/d`);
  const label = parts.length ? `wsl:disk ${parts.join(' ')}` : 'wsl:disk';
  const isCrit = crit !== null || diskLines.some(l => l.startsWith('!! '));
  if (isCrit) {
    const token = `\x1b[31m⚠ ${label}\x1b[0m`;
    return { token, fault: token };
  }
  return { token: `\x1b[38;5;208m${label}\x1b[0m`, fault: '' };
}

// Reader. Returns { disk: { token, fault }, active: true | false | null }; null = unknown (file
// absent, oversized, malformed or unreadable). Fail-silent: any error → WSL_STATE_UNKNOWN.
function readWslPressureState() {
  try {
    const st = fs.statSync(WSL_PRESSURE_STATE);
    if (!st.isFile() || st.size > WSL_PRESSURE_STATE_MAX_BYTES) return WSL_STATE_UNKNOWN;
    const s = parseWslPressureState(fs.readFileSync(WSL_PRESSURE_STATE, 'utf8'));
    if (!s) return WSL_STATE_UNKNOWN;
    return { disk: wslDiskToken(s.disk), active: WSL_ACTIVE_TIERS.has(s.process) };
  } catch {
    return WSL_STATE_UNKNOWN; // no file = producer not yet writing it = unknown, silent
  }
}

// claude-cap bypass flag: written by cross-repo health/scripts/claude-cap-census.sh
// (riding wsl-pressure.timer, every 30 min) when the Claude memory-cap is NOT applying —
// claude procs outside claude-cap-*.scope and/or a login shell no longer resolving
// `claude` to ~/.local/capbin. The flag was write-only until readClaudeCapBypass()
// below became its consumer (the seam was silently bypassed twice in four days, both
// found by hand — cross-repo .planning/debug/resolved/claude-cap-uncapped-launch.md).
const CLAUDE_CAP_BYPASS_FLAG = path.join(os.homedir(), '.local', 'state', 'wsl-stack', 'claude-cap-bypass.flag');

// claude-cap bypass alarm. Severity split by CAUSE (the flag's machine line carries
// `capped=N uncapped=N seam_ok=K`, and since cross-repo c6cf10ba1 (2026-09-18) APPENDS
// ` misplaced=P scopes=S` — the regexes below are word-bounded, so appended fields are
// invisible to the first three arms):
//   seam_ok=0      → RED `⚠ claude:seam-broken uncapped=N` — the control is dead for
//                    every FUTURE launch (structurally wsl:probe-broken: blind ≥ tripped).
//   seam_ok=1,N>0  → orange-208 `claude:uncapped=N` — Claude Code roots outside the cap
//                    with a healthy seam. Advisory, not act-now (RED here would train the
//                    operator to ignore the badge). Not "self-draining": the census now sees
//                    background roots (daemons, pty-hosts), which are replaced at their
//                    daemon's next restart, never drained.
//   seam_ok=1,N=0,misplaced=P>0
//                  → DIM `claude:misplaced=P` — nothing escaped the cap; background roots sit
//                    in an interactive session's scope. A tracked placement gap (cross-repo
//                    brief 2026-09-04-claude-daemon-and-bg-spares-…) that persists until
//                    each daemon restarts, so it renders quietly and its `fault` is '' —
//                    it must not drive the meta-glyph or it would read ⌃ for days.
//   unparseable    → orange-208 `claude:bypass` — never go silent on a real bypass
//                    (mirrors readWslPressure's `wsl:pressure` fallback; also covers a
//                    lingering pre-seam_ok-format flag).
// NON-STICKY, unlike the operator-cleared trip flag: the census rewrites the flag every
// run and rm's it on a clean one, so absence = census-clean and no rm instruction is
// rendered. Fail-silent: any error → { token: '', fault: '' } (absent flag = cap applying
// = silent). Returns { token, fault }: `token` renders in the front; `fault` feeds the
// meta-glyph and equals `token` on every arm except misplaced.
function readClaudeCapBypass() {
  try {
    const body = fs.readFileSync(CLAUDE_CAP_BYPASS_FLAG, 'utf8');
    const seam = body.match(/\bseam_ok=([01])\b/);
    const un = body.match(/\buncapped=(\d+)\b/);
    const mis = body.match(/\bmisplaced=(\d+)\b/);
    const uncapped = un ? parseInt(un[1], 10) : 0;
    const misplaced = mis ? parseInt(mis[1], 10) : 0;
    const fault = (token) => ({ token, fault: token });
    if (seam && seam[1] === '0') return fault(`\x1b[31m⚠ claude:seam-broken uncapped=${uncapped}\x1b[0m`);
    if (seam && uncapped > 0) return fault(`\x1b[38;5;208mclaude:uncapped=${uncapped}\x1b[0m`);
    if (seam && un && misplaced > 0) return { token: `\x1b[2mclaude:misplaced=${misplaced}\x1b[0m`, fault: '' };
    return fault(`\x1b[38;5;208mclaude:bypass\x1b[0m`);
  } catch {
    return { token: '', fault: '' }; // no flag = cap applying = silent
  }
}

// wsl-stack PRODUCER-LIVENESS guard: the dead-man's switch the three flag readers above
// structurally CANNOT be. All three flags are driven by wsl-pressure.timer; every reader
// keys on flag existence/contents, so a dead/masked timer freezes all three in their last
// state and each reader keeps rendering it as current. wsl-pressure-broken.flag cannot
// cover this — the producer writes it on its OWN exit-3 path, so it means "ran and failed",
// never "never ran". The dangerous case is the SILENT one: claude-cap-bypass.flag ABSENT +
// producer dead reads as "cap applying" when nothing has checked in hours. No per-flag
// staleness window can cover that (there is no flag to hang a window on), which is why this
// is one shared segment keyed on the producers' LOGS, independent of every flag.
//
// Keyed on log MTIME, not on the logs' contents: the two producers write INCOMPATIBLE
// timestamp formats (pressure.log is ISO-8601 UTC `2026-08-15T11:15:16Z`; the census log is
// local-naive `2026-08-15 06:15:16`, no zone), so last-line parsing would need two parsers
// plus a timezone assumption. mtime needs neither — and pressure.log is 74KB+ and growing,
// so a readFileSync here would put an unbounded read on the render path. statSync is O(1).
//
// NOT keyed on FLAG mtime (the trap): for wsl-pressure-trip.flag the mtime IS the trip time,
// and that flag is durable by the 2026-06-15 decision that considered and REJECTED
// auto-clear-on-recovery. An mtime window would silence exactly the flag whose staleness is
// the intended behavior.
const WSL_PRESSURE_LOG = path.join(os.homedir(), '.local', 'state', 'wsl-stack', 'pressure.log');
const WSL_CENSUS_LOG   = path.join(os.homedir(), '.local', 'state', 'wsl-stack', 'claude-cap-census.log');

// 95min. DERIVED, not guessed. The unit is OnUnitActiveSec=30min + RandomizedDelaySec=60s,
// AccuracySec defaulting to 1min → 32min nominal max interval, so two missed opportunities
// are 64min. But measured reality is looser than the schedule: across 44 days / 1999
// intervals of pressure.log the max gap that was NOT downtime is 60.2min (p99 31.3min), so a
// 65min threshold would have carried under 5min of headroom. The guard's job is to report a
// dead monitor in time to MATTER, and that is bounded by the ~18h OOM runway the unit's own
// comment cites — not by two cadences. 95min buys ~35min of headroom over the observed max
// while still consuming under 9% of the runway. Trading detection latency for false-positive
// immunity is nearly free here; a RED that cries wolf would degrade the two real RED alarms
// beside it.
const WSL_MONITOR_DEAD_MS = 95 * 60 * 1000;

// 6min RUN-COMPLETION ALLOWANCE. DERIVED, not guessed (measured 2026-09-19). The systemd stamp
// (WSL_PRESSURE_TIMER_STAMP below) leads its producers' log writes, so a stamp newer than a
// stale log is not evidence the producer is dead until the run has had time to FINISH — before
// that it is in flight. How long a run takes: 374 wsl-pressure.service runs across both
// journaled boots (2026-09-12 → 09-19), Starting→Finished: p50 0.64s, p90 1.40s, p99 3.41s,
// max 8.12s; first-after-boot runs 0.76s and 0.19s; stamp → first log write ≈ 1.1s live. But
// the observed number is not the bound. Both consumers read log MTIME, and pressure.log sits
// at its 2000-line cap, so every run rewrites it via `tail | mv` at the END of the run
// (wsl-pressure-check.sh "Cap the rolling log") — after every sampler that rides the timer.
// Stamp → pressure.log mtime is therefore bounded structurally by: census seam probe 30s
// + 2 × `timeout 10 systemctl` + swap capture `timeout -k 10 180` = 240s. Chosen: 240s × 1.5
// = 360s, the grace ceiling's own ratio (490s → 720s). An observed-only number (≈12s) or an
// unexamined 60s would emit `wsl:pressure-unfinished` the first time the swap capture
// legitimately hits its timeout — crying wolf in exactly the case the guard exists to report
// truthfully. Cost: `*-unfinished` becomes actionable 6min after the stamp, against a 95min
// dead threshold (≈6%). Twin: WSL_MONITOR_RUN_ALLOWANCE_SECS=360 in the bash pull half; the
// cross-repo coupling probe compares the two like it compares the dead threshold.
// Re-derivation procedure: cross-repo docs/coupling/wsl-monitor-liveness-thresholds.md.
const WSL_MONITOR_RUN_ALLOWANCE_MS = 6 * 60 * 1000;

// Boot grace CEILING — a backstop, no longer the primary mechanism. After every WSL2 start
// the logs are legitimately as old as the downtime until the first run lands, so the segment
// must stay silent until the producer has had its chance. The question that actually matters
// is "has the timer fired yet this boot?", and systemd answers it directly (see
// WSL_PRESSURE_TIMER_STAMP below) — this constant only bounds how long we wait for that
// answer, so an absent or frozen stamp can never suppress the guard forever.
//
// WHY THIS IS NOT AN ELAPSED-TIME GATE ANY MORE. It was, keyed on /proc/uptime alone, and that
// fired on a healthy box (boot -6, 2026-08-07: first run at 489.976s against a then-480s grace).
// The event gate (the stamp) fixed the rule; what still decides when the ceiling expires is the
// CLOCK it is measured on, and since 2026-11-03 that is this distro's boot age, not the kernel's
// (readBootAgeMs below): the large, unbounded term between kernel start and the timer is the time
// BEFORE this distro's systemd starts — a boot-time disk compaction holds it back for up to ~12min —
// not the user manager's start-up, which trails PID 1 by at most 94.5s measured. 12min clears the
// worst observed first run (398s after PID 1) by ~320s while a stamp is unavailable.
//
// RESIDUAL (stated, not implied away): a host SUSPEND still defeats this. `man systemd.timer`
// is explicit that without WakeSystem= a monotonic timer's clock pauses while suspended, so on
// a sleeping host the schedule freezes while log mtime keeps aging — the guard could
// false-positive for up to one cadence after resume, and the stamp would be equally stale
// because the timer genuinely did not fire. It does not bite here: CLOCK_BOOTTIME minus
// CLOCK_MONOTONIC measured 0.000s over 48.51h, and `journalctl -b all` across 17 boots shows
// zero suspend events. If a sleeping host ever enters scope the lever is the UNIT, not this
// file — `OnCalendar=` makes Persistent= catch-up live (the unit's own comment names it).
// Contract + re-derivation procedure: cross-repo docs/coupling/wsl-monitor-liveness-thresholds.md.
const WSL_MONITOR_BOOT_GRACE_MS = 12 * 60 * 1000;

// systemd writes this stamp on EVERY trigger of wsl-pressure.timer — its mtime IS the last
// trigger time, maintained by the scheduler itself rather than inferred from a producer's
// side effects. Verified ordering on a live run: stamp 09:50:17.444, then the census log at
// .947 and pressure.log at .951 — the stamp leads the producers by ~0.5s.
//
// The unit's own comment calls its `Persistent=true` INERT, and that is true of CATCH-UP
// (monotonic triggers only) but NOT of the stamp: systemd maintains the file regardless, so
// this signal costs nothing and needs no unit change.
//
// It proves the TIMER fired, never that the producer COMPLETED — which is exactly why it
// anchors the grace and does not replace the log-mtime staleness check. The pair is strictly
// more expressive than either alone, and since 2026-09-19 the classifier draws on it twice:
// a stamp fired THIS boot with AGE under WSL_MONITOR_RUN_ALLOWANCE_MS beside a non-fresh log
// is 'inflight' (the run has not had time to finish — no verdict), and a stamp fired THIS
// boot, older than the allowance but younger than the dead threshold, beside a stale log is
// an `*-unfinished`
// verdict — that producer's when the sibling is fresh, `monitor-unfinished` when BOTH are
// stale (the timer is fine; the run started and never reached its writes).
//
// Bonus the /proc/uptime anchor could never have: this path is under $HOME, so makeFakeHome()
// fixtures drive it directly — the exact limitation readBootAgeMs() documents below.
const WSL_PRESSURE_TIMER_STAMP = path.join(
  os.homedir(), '.local', 'share', 'systemd', 'timers', 'stamp-wsl-pressure.timer');

// Time since THIS DISTRO booted, as ms — the age of its systemd (PID 1), not of the kernel.
//
// WHY NOT /proc/uptime. On WSL2 the kernel belongs to a utility VM that can run long before this
// distro starts: the boot-time disk compaction (cross-repo scripts/wsl-maint/keepalive-boot.ps1)
// boots the VM, compacts the distro's disk from Windows, then starts the distro. On 2026-11-03
// the kernel clock read 699.5 s at PID 1's first log line, the 12-min ceiling expired before the
// first timer run (1051.4 s), and this segment rendered `wsl:monitor-dead` on a healthy box. So
// boot age = kernel uptime − PID 1's start (/proc/1/stat field 22, USER_HZ ticks — 100 on Linux,
// as ccProcessStartMs above already assumes). Across 11 boots the first run lands 324–398 s after
// PID 1, against 326–1102 s after the kernel. A distro restart inside one kernel boot moves PID 1
// too (boot -18: a new systemd at 640.66 s), which is the boundary the "fired this boot" test wants.
// PID 1 is trusted only when /proc/1/comm is `systemd` and every number parses — a sandbox has its
// own first process — else kernel uptime, i.e. the previous behaviour. Twin: wml_boot_age_secs in
// skills dhx/infra/references/wsl-monitor-liveness.sh; DEC-2026-11-03-infra-monitor-boot-age-from-
// distro-pid1 (skills) records the derivation and the rejected user-manager anchor.
//
// Own try/catch → null (an unreadable kernel clock must not be able to suppress the guard AND must
// not be able to fabricate one) — null means "cannot apply the boot grace", and classify below
// treats that as "grace does not apply" rather than as fresh.
const WSL_PROC_UPTIME = process.env.DHX_WSL_PROC_UPTIME || '/proc/uptime';
const WSL_PROC1_STAT = process.env.DHX_WSL_PROC1_STAT || '/proc/1/stat';
const WSL_PROC1_COMM = process.env.DHX_WSL_PROC1_COMM || '/proc/1/comm';
function readBootAgeMs() {
  // Probe hook, mirroring REGISTRY_STARTUP_SUPPRESS_MS's DHX_WSL_UPTIME_MS-style override:
  // /proc is not under $HOME, so a makeFakeHome() fixture cannot control it. It overrides the
  // whole computation with a boot age (the name predates the distro anchor). `unknown` means
  // "unreadable" — null, exactly as the bash twin reads it (before 2026-11-03 it fell through to
  // the live read, so the two copies disagreed on that input). Any other non-numeric or negative
  // value falls through to the real read. The DHX_WSL_PROC_* paths drive the real reader instead.
  const raw = process.env.DHX_WSL_UPTIME_MS;
  if (raw === 'unknown') return null;
  const override = parseFloat(raw);
  if (Number.isFinite(override) && override >= 0) return override;
  // Strict, and identical to the bash twin: the first whitespace-separated field must be digits
  // with an optional fraction, else unknown (null). A looser parse disagreed with bash on garbage
  // and on leading whitespace (mutation pass, 2026-11-03).
  let field;
  try {
    field = String(fs.readFileSync(WSL_PROC_UPTIME, 'utf8')).trim().split(/\s+/)[0];
  } catch {
    return null;
  }
  if (!/^\d+(\.\d+)?$/.test(field)) return null;
  const up = Math.floor(parseFloat(field)); // whole seconds, as the bash twin computes
  try {
    // Exact after the trailing newline only — bash's $(cat) strips trailing newlines and nothing else.
    if (String(fs.readFileSync(WSL_PROC1_COMM, 'utf8')).replace(/\n+$/, '') === 'systemd') {
      const stat = String(fs.readFileSync(WSL_PROC1_STAT, 'utf8'));
      const rest = stat.slice(stat.lastIndexOf(') ') + 2).trim().split(/\s+/);
      const start = rest[19]; // field 22 overall
      if (stat.lastIndexOf(') ') >= 0 && /^\d+$/.test(start || '')) {
        const age = up - Math.floor(parseInt(start, 10) / 100);
        if (age >= 0) return age * 1000;
      }
    }
  } catch {
    // fall through to the kernel clock
  }
  return up * 1000;
}

// Age of a producer log in ms, or null when it cannot be judged (absent / unreadable /
// future mtime). null is deliberately NOT "stale": it is the per-producer status `missing`,
// which classifyWslMonitorState weighs against INSTALL EVIDENCE — exactly two things count, a
// FRESH sibling log or a timer stamp fired THIS boot — and reports as `*-missing` only when
// that evidence exists. With neither, both-missing stays silent: a machine that never
// installed the stack must not carry a permanent RED. A missing log NEVER gets an invented
// age (`ageMs: null`, no age suffix on the token). Also used for the timer stamp's own age.
function wslLogAgeMs(file, now) {
  try {
    const ageMs = now - fs.statSync(file).mtimeMs;
    return (Number.isFinite(ageMs) && ageMs >= 0) ? ageMs : null;
  } catch {
    return null;
  }
}

// Classification, exported for deterministic tests. Each producer is read as one of THREE
// statuses — `missing` (age null: absent / unreadable / future mtime), `stale` (age ≥ dead
// threshold), `fresh` — and the kinds below name what was OBSERVED; none asserts an unproved
// cause. pressure-stale does not prove "the timer stopped": the census rides the pressure
// script's tail via `[ -x "$CAPCENSUS" ] && { "$CAPCENSUS" --quiet || true; }` — a missing or
// non-executable script is skipped SILENTLY and a failure is swallowed, so the census can
// freeze while pressure stays fresh. And the pressure log is written BEFORE the census is
// invoked, so the converse (pressure log write fails, census still runs) is reachable too.
// Selection is evaluated TOP-DOWN in this order (the bash twin evaluates the same order):
//   1 inside grace          → 'warming'   (no producer has run YET this boot — trust is
//                                          UNPROVEN, not vouched; token '', nothing red
//                                          renders, composeWslFront suppresses both
//                                          self-clearing flags)
//   2 stamp fired THIS boot
//     AND stamp age < allowance,
//     any log not fresh     → 'inflight'  (the timer fired moments ago and the run has not
//                                          had time to finish; same shape as warming — no
//                                          token, both self-clearing flags suppressed)
//   3 both logs missing     → 'monitor-missing' iff the stamp fired THIS boot, else silent
//                                          (no install evidence → never-installed → null)
//   4 one log missing,
//     sibling FRESH         → 'pressure-missing' / 'census-missing' (the fresh sibling IS
//                                          the install evidence; no age — none exists)
//   5 stamp fired THIS boot
//     AND stamp age < dead,
//     both stale            → 'monitor-unfinished' (the timer is fine — the ONE process that
//                                          is wsl-pressure.service started and hung whole,
//                                          so neither log moved; coverage age = the NEWER
//                                          log, as for 'monitor')
//     one stale, one fresh  → 'pressure-unfinished' / 'census-unfinished' (the timer is
//                                          fine — the producer ran and did not complete;
//                                          carries that producer's own log age)
//   6 today's verdicts      → 'monitor'   (both stale AND the stamp is dead / absent /
//                                          from a previous boot — the timer has not fired
//                                          THIS boot within the dead threshold, so it
//                                          genuinely IS the timer's story; coverage age =
//                                          the NEWER log)
//                             'pressure'  (trip + probe-broken flags unvouched)
//                             'census'    (claude-cap-bypass flag unvouched)
//                             null        (silent)
// Consequences that are deliberate, not gaps: one log missing beside a STALE sibling falls
// through to step 6 (the stale sibling's verdict); a stamp from a PREVIOUS boot is not
// install evidence. Round 2 (2026-09-19): the first cut sent both-stale + alive-stamp to
// 'monitor' on the theory that "the timer really is the story" — refuted at close review,
// because a 600 s stamp proves the scheduler fired and the pull surface still told the
// operator to restart it. `wsl-pressure-check.sh` runs `claude-cap-census.sh` as a CHILD, so
// a producer that hangs most plausibly hangs whole and writes neither log: that is
// 'monitor-unfinished', and 'monitor' is now reachable only without an alive stamp. Round 3
// (2026-09-20): "alive" has TWO conjuncts — fired THIS boot and younger than the dead
// threshold. Age alone misread the previous-boot window: a stamp older than uptime but
// younger than 5700 s (the first ~80 min after a boot in which the timer did not fire) is
// a scheduler that never ran this boot, i.e. 'monitor', never `*-unfinished`. Round 4 (same
// day): EVERY rung that reads the stamp — 2 (inflight), 3 (monitor-missing), 5 (unfinished)
// — carries fired-this-boot. Unknown uptime makes `fired` false (readTimerFiredSinceBoot:
// "cannot locate boot; let the ceiling govern"), so no stamp-keyed rung can suppress or
// invent a verdict there: both ceilings fail toward REPORTING, and today's verdicts govern.
// Has wsl-pressure.timer fired since THIS boot? Compares the systemd stamp's mtime against
// this distro's boot wall-time (now - boot age, i.e. PID 1's start; readBootAgeMs). Own try/catch → false, and false means "grace still applies",
// which is safe precisely because the grace is now ceiling-bounded: an absent stamp (timer
// never installed) or an unreadable one delays the guard by at most WSL_MONITOR_BOOT_GRACE_MS
// rather than suppressing it indefinitely. A stamp left over from a PREVIOUS boot correctly
// reads as "not yet fired" — its mtime predates boot wall-time.
function readTimerFiredSinceBoot(uptimeMs, now) {
  if (uptimeMs === null) return false; // cannot locate boot; let the ceiling govern
  try {
    return fs.statSync(WSL_PRESSURE_TIMER_STAMP).mtimeMs > (now - uptimeMs);
  } catch {
    return false;
  }
}

// `stampAgeMs` (5th, 2026-09-19) is the timer stamp's own age from wslLogAgeMs — null when
// the stamp is absent / unreadable / future-dated. `undefined` (the pre-existing 4-arg call
// shape) is treated exactly as null, so a caller that does not know about the allowance gets
// today's selection and can never be handed 'inflight' or `*-unfinished`.
// INVARIANT: the bash twin wml_snapshot() in ~/repos/skills/dhx/infra/references/
// wsl-monitor-liveness.sh MUST evaluate the SAME six steps in the SAME order with the same
// constants (WSL_MONITOR_RUN_ALLOWANCE_SECS=360), emit the same kind spellings, and carry the
// same age per kind (`-` for `*-missing`). Pinned from both sides: this file's probe, skills'
// probe-infra-monitor-liveness.sh, and cross-repo
// scripts/health/tests/probe-wsl-monitor-liveness-coupling.sh (which calls this function
// directly with five arguments).
function classifyWslMonitorState(pressureAgeMs, censusAgeMs, uptimeMs, timerFiredSinceBoot, stampAgeMs) {
  // Step 1 — post-boot grace: suppress the VERDICT only while the scheduler has NOT yet fired
  // this boot, and only up to the ceiling. Once the timer has fired, a stale log is real
  // evidence, not boot lag.
  //
  // 'warming', NOT null (2026-09-19). Returning null made the grace mean "TRUSTED" rather than
  // "do not alarm": composeWslFront derives flag suppression from this kind, so a null handed
  // it nothing to derive from and an old wsl-pressure-broken.flag / claude-cap-bypass.flag —
  // both PRODUCER-SELF-CLEARING, so one surviving a reboot is precisely the unvouched case —
  // kept rendering as a current RED verdict for up to the full ceiling. That is the same
  // invariant this family exists to enforce ("never assert a verdict you cannot vouch for")
  // failing on a different axis: suppression fired when a producer was confirmed DEAD but not
  // when it was merely UNPROVEN. Carried in `kind` rather than in a new per-producer status
  // field because `kind` is the carrier every consumer actually reads.
  // `token: ''` keeps the public contract byte-identical — readWslMonitorState still emits an
  // empty token, WSL_MONITOR_LABELS has no 'warming' entry, and no wsl:*-dead ever renders
  // inside the grace. `ageMs: null` is deliberate: there is no meaningful duration yet.
  // The ceiling (WSL_MONITOR_BOOT_GRACE_MS) and the stamp anchor are UNCHANGED — the fix is
  // what the grace MEANS, never how long it lasts.
  // INVARIANT: the bash twin wml_snapshot() in ~/repos/skills/dhx/infra/references/
  // wsl-monitor-liveness.sh MUST emit kind=warming from its own grace branch, and wml_state's
  // four-state stdout projection MUST stay byte-identical (consumers parse `${STATE##* }`).
  // Pinned from both sides: this file's probe, skills' probe-infra-monitor-liveness.sh, and
  // cross-repo scripts/health/tests/probe-wsl-monitor-liveness-coupling.sh.
  if (!timerFiredSinceBoot && uptimeMs !== null && uptimeMs < WSL_MONITOR_BOOT_GRACE_MS) {
    return { kind: 'warming', ageMs: null, token: '' };
  }
  // Per-producer status. `missing` is null (wslLogAgeMs never emits anything else for a log
  // it cannot judge); a non-finite value from a direct caller is treated the same way rather
  // than compared, so garbage can neither fabricate a verdict nor suppress one.
  const status = (a) => (!Number.isFinite(a) ? 'missing' : (a >= WSL_MONITOR_DEAD_MS ? 'stale' : 'fresh'));
  const P = status(pressureAgeMs);
  const C = status(censusAgeMs);
  const stampAge = Number.isFinite(stampAgeMs) ? stampAgeMs : null;
  // Step 2 — in flight: the timer fired THIS boot, under WSL_MONITOR_RUN_ALLOWANCE_MS ago, and
  // at least one log has not caught up. The stamp LEADS the producers' writes (it is written
  // by the scheduler before the service starts), so a stamp newer than a stale log proves
  // nothing about the producer until the run has had time to finish. No verdict, no token;
  // like warming, both self-clearing flags are suppressed because nothing has re-vouched them
  // yet. Two fresh logs never reach here: there is nothing to wait for.
  // TWO conjuncts (round 4, 2026-09-20), not age alone. With uptime UNKNOWN the caller passes
  // fired=false ("cannot locate boot; let the ceiling govern"), and this rung must then NOT
  // suppress: it has just been told the stamp is not this boot's, and suppressing on it
  // anyway would be the grace's own failure mode on a different ceiling — the grace does not
  // apply on unknown uptime either, so both ceilings fail toward reporting. The residual is
  // the cheaper error: a PREVIOUS-boot stamp inside the allowance is only possible within
  // 360 s of a reboot, and there it reads as today's verdict (a RED for at most 6 min after
  // boot, on a box whose timer is about to fire) rather than as a silent suppression.
  const inAllow = timerFiredSinceBoot && stampAge !== null && stampAge < WSL_MONITOR_RUN_ALLOWANCE_MS;
  if (inAllow && (P !== 'fresh' || C !== 'fresh')) {
    return { kind: 'inflight', ageMs: null, token: '' };
  }
  // Step 3 — both logs missing. Reportable only with install evidence, and with both logs
  // gone the only evidence left is the timer stamp having fired THIS boot (a stamp from a
  // previous boot is not evidence). Without it this is never-installed → silent.
  if (P === 'missing' && C === 'missing') {
    return timerFiredSinceBoot ? { kind: 'monitor-missing', ageMs: null } : null;
  }
  // Step 4 — one log missing beside a FRESH sibling: the sibling is the install evidence.
  // No age — a missing file has none, and inventing one is exactly the lie this guard exists
  // to refuse. (Missing beside a STALE sibling falls through to step 6 on purpose: the stale
  // sibling's verdict is the story, and the pull surface still renders `log missing`.)
  if (P === 'missing' && C === 'fresh') return { kind: 'pressure-missing', ageMs: null };
  if (C === 'missing' && P === 'fresh') return { kind: 'census-missing', ageMs: null };
  // Step 5 — ran but did not finish: the stamp is alive and past the allowance, and at least
  // one producer's log is stale. "Alive" is TWO conjuncts, both required: the stamp fired THIS
  // boot (mtime after boot wall-time — the same predicate step 3 uses as install evidence) AND
  // it is younger than the dead threshold. Age alone is not enough (round 3, 2026-09-20): in
  // the first ~80 min after a boot in which the timer has not fired, a stamp left by the
  // PREVIOUS boot is older than uptime yet younger than 5700 s — reading that as alive sent a
  // never-ran-this-boot scheduler to the producer diagnosis. With both conjuncts the timer is
  // demonstrably fine, so whatever is stale is the RUN's failure, not the scheduler's.
  // (`inflight` above carries the same conjunct since round 4 — every stamp-reading rung does.)
  // Both stale → 'monitor-unfinished': wsl-pressure.service is one process (the census runs as
  // the pressure script's child), so a hang most plausibly takes both writes with it; the age
  // is the NEWER log, the same coverage-age rule and reason as 'monitor' below. One stale
  // beside a fresh sibling → that producer's own `*-unfinished`, carrying its own log age.
  // The three predicates are disjoint; the both-stale arm is first only for readability.
  const stampAlive = timerFiredSinceBoot && stampAge !== null && stampAge < WSL_MONITOR_DEAD_MS;
  if (stampAlive && P === 'stale' && C === 'stale') return { kind: 'monitor-unfinished', ageMs: Math.min(pressureAgeMs, censusAgeMs) };
  if (stampAlive && P === 'stale' && C === 'fresh') return { kind: 'pressure-unfinished', ageMs: pressureAgeMs };
  if (stampAlive && C === 'stale' && P === 'fresh') return { kind: 'census-unfinished', ageMs: censusAgeMs };
  // Step 6 — today's verdicts. 'monitor' is reachable here only with a stamp that is dead,
  // absent, or from a previous boot (a stamp fired this boot and alive beside two stale logs
  // left at step 5), so it now means exactly what its token says: both producers dark AND
  // the timer has not fired this boot within the dead threshold.
  const p = P === 'stale';
  const c = C === 'stale';
  // NEWER of the two, not older. The token renders `wsl:monitor-dead <age>`, and the pull
  // surface renders it as the sentence "no producer has checked in for <age>" — which is only
  // true of the MOST RECENT write across both producers. Math.max named the oldest producer's
  // downtime and asserted it as the coverage gap: 2h-stale pressure + 9h-stale census claimed
  // "no producer has checked in for 9h" when one had checked in 2h ago.
  // WHY the worst-case age is not the thing to report here: 'monitor' fires only once BOTH are
  // stale, so a long-dark producer was already on screen as 'census-dead 9h' (or 'pressure-dead')
  // the whole time it was dark. The new fact at this transition is total blindness, which began
  // when the newer producer went quiet. Reporting max re-reports the old outage under a new label.
  // The per-producer detail is not lost — the /dhx:infra pull surface prints both ages beneath
  // the headline (surface-monitor-liveness.sh, monitor branch), per the push/pull split this
  // family already follows: push carries the actionable now-state, pull carries the forensics.
  // INVARIANT: the bash twin wsl_state() in ~/repos/skills/dhx/infra/references/
  // wsl-monitor-liveness.sh MUST select the same end of the range (`p < c ? p : c`). Two
  // different ages for one condition trains distrust in the guard. Pinned from both sides:
  // this probe's newer-age assertion, and scenario 10 of skills' probe-infra-monitor-liveness.sh.
  if (p && c) return { kind: 'monitor', ageMs: Math.min(pressureAgeMs, censusAgeMs) };
  if (p) return { kind: 'pressure', ageMs: pressureAgeMs };
  if (c) return { kind: 'census', ageMs: censusAgeMs };
  return null;
}

// Push vocabulary for the VERDICT kinds only. 'warming' and 'inflight' have no entry by design
// (no token ever renders for them). Spellings are shared byte-for-byte with the bash twin.
const WSL_MONITOR_LABELS = {
  monitor: 'wsl:monitor-dead',
  pressure: 'wsl:pressure-dead',
  census: 'wsl:census-dead',
  'pressure-missing':    'wsl:pressure-log-missing',
  'census-missing':      'wsl:census-log-missing',
  'monitor-missing':     'wsl:monitor-logs-missing',
  'pressure-unfinished': 'wsl:pressure-unfinished',
  'census-unfinished':   'wsl:census-unfinished',
  'monitor-unfinished':  'wsl:monitor-unfinished',
};

// Producer-liveness reader. RED — same imminent-OOM severity class as the trip and
// probe-broken tokens (blind >= tripped), and broader than either: a dead producer
// invalidates all three flags at once. Returns BOTH the token and the state kind, because
// the front-stack composition below needs the kind to arbitrate which stale flags to
// suppress. Fail-silent: any error → { token: '', kind: null }.
// Age rendered via formatBurnDuration (already in-file: `<1m` / `47m` / `1h58m` / `Xh` / `Nd`) —
// 5min-over-threshold and 3-days-dead are different situations and the operator should not
// have to go pull a log to tell them apart.
function readWslMonitorState() {
  try {
    const now = Date.now();
    const uptimeMs = readBootAgeMs(); // this distro's boot age, not the kernel's
    const state = classifyWslMonitorState(
      wslLogAgeMs(WSL_PRESSURE_LOG, now),
      wslLogAgeMs(WSL_CENSUS_LOG, now),
      uptimeMs,
      readTimerFiredSinceBoot(uptimeMs, now),
      wslLogAgeMs(WSL_PRESSURE_TIMER_STAMP, now), // stamp AGE (null = absent); fired-since-boot above
    );
    if (!state) return { token: '', kind: null };
    // 'warming' and 'inflight' are TRUST states, not verdicts: each must reach composeWslFront
    // (which keys on `kind` to suppress the two self-clearing flags) while rendering nothing
    // itself. Returned ahead of the label lookup on purpose — WSL_MONITOR_LABELS has no entry
    // for either by design, and `ageMs` is null, so falling through would compose
    // `⚠ undefined NaN`.
    if (state.kind === 'warming' || state.kind === 'inflight') return { token: '', kind: state.kind };
    const label = WSL_MONITOR_LABELS[state.kind];
    if (!label) return { token: '', kind: state.kind }; // never interpolate `undefined` into a render
    // `*-missing` kinds carry ageMs null — no age exists for a file that is not there, and
    // formatBurnDuration(null / 60000) would render `<1m` (0 minutes), which is a fabricated
    // age. Only a real age gets a suffix.
    const age = (state.ageMs === null || state.ageMs === undefined) ? '' : formatBurnDuration(state.ageMs / 60000);
    return { token: `\x1b[31m⚠ ${label}${age ? ' ' + age : ''}\x1b[0m`, kind: state.kind };
  } catch {
    return { token: '', kind: null }; // fail-silent, exactly like the three flag readers
  }
}

// Front-stack composition for the wsl cluster — a PURE function so the arbitration is
// testable without a render. The three flag readers stay byte-for-byte untouched; arbitration
// happens here at composition time, which is where runMain already orders and joins results.
//
// WHY arbitrate at all: the invariant this whole family serves is "never assert a verdict you
// cannot vouch for". When a producer is confirmed stale, ITS flag is an unvouched last-known
// state — continuing to render it as a current RED verdict violates the same invariant the
// liveness guard exists to enforce. So suppress exactly the flag whose producer is stale,
// and no more:
//   - trip ALWAYS survives. It is durable and operator-cleared by decision; its whole point is
//     that it outlives the incident, so staleness is a feature and suppression would be a bug.
//   - pressure stale → suppress probe-broken (same producer). The guest-disk token is NOT
//     suppressed by any kind: free space does not recover on its own (see the push below).
//   - census stale   → suppress claude-cap-bypass (same producer).
//   - WARMING (inside the boot grace) → suppress BOTH, same reason one step earlier in the
//     lifecycle: no producer has run yet this boot, so a flag that survived the reboot is
//     unvouched BY CONSTRUCTION (the producer would have rewritten or removed it on a healthy
//     run). "Not yet vouched" is not "trusted". Unlike the three stale kinds this one renders
//     no liveness token of its own (monitor.token is ''), so the grace stays quiet on the push
//     surface — the operator-facing "awaiting first producer check this boot" line is the PULL
//     surface's job (/dhx:infra), per the push/pull split this family already follows.
//   - INFLIGHT (timer fired under the run-completion allowance ago, a log not yet caught up)
//     → suppress BOTH, for the same reason as warming: the run that would re-vouch the flags
//     is still in progress. No token of its own either.
//   - `*-missing` / `*-unfinished` → suppress by PRODUCER exactly like the three `-dead`
//     kinds: the pressure family (monitor, monitor-missing, monitor-unfinished, pressure,
//     pressure-missing, pressure-unfinished) un-vouches probe-broken; the census family
//     (monitor, monitor-missing, monitor-unfinished, census, census-missing,
//     census-unfinished) un-vouches cap-bypass. The table is keyed on `kind`, never on
//     per-producer status — same as the bash twin's wml_producer_stale / wml_stale_marker.
// The suppressed detail is not lost — the /dhx:infra pull surface reports it as "last known,
// stale" (or "awaiting" for warming / inflight). Push shows the actionable now-state; pull
// carries the forensics.
// Order: trip → monitor-liveness → probe-broken → guest-disk → cap-bypass (trip's FIRST slot is a locked
// do-not-re-litigate decision; liveness slots in second because a dead producer is broader
// than a broken probe — it invalidates the census and the cap flag too; the guest-disk token sits
// with its own producer's members, ahead of the census's).
function composeWslFront({ trip, monitor, broken, disk, bypass }) {
  const out = [];
  // trip is runMain's { token, fault } (2026-12-09); a bare string is still accepted, which is
  // how the pure-function probes call it.
  const tripToken = typeof trip === 'string' ? trip : (trip && trip.token);
  if (tripToken) out.push(tripToken);
  if (monitor && monitor.token) out.push(monitor.token);
  const kind = monitor && monitor.kind;
  // 'warming' and 'inflight' suppress BOTH — unvouched-because-nothing-has-run-yet (or the run
  // is still going), not unvouched-because-the-producer-is-dead. Same suppression, earlier
  // cause. 'monitor' / 'monitor-missing' / 'monitor-unfinished' suppress both because both
  // producers are implicated (unfinished: the one process hung whole, neither log written).
  const both = kind === 'warming' || kind === 'inflight' || kind === 'monitor' || kind === 'monitor-missing' || kind === 'monitor-unfinished';
  const pressureStale = both || kind === 'pressure' || kind === 'pressure-missing' || kind === 'pressure-unfinished';
  const censusStale   = both || kind === 'census'   || kind === 'census-missing'   || kind === 'census-unfinished';
  if (broken && !pressureStale) out.push(broken);
  // The guest-disk token (2026-12-09) renders whatever the producer's liveness, unlike
  // probe-broken: guest free space does not recover on its own, so the last reading stays the
  // honest one, and a stale producer already renders its own RED token beside it. Suppressing it
  // hid a real warning (2026-12-09 close review, AC-1).
  if (disk && disk.token) out.push(disk.token);
  if (bypass && bypass.token && !censusStale) out.push(bypass.token);
  return out;
}

// ---------------------------------------------------------------------------
// Skill-pressure segment (D-01/D-02/D-03, Phase 24)
// Reads reports/skills/*/actionable/*.md from the skills repo, counts files
// whose `status` ∈ PRESSURE_STATUSES, and returns a compact ⚑N token (or ''
// at zero). All errors are swallowed — this segment is fully fail-silent.
// ---------------------------------------------------------------------------

// Mirror _OPEN_STATUSES from tests/lib/skills_report_lint.py exactly.
const PRESSURE_STATUSES = new Set(['active', 'needs-verify', 'regressed']);

// D-02: resolve the skills-repo root. Returns null if no candidate passes
// existence-validation against reports/skills/. Never throws.
function resolveSkillsRoot() {
  const candidates = [];
  // Step 1: env override — enables worktrees, alternate layouts, test harnesses.
  // Validated candidate, not unconditional: a valid path wins; an invalid value
  // falls through to Step 2. You cannot force resolveSkillsRoot→null via a bad
  // DHX_SKILLS_REPO alone — both tiers must fail accessSync(reports/skills).
  if (process.env.DHX_SKILLS_REPO) {
    candidates.push(process.env.DHX_SKILLS_REPO);
  }
  // Step 2: hardcoded default. (The 2026-05-29 symlink-derive step through
  // dhx-plugin/plugins/dhx/skills went with that link on 2026-11-03: the skills
  // now ship from the skills repo's own marketplace, dhx@dhx-skills.)
  candidates.push(path.join(os.homedir(), 'repos', 'skills'));

  for (const c of candidates) {
    try {
      fs.accessSync(path.join(c, 'reports', 'skills'));
      return c;
    } catch { /* ENOENT or broken — try next */ }
  }
  return null; // no valid candidate
}

// Inline status-only frontmatter parser (R-01: do NOT require()
// backlog-frontmatter-validator.cjs — it is not exported and calls
// main()+process.exit() at line 244, which would terminate the statusline
// process at require time). Logic copied from
// ~/repos/hooks/scripts/lib/backlog-frontmatter-validator.cjs lines 86-133.
// Returns only the `status` string, or null on parse failure.
function parseStatusFromFrontmatter(raw) {
  if (typeof raw !== 'string') return null;
  if (!raw.startsWith('---')) return null;
  const lines = raw.split(/\r?\n/);
  let end = -1;
  for (let i = 1; i < lines.length; i++) {
    if (lines[i] === '---') { end = i; break; }
  }
  if (end === -1) return null;
  for (const line of lines.slice(1, end)) {
    const m = line.match(/^status:\s*(.*)$/);
    if (!m) continue;
    let val = m[1].trim();
    // Strip outer single OR double quotes (WR-03 logic from validator).
    if (val.length >= 2) {
      const first = val[0];
      const last = val[val.length - 1];
      if ((first === '"' && last === '"' && !val.slice(1, -1).includes('"')) ||
          (first === "'" && last === "'" && !val.slice(1, -1).includes("'"))) {
        val = val.slice(1, -1);
      }
    }
    return val;
  }
  return null; // no status key found
}

const SKILL_PRESSURE_SIZE_CAP = 64 * 1024; // R-04: skip files >64 KB

// D-01: count files in reports/skills/*/actionable/ whose status ∈ PRESSURE_STATUSES.
// Returns {pressure, parseMs}. Fail-silent per-file and per-dir.
function countSkillPressure(skillsRoot) {
  const t0 = Date.now();
  let pressure = 0;
  try {
    const reportsSkills = path.join(skillsRoot, 'reports', 'skills');
    const skillDirs = fs.readdirSync(reportsSkills, { withFileTypes: true })
      .filter(e => e.isDirectory())
      .map(e => path.join(reportsSkills, e.name, 'actionable'));
    for (const actionDir of skillDirs) {
      try {
        const files = fs.readdirSync(actionDir).filter(f => f.endsWith('.md'));
        for (const f of files) {
          const filePath = path.join(actionDir, f);
          try {
            // R-04: size cap — skip files larger than SKILL_PRESSURE_SIZE_CAP.
            const stat = fs.statSync(filePath);
            if (stat.size > SKILL_PRESSURE_SIZE_CAP) continue;
            // R-04: leading-frontmatter-only scan — read up to 4 KB (ample for
            // any frontmatter block) rather than the whole file body.
            const fd = fs.openSync(filePath, 'r');
            const buf = Buffer.alloc(4096);
            const bytesRead = fs.readSync(fd, buf, 0, 4096, 0);
            fs.closeSync(fd);
            const raw = buf.slice(0, bytesRead).toString('utf8');
            const status = parseStatusFromFrontmatter(raw);
            if (status && PRESSURE_STATUSES.has(status)) pressure++;
          } catch { /* unreadable file — D-01 fail-silent, skip */ }
        }
      } catch { /* missing actionable/ dir — expected for skills with no items */ }
    }
  } catch { /* reportsSkills unreadable — D-01 fail-silent */ }
  return { pressure, parseMs: Date.now() - t0 };
}

// D-01: read skill pressure, return '' on zero or any error (fail-silent).
// Logs to STATUSLINE_ERROR_FILE only on error or slow parse (R-03: NOT
// unconditionally on every refresh — hot-path I/O noise).
function readSkillPressure() {
  try {
    const skillsRoot = resolveSkillsRoot();
    if (!skillsRoot) return '';
    const { pressure, parseMs } = countSkillPressure(skillsRoot);
    // R-03: log only on slow parse (≥50 ms) — revisit trigger per D-01.
    if (parseMs >= 50) {
      try {
        const ts = new Date().toISOString();
        const line = JSON.stringify({ ts, segment: 'skillPressure', slow: true, skillsRoot, pressure, parseMs }) + '\n';
        fs.appendFile(STATUSLINE_ERROR_FILE, line, () => {});
      } catch { /* log failure must never block statusline */ }
    }
    if (pressure === 0) return ''; // D-03: silent at zero
    return `\x1b[38;5;208m⚑${pressure}\x1b[0m`; // D-03: aggregate token, orange 208
  } catch {
    return ''; // D-01: fail-silent on any error
  }
}

// Process start-time in clock ticks since boot, read from /proc/<pid>/stat field 22.
// Stable per-process within a boot (immune to PID reuse). Returns null on
// non-Linux / unreadable.
function getProcessStartTicks(pid) {
  try {
    const stat = fs.readFileSync(`/proc/${pid}/stat`, 'utf8');
    // "comm" field can contain spaces/parens; canonical parse is split after last ')'
    const after = stat.substring(stat.lastIndexOf(')') + 2);
    return after.split(' ')[19] || null; // starttime = field 22 (1-indexed) = index 19 after comm
  } catch { return null; }
}

// CC wraps statusLine.command in a shell because the command string contains $HOME,
// so process.ppid is an ephemeral shell whose start-ticks rotate per refresh. Walk
// past shells to the first non-shell ancestor — that's the CC process — and key
// drift snapshots on its start-ticks. Stable for the CC process's life, distinct
// across /resume (which spawns a new CC process). Returns null on non-Linux,
// unreadable /proc, or if every ancestor within MAX_HOPS is a shell (caller falls
// back to session_id-only keying, accepting the stale-snapshot risk).
const SHELL_COMMS = new Set(['sh', 'bash', 'zsh', 'dash', 'fish', 'tcsh', 'ksh']);
function findCCTicks(startPpid) {
  const MAX_HOPS = 5;
  let pid = startPpid;
  for (let i = 0; i < MAX_HOPS && pid > 1; i++) {
    try {
      const stat = fs.readFileSync(`/proc/${pid}/stat`, 'utf8');
      const comm = stat.substring(stat.indexOf('(') + 1, stat.lastIndexOf(')'));
      const after = stat.substring(stat.lastIndexOf(')') + 2).split(' ');
      if (!SHELL_COMMS.has(comm)) {
        return after[19] || null; // starttime = field 22
      }
      pid = parseInt(after[1]); // ppid
    } catch { return null; }
  }
  return null;
}

// Top-level settings.json keys whose mutations invalidate the CC session.
// Everything else (effortLevel, model, outputStyle, theme, permissions,
// statusLine, cleanupPeriodDays, skipDangerousModePermissionPrompt) is
// session-safe and must stay out of the drift hash — otherwise /effort,
// /model, permission-grant writes all trip the warning every 60s and train
// users to ignore the signal. `agents/` drift is a separate `agents_mtime`
// path; `env` may be absent from live settings (handled by projection).
const SETTINGS_WARN_KEYS = ['hooks', 'enabledPlugins', 'extraKnownMarketplaces', 'env'];

// Recursively sort object keys so JSON.stringify produces byte-stable output
// regardless of which CC writer last serialized the file. Arrays preserve
// order — `.hooks[event][*]` sequence is semantic.
function canonicalize(value) {
  if (value === null || typeof value !== 'object') return value;
  if (Array.isArray(value)) return value.map(canonicalize);
  const out = {};
  for (const key of Object.keys(value).sort()) {
    out[key] = canonicalize(value[key]);
  }
  return out;
}

// SHA-256 over the canonicalized WARN-set projection of settings.json. Used
// as the drift snapshot's settings signal. Missing keys are simply omitted
// from the projection (not null-substituted) so a file with no `env` key
// produces the same hash whether or not the writer ever touched `env`.
// Unreadable/unparseable settings collapse to '' — consistent-bad state is
// stable, so no false drift on a persistently missing file.
function hashWarnSettings(settingsReal) {
  try {
    const parsed = JSON.parse(fs.readFileSync(settingsReal, 'utf8'));
    const projection = {};
    for (const key of SETTINGS_WARN_KEYS) {
      if (key in parsed) projection[key] = parsed[key];
    }
    return crypto.createHash('sha256').update(JSON.stringify(canonicalize(projection))).digest('hex');
  } catch { return ''; }
}

// Helper: resolve a recursive-readdir Dirent to its parent directory.
//
// LOAD-BEARING ENGINE CONTRACT. `fs.readdirSync(dir, {withFileTypes:true,
// recursive:true})` reports each entry's parent directory ON the Dirent, but the
// property was renamed across Node majors: `dirent.path` (Node 20.1-23,
// deprecated DEP0178) -> `dirent.parentPath` (Node >= 20.12). Node 24 REMOVED
// `dirent.path` outright.
//
// Reading `entry.path` alone with a `join(scanRoot, entry.name)` fallback is NOT
// a safe default. On Node 24 the ternary takes the fallback for EVERY entry, so
// every nested path collapses to `<root>/<basename>`: the walk flattens, statSync
// 404s on nested files (mtime 0 / kind 'unreadable'), and any caller keying on
// path SEGMENTS -- classifyEntry's segment-0 marketplace check -- sees the bare
// filename and classifies everything `novel`. The result is a total drift
// FALSE-NEGATIVE, not a crash: the statusline renders clean and detects nothing.
// This is precisely the failure mode scanRecursive's own D-20 comment predicts.
//
// Observed 2026-08-23: the host's `nvm alias default` moved 22 -> 24 on
// 2026-08-19 18:18 and six probes went red at an UNCHANGED HEAD. Peer precedent
// for the correct idiom predates it by four months -- forgefinder
// `scripts/hub.js` `d.parentPath ?? d.path` (9294e138, 2026-04-23).
// See docs/decisions.md 2026-08-23 row and HP-056.
//
// Order is load-bearing: `parentPath` first (the surviving property), `path`
// second (pre-20.12 engines), scan root last (top-level-only fallback).
function direntParent(entry, root) {
  return entry.parentPath || entry.path || root;
}

// Helper: recursively scan a directory, returning both max mtime AND entry count.
// Count is zero extra I/O — readdirSync({recursive:true}) enumerates everything
// anyway, so counting the returned array is free. Both signals feed checkDrift()'s
// compare — mtime catches new/modified files; count catches deletions that would
// otherwise shrink the recursive max below the snapshot and silently slip past the
// strict `>` comparison. See docs/decisions.md 2026-04-18 drift-bundle row.
//
// INVARIANT: POSIX directory mtime does NOT bump on descendant writes — only on
// direct-child add/remove. A plugin version update writing into
// marketplace/plugin/1.0/hook.json leaves marketplace's own mtime frozen, so any
// shallow scan of plugins/cache misses the drift. This is why the scan must
// recurse even for plugins (where the prior shallow scan was specifically
// broken).
//
// `ignoreBasenames` (optional Set<string>): filter CC-internal bookkeeping files
// that churn without reflecting user-actionable state. Currently used for the
// plugins/cache scan to drop `.orphaned_at` markers — CC writes these during
// session-start orphan sweeps and periodic GC, and because `~/.ccs/shared/plugins/cache`
// is shared across all CCS instances, any sibling session's sweep false-positives
// every running session's drift signal. Filtering affects both mtime and count,
// so an orphan sweep is invisible to checkDrift while real plugin writes are still
// caught. See docs/decisions.md 2026-04-23 orphaned_at filter row.
function scanRecursive(dir, keepPredicate) {
  let maxMtime = 0;
  let count = 0;
  // `maxPath` is the file path whose mtime won the scan — additive forensic
  // signal for the drift-debug breadcrumb (plugins trigger only; see
  // checkDrift() and docs/statusline-wrapper.md § "Debug breadcrumb").
  // Always paired with maxMtime inside the same conditional so the path
  // never desyncs from the mtime it describes. Callers that don't read
  // `.maxPath` are unaffected (agents/gsd consumers).
  let maxPath = '';
  try {
    const entries = fs.readdirSync(dir, { withFileTypes: true, recursive: true });
    for (const entry of entries) {
      // Allowlist inversion (D-04): a single optional `keepPredicate(rel, basename)
      // -> bool` replaces the former two denylist params (ignoreBasenames /
      // ignorePathPattern). The agents/gsd callers pass nothing → undefined →
      // every entry is kept (unchanged behavior). The `plugins` caller passes
      // (rel,b) => classifyEntryFn(rel,b) === 'content', so only content-
      // classified entries advance the drift mtime/count (D-03).
      //
      // D-20 (LOAD-BEARING): keepPredicate MUST receive a CACHE-ROOT-RELATIVE,
      // forward-slash-normalized path — NOT the absolute `full`. classifyEntry
      // checks segment 0 against marketplaceTopLevel; feeding the absolute path
      // makes segment 0 = `home`/`.ccs` → marketplaceTopLevel never matches →
      // every entry classifies `novel` → `=== 'content'` never true → the
      // `plugins` trigger silently never fires (total drift false-negative).
      // This mirrors enumerateNovelPatterns' rel-normalization at :911-912.
      if (keepPredicate) {
        const full = path.join(direntParent(entry, dir), entry.name);
        const rel = path.relative(dir, full).split(path.sep).join('/');
        if (!keepPredicate(rel, entry.name)) continue;
      }
      count++;
      // Skip directory mtimes: POSIX bumps a dir's mtime on any direct-child
      // add/remove, which leaks through the ignoreBasenames filter (creating
      // a filtered-basename file still touches its parent dir). Directories
      // contribute nothing the file-level scan doesn't already capture — a
      // new file carries its own fresh mtime, and deletions are caught by
      // the count branch, not by mtime. Skipping dirs is safe across all
      // three trees (agents/gsd/plugins) — see probe scenarios [2]-[4].
      if (entry.isDirectory && entry.isDirectory()) continue;
      try {
        const full = path.join(direntParent(entry, dir), entry.name);
        const st = fs.statSync(full);
        if (st.mtimeMs > maxMtime) {
          maxMtime = st.mtimeMs;
          maxPath = full;
        }
      } catch { /* skip */ }
    }
  } catch { /* missing dir */ }
  return { maxMtime, count, maxPath };
}

// Shared plugins/cache allowlist module (RAT-04, D-06 + D-14). Consolidates
// the former inline `PLUGIN_CACHE_IGNORE` (bookkeeping basename Set) and
// `PLUGIN_CACHE_PATH_IGNORE` (bookkeeping path-segment RegExp) constants into
// one documented in-code allowlist that is ALSO consumed by the renderer
// (dhx-statusline.js, Plan 03's render-time re-filter) — it cannot stay inline.
// `scripts/lib/` is the established shared-code home (tiers.json `require` at
// :641). Wrapped in the same try/catch-fallback discipline as tiers.json: a
// missing/unparseable module falls back to the historical bookkeeping
// constants so the `plugins` drift trigger keeps filtering — the UI hot path
// stays alive. `PLUGIN_CACHE_ALLOWLIST.bookkeepingBasenames` /
// `.bookkeepingPathPattern` drive `scanRecursive`'s `ignoreBasenames` /
// `ignorePathPattern` filter (the dual-use members; the rest of the allowlist
// — legitContentBasenames/Segments, versionDirPattern, marketplaceTopLevel,
// the isAllowlisted predicate — backs RAT-04 novel-pattern enumeration).
// See docs/decisions.md 2026-04-23 (.orphaned_at), 2026-04-27 (temp_git_*),
// 2026-05-13 (.in_use/<pid>) rows for the filter lineage this consolidates.
let PLUGIN_CACHE_ALLOWLIST = {
  bookkeepingBasenames: new Set(['.orphaned_at']),
  bookkeepingPathPattern: /(^|\/)(temp_git_\d+_[a-z0-9]+|\.in_use)(\/|$)/,
};
// Default predicate when the shared module is unavailable: treat everything as
// novel-candidate-free (return true) so a missing module never produces a
// flood of false `⚠ cc-novel` hits — RAT-04 degrades to "detector inert", not
// "detector noisy". The bookkeeping fallback above still drives the drift
// filter. Replaced by the real predicate on a successful require.
let isAllowlistedPattern = () => true;
// Default classifier when the shared module is unavailable (D-08 / D-23). The
// `plugins` drift trigger's keepPredicate (collectSnapshot, Site 2) tests
// `classifyEntryFn(rel,b) === 'content'`, so a missing/bad module MUST still
// have a working 2-state classifier — otherwise the predicate would crash or
// silence drift entirely. This inline fallback degrades to TODAY'S DENYLIST
// behavior: it returns 'bookkeeping' for the inline bookkeeping constants
// (`.orphaned_at` basename; `temp_git_*` / `.in_use` path segments) and
// 'content' for everything else. It NEVER returns 'novel' (D-08: a missing
// module must never manufacture novel hits — the inverse of the
// `isAllowlistedPattern = () => true` "detector inert, never noisy" posture for
// enumeration) and NEVER throws (D-23 / ASVS V5: same `typeof` input guards as
// the real classifyEntry, so a non-string / null / empty filePath or basename
// returns a string instead of crashing `.test()` / `.has()`). Replaced by the
// real classifyEntry on a successful, complete require (the typeof gate below).
let classifyEntryFn = function (filePath, basename) {
  if (typeof basename === 'string') {
    if (PLUGIN_CACHE_ALLOWLIST.bookkeepingBasenames.has(basename)) return 'bookkeeping';
  }
  if (typeof filePath === 'string') {
    if (PLUGIN_CACHE_ALLOWLIST.bookkeepingPathPattern.test(filePath)) return 'bookkeeping';
  }
  // Everything else is content — denylist-equivalent degradation; the fallback
  // never manufactures a novel hit (D-08).
  return 'content';
};
try {
  const allowlistMod = require('../scripts/lib/plugin-cache-allowlist.js');
  PLUGIN_CACHE_ALLOWLIST = allowlistMod.PLUGIN_CACHE_ALLOWLIST;
  isAllowlistedPattern = allowlistMod.isAllowlisted;
  // D-23 typeof gate: adopt the real classifier ONLY when it is actually a
  // function. A partial / bad module load (export missing or non-function)
  // RETAINS the inline fallback above rather than setting classifyEntryFn =
  // undefined, which would crash the keepPredicate path in collectSnapshot.
  if (typeof allowlistMod.classifyEntry === 'function') {
    classifyEntryFn = allowlistMod.classifyEntry;
  }
} catch (e) {
  // Fall back gracefully if the shared module is missing or unparseable. The
  // inline default above keeps the `plugins` drift filter behaving exactly as
  // the pre-consolidation constants did — drift detection never regresses on
  // a bad module load. RAT-04 enumeration degrades to "no allowlist module"
  // (isAllowlistedPattern returns true → zero novel hits) and is itself
  // try/catch-guarded at its call site. classifyEntryFn keeps the inline
  // denylist-equivalent fallback (D-08 — never 'novel', never throws).
}

// RAT-04 novel-pattern enumeration (D-02 / D-13a / D-14). Walks the
// `plugins/cache` tree once and returns the leaf entries whose path + basename
// match NO member of the shared allowlist — "novel" file classes that appeared
// under `plugins/cache` and warrant operator attention after a CC upgrade.
//
// fs-ONLY (D-12) — no subprocess. Reuses the same
// `fs.readdirSync(dir, {withFileTypes:true, recursive:true})` walk shape as
// `scanRecursive` (deliberately not a hand-rolled recursion). For each
// non-directory entry, the relative path (forward-slash joined, relative to
// `pluginsCacheRoot`) + the leaf basename are tested against
// `isAllowlistedPattern`; an entry that is NOT allowlisted is collected as
// `{ path, basename, first_seen_mtime }` (mtime in ms).
//
// `pluginsCacheRoot` is an optional fixture-root arg (D-11) — defaults to the
// live `plugins/cache` path the `plugins` drift trigger derives
// (`$CLAUDE_CONFIG_DIR/plugins/cache`). The whole walk is wrapped in
// `try { } catch { return []; }` so an unreadable / poisoned `plugins/cache`
// yields no novel signal rather than throwing out of `checkDrift` (T-17-02).
//
// CRITICAL: this is invoked ONLY from `checkDrift`'s `version`-change branch
// (once per CC version transition — Pattern 4 / Pitfall 2). It is NOT called
// from `collectSnapshot` (which runs every refresh — calling it there would
// re-walk the tree ~1Hz and defeat the once-per-cohort contract). It also does
// NOT reuse `collectSnapshot`'s `scanRecursive` result — that call produces
// the snapshot's mtime/count for the `plugins` trigger; enumeration needs
// per-entry path + basename, so it does its own scan inside the version branch.
function enumerateNovelPatterns(pluginsCacheRoot) {
  const root = pluginsCacheRoot || path.join(
    process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude'),
    'plugins', 'cache',
  );
  const novel = [];
  try {
    const entries = fs.readdirSync(root, { withFileTypes: true, recursive: true });
    for (const entry of entries) {
      if (entry.isDirectory && entry.isDirectory()) continue;
      // Engine-portable parent dir (see direntParent above: Node 24 removed
      // `entry.path`; `parentPath` is the surviving property).
      const absParent = direntParent(entry, root);
      const absFull = path.join(absParent, entry.name);
      // Relative-to-cache-root path, forward-slash normalized — the shape the
      // allowlist predicate's per-segment logic expects.
      const rel = path.relative(root, absFull).split(path.sep).join('/');
      if (isAllowlistedPattern(rel, entry.name)) continue;
      let mtime = 0;
      try { mtime = fs.statSync(absFull).mtimeMs; } catch { /* unreadable — keep 0 */ }
      novel.push({ path: rel, basename: entry.name, first_seen_mtime: mtime });
    }
  } catch {
    return []; // unreadable plugins/cache → no novel signal (T-17-02 graceful path)
  }
  return novel;
}

// GSD fork-aware drift suppression roots. Live tree is the install snapshot
// `/gsd:update` rewrites; canonical fork mirror holds the user's local patches
// re-applied by the fork-sync command. See `isGsdDriftFromForkSync()` below
// and docs/statusline-wrapper.md § "Fork-aware suppression (gsd trigger only)".
//
// INVARIANT: both roots MUST track the live gsd install dir name. 2026-06-05
// `@opengsd/gsd-core@1.3.1` renamed `get-shit-done/` -> `gsd-core/` (live) and
// migrated the fork mirror to `gsd-local-patches/gsd-core/` (backup-meta.json
// keys files as `gsd-core/workflows/*`; correction doc §9.11, commit 387179f).
// A stale name makes scanRecursive(missing dir) return gsd_mtime/count=0 — the
// gsd drift trigger then never fires (silent death), exactly the state these
// constants were in 2026-06-04..06-05. Guarded by
// tests/probes/probe-gsd-roots-resolve.sh. See docs/decisions.md 2026-06-05 row.
const GSD_LIVE_ROOT = path.join(os.homedir(), '.claude', 'gsd-core');
const GSD_FORK_ROOT = path.join(os.homedir(), '.claude', 'gsd-local-patches', 'gsd-core');

// Collect current snapshot for all 5 watched paths + version. `settings` is
// hashed over the WARN-set projection rather than mtime'd — see HP-014's
// hot-reload note in the wrapper doc for why /effort, /model, /output-style,
// permission-grant mutations MUST NOT trip drift. All three filesystem trees
// (agents, gsd, plugins) scan recursively via scanRecursive() — plugins was
// shallow pre-2026-04-18, missed nested writes. See docs/decisions.md drift-
// bundle row.
function collectSnapshot(data) {
  const configDir = process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude');

  const agents = scanRecursive(path.join(os.homedir(), '.claude', 'agents'));
  const gsd = scanRecursive(GSD_LIVE_ROOT);
  // Allowlist inversion (D-03 / D-04): count only `content`-classified entries.
  // keepPredicate receives the cache-root-relative normalized `rel` (D-20) that
  // scanRecursive computes per entry. `bookkeeping` (silent) and `novel`
  // (routed to the ⚠ cc-novel detector) entries are excluded from the plugins
  // drift mtime/count. classifyEntryFn is the fallback-aware reference (D-08 /
  // D-23) — the real classifyEntry when the module loads, an inline denylist-
  // equivalent fallback otherwise. agents/gsd pass no predicate (scan all).
  const plugins = scanRecursive(
    path.join(configDir, 'plugins', 'cache'),
    (rel, b) => classifyEntryFn(rel, b) === 'content',
  );

  const snapshot = {
    agents_mtime: agents.maxMtime,
    agents_count: agents.count,
    settings_hash: '',
    gsd_mtime: gsd.maxMtime,
    gsd_count: gsd.count,
    plugins_mtime: plugins.maxMtime,
    plugins_count: plugins.count,
    // `plugins_maxPath` is observer-only: emitted in the breadcrumb when the
    // plugins trigger fires (see checkDrift). Pre-breadcrumb snapshot files on
    // disk lack this key; readers default it via `?? ''` at the JSON.stringify
    // site so old snapshots are forward-compatible (one-round grace, same
    // pattern as the 2026-04-18 *_count fields' schema migration).
    plugins_maxPath: plugins.maxPath,
    version: data.version || '',
    // schema_version (D-07 / D-25) — explicit integer that re-baselines on
    // mismatch. The Phase 18 inversion changed plugins_count's VALUE SEMANTICS
    // (all-minus-denylist -> content-only) on an always-present key, which the
    // existing presence-sniff migration guard cannot see. Injected here in the
    // plain object construction (outside any try/catch) so it ALWAYS serializes.
    // Both writers that serialize `current` (writeBaselineAndReturnClean and the
    // gsdSuppressed rebaseline) get the field for free; the marker-driven
    // rebaseline writer (which serializes the LOADED snapshot) sets it explicitly.
    schema_version: CURRENT_SCHEMA_VERSION,
  };

  // Active settings.json — follow symlinks, hash WARN-set keys only
  try {
    const settingsReal = fs.realpathSync(path.join(configDir, 'settings.json'));
    snapshot.settings_hash = hashWarnSettings(settingsReal);
  } catch { /* missing or unresolvable — hash stays '' */ }

  return snapshot;
}

// Fork-aware suppression filter for the gsd drift trigger. Returns true iff
// every file under `liveRoot` whose mtimeMs > snapshot.gsd_mtime is byte-equal
// to its counterpart under `forkRoot` — meaning the post-snapshot writes are
// the user's own fork-sync re-applying canonicals, not a real upstream change.
//
// Returns false (so the caller fires the gsd trigger as today) on:
//   - canonical fork tree missing or unreadable (no fork system installed)
//   - any newer-than-snapshot live file has NO canonical counterpart
//     (genuine upstream update touching an unforked file)
//   - any fork-tracked file's live bytes differ from canonical bytes
//     (genuine local edit, or upstream touched a fork-tracked file)
//   - any per-file read/stat error (fail-open)
//   - any uncaught throw inside the helper (single try/catch wraps the body)
//
// Returns true (suppress) iff every newer-than-snapshot file has a byte-equal
// canonical OR there are no newer-than-snapshot files at all (vacuously true;
// in production this branch is unreachable because checkDrift() only invokes
// the helper after the gsd mtime branch fired).
//
// Performance: invoked at most once per refresh, only when the gsd trigger
// has fired AND the count branch did NOT fire. Reuses the same recursive
// readdirSync walk shape as scanRecursive() to avoid double-traversal.
//
// liveRoot/forkRoot default to the production paths and are overridable so
// tests/probes/probe-gsd-fork-aware-drift.sh can fixture isolated trees.
function isGsdDriftFromForkSync(snapshot, liveRoot = GSD_LIVE_ROOT, forkRoot = GSD_FORK_ROOT) {
  try {
    // Canonical tree must exist and be readable; otherwise fail-open.
    try {
      const st = fs.statSync(forkRoot);
      if (!st.isDirectory()) return false;
    } catch { return false; }

    const entries = fs.readdirSync(liveRoot, { withFileTypes: true, recursive: true });
    for (const entry of entries) {
      if (entry.isDirectory && entry.isDirectory()) continue;
      const full = path.join(direntParent(entry, liveRoot), entry.name);
      let liveStat;
      try { liveStat = fs.statSync(full); } catch { return false; }
      if (liveStat.mtimeMs <= snapshot.gsd_mtime) continue;

      // Newer-than-snapshot live file — must have a byte-equal canonical.
      const rel = path.relative(liveRoot, full);
      const canonical = path.join(forkRoot, rel);
      let canonicalBytes;
      try { canonicalBytes = fs.readFileSync(canonical); } catch { return false; }
      let liveBytes;
      try { liveBytes = fs.readFileSync(full); } catch { return false; }
      if (!liveBytes.equals(canonicalBytes)) return false;
    }
    return true;
  } catch {
    return false;
  }
}

// Cross-session GSD-drift persistence in whole days: the MAX age across every
// still-diverging file's first-seen timestamp in gsd-drift-first-seen.json (ISO
// 8601 values — the same cache the triad's days_unresolved() and the SessionStart
// drift block read). Returns 0 for an empty/invalid cache, unparseable values, or
// any age under a day, so the statusline render gates the (Nd) token on >= 1
// (mirrors the triad's N >= 1 gate). Pure + exported for probe coverage
// (probe-drift-detection.js scenario [18]). Drift-duration-render todo (2026-06-25);
// backs Problem 2 in reports/2026-05-18-canonical-mirror-drift-from-unmirrored-edit.md.
function gsdDriftPersistenceDays(firstSeenCache, nowMs = Date.now()) {
  if (!firstSeenCache || typeof firstSeenCache !== 'object') return 0;
  let oldestMs = Infinity;
  for (const iso of Object.values(firstSeenCache)) {
    const t = new Date(iso).getTime();
    if (!Number.isNaN(t) && t < oldestMs) oldestMs = t;
  }
  if (oldestMs === Infinity) return 0;
  const days = Math.floor((nowMs - oldestMs) / 86_400_000);
  return days > 0 ? days : 0;
}

// Sibling to isGsdDriftFromForkSync — when the boolean says "fire", this walks the
// same tree and accumulates the list of newer-than-snapshot files that broke
// byte-equality. Used by checkDrift() to (a) inject diverging-file detail into
// the visible `⚠ restart gsd:<basename>` trigger label and (b) write a forensic
// breadcrumb to ~/.cache/dhx/drift-debug-<session>.log mirroring the plugins
// pattern. Backs Problem 2 in reports/2026-05-18-canonical-mirror-drift-from-
// unmirrored-edit.md.
//
// Returns an array of `{ path, kind }` entries (path relative to liveRoot).
// `kind` values:
//   'mismatch'           — canonical exists but bytes differ from live
//   'no-canonical'       — canonical counterpart missing (genuine upstream addition)
//   'unreadable'         — live or canonical read/stat threw
//   'fork-tree-missing'  — canonical fork root absent; single entry with no path
//
// Never throws — partial list on inner failure, empty list on outer failure.
// Performance: invoked at most once per refresh, only when checkDrift has
// already confirmed gsd drift fired (rare event); cost matches isGsdDriftFromForkSync.
function collectGsdDriftDivergingFiles(snapshot, liveRoot = GSD_LIVE_ROOT, forkRoot = GSD_FORK_ROOT) {
  const diverging = [];
  try {
    try {
      const st = fs.statSync(forkRoot);
      if (!st.isDirectory()) return [{ kind: 'fork-tree-missing' }];
    } catch { return [{ kind: 'fork-tree-missing' }]; }

    const entries = fs.readdirSync(liveRoot, { withFileTypes: true, recursive: true });
    for (const entry of entries) {
      if (entry.isDirectory && entry.isDirectory()) continue;
      const full = path.join(direntParent(entry, liveRoot), entry.name);
      let liveStat;
      try { liveStat = fs.statSync(full); } catch {
        diverging.push({ path: path.relative(liveRoot, full), kind: 'unreadable' });
        continue;
      }
      if (liveStat.mtimeMs <= snapshot.gsd_mtime) continue;

      const rel = path.relative(liveRoot, full);
      const canonical = path.join(forkRoot, rel);
      let canonicalBytes;
      try { canonicalBytes = fs.readFileSync(canonical); } catch {
        diverging.push({ path: rel, kind: 'no-canonical' });
        continue;
      }
      let liveBytes;
      try { liveBytes = fs.readFileSync(full); } catch {
        diverging.push({ path: rel, kind: 'unreadable' });
        continue;
      }
      if (!liveBytes.equals(canonicalBytes)) {
        diverging.push({ path: rel, kind: 'mismatch' });
      }
    }
  } catch { /* fail-silent — partial list is fine */ }
  return diverging;
}

// Drift detection (D-02 through D-05): snapshot comparison.
// First invocation: snapshots all 5 path mtimes + version into a single cache file.
// Subsequent invocations: compares current state against snapshot, warns on change.
// Age timer uses the snapshot file's own mtime (written ≈ session start).
// Drift-snapshot schema version (D-07 / D-25). Phase 17 baseline is implicitly
// `1`; Phase 18 bumps to `2` because the inversion changed plugins_count's value
// semantics (all-minus-denylist -> content-only). A snapshot whose
// schema_version !== CURRENT_SCHEMA_VERSION re-baselines (the migration guard in
// checkDrift), so no operator with a live session spanning the deploy gets a
// false `⚠ restart plugins` on the first post-deploy refresh.
const CURRENT_SCHEMA_VERSION = 2;

// Atomic write: serialize `dataObj` to a per-pid tmp sibling, then rename onto
// the target. Single source of truth for the `.tmp.<pid>` suffix + the leaked-
// tmp cleanup (IN-03). Before this helper, the six atomic-write sites in
// checkDrift each open-coded the tmp+rename; the three catch blocks that bothered
// to clean up RECONSTRUCTED `target + '.tmp.' + process.pid` (one even via a
// divergent path.join) because the try-scoped const was out of scope, and the
// other three leaked the tmp on a post-write renameSync failure. Computing `tmp`
// once here makes write and unlink reference the same path by construction.
// INVARIANT: every atomic snapshot/cache write in checkDrift routes through this
// helper — do not re-introduce open-coded tmp+rename (probe-writeatomic-leak-cleanup.js).
function writeAtomic(targetPath, dataObj) {
  const tmp = targetPath + '.tmp.' + process.pid;
  try {
    fs.writeFileSync(tmp, JSON.stringify(dataObj));
    fs.renameSync(tmp, targetPath);
  } catch (e) {
    // renameSync may have thrown after a successful write — unlink the leaked tmp.
    try { fs.unlinkSync(tmp); } catch { /* may not exist */ }
    throw e; // preserve each caller's existing skip-on-failure handling
  }
}

// --- Drift-debug breadcrumb: bounded writer + prefix-keyed retention ---------
//
// The 2026-05-13 row introduced this breadcrumb on the premise that the drift-
// detected branch "fires rarely", leaving the log "naturally sparse". That
// premise was wrong about the MECHANISM, not merely the magnitude: the drift
// path deliberately never re-baselines the snapshot (writeAtomic(snapshotFile,…)
// runs only at first baseline, on the /restart-plugins marker, and on the
// gsdSuppressed zero-trigger path), because the ⚠ warning must persist on screen
// until the operator acts. So a drift is a STICKY STATE, and the writer sat
// inside a branch that stays true on every 60-second refresh for as long as the
// drift lasts. Measured 2026-09-17 on the largest surviving log: 18,206 lines
// over 6.6 days carrying 11 distinct payloads, 8,651 of 8,680 gsd fires exactly
// 60s apart, 206.6 MB. See docs/decisions.md 2026-09-17 row.
//
// Three bounds, in the order they apply per fire:
//   1. DEDUPE — skip the write when the payload (every key except `ts`) equals
//      the previous line's. Payloads occupy CONTIGUOUS runs (measured: 5 runs
//      for gsd, 6 for plugins), so comparing against the last line alone
//      collapsed the 18,206-line corpus to 11. Fail-OPEN by construction: any
//      read failure, or a line longer than the tail window, writes the line.
//      Suppressing a genuine change is the only unacceptable error here.
//   2. ROTATE — at DRIFT_DEBUG_MAX_BYTES, rename to `.log.1` (one generation).
//      Never truncate a line. docs/decisions.md 2026-09-03 records a per-line
//      cap on a sibling dhx breadcrumb silently truncating 289 of 614 rows and
//      removing the LONGEST entries — exactly the population forensics needs.
//      Same shape as dhx/dhx-read-dedup.sh's STATS_MAX_BYTES → `.1` rotation.
//   3. SWEEP — delete logs older than DRIFT_DEBUG_RETENTION_DAYS.
//
// WHY A DEDICATED SWEEPER RATHER THAN WIDENING sweepSpoolDir: that helper is
// only ever pointed at three SUBdirectories (cache-events, quota-snapshots,
// cache-telemetry) via SPOOL_SWEEP_DIRS, and each of those rows declares a
// pattern for its own directory's contents. Breadcrumbs sit at the cache BASE,
// which no row names, so adding a fourth row is the only way to reach them and
// that row would need its own predicate regardless. (Until 2026-09-18 the helper
// also carried a single shared `.jsonl` test, which is the form this paragraph
// originally argued against; the table replaced it, but the base/subdirectory
// argument below is untouched by that and is the load-bearing half.)
// Neither of the obvious widenings is safe: measured 2026-09-17, the
// base holds 3,342 `partial-read-detect-*.jsonl` from an unrelated hook plus
// statusline-errors.jsonl / read-dedup-stats.jsonl / gemini-review-usage.jsonl,
// and 17 non-breadcrumb `.log` files (gsd-install-*.log, source-write-flag.log,
// gsd-130-watch.log, cd-compound-read-allow.log). An extension predicate aimed
// at the base unlinks those. This predicate is keyed on the `drift-debug-`
// PREFIX and an exact `.log`/`.log.1` suffix, so it can never reach them.
//
// WHY NOT TELEMETRY_RETENTION_DAYS: that constant is 400 (raised from 30 on
// 2026-09-16 because the spools became the quota instrument). The oldest
// breadcrumb is ~100 days old, so reusing it would delete nothing — measurement,
// not preference, forces a separate window.
const DRIFT_DEBUG_RETENTION_DAYS = (() => {
  const raw = parseInt(process.env.DHX_DRIFT_DEBUG_RETENTION_DAYS, 10);
  return Number.isFinite(raw) && raw > 0 ? raw : 60;
})();
// 5 MiB matches dhx/dhx-read-dedup.sh's STATS_MAX_BYTES. Under dedupe the worst
// observed session would write ~264 KB, so this is ~20x headroom before rotation.
const DRIFT_DEBUG_MAX_BYTES = (() => {
  const raw = parseInt(process.env.DHX_DRIFT_DEBUG_MAX_BYTES, 10);
  return Number.isFinite(raw) && raw > 0 ? raw : 5242880;
})();
// Tail window for the dedupe read: 10x the largest line observed (24,647 B).
// A line longer than this reads as "no previous payload" and is written.
const DRIFT_DEBUG_TAIL_BYTES = 262144;

// Strip the leading `{"ts":"<iso>",` so two lines compare on payload alone.
// Returns the line unchanged when it carries no ts prefix (hand-edited or a
// future schema) — still a valid comparison basis, never a crash.
function driftDebugPayload(line) {
  return line.replace(/^\{"ts":"[^"]*",/, '{');
}

// Payload of the file's last COMPLETE line, or null when there isn't one.
// Reads at most DRIFT_DEBUG_TAIL_BYTES from the end. Byte-slicing is safe
// against multi-byte UTF-8 because only the text AFTER the final newline is
// used and 0x0A cannot occur inside a multi-byte sequence — any partial
// character at the window's head is discarded with the rest of that line.
function driftDebugLastPayload(file) {
  let fd;
  try {
    const size = fs.statSync(file).size;
    if (!size) return null;
    const win = Math.min(size, DRIFT_DEBUG_TAIL_BYTES);
    const buf = Buffer.alloc(win);
    fd = fs.openSync(file, 'r');
    fs.readSync(fd, buf, 0, win, size - win);
    let text = buf.toString('utf8');
    if (text.endsWith('\n')) text = text.slice(0, -1);
    const nl = text.lastIndexOf('\n');
    if (nl >= 0) return driftDebugPayload(text.slice(nl + 1));
    // No newline in the window: only trustworthy when the window IS the file.
    return win === size ? driftDebugPayload(text) : null;
  } catch {
    return null;   // fail-open — an unreadable tail must never suppress a write
  } finally {
    if (fd !== undefined) { try { fs.closeSync(fd); } catch { /* nothing */ } }
  }
}

// The single breadcrumb emit path for BOTH triggers. `row` must NOT carry `ts`
// — this adds it, so the on-disk line's non-ts remainder is byte-identical to
// the string dedupe compares. Returns 'written' | 'duplicate' | 'skipped'
// (exported and returned for the probe; no caller branches on it).
// Never throws: drift detection takes priority over the breadcrumb.
function writeDriftDebugBreadcrumb(cacheDir, sessionId, row) {
  try {
    // Basename-escape threat model, unchanged from the 2026-05-13 writer and
    // mirroring dhx-restart-plugins-stop.sh:43-48.
    if (!sessionId || /[/\\]|\.\./.test(sessionId)) return 'skipped';
    // The ts-free form driftDebugPayload() yields for an on-disk line.
    const payload = JSON.stringify(row);
    const file = path.join(cacheDir, `drift-debug-${sessionId}.log`);
    fs.mkdirSync(cacheDir, { recursive: true });
    if (driftDebugLastPayload(file) === payload) return 'duplicate';
    const line = `{"ts":"${new Date().toISOString()}",${payload.slice(1)}\n`;
    try {
      // Rotate PRE-EMPTIVELY: when this line would carry the file past the
      // ceiling, not merely when the file is already past it. A bare
      // `size >= max` lets a file sitting just under the ceiling exceed it by
      // one whole line — ~25 KB for a typical gsd payload and unbounded for a
      // pathological one — so it bounds the file only to `max + one line`.
      // Buffer.byteLength, not String.length: a diverging path may be
      // non-ASCII. The one case this cannot bound is a SINGLE line larger than
      // the ceiling on an empty file: it is written whole, deliberately,
      // because truncating a line is refused (see the block comment above —
      // truncation is what cost a sibling breadcrumb 289 of 614 rows).
      const size = fs.statSync(file).size;
      if (size > 0 && size + Buffer.byteLength(line) > DRIFT_DEBUG_MAX_BYTES) {
        fs.renameSync(file, file + '.1');   // one generation; never truncate a line
      }
    } catch { /* absent file — nothing to rotate */ }
    fs.appendFileSync(file, line);
    return 'written';
  } catch {
    return 'skipped';   // breadcrumb failure must not affect drift detection
  }
}

// Per-run deletion cap. Introducing retention to a store that has NEVER been
// swept makes the FIRST run delete the entire historical backlog at once — the
// steady-state rate (a handful of files a day aging past the window) is nothing
// like the first-run rate (everything ever accumulated). Measured cost of
// learning this on 2026-09-17: a first sweep removed 348 files / 1.90 GiB
// roughly one second after the writer was saved, because this file is
// symlinked from ~/.claude/hooks and the live statusline re-reads it every 60s
// — editing it IS a fleet-wide deploy. The cap converts that cliff into a drain
// the operator can see and stop: at 25/day the same backlog would have taken
// two weeks to clear. It costs nothing in steady state, where a day's
// out-of-window set is far below the cap.
const DRIFT_DEBUG_SWEEP_MAX_PER_RUN = (() => {
  const raw = parseInt(process.env.DHX_DRIFT_DEBUG_SWEEP_MAX_PER_RUN, 10);
  return Number.isFinite(raw) && raw > 0 ? raw : 25;
})();

// Archive root for the breadcrumb sweep. Retention here is COMPACTION, not
// deletion, and that is a correctness property rather than a nicety. The
// operator's condition on the 2026-09-17 retention decision was "archive first";
// a one-time hand archive satisfies that ONCE and then silently stops — every log
// written afterwards would be deleted unarchived on a 60-day timer at 25/day,
// which is quieter than the 0.96s accident it replaced and therefore worse.
// Measured 2026-09-17: these compress ~14x (334 MB -> 23 MB), so keeping
// everything costs ~13 MB/year against ~190 MB/year kept live. There is no
// version of this where deleting is the cheaper answer.
const DRIFT_DEBUG_ARCHIVE_DIR = process.env.DHX_DRIFT_DEBUG_ARCHIVE_DIR
  || path.join(os.homedir(), '.local', 'share', 'dhx', 'drift-debug-archive');

// Gzip one breadcrumb into <archiveRoot>/<YYYY-MM-DD>/, READ IT BACK, and prove it
// decompresses to the source bytes before recording its sha256. Returns true only
// when that proof holds; the caller unlinks on true and on nothing else.
//
// The read-back is the whole point of this function. "Archived" asserted by a
// successful write is a claim about a syscall; "archived" asserted by a round-trip
// is a claim about the bytes, and only the second one licenses an unlink. This is
// the same distinction that cost this repo four hollow guard assertions on
// 2026-09-17 (tests/probes/README.md § "A guard has two layers") — a positive
// result from the instrument is not a result about the subject.
//
// Fails CLOSED by construction: every failure path returns false, so an
// unarchivable file is retained rather than deleted. Retaining too long is a disk
// cost; deleting unarchived is unrecoverable, and this directory's contents are
// deliberate forensic artifacts.
function archiveDriftDebugLog(srcPath, archiveRoot = DRIFT_DEBUG_ARCHIVE_DIR, nowMs = Date.now()) {
  try {
    const zlib = require('zlib');   // lazy: this runs at most once a day per machine
    const raw = fs.readFileSync(srcPath);
    const want = crypto.createHash('sha256').update(raw).digest('hex');
    const day = new Date(nowMs).toISOString().slice(0, 10);
    const dir = path.join(archiveRoot, day);
    fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
    const name = path.basename(srcPath);
    const dest = path.join(dir, name + '.gz');
    const tmp = dest + '.tmp.' + process.pid;
    try {
      fs.writeFileSync(tmp, zlib.gzipSync(raw), { mode: 0o600 });
      fs.renameSync(tmp, dest);
    } catch (e) {
      try { fs.unlinkSync(tmp); } catch { /* may not exist */ }
      throw e;
    }
    const got = crypto.createHash('sha256')
      .update(zlib.gunzipSync(fs.readFileSync(dest))).digest('hex');
    if (got !== want) return false;   // wrote something, but not the source bytes
    // Manifest records the PRE-compression digest, so `gunzip -c x.gz | sha256sum`
    // verifies it directly and the archive is checkable without this code.
    fs.appendFileSync(path.join(dir, 'SHA256SUMS'), `${want}  ${name}\n`, { mode: 0o600 });
    return true;
  } catch {
    return false;
  }
}

// Retention for the breadcrumbs. Keyed on the `drift-debug-` PREFIX plus an
// exact `.log` / `.log.1` suffix — see the block comment above for why a bare
// extension predicate is unsafe at this directory. Returns the unlink count.
// Deletes oldest-first and stops at `cap`, so a backlog drains deterministically
// from the end the operator cares least about rather than in readdir order.
// INVARIANT: this predicate must never match drift-debug-sweep.stamp (the daily
// gate below, which lives in the same directory and shares the prefix). The
// suffix test is what holds that; probe-drift-detection.js asserts the stamp
// survives a sweep that deletes every log beside it.
function sweepDriftDebugLogs(dir, cutoffMs, cap = DRIFT_DEBUG_SWEEP_MAX_PER_RUN,
                             archiveRoot = DRIFT_DEBUG_ARCHIVE_DIR) {
  let names;
  try { names = fs.readdirSync(dir); } catch { return 0; }
  const due = [];
  for (const n of names) {
    if (!n.startsWith('drift-debug-')) continue;
    if (!/\.log(\.1)?$/.test(n)) continue;
    const p = path.join(dir, n);
    try {
      const m = fs.statSync(p).mtimeMs;
      if (m < cutoffMs) due.push({ p, m });
    } catch { /* vanished under us — nothing to do */ }
  }
  due.sort((a, b) => a.m - b.m);   // oldest first
  let removed = 0;
  for (const d of due) {
    if (removed >= cap) break;
    // INVARIANT: no unlink without a VERIFIED archive. archiveDriftDebugLog()
    // returns true only after reading its own output back and proving it equals
    // the source, so `continue` here retains a file we could not compact.
    // probe-drift-detection.js [19k] asserts this arm by making the archive root
    // unwritable and requiring the source to survive.
    if (!archiveDriftDebugLog(d.p, archiveRoot)) continue;
    try { fs.unlinkSync(d.p); removed++; }
    catch { /* races with a concurrent sweep are fine — the archive already holds it */ }
  }
  return removed;
}

// Daily gate, machine-wide rather than per-session: any session may run the
// sweep, and one run a day across the fleet is strictly less work than one per
// session. The stamp's own mtime is the clock — no parse, no schema. Runs on
// every refresh path (not only when drift fires), because a machine that has
// stopped drifting still holds logs that need to age out.
function maybeSweepDriftDebugLogs(cacheDir, nowMs = Date.now()) {
  const stamp = path.join(cacheDir, 'drift-debug-sweep.stamp');
  try {
    const st = fs.statSync(stamp);
    if (nowMs - st.mtimeMs < 86400_000) return -1;   // -1 = not due
  } catch { /* no stamp yet — first sweep on this machine */ }
  try {
    fs.mkdirSync(cacheDir, { recursive: true });
    fs.writeFileSync(stamp, '');   // claim the day BEFORE sweeping, so a throw
                                   // mid-sweep cannot re-run it every refresh
  } catch { return -1; }
  return sweepDriftDebugLogs(cacheDir, nowMs - DRIFT_DEBUG_RETENTION_DAYS * 86400_000);
}

function checkDrift(data) {
  return new Promise((resolve) => {
    if (!data.session_id) return resolve('');

    const cacheDir = path.join(os.homedir(), '.cache', 'dhx');

    // Breadcrumb retention. Deliberately OUTSIDE the drift-detected branch and
    // not on the telemetry sweep's gate: that one is reached only from
    // recordCacheTelemetry, which returns early unless a transcript cache event
    // advanced, so a session that merely drifts would never prune. Self-gated
    // to once a day machine-wide; -1 when not due.
    maybeSweepDriftDebugLogs(cacheDir);

    // Key by (session_id, CC's process start-ticks) so /resume into a new CC
    // process gets a fresh snapshot — eliminates the "stale snapshot from previous
    // process life" failure mode without depending on SessionStart hook firing.
    // Walks past the ephemeral shell CC inserts around statusLine.command (because
    // $HOME forces shell expansion); plain process.ppid would rotate per refresh
    // and reproduce the ~1k-file thrash that motivated this fix. Non-Linux fallback
    // (null ticks) collapses to legacy session-id-only keying.
    const ccTicks = findCCTicks(process.ppid);
    const suffix = ccTicks ? `-p${ccTicks}` : '';
    const snapshotFile = path.join(cacheDir, `drift-snapshot-${data.session_id}${suffix}.json`);

    // Collect current state
    const current = collectSnapshot(data);

    const writeBaselineAndReturnClean = () => {
      try {
        writeAtomic(snapshotFile, current);
      } catch {
        // write failed — skip drift this invocation. writeAtomic already
        // unlinked any leaked tmp before re-throwing (WR-03 / IN-03).
      }
      return resolve('');
    };

    // Try to read existing snapshot
    let snapshot;
    try {
      snapshot = JSON.parse(fs.readFileSync(snapshotFile, 'utf8'));
    } catch {
      // First invocation for this session — write snapshot, return clean
      return writeBaselineAndReturnClean();
    }

    // Schema migration: pre-hash snapshots lack `settings_hash`; pre-count
    // snapshots (2026-04-18 drift bundle) lack `agents_count`. Either absence
    // re-baselines as a first-invocation so mixed-format fields never compare.
    // Unified guard = one round of grace per upgrade, not two.
    //
    // D-07 / D-25 schema_version clause: a pre-Phase-18 snapshot has
    // schema_version === undefined !== CURRENT_SCHEMA_VERSION, so it re-baselines
    // clean. This catches the plugins_count VALUE-SEMANTICS change (all-minus-
    // denylist -> content-only) that a presence-sniff cannot see (the key was
    // always present). This guard PRECEDES the marker-rebaseline block below
    // (D-25 ordering invariant) — short-circuiting here means a pre-Phase-18
    // snapshot re-baselines even when a /restart-plugins marker is present,
    // rather than the marker writer preserving its stale schema.
    if (!('settings_hash' in snapshot) || !('agents_count' in snapshot) ||
        snapshot.schema_version !== CURRENT_SCHEMA_VERSION) {
      return writeBaselineAndReturnClean();
    }

    // Marker-driven rebaseline: when the user runs `/restart-plugins` (or
    // `/reload-plugins`), `dhx/dhx-restart-plugins-marker.sh` writes a
    // `plugins-rebaseline-${session_id}.marker` in this same cacheDir.
    // CC's in-process plugin reload runs against the same PID+ccTicks, so
    // the snapshot file persists and CC's plugin-cache writes look like
    // drift on the next refresh. Surgical fix: rewrite ONLY the plugins
    // fields (mtime + count) on the loaded snapshot to current values, then
    // delete the marker (single-shot semantics). Other triggers (agents,
    // settings, gsd, version) flow through unchanged.
    const markerFile = path.join(cacheDir, `plugins-rebaseline-${data.session_id}.marker`);
    try {
      fs.statSync(markerFile);  // throws ENOENT if absent
      snapshot.plugins_mtime = current.plugins_mtime;
      snapshot.plugins_count = current.plugins_count;
      // D-25: keep schema_version current on this in-place rewrite. This writer
      // serializes the LOADED snapshot (not `current`), so without this line a
      // marker-rebaselined snapshot would lack the field. Placed OUTSIDE the
      // inner try/catch (alongside the plugins-fields rewrite above) so it
      // always assigns before serialization. Only reachable for an already-
      // current snapshot — a pre-Phase-18 one re-baselined via the guard above.
      snapshot.schema_version = current.schema_version;
      try {
        writeAtomic(snapshotFile, snapshot);
      } catch {
        // best-effort persistence; in-memory snapshot still rebaselined.
        // writeAtomic already unlinked any leaked tmp before re-throwing (WR-03 / IN-03).
      }
      try { fs.unlinkSync(markerFile); } catch { /* concurrent refresh consumed it first; harmless */ }
    } catch { /* marker absent or unreadable — no-op, normal drift compare follows */ }

    // Compare: collect which paths drifted (short labels match snapshot keys).
    // Exposing triggers enables tuning — without this, every false positive
    // looks identical and there's no way to diagnose which signal is noisy.
    // Each tree fires on mtime INCREASE or count DECREASE — the count branch
    // catches deletion-only updates that leave a smaller max mtime than the
    // snapshot (strict `>` alone would miss them).
    const triggers = [];
    if (current.agents_mtime > snapshot.agents_mtime ||
        current.agents_count < snapshot.agents_count) triggers.push('agents');
    if (current.settings_hash !== snapshot.settings_hash) triggers.push('settings');

    // gsd branch — split mtime and count so the count branch is non-suppressible.
    // A deletion cannot be validated by byte-equal, so the helper is only invoked
    // when the mtime branch fired alone. See `isGsdDriftFromForkSync` above and
    // docs/statusline-wrapper.md § "Fork-aware suppression (gsd trigger only)".
    const gsdMtimeFired = current.gsd_mtime > snapshot.gsd_mtime;
    const gsdCountFired = current.gsd_count < snapshot.gsd_count;
    let gsdSuppressed = false;
    if (gsdMtimeFired || gsdCountFired) {
      if (gsdMtimeFired && !gsdCountFired) {
        gsdSuppressed = isGsdDriftFromForkSync(snapshot);
      }
      if (!gsdSuppressed) triggers.push('gsd');
    }

    if (current.plugins_mtime > snapshot.plugins_mtime ||
        current.plugins_count < snapshot.plugins_count) {
      triggers.push('plugins');
      // Forensic breadcrumb — plugins trigger only (YAGNI: not extended to
      // other triggers). The signal is `max_path`: which file's mtime won the
      // scan (the data point that took ~20 minutes to recover in the
      // 2026-05-13 .in_use/<pid> forensics). See docs/statusline-wrapper.md
      // § "Debug breadcrumb" and docs/decisions.md 2026-05-13 row for the
      // filter-extension lineage (.orphaned_at → temp_git_* → .in_use/<pid>)
      // that motivated this.
      //
      // This branch is entered on EVERY refresh for as long as the drift
      // persists — the drift path does not re-baseline, by design. Sparsity is
      // therefore a property of the WRITER, not of this call site:
      // writeDriftDebugBreadcrumb dedupes against the previous line and bounds
      // the file. Session-id sanitization and the silent-on-failure discipline
      // live there too. Do not re-open-code an appendFileSync here.
      writeDriftDebugBreadcrumb(cacheDir, data.session_id, {
        trigger: 'plugins',
        max_path: current.plugins_maxPath ?? '',
        current_mtime: current.plugins_mtime,
        snapshot_mtime: snapshot.plugins_mtime,
        current_count: current.plugins_count,
        snapshot_count: snapshot.plugins_count,
      });
    }
    if (current.version !== snapshot.version) {
      triggers.push('version');
      // RAT-04 (D-02 / D-13a) — post-CC-upgrade novel-pattern enumeration.
      // Gated on the version-change branch so it runs exactly once per CC
      // version transition (Pattern 4 / Pitfall 2): the snapshot rebaselines
      // on this same drift-detected refresh, so the next refresh's
      // `current.version === snapshot.version` and enumeration does not
      // re-fire. Writes the novel hits to ~/.cache/dhx/cc-novel-patterns.json
      // via the atomic temp+rename pattern (the gsd-drift-first-seen.json
      // writer precedent). The whole side-effect is try/catch-wrapped — a
      // cache or walk failure must never affect drift detection (T-17-02);
      // same discipline as the breadcrumb writer above.
      try {
        const novelPatterns = enumerateNovelPatterns();
        const ccNovelCache = {
          detected_at: new Date().toISOString(),
          cc_version: current.version,
          novel_patterns: novelPatterns,
        };
        fs.mkdirSync(cacheDir, { recursive: true });
        const ccNovelFile = path.join(cacheDir, 'cc-novel-patterns.json');
        writeAtomic(ccNovelFile, ccNovelCache);
      } catch {
        // cache failure must not affect drift detection. writeAtomic already
        // unlinked any leaked tmp before re-throwing (WR-03 / IN-03) — passing
        // the real ccNovelFile var eliminates the prior path.join reconstruction.
      }
    }

    // GSD-specific first-seen cache clearance (Phase 16, D-22 — HP-031).
    // The cross-session cache ~/.cache/dhx/gsd-drift-first-seen.json is keyed on
    // GSD-trigger state, NOT the global trigger count. When the gsd trigger is
    // absent from the union, GSD drift has resolved — atomically truncate the
    // cache to {}. This MUST run before the `triggers.length === 0` early-return
    // so it fires both when no triggers exist at all AND when only non-gsd
    // triggers (agents/plugins/version) are present. Replaces the prior
    // global-union-keyed clearance shape (per D-22).
    if (!triggers.includes('gsd')) {
      try {
        const cacheFile = path.join(cacheDir, 'gsd-drift-first-seen.json');
        if (fs.existsSync(cacheFile)) {
          writeAtomic(cacheFile, {});
        }
      } catch { /* cleanup failure non-fatal */ }
    }

    if (triggers.length === 0) {
      // Re-baseline if a suppression occurred so we don't repeat the byte-compare
      // every refresh. Without this, the post-fork-sync newer-than-snapshot files
      // keep firing the gsd mtime branch (and the byte-compare) on every refresh
      // until some other trigger forces a baseline write. (No effect when no
      // triggers were ever raised — the snapshot already matches current.)
      if (gsdSuppressed) {
        try {
          writeAtomic(snapshotFile, current);
        } catch { /* best-effort; suppression still holds for this refresh */ }
      }
      return resolve('');
    }

    // Drift detected. The old session-age token (time since the snapshot mtime)
    // was dropped 2026-06-25: it re-baselined every session and ACTIVELY under-
    // stated how long a drift had persisted — the exact blind spot behind the
    // 2026-05-12 6-day mask. The visible segment now carries the cross-session
    // persistence (Nd) from gsd-drift-first-seen.json instead (gsdPersistDays,
    // computed below). See docs/decisions.md 2026-06-25 row + the drift-duration-
    // render todo.

    // Gsd-trigger detail injection (Problem 2 in reports/2026-05-18-canonical-
    // mirror-drift-from-unmirrored-edit.md). Only meaningful when the gsd mtime
    // branch fired alone — count branch is a deletion, no diverging-file list
    // applies. Render `gsd:execute-phase.md` for single-file drift, `gsd:3files`
    // for multi-file. Empty suffix when no detail is computable (fork-tree-
    // missing or zero-length list).
    let gsdDetail = '';
    let gsdDiverging = null;
    let gsdPersistDays = 0;   // cross-session drift persistence in days; 0 = sub-day or no cache
    if (triggers.includes('gsd') && gsdMtimeFired && !gsdCountFired) {
      gsdDiverging = collectGsdDriftDivergingFiles(snapshot);
      const named = gsdDiverging.filter(d => d.path);
      if (named.length === 1) {
        gsdDetail = `:${path.basename(named[0].path)}`;
      } else if (named.length > 1) {
        gsdDetail = `:${named.length}files`;
      }
    }

    // Forensic breadcrumb — mirrors the plugins-trigger pattern (above). Writes
    // the full diverging-file list to ~/.cache/dhx/drift-debug-<session>.log
    // so the next /dhx:statusline debug session can read it without re-walking
    // the live tree.
    //
    // The list is written WHOLE, deliberately. It averaged 24,647 B/line and
    // was 98.7% of all breadcrumb bytes (measured 2026-09-17), but the cost was
    // repetition, not payload: this branch re-fired every 60s against an
    // unresolved divergence. writeDriftDebugBreadcrumb dedupes that away, after
    // which the full list costs ~3 lines per session. Truncating it instead
    // would drop the largest divergences — the exact population forensics needs
    // — which is the failure docs/decisions.md 2026-09-03 records on a sibling
    // breadcrumb (289 of 614 rows truncated, longest entries first).
    if (gsdDiverging) {
      writeDriftDebugBreadcrumb(cacheDir, data.session_id, {
        trigger: 'gsd',
        diverging: gsdDiverging,
        current_mtime: current.gsd_mtime,
        snapshot_mtime: snapshot.gsd_mtime,
      });

      // Cross-session first-seen cache writer (Phase 16, D-16/D-17/D-22/D-25 —
      // HP-031). gsdDiverging is the AUTHORITATIVE drift state: build the new
      // cache object purely from the current diverging set, so any entry that
      // is no longer diverging is dropped by construction (this IS resolution
      // semantics — no separate per-key removal pass needed). Subsequent fires
      // for the same path preserve the original first-seen timestamp; a path
      // not yet cached gets a fresh ISO 8601 stamp. Filter is `d => d.path`
      // (D-25) — covers the path-bearing kinds 'mismatch', 'no-canonical',
      // 'unreadable'; 'fork-tree-missing' carries no path and is excluded
      // naturally. Atomic temp+rename mirrors the snapshot writer precedent.
      try {
        const cacheFile = path.join(cacheDir, 'gsd-drift-first-seen.json');
        let existingCache = {};
        try {
          existingCache = JSON.parse(fs.readFileSync(cacheFile, 'utf8'));
          if (!existingCache || typeof existingCache !== 'object') existingCache = {};
        } catch { existingCache = {}; }   // silent rebuild on parse failure (A1 / HP-015 discipline)

        const now = new Date().toISOString();
        const currentPaths = new Set(gsdDiverging.filter(d => d.path).map(d => d.path));
        const newCache = {};
        for (const p of currentPaths) {
          newCache[p] = existingCache[p] || now;   // preserve first-seen; stamp on first detection
        }

        // newCache is the authoritative preserved-or-fresh first-seen per still-
        // diverging path — the exact input for the visible persistence (Nd) token.
        // Computed before writeAtomic so a write failure still surfaces the age.
        gsdPersistDays = gsdDriftPersistenceDays(newCache);

        fs.mkdirSync(cacheDir, { recursive: true });
        writeAtomic(cacheFile, newCache);
      } catch { /* cache failure must not affect drift detection */ }
    }

    const triggersStr = triggers.map(t => t === 'gsd' ? `gsd${gsdDetail}` : t).join('+');
    // Persistence (Nd) gated on >= 1 day (mirrors the triad's N >= 1 gate): a
    // fresh same-session drift shows no duration; a genuinely persisted one flags
    // its age. gsdPersistDays is 0 for any non-gsd-only / count-branch / sub-day case.
    const driftAge = gsdPersistDays >= 1 ? ` (${gsdPersistDays}d)` : '';
    resolve(`\x1b[38;5;208m⚠ restart ${triggersStr}${driftAge}\x1b[0m`);
  });
}

// --- Shared main-chain tail parse (arc N7, 2026-08-15) -----------------------
//
// ONE bounded tail read feeds three consumers: the cache-TTL countdown, the
// bust/cold classifier, and the telemetry writers (manifest Item C f30 — never
// add an independent second/third transcript scan to this hot path). Replaces
// readCacheAnchor (2026-04-17 → 2026-08-15), whose read-only anchor predicate
// self-inflicted a one-turn lag after cold writes (N5 review f21): the anchor
// now also latches on a substantial cache_creation, sharing constants with
// mods/cold-return-gate/hooks/scan.ts (WINDOW 256KB, CRT_MIN 10000, 60s disorder tolerance).
//
// Record selection (f25/f26): only TERMINAL records classify — group by
// (requestId, message.id), require stop_reason (streaming repeats share one
// message.id with cumulative usage; a stop_reason record carries the max in
// 541,427/541,427 measured groups — D-10). Ancestry: uuid dedup (fork replays),
// isSidechain exclusion (separate API conversation, own prefix), timestamp
// ordering with a corruption flag when file order disagrees >60s (HP-019).
//
// Why not mtime for the anchor: away_summary writes (HP-019) bump JSONL mtime
// without a type=assistant entry — billed calls the countdown must not chase.
// usage-block timestamps come from the same block billing is computed from.
//
// INVARIANT: depends on JSONL transcript schema (HP-019). type=assistant
// entries carry .timestamp, .requestId, top-level .effort, .message.{id,model,
// stop_reason,usage,diagnostics}; subagent entries are flagged isSidechain.
// Probes: tests/probes/probe-cache-age-anchor.js (parse + anchor),
//         tests/probes/probe-cache-event-classifier.js (classification),
//         tests/probes/probe-cache-telemetry-spools.js (writers).
const TAIL_WINDOW = 262144;          // matches DHX_COLD_RETURN_WINDOW default
const ANCHOR_CREATION_MIN = 10000;   // matches cold-return gate CRT_MIN
const DISORDER_TOLERANCE_MS = 60000; // matches cold-return gate's 60s slack

// Backward extension (B2, 2026-09-26) — the WRITER's reach, never the render's.
// Called with no opts the parse is the single TAIL_WINDOW read it always was
// (hot path unchanged, TAIL_WINDOW untouched, so the N6 coupling holds). With
// opts.untilKey it keeps reading earlier TAIL_WINDOW chunks until a terminal
// main-chain record with that key is in reach, the file start is reached, or
// opts.maxBytes is spent. Only recordCacheTelemetry asks, and only on an
// advance whose last recorded call has left the window — measured 87 of 216
// missing-call runs over 2026-08-22..09-26; a full 8 MiB read+parse measured
// 22.6 ms p50 / 42.6 ms max.
// opts.untilTerminals = k (B2 close-gate rounds 1–2): keep reading until k
// distinct terminal main-chain calls are in reach — k = 2 is the newest call's
// predecessor (a writer with no state file whose window holds none); k = n + 1
// is the predecessor of the oldest of n calls already in reach (a catch-up
// whose anchor is past the bound). Pass maxBytes: Infinity to read until the
// count is met or the file starts: CLASSIFYING a call needs its predecessor and
// the compaction markers in between wherever they are (operator ruling
// 2026-09-26: a post-compaction first call is `compact` at any distance), and
// the read still stops at the nearest earlier call. Counted over
// accepted records only (sidechain and <synthetic> are filtered above the
// count, and a key repeated by fork-replay counts once), so a skipped record
// can never stand in for the predecessor. A compact boundary is written after
// the calls it follows, so it is in reach by the time the predecessor is; the
// classifier still requires its timestamp to fall between the two calls.
// A typed prompt: a main-chain user record the engine stamps `origin.kind: "human"`, not meta. That
// covers typed, queued-while-busy and accepted-suggestion prompts and typed slash commands; a tool
// result carries no origin, a task notice is `task-notification`, a peer message `peer` + isMeta.
// Measured 2026-11-10 over the 400 newest transcripts (human 869, task-notification 1,375, peer 63,
// tool results 40,419 with none); the stamp exists since CC 2.1.220.
// INVARIANT: depends on the engine's `origin` stamp on user transcript records (HP-019 schema).
function isHumanPrompt(r) {
  return !!r && r.type === 'user' && r.isSidechain !== true && r.isMeta !== true
    && !!r.origin && typeof r.origin === 'object' && r.origin.kind === 'human';
}

function parseTranscriptTail(transcriptPath, opts) {
  const o = opts || {};
  const untilKey = typeof o.untilKey === 'string' ? o.untilKey : null;
  const untilTerminals = Number.isInteger(o.untilTerminals) && o.untilTerminals > 1 ? o.untilTerminals : 0;
  // opts.untilBucketAtOrBefore = tsMs (close-gate round 3): also keep reading
  // until a terminal call that WROTE the cache (a 1h or 5m bucket) at or before
  // tsMs is in reach — the write that set a predecessor's TTL.
  const untilBucketTs = Number.isFinite(o.untilBucketAtOrBefore) ? o.untilBucketAtOrBefore : null;
  const maxBytes = !(untilKey || untilTerminals || untilBucketTs != null) ? TAIL_WINDOW
    : o.maxBytes === Infinity ? Infinity
    : Number.isFinite(o.maxBytes) ? Math.max(o.maxBytes, TAIL_WINDOW) : TAIL_WINDOW;
  let fd;
  try {
    fd = fs.openSync(transcriptPath, 'r');
    const size = fs.fstatSync(fd).size;
    if (size === 0) return null;

    // Read backwards in TAIL_WINDOW chunks. `carry` is the partial first line
    // of the chunk just read: dropped when the read stops (exactly the old
    // "skip the first split when the window starts mid-record"), completed by
    // the next chunk when it continues.
    let recs = [];                // relevant parsed records, file order
    let end = size;
    let carry = null;
    let keySeen = false;
    const terminalKeys = new Set();   // untilTerminals: distinct accepted terminal calls in reach
    let bucketSeen = false;           // untilBucketAtOrBefore: a bucketed write at or before the ts
    for (;;) {
      const len = Math.min(TAIL_WINDOW, end);
      const start = end - len;
      const buf = Buffer.alloc(len);
      fs.readSync(fd, buf, 0, len, start);
      const whole = carry ? Buffer.concat([buf, carry]) : buf;
      let body = whole;
      carry = null;
      if (start > 0) {
        const nl = whole.indexOf(0x0a);
        carry = nl < 0 ? whole : whole.subarray(0, nl);
        body = nl < 0 ? Buffer.alloc(0) : whole.subarray(nl + 1);
      }
      const chunk = [];
      for (const line of body.toString('utf8').split('\n')) {
        if (!line) continue;
        let r;
        try { r = JSON.parse(line); } catch { continue; }
        if (r.isSidechain === true) continue;
        // A typed prompt bounds the bust latch's turn (N15, 2026-11-10); only its time is kept.
        if (r.type === 'user') { if (isHumanPrompt(r)) chunk.push({ type: 'human', timestamp: r.timestamp }); continue; }
        if (r.type === 'system' && typeof r.subtype === 'string' && r.subtype.includes('compact')) { chunk.push(r); continue; }
        if (r.type !== 'assistant' || !r.message || !r.message.usage) continue;
        // CC-synthesized assistant records (model "<synthetic>", no requestId:
        // interrupts, local errors) are not API calls. Kept, they became rows
        // and — as a predecessor — turned the next real call into
        // EXPECTED_COLD:model (236 of 253 such spool rows, measured 2026-09-26).
        // Zero usage, so the TTL anchor and bucket never used them.
        if (r.message.model === '<synthetic>') continue;
        chunk.push(r);
        if (untilKey && r.message.stop_reason && `${r.requestId || ''}:${r.message.id || ''}` === untilKey) keySeen = true;
        if (untilTerminals && r.message.stop_reason) terminalKeys.add(`${r.requestId || ''}:${r.message.id || ''}`);
        if (untilBucketTs != null && r.message.stop_reason) {
          const cc = r.message.usage.cache_creation;
          const bucketed = cc && ((cc.ephemeral_1h_input_tokens || 0) + (cc.ephemeral_5m_input_tokens || 0)) > 0;
          if (bucketed && Date.parse(r.timestamp || '') <= untilBucketTs) bucketSeen = true;
        }
      }
      recs = chunk.concat(recs);
      end = start;
      if (untilTerminals || untilBucketTs != null) {
        const met = (!untilTerminals || terminalKeys.size >= untilTerminals) && (untilBucketTs == null || bucketSeen);
        if (met || end === 0 || size - end >= maxBytes) break;
        continue;
      }
      if (!untilKey || keySeen || end === 0 || size - end >= maxBytes) break;
    }
    const reachedStart = end === 0;
    const bytesRead = size - end;

    const seenUuids = new Set();
    const groups = new Map();     // key → terminal-group summary (file order of first terminal record)
    const compacts = [];          // every compact-boundary marker in reach
    let compactTsMs = null;       // newest compact-boundary marker in window
    let humanTsMs = null;         // newest typed prompt in reach (isHumanPrompt)
    let maxTs = -Infinity;
    let corrupt = false;

    for (const r of recs) {
      if (r.type === 'human') {
        const t = Date.parse(r.timestamp || '');
        if (Number.isFinite(t) && (humanTsMs == null || t > humanTsMs)) humanTsMs = t;
        continue;
      }
      // /compact writes a system boundary record — expected-cold cause marker.
      if (r.type === 'system') {
        const t = Date.parse(r.timestamp || '');
        if (Number.isFinite(t)) {
          compacts.push(t);
          if (compactTsMs == null || t > compactTsMs) compactTsMs = t;
        }
        continue;
      }
      const m = r.message;
      if (r.uuid) {
        if (seenUuids.has(r.uuid)) continue; // fork-replay double-count
        seenUuids.add(r.uuid);
      }
      const tsMs = Date.parse(r.timestamp || '');
      if (!Number.isFinite(tsMs)) continue;
      const key = `${r.requestId || ''}:${(m.id || '')}`;
      // Terminal record only (stop_reason present); later file-order wins.
      if (!m.stop_reason) continue;
      if (tsMs < maxTs - DISORDER_TOLERANCE_MS) corrupt = true;
      if (tsMs > maxTs) maxTs = tsMs;
      const u = m.usage;
      groups.set(key, {
        key,
        tsMs,
        model: m.model || null,
        effort: typeof r.effort === 'string' ? r.effort : null,
        version: r.version || null,
        read: u.cache_read_input_tokens || 0,
        creation: u.cache_creation_input_tokens || 0,
        input: u.input_tokens || 0,
        e1h: (u.cache_creation && u.cache_creation.ephemeral_1h_input_tokens) || 0,
        e5m: (u.cache_creation && u.cache_creation.ephemeral_5m_input_tokens) || 0,
        output: u.output_tokens || 0,
        stop: m.stop_reason || null,
        diag: (m.diagnostics && m.diagnostics.cache_miss_reason) || null,
      });
    }

    if (groups.size === 0) return null;
    const ordered = [...groups.values()].sort((a, b) => a.tsMs - b.tsMs);
    const newest = ordered[ordered.length - 1];
    const prev = ordered.length > 1 ? ordered[ordered.length - 2] : null;

    // Anchor: newest completion whose usage proves the server touched (read) or
    // rebuilt (substantial creation) the warm prefix — f21 creation-anchoring.
    let anchor = null;
    for (let i = ordered.length - 1; i >= 0; i--) {
      const g = ordered[i];
      if (g.read > 0 || g.creation >= ANCHOR_CREATION_MIN) { anchor = g; break; }
    }

    // TTL bucket from the newest bucketed write (f20): observed beats assumed.
    let ttlSecs = null;
    for (let i = ordered.length - 1; i >= 0; i--) {
      const g = ordered[i];
      if (g.e1h + g.e5m > 0) { ttlSecs = g.e1h >= g.e5m ? 3600 : 300; break; }
    }

    // ttlAt (B2): the bucket of the newest bucketed write at-or-before each
    // call, i.e. the TTL of the cache that call left behind. The expiry cause
    // reads it off the PREDECESSOR — the cache that could have expired.
    let cur = null;
    for (const g of ordered) {
      if (g.e1h + g.e5m > 0) cur = g.e1h >= g.e5m ? 3600 : 300;
      g.ttlAt = cur;
    }

    // Additive (B2): fileOrder = terminal groups by first terminal record in the
    // file — the writer's novelty order, because ts order can put a record
    // appended up to DISORDER_TOLERANCE_MS late BEFORE a recorded one.
    return { newest, prev, anchor, ttlSecs, corrupt, compactTsMs, humanTsMs,
      ordered, fileOrder: [...groups.values()], compacts, reachedStart, bytesRead };
  } catch {
    return null;
  } finally {
    if (fd !== undefined) { try { fs.closeSync(fd); } catch { /* nothing */ } }
  }
}

// --- Cache-event classifier (arc N7; manifest Item C as amended by N5) -------
//
// Diagnostics-first (f4): the server's stored message.diagnostics.cache_miss_reason
// is authoritative (it knows actual cache state); the read/creation ratio
// signatures survive only as an explicitly-labeled fallback for the ~26% blind
// categories and pre-diagnostics records. Planned invalidations classify as
// EXPECTED_COLD:<cause> (f27) and never feed the bust glyph; only
// UNEXPECTED_BUST does. Below the ~30k separability floor the heuristic emits
// UNKNOWN_SMALL, never BUST/COLD from fixed thresholds (f24).
//
// Classes: WARM | UNKNOWN_SMALL | UNKNOWN | EXPECTED_COLD:<cause> | UNEXPECTED_BUST
// Causes:  first | compact | model | effort | cc-upgrade (structural, from the
//          adjacent terminal records), expiry (idle gap > TTL, B2 — see below),
//          or the server's diag type / ratio-bust / ratio-cold on the
//          unexpected path.
const HEUR_SMALL_FLOOR = 30000;      // below: base ≈ whole prefix, no separation
const HEUR_BUST_BASE_MAX = 30000;    // collapsed-read ceiling (~20k fleet-warm base + slack)
const HEUR_BUST_CREATION_MIN = 50000;
const HEUR_COLD_CREATION_MIN = 10000;
const TTL_BUCKET_MIN_S = 300;        // the two cache-write buckets: 5 min …
const TTL_BUCKET_MAX_S = 3600;       // … and 1 h

//
// B2 (2026-09-26) — `first` and `expiry`:
//   first   the session's first RECORDED call. The render path passes a bare
//           tail and keeps the old reading (no predecessor in the window); the
//           writer passes tail.noEarlierRecord = false when its state file shows
//           an earlier recorded call, and then a missing predecessor is never
//           `first` (79 of 83 post-compaction first calls were, CB-5).
//   expiry  EXPECTED_COLD:expiry, heuristic:true — no usable server verdict, no
//           structural cause, the gap since the predecessor exceeds the TTL of
//           the cache the PREDECESSOR left (DHX_CACHE_TTL || prev.ttlAt || 3600),
//           and the read is not warm-shaped. Evaluated before the small-prefix
//           floor: the gap decides, not a size threshold. Measured 2026-09-26:
//           all 73 UNEXPECTED_BUST rows with gap_s > 3900 were heuristic, and
//           on returns > 65 min the server sent no diag (414) or the blind
//           `previous_message_not_found` (640); no observed diag type names a
//           TTL. Diagnostics-first holds inside the TTL only: a NON-blind verdict naming a
//           non-TTL cause is recorded as diagType but, past the TTL, expiry
//           wins (operator ruling 2026-09-26, close-gate round 3 — the cache was
//           gone either way); a verdict whose type matches /ttl|expir/ — none
//           seen yet — maps to this same cause, and is then server-vouched
//           (heuristic:false). gap_s is completion to
//           completion, so it overstates idle by (reply time of the newer call −
//           reply time of the older); rows keep gap_s so a consumer can re-cut.
//   touches the writer's refresh times (HP-106): a fork inside the gap restarts
//           the TTL, so a cold read after one is a bust, not an expiry. gap_s
//           stays main to main; touch_gap_s is the gap the TTL was judged on.
//   prevFromState  the predecessor came from the writer's persisted last event
//           (beyond the backscan bound): a compaction between the two cannot be
//           seen, so no bust is claimed — UNEXPECTED_BUST degrades to UNKNOWN.
function classifyCacheEvent(tail) {
  if (!tail || !tail.newest) return null;
  const ev = classifyCore(tail);
  if (tail.prevFromState && ev.cls === 'UNEXPECTED_BUST') return { ...ev, cls: 'UNKNOWN', cause: null };
  return ev;
}

function classifyCore(tail) {
  const { newest, prev, compactTsMs } = tail;
  const read = newest.read, creation = newest.creation;
  const gapS = prev ? Math.round((newest.tsMs - prev.tsMs) / 1000) : null;
  // The predecessor's TTL bucket is known only if a bucketed write at or before
  // it is in view (env override aside). Unknown (close-gate round 3): every
  // bucket is 300 or 3600 s, so a gap over 3600 s is expired under either and a
  // gap of 300 s or less under neither; in between the bucket decides, and a
  // cold-shaped call there is not claimed as a heuristic bust (UNKNOWN). The
  // writer reads back until the bucket is known, so the spool gets the answer;
  // the render window, which never reads back, stays quiet instead of guessing.
  const ttlKnown = parseInt(process.env.DHX_CACHE_TTL, 10) || (prev && prev.ttlAt) || null;
  const ttl = ttlKnown || TTL_BUCKET_MAX_S;
  // A fork inside the gap kept the cache alive (HP-106): the TTL runs from the
  // newest refresh between these two requests, never from a later or earlier one.
  let touchMs = null;
  if (prev && Array.isArray(tail.touches)) {
    for (const t of tail.touches) {
      if (Number.isFinite(t) && t > prev.tsMs && t < newest.tsMs && (touchMs == null || t > touchMs)) touchMs = t;
    }
  }
  const touchGapS = touchMs == null ? null : Math.round((newest.tsMs - touchMs) / 1000);
  const idleS = touchGapS == null ? gapS : touchGapS;
  const expired = idleS != null && idleS > ttl;
  const ttlAmbiguous = !ttlKnown && idleS != null && idleS > TTL_BUCKET_MIN_S && idleS <= TTL_BUCKET_MAX_S;

  // Structural expected-cold causes, visible from the adjacent records.
  let cause = null;
  if (!prev) cause = tail.noEarlierRecord === false ? null : 'first';
  else if (compactTsMs != null && compactTsMs > prev.tsMs && compactTsMs <= newest.tsMs) cause = 'compact';
  else if (prev.model && newest.model && prev.model !== newest.model) cause = 'model';
  else if (prev.effort && newest.effort && prev.effort !== newest.effort) cause = 'effort';
  else if (prev.version && newest.version && prev.version !== newest.version) cause = 'cc-upgrade';

  const base = { gapS, touchGapS, read, creation, corrupt: !!tail.corrupt };

  // Blind categories (`unavailable` / `previous_message_not_found`, ~26% of
  // sampled verdicts) are the server saying "can't diagnose", NOT a bust
  // verdict — observed live on a fully-warm turn (read 447k, creation <1k,
  // type unavailable). They fall through to the structural causes + ratio
  // heuristic, with the diag type preserved as provenance. This is exactly why
  // the heuristic survives as fallback (f4's blind-category rate).
  const diag = newest.diag;
  const diagBlind = diag && (diag.type === 'unavailable' || diag.type === 'previous_message_not_found');
  if (diag && typeof diag.type === 'string' && !diagBlind) {
    if (diag.type === 'model_changed' && !cause) cause = 'model';
    const missed = Number.isFinite(diag.cache_missed_input_tokens) ? diag.cache_missed_input_tokens : null;
    if (cause) return { ...base, cls: `EXPECTED_COLD:${cause}`, cause, heuristic: false, diagType: diag.type, missed };
    // Past the TTL the cache was gone whatever else changed, so expiry wins over
    // a named non-TTL verdict too (operator ruling 2026-09-26, B2 close-gate
    // round 3; supersedes "a non-TTL verdict wins"): the verdict stays as
    // diagType provenance, and the expiry is ours unless the verdict itself
    // names a TTL. With the bucket unknown and the gap between the buckets,
    // expiry can be neither shown nor ruled out: UNKNOWN, never a bust.
    if (expired) return { ...base, cls: 'EXPECTED_COLD:expiry', cause: 'expiry',
      heuristic: !/ttl|expir/i.test(diag.type), diagType: diag.type, missed };
    if (ttlAmbiguous) return { ...base, cls: 'UNKNOWN', cause: null, heuristic: true, diagType: diag.type, missed };
    return { ...base, cls: 'UNEXPECTED_BUST', cause: diag.type, heuristic: false, diagType: diag.type, missed };
  }
  const diagType = diag && typeof diag.type === 'string' ? diag.type : null;

  // No usable server verdict — a fully-warm turn carries none (diagnosis-
  // engine readout) and blind categories land here too, so a warm-looking
  // geometry is genuinely quiet and anything else falls to the explicitly-
  // labeled ratio heuristic.
  if (cause) return { ...base, cls: `EXPECTED_COLD:${cause}`, cause, heuristic: false, diagType, missed: null };

  const prior = prev ? prev.input + prev.read + prev.creation : null;
  const h = { ...base, heuristic: true, diagType, missed: null };
  const warmShaped = prior != null && read >= prior * 0.8;
  if (expired && !warmShaped) return { ...h, cls: 'EXPECTED_COLD:expiry', cause: 'expiry' };
  if (prior != null && prior < HEUR_SMALL_FLOOR) {
    // Below the separability floor: warm-shaped geometry stays quiet, anything
    // bust/cold-shaped is undecidable — never BUST/COLD from thresholds here.
    if (read >= prior * 0.8) return { ...h, cls: 'WARM', cause: null };
    return { ...h, cls: 'UNKNOWN_SMALL', cause: null };
  }
  if (prior != null && read >= prior * 0.8) return { ...h, cls: 'WARM', cause: null };
  if (ttlAmbiguous) return { ...h, cls: 'UNKNOWN', cause: null };
  if (read === 0 && creation >= HEUR_COLD_CREATION_MIN) return { ...h, cls: 'UNEXPECTED_BUST', cause: 'ratio-cold' };
  if (read > 0 && read <= HEUR_BUST_BASE_MAX && creation >= HEUR_BUST_CREATION_MIN) {
    return { ...h, cls: 'UNEXPECTED_BUST', cause: 'ratio-bust' };
  }
  if (prior == null && read > 0) return { ...h, cls: 'WARM', cause: null };
  return { ...h, cls: 'UNKNOWN', cause: null };
}

// Cache-TTL countdown + bust glyph. Always-on segment: green ≥30m, yellow <30m,
// orange 208 <15m, red EXPIRED. TTL source (f20): DHX_CACHE_TTL env override →
// observed cache-write bucket from the transcript (1h/5m) → 3600 assumed.
//
// TTL-clock invalidation (Item C enhancement, f5): when the stdin's stable
// model ID (data.model.id) or effort level (data.effort.level) differs from the
// ANCHOR turn's, the countdown is lying — the next call rewrites the prefix
// regardless of the clock. Render dim `ttl?` (unknown), never a fake countdown;
// the next completed call re-anchors with matching identity and the clock
// resumes. `/login` with unchanged model remains undetectable — represented as
// nothing rather than faked (N5 review round).
//
// Forks (HP-106): a main-prefix fork refreshes the cache and writes no transcript
// row, so the transcript clock calls a held cache expired. Stdin's `prompt_cache`
// is the engine's own clock and counts forks: it is preferred when it proves a
// refresh newer than the anchor, and rendered `held 51m` once that refresh leads
// the anchor by HELD_MIN_LEAD_S, so a cache only forks are keeping alive never
// reads like one a request refreshed. It is absent until the session's first
// request (a resume), where the transcript clock stands. After a compaction the
// engine still says warm, for the OLD prefix: neither clock speaks for the new
// one until a request lands, so that gap renders `ttl?`.
//
// Bust glyph: red `✸bust[×N][:Nk]`, latched from the first UNEXPECTED_BUST of a turn until the next
// typed prompt (isHumanPrompt; operator, N15 decision 4, 2026-10-22): warm calls, tool results and
// task notices leave it up, so a session that stopped after a bust still shows it. ×N counts the
// turn's busts from two on; N k is the cache tokens those calls wrote. The latch lives in the
// writer's per-session state (recordCacheTelemetry, `turn`), because the 256 KB tail had already
// lost the turn's opening prompt in 62 % of 778 typed turns (measured 2026-11-10) — a tail-only
// latch would drop the glyph exactly at the stops it exists for. No writer state (a writer error,
// no session id): the newest-call reading, as before. The countdown beside it says whether the
// cache is warm NOW; the glyph says the turn paid a bust. EXPECTED_COLD causes stay quiet by design
// (f27). Local session health only — never folded into cross-repo fleet channels.
// Strip a trailing bracketed context-window variant tag from a model id:
// `claude-opus-5[1m]` -> `claude-opus-5`. Non-strings pass through untouched so
// the caller's "both sides present" guard keeps working on undefined.
function baseModelId(id) {
  return typeof id === 'string' ? id.replace(/\[[^\]]*\]$/, '') : id;
}

const NATIVE_TTL_S = { '5m': 300, '1h': 3600 };
const HELD_MIN_LEAD_S = 300;   // shorter leads are forks right behind a turn, not a hold

// Stdin's `prompt_cache` as a refresh time, or null when it proves nothing. The
// engine derives expires_at from its newest request or fork, so taking the TTL off
// recovers that moment. `warm: false` and any malformed field are no evidence.
function nativeCacheClock(data) {
  const pc = data && data.prompt_cache;
  if (!pc || typeof pc !== 'object' || pc.warm !== true) return null;
  const ttlS = NATIVE_TTL_S[pc.ttl];
  if (!ttlS || !Number.isFinite(pc.expires_at)) return null;
  return {
    expiresAt: pc.expires_at,
    touchMs: (pc.expires_at - ttlS) * 1000,
    requests: Number.isFinite(pc.requests) ? pc.requests : null,
  };
}

// `✸bust`, `×N` from two busts on, `:Nk` the cache tokens the busted calls wrote (operator ruling
// 2026-11-10, N15 F4: the quota meter charges writes, and every bust records its own write while the
// server's missed-token figure is absent on heuristic busts).
function bustGlyph(busts, writes) {
  const n = busts > 1 ? `×${busts}` : '';
  const k = Number.isFinite(writes) && writes > 0 ? `:${Math.round(writes / 1000)}k` : '';
  return ` \x1b[31m✸bust${n}${k}\x1b[0m`;
}

// The writer's latch, or null when it is absent or malformed (the render then falls back).
function bustTurnOf(v) {
  if (!v || typeof v !== 'object') return null;
  if (!Number.isInteger(v.busts) || v.busts < 0 || !Number.isFinite(v.writes) || v.writes < 0) return null;
  if (v.lastBustMs != null && !Number.isFinite(v.lastBustMs)) return null;
  if (v.humanMs != null && !Number.isFinite(v.humanMs)) return null;
  return v;
}

// Fold a batch of written rows into the turn's latch. The turn starts at the newest typed prompt the
// render's window holds; a prompt newer than the latch's starts a new turn, unless the latch already
// holds a bust after it (that bust belongs to the new turn). Each bust row adds once: the writer's
// file-order cursor writes every call once, and the latch is saved in the same state write.
function advanceBustTurn(prevTurn, humanMs, rows) {
  let turn = bustTurnOf(prevTurn) || { humanMs: null, busts: 0, writes: 0, lastBustMs: null };
  if (Number.isFinite(humanMs) && (turn.humanMs == null || humanMs > turn.humanMs)) {
    const keep = turn.lastBustMs != null && turn.lastBustMs > humanMs;
    turn = keep ? { ...turn, humanMs } : { humanMs, busts: 0, writes: 0, lastBustMs: null };
  }
  for (const r of rows || []) {
    if (!r || r.class !== 'UNEXPECTED_BUST') continue;
    const ts = Date.parse(r.ts || '');
    if (!Number.isFinite(ts) || (turn.humanMs != null && ts <= turn.humanMs)) continue;
    turn = { ...turn, busts: turn.busts + 1, writes: turn.writes + (Number(r.creation) || 0),
      lastBustMs: turn.lastBustMs == null ? ts : Math.max(turn.lastBustMs, ts) };
  }
  return turn;
}

function getCacheAge(data, tail) {
  return new Promise((resolve) => {
    if (!tail || !tail.anchor) return resolve('');
    const ttl = parseInt(process.env.DHX_CACHE_TTL, 10) || tail.ttlSecs || 3600;

    // Bust glyph (independent of clock validity — a bust already happened). From the writer's
    // per-turn latch when it has one; else today's newest-call reading. A typed prompt newer than
    // the last bust clears it at once, before the writer sees the next call.
    let glyph = '';
    const latch = bustTurnOf(tail.bustTurn);
    const human = Number.isFinite(tail.humanTsMs) ? tail.humanTsMs : null;
    if (latch) {
      if (latch.busts > 0 && !(human != null && latch.lastBustMs != null && human > latch.lastBustMs)) {
        glyph = bustGlyph(latch.busts, latch.writes);
      }
    } else {
      const ev = classifyCacheEvent(tail);
      if (ev && ev.cls === 'UNEXPECTED_BUST' && !(human != null && human > tail.newest.tsMs)) glyph = bustGlyph(1, ev.creation);
    }

    // Model/effort invalidation vs the anchor turn (both compared only when
    // both sides are present — absence is unknown, not mismatch).
    //
    // baseModelId: statusline stdin tags the CONTEXT-WINDOW VARIANT into the id
    // (`claude-opus-5[1m]`) while the API echoes only the base model back in each
    // assistant record's `message.model` (`claude-opus-5`). The two never compare
    // equal on a long-context session, so every such session read as a permanent
    // model change and the countdown rendered `ttl?` forever — measured live
    // 2026-08-15, 7 of 10 concurrent sessions on `[1m]`. Strip a trailing
    // bracketed variant tag from BOTH sides; a genuine opus->fable switch still
    // mismatches, and the f5 stable-id discipline is unchanged (this is not a
    // retreat to display-name comparison).
    // INVARIANT: the variant tag is a client-side decoration, not a cache-key
    // input — same base model + same effort = same prefix cache identity.
    const sModel = baseModelId(data.model && data.model.id);
    const sEffort = data.effort && data.effort.level;
    const invalidated =
      (sModel && tail.anchor.model && sModel !== baseModelId(tail.anchor.model)) ||
      (sEffort && tail.anchor.effort && sEffort !== tail.anchor.effort);
    if (invalidated) return resolve(`\x1b[2mttl?\x1b[0m${glyph}`);

    const anchorMs = tail.anchor.tsMs;
    const compactMs = tail.compactTsMs;
    const native = nativeCacheClock(data);
    const touch = native && native.touchMs > anchorMs && native.touchMs <= Date.now() + 60000
      && !(compactMs != null && native.touchMs <= compactMs) ? native.touchMs : null;
    if (touch == null && compactMs != null && compactMs > anchorMs) return resolve(`\x1b[2mttl?\x1b[0m${glyph}`);

    const fromMs = touch == null ? anchorMs : touch;
    const held = touch != null && (touch - anchorMs) / 1000 >= HELD_MIN_LEAD_S;
    const elapsed = (Date.now() - fromMs) / 1000;
    // Clamp upward to absorb clock skew / pre-write stat.
    const remaining = Math.min(ttl, Math.floor(ttl - elapsed));
    if (remaining <= 0) return resolve(`\x1b[31mEXPIRED\x1b[0m${glyph}`);
    const mins = Math.floor(remaining / 60);
    const label = `${held ? 'held ' : ''}${mins < 1 ? '<1m' : `${mins}m`}`;
    let color;
    if (remaining < 15 * 60) color = '\x1b[38;5;208m'; // orange 208
    else if (remaining < 30 * 60) color = '\x1b[33m';  // yellow
    else color = '\x1b[32m';                            // green
    resolve(`${color}${label}\x1b[0m${glyph}`);
  });
}

// --- Rolling cache telemetry (arc N7; manifest Item C as amended) ------------
//
// Two spool families under ~/.cache/dhx (override: DHX_CACHE_TELEMETRY_DIR):
//
//   cache-events/<profile>-<session>.jsonl   one row per completed main-chain
//     call (all classes — WARM rows are the denominator the secular-ramp watch
//     needs). Per-session spool files, NOT one shared rolling file (f28):
//     concurrent statusline processes race rotation and duplicate events.
//   quota-snapshots/<profile>-<YYYYMMDD>.jsonl   one row per MAIN-CHAIN ADVANCE
//     (f16 — an unchanged utilization after a completed call is informative
//     censoring Item A needs; timer-only refreshes are suppressed by the
//     advance key, not by value comparison). Tagged {profile, session,
//     resets_at} — the profile letter is the load-bearing discriminator
//     (measured: write-on-change alone collapsed only 17.21% of the ccburn
//     corpus) but is insufficient without session + window (f15/29).
//
// Deterministic event id (f28/f32): `<session>:<requestId>:<message.id>` —
// offline merges dedupe on it; re-observation after a crash is idempotent.
// Writes are SYNCHRONOUS single-line appends (statusline processes are
// cancellation-prone; an async write dies with the process), fire at most once
// per completed API call (advance-gated via the per-session state file), and
// are fail-soft: a writer error logs one statusline-errors.jsonl line and never
// blocks the render.
//
// Schema discipline (Item C amendment): rows carry v:1; schema changes are
// ADDITIVE or come with a real offline migration — never rebuild()-on-drift,
// quota snapshots are not re-derivable. Mode 0600 files / 0700 dirs (f31/f61).
// Retention: files older than DHX_CACHE_TELEMETRY_RETENTION_DAYS (default 400,
// was 30 until 2026-09-16) are swept opportunistically at most once per day per
// session. The default moved because the spools became the 7d-ratio and
// request-unit INSTRUMENT (proposal v2 § 3, Design A / P0-b): a 30-day sweep was
// deleting the record (the 2026-08-16 file was lost from the live spool before
// the 09-15 archive caught it). The default lives HERE, not in settings.json
// `env`, because the wrapper hot-loads on the next refresh in EVERY running
// session (HP-014) while an env change reaches only sessions launched after it
// — an old session would keep sweeping at 30 days. ≈ 115 MB/month at current
// traffic; archive both spool dirs with SHA256SUMS to
// ~/.local/share/dhx/quota-snapshots-archive/<date>/ before any reduction.
//
// 2026-09-16 additive fields (P0-b provenance; Design A's REWRITE hypothesis
// needs c5m, its coverage audit needs output — F7: neither spool carried them):
//   event row   + input (uncached input tokens), output (output tokens),
//                 c1h / c5m (cache_creation split by TTL bucket), stop (stop_reason)
//   snapshot row + rl_keys (every key present on stdin `rate_limits`, sorted —
//                 records ABSENCE of a scoped bucket as a fact: CC 2.1.273 sends
//                 only five_hour + seven_day, and the docs define only those two
//                 plus a gateway-only spend_limit), rl_extra (any key beyond
//                 five_hour/seven_day, stored raw; present only when non-empty)
// Percent values are stored AS RECEIVED: the client emits floats such as
// 28.999999999999996 for 29. The writer preserves the raw value (a consumer
// cannot tell a float artefact from a genuinely fractional meter after the
// fact); every CONSUMER rounds to the nearest integer within a declared
// epsilon (qs-7d-ratio.py / qs-request-units.py: 1e-6) — never int()/floor.
//
// 2026-09-26 B2 (writer revision wv:2 — rows without `wv` are revision 1):
//   event row    + wv, catchup (true = a call completed between renders and was
//                  written by the next advancing render; it has NO quota-snapshot
//                  row, the meters were not read at that call — join snapshots on
//                  their own id), prev_src (window | backscan | state | null),
//                  catchup_truncated (present, true, on the oldest row of a batch
//                  whose anchor could not be reached: calls before it may be
//                  missing)
//   snapshot row + wv
//   state file   + lastFileKey (catch-up anchor, file order), last (the newest
//                  written call's ts/model/effort/version/usage/ttlAt — fallback
//                  predecessor past the backscan bound)
// Why catch-up: CC debounces refreshes at 300 ms and CANCELS an in-flight run
// (HP-013), and a large tool result appended before the next render pushes a
// call out of the 256 KiB tail — measured 2026-09-26, 453 main-chain calls were
// absent from both spools, in 216 runs; replayed through this writer, all 216
// runs (666 rows) are recovered and none hits the bound. From wv:2, class/cause
// also stop misnaming three shapes: post-compaction calls (`first` → compact
// via backscan), idle expiry (UNEXPECTED_BUST → EXPECTED_COLD:expiry), and
// `<synthetic>` records (were rows, and made the next call `model`).
// 2026-09-26 wv:3 (B2 close-gate round 1): (a) with NO state file the class no
// longer depends on transcript distance — the writer backscans (untilTerminals,
// no byte limit) to the newest call's predecessor whenever the window holds
// none, so a post-compaction first call is `compact` and a warm call is WARM,
// not `first` (`first` = no earlier call in the transcript); (b) the advance gate
// also fires when the FILE-ORDER last call changed, so a call appended with an
// earlier timestamp than the recorded newest is written at its own render (it
// was skipped, and lost outright once its anchor left the bound); such a
// render writes no quota snapshot and never re-writes the recorded newest.
// 2026-09-26 wv:4 (close-gate round 2; operator ruling: no byte limit when
// classifying): the predecessor read behind a row's CLASS is unbounded on both
// paths — with no state file, and on a catch-up whose anchor is past the bound
// (which read UNKNOWN from the state predecessor) — so a compaction followed by
// more than 8 MiB still reads `compact`. Catch-up ROWS keep the 8 MiB bound.
// 2026-09-26 wv:5 (close-gate round 3): a row's expiry test uses the TTL bucket
// of the cache its predecessor left, and that bucket comes from the newest cache
// WRITE at or before the predecessor — a read-only call carries none. The writer
// reads back (untilBucketAtOrBefore, unbounded) until that write is in reach, so
// a 5-minute write out of the window no longer defaults to 1 h; the classifier,
// when no write in view names the bucket, calls a 5–60 min cold return UNKNOWN
// rather than a heuristic bust (the render glyph cannot read back).
// RESIDUAL LOSS, documented not fixed: (1) calls after a session's LAST render
// (nothing later runs the writer); (2) calls before a session's first render —
// with no state file only the newest is written; (3) calls beyond
// TELEMETRY_BACKSCAN_BYTES — visible as catchup_truncated (a late-timestamped
// call that is also past the bound is dropped by that branch's ts filter);
// (4) a session whose statusline never runs (headless `-p`, and interactive
// sessions tracked in .planning/backlog/2026-09-26-interactive-sessions-that-
// never-get-a-cache-spool-row.md). (1) and (4) are invisible to a span-bounded
// coverage query by construction; ccmine re-derives them from transcripts.
const TELEMETRY_RETENTION_DAYS = (() => {
  const raw = parseInt(process.env.DHX_CACHE_TELEMETRY_RETENTION_DAYS, 10);
  return Number.isFinite(raw) && raw > 0 ? raw : 400;
})();

// Retention for the per-session STATE files in cache-telemetry, deliberately
// SEPARATE from TELEMETRY_RETENTION_DAYS above. That constant is 400 because
// the two spools became the quota INSTRUMENT (2026-09-16); `state-<sid>.json`
// is one session's bookkeeping — `lastEventKey` + `lastSweepMs`, whose only
// reader is recordCacheTelemetry itself — and is dead weight the moment that
// session ends. Borrowing the instrument's window for a scratch file is what
// left the directory unbounded. 60 matches DRIFT_DEBUG_RETENTION_DAYS and was
// chosen on MEASUREMENT, not symmetry: on 2026-09-17 the deepest state file was
// 33 days old (1,559 files, oldest 2026-08-15), so a 60-day window deletes ZERO
// files on the day it ships and starts draining ~27 days later.
//
// That measurement is also why there is no per-run cap here. The first-sweep
// cliff that cost the breadcrumb sweeper 348 files / 1.90 GiB needs a window
// SHORTER than the backlog is deep; at 60 days there is no cliff to arm
// against. And a cap would not have bounded it anyway — the daily gate below is
// keyed on the per-session state file, so N concurrent lanes give N sweeps per
// day and "25 per run" is not 25 per day. What guards the predicate instead is
// the shape arm in probe-cache-telemetry-spools.js, not a rate limit.
const TELEMETRY_STATE_RETENTION_DAYS = (() => {
  const raw = parseInt(process.env.DHX_CACHE_TELEMETRY_STATE_RETENTION_DAYS, 10);
  return Number.isFinite(raw) && raw > 0 ? raw : 60;
})();

// Writer revision (B2, 2026-09-26): stamped as `wv` on every event and
// snapshot row so consumers can split rows written before the catch-up /
// compaction / expiry fixes (no `wv` = revision 1) from rows written after.
// Bump on any change to what a row MEANS; `v` stays the schema version.
// wv:3 (B2 close-gate round 1, 2026-09-26): no-state calls classify against a
// backscanned predecessor, and late-timestamped calls are written.
// wv:4 (round 2, same day): that predecessor read is not byte-bounded, on
// either path. wv:5 (round 3): the predecessor's TTL bucket is read back to the
// write that set it, and an unknown bucket never yields a 5–60 min heuristic bust.
// wv:6 (round-3 disposition): past the TTL, expiry wins over a named verdict.
// wv:7 (2026-11-05, HP-106): the TTL runs from a fork refresh inside the gap, so
// a cold read that was `expiry` can be a bust; touch_gap_s is present when it did.
const TELEMETRY_WRITER_REV = 7;
// Writer-path backscan bound. 8 MiB covers every missing-call run measured
// 2026-09-26 (216 runs; the widest needed 7.88 MB); past it the oldest row
// written carries catchup_truncated:true.
const TELEMETRY_BACKSCAN_BYTES = 8 * 1048576;

function telemetryBaseDir() {
  return process.env.DHX_CACHE_TELEMETRY_DIR || path.join(os.homedir(), '.cache', 'dhx');
}

// CCS profile letter — same derivation as dhx-statusline.js::getCcsProfile
// (kept inline: the renderer doesn't export it, and the regex is the contract).
function telemetryProfileLetter() {
  const m = (process.env.CLAUDE_CONFIG_DIR || '').match(/\.ccs\/instances\/([^/]+)\/?$/);
  return m ? m[1] : 'x';
}

function appendSpoolLine(file, row) {
  appendSpoolLines(file, [row]);
}

function appendSpoolLines(file, rows) {
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  const fd = fs.openSync(file, 'a', 0o600);
  try { fs.writeSync(fd, rows.map((r) => JSON.stringify(r) + '\n').join('')); }
  finally { try { fs.closeSync(fd); } catch { /* nothing */ } }
}

// Every sweep call site declares the files it owns and how long they live.
// THE TABLE IS THE CONTRACT: recordCacheTelemetry drives it in a loop and makes
// no direct sweepSpoolDir call, so a fourth directory cannot be swept without a
// row here, and probe-cache-telemetry-spools.js derives its coverage FROM this
// array rather than from a list someone remembered to extend.
//
// WHY NOT ONE SHARED PREDICATE — that is the defect this replaces. A single
// `!n.endsWith('.jsonl')` test governed all three directories while
// cache-telemetry holds only `state-<uuid>.json`, so that call unlinked nothing
// from 2026-08-15 (its oldest file) until this landed. Measured 2026-09-17 via
// `find -maxdepth 1 -type f`: cache-events 1476/1476 reachable,
// quota-snapshots 100/100, cache-telemetry 0 of 1559. The two working rows keep
// the exact `.jsonl` test they already had, so their behaviour is unchanged.
//
// WHY NOT A WIDENED `.json` — it was measured SAFE and refused anyway. All
// three directories were single-shape on 2026-09-17, and the foreign-file
// hazard that forced the drift-debug sweeper's prefix key lives at the cache
// BASE (3,342 `partial-read-detect-*.jsonl` from an unrelated hook, 17 foreign
// `.log`), not in these subdirectories — a constraint verified to exist at the
// base is not verified to apply here, and it does not. It is refused because
// one predicate over three unrelated directories is the arrangement that hid
// this for a month, and because a later `state-summary.json` dropped in here
// would then be claimed silently.
//
// Patterns are ANCHORED AT BOTH ENDS where the name shape is known. An
// unanchored suffix deletes `x.jsonl.bak`; the 2026-09-17 drift-debug row
// records an unanchored `/\.log/` passing every other assertion in its
// scenario ([19e2]). A session id that is not uuid-shaped therefore leaves an
// unreachable state file: deliberate — the failure direction is RETAIN, never
// delete. No `g` flag on any pattern: `RegExp.prototype.test` is stateful under
// `g` and would skip every other name.
const SPOOL_SWEEP_DIRS = [
  { dir: 'cache-events', match: /\.jsonl$/, days: TELEMETRY_RETENTION_DAYS },
  { dir: 'quota-snapshots', match: /\.jsonl$/, days: TELEMETRY_RETENTION_DAYS },
  { dir: 'cache-telemetry',
    match: /^state-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.json$/i,
    days: TELEMETRY_STATE_RETENTION_DAYS },
];

function sweepSpoolDir(dir, cutoffMs, match) {
  let names;
  try { names = fs.readdirSync(dir); } catch { return; }
  for (const n of names) {
    if (!match.test(n)) continue;
    const p = path.join(dir, n);
    try { if (fs.statSync(p).mtimeMs < cutoffMs) fs.unlinkSync(p); }
    catch { /* races with a concurrent sweep are fine */ }
  }
}

// Folds one render's `prompt_cache` into the telemetry state, returning whether it
// changed. A refresh is expires_at moving with `requests` unchanged: a request moves
// both, and logging one as a refresh would turn its own expiry into a false bust. A
// render is the only witness, so a fork and a request inside one refresh interval
// (60 s) go unseen and keep today's label. Bounded: the classifier needs only the
// refreshes since the last recorded call.
const NATIVE_TOUCHES_MAX = 16;
function observeNativeRefresh(state, data) {
  const n = nativeCacheClock(data);
  if (!n || n.requests == null) return false;
  const seen = state.native;
  if (seen && seen.exp === n.expiresAt && seen.req === n.requests) return false;
  if (seen && seen.req === n.requests && n.expiresAt > seen.exp) {
    state.touches = [...(Array.isArray(state.touches) ? state.touches : []), n.touchMs].slice(-NATIVE_TOUCHES_MAX);
  }
  state.native = { exp: n.expiresAt, req: n.requests };
  return true;
}

function recordCacheTelemetry(data, tail, nowMs) {
  if (!tail || !tail.newest) return;
  const sid = data && data.session_id;
  if (!sid || /[/\\]|\.\./.test(sid)) return;  // basename-escape threat model
  const now = Number.isFinite(nowMs) ? nowMs : Date.now();
  const base = telemetryBaseDir();
  const profile = telemetryProfileLetter();
  const stateFile = path.join(base, 'cache-telemetry', `state-${sid}.json`);

  let state = {};
  try { state = JSON.parse(fs.readFileSync(stateFile, 'utf8')) || {}; } catch { state = {}; }
  const nativeMoved = observeNativeRefresh(state, data);
  if (Array.isArray(state.touches)) tail.touches = state.touches;
  // The render reads the latch off the tail; an advance below replaces it with the updated one.
  tail.bustTurn = bustTurnOf(state.turn) || { humanMs: null, busts: 0, writes: 0, lastBustMs: null };
  const key = tail.newest.key;
  // Timer-only refresh — no advance. The newest call is ts-max, so a call
  // appended with an earlier timestamp (inside the parser's disorder
  // tolerance) leaves `key` unchanged; the file-order last call is what moves.
  // A pre-B2 state file has no lastFileKey and keeps the ts-only gate.
  const fileLastKey = tail.fileOrder && tail.fileOrder.length ? tail.fileOrder[tail.fileOrder.length - 1].key : key;
  const advanced = state.lastEventKey !== key;
  if (!advanced && (typeof state.lastFileKey !== 'string' || state.lastFileKey === fileLastKey)) {
    if (nativeMoved) {
      try {
        fs.mkdirSync(path.join(base, 'cache-telemetry'), { recursive: true, mode: 0o700 });
        writeAtomic(stateFile, state);
      } catch { /* a missed refresh keeps today's label on the next cold read */ }
    }
    return;
  }

  // Catch-up (B2): every terminal main-chain call after the last one this
  // session recorded, not only the newest. `anchorKey` is the last recorded
  // call in FILE order (lastFileKey; lastEventKey on a pre-B2 state file).
  // When it has left the render's window the writer re-reads backwards up to
  // TELEMETRY_BACKSCAN_BYTES. No state file at all (a new session, or state
  // swept at 60 days) keeps the old newest-only write: nothing says which of
  // the calls in reach were already recorded.
  const anchorKey = typeof state.lastFileKey === 'string' ? state.lastFileKey
    : (typeof state.lastEventKey === 'string' ? state.lastEventKey : null);
  const statePrev = state.last && Number.isFinite(state.last.tsMs) ? state.last : null;
  let t = tail;
  const findAnchor = (tt) => (tt.fileOrder || []).findIndex((g) => g.key === anchorKey);
  let at = anchorKey ? findAnchor(t) : -1;
  const tp = data && data.transcript_path;
  if (anchorKey && at < 0 && !tail.reachedStart && typeof tp === 'string') {
    const ext = parseTranscriptTail(tp, { untilKey: anchorKey, maxBytes: TELEMETRY_BACKSCAN_BYTES });
    // The file may have grown between the two reads; keep the render's view
    // unless the extended one ends on the same newest call.
    if (ext && ext.newest && ext.newest.key === key) { t = ext; at = findAnchor(t); }
  }
  // No state file (a new session, state swept at 60 days, or a session whose
  // statusline never wrote): the window alone used to decide the class, so the
  // same call read WARM / expiry / bust with its predecessor 50 KB back and
  // EXPECTED_COLD:first 300 KB back — including a post-compaction first call
  // (B2 close-gate round 1). Read back, writer-only and unbounded, to the
  // predecessor; classify exactly as if it were in the window (operator
  // rulings 2026-09-26: full predecessor, not compaction-only; no byte limit
  // when classifying). Still newest-only: without an anchor nothing says which
  // earlier calls were recorded.
  if (!anchorKey && t.ordered.indexOf(t.newest) === 0 && !t.reachedStart && typeof tp === 'string') {
    const ext = parseTranscriptTail(tp, { untilTerminals: 2, maxBytes: Infinity });
    if (ext && ext.newest && ext.newest.key === key) t = ext;
  }
  let pending;
  let truncated = false;
  if (!anchorKey) pending = [t.newest];
  else if (at >= 0) pending = t.fileOrder.slice(at + 1);
  else {
    // Anchor not in reach: write what is provably newer than the last recorded
    // call, and say that calls before the oldest of them may be missing.
    truncated = true;
    pending = statePrev ? t.fileOrder.filter((g) => g.tsMs > statePrev.tsMs) : [];
  }
  // The rows are bounded; their CLASSIFICATION is not (close-gate round 2). With
  // the anchor past the bound, the oldest row's predecessor — and a compaction
  // just before it — is out of reach, so it fell back to the state predecessor
  // and read UNKNOWN. Read on, unbounded, to one call before the oldest in reach
  // and classify every row against that view.
  let tc = t;
  if (truncated && pending.length && !t.reachedStart && typeof tp === 'string') {
    const ext = parseTranscriptTail(tp, { untilTerminals: t.fileOrder.length + 1, maxBytes: Infinity });
    if (ext && ext.newest && ext.newest.key === key) tc = ext;
  }
  // The oldest row's predecessor carries no TTL bucket when no cache write at or
  // before it is in view (close-gate round 3: a 5-minute write followed by a
  // read-only call, the write out of reach, read as the 1h default and a 10-min
  // return became UNEXPECTED_BUST). Read on, unbounded like the predecessor, to
  // that write; later rows inherit the bucket through ttlAt.
  if (pending.length && !tc.reachedStart && typeof tp === 'string') {
    const oi = tc.ordered.findIndex((x) => x.key === pending[0].key);
    const op = oi > 0 ? tc.ordered[oi - 1] : null;
    if (op && op.ttlAt == null) {
      const ext = parseTranscriptTail(tp, { untilTerminals: tc.fileOrder.length, untilBucketAtOrBefore: op.tsMs, maxBytes: Infinity });
      if (ext && ext.newest && ext.newest.key === key) tc = ext;
    }
  }
  // An advance always writes its call; a file-order-only advance (a late call)
  // must not write the already-recorded newest a second time.
  if (advanced && !pending.includes(t.newest)) pending.push(t.newest);
  if (!pending.length) {
    // Nothing provable to write (the anchor is out of reach and every call in
    // reach predates the recorded newest). Move the file-order anchor so the
    // next render is a no-op instead of re-reading; lose nothing that was
    // recorded.
    try {
      fs.mkdirSync(path.join(base, 'cache-telemetry'), { recursive: true, mode: 0o700 });
      writeAtomic(stateFile, { ...state, lastFileKey: fileLastKey });
    } catch { /* at worst the next render repeats this check */ }
    return;
  }

  const rows = pending.map((g, i) => {
    // Classified against `tc` (t, or its unbounded extension): a separate
    // parse, so the call is looked up by key, not by identity.
    const idx = tc === t ? t.ordered.indexOf(g) : tc.ordered.findIndex((x) => x.key === g.key);
    let prev = idx > 0 ? tc.ordered[idx - 1] : null;
    let prevSrc = prev ? (tail.ordered.some((x) => x.key === prev.key) ? 'window' : 'backscan') : null;
    if (!prev && anchorKey && statePrev && statePrev.tsMs < g.tsMs) { prev = statePrev; prevSrc = 'state'; }
    let compactTsMs = null;
    for (const c of tc.compacts || []) if (c <= g.tsMs && (compactTsMs == null || c > compactTsMs)) compactTsMs = c;
    const ev = classifyCacheEvent({ newest: g, prev, compactTsMs, corrupt: tc.corrupt,
      noEarlierRecord: !anchorKey, prevFromState: prevSrc === 'state', touches: state.touches });
    const row = {
      v: 1,
      wv: TELEMETRY_WRITER_REV,
      id: `${sid}:${g.key}`,
      ts: new Date(g.tsMs).toISOString(),
      observed_at: new Date(now).toISOString(),
      cc: (g === t.newest && data && data.version) || g.version || null,
      profile,
      session: sid,
      gap_s: ev.gapS,
      ...(ev.touchGapS != null ? { touch_gap_s: ev.touchGapS } : {}),
      read: ev.read,
      creation: ev.creation,
      class: ev.cls,
      cause: ev.cause,
      heuristic: ev.heuristic,
      missed: ev.missed,
      diag_type: ev.diagType,
      model: g.model,
      effort: g.effort,
      ttl_bucket: g.e1h + g.e5m > 0 ? (g.e1h >= g.e5m ? '1h' : '5m') : null,
      corrupt: ev.corrupt,
      // 2026-09-16 additive (P0-b): the usage fields the transcript already carries.
      input: g.input || 0,
      output: g.output || 0,
      c1h: g.e1h || 0,
      c5m: g.e5m || 0,
      stop: g.stop || null,
      // 2026-09-26 additive (B2).
      catchup: g !== t.newest,
      prev_src: prevSrc,
    };
    if (truncated && i === 0) row.catchup_truncated = true;
    return row;
  });
  // ONE write for the whole batch, before the snapshot and the state: a render
  // cancelled after it re-writes the batch next time (duplicate ids, deduped
  // offline) rather than losing any of it.
  appendSpoolLines(path.join(base, 'cache-events', `${profile}-${sid}.jsonl`), rows);
  const turn = advanceBustTurn(state.turn, tail.humanTsMs, rows);
  tail.bustTurn = turn;

  // Quota snapshot rides the same advance gate. Sides are recorded as-is
  // (including expired windows — the consumer filters; censoring is data).
  const rl = data && data.rate_limits;
  // A file-order-only advance (a late call, the newest unchanged) reads no
  // meters for a new call: no snapshot, or the newest's id would repeat.
  if (advanced && rl && typeof rl === 'object' && (rl.five_hour || rl.seven_day)) {
    const side = (lim) => (lim && typeof lim === 'object')
      ? { pct: Number(lim.used_percentage), resets_at: lim.resets_at != null ? lim.resets_at : null }
      : null;
    const day = new Date(now).toISOString().slice(0, 10).replace(/-/g, '');
    // Every rate_limits key the client sent (sorted) + any beyond the two we
    // project, raw. Absence is the finding; nothing is synthesised.
    const rlKeys = Object.keys(rl).sort();
    const rlExtra = {};
    for (const k of rlKeys) if (k !== 'five_hour' && k !== 'seven_day') rlExtra[k] = rl[k];
    const snapRow = {
      v: 1,
      wv: TELEMETRY_WRITER_REV,
      id: `${sid}:${key}`,
      ts: new Date(now).toISOString(),
      cc: (data && data.version) || null,
      profile,
      session: sid,
      event_key: key,
      five_hour: side(rl.five_hour),
      seven_day: side(rl.seven_day),
      rl_keys: rlKeys,
    };
    if (Object.keys(rlExtra).length) snapRow.rl_extra = rlExtra;
    appendSpoolLine(path.join(base, 'quota-snapshots', `${profile}-${day}.jsonl`), snapRow);
  }

  // Opportunistic retention sweep, at most once per day per session. Driven by
  // SPOOL_SWEEP_DIRS and nothing else — this is the only sweepSpoolDir call in
  // the file, so no directory is ever swept under a predicate or a window it
  // did not declare. Each row carries its own cutoff: the two spools are the
  // quota instrument at 400 days, the state files are scratch at 60.
  let lastSweepMs = Number(state.lastSweepMs) || 0;
  if (now - lastSweepMs > 86400_000) {
    for (const s of SPOOL_SWEEP_DIRS) {
      sweepSpoolDir(path.join(base, s.dir), now - s.days * 86400_000, s.match);
    }
    lastSweepMs = now;
  }
  try {
    fs.mkdirSync(path.join(base, 'cache-telemetry'), { recursive: true, mode: 0o700 });
    // lastFileKey anchors the next catch-up; `last` is the fallback
    // predecessor when that anchor is beyond the backscan bound (B2).
    const nw = t.newest;
    const pos = (g) => t.fileOrder.indexOf(g);
    const fileLast = pending.reduce((a, g) => (pos(g) > pos(a) ? g : a));
    writeAtomic(stateFile, { v: 1, lastEventKey: key, lastFileKey: fileLast.key, lastSweepMs,
      ...(state.native ? { native: state.native } : {}),
      ...(Array.isArray(state.touches) ? { touches: state.touches } : {}),
      turn,
      last: { tsMs: nw.tsMs, model: nw.model, effort: nw.effort, version: nw.version,
        input: nw.input, read: nw.read, creation: nw.creation, ttlAt: nw.ttlAt == null ? null : nw.ttlAt } });
  } catch { /* state-write failure → at worst a duplicate row; id dedupes offline */ }
}

// First user prompt segment (L2). Head-reads the 64KB window of the JSONL
// transcript and forward-scans for the FIRST non-synthetic type=user entry
// whose message.content is either a string OR an array starting with a
// {type:text} block. tool_result entries (array starting with {type:tool_result})
// are skipped — those are harness-injected responses to assistant tool calls,
// not user-authored prompts. Empty / control-only / parse-fail entries are
// skipped and the scan continues. Slash commands ARE user prompts.
//
// Freezes after first match — once the first non-synthetic user prompt of
// the session is found, the segment shows that text for the entire session's
// duration. The session's opening prompt is a more useful anchor than its
// most-recent prompt — it tells the user what they came here to do, rather
// than restating what they just typed. Also removes the segment's turn-by-turn
// flicker (previous semantics, 2026-04-27 → 2026-05-20).
//
// Returns the cleaned + truncated raw text (no ANSI), or null if no usable
// entry exists in the window. getFirstUserPrompt wraps in dim gray for L2.
//
// Architecturally analogous to readCacheAnchor (same 64KB I/O shape) but
// inverted direction: this helper reads from offset 0 (head), readCacheAnchor
// reads from offset (size - 64KB) (tail). Kept as a separate helper rather
// than consolidating into a shared readTranscriptWindow — the predicates
// differ entirely, and the I/O surface is small enough that the shared layer
// would add indirection without saving substantial code. The OS page cache
// absorbs back-to-back reads of the same path within a single Promise.all
// cycle.
//
// INVARIANT:
// (a) HEAD-read 64KB from offset 0 (NOT tail-read) and forward-scan — freezes
//     after the first non-synthetic user prompt of the session and stays
//     stable across refreshes.
// (b) Forward-scan stops at the first non-synthetic match; if file > 64KB,
//     the last line in the head slice is dropped (potentially truncated).
// (c) `<command-name>/foo</command-name>` extraction: CC wraps CLI slash
//     commands in a multi-tag XML-ish block — `<command-message>foo</...>` +
//     `<command-name>/foo</...>` + `<command-args>...</...>`. The canonical
//     `/foo` form lives in <command-name>; surfacing it (and dropping the
//     wrapper tags + args) makes the segment render as `/foo` instead of the
//     opaque truncated `<command-message>f…`. Extraction runs AFTER the
//     local-command-caveat filter, BEFORE the /clear check, so the /clear
//     comparison can be a plain string equality on the extracted form.
// (d) `/clear` SINGLE-SKIP exception: a leading /clear is skipped so the
//     segment reflects the user's real opening prompt; two consecutive /clear
//     entries return the second (single skip, not unbounded). Matches the
//     intent "if you /cleared to start fresh, freeze on what you actually
//     came here to do".
// (e) `<local-command-caveat>` prefix filter: CC-injected synthetic user
//     entries (string content prefix-matching this tag) are NOT real prompts
//     and are skipped wholesale.
// (f) Depends on JSONL transcript schema (HP-019). type=user entries carry
//     .message.content as either a string OR an array of content blocks
//     (text/tool_result/tool_use). Filtering to text+string is the contract
//     that keeps tool_result responses out of the segment.
// Probe: tests/probes/probe-first-prompt-segment.js.
function readFirstUserPromptText(transcriptPath) {
  const WINDOW = 65536;
  const MAX_CHARS = 20;
  let fd;
  try {
    fd = fs.openSync(transcriptPath, 'r');
    const size = fs.fstatSync(fd).size;
    if (size === 0) return null;
    const len = Math.min(WINDOW, size);
    const buf = Buffer.alloc(len);
    fs.readSync(fd, buf, 0, len, 0);
    const lines = buf.toString('utf8').split('\n');
    // If file fits in window, every line is complete; else the last line
    // in the head slice may be truncated mid-record, so drop it.
    const endIdx = size > WINDOW ? lines.length - 1 : lines.length;
    let clearSkipped = false;
    for (let i = 0; i < endIdx; i++) {
      const line = lines[i];
      if (!line) continue;
      let entry;
      try { entry = JSON.parse(line); } catch { continue; }
      if (entry.type !== 'user') continue;
      const content = entry.message && entry.message.content;
      let raw = null;
      if (typeof content === 'string') {
        raw = content;
      } else if (Array.isArray(content) && content.length > 0
                 && content[0] && content[0].type === 'text') {
        raw = content[0].text;
      }
      if (typeof raw !== 'string' || raw.length === 0) continue;
      // Filter CC-injected synthetic user entries (system caveats, not real
      // prompts). String-prefix check on the raw extracted text.
      if (raw.startsWith('<local-command-caveat>')) continue;
      // Slash-command extraction: when CC writes a CLI slash invocation, the
      // raw text is a multi-tag block; pull the canonical `/foo` form out of
      // <command-name> so the segment renders as "/foo" rather than the
      // opaque truncated "<command-message>f…". No-op for plain prompts that
      // don't carry the tag (regex misses → raw unchanged).
      const cmdName = raw.match(/<command-name>([^<]+)<\/command-name>/);
      if (cmdName) raw = cmdName[1];
      // /clear single-skip exception: first matching /clear is skipped so the
      // following prompt becomes the freeze anchor; if /clear matches AND
      // clearSkipped is already true (two /clear in a row), fall through and
      // return that candidate. After extraction above, the comparison is a
      // plain string equality on the canonical form.
      if (!clearSkipped && raw === '/clear') {
        clearSkipped = true;
        continue;
      }
      // Defensive: strip control chars (incl. ANSI ESC \x1b), collapse \s runs.
      // 20-char preview makes terminal-injection moot, but stripping ESC
      // explicitly defends against pasted ANSI surviving the truncation.
      const cleaned = raw.replace(/[\x00-\x1f\x7f]/g, ' ').replace(/\s+/g, ' ').trim();
      if (!cleaned) continue;
      // Mirrors dhx-statusline.js::truncate(): total width capped at MAX_CHARS,
      // with `…` consuming the last column when truncation occurs.
      return cleaned.length <= MAX_CHARS
        ? cleaned
        : cleaned.slice(0, MAX_CHARS - 1) + '…';
    }
    return null;
  } catch {
    return null;
  } finally {
    if (fd !== undefined) { try { fs.closeSync(fd); } catch { /* nothing */ } }
  }
}

// Format the first-user-prompt text in dim gray for L2 display, or '' to hide.
// Dim gray matches "static identity / de-emphasized" semantics in the color
// table — the prompt is read-only context, not a live signal, and must NOT
// compete with the L1 live cluster (cache → git → signals).
function getFirstUserPrompt(data) {
  return new Promise((resolve) => {
    const transcriptPath = data && data.transcript_path;
    if (!transcriptPath) return resolve('');
    const text = readFirstUserPromptText(transcriptPath);
    if (!text) return resolve('');
    resolve(`\x1b[2m${text}\x1b[0m`);
  });
}

// Branch display + off-main signal. GSD phase lanes compact to gsd/phase-NN[.M]
// (the phase name already renders on line 2); other long branches truncate at
// BRANCH_NAME_MAX (mirrors the renderer's NAME_MAX=20). Off the default branch
// (main/master) → bright magenta as an "off-main" cue; on it → cyan (calm).
// Pure (no fs, no subprocess) so it is probe-lockable as a string contract.
const BRANCH_NAME_MAX = 20;
function formatBranchSegment(branch) {
  if (!branch) return '';
  const gsd = branch.match(/^(gsd\/phase-\d+(?:\.\d+)?)/);
  const display = gsd
    ? gsd[1]
    : (branch.length > BRANCH_NAME_MAX ? branch.slice(0, BRANCH_NAME_MAX - 1) + '…' : branch);
  const onDefault = branch === 'main' || branch === 'master';
  const color = onDefault ? '\x1b[36m' : '\x1b[35m'; // cyan on main/master, magenta off
  return `${color}${display}\x1b[0m`;
}

// Fast git info: branch, dirty count, ahead/behind
function getGitInfo(cwd) {
  const gitOpts = { cwd, timeout: 2000 };
  const git = (args) => new Promise((resolve) => {
    execFile('git', ['--no-optional-locks', ...args], gitOpts, (err, stdout) => {
      resolve(err ? '' : stdout.trim());
    });
  });

  return Promise.all([
    git(['branch', '--show-current']),
    git(['status', '--porcelain']),
    git(['rev-list', '--left-right', '--count', 'HEAD...@{upstream}']),
  ]).then(([branch, porcelain, counts]) => {
    if (!branch) return ''; // not a git repo or detached HEAD

    const parts = [];

    // Branch name — off-main signal + GSD compaction (see formatBranchSegment)
    parts.push(formatBranchSegment(branch));

    // Dirty file count
    const dirty = porcelain ? porcelain.split('\n').filter(Boolean).length : 0;
    if (dirty > 0) {
      parts.push(`\x1b[33m${dirty}\x1b[0m`);
    }

    // Ahead/behind
    if (counts) {
      const [ahead, behind] = counts.split(/\s+/).map(Number);
      if (ahead > 0) parts.push(`\x1b[32m↑${ahead}\x1b[0m`);
      if (behind > 0) parts.push(`\x1b[31m↓${behind}\x1b[0m`);
    }

    return parts.join(' ');
  }).catch(() => '');
}

module.exports = {
  // Agent-leak janitor stale token (2026-11-05) — probe-statusline-leak-gc.js pins its text and width.
  leakGcToken,
  // gsd-shipped file integrity token (2026-10-06) — probe-gsd-integrity-check.sh pins the render.
  gsdIntegrityToken,
  // CCS plugin-links token (2026-12-12) — probe-plugin-links-health.sh pins every state's text and width.
  pluginLinksToken,
  // Hook delivery token (2026-10-09) — probe-deploy-dhx-hooks.sh pins every state's text and width.
  hooksDeliveryToken,
  // Mod inventory token (2026-10-01) — exported so probe-health-mods.js pins the render.
  modsToken,
  // Per-session mod reading (2026-10-03) — probe-health-mods.js section G.
  readSessionMods,
  mergeModsState,
  // Managed mod policy token (2026-10-02) — same probe pins every state's text and width.
  modPolicyToken,
  // ccburn segment — stdin-rendered (2026-05-29). buildCcburnFromStdin is the
  // render entry; ccburnPace + ccburnResetSecs are exported so the probe can pin
  // the pace classification + resets_at normalization deterministically.
  buildCcburnFromStdin,
  ccburnPace,
  ccburnResetSecs,
  formatBurnDuration,
  // Branch segment — pure string transform (off-main magenta signal + GSD
  // phase-lane compaction); exported so probe-statusline-wrapper.js can pin the
  // branch → colored-display contract deterministically. See docs/decisions.md
  // 2026-06-10 off-main-magenta row.
  formatBranchSegment,
  // wsl-stack producer-liveness (2026-08-15) — both exported as PURE functions so
  // probe-statusline-wsl-monitor-dead.js can pin the four-state classification and the
  // front-stack arbitration deterministically, without spawning a render or aging a real
  // file. classifyWslMonitorState takes ages in ms (not paths) precisely so the boundary
  // cases (94:59.999 vs 95:00.000, boot grace 7:59 vs 8:00) are exact rather than racy.
  classifyWslMonitorState,
  composeWslFront,
  // wsl-pressure current state (2026-12-09): pure parse + token, pinned by
  // probe-statusline-wsl-pressure-state.js without a render.
  parseWslPressureState,
  wslDiskToken,
  // wsl trip token (2026-12-09): the typed-flag label + ack rule, pinned by
  // probe-statusline-wsl-pressure.js without a render.
  wslTripLabel,
  // The boot-age reader (2026-11-03), exported so cross-repo's coupling probe can feed it and
  // the bash twin wml_boot_age_secs the SAME fixture /proc files and require one answer. It reads
  // its DHX_WSL_PROC_* paths at module load, so a caller sets them before require().
  readBootAgeMs,
  hashWarnSettings,
  canonicalize,
  checkPluginRegistry,
  // Drift-debug breadcrumb bounds (2026-09-17) — exported so
  // probe-drift-detection.js drives the REAL writer, sweeper and daily gate
  // rather than the local mirror scenario [17] uses for the emission contract.
  // A retention arm built on a reimplementation guards nothing: the defect
  // being fixed was precisely that the shipped sweeper did not reach these
  // files, which a copy of a correct sweeper cannot detect.
  writeDriftDebugBreadcrumb,
  archiveDriftDebugLog,
  sweepDriftDebugLogs,
  maybeSweepDriftDebugLogs,
  driftDebugPayload,
  // Spool retention ownership table (2026-09-18) — exported so
  // probe-cache-telemetry-spools.js DERIVES its retention coverage from the
  // table and drives the REAL sweeper, rather than enumerating the call sites
  // its author happened to remember. Enumeration is exactly what let the
  // cache-telemetry row sit dead under a green probe for a month.
  SPOOL_SWEEP_DIRS,
  sweepSpoolDir,
  TELEMETRY_RETENTION_DAYS,
  TELEMETRY_STATE_RETENTION_DAYS,
  // Per-lane health scoping (2026-09-15) — exported as PURE functions so
  // probe-health-lane-scoping.sh can assert this consumer derives the same lane
  // id as the producer (dhx-health-check.sh) for the same config dir, rather
  // than reimplementing the derivation and testing the copy. That two-language
  // agreement is the change's one unenforceable-by-code invariant; both are
  // declared at their definition sites.
  laneIdFor,
  readLaneHealth,
  // Cross-repo lane stamp on sym-health.json (2026-09-15) — exported PURE so
  // probe-sym-health-lane-stamp.sh drives the real predicate rather than a copy.
  symHealthIsForThisLane,
  pluginKeysForThisLane,
  isGsdDriftFromForkSync,
  collectGsdDriftDivergingFiles,
  // Cross-session drift persistence (Nd) — drift-duration-render (2026-06-25)
  gsdDriftPersistenceDays,
  // RAT-04 novel-pattern detector (Phase 17 Plan 01)
  enumerateNovelPatterns,
  // scanRecursive export (D-20) — required by Plan 04's residual-signal probe;
  // not previously exported despite being the wrapper's core recursive walk.
  scanRecursive,
  // checkDrift export — lets probe-cc-novel-patterns.sh drive the version
  // branch directly with an injected `data` object for the D-22 behavioral
  // assertion ("version-unchanged → no enumeration → cc-novel-patterns.json
  // NOT written"). checkDrift is a pure function of `data` + filesystem;
  // sandbox via HOME + CLAUDE_CONFIG_DIR overrides. Mirrors the
  // fixture-injection rationale behind the isGsdDriftFromForkSync export.
  checkDrift,
  // IN-03 atomic-write helper — exported so probe-writeatomic-leak-cleanup.js
  // can drive the real helper (not a reimplementation) under a mocked
  // fs.renameSync to assert the leaked-tmp cleanup invariant.
  writeAtomic,
  // Cache bust-signal + telemetry (arc N7, 2026-08-15) — exported so the
  // probes drive the REAL implementations against tmp fixtures:
  // probe-cache-age-anchor.js (parse/anchor + getCacheAge render),
  // probe-cache-event-classifier.js, probe-cache-telemetry-spools.js.
  parseTranscriptTail,
  classifyCacheEvent,
  getCacheAge,
  recordCacheTelemetry,
  isHumanPrompt,
  advanceBustTurn,
  bustGlyph,
  telemetryProfileLetter,
  // Per-segment self-diagnosis (2026-04-26 #4)
  withSegmentDiag,
  appendStatuslineError,
  computeSegmentSigil,
  // Meta-glyph composition (2026-04-26 #2b)
  computeMetaGlyph,
  // Skill-pressure segment (D-01/D-02/D-03, Phase 24)
  readSkillPressure,
  resolveSkillsRoot,
  countSkillPressure,
  PRESSURE_STATUSES,
};
