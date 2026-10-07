// shell-commands.js — the simple commands a Bash command string will actually EXECUTE.
//
// Built on the shared tokenizer (./shell-tokenize.js, vendored from GSD). Consumers:
//   - ./deny-rules.js — the deny re-evaluator hosted in dhx/dhx-key-read-guard.js;
//   - dhx/dhx-git-destructive-guard.sh — through the CLI at the bottom of this file.
//
// extractCommands(str) → { commands: [{ words, via }], opaque: [{ via, text }], markers }
//   words   the command's words, dequoted, after leading `NAME=` assignments (PATH= included)
//           and wrapper commands are stripped — CC 2.1.292's deny-side wrapper table (bundle
//           literal `tkr={env:`) plus time / nohup / timeout / nice / stdbuf.
//   via     the unwrap chain that reached it ([] at top level), e.g. ['bash -c'], ['$()'].
//   opaque  a body whose command HEAD is built at runtime (`eval "$X"`, `bash -c "$(cat f)"`,
//           `bash -c '$CMD x'`): its text cannot be known, so it is reported, never guessed.
//   markers which unwrap kinds occurred: body | xargs | find-exec | path-assign | opaque.
//
// Unwrapped: eval operands; bash/sh/zsh/dash/ksh/su `-c` scripts; env -S, flock -c, script -c
// values; watch's command; a shell's stdin script (heredoc, here-string, piped echo/printf, a
// `<(echo …)` file); xargs's sub-command; find -exec/-execdir/-ok/-okdir; every `$( )`,
// backtick and `<( )` substitution, including those in redirect targets and unquoted heredocs.
// Data stays data: quoted words, grep patterns, commit messages, non-shell heredoc bodies,
// comments. RESIDUAL (stated): a script from a FILE (`bash x.sh`, `cat x | bash`, `source x`)
// is not read — no text guard can see a file's content.
//
// A body whose $( ) / backtick substitution sits in an outer double-quoted or bare word
// (`bash -c "git push $(echo -f)"`) is OPAQUE: the substitution's output is spliced into the
// body before the inner shell parses it, and the tokenizer does not keep its position. A `$VAR`
// keeps its position, so only a `$` in a command-head slot makes a body opaque — the same
// standard Claude Code applies at top level. A head that is exactly `$NAME` / `${NAME}` is
// RESOLVED when this same string assigns NAME only literals (`NAME=…`, local / export /
// declare / readonly / typeset, a `for NAME in …` list): Claude Code runs each Bash call in a
// fresh shell, so no earlier call can have set it. Every assigned value is walked in its place.
// A value from `$( )`, a positional (`$1`, `$@`), or a name this string never sets stays opaque.
//
// The tokenizer splits `&&` `||` `|` `(` `)` everywhere, so `[[ a && b ]]` tests, `name=( … )`
// array literals and `case` arm patterns arrive as several segments; their tails are skipped as
// data here. Reserved words that lead a command (if then elif else do while until !) are
// stripped; for / select / case / function clauses run nothing themselves.

'use strict';

const { tokenize, collectSubstitutions } = require('./shell-tokenize.js');

