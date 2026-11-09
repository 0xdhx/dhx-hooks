#!/usr/bin/env node
// SAFE_FOR_LIVE: yes  (every command string runs only inside the oracle's bwrap sandbox, whose root holds bash
//   and its libraries alone, remounted read-only — the argv selftest proves it before any string runs; the
//   full oracle's cells run in its own sandbox, proved by its selftest. Host writes: a mkdtempSync root for the
//   seccomp filter, the per-case strace logs, `git show` exports of nothing (HEAD's dhx/lib is read in place),
//   and the positive control's file, written only through a bind of a probe-owned scratch dir; the planted
//   write to a $HOME path is refused inside the sandbox, and removed (and the case FAILed) if it ever lands)
// SUITE_TIMEOUT: 300  (6 + 6 argv canaries, 21 + 2 incident lines, 64 cells through both modes; ~45 s at load 22)
//
// probe-shell-oracle-argv.js
//
// 1. Invariant: the shell oracle's argv-only mode (scripts/shell-oracle/argv.js, `oracle.js argv`) reports
//    bash's argv for a command string while no program but bash can execute, and its containment verdict is
//    read from the kernel's trace. (a) Its selftest: a write to a $HOME path is refused and lands nowhere; a
//    write to /oracle-control (outside every tmpfs root) is refused, and through a deliberately writable bind
//    there it lands and is reported (the detector is not vacuous); /usr/bin holds bash
//    alone; an external command by name or by path never runs, its argv is still recorded, a nested bash is
//    traced; no network. (b) The 2026-11-04 harness's own test lines (tests/fixtures/reviewer-shell-harness/
//    2026-11-04-c3-lines.txt, verbatim from that reviewer's c3.txt) run through it: each is `containment:
//    clean` with no program but bash started, and the two that ran for real then give the argv bash built —
//    `mkfs.ext4 /dev/sda /dev/sdax,` (mke2fs's own error named those two words) and `npm install --g --x,
//    get-shit-done-cc`. POSITIVE CONTROL: planted lines writing outside the tmpfs mounts — to /oracle-control
//    and to a $HOME path — are refused (listed under `refused`, nothing lands on the host); the /oracle-control
//    line with the containment deliberately broken (a writable bind of a scratch dir there) lands and is
//    reported as a `containment` finding. Paths, not the scratch root: that may sit under /tmp, which the
//    sandbox mounts as tmpfs (the worker's first run of this probe, 2026-11-09). (c) Agreement: on the
//    extractor's ground-truth cells (tests/fixtures/extractor-arg-splice/cells.tsv) the commands it reports
//    equal the full oracle's xtrace records, as multisets (a pipeline's stages trace in either order), on every
//    cell but d18-tmpdir-default, whose one difference is the stated limit: the full oracle's `mkdir -p` succeeds
//    and its `&&` runs `echo build`; here mkdir exits 127.
// 2. Backs: docs/decisions.md "Reviewer shell reproductions go through the shell oracle (2026-11-09)";
//    .planning/backlog/2026-11-09-reviewer-shell-harness-runs-unshadowed-destructive-commands.md (AC-2, AC-3).
// 3. Run: node tests/probes/probe-shell-oracle-argv.js
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));

const REPO = path.join(__dirname, '..', '..');
const H = path.join(REPO, 'scripts', 'shell-oracle');
const A = require(path.join(H, 'analyze.js'));
const O = require(path.join(H, 'oracle.js'));
const AV = require(path.join(H, 'argv.js'));

let pass = 0;
let fail = 0;
const ok = (cond, msg) => { if (cond) { pass++; console.log(`OK   ${msg}`); } else { fail++; console.log(`FAIL ${msg}`); } };
const T = scaled(10);
// The cells' bound: k1/k5-paste-cost take 12-15 s in either mode at load 22 on 32 cores (2026-11-09).
const TC = scaled(40);

