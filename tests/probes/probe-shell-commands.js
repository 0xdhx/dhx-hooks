#!/usr/bin/env node
// SAFE_FOR_LIVE: yes  (pure in-process unit cells: requires dhx/lib/shell-commands.js and
//   dhx/lib/deny-rules.js and calls them on literal strings; the only file it touches is a
//   mkdtempSync fixture settings.json for the evaluate() cells — never the live settings, and
//   never managed or project settings: DHX_DENY_MANAGED_DIR is a nonexistent path and no
//   CLAUDE_PROJECT_DIR is passed)
//
// probe-shell-commands.js
//
// 1. Invariant: the shared extractor (dhx/lib/shell-commands.js) returns the simple commands
//    that will EXECUTE — wrappers / assignments (PATH= included) stripped; bash -c / sh -c /
//    eval / env -S / xargs / find -exec / shell-stdin bodies unwrapped, and wsl.exe / stdin-fed
//    root shells (sudo -i / -s, doas -s, pkexec, run0) with the files wrappers write and the
//    directory they run in (2026-10-07); $( ) recursed, and a case pattern's `)` never closes
//    a `$( )` (2026-10-08); `case`/`esac` inside an array literal or a `[[ ]]` test are data,
//    and `;&` / `;;&` end a case arm like `;;` (2026-10-08) — while
//    quoted text, grep patterns, commit messages and non-shell heredoc bodies stay data; and a
//    body whose command head is built at runtime is reported OPAQUE. The matcher
//    (dhx/lib/deny-rules.js) reproduces Claude Code's Bash rule shapes (legacy `X:*` prefix,
//    wildcard with the single-trailing-star optional tail, exact, and the `xargs` variant), and
//    evaluate() fails closed on unreadable settings / opaque bodies only for wrapped commands.
// 2. Backs: docs/decisions.md 2026-10-07 deny re-evaluator row; HP-037 rule-shape model.
// 3. Run: node tests/probes/probe-shell-commands.js
'use strict';

const fs = require('fs');
const os = require('os');
const NO_MANAGED = '/nonexistent/dhx-probe-no-managed-settings';
const path = require('path');
// AC-2 (2026-10-31): upper wall-clock bounds and failing child backstops scale by the runner's load factor
// (DHX_PROBE_LOAD_FACTOR, unset on a hand run → the declared bound). Ratio cells (costRatio) are load-cancelling.
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));
const _T20000 = scaled(20000);  // --scoped child backstop: its expiry fails the cell
const _T60000 = scaled(60000);  // costRatio's child backstop: a timeout gives no ratio, which fails the cell

const LIB = process.env.DHX_SHELL_LIB || path.join(__dirname, '..', '..', 'dhx', 'lib');
let sc;
let dr = null;
try { sc = require(path.join(LIB, 'shell-commands.js')); } catch (e) {
  console.log(`FAIL require shell-commands.js: ${e.message}`);
  console.log('0 passed, 1 failed');
  process.exit(1);
}
try { dr = require(path.join(LIB, 'deny-rules.js')); } catch { dr = null; }
// Widest reason line with each fixture root (as given and realpath'd) shortened to /T. The
// deny reasons name the fixture settings path, so raw widths measured the caller's $TMPDIR
// (a 40-char TMPDIR redded both 76-column cells, 2026-10-14). Shortening never lengthens a
// line, so a line long for its own wording still reds.
const widest = (reason, ...roots) => {
  let s = reason;
  const all = [...new Set(roots.flatMap((d) => [d, fs.realpathSync(d)]))].sort((a, b) => b.length - a.length);
  for (const r of all) s = s.split(r).join('/T');
  return Math.max(...s.split('\n').map((l) => l.length));
};

let pass = 0;
let fail = 0;
function ok(label, cond, detail) {
  if (cond) { pass++; console.log(`OK   ${label}`); }
  else { fail++; console.log(`FAIL ${label}${detail ? ` — ${detail}` : ''}`); }
}
const joined = (str) => sc.extractCommands(str).commands.map((c) => c.words.join(' '));
// Same-run cost ratio (2026-10-29). A wall-clock bound on one extraction read 2-3x over under host load
// with the fix in place, so a cost cell times a big input over a small one the regressed code handles
// cheaply (the multiplying dimension cut to 1 %, or the same shape smaller), in one child under a
// timeout: interleaved, best of `reps` each, so load cancels. A small input much quicker than the big
// one is timed as `batch` runs back to back (per run): a 1 ms run slips between preemptions a 100 ms run
// takes, which read 2-3x high at load ~80 (2026-10-29). No ratio (a timeout, a throw) fails the cell.
function costRatio(big, small, opts, { reps = 3, batch = 1, timeout = _T60000 } = {}) {
  const prog = `const sc = require(process.argv[1]);
let s = ''; process.stdin.setEncoding('utf8'); process.stdin.on('data', (c) => { s += c; });
process.stdin.on('end', () => {
  const { big, small, opts, reps, batch } = JSON.parse(s);
  const per = (x, n) => { const t = process.hrtime.bigint(); for (let i = 0; i < n; i++) sc.extractCommands(x, opts); return Number(process.hrtime.bigint() - t) / 1e6 / n; };
  let b = Infinity, m = Infinity;
  for (let k = 0; k < reps; k++) { b = Math.min(b, per(big, 1)); m = Math.min(m, per(small, batch)); }
  console.log(JSON.stringify({ big: b, small: m }));
});`;
  const r = require('child_process').spawnSync(process.execPath, ['-e', prog, path.join(LIB, 'shell-commands.js')],
    { input: JSON.stringify({ big, small, opts, reps, batch }), encoding: 'utf8', timeout, maxBuffer: 1 << 28 });
  let t = null;
  try { t = JSON.parse(r.stdout); } catch { t = null; }
  const ratio = r.status === 0 && t ? t.big / t.small : NaN;
  return { ratio, shown: Number.isNaN(ratio) ? 'none' : ratio.toFixed(1),
    detail: `big ${t ? t.big.toFixed(0) : '-'} ms, small ${t ? t.small.toFixed(1) : '-'} ms, status ${r.status}, signal ${r.signal}${r.stderr ? `, ${r.stderr.slice(0, 200)}` : ''}` };
}
// The CLI's --scoped options (dhx/lib/shell-commands.js, require.main).
const SCOPED = { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true, pathHints: true };

// `want` = commands that must be present; `only` = exact list; `opaque` = expected opaque count.
function cell(label, str, { want = [], only = null, opaque = 0, absent = [] }) {
  let r;
  try { r = sc.extractCommands(str); } catch (e) { ok(label, false, `threw ${e.message}`); return; }
  const got = r.commands.map((c) => c.words.join(' '));
  const miss = want.filter((w) => !got.includes(w));
  const extra = absent.filter((a) => got.includes(a));
  const onlyOk = only === null || JSON.stringify(got) === JSON.stringify(only);
  ok(label, !miss.length && !extra.length && onlyOk && r.opaque.length === opaque,
    `got ${JSON.stringify(got)} opaque=${r.opaque.length}`);
}

console.log('--- wrapped forms unwrap ---');
cell('bash -c body', "bash -c 'git push --force x'", { want: ['git push --force x'] });
cell('sh -c body (double-quoted)', 'sh -c "fakecmdR1 --force x"', { want: ['fakecmdR1 --force x'] });
cell('eval body', "eval 'fakecmdR1 --force x'", { want: ['fakecmdR1 --force x'] });
cell('eval operands concatenated', 'eval fakecmdR1 --force x', { want: ['fakecmdR1 --force x'] });
cell('bash -lc combined flag', "bash -lc 'git push -f'", { want: ['git push -f'] });
cell('nested bash -c in eval', `eval "bash -c 'git push -f'"`, { want: ['git push -f'] });
cell('PATH= prefix stripped', 'PATH=/usr/bin:$PATH npm i gsd-core', { only: ['npm i gsd-core'] });
cell('ordinary VAR= stripped', 'FOO=1 BAR=2 git push -f', { only: ['git push -f'] });
cell('env with assignment', 'env FOO=1 git push -f', { only: ['git push -f'] });
cell('env -i -u X', 'env -i -u HOME git push -f', { only: ['git push -f'] });
cell('env -S split string', "env -S 'git push -f origin'", { want: ['git push -f origin'] });
cell('command wrapper', 'command git push -f', { only: ['git push -f'] });
cell('command -v is a lookup', 'command -v git', { only: [] });
cell('timeout DURATION', 'timeout 5 git push -f', { only: ['git push -f'] });
// `time` is bash's keyword (only -p) solely as an unquoted command-position word; a path, a quoted or
// escaped word, or one after an assignment or wrapper is GNU time (oracle full pass 2026-10-08:
// 40 real `/usr/bin/time -v CMD` / `-f FMT CMD` calls hid CMD).
cell('/usr/bin/time -v CMD', '/usr/bin/time -v fakecmdR5 --force x', { only: ['fakecmdR5 --force x'] });
cell('/usr/bin/time -f FMT CMD', '/usr/bin/time -f "wall=%es" fakecmdR5 x', { only: ['fakecmdR5 x'] });
cell('command time -v CMD', 'command time -v fakecmdR5 x', { only: ['fakecmdR5 x'] });
cell('quoted "time" is the binary', '"time" -o /tmp/t fakecmdR5 x', { only: ['fakecmdR5 x'] });
cell('escaped \\time is the binary', '\\time -vf %e fakecmdR5 x', { only: ['fakecmdR5 x'] });
cell('env time --format=FMT CMD', 'env time --format=%e fakecmdR5 x', { only: ['fakecmdR5 x'] });
cell('time after an assignment is the binary', 'FOO=1 time -v fakecmdR5 x', { only: ['fakecmdR5 x'] });
// bwrap runs its command on the host's kernel with the operator's identity; options take 0-3
// operands (oracle full pass 2026-10-08: 13 real `bwrap … -- CMD` jails hid CMD).
cell('bwrap OPTIONS -- CMD', 'bwrap --ro-bind / / --dev /dev --unshare-net -- fakecmdR6 --force x', { want: ['fakecmdR6 --force x'] });
cell('bwrap CMD without --', 'bwrap --bind /a /b --setenv HOME /h --die-with-parent fakecmdR6 x', { want: ['fakecmdR6 x'] });
cell('bwrap two-operand --chmod and one-operand --perms', 'bwrap --chmod 0755 /x --perms 0644 --tmpfs /t fakecmdR6 x', { want: ['fakecmdR6 x'] });
cell('bwrap bash -c body', "bwrap --ro-bind / / -- bash -c 'fakecmdR6 --force x'", { want: ['fakecmdR6 --force x'] });
// systemd-run hands its command to the service manager (oracle full pass 2026-10-08: real
// `systemd-run --user --wait --pipe … CMD` calls left CMD unjudged; the oracle saw it only as an
// `over` head, since the manager, not the string, runs the payload).
cell('systemd-run --user --wait --pipe -q CMD', 'systemd-run --user --wait --pipe -q fakecmdR7 --force x', { only: ['fakecmdR7 --force x'] });
cell('systemd-run -p NAME=VALUE --unit U CMD', 'systemd-run --user -p MemoryMax=1G --unit u1 --collect fakecmdR7 x', { only: ['fakecmdR7 x'] });
cell('systemd-run --slice=S --scope bash -c', "systemd-run --user --scope --slice=bench.slice bash -c 'fakecmdR7 --force x'", { want: ['fakecmdR7 --force x'] });
cell('systemd-run -E clustered value', 'systemd-run -qE A=1 -- fakecmdR7 x', { only: ['fakecmdR7 x'] });
cell('time keyword -p (control)', 'time -p fakecmdR5 x', { only: ['fakecmdR5 x'] });
// The keyword with another option runs a command named `-v` and fails; judging x there is the
// deliberate over-read (the tokenizer cannot tell every binary spelling from the keyword).
cell('time keyword with -v: x is judged (stated over-read)', '! time -v fakecmdR5 x', { only: ['fakecmdR5 x'] });
cell('timeout -k flag', 'timeout -k 2 30s git push -f', { only: ['git push -f'] });
// A DURATION / priority / mask known only at runtime is still that positional (shell oracle,
// 2026-10-08: `timeout "$CODEX_REVIEW_TIMEOUT_BG" codex exec …` in the 60-day corpus hid codex).
cell('timeout runtime DURATION', 'timeout "$T" git push -f', { only: ['git push -f'] });
cell('timeout unquoted runtime DURATION', 'timeout $T git push -f', { only: ['git push -f'] });
cell('timeout ${T:-30} DURATION', 'timeout ${T:-30} git push -f', { only: ['git push -f'] });
cell('timeout -s SIG then runtime DURATION', 'timeout -s KILL "$T" git push -f', { only: ['git push -f'] });
cell('timeout $( ) DURATION', 'timeout "$(cat t)" git push -f', { only: ['cat t', 'git push -f'] });
cell('chrt runtime priority', 'chrt "$P" git push -f', { only: ['git push -f'] });
cell('taskset runtime mask', 'taskset "$M" git push -f', { only: ['git push -f'] });
// ANSI-C quoting: inside `$'…'` a backslash escapes the next character, so `\'` does not close it
// (shell oracle, 2026-10-08: a commit message `$'… it\'s …'` hid every later command). Every
// quote-skipping scanner, and the word is bash's decoded value. `$$'x'` is the PID + a plain 'x'.
cell("ANSI-C escaped quote, then a command", "echo $'x\\'y'; git push -f", { only: ["echo x'y", 'git push -f'] });
cell("ANSI-C commit message, then a push", "git commit -m $'it\\'s' && git push --force o", { want: ['git push --force o'] });
cell("ANSI-C escaped quote inside $( )", "x=$(printf $'\\''); git push -f", { want: ['git push -f'] });
cell("ANSI-C escaped quote inside ${ }", "echo ${x:-$'\\''}; git push -f", { want: ['git push -f'] });
cell("ANSI-C heredoc tag", "cat <<$'EOF'\n$(git push -f)\nEOF\ngit status", { want: ['git status'], absent: ['git push -f'] });
cell("ANSI-C heredoc tag inside $( )", "y=$(cat <<$'E'\nbody\nE\n); git push -f", { want: ['git push -f'] });
cell("ANSI-C hex escape spells the command", "$'\\x67it' push -f", { only: ['git push -f'] });
cell('$"…" is its text', 'echo $"hi"; git push -f', { only: ['echo hi', 'git push -f'] });
cell("$$ then a plain quote is not ANSI-C", "echo $$'x\\'; git push -f", { only: ['echo $$x\\', 'git push -f'] });
cell('sudo -u user', 'sudo -u root git push -f', { only: ['git push -f'] });
cell('nice -n', 'nice -n 5 git push -f', { only: ['git push -f'] });
cell('nohup + time', 'nohup time git push -f', { only: ['git push -f'] });
cell('flock lockfile -c body', "flock /tmp/l -c 'git push -f'", { want: ['git push -f'] });
cell('watch body', "watch -n 5 'git push -f'", { want: ['git push -f'] });
cell('subshell + & + chain', '(cd /x && git push -f) & echo done', { only: ['cd /x', 'git push -f', 'echo done'] });
cell('xargs sub-command', 'echo o | xargs git push -f', { want: ['echo o', 'git push -f'] });
cell('xargs -I sh -c', "xargs -I{} sh -c 'git push -f {}'", { want: ['git push -f {}'] });
cell('xargs -0 -n1 env', 'xargs -0 -n 1 env A=1 git push -f', { want: ['git push -f'] });
cell('find -exec', 'find . -name x -exec git push -f \\;', { want: ['git push -f'] });
cell('find -exec sh -c', "find . -exec sh -c 'git push -f' \\;", { want: ['git push -f'] });
cell('$( ) in double quotes', 'echo "x $(git add -A) y"', { want: ['git add -A'] });
cell('backticks', 'echo "`git checkout -b x`"', { want: ['git checkout -b x'] });
cell('assignment-only $( )', 'FOO=$(git add -A)', { only: ['git add -A'] });
cell('procsub', 'diff <(git push -f) b', { want: ['git push -f'] });
cell('bash stdin heredoc', "bash <<'EOF'\ngit push --force\nEOF", { want: ['git push --force'] });
cell('sh here-string', "sh <<< 'git push -f'", { want: ['git push -f'] });
cell('piped echo into bash', "echo 'git push -f' | bash", { want: ['git push -f'] });
cell('bash <(echo …) file mode', "bash <(echo 'git push -f')", { want: ['git push -f'] });
cell('unquoted heredoc $( ) runs', 'cat <<EOF\n$(git add -A)\nEOF', { want: ['git add -A'] });
cell('redirect target $( )', 'echo hi > "$(git add -A)"', { want: ['git add -A'] });
cell('if keyword stripped', 'if git push --force x; then :; fi', { want: ['git push --force x'] });
cell('while/do keywords stripped', 'while true; do git push -f; done', { want: ['git push -f'] });
cell('! negation stripped', '! git push -f', { only: ['git push -f'] });
cell('elif/else stripped', 'if a; then b; elif git push -f; then c; else git reset --hard; fi', { want: ['git push -f', 'git reset --hard'] });
cell('$VAR in operand is determinable', 'bash -c "cd $D && make"', { want: ['cd $D', 'make'], opaque: 0 });

console.log('--- case arms inside $( ) (shell oracle 2026-10-08) ---');
// A case pattern's `)` is pattern syntax, never the close of the `$( )` holding it (bash's
// parse_comsub tracks `case … in … esac`). Before vendor transform K4 the first unbalanced `)`
// closed the span: the quoted form hid the arm's commands, the unquoted and `<( )` forms made them
// ARGUMENTS of the outer command, and the assignment form was right only by spill (plus a bogus
// `esac` command). Shell-oracle corpus case 5b124d1de775495f.
const caseCell = (label, str, want, extra = {}) =>
  cell(label, str, { want, absent: ['esac', ...(extra.absent || [])] });
const CORPUS_5B124D = "cd /home/dhx/repos/<skills-monorepo>\necho \"=== every live upstream-addressed prompt + its verification co-edit ===\"\nfor f in docs/prompts/*.md; do\n  first=$(grep -m1 -vE '^[[:space:]]*$' \"$f\")\n  case \"$first\" in\n    \"/dhx:skills modify upstream\"*|\"/dhx:skills discuss upstream\"*) ;;\n    *) continue ;;\n  esac\n  v=$(grep -oE 'verification/upstream/[a-z]+\\.md|references/claim-audit\\.md' \"$f\" | sort -u | head -1)\n  printf '  %-60s %s\\n' \"$(basename \"$f\" .md)\" \"${v:-—}\"\ndone\necho\necho \"  total live: $(for f in docs/prompts/*.md; do first=$(grep -m1 -vE '^[[:space:]]*$' \"$f\"); case \"$first\" in \"/dhx:skills \"*\" upstream\"*) echo x;; esac; done | wc -l)\"\necho\nbash tests/probe-prompt-closeout.sh 2>&1 | tail -1";
const CASE_REPRO = 'echo "$(case x in x) git push --force;; esac)"';
{
  const got = joined(CASE_REPRO);
  ok('case arm in quoted $( ): the arm runs, no `;; esac` leaks into a word',
    got.includes('git push --force') && !got.includes('esac') && !got.some((c) => c.includes(';; esac')),
    JSON.stringify(got));
}
caseCell('corpus line: the loop inside "$( )" with a case arm', `echo "  total live: $(for f in docs/prompts/*.md; do first=$(grep -m1 -vE '^[[:space:]]*$' "$f"); case "$first" in "/dhx:skills "*" upstream"*) echo x;; esac; done | wc -l)"`,
  ['grep -m1 -vE ^[[:space:]]*$ $f', 'echo x', 'wc -l']);
{
  let got = [];
  try { got = joined(CORPUS_5B124D); } catch (e) { got = [`threw ${e.message}`]; }
  const greps = got.filter((c) => c === 'grep -m1 -vE ^[[:space:]]*$ $f').length;
  ok('corpus case 5b124d1de775495f: echo x, wc -l and both greps (one per loop)',
    got.includes('echo x') && got.includes('wc -l') && greps === 2, `greps=${greps} ${JSON.stringify(got)}`);
}
caseCell('case arm in unquoted $( ): the arm is a command, not echo operands', 'echo $(case x in x) git push --force;; esac)',
  ['git push --force'], { absent: ['echo  git push --force'] });
caseCell('case arm in an assignment $( )', 'x=$(case a in a) rm -rf /tmp/zz;; esac); echo $x', ['rm -rf /tmp/zz', 'echo $x']);
caseCell('case arm in nested quoted $( )', 'echo "$(echo "$(case x in x) git push --force;; esac)")"', ['git push --force']);
caseCell('extglob pattern @(x|y)) (shopt on an earlier line)', 'shopt -s extglob\necho "$(case x in @(x|y)) git push --force;; esac)"',
  ['git push --force']);
caseCell('newline before esac', 'echo "$(case x in\n  x) git push --force\nesac)"', ['git push --force']);
caseCell('`in` on its own line', 'echo "$(case x\nin x) git push --force;; esac)"', ['git push --force']);
caseCell(';& and ;;& arms', 'echo "$(case x in x) true;& y) git push --force;;& *) git status;; esac)"',
  ['true', 'git push --force', 'git status']);
caseCell('several arms with | alternatives', 'echo "$(case x in a) true;; b|c) git push --force;; esac)"', ['true', 'git push --force']);
caseCell('nested case in an arm body', 'echo "$(case a in a) case b in b) git push --force;; esac;; esac)"', ['git push --force']);
caseCell('last arm without ;;', 'echo "$(case x in x) git push --force; esac)"', ['git push --force']);
caseCell('quoted subject and pattern', 'echo "$(case "$v" in "x") git push --force;; esac)"', ['git push --force']);
caseCell('case arm in <( )', 'cat <(case x in x) git push --force;; esac)', ['git push --force']);
caseCell('case in a function body inside $( )', 'x=$(f() { case a in a) git push --force;; esac; }; f); echo $x',
  ['git push --force', 'echo $x']);
// bash reads `x)` and `(x)` alike, and the `(x)` spelling was already right before K4.
function twin(label, s, t) {
  const shape = (str) => JSON.stringify(sc.extractCommands(str).commands.map((c) => [c.words, c.via]));
  let a; let b;
  try { a = shape(s); b = shape(t); } catch (e) { ok(label, false, `threw ${e.message}`); return; }
  ok(label, a === b, `x) ${a}  vs  (x) ${b}`);
}
twin('twin: quoted $( ) reads x) as (x)', CASE_REPRO, 'echo "$(case x in (x) git push --force;; esac)"');
twin('twin: unquoted $( ) reads x) as (x)', 'echo $(case x in x) git push --force;; esac)', 'echo $(case x in (x) git push --force;; esac)');
twin('twin: nested quoted reads x) as (x)', 'echo "$(echo "$(case x in x) git push --force;; esac)")"',
  'echo "$(echo "$(case x in (x) git push --force;; esac)")"');
twin('twin: ;& / ;;& arms read x) as (x)', 'echo "$(case x in x) true;& y) git push --force;;& *) git status;; esac)"',
  'echo "$(case x in (x) true;& (y) git push --force;;& (*) git status;; esac)"');
twin('twin: | alternatives read x) as (x)', 'echo "$(case x in a) true;; b|c) git push --force;; esac)"',
  'echo "$(case x in (a) true;; (b|c) git push --force;; esac)"');
// Controls: `case` that bash does not read as the keyword leaves the `$( )` closing at its first `)`.
cell('control: top-level case', 'case a in a) rm -rf /tmp/zz;; esac', { only: ['rm -rf /tmp/zz'] });
cell('control: (x) pattern in quoted $( )', 'echo "$(case x in (x) git push --force;; esac)"', { want: ['git push --force'] });
cell('control: case as an argument', 'x=$(echo case); git push -f', { want: ['git push -f'] });
cell('control: case x in x as arguments', 'x=$(echo case x in x); git push -f', { want: ['git push -f'] });
cell('control: quoted "case" is not the keyword', 'x=$("case" x in x); git push -f', { want: ['git push -f'] });
cell('control: for case in …', 'x=$(for case in a; do echo $case; done); git push -f', { want: ['git push -f'] });
cell('control: case after a redirection is not the keyword', 'x=$(>/dev/null case x in x); git push -f', { want: ['git push -f'] });
cell('control: an array literal holding case', 'x=$(a=(case x in y); echo ${a[0]}); git push -f', { want: ['git push -f'] });
cell('control: a closed case $( ) then a command', 'echo "$(case x in x) true;; esac)"; git push --force', { want: ['git push --force'] });
cell('control: arithmetic $(( )) then a command', 'echo $((1+2)); git push -f', { want: ['git push -f'] });

console.log('--- case keyword in data, and fall-through arm ends (shell oracle 2026-10-08) ---');
// Inside an array literal or a `[[ ]]` test every word is data, so `case` / `esac` there are not
// reserved words and must not open or close a case. `;&` (and `;;&`) end a case arm like `;;`, so
// the next pattern is never a command; a nested case's `esac;;` still ends the OUTER arm.
// Before the fix a keyword-shaped pattern after `;&` (`[[)`) hid every later command too.
cell('R1 brief repro: case in an array literal', 'a=(case x in y); git push -f', { want: ['git push -f'] });
cell('R2 a=(case)', 'a=(case); git push -f', { want: ['git push -f'] });
cell('R3 a+=(case x in y)', 'a+=(case x in y); git push -f', { want: ['git push -f'] });
cell('R4 declare -a a=(case x in y)', 'declare -a a=(case x in y); git push -f', { want: ['git push -f'] });
cell('R5 array literal holding case, then &&', 'a=(case x in y) && git push -f', { want: ['git push -f'] });
cell('R6 multi-line array literal holding case', 'a=(\ncase x in y\n); git push -f', { want: ['git push -f'] });
cell('R7 brief miss-builtin shape: array literal holding case inside $( )', 'x=$(a=(case x in y); echo ${a[0]}); id',
  { want: ['echo ${a[0]}', 'id'] });
cell('R8 array literal holding case in a function body', 'f() { a=(case x); git push -f; }; f', { want: ['git push -f'] });
cell('R9 array literal holding esac in a case body', 'case x in x) a=(esac); git push -f;; esac', { want: ['git push -f'] });
cell('R10 array literal holding case in a case body', 'case x in x) a=(case x in y); git push -f;; esac', { want: ['git push -f'] });
cell('R11 case inside a [[ ]] test', '[[ a && case ]]; git push -f', { want: ['git push -f'] });
cell('R12 esac inside a [[ ]] test in a case body', 'case x in x) [[ a && esac ]]; git push -f;; esac', { want: ['git push -f'] });
const FALL_X = 'case x in x) true;& y) id;; esac';
cell('R13 ;& ends the arm: the next pattern is not a command', FALL_X, { only: ['true', 'id'] });
cell('R14 ;& ends the arm, (x) spelling', 'case x in (x) true;& (y) id;; esac', { only: ['true', 'id'] });
cell('R15 chained ;& arms', 'case x in x) true;& y) id;& z) uname;; esac', { only: ['true', 'id', 'uname'] });
cell('R16 a newline after ;&', 'case x in x) true;&\ny) id;; esac', { only: ['true', 'id'] });
cell('R17 ;& before | alternatives', 'case x in a|b) true;& c|d) id;; esac', { only: ['true', 'id'] });
cell('R18 a [[ pattern after ;& no longer hides later commands', 'case x in x) true;& [[) id;; esac; git push -f',
  { want: ['id', 'git push -f'], absent: ['[['] });
cell('R19 ;& inside a quoted $( )', 'echo "$(case x in x) true;& y) id;; esac)"', { want: ['true', 'id'], absent: ['y'] });
cell('R20 ;& in a loop', 'for i in a; do case $i in a) true;& b) id;; esac; done', { want: ['true', 'id'], absent: ['b'] });
cell('R21 nested esac;; ends the outer arm', 'case x in x) case y in y) true;; esac;; w) uname;; esac', { only: ['true', 'uname'] });
cell('R22 nested esac;& ends the outer arm', 'case x in x) case y in y) true;& z) id;; esac;& w) uname;; esac',
  { only: ['true', 'id', 'uname'] });
cell('R23 a [[ pattern after a nested esac;; no longer hides later commands',
  'case x in x) case y in y) true;; esac;; [[) id;; esac; git push -f', { want: ['git push -f'], absent: ['[['] });
twin('twin: ;& arms read x) as (x)', FALL_X, 'case x in (x) true;& (y) id;; esac');
// Controls: right before and after the fix.
cell('C1 control: array literal leading with esac', 'a=(esac case); git push -f', { want: ['git push -f'] });
cell('C2 control: case mid-array', 'a=(x case y); git push -f', { want: ['git push -f'] });
cell('C3 control: [0]=case in an array', 'a=([0]=case x); git push -f', { want: ['git push -f'] });
cell('C4 control: array literal then a command word', 'a=(x y) id', { only: ['id'] });
cell('C5 control: ;;& ends the arm', 'case x in x) true;;& y) id;; esac', { only: ['true', 'id'] });
cell('C6 control: ;;& ends the arm, (x) spelling', 'case x in (x) true;;& (y) id;; esac', { only: ['true', 'id'] });
cell('C7 control: a [[ pattern after ;;&', 'case x in x) true;;& [[) id;; esac; git push -f', { want: ['id', 'git push -f'] });
cell('C8 control: ;; arms', 'case x in x) true;; y) id;; esac', { only: ['true', 'id'] });
cell('C9 control: ; before an &> redirect is not a fall-through', 'case x in x) true; &>/dev/null id;; esac',
  { want: ['true', 'id'] });
cell('C10 control: a background & before ;;', 'case x in x) true & ;; y) id;; esac', { only: ['true', 'id'] });
cell('C11 control: a command after esac', 'case x in x) true;; esac; id', { only: ['true', 'id'] });

console.log('--- data stays data ---');
cell('rg pattern', "rg -n 'git push --force' docs/", { only: ['rg -n git push --force docs/'] });
cell('grep alternation pipe in quotes', "grep -E 'x|git checkout -b f' notes.md", { only: ['grep -E x|git checkout -b f notes.md'] });
cell('commit heredoc body', "git commit -F- <<'EOF'\nfix\n\ngit push origin +main\nEOF", { only: ['git commit -F-'] });
cell('runbook heredoc', 'cat > r.md <<EOF\ngit reset --hard\nEOF', { only: ['cat'] });
cell('quoted heredoc $( ) is literal', "cat <<'EOF'\n$(git add -A)\nEOF", { only: ['cat'] });
cell('commit message with ; and |', 'git commit -m "fix parser; update | docs"', { only: ['git commit -m fix parser; update | docs'] });
cell('single-quoted $( ) is literal', "echo '$(git add -A)'", { only: ['echo $(git add -A)'] });
cell('comment', 'ls # git push -f', { only: ['ls'] });
cell('bash file mode is a residual, not opaque', 'bash scripts/x.sh --force', { only: ['bash scripts/x.sh --force'], opaque: 0 });
cell('cat file | bash is a residual', 'cat gen.sh | bash', { only: ['cat gen.sh', 'bash'], opaque: 0 });

console.log('--- opaque bodies ---');
cell('eval "$X"', 'eval "$X"', { opaque: 1 });
cell('eval $cmd', 'eval $cmd', { opaque: 1 });
cell('eval "$(ssh-agent -s)"', 'eval "$(ssh-agent -s)"', { want: ['ssh-agent -s'], opaque: 1 });
cell('bash -c "$(curl -s u)" is opaque', 'bash -c "$(curl -s u)"', { want: ['curl -s u'], opaque: 1 });
cell('bash -c "$(cat f)" is the file residual', 'bash -c "$(cat f)"', { want: ['cat f'], opaque: 0 });
cell('bash -c double-quoted outer $( ) anywhere', 'bash -c "git push $(echo -f)"', { opaque: 1 });
cell("bash -c '$CMD --force' (head var)", "bash -c '$CMD --force'", { opaque: 1 });
cell("sudo $X in body", "bash -c 'sudo $X'", { opaque: 1 });
cell('[[ && ]] inside a body is one test, not two commands', `bash -c '[[ -n "$A" && "$B" != x ]] && echo ok'`, { want: ['echo ok'], opaque: 0 });
cell('[[ =~ (regex|alt) ]] inside a body', "bash -c '[[ $f =~ (^|/)r.out$ ]] && ls'", { want: ['ls'], opaque: 0 });
cell('array literal inside a body', `bash -c 'ov=("$F/a:b" "$G/c"); echo "\${ov[@]}"'`, { opaque: 0 });
cell('$( ) inside [[ ]] still runs', "[[ -n $(git add -A) ]] && echo y", { want: ['git add -A', 'echo y'] });
cell('git push after ]] still seen', "[[ -d x ]] && git push -f", { want: ['git push -f'] });
cell('nested ${A[@]+"${A[@]}"} keeps quoting in sync', `bash -c 'git commit -m "x \${S} (\${D})" -- \${A[@]+"\${A[@]}"}; echo "done (\${D})"'`, { want: ['echo done (${D})'], opaque: 0 });
cell('$( ) inside ${X:-…} runs', 'echo ${X:-$(git add -A)}', { want: ['git add -A'] });
cell('case arm patterns are not commands', `bash -c 'case "$f" in "/a $S"|"/b $S"*) echo one ;; *) echo two ;; esac'`, { want: ['echo one', 'echo two'], opaque: 0 });
cell('case arm body still scanned', "case x in a) git push -f ;; esac", { want: ['git push -f'] });
cell('same-command literal resolves eval "$SMOKE"', `SMOKE='git push --force x'; ( cd /tmp && eval "$SMOKE" )`, { want: ['git push --force x'], opaque: 0 });
cell('same-command literal resolves bash -c "$X"', 'X="ls -la"; bash -c "$X"', { want: ['ls -la'], opaque: 0 });
cell('${NAME} form resolves', "X='git push -f'; eval \"${X}\"", { want: ['git push -f'], opaque: 0 });
cell('local NAME= resolves', "f(){ local X='git push -f'; eval \"$X\"; }; f", { want: ['git push -f'], opaque: 0 });
cell('for-list values resolve', `for c in "git push -f" ls; do eval "$c"; done`, { want: ['git push -f', 'ls'], opaque: 0 });
cell('every assigned value is scanned', `X=ls; X='git push -f'; eval "$X"`, { want: ['ls', 'git push -f'], opaque: 0 });
cell('value from $( ) stays opaque', 'X=$(echo f); eval "$X"', { opaque: 1 });
cell('value read from a file is the file residual', 'X=$(cat f); eval "$X"', { opaque: 0 });
cell('unassigned name stays opaque', 'eval "$NEVER_SET"', { opaque: 1 });
cell('positional stays opaque', `f(){ eval "$1"; }; f 'git push -f'`, { opaque: 1 });
cell('script -qc cluster body', "script -qc 'fakecmdR1 --force x' /dev/null", { want: ['fakecmdR1 --force x'] });
// script is getopt_long: a value letter takes the rest of its cluster, else the next word
// (oracle full pass 2026-10-08: `script -qec CMD FILE` read CMD as the typescript).
cell('script -c attached body', "script -c'fakecmdR3 --force x' /dev/null", { want: ['fakecmdR3 --force x'], absent: ['/dev/null'] });
cell('script -qc attached body', "script -qc'fakecmdR3 --force x' /dev/null", { want: ['fakecmdR3 --force x'], absent: ['/dev/null'] });
cell('script -E VALUE before the command', "script -E never -qc 'fakecmdR3 --force x' /dev/null", { want: ['fakecmdR3 --force x'] });
cell('flock -nc cluster body', "flock -nc 'fakecmdR1 --force x' /tmp/l", { want: ['fakecmdR1 --force x'] });
cell('trap command string', "trap 'fakecmdR1 --force x' EXIT", { want: ['fakecmdR1 --force x'] });
cell('coproc keyword stripped', 'coproc fakecmdR1 --force x', { want: ['fakecmdR1 --force x'] });
cell('same-string IFS makes a resolved head opaque', `IFS=:; X='a:b'; eval "$X"`, { opaque: 1 });
cell('top-level $X head is NOT a body', '$EDITOR file', { only: ['$EDITOR file'], opaque: 0 });