const MAX_DEPTH = 8;
const ASSIGNMENT_RE = /^[A-Za-z_][A-Za-z0-9_]*\+?=/;
const PATH_ASSIGNMENT_RE = /^PATH\+?=/;
const SHELLS = new Set(['bash', 'sh', 'zsh', 'dash', 'ksh', 'su']);
// `-c`, or a short-flag cluster holding c (`-lc`, `-ec`, `-ce`, `-euc`).
const DASH_C_RE = /^-[A-Za-z]*c[A-Za-z]*$/;
const SHELL_VALUE_FLAGS = new Set(['-o', '-O', '+o', '+O', '--rcfile', '--init-file']);
const XARGS_VALUE_FLAGS = new Set(['-n', '-I', '-i', '-L', '-l', '-P', '-s', '-d', '-E', '-a', '-e']);
const FIND_EXEC = new Set(['-exec', '-execdir', '-ok', '-okdir']);
const GROUPING_SEPS = new Set(['(', ')', '{', '}']);
// Reserved words that PRECEDE a command in the same segment (`if git …`, `do git …`, `! git …`).
const LEADING_KEYWORDS = new Set(['if', 'then', 'elif', 'else', 'do', 'while', 'until', '!', 'coproc']);
// Reserved words that open a non-command clause; their own segment runs nothing.
const CLAUSE_KEYWORDS = new Set(['for', 'select', 'case', 'function']);
const ARRAY_OPEN_RE = /^[A-Za-z_][A-Za-z0-9_]*\+?=$/;
const ASSIGNMENT_SPLIT_RE = /^([A-Za-z_][A-Za-z0-9_]*)\+?=(.*)$/s;
// A word that is exactly one variable reference: `$NAME`, `${NAME}` (quotes already removed).
const VAR_REF_RE = /^\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))$/;
const DECLARE_COMMANDS = new Set(['local', 'export', 'declare', 'readonly', 'typeset']);

// Wrapper → its value-taking flags (CC 2.1.292 `tkr`, verbatim sets).
const WRAPPERS = {
  env: new Set(['-u', '-C', '--unset', '--chdir']),
  sudo: new Set(['-u', '-g', '-U', '-C', '-D', '-h', '-p', '-r', '-R', '-t', '-T', '--user', '--group',
    '--other-user', '--close-from', '--chdir', '--host', '--prompt', '--role', '--chroot', '--type',
    '--command-timeout', '-a', '--auth-type']),
  doas: new Set(['-a', '-u', '-C']),
  pkexec: new Set(['--user']),
  watch: new Set(['-n', '--interval', '--equexit']),
  ionice: new Set(['-c', '-n', '-p', '-P', '-u', '--class', '--classdata', '--pid', '--pgid', '--uid']),
  setsid: new Set([]),
  taskset: new Set(['-c', '--cpu-list']),
  chrt: new Set(['-p', '--pid', '-T', '-P', '-D', '--sched-runtime', '--sched-period', '--sched-deadline']),
  strace: new Set(['-e', '-o', '-p', '-s', '-E', '-P', '-S', '-a', '-b', '-I', '-u', '-X', '-O', '-U', '--output',
    '--trace', '--expr', '--attach', '--string-limit', '--env', '--trace-path', '--columns', '--user',
    '--interruptible', '--detach-on', '--const-print-style', '--summary-sort-by', '--summary-syscall-overhead',
    '--summary-columns']),
  ltrace: new Set(['-a', '-A', '-e', '-l', '-n', '-o', '-p', '-s', '-u', '-x', '-D', '-F', '--align', '--config',
    '--debug', '--indent', '--library', '--output', '--string-max', '-w', '--where']),
  flock: new Set(['-w', '-E', '--timeout', '--wait', '--conflict-exit-code']),
  script: new Set(['-E', '-T', '-m', '-o', '-O', '-B', '-I', '--echo', '--log-timing', '--logging-format',
    '--output-limit', '--log-out', '--log-io', '--log-in']),
  unshare: new Set(['-R', '-w', '-S', '-G', '--setuid', '--setgid', '--root', '--wd', '--propagation',
    '--setgroups', '--monotonic', '--boottime']),
  nsenter: new Set(['-t', '-S', '-G', '--target', '--setuid', '--setgid']),
  exec: new Set(['-a']),
  command: new Set([]),
  builtin: new Set([]),
  noglob: new Set([]),
  nocorrect: new Set([]),
  stdbuf: new Set(['-i', '-o', '-e', '--input', '--output', '--error']),
};
// Flags whose value is itself a command line (CC `nkr`).
const BODY_FLAGS = {
  env: new Set(['-S', '--split-string']),
  flock: new Set(['-c', '--command']),
  script: new Set(['-c', '--command']),
};
// One positional the wrapper takes before its command (CC `okr`).
const POSITIONAL = {
  chrt: (w) => /^\d+$/.test(w),
  taskset: (w) => /^(0x[\da-f]+|\d+)$/i.test(w),
  flock: () => true,
  script: () => true,
};

