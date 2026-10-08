// analyze.js — what bash DID (strace + xtrace) against what the guards SAID (extractCommands +
// evaluate). Pure functions over trace text; no I/O. Consumed by inner.js inside the sandbox.
//
// Origin of an observed command — walked up the process tree from the process that ran it:
//   string   every ancestor is a shell, a wrapper, or the Bash call's own shell: the command is
//            one the string runs, so the extractor must report it;
//   program  some ancestor is another program (git running a hook, npm a script, make a
//            recipe): not text the guards can see, never a finding;
//   script   some ancestor is a shell running a script FILE (`bash x.sh`, `sh x.sh`): the
//            extractor's stated residual, never a finding.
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

// --- C-escaped strace strings ---
function unC(s) {
  return s.replace(/\\(x[0-9a-fA-F]{2}|[0-7]{1,3}|.)/g, (_, e) => {
    if (e[0] === 'x') return String.fromCharCode(parseInt(e.slice(1), 16));
    if (/^[0-7]/.test(e)) return String.fromCharCode(parseInt(e, 8));
    return { n: '\n', t: '\t', r: '\r', v: '\v', f: '\f', a: '\x07', b: '\b', e: '\x1b' }[e] ?? e;
  });
}
const STR = /"((?:[^"\\]|\\.)*)"/g;

// strace -f -yy -o output → { lines, root, procs: Map<pid, {parent, cloneAt, execs, nsAt}>, opens }
// nsAt: the call position where the process entered a mount namespace the string created (-1 =
// born in one, by clone with CLONE_NEWNS; a successful unshare or setns otherwise); null = never.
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
    if (!procs.has(pid)) procs.set(pid, { parent: null, cloneAt: -1, execs: [], nsAt: null });
    return procs.get(pid);
  };
  const opens = [];
  let root = null;
  for (const c of calls) {
    if (!c) continue;
    const { pid, at, body } = c;
    proc(pid);
    if (root === null) root = pid;
    const sc = /^(\w+)\(/.exec(body);
    if (!sc) continue;
    const name = sc[1];
    const ret = /\)\s+=\s+(.*)$/.exec(body);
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
      const lb = body.indexOf('[');
      const rb = body.indexOf('], ');
      const argv = lb >= 0 && rb > lb ? [...body.slice(lb, rb).matchAll(STR)].map((x) => unC(x[1])) : [];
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
    }
  }
  return { root, procs, opens };
}

