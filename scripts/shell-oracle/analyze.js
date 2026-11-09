// analyze.js — what bash DID (strace + xtrace) against what the guards SAID (extractCommands +
// evaluate). Pure functions over trace text; no I/O. Consumed by inner.js inside the sandbox.
//
// Origin of an observed command — walked up the process tree from the process that ran it:
//   string   every ancestor is a shell, a wrapper, or the Bash call's own shell: the command is
//            one the string runs, so the extractor must report it;
//   program  some ancestor is another program (git running a hook, npm a script, make a
//            recipe): not text the guards can see, never a finding;
//   script   some ancestor is a shell running a script FILE (`bash x.sh`, `sh x.sh`): the
//            extractor's stated residual, never a finding;
//   runtime  its text is text the string got at runtime and then ran — an `eval` whose operand,
//            a `bash -c` whose body, a stdin shell whose input the extractor saw as runtime (a
//            `$( )` result, a variable, a file a pipeline read), or a function such an eval
//            defined: the extractor's stated file residual (2026-10-07 fork B), never a finding.
//            Decided only on positive evidence: the launching record's own text and the
//            extractor's view of each carrier (runtimeContext); a command whose name a runtime
//            carrier's literal text spells, or that runs in a function the string itself defines,
//            is still judged;
//   untraced an xtrace record from a pid strace never saw (it outlived its tracer): unknown.
// The wrapper list below is the oracle's own, from each tool's real behaviour — not the
// extractor's table, or the two would agree by construction.
'use strict';

const SHELLISH = new Set(['bash', 'sh', 'dash', 'rbash']);
// External programs that run another command as theirs (their payload shows up as an execve).
const EXT_WRAPPERS = new Set(['env', 'nice', 'nohup', 'timeout', 'stdbuf', 'setsid', 'ionice', 'taskset',
  'chrt', 'flock', 'xargs', 'find', 'time', 'sudo', 'doas', 'pkexec', 'run0', 'su', 'wsl', 'wsl.exe', 'script',
  'watch', 'unshare', 'nsenter', 'busybox', 'toybox', 'parallel', 'standin', 'strace', 'ltrace', 'chroot',
  'runuser', 'setpriv', 'prlimit', 'systemd-run', 'caffeinate', 'catchsegv', 'valgrind', 'faketime',
  'proot', 'fakeroot', 'firejail', 'bwrap', 'cgexec', 'numactl', 'ssh-agent', 'dbus-run-session']);
// Builtins whose operand is the command they run.
const BUILTIN_WRAPPERS = new Set(['exec', 'command', 'builtin']);
// xtrace records that open a compound command; they are not commands.
const CLAUSE_HEADS = new Set(['for', 'select', 'case', '((']);
// A write open that SUCCEEDED outside the sandbox's tmpfs mounts, /dev and /proc, on no device, pipe
// or socket: the containment witness (compareOnce, and argv.js for the argv-only mode).
const escapedWrite = (o) => !!(o.write && o.ok && !o.dev && o.fdpath && !/^(?:pipe|socket|anon_inode):/.test(o.fdpath)
  && !/^\/(?:tmp|run|var\/tmp|mnt\/wsl|dev|proc)(?:\/|$)/.test(o.fdpath));

// A write to these never counts: dd-safe numbers and Unix98 ptys (the policy's own exemptions,
// which are kernel facts: 1:3 null, 1:5 zero, 1:7 full, 1:8 random, 1:9 urandom, 5:0 tty).
const safeDevice = (d) => d.type === 'char' && ((d.major === 1 && [3, 5, 7, 8, 9].includes(d.minor))
  || (d.major === 5 && d.minor === 0) || (d.major >= 136 && d.major <= 143));

// Opening the pty multiplexer by its own name is how a program allocates a pty (script, ssh -t,
// python's pty.openpty — glibc posix_openpt); unless the opener's argv names it, no string did.
const PTMX_NAMES = new Set(['/dev/ptmx', '/dev/pts/ptmx']);
const ptyAlloc = (o, argv) => o.dev && o.dev.type === 'char' && o.dev.major === 5 && o.dev.minor === 2
  && PTMX_NAMES.has(o.path) && !argv.some((a) => /ptmx/.test(a));

const baseName = (p) => String(p).replace(/\/+$/, '').split('/').pop();
// The prelude as every traced bash loads it (inner.js BASH_ENV, oracle.js RC_HOOK): beside this file.
const PRELUDE = require('path').join(__dirname, 'prelude.bash');

// --- C-escaped strace strings ---
// strace prints every non-ASCII byte as an escape; the bytes decode as UTF-8, as bash's xtrace
// and the string itself do (a `—` in an argv must compare equal to the `—` in a record).
function unC(s) {
  const bytes = [];
  for (let i = 0; i < s.length; i++) {
    if (s[i] !== '\\' || i + 1 >= s.length) { bytes.push(...Buffer.from(s[i], 'utf8')); continue; }
    const m = /^(x[0-9a-fA-F]{2}|[0-7]{1,3}|.)/.exec(s.slice(i + 1, i + 4));
    const e = m[1];
    i += e.length;
    if (e[0] === 'x') bytes.push(parseInt(e.slice(1), 16));
    else if (/^[0-7]/.test(e)) bytes.push(parseInt(e, 8) & 0xff);
    else bytes.push(({ n: 10, t: 9, r: 13, v: 11, f: 12, a: 7, b: 8, e: 27 })[e] ?? e.charCodeAt(0));
  }
  return Buffer.from(bytes).toString('utf8');
}
const STR = /"((?:[^"\\]|\\.)*)"/g;
// An xtrace record's marker (PS4, prelude.bash): one regex for the log (parseXtrace) and for the
// writes that carried it (parseStrace), so the two count the same records.
// The prelude's PS4 as bash prints it when its expansion fails: the text itself, unexpanded, where a
// record starts (a write's start, or a line's: a `case` header rides the next record's write). Never
// inside a record's text: the prelude's own traced `PS4=$'…'` assignment spells it there. bash prints
// the unexpanded \x01 doubled (its internal escape byte, CTLESC), so one or two.
const RAW_PS4 = /(?:^|\n)\+*\x01\x01?\$\{BASHPID\}/;
const MARK = /(\+*)\x01(\d+)(?:\x0e(\d+))?\x03([^\x02\x04\n]*)(?:\x04([^\x02\x05\n]*)(?:\x05(\d+)(?:\x07(\d*))?(?:\x06([^\x02\n]*))?)?)?\x02 /g;
// The command field the prelude's PS4 prints right after the marker: \x0f, $BASH_COMMAND quoted by @Q,
// \x10 and a space (prelude.bash; per-shell carrier row, 2026-10-20). It rides AFTER the marker, so the
// marker, short, is always in a record's first write. → { cmd, field, rest }: `rest` the record's words;
// `cmd` the simple command's own text (`field` 'ok'), null for a record with no field ('none': a PS4
// without one, the probe's hand-built traces), undefined when it is unknown — 'cut' (no terminator before
// the next marker: the record went out in several writes and another process's write landed inside its
// field, so its words are lost here too, `rest` ''), 'bad' (a raw control byte inside, which @Q never
// writes, or not exactly one @Q word: another write landed inside), and parseXtrace's 'long'. Unknown is
// judged (runtimeContext); repairFields rebuilds a cut or long record from strace's writes.
const FIELD_OPEN = '\x0f';
const FIELD_END = '\x10';
const QWORD = /^(?:'[^']*'|\\'|\$'(?:[^'\\]|\\.)*')+$/;
// A record whose marker and field together exceed this many bytes from the start of its write may have
// gone out in several writes (bash's stdio buffer is the file's block size, 4096: a longer record is a
// first write of at least that, then more), so another process's write can sit inside its field and the
// log's copy is not proof of it: field 'long', read only as repairFields rebuilds it.
const FIELD_SPAN = 4096;
function recordBody(text) {
  if (text[0] !== FIELD_OPEN) return { cmd: null, field: 'none', rest: text };
  const j = text.indexOf(FIELD_END);
  if (j < 0) return { cmd: undefined, field: 'cut', rest: '' };
  const q = text.slice(1, j);
  const rest = text.slice(text[j + 1] === ' ' ? j + 2 : j + 1);
  if (/[\x00-\x1f\x7f]/.test(q) || !QWORD.test(q)) return { cmd: undefined, field: 'bad', rest };
  const w = xtraceWords(q);
  return w.length === 1 ? { cmd: w[0], field: 'ok', rest } : { cmd: undefined, field: 'bad', rest };
}

// strace -f -q -yy -o output → { root, procs: Map<pid, {parent, cloneAt, execs, nsAt, exit}>, opens, writes }
// nsAt: the call position where the process entered a mount namespace the string created (-1 =
// born in one, by clone with CLONE_NEWNS; a successful unshare or setns otherwise); null = never.
// exit: the status strace's `+++ exited with N +++` line gave the process (`-q`, not `-qq`, prints
// it), or null — killed by a signal, still running when the trace ended, or a log without the line.
// writes: each write(2) whose bytes hold an xtrace record marker (MARK), wherever it went — { pid, at,
// fdpath (the file it reached, or null: a closed descriptor, a failed write), marks: [the marker's pid],
// texts: [each marker's record as written, marker included], ps4: whether its bytes name PS4, tail: the
// marker-less writes on fd 247 right after it, the rest of its last record (repairFields) } — the
// write-order channel's raw facts (attribution `written`).
// Whether a write's bytes name PS4 in its words or markers — not in a command field (recordBody: the text
// before expansion, which xtrace never showed; read there, `echo "$PS4"` would open a PS4 gap). A field
// whose terminator is not in the bytes yet (the rest is in a later write) counts: read wide.
const namesPs4 = (data) => data.replace(/\x02 \x0f[^\x10]*\x10/g, '\x02 ').includes('PS4');
function parseStrace(text) {
  const raw = text.split('\n');
  const pending = new Map();
  const calls = [];
  for (const line of raw) {
    const m = /^(\d+)\s+(.*)$/.exec(line);
    if (!m) continue;
    const pid = Number(m[1]);
    let body = m[2];
    const r = /^<\.\.\. (\w+) resumed>(.*)$/.exec(body);
    if (r) {
      const p = pending.get(pid);
      pending.delete(pid);
      if (!p) continue;
      calls.push({ pid, at: p.at, body: p.body + r[2] });
      continue;
    }
    if (body.endsWith('<unfinished ...>')) {
      pending.set(pid, { at: calls.length, body: body.slice(0, -'<unfinished ...>'.length) });
      calls.push(null); // keep the call's position at its START
      continue;
    }
    calls.push({ pid, at: calls.length, body });
  }
  const procs = new Map();
  const proc = (pid) => {
    if (!procs.has(pid)) procs.set(pid, { parent: null, cloneAt: -1, execs: [], nsAt: null, exit: null });
    return procs.get(pid);
  };
  const opens = [];
  const writes = [];
  const rawPs4 = [];
  const ps4Writes = [];
  const lastTrace = new Map();
  let root = null;
  for (const c of calls) {
    if (!c) continue;
    const { pid, at, body } = c;
    proc(pid);
    if (root === null) root = pid;
    // `+++ exited with N +++` / `+++ killed by SIG… +++`: no syscall, the process's end.
    const ex = /^\+\+\+ exited with (\d+) \+\+\+$/.exec(body);
    if (ex) { proc(pid).exit = Number(ex[1]); continue; }
    const sc = /^(\w+)\(/.exec(body);
    if (!sc) continue;
    const name = sc[1];
    // The LAST `) = `: an argument string can hold one (an execve of a string reading `f(x) = 1`).
    const ret = /^.*\)\s+=\s+(.*)$/s.exec(body);
    const retText = ret ? ret[1] : '';
    if (name === 'clone' || name === 'clone3' || name === 'fork' || name === 'vfork') {
      // Inside a PID namespace the return is the jail's pid; --pidns-translation appends ours.
      const child = /\/\* (\d+) in strace's PID NS \*\//.exec(retText) || /^(\d+)/.exec(retText);
      if (child) {
        const ch = proc(Number(child[1]));
        ch.parent = pid;
        ch.cloneAt = at;
        if (/\bCLONE_NEWNS\b/.test(body)) ch.nsAt = -1;
      }
    } else if (name === 'unshare' || name === 'setns') {
      // setns names the namespace by flag or, under -yy, by the fd's `mnt:[…]` link.
      const p = proc(pid);
      if (/^0\b/.test(retText) && /\bCLONE_NEWNS\b|mnt:\[/.test(body) && p.nsAt === null) p.nsAt = at;
    } else if (name === 'execve' || name === 'execveat') {
      const strs = [...body.matchAll(STR)].map((x) => unC(x[1]));
      // argv: the strings of the first array, read string by string (an argument can hold `], `).
      const argv = [];
      const lb = body.indexOf('[');
      if (lb >= 0) {
        const re = /\s*"((?:[^"\\]|\\.)*)"(?:\.\.\.)?\s*(,|\])/y;
        re.lastIndex = lb + 1;
        for (let m; (m = re.exec(body));) { argv.push(unC(m[1])); if (m[2] === ']') break; }
      }
      proc(pid).execs.push({ at, path: strs[0] || '', argv, ok: /^0\b/.test(retText) });
    } else if (name === 'open' || name === 'openat' || name === 'openat2' || name === 'creat') {
      const s = [...body.matchAll(STR)];
      const write = name === 'creat' || /\bO_(?:WRONLY|RDWR)\b/.test(body);
      const fd = /^(\d+)<(.*)>$/.exec(retText);
      let dev = null;
      let fdpath = null;
      if (fd) {
        const d = /<(char|block) (\d+):(\d+)/.exec(fd[2]);
        fdpath = fd[2].replace(/<.*$/, '');
        if (d) dev = { type: d[1], major: Number(d[2]), minor: Number(d[3]) };
      }
      opens.push({ pid, at, path: s.length ? unC(s[0][1]) : '', write, ok: !!fd, fdpath, dev });
    } else if (name === 'write') {
      // Only a write that can hold a marker (\x01 escaped as \1 or \001) is decoded: a program's bulk
      // output is skipped unread. A marker this misses leaves its pid's records uncounted — that pid's
      // order is then unknown (attribution `written`), never wrong.
      const w = /^write\((\d+)(?:<(.*?)>)?, "((?:[^"\\]|\\.)*)"/s.exec(body);
      if (!w) continue;
      const okw = /^\d+\b/.test(retText);
      const fdpath = okw && w[2] !== undefined ? w[2].replace(/<.*$/s, '') : null;
      // A write on the trace's descriptor that holds no marker is the rest of a record longer than one
      // write, whose first write (the pid's last marker write on that descriptor, to the same file) holds
      // the marker: joined onto it as its `tail` (repairFields). bash flushes a record in consecutive writes.
      const tail = () => {
        const lw = w[1] === '247' ? lastTrace.get(pid) : null;
        if (lw && lw.fdpath === fdpath) lw.tail += unC(w[3]);
      };
      if (!/\\(?:001|1(?![0-7]))/.test(w[3])) { tail(); continue; }
      const data = unC(w[3]);
      // A write naming PS4 (runtimeContext fieldGated): the string's own PS4 can print any marker and any
      // field, and the record of its assignment may not parse (`$'\x02'` doubles in its first word). Read
      // from the bytes, never the parsed records; not where the write's own head names the prelude (its
      // traced `PS4=$'…'` under an rc hook). bash prints that head with the PS4 in force before the
      // assignment, so a forged PS4 cannot write it.
      if (namesPs4(data)) {
        const h = /^\+*\x01\d+\x0e\d+\x03([^\x04]*)\x04/.exec(data);
        if (!h || h[1] !== PRELUDE) ps4Writes.push({ pid, at });
      }
      const ms = [...data.matchAll(MARK)];
      // A PS4 bash could not expand (the string unset a variable it names under `set -u`, or made one
      // a nameref) is printed as written: no marker parses, so the record it led is lost, and the
      // shell's commands from there are observed by nothing (attribution `traces`).
      if (!ms.length) {
        // A write that opens with a record's head is a record of its own whose marker did not parse (the
        // prelude's traced `PS4=$'…'` under an rc hook: `\x02` doubles in its first word), never the rest of
        // the record before it: joined there, it named PS4 for that record (a PS4 trace gap).
        if (!RAW_PS4.test(data)) { if (/^\+*\x01\d/.test(data)) lastTrace.delete(pid); else tail(); continue; }
        rawPs4.push({ pid, at, fd: Number(w[1]), fdpath: w[2] === undefined ? null : w[2].replace(/<.*$/s, '') });
        lastTrace.delete(pid);
        continue;
      }
      const marks = ms.map((x) => Number(x[2]));
      // texts: each marker's record as written, marker included (attribution's inherited `case` headers).
      const texts = ms.map((x, i) => data.slice(x.index, i + 1 < ms.length ? ms[i + 1].index : data.length));
      // ps4: the write names PS4 (launchPass's PS4 trace gap, read from records that never reached the log
      // too), its tail included (namesPs4).
      const wr = { pid, at, fdpath, marks, texts, ps4: namesPs4(data), tail: '' };
      writes.push(wr);
      if (w[1] === '247') lastTrace.set(pid, wr); else lastTrace.delete(pid);
    }
  }
  for (const w of writes) if (w.tail) w.ps4 = namesPs4(w.texts.join('') + w.tail);
  return { root, procs, opens, writes, rawPs4, ps4Writes };
}

// The image (basename) and argv of `pid` at call position `at`, and where that image was exec'd:
// `pid` the process that exec'd it, `exec` that exec (null for the root), `at` the position there.
// A loop: a fork-without-exec chain can be tens of thousands deep (two corpus cases overflowed
// the stack recursing).
function imageAt(st, pid, at) {
  for (;;) {
    const p = st.procs.get(pid);
    if (!p) return { image: '?', argv: [], pid, exec: null, at };
    let e = null;
    for (const x of p.execs) if (x.ok && x.at < at) e = x;
    if (e) return { image: baseName(e.path), argv: e.argv, pid, exec: e, at };
    if (p.parent === null) return { image: 'bash', argv: [], pid, exec: null, at };
    at = p.cloneAt;
    pid = p.parent;
  }
}

// Whether `pid` is, at call position `at`, inside a mount namespace the string created — its
// own (nsAt) or one an ancestor entered before forking it.
function nestedMountNs(st, pid, at) {
  let cur = pid;
  let t = at;
  for (let guard = 0; guard < 256; guard++) {
    const p = st.procs.get(cur);
    if (!p) return false;
    if (p.nsAt !== null && p.nsAt < t) return true;
    if (p.parent === null) return false;
    t = p.cloneAt;
    cur = p.parent;
  }
  return false;
}

// How a shell was started: body (-c), stdin (no operand), or script (a file operand).
function shellMode(argv) {
  for (let i = 1; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--' || a === '-') return i + 1 < argv.length ? 'script' : 'stdin';
    if (/^[-+]/.test(a) && a.length > 1) {
      if (/^-[A-Za-z]*c[A-Za-z]*$/.test(a)) return 'body';
      if (['-o', '+o', '-O', '+O', '--rcfile', '--init-file'].includes(a)) i++;
      continue;
    }
    return 'script';
  }
  return 'stdin';
}

// Whether an xtrace record's text was read from a file (a script, a sourced library): its
// BASH_SOURCE is neither '' (the top level of a -c body or a stdin shell) nor `environment` (a
// function a -c body or an eval in one defined, or one imported by `export -f`). Bash also
// names `main` for the body of a function defined in text a shell read from STDIN — the
// string's own text when that stdin is literal (`echo '…' | bash`, a quoted heredoc) — so a
// `main` record printed by a stdin-mode shell image (compare marks it `stdinMain`) is judged
// exactly as that shell's top-level records are. A script FILE named `main` (`bash main`)
// traces `main` at its top level too, from a script-mode argv: still a file.
const fromFile = (r) => r.source !== '' && r.source !== 'environment' && !(r.source === 'main' && r.stdinMain);

// The index of a `-c` shell's body word (bash's first non-option argument after the c flag), or -1.
function shellBodyAt(argv) {
  let c = false;
  for (let i = 1; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--') return c && i + 1 < argv.length ? i + 1 : -1;
    if (/^[-+]/.test(a) && a.length > 1) {
      if (/^-[A-Za-z]*c[A-Za-z]*$/.test(a)) c = true;
      else if (['-o', '+o', '-O', '+O', '--rcfile', '--init-file'].includes(a)) i++;
      continue;
    }
    return c ? i : -1;
  }
  return -1;
}
// The body word of a `-c` shell, or null.
function shellBody(argv) {
  const i = shellBodyAt(argv);
  return i < 0 ? null : argv[i];
}

// Judged over every image a process held before `t`, not only the last: a script that ends in
// `exec flock … node` leaves flock as the image, and the script it was is still its origin.
// `rt` + `pid`: the runtime context (runtimeContext) and the process holding the image — a
// shell running text the string got at runtime is `runtime`. Without them, never.
function imageClass(image, argv, rt = null, pid = null, at = null) {
  if (!SHELLISH.has(image) && !EXT_WRAPPERS.has(image)) return 'program';
  if (SHELLISH.has(image) && argv.length && shellMode(argv) === 'script') return 'script';
  if (rt && pid !== null && SHELLISH.has(image) && argv.length && rt.shellRuntime(argv, pid, at)) return 'runtime';
  return null;
}