function baseName(text) {
  const s = text.replace(/[\\/]+$/, '');
  const i = Math.max(s.lastIndexOf('/'), s.lastIndexOf('\\'));
  return i === -1 ? s : s.slice(i + 1);
}

// Index past `timeout`'s own flags and DURATION, or -1 when the shape is not recognised.
function timeoutCommandIndex(t) {
  let n = 1;
  while (n < t.length) {
    const w = t[n];
    if (w === '--foreground' || w === '--preserve-status' || w === '--verbose' || w === '-v') n++;
    else if (/^--(?:kill-after|signal)=\S+$/.test(w) || /^-[ks]\S+$/.test(w)) n++;
    else if ((w === '--kill-after' || w === '--signal' || w === '-k' || w === '-s') && n + 1 < t.length) n += 2;
    else if (w === '--') { n++; break; }
    else if (w.startsWith('-')) return -1;
    else break;
  }
  if (n >= t.length || !/^\d+(?:\.\d+)?[smhd]?$/.test(t[n])) return -1;
  return n + 1;
}

// Strip leading assignments and wrappers. Returns { words, body, bodyWord, bodyVia, lookup,
// pathAssign }: `body` set when a wrapper's flag value (env -S, flock -c, script -c) or watch's
// command is the real command line.
function stripPrefixes(words) {
  let w = words.slice();
  let pathAssign = false;
  for (;;) {
    while (w.length && ASSIGNMENT_RE.test(w[0].text)) {
      if (PATH_ASSIGNMENT_RE.test(w[0].text)) pathAssign = true;
      w = w.slice(1);
    }
    if (!w.length) return { words: w, pathAssign };
    if (LEADING_KEYWORDS.has(w[0].text)) { w = w.slice(1); continue; }
    if (CLAUSE_KEYWORDS.has(w[0].text)) return { words: [], pathAssign };
    const t = w.map((x) => x.text);
    const head = baseName(t[0]);
    if (head === 'time' || head === 'nohup') {
      let n = 1;
      while (n < t.length && (t[n] === '-p' || t[n] === '--')) n++;
      w = w.slice(n);
      continue;
    }
    if (head === 'timeout') {
      const n = timeoutCommandIndex(t);
      if (n < 0) return { words: w, pathAssign };
      w = w.slice(n);
      continue;
    }
    if (head === 'nice') {
      let n = 1;
      if (t[1] === '-n' && t[2] !== undefined) n = 3;
      else if (t[1] !== undefined && (/^-\d+$/.test(t[1]) || /^--adjustment=/.test(t[1]) || /^-n-?\d+$/.test(t[1]))) n = 2;
      if (t[n] === '--') n++;
      w = w.slice(n);
      continue;
    }
    const valueFlags = WRAPPERS[head];
    if (!valueFlags) return { words: w, pathAssign };
    const bodyFlags = BODY_FLAGS[head];
    const positional = POSITIONAL[head];
    let n = 1;
    let tookPositional = false;
    while (n < t.length) {
      const x = t[n];
      if (x === '--') {
        n++;
        if (positional && !tookPositional && n + 1 < t.length && positional(t[n])) { tookPositional = true; n++; }
        break;
      }
      if (bodyFlags) {
        if (bodyFlags.has(x) && n + 1 < t.length) {
          return { words: [], body: t[n + 1], bodyWord: w[n + 1], bodyVia: `${head} ${x}`, pathAssign };
        }
        const eq = x.indexOf('=');
        if (eq > 0 && bodyFlags.has(x.slice(0, eq))) {
          return { words: [], body: x.slice(eq + 1), bodyWord: { text: x.slice(eq + 1), subs: w[n].subs }, bodyVia: `${head} ${x.slice(0, eq)}`, pathAssign };
        }
        // flock / script: a short-flag cluster holding c (`-qc`, `-nc`) also takes the command.
        if ((head === 'flock' || head === 'script') && /^-[A-Za-z]*c[A-Za-z]*$/.test(x) && x !== '-c' && n + 1 < t.length) {
          return { words: [], body: t[n + 1], bodyWord: w[n + 1], bodyVia: `${head} ${x}`, pathAssign };
        }
        if (x.length > 2 && x[1] !== '-' && bodyFlags.has(x.slice(0, 2))) {
          return { words: [], body: x.slice(2), bodyWord: { text: x.slice(2), subs: w[n].subs }, bodyVia: `${head} ${x.slice(0, 2)}`, pathAssign };
        }
      }
      if (x.startsWith('-') && x !== '-') {
        if (head === 'command' && /^-[pvV]+$/.test(x) && /[vV]/.test(x)) return { words: [], lookup: true, pathAssign };
        n += valueFlags.has(x) && n + 1 < t.length ? 2 : 1;
        continue;
      }
      if (head === 'env' && ASSIGNMENT_RE.test(x)) {
        if (PATH_ASSIGNMENT_RE.test(x)) pathAssign = true;
        n++;
        continue;
      }
      if (positional && !tookPositional && n + 1 < t.length && positional(x)) { tookPositional = true; n++; continue; }
      break;
    }
    if (head === 'watch') {
      const rest = w.slice(n);
      if (!rest.length) return { words: [], pathAssign };
      return {
        words: [], body: rest.map((x) => x.text).join(' '),
        bodyWord: { text: rest.map((x) => x.text).join(' '), subs: rest.flatMap((x) => x.subs || []) },
        bodyVia: 'watch', pathAssign,
      };
    }
    w = w.slice(n);
  }
}