if (dr) {
  console.log('--- output redirection targets (`out`, 2026-10-07) ---');
  {
    const outOf = (str, head) => (sc.extractCommands(str).commands.find((c) => c.words[0] === head) || {}).out;
    const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
    ok('> target recorded', same(outOf('dd if=x > /dev/sda', 'dd'), ['/dev/sda']));
    ok('2> and >> both recorded, in order', same(outOf('dd if=x 2>/tmp/e >> "/tmp/o"', 'dd'), ['/tmp/e', '/tmp/o']));
    ok('&> recorded', same(outOf('dd if=x &> /dev/sdb', 'dd'), ['/dev/sdb']));
    ok('read-write <> recorded', same(outOf('dd if=x 1<>/dev/sda', 'dd'), ['/dev/sda']));
    ok('input < is not an output', outOf('dd if=x < /dev/sda', 'dd') === undefined);
    ok('here-string is not an output', outOf('cat <<< hi', 'cat') === undefined);
    ok('2>&1 duplication is not a target', outOf('dd if=x 2>&1', 'dd') === undefined);
    ok('a redirect belongs to its own command', outOf('dd if=x | od > /tmp/o', 'dd') === undefined && same(outOf('dd if=x | od > /tmp/o', 'od'), ['/tmp/o']));
    ok('inside bash -c', same(outOf('bash -c "dd if=x > /dev/sda"', 'dd'), ['/dev/sda']));
    const dupsOf = (str, head) => (sc.extractCommands(str).commands.find((c) => c.words[0] === head) || {}).dups;
    ok('>&3 recorded in dups', same(dupsOf('dd if=x >&3', 'dd'), ['>&3']));
    ok('2>&1 recorded in dups, not out', same(dupsOf('dd if=x 2>&1', 'dd'), ['2>&1']) && outOf('dd if=x 2>&1', 'dd') === undefined);
    ok('<&3 (input dup) not recorded', dupsOf('dd if=x <&3', 'dd') === undefined);
    // `via` (2026-10-07) is pinned by its own cells below; these keep pinning target / dup / head.
    const red = (str) => JSON.stringify(sc.extractCommands(str).redirects.map(({ via, ...r }) => r));
    const redVia = (str) => JSON.stringify(sc.extractCommands(str).redirects.map((r) => r.via));
    ok('redirects carry their via chain', redVia('bash -c "echo x > /tmp/a"; echo y > /tmp/b') === '[["bash -c"],[]]');
    // wsl / wsl.exe and stdin-fed root shells (2026-10-07 device-write ruling).
    const cv = (str) => sc.extractCommands(str).commands.map((c) => `${c.words.join(' ')} @${c.via.join('>')}`);
    const has = (str, want) => cv(str).includes(want);
    ok('wsl -e: the next words are the command', has('wsl.exe -u root -e tee /dev/sdd', 'tee /dev/sdd @wsl'));
    ok('wsl shell line: the rest is a shell body', has("wsl.exe -u root echo one '&&' echo two", 'echo two @wsl'));
    ok('wsl shell line: a spaced word stays one word', has("wsl.exe sh -c 'id -u; pwd'", 'pwd @wsl>sh -c'));
    ok('wsl -d: the distro rides the via tag', redVia('wsl.exe -d docker-desktop -u root sh -c "echo x > /dev/sdd"') === '[["wsl -d docker-desktop","sh -c"]]');
    ok('wsl -e sh -s: the outer heredoc is its script', has("wsl.exe -u root -e sh -s <<'EOF'\necho x > /dev/sda\nEOF", 'echo x @wsl>sh <<'));
    ok('wsl --cd: the body starts with a cd', has('wsl.exe --cd /dev -e cp img sda', 'cd /dev @wsl'));
    const wc = sc.extractCommands('wsl.exe -e sh -c "cd /dev"; pwd').commands;
    const cdScope = (wc.find((c) => c.words.join(' ') === 'cd /dev') || {}).scope;
    ok('wsl body is its own shell scope', cdScope !== undefined && cdScope !== '0' && wc[wc.length - 1].scope === '0', wc.map((c) => c.scope).join(','));
    ok('bare wsl reads stdin', has('wsl -u root <<EOF\ntee /dev/sda\nEOF', 'tee /dev/sda @wsl (stdin shell)>sh <<'));
    ok('wsl management flag is no command', JSON.stringify(cv('wsl.exe --shutdown')) === '["wsl.exe --shutdown @"]');
    ok('sudo -i reads stdin', has('sudo -i <<EOF\necho x > /dev/sda\nEOF', 'echo x @sudo (stdin shell)>sh <<'));
    ok('sudo -s reads a here-string', has('sudo -s <<< "tee /dev/sda"', 'tee /dev/sda @sudo (stdin shell)>sh <<<'));
    ok('doas -s reads a heredoc', has('doas -s <<EOF\ncp a /dev/sda\nEOF', 'cp a /dev/sda @doas (stdin shell)>sh <<'));
    ok('a pipe into sudo -s is its script', has('echo "tee /dev/sda" | sudo -s', 'tee /dev/sda @sudo (stdin shell)>| sh'));
    ok('sudo with a command is unchanged', JSON.stringify(cv('sudo tee /dev/sda')) === '["tee /dev/sda @"]');
    ok('sudo -iu root: a value letter ends the cluster', JSON.stringify(cv('sudo -iu root tee /dev/sda')) === '["tee /dev/sda @"]');
    ok('env -iu X: the cluster takes the next word', JSON.stringify(cv('env -iu X tee /dev/sda')) === '["tee /dev/sda @"]');
    ok('busybox runs its first word', has("busybox sh -c 'cat img > /dev/sda'", 'cat img @sh -c'));
    ok('cat heredoc piped into a shell is its script', has("cat <<'X' | bash\ntee /dev/sda\nX", 'tee /dev/sda @cat << | bash'));
    ok('bash < <(echo …) reads that script', has("bash < <(echo 'tee /dev/sda')", 'tee /dev/sda @bash < <()'));
    ok('wsl body: a wrapped shell reads the outer stdin', has("echo 'tee /dev/sda' | wsl -u root env bash", 'tee /dev/sda @wsl>| bash'));
    ok('wsl: the outer command is kept', has('wsl.exe -u root -e id', 'wsl.exe -u root -e id @'));
    ok('wsl: a word holding a double quote is quoted', has("wsl -u root echo 'a\"b' ';' tee /dev/sda", 'tee /dev/sda @wsl'));
    ok('strace -o: the file it writes is a redirect', JSON.stringify(sc.extractCommands('strace -o /dev/sda true').redirects.map((r) => r.target)) === '["/dev/sda"]');
    const outs = (s) => JSON.stringify(sc.extractCommands(s).redirects.map((r) => r.target));
    ok('script -qec CMD FILE: the typescript is FILE, not CMD', outs('script -qec true /dev/sda') === '["/dev/sda"]', outs('script -qec true /dev/sda'));
    ok('script -qc CMD -O FILE: an option after the command still writes', outs('script -qc true -O /dev/sda /tmp/t').includes('"/dev/sda"'), outs('script -qc true -O /dev/sda /tmp/t'));
    ok('script --log-out=FILE after the command', outs('script -qc true --log-out=/dev/sda /tmp/t').includes('"/dev/sda"'), outs('script -qc true --log-out=/dev/sda /tmp/t'));
    ok('script --log-o F: a unique long-option prefix is the option', outs('script -qc true --log-o /dev/sda /tmp/t').includes('"/dev/sda"'), outs('script -qc true --log-o /dev/sda /tmp/t'));
    ok('/usr/bin/time -o FILE: the file it writes is a redirect', outs('/usr/bin/time -o /dev/sda true') === '["/dev/sda"]', outs('/usr/bin/time -o /dev/sda true'));
    ok('/usr/bin/time -vo FILE cluster', outs('/usr/bin/time -vo /dev/sda true') === '["/dev/sda"]', outs('/usr/bin/time -vo /dev/sda true'));
    ok('/usr/bin/time --out FILE (unique long prefix)', outs('/usr/bin/time --out /dev/sda true') === '["/dev/sda"]', outs('/usr/bin/time --out /dev/sda true'));
    ok('script -tFILE: -t\'s optional value is attached only', outs('script -tq -c true /dev/sda') === '["/dev/sda"]', outs('script -tq -c true /dev/sda'));
    ok('script -q -c CMD FILE: the typescript is a redirect', JSON.stringify(sc.extractCommands('script -q -c true /dev/sda').redirects.map((r) => r.target)) === '["/dev/sda"]');
    ok('sudo -D DIR CMD: the command runs behind a cd', has('sudo -D /dev tee sda', 'cd /dev @sudo --chdir') && has('sudo -D /dev tee sda', 'tee sda @sudo --chdir'));
    ok('ash is a shell', has("ash -c 'tee /dev/sda'", 'tee /dev/sda @ash -c'));
    ok('run0 with no command reads stdin', has("echo 'tee /dev/sda' | run0", 'tee /dev/sda @run0 (stdin shell)>| sh'));
    ok('redirects: a group close', red('{ dd if=x; } > /dev/sda') === '[{"target":"/dev/sda","head":""}]');
    ok('redirects: a bare exec', red('exec >/dev/sda 2>&1; dd if=x') === '[{"target":"/dev/sda","head":"exec"},{"dup":"2>&1","head":"exec"}]');
    ok('redirects: inside bash -c', red('bash -c "(dd) > /dev/sda"') === '[{"target":"/dev/sda","head":""}]');
    ok('redirects: a loop close carries its keyword', red('for i in 1; do dd; done > /dev/sda') === '[{"target":"/dev/sda","head":"done"}]');
    ok('redirects: an ordinary command carries its head', red('dd | tr > /tmp/x') === '[{"target":"/tmp/x","head":"tr"}]');
    ok('redirects: input is not output', red('dd < /dev/sda') === '[]');
    ok('>& file is one redirect, not a background split', red('dd >& /dev/sda') === '[{"target":"/dev/sda","head":"dd"}]' && joined('dd >& /dev/sda').join('|') === 'dd');
    ok('>& file then && keeps both commands', joined('cmd >& log.txt && next').join('|') === 'cmd|next');
    ok('>&$FD targets a runtime fd', red('dd >&$FD') === '[{"target":"$FD","head":"dd"}]');
    ok('>& 3 (spaced) is a dup', red('dd >& 3') === '[{"dup":">&3","head":"dd"}]');
    ok('>&3- is a dup (fd move)', red('dd >&3-') === '[{"dup":">&3-","head":"dd"}]');
  }

  console.log('--- rule shapes (CC 2.1.292 parser) ---');
  const m = (content, cand) => dr.matchRule(dr.parseRule(content), cand);
  const shape = (content, type) => ok(`parseRule ${content} → ${type}`, dr.parseRule(content).type === type);
  shape('get-shit-done-cc:*', 'prefix');
  shape('git push --force *', 'wildcard');
  shape('rm -rf /', 'exact');
  shape('echo \\*', 'exact');
  const mc = (content, cand, want) => ok(`${content} ${want ? 'matches' : 'misses'} '${cand}'`, m(content, cand) === want);
  mc('git push --force *', 'git push --force', true);
  mc('git push --force *', 'git push --force origin main', true);
  mc('git push --force *', 'git push --force-with-lease', false);
  mc('git reset --hard*', 'git reset --hard', true);
  mc('git reset --hard*', 'git reset --hardly', true);
  mc('git reset --hard*', 'git reset --soft', false);
  mc('npm i *gsd-core*', 'npm i gsd-core', true);
  mc('npm i *gsd-core*', 'npm i -g @opengsd/gsd-core@1', true);
  mc('npm i *gsd-core*', 'npm info gsd-core', false);
  mc('npm ins*gsd-core*', 'npm install gsd-core', true);
  mc('get-shit-done-cc:*', 'get-shit-done-cc', true);
  mc('get-shit-done-cc:*', 'get-shit-done-cc --x', true);
  mc('get-shit-done-cc:*', 'get-shit-done-ccx', false);
  mc('get-shit-done-cc:*', 'xargs get-shit-done-cc', true);
  mc('git push -f *', 'xargs git push -f', true);
  mc('rm -rf /', 'rm -rf /', true);
  mc('rm -rf /', 'rm -rf /tmp', false);
  mc('dd if=*', 'dd if=/dev/zero of=x', true);
  mc('dd if=*', 'echo dd if=x', false);
  mc('mkfs *', 'mkfs', true);
  mc('two * stars *', 'two  stars', false);
  mc('echo \\*', 'echo *', true);
  mc('echo \\*', 'echo x', false);
  mc('ls *', 'lsof', false);
  mc('ls*', 'lsof', true);

  console.log('--- evaluate() ---');
  // Hermetic: no managed settings, no project dir (evaluate() reads both since 2026-10-07).
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-shell-commands-'));
  const settings = path.join(tmp, 'settings.json');
  fs.writeFileSync(settings, JSON.stringify({ permissions: { deny: [
    'Read(./.env*)', 'Bash(git push --force *)', 'Bash(dd if=*)', 'Bash(get-shit-done-cc:*)', 'Bash(rm -rf /)',
  ] } }));
  const empty = path.join(tmp, 'empty.json');
  fs.writeFileSync(empty, JSON.stringify({ permissions: { deny: ['Read(./.env*)'] } }));
  const env = (f) => ({ DHX_DENY_SETTINGS: f, HOME: os.homedir(), DHX_DENY_MANAGED_DIR: NO_MANAGED });
  const ev = (label, f, cmd, code) => {
    let v;
    try { v = dr.evaluate(cmd, env(f)); } catch (e) { ok(label, false, `threw ${e.message}`); return; }
    ok(label, code === null ? v === null : (v !== null && v.code === code), `got ${v ? v.code : 'null'}`);
  };
  ev('rule via bash -c', settings, "bash -c 'git push --force x'", 'rule');
  ev('rule via PATH=', settings, 'PATH=/x:$PATH dd if=/dev/zero of=y', 'rule');
  ev('rule bare (redundant with CC, still denied)', settings, 'dd if=/dev/zero of=y', 'rule');
  ev('quoted --force dequoted', settings, 'git push "--force" origin', 'rule');
  ev('data allowed', settings, "rg 'git push --force' docs/", null);
  ev('commit message allowed', settings, `git commit -m "bash -c 'dd if=/dev/zero'"`, null);
  ev('opaque body denied', settings, 'eval "$X"', 'body-undeterminable');
  ev('resolved variable body hits the rule', settings, `CMD='git push --force o'; eval "$CMD"`, 'rule');
  ev('opaque body, zero Bash rules → allow', empty, 'eval "$X"', null);
  ev('unreadable + wrapped → deny', path.join(tmp, 'missing.json'), "bash -c 'ls'", 'settings-unreadable');
  ev('unreadable + PATH= → deny', path.join(tmp, 'missing.json'), 'PATH=/x ls', 'settings-unreadable');
  ev('unreadable + plain → allow', path.join(tmp, 'missing.json'), 'ls -la', null);
  fs.writeFileSync(path.join(tmp, 'bad.json'), '{not json');
  ev('unparsable + wrapped → deny', path.join(tmp, 'bad.json'), "eval 'ls'", 'settings-unreadable');
  const v = dr.evaluate("bash -c 'git push --force x'", env(settings));
  ok('reason names the rule and the via chain', v && /Bash\(git push --force \*\)/.test(v.reason) && /bash -c/.test(v.reason),
    v && v.reason.split('\n')[0]);
  ok('reason lines fit 76 columns (fixture root as /T)', v && widest(v.reason, tmp) <= 76,
    v && String(widest(v.reason, tmp)));
  fs.rmSync(tmp, { recursive: true, force: true });
} else {
  fail++;
  console.log('FAIL require deny-rules.js');
}

console.log('--- 2026-10-07 rulings: argument values (fork A) and file-read bodies (fork B) ---');
cell('literal assignment fills an argument', "bash -c 'c=--force; git push $c x'", { want: ['git push --force x'] });
cell('${X:-default} with X unassigned', "bash -c 'git push ${F:---force} x'", { want: ['git push --force x'] });
cell('${X:-default} with X empty', "bash -c 'c=; git push ${c:---force} x'", { want: ['git push --force x'] });
cell('positional $1 bound', "bash -c 'git push $1 x' _ --force", { want: ['git push --force x'] });
{
  const r = sc.extractCommands(`bash -c 'git push "$@"' _ --force x`);
  ok('"$@" splits into separate words', r.commands.some((c) => JSON.stringify(c.words) === '["git","push","--force","x"]'),
    JSON.stringify(r.commands.map((c) => c.words)));
  const u = sc.extractCommands(`bash -c 'shift; git push "$1" x' _ --force origin`);
  ok('positionals after shift stay unknown', u.commands.some((c) => c.words[0] === 'git' && c.unresolvedAt === 2),
    JSON.stringify(u.commands));
  const q = sc.extractCommands(`bash -c 'bash -c "git push $1"' _ --force`);
  ok('a double-quoted nested script leaves positionals unknown', q.commands.some((c) => c.words[0] === 'git' && c.unresolvedAt === 2),
    JSON.stringify(q.commands));
  const t = sc.extractCommands(`bash -c 'git push origin "$(git branch --show-current)"'`);
  ok('a $( ) argument is marked unknown at its index', t.commands.some((c) => c.words[0] === 'git' && c.unresolvedAt === 3),
    JSON.stringify(t.commands));
  // `subst` (2026-10-09, read by dhx-bash-scope-guard.py): the words a substitution was spliced out of.
  const sub = (str, head) => (sc.extractCommands(str).commands.find((c) => c.words[0] === head) || {}).subst;
  ok('subst marks a $( ) word at top level', JSON.stringify(sub('rm -rf "$(cat f)"/x y', 'rm')) === '[2]');
  ok('subst marks a backtick word inside $( )', JSON.stringify(sub('echo "$(rm -rf a`ls`b c)"', 'rm')) === '[2]');
  ok('subst marks a $( ) word in a body form', JSON.stringify(sub("bash -c 'rm -rf $(pwd)/build c'", 'rm')) === '[2]');
  ok('subst marks a <( ) word', JSON.stringify(sub('diff <(ls a) b', 'diff')) === '[1]');
  ok('subst is absent without a substitution', sub("bash -c 'X=/q; rm -rf $X'", 'rm') === undefined);
  ok('single-quoted $( ) text is no substitution', sub("rm -rf '$(x)'", 'rm') === undefined);
  // 2026-10-09 (brief: extractor drops the subst marker on a word opening single-quoted): a word's
  // `quoted` is its FIRST quote style, so a substitution after a single-quoted fragment was dropped.
  const gitOf = (str) => sc.extractCommands(str).commands.find((c) => c.words[0] === 'git') || {};
  {
    const g = gitOf(`git push origin main '--'$(printf force)`);
    ok("subst marks a $( ) after a single-quoted first fragment ('--'$(…))",
      JSON.stringify(g.subst) === '[4]' && JSON.stringify(g.unknown) === '[4]', JSON.stringify(g));
  }
  ok("subst marks a $( ) word whose LAST fragment is single-quoted (--$(…)'')",
    JSON.stringify(gitOf(`git push origin main --$(printf force)''`).subst) === '[4]');
  // Mixed-quote expansions (K5 per-word expBare / expDouble, 2026-10-09): a word whose one
  // `quoted` value misdescribes an expanding part is unknown; a pure single-quoted $ stays literal.
  {
    const has4 = (g) => (g.unknown || []).includes(4);
    const a = gitOf(`bash -c 'git push origin main '"'"'-'"'"'$F'`);
    ok("body '-'$F (F unset) is unknown at 4", a.unresolvedAt === 4 && has4(a), JSON.stringify(a));
    const b = gitOf(`bash -c 'F=-force; git push origin main '"'"'-'"'"'$F'`);
    ok("body '-'$F with F literal: no fill-in for a single-first mixed word, unknown at 4",
      b.words && b.words[4] === '-$F' && has4(b), JSON.stringify(b));
    const c = gitOf(`bash -c 'X="--force x"; git push origin main ""$X'`);
    ok('body ""$X: filled as before and unknown at 4', c.words && c.words[4] === '--force x' && has4(c), JSON.stringify(c));
    const d = gitOf(`bash -c 'git push $R -$F'`);
    ok('body form lists EVERY unknown word, not only the first', JSON.stringify(d.unknown) === '[2,3]', JSON.stringify(d));
    const e = gitOf('git push origin main -$F');
    ok('top-level word holding an expanding $ is unknown', JSON.stringify(e.unknown) === '[4]', JSON.stringify(e));
    const p = sc.extractCommands(`bash -c 'npx ast-grep -p '"'"'console.log($A)'"'"' src'`).commands.find((x) => x.words[0] === 'npx') || {};
    ok('pin: a purely single-quoted $ in a body is known', p.words && p.unknown === undefined && p.unresolvedAt === undefined,
      JSON.stringify(p));
  }
  {
    const run = (flag) => require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), flag],
      { input: `git push origin main '--'$(printf force)`, encoding: 'utf8' });
    const scoped = run('--scoped');
    const f = scoped.stdout.split('\0');
    const gi = f.indexOf('git');
    ok('CLI --scoped carries the unknown word list on the scope field (0@4)',
      scoped.status === 0 && gi >= 2 && f[gi - 1] === '0@4' && f[gi - 2] === '5', JSON.stringify(f));
    let js2 = null;
    try { js2 = JSON.parse(run('--json').stdout); } catch { js2 = null; }
    const jg = js2 && js2.commands.find((c) => c.words[0] === 'git');
    ok('CLI --json carries unknown', jg && JSON.stringify(jg.unknown) === '[4]', JSON.stringify(jg));
  }
  const cli =require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), '--json'],
    { input: 'echo "$(git push origin main)"; eval "$X"', encoding: 'utf8' });
  let js = null;
  try { js = JSON.parse(cli.stdout); } catch { js = null; }
  ok('CLI --json lists inner commands with via and the opaque bodies', cli.status === 0 && js &&
    js.commands.some((c) => c.words.join(' ') === 'git push origin main' && c.via[0] === '$()') && js.opaque.length === 1,
    `${cli.status} ${cli.stdout.slice(0, 200)}`);
}
cell('reader with a file: eval "$(sed -n … f)"', `eval "$(sed -n '/a/,/b/p' f.md)"`, { opaque: 0 });
cell('reader with a file: BLOCK=$(awk … f); eval', `BLOCK="$(awk '/a/,/b/' f.md)"; eval "$BLOCK"`, { opaque: 0 });
cell('literal tail after a file read still runs', 'eval "$(cat f); git push --force x"', { want: ['git push --force x'] });
cell('literal alternative of a file-read variable still runs', `X=$(cat f); X='git push --force x'; eval "$X"`, { want: ['git push --force x'] });
cell('sed fed by stdin is not a file read', `echo 'git push --force x' | eval "$(sed -n p)"`, { opaque: 1 });
cell('grep -f is not a file read', 'eval "$(grep -f pats)"', { opaque: 1 });
cell('awk system() is not a file read', `eval "$(awk 'BEGIN{system("x")}' f)"`, { opaque: 1 });
cell('sed s///e is not a file read', `eval "$(sed 's/a/b/e' f)"`, { opaque: 1 });
cell('cat with no operand reads stdin', 'eval "$(cat)"', { opaque: 1 });
cell('cat of a heredoc is not a file read', 'eval "$(cat <<E\ngit push --force x\nE\n)"', { opaque: 1 });
cell('echo producer stays opaque', 'eval "$(echo git push --force)"', { opaque: 1 });
cell('head -n 1 with no file reads stdin', 'eval "$(head -n 1)"', { opaque: 1 });
cell('grep -m 1 with no file reads stdin', 'eval "$(grep -m 1 x)"', { opaque: 1 });
cell('awk -v with no file reads stdin', `eval "$(awk -v a=1 '{print}')"`, { opaque: 1 });
cell('a file read piped through readers is a file read', `eval "$(sed -n '/a/,/b/p' f | grep -v '^#')"`, { opaque: 0 });
cell('a pipeline whose first stage reads stdin is not', `eval "$(grep -v x | cat)"`, { opaque: 1 });
{
  const sc2 = (str) => sc.extractCommands(str).commands;
  const scopes = sc2('(cd /a && git status); git checkout -b x');
  const cd = scopes.find((c) => c.words[0] === 'cd');
  const co = scopes.find((c) => c.words[1] === 'checkout');
  ok('a subshell cd and the outer command have different scopes', cd && co && cd.scope !== co.scope && co.scope === '0',
    JSON.stringify(scopes.map((c) => [c.words.join(' '), c.scope])));
  // A list ended by `&` runs in a background subshell: what it ran gets one child scope, and what
  // follows stays in the shell's (2026-10-21, the git guard's backgrounded-cd fix).
  const at = (str) => {
    const cs = sc2(str);
    const of = (w) => (cs.find((c) => c.words.join(' ') === w) || {}).scope;
    return { of, dump: JSON.stringify(cs.map((c) => [c.words.join(' '), c.scope])) };
  };
  const nested = (inner, outer) => typeof inner === 'string' && typeof outer === 'string' && inner.startsWith(`${outer}.`);
  let a = at('cd /a & git status');
  ok('bg list: `cd /a & git status` puts cd in a child scope, git in the shell', nested(a.of('cd /a'), '0') && a.of('git status') === '0', a.dump);
  a = at('true && cd /a & git status');
  ok('bg list: every command of an && list ended by & shares one child scope',
    nested(a.of('cd /a'), '0') && a.of('true') === a.of('cd /a') && a.of('git status') === '0', a.dump);
  a = at('cd /a && git status &');
  ok('bg list: a cd and git in the same backgrounded list share its scope', nested(a.of('cd /a'), '0') && a.of('git status') === a.of('cd /a'), a.dump);
  a = at('cd /a && true | git status &');
  ok('bg list: a pipeline stage inside the list nests under the list scope',
    nested(a.of('cd /a'), '0') && nested(a.of('git status'), a.of('cd /a')), a.dump);
  a = at('{ cd /a; } & git status');
  ok('bg list: a { } group ended by & is one background list', nested(a.of('cd /a'), '0') && a.of('git status') === '0', a.dump);
  a = at('{ cd /a & true; }; git status');
  ok('bg list: an & inside a group backgrounds only its own list',
    nested(a.of('cd /a'), '0') && a.of('true') === '0' && a.of('git status') === '0', a.dump);
  a = at('if true; then cd /a; fi & git status');
  ok('bg list: an if group ended by & is one background list', nested(a.of('cd /a'), '0') && a.of('git status') === '0', a.dump);
  a = at('cd /a; sleep 1 & git status');
  ok('bg list: a foreground cd before an unrelated background list stays in the shell',
    a.of('cd /a') === '0' && nested(a.of('sleep 1'), '0') && a.of('git status') === '0', a.dump);
  const red = sc.extractCommands('echo x > /tmp/f & git status', { writeInfo: true });
  ok('bg list: a redirection in a backgrounded list moves with it',
    (red.redirects || []).some((r) => r.target === '/tmp/f' && nested(r.scope, '0')), JSON.stringify(red.redirects));
  const loop = sc2(`for d in /a /b; do bash -c "cd $d"; done`).filter((c) => c.words[0] === 'cd');
  ok('alternative values of a body cd are marked alt', loop.length === 2 && !loop[0].alt && loop[1].alt,
    JSON.stringify(loop));
  const raw = sc2("bash -c 'c=--force; git push $c x'").map((c) => c.words.join(' '));
  ok('a filled-in form replaces the words as written', raw.includes('git push --force x') && !raw.includes('git push $c x'),
    JSON.stringify(raw));
}
// CD TARGET COMPLETED AT RUN TIME (2026-10-10, operator ruling R1(i)). K6: every word token
// carries `subPos`, parallel to `subs` — where each substitution's output lands in the word's
// dequoted text (`at`, -1 inside `${…}`) and whether it was double-quoted (`dq`). With
// `{ revParse: true }` a cd / pushd target holding exactly one `git … rev-parse <path flag>`
// substitution carries a structural descriptor; without options nothing changes.
{
  let tk = null;
  try { tk = require(path.join(LIB, 'shell-tokenize.js')).tokenize; } catch { tk = null; }
  const sp = (s) => {
    const w = tk ? tk(s).tokens.find((t) => t.kind === 'word') : null;
    return JSON.stringify(w ? w.subPos : null);
  };
  ok('K6: "$(a)"/x splices at 0, double-quoted', sp('"$(a)"/x') === '[{"at":0,"dq":true}]', sp('"$(a)"/x'));
  ok('K6: /x$(b) splices at 2, bare', sp('/x$(b)') === '[{"at":2,"dq":false}]', sp('/x$(b)'));
  ok('K6: a $( ) inside ${…} has at -1', sp('x${c:-$(d)}') === '[{"at":-1,"dq":false}]', sp('x${c:-$(d)}'));
  const R = { revParse: true };
  const rpOf = (str, opts) => {
    const c = sc.extractCommands(str, opts).commands.find((x) => x.words[0] === 'cd');
    return c ? c.revParse : 'no-cd';
  };
  const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
  {
    const d = rpOf('cd "$(git rev-parse --show-toplevel)"/sub', R);
    ok('revParse: cd "$(git rev-parse --show-toplevel)"/sub → suffix /sub',
      same(d, [{ i: 1, argv: ['rev-parse', '--show-toplevel'], pre: '', suf: '/sub', dq: true }]), JSON.stringify(d));
  }
  {
    const d = rpOf('cd "$(git -C /p rev-parse --path-format=absolute --git-common-dir)/.."', R);
    ok('revParse: -C /p and --path-format=absolute are kept, suffix /..',
      same(d, [{ i: 1, argv: ['-C', '/p', 'rev-parse', '--path-format=absolute', '--git-common-dir'], pre: '', suf: '/..', dq: true }]),
      JSON.stringify(d));
  }
  {
    const d = rpOf('cd /x"$(git rev-parse --git-dir)"', R);
    ok('revParse: a literal prefix is pre, not suf',
      same(d, [{ i: 1, argv: ['rev-parse', '--git-dir'], pre: '/x', suf: '', dq: true }]), JSON.stringify(d));
  }
  {
    const d = rpOf(`bash -c 'cd "$(git rev-parse --show-toplevel)" && git checkout -b x'`, R);
    ok('revParse: a body cd carries the descriptor',
      same(d, [{ i: 1, argv: ['rev-parse', '--show-toplevel'], pre: '', suf: '', dq: true }]), JSON.stringify(d));
  }
  for (const [label, str] of [
    ['-c is never replayed', 'cd "$(git -c k=v rev-parse --show-toplevel)"'],
    ['a second command in the substitution', 'cd "$(git rev-parse --show-toplevel; echo)"'],
    ['rev-parse of a revision', 'cd "$(git rev-parse HEAD)"'],
    ['two path flags', 'cd "$(git rev-parse --show-toplevel --git-dir)"'],
    ['two substitutions in one word', 'cd "$(git rev-parse --show-toplevel)$(git rev-parse --git-dir)"'],
    ['the substitution plus $X in one word', 'cd "$(git rev-parse --show-toplevel)/$X"'],
    ['a -C value that is itself unknown', 'cd "$(git -C "$D" rev-parse --show-toplevel)"'],
  ]) {
    const d = rpOf(str, R);
    ok(`revParse boundary: ${label} → no descriptor`, d === undefined, JSON.stringify(d));
  }
  ok('pin: extractCommands(str) without options never carries revParse',
    sc.extractCommands('cd "$(git rev-parse --show-toplevel)" && git checkout -b x').commands.every((c) => !('revParse' in c)));
  {
    const input = 'cd "$(git rev-parse --show-toplevel)"/sub && git checkout -b x';
    const run = (flag) => require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), flag],
      { input, encoding: 'utf8' });
    const f = run('--scoped').stdout.split('\0');
    const ci = f.indexOf('cd');
    const m = ci >= 1 ? /^0@1,#([A-Za-z0-9+/=]+)$/.exec(f[ci - 1]) : null;
    let dec = null;
    try { dec = m ? JSON.parse(Buffer.from(m[1], 'base64').toString('utf8')) : null; } catch { dec = null; }
    ok('CLI --scoped carries the descriptor as ,#<base64> on the cd scope field (0@1,#…)',
      m && same(dec, [{ i: 1, argv: ['rev-parse', '--show-toplevel'], pre: '', suf: '/sub', dq: true }]),
      JSON.stringify(ci >= 1 ? f[ci - 1] : f));
    let js3 = null;
    try { js3 = JSON.parse(run('--json').stdout); } catch { js3 = null; }
    ok('pin: CLI --json carries no revParse key', js3 && js3.commands.every((c) => !('revParse' in c)), JSON.stringify(js3));
  }
}
// R2 (operator ruling 2026-10-10, "Fill literals at top level") and the `homeKnown` option:
// both opt-in; the library default and `--json` keep "top level is left to CC".
{
  const git = (str, opts) => sc.extractCommands(str, opts).commands.filter((c) => c.words[0] === 'git');
  const cdOf = (str, opts) => sc.extractCommands(str, opts).commands.find((c) => c.words[0] === 'cd') || {};
  const F = { fillTopLevel: true };
  {
    const g = git('F=--force; git push origin main $F', F)[0] || {};
    ok('fillTopLevel: top-level $F is filled from a same-string literal', g.words && g.words[4] === '--force' && g.unknown === undefined,
      JSON.stringify(g));
  }
  {
    const g = git('F=--force; git push origin main $F')[0] || {};
    ok('pin: without options top-level $F stays as written, unknown [4]', g.words && g.words[4] === '$F' &&
      JSON.stringify(g.unknown) === '[4]', JSON.stringify(g));
  }
  {
    const g = git('git push origin $1', F)[0] || {};
    ok('fillTopLevel: a top-level positional stays unknown and unfilled', g.words && g.words[3] === '$1' &&
      JSON.stringify(g.unknown) === '[3]', JSON.stringify(g));
  }
  {
    const g = git('for b in main +main; do git push origin $b; done', F);
    ok('fillTopLevel: a top-level loop variable gives one form per value, the second alt',
      g.length === 2 && g[0].words[3] === 'main' && !g[0].alt && g[1].words[3] === '+main' && g[1].alt === true, JSON.stringify(g));
  }
  {
    const c = cdOf('cd "$HOME/x"', { homeKnown: true });
    ok('homeKnown: a leading $HOME is left as written and not unknown', c.words && c.words[1] === '$HOME/x' && c.unknown === undefined,
      JSON.stringify(c));
    const d = cdOf('cd "$HOME/$X"', { homeKnown: true });
    ok('homeKnown: the rest of the word is still judged ($HOME/$X unknown)', JSON.stringify(d.unknown) === '[1]', JSON.stringify(d));
    const e = git('git push origin -$HOME', { fillTopLevel: true, homeKnown: true })[0] || {};
    ok('homeKnown: a non-leading -$HOME stays unknown (dash rule)', JSON.stringify(e.unknown) === '[3]', JSON.stringify(e));
    const p = cdOf('cd "$HOME/x"');
    ok('pin: without options cd "$HOME/x" is unknown [1]', JSON.stringify(p.unknown) === '[1]', JSON.stringify(p));
  }
  {
    const input = 'F=--force; git push origin main $F';
    const run = (flag) => require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), flag],
      { input, encoding: 'utf8' });
    const f = run('--scoped').stdout.split('\0');
    const gi = f.indexOf('git');
    ok('CLI --scoped fills the top-level $F (the git record holds --force)', gi >= 0 && f.slice(gi, gi + 5).includes('--force'),
      JSON.stringify(f));
    let js4 = null;
    try { js4 = JSON.parse(run('--json').stdout); } catch { js4 = null; }
    const jg = js4 && js4.commands.find((c) => c.words[0] === 'git');
    ok('pin: CLI --json keeps $F with unknown [4]', jg && jg.words[4] === '$F' && JSON.stringify(jg.unknown) === '[4]', JSON.stringify(jg));
  }
}

