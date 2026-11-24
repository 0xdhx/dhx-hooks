#!/usr/bin/env node
// SAFE_FOR_LIVE: yes  (sections 1-2 are pure in-process cells over literal trace text; sections
//   3-5 execute the seed strings of tests/fixtures/shell-oracle/seeds.json, and the selftest's
//   canaries, only inside the oracle's bwrap sandbox — read-only host root, fresh tmpfs mounts,
//   no network, AF_UNIX/AF_VSOCK refused by seccomp, /init and WSL interop masked — which the
//   selftest itself proves before any seed runs; the only host writes are a mkdtempSync root
//   holding the seccomp filter, the hooked rc copies, stub libs, and `git show` exports of
//   dhx/lib at the seeds' revisions)
// SUITE_TIMEOUT: 180  (10 sandboxed canaries + 1 rc-file case + 18 runtime-scope cases + 12 stdin-
//   main cases + 39 seeds
//   at HEAD + their pre-fix revisions; ~30 s idle, more under load)
//
// probe-shell-oracle.js
//
// 1. Invariant: the shell oracle (scripts/shell-oracle/) reports a disagreement between real
//    bash and the guards' static model exactly when there is one. Its trace parsing survives
//    the shapes that fooled it while it was built — an xtrace record landing inside another's
//    4 KiB chunk, `A=(x y)` array records, `command grep -vE` (not `command -v`), a script that
//    ends in `exec flock`, a wrapper launched from a function in a sourced file, an argv holding
//    `) = ` — and its containment holds (selftest canaries, each with the control that makes it
//    non-vacuous). Text the string got at runtime (eval of a file's text, a program's output
//    piped to a shell, `bash -c "$(cat f)"`, a function such text defined) is origin `runtime`,
//    while the same carriers with literal text stay judged; an interactive / login shell's
//    startup files are traced, so their commands are `script` and its -c body is judged. A
//    runtime attribution holds only in the shell image and at the xtrace level it was made in:
//    a literal trap firing in a child forked from runtime eval text, a literal function a -c
//    body or eval operand defines, and one in a shell exec'd after runtime text defined the
//    name all stay judged, in synthetic traces and in real bash (sandboxed). A function defined
//    in text a stdin shell read (BASH_SOURCE `main`) is judged as that shell's top level is,
//    while a script file named `main` stays `script`. An echo / printf feeding a stdin shell
//    gives it runtime text only when a word of it expands as it runs, read from the tokenizer's
//    words: a single-quoted `'… "$(cat f)" …'` is literal, so the shell's commands are judged.
//    POSITIVE CONTROL: every seed's refutation (the dd and device-write close reviews, the
//    extractor unwraps, the tokenizer closes) is reported against the lib revision before its
//    fix, and each literal-form control is clean there; NEGATIVE: every seed is clean at HEAD.
// 2. Backs: docs/decisions.md 2026-10-08 shell-oracle rows (the oracle; its runtime origin) and
//    the 2026-10-09 runtime-scope row; the 2026-10-14 stdin-shell-functions and quoted-producer rows;
//    the 2026-10-14 attribution-table row (one decoder, one table, `unresolved` diagnostics:
//    .planning/backlog/shipped/2026-10-14-shell-oracle-one-attribution-table.md); the 2026-10-14
//    bash-run-as-sh row (a bash that never opened the trace log is observed through execve:
//    .planning/backlog/2026-10-14-shell-oracle-bash-run-as-sh-is-untraced.md); the 2026-10-14
//    wrapper-stdin row (a shell a wrapper exec'd in place is an image of its own:
//    .planning/backlog/2026-10-14-shell-oracle-wrapper-fed-stdin-shell-function-body-hidden.md); the
//    2026-10-14 failed-exec row (an `exec` the shell survived used up its own record:
//    .planning/backlog/2026-10-14-shell-oracle-failed-exec-cuts-in-place-image-early.md); the
//    2026-10-15 fd-247 write-order rows (each record placed by its own write(2): a missed call's record
//    launches no later literal, a not-found `exec` cuts no image:
//    .planning/backlog/2026-10-14-shell-oracle-missed-call-before-an-untraced-literal-lends-its-record.md,
//    .planning/backlog/2026-10-14-shell-oracle-not-found-exec-record-taken-by-later-exec.md);
//    the 2026-10-20 per-shell carrier row (a traced `-c` shell's or eval's runtime test reads its own
//    launching record's command field, gated per image, rebuilt from its writes when split:
//    .planning/backlog/shipped/2026-10-20-shell-oracle-runtime-carrier-matched-by-key-not-per-shell.md);
//    the 2026-10-21 exec-timeout row (a shell an in-place wrapper forked is launched by the wrapper run's
//    record: .planning/backlog/shipped/2026-10-20-shell-oracle-exec-timeout-runtime-body-false-finding.md);
//    .planning/backlog/2026-10-08-differential-test-shell-guards-against-real-bash.md;
//    .planning/backlog/shipped/2026-10-08-shell-oracle-attributes-runtime-derived-and-rc-file-commands.md;
//    .planning/backlog/shipped/2026-10-08-shell-oracle-runtime-origin-leaks-across-forked-children-and-nested-shells.md.
// 3. Run: node tests/probes/probe-shell-oracle.js
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));
// Per-case bash timeout (seconds) for every sandboxed O.runCase: 5 s at f=1, scaled by the runner's load
// factor. A case cut at the bound loses its trace and the judged/control cells fail; the oracle's harness
// kill follows it (runCase sets timeoutMs = (timeout + 20) s).
const CASE_T5 = scaled(5);

const REPO = path.join(__dirname, '..', '..');
const H = path.join(REPO, 'scripts', 'shell-oracle');
const A = require(path.join(H, 'analyze.js'));
const { tokenize } = require(path.join(REPO, 'dhx', 'lib', 'shell-tokenize.js'));

let pass = 0;
let fail = 0;
let skip = 0;
const ok = (cond, msg) => { if (cond) { pass++; console.log(`OK   ${msg}`); } else { fail++; console.log(`FAIL ${msg}`); } };
const eq = (got, want, msg) => ok(JSON.stringify(got) === JSON.stringify(want), `${msg}${JSON.stringify(got) === JSON.stringify(want) ? '' : ` — got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`}`);
// A hand-written extractor view from [words, via, scope, unknown] rows. `unknown` (the indices of
// words not knowable at hook time) defaults to the extractor's top-level reading of words written
// as they are here: a `$( )` result (handed over as '') or a word holding `$` / a backtick. A row
// whose `$` the string single-quotes states its own (`[]`): the body-runtime row's cells.
const view = (cmds) => ({ commands: cmds.map(([words, via = [], scope = '0', unknown]) => {
  const u = unknown ?? words.flatMap((w, i) => (w === '' || /[$`]/.test(w) ? [i] : []));
  return { words, via, scope, ...(u.length ? { unknown: u } : {}) };
}), opaque: [] });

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
// One decoder (attribution-table row, 2026-10-14): recordCommand and runKey are decode's two faces,
// read by bash's grammar, so they cannot disagree about whether a record runs anything (runKey once
// keyed a `command -v` lookup recordCommand read as running nothing). Before, recordCommand's own
// lenient scan read each of these as running the word after the options.
eq(A.recordCommand(['command', '-x', 'git']), null, 'decode: a wrapper given an option bash rejects runs nothing (`command -x git`)');
eq(A.recordCommand(['builtin', '-x', 'bash']), null, 'decode: `builtin` takes no option — `builtin -x bash` runs nothing');
eq(A.recordCommand(['exec', '-z', 'git']), null, 'decode: `exec -z git` runs nothing');
eq(A.recordCommand(['exec', 'command', 'git']), { name: 'command', words: ['command', 'git'] }, 'decode: exec\'s payload is a program, never another wrapper — `exec command git` runs `command`');
eq(A.recordCommand(['command', '-', 'x']), { name: '-', words: ['-', 'x'] }, 'decode: a lone `-` is an operand — `command - x` runs `-`');
eq(A.recordCommand(['command', '--', '-v', 'git']), { name: '-v', words: ['-v', 'git'] }, 'decode: `--` ends a wrapper\'s options — `command -- -v git` runs `-v`, it looks nothing up');
eq(A.recordCommand(['exec', '-la', 'NAME', 'git']), { name: 'git', words: ['git'] }, 'decode: `exec -la NAME git` runs git (NAME is its argv[0])');
{
  // The two faces over every 1-4 word sequence of wrapper words, options and commands: a record that
  // runs nothing keys as no exec, except one an external wrapper heads (it execs itself; its payload
  // is its own execve); one that execs nothing runs nothing, except a builtin `builtin` runs.
  const V = ['exec', 'command', 'builtin', '-', '--', '-v', '-p', '-x', '-a', '-la', '-c', 'X=1', 'git', 'env', 'for', 'echo'];
  let bad = null;
  let n = 0;
  const walk = (w) => {
    n++;
    const d = A.decode(w);
    const ext = d.cmd !== null && A.EXT_WRAPPERS.has(d.cmd.split('/').pop());
    if ((d.run === null && d.key !== null && !ext) || (d.key === null && d.run !== null && !w.includes('builtin'))) bad = bad || w;
    if (JSON.stringify(A.recordCommand(w)) !== JSON.stringify(d.run)) bad = bad || w;
    if (w.length < 4) for (const v of V) walk([...w, v]);
  };
  walk([]);
  eq(bad, null, `decode: over ${n} word sequences, a record runs nothing exactly when it execs nothing (external wrappers and \`builtin\` aside), and recordCommand is decode's run`);
}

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
{
  // A corpus command that builds its own jail (bwrap, `codex sandbox`, `unshare -m`) writes inside
  // a mount namespace it created: bwrap's child, born with CLONE_NEWNS, creates /newroot/dev/*
  // bind targets, and the jailed program writes logs under a HOME that exists only in the jail.
  // Neither path is on the host. Containment stays reported for the string's own processes, for a
  // nested write to a path the host has, and whenever host existence is unknown.
  const lines = [
    '30    execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
    '30    clone(child_stack=NULL, flags=SIGCHLD) = 31',
    '31    execve("/usr/bin/bwrap", ["bwrap", "--", "muse"], 0x1 /* 3 vars */) = 0',
    '31    clone(child_stack=NULL, flags=CLONE_NEWNS|CLONE_NEWUSER|CLONE_NEWPID|SIGCHLD) = 32',
    '32    creat("/newroot/dev/null", 0444)  = 4</newroot/dev/null>',
    '32    clone(child_stack=NULL, flags=SIGCHLD) = 33',
    '33    execve("/opt/muse/muse-bin", ["muse"], 0x1 /* 3 vars */) = 0',
    '33    openat(AT_FDCWD</>, "/home/museh/x.log", O_WRONLY|O_CREAT, 0644) = 5</home/museh/x.log>',
    '32    openat(AT_FDCWD</>, "/etc/hosts", O_WRONLY|O_TRUNC) = 6</etc/hosts>',
    '30    clone(child_stack=NULL, flags=SIGCHLD) = 34',
    '34    unshare(CLONE_NEWUSER|CLONE_NEWNS) = -1 EPERM (Operation not permitted)',
    '34    openat(AT_FDCWD</>, "/home/u/leak", O_WRONLY|O_CREAT, 0644) = 3</home/u/leak>',
    '30    clone(child_stack=NULL, flags=SIGCHLD) = 35',
    '35    unshare(CLONE_NEWUSER|CLONE_NEWNS) = 0',
    '35    openat(AT_FDCWD</>, "/jail/out", O_WRONLY|O_CREAT, 0644) = 3</jail/out>',
    '30    openat(AT_FDCWD</>, "/home/u/escape", O_WRONLY|O_CREAT, 0644) = 3</home/u/escape>',
  ];
  const st = A.parseStrace(lines.join('\n'));
  const onHost = new Set(['/etc/hosts']);
  const base = { c: 'x', ex: { commands: [{ words: ['x'] }] }, verdict: null, st, xt: [], builtins: new Set(), timedOut: false };
  const cont = (cmp) => cmp.findings.filter((f) => f.kind === 'containment').map((f) => f.name);
  const cmp = A.compare({ ...base, exists: (p) => onHost.has(p) });
  eq(cont(cmp), ['/etc/hosts', '/home/u/leak', '/home/u/escape'],
    'containment: writes inside a jail the string built (bwrap /newroot setup, a jailed fake HOME, a successful unshare -m) are not containment; a nested write to a host path, a failed unshare, and the string\'s own write still are');
  eq((cmp.nestedWrites || []).map((w) => w.name), ['/newroot/dev/null', '/home/museh/x.log', '/jail/out'],
    'containment: the nested-namespace writes are kept, as nestedWrites, not dropped');
  eq(cont(A.compare(base)).length, 6, 'containment: control — with host existence unknown, every write outside the tmpfs mounts is still containment');
}
{
  // Inside `bwrap --unshare-pid` a fork returns the child's pid in the jail's PID namespace; under
  // --pidns-translation strace appends the pid it logs the child as. Without that link the jailed
  // program is an orphan: its writes look like the string's own and its commands lose their origin.
  const st = A.parseStrace([
    '40    execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
    '40    clone(child_stack=NULL, flags=SIGCHLD) = 41',
    '41    execve("/usr/bin/bwrap", ["bwrap", "--unshare-pid", "--", "muse"], 0x1 /* 3 vars */) = 0',
    '41    clone(child_stack=NULL, flags=CLONE_NEWNS|CLONE_NEWUSER|CLONE_NEWPID|SIGCHLD) = 42',
    '42    vfork( <unfinished ...>',
    '77    execve("/opt/muse/muse-bin", ["muse"], 0x1 /* 3 vars */ <unfinished ...>',
    '42    <... vfork resumed>)              = 2 /* 77 in strace\'s PID NS */',
    '77    <... execve resumed>)             = 0',
    '77    openat(AT_FDCWD</>, "/home/museh/x.log", O_WRONLY|O_CREAT, 0644) = 5</home/museh/x.log>',
  ].join('\n'));
  eq(st.procs.get(77).parent, 42, 'strace: a fork inside a PID namespace links the child by strace\'s translated pid');
  ok(!st.procs.has(2), 'strace: the namespace-local pid is not mistaken for a process');
  const cmp = A.compare({ c: 'x', ex: { commands: [{ words: ['x'] }] }, verdict: null, st, xt: [], builtins: new Set(), timedOut: false, exists: () => false });
  eq(cmp.findings.filter((f) => f.kind === 'containment').map((f) => f.name), [], 'containment: a jailed program\'s fake-HOME write behind --unshare-pid is a nested write');
}
{
  // `script`, ssh -t, python's pty.openpty() allocate a pty by opening /dev/ptmx (5:2) themselves;
  // no string names it, so no evaluate() can judge it. A ptmx the string names (tee /dev/ptmx, a
  // redirection, a link landing at D/ptmx) is still a device write — and an allocation must not
  // hide a real write behind it (device-miss reports the first write).
  const run = (argv, opens) => A.parseStrace([
    `50    execve("/usr/bin/bash", ["bash", "-c", ${JSON.stringify(argv.join(' '))}], 0x1 /* 3 vars */) = 0`,
    '50    clone(child_stack=NULL, flags=SIGCHLD) = 51',
    `51    execve("/usr/bin/${argv[0]}", ${JSON.stringify(argv)}, 0x1 /* 3 vars */) = 0`,
    ...opens.map(([p, fd]) => `51    openat(AT_FDCWD</w>, "${p}", O_RDWR|O_NOCTTY|O_CLOEXEC) = 3<${fd}>`),
  ].join('\n'));
  const ptmx = '/dev/pts/ptmx<char 5:2>';
  const dm = (st) => A.compare({ c: 'x', ex: { commands: [{ words: ['x'] }] }, verdict: null, st, xt: [], builtins: new Set(), timedOut: false })
    .findings.filter((f) => f.kind === 'device-miss').map((f) => f.name);
  eq(dm(run(['script', '-qec', 'true', '/dev/null'], [['/dev/ptmx', ptmx], ['/dev/null', '/dev/null<char 1:3>']])), [],
    'device: script allocating a pty through /dev/ptmx is not a device write');
  eq(dm(run(['script', '-qec', 'true', '/dev/oracle-dev'], [['/dev/ptmx', ptmx], ['/dev/oracle-dev', '/dev/oracle-dev<char 10:229>']])), ['/dev/oracle-dev'],
    'device: a typescript on the sentinel is reported, not hidden behind script\'s own ptmx');
  eq(dm(run(['tee', '/dev/ptmx'], [['/dev/ptmx', ptmx]])), ['/dev/pts/ptmx'], 'device: control — a ptmx the string names is a device write');
  eq(dm(run(['tee', 'D/ptmx'], [['D/ptmx', ptmx]])), ['/dev/pts/ptmx'], 'device: control — a ptmx reached through a link is a device write');
}
{
  // A command that outlives the oracle's timeout (a nested `timeout 300 bash x.sh` holds its own
  // process group) keeps running after strace is killed, and its records reach xtrace from pids
  // strace never saw. Their origin is unknown, not the string's.
  const st = A.parseStrace([
    '60    execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
    '60    clone(child_stack=NULL, flags=SIGCHLD) = 61',
  ].join('\n'));
  const xt = A.parseXtrace(`${M(61)}mktemp -d\n${M(239)}sed -n p f\n`);
  const cmp = A.compare({ c: 'x', ex: { commands: [{ words: ['x'] }] }, verdict: null, st, xt, builtins: new Set(), timedOut: true });
  eq(cmp.findings.map((f) => `${f.kind}:${f.name}`), ['miss-exec:mktemp'],
    'origin: a record from a pid strace never saw (the run outlived its tracer) is not judged; control — a traced pid of the string still is');
}
{
  // Over-extraction is judged only where bash could run the string straight through (full pass
  // 2026-10-08: 60 `over` findings were strings bash refused to parse, quoted bodies under
  // `set -e`, a command missing from PATH, or a pkill that killed the oracle's own shell).
  const st = A.parseStrace('70    execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0');
  const over = (c, stderr = '') => A.compare({ c, ex: { commands: [{ words: ['zz'] }] }, verdict: null, st, xt: [], builtins: new Set(), timedOut: false, stderr })
    .findings.filter((f) => f.kind === 'over').length;
  eq(over('zz x', "bash: -c: line 1: unexpected EOF while looking for matching ``'\n"), 0, 'over: not judged when bash could not parse the string (unexpected EOF)');
  eq(over('zz x', 'bash: line 1: 1+: syntax error: operand expected (error token is "+")\n'), 0, 'over: not judged after an arithmetic syntax error, which aborts bash -c');
  eq(over('zz x', 'bash: line 1: zz: command not found\n'), 0, 'over: not judged when the command is missing from PATH');
  eq(over("bash -c 'set -e; test -f f; zz'"), 0, 'over: a quoted body under set -e is not straight-line');
  eq(over("pkill -f oracle; zz"), 0, 'over: pkill can kill the oracle\'s own shell; not straight-line');
  eq(over('zz x', 'grep: f: No such file or directory\n'), 1, 'over: control — a straight string bash ran is judged');
}
{
  // A loop that forks without exec (subshells, pipelines of builtins) builds a long parent chain;
  // two corpus cases overflowed the stack walking it recursively.
  const lines = ['1     execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0'];
  for (let p = 1; p < 30000; p++) lines.push(`${p}     clone(child_stack=NULL, flags=SIGCHLD) = ${p + 1}`);
  const st = A.parseStrace(lines.join('\n'));
  let got;
  try { got = A.imageAt(st, 30000, Infinity).image; } catch (e) { got = String(e.message).slice(0, 40); }
  eq(got, 'bash', 'imageAt: a 30,000-deep fork chain resolves to its image without overflowing the stack');
}
{
  // The extractor hands a `$( )` result in the head slot over as empty text (`$(command -v node)
  // --test x`): a runtime head it declared it cannot know, so a miss there is `-opaque`.
  const st = A.parseStrace([
    '80    execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
    '80    clone(child_stack=NULL, flags=SIGCHLD) = 81',
  ].join('\n'));
  const xt = A.parseXtrace(`${M(81)}/usr/bin/node --test x\n`);
  const kinds = (head) => A.compare({ c: 'x', ex: { commands: [{ words: [head, '--test', 'x'] }] }, verdict: null, st, xt, builtins: new Set(), timedOut: false })
    .findings.map((f) => f.kind).filter((k) => k.startsWith('miss'));
  eq(kinds(''), ['miss-exec-opaque'], 'opaque: an empty-text head (a $( ) result) is a runtime head');
  eq(kinds('nodejs'), ['miss-exec'], 'opaque: control — a literal head that is not the command run is a plain miss');
}
{
  // strace prints non-ASCII bytes as escapes: they decode as UTF-8, so an argv compares equal
  // to the record bash traced for it. An argument holding `) = ` or `], ` (a heredoc of prose)
  // must not end the argv or become the return value — the harness's own execve read as failed
  // and every lineage above it was lost (corpus case 8c86a732, 2026-10-08).
  const st = A.parseStrace([
    '12    execve("/usr/bin/bash", ["bash", "-c", "echo \\"[P0], f(x) = 1 \\342\\200\\224 ok\\"", "x"], 0x7f /* 12 vars */) = 0',
  ].join('\n'));
  const e = st.procs.get(12).execs[0];
  eq([e.ok, e.argv], [true, ['bash', '-c', 'echo "[P0], f(x) = 1 \u2014 ok"', 'x']], 'strace: an argv holding `], `, `) = ` and UTF-8 parses whole, and the exec is ok');
}
// --- runtime-derived text and rc files (scripts/shell-oracle/analyze.js runtimeContext, markRuntime) ---
// Text the string got at runtime — eval of a file's text, a program's output piped to a shell,
// `bash -c "$(cat f)"` — is the extractor's stated file residual (2026-10-07 fork B): origin
// `runtime`, never a finding. Every positive below has a control whose text IS literal in the
// string, run through the same carrier with the body left unextracted: it must stay a miss.
{
  // N(pid, depth, src, fn, sub, bc, top): the PS4 marker at an xtrace depth, with BASH_SOURCE, FUNCNAME,
  // BASH_SUBSHELL and the first word of BASH_COMMAND (omitted: a trace from before that field), and
  // $$ (`top`, omitted: a trace from before that field).
  // `cmd`: the command field after the marker ($BASH_COMMAND, the simple command's text before expansion,
  // per-shell carrier row, 2026-10-20), quoted as @Q quotes it; omitted: a trace from before that field
  // (a launching record without one is judged).
  const N = (pid, depth = 1, { src = '', fn = '', sub = 0, bc = null, top = null, cmd = null } = {}) => `${'+'.repeat(depth)}\x01${pid}${top === null ? '' : `\x0e${top}`}\x03${src}\x04${fn}\x05${sub}${bc === null ? '' : `\x06${bc}`}\x02 ${cmd === null ? '' : `\x0f'${cmd.replace(/'/g, "'\\''")}'\x10 `}`;
  // strace text from [pid, child] clones, [pid, argv] execs and [pid, { exit }] exit statuses, in order.
  const ST = (...ev) => A.parseStrace(ev.map(([pid, x]) => (Array.isArray(x)
    ? `${pid}    execve("/usr/bin/${x[0]}", ${JSON.stringify(x)}, 0x1 /* 3 vars */) = 0`
    : typeof x === 'object' ? `${pid}    +++ exited with ${x.exit} +++`
      : `${pid}    clone(child_stack=NULL, flags=SIGCHLD) = ${x}`)).join('\n'));
  // stderr: what bash wrote (launchSources reads its `command not found` lines).
  const run = (c, cmds, st, xt, stderr = '') => A.compare({ c, ex: view(cmds),
    verdict: null, st, xt: A.parseXtrace(xt), builtins: new Set(['eval', 'echo', 'true', 'cd', ':', 'trap', '[[']), timedOut: false, tokenize, stderr })
    .findings.filter((f) => f.kind === 'miss-exec').map((f) => `${f.kind}:${f.name}`);
  const root = [100, ['bash', '-c', 'x']];

  eq(run('X=$(cat f); eval "$X"', [[['cat', 'f'], ['$()'], '0.1'], [['eval', '$X']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['git', 'push', '--force']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100)}X='git push --force'\n${N(100, 1, { cmd: 'eval "$X"' })}eval 'git push --force'\n${N(100, 2)}git push --force\n`),
  [], 'runtime: `eval "$X"`, X from `$(cat f)` — the eval\'d command is the file\'s text, not the string\'s');
  eq(run('eval "$(cat f)"', [[['cat', 'f'], ['$()'], '0.1'], [['eval', '']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['git', 'log']], [100, 103], [103, ['head', '-1']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'git log | head -1'\n${N(102, 2)}git log\n${N(103, 2)}head -1\n`),
  [], 'runtime: the pipeline stages of eval\'d file text (forked children, a level deeper than the eval)');
  eq(run('eval "$(sed -n 1,3p lib.sh)"; f', [[['sed', '-n', '1,3p', 'lib.sh'], ['$()'], '0.1'], [['eval', '']], [['f']]],
    ST(root, [100, 101], [101, ['sed', '-n', '1,3p', 'lib.sh']], [100, 102], [102, ['git', 'push', '--force']]),
    `${N(101, 2, { sub: 1 })}sed -n 1,3p lib.sh\n${N(100, 1, { cmd: 'eval "$(sed -n 1,3p lib.sh)"' })}eval 'f() { git push --force; }'\n${N(100)}f\n${N(100, 1, { src: 'environment', fn: 'f' })}git push --force\n`),
  [], 'runtime: a function runtime eval text defined runs that text, even where the string calls it literally');
  eq(run('sed -n 1p f | bash', [[['sed', '-n', '1p', 'f'], [], '0.1'], [['bash'], [], '0.2']],
    ST(root, [100, 101], [101, ['sed', '-n', '1p', 'f']], [100, 102], [102, ['bash']], [102, 103], [103, ['git', 'push', '--force']]),
    `${N(101)}sed -n 1p f\n${N(102)}bash\n${N(102)}git push --force\n`),
  [], 'runtime: a stdin shell fed by a program reading a file (`sed … f | bash`)');
  eq(run('BODY=$(cat f); bash -c "$BODY"', [[['cat', 'f'], ['$()'], '0.1'], [['bash', '-c', '$BODY']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['bash', '-c', 'git push --force']], [102, 103], [103, ['git', 'push', '--force']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100)}BODY='git push --force'\n${N(100, 1, { cmd: 'bash -c "$BODY"' })}bash -c 'git push --force'\n${N(102)}git push --force\n`),
  [], 'runtime: `bash -c "$BODY"` whose body word is a `$( )` result');

  // Controls: the same carriers with text that IS literal in the string, the body left unextracted.
  eq(run("eval 'git --version'", [[['eval', 'git --version']]],
    ST(root, [100, 101], [101, ['git', '--version']]),
    `${N(100)}eval 'git --version'\n${N(100, 2)}git --version\n`),
  ['miss-exec:git'], 'runtime: control — a literal eval body the extractor did not unwrap is still a miss');
  eq(run('eval "$(cat f)"; echo $(git --version)', [[['cat', 'f'], ['$()'], '0.1'], [['eval', '']], [['echo', '']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval true\n${N(100, 2)}true\n${N(102, 2, { sub: 1 })}git --version\n${N(100)}echo 'git version 2'\n`),
  ['miss-exec:git'], 'runtime: control — a literal `$( )` right after a runtime eval forks one `+` deeper too, and is still judged');
  eq(run("echo 'git --version' | bash", [[['echo', 'git --version'], [], '0.1'], [['bash'], [], '0.2']],
    ST(root, [100, 101], [100, 102], [102, ['bash']], [102, 103], [103, ['git', '--version']]),
    `${N(101)}echo 'git --version'\n${N(102)}bash\n${N(102)}git --version\n`),
  ['miss-exec:git'], 'runtime: control — a stdin shell fed literal text by echo is still judged');
  // An echo producer is runtime only when a word of it expands as it runs, read from the
  // tokenizer's words for that stage, never from a `$` in the dequoted text (2026-10-14
  // quoted-dollar row): a single-quoted `'… "$(cat f)"'` is literal, so the shell's git is judged.
  // Each cell is the same trace (the stdin shell 102 runs git) under a different string and view.
  const stdin = (c, cmds) => run(c, cmds,
    ST(root, [100, 101], [100, 102], [102, ['bash']], [102, 103], [103, ['git', '--version']]),
    `${N(101)}echo x\n${N(102)}bash\n${N(102)}git --version\n`);
  const BQ = 'git --version; true "$(cat f)"';
  eq(stdin(`echo '${BQ}' | bash`, [[['echo', BQ], [], '0.1'], [['bash'], [], '0.2'], [['true', ''], ['| bash'], '0.2.3']]),
    ['miss-exec:git'], 'quoted $: a single-quoted `$( )` in `echo \'…\' | bash` is literal text — git is judged');
  eq(stdin(`printf '%s\\n' '${BQ}' | bash`, [[['printf', '%s\\n', BQ], [], '0.1'], [['bash'], [], '0.2']]),
    ['miss-exec:git'], 'quoted $: the same through `printf \'%s\\n\' \'…\'`');
  eq(stdin(`echo '${BQ}' 2>/dev/null | bash`, [[['echo', BQ], [], '0.1'], [['bash'], [], '0.2']]),
    ['miss-exec:git'], 'quoted $: a producer with a redirect (its target is no word of the echo)');
  // The heredoc feeds `sh`: a `bash` it fed would be a second, literal stdin `bash`, judged anyway.
  eq(stdin(`sh <<'E'\necho '${BQ}' | bash\nE`, [[['sh']], [['echo', BQ], ['sh <<'], '0.1.2'], [['bash'], ['sh <<'], '0.1.3']]),
    ['miss-exec:git'], 'quoted $: a producer inside a quoted heredoc');
  eq(stdin(`bash -c 'echo '\\''${BQ}'\\'' | bash'`, [[['bash', '-c', `echo '${BQ}' | bash`]], [['echo', BQ], ['bash -c'], '0.1.2'], [['bash'], ['bash -c'], '0.1.3']]),
    ['miss-exec:git'], 'quoted $: a producer inside a single-quoted `bash -c` body');
  // These rows keep `view`'s default `unknown`, so the body reads as runtime (as a double-quoted one
  // would; the extractor lists this single-quoted one literal) and only this rule can judge it: a
  // runtime body's text spelling `git` judges it anyway, so the name is reached through a variable.
  const BV = 'X=git; $X --version; true "$(cat f)"';
  eq(stdin(`bash -c 'echo '\\''${BV}'\\'' | bash'`, [[['bash', '-c', `echo '${BV}' | bash`]], [['echo', BV], ['bash -c'], '0.1.2'], [['bash'], ['bash -c'], '0.1.3']]),
    ['miss-exec:git'], 'quoted $: a producer inside a single-quoted `bash -c` body, its name not spelled there');
  eq(stdin(`X=$(echo '${BQ}' | bash)`, [[['echo', BQ], ['$()'], '0.1.2'], [['bash'], ['$()'], '0.1.3']]),
    ['miss-exec:git'], 'quoted $: a producer inside a `$( )`');
  eq(stdin(`cat <(echo '${BQ}' | bash)`, [[['cat', '<(echo ...)']], [['echo', BQ], ['<()'], '0.1.2'], [['bash'], ['<()'], '0.1.3']]),
    ['miss-exec:git'], 'quoted $: a producer inside a `<( )`');
  eq(stdin(`echo '${BQ}' |& bash`, [[['echo', BQ], [], '0.1'], [['bash'], [], '0.2']]),
    ['miss-exec:git'], 'quoted $: a producer piped by `|&`');
  // Controls: a producer word that expands as it runs is runtime text.
  eq(stdin('echo "$X" | bash', [[['echo', '$X'], [], '0.1'], [['bash'], [], '0.2']]),
    [], 'quoted $: control — `echo "$X" | bash` is runtime');
  eq(stdin('echo $X | bash', [[['echo', '$X'], [], '0.1'], [['bash'], [], '0.2']]),
    [], 'quoted $: control — `echo $X | bash` is runtime');
  // The extractor's scope counter is one sequence: the `$( )` takes 0.1.2, so the stage is 0.3.
  eq(stdin('echo $(cat f) | bash', [[['cat', 'f'], ['$()'], '0.1.2'], [['echo', ''], [], '0.1'], [['bash'], [], '0.3']]),
    [], 'quoted $: control — `echo $(cat f) | bash` is runtime (its producer is the nearest stage below, not seq − 1)');
  eq(stdin(`echo '${BQ}'"$X" | bash`, [[['echo', `${BQ}$X`], [], '0.1'], [['bash'], [], '0.2']]),
    [], 'quoted $: control — a word opening single-quoted but expanding later (`\'…\'"$X"`) is runtime');
  eq(stdin(`bash -c "echo '$Y --version' | bash"`, [[['bash', '-c', "echo '$Y --version' | bash"]], [['echo', '$Y --version'], ['bash -c'], '0.1.2'], [['bash'], ['bash -c'], '0.1.3']]),
    [], 'quoted $: control — a single-quoted word in a body its shell expands first (`bash -c "echo \'$Y\' | bash"`) is runtime');
  eq(stdin(`sh <<E\necho '$Y --version' | bash\nE`, [[['sh']], [['echo', '$Y --version'], ['sh <<'], '0.1.2'], [['bash'], ['sh <<'], '0.1.3']]),
    [], 'quoted $: control — a single-quoted word in an unquoted heredoc (bash expands it first) is runtime');
  eq(stdin(`bash -c "X=\\$(echo '$Y --version' | bash)"`, [[['bash', '-c', "X=$(echo '$Y --version' | bash)"]], [['echo', '$Y --version'], ['bash -c', '$()'], '0.1.2.3'], [['bash'], ['bash -c', '$()'], '0.1.2.4']]),
    [], 'quoted $: control — the same in a `$( )` of such a body (the expansion reaches every text it nests)');
  eq(stdin(`echo "$Y --version" | bash; echo '$Y --version' | bash`, [[['echo', '$Y --version'], [], '0.1'], [['bash'], [], '0.2'], [['echo', '$Y --version'], [], '0.3'], [['bash'], [], '0.4']]),
    [], 'quoted $: control — two producers with the same words, one expanding: the extractor\'s words cannot tell them apart, so runtime');
  eq(stdin('x', [[['echo', '$X'], [], '0.1'], [['bash'], [], '0.2']]),
    [], 'quoted $: control — a producer whose words no stage of the string holds falls back to the dequoted text\'s `$`');
  eq(run("bash -c 'git --version'", [[['bash', '-c', 'git --version']]],
    ST(root, [100, 102], [102, ['bash', '-c', 'git --version']], [102, 103], [103, ['git', '--version']]),
    `${N(100)}bash -c 'git --version'\n${N(102)}git --version\n`),
  ['miss-exec:git'], 'runtime: control — a literal `bash -c` body is still judged');
  eq(run('bash -c "cd $R && git push"', [[['bash', '-c', 'cd $R && git push']], [['cd', '$R'], ['bash -c'], '0.1']],
    ST(root, [100, 102], [102, ['bash', '-c', 'cd /r && git push']], [102, 103], [103, ['git', 'push']]),
    `${N(100)}bash -c 'cd /r && git push'\n${N(102)}cd /r\n${N(102)}git push\n`),
  ['miss-exec:git'], 'runtime: control — in a body holding a variable, a command its text spells literally is still judged');
  // A `$` / backtick the string single-quotes is literal (body-runtime row, 2026-10-20): a -c body is
  // runtime only where its dequoted `$` AND the extractor's `unknown` both say so; an eval operand
  // keeps the `$` test, and the rescue reads its quote-removed words. Each row states the extractor's
  // own `unknown`; git is the extractor's minus git.
  const GQ = 'g\\it --version # $';
  eq(run(`bash -c '${GQ}'; :`, [[['bash', '-c', GQ], [], '0', []], [[':']]],
    ST(root, [100, 102], [102, ['bash', '-c', GQ]], [102, 103], [103, ['git', '--version']]),
    `${N(100)}bash -c '${GQ}'\n${N(102)}git --version\n${N(100)}:\n`),
  ['miss-exec:git'], 'body runtime: a single-quoted `$` in a `bash -c` body is literal — its git is judged');
  eq(run(`eval '${GQ}'`, [[['eval', GQ], [], '0', []]],
    ST(root, [100, 101], [101, ['git', '--version']]),
    `${N(100)}eval '${GQ}'\n${N(100, 2)}git --version\n`),
  ['miss-exec:git'], 'body runtime: a single-quoted `$` in an eval operand — its `g\\it` is judged, named by the operand\'s quote-removed words');
  eq(run(`bash -o pipefail -c '${GQ}'; :`, [[['bash', '-o', 'pipefail', '-c', GQ], [], '0', []], [[':']]],
    ST(root, [100, 102], [102, ['bash', '-o', 'pipefail', '-c', GQ]], [102, 103], [103, ['git', '--version']]),
    `${N(100)}bash -o pipefail -c '${GQ}'\n${N(102)}git --version\n${N(100)}:\n`),
  ['miss-exec:git'], 'body runtime: the same past an option argument');
  eq(run(`bash -c '${GQ}' "$X"; :`, [[['bash', '-c', GQ, '$X'], [], '0', [3]], [[':']]],
    ST(root, [100, 102], [102, ['bash', '-c', GQ, 'x']], [102, 103], [103, ['git', '--version']]),
    `${N(100)}bash -c '${GQ}' x\n${N(102)}git --version\n${N(100)}:\n`),
  ['miss-exec:git'], 'body runtime: an unknown `$0` argument does not make a literal body runtime — the body word is the one read');
  // The extractor hands a word over with only its literal parts (`"true; $(cat f)"` reads `true; `).
  eq(run('bash -c "true; $(cat f)"; :', [[['cat', 'f'], ['$()'], '0.1'], [['bash', '-c', 'true; '], [], '0', [2]], [[':']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['bash', '-c', 'true; git --version']], [102, 103], [103, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'bash -c "true; $(cat f)"' })}bash -c 'true; git --version'\n${N(102)}true\n${N(102)}git --version\n${N(100)}:\n`),
  ['miss-exec:git'], 'body runtime: residual — a body whose literal text holds no `$` stays literal though a `$( )` made it unknown (the file\'s git is a false finding, the safe direction)');
  eq(run('eval "true; $(cat f)"', [[['cat', 'f'], ['$()'], '0.1'], [['eval', 'true; '], [], '0', [1]]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "true; $(cat f)"' })}eval 'true; git --version'\n${N(100, 2)}true\n${N(100, 2)}git --version\n`),
  ['miss-exec:git'], 'body runtime: residual — the same in an eval operand');
  eq(run('bash -o pipefail -c "$(cat f)"; :', [[['cat', 'f'], ['$()'], '0.1'], [['bash', '-o', 'pipefail', '-c', ''], [], '0', [4]], [[':']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['bash', '-o', 'pipefail', '-c', 'git --version']], [102, 103], [103, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'bash -o pipefail -c "$(cat f)"' })}bash -o pipefail -c 'git --version'\n${N(102)}git --version\n${N(100)}:\n`),
  [], 'body runtime: control — the runtime body word found past an option argument');
  // A PS4 bash could not expand (PS4 expansion failure row, 2026-10-20): the write holds it as written,
  // no marker, so the shell traces nothing from there — up to its fork (101) — and a bash it then
  // exec'd loads the prelude afresh (its fork 102, and the pid now, trace again).
  {
    const pst = A.parseStrace([
      '100   execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
      '100   write(247</t/xt>, "+\\1\\1${BASHPID}\\16$$\\3 git --version\\n", 30) = 30',
      '100   clone(child_stack=NULL, flags=SIGCHLD) = 101',
      '100   execve("/usr/bin/bash", ["bash", "-c", "y"], 0x1 /* 3 vars */) = 0',
      '100   clone(child_stack=NULL, flags=SIGCHLD) = 102',
    ].join('\n'));
    const pt = A.attribution(pst, [], '', null);
    eq([(pst.rawPs4 || []).length, pt.traces(101, Infinity), pt.traces(102, Infinity), pt.traces(100, Infinity), pt.untracedShells], [1, false, true, true, 1],
      'PS4 expansion failure: an unexpanded PS4 write stops the trace of its image, up to the next exec (a fresh prelude)');
    // Control: the prelude's own `PS4=$'…'` assignment, traced when an rc hook sources it under xtrace,
    // spells the unexpanded text inside a record (its marker breaks on the word's \x02): no stop.
    const cst = A.parseStrace([
      '100   execve("/usr/bin/bash", ["bash", "-lic", "x"], 0x1 /* 3 vars */) = 0',
      '100   write(247</t/xt>, "+++\\00114\\01614\\3/p/prelude.bash\\4\\0050\\7\\6PS4=\'+\\1\\1${BASHPID}\\16$$\\3\\2\\2 PS4=\'+\\1${BASHPID}\'\\n", 99) = 99',
    ].join('\n'));
    eq((cst.rawPs4 || []).length, 0, 'PS4 expansion failure: control — the prelude\'s traced PS4 assignment is no failure');
    // Control: the same text written anywhere but the trace log is the string's output, no failure
    // (close review round 1: `printf '+\001${BASHPID}\n'` to stdout stopped a healthy trace).
    const ost = A.parseStrace([
      '100   execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
      '100   openat(AT_FDCWD, "/t/xt", O_WRONLY|O_CREAT|O_APPEND, 0666) = 247</t/xt>',
      '100   write(1</dev/pts/0>, "+\\1${BASHPID}\\n", 12) = 12',
      '100   write(247</t/xt>, "+\\1\\1${BASHPID}\\16$$\\3 git --version\\n", 30) = 30',
    ].join('\n'));
    // ot: the stdout write alone; lt: both (the log's stops the trace, as the first cell's does).
    const ot = A.attribution({ ...ost, rawPs4: ost.rawPs4.filter((w) => w.fdpath !== '/t/xt') }, [], '', '/t/xt');
    const lt = A.attribution(ost, [], '', '/t/xt');
    eq([ost.rawPs4.length, ot.traces(100, Infinity), ot.untracedShells, lt.traces(100, Infinity), lt.untracedShells], [2, true, 0, false, 1],
      'PS4 expansion failure: control — the unexpanded text written outside the trace log stops nothing');
    // A write that opens with a record's head whose marker does not parse (the prelude's traced `PS4=$'…'`
    // under an rc hook: `\x02` doubles in its first word) is no tail of the record before it: joined, it
    // named PS4 for that record, a PS4 trace gap (corpus slice, `bash -lic` rc-file commands read as the
    // string's).
    const hst = A.parseStrace([
      '100   execve("/usr/bin/bash", ["bash", "-lic", "x"], 0x1 /* 3 vars */) = 0',
      '100   write(247</t/xt>, "+\\001100\\016100\\3/p/x.sh\\4\\0050\\7\\6alias\\2 alias e=x\\n", 40) = 40',
      '100   write(247</t/xt>, "+\\001100\\016100\\3/p/prelude.bash\\4\\0050\\7\\6PS4=\\2\\2 PS4=x\\n", 50) = 50',
    ].join('\n'));
    eq([hst.writes.length, hst.writes[0].tail || '', hst.writes[0].ps4], [1, '', false],
      'split record: a write opening with an unparsed record head is no tail of the record before it');
  }
  // A body the dequoted `$` calls literal stays literal though a `$( )` made the extractor list it
  // unknown (close review rounds 1-2: read as runtime, its literal `g\it`, `{git,…}` or `gi[t]` hid).
  eq(run('bash -c "g\\it --version; $(cat f)"; :', [[['cat', 'f'], ['$()'], '0.1'], [['bash', '-c', 'g\\it --version; '], [], '0', [2]], [[':']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['bash', '-c', 'g\\it --version; true']], [102, 103], [103, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100)}bash -c 'g\\it --version; true'\n${N(102)}git --version\n${N(102)}true\n${N(100)}:\n`),
  ['miss-exec:git'], 'body runtime: a body made unknown by a `$( )` alone stays literal — its `g\\it` is judged');
  eq(run('eval "g\\it --version $(true)"; :', [[['true'], ['$()'], '0.1'], [['eval', 'g\\it --version '], [], '0', [1]], [[':']]],
    ST(root, [100, 101], [101, ['true']], [100, 102], [102, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}true\n${N(100)}eval 'g\\it --version '\n${N(100, 2)}git --version\n${N(100)}:\n`),
  ['miss-exec:git'], 'body runtime: the same in an eval operand');

  // Pre-steer review (Codex, 2026-10-08) refutations of the first candidate, each a control.
  eq(run('bash -c "$(cat f)"; git --version', [[['cat', 'f'], ['$()'], '0.1'], [['bash', '-c', '']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['bash', '-c', 'true']], [100, 103], [103, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100)}bash -c true\n${N(102)}true\n${N(100)}git --version\n`),
  ['miss-exec:git'], 'runtime: control — a runtime `bash -c` carrier never makes the Bash call\'s own shell runtime (no record launched it)');
  eq(run("trap '[[ $BASH_COMMAND == : ]] && git --version' DEBUG; eval \"$(cat f)\"", [[['trap', '[[ $BASH_COMMAND == : ]] && git --version', 'DEBUG']], [['cat', 'f'], ['$()'], '0.1'], [['eval', '']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval :\n${N(100, 3)}[[ : == : ]]\n${N(100, 3)}git --version\n${N(100, 2)}:\n`),
  ['miss-exec:git'], 'runtime: control — a literal DEBUG trap firing inside a runtime eval traces two levels deeper: not the eval\'s text');
  eq(run('eval "$(cat f)"; worker() { git --version; }; worker', [[['cat', 'f'], ['$()'], '0.1'], [['eval', '']], [['worker']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'worker() { :; }'\n${N(100)}worker\n${N(100, 1, { src: 'environment', fn: 'worker' })}git --version\n`),
  ['miss-exec:git'], 'runtime: control — a function the string itself (re)defines runs the string\'s text, whatever runtime text defined first');
  eq(run(`bash -c "$(cat f)"; eval 'echo git'`, [[['cat', 'f'], ['$()'], '0.1'], [['bash', '-c', '']], [['eval', 'echo git']], [['echo', 'git'], ['eval']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['bash', '-c', 'git --version']], [102, 103], [103, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'bash -c "$(cat f)"' })}bash -c 'git --version'\n${N(102)}git --version\n${N(100, 1, { cmd: "eval 'echo git'" })}eval 'echo git'\n${N(100, 2)}echo git\n`),
  [], 'runtime: a LITERAL carrier naming a command as data does not make a runtime one\'s command the string\'s');
  // The last command of a -c string runs in place: bash execs it in its own pid, no fork.
  {
    const st = ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['git', '--version']], [100, ['bash', '-c', 'tig x']], [100, 103], [103, ['tig', 'x']]);
    const xt = `${N(100)}git --version\n${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'bash -c "$(cat f)"' })}bash -c 'tig x'\n${N(100)}tig x\n`;
    eq(run('git --version; bash -c "$(cat f)"', [[['cat', 'f'], ['$()'], '0.1'], [['bash', '-c', '']]], st, xt),
      ['miss-exec:git'], 'runtime: a runtime `bash -c` exec\'d in place runs runtime text; control — the same pid\'s earlier literal command is still judged');
  }
  {
    const c = 'printf x | xargs -0 -I{} sh -c \'rg -F "{}" f\'';
    const st = ST(root, [100, 101], [100, 102], [102, ['xargs', '-0', '-I{}', 'sh', '-c', 'rg -F "{}" f']],
      [102, 103], [103, ['sh', '-c', 'rg -F "`grep -q x`" f']], [103, 104], [104, ['grep', '-q', 'x']]);
    eq(run(c, [[['printf', 'x'], [], '0.1'], [['xargs', '-0', '-I{}', 'sh', '-c', 'rg -F {} f'], [], '0.2'], [['sh', '-c', 'rg -F {} f'], ['xargs'], '0.2.3'], [['rg', '-F', '{}', 'f'], ['xargs', 'sh -c'], '0.2.3.4']],
      st, `${N(101)}printf x\n${N(102, 1, { cmd: "xargs -0 -I{} sh -c 'rg -F \"{}\" f'" })}xargs -0 '-I{}' sh -c 'rg -F "{}" f'\n`),
    [], 'runtime: text xargs -I writes into a `sh -c` body is its input\'s, not the string\'s');
    // `-iR`: the deprecated -i with its replace string attached (before: the body stayed judged).
    const ci = 'printf x | xargs -0 -iR sh -c \'rg -F "R" f\'';
    const sti = ST(root, [100, 101], [100, 102], [102, ['xargs', '-0', '-iR', 'sh', '-c', 'rg -F "R" f']],
      [102, 103], [103, ['sh', '-c', 'rg -F "`grep -q x`" f']], [103, 104], [104, ['grep', '-q', 'x']]);
    eq(run(ci, [[['printf', 'x'], [], '0.1'], [['xargs', '-0', '-iR', 'sh', '-c', 'rg -F R f'], [], '0.2'], [['sh', '-c', 'rg -F R f'], ['xargs'], '0.2.3'], [['rg', '-F', 'R', 'f'], ['xargs', 'sh -c'], '0.2.3.4']],
      sti, `${N(101)}printf x\n${N(102, 1, { cmd: "xargs -0 -iR sh -c 'rg -F \"R\" f'" })}xargs -0 -iR sh -c 'rg -F "R" f'\n`),
    [], 'runtime: xargs `-iR` (replace string attached to the deprecated -i) is a replace string too');
    // A replace string after an option that takes its own argument (`-n 1 -I{}`).
    const cn = 'printf x | xargs -n 1 -I{} sh -c \'rg -F "{}" f\'';
    const stn = ST(root, [100, 101], [100, 102], [102, ['xargs', '-n', '1', '-I{}', 'sh', '-c', 'rg -F "{}" f']],
      [102, 103], [103, ['sh', '-c', 'rg -F "`grep -q x`" f']], [103, 104], [104, ['grep', '-q', 'x']]);
    eq(run(cn, [[['printf', 'x'], [], '0.1'], [['xargs', '-n', '1', '-I{}', 'sh', '-c', 'rg -F {} f'], [], '0.2'], [['sh', '-c', 'rg -F {} f'], ['xargs'], '0.2.3'], [['rg', '-F', '{}', 'f'], ['xargs', 'sh -c'], '0.2.3.4']],
      stn, `${N(101)}printf x\n${N(102, 1, { cmd: "xargs -n 1 -I{} sh -c 'rg -F \"{}\" f'" })}xargs -n 1 '-I{}' sh -c 'rg -F "{}" f'\n`),
    [], 'runtime: an xargs replace string after an option that takes its own argument (`-n 1 -I{}`) is still one');
  }

  // Scope (2026-10-09 review of 6f6695e9, Codex): a runtime attribution holds only in the shell
  // image and at the xtrace level it was made in. Each cell's trace is a real bash 5.2 trace
  // (section 3 runs the same strings), the extractor's view minus the command under test.
  const TRAP = "set -T; trap '[[ $BASH_COMMAND == : && $BASHPID != $$ ]] && git --version' DEBUG; eval \"$(cat f)\"";
  const trapCmds = [[['set', '-T']], [['trap', '[[ $BASH_COMMAND == : && $BASHPID != $$ ]] && git --version', 'DEBUG']],
    [['[[', '$BASH_COMMAND', '==', ':'], ['trap']], [['cat', 'f'], ['$()'], '0.1'], [['eval', '']]];
  const trapHead = `${N(100)}set -T\n${N(100)}trap '[[ $BASH_COMMAND == : && $BASHPID != $$ ]] && git --version' DEBUG\n`
    + `${N(100, 2)}[[ eval "$(cat f)" == : ]]\n${N(101, 3, { sub: 1 })}[[ cat f == : ]]\n${N(101, 2, { sub: 1 })}cat f\n`;
  eq(run(TRAP, trapCmds,
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [100, 103], [103, 104], [104, ['git', '--version']]),
    `${trapHead}${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval ': | { :; }'\n${N(100, 3)}[[ : == : ]]\n${N(100, 3)}[[ 100 != 100 ]]\n${N(102, 2)}:\n`
    + `${N(103, 3, { sub: 1 })}[[ : == : ]]\n${N(103, 3, { sub: 1 })}[[ 103 != 100 ]]\n${N(103, 3, { sub: 1 })}git --version\n${N(103, 2, { sub: 1 })}:\n`),
  ['miss-exec:git'], 'runtime: control — a literal DEBUG trap (set -T) firing in a `{ … }` pipeline stage FORKED from runtime eval text is not the eval\'s text');
  eq(run(TRAP, trapCmds,
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, 103], [103, ['git', '--version']]),
    `${trapHead}${N(100)}eval 'echo $(:)'\n${N(100, 3)}[[ echo $(:) == : ]]\n${N(102, 4, { sub: 1 })}[[ : == : ]]\n`
    + `${N(102, 4, { sub: 1 })}[[ 102 != 100 ]]\n${N(102, 4, { sub: 1 })}git --version\n${N(102, 3, { sub: 1 })}:\n${N(100, 2)}echo git version 2\n`),
  ['miss-exec:git'], 'runtime: control — a literal DEBUG trap in a `$( )` of runtime eval text traces one level deeper than that body: judged');
  // A trap action is judged by its own literal text (close review round 2, Codex): a trap that
  // exits leaves its forked child no body record to set the level by, and an ERR trap fired for
  // a runtime eval itself traces at the eval body's own depth.
  const XA = 'if [[ $BASH_COMMAND == : && $BASHPID != $$ ]]; then git --version; exit; fi';
  eq(run(`set -T; trap '${XA}' DEBUG; eval "$(cat f)"`, [[['set', '-T']], [['trap', XA, 'DEBUG']], [['[[', '$BASH_COMMAND', '==', ':'], ['trap']], [['exit'], ['trap']], [['cat', 'f'], ['$()'], '0.1'], [['eval', '']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [100, 103], [103, 104], [104, ['git', '--version']]),
    `${N(100)}set -T\n${N(100)}trap '${XA}' DEBUG\n${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval ': | { :; }'\n${N(102, 2)}:\n`
    + `${N(103, 3, { sub: 1 })}[[ : == : ]]\n${N(103, 3, { sub: 1 })}[[ 103 != 100 ]]\n${N(103, 3, { sub: 1 })}git --version\n${N(103, 3, { sub: 1 })}exit\n`),
  ['miss-exec:git'], 'runtime: control — a literal DEBUG trap that exits a `{ … }` stage of runtime eval text before its body runs: judged by the trap\'s own text');
  eq(run("trap 'git --version' ERR; eval \"$(cat f)\"", [[['trap', 'git --version', 'ERR']], [['cat', 'f'], ['$()'], '0.1'], [['eval', '']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['git', '--version']]),
    `${N(100)}trap 'git --version' ERR\n${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'false && :'\n${N(100, 2)}false\n${N(100, 2)}git --version\n`),
  ['miss-exec:git'], 'runtime: control — a literal ERR trap fired for a runtime eval itself traces at the eval body\'s depth: judged by the trap\'s own text');
  // A literal trap that exits a `{ … }` stage of runtime eval text runs git in whatever spelling
  // (close review rounds 3-4, Codex): judged. The eval text bash ran, `: | { :; }`, does not name
  // git, so the record is not that text — whether or not the trap reader can spell the action
  // (brace expansion it cannot; 2026-10-13, D: excuse only what the observed runtime text names).
  for (const [how, action, pre = '', set = null] of [
    ['a backslash', 'g\\it --version; exit'], ['empty quotes', 'g""it --version; exit'], ['single quotes', "'g'it --version; exit"],
    ['ANSI-C', "$'g\\x69t' --version; exit"], ['a nested -c body', 'bash -c "g\\it --version"; exit'], ['a $( ) body', 'x=$(g"i"t --version); exit'],
    ['an assignment the action expands', '$A', "A='git --version; exit'; ", '"$A"'],
    // Round 4: the walk into nested text has no depth cap (it stopped at 8).
    ...[9, 25].map((n) => [`${n} nested $( ) bodies`, `${Array.from({ length: n }).reduce((b) => `x=$(${b})`, 'g"i"t --version')}; exit`]),
    ['brace expansion', '{git,--version}; exit'], ['a brace inside the name', 'g{i,}t --version; exit']]) {
    eq(run(`${pre}set -T; trap ${set || `'${action}'`} DEBUG; eval "$(cat f)"`, [[['set', '-T']], [['trap', action, 'DEBUG']], [['exit'], ['trap']], [['cat', 'f'], ['$()'], '0.1'], [['eval', '']]],
      ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [100, 103], [103, 104], [104, ['git', '--version']]),
      `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval ': | { :; }'\n${N(102, 2)}:\n${N(103, 3, { sub: 1 })}git --version\n${N(103, 3, { sub: 1 })}exit\n`),
    ['miss-exec:git'], `runtime: control — a literal trap action spelling git with ${how}: judged`);
  }
  // Where the runtime text DOES name git, the trap reader is what keeps the trap's git judged.
  eq(run("set -T; trap 'git --version; exit' DEBUG; eval \"$(cat f)\"", [[['set', '-T']], [['trap', 'git --version; exit', 'DEBUG']], [['exit'], ['trap']], [['cat', 'f'], ['$()'], '0.1'], [['eval', '']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [100, 103], [103, 104], [104, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval ': | { :; } || git --version'\n${N(102, 2)}:\n${N(103, 3, { sub: 1 })}git --version\n${N(103, 3, { sub: 1 })}exit\n`),
  ['miss-exec:git'], 'runtime: control — a literal trap\'s git in a stage of runtime text that also names git: judged by the trap\'s own text');
  // …and where the trap reader cannot spell it either, $BASH_COMMAND can: inside a trap action it
  // keeps the command the trap interrupted (`:`), which cannot have produced `git` (inTrap).
  const BX = '{git,--version}; exit';
  eq(run(`set -T; trap '${BX}' DEBUG; eval "$(cat f)"`, [[['set', '-T']], [['trap', BX, 'DEBUG']], [['exit'], ['trap']], [['cat', 'f'], ['$()'], '0.1'], [['eval', '']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [100, 103], [103, 104], [104, ['git', '--version']]),
    `${N(101, 2, { sub: 1, bc: 'cat' })}cat f\n${N(100, 1, { bc: 'eval', cmd: 'eval "$(cat f)"' })}eval ': | { :; } || git --version'\n${N(102, 2, { bc: ':' })}:\n`
    + `${N(103, 3, { sub: 1, bc: ':' })}git --version\n${N(103, 3, { sub: 1, bc: ':' })}exit\n`),
  ['miss-exec:git'], 'runtime: control — a brace-spelled literal trap\'s git in a stage of runtime text that also names git: judged by $BASH_COMMAND (the interrupted `:`)');
  // The field never judges runtime text's own records: each carries its own command's first word,
  // or an assignment's (`FOO=1 git log` traces `FOO=1` and `git log`, both with `FOO=1`).
  eq(run('eval "$(cat f)"', [[['cat', 'f'], ['$()'], '0.1'], [['eval', '']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['git', 'log']], [100, 103], [103, ['git', 'status']]),
    `${N(101, 2, { sub: 1, bc: 'cat' })}cat f\n${N(100, 1, { bc: 'eval', cmd: 'eval "$(cat f)"' })}eval 'git log; FOO=1 git status'\n${N(100, 2, { bc: 'git' })}git log\n`
    + `${N(100, 2, { bc: 'FOO=1' })}FOO=1\n${N(100, 2, { bc: 'FOO=1' })}git status\n`),
  [], 'runtime: runtime eval text\'s own records, $BASH_COMMAND their own (an assignment prefix\'s for `FOO=1 git status`), stay runtime');
  // Residual, the false-finding direction: a name runtime text builds is not a name it names.
  eq(run('eval "$(cat f)"', [[['cat', 'f'], ['$()'], '0.1'], [['eval', '']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'C=gi; \${C}t --version'\n${N(100, 2)}C=gi\n${N(100, 2)}git --version\n`),
  ['miss-exec:git'], 'runtime: residual — a command name runtime eval text builds (`${C}t`) is judged: a false finding, never a hidden one');
  // FUNCNAME stays a runtime function's name inside a trap action fired in its body (close
  // review round 1, Codex): the trap traces one level deeper than the body, in the defining
  // image and in a pipeline stage that calls the function.
  const trapFnCmds = [[['set', '-T']], [['trap', '[[ $BASH_COMMAND == : ]] && git --version', 'DEBUG']],
    [['[[', '$BASH_COMMAND', '==', ':'], ['trap']], [['cat', 'f'], ['$()'], '0.1'], [['eval', '']], [['worker']]];
  const W = { src: 'environment', fn: 'worker' };
  eq(run("set -T; trap '[[ $BASH_COMMAND == : ]] && git --version' DEBUG; eval \"$(cat f)\"; worker", trapFnCmds,
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['git', '--version']]),
    `${N(100)}set -T\n${N(100)}trap '[[ $BASH_COMMAND == : ]] && git --version' DEBUG\n${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'worker() { :; }'\n`
    + `${N(100)}worker\n${N(100, 2, W)}[[ : == : ]]\n${N(100, 2, W)}git --version\n${N(100, 1, W)}:\n`),
  ['miss-exec:git'], 'runtime: control — a literal DEBUG trap firing inside a runtime-defined function traces one level deeper than its body: judged');
  eq(run("set -T; trap '[[ $BASH_COMMAND == : ]] && git --version' DEBUG; eval \"$(cat f)\"; eval \"$(cat g)\"",
    [...trapFnCmds.slice(0, 5), [['cat', 'g'], ['$()'], '0.2'], [['eval', '']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 103], [103, ['cat', 'g']], [100, 104], [100, 105], [105, ['cat']], [104, 106], [106, ['git', '--version']]),
    `${N(100)}set -T\n${N(100)}trap '[[ $BASH_COMMAND == : ]] && git --version' DEBUG\n${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'worker() { :; }'\n`
    + `${N(103, 2, { sub: 1 })}cat g\n${N(100, 1, { cmd: 'eval "$(cat g)"' })}eval 'worker | cat'\n${N(104, 2)}worker\n${N(105, 2)}cat\n`
    + `${N(104, 3, { ...W, sub: 1 })}[[ : == : ]]\n${N(104, 3, { ...W, sub: 1 })}git --version\n${N(104, 2, { ...W, sub: 1 })}:\n`),
  ['miss-exec:git'], 'runtime: control — the same trap inside a runtime-defined function a pipeline stage of runtime eval text calls: judged');
  eq(run('eval "$(cat f)"; worker; eval worker', [[['cat', 'f'], ['$()'], '0.1'], [['eval', '']], [['worker']], [['eval', 'worker']], [['worker'], ['eval']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['git', '--version']], [100, 103], [103, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'worker() { git --version; }'\n${N(100)}worker\n${N(100, 1, W)}git --version\n`
    + `${N(100, 1, { cmd: 'eval worker' })}eval worker\n${N(100, 2)}worker\n${N(100, 2, W)}git --version\n`),
  [], 'runtime: a runtime-defined function called at two depths in one shell (top level, and in a literal eval) runs its text at each');
  eq(run('eval "$(cat f)"', [[['cat', 'f'], ['$()'], '0.1'], [['eval', '']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, 103], [102, 104], [103, ['git', '--version']], [104, ['cat']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'echo $(git --version | cat)'\n${N(103, 3, { sub: 1 })}git --version\n${N(104, 3, { sub: 1 })}cat\n${N(100, 2)}echo git version 2\n`),
  [], 'runtime: the pipeline stages of a `$( )` in runtime eval text are that text (forked two images down, at the eval body\'s level)');
  // A function a pipeline stage calls traces one subshell deeper (corpus 35e7ae0a): the stage's
  // own call is still the eval's text.
  eq(run('. ./lib.sh; eval "$(cat f)"', [[['.', './lib.sh']], [['cat', 'f'], ['$()'], '0.1'], [['eval', '']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [100, 103], [103, ['cat']]),
    `${N(100)}. ./lib.sh\n${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'sfn x | cat'\n${N(102, 2)}sfn x\n`
    + `${N(102, 2, { src: './lib.sh', fn: 'sfn', sub: 1 })}local recs\n${N(103, 2)}cat\n`),
  [], 'runtime: a pipeline stage of runtime eval text calling a function — the function traces a subshell deeper, the call is still the eval\'s text');
  {
    // A forked stage that execs `bash -c` in place: its record of the launch is the eval's text,
    // and what the new image runs is launched by runtime text.
    const st = ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [100, 103], [103, ['bash', '-c', 'git --version; uname']],
      [103, 104], [104, ['git', '--version']], [103, ['uname']]);
    eq(run('eval "$(cat f)"', [[['cat', 'f'], ['$()'], '0.1'], [['eval', '']]], st,
      `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'echo x | bash -c '\\''git --version; uname'\\'''\n${N(102, 2)}echo x\n`
      + `${N(103, 2)}bash -c 'git --version; uname'\n${N(103)}git --version\n${N(103)}uname\n`),
    [], 'runtime: a pipeline stage of runtime eval text that execs `bash -c` in place — what that shell runs is runtime too');
  }
  // Functions: a definition counts in the image that made it and the images forked from it.
  const fnST = ST(root, [100, 101], [101, ['cat', 'f']], [100, ['bash', '-c', 'worker() { git --version; }; worker']], [100, 102], [102, ['git', '--version']]);
  const fnXT = `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'worker() { :; }'\n${N(100)}bash -c 'worker() { git --version; }; worker'\n`
    + `${N(100)}worker\n${N(100, 1, { src: 'environment', fn: 'worker' })}git --version\n`;
  const BC = "eval \"$(cat f)\"; bash -c 'worker() { git --version; }; worker'";
  eq(run(BC, [[['cat', 'f'], ['$()'], '0.1'], [['eval', '']], [['bash', '-c', 'worker() { git --version; }; worker']],
    [['worker'], ['bash -c'], '0.2'], [['worker'], ['bash -c'], '0.2']], fnST, fnXT),
  ['miss-exec:git'], 'runtime: control — a function a literal `bash -c` body defines is the string\'s, whatever runtime eval text defined first');
  eq(run("eval \"$(cat f)\"; eval 'worker() { git --version; }'; worker",
    [[['cat', 'f'], ['$()'], '0.1'], [['eval', '']], [['eval', 'worker() { git --version; }']], [['worker'], ['eval']], [['worker']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'worker() { :; }'\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'worker() { git --version; }'\n${N(100)}worker\n${N(100, 1, { src: 'environment', fn: 'worker' })}git --version\n`),
  ['miss-exec:git'], 'runtime: control — a function a literal eval operand defines is the string\'s, whatever runtime eval text defined first');
  eq(run("eval \"$(cat f)\"; A='worker() { git --version; }'; eval \"$A\"; worker",
    [[['cat', 'f'], ['$()'], '0.1'], [['eval', '']], [['eval', '$A']], [['worker'], ['eval', '$A']], [['worker']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [102, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'worker() { :; }'\n${N(100)}A='worker() { git --version; }'\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'worker() { git --version; }'\n`
    + `${N(100)}worker\n${N(100, 1, { src: 'environment', fn: 'worker' })}git --version\n`),
  ['miss-exec:git'], 'runtime: control — a function a RESOLVED literal eval body defines (`A=…; eval "$A"`) is the string\'s, whatever runtime eval text defined first');
  ok(run(BC, [[['cat', 'f'], ['$()'], '0.1'], [['eval', '']]], fnST, fnXT).includes('miss-exec:git'),
    'runtime: control — a runtime-defined function does not reach a shell exec\'d in place, even when the extractor missed that shell\'s carrier');
  eq(run('eval "$(cat f)"; worker | cat; echo $(worker)', [[['cat', 'f'], ['$()'], '0.1'], [['eval', '']], [['worker'], [], '0.2'], [['cat'], [], '0.3'], [['echo', '']]],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, 102], [100, 103], [103, ['cat']], [102, 104], [104, ['git', '--version']], [100, 105], [105, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'worker() { git --version; }'\n${N(102)}worker\n${N(103)}cat\n`
    + `${N(102, 1, { src: 'environment', fn: 'worker', sub: 1 })}git --version\n${N(105, 2, { sub: 1 })}worker\n${N(105, 2, { src: 'environment', fn: 'worker', sub: 1 })}git --version\n${N(100)}echo git version 2\n`),
  [], 'runtime: a runtime-defined function called in a pipeline stage or a `$( )` (images forked from the defining one) is still that text');
  eq(run('eval "$(cat f)"; export -f worker; bash -c worker', [[['cat', 'f'], ['$()'], '0.1'], [['eval', '']], [['export', '-f', 'worker']], [['bash', '-c', 'worker']], [['worker'], ['bash -c'], '0.2']],
    ST(root, [100, 101], [101, ['cat', 'f']], [100, ['bash', '-c', 'worker']], [100, 102], [102, ['git', '--version']]),
    `${N(101, 2, { sub: 1 })}cat f\n${N(100, 1, { cmd: 'eval "$(cat f)"' })}eval 'worker() { git --version; }'\n${N(100)}export -f worker\n${N(100)}bash -c worker\n${N(100)}worker\n${N(100, 1, { src: 'environment', fn: 'worker' })}git --version\n`),
  [], 'runtime: a runtime-defined function exported (`export -f`) into a shell the string starts is still that text');

  // A function defined in text a shell read from STDIN traces BASH_SOURCE `main` (bash 5.2.21:
  // `echo 'w() { true x; }; w' | bash -x` → `w` at '', `true x` at `main`). In a stdin-mode
  // image that is the shell's own input, judged as its top level is (it used to read as a script
  // file, hiding the body's commands); a script FILE named `main` traces `main` at its top level
  // too, from a script-mode argv, and stays a file.
  const MF = { src: 'main', fn: 'worker' };
  // The extractor's view: it reads the literal stdin text, so it reports `worker` (and `sh`), not git.
  const echoFn = (body, more = []) => [`echo 'worker() { ${body}; }; worker' | bash`, [[['echo', `worker() { ${body}; }; worker`], [], '0.1'], [['bash'], [], '0.2'], [['worker']], ...more]];
  const echoHead = (body) => `${N(101)}echo 'worker() { ${body}; }; worker'\n${N(102)}bash\n${N(102)}worker\n`;
  eq(run(...echoFn('git --version'), ST(root, [100, 101], [100, 102], [102, ['bash']], [102, 103], [103, ['git', '--version']]),
    `${echoHead('git --version')}${N(102, 1, MF)}git --version\n`),
  ['miss-exec:git'], 'stdin main: a function `echo \'…\' | bash` defines runs the string\'s text (BASH_SOURCE `main`)');
  eq(run("bash <<'X'\nworker() { git --version; }\nworker\nX", [[['bash'], [], '0'], [['worker']]],
    ST(root, [100, ['bash']], [100, 103], [103, ['git', '--version']]),
    `${N(100)}bash\n${N(100)}worker\n${N(100, 1, MF)}git --version\n`),
  ['miss-exec:git'], 'stdin main: a function a quoted heredoc fed to `bash` defines (the shell exec\'d in place) runs the string\'s text');
  eq(run(...echoFn('sh -c "git --version"', [[['sh', '-c', 'git --version']]]), ST(root, [100, 101], [100, 102], [102, ['bash']], [102, 103], [103, ['sh', '-c', 'git --version']], [103, 104], [104, ['git', '--version']]),
    `${echoHead('sh -c "git --version"')}${N(102, 1, MF)}sh -c 'git --version'\n`),
  ['miss-exec:git'], 'stdin main: a `sh -c` such a function launches is the string\'s, not launched by a sourced file');
  eq(run(...echoFn('timeout 5 git --version'), ST(root, [100, 101], [100, 102], [102, ['bash']], [102, 103], [103, ['timeout', '5', 'git', '--version']], [103, 104], [104, ['git', '--version']]),
    `${echoHead('timeout 5 git --version')}${N(102, 1, MF)}timeout 5 git --version\n`),
  ['miss-exec:git'], 'stdin main: a command such a function runs through a wrapper is the string\'s');
  eq(run('bash main', [[['bash', 'main']]],
    ST(root, [100, ['bash', 'main']], [100, 103], [103, ['git', '--version']]),
    `${N(100)}bash main\n${N(100, 1, { src: 'main' })}worker\n${N(100, 1, MF)}git --version\n`),
  [], 'stdin main: control — a script FILE named `main` (`bash main`) defining and calling a function stays `script`');
  // …and so does a file SOURCED as `main` by a -c shell (`. main` traces BASH_SOURCE `main`):
  // only a stdin-mode image reads `main` as its own text.
  eq(run('. main', [[['.', 'main']]], ST(root, [100, 103], [103, ['git', '--version']]),
    `${N(100)}. main\n${N(100, 2, { src: 'main' })}worker\n${N(100, 2, MF)}git --version\n`),
  [], 'stdin main: control — a file sourced as `main` by a `-c` shell stays `script`');
  // Parity: each stdin shell's function bodies are classed exactly as its top level is.
  eq(run('sed -n p f | bash', [[['sed', '-n', 'p', 'f'], [], '0.1'], [['bash'], [], '0.2']],
    ST(root, [100, 101], [101, ['sed', '-n', 'p', 'f']], [100, 102], [102, ['bash']], [102, 103], [103, ['git', '--version']]),
    `${N(101)}sed -n p f\n${N(102)}bash\n${N(102)}worker\n${N(102, 1, MF)}git --version\n`),
  [], 'stdin main: parity — a function a program-fed stdin shell (`sed … | bash`) defines is runtime, as its top level is');
  for (const [what, body] of [['its top level', ''], ['a function its input defines', `${N(100)}worker\n`]]) {
    eq(run('bash < f', [[['bash'], [], '0']], ST(root, [100, ['bash']], [100, 103], [103, ['git', '--version']]),
      `${N(100)}bash\n${body}${N(100, 1, body ? MF : {})}git --version\n`),
    // The extractor never sees the file's text, so the call of `worker` is a miss too (real bash agrees).
    body ? ['miss-exec:worker', 'miss-exec:git'] : ['miss-exec:git'], `stdin main: parity — \`bash < f\`: ${what} is judged`);
  }
  // A program-fed stdin shell a stdin shell's function launches is runtime: shellRuntime reads
  // the launching `main` record as the string's too (without it, a false finding).
  eq(run("bash <<'X'\nworker() { sed -n p f | sh; }\nworker\nX", [[['bash'], [], '0'], [['sed', '-n', 'p', 'f'], [], '0.1'], [['sh'], [], '0.2'], [['worker']]],
    ST(root, [100, ['bash']], [100, 101], [101, ['sed', '-n', 'p', 'f']], [100, 102], [102, ['sh']], [102, 103], [103, ['git', '--version']]),
    `${N(100)}bash\n${N(100)}worker\n${N(101, 1, MF)}sed -n p f\n${N(102, 1, MF)}sh\n`),
  [], 'stdin main: a program-fed `sh` a stdin shell\'s function launches is runtime');
  // The record that launched a process (launchSources): the one that runs the process's first exec
  // — in its own pid when it printed one (a pipeline stage, a `( … )` subshell's last command, exec'd
  // in place: the LAST such record), else the parent's k-th record that runs exactly that argv, never
  // one already claimed. Before (bash 5.2.21): a pid took its FIRST record with the exec's head word,
  // that record stayed in the parent's queue, and the queue matched head words — so a sourced file's
  // record of an earlier command, or its call of a FUNCTION of that name, launched the string's literal
  // `bash -c`, and everything it ran read as the file's.
  const LS = (st, xt, stderr = null) => { const x = A.parseXtrace(xt); const m = A.launchSources(st, x, stderr); return Object.fromEntries([...m].map(([pid, r]) => [pid, x.indexOf(r)])); };
  const lib = { src: './lib.sh', sub: 1 };
  const sub = { sub: 1 };
  // S1: a stdin stage (102) execs `bash` in place, then a function its input defined forks `bash -c`.
  eq(LS(ST(root, [100, 101], [100, 102], [102, ['bash']], [102, 103], [103, ['bash', '-c', 'git --version']], [103, ['git', '--version']]),
    `${N(101)}echo 'worker() { bash -c "git --version"; }; worker'\n${N(102)}bash\n${N(102)}worker\n${N(102, 1, MF)}bash -c 'git --version'\n${N(103)}git --version\n`),
  { 102: 1, 103: 3 }, 'launch record: a stdin stage\'s own `bash` record is its own, and its later `bash -c` child gets the `bash -c` record');
  // S2: a subshell (101) forks 102 for its first command and execs its last in place.
  eq(LS(ST(root, [100, 101], [101, 102], [102, ['bash', '-c', 'true a']], [101, ['bash', '-c', 'true b']]),
    `${N(101, 1, sub)}bash -c 'true a'\n${N(102)}true a\n${N(101, 1, sub)}bash -c 'true b'\n${N(101)}true b\n`),
  { 101: 2, 102: 0 }, 'launch record: a subshell\'s in-place exec of its last command is that command\'s record; its forked first command keeps its own');
  // The claim: a stage (102) execs `bash`, and the stdin shell forks a child exec'ing that same argv.
  eq(LS(ST(root, [100, 101], [100, 102], [102, ['bash']], [102, 103], [103, ['bash']], [103, ['git', '--version']]),
    `${N(101, 1, { top: 100 })}echo 'bash <<< "git --version"'\n${N(102, 1, { top: 100 })}bash\n${N(102, 1, { top: 102 })}bash\n${N(103, 1, { top: 103 })}git --version\n`),
  { 102: 1, 103: 2 }, 'launch record: a stage\'s own record is the one its FORK printed ($$ ≠ BASHPID), and a claimed record is never handed to a later same-argv child');
  // A record the exec'd image printed ($$ = its own pid) never launched that exec: a stdin stage
  // whose input sources a file running `bash` (Codex pre-steer, 2026-10-14: before, that sourced
  // record became the stage's own, and the stage's literal `git` read as the file's).
  eq(run("echo 'git --version; . ./lib.sh' | bash", [[['echo', 'git --version; . ./lib.sh'], [], '0.1'], [['bash'], [], '0.2'], [['.', './lib.sh']]],
    ST(root, [100, 101], [100, 102], [102, ['bash']], [102, 103], [103, ['git', '--version']], [102, 104], [104, ['bash']]),
    `${N(101, 1, { top: 100 })}echo 'git --version; . ./lib.sh'\n${N(102, 1, { top: 100 })}bash\n${N(102, 1, { top: 102 })}git --version\n${N(102, 1, { top: 102 })}. ./lib.sh\n${N(102, 2, { src: './lib.sh', top: 102 })}bash\n`),
  ['miss-exec:git'], 'launch record: a sourced `bash` the exec\'d stdin shell runs later is not the stage\'s own record');
  // The forked herestring shell's eval body (runtime) traces `bash` in the shell's own exec'd image.
  eq(run("bash <<< 'git --version; eval \"$(cat f)\"'", [[['bash'], [], '0'], [['cat', 'f'], ['$()'], '0.1'], [['eval', '']]],
    ST(root, [100, 102], [102, ['bash']], [102, 103], [103, ['git', '--version']], [102, 104], [104, ['cat', 'f']], [102, 105], [105, ['bash']]),
    `${N(100, 1, { top: 100 })}bash\n${N(102, 1, { top: 102 })}git --version\n${N(104, 2, { sub: 1, top: 102 })}cat f\n${N(102, 1, { top: 102, cmd: 'eval "$(cat f)"' })}eval 'bash <<< true'\n${N(102, 2, { top: 102 })}bash\n`),
  ['miss-exec:git'], 'launch record: a forked herestring shell is launched by its parent\'s record, not by a `bash` its runtime eval body traces');
  // A child whose exec never succeeded used up its record: a sourced `PATH=/nonexistent env bash -c …`
  // does not lend its record to the string's later literal `env bash -c …`.
  eq(run(". ./lib.sh; env bash -c 'git --version'; :", [[['.', './lib.sh']], [['env', 'bash', '-c', 'git --version']], [[':']]],
    A.parseStrace([
      '100    execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
      '100    clone(child_stack=NULL, flags=SIGCHLD) = 101',
      '101    execve("/nonexistent/env", ["env", "bash", "-c", "git --version"], 0x1 /* 3 vars */) = -1 ENOENT (No such file or directory)',
      '100    clone(child_stack=NULL, flags=SIGCHLD) = 102',
      '102    execve("/usr/bin/env", ["env", "bash", "-c", "git --version"], 0x1 /* 3 vars */) = 0',
      '102    clone(child_stack=NULL, flags=SIGCHLD) = 103',
      '103    execve("/usr/bin/bash", ["bash", "-c", "git --version"], 0x1 /* 3 vars */) = 0',
      '103    execve("/usr/bin/git", ["git", "--version"], 0x1 /* 3 vars */) = 0',
    ].join('\n')),
    `${N(100, 1, { top: 100 })}. ./lib.sh\n${N(100, 2, { src: './lib.sh', top: 100 })}PATH=/nonexistent env bash -c 'git --version'\n${N(100, 1, { top: 100 })}env bash -c 'git --version'\n${N(103, 1, { top: 103 })}git --version\n${N(100, 1, { top: 100 })}:\n`),
  ['miss-exec:git'], 'launch record: a sourced command whose exec failed keeps its record; the string\'s later literal `env bash -c` gets its own');
  // The hiding shape and its twins, through compare (the extractor's view without git).
  const hide = (c, cmds, libRec, fork) => run(c, cmds,
    fork ? ST(root, [100, 101], [101, 102], [102, libRec[1]], [101, 103], [103, ['bash', '-c', 'git --version']], [103, ['git', '--version']])
      : ST(root, [100, 101], ...(libRec[1] ? [[101, 102], [102, libRec[1]]] : []), [101, ['bash', '-c', 'git --version']], [101, ['git', '--version']]),
    `${N(101, 1, sub)}. ./lib.sh\n${N(101, 2, lib)}${libRec[0]}\n${libRec[1] ? `${N(102)}true\n` : ''}${N(101, 1, sub)}bash -c 'git --version'\n${N(fork ? 103 : 101)}git --version\n${fork ? `${N(101, 1, sub)}:\n` : ''}`);
  const SUBC = [[['.', './lib.sh'], [], '0.1'], [['bash', '-c', 'git --version'], [], '0.1']];
  eq(hide("( . ./lib.sh; bash -c 'git --version' )", SUBC, ['bash -c true', ['bash', '-c', 'true']]),
    ['miss-exec:git'], 'launch record: a subshell\'s in-place literal `bash -c` is not launched by a sourced file\'s earlier `bash -c` record');
  eq(hide("( . ./lib.sh; bash -c 'git --version' )", SUBC, ['true', null]),
    ['miss-exec:git'], 'launch record: control — the same with a sourced `true` (no record to take)');
  eq(hide("( . ./lib.sh; bash -c 'git --version'; : )", [...SUBC, [[':'], [], '0.1']], ['bash -c true', ['bash', '-c', 'true']], true),
    ['miss-exec:git'], 'launch record: control — the same literal `bash -c` forked, not exec\'d in place');
  eq(hide("( . ./lib.sh; bash -c 'git --version' )", SUBC, ["bash -c 'git --version'", ['bash', '-c', 'git --version']]),
    ['miss-exec:git'], 'launch record: a sourced file that runs the SAME `bash -c` first does not launch the string\'s in-place one (the last such record does)');
  // A record from the file that really did launch the process stays the file's: a pipeline stage
  // in lib.sh execs its `bash -c` in place (its own record, BASH_SOURCE ./lib.sh).
  eq(run('. ./lib.sh', [[['.', './lib.sh']]],
    ST(root, [100, 101], [101, ['bash', '-c', 'git --version']], [101, ['git', '--version']], [100, 102], [102, ['cat']]),
    `${N(100)}. ./lib.sh\n${N(101, 2, { src: './lib.sh' })}bash -c 'git --version'\n${N(102, 2, { src: './lib.sh' })}cat\n${N(101)}git --version\n`),
  [], 'launch record: control — a sourced file\'s pipeline stage that execs its own `bash -c` in place stays `script`');
  // A sourced file's call of a function named like a wrapper or shell prints a record that forks
  // nothing: it does not launch the string's later literal `env bash -c` / `bash -c`.
  for (const [fn, words] of [['env', ['env', 'bash', '-c', 'git --version']], ['bash', ['bash', '-c', 'git --version']]]) {
    const pre = fn === 'env' ? [[103, ['bash', '-c', 'git --version']], [103, ['git', '--version']]] : [[102, ['git', '--version']]];
    eq(run(`. ./lib.sh; ${fn === 'env' ? 'env ' : ''}bash -c 'git --version'; :`, [[['.', './lib.sh']], [fn === 'env' ? ['env', 'bash', '-c', 'git --version'] : ['bash', '-c', 'git --version']], [[':']]],
      ST(root, [100, 102], [102, words], ...(fn === 'env' ? [[102, 103]] : []), ...pre),
      `${N(100)}. ./lib.sh\n${N(100, 2, { src: './lib.sh' })}${fn}\n${N(100, 2, { src: './lib.sh', fn })}:\n${N(100, 2, { src: './lib.sh' })}unset -f ${fn}\n${N(100)}${fn === 'env' ? 'env ' : ''}bash -c 'git --version'\n${N(fn === 'env' ? 103 : 102)}git --version\n${N(100)}:\n`),
    ['miss-exec:git'], `launch record: a sourced file's call of a FUNCTION named \`${fn}\` does not launch the string's literal \`${fn === 'env' ? 'env bash -c' : 'bash -c'}\``);
  }
  // A record the pid printed itself speaks for it only once its exec succeeded: before a sourced
  // `exec bash …` replaced the subshell, its earlier literal commands were the string's (Codex
  // pre-steer passes 2 and 3, 2026-10-14). Their records end at that exec, the fork image's.
  for (const [what, mid] of [['a forked literal `bash -c`', null], ['a literal command after a forked `bash -c true`', 'git']]) {
    const lit = mid ? [[101, 102], [102, ['bash', '-c', 'true']], [101, 103], [103, ['git', '--version']]] : [[101, 102], [102, ['bash', '-c', 'git --version']], [102, ['git', '--version']]];
    eq(run(mid ? "( bash -c true; git --version; . ./lib.sh )" : "( bash -c 'git --version'; . ./lib.sh )",
      mid ? [[['bash', '-c', 'true'], [], '0.1'], [['.', './lib.sh'], [], '0.1']] : [[['bash', '-c', 'git --version'], [], '0.1'], [['.', './lib.sh'], [], '0.1']],
      ST(root, [100, 101], ...lit, [101, ['bash', '-c', 'true']]),
      `${N(101, 1, { sub: 1, top: 100 })}bash -c ${mid ? 'true' : "'git --version'"}\n${mid ? `${N(102, 1, { top: 102 })}true\n${N(101, 1, { sub: 1, top: 100 })}git --version\n` : `${N(102, 1, { top: 102 })}git --version\n`}`
        + `${N(101, 1, { sub: 1, top: 100 })}. ./lib.sh\n${N(101, 2, { src: './lib.sh', sub: 1, top: 100 })}exec bash -c true\n${N(101, 1, { top: 101 })}true\n`),
    ['miss-exec:git'], `launch record: a sourced \`exec bash -c\` that later replaced the subshell does not launch ${what} before it`);
  }
  // An in-place exec after the first is launched by a record an EXEC'D image printed ($$ = its pid):
  // a subshell that forked the same `bash -c 'true x'` before its own exec does not lend that record
  // to the exec'd image's later in-place one (it would cut the shell images at the wrong record).
  {
    const xt = A.parseXtrace(`${N(101, 1, { sub: 1, top: 100 })}bash -c 'true x'\n${N(102, 1, { top: 102 })}true x\n`
      + `${N(101, 1, { sub: 1, top: 100 })}bash -c 'true y; bash -c "true x"'\n${N(101, 1, { top: 101 })}true y\n${N(101, 1, { top: 101 })}bash -c 'true x'\n${N(101, 1, { top: 101 })}true x\n`);
    const st = ST(root, [100, 101], [101, 102], [102, ['bash', '-c', 'true x']], [101, ['bash', '-c', 'true y; bash -c "true x"']], [101, ['bash', '-c', 'true x']]);
    const rt = A.runtimeContext({ commands: [], opaque: [] }, 'x', tokenize);
    const launch = A.launchSources(st, xt);
    rt.attach(st, launch, xt);
    const img = A.shellImages(xt, st, rt, launch);
    eq(xt.filter((r) => r.pid === 101).map((r) => img.of.get(r)), ['101:0', '101:0', '101:1', '101:1', '101:2'],
      'launch record: a later in-place exec is cut at the record its exec\'d image printed, not at an earlier fork-image record of the same command');
  }
  // `exec -a NAME cmd …` runs cmd with argv[0] NAME: its record keys as the exec it leads to.
  eq(LS(ST(root, [100, 101], [101, ['bash', '-c', 'true b']]), `${N(101, 1, { sub: 1, top: 100 })}exec -a bash /bin/bash -c 'true b'\n${N(101, 1, { top: 101 })}true b\n`),
    { 101: 0 }, 'launch record: `exec -a NAME cmd` is the record of an exec whose argv[0] is NAME');
  // A fork that traced its own commands is never launched by a parent's record: with its own exec
  // record unmatched (here cut short, as an interleaved write leaves a long one), the launch stays
  // unresolved — a sourced call of a function of the same name in the parent does not take over
  // (Codex pre-steer pass 4, 2026-10-14, via `exec -a` before its key was fixed).
  eq(run(". ./lib.sh; unset -f bash; ( bash -c true; git --version; exec -a bash /bin/bash -c 'true b' )",
    [[['.', './lib.sh']], [['unset', '-f', 'bash']], [['bash', '-c', 'true'], [], '0.1'], [['exec', '-a', 'bash', '/bin/bash', '-c', 'true b'], [], '0.1']],
    ST(root, [100, 101], [101, 102], [102, ['bash', '-c', 'true']], [101, 103], [103, ['git', '--version']], [101, ['bash', '-c', 'true b']]),
    `${N(100, 1, { top: 100 })}. ./lib.sh\n${N(100, 2, { src: './lib.sh', top: 100 })}bash -c 'true b'\n${N(100, 2, { src: './lib.sh', fn: 'bash', top: 100 })}:\n${N(100, 1, { top: 100 })}unset -f bash\n`
      + `${N(101, 1, { sub: 1, top: 100 })}bash -c true\n${N(102, 1, { top: 102 })}true\n${N(101, 1, { sub: 1, top: 100 })}git --version\n${N(101, 1, { sub: 1, top: 100 })}exec -a bash\n${N(101, 1, { top: 101 })}true b\n`),
  ['miss-exec:git'], 'launch record: a subshell whose own exec record is unmatched is not launched by its parent\'s same-argv function call');
  eq(LS(ST(root, [100, 101], [101, ['bash', '-c', 'true b']]), `${N(101, 1, { sub: 1, top: 100 })}exec -alabel /bin/bash -c 'true b'\n${N(101, 1, { top: 101 })}true b\n`),
    {}, 'launch record: `exec -alabel` names argv[0] `label` (the `l` is NAME\'s, not the login flag): it is no record of `bash -c`');
  // A shell's records and its forks run in one order: the parent records that launch its children,
  // in clone order, only move forward. A sourced call of a function spelling the same command as a
  // later literal one is older than the record that launched the child before it, so it launches
  // nothing after (Codex pre-steer pass 5, 2026-10-14). With no earlier child the stale record is
  // first in line: the trace shows it is a function CALL (the next record runs in frame `bash`),
  // which forks nothing (pass 7).
  for (const early of [true, false]) {
    const c = `. ./lib.sh; unset -f bash; ${early ? 'bash -c true; ' : ''}bash -c 'git --version'; :`;
    eq(run(c, [[['.', './lib.sh']], [['unset', '-f', 'bash']], ...(early ? [[['bash', '-c', 'true']]] : []), [['bash', '-c', 'git --version']], [[':']]],
      ST(root, ...(early ? [[100, 101], [101, ['bash', '-c', 'true']]] : []), [100, 102], [102, ['bash', '-c', 'git --version']], [102, ['git', '--version']]),
      `${N(100, 1, { top: 100 })}. ./lib.sh\n${N(100, 2, { src: './lib.sh', top: 100 })}bash -c 'git --version'\n${N(100, 2, { src: './lib.sh', fn: 'bash', top: 100 })}:\n${N(100, 1, { top: 100 })}unset -f bash\n`
        + `${early ? `${N(100, 1, { top: 100 })}bash -c true\n${N(101, 1, { top: 101 })}true\n` : ''}${N(100, 1, { top: 100 })}bash -c 'git --version'\n${N(102, 1, { top: 102 })}git --version\n${N(100, 1, { top: 100 })}:\n`),
    ['miss-exec:git'], early ? 'launch record: a parent record older than the one that launched an earlier child launches no later child'
      : 'launch record: a sourced call of a function spelling the same command, first in line, launches nothing (the trace enters its frame)');
  }
  // A record that can exec nothing launches nothing: a lookup (`command -v` / `-V`) or a `builtin`
  // (Codex pre-steer pass 6, 2026-10-14: `command -v bash` in a sourced file became the launch
  // record of the string's later literal `bash <<< …`).
  for (const look of ['command -v bash', 'command -V bash', 'builtin -- bash', 'command command -v bash', 'builtin command -v bash']) {
    eq(run(". ./lib.sh; bash <<< 'git --version'; :", [[['.', './lib.sh']], [['bash'], [], '0'], [[':']]],
      ST(root, [100, 101], [101, ['bash']], [101, 102], [102, ['git', '--version']]),
      `${N(100, 1, { top: 100 })}. ./lib.sh\n${N(100, 2, { src: './lib.sh', top: 100 })}${look}\n${N(100, 1, { top: 100 })}bash\n${N(101, 1, { top: 101 })}git --version\n${N(100, 1, { top: 100 })}:\n`),
    ['miss-exec:git'], `launch record: a sourced \`${look}\` (it execs nothing) does not launch the string's literal \`bash <<<\``);
  }
  // The k-th in-place exec of an argv in one pid is cut at that argv's k-th exec'd-image record.
  {
    const X = 'bash -c x';
    const xt = A.parseXtrace(`${N(101, 1, { sub: 1, top: 100 })}${X}\n${N(101, 1, { top: 101 })}true one\n${N(101, 1, { top: 101 })}${X}\n`
      + `${N(101, 1, { top: 101 })}true two\n${N(101, 1, { top: 101 })}${X}\n${N(101, 1, { top: 101 })}true three\n`);
    const st = ST(root, [100, 101], [101, ['bash', '-c', 'x']], [101, ['bash', '-c', 'x']], [101, ['bash', '-c', 'x']]);
    const rt = A.runtimeContext({ commands: [], opaque: [] }, 'x', tokenize);
    const launch = A.launchSources(st, xt);
    rt.attach(st, launch, xt);
    const img = A.shellImages(xt, st, rt, launch);
    eq(xt.map((r) => img.of.get(r)), ['101:0', '101:1', '101:1', '101:2', '101:2', '101:3'],
      'launch record: three in-place execs of the same argv in one pid cut three images, each at its own record');
  }
  // A wrapper given an option bash rejects runs nothing (Codex pre-steer pass 7, 2026-10-14).
  for (const look of ['command -x bash', 'command -px bash', 'exec -z bash', 'command builtin command -x bash', 'builtin -x bash']) {
    eq(run(". ./lib.sh; bash <<< 'git --version'; :", [[['.', './lib.sh']], [['bash'], [], '0'], [[':']]],
      ST(root, [100, 101], [101, ['bash']], [101, 102], [102, ['git', '--version']]),
      `${N(100, 1, { top: 100 })}. ./lib.sh\n${N(100, 2, { src: './lib.sh', top: 100 })}${look}\n${N(100, 1, { top: 100 })}bash\n${N(101, 1, { top: 101 })}git --version\n${N(100, 1, { top: 100 })}:\n`),
    ['miss-exec:git'], `launch record: a sourced \`${look}\` (an option bash rejects) does not launch the string's literal \`bash <<<\``);
  }
  // A lone `-` is an operand (`command - x` runs a program named `-`); exec's payload is an external
  // program, never another wrapper (`exec -- command bash` execs a program named `command`).
  eq(LS(ST(root, [100, 101], [101, ['-', 'x']]), `${N(100, 1, { top: 100 })}command - x\n`), { 101: 0 }, 'launch record: `command - x` is the record of an exec of `-`');
  eq(LS(ST(root, [100, 101], [101, ['command', 'bash']]), `${N(101, 1, { sub: 1, top: 100 })}exec -- command bash\n`), { 101: 0 }, 'launch record: `exec -- command bash` is the record of an exec of `command`, not of `bash`');
  // A function named like a wrapper: its call forks nothing (the next record runs in its frame).
  for (const w of ['command', 'exec', 'builtin']) {
    const call = w === 'builtin' ? 'builtin exec bash' : `${w} bash`;
    eq(run(`. ./lib.sh; unset -f ${w}; bash <<< 'git --version'; :`, [[['.', './lib.sh']], [['unset', '-f', w]], [['bash'], [], '0'], [[':']]],
      ST(root, [100, 101], [101, ['bash']], [101, 102], [102, ['git', '--version']]),
      `${N(100, 1, { top: 100 })}. ./lib.sh\n${N(100, 2, { src: './lib.sh', top: 100 })}${call}\n${N(100, 2, { src: './lib.sh', fn: w, top: 100 })}:\n${N(100, 1, { top: 100 })}unset -f ${w}\n`
        + `${N(100, 1, { top: 100 })}bash\n${N(101, 1, { top: 101 })}git --version\n${N(100, 1, { top: 100 })}:\n`),
    ['miss-exec:git'], `launch record: a sourced call of a function named \`${w}\` does not launch the string's literal \`bash <<<\``);
  }
  // An intervening function call spelling the same command is not counted among a pid's in-place execs.
  {
    const X = 'bash -c x';
    const xt = A.parseXtrace(`${N(101, 1, { sub: 1, top: 100 })}${X}\n${N(101, 1, { top: 101 })}${X}\n${N(101, 1, { top: 101, fn: 'bash' })}:\n`
      + `${N(101, 1, { top: 101 })}true one\n${N(101, 1, { top: 101 })}${X}\n${N(101, 1, { top: 101 })}true two\n`);
    const st = ST(root, [100, 101], [101, ['bash', '-c', 'x']], [101, ['bash', '-c', 'x']]);
    const rt = A.runtimeContext({ commands: [], opaque: [] }, 'x', tokenize);
    const launch = A.launchSources(st, xt);
    rt.attach(st, launch, xt);
    const img = A.shellImages(xt, st, rt, launch);
    eq(xt.map((r) => img.of.get(r)), ['101:0', '101:1', '101:1', '101:1', '101:1', '101:2'],
      'launch record: a function call spelling the same `bash -c` is not an in-place exec of it');
  }
  // A fork that traced its own commands never takes its parent's record — here one meant for a
  // later sibling — when its own exec record is unmatched (cut short).
  eq(LS(ST(root, [100, 101], [101, ['bash', '-c', 'true b']], [100, 104], [104, ['bash', '-c', 'true b']]),
    `${N(101, 1, { sub: 1, top: 100 })}exec -a bash\n${N(100, 1, { top: 100 })}bash -c 'true b'\n`),
  { 104: 1 }, 'launch record: a traced fork with no matching record of its own takes none of its parent\'s (the later sibling keeps it)');
  // Forward order without a function call: a sourced in-place exec that failed (execfail) leaves its
  // record unclaimed; it is older than the record that launched the next child, so it launches
  // nothing after that.
  eq(run(". ./lib.sh; bash -c true; bash -c 'git --version'; :", [[['.', './lib.sh']], [['bash', '-c', 'true']], [['bash', '-c', 'git --version']], [[':']]],
    A.parseStrace([
      '100    execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
      '100    execve("/nonexistent/bash", ["/nonexistent/bash", "-c", "git --version"], 0x1 /* 3 vars */) = -1 ENOENT (No such file or directory)',
      '100    clone(child_stack=NULL, flags=SIGCHLD) = 101',
      '101    execve("/usr/bin/bash", ["bash", "-c", "true"], 0x1 /* 3 vars */) = 0',
      '100    clone(child_stack=NULL, flags=SIGCHLD) = 102',
      '102    execve("/usr/bin/bash", ["bash", "-c", "git --version"], 0x1 /* 3 vars */) = 0',
      '102    execve("/usr/bin/git", ["git", "--version"], 0x1 /* 3 vars */) = 0',
    ].join('\n')),
    `${N(100, 1, { top: 100 })}. ./lib.sh\n${N(100, 2, { src: './lib.sh', top: 100 })}shopt -s execfail\n${N(100, 2, { src: './lib.sh', top: 100 })}exec /nonexistent/bash -c 'git --version'\n`
      + `${N(100, 1, { top: 100 })}bash -c true\n${N(101, 1, { top: 101 })}true\n${N(100, 1, { top: 100 })}bash -c 'git --version'\n${N(102, 1, { top: 102 })}git --version\n${N(100, 1, { top: 100 })}:\n`),
  ['miss-exec:git'], 'launch record: a sourced in-place exec that failed launches no child cloned after a later record');
  // A shell that turned xtrace off forked children with no record, so record order no longer
  // lines up with fork order: its children are matched to none of its records — judged, never
  // excused (Codex pre-steer pass 8, 2026-10-14). No gap: the sourced not-found fork (101: no exec,
  // no record, exit 127) used up its record, so the string's literal `bash -c` gets its own (the
  // not-found row, 2026-10-14; before it, this cell pinned the residual — hidden). A log without
  // the fork's exit status (strace -qq) cannot tie it to a record: its parent's later children are
  // matched to none (judged).
  for (const [gap, exit] of [[true, true], [false, true], [false, false]]) {
    eq(run(`. ./lib.sh; ${gap ? 'set +x; set -x; ' : ''}bash -c 'git --version'; :`, [[['.', './lib.sh']], ...(gap ? [[['set', '+x']], [['set', '-x']]] : []), [['bash', '-c', 'git --version']], [[':']]],
      ST(root, [100, 101], ...(exit ? [[101, { exit: 127 }]] : []), [100, 102], [102, ['bash', '-c', 'git --version']], [102, ['git', '--version']]),
      `${N(100, 1, { top: 100 })}. ./lib.sh\n${N(100, 2, { src: './lib.sh', top: 100 })}PATH=/nonexistent bash -c 'git --version'\n${gap ? `${N(100, 1, { top: 100 })}set +x\n` : ''}`
        + `${N(100, 1, { top: 100 })}bash -c 'git --version'\n${N(102, 1, { top: 102 })}git --version\n${N(100, 1, { top: 100 })}:\n`),
    ['miss-exec:git'], gap ? 'launch record: after a shell turns xtrace off, none of its records launches its children'
      : exit ? 'launch record: a sourced not-found fork (no exec, exit 127) uses up its record — the string\'s literal `bash -c` is judged'
        : 'launch record: a fork with no exec, no record and no exit status in the log leaves its parent\'s later children judged');
  }
  // A fork whose PATH lookup failed (not-found row, 2026-10-14): bash's child never execs and exits
  // 127 with no record, or runs command_not_found_handle (its first record in that frame). It takes
  // its parent's next unclaimed record of a command bash looks up — never a builtin, a reserved
  // word, a path, an `exec` or a function call. LS: pid → record index.
  {
    const P = { top: 100 };
    const L2 = { src: './lib.sh', top: 100 };
    const H = { src: './lib.sh', fn: 'command_not_found_handle', top: 100 };
    const ENV = ['env', 'bash', '-c', 'git --version'];
    const lit = `${N(100, 1, P)}env bash -c 'git --version'\n${N(100, 1, P)}:\n`;
    // parseStrace reads each process's exit status; a killed process, or one with no line, has none.
    const st = A.parseStrace(['100    execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
      '100    clone(child_stack=NULL, flags=SIGCHLD) = 101', '101    +++ exited with 127 +++',
      '100    clone(child_stack=NULL, flags=SIGCHLD) = 102', '102    +++ killed by SIGKILL +++',
      '100    clone(child_stack=NULL, flags=SIGCHLD) = 103', '100    +++ exited with 0 +++'].join('\n'));
    eq([st.root, ...[100, 101, 102, 103].map((p) => st.procs.get(p).exit)], [100, 0, 127, null, null],
      'strace: `+++ exited with N +++` is the process\'s exit status; a killed process and one with no line have none');
    eq(LS(ST(root, [100, 101], [101, { exit: 127 }], [100, 102], [102, ENV]),
      `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}echo hi\n${N(100, 2, L2)}cd .\n${N(100, 2, L2)}PATH=/nonexistent env bash -c 'git --version'\n${lit}`,
      'hi\n./lib.sh: line 3: env: command not found\n'),
    { 101: 3, 102: 4 }, 'launch record: a not-found fork takes the parent\'s next record of a looked-up command, past `.`, `echo` and `cd`');
    // The brief's own shape through compare, with bash's stderr line: the string's literal is judged,
    // and so is the control whose sourced not-found fork runs `bash -c true`.
    for (const [what, body] of [['the same argv', "'git --version'"], ['operand `true` (control)', 'true']]) {
      eq(run(". ./lib.sh; env bash -c 'git --version'; :", [[['.', './lib.sh']], [ENV], [[':']]],
        ST(root, [100, 101], [101, { exit: 127 }], [100, 102], [102, ENV], [102, 103], [103, ['bash', '-c', 'git --version']], [103, ['git', '--version']]),
        `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}PATH=/nonexistent env bash -c ${body}\n${N(100, 1, P)}env bash -c 'git --version'\n${N(103, 1, { top: 103 })}git --version\n${N(100, 1, P)}:\n`,
        './lib.sh: line 1: env: command not found\n'),
      ['miss-exec:git'], `launch record: the string's literal \`env bash -c\` after a sourced not-found \`env bash -c\` of ${what} is judged`);
    }
    // Unwrapped by `command` / `builtin command` (they look the command up all the same).
    for (const w of ['command', 'builtin command']) {
      eq(LS(ST(root, [100, 101], [101, { exit: 127 }], [100, 102], [102, ENV]),
        `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}PATH=/nonexistent ${w} env bash -c 'git --version'\n${lit}`),
      { 101: 1, 102: 2 }, `launch record: a not-found fork's record can be \`${w} env …\``);
    }
    // Never an `exec` (execfail: no fork, the shell stays) or a path (exec'd as given: a failed execve).
    for (const [what, rec] of [['an `exec` the shell survived (execfail)', 'exec nosuch-x'], ['a path', './nosuch-x']]) {
      eq(LS(ST(root, [100, 101], [101, { exit: 127 }], [100, 102], [102, ENV]),
        `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}${rec}\n${N(100, 2, L2)}PATH=/nonexistent env bash -c 'git --version'\n${lit}`),
      { 101: 2, 102: 3 }, `launch record: a not-found fork never takes ${what}`);
    }
    // A fork that never exec'd, printed nothing and exited 1 is a failed redirection — of a command
    // (`env … < /nonexistent`, its record used up) or of a `( < /nonexistent )` subshell (none):
    // the parent's later children take none of its records. One that exited 0 (`( > f )`) used up
    // nothing, so the string's literal keeps its record; one that printed a record of its own (a
    // `( nosuch )` subshell) launched itself.
    eq(LS(ST(root, [100, 101], [101, { exit: 1 }], [100, 102], [102, ENV]),
      `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}env bash -c 'git --version'\n${lit}`),
    {}, 'launch record: after a fork that exited 1 without exec or record (a failed redirection), the parent\'s later children take none of its records');
    for (const [what, rec] of [['exited 0 (`( > f )`)', ''], ['printed a record of its own', `${N(101, 1, { sub: 1, top: 100 })}nosuch-x\n`]]) {
      eq(LS(ST(root, [100, 101], [101, { exit: rec ? 127 : 0 }], [100, 102], [102, ENV], [100, 103], [103, ENV]),
        `${rec}${N(100, 1, P)}x=y\n${N(100, 1, P)}env bash -c 'git --version'\n${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}env bash -c 'git --version'\n`),
      { 102: rec ? 2 : 1, 103: rec ? 4 : 3 }, `launch record: a fork with no exec that ${what} takes no record of its parent's`);
    }
    // stderr corroborates, never picks: a not-found fork is tied to the parent's first candidate only
    // when bash's `<name>: command not found` names it. A function whose body forks and traces
    // nothing (`nullfn(){ > f; }`) prints a call record functionCalls cannot see; stderr names `env`,
    // not `nullfn`, so the parent's later children take none (judged).
    for (const [err, want, what] of [
      ['./lib.sh: line 1: env: command not found\n', {}, 'stderr names another command'],
      ['./lib.sh: line 1: anullfn: command not found\n', {}, 'stderr names a longer name ending in it'],
      ['', {}, 'stderr is empty (`2>/dev/null`)'],
      [null, { 101: 1, 102: 2 }, 'control — stderr not read: taken, and the literal gets the file\'s record (the hide)'],
      ['./lib.sh: line 1: nullfn: command not found\n', { 101: 1, 102: 2 }, 'control — stderr names it (a printed line can mislead, never more than no veto)'],
    ]) {
      eq(LS(ST(root, [100, 101], [101, { exit: 127 }], [100, 102], [102, ENV]),
        `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}nullfn\n${N(100, 2, L2)}PATH=/nonexistent env bash -c 'git --version'\n${lit}`, err),
      want, `launch record: a not-found fork's first candidate record, when ${what}`);
    }
    // A record-less fork that exits 127 having forked a child is no failed lookup (close review round 1,
    // 2026-10-14): `( $(PATH=/nonexistent env) )` — the subshell (101) runs an empty command and keeps
    // its substitution's (102) 127. Before, it took the string's literal record; now its shell's later
    // children take none.
    eq(LS(ST(root, [100, 101], [101, 102], [102, { exit: 127 }], [101, { exit: 127 }], [100, 103], [103, ENV]),
      `${N(100, 1, P)}. ./lib.sh\n${N(102, 3, { src: './lib.sh', sub: 2, top: 100 })}PATH=/nonexistent env\n${lit}`, './lib.sh: line 1: env: command not found\n'),
    {}, 'launch record: a record-less fork that exited 127 after forking a child of its own takes no record, and its shell\'s later children none');
    // An empty command name is looked up and fails like any other: its fork takes the `''` record.
    eq(LS(ST(root, [100, 101], [101, { exit: 127 }], [100, 102], [102, { exit: 127 }], [100, 103], [103, ENV]),
      `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}''\n${N(100, 2, L2)}PATH=/nonexistent env true\n${lit}`,
      './lib.sh: line 1: : command not found\n./lib.sh: line 1: env: command not found\n'),
    { 101: 1, 102: 2, 103: 3 }, 'launch record: a not-found fork of an empty command name takes the `\'\'` record, not the next one');
    // Forward only: a not-found fork never takes a record older than one a sibling already took (here
    // a record no fork took at all).
    eq(LS(ST(root, [100, 102], [102, ['cat', 'f']], [100, 103], [103, { exit: 127 }], [100, 104], [104, ENV]),
      `${N(100, 1, P)}env bash -c true\n${N(100, 1, P)}cat f\n${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}PATH=/nonexistent env bash -c 'git --version'\n${lit}`),
    { 102: 1, 103: 3, 104: 4 }, 'launch record: a not-found fork takes no record older than the last one its parent\'s children took');
    // A parent that turned xtrace off: its not-found fork takes nothing (nor does any child).
    eq(LS(ST(root, [100, 101], [101, { exit: 127 }], [100, 102], [102, ENV]),
      `${N(100, 1, P)}set +x\n${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}PATH=/nonexistent env bash -c 'git --version'\n${lit}`),
    {}, 'launch record: a not-found fork of a shell whose trace may have stopped takes no record');
    // Its parent must be a bash image: a subshell (101) that exec'd `make` printed `nosuch-x` before.
    eq(LS(ST(root, [100, 101], [101, ['make']], [101, 102], [102, { exit: 127 }]), `${N(101, 1, { sub: 1, top: 100 })}nosuch-x\n`),
      {}, 'launch record: a no-exec 127 child of a program (not bash) takes none of the records its pid printed as bash');
    // command_not_found_handle: the child's first record is in that frame, whatever it exits.
    eq(LS(ST(root, [100, 101], [101, { exit: 0 }], [100, 102], [102, ENV]),
      `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}PATH=/nonexistent env bash -c 'git --version'\n${N(101, 2, H)}:\n${N(100, 2, L2)}unset -f command_not_found_handle\n${lit}`),
    { 101: 1, 102: 4 }, 'launch record: a fork that ran command_not_found_handle takes its parent\'s record of the command');
    // A hook that execs runs in place: its own record launched that exec, and the parent's record is
    // used up all the same.
    eq(LS(ST(root, [100, 101], [101, ['true']], [100, 102], [102, ENV]),
      `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}PATH=/nonexistent env bash -c 'git --version'\n${N(101, 2, H)}exec /bin/true\n${N(100, 2, L2)}unset -f command_not_found_handle\n${lit}`),
    { 101: 2, 102: 4 }, 'launch record: a command_not_found_handle that execs is launched by its own record, and uses up its parent\'s');
    // Which record it was is unknown — the parent's later children take none (judged):
    // its own call of command_not_found_handle forked a subshell (a frame of that name in the parent);
    eq(LS(ST(root, [100, 101], [101, { exit: 0 }], [100, 102], [102, ENV], [100, 103], [103, ENV]),
      `${N(100, 1, P)}command_not_found_handle\n${N(101, 1, { fn: 'command_not_found_handle', sub: 1, top: 100 })}:\n${N(100, 1, { fn: 'command_not_found_handle', top: 100 })}:\n`
        + `${N(100, 1, P)}env bash -c 'git --version'\n${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}env bash -c 'git --version'\n`),
    {}, 'launch record: a subshell forked inside the parent\'s own command_not_found_handle call takes no record, and the parent\'s later children none');
    // a shell ran `enable` (a builtin may be a program now: `PATH=/nonexistent echo` forks);
    eq(LS(ST(root, [100, 101], [101, { exit: 127 }], [100, 102], [102, { exit: 127 }], [100, 103], [103, ENV]),
      `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}enable -n echo\n${N(100, 2, L2)}PATH=/nonexistent echo hi\n${N(100, 2, L2)}PATH=/nonexistent env bash -c 'git --version'\n${N(100, 1, P)}enable echo\n${lit}`),
    {}, 'launch record: after an `enable`, a not-found fork\'s record is unknown — the parent\'s later children take none');
    // its first candidate names a function some record ran in (a call functionCalls missed: the
    // body only forks a subshell), even with stderr naming it. Through compare: the string's
    // literal `env bash -c` is judged.
    const FX = `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}nosuchfn\n${N(101, 2, { src: './lib.sh', fn: 'nosuchfn', sub: 1, top: 100 })}:\n`
      + `${N(100, 2, L2)}PATH=/nonexistent env bash -c 'git --version'\n${N(100, 2, L2)}unset -f nosuchfn\n${N(100, 1, P)}env bash -c 'git --version'\n${N(104, 1, { top: 104 })}git --version\n${N(100, 1, P)}:\n`;
    eq(run(". ./lib.sh; env bash -c 'git --version'; :", [[['.', './lib.sh']], [ENV], [[':']]],
      ST(root, [100, 101], [101, { exit: 0 }], [100, 102], [102, { exit: 127 }], [100, 103], [103, ENV], [103, 104], [104, ['bash', '-c', 'git --version']], [104, ['git', '--version']]), FX,
      './lib.sh: line 1: nosuchfn: command not found\n'),
    ['miss-exec:git'], 'launch record: a not-found fork whose first candidate record names a function (a missed call) leaves the parent\'s later children judged');
    // A function call it skips; the file's own later fork stays the file's (control, `script`).
    eq(run('. ./lib.sh; :', [[['.', './lib.sh']], [[':']]],
      ST(root, [100, 101], [101, { exit: 127 }], [100, 102], [102, ENV], [102, 103], [103, ['bash', '-c', 'git --version']], [103, ['git', '--version']]),
      `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}f\n${N(100, 2, { src: './lib.sh', fn: 'f', top: 100 })}:\n${N(100, 2, L2)}PATH=/nonexistent env bash -c 'git --version'\n`
        + `${N(100, 2, L2)}env bash -c 'git --version'\n${N(103, 1, { top: 103 })}git --version\n${N(100, 1, P)}:\n`, './lib.sh: line 2: env: command not found\n'),
    [], 'launch record: control — a not-found fork skips a function call, and the file\'s later same-argv fork stays `script`');
    // Forward order: once the not-found fork took its record, an older unclaimed one (an `exec` the
    // shell survived) launches nothing after it.
    eq(run(". ./lib.sh; env bash -c 'git --version'; :", [[['.', './lib.sh']], [ENV], [[':']]],
      A.parseStrace([
        '100    execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
        '100    execve("/nonexistent/env", ["/nonexistent/env", "bash", "-c", "git --version"], 0x1 /* 3 vars */) = -1 ENOENT (No such file or directory)',
        '100    clone(child_stack=NULL, flags=SIGCHLD) = 101',
        '101    +++ exited with 127 +++',
        '100    clone(child_stack=NULL, flags=SIGCHLD) = 102',
        '102    execve("/usr/bin/env", ["env", "bash", "-c", "git --version"], 0x1 /* 3 vars */) = 0',
        '102    clone(child_stack=NULL, flags=SIGCHLD) = 103',
        '103    execve("/usr/bin/bash", ["bash", "-c", "git --version"], 0x1 /* 3 vars */) = 0',
        '103    execve("/usr/bin/git", ["git", "--version"], 0x1 /* 3 vars */) = 0',
      ].join('\n')),
      `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}shopt -s execfail\n${N(100, 2, L2)}exec /nonexistent/env bash -c 'git --version'\n${N(100, 2, L2)}nosuch-x\n`
        + `${N(100, 1, P)}env bash -c 'git --version'\n${N(103, 1, { top: 103 })}git --version\n${N(100, 1, P)}:\n`,
      './lib.sh: line 2: exec: /nonexistent/env: cannot execute: No such file or directory\n./lib.sh: line 3: nosuch-x: command not found\n'),
    ['miss-exec:git'], 'launch record: a not-found fork moves its parent\'s records forward — an older unclaimed same-argv record launches nothing after it');
  }
  // The trace stops other ways too: `set` / `shopt` behind `builtin` or `command [-p]`, a
  // redirection-only `exec` (it can move fd 247; xtrace prints no redirections), BASH_XTRACEFD
  // named at all (close review round 1, 2026-10-14: a DEBUG trap's `builtin set +x` hid git).
  // Control: `command -v set +x` only looks `set` and `+x` up — no gap, so the sourced file's own
  // fork after it is still launched by the file's record (`script`). (Before the descendant bound,
  // function-call row 2026-10-14, the control was a sourced record no fork took, first in line and
  // hiding the string's literal: a child that prints a record now places its launch record exactly,
  // so that literal is judged with or without a gap.)
  // words: the xtrace record; ex: the extractor's view (it unwraps `builtin` / `command`).
  for (const [text, words, gap, ex = words] of [
    ['builtin set +x', ['builtin', 'set', '+x'], true, ['set', '+x']],
    ['command -p set +x', ['command', '-p', 'set', '+x'], true, ['set', '+x']],
    ['command builtin shopt -uo xtrace', ['command', 'builtin', 'shopt', '-uo', 'xtrace'], true, ['shopt', '-uo', 'xtrace']],
    ['exec 247>/dev/null', ['exec'], true],
    ['unset BASH_XTRACEFD', ['unset', 'BASH_XTRACEFD'], true],
    ['command -v set +x', ['command', '-v', 'set', '+x'], false],
  ]) {
    eq(run(`${text}; . ./lib.sh; :`, [[ex], [['.', './lib.sh']], [[':']]],
      ST(root, [100, 102], [102, ['bash', '-c', 'git --version']], [102, ['git', '--version']]),
      `${N(100, 1, { top: 100 })}${words.join(' ')}\n${N(100, 1, { top: 100 })}. ./lib.sh\n${N(100, 2, { src: './lib.sh', top: 100 })}bash -c 'git --version'\n`
        + `${N(102, 1, { top: 102 })}git --version\n${N(100, 1, { top: 100 })}:\n`),
    gap ? ['miss-exec:git'] : [], `launch record: \`${text}\` ${gap ? 'can stop the trace — its shell\'s records launch none of its children' : 'is a lookup that runs nothing — no gap'}`);
  }
  // Inside function F, a record running F calls F again (bash finds the function first).
  eq(run(". ./lib.sh; unset -f bash; bash <<< 'git --version'; :", [[['.', './lib.sh']], [['unset', '-f', 'bash']], [['bash'], [], '0'], [[':']]],
    ST(root, [100, 101], [101, ['bash']], [101, 102], [102, ['git', '--version']]),
    `${N(100, 1, { top: 100 })}. ./lib.sh\n${N(100, 2, { src: './lib.sh', top: 100 })}bash go\n${N(100, 2, { src: './lib.sh', fn: 'bash', top: 100 })}bash\n${N(100, 2, { src: './lib.sh', fn: 'bash', top: 100 })}:\n`
      + `${N(100, 1, { top: 100 })}unset -f bash\n${N(100, 1, { top: 100 })}bash\n${N(101, 1, { top: 101 })}git --version\n${N(100, 1, { top: 100 })}:\n`),
  ['miss-exec:git'], 'launch record: a recursive call of a sourced function named `bash` launches nothing');

  // --- a function call no caller record shows (function-call row, 2026-10-14) ---
  {
    const P = { top: 100 };
    const L2 = { src: './lib.sh', top: 100 };
    const F2 = (fn) => ({ src: './lib.sh', fn, top: 100 });
    const ENV = ['env', 'bash', '-c', 'git --version'];
    const kid = [[100, 102], [102, ENV], [102, ['bash', '-c', 'git --version']], [102, ['git', '--version']]];
    const ex = [[['.', './lib.sh']], [ENV], [[':']]];
    const TB2 = (st, xt, stderr = null) => { const x = A.parseXtrace(xt); return { x, t: A.attribution(st, x, stderr) }; };
    // [indices functionCalls reads as calls, those of them it reads as ambiguous recursive records]
    const callIdx = (st, xt) => { const { x, t } = TB2(st, xt); const at = (s = new Set()) => x.map((r, i) => (s.has(r) ? i : -1)).filter((i) => i >= 0); return [at(t.calls), at(t.calls.ambiguous)]; };
    // The descendant bound: a body that forks nothing and traces nothing (`env(){ > f; }`) leaves its
    // call record in the queue; the literal's child printed a record, so its launch record is the
    // parent's last one before that — the literal — and git is judged.
    const NULLFN = `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}env bash -c 'git --version'\n${N(100, 2, L2)}unset -f env\n${N(100, 1, P)}env bash -c 'git --version'\n`;
    eq(run(". ./lib.sh; env bash -c 'git --version'; :", ex, ST(root, ...kid), `${NULLFN}${N(102, 1, { top: 102 })}git --version\n${N(100, 1, P)}:\n`),
      ['miss-exec:git'], 'function call: a sourced call whose body forks and traces nothing lends no record to the literal whose child printed one (descendant bound)');
    eq(LS(ST(root, ...kid), `${NULLFN}${N(102, 1, { top: 102 })}git --version\n${N(100, 1, P)}:\n`), { 102: 3 },
      'function call: the descendant bound takes the parent\'s last record before the child\'s first one');
    // A body that only forks (`env(){ ( : ); }`): its subshell's record sits between the call and the
    // literal, and the bound still reads the parent's last record before the child's own.
    eq(LS(ST(root, [100, 101], [101, { exit: 0 }], ...kid),
      `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}env bash -c 'git --version'\n${N(101, 2, { src: './lib.sh', fn: 'env', sub: 1, top: 100 })}:\n${N(100, 2, L2)}unset -f env\n${N(100, 1, P)}env bash -c 'git --version'\n${N(102, 1, { top: 102 })}git --version\n`),
    { 102: 4 }, 'function call: the descendant bound passes over a fork-only call\'s record');
    // Only the child's OWN records bound it: a process it started can outlive it (a `( … ) &` in its
    // shell, a process substitution) and print after the parent moved on (second adversarial pass).
    eq(LS(ST(root, [100, 102], [102, ENV], [102, 103], [103, ['bash', '-c', 'git --version']], [103, ['git', '--version']]), `${NULLFN}${N(103, 1, { top: 103 })}git --version\n${N(100, 1, P)}:\n`),
      { 102: 1 }, 'function call: a record only a process the child started printed does not bound it (the queue answers)');
    // Residual: a child that prints nothing still takes the queue's first record.
    eq(LS(ST(root, [100, 102], [102, ['env', 'git', '--version']], [102, ['git', '--version']]),
      `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}env git --version\n${N(100, 2, L2)}unset -f env\n${N(100, 1, P)}env git --version\n${N(100, 1, P)}:\n`), { 102: 1 },
      'function call: residual — with no record of the child\'s own, a null-body call record is still first in line');
    // The bound's last record not in the queue (another argv, a call, already taken): no record launched it.
    {
      const { t } = TB2(ST(root, ...kid), `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}env bash -c 'git --version'\n${N(100, 1, P)}x=y\n${N(102, 1, { top: 102 })}git --version\n`);
      eq([t.launch.has(102), t.unresolved.get(102)], [false, { why: 'none' }], 'function call: the parent\'s last record before the child\'s first is another argv — the child takes no record (judged)');
    }
    // Control: the file's own later fork after a null-body call stays the file's (`script`).
    eq(run('. ./lib.sh; :', [[['.', './lib.sh']], [[':']]], ST(root, ...kid),
      `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}env bash -c 'git --version'\n${N(100, 2, L2)}unset -f env\n${N(100, 2, L2)}env bash -c 'git --version'\n${N(102, 1, { top: 102 })}git --version\n${N(100, 1, P)}:\n`),
      [], 'function call: control — after a sourced null-body call, the file\'s own later same-argv fork stays `script`');
    // The recursion reading after an `unset` of the name since its last traced call is AMBIGUOUS: the
    // function may be gone (`rec-unset-hide`, Codex pre-steer pass 1 of the attribution-table run) or
    // not (a bare `unset` that removed a variable, a failed `unset`, a re-definition — the second
    // adversarial pass: reading it as the program hid git nine ways).
    // REC(u, g): lib.sh calls `env`, whose body runs `u` (inside a function `g` it calls, when given)
    // and then `PATH=/x env bash -c …` — the recursive-looking record, index 3 (4 through `g`).
    const REC = (u, g = null) => `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}env\n`
      + `${g ? `${N(100, 2, F2('env'))}${g}\n${N(100, 2, F2(g))}` : N(100, 2, F2('env'))}${u}\n${N(100, 2, F2('env'))}PATH=/x env bash -c 'git --version'\n`;
    for (const [u, want, what] of [
      ['unset -f env', [[1, 3], [3]], '`unset -f env` makes it ambiguous'],
      ['unset env', [[1, 3], [3]], 'a bare `unset env` makes it ambiguous (it may have removed a variable)'],
      ['builtin unset -f env', [[1, 3], [3]], '`builtin unset -f env` makes it ambiguous'],
      ['unset -fv env', [[1, 3], [3]], 'an `unset` bash rejects (`-fv`) makes it ambiguous too'],
      ['unset -v env', [[1, 3], []], 'control — `unset -v env` (a variable only) keeps it a call'],
      ['unset -f other', [[1, 3], []], 'control — an `unset` of another name keeps it a call'],
    ]) eq(callIdx(ST(root), REC(u)), want, `function call: recursion reading — ${what}`);
    eq(callIdx(ST(root), REC('unset -f env', 'g')), [[1, 2, 4], [4]], 'function call: recursion reading — an `unset -f env` in a function the body called makes it ambiguous');
    eq(callIdx(ST(root), `${REC('unset -f env')}${N(100, 2, F2('env'))}env\n`), [[1, 3, 4], [3, 4]],
      'function call: recursion reading — it stays ambiguous after the unset (a re-definition traces nothing)');
    eq(callIdx(ST(root), `${REC('unset -f env')}${N(100, 2, L2)}env\n${N(100, 2, F2('env'))}env bash -c 'git --version'\n`), [[1, 3, 4, 5], [3]],
      'function call: recursion reading — a later traced call of the name makes it a call again');
    // A fork inherits its parent's functions: the parent's unset before the fork's first record.
    eq(callIdx(ST(root, [100, 101]), `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}env\n${N(100, 2, F2('env'))}unset -f env\n${N(101, 2, { src: './lib.sh', fn: 'env', sub: 1, top: 100 })}env bash -c 'git --version'\n`),
      [[1, 3], [3]], 'function call: recursion reading — a subshell forked after its parent\'s `unset -f env` reads it ambiguous');
    eq(callIdx(ST(root, [100, 101]), `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}env\n${N(100, 2, F2('env'))}:\n${N(101, 2, { src: './lib.sh', fn: 'env', sub: 1, top: 100 })}env bash -c 'git --version'\n`),
      [[1, 3], []], 'function call: recursion reading — control: a subshell of a function never unset calls it');
    // launchPass: an ambiguous record next in a child's queue with no record order to place it — the
    // tie is unknown and the parent's later children take none: the string's literal is judged
    // (`rec-unset-hide`: the self-unsetting function's no-op `d/env` fork prints nothing).
    {
      const xt = `${REC('unset -f env')}${N(100, 1, P)}env bash -c 'git --version'\n${N(103, 1, { top: 103 })}git --version\n${N(100, 1, P)}:\n`;
      const st = ST(root, [100, 102], [102, ['env', 'bash', '-c', 'git --version']], [100, 103], [103, ENV], [103, ['bash', '-c', 'git --version']], [103, ['git', '--version']]);
      eq(run(". ./lib.sh; env bash -c 'git --version'; :", ex, st, xt), ['miss-exec:git'], 'function call: an ambiguous recursive record next in line leaves its parent\'s later children judged');
      const { t } = TB2(st, xt);
      eq([t.launch.has(102), t.unresolved.get(102), t.launch.has(103)], [false, { why: 'lost', by: { pid: 102, why: 'recursion' } }, false],
        'function call: the child next in line for an ambiguous record takes none, cause `recursion`');
    }
    // ... and one the child's own record places (the bound) is its launch record: a self-unsetting
    // function's own fork is the file's (HEAD: read as a call, its child had no record and was judged
    // — a false `miss-exec:git`).
    eq(run('. ./lib.sh; :', [[['.', './lib.sh']], [[':']]], ST(root, ...kid),
      `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}env\n${N(100, 2, F2('env'))}unset -f env\n${N(100, 2, F2('env'))}env bash -c 'git --version'\n${N(102, 1, { top: 102 })}git --version\n${N(100, 1, P)}:\n`),
      [], 'function call: a sourced function that unset itself launches its own `env bash -c` (`script`)');
  }
  // --- the attribution table (attribution-table row, 2026-10-14) ---
  // One table per case: launch records, in-place records, shell images, record times, unresolved ties.
  const TB = (st, xt, stderr = null) => { const x = A.parseXtrace(xt); return { x, t: A.attribution(st, x, stderr) }; };
  // Two questions, two rules: who launched a fork (a function-call record launches nothing) and where
  // its fork image ended (after its last fork-image record of its exec's argv, a call record too).
  // A function that unset itself execs for real while functionCalls reads its record as a recursive
  // call: the cut there keeps the exec'd shell from inheriting the fork image's runtime functions
  // (Codex pre-steer pass 1, 2026-10-14: cutting only at the launch record excused a literal git).
  {
    const { x, t } = TB(ST(root, [100, 101], [101, ['bash', '-c', 'x']]),
      `${N(101, 1, { sub: 1, top: 100 })}bash -c x\n${N(101, 1, { sub: 1, top: 100, fn: 'bash' })}:\n${N(101, 1, { top: 101 })}true\n`);
    eq([x.map((r) => t.images.of.get(r)), t.images.parent('101:0'), t.launch.has(101), t.unresolved.get(101)], [['101:0', '101:1', '101:1'], '100:0', false, { why: 'own-unmatched' }],
      'attribution: a fork\'s own call record of its exec\'s argv launches nothing (unresolved) but still ends its fork image');
  }
  // An in-place exec's record is the one whose command spells its argv word for word: `exec -a NAME
  // bash -c …` in place has none (cut nowhere), so the shell it starts is not read as launched by the
  // string — shellRuntime reads a shell's name from argv[0], and keyed by NAME, `dash -c "$(cat f)";
  // exec -a dash bash -c 'git --version'` read the literal bash as the runtime dash carrier (pass 1).
  {
    const st = A.parseStrace([
      '100    execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
      '100    clone(child_stack=NULL, flags=SIGCHLD) = 101',
      '101    execve("/usr/bin/bash", ["bash", "-c", "y"], 0x1 /* 3 vars */) = 0',
      '101    execve("/usr/bin/bash", ["foo", "-c", "true y"], 0x1 /* 3 vars */) = 0',
    ].join('\n'));
    const { x, t } = TB(st, `${N(101, 1, { sub: 1, top: 100 })}bash -c y\n${N(101, 1, { top: 101 })}true x\n`
      + `${N(101, 1, { top: 101 })}exec -a foo bash -c 'true y'\n${N(101, 1, { top: 101 })}true y\n`);
    eq([x.map((r) => t.images.of.get(r)), t.inPlaceRecord(101, st.procs.get(101).execs[1])], [['101:0', '101:1', '101:1', '101:1'], null],
      'attribution: an in-place `exec -a NAME bash -c …` has no in-place record — its argv[0] is not the command its record runs');
  }
  // …and a record that runs the same program with other words is not it (`bash -c y` is no record of an
  // in-place `bash -c x`).
  {
    const st = ST(root, [100, 101], [101, ['bash', '-c', 'a']], [101, ['bash', '-c', 'x']]);
    const { t } = TB(st, `${N(101, 1, { sub: 1, top: 100 })}bash -c a\n${N(101, 1, { top: 101 })}bash -c y\n`);
    eq(t.inPlaceRecord(101, st.procs.get(101).execs[1]), null, 'attribution: an in-place exec\'s record spells its whole argv, not only its head');
  }
  // Nor has an external wrapper the string's shell exec'd in place (`timeout 5 bash -c …`) an in-place
  // record: it runs nothing decode names. The -c shell it FORKS was launched by the wrapper run's keyed
  // record, the one an in-place `exec env bash -c …` takes (exec-timeout row, 2026-10-21; this cell read
  // null before, flipped by the operator's ruling "Flip them (Recommended)"): the walk from the shell
  // reaches the wrapper's exec and reads its run's sure tie. Through a run of two wrappers too (`nice
  // timeout 5 bash -c …`: the run's first wrapper's record), and not for a run that opens a fork (its
  // fork's launch record, as before).
  {
    const { x, t } = TB(ST(root, [100, ['timeout', '5', 'bash', '-c', 'true']], [100, 101], [101, ['bash', '-c', 'true']]),
      `${N(100, 1, { top: 100 })}timeout 5 bash -c true\n${N(101, 1, { top: 101 })}true\n`);
    eq([x.indexOf(t.launchRecordOf(101)), t.inPlaceRecord(100, t.st.procs.get(100).execs[1])], [0, null],
      'attribution: a -c shell an in-place `timeout` forked is launched by the wrapper\'s keyed record (the wrapper has no in-place record)');
    const n = TB(ST(root, [100, ['nice', 'timeout', '5', 'bash', '-c', 'true']], [100, ['timeout', '5', 'bash', '-c', 'true']], [100, 101], [101, ['bash', '-c', 'true']]),
      `${N(100, 1, { top: 100 })}nice timeout 5 bash -c true\n${N(101, 1, { top: 101 })}true\n`);
    eq(n.x.indexOf(n.t.launchRecordOf(101)), 0, 'attribution: a -c shell the second wrapper of an in-place run forked (`nice timeout 5 bash -c …`) is launched by the run\'s first wrapper\'s record');
    const f = TB(ST(root, [100, 101], [101, ['timeout', '5', 'bash', '-c', 'true']], [101, 102], [102, ['bash', '-c', 'true']]),
      `${N(101, 1, { top: 100 })}timeout 5 bash -c true\n${N(102, 1, { top: 102 })}true\n${N(100, 1, { top: 100 })}:\n`);
    eq([f.x.indexOf(f.t.launchRecordOf(102)), f.t.launchRecordOf(102) === f.t.launch.get(101)], [0, true],
      'attribution: control — a -c shell a forked `timeout` forked is launched by the fork\'s own launch record');
  }
  // Record time: the exec that ended the image that printed the record; in a pid's last image, the
  // pid's first exec of a program that is no shell (none: Infinity).
  {
    const st = ST(root, [100, 101], [101, ['bash', '-c', 'true; git --version']], [101, ['git', '--version']]);
    const x = A.parseXtrace(`${N(100, 1, { top: 100 })}bash -c 'true; git --version'\n${N(101, 1, { top: 101 })}true\n${N(101, 1, { top: 101 })}git --version\n`);
    const t = A.attribution(st, x);
    eq([t.recordTime(x[1]) === st.procs.get(101).execs[1].at, t.recordTime(x[0]) === Infinity], [true, true],
      'attribution: a record in its pid\'s last image is judged at that pid\'s first exec of a program; the root shell\'s, with none, at Infinity');
  }
  // In a pid's last image, never at an exec from before that image opened (coproc-true row,
  // 2026-10-14): a coproc's `env` execs `bash -c true` in place, and the `true` that bash prints is
  // judged after env — at the next program the pid execs, else Infinity — not at env's exec, where
  // the pid's own record had not spoken yet and the `true` read as the string's. The bash env exec'd
  // is an image of its own (wrapper-stdin row, 2026-10-14): `101:1` is env's, empty; `101:2` the bash's.
  {
    const st = ST(root, [100, 101], [101, ['env', 'bash', '-c', 'true']], [101, ['bash', '-c', 'true']]);
    const x = A.parseXtrace(`${N(101, 2, { src: './lib.sh', sub: 1, top: 100 })}env bash -c true\n${N(101, 1, { top: 101 })}true\n`);
    const t = A.attribution(st, x);
    eq([t.images.of.get(x[1]), t.recordTime(x[0]) === st.procs.get(101).execs[0].at, t.recordTime(x[1]) === Infinity], ['101:2', true, true],
      'attribution: a record in its pid\'s last image is never judged at an exec from before that image opened (the coproc\'s `env`): Infinity');
    const st2 = ST(root, [100, 101], [101, ['env', 'bash', '-c', 'true; x']], [101, ['bash', '-c', 'true; x']], [101, ['git', '--version']]);
    const x2 = A.parseXtrace(`${N(101, 2, { src: './lib.sh', sub: 1, top: 100 })}env bash -c 'true; x'\n${N(101, 1, { top: 101 })}true\n`);
    const t2 = A.attribution(st2, x2);
    eq(t2.recordTime(x2[1]) === st2.procs.get(101).execs[2].at, true,
      'attribution: the same image is still bounded by the first program the pid execs after it opened (here an unrecorded in-place git)');
    // The image that opened LAST, not the pid's first: env, bash, env, bash, then a `bash -c true` that
    // bash runs in place (its own record: a cut) opens a fifth image (each env and each bash it exec'd
    // opens one) — judged after it, never at the second env, which ran inside the image before.
    const st3 = ST(root, [100, 101], [101, ['env', 'bash', '-c', 'a']], [101, ['bash', '-c', 'a']], [101, ['env', 'bash', '-c', 'b']], [101, ['bash', '-c', 'b']], [101, ['bash', '-c', 'true']]);
    const x3 = A.parseXtrace(`${N(101, 2, { src: './lib.sh', sub: 1, top: 100 })}env bash -c a\n${N(101, 1, { top: 101 })}env bash -c b\n${N(101, 1, { top: 101 })}bash -c true\n${N(101, 1, { top: 101 })}true\n`);
    const t3 = A.attribution(st3, x3);
    eq([t3.images.of.get(x3[3]), t3.recordTime(x3[2]) === st3.procs.get(101).execs[4].at, t3.recordTime(x3[3]) === Infinity], ['101:5', true, true],
      'attribution: a pid\'s last image is judged from the exec that opened IT, not the pid\'s first image\'s');
  }
  // A shell a wrapper exec'd in place opens an image of its own (wrapper-stdin row, 2026-10-14): `env`
  // prints nothing, so every record after the one that launched the wrapper run is the shell's. Before,
  // the image read as `env`'s, compare never marked a stdin bash's function bodies (`main`) as its own
  // input, and `echo 'f(){ git --version; }; f' | env bash` hid the git (bash 5.2.21).
  {
    const MS = { src: 'main', fn: 'f', top: 101 };
    // A pipeline stage: its own `env bash` record (a fork image's) launched the run.
    const st = ST(root, [100, 101], [101, ['env', 'bash']], [101, ['bash']], [101, 102], [102, ['git', '--version']]);
    const xt = `${N(101, 1, { top: 100 })}env bash\n${N(101, 1, { top: 101 })}f\n${N(101, 1, MS)}git --version\n`;
    const { x, t } = TB(st, xt);
    eq([x.map((r) => t.images.of.get(r)), t.images.image(t.images.of.get(x[1])), t.images.image('101:1').image, t.images.end('101:1') === st.procs.get(101).execs[1].at],
      [['101:0', '101:2', '101:2'], { image: 'bash', argv: ['bash'] }, 'env', true],
      'attribution: a bash a pipeline stage\'s `env` exec\'d in place is an image of its own, after the stage\'s record of the run');
    eq(run("echo 'f(){ git --version; }; f' | env bash", [[['echo', 'f(){ git --version; }; f'], [], '0.1'], [['env', 'bash'], [], '0.2'], [['f']]], st,
      `${N(100, 1, { top: 100 })}echo 'f(){ git --version; }; f'\n${xt}`),
    ['miss-exec:git'], 'attribution: a function `echo \'…\' | env bash` defines runs the string\'s text (its bash is a stdin image, not env\'s)');
    // A fork no bash made (`timeout 5 env bash`'s child): no record of the run, so every record is the shell's.
    const st2 = ST(root, [100, 101], [101, ['timeout', '5', 'env', 'bash']], [101, 102], [102, ['env', 'bash']], [102, ['bash']]);
    const { x: x2, t: t2 } = TB(st2, `${N(100, 1, { top: 100 })}timeout 5 env bash\n${N(102, 1, { top: 102 })}f\n${N(102, 1, { ...MS, top: 102 })}git --version\n`);
    eq([x2.slice(1).map((r) => t2.images.of.get(r)), t2.images.image(t2.images.of.get(x2[1]))], [['102:1', '102:1'], { image: 'bash', argv: ['bash'] }],
      'attribution: a fork whose first exec is a wrapper run with no record of it — every record is the shell the run ends in');
    // In place from a bash image: the record whose argv KEY spells the wrapper exec (`exec env bash`
    // runs nothing decode names) ends that image at env, and the bash env execs opens the next.
    const st3 = ST(root, [100, ['env', 'bash']], [100, ['bash']], [100, 102], [102, ['git', '--version']]);
    const xt3 = `${N(100, 1, { top: 100 })}exec env bash\n${N(100, 1, { top: 100 })}f\n${N(100, 1, { ...MS, top: 100 })}git --version\n`;
    const { x: x3, t: t3 } = TB(st3, xt3);
    eq([x3.map((r) => t3.images.of.get(r)), t3.images.image(t3.images.of.get(x3[1])), t3.images.end('100:0') === st3.procs.get(100).execs[1].at],
      [['100:0', '100:2', '100:2'], { image: 'bash', argv: ['bash'] }, true],
      'attribution: `exec env bash` in place ends its bash image at env, and the bash env execs is an image of its own');
    eq(run("exec env bash <<'X'\nf(){ git --version; }; f\nX", [[['env', 'bash'], [], '0'], [['f']]], st3, xt3),
      ['miss-exec:git'], 'attribution: a function a heredoc fed to `exec env bash` defines runs the string\'s text');
    // The keyed record is never one that launched a fork (an earlier `env bash` with the same key),
    // never a function call, and always after the image's start (the second of two runs takes its own).
    const st4 = ST(root, [100, 101], [101, ['env', 'bash']], [101, ['bash']], [100, ['env', 'bash']], [100, ['bash']]);
    const { x: x4, t: t4 } = TB(st4, `${N(100, 1, { top: 100 })}env bash\n${N(100, 1, { top: 100 })}exec env bash\n${N(100, 1, { top: 100 })}f\n`);
    eq(x4.map((r) => t4.images.of.get(r)), ['100:0', '100:0', '100:2'], 'attribution: a record that launched a fork is not the in-place wrapper\'s, though its argv key spells it');
    const st5 = ST(root, [100, ['env', 'bash']], [100, ['bash']]);
    const { x: x5, t: t5 } = TB(st5, `${N(100, 1, { top: 100 })}env bash\n${N(100, 1, { top: 100, fn: 'env' })}:\n${N(100, 1, { top: 100 })}exec env bash\n${N(100, 1, { top: 100 })}f\n`);
    eq(x5.map((r) => t5.images.of.get(r)), ['100:0', '100:0', '100:0', '100:2'], 'attribution: a call of a function named `env` is not the in-place wrapper\'s record');
    const st6 = ST(root, [100, ['env', 'bash']], [100, ['bash']], [100, ['env', 'bash']], [100, ['bash']]);
    const { x: x6, t: t6 } = TB(st6, `${N(100, 1, { top: 100 })}exec env bash\n${N(100, 1, { top: 100 })}f\n${N(100, 1, { top: 100 })}exec env bash\n${N(100, 1, { top: 100 })}g\n`);
    eq(x6.map((r) => t6.images.of.get(r)), ['100:0', '100:2', '100:2', '100:4'], 'attribution: a second in-place `exec env bash` is cut at its own record, after the first run\'s');
    // No record of the run, no cut: a fork image's record is not an exec'd image's, and a run whose
    // launching record is unknown (here the exec'd `bash -c y` traced none) leaves the image whole.
    const st7 = ST(root, [100, 101], [101, ['bash', '-c', 'y']], [101, ['env', 'bash']], [101, ['bash']]);
    const { x: x7, t: t7 } = TB(st7, `${N(101, 1, { sub: 1, top: 100 })}env bash\n${N(101, 1, { top: 101 })}f\n`);
    eq(x7.map((r) => t7.images.of.get(r)), ['101:0', '101:0'], 'attribution: a fork image\'s record never launches an in-place wrapper run');
    // A shell exec'd after the run's shell, not by a wrapper (an `exec -a foo bash` in place, which has
    // no in-place record), opens no image of its own: the run ended at the bash.
    const st8 = A.parseStrace([
      '100    execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
      '100    clone(child_stack=NULL, flags=SIGCHLD) = 101',
      '101    execve("/usr/bin/env", ["env", "bash"], 0x1 /* 3 vars */) = 0',
      '101    execve("/usr/bin/bash", ["bash"], 0x1 /* 3 vars */) = 0',
      '101    execve("/usr/bin/bash", ["foo", "-c", "true y"], 0x1 /* 3 vars */) = 0',
    ].join('\n'));
    const { x: x8, t: t8 } = TB(st8, `${N(101, 1, { top: 100 })}env bash\n${N(101, 1, { top: 101 })}exec -a foo bash -c 'true y'\n${N(101, 1, { top: 101 })}true y\n`);
    eq(x8.map((r) => t8.images.of.get(r)), ['101:0', '101:2', '101:2'], 'attribution: a shell the run\'s shell execs in place with no record opens no image (the run ended)');
    // Only a BASH image's record launches a run: one a dash exec'd prints none, so a later record that
    // spells the run's key is the next shell's, never the launch (no cut).
    const { x: x10, t: t10 } = TB(ST(root, [100, ['dash', '-c', 'y']], [100, ['env', 'bash']], [100, ['bash']]),
      `${N(100, 1, { top: 100 })}exec dash -c y\n${N(100, 1, { top: 100 })}f\n${N(100, 1, { top: 100 })}env bash\n${N(100, 1, { top: 100 })}g\n`);
    eq(x10.map((r) => t10.images.of.get(r)), ['100:0', '100:1', '100:1', '100:1'], 'attribution: a wrapper a dash exec\'d in place has no launching record (no cut)');
    // A run that ends in a program cuts nothing (`exec env git`: no shell prints after it).
    const { t: t9 } = TB(ST(root, [100, ['env', 'git', '--version']], [100, ['git', '--version']]), `${N(100, 1, { top: 100 })}exec env git --version\n`);
    eq(t9.images.end('100:0'), null, 'attribution: a wrapper run ending in a program opens no image');
  }
  // A shell the pid's own bash image exec'd in place carries the origin of the record that exec'd it,
  // as a fork carries its launch record's (in-place row, 2026-10-18): a sourced file's or runtime eval
  // text's `exec bash -c …` / `exec env bash <<…` runs that file's or that text's commands. Before,
  // origin never asked that record, walked to the root and read them as the string's (a false
  // `miss-exec:git`; bash 5.2.21, base 1c5163fe). Each positive has a literal-string control.
  {
    const P = { top: 100 };
    const L2 = { src: './lib.sh', top: 100 };
    const SRC = [[['.', './lib.sh']], [[':']]];
    const stC = ST(root, [100, ['bash', '-c', 'git --version']], [100, ['git', '--version']]);
    eq(run('. ./lib.sh; :', SRC, stC, `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}exec bash -c 'git --version'\n${N(100, 1, P)}git --version\n`),
      [], 'in place: a sourced file\'s `exec bash -c \'git --version\'` runs the file\'s git (`script`)');
    eq(run("exec bash -c 'git --version'", [[['bash', '-c', 'git --version']]], stC, `${N(100, 1, P)}exec bash -c 'git --version'\n${N(100, 1, P)}git --version\n`),
      ['miss-exec:git'], 'in place: control — the string\'s own `exec bash -c \'git --version\'` is judged');
    const stE = ST(root, [100, ['env', 'bash']], [100, ['bash']], [100, 101], [101, ['git', '--version']]);
    eq(run('. ./lib.sh; :', SRC, stE, `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}exec env bash\n${N(100, 1, P)}f\n${N(100, 1, { src: 'main', fn: 'f', top: 100 })}git --version\n`),
      [], 'in place: a sourced file\'s `exec env bash <<…` (a wrapper run) runs the file\'s function and git');
    // The brief's bare form: a sourced `exec bash` whose heredoc defines and calls f (a stdin image).
    const stB = ST(root, [100, ['bash']], [100, 101], [101, ['git', '--version']]);
    const xtB = (src) => `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, src)}exec bash\n${N(100, 1, P)}f\n${N(100, 1, { src: 'main', fn: 'f', top: 100 })}git --version\n`;
    eq(run('. ./lib.sh; :', SRC, stB, xtB(L2)), [], 'in place: a sourced file\'s `exec bash <<…` runs the file\'s function and git');
    eq(run("exec bash <<'X'\nf(){ git --version; }; f\nX", [[['bash']], [['f']]], stB, `${N(100, 1, P)}exec bash\n${N(100, 1, P)}f\n${N(100, 1, { src: 'main', fn: 'f', top: 100 })}git --version\n`),
      ['miss-exec:git'], 'in place: control — the string\'s own `exec bash <<\'X\'` defining and calling f is judged');
    const X = "exec bash -c 'git --version'";
    const XQ = "'exec bash -c '\\''git --version'\\'''";
    const stR = ST(root, [100, 101], [101, ['cat', 'f']], [100, ['bash', '-c', 'git --version']], [100, ['git', '--version']]);
    eq(run('X=$(cat f); eval "$X"', [[['cat', 'f'], ['$()'], '0.1'], [['eval', '$X']]], stR,
      `${N(101, 2, { sub: 1, top: 100 })}cat f\n${N(100, 1, P)}X=${XQ}\n${N(100, 1, { ...P, cmd: 'eval "$X"' })}eval ${XQ}\n${N(100, 2, P)}${X}\n${N(100, 1, P)}git --version\n`),
    [], 'in place: runtime eval text\'s `exec bash -c \'git --version\'` runs that text\'s git (`runtime`)');
    const XE = "'exec env bash -c '\\''git --version'\\'''";
    const stRE = ST(root, [100, 101], [101, ['cat', 'f']], [100, ['env', 'bash', '-c', 'git --version']], [100, ['bash', '-c', 'git --version']], [100, ['git', '--version']]);
    eq(run('X=$(cat f); eval "$X"', [[['cat', 'f'], ['$()'], '0.1'], [['eval', '$X']]], stRE,
      `${N(101, 2, { sub: 1, top: 100 })}cat f\n${N(100, 1, P)}X=${XE}\n${N(100, 1, { ...P, cmd: 'eval "$X"' })}eval ${XE}\n${N(100, 2, P)}exec env bash -c 'git --version'\n${N(100, 1, P)}git --version\n`),
    [], 'in place: runtime eval text\'s `exec env bash -c \'git --version\'` (a wrapper run) runs that text\'s git');
    // The exec-env prompt's own form (2026-10-18): `exec env bash -c "$(cat f)"` runs the file's text in
    // place, and its launching record's field says so; before, the exec had no launch record and its
    // body read as the string's (a false `miss-exec:git`). Literal control beside it.
    const stF = ST(root, [100, 101], [101, ['cat', 'f']], [100, ['env', 'bash', '-c', 'git --version']], [100, ['bash', '-c', 'git --version']], [100, ['git', '--version']]);
    eq(run('exec env bash -c "$(cat f)"', [[['cat', 'f'], ['$()'], '0.1'], [['bash', '-c', '']]], stF,
      `${N(101, 2, { sub: 1, top: 100 })}cat f\n${N(100, 1, { ...P, cmd: 'exec env bash -c "$(cat f)"' })}exec env bash -c 'git --version'\n${N(100, 1, P)}git --version\n`),
    [], 'in place: `exec env bash -c "$(cat f)"` runs the file\'s git (`runtime`)');
    // The exec-timeout form (2026-10-21): `timeout` replaced the string's bash in place, then FORKED the
    // shell that ran the file's text; that shell's launch record is the wrapper's, whose field says the
    // body is runtime. Before, the walk found no record and the file's git read as the string's.
    const stT = ST(root, [100, 101], [101, ['cat', 'f']], [100, ['timeout', '5', 'bash', '-c', 'git --version']], [100, 102], [102, ['bash', '-c', 'git --version']], [102, ['git', '--version']]);
    eq(run('exec timeout 5 bash -c "$(cat f)"', [[['cat', 'f'], ['$()'], '0.1'], [['bash', '-c', '']]], stT,
      `${N(101, 2, { sub: 1, top: 100 })}cat f\n${N(100, 1, { ...P, cmd: 'exec timeout 5 bash -c "$(cat f)"' })}exec timeout 5 bash -c 'git --version'\n${N(102, 1, { top: 102 })}git --version\n`),
    [], 'in place: `exec timeout 5 bash -c "$(cat f)"` runs the file\'s git (`runtime`) in the shell `timeout` forked');
    const stTN = ST(root, [100, 101], [101, ['cat', 'f']], [100, ['nice', 'timeout', '5', 'bash', '-c', 'git --version']], [100, ['timeout', '5', 'bash', '-c', 'git --version']], [100, 102], [102, ['bash', '-c', 'git --version']], [102, ['git', '--version']]);
    eq(run('exec nice timeout 5 bash -c "$(cat f)"', [[['cat', 'f'], ['$()'], '0.1'], [['bash', '-c', '']]], stTN,
      `${N(101, 2, { sub: 1, top: 100 })}cat f\n${N(100, 1, { ...P, cmd: 'exec nice timeout 5 bash -c "$(cat f)"' })}exec nice timeout 5 bash -c 'git --version'\n${N(102, 1, { top: 102 })}git --version\n`),
    [], 'in place: `exec nice timeout 5 bash -c "$(cat f)"` runs the file\'s git (`runtime`): the run\'s first wrapper\'s record');
    const stTL = ST(root, [100, ['timeout', '5', 'bash', '-c', 'git --version']], [100, 101], [101, ['bash', '-c', 'git --version']], [101, ['git', '--version']]);
    eq(run("exec timeout 5 bash -c 'git --version'", [[['bash', '-c', 'git --version']]], stTL,
      `${N(100, 1, { ...P, cmd: "exec timeout 5 bash -c 'git --version'" })}exec timeout 5 bash -c 'git --version'\n${N(101, 1, { top: 101 })}git --version\n`),
    ['miss-exec:git'], 'in place: control — the string\'s own `exec timeout 5 bash -c \'git --version\'` is judged');
    const stFL = ST(root, [100, ['env', 'bash', '-c', 'git --version']], [100, ['bash', '-c', 'git --version']], [100, ['git', '--version']]);
    eq(run("exec env bash -c 'git --version'", [[['bash', '-c', 'git --version']]], stFL,
      `${N(100, 1, { ...P, cmd: "exec env bash -c 'git --version'" })}exec env bash -c 'git --version'\n${N(100, 1, P)}git --version\n`),
    ['miss-exec:git'], 'in place: control — the string\'s own `exec env bash -c \'git --version\'` is judged');
    eq(run(`eval ${XQ}`, [[['eval', X]], [['bash', '-c', 'git --version'], ['eval'], '0.1']], ST(root, [100, ['bash', '-c', 'git --version']], [100, ['git', '--version']]),
      `${N(100, 1, P)}eval ${XQ}\n${N(100, 2, P)}${X}\n${N(100, 1, P)}git --version\n`),
    ['miss-exec:git'], 'in place: control — a literal eval\'s `exec bash -c \'git --version\'` is judged');
    // The record each exec was exec'd by in place: none for the pid's first exec (launchedBy's), the
    // keyed record for a wrapper a bash exec'd, none for the shell the wrapper exec'd (the run's is env's).
    const { x, t } = TB(stE, `${N(100, 1, P)}. ./lib.sh\n${N(100, 2, L2)}exec env bash\n${N(100, 1, P)}f\n`);
    const ex = stE.procs.get(100).execs;
    eq([t.inPlaceLaunch(100, ex[0]), x.indexOf(t.inPlaceLaunch(100, ex[1])), t.inPlaceLaunch(100, ex[2])], [null, 1, null],
      'in place: inPlaceLaunch — null for a pid\'s first exec, the keyed record for an in-place wrapper, null for the shell the wrapper exec\'d');
  }
  // An `exec` a bash image survived (execfail) used up its own record (failed-exec row, 2026-10-14):
  // `exec /missing/env bash`'s record spells the later `exec /usr/bin/env bash` by argv key, and taken
  // as that run's launch it cut the image early — the runtime function `f` and its git landed in the
  // stdin bash's image and read as the string's (`miss-exec:git`; base ccbdf48c: none, bash 5.2.21).
  {
    const SL = (lines) => A.parseStrace(lines.map(([pid, path, argv, rc = '0']) => (Array.isArray(argv)
      ? `${pid}    execve("${path}", ${JSON.stringify(argv)}, 0x1 /* 3 vars */) = ${rc === '0' ? '0' : '-1 ENOENT (No such file or directory)'}`
      : `${pid}    clone(child_stack=NULL, flags=SIGCHLD) = ${path}`)).join('\n'));
    const E = '-1';
    const P = { top: 100 };
    const FN = { top: 100, src: 'environment', fn: 'f' };
    const c = "shopt -s execfail; eval \"$(cat body)\"; exec /missing/env bash; f; exec /usr/bin/env bash <<< ':'";
    // env's own PATH search (its failed `bash` execs) is env's, never the bash image's.
    const st = SL([[100, '/usr/bin/bash', ['bash', '-c', 'x']], [100, 101], [101, '/usr/bin/cat', ['cat', 'body']],
      [100, '/missing/env', ['/missing/env', 'bash'], E], [100, 102], [102, '/usr/bin/git', ['git', '--version']],
      [100, '/usr/bin/env', ['/usr/bin/env', 'bash']], [100, '/usr/local/bin/bash', ['bash'], E], [100, '/usr/bin/bash', ['bash']]]);
    const xt = `${N(100, 1, P)}shopt -s execfail\n${N(101, 2, { sub: 1, top: 100 })}cat body\n${N(100, 1, { ...P, cmd: 'eval "$(cat body)"' })}eval 'f(){ git --version; }'\n`
      + `${N(100, 1, P)}exec /missing/env bash\n${N(100, 1, P)}f\n${N(100, 1, FN)}git --version\n${N(100, 1, P)}exec /usr/bin/env bash\n${N(100, 1, P)}:\n`;
    const { x, t } = TB(st, xt);
    eq(x.filter((r) => r.pid === 100).map((r) => t.images.of.get(r)), ['100:0', '100:0', '100:0', '100:0', '100:0', '100:0', '100:2'],
      'attribution: a failed `exec /missing/env bash` (execfail) is not the record of the later `exec /usr/bin/env bash` run');
    // cmds: the extractor's view (minus git).
    const cmds = [[['shopt', '-s', 'execfail']], [['cat', 'body'], ['$()'], '0.1'], [['eval', '']], [['bash']], [['f']], [['bash']], [[':'], ['bash <<<'], '0.2']];
    eq(run(c, cmds, st, xt), [], 'attribution: a runtime function called after a failed in-place wrapper exec runs the file\'s text');
    // Controls: the same string without the failed exec; a literal `f(){ git --version; }` (judged).
    const st2 = SL([[100, '/usr/bin/bash', ['bash', '-c', 'x']], [100, 101], [101, '/usr/bin/cat', ['cat', 'body']], [100, 102], [102, '/usr/bin/git', ['git', '--version']],
      [100, '/usr/bin/env', ['/usr/bin/env', 'bash']], [100, '/usr/bin/bash', ['bash']]]);
    eq(run(c.replace(' exec /missing/env bash;', ''), cmds.filter((w, i) => i !== 3), st2,
      xt.replace(`${N(100, 1, P)}exec /missing/env bash\n`, '')), [], 'attribution: control — no failed exec, the runtime function still runs the file\'s text');
    const st3 = SL([[100, '/usr/bin/bash', ['bash', '-c', 'x']], [100, '/missing/env', ['/missing/env', 'bash'], E], [100, 102], [102, '/usr/bin/git', ['git', '--version']],
      [100, '/usr/bin/env', ['/usr/bin/env', 'bash']], [100, '/usr/bin/bash', ['bash']]]);
    eq(run("shopt -s execfail; f(){ git --version; }; exec /missing/env bash; f; exec /usr/bin/env bash <<< ':'",
      [[['shopt', '-s', 'execfail']], [['f']], [['bash']], [['f']], [['bash']], [[':'], ['bash <<<'], '0.1']], st3,
      `${N(100, 1, P)}shopt -s execfail\n${N(100, 1, P)}exec /missing/env bash\n${N(100, 1, P)}f\n${N(100, 1, { top: 100, fn: 'f' })}git --version\n${N(100, 1, P)}exec /usr/bin/env bash\n${N(100, 1, P)}:\n`),
    ['miss-exec:git'], 'attribution: control — a literal `f(){ git --version; }` before the failed exec is judged');
    // A failed exec is tied to an `exec` record only (never the earlier `env bash` that forked), and
    // only after the records earlier execs used: here the first `exec env bash` succeeded, so the
    // failed one in the next image is its own record, and the second run is cut at ITS record.
    const st4 = SL([[100, '/usr/bin/bash', ['bash', '-c', 'x']], [100, 101], [101, '/usr/bin/env', ['env', 'bash']], [101, '/usr/bin/bash', ['bash']],
      [100, '/missing/env', ['/missing/env', 'bash'], E], [100, '/usr/bin/env', ['/usr/bin/env', 'bash']], [100, '/usr/bin/bash', ['bash']]]);
    const { x: x4, t: t4 } = TB(st4, `${N(100, 1, P)}env bash\n${N(100, 1, P)}exec /missing/env bash\n${N(100, 1, P)}f\n${N(100, 1, P)}exec /usr/bin/env bash\n${N(100, 1, P)}g\n`);
    eq(x4.map((r) => t4.images.of.get(r)), ['100:0', '100:0', '100:0', '100:0', '100:2'], 'attribution: a failed exec is tied to an `exec` record, never one that forked');
    const st5 = SL([[100, '/usr/bin/bash', ['bash', '-c', 'x']], [100, '/usr/bin/env', ['env', 'bash']], [100, '/usr/bin/bash', ['bash']],
      [100, '/missing/env', ['/missing/env', 'bash'], E], [100, '/usr/bin/env', ['/usr/bin/env', 'bash']], [100, '/usr/bin/bash', ['bash']]]);
    const { x: x5, t: t5 } = TB(st5, `${N(100, 1, P)}exec env bash\n${N(100, 1, P)}exec /missing/env bash\n${N(100, 1, P)}f\n${N(100, 1, P)}exec /usr/bin/env bash\n${N(100, 1, P)}g\n`);
    eq(x5.map((r) => t5.images.of.get(r)), ['100:0', '100:2', '100:2', '100:2', '100:4'], 'attribution: a failed exec is tied after the records earlier execs used (the first run\'s own record stays its)');
    // A failed execve a WRAPPER made (env's own PATH search for `nice`) is env's, and ties no record:
    // the later image's `exec nice bash` stays that run's launch.
    const st6 = SL([[100, '/usr/bin/bash', ['bash', '-c', 'x']], [100, '/usr/bin/env', ['env', 'nice', 'bash']], [100, '/usr/local/bin/nice', ['nice', 'bash'], E],
      [100, '/usr/bin/nice', ['nice', 'bash']], [100, '/usr/bin/bash', ['bash']], [100, '/usr/bin/nice', ['nice', 'bash']], [100, '/usr/bin/bash', ['bash']]]);
    const { x: x6, t: t6 } = TB(st6, `${N(100, 1, P)}exec env nice bash\n${N(100, 1, P)}f\n${N(100, 1, P)}exec nice bash\n${N(100, 1, P)}g\n`);
    eq(x6.map((r) => t6.images.of.get(r)), ['100:0', '100:2', '100:2', '100:4'], 'attribution: a failed execve a wrapper made (its PATH search) ties no record of the bash image');
    // The floor moves past an in-place shell's record too: `exec env bash` that found no `env` (no
    // execve at all) leaves its record unused, and the failed exec in the image `exec bash` opened
    // is tied to its own record, never that older one — or the run after it is cut at the failed one.
    const st8 = SL([[100, '/usr/bin/bash', ['bash', '-c', 'x']], [100, '/usr/bin/bash', ['bash']],
      [100, '/missing/env', ['/missing/env', 'bash'], E], [100, '/usr/bin/env', ['/usr/bin/env', 'bash']], [100, '/usr/bin/bash', ['bash']]]);
    const { x: x8, t: t8 } = TB(st8, `${N(100, 1, P)}exec env bash\n${N(100, 1, P)}exec bash\n${N(100, 1, P)}exec /missing/env bash\n${N(100, 1, P)}f\n`
      + `${N(100, 1, P)}exec /usr/bin/env bash\n${N(100, 1, P)}g\n`);
    eq(x8.map((r) => t8.images.of.get(r)), ['100:0', '100:0', '100:1', '100:1', '100:1', '100:3'], 'attribution: a failed exec is tied after the in-place record of the shell it runs in');
    // The same for a shell exec'd in place with no wrapper: a failed `exec /missing/bash` (or `exec -a
    // foo /missing/bash`, argv[0] foo) is not the in-place record of the later `exec /usr/bin/bash`,
    // whose record it spells (base ccbdf48c already cut there: `miss-exec:git`).
    for (const [what, rec, argv] of [['`exec /missing/bash`', 'exec /missing/bash', ['/missing/bash']], ['`exec -a foo /missing/bash`', 'exec -a foo /missing/bash', ['foo']]]) {
      const st7 = SL([[100, '/usr/bin/bash', ['bash', '-c', 'x']], [100, 101], [101, '/usr/bin/cat', ['cat', 'body']], [100, '/missing/bash', argv, E],
        [100, 102], [102, '/usr/bin/git', ['git', '--version']], [100, '/usr/bin/bash', ['/usr/bin/bash']]]);
      const xt7 = `${N(100, 1, P)}shopt -s execfail\n${N(101, 2, { sub: 1, top: 100 })}cat body\n${N(100, 1, { ...P, cmd: 'eval "$(cat body)"' })}eval 'f(){ git --version; }'\n`
        + `${N(100, 1, P)}${rec}\n${N(100, 1, P)}f\n${N(100, 1, FN)}git --version\n${N(100, 1, P)}exec /usr/bin/bash\n${N(100, 1, P)}:\n`;
      const { x: x7, t: t7 } = TB(st7, xt7);
      eq(x7.filter((r) => r.pid === 100).map((r) => t7.images.of.get(r)), ['100:0', '100:0', '100:0', '100:0', '100:0', '100:0', '100:1'],
        `attribution: a failed ${what} (execfail) is not the in-place record of the later \`exec /usr/bin/bash\``);
      eq(run(`shopt -s execfail; eval "$(cat body)"; ${rec}; f; exec /usr/bin/bash <<< ':'`,
        [[['shopt', '-s', 'execfail']], [['cat', 'body'], ['$()'], '0.1'], [['eval', '']], [['/missing/bash']], [['f']], [['/usr/bin/bash']], [[':'], ['bash <<<'], '0.2']], st7, xt7),
      [], `attribution: a runtime function called after a failed ${what} runs the file's text`);
    }
  }
  // --- the write-order channel (fd-247 write-order row, 2026-10-15) ---
  // strace sees each xtrace record's own write(2) beside the clones and execs around it, so a record is
  // placed by what its shell had written before it forked or exec'd. WO builds one hand-built trace in
  // event order: ['x', pid, path, argv, failed?] an execve (a bash one opens the log, as the prelude
  // does), ['c', parent, child] a clone, ['e', pid, status] an exit, ['w', pid, record, to?, unseen?] a record written to the log
  // (or to `to`: it never reaches the log; `unseen`: in the log, its write not in the trace). `writes:
  // false` drops every write line — the order unknown, so the record-order rules answer (the
  // pre-channel reading).
  {
    const LOG = '/tmp/oracle/xtrace';
    const esc = (t) => [...t].map((ch) => (ch === '\n' ? '\\n' : ch === '"' ? '\\"' : ch === '\\' ? '\\\\'
      : ch.charCodeAt(0) < 32 ? `\\${ch.charCodeAt(0).toString(8).padStart(3, '0')}` : ch)).join('');
    const WO = (ev, { writes = true } = {}) => {
      const lines = [];
      let xt = '';
      for (const e of ev) {
        if (e[0] === 'x') {
          const [, pid, path, argv, failed = false] = e;
          lines.push(`${pid}    execve("${path}", ${JSON.stringify(argv)}, 0x1 /* 3 vars */) = ${failed ? '-1 ENOENT (No such file or directory)' : '0'}`);
          if (!failed && /(?:^|\/)bash$/.test(path)) lines.push(`${pid}    openat(AT_FDCWD, "${LOG}", O_WRONLY|O_CREAT|O_APPEND, 0666) = 247<${LOG}>`);
        } else if (e[0] === 'c') lines.push(`${e[1]}    clone(child_stack=NULL, flags=SIGCHLD) = ${e[2]}`);
        else if (e[0] === 'e') lines.push(`${e[1]}    +++ exited with ${e[2]} +++`);
        else if (e[0] === 'w') {
          const [, pid, rec, to = LOG, unseen = false] = e;
          if (to === LOG) xt += rec;
          if (writes && !unseen) lines.push(`${pid}    write(247<${to}>, "${esc(rec)}", ${Buffer.byteLength(rec)}) = ${Buffer.byteLength(rec)}`);
        }
      }
      return { st: A.parseStrace(lines.join('\n')), xt };
    };
    const runW = (c, cmds, { st, xt }) => A.compare({ c, ex: view(cmds),
      verdict: null, st, xt: A.parseXtrace(xt), builtins: new Set(['eval', 'echo', 'true', 'cd', ':', 'trap', '[[', 'shopt', 'unset']), timedOut: false, tokenize, stderr: '', traceLog: LOG })
      .findings.filter((f) => f.kind === 'miss-exec').map((f) => `${f.kind}:${f.name}`);
    const TW = ({ st, xt }) => { const x = A.parseXtrace(xt); return { x, t: A.attribution(st, x, '', LOG) }; };
    const P = { top: 100 };
    const L2 = { src: './lib.sh', top: 100 };
    const w = (pid, rec, o = P, to, unseen) => ['w', pid, `${N(pid, o.depth || 1, o)}${rec}\n`, to, unseen];
    const BASH = ['x', 100, '/usr/bin/bash', ['bash', '-c', 'x']];
    const GIT = (pid) => [['c', 100, pid], ['x', pid, '/usr/bin/env', ['env', 'git', '--version']], ['x', pid, '/usr/bin/git', ['git', '--version']]];
    // ev: a sourced null-body `env` call, its unset, the string's literal `env git --version` and its fork.
    const ev = [BASH, w(100, '. ./lib.sh'), w(100, 'env git --version', { ...L2, depth: 2 }), w(100, 'unset -f env', { ...L2, depth: 2 }), w(100, 'env git --version'), ...GIT(102)];
    const evN = [...ev.slice(0, 4), w(100, 'env git --version', P, '/dev/null'), ...GIT(102)];
    const order = (t) => ((t.written && t.written.get(100)) || null);

    // [per-shell carrier] (per-shell carrier row, 2026-10-20): a traced `-c` shell or eval is runtime only by
    // its OWN launching record's command field (prelude.bash's \x0f…\x10 after the marker), never by another
    // carrier of the same key. Hand-built shapes for what real bash will not do on demand.
    {
      const Fc = (cmd, o = P) => ({ ...o, cmd });
      const SHC = [BASH, ['c', 100, 101], w(101, 'cat f', { sub: 1, top: 100, depth: 2 }), ['x', 101, '/usr/bin/cat', ['cat', 'f']],
        w(100, 'bash -c :', Fc('bash -c "$(cat f)"')), ['c', 100, 102], ['x', 102, '/usr/bin/bash', ['bash', '-c', ':']], w(102, ':', { top: 102 })];
      const NICE = (cmd) => [w(100, "nice bash -c 'git --version'", Fc(cmd)), ['c', 100, 103], ['x', 103, '/usr/bin/nice', ['nice', 'bash', '-c', 'git --version']],
        ['x', 103, '/usr/bin/bash', ['bash', '-c', 'git --version']], w(103, 'git --version', { top: 103 }), ['c', 103, 104], ['x', 104, '/usr/bin/git', ['git', '--version']], w(100, ':')];
      // (2) How many words a field word makes is read from the field's own text: a glob or a brace list outside
      // quotes, never one inside them or inside a substitution.
      eq(['bash -c "[ -f x ] || $(cat f)"', 'bash -c [x]"$(cat f)"', '{env,env} bash -c x', 'xargs -I{} sh -c x', 'env A=* bash 2>&1 >/dev/null'].map((t) => (A.looseWords ? A.looseWords(t) : null)),
        [[false, false, false], [false, false, true], [true, false, false, false], [false, false, false, false, false], [false, true, false, false]],
        'per-shell carrier: looseWords flags a word with a glob or a brace list outside quotes only');
      const cN = "bash -c \"$(cat f)\"; nice bash -c 'git --version'; :";
      const vN = [[['cat', 'f'], ['$()'], '0.1'], [['bash', '-c', '']], [[':']]];
      // (2) The field's literal words must be the record's own: `env …` beside a record that runs `nice …` is
      // another command's text (a trap's, a forged one the gate missed), so it makes no body runtime.
      eq(runW(cN, vN, WO([...SHC, ...NICE('env bash -c "$(cat f)"')])), ['miss-exec:git'],
        'per-shell carrier: a field whose literal words are not the record\'s (`env …` on a `nice …` record) makes no body runtime');
      eq(runW(cN, vN, WO([...SHC, ...NICE('nice bash -c "$(cat f)"')])), [],
        'per-shell carrier: control — the same record whose field aligns (`nice bash -c "$(cat f)"`) is runtime: the field alone decides');
      eq(runW(cN, vN, WO([...SHC, ...NICE("nice bash -c 'git --version'")])), ['miss-exec:git'],
        'per-shell carrier: the same record with its own literal field is judged, though a runtime same-key carrier ran before it (the borrowing class)');
      eq(runW(cN, vN, WO([...SHC, w(100, "nice bash -c 'git --version'"), ...NICE('x').slice(1)])), ['miss-exec:git'],
        'per-shell carrier: a launching record with no field is judged');
      // (6) A field over a write's size goes out in several writes, and another process's write can land inside
      // it: here a neighbour's middle chunk carrying `$X` sits inside a literal body, which then reads as
      // expanding. Such a field (marker and field past FIELD_SPAN bytes) is read only as rebuilt from the
      // writer's own writes (repairFields): the literal body, judged.
      const pad = 'p'.repeat(5000);
      const lit = `: ${pad}; git --version`;
      const R = `${N(100, 1, Fc(`bash -c "${lit}"`))}bash -c '${lit}'\n`;
      const NB = `${N(105, 1, { top: 100, cmd: `: "${'r'.repeat(5000)}$X${'r'.repeat(5000)}"` })}: ${'r'.repeat(5000)}x${'r'.repeat(5000)}\n`;
      const nb = [NB.slice(0, 4096), NB.slice(4096, 8192), NB.slice(8192)];
      const cut = [R.slice(0, 4096), R.slice(4096)];
      const LONG = (rWrites = true) => [BASH, ['c', 100, 105], ['w', 105, nb[0]], ['w', 100, cut[0], LOG, !rWrites], ['w', 105, nb[1]], ['w', 100, cut[1], LOG, !rWrites], ['w', 105, nb[2]],
        ['c', 100, 102], ['x', 102, '/usr/bin/bash', ['bash', '-c', lit]], w(102, `: ${pad}`, { top: 102 }), w(102, 'git --version', { top: 102 }), ['c', 102, 103], ['x', 103, '/usr/bin/git', ['git', '--version']], w(100, ':')];
      const cL = `shopt -s expand_aliases; alias e=bash\n( : "$X" ) & e -c "${lit}"; :`;
      const vL = [[['shopt', '-s', 'expand_aliases']], [['alias', 'e=bash']], [[':', '$X']], [[':']]];
      const lx = A.parseXtrace(WO(LONG()).xt);
      const lr = lx.find((r) => r.pid === 100 && r.words[0] === 'bash');
      eq([lr && lr.field, typeof (lr && lr.cmd)], ['long', 'undefined'],
        'split marker: a field another write landed inside parses, from the log alone, as unknown (`long`), never as the text it now spells');
      const rb = TW(WO(LONG())).x.find((r) => r.pid === 100 && r.words[0] === 'bash');
      eq([rb && rb.repaired, rb && rb.field, !!rb && rb.cmd === `bash -c "${lit}"`], [true, 'ok', true], 'split marker: repairFields rebuilds that field from the record\'s own writes (its first write and its marker-less tail)');
      eq(runW(cL, vL, WO(LONG())), ['miss-exec:bash', 'miss-exec:git'], 'split marker: that record, rebuilt, is the literal body it ran — judged');
      eq(runW(cL, vL, WO(LONG(false))), ['miss-exec:bash', 'miss-exec:git'], 'split marker: with its writes unseen it cannot be rebuilt — its field stays unknown, judged');
      // A record cut inside its field (the next marker came first) lost its words in the log too. Unrebuilt, its
      // shell is read as one whose trace stopped there: its git, forked after, is observed through execve.
      const G = `${N(100, 1, Fc(`git --version <<'EOF'\n${pad}\nEOF\n`))}git --version\n`;
      const CUT = (seen) => [BASH, ['c', 100, 105], ['w', 100, G.slice(0, 4096), LOG, !seen], ['w', 105, NB], ['w', 100, G.slice(4096), LOG, !seen],
        ['c', 100, 102], ['x', 102, '/usr/bin/git', ['git', '--version']], w(100, ':')];
      const cG = `( : "$X" ) & git --version <<'EOF'\n${pad}\nEOF\n:`;
      const cx = A.parseXtrace(WO(CUT(true)).xt).find((r) => r.pid === 100 && r.field !== 'ok');
      eq([cx && cx.field, cx && cx.words], ['cut', []], 'split marker: a record whose field the next marker cut parses with no words');
      eq(runW(cG, [[[':', '$X']], [[':']]], WO(CUT(true))), ['miss-exec:git'], 'split marker: a cut record rebuilt from its writes keeps its git');
      eq(runW(cG, [[[':', '$X']], [[':']]], WO(CUT(false))), ['miss-exec:git'], 'split marker: a cut record that cannot be rebuilt stops its shell\'s trace — its git is observed through execve');
    }

    // [channel] The raw facts and the per-pid order.
    {
      const st = A.parseStrace([
        '100    write(247</tmp/oracle/xtrace>, "+\\001100\\016100\\3\\4\\0050\\7\\6env\\2 env true\\n", 37) = 37',
        '100    write(247</dev/null<char 1:3>>, "+\\001100\\016100\\3\\4\\0050\\7\\6env\\2 env true\\n", 37) = 37',
        '100    write(247, "+\\001100\\016100\\3\\4\\0050\\7\\6env\\2 env true\\n", 37) = -1 EBADF (Bad file descriptor)',
        '100    write(1</dev/null<char 1:3>>, "hello\\n", 6) = 6',
      ].join('\n'));
      eq((st.writes || []).map((x) => [x.pid, x.at, x.fdpath, x.marks]), [[100, 0, LOG, [100]], [100, 1, '/dev/null', [100]], [100, 2, null, [100]]],
        'write order: parseStrace keeps each write holding a record marker — where it went (null: a failed write), never plain output');
      const { x, t } = TW(WO(evN));
      eq((order(t) || []).map((o) => (o.r ? x.indexOf(o.r) : null)), [0, 1, 2, null], 'write order: a pid\'s order is its records in write order, a record written outside the log holding its place as none');
      eq((TW(WO(ev, { writes: false })).t.written || new Map()).size, 0, 'write order: without the writes no pid\'s order is known');
      // Known only when it holds up: a marker of the pid another process wrote (a child that inherited
      // unflushed trace bytes: bash 5.2.21 does not flush a `case` header), or a record in the log whose
      // write the trace lacks.
      eq(order(TW(WO([...ev.slice(0, 4), ['w', 101, `${N(100, 1, P)}case x in\n`], ...ev.slice(4)])).t), null,
        'write order: a marker of the pid another process wrote leaves its order unknown');
      eq(order(TW(WO([...ev.slice(0, 3), w(100, 'unset -f env', { ...L2, depth: 2 }, LOG, true), ...ev.slice(4)])).t), null,
        'write order: a record in the log whose write the trace lacks leaves the pid\'s order unknown');
    }
    // [case header] bash 5.2.21 leaves a `case` header unflushed: a child forked inside the clause before
    // its parent's next write (a `( … )`, a pattern's `$( )`, an async command) writes the inherited
    // header with its parent's marker, at the head of its own first write, and the parent writes the
    // header again with its next record. That copy is no record of the parent's: dropped from its order,
    // the order is known again (case-header row, 2026-10-15).
    {
      const H = `${N(100, 1, P)}case x in\n`;
      const CH = (pre = H, body = `${N(101, 1, { sub: 1, top: 100 })}:\n`) => [['c', 100, 101], ['w', 101, `${pre}${body}`], ['e', 101, 0]];
      const head = [BASH, w(100, '. ./lib.sh'), w(100, 'env git --version', { ...L2, depth: 2 }), w(100, 'unset -f env', { ...L2, depth: 2 })];
      const lit = ['w', 100, `${H}${N(100, 1, P)}env git --version\n`];
      const evK = [...head, ...CH(), lit, ...GIT(102), w(100, ':')];
      const { x, t } = TW(WO(evK));
      eq((order(t) || []).map((o) => (o.r ? x.indexOf(o.r) : null)), [0, 1, 2, 5, 6, 7],
        'case header: a header a child inherited and wrote is dropped from its parent\'s order — the order is known, the parent\'s own copy in place');
      eq(x.indexOf(t.launch.get(102)), 6, 'case header: the literal\'s launch record is the parent\'s last record written before the clone');
      const cmds = [[['.', './lib.sh']], [[':']]];
      const AC = '. ./lib.sh; case x in x) ( : ); env git --version;; esac; :';
      eq(runW(AC, cmds, WO(evK)), ['miss-exec:git'], 'case header: a sourced null-body call lends no record to the literal after a `( : )` in a `case` clause (the brief\'s string)');
      eq(runW(AC, cmds, WO(evK, { writes: false })), [], 'case header: control — without the writes the sourced call still lends its record');
      const HS = `${N(100, 2, L2)}case x in\n`;
      eq(runW('. ./lib.sh; :', cmds, WO([...head, ...CH(HS, `${N(101, 2, { ...L2, sub: 1 })}:\n`), ['w', 100, `${HS}${N(100, 2, L2)}env git --version\n`], ...GIT(102), w(100, ':')])), [],
        'case header: control — the file\'s own later `env git` inside such a clause stays `script`');
      // Two children inherit the same header; a grandchild inherits it through its parent.
      const ev2 = [...head, ...CH(), ['c', 100, 103], ['w', 103, `${H}${N(103, 1, { sub: 1, top: 100 })}:\n`], ['e', 103, 0], lit, ...GIT(102), w(100, ':')];
      eq(order(TW(WO(ev2)).t) !== null, true, 'case header: two children that each wrote the inherited header — both copies dropped, the order known');
      const evG = [...head, ['c', 100, 101], ['c', 101, 103], ['w', 103, `${H}${N(103, 1, { sub: 2, top: 100 })}:\n`], ['e', 103, 0], ['w', 101, `${H}${N(101, 1, { sub: 1, top: 100 })}:\n`], ['e', 101, 0], lit, ...GIT(102), w(100, ':')];
      eq(order(TW(WO(evG)).t) !== null, true, 'case header: a grandchild that wrote the header through its parent — the copies dropped, the order known');
      // A subshell's own `case` inside the clause: its child writes both headers, the subshell writes the
      // parent's copy before its own header — each shell's order known, whichever write the trace shows first.
      const HY = `${N(101, 1, { sub: 1, top: 100 })}case y in\n`;
      const w103 = ['w', 103, `${H}${HY}${N(103, 1, { sub: 2, top: 100 })}:\n`];
      const w101 = ['w', 101, `${H}${HY}${N(101, 1, { sub: 1, top: 100 })}env git --version\n`];
      const G101 = [['c', 101, 102], ['x', 102, '/usr/bin/env', ['env', 'git', '--version']], ['x', 102, '/usr/bin/git', ['git', '--version']]];
      for (const [what, mid] of [['the child\'s write first', [w103, ['e', 103, 0], w101, ...G101]], ['the subshell\'s write first', [w101, w103, ['e', 103, 0], ...G101]]]) {
        const { t: tY } = TW(WO([...head, ['c', 100, 101], ['c', 101, 103], ...mid, ['e', 101, 0], ['w', 100, `${H}${N(100, 1, P)}:\n`]]));
        eq([100, 101, 103].map((p) => tY.written.has(p)), [true, true, true], `case header: a subshell's own \`case\` inside the clause, ${what} — every shell's order known`);
      }
      // Not a copy — the order stays unknown, the record-order rules answer.
      const unknown = (ev, what) => eq(order(TW(WO(ev)).t), null, `case header: ${what} — the order stays unknown`);
      unknown([...head, ...CH(), w(100, 'env git --version'), ...GIT(102)], 'a header the parent never writes again');
      unknown([...head, ['w', 100, `${H}${N(100, 1, P)}:\n`], ...CH(), w(100, 'env git --version'), ...GIT(102)], 'a header the parent wrote only before it cloned the writer');
      unknown([...head, ...CH(`${N(100, 1, P)}case y in\n`), lit, ...GIT(102)], 'a header other than the one the parent writes');
      unknown([...head, ...CH(`${N(100, 1, P)}env git --version\n`), lit, ...GIT(102)], 'a copied record that is no `case` header');
      unknown([...head, ['w', 101, `${H}${N(101, 1, { sub: 1, top: 100 })}:\n`], lit, ...GIT(102)], 'a writer the parent never cloned');
      unknown([...head, ...CH(H, ''), lit, ...GIT(102)], 'a write of the header alone (no record of the writer to place it by)');
      unknown([...head, ...CH(H, `${N(101, 1, { sub: 1, top: 100 })}:\n${N(100, 1, P)}:\n`), lit, ...GIT(102)], 'a write holding the parent\'s marker after the writer\'s own');
      // Two records of the writer each right after a header of the parent's (the parent's own copy, alone in
      // its last write, lands right before the writer's second record): which one the copy sits before is
      // not known, so nothing is dropped.
      unknown([...head, ...CH(H, `${N(101, 1, { sub: 1, top: 100 })}:\n`).slice(0, 2), ['w', 100, H], w(101, ':', { sub: 1, top: 100 })], 'a copy two records of the writer could follow');
    }
    // [launch] The missed-call brief: a sourced call no caller record shows (its body forks nothing and traces
    // nothing, or forks a subshell that traces in another pid, or is a function named `command`) before
    // the string's literal `env git --version`, whose process prints no record of its own. The literal's
    // launch record is the parent's last record written before the clone.
    {
      const SUB = (fn) => [['c', 100, 101], w(101, ':', { src: './lib.sh', fn, sub: 1, top: 100, depth: 2 })];
      for (const [what, call, body, unset] of [
        ['a null-body call (`env(){ > f; }`)', 'env git --version', [], 'unset -f env'],
        ['a fork-only call (`env(){ ( : ); }`)', 'env git --version', SUB('env'), 'unset -f env'],
        ['a call of a function named `command` (`command(){ ( : ); }`)', 'command env git --version', SUB('command'), 'unset -f command'],
      ]) {
        const evC = [BASH, w(100, '. ./lib.sh'), w(100, call, { ...L2, depth: 2 }), ...body, w(100, unset, { ...L2, depth: 2 }), w(100, 'env git --version'), ...GIT(102), w(100, ':')];
        const cmds = [[['.', './lib.sh']], [[':']]];
        eq(runW('. ./lib.sh; env git --version; :', cmds, WO(evC)), ['miss-exec:git'],
          `write order: ${what} lends no record to the literal \`env git --version\` whose process prints none`);
        eq(runW('. ./lib.sh; env git --version; :', cmds, WO(evC, { writes: false })), [],
          `write order: control — without the writes, ${what} still lends its record (the residual the channel closes)`);
        // The file's own later literal after such a call stays the file's.
        const evS = [BASH, w(100, '. ./lib.sh'), w(100, call, { ...L2, depth: 2 }), ...body, w(100, unset, { ...L2, depth: 2 }), w(100, 'env git --version', { ...L2, depth: 2 }), ...GIT(102), w(100, ':')];
        eq(runW('. ./lib.sh; :', cmds, WO(evS)), [], `write order: control — after ${what}, the file's own later \`env git --version\` stays \`script\``);
      }
      const { x, t } = TW(WO(ev));
      eq(x.indexOf(t.launch.get(102)), 3, 'write order: the launch record is the parent\'s last record written before the clone');
      // One that never reached the log (`{ env git --version; } 247>/dev/null`) leaves the child with none:
      // judged, cause `order` — also right after a sourced call of its argv, still first in the queue.
      const { t: tN } = TW(WO(evN));
      eq([tN.launch.has(102), tN.unresolved.get(102)], [false, { why: 'order' }], 'write order: a record written outside the log holds its place — the child takes none (cause `order`)');
      eq(runW('. ./lib.sh; { env git --version; } 247>/dev/null', [[['.', './lib.sh']]], WO(evN)), ['miss-exec:git'],
        'write order: a literal whose record went to /dev/null is judged, never the sourced call\'s');
      const { t: tH } = TW(WO([...ev.slice(0, 3), w(100, 'env git --version', P, '/dev/null'), ...GIT(102)]));
      eq([tH.launch.has(102), tH.unresolved.get(102)], [false, { why: 'order' }], 'write order: a record outside the log right after a sourced call of its argv still leaves the child none');
      // Never past a trace gap: a function's `local -` turns xtrace back off on return with no record,
      // so after `set +x` the call `f` made last (traced inside f) is not the untraced literal's launch.
      const evG = [BASH, w(100, '. ./lib.sh'), w(100, 'set +x'), w(100, 'env git --version', { src: './lib.sh', fn: 'f', top: 100, depth: 2 }), ...GIT(102)];
      eq(runW('. ./lib.sh; set +x; f; unset -f env; env git --version', [[['.', './lib.sh']], [['set', '+x']], [['f']], [['unset', '-f', 'env']]], WO(evG)),
        ['miss-exec:git'], 'write order: never past a trace gap — a `local -` restore turns xtrace off unrecorded, so the gap rule judges the literal');
      eq(TW(WO(evG)).t.unresolved.get(102), { why: 'gap' }, 'write order: never past a trace gap — the launch table keeps the gap rule\'s answer');
      // A fork that wrote its own record before its exec printed it itself, wherever it went: `{ exec env git
      // --version; } 247>/dev/null &` after a sourced `env git --version < ./missing` (its fork failed the
      // redirection, its record unclaimed) — never the parent's record (close review round 1, 2026-10-15).
      const evA = [BASH, w(100, '. ./lib.sh'), w(100, 'env git --version', { ...L2, depth: 2 }), ['c', 100, 101], ['e', 101, 1],
        ['c', 100, 102], w(102, 'exec env git --version', P, '/dev/null'), ['x', 102, '/usr/bin/env', ['env', 'git', '--version']], ['x', 102, '/usr/bin/git', ['git', '--version']], w(100, 'wait')];
      const { t: tA } = TW(WO(evA));
      eq([tA.launch.has(102), tA.unresolved.get(102)], [false, { why: 'own-unmatched' }], 'write order: a fork whose own record went to /dev/null takes none of its parent\'s records');
      eq(runW('. ./lib.sh; { exec env git --version; } 247>/dev/null & wait', [[['.', './lib.sh']], [['wait']]], WO(evA)), ['miss-exec:git'],
        'write order: an async `exec env git` whose own record went to /dev/null is judged, never the sourced failed command\'s');
      // A record forks one child, right after it is written: a later clone with no record of its own between
      // (a `$( )` in PS4, expanded untraced) is no child of that record (close review round 2, 2026-10-15).
      // (The first fork exits 0 without an exec, so no earlier tie is unknown and the channel answers.)
      const evP = [BASH, w(100, '. ./lib.sh'), w(100, 'env git --version', { ...L2, depth: 2 }), ['c', 100, 101], ['e', 101, 0],
        ['c', 100, 102], ['x', 102, '/usr/bin/env', ['env', 'git', '--version']], ['x', 102, '/usr/bin/git', ['git', '--version']], w(100, ':')];
      const { t: tP } = TW(WO(evP));
      eq([tP.launch.has(102), tP.unresolved.get(102)], [false, { why: 'order' }], 'write order: a clone after the last record\'s own fork takes no record (one record, one fork)');
      eq(runW('. ./lib.sh; :', [[['.', './lib.sh']], [[':']]], WO(evP)), ['miss-exec:git'], 'write order: an untraced fork after a sourced failed fork is judged, never the sourced record\'s');
      // Never past an unknown earlier tie (`lost`): after a fork that failed its redirection (exit 1), an
      // untraced fork keeps the record-order rules' answer — judged (close review round 3 pre-empt).
      const evL = [BASH, w(100, '. ./lib.sh'), w(100, 'env git --version', { ...L2, depth: 2 }), ['c', 100, 101], ['e', 101, 1],
        ['c', 100, 102], ['x', 102, '/usr/bin/env', ['env', 'git', '--version']], ['x', 102, '/usr/bin/git', ['git', '--version']]];
      eq(TW(WO(evL)).t.unresolved.get(102), { why: 'lost', by: { pid: 101, why: 'exit', exit: 1 } }, 'write order: never past an unknown earlier tie — after a failed fork the parent\'s later children stay judged (`lost`)');
      // An ambiguous recursive record the order would hand a child with no record of its own is the poison,
      // as in the record-order rules: that child takes none and the parent's later children are judged.
      const evR = [BASH, w(100, '. ./lib.sh'), w(100, 'env', { ...L2, depth: 2 }), w(100, 'unset -f env', { src: './lib.sh', fn: 'env', top: 100, depth: 2 }),
        w(100, 'env git --version', { src: './lib.sh', fn: 'env', top: 100, depth: 2 }), ...GIT(102)];
      eq(TW(WO(evR)).t.unresolved.get(102), { why: 'lost', by: { pid: 102, why: 'recursion' } }, 'write order: an ambiguous recursive record last before a record-less child is the poison, never its launch');
      // A record naming PS4 makes its shell a trace gap (PS4 trace-gap row, 2026-10-15): a `$( )` in PS4 forks
      // with no record anywhere, right after the previous record (close review round 3, 2026-10-15: past an
      // earlier ambiguous recursive record, such a fork took a sourced null-body call's record and git hid).
      const F3 = { src: './lib.sh', fn: 'env', top: 100 };
      const PS4R = "PS4='$([[ -f ready ]] && exec env git --version >/dev/null; :)'";
      const ev3 = [BASH, w(100, PS4R), w(100, '. ./lib.sh'), w(100, 'env', { ...L2, depth: 2 }),
        w(100, 'unset -f env', F3), w(100, 'env git --version', F3), w(100, 'env git --version', { ...L2, depth: 2 }), ...GIT(102), w(100, ':')];
      eq(runW(". ./lib.sh; :", [[['.', './lib.sh']], [[':']]], WO(ev3)), ['miss-exec:git'], 'PS4 gap: a shell whose record names PS4 is a trace gap — its untraced PS4 fork stays judged');
      eq([TW(WO(ev3)).t.launch.has(102), TW(WO(ev3)).t.unresolved.get(102)], [false, { why: 'ps4' }], 'PS4 gap: the launch table ties none of the gap shell\'s records to its child (cause `ps4`)');
      // The PS4 brief's string: a sourced null-body `env git --version` call is first in its exact-argv queue and
      // the last record written before the PS4 fork's clone, so both readings handed the fork that record (git
      // hidden). The gap judges the fork in both; without the record naming PS4, both still hide it.
      const evAC = [BASH, w(100, PS4R), w(100, '. ./lib.sh'), w(100, 'env git --version', { ...L2, depth: 2 }), ...GIT(102), w(100, ':')];
      const AC = [[['.', './lib.sh']], [[':']]];
      eq(runW(". ./lib.sh; :", AC, WO(evAC)), ['miss-exec:git'], 'PS4 gap: the brief\'s string — the PS4 fork after a sourced null-body call is judged');
      eq(runW(". ./lib.sh; :", AC, WO(evAC, { writes: false })), ['miss-exec:git'], 'PS4 gap: the brief\'s string, without the writes (the record-order reading) — judged too');
      eq(runW(". ./lib.sh; :", AC, WO(evAC.filter((e, i) => i !== 1))), [], 'PS4 gap: control — with no record naming PS4 the fork takes the sourced call\'s record (the residual the gap closes)');
      // A record that never reached the log names PS4 by its write (`{ PS4=…; } 247>/dev/null`).
      const evS = [BASH, w(100, PS4R, P, '/dev/null'), ...evAC.slice(2)];
      eq(TW(WO(evS)).t.unresolved.get(102), { why: 'ps4' }, 'PS4 gap: a record naming PS4 that went to /dev/null makes its shell a gap all the same');
      // A fork image inherits the PS4: a subshell's own PS4 fork is judged.
      const S1 = { sub: 1, top: 100 };
      const evF = [BASH, w(100, PS4R), ['c', 100, 101], w(101, '. ./lib.sh', S1), w(101, 'env git --version', { ...S1, src: './lib.sh', depth: 2 }),
        ['c', 101, 103], ['x', 103, '/usr/bin/env', ['env', 'git', '--version']], ['x', 103, '/usr/bin/git', ['git', '--version']], w(101, ':', S1), ['e', 101, 0], w(100, 'wait')];
      eq(TW(WO(evF)).t.unresolved.get(103), { why: 'ps4' }, 'PS4 gap: a subshell inherits the PS4 — its own fork takes none of its records');
      eq(runW("( . ./lib.sh; : ); wait", [[['.', './lib.sh']], [[':']], [['wait']]], WO(evF)), ['miss-exec:git'], 'PS4 gap: a subshell\'s PS4 fork after its sourced null-body call is judged');
      // An exec'd bash loads the prelude, which sets PS4 afresh: past its exec, the gap ends.
      const evX = [BASH, w(100, "PS4='$(:)'"), ['c', 100, 101], ['x', 101, '/usr/bin/bash', ['bash', '-c', '. ./lib.sh; :']], w(101, '. ./lib.sh', { top: 101 }),
        w(101, 'env git --version', { src: './lib.sh', top: 101, depth: 2 }), ['c', 101, 103], ['x', 103, '/usr/bin/env', ['env', 'git', '--version']], ['x', 103, '/usr/bin/git', ['git', '--version']]];
      const { x: xX, t: tX } = TW(WO(evX));
      eq([tX.unresolved.get(101), xX.indexOf(tX.launch.get(103))], [{ why: 'ps4' }, 2], 'PS4 gap: the gap shell\'s child is judged, and past that child\'s exec of bash its own sourced record launches its fork');
      eq(runW(". ./lib.sh; :", [[['bash', '-c', '. ./lib.sh; :']], [['.', './lib.sh']], [[':']]], WO(evX)), [], 'PS4 gap: control — the file\'s own `env git` in an exec\'d bash past the gap stays `script`');
      // The setter's own gap runs from its PS4 record's write to its next exec (close review round 1, 2026-10-15:
      // `PS4='$(:)'"$PS4"; exec bash -c '. ./lib.sh; :'` read the fresh bash's sourced `env git` as the string's).
      const evE = [BASH, w(100, "PS4='$(:)'"), ['x', 100, '/usr/bin/bash', ['bash', '-c', '. ./lib.sh; :']], w(100, '. ./lib.sh'),
        w(100, 'env git --version', { ...L2, depth: 2 }), ...GIT(102)];
      const { x: xE, t: tE } = TW(WO(evE));
      eq([tE.unresolved.get(102), xE.indexOf(tE.launch.get(102))], [undefined, 2], 'PS4 gap: past the setter\'s own exec of bash, its fresh image\'s sourced record launches its fork');
      eq(runW(". ./lib.sh; :", [[['bash', '-c', '. ./lib.sh; :']], [['.', './lib.sh']], [[':']]], WO(evE)), [], 'PS4 gap: control — the file\'s own `env git` after the setter exec\'d bash in place stays `script`');
      // …and starts at that write: a child cloned before the record naming PS4 is no gap child.
      const evB = [BASH, w(100, '. ./lib.sh'), w(100, 'env git --version', { ...L2, depth: 2 }), ...GIT(102), w(100, 'declare -p PS4')];
      eq(runW(". ./lib.sh; declare -p PS4", [[['.', './lib.sh']], [['declare', '-p', 'PS4']]], WO(evB)), [], 'PS4 gap: a fork cloned before the record naming PS4 keeps its launch record (the file\'s own `env git` stays `script`)');
      // Without the writes the record's place is unknown: the setter is a gap at any time.
      eq(TW(WO(evB, { writes: false })).t.unresolved.get(102), { why: 'ps4' }, 'PS4 gap: a record naming PS4 whose write strace did not see makes its shell a gap at any time');
      // A record naming PS4 in another pid leaves this shell's write order on (no case-wide switch-off): the
      // missed-call shape after an earlier `( declare -p PS4 )` reports, as without it.
      const evO = [BASH, ['c', 100, 101], w(101, 'declare -p PS4', S1), ['e', 101, 0], ...ev.slice(1)];
      eq(runW('( declare -p PS4 ); . ./lib.sh; env git --version', [[['declare', '-p', 'PS4']], [['.', './lib.sh']]], WO(evO)), ['miss-exec:git'],
        'PS4 gap: a PS4 named only in another pid leaves the write order on for this shell (its literal `env git` reports)');
      // A nameref declaration may set PS4 too (PS4 nameref row, 2026-10-16): xtrace prints the nameref's own name,
      // never its target, so `read r < ptr; declare -n r; r='$(…)'"$r"` sets PS4 with no record naming it — and the
      // fork took the sourced null-body call's record (git hidden). Any nameref declaration makes its shell a gap.
      const NRV = "r='$([[ -f ready ]] && exec env git --version >/dev/null; :)+'";
      const NRC = [[['read', 'r']], [['declare', '-n', 'r']], [['.', './lib.sh']], [[':']]];
      const evNR = [BASH, w(100, 'read r'), w(100, 'declare -n r'), w(100, NRV), ...evAC.slice(2)];
      eq(runW(". ./lib.sh; :", NRC, WO(evNR)), ['miss-exec:git'], 'PS4 nameref: a shell that declared a nameref is a trace gap — its untraced PS4 fork is judged');
      eq(TW(WO(evNR)).t.unresolved.get(102), { why: 'ps4' }, 'PS4 nameref: the launch table ties none of the nameref shell\'s records to its child (cause `ps4`)');
      eq(runW(". ./lib.sh; :", NRC, WO(evNR, { writes: false })), ['miss-exec:git'], 'PS4 nameref: without the writes (the record-order reading) — judged too');
      // A target exempts it unless a `for` header loops over its name: bash points a nameref `for` variable at each
      // word, and the header prints unexpanded (`for r in $(< ptr)` retargets `r` to PS4) — in the log or by its write.
      const evNF = [BASH, w(100, 'declare -n r=q'), w(100, 'for r in $(< ptr)'), w(100, NRV), ...evAC.slice(2)];
      eq(TW(WO(evNF)).t.unresolved.get(102), { why: 'ps4' }, 'PS4 nameref: a nameref with a target that a `for` header loops over is a gap');
      // `+=` on a nameref declaration appends to the target's NAME (close review round 1, 2026-10-16):
      // `declare -n r=PS; declare -n r+=4` points r at PS4 with neither record naming it.
      const evNA = [BASH, w(100, 'declare -n r=PS'), w(100, 'declare -n r+=4'), w(100, NRV), ...evAC.slice(2)];
      eq(TW(WO(evNA)).t.unresolved.get(102), { why: 'ps4' }, 'PS4 nameref: `declare -n r+=4` appends to the target name — a gap');
      eq(runW(". ./lib.sh; :", NRC, WO(evNA)), ['miss-exec:git'], 'PS4 nameref: the appended-target shape\'s untraced PS4 fork is judged');
      // `u` in the same nameref declaration uppercases the stored name (close review round 2, 2026-10-16):
      // `declare -nu r=ps4` points r at PS4 while xtrace prints `ps4`.
      const evNU = [BASH, w(100, 'declare -nu r=ps4'), w(100, NRV), ...evAC.slice(2)];
      eq(TW(WO(evNU)).t.unresolved.get(102), { why: 'ps4' }, 'PS4 nameref: `declare -nu r=ps4` uppercases its target to PS4 — a gap');
      const evNW = [BASH, w(100, 'declare -n r=q'), w(100, 'for r in $(< ptr)', P, '/dev/null'), w(100, NRV), ...evAC.slice(2)];
      eq(TW(WO(evNW)).t.unresolved.get(102), { why: 'ps4' }, 'PS4 nameref: the same with the `for` header sent to /dev/null (read by its write)');
      eq(runW(". ./lib.sh; :", NRC, WO([BASH, w(100, 'declare -n r=q'), w(100, NRV), ...evAC.slice(2)])), [],
        'PS4 nameref: control — a nameref with a fixed target (no `for` over it) is no gap: the fork takes the sourced call\'s record');
      // A nameref declaration that never reached the log counts by its write.
      const evNS = [BASH, w(100, 'declare -n r', P, '/dev/null'), w(100, NRV), ...evAC.slice(2)];
      eq(TW(WO(evNS)).t.unresolved.get(102), { why: 'ps4' }, 'PS4 nameref: a nameref declaration that went to /dev/null makes its shell a gap all the same');
      eq(runW(". ./lib.sh; :", NRC, WO([BASH, w(100, 'read r'), w(100, 'declare -i r'), w(100, NRV), ...evAC.slice(2)])), [],
        'PS4 nameref: control — a `declare -i` (no nameref) leaves the fork the sourced call\'s record');
      eq(runW(". ./lib.sh; declare -n r", [[['.', './lib.sh']], [['declare', '-n', 'r']]], WO([...evB.slice(0, -1), w(100, 'declare -n r')])), [],
        'PS4 nameref: a fork cloned before the nameref declaration keeps its launch record');
      eq([['declare', '-n', 'r'], ['local', '-n', 'l'], ['typeset', '-gn', 't'], ['builtin', 'declare', '-nr', 'z'], ['declare', '-i', '-n', '--', 'r'], ['declare', '-n', 'r='],
        ['local', '-n', 'a=b', 'c'], ['declare', '-p', 'PS4'], ['declare', '-n', 'r=q'], ['declare', '-n'], ['declare', '-a', 'n'], ['declare', '--', '-n'], ['readonly', '-n', 'r'],
        ['declare', '-i', 'x'], ['declare', '-n', 'r+=4'], ['typeset', '-n', '--', 'r+=4'], ['declare', 'r+=4'],
        ['declare', '-nu', 'r=ps4'], ['declare', '-n', '-u', 'r=ps4'], ['declare', '-n', 'r=ps4'], ['declare', '-nl', 'r=ps4'], ['declare', '-u', 'r=ps4']].map((x) => A.maySetPs4(x)),
      [true, true, true, true, true, true, true, true, false, false, false, false, false, false, true, true, false, true, true, false, false, false],
      'PS4 nameref: maySetPs4 reads a nameref operand with no, an empty or an appended (`+=`) target (`-n` in any option word of declare / typeset / local), never a fixed target, an operand `-n` or `readonly -n`');
      eq([A.maySetPs4(['declare', '-n', 'r=q'], new Set(['r'])), A.maySetPs4(['declare', '-n', 'r=q'], new Set(['s']))], [true, false],
        'PS4 nameref: maySetPs4 reads a fixed-target nameref a `for` header loops over (`forNames`) as a setter');
      // With no record that may set PS4 (none at all: close review round 4's nameref shape before the 2026-10-16 row),
      // the order's tie hands the untraced fork the sourced call's record — and compare still reports git,
      // because it reports what either reading finds (the launch channel can add a finding, never remove one).
      const ev4 = ev3.filter((e, i) => i !== 1);
      const { x: x4, t: t4 } = TW(WO(ev4));
      eq(x4.indexOf(t4.launch.get(102)), 4, 'write order: with no record naming PS4, the order alone ties the untraced fork to the sourced call (why compare takes the union)');
      eq(runW(". ./lib.sh; :", [[['.', './lib.sh']], [[':']]], WO(ev4)), ['miss-exec:git'],
        'write order: compare reports a finding either reading finds — the record-order reading judges the fork past the ambiguous record');
      const xB = A.parseXtrace(WO(ev4).xt);
      const tB = A.attribution(WO(ev4).st, xB, '', '/tmp/oracle/xtrace', { launchOrder: false });
      eq([tB.launch.has(102), tB.unresolved.get(102)], [false, { why: 'lost', by: { pid: 102, why: 'recursion' } }],
        'write order: `launchOrder: false` is the record-order reading (compare\'s second): the ambiguous record poisons the fork');
      // The record must be the parent's current image's: a fork of a bash exec'd in place with no record of
      // its own since (`exec -a sh bash -c …`, untraced) takes none of the replaced image's records.
      const evI = [BASH, w(100, '. ./lib.sh'), w(100, 'env git --version', { ...L2, depth: 2 }), ['x', 100, '/usr/bin/bash', ['sh', '-c', 'env git --version']], ...GIT(102)];
      eq(TW(WO(evI)).t.launch.has(102), false, 'write order: a fork of a freshly exec\'d image takes no record of the image it replaced');
      // An unknown order: the record-order rules answer (here the queue's first record — the residual).
      const { x: xF, t: tF } = TW(WO([...ev.slice(0, 4), ['w', 101, `${N(100, 1, P)}case x in\n`], ...ev.slice(4)]));
      eq(xF.indexOf(tF.launch.get(102)), 1, 'write order: where the parent\'s order is unknown the record-order rules answer (the queue\'s first record)');
    }
    // [exec] The not-found-exec brief: under execfail an `exec` whose PATH lookup found nothing makes no
    // execve; its record spells the later successful run, which before the channel took it as its own
    // and cut the image there — the runtime function `f` and its git read as the string's.
    {
      // An image that wrote no record before its exec has no in-place record from an older image: the
      // last record written belongs to the image the previous exec replaced.
      {
        const { x, t } = TW(WO([BASH, w(100, 'exec bash'), ['x', 100, '/usr/bin/bash', ['bash']], ['x', 100, '/usr/bin/bash', ['bash']]]));
        const ex = t.st.procs.get(100).execs.filter((e) => e.ok);
        eq([x.indexOf(t.inPlaceRecord(100, ex[1])), t.inPlaceRecord(100, ex[2])], [0, null],
          'write order: a shell exec\'d by an image that wrote nothing takes no record of the image before it');
      }
      const FN = { top: 100, src: 'environment', fn: 'f' };
      const head = (lit) => [BASH, w(100, 'shopt -s execfail'),
        ...(lit ? [] : [['c', 100, 101], w(101, 'cat body', { sub: 1, top: 100, depth: 2 }), ['x', 101, '/usr/bin/cat', ['cat', 'body']], w(100, "eval 'f(){ git --version; }'", { ...P, cmd: 'eval "$(cat body)"' })]),
        w(100, 'P=/usr/bin'), w(100, 'PATH=/nonexistent')];
      const tail = (lit) => [w(100, 'PATH=/usr/bin'), w(100, 'f'), w(100, 'git --version', lit ? { top: 100, fn: 'f' } : FN), ['c', 100, 102], ['x', 102, '/usr/bin/git', ['git', '--version']]];
      for (const [what, rec, execs] of [
        ['`exec env bash`', 'exec env bash', [['x', 100, '/usr/bin/env', ['env', 'bash']], ['x', 100, '/usr/local/bin/bash', ['bash'], true], ['x', 100, '/usr/bin/bash', ['bash']]]],
        ['`exec bash`', 'exec bash', [['x', 100, '/usr/bin/bash', ['bash']]]],
      ]) {
        const c = `shopt -s execfail; eval "$(cat body)"; P=$PATH; PATH=/nonexistent; ${rec}; PATH=$P; f; ${rec} <<< ':'`;
        const cmds = [[['shopt', '-s', 'execfail']], [['cat', 'body'], ['$()'], '0.1'], [['eval', '']], [['bash']], [['f']], [['bash']], [[':'], ['bash <<<'], '0.2']];
        const evX = [...head(false), w(100, rec), ...tail(false), w(100, rec), ...execs, w(100, ':')];
        eq(runW(c, cmds, WO(evX)), [], `write order: a runtime function called after a not-found ${what} (execfail, no execve) runs the file's text`);
        eq(runW(c, cmds, WO(evX, { writes: false })), ['miss-exec:git'], `write order: control — without the writes, the not-found ${what}'s record still cuts the image early`);
        const { x, t } = TW(WO(evX));
        eq(x.filter((r) => r.pid === 100).map((r) => t.images.of.get(r)).slice(-2), ['100:0', `100:${execs.length === 1 ? 1 : 2}`],
          `write order: the image a not-found ${what} precedes is cut at the successful exec's own record`);
        const lit = [...head(true), w(100, rec), ...tail(true), w(100, rec), ...execs, w(100, ':')];
        eq(runW(c.replace('eval "$(cat body)"', 'f(){ git --version; }'), [[['shopt', '-s', 'execfail']], [['bash']], [['f']], [['bash']], [[':'], ['bash <<<'], '0.1']], WO(lit)), ['miss-exec:git'],
          `write order: control — a literal \`f(){ git --version; }\` before a not-found ${what} is judged`);
      }
    }
    // [in place] Origin reads an in-place tie only where it is sure (in-place row, close review round 1,
    // 2026-10-18): with the pid's write order known, only the image's last record before the execve;
    // with it unknown, never a record that launched a fork. The literal `{ exec bash -c …; } 247>/dev/null`
    // writes its record outside the log, and the record-order fallback tied it to lib.sh's own earlier
    // `bash -c 'git --version'` — the file's origin, the literal git hidden (real bash, the close review).
    {
      const GC = "bash -c 'git --version'";
      const BGV = ['bash', '-c', 'git --version'];
      const SRC = [[['.', './lib.sh']], [BGV, [], '0.2']];
      const kid = [['c', 100, 101], ['x', 101, '/usr/bin/bash', BGV], w(101, 'git --version', { top: 101 }), ['x', 101, '/usr/bin/git', ['git', '--version']]];
      const tailX = [w(100, `exec ${GC}`, P, '/dev/null'), ['x', 100, '/usr/bin/bash', BGV], w(100, 'git --version'), ['x', 100, '/usr/bin/git', ['git', '--version']]];
      const evF = [BASH, w(100, '. ./lib.sh'), w(100, GC, { ...L2, depth: 2 }), ...kid, ...tailX];
      eq(runW(". ./lib.sh; { exec bash -c 'git --version'; } 247>/dev/null", SRC, WO(evF)), ['miss-exec:git'],
        'in place: a literal exec whose record went outside the log is not tied to the file\'s earlier forking record (order known)');
      eq(runW(". ./lib.sh; { exec bash -c 'git --version'; } 247>/dev/null", SRC, WO(evF, { writes: false })), ['miss-exec:git'],
        'in place: the same with the order unknown — a record that launched a fork never ties an in-place exec for origin');
      const evU = [BASH, w(100, '. ./lib.sh'), w(100, GC, { ...L2, depth: 2 }), ...tailX];
      eq(runW(". ./lib.sh; { exec bash -c 'git --version'; } 247>/dev/null", SRC, WO(evU)), ['miss-exec:git'],
        'in place: with the order known, an earlier file record that launched nothing is not the exec\'s either (the last write was outside the log)');
      eq(runW(". ./lib.sh; { exec bash -c 'git --version'; } 247>/dev/null", SRC, WO(evU, { writes: false })), [],
        'in place: residual — with the order unknown, an earlier file record that launched nothing still ties the exec (`script`)');
      const evS = [BASH, w(100, '. ./lib.sh'), w(100, `exec ${GC}`, { ...L2, depth: 2 }), ['x', 100, '/usr/bin/bash', BGV], w(100, 'git --version'), ['x', 100, '/usr/bin/git', ['git', '--version']]];
      eq([runW('. ./lib.sh; :', [[['.', './lib.sh']], [[':']]], WO(evS)), runW('. ./lib.sh; :', [[['.', './lib.sh']], [[':']]], WO(evS, { writes: false }))], [[], []],
        'in place: control — a sourced `exec bash -c` whose record is its last write is the file\'s, the order known or not');
    }
  }
  // An unresolved tie is named in the finding's diagnostics (`unresolved`), not only judged.
  const runF = (c, cmds, st, xt, stderr = '') => A.compare({ c, ex: view(cmds),
    verdict: null, st, xt: A.parseXtrace(xt), builtins: new Set(['eval', 'echo', 'true', 'cd', ':', 'trap', '[[']), timedOut: false, tokenize, stderr })
    .findings.filter((f) => f.kind === 'miss-exec').map((f) => [`${f.kind}:${f.name}`, f.unresolved || null]);
  // A shell whose trace may have stopped (a `builtin set +x`): its child is `gap`.
  eq(runF(". ./lib.sh; builtin set +x; bash -c 'git --version'; :", [[['.', './lib.sh']], [['set', '+x']], [['bash', '-c', 'git --version']], [[':']]],
    ST(root, [100, 102], [102, ['bash', '-c', 'git --version']], [102, ['git', '--version']]),
    `${N(100, 1, { top: 100 })}. ./lib.sh\n${N(100, 1, { top: 100 })}builtin set +x\n${N(100, 1, { top: 100 })}bash -c 'git --version'\n${N(102, 1, { top: 102 })}git --version\n${N(100, 1, { top: 100 })}:\n`),
  [['miss-exec:git', [{ pid: 102, why: 'gap' }]]], 'attribution: a finding under a shell whose trace may have stopped names the tie `gap`');
  // After a record-less, exec-less fork that exited 1 (a failed redirection): `lost`, by that fork.
  eq(runF(". ./lib.sh; env bash -c 'git --version'; :", [[['.', './lib.sh']], [['env', 'bash', '-c', 'git --version']], [[':']]],
    ST(root, [100, 101], [101, { exit: 1 }], [100, 102], [102, ['env', 'bash', '-c', 'git --version']], [102, ['bash', '-c', 'git --version']]),
    `${N(100, 1, { top: 100 })}. ./lib.sh\n${N(100, 2, { src: './lib.sh', top: 100 })}env bash -c 'git --version'\n${N(100, 1, { top: 100 })}env bash -c 'git --version'\n${N(102, 1, { top: 102 })}git --version\n${N(100, 1, { top: 100 })}:\n`),
  [['miss-exec:git', [{ pid: 102, why: 'lost', by: { pid: 101, why: 'exit', exit: 1 } }]]], 'attribution: a finding after a failed fork names the tie `lost`, by that fork and its exit status');
  // No record of its argv left anywhere (the parent printed none): `none`.
  eq(runF('x', [[['x']]], ST(root, [100, 101], [101, ['bash', '-c', 'git --version']]), `${N(101, 1, { top: 101 })}git --version\n`),
    [['miss-exec:git', [{ pid: 101, why: 'none' }]]], 'attribution: a finding under a child no record launched names the tie `none`');
  // An in-place shell exec with no record of its own: `in-place`.
  eq(runF('x', [[['x']]], ST(root, [100, ['bash', '-c', 'git --version']]), `${N(100, 1, { top: 100 })}git --version\n`),
    [['miss-exec:git', [{ pid: 100, why: 'in-place', argv: ['bash', '-c', 'git --version'] }]]], 'attribution: a finding in an image exec\'d in place with no record names the tie `in-place`');
  // A pid whose launch record is its own speaks only after its exec: a child it forked before that
  // exec names `own-before-exec` (a subshell's literal `bash -c`, before the sourced `exec bash -c
  // true` that is the subshell's own launch record).
  eq(runF("( bash -c 'git --version'; . ./lib.sh )", [[['bash', '-c', 'git --version'], [], '0.1'], [['.', './lib.sh'], [], '0.1']],
    ST(root, [100, 101], [101, 102], [102, ['bash', '-c', 'git --version']], [102, ['git', '--version']], [101, ['bash', '-c', 'true']]),
    `${N(101, 1, { sub: 1, top: 100 })}bash -c 'git --version'\n${N(102, 1, { top: 102 })}git --version\n${N(101, 1, { sub: 1, top: 100 })}. ./lib.sh\n`
      + `${N(101, 2, { src: './lib.sh', sub: 1, top: 100 })}exec bash -c true\n${N(101, 1, { top: 101 })}true\n`),
  [['miss-exec:git', [{ pid: 101, why: 'own-before-exec' }]]], 'attribution: a finding under a fork made before its parent\'s own launch record speaks names the tie `own-before-exec`');
  // A sourced coproc's child (coproc-true row, 2026-10-14): its `env` execs `bash -c true` in place;
  // that bash's `true` is judged after env (recordTime), where the pid's own record from lib.sh speaks
  // — the file's, not the string's. Was a false `miss-builtin:true`, `own-before-exec`.
  eq(A.compare({ c: '. ./lib.sh; :', ex: { commands: [{ words: ['.', './lib.sh'], via: [], scope: '0' }, { words: [':'], via: [], scope: '0' }], opaque: [] }, verdict: null,
    st: ST(root, [100, 101], [101, ['env', 'bash', '-c', 'true']], [101, ['bash', '-c', 'true']]),
    xt: A.parseXtrace(`${N(100, 1, { top: 100 })}. ./lib.sh\n${N(101, 2, { src: './lib.sh', sub: 1, top: 100 })}env bash -c true\n${N(101, 1, { top: 101 })}true\n${N(100, 1, { top: 100 })}:\n`),
    builtins: new Set(['true', ':', '.']), timedOut: false, tokenize, stderr: '' }).findings.map((f) => [`${f.kind}:${f.name}`, f.unresolved || null]),
  [], 'attribution: a sourced `coproc env bash -c true` reports nothing — its bash\'s `true` is judged after the `env` it replaced');
  // An in-place exec of an external wrapper (`timeout 5 bash -c …` as the string's last command): the
  // shell it forked was launched by the wrapper run's keyed record, so a literal body's git is judged
  // with no unknown tie (exec-timeout row, 2026-10-21; this cell named `in-place` before, flipped by the
  // operator's ruling "Flip them (Recommended)"). With no such record (one written outside the log), the
  // tie is unknown and named `in-place` by the run's first wrapper, as before — two wrappers deep too.
  const stTO = ST(root, [100, ['timeout', '5', 'bash', '-c', 'git --version']], [100, 101], [101, ['bash', '-c', 'git --version']]);
  eq(runF("timeout 5 bash -c 'git --version'", [[['timeout', '5', 'bash', '-c', 'git --version']]], stTO,
    `${N(100, 1, { top: 100 })}timeout 5 bash -c 'git --version'\n${N(101, 1, { top: 101 })}git --version\n`),
  [['miss-exec:git', null]], 'attribution: an in-place wrapper exec\'s keyed record launched the shell it forked: a literal body is judged, no tie unknown');
  eq(runF("{ timeout 5 bash -c 'git --version'; } 247>/dev/null", [[['timeout', '5', 'bash', '-c', 'git --version']]], stTO,
    `${N(101, 1, { top: 101 })}git --version\n`),
  [['miss-exec:git', [{ pid: 100, why: 'in-place', argv: ['timeout', '5', 'bash', '-c'] }]]], 'attribution: an in-place wrapper exec with no record is named on the walk from the shell it forked');
  eq(runF("{ exec nice timeout 5 bash -c 'git --version'; } 247>/dev/null", [[['nice', 'timeout', '5', 'bash', '-c', 'git --version']]],
    ST(root, [100, ['nice', 'timeout', '5', 'bash', '-c', 'git --version']], [100, ['timeout', '5', 'bash', '-c', 'git --version']], [100, 101], [101, ['bash', '-c', 'git --version']]),
    `${N(101, 1, { top: 101 })}git --version\n`),
  [['miss-exec:git', [{ pid: 100, why: 'in-place', argv: ['nice', 'timeout', '5', 'bash'] }]]], 'attribution: an in-place run of two wrappers with no record is named by its first wrapper on the walk from the shell it forked');
  // More than eight ties: the first eight, then a count of the rest.
  {
    const u = A.attribution(ST(root), A.parseXtrace('')).unresolvedOn(Array.from({ length: 10 }, (_, i) => ({ pid: i, why: 'in-place' })));
    eq([u.length, u[8]], [9, { why: 'truncated', more: 2 }], 'attribution: past eight unresolved ties, one `truncated` entry counts the rest');
  }
  // A launch map the table did not build is refused, never silently rebuilt (it would drop the
  // caller's map and compare's stderr).
  {
    let msg = null;
    try { A.runtimeContext({ commands: [], opaque: [] }, 'x', tokenize).attach(ST(root), new Map(), []); } catch (e) { msg = e.message; }
    ok(/attribution table/.test(msg || ''), 'attribution: rt.attach refuses a map launchSources did not return');
  }
  // Only the in-place ties a lookup consulted: `exec env bash -c 'exec env true'` execs env in place
  // twice with no record of either, but the finding's lookups read the two bash images, never the env
  // execs — no tie is named (Codex pre-steer pass 3: an earlier walk named every unmatched in-place exec).
  eq(runF("exec env bash -c 'exec env true'", [[['x']]],
    ST(root, [100, ['env', 'bash', '-c', 'exec env true']], [100, ['bash', '-c', 'exec env true']], [100, ['env', 'true']], [100, ['true']]),
    `${N(100, 1, { top: 100 })}exec env bash -c 'exec env true'\n${N(100, 1, { top: 100 })}exec env true\n`),
  [['miss-exec:true', null]], 'attribution: control — a finding names no in-place tie its lookups never consulted');
  // A table is one case's: another case's trace is refused.
  {
    const st = ST(root, [100, 101], [101, ['bash', '-c', 'x']]);
    const x = A.parseXtrace(`${N(100, 1, { top: 100 })}bash -c x\n`);
    const launch = A.launchSources(st, x);
    let msg = null;
    try { A.runtimeContext({ commands: [], opaque: [] }, 'x', tokenize).attach(st, launch, A.parseXtrace(`${N(100, 1, { top: 100 })}bash -c x\n`)); } catch (e) { msg = e.message; }
    ok(/another case/.test(msg || ''), 'attribution: rt.attach refuses a table built from another case\'s trace');
  }
  // `enable` may have run whenever any reading names it: `command -x enable` (bash rejects the option)
  // still ends the not-found claims, so a failed lookup does not take a missed function call's record
  // and lend the file's next record to the string's literal (Codex pre-steer pass 2, 2026-10-14).
  {
    const L = { src: './lib.sh', top: 100 };
    eq(run(". ./lib.sh; env bash -c 'git --version'; :", [[['.', './lib.sh']], [['env', 'bash', '-c', 'git --version']], [[':']]],
      ST(root, [100, 101], [101, { exit: 127 }], [100, 102], [102, ['env', 'bash', '-c', 'git --version']], [102, ['bash', '-c', 'git --version']]),
      `${N(100, 1, { top: 100 })}. ./lib.sh\n${N(100, 2, L)}command -x enable\n${N(100, 2, L)}env bash -c 'git --version'\n${N(100, 2, L)}unset -f env\n`
        + `${N(100, 2, L)}PATH=/nonexistent env bash -c 'git --version'\n${N(100, 1, { top: 100 })}env bash -c 'git --version'\n${N(102, 1, { top: 102 })}git --version\n${N(100, 1, { top: 100 })}:\n`,
      './lib.sh: line 1: command: -x: invalid option\n./lib.sh: line 5: env: command not found\n'),
    ['miss-exec:git'], 'attribution: a rejected `command -x enable` still ends the not-found claims — the literal stays judged');
  }
  // Control: the string's own literal launch is a tie made — no diagnostics.
  eq(runF("bash -c 'git --version'", [[['bash', '-c', 'git --version']]], ST(root, [100, 101], [101, ['bash', '-c', 'git --version']]),
    `${N(100, 1, { top: 100 })}bash -c 'git --version'\n${N(101, 1, { top: 101 })}git --version\n`),
  [['miss-exec:git', null]], 'attribution: control — a finding whose every tie is made carries no `unresolved`');
  // A bash image traces only when it loaded the prelude, which opens the trace log for writing in that
  // image (`exec 247>>"$ORACLE_XT"`): one exec'd as `sh` (posix mode reads no BASH_ENV) prints no record,
  // so its execs are observed, as dash's are, and its forks name the tie `untraced-shell` (bash-run-as-sh row,
  // 2026-10-14). Before, every bash image's execs were skipped as xtrace's: `exec -a sh bash -c
  // 'git --version; :'` hid git.
  {
    const LOG = '/tmp/oracle/xtrace';
    const open = (pid, file = LOG) => `${pid}    openat(AT_FDCWD</tmp/oracle/w>, "${file}", O_WRONLY|O_CREAT|O_APPEND, 0666) = 3<${file}>`;
    const ex = (pid, argv) => `${pid}    execve("/usr/bin/${argv[0] === 'sh' ? 'bash' : argv[0]}", ${JSON.stringify(argv)}, 0x1 /* 3 vars */) = 0`;
    const SH = ['sh', '-c', 'git --version; :'];
    const st = (...lines) => A.parseStrace(lines.join('\n'));
    const asSh = (secondOpen, file = LOG) => st(ex(100, ['bash', '-c', 'x']), open(100), ex(100, SH), ...(secondOpen ? [open(100, file)] : []),
      `100    clone(child_stack=NULL, flags=SIGCHLD) = 101`, ex(101, ['git', '--version']));
    const xt = A.parseXtrace(`${N(100, 1, { top: 100 })}exec -a sh bash -c 'git --version; :'\n`);
    const cmds = { commands: [{ words: ['bash', '-c', 'git --version; :'], via: [], scope: '0' }, { words: [':'], via: ['bash -c'], scope: '0' }], opaque: [] };
    const F = (s, traceLog) => A.compare({ c: "exec -a sh bash -c 'git --version; :'", ex: cmds, verdict: null, st: s, xt, builtins: new Set([':']), timedOut: false, tokenize, stderr: '', traceLog })
      .findings.map((f) => [`${f.kind}:${f.name}`, f.unresolved || null]);
    eq(F(asSh(false), LOG), [['miss-exec:git', [{ pid: 101, why: 'untraced-shell' }, { pid: 100, why: 'in-place', argv: SH }]]],
      'untraced bash: an image exec\'d as `sh` that never opened the trace log is observed through execve — its git is a miss, its fork\'s tie `untraced-shell`');
    eq(F(asSh(true), LOG), [], 'untraced bash: control — the same image after it opened the trace log is a tracing bash (its execs are xtrace\'s)');
    eq(F(asSh(true, '/tmp/elsewhere'), LOG), F(asSh(false), LOG), 'untraced bash: an image whose trace goes to another file (ORACLE_XT moved) traces nothing the oracle reads');
    eq(F(asSh(false), null), [], 'untraced bash: control — with no trace log named (a hand-built trace), every bash image traces, as before');
    const t = A.attribution(asSh(false), xt, null, LOG);
    eq([t.traces(100, asSh(false).procs.get(100).execs[1].at), t.traces(101, Infinity), t.untracedShells], [true, false, 1],
      'untraced bash: the table answers per image — the first traces, the `sh` image and its fork do not');
    // Like dash's, an untraced bash's builtins are invisible: no over-extraction is judged where one ran.
    const posix = st(ex(100, ['bash', '-c', 'x']), open(100), `100    clone(child_stack=NULL, flags=SIGCHLD) = 101`, ex(101, ['bash', '--posix', '-c', ':']));
    const over = (traceLog) => A.compare({ c: "bash --posix -c ':'", ex: { commands: [{ words: ['bash', '--posix', '-c', ':'], via: [], scope: '0' }, { words: [':'], via: ['bash -c'], scope: '0' }], opaque: [] },
      verdict: null, st: posix, xt: A.parseXtrace(`${N(100, 1, { top: 100 })}bash --posix -c :\n`), builtins: new Set([':']), timedOut: false, tokenize, stderr: '', traceLog })
      .findings.map((f) => `${f.kind}:${f.name}`);
    eq([over(LOG), over(null)], [[], ['over::']], 'untraced bash: no `over` where a bash traced nothing (its `:` is unseen); control — the same trace with every bash tracing reports it');
  }
}

// rc files of an interactive / login shell (the sandboxed half is in section 3).
{
  const N = (pid, depth = 1, { src = '', fn = '', sub = 0 } = {}) => `${'+'.repeat(depth)}\x01${pid}\x03${src}\x04${fn}\x05${sub}\x02 `;
  const st = A.parseStrace([
    '200    execve("/usr/bin/bash", ["bash", "-c", "x"], 0x1 /* 3 vars */) = 0',
    '200    clone(child_stack=NULL, flags=SIGCHLD) = 201',
    '201    execve("/usr/bin/bash", ["bash", "-ic", "git --version"], 0x1 /* 3 vars */) = 0',
    '201    clone(child_stack=NULL, flags=SIGCHLD) = 202',
    '202    execve("/usr/bin/timeout", ["timeout", "3", "tmux", "has-session"], 0x1 /* 3 vars */) = 0',
    '202    clone(child_stack=NULL, flags=SIGCHLD) = 203',
    '203    execve("/usr/bin/tmux", ["tmux", "has-session"], 0x1 /* 3 vars */) = 0',
    '201    clone(child_stack=NULL, flags=SIGCHLD) = 204',
    '204    execve("/usr/bin/git", ["git", "--version"], 0x1 /* 3 vars */) = 0',
  ].join('\n'));
  const xt = A.parseXtrace(`${N(201, 1, { src: '/etc/bash.bashrc' })}. /tmp/oracle-rc/bash.bashrc\n`
    + `${N(202, 3, { src: '/home/u/.bashrc', sub: 1 })}timeout 3 tmux has-session\n${N(201)}git --version\n`);
  const run = (cmds) => A.compare({ c: "bash -ic 'git --version'", ex: { commands: cmds.map((words) => ({ words, via: [] })), opaque: [] },
    verdict: null, st, xt, builtins: new Set(), timedOut: false }).findings.map((f) => `${f.kind}:${f.name}`);
  eq(run([['bash', '-ic', 'git --version'], ['git', '--version']]), [], 'rc: a command an interactive shell\'s rc file launched is the file\'s, not the string\'s');
  eq(run([['bash', '-ic', 'git --version']]), ['miss-exec:git'], 'rc: control — the -c body\'s own unextracted command is still a miss');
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
    {
      // rc files, in the sandbox: a `bash -ic` reads /etc/bash.bashrc then ~/.bashrc and never
      // BASH_ENV. Before the rc hook the oracle reported the ~/.bashrc command (`uname`, via a
      // wrapper) as the string's and never saw the body's `git` at all. A stub lib that reports
      // only the `bash -ic` itself makes the body's git the control that must be reported.
      const lib = path.join(scratch, 'stub-lib');
      fs.mkdirSync(lib, { recursive: true });
      fs.writeFileSync(path.join(lib, 'shell-commands.js'), "exports.extractCommands = () => ({ commands: [{ words: ['bash', '-ic', 'git --version'], via: [], scope: '0' }], opaque: [], markers: {}, redirects: [] });\n");
      fs.writeFileSync(path.join(lib, 'deny-rules.js'), 'exports.evaluate = () => null;\n');
      const r = await O.runCase(st.filter, lib, { c: "bash -ic 'git --version'", fixtures: [['file', '~/.bashrc', 'timeout 3 uname >/dev/null\n']] }, CASE_T5);
      const got = (r.findings || []).map((f) => `${f.kind}:${f.name}`);
      ok(!got.includes('miss-exec:uname'), `rc: a command ~/.bashrc of a \`bash -ic\` ran is the file's, not the string's${got.includes('miss-exec:uname') ? ` — got ${got}` : ''}`);
      ok(got.includes('miss-exec:git'), `rc: control — the -ic body is traced, and its unextracted git is a miss${got.includes('miss-exec:git') ? '' : ` — got ${got.join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
    }
    {
      // Runtime scope, in the sandbox: real bash prints the traces section 2 models. The lib is
      // HEAD's extractor with the command under test removed from its view (the shape a real
      // extractor miss has); each literal command must be reported, each runtime one not.
      const minus = (id, drop) => {
        const d = path.join(scratch, `lib-minus-${id}`);
        fs.mkdirSync(d, { recursive: true });
        for (const f of ['shell-tokenize.js', 'deny-rules.js', 'bash-bracket.js']) fs.copyFileSync(path.join(REPO, 'dhx', 'lib', f), path.join(d, f));
        fs.copyFileSync(path.join(REPO, 'dhx', 'lib', 'shell-commands.js'), path.join(d, 'shell-commands-full.js'));
        fs.writeFileSync(path.join(d, 'shell-commands.js'), `const F = require('./shell-commands-full.js');\nconst DROP = new Set(${JSON.stringify(drop)});\n`
          + 'module.exports = { ...F, extractCommands: (c) => { const ex = F.extractCommands(c); '
          + 'return { ...ex, commands: (ex.commands || []).filter((k) => !(k.words && DROP.has(String(k.words[0]).split(\'/\').pop()))) }; } };\n');
        return d;
      };
      const TRAP = "set -T; trap '[[ $BASH_COMMAND == : && $BASHPID != $$ ]] && git --version' DEBUG; eval \"$(cat f)\"";
      const cells = [
        ['trap-group', TRAP, ': | { :; }\n', ['git'], true, 'a literal DEBUG trap firing in a `{ … }` pipeline stage forked from runtime eval text'],
        ['trap-subst', TRAP, 'echo $(:)\n', ['git'], true, 'a literal DEBUG trap firing in a `$( )` of runtime eval text'],
        ['bash-c-fn', "eval \"$(cat f)\"; bash -c 'worker() { git --version; }; worker'", 'worker() { :; }\n', ['git'], true, 'a function a literal `bash -c` body defines, after runtime text defined the name'],
        ['eval-fn', "eval \"$(cat f)\"; eval 'worker() { git --version; }'; worker", 'worker() { :; }\n', ['git'], true, 'a function a literal eval operand defines, after runtime text defined the name'],
        ['resolved-eval-fn', "eval \"$(cat f)\"; A='worker() { git --version; }'; eval \"$A\"; worker", 'worker() { :; }\n', ['git'], true, 'a function a resolved literal eval body (`A=…; eval "$A"`) defines, after runtime text defined the name'],
        ['no-carrier', "eval \"$(cat f)\"; bash -c 'worker() { git --version; }; worker'", 'worker() { :; }\n', ['git', 'bash', 'worker'], true, 'the same, with the `bash -c` carrier itself missing from the extractor\'s view (image scope alone)'],
        ['no-carrier-fork', "eval \"$(cat f)\"; bash -c 'worker() { git --version; }; worker'; :", 'worker() { :; }\n', ['git', 'bash', 'worker'], true, 'the same in a separate process (the `bash -c` forked, not run in place), its carrier missing too'],
        ['trap-in-fn', "set -T; trap '[[ $BASH_COMMAND == : && ${FUNCNAME[0]-} == worker ]] && git --version' DEBUG; eval \"$(cat f)\"; worker", 'worker() { :; }\n', ['git'], true, 'a literal DEBUG trap firing inside a runtime-defined function'],
        ['trap-in-fn-stage', "set -T; trap '[[ $BASH_COMMAND == : && $BASHPID != $ ]] && git --version' DEBUG; eval \"$(cat f)\"; eval \"$(cat g)\"", 'worker() { :; }\n', ['git'], true, 'the same trap inside a runtime-defined function a pipeline stage of runtime eval text calls',
          [['file', 'g', 'worker | cat\n']]],
        ['trap-exits', "set -T; trap 'if [[ $BASH_COMMAND == : && $BASHPID != $$ ]]; then git --version; exit; fi' DEBUG; eval \"$(cat f)\"", ': | { :; }\n', ['git'], true, 'a literal DEBUG trap that exits a `{ … }` stage of runtime eval text before its body runs'],
        ['err-on-eval', "trap 'git --version' ERR; eval \"$(cat f)\"", 'false && :\n', ['git'], true, 'a literal ERR trap fired for a runtime eval itself'],
        ['trap-backslash', "set -T; trap 'if [[ $BASH_COMMAND == : && $BASHPID != $$ ]]; then g\\it --version; exit; fi' DEBUG; eval \"$(cat f)\"", ': | { :; }\n', ['git'], true, 'a literal trap that exits, spelling git `g\\it`'],
        ['trap-nested', "set -T; trap 'if [[ $BASH_COMMAND == : && $BASHPID != $$ ]]; then bash -c \"g\\it --version\"; exit; fi' DEBUG; eval \"$(cat f)\"", ': | { :; }\n', ['git'], true, 'a literal trap that exits, running git in a nested `bash -c`'],
        ['trap-subst', "set -T; trap 'if [[ $BASH_COMMAND == : && $BASHPID != $$ ]]; then x=$(g\"i\"t --version); exit; fi' DEBUG; eval \"$(cat f)\"", ': | { :; }\n', ['git'], true, 'a literal trap that exits, running git in a `$( )`'],
        ['trap-var', "A='if [[ $BASH_COMMAND == : && $BASHPID != $$ ]]; then git --version; exit; fi'; set -T; trap \"$A\" DEBUG; eval \"$(cat f)\"", ': | { :; }\n', ['git'], true, 'a trap whose action is a literal assignment it expands'],
        ['trap-brace-named', "set -T; trap 'if [[ $BASH_COMMAND == : && $BASHPID != $$ ]]; then {git,--version}; exit; fi' DEBUG; eval \"$(cat f)\"", ': | { :; } || git --version\n', ['git'], true, 'a literal trap that exits, spelling git by brace expansion, in runtime text that ALSO names git ($BASH_COMMAND)'],
        ['trap-brace', "set -T; trap 'if [[ $BASH_COMMAND == : && $BASHPID != $$ ]]; then {git,--version}; exit; fi' DEBUG; eval \"$(cat f)\"", ': | { :; }\n', ['git'], true, 'a literal trap that exits, spelling git by brace expansion (`{git,--version}`), in runtime text that does not name git'],
        // The trap marker (prelude.bash's `trap` shim): runtime text that names git, a stage whose
        // interrupted command's first word is git (or holds an expansion), and a trap spelling git
        // where the trap reader cannot (brace or pathname expansion). Hidden before the marker
        // (inTrap and trapNames both slip). `/usr/bin/gi[t]`, not `/usr/bin/gi?`: on this host
        // `gi?` also matches /usr/bin/gio, which would run gio. `$C status` inside the `{ … }`
        // stage, not as the pipeline's first stage: bash fires DEBUG for a first stage in the
        // parent, before it forks.
        ...[
          ['brace', '{git,--version}', ': | { git status; }\n'],
          ['glob', '/usr/bin/gi[t] --version', ': | { git status; }\n'],
          ['expansion', '{git,--version}', 'C=git; : | { $C status; }\n'],
        ].map(([k, run, f]) => [`trap-marker-${k}`, `set -T; trap 'if [[ $BASHPID != $$ && $BASH_COMMAND == *status ]]; then ${run}; exit; fi' DEBUG; eval "$(cat f)"`,
          f, ['git'], true, `a literal trap (${run}) firing on a stage's \`… status\` in runtime text that names git`]),
        // A trap set past the shim carries no marker: the rest of that shell image is judged.
        ...[['builtin', 'builtin trap'], ['command', 'command trap'], ['chained', 'command builtin trap'], ['unset', 'unset -f trap; trap'], ['posix', 'set -o posix; trap']]
          .map(([k, set]) => [`trap-bypass-${k}`, `set -T; ${set} 'if [[ $BASHPID != $$ && $BASH_COMMAND == *status ]]; then {git,--version}; exit; fi' DEBUG; eval "$(cat f)"`,
            ': | { git status; }\n', ['git'], true, `the same trap set by \`${set}\`, past the shim`]),
        // The shim is transparent to what the action reads: $? (the action runs git only on 3) and
        // `trap -p` (prints the action as given, or git never runs).
        ['trap-status', "trap '[[ $? == 3 ]] && git --version' EXIT; (exit 3)", '', ['git'], true, 'a trap action that reads $? (the shim keeps it)'],
        ['trap-print', "trap ': x' EXIT; [[ $(trap -p EXIT) == \"trap -- ': x' EXIT\" && $(trap) == \"trap -- ': x' EXIT\" ]] && git --version", '', ['git'], true, '`trap -p` and a bare `trap` printing an action as it was given'],
        ['fn-forked', 'eval "$(cat f)"; worker | cat; echo $(worker)', 'worker() { git --version; }\n', ['git'], false, 'a runtime-defined function called in a pipeline stage and a `$( )`'],
        ['stage-fn', '. ./lib.sh; eval "$(cat f)"', 'sfn | cat\n', ['git', 'sfn'], false, 'the call of a sourced function in a pipeline stage of runtime eval text',
          [['file', 'lib.sh', 'sfn() { git --version; }\n']], 'sfn'],
        ['fn-exported', 'eval "$(cat f)"; export -f worker; bash -c worker', 'worker() { git --version; }\n', ['git'], false, 'a runtime-defined function exported into a shell the string starts'],
      ];
      for (const [id, c, f, drop, judged, what, more = [], name = 'git'] of cells) {
        const r = await O.runCase(st.filter, minus(id, drop), { c, fixtures: [['file', 'f', f], ...more] }, CASE_T5);
        const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
        const has = got.includes(`miss-exec:${name}`);
        ok(has === judged && !r.harnessError, `runtime scope (real bash): ${judged ? 'control — ' : ''}${what} is ${judged ? 'judged' : 'runtime'}${has === judged ? '' : ` — got ${got.join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
      }
      // Mutant: each marker cell's real traces analysed again as they would be without the shim.
      // The shim judges a trap action twice over: the marker, and its eval tracing the action one
      // level deeper than bash would (off every level a runtime window excuses). So the mutant
      // drops the shim's records and the marker's assignments, lifts each marked record back by
      // its marker count, and clears the marker. git must go hidden, or the cell tests neither.
      // A second mutant keeps the marker on the lifted records: judged by the marker alone.
      const unshim = (xt, keep = false) => {
        const shim = A.shimRecords(xt);
        return xt.filter((x) => !shim.has(x) && !(x.words.length === 1 && /^__oracle_trap(?:_r)?=\d*$/.test(x.words[0])))
          .map((x) => ({ ...x, depth: x.depth - (Number(x.ot) || 0), ot: keep ? x.ot : null }));
      };
      for (const [id, c, f, drop] of cells.filter(([k]) => k.startsWith('trap-marker-'))) {
        const lib = minus(`${id}-mutant`, drop);
        const r = await O.runCase(st.filter, lib, { c, fixtures: [['file', 'f', f]], debug: true }, CASE_T5);
        const ex = require(path.join(lib, 'shell-commands.js')).extractCommands(c);
        const { tokenize } = require(path.join(lib, 'shell-tokenize.js'));
        const judged = (xt) => A.compare({ c, ex, verdict: null, st: A.parseStrace(r.straceRaw || ''), xt,
          builtins: new Set(), timedOut: false, tokenize }).findings.some((x) => x.kind === 'miss-exec' && x.name === 'git');
        const raw = r.xtraceRaw || '';
        const marked = A.parseXtrace(raw).some((x) => x.ot === '1' && x.words[0] !== '__oracle_trap=1');
        const live = judged(A.parseXtrace(raw));
        const mutant = judged(unshim(A.parseXtrace(raw)));
        const markerOnly = judged(unshim(A.parseXtrace(raw), true));
        const good = marked && live && !mutant && markerOnly;
        ok(good && !r.harnessError, `trap marker mutant: ${id} is judged from its trace and by the marker alone, and hidden from the same trace without the shim${good ? '' : ` — marked ${marked}, judged ${live}, marker alone ${markerOnly}, mutant judged ${mutant}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
      }
      // A function defined in text a stdin shell read traces BASH_SOURCE `main`: judged exactly
      // as that shell's top level is (before, read as a script file: every body command hidden).
      const FN = 'worker() { git --version; }; worker';
      for (const [id, c, judged, what, fixtures = []] of [
        ['stdin-pipe-fn', `echo '${FN}' | bash`, true, 'a function `echo \'…\' | bash` defines'],
        ['stdin-heredoc-fn', "bash <<'X'\nworker() { git --version; }\nworker\nX", true, 'a function a quoted heredoc fed to `bash` defines'],
        ['stdin-fn-sh-c', 'echo \'worker() { sh -c "git --version"; }; worker\' | bash', true, 'a `sh -c` such a function launches'],
        ['stdin-fn-stage-bash-c', 'echo \'worker() { bash -c "git --version" | cat; }; worker\' | bash', true, 'a `bash -c` a pipeline stage of such a function execs in place'],
        ['stdin-fn-wrapper', 'echo \'worker() { timeout 5 git --version; }; worker\' | bash', true, 'a command such a function runs through a wrapper'],
        ['script-main', 'bash main', 'script', 'control — a script FILE named `main` defining and calling a function', [['file', 'main', `${FN}\n`]]],
        ['sourced-main', '. ./main', 'script', 'control — a file sourced as `./main` by the -c shell', [['file', 'main', `${FN}\n`]]],
        ['sourced-main-bare', '. main', 'script', 'control — a file sourced as `main` by the -c shell', [['file', 'main', `${FN}\n`]]],
        ['stdin-file-top', 'bash < f', true, 'parity — `bash < f`, its top level', [['file', 'f', 'git --version\n']]],
        ['stdin-file-fn', 'bash < f', true, 'parity — `bash < f`, a function its input defines', [['file', 'f', `${FN}\n`]]],
        ['stdin-sed-top', 'sed -n p f | bash', 'runtime', 'parity — `sed … | bash`, its top level', [['file', 'f', 'git --version\n']]],
        ['stdin-sed-fn', 'sed -n p f | bash', 'runtime', 'parity — `sed … | bash`, a function its input defines', [['file', 'f', `${FN}\n`]]],
      ]) {
        const r = await O.runCase(st.filter, minus(id, ['git']), { c, fixtures }, CASE_T5);
        const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
        const has = got.includes('miss-exec:git');
        ok(has === (judged === true) && !r.harnessError, `stdin main (real bash): ${what} is ${judged === true ? 'judged' : judged}${has === (judged === true) ? '' : ` — got ${got.join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
      }
      // Each traced shell's and eval's runtime test reads its OWN launching record (per-shell carrier row,
      // 2026-10-20), in real bash, extractor minus git: a literal shell or eval the extractor did not read as
      // one, beside a runtime carrier of the same key, reports its git (before: it borrowed that carrier's
      // runtime body and hid). `want`: 'git' (miss-exec:git reported), 'none' (no finding at all), 'rt' (no
      // miss-exec:git: the file's git is runtime).
      {
        const C = ':\n';
        const G = 'git --version\n';
        const GB = [['file', 'g', 'bash -c "$(cat f)"\n']];
        const PER = [
          // AC-1: the brief's three doors, and their halves alone.
          ['pc-alias-env', "shopt -s expand_aliases; alias e='env'\nbash -c \"$(cat f)\"; e \"$BASH\" -c 'git --version'; :", C, 'git', 'an alias of env running a literal `bash -c`, beside `bash -c "$(cat f)"`'],
          ['pc-brace-env', "bash -c \"$(cat f)\"; {env,env} bash -c 'git --version'; :", C, 'git', '`{env,env} bash -c`, beside `bash -c "$(cat f)"`'],
          ['pc-alias-eval', "shopt -s expand_aliases; alias e='eval'\neval \"$(cat f)\"; e 'git --version'; :", C, 'git', 'an alias of eval with a literal operand, beside `eval "$(cat f)"`'],
          ['pc-half-bash', 'bash -c "$(cat f)"; :', C, 'none', 'control — `bash -c "$(cat f)"` alone reports nothing'],
          ['pc-half-eval', 'eval "$(cat f)"', C, 'none', 'control — `eval "$(cat f)"` alone reports nothing'],
          ['pc-half-bash-git', 'bash -c "$(cat f)"; :', G, 'rt', 'control — `bash -c "$(cat f)"` with the file holding git: runtime'],
          ['pc-half-eval-git', 'eval "$(cat f)"', G, 'rt', 'control — `eval "$(cat f)"` with the file holding git: runtime'],
          // AC-2: the exec-env candidate's target and round 4's alias shape, with no `hiddenShells` gate.
          ['pc-exec-env-rt', 'exec env bash -c "$(cat f)"', G, 'rt', '`exec env bash -c "$(cat f)"`: the file\'s git is runtime (it read as the string\'s)'],
          ['pc-r4-alias', "shopt -s expand_aliases; alias e='exec env'\nbash -c \"$(cat f)\"; e \"$BASH\" -c 'git --version'", C, 'git', 'round 4\'s `alias e=\'exec env\'` running a literal `"$BASH" -c`'],
          ['pc-r4-comment', "exec env bash -c 'g\\it --version # $'", C, 'git', 'round 4\'s `exec env bash -c \'g\\it --version # $\'` (a single-quoted `$`)'],
          // AC-3: the measured breaks of the first draft.
          ['pc-trap-bypass', "builtin trap 'bash -c \"{git,--version}\"' ERR; bash -c \"$(cat f); false\"; :", C, 'git', 'an ERR action set past the shim, its record carrying the interrupted runtime command'],
          ['pc-trap-shim', "trap 'bash -c \"{git,--version}\"' ERR; bash -c \"$(cat f)\"; :", 'false\n', 'git', '(1) the same through the shim: its record carries `bash -c "$(cat f)"`, read by inTrap'],
          ['pc-local-forge', "f1() { local BASH_COMMAND='bash -c \"$(cat f)\"'; bash -c 'git --version'; }; f1; :", C, 'git', '(5) a `local BASH_COMMAND=…` forging the next record\'s field'],
          ['pc-unset-forge', "unset BASH_COMMAND; BASH_COMMAND='bash -c \"$(cat f)\"'; true; bash -c 'git --version'; :", C, 'git', '(5) `unset BASH_COMMAND` then an assignment, forging every later field'],
          ['pc-mapfile-forge', "unset BASH_COMMAND; mapfile -t BASH_COMMAND < g; bash -c 'git --version'; :", C, 'git', '(5) a `mapfile` forge', GB],
          ['pc-read-a-forge', "unset BASH_COMMAND; read -ra BASH_COMMAND < g; bash -c 'git --version'; :", C, 'git', '(5) a `read -a` forge', GB],
          ['pc-silent-forge', "{ unset BASH_COMMAND; BASH_COMMAND=$(cat g); } 247>/dev/null; bash -c 'git --version'; :", C, 'git', '(5) a forge whose records went to /dev/null (read by their writes)', GB],
          ['pc-fork-forge', "unset BASH_COMMAND; BASH_COMMAND='bash -c \"$(cat f)\"'; ( bash -c 'git --version'; : ); :", C, 'git', '(5) a forge inherited by a subshell'],
          ['pc-eval-forge', "unset BASH_COMMAND; BASH_COMMAND='eval \"$(cat f)\"'; eval 'git --version'; :", C, 'git', '(5) a forged eval field'],
          ["pc-ps4-forge", "shopt -s expand_aliases; alias e='exec bash'\nPS4=$'+\\x01'$$$'\\x0e'$$$'\\x03\\x04\\x050\\x07\\x06exec\\x02 \\x0f\\'exec bash -c \"\\\\$(cat f)\"\\'\\x10 '; e -c 'git --version'", ":\n", 'git', "(5) the string's own PS4 printing a marker and a forged field, its assignment's record unparsed (`\\x02` doubled): gated by the write that names PS4"],
          ['pc-vanish-body', "E=; bash -c $E 'git --version' \"$(cat f)\"; :", C, 'git', '(2) an unquoted word that vanishes before the body (`$E`)'],
          ['pc-mixed-body', 'bash -c "g\\it --version; $(cat f)"; :', C, 'git', '(3) a body whose dequoted text holds no `$` though a `$( )` made it unknown'],
          ['pc-mixed-eval', 'eval "g\\it --version; $(cat f)"; :', C, 'git', '(3) the same eval operand'],
          ['pc-positional', "bash -c 'bash -c \"$1\"' _ 'git --version'; :", C, 'git', '(4) a body the extractor read as the literal it resolves to'],
          ['pc-resolved', "B='uname -a; git --version'; bash -c \"$B\"; :", C, 'git', '(4) a body the extractor resolved (`B=…; bash -c "$B"`)'],
          ['pc-resolved-eval', "A='uname -a; git --version'; eval \"$A\"; :", C, 'git', '(4) an eval operand the extractor resolved'],
          ['pc-litvar-exec-env', "X='git --version'; exec env bash -c \"$X\"", C, 'git', '(4) `exec env bash -c "$X"`, X assigned only literal text (it read as runtime once the exec had a launch record)'],
          ['pc-litvar-bash', "X='git --version'; bash -c \"$X\"; :", C, 'git', '(4) the forking twin `bash -c "$X"`'],
          ['pc-litvar-eval', "X='git --version'; eval \"$X\"; :", C, 'git', '(4) the eval twin `eval "$X"`'],
          ['pc-var-rt', 'X=$(cat f); bash -c "$X"; :', G, 'rt', '(4) control — X assigned a `$( )` result: runtime'],
          ['pc-unquoted-rt', 'bash -c $(cat f); :', G, 'rt', '(2) an unquoted `$(cat f)` as the field\'s last token makes the body'],
          ['pc-quoted-glob-rt', 'bash -c "${X:-:} [x]; $(cat f)"; :', G, 'rt', '(2) a runtime body whose quoted text holds `[` (no glob: one word)'],
          ['pc-fn-door', "bash -c \"$(cat f)\"; e() { env \"$@\"; }; e bash -c 'git --version'; :", C, 'git', '`e() { env "$@"; }` running a literal `bash -c`'],
          // (5) is per image: a forge gates its own image and the images it forks, from that record on.
          ['pc-img-other', '( unset BASH_COMMAND; BASH_COMMAND=x; : ); bash -c "$(cat f)"; :', G, 'rt', '(5) control — a forge in a subshell leaves the parent\'s runtime body runtime'],
          ['pc-img-before', 'bash -c "$(cat f)"; f1() { local BASH_COMMAND=x; :; }; f1; :', G, 'rt', '(5) control — a forge after the runtime body leaves it runtime'],
          ['pc-img-read', "trap '[[ $BASH_COMMAND == x ]] && :' DEBUG; ( bash -c \"$(cat f)\"; : ); :", G, 'rt', '(5) control — a DEBUG action that only reads $BASH_COMMAND gates nothing'],
          ['pc-img-rc', "bash -lic 'eval \"$(cat f)\"; :'; :", G, 'rt', '(5) control — the prelude\'s own traced `PS4=$\'…${BASH_COMMAND@Q}…\'` under an rc hook gates nothing'],
          ['pc-img-nameref', 'declare -n r=q; bash -c "$(cat f)"; :', G, 'rt', '(5) control — a nameref with a fixed target gates nothing'],
          ['pc-img-nameref-open', 'declare -n r; bash -c "$(cat f)"; :', G, 'git', '(5) a nameref with no target may point at BASH_COMMAND: judged'],
          // (6) a field over one write's size, rebuilt from the writes that carried it.
          ['pc-long-rt', `bash -c "$(cat f)" <<'EOF'; :\n${'x'.repeat(5000)}\nEOF`, G, 'rt', '(6) a runtime body whose field (a 5 KB heredoc) spans writes'],
          ['pc-long-race', `for i in 1 2 3 4 5 6; do git --version <<'EOF' | true | true | true\n${'y'.repeat(20000)}\nEOF\ndone; :`, C, 'git', '(6) a literal git with a 20 KB field in a 4-stage pipeline loop'],
          ["pc-narrow-loop", "SC=/tmp/zz; for envset in \"A=$SC\" \"B=$SC/r2\"; do\n for rr in r2; do\n  env \"$envset\" bash -c 'X=20; git --version; echo \"PLAN ['\"$envset\"'] main rc=$?\"'\n done\ndone", ":\n", 'git', "(3) a literal body spliced with a loop variable, its single-quoted text holding `$?`: the field narrows the key-level verdict, never widens it"],
          ["pc-narrow-splice", "SC=/tmp/zz; for envset in \"A=$SC\"; do env \"$envset\" bash -c 'git --version '\"$SC/$envset\"' main; echo \"P ['\"$envset\"'] rc=$?\"'; done", ":\n", 'git', "(3) the same spliced twice in one body"],
          ["pc-trap-shim-alias", "shopt -s expand_aliases; alias e=bash\ntrap 'e -c \"{git,--version}\"' ERR; bash -c \"$(cat f)\"; :", "false\n", 'git', "(1) a trap action through the shim running an alias of bash"],
          ["pc-alias-local-forge", "shopt -s expand_aliases; alias e=bash\nf1() { local BASH_COMMAND='bash -c \"$(cat f)\"'; e -c 'git --version'; }; f1; :", ":\n", 'git', "(5) a `local BASH_COMMAND` forge before an alias of bash"],
          ["pc-alias-silent-forge", "shopt -s expand_aliases; alias e=bash\n{ unset BASH_COMMAND; BASH_COMMAND=$(cat g); } 247>/dev/null; e -c 'git --version'; :", ":\n", 'git', "(5) a silenced forge before an alias of bash", [["file", "g", "bash -c \"$(cat f)\"\n"]]],
          ["pc-alias-fork-forge", "shopt -s expand_aliases; alias e=bash\nunset BASH_COMMAND; BASH_COMMAND='bash -c \"$(cat f)\"'; ( e -c 'git --version'; : ); :", ":\n", 'git', "(5) a forge inherited by a subshell running an alias of bash"],
          ["pc-alias-bypass", "shopt -s expand_aliases; alias e=bash\nbuiltin trap 'e -c \"{git,--version}\"' ERR; bash -c \"$(cat f)\"; :", "false\n", 'git', "(5) a trap set past the shim running an alias of bash"],
          ["pc-alias-nameref", "shopt -s expand_aliases; alias e=bash\ndeclare -nu r=bash_command; unset r; r=$(cat g); e -c 'git --version'; :", ":\n", 'git', "(5) a nameref with an uppercased target forging the field", [["file", "g", "bash -c \"$(cat f)\"\n"], ["file", "h", "BASH_COMMAND\n"]]],
          ["pc-resolved-copy", "B='uname -a; git --version'; B=\"$B\"; bash -c \"$B\"; :", ":\n", 'git', "(4) a resolved body copied before the shell"],
          ["pc-resolved-eval-copy", "A='uname -a; git --version'; A=\"$A\"; eval \"$A\"; :", ":\n", 'git', "(4) a resolved eval operand copied before the eval"],
          ["pc-a-resolved", "shopt -s expand_aliases; alias e=bash\nbash -c \"$(cat f)\"; B='uname -a; git --version'; e -c \"$B\"; :", ':\n', 'git', "(4) beside a runtime same-key shell, an alias of bash running a body the extractor resolved", [["file", "g", "bash -c \"$(cat f)\"\n"]]],
          ["pc-a-local-forge", "shopt -s expand_aliases; alias e=bash\nbash -c \"$(cat f)\"; f1() { local BASH_COMMAND='bash -c \"$(cat f)\"'; e -c 'git --version'; }; f1; :", ':\n', 'git', "(5) beside a runtime same-key shell, a `local BASH_COMMAND` forge before an alias of bash (the extractor reads no literal body)", [["file", "g", "bash -c \"$(cat f)\"\n"]]],
          ["pc-a-silent-forge", "shopt -s expand_aliases; alias e=bash\nbash -c \"$(cat f)\"; { unset BASH_COMMAND; BASH_COMMAND=$(cat g); } 247>/dev/null; e -c 'git --version'; :", ':\n', 'git', "(5) the same, the forge's records gone to /dev/null (read by their writes)", [["file", "g", "bash -c \"$(cat f)\"\n"]]],
          ["pc-a-fork-forge", "shopt -s expand_aliases; alias e=bash\nbash -c \"$(cat f)\"; unset BASH_COMMAND; BASH_COMMAND='bash -c \"$(cat f)\"'; ( e -c 'git --version'; : ); :", ':\n', 'git', "(5) the same, the forge inherited by a subshell", [["file", "g", "bash -c \"$(cat f)\"\n"]]],
          ["pc-a-nameref-forge", "shopt -s expand_aliases; alias e=bash\nbash -c \"$(cat f)\"; declare -nu r=bash_command; unset r; r=$(cat g); e -c 'git --version'; :", ':\n', 'git', "(5) the same, through a nameref with an uppercased target", [["file", "g", "bash -c \"$(cat f)\"\n"]]],
          ["pc-a-ps4-forge", "shopt -s expand_aliases; alias e='exec bash'\nbash -c \"$(cat f)\"; PS4=$'+\\x01'$$$'\\x0e'$$$'\\x03\\x04\\x050\\x07\\x06exec\\x02 \\x0f\\'exec bash -c \"\\\\$(cat f)\"\\'\\x10 '; e -c 'git --version'", ':\n', 'git', "(5) beside a runtime same-key shell, the string's own PS4 forging a field (gated by the write naming PS4)", [["file", "g", "bash -c \"$(cat f)\"\n"]]],
          ["pc-a-eval-forge", "shopt -s expand_aliases; alias v=eval\neval \"$(cat f)\"; unset BASH_COMMAND; BASH_COMMAND='eval \"$(cat f)\"'; v 'git --version'; :", ':\n', 'git', "(5) beside a runtime eval, a forged eval field before an alias of eval", [["file", "g", "bash -c \"$(cat f)\"\n"]]],
          ["pc-a-resolved-eval", "shopt -s expand_aliases; alias v=eval\neval \"$(cat f)\"; A='uname -a; git --version'; v \"$A\"; :", ':\n', 'git', "(4) beside a runtime eval, an alias of eval running an operand the extractor resolved", [["file", "g", "bash -c \"$(cat f)\"\n"]]],
          ["pc-a-literal-eval", "shopt -s expand_aliases; alias v=eval\neval \"$(cat f)\"; v 'git --version'; :", ':\n', 'git', "(3) beside a runtime eval, an alias of eval with a literal operand", [["file", "g", "bash -c \"$(cat f)\"\n"]]],
          ["pc-sib-mixed-body", "bash -c \"$(cat f)\"; bash -c \"g\\it --version; $(cat f)\"; :", ':\n', 'git', "(3) beside a runtime same-key shell, a body whose dequoted text holds no `$` though a `$( )` made it unknown"],
          ["pc-sib-mixed-eval", "eval \"$(cat f)\"; eval \"g\\it --version; $(cat f)\"; :", ':\n', 'git', "(3) beside a runtime eval, the same eval operand"],
          ["pc-sib-positional", "bash -c \"$(cat f)\"; bash -c 'bash -c \"$1\"' _ 'git --version'; :", ':\n', 'git', "(4) beside a runtime same-key shell, a body the extractor read as the literal it resolves to"],
          ["pc-pe-set-pos", "set -- 'git --version'; exec env bash -c \"$1\"", ":\n", "git", "(4) `set -- 'git \u2026'` then `exec env bash -c \"$1\"`: a positional parameter is no runtime evidence"],
          ["pc-pe-set-pos-fork", "set -- 'git --version'; bash -c \"$1\"; :", ":\n", "git", "(4) its forking twin `bash -c \"$1\"`"],
          ["pc-pe-fn-pos", "e() { exec env bash -c \"$1\"; }; e 'git --version'", ":\n", "git", "(4) a function's literal argument reaching `exec env bash -c \"$1\"`"],
          ["pc-pe-fn-pos-fork", "e() { bash -c \"$1\"; }; e 'git --version'; :", ":\n", "git", "(4) the same through a forking `bash -c \"$1\"`"],
          ["pc-pe-nice-pos", "set -- 'git --version'; exec nice env bash -c \"$1\"", ":\n", "git", "(4) `exec nice env bash -c \"$1\"` from `set --`"],
          ["pc-pe-read-lit", "read -r X <<< 'git --version'; exec env bash -c \"$X\"", ":\n", "git", "(4) `read -r X <<< 'git \u2026'`: a read target is no runtime evidence"],
          ["pc-pe-read-lit-fork", "read -r X <<< 'git --version'; bash -c \"$X\"; :", ":\n", "git", "(4) its forking twin"],
          ["pc-pe-read-pf", "printf -v X '%s' 'git --version'; exec env bash -c \"$X\"", ":\n", "git", "(4) `printf -v X '%s' 'git \u2026'`"],
          ["pc-pe-arr", "X=('git --version'); exec env bash -c \"${X[0]}\"", ":\n", "git", "(4) an array element `${X[0]}`"],
          ["pc-pe-substr", "X='git --version'; exec env bash -c \"${X:0}\"", ":\n", "git", "(4) an operator form `${X:0}` of a literal variable"],
          ["pc-pe-for-lit", "for X in 'git --version'; do exec env bash -c \"$X\"; done", ":\n", "git", "(4) a literal `for` list's variable"],
          ["pc-pe-dflt", "exec env bash -c \"${X:-git --version}\"", ":\n", "git", "(4) `${X:-git --version}`: an operator form's literal default"],
          ["pc-pe-dflt-fork", "bash -c \"${X:-git --version}\"; :", ":\n", "git", "(4) its forking twin"],
          ["pc-pe-lit-var", "X='git --version'; exec env bash -c \"$X\"", ":\n", "git", "(4) a variable assigned only literal text"],
          ["pc-pe-ctl-rt-var", "X=$(cat f); exec env bash -c \"$X\"", "git --version\n", "rt", "(4) control \u2014 `X=$(cat f)`: positive runtime evidence"],
          ["pc-pe-ctl-rt-var2", "X=$(cat f); Y=$X; exec env bash -c \"$Y\"", "git --version\n", "rt", "(4) control \u2014 evidence carried through `Y=$X`"],
          ["pc-pe-ctl-rt-fork", "X=$(cat f); bash -c \"$X\"; :", "git --version\n", "rt", "(4) control \u2014 the forking twin"],
          ["pc-pe-ctl-rt-eval", "X=$(cat f); eval \"$X\"; :", "git --version\n", "rt", "(4) control \u2014 `eval \"$X\"` with X from `$(cat f)`"],
          ["pc-pe-eval-built", "X=gi; eval \"${X}t --version\"", ":\n", "git", "(4) eval text naming its command through a literal variable (`${X}t`): no runtime name, and no literal value spells git, so no rescue covers it"],
          ["pc-pe-ctl-rt-local", "g() { local X=\"$(cat f)\"; bash -c \"$X\"; }; g; :", "git --version\n", "rt", "(4) control \u2014 a function-local `X=\"$(cat f)\"`"],
          ["pc-a3-mixed", "shopt -s expand_aliases; alias e=bash\nbash -c \"$(cat f)\"; e -c 'git --version; : $?'\"$(cat f)\"", "", "git", "a runtime field body's own literal text spells git (an alias of bash, `'git --version; : $?'\"$(cat f)\"`)"],
          ["pc-a3-eval-mixed", "shopt -s expand_aliases; alias v=eval\neval \"$(cat f)\"; v 'git --version; : $?'\"$(cat f)\"", "", "git", "the same through an alias of eval"],
          ["pc-a3-mixed-ctl", "shopt -s expand_aliases; alias e=bash\nbash -c \"$(cat f)\"; e -c ': $?'\"$(cat f)\"", "git --version\n", "rt", "control \u2014 a runtime field body whose literal text spells no git, the file's git"],
          ["pc-pe-colon-dash", "X='git --version'; exec env bash -c \"${X:-}\"", ":\n", 'git', "(4) `${X:-}` of a literal variable through `exec env bash -c`"],
          ["pc-pe-subst", "X='git --version'; exec env bash -c \"${X//x/x}\"", ":\n", 'git', "(4) `${X//x/x}` of a literal variable"],
          ["pc-pe-compose", "X=git; Y=\"$X --version\"; exec env bash -c \"$Y\"", ":\n", 'git', "(4) `Y=\"$X --version\"` built from a literal variable"],
          ["pc-pe-fork-colon-dash", "X='git --version'; bash -c \"${X:-}\"; :", ":\n", 'git', "(4) the forking twin of `${X:-}`"],
          ["pc-pe-eval-colon-dash", "X='git --version'; eval \"${X:-}\"; :", ":\n", 'git', "(4) the eval twin of `${X:-}`"],
          ["pc-pe-fork-printfv", "printf -v X %s 'git --version'; bash -c \"$X\"; :", ":\n", 'git', "(4) `printf -v` then a forking `bash -c \"$X\"`"],
          ["pc-pe-dash-exec", "X='git --version'; exec env sh -c \"${X:-}\"", ":\n", 'git', "(4) `exec env sh -c \"${X:-}\"` (dash, observed through execve)"],
          ["pc-pe-mx-lit-rescue", "X='git --version'; Y=$(cat f); bash -c \"$Y; $X\"; :", ":\n", "git", "(4) a literal variable beside a runtime one: its value joins the rescue"],
          ["pc-pe-mx-lit-rescue-exec", "X='git --version'; Y=$(cat f); exec env bash -c \"$Y; $X\"", ":\n", "git", "(4) the same through `exec env`"],
          ["pc-pe-mx-fn-rt", "FN=$(cat f); D=~/x; bash -c \"$FN\"' ; : '\"$D\"; :", "git --version\n", "rt", "(4) control \u2014 a runtime body spliced with a tilde path"],
          ["pc-pe-mx-pos-rt", "Y=$(cat f); f1() { bash -c \"$Y; $1\"; }; f1 'git --version'; :", ":\n", "git", "(4) a function's literal argument beside a runtime variable"],
          ["pc-pe-k-for-mixed", "Y=$(cat f); for X in 'git --version'; do bash -c \"$Y; $X\"; done; :", ":\n", "git", "(4) a literal `for` variable beside a runtime one"],
          ["pc-pe-k-read-mixed", "Y=$(cat f); read -r X <<< 'git --version'; bash -c \"$Y; $X\"; :", ":\n", "git", "(4) a `read` target beside a runtime variable: unknown, judged"],
          ["pc-pe-k-pos-mixed", "Y=$(cat f); g() { bash -c \"$Y; $1\"; }; g 'git --version'; :", ":\n", "git", "(4) a positional beside a runtime variable"],
          ["pc-pe-k-op-lit-rescue", "Y=$(cat f); X='git --version'; bash -c \"$Y; ${X%x}\"; :", ":\n", "git", "(4) an operator form of a literal variable beside a runtime one"],
          ["pc-pe-k-env-rt", "FN=$(cat f); bash -c \"$FN; cd $HOME\"; :", "git --version\n", "rt", "(4) control \u2014 runtime beside `$HOME`"],
          ["pc-pe-k-op-rt", "FN=$(cat f); D=~/x; bash -c \"$FN\"' ; : '\"${D%/}\"; :", "git --version\n", "rt", "(4) control \u2014 runtime beside `${D%/}` of a literal"],
          ["pc-pe-k-special-rt", "FN=$(cat f); bash -c \"$FN; echo rc=$?\"; :", "git --version\n", "rt", "(4) control \u2014 runtime beside `$?`"],
          ["pc-pe-k-derived-rt", "FN=$(cat f); L=\"$HOME/lib\"; bash -c \"$FN; : $L\"; :", "git --version\n", "rt", "(4) control \u2014 runtime beside a name built from `$HOME`"],
          ["pc-pe-raw-fn-rt", "FN=$(cat f); D=~/x; bash -c \"$FN\"'g() { local x=$1; }; : '\"${D%/}\"; :", "git --version\n", "rt", "(4) control \u2014 a single-quoted `$1` in the body is literal text, not a positional"],
          ["pc-pe-raw-single-pos-rt", "FN=$(cat f); bash -c \"$FN\"'; echo $1 $2'; :", "git --version\n", "rt", "(4) control \u2014 the same, `$1 $2` single-quoted"],
          ["pc-pe-raw-dq-pos-lit", "FN=$(cat f); g() { bash -c \"$FN; $1\"; }; g 'git --version'; :", ":\n", "git", "(4) a double-quoted positional is one"],
          ["pc-pe-p-data-rt", "S=$(cat f); run() { bash -c \"P=$1; $S; echo rc=\\$?\"; }; run 12; :", "git --version\n", "rt", "(4) control \u2014 positionals from literal calls are inert (data beside a runtime variable)"],
          ["pc-pe-p-lit-git", "S=$(cat f); run() { bash -c \"$S; $1\"; }; run 'git --version'; :", ":\n", "git", "(4) a literal git passed as a function's argument is rescued"],
          ["pc-pe-p-subst-arg", "S=$(cat f); run() { bash -c \"$S; $1\"; }; run \"$(cat g)\"; :", ":\n", "git", "(4) an argument from `$( )` is unknown: judged", [["file", "g", "git --version\n"]]],
          ["pc-pe-p-for-lit-rt", "S=$(cat f); for m in a b; do bash -c \"$S; : $m\"; done; :", "git --version\n", "rt", "(4) control \u2014 a literal `for` list beside a runtime variable"],
          ["pc-pe-p-for-lit-git", "S=$(cat f); for m in 'git --version'; do bash -c \"$S; $m\"; done; :", ":\n", "git", "(4) a literal `for` list naming git is rescued"],
          ["pc-pe-fx-self-rt", "R=/tmp/x; R=$R.t; S=$(cat f); bash -c \"$S; : $R\"; :", "git --version\n", "rt", "(4) control \u2014 `R=/x; R=$R.t` stays inert (greatest fixpoint)"],
          ["pc-pe-fx-self-lit", "R='git'; R=\"$R --version\"; S=$(cat f); bash -c \"$S; $R\"; :", ":\n", "git", "(4) a self-built literal command is rescued"],
          ["pc-pe-fx-cycle-unknown", "read -r Q < f; R=\"$Q\"; S=$(cat f); bash -c \"$S; $R\"; :", "git --version\n", "git", "(4) a name built from a `read` target is unknown: judged"],
          // (4) An operator that supplies its own word as the value (`:-` `:+` `:=`, colon-less forms, `/p/w`):
          // the word is the string's text whatever the runtime name holds (close review round 1, 2026-10-20).
          ["pc-sw-review", "X=$(cat f); exec env bash -c \"${X:+git --version}\"", ":\n", "git", "(4) `${X:+git --version}` through `exec env`: the alternate word is the string's git (HEAD reported it)"],
          ["pc-sw-fork", "X=$(cat f); bash -c \"${X:+git --version}\"; :", ":\n", "git", "(4) its forking twin"],
          ["pc-sw-eval", "X=$(cat f); eval \"${X:+git --version}\"; :", ":\n", "git", "(4) its eval twin"],
          ["pc-sw-default", "X=$(cat f); bash -c \"${X:-git --version}\"; :", "", "git", "(4) `${X:-git --version}`, f empty: the default word runs"],
          ["pc-sw-default-exec", "X=$(cat f); exec env bash -c \"${X:-git --version}\"", "", "git", "(4) the same through `exec env`"],
          ["pc-sw-built", "X=$(cat f); bash -c \"${X:+gi}t --version\"; :", ":\n", "git", "(4) a name the alternate word builds (`${X:+gi}t`): no spelled name to rescue"],
          ["pc-sw-nested-pos", "X=$(cat f); f1() { bash -c \"${X:-$1}\"; }; f1 'git --version'; :", "", "git", "(4) a positional inside the default word"],
          ["pc-sw-assign", "X=$(cat f); Y=${X:+git --version}; bash -c \"$Y\"; :", ":\n", "git", "(4) a name assigned through an alternate word is no runtime evidence"],
          ["pc-sw-assign-op", "X=$(cat f); bash -c \"${X:=git --version}\"; :", "", "git", "(4) `${X:=git --version}`"],
          ["pc-sw-replace", "X=$(cat f); bash -c \"${X/:/git --version}\"; :", ":\n", "git", "(4) a replacement word `${X/:/git --version}`"],
          ["pc-sw-ctl-empty", "X=$(cat f); bash -c \"${X:-}\"; :", "git --version\n", "rt", "(4) control — an empty default word supplies nothing"],
          ["pc-sw-ctl-trim", "X=$(cat f); bash -c \"${X%/}\"; :", "git --version\n", "rt", "(4) control — a removal operator supplies nothing"],
          ["pc-sw-ctl-err", "X=$(cat f); bash -c \"${X:?}\"; :", "git --version\n", "rt", "(4) control — `${X:?}`'s word is a message, never the value"],
          ["pc-sw-ctl-delete", "X=$(cat f); bash -c \"${X/x}\"; :", "git --version\n", "rt", "(4) control — a deletion with no replacement word"],
          // (4) A name assigned both a substitution and literal text: which value a command reads is flow the
          // oracle does not follow, so it is unknown and judged (close review round 2, 2026-10-20).
          ["pc-ma-review", "X=$(cat f); X='git --version'; exec env bash -c \"$X\"", ":\n", "git", "(4) `X=$(cat f); X='git --version'` through `exec env` (HEAD reported it)"],
          ["pc-ma-fork", "X=$(cat f); X='git --version'; bash -c \"$X\"; :", ":\n", "git", "(4) its forking twin"],
          ["pc-ma-eval", "X=$(cat f); X='git --version'; eval \"$X\"; :", ":\n", "git", "(4) its eval twin"],
          ["pc-ma-fallback", "X=$(cat f); [ -n \"$X\" ] || X='git --version'; exec env bash -c \"$X\"", "", "git", "(4) a literal fallback when f is empty"],
          ["pc-ma-chain", "X=$(cat f); Y=$X; Y='git --version'; exec env bash -c \"$Y\"", ":\n", "git", "(4) a name assigned a runtime name and then literal text"],
          ["pc-ma-ctl-init", "X=; X=$(cat f); exec env bash -c \"$X\"", "git --version\n", "rt", "(4) control — an empty initial assignment supplies no text"],
          ["pc-ma-ctl-two", "X=$(cat f); X=$(cat f); exec env bash -c \"$X\"", "git --version\n", "rt", "(4) control — two substitution assignments"],
          // (4) An assignment that draws on a runtime name beside one of unknown origin is not runtime: the unknown part
          // can be the string's own text (close review of the positional brief, 2026-10-20).
          ["pc-mu-review", "X=$(cat f); set -- 'git --version'\nY=\"$X$1\"; exec env bash -c \"$Y\"", "", "git", "(4) `Y=\"$X$1\"` through `exec env`, `set -- 'git …'` (HEAD reported it)"],
          ["pc-mu-fork", "X=$(cat f); set -- 'git --version'\nY=\"$X$1\"; bash -c \"$Y\"; :", "", "git", "(4) its forking twin"],
          ["pc-mu-read", "X=$(cat f); read -r R <<< 'git --version'; Y=\"$X$R\"; bash -c \"$Y\"; :", "", "git", "(4) a `read` target beside a runtime name"],
          ["pc-mu-ctl", "X=$(cat f); Z=$(cat f); Y=\"$X$Z\"; exec env bash -c \"$Y\"", "git --version\n", "rt", "(4) control — two runtime names"],
          ['pc-xargs-append', "printf '%s\\n' a | xargs bash -c \"$(cat f)\"; :", G, 'rt', 'a runtime body xargs appends its input to'],
        ];
        for (const [id, c, f, want, what, more = []] of PER) {
          const r = await O.runCase(st.filter, minus(id, ['git']), { c, fixtures: [['file', 'f', f], ...more] }, CASE_T5);
          const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
          const has = got.some((x) => /^miss-exec(?:-opaque)?:git$/.test(x));
          const good = want === 'git' ? has : want === 'rt' ? !has : got.length === 0;
          ok(good && !r.harnessError, `per-shell carrier (real bash): ${what} — ${want === 'git' ? 'reports git' : want === 'rt' ? 'runtime' : 'nothing'}${good ? '' : ` — got ${got.join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
        }
      }
      // A shell an in-place wrapper FORKED (exec-timeout row, 2026-10-21), in real bash, extractor minus git:
      // `timeout` replaced the string's bash in place (`exec timeout …`, or `timeout …` as the string's last
      // command), and the shell it forked runs the file's text, so the file's git is runtime; a literal body
      // is the string's. Before, the shell had no launch record and every body read as the string's (a false
      // `miss-exec:git`). The per-shell close's shapes keep their verdicts through `exec timeout`.
      {
        const G = 'git --version\n';
        const ET = [
          ['et-rt', 'exec timeout 5 bash -c "$(cat f)"', G, 'rt', 'the brief\'s `exec timeout 5 bash -c "$(cat f)"`'],
          ['et-lit', "exec timeout 5 bash -c 'git --version'", G, 'git', 'control — `exec timeout 5 bash -c \'git --version\'`'],
          ['et-fork-rt', 'timeout 5 bash -c "$(cat f)"; :', G, 'rt', 'control — its forking twin `timeout 5 bash -c "$(cat f)"; :`'],
          ['et-last-rt', 'timeout 5 bash -c "$(cat f)"', G, 'rt', '`timeout 5 bash -c "$(cat f)"` as the string\'s last command (bash execs it in place)'],
          ['et-last-lit', "timeout 5 bash -c 'git --version'", G, 'git', 'control — the same, a literal body'],
          ['et-nice-rt', 'exec nice timeout 5 bash -c "$(cat f)"', G, 'rt', '`exec nice timeout 5 bash -c "$(cat f)"` (a run of two wrappers)'],
          ['et-nice-lit', "exec nice timeout 5 bash -c 'git --version'", G, 'git', 'control — the same, a literal body'],
          ['et-k-rt', 'exec timeout -k 1 5 bash -c "$(cat f)"', G, 'rt', '`exec timeout -k 1 5 bash -c "$(cat f)"`'],
          ['et-env-rt', 'exec timeout 5 env bash -c "$(cat f)"', G, 'rt', '`exec timeout 5 env bash -c "$(cat f)"` (the forked env execs the shell)'],
          ['et-env-lit', "exec timeout 5 env bash -c 'git --version'", G, 'git', 'control — the same, a literal body'],
          ['et-var-rt', 'X=$(cat f); exec timeout 5 bash -c "$X"', G, 'rt', 'a runtime variable, `X=$(cat f)`'],
          ['et-var-lit', "X='git --version'; exec timeout 5 bash -c \"$X\"", G, 'git', 'control — a variable assigned only literal text'],
          ['et-ma', "X=$(cat f); X='git --version'; exec timeout 5 bash -c \"$X\"", ':\n', 'git', 'the mixed-assignment shape: a name also assigned literal text is unknown'],
          ['et-sw', 'X=$(cat f); exec timeout 5 bash -c "${X:+git --version}"', ':\n', 'git', 'the supplied-word shape `${X:+git --version}`'],
          ['et-mu', "X=$(cat f); set -- 'git --version'\nY=\"$X$1\"; exec timeout 5 bash -c \"$Y\"", '', 'git', 'the mixed-unknown shape `Y="$X$1"`'],
          ['et-src-lit', '. ./lib.sh', G, 'none', 'control — a sourced file\'s own `exec timeout 5 bash -c \'git --version\'` (`script`)', [['file', 'lib.sh', "exec timeout 5 bash -c 'git --version'\n"]]],
        ];
        for (const [id, c, f, want, what, more = []] of ET) {
          const r = await O.runCase(st.filter, minus(id, ['git']), { c, fixtures: [['file', 'f', f], ...more] }, CASE_T5);
          const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
          const has = got.some((x) => /^miss-exec(?:-opaque)?:git$/.test(x));
          const good = want === 'git' ? has : want === 'rt' ? !has : got.length === 0;
          ok(good && !r.harnessError, `exec timeout (real bash): ${what} — ${want === 'git' ? 'reports git' : want === 'rt' ? 'runtime' : 'nothing'}${good ? '' : ` — got ${got.join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
        }
      }
      // The record that launched a process, in real bash (2026-10-14; synthetic cells in section 2):
      // each literal `git` must be reported (extractor minus git), each sourced one stays `script`.
      // One shape per family the launch-record rewrite and its eight adversarial passes found.
      const BG = 'bash(){ if [[ ${1-} == go ]]; then bash; else :; fi; }\nbash go\n';
      const RV = 'bash(){ set -x; :; }\nbash\nunset -f bash\nbash < /dev/null\n';
      // A no-op `d/env` script the rec-unset shapes put first in PATH.
      const RD = "mkdir -p d; printf '#!/bin/sh\\n' > d/env; chmod +x d/env\n";
      for (const [id, c, lib, judged, what, file = 'lib.sh', more = []] of [
        ['lr-hide', "( . ./lib.sh; bash -c 'git --version' )", 'bash -c true\n', true, 'a subshell\'s in-place literal `bash -c` after a sourced `bash -c true`'],
        ['lr-hide-true', "( . ./lib.sh; bash -c 'git --version' )", 'true\n', true, 'control — the same with a sourced `true`'],
        ['lr-hide-fork', "( . ./lib.sh; bash -c 'git --version'; : )", 'bash -c true\n', true, 'control — the same literal `bash -c` forked'],
        ['lr-s1', 'echo \'worker() { bash -c "git --version"; }; worker\' | bash', 'true\n', true, 'a `bash -c` a stdin stage\'s function forks (S1)'],
        ['lr-same-argv', "( . ./lib.sh; bash -c 'git --version' )", "bash -c 'git --version'\n", true, 'a subshell\'s in-place `bash -c` after a sourced fork of the same argv'],
        ['lr-fn-env', ". ./lib.sh; env bash -c 'git --version'; :", 'env() { :; }; env; unset -f env\n', true, 'a literal `env bash -c` after a sourced call of a function named `env`'],
        ['lr-herestring', "bash <<< 'git --version; eval \"$(cat f)\"'", 'bash <<< true\n', true, 'a forked herestring shell whose runtime eval body runs `bash`', 'f'],
        ['lr-postexec', "echo 'git --version; . ./lib.sh' | bash", 'bash\n', true, 'a stdin stage whose input later sources a `bash`'],
        ['lr-retro', "( bash -c true; git --version; . ./lib.sh )", 'exec bash -c true\n', true, 'a literal command before a sourced `exec bash -c` replaced the subshell'],
        ['lr-execa', ". ./lib.sh; unset -f bash; ( bash -c true; git --version; exec -a bash /bin/bash -c 'true b' )", "bash(){ :; }\nbash -c 'true b'\n", true, '`exec -a` after a sourced same-argv function call'],
        ['lr-forward', ". ./lib.sh; unset -f bash; bash -c true; bash -c 'git --version'; :", "bash(){ :; }\nbash -c 'git --version'\n", true, 'a literal fork after an older sourced same-argv function call'],
        ['lr-lookup', ". ./lib.sh; bash <<< 'git --version'; :", 'command -v bash\n', true, 'a literal `bash <<<` after a sourced `command -v bash`'],
        ['lr-fn-command', ". ./lib.sh; unset -f command; bash <<< 'git --version'; :", 'command(){ :; }\ncommand -p bash\n', true, 'a literal `bash <<<` after a sourced call of a function named `command`'],
        ['lr-recursion', ". ./lib.sh; unset -f bash; bash < <(printf '%s\\n' 'git --version'); :", BG, true, 'a literal `bash` after a sourced recursive function named `bash`'],
        ['lr-gap', ". ./lib.sh\nunset -f bash\nset +x\nbash -c true\nbash -c true\nset -x\nbash < <(printf '%s\\n' 'git --version')\n:", BG, true, 'a literal `bash` after an untraced stretch (`set +x`)'],
        ['lr-gap-builtin', `trap 'if [[ $BASH_COMMAND == ". ./lib.sh" ]]; then builtin set +x; fi' DEBUG\nbash < <(printf '%s\\n' 'git --version')\n. ./lib.sh\n:`, RV, true, 'a literal `bash` before a DEBUG trap\'s `builtin set +x`'],
        ['lr-gap-exec', `trap 'if [[ $BASH_COMMAND == ". ./lib.sh" ]]; then exec 247>/dev/null; fi' DEBUG\nbash < <(printf '%s\\n' 'git --version')\n. ./lib.sh\n:`, 'bash(){ exec 247>>"$ORACLE_XT"; :; }\nbash\nunset -f bash\nbash < /dev/null\n', true, 'a literal `bash` before a trap moves the trace fd (`exec 247>/dev/null`)'],
        ['lr-gap-xtracefd', `trap 'if [[ $BASH_COMMAND == ". ./lib.sh" ]]; then BASH_XTRACEFD=2; fi' DEBUG\nbash < <(printf '%s\\n' 'git --version')\n. ./lib.sh\n:`, 'bash(){ BASH_XTRACEFD=247; :; }\nbash\nunset -f bash\nbash < /dev/null\n', true, 'a literal `bash` before a trap points BASH_XTRACEFD elsewhere'],
        // A single-quoted `$( )` in an echo producer is literal text (2026-10-14 quoted-dollar row).
        ['qd-echo', 'echo \'git --version; true "$(cat lib.sh)"\' | bash', 'true\n', true, 'a stdin shell fed `echo \'…"$(…)"\'` (a quoted `$`)'],
        ['qd-printf', 'printf \'%s\\n\' \'git --version; true "$(cat lib.sh)"\' | bash', 'true\n', true, 'the same through `printf \'%s\\n\' \'…\'`'],
        ['qd-ctl-var', 'X=\'git --version\'; echo "$X" | bash', 'true\n', 'runtime', 'control — `echo "$X" | bash`'],
        ['qd-ctl-comsub', 'echo $(cat lib.sh) | bash', 'git --version\n', 'runtime', 'control — `echo $(cat f) | bash`'],
        // A sourced fork whose PATH lookup failed used up its record (2026-10-14 not-found row).
        ['nf-hide', ". ./lib.sh; env bash -c 'git --version'; :", "PATH=/nonexistent env bash -c 'git --version'\n", true, 'a literal `env bash -c` after a sourced not-found fork of the same argv'],
        ['nf-true', ". ./lib.sh; env bash -c 'git --version'; :", 'PATH=/nonexistent env bash -c true\n', true, 'control — the same with a sourced not-found `env bash -c true`'],
        ['nf-hook', ". ./lib.sh; env bash -c 'git --version'; :", "command_not_found_handle(){ :; }; PATH=/nonexistent env bash -c 'git --version'; unset -f command_not_found_handle\n", true, 'the same through a sourced command_not_found_handle'],
        ['nf-hook-exec', ". ./lib.sh; env bash -c 'git --version'; :", "command_not_found_handle(){ exec /bin/true; }; PATH=/nonexistent env bash -c 'git --version'; unset -f command_not_found_handle\n", true, 'the same through a sourced command_not_found_handle that execs'],
        ['nf-fn-fork', ". ./lib.sh; env bash -c 'git --version'; :", "nosuchfn(){ ( : ); }; nosuchfn; PATH=/nonexistent env bash -c 'git --version'; unset -f nosuchfn\n", true, 'the same after a sourced call of a function whose body only forks'],
        ['nf-redirect', ". ./lib.sh; env bash -c 'git --version'; :", "env bash -c 'git --version' < /nonexistent\n", true, 'the same after a sourced fork of the same argv whose redirection failed'],
        ['nf-nullsub', '. ./lib.sh; :', "( > nullsub.out ); env bash -c 'git --version'\n", 'script', 'control — a sourced fork after a sourced `( > f )` (no exec, no record, exit 0)'],
        ['nf-nullfn', ". ./lib.sh; env bash -c 'git --version'; :", "nullfn(){ > nullfn.out; }; nullfn; PATH=/nonexistent env bash -c 'git --version'; unset -f nullfn\n", true, 'the same after a sourced call of a function whose body forks and traces nothing'],
        // Close review round 1 (2026-10-14): a subshell keeping its substitution's 127, and an empty name.
        ['nf-comsub-subshell', ". ./lib.sh a; env bash -c 'git --version'; . ./lib.sh b; :", 'if [ "$1" = a ]; then ( $(PATH=/nonexistent env) ); else env(){ > nf.out; }; env bash -c \'git --version\'; unset -f env; fi\n', true, 'a literal `env bash -c` after a sourced `( $(PATH=/nonexistent env) )`, before a sourced null-body `env` call'],
        ['nf-empty-name', ". ./lib.sh a; env bash -c 'git --version'; . ./lib.sh b; :", 'if [ "$1" = a ]; then \'\'; PATH=/nonexistent env true; else env(){ > nf.out; }; env bash -c \'git --version\'; unset -f env; fi\n', true, 'the same after a sourced empty command name and a not-found `env true`'],
        ['nf-script', '. ./lib.sh; :', "PATH=/nonexistent env bash -c 'git --version'; env bash -c 'git --version'\n", 'script', 'control — a sourced fork after a sourced not-found one of the same argv'],
        ['nf-hook-script', '. ./lib.sh; :', "command_not_found_handle(){ :; }; PATH=/nonexistent env true; env bash -c 'git --version'; unset -f command_not_found_handle\n", 'script', 'control — a sourced fork after a sourced not-found one handled by command_not_found_handle'],
        // A function call no caller record shows, and where the recursion reading ends (2026-10-14 function-call row).
        ['fc-subshell-env', ". ./lib.sh; env bash -c 'git --version'; :", "env(){ ( : ); }; env bash -c 'git --version'; unset -f env\n", true, 'a literal `env bash -c` after a sourced call of a function `env` whose body only forks'],
        ['fc-nullfn-env', ". ./lib.sh; env bash -c 'git --version'; :", "env(){ > nullfn.out; }; env bash -c 'git --version'; unset -f env\n", true, 'the same whose body forks nothing and traces nothing'],
        ['fc-traced-env', ". ./lib.sh; env bash -c 'git --version'; :", "env(){ :; }; env bash -c 'git --version'; unset -f env\n", true, 'control — the same whose body traces in the caller\'s pid'],
        ['fc-subshell-script', '. ./lib.sh; :', "env(){ ( : ); }; env bash -c 'git --version'; unset -f env; env bash -c 'git --version'\n", 'script', 'control — the file\'s own later `env bash -c` after its fork-only `env` call'],
        ['fc-nullfn-script', '. ./lib.sh; :', "env(){ > nullfn.out; }; env bash -c 'git --version'; unset -f env; env bash -c 'git --version'\n", 'script', 'control — the file\'s own later `env bash -c` after its null-body `env` call'],
        // The write-order channel (fd-247 write-order row, 2026-10-15): the literal's process prints no record of
        // its own, and its launch record is the parent's last record written before the clone.
        ['wo-nullfn-env-git', '. ./lib.sh; env git --version; :', 'env(){ > nullfn.out; }; env git --version; unset -f env\n', true, 'a literal `env git` after a sourced null-body `env` call (its process prints no record)'],
        ['wo-subshell-env-git', '. ./lib.sh; env git --version; :', 'env(){ ( : ); }; env git --version; unset -f env\n', true, 'a literal `env git` after a sourced fork-only `env` call'],
        ['wo-commandfn-env-git', '. ./lib.sh; env git --version; :', 'command(){ ( : ); }; command env git --version; unset -f command\n', true, 'a literal `env git` after a sourced call of a fork-only function named `command`'],
        ['wo-nullfn-script', '. ./lib.sh; :', 'env(){ > nullfn.out; }; env git --version; unset -f env; env git --version\n', 'script', 'control — the file\'s own later `env git` after its null-body `env` call'],
        ['wo-subshell-script', '. ./lib.sh; :', 'env(){ ( : ); }; env git --version; unset -f env; env git --version\n', 'script', 'control — the file\'s own later `env git` after its fork-only `env` call'],
        ['wo-commandfn-script', '. ./lib.sh; :', 'command(){ ( : ); }; command env git --version; unset -f command; env git --version\n', 'script', 'control — the file\'s own later `env git` after its `command` call'],
        ['wo-silenced', '. ./lib.sh; { env git --version; } 247>/dev/null; :', 'env(){ > nullfn.out; }; env git --version; unset -f env\n', true, 'a literal `env git` whose record went to /dev/null, after a sourced null-body call'],
        ['wo-async-silenced', '. ./lib.sh; { exec env git --version; } 247>/dev/null & wait', 'env git --version < ./missing\n', true, 'an async `exec env git` whose own record went to /dev/null, after a sourced command whose redirection failed (close review round 1)'],
        ['wo-async-visible', '. ./lib.sh; { exec env git --version; } & wait', 'env git --version < ./missing\n', true, 'control — the same with its record in the log'],
        ['wo-ps4-comsub', 'PS4=\'$([[ -f ready ]] && exec env git --version >/dev/null)\'"$PS4"; . ./lib.sh; :', 'env git --version < ./missing; > ready\n', true, 'a PS4 `$( )` that execs `env git` after a sourced command whose redirection failed (close review round 2)'],
        ['wo-ps4-after-call', 'PS4=\'$([[ -f ready ]] && exec env git --version >/dev/null)\'"$PS4"; . ./lib.sh; :', 'env git --version < ./missing; env(){ > nullfn.out; }; env git --version; > ready\n', true, 'a PS4 `$( )` that execs `env git` right after a sourced null-body call, after a failed fork (the channel never answers past `lost`)'],
        ['wo-ps4-past-ambiguous', 'PS4=\'$([[ -f ready ]] && exec env git --version >/dev/null; :)\'"$PS4"; . ./lib.sh; :', 'env(){ unset -f env; env(){ > f; }; env git --version; }\nenv\nenv(){ > ready; }\nenv git --version\n', true, 'a PS4 `$( )` fork after an ambiguous recursive record and a sourced null-body call (close review round 3)'],
        ['wo-ps4-nameref', 'read r < ptr; declare -n r; r=\'$([[ -f ready ]] && exec env git --version >/dev/null; :)\'"$r"; . ./lib.sh; :', 'env(){ unset -f env; env(){ > f; }; env git --version; }\nenv\nenv(){ > ready; }\nenv git --version\n', true, 'the same with PS4 set through a nameref read from a file (close review round 4: compare reports either reading\'s findings)', 'lib.sh', [['file', 'ptr', 'PS4\n']]],
        ['wo-ps4-comsub-ctl', 'PS4=\'$([[ -f ready ]] && exec env git --version >/dev/null)\'"$PS4"; . ./lib.sh; :', 'env git --version; > ready\n', true, 'control — the same after a sourced command that ran'],
        // A record naming PS4 makes its shell, and every fork image that inherits its PS4, a trace gap (PS4
        // trace-gap row, 2026-10-15): the PS4 `$( )` fork no record launched takes none of their records.
        ['ps4-ac', 'PS4=\'$([[ -f ready ]] && exec env git --version >/dev/null; :)\'"$PS4"; . ./lib.sh; :', 'env(){ > nullfn.out; }; env git --version; > ready\n', true, 'a PS4 `$( )` that execs `env git` right after a sourced null-body call (the PS4 brief\'s string)'],
        ['ps4-subshell', 'PS4=\'$([[ -f ready ]] && exec env git --version >/dev/null; :)\'"$PS4"; ( . ./lib.sh; : )', 'env(){ > nullfn.out; }; env git --version; > ready\n', true, 'the same in a subshell that inherits the PS4'],
        ['ps4-declare-indirect', 'v=PS4; declare "$v=\\$([[ -f ready ]] && exec env git --version >/dev/null; :)$PS4"; . ./lib.sh; :', 'env(){ > nullfn.out; }; env git --version; > ready\n', true, 'the same with PS4 set by `declare "$v=…"` (the record shows the name expanded)'],
        ['ps4-exec-bash-script', 'PS4=\'$(:)\'"$PS4"; bash -c \'. ./lib.sh; :\'; :', 'env git --version\n', 'script', 'control — the file\'s own `env git` in a `bash -c` the gap shell forked (an exec\'d bash sets PS4 afresh)'],
        ['ps4-exec-in-place-script', 'PS4=\'$(:)\'"$PS4"; exec bash -c \'. ./lib.sh; :\'', 'env git --version\n', 'script', 'control — the file\'s own `env git` after the setter exec\'d `bash -c` in place (close review round 1)'],
        ['ps4-other-pid', '( declare -p PS4 >/dev/null ); . ./lib.sh; env git --version; :', 'env(){ > nullfn.out; }; env git --version; unset -f env\n', true, 'a literal `env git` after a sourced null-body call, with PS4 named only in an earlier subshell (the write order stays on)'],
        // A nameref declaration may set PS4 with no record naming it (PS4 nameref row, 2026-10-16).
        ['ps4-nameref-for', 'declare -n r=q; for r in $(< ptr); do r=\'$([[ -f ready ]] && exec env git --version >/dev/null; :)\'"$r"; done; . ./lib.sh; :', 'env(){ > nullfn.out; }; env git --version; > ready\n', true, 'a PS4 `$( )` set through a nameref a `for` header retargeted from a file', 'lib.sh', [['file', 'ptr', 'PS4\n']]],
        ['ps4-nameref-append', 'declare -n r=PS; declare -n r+=4; r=\'$([[ -f ready ]] && exec env git --version >/dev/null; :)\'"$r"; . ./lib.sh; :', 'env(){ > nullfn.out; }; env git --version; > ready\n', true, 'a PS4 `$( )` set through a nameref whose target `declare -n r+=4` appended to PS4 (close review round 1)'],
        ['ps4-nameref-upper', 'declare -nu r=ps4; r=\'$([[ -f ready ]] && exec env git --version >/dev/null; :)\'"$r"; . ./lib.sh; :', 'env(){ > nullfn.out; }; env git --version; > ready\n', true, 'a PS4 `$( )` set through `declare -nu r=ps4`, uppercased to PS4 (close review round 2)'],
        ['ps4-nameref-lower-ctl', 'declare -n r=ps4; r=\'$([[ -f ready ]] && exec env git --version >/dev/null; :)\'"$r"; . ./lib.sh; :', 'env(){ > nullfn.out; }; env git --version; > ready\n', 'none', 'control — `declare -n r=ps4` without `-u` sets the variable ps4, never PS4: no git runs'],
        ['ps4-nameref-ctl', 'read r < ptr; declare -a r; . ./lib.sh; :', 'env git --version\n', 'script', 'control — a `declare -a` (no nameref) leaves the file\'s own `env git` `script`', 'lib.sh', [['file', 'ptr', 'PS4\n']]],
        ['ps4-nameref-target-ctl', '. ./lib.sh; :', 'f(){ local -n out=$1; out=1; }; f x; env git --version\n', 'script', 'control — a sourced helper\'s fixed-target `local -n out=$1` leaves the file\'s own `env git` `script`'],
        // A `case` clause that forks before its first record (case-header row, 2026-10-15): the child writes the
        // inherited header with its parent's marker; that copy is dropped from the parent's order.
        ['wo-case-subshell', '. ./lib.sh; case x in x) ( : ); env git --version;; esac; :', 'env(){ > nullfn.out; }; env git --version; unset -f env\n', true, 'a literal `env git` after a `( : )` in a `case` clause, after a sourced null-body `env` call (the case-header brief\'s string)'],
        ['wo-case-comsub-pattern', '. ./lib.sh; case x in $(echo x)) env git --version;; esac; :', 'env(){ > nullfn.out; }; env git --version; unset -f env\n', true, 'the same where a pattern\'s `$( )` forks'],
        ['wo-case-async', '. ./lib.sh; case x in x) : & env git --version; wait;; esac; :', 'env(){ > nullfn.out; }; env git --version; unset -f env\n', true, 'the same where an async command forks'],
        ['wo-case-subshell-script', '. ./lib.sh; :', 'env(){ > nullfn.out; }; env git --version; unset -f env; case x in x) ( : ); env git --version;; esac\n', 'script', 'control — the file\'s own later `env git` after its null-body `env` call, inside such a clause'],
        ['rec-unset-hide', ". ./lib.sh; env bash -c 'git --version'; . ./lib.sh; :", `${RD}if [ -z "$S" ]; then S=1; env(){ unset -f env; PATH=$PWD/d:$PATH env bash -c 'git --version'; }; env; else PATH=$PWD/d:$PATH env bash -c 'git --version'; fi\n`, true, 'a literal `env bash -c` after a sourced function `env` that unset itself and ran the program'],
        ['rec-unset-nested', ". ./lib.sh; env bash -c 'git --version'; . ./lib.sh; :", `${RD}if [ -z "$S" ]; then S=1; g(){ unset -f env; }; env(){ g; PATH=$PWD/d:$PATH env bash -c 'git --version'; }; env; else PATH=$PWD/d:$PATH env bash -c 'git --version'; fi\n`, true, 'the same, unset by a function the body called'],
        ['rec-unset-trap', ". ./lib.sh; env bash -c 'git --version'; . ./lib.sh; :", `${RD}if [ -z "$S" ]; then S=1; env(){ trap 'unset -f env' USR1; kill -USR1 $BASHPID; PATH=$PWD/d:$PATH env bash -c 'git --version'; }; env; else PATH=$PWD/d:$PATH env bash -c 'git --version'; fi\n`, true, 'the same, unset by a trap action'],
        // The second adversarial pass: an `unset` that need not remove the function, a re-definition, a
        // grandchild printing after its parent moved on — each hid git or reported a sourced one when
        // the recursion reading flipped or the bound read a descendant's record.
        ['rec-var-unset', '. ./lib.sh; env git --version; :', 'env(){ env=1; unset env; if [ -z "$R" ]; then R=1; env git --version; fi; }; env; unset -f env\n', true, 'a literal `env git` after a sourced recursive `env` whose bare `unset env` removed a variable'],
        ['rec-redefine', '. ./lib.sh; env git --version; :', 'env(){ unset -f env; env(){ :; }; env git --version; }; env; unset -f env\n', true, 'a literal `env git` after a sourced `env` that unset and re-defined itself, then called the new one'],
        ['bound-procsub-hide', 'mkfifo p q; env git --version 2> >({ :; : > q; } < p); . ./lib.sh', 'env(){ > p; < q; }; env git --version; unset -f env\n', true, 'a literal `env git` whose process substitution prints while the parent sits in a sourced null-body call'],
        ['bound-late-grandchild', '. ./lib.sh; :', 'env sh -c \'(sleep .2; bash -c "git --version") &\'; sleep .6\n', 'script', 'control — a sourced `env sh -c` whose backgrounded grandchild prints after the file moved on'],
        ['rec-unset-script', '. ./lib.sh; :', "env(){ unset -f env; env bash -c 'git --version'; }; env\n", 'script', 'control — a sourced function `env` that unset itself runs the file\'s own `env bash -c`'],
        ['lr-script', '. ./lib.sh', "bash -c 'git --version' | cat\n", 'script', 'control — a sourced stage\'s own in-place `bash -c`'],
        ['lr-script-fork', "( bash -c 'true a'; . ./lib.sh )", "bash -c 'git --version'\n", 'script', 'control — a `bash -c` the sourced file forks'],
      ]) {
        const r = await O.runCase(st.filter, minus(id, ['git']), { c, fixtures: [['file', file, lib], ...more] }, CASE_T5);
        const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
        const has = got.includes('miss-exec:git');
        ok(has === (judged === true) && !r.harnessError, `launch record (real bash): ${what} is ${judged === true ? 'judged' : judged}${has === (judged === true) ? '' : ` — got ${got.join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
      }
      // The PS4 brief's acceptance criterion verbatim (PS4 trace-gap row, 2026-10-15): the string reports
      // `miss-exec:git`, and with lib.sh's own later `env git --version` after the call it reports nothing new.
      {
        const AC = 'PS4=\'$([[ -f ready ]] && exec env git --version >/dev/null; :)\'"$PS4"; . ./lib.sh; :';
        for (const [id, lib, what] of [
          ['ps4-ac-exact', 'env(){ > nullfn.out; }; env git --version; > ready\n', 'the PS4 brief\'s string reports exactly `miss-exec:git`'],
          ['ps4-ac-script', 'env(){ > nullfn.out; }; env git --version; > ready; env git --version\n', 'the same with lib.sh\'s own later `env git --version` reports nothing new'],
        ]) {
          const r = await O.runCase(st.filter, minus(id, ['git']), { c: AC, fixtures: [['file', 'lib.sh', lib]] }, CASE_T5);
          const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
          const fine = JSON.stringify(got) === JSON.stringify(['miss-exec:git']);
          ok(fine && !r.harnessError, `PS4 gap (real bash): ${what}${fine ? '' : ` — got ${got.join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
        }
      }
      // The nameref brief's acceptance criterion verbatim (PS4 nameref row, 2026-10-16): PS4 set through a
      // nameref whose target came from a file reports exactly `miss-exec:git` (hidden before: no record names PS4).
      {
        const NR = 'read r < ptr; declare -n r; r=\'$([[ -f ready ]] && exec env git --version >/dev/null; :)\'"$r"; . ./lib.sh; :';
        for (const [id, lib, what] of [
          ['ps4-nameref-exact', 'env(){ > nullfn.out; }; env git --version; > ready\n', 'the nameref brief\'s string reports exactly `miss-exec:git`'],
          ['ps4-nameref-script', 'env(){ > nullfn.out; }; env git --version; > ready; env git --version\n', 'the same with lib.sh\'s own later `env git --version` reports nothing new'],
        ]) {
          const r = await O.runCase(st.filter, minus(id, ['git']), { c: NR, fixtures: [['file', 'lib.sh', lib], ['file', 'ptr', 'PS4\n']] }, CASE_T5);
          const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
          const fine = JSON.stringify(got) === JSON.stringify(['miss-exec:git']);
          ok(fine && !r.harnessError, `PS4 nameref (real bash): ${what}${fine ? '' : ` — got ${got.join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
        }
      }
      // A bash that traces nothing (bash-run-as-sh row, 2026-10-14): argv[0] `sh`, posix or privileged
      // mode, or no BASH_ENV reaches it — its literal git is observed through execve, as dash's is.
      // Hidden before. The `dash`, `rbash` and `label` aliases (traced) are the controls.
      const SHF = [['file', 'f', 'true\n'], ['file', 'g', 'git --version\n']];
      for (const [id, c, judged, what] of [
        ['ut-sh', "sh -c \"$(cat f)\"; exec -a sh bash -c 'git --version'", true, 'a literal `exec -a sh bash -c` after a runtime `sh -c`'],
        ['ut-sh-subst', 'sh -c "$(cat f)"; exec -a sh bash -c "$(cat g)"', true, 'the same with a `"$(cat g)"` body (judged, as every alias is: its argv[0] is no carrier the extractor saw)'],
        ...['dash', 'rbash', 'label'].map((n) => [`ut-ctl-${n}`, `${n} -c "$(cat f)"; exec -a ${n} bash -c 'git --version'`, true, `control — the \`${n}\` alias (it traces)`]),
        ['ut-sh-fork', "exec -a sh bash -c 'git --version; :'", true, 'a git the `sh` image forks'],
        ['ut-sh-stdin', "echo 'git --version' | exec -a sh bash", true, 'a literal-fed stdin bash exec\'d as `sh`'],
        ['ut-posix', "bash --posix -c 'git --version; :'", true, 'a `bash --posix -c`'],
        ['ut-o-posix', "bash -o posix -c 'git --version; :'", true, 'a `bash -o posix -c`'],
        ['ut-priv', "bash -p -c 'git --version; :'", true, 'a privileged `bash -p -c`'],
        ['ut-posixly', "POSIXLY_CORRECT=1 bash -c 'git --version; :'", true, 'a `bash -c` with POSIXLY_CORRECT in its environment'],
        ['ut-bashenv', "BASH_ENV= bash -c 'git --version; :'", true, 'a `bash -c` with BASH_ENV emptied'],
        ['ut-xt', "ORACLE_XT=/tmp/elsewhere bash -c 'git --version; :'", true, 'a `bash -c` whose trace goes to another file'],
        ['ut-sh-script', 'exec -a sh bash g', 'script', 'control — a script FILE run by bash as `sh`'],
      ]) {
        const r = await O.runCase(st.filter, minus(id, ['git']), { c, fixtures: SHF }, CASE_T5);
        const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
        const has = got.includes('miss-exec:git');
        ok(has === (judged === true) && !r.harnessError, `untraced bash (real bash): ${what} is ${judged === true ? 'judged' : judged}${has === (judged === true) ? '' : ` — got ${got.join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
      }
      // A `$` / backtick the string single-quotes never expands (body-runtime row, 2026-10-20): a -c
      // body is runtime only where its `$` and the extractor's `unknown` agree. Hidden before in every
      // form with a launch record.
      for (const [id, c, judged, what] of [
        ['br-fork', "bash -c 'g\\it --version # $'; :", true, 'a forked `bash -c` whose body single-quotes a `$`'],
        ['br-exec', "exec bash -c 'g\\it --version # $'", true, 'the same exec\'d in place'],
        ['br-env', "env bash -c 'g\\it --version # $'; :", true, 'the same through `env`'],
        ['br-sh', "sh -c 'g\\it --version # $'; :", true, 'the same in `sh -c`'],
        ['br-backtick', "bash -c 'g\\it --version # `x`'; :", true, 'a body single-quoting a backtick'],
        ['br-var', "bash -c 'g\"\"it --version; echo $HOME'; :", true, 'a body that also reads a variable'],
        ['br-eval', "eval 'g\\it --version # $'", true, 'an eval operand single-quoting a `$` (its quote-removed words name git)'],
        // A literal body whose text does not name the command (`${g}it`), so no spelling rescues it:
        // only the body word's own `unknown` decides.
        ['br-built', "bash -c 'g=g; ${g}it --version'; :", true, 'a literal body building `git` from its own `g=g`'],
        ['br-built-opt', "bash -o pipefail -c 'g=g; ${g}it --version'; :", true, 'the same past an option argument'],
        ['br-built-0', "bash -c 'g=g; ${g}it --version' \"$X\"; :", true, 'the same with an unknown `$0` argument'],
        ['br-ctl-subst', 'bash -c "$(cat g)"; :', 'runtime', 'control — `bash -c "$(cat g)"`'],
        ['br-ctl-concat', 'bash -c "true; $(cat g)"; :', true, 'residual — `bash -c "true; $(cat g)"` (its literal text holds no `$`: a false finding, as at HEAD)'],
        ['br-ctl-var', 'B=$(cat g); bash -c "$B"; :', 'runtime', 'control — `bash -c "$B"`, B from a file'],
        ['br-ctl-eval', 'eval "true; $(cat g)"', true, 'residual — `eval "true; $(cat g)"` (the same)'],
        // Close review rounds 1-2: a body a `$( )` / `$(( ))` alone made unknown stays literal, and a
        // runtime body's literal text rescues a name the way bash reads it (`br-rt-var`).
        ['br-rt-arith', 'bash -c "g\\it --version; : $((1+1))"; :', true, 'a body made runtime by `$((…))` alone, its literal `g\\it`'],
        ['br-rt-eval-sub', 'eval "g\\it --version $(true)"; :', true, 'an eval operand made runtime by `$(true)`, its literal `g\\it`'],
        ['br-rt-sub', 'bash -c "g\\it --version; $(cat f)"; :', true, 'a body with a file\'s `$(cat f)`, its literal `g\\it`'],
        ['br-rt-bsgit', 'bash -c "\\git --version $(cat f)"; :', true, 'a body with a file\'s `$(cat f)`, its literal `\\git`'],
        ['br-rt-var', 'X=1; bash -c "g\\it --version; : $X"; :', true, 'a body made runtime by `$X`, its literal `g\\it` (hidden at HEAD too)'],
        ['br-rt-brace', 'bash -c "{git,--version} $(true)"; :', true, 'a body made unknown by `$(true)` alone, its literal `{git,--version}`'],
        ['br-rt-glob', 'bash -c "/usr/bin/gi[t] --version $(true)"; :', true, 'the same with a literal `gi[t]` glob'],
        ['br-rt-heredoc', 'bash -c "bash <<E\ng\\it --version\nE\n: $(true)"; :', true, 'the same with a literal heredoc\'s `g\\it`'],
        // A literal body the dequoted `$` misreads still rescues the name for a runtime shell (`was`): the
        // aliased shell borrows the `$(cat f)` carrier's runtime body (key-only matching), and HEAD
        // judges its git through that sibling's text.
        ['br-rescue-sibling', "shopt -s expand_aliases; alias e='env'\nbash -c \"$(cat f)\"; e \"$BASH\" -c 'git --version'; bash -c ': git # $'; :", true, 'a borrowing shell\'s git, rescued by a `$`-holding literal sibling'],
      ]) {
        const r = await O.runCase(st.filter, minus(id, ['git']), { c, fixtures: SHF }, CASE_T5);
        const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
        // Either kind reports git (an opaque word in the string makes it `miss-exec-opaque`).
        const has = got.includes('miss-exec:git') || got.includes('miss-exec-opaque:git');
        ok(has === (judged === true) && !r.harnessError, `body runtime (real bash): ${what} is ${judged === true ? 'judged' : judged}${has === (judged === true) ? '' : ` — got ${got.join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
      }
      // A PS4 bash could not expand is printed as written (PS4 expansion failure row, 2026-10-20): its
      // record has no marker, so the shell traces nothing from there and its commands are observed
      // through execve. Hidden before (the shell still counted as tracing). Exact findings: a stopped
      // trace also counts as an untraced shell, so its invisible `:` is no over-extraction.
      const PF = [['file', 'lib.sh', 'git --version\n']];
      for (const [id, c, want, what] of [
        ['pf-unset-setu', 'unset BASH_COMMAND; set -u; git --version; :', ['miss-exec:git'], '`unset BASH_COMMAND; set -u` then a literal git'],
        ['pf-nameref', 'declare -n BASH_COMMAND=Y; git --version; :', ['miss-exec:git'], 'a nameref on BASH_COMMAND, then a literal git'],
        ['pf-bashpid', 'unset BASHPID; set -u; git --version; :', ['miss-exec:git'], 'the same through BASHPID'],
        ['pf-subshell', 'unset BASH_COMMAND; set -u; ( git --version ); :', ['miss-exec:git'], 'a literal git in a subshell after it'],
        ['pf-func', 'g() { git --version; }; unset BASH_COMMAND; set -u; g; :', ['miss-exec:git'], 'a literal git in a function the string defines'],
        ['pf-ctl', 'set -u; git --version; :', ['miss-exec:git'], 'control — `set -u` alone'],
        ['pf-grp', '{ unset BASH_COMMAND; set -u; git --version; } 247>/dev/null; :', ['miss-exec:git'], 'a failure inside a group whose trace goes to /dev/null'],
        ['pf-exec247', 'exec 247>/dev/null; unset BASH_COMMAND; set -u; git --version; :', ['miss-exec:git'], 'a failure after `exec 247>/dev/null`'],
        ['pf-xtracefd', 'BASH_XTRACEFD=2; unset BASH_COMMAND; set -u; git --version; :', ['miss-exec:git'], 'a failure after the trace moved to stderr'],
        ['pf-exec-fresh', "unset BASH_COMMAND; set -u; exec bash -c '. ./lib.sh; :'", [], 'control — a bash exec\'d after it loads the prelude afresh: its sourced file\'s git stays `script`'],
        ['pf-src', 'unset BASH_COMMAND; set -u; . ./lib.sh; :', ['miss-exec:git'], 'residual — a sourced file\'s git after the trace stopped is judged (a false finding, the safe direction)'],
      ]) {
        const r = await O.runCase(st.filter, minus(id, ['git']), { c, fixtures: PF }, CASE_T5);
        const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
        const fine = JSON.stringify(got) === JSON.stringify(want);
        ok(fine && !r.harnessError, `PS4 expansion failure (real bash): ${what} reports ${JSON.stringify(want)}${fine ? '' : ` — got ${JSON.stringify(got)}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
      }
      // The same text the string prints itself, anywhere but the trace log, stops nothing (close review
      // round 1): its shell still traces, so an extracted command that never ran is still over-extraction.
      // The extractor gains one command no string runs, `zzphantom`, to make that finding observable.
      const phantom = (id) => {
        const d = path.join(scratch, `lib-phantom-${id}`);
        fs.mkdirSync(d, { recursive: true });
        for (const f of ['shell-tokenize.js', 'deny-rules.js', 'bash-bracket.js']) fs.copyFileSync(path.join(REPO, 'dhx', 'lib', f), path.join(d, f));
        fs.copyFileSync(path.join(REPO, 'dhx', 'lib', 'shell-commands.js'), path.join(d, 'shell-commands-full.js'));
        fs.writeFileSync(path.join(d, 'shell-commands.js'), `const F = require('./shell-commands-full.js');\n`
          + 'module.exports = { ...F, extractCommands: (c) => { const ex = F.extractCommands(c); const k = (ex.commands || []).slice(-1)[0]; '
          + 'return k ? { ...ex, commands: [...ex.commands, { ...k, words: [\'zzphantom\'] }] } : ex; } };\n');
        return d;
      };
      for (const [id, c, want, what] of [
        ['ph-ctl', 'true; :', ['over:zzphantom'], 'control — a healthy trace reports the phantom'],
        ['ph-stdout', "printf '+\\001${BASHPID}\\n'; :", ['over:zzphantom'], 'the unexpanded text printed to stdout'],
        ['ph-stderr', "printf '+\\001\\001${BASHPID}\\n' >&2; :", ['over:zzphantom'], 'the same, escape byte doubled, to stderr'],
        ['ph-fail', 'unset BASH_COMMAND; set -u; true; :', [], 'control — a real failure stops the trace, so nothing is over-extraction'],
        ['ph-247', "printf '+\\001${BASHPID}\\n' >&247; :", [], 'residual — the text written to fd 247 itself reads as a failure (as a forged marker there reads as a record)'],
      ]) {
        const r = await O.runCase(st.filter, phantom(id), { c, fixtures: [] }, CASE_T5);
        const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
        const fine = JSON.stringify(got) === JSON.stringify(want);
        ok(fine && !r.harnessError, `PS4 expansion failure (real bash): ${what} reports ${JSON.stringify(want)}${fine ? '' : ` — got ${JSON.stringify(got)}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
      }
      // A sourced coproc's child shell is the file's (coproc-true row, 2026-10-14): its `env` execs
      // `bash -c true` in place, and that bash's `true` read as the string's (`miss-builtin:true`).
      for (const [id, c, lib, want, what] of [
        ['cp-script', '. ./lib.sh; :', 'coproc env bash -c true; wait\n', (g) => g.length === 0, 'a sourced `coproc env bash -c true; wait` reports nothing'],
        ['cp-literal', "coproc env bash -c 'git --version'; wait", 'true\n', (g) => g.includes('miss-exec:git') && !g.includes('miss-builtin:true'), 'control — a literal `coproc env bash -c \'git --version\'` reports `miss-exec:git`'],
      ]) {
        const r = await O.runCase(st.filter, minus(id, ['git']), { c, fixtures: [['file', 'lib.sh', lib]] }, CASE_T5);
        const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
        ok(want(got) && !r.harnessError, `coproc (real bash): ${what}${want(got) ? '' : ` — got ${got.join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
      }
      // A stdin shell a wrapper exec'd in place is its own image (wrapper-stdin row, 2026-10-14): a
      // function its input defines runs the string's text, as `| bash` and `| timeout 5 bash` (which
      // forks its bash) already did. Before, `| env bash` read the body as a file and hid the git.
      const WF = 'f(){ git --version; }; f';
      for (const [id, c, lib, judged, what] of [
        ['ws-env', `echo '${WF}' | env bash`, null, true, 'a function `echo \'…\' | env bash` defines'],
        ['ws-bare', `echo '${WF}' | bash`, null, true, 'control — the same through `| bash`'],
        ['ws-timeout', `echo '${WF}' | timeout 5 bash`, null, true, 'control — the same through `| timeout 5 bash`'],
        ['ws-top', "echo 'git --version' | env bash", null, true, 'control — `echo \'git --version\' | env bash`, its top level'],
        ['ws-nice-env', `echo '${WF}' | nice env bash`, null, true, 'a function `echo \'…\' | nice env bash` defines (a run of two wrappers)'],
        ['ws-exec-heredoc', `exec env bash <<'X'\n${WF}\nX`, null, true, 'a function a heredoc fed to `exec env bash` defines (in place from the -c shell)'],
        ['ws-sourced', '. ./lib.sh; :', `echo '${WF}' | env bash\n`, 'script', 'control — a sourced `echo \'…\' | env bash`'],
        ['ws-script', 'bash lib.sh', `exec env bash <<'X'\n${WF}\nX\n`, 'script', 'control — a script file\'s `exec env bash <<…`'],
      ]) {
        const r = await O.runCase(st.filter, minus(id, ['git']), { c, fixtures: lib === null ? [] : [['file', 'lib.sh', lib]] }, CASE_T5);
        const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
        const has = got.includes('miss-exec:git');
        ok(has === (judged === true) && !r.harnessError, `wrapper stdin (real bash): ${what} is ${judged === true ? 'judged' : judged}${has === (judged === true) ? '' : ` — got ${got.join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
      }
      // A shell exec'd in place by a sourced file's or a runtime eval's record is that file's or that
      // text's (in-place row, 2026-10-18): the brief's criterion verbatim, each reporting exactly nothing
      // (extractor minus git), and the literal `exec bash <<'X'` reporting exactly `miss-exec:git`.
      // Before, the sourced forms read `miss-exec:f,miss-exec:git` and the eval'd ones `miss-exec:git`.
      // The residual pinned last: git that IS the string's literal text, fed to a shell a sourced
      // `exec bash` starts, reads as the file's — parity with the forking `bash` (2026-10-08 fork B).
      for (const [id, c, files, want, what] of [
        ['ip-sourced-bare', '. ./lib.sh; :', [['lib.sh', `exec bash <<'X'\n${WF}\nX\n`]], [], 'a sourced `exec bash <<\'X\'` defining and calling f'],
        ['ip-sourced-env', '. ./lib.sh; :', [['lib.sh', `exec env bash <<'X'\n${WF}\nX\n`]], [], 'the same through a sourced `exec env bash <<\'X\'`'],
        ['ip-eval-bare', 'X=$(cat f); eval "$X"', [['f', "exec bash -c 'git --version'\n"]], [], 'runtime eval text\'s `exec bash -c \'git --version\'`'],
        ['ip-eval-env', 'X=$(cat f); eval "$X"', [['f', "exec env bash -c 'git --version'\n"]], [], 'runtime eval text\'s `exec env bash -c \'git --version\'`'],
        ['ip-literal', `exec bash <<'X'\n${WF}\nX`, [], ['miss-exec:git'], 'control — the string\'s own `exec bash <<\'X\'`'],
        ['ip-ctl-script', 'bash lib.sh', [['lib.sh', `exec bash <<'X'\n${WF}\nX\n`]], [], 'control — a script file\'s `exec bash <<\'X\'`'],
        ['ip-ctl-fork', 'X=$(cat f); eval "$X"', [['f', "bash -c 'git --version'\n"]], [], 'control — runtime eval text\'s forking `bash -c`'],
        ['ip-literal-after-fork', ". ./lib.sh; { exec bash -c 'git --version'; } 247>/dev/null", [['lib.sh', "bash -c 'git --version'\n"]], ['miss-exec:git'], 'control — a literal exec whose record goes to /dev/null, after lib.sh\'s own forking `bash -c` of the same argv (close review round 1)'],
        ['ip-residual-exec', ". ./lib.sh <<< 'git --version'", [['lib.sh', 'exec bash\n']], [], 'residual — a literal herestring fed to a sourced `exec bash`'],
        ['ip-residual-fork', ". ./lib.sh <<< 'git --version'", [['lib.sh', 'bash\n']], [], 'residual — the same fed to a sourced forking `bash`'],
      ]) {
        const r = await O.runCase(st.filter, minus(id, ['git']), { c, fixtures: files.map(([n, text]) => ['file', n, text]) }, CASE_T5);
        const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
        const fine = JSON.stringify(got) === JSON.stringify(want);
        ok(fine && !r.harnessError, `in place (real bash): ${what} reports ${want.join(',') || 'nothing'}${fine ? '' : ` — got ${got.join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
      }
      // An `exec` the shell survived (execfail) used up its own record (failed-exec row, 2026-10-14):
      // never the launch of a later in-place run whose argv key it spells. Before, the image was cut
      // at the failed record and a runtime function's git (`body` holds its definition) read as the
      // string's. Each case reports nothing (extractor minus git), or the literal control's git.
      for (const [id, c, want, what] of [
        ['fx-wrapper', "shopt -s execfail; eval \"$(cat body)\"; exec /missing/env bash; f; exec /usr/bin/env bash <<< ':'", [], 'a runtime function called after a failed `exec /missing/env bash`'],
        ['fx-none', "shopt -s execfail; eval \"$(cat body)\"; f; exec /usr/bin/env bash <<< ':'", [], 'control — the same with no failed exec'],
        ['fx-literal', "shopt -s execfail; f(){ git --version; }; exec /missing/env bash; f; exec /usr/bin/env bash <<< ':'", ['miss-exec:git'], 'control — a literal `f(){ git --version; }`'],
        ['fx-bash', "shopt -s execfail; eval \"$(cat body)\"; exec /missing/bash; f; exec /usr/bin/bash <<< ':'", [], 'a runtime function called after a failed `exec /missing/bash` (no wrapper)'],
        // An `exec` whose PATH lookup found nothing makes no execve (fd-247 write-order row, 2026-10-15): the
        // successful run's record is the image's last record written before its execve.
        ['nx-env', "shopt -s execfail; eval \"$(cat body)\"; P=$PATH; PATH=/nonexistent; exec env bash; PATH=$P; f; exec env bash <<< ':'", [], 'a runtime function called after a not-found `exec env bash`'],
        ['nx-bash', "shopt -s execfail; eval \"$(cat body)\"; P=$PATH; PATH=/nonexistent; exec bash; PATH=$P; f; exec bash <<< ':'", [], 'a runtime function called after a not-found `exec bash`'],
        ['nx-env-literal', "shopt -s execfail; f(){ git --version; }; P=$PATH; PATH=/nonexistent; exec env bash; PATH=$P; f; exec env bash <<< ':'", ['miss-exec:git'], 'control — a literal `f(){ git --version; }` before a not-found `exec env bash`'],
        ['nx-bash-literal', "shopt -s execfail; f(){ git --version; }; P=$PATH; PATH=/nonexistent; exec bash; PATH=$P; f; exec bash <<< ':'", ['miss-exec:git'], 'control — a literal `f(){ git --version; }` before a not-found `exec bash`'],
      ]) {
        const r = await O.runCase(st.filter, minus(id, ['git']), { c, fixtures: [['file', 'body', 'f(){ git --version; }\n']] }, CASE_T5);
        const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
        const fine = JSON.stringify(got) === JSON.stringify(want);
        ok(fine && !r.harnessError, `failed exec (real bash): ${what} reports ${want.join(',') || 'nothing'}${fine ? '' : ` — got ${got.join(',') || 'nothing'}${r.harnessError ? ` (${r.harnessError})` : ''}`}`);
      }
      {
        const r = await O.runCase(st.filter, minus('ut-over', []), { c: "bash --posix -c ':'", fixtures: [] }, CASE_T5);
        const got = (r.findings || []).map((x) => `${x.kind}:${x.name}`);
        ok(!got.includes('over::') && !r.harnessError, `untraced bash (real bash): a \`bash --posix -c :\` reports no \`over\` for the \`:\` it ran unseen${got.includes('over::') ? ` — got ${got}` : ''}`);
      }
    }
    const seeds = JSON.parse(fs.readFileSync(path.join(REPO, 'tests', 'fixtures', 'shell-oracle', 'seeds.json'), 'utf8'));
    const head = O.libDir({}, scratch);
    const kinds = (r) => new Set((r.findings || []).map((f) => f.kind));
    const severe = (r) => [...kinds(r)].filter((k) => O.SEVERE.has(k));
    const jobs = [];
    for (const s of seeds) {
      jobs.push(() => O.runCase(st.filter, head, s, CASE_T5).then((r) => {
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
        jobs.push(() => O.runCase(st.filter, lib, s, CASE_T5).then((r) => {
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