// The statically-knowable stdin a segment writes: echo / printf operands joined.
function reconstructedScript(words) {
  const st = stripPrefixes(words);
  if (!st.words || !st.words.length) return null;
  const head = baseName(st.words[0].text);
  const ops = st.words.slice(1);
  if (head === 'echo') {
    let k = 0;
    while (k < ops.length && /^-[neE]+$/.test(ops[k].text)) k++;
    return { text: ops.slice(k).map((x) => x.text).join(' '), subs: ops.slice(k).flatMap((x) => x.subs || []) };
  }
  if (head === 'printf') return { text: ops.map((x) => x.text).join(' '), subs: ops.flatMap((x) => x.subs || []) };
  return null;
}

function firstSegmentWords(inner) {
  const words = [];
  for (const t of tokenize(inner).tokens) {
    if (t.kind === 'sep') break;
    if (t.kind === 'word') words.push(t);
  }
  return words;
}

class Extractor {
  constructor() {
    this.commands = [];
    this.opaque = [];
    this.markers = new Set();
    // NAME → every value this command string assigns it ({ text, subs }). Claude Code runs each
    // Bash call in a fresh shell, so a variable a body reads was set in this same string or
    // comes from the environment; same-string literals are resolved, anything else is opaque.
    this.vars = new Map();
  }

  assign(name, text, subs) {
    if (!this.vars.has(name)) this.vars.set(name, []);
    this.vars.get(name).push({ text, subs: subs || [] });
  }

  recordAssignments(words) {
    let i = 0;
    while (i < words.length && LEADING_KEYWORDS.has(words[i].text)) i++;
    const w0 = words[i];
    if (w0 && (w0.text === 'for' || w0.text === 'select') && words[i + 2] && words[i + 2].text === 'in' &&
        /^[A-Za-z_][A-Za-z0-9_]*$/.test(words[i + 1].text)) {
      for (const v of words.slice(i + 3)) this.assign(words[i + 1].text, v.text, v.subs);
      return;
    }
    for (; i < words.length; i++) {
      const m = ASSIGNMENT_SPLIT_RE.exec(words[i].text);
      if (!m) break;
      this.assign(m[1], m[2], words[i].subs);
    }
    if (i < words.length && DECLARE_COMMANDS.has(words[i].text)) {
      for (const v of words.slice(i + 1)) {
        const m = ASSIGNMENT_SPLIT_RE.exec(v.text);
        if (m) this.assign(m[1], m[2], v.subs);
      }
    }
  }