// judgeHead (2026-10-11, the git guard's COMMAND WORD; operator rulings F3 / F4): the command
// word is judged as argument words are. Opt-in; `--scoped` sets it, the library default does not.
{
  const S = { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true };
  const cmds = (str, opts) => sc.extractCommands(str, opts).commands;
  const withArg = (str, opts, a) => cmds(str, opts).find((c) => c.words.includes(a)) || {};
  const u = (c) => JSON.stringify(c.unknown);
  {
    const c = withArg('$(echo git) reset --hard', S, 'reset');
    ok('judgeHead: a $( ) command word is unknown [0] and subst [0]', c.words && c.words[0] === '' && u(c) === '[0]' &&
      JSON.stringify(c.subst) === '[0]' && c.unresolvedAt === undefined, JSON.stringify(c));
    const b = withArg('`echo git` reset --hard', S, 'reset');
    ok('judgeHead: a backtick command word is unknown [0]', u(b) === '[0]', JSON.stringify(b));
    const x = withArg('x$(echo git) reset', S, 'reset');
    ok('judgeHead: a partial x$( ) command word is unknown [0]', x.words && x.words[0] === 'x' && u(x) === '[0]', JSON.stringify(x));
    const v = withArg('$G reset --hard', S, 'reset');
    ok('judgeHead: an unresolved $G command word is unknown [0], left as written', v.words && v.words[0] === '$G' && u(v) === '[0]',
      JSON.stringify(v));
    const g = withArg('git reset --hard', S, 'reset');
    ok('judgeHead: a literal git command word is not unknown', g.words && g.words[0] === 'git' && g.unknown === undefined, JSON.stringify(g));
  }
  {
    const f = withArg('G=git; $G reset --hard', S, 'reset');
    ok('judgeHead: a $G head naming a same-string literal is filled (via $G)', f.words && f.words[0] === 'git' &&
      f.unknown === undefined && (f.via || []).includes('$G'), JSON.stringify(f));
    const q = cmds('G=git; $G commit -m "x; git reset --hard"', S);
    ok('judgeHead: the filled head keeps a quoted message as one word', q.length === 1 && q[0].words[3] === 'x; git reset --hard',
      JSON.stringify(q));
    // Brief 4 (2026-11-04): values naming different commands are each walked as a reading, and the head is
    // still declined in place (listed unknown) as before, so the readings only add commands. When one changes
    // directory the readings keep their own scopes (the 2026-10-11 cwd hazard: never an `alt` cd in place).
    // Negative control: the FIX cells fail on the 8646a12a lib; the PIN cells pass on both.
    const mc = cmds('G=echo; if false; then G=cd; fi; $G /tmp', S);
    const m = mc.find((c) => c.scope === '0' && c.words.includes('/tmp')) || {};
    ok('PIN judgeHead: values naming different commands leave the head unknown in place', m.words && m.words[0] === '$G' && u(m) === '[0]',
      JSON.stringify(mc));
    ok('FIX judgeHead: … and a cd reading is walked in its own scope, never an alt in place',
      mc.some((c) => c.words[0] === 'cd' && c.scope !== '0') && !mc.some((c) => c.words[0] === 'cd' && (c.scope === '0' || c.alt)) &&
      mc.some((c) => c.words[0] === 'echo' && c.scope !== '0'), JSON.stringify(mc));
    const mg = cmds('G=echo; if false; then G=git; fi; $G clean -fd', S);
    ok('FIX judgeHead: values naming different commands are each walked in place (brief 4 AC-1)',
      mg.some((c) => c.words.join(' ') === 'git clean -fd' && c.scope === '0' && !c.unknown && !c.alt && (c.via || []).includes('$G')) &&
      mg.some((c) => c.words.join(' ') === 'echo clean -fd' && c.scope === '0'), JSON.stringify(mg));
    ok('PIN judgeHead: … and the head is still listed unknown beside them', mg.some((c) => c.words[0] === '$G' && u(c) === '[0]'),
      JSON.stringify(mg));
    const mw = cmds('G=echo; if false; then G=env; fi; $G git clean -fd', S);
    ok('FIX judgeHead: … a wrapper value unwraps', mw.some((c) => c.words.join(' ') === 'git clean -fd' && c.scope === '0'), JSON.stringify(mw));
    const mb = cmds("bash -c 'G=echo; if false; then G=git; fi; $G clean -fd'", S);
    ok('FIX judgeHead: … in a body', mb.some((c) => c.words.join(' ') === 'git clean -fd'), JSON.stringify(mb));
    const mx = cmds('G=echo; if false; then G=export; fi; $G IFS=:; H=git; $H clean -fd', S);
    ok("PIN judgeHead: … a reading's assignments are rolled back (a reading's IFS=: leaves the later $H filled)",
      mx.some((c) => c.words.join(' ') === 'git clean -fd' && (c.via || []).includes('$H')), JSON.stringify(mx));
    const mr = cmds('G=echo; if false; then G=read; fi; $G F <<< x; $F clean -fd', S);
    ok("PIN judgeHead: … a reading's runtime write still makes the name unknown", mr.some((c) => c.words[0] === '$F' && u(c) === '[0]'), JSON.stringify(mr));
    const md = sc.extractCommands('G=echo; if false; then G=git; fi; $G clean -fd').commands.map((c) => c.words.join(' '));
    ok('PIN without judgeHead the library default is unchanged (no fill at top level)', md.includes('$G clean -fd') && !md.includes('git clean -fd'), JSON.stringify(md));
    // Codex pass 1: readings of readings grew as values^uses (`G=command; G=env; …; $G $G … git`: 12 uses of a
    // 4-value G made 69,581 records in 1.3 s); a nested head of this kind is declined without readings.
    const mn = sc.extractCommands('G=command; G=env; G=builtin; G=echo; ' + Array(12).fill('$G').join(' ') + ' git clean -fd ' + 'x'.repeat(2048), S);
    ok('PIN judgeHead: a may-be-wrapper head repeated stays linear (readings never nest; C2 made 69,581 records)', mn.commands.length < 500 && mn.steps.walks < 100,
      JSON.stringify({ n: mn.commands.length, steps: mn.steps }));
    // Codex pass 2: a same-command fill inside a fill's words grew as values^uses uncharged (HEAD too: 7 uses of
    // four `command` values made 31,397 records at walks = 2); each value filled now charges one walk.
    const mf = sc.extractCommands('H=command; H=command; H=command; H=command; ' + Array(7).fill('$H').join(' ') + ' git clean -fd', S);
    ok('FIX judgeHead: a fill inside a fill charges the step budget (bounded records)', mf.commands.length < 10000 && mf.steps.walks > 4096,
      JSON.stringify({ n: mf.commands.length, steps: mf.steps }));
    // Codex pass 3: the walk charge alone let 4,097 walks copy a 1,000-word tail (3.5 s); a fill's other words now
    // count as re-read text too.
    const mt = sc.extractCommands('H=command; '.repeat(16) + 'G=echo; G=command; $G ' + '$H '.repeat(5) + 'echo ' + 'a '.repeat(1000) + '; git clean -fd', S);
    ok('PIN judgeHead: a long tail behind nested fills is priced by its size (bounded records)', mt.commands.length < 1000,
      JSON.stringify({ n: mt.commands.length, steps: mt.steps }));
    const ml = cmds("G=echo; G='git -c user.name=$x'; $G clean -fd", S);
    ok('FIX judgeHead: a single-quoted value holding $ is a literal reading', ml.some((c) => c.words.join(' ') === 'git -c user.name=$x clean -fd' &&
      !(c.unknown || []).length), JSON.stringify(ml));
    // Pass 4 withheld readings in a string naming core.hooksPath (the guard's MISSING DIRECTORY rule took the first link
    // landing at a path, so a reading's `ln` shadowed a later real one). Since 2026-11-11 that rule judges every link.
    const mh = cmds('G=echo; if false; then G=git; fi; $G clean -fd; git -c core.hooksPath=/x status', S);
    ok('FIX judgeHead: readings in a string naming core.hooksPath too, the head still unknown', mh.some((c) => c.words.join(' ') === 'git clean -fd') &&
      mh.some((c) => c.words[0] === '$G' && u(c) === '[0]'), JSON.stringify(mh));
    const me = cmds('G=git; if false; then G=; fi; $G clean -fd', S);
    ok('FIX judgeHead: an empty value beside git still walks the git reading', me.some((c) => c.words.join(' ') === 'git clean -fd'),
      JSON.stringify(me));
    const m1 = cmds('G=; $G git clean -fd', S);
    ok('FIX judgeHead: an empty value: the next word is the command', m1.some((c) => c.words.join(' ') === 'git clean -fd'), JSON.stringify(m1));
    const s = withArg("G='git; echo'; $G reset --hard", S, 'reset');
    ok('judgeHead: a filled value is split, never re-parsed (no ; separator)', s.words && s.words[0] === 'git;' && s.words[1] === 'echo',
      JSON.stringify(s));
    const a = withArg('G=A=1; $G reset --hard', S, 'reset');
    ok('judgeHead: a value reading as an assignment is not filled', a.words && a.words[0] === '$G' && u(a) === '[0]', JSON.stringify(a));
  }
  {
    const d = withArg('"$(dirname "$0")/deploy.sh" push --force', S, 'push');
    ok('judgeHead: a quoted head with a fixed last path component is not unknown', d.words && d.words[0] === '/deploy.sh' &&
      d.unknown === undefined, JSON.stringify(d));
    const n = withArg('$(dirname $0)/deploy.sh push --force', S, 'push');
    ok('judgeHead: an UNQUOTED $( )/x head stays unknown (it may word-split)', u(n) === '[0]', JSON.stringify(n));
    const t = withArg('"$D/$X" push', S, 'push');
    ok('judgeHead: an expansion after the last slash stays unknown', u(t) === '[0]', JSON.stringify(t));
  }
  {
    const b = withArg("bash -c '$(echo git) reset --hard'", S, 'reset');
    ok('judgeHead: a body head built at run time is still listed, unknown [0]', b.words && u(b) === '[0]', JSON.stringify(b));
    const r = cmds("bash -c 'G=git; $G commit -m \"x; git reset --hard\"'", S);
    ok('judgeHead: a body $G head is filled token-preserving (no invented reset)', !r.some((c) => c.words[1] === 'reset') &&
      r.some((c) => c.words[0] === 'git' && c.words[3] === 'x; git reset --hard'), JSON.stringify(r));
  }
  {
    const p = withArg('$(echo git) reset --hard', { fillTopLevel: true, homeKnown: true, revParse: true }, 'reset');
    ok('pin: without judgeHead the --scoped-style fill leaves word 0 unlisted', p.words && p.unknown === undefined, JSON.stringify(p));
    const j = withArg('$(echo git) reset --hard', undefined, 'reset');
    ok('pin: the library default (--json) still lists word 0 as before', u(j) === '[0]' && JSON.stringify(j.subst) === '[0]',
      JSON.stringify(j));
    const o = sc.extractCommands("bash -c '$(echo git) reset --hard'");
    ok('pin: the library default keeps that body head opaque and unlisted', o.opaque.length === 1 && !o.commands.some((c) => c.words.includes('reset')),
      JSON.stringify(o.commands));
  }
  {
    const run = (input) => require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), '--scoped'],
      { input, encoding: 'utf8' }).stdout.split('\0');
    const f = run('$(echo git) reset --hard');
    const ri = f.indexOf('reset');
    ok('CLI --scoped carries word 0 on the @ list (0@0)', ri >= 3 && f[ri - 2] === '0@0' && f[ri - 1] === '', JSON.stringify(f));
  }
}

if (dr) {
  const tmp2 = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-shell-commands-'));
  const st = path.join(tmp2, 'settings.json');
  fs.writeFileSync(st, JSON.stringify({ permissions: { deny: [
    'Bash(git push --force *)', 'Bash(npm ins*gsd-core*)', 'Bash(fakegit push:*)', 'Bash(rm -rf /)', 'Bash(npx *gsd-core*)',
  ] } }));
  const ev2 = (label, cmd, code) => {
    let v;
    try { v = dr.evaluate(cmd, { DHX_DENY_SETTINGS: st, HOME: os.homedir(), DHX_DENY_MANAGED_DIR: NO_MANAGED }); } catch (e) { ok(label, false, `threw ${e.message}`); return; }
    ok(label, code === null ? v === null : (v !== null && v.code === code), `got ${v ? v.code : 'null'}`);
  };
  ev2('flag via literal variable → rule', "bash -c 'c=--force; git push $c x'", 'rule');
  ev2('flag via "$@" → rule', `bash -c 'git push "$@"' _ --force x`, 'rule');
  ev2('flag via $( ) where a rule could match → refused', "bash -c 'git push $(echo --force) x'", 'arg-undeterminable');
  ev2('env value where a rule could match → refused', "bash -c 'git push $F x'", 'arg-undeterminable');
  ev2('positional after shift → refused', `bash -c 'shift; git push "$1" x' _ --force origin`, 'arg-undeterminable');
  ev2('npm install $P meets npm ins* → refused', "bash -c 'npm install $P'", 'arg-undeterminable');
  ev2('X:* prefix rule with an unknown subcommand → refused', "bash -c 'fakegit $SUB x'", 'arg-undeterminable');
  ev2('unknown value past the rule\'s literal → allowed', "bash -c 'git push origin $B'", null);
  ev2('no rule for the command → allowed', `bash -c 'cd "$D" && make'`, null);
  ev2('exact rule compares literally → allowed', `T=$(mktemp -d); trap 'rm -rf "$T"' EXIT`, null);
  ev2('--force-with-lease via variable → allowed', "bash -c 'c=--force-with-lease; git push $c o'", null);
  ev2('top-level unknown argument is left to CC → allowed', 'git push $F x', null);
  ev2('file-read body → allowed', `X=$(sed -n 1,5p f); eval "$X"`, null);
  ev2('eval "$(cat f)" → allowed (file residual)', 'eval "$(cat f)"', null);
  ev2('literal tail after a file read → rule', 'eval "$(cat f); git push --force x"', 'rule');
  ev2('echo-produced body → still opaque', 'eval "$(echo git push --force)"', 'body-undeterminable');
  // Fresh-context review of the rulings (2026-10-07): wrong-blocks and missed-blocks.
  ev2('a $( ) after a single-quoted fragment in a body → refused',
    `bash -c 'git push '"'"'--'"'"'$(printf force) x'`, 'arg-undeterminable');
  ev2("a body '-'$F (single-first mixed word) → refused", `bash -c 'git push '"'"'-'"'"'$F x'`, 'arg-undeterminable');
  ev2("a body '-'$F with F literal is not filled → refused",
    `bash -c 'F=-force; git push '"'"'-'"'"'$F x'`, 'arg-undeterminable');
  ev2('single-quoted $ is literal',`bash -c 'npx ast-grep -p '"'"'console.log($A)'"'"' src'`, null);
  ev2('escaped $ inside a double-quoted body', `bash -c "npx jscodeshift --pattern '\\$x' src"`, null);
  ev2('"$@" with no arguments is zero words', `bash -c 'npx eslint . "$@"' _`, null);
  ev2('an empty positional is a known empty word', `bash -c 'git push "$1"'`, null);
  ev2('an empty variable is a known empty word', `EXTRA=""; eval 'git push $EXTRA origin main'`, null);
  ev2('set -euo pipefail keeps positionals', `bash -c 'set -euo pipefail; npx tsc -p "$1"' _ app`, null);
  ev2('a comment naming shift keeps positionals', `bash -c 'npx tsc -p "$1"  # shift later' _ app`, null);
  ev2('IFS= only blocks unquoted words', `bash -c 'IFS=, read -r a b <<< "x,y"; npx tsc -p "$1"' _ app`, null);
  ev2('for f in "$@" binds each argument', `sh -c 'for f in "$@"; do npx prettier --check "$f"; done' _ a.ts b.ts`, null);
  ev2('a $( ) word stays unknown beside an expanded one', `R=1; eval 'npx tsc -p dir-$(date +%s) $R'`, 'arg-undeterminable');
  ev2('past the 16-form cap the word is unknown',
    `for v in v0 v1 v2 v3 v4 v5 v6 v7 v8 v9 v10 v11 v12 v13 v14 v15 --force; do eval "git push $v o"; done`, 'arg-undeterminable');
  ev2('NAME=x cmd does not set NAME in this shell', `X=gsd-core true; eval 'npx $X'`, 'arg-undeterminable');
  ev2('xargs-supplied positionals stay unknown', `echo --force | xargs sh -c 'git push "$1" o' _`, 'arg-undeterminable');
  ev2('a head that starts with a literal variable resolves', `c=gi; bash -c 'c=gi; \${c}t push --force x'`, 'rule');
  ev2('"$T/x.sh" head with T literal: a script file (residual)', `T=/tmp/w; eval '"$T/run.sh" --force'`, null);
  const v2 = dr.evaluate("bash -c 'git push $F x'", { DHX_DENY_SETTINGS: st, HOME: os.homedir(), DHX_DENY_MANAGED_DIR: NO_MANAGED });
  ok('unknown-argument reason names the rule and fits 76 columns (fixture root as /T)',
    v2 && /git push --force \*/.test(v2.reason) && widest(v2.reason, tmp2) <= 76, v2 && v2.reason);
  fs.rmSync(tmp2, { recursive: true, force: true });
}

// A body `$NAME` head (2026-10-12): read as bash reads it — word-split where the body reached its
// shell unexpanded, also parsed as code where the outer shell spliced the value in, the other words
// kept as tokenized (never re-joined and re-parsed). Each shape was checked against bash with `git`
// shadowed (reports/2026-10-12-presteer-extractor-resolvehead-evidence/). Negative control 2026-10-12
// against the 9c5f7cb6 lib: the cells marked FIX fail there; PIN cells pass on both.
console.log('--- a body $NAME head: the readings bash takes (2026-10-12) ---');
{
  const after = (str, opts) => sc.extractCommands(str, opts).commands.filter((c) => c.via.length).map((c) => c.words.join(' '));
  const has = (str, w, opts) => after(str, opts).includes(w);
  let r = after(`bash -c 'G=git; $G commit -m "x; git reset --hard"'`);
  ok('FIX a quoted message stays one word, no invented reset (row 1)',
    r.includes('git commit -m x; git reset --hard') && !r.includes('git reset --hard'), JSON.stringify(r));
  const m = sc.extractCommands(`bash -c 'G=git; $G commit -m "fix: drop the reset --hard advice"'`).commands.find((c) => c.words[1] === 'commit');
  ok('FIX a message naming reset --hard is ONE word (row 2)', m && m.words.length === 4 && m.words[3] === 'fix: drop the reset --hard advice', JSON.stringify(m));
  ok('PIN $G filled as git (row 3)', has(`bash -c 'G=git; $G reset --hard'`, 'git reset --hard'));
  r = after(`bash -c 'G=echo; if false; then G=git; fi; $G reset --hard'`);
  ok('PIN every value is walked (row 4)', r.includes('echo reset --hard') && r.includes('git reset --hard'), JSON.stringify(r));
  const f = sc.extractCommands(`bash -c 'G=$(cat f); G=git; $G reset --hard'`);
  ok('PIN a file-read value: residual marker, literal value walked (row 5)',
    f.markers.has('file-residual') && f.commands.some((c) => c.words.join(' ') === 'git reset --hard'), JSON.stringify([...f.markers]));
  ok('PIN a literal suffix (row 6)', has(`bash -c 'T=/tmp/w; $T/run.sh --force'`, '/tmp/w/run.sh --force'));
  ok('PIN eval "$S" parses the value as code', has(`S='git status; git reset --hard'; eval "$S"`, 'git reset --hard'));
  r = after(`S='git status; git reset --hard'; eval '$S'`);
  ok("FIX eval '$S' word-splits: one git command, no separate reset", r.includes('git status; git reset --hard') && !r.includes('git reset --hard'), JSON.stringify(r));
  ok('FIX a spliced bash head keeps its quoted -c script whole', has(`G=bash; eval "$G -c 'git reset --hard'"`, 'git reset --hard'));
  ok('FIX a value with a separator is one word in a single-quoted body', has(`bash -c 'G="git; echo"; $G reset --hard'`, 'git; echo reset --hard'));
  ok("FIX the words after a spliced head land on the value's last command", has(`S=':; git push origin'; eval "$S '#' --force"`, 'git push origin # --force'));
  r = after(`bash -c 'G="A=1"; $G hello'`);
  ok('FIX a value written as an assignment: literal and written readings', r.includes('A=1 hello') && r.includes('hello'), JSON.stringify(r));
  r = after(`bash -c 'F=--force; for G in '\\''git push origin $F'\\''; do $G; done'`);
  ok('FIX a loop over a single-quoted value keeps its `$` as text', r.includes('git push origin $F') && !r.includes('git push origin --force'), JSON.stringify(r));
  const nest = `S="bash -c \\"bash -c '"; eval "$S git reset --hard'\\""`;
  const n1 = JSON.stringify(sc.extractCommands(nest)), n2 = JSON.stringify(sc.extractCommands(nest));
  ok('PIN the tail marker never reaches the output, and output is deterministic', n1 === n2 && !/__dhx_rest_/.test(n1) && has(nest, 'git reset --hard'), n1.slice(0, 200));
  ok('PIN a value holding the marker text cannot capture the tail', has(`S=': __dhx_rest_1__; git push origin'; eval "$S --force"`, 'git push origin --force'));
  // A head whose FIRST quote style is not the reference's (`""$G`, `$G""`, `''$G`): bash splits the
  // unquoted `$G`; a fully double-quoted `"$G"` is one command name. Closing review 2026-10-12:
  // these three FAIL against the first landing (eaa9d1eb), which read the word's first quote style.
  const dd = (h) => after(`bash -c 'G="dd if=/dev/zero of=/dev/sda"; ${h}'`);
  for (const h of ['""$G', '$G""', "'\\'''\\''$G"]) {
    r = dd(h);
    ok(`FIX a mixed-quote head ${h} is word-split (dd with its device operand)`, r.includes('dd if=/dev/zero of=/dev/sda') && after(`bash -c 'G="dd if=/dev/zero of=/dev/sda"; ${h}'`).length === 1 &&
      sc.extractCommands(`bash -c 'G="dd if=/dev/zero of=/dev/sda"; ${h}'`).commands.some((c) => c.words[0] === 'dd' && c.words.length === 3), JSON.stringify(r));
  }
  const dq = sc.extractCommands(`bash -c 'G="dd if=/dev/zero of=/dev/sda"; "$G"'`).commands.find((c) => c.via.length);
  ok('PIN a fully double-quoted "$G" head is one command name', dq && dq.words.length === 1, JSON.stringify(dq));
  const cyc = sc.extractCommands(`bash -c 'G=a; G="$G x"; $G reset'`);
  ok('PIN a value naming its own variable ends (opaque), never recurses', cyc.opaque.length >= 1, JSON.stringify(cyc.opaque));
  // judgeHead (the git guard's --scoped options): readings in place when none changes directory;
  // the guard's own directory reading and variables untouched when one does.
  const S = { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true };
  const sr = sc.extractCommands(`S="git status; git reset --hard"; eval "$S"`, S).commands.find((c) => c.words.join(' ') === 'git reset --hard');
  ok('FIX judgeHead: eval "$S" reset found, in the enclosing scope', sr && sr.scope === '0', JSON.stringify(sr));
  const cd = sc.extractCommands(`S='cd /tmp; :'; S=': #'; eval "$S"; git add -A`, S).commands;
  ok("FIX judgeHead: a reading's cd stays in its own scope (the primary is kept)",
    !cd.some((c) => c.words[0] === 'cd' && c.scope === '0') && cd.some((c) => c.words[0] === 'cd' && c.scope !== '0'), JSON.stringify(cd));
  // A mixed-quote head under judgeHead (closing review 2026-10-12): filled as bash splits it.
  for (const h of ['""$G', '$G""', "'\\'''\\''$G"]) {
    const mq = sc.extractCommands(`bash -c 'G="git reset --hard"; ${h}'`, S).commands.filter((c) => c.via.length).map((c) => c.words.join(' '));
    ok(`FIX judgeHead: a mixed-quote ${h} head is filled like $G`, mq.includes('git reset --hard'), JSON.stringify(mq));
  }
  const sq = sc.extractCommands(`bash -c 'G="git reset --hard"; '\\''$G'\\'''`, S).commands.filter((c) => c.via.length).map((c) => c.words.join(' '));
  ok("PIN judgeHead: a single-quoted '$G' head is never filled", sq.length > 0 && !sq.includes('git reset --hard'), JSON.stringify(sq));
  const vg = sc.extractCommands(`S='G=echo; :'; eval "$S"; G=git; $G clean -fd`, S).commands.find((c) => c.words[1] === 'clean');
  ok('PIN judgeHead: an assignment inside a value never makes a later $G head unknown', vg && vg.words[0] === 'git' && !vg.unknown, JSON.stringify(vg));
}

// writeInfo `append` / `span` and tokenize spans (2026-10-13, the worktree Bash guard's allowlist:
// docs/decisions.md "The worktree Bash guard admits three deliberate cross-tree writes").
{
  const { tokenize } = require('../../dhx/lib/shell-tokenize.js');
  const W = { writeInfo: true };
  const rec = (c) => sc.extractCommands(c, W).redirects.filter((r) => r.target !== undefined);
  for (const [c, want] of [['echo x >> f', true], ['echo x 2>> f', true], ['echo x &>> f', true], ['exec >> f', true],
    ['cat <<EOF >> f\nhi\nEOF', true], ['echo x > f', false], ['echo x >| f', false], ['echo x 1<> f', false], ['strace -o f ls', false]]) {
    const r = rec(c);
    ok(`FIX writeInfo append: ${JSON.stringify(c)} → ${want}`, r.length === 1 && r[0].append === want, JSON.stringify(r));
  }
  // A redirect's `at` counts the commands that leave, never the DIRECTORY JOIN records split out of them
  // (brief 5 close review round 2: past two joins `at` pointed two commands late, after the next cd).
  const jx = sc.extractCommands("S='cd /tmp/A; :'; eval \"$S\"; eval \"$S\"; echo hi > target; cd /tmp/B; :", W);
  const jr = jx.redirects.filter((r) => r.target === 'target')[0];
  ok('PIN writeInfo at: past directory joins a redirect still indexes its own command (echo), not the cd after it',
    jx.joins.length >= 2 && jr && jx.commands[jr.at] && jx.commands[jr.at].words[0] === 'echo', JSON.stringify({ at: jr && jr.at, joins: jx.joins.length }));
  const q = 'cat x >> "/m/a b"; echo';
  const r1 = rec(q)[0];
  ok('FIX writeInfo span: a top-level target word maps to its own characters, quotes included',
    r1 && r1.span && q.slice(r1.span[0], r1.span[1]) === '"/m/a b"', JSON.stringify(r1));
  const qs = 'echo "/tmp/ma""in/x"';
  const t = tokenize(qs, { spans: true }).tokens.filter((x) => x.kind === 'word')[1];
  ok('FIX tokenize spans: a quote-split word spans all of its parts', t && qs.slice(t.start, t.end) === '"/tmp/ma""in/x"', JSON.stringify(t));
  const tc = 'a;b';
  const tw = tokenize(tc, { spans: true }).tokens.filter((x) => x.kind === 'word');
  ok('FIX tokenize spans: a word ends before a separator that advances first', tw.length === 2 && tc.slice(tw[0].start, tw[0].end) === 'a', JSON.stringify(tw));
  ok('PIN tokenize spans: off by default', tokenize('a b').tokens.every((x) => x.start === undefined));
  const rb = rec('bash -c "echo x >> f"');
  ok('PIN writeInfo span: a redirect inside a bash -c body has no span (its indexes are not positions in the command)',
    rb.length === 1 && rb[0].span === undefined, JSON.stringify(rb));
  ok('PIN writeInfo off: a plain extraction carries neither field', sc.extractCommands('echo x >> f').redirects.every((r) => r.append === undefined && r.span === undefined));
}