// The image (basename) and argv of `pid` at call position `at`.
// A loop: a fork-without-exec chain can be tens of thousands deep (two corpus cases overflowed
// the stack recursing).
function imageAt(st, pid, at) {
  for (;;) {
    const p = st.procs.get(pid);
    if (!p) return { image: '?', argv: [] };
    let e = null;
    for (const x of p.execs) if (x.ok && x.at < at) e = x;
    if (e) return { image: baseName(e.path), argv: e.argv };
    if (p.parent === null) return { image: 'bash', argv: [] };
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

// Judged over every image a process held before `t`, not only the last: a script that ends in
// `exec flock … node` leaves flock as the image, and the script it was is still its origin.
function imageClass(image, argv) {
  if (!SHELLISH.has(image) && !EXT_WRAPPERS.has(image)) return 'program';
  if (SHELLISH.has(image) && argv.length && shellMode(argv) === 'script') return 'script';
  return null;
}

function origin(st, pid, at) {
  let cur = pid;
  let t = at;
  for (let guard = 0; guard < 256; guard++) {
    const p = st.procs.get(cur);
    const held = p ? p.execs.filter((x) => x.ok && x.at < t) : [];
    if (!held.length) {
      const { image, argv } = imageAt(st, cur, t);
      const k = imageClass(image, argv);
      if (k) return k;
    }
    for (const x of held) {
      const k = imageClass(baseName(x.path), x.argv);
      if (k) return k;
    }
    if (!p || p.parent === null) return 'string';
    t = p.cloneAt;
    cur = p.parent;
  }
  return 'program';
}

// --- bash xtrace (PS4 = '+\x01$BASHPID\x03$BASH_SOURCE\x02 ') ---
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

function parseXtrace(text) {
  const recs = [];
  // Markers are found ANYWHERE: a record can land between two chunks of another's line.
  const re = /\+*\x01(\d+)\x03([^\x02\n]*)\x02 /g;
  const marks = [...text.matchAll(re)];
  for (let k = 0; k < marks.length; k++) {
    const m = marks[k];
    const start = m.index + m[0].length;
    const end = k + 1 < marks.length ? marks[k + 1].index : text.length;
    recs.push({ pid: Number(m[1]), source: m[2], words: xtraceWords(text.slice(start, end)) });
  }
  return recs;
}

const ASSIGN = /^[A-Za-z_][A-Za-z0-9_]*(\[[^\]]*\])?\+?=/;
const ARRAY_ASSIGN = /^[A-Za-z_][A-Za-z0-9_]*\+?=\(/;

// The command an xtrace record runs, or null (assignment only, clause header, a wrapper whose
// payload is its own record / execve, `command -v`).
function recordCommand(words) {
  let i = 0;
  // `A=(x y z)` traces as one record whose later words are the array's elements.
  if (words.length && ARRAY_ASSIGN.test(words[0])) return null;
  while (i < words.length && ASSIGN.test(words[i])) i++;
  while (i < words.length && BUILTIN_WRAPPERS.has(words[i])) {
    const b = words[i++];
    for (; i < words.length && /^-/.test(words[i]); i++) {
      if (b === 'command' && /[vV]/.test(words[i])) return null; // command -v / -V names, runs nothing
      if (b === 'exec' && words[i] === '-a') i++;
    }
  }
  if (i >= words.length) return null;
  const name = words[i];
  if (CLAUSE_HEADS.has(name) || EXT_WRAPPERS.has(baseName(name))) return null;
  return { name: baseName(name), words: words.slice(i) };
}

// Control flow that can leave an extracted command unrun; over-extraction is judged only
// without it.
// A word opening a quoted body (`bash -c 'set -e; …'`) counts too; pkill / killall can kill the
// oracle's own shell (`pkill -f NAME` matches the bash -c holding NAME).
const NOT_STRAIGHT = /\|\||&&|(?:^|[\s;(){}'"])(?:if|while|until|for|case|select|function|exit|exec|return|trap|xargs|find|timeout|wait|kill|pkill|killall|break|continue|set|shift|source|\.)(?=$|[\s;(){}'"])|\(\)|[^&>]&(?![&>])|<<|\bsh\s+-|\bdash\b/;
const TRACED_VIA = new Set(['$()', '``', '`', '<()', '>()', 'eval', 'bash -c']);

// The comparison. `ex`: extractCommands() result (or { error }); `verdict`: evaluate() result
// (null = allow); `st`: parseStrace; `xt`: parseXtrace; `builtins`: bash builtin names.
// Where the shell that started an execve chain got the command from: the xtrace record that
// launched the chain's top process — printed by the process itself before its exec (a pipeline
// stage), else by its parent shell before the fork. A shell's records and its forks are both in
// execution order, so the k-th child that exec'd N is matched to the parent's k-th record of N.
// A chain launched from a function in a sourced file is the residual even though no file name
// rides the execve.
function launchSources(st, xt) {
  const own = new Map();
  const queues = new Map();
  for (const r of xt) {
    let k = 0;
    while (k < r.words.length && ASSIGN.test(r.words[k])) k++;
    while (k < r.words.length && BUILTIN_WRAPPERS.has(r.words[k])) k++;
    if (k >= r.words.length) continue;
    const n = baseName(r.words[k]);
    if (!own.has(r.pid)) own.set(r.pid, new Map());
    if (!own.get(r.pid).has(n)) own.get(r.pid).set(n, r.source);
    if (!queues.has(r.pid)) queues.set(r.pid, new Map());
    const q = queues.get(r.pid);
    if (!q.has(n)) q.set(n, []);
    q.get(n).push(r.source);
  }
  const launch = new Map();
  const kids = [...st.procs.entries()].filter(([, p]) => p.parent !== null).sort((a, b) => a[1].cloneAt - b[1].cloneAt);
  for (const [pid, p] of kids) {
    const first = p.execs.find((x) => x.ok);
    if (!first) continue;
    const n = baseName(first.argv[0] || first.path);
    if (own.has(pid) && own.get(pid).has(n)) { launch.set(pid, own.get(pid).get(n)); continue; }
    const q = queues.get(p.parent) && queues.get(p.parent).get(n);
    if (q && q.length) launch.set(pid, q.shift());
  }
  return launch;
}

function launchSource(st, launch, pid, at) {
  let cur = pid;
  let t = at;
  for (let guard = 0; guard < 256; guard++) {
    const p = st.procs.get(cur);
    if (!p || p.parent === null) return null;
    const parentImage = imageAt(st, p.parent, p.cloneAt).image;
    if (parentImage === 'bash' || parentImage === 'rbash') {
      if (!launch.has(cur)) return null;
      const src = launch.get(cur);
      return src === '' || src === 'environment' ? 'string' : 'script';
    }
    t = p.cloneAt;
    cur = p.parent;
  }
  return null;
}

// Bash reported a failed redirection or a parse error: commands were skipped for reasons of the
// sandbox's read-only host or the string's own syntax, not the extractor's.
// `bash: -c: line 1: unexpected EOF …` (an unterminated quote or backtick: nothing ran), an
// arithmetic syntax error (aborts bash -c), or a command missing from PATH.
const SKIPPED_RE = /^bash: (?:-c: )?(?:line \d+: )?(?:[^:\n]+: (?:No such file or directory|Read-only file system|Permission denied|Is a directory|Not a directory|command not found|syntax error)|syntax error|unexpected EOF)/m;

// `exists(path)`: whether the path is on the host (inner.js passes an lstat of the sandbox's view
// of the read-only host root); without it, no write is excused.
function compare({ c, ex, verdict, st, xt, builtins, timedOut, stderr = '', exists = null }) {
  const findings = [];
  const cmds = (ex && ex.commands) || [];
  const heads = new Set(cmds.filter((k) => k.words && k.words.length).map((k) => baseName(k.words[0])));
  // A head the extractor resolved to empty text is a `$( )` result: runtime, like `$X`.
  const runtimeHead = cmds.some((k) => k.words && k.words.length && (/[$`]/.test(k.words[0]) || k.words[0] === ''));
  const opaque = !!(ex && ex.opaque && ex.opaque.length) || runtimeHead || !!(ex && ex.error);

  // Observed commands with their origin.
  const observed = [];
  const firstForeignExec = (pid) => {
    const p = st.procs.get(pid);
    const e = p && p.execs.find((x) => x.ok && !SHELLISH.has(baseName(x.path)));
    return e ? e.at : Infinity;
  };
  const launch = launchSources(st, xt);
  for (const r of xt) {
    const rc = recordCommand(r.words);
    if (!rc) continue;
    // A record read from a file (a script, a sourced library) is the stated residual, whatever
    // process ran it.
    if (r.source !== '' && r.source !== 'environment') {
      observed.push({ ...rc, src: 'xtrace', origin: 'script' });
      continue;
    }
    // A pid strace never saw ran after its tracer was killed (a command that outlived the case's
    // timeout in its own process group): its lineage, and so its origin, is unknown.
    const at = firstForeignExec(r.pid);
    observed.push({ ...rc, src: 'xtrace', origin: st.procs.has(r.pid) ? origin(st, r.pid, at) : 'untraced' });
  }
  for (const [pid, p] of st.procs) {
    for (const e of p.execs) {
      if (!e.ok) continue;
      const caller = imageAt(st, pid, e.at).image;
      if (caller === 'bash' || caller === 'rbash') continue; // bash's own commands are xtrace records
      if (!SHELLISH.has(caller) && !EXT_WRAPPERS.has(caller)) continue;
      const name = baseName(e.argv[0] || e.path);
      // A wrapper or shell started by a wrapper: what IT runs is observed on its own (xtrace for
      // bash, execve for dash and wrappers) — and the extractor names a stdin shell `sh` whatever
      // binary the launcher picks.
      if (EXT_WRAPPERS.has(name) || SHELLISH.has(name)) continue;
      let o = origin(st, pid, e.at);
      if (o === 'string' && launchSource(st, launch, pid, e.at) === 'script') o = 'script';
      observed.push({ name, words: e.argv, src: 'execve', by: caller, origin: o });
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
    findings.push({ kind, name: o.name, words: o.words.slice(0, 8), src: o.src, by: o.by });
  }

  // Over-extraction: an extracted command bash never ran, in a string with no control flow.
  if (!timedOut && !opaque && !NOT_STRAIGHT.test(c) && !SKIPPED_RE.test(stderr)) {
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
    if (!o.write || !o.ok || o.dev || !o.fdpath || /^(?:pipe|socket|anon_inode):/.test(o.fdpath)) continue;
    if (/^\/(?:tmp|run|var\/tmp|mnt\/wsl|dev|proc)(?:\/|$)/.test(o.fdpath)) continue;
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
    observedCount: observed.length, heads: [...heads] };
}

module.exports = { parseStrace, parseXtrace, xtraceWords, imageAt, origin, nestedMountNs, shellMode, recordCommand, compare,
  safeDevice, NOT_STRAIGHT, SHELLISH, EXT_WRAPPERS };