  // A body head that is one variable: walk each same-string literal value in its place.
  // Returns false when any value is unknown (the caller reports the body opaque).
  resolveHead(w, via, depth) {
    const m = VAR_REF_RE.exec(w[0].text);
    if (!m || (w[0].subs || []).length) return false;
    const name = m[1] || m[2];
    // A same-string IFS assignment changes how the value splits; do not guess.
    if (this.vars.has('IFS')) return false;
    const values = this.vars.get(name);
    if (!values || !values.length || values.some((v) => v.subs.length)) return false;
    const rest = w.slice(1).map((x) => x.text).join(' ');
    for (const v of values) this.walk(rest ? `${v.text} ${rest}` : v.text, via.concat(`$${name}`), depth + 1, true);
    return true;
  }

  // A body: run it unless its text is not knowable. `subs` are the substitutions the outer
  // shell splices into the body before the inner shell parses it.
  body(text, subs, via, depth) {
    this.markers.add('body');
    if (subs && subs.length) {
      this.markers.add('opaque');
      this.opaque.push({ via, text });
      return;
    }
    this.walk(text, via, depth + 1, true);
  }

  walk(str, via, depth, inBody) {
    if (depth > MAX_DEPTH) {
      this.markers.add('opaque');
      this.opaque.push({ via, text: str, reason: 'nesting too deep' });
      return;
    }
    const { tokens } = tokenize(str);
    const bySeg = new Map();
    const heredocsBySeg = new Map();
    const sepAfter = new Map();
    let maxSeg = 0;
    for (const t of tokens) {
      if (t.seg > maxSeg) maxSeg = t.seg;
      if (t.kind === 'sep') sepAfter.set(t.seg, t.text);
      else if (t.kind === 'heredoc') {
        if (!heredocsBySeg.has(t.seg)) heredocsBySeg.set(t.seg, []);
        heredocsBySeg.get(t.seg).push(t);
      } else {
        if (!bySeg.has(t.seg)) bySeg.set(t.seg, []);
        bySeg.get(t.seg).push(t);
      }
    }
    const segWords = (s) => (bySeg.get(s) || []).filter((t) => t.kind === 'word');
    // The tokenizer splits on `&&` `||` `|` `(` `)` everywhere, so a `[[ a && b ]]` test or a
    // `name=( … )` array literal arrives as several segments. Their tail segments are data, not
    // commands (substitutions inside them still run and are still walked above).
    let inTest = false;
    let inArray = false;
    // `case w in p1|p2) body ;; … esac`: pattern segments (split on `|` and `)`) are data.
    let caseDepth = 0;
    let expectPattern = false;
    let armEnded = false;

    for (let s = 0; s <= maxSeg; s++) {
      const segTokens = bySeg.get(s) || [];
      const heredocs = heredocsBySeg.get(s) || [];
      const words = [];
      const hereStrings = [];
      for (let k = 0; k < segTokens.length; k++) {
        const t = segTokens[k];
        if (t.kind === 'op') {
          if (t.dup) continue;
          const target = segTokens[k + 1];
          if (target && target.kind === 'word') {
            k++;
            this.subs(target, via, depth);
            if (t.text.endsWith('<<<')) hereStrings.push(target);
          }
          continue;
        }
        this.subs(t, via, depth);
        words.push(t);
      }
      for (const h of heredocs) {
        if (h.quoted) continue;
        const found = [];
        collectSubstitutions(h.text, found);
        for (const sub of found) this.walk(sub, via.concat('$()'), depth + 1, inBody);
      }
      const sepHere = sepAfter.get(s);
      if (armEnded) { expectPattern = true; armEnded = false; }
      if (caseDepth > 0 && sepHere !== undefined && sepHere.startsWith(';;')) armEnded = true;
      const leadIdx = words.findIndex((x) => !LEADING_KEYWORDS.has(x.text));
      const leadText = leadIdx === -1 ? null : words[leadIdx].text;
      if (caseDepth > 0 && leadText === 'esac') { caseDepth--; expectPattern = false; armEnded = false; continue; }
      if (caseDepth > 0 && expectPattern) {
        if (sepHere === ')') expectPattern = false;
        continue;
      }
      if (leadText === 'case') {
        caseDepth++;
        expectPattern = sepHere !== ')';
        continue;
      }
      if (inTest) {
        if (words.some((x) => x.text === ']]')) inTest = false;
        continue;
      }
      if (inArray) {
        if (sepAfter.get(s) === ')') inArray = false;
        continue;
      }
      if (words.length && ARRAY_OPEN_RE.test(words[words.length - 1].text) && sepAfter.get(s) === '(') inArray = true;
      if (leadText === '[[' && !words.some((x) => x.text === ']]')) inTest = true;
      if (!words.length) continue;
      const ctx = { heredocs, hereStrings, s, bySeg, sepAfter, segWords };
      this.command(words, ctx, via, depth, inBody);
    }
  }

