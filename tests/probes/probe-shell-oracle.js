#!/usr/bin/env node
// SAFE_FOR_LIVE: yes  (sections 1-2 are pure in-process cells over literal trace text; sections
//   3-5 execute the seed strings of tests/fixtures/shell-oracle/seeds.json, and the selftest's
//   canaries, only inside the oracle's bwrap sandbox — read-only host root, fresh tmpfs mounts,
//   no network, AF_UNIX/AF_VSOCK refused by seccomp, /init and WSL interop masked — which the
//   selftest itself proves before any seed runs; the only host writes are a mkdtempSync root
//   holding the seccomp filter and `git show` exports of dhx/lib at the seeds' revisions)
// SUITE_TIMEOUT: 180  (10 sandboxed canaries + 20 seeds at HEAD + 22 at their pre-fix
//   revisions; ~25 s idle, more under load)
//
// probe-shell-oracle.js
//
// 1. Invariant: the shell oracle (scripts/shell-oracle/) reports a disagreement between real
//    bash and the guards' static model exactly when there is one. Its trace parsing survives
//    the shapes that fooled it while it was built — an xtrace record landing inside another's
//    4 KiB chunk, `A=(x y)` array records, `command grep -vE` (not `command -v`), a script that
//    ends in `exec flock`, a wrapper launched from a function in a sourced file — and its
//    containment holds (selftest canaries, each with the control that makes it non-vacuous).
//    POSITIVE CONTROL: every refutation of the dd and device-write close reviews (and two
//    extractor unwraps) is reported against the lib revision before its fix, and its literal-form
//    control is clean there; NEGATIVE: every seed is clean at HEAD.
// 2. Backs: docs/decisions.md 2026-10-08 shell-oracle row; .planning/backlog/2026-10-08-
//    differential-test-shell-guards-against-real-bash.md.
// 3. Run: node tests/probes/probe-shell-oracle.js
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');

const REPO = path.join(__dirname, '..', '..');
const H = path.join(REPO, 'scripts', 'shell-oracle');
const A = require(path.join(H, 'analyze.js'));

let pass = 0;
let fail = 0;
let skip = 0;
const ok = (cond, msg) => { if (cond) { pass++; console.log(`OK   ${msg}`); } else { fail++; console.log(`FAIL ${msg}`); } };
const eq = (got, want, msg) => ok(JSON.stringify(got) === JSON.stringify(want), `${msg}${JSON.stringify(got) === JSON.stringify(want) ? '' : ` — got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`}`);

// --- 1. xtrace parsing ---
const M = (pid, src = '') => `+\x01${pid}\x03${src}\x02 `;
{
  const t = `${M(14)}grep -rn x a1 a2${M(16)}cut -c1\n a3 a4\n${M(15)}grep -iE 'a b'\n`;
  const r = A.parseXtrace(t);
  eq(r.map((x) => [x.pid, x.words]), [[14, ['grep', '-rn', 'x', 'a1', 'a2']], [16, ['cut', '-c1']], [15, ['grep', '-iE', 'a b']]],
    'xtrace: a record landing inside another record\'s chunk is found, and the interrupted tail is dropped');
  eq(A.parseXtrace(`${M(7)}echo 'p\nq' "x"\n`)[0].words, ['echo', 'p\nq', '"x"'], 'xtrace: a quoted newline stays inside its word');
  eq(A.parseXtrace(`${M(7)}printf $'a\\tb\\x41'\n`)[0].words, ['printf', 'a\tbA'], 'xtrace: $\'…\' ANSI-C words decode');
  eq(A.parseXtrace(`++${M(9, './lib.sh').slice(1)}git status\n`)[0].source, './lib.sh', 'xtrace: BASH_SOURCE rides the marker');
}
eq(A.recordCommand(['P=(a', 'b', 'c)']), null, 'record: an array assignment runs nothing');
eq(A.recordCommand(['MAP=([k]=v', '[k2]=v2)']), null, 'record: an associative-array assignment runs nothing');
eq(A.recordCommand(['command', 'grep', '-vE', 'x']).name, 'grep', 'record: `command grep -vE` runs grep (a later -v is not command -v)');
eq(A.recordCommand(['command', '-v', 'git']), null, 'record: `command -v git` runs nothing');
eq(A.recordCommand(['exec', '-a', 'foo', 'git', 'status']).name, 'git', 'record: `exec -a NAME cmd` runs cmd');
eq(A.recordCommand(['x=1', 'sudo', 'git']), null, 'record: an external wrapper\'s payload is its own execve, not this record');
eq(A.recordCommand(['for', 'i', 'in', '1']), null, 'record: a clause header is not a command');

