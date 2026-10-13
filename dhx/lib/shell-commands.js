// shell-commands.js — the simple commands a Bash command string will actually EXECUTE.
//
// Built on the shared tokenizer (./shell-tokenize.js, vendored from GSD). Consumers:
//   - ./deny-rules.js — the deny re-evaluator hosted in dhx/dhx-key-read-guard.js;
//   - dhx/dhx-git-destructive-guard.sh — through the CLI at the bottom of this file.
//   - dhx/dhx-bash-scope-guard.py — through the same CLI, `--json`.
//   - dhx-plugin/plugins/dhx/hooks/pre-tool-use-gh-issue-write.sh — through the same CLI, `--json`;
//     it treats `via` 'xargs' / 'find …' (arguments appended at runtime) and a `via` naming a
//     resolved `$NAME` head as not-fully-known. A NEW unwrap that appends arguments or turns one
//     written command into several non-`alt` commands must be added to that hook's verdict too.
//
// extractCommands(str, opts?) → { commands: [{ words, via, scope, alt?, unresolvedAt?, subst?, unknown?, revParse?, out?, dups? }], opaque, markers, redirects }
// `subst`: the indices of the words that held a `$( )`, backtick or `<( )` substitution in an
// unquoted or double-quoted part (a single-quoted part never holds one; the word's first quote
// style is irrelevant, so `'--'$(printf force)` is marked); the word's text keeps only the
// literal parts around it (`$(pwd)/x` reads `/x`), so a consumer that judges a word's value must
// treat these as unknown. Absent when none does.
// `unknown` (2026-10-09): the sorted indices of every word whose value is not knowable at hook
// time — every `subst` index; in a body form, every word expandWord reports unknown (the first of
// them is `unresolvedAt`); at top level, where nothing is filled in (without fillTopLevel), every
// word holding an expanding `$`; with fillTopLevel, top-level words are judged as body words are.
// A consumer that judges a word's value (a flag test, a path test) treats these as completed at
// run time. Absent when empty.
// EXTRACTOR OPTIONS (2026-10-10), all off by default; only the CLI under `--scoped` (the git
// guard) sets them, so deny-rules.js, the scope guard, gh-issue-write, the shell oracle and the
// inner `extractCommands(sub)` of a file-read check see exactly what they saw before.
//   revParse  a word holding exactly one `git [path globals] rev-parse <path flag>`
//             substitution plus literal text (the git guard reads it on cd / pushd targets) gets
//             a descriptor in `revParse: [{ i, argv, pre, suf, dq }]` (`i` = its index in the
//             EMITTED words), read from the tokenizer's K6 `subPos` splice position, so a suffix
//             (`"$(…)"/sub`) is told from a prefix (`/x"$(…)"`). Grammar and the `-c` exclusion:
//             revParseDescriptor below. The git guard runs that rev-parse (operator ruling R1(i)).
//   fillTopLevel  top-level commands are filled exactly as body commands are (ARGUMENT slots
//             below: argForms / expandWord, alternative forms as `alt`), so `F=--force; git push
//             origin main $F` reads `--force` (operator ruling R2). argForms never fills the
//             head word (a `$NAME` head is judgeHead's, below); positionals stay unknown (no
//             `bash -c` argument list at top level); a filled word still unknown keeps its index.
//   homeKnown a word-LEADING `$HOME` / `${HOME}` with no operator that this string never
//             assigns is left as written and is not unknown by itself, in top-level and body
//             words alike; the rest of the word is still judged, and a non-leading `-$HOME`
//             stays unknown. The git guard expands it (_expand_home).
//   writeInfo (2026-10-13) each `redirects` target record also carries `scope`, `at` and `unknown`
//             (Extractor.redirectRecord below), so dhx/lib/worktree-write-targets.js can resolve
//             it in the directory its shell is in, plus `append` (its operator is `>>`, `N>>` or
//             `&>>`) and, for a redirect in the top-level string only, `span`: [start, end] of its
//             target word in that string (the guard's allowlist masks exactly those characters).
//             Only that CLI sets it.
//   judgeHead (2026-10-11) the COMMAND word is judged as argument words are. On the argForms
//             path word 0 is listed in `subst` / `unknown` when it held a substitution (whole or
//             partial: `$(…)`, a backtick, `x$(…)`) or an expansion left unfilled — unless its
//             last path component is fixed (fixedBasename: `"$(dirname "$0")/deploy.sh"`);
//             `unresolvedAt` never points at it. A `$NAME` / `${NAME}` head (literal suffix
//             allowed) naming same-string literal values is FILLED (fillHead): each value's words
//             replace it, the rest stay as tokenized, and the command is walked again, so
//             wrappers, `bash -c` and `eval` heads unwrap (`G=git; $G reset --hard` reads `git
//             reset --hard`, via `$G`). In a body this replaces resolveHead; where the value may
//             have been spliced in as text (`eval "$S"`) and is not plain words, fillHead takes
//             resolveHead's readings instead (HEAD READINGS below), with the guard's own fill as
//             the in-place reading whenever a reading changes directory and every assignment
//             a reading records rolled back. A body head that stays runtime-built is still listed
//             (head unknown) besides being opaque. The `--json` top-level path already listed word 0.
// `out`: the targets of the command's output redirections (`>`, `>>`, `>|`, `&>`, `2>`, read-write
// `<>`), dequoted, in order; absent when there are none. `>&N`
// duplications are not targets; they are listed, as written (`>&3`, `2>&1`), in `dups`.
// `redirects`: EVERY output redirection in the string, at any depth, as `{ target, head, via }` or
// `{ dup, head, via }` (`head` = the first word of the segment carrying it, '' for none; `via` =
// the unwrap chain of that segment) —
// including those no extracted command carries: on a group or subshell (`{ …; } > f`, `( … ) > f`),
// a loop / `if` / `case` close, a function call, or a bare `exec > f`.
//   words   the command's words, dequoted, after leading `NAME=` assignments (PATH= included)
//           and wrapper commands are stripped — CC 2.1.292's deny-side wrapper table (bundle
//           literal `tkr={env:`) plus time / nohup / timeout / nice / stdbuf.
//   via     the unwrap chain that reached it ([] at top level), e.g. ['bash -c'], ['$()'].
//   scope   the shell it runs in: '0' is the Bash call's own shell; a `( )` subshell, a $( ) /
//           backtick / `<( )`, a pipeline stage and a child shell (bash -c, env -S, xargs,
//           find -exec) each get a child id ('0.3'); eval and `{ }` share their shell. The git
//           guard keys its running `cd` on it, so a `cd` never moves an enclosing shell.
//   alt     set on the second and later filled-in forms of one body command (alternative
//           values of a variable), which are not run one after another.
//   opaque  a body whose command HEAD is built at runtime (`eval "$X"`, `bash -c "$(curl -s u)"`,
//           `bash -c '$CMD x'`): its text cannot be known, so it is reported, never guessed.
//   markers which unwrap kinds occurred: body | xargs | find-exec | path-assign | opaque.
//
// Unwrapped: eval operands; bash/sh/zsh/dash/ksh/su `-c` scripts; env -S, flock -c, script -c
// values; watch's command; a shell's stdin script (heredoc, here-string, piped echo/printf, a
// `<(echo …)` file); wsl / wsl.exe (`-e` words, else a shell body; via `wsl` or `wsl -d NAME`)
// and a root shell with no command, which reads that stdin script (sudo -i / -s, doas -s, bare
// pkexec, bare wsl; via `<head> (stdin shell)`); xargs's sub-command; find -exec/-execdir/-ok/-okdir; every `$( )`,
// backtick and `<( )` substitution, including those in redirect targets and unquoted heredocs.
// Data stays data: quoted words, grep patterns, commit messages, non-shell heredoc bodies,
// comments. RESIDUAL (stated): a script from a FILE (`bash x.sh`, `cat x | bash`, `source x`)
// is not read — no text guard can see a file's content. The same residual covers a body
// spliced from a substitution that only READS files (`eval "$(sed -n … f)"`,
// `B=$(awk … f); eval "$B"`; operator ruling 2026-10-07): every command in it is cat / head /
// tail / sed / awk / grep / rg with a real file operand — a reader fed by stdin, a heredoc,
// /dev/stdin, `-f` / `--pre`, an awk program holding `system` or `|`, or a sed `e` command
// stays opaque (a flag's value such as `head -n 1` is not a file operand) — and the literal
// text around the read is still walked. A pipeline counts when its first stage reads a file
// and every later stage is such a reader (`sed -n … f | grep -v x`).
//
// A body whose $( ) / backtick substitution sits in an outer double-quoted or bare word
// (`bash -c "git push $(echo -f)"`) is OPAQUE: the substitution's output is spliced into the
// body before the inner shell parses it, and the tokenizer does not keep its position. A `$VAR`
// keeps its position, so only a `$` in a command-head slot makes a body opaque — the same
// standard Claude Code applies at top level. A head that starts with `$NAME` / `${NAME}` and
// continues literally (`$T/run.sh`, `${c}t`) is RESOLVED when this same string assigns NAME
// only literals (`NAME=…` on its own, local / export / declare / readonly / typeset, a
// `for NAME in …` list): Claude Code runs each Bash call in a fresh shell, so no earlier call
// can have set it. Every assigned value is walked in its place. `NAME=x cmd` sets NAME only in
// cmd's environment and is not an assignment here. A value from `$( )`, a positional (`$1`,
// `$@`), or a name this string never sets stays opaque.
//
// HEAD READINGS (operator ruling 2026-10-12): bash reads a value in a head's place two ways.
// The shell running the command splits an expansion into words and never parses it (`bash -c
// '$S'`, `eval '$S'`, top level): `G="git; echo"` runs a command named `git;`. A value the OUTER
// shell spliced in before the inner shell parsed the body (`eval "$S"`, `bash -c "$S"`, an
// unquoted heredoc) is parsed as code: `S='git status; git reset --hard'; eval "$S"` resets. The
// extractor knows only whether the body's operand WORD held an expanding `$` (`unexpanded`), so:
// a provably unexpanded body takes the word-split reading (headTokens) alone; elsewhere a value
// that is not plain words (plainValue) also takes the code reading (spliceHead: the value parsed,
// the words after the head kept as tokenized on its last command). The other words are never
// re-joined and re-parsed, so a quoted `-m "x; y"` stays one word. A first word written as an
// assignment or a reserved word is the command's name after expansion (`generated`), judged
// beside the written, stripped reading. When readings are several (or a name has several
// values), each is walked in its own scope; when none changes directory they move back in place.
// When one does, they stay isolated and the reading every consumer saw before runs in place —
// the joined re-walk here, fillHead's own fill under judgeHead — so each consumer's directory
// model is what it was and the readings only add commands. Residuals (briefs): an escaped `\$S`
// beside an expanding `$X` in one operand takes both readings (a false refusal is possible); a
// value that cds INTO a directory is judged where it was before; argument values spliced as code
// (`bash -c "echo $X"`), and writes the assignment table does not model (`read G`, `declare -n`,
// `${G:=x}`, a function body, `source`), are not read.
//
// ARGUMENT slots of a body (operator ruling 2026-10-07): a `$NAME` / `${NAME}` /
// `${NAME:-lit}` naming a same-string literal, and a `bash -c 'body' $0 $1 …` positional, are
// filled in, and each resulting form REPLACES the words as written (via `expanded`), so a flag
// routed through a variable meets the rules. `"$@"` is one word per argument (none without
// arguments); an unquoted empty value vanishes; a purely single-quoted word is literal. A
// MIXED-quote word — one whose first quote style misdescribes an expanding part, read from the
// tokenizer's per-word `expBare` / `expDouble` flags (2026-10-09): `'-'$F`, `""$X` — is unknown;
// a single-first one is not filled in, a double-first one is filled and still unknown. Positionals are
// left unknown when the body can change them (shift / getopts / `set --` or `set` with
// operands / a function definition, read from the script's tokens, not its comments), when the
// script is not single-quoted (the enclosing shell expands it first), or under xargs / find
// -exec (which append arguments). A same-string IFS assignment leaves unquoted words unknown.
// A value still unknown — or one past the 16-form cap — is marked `unresolvedAt`, the index of
// its word, and deny-rules.js refuses it only when a wildcard / prefix rule could still match
// at that position. Residual (stated): xargs `-I {}` / find `{}` placeholders are literal.
// The `fillTopLevel` option (EXTRACTOR OPTIONS) applies the same fill to top-level commands.
//
// The tokenizer splits `&&` `||` `|` `(` `)` everywhere, so `[[ a && b ]]` tests, `name=( … )`
// array literals and `case` arm patterns arrive as several segments; their tails are skipped as
// data here. Inside an array literal or a `[[ ]]` test every word is data, so `case` / `esac`
// there are not keywords; `;;`, `;;&` and the `;&` fall-through all end a case arm, and a nested
// `esac;;` ends its outer arm too. Reserved words that lead a command (if then elif else do
// while until !) are stripped; for / select / case / function clauses run nothing themselves.