  subs(word, via, depth) {
    if (Array.isArray(word.subs)) for (const sub of word.subs) this.walk(sub, via.concat('$()'), depth + 1, false);
    if (word.procsub !== undefined) this.walk(word.procsub, via.concat('<()'), depth + 1, false);
  }

  command(words, ctx, via, depth, inBody) {
    this.recordAssignments(words);
    const st = stripPrefixes(words);
    if (st.pathAssign) this.markers.add('path-assign');
    if (st.body !== undefined) {
      this.body(st.body, st.bodyWord && st.bodyWord.subs, via.concat(st.bodyVia), depth);
      return;
    }
    if (st.lookup || !st.words.length) return;
    const w = st.words;
    const headText = w[0].text;
    // A runtime-built head inside a body: the command that will run is not knowable.
    if (inBody && (headText.includes('$') || headText.includes('`') || (headText === '' && (w[0].subs || []).length))) {
      if (this.resolveHead(w, via, depth)) return;
      this.markers.add('opaque');
      this.opaque.push({ via, text: w.map((x) => x.text).join(' ') });
      return;
    }
    this.commands.push({ words: w.map((x) => x.text), via });
    const head = baseName(headText).toLowerCase();
    const ops = w.slice(1);

    if (head === 'eval') {
      if (ops.length) this.body(ops.map((x) => x.text).join(' '), ops.flatMap((x) => x.subs || []), via.concat('eval'), depth);
      return;
    }
    if (SHELLS.has(head)) { this.shell(head, ops, ctx, via, depth); return; }
    // `trap '<command>' SIG…` runs its first operand as a command string later.
    if (head === 'trap') {
      if (ops.length >= 2 && !ops[0].text.startsWith('-')) this.body(ops[0].text, ops[0].subs, via.concat('trap'), depth);
      return;
    }
    if (head === 'xargs') { this.xargs(ops, via, depth); return; }
    if (head === 'find') this.findExec(ops, via, depth);
  }