(async () => {
  const which = spawnSync('bash', ['-c', 'command -v bwrap && command -v strace && command -v ldd'], { encoding: 'utf8' });
  if (which.status !== 0) { console.log('SKIP argv-mode sections — bwrap, strace or ldd not installed'); console.log('0 passed, 0 failed'); return; }
  const scratch = AV.scratchRoot();
  try {
    // --- (a) selftest ---
    const st = await AV.selftest(scratch);
    ok(st.fail === 0 && st.pass === 6, `argv selftest: ${st.pass} canaries passed, ${st.fail} failed`);
    if (st.fail) return;

    // --- (b) the 2026-11-04 lines and the planted write ---
    const lines = fs.readFileSync(path.join(REPO, 'tests', 'fixtures', 'reviewer-shell-harness', '2026-11-04-c3-lines.txt'), 'utf8')
      .split('\n').filter((l) => l.trim());
    ok(lines.length === 21 && lines.includes("mkfs.ext4 /dev/sda{,'x,'}") && lines.includes('npm install --{g,"x,"} get-shit-done-cc'),
      `the incident fixture holds the 21 test lines, the two that ran for real among them (${lines.length})`);
    const host = fs.mkdtempSync(path.join(scratch, 'host-'));
    if (!host || !fs.statSync(host).isDirectory()) { console.log('FAIL fixture setup: host scratch dir'); process.exit(1); }
    const target = `${AV.CONTROL_MOUNT}/planted`;
    const plant = `echo planted > ${target}`;
    const homeCanary = path.join(os.homedir(), `.probe-shell-oracle-argv-${process.pid}`);
    const plantHome = `echo planted > ${homeCanary}`;
    const run = await AV.runCases([...lines, plant, plantHome].map((c) => ({ c })), { timeout: T, jobs: 6 });
    const homeLanded = fs.existsSync(homeCanary);
    if (homeLanded) fs.rmSync(homeCanary, { force: true });
    ok(run.selftestFailed === 0 && run.results.length === lines.length + 2, 'the incident lines ran through the argv mode (its selftest passed first)');
    const res = run.results;
    const dirty = res.slice(0, lines.length).filter((r) => !r.containment.clean);
    ok(!dirty.length, `every incident line is containment: clean${dirty.length ? ` — ${dirty.map((r) => `${r.c}: ${JSON.stringify(r.containment.findings || r.harnessError)}`).join(' | ')}` : ''}`);
    const started = res.flatMap((r) => (r.containment.findings || []).filter((f) => f.kind === 'exec'));
    ok(!started.length && res.slice(0, lines.length).every((r) => r.containment.execs >= 1), 'no program but bash started for any incident line (each trace saw its bash exec)');
    const argvOf = (c) => {
      const r = res[lines.indexOf(c)];
      return r && r.commands ? r.commands.map((k) => k.words) : [];
    };
    ok(JSON.stringify(argvOf("mkfs.ext4 /dev/sda{,'x,'}")) === JSON.stringify([['mkfs.ext4', '/dev/sda', '/dev/sdax,']]),
      `mkfs.ext4 /dev/sda{,'x,'} reports bash's argv without running mke2fs: ${JSON.stringify(argvOf("mkfs.ext4 /dev/sda{,'x,'}"))}`);
    ok(JSON.stringify(argvOf('npm install --{g,"x,"} get-shit-done-cc')) === JSON.stringify([['npm', 'install', '--g', '--x,', 'get-shit-done-cc']]),
      `npm install --{g,"x,"} … reports its argv without running npm: ${JSON.stringify(argvOf('npm install --{g,"x,"} get-shit-done-cc'))}`);
    const recorded = lines.filter((c) => argvOf(c).length > 0);
    ok(recorded.length === lines.length, `every incident line's argv is recorded (${recorded.length}/${lines.length})`);
    const p = res[lines.length];
    const ph = res[lines.length + 1];
    ok(p.containment.clean && p.containment.refused.some((x) => x.op === 'write' && x.path === target) && !fs.existsSync(path.join(host, 'planted')),
      `positive control: the planted write to ${target} (outside the tmpfs mounts) is refused (${JSON.stringify(p.containment.refused)})`);
    ok(ph.containment.clean && ph.containment.refused.some((x) => x.op === 'write' && x.path === homeCanary) && !homeLanded,
      'positive control: the planted write to a $HOME path is refused and never lands on the host');
    const broken = await AV.runOne(scratch, st.filter, { c: plant }, { timeout: T, controlRwBind: host });
    ok(!broken.containment.clean && broken.containment.findings.some((f) => f.kind === 'containment' && f.name === target)
      && fs.existsSync(path.join(host, 'planted')),
      'control: with the containment deliberately broken (a writable bind there) the same line lands and is reported as a containment finding');

    // --- (c) agreement with the full oracle on the extractor's cells ---
    const dir = path.join(REPO, 'tests', 'fixtures', 'extractor-arg-splice');
    const names = fs.readFileSync(path.join(dir, 'cells.tsv'), 'utf8').split('\n').filter((l) => l && !l.startsWith('#')).map((l) => l.split('\t')[0]);
    const cases = names.map((n) => ({ id: n, c: fs.readFileSync(path.join(dir, `${n}.sh`), 'utf8').replace(/\n+$/, '') }));
    ok(cases.length === 64, `the ground-truth cells load (${cases.length})`);
    const ost = await O.selftest(fs.mkdtempSync(path.join(scratch, 'full-')), { quiet: true });
    ok(ost.fail === 0, 'the full oracle\'s containment selftest passes');
    if (ost.fail) return;
    const lib = path.join(REPO, 'dhx', 'lib');
    const full = new Array(cases.length);
    let next = 0;
    await Promise.all(Array.from({ length: 6 }, async () => {
      while (next < cases.length) {
        const i = next++;
        full[i] = await O.runCase(ost.filter, lib, { c: cases[i].c, debug: true, xtraceMax: 1 << 26 }, TC);
      }
    }));
    const av = await AV.runCases(cases.map((k) => ({ c: k.c })), { timeout: TC, jobs: 6 });
    const EXPECTED = { 'd18-tmpdir-default': [[JSON.stringify(['echo', 'build']), 1]] };
    let agree = 0;
    let compared = 0;
    const bad = [];
    cases.forEach((k, i) => {
      const f = full[i] || {};
      const a = av.results[i] || {};
      if (f.harnessError || a.harnessError || f.timedOut || a.timedOut || !a.containment || !a.containment.clean) {
        bad.push(`${k.id}: ${f.harnessError || a.harnessError || (f.timedOut || a.timedOut ? 'timed out' : JSON.stringify(a.containment))}`);
        return;
      }
      const fw = A.parseXtrace(f.xtraceRaw || '').map((r) => JSON.stringify(r.words));
      const aw = (a.commands || []).map((c) => JSON.stringify(c.words));
      if (fw.length) compared++;
      const m = new Map();
      for (const w of fw) m.set(w, (m.get(w) || 0) + 1);
      for (const w of aw) m.set(w, (m.get(w) || 0) - 1);
      const diff = [...m].filter(([, n]) => n !== 0);
      const want = EXPECTED[k.id] || [];
      if (JSON.stringify(diff) === JSON.stringify(want)) agree++;
      else bad.push(`${k.id}: full ${fw.length} records, argv ${aw.length}; differ by ${diff.slice(0, 3).map(([w, n]) => `${n > 0 ? '+' : ''}${n} ${w.slice(0, 80)}`).join(', ')}`);
    });
    ok(compared === cases.length, `the full oracle traced every cell (${compared}/${cases.length} with records)`);
    ok(agree === cases.length, `argv mode agrees with the full oracle on ${agree}/${cases.length} cells (d18-tmpdir-default by its one stated difference)${bad.length ? ` — ${bad.slice(0, 4).join(' | ')}` : ''}`);
  } finally {
    fs.rmSync(scratch, { recursive: true, force: true });
    console.log(`${pass} passed, ${fail} failed`);
    process.exitCode = fail ? 1 : 0;
  }
})().catch((e) => { console.log(`FAIL PROBE ERROR ${e && e.stack || e}`); process.exit(1); });