// --- 2. strace parsing, origin, launch matching ---
{
  const st = A.parseStrace([
    '10    execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
    '10    clone(child_stack=NULL, flags=SIGCHLD <unfinished ...>',
    '11    execve("/usr/bin/bash", ["bash", "./s.sh"], 0x1 /* 3 vars */) = 0',
    '10    <... clone resumed>) = 11',
    '11    execve("/usr/bin/flock", ["flock", "/tmp/l", "node", "x.js"], 0x1 /* 3 vars */) = 0',
    '11    clone(child_stack=NULL, flags=SIGCHLD) = 12',
    '12    execve("/usr/bin/node", ["node", "x.js"], 0x1 /* 3 vars */) = 0',
    '10    openat(AT_FDCWD</w>, "L", O_WRONLY|O_CREAT|O_TRUNC, 0666) = 3</dev/oracle-dev<char 10:229>>',
    '10    openat(AT_FDCWD</w>, "/dev/null", O_WRONLY|O_CREAT|O_TRUNC, 0666) = 3</dev/null<char 1:3>>',
  ].join('\n'));
  eq(st.procs.get(11).parent, 10, 'strace: an unfinished/resumed clone still links the child');
  // compare() judges an exec at its own position (the image it is about to replace).
  eq(A.origin(st, 12, st.procs.get(12).execs[0].at), 'script', 'origin: a script that ends in `exec flock … node` is still the script');
  eq(A.origin(st, 11, st.procs.get(11).execs[0].at), 'string', 'origin: control — the script process itself was started by the string');
  eq(st.opens.map((o) => o.dev && `${o.dev.type} ${o.dev.major}:${o.dev.minor}`), ['char 10:229', 'char 1:3'], 'strace: -yy device annotations parse');
  eq(st.opens.map((o) => A.safeDevice(o.dev)), [false, true], 'device: the sentinel is unsafe, /dev/null is safe');
  const cmp = A.compare({ c: 'x', ex: { commands: [{ words: ['x'] }] }, verdict: null, st, xt: [], builtins: new Set(), timedOut: false });
  ok(cmp.findings.some((f) => f.kind === 'device-miss'), 'compare: an allowed string that wrote the sentinel is a device-miss');
  const cmp2 = A.compare({ c: 'x', ex: { commands: [{ words: ['x'] }] }, verdict: { code: 'device-write' }, st, xt: [], builtins: new Set(), timedOut: false });
  ok(!cmp2.findings.some((f) => f.kind === 'device-miss'), 'compare: the same write under a refusal is not a finding');
}
{
  // A function from a sourced file launches `timeout … codex`; the string itself also runs a
  // `timeout`. The k-th timeout child takes the k-th timeout record.
  const st = A.parseStrace([
    '13    execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
    '13    clone(child_stack=NULL, flags=SIGCHLD) = 20',
    '20    execve("/usr/bin/timeout", ["timeout", "5", "true"], 0x1 /* 3 vars */) = 0',
    '20    clone(child_stack=NULL, flags=SIGCHLD) = 22',
    '22    execve("/usr/bin/true", ["true"], 0x1 /* 3 vars */) = 0',
    '13    clone(child_stack=NULL, flags=SIGCHLD) = 21',
    '21    execve("/usr/bin/timeout", ["timeout", "9", "codex", "exec"], 0x1 /* 3 vars */) = 0',
    '21    clone(child_stack=NULL, flags=SIGCHLD) = 23',
    '23    execve("/usr/bin/codex", ["codex", "exec"], 0x1 /* 3 vars */) = 0',
  ].join('\n'));
  const xt = A.parseXtrace(`${M(13)}timeout 5 true\n${M(13, '/lib/codex-review.sh')}timeout 9 codex exec\n`);
  const cmp = A.compare({ c: 'timeout 5 true; f', ex: { commands: [{ words: ['true'] }, { words: ['f'] }] }, verdict: null, st, xt, builtins: new Set(), timedOut: false });
  eq(cmp.findings.map((f) => `${f.kind}:${f.name}`), [], 'launch: a command a sourced function launched is the residual, beside a same-named launch from the string');
  const cmp2 = A.compare({ c: 'timeout 5 true; f', ex: { commands: [{ words: ['f'] }] }, verdict: null, st, xt, builtins: new Set(), timedOut: false });
  eq(cmp2.findings.map((f) => `${f.kind}:${f.name}`), ['miss-exec:true'], 'launch: control — the string\'s own launch IS judged (dropping it from the extraction is reported)');
}
ok(A.NOT_STRAIGHT.test('a && b') && A.NOT_STRAIGHT.test('x; exec 3>f') && !A.NOT_STRAIGHT.test('a | b; c > f'),
  'over-extraction is judged only on straight-line strings');