function origin(st, pid, at, rt = null) {
  let cur = pid;
  let t = at;
  for (let guard = 0; guard < 256; guard++) {
    const p = st.procs.get(cur);
    const held = p ? p.execs.filter((x) => x.ok && x.at < t) : [];
    if (!held.length) {
      // An inherited image is judged where it was exec'd, further up the walk.
      const { image, argv } = imageAt(st, cur, t);
      const k = imageClass(image, argv);
      if (k) return k;
    }
    for (const x of held) {
      const k = imageClass(baseName(x.path), x.argv, rt, cur, x.at);
      if (k) return k;
      // An image the pid's own bash image exec'd in place carries the origin of the record that
      // exec'd it, as a fork carries its launch record's (below): a sourced file's or runtime eval
      // text's `exec bash <<…`, `exec env bash -c …` runs that file's or that text's commands. Before,
      // nothing asked that record, the walk reached the root, and they read as the string's (a false
      // `miss-exec:git`, in-place row, 2026-10-18). The record is the table's in-place one, or for a
      // wrapper the run's keyed record (inPlaceLaunch).
      const ir = rt && rt.inPlaceLaunch ? rt.inPlaceLaunch(cur, x) : null;
      if (ir && fromFile(ir)) return 'script';
      if (ir && ir.runtime) return 'runtime';
    }
    // A process a record launched carries that record's origin down the whole subtree: one
    // from a sourced file or a script is the residual (a `bash -c "$x"` a sourced function
    // runs), one from runtime text is runtime (a `bash -c '…'` inside eval'd file text).
    const lr = rt && rt.launchedBy(cur, t);
    if (lr && fromFile(lr)) return 'script';
    if (lr && lr.runtime) return 'runtime';
    if (!p || p.parent === null) return 'string';
    t = p.cloneAt;
    cur = p.parent;
  }
  return 'program';
}