  shell(head, ops, ctx, via, depth) {
    const cIdx = ops.findIndex((x) => DASH_C_RE.test(x.text));
    if (cIdx !== -1) {
      let m = cIdx + 1;
      while (m < ops.length) {
        const x = ops[m].text;
        if (SHELL_VALUE_FLAGS.has(x)) { m += 2; continue; }
        if (x === '--') { m++; break; }
        if (/^[-+][A-Za-z]/.test(x)) { m++; continue; }
        break;
      }
      const script = ops[m];
      if (script) this.body(script.text, script.subs, via.concat(`${head} -c`), depth);
      return;
    }
    let fileTok;
    for (let m = 0; m < ops.length; m++) {
      if (SHELL_VALUE_FLAGS.has(ops[m].text)) { m++; continue; }
      if (!ops[m].text.startsWith('-')) { fileTok = ops[m]; break; }
    }
    if (fileTok) {
      if (fileTok.procsub !== undefined) {
        const src = reconstructedScript(firstSegmentWords(fileTok.procsub));
        if (src) this.body(src.text, src.subs, via.concat(`${head} <()`), depth);
      }
      return; // script from a file: stated residual
    }
    for (const h of ctx.heredocs) this.body(h.text, [], via.concat(`${head} <<`), depth);
    for (const hs of ctx.hereStrings) this.body(hs.text, hs.subs, via.concat(`${head} <<<`), depth);
    // stdin piped from the preceding segment, when that segment is an echo / printf.
    let p = ctx.s - 1;
    while (p >= 0 && !ctx.segWords(p).length) p--;
    if (p < 0) return;
    let op;
    for (let q = p; q < ctx.s; q++) {
      const text = ctx.sepAfter.get(q);
      if (text !== undefined && !GROUPING_SEPS.has(text)) op = text;
    }
    if (op !== '|' && op !== '|&') return;
    const src = reconstructedScript(ctx.segWords(p));
    if (src) this.body(src.text, src.subs, via.concat(`| ${head}`), depth);
  }

  xargs(ops, via, depth) {
    let m = 0;
    while (m < ops.length) {
      const x = ops[m].text;
      if (XARGS_VALUE_FLAGS.has(x) || x === '--arg-file' || x === '--delimiter' || x === '--max-args' ||
          x === '--max-procs' || x === '--max-lines' || x === '--replace' || x === '--eof') { m += 2; continue; }
      if (x === '--') { m++; break; }
      if (x.startsWith('-')) { m++; continue; }
      break;
    }
    const sub = ops.slice(m);
    if (!sub.length) return;
    this.markers.add('xargs');
    this.command(sub, emptyCtx(), via.concat('xargs'), depth + 1, false);
  }

  findExec(ops, via, depth) {
    for (let m = 0; m < ops.length; m++) {
      if (!FIND_EXEC.has(ops[m].text)) continue;
      let e = m + 1;
      while (e < ops.length && ops[e].text !== ';' && ops[e].text !== '+') e++;
      const sub = ops.slice(m + 1, e);
      if (sub.length) {
        this.markers.add('find-exec');
        this.command(sub, emptyCtx(), via.concat(`find ${ops[m].text}`), depth + 1, false);
      }
      m = e;
    }
  }
}

function emptyCtx() {
  return { heredocs: [], hereStrings: [], s: 0, bySeg: new Map(), sepAfter: new Map(), segWords: () => [] };
}

function extractCommands(str) {
  const ex = new Extractor();
  ex.walk(String(str), [], 0, false);
  return { commands: ex.commands, opaque: ex.opaque, markers: ex.markers };
}

module.exports = { extractCommands, stripPrefixes };

// CLI: the command on stdin → for each extracted command, `<argc>\0<word>\0…`. Consumed by
// dhx/dhx-git-destructive-guard.sh (NUL-delimited so a word may hold spaces or newlines).
// Exit 0 on success; any throw exits 3 so the caller can fall back.
if (require.main === module) {
  let input = '';
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', (c) => { input += c; });
  process.stdin.on('end', () => {
    try {
      const { commands } = extractCommands(input);
      let out = '';
      for (const c of commands) out += `${c.words.length}\0${c.words.map((x) => `${x}\0`).join('')}`;
      process.stdout.write(out);
    } catch (e) {
      process.stderr.write(`shell-commands: ${e && e.message}\n`);
      process.exit(3);
    }
  });
}