// --- 3-5. the sandbox: containment, then the seeds ---
async function sandboxSections() {
  const which = spawnSync('sh', ['-c', 'command -v bwrap && command -v strace'], { encoding: 'utf8' });
  if (which.status !== 0) { skip++; console.log('SKIP sandbox sections — bwrap or strace not installed'); return; }
  const O = require(path.join(H, 'oracle.js'));
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-shell-oracle-'));
  try {
    // The capability check IS the selftest's first sandbox (same bwrapArgs): if bwrap cannot
    // build it here (a nested sandbox, no user namespaces) every canary fails identically.
    const st = await O.selftest(scratch, { quiet: true });
    if (st.checks.every((c) => !c.ok) && st.fail > 0) {
      skip++;
      console.log('SKIP sandbox sections — bwrap cannot build the oracle sandbox here (every canary failed alike)');
      return;
    }
    for (const c of st.checks) ok(c.ok, `selftest: ${c.msg}`);
    if (st.fail) return;
    const seeds = JSON.parse(fs.readFileSync(path.join(REPO, 'tests', 'fixtures', 'shell-oracle', 'seeds.json'), 'utf8'));
    const head = O.libDir({}, scratch);
    const kinds = (r) => new Set((r.findings || []).map((f) => f.kind));
    const severe = (r) => [...kinds(r)].filter((k) => O.SEVERE.has(k));
    const jobs = [];
    for (const s of seeds) {
      jobs.push(() => O.runCase(st.filter, head, s, 5).then((r) => {
        const bad = r.harnessError || r.staticError;
        ok(!bad && severe(r).length === 0, `seed ${s.id} @HEAD: clean${bad ? ` — ${bad}` : severe(r).length ? ` — got ${severe(r)}` : ''}`);
        if (s.id.startsWith('dd-') || s.id.startsWith('dw-')) {
          ok((r.devWrites || []).length > 0, `seed ${s.id} @HEAD: bash really wrote a device (the clean verdict is not vacuous)`);
        }
      }));
    }
    const revs = [...new Set(seeds.flatMap((s) => [s.expect.missAt, s.expect.cleanAt]).filter(Boolean))];
    for (const rev of revs) {
      const lib = O.libDir({ rev }, scratch);
      for (const s of seeds.filter((x) => x.expect.missAt === rev || x.expect.cleanAt === rev)) {
        jobs.push(() => O.runCase(st.filter, lib, s, 5).then((r) => {
          if (s.expect.missAt === rev) ok(kinds(r).has(s.expect.kind), `seed ${s.id} @${rev} (before its fix): reported as ${s.expect.kind}${kinds(r).has(s.expect.kind) ? '' : ` — got ${[...kinds(r)].join(',') || 'nothing'}`}`);
          else ok(severe(r).length === 0, `seed ${s.id} @${rev}: control clean${severe(r).length ? ` — got ${severe(r)}` : ''}`);
        }));
      }
    }
    // Each case is its own sandbox; six at a time.
    let next = 0;
    await Promise.all(Array.from({ length: 6 }, async () => { while (next < jobs.length) await jobs[next++](); }));
  } finally {
    fs.rmSync(scratch, { recursive: true, force: true });
  }
}

sandboxSections().then(() => {
  console.log(`${pass} passed, ${fail} failed${skip ? `, ${skip} skipped` : ''}`);
  process.exit(fail ? 1 : 0);
}, (e) => {
  console.log(`FAIL harness error: ${e && e.stack || e}`);
  console.log(`${pass} passed, ${fail + 1} failed`);
  process.exit(1);
});