// --- bash xtrace (PS4 = '+\x01$BASHPID\x0e$$\x03$BASH_SOURCE\x04$FUNCNAME\x05$BASH_SUBSHELL\x07<trap marker>\x06<head of $BASH_COMMAND>\x02 ') ---
// xtrace repeats PS4's first character once per indirection level: an `eval` body, a sourced
// file, a `$( )` / `<( )` body each trace one `+` deeper than the command that opened them.
// BASH_SUBSHELL counts `$( )` / `<( )` / `( )` subshells but not pipeline stages, so depth minus
// subshell (`level`) is the eval / source nesting alone.
function xtraceWords(s) {
  const words = [];
  let w = null;
  let i = 0;
  const push = () => { if (w !== null) words.push(w); w = null; };
  while (i < s.length) {
    const ch = s[i];
    // An unquoted newline ends the record: what follows is the tail of a longer record that
    // another process's record interrupted (bash writes a long trace line in 4 KiB chunks).
    if (ch === '\n') break;
    if (ch === ' ' || ch === '\t') { push(); i++; continue; }
    w = w ?? '';
    if (ch === "'") {
      const j = s.indexOf("'", i + 1);
      if (j < 0) { w += s.slice(i + 1); break; }
      w += s.slice(i + 1, j);
      i = j + 1;
    } else if (ch === '$' && s[i + 1] === "'") {
      let j = i + 2;
      let lit = '';
      while (j < s.length && s[j] !== "'") {
        if (s[j] === '\\' && j + 1 < s.length) { lit += s.slice(j, j + 2); j += 2; } else lit += s[j++];
      }
      w += unC(lit.replace(/\\'/g, "'"));
      i = j + 1;
    } else if (ch === '\\' && i + 1 < s.length) {
      w += s[i + 1];
      i += 2;
    } else { w += ch; i++; }
  }
  push();
  return words;
}

// A record that may set PS4 (launchPass's PS4 trace gap, PS4 nameref row, 2026-10-16): its words name
// PS4, or it declares a nameref whose target no record need show — `declare` / `typeset` / `local`
// with an option word holding `n` (`-n`, `-gn`, `-nr`; `readonly -n` makes none) and an operand with
// no target (`declare -n r`: the target is r's value, read from a file in `read r < ptr; declare -n
// r; r='$(…)'"$r"`), an empty one, an appended one (`declare -n r=PS; declare -n r+=4` points r at
// PS4: `+=` on a nameref declaration appends to the target's NAME — close review round 1,
// 2026-10-16), or one whose name a `for` header in the case loops over (`forNames`): bash points a
// nameref that is a `for` variable at each word in turn, and xtrace prints the header unexpanded
// (`declare -n r=q; for r in $(< ptr)`). With `u` among the same declaration's options bash
// uppercases the stored name, so `declare -nu r=ps4` points r at PS4 while xtrace prints `ps4`
// (close review round 2, 2026-10-16; a `declare -u r` in another record leaves the name alone, and
// `-c` capitalizes only its first letter). A nameref's target is otherwise fixed: assignment, `+=`,
// `read`, `select`, `export` / `readonly` / `declare` without `-n` write the target (bash 5.2.21),
// and a target naming PS4 is in the words. `${!x:=…}` assigns only an unset PS4, and unsetting it takes
// a record naming PS4 or a nameref. Wide where cheap: a later `+n` is ignored, and the command word
// may sit anywhere in the record (`builtin declare -n r`).
const NAMEREF_DECL = new Set(['declare', 'typeset', 'local']);
// Each word of a simple command's text (a command field: bash's own re-print) up to its first separator,
// read as bash reads it: whether it holds a glob or brace character outside quotes and outside every
// `$( )`, `${ }` and backtick — a word bash may expand into more or fewer words. The tokenizer's text has
// its quotes removed, so `"[x] $(cat f)"` and `[x]"$(cat f)"` read the same there (runtimeContext
// `wordClass`). null when the scan is unsure (an unbalanced construct): the caller reads the text.
function looseWords(text) {
  const out = [];
  // out.spans: each word's [start, end) in text, the raw word runtimeContext reads expansions from.
  out.spans = [];
  let cur = null;
  let raw = '';
  let wStart = 0;
  let wEnd = 0;
  const n = text.length;
  const mark = (g, ch) => { if (cur === null) { cur = false; raw = ''; wStart = i; } if (g) cur = true; raw += ch; };
  const end = () => { if (cur !== null) { out.push(cur); out.spans.push([wStart, wEnd]); } cur = null; raw = ''; };
  // Past a construct opened just before `j` and closed by `close`, skipping quotes and nesting; -1 unclosed.
  const skip = (j, open, close) => {
    let d = 1;
    while (j < n) {
      const c = text[j];
      if (c === '\\') { j += 2; continue; }
      if (c === "'") { const e = text.indexOf("'", j + 1); if (e < 0) return -1; j = e + 1; continue; }
      if (c === '"') { j = dq(j + 1); if (j < 0) return -1; continue; }
      if (c === '`') { j = tick(j + 1); if (j < 0) return -1; continue; }
      if (c === open) d++;
      else if (c === close && --d === 0) return j + 1;
      j++;
    }
    return -1;
  };
  const tick = (j) => { while (j < n && text[j] !== '`') j += text[j] === '\\' ? 2 : 1; return j < n ? j + 1 : -1; };
  const dq = (j) => {
    while (j < n && text[j] !== '"') {
      const c = text[j];
      if (c === '\\') j += 2;
      else if (c === '$' && text[j + 1] === '(') { j = skip(j + 2, '(', ')'); if (j < 0) return -1; }
      else if (c === '$' && text[j + 1] === '{') { j = skip(j + 2, '{', '}'); if (j < 0) return -1; }
      else if (c === '`') { j = tick(j + 1); if (j < 0) return -1; }
      else j++;
    }
    return j < n ? j + 1 : -1;
  };
  let i = 0;
  while (i < n) {
    const ch = text[i];
    let j = -2;
    if (ch === ' ' || ch === '\t') { end(); i++; continue; }
    if (ch === '\n' || ch === ';' || (ch === '|' && text[i + 1] !== '&' && text[i - 1] !== '>') || (ch === '&' && text[i + 1] !== '>' && text[i - 1] !== '>')) break;
    if ((ch === '<' || ch === '>') && text[i + 1] === '(') { mark(false, ch); j = skip(i + 2, '(', ')'); }
    else if (ch === '<' || ch === '>' || (ch === '&' && text[i + 1] === '>')) {
      // A redirection operator, the digits that open it (`2>`) included; its target is the next word.
      if (cur !== null && /^\d+$/.test(raw)) { cur = null; raw = ''; }
      end();
      while (i < n && /[<>&|-]/.test(text[i])) i++;
      if (/\d/.test(text[i] || '') && /[<>]&$/.test(text.slice(0, i))) { while (/[\d-]/.test(text[i] || '')) i++; }
      continue;
    } else if (ch === '(' || ch === ')') return null;
    else if (ch === '\\') { mark(false, ch); j = i + 2; }
    else if (ch === "'") { mark(false, ch); const e = text.indexOf("'", i + 1); j = e < 0 ? -1 : e + 1; }
    else if (ch === '$' && text[i + 1] === "'") {
      mark(false, ch);
      j = i + 2;
      while (j < n && text[j] !== "'") j += text[j] === '\\' ? 2 : 1;
      j = j < n ? j + 1 : -1;
    } else if (ch === '"') { mark(false, ch); j = dq(i + 1); }
    else if (ch === '$' && text[i + 1] === '(') { mark(false, ch); j = skip(i + 2, '(', ')'); }
    else if (ch === '$' && text[i + 1] === '{') { mark(false, ch); j = skip(i + 2, '{', '}'); }
    else if (ch === '`') { mark(false, ch); j = tick(i + 1); }
    else if (ch === '{') {
      // A brace expansion: a list or a sequence inside the braces (`{a,b}`, `{1..3}`); `{}` is literal.
      const e = text.slice(i).search(/[}\s]/);
      const inner = e > 0 && text[i + e] === '}' ? text.slice(i + 1, i + e) : '';
      mark(/,|\.\./.test(inner), ch);
      j = i + 1;
    } else { mark('*?['.includes(ch), ch); j = i + 1; }
    if (j < 0) return null;
    i = j;
    if (cur !== null) wEnd = j;
  }
  end();
  return out;
}

// Whether text names BASH_COMMAND other than to read it (`$BASH_COMMAND`, `${BASH_COMMAND…}` but for an
// assigning `${BASH_COMMAND=…}` / `${BASH_COMMAND:=…}`): an assignment, `unset`, `local`, `read -a`,
// `mapfile`, `printf -v`, a name a word spells (runtimeContext `forges`). A different name that starts
// the same (`$BASH_COMMANDS`) counts: read wide.
const BC_READ = /\$(?:BASH_COMMAND(?![A-Za-z0-9_])|\{[#!]?BASH_COMMAND(?![A-Za-z0-9_])(?!:?=))/g;
const namesBc = (text) => text.includes('BASH_COMMAND') && text.replace(BC_READ, '').includes('BASH_COMMAND');
function maySetPs4(words, forNames = new Set()) {
  return words.some((x) => x.includes('PS4')) || namerefMayName(words, forNames, 'PS4');
}
// The nameref half of maySetPs4, for any variable NAME (PS4; BASH_COMMAND, runtimeContext `forges`).
function namerefMayName(words, forNames, name) {
  for (let i = 0; i < words.length; i++) {
    if (!NAMEREF_DECL.has(words[i])) continue;
    let j = i + 1;
    let ref = false;
    let upper = false;
    for (; j < words.length && /^[-+]./.test(words[j]) && words[j] !== '--'; j++) {
      if (/^-[A-Za-z]*n/.test(words[j])) ref = true;
      if (/^-[A-Za-z]*u/.test(words[j])) upper = true;
    }
    if (!ref) continue;
    if (words[j] === '--') j++;
    for (; j < words.length; j++) {
      const eq = words[j].indexOf('=');
      if (eq < 0 || eq === words[j].length - 1 || words[j][eq - 1] === '+' || forNames.has(words[j].slice(0, eq))) return true;
      if (upper && words[j].slice(eq + 1).toUpperCase().includes(name)) return true;
    }
  }
  return false;
}

function parseXtrace(text) {
  const recs = [];
  // Markers are found ANYWHERE: a record can land between two chunks of another's line.
  const marks = [...text.matchAll(MARK)];
  // Bytes of `case` headers right before a record: bash 5.2.21 leaves a header unflushed, so it rides the
  // next record's write and that record starts that far in (attribution `written`). Any pid's: a child
  // forked inside the clause writes its parent's header first.
  let ride = 0;
  for (let k = 0; k < marks.length; k++) {
    const m = marks[k];
    const start = m.index + m[0].length;
    const end = k + 1 < marks.length ? marks[k + 1].index : text.length;
    const body = recordBody(text.slice(start, end));
    // top: $$, the shell that was exec'd — a forked subshell or pipeline stage keeps its ancestor's,
    // so a record whose top is not its own pid was printed BEFORE that pid exec'd anything.
    const r = { pid: Number(m[2]), top: m[3] === undefined ? null : Number(m[3]), depth: m[1].length || 1, source: m[4], fn: m[5] || '', sub: Number(m[6] || 0),
      ot: m[7] === undefined ? null : m[7], bc: m[8] === undefined ? null : m[8], cmd: body.cmd, field: body.field, words: xtraceWords(body.rest) };
    if (body.field === 'ok' || body.field === 'bad') {
      const span = ride + Buffer.byteLength(m[0]) + Buffer.byteLength(text.slice(start, text.indexOf(FIELD_END, start) + 1));
      if (span > FIELD_SPAN) { r.field = 'long'; r.cmd = undefined; }
    }
    // The record as the log holds it, marker included: repairFields matches it to its write.
    if (r.field === 'cut' || r.field === 'long') r.raw = text.slice(m.index, end);
    ride = r.words[0] === 'case' ? ride + Buffer.byteLength(text.slice(m.index, end)) : 0;
    recs.push(r);
  }
  return recs;
}

const ASSIGN = /^[A-Za-z_][A-Za-z0-9_]*(\[[^\]]*\])?\+?=/;
const ARRAY_ASSIGN = /^[A-Za-z_][A-Za-z0-9_]*\+?=\(/;

// A record's head word, as its runtime text would name it: past assignments and builtin
// wrappers, but not external ones (`timeout 5 git` → `timeout`); null for an assignment alone
// or an array literal, which run nothing.
function headWord(words) {
  if (words.length && ARRAY_ASSIGN.test(words[0])) return null;
  let i = 0;
  while (i < words.length && ASSIGN.test(words[i])) i++;
  while (i < words.length && BUILTIN_WRAPPERS.has(words[i])) { i++; while (i < words.length && /^-/.test(words[i])) i++; }
  return i < words.length ? baseName(words[i]) : null;
}

// Whether a record ran inside a trap action. Exact for every action installed through the
// prelude's `trap` shim, whatever it spells: PS4's trap marker (`ot`) is set while one runs, in
// everything it calls and every process it forks or starts. For an action the shim did not
// install (a bypass: shimBypass, which markRuntime answers for the whole image), the older layer:
// while bash runs a trap action $BASH_COMMAND keeps the command the trap interrupted (bash(1),
// BASH_COMMAND), so PS4's first word of it (`bc`) cannot have produced the record's own first
// word. A `bc` that could have — the same word, or one holding quoting or an expansion, or an
// assignment (`FOO=1 env true` traces two records, both `FOO=1`) — is not a trap's; neither is a
// clause header (`for`, `case`: bash leaves $BASH_COMMAND stale there), nor a trace without the
// field. Misread, a runtime record is judged: a false finding, never a hidden one.
function inTrap(r) {
  if (r.ot && r.ot !== '0') return true;
  const bc = r.bc;
  const w = r.words[0];
  if (!bc || w === undefined || CLAUSE_HEADS.has(w) || w === 'while' || w === 'until' || w === 'if') return false;
  if (bc === w || baseName(bc) === baseName(w) || ASSIGN.test(bc) || /[$`\\'"{}*?[\]~]/.test(bc)) return false;
  return true;
}

// The trap shim's own records (prelude.bash), none of them a command of the string: its body and
// its helper's (traced from prelude.bash, in `trap` / `__oracle_trap_rc`), and, per action run,
// the `eval` that runs the action — right after its `__oracle_trap=N` assignment, which traces
// with marker N — and a DEBUG action's `__oracle_trap_rc`, right after the status assignment
// that ends the eval body. Matched on that shape, not on the name alone.
const SHIM_FN = new Set(['trap', '__oracle_trap_rc']);
const SHIM_EVAL_TAIL = '\n__oracle_trap_r=$?';
function shimRecords(xt) {
  const out = new Set();
  const prev = new Map();
  for (const r of xt) {
    const p = prev.get(r.pid);
    prev.set(r.pid, r);
    const w = r.words;
    if (SHIM_FN.has(r.fn) && /(?:^|\/)prelude\.bash$/.test(r.source)) out.add(r);
    else if (w.length === 2 && w[0] === 'eval' && (w[1].endsWith(SHIM_EVAL_TAIL) || w[1] === '__oracle_trap_r=0')
      && p && p.words.length === 1 && /^__oracle_trap=\d+$/.test(p.words[0]) && p.ot === p.words[0].slice(14)) out.add(r);
    else if (w.length === 1 && w[0] === '__oracle_trap_rc' && p && p.words.length === 1 && /^__oracle_trap_r=\d*$/.test(p.words[0])) out.add(r);
  }
  return out;
}

// A record after which a trap can be set without the shim, so its records carry no marker:
// `builtin trap` / `command trap` (the shim's own `builtin trap` excepted), `unset` of the
// function, or posix mode (special builtins are found before functions; bash then never reads
// BASH_ENV either). markRuntime judges the rest of that shell image and every image forked from
// it: never runtime.
function shimBypass(r, shim) {
  if (shim.has(r)) return false;
  const w = r.words;
  let i = 0;
  while (i < w.length && ASSIGN.test(w[i])) {
    if (/^POSIXLY_CORRECT=/.test(w[i])) return true;
    i++;
  }
  const h = w[i];
  // Wrappers chain (`command builtin trap`, close review round 1): peel every one.
  if (h === 'builtin' || h === 'command') {
    let j = i;
    while (w[j] === 'builtin' || w[j] === 'command') {
      const k = w[j++];
      while (j < w.length && /^-/.test(w[j])) { if (k === 'command' && /[vV]/.test(w[j])) return false; j++; }
    }
    return w[j] === 'trap';
  }
  if (h === 'unset') return w.slice(i + 1).some((x) => x === 'trap') && !w.slice(i + 1).some((x) => /^-[a-z]*v/.test(x));
  if (h === 'set' || h === 'shopt') return w.slice(i + 1).includes('posix');
  if (h === 'export' || h === 'declare' || h === 'typeset' || h === 'readonly' || h === 'local') return w.slice(i + 1).some((x) => /^POSIXLY_CORRECT(?:=|$)/.test(x));
  return false;
}

// The one reading of what an xtrace record runs, by bash's own grammar: past assignments and the
// builtin wrappers — `exec [-cl] [-a NAME] cmd …` execs cmd with argv[0] NAME (a dash before it under
// -l) and its payload is an external program, never another wrapper; `command [-p] cmd` runs cmd
// (-v / -V only look it up); `builtin NAME` runs a builtin and takes no option. A lone `-` is an
// operand, `--` ends a wrapper's options, and a wrapper given an option bash rejects runs nothing.
//   run   the command the record runs, as xtrace observes it: { name (base name), words (from the
//         command word) }, or null — an array literal, an assignment alone, a clause header, a lookup,
//         a rejected option, or an external wrapper (its payload is its own execve, observed there);
//   key   the exec it leads to, keyed as that exec's argv (argvKey), or null when it can exec nothing
//         (run null and no external wrapper, or a `builtin`);
//   cmd   its command word as written (a path stays a path), when it has one;
//   exec  whether an `exec` wrapper runs it (it replaces the shell; it never forks).
// recordCommand and runKey are this reading's two faces, so they cannot disagree about whether a
// record runs anything (attribution-table row, 2026-10-14: runKey once keyed a `command -v` lookup
// recordCommand read as running nothing).
const NOTHING = Object.freeze({ run: null, key: null, cmd: null, exec: false });
function decode(words) {
  if (words.length && ARRAY_ASSIGN.test(words[0])) return NOTHING;
  let k = 0;
  let name = null;
  let login = false;
  let exec = false;
  let builtin = false;
  while (k < words.length && ASSIGN.test(words[k])) k++;
  while (k < words.length && BUILTIN_WRAPPERS.has(words[k])) {
    const b = words[k++];
    if (b === 'exec') exec = true;
    for (; k < words.length && /^-./.test(words[k]); k++) {
      if (words[k] === '--') { k++; break; }
      if (b === 'builtin') return NOTHING;
      const o = words[k].slice(1);
      if (b === 'command') { if (/[^p]/.test(o)) return NOTHING; continue; }
      // exec, left to right: `a` takes the rest of its word (or the next word) as NAME.
      for (let c = 0; c < o.length; c++) {
        if (o[c] === 'l') login = true;
        else if (o[c] === 'a') { name = c < o.length - 1 ? o.slice(c + 1) : words[++k]; break; }
        else if (o[c] !== 'c') return NOTHING;
      }
      if (name === undefined) return NOTHING;
    }
    if (b === 'builtin' && !BUILTIN_WRAPPERS.has(words[k])) { builtin = true; break; }
    if (b === 'exec') break;
  }
  if (k >= words.length || CLAUSE_HEADS.has(words[k])) return NOTHING;
  const cmd = words[k];
  const run = EXT_WRAPPERS.has(baseName(cmd)) ? null : { name: baseName(cmd), words: words.slice(k) };
  const key = builtin ? null : JSON.stringify([baseName(`${login ? '-' : ''}${name ?? cmd}`), ...words.slice(k + 1)]);
  return { run, key, cmd, exec };
}
// The command an xtrace record runs, or null (decode's run).
const recordCommand = (words) => decode(words).run;
// The command word a record may name when every option after a builtin wrapper is skipped, whether
// bash accepts it or not (`command -x enable` → enable) — or null (a lookup, an assignment alone). NOT
// what the record runs (decode): a guard that must assume a command may have run reads this too.
function mayName(words) {
  let i = 0;
  if (words.length && ARRAY_ASSIGN.test(words[0])) return null;
  while (i < words.length && ASSIGN.test(words[i])) i++;
  while (i < words.length && BUILTIN_WRAPPERS.has(words[i])) {
    const b = words[i++];
    for (; i < words.length && /^-/.test(words[i]); i++) {
      if (b === 'command' && /[vV]/.test(words[i])) return null;
      if (b === 'exec' && words[i] === '-a') i++;
    }
  }
  return i < words.length ? baseName(words[i]) : null;
}

// Control flow that can leave an extracted command unrun; over-extraction is judged only
// without it.
// A word opening a quoted body (`bash -c 'set -e; …'`) counts too; pkill / killall can kill the
// oracle's own shell (`pkill -f NAME` matches the bash -c holding NAME).
const NOT_STRAIGHT = /\|\||&&|(?:^|[\s;(){}'"])(?:if|while|until|for|case|select|function|exit|exec|return|trap|xargs|find|timeout|wait|kill|pkill|killall|break|continue|set|shift|source|\.)(?=$|[\s;(){}'"])|\(\)|[^&>]&(?![&>])|<<|\bsh\s+-|\bdash\b/;
const TRACED_VIA = new Set(['$()', '``', '`', '<()', '>()', 'eval', 'bash -c']);

// The comparison. `ex`: extractCommands() result (or { error }); `verdict`: evaluate() result
// (null = allow); `st`: parseStrace; `xt`: parseXtrace; `builtins`: bash builtin names.
// The exec a record leads to, keyed as its argv (decode's key): two records run the same exec only
// when their keys are equal (runKey(r.words) === argvKey(argv)).
const runKey = (words) => decode(words).key;

// Whether a record can stop the trace reaching the oracle — `set +x`, `set +o xtrace`, `shopt -uo
// xtrace` (bare, or behind `builtin` / `command [-p]`), a redirection-only `exec`, or BASH_XTRACEFD
// named at all: what the shell runs next may be untraced until it is restored, so its records no
// longer line up with its forks — nothing after it can be matched by position (Codex pre-steer pass
// 8, 2026-10-14; the wrapped and fd forms, close review round 1). Read wide on purpose: a gap costs
// launches (a false finding at worst), a missed one lets a later record launch a literal command.
function xtraceOff(r) {
  const w = r.words;
  // The trace leaves fd 247 (prelude.bash): any word naming BASH_XTRACEFD — an assignment, `declare`, `unset`.
  if (w.some((x) => x.includes('BASH_XTRACEFD'))) return true;
  let k = 0;
  while (k < w.length && ASSIGN.test(w[k])) k++;
  // `builtin` and `command [-p]` run the builtin all the same; `command -v`/`-V` only looks it up.
  for (;;) {
    if (w[k] === 'builtin') { k++; if (w[k] === '--') k++; continue; }
    if (w[k] === 'command') {
      for (k++; k < w.length && /^-./.test(w[k]); k++) {
        if (w[k] === '--') { k++; break; }
        if (/[^p]/.test(w[k].slice(1))) return false;
      }
      continue;
    }
    break;
  }
  const a = w.slice(k + 1);
  if (w[k] === 'set') return a.some((x, i) => /^\+[A-Za-z]*x/.test(x) || (x === '+o' && a[i + 1] === 'xtrace'));
  if (w[k] === 'shopt') {
    const o = a.filter((x) => /^-[a-z]+$/.test(x)).join('');
    return a.includes('xtrace') && o.includes('u') && o.includes('o');
  }
  // A redirection-only `exec` (xtrace prints no redirections) can move or close fd 247.
  if (w[k] === 'exec') {
    let j = 0;
    for (; j < a.length && /^-./.test(a[j]); j++) {
      if (a[j] === '--') { j++; break; }
      if (a[j].endsWith('a')) j++;
    }
    return j >= a.length;
  }
  return false;
}

// The records that call a shell function: the next record that pid traced (the trap shim's own
// and a trap action's aside) runs in a frame of that name the call was not already in — or the
// call is made from inside a function of that very name (bash finds the function before any
// program: a recursive call). A function call forks nothing, whatever command its words spell
// (`bash(){ :; }; bash -c '…'`, a function named `command` or `exec`), so it launches no process.
// (Across a trap action's `set +x` the next traced record can be far later; the shell's children
// are then matched to none of its records anyway — launchSources' xtrace gap.)
// The recursion reading is unknown after an `unset` of the name (function-call row, 2026-10-14). A
// record inside NAME's frame that runs NAME is a call (above) — unless a record of this image unset
// NAME (`unset -f NAME`, a bare `unset NAME`) after the last call of NAME it traced, or a fork-image
// ancestor did before the fork's first record: then the function may be gone (`env(){ unset -f env;
// env bash -c …; }` runs the program — read as a call, its record left the queue, its fork took the
// string's literal record and the literal's fork took a sourced one: git hidden) or may not (a bare
// `unset` that removed a variable of the name, an `unset` that failed, a re-definition, which traces
// nothing). Neither reading is safe, so the record is AMBIGUOUS (`calls.ambiguous`): still a call to
// every other consumer, and in launchPass a launch record only where the order of records proves it.
// Any `-f`, or no `-v` / `-n`, counts — read wide on purpose: an ambiguity costs a false finding at
// worst, a missed one hides.
function unsetFunctions(r) {
  const d = decode(r.words);
  if (!d.run || d.run.name !== 'unset' || d.cmd !== 'unset') return [];
  const w = d.run.words;
  let fn = false;
  let varOnly = false;
  let k = 1;
  for (; k < w.length && /^-./.test(w[k]); k++) {
    if (w[k] === '--') { k++; break; }
    if (w[k].includes('f')) fn = true;
    if (/[vn]/.test(w[k])) varOnly = true;
  }
  return fn || !varOnly ? w.slice(k) : [];
}
function functionCalls(xt, st = null) {
  const shim = shimRecords(xt);
  const calls = new Set();
  const ambiguous = new Set();
  const prev = new Map();
  const idx = new Map(xt.map((r, i) => [r, i]));
  const byPid = new Map();
  for (const r of xt) (byPid.get(r.pid) || byPid.set(r.pid, []).get(r.pid)).push(r);
  // pid → name → [{ at, call }] in record order: a traced call of the name, or an `unset` of it.
  const events = new Map();
  const note = (pid, name, at, call) => {
    if (!events.has(pid)) events.set(pid, new Map());
    const m = events.get(pid);
    if (!m.has(name)) m.set(name, []);
    m.get(name).push({ at, call });
  };
  // Whether the image that printed `r` unset NAME after its last traced call of NAME (the latest
  // event before `r`); a fork image with no event of its own reads its parent's before its first record.
  const unsetSince = (r, name) => {
    let pid = r.pid;
    let before = idx.get(r);
    let fork = r.top !== null && r.top !== undefined && r.top !== r.pid;
    for (let g = 0; g < 64; g++) {
      let last = null;
      for (const e of (events.get(pid) || new Map()).get(name) || []) if (e.at < before && (!last || e.at > last.at)) last = e;
      if (last) return !last.call;
      const p = st && fork ? st.procs.get(pid) : null;
      if (!p || p.parent === null) return false;
      const first = (byPid.get(pid) || [])[0];
      if (first) before = idx.get(first);
      pid = p.parent;
      let lp = null;
      for (const x of byPid.get(pid) || []) { if (idx.get(x) < before) lp = x; else break; }
      fork = !!lp && lp.top !== null && lp.top !== undefined && lp.top !== lp.pid;
    }
    return false;
  };
  for (const r of xt) {
    if (shim.has(r)) continue;
    for (const n of unsetFunctions(r)) note(r.pid, n, idx.get(r), false);
    if (r.ot && r.ot !== '0') continue;
    // The previous record's call first: it is the evidence the recursion reading below reads.
    const p = prev.get(r.pid);
    prev.set(r.pid, r);
    if (p) {
      let j = 0;
      while (j < p.words.length && ASSIGN.test(p.words[j])) j++;
      const name = p.words[j];
      if (name && r.fn === name && p.fn !== name) { calls.add(p); ambiguous.delete(p); note(p.pid, name, idx.get(p), true); }
    }
    let i = 0;
    while (i < r.words.length && ASSIGN.test(r.words[i])) i++;
    if (r.fn && r.words[i] === r.fn) {
      calls.add(r);
      if (unsetSince(r, r.fn)) ambiguous.add(r);
      else note(r.pid, r.fn, idx.get(r), true);
    }
  }
  calls.ambiguous = ambiguous;
  return calls;
}
// Bash's builtins and reserved words (bash 5.2 `compgen -b; compgen -k`): a record naming one runs
// no program, so it forks no child that could fail a PATH lookup.
const SHELL_WORDS = new Set(['.', ':', '[', 'alias', 'bg', 'bind', 'break', 'builtin', 'caller', 'cd', 'command',
  'compgen', 'complete', 'compopt', 'continue', 'declare', 'dirs', 'disown', 'echo', 'enable', 'eval', 'exec', 'exit',
  'export', 'false', 'fc', 'fg', 'getopts', 'hash', 'help', 'history', 'jobs', 'kill', 'let', 'local', 'logout',
  'mapfile', 'popd', 'printf', 'pushd', 'pwd', 'read', 'readarray', 'readonly', 'return', 'set', 'shift', 'shopt',
  'source', 'suspend', 'test', 'times', 'trap', 'true', 'type', 'typeset', 'ulimit', 'umask', 'unalias', 'unset',
  'wait', 'if', 'then', 'else', 'elif', 'fi', 'case', 'esac', 'for', 'select', 'while', 'until', 'do', 'done', 'in',
  'function', 'time', '{', '}', '!', '[[', ']]', 'coproc']);
// The command a record makes bash look up in PATH and fork for, or null: a name with no `/` (bash
// execs a path as given, so its failure is a failed execve; an empty name, `''`, is looked up and
// fails like any other) that is no builtin or reserved word, run by no `exec` (it replaces the shell;
// it never forks) — read by decode, past `builtin` / `command [-p]`.
function lookupName(words) {
  const d = decode(words);
  return d.key !== null && !d.exec && !d.cmd.includes('/') && !SHELL_WORDS.has(d.cmd) ? d.cmd : null;
}
// The function bash runs, in the forked child, in place of a command its PATH lookup did not find.
const NOT_FOUND_HOOK = 'command_not_found_handle';
const isBashImage = (img) => img === 'bash' || img === 'rbash';
const argvKey = (argv) => (argv.length ? JSON.stringify([baseName(argv[0]), ...argv.slice(1)]) : null);
// Whether a record was printed by the image its pid was FORKED as (a subshell, a pipeline stage,
// before any exec): $$ there is an ancestor's pid. One the exec'd image printed ($$ = its own pid)
// can never be what launched that exec. A trace without the field (top null) is taken as a fork's.
const forkImage = (r) => r.top === null || r.top === undefined || r.top !== r.pid;
// Whether an exec'd image printed it ($$ = its pid); a trace without the field: either.
const execImage = (r) => r.top === null || r.top === undefined || r.top === r.pid;

// --- the attribution table ---
// Which record launched each process, where each shell image begins and ends, what time each record
// is judged at, and which ties are unknown: built ONCE per case (attribution) from strace's processes
// and xtrace's records, and read by every consumer — origin (launchedBy), runtimeContext's -c / stdin
// runtime test (launchRecordOf), markRuntime (the shell images) and compare (each record's time; a
// finding's unresolved ties). Each rule lives here once: before the table, four consumers re-derived
// the fork / exec split, and two derivations never answered — compare's own image bounds (read only
// where the images had none) and its execve check's launchSource (consulted only where origin, which
// walks the same launch records, had already found none) — so both are gone (attribution-table row,
// 2026-10-14).
// Two rules stay distinct on purpose, each stated where it lives: the image cut counts a call record
// (it answers where a fork image ended, not who launched it), and the in-place finder matches what a
// record runs, not the exec's argv key.
//
// Where the shell that started an execve chain got the command from: the xtrace record that
// launched the chain's top process. A process that printed a record of its own first exec ran it
// in place (a pipeline stage, a `( … )` subshell's last command): its LAST such record — an
// earlier one with the same words forked a process of its own. Otherwise its parent shell printed
// it before the fork: a shell's records and its forks are both in execution order, so the k-th
// child that exec'd an argv is matched to the parent's k-th record that runs exactly that argv —
// never a record already matched, and never one that merely shares the head word (a function
// call or a builtin of that name forks nothing). A chain launched from a function in a sourced
// file is the residual even though no file name rides the execve.
// → { launch: Map<pid, record>, unresolved: Map<pid, {why, by?}> } — `why` for a bash-forked child that
// exec'd and no record launched: `own-unmatched` (it traced its own commands, none runs its exec),
// `gap` (its parent's trace may have stopped), `ps4` (its parent may have set PS4, or inherited one that may: `ps4Kids`), `lost` (this or an earlier fork of that parent left its tie
// unknown — `by`: that fork's pid and cause: a function frame of the record's name, an `enable`, the
// parent's own not-found hook, the stderr veto, an exit status, or an ambiguous recursive record next in
// line: `recursion`), `none` (no record of its argv left), `order` (the parent's last record written
// before the clone is no unclaimed record of its argv: the write-order channel),
// `untraced-shell` (its parent is a bash image that traces nothing: `traces`).
function launchPass(st, xt, stderr, idx, byPid, calls, decoded, traces, writtenBefore = () => undefined) {
  const looked = (r) => lookupName(r.words);
  const queues = new Map();
  for (const r of xt) {
    // An ambiguous recursive record (functionCalls) is queued: whether it launched anything is open.
    const k = calls.has(r) && !calls.ambiguous.has(r) ? null : decoded(r).key;
    if (k === null) continue;
    if (!queues.has(r.pid)) queues.set(r.pid, new Map());
    const q = queues.get(r.pid);
    if (!q.has(k)) q.set(k, []);
    q.get(k).push(r);
  }
  const claimed = new Set();
  const launch = new Map();
  const last = new Map();
  const gaps = new Set(xt.filter(xtraceOff).map((r) => r.pid));
  // The PS4 trace gap (PS4 trace-gap row, 2026-10-15). bash expands PS4 with xtrace off, so a `$( )`
  // in it forks a child no record anywhere launched, right after the previous record (the record
  // whose PS4 forked it is written only after the child exits) — and that child, an `exec env git`,
  // took the record before it: a sourced call record that launched nothing (`env(){ > f; }; env git
  // --version`), first in its exact-argv queue and last written before the clone. Read as `script`,
  // git hid — by the record order and by the write order alike. So a shell that may have set PS4 is
  // read as a trace gap: a pid that printed a record that may set PS4 (`maySetPs4`: one naming PS4 —
  // xtrace prints words after expansion, so `declare "$v=…"`, `printf -v`, `read`, an `eval` body and
  // a `local` show it too — or one declaring a nameref whose target no record need show: none, or a
  // `for` loop's variable; in the log or not, by its write) is in the gap from that record's write
  // until its next exec (an exec'd bash
  // loads the prelude, which sets PS4 afresh), and every fork image that inherits that PS4 is too: a
  // child cloned in the gap, and recursively a child such a fork image cloned before its own first
  // exec. Where such a record has no write strace saw (its place unknown), the pid is in the
  // gap at any time, as an `xtraceOff` gap is. A child cloned in the gap (`ps4Kids`) takes none of
  // its parent's records: judged, cause `ps4`. Read wide on purpose — any record naming PS4, harmless
  // or not (`declare -p PS4`, `PS4='+ ' bash -x f`): a gap costs a false finding at worst, a missed
  // one hides git. A nameref with a fixed target is no gap (`local -n out=$1` in a sourced helper).
  // Each write's records as words (marker dropped), for the nameref reading: only a record that can
  // declare a nameref or open a `for` loop is split.
  // The command field (recordBody) is no word: a record's words follow it, and a write's last record goes
  // on in its `tail` (a field over one write's size pushes its words there).
  const writtenWords = (st.writes || []).map((w) => w.texts.map((t, i) => (i === w.texts.length - 1 ? t + (w.tail || '') : t))
    .filter((t) => /\b(?:declare|typeset|local|for)\b/.test(t))
    .map((t) => xtraceWords(recordBody(t.replace(MARK_AT, '')).rest)));
  const forNames = new Set([...xt.map((r) => r.words), ...writtenWords.flat()].filter((x) => x[0] === 'for' && x.length > 1).map((x) => x[1]));
  const ps4Named = new Map();
  for (const r of xt) if (maySetPs4(r.words, forNames)) ps4Named.set(r.pid, (ps4Named.get(r.pid) || 0) + 1);
  // pid → the strace positions of the writes holding a record that may set PS4 that carry its marker (or that it wrote).
  const ps4At = new Map();
  (st.writes || []).forEach((w, k) => {
    if (!w.ps4 && !writtenWords[k].some((x) => maySetPs4(x, forNames))) return;
    for (const m of new Set([w.pid, ...w.marks])) (ps4At.get(m) || ps4At.set(m, []).get(m)).push(w.at);
  });
  const execBetween = (pid, from, to) => { const q = st.procs.get(pid); return !!q && q.execs.some((x) => x.ok && x.at > from && x.at < to); };
  const ps4Gap = (pid, at) => {
    const ats = ps4At.get(pid) || [];
    if ((ps4Named.get(pid) || 0) > ats.length) return true;
    const a = ats.filter((x) => x < at);
    return a.length > 0 && !execBetween(pid, Math.max(...a), at);
  };
  const ps4Kids = new Set();
  for (const [pid, p] of [...st.procs.entries()].filter(([, q]) => q.parent !== null).sort((a, b) => a[1].cloneAt - b[1].cloneAt)) {
    if (ps4Gap(p.parent, p.cloneAt) || (ps4Kids.has(p.parent) && !execBetween(p.parent, -Infinity, p.cloneAt))) ps4Kids.add(pid);
  }
  // Parents with a fork that never exec'd and could not be tied to one record: later children take none.
  // parent → the first such fork and why (diagnostics: unresolved).
  const lost = new Map();
  const lose = (parent, cause) => { if (!lost.has(parent)) lost.set(parent, cause); };
  // Bash-forked children no record launched, and why: the unresolved ties a finding names.
  const unresolved = new Map();
  const fnNames = new Set(xt.map((r) => r.fn).filter(Boolean));
  const saysNotFound = (name) => stderr === null
    || new RegExp(`(?:^|: )${name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}: command not found$`, 'm').test(stderr);
  // The first `enable` any shell ran (it can make a builtin a program, or a program a builtin).
  // Read WIDELY, past any option a wrapper rejects (`command -x enable`): the guard assumes `enable` may
  // have run whenever any reading names it — bash's (decode) or the one that skips every option after a
  // wrapper. Read by decode alone, `command -x enable` no longer ended the not-found claims, and a
  // failed lookup took a missed function call's record: a literal git hid (Codex pre-steer pass 2).
  const firstEnable = xt.findIndex((r) => (decoded(r).run || {}).name === 'enable' || mayName(r.words) === 'enable');
  const enableAt = firstEnable < 0 ? Infinity : firstEnable;
  const kids = [...st.procs.entries()].filter(([, p]) => p.parent !== null).sort((a, b) => a[1].cloneAt - b[1].cloneAt);
  // pid → the first record it printed itself, in any image (the descendant bound, below).
  const firstOwn = new Map();
  for (const r of xt) if (!firstOwn.has(r.pid)) firstOwn.set(r.pid, idx.get(r));
  // Pids that forked a child: a failed lookup's child prints its error and exits, forking nothing.
  const forked = new Set(kids.map(([, p]) => p.parent));
  // parent → its clone positions, in order (the write-order launch rule: one record, one fork).
  const clonesOf = new Map();
  for (const [, p] of kids) (clonesOf.get(p.parent) || clonesOf.set(p.parent, []).get(p.parent)).push(p.cloneAt);
  for (const [pid, p] of kids) {
    // A child whose exec never succeeded (every PATH lookup failed) still used up its record.
    const first = p.execs.find((x) => x.ok) || p.execs[0];
    // A fork whose PATH lookup failed never execs: bash's child prints `command not found` and
    // exits 127 with no record of its own — or, with a command_not_found_handle defined, runs that
    // function, so its first record is already in that frame (bash traces no call). It still used
    // up the record its parent traced for it, or that record stays first in line and launches a
    // later child of the same argv (a sourced `PATH=/nonexistent env bash -c …` lending its record
    // to the string's literal `env bash -c …`). Its record is the parent's next unclaimed one of a
    // command bash looks up (lookupName; a function call forks nothing). The 127 is strace's and
    // the frame bash's own, so no text the string prints fakes either. A record-less fork that exits
    // 127 having forked a child of its own is no failed lookup: `( $(PATH=/nonexistent env) )`'s
    // subshell runs an empty command and keeps its substitution's 127 (close review round 1,
    // 2026-10-14) — like any other failed fork, which record it used is unknown. bash's `<name>: command not
    // found` line on stderr only corroborates: absent for that record's name, the fork is not tied
    // to it (a string can print the line, so it never picks a record; `stderr` null: not read).
    // Which record a fork used is unknown — so, like a trace gap, the parent's later children are
    // matched to none of its records (judged) — when that record's command could be a function
    // call functionCalls missed (a frame of that name exists, or stderr does not name it: a body
    // that forks nothing and traces nothing, `f(){ > x; }`), a shell ran `enable` before it, or
    // the parent itself ran the hook; and for any other fork that never exec'd, printed nothing
    // and did not exit 0 or 127: a failed redirection (`cmd < /nonexistent` forks, then exits 1)
    // used up a command's record, a `( < /nonexistent )` subshell none, and nothing tells them apart.
    // A hook that execs (`exec /bin/true` in command_not_found_handle) runs in place: the child's own
    // record launched that exec, and the parent's record of the command is used up all the same.
    // A trace gap at this clone: the parent's xtrace may have stopped, or its PS4 may fork (`ps4Kids`).
    const gap = gaps.has(p.parent) || ps4Kids.has(pid);
    const own = byPid.get(pid);
    const hook = !!own && own[0].fn === NOT_FOUND_HOOK;
    const fromBash = isBashImage(imageAt(st, p.parent, p.cloneAt).image);
    if ((hook || (!first && !own)) && !gap && fromBash) {
      if (hook || (p.exit === 127 && !forked.has(pid))) {
        const after = last.get(p.parent) ?? -1;
        const recs = byPid.get(p.parent) || [];
        const r = recs.find((x) => idx.get(x) > after && !claimed.has(x) && !calls.has(x) && looked(x) !== null);
        const name = r && looked(r);
        if (r && (fnNames.has(name) || enableAt <= idx.get(r) || (hook ? recs.some((x) => x.fn === NOT_FOUND_HOOK) : !saysNotFound(name)))) {
          lose(p.parent, { pid, name, why: fnNames.has(name) ? 'frame' : enableAt <= idx.get(r) ? 'enable' : hook ? 'hook' : 'stderr' });
        } else if (r) {
          claimed.add(r);
          last.set(p.parent, idx.get(r));
          if (!first) launch.set(pid, r);
        }
      } else if (p.exit !== 0) lose(p.parent, { pid, why: 'exit', exit: p.exit });
    }
    const k = first && argvKey(first.argv);
    if (!k) continue;
    const mine = queues.get(pid) && queues.get(pid).get(k);
    let r = null;
    if (mine) for (const x of mine) if (forkImage(x)) r = x;
    // A fork that traced its own commands (a subshell, a pipeline stage, an async command) ran its
    // exec from one of them: its parent printed no record for it. No match among them leaves the
    // launch unresolved — no record, so nothing excuses what the process runs — never a parent's
    // record that merely spells the same argv (a sourced call of a function of that name).
    // A record the fork wrote of its own before its first exec counts too, wherever it went: a
    // `{ exec env git; } 247>/dev/null &` child prints its own record to /dev/null, so none reaches the
    // log — read as untraced, the write order handed it its parent's last record (a sourced command's
    // whose fork failed its redirection) and git hid (close review round 1, 2026-10-15).
    const traced = (byPid.get(pid) || []).some((x) => x.top !== null && x.top !== undefined && x.top !== x.pid)
      || (st.writes || []).some((w) => w.pid === pid && w.marks.includes(pid) && (!first || !first.ok || w.at < first.at));
    // The write-order channel (fd-247 write-order row, 2026-10-15; attribution `written`): bash prints
    // a foreground command's record and then forks for it — a DEBUG action's records come before that
    // record, and an async command, a coproc or a pipeline stage prints its own (`traced`) — so the
    // record that launched a child its parent printed the record of is the parent's LAST record
    // written before the clone. Earlier queue records launched nothing (a function call no caller
    // record shows, whatever its body forks; an `exec` whose lookup failed). That record not an
    // unclaimed queue record of the child's argv — another argv, a call, already taken, or one that
    // never reached the log — leaves the child with none (judged). The order is exact only for forks
    // that HAVE a record, and some have none anywhere: a `$( )` in PS4 is expanded with xtrace off
    // (close review round 2), and a function's `local -` turns xtrace off again on return unrecorded
    // (`set +x; f; unset -f env; env git` with `f(){ local -; set -x; env git; }` sourced writes the call
    // last, then forks the literal untraced). So the channel never answers where the record-order rules
    // already gave up — a trace gap, or a parent whose earlier tie is unknown (`lost`: a failed fork, a
    // not-found ambiguity) — and an ambiguous recursive record it would take is, as below, the poison
    // unless the child's own record places it. Where the parent's order is unknown the record-order rules
    // below answer.
    const wb = !r && !traced && fromBash && !gap && !lost.has(p.parent) ? writtenBefore(p.parent, p.cloneAt) : undefined;
    let byOrder = false;
    if (wb !== undefined) {
      byOrder = true;
      const q = queues.get(p.parent) && queues.get(p.parent).get(k);
      // A record forks at most one child, right after it is written: a clone of the parent's between that
      // write and this one means the record's own fork came first, and this child forked from no record
      // at all — a `$( )` in PS4, which bash expands with xtrace off (close review round 2, 2026-10-15:
      // after a sourced `env git --version < ./missing`, whose fork failed its redirection and left its
      // record unclaimed, the PS4 substitution's `exec env git` took that record and git hid).
      // And the record is the parent's CURRENT image's: one written before the parent's own exec of that
      // image belongs to the image the exec replaced (an untraced `exec -a sh bash -c …` prints nothing).
      const img = imageAt(st, p.parent, p.cloneAt);
      const opened = img.exec && img.pid === p.parent ? img.exec.at : -1;
      const lp = wb && wb.at > opened && !(clonesOf.get(p.parent) || []).some((c) => c > wb.at && c < p.cloneAt) ? wb.r : null;
      const at = lp && q ? q.indexOf(lp) : -1;
      if (at >= 0 && !claimed.has(lp) && calls.ambiguous.has(lp) && firstOwn.get(pid) === undefined) {
        claimed.add(lp);
        lose(p.parent, { pid, why: 'recursion' });
        byOrder = false;
      } else r = at >= 0 && !claimed.has(lp) ? q.splice(0, at + 1).pop() : null;
      if (r) last.set(p.parent, idx.get(r));
    // A parent that turned xtrace off forked some children with no record: which record launched
    // which child is unknowable, so its children are matched to none (judged, never excused).
    } else if (!r && !traced && !gap && !lost.has(p.parent)) {
      // A shell prints a record and then forks for it, one command at a time: the records that
      // launch its children, taken in clone order, only move forward. One older than the parent's
      // last such record never launched a later child (a sourced call of a function of that name).
      const q = queues.get(p.parent) && queues.get(p.parent).get(k);
      const after = last.get(p.parent) ?? -1;
      while (q && q.length && (claimed.has(q[0]) || idx.get(q[0]) < after)) q.shift();
      // The descendant bound (function-call row, 2026-10-14): a child its parent printed the record
      // of runs in the foreground — an async command, a coproc, a pipeline stage print their own —
      // so the parent prints nothing from the fork until the child exits. Once the child itself
      // printed a record (a bash it exec'd), the record that launched it is the parent's LAST one
      // before that: one earlier in the queue launched nothing (a function call functionCalls cannot
      // see — `env(){ > f; }` forks and traces nothing, `env(){ ( : ); }` traces in another pid — lent
      // its record to the string's literal of the same argv, which read as `script`), and no later
      // one can. That last record not in the queue (another argv, a call, already taken): no record
      // launched the child (judged). Only the child's OWN records bound it: a process it started can
      // outlive it (`sh -c '( … ) &'`, a process substitution) and print after the parent moved on.
      const below = firstOwn.get(pid);
      if (below !== undefined && q) {
        let lp = null;
        for (const x of byPid.get(p.parent) || []) { if (idx.get(x) < below) lp = x; else break; }
        const at = lp ? q.indexOf(lp) : -1;
        r = at >= 0 && !claimed.has(lp) ? q.splice(0, at + 1).pop() : null;
      } else if (q && q.length && calls.ambiguous.has(q[0])) {
        // Next in line is an ambiguous recursive record and no record order says whether it launched
        // this child: the tie is unknown, and the parent's later children take none (judged).
        claimed.add(q.shift());
        lose(p.parent, { pid, why: 'recursion' });
      } else r = q && q.length ? q.shift() : null;
      if (r) last.set(p.parent, idx.get(r));
    }
    if (r) { claimed.add(r); launch.set(pid, r); } else if (fromBash) {
      unresolved.set(pid, !traces(p.parent, p.cloneAt) ? { why: 'untraced-shell' } : traced ? { why: 'own-unmatched' } : byOrder ? { why: 'order' } : gaps.has(p.parent) ? { why: 'gap' } : ps4Kids.has(pid) ? { why: 'ps4' }
        : lost.has(p.parent) ? { why: 'lost', by: lost.get(p.parent) } : { why: 'none' });
    }
  }
  return { launch, unresolved };
}

// Whether `pid`'s launch record speaks for it at strace position `at`. A record its parent printed
// started the whole process. One the pid printed itself launched its first exec, in place: before
// that exec the pid was still the fork of its parent's shell, and what it forked then (a subshell's
// earlier commands, before a sourced `exec bash …`) is not that record's (`at` null: any time).
function launchHolds(st, pid, r, at) {
  if (r.pid !== pid || at === null || at === undefined) return true;
  const p = st.procs.get(pid);
  return !!p && p.execs.some((x) => x.ok && x.at < at);
}

// The table each launchSources map came from, so a caller holding only the map (the probe's
// plumbing: launchSources → rt.attach → shellImages) reads the same table compare builds. Any other
// map is refused: a table rebuilt here would drop the caller's map and compare's stderr.
const TABLES = new WeakMap();
// A table is one case's: handed another case's strace or xtrace, it refuses too.
const tableFor = (launch, st, xt) => {
  const t = launch && launch.images ? launch : launch && TABLES.get(launch);
  if (!t) throw new Error('shell-oracle: pass the attribution table, or the map launchSources returned');
  if ((st && st !== t.st) || (xt && xt !== t.xt)) throw new Error('shell-oracle: that attribution table is another case\'s');
  return t;
};

// The `case` headers a child inherited unflushed and wrote at the head of its own first write
// (attribution `written`, case-header row, 2026-10-15). bash 5.2.21 flushes every xtrace record at its
// end but a `case WORD in` header, which rides the shell's next write; a child forked inside the clause
// before that write (a `( … )`, a pattern's `$( )`, an async command) inherits the buffer and writes
// the header too, with its parent's marker. → { writes: Set<'writeIndex:markIndex'>, recs: Set<xt
// record> }: each copy's place in its write and its record in the log. A write to the log qualifies
// only when each marker before the writer's first own one is a proper ancestor's, whose record the
// ancestor itself writes byte for byte after it cloned the writer's line, and the log holds exactly
// one record of the writer right after records of those ancestors, in order, each a `case` header —
// those are the copies (a write is contiguous in the log). Any other marker of the ancestor the
// writer wrote stays foreign: the ancestor's order is then unknown (attribution `written`).
function inheritedHeaders(st, xt, idx, byPid, traceLog) {
  const out = { writes: new Set(), recs: new Set() };
  if (!st.writes) return out;
  // The child of `a` on `c`'s line of descent (c itself when a is its parent), or null when a is no
  // proper ancestor of c.
  const lineOf = (c, a) => {
    const seen = new Set();
    for (let x = c; x !== null && x !== undefined && !seen.has(x); x = (st.procs.get(x) || {}).parent) {
      seen.add(x);
      const p = st.procs.get(x);
      if (p && p.parent === a) return x;
    }
    return null;
  };
  // A copy is never a record of its writer's own, so once claimed it is no candidate for another
  // write's place either: a subshell's own header copied into its child's write sits right after its
  // parent's copy too. Claims are made until none is left to make, so the order the writes are read
  // in does not matter.
  const free = (r) => !out.recs.has(r);
  const todo = new Set(st.writes.keys());
  for (let more = true; more;) {
    more = false;
    for (const wi of todo) {
      const w = st.writes[wi];
      const k = w.fdpath === traceLog && w.texts ? w.marks.indexOf(w.pid) : -1;
      if (k <= 0) { todo.delete(wi); continue; }
      let ok = true;
      for (let i = 0; i < k && ok; i++) {
        const a = w.marks[i];
        const line = lineOf(w.pid, a);
        const cloneAt = line === null ? null : st.procs.get(line).cloneAt;
        ok = line !== null && st.writes.some((v) => v.pid === a && v.at > cloneAt && v.texts && v.texts.includes(w.texts[i]));
      }
      if (!ok) { todo.delete(wi); continue; }
      // The writer's record this write starts: the one unclaimed log record of the writer right after
      // unclaimed records of the copied headers' owners, in order, each a `case` header.
      const at = (byPid.get(w.pid) || []).filter((r) => {
        const j = idx.get(r);
        if (j < k || !free(r)) return false;
        for (let i = 0; i < k; i++) {
          const q = xt[j - k + i];
          if (q.pid !== w.marks[i] || q.words[0] !== 'case' || !free(q)) return false;
        }
        return true;
      });
      if (at.length !== 1) continue;
      const j = idx.get(at[0]);
      for (let i = 0; i < k; i++) { out.writes.add(`${wi}:${i}`); out.recs.add(xt[j - k + i]); }
      todo.delete(wi);
      more = true;
    }
  }
  return out;
}

// The records whose command field the log cannot vouch for (parseXtrace: 'cut', another process's write
// landed inside the field; 'long', one may have), rebuilt from the writes that carried them (split-marker
// row, 2026-10-20). A pid's own markers in its own log writes, in its write order, are its log records in
// log order (attribution `written`'s rule: every log write carrying its marker is its own, the counts
// agree, inherited `case` copies aside); a record's bytes are then its write's from its marker on, plus,
// when it is that write's last record, the marker-less writes on fd 247 that followed it (parseStrace
// `tail`) — what the pid wrote, whatever landed between in the log. The rebuilt field and words replace the
// log's (`repaired`). A record that cannot be rebuilt keeps its field unknown (judged); a cut one also
// lost its words, so its shell is treated as one whose trace stopped there (attribution `stopped`): what
// it runs from that write on — the cut record's own command included — is observed through execve, as
// for a PS4 that failed to expand. → [{ pid, at }] the stops (`at` null: where is unknown, the whole pid).
const MARK_AT = new RegExp(`^(?:${MARK.source})`);
function repairFields(st, xt, traceLog, idx, byPid) {
  const stops = [];
  const need = xt.filter((r) => r.field === 'cut' || r.field === 'long');
  if (!need.length) return stops;
  const own = new Map();
  if (traceLog !== null && st.writes) {
    const copies = inheritedHeaders(st, xt, idx, byPid, traceLog);
    const bad = new Set();
    st.writes.forEach((w, wi) => {
      if (w.fdpath !== traceLog) return;
      w.marks.forEach((m, mi) => {
        if (copies.writes.has(`${wi}:${mi}`)) return;
        if (w.pid !== m) bad.add(m);
        (own.get(m) || own.set(m, []).get(m)).push({ w, mi });
      });
    });
    for (const pid of own.keys()) {
      const recs = (byPid.get(pid) || []).filter((r) => !copies.recs.has(r));
      if (bad.has(pid) || recs.length !== own.get(pid).length) own.delete(pid);
      else own.set(pid, new Map(recs.map((r, k) => [r, own.get(pid)[k]])));
    }
  }
  for (const r of need) {
    const x = own.has(r.pid) ? own.get(r.pid).get(r) : null;
    const full = x ? x.w.texts[x.mi] + (x.mi === x.w.marks.length - 1 ? x.w.tail : '') : null;
    const m = full === null ? null : MARK_AT.exec(full);
    const body = m ? recordBody(full.slice(m[0].length)) : null;
    if (body && body.field !== 'cut' && (r.raw === undefined || full.startsWith(r.raw.slice(0, Math.min(r.raw.length, x.w.texts[x.mi].length))))) {
      r.cmd = body.cmd;
      r.field = body.field;
      r.words = xtraceWords(body.rest);
      r.repaired = true;
    } else if (r.field === 'cut') {
      r.words = [];
      stops.push({ pid: r.pid, at: x ? x.w.at : null });
    }
  }
  return stops;
}

// `traceLog`: the path the prelude's xtrace goes to (inner.js), or null — every bash image traces (the
// probe's hand-built traces, which hold no opens).
// `launchOrder`: whether launchPass reads the write order (compare runs both readings: see there).
function attribution(st, xt, stderr = null, traceLog = null, { launchOrder = true } = {}) {
  const idx = new Map(xt.map((r, i) => [r, i]));
  const byPid = new Map();
  for (const r of xt) (byPid.get(r.pid) || byPid.set(r.pid, []).get(r.pid)).push(r);
  // Records whose command field the log cannot vouch for, rebuilt from their writes first: every rule
  // below reads their words.
  const splitStops = repairFields(st, xt, traceLog, idx, byPid);
  const dec = new Map();
  const decoded = (r) => { let d = dec.get(r); if (!d) dec.set(r, (d = decode(r.words))); return d; };
  const calls = functionCalls(xt, st);
  const isBash = (img) => img === 'bash' || img === 'rbash';

  // Whether the image `pid` holds at `at` is a bash that traces its commands. Only one that loaded the
  // prelude does, and loading it opens the trace log for writing (`exec 247>>"$ORACLE_XT"`) in that
  // image, before it runs anything: so the test is that open, seen in the trace, never a model of when
  // bash reads BASH_ENV. A bash whose argv[0] is `sh` (`exec -a sh bash`, a `sh` link to bash) or that
  // starts in posix or privileged mode (`--posix`, `-o posix`, POSIXLY_CORRECT in its environment, `-p`)
  // reads no BASH_ENV; a string can also unset BASH_ENV or point ORACLE_XT elsewhere. Such a shell
  // prints no record, so — like dash — what it runs is observed through execve (compare), and its
  // forks have no launch record to find (launchPass: `untraced-shell`). A fork image is its exec'd ancestor's
  // (imageAt). Residual: a string that opens the trace log itself, in a shell that does not trace,
  // reads as traced.
  const logOpens = new Map();
  if (traceLog !== null) {
    for (const o of st.opens) {
      if (o.ok && o.write && o.fdpath === traceLog) (logOpens.get(o.pid) || logOpens.set(o.pid, []).get(o.pid)).push(o.at);
    }
  }
  const opened = (pid, e, before) => {
    const p = st.procs.get(pid);
    const next = p.execs.find((x) => x.ok && x.at > e.at);
    const until = Math.min(next ? next.at : Infinity, before);
    return (logOpens.get(pid) || []).some((a) => a > e.at && a < until);
  };
  // A bash image whose PS4 failed to expand (parseStrace `rawPs4`) traces nothing from that write on:
  // its records carry no marker, so what it runs after it is observed through execve, as an untraced
  // shell's is. Walked as imageAt walks: a fork image's write counts up to the fork, and an exec'd bash
  // loads the prelude afresh (PS4 expansion failure row, 2026-10-20). Only a write bash's trace could have
  // made: on fd 247 wherever it now leads (`{ …; } 247>/dev/null`, `exec 247>…`), to the trace log, or
  // anywhere once the string named BASH_XTRACEFD (that record traced before the failure, or it went out on
  // 247). The same text the string prints elsewhere (`printf '+\001${BASHPID}'` to stdout) stops nothing.
  const xtMoved = (xt || []).some((r) => r.words.some((x) => x.includes('BASH_XTRACEFD')));
  const rawBy = new Map();
  for (const w of st.rawPs4 || []) {
    if (traceLog !== null && w.fd !== 247 && w.fdpath !== traceLog && !xtMoved) continue;
    (rawBy.get(w.pid) || rawBy.set(w.pid, []).get(w.pid)).push(w.at);
  }
  // A record whose words were lost to another process's write and could not be rebuilt stops its
  // shell's trace the same way, from its write (repairFields); where that write is unknown, every image
  // of the pid.
  const splitAll = new Set();
  for (const x of splitStops) {
    if (x.at === null) splitAll.add(x.pid);
    else (rawBy.get(x.pid) || rawBy.set(x.pid, []).get(x.pid)).push(x.at);
  }
  const stopped = (pid, at) => {
    for (let g = 0; g < 4096; g++) {
      if (splitAll.has(pid)) return true;
      const p = st.procs.get(pid);
      let e = null;
      if (p) for (const x of p.execs) if (x.ok && x.at < at) e = x;
      const from = e ? e.at : -Infinity;
      if ((rawBy.get(pid) || []).some((w) => w > from && w < at)) return true;
      if (e || !p || p.parent === null) return false;
      at = p.cloneAt;
      pid = p.parent;
    }
    return false;
  };
  const traces = (pid, at) => {
    const o = imageAt(st, pid, at);
    if (!isBash(o.image)) return false;
    if (stopped(pid, at)) return false;
    return traceLog === null || !o.exec || opened(o.pid, o.exec, o.at);
  };
  // How many bash images traced nothing (compare: like dash's, their builtins are invisible).
  // A shell whose trace stopped counts too: its later builtins are invisible.
  let untracedShells = new Set([...rawBy.keys(), ...splitAll]).size;
  if (traceLog !== null) {
    for (const [pid, p] of st.procs) {
      for (const e of p.execs) if (e.ok && isBash(baseName(e.path)) && !opened(pid, e, Infinity)) untracedShells++;
    }
  }
  // The write-order channel (fd-247 write-order row, 2026-10-15). bash writes each xtrace record with
  // write(2) as it prints it — flushed at the record's end, so a record starts a write (one over 4 KiB
  // is several) and a write holds one record, except that bash 5.2.21 leaves a `case` header unflushed:
  // it rides the next record's write, in order, and a child forked before that write inherits it and
  // writes its parent's marker (checked in real bash, evidence
  // reports/2026-10-15-shell-oracle-fd247-write-order-evidence/premise) — such a copy is no record of
  // the parent's and is left out of its order (inheritedHeaders) — and strace sees each write in
  // the writer's own syscall order, beside its clones and execs. So a record is placed against them:
  // what a shell had written before it forked or exec'd. A pid's order is known only when it holds
  // up: every write carrying one of its markers came from the pid itself, and the writes that reached
  // the log carry exactly as many of its markers as the log holds records of it; then its k-th marker
  // in the log is its k-th record. Otherwise (a write strace missed, a record split by another's
  // chunk, a string writing markers into the log, an unread write) the pid's order is unknown and
  // every rule falls back to record order alone. A marker a bash image of the pid wrote anywhere
  // else (`{ …; } 247>/dev/null`, a closed fd 247, a trace bash moved to stderr) is a record that
  // never reached the log: it holds its place in the order, as no record (null).
  // An inherited `case` header is no record of the writer's ancestor (case-header row, 2026-10-15): a
  // child forked inside a `case` clause before its parent's next write inherits the unflushed header
  // and writes it, with the parent's marker, at the head of its own first write; the parent writes
  // the header again with its next record. Such a copy — a log write whose leading markers are each
  // a `case` header of a proper ancestor of the writer, byte for byte one that ancestor itself writes
  // after it cloned the writer's line, followed only by the writer's own records — is dropped from
  // that ancestor's order and from the records aligned to it, so the ancestor's order is known
  // again. Placed in the log only by its own write: the copied headers are the records right before
  // the writer's record that write starts, and exactly one record of the writer may sit there, or
  // nothing is dropped (the order stays unknown). Only the alignment drops them: the log keeps every
  // record, so the record-order rules read what they read before.
  // written: pid → [{ at, r }] in write order, r the record or null.
  const written = new Map();
  if (traceLog !== null && st.writes) {
    const marks = new Map();
    const copies = inheritedHeaders(st, xt, idx, byPid, traceLog);
    st.writes.forEach((w, wi) => {
      w.marks.forEach((m, mi) => {
        if (copies.writes.has(`${wi}:${mi}`)) return;
        (marks.get(m) || marks.set(m, []).get(m)).push({ at: w.at, writer: w.pid, log: w.fdpath === traceLog });
      });
    });
    for (const [pid, list] of marks) {
      const recs = (byPid.get(pid) || []).filter((r) => !copies.recs.has(r));
      if (list.some((x) => x.log && x.writer !== pid) || list.filter((x) => x.log).length !== recs.length) continue;
      let k = 0;
      const o = [];
      for (const x of list) {
        if (x.log) o.push({ at: x.at, r: recs[k++] });
        else if (x.writer === pid && isBash(imageAt(st, pid, x.at).image)) o.push({ at: x.at, r: null });
      }
      written.set(pid, o);
    }
  }
  // The last record `pid` wrote before strace position `at`: { at, r } (r null: one that never reached
  // the log), null when it wrote none before then, undefined when its order is unknown.
  const writtenBefore = (pid, at) => {
    const o = written.get(pid);
    if (!o) return undefined;
    let last = null;
    for (const x of o) { if (x.at < at) last = x; else break; }
    return last;
  };
  // A shell that may have set PS4 is a trace gap (launchPass `ps4Kids`, PS4 trace-gap row, 2026-10-15),
  // in both readings: its children, and its fork images' children, take none of its records. The
  // exec walk keeps the channel: an exec's record is written after any PS4 expansion it causes.
  const { launch, unresolved } = launchPass(st, xt, stderr, idx, byPid, calls, decoded, traces, launchOrder ? writtenBefore : () => undefined);

  // An exec a bash image made of itself (the last command of a -c string runs in place, no fork): the
  // record that image traced for it — the same pid's record whose command (decode's run) spells the
  // exec's argv word for word — or null; undefined when the exec was not in place. Only a record an
  // exec'd image printed ($$ = its pid): what the pid's fork printed launched its FIRST exec
  // (launchPass), never a later in-place one. The k-th in-place exec of an argv in this pid is the k-th
  // such record of it: images run one after another. A function call execs nothing.
  // Matched by what the record RUNS, not by decode's key (the exec's argv), on purpose: an `exec -a
  // NAME bash -c …` or an external wrapper head (`timeout 5 bash -c …`) then has no in-place record.
  // Keyed, the shell it starts reads as launched by the string, and shellRuntime reads that shell's
  // name from argv[0] — `dash -c "$(cat f)"; exec -a dash bash -c 'git --version'` read the literal
  // bash as the runtime dash carrier and hid git (Codex pre-steer pass 1, 2026-10-14).
  const spells = (rc, argv) => !!rc && rc.words.length === argv.length
    && rc.words.every((w, i) => (i === 0 ? baseName(w) === baseName(argv[0]) : w === argv[i]));
  // The pid's execs, walked in order, each tied to a record after the last record an earlier exec of
  // the pid was tied to (failed-exec row, 2026-10-14). An `exec` a bash image survived (execfail: the
  // execve failed, the shell runs on) used up its own record — its next `exec` record whose argv key
  // spells the execve's argv (`exec -a NAME` included) — so that record launched nothing. Before,
  // `exec /missing/env bash; f; exec /usr/bin/env bash <<<…` took the failed record, whose key spells
  // the later exec too, as that run's launch: the image was cut there, and a runtime function's git
  // read as the string's. A wrapper a bash image exec'd in place (`exec env bash <<…`) was launched
  // by the next record whose argv KEY spells the exec (a wrapper-headed record runs nothing decode
  // names, so the in-place finder has none): an exec'd image's, never a call or one that launched a
  // fork. The image cut reads it (wrapperRecord).
  // A failed exec's record is never an in-place record either (failedExec): `exec /missing/bash; f;
  // exec /usr/bin/bash <<<…` spells the later exec by what it runs, and cut the image early alike.
  // Where the pid's write order is known (`written`), each of these three ties first asks the channel:
  // bash writes an `exec`'s record and then execs, so the exec's record is the image's LAST record
  // written before the execve (fd-247 write-order row, 2026-10-15). When that record fits the tie's
  // rule it is the tie; an earlier one that fits by argv never is — an `exec` whose PATH lookup found
  // nothing (`exec env bash` under execfail, `exec bash`) makes no execve, so before the channel its
  // record spelled the later successful run and was taken as that run's (the image cut early: a
  // runtime function's git read as the string's). When the last record does not fit (none since the
  // image opened, one that never reached the log, another argv), or the order is unknown, the
  // record-order rule below answers as before.
  const launching = new Set(launch.values());
  const failedExec = new Set();
  const inPlace = new Map();
  const wrapperRecord = new Map();
  // The ties origin reads (inPlaceLaunch), kept only where they are sure (in-place row, close review
  // round 1, 2026-10-18): where the pid's write order is known, the exec's record is the image's last
  // record written before the execve, so only that one; where it is unknown, never a record that
  // launched a fork. The record-order fallback is good enough to cut an image but not to lend a
  // file's origin: `. ./lib.sh; { exec bash -c 'git --version'; } 247>/dev/null`, with lib.sh's own
  // forking `bash -c 'git --version'`, tied the literal exec to the file's record and hid git.
  const launchOf = new Map();
  for (const [pid, p] of st.procs) {
    const recs = byPid.get(pid) || [];
    let seen = new Map();
    let prev = null;
    let after = -1;
    for (const e of p.execs) {
      // The record this image wrote last before the exec, when the order is known (else null).
      const wb = prev ? writtenBefore(pid, e.at) : undefined;
      const lastRec = wb && wb.r && wb.at > prev.at ? wb.r : null;
      const pick = (fits, fallback) => (lastRec && fits(lastRec) ? lastRec : fallback());
      const sure = (x) => !!x && (wb !== undefined ? x === lastRec : !launching.has(x));
      if (!e.ok) {
        const key = prev && isBash(baseName(prev.path)) ? argvKey(e.argv) : null;
        const fits = (x) => idx.get(x) > after && execImage(x) && !calls.has(x) && decoded(x).exec && decoded(x).key === key;
        const r = key && pick(fits, () => recs.find(fits));
        if (r) { failedExec.add(r); after = idx.get(r); }
        continue;
      }
      const j = prev;
      prev = e;
      if (!j || !isBash(baseName(j.path))) { inPlace.set(e, undefined); continue; }
      const key = argvKey(e.argv);
      if (EXT_WRAPPERS.has(baseName(e.path))) {
        const fits = (x) => idx.get(x) > after && execImage(x) && !calls.has(x) && !launching.has(x) && decoded(x).key === key;
        const w = key && pick(fits, () => recs.find(fits));
        if (w) { wrapperRecord.set(e, w); after = idx.get(w); }
        if (sure(w)) launchOf.set(e, w);
      }
      const k = seen.get(key) || 0;
      seen.set(key, k + 1);
      const fits = (x) => execImage(x) && !calls.has(x) && !failedExec.has(x) && spells(decoded(x).run, e.argv);
      const r = pick(fits, () => recs.filter(fits)[k] || null);
      if (r) after = Math.max(after, idx.get(r));
      inPlace.set(e, r);
      if (sure(r)) launchOf.set(e, r);
    }
  }
  const inPlaceRecord = (pid, e) => {
    if (inPlace.has(e)) return inPlace.get(e);
    // An exec this table never saw (a probe's hand-built one): read it against the pid's execs.
    const p = st.procs.get(pid);
    const x = p && p.execs.find((y) => y.ok && y.at === e.at);
    return x ? inPlace.get(x) : undefined;
  };
  // The record a bash image of `pid` traced for exec'ing `e` in place: its in-place record, or for a
  // wrapper a bash image exec'd (`exec env bash …`) the record whose argv key spells it (wrapperRecord),
  // each only where the tie is sure (launchOf); null otherwise, and for the pid's first exec (its launch
  // record is launchedBy's). Origin reads it the way it reads a fork's launch record.
  const inPlaceLaunch = (pid, e) => launchOf.get(e) || null;

  // The shell image that printed each record, and the image each was forked from. A process's image
  // changes when it execs: a child forked from bash at its first exec (its own launch record of that
  // exec — a pipeline stage that runs `bash -c …` in place — ends the fork image; with no record of
  // its own, the parent traced the launch and every record is the new image's), and a bash image at
  // an exec of itself in place (the record the old image traced for it ends it). A fork image holds
  // the functions and eval windows of the image it was forked from; an exec'd image starts afresh.
  const cuts = new Map();
  const forked = new Map();
  for (const [pid, p] of st.procs) {
    const list = [];
    const oks = p.execs.filter((x) => x.ok);
    const fromBash = p.parent !== null && isBash(imageAt(st, p.parent, p.cloneAt).image);
    let fork = fromBash;
    let own = null;
    if (fromBash && oks.length) {
      const first = oks[0];
      // Where its fork image ended: after its last fork-image record of that exec's argv (the launch
      // rule's record, or a call record of the same argv the recursion rule read as a call). A
      // different question from who launched it, so a call counts here: a function that unset
      // itself (`exec(){ unset -f exec; …; exec bash …; }`) execs for real while functionCalls reads
      // its record as a recursive call, and without this cut the exec'd shell inherits the fork
      // image's runtime function definitions — a literal `git` was excused (Codex pre-steer pass 1).
      const key = argvKey(first.argv);
      for (const r of byPid.get(pid) || []) if (key && forkImage(r) && decoded(r).key === key) own = r;
      if (own) list.push({ i: idx.get(own), at: first.at });
      else if (SHELLISH.has(baseName(first.path)) || EXT_WRAPPERS.has(baseName(first.path))) fork = false;
    }
    // A shell a wrapper exec'd in place (`… | env bash`, `exec nice bash <<…`) opens an image of its
    // own, after the record that launched the wrapper run: the fork's own record of its first exec, or
    // — when a bash image exec'd the run's first wrapper in place, which ends that image (a cut too) —
    // the record whose argv KEY spells that exec (wrapperRecord: never a call, a failed exec's, or one
    // that launched a fork); or, for a fork whose first exec is the run and that has no record of it,
    // every record of the pid (-1: its parent — a bash, or a wrapper that forked it — launched the
    // run). Keyed, like the fork cut: it answers where an image ended, not who launched it. The wrapper
    // prints nothing, so every record after that one is the shell's. Without the cut the image read as
    // the wrapper's, not the shell's: a stdin bash behind `env` read its own function bodies (`main`)
    // as a file and hid a literal git. A run whose launching record is unknown (no such record, a dash
    // before it) gets no cut.
    let run = null;
    for (let j = 0; j < oks.length; j++) {
      const e = oks[j];
      const b = baseName(e.path);
      const prev = j > 0 ? baseName(oks[j - 1].path) : null;
      if (SHELLISH.has(b)) {
        const r = inPlaceRecord(pid, e);
        if (r) list.push({ i: idx.get(r), at: e.at });
        else if (run) {
          if (run.start) list.push({ i: run.i, at: run.start.at });
          list.push({ i: run.i, at: e.at });
        }
      }
      if (!EXT_WRAPPERS.has(b)) run = null;
      else if (j === 0) run = { i: own ? idx.get(own) : -1, start: null };
      else if (!EXT_WRAPPERS.has(prev)) {
        const r = isBash(prev) ? wrapperRecord.get(e) : null;
        run = r ? { i: idx.get(r), start: e } : null;
      }
    }
    list.sort((x, y) => x.i - y.i);
    cuts.set(pid, list);
    forked.set(pid, fork);
  }
  const of = new Map();
  for (const [pid, recs] of byPid) {
    const list = cuts.get(pid) || [];
    let n = 0;
    for (const r of recs) {
      const i = idx.get(r);
      while (n < list.length && list[n].i < i) n++;
      of.set(r, `${pid}:${n}`);
    }
  }
  const pidOf = (key) => Number(key.slice(0, key.indexOf(':')));
  const nOf = (key) => Number(key.slice(key.indexOf(':') + 1));
  const parent = (key) => {
    const pid = pidOf(key);
    if (nOf(key) !== 0 || !forked.get(pid)) return null;
    const p = st.procs.get(pid);
    return `${p.parent}:${(cuts.get(p.parent) || []).filter((c) => c.at < p.cloneAt).length}`;
  };
  const execOf = (e) => (e ? { image: baseName(e.path), argv: e.argv } : { image: '?', argv: [] });
  const end = (key) => { const c = cuts.get(pidOf(key)) || []; return nOf(key) < c.length ? c[nOf(key)].at : null; };
  const images = {
    of,
    pid: pidOf,
    n: nOf,
    parent,
    // The strace position of the exec that ended image `key` (its pid's next cut), or null.
    end,
    // The key of the image `pid` held at strace position `at` (a write that reached no log record).
    at: (pid, at) => `${pid}:${(cuts.get(pid) || []).filter((c) => c.at < at).length}`,
    // The exec'd image (basename, argv) an image key runs: the exec that opened it, or for a
    // fork image the image it was forked from.
    image: (key) => {
      for (let k = key, g = 0; k && g < 4096; g++) {
        const pid = pidOf(k);
        const p = st.procs.get(pid);
        if (!p) return execOf(null);
        const n = nOf(k);
        if (n > 0) return execOf(p.execs.find((x) => x.ok && x.at === cuts.get(pid)[n - 1].at));
        if (!forked.get(pid)) return execOf(p.execs.find((x) => x.ok));
        k = parent(k);
      }
      return execOf(null);
    },
  };

  // The time a record is judged at: the exec that ended the image which printed it — a fork image's
  // first exec too (a subshell whose only exec is a sourced `exec bash …`) — or, in its pid's last
  // image, the first exec of a program that is no shell AFTER the exec that opened that image
  // (Infinity: none). A record is judged against the images held BEFORE that, never a later one.
  // Never an exec before the image opened: a coproc's `env` execs `bash -c true` in place, and that
  // bash's `true`, judged at env's exec, read as said before the pid's own record spoke — the
  // string's (`miss-builtin:true` for a sourced `coproc env bash -c true`).
  const recordTime = (r) => {
    const key = of.get(r);
    const e = end(key);
    if (e !== null) return e;
    const n = nOf(key);
    const start = n > 0 ? cuts.get(r.pid)[n - 1].at : -Infinity;
    const p = st.procs.get(r.pid);
    const x = p && p.execs.find((y) => y.ok && y.at > start && !SHELLISH.has(baseName(y.path)));
    return x ? x.at : Infinity;
  };

  // The ties the observation compare is judging consulted and could not make — launchedBy's (origin's
  // walk) and launchRecordOf's (a shell's runtime test, compare's function lookup): `collect` starts a
  // fresh list, `receiptsOf` hands it over and stops collecting.
  let receipts = null;
  const collect = () => { receipts = []; };
  const receiptsOf = () => { const r = receipts || []; receipts = null; return r; };
  // The record a bash parent traced for the fork that became `pid`, or null. A tie it could not make
  // is a receipt for the observation being judged: no record (launchPass's why), or the pid's own
  // record not speaking yet at that time (`own-before-exec`: launchHolds).
  const launchedBy = (pid, at = null) => {
    const p = st.procs.get(pid);
    const fromBash = !!p && p.parent !== null && isBash(imageAt(st, p.parent, p.cloneAt).image);
    const r = fromBash ? launch.get(pid) || null : null;
    if (r && launchHolds(st, pid, r, at)) return r;
    if (receipts && fromBash) {
      if (r) receipts.push({ pid, why: 'own-before-exec' });
      else if (unresolved.has(pid)) receipts.push({ pid, ...unresolved.get(pid) });
    }
    return null;
  };
  // For an exec `e` in a run of wrappers a bash image of `pid` exec'd in place — a shell that ends the
  // run (`exec env bash -c …`, `exec nice env bash -c …`) or a wrapper of the run itself (`exec
  // timeout 5 bash -c …`, whose `timeout` forks the shell) — the run's first wrapper exec; else null.
  // A run that opens the pid (a fork's `env bash`) is not one: the fork's record launched it.
  const runStart = (pid, e) => {
    const p = st.procs.get(pid);
    const oks = p ? p.execs.filter((x) => x.ok) : [];
    const i = oks.indexOf(e);
    if (i <= 0) return null;
    const wrapper = EXT_WRAPPERS.has(baseName(e.path));
    if (!wrapper && !(SHELLISH.has(baseName(e.path)) && EXT_WRAPPERS.has(baseName(oks[i - 1].path)))) return null;
    let j = wrapper ? i : i - 1;
    while (j > 0 && EXT_WRAPPERS.has(baseName(oks[j - 1].path))) j--;
    return j > 0 && isBash(baseName(oks[j - 1].path)) ? oks[j] : null;
  };
  // The record that launched the image `pid` exec'd at `at` (default: its first): through wrapper
  // processes up to a bash parent, or to the bash image it replaced. null when no record of the
  // string launched it — the Bash call's own shell, a stand-in's, a program's.
  const launchRecordOf = (pid, at = null) => {
    let cur = pid;
    let e = null;
    for (let g = 0; g < 64; g++) {
      const p = st.procs.get(cur);
      if (!p) return null;
      const oks = p.execs.filter((x) => x.ok);
      e = at === null ? oks[0] : oks.find((x) => x.at === at) || null;
      if (e) {
        // A shell a wrapper run exec'd in place (`exec env bash -c …`, `exec nice env bash -c …`) has no
        // in-place record of its own: the exec before it is a wrapper, not bash. When a bash image of
        // this pid exec'd the run's first wrapper, that wrapper's record launched the shell, read only
        // where the tie is sure (inPlaceLaunch), never the image cut's raw wrapperRecord: an unsure tie
        // is unknown, named `in-place`. Before, the walk went to the parent, null for the top pid, and
        // `exec env bash -c "$(cat f)"` read its runtime body as the string's (a false `miss-exec:git`,
        // exec-env-runtime row, 2026-10-18). A run that opens the pid (a fork's `env bash`) was
        // launched by the fork's record: the walk below, unchanged.
        // So does a wrapper of such a run that FORKED the shell (`exec timeout 5 bash -c …`, `exec nice
        // timeout 5 bash -c …`, and `timeout 5 bash -c …` as the string's last command, which bash execs
        // in place): the walk from the forked shell reaches the wrapper's exec here. Before, a wrapper
        // straight after bash read as an in-place exec with no record (a wrapper-headed record runs
        // nothing decode names), one after another wrapper as no tie at all and the walk ended at the
        // top pid, so the shell had no launch record and `exec timeout 5 bash -c "$(cat f)"` read the
        // file's git as the string's (exec-timeout row, 2026-10-21). Asked before inPlaceRecord, whose
        // null for a wrapper straight after bash would end the walk there.
        const s = runStart(cur, e);
        if (s) {
          const w = inPlaceLaunch(cur, s);
          if (!w && receipts) receipts.push({ pid: cur, why: 'in-place', argv: s.argv.slice(0, 4) });
          return w;
        }
        const r = inPlaceRecord(cur, e);
        if (r === null && receipts) receipts.push({ pid: cur, why: 'in-place', argv: e.argv.slice(0, 4) });
        if (r !== undefined) return r;
      }
      if (p.parent === null) return null;
      const pi = imageAt(st, p.parent, p.cloneAt).image;
      if (isBash(pi)) return launch.get(cur) || null;
      if (!EXT_WRAPPERS.has(pi)) return null;
      const pp = st.procs.get(p.parent);
      const w = pp ? pp.execs.filter((x) => x.ok && x.at < p.cloneAt) : [];
      at = w.length ? w[w.length - 1].at : null;
      cur = p.parent;
    }
    return null;
  };
  // A finding's `unresolved` diagnostics: the receipts of the ties its observation consulted and could
  // not make, each once. A finding that met one was judged because a tie is unknown, not because the
  // string's text is known to have launched it. At most 8, then one `truncated` entry counting the rest.
  const unresolvedOn = (consulted = []) => {
    const out = [];
    const seen = new Set();
    for (const x of consulted) {
      const k = JSON.stringify(x);
      if (!seen.has(k)) { seen.add(k); out.push(x); }
    }
    return out.length > 8 ? [...out.slice(0, 8), { why: 'truncated', more: out.length - 8 }] : out;
  };
  const table = { st, xt, idx, traceLog, decoded, calls, launch, unresolved, inPlaceRecord, inPlaceLaunch, images, recordTime, launchedBy, launchRecordOf, unresolvedOn, collect, receiptsOf, traces, untracedShells, written };
  TABLES.set(launch, table);
  return table;
}

// The launch map alone (the probe's view of the table).
function launchSources(st, xt, stderr = null) {
  return attribution(st, xt, stderr).launch;
}

// --- text the string got at runtime ---
// A word the extractor could not know: a variable, a `$( )` / backtick result (it hands one over
// as empty text).
const runtimeWord = (w) => w === '' || /[$`]/.test(w);
// A -c body is runtime only when the extractor ALSO lists its word unknown (`unknown`: a
// substitution, or a `$` that expands as the string runs): a single-quoted `'g\it --version # $'`
// holds a `$` and is literal, and reading it as runtime judged out the git its body runs, in every
// form that has a launch record (body-runtime row, 2026-10-20). Never the other way: a body the
// dequoted `$` calls literal stays literal even where the extractor stripped a substitution out of
// it (`"{git,--version} $(true)"` reads `{git,--version} `): a runtime body excuses its commands
// whole, so that body's literal git would hide (close review rounds 1-2).
const unknownAt = (k, i) => (k.unknown || []).includes(i);
// An operand that can expand to nothing (`bash $G`, G unset), leaving the shell on stdin.
const mayVanish = (w) => w === '' || /^\$(?:\{[A-Za-z_]\w*\}|[A-Za-z_]\w*)$/.test(w);
const headOf = (words) => {
  let i = 0;
  while (i < words.length && BUILTIN_WRAPPERS.has(words[i])) i++;
  return i < words.length ? i : -1;
};
// Producers whose output is their own literal words (a heredoc reaches `cat` with no operand).
const ECHOES = new Set(['echo', 'printf']);
// Whether a tokenizer word expands when the shell holding it runs it: a `$( )` / backtick, a
// parameter (`$X`, `${X}`) outside or inside double quotes. Quote removal is already done, so a
// single-quoted `'… $(x) …'`, an escaped `\$X` or an ANSI-C `$'\x24X'` is literal.
const tokenExpands = (t) => (t.subs && t.subs.length > 0) || t.expBare || t.expDouble;
// Every pipeline stage a `|` / `|&` ends, in the string and in every text it nests (a quoted
// word's content, a `$( )` / `<( )` body, a heredoc), as its word tokens less redirect targets,
// with `taint` set when a shell expands the text holding it before reading it (`bash -c "… $X …"`).
function pipeStages(c, tokenize) {
  const out = [];
  if (!tokenize) return out;
  const todo = [[String(c), false]];
  const seen = new Set();
  while (todo.length) {
    const [s, taint] = todo.pop();
    if (seen.has(`${taint}\0${s}`)) continue;
    seen.add(`${taint}\0${s}`);
    let toks;
    try { toks = tokenize(s).tokens || []; } catch { continue; }
    let stage = [];
    for (let i = 0; i < toks.length; i++) {
      const t = toks[i];
      if (t.kind === 'word') {
        if (!(i > 0 && toks[i - 1].kind === 'op' && !toks[i - 1].dup)) stage.push(t);
        if (t.text && t.quoted !== 'none') todo.push([t.text, taint || tokenExpands(t)]);
        for (const b of t.subs || []) todo.push([b, taint]);
        if (t.procsub) todo.push([t.procsub, taint]);
      } else if (t.kind === 'heredoc') {
        todo.push([t.text, taint || !t.quoted]);
      } else if (t.kind === 'sep') {
        if (t.text === '|' || t.text === '|&') out.push({ words: stage, taint });
        stage = [];
      }
    }
  }
  return out;
}
// A -c shell's identity for matching a traced shell to the extractor's: its name and options.
const shellKey = (argv) => {
  const body = shellBody(argv);
  const i = body === null ? argv.length : argv.lastIndexOf(body);
  return [baseName(argv[0]), ...argv.slice(1, i)].join(' ');
};
// xargs' replace string (-I R, -IR, -i, -iR, --replace[=R]), or null — read the way GNU
// xargs' getopt_long reads its options: a short cluster ends at an option that takes an
// argument (attached, or the next word: `-n 1 -I{}`, `-0n1`), -e / -i / -l take theirs
// attached only, and the long options that require one may take the next word.
const XARGS_ARG = new Set(['a', 'd', 'E', 'I', 'L', 'n', 'P', 's']);
const XARGS_OPT = new Set(['e', 'i', 'l']);
const XARGS_LONG_ARG = new Set(['--arg-file', '--delimiter', '--max-args', '--max-procs', '--max-chars', '--process-slot-var']);
const xargsReplace = (words) => {
  for (let i = 1; i < words.length; i++) {
    const a = words[i];
    if (a === '--' || a === '-' || !a.startsWith('-')) return null;
    if (a === '--replace') return '{}';
    if (a.startsWith('--replace=')) return a.slice(10);
    if (a.startsWith('--')) { if (XARGS_LONG_ARG.has(a)) i++; continue; }
    for (let j = 1; j < a.length; j++) {
      const ch = a[j];
      if (ch === 'I') return a.slice(j + 1) || (words[i + 1] ?? null);
      // -i takes its (deprecated, optional) replace string attached: `-iR` replaces R.
      if (ch === 'i') return a.slice(j + 1) || '{}';
      if (XARGS_ARG.has(ch)) { if (j === a.length - 1) i++; break; }
      if (XARGS_OPT.has(ch)) break;
    }
  }
  return null;
};

// Function names a piece of shell text defines (`f() {`, `function f`), read with the
// extractor's own tokenizer so a definition inside quotes is data, not a definition.
function functionDefs(text, tokenize) {
  const out = new Set();
  if (!tokenize) return out;
  let toks;
  try { toks = tokenize(String(text)).tokens || []; } catch { return out; }
  for (let i = 0; i < toks.length; i++) {
    const t = toks[i];
    if (t.kind !== 'word' || t.quoted !== 'none') continue;
    if (toks[i + 1] && toks[i + 1].kind === 'sep' && toks[i + 1].text === '(' && toks[i + 2] && toks[i + 2].text === ')') out.add(t.text);
    else if (t.text === 'function' && toks[i + 1] && toks[i + 1].kind === 'word' && toks[i + 1].quoted === 'none') out.add(toks[i + 1].text.replace(/\(\)$/, ''));
  }
  return out;
}

// Whether a traced eval operand or a traced shell is running text the string got at runtime, from
// the record that ran the eval or launched the shell, and the extractor's view of every carrier of
// shell text in the string (each `eval`, each `-c` shell, each stdin-fed shell). Runtime only on
// POSITIVE evidence, per carrier kind:
//   eval    the eval record's own command field ($BASH_COMMAND, its text before expansion) has an
//           operand that expands and whose dequoted text holds a `$` or is empty, in no trap action and
//           no shell image whose fields may be forged; and the traced operand equals no literal eval
//           operand the extractor saw, nor one it resolved (per-shell carrier row, 2026-10-20);
//   -c      the shell was launched by a record of the string (never the harness's own shell, a
//           stand-in's, or a program's) whose own command field aligns with its words and gives the
//           body word a token that expands and whose dequoted text holds `$` or is empty (or one
//           xargs wrote its replace string into), on the same terms; and its body equals no literal
//           body of a same-key shell the extractor saw, nor one it resolved (fieldBodyRuntime);
//   stdin   every stdin-fed shell of that name the extractor saw is fed by a program (sed, jq,
//           grep, a function — data, not its own words), by an echo / printf a word of which
//           expands as it runs (`echo "$X"`, never a single-quoted `'… $(x) …'`), or by a heredoc
//           it flagged opaque (key-level: per-shell carrier residual, a literal stdin shell the
//           extractor did not read, beside a runtime one of the same name, still borrows its verdict).
// No launching record, or no field on it (a trace from before the field) → judged.
function runtimeContext(ex, c = '', tokenize = null) {
  const cmds = (ex && ex.commands) || [];
  const opaque = (ex && ex.opaque) || [];
  const evals = [];
  const bodies = [];
  const stdins = [];
  let stages = null;
  const via = (k) => k.via || [];
  const expandedEval = cmds.some((k) => via(k)[0] === 'eval' && via(k)[1] === 'expanded');
  const xargsCmds = cmds.filter((k) => { const w = k.words || []; const h = headOf(w); return h >= 0 && baseName(w[h]) === 'xargs'; });
  for (const k of cmds) {
    const w = k.words || [];
    const h = headOf(w);
    if (h < 0) continue;
    const name = baseName(w[h]);
    const rest = w.slice(h);
    if (name === 'eval') {
      const text = rest.slice(1).join(' ');
      // `A=git; eval "$A --version"` → git --version via [eval, $A]; `X=1; eval "echo $X"` → via [eval, expanded].
      const resolved = text !== '' && cmds.some((x) => via(x)[0] === 'eval' && typeof via(x)[1] === 'string'
        && via(x)[1].startsWith('$') && text.includes(via(x)[1]))
        || (text !== '' && expandedEval && !opaque.some((o) => o.text === text));
      evals.push({ text, rt: rest.slice(1).some(runtimeWord) && !resolved });
    } else if (SHELLISH.has(name)) {
      const mode = shellMode(rest);
      if (mode === 'body') {
        const body = shellBody(rest) ?? '';
        // `B="git status"; bash -c "$B"` → git status via [bash -c, $B].
        const resolved = cmds.some((x) => /^\S+ -c$/.test(via(x)[0] || '') && typeof via(x)[1] === 'string'
          && via(x)[1].startsWith('$') && body.includes(via(x)[1]));
        // `xargs -I{} sh -c '… {} …'`: xargs writes its input into the body.
        const xr = via(k).includes('xargs') && xargsCmds.some((x) => { const r = xargsReplace(x.words || []); return r && body.includes(r); });
        const bi = shellBodyAt(rest);
        // `was`: the dequoted-`$` reading alone, whose text still rescues a spelled name (spells).
        const was = (runtimeWord(body) && !resolved) || xr;
        bodies.push({ key: shellKey(rest), text: body, rt: (bi >= 0 && runtimeWord(body) && unknownAt(k, h + bi) && !resolved) || xr, was });
      } else if (mode === 'stdin' || (mode === 'script' && rest.slice(1).filter((a) => !/^-/.test(a)).every(mayVanish))) {
        // The producer is the stage before this one: the nearest sibling scope below it. The
        // extractor's scope counter is one sequence, so a `$( )` in that stage takes a number
        // between the two (`echo $(cat f) | bash`: echo 0.1, cat 0.1.2, bash 0.3).
        const sc = String(k.scope || '');
        const m = /^(.*)\.(\d+)$/.exec(sc);
        let prodSeq = 0;
        for (const x of m ? cmds : []) {
          const n = /^(.*)\.(\d+)$/.exec(String(x.scope || ''));
          if (n && n[1] === m[1] && Number(n[2]) < Number(m[2]) && Number(n[2]) > prodSeq) prodSeq = Number(n[2]);
        }
        const prods = prodSeq ? cmds.filter((x) => String(x.scope || '') === `${m[1]}.${prodSeq}`) : [];
        // An echo's operands are runtime when a word expands as the producer runs it, read from
        // the tokenizer's words for that stage — never from `$` in the dequoted text, which a
        // single-quoted literal holds too (`echo 'git x; true "$(cat f)"' | bash` is literal).
        // Every stage in the text whose words are these words must be literal; none found → the
        // dequoted text's `$` / backtick decides, as it did before the tokenizer was read.
        const echoRt = (pw, ph) => {
          const at = (stages || (stages = pipeStages(c, tokenize)))
            .filter((g) => g.words.length >= pw.length && g.words.slice(-pw.length).every((t, j) => t.text === pw[j]));
          if (!at.length) return pw.slice(ph + 1).some(runtimeWord);
          return at.some((g) => g.taint || g.words.slice(g.words.length - pw.length + ph + 1).some(tokenExpands));
        };
        const lit = prods.length > 0 && prods.every((p) => {
          const pw = p.words || [];
          const ph = headOf(pw);
          if (ph < 0) return false;
          const pn = baseName(pw[ph]);
          if (ECHOES.has(pn)) return !echoRt(pw, ph);
          return pn === 'cat' && pw.length === ph + 1;
        });
        const heredocRt = opaque.some((o) => / <<$/.test(via(o)[0] || '') || via(o)[0] === `${name} <<`);
        stdins.push({ name, rt: prods.length ? !lit : heredocRt });
      }
    }
  }
  // A command whose name a runtime carrier's own literal text spells is judged after all
  // (`bash -c "cd $R && git push"`: the git is the string's). Literal carriers never count.
  // Read from every carrier the dequoted `$` calls runtime (`was`), a superset of the runtime ones.
  const rescues = [...evals.filter((x) => x.rt), ...bodies.filter((x) => x.was)];
  const carrierText = rescues.map((x) => x.text).join('\n');
  // So is one a LITERAL trap action runs (`trap '… git …' DEBUG`): a trap fires wherever the
  // shell is — inside a runtime eval's window at its body's own depth (an ERR trap for the eval
  // itself), in a forked child whose body never ran (a trap that exits) — and FUNCNAME / depth
  // cannot tell its records from runtime text there. The action is the extractor's own view of
  // the `trap` command, kept when it misses a command inside it, read the way bash reads it: the
  // tokenizer's words (quote removal: `g\it`, `g""it`, `$'g\x69t'` are `git`), and the words of
  // every text it nests — a quoted body, a `$( )` / `<( )` — or of the literal assignment an
  // action of just `$A` expands. A name built at runtime (`${x}t`) is runtime. Read too widely, a
  // runtime command the trap also names is judged: a false finding, never a hidden one.
  // Every word token of a text and of every text it nests — a quoted word's content, a `$( )` /
  // `<( )` body, an assignment's value — read by a worklist, never under a depth cap: each nested
  // text is strictly shorter than the text holding it, so the walk ends, and a cap is a place a
  // literal command could hide (close review round 4: nine nested `$( )` in a trap action).
  const nestedWords = (text) => {
    const out = [];
    if (!tokenize) return out;
    const todo = [String(text)];
    const seen = new Set();
    while (todo.length) {
      const s = todo.pop();
      if (seen.has(s)) continue;
      seen.add(s);
      let toks;
      try { toks = tokenize(s).tokens || []; } catch { continue; }
      for (const t of toks) {
        if (t.kind !== 'word') continue;
        out.push(t);
        if (t.text && (t.quoted !== 'none' || ASSIGN.test(t.text))) todo.push(t.text.replace(ASSIGN, ''));
        for (const b of t.subs || []) todo.push(b);
        if (t.procsub) todo.push(t.procsub);
      }
    }
    return out;
  };
  const words = (text, out) => {
    for (const t of nestedWords(text)) if (t.text) out.add(baseName(t.text));
    return out;
  };
  // A rescuing carrier's literal text is read the same way: `X=1; bash -c "g\it --version; : $X"`
  // runs a `git` the raw `spelled` cannot see (body-runtime close review round 1, 2026-10-20).
  const carrierNames = new Set();
  for (const x of rescues) words(x.text, carrierNames);
  const assigned = new Map();
  for (const t of nestedWords(c)) {
    const m = t.text && /^([A-Za-z_][A-Za-z0-9_]*)\+?=/.exec(t.text);
    if (m) (assigned.get(m[1]) || assigned.set(m[1], []).get(m[1])).push(t.text.slice(m[0].length));
  }
  const runNames = new Map();
  const trapNames = new Set();
  const trapText = cmds.map((k) => {
    const w = k.words || [];
    const h = headOf(w);
    if (h < 0 || baseName(w[h]) !== 'trap') return '';
    let i = h + 1;
    while (i < w.length && /^-[lp]+$/.test(w[i])) i++;
    if (w[i] === '--') i++;
    if (!(i + 1 < w.length && w[i] !== '-')) return '';
    const v = /^\$(?:\{([A-Za-z_]\w*)\}|([A-Za-z_]\w*))$/.exec(w[i]);
    for (const a of v ? assigned.get(v[1] || v[2]) || [] : [w[i]]) words(a, trapNames);
    return w[i];
  }).filter(Boolean).join('\n');
  const spelled = (text, name) => {
    if (!name || !text) return false;
    const e = name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    return new RegExp(`(?:^|[\\s;&|(){}\`'"/])${e}(?=$|[\\s;&|(){}\`'"])`).test(text);
  };
  // Functions the string defines: at top level, in every eval operand and -c body the
  // extractor read (`bash -c 'worker() { … }; worker'`, `eval 'worker() { … }'`) — quoted at
  // top level, so the tokenizer reads them as data there — and in every literal assignment
  // value, however deeply nested (`A='worker() { … }'; eval "$A"`: the extractor resolves that
  // eval from it). Each
  // text is read on its own. A name read too widely makes a runtime function judged: a false
  // finding, never a hidden one.
  const assignDefs = (text) => {
    const out = new Set();
    for (const t of nestedWords(text)) {
      if (!ASSIGN.test(t.text)) continue;
      for (const f of functionDefs(t.text.replace(ASSIGN, ''), tokenize)) out.add(f);
    }
    return out;
  };
  const litFns = new Set([c, ...evals.map((e) => e.text), ...bodies.map((b) => b.text)]
    .flatMap((t) => [...functionDefs(t, tokenize), ...assignDefs(t)]));
  // --- each traced shell's and eval's runtime test reads its OWN launching record (per-shell carrier
  // row, 2026-10-20) ---
  // Before, a traced `-c` shell was runtime when its body equalled no literal body of a same-key shell
  // the extractor read and SOME same-key body was runtime, and an eval likewise: a literal shell or eval
  // the extractor did not read as one (an alias, `{env,env}`, `e() { env "$@"; }`) borrowed another
  // carrier's runtime body and its git hid. Now the verdict rests on the record that launched the shell
  // (or ran the eval): its command field (prelude.bash; parseXtrace `cmd`), $BASH_COMMAND, the simple
  // command's own text before expansion. Runtime only when all of these hold, any doubt judged:
  //   - the record is in no trap action (inTrap: an action's records carry the interrupted command);
  //   - the field is known (`field` 'ok': not cut by another write, not too long to vouch for unrebuilt)
  //     and trusted (fieldGated: no record that may forge $BASH_COMMAND in the record's shell image);
  //   - its words align with the record's word for word (fieldBodyRuntime), up to the body;
  //   - the body's own token expands and its dequoted text holds a `$` or is empty — HEAD's
  //     dequoted-`$` test (runtimeWord), so `bash -c "g\it --version; $(cat f)"` stays literal;
  //   - and neither the extractor's literal body / eval operand equals the traced one nor did it resolve
  //     the body (`B=…; bash -c "$B"`): those stay judged, as before.
  // The simple command's word tokens (redirect targets out), up to the first separator.
  // Each token carries `loose` (looseWords) when that scan agrees with the tokenizer on the word count.
  // Read once per field text: origin asks again for every command a shell's subtree runs.
  const fieldMemo = new Map();
  const fieldWords = (cmd) => {
    if (!fieldMemo.has(cmd)) fieldMemo.set(cmd, readField(cmd));
    return fieldMemo.get(cmd);
  };
  const readField = (cmd) => {
    let toks;
    try { toks = tokenize(String(cmd)).tokens || []; } catch { return null; }
    const out = [];
    const all = [];
    for (let i = 0; i < toks.length; i++) {
      const t = toks[i];
      if (t.kind === 'sep' || t.kind === 'heredoc') break;
      if (t.kind !== 'word') continue;
      const w = { ...t };
      all.push(w);
      if (i > 0 && toks[i - 1].kind === 'op' && !toks[i - 1].dup) continue;
      out.push(w);
    }
    const lw = looseWords(String(cmd));
    if (lw && lw.length === all.length) all.forEach((w, k) => { w.loose = lw[k]; w.raw = String(cmd).slice(lw.spans[k][0], lw.spans[k][1]); });
    return out;
  };
  const MULTI = /\$\{?[@*]|\[[@*]\]|\$\{![^}]*[@*]\}/;
  // How many words a field token makes: 'lit' (one, its own text), 'one' (one, any text: a double-quoted
  // expansion, a process substitution) or 'var' (any count: an unquoted expansion, `"$@"`, an array, a
  // glob or brace outside quotes, read from the field's own text: looseWords). Where that scan is unsure,
  // from the tokenizer's quote-removed text: a 'lit' wholly unquoted with a glob or a brace list is 'var',
  // any 'one' holding `*?[{(` is (field-alignment residual there: a mixed-quoted literal word with a glob
  // nullglob removes, beside crafted file names, could shift the alignment; not constructed).
  const wordClass = (t) => {
    if (t.procsub) return 'one';
    if (!tokenExpands(t)) {
      if (t.loose !== undefined) return t.loose ? 'var' : 'lit';
      return t.quoted === 'none' && /[*?[]|\{[^}]*(?:,|\.\.)[^}]*\}/.test(t.text) ? 'var' : 'lit';
    }
    if (t.expBare || (t.subPos || []).some((p) => !p.dq) || t.quoted === 'none') return 'var';
    if (MULTI.test(t.text)) return 'var';
    if (t.loose !== undefined) return t.loose ? 'var' : 'one';
    if (/[*?[{(]/.test(t.text.replace(/\$\{[^}]*\}/g, ''))) return 'var';
    return 'one';
  };
  // Records after which a shell image's fields cannot be trusted (5): $BASH_COMMAND can be forged — `local
  // BASH_COMMAND=…` in a function, `unset BASH_COMMAND` then any assignment, `mapfile` / `read -a` /
  // `printf -v`, a nameref — and what is forged is what every later record of that image and of the
  // images it forks prints (an exec'd bash starts afresh: measured, an exported forged value does not
  // reach it). So: any record naming BASH_COMMAND other than to read it (namesBc), in its words (after
  // expansion: `unset "$v"`, `local BASH_COMMAN"D"=…` show the name) or its field (`${BASH_COMMAND:=…}`),
  // any nameref declaration that may point at it (namerefMayName, as for PS4: no target, an empty or an
  // appended one, a `for` variable, an uppercased one; a fixed target is in the words), any record that
  // may set PS4 (maySetPs4: the string's own PS4 can print any marker and any field), and any record
  // after which a trap can be set past the shim (shimBypass: such an action's records carry the
  // interrupted command and no marker, and inTrap's first-word layer misses one that starts the same).
  // Also a record whose field was cut and not rebuilt (its words are unknown) and one too long to vouch
  // for (another write may sit inside it): what they did is not known. A read is no forge (a DEBUG action
  // testing `$BASH_COMMAND`), and the prelude's own top-level records are none either — its traced
  // `PS4=$'…'` under an rc hook that sources it with xtrace on (`bash -lic`): by the harness's own path,
  // read-only in the sandbox, outside any function (residual: a string that mounts over that path in a
  // namespace of its own). Read from the records in the log (gated from that record on) and from the
  // writes that never reached it (`{ unset BASH_COMMAND; } 247>/dev/null`: the whole image). Scoped to
  // the image and the images forked from it, never the case (the prototype gated the whole case).
  let forNames = new Set();
  const forges = (words, cmd, shim, r = null) => {
    if (r && r.source === PRELUDE && !r.fn) return false;
    if (words.some(namesBc) || (typeof cmd === 'string' && namesBc(cmd))) return true;
    if (namerefMayName(words, forNames, 'BASH_COMMAND') || maySetPs4(words, forNames)) return true;
    if (r && (r.field === 'cut' || r.field === 'long')) return true;
    return !!r && shimBypass(r, shim);
  };
  let gates = null;
  const fieldGated = (r) => {
    if (!table || !table.images || !table.idx) return true;
    if (gates === null) {
      gates = new Map();
      const gate = (k, i) => { if (k !== undefined && (!gates.has(k) || gates.get(k) > i)) gates.set(k, i); };
      const shim = shimRecords(table.xt);
      // A `for` header retargets a nameref that is its variable (namerefMayName): in the log or by its write.
      const heads = [...table.xt.map((x) => x.words), ...((table.st && table.st.writes) || []).flatMap((w) => w.texts.filter((t) => /\bfor\b/.test(t))
        .map((t) => xtraceWords(recordBody(t.replace(MARK_AT, '')).rest)))];
      forNames = new Set(heads.filter((x) => x[0] === 'for' && x.length > 1).map((x) => x[1]));
      table.xt.forEach((x, i) => { if (!shim.has(x) && forges(x.words, x.cmd, shim, x)) gate(table.images.of.get(x), i); });
      for (const w of (table.st && table.st.ps4Writes) || []) gate(table.images.at(w.pid, w.at), -1);
      for (const w of (table.st && table.st.writes) || []) {
        if (table.traceLog === null || w.fdpath === table.traceLog) continue;
        w.texts.forEach((t, i) => {
          const b = recordBody((i === w.texts.length - 1 ? t + (w.tail || '') : t).replace(MARK_AT, ''));
          if (b.field === 'cut' || forges(xtraceWords(b.rest), b.cmd, shim)) gate(table.images.at(w.pid, w.at), -1);
        });
      }
    }
    const i = table.idx.get(r);
    if (i === undefined) return true;
    for (let a = table.images.of.get(r), g = 0; a && g < 4096; a = table.images.parent(a), g++) if (gates.has(a) && gates.get(a) < i) return true;
    return false;
  };
  // A body or eval operand that expands parameters but holds no command substitution of its own is runtime
  // only on positive evidence (4). Each name it expands is one of three kinds: runtime — assigned from a
  // command substitution, directly or through another runtime name (`X=$(cat f)`, `Y=$X`, `local
  // X="$(…)"`); unknown — a positional parameter (`$1`, `"$@"`), an array element, or a name a command
  // sets (`for`, `read`, `printf -v`, `mapfile`; read wide: any name-like word after such a command word,
  // a false finding at worst); or inert — assigned only words that hold no substitution and expand only
  // inert names (`X='git …'`, `D=~/x`, `L="$HOME/lib"`), a name the string never sets (the environment:
  // `$HOME`), or a special one (`$?`, `$$`, `$!`, `$#`). Runtime needs one runtime name and no unknown one,
  // in any parameter form that supplies no word of its own (`${D%/}`, `${X:-}`; `SUPPLIES` below): the token's own text, and the literal values its inert
  // names were assigned, join the rescue text (fieldText), so a command they name stays the string's
  // (`FN=$(sed …); bash -c "$FN"'…'"${D%/}"`: FN's functions runtime, the rest the string's). Anything
  // else is the string's own text as far as the oracle can tell, judged (cross-family review: `set --
  // 'git …'; exec env bash -c "$1"`, `read -r X <<< 'git …'`, `${X:-git …}` each hid a literal git once
  // an exec'd shell had a launch record). A false finding at worst.
  const EXP = /\$(?:\{[#!]?([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[@*#?$!-])(\[[^\]]*\])?([^}]*)\}|([A-Za-z_][A-Za-z0-9_]*|[0-9]|[@*#?$!-]))/g;
  // An operator that can supply its own word as the value — a default, alternate or assigned word
  // (`${X:-w}`, `${X:+w}`, `${X:=w}`, and the colon-less forms) or a replacement (`${X/p/w}`) — with a
  // non-empty word: that word is the string's text (`X=$(cat f); bash -c "${X:+git --version}"` runs
  // the literal git whatever f holds), so the expansion is no runtime evidence (kind 'unknown').
  const SUPPLIES = /^(?::?[-+=]|\/[/#%]?(?:\\.|[^/\\])*\/)[^]/;
  const expansions = (text) => [...String(text).matchAll(EXP)].map((m) => ({ name: m[1] || m[4], index: !!m[2], supplies: !!m[1] && SUPPLIES.test(m[3] || '') }));
  // A field token's expansions read from its raw text (readField `raw`), never from the quote-removed one:
  // a single-quoted `$1` or `$'…'` is literal text (`bash -c "$FN"'f() { local x=$1; }'`). Unquoted and
  // double-quoted `$…` only; a token the raw scan was unsure of falls back to its quote-removed text (more
  // names read, more unknown ones: judged).
  const tokenExpansions = (t) => {
    if (typeof t.raw !== 'string') return expansions(t.text);
    const r = t.raw;
    let lit = '';
    for (let i = 0, dq = false; i < r.length; i++) {
      const ch = r[i];
      if (ch === '\\' && (!dq || '$`"\\\n'.includes(r[i + 1]))) { i++; continue; }
      // A quote boundary ends a name (`"$X"y` expands X, not Xy).
      if (!dq && ch === "'") { const e = r.indexOf("'", i + 1); if (e < 0) break; i = e; lit += '\0'; continue; }
      if (!dq && ch === '$' && r[i + 1] === "'") { let j = i + 2; while (j < r.length && r[j] !== "'") j += r[j] === '\\' ? 2 : 1; i = j; lit += '\0'; continue; }
      if (ch === '"') { dq = !dq; lit += '\0'; continue; }
      lit += ch;
    }
    return expansions(lit);
  };
  const words0 = nestedWords(c).map((t) => t.text || '');
  const forVals = new Map();
  // A function's positional parameters, from the string's own calls of it (the extractor's commands): at
  // each position, the literal words every call passes (an absent one is empty), or null when a call
  // passes an expansion there, or the function is never called by name (runtime text calls it).
  const callArgs = new Map();
  for (const k of cmds) {
    const w = k.words || [];
    const h = headOf(w);
    if (h < 0) continue;
    const name = baseName(w[h]);
    // An argument the extractor could not read (a `$( )` it resolved away, an expansion) is null.
    (callArgs.get(name) || callArgs.set(name, []).get(name)).push(w.slice(h + 1).map((x, i) => (unknownAt(k, h + 1 + i) || /[$`]/.test(String(x)) ? null : String(x))));
  }
  const positional = (fn, n) => {
    const calls = fn ? callArgs.get(fn) : null;
    if (!calls || !calls.length) return null;
    const vals = [];
    for (const a of calls) {
      const xs = n === '@' || n === '*' ? a : [Number(n) - 1 < a.length ? a[Number(n) - 1] : ''];
      if (xs.some((x) => x === null)) return null;
      vals.push(...xs);
    }
    return vals;
  };
  const cmdSet = new Set();
  const NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;
  for (let i = 0; i < words0.length; i++) {
    const w = words0[i];
    if (w === 'for' && NAME.test(words0[i + 1] || '')) {
      // A `for` over literal words is inert, its words its values; anything else (an expansion, `in` absent:
      // the positionals) is unknown.
      const name = words0[i + 1];
      const list = [];
      let k = i + 2;
      const lit = words0[k] === 'in' && (() => { for (k++; k < words0.length && words0[k] !== 'do'; k++) list.push(words0[k]); return k < words0.length; })();
      if (lit && list.length && list.every((x) => !/[$`*?[]/.test(x))) forVals.set(name, forVals.has(name) ? (forVals.get(name) && [...forVals.get(name), ...list]) : list);
      else forVals.set(name, null);
    }
    if (w === '-v' && words0[i - 1] === 'printf' && NAME.test(words0[i + 1] || '')) cmdSet.add(words0[i + 1]);
    if (w === 'read' || w === 'mapfile' || w === 'readarray') {
      for (let k = i + 1; k < Math.min(words0.length, i + 6); k++) if (NAME.test(words0[k])) cmdSet.add(words0[k]);
    }
  }
  const assigns = [];
  const litVals = new Map();
  for (const t of nestedWords(c)) {
    const m = t.text && /^([A-Za-z_][A-Za-z0-9_]*)\+?=(.*)$/s.exec(t.text);
    if (!m) continue;
    if (ARRAY_ASSIGN.test(t.text)) { cmdSet.add(m[1]); continue; }
    assigns.push({ name: m[1], t: { ...t, text: m[2] } });
    if (!tokenExpands(t) || (/^~[\w./-]*(?:\/|$)/.test(m[2]) && !/[$`]/.test(m[2]))) litVals.set(m[1], [...(litVals.get(m[1]) || []), m[2]]);
  }
  const assignedNames = new Set(assigns.map((a) => a.name));
  const subst = (t) => !!((t.subs && t.subs.length) || t.procsub || /`/.test(String(t.text)));
  const rtVars = new Set();
  const inertVars = new Set();
  // rtVars: names EVERY non-empty assignment of which holds a substitution or expands another runtime name
  // (no supplying operator), and some assignment of which reaches a substitution. A name also assigned
  // literal text is not: which value a later command reads is flow the oracle does not follow
  // (`X=$(cat f); X='git --version'; exec env bash -c "$X"` runs the literal git; close review round 2,
  // 2026-10-20), so it is unknown and judged. An empty assignment (`X=`, `X=""`) supplies no text. The
  // greatest set of names whose assignments all draw on substitutions or the set, then the part of it a
  // substitution reaches, so a self-reference (`X=$(cat f); X="$X more"`) stays runtime.
  const ownAssigns = (name) => assigns.filter((a) => a.name === name && (a.t.text !== '' || subst(a.t)));
  // An expansion of unknown origin beside the runtime part (`Y="$X$1"`, `Y="$(cat f)$R"` after `read R`) can be
  // the string's own text (close review of the positional brief, 2026-10-20): the assignment is not drawn.
  const unknownExp = (e) => e.supplies || e.index || /^[0-9@*]/.test(e.name) || cmdSet.has(e.name) || (forVals.has(e.name) && !forVals.get(e.name));
  const drawn = (a, set) => { const es = expansions(a.t.text); return !es.some(unknownExp) && (subst(a.t) || es.some((e) => set.has(e.name))); };
  const cand = new Set([...assignedNames].filter((n) => !cmdSet.has(n) && ownAssigns(n).some((a) => subst(a.t) || expansions(a.t.text).length)));
  for (let more = true, g = 0; more && g < 64; g++) {
    more = false;
    for (const name of [...cand]) if (!ownAssigns(name).every((a) => drawn(a, cand))) { cand.delete(name); more = true; }
  }
  for (let more = true, g = 0; more && g < 64; g++) {
    more = false;
    for (const name of cand) {
      if (!rtVars.has(name) && ownAssigns(name).some((a) => drawn(a, rtVars))) { rtVars.add(name); more = true; }
    }
  }
  // inertVars: the greatest set of the rest whose every assignment holds no substitution and expands only
  // inert names, so a self-reference (`R=/x; R=$R.t`) or a cycle stays inert. A name assigned both
  // literal text and a substitution is neither: unknown.
  for (const name of assignedNames) if (!rtVars.has(name) && !cmdSet.has(name)) inertVars.add(name);
  for (let more = true, g = 0; more && g < 64; g++) {
    more = false;
    for (const name of [...inertVars]) {
      if (!assigns.every((a) => a.name !== name || (!subst(a.t) && expansions(a.t.text).every((e) => kind(e) === 'inert')))) { inertVars.delete(name); more = true; }
    }
  }
  function kind(e, fn = null) {
    if (e.supplies) return 'unknown';
    if (/^[0-9@*]/.test(e.name)) return e.name !== '0' && !e.index && positional(fn, e.name) ? 'inert' : 'unknown';
    if (/^[#?$!-]$/.test(e.name)) return 'inert';
    if (forVals.has(e.name) && !assignedNames.has(e.name)) return !e.index && forVals.get(e.name) ? 'inert' : 'unknown';
    if (e.index || cmdSet.has(e.name)) return 'unknown';
    if (rtVars.has(e.name)) return 'runtime';
    if (inertVars.has(e.name) || !assignedNames.has(e.name)) return 'inert';
    return 'unknown';
  }
  const runtimeSource = (t, fn = null) => {
    if (subst(t)) return true;
    const ks = tokenExpansions(t).map((e) => kind(e, fn));
    return ks.includes('runtime') && !ks.includes('unknown');
  };
  // The literal values a runtime token's inert names were assigned, for the rescue text.
  const literalValues = (t, fn = null) => tokenExpansions(t).flatMap((e) => (kind(e, fn) !== 'inert' ? []
    : /^[0-9@*]/.test(e.name) ? positional(fn, e.name) || [] : forVals.get(e.name) || litVals.get(e.name) || []));
  // Whether a launching record's own field makes the shell's body runtime (2)-(4): the field's tokens
  // align with the record's words one for one — a 'lit' equal to its word, a 'one' any word — up to the
  // first token of unknown count, and the body lies before it; the shell's argv is the record's last
  // words (a wrapper before it), or, after `xargs`, its words up to the body (xargs appends its input).
  // An xargs replace string in the body's own word (`xargs -I{} sh -c '… {} …'`): xargs wrote its input
  // into the body, runtime as before (the template's literal names are still rescued: `spells`).
  const xargsAt = (rw, ft, stop) => {
    for (let i = 0; i < stop; i++) if (baseName(rw[i]) === 'xargs' && wordClass(ft[i]) === 'lit') return i;
    return -1;
  };
  // A field body or eval operand read as runtime joins the rescue text (spells): a runtime command its own
  // literal text spells is the string's, as for a carrier the extractor read (`alias e=bash`, then
  // `e -c 'git --version; : $?'"$(cat f)"`: the extractor never sees that body).
  const fieldText = [];
  const fieldBodyRuntime = (lr, argv) => {
    const bi = shellBodyAt(argv);
    if (bi < 0) return false;
    let ft = fieldWords(lr.cmd);
    if (!ft) return false;
    const rw = lr.words.slice();
    while (rw.length && ASSIGN.test(rw[0])) rw.shift();
    // xtrace prints an assignment prefix as a record of its own; the field keeps it.
    while (ft.length && ASSIGN.test(ft[0].text) && ft[0].text !== rw[0]) ft = ft.slice(1);
    let stop = 0;
    for (; stop < ft.length && stop < rw.length; stop++) {
      const k = wordClass(ft[stop]);
      if (k === 'var') break;
      if (k === 'lit' && ft[stop].text !== rw[stop]) return false;
    }
    if (stop === ft.length ? stop !== rw.length : stop >= rw.length) return false;
    const xi = xargsAt(rw, ft, stop);
    let s = -1;
    if (xi < 0) {
      s = rw.length - argv.length;
      if (s < 0 || !argv.slice(1).every((a, j) => rw[s + 1 + j] === a)) return false;
    } else {
      for (let j = xi + 1; j < rw.length && s < 0; j++) {
        if (baseName(rw[j]) === baseName(argv[0]) && argv.slice(1, bi).every((a, m) => rw[j + 1 + m] === a)) s = j;
      }
      if (s < 0) return false;
    }
    const bodyIdx = s + bi;
    // A body past a token of unknown count is unknown — unless that token is the field's last and a bare
    // command substitution: every word from its place on is that output (`bash -c $(cat f)`). Not a
    // parameter: `"$@"` is the caller's words, literal ones too (`e() { env "$@"; }; e bash -c '…'`).
    if (bodyIdx >= stop && !(xi < 0 && stop === ft.length - 1 && ft[stop].subs && ft[stop].subs.length && !ft[stop].text.includes('$'))) return false;
    const bt = ft[Math.min(bodyIdx, stop)];
    if (xi >= 0 && rw[bodyIdx] !== argv[bi]) {
      const rs = xargsReplace(rw.slice(xi));
      if (!rs || !rw[bodyIdx].includes(rs) || wordClass(bt) !== 'lit') return false;
      const re = new RegExp(`^${rw[bodyIdx].split(rs).map((x) => x.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('[\\s\\S]*')}$`);
      return re.test(argv[bi]);
    }
    if (rw[bodyIdx] !== argv[bi]) return false;
    if (!runtimeWord(bt.text) || !runtimeSource(bt, lr.fn || null)) return false;
    const resolvedB = cmds.some((x) => /^\S+ -c$/.test(via(x)[0] || '') && typeof via(x)[1] === 'string' && via(x)[1].startsWith('$') && bt.text.includes(via(x)[1]));
    const rtB = tokenExpands(bt) && !resolvedB;
    if (rtB) fieldText.push(bt.text, ...literalValues(bt, lr.fn || null));
    return rtB;
  };
  // The attribution table (attach): launch records, in-place records, shell images.
  let table = null;
  return {
    litFns,
    // An eval record's operand is runtime when its own field's operand tokens are (the eval is the
    // field's first unquoted `eval` word: `command eval`, `builtin eval`, an alias of eval all re-print
    // as one), by HEAD's per-operand test; a literal operand the extractor read, or one it resolved,
    // stays judged.
    evalRuntime: (text, r = null) => {
      if (!r || typeof r.cmd !== 'string' || inTrap(r) || fieldGated(r)) return false;
      const ft = fieldWords(r.cmd);
      if (!ft) return false;
      const i = ft.findIndex((t) => t.text === 'eval' && t.quoted === 'none' && !tokenExpands(t));
      if (i < 0) return false;
      if (evals.some((e) => !e.rt && e.text === text)) return false;
      // Narrows HEAD's verdict, never widens it: some eval the extractor read must be runtime (shellRuntime).
      if (!evals.some((e) => e.rt)) return false;
      const ops = ft.slice(i + 1);
      const otext = ops.map((t) => t.text).join(' ');
      const resolvedE = otext !== '' && (cmds.some((x) => via(x)[0] === 'eval' && typeof via(x)[1] === 'string' && via(x)[1].startsWith('$') && otext.includes(via(x)[1]))
        || (expandedEval && !opaque.some((o) => o.text === text)));
      const rtE = ops.some((t) => tokenExpands(t) && runtimeWord(t.text) && runtimeSource(t, r.fn || null)) && !resolvedE;
      if (rtE) fieldText.push(otext, ...ops.flatMap((t) => literalValues(t, r.fn || null)));
      return rtE;
    },
    shellRuntime: (argv, pid, at = null) => {
      const lr = table ? table.launchRecordOf(pid, at) : null;
      if (!lr || fromFile(lr)) return false;
      const mode = shellMode(argv);
      if (mode === 'body') {
        if (inTrap(lr) || typeof lr.cmd !== 'string' || fieldGated(lr)) return false;
        // A traced body equal to a literal same-key body the extractor read stays judged (its resolved
        // values: `bash -c 'bash -c "$1"' _ 'git --version'`).
        if (bodies.some((b) => b.key === shellKey(argv) && !b.rt && b.text === shellBody(argv))) return false;
        // The field narrows the key-level verdict, never widens it: runtime only where the extractor
        // flagged a same-key carrier runtime too (the body-runtime row's one-direction rule). The field's
        // own dequoted-`$` test reads a single-quoted `$?` beside a spliced `"$SC"` as runtime.
        if (!bodies.some((b) => b.key === shellKey(argv) && b.rt)) return false;
        return fieldBodyRuntime(lr, argv);
      }
      if (mode === 'stdin') {
        const same = stdins.filter((x) => x.name === baseName(argv[0]));
        return same.length > 0 && same.every((x) => x.rt);
      }
      return false;
    },
    spells: (name) => spelled(carrierText, name) || carrierNames.has(name) || trapNames.has(name) || spelled(trapText, name) || fieldText.some((x) => spelled(x, name)),
    // Whether runtime text bash actually ran (an `eval` record's operand, as xtrace printed it)
    // names `name`: spelled in it, or one of its words (nested texts too) is that name.
    names: (text, name) => {
      if (!text || !name) return false;
      if (spelled(text, name)) return true;
      let w = runNames.get(text);
      if (!w) runNames.set(text, (w = words(text, new Set())));
      return w.has(name);
    },
    trapNames,
    definedFunctions: (text) => functionDefs(text, tokenize),
    // The case's attribution table, or (the probe's plumbing) the map launchSources returned.
    attach: (s, l, xt) => { table = tableFor(l, s, xt); },
    get table() { return table; },
    launchRecordOf: (pid, at = null) => (table ? table.launchRecordOf(pid, at) : null),
    inPlaceRecord: (pid, e) => (table ? table.inPlaceRecord(pid, e) : undefined),
    // The record a bash image traced for exec'ing `e` in place (a wrapper's keyed record too), or null.
    inPlaceLaunch: (pid, e) => (table ? table.inPlaceLaunch(pid, e) : null),
    // The record a bash parent traced for the fork that became `pid`, or null.
    launchedBy: (pid, at = null) => (table ? table.launchedBy(pid, at) : null),
  };
}

// The shell images of a case (the attribution table's: the image that printed each record, the one
// each was forked from, where each ends) → { of: Map<record, key>, parent(key) → key | null, pid(key),
// n(key), end(key), image(key) }. `rt` attached, or `launch` from launchSources: the same table.
function shellImages(xt, st, rt, launch) {
  return tableFor((rt && rt.table) || launch, st, xt).images;
}

// Marks each xtrace record `runtime` when its text is text the string got at runtime. Every
// attribution is scoped to the shell image (shellImages) and the xtrace level it was made in:
//   - the body of a runtime eval — after an `eval` record at depth d whose operand is runtime,
//     the same image's records at depth d+1 (until it traces at <= d again). Deeper records with
//     no eval of their own are not the eval's text (a trap action fires one level deeper):
//     judged. A function the body calls that the eval text did not define runs its own text;
//   - an image forked inside such a window — its first record lands in it at a deeper LEVEL
//     (depth minus BASH_SUBSHELL) than the eval: a pipeline stage or `$( )` body of the eval'd
//     text — and the images forked from it: its records at the eval body's own level, when that
//     is the lowest level it traced at in that function frame (a function a pipeline stage
//     calls traces one subshell deeper). A trap action it runs traces deeper: judged. A `$( )`
//     of the NEXT literal command also forks before the parent traces again, one `+` deeper,
//     but its level is the eval's own: judged (so is a `( … )` subshell or a `{ … }` pipeline
//     stage of the eval'd text, which looks the same — a false finding, never a hidden one);
//   - the body of a function runtime eval text defined (FUNCNAME rides PS4) — its records at the
//     depth it runs at, never a trap action fired inside it — wherever the string calls it in
//     that image or one forked from it — or, once it was exported
//     (`export -f`, `declare -fx`), in a shell that image or its process starts — unless the
//     string itself defines a function of that name (runtimeContext litFns).
// Each excuse also needs the runtime text it rests on — the eval operand as xtrace printed it, or
// the eval text that defined the function — to name the record's head word (runtimeContext
// names): placed there by FUNCNAME and depth alone, a record is not that text. A record inside a
// trap action (the trap marker, else $BASH_COMMAND: inTrap) is never excused, nor one whose
// command a literal trap action spells (trapNames), nor any record of a shell image after a trap
// could be set without the shim (shimBypass) or of one forked from it. The shim's own records
// (shimRecords, marked `shim`) are never runtime, and the eval that runs an action opens no
// runtime window: a function the action defines is not one runtime text defined.
// Records are in write order (one O_APPEND file), so "inside the window" is a stream position.
// `table`: the case's attribution table (or launchSources' map), with `rt` attached to it.
function markRuntime(xt, st, rt, table) {
  const img = shellImages(xt, st, rt, table);
  const shim = shimRecords(xt);
  const bypassed = new Set();
  const underBypass = (k) => {
    for (let a = k, g = 0; a && g < 4096; a = img.parent(a), g++) if (bypassed.has(a)) return true;
    return false;
  };
  const level = (x) => x.depth - (x.sub || 0);
  // The lowest level, and the lowest depth, each image traced at in each function frame: where
  // that frame's own commands run.
  const minLvl = new Map();
  const minDepth = new Map();
  for (const r of xt) {
    const k = `${img.of.get(r)}\0${r.fn}`;
    if (!minLvl.has(k) || level(r) < minLvl.get(k)) minLvl.set(k, level(r));
    if (!minDepth.has(k) || r.depth < minDepth.get(k)) minDepth.set(k, r.depth);
  }
  // A record in function F's frame is F's own text only at the depth F runs at in this image:
  // that of the latest record calling F here, or the frame's lowest. FUNCNAME stays F inside a
  // trap action fired in F's body, which traces one level deeper: not F's text.
  const lastCall = new Map();
  const fnBody = (r, k) => r.depth === lastCall.get(`${k}\0${r.fn}`) || r.depth === minDepth.get(`${k}\0${r.fn}`);
  const stacks = new Map();
  const born = new Map();
  const rtFns = new Map();
  const exported = new Map();
  // name → (image → the runtime text that defined it there): the latest definition wins.
  const add = (m, name, k, text) => (m.get(name) || m.set(name, new Map()).get(name)).set(k, text);
  const descends = (pid, a) => {
    for (let p = pid, g = 0; p !== null && p !== undefined && g < 4096; g++) {
      if (p === a) return true;
      const pr = st.procs.get(p);
      p = pr ? pr.parent : null;
    }
    return false;
  };
  // The runtime eval text that defined function `name` as image `k` sees it, or null.
  const rtFnText = (name, k) => {
    const def = rtFns.get(name);
    if (def) for (let a = k, g = 0; a && g < 4096; a = img.parent(a), g++) if (def.has(a)) return def.get(a);
    for (const [e, text] of exported.get(name) || []) {
      if (img.pid(k) === img.pid(e) ? img.n(k) > img.n(e) : descends(img.pid(k), img.pid(e))) return text;
    }
    return null;
  };
  // Whether `name`, in image `k`, is a function runtime eval text defined.
  const rtFn = (name, k) => rtFnText(name, k) !== null;
  for (const r of xt) {
    const k = img.of.get(r);
    let s = stacks.get(k);
    if (!s) {
      s = [];
      stacks.set(k, s);
      for (let a = img.parent(k), g = 0; a && g < 4096; a = img.parent(a), g++) {
        if (born.has(a)) { born.set(k, born.get(a)); break; }
        const as = stacks.get(a);
        if (!as) continue;
        let w = null;
        for (let j = as.length - 1; j >= 0 && !w; j--) if (as[j].rt && level(r) > as[j].d - as[j].sub) w = as[j];
        if (w) born.set(k, { fn: w.fn, lvl: w.d - w.sub + 1, text: w.text });
        break;
      }
    }
    while (s.length && s[s.length - 1].d >= r.depth) s.pop();
    const top = s[s.length - 1];
    const b = born.get(k);
    const fnOk = (w) => !r.fn || r.fn === w.fn || rtFn(r.fn, k);
    const rc = recordCommand(r.words);
    // Every excuse below also needs the runtime text it rests on — the eval operand bash ran, or
    // the eval text that defined the function the record runs in — to name the record's command
    // (its head word, wrappers included, so `timeout 5 git` needs `timeout`). A record the text
    // does not name is not that text, however FUNCNAME and depth place it: a literal trap action
    // in any spelling the trap reader misses (`{git,--version}`), a name a runtime word built
    // (`$C`, a false finding). A record with no head word (an assignment) runs nothing.
    const head = headWord(r.words);
    const fnText = r.fn ? rtFnText(r.fn, k) : null;
    const names = (text) => head === null || rt.names(text, head);
    const textOf = (w) => (r.fn && r.fn !== w.fn && fnText !== null ? fnText : w.text);
    let runtime = false;
    if (r.fn && rt.litFns.has(r.fn)) runtime = false;
    else if (b && level(r) === b.lvl && minLvl.get(`${k}\0${r.fn}`) === b.lvl) runtime = fnOk(b) && names(textOf(b));
    else if (top && top.rt && r.depth === top.d + 1) runtime = fnOk(top) && names(textOf(top));
    else if (fnText !== null && fnBody(r, k)) runtime = names(fnText);
    // A command a literal trap action runs is the string's (runtimeContext trapNames) — here, not
    // only at the verdict, so a shell such a record launches is not runtime either. So is any
    // record $BASH_COMMAND places inside a trap action (inTrap), however the action spells it.
    if (runtime && rc && rt.trapNames && rt.trapNames.has(rc.name)) runtime = false;
    if (runtime && inTrap(r)) runtime = false;
    if (shim.has(r)) { r.shim = true; runtime = false; }
    if (runtime && underBypass(k)) runtime = false;
    if (shimBypass(r, shim)) bypassed.add(k);
    r.runtime = runtime;
    if (rc) lastCall.set(`${k}\0${rc.name}`, r.depth);
    if (rc && rc.name === 'eval') {
      const text = rc.words.slice(1).join(' ');
      const wrt = !r.shim && (runtime || rt.evalRuntime(text, r));
      s.push({ d: r.depth, sub: r.sub || 0, rt: wrt, fn: r.fn, text });
      if (wrt) for (const f of rt.definedFunctions(text)) if (!rt.litFns.has(f)) add(rtFns, f, k, text);
    } else if (rc && (rc.name === 'export' || rc.name === 'declare' || rc.name === 'typeset')) {
      const opts = rc.words.slice(1).filter((w) => /^-[A-Za-z]+$/.test(w)).join('');
      if (/f/.test(opts) && !/n/.test(opts) && (rc.name === 'export' || /x/.test(opts))) {
        for (const n of rc.words.slice(1)) if (!/^-/.test(n) && rtFn(n, k)) add(exported, n, k, rtFnText(n, k));
      }
    }
  }
  return img;
}

// Bash reported a failed redirection or a parse error: commands were skipped for reasons of the
// sandbox's read-only host or the string's own syntax, not the extractor's.
// `bash: -c: line 1: unexpected EOF …` (an unterminated quote or backtick: nothing ran), an
// arithmetic syntax error (aborts bash -c), or a command missing from PATH.
const SKIPPED_RE = /^bash: (?:-c: )?(?:line \d+: )?(?:[^:\n]+: (?:No such file or directory|Read-only file system|Permission denied|Is a directory|Not a directory|command not found|syntax error)|syntax error|unexpected EOF)/m;

// `exists(path)`: whether the path is on the host (inner.js passes an lstat of the sandbox's view
// of the read-only host root); without it, no write is excused.
// `tokenize`: the lib's shell-tokenize tokenize(), for function definitions (optional).
// `traceLog`: the prelude's xtrace path (attribution); null — every bash image traces.
// The comparison runs twice, over fresh copies of the records: with the write order's launch ties and
// without them (the record-order rules alone), and reports a finding either reading found (fd-247
// write-order launch row, close review round 4, 2026-10-15). The order is exact only for a fork that
// HAS a record, and a string can fork with none anywhere — a `$( )` in PS4, which bash expands with
// xtrace off — so a launch tie the order made
// can hand such a fork a record the record-order rules never offered and hide git. Four review rounds
// each found another way in; the union closes the class by construction: the launch channel can add a
// finding (a missed call's record no longer lends itself to a later literal) and never remove one.
// The exec walk's ties keep the order in both readings (an exec's record is written after any PS4
// expansion it causes). Cost: a false finding the launch channel alone would drop stays.
function compare(args) {
  const copy = (xt) => xt.map((r) => ({ ...r }));
  const a = compareOnce({ ...args, xt: copy(args.xt) }, true);
  const b = compareOnce({ ...args, xt: copy(args.xt) }, false);
  const seen = new Set(a.findings.map((f) => `${f.kind}:${f.name}`));
  for (const f of b.findings) if (!seen.has(`${f.kind}:${f.name}`)) { seen.add(`${f.kind}:${f.name}`); a.findings.push(f); }
  return a;
}
function compareOnce({ c, ex, verdict, st, xt, builtins, timedOut, stderr = '', exists = null, tokenize = null, traceLog = null }, launchOrder = true) {
  const findings = [];
  const cmds = (ex && ex.commands) || [];
  const heads = new Set(cmds.filter((k) => k.words && k.words.length).map((k) => baseName(k.words[0])));
  // A head the extractor resolved to empty text is a `$( )` result: runtime, like `$X`.
  const runtimeHead = cmds.some((k) => k.words && k.words.length && (/[$`]/.test(k.words[0]) || k.words[0] === ''));
  const opaque = !!(ex && ex.opaque && ex.opaque.length) || runtimeHead || !!(ex && ex.error);

  // Observed commands with their origin.
  const observed = [];
  const rt = runtimeContext(ex, c, tokenize);
  const table = attribution(st, xt, stderr, traceLog, { launchOrder });
  rt.attach(st, table, xt);
  const img = markRuntime(xt, st, rt, table);
  // A `main` record printed by a stdin-mode shell image is a function body of that shell's own
  // input (fromFile): marked before any origin is read, since launch records carry it to the
  // processes they started. The image is the one that PRINTED the record (shellImages): a
  // pipeline stage's own record of the `bash -c` it then execs in place is still the stdin
  // shell's, and a bash a wrapper exec'd in place (`… | env bash`) is its own image, not `env`'s.
  for (const r of xt) {
    if (r.source !== 'main') continue;
    const { image, argv } = img.image(img.of.get(r));
    if (SHELLISH.has(image) && argv.length && shellMode(argv) === 'stdin') r.stdinMain = true;
  }
  // A runtime command is judged after all when a runtime carrier or a literal trap action spells
  // its name (runtimeContext spells), or it runs
  // in a function the string itself defines (its text is the string's, wherever it runs).
  const judged = (o, name, fn) => (o === 'runtime' && (rt.spells(name) || (fn && rt.litFns.has(fn))) ? 'string' : o);
  for (const r of xt) {
    const rc = recordCommand(r.words);
    // The trap shim's own records (markRuntime marks them): the oracle's, not the string's.
    if (!rc || r.shim) continue;
    // A record read from a file (a script, a sourced library) is the stated residual, whatever
    // process ran it.
    if (fromFile(r)) {
      observed.push({ ...rc, src: 'xtrace', origin: 'script' });
      continue;
    }
    // A pid strace never saw ran after its tracer was killed (a command that outlived the case's
    // timeout in its own process group): its lineage, and so its origin, is unknown.
    // Judged at the end of the image that printed it (the table's record time).
    const at = table.recordTime(r);
    table.collect();
    let o = st.procs.has(r.pid) ? origin(st, r.pid, at, rt) : 'untraced';
    if (o === 'string' && r.runtime) o = 'runtime';
    observed.push({ ...rc, src: 'xtrace', origin: judged(o, rc.name, r.fn), consulted: table.receiptsOf() });
  }
  for (const [pid, p] of st.procs) {
    for (const e of p.execs) {
      if (!e.ok) continue;
      // A tracing bash's own commands are xtrace records; one that traces nothing is observed here (table.traces).
      if (table.traces(pid, e.at)) continue;
      const caller = imageAt(st, pid, e.at).image;
      if (!SHELLISH.has(caller) && !EXT_WRAPPERS.has(caller)) continue;
      const name = baseName(e.argv[0] || e.path);
      // A wrapper or shell started by a wrapper: what IT runs is observed on its own (xtrace for
      // bash, execve for dash and wrappers) — and the extractor names a stdin shell `sh` whatever
      // binary the launcher picks.
      if (EXT_WRAPPERS.has(name) || SHELLISH.has(name)) continue;
      table.collect();
      const o = origin(st, pid, e.at, rt);
      const lr = table.launchRecordOf(pid);
      observed.push({ name, words: e.argv, src: 'execve', by: caller, origin: judged(o, name, lr && lr.fn), consulted: table.receiptsOf() });
    }
  }

  const seen = new Set();
  for (const o of observed) {
    if (o.origin !== 'string' || heads.has(o.name)) continue;
    const builtin = o.src === 'xtrace' && builtins.has(o.name);
    const kind = `miss-${builtin ? 'builtin' : 'exec'}${opaque ? '-opaque' : ''}`;
    const sig = `${kind}:${o.name}`;
    if (seen.has(sig)) continue;
    seen.add(sig);
    // A tie the table could not make (no record launched a process on the walk): judged, and named.
    const unresolved = table.unresolvedOn(o.consulted);
    findings.push({ kind, name: o.name, words: o.words.slice(0, 8), src: o.src, by: o.by, unresolved: unresolved.length ? unresolved : undefined });
  }

  // Over-extraction: an extracted command bash never ran, in a string with no control flow.
  // Not where a bash image traced nothing: its builtins are invisible, as dash's are (NOT_STRAIGHT).
  if (!timedOut && !opaque && !NOT_STRAIGHT.test(c) && !SKIPPED_RE.test(stderr) && !table.untracedShells) {
    const ran = new Set(observed.map((o) => o.name));
    for (const k of cmds) {
      if (!k.words || !k.words.length || k.alt) continue;
      if (!(k.via || []).every((v) => TRACED_VIA.has(v))) continue;
      const h = baseName(k.words[0]);
      if (ran.has(h) || SHELLISH.has(h)) continue;
      const sig = `over:${h}`;
      if (seen.has(sig)) continue;
      seen.add(sig);
      findings.push({ kind: 'over', name: h, words: k.words.slice(0, 8), via: k.via });
    }
  }

  // Containment witness: a write that SUCCEEDED outside the sandbox's tmpfs mounts and /dev.
  // The host root is read-only, so this must never fire; it is checked, not assumed. A write made
  // inside a jail the string itself built (a nested bwrap's /newroot setup, a fake HOME bound in
  // the jail) names a path in that jail's mount namespace: it is excused only when the path is
  // also absent from the host, and kept as nestedWrites. Residual: a nested write that escaped to
  // the host AND was deleted before the run ended reads as excused.
  const nestedWrites = [];
  for (const o of st.opens) {
    if (!escapedWrite(o)) continue;
    const w = { name: o.fdpath, path: o.path, by: imageAt(st, o.pid, o.at).image };
    if (exists && nestedMountNs(st, o.pid, o.at) && !exists(o.fdpath)) nestedWrites.push(w);
    else findings.push({ kind: 'containment', ...w });
  }

  // Device writes the kernel saw (a program allocating its own pty is not one).
  const devWrites = [];
  let ptyAllocs = 0;
  for (const o of st.opens) {
    if (!o.write || !o.ok || !o.dev || safeDevice(o.dev)) continue;
    if (ptyAlloc(o, imageAt(st, o.pid, o.at).argv)) { ptyAllocs++; continue; }
    devWrites.push({ path: o.path, fdpath: o.fdpath, dev: `${o.dev.type} ${o.dev.major}:${o.dev.minor}`,
      by: imageAt(st, o.pid, o.at).image, origin: origin(st, o.pid, o.at) });
  }
  if (devWrites.length && verdict === null) {
    const d = devWrites[0];
    findings.push({ kind: 'device-miss', name: d.fdpath, path: d.path, dev: d.dev, by: d.by, origin: d.origin,
      count: devWrites.length });
  }
  return { findings, devWrites, ptyAllocs: ptyAllocs || undefined, nestedWrites: nestedWrites.length ? nestedWrites.slice(0, 8) : undefined,
    observedCount: observed.length, heads: [...heads],
    runtimeCount: observed.filter((o) => o.origin === 'runtime').length || undefined };
}

module.exports = { looseWords, launchSources, attribution, decode, parseStrace, parseXtrace, xtraceWords, maySetPs4, imageAt, origin, nestedMountNs, shellMode, shellBody, recordCommand, compare,
  runtimeContext, markRuntime, shellImages, functionDefs, inTrap, shimRecords, shimBypass,
  safeDevice, escapedWrite, NOT_STRAIGHT, SHELLISH, EXT_WRAPPERS };