// A name some write the table does not model reaches (2026-10-13, brief
// 2026-10-12-extractor-assignment-table-misses-runtime-writes): its literal values are still read AND
// it is read as unknown. `G=echo; read G <<< git; $G reset --hard` runs the reset in bash (git shadowed,
// reports/2026-10-13-presteer-extractor-runtime-writes-evidence/truth-writes.sh). Negative control
// 2026-10-13 against the f7ecd54d lib: the cells marked FIX fail there; PIN cells pass on both.
console.log('--- a name an unmodelled write reaches: literal and unknown (2026-10-13) ---');
{
  const S = { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true };
  const unkHead = (str) => sc.extractCommands(str, S).commands.some((c) => c.words[1] === 'reset' && (c.unknown || []).includes(0));
  const writes = [
    'read G <<< git', 'IFS=, read G <<< git', 'command read G <<< git', 'builtin read G <<< git', 'read "G[0]" <<< git',
    'read -a G <<< git', 'read -r X G <<< "x git"', 'read -u 3 G', 'read -p x G <<< git', 'mapfile -t G <<< git',
    'readarray -t G <<< git', 'printf -v G git', 'printf -vG git', 'printf -v "G[0]" git', 'getopts t G',
    'declare -n H=G; read H <<< git', 'declare -n H=G; H=git', 'typeset -n H=G; H=git', 'f() { local -n H=G; H=git; }; f',
    'unset G; : ${G:=git}', ': ${G=git}', 'while read G; do break; done <<< git', 'wait -p G', 'let G=1',
  ];
  for (const w of writes) ok(`FIX judgeHead: after \`${w}\` the stale $G head is also unknown`, unkHead(`G=echo; ${w}; $G reset --hard`));
  ok('FIX judgeHead: REPLY after a bare read', sc.extractCommands('REPLY=echo; read <<< git; $REPLY reset --hard', S).commands.some((c) => c.words[1] === 'reset' && (c.unknown || []).includes(0)));
  ok('FIX judgeHead: MAPFILE after a bare mapfile', sc.extractCommands('MAPFILE=echo; mapfile -t <<< git; $MAPFILE reset --hard', S).commands.some((c) => c.words[1] === 'reset' && (c.unknown || []).includes(0)));
  ok('FIX judgeHead: OPTARG after getopts', sc.extractCommands('OPTARG=echo; getopts x: o; $OPTARG reset --hard', S).commands.some((c) => c.words[1] === 'reset' && (c.unknown || []).includes(0)));
  ok('FIX judgeHead: a nameref declared ON the name', unkHead('H=git; G=echo; declare -n G=H; $G reset --hard'));
  const kept = sc.extractCommands('G=git; f() { read G; }; $G clean -fd', S).commands;
  ok('PIN judgeHead: the literal value is still filled after an unmodelled write', kept.some((c) => c.words.join(' ') === 'git clean -fd'), JSON.stringify(kept));
  ok('FIX judgeHead: … and the head is also read as unknown', kept.some((c) => c.words[1] === 'clean' && (c.unknown || []).includes(0)), JSON.stringify(kept));
  ok('PIN judgeHead: export -n removes an attribute, never a value', !unkHead('G=echo; export -n G; $G reset --hard'));
  ok('PIN judgeHead: a plain literal head is not unknown', !unkHead('G=echo; $G reset --hard'));
  ok('FIX judgeHead: after source every name is also unknown (ruling F3)', unkHead('G=echo; source ./f; $G reset --hard'));
  const src = sc.extractCommands(`bash -c 'G=echo; source ./f; $G reset --hard'`);
  ok('PIN library default: a sourced file stays the file residual (ruling F3)', src.opaque.length === 0, JSON.stringify(src.opaque));
  const arg = sc.extractCommands(`bash -c 'F=--soft; read F <<< --hard; git reset $F'`).commands.filter((c) => c.words[1] === 'reset');
  ok('FIX an argument a read reached: literal form, then one unknown form (ruling F2)',
    arg.some((c) => c.words.join(' ') === 'git reset --soft' && !c.alt) && arg.some((c) => c.alt && (c.unknown || []).includes(2)), JSON.stringify(arg));
  const cap = sc.extractCommands(`bash -c 'A=1; A=2; A=3; A=4; A=--force; B=x; B=y; B=origin; read B < f; git push $A $B main'`).commands.filter((c) => c.words[1] === 'push');
  ok('PIN the unknown form never pushes a literal form past the 16-form cap', cap.some((c) => c.words.join(' ') === 'git push --force origin main'), JSON.stringify(cap.length));
  const cdk = sc.extractCommands(`D=/tmp/a; read D < f; cd $D`, S).commands.filter((c) => c.words[0] === 'cd');
  ok('PIN a cd target an unmodelled write reached keeps its literal directory only', cdk.length === 1 && cdk[0].words[1] === '/tmp/a', JSON.stringify(cdk));
  const lib = sc.extractCommands(`bash -c 'G=echo; read G <<< git; $G reset --hard'`);
  ok('FIX library default: the body head is opaque AND the literal reading still runs',
    lib.opaque.length >= 1 && lib.commands.some((c) => c.words.join(' ') === 'echo reset --hard'), JSON.stringify(lib.opaque));
  const pin = sc.extractCommands(`bash -c 'G=echo; export -n G; $G reset --hard'`);
  ok('PIN library default: export -n leaves the body determinable', pin.opaque.length === 0, JSON.stringify(pin.opaque));
  // Corpus call #334083 (60-day corpus, 2026-10-13): a single-quoted value's `"$@"` is text in the
  // value's word-split reading, so `export` there names no variable.
  const lw = sc.extractCommands(`R='export X="$1"; exec node "$@"'; bash -c "$R" _ a b`);
  ok('PIN library default: a value word holding "$@" as text names no variable (corpus #334083 shape)', lw.opaque.length === 0, JSON.stringify(lw.opaque));
  // WRITTEN words (2026-10-13, open question 1, operator ruling "narrow, no source"): an argument a
  // recognised write reached is listed in `written` and rides the --scoped `@` list as `~i`; a name
  // only a `source` reached is unknown but never written. Negative control: FIX fails on the P3 lib.
  const enc = (str) => sc.encodeScoped(sc.extractCommands(str, S).commands).split('\0');
  ok('FIX --scoped: a read-reached argument is written (~2) in its unknown form', enc('F=--soft; read F <<< --hard; git reset $F').includes('0+@2,~2'), JSON.stringify(enc('F=--soft; read F <<< --hard; git reset $F')));
  ok('FIX --scoped: printf -v, in a body', enc(`bash -c 'F=x; printf -v F -- --force; git push $F origin main'`).some((x) => /@2,~2$/.test(x)));
  ok('PIN --scoped: a name only a source reached is unknown, never written', !enc('source ./p; git push $R origin main').some((x) => x.includes('~')) && enc('source ./p; git push $R origin main').some((x) => /@2$/.test(x)));
  ok('FIX --scoped: a source after a read keeps the read\'s mark', enc('source ./p; read R; git push $R origin main').some((x) => /@2,~2$/.test(x)));
  ok('PIN --scoped: a loop over a substitution writes nothing', !enc('for x in $(cat f); do git push $x; done').some((x) => x.includes('~')));
  ok('FIX --scoped: a loop over a read-reached list is written', enc('read L; for x in $L; do git push $x; done').some((x) => /@2,~2$/.test(x)));
  ok('PIN --scoped: a sourced-only loop list does not write its variable', !enc('source ./p; for x in $L; do git push $x; done').some((x) => x.includes('~')));
  const wr = sc.extractCommands('F=--soft; read F <<< --hard; git reset $F', S).commands.filter((c) => c.written);
  ok('FIX extractCommands: the record carries written [2] and it is a subset of unknown', wr.length === 1 && JSON.stringify(wr[0].written) === '[2]' && wr[0].unknown.includes(2), JSON.stringify(wr));
  // Flow-blind (ruling F4): a write after the reference — a loop's back edge — reaches it too.
  ok('FIX a write on a loop back edge marks the earlier reference written', enc('F=--soft; for i in 1 2; do git reset $F; read F <<< --hard; done').some((x) => /@2,~2$/.test(x)));
  ok('PIN no write in the string: one walk, no written mark', !enc('F=--soft; for i in 1 2; do git reset $F; done').some((x) => x.includes('~')));
  ok('PIN a cd alone (PWD written) never marks a word that does not read PWD', !enc('F=--soft; cd /tmp; git reset $F').some((x) => x.includes('~')));
  // Pass 8: a backward chain closes over the walk's assignment flows (one re-walk, not one per link).
  const chain = 'H=--soft; A0=$A1; A1=$A2; A2=$A3; A3=$A4; A4=$A5; A5=$A6; A6=$A7; A7=$A8; A8=$A9; A9=$A10; A10=$A11; A11=$A12; for i in 1; do git reset $A0; read A12; done; git reset $H';
  ok('FIX a 12-link chain reaches A0 written', enc(chain).some((x) => /@2,~2$/.test(x)));
  ok('PIN … without failing closed: $H stays unwritten', enc(chain).filter((x) => /@2/.test(x)).length >= 1 && sc.extractCommands(chain, S).commands.filter((c) => c.words[2] === '$H').every((c) => !c.written));
  // Pass 9: the closure follows reverse flow edges from a queue and the string is scanned once for
  // referenced names. P11 rescanned every edge per added name and ran one regex per written name over
  // the whole string: a 9,100-link backward chain took ~2 s (the rm scope guard's extractor budget);
  // linear, it takes well under 0.1 s. Cost cell (costRatio): 9,100 links over 455 in batches of 40, HEAD
  // 21-42 (a little over linear), P11's edge rescan and per-name regex restored on HEAD 222 (2026-10-29).
  // Bound 100.
  {
    const chainOf = (n) => `bash -c '${Array.from({ length: n }, (_, i) => `A${i}=$A${i + 1};`).join(' ')} read A${n} <<< x; git reset $A0'`;
    ok('FIX a 9,100-link backward chain reaches A0 written', enc(chainOf(9100)).some((x) => /@2,~2$/.test(x)));
    const c = costRatio(chainOf(9100), chainOf(455), S, { batch: 40 });
    ok(`FIX a 9,100-link backward chain closes in linear time (ratio ${c.shown} over 455 links, bound 100)`, c.ratio < 100, c.detail);
  }
  // Pass 9: `time [-p] [--] !` before a write (the negation changes the status, not the write).
  ok('FIX a ! after time does not hide the write', enc('F=--soft; time ! read F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('FIX … time -p -- ! !', enc('F=--soft; time -p -- ! ! read F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  // Pass 9: `read -a A` assigns the array A and ignores every name operand; the last -a wins.
  ok('FIX read -a A F does not write F', !enc('F=--soft; read -a A F <<< --hard; git reset $F').some((x) => x.includes('~')));
  ok('PIN read -a A -a F writes F', enc('F=--soft; read -a A -a F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('PIN read F -a A writes F (-a after an operand is an operand)', enc('F=--soft; read F -a A <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  // Pass 10: recordAssignments reads past `time` / `command` / `builtin` as recordWrites does, so
  // a wrapped assignment records its flow and its literal value (both FIX on P12).
  ok('FIX time export G=$F carries the written value', enc('F=--soft; read F <<< --hard; time export G=$F; git reset $G').some((x) => /@2,~2$/.test(x)));
  // A write behind command is unmodelled: the head keeps its literal echo and gains an unknown
  // form (P12 filled echo alone).
  ok('FIX command declare G=git makes the head also unknown', enc('G=echo; command declare G=git; $G reset --hard').some((x) => /^0\+?@0$/.test(x)));
  ok('FIX getopts -- x F writes F', enc('F=--soft; getopts -- x F -x; git reset "${F/x/--hard}"').some((x) => /@2,~2$/.test(x)));
  ok('FIX declare -n -- R=F -p: -p is an operand, R a nameref', enc('F=--soft; declare -n -- R=F -p; read R <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  // Pass 10: a literal zero timeout only tests for input (FIX on P12, which marked F written).
  ok('FIX read -t 0 F writes nothing', !enc('F=--soft; read -t 0 F <<< --hard; git reset $F').some((x) => x.includes('~')));
  ok('PIN read -t "$T" F still writes F', enc('F=--soft; read -t "$T" F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('PIN command export G=x: after command a NAME=x word is a command name, not an assignment', !sc.extractCommands('G=echo; command G=git; $G reset --hard', S).commands.some((c) => c.words.join(' ') === 'git reset --hard'));
  // Pass 11: a wrapped assignment is an unmodelled write (marked), never a table literal — a
  // literal IFS there dropped known readings in P13 (FIX on P13: --hard was lost).
  ok('FIX time export IFS=" " keeps the literal --hard', ((e) => e.includes('--hard'))(enc(`F=--hard; time export IFS=' '; git reset $F`)));
  ok('PIN time declare -p IFS=x writes nothing (display mode)', !enc('F=--hard; time declare -p IFS=x; git reset $F').some((x) => x.includes('~')));
  ok('FIX G=("$F") after read F: G written', enc('F=--soft; read F <<< --hard; G=("$F"); git reset $G').some((x) => /@2,~2$/.test(x)));
  ok('FIX G[0]=$F: G written', enc('F=--soft; read F <<< --hard; G[0]=$F; git reset $G').some((x) => /@2,~2$/.test(x)));
  ok('FIX read -t0 -a F writes nothing', !enc('F=--soft; read -t0 -a F <<< --hard; git reset $F').some((x) => x.includes('~')));
  ok('PIN an array value is data, never a command', !sc.extractCommands('G=(git reset --hard)', S).commands.some((c) => c.words[0] === 'git'));
  // Pass 12: a nested subscript keeps its base name; a mapfile -C callback may write any name
  // (both FIX on P14); after command a NAME=x word is a command name (FIX: P14 marked F).
  ok('FIX F[A[0]]=x writes F', enc('F=--soft; A=(0); F[A[0]]=--hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok("FIX mapfile -C writes any name", enc("F=--soft; mapfile -C 'printf -v F %s --hard #' -c 1 X <<< x; git reset $F").some((x) => /@2,~2$/.test(x)));
  ok('FIX command X=1 read F writes nothing', !enc('F=--soft; command X=1 read F <<< --hard; git reset $F').some((x) => x.includes('~')));
  // Pass 13: the re-walk gate counts a written IFS (it splits every unquoted reference) and an
  // indirect ${!N} (it may name anything written); an invalid option assigns nothing (FIX on P15).
  ok('FIX a written IFS later in a loop reaches an earlier $F', enc('F=HEADx--hard; while :; do git reset $F; read IFS <<< x; done').some((x) => /@2,~2$/.test(x)));
  ok('FIX an indirect ${!N} reads a name written later in a loop', enc('N=F; F=--soft; while :; do git reset "${!N}"; read F <<< --hard; done').some((x) => /@2,~2$/.test(x)));
  ok('FIX read -z F writes nothing', !enc('F=--soft; read -z F <<< --hard; git reset $F').some((x) => x.includes('~')));
  ok('FIX printf -v F -x writes nothing', !enc('F=--soft; printf -v F -x %s --hard; git reset $F').some((x) => x.includes('~')));
  // Pass 14: a printf first word starting with an expansion may be -v; unset's options end at its
  // first operand (FIX on P16).
  ok('FIX printf "$O" F may write F', enc('O=-v; F=--soft; printf "$O" F %s --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('FIX unset F -f unsets F', enc('F=--soft; unset F -f; git reset ${F:---hard}').some((x) => /@2,~2$/.test(x)));
  // Option VALUES are not checked (withdrawn in P19): `read -n invalid` still counts (a stated false refusal).
  ok('RESIDUAL read -n invalid F still counts (option values are not checked)', enc('F=--soft; read -n invalid F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('PIN a printf format starting with literal text writes nothing', !enc('F=--soft; printf "Deploying $X\\n"; git reset $F').some((x) => x.includes('~')));
  // Pass 15: an option word known only at run time; -0 counts; an invalid option letter (FIX on P17).
  ok('FIX command -"$O" read F may write F', enc('O=p; F=--soft; command -"$O" read F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('FIX declare -"$O" R=F may make R a nameref to F', enc('O=n; F=--soft; declare -"$O" R=F; read R <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('FIX mapfile -n -0 F writes F', enc('F=--soft; mapfile -t -n -0 F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('FIX unset -z F unsets nothing', !enc('F=--soft; unset -z F; git reset $F').some((x) => x.includes('~')));
  ok('RESIDUAL read -t -1 F still counts (option values are not checked)', enc('F=--soft; read -t -1 F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  // Pass 16: wrapper options in any order (FIX on P18); bash's converter takes values P18 refused (FIX);
  // printf with no format assigns nothing (FIX).
  ok('FIX command -p -"$O" read F may write F', enc('O=p; F=--soft; command -p -"$O" read F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('FIX read -t -0.1 F writes F', enc('F=--soft; read -t -0.1 F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('FIX printf -v F with no format writes nothing', !enc('F=--soft; printf -v F; git reset $F').some((x) => x.includes('~')));
  // Pass 17: a let target with a subscript keeps its base name; only printf's last -v binds (FIX on P19).
  ok("FIX let 'F[0]=0' writes F", enc("F=--soft; let 'F[0]=0'; git reset \"${F/0/--hard}\"").some((x) => /@2,~2$/.test(x)));
  ok('FIX printf -v F -v G writes only G', !enc('F=--soft; printf -v F -v G %s --hard; git reset $F').some((x) => x.includes('~')));
  // Pass 18: a let subscript holding = still names its base; only wait's last -p binds (FIX on P20).
  ok("FIX let 'F[0==1]=0' writes F", enc("F=--soft; let 'F[0==1]=0'; git reset \"${F/0/--hard}\"").some((x) => /@2,~2$/.test(x)));
  ok('FIX wait -p F -p G writes only G', !enc('F=--soft; wait -p F -p G; git reset $F').some((x) => x.includes('~')));
  // Pass 19: subscripts nested at any depth; a value flag missing its value (FIX on P21).
  ok("FIX let 'F[A[B[0]]]=0' writes F", enc("A=0; B=0; F=--soft; let 'F[A[B[0]]]=0'; git reset \"${F/0/--hard}\"").some((x) => /@2,~2$/.test(x)));
  ok('FIX read -a F -n writes nothing', !enc('F=--soft; read -a F -n; git reset $F').some((x) => x.includes('~')));
  // Pass 20: one linear subscript scan (P22 was quadratic, FIX: a 42,000-level let; cost cell 420,000
  // levels over 42,000 in batches of 10, HEAD 7-11, P22's innermost-brackets-per-level restored on HEAD
  // past the 60 s child timeout, 94-121 at 42,000 over 4,200, 2026-10-29: bound 35); read stops at its
  // first invalid name (FIX on P22).
  {
    const letOf = (n) => `if false; then let '${'A['.repeat(n) + '0' + ']'.repeat(n)}=0'; fi; F=--soft; read F <<< --hard; git reset $F`;
    ok('FIX a let with 42,000 nested subscripts still writes F', enc(letOf(42000)).some((x) => /@2,~2$/.test(x)));
    const c = costRatio(letOf(420000), letOf(42000), S, { batch: 10 });
    ok(`FIX a let with 420,000 nested subscripts extracts in linear time (ratio ${c.shown} over 42,000, bound 35)`, c.ratio < 35, c.detail);
  }
  ok('FIX read 1bad F writes nothing', !enc('F=--soft; read 1bad F <<< --hard; git reset $F').some((x) => x.includes('~')));
  // Pass 21: fileReadOnly is memoised per substitution text for one top-level extraction (FIX: 20
  // nested eval readers; HEAD took 8 s); read -a and mapfile take a plain identifier. Cost cell 20 levels
  // over 10 in batches of 4, HEAD 1.5-5; without the memo today's lib grows ~3x a level (1.8 s at 10, hours at 20), so the
  // child times out and the cell fails (2026-10-29). Bound 30.
  {
    const evalsOf = (d) => { let nr = 'cat /dev/null'; for (let i = 0; i < d; i++) nr = `if false; then read F; fi; eval "$(${nr})"`; return `${nr}; git reset --hard`; };
    const c = costRatio(evalsOf(20), evalsOf(10), undefined, { batch: 4 });
    ok(`FIX 20 nested eval readers extract in linear time (ratio ${c.shown} over 10, bound 30)`, c.ratio < 30, c.detail);
  }
  ok('FIX read -a F[0] writes nothing', !enc('F=--soft; read -a F[0] <<< --hard; git reset $F').some((x) => x.includes('~')));
  // Pass 22: only the last read -a is checked and written (FIX: a miss HEAD has too); an empty
  // subscript is no name and printf checks every -v (FIX on P24: false refusals).
  ok('FIX read -a BAD[0] -a F writes F', enc('F=--soft; read -a BAD[0] -a F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok("FIX read 'F[]' writes nothing", !enc("F=--soft; read 'F[]' <<< --hard; git reset $F").some((x) => x.includes('~')));
  ok('FIX printf -v 1bad -v F writes nothing', !enc('F=--soft; printf -v 1bad -v F %s --hard; git reset $F').some((x) => x.includes('~')));
  ok("PIN read 'F[ ]' writes F", enc("F=--soft; read 'F[ ]' <<< --hard; git reset $F").some((x) => /@2,~2$/.test(x)));
  // Pass 23: a head naming different commands still runs a builtin write (FIX: a miss HEAD has too);
  // getopts' plain name, a name's closing bracket, declare's option letters (FIX on P25).
  ok('FIX R=echo; R=read; $R F writes F', enc('F=--soft; R=echo; R=read; $R F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok("FIX read 'F[0][0]' writes nothing", !enc("F=--soft; read 'F[0][0]' <<< --hard; git reset $F").some((x) => x.includes('~')));
  ok('FIX declare -z -n R=F writes nothing', !enc('F=--soft; declare -z -n R=F; git reset $F').some((x) => x.includes('~')));
  ok("PIN read 'F[A[0]]' writes F", enc("F=--soft; read 'F[A[0]]' <<< --hard; git reset $F").some((x) => /@2,~2$/.test(x)));
  // Pass 24: a head the fill declines for any reason still runs a builtin write, and an expansion in a
  // subscript (FIX: misses HEAD has too); + turns an attribute off and env runs no builtin (FIX on P26).
  ok('FIX R=""; R=read; $R F writes F', enc('F=--soft; R=""; R=read; $R F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok("FIX read 'F[${N//]/}]' writes F", enc("N=0; F=--soft; read 'F[${N//]/}]' <<< --hard; git reset $F").some((x) => /@2,~2$/.test(x)));
  ok('FIX declare +n -n R=F writes nothing', !enc('F=--soft; declare +n -n R=F; R=--hard; git reset $F').some((x) => x.includes('~')));
  ok('FIX R=read; env $R F writes nothing', !enc('F=--soft; R=read; env $R F <<< --hard; git reset $F').some((x) => x.includes('~')));
  ok('PIN R=read; command $R F writes F', enc('F=--soft; R=read; command $R F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  // Pass 25: fillHead's decline scan was values x uses (P27: 16,000 values x 300 uses ~4 s under
  // --scoped, the git guard's 5 s hook timeout dropping the call; FIX: memoised per value list; cost cell
  // 300 uses over 3, --scoped options, HEAD 1.1-1.5, P27's rescan restored on HEAD 54-57, 2026-10-29:
  // bound 8); a written head, dequoted loop references, $_ and an unquoted heredoc (FIX: misses HEAD has too).
  {
    const vals = Array.from({ length: 16000 }, (_, i) => `R=c${i}`).join('; ');
    const usesOf = (u) => `read Q <<< x; : $Q; ${vals}; ${Array.from({ length: u }, () => '$R x').join('; ')}; echo done`;
    const c = costRatio(usesOf(300), usesOf(3), SCOPED);
    ok(`FIX a head with 16,000 values used 300 times extracts in linear time (ratio ${c.shown} over 3 uses, bound 8)`, c.ratio < 8, c.detail);
  }
  ok('FIX read R <<< read; $R F writes F', enc('F=--soft; read R <<< read; $R F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok("FIX a dequoted loop reference is walked again", enc("F=--soft; for i in 1 2; do eval 'git reset $'\"F\"; read F <<< --hard; done").some((x) => /~2/.test(x)));
  ok('FIX $_ is written', enc('echo --hard; git reset $_').some((x) => /@2,~2$/.test(x)));
  ok('FIX an unquoted heredoc hands \\$F on as $F', enc('F=--soft\nbash <<EOF\nread F <<< --hard\ngit reset \\$F\nEOF').some((x) => /~2/.test(x)));
  // Pass 26: P28 keyed the decline memo by suffix (FIX: 60,000 values used with 250 suffixes, 1 s
  // loose bound, in a child under a timeout), shared it across quoting and dropped token flags.
  // Cost cell (2026-10-29): 250 distinct suffixes over 250 uses of one suffix (a suffix-keyed memo scans
  // the 60,000 values once there, 250 times here), --scoped options: HEAD 0.9-1.4, the P28 key restored
  // on HEAD ~69. Bound 5.
  {
    const vals = Array.from({ length: 60000 }, (_, i) => `R=c${i}`).join('; ');
    const sfxOf = (sfx) => `read Q <<< x; : $Q; ${vals}; ${Array.from({ length: 250 }, (_, i) => `$R/s${sfx(i)} x`).join('; ')}; echo done`;
    const c = costRatio(sfxOf((i) => i), sfxOf(() => 0), SCOPED);
    ok(`FIX a head with 60,000 values and 250 suffixes scans the values once, not per suffix (ratio ${c.shown}, bound 5)`, c.ratio < 5, c.detail);
  }
  ok('FIX a quoted head does not prime a bare head', enc(`F=--soft; R=echo; R='read -r'; "$R" F; $R F <<< --hard; git reset $F`).some((x) => /@2,~2$/.test(x)));
  ok("FIX a use key keeps token flags", enc("T=F; F=--soft; R=echo; R=read; $R '$T'; $R ''$T <<< --hard; git reset $F").some((x) => /@2,~2$/.test(x)));
  // Pass 26 (fresh-context): heredoc unescape in one pass; a regrown value list; implicit writers judged
  // where read, never seeded (FIX on P29).
  ok('FIX a heredoc line ending in \\\\ keeps the next line', sc.extractCommands('bash <<EOF\necho \\\\\\\\\ngit reset --hard\nEOF', S).commands.some((c) => c.words[0] === 'git' && c.words.includes('--hard')));
  ok('FIX a regrown value list is scanned again', enc(`F=--soft; R=echo; S='R=ls; $R x'; eval "$S"; R=read; $R F <<< --hard; git reset $F`).some((x) => /@2,~2$/.test(x)));
  ok('FIX ${!N} with nothing written is not written', !enc('N=F; F=--soft; git reset ${!N}').some((x) => x.includes('~')));
  // Pass 27: P30 rebuilt the decline memo after every rollback (FIX: 23,000 values x 300 rolled-back
  // readings; cost cell 300 readings over 3, --scoped options, HEAD 1.3-1.7, P30's full rebuild restored
  // on HEAD 39-58, 2026-10-29: bound 8); implicit writers through ${!N} (FIX).
  {
    const vals = Array.from({ length: 23000 }, () => 'R=a').join('; ');
    const rollOf = (u) => `read Q <<< x; : $Q; R=$(date); ${vals}; S='R=ls; $R x'; ${Array.from({ length: u }, () => 'eval "$S"').join('; ')}; echo done`;
    const c = costRatio(rollOf(300), rollOf(3), SCOPED);
    ok(`FIX 300 rolled-back readings over 23,000 values extract in linear time (ratio ${c.shown} over 3 readings, bound 8)`, c.ratio < 8, c.detail);
  }
  ok('FIX ${!N} naming $_ is written', enc('N=_; echo --hard; git reset ${!N}').some((x) => /@2,~2$/.test(x)));
  ok('FIX a backslash-quoted heredoc keeps its raw reading', sc.extractCommands('bash <<\\EOF\necho \\\\\ngit reset --hard\nEOF', S).commands.some((c) => c.words[0] === 'git' && c.words.includes('--hard')));
  // Pass 28: ${!N} written unless N's values are plain names neither written nor implicit; a word known
  // only at run time after command / builtin; an appended IFS (FIX: misses HEAD has too).
  ok("FIX ${!N} with N='_[0]' is written", enc("N='_[0]'; echo --hard; git reset ${!N}").some((x) => /@2,~2$/.test(x)));
  ok('FIX command "$O" eval writes every name', enc(`F=--soft; read O <<< -p; command "$O" eval 'read F' <<< --hard; git reset $F`).some((x) => /@2,~2$/.test(x)));
  ok('PIN ${!v} over plain names is not written', !enc('for v in A B; do git push origin "${!v}"; done').some((x) => x.includes('~')));
  // Pass 29: P31 / P32 walked both heredoc readings at every nesting level, 2^depth walks (FIX: eight
  // nested unquoted heredocs fed to bash with 256 backslashes and 3,000 padding lines, ~50 KB; P32 took
  // ~1.8 s, the scope guard dropped the extraction). Cost cell depth 8 over depth 2, HEAD 1.2-1.7, both
  // readings walked at every level on HEAD 75-79 (2026-10-29). Bound 10.
  {
    const nestOf = (depth) => {
      const lines = [];
      for (let k = 2; k <= depth; k++) lines.push(`bash <<E${k}`);
      lines.push('echo ' + '\\'.repeat(256) + 'x');
      for (let i = 0; i < 3000; i++) lines.push(`: line${i} a b c`);
      for (let k = depth; k >= 1; k--) lines.push(`E${k}`);
      return `bash <<E1\nrm -rf "$UNSETVAR/"\n${lines.join('\n')}\n`;
    };
    const c = costRatio(nestOf(8), nestOf(2));
    ok(`FIX eight nested heredocs with a backslash run extract in polynomial time (ratio ${c.shown} over depth 2, bound 10)`, c.ratio < 10, c.detail);
  }
  // Pass 30: every word after command / builtin known only at run time; NAME+=; ${!N} with later
  // values (FIX: misses HEAD has too).
  ok('FIX command $E $A writes every name', enc(`F=--soft; read E <<< eval; A='read F'; command $E $A <<< --hard; git reset $F`).some((x) => /@2,~2$/.test(x)));
  ok('FIX F+=hard is a write', enc('F=--; F+=hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('FIX ${!N} reads a later N', enc('N=F; F=--soft; git reset "${!N}"; [[ --hard =~ .* ]]; N=BASH_REMATCH').some((x) => /@2,~2$/.test(x)));
  // Codex pass 31: indirectPlain rescanned N's whole value history at every use (FIX: 12,000
  // assignments x 3,000 indirect uses; P34 3.4 s). Cost cell 3,000 uses over 30, HEAD 1.8-3.4, the
  // rescan restored on HEAD 37-44 (2026-10-29). Bound 10.
  {
    const usesOf = (u) => "bash -c '" + 'N=A;'.repeat(12000) + ': "${!N}";'.repeat(u) + 'rm -rf "$UNSETVAR/"' + "'";
    const c = costRatio(usesOf(3000), usesOf(30));
    ok(`FIX 3,000 indirect uses over 12,000 values extract in linear time (ratio ${c.shown} over 30 uses, bound 10)`, c.ratio < 10, c.detail);
  }
  ok('FIX a written head through an operator', enc('F=--soft; R=read; read R <<< xread; ${R#x} F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('FIX a quoted head after read IFS writes nothing', !enc('F=--soft; R=echo; read IFS <<< x; "$R" ok; git reset "$F"').some((x) => x.includes('~')));
  // Fresh-context review 9 (pass 31): after command / builtin a word known only at run time may be the
  // command, so a literal option, time or NAME=x behind it still writes (FIX: misses HEAD has too).
  ok('FIX command "$O" -r F writes every name', enc('read O <<< read; F=--soft; command "$O" -r F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('FIX command "$O" X=1 read F writes every name', enc('read O <<< eval; F=--soft; command "$O" X=1 read F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('FIX command "$O" time read F writes every name', enc('read O <<< eval; F=--soft; command "$O" time read F <<< --hard; git reset $F').some((x) => /@2,~2$/.test(x)));
  ok('PIN command -v read F writes nothing', !enc('F=--soft; command -v read F; git reset $F').some((x) => x.includes('~')));
  // The tokenizer's heredoc `tagEscaped` (K9): a backslash anywhere in the tag; `quoted` unchanged.
  {
    const { tokenize } = require(path.join(LIB, 'shell-tokenize.js'));
    const tag = (t) => tokenize(`bash <<${t}\necho \\$x\nEOF\n`).tokens.filter((x) => x.kind === 'heredoc').map((x) => `${x.quoted}/${!!x.tagEscaped}`).join();
    const want = { EOF: 'false/false', '\\EOF': 'false/true', 'E\\OF': 'false/true', 'EO\\F': 'false/true', '-\\EOF': 'false/true',
      "'EOF'": 'true/false', '"EOF"': 'true/false', "$'EOF'": 'true/false', 'E\\\nOF': 'false/false' };
    for (const [t, w] of Object.entries(want)) ok(`FIX heredoc tag ${JSON.stringify(t)} is ${w} (quoted/tagEscaped)`, tag(t) === w, tag(t));
  }
  // A body under an escaped tag reaches its shell raw: its unescaped reading is not bash's (FIX: a false
  // refusal P33–P35 had; bash runs echo only). Under an unquoted tag the same body resets (PIN).
  const gitHard = (s) => sc.extractCommands(s, S).commands.some((c) => c.words[0] === 'git' && c.words.includes('--hard'));
  ok('FIX an escaped tag reads its body raw only', !gitHard('bash <<\\EOF\necho \\\\\\; git reset --hard\nEOF'));
  ok('PIN an unquoted tag also reads the body unescaped', gitHard('bash <<EOF\necho \\\\\\; git reset --hard\nEOF'));
  ok('PIN an escaped tag inside an unescaped body is read raw there', gitHard('bash <<E1\nbash <<\\E2\necho \\\\\\; git reset --hard\nE2\nE1'));
  // Fresh-context review 10: bash's (unescaped) chain left its assignments in the table, so `\\IFS=x`
  // (a word raw, `IFS=x` unescaped) made a later `$F` unknown with its literal dropped (FIX: P33–P36
  // were less strict than HEAD there); HEAD's raw chain keeps its table effects (PIN).
  ok('FIX an unescaped heredoc reading leaves the table as the raw reading does', gitHard('F=--hard\nbash <<EOF\n\\\\IFS=x\nEOF\ngit reset $F'));
  ok('PIN the reading still resolves its own body', gitHard('bash <<EOF\nF=--hard\ngit reset \\$F\nEOF'));
  // Fresh-context review 11: P37 marked and restored the whole table per heredoc (names x heredocs:
  // 5,000 names and 2,500 heredocs, 48 KB, took 6.1 s). FIX: the chain journals what it assigns (cost
  // cell 2,500 heredocs over 25, --scoped options, HEAD 2.2-3.1, P37's whole-table mark restored on HEAD
  // 61-80, 2026-10-29: bound 12). bash's-chain values still reach `${!N}` (FIX: an in-ruling miss P37
  // brought in).
  {
    const A = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ';
    const nm = (i) => { let s = ''; do { s += A[i % 52]; i = Math.floor(i / 52); } while (i > 0); return s; };
    const docsOf = (h) => {
      const parts = ['A=$B; G=$F; $G x; read F <<< y'];
      for (let i = 0; i < 5000; i += 400) parts.push(Array.from({ length: Math.min(400, 5000 - i) }, (_, k) => `${nm(i + k)}=`).join(';'));
      for (let g = 0; g < h; g += 16) { const k = Math.min(16, h - g); parts.push('sh' + ' <<E'.repeat(k)); for (let i = 0; i < k; i++) parts.push('#\\\\\nE'); }
      parts.push('rm -rf "$UNSETVAR/"');
      return parts.join('\n');
    };
    const c = costRatio(docsOf(2500), docsOf(25), SCOPED);
    ok(`FIX 2,500 heredocs over 5,000 names roll bash's chain back in its own assignments (ratio ${c.shown} over 25 heredocs, bound 12)`, c.ratio < 12, c.detail);
  }
  // Fresh-context review 12: bash's chain read an escaped `\$S` head as spliced code (50 lines over a
  // 64-command S: 3,302 records, HEAD 52; the git guard's per-record loop ran past 5 s on 494 bytes),
  // and a body both readings parse alike was recorded twice. FIX: a body escaping a `$` is walked as the
  // inner shell's own text (word-split heads), and bash's-chain records the raw chain already holds are
  // dropped where neither changes directory.
  {
    const VAL = Array.from({ length: 64 }, (_, i) => `c${i}`).join(';');
    const n = sc.extractCommands(`S='${VAL}'\nbash <<EOF\n${'\\$S\n'.repeat(50)}# \\\\\nEOF\ngit push origin --force`, S).commands.length;
    ok(`FIX an escaped \\$S head in an unquoted heredoc takes no code reading in bash's chain (${n} records, bound 200; P38 3,302)`, n < 200, `${n}`);
    const twin = sc.extractCommands("S='x;y'\nbash <<EOF\n$S\n# \\\\\nEOF", S).commands;
    ok('FIX a body both readings parse alike is recorded once', twin.length === 4 && !twin.some((c) => c.unescaped), twin.map((c) => c.words.join(' ')).join(' | '));
    const cdTwin = sc.extractCommands("bash <<EOF\ncd /x\n# \\\\\nEOF", S).commands;
    ok('PIN a chain that changes directory keeps its records', cdTwin.some((c) => c.unescaped), cdTwin.map((c) => c.words.join(' ')).join(' | '));
  }
  // Fresh-context review 13: in a body that escapes a `$`, bash's chain is walked word-split, so a
  // spliced `$W` head bash's reading runs as code lost its write (FIX: scanWrites marks it; its commands
  // are not listed — PIN, the stated HEAD-equal residual).
  ok('FIX a spliced head bash runs as code still writes in a body escaping a $', enc("W='true; read F <<< --hard'\nbash <<EOF\n: \\\\'\n$W\n: \\\\'\ngit reset \\$F\nEOF").some((x) => /~2/.test(x)));
  // Brief 2 (2026-10-14) closes this stated residual: the outer shell pastes X into the backticks and bash runs
  // the reset (ground truth, reports/2026-10-14-presteer-extractor-argument-slot-splice-evidence/), so the
  // pasted reading lists it. Was `PIN its commands are not listed` (the HEAD-equal residual).
  ok('FIX (brief 2) a value pasted into backticks in an escaping heredoc is read: its reset is listed', sc.extractCommands("X='true; git reset --hard'\nbash <<EOF\necho \\$HOME\necho \\`$X\\`\nEOF", S).commands.some((c) => c.words.join(' ') === 'git reset --hard'));
  ok("FIX a value only bash's heredoc reading assigns still reaches ${!N}", enc('bash <<EOF\nN=G\nfor i in 1 2; do git reset "\\${!N}"; : \\\\\' ; N=_ ; : --hard ; # \'\ndone\nEOF').some((x) => /~2/.test(x)));
  // Fresh-context review 14: the write scan sat behind the fill's gates (more than 16 values, a literal
  // IFS, a substitution in a value) and never ran for a `${!N}` head; and a spliced head was filled with
  // its value's whole text, once per use (lines x value length). FIX: the scan runs first, a `${...}`
  // head the fill left marks every name written, and the head is declined (left as written, completed
  // at run time). The scan rescans a value per new suffix up to 4, then marks every name (FIX / PIN).
  {
    const body = (head) => `bash <<EOF\n: \\\\'\n${head}\n: \\\\'\ngit push origin \\$F\nEOF`;
    const many = Array.from({ length: 17 }, (_, i) => `[ -n "$x${i}" ] && W='true; : ${i}'`).join('\n');
    ok('FIX a spliced head with more than 16 values still has its writes scanned', enc(`${many}\nW='true; read F <<< --force'\n${body('$W')}`).some((x) => /~3/.test(x)));
    ok('FIX … under a literal IFS', enc(`IFS=:; W='true; read F <<< --force'\n${body('$W')}`).some((x) => /~3/.test(x)));
    ok('FIX … with a substitution in its value', enc(`W="true; read F <<< --force$(:)"\n${body('$W')}`).some((x) => /~3/.test(x)));
    ok('FIX a value a substitution made marks every name written there', enc(`W="$(cat f)"\n${body('$W')}`).some((x) => /~3/.test(x)));
    ok('FIX a ${!N} head there marks every name written', enc(`W='true; read F <<< --force'; N=W\n${body('${!N}')}`).some((x) => /~3/.test(x)));
    const cs = sc.extractCommands(`W=':;:;:'\n${body('$W')}`, S).commands;
    ok("FIX the spliced head is left as written, not filled with the value's text", !cs.some((c) => c.words[0] === ':;:;:') && cs.some((c) => c.words[0] === '$W'), cs.map((c) => c.words.join(' ')).join(' | '));
    const sfx = (n) => `W=':;:'\nbash <<EOF\n: \\\\'\n${Array.from({ length: n }, (_, i) => '${W}' + i).join('\n')}\n: \\\\'\ngit push origin \\$F\nEOF`;
    ok('FIX a fifth distinct suffix on one value marks every name written', enc(sfx(5)).some((x) => /~3/.test(x)));
    ok('PIN four do not', !enc(sfx(4)).some((x) => /~3/.test(x)));
  }
  // Fresh-context review 15: a value that assigns its own name is cut back and re-generated by each
  // write scan's rollback, so P41's per-generation memo rescanned it at every use (200 uses of W over V,
  // 2 KB: --scoped 6.8 s); and the library default (no judgeHead) walked each spliced value as code per
  // use in an escaping body (150 x 150 self-assigning values, 2 KB: 6.3 s). FIX: a scan budget per value
  // list per extraction (then every name written), and resolveHead there scans the writes and takes the
  // head as read (not listed, not opaque: the deny check refuses an opaque body). Cost cells n = 200 over
  // 25 (2026-10-29): --scoped in batches of 25, HEAD 11-21 (superlinear on its own), the budget removed
  // 430-510, bound 100; library default in batches of 12, HEAD 4-11, the escInner arm removed 562-911,
  // bound 80.
  {
    const fence = (lines) => `bash <<EOF\n: \\\\'\n${lines}: \\\\'\necho \\$X\nEOF\ngit reset --hard`;
    const cube = (n) => `V='${['V=1'].concat(Array(n).fill(':')).join('; ')}'\nW='${['W=1'].concat(Array(n).fill('$V')).join('; ')}'\n${fence('$W\n'.repeat(n))}`;
    const m1 = (n) => `${"W='W=1;:'\n".repeat(n)}${fence('$W\n'.repeat(n))}`;
    const a = costRatio(cube(200), cube(25), SCOPED, { batch: 25 });
    ok(`FIX a self-assigning value scanned at every use stays bounded under --scoped (ratio ${a.shown} over n 25, bound 100)`, a.ratio < 100, a.detail);
    const b = costRatio(m1(200), m1(25), undefined, { batch: 12 });
    ok(`FIX … and the library default takes a spliced head in an escaping body as read (ratio ${b.shown} over n 25, bound 80)`, b.ratio < 80, b.detail);
    const cs = sc.extractCommands("W='true; read F <<< --hard'\nbash <<EOF\n: \\\\'\n$W\n: \\\\'\ngit reset \\$F\nEOF").commands;
    ok('PIN the library default lists no command from that head', !cs.some((c) => c.words[0] === 'true'), cs.map((c) => c.words.join(' ')).join(' | '));
  }
  // Fresh-context review 9: P33–P35 walked an unescaped reading off every raw nesting level (depth
  // squared). FIX: the time for eight nested unquoted heredocs (256 backslashes, a runtime write that
  // re-walks the string) over the same input with every tag quoted (one reading per level): P35 ~10,
  // P36 ~2.5. Eight is the most MAX_DEPTH reads (deeper levels go opaque), so the separation cannot
  // grow with depth. Cost cell (2026-10-29): 3,000 padding lines, the quoted input in batches of 3,
  // best of five: HEAD 2.0-3.4 (load up to ~130), `if (raw) return;` dropped from heredocBody on HEAD
  // 11.4-14.5. Bound 6. Unbatched (one quoted run per sample) HEAD read 9.7 at load ~100: the quoted
  // run, a third the length, slipped between preemptions the unquoted run took.
  {
    const mk = (q) => {
      const l = [];
      for (let k = 2; k <= 8; k++) l.push(q ? `bash <<'E${k}'` : `bash <<E${k}`);
      l.push('echo ' + '\\'.repeat(256) + 'x');
      for (let i = 0; i < 3000; i++) l.push(`: line${i} a b c`);
      for (let k = 8; k >= 1; k--) l.push(`E${k}`);
      return `A=$B; G=$F; $G x; read F <<< y\nbash <<${q ? "'E1'" : 'E1'}\nrm -rf "$UNSETVAR/"\n${l.join('\n')}\n`;
    };
    const c = costRatio(mk(false), mk(true), undefined, { reps: 5, batch: 3 });
    ok(`FIX nested unquoted heredocs cost two readings per level, never depth squared (ratio ${c.shown}, bound 6)`, c.ratio < 6, c.detail);
  }
}

// HINT_OFF_RE in linear time (2026-10-29, hooks docs/decisions.md 2026-10-29 HINT_OFF_RE row). A string
// that defines a function or alias, or holds eval / enable / hash, gets no path hints. The old regex
// started a name at every character of a word, so a long unbroken word cost O(n²): 1.1-1.6 s at 64 K,
// and the git guard refused a benign `git status; echo <126 KB hex>` past its deadline. The change
// starts a name only at a word's first character (leading digits allowed: bash runs `1f() { …; }`)
// and keeps the match set — replayed equal on the 60-day corpus. TIME reds the old regex; MATCH pins
// the set on the regex itself; WIRE reads it through extractCommands' hints.
{
  const re = sc.HINT_OFF_RE;
  ok('TIME HINT_OFF_RE is exported', re instanceof RegExp, `got ${typeof re}`);
  const _B10 = scaled(10);  // TIME bound (ms), scaled by load (AC-2)
  if (re instanceof RegExp) {
    for (const [name, w] of [['a 64 K-char letter word', 'x'.repeat(65536)], ['a 64 K-char hex word', 'deadbeef'.repeat(8192)], ['a 64 K-char digit-led word', '7'.repeat(32768) + 'a_9'.repeat(10923)]]) {
      let best = 1e9;
      for (let k = 0; k < 3; k++) { const t = process.hrtime.bigint(); re.test(`git status; echo ${w}`); best = Math.min(best, Number(process.hrtime.bigint() - t) / 1e6); }
      ok(`TIME HINT_OFF_RE tests ${name} in < ${_B10} ms (${best.toFixed(2)} ms)`, best < _B10, `${best.toFixed(2)} ms, bound ${_B10}`);
    }
    for (const s of ['function f { :; }', 'function\tg', 'f() { :; }', 'f ( ) ( : )', 'f()\n{ :; }', 'f()\r\n\t{ :; }', 'f() [[ -n x ]]',
      'f() if :; then :; fi', 'f() while :; do :; done', 'f() for i in 1; do :; done', 'f() case x in esac', 'f() select x; do :; done',
      'f() until :; do :; done', '1f() { :; }', '12_ab9() { :; }', '_() { :; }', '$f() { :; }', 'a.b() { :; }', 'x-1f() { :; }',
      'alias x=y', 'eval :', 'enable -n echo', 'hash -r', 'echo "f() {"']) {
      ok(`MATCH hints off: ${JSON.stringify(s)}`, re.test(s) === true);
    }
    for (const s of ['f()', 'f() ', 'echo f() x', 'f(x) { :; }', '123() { :; }', '1 () { :; }', 'f() iffy', 'f() fi', 'f() [ x ]',
      'f(\n) { :; }', 'f\n() { :; }', 'myfunction f', 'function', 'function 1', 'echo evaluate', 'aliases', 'rehash', 'enabled',
      'git status; echo ' + 'deadbeef'.repeat(64)]) {
      ok(`MATCH hints kept: ${JSON.stringify(s)}`, re.test(s) === false);
    }
  }
  const O = { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true, pathHints: true };
  const hinted = (frag) => {
    const g = sc.extractCommands(`D=$(mktemp -d); git -C "$D" status; ${frag}`, O).commands.find((c) => c.words[0] === 'git');
    return !!(g && g.hints && g.hints.length);
  };
  ok('WIRE a digit-led function definition turns the git command\'s path hints off', !hinted('1f() { :; }'));
  ok('WIRE a non-definition `echo f() x` keeps them', hinted('echo f() x'));
  let best = 1e9;
  for (let k = 0; k < 3; k++) { const t = process.hrtime.bigint(); sc.extractCommands('git status; echo ' + 'deadbeef'.repeat(8192), O); best = Math.min(best, Number(process.hrtime.bigint() - t) / 1e6); }
  const _B500 = scaled(500);  // WIRE bound (ms), scaled by load (AC-2)
  ok(`WIRE extracting a 64 K hex word with path hints on stays far below the guard deadline (${best.toFixed(0)} ms, bound ${_B500})`, best < _B500, `${best.toFixed(0)} ms`);
}

// Brief 2 (2026-10-14): an argument value the outer shell splices into a body is read as code — the contract
// the consumers read. Shapes and bash ground truth: reports/2026-10-14-presteer-extractor-argument-slot-splice-evidence/.
// FIX cells fail on the e41408e0 lib.
{
  const ex = (c) => sc.extractCommands(c);
  const w = (r) => r.words.join(' ');
  const scoped = (c) => require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), '--scoped'], { input: c, encoding: 'utf8', timeout: _T20000 }).stdout || '';
  const _B1500 = scaled(1500);  // AS-E12/E13/E16 wall-clock bound (ms), scaled by load (AC-2)
  let r = ex(`X='a; git reset --hard'; bash -c "echo $X"`).commands;
  ok('AS-E1 FIX the pasted reading lists git reset --hard, tagged with the reference in via', r.some((c) => w(c) === 'git reset --hard' && (c.via || []).includes('$X')), r.map((c) => `${w(c)} [${(c.via || []).join('>')}]`).join(' | '));
  r = ex(`bash -c 'bash -c "echo $1"' _ 'a; git reset --hard'`).commands;
  ok('AS-E2 FIX a pasted positional is tagged braced (${1}), so gh-issue-write reads it as not fully known', r.some((c) => w(c) === 'git reset --hard' && (c.via || []).includes('${1}')), r.map((c) => `${w(c)} [${(c.via || []).join('>')}]`).join(' | '));
  r = ex(`X='a; echo q | xargs rm -rf'; bash -c "echo $X"`).commands;
  const xr = r.filter((c) => w(c) === 'rm -rf' && (c.via || []).includes('$X'));
  ok('AS-E3 FIX in the pasted reading a route tag stays last (xargs after the reference)', xr.length > 0 && xr.every((c) => c.via[c.via.length - 1] === 'xargs'), r.map((c) => `${w(c)} [${(c.via || []).join('>')}]`).join(' | '));
  r = ex(`X='a; git clean -fd'; eval "echo $X; cd /tmp"`).commands;
  const gi = r.findIndex((c) => w(c) === 'git clean -fd'), ci = gi === -1 ? -1 : r.findIndex((c) => c.words[0] === 'cd' && c.scope !== r[gi].scope);
  ok('AS-E4 FIX the extra reading comes before the baseline\'s cd, in a scope of its own', gi !== -1 && ci !== -1 && gi < ci, r.map((c) => `${w(c)} @${c.scope}`).join(' | '));
  r = ex(`X='a; git reset --hard'; env -S "echo $X"`).commands;
  ok('AS-E5 PIN env -S only splits: no git command from env -S "echo $X"', !r.some((c) => c.words[0] === 'git'), r.map(w).join(' | '));
  r = ex(`bash -c 'X="a; git reset --hard"; echo $X'`).commands;
  ok('AS-E6 PIN an inner assignment the inner shell expands is one echo (brief AC-2)', !r.some((c) => c.words[0] === 'git') && r.some((c) => c.words[0] === 'echo'), r.map(w).join(' | '));
  const over = "for A in 'a;' 'b;' 'c;' 'd;' 'e;' 'f;' 'g;' 'h;' 'x; g'; do :; done; for B in 1 2 3 4 5 6 7 'it reset --hard'; do :; done; bash -c \"echo ${A}${B}\"";
  const eo = ex(over);
  ok('AS-E7 FIX past 64 combinations the library default records the body as unreadable (too many readings)', eo.opaque.some((o) => /too many readings/.test(o.reason || '')), JSON.stringify(eo.opaque).slice(0, 300));
  ok('AS-E8 FIX … and --scoped carries the explicit overflow record (no words, field ending in !)', /\u00000\u0000[0-9.]+\+?!\u0000/.test('\u0000' + scoped(over)), JSON.stringify(scoped(over)).slice(0, 300));
  r = ex(`X='a; git reset --hard'; bash -c "echo \\$X"`).commands;
  ok('AS-E9 PIN a fully escaped reference is not pasted (the body reached its shell unexpanded)', !r.some((c) => c.words[0] === 'git'), r.map(w).join(' | '));
  // C1's battery: a real 60-day call pasted one loop variable three times into one body and C1 combined per
  // occurrence (5 x 5 x 5 = 125, past the cap: refused). Bash pastes one value per name.
  const e11 = ex(`for f in 'a;' 'b;' 'c;' 'd;' 'e;'; do bash -c "echo $f $f $f"; done`);
  ok('AS-E11 PIN one value per name: a loop variable read three times in a body is 5 readings, never an overflow', !e11.opaque.length && e11.commands.filter((c) => (c.via || []).includes('$f') && c.words[0] === 'echo').length <= 10, `opaque ${JSON.stringify(e11.opaque).slice(0, 120)}; ${e11.commands.length} records`);
  // Pass 2 (Astra, F1.2): a 393-byte chain of expanding assignments was re-expanded as a binary tree (C2: past
  // 6 s). C3 memoises each name's values once per reading and charges a work budget: bounded.
  {
    const t0 = Date.now();
    const rr = require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), '--scoped'], { input: "A0=''; A1=\"$A0$A0\"; A2=\"$A1$A1\"; A3=\"$A2$A2\"; A4=\"$A3$A3\"; A5=\"$A4$A4\"; A6=\"$A5$A5\"; A7=\"$A6$A6\"; A8=\"$A7$A7\"; A9=\"$A8$A8\"; A10=\"$A9$A9\"; A11=\"$A10$A10\"; A12=\"$A11$A11\"; A13=\"$A12$A12\"; A14=\"$A13$A13\"; A15=\"$A14$A14\"; A16=\"$A15$A15\"; A17=\"$A16$A16\"; A18=\"$A17$A17\"; A19=\"$A18$A18\"; A20=\"$A19$A19\"; A21=\"$A20$A20\"; A22=\"$A21$A21\"; A23=\"$A22$A22\"; A24=\"$A23$A23\"; bash -c \"echo $A24\"; git status", encoding: 'utf8', timeout: _T20000 });
    const ms = Date.now() - t0;
    ok(`AS-E12 FIX a 24-deep chain of expanding assignments pasted into a body stays bounded (${ms} ms, bound ${_B1500})`, rr.status === 0 && ms < _B1500, `${ms} ms, status ${rr.status}, signal ${rr.signal}`);
  }
  // Pass 3 (fresh context, F5.1): nothing capped the total pasted text — 64 readings of a 32 KB value took the
  // git guard 56 s on a 450-byte command. C5 caps it per extraction (PASTE_TOTAL).
  {
    const t0 = Date.now();
    const rr = require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), '--scoped'], { input: "X=':;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;:;'; for V in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 61 62 63 64; do :; done; bash -c \"echo $X $V\"; bash -c \"echo $X $V\"; bash -c \"echo $X $V\"; bash -c \"echo $X $V\"; git reset --hard", encoding: 'utf8', timeout: _T20000, maxBuffer: 1 << 26 });
    const ms = Date.now() - t0;
    const bytes = (rr.stdout || '').length;
    ok(`AS-E13 FIX a 1.3 KB command pasting a doubling chain stays bounded (${ms} ms, bound ${_B1500}; ${bytes} B out, bound 200000, HEAD 130644)`, rr.status === 0 && ms < _B1500 && bytes < 200000, `${ms} ms, ${bytes} B, status ${rr.status}, signal ${rr.signal}`);
  }
  // The pasted readings' records are bounded too: one 32 KB reading of `:;` was 16K records, 1.1 s in the git
  // guard (HEAD 59 ms). A record a reading repeats word for word is dropped (C13, when no reading changes
  // directory), so these 16K collapse to one and the stream stays short with nothing refused; the reset after
  // the body is still listed.
  {
    const rr = require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), '--scoped'], { input: "A0=':;'; A1=\"$A0$A0\"; A2=\"$A1$A1\"; A3=\"$A2$A2\"; A4=\"$A3$A3\"; A5=\"$A4$A4\"; A6=\"$A5$A5\"; A7=\"$A6$A6\"; A8=\"$A7$A7\"; A9=\"$A8$A8\"; A10=\"$A9$A9\"; A11=\"$A10$A10\"; A12=\"$A11$A11\"; A13=\"$A12$A12\"; A14=\"$A13$A13\"; bash -c \"echo $A14\"; git reset --hard", encoding: 'utf8', timeout: _T20000, maxBuffer: 1 << 26 });
    const out = rr.stdout || '';
    ok(`AS-E14 PIN a 32 KB pasted reading of \`:;\` emits no 16K records (${out.length} B out, bound 4096) and keeps the later reset`, rr.status === 0 && out.length < 4096 && /\0git\0reset\0--hard(\0|$)/.test(out), `${out.length} B, status ${rr.status}, head ${JSON.stringify(out.slice(0, 40))}`);
  }
  // Past PASTE_RECORDS distinct records the reading is taken back and the body overflows: a stream led by the
  // `!` record, the reset after the body still listed (C14: 1,100 distinct commands in one pasted value).
  {
    const val = Array.from({ length: 1100 }, (_, i) => `:${i + 1};`).join('');
    const rr = require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), '--scoped'], { input: `X='a;${val}'; bash -c "echo $X"; git reset --hard`, encoding: 'utf8', timeout: _T20000, maxBuffer: 1 << 26 });
    const out = rr.stdout || '';
    ok(`AS-E14b FIX past the record budget a pasted reading of 1,100 distinct commands overflows (${out.length} B out)`, rr.status === 0 && /^0\0[^\0]*!\0/.test(out) && /\0git\0reset\0--hard(\0|$)/.test(out), `${out.length} B, status ${rr.status}, head ${JSON.stringify(out.slice(0, 40))}`);
  }
  // Pass 13a: env -S's split reading runs its argv in env's own process. A `cd` it lists is in a scope of its own,
  // never the caller's (C15 / C16 put it in scope 0, so the git guard judged a later `git clean -fdx` in /tmp).
  {
    const f = (require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), '--scoped'], { input: "env -S 'cd /tmp'; git clean -fdx", encoding: 'utf8' }).stdout || '').split('\0');
    const cds = [];
    for (let i = 0; i + 1 < f.length;) { const n = Number(f[i]); if (!Number.isInteger(n) || n < 0) break; const sc = f[i + 1].replace(/[+@!].*$/, ''); if (f[i + 2] === 'cd') cds.push(sc); i += 2 + n; }
    ok('AS-E15 PIN an env -S string\'s cd is never in the caller\'s scope', cds.length > 0 && cds.every((sc) => sc !== '0'), JSON.stringify(cds));
  }
  // Pass 13a: a reading's records share its `via` (every pasted name); the record dedup serialized it per record,
  // n^2 in the names: one body pasting 6,144 names took 2.3 s to extract (HEAD 140 ms).
  {
    const names = Array.from({ length: 6144 }, (_, i) => `X${i}`);
    const input = names.map((x) => `${x}='a;'; `).join('') + `bash -c "echo ${names.map((x) => '$' + x).join(' ')}"; git reset --hard`;
    const t0 = Date.now();
    const rr = require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), '--scoped'], { input, encoding: 'utf8', timeout: _T20000, maxBuffer: 1 << 26 });
    const ms = Date.now() - t0;
    ok(`AS-E16 PIN a body pasting 6,144 names extracts in time (${ms} ms, bound ${_B1500})`, rr.status === 0 && ms < _B1500 && /\0git\0reset\0--hard(\0|$)/.test(rr.stdout || ''), `${ms} ms, status ${rr.status}, signal ${rr.signal}`);
  }
  // Pass 14b's questions: the clean / checkout / switch / add arms ask git whether a directory is a primary (about
  // 4 ms per new directory), so such records cost the git-guard budget 4: 448 `cd …; git clean -f` records in 64
  // readings overflow (C18 weighed them 1 and the guard took 1.9 s on a loaded machine).
  {
    const pre = 'ABCDEF'.split('').map((c) => `${c}=\${${c}:-1}; `).join('');
    const refs = 'ABCDEF'.split('').map((c) => '$' + c).join('');
    const body = Array.from({ length: 7 }, (_, i) => `cd /tmp/d${refs}-${i}; git clean -f`).join('; ');
    const rr = require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), '--scoped'], { input: `${pre}V="'x'"; bash -c "echo $V; ${body}"; git push origin +main`, encoding: 'utf8', timeout: _T20000, maxBuffer: 1 << 26 });
    const out = rr.stdout || '';
    ok('AS-E17 FIX 448 pasted `cd …; git clean -f` records overflow on the git-guard budget (weight 4 each)', rr.status === 0 && /^0\0[^\0]*!\0/.test(out), `status ${rr.status}, head ${JSON.stringify(out.slice(0, 40))}`);
  }
  // Pass 15 and the per-kind table (pass14-C19/arm-cost): a unit is one git record judged in a repository directory
  // (about 4.7 ms at load 20), 256 of them per extraction; a commit record (its arm checks every pathspec directory
  // against a declared shared primary, about 13 ms, warn-only) costs 4. 100 pasted commits and 300 pasted
  // `cd …; git status` pairs overflow (C19 weighed a commit 1; C20 priced a unit at 0.7 ms, 1,024 per extraction).
  {
    const val = (n, t) => Array.from({ length: n }, (_, i) => t.replace('{i}', String(i))).join('; ');
    const run = (v) => require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), '--scoped'], { input: `V='true; ${v}'; bash -c "echo $V"; git push origin +main`, encoding: 'utf8', timeout: _T20000, maxBuffer: 1 << 26 });
    const c = run(val(100, 'git commit -m x -- q{i}'));
    ok('AS-E18 FIX 100 pasted commit records overflow on the git-guard budget (4 units each)', c.status === 0 && /^0\0[^\0]*!\0/.test(c.stdout || ''), `status ${c.status}, head ${JSON.stringify((c.stdout || '').slice(0, 40))}`);
    const g = run(val(300, 'cd q{i}; git status'));
    ok('AS-E19 FIX 300 pasted git records overflow on the git-guard budget (256 units)', g.status === 0 && /^0\0[^\0]*!\0/.test(g.stdout || ''), `status ${g.status}, head ${JSON.stringify((g.stdout || '').slice(0, 40))}`);
  }
  // Pass 16's lead: the git guard judges a record once per candidate directory its scope holds, and each alternative
  // of an earlier `cd` multiplies them — two 16-valued cds before 255 pasted git records took the guard 26 s. C22
  // charged that per directory and pass 17 found it refusing ordinary loops (operator, 2026-10-15: dropped; the
  // guard's own deadline fails closed on the cost instead). 4 pasted records under 256 directories do not overflow.
  {
    const loop = (n, xs) => `for ${n} in ${xs.join(' ')}; do :; done; `;
    const ds = Array.from({ length: 16 }, (_, i) => `q${i}`);
    const es = Array.from({ length: 16 }, (_, i) => `sub${i}`);
    const body = Array.from({ length: 4 }, (_, i) => `git status -- f${i}`).join('; ');
    const input = `${loop('D', ds)}${loop('E', es)}cd $D; cd $E; V='true; ${body}'; bash -c "echo $V"; git push origin +main`;
    const rr = require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), '--scoped'], { input, encoding: 'utf8', timeout: _T20000, maxBuffer: 1 << 26 });
    let pasted = 0;
    for (let f = (rr.stdout || '').split('\0'), i = 0; i + 1 < f.length;) {
      const n = Number(f[i]);
      if (n > 1 && f[i + 2] === 'git' && f[i + 3] === 'status') pasted++;
      i += n + 2;
    }
    ok('AS-E20 PIN 4 pasted git records under 256 candidate directories do not overflow (no per-directory charge)', rr.status === 0 && !/^0\0[^\0]*!\0/.test(rr.stdout || '') && pasted === 4, `status ${rr.status}, pasted git status ${pasted}, head ${JSON.stringify((rr.stdout || '').slice(0, 40))}`);
  }

  r = ex(`X='status --short'; bash -c "git $X"`).commands;
  ok('AS-E10 PIN a plain value triggers no extra reading', r.filter((c) => c.words[0] === 'git').length === 1, r.map(w).join(' | '));
}

// Brief 3 (2026-11-04): brace expansion — bash brace-expands every word of a simple command but its leading
// assignments, so `git reset --{hard,}` runs `git reset --hard --`. Shapes and bash ground truth:
// reports/2026-11-04-presteer-extractor-brace-expansion-evidence/. FIX cells fail on the efd98248 lib (and its
// tokenizer, which carries no K11 flags); PIN cells pass on both.
console.log('--- brace expansion (brief 3, 2026-11-04) ---');
{
  const ex = (c, o) => sc.extractCommands(c, o);
  const w = (r) => r.words.join(' ');
  const scoped = (c) => require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), '--scoped'], { input: c, encoding: 'utf8', timeout: _T20000 }).stdout || '';
  const cmds = (c, o) => ex(c, o).commands.map(w);
  let r = cmds('git reset --{hard,}');
  ok('BR1 FIX top level: `git reset --{hard,}` is `git reset --hard --` (AC-1)', r.includes('git reset --hard --'), JSON.stringify(r));
  r = cmds(`S='git reset {--hard,}'; eval "$S"`);
  ok('BR2 FIX an eval of a value holding `{--hard,}` runs `git reset --hard` (AC-1)', r.includes('git reset --hard'), JSON.stringify(r));
  r = scoped(`S='git reset {--hard,}'; eval "$S"`).split('\0');
  ok('BR2b FIX … and the --scoped stream the git guard reads carries --hard', r.includes('--hard'), JSON.stringify(r.slice(0, 12)));
  r = cmds('{git,reset} --hard');
  ok('BR3 FIX a brace-expanded command name: `{git,reset} --hard` is `git reset --hard`', r.includes('git reset --hard'), JSON.stringify(r));
  r = cmds('bash -c "git reset --{hard,}"');
  ok('BR4 FIX a body: bash -c parses its own braces', r.includes('git reset --hard --'), JSON.stringify(r));
  r = cmds('git reset --h{ard,} x');
  ok('BR5 FIX a group inside the word', r.includes('git reset --hard --h x'), JSON.stringify(r));
  // AC-2: a brace in a quoted word, a group bash does not expand, and an expanded value stay literal.
  const lit = (label, c, want) => {
    const e = ex(c, { fillTopLevel: true }).commands.filter((x) => x.words[0] === 'git');
    ok(label, e.length === 1 && w(e[0]) === want && e[0].unresolvedAt === undefined, JSON.stringify(e));
  };
  lit('BR6 PIN a double-quoted brace stays literal and known (AC-2)', 'git reset "--{hard,}"', 'git reset --{hard,}');
  lit('BR7 PIN a single-quoted brace stays literal and known (AC-2)', "git reset '--{hard,}'", 'git reset --{hard,}');
  lit('BR8 PIN an escaped brace stays literal and known (AC-2)', 'git reset --\\{hard,}', 'git reset --{hard,}');
  lit('BR9 PIN no comma and no sequence: `{hard}` stays literal (AC-2)', 'git reset --{hard}', 'git reset --{hard}');
  lit('BR10 PIN an invalid sequence `{1..b}` stays literal (AC-2)', 'git reset {1..b}', 'git reset {1..b}');
  lit('BR11 PIN an assignment value is not brace-expanded, nor is the value it gives (AC-2)', 'X={--hard,}; git reset $X', 'git reset {--hard,}');
  lit('BR12 PIN the inside of ${…} is not a brace group', 'git reset ${X:-{--hard,}}', 'git reset {--hard,}');
  // A word holding a quoted brace character beside an unquoted one: which braces bash sees is not knowable.
  r = ex('git reset {--hard,"x,"}', { fillTopLevel: true }).commands.filter((x) => x.words[0] === 'git');
  ok('BR13 FIX a word with quoted and unquoted brace characters is unknown (the reset arm judges it)', r.length === 1 && r[0].unresolvedAt === 2, JSON.stringify(r));
  r = scoped('git reset {--hard,"x,"}').split('\0');
  ok('BR13b FIX … and it rides the --scoped unknown list', /@(?:[^%]*,)?2(?:[,%]|$)/.test(r.find((x) => x.includes('@')) || ''), JSON.stringify(r.slice(0, 8)));
  r = ex('{X=1,} git reset --hard').commands;
  ok('BR14 FIX a command name expanding to an assignment-shaped word is unknown (bash runs it as a name)', r.some((c) => c.words[0] === '{X=1,}' && (c.unknown || []).includes(0)), JSON.stringify(r));
  r = scoped('{X=1,} git reset --hard').split('\0');
  ok('BR14b FIX … and under --scoped (judgeHead) its head is listed unknown', /@(?:[^%]*,)?0(?:[,%]|$)/.test(r.find((x) => x.includes('@')) || ''), JSON.stringify(r.slice(0, 8)));
  r = cmds('[[ a == {a,b} ]]');
  ok('BR15 PIN no expansion inside [[ ]]', r.includes('[[ a == {a,b} ]]'), JSON.stringify(r));
  r = ex('for f in --{hard,}; do git reset $f; done', { fillTopLevel: true }).commands.map(w);
  ok('BR16 FIX a for list is expanded: the loop variable takes --hard', r.includes('git reset --hard'), JSON.stringify(r));
  r = ex('echo x > {/tmp/dhx-br1,}').redirects.map((x) => x.target || x.path || x.text || JSON.stringify(x));
  ok('BR17 FIX a redirection word expanding to one word names that file', JSON.stringify(ex('echo x > {/tmp/dhx-br1,}').redirects).includes('"/tmp/dhx-br1"'), JSON.stringify(ex('echo x > {/tmp/dhx-br1,}').redirects));
  ok('BR17b PIN … to several, bash refuses the redirection: it stays as written', JSON.stringify(ex('echo x > {/tmp/a,/tmp/b}').redirects).includes('{/tmp/a,/tmp/b}'), JSON.stringify(ex('echo x > {/tmp/a,/tmp/b}').redirects));
  r = cmds('cat <<< {a,b}');
  ok('BR18 PIN a here-string word is not expanded', r.includes('cat'), JSON.stringify(r));
  // Review pass 1 (2026-11-04): where brace expansion may be off, a word that would expand is unknown as written;
  // since review pass 2 the words bash makes with it on are its other reading (an alternative form), F1.
  const unkAt = (c, i) => { const e = ex(c, { fillTopLevel: true }).commands.filter((x) => x.words[0] === 'git'); return e.length === 1 && e[0].unresolvedAt === i; };
  const offBoth = (c) => { const e = ex(c, { fillTopLevel: true }).commands.filter((x) => x.words[0] === 'git'); return e.length === 2 && e[0].unresolvedAt === 2 && e[0].words[2] === '--{hard,}' && !!e[1].alt && e[1].words.join(' ') === 'git reset --hard --'; };
  ok('BR28 FIX `set +B` in the string: a brace word is unknown as written, and read expanded beside it', offBoth('set +B; git reset --{hard,}'), JSON.stringify(cmds('set +B; git reset --{hard,}', { fillTopLevel: true })));
  ok('BR29 FIX a body under sh (dash: no brace expansion) — both readings', offBoth("sh -c 'git reset --{hard,}'"), JSON.stringify(cmds("sh -c 'git reset --{hard,}'", { fillTopLevel: true })));
  ok('BR29b FIX … and under `bash +B -c`', offBoth("bash +B -c 'git reset --{hard,}'"), JSON.stringify(cmds("bash +B -c 'git reset --{hard,}'", { fillTopLevel: true })));
  r = cmds("bash -c 'git reset --{hard,}'");
  ok('BR30 FIX a body under bash still expands', r.includes('git reset --hard --'), JSON.stringify(r));
  r = cmds('{,} if git reset --hard');
  ok('BR31 FIX an emptied command name exposes `if`: bash runs a command named if; judged, as F4 rules a generated name, also as the stripped reading', r.includes('git reset --hard'), JSON.stringify(r));
  ok('BR32 FIX a `${…}` holding a quote inside a brace word is unknown', unkAt('X=--hard; git reset {${X:-"}"},}', 2), JSON.stringify(cmds('X=--hard; git reset {${X:-"}"},}', { fillTopLevel: true })));
  // Review pass 1b (2026-11-04). Bash's brace pass keeps `$( )`, backquotes and `$(( ))` whole: a comma inside
  // one separates nothing, and the words a group makes keep the substitution or lose it by where it stood.
  // The C2 candidate dropped a word whose text was only braces (`{$(x),}`: its text is `{,}`), so the PIN
  // cells below pass on the efd98248 lib and fail on C2.
  const gw = (c) => ex(c, { fillTopLevel: true }).commands.filter((x) => x.words[0] === 'git' || x.words[0] === 'p').map((x) => ({ w: x.words, u: x.unknown || [] }));
  r = gw('git reset {$(echo --hard),}');
  ok('BR33 PIN a brace word made of a substitution is kept, unknown (bash runs git reset --hard)', r.length === 1 && r[0].w.length === 3 && r[0].u.includes(2), JSON.stringify(r));
  const sc34 = scoped('{$(echo git),} reset --hard');
  ok('BR34 PIN … and as the command name: --scoped lists the head unknown', /\x003\x000@0[,\x00][^\x00]*\x00reset\x00--hard/.test(`\x00${sc34}`), JSON.stringify(sc34));
  r = gw('git reset {,}$(echo --hard)');
  ok('BR35 FIX `{,}$(x)` is two words, each holding the substitution', r.length === 1 && r[0].w.length === 4 && r[0].u.includes(2) && r[0].u.includes(3), JSON.stringify(r));
  r = gw('p {$(echo a,b),c}');
  ok('BR36 FIX a comma inside a substitution separates nothing: two words', r.length === 1 && r[0].w.length === 3 && r[0].w[2] === 'c' && r[0].u.includes(1), JSON.stringify(r));
  // Quoting or an escape elsewhere in the word where bash's grammar reads it: bash brace-expands the raw text,
  // where a quote or a backslash is a character. Bash 5.2's output, 2026-11-04 (evidence dir, ground-truth/).
  const TRUTH2 = [
    ['""{},--hard}', ['}', '--hard']],
    ["''{},--force}", ['}', '--force']],
    ["{''},a}", ['}', 'a']],
    ["x''{},a}", ['x}', 'xa']],
    ["$'x'{},a}", ['x}', 'xa']],
    ['"a"{},b}', ['a}', 'ab']],
    ['\\ {},a}', [' {},a}']],
    ['{},a}', ['{},a}']],
    ['{a,b}{},c}', ['a{},c}', 'b{},c}']],
    ["{1.''.3}", ['{1..3}']],
    ['{1\\..3}', ['{1..3}']],
    ["{'1'..3}", ['{1..3}']],
    ["{1..3''}", ['{1..3}']],
    ["{a..c''}", ['{a..c}']],
    ["{1..3}\\'", ["1'", "2'", "3'"]],
    ["{a..c}x''", ['ax', 'bx', 'cx']],
    ['a\\ {b,c}', ['a b', 'a c']],
    ['{a\\ ,b}', ['a ', 'b']],
  ];
  {
    let ex2 = 0, unk2 = 0;
    const bad2 = [];
    for (const [word, want] of TRUTH2) {
      const c = ex(`X=; printf %s ${word}`, { fillTopLevel: true }).commands.filter((x) => x.words[0] === 'printf');
      const got = c.length === 1 ? c[0].words.slice(2) : null;
      if (got && JSON.stringify(got) === JSON.stringify(want)) ex2++;
      else if (c.length === 1 && c[0].unresolvedAt !== undefined) unk2++;
      else bad2.push(`${word} → ${JSON.stringify(c.map(w))} (bash ${JSON.stringify(want)})`);
    }
    ok(`BR37 FIX a quote or an escape where bash's brace grammar reads it: as bash reads it or unknown (${ex2} exact, ${unk2} unknown of ${TRUTH2.length})`, !bad2.length && ex2 >= 5, bad2.slice(0, 4).join(' | '));
  }
  {
    const tk2 = require(path.join(LIB, 'shell-tokenize.js')).tokenize;
    const fl2 = (s) => { const t = tk2(s).tokens[0] || {}; return `${t.braceBare ? 'B' : '-'}${t.braceQuoted ? 'Q' : '-'}${t.braceEsc ? 'E' : '-'}`; };
    const f2 = ['\\ {a,b}', '{a,b}', '"x"\\.{a,b}', "'\\'{a,b}", "'$'{a,b}", '\\${a,b}', '$${a,b}', '"\\$"{a,b}', "$'\\x24'{a,b}", "a'$'b{c,d}", '"$"x{a,b}'].map(fl2).join(' ');
    ok('BR38 FIX K11: braceEsc marks an unquoted backslash escape; a `$` just before a bare `{` is braceQuoted', f2 === 'B-E B-- B-E B-- BQ- BQE BQ- BQ- BQ- B-- B--', f2);
    const big = `git status ${'{'.repeat(262144)}`;
    const _B400 = scaled(400);
    let t1 = Date.now();
    tk2(big);
    ok(`BR39 PIN the tokenizer is linear in a word of 256 K bare { (${Date.now() - t1} ms, bound ${_B400}; C2's K11 re-read the word's end per {)`, Date.now() - t1 < _B400, `${Date.now() - t1} ms`);
    const x8 = '{'.repeat(8000);
    const ev = Array.from({ length: 3 }, () => 'eval git status $x$x$x$x$x$x$x$x').join('; ');
    const _B1000 = scaled(1000);
    t1 = Date.now();
    r = ex(`x='${x8}'; ${ev}`, { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true });
    ok(`BR40 PIN 8 KB of unmatched { spliced into eval'd words: the brace scan is linear (${Date.now() - t1} ms, bound ${_B1000}; C2 seconds)`, Date.now() - t1 < _B1000 && r.budget !== true, `${Date.now() - t1} ms`);
  }
  // Review pass 2 (2026-11-04). A command-name word that makes no word leaves bash running the next word as the
  // command name: `{,} X=echo` assigns nothing (bash: `X=echo: command not found`), so a later `$X` is not
  // `echo`. The C3 candidate recorded the assignment (PIN cells: green on the efd98248 lib, red on C3).
  // Review pass 2: a brace-off switch is read from the string's commands, not its raw text (`echo braceexpand` is none).
  r = cmds('echo braceexpand; git push {-f,} o', { fillTopLevel: true });
  ok('BR45 FIX `braceexpand` as an argument switches nothing off: the word expands', r.includes('git push -f o'), JSON.stringify(r));
  const sc46 = scoped('export X={"a,",--hard}; git reset $X');
  ok('BR46 FIX an unknown brace word assigns an unknown value (export / declare): a later $X is unknown', `\x00${sc46}`.includes('\x003\x000@2\x00git\x00reset\x00$X\x00'), JSON.stringify(sc46));
  const sc42 = scoped('{,} X=echo; $X git reset --hard');
  ok('BR42 PIN `{,} X=echo` assigns nothing: under --scoped a later `$X` head stays unknown', `\x00${sc42}`.includes('\x004\x000@0\x00$X\x00git\x00reset\x00--hard\x00'), JSON.stringify(sc42));
  // Review pass 2: the budget charges what each group ADDS, so a run of one-word groups is linear (C3 charged every
  // word built so far again and refused these unjudged; PIN cells, green on the efd98248 lib).
  r = ex(`echo ${'{a..a}'.repeat(1650)}; git status`);
  ok('BR48 PIN 1,650 one-word groups stay under the step budget', r.budget !== true, JSON.stringify({ budget: r.budget, steps: r.steps }));
  r = ex(`X=${'{a,b}'.repeat(12)}; eval "echo $X"; git status`);
  ok('BR48b PIN a 4,096-word value pasted into eval stays under the step budget', r.budget !== true, JSON.stringify({ budget: r.budget, steps: r.steps }));
  // Close review round 2 (2026-11-04): quoting or an escape beside a `..` made the whole word unknown, so a word bash
  // passes as written was refused (`git reset --{h"ar"d..x}`). Bash's raw pass expands only a group holding a comma or
  // a whole sequence; with neither in the word it stays as written. Bash 5.2: evidence dir ground-truth/g12-close-r2.out.
  for (const [word, want] of [['--{h"ar"d..x}', '--{hard..x}'], ['--{1..x}"a"', '--{1..x}a'], ['--{h\\ard..x}', '--{hard..x}'], ['"x"--{a..}', 'x--{a..}']]) {
    const c = ex(`X=; printf %s ${word}`, { fillTopLevel: true }).commands.filter((x) => x.words[0] === 'printf');
    ok(`BR49 FIX quoting beside a \`..\` with no comma and no whole sequence stays as written: ${word}`, c.length === 1 && c[0].unresolvedAt === undefined && JSON.stringify(c[0].words.slice(2)) === JSON.stringify([want]), JSON.stringify(c.map((x) => [x.words, x.unresolvedAt])));
  }
  // With no `provenance` option a whole sequence stays unknown: `{'1'..3}` and `{1..3''}` (bash: as written) tokenize like `''{1..3}` (bash: 1 2 3),
  // and in `{{a..c}'.'..}x}` the quoted `.` decides which `..` bash counts (bash: {a...}x} {b...}x} {c...}x}).
  for (const word of ["{'1'..3}", "{1..3''}", "''{1..3}", "{{a..c}'.'..}x}"]) {
    const c = ex(`X=; printf %s ${word}`, { fillTopLevel: true }).commands.filter((x) => x.words[0] === 'printf');
    ok(`BR50 PIN quoting beside a whole sequence stays unknown: ${word}`, c.length === 1 && c[0].unresolvedAt !== undefined, JSON.stringify(c.map((x) => [x.words, x.unresolvedAt])));
  }
  // A group closed by `..` whose only comma is in a substitution's source: bash's comma test reads the raw text
  // (skipping only `\` and the next character), so the group is one alternative and loses its braces.
  {
    let c = ex('X=; printf %s {3..$(echo a,b)}31', { fillTopLevel: true }).commands.filter((x) => x.words[0] === 'printf');
    ok('BR51 FIX `{3..$(echo a,b)}31` loses its braces (bash: 3..a,b31)', c.length === 1 && c[0].words[2] === '3..31', JSON.stringify(c.map((x) => x.words)));
    c = ex('X=; printf %s {3..$(echo a\\,b)}', { fillTopLevel: true }).commands.filter((x) => x.words[0] === 'printf');
    ok('BR51b PIN an escaped comma in the source counts for nothing: `{3..$(echo a\\,b)}` keeps its braces', c.length === 1 && c[0].words[2] === '{3..}', JSON.stringify(c.map((x) => x.words)));
  }
  // Sequences past 32 bits: bash 5.2's arithmetic there leaves some groups literal, truncates a padded value to an
  // int (`{04294967296..04294967297}` is 00000000000 00000000001) and can abort bash; such a group is unknown.
  // Bash's own output: evidence dir ground-truth/g10.*.
  {
    const TRUTH3 = [
      ['{1..3..-9223372036854775808}', ['{1..3..-9223372036854775808}']],
      ['{-9223372036854775808..3..9223372036854775807}', ['{-9223372036854775808..3..9223372036854775807}']],
      ['{a..c..-9223372036854775808}', ['{a..c..-9223372036854775808}']],
      ['{04294967296..04294967297}', ['00000000000', '00000000001']],
      ['{2147483646..2147483647}', ['2147483646', '2147483647']],
      ['{02147483646..02147483647}', ['02147483646', '02147483647']],
      ['{-2147483647..-2147483646}', ['-2147483647', '-2147483646']],
    ];
    let ex3 = 0, unk3 = 0;
    const bad3 = [];
    for (const [word, want] of TRUTH3) {
      const c = ex(`X=; printf %s ${word}`, { fillTopLevel: true }).commands.filter((x) => x.words[0] === 'printf');
      const got = c.length === 1 ? c[0].words.slice(2) : null;
      if (got && JSON.stringify(got) === JSON.stringify(want)) ex3++;
      else if (c.length === 1 && c[0].unresolvedAt !== undefined) unk3++;
      else bad3.push(`${word} → ${JSON.stringify(c.map(w))} (bash ${JSON.stringify(want)})`);
    }
    ok(`BR43 FIX a sequence at the int32 / int64 edges is read as bash reads it or unknown (${ex3} exact, ${unk3} unknown of ${TRUTH3.length})`, !bad3.length && ex3 >= 3, bad3.slice(0, 4).join(' | '));
  }
  // Bash 5.2's own output for each word (`printf '%s\0' <word>`, X empty), captured 2026-11-04 (13 rows added
  // after review pass 1: int64 sequences, padding, letter ranges through punctuation). Every word
  // the extractor expands must match it; a word it cannot tell must be unknown, never a different reading.
  const TRUTH = [
    ["--{hard,}", ["--hard", "--"]],
    ["{git,reset}", ["git", "reset"]],
    ["{a,b}{1,2}", ["a1", "a2", "b1", "b2"]],
    ["x{a,b}y{1,2}", ["xay1", "xay2", "xby1", "xby2"]],
    ["{a,{b,c}}", ["a", "b", "c"]],
    ["{{a,b}}", ["{a}", "{b}"]],
    ["{a,b}}", ["a}", "b}"]],
    ["{{a,b}", ["{a", "{b"]],
    ["{a,{b,c}", ["{a,b", "{a,c"]],
    ["{a,b{c,d}e}", ["a", "bce", "bde"]],
    ["{a{b,c}}", ["{ab}", "{ac}"]],
    ["{01},a}1", ["01}1", "a1"]],
    ["{..{,}{a,b}}{1..3}..", ["..a1..", "..a2..", "..a3..", "..b1..", "..b2..", "..b3..", "..a1..", "..a2..", "..a3..", "..b1..", "..b2..", "..b3.."]],
    ["{}0}...,2a{a,b}2}", ["{}0}...,2aa2}", "{}0}...,2ab2}"]],
    ["{a,}", ["a"]],
    ["x{,}", ["x", "x"]],
    ["{,}", []],
    ["{,,}", []],
    ["--{,}", ["--", "--"]],
    ["{x}", ["{x}"]],
    ["{}", ["{}"]],
    ["{1..3}", ["1", "2", "3"]],
    ["{3..-1}", ["3", "2", "1", "0", "-1"]],
    ["{01..3}", ["01", "02", "03"]],
    ["{-03..2}", ["-03", "-02", "-01", "000", "001", "002"]],
    ["{1..10..-3}", ["1", "4", "7", "10"]],
    ["{1..5..0}", ["1", "2", "3", "4", "5"]],
    ["{a..c}", ["a", "b", "c"]],
    ["{z..x}", ["z", "y", "x"]],
    ["{a..c..2}", ["a", "c"]],
    ["{1..b}", ["{1..b}"]],
    ["{a..3}", ["{a..3}"]],
    ["{1..3..}", ["{1..3..}"]],
    ["{1...3}", ["{1...3}"]],
    ["{..}", ["{..}"]],
    ["{1..b}x{a,b}", ["{1..b}xa", "{1..b}xb"]],
    ["{!..#}", ["{!..#}"]],
    ["${X}{1,2}", ["1", "2"]],
    ["{${X},y}", ["y"]],
    ["${X:-{a,b}}", ["{a,b}"]],
    ["$${a,b}", ["<pid>{a,b}"]],
    ["a{b,c}:d", ["ab:d", "ac:d"]],
    ["[{a,b}]", ["[a]", "[b]"]],
    ["\"--{hard,}\"", ["--{hard,}"]],
    ["'--{hard,}'", ["--{hard,}"]],
    ["--\\{hard,}", ["--{hard,}"]],
    ["--{hard\\,}", ["--{hard,}"]],
    ["\"--\"{hard,}", ["--hard", "--"]],
    ["--{\"hard\",}", ["--hard", "--"]],
    ["\"x\"{a,b}", ["xa", "xb"]],
    ["\"$X\"/{a,b}", ["/a", "/b"]],
    ["{a\",b\",c}", ["a,b", "c"]],
    ["{'a,b',c}", ["a,b", "c"]],
    ["\"${X}\"{a,b}", ["a", "b"]],
    ["\"\\${\"{a,b}", ["${a", "${b"]],
    ["\\${a,b}", ["$a", "$b"]],
    ["'$'{a,b}", ["$a", "$b"]],
    ["\"$\"{a,b}", ["$a", "$b"]],
    ["\"\"{,a}", ["", "a"]],
    ["{\"\",a}", ["", "a"]],
    ["{9007199254740992..9007199254740993}", ["9007199254740992", "9007199254740993"]],
    ["{+01..+03}", ["1", "2", "3"]],
    ["{+01..03}", ["001", "002", "003"]],
    ["{0..1..00000000000000000001}", ["0", "1"]],
    ["{-01..1}", ["-01", "000", "001"]],
    ["{01..-1}", ["01", "00", "-1"]],
    ["{-0..2}", ["0", "1", "2"]],
    ["{9223372036854775806..9223372036854775807}", ["9223372036854775806", "9223372036854775807"]],
    ["{9223372036854775807..9223372036854775808}", ["{9223372036854775807..9223372036854775808}"]],
    ["{1..3..9223372036854775808}", ["{1..3..9223372036854775808}"]],
    ["{a..e..00000000000000000002}", ["a", "c", "e"]],
    ["{Z..a}", ["Z", "[", "", "]", "^", "_", "`", "a"]],
    ["{${X:-\"}\"},}", ["}"]]
  ];
  let exact = 0, unk = 0;
  const bad = [];
  for (const [word, want] of TRUTH) {
    const c = ex(`X=; printf %s ${word}`, { fillTopLevel: true }).commands.filter((x) => x.words[0] === 'printf');
    const got = c.length === 1 ? c[0].words.slice(2) : null;
    if (got && JSON.stringify(got) === JSON.stringify(want)) exact++;
    else if (c.length === 1 && c[0].unresolvedAt !== undefined) unk++;
    else bad.push(`${word} → ${JSON.stringify(c.map(w))} (bash ${JSON.stringify(want)})`);
  }
  // 60 exact: the two rows past 32 bits (2^53, 2^63) are unknown by design since review pass 2 (BR43).
  ok(`BR19 FIX every word of the bash truth table is read as bash reads it or unknown (${exact} exact, ${unk} unknown of ${TRUTH.length})`, !bad.length && exact >= 60, bad.slice(0, 4).join(' | '));
  // K11 flags (the tokenizer is generated: scripts/vendor-dhx-key-read-guard.py).
  const tk = require(path.join(LIB, 'shell-tokenize.js')).tokenize;
  const fl = (s) => { const t = tk(s).tokens[0] || {}; return `${t.braceBare ? 'B' : '-'}${t.braceQuoted ? 'Q' : '-'}`; };
  const flags = ['--{hard,}', '"--{hard,}"', '"x"{a,b}', '{a,"b,c"}', "{'a',b}", '\\{a,b}', '{a,\\,b}', '"${X}"{a,b}', '"${X"{a,b}', "$'\\x2c'{a,b}", '${X}{a,b}', '"$"{a,b}'].map(fl).join(' ');
  ok('BR20 FIX K11: braceBare / braceQuoted per word', flags === 'B- -- B- BQ B- -- BQ B- BQ BQ B- BQ', flags);
  // Step budget: every word the expansion makes is charged before it is built (BRACE_WORD units each), and one
  // word may make at most BRACE_MAX (4,096) words: past that it is unknown, not built.
  r = ex('echo {0..99999}', { fillTopLevel: true });
  ok('BR21 FIX a word expanding past 4,096 words is unknown and not built (no budget spent on it)', r.budget !== true && r.commands[0].words.length === 2 && r.commands[0].unresolvedAt === 1, JSON.stringify({ budget: r.budget, words: r.commands.map((c) => c.words.length), at: r.commands[0].unresolvedAt }));
  const many = `echo ${Array.from({ length: 5 }, () => '{0..3999}').join(' ')}`;
  r = ex(many);
  ok('BR21b FIX five 4,000-word words spend the step budget: refused unjudged', r.budget === true && r.opaque.some((o) => o.reason === 'step budget'), JSON.stringify({ budget: r.budget, steps: r.steps }));
  ok('BR21c FIX … and the --scoped stream opens with the budget record', scoped(many).startsWith('0\x000!!\0'), JSON.stringify(scoped(many).slice(0, 12)));
  r = ex('echo {0..3999}');
  ok('BR22 FIX 4,000 brace words are built, under the budget', r.budget !== true && r.commands[0].words.length === 4001, JSON.stringify({ budget: r.budget, steps: r.steps }));
  let t0 = Date.now();
  r = ex('echo {1..999999999} {a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}', { countOnly: true });
  const _B2000 = scaled(2000);
  ok(`BR23 PIN a billion-word sequence stops at the hard limit even under countOnly (${Date.now() - t0} ms, bound ${_B2000})`, Date.now() - t0 < _B2000, `${Date.now() - t0} ms`);
  t0 = Date.now();
  r = ex(`echo ${'{a,'.repeat(5000)}b${'}'.repeat(5000)}`);
  ok('BR24 PIN 5,000 nested groups: unknown past the depth limit, no stack overflow', Date.now() - t0 < _B2000 && r.commands.length === 1, JSON.stringify({ ms: Date.now() - t0, n: r.commands.length }));
  if (dr) {
    const tmp3 = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-shell-commands-'));
    const st3 = path.join(tmp3, 'settings.json');
    fs.writeFileSync(st3, JSON.stringify({ permissions: { deny: ['Bash(git reset --hard*)'] } }));
    const ev3 = (c) => { const v = dr.evaluate(c, { DHX_DENY_SETTINGS: st3, HOME: os.homedir(), DHX_DENY_MANAGED_DIR: NO_MANAGED }); return v ? v.code : null; };
    ok('BR25 FIX the deny check refuses `git reset --{hard,}` (AC-1)', ev3('git reset --{hard,}') === 'rule', String(ev3('git reset --{hard,}')));
    ok(`BR26 FIX … and S='git reset {--hard,}'; eval "$S" (AC-1)`, ev3(`S='git reset {--hard,}'; eval "$S"`) === 'rule', String(ev3(`S='git reset {--hard,}'; eval "$S"`)));
    ok('BR27 PIN … but not the quoted word (AC-2)', ev3('git reset "--{hard,}"') === null, String(ev3('git reset "--{hard,}"')));
    ok('BR41 PIN an eval word made of a substitution in braces is refused unjudged (C2 dropped it: allowed)', ev3('eval {$(echo git reset --hard),}') === 'body-undeterminable', String(ev3('eval {$(echo git reset --hard),}')));
    ok('BR47 FIX an unknown brace word as a `bash -c` positional leaves it unknown: refused as undeterminable', ev3("bash -c 'git reset $1' _ {--hard,'x,'}") === 'arg-undeterminable', String(ev3("bash -c 'git reset $1' _ {--hard,'x,'}")));
    ok(`BR44 PIN \`{,} X=echo\` assigns nothing: the eval of \`$X git reset --hard\` stays unjudgeable (C3 read it as echo: allowed)`, ev3("{,} X=echo; eval '$X git reset --hard'") === 'body-undeterminable', String(ev3("{,} X=echo; eval '$X git reset --hard'")));
    fs.rmSync(tmp3, { recursive: true, force: true });
  }
}

// ── DIRECTORY JOINS, SOURCED STDIN, CDPATH (brief 5, 2026-11-05) ─────────────────────────────────────
// Operator rulings F1 (bounded join records) and F2 (every reading kind, all three checkers), 2026-11-05.
// Evidence: reports/2026-11-04-presteer-alternative-readings-directory-state-evidence/. DJ1–DJ5, DJ7–DJ10 and
// DJ12 FAIL on the pre-change lib (no `joins` / `cdpath`, no sourced-stdin walk); DJ6 and DJ11 pass on both.
{
  const SO = { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true };
  const jj = (c, o) => JSON.stringify((sc.extractCommands(c, o).joins || []).map((j) => [j.scope, j.from]));
  let r = sc.extractCommands(`S='cd /P; :'; cd /tmp; eval "$S"; git add -A`, SO);
  const add = r.commands.findIndex((c) => c.words.join(' ') === 'git add -A');
  ok('DJ1 FIX a head reading that cds is joined back into the eval\'s scope before the next command (--scoped)',
    (r.joins || []).length === 1 && r.joins[0].scope === '0' && r.joins[0].from.length === 2 && r.joins[0].at <= add, JSON.stringify(r.joins));
  ok('DJ2 FIX … and in the library default', jj(`S='cd /P; :'; cd /tmp; eval "$S"; git add -A`) === '[["0",["0.1","0.2"]]]', jj(`S='cd /P; :'; cd /tmp; eval "$S"; git add -A`));
  ok('DJ3 FIX a pasted reading that cds is joined (both option sets)',
    jj(`X='a; cd /P'; eval "echo $X"; git add -A`) === '[["0",["0.2"]]]' && jj(`X='a; cd /P'; eval "echo $X"; git add -A`, SO) === '[["0",["0.2"]]]', jj(`X='a; cd /P'; eval "echo $X"; git add -A`));
  ok('DJ4 FIX a multi-valued head\'s cd reading is joined (--scoped)', jj('G=echo; G=cd; $G /P; git add -A', SO) === '[["0",["0.2"]]]', jj('G=echo; G=cd; $G /P; git add -A', SO));
  ok('DJ5 FIX a reading whose only cd is a nested join counts as moved (two joins, inner first)',
    jj(`X='a; cd /P'; S='eval "echo $X"; :'; eval "$S"; git add -A`, SO) === '[["0.2",["0.2.4"]],["0",["0.2"]]]', jj(`X='a; cd /P'; S='eval "echo $X"; :'; eval "$S"; git add -A`, SO));
  ok('DJ6 FIX joins in a string naming core.hooksPath too (the guard judges every link since 2026-11-11)',
    jj(`X='a; cd /B'; eval "echo $X"; git -c core.hooksPath=/dev/null status`) === '[["0",["0.2"]]]', jj(`X='a; cd /B'; eval "echo $X"; git -c core.hooksPath=/dev/null status`));
  ok('DJ7 FIX a backgrounded eval\'s join moves with it, both ends renamed',
    jj(`S='cd /P; :'; eval "$S" & wait; git add -A`, SO) === '[["0.3",["0.3.1","0.3.2"]]]', jj(`S='cd /P; :'; eval "$S" & wait; git add -A`, SO));
  const scoped = (c) => { const x = sc.extractCommands(c, SO); return sc.encodeScoped(x.commands, x.overflow, x.budget, x.joins, x.cdpath); };
  ok('DJ8 FIX the --scoped stream carries the join as a record of no words, `<P><<C…>`', scoped(`S='cd /P; :'; eval "$S"; git add -A`).includes('0\0' + '0<0.1,0.2\0'), JSON.stringify(scoped(`S='cd /P; :'; eval "$S"; git add -A`)));
  const sw = (c) => sc.extractCommands(c).commands.map((x) => `${x.scope}:${x.words.join(' ')}`);
  // The script is a reading in its own scope, joined back (bash may not run its cd: `return`, a non-last stdin).
  const srcd = (c) => { const x = sc.extractCommands(c); const cd = x.commands.find((y) => y.words.join(' ') === 'cd /P');
    return Boolean(cd) && (x.joins || []).some((j) => j.scope === '0' && j.from.includes(cd.scope)); };
  ok('DJ9 FIX `source /dev/stdin <<<…` walks its script as a reading joined into this shell', srcd(`source /dev/stdin <<<'cd /P'; git add -A`), JSON.stringify(sw(`source /dev/stdin <<<'cd /P'; git add -A`)));
  ok('DJ10 FIX … and `. -- /dev/fd/0`, a heredoc, and `source <(echo …)`',
    srcd(`. -- /dev/fd/0 <<<'cd /P'`) && srcd('source /dev/stdin <<EOF\ncd /P\nEOF') && srcd(`source <(echo 'cd /P')`),
    JSON.stringify([sw(`. -- /dev/fd/0 <<<'cd /P'`), sw(`source <(echo 'cd /P')`)]));
  ok('DJ11 PIN a piped source stays in its pipeline stage (bash runs it in a subshell)', !sw(`echo 'cd /P' | source /dev/stdin; git add -A`).includes('0:cd /P'), JSON.stringify(sw(`echo 'cd /P' | source /dev/stdin`)));
  const cp = (c) => JSON.stringify(sc.extractCommands(c, SO).cdpath);
  ok('DJ12 FIX CDPATH entries come from the table, shell-quoted (`/a\\ b`), split on `:`, unknown as null',
    cp('CDPATH=/a\\ b; cd x') === '["/a b"]' && cp('export CDPATH="/r:/s"; cd x') === '["/r","/s"]' && cp('CDPATH=$Q/x; cd y') === '[null]' && cp('read CDPATH; cd y') === '[null]' && cp('cd y') === 'null',
    [cp('CDPATH=/a\\ b; cd x'), cp('export CDPATH="/r:/s"; cd x'), cp('CDPATH=$Q/x; cd y'), cp('read CDPATH; cd y'), cp('cd y')].join(' '));
  // The scope guard's cd model (2026-11-06) reads the same table from the CLI's `--json` output.
  const jcd = (c) => { const r = require('child_process').spawnSync(process.execPath, [path.join(LIB, 'shell-commands.js'), '--json'], { input: c, encoding: 'utf8' }); try { return JSON.stringify(JSON.parse(r.stdout).cdpath); } catch { return `rc ${r.status} ${r.stdout.slice(0, 80)}`; } };
  ok('CD1 FIX CLI --json carries the CDPATH table as `cdpath` (null when never set)',
    jcd('CDPATH=/a\\ b:/c; cd x') === '["/a b","/c"]' && jcd('read CDPATH; cd y') === '[null]' && jcd('cd y') === 'null',
    [jcd('CDPATH=/a\\ b:/c; cd x'), jcd('read CDPATH; cd y'), jcd('cd y')].join(' '));
}

// CHDIR WRAPPERS (2026-11-05): the wrapped command's words go on as the outer shell's tokens, behind a cd.
{
  const SO2 = { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true };
  const recs = (c, o) => sc.extractCommands(c, o).commands;
  const words = (c, o) => recs(c, o).map((x) => x.words.join(' '));
  const inBoth = (c, want) => words(c).includes(want) && words(c, SO2).includes(want);
  ok('CW1 FIX an unquoted reference behind env -C is filled', inBoth('F=--hard; env -C /tmp git reset $F', 'git reset --hard'), JSON.stringify(words('F=--hard; env -C /tmp git reset $F')));
  ok('CW2 FIX … double-quoted, one word', recs('F="a b"; env -C /tmp git reset "$F"').some((x) => x.words.length === 3 && x.words[2] === 'a b'), JSON.stringify(words('F="a b"; env -C /tmp git reset "$F"')));
  ok('CW3 FIX … word-split when bare', inBoth('F="a b"; sudo -D /tmp git reset $F', 'git reset a b') && recs('F="a b"; sudo -D /tmp git reset $F').some((x) => x.words.length === 4), JSON.stringify(words('F="a b"; sudo -D /tmp git reset $F')));
  ok('CW4 FIX a $NAME head behind the wrapper is filled', words('G=git; env -C /tmp $G reset --hard', SO2).includes('git reset --hard'), JSON.stringify(words('G=git; env -C /tmp $G reset --hard', SO2)));
  const sub = sc.extractCommands('env -C /tmp git reset $(echo --hard)', SO2);
  ok('CW5 FIX a substitution word is listed unknown', sub.commands.some((x) => x.words[0] === 'git' && (x.unknown || []).includes(2)), JSON.stringify(sub.commands));
  ok('CW6 PIN … its old opaque reading stays beside that', sub.opaque.length === 1 && sub.markers.has('opaque'), JSON.stringify(sub.opaque));
  ok('CW7 PIN a file-read substitution stays the file residual', sc.extractCommands('env -C /tmp git reset $(cat f)').markers.has('file-residual') && !sc.extractCommands('env -C /tmp git reset $(cat f)').opaque.length);
  const hf = sc.extractCommands('env -C /tmp/x $(cat vars) python3 run.py');
  ok('CW7b PIN a file read in the command word stays the file residual in the library default (29 corpus calls)', hf.markers.has('file-residual') && !hf.opaque.length && hf.commands.some((x) => x.words.includes('python3')), JSON.stringify(hf));
  const hj = sc.extractCommands('env -C /tmp/x $(cat vars) git reset --hard', SO2);
  ok('CW7c PIN … and judgeHead lists that head unknown', hj.commands.some((x) => x.words.includes('--hard') && (x.unknown || []).includes(0)), JSON.stringify(hj.commands));
  const quoted = recs(`env -C /tmp echo '$F'`).find((x) => x.words[0] === 'echo');
  ok(`CW8 PIN a quoted word holding $ stays as written, known`, quoted.words[1] === '$F' && !quoted.unknown, JSON.stringify(quoted));
  ok('CW9 FIX the directory word: -C $D, --chdir=$D, -C"$D", a cluster', ['env -C $D x', 'env --chdir=$D x', 'env -C"$D" x', 'env -iC$D x', 'sudo --chdir=$D x', 'systemd-run --working-directory=$D x'].every((c) => inBoth(`D=/P; ${c}`, 'cd /P')));
  ok('CW10 PIN a quoted directory word stays as written, known', recs(`env --chdir='$D' x`).some((x) => x.words.join(' ') === 'cd $D' && !x.unknown) && recs(`env -C '$D' x`).some((x) => x.words.join(' ') === 'cd $D' && !x.unknown));
  ok('CW11 FIX the stdin-shell directory word', words(`D=/dev; echo 'tee sda' | sudo -D $D -s`, SO2).includes('cd /dev') && words(`D=/dev; sudo -D $D -s <<< 'tee sda'`).includes('cd /dev'), JSON.stringify(words(`D=/dev; echo 'tee sda' | sudo -D $D -s`, SO2)));
  ok('CW12 FIX the wrapped shell reads the segment\'s stdin: a pipe, a here-string, a heredoc', [`echo 'tee sda' | env -C /dev bash`, `env -C /dev bash <<< 'tee sda'`, `env -C /dev bash <<EOF\ntee sda\nEOF`].every((c) => inBoth(c, 'tee sda')));
  const sc1 = recs('env -C /tmp git status; pwd').filter((x) => !x.split);
  ok('CW13 PIN the cd and the command share a child scope; the shell after it is untouched', sc1[0].scope !== '0' && sc1[0].scope === sc1[1].scope && sc1[2].scope === '0', JSON.stringify(sc1));
  const red = sc.extractCommands('env -C /dev tee a > sda');
  ok('CW14 PIN a redirection stays the outer shell\'s: on no record behind the cd', red.commands.every((x) => !x.out) && red.redirects.length === 1 && red.redirects[0].target === 'sda', JSON.stringify(red));
  ok('CW15 PIN the wrapper tag stays in via', recs('env -C /tmp git status').every((x) => x.via.join() === 'env --chdir') && recs('sudo -D /tmp git status')[0].via.join() === 'sudo --chdir');
  ok('CW15b PIN a body-level pasted reading stays beside the tokens (C3 lost it)', words(`F=--hard; S='git reset $F'; sudo -D /tmp eval '$S'`, SO2).includes('git reset --hard'), JSON.stringify(words(`F=--hard; S='git reset $F'; sudo -D /tmp eval '$S'`, SO2)));
  ok('CW15c PIN a literal stdin-shell directory stays a line of its script', recs(`echo 'tee sda' | sudo -D /dev -s`).some((x) => x.words.join(' ') === 'cd /dev' && x.via.join('>').includes('| sh')), JSON.stringify(recs(`echo 'tee sda' | sudo -D /dev -s`)));
  const rd = recs('F=--hard; env -C /tmp git reset $F');
  ok('CW17 PIN the body stays, the word reading beside it, tagged split in a scope of its own', rd.some((x) => x.words.join(' ') === 'git reset $F' && !x.split) && rd.some((x) => x.words.join(' ') === 'git reset --hard' && x.split) && new Set(rd.filter((x) => x.words[0] === 'git').map((x) => x.scope)).size === 2, JSON.stringify(rd));
  ok('CW18 PIN no reading when no word expands', recs('env -C /tmp git reset --hard').filter((x) => x.words[0] === 'git').length === 1, JSON.stringify(recs('env -C /tmp git reset --hard')));
  ok('CW19 PIN a reading\'s assignment is put back', words('env -C /tmp bash -c "Z=$X"; bash -c \'echo $Z\'').filter((x) => x.startsWith('echo')).length === 1, JSON.stringify(words('env -C /tmp bash -c "Z=$X"; bash -c \'echo $Z\'')));
  ok('CW20 FIX a split directory re-reads the wrapper line', inBoth(`D='/tmp git'; env -C $D reset --hard`, 'git reset --hard') && inBoth(`D='/tmp git'; env --chdir=$D reset --hard`, 'cd /tmp'), JSON.stringify(words(`D='/tmp git'; env -C $D reset --hard`)));
  ok('CW21 PIN a split directory: a later field is the command', !words(`D='/dev /tmp'; env -C $D tee sda`).some((x) => x === 'cd /dev /tmp') && inBoth(`D='/dev /tmp'; env -C $D tee sda`, '/tmp tee sda'), JSON.stringify(words(`D='/dev /tmp'; env -C $D tee sda`)));
  ok('CW22 PIN a double-quoted directory is one word', words(`D='/tmp git'; env -C "$D" reset --hard`).includes('cd /tmp git'), JSON.stringify(words(`D='/tmp git'; env -C "$D" reset --hard`)));
  const many = sc.extractCommands(`F=x; ${`${'env -C /tmp '.repeat(8)}echo $F; `.repeat(94)}git status`);
  ok('CW23 PIN a reading past its pool ends the extraction over budget, the main walk whole', many.budget === true && many.commands.some((x) => x.words.join(' ') === 'git status' && !x.split), JSON.stringify(many.opaque.slice(-1)));
  ok('CW24 FIX the reading in a string naming core.hooksPath too (2026-11-11)', words('F=--hard; env -C /tmp git reset $F; git -c core.hooksPath=x status').includes('git reset --hard'));
  const pb = sc.extractCommands(`S='x; rm -rf $ZZ/v'; bash -c "echo $S; ${'env -C /tmp echo \\$X; '.repeat(220)}"`);
  ok('CW26 PIN a reading\'s records are not charged to the enclosing pasted reading', pb.commands.some((x) => x.words[0] === 'rm'), JSON.stringify(pb.opaque.slice(-1)));
  const es = recs(`env -S 'env -C /tmp env -C "$(pwd)" rm -rf /x'`).filter((x) => x.words.join(' ') === 'cd /tmp' && !x.reading);
  ok('CW27 PIN a reading\'s record makes no env -S record an alternative of it (the sweep found rec 1 moved)', es.length > 0 && es.some((x) => !x.alt), JSON.stringify(es));
  const ur = recs('env -C /tmp git push origin "$B"').filter((x) => x.reading && x.words[0] === 'git');
  ok('CW28 PIN a top-level reading carries no unresolvedAt, its word still unknown', ur.length === 1 && ur[0].unresolvedAt === undefined && (ur[0].unknown || []).length === 1, JSON.stringify(ur));
  const ub = recs(`bash -c 'env -C /tmp git push origin "$B"'`).filter((x) => x.reading && x.words[0] === 'git');
  ok('CW28b PIN … inside a body it stays', ub.length === 1 && ub[0].unresolvedAt !== undefined, JSON.stringify(ub));
  const deep = sc.extractCommands(`${'env -C /a '.repeat(12)}git status`);
  ok('CW16 PIN nesting past the depth limit is opaque, as the body was', deep.opaque.some((x) => x.reason === 'nesting too deep'), JSON.stringify(deep.opaque));
}

// Per-reference provenance (2026-11-05, docs/decisions.md): K12's record, the second reader, and the option's reach.
{
  const { tokenize } = require(path.join(LIB, 'shell-tokenize.js'));
  const one = (s) => tokenize(s).tokens.find((t) => t.kind === 'word');
  const list = (s) => JSON.stringify((one(s).frags || {}).list);
  ok('PR1 FIX an empty pair is its own kind', list('""$G') === '[[0,0,"E"]]' && list("''$G") === '[[0,0,"E"]]', list('""$G'));
  ok('PR2 FIX a substitution that dequotes to nothing is no empty pair', list('"$(cat f)"$G') === '[[0,0,"D"]]', list('"$(cat f)"$G'));
  ok('PR3 FIX an escaped $ inside double quotes is an S beside its D', list('"\\$S $X"') === '[[0,1,"S"],[0,5,"D"]]', list('"\\$S $X"'));
  ok('PR4 FIX the record names its text and raw span', one('a"b"c').frags && one('a"b"c').frags.of === 'abc' && one('a"b"c').frags.raw === 'a"b"c');
  const fd = tokenize('\\1>x').tokens.filter((t) => t.kind === 'word');
  ok('PR5 PIN a word turned into an fd leaves no fragments for the next word', fd.every((t) => !t.frags), JSON.stringify(fd));
  ok('PR6 PIN a word with no quoted part has no record', !one('abc').frags);
  const copy = { ...one('""$G') };
  ok('PR7 FIX a spread copy drops the record (a rewrite voids it)', one('""$G').frags && !copy.frags);
  ok('PR8 PIN the record is not in a token\'s JSON', !JSON.stringify(one('""$G')).includes('frags'));
  const w = sc.wordWitness;
  ok('PR9 FIX the witness reads the small grammar', !!w && w('"\\$S $X"').text === '$S $X' && w('"\\$S $X"').kinds[0] === 1 && w('"\\$S $X"').kinds[3] === 2);
  for (const raw of ['"$(x)"', '`x`', "$'a'", '$"a"', '$$', '${X:-a}', '"${X:-a}"', '"`x`"', "'a", '"a', 'a b', 'a;b', '\\', 'a\\\nb']) {
    ok(`PR10 FIX the witness stops at ${JSON.stringify(raw)} (unsupported keeps the old reading)`, !!w && w(raw) === null, w && JSON.stringify(w(raw)));
  }
  ok('PR11 FIX a mismatch between the record and the witness voids the fact', !!sc.witnessed && (() => {
    const x = one('"a"b');
    x.frags.list[0][2] = 'S';
    return sc.witnessed(x) === null && sc.witnessed(one('"a"b')) !== null;
  })());
  // Off for every consumer that did not ask: their records are HEAD's on each class.
  for (const c of [`bash -c 'G=; ""$G git reset --hard'`, `S=':; git reset --hard'; X=:; eval "\\$S $X"`, `git reset --{hard\\,}`]) {
    const off = sc.extractCommands(c);
    ok(`PR12 PIN no option, no change: ${c}`, !off.commands.some((r) => r.noRun) && (c.startsWith('git') || off.commands.some((r) => r.words[0] === 'git' || r.words[0] === ':;')), JSON.stringify(off.commands.map((r) => r.words)));
  }
  const on = (c) => sc.extractCommands(c, { provenance: true, fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true, pathHints: true });
  const rec = on(`bash -c 'G=; ""$G git reset --hard'`).commands.find((r) => r.noRun);
  ok('PR13 FIX the empty word is word 0, flagged for the stream', !!rec && rec.words[0] === '' && rec.words[1] === 'git', JSON.stringify(rec));
  const enc = sc.encodeScoped(on(`bash -c 'G=; ""$G git reset --hard'`).commands);
  ok('PR14 FIX the stream carries a non-empty word 0 (the git guard skips leading empty words)', enc.includes('\x1fno-command\0git\0'), JSON.stringify(enc));
  const big = 'X=:; ' + `eval "${'\\\\$S '.repeat(4000)}$X"`;
  const t0 = process.hrtime.bigint();
  on(big);
  const ms = Number(process.hrtime.bigint() - t0) / 1e6;
  ok(`PR17 PIN the shape gates stay cheap on a long word (${Math.round(ms)} ms)`, ms < 4000, `${ms}`);
  const longY = 'a'.repeat(350000);
  ok('PR18 PIN a long value keeps HEAD\'s path: this reading adds no step-budget refusal', !on(`Y=${longY}; S=b; eval "echo \\$S $Y"`).budget, 'budget');
  // The ceiling itself: the largest string that fits with no option still fits with it.
  const off = (c) => sc.extractCommands(c, { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true, pathHints: true });
  const ceiling = (make) => {
    let lo = 1;
    let hi = 1 << 21;
    while (hi - lo > 1) { const m = (lo + hi) >> 1; if (off(make(m)).budget) hi = m; else lo = m; }
    return lo;
  };
  const plainHeld = 'v'.repeat(500);
  for (const [head, make] of [
    ['eval', (n) => `A=${plainHeld}; B=w; eval "echo git reset \\$A $B ${'x'.repeat(n)}"`],
    ['bash -c', (n) => `A=${plainHeld}; B=w; bash -c "echo git reset \\$A $B ${'x'.repeat(n)}"`],
  ]) {
    ok(`PR19 PIN reading a plain value costs no budget at the ceiling: ${head}`, !on(make(ceiling(make))).budget);
  }
  // base never pastes these: a paste that makes more records than the reading budget would be a refusal of its own.
  const rows = (n, row) => Array(n).fill(row).join('; ');
  for (const [label, c] of [
    ['several values each', `X='a;0'; X='a;1'; X='a;2'; X='a;3'; Y=a; Y=b; Y=c; eval "${rows(23, 'echo \\$X \\$X $Y')}; echo git"`],
    ['several held values', `X='a;0'; X='a;1'; X='a;2'; X='a;3'; Y=a; eval "${rows(40, 'echo \\$X \\$X $Y')}; echo git"`],
    ['past the pasted cap', `X='a;0'; Y=${'q'.repeat(300)}; eval "${rows(40, 'echo \\$X $Y')}; echo git"`],
    ['past the guard units', `X='a #'; Y=s; eval "echo \\$X $Y; ${Array.from({ length: 65 }, (_, i) => `echo git commit w${i}`).join('; ')}"`],
  ]) {
    ok(`PR20 PIN the paste adds no reading refusal: ${label}`, on(c).overflow.length === off(c).overflow.length, c.slice(0, 80));
  }
  const one1 = on(`git reset --{'1'..3}`).commands[0];
  ok('PR15 FIX a quoted sequence stays as written', one1.words.join(' ') === 'git reset --{1..3}' && !(one1.unknown || []).length, JSON.stringify(one1));
  const exp = sc.extractCommands(`git reset --{hard,''}`, { provenance: true, fillTopLevel: true, judgeHead: true }).commands;
  ok('PR16 PIN a word HEAD expands is untouched', exp.some((r) => r.words.includes('--hard')), JSON.stringify(exp));
}

// STDIN PRODUCERS (2026-11-07): the script an echo / printf hands a shell is bash's own output, beside HEAD's
// operands-joined reading; an output the model cannot know is an overflow beside each operand read as a line.
console.log('--- stdin producers: printf / echo output ---');
{
  const x = (c) => sc.extractCommands(c);
  const w = (c) => x(c).commands.map((r) => r.words.join(' '));
  const ovf = (c) => x(c).overflow.length;
  ok('SP1 FIX printf\'s format is applied to a piped script', w(`printf '%s\\n' 'git reset --hard' | bash`).includes('git reset --hard'), JSON.stringify(w(`printf '%s\\n' 'git reset --hard' | bash`)));
  ok('SP2 FIX … a process-substituted script file', w(`bash <(printf '%s\\n' 'git reset --hard')`).includes('git reset --hard'));
  ok('SP3 FIX … the format reused over every operand', w(`printf '%s\\n' ':' 'git reset --hard' | bash`).includes('git reset --hard'));
  ok('SP4 FIX … through < <()', w(`bash < <(printf '%s\\n' 'git reset --hard')`).includes('git reset --hard'));
  {
    const r = x(`source <(printf '%s\\n' ':' 'cd /P'); git add -A`);
    const cd = r.commands.find((y) => y.words.join(' ') === 'cd /P');
    // The output reading is a scope of its own inside the sourced script's, each joined into its parent.
    const reaches = (from, to) => from === to || (r.joins || []).some((j) => j.from.includes(from) && reaches(j.scope, to));
    ok('SP5 FIX a sourced printf script\'s cd is a reading joined into this shell', Boolean(cd) && cd.scope !== '0' && reaches(cd.scope, '0'), JSON.stringify([r.commands.map((y) => `${y.scope}:${y.words.join(' ')}`), r.joins]));
  }
  ok('SP6 FIX a format\'s own escapes split the script into lines', w(`printf 'git status\\ngit reset --hard\\n' | bash`).includes('git reset --hard'));
  ok('SP7 FIX echo -e escapes split the script into lines', w(`echo -e 'git status\\ngit reset --hard' | bash`).includes('git reset --hard'));
  ok('SP8 FIX a %b operand\'s escapes, octal and hex', w(`printf '%b' 'git\\040reset\\x20--hard' | bash`).includes('git reset --hard'), JSON.stringify(w(`printf '%b' 'git\\040reset\\x20--hard' | bash`)));
  ok('SP9 FIX bash drops a NUL byte from the script it reads', w(`printf 'git re\\0set --hard' | bash`).includes('git reset --hard'));
  ok('SP10 FIX %b\'s \\c ends the output', !w(`printf '%b' 'true\\c; git status' 'git reset --hard' | bash`).includes('git reset --hard') && w(`printf '%b' 'true\\c; git status' | bash`).includes('true'));
  ok('SP11 FIX a format from a variable leaves the script unknown', ovf(`printf "$F" 'git reset' '--hard' | bash`) === 1 && w(`printf "$F" 'git reset' '--hard' | bash`).includes('git reset'), JSON.stringify(x(`printf "$F" 'git reset' '--hard' | bash`).overflow));
  ok('SP12 FIX an operand whose word count is not known leaves the script unknown; a brace is expanded first (codex review 21)', ovf(`printf '%s\\n' $C | bash`) === 1 && ovf(`printf '%s\\n' *.sh | bash`) === 1 && ovf(`printf '%s\\n' {a,b} | bash`) === 0);
  ok('SP13 FIX a conversion the model does not apply leaves the script unknown', ovf(`printf '%(%F)T\\ngit reset --hard\\n' -1 | bash`) === 1 && ovf(`printf '%f' 1 | bash`) === 1);
  ok('SP14 PIN a quoted glob character is literal', ovf(`printf '%s\\n' 'a*' "b?" \\[c | bash`) === 0);
  const n = (c, t) => w(c).filter((y) => y === t).length;
  ok('SP15 PIN a format-only printf and a plain echo read as before: one reading', ovf(`printf 'git status' | bash`) === 0 && n(`printf 'git status' | bash`, 'git status') === 1 && n(`echo 'git status' | bash`, 'git status') === 1 && n(`echo -n 'git status' | bash`, 'git status') === 1, JSON.stringify(w(`echo 'git status' | bash`)));
  ok('SP16 PIN printf -v writes nothing to the pipe', !w(`printf -v x 'git reset --hard' | bash`).includes('git reset --hard') && ovf(`printf -v x 'git reset --hard' | bash`) === 0);
  {
    const r = x(`printf '%q\\n' 'git reset --hard' | bash`).commands;
    ok('SP17 FIX %q makes one word', r.some((y) => y.words.length === 1 && y.words[0] === 'git reset --hard') && !r.some((y) => y.words[0] === 'git'), JSON.stringify(r.map((y) => y.words)));
  }
  ok('SP18 FIX the reused format runs two lines', w(`printf '%s %s\\n' git reset --hard | bash`).includes('git reset') && !w(`printf '%s %s\\n' git reset --hard | bash`).includes('git reset --hard'));
  ok('SP19 PIN an operand holding a substitution is unknown; HEAD\'s reading stays (codex review 21)', ovf(`printf '%s\\n' "$(cat f)" | bash`) === 1 && n(`printf '%s\\n' "$(cat f)" | bash`, '%sn') === 1 && x(`printf '%s\\n' "$(date)" | bash`).opaque.length >= 1 && ovf(`printf '%s\\n' "$(date)" | bash`) === 1, JSON.stringify([w(`printf '%s\\n' "$(cat f)" | bash`), x(`printf '%s\\n' "$(date)" | bash`).opaque]));
  ok('SP20 PIN a double-quoted reference in a %s is unknown; HEAD\'s reading stays (codex review 21)', w(`printf 'git reset %s\\n' "$M" | bash`).some((y) => y.startsWith('git reset')) && ovf(`printf 'git reset %s\\n' "$M" | bash`) === 1, JSON.stringify(w(`printf 'git reset %s\\n' "$M" | bash`)));
  {
    const r = x(`printf 'gh api user\\n' | bash`).commands.filter((y) => y.words[0] === 'gh');
    ok('SP22 FIX an operand holding a file-read substitution: the output is still read (codex review 1)', w(`printf '%s\\n' 'git reset --hard' "$(cat /dev/null)" | bash`).includes('git reset --hard') && ovf(`printf '%s\\n' 'git reset --hard' $(cat /dev/null) | bash`) === 1);
    ok('SP24 FIX bash counts width, precision and %c in bytes: a non-ASCII value there is unknown (codex review 2)', ovf(`printf ': %.2s\\ngit reset --hard\\n' 'é"' | bash`) === 1 && ovf(`printf '%c' é | bash`) === 1 && ovf(`printf '%s\\n' é | bash`) === 0);
    ok('SP25 FIX echo applies its escapes to a run-time value under -e or xpg_echo: unknown, -E included, as in printf (codex reviews 2, 18, 20, 21)', ovf(`X='git re\\0163et --hard'; echo -e "$X" | bash`) === 1 && ovf(`echo -E "$X" | bash`) === 1 && ovf(`printf '%s\\n' "$X" | bash`) === 1);
    ok('SP26 FIX a run-time word where echo takes options: the script is still read (codex reviews 4, 20)', w(`X=-n; echo -E "$X" 'git reset --hard' | bash`).includes('git reset --hard') && ovf(`X=-n; echo -E "$X" 'git reset --hard' | bash`) === 1);
    ok('SP27 FIX escapes on without -e (xpg_echo named, a shell other than bash) make a run-time echo word unknown (codex reviews 4, 20)', ovf(`shopt -s xpg_echo; echo "$X" | bash`) === 1 && ovf(`sh -c 'echo "$X" | sh'`) === 1 && ovf(`bash -c 'printf "%s\\n" x | sh'`) === 0 && ovf(`echo 'git status' | bash`) === 0);
    ok('SP28 FIX %d clamps to the 64-bit bound (codex review 4)', w(`printf 'git reset %d\\n' 9223372036854775808 | bash`).includes('git reset 9223372036854775807') && w(`printf 'git reset %d\\n' -9223372036854775809 | bash`).includes('git reset -9223372036854775808'));
    ok('SP29 FIX echo reads on past a run-time option word, through literal options (codex review 5)', w(`X=-n; echo "$X" -n 'git reset --hard' | bash`).includes('git reset --hard'));
    ok('SP30 FIX a run-time value kept as written is unknown where a `$` would not expand (codex review 5)', ovf(`printf "git '%s' --hard\\n" "$X" | bash`) === 1 && ovf(`printf '# %s\\n' "$X" | bash`) === 1 && ovf(`echo "git '" "$X" "'" | bash`) === 1 && ovf(`printf 'git "%s"\\n' "$X" | bash`) === 1 && ovf(`printf 'git %s\\n' "$X" | bash`) === 1);
    ok('SP31 FIX a run-time value is unknown at any spot (codex reviews 6, 21)', ovf(`printf 'git %sset --hard\\n' "$X" | bash`) === 1 && ovf(`printf 'cat <<%s\\nx\\nEOF\\n' "$X" | bash`) === 1 && ovf(`printf 'echo $%s\\n' "$X" | bash`) === 1 && ovf(`echo 'cat <<' "$X" | bash`) === 1 && ovf(`printf 'cd %s && git add -A\\n' "$D" | bash`) === 1 && ovf(`printf 'echo %s.\\n' "$X" | bash`) === 1);
    ok('SP32 FIX a run-time value after any `<<` is unknown; past a dropped echo option both escape readings (codex review 7)', ovf(`printf 'cat <<E%s\\nEOF\\ngit reset --hard\\n' "$X" | bash`) === 1 && w(`X=-n; echo "$X" 'git \\reset --hard' | bash`).includes('git reset --hard'));
    ok('SP33 FIX a run-time value\'s neighbours are read past a dropped NUL (codex review 8)', ovf(`printf 'git %s\\0set --hard\\n' "$X" | bash`) === 1 && ovf(`printf 'git %s\\0 --hard\\n' "$X" | bash`) === 1);
    ok('SP34 FIX a run-time value after a substitution the output opens is unknown; an operand past the cap is unknown before %d reads it (codex review 9)', ovf(`printf "echo \\"\\$(git '%s' --hard)\\"\\n" "$X" | bash`) === 1 && ovf(`printf '%d' '${'9'.repeat(70000)}' | bash`) === 1);
    ok('SP35 FIX every context check reads the text past a dropped NUL (codex review 10)', ovf(`printf "echo \\"\\$\\0(git '%s' --hard)\\"\\n" "$X" | bash`) === 1 && ovf(`printf 'git $\\0%s\\n' "$X" | bash`) === 1 && ovf(`printf 'git \\0%s\\0 --hard\\n' "$X" | bash`) === 1);
    ok('SP36 FIX a producer word reading its own frame is unknown; a single-quoted one is the next shell\'s (codex review 11)', ovf(`bash -c 'printf "git %s --hard\\n" "$@" | bash' _ status reset`) === 1 && ovf(`bash -c 'echo "$1" | bash' _ x`) === 1 && ovf('printf "%s\\n" "$' + '{A[@]}" | bash') === 1 && ovf(`printf '%s\\n' '$1' | bash`) === 0 && ovf(`printf '%s\\n' "$X" | bash`) === 1);
    ok('SP37 FIX a field-split run-time word in echo\'s option position is unknown (codex review 12)', ovf(`X='-n git'; echo $X reset --hard | bash`) === 1 && ovf(`echo -n git '$X' | bash`) === 0);
    ok('SP38 FIX a run-time value in a string naming IFS is unknown; a flag on %q is unknown (codex review 13)', ovf(`IFS=:; printf 'git %s --hard\\n' "$X" | bash`) === 1 && ovf(`IFS=:; printf 'git status\\n' | bash`) === 0 && ovf(`printf "git '%#q'\\n" x | bash`) === 1);
    ok('SP39 FIX an unquoted tilde operand is unknown; a quoted one is literal (codex review 14)', ovf(`printf 'git %s --hard\\n' ~- | bash`) === 1 && ovf(`printf '%s\\n' '~' | bash`) === 0);
    {
      const big = `printf '${':\\n'.repeat(20000)}' | bash; git reset --hard`;
      const r = x(big);
      ok('SP40 FIX the extra readings pay their records from a pool of their own: past it they are taken back, unknown (codex review 14)', r.overflow.length === 1 && r.commands.length < 10 && r.commands.some((y) => y.words.join(' ') === 'git reset --hard'), JSON.stringify([r.overflow.length, r.commands.length]));
    }
    ok('SP41 FIX line continuations, quote-split IFS / xpg_echo spellings, and a linear frame test (codex review 15)', ovf(`printf 'git %s\\\\\nset --hard\\n' "$X" | bash`) === 1 && ovf(`declare I''FS=:; printf 'git %s --hard\\n' "$X" | bash`) === 1 && ovf(`shopt -s xpg_''echo; echo "$X" | bash`) === 1 && costRatio(`X=; printf '%s\\n' '${'${a'.repeat(30000)}'"$X$(true)" | bash`, `X=; printf '%s\\n' '${'${a'.repeat(300)}'"$X$(true)" | bash`, {}, { batch: 10 }).ratio < 400);
    ok('SP42 FIX a run-time value inside a parameter expansion is unknown; echo past its cap is unknown, cheaply (codex review 16)', ovf("printf 'git $" + "{Y:-%s} --hard\\n' \"$X\" | bash") === 1 && ovf(`echo '#${'a'.repeat(70000)}' | bash`) === 1 && costRatio(`echo '#${'a'.repeat(2000000)}' | bash`, `echo '#${'a'.repeat(2000000)}' | cat`, {}).ratio < 4);
    ok('SP43 FIX a run-time word with quotes in its literal part is unknown, as every run-time word is (codex reviews 17, 21)', ovf(`printf 'git %s --hard\\n' "'$X'" | bash`) === 1 && ovf(`echo "'$X'" | bash`) === 1 && ovf(`printf '%s\\n' "$A/$B" | bash`) === 1 && ovf(`printf 'cd %s\\n' "$D" | bash`) === 1 && ovf("printf '%s\\n' \"$" + "{X}.txt\" | bash") === 1);
    ok('SP44 FIX echo run-time words unknown however xpg_echo is set; and however IFS is set; a large quoted ~ costs little (codex reviews 18, 21)', ovf("shopt -s xpg_{echo,echo}; echo \"$X\" | bash") === 1 && ovf(`echo -n 'git status' | bash`) === 0 && ovf("declare I{F,F}S=:; printf '%s\\n' \"$X\" | bash") === 1 && ovf("printf '%s\\n' \"$X\" | bash") === 1 && costRatio(`echo '#${'~'.repeat(2000000)}' | bash`, `echo '#${'~'.repeat(2000000)}' | cat`, {}).ratio < 4);
    ok('SP45 FIX a long run-time name costs little (codex review 19)', ovf(`printf '%s\\n' "$X!" | bash`) === 1 && ovf(`printf '%s\\n' "a-$X.b" | bash`) === 1 && costRatio(`printf '%s\\n' "$${'A'.repeat(64000)}!" | bash`, `printf '%s\\n' "$${'A'.repeat(64000)}" | bash`, {}).ratio < 4);
    ok('SP46 FIX a run-time value at an assignment name, posix -E and an external producer are unknown; command / builtin are the builtin (codex review 20)', ovf(`X=G; printf '%s=reset; git "$G" --hard\\n' "$X" | bash`) === 1 && ovf(`X=G; printf '%s+=x\\n' "$X" | bash`) === 1 && ovf(`X=G; printf 'git %s =x\\n' "$X" | bash`) === 1 && ovf(`env printf 'git reset --hard\\c' | bash`) === 1 && ovf(`/usr/bin/printf 'git status' | bash`) === 1 && ovf(`nohup echo hi | bash`) === 1 && ovf(`command printf 'git status' | bash`) === 0 && ovf(`builtin echo hi | bash`) === 0 && ovf(`X=1 printf 'git status' | bash`) === 0);
    ok('SP47 FIX a glob or ~ in a word out of brace expansion is unknown; a string that may disable a builtin makes printf external (codex review 22)', ovf("OLDPWD=reset; printf 'git %s --hard\\n' {~-,sta'tus'} | bash") === 1 && ovf(`printf 'git %s\\n' {status,status} | bash`) === 0 && ovf("enable -n printf; command printf 'git reset --hard\\c' | bash") === 1 && ovf("en''able -n printf; printf x | bash") === 1 && ovf(`command printf 'git status' | bash`) === 0);
    ok('SP48 FIX enable is read from the walk, any spelling and either order; a word enable elsewhere is not (codex review 23)', ovf("en{a..a}ble -n printf; command printf 'git reset --hard\\c' | bash") === 1 && ovf("f() { command printf 'x' | bash; }; enable -n printf; f") === 1 && sc.extractCommands('X=en; $' + "{X}able -n printf; printf x | bash", SCOPED).overflow.length === 1 && ovf("echo enable; printf 'git status' | bash") === 0);
    ok('SP49 FIX echo is read once more with its option words; a producer another shell runs is unknown (codex review 24)', w("echo -e 'case X in\\ngit reset --hard' | bash").includes('git reset --hard') && ovf("sh -c \"printf 'x' | bash\"") === 1 && ovf("bash -c \"printf 'x' | bash\"") === 0);
    ok('SP50 FIX a producer in a string holding a carriage return is unknown (codex review 25)', ovf("printf ': #'\r'\\\\ngit reset --hard\\\\n' | bash") === 1 && ovf("printf 'git status' | bash") === 0);
    ok('SP51 FIX an output holding a carriage return is unknown (codex review 26)', ovf(`printf 'case\\r X in\\ngit reset --hard\\n' | bash`) === 1 && ovf(`printf 'git status\\n' | bash`) === 0);
    ok('SP52 FIX a carriage return in a decoded body; braces read both expanded and literal (codex review 27)', ovf("bash -c $'printf \\': #\\'\\r\\'\\\\\\\\ngit reset --hard\\\\\\\\n\\' | bash'") === 1 && w("bash -c \"set +B; printf 'cat <<{E,E}\\\\n%s\\\\ngit reset --hard\\\\n' {E,E} | bash\"").includes('git reset --hard') && w(`printf 'git %s\\n' {status,status} | bash`).includes('git status status'));
    ok('SP53 FIX a producer a wrapper body runs is foreign; same-shell bodies are not (claude review 28)', ovf(`flock /tmp/l -c "printf x | bash"`) === 1 && ovf(`watch "printf x | bash"`) === 1 && ovf(`eval "printf 'git status' | bash"`) === 0 && ovf("echo $(printf 'git status' | bash)") === 0 && ovf("f() { printf 'git status' | bash; }; f") === 0);
    const q = x(`printf 'git "%q" --hard\\n' reset | bash`).commands;
    ok('SP23 FIX %q is bash\'s own quoting, read inside the format (codex review 1)', q.some((y) => y.words.join('|') === 'git|reset|--hard') && x(`printf 'git %q\\n' 'reset --hard' | bash`).commands.some((y) => y.words.join('|') === 'git|reset --hard'), JSON.stringify(q.map((y) => y.words)));
    ok('SP21 FIX the second reading is flagged `unescaped` (gh-issue-write counts one written call once)', r.filter((y) => !y.unescaped).length === 1 && r.some((y) => y.unescaped), JSON.stringify(r));
  }
}

console.log('--- a $NAME head under a literal IFS (2026-11-11) ---');
// Brief .planning/backlog/2026-11-04-git-guard-head-declined-for-a-literal-ifs-is-never-judged.md: a string assigning
// a literal IFS no longer declines a `$NAME` head unread. Each value is walked as a reading per IFS it may be split with
// (bash's default and every literal value), and the head is still listed unknown; a chdir wrapper's directory word takes
// the same IFS readings in every consumer. Bash's fields: reports/2026-11-11-presteer-git-guard-literal-ifs-head-evidence/
// (cells.oracle.out, ifs-fields.*). FIX cells fail on the 3c11176c lib; PIN cells pass on both.
{
  const cw = (str, o = SCOPED) => sc.extractCommands(str, o).commands;
  const has = (cs, ws) => cs.some((c) => JSON.stringify(c.words) === JSON.stringify(ws));
  const unk = (cs, h) => cs.some((c) => c.words[0] === h && JSON.stringify(c.unknown) === '[0]');
  const a = cw("IFS=' '; G=git; $G clean -fd");
  ok('IFS1 FIX judgeHead: under a literal IFS the value is read, and the head stays listed unknown beside it',
    has(a, ['git', 'clean', '-fd']) && unk(a, '$G'), JSON.stringify(a));
  const b = cw('IFS=:; G=git:clean; $G -fd');
  ok('IFS2 FIX judgeHead: a non-blank IFS splits the value as bash does; the default reading is kept too',
    has(b, ['git', 'clean', '-fd']) && has(b, ['git:clean', '-fd']) && unk(b, '$G'), JSON.stringify(b));
  const c = cw('IFS=:; G=git::clean; $G -fd');
  ok('IFS3 FIX judgeHead: two adjacent non-blank IFS characters leave an empty field (bash: git \'\' clean -fd)',
    has(c, ['git', '', 'clean', '-fd']) && !has(c, ['git', 'clean', '-fd']), JSON.stringify(c));
  const d = sc.extractCommands('IFS=:; G=:git:clean; $G -fd', SCOPED).commands;
  ok('IFS4 FIX judgeHead: a leading non-blank IFS character leaves an empty command word, which runs nothing (noRun)',
    d.some((x) => JSON.stringify(x.words) === JSON.stringify(['', 'git', 'clean', '-fd']) && x.noRun) && !has(d, ['git', 'clean', '-fd']), JSON.stringify(d));
  const e = cw('IFS=t; G=gi; ${G}t clean -fd');
  ok('IFS5 FIX judgeHead: the literal suffix is never split, even on an IFS character', has(e, ['git', 'clean', '-fd']), JSON.stringify(e));
  const f = cw('IFS=:; G=git:clean; $G/x -fd');
  ok('IFS6 FIX judgeHead: the suffix joins the last field', has(f, ['git', 'clean/x', '-fd']), JSON.stringify(f));
  const g = cw('IFS="$X"; G=git; $G clean -fd');
  ok('IFS7 PIN judgeHead: an IFS that cannot be told declines the head as before, unread', !has(g, ['git', 'clean', '-fd']) && unk(g, '$G'), JSON.stringify(g));
  const h = cw('IFS=:; G=git; "$G" clean -fd');
  ok('IFS8 FIX judgeHead: a quoted head is one word whatever IFS holds', has(h, ['git', 'clean', '-fd']), JSON.stringify(h));
  const i = cw('G=echo; if false; then G=export; fi; $G IFS=:; H=git:clean; $H -fd');
  ok("IFS9 PIN judgeHead: a reading's IFS=: is rolled back, so a later head is filled as before", has(i, ['git:clean', '-fd']) && !has(i, ['git', 'clean', '-fd']), JSON.stringify(i));
  const j = cw("IFS=' '; G=git; $G clean -fd", {});
  ok('IFS10 PIN without judgeHead the library default is unchanged (no head fill)', has(j, ['$G', 'clean', '-fd']) && !has(j, ['git', 'clean', '-fd']), JSON.stringify(j));
  const k = cw('IFS=" "; D="/tmp git"; env -C $D reset --hard', {});
  ok('IFS11 FIX a chdir wrapper\'s directory under a literal IFS is split as bash splits it (every consumer), and read as written too',
    has(k, ['git', 'reset', '--hard']) && has(k, ['cd', '$D']), JSON.stringify(k));
  const l = cw('IFS=:; D=:/tmp:git; env -C$D reset --hard', {});
  ok('IFS12 FIX a glued -C directory: the flag keeps the empty first field, so env reads /tmp as its directory',
    has(l, ['git', 'reset', '--hard']), JSON.stringify(l));
  const q = cw('IFS="$X"; G=git; "$G" clean -fd');
  ok('IFS14 FIX judgeHead: a quoted head is read even when IFS cannot be told; the head stays listed unknown', has(q, ['git', 'clean', '-fd']) && unk(q, '$G'), JSON.stringify(q));
  const mb = cw('IFS=\u{1F600}; G=git\u{1F600}clean; $G -fd');
  ok('IFS15 FIX judgeHead: a non-ASCII IFS is one break (UTF-8 locale) and also read as its bytes (single-byte locale)',
    has(mb, ['git', 'clean', '-fd']) && has(mb, ['git', '', '', '', 'clean', '-fd']), JSON.stringify(mb));
  const nh = cw('IFS=:; G=command; H=git:reset; $G $H --hard');
  ok('IFS16 FIX judgeHead: a head behind a head\'s reading under a literal IFS is read one level down (review 1)', has(nh, ['git', 'reset', '--hard']), JSON.stringify(nh));
  const tw = cw('IFS=:; D=/tmp:git; E=; env -C $D$E reset --hard', {});
  ok('IFS17 FIX a chdir directory word of two references is split as bash splits it (review 1)', has(tw, ['git', 'reset', '--hard']), JSON.stringify(tw));
  const n3 = cw('IFS=:; G=command; H=env; J=git; $G $H $J clean -fd');
  ok('IFS18 FIX judgeHead: a chain of single-reading heads under IFS is read to its end, as the in-place fill reads it (review 2)', has(n3, ['git', 'clean', '-fd']), JSON.stringify(n3));
  const inst = ['set -euo pipefail', "IFS=$'\\n\\t'", 'SUDO=', 'if [ -n "$A" ]; then SUDO=sudo; elif [ -n "$B" ]; then SUDO=doas; elif [ -n "$C" ]; then SUDO="sudo -E"; fi',
    'PKG=apt-get', 'if [ -n "$D" ]; then PKG=dnf; elif [ -n "$E" ]; then PKG=yum; elif [ -n "$F" ]; then PKG=pacman; elif [ -n "$G" ]; then PKG=zypper; elif [ -n "$H" ]; then PKG="apk --no-cache"; fi']
    .concat(Array.from({ length: 125 }, (_, n) => `$SUDO $PKG install x${n}`), ['git status']).join('\n');
  const ir = sc.extractCommands(inst, SCOPED);
  ok('IFS19 PIN judgeHead: a strict-mode installer with multi-valued wrapper heads stays inside the step budget (review 4)', !ir.budget && ir.steps.walks < 4096, JSON.stringify(ir.steps));
  // Cost: 16 IFS values x 16 head values, each reading one walk; the readings are deduplicated by their words.
  const ifs = Array.from({ length: 16 }, (_, n) => `IFS=${String.fromCharCode(97 + n)}`).join('; ');
  const vals = Array.from({ length: 16 }, (_, n) => `G=git${String.fromCharCode(97 + n)}clean`).join('; ');
  const big = sc.extractCommands(`${ifs}; ${vals}; ` + Array(8).fill('$G -fd').join('; '), SCOPED);
  ok('IFS13 PIN judgeHead: 16 IFS values x 16 head values x 8 uses stay bounded (records, walks)', big.commands.length < 5000 && big.steps.walks < 4096,
    JSON.stringify({ n: big.commands.length, steps: big.steps }));
}

// ── MAY-NOT-RUN REGIONS (2026-11-11, flowJoins; brief 2026-11-04-git-guard-missing-directory-rule-takes-the-first-link-only)
{
  const FJ = { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true, pathHints: true, provenance: true, flowJoins: true };
  const NF = { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true, pathHints: true, provenance: true };
  const enc = (c, o) => { const r = sc.extractCommands(c, o); return sc.encodeScoped(r.commands, r.overflow, r.budget, r.joins, r.cdpath).replace(/\0/g, '|'); };
  const jf = (c) => JSON.stringify(sc.extractCommands(c, FJ).joins.map((j) => [j.scope, j.from]));
  const scopeOf = (c, w) => (sc.extractCommands(c, FJ).commands.find((x) => x.words.join(' ') === w) || {}).scope;
  ok('MR1 FIX a cd behind && is a stretch, joined back', jf('[ -d nope ] && cd /tmp; git clean -fd') === '[["0",["0.r1"]]]', jf('[ -d nope ] && cd /tmp; git clean -fd'));
  ok('MR2 FIX || operand, if body, function body', jf('true || cd /tmp; git x') === '[["0",["0.r1"]]]' && jf('if false; then cd /tmp; fi; git x') === '[["0",["0.r1"]]]' &&
    jf('f() { cd /tmp; }; git x') === '[["0",["0.r1"]]]', jf('f() { cd /tmp; }; git x'));
  ok('MR3 PIN a certain cd leaves no stretch', jf('cd /tmp && git x') === '[]' && jf('cd /tmp; git x') === '[]' && scopeOf('cd /tmp && git x', 'git x') === '0');
  ok('MR4 FIX a run of && operands is one stretch: the git command sits in the cd\'s scope', scopeOf('[ -d x ] && cd x && git y', 'git y') === '0.r1' &&
    scopeOf('[ -d x ] && cd x && git y', 'cd x') === '0.r1');
  ok('MR5 FIX an && operand after an || one starts a new stretch', jf('a || cd x && git y') === '[["0",["0.r1"]]]' && scopeOf('a || cd x && git y', 'git y') === '0');
  ok('MR6 PIN a stretch that never moves leaves the output byte-identical to the option off', enc('a && b; c || d; if x; then y; fi; git z', FJ) === enc('a && b; c || d; if x; then y; fi; git z', NF));
  ok('MR7 PIN other scope ids keep their numbers', enc('x && ( cd y; git z ); ( a )', FJ) === enc('x && ( cd y; git z ); ( a )', NF));
  ok('MR8 PIN off by default: the library default sees no stretch', JSON.stringify(sc.extractCommands('[ -d nope ] && cd /tmp; git x').joins) === '[]');
  ok('MR9 FIX elif nests, siblings joined as they end', jf('if a; then cd /a; elif b; then cd /b; else cd /c; fi; git x') === '[["0",["0.r1"]],["0.r2",["0.r2.r3"]],["0.r2",["0.r2.r4"]],["0",["0.r2"]]]',
    jf('if a; then cd /a; elif b; then cd /b; else cd /c; fi; git x'));
  ok('MR10 FIX a quoted or escaped reserved word is a command (codex pre-steer pass 1)', jf("if false; then 'fi'; cd /tmp; fi; git x") === '[["0",["0.r1"]]]' &&
    jf('f() { \\}; cd /tmp; }; git x') === '[["0",["0.r1"]]]', jf("if false; then 'fi'; cd /tmp; fi; git x"));
  ok('MR11 FIX time before a compound (codex pre-steer pass 1)', jf('time -p if false; then cd /tmp; fi; git x') === '[["0",["0.r1"]]]', jf('time -p if false; then cd /tmp; fi; git x'));
  ok('MR12 FIX a stretch holding dirs counts as moving (codex pre-steer pass 1)', jf('pushd /tmp; false && dirs -c; popd; git x') === '[["0",["0.r1"]]]', jf('pushd /tmp; false && dirs -c; popd; git x'));
  ok('MR16 FIX a for / select brace body is a stretch (review 2)', jf('for x in; { cd /tmp; }; git x') === '[["0",["0.r1"]]]' && jf('select x in; { cd /tmp; }; git x') === '[["0",["0.r1"]]]', jf('for x in; { cd /tmp; }; git x'));
  ok('MR17 FIX a for / select / function name is never a reserved word (review 3)', jf('for done in $E; do cd /tmp; done; git x') === '[["0",["0.r1"]]]' && jf('if false; then function fi { :; }; cd /tmp; fi; git x') === '[["0",["0.r1"]]]', jf('for done in $E; do cd /tmp; done; git x'));
  ok('MR18 FIX a function definition is read after the reserved words before it (review 4)', jf('if false; then f() { :; }; cd /tmp; fi; git x') === '[["0",["0.r1"]]]' && jf('if true; then function f { cd /tmp; }; git x; fi') === '[["0.r1",["0.r1.r2"]],["0",["0.r1"]]]', jf('if true; then function f { cd /tmp; }; git x; fi'));
  ok('MR19 FIX a word after a redirection is no reserved word (review 5)', jf('if false; then 2>&1 fi; cd /tmp; fi; git x') === '[["0",["0.r1"]]]', jf('if false; then 2>&1 fi; cd /tmp; fi; git x'));
  const deep = `${'if a; then '.repeat(70)}cd /tmp${'; fi'.repeat(70)}; git status`;
  ok('MR14 FIX stretches nested past 64 stop the extraction (step budget)', sc.extractCommands(deep, FJ).budget === true && !sc.extractCommands(deep, NF).budget);
  ok('MR15 FIX a backgrounded stretch moves with its list', jf('a && cd x & git y') === '[["0.1",["0.1.r1"]]]', jf('a && cd x & git y'));
}

// ── QUOTE-ENDED NAMES (2026-11-13; brief 2026-10-13-extractor-quoted-reference-fused-with-following-text)
// A name ends where a quote or an escape starts or ends, as bash ends it: `"$F"e` is `${F}e`, not `$Fe`.
{
  const FT = { fillTopLevel: true };
  const words = (c, o = FT) => JSON.stringify(sc.extractCommands(c, o).commands.map((x) => x.words));
  const tok1 = (s) => sc.extractCommands(`echo ${s}`).commands[0].words[1];
  ok('QN1 FIX a double-quoted reference ends at its closing quote', words('F=--forc; git push "$F"e origin main') === '[["git","push","--force","origin","main"]]', words('F=--forc; git push "$F"e origin main'));
  ok('QN2 FIX a bare reference ends at an opening quote, an escape and an empty pair', words('F=-; git clean $F"fd" $F\\fd $F""fd $F""""fd') === '[["git","clean","-fd","-fd","-fd","-fd"]]', words('F=-; git clean $F"fd" $F\\fd $F""fd $F""""fd'));
  ok('QN3 FIX two quoted strings side by side, and a prefix inside the quotes', words('F=-; G=x; git add "$F""A" "a$G"b') === '[["git","add","-A","axb"]]', words('F=-; G=x; git add "$F""A" "a$G"b'));
  ok('QN4 FIX a refspec: `+main` from `"$B"in`', words('B=+ma; git push origin "$B"in') === '[["git","push","origin","+main"]]', words('B=+ma; git push origin "$B"in'));
  ok('QN5 FIX an unset name stays unknown, under its own name', tok1('"$ZZQN"x') === '${ZZQN}x' && JSON.stringify(sc.extractCommands('echo "$ZZQN"x').commands[0].unknown) === '[1]', tok1('"$ZZQN"x'));
  ok('QN6 PIN a name the quotes hold whole is read whole', tok1('"$Fe"') === '$Fe' && tok1('$Fe') === '$Fe' && tok1('"${F}"e') === '${F}e', tok1('"$Fe"'));
  ok('QN7 PIN a `$` that is no reference is left as written', tok1("'$F'x") === '$Fx' && tok1('"\\$F"x') === '$Fx' && tok1('\\$F"x"') === '$Fx', [tok1("'$F'x"), tok1('"\\$F"x'), tok1('\\$F"x"')].join(' '));
  ok('QN8 PIN no name character after the cut: the word is unchanged', tok1('"$F"/x') === '$F/x' && tok1('"$F"-x') === '$F-x' && tok1('"$F"') === '$F', tok1('"$F"/x'));
  ok('QN9 PIN outside the witness grammar nothing moves ($\'…\', $"…", a substitution in the word)', tok1("$F$'e'") === '$Fe' && tok1('$F$"e"') === '$Fe' && words('F=--forc; git push "$F"e"$(true)" origin main').includes('$Fe'),
    [tok1("$F$'e'"), tok1('$F$"e"')].join(' '));
  ok('QN10 FIX a body reads the same: bash -c and eval', words(`F=--forc; bash -c 'F=--forc; git push "$F"e origin main'`).includes('"--force"') && words(`F=--forc; eval 'git push "$F"e origin main'`).includes('"--force"'),
    words(`F=--forc; bash -c 'F=--forc; git push "$F"e origin main'`));
  ok('QN11 FIX a fused brace word: `"$F"e{,}` is two words', words('F=--forc; git push "$F"e{,} origin') === '[["git","push","--force","--force","origin"]]', words('F=--forc; git push "$F"e{,} origin'));
  // A value holding a reference stays as written and unknown (the table's rule, `X="$H"` too); only the name moves.
  ok('QN12 FIX an assignment value names the same reference', words('H=/; X="$H"x; rm -rf "$X"') === '[["rm","-rf","${H}x"]]', words('H=/; X="$H"x; rm -rf "$X"'));
  // The rewritten word keeps a K12 record its witness agrees with (cuts included), so the provenance readings still see it.
  const { tokenize } = require(path.join(LIB, 'shell-tokenize.js'));
  const raw = tokenize('"$F"e').tokens[0];
  ok('QN13 PIN the tokenizer itself still reads `$Fe` (the change is the extractor\'s, not a K patch)', raw.text === '$Fe', raw.text);
  ok('QN14 FIX the witness reports its cuts and raw offsets', !!sc.wordWitness && JSON.stringify(sc.wordWitness('"$F"e').cuts) === '[0,2]' && JSON.stringify(sc.wordWitness('$F\\e').cuts) === '[2,3]' &&
    JSON.stringify(sc.wordWitness("a''b").cuts) === '[1]' && JSON.stringify(sc.wordWitness('"$F"e').at) === '[1,2,4]', JSON.stringify(sc.wordWitness('"$F"e')));
  ok('QN16 PIN a word holding a literal `$` keeps its old reading (the scans fill every `$` of the dequoted text: `\\$G"$H"ld` is `$Gbuild` in bash)',
    words('G=; H=bui; rm -rf \\$G"$H"ld') === '[["rm","-rf","$Hld"]]' && words(`F=--forc; git push '$G'"$F"e origin main`) === '[["git","push","$G$Fe","origin","main"]]',
    words('G=; H=bui; rm -rf \\$G"$H"ld'));
  const LN = 'F'.repeat(258);
  ok('QN17 FIX a name past 255 characters still ends at its quote (the witness reads `${NAME}` of any length)',
    words(`${LN}=--forc; git push "$${LN}"e origin main`) === '[["git","push","--force","origin","main"]]', words(`${LN}=--forc; git push "$${LN}"e origin main`).slice(0, 80));
  // Every reference read, and the time grows with the word: 5,000 and 40,000 fused references, best of two each (a
  // linear pass is ~8x; the bound 24x refuses a quadratic one, ~64x).
  const qnT = (k) => { let best = Infinity, r = null; for (let n = 0; n < 2; n++) { const t0 = process.hrtime.bigint(); r = sc.extractCommands('echo ' + '"$F"e'.repeat(k)); best = Math.min(best, Number(process.hrtime.bigint() - t0) / 1e6); } return [best, r.commands[0].words[1] === '${F}e'.repeat(k)]; };
  const qnS = qnT(5000), qnL = qnT(40000);
  ok('QN15 FIX 40,000 fused references in one word are all read, in time linear in the word', qnS[1] && qnL[1] && qnL[0] < Math.max(qnS[0], 5) * 24,
    JSON.stringify({ small: qnS, large: qnL }));
}

// The tokenizer's compat entry points (vendor re-sync to GSD v1.22.0, 2026-11-22). GSD #5255 reads a command four
// ways and charges a module-wide reader budget; every consumer here calls tokenize(text, options) /
// collectSubstitutions(body, nested), which read bash's way by default and give each call a budget of its own.
{
  const tk = require(path.join(LIB, 'shell-tokenize.js'));
  const wordsOf = (r) => r.tokens.filter((t) => t.kind === 'word').map((t) => t.text);
  const view = (r) => JSON.stringify({ t: r.tokens.map((t) => [t.kind, t.text, t.quoted, t.seg]), n: r.nested });
  // K3 removal: bash's own values, read from the shell oracle (argv mode, 2026-11-22).
  const ESC = "echo $'x\\'y'; git push -f";
  ok('TK1 PIN the default reading is bash\'s: an escaped quote in $\'…\' closes nothing', JSON.stringify(wordsOf(tk.tokenize(ESC))) === JSON.stringify(['echo', "x'y", 'git', 'push', '-f']), JSON.stringify(wordsOf(tk.tokenize(ESC))));
  ok('TK2 PIN an explicit bash reading is the default', view(tk.tokenize(ESC, { reading: 'bash' })) === view(tk.tokenize(ESC)) && view(tk.tokenize(ESC, {})) === view(tk.tokenize(ESC)));
  ok('TK3 PIN an explicit false reading is the plain reading (GSD before #5255: `$` then a plain quote)',
    JSON.stringify(wordsOf(tk.tokenize(ESC, { reading: false }))) === JSON.stringify(['echo', '$x\\y; git push -f']), JSON.stringify(wordsOf(tk.tokenize(ESC, { reading: false }))));
  const VALS = "printf '<%s>' $'\\x2e\\x65nv' $'\\101\\102' $'\\u00e9' $'a\\cAb' $'q\\0r's $'\\e[0m' $'\\z'";
  const BASH_VALS = ['printf', '<%s>', '.env', 'AB', 'é', 'a\u0001b', 'qs', '\u001b[0m', '\\z'];
  ok('TK4 PIN $\'…\' values are bash\'s: hex, octal, \\u, \\c, a NUL ending the value, \\e, an unknown escape', JSON.stringify(wordsOf(tk.tokenize(VALS))) === JSON.stringify(BASH_VALS), JSON.stringify(wordsOf(tk.tokenize(VALS))));
  // Two shapes bash runs that the removed K3 decoder misread (RED at the GSD v1.19.0 build): a line continuation
  // between `$` and its quote, and bash's `\x{…}` escape.
  cell('TK5 FIX a $ joined to its quote by a line continuation is $\'…\'', "echo $\\\n'x\\'y'; git push -f", { only: ["echo x'y", 'git push -f'] });
  cell('TK6 FIX bash\'s \\x{…} escape spells the command', "$'\\x{67}it' push -f", { only: ['git push -f'] });
  const sp = tk.tokenize('a "b c" d', { spans: true }).tokens.map((t) => [t.text, t.start, t.end]);
  const spf = tk.tokenize("a $'b' d", { spans: true, reading: false }).tokens.map((t) => [t.text, t.start, t.end]);
  ok('TK7 PIN spans are still given, under any reading', JSON.stringify(sp) === '[["a",0,1],["b c",2,7],["d",8,9]]' && JSON.stringify(spf) === '[["a",0,1],["$b",2,6],["d",7,8]]', JSON.stringify([sp, spf]));
  let threw = null;
  try { tk.tokenize('a', false); } catch (e) { threw = e; }
  ok('TK8 PIN options are an object: GSD\'s positional reading is refused, not read as no options', threw instanceof TypeError, String(threw));
  // A commit message through a heredoc, 1,059 characters: under bash's reading each read charges ~1,032 reader
  // steps, so a budget shared across calls runs out on call 8,129 (measured on a raw GSD v1.22.0 import).
  const C = 'git commit -m "$(cat <<\'EOF\'\n' + 'Fix the thing in the parser.\n'.repeat(35) + 'EOF\n)" -- a.txt';
  const want = view(tk.tokenize(C));
  tk.setReaderBudget(1 << 30);
  tk.tokenizeReading(C, 'bash');
  const charge = (1 << 30) - tk.readerBudget().left;
  const calls = Math.ceil((8 * 1024 * 1024) / Math.max(charge, 1)) + 50;
  let same = 0;
  for (let k = 0; k < calls; k++) if (view(tk.tokenize(C)) === want) same++;
  ok(`TK9 FIX repeated compat calls are independent: ${calls} reads of one ordinary command, past where a shared budget runs out, all alike`, charge > 0 && same === calls, JSON.stringify({ charge, calls, same }));
  // A call that spends its own budget (unclosed `${$(` chains read again by every enclosing reader) throws the
  // budget error, and the next call starts with a full budget.
  let spent = null;
  try { tk.tokenize('echo a; ' + '${$('.repeat(40)); } catch (e) { spent = e; }
  ok('TK10 FIX a compat call that spends its budget throws the budget error, and the next call is whole', spent === tk.SCAN_BUDGET_SPENT && view(tk.tokenize(C)) === want, String(spent));
  // The key-read guard's scan state (its per-command budget, spent or not) is neither read nor changed by a compat call.
  tk.setReaderBudget(7);
  let inner = null;
  try { tk.tokenizeReading('echo "$(true)$(true)"', 'bash'); } catch (e) { inner = e; }
  const held = JSON.stringify(tk.readerBudget());
  const mid = view(tk.tokenize(C));
  const after = JSON.stringify(tk.readerBudget());
  const cs = [];
  tk.collectSubstitutions('a $(b) `c`', cs);
  tk.setReaderBudget(8 * 1024 * 1024);
  ok('TK11 FIX a compat call neither reads nor resets a spent scan budget', inner === tk.SCAN_BUDGET_SPENT && held === after && JSON.parse(after).spent === true &&
    mid === want && JSON.stringify(cs) === '["b","c"]', JSON.stringify({ held, after, cs }));
  // The extractor turns that budget error into its own step-budget outcome (an opaque STEP_BUDGET entry), never a
  // throw: evaluate() reads a throw as allow, which let a spent chain before `git push --force` through (RED before
  // the shell-commands.js catch, 2026-11-22). Unwrapped and inside `bash -c` alike.
  const SPEND = 'echo ' + '${$('.repeat(40) + '; git push --force';
  let op = [];
  let dv = [];
  try {
    op = (sc.extractCommands(SPEND).opaque || []).map((o) => o.reason);
    dv = dr ? [SPEND, `bash -c '${SPEND}'`].map((c) => dr.evaluate(c, process.env, '/tmp')) : [];
  } catch (e) { op = [`threw: ${e.message}`]; }
  ok('TK12 FIX a spent tokenizer budget is the extractor\'s step budget: opaque, and the deny re-evaluator refuses', op.includes('step budget') && dv.length === 2 && dv.every((v) => v && /more steps/.test(v.reason)), JSON.stringify({ op, dv: dv.map((v) => v && v.reason.slice(0, 40)) }));
}

console.log('--- a reference default ends at its balancing } (brief 2026-11-04-extractor-reference-default-ends-at-first-close-brace) ---');
// bash ends `${X:-…}` at the `}` that balances its `${`, past a nested `${…}` and anything quoted (shell oracle 2026-11-24:
// `git reset --hard` for every shape). The word is either bash's value or unknown, never a known word ending in `}`.
for (const [id, s] of [['RD1', 'X=--hard; git reset ${X:-${Y:-a}}'], ['RD2', 'X=--hard; git reset ${X:-"}"}'],
  ['RD3', 'X=--hard; git reset ${X:-\\}}'], ['RD4', "X=--hard; git reset ${X:-'}'}"], ['RD5', 'X=--hard; git reset "${X:-"}"}"'],
  ['RD6', 'X=--hard; git reset ${X-${Y}}']]) {
  let rec = null;
  try { rec = sc.extractCommands(s, SCOPED).commands.find((c) => c.words[0] === 'git'); } catch (e) { rec = { threw: e.message }; }
  const w = rec && rec.words ? rec.words[2] : undefined;
  const unk = !!(rec && rec.unknown && rec.unknown.includes(2));
  ok(`${id} FIX ${s}: the reset word is bash's --hard or unknown, never a known word ending in }`, !!rec && rec.words && (w === '--hard' || unk), JSON.stringify(rec));
}
// (b′), operator pick 2026-11-24: a value the string sets is used (RD7, RD8 fail under a reading that leaves every such
// default unknown, the negative controls); a default bash would use is unknown; a default with
// none of `${`, a quote or a backslash is still computed.
for (const [id, tag, s, want, wantUnk] of [['RD7', 'FIX', 'X=--soft; git reset ${X:-${Y:-a}}', '--soft', false],
  ['RD8', 'FIX', 'X=--soft; git reset "${X:-\'}\'}"x', '--softx', false], ['RD9', 'FIX', 'git reset ${X:-"--hard"}', null, true],
  ['RD10', 'PIN', 'git reset ${X:-${Y:---hard}}', null, true], ['RD11', 'PIN', 'git reset ${X:-a}', 'a', false],
  // A `$'…'` span's `\\'` does not end it (close review round 1): the reference ends at the `}` after the span.
  ['RD12', 'FIX', "X=--; git reset ${X:-$'\\''}hard", '--hard', false], ['RD13', 'FIX', "X=ok; git reset ${X:-$'a\\'b'}tail", 'oktail', false]]) {
  let rec = null;
  try { rec = sc.extractCommands(s, SCOPED).commands.find((c) => c.words[0] === 'git'); } catch (e) { rec = { threw: e.message }; }
  const unk = !!(rec && rec.unknown && rec.unknown.includes(2));
  ok(`${id} ${tag} ${s}: ${wantUnk ? 'unknown' : `the known ${want}`}`, !!rec && rec.words && unk === wantUnk && (want === null || rec.words[2] === want), JSON.stringify(rec));
}

console.log('--- a default bash uses is unknown AND read (brief 2026-11-24-git-guard-flag-arms-allow-a-reference-default-that-supplies-a-flag, A′) ---');
// The word keeps its (b′) unknown record first; one more record carries the default bash uses (shell oracle 2026-11-25,
// F / G unset unless set in the shape). A FIX cell fails on the (b′) build, which gave no such record.
{
  const recs = (s) => sc.extractCommands(s, SCOPED).commands.filter((c) => c.words[0] === 'git');
  const known = (s, i) => recs(s).filter((c) => !(c.unknown || []).includes(i)).map((c) => c.words[i]);
  for (const [id, s, i, want] of [['FD1', 'git push origin ${F:-"--force"}', 3, '--force'], ['FD2', "git push origin ${F:-'-f'}", 3, '-f'],
    ['FD3', 'git push origin ${F:-${G:---force}}', 3, '--force'], ['FD4', 'git clean ${F:-"-fdx"}', 2, '-fdx'],
    ['FD5', 'git checkout ${F:-"-B"} main', 2, '-B'], ['FD6', 'git push origin ${F:-"+main"}', 3, '+main'],
    ['FD7', 'G=-f; git push origin ${F:-"$G"}', 3, '-f'], ['FD8', 'git push origin ${F:-\\-\\-force}', 3, '--force'],
    // Inside a double-quoted word the default's single quotes are literal (bash passes '--force' with its quotes).
    ['FD9', "git push origin \"${F:-'--force'}\"", 3, "'--force'"], ['FD10', 'git push origin "${F:-${G:---force}}"', 3, '--force'],
    ['FD11', 'git push origin ${F:-"a"\'b\'\\c}', 3, 'abc']]) {
    const r = recs(s);
    ok(`${id} FIX ${s}: unknown, and also the known ${want}`, r.length === 2 && (r[0].unknown || []).includes(i) && JSON.stringify(known(s, i)) === JSON.stringify([want]), JSON.stringify(r));
  }
  // Declined (no reading; the word stays unknown only): bash's value is not modelled here (ANSI-C, a substitution, a
  // backquote), it splits / globs (unquoted whitespace, a pattern), it is empty, it holds a bare `~` (bash's tilde rules
  // are not modelled: `${F:-~"/x"}` is the literal ~/x), or its quoting needs bash's inner-quote rule (`"${F:-"\x"}"` is x).
  for (const [id, s] of [['FD12', "git push origin ${F:-$'--force'}"], ['FD13', 'git push origin ${F:-"$(printf x)"}'],
    ['FD14', 'git push origin ${F:-"`printf x`"}'], ['FD15', 'git push origin ${F:-"a b"}'], ['FD16', 'git push origin ${F:-"*"}'],
    ['FD17', 'git push origin "${F:-"\\x"}"'], ['FD18', 'git push origin ${F:-""}'], ['FD19', 'git push origin ${F:-~"/x"}']]) {
    const r = recs(s);
    ok(`${id} PIN ${s}: unknown, no reading`, r.length === 1 && (r[0].unknown || []).includes(3), JSON.stringify(r));
  }
  // A value the string sets is used, never the default: no second record.
  ok('FD20 PIN F=main; git push origin ${F:-"--force"}: the known main only', JSON.stringify(recs('F=main; git push origin ${F:-"--force"}').map((c) => c.words[3])) === '["main"]');
  // Negative control for the form order: the readings follow every form the word had without them, so the 16-form cap
  // cuts a reading first. Interleaving them dropped the last forms of the word before (F's tenth to sixteenth value).
  let s16 = '';
  for (let k = 1; k <= 15; k++) s16 += `if x; then F=a${k}; fi; `;
  s16 += 'if x; then F=--force; fi; git push origin $F ${X:-"x"}';
  ok('FD21 PIN negative control for the form order: the cap keeps every form the word had without its reading (F\'s last value, --force, survives; red when the readings interleave)', recs(s16).some((c) => c.words[3] === '--force'), JSON.stringify(recs(s16).map((c) => c.words[3])));
  // A reading never counts toward the cap (close review round 1, 2026-11-25): the forms without readings are exactly
  // the ones the word had before, unknown marks included. At aa7cd685 nine loop values beside ${F:-"main"} passed the
  // cap and marked the literal --dry-run (word 4) unknown.
  const cap = 'for X in --dry-run v02 v03 v04 v05 v06 v07 v08 v09; do git push origin ${F:-"main"} "$X"; done';
  const capDry = recs(cap).filter((c) => c.words[4] === '--dry-run');
  ok('FD23 FIX a reading does not push a later word past the cap (--dry-run stays known in every form)', capDry.length >= 1 && capDry.every((c) => !(c.unknown || []).includes(4)), JSON.stringify(capDry));
  // A loop over such a default holds an unknown value; the reading adds none.
  const lp = sc.extractCommands('for f in ${X:-"--force"}; do git push origin $f; done', SCOPED).commands.filter((c) => c.words[0] === 'git');
  ok('FD22 PIN a loop over a default keeps its variable unknown only', lp.length === 1 && (lp[0].unknown || []).includes(3), JSON.stringify(lp));
}

// KEY-GUARD OPTIONS altValues / srcWords / readTargets (2026-11-24; EXTRACTOR OPTIONS; docs/decisions.md row of
// that date). Off — every other consumer — nothing changes: the alternate stays unknown, no `src`, no `reads`.
{
  const K = { fillTopLevel: true, altValues: true, srcWords: true, readTargets: true };
  const cmd = (s, o) => sc.extractCommands(s, o).commands.find((c) => c.words[0] === 'cat');
  const alt = (s) => { const r = sc.extractCommands(s, K).commands.filter((c) => c.words[0] === 'cat'); return r.map((c) => c.words.slice(1).join(' ')); };
  ok('altValues off: ${x:+w} stays unknown', (() => { const c = cmd('cat ${x:+w}', { fillTopLevel: true }); return c && c.unknown && c.unknown.includes(1); })());
  ok('altValues: ${x:+w} with x never assigned gives w and nothing', JSON.stringify(alt('cat ${x:+w}').sort()) === JSON.stringify(['', 'w']), JSON.stringify(alt('cat ${x:+w}')));
  ok('altValues: x=1 → ${x:+w} gives w only', JSON.stringify(alt('x=1; cat ${x:+w}')) === JSON.stringify(['w']), JSON.stringify(alt('x=1; cat ${x:+w}')));
  ok('altValues: x= → ${x:+w} gives nothing, ${x+w} gives w', JSON.stringify(alt('x=; cat ${x:+w}')) === JSON.stringify(['']) && JSON.stringify(alt('x=; cat ${x+w}')) === JSON.stringify(['w']));
  ok('altValues: an alternate whose default holds a nested reference stays unknown', (() => { const c = cmd('cat ${x:+${y:-w}}', K); return c && c.unknown && c.unknown.includes(1); })());
  const f = cmd('x=a; cat $x', K);
  ok('srcWords: a filled command carries its words as written', f && JSON.stringify(f.words) === '["cat","a"]' && JSON.stringify(f.src) === '["cat","$x"]', JSON.stringify(f));
  ok('srcWords: an unfilled command carries no src', (() => { const c = cmd('cat a', K); return c && c.src === undefined; })());
  ok('srcWords off: no src', (() => { const c = cmd('x=a; cat $x', { fillTopLevel: true }); return c && c.src === undefined; })());
  const reads = (s) => (sc.extractCommands(s, K).reads || []).map((r) => `${r.op} ${r.src}→${r.vals.join('|')}`);
  ok('readTargets: a filled `<` target', JSON.stringify(reads('x=a; cat < $x')) === JSON.stringify(['< $x→a']), JSON.stringify(reads('x=a; cat < $x')));
  ok('readTargets: a redirect with no command inside $( )', reads('x=a; echo "$(< $x)"').some((r) => r.endsWith('→a')), JSON.stringify(reads('x=a; echo "$(< $x)"')));
  ok('readTargets: a target that splits adds nothing (ambiguous redirect)', reads('x="a b"; cat < $x').length === 0, JSON.stringify(reads('x="a b"; cat < $x')));
  ok('readTargets: a here-string, `<>`, an output and an unfilled target add nothing',
    ['x=a; cat <<< $x', 'x=a; exec 3<> $x', 'x=a; cat > $x', 'cat < a', 'cat < $U'].every((s) => reads(s).length === 0));
  ok('readTargets off: no reads key', sc.extractCommands('x=a; cat < $x', { fillTopLevel: true }).reads === undefined);
}

// END OF OPTIONS (2026-11-24): bash's eval drops one `--` before its code
// (.planning/backlog/shipped/2026-11-07-extractor-keeps-evals-double-dash-as-the-bodys-first-word.md). Each wrapper
// that already dropped it is pinned beside them (that brief's AC-2).
{
  const FT = { fillTopLevel: true };
  const OPTS = [{}, FT, { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true, provenance: true }];
  const recs = (c, o = {}) => sc.extractCommands(c, o).commands.filter((x) => x.via.length).map((x) => JSON.stringify([x.words, x.via]));
  const has = (c, words, via) => OPTS.every((o) => recs(c, o).includes(JSON.stringify([words, via])));
  const noDash = (c) => OPTS.every((o) => !recs(c, o).some((r) => r.startsWith('[["--"')));
  const R = ['git', 'reset', '--hard'];
  ok("ED1 FIX eval -- 'git reset --hard': the body's first word is git, never --", has("eval -- 'git reset --hard'", R, ['eval']) && noDash("eval -- 'git reset --hard'"), JSON.stringify(recs("eval -- 'git reset --hard'")));
  ok('ED2 FIX eval -- with unquoted operands', has('eval -- git reset --hard', R, ['eval']) && noDash('eval -- git reset --hard'), JSON.stringify(recs('eval -- git reset --hard')));
  const q = ["eval '--' git reset --hard", 'eval "--" git reset --hard', 'eval \\-- git reset --hard', "builtin eval -- git reset --hard", "command eval -- 'git reset --hard'"];
  // A top-level `$E` head is read under judgeHead alone (the git guard's --scoped), with or without the --.
  const eh = "E=eval; $E -- 'git reset --hard'";
  ok('ED3 FIX a quoted or escaped --, and eval behind builtin / command / a $NAME head', q.every((c) => has(c, R, ['eval'])) && recs(eh, OPTS[2]).includes(JSON.stringify([R, ['$E', 'eval']])),
    JSON.stringify(q.map((c) => recs(c)).concat([recs(eh, OPTS[2])])));
  ok('ED4 FIX a second -- is code: bash runs a command named -- (base kept both)', has('eval -- -- git reset --hard', ['--', ...R], ['eval']) && !has('eval -- -- git reset --hard', R, ['eval']), JSON.stringify(recs('eval -- -- git reset --hard')));
  ok("ED5 PIN a -- inside one operand is code: eval '-- git reset --hard' runs --", has("eval '-- git reset --hard'", ['--', ...R], ['eval']) && !has("eval '-- git reset --hard'", R, ['eval']), JSON.stringify(recs("eval '-- git reset --hard'")));
  ok('ED6 PIN (stated residual) a -- only an expansion makes is still read as code', has("D=--; eval $D 'git reset --hard'", ['--', ...R], ['eval', '$D']), JSON.stringify(recs("D=--; eval $D 'git reset --hard'")));
  // Item 11 (the 16-value cap) re-runs ED7 with 17 values.
  const s1 = `S='git reset --hard'; eval -- "$S"`, s0 = `S='git reset --hard'; eval "$S"`;
  const body = (c, o) => JSON.stringify(recs(c, o).filter((r) => !r.startsWith('[["eval"')));
  ok('ED7 FIX eval -- "$S" reads its value as eval "$S" does', OPTS.every((o) => body(s1, o) === body(s0, o)) && recs(s1, FT).some((r) => r.startsWith('[["git","reset","--hard"]')),
    JSON.stringify([recs(s1, FT), recs(s0, FT)]));
  ok('ED8 PIN (stated residual) trap is not read past its --: the action runs later, and reading it here would read its cd as run in line', !recs("trap -- 'git reset --hard' EXIT").length && has("trap 'git reset --hard' EXIT", R, ['trap']),
    JSON.stringify(recs("trap -- 'git reset --hard' EXIT")));
  const none = ['trap -- - EXIT', 'trap -- EXIT', 'trap -p EXIT', 'trap -l', "trap -x 'git reset --hard' EXIT", "eval -x 'git reset --hard'"];
  ok('ED9 PIN trap -- - / trap -- SIG / trap -p / trap -l / trap -x read no action; eval -x reads -x as code, never git', none.slice(0, 5).every((c) => !recs(c).length) && !has(none[5], R, ['eval']), JSON.stringify(none.map((c) => recs(c))));
  const pick = (c, o) => JSON.stringify(sc.extractCommands(c, o).commands.filter((x) => x.words[0] === 'git' || x.words[0] === 'cd').map((x) => [x.words, x.via]));
  const pairs = [["bash -c -- 'git reset --hard'", "bash -c 'git reset --hard'"], ["sh -c -- 'git reset --hard'", "sh -c 'git reset --hard'"],
    ['command -- git reset --hard', 'command git reset --hard'], ['exec -- git reset --hard', 'exec git reset --hard'],
    ['builtin -- cd /x; git status', 'builtin cd /x; git status'], ["source -- /dev/stdin <<< 'git reset --hard'", "source /dev/stdin <<< 'git reset --hard'"],
    [". -- /dev/stdin <<< 'git reset --hard'", ". /dev/stdin <<< 'git reset --hard'"]];
  ok('ED10 PIN bash -c --, sh -c --, command --, exec --, builtin --, source -- and . -- read as without the --', pairs.every(([a, b]) => OPTS.every((o) => pick(a, o) === pick(b, o) && pick(b, o) !== '[]')),
    JSON.stringify(pairs.map(([a, b]) => [pick(a, FT), pick(b, FT)])));
}

// ENV - (2026-11-25, brief 2026-11-24-scope-guard-top-level-walk-misses-a-recursive-rm-behind-most-wrappers, AC-2):
// GNU env reads a lone `-` before its NAME=v operands, or right after `--`, as -i; after a NAME=v it is the command.
{
  const OPTS = [{}, { fillTopLevel: true }, { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true, provenance: true }];
  const top = (c, o) => JSON.stringify(sc.extractCommands(c, o).commands.map((x) => x.words));
  const R = JSON.stringify([['git', 'reset', '--hard']]);
  const fix = ['env - git reset --hard', 'env -u A - git reset --hard', 'env -- - git reset --hard', 'env -i - git reset --hard', 'env - X=1 git reset --hard'];
  ok('WW1 FIX env - (and -u A -, -- -, -i -, - X=1) reads the command after it, as GNU env runs it', fix.every((c) => OPTS.every((o) => top(c, o) === R)),
    JSON.stringify(fix.map((c) => top(c, {}))));
  ok('WW2 PIN env X=1 - git reset --hard runs a command named - (GNU env), as before', OPTS.every((o) => top('env X=1 - git reset --hard', o) === JSON.stringify([['-', 'git', 'reset', '--hard']])),
    top('env X=1 - git reset --hard', {}));
  ok('WW3 PIN GNU env reads no option after a lone -: env - -u X / env - -- run a program named -u / --',
    OPTS.every((o) => top('env - -u X git reset --hard', o) === JSON.stringify([['-u', 'X', 'git', 'reset', '--hard']]) && top('env - -- git reset --hard', o) === JSON.stringify([['--', 'git', 'reset', '--hard']])),
    JSON.stringify([top('env - -u X git reset --hard', {}), top('env - -- git reset --hard', {})]));
  // Audit D8: bash runs no cd behind `env -` (env cannot exec the builtin). The -i reading, which moves the directory,
  // is kept in a scope of its own, joined after the reading before 2026-11-25 (a command named -), which runs in place.
  const cdw = ['env - cd /tmp', 'env - sudo cd /tmp', 'env -u X - pushd /tmp', 'env -- - cd /tmp', 'env - timeout 5 popd',
    "env - eval 'cd /tmp'", "env - trap 'cd /tmp' EXIT"];
  const both = (c, o) => {
    const r = sc.extractCommands(c, o);
    const recs = r.commands;
    return recs.some((x) => x.words[0] === '-') && recs.some((x) => ['cd', 'pushd', 'popd'].includes(x.words[0])) && (r.joins || []).length > 0;
  };
  ok('WW4 RESTORE env - before a directory-moving reading records both readings and joins the -i one after',
    cdw.every((c) => OPTS.every((o) => both(c, o))), JSON.stringify(cdw.map((c) => { const r = sc.extractCommands(c, {}); return [r.commands.map((x) => x.words), (r.joins || []).length]; })));
  ok('WW5 PIN env - before any other command still reads the command after it', OPTS.every((o) => top('env - rm -rf src', o) === JSON.stringify([['rm', '-rf', 'src']])),
    top('env - rm -rf src', {}));
}

// PATHNAME EXPANSION OF A COMMAND NAME (brief 2026-11-04-extractor-pathname-expansion-of-a-command-name-not-modelled,
// AC-1): bash globs an unquoted command-name word before it runs it, so `/usr/bin/g[i]t` runs /usr/bin/git. Under the
// git guard's options some record (an alternative form included) must read the head as git; a quoted or escaped
// pattern bash keeps literal must not.
{
  const SC = { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true, provenance: true };
  const gitHead = (s) => sc.extractCommands(s, SC).commands.some((c) => /(^|\/)git$/.test(c.words[0] || '') && c.words[1] === 'reset' && c.words[2] === '--hard');
  for (const [id, s] of [['PG1', '/usr/bin/g[i]t reset --hard'], ['PG2', '/usr/bin/gi[t] reset --hard'], ['PG3', "bash -c '/usr/bin/g[i]t reset --hard'"]]) {
    ok(`${id} FIX ${s}: a record reads the head as git`, gitHead(s), JSON.stringify(sc.extractCommands(s, SC).commands));
  }
  for (const [id, s] of [['PG4', '"/usr/bin/g[i]t" reset --hard'], ['PG5', '/usr/bin/g\\[i]t reset --hard'], ['PG6', "'/usr/bin/g[i]t' reset --hard"]]) {
    ok(`${id} PIN ${s}: bash keeps the pattern literal, so no record reads it as git`, !gitHead(s), JSON.stringify(sc.extractCommands(s, SC).commands));
  }
  // AC-2 (operator ruling 2026-11-24, B): an argument bash may glob is unknown in every option set, a quoted or
  // escaped one stays a known word; so is a word an unquoted reference fills with a pattern.
  const unk = (s, o, i, head = 'git') => { const c = sc.extractCommands(s, o).commands.find((x) => x.words[0] === head && !x.via.includes('glob')); return !!c && (c.unknown || []).includes(i); };
  ok('PG7 FIX git reset --har[d]: the pattern is unknown (scoped and default)', unk('git reset --har[d]', SC, 2) && unk('git reset --har[d]', {}, 2));
  ok('PG8 PIN a quoted or escaped pattern is a known word', ['git reset "--har[d]"', "git reset '--har[d]'", 'git reset --har\\[d]', 'git reset --har\\?'].every((s) => !unk(s, SC, 2) && !unk(s, {}, 2)));
  ok('PG9 FIX an unquoted reference filled with a pattern is unknown; a quoted one is the known --har?',
    unk('X=--har?; git reset $X', SC, 2) && !unk('X=--har?; git reset "$X"', SC, 2) && sc.extractCommands('X=--har?; git reset "$X"', SC).commands[0].words[2] === '--har?');
  ok('PG10 PIN `[ … ]` and a lone `[` are no pattern; `$?` / `$*` carry no glob flag (K15)', !unk('[ -f x ]', SC, 0, '[') && !unk('echo a[ b]', SC, 1, 'echo') && !unk('echo a[ b]', SC, 2, 'echo') &&
    require(path.join(LIB, 'shell-tokenize.js')).tokenize('echo $? $* ${a[0]}').tokens.every((t) => !t.globBare), JSON.stringify(sc.extractCommands('[ -f x ]; echo a[ b]', SC).commands));
  ok('PG11 FIX a head value bash globs is read as git', gitHead('G=/usr/bin/g[i]t; $G reset --hard'), JSON.stringify(sc.extractCommands('G=/usr/bin/g[i]t; $G reset --hard', SC).commands));
  ok('PG12 FIX a pattern matching more than 16 names is an unknown head and no reading', (() => { const r = sc.extractCommands('/usr/bin/* reset --hard', SC).commands; return r.length === 1 && (r[0].unknown || []).includes(0); })());
  ok('PG13 FIX a wrapper named by a pattern unwraps: /usr/bin/e[n]v bash -c ...', sc.extractCommands("/usr/bin/e[n]v bash -c 'git reset --hard'", SC).commands.some((c) => c.words.join(' ') === 'git reset --hard'));
  ok('PG14 PIN the readings only add records: the head as written stays, known (every judged name it matches is read), and no reading is `alt`', (() => {
    const r = sc.extractCommands('/usr/bin/g[i]t reset --hard', SC).commands;
    return r.some((c) => c.words[0] === '/usr/bin/g[i]t' && !(c.unknown || []).includes(0)) && r.every((c) => !c.alt);
  })(), JSON.stringify(sc.extractCommands('/usr/bin/g[i]t reset --hard', SC).commands));
  // A pattern that matches no judged name is no command any consumer judges: a producer's raw reading
  // (`x67it%.*sreset`, battery check 1 of 2026-11-24) is not made opaque by it.
  ok('PG16 PIN a command-name pattern matching no judged name stays a known head, in a body too (no opaque)', (() => {
    const r = sc.extractCommands("bash -c 'x67it%.*sreset --hard'");
    return !r.opaque.length && r.commands.some((c) => c.words[0] === 'x67it%.*sreset' && !(c.unknown || []).includes(0));
  })(), JSON.stringify(sc.extractCommands("bash -c 'x67it%.*sreset --hard'")));
  // A pattern's references are still filled in (the key-read guard reads `d=<dir>; cat $d/*` by them), and a loop over
  // a pattern gives the variable the pattern plus an unknown form (check 4 of 2026-11-24 found the loop shape).
  ok('PG17 FIX a pattern word keeps its filled text beside its unknown index', (() => { const c = sc.extractCommands('d=/s; cat $d/*', SC).commands[0]; return c.words[1] === '/s/*' && (c.unknown || []).includes(1); })(), JSON.stringify(sc.extractCommands('d=/s; cat $d/*', SC).commands));
  ok('PG18 FIX a loop over a pattern: the variable is the pattern and also unknown', (() => {
    const r = sc.extractCommands('for f in /s/*; do cat "$f"; done; for x in --har?; do git reset $x; done', SC).commands;
    return r.some((c) => c.words.join(' ') === 'cat /s/*') && r.some((c) => c.words[0] === 'cat' && (c.unknown || []).includes(1)) &&
      r.filter((c) => c.words[0] === 'git').every((c) => (c.unknown || []).includes(2));
  })(), JSON.stringify(sc.extractCommands('for f in /s/*; do cat "$f"; done; for x in --har?; do git reset $x; done', SC).commands));
  // G2 (operator answer 2026-11-24): `--scoped` marks a word unknown ONLY because bash may glob it as `,g<i>`, for the
  // goodnight scope guard's own glob reading; a substitution beside the pattern is not marked.
  const gm = (s) => (sc.cliScoped(s).match(/,g\d+/g) || []).join('');
  ok('PG19 FIX ,g<i> marks a pattern word, a filled pattern and a loop variable over one; never a substitution beside it',
    gm('rm -rf src/*') === ',g2' && gm('d=/s; rm $d/*') === ',g1' && gm('for f in /s/*; do rm "$f"; done') === ',g1' && gm('rm $(x)/*') === '' && gm('rm "$d"') === '',
    JSON.stringify(['rm -rf src/*', 'd=/s; rm $d/*', 'for f in /s/*; do rm "$f"; done', 'rm $(x)/*'].map((s) => sc.cliScoped(s).replace(/\0/g, '|'))));
  ok('PG20 FIX a quoted use of a loop variable over a pattern is unknown (bash passes a file it matches)', (() => {
    const c = sc.extractCommands('for x in --har?; do git reset "$x"; done', SC).commands.find((y) => y.words[0] === 'git');
    return !!c && (c.unknown || []).includes(2);
  })());
  // MIXED QUOTING (close-review round 3, 2026-11-24): a pattern word with a quoted `*`, `?`, `[` or `]` is unknown with
  // no `,g` reading (bash matches those characters literally, which the text cannot mark); a fully quoted one is the
  // literal word. Ground truth: reports/2026-11-24-extractor-pathname-expansion-evidence/gt-mixed.out.
  const mq = (s) => { const f = sc.cliScoped(s).split('\0'); const i = f.lastIndexOf('rm'); return f[i - 1].replace(/,%[^,#]*/, ''); };
  ok('PG21 FIX a partly quoted pattern word is unknown without ,g; fully quoted is known; quoted non-pattern text keeps ,g',
    mq("rm item'*'?") === '0@1' && mq('rm item\\*?') === '0@1' && mq("rm 'item*?'") === '0' && mq('rm "item"*?').startsWith('0@1,g1')
      && mq("rm g[a]'t'").startsWith('0@1,g1'),
    JSON.stringify(["rm item'*'?", 'rm item\\*?', "rm 'item*?'", 'rm "item"*?', "rm g[a]'t'"].map(mq)));
  // "$d"/* re-pinned 2026-11-27 (close review round 6, operator-ruled trade): a quoted fill into a pattern word is now
  // unknown without ,g whatever its value, so this word lost its ,g1 (PG29).
  ok('PG22 PIN a pattern value beside quoting is unknown without ,g ("item"$X); inside one quoted part it is literal',
    mq("X='*'; rm \"item\"$X") === '0@1' && mq("X='*'; rm \"item$X\"") === '0' && mq('d=/s; rm "$d"/*') === '0@1',
    JSON.stringify(["X='*'; rm \"item\"$X", "X='*'; rm \"item$X\"", 'd=/s; rm "$d"/*'].map(mq)));
  ok('PG23 FIX the tokenizer flags a quoted or escaped pattern character (K16 globQuoted), never an unquoted one', (() => {
    const t = (s) => require(path.join(LIB, 'shell-tokenize.js')).tokenize(s).tokens.filter((x) => x.kind === 'word').map((x) => !!x.globQuoted);
    return JSON.stringify(t("a'*'? b\\[ \"c?\" $'d*' e*")) === JSON.stringify([true, true, true, true, false]);
  })());
  ok('PG24 FIX a quoted -, !, ^ or \\ inside a bracket makes the word unknown without ,g (close-review round 4)',
    ["rm item[a'-'z]", "rm item['!'a]m", "rm item[a'^'b]", "rm item[a'\\']m", 'rm item[a"-"z]', 'rm item[a\\-z]'].every((c) => mq(c) === '0@1')
      && mq("rm 'item[a-z]'") === '0' && mq('rm item[a-z]').startsWith('0@1,g1') && mq("rm 'my-dir'/*").startsWith('0@1,g1'),
    JSON.stringify(["rm item[a'-'z]", "rm item['!'a]m", "rm item[a'^'b]", "rm item[a'\\']m", "rm 'my-dir'/*"].map(mq)));
  ok('PG25 FIX K16 flags a quoted -, ! or ^ only after a [ in the word, and a quoted backslash anywhere', (() => {
    const t = (s) => require(path.join(LIB, 'shell-tokenize.js')).tokenize(s).tokens.filter((x) => x.kind === 'word').map((x) => !!x.globQuoted);
    return JSON.stringify(t("a'-'b [a'-'b x'!' [x'^' a'\\'")) === JSON.stringify([false, true, false, true, true]);
  })());
  ok('PG15 PIN a glob only in the directory part adds no reading', sc.extractCommands('/usr/b?n/git reset --hard', SC).commands.every((c) => !c.via.includes('glob')));
  // MIXED-QUOTING PATTERN (2026-11-26, the key-read guard's K31): an unquoted reference filling a pattern beside quoted
  // text is listed in `globsMixed` (the key-read guard's FILLED VALUES options), read from the word's witness: a
  // wholly quoted word and a quoted reference holding the pattern are not, nor a `globs` word; `--scoped` is unchanged.
  const FO = { fillTopLevel: true, altValues: true, srcWords: true, readTargets: true };
  const gmx = (s, head = 'rm') => { const c = sc.extractCommands(s, FO).commands.find((x) => x.words[0] === head); return c ? JSON.stringify([c.globs || [], c.globsMixed || []]) : 'none'; };
  ok('PG26 FIX globsMixed lists "item"$X and ./""$X holding a pattern; never "item$X", "$X"$Y with the pattern in X, item$X (globs) or a quoted program',
    gmx("X='*'; rm \"item\"$X") === '[[],[1]]' && gmx("X='*'; rm ./\"\"$X") === '[[],[1]]' && gmx("X='*'; rm \"item$X\"") === '[[],[]]'
      && gmx("X='*'; Y=a; rm \"$X\"$Y") === '[[],[]]' && gmx("X='*'; rm item$X") === '[[1],[]]' && gmx("X=a; rm \"item\"$X") === '[[],[]]'
      && gmx('for f in */x.md; do sed -i "s/$f [^|]*/y/" t.md; done', 'sed') === '[[],[]]' && mq("X='*'; rm \"item\"$X") === '0@1',
    JSON.stringify(["X='*'; rm \"item\"$X", "X='*'; rm ./\"\"$X", "X='*'; rm \"item$X\"", "X='*'; Y=a; rm \"$X\"$Y", "X='*'; rm item$X", 'X=a; rm "item"$X'].map((s) => gmx(s))));
  // QUOTED FILL AND ASSEMBLED PATTERN (close-review round 6, 2026-11-27): bash matches a quoted reference's value
  // literally, so `X=-; rm item[a"${X}"z]` is the set {a,-,z} — unknown without ,g, never the range a..z (beside only
  // item- goodnight let it through while bash removed item-); a bracket no single unquoted value completes is still a
  // pattern (,g). Ground truth: reports/2026-11-24-close-review-2026-11-04-extractor-pathname-expansion-of-a-command-
  // name-not-modelled-evidence/item-dash-probe.txt. Control: cases 1-3 and 5-9 fail on 9b438135's lib (measured 2026-11-27).
  const pg29 = [
    ['X=-; rm item[a"${X}"z]', '0@1', '[[],[1]]'], ['X=-; rm item[a"$X"z]', '0@1', '[[],[1]]'],
    ['X=-; rm item[a"${X:-q}"z]', '0@1', '[[],[1]]'], ["X='['; rm item\"$X\"a]", '0', '[[],[]]'],
    ['d=/s; rm "$d"/*', '0@1', '[[],[1]]'], ["X='item[a'; Y=-; Z='z]'; rm $X$Y$Z", '0@1,g1', '[[1],[]]'],
    ["X='item[a'; rm $X]", '0@1,g1', '[[1],[]]'], ['X=x; rm item\\[$X]', '0@1', '[[],[]]'],
    ["X='keep item[a'; Z='z]'; rm $X-$Z", '0@1,2,g1,g2', '[[1,2],[]]'], ["X='i*[a'; Y=-; rm $X\"$Y\"z]", '0@1', '[[],[1]]'],
    ['rm item[a-z]', '0@1,g1', '[[1],[]]'],
  ];
  ok('PG29 FIX a quoted fill into a pattern word is unknown without ,g; a bracket assembled from unquoted fills is a pattern (marks and globs/globsMixed: a quoted fill stays in globsMixed for the key-read guard)',
    pg29.every(([c, m, g]) => mq(c) === m && gmx(c) === g),
    JSON.stringify(pg29.filter(([c, m, g]) => mq(c) !== m || gmx(c) !== g).map(([c]) => [c, mq(c), gmx(c)])));
  // FIELD SPLITTING AT FILL BREAKS (close-review rounds 7 and 8, 2026-11-27/28; operator ruling: branch (b)): bash splits an
  // unquoted word only at IFS whitespace a fill brought in, so an escaped space or tab stays inside its field
  // (`P=leaf; rm draft\ $P*` is the one pattern `draft leaf*`; beside only `draft leaf1` outside the worktree goodnight
  // had let it through while bash removed it), and a value's space still splits (`P='a b'; rm x\ $P` is `x a`, `b`).
  // Ground truth: reports/2026-11-24-extractor-pathname-expansion-evidence/gt-escws.out. Control: cases 1-5 and 11-12
  // fail on 0307fedb's lib; cases 6-10 read the same there (measured 2026-11-28).
  const wds = (s) => { const c = sc.extractCommands(s, FO).commands.find((x) => x.words[0] === 'rm'); return c ? JSON.stringify(c.words.slice(1)) : 'none'; };
  const pg30 = [
    ['P=leaf; rm draft\\ $P*', '0@1,g1', '[[1],[]]', '["draft leaf*"]'], ['P=leaf; rm draft\\ $P', '0', '[[],[]]', '["draft leaf"]'],
    ['P=leaf; rm draft\\\t$P*', '0@1,g1', '[[1],[]]', '["draft\\tleaf*"]'], ['P=leaf; rm $P\\ x*', '0@1,g1', '[[1],[]]', '["leaf x*"]'],
    ['rm $HOME/My\\ Docs/x', '0', '[[],[]]', '["$HOME/My Docs/x"]'], ['P=leaf; rm "draft "$P*', '0@1', '[[],[]]', '["draft leaf*"]'],
    ['P=leaf; rm $P*', '0@1,g1', '[[1],[]]', '["leaf*"]'], ['rm draft\\ leaf*', '0@1,g1', '[[1],[]]', '["draft leaf*"]'],
    ['P=leaf; rm draft\\ "$P"*', '0@1', '[[],[1]]', '["draft leaf*"]'], ["P=leaf; rm 'draft '$P*", '0@1', '[[],[]]', '["draft $P*"]'],
    ["P='a b'; rm x\\ $P", '0', '[[],[]]', '["x a","b"]'], ["P=' a'; rm x\\ $P", '0', '[[],[]]', '["x ","a"]'],
  ];
  ok('PG30 FIX a bare word splits only at IFS whitespace a fill brought in: an escaped space or tab stays in its field (exact pattern, ,g), a value\'s space still splits; quoted and fill-free words read as before',
    pg30.every(([c, m, g, w]) => mq(c) === m && gmx(c) === g && wds(c) === w),
    JSON.stringify(pg30.filter(([c, m, g, w]) => mq(c) !== m || gmx(c) !== g || wds(c) !== w).map(([c]) => [c, mq(c), gmx(c), wds(c)])));
  // FIELD SPLITTING ON BASH'S DEFAULT IFS (close-review round 7, 2026-11-27, the closer's sibling finding): bash splits
  // an unquoted fill on space, tab and newline only; the split used JavaScript's `\s`, which also broke a no-break
  // space, a vertical tab, a form feed or a carriage return, so `P=$'draft\vleaf'; rm $P*` (bash: one pattern) read as
  // `draft` and `leaf*` and goodnight let the removal through. Ground truth: reports/2026-11-24-extractor-pathname-
  // expansion-evidence/gt-escws.out. Control: cases 1-5 fail on 0307fedb's lib; cases 6-8 read the same there.
  const nwr = (s) => { const c = sc.extractCommands(s, FO).commands.find((x) => x.words[0] === 'rm'); return c ? c.words.length : -1; };
  const pg31 = [
    ['P=leaf; rm draft $P*', '0@1,g1', 2], ["P='draft leaf'; rm $P*", '0@1,g1', 2], ["P=$'draft\\vleaf'; rm $P*", '0@1,g1', 2],
    ["P=$'a\\rb'; rm $P", '0', 2], ["P=$'a\\fb'; rm $P", '0', 2],
    ['P="a b"; rm $P*', '0@1,2,g1,g2', 3], ["P=$'a\\tb'; rm $P", '0', 3], ["P=$'a\\nb'; rm $P", '0', 3],
  ];
  ok('PG31 FIX an unquoted fill splits on space, tab and newline only (bash\'s default IFS): a no-break space, vertical tab, form feed or carriage return stays inside the field',
    pg31.every(([c, m, n]) => mq(c) === m && nwr(c) === n),
    JSON.stringify(pg31.filter(([c, m, n]) => mq(c) !== m || nwr(c) !== n).map(([c]) => [c, mq(c), nwr(c)])));
  // UNFILLED HEAD PATTERN (2026-11-27, the key-read guard's K36): a pattern word unknown only by references left as
  // written is listed in `globsHead` with each reference's place and whether its `$` is unquoted; a wholly quoted word,
  // a non-pattern value and a value holding whitespace are not; `--scoped` is unchanged. (A substitution beside it:
  // PG28.)
  const ghx = (s) => { const c = sc.extractCommands(s, FO).commands.find((x) => x.words[0] === 'rm'); return c ? JSON.stringify([c.words[1], c.globsHead || []]) : 'none'; };
  const ghCases = ["X='*'; rm $PWD/$X", "X='*'; rm \"$PWD/\"$X", "X='*'; rm $X/${U}", "X='*'; rm \"$PWD/$X\"", 'X=a; rm $PWD/$X', "X='*'; rm $(pwd)/$X", "X='a *'; rm $PWD/$X"];
  ok('PG27 FIX globsHead lists $PWD/$X and "$PWD/"$X holding a pattern (with the reference place and bareness); never "$PWD/$X", a plain value or a split value',
    ghx(ghCases[0]) === '["$PWD/*",[{"i":1,"refs":[[0,4,1]]}]]' && ghx(ghCases[1]) === '["$PWD/*",[{"i":1,"refs":[[0,4,0]]}]]'
      && ghx(ghCases[2]) === '["*/${U}",[{"i":1,"refs":[[2,6,1]]}]]' && ghx(ghCases[3]) === '["$PWD/*",[]]' && ghx(ghCases[4]) === '["$PWD/a",[]]'
      && !ghx(ghCases[6]).includes('"refs"')
      && mq("X='*'; rm $PWD/$X") === '0@1',
    JSON.stringify(ghCases.map(ghx)));
  // SUBSTITUTION HEAD (2026-11-27, the key-read guard's K38): a substitution beside the pattern is carried in `globsHead`
  // as a zero-width [at, at, bare, text] entry, in order beside the references; never one inside a `${…}`, a process
  // substitution, a wholly quoted word or a split value; `--scoped` is unchanged.
  const sbCases = ["X='*'; rm $(pwd)/$X", "X='*'; rm \"$(pwd)/\"$X", "X='*'; rm `pwd`/$X", "X='*'; rm $(a)/$U/$X$(b)",
    "X='*'; rm ${U:-$(pwd)}/$X", "X='*'; rm <(a)/$X", "X='*'; rm \"$(pwd)/$X\"", "X='a *'; rm $(pwd)/$X"];
  ok('PG28 FIX globsHead carries $(pwd)/$X, "$(pwd)/"$X and `pwd`/$X as zero-width entries with the text run; never under ${…}, beside <(…), wholly quoted or split',
    ghx(sbCases[0]) === '["/*",[{"i":1,"refs":[[0,0,1,"pwd"]]}]]' && ghx(sbCases[1]) === '["/*",[{"i":1,"refs":[[0,0,0,"pwd"]]}]]'
      && ghx(sbCases[2]) === '["/*",[{"i":1,"refs":[[0,0,1,"pwd"]]}]]' && ghx(sbCases[3]) === '["/$U/*",[{"i":1,"refs":[[0,0,1,"a"],[1,3,1],[5,5,1,"b"]]}]]'
      && !ghx(sbCases[4]).includes('"refs"') && !ghx(sbCases[5]).includes('"refs"') && !ghx(sbCases[6]).includes('"refs"') && !ghx(sbCases[7]).includes('"refs"')
      && mq("X='*'; rm $(pwd)/$X") === mq("X='*'; rm $PWD/$X"),
    JSON.stringify(sbCases.map(ghx)));
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