'use strict';

const crypto = require('crypto');
const { tokenize, collectSubstitutions } = require('./shell-tokenize.js');

const MAX_DEPTH = 8;
const ASSIGNMENT_RE = /^[A-Za-z_][A-Za-z0-9_]*\+?=/;
const PATH_ASSIGNMENT_RE = /^PATH\+?=/;
const SHELLS = new Set(['bash', 'sh', 'zsh', 'dash', 'ksh', 'su', 'ash', 'mksh', 'hush']);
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
const DECLARE_COMMANDS = new Set(['local', 'export', 'declare', 'readonly', 'typeset']);
// A variable / positional reference inside a word: `${NAME}`, `${NAME:-lit}` / `${NAME-lit}`,
// `$NAME`, `$1`, `$@`, `$*` (and the braced positional forms).
const REF_RE = /\$\{([A-Za-z_][A-Za-z0-9_]*|[0-9@*])(?:(:?[-=])([^}]*))?\}|\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*])/g;
// Any expansion still left in a word after REF_RE substitution.
const LEFT_EXPANSION_RE = /\$[{A-Za-z_0-9@*#?!$-]/;
const MAX_VARIANTS = 16;
// Splits a "$@" / "$*" value into separate words.
const ARG_SEP = '\u0001';
// "$@" with no arguments: zero words, not one empty word.
const NO_WORDS = '\u0002';
// A head that starts with one variable and continues literally: `$T/x.sh`, `${c}t`.
const HEAD_REF_RE = /^\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))([^$`]*)$/;
// Commands that only read: a substitution made of them, with real file operands, is the file residual.
const READERS = new Set(['cat', 'head', 'tail', 'sed', 'awk', 'grep', 'rg']);
// Reader flags that take the NEXT word as their value (so it is not a file operand).
const READER_VALUE_FLAGS = {
  cat: new Set([]),
  head: new Set(['-n', '-c', '--lines', '--bytes']),
  tail: new Set(['-n', '-c', '--lines', '--bytes', '-s', '--sleep-interval', '--pid', '--max-unchanged-stats']),
  grep: new Set(['-e', '-f', '-m', '-A', '-B', '-C', '-d', '-D', '--regexp', '--file', '--max-count',
    '--after-context', '--before-context', '--context', '--label', '--directories', '--devices', '--exclude',
    '--include', '--exclude-dir', '--binary-files', '--group-separator']),
  rg: new Set(['-e', '-f', '-m', '-A', '-B', '-C', '-g', '-t', '-T', '-M', '-j', '-E', '-r', '--regexp', '--file',
    '--max-count', '--after-context', '--before-context', '--context', '--glob', '--iglob', '--type', '--type-not',
    '--type-add', '--max-columns', '--threads', '--encoding', '--replace', '--sort', '--sortr', '--max-depth',
    '--max-filesize', '--pre', '--pre-glob', '--colors', '--context-separator', '--field-match-separator',
    '--path-separator', '--engine', '--dfa-size-limit', '--regex-size-limit']),
  awk: new Set(['-v', '-F', '-f', '--assign', '--field-separator', '--file']),
  sed: new Set(['-e', '-f', '-l', '--expression', '--file', '--line-length']),
};
const SCRIPT_FLAGS = new Set(['-e', '--expression', '--regexp']);
// sed `e` (run a command) as a command or an `s///e` flag.
const SED_EXEC_RE = /(?:^|[;{}\n]|[0-9$\/]\s*)e(?:[\s;}]|$)|s([^\w\s\\])(?:\\.|(?!\1).)*\1(?:\\.|(?!\1).)*\1[A-Za-z0-9]*e/;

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
  // systemd 255: the command goes to the service manager, which runs it as the operator (or
  // --uid); getopt stops at the first operand.
  'systemd-run': new Set(['-H', '-M', '-u', '-p', '-E', '--host', '--machine', '--unit', '--property',
    '--description', '--slice', '--expand-environment', '--service-type', '--uid', '--gid', '--nice',
    '--working-directory', '--setenv', '--path-property', '--socket-property', '--on-active', '--on-boot',
    '--on-startup', '--on-unit-active', '--on-unit-inactive', '--on-calendar', '--timer-property']),
  unshare: new Set(['-R', '-w', '-S', '-G', '--setuid', '--setgid', '--root', '--wd', '--propagation',
    '--setgroups', '--monotonic', '--boottime']),
  nsenter: new Set(['-t', '-S', '-G', '--target', '--setuid', '--setgid']),
  exec: new Set(['-a']),
  command: new Set([]),
  builtin: new Set([]),
  noglob: new Set([]),
  nocorrect: new Set([]),
  stdbuf: new Set(['-i', '-o', '-e', '--input', '--output', '--error']),
  // Not in CC's table (2026-10-07 device-write ruling): a multi-call binary runs its first word;
  // run0 is systemd's sudo (with no command it is a root shell reading stdin).
  busybox: new Set([]),
  toybox: new Set([]),
  run0: new Set(['-u', '--user', '-g', '--group', '-D', '--chdir', '--setenv', '--unit', '-p', '--property',
    '--description', '--slice', '--nice', '--machine']),
};
// Flags whose value is itself a command line (CC `nkr`).
const BODY_FLAGS = {
  env: new Set(['-S', '--split-string']),
  flock: new Set(['-c', '--command']),
  script: new Set(['-c', '--command']),
};
// A word whose value only the running shell knows (`$T`, `${T:-30}`, a `$( )` result, which
// arrives here as empty text). In a wrapper's positional slot it is still that positional:
// `timeout "$T" git push` runs git whatever $T holds.
const runtimeWord = (x) => /[$`]/.test(x) || x === '';

// One positional the wrapper takes before its command (CC `okr`).
const POSITIONAL = {
  chrt: (w) => /^\d+$/.test(w) || runtimeWord(w),
  taskset: (w) => /^(0x[\da-f]+|\d+)$/i.test(w) || runtimeWord(w),
  flock: () => true,
  script: () => true,
};

function baseName(text) {
  const s = text.replace(/[\\/]+$/, '');
  const i = Math.max(s.lastIndexOf('/'), s.lastIndexOf('\\'));
  return i === -1 ? s : s.slice(i + 1);
}

// wsl / wsl.exe (2026-10-07 device-write ruling): `-u root` is a root shell with no password.
// `-e` / `--exec` runs the next words as they are; otherwise (and after `--`) wsl hands the rest to
// the distro's shell as one line — a word holding whitespace stays one double-quoted word — so it
// is a body like `bash -c`, in its own shell scope. `--cd DIR` starts it in DIR. With no command,
// the shell reads its script from stdin (a heredoc, a here-string, a pipe). A management flag
// (`--list`, `--shutdown`, …) is no command. `-d` / `--distribution` / `--system` name the distro,
// carried in the via tag (`wsl -d NAME`): another distro's files are not this host's.
const WSL_VALUE_FLAGS = new Set(['-d', '--distribution', '--distribution-id', '-u', '--user', '--cd', '--shell-type']);
function wslCommand(w, t, pathAssign) {
  let n = 1;
  let exec = false;
  let cd;
  let distro;
  while (n < t.length) {
    const x = t[n];
    if (x === '-e' || x === '--exec') { exec = true; n++; break; }
    if (x === '--') { n++; break; }
    if (WSL_VALUE_FLAGS.has(x)) {
      if (x === '-d' || x === '--distribution' || x === '--distribution-id') distro = t[n + 1] === undefined ? '' : t[n + 1];
      if (x === '--cd') cd = t[n + 1];
      n += 2;
      continue;
    }
    if (x === '--system') { distro = '(system)'; n++; continue; }
    // `wsl ~` (first argument only) starts in the user's home, as `--cd ~` does; options follow.
    if (x === '~' && n === 1) { cd = '~'; n++; continue; }
    if (x.startsWith('-')) return { words: w, pathAssign };
    break;
  }
  const tag = distro === undefined ? 'wsl' : `wsl -d ${distro}`;
  const rest = w.slice(n);
  if (!rest.length) return { words: [{ text: 'sh', subs: [] }], viaTag: `${tag} (stdin shell)`, outer: w, chdir: cd, pathAssign };
  const sq = (x) => `'${x.replace(/'/g, "'\\''")}'`;
  const line = exec ? rest.map((x) => sq(x.text)).join(' ')
    : rest.map((x) => (/[\s"]/.test(x.text) ? `"${x.text.replace(/(["\\])/g, '\\$1')}"` : x.text)).join(' ');
  const body = (cd !== undefined ? `cd ${cdWord(cd)} && ` : '') + line;
  // A shell run with no -c reads the OUTER segment's stdin (`wsl -e sh -s <<EOF`): the heredoc
  // belongs to the wsl segment, so the body walk alone would never see it.
  const inner = stripPrefixes(rest);
  const iw = inner.body === undefined ? inner.words || [] : [];
  const sh = iw.length ? baseName(iw[0].text).toLowerCase() : '';
  const stdinShell = SHELLS.has(sh) && !iw.slice(1).some((x) => DASH_C_RE.test(x.text)) ? { head: sh, ops: iw.slice(1), chdir: cd } : undefined;
  // `outer`: the wsl command itself is still a command (a deny rule may name it).
  return { words: [], body, bodyWord: { text: body, subs: rest.flatMap((x) => x.subs || []) }, bodyVia: tag, stdinShell, outer: w, pathAssign };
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
  if (n >= t.length || !(/^\d+(?:\.\d+)?[smhd]?$/.test(t[n]) || runtimeWord(t[n]))) return -1;
  return n + 1;
}

// bubblewrap 0.9 options and their operand counts (absent = none).
const BWRAP_ARGS = Object.assign(Object.create(null), {
  '--args': 1, '--argv0': 1, '--userns': 1, '--userns2': 1, '--pidns': 1, '--uid': 1, '--gid': 1, '--hostname': 1,
  '--chdir': 1, '--unsetenv': 1, '--lock-file': 1, '--sync-fd': 1, '--remount-ro': 1, '--exec-label': 1,
  '--file-label': 1, '--proc': 1, '--dev': 1, '--tmpfs': 1, '--mqueue': 1, '--dir': 1, '--seccomp': 1,
  '--add-seccomp-fd': 1, '--block-fd': 1, '--userns-block-fd': 1, '--info-fd': 1, '--json-status-fd': 1,
  '--cap-add': 1, '--cap-drop': 1, '--perms': 1, '--size': 1,
  '--setenv': 2, '--bind': 2, '--bind-try': 2, '--dev-bind': 2, '--dev-bind-try': 2, '--ro-bind': 2,
  '--ro-bind-try': 2, '--bind-fd': 2, '--ro-bind-fd': 2, '--file': 2, '--bind-data': 2, '--ro-bind-data': 2,
  '--symlink': 2, '--chmod': 2,
});
// GNU time's long options (getopt_long resolves a unique prefix to one of them).
const TIME_LONG = ['--append', '--format', '--output', '--portability', '--quiet', '--verbose', '--help', '--version'];
// util-linux 2.39 script's long options (getopt_long resolves a unique prefix to one of them).
const SCRIPT_LONG = ['--append', '--command', '--echo', '--return', '--flush', '--force', '--quiet', '--log-in',
  '--log-out', '--log-io', '--log-timing', '--logging-format', '--output-limit', '--timing', '--help', '--version'];
const WRAP_CAPTURE = {
  strace: { '-o': 'out', '--output': 'out' },
  ltrace: { '-o': 'out', '--output': 'out' },
  script: { '-O': 'out', '--log-out': 'out', '-I': 'out', '--log-in': 'out', '-B': 'out', '--log-io': 'out', '-T': 'out', '--log-timing': 'out' },
  sudo: { '-D': 'chdir', '--chdir': 'chdir' },
  run0: { '-D': 'chdir', '--chdir': 'chdir' },
  env: { '-C': 'chdir', '--chdir': 'chdir' },
  'systemd-run': { '--working-directory': 'chdir' },
};
const shq = (x) => `'${x.replace(/'/g, "'\\''")}'`;
// A directory for a `cd` the extractor writes: quoted, except a leading `~` / `~/`, which the
// outer shell (sudo -D ~) or wsl itself (wsl ~, wsl --cd ~) resolves to a home directory.
const cdWord = (x) => (/^~(?:\/|$)/.test(x) ? `~${x.length > 1 ? `/${shq(x.slice(2))}` : ''}` : shq(x));

// Strip leading assignments and wrappers. Returns { words, body, bodyWord, bodyVia, lookup,
// pathAssign }: `body` set when a wrapper's flag value (env -S, flock -c, script -c) or watch's
// command is the real command line.
// `acc.outs` collects files a wrapper itself writes (`strace -o F`, `script F`): the caller records
// them as output redirections.
function stripPrefixes(words, acc = {}) {
  let w = words.slice();
  let pathAssign = false;
  for (;;) {
    // A `generated` word came out of an expansion (readings): bash never reads it as an
    // assignment or a reserved word, so it is the command name.
    while (w.length && ASSIGNMENT_RE.test(w[0].text) && !w[0].generated) {
      if (PATH_ASSIGNMENT_RE.test(w[0].text)) pathAssign = true;
      w = w.slice(1);
    }
    if (!w.length) return { words: w, pathAssign };
    if (LEADING_KEYWORDS.has(w[0].text) && !w[0].generated) { w = w.slice(1); continue; }
    if (CLAUSE_KEYWORDS.has(w[0].text) && !w[0].generated) return { words: [], pathAssign };
    const t = w.map((x) => x.text);
    const head = baseName(t[0]);
    if (head === 'nohup') {
      let n = 1;
      while (n < t.length && t[n] === '--') n++;
      w = w.slice(n);
      continue;
    }
    if (head === 'time') {
      // GNU time's grammar (getopt "+af:o:pqvV"), which also covers bash's keyword (`-p`, `--`): a
      // path, a quoted or escaped `time`, or one after an assignment or wrapper is the binary, and
      // the tokenizer cannot see every spelling. The keyword with another option (`time -v x`)
      // runs a command named `-v` and fails; reading x there errs toward judging it (oracle full
      // pass 2026-10-08: 40 real `/usr/bin/time -v CMD` / `-f FMT CMD` calls hid CMD).
      let n = 1;
      for (; n < t.length; n++) {
        const x = t[n];
        if (x === '--') { n++; break; }
        if (x.startsWith('--')) {
          const eq = x.indexOf('=');
          const given = eq > 0 ? x.slice(0, eq) : x;
          const hits = TIME_LONG.filter((o) => o.startsWith(given));
          const name = TIME_LONG.includes(given) ? given : hits.length === 1 ? hits[0] : given;
          if (name !== '--format' && name !== '--output') continue;
          const v = eq > 0 ? x.slice(eq + 1) : t[n + 1];
          if (name === '--output' && v !== undefined) (acc.outs ||= []).push(v);
          if (eq < 0) n++;
          continue;
        }
        if (!x.startsWith('-') || x === '-') break;
        for (let k = 1; k < x.length; k++) {
          if (x[k] !== 'f' && x[k] !== 'o') continue;
          const v = x.slice(k + 1) || t[n + 1];
          if (x[k] === 'o' && v !== undefined) (acc.outs ||= []).push(v);
          if (k === x.length - 1) n++;
          break;
        }
      }
      w = w.slice(n);
      continue;
    }
    if (head === 'bwrap') {
      // bubblewrap 0.9: every option is `--name` with 0-3 operands; the first other word (or the
      // word after `--`) is the command, run on the host kernel as the operator (oracle full pass
      // 2026-10-08: 13 real `bwrap … -- CMD` jails hid CMD). Mount options remap paths only inside
      // the jail; the command is judged as written, against the outer cwd.
      let n = 1;
      while (n < t.length && t[n].startsWith('--') && t[n] !== '--') n += 1 + (BWRAP_ARGS[t[n]] || 0);
      if (t[n] === '--') n++;
      if (n >= t.length) return { words: [], pathAssign };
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
    if (head.toLowerCase() === 'wsl' || head.toLowerCase() === 'wsl.exe') return wslCommand(w, t, pathAssign);
    const valueFlags = WRAPPERS[head];
    if (!valueFlags) return { words: w, pathAssign };
    const bodyFlags = BODY_FLAGS[head];
    const positional = POSITIONAL[head];
    let n = 1;
    let tookPositional = false;
    let shellOpt = false;   // sudo -i / -s / --login / --shell, doas -s: a root shell reading stdin
    const shellLetters = head === 'sudo' ? 'is' : head === 'doas' ? 's' : '';
    const capture = WRAP_CAPTURE[head] || {};
    if (head === 'script') {
      // script [options] [file] is util-linux getopt_long, which permutes: an option anywhere
      // before `--` counts, and a value letter takes the rest of its cluster, else the next word
      // (`-qec CMD FILE`, `-qcCMD`, `-qc CMD -O FILE`; -t's optional value is attached only).
      // Its one positional is the typescript it writes; -O/-I/-B/-T name more files it writes;
      // -c is the command line it runs (oracle full pass 2026-10-08: `-qec CMD FILE` read CMD as
      // the typescript, so FILE was never judged).
      let body = null;
      let typescript = false;
      const out = (v) => { if (v !== undefined) (acc.outs ||= []).push(v); };
      for (let i = 1; i < t.length; i++) {
        const x = t[i];
        if (x === '--') { if (!typescript && i + 1 < t.length) out(t[i + 1]); break; }
        if (x.startsWith('--')) {
          const eq = x.indexOf('=');
          // getopt_long takes any unique prefix of a long option (`--log-o F` is --log-out F).
          const given = eq > 0 ? x.slice(0, eq) : x;
          const hits = SCRIPT_LONG.filter((o) => o.startsWith(given));
          const name = SCRIPT_LONG.includes(given) ? given : hits.length === 1 ? hits[0] : given;
          if (name !== '--command' && !valueFlags.has(name)) continue;
          const v = eq > 0 ? x.slice(eq + 1) : t[i + 1];
          if (name === '--command' && v !== undefined && body === null) {
            body = eq > 0 ? { text: v, word: { text: v, subs: w[i].subs }, via: '--command' } : { text: v, word: w[i + 1], via: '--command' };
          }
          if (capture[name] === 'out') out(v);
          if (eq < 0) i++;
          continue;
        }
        if (x.startsWith('-') && x !== '-') {
          for (let k = 1; k < x.length; k++) {
            if (x[k] === 't') break;   // -t[FILE]: the rest of the cluster is its value
            if (x[k] !== 'c' && !valueFlags.has(`-${x[k]}`)) continue;
            const rest = x.slice(k + 1);
            const v = rest || t[i + 1];
            if (x[k] === 'c' && v !== undefined && body === null) {
              body = rest ? { text: rest, word: { text: rest, subs: w[i].subs }, via: x.slice(0, k + 1) } : { text: v, word: w[i + 1], via: x };
            }
            if (capture[`-${x[k]}`] === 'out') out(v);
            if (!rest) i++;
            break;
          }
          continue;
        }
        if (!typescript) { out(x); typescript = true; }
      }
      if (body !== null) return { words: [], body: body.text, bodyWord: body.word, bodyVia: `${head} ${body.via}`, pathAssign };
    }
    let chdir;
    const take = (flag, v) => {
      if (v === undefined) return;
      if (capture[flag] === 'out') (acc.outs ||= []).push(v);
      if (capture[flag] === 'chdir') chdir = v;
    };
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
        // flock: a short-flag cluster holding c (`-nc`) also takes the command (script: above).
        if (head === 'flock' && /^-[A-Za-z]*c[A-Za-z]*$/.test(x) && x !== '-c' && n + 1 < t.length) {
          return { words: [], body: t[n + 1], bodyWord: w[n + 1], bodyVia: `${head} ${x}`, pathAssign };
        }
        if (x.length > 2 && x[1] !== '-' && bodyFlags.has(x.slice(0, 2))) {
          return { words: [], body: x.slice(2), bodyWord: { text: x.slice(2), subs: w[n].subs }, bodyVia: `${head} ${x.slice(0, 2)}`, pathAssign };
        }
      }
      if (x.startsWith('-') && x !== '-') {
        if (head === 'command' && /^-[pvV]+$/.test(x) && /[vV]/.test(x)) return { words: [], lookup: true, pathAssign };
        if (!x.startsWith('--') && x.length > 2) {
          // A short-option cluster, getopt-style: a value letter takes the rest of the word, or the
          // next word when it ends the cluster (`sudo -iu root`, `env -iu VAR cmd`).
          let k = 1;
          for (; k < x.length; k++) {
            if (shellLetters.includes(x[k])) shellOpt = true;
            if (valueFlags.has(`-${x[k]}`)) break;
          }
          if (k < x.length) take(`-${x[k]}`, k < x.length - 1 ? x.slice(k + 1) : t[n + 1]);
          n += k === x.length - 1 && n + 1 < t.length ? 2 : 1;
          continue;
        }
        if ((x.length === 2 && shellLetters.includes(x[1])) || (head === 'sudo' && (x === '--login' || x === '--shell'))) shellOpt = true;
        const eqAt = x.indexOf('=');
        if (eqAt > 0) take(x.slice(0, eqAt), x.slice(eqAt + 1));
        else if (valueFlags.has(x)) take(x, t[n + 1]);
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
    if (n >= t.length && (shellOpt || head === 'pkexec' || head === 'run0')) {
      return { words: [{ text: 'sh', subs: [] }], viaTag: `${head} (stdin shell)`, chdir, pathAssign };
    }
    // A wrapper that runs its command in another directory: the command is a body behind a `cd`.
    if (chdir !== undefined && n < t.length) {
      const rest = w.slice(n);
      const body = `cd ${cdWord(chdir)} && ${rest.map((x) => shq(x.text)).join(' ')}`;
      return { words: [], body, bodyWord: { text: body, subs: rest.flatMap((x) => x.subs || []) }, bodyVia: `${head} --chdir`, pathAssign };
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

// True when `words` is a reader command that runs nothing; `needFile` also requires a file
// operand (a later pipeline stage reads the pipe instead).
function readsOnlyFiles(words, needFile) {
  const h = baseName(words[0] || '');
  if (!READERS.has(h)) return false;
  const valueFlags = READER_VALUE_FLAGS[h];
  const scripts = [];
  const ops = [];
  const args = words.slice(1);
  for (let k = 0; k < args.length; k++) {
    const a = args[k];
    if (a === '--') { ops.push(...args.slice(k + 1)); break; }
    if (a.startsWith('-') && a !== '-') {
      const eq = a.indexOf('=');
      const name = eq === -1 ? a : a.slice(0, eq);
      // A script or pattern FILE, or rg's preprocessor command: not a plain read.
      if (h !== 'cat' && h !== 'head' && h !== 'tail' && (name === '-f' || name === '--file' || name === '--pre')) return false;
      if (valueFlags.has(name) && eq === -1) {
        if (SCRIPT_FLAGS.has(name)) scripts.push(args[k + 1] || '');
        k++;
      } else if (eq !== -1 && SCRIPT_FLAGS.has(name)) scripts.push(a.slice(eq + 1));
      continue;
    }
    ops.push(a);
  }
  let files = ops;
  if (h !== 'cat' && h !== 'head' && h !== 'tail' && !scripts.length) {
    scripts.push(ops[0] || '');
    files = ops.slice(1);
  }
  if (needFile && !files.some((f) => f !== '' && f !== '-')) return false;
  if (h === 'awk' && scripts.some((x) => /system|\|/.test(x))) return false;
  if (h === 'sed' && scripts.some((x) => SED_EXEC_RE.test(x))) return false;
  return true;
}

// True when a `bash -c` script can change its own positionals (shift / getopts / `set --` /
// `set` with operands) or defines a function (whose $1 is the function's argument).
function mutatesPositionals(script) {
  let tokens;
  try { ({ tokens } = tokenize(script)); } catch { return true; }
  const segs = new Map();
  const sepAfter = new Map();
  let max = 0;
  for (const t of tokens) {
    if (t.seg > max) max = t.seg;
    if (t.kind === 'sep') sepAfter.set(t.seg, t.text);
    else if (t.kind === 'word') {
      if (!segs.has(t.seg)) segs.set(t.seg, []);
      segs.get(t.seg).push(t.text);
    }
  }
  for (let s = 0; s <= max; s++) {
    const w = segs.get(s) || [];
    let i = 0;
    while (i < w.length && (LEADING_KEYWORDS.has(w[i]) || ASSIGNMENT_RE.test(w[i]))) i++;
    const h = w[i];
    if (h === 'function' || h === 'shift' || h === 'getopts') return true;
    if (w.length && sepAfter.get(s) === '(' && !ARRAY_OPEN_RE.test(w[w.length - 1]) &&
        !(segs.get(s + 1) || []).length && sepAfter.get(s + 1) === ')') return true;
    if (h === 'set') {
      for (let k = i + 1; k < w.length; k++) {
        const a = w[k];
        if (a === '--') return true;
        if (/^[-+][A-Za-z]*o$/.test(a)) { k++; continue; }
        if (!/^[-+]/.test(a)) return true;
      }
    }
  }
  return false;
}

class Extractor {
  // `opts`: { fillTopLevel, homeKnown, revParse }, all off by default (see the header's
  // EXTRACTOR OPTIONS paragraph). Only the CLI under `--scoped` sets them.
  constructor(opts) {
    this.opts = opts || {};
    this.commands = [];
    this.opaque = [];
    this.markers = new Set();
    // NAME → every value this command string assigns it ({ text, subs }). Claude Code runs each
    // Bash call in a fresh shell, so a variable a body reads was set in this same string or
    // comes from the environment; same-string literals are resolved, anything else is opaque.
    this.vars = new Map();
    // `bash -c 'body' $0 $1 …` argument lists, innermost last; `null` = unknown.
    this.positionals = [];
    // `$NAME` heads being resolved (resolveHead), innermost last: a value naming one of them
    // again (`G='$G x'`) would recurse without end.
    this.resolving = [];
    // False while walking a body whose text the OUTER shell expanded before the inner one parsed
    // it (`eval "$S"`, `bash -c "$S x"`, an unquoted heredoc): a `$NAME` there was spliced in as
    // text, so its value is parsed as code (spliceHead). True at top level and in a body handed
    // over unexpanded (a single-quoted script or operand, a quoted heredoc): the shell running
    // the command expands the reference itself and only word-splits the value.
    this.inner = true;
    // spliceHead's pending tail: the words after a spliced head, attached to the last command of
    // the value's parse where its marker word lands (command()).
    this.pendingRest = null;
    this.restSeq = 0;
    // Shell-state scope of the command being walked: '0' is the Bash call's own shell; a
    // subshell / $( ) / pipeline stage / child shell gets a child id ('0.3'). The git guard keys
    // its running `cd` on it.
    this.scope = '0';
    this.scopeSeq = 0;
    this.redirects = [];
  }

  // An output redirection's record. Under the writeInfo option (worktree Bash guard) it also says
  // where the shell opens it: `scope` (the shell, as on commands) and `at` (the index the NEXT
  // extracted command gets, so a consumer replaying `cd` knows which ones came first), and
  // `unknown` (true when any part of the target is completed at run time: a substitution or a
  // `$` expansion — the dequoted text of `"$(pwd)/x"` reads `/x`, which is not the target).
  // `op` is the redirection operator, `word` its target token (both absent for a file a wrapper
  // writes itself, which is neither an append nor at a known place in the string).
  redirectRecord(target, unknown, op, word) {
    if (!this.opts.writeInfo) return { target };
    const rec = { target, scope: this.scope, at: this.commands.length, unknown, append: /^[0-9&]*>>$/.test(op || '') };
    if (word && word.start !== undefined) rec.span = [word.start, word.end];
    return rec;
  }

  newScope() {
    this.scopeSeq += 1;
    return `${this.scope}.${this.scopeSeq}`;
  }

  // A mark of every name's value count, and the rollback to it: values are only ever appended, so
  // truncating each list (and dropping names born after the mark) restores the table in place —
  // callers holding a name's list (fillHead's `vals`) see the restored one.
  varsMark() {
    return new Map([...this.vars].map(([k, v]) => [k, v.length]));
  }

  varsRestore(mark) {
    for (const [k, v] of [...this.vars]) {
      if (!mark.has(k)) this.vars.delete(k);
      else v.length = mark.get(k);
    }
  }

  // `lit`: the assignment word held no expanding `$` (`G='x $Y'`), so a `$` in the value is text.
  assign(name, text, subs, lit) {
    if (!this.vars.has(name)) this.vars.set(name, []);
    this.vars.get(name).push({ text, subs: subs || [], lit: !!lit });
  }

  recordAssignments(words) {
    if (words.length && words[0].generated) return;
    let i = 0;
    while (i < words.length && LEADING_KEYWORDS.has(words[i].text)) i++;
    const w0 = words[i];
    if (w0 && (w0.text === 'for' || w0.text === 'select') && words[i + 2] && words[i + 2].text === 'in' &&
        /^[A-Za-z_][A-Za-z0-9_]*$/.test(words[i + 1].text)) {
      // Each list word as the loop sees it: `for f in "$@"` takes the positionals.
      for (const v of words.slice(i + 3)) {
        for (const a of this.expandWord(v)) {
          if (a.unknown) this.assign(words[i + 1].text, v.text, ['?']);
          else for (const part of a.parts) this.assign(words[i + 1].text, part, v.subs, !v.expBare && !v.expDouble);
        }
      }
      return;
    }
    const first = i;
    while (i < words.length && ASSIGNMENT_SPLIT_RE.test(words[i].text)) i++;
    // `NAME=x cmd` sets NAME in cmd's environment only, not in this shell.
    if (i === words.length) {
      for (let k = first; k < i; k++) {
        const m = ASSIGNMENT_SPLIT_RE.exec(words[k].text);
        this.assign(m[1], m[2], words[k].subs, !words[k].expBare && !words[k].expDouble);
      }
    }
    if (i < words.length && DECLARE_COMMANDS.has(words[i].text)) {
      for (const v of words.slice(i + 1)) {
        const m = ASSIGNMENT_SPLIT_RE.exec(v.text);
        if (m) this.assign(m[1], m[2], v.subs, !v.expBare && !v.expDouble);
      }
    }
  }

  // Every same-string value of a reference, or null when one is not knowable here.
  refValues(name, op, dflt) {
    if (/^[0-9@*]$/.test(name)) {
      const pos = this.positionals.length ? this.positionals[this.positionals.length - 1] : null;
      if (!pos) return null;
      if (name === '@' || name === '*') return [pos.length > 1 ? pos.slice(1).join(ARG_SEP) : NO_WORDS];
      const v = pos[Number(name)];
      return [v === undefined || (v === '' && op && op[0] === ':') ? (op ? dflt : '') : v];
    }
    const vals = this.vars.get(name);
    if (!vals || !vals.length) return op ? [dflt] : null;
    if (vals.some((v) => v.subs.length)) return null;
    return vals.map((v) => (v.text === '' && op && op[0] === ':' ? dflt : v.text));
  }

  // homeKnown, unfilled top level: the word's only expansion is a leading `$HOME` / `${HOME}`
  // this string never assigns (expandWord applies the same rule to filled words).
  homeOnly(x) {
    if (!this.opts.homeKnown || x.quoted === 'single' || mixedExpansion(x) || heldSubstitution(x) || this.vars.has('HOME')) return false;
    const m = /^\$(?:HOME\b|\{HOME\})/.exec(x.text);
    return !!m && !LEFT_EXPANSION_RE.test(x.text.slice(m[0].length));
  }

  // One word with its references filled in: alternatives { parts, unknown, changed }. `parts` is
  // the words it becomes (an unquoted value splits on whitespace and an empty one vanishes; "$@"
  // is one word per argument, none without arguments). `unknown`: some part is not knowable
  // here — a reference with no same-string value, a $( ) result, or a truncated alternative set.
  // A purely single-quoted word is literal and never unknown. A MIXED-quote word (mixedExpansion:
  // its one `quoted` value, the first quote style, misdescribes an expanding part — `'-'$F`,
  // `""$X`) is unknown: a single-first one is not filled in at all (its text stays as written), a
  // double-first one is filled as a double-quoted word and then marked unknown.
  expandWord(x) {
    // `subs` is recorded only from unquoted / double-quoted fragments, so it holds whatever the
    // word's first quote style: `'a'$(b)` held a substitution (see heldSubstitution).
    const sub = (x.subs || []).length > 0;
    const mixed = mixedExpansion(x);
    if (mixed && x.quoted === 'single') return [{ parts: [x.text], unknown: true, changed: false }];
    if (x.quoted === 'single' || !x.text.includes('$')) return [{ parts: [x.text], unknown: sub, changed: false }];
    if ((x.quoted === 'none' || x.expBare) && this.vars.has('IFS')) return [{ parts: [x.text], unknown: true, changed: false }];
    const re = new RegExp(REF_RE.source, 'g');
    let alts = [{ t: '', unknown: false }];
    let changed = false;
    let capped = false;
    let last = 0;
    let m;
    let homeRef = '';
    while ((m = re.exec(x.text))) {
      let vals = this.refValues(m[1] || m[4], m[2], m[3]);
      if (vals !== null) changed = true;
      // homeKnown: a word-LEADING `$HOME` / `${HOME}` with no operator that this string never
      // assigns stays as written and is not unknown by itself (the git guard expands it).
      if (vals === null && this.opts.homeKnown && m.index === 0 && (m[1] || m[4]) === 'HOME' && !m[2]) {
        vals = [m[0]];
        homeRef = m[0];
      }
      const lit = x.text.slice(last, m.index);
      const next = [];
      for (const a of alts) {
        if (vals === null) next.push({ t: a.t + lit + m[0], unknown: true });
        else for (const v of vals) next.push({ t: a.t + lit + v, unknown: a.unknown });
      }
      if (next.length > MAX_VARIANTS) capped = true;
      alts = next.slice(0, MAX_VARIANTS);
      last = re.lastIndex;
    }
    const tail = x.text.slice(last);
    return alts.map((a) => {
      const text = a.t + tail;
      let parts = text.split(ARG_SEP);
      if (x.quoted === 'none') parts = parts.flatMap((p) => p.split(/\s+/)).filter((p) => p !== '');
      parts = parts.filter((p) => p !== NO_WORDS).map((p) => p.split(NO_WORDS).join(''));
      const unknown = a.unknown || sub || capped || mixed || LEFT_EXPANSION_RE.test(homeRef ? text.slice(homeRef.length) : text);
      return { parts, unknown, changed };
    });
  }

  // The words of a body command with its argument references filled in:
  // [{ words, unresolvedAt, changed, subst, unk }]; unresolvedAt indexes the first word not
  // knowable here (deny-rules.js reads it), `unk` every such word (each part of an unknown
  // alternative; a form cut by the 16-form cap gets the index where the cut word starts).
  argForms(w) {
    // judgeHead: the command word is listed like any other word completed at run time.
    // A head whose last path component is fixed (fixedBasename) names a known command whatever
    // its directory prints, so it is not listed: `"$(dirname "$0")/deploy.sh"` is deploy.sh.
    const h = this.opts.judgeHead ? w[0] : null;
    const hSub = !!h && heldSubstitution(h) && !fixedBasename(h);
    const hUnk = hSub || (!!h && (h.expBare || h.expDouble || mixedExpansion(h)) && !this.homeOnly(h) && !fixedBasename(h));
    let forms = [{ words: [w[0].text], at: undefined, subst: hSub ? [0] : [], unk: hUnk ? [0] : [], rp: [] }];
    let changed = false;
    for (let i = 1; i < w.length; i++) {
      const alts = this.expandWord(w[i]);
      if (alts.some((a) => a.changed)) changed = true;
      const sub = heldSubstitution(w[i]);
      // A descriptor word holds no `$`, so it expands to exactly one part at f.words.length.
      const rpd = this.opts.revParse ? revParseDescriptor(w[i]) : null;
      const next = [];
      for (const f of forms) {
        for (const a of alts) {
          const idx = a.parts.map((_, k) => f.words.length + k);
          next.push({
            words: f.words.concat(a.parts), at: f.at === undefined && a.unknown ? f.words.length : f.at, start: f.words.length,
            subst: sub ? f.subst.concat(idx) : f.subst,
            unk: a.unknown ? f.unk.concat(idx.length ? idx : [f.words.length]) : f.unk,
            rp: rpd && a.parts.length === 1 ? f.rp.concat([{ i: f.words.length, ...rpd }]) : f.rp,
          });
        }
      }
      // Forms past the cap are dropped, so the word they came from is unknown.
      if (next.length > MAX_VARIANTS) {
        for (const n of next) {
          if (n.at === undefined) n.at = n.start;
          n.unk = n.unk.concat([n.start]);
        }
      }
      forms = next.slice(0, MAX_VARIANTS);
    }
    return forms.map((f) => ({ words: f.words, unresolvedAt: f.at, changed, subst: f.subst, unk: f.unk, rp: f.rp }));
  }

  // judgeHead, top level and bodies alike: a head that is `$NAME` / `${NAME}`, optionally with a
  // literal suffix (`$T/x.sh`), naming same-string literal values. Each value's words (split as
  // the shell splits an unquoted expansion) replace it, the other words stay as tokenized —
  // never re-joined and re-parsed, so a quoted `-m "a; b"` stays one word — and the command is
  // walked again (wrappers, `bash -c`, `eval` unwrap); a second or later value's first command
  // is an `alt`. Returns false, leaving the head to argForms (which lists it unknown), when a
  // value is not knowable or would not run as written: empty, an assignment or a reserved word
  // (bash recognises neither after expansion), or still expanding; or when the values name
  // different commands. The reference's own quoting comes from the K5 flags (headTokens): a
  // mixed-quote head (`""$G`, `''$G`) is filled like `$G`; a single-quoted `'$G'` (neither flag)
  // is a command literally named `$G` and is never filled.
  fillHead(w, ctx, via, depth, inBody) {
    const x = w[0];
    if (!(x.expBare || x.expDouble) || (x.expBare && x.expDouble) || heldSubstitution(x) || this.vars.has('IFS')) return false;
    // `$NAME`, `${NAME}`, or either with a literal suffix (`$T/x.sh`) holding no whitespace.
    const m = HEAD_REF_RE.exec(x.text);
    if (!m || /\s/.test(m[3])) return false;
    const name = m[1] || m[2];
    const vals = this.vars.get(name);
    if (!vals || !vals.length || vals.length > MAX_VARIANTS || vals.some((v) => v.subs.length)) return false;
    // Possibly spliced in as text by the outer shell (`eval "$S"`) and not plain words: every
    // reading of every value, as alternatives (readings, alternatives).
    if (!this.inner && vals.some((v) => !plainValue(v.text + m[3]))) {
      if (this.resolving.includes(name)) return false;
      this.resolving.push(name);
      // The guard never parsed a value's inside before (its fill was token-only): assignments the
      // readings record there (`S='G=echo'; eval "$S"`) are rolled back, so a later `$G` head is
      // filled from what the guard always saw, never declined as naming different commands.
      const mark = this.varsMark();
      let moved;
      try { moved = this.alternatives(vals.flatMap((v) => this.readings(x, v.text + m[3], v.lit)), w.slice(1), ctx, via.concat(`$${name}`), depth, inBody); } finally { this.resolving.pop(); this.varsRestore(mark); }
      if (!moved) return true;
      // A reading changed directory: the token fill below (or its decline) is the in-place reading
      // the guard saw before this change.
    }
    const forms = vals.map((v) => headTokens(x, v.text + m[3]));
    if (forms.some((f) => !f.length || ASSIGNMENT_SPLIT_RE.test(f[0].text) || LEADING_KEYWORDS.has(f[0].text) ||
        f.some((p) => /[$`]/.test(p.text)))) return false;
    // Values naming DIFFERENT commands (`G=echo` or `G=cd`) are not alternative forms of one
    // command: a consumer reading `alt` as "same command, other value" would drop the cwd the
    // non-cd value leaves in place. Such a head stays unknown.
    if (new Set(forms.map((f) => f[0].text)).size > 1) return false;
    forms.forEach((head, k) => {
      const start = this.commands.length;
      this.command(head.concat(w.slice(1)), ctx, via.concat(`$${name}`), depth + 1, inBody);
      if (k > 0 && this.commands.length > start) this.commands[start].alt = true;
    });
    return true;
  }

  // A body head that is one variable: each same-string literal value is walked in its place,
  // values naming different commands each as its own command (no `alt`). The value's words
  // (headTokens) replace the head and the other words stay as tokenized, so a quoted `-m "x; y"`
  // stays one word and a `bash -c "…"` script stays one script. A value's words are never
  // re-parsed: `G="git; echo"` runs a command named `git;`. One exception keeps the old reading:
  // a leading assignment-shaped or reserved word (`G="A=1 git"`) is stripped as if written,
  // which bash would not do (it runs `A=1`); the stripped reading only adds refusals.
  // Returns false when any value is unknown or names the head again (`G='$G x'`), and the
  // caller reports the body opaque.
  resolveHead(w, ctx, via, depth, inBody) {
    const x = w[0];
    const m = HEAD_REF_RE.exec(x.text);
    if (!m || (x.subs || []).length) return false;
    const name = m[1] || m[2];
    // A same-string IFS assignment changes how the value splits; do not guess.
    if (this.vars.has('IFS')) return false;
    const values = this.vars.get(name);
    if (!values || !values.length || this.resolving.includes(name)) return false;
    // A value read from files is the file residual; the literal values are still walked.
    if (values.some((v) => v.subs.length && !this.fileReadOnly(v.subs))) return false;
    if (values.some((v) => v.subs.length)) this.markers.add('file-residual');
    if (depth + 1 > MAX_DEPTH) {
      this.markers.add('opaque');
      this.opaque.push({ via, text: w.map((t) => t.text).join(' '), reason: 'nesting too deep' });
      return true;
    }
    const alts = values.filter((v) => !v.subs.length).flatMap((v) => this.readings(x, v.text + m[3], v.lit));
    const sub = via.concat(`$${name}`);
    this.resolving.push(name);
    try {
      // A reading changed directory: the reading before this change runs in place (alternatives).
      // It re-walks each value with the other words joined, quoting lost — kept only here, where
      // a directory is at stake, so its directory effects reach every consumer unchanged.
      if (this.alternatives(alts, w.slice(1), ctx, sub, depth, inBody)) {
        const rest = w.slice(1).map((t) => t.text).join(' ');
        for (const v of values) {
          if (v.subs.length) continue;
          const head = v.text + m[3];
          this.walk(rest ? `${head} ${rest}` : head, sub, depth + 1, true);
        }
      }
    } finally { this.resolving.pop(); }
    return true;
  }

  // The readings of one value in a `$NAME` head's place. Word-split, as the shell that runs the
  // command splits an expansion. When the value is not plain words and the body may have reached
  // its shell already expanded (`eval "$S"`, `bash -c "$S"`: this.inner false), also parsed as
  // code, as that shell parses spliced text. Which reading bash takes is decided per reference;
  // the extractor knows only the operand word, so where it cannot tell it keeps both. A first
  // word written as an assignment or a reserved word is a command name after expansion
  // (`generated`); the written reading (stripped) stays beside it.
  readings(x, text, lit) {
    const r = [];
    const toks = headTokens(x, text, lit);
    if (toks.length && (ASSIGNMENT_RE.test(toks[0].text) || LEADING_KEYWORDS.has(toks[0].text) || CLAUSE_KEYWORDS.has(toks[0].text))) {
      r.push({ head: headTokens(x, text, lit).map((t, i) => (i === 0 ? { ...t, generated: true } : t)) });
    }
    r.push({ head: toks });
    if (!this.inner && !plainValue(text)) r.push({ code: text });
    return r;
  }

  // Run the readings of a `$NAME` head (one or several: alternatives, of which one runs). Each is
  // walked in its own scope; when none of them changes its directory (no cd / pushd / popd at its
  // own level) they are moved back into the enclosing scope, where they run in place. A single
  // reading is no exception: its directory may differ from the one each consumer computed before
  // (`G=cd; $G "/a b"` is one target now, two words before). Returns true when one DID change directory:
  // the readings then stay in their own scopes (a cd in one never moves another or what follows),
  // and the caller runs, in place, the reading each consumer saw before this change, so every
  // consumer's directory model — the git guard's candidate set, the deny re-evaluator's command
  // cwds, the scope guard's per-scope cwd — is exactly what it was, and the readings only add
  // commands.
  alternatives(alts, rest, ctx, via, depth, inBody) {
    const one = (a) => {
      if (a.code !== undefined) this.spliceHead(a.code, rest, ctx, via, depth, inBody);
      else this.command(a.head.concat(rest), ctx, via, depth + 1, inBody);
    };
    const parent = this.scope;
    const ranges = [];
    let moved = false;
    for (const a of alts) {
      const scope = this.newScope();
      const start = this.commands.length;
      this.scope = scope;
      try { one(a); } finally { this.scope = parent; }
      ranges.push([start, this.commands.length, scope]);
      if (this.commands.slice(start).some((c) => c.scope === scope && CD_WORDS.has(c.words[0]))) moved = true;
    }
    if (!moved) {
      for (const [start, end, scope] of ranges) {
        for (let k = start; k < end; k++) if (this.commands[k].scope === scope) this.commands[k].scope = parent;
      }
    }
    return moved;
  }

  // A `$NAME` head the outer shell spliced into a body as TEXT (`eval "$S"`, `bash -c "$S x"`),
  // whose value is not plain words: the value is parsed as code, as the inner shell parses it,
  // and the words after the head stay as tokenized: a marker word stands in for them and
  // command() swaps them in on the value's last command (`S=':; git push o'; eval "$S '#' -f"`
  // runs `git push o '#' -f`). A marker that lands in a quote or a heredoc falls back to the
  // joined reading.
  // The value's own references are expanded by the shell parsing it: word-split only (inner).
  spliceHead(text, rest, ctx, via, depth, inBody) {
    const saved = this.inner;
    this.inner = true;
    try {
      if (!rest.length) { this.walk(text, via, depth + 1, true); return; }
      const prev = this.pendingRest;
      // A per-call random marker the value's text does not hold, so no word of the value (quoted,
      // escaped or inside a substitution) can spell it.
      let mark;
      do { mark = `__dhx_rest_${crypto.randomBytes(8).toString('hex')}__`; } while (text.includes(mark));
      const pr = { mark, rest, ctx, used: false, depth: depth + 1 };
      const n = { c: this.commands.length, o: this.opaque.length, r: this.redirects.length, m: new Set(this.markers), v: this.varsMark() };
      this.pendingRest = pr;
      try { this.walk(`${text} ${pr.mark}`, via, depth + 1, true); } finally { this.pendingRest = prev; }
      if (!pr.used) {
        // The marker landed inside a quote, a heredoc or a pattern: drop what that walk listed (the
        // marker is in it) and take the old joined reading.
        this.commands.length = n.c; this.opaque.length = n.o; this.redirects.length = n.r; this.markers = n.m;
        this.varsRestore(n.v);
        this.walk(`${text} ${rest.map((t) => t.text).join(' ')}`, via, depth + 1, true);
      }
    } finally { this.inner = saved; }
  }

  // A body: run it unless its text is not knowable. `subs` are the substitutions the outer
  // shell splices into the body before the inner shell parses it.
  // `child`: the body runs in another shell (bash -c, env -S, …), not this one (eval, trap).
  // `inner`: the body's text reached its shell unexpanded (see this.inner); omitted = expanded.
  body(text, subs, via, depth, child, inner) {
    this.markers.add('body');
    const scope = child ? this.newScope() : this.scope;
    const saved = this.inner;
    this.inner = !!inner;
    try {
      if (subs && subs.length && this.fileReadOnly(subs)) {
        // The spliced output is the file residual; the literal text around it still runs.
        this.markers.add('file-residual');
        this.walk(text, via, depth + 1, true, scope);
        return;
      }
      if (subs && subs.length) {
        this.markers.add('opaque');
        this.opaque.push({ via, text });
        return;
      }
      this.walk(text, via, depth + 1, true, scope);
    } finally { this.inner = saved; }
  }

  // True when every substitution only reads files (see the header's residual).
  fileReadOnly(subs) {
    return subs.every((sub) => {
      if (/<<|<\(|\/dev\/(?:stdin|fd\/)|\/proc\/self\/fd/.test(sub)) return false;
      let e;
      try { e = extractCommands(sub); } catch { return false; }
      if (e.opaque.length || !e.commands.length || ['body', 'xargs', 'find-exec', 'path-assign'].some((k) => e.markers.has(k))) return false;
      // One pipeline (`sed -n … f | grep -v x`): its first stage reads a file, the rest the pipe.
      const pipeline = tokenize(sub).tokens.every((t) => t.kind !== 'sep' || t.text === '|');
      return e.commands.every((c, k) => readsOnlyFiles(c.words, !pipeline || k === 0));
    });
  }

  walk(str, via, depth, inBody, scope) {
    if (depth > MAX_DEPTH) {
      this.markers.add('opaque');
      this.opaque.push({ via, text: str, reason: 'nesting too deep' });
      return;
    }
    const saved = this.scope;
    if (scope !== undefined) this.scope = scope;
    try { this.walkSegments(str, via, depth, inBody); } finally { this.scope = saved; }
  }

  walkSegments(str, via, depth, inBody) {
    // Spans only for the string the caller passed in: every body below it is re-tokenized from
    // decoded text, whose indexes are not positions in that string.
    const { tokens } = tokenize(str, { spans: Boolean(this.opts.writeInfo) && depth === 0 });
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
    // `case w in p1|p2) body ;; … esac`: pattern segments (split on `|` and `)`) are data, and
    // the next arm's patterns follow `;;`, `;;&` or `;&`. The array / test states are checked
    // first: a `case` / `esac` word inside them is data, not a reserved word.
    const state = { inTest: false, inArray: false, caseDepth: 0, expectPattern: false, armEnded: false };
    // `( … )` subshells: a scope stack, with the kind of every open paren so an array literal,
    // a `f()` definition or a case pattern closes without popping a subshell.
    const scopes = [this.scope];
    const parens = [];
    const PIPES = new Set(['|', '|&']);

    for (let s = 0; s <= maxSeg; s++) {
      const base = scopes[scopes.length - 1];
      // A pipeline stage runs in its own subshell.
      this.scope = base;
      if (PIPES.has(sepAfter.get(s)) || (s > 0 && PIPES.has(sepAfter.get(s - 1)))) this.scope = this.newScope();
      const caseSeg = this.segment(s, { bySeg, heredocsBySeg, sepAfter, segWords, via, depth, inBody, state });
      this.scope = base;
      const sep = sepAfter.get(s);
      if (caseSeg) continue;
      if (sep === '(') {
        const w = segWords(s);
        const syntactic = (w.length && ARRAY_OPEN_RE.test(w[w.length - 1].text)) ||
          (w.length && !segWords(s + 1).length && sepAfter.get(s + 1) === ')');
        parens.push(syntactic ? 'syntax' : 'subshell');
        if (!syntactic) scopes.push(this.newScope());
      } else if (sep === ')' && parens.length) {
        if (parens.pop() === 'subshell' && scopes.length > 1) scopes.pop();
      }
    }
  }

  // One segment; returns true when it was a case pattern (its parens are syntax, not subshells).
  segment(s, { bySeg, heredocsBySeg, sepAfter, segWords, via, depth, inBody, state }) {
    const segTokens = bySeg.get(s) || [];
    const heredocs = heredocsBySeg.get(s) || [];
    const words = [];
    const hereStrings = [];
    const outs = [];
    const dups = [];
    let stdinProc;   // `< <(…)`: the segment's stdin is a process substitution
    const firstRedirect = this.redirects.length;
    for (let k = 0; k < segTokens.length; k++) {
      const t = segTokens[k];
      if (t.kind === 'op') {
        if (t.dup) { if (t.text.includes('>')) { dups.push(t.text); this.redirects.push({ dup: t.text }); } continue; }
        const target = segTokens[k + 1];
        // `>& 3` (spaced) is still a duplication of fd 3.
        if (target && target.kind === 'word' && /&$/.test(t.text) && /^(?:\d+-?|-)$/.test(target.text)) {
          k++;
          if (t.text.includes('>')) { dups.push(t.text + target.text); this.redirects.push({ dup: t.text + target.text }); }
          continue;
        }
        if (target && target.kind === 'word') {
          k++;
          this.subs(target, via, depth);
          if (t.text.endsWith('<<<')) hereStrings.push(target);
          else if (!t.read || t.text.endsWith('<>')) { outs.push(target.text); this.redirects.push(this.redirectRecord(target.text, Boolean((target.subs && target.subs.length) || target.expBare || target.expDouble), t.text, target)); }
          else if (/^0?<$/.test(t.text) && target.procsub !== undefined) stdinProc = target.procsub;
        }
        continue;
      }
      this.subs(t, via, depth);
      words.push(t);
    }
    for (let k = firstRedirect; k < this.redirects.length; k++) {
      this.redirects[k].head = words.length ? words[0].text : '';
      this.redirects[k].via = via;
    }
    for (const h of heredocs) {
      if (h.quoted) continue;
      const found = [];
      collectSubstitutions(h.text, found);
      for (const sub of found) this.walk(sub, via.concat('$()'), depth + 1, inBody, this.newScope());
    }
    const sepHere = sepAfter.get(s);
    if (state.armEnded) { state.expectPattern = true; state.armEnded = false; }
    // An arm ends at `;;`, `;;&` and the `;&` fall-through. The tokenizer splits `;&` into `;`
    // plus an EMPTY segment whose separator is `&` (and `;;&` into `;;` plus one); a `;` before
    // an `&>` redirect leaves the op in that next segment, so it is not a fall-through. The
    // spaced `; &` tokenizes like `;&`, but bash rejects it inside a case body (syntax error).
    const fallThrough = sepHere === ';' && !bySeg.has(s + 1) && sepAfter.get(s + 1) === '&';
    if (state.caseDepth > 0 && sepHere !== undefined && (sepHere.startsWith(';;') || fallThrough)) state.armEnded = true;
    const leadIdx = words.findIndex((x) => !LEADING_KEYWORDS.has(x.text));
    const leadText = leadIdx === -1 ? null : words[leadIdx].text;
    // Inside an array literal or a `[[ ]]` test every word is data: bash recognises reserved
    // words only in command position, so a `case` / `esac` there neither opens nor closes a case.
    if (state.inTest) {
      if (words.some((x) => x.text === ']]')) state.inTest = false;
      return false;
    }
    if (state.inArray) {
      if (sepHere === ')') state.inArray = false;
      return false;
    }
    if (state.caseDepth > 0 && leadText === 'esac') {
      state.caseDepth--; state.expectPattern = false;
      // A nested `esac;;` / `esac;&` / `esac;;&` still ends the OUTER arm.
      if (state.caseDepth === 0) state.armEnded = false;
      return false;
    }
    if (state.caseDepth > 0 && state.expectPattern) {
      if (sepHere === ')') state.expectPattern = false;
      return true;
    }
    if (leadText === 'case') {
      state.caseDepth++;
      state.expectPattern = sepHere !== ')';
      return true;
    }
    if (words.length && ARRAY_OPEN_RE.test(words[words.length - 1].text) && sepHere === '(') state.inArray = true;
    if (leadText === '[[' && !words.some((x) => x.text === ']]')) state.inTest = true;
    if (!words.length) return false;
    const ctx = { heredocs, hereStrings, outs, dups, s, bySeg, sepAfter, segWords, stdinProc, heredocsOf: (q) => heredocsBySeg.get(q) || [] };
    this.command(words, ctx, via, depth, inBody);
    return false;
  }

  subs(word, via, depth) {
    if (Array.isArray(word.subs)) for (const sub of word.subs) this.walk(sub, via.concat('$()'), depth + 1, false, this.newScope());
    if (word.procsub !== undefined) this.walk(word.procsub, via.concat('<()'), depth + 1, false, this.newScope());
  }

  command(words, ctx, via, depth, inBody) {
    const pr = this.pendingRest;
    // Only at the value's own parse level: a marker swallowed into a nested body (`bash -c "…`)
    // never matches there, so the walk falls back instead of attaching the tail inside it.
    if (pr && !pr.used && depth === pr.depth && words.length) {
      const last = words[words.length - 1];
      if (last.text === pr.mark && last.quoted === 'none') {
        words = words.slice(0, -1).concat(pr.rest);
        pr.used = true;
        ctx = mergeCtx(ctx, pr.ctx);
      }
    }
    this.recordAssignments(words);
    const acc = {};
    const st = stripPrefixes(words, acc);
    for (const v of acc.outs || []) this.redirects.push({ ...this.redirectRecord(v, /[$`]/.test(v)), head: words.length ? words[0].text : '', via });
    if (st.outer) this.commands.push({ words: st.outer.map((x) => x.text), via, scope: this.scope });
    if (st.viaTag) via = via.concat(st.viaTag);
    if (st.pathAssign) this.markers.add('path-assign');
    if (st.body !== undefined) {
      this.body(st.body, st.bodyWord && st.bodyWord.subs, via.concat(st.bodyVia), depth, true, unexpanded([st.bodyWord]));
      if (st.stdinShell) this.shell(st.stdinShell.head, st.stdinShell.ops, ctx, via.concat(st.bodyVia), depth, st.stdinShell.chdir);
      return;
    }
    if (st.lookup || !st.words.length) return;
    const w = st.words;
    const headText = w[0].text;
    // judgeHead: a `$NAME` head naming same-string literals is filled, at any depth (fillHead).
    if (this.opts.judgeHead && depth < MAX_DEPTH && this.fillHead(w, ctx, via, depth, inBody)) return;
    // A runtime-built head inside a body: the command that will run is not knowable. A head
    // word taken literally from a value (headTokens) is the command's name, `$` and all.
    if (inBody && !w[0].literal && (headText.includes('$') || headText.includes('`') || (headText === '' && (w[0].subs || []).length))) {
      // judgeHead: fillHead already took what it can; resolveHead's policy (each value walked,
      // file-read values skipped) is the library default's.
      if (!this.opts.judgeHead && this.resolveHead(w, ctx, via, depth, inBody)) return;
      this.markers.add('opaque');
      this.opaque.push({ via, text: w.map((x) => x.text).join(' ') });
      // judgeHead: the command is still listed, its head unknown (argForms), so its arguments
      // can be judged; the `--scoped` stream carries no opaque list.
      if (!this.opts.judgeHead) return;
    }
    if (!inBody && !this.opts.fillTopLevel) {
      const entry = { words: w.map((x) => x.text), via, scope: this.scope };
      const subst = w.flatMap((x, i) => (heldSubstitution(x) ? [i] : []));
      if (subst.length) entry.subst = subst;
      // At top level without fillTopLevel nothing is filled in: a word holding an expanding `$`
      // (K5 flags) is unknown too — except, under homeKnown, a word whose only expansion is a
      // leading `$HOME` / `${HOME}` this string never assigns.
      const unknown = indexUnion(subst, w.flatMap((x, i) => ((x.expBare || x.expDouble) && !this.homeOnly(x) ? [i] : [])));
      if (unknown.length) entry.unknown = unknown;
      if (this.opts.revParse) {
        const rp = w.flatMap((x, i) => { const d = revParseDescriptor(x); return d ? [{ i, ...d }] : []; });
        if (rp.length) entry.revParse = rp;
      }
      if (ctx.outs && ctx.outs.length) entry.out = ctx.outs;
      if (ctx.dups && ctx.dups.length) entry.dups = ctx.dups;
      this.commands.push(entry);
    } else {
      // Each filled-in form replaces the words as written; forms after the first are
      // alternatives of one command (`alt`), not commands run one after another. With
      // fillTopLevel (R2, 2026-10-10) top-level commands take this path too; argForms keeps
      // w[0] as written (a `$NAME` head was already taken by fillHead under judgeHead).
      this.argForms(w).forEach((f, k) => {
        const entry = { words: f.words, via: f.changed ? via.concat('expanded') : via, scope: this.scope };
        if (k > 0) entry.alt = true;
        if (f.unresolvedAt !== undefined) entry.unresolvedAt = f.unresolvedAt;
        if (f.subst.length) entry.subst = f.subst;
        const unknown = indexUnion(f.subst, f.unk, f.unresolvedAt === undefined ? [] : [f.unresolvedAt]);
        if (unknown.length) entry.unknown = unknown;
        if (f.rp.length) entry.revParse = f.rp;
        if (ctx.outs && ctx.outs.length) entry.out = ctx.outs;
        if (ctx.dups && ctx.dups.length) entry.dups = ctx.dups;
        this.commands.push(entry);
      });
    }
    const head = baseName(headText).toLowerCase();
    const ops = w.slice(1);

    if (head === 'eval') {
      if (ops.length) this.body(ops.map((x) => x.text).join(' '), ops.flatMap((x) => x.subs || []), via.concat('eval'), depth, false, unexpanded(ops));
      return;
    }
    if (SHELLS.has(head)) { this.shell(head, ops, ctx, via, depth, st.chdir); return; }
    // `trap '<command>' SIG…` runs its first operand as a command string later.
    if (head === 'trap') {
      if (ops.length >= 2 && !ops[0].text.startsWith('-')) this.body(ops[0].text, ops[0].subs, via.concat('trap'), depth, false, unexpanded([ops[0]]));
      return;
    }
    if (head === 'xargs') { this.xargs(ops, via, depth); return; }
    if (head === 'find') this.findExec(ops, via, depth);
  }

  // `chdir`: the shell starts in that directory (sudo -D, wsl --cd): its stdin script runs behind a cd.
  shell(head, ops, ctx, via, depth, chdir) {
    const pre = chdir === undefined ? '' : `cd ${cdWord(chdir)}\n`;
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
      if (script) {
        // xargs / find -exec append their own arguments; a nested double-quoted script is expanded
        // by the enclosing shell first.
        // A mixed-quote script or operand (`'…'$X`) is expanded by the enclosing shell too.
        const known = script.quoted === 'single' && !mixedExpansion(script) && !mutatesPositionals(script.text) &&
          !via.some((v) => v === 'xargs' || v.startsWith('find ')) &&
          ops.slice(m + 1).every((x) => !(x.subs || []).length &&
            ((x.quoted === 'single' && !mixedExpansion(x)) || !x.text.includes('$')));
        this.positionals.push(known ? ops.slice(m + 1).map((x) => x.text) : null);
        try { this.body(script.text, script.subs, via.concat(`${head} -c`), depth, true, unexpanded([script])); } finally { this.positionals.pop(); }
      }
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
        if (src) this.body(src.text, src.subs, via.concat(`${head} <()`), depth, true);
      }
      return; // script from a file: stated residual
    }
    if (ctx.stdinProc !== undefined) {
      const src = reconstructedScript(firstSegmentWords(ctx.stdinProc));
      if (src) this.body(pre + src.text, src.subs, via.concat(`${head} < <()`), depth, true);
    }
    for (const h of ctx.heredocs) this.body(pre + h.text, [], via.concat(`${head} <<`), depth, true, !!h.quoted);
    for (const hs of ctx.hereStrings) this.body(pre + hs.text, hs.subs, via.concat(`${head} <<<`), depth, true, unexpanded([hs]));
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
    if (src) this.body(pre + src.text, src.subs, via.concat(`| ${head}`), depth, true);
    // `cat <<EOF | sh`: a cat with no file operand passes its heredoc on.
    const pw = ctx.segWords(p).map((x) => x.text);
    if (!src && pw.length && baseName(pw[0]) === 'cat' && pw.slice(1).every((x) => x === '-' || x.startsWith('-')) && ctx.heredocsOf) {
      for (const h of ctx.heredocsOf(p)) this.body(pre + h.text, [], via.concat(`cat << | ${head}`), depth, true, !!h.quoted);
    }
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
    const saved = this.scope;
    this.scope = this.newScope();
    try { this.command(sub, emptyCtx(), via.concat('xargs'), depth + 1, false); } finally { this.scope = saved; }
  }

  findExec(ops, via, depth) {
    for (let m = 0; m < ops.length; m++) {
      if (!FIND_EXEC.has(ops[m].text)) continue;
      let e = m + 1;
      while (e < ops.length && ops[e].text !== ';' && ops[e].text !== '+') e++;
      const sub = ops.slice(m + 1, e);
      if (sub.length) {
        this.markers.add('find-exec');
        const saved = this.scope;
        this.scope = this.newScope();
        try { this.command(sub, emptyCtx(), via.concat(`find ${ops[m].text}`), depth + 1, false); } finally { this.scope = saved; }
      }
      m = e;
    }
  }
}

// A word whose text had a `$( )`, backtick or `<( )` spliced out of it (its `text` keeps only the
// literal parts around the substitution). The tokenizer records `subs` only from unquoted and
// double-quoted fragments — single-quoted and ANSI-C text never adds one — so the word's `quoted`
// (its FIRST quote style, one value per word) says nothing about whether it held a substitution:
// `'--'$(printf force)` is single-quoted first and still runs the substitution (2026-10-09).
function heldSubstitution(x) {
  return (x.subs || []).length > 0 || x.procsub !== undefined;
}

const CD_WORDS = new Set(['cd', 'pushd', 'popd']);

// Where a run of cds leaves the directory, as one cd target: an absolute target restarts the
// path, a relative one is appended (`cd /tmp; cd a` → /tmp/a; `cd a; cd b` → a/b, from the
// directory before them). undefined when any step is not a plain literal `cd <dir>` (`cd -`,
// `cd` / `~` home, an option, pushd / popd, a target completed at run time).
// A command's context with the redirections and heredocs of the segment its tail came from.
function mergeCtx(a, b) {
  if (!b) return a;
  const cat = (k) => (a[k] || []).concat(b[k] || []);
  return { ...a, heredocs: cat('heredocs'), hereStrings: cat('hereStrings'), outs: cat('outs'), dups: cat('dups'),
    stdinProc: a.stdinProc !== undefined ? a.stdinProc : b.stdinProc };
}

// True when a value parses as the words whitespace splits it into: no quote, escape, expansion,
// substitution, separator, redirection or other syntax. Parsing such a value as code and
// word-splitting it give the same words.
function plainValue(text) {
  const { tokens } = tokenize(text);
  return tokens.every((t) => t.kind === 'word' && t.quoted === 'none' && !(t.subs || []).length &&
    t.procsub === undefined && !t.expBare && !t.expDouble) &&
    tokens.map((t) => t.text).join(' ') === text.split(/\s+/).filter((p) => p !== '').join(' ');
}

// True when every word reached its shell unexpanded: a real token (not a synthetic body word)
// holding no expanding `$` outside single quotes.
function unexpanded(words) {
  return words.every((x) => x && typeof x.quoted === 'string' && !x.expBare && !x.expDouble);
}

// The words a `$NAME` head's value (suffix appended) becomes in its place, as tokens: split on
// whitespace when the reference is unquoted, one word when it is double-quoted; never re-parsed, so
// `;`, quotes and parens in the value are literal characters. A word still holding `$` keeps
// expanding (the value may have been assigned double-quoted: `G="git $X"`) unless `lit` says the
// assignment held no expansion (`G='git $X'`: bash never re-expands an expanded value); the rest
// are literal (`literal`: text from a value, so a `$` or backtick in it is never an expansion).
//
// Unquoted is read from the tokenizer's K5 flags, never from `quoted` alone: `quoted` is the word's
// FIRST quote style, so `""$G` reads double and `''$G` single although bash splits their `$G`.
// HEAD_REF_RE admits no `$` in the suffix, so the head reference is the word's only expansion:
// `expBare` says it is unquoted, `expDouble` that it is double-quoted (closing review, 2026-10-12:
// `G="dd if=/dev/zero of=/dev/sda"; ""$G` ran dd and was read as one command name).
function headTokens(x, text, lit) {
  const bare = !!x.expBare || (!x.expDouble && x.quoted === 'none');
  const parts = bare ? text.split(/\s+/).filter((p) => p !== '') : [text];
  return parts.map((t) => (!lit && t.includes('$')
    ? { kind: 'word', text: t, quoted: bare ? 'none' : 'double', [bare ? 'expBare' : 'expDouble']: true, seg: x.seg }
    : { kind: 'word', text: t, quoted: 'single', seg: x.seg, literal: true }));
}

// A word whose ONE `quoted` value (its first quote style) misdescribes an expanding part — the
// tokenizer's K5 flags: `expBare`, a `$` from an unquoted fragment; `expDouble`, from a
// double-quoted one. `'-'$F` (single-first, bare `$F`) and `""$X` (double-first, bare `$X`) are
// mixed; a purely single-quoted `'$A'` is not. Fail-closed: it only ever makes a word unknown.
function mixedExpansion(x) {
  return (x.quoted === 'single' && !!(x.expBare || x.expDouble)) || (x.quoted === 'double' && !!x.expBare);
}

// R1(i) (operator ruling 2026-10-10): the git guard EVALUATES a cd / pushd target that is one
// `git [path globals] rev-parse <path flag>` substitution plus literal text. Structural, never a
// regex on raw text: { argv, pre, suf, dq } or null.
//   outer word  exactly one `subs` entry, no `procsub`, no `expBare` / `expDouble`, no `$` left in
//               its text, and a K6 `subPos` entry with `at >= 0`; `pre` / `suf` are its dequoted
//               text before / after that position, `dq` whether the output is word-split.
//   body        tokenize(sub) yields only word tokens (no op, sep or heredoc), none holding a
//               substitution or an expansion; read as literal.
//   grammar     git, then globals from -C <v> / --git-dir <v> / --git-dir=<v> / --work-tree <v> /
//               --work-tree=<v> / --no-pager / -P / --no-optional-locks, then rev-parse, then
//               exactly one of --show-toplevel / --git-dir / --git-common-dir / --absolute-git-dir
//               plus at most one --path-format=absolute, in either order, and nothing else.
// `-c` and every other global are excluded: the guard would otherwise run model-chosen git
// config (core.fsmonitor …) in the hook process. `argv` is the body's words after `git`.
const RP_GLOBALS_ARG = new Set(['-C', '--git-dir', '--work-tree']);
const RP_GLOBALS_FLAG = new Set(['--no-pager', '-P', '--no-optional-locks']);
const RP_PATH_FLAGS = new Set(['--show-toplevel', '--git-dir', '--git-common-dir', '--absolute-git-dir']);
function revParseDescriptor(x) {
  if (!x || !Array.isArray(x.subs) || x.subs.length !== 1 || x.procsub !== undefined || x.expBare || x.expDouble) return null;
  if (!Array.isArray(x.subPos) || x.subPos.length !== 1 || typeof x.text !== 'string' || x.text.includes('$')) return null;
  const { at, dq } = x.subPos[0] || {};
  if (!Number.isInteger(at) || at < 0 || at > x.text.length) return null;
  const sub = x.subs[0];
  if (typeof sub !== 'string' || !sub.includes('rev-parse')) return null;
  let toks;
  try { toks = tokenize(sub).tokens; } catch { return null; }
  if (!toks.length || !toks.every((t) => t.kind === 'word' && !(t.subs || []).length && t.procsub === undefined &&
      !t.expBare && !t.expDouble)) return null;
  const w = toks.map((t) => t.text);
  if (w[0] !== 'git') return null;
  let k = 1;
  while (k < w.length && w[k] !== 'rev-parse') {
    if (RP_GLOBALS_ARG.has(w[k])) { if (k + 1 >= w.length) return null; k += 2; continue; }
    if (RP_GLOBALS_FLAG.has(w[k]) || /^--(?:git-dir|work-tree)=/.test(w[k])) { k++; continue; }
    return null;
  }
  if (w[k] !== 'rev-parse') return null;
  let flags = 0;
  let pf = 0;
  for (const a of w.slice(k + 1)) {
    if (RP_PATH_FLAGS.has(a)) flags++;
    else if (a === '--path-format=absolute') pf++;
    else return null;
  }
  if (flags !== 1 || pf > 1) return null;
  return { argv: w.slice(1), pre: x.text.slice(0, at), suf: x.text.slice(at), dq: dq === true };
}

// judgeHead: true when a command word's LAST PATH COMPONENT is literal whatever its expansions
// print — every expansion sits in double quotes (no word splitting, no globbing) and before the
// word's last literal `/`. `"$(dirname "$0")/deploy.sh"` and `"$D/x.sh"` qualify; an unquoted
// `$(…)/x` does not (its output may split into a `git` word), nor does `"$D/$X"`.
function fixedBasename(x) {
  if (!x || x.quoted === 'single' || x.expBare || x.procsub !== undefined || mixedExpansion(x)) return false;
  const text = x.text || '';
  const slash = text.lastIndexOf('/');
  if (slash < 0 || /[$`]/.test(text.slice(slash + 1)) || text.slice(slash + 1) === '') return false;
  return (x.subPos || []).every((p) => p && p.dq === true && Number.isInteger(p.at) && p.at >= 0 && p.at <= slash);
}

// Sorted unique union of index lists.
function indexUnion(...lists) {
  return [...new Set(lists.flat())].sort((a, b) => a - b);
}

function emptyCtx() {
  return { heredocs: [], hereStrings: [], s: 0, bySeg: new Map(), sepAfter: new Map(), segWords: () => [] };
}

function extractCommands(str, opts) {
  const ex = new Extractor(opts || {});
  ex.walk(String(str), [], 0, false);
  return { commands: ex.commands, opaque: ex.opaque, markers: ex.markers, redirects: ex.redirects };
}

// The `--scoped` stream: per command `<argc>\0<scope>[+][@i,j…[,#<b64>]]\0<word>\0…`. `+` marks
// an alternative form of the previous command; `@i,j…` lists its `unknown` word indices
// (2026-10-09); `,#<b64>` (2026-10-10) is standard base64 of JSON.stringify(c.revParse), only
// inside an `@` list (a descriptor word always held a substitution, so it is always unknown).
function encodeScoped(commands) {
  let out = '';
  for (const c of commands) {
    out += `${c.words.length}\0`;
    let field = `${c.scope || '0'}${c.alt ? '+' : ''}`;
    if (c.unknown && c.unknown.length) {
      field += `@${c.unknown.join(',')}`;
      if (c.revParse && c.revParse.length) field += `,#${Buffer.from(JSON.stringify(c.revParse), 'utf8').toString('base64')}`;
    }
    out += `${field}\0`;
    out += c.words.map((x) => `${x}\0`).join('');
  }
  return out;
}

module.exports = { extractCommands, stripPrefixes, encodeScoped };

// CLI: the command on stdin → for each extracted command, `<argc>\0<word>\0…`; with
// `--scoped`, `<argc>\0<scope>[+][@<i>[,<j>…][,#<b64>]]\0<word>\0…` (encodeScoped: `+` = an
// alternative form of the previous command; `@i,j` = the command's `unknown` word indices,
// 2026-10-09; `,#<b64>` = base64 of the JSON `revParse` descriptors, 2026-10-10, only inside an
// `@` list). `--scoped` extracts with { fillTopLevel, homeKnown, revParse, judgeHead } (EXTRACTOR OPTIONS).
// Everything rides the scope field so the field count never changes: a guard older than this CLI
// sees one odd scope id and still matches every `,i,` exactly (the payload follows a comma, and
// base64 holds no `,`, `@` or `#`; its `+` sits after the `@`, which every guard cuts off before
// reading the alternative marker), and a newer guard reading an older CLI sees no `@` / `#`. Consumed by dhx/dhx-git-destructive-guard.sh with --scoped (NUL-delimited so a word
// may hold spaces or newlines; JSON + base64 keep any `-C <path>` byte-transparent). With `--json`, one JSON object `{ commands: [{ words, via, scope, alt?,
// unresolvedAt?, subst?, unknown? }], opaque }` — consumed by dhx/dhx-bash-scope-guard.py and
// pre-tool-use-gh-issue-write.sh. Exit 0 on success; any throw exits 3 so the caller can fall back.
if (require.main === module) {
  let input = '';
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', (c) => { input += c; });
  process.stdin.on('end', () => {
    try {
      const scoped = process.argv.includes('--scoped');
      if (scoped) {
        process.stdout.write(encodeScoped(extractCommands(input, { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true }).commands));
        return;
      }
      const { commands, opaque } = extractCommands(input);
      if (process.argv.includes('--json')) {
        const pick = ({ words, via, scope, alt, unresolvedAt, subst, unknown }) => ({ words, via, scope, alt, unresolvedAt, subst, unknown });
        process.stdout.write(JSON.stringify({ commands: commands.map(pick), opaque }));
        return;
      }
      let out = '';
      for (const c of commands) {
        out += `${c.words.length}\0`;
        out += c.words.map((x) => `${x}\0`).join('');
      }
      process.stdout.write(out);
    } catch (e) {
      process.stderr.write(`shell-commands: ${e && e.message}\n`);
      process.exit(3);
    }
  });
}
