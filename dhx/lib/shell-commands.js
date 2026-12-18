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
//     Since 2026-11-29 its paired fallback also requires this file in process and reads
//     `extractCommands(str, { fillTopLevel: true })` (FILLED_NODE in that hook): it trusts the
//     `subst` and `unknown` marks of the filled records, and counts `pasted` / `unescaped` /
//     `split` records as not fully known (scripts/extractor-stream-split.js replays that stream).
//
// extractCommands(str, opts?) → { commands: [{ words, via, scope, alt?, unresolvedAt?, subst?, unknown?, revParse?, out?, dups?, src? }], joins, cdpath, opaque, markers, redirects, reads? }
// `subst`: the indices of the words that held a `$( )`, backtick or `<( )` substitution in an
// unquoted or double-quoted part (a single-quoted part never holds one; the word's first quote
// style is irrelevant, so `'--'$(printf force)` is marked); the word's text keeps only the
// literal parts around it (`$(pwd)/x` reads `/x`), so a consumer that judges a word's value must
// treat these as unknown. Absent when none does.
// `unknown` (2026-10-09): the sorted indices of every word whose value is not knowable at hook
// time — every `subst` index; in a body form, every word expandWord reports unknown (the first of
// them is `unresolvedAt`); at top level, where nothing is filled in (without fillTopLevel), every
// word holding an expanding `$`; with fillTopLevel, top-level words are judged as body words are.
// At every level, a brace word whose expansion is not knowable (BRACE EXPANSION, 2026-11-04) is
// unknown; in a body form or under fillTopLevel, one where only whether brace expansion is on is in
// doubt also yields the words it expands to as an alternative form (`alt`). At every level, a word bash may
// glob (PATHNAME EXPANSION, 2026-11-24) is unknown, and a command name it may glob is also read as each name a
// consumer judges that it matches (via `glob`).
// A consumer that judges a word's value (a flag test, a path test) treats these as completed at
// run time. Absent when empty.
// EXTRACTOR OPTIONS (2026-10-10), all off by default; only the CLI under `--scoped` (the git
// guard) sets them, so deny-rules.js, the scope guard, gh-issue-write, the shell oracle and the
// inner `extractCommands(sub)` of a file-read check see exactly what they saw before.
//   oneReading  (dhx-blocked-fetch-gate.js and fileReadOnlyOne's inner extraction, off for every guard) no chdir
//             wrapper's second reading (CHDIR WRAPPERS, at chdirReading): the gate asks which one host a call fetches
//             and reads each record as a call and a stopped extraction as no evidence, so a reading that adds
//             records or spends its pool would turn its block into silence; a file-read check asks only what the
//             substitution reads, and an inner reading would spend the outer extraction's pool.
//   revParse  a word holding exactly one `git [path globals] rev-parse <path flag>`
//             substitution plus literal text (the git guard reads it on cd / pushd targets) gets
//             a descriptor in `revParse: [{ i, argv, pre, suf, dq }]` (`i` = its index in the
//             EMITTED words), read from the tokenizer's K6 `subPos` splice position, so a suffix
//             (`"$(…)"/sub`) is told from a prefix (`/x"$(…)"`). Grammar and the `-c` exclusion:
//             revParseDescriptor below. The git guard runs that rev-parse (operator ruling R1(i)).
//   provenance  (the deny check and `--scoped`, off for every other consumer, whose records do not change) what the
//             tokenizer's K12 `frags` say about a word's quoting, each fact agreed by a second reading of the word's
//             source (WORD WITNESS, at wordWitness), narrows three readings: an escaped `\$S` beside a live `$X` in one
//             body operand, in the exact shapes `bodyProv` names (no code reading of that head, no paste of that reference), a quoted empty
//             fragment on a body's head (`emptyForm`: bash keeps an empty command word), a quoted brace word bash leaves
//             as written (`braceAsWritten`), each only in the exact shapes those name, because three review rounds found every
//             general form of them wrong. Rulings: the 2026-11-05 provenance section of docs/decisions.md.
//   wrapperForms  (deny-rules.js alone; 2026-12-18) the result carries `wrapped: [{ words, at, via }]`: for each
//             command written behind wrappers stripPrefixes removes, its words as written and the index each wrapper
//             starts at, so a deny rule naming the wrapper itself (`Bash(sudo *)`) can be matched. Records unchanged.
//   fillTopLevel  top-level commands are filled exactly as body commands are (ARGUMENT slots
//             below: argForms / expandWord, alternative forms as `alt`), so `F=--force; git push
//             origin main $F` reads `--force` (operator ruling R2). argForms never fills the
//             head word (a `$NAME` head is judgeHead's, below); positionals stay unknown (no
//             `bash -c` argument list at top level); a filled word still unknown keeps its index.
//   homeKnown a word-LEADING `$HOME` / `${HOME}` with no operator that this string never
//             assigns is left as written and is not unknown by itself, in top-level and body
//             words alike; the rest of the word is still judged, and a non-leading `-$HOME`
//             stays unknown. The git guard expands it (_expand_home).
//   pathHints (2026-10-20) a word completed at run time whose directory the git guard can still
//             work out gets a descriptor in `hints: [{ i, env?, mk?, text, u? }]` (`i` = its index
//             in the EMITTED words): a leading `$CLAUDE_JOB_DIR` / `$TMPDIR` (env) that the string
//             never names otherwise, a leading `$(mktemp …)` (mk, GNU's directory walk below), or a
//             variable whose one dominating same-string assignment is such a value or a literal
//             chain (`S=/a; X=$S/x`), valued as of that assignment. `text` is the literal rest,
//             `u` marks an unquoted expansion; on a word, `sfx` is its literal rest after the
//             reference (bash never splits it) and, when the string assigns IFS, `ifs` lists every
//             literal IFS value, or is null when one is computed (hintIfs). An unquoted value holding a
//             glob character gets no descriptor; one holding whitespace does (the push arm splits it).
//             Only the git guard reads them — its core.hooksPath rule and its push arm (PATH HINTS,
//             PUSH HINTS): the word stays unknown.
//   flowJoins (2026-11-11) MAY-NOT-RUN REGIONS (at flowTracker): each stretch of commands bash may skip (an
//             `&&` / `||` operand, an if / loop body, a case arm, a function body) is walked in a child scope
//             whose id ends in an `r` step and joined back (DIRECTORY JOINS), so the git guard keeps the
//             directory a skipped cd leaves; a stretch that never moves a directory leaves the output exactly as
//             with the option off. Only the `--scoped` CLI sets it; the deny check, the scope guard and the
//             worktree analyser keep reading such a cd as run (filed for them).
//   altValues (2026-11-24) the alternate operators are filled as the defaults are: `${N+w}` gives w when N is
//             set, `${N:+w}` when N is set and non-empty, else ''; a name the string never assigns gives both
//             (it may come from the environment either way), a known value picks one. Off, such a reference
//             stays unknown, as before. Only the key-read guard sets it (its FILLED VALUES pass).
//   srcWords  (2026-11-24) a command record whose words were filled in (`via` ends 'expanded') also carries
//             `src`: the same command's words as written, so a consumer can tell what the values added.
//             Only the key-read guard sets it.
//   readTargets (2026-11-24) the result carries `reads`: one record { op, scope, src, vals } per input redirect
//             (`<`, `0<`, a redirect with no command such as `$(< $f)`, here-strings, `<>` and process
//             substitution excluded) whose target a reference fills in, `vals` every one-word value (a value
//             that splits is an ambiguous redirect bash never opens). Only the key-read guard sets it.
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
//             reset --hard`, via `$G`). Values naming DIFFERENT commands (`G=echo` or `G=git`)
//             are each walked as a reading (alternatives) and the head is then declined in place
//             as before (listed unknown, writes scanned), so the readings only add commands
//             (brief 4, 2026-11-04). Under an IFS assignment (2026-11-11, LITERAL IFS) a head naming one
//             command takes that path too: one reading per value and per IFS it may be split with
//             (bash's default, every literal value, a non-ASCII one also as its bytes), then the same
//             decline (`IFS=' '; G=echo; $G reset --hard` stays as it was), with the path's own limits
//             (a head with one reading is no nesting level);
//             an IFS that cannot be told declines an unquoted head unread, and the spliced-text
//             readings below are not taken under any IFS assignment. In a body this replaces resolveHead; where the value may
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
//   words   the command's words, dequoted (a `$NAME` a quote ends is written `${NAME}`: QUOTE-ENDED NAMES, at
//           quoteEndedNames), after leading `NAME=` assignments (PATH= included)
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
// `<(echo …)` file: STDIN PRODUCERS, below), and the same script `source` / `.` reads through /dev/stdin, /dev/fd/0 or
// /proc/self/fd/0, or a `source <(…)` file, walked in THIS shell (SOURCED STDIN, below); the command of a wrapper
// naming a directory (env -C, sudo -D, run0 -D, systemd-run --working-directory: a body behind a `cd`, via
// `<head> --chdir`, read once more as the outer shell's words: CHDIR WRAPPERS, at chdirReading); wsl / wsl.exe (`-e`
// words, read the same way, else a shell body; via `wsl` or `wsl -d NAME`)
// and a root shell with no command, which reads that stdin script (sudo -i / -s, doas -s, bare
// pkexec, bare wsl; via `<head> (stdin shell)`); xargs's sub-command; find -exec/-execdir/-ok/-okdir; every `$( )`,
// backtick and `<( )` substitution, including those in redirect targets and unquoted heredocs.
// Data stays data: quoted words, grep patterns, commit messages, non-shell heredoc bodies,
// comments. RESIDUAL (stated): a script from a FILE (`bash x.sh`, `cat x | bash`, `source x`)
// is not read — no text guard can see a file's content (under judgeHead a `source` makes every
// name also unknown: RUNTIME WRITES below). The same residual covers a body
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
// RUNTIME WRITES (operator rulings F1–F5 and open question 1, 2026-10-13): a name some write the
// table above does not record as a literal may reach (`recordWrites`) keeps its literal values AND is
// read as unknown — a head is filled (judgeHead) and also listed unknown (`alt`); a body head's values
// are walked and the body is also opaque (resolveHead); an argument gets its literal forms and then
// ONE more form with that word unknown (argForms; after the cap, so no literal form is ever cut).
// Never for a cd / pushd / popd target: every consumer keeps the directory its literal forms give.
// The writes: read (any spelling; REPLY only with no name; with `-a` only the LAST `-a`, which must be
// a plain identifier), mapfile / readarray (one plain identifier, else MAPFILE), printf -v and wait -p
// (the last one binds), getopts (OPTARG, OPTIND; after `--` too), coproc NAME, unset, let (an element
// target `F[…]` writes F: subscripts are skipped in ONE linear depth scan, never evaluated, so a
// write hidden in a subscript is not seen), `${N:=…}` / `${N=…}` (in a word, a redirect or a
// here-string), declare / typeset / local -n (both names) and -l / -u / -i, an array element
// `N[k]=v` (alone or a declare operand), cd / pushd / popd (PWD, OLDPWD, DIRSTACK), each behind env
// prefixes and command / builtin / `time [-p] [--] [!…]`. An assignment, declare or `for` BEHIND such
// a wrapper is one too (`time export G=x`, `command declare G=x`, `time G=x`, `time for G in …`):
// recordAssignments never reads past a wrapper, so a wrapped literal — an IFS above all — never
// reaches the table. Declare's options end at `--` or its first operand; -p / -f / -F write nothing.
// Nothing is written where bash refuses before assigning: an option LETTER the builtin does not take,
// a value flag with no value, a literal zero `read -t`, printf with no format operand or with any
// invalid literal `-v` name, an invalid first read name (later names stop at the first invalid one),
// a name bash's array-reference check refuses (the `]` matching the first `[` must end it, over a
// nonempty subscript: not `F[]` or `F[0][0]`; `F[A[0]]`, a blank `F[ ]` and a subscript holding an
// expansion, whose brackets bash skips, are names), a getopts name
// that is not a plain identifier, a declare-family option letter bash does not take. Option VALUES
// are never checked (bash's converters are laxer than any check, so a check would turn writes into
// misses). Where the head fill declines a `$NAME` head (an empty or assignment-shaped value, a value
// from a substitution, an IFS that cannot be told, the variant cap), it stays unknown and emits no command
// of its own (under a literal IFS its readings run first and emit theirs: LITERAL IFS), but
// each value's words are still scanned for writes
// (`R=echo; R=read; $R F` writes F). Behind the words written before a head, runsBuiltin applies
// the wrapper rules above: `env $R F` runs no builtin (the value's head is marked `noWrite`),
// `command $R F` does. The decline scan is linear: per value list, head quoting and literal IFS
// (values split on it; more than one IFS value, an appended or an expanded IFS: every name), each value looked at once and a cut-back list cut back in the memo too; one-word
// values are checked per use against the writer names, longer ones counted up to 4 writer forms (past
// that every name is written; never behind a wrapper that runs no builtin, never for source / . / cd
// forms); an eval / trap value runs code: every name; a use already scanned with the same words is skipped.
// A head that
// reads a written name may be any builtin (read, eval): every name — through readsWritten, so an
// operator (`${R#x} F`) and `"${!N}" F` count, and a written IFS only where the head is unquoted
// (`"$R" ok` after `read IFS` names one command). In declare / typeset / local a
// `+X` turns X off; readonly -n is no nameref.
// A word known only at run time after command / builtin (or as its command word after `--`) may be
// eval or any builtin: every name; once such a word was skipped, what would otherwise run nothing
// (an option command does not take, `time`, a NAME=x word: `command "$O" -r F`) is that word's own
// words — every name, and the wrapper probe answers that a builtin may run. Stated over-refusal:
// `command "$O" -v read F` (the word may be printf). An append `NAME+=…` is a write (the table keeps
// only the operand).
// Not writes: `command -v`, `builtin -x` (an error), `time` after command / builtin or after an
// assignment prefix (the binary, which cannot run a builtin). EVERY name: a write whose target is
// expanded (`read $N`, `declare "$N=x"`, a nameref with no or an expanded target), `${!N:=…}`,
// `enable -f`, an opaque eval / trap body, a head reading a written name, and — under judgeHead
// only — `source` / `.`. `$_` (and BASH_REMATCH, where the string holds `=~`) is written where it is
// READ — bash writes it unseen — never put in the written set, so it forces no second walk. An
// indirect `${!N}` is written when any write is recorded, and otherwise unless N has literal values
// that are all plain names neither written nor implicit (`N='_[0]'`, `N=$M` can name anything); N's
// values include the previous walk's whole table (a later or loop-back `N=_`), so a string holding an
// indirect reference is walked once more. Each `${!N}` value list keeps a summary (nameSummary: its
// first value that is not a plain name, its distinct plain names), built once per value and cut back
// with its list, and the written answer is cached until the written set grows: a use costs O(1).
// `=~` and the re-walk triggers are also read from every walked text. A written IFS
// makes every UNQUOTED expansion also unknown. A name assigned from a written one is written too
// (`G=$F`, declare / export / local, a `for` list, a value of `G=( … )`). Flow- and scope-blind like
// the table: a write anywhere, even in a subshell or after the reference, counts (F4):
// extractCommands closes the written set over the walk's assignment flows (reverse edges and a work
// queue, so linear) and, while a written name is referenced (in the string or in any text the walk
// parses: a body's dequoted `$F`), re-walks seeded with it until nothing
// grows — capped at WRITE_PASSES, past which every name is written (fail closed). Marks are never
// rolled back with a reading's assignments (F5).
// A heredoc fed to a shell is walked raw (as before) and, when its tag is unquoted, also as the
// outer shell hands it on (`\$F` becomes $F); both readings count. The tokenizer's `tagEscaped`
// (vendor transform K9) tells a tag escaped by a backslash (`<<\EOF`, `<<E\OF`: bash quotes the
// body) from an unquoted one, so the readings follow two chains through every nesting level, never
// mixed: HEAD's raw chain (a nested unquoted body raw only) and bash's (a nested unquoted body
// unescaped only, an escaped or quoted one raw): walks grow with depth, never depth squared. Bash's
// chain leaves the variable table as HEAD's raw chain leaves it: while it is walked `assign` journals
// each name it touches, and when its outermost walk ends only those names are cut back (linear in its
// own assignments); its marks are kept (F5). So a body line that is an assignment only unescaped
// (`\\IFS=x`) never teaches the fill an IFS or a value, while the values cut (`chainVars`) still
// reach the indirect analysis — `${!N}`'s summaries, the closure, the re-walk's later values — where
// they can only make a `${!N}` written. Records bash's chain adds carry `unescaped` (a second reading
// of text the raw chain read; gh-issue-write leaves them out of its parsed-call count).
// A body that escapes a `$` (`\$F`: the inner shell's own reference) is walked in bash's chain as
// the inner shell's own text — word-split heads, no code readings — and a spliced `$NAME` head there
// whose values are not plain words has them walked as code for their writes only (scanWrites: its
// listings rolled back, its marks kept, before the fill's value cap, IFS and substitution gates, up to
// 4 suffixes and 16 scans per value list in one extraction, then — under judgeHead — every name),
// and the head is declined, left as written; the library default (no judgeHead) takes it as read —
// its commands not listed, the body not opaque — where it walked each value per use before. Every
// name is also written for a `${...}` head there the fill does not read (`${!N}`) and for a value a
// substitution made (code no walk can see, as an opaque eval body is). A record of bash's chain the
// raw chain of the same heredoc already holds (words, flags and `via`) is dropped where neither chain
// changes directory, so a body both readings parse alike is judged once.
// Cost: a `$( )` body's file-only answer is kept per body text for one top-level extraction, so nested
// readers (`eval "$(… eval "$(cat F)" …)"`) are analysed once per level, never once per walk above it.
// WRITTEN words (open question 1, "narrow, no source"): an argument a RECOGNISED write reached — not
// a name only a `source` reached — is listed in `written` when its value can begin a field or follow
// a `:` (writtenLeads), and rides the --scoped `@` list as `~i`; the git guard's push and reset arms
// judge it a possible --force / --hard.
// Residuals (stated): `read HOME` then a bare `cd` (the guard expands HOME itself); a wrapped or
// element assignment is never read as a literal (`time export G=--soft; git reset $G` is refused);
// a written reference after fixed text in a quoted word (`"${G}prefix$F"`) and a literal `'$F'`
// beside a live `$G` (brief 2026-11-05-extractor-false-refusals-quoting-positions-could-clear); a heredoc
// body's raw reading writes the table as HEAD's did (`IFS=x` there leaves a later `$F` unknown, brief
// 2026-10-13-extractor-literal-ifs-makes-arguments-unknown-git-guard-allows). Over-refusals (stated):
// an escaped `\$F` in a walked body is read as a reference, and a heredoc bash discards (all but a
// command's last stdin heredoc) is walked too. Not listed (stated, HEAD-equal): the commands of a
// spliced head bash's reading runs as code in a body that also escapes a `$`.
//
// HEAD READINGS (operator ruling 2026-10-12): bash reads a value in a head's place two ways.
// The shell running the command splits an expansion into words and never parses it (`bash -c
// '$S'`, `eval '$S'`, top level): `G="git; echo"` runs a command named `git;`. A value the OUTER
// shell spliced in before the inner shell parsed the body (`eval "$S"`, `bash -c "$S"`, an
// unquoted heredoc) is parsed as code: `S='git status; git reset --hard'; eval "$S"` resets. The
// extractor reads whether the body's operand WORD held an expanding `$` (`unexpanded`), and under
// `provenance` which `$` in one operand (`bodyProv`), so: a provably unexpanded body, or a head at a `$` the outer
// shell leaves alone, takes the word-split reading (headTokens) alone; elsewhere a value
// that is not plain words (plainValue) also takes the code reading (spliceHead: the value parsed,
// the words after the head kept as tokenized on its last command). The other words are never
// re-joined and re-parsed, so a quoted `-m "x; y"` stays one word. A first word written as an
// assignment or a reserved word is the command's name after expansion (`generated`), judged
// beside the written, stripped reading. When readings are several (or a name has several
// values), each is walked in its own scope; when none changes directory they move back in place.
// When one does, they stay isolated and the reading every consumer saw before runs in place —
// the joined re-walk here, fillHead's own fill under judgeHead — so each consumer's directory
// model is what it was and the readings only add commands; the directories the readings end in reach
// the commands after them through DIRECTORY JOINS (below). Residual (brief): an escaped `\$S` beside
// an expanding `$X` in one operand takes both readings (a false refusal is possible).
//
// DIRECTORY JOINS (brief 5, operator rulings F1 / F2, 2026-11-05). Every reading walked in an isolated
// scope that changed directory there — a head's readings (alternatives), a multi-valued head's value
// readings (fillHead, judgeHead), a pasted reading of a body this shell runs (ARGUMENT SPLICES: eval,
// trap, a sourced script) — leaves, after the in-place reading, a JOIN: "the commands after this point
// may also run in the state scope C ended in". A reading changed directory when a cd / pushd / popd or a
// nested join sits at its own scope level. Nothing is synthesised: each consumer unions C's end state
// (its own candidate directories and previous directory, by its own cd model) into the scope's, so the
// in-place state always stays and nothing the consumer judged before is lost. Joins ride the walk as
// records of no words (every rollback drops them with the records around them; a background list
// renames both ends) and leave extractCommands as `joins: [{ at, scope, from }]` (`at` counts the
// commands before it); `--scoped` carries each as a record of no words whose scope field reads
// `<P><<C1>,<C2>…`, `--json` as `joins`. In a string naming core.hooksPath too since 2026-11-11, when the git
// guard's MISSING DIRECTORY rule began judging every link that lands at a path (it took the first one, so a
// joined candidate's `ln` could shadow a later real one, and brief 4 withheld joins there). Consumers cap a scope at 64 candidate directories and fail
// closed past it (the git guard and the scope guard refuse a judged command there; the deny check adds
// an unknown directory; the worktree write analyser fails its analysis, which its guard denies).
// The git guard also reads the MAY-NOT-RUN REGIONS' joins (flowJoins), records like these whose scope ids end
// in an `r` step. Consumers: the git guard, deny-rules.js commandCwds, the scope guard's Inner, and
// dhx/lib/worktree-write-targets.js `writes`, which puts each join back into its own sequence of commands
// and redirects before it calls commandCwds (2026-11-10).
//
// SOURCED STDIN (brief 5). `source` / `.` of /dev/stdin, /dev/fd/0 or /proc/self/fd/0 (after `--`) runs
// the script on its stdin in this shell — a here-string, heredoc, `< <(…)` file or piped echo / printf, as
// a shell's stdin script is found — and `source <(…)` the substitution's reconstructed output; both are
// walked as an eval body is, but as a reading in a scope of its own, JOINED back (DIRECTORY JOINS), so the
// directory before it stays: a sourced script may `return` before its cd, and of several stdin
// redirections bash reads the last (each is walked: a stated over-refusal). A piped source is a pipeline
// stage, its own scope, as in bash. Its variable state is put back after it (the readings journal): the
// script's assignments are not modelled, as before it was walked at all. Words after the file leave the
// positionals unknown inside it (the outer shell expands its text with the caller's; the script reads
// the words). Walked in a string naming core.hooksPath too since 2026-11-11 (the git guard judges every link
// that lands at a path, so a sourced `ln` no longer shadows a later real one). Stated over-refusals: a here-string or heredoc on another fd (`3<<<…`) is
// walked as the script too, and the script is walked past a `return`. Residual
// (stated, HEAD-equal for `bash <(…)`): a producer of several commands (`<(printf a; printf b)`) gives
// its first only.
//
// STDIN PRODUCERS (2026-11-07). The script an echo / printf writes to a shell (piped, `<(…)`, `< <(…)`, sourced)
// is read more than once: HEAD's reading, the operands joined by a space as before (kept, so no shape is judged
// less strictly), and bash's own output beside it (reconstructedScript), built from the words with their braces
// expanded as bash expands them before the producer runs (braceWords: `echo : {':; git reset --hard',}` writes
// `: :; git reset --hard`, codex review 21), and, where a brace changed them, once more with each brace word as
// its literal text (`set +B` in a body leaves `{E,E}` as written: codex review 27). printf: the format applied and reused while operands remain (%s %b
// %c %q %d %i %%, flags, width, precision, `*`; the format's and %b's escapes, \c; %q byte for byte as bash 5.2
// writes printable ASCII; %d clamped to 64 bits), -v writing nothing. echo: its words joined, with its escapes
// applied and as written (bash applies them under -e or xpg_echo, and whether xpg_echo is on is a run-time
// setting), -n honoured, and once more with its option words, escapes applied (posix mode with xpg_echo prints
// them: codex review 24). A NUL is dropped, as bash drops one from a script. Only LITERAL words are
// modelled (producerWord): a word holding any run-time value (a reference, a substitution, a frame parameter), an
// unexpanded brace, or a glob or `~` bash expands makes the output UNKNOWN. Candidates up to 2026-11-09 kept a
// run-time value as written at a "clean spot"; each review round found a spot where the next shell's parser reads
// the pasted text otherwise than an expansion (a quote, heredoc, substitution or comment context, an assignment or
// `for` name, an option word, IFS, xpg_echo set however spelled), so none is kept. Unknown also: a format completed
// at run time; another conversion; a non-ASCII value under a width, a precision or %c (bash counts bytes); a
// producer bash's builtin does not run (one another shell or a wrapper runs, `sh -c`, `sh <<`, `flock -c`, `watch`,
// `xargs`, or anything not known to stay in this bash; any in a string holding a
// carriage return, or whose output holds one: the tokenizer reads it as a blank and bash does not; a path, `env`, `nohup`, `sudo`
// or any wrapper but `command` / `builtin`,
// or any producer read as the builtin where the walk ran `enable`: GNU printf stops at a format's `\c`, codex
// reviews 20, 22 and 23); a glob or `~` in a word out of brace expansion (its quoting is not kept); a printf format or operand, an echo's words, output or
// work past their caps (64 KB each; work a quarter of the step budget, which what is built is charged to). UNKNOWN
// is an overflow (`too many readings`, refused by the git guard and the deny check) beside each operand and each
// piece of the format between its conversions read as a line, as written and unescaped. The extra readings'
// records carry `unescaped` (gh-issue-write counts one written call once) and `reading` (the deny check's
// device-alias map is also built without them); they run on the chdir readings' side pool (onSideBudget), their
// records charged to its record and guard budgets, past which they are taken back and the output is unknown; each
// reading's variable writes are put back after it (isolated); in THIS shell (sourced) each is a scope of its own,
// joined back, with HEAD's reading in place (producerBodies). None is walked under oneReading; in a string naming
// core.hooksPath the output is unknown instead, a refusal kept on purpose (producerBodies). Stated over-refusals: bash's own
// echo without -e applies no escapes, but its escaped reading is walked too; a producer with a run-time word that
// feeds a shell is unknown, so the git guard refuses it, and so is one another shell runs. Residuals
// (stated, HEAD-equal): a sourced script's assignments are rolled back (SOURCED STDIN, filed); a function named
// echo / printf runs instead of the builtin.
//
// CDPATH (brief 5). extractCommands returns `cdpath`: every value this string gives CDPATH, split on
// `:`, as the table holds it (shell-quoted: `CDPATH=/a\ b` is one entry); null for an entry known only
// at run time (an expansion, a substitution, a write the table does not model); `cdpath` itself is null
// when the string never sets CDPATH. Flow-blind. `--scoped` carries it as a leading record whose scope
// field is `^cdpath`, its words the entries, `\x1f` for unknown (the git guard adds a candidate per entry
// to a relative cd); `--json` as `cdpath` (the scope guard's cd model, 2026-11-06); the deny check reads
// CDPATH from the raw text itself.
//
// ARGUMENT SPLICES (brief 2, operator rulings 2026-10-14). The outer shell pastes EVERY reference's
// value into a body's text before the inner shell parses it, not only a head's: `X='a; git reset
// --hard'; bash -c "echo $X"` resets. Where a shell parses outer-expanded text (`bash -c "…"`, `eval`,
// `su -c`, `trap`, here-strings, `sh -c` under xargs / find -exec, an unquoted heredoc fed to a shell,
// env -S), the body is read once more with the known values pasted into its text (pasteReading), when
// a value referenced anywhere but a command word would change what the inner shell parses (F2,
// refKinds / kindTriggers): in a word (an argument, a redirect target, a `case` subject) a value that is
// not plain words; in unquoted heredoc data a newline, `$`, a backtick or a backslash; in a comment or
// quoted heredoc data a newline. The reading opens its own scope before the baseline walk (a cd in it
// moves nothing else), is walked as the inner shell's own text, and tags its records with the pasted
// names (`$X`, positionals braced `${1}`, S2) ahead of any route tag. Its assignments are undone in every
// consumer; a name is marked written when the reading writes it and the body's own text, walked with
// nothing pasted (pasteOwnWrites), does not.
// Values: scanRefs finds references with balanced braces. One combination picks ONE assignment for every
// name the text reaches (through expanding values and operands too), so values derived from one name
// agree; an expanding value reads only the assignments made before it (`seq`), correlated with the pick
// when nothing was reassigned in between. Every occurrence applies its own operator — defaults (`${A:-${B}}`
// expands B at the outer phase), `:+`, and the cutting / recasing forms (applyOp, checked against bash on
// 3,010 cases); `${!N}` reads the variable N's literal values name. Positionals come from the frame the
// paste sees here (frameHere): the CALLER's for a child shell (`${10}` too), a literal `set --` / `shift`
// in this scope or an enclosing subshell, pipeline stage or `$( )`. An unknown name stays as written (F4);
// one with a default, and one an earlier `${N:=w}` set, is also read with that value. env -S is read as GNU
// env reads it as well: split by its grammar (envSplit), the words after the string appended, the argv run
// as env's own (`-u`, `NAME=V`).
// Budgets (F5, fail closed): past 64 combinations for one body, or 256 readings / 64 KB pasted / 1,024
// added records for one extraction, or 4,096 texts / a 64 KB text within one expansion, or a form it
// cannot compute (`${A[i]}` of an array the command writes — arrays are not modelled — `${!N…}` with an
// operator, `${!N}` naming a positional or an expanding value), the body is unreadable: an opaque `too
// many readings` entry, and a `0\0<scope>!\0` record at the head of `--scoped`, which the git guard refuses.
// Once a budget is spent a later body overflows only if a known value would have triggered
// (pasteTriggers). A reference the outer shell leaves alone in one operand word is not pasted (`provenance`, `bodyProv`; closed brief 2's
// F3). Residuals (stated): beside a live one in a body with no witness (a heredoc, two operands) an escaped one is still pasted; an unknown value (environment, runtime write such as `printf -v`) stays as
// written (F4); a value not exported is still pasted into a child shell's heredoc; an overflow whose raw text holds
// neither `git` nor a gated subcommand never reaches the git guard (the deny check refuses it);
// `"${arr[@]}"` of a written array refuses; a `;`-bearing value pasted into a `for` word list is listed
// though bash rejects the text. Walk order stands in for execution order — function bodies, untaken
// branches, loop-back values, positionals at an expanding assignment's time, namerefs (brief
// 2026-10-14-extractor-paste-execution-order-and-frames).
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
// -exec (which append arguments). A same-string IFS assignment leaves unquoted words unknown; a chdir
// wrapper's directory word is also split per IFS, and under judgeHead a `$NAME` command word, still listed
// unknown, gains readings beside it (LITERAL IFS). A default holding `${`, a quote or a backslash is not computed: the
// reference ends at its balancing `}`, a value the string sets is used and a default bash would use is unknown
// (REFERENCE DEFAULTS, at expandWord; 2026-11-24); since 2026-11-25 such a word also gains one known reading per value
// when defaultReading models the default's quoting (`${F:-"--force"}` is unknown and also `--force`), after every
// alternative it had without it (A′).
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
const shellTokenize = require('./shell-tokenize.js');
const { parseBracket } = require('./bash-bracket.js');

const { collectSubstitutions } = shellTokenize;

// STEP BUDGET (2026-11-01; brief 2026-10-15-extractor-step-budget, operator ruling SB1). A verdict that
// stays the same whatever CPU the host gave the guard: one extraction may make BUDGET_WALKS walks and
// re-tokenize BUDGET_REREAD chars past the input's own length. The two see different things: `eval "$W"`
// repeated is quadratic in walks over a few KB of text (4.4 KB: 80,602 walks, 564 K re-read, 2.2 s CPU),
// nested heredocs re-read a large body at each level (349 KB: 68 walks, 23.4 M re-read, 2.7 s). The first
// read is free, so a large command that finishes is never refused for its size; size is the guards' lane.
// collectSubstitutions is not charged: it scans what a tokenize just read, and a 2 MB heredoc read once
// scans 2 M chars. Corpus maxima (60 days, 668,233 unique commands): 252 walks, 50,735 re-read. At the
// worst measured rates (50 us a walk, 1.2 us a char) the ceilings bound the metered work to ~0.2 s and
// ~1.2 s, under the deadline's 1.5 s line. Exhaustion never throws (a throw reads as allow in evaluate()):
// walk() returns at once and tokenize() returns no tokens, so the stack unwinds through every consumer of
// them, and extractOnce reports an `opaque` entry with reason STEP_BUDGET plus a `!!` head record under
// `--scoped`. What was already extracted stays, so a deny it already earns still lands. Every top-level
// result carries `steps` { walks, reread }; { countOnly: true } counts past the ceilings without stopping,
// for the probe that red-tests a one-unit meter and for corpus replays. No consumer passes it. Under
// judgeHead each value fillHead fills or walks as a reading also charges one walk plus the head's other
// words as re-read text (2026-11-04, brief 4): a fill inside a fill's words grew as values^uses uncharged.
const BUDGET_WALKS = 4096;
const BUDGET_REREAD = 1 << 20;
// What the readings that only add records (CHDIR WRAPPERS, at onSideBudget) may spend, out of a pool of their own.
const SIDE_WALKS = BUDGET_WALKS >> 2;
const SIDE_REREAD = BUDGET_REREAD >> 2;
const STEP_BUDGET = 'step budget';
let meter = null;
const spent = () => meter !== null && meter.out;
const overBudget = () => {
  if (!meter.countOnly) meter.out = true;
  return meter.out;
};
function tokenize(text, options) {
  if (meter !== null) {
    if (meter.out) return { tokens: [] };
    meter.chars += text.length;
    if (meter.chars - meter.base > BUDGET_REREAD && overBudget()) return { tokens: [] };
  }
  let r;
  try {
    r = shellTokenize.tokenize(text, options);
  } catch (e) {
    // The tokenizer's own reader budget (GSD #5255's, per compat call) ran out: the same outcome as
    // this step budget's, so it fails closed the same way (meter.out → an opaque STEP_BUDGET entry),
    // never a throw, which evaluate() would read as allow. Off the meter, the throw stands.
    if (e !== shellTokenize.SCAN_BUDGET_SPENT || meter === null) throw e;
    overBudget();
    return { tokens: [] };
  }
  // QUOTE-ENDED NAMES (at quoteEndedNames): a name ends at a quote, as bash ends it.
  for (let k = 0; k < r.tokens.length; k++) {
    const t = r.tokens[k];
    if (t.kind === 'word' && t.frags && (t.expBare || t.expDouble)) { const u = quoteEndedNames(t); if (u) r.tokens[k] = u; }
  }
  return r;
}

// Work bounded by its caller and owed to no reading, so a string at the ceiling does not spend the ceiling on it.
function offMeter(fn) {
  const held = meter;
  meter = null;
  try { return fn(); } finally { meter = held; }
}

const MAX_DEPTH = 8;
const ASSIGNMENT_RE = /^[A-Za-z_][A-Za-z0-9_]*\+?=/;
const PATH_ASSIGNMENT_RE = /^PATH\+?=/;
const SHELLS = new Set(['bash', 'sh', 'zsh', 'dash', 'ksh', 'su', 'ash', 'mksh', 'hush']);
// The files `source` reads its own stdin through (SOURCED STDIN).
const STDIN_FILES = new Set(['/dev/stdin', '/dev/fd/0', '/proc/self/fd/0']);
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
// An array element assignment `NAME[sub]=value` / `NAME[sub]+=value` (RUNTIME WRITES: not modelled).
// The subscript may nest (`F[A[0]]=x`): only the base name matters.
const ELEMENT_ASSIGN_RE = /^([A-Za-z_][A-Za-z0-9_]*)\[.*\]\+?=/s;
// A word that is exactly one variable reference: `$NAME`, `${NAME}` (quotes already removed).
const DECLARE_COMMANDS = new Set(['local', 'export', 'declare', 'readonly', 'typeset']);
// PATH HINTS (pathHints, 2026-10-20; hooks docs/decisions.md 2026-10-20, third row). The two
// environment names the git guard reads from its own environment; a `$NAME` / `${NAME}` that
// leads a word; a string defining a function or alias, or holding eval, enable or hash, can
// change what `mktemp` or a variable means behind any text reading, so it gets no hints at all.
// HINT_OFF_RE runs once per extraction over the whole string, so it must stay linear: a definition's
// name starts only at a word's first character (the lookbehind), leading digits allowed (bash runs
// `1f() { …; }`), and `[0-9]*[A-Za-z_]` finds the run's first non-digit without backtracking. Starting
// a name at every character instead (2026-10-29: `[A-Za-z_][A-Za-z0-9_]*`) matched the same strings
// but re-scanned a long word from each start, O(n²): 1.6 s at a 64 K hex word.
const HINT_ENV = new Set(['CLAUDE_JOB_DIR', 'TMPDIR']);
const HINT_REF_RE = /^\$(?:([A-Za-z_][A-Za-z0-9_]*)|\{([A-Za-z_][A-Za-z0-9_]*)\})/;
const HINT_OFF_RE = /\bfunction[ \t]+[A-Za-z_]|(?<![A-Za-z0-9_])[0-9]*[A-Za-z_][A-Za-z0-9_]*[ \t]*\([ \t]*\)[ \t\r\n]*(?:[{(]|\[\[|(?:if|while|until|for|case|select)\b)|\balias\b|\beval\b|\benable\b|\bhash\b/;
const HINT_BAD = Symbol('hint-bad');
const HINT_OPEN = new Set(['if', 'while', 'until', 'for', 'select', '{']);
const HINT_CLOSE = new Set(['fi', 'done', '}']);
// Separators inside one and-or list (its terminator — `;`, newline, `&` — follows the last).
const HINT_LIST_SEPS = new Set(['&&', '||', '|', '|&']);
// A variable / positional reference inside a word: `${NAME}`, `${NAME:-lit}` / `${NAME-lit}`,
// `$NAME`, `$1`, `$@`, `$*` (and the braced positional forms).
const REF_RE = /\$\{([A-Za-z_][A-Za-z0-9_]*|[0-9@*])(?:(:?[-=])([^}]*))?\}|\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*])/g;
// altValues (EXTRACTOR OPTIONS): REF_RE plus the alternate operators `${NAME+w}` / `${NAME:+w}`.
const REF_ALT_RE = /\$\{([A-Za-z_][A-Za-z0-9_]*|[0-9@*])(?:(:?[-=+])([^}]*))?\}|\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*])/g;
// expandWord: what a default stands in for when it is not computed (REFERENCE DEFAULTS).
const DEFAULT_USED = '\u0003';
// Any expansion still left in a word after REF_RE substitution.
const LEFT_EXPANSION_RE = /\$[{A-Za-z_0-9@*#?!$-]/;
const MAX_VARIANTS = 16;
// Seeded re-walks before RUNTIME WRITES fail closed (extractCommands).
const WRITE_PASSES = 8;
// The paste budgets a walk spends on walking (readings, reading bytes, expansion work), as Extractor fields.
const WALK_BUDGETS = ['pasteBudget', 'pasteBytes', 'pasteWork'];
// All five paste budgets, which onSideBudget swaps out.
const PASTE_BUDGETS = [...WALK_BUDGETS, 'pasteRecords', 'pasteGuard'];
// Splits a "$@" / "$*" value into separate words.
const ARG_SEP = '\u0001';
// "$@" with no arguments: zero words, not one empty word.
const NO_WORDS = '\u0002';
// A head that starts with one variable and continues literally: `$T/x.sh`, `${c}t`.
const HEAD_REF_RE = /^\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))([^$`]*)$/;

// Names bash writes with no assignment in sight: `$_` (every command's last argument) and
// BASH_REMATCH (`[[ =~ ]]`). Judged written where they are READ (implicit), never put in the written
// set: P28 seeded them there, so every `$_` forced the second walk (a crafted 28 KB input crossed the
// scope guard's 2 s budget) and every `${!N}` counted as written (false refusals).
const IMPLICIT_WRITES = ['_', 'BASH_REMATCH'];

// A reference's name, for the re-walk gate.
const REF_SCAN_RE = /\$\{?[#!]?([A-Za-z_][A-Za-z0-9_]*)/g;

// Heads recordWrites acts on (a value's head, or one behind command / builtin): fillHead's decline
// scan skips every other value without tokenizing its words again.
const WRITER_HEADS = new Set(['read', 'mapfile', 'readarray', 'printf', 'getopts', 'wait', 'unset', 'let',
  'declare', 'typeset', 'local', 'export', 'readonly', 'source', '.', 'enable', 'cd', 'pushd', 'popd',
  'command', 'builtin']);

// fillHead's decline scan, per value list and head suffix: the distinct writer forms among the
// values seen so far. A value list only grows in place (assign) or is cut back (varsRestore), so
// each value is looked at once; a cut-back list is rescanned.
// rjournal: a name the readings found absent from a table (rjNote).
const RJ_ABSENT = Symbol('absent');
const writerMemo = new WeakMap();
const DECLINE_WRITERS = 4;
// Writer heads whose writes do not depend on their words (source / . under judgeHead, cd's PWD).
const ONCE_HEADS = new Set(['source', '.', 'cd', 'pushd', 'popd']);
// Builtins that run their operands as code in this shell: a declined head naming one writes anything.
const CODE_HEADS = new Set(['eval', 'trap']);
const DECLINE_NAMES = [...WRITER_HEADS, ...CODE_HEADS];
// An indirect reference `${!N}` (not the name lists `${!N@}` / `${!N*}`).
const INDIRECT_RE = /\$\{!(?![A-Za-z_][A-Za-z0-9_]*[@*]\})/;

// `${!N}`'s value list, summarised once per value (indirectPlain, recordFlow, close): the first
// index of a value that is not a plain name (`bad`) and the distinct plain names with their first
// index. Cut back with its list on a rollback (the list's cut log), as writerMemo is.
const nameMemo = new WeakMap();
// scanWrites: value list -> (extraction, generation, length) -> the suffixes already scanned.
const scanMemo = new WeakMap();
const SCAN_SUFFIXES = 4;
const SCAN_BUDGET = 16;
// ARGUMENT SPLICES (brief 2, 2026-10-14): the most texts one outer-expanded body's pasted values may make
// (operator F5: past it the body is unreadable, `too many readings`), and the most pasted readings one
// extraction walks in all (nested bodies would otherwise multiply them level by level).
const PASTE_CAP = 64;
const PASTE_BUDGET = 256;
// The work the expansions of one extraction may do in all (texts made, summed over every step; one unit
// is about 1 us) and the longest text one may make: past either the expansion stops with an overflow
// (pass 2, F1.2: a 393-byte chain of expanding assignments recomputed as a binary tree ran every hook past
// its deadline). Per extraction, not per body (C14: per body, 4,096 units — about 4 ms — refused a 7 KB
// deploy heredoc with eight combinations, pass 10 F5.3, while thirty such bodies could each spend it).
const PASTE_WORK = 4096;
const PASTE_WORK_TOTAL = 65536;
const PASTE_LENGTH = 65536;
// The most pasted text one extraction walks in all, each reading charged its WHOLE text: the walk costs
// per byte of what it walks, up to about 4 us (pass 3, F5.1: 64 readings of a 32 KB value, each walked,
// took the git guard 56 s on a 450-byte command; C14: charging only the bytes the values add let 64
// readings of a 61 KB word list walk 3.9 MB, past the git guard's 5 s deadline). Past it: an overflow.
const PASTE_TOTAL = 131072;
// The most commands the pasted readings may add to one extraction's records: a consumer pays per record (the
// git guard's bash loop), and 32 KB of `:;` is 16K of them — 1.1 s in the git guard where HEAD takes 59 ms.
// Past it the reading that crossed is taken back and the body overflows.
const PASTE_RECORDS = 1024;
// What the pasted readings' records may cost the git guard, in units of one git record judged in a repository
// directory (guardCost): 256 units bound the worst kind measured to about 1.2 s on a host at load 20 (pass 11,
// F5.1: 448 alias-resolving records took the guard 6 s; pass 14b / 15: 448 `cd …; git clean -f` 1.9 s and 1,024
// commit records 11 s, each under a budget that priced a unit at 0.7 ms). Past it the reading that crossed is
// taken back and the body overflows.
const PASTE_GUARD = 256;
const guardCost = (c) => {
  const w = c.words;
  const unknownHead = (c.unknown || []).includes(0);
  if (!unknownHead && !w.some((x) => /(?:^|\/)git(?:\.exe)?$/i.test(x))) return 0;
  // A unit is one git record judged in a repository directory (about 4.7 ms on a host at load 20, the worst plain
  // kind measured; pass 15's table, pass14-C19/arm-cost). A commit checks every pathspec directory against a
  // declared shared primary (about 13 ms, warn-only, never short-circuits), and `-C` / `-c` / `--git-dir` /
  // `GIT_*=` make the guard resolve the record's own directory and aliases (up to about 14 ms): 4.
  if (w.includes('commit') || w.some((x) => /^-[Cc]$|^--(?:git-dir|work-tree|namespace|exec-path|config-env)(?:=|$)|^-c\S|^GIT_[A-Z_]+=/.test(x))) return 4;
  return 1;
};
const PASTE_OVERFLOW = Symbol('paste overflow');
// An as-written reference inside a pasted value (an unknown name) is wrapped in these marks while the value
// is judged, so only KNOWN text triggers a reading (pass 10, F2.1: `X=${X:-main}` and `D="$HOME/x"` read
// as non-plain values), and stripped from the texts walked.
const RAW_OPEN = '\u0001';
const RAW_CLOSE = '\u0002';
const stripRaw = (t) => t.replace(/[\u0001\u0002]/g, '');
const knownText = (t) => t.replace(/\u0001[^\u0002]*\u0002/g, 'x').replace(/[\u0001\u0002]/g, '');
// The deepest a value may nest (expanding values, operands, defaults): past it the expansion overflows
// (pass 10, F1.2: 1,000 chained assignments overflowed the JS stack, and a crash fails the guards open).
const PASTE_DEPTH = 64;
// An unset positional (bash expands it to nothing; a default operator applies).
const UNSET = Symbol('unset');

function nameSummary(vals) {
  if (!vals) return null;
  const gen = vals.gen || 0;
  let m = nameMemo.get(vals);
  if (!m) nameMemo.set(vals, (m = { gen, n: 0, bad: Infinity, names: new Map(), list: [], key: null, keyNames: -1, res: false }));
  else if (m.gen !== gen) {
    let cut = m.n;
    const cuts = vals.cuts || [];
    for (let k = cuts.length - 1; k >= 0 && cuts[k].gen > m.gen; k--) cut = Math.min(cut, cuts[k].len);
    while (m.list.length && m.list[m.list.length - 1].i >= cut) m.names.delete(m.list.pop().t);
    if (m.bad >= cut) m.bad = Infinity;
    m.n = cut;
    m.gen = gen;
    m.key = null;
  }
  for (; m.n < vals.length; m.n++) {
    const v = vals[m.n];
    if (v.subs.length || !/^[A-Za-z_][A-Za-z0-9_]*$/.test(v.text)) { if (m.bad === Infinity) m.bad = m.n; continue; }
    if (!m.names.has(v.text)) { m.names.set(v.text, m.n); m.list.push({ t: v.text, i: m.n }); }
  }
  return m;
}
let extractorIds = 0;

// runsBuiltin's stand-in head.
const PROBE_WORD = Object.freeze({ kind: 'word', text: '\u0000', quoted: 'single', literal: true, subs: [] });

// A name a builtin takes as a target, as bash 5.2's valid_array_reference reads it: NAME, or
// NAME[sub] where the `]` matching the first `[` ends the word and sub is not empty (a blank one is
// fine): `F[A[0]]` and `F["]"]` are names, `F[]`, `F[0][0]`, `F[0]x` and `F[[]` are not. Quotes in
// the subscript are skipped as bash skips them; one left open counts as a name (fail closed).
function validName(t) {
  const m = /^[A-Za-z_][A-Za-z0-9_]*/.exec(t);
  if (!m) return false;
  const n = m[0].length;
  if (n === t.length) return true;
  if (t[n] !== '[') return false;
  let depth = 0;
  let q = '';
  for (let i = n; i < t.length; i++) {
    const c = t[i];
    if (q) { if (c === q) q = ''; else if (c === '\\' && q === '"') i++; continue; }
    if (c === '\\') { i++; continue; }
    if (c === "'" || c === '"') { q = c; continue; }
    // An expansion in the subscript (`F[${N//]/}]`, `F[$(…)]`) is skipped by bash's scanner, its
    // brackets uncounted: it counts as a name (fail closed).
    if (c === '$' || c === '`') return true;
    if (c === '[') depth++;
    else if (c === ']' && --depth === 0) return i === t.length - 1 && i > n + 1;
  }
  return !!q;
}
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
  const cds = [];
  let distro;
  while (n < t.length) {
    const x = t[n];
    if (x === '-e' || x === '--exec') { exec = true; n++; break; }
    if (x === '--') { n++; break; }
    if (WSL_VALUE_FLAGS.has(x)) {
      if (x === '-d' || x === '--distribution' || x === '--distribution-id') distro = t[n + 1] === undefined ? '' : t[n + 1];
      if (x === '--cd' && n + 1 < t.length) { cd = t[n + 1]; cds.push({ idx: n + 1, at: 0, word: w[n + 1] }); }
      n += 2;
      continue;
    }
    if (x === '--system') { distro = '(system)'; n++; continue; }
    // `wsl ~` (first argument only) starts in the user's home, as `--cd ~` does; options follow.
    if (x === '~' && n === 1) { cd = '~'; cds.push({ idx: n, at: 0, word: w[n] }); n++; continue; }
    if (x.startsWith('-')) return { words: w, pathAssign };
    break;
  }
  const tag = distro === undefined ? 'wsl' : `wsl -d ${distro}`;
  const rest = w.slice(n);
  const read = { dirs: cds, rest, line: w };
  if (!rest.length) return { words: [{ text: 'sh', subs: [] }], viaTag: `${tag} (stdin shell)`, outer: w, chdir: cd, chdirRead: cd === undefined ? undefined : read, pathAssign };
  const sq = (x) => `'${x.replace(/'/g, "'\\''")}'`;
  // Without -e the words are a line for a shell, so its references are live in the body; only the directory is not.
  if (!exec) read.script = true;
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
  return { words: [], body, bodyWord: { text: body, subs: rest.flatMap((x) => x.subs || []) }, bodyVia: tag, stdinShell, chdirRead: { ...read, text: line }, outer: w, pathAssign };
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
// A word the outer shell changes before a wrapper sees it.
const wordExpands = (x) => !!(x.expBare || x.expDouble || (x.subs || []).length || expUnknown(x) || x.procsub !== undefined);
// A flag's glued value as a word of its own (`--chdir=$D`, `-C$D`): the text past `at`, the word's
// expansion marks kept. A substitution stays with it wherever it sat in the word.
function wordTail(x, at) {
  const { start, end, ...rest } = x;
  const text = x.text.slice(at);
  return {
    ...rest, text, subPos: (x.subPos || []).map((q) => ({ ...q, at: Math.max(0, q.at - at) })),
    expBare: !!x.expBare && text.includes('$'), expDouble: !!x.expDouble && text.includes('$'),
  };
}

// Strip leading assignments and wrappers. Returns { words, body, bodyWord, bodyVia, lookup,
// pathAssign }: `body` set when a wrapper's flag value (env -S, flock -c, script -c) or watch's
// command is the real command line.
// `acc.outs` collects files a wrapper itself writes (`strace -o F`, `script F`): the caller records
// them as output redirections.
// envDashOff: env `-` is read as before 2026-11-25, as a command named `-` (Walker.command's ENV - reading).
function stripPrefixes(words, acc = {}, envDashOff = false) {
  return stripPrefixesOnce(words, acc, envDashOff);
}

// Whether env's `-` is read as -i somewhere in these words' wrappers (a trial strip; nothing recorded).
function envDashReads(words) {
  if (!words.some((x) => x.text === '-')) return false;
  const trial = {};
  stripPrefixesOnce(words, trial, false);
  return !!trial.envDash;
}

function stripPrefixesOnce(words, acc, envDashOff) {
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
    if (acc.heads) acc.heads.push(words.length - w.length);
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
    // Every directory flag: the word holding it, where in it the directory starts, the directory as a word.
    const chdirs = [];
    // env: a lone `-` before any NAME=v operand (also right after `--`) is POSIX for -i (GNU env reads it there).
    let envAssigned = false, envDash = false;
    const take = (flag, v, idx, at) => {
      if (v === undefined) return;
      if (capture[flag] === 'out') (acc.outs ||= []).push(v);
      if (capture[flag] === 'chdir') { chdir = v; chdirs.push({ idx, at, word: at ? wordTail(w[idx], at) : w[idx] }); }
    };
    while (n < t.length) {
      const x = t[n];
      if (envDash && x.startsWith('-')) break;   // GNU env reads no option after a lone `-`: this is the command
      if (x === '--') {
        n++;
        if (head === 'env' && t[n] === '-' && !envDashOff && n + 1 < t.length) { n++; acc.envDash = true; }
        if (positional && !tookPositional && n + 1 < t.length && positional(t[n])) { tookPositional = true; n++; }
        break;
      }
      if (bodyFlags) {
        // env -S: GNU env appends the words after the string to the split argv (`env -S 'git reset' --hard`).
        if (bodyFlags.has(x) && n + 1 < t.length) {
          return { words: [], body: t[n + 1], bodyWord: w[n + 1], bodyVia: `${head} ${x}`, bodyRest: head === 'env' ? w.slice(n + 2) : undefined, pathAssign };
        }
        const eq = x.indexOf('=');
        if (eq > 0 && bodyFlags.has(x.slice(0, eq))) {
          return { words: [], body: x.slice(eq + 1), bodyWord: { text: x.slice(eq + 1), subs: w[n].subs }, bodyVia: `${head} ${x.slice(0, eq)}`, bodyRest: head === 'env' ? w.slice(n + 1) : undefined, pathAssign };
        }
        // flock: a short-flag cluster holding c (`-nc`) also takes the command (script: above).
        if (head === 'flock' && /^-[A-Za-z]*c[A-Za-z]*$/.test(x) && x !== '-c' && n + 1 < t.length) {
          return { words: [], body: t[n + 1], bodyWord: w[n + 1], bodyVia: `${head} ${x}`, pathAssign };
        }
        if (x.length > 2 && x[1] !== '-' && bodyFlags.has(x.slice(0, 2))) {
          return { words: [], body: x.slice(2), bodyWord: { text: x.slice(2), subs: w[n].subs }, bodyVia: `${head} ${x.slice(0, 2)}`, bodyRest: head === 'env' ? w.slice(n + 1) : undefined, pathAssign };
        }
      }
      if (head === 'env' && x === '-' && !envDashOff && !envAssigned && n + 1 < t.length) { n++; envDash = true; acc.envDash = true; continue; }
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
          if (k < x.length) {
            if (k < x.length - 1) take(`-${x[k]}`, x.slice(k + 1), n, k + 1);
            else take(`-${x[k]}`, t[n + 1], n + 1, 0);
          }
          n += k === x.length - 1 && n + 1 < t.length ? 2 : 1;
          continue;
        }
        if ((x.length === 2 && shellLetters.includes(x[1])) || (head === 'sudo' && (x === '--login' || x === '--shell'))) shellOpt = true;
        const eqAt = x.indexOf('=');
        if (eqAt > 0) take(x.slice(0, eqAt), x.slice(eqAt + 1), n, eqAt + 1);
        else if (valueFlags.has(x)) take(x, t[n + 1], n + 1, 0);
        n += valueFlags.has(x) && n + 1 < t.length ? 2 : 1;
        continue;
      }
      if (head === 'env' && ASSIGNMENT_RE.test(x)) {
        if (PATH_ASSIGNMENT_RE.test(x)) pathAssign = true;
        envAssigned = true;
        n++;
        continue;
      }
      if (positional && !tookPositional && n + 1 < t.length && positional(x)) { tookPositional = true; n++; continue; }
      break;
    }
    const chdirRead = (rest) => ({ dirs: chdirs, rest, line: w });
    if (n >= t.length && (shellOpt || head === 'pkexec' || head === 'run0')) {
      return { words: [{ text: 'sh', subs: [] }], viaTag: `${head} (stdin shell)`, chdir, chdirRead: chdir === undefined ? undefined : chdirRead([]), pathAssign };
    }
    // A wrapper that runs its command in another directory: the command is a body behind a `cd`, and its words
    // are read once more as the outer shell's (chdirRead).
    if (chdir !== undefined && n < t.length) {
      const rest = w.slice(n);
      const body = `cd ${cdWord(chdir)} && ${rest.map((x) => shq(x.text)).join(' ')}`;
      return { words: [], body, bodyWord: { text: body, subs: rest.flatMap((x) => x.subs || []) }, bodyVia: `${head} --chdir`, chdirRead: chdirRead(rest), pathAssign };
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

// Whether these wrapped words end in a shell reading its stdin, through any wrapper (`env -C D sudo -s`).
function readsStdin(words) {
  const st = stripPrefixes(words);
  if (st.chdirRead) return !st.chdirRead.rest.length || readsStdin(st.chdirRead.rest);
  return !!st.words && st.words.length > 0 && SHELLS.has(baseName(st.words[0].text).toLowerCase());
}

// STDIN PRODUCERS (2026-11-07). The script an echo / printf segment writes, as readings: HEAD's (the
// operands joined, as before this change; kept so no shape is judged less strictly) and bash's own output
// (producerOutput), or, where that output is not statically known, the producer is UNKNOWN: an overflow
// (refused as `too many readings` is) beside each operand read as a line of its own. null: not a producer.
// `o.foreign`: a shell other than bash runs the producer; `o.cr`: the string holds a carriage return; `o.expand`: the walker's brace expansion of the words; `o.builtin()`: called when the output is modelled as the builtin's
// (producerContext).
function reconstructedScript(words, o = {}) {
  const st = stripPrefixes(words);
  if (!st.words || !st.words.length) return null;
  const head = baseName(st.words[0].text);
  if (head !== 'echo' && head !== 'printf') return null;
  const ops = st.words.slice(1);
  // Only bash's builtin is modelled, from words as bash reads them: in a string holding a carriage return the
  // tokenizer splits a word bash keeps whole (`': #'<CR>'\ngit …'` is one format to bash: codex review 25, `o.cr`).
  // A producer another shell runs (`sh -c`, `sh <<`: dash's printf keeps `\"`, codex review 24) is not bash's, and a path or a wrapper that runs a program (env, nohup, sudo, timeout …) runs the
  // external one, whose escapes and options differ (GNU printf stops at a format's `\c`: codex review 20). So does
  // `command printf` once `enable -n printf` disabled the builtin: a producer read as the builtin is reported
  // (`o.builtin`), and extractOnce makes it unknown where the walk ran `enable` (codex reviews 22 and 23).
  const lead = words.slice(0, words.length - st.words.length);
  const builtin = !o.foreign && !o.cr && !st.words[0].text.includes('/') && words[words.length - st.words.length] === st.words[0] &&
    lead.every((x) => ASSIGNMENT_RE.test(x.text) || LEADING_KEYWORDS.has(x.text) || x.text === 'command' || x.text === 'builtin' || x.text === '--');
  let k = 0;
  if (head === 'echo') while (k < ops.length && /^-[neE]+$/.test(ops[k].text)) k++;
  // Past the output cap the producer is unknown before any word is classified (codex reviews 16-18: each scan of a
  // 2 MB word cost what the cap was meant to save); the overflow stands alone.
  if (ops.reduce((n, x) => n + x.text.length + 1, 0) > PRODUCER_OUT_CAP) {
    return { readings: [{ text: ops.slice(k).map((x) => x.text).join(' '), subs: ops.slice(k).flatMap((x) => x.subs || []) }], unknown: true };
  }
  // Every reading carries every substitution, as HEAD's does: body() walks a file-read one's text around it
  // (`"$(cat /dev/null)"`: codex review 1) and makes any other opaque.
  const subs = ops.flatMap((x) => x.subs || []);
  const readings = [{ text: ops.slice(k).map((x) => x.text).join(' '), subs: ops.slice(k).flatMap((x) => x.subs || []) }];
  producerBuilt = 0;
  if (!builtin) {
    readings.push({ text: producerLines(ops), subs });
    return { readings, unknown: true };
  }
  // bash expands braces before the producer runs (codex review 21); HEAD's reading above keeps the words as written.
  // Brace expansion may be off where the producer runs (`set +B` in a body: codex review 27), so a producer whose
  // words a brace changes is read both ways: expanded, and with each brace word as its literal text (`rawOps`; no
  // quoting record kept, so a glob or `~` in one is unknown).
  let xops = ops;
  let rawOps = null;
  if (o.expand) {
    const xw = o.expand(words);
    const xst = xw === words ? st : stripPrefixes(xw);
    xops = xst.words && xst.words[0] === st.words[0] ? xst.words.slice(1) : null;
    // A word out of the expansion keeps no quoting record (its `quoted` is the source word's, from any
    // alternative), so a glob or `~` in it is taken as unquoted (`{~-,sta'tus'}`: codex review 22).
    const own = new Set(ops);
    if (xops) xops = xops.map((x) => (own.has(x) ? x : { ...x, quoted: 'expanded' }));
    if (xops && (xops.length !== ops.length || xops.some((x, i) => x !== ops[i]))) {
      rawOps = ops.map((x) => (x.braceBare ? { ...x, braceBare: false, braceQuoted: false, braceEsc: false, quoted: 'expanded' } : x));
    }
    if (!xops || xops.reduce((n, x) => n + x.text.length + 1, 0) > PRODUCER_OUT_CAP) {
      readings.push({ text: producerLines(ops), subs });
      return { readings, unknown: true };
    }
  }
  const outsOf = (w) => (head === 'echo' ? echoOutputs(w) : [printfOutput(w)]);
  let outs = outsOf(xops);
  if (rawOps && outs !== null) { const raw = outsOf(rawOps); outs = raw === null ? null : outs.concat(raw); }
  // Building the output is charged to the step budget as re-read text (a format reused over many operands).
  if (meter !== null) { meter.chars += producerBuilt; if (meter.chars - meter.base > BUDGET_REREAD) overBudget(); }
  // An output holding a carriage return: the walk's tokenizer reads one as a blank, the next bash does not
  // (`printf 'case\r X in\n…'` runs a command named `case<CR>`: codex review 26).
  if (outs === null || outs.includes(null) || outs.some((x) => x.includes('\r'))) {
    readings.push({ text: producerLines(ops), subs });
    return { readings, unknown: true };
  }
  if (o.builtin) o.builtin();
  for (const out of outs) {
    // bash drops a NUL byte from a script it reads (`ec\0ho` runs echo).
    const text = out.replace(/\0/g, '');
    // A trailing newline ends the last line and changes nothing a shell reads (`echo x` is HEAD's `x`).
    if (!readings.some((r) => r.text === text.replace(/\n$/, '') || r.text === text)) readings.push({ text, subs });
  }
  return { readings, unknown: false };
}

// An output the model cannot know, read as lines: each operand, and a literal format's text between its
// conversions, each as written and with its escapes applied (`%(%F)T\ngit reset --hard` holds the reset line).
// A format's text between its conversions, in one pass (a `%(` with no `)` after it is two characters, never a
// scan to the end per occurrence: codex review 3 timed 160,000 of them at 14 s).
const PRODUCER_SPEC_RE = /[-+ #0']*(?:\*|[1-9][0-9]*)?(?:\.(?:\*|[0-9]*))?[a-zA-Z]?/y;
function producerPieces(fmt) {
  const pieces = [];
  let cur = '';
  let close = -2;
  for (let i = 0; i < fmt.length;) {
    if (fmt[i] !== '%') { cur += fmt[i++]; continue; }
    if (fmt[i + 1] === '%') { cur += '%'; i += 2; continue; }
    pieces.push(cur);
    cur = '';
    if (fmt[i + 1] === '(') {
      if (close !== -1 && close < i) close = fmt.indexOf(')', i);
      i = close === -1 ? i + 2 : close + 1 + (/[a-zA-Z]/.test(fmt[close + 1] || '') ? 1 : 0);
      continue;
    }
    PRODUCER_SPEC_RE.lastIndex = i + 1;
    PRODUCER_SPEC_RE.exec(fmt);
    i = Math.max(PRODUCER_SPEC_RE.lastIndex, i + 1);
  }
  pieces.push(cur);
  return pieces;
}
function producerLines(ops) {
  const lines = [];
  const add = (t, mode) => {
    lines.push(t);
    const u = t.includes('\\') ? producerUnescape(t, mode) : null;
    if (u && u.text !== t) lines.push(u.text.replace(/\0/g, ''));
  };
  const f = ops[0] && ops[0].text === '--' ? 1 : 0;
  ops.forEach((x, i) => {
    if (i === f && producerWord(x) === 'lit') for (const piece of producerPieces(x.text)) add(piece, 'fmt');
    else add(x.text, 'b');
  });
  return lines.join('\n');
}

// How a producer operand's value is known: 'lit' (its text), 'value' (one word whose value is completed at run
// time: a double-quoted reference, kept as written, as HEAD's reading keeps it) or 'unknown' (how many words it
// becomes is not known: an unquoted reference, brace or glob).
// A word whose expansion reads the producer's own frame: a positional or special parameter (`"$1"`, `"$@"`, `$$`),
// or an `[@]` / `!…@` expansion of several words. Kept as written, it would be read in the consumer shell's frame,
// or as one word (codex review 11).
// Linear: a `${` anywhere beside an `@` anywhere is taken as `[@]` (a `\{[^}]*@` scan was quadratic on repeated `${`:
// codex review 15).
// Whether `hit(text, i)` holds at a position no quote covers. Two pointers over the word's sorted quoted spans: no
// array per character (a 2 MB quoted `~` operand cost 12x CPU: codex review 18). No quoting record: true when the
// word is not one single-quoted string (fail closed).
function producerUnquoted(x, hit) {
  const t = x.text;
  const f = x.frags;
  if (!f || f.of !== t) {
    if (x.quoted === 'single' && !t.includes("'")) return false;
    for (let i = 0; i < t.length; i++) if (hit(t, i)) return true;
    return false;
  }
  const spans = f.list.filter((sp) => sp[2] !== 'E').sort((u, v) => u[0] - v[0]);
  let k = 0;
  for (let i = 0; i < t.length; i++) {
    while (k < spans.length && spans[k][1] <= i) k++;
    if (k < spans.length && spans[k][0] <= i) { i = spans[k][1] - 1; continue; }
    if (hit(t, i)) return true;
  }
  return false;
}

// 'lit' when a word's text is the argument the producer receives: no reference, substitution or frame parameter,
// no brace left unexpanded, no unquoted glob character, no `~` bash expands (at the start or after `=` / `:`; `~-`
// reads OLDPWD: codex review 14). Anything else is 'unknown'.
function producerWord(x) {
  if (x.expBare || x.expDouble || (x.subs || []).length || x.braceBare || x.braceUnknown || x.procsub !== undefined) return 'unknown';
  if (/[*?[~]/.test(x.text) && producerUnquoted(x, (t, i) => t[i] === '*' || t[i] === '?' || t[i] === '[' ||
    (t[i] === '~' && (i === 0 || t[i - 1] === '=' || t[i - 1] === ':')))) return 'unknown';
  return 'lit';
}

const PRODUCER_ESCAPES = { a: '\x07', b: '\b', e: '\x1b', E: '\x1b', f: '\f', n: '\n', r: '\r', t: '\t', v: '\v', '\\': '\\' };

// One backslash escape at s[i] as bash's printf reads it: mode 'fmt' (a format), 'b' (a %b operand), 'e' (echo
// with escapes on, which reads an octal only after \0). An unknown escape is the backslash itself, the next
// character read again (`\%` starts a conversion). `stop`: \c ends all output.
function producerEscape(s, i, mode) {
  const c = s[i + 1];
  if (c === undefined) return { out: '\\', len: 1 };
  if (Object.prototype.hasOwnProperty.call(PRODUCER_ESCAPES, c)) return { out: PRODUCER_ESCAPES[c], len: 2 };
  if (mode === 'fmt' && (c === '"' || c === "'" || c === '?')) return { out: c, len: 2 };
  if (c === 'c' && mode !== 'fmt') return { out: '', len: 2, stop: true };
  const digits = (from, re, max, radix) => {
    let j = from; let v = 0;
    while (j - from < max && re.test(s[j] || '')) { v = v * radix + parseInt(s[j], radix); j++; }
    return { v, j, n: j - from };
  };
  if (mode !== 'fmt' && c === '0') { const d = digits(i + 2, /[0-7]/, 3, 8); return { out: String.fromCharCode(d.v & 255), len: d.j - i }; }
  if (mode !== 'e' && /[0-7]/.test(c)) { const d = digits(i + 1, /[0-7]/, 3, 8); return { out: String.fromCharCode(d.v & 255), len: d.j - i }; }
  if (c === 'x') {
    const d = digits(i + 2, /[0-9a-fA-F]/, 2, 16);
    return d.n ? { out: String.fromCharCode(d.v), len: d.j - i } : { out: '\\', len: 1 };
  }
  if (c === 'u' || c === 'U') {
    const d = digits(i + 2, /[0-9a-fA-F]/, c === 'u' ? 4 : 8, 16);
    if (!d.n) return { out: '\\', len: 1 };
    return d.v > 0x10ffff ? null : { out: String.fromCodePoint(d.v), len: d.j - i };
  }
  return { out: '\\', len: 1 };
}

function producerUnescape(s, mode) {
  let out = '';
  for (let i = 0; i < s.length;) {
    if (s[i] !== '\\') { out += s[i++]; continue; }
    const e = producerEscape(s, i, mode);
    if (!e) return null;
    out += e.out;
    i += e.len;
    if (e.stop) return { text: out, stop: true };
  }
  return { text: out, stop: false };
}

// echo's outputs: its words joined by a space, with echo's escapes applied and as written (bash's echo applies
// them under -e or xpg_echo; HEAD's reading stays beside these), -n honoured; and, past option words, once more with
// them and escapes applied: in posix mode with xpg_echo bash's echo takes no options and prints them (`-e case X
// in\n…` opens no case: codex review 24). null where any word is not literal (producerWord).
function echoOutputs(ops) {
  let k = 0;
  let nl = '\n';
  let e = false;
  for (; k < ops.length && /^-[neE]+$/.test(ops[k].text); k++) {
    for (const f of ops[k].text.slice(1)) { if (f === 'n') nl = ''; else e = f === 'e'; }
  }
  if (ops.some((x) => producerWord(x) !== 'lit')) return null;
  // What is built is charged to the step budget (reconstructedScript); past the output cap the output is unknown
  // before it is built (a 2 MB echo cost 25-29x and 3-6x the memory: codex review 16).
  const size = ops.reduce((n, x) => n + x.text.length + 1, 0);
  producerBuilt = size;
  if (size > PRODUCER_OUT_CAP) return null;
  const join = (from, esc, end) => {
    let out = '';
    for (let j = from; j < ops.length; j++) {
      if (j > from) out += ' ';
      const u = esc ? producerUnescape(ops[j].text, 'e') : { text: ops[j].text, stop: false };
      if (!u) return null;
      out += u.text;
      if (u.stop) return out;
    }
    return out + end;
  };
  const outs = e ? [join(k, true, nl)] : [join(k, true, nl), join(k, false, nl)];
  if (k) outs.push(join(0, true, '\n'));
  return outs;
}

// printf's output as bash's builtin writes it (differentially tested against bash on 9,000 random formats), or
// null where it is not statically known: an option other than `--` or -v (which writes nothing to stdout), a
// format or operand that is not literal (producerWord), a conversion other than %s %b %c %q %d %i %%, a numeric
// operand that is not a plain decimal. The format is reused while operands remain; missing ones read empty / 0.
const PRODUCER_INT_RE = /^[+-]?(?:0|[1-9][0-9]*)$/;
// `via` labels whose body runs in the same shell as the command around it (producerContext).
const PRODUCER_SAME_SHELL = new Set(['eval', 'trap', '$()', '<()', 'expanded']);
const PRODUCER_IMAX = (1n << 63n) - 1n;
// printf %q as bash 5.2 writes printable ASCII: a backslash before each shell-special character, a leading `#`,
// and a `~` at the start or after `:` / `=`; '' for empty. Any other byte takes bash's $'…' form: null (unknown).
function producerQuote(v) {
  if (v === '') return "''";
  if (/[^\x20-\x7e]/.test(v)) return null;
  let out = '';
  for (let i = 0; i < v.length; i++) {
    const c = v[i];
    if (/[ !"$&'()*,;<>?[\\\]^`{|}]/.test(c) || (c === '#' && i === 0) || (c === '~' && (i === 0 || v[i - 1] === ':' || v[i - 1] === '='))) out += '\\';
    out += c;
  }
  return out;
}
const PRODUCER_PASSES = 4096;
// Past this many characters (the paste budget's 64 KB) the output is not built: unknown, fail closed.
const PRODUCER_OUT_CAP = 1 << 16;
// Past this many steps (characters scanned, spec characters read, characters written) the output is unknown.
const PRODUCER_WORK_CAP = BUDGET_REREAD >> 2;
let producerBuilt = 0;
// One conversion at a `%`, sticky; a width never starts with 0 (a flag), so a failed match never backtracks.
const PRODUCER_CONV_RE = /%([-+ #0']*)(\*|[1-9][0-9]*)?(?:\.(\*|[0-9]*))?([a-zA-Z(])/y;
function printfOutput(ops) {
  let k = 0;
  // -v NAME writes to NAME, nothing to stdout (a bad NAME is an error, nothing written either).
  if (ops[k] && ops[k].text.startsWith('-v')) return '';
  if (ops[k] && ops[k].text === '--') k++;
  else if (ops[k] && ops[k].text.length > 1 && ops[k].text[0] === '-') return null;
  if (!ops[k]) return null;
  if (producerWord(ops[k]) !== 'lit') return null;
  const fmt = ops[k].text;
  const args = ops.slice(k + 1).map((x) => ({ text: x.text, kind: producerWord(x) }));
  if (args.some((a) => a.kind !== 'lit')) return null;
  let ai = 0;
  let out = '';
  let work = 0;
  const next = () => (ai < args.length ? args[ai++] : undefined);
  // An operand past the output cap is unknown before any conversion reads it (`%d` of 16 million digits built a
  // BigInt first: codex review 9).
  if (fmt.length > PRODUCER_OUT_CAP || args.some((a) => a.text.length > PRODUCER_OUT_CAP)) return null;
  const lit = (a, dflt) => (a === undefined ? dflt : a.text);
  const pad = (s, flags, width) => (width === undefined || s.length >= width ? s
    : flags.includes('-') ? s + ' '.repeat(width - s.length) : ' '.repeat(width - s.length) + s);
  // bash counts width, precision and %c in BYTES: past ASCII a character is several (`%.2s` of `é"` keeps é
  // and drops the quote: codex review 2), so a value holding one is unknown there.
  const wide = (v, width, prec) => (width !== undefined || prec !== undefined) && /[^\x00-\x7f]/.test(v);
  const num = () => { const v = lit(next(), '0'); return v !== null && PRODUCER_INT_RE.test(v) ? Number(v) : null; };
  for (let pass = 0; pass < PRODUCER_PASSES; pass++) {
    const from = ai;
    for (let i = 0; i < fmt.length;) {
      producerBuilt = ++work;
      if (work > PRODUCER_WORK_CAP || out.length > PRODUCER_OUT_CAP) return null;
      const ch = fmt[i];
      if (ch === '\\') { const e = producerEscape(fmt, i, 'fmt'); if (!e) return null; out += e.out; i += e.len; continue; }
      if (ch !== '%') { out += ch; i++; continue; }
      if (fmt[i + 1] === '%') { out += '%'; i += 2; continue; }
      PRODUCER_CONV_RE.lastIndex = i;
      const m = PRODUCER_CONV_RE.exec(fmt);
      if (!m) return null;
      work += m[0].length;
      let flags = m[1];
      let width;
      let prec;
      if (m[2] === '*') { width = num(); if (width === null) return null; if (width < 0) { flags += '-'; width = -width; } }
      else if (m[2] !== undefined) width = Number(m[2]);
      if (m[3] === '*') { prec = num(); if (prec === null) return null; if (prec < 0) prec = undefined; }
      else if (m[3] !== undefined) prec = m[3] === '' ? 0 : Number(m[3]);
      i += m[0].length;
      if ((width || 0) > PRODUCER_OUT_CAP || (prec || 0) > PRODUCER_OUT_CAP) return null;
      work += width || 0;
      producerBuilt = work;
      if (out.length > PRODUCER_OUT_CAP) return null;
      const conv = m[4];
      if (conv === 's') {
        let v = lit(next(), '');
        if (wide(v, width, prec)) return null;
        if (prec !== undefined) v = v.slice(0, prec);
        out += pad(v, flags, width);
      } else if (conv === 'b') {
        const v = lit(next(), '');
        if (v === null) return null;
        const u = producerUnescape(v, 'b');
        if (!u || wide(u.text, width, prec)) return null;
        out += pad(prec === undefined ? u.text : u.text.slice(0, prec), flags, width);
        if (u.stop) return out;
      } else if (conv === 'c') {
        const v = lit(next(), '');
        if (v === null || /[^\x00-\x7f]/.test(v.slice(0, 1))) return null;
        out += pad(v.slice(0, 1) || '\0', flags, width); // an empty one writes a NUL
      } else if (conv === 'q') {
        // bash's own quoting, byte for byte: the text lands inside the format, so another quoting that reads back
        // as the same word alone is not the same script (`git "%q"`: codex review 1).
        const v = lit(next(), '');
        // A flag is unknown: bash 5.3's %#q quotes with single quotes (codex review 13).
        const q = v === null || width !== undefined || prec !== undefined || flags ? null : producerQuote(v);
        if (q === null) return null;
        out += q;
      } else if (conv === 'd' || conv === 'i') {
        const v = lit(next(), '0');
        if (v === null || !PRODUCER_INT_RE.test(v) || flags.replace(/-/g, '') || prec !== undefined) return null;
        // strtoimax: past the 64-bit range bash warns and writes the bound (codex review 4).
        const n = BigInt(v);
        out += pad(String(n > PRODUCER_IMAX ? PRODUCER_IMAX : n < -PRODUCER_IMAX - 1n ? -PRODUCER_IMAX - 1n : n), flags, width);
      } else return null;
    }
    if (out.length > PRODUCER_OUT_CAP) return null;
    if (ai === from || ai >= args.length) return out;
  }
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
    // Names some write recordAssignments does not record as a literal may reach (recordWrites):
    // `poison` by name, `poisonAll` when the write's target is not knowable here. Such a name keeps
    // its literal values AND is also read as unknown (command(), argForms). Never rolled back.
    // `sourced` (judgeHead only): a `source` / `.` ran, so every name is also unknown — but no
    // argument is flagged `written` for it (operator ruling 2026-10-13, open question 1).
    this.poison = new Set();
    // The string holds `=~`, so BASH_REMATCH may be written (implicit).
    this.rematch = false;
    this.poisonAll = false;
    this.refs = new Set();
    this.indirectSeen = false;
    this.ifsAppend = false;
    // Walking an unescaped heredoc reading, bash's (heredocUnescaped), or the raw reading of an
    // unquoted body, HEAD's only (heredocRawOnly): heredocBody.
    this.heredocUnescaped = false;
    this.heredocRawOnly = false;
    // While bash's heredoc chain is walked: each name it assigns, with its value count before the
    // chain (-1: born in it), so the chain is rolled back out of the table in O(its assignments).
    this.journal = null;
    // Walking bash's reading of a body that escapes a `$` as the inner shell's own text (heredocBody).
    this.escInner = false;
    // Values bash's chain assigned, rolled back out of the table: read only where they can make a
    // `${!N}` written (indirectPlain, the closure, the re-walk's laterVars), never by the fill.
    this.chainVars = new Map();
    // The previous walk's final table (extractCommands' re-walk): `${!N}` reads N's later values too.
    this.laterVars = null;
    this.id = ++extractorIds;
    this.sourced = false;
    // Assignment flows: target name -> the names its value reads (`*` an indirect `${!N}`, `IFS` an
    // unquoted expansion). extractCommands closes the written set over them between walks.
    this.flows = new Map();
    // `bash -c 'body' $0 $1 …` argument lists, innermost last; `null` = unknown.
    this.positionals = [];
    // `$NAME` heads being resolved (resolveHead), innermost last: a value naming one of them
    // again (`G='$G x'`) would recurse without end.
    this.resolving = [];
    // Readings of a `$NAME` head whose values name different commands being walked (fillHead): a
    // nested one is declined without readings. `hooksPathText`: the string names core.hooksPath (a
    // stdin producer's extra readings are an overflow then: producerBodies; extractOnce sets it).
    this.mvReading = 0;
    this.isolating = 0;
    this.hooksPathText = false;
    // Scopes whose stdin producer was read as bash's builtin (producerContext; extractOnce), and whether any text
    // walked so far holds a carriage return (the tokenizer reads one as a blank, bash does not: producerContext).
    this.builtinScopes = null;
    this.hasCR = false;
    // Bumped when fillHead's readings put back a poison set they grew: indirectPlain's memo keys on the
    // set's size, which is then no longer only ever growing.
    this.poisonGen = 0;
    this.rjournal = null;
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
    this.wrapped = [];   // wrapperForms; a reading rolled back leaves its entry (an extra refusal at most)
    this.reads = [];
    // pathHints: NAME → { expr, chain, cond } from its latest top-level assignment, or HINT_BAD.
    // hintCtx is the top-level segment being walked (its chain and whether it can dominate).
    this.hints = new Map();
    this.hintCtx = null;
    this.hintChain = 0;
    this.hintClean = true;
    this.hintCompound = 0;
    this.hintRaw = undefined;
    this.hintOffAll = false;
    this.hintInBody = false;
    // ARGUMENT SPLICES: the positional frame the outer shell expands a `bash -c` body with (the
    // caller's, captured before shell() pushes the child's; undefined = the current frame), a one-shot
    // flag that keeps the next body() from pasting (an escaped heredoc tag, a heredoc chain), the
    // pasted readings left this extraction, and the scopes whose body made too many readings.
    this.pasteFrame = undefined;
    this.envRest = undefined;
    this.pasteCtl = false;
    this.seq = 0;
    this.pasteFrames = new Map();
    this.assignDefaults = new Map();
    this.provNext = null;
    this.walkProv = null;
    this.exactCmd = false;
    this.soleCmd = false;
    this.flatLast = -1;
    this.oddRaw = false;
    this.pasteOff = false;
    this.pasteBudget = PASTE_BUDGET;
    this.pasteBytes = PASTE_TOTAL;
    this.pasteWork = PASTE_WORK_TOTAL;
    this.pasteRecords = PASTE_RECORDS;
    this.pasteGuard = PASTE_GUARD;
    this.sidePaste = PASTE_BUDGETS.map((k) => this[k] >> 2);
    this.onSide = false;
    this.overflow = [];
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

  // `${N:=w}` candidates (assignDefaults) are taken back with a reading's values, as the table is.
  defaultsMark() { return new Map([...this.assignDefaults].map(([k, v]) => [k, v.length])); }
  defaultsRestore(mark) {
    for (const [k, v] of [...this.assignDefaults]) { if (!mark.has(k)) this.assignDefaults.delete(k); else v.length = mark.get(k); }
  }

  // The values appended to each name since `mark` (varsMark).
  appended(mark) {
    const out = new Map();
    for (const [k, v] of this.vars) { const from = mark.has(k) ? mark.get(k) : 0; if (v.length > from) out.set(k, v.slice(from)); }
    return out;
  }

  varsRestore(mark) {
    for (const [k, v] of [...this.vars]) {
      if (!mark.has(k)) this.vars.delete(k);
      // A cut-back list gets a new generation: a memo of its values (writerMemo) is rebuilt, since
      // the list may grow back to the same length with other values.
      else if (v.length > mark.get(k)) {
        v.length = mark.get(k);
        v.gen = (v.gen || 0) + 1;
        (v.cuts || (v.cuts = [])).push({ gen: v.gen, len: v.length });
      }
    }
  }

  // fillHead's readings journal (`rjournal`, set only while a multi-valued head's readings run): what
  // they change in the variable table, the `${N:=w}` candidates, the PATH HINTS table, the assignment
  // flows and the poison set, each noted once with its value before, so rjournalRestore puts the
  // state back in O(changes) — a snapshot of every table per use was names x uses (pass 7: 22 KB took
  // 3-5 s).
  rjNote(kind, name, table) {
    const j = this.rjournal;
    if (!j || j[kind].has(name)) return;
    const v = table.get(name);
    j[kind].set(name, kind === 'vars' || kind === 'defaults' ? (v ? v.length : -1) : (table.has(name) ? v : RJ_ABSENT));
  }
  poisonAdd(name) {
    if (this.rjournal && !this.poison.has(name)) this.rjournal.poison.push(name);
    this.poison.add(name);
  }
  hintSet(name, v) { this.rjNote('hints', name, this.hints); this.hints.set(name, v); }
  flowSet(name, v) { this.rjNote('flows', name, this.flows); this.flows.set(name, v); }
  // Run a reading that only adds records: everything above is put back after it (rjNote).
  isolated(run) {
    const scalars = [this.hintCtx, this.hintChain, this.hintClean, this.hintCompound, this.hintList, this.poisonAll, this.sourced];
    const j = { vars: new Map(), defaults: new Map(), hints: new Map(), flows: new Map(), poison: [] };
    const outerJ = this.rjournal;
    this.rjournal = j;
    this.isolating++;
    try { run(); } finally {
      this.isolating--;
      // The enclosing journal comes back (a sourced script's, SOURCED STDIN): nulling it let a later
      // assignment there escape its rollback (codex review 3 of C3).
      this.rjournal = outerJ;
      this.rjournalRestore(j);
      [this.hintCtx, this.hintChain, this.hintClean, this.hintCompound, this.hintList, this.poisonAll, this.sourced] = scalars;
    }
  }

  rjournalRestore(j) {
    for (const [k, len] of j.vars) {
      const v = this.vars.get(k);
      if (!v) continue;
      if (len < 0) { this.vars.delete(k); continue; }
      if (v.length > len) {
        v.length = len;
        v.gen = (v.gen || 0) + 1;
        (v.cuts || (v.cuts = [])).push({ gen: v.gen, len });
      }
    }
    for (const [k, len] of j.defaults) {
      const v = this.assignDefaults.get(k);
      if (!v) continue;
      if (len < 0) this.assignDefaults.delete(k); else v.length = len;
    }
    for (const [k, v] of j.hints) { if (v === RJ_ABSENT) this.hints.delete(k); else this.hints.set(k, v); }
    for (const [k, v] of j.flows) { if (v === RJ_ABSENT) this.flows.delete(k); else this.flows.set(k, v); }
    for (const k of j.poison) this.poison.delete(k);
    if (j.poison.length) this.poisonGen++;
  }

  // `lit`: the assignment word held no expanding `$` (`G='x $Y'`), so a `$` in the value is text.
  // `glob`: the value is a pattern bash replaced by the names it matches (PATHNAME EXPANSION: a loop over one).
  assign(name, text, subs, lit, glob = false) {
    if (this.journal && !this.journal.has(name)) this.journal.set(name, this.vars.has(name) ? this.vars.get(name).length : -1);
    this.rjNote('vars', name, this.vars);
    if (!this.vars.has(name)) this.vars.set(name, []);
    this.vars.get(name).push(glob ? { text, subs: subs || [], lit: !!lit, seq: this.seq++, glob: true } : { text, subs: subs || [], lit: !!lit, seq: this.seq++ });
  }

  // Roll bash's heredoc chain back out of the table (heredocBody): each journalled name is cut back
  // to its count before the chain — as varsRestore does, a cut list gets a new generation — and the
  // values cut keep reaching the indirect analysis through chainVars.
  journalRestore(journal) {
    for (const [k, len] of journal) {
      const v = this.vars.get(k);
      if (!v || v.length <= Math.max(len, 0)) { if (v && len < 0 && !v.length) this.vars.delete(k); continue; }
      const cut = v.slice(Math.max(len, 0));
      if (!this.chainVars.has(k)) this.chainVars.set(k, []);
      this.chainVars.get(k).push(...cut);
      if (len < 0) { this.vars.delete(k); continue; }
      v.length = len;
      v.gen = (v.gen || 0) + 1;
      (v.cuts || (v.cuts = [])).push({ gen: v.gen, len });
    }
  }

  // A name an unmodelled write may reach. A poisoned IFS changes how every unquoted value splits.
  poisoned(name) { return this.sourced || this.written(name); }

  // A name a recognised unmodelled write may reach — everything poisoned() covers except a
  // `source`: the git guard judges an argument reading one as a possible option (`written`).
  written(name) { return this.poisonAll || this.poison.has(name) || this.poison.has('IFS') || this.implicit(name); }

  implicit(name) { return name === '_' || (name === 'BASH_REMATCH' && this.rematch); }

  // `${!N}` names only plain names that are neither written nor implicit.
  indirectPlain(n) {
    // N's values here and, on a re-walk, everywhere the previous walk saw (a later or loop-back
    // `N=_` reaches an earlier `${!N}`). Linear: each value list keeps a summary (nameSummary) and its
    // answer is cached until the written set grows; P34 rescanned both lists at every use (12,000
    // values x 3,000 uses took 3.4 s and the scope guard dropped the extraction).
    if (this.poisonAll || this.poison.has('IFS')) return false;
    const sums = [nameSummary(this.vars.get(n)), nameSummary(this.chainVars.get(n)), this.laterVars && nameSummary(this.laterVars.get(n))].filter((x) => x && x.n);
    if (!sums.length || sums.some((x) => x.bad !== Infinity)) return false;
    const key = `${this.id}:${this.poisonGen}:${this.poison.size}:${this.rematch ? 1 : 0}`;
    for (const x of sums) {
      if (x.key !== key || x.keyNames !== x.names.size) {
        x.key = key;
        x.keyNames = x.names.size;
        x.res = this.implicit('_') && x.names.has('_') || (this.rematch && x.names.has('BASH_REMATCH')) ||
          (x.names.size < this.poison.size ? [...x.names.keys()].some((t) => this.poison.has(t)) : [...this.poison].some((t) => x.names.has(t)));
      }
      if (x.res) return false;
    }
    return true;
  }

  // argForms' unknown form: a word reading a poisoned name, or one only readsWritten's wider scan
  // finds (`${F#x}` after `read F`).
  readsAny(x) { return this.readsPoisoned(x) || this.readsWritten(x); }

  // Every write recordAssignments does not record as a literal value, in this command's words.
  // Whether the words written before a head (`env`, `command -p`, `X=1`, `time`) still let a
  // builtin run in this shell: recordWrites' own wrapper rules, on a stand-in head.
  runsBuiltin(prefix) { return !prefix.length || this.recordWrites(prefix.concat(PROBE_WORD), true) === true; }

  // probe: return whether the words reach a command a builtin could be (the last word), writing
  // nothing new (runsBuiltin).
  recordWrites(words, probe = false) {
    // A word holding no live expansion (or text taken from a value: `literal`) names nothing dynamic. A pattern
    // (PATHNAME EXPANSION) keeps its reading as written here: `read -a F[0]` writes no F whatever it matches.
    const literal = (x) => !!x.literal || (!(x.subs || []).length && !x.expBare && !x.expDouble && !x.braceUnknown);
    for (const x of words) this.recordDefaults(x);
    let i = 0;
    while (i < words.length && LEADING_KEYWORDS.has(words[i].text) && words[i].text !== 'coproc') i++;
    if (words[i] && words[i].text === 'coproc') {
      const n = words[i + 1];
      if (n && /^[A-Za-z_][A-Za-z0-9_]*$/.test(n.text) && words.length > i + 2) { this.poisonAdd(n.text); this.poisonAdd(`${n.text}_PID`); }
      else this.poisonAdd('COPROC');
      return;
    }
    // An array element assignment (`G[0]=x`) is a write the table does not model.
    const isAssign = (x) => {
      // `F+=x` appends: the table records only the operand, never the joined value (`F=--; F+=hard`).
      const ap = /^([A-Za-z_][A-Za-z0-9_]*)\+=/.exec(x.text);
      if (ap) this.poisonAdd(ap[1]);
      if (ASSIGNMENT_SPLIT_RE.test(x.text)) return true;
      const m = ELEMENT_ASSIGN_RE.exec(x.text);
      if (m) this.poisonAdd(m[1]);
      return !!m;
    };
    // `wrapped`: a time / command / builtin prefix. recordAssignments reads no assignment behind
    // one (a literal there could teach the table an IFS), so every name written behind it is
    // marked here instead — `time export G=$F`, `command declare G=x`, `time G=x`, `time for G in`.
    let wrapped = false;
    // A word known only at run time skipped after command / builtin: it may be the command itself.
    let dyn = false;
    let timed = false;
    let tail = i;
    for (;;) {
      // Assignment prefixes after a wrapper (`time X=1 read F`) are skipped as before it.
      tail = i;
      while (i < words.length && isAssign(words[i])) i++;
      const t = words[i] && words[i].text;
      // After an assignment prefix, or quoted (`"time"`), `time` is the binary, which cannot run a
      // builtin (`X=1 time read F`). An escaped `\time` is not visible here: it counts (stated).
      if (t === 'time' && (i > tail || words[i].quoted !== 'none')) return;
      if (t === 'command' || t === 'builtin') {
        i++;
        // A word skipped below as known only at run time may be the command itself (eval, read), so
        // once one is, what would otherwise run nothing is that command's words: every name, and a
        // probe answers that a builtin may run (`command "$O" -r F`, `command "$O" X=1 read F` and
        // `command "$O" time read F` write F when O is read or eval; P35 returned on the literal).
        const none = () => { if (!dyn) return undefined; if (probe) return true; this.poisonAll = true; return undefined; };
        // Options in any order up to the command word. A word known only at run time that may be an
        // option (`command -p -"$O"`, `command "$O"` with O=-p) is skipped, so the write still counts
        // (fail closed; it may also be -v, which runs nothing).
        for (; i < words.length; i++) {
          const o = words[i];
          if (o.text === '--') { i++; break; }
          if (!literal(o)) { if (/^[-$`]/.test(o.text)) { dyn = true; continue; } break; }
          if (!/^-./.test(o.text)) break;
          // builtin takes no option but `--`; command only -p / -v / -V (`command -v read F` looks
          // read up). Anything else runs nothing.
          if (t === 'builtin' || !/^-[pvV]+$/.test(o.text) || /[vV]/.test(o.text)) return none();
        }
        // After command / builtin, `time` is the binary, which cannot run a builtin, and a NAME=x
        // word is the command's name (`command X=1 read F` runs nothing of the shell's).
        if (words[i] && words[i].text === 'time') return none();
        if (words[i] && (ASSIGNMENT_SPLIT_RE.test(words[i].text) || ELEMENT_ASSIGN_RE.test(words[i].text))) return none();
        // The command word itself known only at run time (`command -- "$O"`): it may be eval.
        if (words[i] && !literal(words[i])) dyn = true;
        wrapped = true; timed = false;
        continue;
      }
      // `time [-p] [--] ! cmd`: the negation changes the status, never the write.
      if (t === 'time') {
        i++;
        while (i < words.length && /^-[p]+$|^--$/.test(words[i].text)) i++;
        while (i < words.length && words[i].text === '!') i++;
        wrapped = true; timed = true;
        continue;
      }
      break;
    }
    const w = words.slice(i);
    // Every word after command / builtin known only at run time (`command $E $A`): the same rule.
    if (dyn && !probe && !w.length) { this.poisonAll = true; return; }
    if (!w.length) {
      // `time G=x`: assignments alone behind time are made in this shell.
      if (timed) for (const x of words.slice(tail)) { const m = ASSIGNMENT_SPLIT_RE.exec(x.text); if (m) this.poisonAdd(m[1]); }
      return;
    }
    const head = w[0].text;
    if (probe) return w[0] === PROBE_WORD;
    // `command "$O" eval 'read F'`, `command $E 'read F'` (E=eval): the skipped word may name eval or
    // any builtin, and the walk cannot see past it: every name.
    if (dyn) { this.poisonAll = true; return; }
    // Bash's reading of a body that escapes a `$`: a `${...}` head the fill does not read (`${!N}`,
    // `${W%x}`; a plain `${W}` it scans) is text the outer shell splices in and bash runs, which
    // scanWrites cannot walk: every name (fail closed, fresh-context-14).
    if (this.inner && this.escInner && !literal(w[0]) && w[0].text.startsWith('${') && !HEAD_REF_RE.test(w[0].text)) { this.poisonAll = true; return; }
    // A head a write reached may be any builtin (`read R <<< read; $R F`; eval too): every name.
    // readsWritten: operators and `${!N}` too (`${R#x} F`, `"${!N}" F`), and a written IFS only where
    // the head is unquoted (`"$R" ok` after `read IFS` names one command).
    if (!literal(w[0]) && this.readsWritten(w[0])) { this.poisonAll = true; return; }
    const args = w.slice(1);
    // The base of a name validName accepts.
    const NAME_RE = /^([A-Za-z_][A-Za-z0-9_]*)(\[.+\])?$/s;
    let named = false;
    const target = (x) => {
      if (!x) return;
      named = true;
      if (!literal(x)) { this.poisonAll = true; return; }
      if (validName(x.text)) this.poisonAdd(NAME_RE.exec(x.text)[1]);
    };
    // Option words, then operands; a value flag takes the rest of its cluster or the next word
    // (kept in `vals`, the last one per flag, and in `every`, all of them).
    // `known`: every option letter the builtin takes (bash 5.2 plus 5.3's read -E). Any other
    // literal letter is an error before anything is assigned (`read -z F`): `invalid`.
    const vals = {};
    const every = {};
    let invalid = false;
    const operands = (valueFlags, nameFlags, known) => {
      let k = 0;
      for (; k < args.length; k++) {
        const t = args[k].text;
        if (t === '--') { k++; break; }
        if (!/^-./.test(t)) break;
        if (!literal(args[k])) { this.poisonAll = true; return []; }
        for (let c = 1; c < t.length; c++) {
          const f = t[c];
          if (known !== undefined && !known.includes(f)) { invalid = true; return []; }
          if (valueFlags.includes(f) || nameFlags.includes(f)) {
            const val = c + 1 < t.length ? { text: t.slice(c + 1) } : args[++k];
            // A value flag with nothing after it is a usage error (`read -a F -n`): nothing assigned.
            if (val === undefined) { invalid = true; return []; }
            vals[f] = val;
            (every[f] = every[f] || []).push(val);
            if (nameFlags.includes(f)) target(val);
            break;
          }
        }
      }
      return args.slice(k);
    };
    switch (head) {
      // REPLY / MAPFILE are written only when no name is given. With `-a` (only the last one is
      // written) the name operands are ignored: `read -a A F` leaves F alone.
      // A literal zero timeout (`-t 0`, `-t0`, `-t 0.0`) only tests for input: nothing is assigned.
      // The whole option list is read before any target is marked (`read -t0 -a F`).
      case 'read': {
        const ops = operands('dinNptua', '', 'adeEinNprstu');
        if (invalid) return;
        if (vals.t && literal(vals.t) && /^[+-]?(?:0+\.?0*|\.0+)$/.test(vals.t.text)) return;
        // Names are assigned in order and the first invalid literal name stops the rest
        // (`read A 1bad F` writes A only); a name known only at run time counts (fail closed).
        // bash checks the FIRST name operand before reading (`read -a F 1bad` assigns nothing), and an
        // `-a` array must be a plain identifier (`read -a F[0]` assigns nothing); an earlier `-a` is
        // never checked (`read -a BAD[0] -a F` writes F).
        const ok = (x) => !literal(x) || validName(x.text);
        const plain = (x) => !literal(x) || /^[A-Za-z_][A-Za-z0-9_]*$/.test(x.text);
        if (ops[0] && !ok(ops[0])) return;
        if (vals.a) { if (plain(vals.a)) target(vals.a); return; }
        for (const x of ops) { if (!ok(x)) break; target(x); }
        if (!ops.length) this.poisonAdd('REPLY');
        return;
      }
      // `time for G in …` / `time select G in …`: the loop variable, behind a wrapper.
      case 'for': case 'select':
        if (wrapped && args[0] && /^[A-Za-z_][A-Za-z0-9_]*$/.test(args[0].text)) this.poisonAdd(args[0].text);
        return;
      // A `-C` callback is code bash runs in this shell and the walk does not read (brief
      // 2026-10-13-extractor-data-slots-bash-runs-as-code): like an opaque eval body, it may write
      // any name.
      case 'mapfile': case 'readarray': {
        const ops = operands('dnOsuCc', '', 'dnOstuCc');
        if (invalid) return;
        // The array must be a plain identifier (`mapfile F[0]` assigns nothing).
        if (ops[0] && literal(ops[0]) && !/^[A-Za-z_][A-Za-z0-9_]*$/.test(ops[0].text)) return;
        target(ops[0]);
        if (!named) this.poisonAdd('MAPFILE');
        if (every.C) this.poisonAll = true;
        return;
      }
      // The whole option list is read before `-v` is credited (`printf -v F -x` assigns nothing).
      // A first word that STARTS with an expansion may be `-v` or `-vNAME` (`printf "$O" F …`,
      // `${O}F`): it may write any name. One starting with literal text is a format, never an option.
      case 'printf':
        if (args[0] && !literal(args[0]) && /^[$`]/.test(args[0].text)) { this.poisonAll = true; return; }
        // No format operand is a usage error (`printf -v F`): nothing is assigned.
        {
          const ops = operands('v', '', 'v');
          // Only the LAST -v binds (`printf -v F -v G` writes G alone), but every -v is checked as it
          // is read: one invalid literal name assigns nothing (`printf -v 1bad -v F`, `-v F -v 'X[]'`).
          const bad = (every.v || []).some((x) => literal(x) && !validName(x.text));
          if (!invalid && !bad && ops.length && vals.v) target(vals.v);
        }
        return;
      case 'getopts': {
        // `getopts -- optstring name`: a leading `--` ends getopts' own options.
        const g = args[0] && args[0].text === '--' ? args.slice(1) : args;
        this.poisonAdd('OPTARG'); this.poisonAdd('OPTIND');
        // getopts takes a plain identifier only (`getopts h 'F[0]'` assigns nothing to F).
        if (!(g[1] && literal(g[1]) && !/^[A-Za-z_][A-Za-z0-9_]*$/.test(g[1].text))) target(g[1]);
        return;
      }
      // The whole option list is read before `-p` is credited (`wait -z -p F` assigns nothing), and
      // only the last -p binds (`wait -p F -p G` writes G alone).
      case 'wait':
        operands('p', '', 'fnp');
        if (!invalid && vals.p) target(vals.p);
        return;
      // Options end at `--` or the first operand (`unset F -f` unsets F; `-f` is an operand).
      case 'unset': {
        let k = 0;
        for (; k < args.length; k++) {
          const t = args[k].text;
          if (t === '--') { k++; break; }
          if (!/^-./.test(t)) break;
          if (!literal(args[k])) { this.poisonAll = true; return; }
          // -f names functions; a letter unset does not take is an error (`unset -z F`).
          if (t.includes('f') || /[^fvn]/.test(t.slice(1))) return;
        }
        for (const x of args.slice(k)) if (!/^-/.test(x.text)) target(x);
        return;
      }
      case 'let':
        for (const x of args) {
          if (!literal(x)) { this.poisonAll = true; continue; }
          // An array element target keeps its base name (`let 'F[0]=0'`, `F[0==1]=0`, `F[A[B[0]]]++`):
          // subscripts are removed in ONE linear scan with a depth count, at any depth, never
          // evaluated (a name inside one is only read), then the targets are matched. (P22 removed
          // the innermost brackets once per level: quadratic, past the scope guard's 2 s budget.)
          let e = '';
          let depth = 0;
          for (const ch of x.text) {
            if (ch === '[') depth++;
            else if (ch === ']' && depth > 0) depth--;
            else if (depth === 0) e += ch;
          }
          for (const m of e.matchAll(/([A-Za-z_][A-Za-z0-9_]*)\s*(?:[-+*\/%&|^]|<<|>>)?=(?!=)|(?:\+\+|--)\s*([A-Za-z_][A-Za-z0-9_]*)|([A-Za-z_][A-Za-z0-9_]*)\s*(?:\+\+|--)/g)) this.poisonAdd(m[1] || m[2] || m[3]);
        }
        return;
      case 'declare': case 'typeset': case 'local': case 'export': case 'readonly': {
        // Options end at `--` or the first operand (`declare -n -- R=F -p`: `-p` is an operand,
        // an invalid name, and R is still a nameref).
        let e = 0;
        while (e < args.length && /^[-+]./.test(args[e].text) && args[e].text !== '--') e++;
        // An option word known only at run time may be -n (a nameref to any name) or -l / -u.
        if (args.slice(0, e).some((x) => !literal(x))) { this.poisonAll = true; return; }
        // A letter the builtin does not take refuses the whole command before any operand
        // (`declare -z -n R=F`, bash 5.2: declare / typeset / local take acfgilnprtuxAFGI with - or
        // +, export / readonly take afnpA, and a `+` word is their operand, an invalid name).
        const exp = head === 'export' || head === 'readonly';
        const letters = exp ? 'afnpA' : 'acfgilnprtuxAFGI';
        if (args.slice(0, e).some((x) => (exp ? /^-/ : /^[-+]/).test(x.text) && [...x.text.slice(1)].some((c) => !letters.includes(c)))) return;
        const opts = args.slice(0, e).filter((x) => /^-/.test(x.text)).map((x) => x.text.slice(1)).join('');
        // A `+X` turns X off whatever the order (`declare -n +n R=F`, `declare +n -n R=F`: no nameref).
        const off = exp ? '' : args.slice(0, e).filter((x) => /^\+/.test(x.text)).map((x) => x.text.slice(1)).join('');
        const on = (c) => opts.includes(c) && !off.includes(c);
        const ops = args.slice(args[e] && args[e].text === '--' ? e + 1 : e);
        // -p displays and -f / -F name functions: no variable is written.
        if (/[pfF]/.test(opts)) return;
        // readonly's -n, like export's, removes the attribute: never a nameref (`readonly -n R=F`).
        const nameref = !exp && on('n');
        // -l / -u / -i transform every later assignment's value.
        const transform = ['l', 'u', 'i'].some(on);
        for (const x of ops) {
          // An operand spelled like an option is an invalid name: bash writes nothing for it.
          if (/^[-+]/.test(x.text)) continue;
          const e = ELEMENT_ASSIGN_RE.exec(x.text);
          if (e) { this.poisonAdd(e[1]); continue; }
          const m = ASSIGNMENT_SPLIT_RE.exec(x.text);
          if (m && /^[A-Za-z_][A-Za-z0-9_]*\+=/.test(x.text)) this.poisonAdd(m[1]);
          if (!m && !/^[A-Za-z_][A-Za-z0-9_]*$/.test(x.text)) { if (!literal(x)) this.poisonAll = true; continue; }
          const name = m ? m[1] : x.text;
          if (transform || (wrapped && m)) this.poisonAdd(name);
          if (!nameref) continue;
          this.poisonAdd(name);
          // The target: a literal name (or element) is poisoned; none yet, or one known only at
          // run time, can be any name.
          const tm = m && literal(x) ? NAME_RE.exec(m[2]) : null;
          if (tm) this.poisonAdd(tm[1]); else this.poisonAll = true;
        }
        return;
      }
      // A sourced file can set any name. The git guard (judgeHead) reads every name as also unknown
      // after one; the library default keeps the 2026-10-07 file residual (operator ruling F3,
      // 2026-10-13: 75 deny refusals in 60 days on skill scripts that source a helper, 0 guard moves).
      case 'source': case '.': if (this.opts.judgeHead) this.sourced = true; return;
      case 'enable': if (args.some((x) => /^-[A-Za-z]*f/.test(x.text))) this.poisonAll = true; return;
      case 'cd': case 'pushd': case 'popd': for (const n of ['PWD', 'OLDPWD', 'DIRSTACK']) this.poisonAdd(n); return;
      default:
    }
  }

  // Every name word x's value reads, as a flow into target (extractCommands' closure).
  recordFlow(target, x) {
    if (!x || x.literal || !(x.expBare || x.expDouble)) return;
    if (x.quoted === 'single' && !mixedExpansion(x)) return;
    const re = /\$\{(#?)(!?)([A-Za-z_][A-Za-z0-9_]*)|\$([A-Za-z_][A-Za-z0-9_]*)/g;
    const src = this.flows.get(target) || new Set();
    let m;
    while ((m = re.exec(x.text))) {
      if (m[1]) continue;
      if (!m[2]) { src.add(m[3] || m[4]); continue; }
      // `${!N}`: any name once anything is written ('*'), and each name N's literal values give
      // (`N=_; G=${!N}` reads `$_`).
      // One `!N` source, resolved through N's summary in close() (never N's names copied per use).
      src.add('*');
      src.add(`!${m[3]}`);
      // An N that is not plain names can name anything: the target is written.
      const sums = [nameSummary(this.vars.get(m[3])), nameSummary(this.chainVars.get(m[3])), this.laterVars && nameSummary(this.laterVars.get(m[3]))].filter((x) => x && x.n);
      if (!sums.length || sums.some((x) => x.bad !== Infinity)) this.poisonAdd(target);
    }
    if (x.expBare) src.add('IFS');
    if (src.size) this.flowSet(target, src);
  }

  // `${N:=…}` / `${N=…}` in a word assign N in this shell — an argument, and also a redirect or
  // here-string target (`read X <<< "${F:=--hard}"`, walkSegments).
  recordDefaults(x) {
    if (!x || x.literal || (!(x.subs || []).length && !x.expBare && !x.expDouble)) return;
    for (const m of x.text.matchAll(/\$\{([A-Za-z_][A-Za-z0-9_]*):?=/g)) this.poisonAdd(m[1]);
    // ARGUMENT SPLICES: w is a candidate value of N for a later pasted reading, beside the unknown one
    // (pass 8, F4.1; the default is literal text in the command).
    // An unquoted word's operand goes through quote removal (`${X:='a; b'}` assigns `a; b`); one holding
    // no `$` or backtick is a literal value, else it is read as written.
    // Inside double quotes the operand's quotes are text, and only a backslash before `"`, `\`, `$` or a
    // backtick escapes (pass 9, F4.1).
    if (!(x.subs || []).length && x.quoted === 'double') for (const r of scanRefs(x.text, false)) if (r.op === ':=' || r.op === '=') {
      this.rjNote('defaults', r.name, this.assignDefaults);
      if (!this.assignDefaults.has(r.name)) this.assignDefaults.set(r.name, []);
      const lit = !/[$`]/.test(r.dflt);
      this.assignDefaults.get(r.name).push({ lit, text: lit ? r.dflt.replace(/\\([$`"\\])/g, '$1') : r.dflt, seq: this.seq++ });
    }
    if (!(x.subs || []).length && x.quoted === 'none') for (const r of scanRefs(x.text, false)) if (r.op === ':=' || r.op === '=') {
      this.rjNote('defaults', r.name, this.assignDefaults);
      if (!this.assignDefaults.has(r.name)) this.assignDefaults.set(r.name, []);
      const lit = !/[$`]/.test(r.dflt);
      const text = lit ? r.dflt.replace(/'([^']*)'|"((?:[^"\\]|\\.)*)"|\\(.)/g, (_, a, b, c) => (a !== undefined ? a : b !== undefined ? b.replace(/\\([$`"\\])/g, '$1') : c)) : r.dflt;
      this.assignDefaults.get(r.name).push({ lit, text, seq: this.seq++ });
    }
    if (/\$\{![A-Za-z_][A-Za-z0-9_]*:?=/.test(x.text)) this.poisonAll = true;
  }

  // Whether a word reads a name an unmodelled write may reach (argForms' unknown reading);
  // readsWritten: one a recognised write (not only a `source`) may reach.
  // A written IFS changes how an UNQUOTED expansion splits, never a quoted one (`"$F"` after
  // `read IFS` is still F's literal value).
  readsPoisoned(x) {
    const ifs = !!x.expBare && this.poison.has('IFS');
    return this.readsName(x, (n) => this.sourced || this.poisonAll || this.poison.has(n) || ifs || this.implicit(n));
  }

  // Every live reference counts here, operators and elements included (`${F#x}`, `${F:?m}`,
  // `${F[0]}`, which can all pass the written value through); a length `${#F}` cannot. An
  // indirect `${!N}` reads a name known only at run time: written when any write was recorded;
  // `${F:+w}` yields w and `${F@Q}` quoted text, never F's value. A
  // written IFS reaches only an unquoted expansion. A word with no live expansion (`\$F`) reads
  // nothing. Residual (brief 2026-11-05-extractor-false-refusals-quoting-positions-could-clear): a mixed-quote
  // word's literal `'$F'` beside a live `$G` is still read as a reference to F.
  // `taint` (an assignment's or loop list's value): every live reference counts, the exemptions
  // below included — `G=${F@Q}` keeps one value that a later unquoted `$G` splits.
  readsWritten(x, taint) {
    if (x.literal || !(x.expBare || x.expDouble)) return false;
    if (x.quoted === 'single' && !mixedExpansion(x)) return false;
    const ifs = !!x.expBare && this.poison.has('IFS');
    const re = /\$\{(#?)(!?)([A-Za-z_][A-Za-z0-9_]*)|\$([A-Za-z_][A-Za-z0-9_]*)/g;
    let m;
    while ((m = re.exec(x.text))) {
      if (m[1]) continue;
      // `${!F@}` / `${!F*}` list variable NAMES (never starting with `-`); `${!N}` reads one.
      if (m[2]) {
        if (/^[@*]\}/.test(x.text.slice(re.lastIndex))) continue;
        if (this.poisonAll || ifs || this.poison.size) return true;
        // Written unless every literal value of N is a plain name neither written nor implicit: an N
        // with no literal value, or one holding a subscript, an expansion or a substitution
        // (`N='_[0]'`, `N=$M`), can name anything (`N=_; git reset ${!N}` reads `$_`).
        if (!this.indirectPlain(m[3])) return true;
        continue;
      }
      const n = m[3] || m[4];
      // `${F:+w}` / `${F+w}` yield w (scanned on its own), never F's value; `${F@a}` yields
      // attribute letters. In a word with no unquoted expansion, `${F@Q}`, `@K`, `@A` yield quoted
      // text or a declare command, never an option; unquoted, their fields split (`'x --force y'`).
      const rest = x.text.slice(re.lastIndex);
      if (!taint && m[3] && (/^(?::?\+|@a\})/.test(rest) || (!x.expBare && /^@[QKA]\}/.test(rest)))) continue;
      if (this.poisonAll || ifs || this.poison.has(n) || this.implicit(n)) return true;
    }
    return false;
  }

  readsName(x, test) {
    if (x.literal || x.quoted === 'single' && !mixedExpansion(x)) return false;
    if (!x.text.includes('$')) return false;
    const re = new RegExp(REF_RE.source, 'g');
    let m;
    while ((m = re.exec(x.text))) if (test(m[1] || m[4])) return true;
    return false;
  }

  recordAssignments(words) {
    if (words.length && words[0].generated) return;
    // A head taken from a value behind a wrapper that runs no builtin (`env $R F`): fillHead /
    // resolveHead marked it, and its writes are not this shell's.
    if (!(words.length && words[0].noWrite)) this.recordWrites(words);
    let i = 0;
    while (i < words.length && LEADING_KEYWORDS.has(words[i].text)) i++;
    const w0 = words[i];
    if (w0 && (w0.text === 'for' || w0.text === 'select') && words[i + 2] && words[i + 2].text === 'in' &&
        /^[A-Za-z_][A-Za-z0-9_]*$/.test(words[i + 1].text)) {
      // Each list word as the loop sees it: `for f in "$@"` takes the positionals.
      for (const v of words.slice(i + 3)) {
        if (this.readsWritten(v, true)) this.poisonAdd(words[i + 1].text);
        this.recordFlow(words[i + 1].text, v);
        if (this.opts.pathHints) this.hintSet(words[i + 1].text, HINT_BAD);
        for (const a of this.expandWord(v)) {
          // A default's reading (A′) is not a loop value: the variable already holds an unknown one.
          if (a.read) continue;
          // PATHNAME EXPANSION: a list word bash may glob gives each file it matches. The loop variable holds the
          // pattern (the key-read guard judges `for f in $S/*; do cat "$f"` by it, as before) marked `glob`, so every
          // use of it, quoted or not, is unknown with that pattern as its text: `for x in --har?; do git reset "$x"`.
          if (a.glob) {
            for (const part of a.parts) this.assign(words[i + 1].text, part, v.subs, !v.expBare && !v.expDouble, true);
            continue;
          }
          if (a.unknown) this.assign(words[i + 1].text, v.text, ['?']);
          else for (const part of a.parts) this.assign(words[i + 1].text, part, v.subs, !v.expBare && !v.expDouble);
        }
      }
      return;
    }
    const first = i;
    // `braceArg`: an assignment-shaped word bash runs as a command name or argument (braceWords).
    while (i < words.length && ASSIGNMENT_SPLIT_RE.test(words[i].text) && !words[i].braceArg) i++;
    // `NAME=x cmd` sets NAME in cmd's environment only, not in this shell.
    if (i === words.length) {
      for (let k = first; k < i; k++) {
        const m = ASSIGNMENT_SPLIT_RE.exec(words[k].text);
        this.assign(m[1], m[2], words[k].subs, !words[k].expBare && !words[k].expDouble);
        if (this.opts.pathHints) this.hintAssign(m[1], words[k]);
        // A name assigned from a written one is written too (`G=$F` after `read F`).
        if (this.readsWritten(words[k], true)) this.poisonAdd(m[1]);
        this.recordFlow(m[1], words[k]);
      }
    }
    if (i < words.length && DECLARE_COMMANDS.has(words[i].text)) {
      for (const v of words.slice(i + 1)) {
        const m = ASSIGNMENT_SPLIT_RE.exec(v.text);
        // A brace word not knowable here (BRACE EXPANSION) assigns an unknown value, plus each value its other
        // reading names (`braceAlt`); so does a pattern (PATHNAME EXPANSION: bash globs a declaration's operand).
        if (m && expUnknown(v)) {
          this.assign(m[1], m[2], ['?']);
          for (const a of v.braceAlt || []) { const n = ASSIGNMENT_SPLIT_RE.exec(a); if (n) this.assign(n[1], n[2], v.subs, !v.expBare && !v.expDouble); }
        } else if (m) this.assign(m[1], m[2], v.subs, !v.expBare && !v.expDouble);
        if (m && this.opts.pathHints) this.hintSet(m[1], HINT_BAD);
        if (m && this.readsWritten(v, true)) this.poisonAdd(m[1]);
        if (m) this.recordFlow(m[1], v);
      }
    }
  }

  // readTargets: an input redirect target whose value a reference fills in. Only a value that is ONE word
  // names a file: bash refuses a redirect whose target expands to several (ambiguous redirect) and opens
  // nothing, so such an alternative adds no record.
  readRecord(op, tg) {
    const vals = [...new Set(this.expandWord(tg).filter((a) => a.changed && a.parts.length === 1).map((a) => a.parts[0]))];
    if (vals.length) this.reads.push({ op, scope: this.scope, src: tg.text, vals });
  }

  // altValues: `${N+w}` gives w when N is set, `${N:+w}` when N is set and non-empty, else ''. A name this
  // string never assigns may be either, so both values; so may a positional.
  altRefValues(name, op, alt) {
    const vals = /^[0-9@*]$/.test(name) ? null : this.vars.get(name);
    if (!vals || !vals.length) return [alt, ''];
    if (vals.some((v) => v.subs.length)) return null;
    return [...new Set(vals.map((v) => (op === ':+' && v.text === '' ? '' : alt)))];
  }

  // Every same-string value of a reference, or null when one is not knowable here.
  refValues(name, op, dflt) {
    if (op && op.endsWith('+')) return this.altRefValues(name, op, dflt);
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

  // PATH HINTS: the top-level segment about to be walked. A `;`, newline or `&` before it starts a
  // new chain whose first command always runs; `&&` continues the chain (a later command in it runs
  // only if the earlier ones did); `||`, a pipe or a paren starts a chain nothing in it dominates.
  // A segment inside if / while / until / for / select / case / `{ }` or a subshell dominates nothing.
  // A list ended by `&` runs in a background subshell: its assignments hold inside that list only,
  // so `T=x & git -C "$T" …` reads the T the shell already had.
  hintSegment(s, sepAfter, segWords, state, depthOfScopes) {
    const prev = s > 0 ? sepAfter.get(s - 1) : undefined;
    const first = prev === undefined || prev === ';' || prev === '\n' || prev === '&';
    if (prev !== '&&') {
      this.hintChain++;
      this.hintClean = first;
    }
    for (const x of segWords(s)) {
      if (HINT_OPEN.has(x.text)) this.hintCompound++;
      else if (HINT_CLOSE.has(x.text)) this.hintCompound = Math.max(0, this.hintCompound - 1);
      else if (!LEADING_KEYWORDS.has(x.text)) break;
    }
    // The list's terminator is found once per list, not once per segment (linear on long chains).
    const memo = this.hintList;
    if (!memo || memo.sepAfter !== sepAfter || s > memo.end) {
      let end = s;
      while (HINT_LIST_SEPS.has(sepAfter.get(end))) end++;
      this.hintList = { sepAfter, end, async: sepAfter.get(end) === '&' };
    }
    const { async } = this.hintList;
    const compound = this.hintCompound > 0 || state.caseDepth > 0 || depthOfScopes > 1;
    this.hintCtx = { first: first && prev !== '&&', clean: this.hintClean, compound, async };
  }

  // PATH HINTS: `NAME=<value>` in the Bash call's own shell. Its value is read NOW (as of the
  // assignment) and kept with the chain it ran in; anywhere it may not run, the name is unusable.
  hintAssign(name, tok) {
    const c = this.hintCtx;
    const eq = tok.text.indexOf('=');
    if (!c || this.scope !== '0' || c.compound || tok.text[eq - 1] === '+' || (!c.first && !c.clean)) {
      this.hintSet(name, HINT_BAD);
      return;
    }
    const shift = eq + 1;
    const val = {
      text: tok.text.slice(shift), subs: tok.subs || [], quoted: tok.quoted, expBare: tok.expBare,
      expDouble: tok.expDouble, procsub: tok.procsub,
      subPos: (tok.subPos || []).map((q) => ({ ...q, at: Number.isInteger(q.at) ? q.at - shift : q.at })),
    };
    const expr = this.pathExpr(val, 'assign');
    this.hintSet(name, expr ? { expr, chain: this.hintChain, cond: !c.first || c.async } : HINT_BAD);
  }

  // PATH HINTS: NAME appears in the string other than as `$NAME` / `${NAME}` (an assignment,
  // export, unset, read, `env -u NAME`, a message): its value here is not the environment's.
  hintBare(name) {
    if (this.hintRaw === undefined) return true;
    return new RegExp(`(?:^|[^A-Za-z0-9_$\{])${name}(?![A-Za-z0-9_])`).test(this.hintRaw);
  }

  hintEnvOk(name) {
    return !this.hintInBody && !this.vars.has(name) && !this.poisoned(name) && !this.hintBare(name);
  }

  // PATH HINTS: { env?, mk?, text, u? } for a word whose directory the guard can work out, or null.
  // `role`: 'use' (an argument word; `u` = an unquoted expansion), 'assign' (a value: no
  // splitting), 'arg' (a word inside a mktemp substitution: no nested mktemp).
  pathExpr(x, role) {
    if (!x || this.hintOffAll || this.poisonAll || this.sourced || x.procsub !== undefined || mixedExpansion(x)) return null;
    const subs = x.subs || [];
    const text = x.text;
    const exp = !!(x.expBare || x.expDouble);
    if (subs.length) {
      if (role === 'arg' || exp || subs.length !== 1 || !Array.isArray(x.subPos) || x.subPos.length !== 1) return null;
      const at = x.subPos[0].at;
      if (at !== 0 || text.includes('`') || (role === 'use' && this.hintInBody)) return null;
      const mk = this.mktempDesc(subs[0]);
      return mk ? { mk, text, u: role === 'use' && x.subPos[0].dq !== true } : null;
    }
    // No expansion: every `$` in the text is literal (single-quoted, escaped).
    if (!exp) return { text };
    const m = HINT_REF_RE.exec(text);
    if (!m) return null;
    const name = m[1] || m[2];
    const rest = text.slice(m[0].length);
    if (rest.includes('$') || rest.includes('`')) return null;
    const u = role !== 'assign' && !!x.expBare;
    // `sfx`: the literal rest of a 'use' word, which bash never field-splits (the push arm splits only
    // the expansion's part of the value; PUSH HINTS in the git guard).
    const sfx = role === 'use' ? { sfx: rest } : {};
    if (HINT_ENV.has(name)) return this.hintEnvOk(name) ? { env: name, text: rest, u, ...sfx } : null;
    const h = this.hints.get(name);
    if (!h || h === HINT_BAD || this.poisoned(name) || this.hintInBody) return null;
    if (h.cond && h.chain !== this.hintChain) return null;
    const e = h.expr;
    // An unquoted value holding a glob character is globbed: no hint. Whitespace is kept since the push
    // arm splits it; the guard's _hint_expr still reads such a value as "cannot be told".
    if (!e.env && !e.mk && u && /[*?[]/.test(e.text + rest)) return null;
    return { ...e, text: e.text + rest, u: !!(e.u || u), ...sfx };
  }

  // PATH HINTS: an unquoted word's hint gains `ifs` when this string assigns IFS — the list of its
  // literal values, or null when one is not a literal (a substitution, an expansion, `IFS+=`). Absent:
  // bash's default IFS. Every value is listed: which assignment ran before the word is not read here.
  hintIfs(h) {
    if (!h || !h.u || !this.vars.has('IFS')) return h;
    const iv = this.vars.get('IFS');
    const lit = !this.ifsAppend && iv.length > 0 && iv.every((v) => v.lit && !(v.subs || []).length);
    return { ...h, ifs: lit ? [...new Set(iv.map((v) => v.text))] : null };
  }

  // LITERAL IFS: the IFS values an unquoted expansion may be split with when this string assigns IFS — bash's default
  // (`undefined`: which assignment ran before the word is not read here, and `unset IFS` restores it), every literal
  // value, and a non-ASCII one once more as its bytes (a single-byte locale's split, ifsSplitPieces) — or null when one
  // cannot be told (a value from a substitution or an expansion, `IFS+=`, a write the table does not model, more values
  // than MAX_VARIANTS). Callers read each as its own reading.
  ifsSplitters() {
    const iv = this.vars.get('IFS');
    if (!iv || this.ifsAppend || this.poison.has('IFS') || iv.length > MAX_VARIANTS || iv.some((v) => v.subs.length || !v.lit)) return null;
    const lits = [...new Set(iv.map((v) => v.text))];
    return [undefined, ...lits, ...lits.filter((t) => /[^\x00-\x7f]/.test(t)).map((t) => ({ bytes: t }))];
  }

  // PATH HINTS: a `$(mktemp …)` body → where GNU mktemp makes its directory, or null. Plain
  // `mktemp` only (a path, `command` or a wrapper is not read), PATH never written in the string.
  // Same walk as dhx/dhx_shlex.py Env.mktemp_dir: `-p DIR`, `-pDIR`, a cluster ending in p,
  // `--tmpdir[=DIR]` and its prefixes, `-t`, `--suffix SUFF`; with a destination option or no
  // template the name is DIR/TEMPLATE (an empty DIR: $TMPDIR, else /tmp; -t: a set $TMPDIR first);
  // a template given without one is the name as written. Returns { dir } (the template's own
  // directory) or { d, t, sub } (the destination form, resolved by the guard from its environment).
  mktempDesc(sub) {
    if (this.vars.has('PATH') || this.poisoned('PATH') || this.hintBare('PATH')) return null;
    let toks;
    try { toks = tokenize(sub).tokens; } catch { return null; }
    if (!toks.length || !toks.every((t) => t.kind === 'word')) return null;
    const h = toks[0];
    if (h.text !== 'mktemp' || h.quoted !== 'none' || (h.subs || []).length || h.expBare || h.expDouble) return null;
    const args = toks.slice(1).map((t) => ({ t, lit: !(t.subs || []).length && !t.expBare && !t.expDouble ? t.text : null }));
    const val = (a) => (a.lit !== null ? { text: a.lit } : this.pathExpr(a.t, 'arg'));
    let d = null;
    let dest = false;
    let dashT = false;
    const tpl = [];
    for (let i = 0; i < args.length; i++) {
      const a = args[i];
      if (a.lit === null) {
        if (a.t.text.startsWith('-')) return null;
        const e = val(a);
        if (!e) return null;
        tpl.push(e);
        continue;
      }
      const w = a.lit;
      if (w === '--') {
        for (const b of args.slice(i + 1)) { const e = val(b); if (!e) return null; tpl.push(e); }
        break;
      }
      if (w.startsWith('--')) {
        const eqAt = w.indexOf('=');
        const name = eqAt === -1 ? w.slice(2) : w.slice(2, eqAt);
        if (name && 'tmpdir'.startsWith(name)) { d = eqAt === -1 ? null : { text: w.slice(eqAt + 1) }; dest = true; }
        else if (name && 'suffix'.startsWith(name) && eqAt === -1) i++;
        continue;
      }
      if (!w.startsWith('-') || w === '-') { tpl.push({ text: w }); continue; }
      for (let k = 1; k < w.length; k++) {
        if (w[k] === 't') { dashT = true; dest = true; continue; }
        if (w[k] !== 'p') continue;
        dest = true;
        if (k + 1 < w.length) d = { text: w.slice(k + 1) };
        else if (i + 1 < args.length) { d = val(args[++i]); if (!d) return null; }
        break;
      }
    }
    if (tpl.length > 1 || tpl.some((e) => e.mk)) return null;
    const T = tpl[0] || null;
    if (T && !dest) {
      const cut = T.text.lastIndexOf('/');
      if (cut === -1) return T.env ? null : { dir: { text: '.' } };
      return { dir: { ...T, text: T.text.slice(0, cut) || (T.env ? '' : '/') } };
    }
    if (T && (T.env || T.text.startsWith('/') || (dashT && T.text.includes('/')))) return null;
    const cut = T ? T.text.lastIndexOf('/') : -1;
    return { d, t: dashT, sub: cut === -1 ? '' : T.text.slice(0, cut) };
  }

  // REFERENCE DEFAULTS, the reading (brief 2026-11-24-git-guard-flag-arms-allow-a-reference-default-that-supplies-a-
  // flag, option (A′)): the values bash gives a default operand it uses, or null when this does not model it.
  // `ctx` is the reference's own quoting: 'none' (bash removes the operand's quotes: `'…'` literal, `"…"` as in
  // double quotes, where a backslash escapes only `$`, a backquote, `"` and `\`; a bare `\c` is c) or 'double'
  // (inside `"…"`: a single quote is literal, a backslash escapes only `$`, a backquote, `"`, `\` and `}`, and an
  // inner `"` is declined). A nested `$NAME` / `${NAME}` / `${NAME[:]-=…}` is read
  // through refValues, its default recursively. Declined (null): `$'…'`, `$"…"`, `$(`, a backquote, any other
  // expansion, a bare `~`, a newline, an unclosed quote; and under 'none', a value holding whitespace or a pattern
  // character (bash splits and globs there) or one that is empty. The caller keeps the word unknown beside it.
  defaultReading(str, ctx, depth = 0) {
    if (depth > 8) return null;
    let outs = [''];
    const add = (s) => { outs = outs.map((o) => o + s); };
    const ref = (j, inner) => {
      // `$` at j; returns [values, next index] or null.
      let name, op = '', w = '', end;
      if (str[j + 1] === '{') {
        end = refBraceEnd(str, j + 2);
        if (end === -1) return null;
        const m = /^([A-Za-z_][A-Za-z0-9_]*)(?:(:?[-=])([\s\S]*))?$/.exec(str.slice(j + 2, end));
        if (!m) return null;
        [, name, op = '', w = ''] = m;
        end++;
      } else {
        const m = /^[A-Za-z_][A-Za-z0-9_]*/.exec(str.slice(j + 1));
        if (!m) return null;
        name = m[0];
        end = j + 1 + name.length;
      }
      if ((this.vars.get(name) || []).some((v) => v.glob)) return null;
      const vals = this.refValues(name, op || undefined, DEFAULT_USED);
      if (!vals) return null;
      const res = [];
      for (const v of vals) {
        if (v !== DEFAULT_USED) { res.push(v); continue; }
        const d = this.defaultReading(w, inner, depth + 1);
        if (!d) return null;
        res.push(...d);
      }
      return [res, end];
    };
    const multiply = (vals) => {
      const next = [];
      for (const o of outs) for (const v of vals) next.push(o + v);
      if (next.length > MAX_VARIANTS) return false;
      outs = next;
      return true;
    };
    let i = 0;
    let dq = false;
    while (i < str.length) {
      const c = str[i];
      if (c === '\n' || c === '`' || /[\u0001-\u0003]/.test(c)) return null;
      if (c === '\\') {
        const n = str[i + 1];
        if (n === undefined || n === '\n') return null;
        if (ctx === 'none' && !dq) add(n);
        else add((dq ? '$`"\\' : '$`"\\}').includes(n) ? n : c + n);
        i += 2;
        continue;
      }
      // Inside a double-quoted reference an inner `"` turns bash's backslash rule back to the bare one
      // (`"${X:-"\x"}"` is x): not modelled.
      if (c === '"') { if (ctx === 'double') return null; dq = !dq; i++; continue; }
      if (c === "'" && ctx === 'none' && !dq) {
        const j = str.indexOf("'", i + 1);
        if (j === -1) return null;
        add(str.slice(i + 1, j));
        i = j + 1;
        continue;
      }
      if (c === '$') {
        const r = ref(i, ctx === 'none' && !dq ? 'none' : 'double');
        if (!r || !multiply(r[0])) return null;
        i = r[1];
        continue;
      }
      if (c === '~' && ctx === 'none' && !dq) return null;
      add(c);
      i++;
    }
    if (dq) return null;
    if (ctx === 'none' && outs.some((o) => o === '' || /\s/.test(o) || /[*?[\]]/.test(o))) return null;
    return outs;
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
    // BRACE EXPANSION: a word whose braces bash may or may not expand is not knowable here. Where only whether
    // expansion is on is in doubt, the expanded words are its other reading.
    // PATHNAME EXPANSION: a word bash may glob is unknown too, but its references are still filled in (below): bash
    // globs the filled text, and a consumer reading filled words (the key-read guard's FILLED VALUES pass) must still
    // see `S=<dir>; cat $S/*` as a read in <dir>.
    if (x.braceUnknown) {
      const lit = { parts: [x.text], unknown: true, changed: false };
      return x.braceAlt ? [lit, { parts: x.braceAlt, unknown: false, changed: true }] : [lit];
    }
    // `subs` is recorded only from unquoted / double-quoted fragments, so it holds whatever the
    // word's first quote style: `'a'$(b)` held a substitution (see heldSubstitution).
    const sub = (x.subs || []).length > 0;
    const mixed = mixedExpansion(x);
    if (mixed && x.quoted === 'single') return [{ parts: [x.text], unknown: true, changed: false }];
    // MIXED QUOTING (K16 `globQuoted`): a pattern word holding a quoted `*`, `?`, `[` or `]` (`item'*'?`) has
    // characters bash matches literally that its text cannot mark, so it is unknown with no `glob` reading.
    if (x.quoted === 'single' || !x.text.includes('$')) return [{ parts: [x.text], unknown: sub || !!x.globUnknown, changed: false, glob: !sub && !!x.globUnknown && !x.globQuoted }];
    if ((x.quoted === 'none' || x.expBare) && this.vars.has('IFS')) return [{ parts: [x.text], unknown: true, changed: false }];
    const re = new RegExp((this.opts.altValues ? REF_ALT_RE : REF_RE).source, 'g');
    let alts = [{ t: '', unknown: false }];
    let changed = false;
    let capped = false;
    let last = 0;
    let m;
    let homeRef = '';
    let bareAt;
    // FIELD SPLITTING (close review rounds 7 and 8, 2026-11-27/28; operator ruling: branch (b)). Bash splits an unquoted
    // word only at IFS whitespace (space, tab, newline) an expansion brought in; whitespace in the word's own text was
    // protected (`draft\ $P*`: bare whitespace ends a word) and stays inside its field. Each alternative records where a
    // filled value's IFS whitespace sits in its text (`br`, fillBreaks), and a bare word splits only there, so its fields
    // are bash's (`P=leaf; rm draft\ $P*` is the one pattern `draft leaf*`; `P='a b'; rm x\ $P` is `x a` and `b`). A word
    // holding a substitution keeps the whole-text split: its text holds the substitution's own whitespace
    // (`<(git show $R)`), and it is unknown already (`rest`). A bare word a caller re-quoted to split itself (fieldForms, a
    // chdir wrapper's directory, named by `refCtx`) is split by that caller at every whitespace, so there protected
    // whitespace makes the word unknown with no `glob` reading (`escWs`), which drops it from the caller's known forms.
    const exactSplit = x.quoted === 'none' && !sub && x.procsub === undefined;
    const reQuoted = x.quoted !== 'none' && x.refCtx === 'none' && !sub && x.procsub === undefined;
    let escWs = false;
    // SUBSTITUTION HEAD (`globsHead`, K38): each substitution's splice place in the text (its K6 `subPos`), so a
    // pattern word holding one keeps it, as written, where it sits; `sp` is null (the word is never listed) when one
    // has no place (inside a `${…}` or `$((…))`), the places are out of order or the word holds a process substitution.
    let sp = null;
    let si = 0;
    let spBad = false;
    if (sub && x.procsub === undefined && Array.isArray(x.subPos) && x.subPos.length === x.subs.length) {
      sp = x.subPos.map((q, k) => (q && Number.isInteger(q.at) && q.at >= 0 && q.at <= x.text.length ? { at: q.at, bare: q.dq === true ? 0 : 1, s: x.subs[k] } : null));
      if (sp.some((q, k) => q === null || typeof q.s !== 'string' || (k > 0 && q.at < sp[k - 1].at))) sp = null;
    }
    // Each substitution placed at or before `upTo` joins every alternative's `uk` chain as a zero-width
    // `[start, start, bare, text]` at its place in that alternative's text (the literal run since `last` maps 1:1).
    const placeSubs = (upTo) => {
      for (; sp && si < sp.length && sp[si].at <= upTo; si++) {
        const q = sp[si];
        if (q.at < last) { spBad = true; continue; }
        for (const a of alts) { const p = a.t.length + q.at - last; a.uk = { prev: a.uk || null, at: [p, p, q.bare, q.s] }; }
      }
    };
    while ((m = re.exec(x.text))) {
      // REFERENCE DEFAULTS (brief 2026-11-04-extractor-reference-default-ends-at-first-close-brace, operator pick
      // 2026-11-24 (b′)). REF_RE's `[^}]*` ends a default at the first `}`; bash ends the reference at the `}`
      // that balances its `${`, past a nested `${…}` and anything quoted, which the tokenizer kept as written
      // (findBraceClose). A default holding `${`, a quote or a backslash, or one whose first `}` is not the
      // balancing one, is not computed: the reference is read to its balancing `}`, a value this string sets is
      // used as bash uses it (the default is never read), and a default bash would use leaves the word unknown.
      let ref = m[0];
      let vals;
      let reading = null;
      // The end is bash's (refBraceEnd: a `$'…'` span's `\'` does not close it, close review round 1, 2026-11-24);
      // a span left open, or an ANSI-C span inside a double-quoted word (not modelled), makes the word unknown.
      const close = m[2] ? refBraceEnd(x.text, m.index + 2) : -1;
      const operand = m[2] ? x.text.slice(m.index + 2 + m[1].length + m[2].length, close === -1 ? x.text.length : close) : '';
      if (m[2] && (close !== m.index + m[0].length - 1 || /\$\{|["'\\`]/.test(operand))) {
        ref = x.text.slice(m.index, close === -1 ? x.text.length : close + 1);
        re.lastIndex = close === -1 ? x.text.length : close + 1;
        vals = close === -1 || (x.quoted !== 'none' && operand.includes("$'")) ? null : this.refValues(m[1], m[2], DEFAULT_USED);
        if (vals && vals.some((v) => v.includes(DEFAULT_USED))) {
          // (A′, 2026-11-25): the word stays unknown, and when this models the operand (defaultReading) it also gains
          // ONE more reading per value, the default bash uses put in: `git push origin ${F:-"--force"}` is unknown and
          // also `--force`. A reading is only ever added beside the unknown one, so a reading this gets wrong adds a
          // refusal at most; it never makes a word known that the (b′) reading left unknown.
          // `refCtx`: a caller that re-quotes a bare word to split it itself (fieldForms) names its real quoting.
          const d = mixed ? null : this.defaultReading(operand, x.refCtx || (x.quoted === 'none' ? 'none' : 'double'));
          if (d) reading = vals.flatMap((v) => (v === DEFAULT_USED ? d : [v]));
          vals = null;
        }
      } else vals = this.refValues(m[1] || m[4], m[2], m[3]);
      if (vals !== null) changed = true;
      // homeKnown: a word-LEADING `$HOME` / `${HOME}` with no operator that this string never
      // assigns stays as written and is not unknown by itself (the git guard expands it).
      if (vals === null && this.opts.homeKnown && m.index === 0 && (m[1] || m[4]) === 'HOME' && !m[2]) {
        vals = [ref];
        homeRef = ref;
      }
      const lit = x.text.slice(last, m.index);
      if (reQuoted && /[ \t\n]/.test(lit)) escWs = true;
      placeSubs(m.index);
      const next = [];
      const rn = m[1] || m[4];
      const gv = vals !== null && !/^[0-9@*]$/.test(rn) && (this.vars.get(rn) || []).some((v) => v.glob);
      // MIXED-QUOTING PATTERN (`globsMixed`): whether bash pathname-expands this reference's value, read from the
      // word's witness (K12: the `$` is bare) where it agrees with the tokenizer's record, else from the word's flags
      // (any unquoted expansion in it: fail closed).
      if (bareAt === undefined) { const wit = x.frags ? witnessed(x) : null; bareAt = wit ? (k) => wit.kinds[k] === 0 : () => !!x.expBare || (x.quoted === 'none' && !x.expDouble); }
      const bare = vals !== null && bareAt(m.index);
      // QUOTED FILL INTO A PATTERN WORD (close review round 6, 2026-11-27): a quoted reference's value is matched literally
      // by bash, however it reads alone — `X=-; rm item[a"${X}"z]` is the set {a,-,z}, not the range a..z — so a quoted fill
      // into a word holding an unquoted pattern character makes the word unknown with no `glob` reading (`qg`). It is also
      // `gm`, so the word stays in `globsMixed`: the key-read guard keeps rescanning it as a pattern (K31), as it did
      // while the word sat in `globs` (`d=o; cat "$d"penai_api_ke?`, its K39 cell).
      const qf = vals !== null && !bareAt(m.index) && !!x.globUnknown;
      for (const a of alts) {
        // UNFILLED HEAD PATTERN (`globsHead`): where each reference left as written sits in the alternative's text
        // (`uk`: a chain of { prev, at: [start, end, 1 when its `$` is unquoted] }, shared by the alternatives it came from,
        // so a word of n such references costs n, not n^2), so a consumer can keep it a reference beside the filled rest.
        if (vals === null) next.push({ t: a.t + lit + ref, unknown: true, globbed: a.globbed, qg: a.qg, gm: a.gm, read: a.read, fb: a.fb, br: a.br,
          uk: { prev: a.uk || null, at: [a.t.length + lit.length, a.t.length + lit.length + ref.length, bareAt(m.index) ? 1 : 0] } });
        // PATHNAME EXPANSION: bash globs what an unquoted reference fills in (`X=--har?; git reset $X`): `globbed`.
        // A value with pattern characters in a word that also holds quoting (`"item"$X`, `"$d"/*`): which of them bash
        // matches literally is not knowable here (`qg`: unknown, no `glob` reading). `gm`: an unquoted reference
        // filled a pattern (`"./"$p`), so bash globs the word, whatever else in it is literal.
        else for (const v of vals) {
          const pv = GLOB_PATTERN_RE.test(v);
          next.push({ t: a.t + lit + v, unknown: a.unknown, globbed: a.globbed || gv || (x.quoted === 'none' && pv),
            qg: a.qg || qf || (pv && x.quoted !== 'none' && (!!x.expBare || !!x.globUnknown)), gm: a.gm || qf || (bare && (pv || gv)), read: a.read, uk: a.uk, fb: true, br: fillBreaks(a.br, a.t.length + lit.length, v) });
        }
      }
      // (A′): the readings follow every alternative the (b′) reading gives, so a cap cuts a reading first.
      if (reading) for (const a of alts) for (const v of reading) next.push({ t: a.t + lit + v, unknown: a.unknown, globbed: a.globbed, qg: a.qg || qf, gm: a.gm || qf, read: true, uk: a.uk, fb: true, br: fillBreaks(a.br, a.t.length + lit.length, v) });
      // A reading (A′) never counts toward the cap: past it a reading is dropped, and the word is capped (unknown) only
      // when the alternatives it had without its readings pass it (close review round 1, 2026-11-25).
      if (next.reduce((k, n) => k + (n.read ? 0 : 1), 0) > MAX_VARIANTS) capped = true;
      alts = next.slice(0, MAX_VARIANTS);
      last = re.lastIndex;
    }
    const tail = x.text.slice(last);
    if (reQuoted && /[ \t\n]/.test(tail)) escWs = true;
    placeSubs(x.text.length);
    const subsPlaced = !sub || (sp !== null && !spBad && si === sp.length);
    return alts.map((a) => {
      const text = a.t + tail;
      // Bash's default IFS is space, tab and newline only (`\s` also broke a no-break space, a vertical tab, a form feed
      // or a carriage return, which bash keeps inside the field; close review round 7). A literal IFS is unknown above.
      let parts;
      if (exactSplit) {
        if (!a.br && !text.includes(ARG_SEP)) parts = [text];
        else {
          const bs = new Set(a.br || []);
          parts = [];
          let cur = '';
          for (let i = 0; i < text.length; i++) { const ch = text[i]; if (ch === ARG_SEP || bs.has(i)) { parts.push(cur); cur = ''; } else cur += ch; }
          parts.push(cur);
        }
        parts = parts.filter((p) => p !== '');
      } else {
        parts = text.split(ARG_SEP);
        if (x.quoted === 'none') parts = parts.flatMap((p) => p.split(/[ \t\n]+/)).filter((p) => p !== '');
      }
      parts = parts.filter((p) => p !== NO_WORDS).map((p) => p.split(NO_WORDS).join(''));
      const rest = a.unknown || sub || capped || LEFT_EXPANSION_RE.test(homeRef ? text.slice(homeRef.length) : text);
      const other = rest || mixed;
      // `glob`: unknown only because bash may glob the filled text (PATHNAME EXPANSION): `parts` is that pattern.
      // ASSEMBLED PATTERN (2026-11-27): a pattern no single filled value completes (`X='item[a'; Z='z]'; rm $X-$Z`) is
      // still a pattern to bash, so each field of a wholly unquoted word a reference filled is tested after splitting
      // (`fb`). A word that also holds quoting beside an unquoted fill is already unknown (`mixed`); an escaped pattern
      // character reaches `mix` through K16's `globQuoted`, so it reads unknown, never as a wrong pattern.
      const pat = !!x.globUnknown || !!a.globbed || (x.quoted === 'none' && !!a.fb && parts.some((p) => GLOB_PATTERN_RE.test(p)));
      const mix = !!a.qg || escWs || (pat && !!x.globQuoted);
      const glob = !other && pat && !mix;
      // `globMixed`: not `glob`, unknown only by its quoting, and bash globs it (an unquoted reference filled a pattern):
      // `parts` is the filled text, with no mark of which of its pattern characters were quoted (MIXED-QUOTING PATTERN).
      const globMixed = !rest && !glob && !!a.gm;
      const o = a.read ? { parts, unknown: other || pat || mix, changed: true, glob, read: true } : { parts, unknown: other || pat || mix, changed, glob };
      if (globMixed) o.globMixed = true;
      // `globHead`: unknown only by references left as written (`$PWD`, `$UNK`) and substitutions each at a known
      // place (`$(pwd)`, K38; no cap, no other expansion outside them), one word, and bash globs it (a pattern written
      // bare or filled by an unquoted reference): `parts[0]` is the filled text and `globHead` where each such
      // reference sits in it and where each substitution is spliced in (UNFILLED HEAD PATTERN).
      if (a.uk && subsPlaced && !capped && !escWs && !glob && !globMixed && parts.length === 1 && parts[0] === text && ((pat && !mix) || !!a.gm)) {
        const uk = [];
        for (let l = a.uk; l; l = l.prev) uk.push(l.at);
        uk.reverse();
        let outside = '';
        let k = homeRef.length;
        for (const [s, e] of uk) { outside += text.slice(k, s); k = e; }
        if (!LEFT_EXPANSION_RE.test(outside + text.slice(k))) o.globHead = uk;
      }
      return o;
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
    const hUnk = hSub || (!!h && expUnknown(h)) || (!!h && (h.expBare || h.expDouble || mixedExpansion(h)) && !this.homeOnly(h) && !fixedBasename(h));
    // Each form is a chain of per-word links sharing its prefix with the forms it came from, flattened
    // once at the end: copying every form's words per word made a body command of n words cost n^2
    // (pass 12b: a 32,768-word `bash -c` body took 1.4 s, and pasted readings reach that size).
    const NONE = [];
    let forms = [{ link: { prev: null, parts: [w[0].text], subst: hSub ? [0] : NONE, unk: hUnk ? [0] : NONE, rp: NONE, hints: NONE, gl: NONE }, len: 1, at: undefined }];
    let changed = false;
    for (let i = 1; i < w.length; i++) {
      const alts = this.expandWord(w[i]);
      if (alts.some((a) => a.changed)) changed = true;
      const sub = heldSubstitution(w[i]);
      // A descriptor word holds no `$`, so it expands to exactly one part at the form's length.
      const rpd = this.opts.revParse ? revParseDescriptor(w[i]) : null;
      // pathHints: a word left unknown whose directory is still knowable (PATH HINTS).
      const hint = this.opts.pathHints && alts.some((a) => a.unknown) ? this.hintIfs(this.pathExpr(w[i], 'use')) : null;
      const next = [];
      // (A′): a default's readings (`read`) extend every form after the forms the other alternatives give, so the
      // form cap drops a reading before any form the word had without them.
      const passes = alts.some((a) => a.read) ? [alts.filter((a) => !a.read), alts.filter((a) => a.read)] : [alts];
      for (const pass of passes) for (const f of forms) {
        for (const a of pass) {
          const at = f.len;
          const idx = a.parts.map((_, k) => at + k);
          next.push({
            link: {
              prev: f.link, parts: a.parts, subst: sub ? idx : NONE,
              unk: a.unknown ? (idx.length ? idx : [at]) : NONE,
              rp: rpd && a.parts.length === 1 ? [{ i: at, ...rpd }] : NONE,
              hints: hint && a.unknown && a.parts.length === 1 ? [{ i: at, ...hint }] : NONE,
              gl: a.glob ? idx : NONE,
              gm: a.globMixed ? idx : NONE,
              gh: a.globHead ? [{ i: at, refs: a.globHead }] : NONE,
            },
            len: at + a.parts.length, at: f.at === undefined && a.unknown ? at : f.at, start: at, rd: !!f.rd || !!a.read,
          });
        }
      }
      // Forms past the cap are dropped, so the word they came from is unknown. A form holding a default's reading
      // (`rd`, A′) is not counted: past the cap it is dropped and marks nothing, so the forms without readings are
      // exactly those the word had before (close review round 1, 2026-11-25: nine values of a later word beside
      // `${F:-"main"}` marked a literal `--dry-run` unknown, a refusal).
      if (next.reduce((k, n) => k + (n.rd ? 0 : 1), 0) > MAX_VARIANTS) {
        for (const n of next) {
          if (n.at === undefined) n.at = n.start;
          n.link.unk = n.link.unk.concat([n.start]);
        }
      }
      forms = next.slice(0, MAX_VARIANTS);
    }
    forms = forms.map((f) => {
      const links = [];
      for (let l = f.link; l; l = l.prev) links.push(l);
      const words = [], subst = [], unk = [], rp = [], hints = [], gl = [], gm = [], gh = [];
      for (let k = links.length - 1; k >= 0; k--) {
        const l = links[k];
        for (const x of l.parts) words.push(x);
        for (const x of l.subst) subst.push(x);
        for (const x of l.unk) unk.push(x);
        for (const x of l.rp) rp.push(x);
        for (const x of l.hints) hints.push(x);
        for (const x of l.gl || NONE) gl.push(x);
        for (const x of l.gm || NONE) gm.push(x);
        for (const x of l.gh || NONE) gh.push(x);
      }
      return { words, at: f.at, subst, unk, rp, hints, gl, gm, gh };
    });
    // A word reading a name an unmodelled write may reach: one more form, after every literal one
    // (so the cap never cuts a literal form), with each such word left as written and unknown. Not
    // for a directory change: every consumer keeps the directory its literal forms give.
    if (!CD_WORDS.has(baseName(w[0].text)) && w.slice(1).some((x) => this.readsAny(x))) {
      const f = { words: [w[0].text], at: undefined, subst: forms[0].subst.filter((i) => i === 0), unk: forms[0].unk.filter((i) => i === 0), rp: [], wr: [], hints: [] };
      for (let i = 1; i < w.length; i++) {
        const at = f.words.length;
        if (this.readsAny(w[i])) {
          f.words.push(w[i].text);
          f.unk.push(at);
          if (this.readsWritten(w[i]) && writtenLeads(w[i])) f.wr.push(at);
          if (f.at === undefined) f.at = at;
          if (heldSubstitution(w[i])) f.subst.push(at);
          continue;
        }
        const a = this.expandWord(w[i])[0];
        const idx = a.parts.map((_, k) => at + k);
        if (a.unknown) { f.unk.push(...(idx.length ? idx : [at])); if (f.at === undefined) f.at = at; }
        if (heldSubstitution(w[i])) f.subst.push(...idx);
        f.words.push(...a.parts);
      }
      forms.push(f);
      changed = true;
    }
    return forms.map((f) => ({ words: f.words, unresolvedAt: f.at, changed, subst: f.subst, unk: f.unk, rp: f.rp, wr: f.wr || [], hints: f.hints || [], gl: f.gl || [], gm: f.gm || [], gh: f.gh || [] }));
  }

  // judgeHead, top level and bodies alike: a head that is `$NAME` / `${NAME}`, optionally with a
  // literal suffix (`$T/x.sh`), naming same-string literal values. Each value's words (split as
  // the shell splits an unquoted expansion) replace it, the other words stay as tokenized —
  // never re-joined and re-parsed, so a quoted `-m "a; b"` stays one word — and the command is
  // walked again (wrappers, `bash -c`, `eval` unwrap); a second or later value's first command
  // is an `alt`. Returns false, leaving the head to argForms (which lists it unknown), when a
  // value is not knowable or would not run as written: empty, an assignment or a reserved word
  // (bash recognises neither after expansion), or still expanding; and, after walking each
  // value as a reading, when the values name different commands. The reference's own quoting
  // comes from the K5 flags (headTokens): a mixed-quote head (`""$G`, `''$G`) is filled like
  // `$G`; a single-quoted `'$G'` (neither flag) is a command literally named `$G` and is never
  // filled.
  fillHead(w, ctx, via, depth, inBody, prefix = []) {
    const saved = this.headJoin;
    this.headJoin = null;
    let r;
    try { r = this.fillHeadOnce(w, ctx, via, depth, inBody, prefix); } catch (e) { this.headJoin = saved; throw e; }
    const j = this.headJoin;
    this.headJoin = saved;
    this.emitJoin(j);
    return r;
  }

  fillHeadOnce(w, ctx, via, depth, inBody, prefix = []) {
    const x = w[0];
    if (!(x.expBare || x.expDouble) || (x.expBare && x.expDouble) || heldSubstitution(x)) return false;
    // `$NAME`, `${NAME}`, or either with a literal suffix (`$T/x.sh`) holding no whitespace.
    const m = HEAD_REF_RE.exec(x.text);
    if (!m || /\s/.test(m[3])) return false;
    const name = m[1] || m[2];
    const vals = this.vars.get(name);
    if (!vals || !vals.length) return false;
    // A head the fill declines stays unknown, but a builtin write any known value runs still
    // counts (`R=echo; R=read; $R F`, `R=""; R=read`, a literal IFS, a value from a substitution
    // beside it). Each value's words are scanned for writes only, behind the words written before
    // the head (`prefix`): `env $R F` runs no builtin, `command $R F` does. A value naming an
    // assignment or a reserved word is a command of that name (none of them a writer).
    // Linear: per value list, head quoting and literal IFS (writerMemo), each value is looked at
    // once. A head's words are the value's split words (bare, on the literal IFS when one is set) or
    // the whole value (quoted `"$R"`); a suffix joins the LAST word, so a one-word value's head is
    // checked per use against the writer names, and a longer value's head never changes. Past
    // DECLINE_WRITERS distinct writer forms every name is written (fail closed), never behind a
    // wrapper that runs no builtin and never for source / . / cd forms (each writes the same names
    // whatever its words: one kept). A value whose head (past command / builtin) is eval or trap runs
    // code the scan cannot see: every name. A list cut back by varsRestore is cut back in the memo
    // too (each entry keeps its first index), never rescanned from the start. A use already scanned
    // with the same words is skipped. P27 rescanned every value at every use; P28 keyed the memo by
    // suffix; P30 rebuilt it after every rollback — each values x uses.
    const bare = !!x.expBare || (!x.expDouble && x.quoted === 'none');
    const sfx = m[3];
    const decline = () => {
      if (!this.runsBuiltin(prefix)) return false;
      let ifs = ' \t\n';
      if (bare && this.vars.has('IFS')) {
        const iv = this.vars.get('IFS');
        // One literal value only: an append (`IFS+=:`, recorded as its operand) or an expanded value
        // (`IFS="$IFS:"`) is not the IFS bash splits with.
        if (iv.length !== 1 || iv[0].subs.length || !iv[0].lit || this.ifsAppend) { this.poisonAll = true; return false; }
        ifs = iv[0].text;
      }
      // A suffix holding an IFS character can split a one-word value into a command and arguments.
      if (bare && [...sfx].some((c) => ifs.includes(c))) { this.poisonAll = true; return false; }
      const split = (t) => (bare && ifs !== '' ? t.split(new RegExp(`[${ifs.replace(/[\\\]^-]/g, '\\$&')}]+`)).filter((p) => p !== '') : [t]);
      const form = (t) => split(t + sfx).map((p) => (p.includes('$')
        ? { kind: 'word', text: p, quoted: bare ? 'none' : 'double', [bare ? 'expBare' : 'expDouble']: true, seg: x.seg }
        : { kind: 'word', text: p, quoted: 'single', seg: x.seg, literal: true }));
      let byKey = writerMemo.get(vals);
      if (!byKey) writerMemo.set(vals, (byKey = new Map()));
      const key = bare ? `b${ifs}` : 'q';
      const gen = vals.gen || 0;
      let memo = byKey.get(key);
      if (!memo) {
        byKey.set(key, (memo = { gen, n: 0, one: new Map(), oneList: [], multi: [], once: new Map(), onceList: [], seen: new Set(), seenList: [], uses: new Set() }));
      } else if (memo.gen !== gen) {
        let cut = memo.n;
        const cuts = vals.cuts || [];
        for (let k = cuts.length - 1; k >= 0 && cuts[k].gen > memo.gen; k--) cut = Math.min(cut, cuts[k].len);
        const drop = (list, del) => { while (list.length && list[list.length - 1].i >= cut) del(list.pop()); };
        drop(memo.oneList, (e) => memo.one.delete(e.t));
        drop(memo.multi, () => {});
        drop(memo.onceList, (e) => memo.once.delete(e.h));
        drop(memo.seenList, (e) => memo.seen.delete(e.t));
        memo.n = cut;
        memo.gen = gen;
        memo.uses = new Set();
      }
      for (; memo.n < vals.length; memo.n++) {
        const v = vals[memo.n];
        const i = memo.n;
        if (v.subs.length) continue;
        const words = split(v.text);
        if (words.length === 1) {
          if (!memo.one.has(words[0])) { memo.one.set(words[0], i); memo.oneList.push({ t: words[0], i }); }
          continue;
        }
        if (!words.length || memo.seen.has(v.text)) continue;
        const h = words[0];
        if (!WRITER_HEADS.has(h) && !CODE_HEADS.has(h)) continue;
        memo.seen.add(v.text);
        memo.seenList.push({ t: v.text, i });
        if (ONCE_HEADS.has(h)) {
          if (!memo.once.has(h)) { memo.once.set(h, v.text); memo.onceList.push({ h, i }); }
          continue;
        }
        memo.multi.push({ t: v.text, i });
      }
      const texts = [];
      let counted = 0;
      for (const name of DECLINE_NAMES) {
        const base = sfx === '' ? name : name.length > sfx.length && name.endsWith(sfx) ? name.slice(0, -sfx.length) : null;
        if (base === null || !memo.one.has(base)) continue;
        texts.push(base);
        if (!ONCE_HEADS.has(name)) counted++;
      }
      if (counted + memo.multi.length > DECLINE_WRITERS) { this.poisonAll = true; return false; }
      for (const e of memo.multi) texts.push(e.t);
      for (const t of memo.once.values()) texts.push(t);
      const rest = w.slice(1);
      for (const t of texts) {
        const ws = split(t + sfx).concat(rest.map((r) => r.text));
        let j = 0;
        let wrap = false;
        for (; j < ws.length; j++) {
          if (ws[j] === 'command' || ws[j] === 'builtin') { wrap = true; continue; }
          if (wrap && /^-[pvV]*$|^--$/.test(ws[j])) continue;
          // A word known only at run time after command / builtin may be an option or eval itself.
          if (wrap && /[$`]/.test(ws[j])) { this.poisonAll = true; return false; }
          break;
        }
        if (CODE_HEADS.has(ws[j])) { this.poisonAll = true; return false; }
      }
      const tok = (t) => `${t.quoted}|${+!!t.expBare}${+!!t.expDouble}${+!!t.literal}|${(t.subs || []).length}|${t.text}`;
      const use = `${sfx}\0${texts.length}\0${prefix.concat(rest).map(tok).join('\0')}`;
      if (memo.uses.has(use)) return false;
      // Inside an isolated reading the scan's marks are put back afterwards, so its use is not memoised:
      // memoised, it stood in for a later real scan with the same words (pass 6: `G=bash; G=read;
      // $G -c '$G F'; $G F; git reset $F` lost F's write; HEAD 2, C7 0).
      if (!this.isolating) memo.uses.add(use);
      for (const t of texts) this.recordWrites(prefix.concat(form(t), rest));
      return false;
    };
    // Bash's reading of a body that escapes a `$` is walked as the inner shell's own text (`escInner`,
    // heredocBody), but a `$NAME` head there that the outer shell spliced in is code bash runs: its
    // writes still count (scanWrites), and its commands are not listed (fresh-context-13). Before the
    // fill's own gates: the outer shell splices the text whatever the value count, a literal IFS or a
    // substitution in a value (fresh-context-14). The head is then declined, left as written and
    // completed at run time: filled, every use carried the value's whole text as one word, lines x
    // value length (7,500 bytes became 4.5 MB of records; pass 36).
    if (this.inner && this.escInner && vals.some((v) => v.subs.length || !plainValue(v.text + m[3]))) {
      // A value a substitution made is code no walk can see, as an opaque eval body is: every name.
      if (vals.some((v) => v.subs.length)) this.poisonAll = true;
      this.scanWrites(name, vals, m[3], via, depth);
      return decline();
    }
    if (vals.length > MAX_VARIANTS || vals.some((v) => v.subs.length)) return decline();
    // LITERAL IFS (2026-11-11): a string assigning IFS no longer declines the head unread. Each value is walked as a
    // reading per IFS it may be split with (ifsSplitters: the default, every literal value, a non-ASCII one also as its
    // bytes), and the head is then
    // declined in place exactly as before — listed unknown — so every consumer keeps its reading and the readings only
    // add commands (F1): `IFS=' '; G=git; $G clean -fd` is `git clean -fd`, and `IFS=' '; G=echo; $G reset --hard`
    // stays refused (the unknown head's stated over-refusal). An IFS that cannot be told: an unquoted head is declined
    // as before, unread; a quoted one (`"$G"`) is one word whatever IFS holds, so it takes the readings with its value
    // whole (codex pre-steer pass 1, F4.1).
    let ifsSplit = this.vars.has('IFS') ? this.ifsSplitters() : [undefined];
    if (ifsSplit === null) {
      if (bare) return decline();
      ifsSplit = [undefined];
    }
    // Possibly spliced in as text by the outer shell (`eval "$S"`) and not plain words: every
    // reading of every value, as alternatives (readings, alternatives). Not under any IFS assignment (never read
    // there before): the IFS readings below take a value's words, never its text as code (`IFS=:; S='$G clean -fd';
    // G=git; eval "$S"` stays unread: a residual, filed).
    if (!this.inner && !this.inertHead(x) && !this.vars.has('IFS') && vals.some((v) => !plainValue(v.text + m[3]))) {
      if (this.resolving.includes(name)) return false;
      this.resolving.push(name);
      // The guard never parsed a value's inside before (its fill was token-only): assignments the
      // readings record there (`S='G=echo'; eval "$S"`) are rolled back, so a later `$G` head is
      // filled from the values the guard always saw, never given a value only a reading assigned.
      const mark = this.varsMark();
      let moved;
      try { moved = this.alternatives(vals.flatMap((v) => this.readings(x, v.text + m[3], v.lit)), w.slice(1), ctx, via.concat(`$${name}`), depth, inBody); } finally { this.resolving.pop(); this.varsRestore(mark); }
      if (!moved) return true;
      this.headJoin = (this.headJoin || []).concat(moved);
      // A reading changed directory: the token fill below (or its decline) is the in-place reading
      // the guard saw before this change.
    }
    const empty = this.emptyForm(x, name, vals, prefix, inBody);
    const forms = vals.map((v) => headTokens(x, v.text + m[3], undefined, empty));
    // A value's words name a command bash runs: empty (the next word is the command), or a first word
    // that is no assignment or reserved word (bash recognises neither after expansion) and nothing
    // still expanding — a `$` in a value assigned with none expanding (`G='git -c u=$x'`, `lit`) is
    // text, so the reading takes the value's words literally (headTokens).
    const named = (f) => !f.length || !(ASSIGNMENT_SPLIT_RE.test(f[0].text) || LEADING_KEYWORDS.has(f[0].text) ||
      f.some((p) => !p.literal && /[$`]/.test(p.text)));
    // Each value filled or walked as a reading costs one step-budget walk, and its other words count
    // as re-read text: a walk copies them, so a long tail (`… echo a a a …` ×1000) is priced by its
    // size, not one unit (codex pass 3: 4,097 walks over a 1,000-word tail took 3.5 s).
    const restChars = w.slice(1).reduce((n, t) => n + t.text.length + 1, 0);
    const charge = () => {
      if (meter === null || meter.out) return;
      if (++meter.walks > BUDGET_WALKS) overBudget();
      meter.chars += restChars;
      if (meter.chars - meter.base > BUDGET_REREAD) overBudget();
    };
    // The fill below needs one command named by every value. Otherwise (2026-11-04, brief 4: values
    // naming DIFFERENT commands, `G=echo; if …; then G=git; fi; $G clean -fd`, or a value that is
    // empty, `G=git; if …; then G=; fi`) each value that names a command is walked as an alternative
    // reading (alternatives: each in its own scope, moved back in place when none changes directory),
    // never as an `alt` of one command: a consumer reading `alt` as "same command, other value" seeds a
    // cd's candidates from the cd before it and would drop the cwd the non-cd value leaves in place
    // (2026-10-11, W18 / W19). Then the head is declined in place exactly as before this change —
    // listed unknown, each value's words scanned for writes (`R=echo; R=read; $R F`) — so every
    // consumer keeps the reading it saw before (its directory and its unknown-head arm) and the
    // readings only add commands (F1). A value that cds keeps its reading in its own scope. A
    // reading's assignments are rolled back (`${N:=w}` candidates too), with the PATH HINTS state and
    // the write marks (poison, poisonAll, sourced, assignment flows), and the decline's write scan
    // stands in, so the state every consumer saw before is kept and the readings only add records: a
    // reading's `export IFS=:` made a later `H=git; $H clean -fd` decline on the literal IFS (self-review
    // of C3), its `export F=y` dropped the hint the push rule judges `git push origin $F` by (pass 4),
    // and its `bash -c 'source x'` did the same through `sourced` (pass 5; pathExpr gives no hint once
    // anything is sourced). One walk charged per reading.
    // Inside such a reading a second head of this kind is declined without readings (`G=command;
    // G=env; $G $G … git`: readings of readings grow as values^uses — 12 uses of a 4-value G made
    // 69,581 records and took 1.3 s under the step budget).
    if (this.vars.has('IFS') || forms.some((f) => !named(f)) || forms.some((f) => !f.length) || new Set(forms.map((f) => f[0].text)).size > 1) {
      // In a string naming core.hooksPath too since 2026-11-11: the guard's MISSING DIRECTORY rule took the
      // FIRST earlier ln / git worktree add landing at a path, so a reading's `ln -s /tmp L` shadowed a later
      // real one into an enrolled repo (brief 4's pass 4), and this branch was withheld there; it now judges
      // every one that lands there.
      // Under any IFS assignment a value naming one command takes this branch too, where without IFS it is filled in
      // place and its words' own heads read. So there a head with ONE reading does not count as a nesting level: a chain
      // of single readings is linear, as the in-place fill is (`IFS=:; G=command; H=git:reset; $G $H --hard`, reviews 1
      // and 2), while a head with several readings blocks the readings of the heads inside them, as without IFS (an
      // earlier candidate let one more level nest under several readings, and review 4's 3 KB strict-mode installer,
      // `IFS=$'\n\t'` with a 4-valued `$SUDO` before a 6-valued `$PKG` on 125 use lines, exhausted the step budget). A
      // value the default IFS and a literal IFS split differently is two readings (`S=sudo:-E` under `IFS=:`, `S='sudo
      // -E'` under `IFS=$'\n\t'`), so a head behind it is blocked; without IFS the top-level argument fill reads that
      // head as an argument too, which an IFS assignment turns off (arguments stay unknown: filed, the literal-IFS
      // argument brief).
      if (!this.mvReading) {
        const rest = w.slice(1);
        const alts = [];
        // One reading per value and IFS (LITERAL IFS); the same words read once.
        const seen = new Set();
        for (const ifs of ifsSplit) for (const v of vals) {
          const f = ifs === undefined ? headTokens(x, v.text + m[3], v.lit, empty) : ifsHeadTokens(x, v.text, m[3], v.lit, ifs);
          if (!named(f)) continue;
          let words = f.concat(rest);
          if (!words.length) continue;
          if (ifsSplit.length > 1) {
            const key = f.map((t) => `${+!!t.literal}${+!!t.noRun}${t.text}`).join('\0');
            if (seen.has(key)) continue;
            seen.add(key);
          }
          charge();
          if (spent()) return true;
          if (prefix.length) {
            this.recordWrites(prefix.concat(words));
            words = [{ ...words[0], noWrite: true }].concat(words.slice(1));
          }
          alts.push({ head: words });
        }
        if (alts.length) {
          const nest = this.vars.has('IFS') && alts.length === 1 ? 0 : 1;
          this.isolated(() => {
            this.mvReading += nest;
            try { const mv = this.alternatives(alts, [], ctx, via.concat(`$${name}`), depth, inBody); if (mv) this.headJoin = (this.headJoin || []).concat(mv); } finally { this.mvReading -= nest; }
          });
        }
      }
      return decline();
    }
    forms.forEach((head, k) => {
      // Charged as a reading is (2026-11-04, brief 4's review): a fill inside a fill's words
      // (`H=command; H=command; …; $H $H … git`) grew as values^uses, uncharged — 7 uses of four
      // values made 31,397 records in 1.1 s at walks = 2.
      charge();
      if (spent()) return;
      const start = this.commands.length;
      // Behind a wrapper the words as written decide whether a builtin runs (`env $R F` with
      // R=read writes nothing): the walk below sees only the value's words, so its write scan is
      // skipped (noWrite) and this one, with the prefix, stands in.
      if (prefix.length) {
        this.recordWrites(prefix.concat(head, w.slice(1)));
        head = [{ ...head[0], noWrite: true }].concat(head.slice(1));
      }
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
  resolveHead(w, ctx, via, depth, inBody, prefix = []) {
    const x = w[0];
    const m = HEAD_REF_RE.exec(x.text);
    if (!m || (x.subs || []).length) return false;
    const name = m[1] || m[2];
    // A same-string IFS assignment changes how the value splits; do not guess.
    if (this.vars.has('IFS')) return false;
    const values = this.vars.get(name);
    if (!values || !values.length || this.resolving.includes(name)) return false;
    // Bash's reading of a body that escapes a `$` (escInner): a spliced head whose values are not
    // plain words is code the outer shell splices in; its writes are scanned (scanWrites) and the
    // head is taken as read: its commands are not listed, as under judgeHead (stated, HEAD-equal: the
    // raw reading HEAD walks still lists them where it sees the line), and it is not opaque either,
    // which the deny check would refuse. Walked per use instead, a value that assigns its own name grew
    // the table at every use (pass 37: 150 such values used 150 times, 2 KB, took the deny check past
    // 5 s; HEAD never reads these lines).
    if (this.inner && this.escInner && values.some((v) => v.subs.length || !plainValue(v.text + m[3]))) {
      if (values.some((v) => v.subs.length)) this.poisonAll = true;
      this.scanWrites(name, values, m[3], via, depth);
      return true;
    }
    // A value read from files is the file residual; the literal values are still walked.
    if (values.some((v) => v.subs.length && !this.fileReadOnly(v.subs))) return false;
    if (values.some((v) => v.subs.length)) this.markers.add('file-residual');
    if (depth + 1 > MAX_DEPTH) {
      this.markers.add('opaque');
      this.opaque.push({ via, text: w.map((t) => t.text).join(' '), reason: 'nesting too deep' });
      return true;
    }
    // Behind a wrapper that runs no builtin (`env $R F`) a value's head runs no write here. A value
    // parsed as code there still counts its writes (stated, fail closed).
    const ext = !this.runsBuiltin(prefix);
    const empty = this.emptyForm(x, name, values, prefix, inBody);
    const alts = values.filter((v) => !v.subs.length).flatMap((v) => this.readings(x, v.text + m[3], v.lit, empty))
      .map((a) => (ext && a.head && a.head.length ? { head: [{ ...a.head[0], noWrite: true }].concat(a.head.slice(1)) } : a));
    const sub = via.concat(`$${name}`);
    this.resolving.push(name);
    try {
      // A reading changed directory: the reading before this change runs in place (alternatives).
      // It re-walks each value with the other words joined, quoting lost — kept only here, where
      // a directory is at stake, so its directory effects reach every consumer unchanged.
      const mv = this.alternatives(alts, w.slice(1), ctx, sub, depth, inBody);
      if (mv) {
        const rest = w.slice(1).map((t) => t.text).join(' ');
        for (const v of values) {
          if (v.subs.length) continue;
          const head = v.text + m[3];
          this.walk(rest ? `${head} ${rest}` : head, sub, depth + 1, true);
        }
        this.emitJoin(mv);
      }
    } finally { this.resolving.pop(); }
    // An unmodelled write may have replaced every value walked above: the head is also unknown.
    if (this.poisoned(name)) {
      this.markers.add('opaque');
      this.opaque.push({ via, text: w.map((t) => t.text).join(' '), reason: 'unmodelled write' });
    }
    return true;
  }

  // The readings of one value in a `$NAME` head's place. Word-split, as the shell that runs the
  // command splits an expansion. When the value is not plain words and the body may have reached
  // its shell already expanded (`eval "$S"`, `bash -c "$S"`: this.inner false), also parsed as
  // code, as that shell parses spliced text. Which reading bash takes is decided per reference;
  // a head `bodyProv` places takes the split alone, and where the extractor cannot tell it keeps both (a live head
  // keeps both too: ruling F3, 2026-11-05, only an inert head loses the code reading). A first
  // word written as an assignment or a reserved word is a command name after expansion
  // (`generated`); the written reading (stripped) stays beside it.
  readings(x, text, lit, empty) {
    const r = [];
    const toks = headTokens(x, text, lit, empty);
    if (toks.length && (ASSIGNMENT_RE.test(toks[0].text) || LEADING_KEYWORDS.has(toks[0].text) || CLAUSE_KEYWORDS.has(toks[0].text))) {
      r.push({ head: headTokens(x, text, lit).map((t, i) => (i === 0 ? { ...t, generated: true } : t)) });
    }
    r.push({ head: toks });
    if (!this.inner && !this.inertHead(x) && !plainValue(text)) r.push({ code: text });
    return r;
  }

  // PROVENANCE: what a body may read from its one operand word: { text, inert, empty }, or null. The variable table is
  // flow-blind and values reach code in ways no table sees, so "known" cannot be argued in general: `exactCmd` holds only for
  // a bare `eval` or `bash` written whole, last in a string of plain assignments, nothing else in it (no loop or function that
  // changes a value after the use, no pipe that turns echoed data into code, no not-found handler, no backquotes, which
  // strip the `\` of `\$S`, no redirection, wrapper or second operand), and the word must be one of two exact shapes:
  //   HEAD_SHAPE  `eval` of `"\$S $X…"`, `$S` held back and its value `:; …`, every other reference live. `bash -c` is not read
  //               this way: a value never exported is empty there (`S=';'; bash -c "\$S git reset --hard"` runs the reset).
  //   ECHO_SHAPE  `eval` or `bash -c` of one double-quoted string of nothing but `echo` commands, any of their references
  //               held back: data goes nowhere.
  // Every value of every name in the word is a literal of its own (no `$`, backquote, backslash or substitution), a live one
  // plain words as well: a live `eval` re-reads the rest, so the pasted reading always runs (pasteReading).
  bodyProv(ops, shellWord) {
    if (!this.opts.provenance || !this.exactCmd || ops.length !== 1) return null;
    const x = ops[0];
    if ((x.subs || []).length) return null;
    const empty = shellWord && this.soleCmd && witnessed(x) ? emptyBody(x) : null;
    if (empty) return { text: x.text, inert: null, empty };
    if (!(x.expBare || x.expDouble)) return null;
    const w = witnessed(x);
    // One double-quoted string, whole: the shapes below are read on the dequoted text, which keeps no quote boundary.
    if (!w || !ONE_DQ_RE.test(x.frags.raw)) return null;
    const head = !shellWord && HEAD_SHAPE_RE.test(w.text);
    if (!head && !ECHO_SHAPE_RE.test(w.text)) return null;
    const inert = new Set();
    for (let i = 0; i < w.text.length; i++) if (w.text[i] === '$' && (w.kinds[i] === 1 || w.kinds[i] === 3)) inert.add(i);
    if (!inert.size || (head && !(inert.size === 1 && inert.has(0)))) return null;
    const refs = scanRefs(w.text, false);
    // A `$` no reference scan reads (`$#`, `$!`, `$-`) has no value here.
    if (refs.length !== (w.text.match(/\$/g) || []).length) return null;
    const heldNames = new Set();
    const liveRefs = new Map();
    for (const r of refs) {
      if (r.op !== undefined) return null;
      if (inert.has(r.start)) heldNames.add(r.name); else liveRefs.set(r.name, (liveRefs.get(r.name) || 0) + 1);
    }
    // This reading must add no refusal, and base never pastes here: one value a name and a pasted text under BODY_VALUE_CAP
    // keep the paste, its records and the plainValue below far from every budget, so that plainValue stays off the meter.
    let pastedChars = w.text.length;
    let codeHeld = false;
    for (const name of new Set([...heldNames, ...liveRefs.keys()])) {
      const vals = this.vars.get(name);
      if (!vals || vals.length !== 1 || this.poisoned(name) || this.assignDefaults.has(name)) return null;
      if (vals.some((v) => v.subs.length || /[$`\\]/.test(v.text))) return null;
      pastedChars += vals[0].text.length * Math.max(1, liveRefs.get(name) || 0);
      if (pastedChars > BODY_VALUE_CAP) return null;
      const plain = offMeter(() => vals.every((v) => plainValue(v.text)));
      // A live value is pasted into text the shell reads again: no glob (a file's name would rewrite the body).
      if (liveRefs.has(name) && !vals.every((v) => LIVE_VALUE_RE.test(v.text))) return null;
      if (heldNames.has(name) && !plain) codeHeld = true;
      // HEAD_SHAPE: the first field is a command no one has (`:;`). Any other first field is real: word-split, `git clean -fde;`
      // still runs git, and `-fde;` is flags to it.
      if (head && heldNames.has(name) && vals.some((v) => !v.text.startsWith(':; '))) return null;
    }
    // Held-back references whose values are all plain words change nothing HEAD does: no code reading, no paste trigger.
    return codeHeld ? { text: x.text, inert, empty: null } : null;
  }

  // The head opening such a body, in a walk of exactly that text: the inner shell expands it, so it word-splits and is
  // never parsed as code. Anything else (a later head, a word built later, a nested body) keeps both readings.
  inertHead(x) {
    const p = this.walkProv;
    return !!p && !!p.inert && x.start === 0 && p.inert.has(0) && p.text.slice(0, x.end) === x.text;
  }

  // PROVENANCE: the head an exact `bash -c` body opens with, 'lead' or 'tail', or null. The variable table is flow-blind, so
  // it cannot say what G holds at this head (`G=env bash -c 'false && G=; $G"" git reset --hard'`, `f() { $G"" x; }; G=env; f`):
  // only the one assignment right before it can. So the whole call is exactly `bash -c '<NAME>=<value>; <head>…'` (bodyProv).
  emptyForm(x, name, vals, prefix, inBody) {
    const e = this.walkProv && this.walkProv.empty;
    if (!e || !inBody || prefix.length || name !== e.name || x.start !== e.at || x.end !== e.end) return null;
    if (vals.length !== 1 || vals[0].subs.length || vals[0].text !== e.value || !witnessed(x)) return null;
    return e.form;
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
    const moved = [];
    for (const a of alts) {
      const scope = this.newScope();
      const start = this.commands.length;
      this.scope = scope;
      try { one(a); } finally { this.scope = parent; }
      ranges.push([start, this.commands.length, scope]);
      if (this.commands.slice(start).some((c) => c.scope === scope && movesDir(c))) moved.push(scope);
    }
    if (!moved.length) {
      for (const [start, end, scope] of ranges) {
        for (let k = start; k < end; k++) if (this.commands[k].scope === scope) this.commands[k].scope = parent;
      }
      return false;
    }
    return moved;
  }

  // DIRECTORY JOINS: the commands after this point may also run in the state each named reading scope
  // ended in. A record of no words carrying `join`; split out of `commands` at the end (extractOnce).
  emitJoin(scopes) {
    if (scopes && scopes.length) this.commands.push({ words: [], via: [], scope: this.scope, join: scopes.slice() });
  }

  // A `$NAME` head the outer shell spliced into a body as TEXT (`eval "$S"`, `bash -c "$S x"`),
  // whose value is not plain words: the value is parsed as code, as the inner shell parses it,
  // and the words after the head stay as tokenized: a marker word stands in for them and
  // A `$NAME` head's values walked as code for their writes only: what the walk lists (commands,
  // opaque bodies, redirects, markers, assignments) is rolled back, its marks are kept (F5). Once per
  // value list, generation, length and suffix, so repeated uses scan once; the assignments roll back
  // through a journal of their own, never a whole-table mark.
  // A scan cut short by its cap. Under judgeHead (the git guard) every name is written: fail closed, its
  // push and reset arms judge the words. The library default reads only bash's heredoc reading here, a
  // reading HEAD never had: marking every name there made the deny check refuse bodies HEAD allows
  // (pass 38: 17 uses of a self-assigning value, 94 bytes), so it marks nothing more — never below HEAD,
  // whose raw reading it keeps.
  scanTrip() { if (this.opts.judgeHead) this.poisonAll = true; }

  scanWrites(name, vals, sfx, via, depth) {
    if (this.resolving.includes(name)) return;
    let seen = scanMemo.get(vals);
    if (!seen) scanMemo.set(vals, (seen = new Map()));
    const base = `${this.id}:${vals.gen || 0}:${vals.length}`;
    let sfxs = seen.get(base);
    if (!sfxs) seen.set(base, (sfxs = new Set()));
    if (sfxs.has(sfx)) return;
    // A new suffix rescans the value; past SCAN_SUFFIXES of them every name is written instead (fail
    // closed): 650 distinct suffixes on one 9,000-command value took the git guard past 5 s (pass 36).
    if (sfxs.size >= SCAN_SUFFIXES) { this.scanTrip(); return; }
    // Past SCAN_BUDGET scans of one value list in one extraction, whatever its generation, every name
    // is written instead: a value that assigns its own name is cut back and re-generated by each
    // scan's rollback, so a per-generation memo rescanned it at every use (pass 37: 200 uses of a
    // self-assigning value over another, 2 KB, took the git guard past 5 s).
    const total = `${this.id}#`;
    const count = seen.get(total) || 0;
    if (count >= SCAN_BUDGET) { this.scanTrip(); return; }
    if (!this.onSide) seen.set(total, count + 1);
    // Not memoised inside an isolated reading, whose marks are put back (as decline's `uses`).
    if (!this.isolating) sfxs.add(sfx);
    const n = { c: this.commands.length, o: this.opaque.length, r: this.redirects.length, m: new Set(this.markers) };
    const outer = this.journal;
    const j = new Map();
    this.journal = j;
    this.resolving.push(name);
    const saved = this.inner;
    this.inner = true;
    try { for (const v of vals.slice()) this.walk(v.text + sfx, via.concat(`$${name}`), depth + 1, true); } finally {
      this.inner = saved;
      this.resolving.pop();
      this.journal = outer;
      this.journalRestore(j);
      this.commands.length = n.c; this.opaque.length = n.o; this.redirects.length = n.r; this.markers = n.m;
    }
  }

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

  // ARGUMENT SPLICES (brief 2, 2026-10-14). The outer shell's expansion of a body's text, as the extractor
  // can know it. References are found with balanced braces (`${A:-${B}}`). One combination picks ONE
  // assignment for every name the text reaches — through expanding assignments and operands too — and
  // every value is then computed under that pick: a name has one value per expansion, and values derived
  // from it agree (`p="${pair%%:*}"`, `f="${rest%%:*}"` follow the same `pair`; corpus replay #13 of the
  // C8 battery: 36 independent picks overflowed where bash has 6; pass 2, F1.4: `$X`, `${X:-y}` and
  // `Y="$X $X"` read one X). Each occurrence applies its own operator to the picked value. Every text made
  // is charged to a work budget, past which the expansion stops at once with an overflow (fail closed) —
  // never after the hook's deadline (pass 2, F1.2). A name with no knowable value (unset here, maybe set
  // in the environment; read from a file; a value holding a substitution; one that refers to itself) is
  // left as written (F4), and one with a default is also read with its default.
  // The assignments a name may hold, or null when its value is not knowable.
  pasteEntries(name, frame) {
    if (/^(?:[0-9]+|[@*])$/.test(name)) {
      if (!frame) return null;
      if (name === '@' || name === '*') return [{ lit: true, text: frame.slice(1).join(' ') }];
      const v = frame[Number(name)];
      return [v === undefined ? { lit: true, unset: true, text: '' } : { lit: true, text: v }];
    }
    const vals = this.vars.get(name) || [];
    const dflts = this.assignDefaults.get(name) || [];
    if ((!vals.length && !dflts.length) || vals.some((v) => v.subs.length)) return null;
    const seen = new Set();
    const out = [];
    // One entry per distinct value, carrying EVERY assignment's sequence number (pass 9, F1.1: a name set
    // back to an earlier text is still reassigned after a value derived in between).
    const byKey = new Map();
    for (const v of vals.concat(dflts)) {
      const k = (v.lit ? 'L' : 'E') + v.text;
      if (!byKey.has(k)) { byKey.set(k, { lit: v.lit, text: v.text, seq: v.seq, seqs: [] }); out.push(byKey.get(k)); }
      byKey.get(k).seqs.push(v.seq);
    }
    // Only a `${N:=w}` default: N may hold a value from the environment, read as written too.
    if (!vals.length) out.push({ unknown: true, seq: -1, seqs: [-1] });
    return out.sort((a, b) => a.seq - b.seq);
  }

  // The texts the outer shell makes of `text` (heredoc: escaped references skipped, the text around the
  // values unescaped). `onRef(ref, value)` sees every occurrence's chosen value (pasteReading's trigger).
  pasteExpand(text, px, heredoc, onRef) {
    // A reference the outer shell leaves alone is the inner shell's (PROVENANCE, bodyProv): nothing is pasted for it.
    const refs = px.inert ? scanRefs(text, heredoc).filter((r) => !px.inert.has(r.start)) : scanRefs(text, heredoc);
    const plain = (t) => (heredoc ? t.replace(/\\([$`\\\n])/g, (_, c) => (c === '\n' ? '' : c)) : t);
    if (!refs.length) return [plain(text)];
    const order = [];
    const entries = new Map();
    const seen = new Set();
    const visitText = (t) => { for (const r of scanRefs(t, false)) visitRef(r); };
    const visitRef = (r) => {
      add(r.name);
      if (r.indirect) for (const e of entries.get(r.name) || []) if (e.lit && /^[A-Za-z_][A-Za-z0-9_]*$/.test(e.text)) add(e.text);
      if (r.op && r.op !== ':' && r.dflt.includes('$')) visitText(r.dflt);
    };
    const add = (n) => {
      if (seen.has(n)) return;
      seen.add(n);
      const es = this.pasteEntries(n, px.frame);
      if (!es) return;
      entries.set(n, es);
      order.push(n);
      for (const e of es) if (!e.lit && !e.unknown && !e.unset) visitText(e.text);
    };
    for (const r of refs) visitRef(r);
    let picks = [new Map()];
    for (const n of order) {
      const es = entries.get(n);
      if (es.length > 1) picks = picks.flatMap((m) => es.map((e) => new Map(m).set(n, e)));
      else for (const m of picks) m.set(n, es[0]);
      if ((px.work += picks.length) > px.limit || picks.length > PASTE_CAP) throw PASTE_OVERFLOW;
    }
    const out = [];
    for (const m of picks) {
      const memo = new Map();
      // A name's values under this pick, as seen at time `before` (an assignment's seq; Infinity at the
      // body): null when unknown (left as written); a list, since an unknown name's default inside an
      // expanding value reads both ways. An expanding value reads the assignments made BEFORE it (pass 8,
      // F1.1 / F1.2: `P="$X"` before `X` changes reads the old X; `X="$X more"` reads X's earlier value):
      // the pick's own entry when it is one of them and the name has none after (correlated: `p` and `f`
      // derived from one `pair`), else every earlier entry, each in turn.
      const evalEntry = (n, e) => {
        if (e.unknown) return null;
        if (e.unset) return [UNSET];
        if (e.lit) return [e.text];
        const key = n + '\0' + e.seq;
        if (memo.has(key)) return memo.get(key);
        memo.set(key, null);
        const vs = this.pasteText(e.text, scanRefs(e.text, false), false, (k) => valueAt(k, e.seq), undefined, px);
        memo.set(key, vs);
        return vs;
      };
      const valueAt = (n, before) => {
        const es = entries.get(n);
        if (!es) return null;
        const picked = m.get(n);
        const earlier = es.filter((e) => !e.seqs || e.seqs.some((q) => q < before));
        const later = es.some((e) => e.seqs && e.seqs.some((q) => q >= before));
        let chosen;
        if (!later && picked && earlier.includes(picked)) chosen = [picked];
        else chosen = earlier;
        if (!chosen.length) return null;
        const out = [];
        for (const e of chosen) { const vs = evalEntry(n, e); if (!vs) return null; out.push(...vs); }
        return [...new Set(out)];
      };
      const valueOf = (n) => valueAt(n, Infinity);
      // A name whose value under this pick is still a list (an unknown name's default inside its value,
      // several earlier entries) takes ONE member for every occurrence (pass 10, F5.1: seven uses of
      // `X=${X:-main}` made 2^7 texts).
      let combos = 0;
      const expand = (fixed) => {
        let need = null;
        const vOf = (n) => {
          if (fixed.has(n)) return fixed.get(n);
          const vs = valueOf(n);
          if (vs && vs.length > 1) { if (!need) need = [n, vs]; return [vs[0]]; }
          return vs;
        };
        // One pass: its texts are kept when no name was still a list; otherwise each member is expanded in
        // turn, and the values this pass showed onRef (each list's first member) are those of the first
        // of them, so the trigger sees nothing a kept text does not (C14: two passes per combination
        // doubled the work charged).
        const made = this.pasteText(text, refs, heredoc, vOf, onRef, px);
        if (need) {
          for (const v of need[1]) expand(new Map(fixed).set(need[0], [v]));
          return;
        }
        if (++combos > PASTE_CAP) throw PASTE_OVERFLOW;
        for (const t of made) out.push(t);
        if (out.length > PASTE_WORK) throw PASTE_OVERFLOW;
      };
      expand(new Map());
    }
    const uniq = [...new Set(out.map(stripRaw))];
    if (uniq.length > PASTE_CAP) throw PASTE_OVERFLOW;
    return uniq;
  }

  // `text` with its references `refs` replaced by their values under one pick (`valueOf`).
  pasteText(text, refs, heredoc, valueOf, onRef, px) {
    if ((px.depth = (px.depth || 0) + 1) > PASTE_DEPTH) throw PASTE_OVERFLOW;
    try { return this.pasteTextAt(text, refs, heredoc, valueOf, onRef, px); } finally { px.depth--; }
  }

  pasteTextAt(text, refs, heredoc, valueOf, onRef, px) {
    const plain = (t) => (heredoc ? t.replace(/\\([$`\\\n])/g, (_, c) => (c === '\n' ? '' : c)) : t);
    const sub = (t) => this.pasteText(t, scanRefs(t, false), false, valueOf, onRef, px);
    let texts = [''];
    let last = 0;
    for (const r of refs) {
      const lit = plain(text.slice(last, r.start));
      last = r.end;
      let vals;
      let known = valueOf(r.name);
      // `${!N}`: the values of the variables N's values name; `${N[i]}` of an assigned name is not
      // computable (arrays are not modelled): the body overflows (fail closed, pass 8, F1.4).
      if (r.element && (known || this.vars.has(r.name) || this.poison.has(r.name) || this.poisonAll)) throw PASTE_OVERFLOW;
      if (r.indirectOp && (known || this.poison.has(r.name))) throw PASTE_OVERFLOW;
      if (r.element) known = null;
      if (r.indirect && known) {
        const t = [];
        for (const v of known) {
          // A positional or special parameter, or a name the closure did not reach: not computable here.
          if (v === UNSET || !/^[A-Za-z_][A-Za-z0-9_]*$/.test(v)) throw PASTE_OVERFLOW;
          const tv = valueOf(v);
          if (!tv) { if (this.vars.has(v)) throw PASTE_OVERFLOW; t.length = 0; break; }
          t.push(...tv);
        }
        known = t.length ? [...new Set(t)] : null;
      }
      if (!known) {
        vals = [RAW_OPEN + r.raw + RAW_CLOSE];
        // `${U:-w}`, `${U:+w}` of an unknown name: both readings, as written and with w.
        if (r.op && r.dflt && (DEFAULT_OPS.has(r.op) || r.op === ':+' || r.op === '+')) { const d = sub(r.dflt); vals = vals.concat(d); if (onRef) for (const x of d) onRef(r, x); }
      } else {
        vals = [];
        for (const v of known) {
          const unset = v === UNSET;
          const empty = unset || v === '';
          if (!r.op) vals.push(unset ? '' : v);
          else if (DEFAULT_OPS.has(r.op)) { if (unset || (r.op[0] === ':' && empty)) vals.push(...sub(r.dflt)); else vals.push(v); }
          else if (r.op === ':+' || r.op === '+') { if (r.op === ':+' ? empty : unset) vals.push(''); else vals.push(...sub(r.dflt)); }
          else {
            const val = unset ? '' : v;
            const argSets = r.op[0] === '/' ? splitReplace(r.dflt, r.op).map((x) => sub(x)) : [r.op === ':' ? [r.dflt] : sub(r.dflt)];
            for (const a0 of argSets[0]) for (const a1 of argSets[1] || [undefined]) {
              // One operator on one value is computed once per reading (pass 10, F1.4).
              const k = r.op + '\0' + a0 + '\0' + a1 + '\0' + val;
              if (!px.ops) px.ops = new Map();
              if (!px.ops.has(k)) {
                const opArgs = [stripRaw(a0), a1 === undefined ? a1 : stripRaw(a1)];
                const steps = opSteps(stripRaw(val), r.op, opArgs);
                if (steps > OP_STEPS) throw PASTE_OVERFLOW;
                px.work += 1 + Math.floor(steps / 4096);
                if (px.work > px.limit) throw PASTE_OVERFLOW;
                px.ops.set(k, applyOp(stripRaw(val), r.op, opArgs));
              }
              vals.push(px.ops.get(k));
            }
          }
        }
        vals = [...new Set(vals)];
        if (onRef) for (const x of vals) onRef(r, x);
      }
      texts = texts.flatMap((t) => vals.map((x) => t + lit + x));
      if ((px.work += texts.length) > px.limit || texts.length > PASTE_CAP) throw PASTE_OVERFLOW;
      if (texts.some((t) => t.length > PASTE_LENGTH)) throw PASTE_OVERFLOW;
    }
    return texts.map((t) => t + plain(text.slice(last)));
  }

  // One more reading of a body the outer shell expanded: its references' values pasted into the text, as
  // the outer shell pastes them, when an occurrence outside a segment's own command word takes a value
  // that changes what the inner shell parses there (operator F2; refKinds / kindTriggers). Each text is walked as the inner shell's own
  // (`inner`), in a scope of its own opened before the baseline walk (it starts where the body starts; a
  // cd in it moves nothing else), its records tagged with the pasted names ahead of any route tag the walk
  // adds (`$X`, positionals braced: `${1}`, so gh-issue-write reads them as not fully known, S2). Its
  // assignments are undone in every consumer and the names its VALUES write marked written (pass 2, F1.1: a kept IFS or
  // value made a later baseline command unreadable in the library default; brief 1's F4 counts a child
  // shell's writes too). `env -S` only splits its text into words (envSplit); a heredoc skips a reference
  // its raw text escapes, its line continuations joined first (mode 'heredoc').
  pasteReading(text, via, depth, frame, mode, rest, inert) {
    // pasteOwnWrites' control walk pastes nothing (its readings would be refunded, so uncapped; pass 7).
    if (this.pasteCtl) return;
    if (mode === 'heredoc') text = joinContinuations(text);
    // The per-extraction budgets spent: overflow only for a body that would have triggered (pass 3).
    if (this.pasteBudget <= 0 || this.pasteBytes <= 0 || this.pasteWork <= 0 || this.pasteRecords < 0 || this.pasteGuard < 0) { if (this.pasteTriggers(text, frame, mode)) this.pasteOverflow(text, via); return; }
    const px = { frame, work: 0, limit: this.pasteWork, vals: new Set(), inert };
    let kinds = null;
    const unesc = (t) => t.replace(/\\([$`\\\n])/g, (_, c) => (c === '\n' ? '' : c));
    const getKinds = () => kinds || (kinds = mode === 'heredoc' ? refKinds(unesc(text), text) : refKinds(text));
    let trigger = false;
    const used = new Set();
    let texts;
    try {
      texts = this.pasteExpand(text, px, mode === 'heredoc', (r, v) => {
        if (v !== RAW_OPEN + r.raw + RAW_CLOSE) px.vals.add(v);
        used.add(/^(?:[0-9]+|[@*])$/.test(r.name) ? `\${${r.name}}` : `$${r.name}`);
        if (!trigger && v !== RAW_OPEN + r.raw + RAW_CLOSE && kindTriggers(getKinds().get(r.name), v)) trigger = true;
      });
    } catch (e) {
      this.pasteWork -= px.work;
      // Any other failure is a form not computed here: the body is unreadable (fail closed; pass 10, F1.1:
      // an exception that left the extractor made the git guard fall back, the scope guard skip).
      if (e !== PASTE_OVERFLOW) { this.pasteOverflow(text, via); return; }
      // Past the budget nothing is known about the values: when any known value would have triggered, the
      // body is unreadable; a cut on plain values only (a long chain of paths) reads as HEAD reads it.
      let t = true;
      try { t = this.pasteTriggers(text, frame, mode); } catch { t = true; }
      if (t) this.pasteOverflow(text, via);
      return;
    }
    this.pasteWork -= px.work;
    // With a reference held back (PROVENANCE) the live values always run: a plain `eval` among them re-reads the rest.
    if (!trigger && !inert) return;
    const bytes = texts.reduce((n, t) => n + t.length, 0);
    if (texts.length > this.pasteBudget || bytes > this.pasteBytes) { this.pasteOverflow(text, via); return; }
    this.pasteBudget -= texts.length;
    this.pasteBytes -= bytes;
    // A name is marked written when the reading appends a VALUE for it the body's own text does not: the
    // text is walked once more with nothing pasted (a control, every trace of it taken back), and a value
    // the reading appends beyond the control's is a pasted value's write — any write form (`for F in`,
    // `read`, `declare`, `printf -v`, …), never prose that mentions `K=` (pass 6, F1.1), and still a write
    // when the body writes the same name elsewhere (pass 7: a subshell's, an uncalled function's or a dead
    // branch's `B=main` hid an eval'd value's `B=--force`). A value holding a substitution is a write
    // (fail closed). The body's own `B=main` re-walked is the control's too (pass 3, F1.2).
    const startAll = { c: this.commands.length, o: this.opaque.length, r: this.redirects.length };
    let own;
    try { own = this.pasteOwnWrites(mode === 'heredoc' ? unesc(text) : text, via, depth, mode, rest); } catch { this.pasteOverflow(text, via); return; }
    // Records a later reading of this body repeats word for word are dropped, when no reading changes
    // directory (pass 10, F5.3).
    const seenRec = new Set();
    let moved = false;
    const joinScopes = [];
    // The whole record but its scope (each reading's own): unknown / written / unresolvedAt indices and alt
    // marks count (pass 11, F1.1: a later reading's `-$F` left as written was dropped as a repeat of an
    // earlier quoted `-$F`, and the force push it could be went unjudged).
    // A reading's records share its `via` (every pasted name): serialized once per array, not once per record
    // (pass 13a: a body pasting 12,288 names took 7 s, n^2 in the names).
    const viaKey = new WeakMap();
    const recKey = (c) => {
      const { scope, via, pasted, ...rest } = c;
      let vk = '-';
      if (via !== undefined) { vk = viaKey.get(via); if (vk === undefined) { vk = JSON.stringify(via); viaKey.set(via, vk); } }
      return `${vk}\u0002${JSON.stringify(rest)}`;
    };
    const tagged = via.concat([...used]);
    for (const t of texts) {
      const n = { c: this.commands.length, o: this.opaque.length, r: this.redirects.length, d: this.defaultsMark() };
      const mark = this.varsMark();
      const scope = this.newScope();
      const saved = { scope: this.scope, inner: this.inner, esc: this.escInner };
      this.inner = true;
      this.escInner = false;
      let failed = false;
      try {
        if (mode === 'envS') { this.scope = scope; this.envSplit(t, tagged, depth, rest); } else this.walk(t, tagged, depth + 1, true, scope);
      } catch { failed = true; } finally {
        this.scope = saved.scope; this.inner = saved.inner; this.escInner = saved.esc;
        for (const [k, vs] of this.appended(mark)) {
          const mine = own.get(k);
          if (vs.some((v) => v.subs.length || !mine || !mine.has(v.text))) this.poisonAdd(k);
        }
        this.varsRestore(mark);
        this.defaultsRestore(n.d);
      }
      if (failed) {
        this.commands.length = startAll.c; this.opaque.length = startAll.o; this.redirects.length = startAll.r;
        this.pasteOverflow(text, via);
        return;
      }
      const added = this.commands.slice(n.c);
      if (added.some((c) => movesDir(c))) moved = true;
      if (added.some((c) => c.scope === scope && movesDir(c))) joinScopes.push(scope);
      // Redirect records index the command list (`at`), so a reading that added any keeps its records.
      if (!moved && this.redirects.length === n.r) {
        const keep = added.filter((c) => { const k = recKey(c); if (c.alt || !seenRec.has(k)) { seenRec.add(k); return true; } return false; });
        this.commands.length = n.c;
        this.commands.push(...keep);
      }
      const { count, gcost } = this.recordCost(n.c);
      if ((this.pasteRecords -= count) < 0 || (this.pasteGuard -= gcost) < 0) {
        this.commands.length = n.c; this.opaque.length = n.o; this.redirects.length = n.r;
        this.pasteOverflow(text, via);
        return;
      }
      // `pasted`: a record of this reading. Its via carries every pasted name, whether or not a value reached
      // it, so a consumer that reads the tag as "not fully known" (gh-issue-write) can tell a pasted reading's
      // copy of a plain call from a head read out of a variable (pass 19 / pass 20).
      for (let i = n.c; i < this.commands.length; i++) this.commands[i].pasted = true;
    }
    return joinScopes;
  }

  // What the records from `from` on charge the paste budgets. A chdir wrapper's reading paid its own pool.
  recordCost(from) {
    let count = 0;
    let gcost = 0;
    for (let i = from; i < this.commands.length; i++) {
      if (this.commands[i].reading) continue;
      count++;
      gcost += guardCost(this.commands[i]);
    }
    return { count, gcost };
  }

  // ARGUMENT SPLICES: the positional frame a body pasted here sees — the one a literal `set --` / `shift`
  // in this scope left (pass 8, F1.3), else the shell's own (null: unknown, left as written).
  frameHere() {
    // The nearest enclosing scope's frame: a subshell, pipeline stage or `$( )` shares its shell's
    // positionals (pass 9, F1.4); a child shell's scope always holds its own (body()).
    for (let sc = this.scope; sc; sc = sc.includes('.') ? sc.slice(0, sc.lastIndexOf('.')) : '') {
      if (this.pasteFrames.has(sc)) return this.pasteFrames.get(sc);
    }
    return this.positionals.length ? this.positionals[this.positionals.length - 1] : null;
  }

  recordPositionals(w) {
    if (!w.length) return;
    const head = w[0].text;
    const lit = (x) => !(x.subs || []).length && !x.expBare && !x.expDouble && !expUnknown(x);
    if (head === 'set') {
      let i = 1;
      while (i < w.length && /^[-+][A-Za-z]+$/.test(w[i].text) && w[i].text !== '--') { if (/o$/.test(w[i].text)) i++; i++; }
      // `--` ends the options; so does a bare `-`, which with no operands leaves the frame (pass 9, F1.5).
      const bare = i < w.length && w[i].text === '-';
      const dd = i < w.length && (w[i].text === '--' || bare);
      if (dd) i++;
      if ((!dd || bare) && i >= w.length) return;
      const cur = this.frameHere();
      const args = w.slice(i);
      this.pasteFrames.set(shellScope(this.scope), args.every(lit) ? [cur ? cur[0] : '', ...args.map((x) => x.text)] : null);
    } else if (head === 'shift') {
      const cur = this.frameHere();
      const n = w.length > 1 ? (/^\d+$/.test(w[1].text) ? Number(w[1].text) : NaN) : 1;
      // A shift past `$#` fails and leaves the frame (bash).
      if (cur && !Number.isNaN(n) && n > cur.length - 1) return;
      this.pasteFrames.set(shellScope(this.scope), cur && !Number.isNaN(n) ? [cur[0], ...cur.slice(1 + n)] : null);
    }
  }

  // The values a body's own text writes, per name, walked as the inner shell's text with nothing pasted;
  // every record, mark, scope effect and value it leaves is taken back.
  pasteOwnWrites(text, via, depth, mode, rest) {
    const n = { c: this.commands.length, o: this.opaque.length, r: this.redirects.length, ov: this.overflow.length };
    const keep = { markers: new Set(this.markers), poison: new Set(this.poison), all: this.poisonAll, scope: this.scope, inner: this.inner, esc: this.escInner };
    const keepBudget = [this.pasteBudget, this.pasteBytes, this.pasteRecords, this.pasteWork, this.pasteGuard];
    const keepDefaults = this.defaultsMark();
    const keepFrames = new Map(this.pasteFrames);
    const mark = this.varsMark();
    let grown = new Map();
    const scope = this.newScope();
    this.inner = true;
    this.escInner = false;
    this.pasteCtl = true;
    try {
      if (mode === 'envS') { this.scope = scope; this.envSplit(text, via, depth, rest); } else this.walk(text, via, depth + 1, true, scope);
    } finally {
      this.pasteCtl = false;
      grown = new Map([...this.appended(mark)].map(([k, vs]) => [k, new Set(vs.map((v) => v.text))]));
      this.varsRestore(mark);
      this.commands.length = n.c; this.opaque.length = n.o; this.redirects.length = n.r; this.overflow.length = n.ov;
      this.markers = keep.markers; this.poison = keep.poison; this.poisonAll = keep.all;
      this.scope = keep.scope; this.inner = keep.inner; this.escInner = keep.esc;
      [this.pasteBudget, this.pasteBytes, this.pasteRecords, this.pasteWork, this.pasteGuard] = keepBudget;
      this.defaultsRestore(keepDefaults);
      this.pasteFrames = keepFrames;
    }
    return grown;
  }

  // Whether an argument-position reference's DIRECT literal value is not plain words — the overflow test
  // when the full expansion was cut short (no expansion, so it costs one look per name).
  pasteTriggers(text, frame, mode) {
    if (mode === 'heredoc') text = joinContinuations(text);
    const kinds = mode === 'heredoc' ? refKinds(text.replace(/\\([$`\\\n])/g, (_, c) => (c === '\n' ? '' : c)), text) : refKinds(text);
    // Defaults are read too (pass 3, F5.2: a 65-value overflow whose dangerous value is reached only
    // through `${A:-$B}` read as plain and failed open): a reference inside an argument-position default
    // counts, and a default that would trigger by itself does (fail closed). A known value under any
    // other operator is judged as it stands (the operator only cuts or recases it).
    // An expanding value (`X=${X:-main}`, `D="$HOME/x"`) is judged as the expansion judges it: its known
    // text, each reference in it standing for one plain word, then each reference's own values and
    // defaults (C14: its raw text read as a known value that is not plain words, so seven
    // `X=${X:-d}` defaults, 128 combinations past the cap, refused a body whose values are all plain;
    // pass 10, F2.1, fixed only the expansion's own trigger). One verdict per name and kind: a chain is
    // judged once per link and a name inside its own value (`X=${X:-d}`) is judged by its other values;
    // past PASTE_DEPTH links the body fails closed.
    const memo = new Map();
    let depth = 0;
    const judge = (kind, t) => {
      const refs = scanRefs(t, false);
      let known = '';
      let last = 0;
      for (const r of refs) { known += t.slice(last, r.start) + 'x'; last = r.end; }
      if (kindTriggers(kind, known + t.slice(last))) return true;
      if (++depth > PASTE_DEPTH) return true;
      try { return walk(refs, kind); } finally { depth--; }
    };
    const valueTriggers = (kind, v) => !v.subs.length && (v.lit ? kindTriggers(kind, v.text) : judge(kind, v.text));
    // A cut, substring or replacement of a value can start a word with a `#` the value holds mid-word, which
    // the inner shell reads as a comment (pass 11, F5.2: `${X#a}` of `a#b` hid the rest of its line).
    const CUT_OPS = /^(?:##?|%%?|:|\/[\/#%]?)$/;
    const walk = (refs, kindIn) => {
      for (const r of refs) {
        const kind = kindIn || kinds.get(r.name);
        // The text an operator puts in the value is judged as a value is: a default's or `:+`'s word, a
        // replacement (C14: `${A//x/;}` of a plain A pastes `;`, missed past the cap); the patterns of
        // the other operators only cut or recase it, their references still read.
        if (r.op && r.dflt && r.op !== ':') {
          const put = DEFAULT_OPS.has(r.op) || r.op === ':+' || r.op === '+' ? r.dflt : r.op[0] === '/' ? splitReplace(r.dflt, r.op)[1] : null;
          if (kind && put !== null && judge(kind, put)) return true;
          if (walk(scanRefs(r.dflt, false), kind)) return true;
        }
        if (!kind) continue;
        if (/^(?:[0-9]+|[@*])$/.test(r.name)) { if (frame && frame.slice(1).some((v) => kindTriggers(kind, v))) return true; continue; }
        if (r.element) { if (this.vars.has(r.name) || this.poison.has(r.name) || this.poisonAll) return true; continue; }
        if (r.indirectOp) { if (this.vars.has(r.name) || this.poison.has(r.name)) return true; continue; }
        if (r.indirect) {
          // `${!N}` with a known N: its target's values count; a target not computable here (N's value
          // expanding, a positional, a special parameter) fails closed (pass 9).
          for (const v of this.vars.get(r.name) || []) {
            if (v.subs.length) continue;
            if (!v.lit || !/^[A-Za-z_][A-Za-z0-9_]*$/.test(v.text)) return true;
            if ((this.vars.get(v.text) || []).some((t) => t.subs.length || !t.lit || kindTriggers(kind, t.text))) return true;
          }
          continue;
        }
        if (kind === 'word' && r.op && CUT_OPS.test(r.op) &&
          ((this.vars.get(r.name) || []).some((v) => v.text.includes('#')) || (this.assignDefaults.get(r.name) || []).some((d) => d.text.includes('#')))) return true;
        const key = r.name + '\0' + kind;
        if (memo.has(key)) { if (memo.get(key)) return true; continue; }
        memo.set(key, false);
        const vals = this.vars.get(r.name);
        // `${N:=w}` candidates count too (pass 10, F5.2), judged as values are.
        const hit = (vals && vals.some((v) => valueTriggers(kind, v))) ||
          (this.assignDefaults.get(r.name) || []).some((d) => (d.lit ? kindTriggers(kind, d.text) : judge(kind, d.text)));
        memo.set(key, hit);
        if (hit) return true;
      }
      return false;
    };
    return walk(scanRefs(text, mode === 'heredoc'), null);
  }

  // Too many readings (operator F5): the body is unreadable — an opaque entry for the library default's
  // consumers, and a `!` record in the --scoped stream, which the git guard refuses.
  pasteOverflow(text, via) {
    this.markers.add('opaque');
    this.opaque.push({ via, text, reason: 'too many readings' });
    this.overflow.push(this.scope);
  }

  // `env -S`'s own grammar (GNU env): words split on whitespace; '…' literal but for \\ and \'; "…" keeps \" \\ \$ \`
  // escapes; outside quotes \_ is a space, \t \n \r \f \v those characters, \c ends the text, any other
  // \x is x (`\_` outside quotes separates words); a word starting with # starts a comment; ${VAR} is env's own (left as written). The words
  // are ONE command, never parsed as shell code (`env -S "echo a; b"` echoes) — a shell they start
  // parses its own script (shell()).
  envSplit(text, via, depth, rest) {
    const words = [];
    let cur = null;
    let i = 0;
    while (i < text.length) {
      const c = text[i];
      if (/\s/.test(c)) { if (cur !== null) words.push(cur); cur = null; i++; continue; }
      if (c === '#' && cur === null) break;
      if (cur === null) cur = '';
      if (c === "'") {
        // Inside '…' GNU env still reads \\ and \' (pass 4).
        i++;
        while (i < text.length && text[i] !== "'") {
          if (text[i] === '\\' && (text[i + 1] === "'" || text[i + 1] === '\\')) { cur += text[i + 1]; i += 2; } else cur += text[i++];
        }
        if (i >= text.length) return;
        i++;
        continue;
      }
      if (c === '"') {
        i++;
        while (i < text.length && text[i] !== '"') {
          if (text[i] === '\\' && i + 1 < text.length && '"\\$`_'.includes(text[i + 1])) { cur += text[i + 1] === '_' ? ' ' : text[i + 1]; i += 2; } else cur += text[i++];
        }
        if (i >= text.length) return;
        i++;
        continue;
      }
      if (c === '\\' && i + 1 < text.length) {
        const n = text[i + 1];
        if (n === 'c') break;
        // Outside quotes `\_` separates words (GNU env; pass 2, F1.3); inside "…" it is a space.
        if (n === '_') { if (cur !== '') words.push(cur); cur = null; i += 2; continue; }
        cur += ({ _: ' ', t: '\t', n: '\n', r: '\r', f: '\f', v: '\v' })[n] ?? n;
        i += 2;
        continue;
      }
      cur += c;
      i++;
    }
    if (cur !== null) words.push(cur);
    const argv = words.map((t) => ({ ...PROBE_WORD, text: t })).concat(rest || []);
    if (argv.length) this.command([{ ...PROBE_WORD, text: 'env' }].concat(argv), emptyCtx(), via, depth + 1, true);
  }

  // A body: run it unless its text is not knowable. `subs` are the substitutions the outer
  // shell splices into the body before the inner shell parses it.
  // `child`: the body runs in another shell (bash -c, env -S, …), not this one (eval, trap).
  // `inner`: the body's text reached its shell unexpanded (see this.inner); omitted = expanded.
  body(text, subs, via, depth, child, inner, prov) {
    this.markers.add('body');
    const pf = this.pasteFrame;
    const off = this.pasteOff;
    const rest = this.envRest;
    // Taken on entry, like pasteFrame: a nested body reached by the pasted reading must not clear it
    // (pass 9, F1.6).
    const childArgv = this.pasteChildArgv;
    this.pasteChildArgv = undefined;
    this.pasteFrame = undefined;
    this.pasteOff = false;
    this.envRest = undefined;
    const envS = /^env -/.test(via[via.length - 1] || '');
    let pasteJoin;
    // ARGUMENT SPLICES: text the outer shell expanded before this shell parses it — read once more with
    // the values pasted in, before the baseline walk, so it starts where the body starts.
    // A substitution that only reads files is spliced out of `text` (the file residual) and the body walked
    // around it, so it is pasted too (pass 3, F1.1); any other substitution makes the body opaque.
    if (!inner && !off && (!(subs && subs.length) || this.fileReadOnly(subs))) {
      const frame = pf !== undefined ? pf : this.frameHere();
      pasteJoin = this.pasteReading(text, via, depth, frame, envS ? 'envS' : 'shell', rest, prov ? prov.inert : null);
    }
    // env -S as GNU env reads it (pass 4): split by its grammar, the words after the string appended, and
    // the whole argv run as env's own (`-u NAME`, `NAME=V`, a nested -S) — beside the shell reading below.
    // Its records run in env's own process, a scope of their own (a `cd` there moves no shell; pass 13a), and
    // are charged to the record budgets: each nested `env -S` reads its string both ways, so records double
    // per level. Past a budget the split is taken back and the body is unreadable (F5).
    const envFrom = this.commands.length;
    if (envS && !(subs && subs.length && !this.fileReadOnly(subs))) {
      const keep = { o: this.opaque.length, r: this.redirects.length, ov: this.overflow.length, scope: this.scope };
      this.scope = this.newScope();
      try { this.envSplit(text, via, depth, rest); } finally { this.scope = keep.scope; }
      const { count, gcost } = this.recordCost(envFrom);
      if ((this.pasteRecords -= count) < 0 || (this.pasteGuard -= gcost) < 0) {
        this.commands.length = envFrom; this.opaque.length = keep.o; this.redirects.length = keep.r; this.overflow.length = keep.ov;
        this.pasteOverflow(text, via);
      }
    }
    const envTo = this.commands.length;
    const scope = child ? this.newScope() : this.scope;
    if (child) this.pasteFrames.set(scope, childArgv !== undefined ? childArgv : (this.positionals.length ? this.positionals[this.positionals.length - 1] : null));
    const saved = this.inner;
    this.inner = !!inner;
    try {
      if (subs && subs.length && this.fileReadOnly(subs)) {
        // The spliced output is the file residual; the literal text around it still runs.
        this.markers.add('file-residual');
        this.walk(text, via, depth + 1, true, scope);
        if (!child) this.emitJoin(pasteJoin);
        return;
      }
      if (subs && subs.length) {
        this.markers.add('opaque');
        this.opaque.push({ via, text });
        // An opaque eval / trap body runs in this shell and can write any name.
        if (!child) this.poisonAll = true;
        return;
      }
      this.provNext = prov || null;
      this.walk(text, via, depth + 1, true, scope);
      // DIRECTORY JOINS: a pasted reading that changed directory, in this shell (eval, trap).
      if (!child) this.emitJoin(pasteJoin);
    } finally {
      this.inner = saved;
      // A command env's split gives exactly as the shell reading does is one command read twice: the
      // split's record is its alternative form (pass 12b). Every split record also carries `split`: a second
      // reading of text the shell reading already read, so a consumer counting commands (gh-issue-write's
      // `$seen`) counts the string once, as before the split existed, even where the two differ (the words
      // after the string join the split only: `env -S 'gh api user' --jq .login`, pass 18).
      if (envTo > envFrom) {
        const key = (c) => JSON.stringify(c, (k, v) => (k === 'scope' || k === 'alt' || k === 'split' || k === 'pasted' || k === 'reading' ? undefined : v));
        const shell = new Set(this.commands.slice(envTo).filter((c) => !c.reading).map(key));
        for (let i = envFrom; i < envTo; i++) {
          if (shell.has(key(this.commands[i]))) this.commands[i].alt = true;
          this.commands[i].split = true;
        }
      }
    }
  }

  // True when every substitution only reads files (see the header's residual). The answer depends
  // only on the substitution's text (a default-options extraction), so it is kept for the rest of
  // the top-level extraction: nested readers (`eval "$(… eval "$(…)" …)"`) re-asked by each walk of
  // each level are analysed once each, not once per walk per level (exponential with RUNTIME WRITES'
  // second walk: twelve levels took 4.6 s, past the scope guard's 2 s budget).
  fileReadOnly(subs) {
    return subs.every((sub) => {
      if (fileReadMemo && fileReadMemo.has(sub)) return fileReadMemo.get(sub);
      const r = this.fileReadOnlyOne(sub);
      if (fileReadMemo) fileReadMemo.set(sub, r);
      return r;
    });
  }

  fileReadOnlyOne(sub) {
    if (/<<|<\(|\/dev\/(?:stdin|fd\/)|\/proc\/self\/fd/.test(sub)) return false;
    let e;
    try { e = extractCommands(sub, { oneReading: true }); } catch { return false; }
    if (e.opaque.length || !e.commands.length || ['body', 'xargs', 'find-exec', 'path-assign'].some((k) => e.markers.has(k))) return false;
    // One pipeline (`sed -n … f | grep -v x`): its first stage reads a file, the rest the pipe.
    const pipeline = tokenize(sub).tokens.every((t) => t.kind !== 'sep' || t.text === '|');
    return e.commands.every((c, k) => readsOnlyFiles(c.words, !pipeline || k === 0));
  }

  walk(str, via, depth, inBody, scope) {
    if (meter !== null && !meter.out && ++meter.walks > BUDGET_WALKS) overBudget();
    // Any text walked, a decoded body included (`bash -c $'…\r…'`: codex review 27), may hold a carriage return.
    if (!this.hasCR && typeof str === 'string' && str.includes('\r')) this.hasCR = true;
    // The body whose word's positions these are (inertHead): this walk of exactly that text, no walk nested in it.
    const prov = this.provNext && this.provNext.text === str ? this.provNext : null;
    this.provNext = null;
    if (spent()) return;
    if (depth > MAX_DEPTH) {
      this.markers.add('opaque');
      this.opaque.push({ via, text: str, reason: 'nesting too deep' });
      return;
    }
    // The re-walk gate's references, from every text the walk parses (a body's dequoted text
    // spells `$F` where the string's own text does not: `eval 'x $'"F"`).
    for (const r of str.matchAll(REF_SCAN_RE)) this.refs.add(r[1]);
    if (!this.rematch && str.includes('=~')) this.rematch = true;
    if (!this.indirectSeen && INDIRECT_RE.test(str)) this.indirectSeen = true;
    if (!this.ifsAppend && /(?:^|[^A-Za-z0-9_])IFS\+=/.test(str)) this.ifsAppend = true;
    if (this.opts.pathHints && depth === 0 && this.hintRaw === undefined) {
      this.hintRaw = str;
      this.hintOffAll = HINT_OFF_RE.test(str);
    }
    const saved = this.scope;
    const savedProv = this.walkProv;
    if (scope !== undefined) this.scope = scope;
    this.walkProv = prov;
    try { this.walkSegments(str, via, depth, inBody); } finally { this.scope = saved; this.walkProv = savedProv; }
  }

  walkSegments(str, via, depth, inBody) {
    // Spans only for the string the caller passed in: every body below it is re-tokenized from
    // decoded text, whose indexes are not positions in that string.
    // MAY-NOT-RUN REGIONS read a reserved word only where bash does (unquoted, unescaped): the spans say so.
    const { tokens } = tokenize(str, { spans: (Boolean(this.opts.writeInfo) && depth === 0) || !!this.walkProv || !!this.opts.flowJoins });
    if (depth === 0) {
      const words = tokens.filter((t) => t.kind === 'word');
      const last = words.length ? words[words.length - 1].seg : -1;
      // Plain assignments, then one command, joined by `;` or a newline: nothing else in the string (bodyProv).
      // A carriage return is a blank to the tokenizer and a character to bash, a `<<x` with no body leaves no token, and `$"…"`
      // is looked up in a message catalog: such a string's words are not bash's, so no class reads it.
      this.oddRaw = /[\r<>]|\$"/.test(str);
      const head = words.find((t) => t.seg === last);
      // Every word of the command but its last, the operand bodyProv reads, is exactly what it says.
      const bareHead = !this.oddRaw && !!head && (head.text === 'eval' || head.text === 'bash') && words.filter((t) => t.seg === last).slice(0, -1).every(literalWord);
      this.flatLast = bareHead && tokens.every((t) => (t.kind === 'word' ? t.seg === last || plainAssignment(t) : t.kind === 'sep' && (t.text === ';' || t.text === '\n'))) ? last : -1;
      this.soleCmd = words.length === 3 && words.every((t) => t.seg === last) && this.flatLast === last &&
        tokens.every((t) => t.kind === 'word' || t.text === '\n');
    }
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
    // A list ended by `&` runs in a background subshell, so a cd in it never moves the shell that
    // runs what follows. When its `&` is read, what it recorded moves into a child scope.
    // lists[level] is where the open list at that nesting level began (level: subshells, compound
    // commands and case arms around it).
    const lists = [];
    let compound = 0;
    // MAY-NOT-RUN REGIONS sit on `scopes` too, but are no nesting level of their own (rdepth).
    let rdepth = 0;
    const level = () => scopes.length - rdepth + compound + state.caseDepth;
    const flow = this.opts.flowJoins ? this.flowTracker(scopes, (d) => { rdepth += d; }) : null;

    for (let s = 0; s <= maxSeg; s++) {
      const blank = !bySeg.has(s) && !heredocsBySeg.has(s);
      if (flow) flow.enter(s, { blank, sepAfter, segWords, state, str, segToks: bySeg.get(s) || [] });
      const base = scopes[scopes.length - 1];
      const from = { cmd: this.commands.length, red: this.redirects.length, base };
      if (!lists[level()]) lists[level()] = from;
      for (const x of segWords(s)) {
        if (HINT_OPEN.has(x.text)) { compound++; lists[level()] = from; }
        else if (HINT_CLOSE.has(x.text)) compound = Math.max(0, compound - 1);
        else if (!LEADING_KEYWORDS.has(x.text)) break;
      }
      // A pipeline stage runs in its own subshell.
      this.scope = base;
      if (PIPES.has(sepAfter.get(s)) || (s > 0 && PIPES.has(sepAfter.get(s - 1)))) this.scope = this.newScope();
      if (this.opts.pathHints && depth === 0 && !inBody) this.hintSegment(s, sepAfter, segWords, state, scopes.length);
      const caseBefore = state.caseDepth;
      const caseSeg = this.segment(s, { bySeg, heredocsBySeg, sepAfter, segWords, via, depth, inBody, state });
      this.scope = base;
      const sep = sepAfter.get(s);
      if (flow) flow.leave(s, { blank, caseSeg, caseBefore, sepAfter, bySeg, state });
      if (sep === '{') compound++;
      else if (sep === '}') compound = Math.max(0, compound - 1);
      else if (sep !== undefined && !HINT_LIST_SEPS.has(sep) && sep !== '(' && sep !== ')') {
        const l = lists[level()];
        if (l && sep === '&') this.background(l);
        lists.length = level();
      }
      if (caseSeg) continue;
      if (sep === '(') {
        const w = segWords(s);
        const syntactic = (w.length && ARRAY_OPEN_RE.test(w[w.length - 1].text)) ||
          (w.length && !segWords(s + 1).length && sepAfter.get(s + 1) === ')');
        parens.push(syntactic ? 'syntax' : 'subshell');
        if (!syntactic) { scopes.push(this.newScope()); if (flow) flow.push('paren'); }
      } else if (sep === ')' && parens.length) {
        const kind = parens.pop();
        // The regions inside the subshell end with it, before its scope goes.
        if (kind === 'subshell' && flow) flow.closeTo('paren');
        if (kind === 'subshell' && scopes.length > 1) scopes.pop();
      }
    }
    if (flow) flow.end();
  }

  /*
presteer-evidence: reports/2026-11-11-presteer-git-guard-missing-directory-first-link-evidence/presteer-release-1.json
  */
  // MAY-NOT-RUN REGIONS (flowJoins, `--scoped` only; brief 2026-11-04-git-guard-missing-directory-rule-takes-
  // the-first-link-only). The walk lists every command a string holds, whether or not bash runs it; a consumer
  // folding those records in order takes a cd that bash may skip as run. Each stretch of commands that may not
  // run is walked in a child scope of its own and JOINED back after it (DIRECTORY JOINS), so the scope keeps the
  // state it had (the stretch did not run) and gains the state the stretch ended in (it ran):
  //   - the operands after `&&` / `||` in an and-or list. A run of `&&` operands is one stretch (each runs only
  //     when the one before it ran: `[ -d x ] && cd x && git clean -fd` judges the clean in x alone); an operand
  //     after `||`, or an `&&` operand after an `||` one, starts a new stretch from the scope's joined state;
  //   - each body of an `if` (the `then`, `else` bodies; an `elif` and everything after it is a stretch inside
  //     the one before, as `else if` is). Each is joined where it ends, so a later sibling starts in the state
  //     the earlier one left as well as the one before it: the earlier is never run first by bash, but HEAD read
  //     the string in order, and dropping that state would allow what HEAD refused (`cd /tmp; if X; then cd -;
  //     else git clean -fd; fi`; never less strict without an operator ruling);
  //   - a `while` / `until` / `for` / `select` body (`do` … `done`, or a `for` / `select` brace body), walked once, as before;
  //   - each `case` arm, joined where it ends (so a `;&` / `;;&` fall-through, and every later arm, also starts in
  //     the state the arms before it ended in, as HEAD read them);
  //   - a function body (`f() …`, `function f …`): never run where it is defined, run at a call this walk does
  //     not model.
  // Only a stretch that changed directory (a cd / pushd / popd or a nested join at its own scope) leaves a join.
  // A stretch's scope id ends in an `r` step (`0.r3`): the same shell, unlike a subshell's numeric step, so the
  // git guard reads OLDPWD and the directory stack through it as they stood. Variable state is untouched (the
  // table stays flow-blind, as before), and so are the positionals: `set --` / `shift` in a stretch sets the
  // frame of the shell around it (shellScope), as before.
  // Stated over-refusals: the guard takes a cd as run when it may fail (filed), so `x || cd y` keeps both
  // states, and a function's body joins where it is defined, so `f() { cd /tmp; }; f; git clean -fd` keeps
  // the primary as a candidate. Residuals (HEAD-equal, stated): a loop body is walked once (a second pass's
  // relative cd is not seen); a `while` / `until` condition is taken as run once, before the body.
  flowTracker(scopes, rd) {
    const ex = this;
    const frames = [{ kind: 'top', op: null, r: null, and: false }];
    const parent = new Map();
    const top = () => frames[frames.length - 1];
    const cur = () => scopes[scopes.length - 1];
    // Whether a stretch moved, read once per record: each record is scanned by the stretch open when it was made
    // (`open` — innermost last), so nesting costs nothing extra.
    const open = [];
    // Per stretch step (`r<n>`): whether it moved, once it is closed (shared by every walk of the extraction).
    const movedOf = ex.regionMoved || (ex.regionMoved = new Map());
    const walkStart = ex.commands.length;
    const step = (sc) => sc.slice(sc.lastIndexOf('.') + 1);
    const scan = (r) => {
      const cmds = ex.commands;
      // `dirs -c` moves the directory stack only, which a later popd reads: it counts too.
      if (!r.moved) for (let k = r.from; k < cmds.length; k++) if (cmds[k].scope === r.sc && (movesDir(cmds[k]) || cmds[k].words[0] === 'dirs')) { r.moved = true; break; }
      r.from = cmds.length;
    };
    const openRegion = (p) => {
      // Past REGION_DEPTH nested stretches the extraction stops (STEP BUDGET: the git guard refuses `!!`): each
      // level lengthens every scope id the guard walks.
      if (open.length >= REGION_DEPTH && meter !== null) meter.out = true;
      if (open.length) scan(open[open.length - 1]);
      // An `r` step: the same shell (the git guard reads OLDPWD and the directory stack through it as they were).
      // Its own counter, so every other scope id stays as it was.
      ex.regionSeq = (ex.regionSeq || 0) + 1;
      const sc = `${p}.r${ex.regionSeq}`;
      scopes.push(sc); rd(1);
      parent.set(sc, p);
      open.push({ sc, from: ex.commands.length, moved: false });
      return sc;
    };
    const pop = (sc) => {
      const i = scopes.lastIndexOf(sc);
      if (i > 0) { scopes.splice(i, 1); rd(-1); }
      const j = open.findIndex((r) => r.sc === sc);
      if (j === -1) return;
      scan(open[j]);
      movedOf.set(step(sc), open[j].moved);
      open.splice(j, 1);
      if (open.length) open[open.length - 1].from = ex.commands.length;
    };
    const join = (p, kids) => {
      const m = kids.filter((k) => movedOf.get(step(k)));
      if (m.length) ex.commands.push({ words: [], via: [], scope: p, join: m });
    };
    const close = (sc) => { pop(sc); join(parent.get(sc), [sc]); };
    const endList = (f) => { if (f.r) close(f.r); f.r = null; f.op = null; };
    const push = (kind, extra) => {
      const t = top();
      if (t.kind === 'func') t.entered = true;
      frames.push({ kind, op: null, r: null, and: false, ...extra });
    };
    // A frame's end: what it opened goes, innermost first.
    const finish = (f) => {
      endList(f);
      if (f.kind === 'if') {
        if (f.body) close(f.body);
        for (let k = f.conds.length - 1; k >= 0; k--) close(f.conds[k]);
      } else if (f.kind === 'loop') {
        if (f.body) close(f.body);
      } else if (f.kind === 'case') {
        if (f.arm) close(f.arm);
      } else if (f.kind === 'func') {
        close(f.fr);
      }
    };
    const popFrame = () => {
      finish(frames.pop());
      // A function body is the one compound after its name: when it ends, so does the function's stretch.
      // So is a `for` / `select` whose body is a brace group.
      while (frames.length > 1 && ((top().kind === 'func' && top().entered) || (top().kind === 'loop' && top().braced))) finish(frames.pop());
    };
    const closeTo = (kind) => {
      let i = frames.length - 1;
      while (i > 0 && frames[i].kind !== kind) i--;
      if (i <= 0) return false;
      while (frames.length - 1 > i) finish(frames.pop());
      popFrame();
      return true;
    };
    const dataState = (state) => state.inTest || state.inArray || (state.caseDepth > 0 && (state.expectPattern || state.armEnded));
    return {
      push,
      closeTo,
      enter(s, { blank, sepAfter, segWords, state, str, segToks }) {
        const t = top();
        // A function's body begins at the first segment after `name()` holding a word (`f() [[ … ]]`, a compound
        // the frames do not track) or opening a compound (pushed: `entered`).
        if (t.kind === 'func' && t.at !== s && !blank) t.armed = true;
        // `&&` / `||` then a newline continues the list.
        if (t.op && !(blank && sepAfter.get(s) === '\n')) {
          const op = t.op;
          t.op = null;
          if (!(op === '&&' && t.r && t.and)) {
            if (t.r) close(t.r);
            t.r = openRegion(cur());
            t.and = op === '&&';
          }
        }
        if (dataState(state)) return;
        const c = top();
        if (c.kind === 'case' && !c.arm && state.caseDepth === c.depth) c.arm = openRegion(c.base);
        const w = segWords(s);
        if (!w.length) return;
        // A function definition opens where its name is read, after any reserved words before it (`then f() …`,
        // `else function f …`): `name()` is the first command word and the segment's last, its `(` `)` the separators
        // after it; `function f [[ … ]]` begins its body on the definition's own segment.
        const parens = sepAfter.get(s) === '(' && !segWords(s + 1).length && sepAfter.get(s + 1) === ')' && !ARRAY_OPEN_RE.test(w[w.length - 1].text);
        const openFunc = (armed) => { push('func', { fr: null, at: s, armed }); top().fr = openRegion(cur()); };
        // A reserved word is one bash reads as such: unquoted and unescaped (`'fi'`, `f\\i`, `\\}` are commands), and
        // before any redirection in its segment (`2>&1 fi` runs a command named fi: review 5).
        const opAt = segToks.findIndex((t) => t.kind === 'op');
        const early = new Set(opAt < 0 ? segToks : segToks.slice(0, opAt));
        const plain = (x) => early.has(x) && (x.start === undefined ? x.quoted === 'none' : str.slice(x.start, x.end) === x.text);
        for (let i = 0; i < w.length; i++) {
          const x = w[i];
          const k = plain(x) ? x.text : '';
          // `time [-p] [--]` times the pipeline after it.
          if (k === 'time') { while (i + 1 < w.length && plain(w[i + 1]) && (w[i + 1].text === '-p' || w[i + 1].text === '--')) i++; continue; }
          if (k === 'if') push('if', { cond: cur(), conds: [], body: null });
          else if (k === 'then' || k === 'elif' || k === 'else') {
            const f = top();
            if (f.kind !== 'if') continue;
            endList(f);
            if (f.body) { close(f.body); f.body = null; }
            if (k === 'elif') { const e = openRegion(f.cond); f.conds.push(e); f.cond = e; } else f.body = openRegion(f.cond);
          } else if (k === 'fi') closeTo('if');
          else if (k === 'while' || k === 'until') push('loop', { body: null, kw: k });
          // The word after `for` / `select` / `function` is a name, never a reserved word (`for done in …`, `function fi`).
          else if (k === 'for' || k === 'select') { push('loop', { body: null, kw: k }); break; }
          else if (k === 'function') { openFunc(i + 2 < w.length); break; }
          else if (k === 'do') { const f = top(); if (f.kind === 'loop' && !f.body) { endList(f); f.body = openRegion(cur()); } }
          else if (k === 'done') closeTo('loop');
          else if (k === '{') push('brace');
          else if (k === '}') closeTo('brace');
          else if (k === '' || !LEADING_KEYWORDS.has(k)) { if (parens && i === w.length - 1) openFunc(false); break; }
        }
      },
      leave(s, { blank, caseSeg, caseBefore, sepAfter, bySeg, state }) {
        const sep = sepAfter.get(s);
        let t = top();
        if (t.kind === 'case' && state.caseDepth < t.depth) closeTo('case');
        if (!caseSeg) {
          t = top();
          if (sep === '&&' || sep === '||') t.op = sep;
          else if (sep === '|' || sep === '|&' || sep === '(' || sep === '{') { /* the same list goes on */ }
          else if (!(blank && t.op && sep === '\n')) {
            endList(t);
            // A body the frames do not track (`f() [[ x && y ]];`) ends with its list.
            if (t.kind === 'func' && t.armed && !t.entered && sep !== ')' && sep !== '}') popFrame();
          }
          t = top();
          if (t.kind === 'case' && t.arm && state.armEnded && state.caseDepth === t.depth) { close(t.arm); t.arm = null; }
        }
        if (state.caseDepth > caseBefore) push('case', { depth: state.caseDepth, base: cur(), arm: null });
        // `for x in …; { …; }` / `select …; { …; }`: a brace group is the body, a stretch until it closes.
        t = top();
        if (sep === '{' && t.kind === 'loop' && !t.body && (t.kw === 'for' || t.kw === 'select')) { endList(t); t.body = openRegion(cur()); t.braced = true; }
        if (sep === '{') push('brace');
        else if (sep === '}') closeTo('brace');
      },
      end() {
        while (frames.length > 1) finish(frames.pop());
        finish(frames[0]);
        // A closed stretch that never moved leaves no trace: its records take the scope around it, so a string
        // whose stretches never change directory extracts exactly as before.
        const keep = (st) => !/^r\d+$/.test(st) || movedOf.get(st) !== false;
        const strip = (sc) => (sc.includes('.r') ? sc.split('.').filter(keep).join('.') : sc);
        for (let k = walkStart; k < ex.commands.length; k++) {
          const c = ex.commands[k];
          if (typeof c.scope === 'string') c.scope = strip(c.scope);
          if (c.join) c.join = c.join.map(strip);
        }
      },
    };
  }

  // Move what a list recorded from l.base (and the scopes under it) into one new child scope.
  background(l) {
    this.scopeSeq += 1;
    const child = `${l.base}.${this.scopeSeq}`;
    const ren = (sc) => (sc === l.base ? child : sc.startsWith(`${l.base}.`) ? child + sc.slice(l.base.length) : sc);
    const move = (r) => {
      if (!r || typeof r.scope !== 'string') return;
      r.scope = ren(r.scope);
      if (r.join) r.join = r.join.map(ren);
    };
    for (let k = l.cmd; k < this.commands.length; k++) move(this.commands[k]);
    for (let k = l.red; k < this.redirects.length; k++) move(this.redirects[k]);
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
          this.recordDefaults(target);
          if (t.text.endsWith('<<<')) { hereStrings.push(target); continue; }
          // BRACE EXPANSION: a file word that expands to ONE word names that file (`> {/etc/x,}`); to
          // several, bash refuses the redirection (ambiguous redirect) and runs nothing, so it stays as written.
          const bt = target.braceBare ? braceTokens(target, braceShellOff(via)) : null;
          const tg = bt && bt.length === 1 ? bt[0] : target;
          if (!t.read || t.text.endsWith('<>')) { outs.push(tg.text); this.redirects.push(this.redirectRecord(tg.text, Boolean((tg.subs && tg.subs.length) || tg.expBare || tg.expDouble || tg.braceUnknown || globActive(tg)), t.text, tg)); }
          else if (/^0?<$/.test(t.text) && target.procsub !== undefined) stdinProc = target.procsub;
          if (this.opts.readTargets && t.read && !t.text.endsWith('<>') && target.procsub === undefined) this.readRecord(t.text, tg);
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
      // The values of `G=( … )` are data, never commands, but each one is a flow into G: a value
      // reading a written name makes G written (RUNTIME WRITES; `G=("$F")` after `read F`).
      for (const x of words) {
        this.recordDefaults(x);
        if (this.readsWritten(x, true)) this.poisonAdd(state.arrayName);
        this.recordFlow(state.arrayName, x);
      }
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
    if (words.length && ARRAY_OPEN_RE.test(words[words.length - 1].text) && sepHere === '(') {
      state.inArray = true;
      state.arrayName = words[words.length - 1].text.replace(/\+?=$/, '');
    }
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

  // BRACE EXPANSION: the words as bash brace-expands them (braceTokens) — every word but the reserved
  // words and assignment words before the command name, none inside `[[ … ]]`. A command-name word
  // whose first word would read as an assignment or a reserved word (`{X,Y}=1 cmd`, `{if,x}`) is unknown:
  // bash runs it as a command name, which the words alone no longer say. One that makes no word at all
  // (`{,} X=echo`) leaves bash running the next word as the command name, so an assignment-shaped word after
  // it assigns nothing: it is marked `braceArg` (recordAssignments records no value from it) and is still
  // judged stripped beside that (F4: a generated name, judged as written too).
  braceWords(words, via, asWritten = false) {
    // Read only when a word holds a bare brace: the scan of `via` per command cost E16 (6,144 pasted names) a second.
    let off;
    let i = 0;
    while (i < words.length && LEADING_KEYWORDS.has(words[i].text) && !words[i].generated) i++;
    if (i < words.length && words[i].text === '[[') return words;
    while (i < words.length && ASSIGNMENT_RE.test(words[i].text) && !words[i].generated) i++;
    let out = null;
    let gone = false;
    for (let k = i; k < words.length; k++) {
      if (words[k].braceBare && off === undefined) off = braceShellOff(via);
      let r = words[k].braceBare ? braceTokens(words[k], off, asWritten) : null;
      if (r && k === i && r.length && !r[0].braceUnknown &&
          (ASSIGNMENT_RE.test(r[0].text) || LEADING_KEYWORDS.has(r[0].text) || CLAUSE_KEYWORDS.has(r[0].text) || r[0].text === '[[')) {
        const { braceBare, braceQuoted, braceEsc, ...rest } = words[k];
        r = [{ ...rest, braceUnknown: true }];
      }
      if (k === i && r && !r.length) gone = true;
      else if (gone) r = (r || [words[k]]).map((t) => (ASSIGNMENT_RE.test(t.text) ? { ...t, braceArg: true } : t));
      if (r === null) { if (out) out.push(words[k]); continue; }
      if (!out) out = words.slice(0, k);
      for (const t of r) out.push(t);
    }
    // PATHNAME EXPANSION: every word from the command name on that bash may glob is unknown here.
    const res = out || words;
    if (!res.some((x, k) => k >= i && !x.globUnknown && globActive(x))) return res;
    return res.map((x, k) => (k >= i && !x.globUnknown && globActive(x) ? { ...x, globUnknown: true } : x));
  }

  // PATHNAME EXPANSION: a command name bash may glob is also read as each name in GLOB_NAMES its last path
  // component matches, its directory part kept (`/usr/bin/g[i]t` → `/usr/bin/git`). The readings name different
  // commands, so they are walked as a multi-valued head's are (alternatives: each in a scope of its own, a directory
  // it moves to joined back; isolated: its assignments rolled back), never as an `alt` of one command, and they only
  // add records: the head as written stays. One walk charged per reading. A glob only in the directory part leaves the
  // name to the consumers (`/usr/b?n/git` is git to them already). Returns whether the names it may run are all
  // read (the head is then known as written): false past MAX_VARIANTS names or a spent budget.
  globHead(w, words, ctx, via, depth, inBody) {
    const t = w[0].text;
    const cut = t.lastIndexOf('/') + 1;
    const base = t.slice(cut);
    if (!GLOB_PATTERN_RE.test(base)) return true;
    const names = globNames(base);
    if (names.length > MAX_VARIANTS) return false;
    if (!names.length) return true;
    const at = words.indexOf(w[0]);
    const pre = at > 0 ? words.slice(0, at) : [];
    const restChars = w.slice(1).reduce((n, x) => n + x.text.length + 1, 0);
    const alts = [];
    for (const n of names) {
      if (meter !== null && !meter.out) {
        if (++meter.walks > BUDGET_WALKS) overBudget();
        meter.chars += restChars;
        if (meter.chars - meter.base > BUDGET_REREAD) overBudget();
      }
      if (spent()) return false;
      alts.push({ head: pre.concat({ kind: 'word', text: t.slice(0, cut) + n, quoted: 'none', seg: w[0].seg, subs: [], literal: true }) });
    }
    let mv = false;
    this.isolated(() => { mv = this.alternatives(alts, w.slice(1), ctx, via.concat('glob'), depth, inBody); });
    if (mv) this.emitJoin(mv);
    return !spent();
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
    // PROVENANCE: only the words of a top-level `git reset`. Any other path reads text a shell already expanded once
    // (`echo git reset --{hard,hard\\\\} | bash`: the rebuilt script holds a word bash split in two).
    const asWritten = !!this.opts.provenance && !this.oddRaw && depth === 0 && !inBody && !via.length && words.length >= 3 &&
      words[0].text === 'git' && words[1].text === 'reset' && literalWord(words[0]) && literalWord(words[1]);
    words = this.braceWords(words, via, asWritten);
    // ENV - (2026-11-25 fix, audit D8): `env -` read as -i runs the command after it, but where that reading moves
    // this shell's directory (`env - cd /tmp`, `env - eval 'cd /tmp'`, `env - trap 'cd /tmp' EXIT`) bash runs no
    // such builtin (`env: 'cd': No such file or directory`). As alternatives() does: the -i reading walks in a scope
    // of its own; if it moved a directory, the reading before 2026-11-25 (a command named `-`) runs in place and the
    // scope is joined after it, so later commands are judged where the shell is AND where the -i reading left it
    // (every refusal of either reading stays); if it moved none, its command records run in place, as before this fix
    // (a file a wrapper writes keeps the scope's id, which consumers resolve through its parent, as alternatives() does).
    if (envDashReads(words)) {
      const parent = this.scope;
      const scope = this.newScope();
      const start = this.commands.length;
      this.scope = scope;
      try { this.commandWords(words, ctx, via, depth, inBody, false); } finally { this.scope = parent; }
      if (this.commands.slice(start).some((c) => c.scope === scope && movesDir(c))) {
        this.commandWords(words, ctx, via, depth, inBody, true);
        this.emitJoin([scope]);
      } else {
        for (let k = start; k < this.commands.length; k++) if (this.commands[k].scope === scope) this.commands[k].scope = parent;
      }
      return;
    }
    this.commandWords(words, ctx, via, depth, inBody, false);
  }

  // wrapperForms: where each wrapper this command is written behind starts (`heads`, stripPrefixesOnce's suffixes of
  // `words`), the last one left out when it is the command itself.
  recordWrapped(words, heads, st, via) {
    const own = st.body === undefined && !st.viaTag && !st.lookup && (st.words || []).length ? words.length - st.words.length : -1;
    const at = heads.filter((k) => k !== own);
    if (at.length) this.wrapped.push({ words: words.map((x) => x.text), at, via });
  }

  // command() after its prelude (a pending tail attached, brace readings taken). envDashOff: env `-` read as before
  // 2026-11-25 (ENV - in command()).
  commandWords(words, ctx, via, depth, inBody, envDashOff) {
    this.recordAssignments(words);
    const acc = this.opts.wrapperForms ? { heads: [] } : {};
    const st = stripPrefixes(words, acc, envDashOff);
    if (acc.heads) this.recordWrapped(words, acc.heads, st, via);
    this.recordPositionals(st.words || []);
    for (const v of acc.outs || []) this.redirects.push({ ...this.redirectRecord(v, /[$`]/.test(v)), head: words.length ? words[0].text : '', via });
    if (st.outer) this.commands.push({ words: st.outer.map((x) => x.text), via, scope: this.scope });
    if (st.viaTag) via = via.concat(st.viaTag);
    if (st.pathAssign) this.markers.add('path-assign');
    if (st.body !== undefined) {
      // The reading first: its `$D` is the outer shell's, before a child's `D=` in the body enters the table.
      if (st.chdirRead) this.chdirReading(st.chdirRead, ctx, via, st.bodyVia, depth, undefined, inBody);
      this.envRest = st.bodyRest;
      this.body(st.body, st.bodyWord && st.bodyWord.subs, via.concat(st.bodyVia), depth, true, unexpanded([st.bodyWord]));
      if (st.stdinShell) this.shell(st.stdinShell.head, st.stdinShell.ops, ctx, via.concat(st.bodyVia), depth, st.stdinShell.chdir);
      return;
    }
    if (st.lookup || !st.words.length) return;
    let w = st.words;
    // Written whole, last in a flat string: no wrapper, prefix or keyword stripped, no enclosing body or substitution.
    this.exactCmd = depth === 0 && !inBody && !via.length && words[0] === w[0] && words.length === w.length && w[0].seg === this.flatLast;
    const headText = w[0].text;
    // PATHNAME EXPANSION: a command name bash may glob, read as each judged name it matches; known as written once
    // every such name is read.
    if (w[0].globUnknown && depth < MAX_DEPTH && this.globHead(w, words, ctx, via, depth, inBody)) w = [{ ...w[0], globUnknown: false }].concat(w.slice(1));
    // judgeHead: a `$NAME` head naming same-string literals is filled, at any depth (fillHead).
    let poisonAlt = false;
    if (this.opts.judgeHead && depth < MAX_DEPTH && this.fillHead(w, ctx, via, depth, inBody, words.slice(0, Math.max(0, words.indexOf(st.words[0]))))) {
      // An unmodelled write may have replaced the values filled above: the head is also listed unknown.
      const hm = HEAD_REF_RE.exec(headText);
      if (!hm || !this.poisoned(hm[1] || hm[2])) return;
      poisonAlt = true;
    }
    // A runtime-built head inside a body: the command that will run is not knowable. A head
    // word taken literally from a value (headTokens) is the command's name, `$` and all.
    if (inBody && !w[0].literal && (expUnknown(w[0]) || headText.includes('$') || headText.includes('`') || (headText === '' && (w[0].subs || []).length))) {
      // judgeHead: fillHead already took what it can; resolveHead's policy (each value walked,
      // file-read values skipped) is the library default's.
      if (!this.opts.judgeHead && this.resolveHead(w, ctx, via, depth, inBody, words.slice(0, Math.max(0, words.indexOf(st.words[0]))))) return;
      this.markers.add('opaque');
      this.opaque.push({ via, text: w.map((x) => x.text).join(' ') });
      if (via[via.length - 1] === 'eval') this.poisonAll = true;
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
      const unknown = indexUnion(subst, w.flatMap((x, i) => (expUnknown(x) || ((x.expBare || x.expDouble) && !this.homeOnly(x)) ? [i] : [])));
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
      this.hintInBody = inBody;
      this.argForms(w).forEach((f, k) => {
        const entry = { words: f.words, via: f.changed ? via.concat('expanded') : via, scope: this.scope };
        if (this.opts.srcWords && f.changed) entry.src = w.map((x) => x.text);
        if (w[0] && w[0].noRun) entry.noRun = true;
        if (k > 0 || poisonAlt) entry.alt = true;
        if (f.unresolvedAt !== undefined) entry.unresolvedAt = f.unresolvedAt;
        if (f.subst.length) entry.subst = f.subst;
        const unknown = indexUnion(f.subst, f.unk, f.unresolvedAt === undefined ? [] : [f.unresolvedAt]);
        if (unknown.length) entry.unknown = unknown;
        if (f.wr.length) entry.written = f.wr;
        if (f.rp.length) entry.revParse = f.rp;
        if (f.hints.length) entry.hints = f.hints;
        // PATHNAME EXPANSION: the unknown words whose only unknown part is a pattern bash may glob (`globs`, the
        // `--scoped` stream's `,g<i>`): the goodnight scope guard matches them against the command's directory.
        const globs = f.gl.filter((i) => unknown.includes(i) && !f.subst.includes(i));
        if (globs.length) entry.globs = globs;
        // MIXED-QUOTING PATTERN: the unknown words bash globs that are unknown by their quoting too (`"./"$p` with `p`
        // holding `?`: an unquoted reference filled a pattern beside quoted text): `globsMixed`, never in `globs` and
        // never in the `--scoped` / `--json` streams. Which pattern characters are quoted is not kept: a consumer
        // reading every one as bare over-approximates only where the quoted part holds one.
        const globsMixed = f.gm.filter((i) => unknown.includes(i) && !f.subst.includes(i) && !globs.includes(i));
        if (globsMixed.length) entry.globsMixed = globsMixed;
        // UNFILLED HEAD PATTERN: the unknown words bash globs that are unknown only by references left as written
        // (`$PWD/$p` with `p` holding `?`): `globsHead`, `[{ i, refs: [[start, end, bare]] }]`, each reference's place in
        // the word's filled text and 1 when its `$` is unquoted; never in `globs` / `globsMixed`, never in the `--scoped` /
        // `--json` streams. Which pattern characters are quoted is not kept, as for `globsMixed`. A word holding a
        // substitution (`$(pwd)/$p`, K38) is listed only with every substitution placed: a zero-width
        // `[at, at, bare, text]` entry, `text` what it runs, 1 when it is not double-quoted.
        const globsHead = f.gh.filter((g) => unknown.includes(g.i) && (!f.subst.includes(g.i) || g.refs.some((r) => r.length === 4))
          && !globs.includes(g.i) && !globsMixed.includes(g.i));
        if (globsHead.length) entry.globsHead = globsHead;
        if (ctx.outs && ctx.outs.length) entry.out = ctx.outs;
        if (ctx.dups && ctx.dups.length) entry.dups = ctx.dups;
        this.commands.push(entry);
      });
    }
    const head = baseName(headText).toLowerCase();
    const ops = w.slice(1);

    // END OF OPTIONS (2026-11-24). bash's eval takes one `--` before its code and drops it (`eval --
    // 'git reset --hard'` runs the reset, as `eval 'git reset --hard'` does): a `--` written as one word, any quoting,
    // is not code. A second `--` is (`eval -- -- x` runs `--`), and so is one inside an operand (`eval '-- x'`).
    // A `--` that only an expansion makes (`D=--; eval $D …`) is still read as code: a stated residual.
    // The provenance reading (bodyProv) stays `eval X` alone: `eval -- "\$S $X"` keeps the refusal base gave it.
    // trap takes `--` too and is not read past it yet: its action runs later, and reading it here would also read
    // its cd as run in line (.planning/backlog/2026-11-24-extractor-does-not-read-a-trap-action-past-its-double-dash.md).
    if (head === 'eval') {
      const code = endOfOptions(ops[0]) ? ops.slice(1) : ops;
      if (code.length) this.body(code.map((x) => x.text).join(' '), code.flatMap((x) => x.subs || []), via.concat('eval'), depth, false, unexpanded(code), w.length === 2 ? this.bodyProv(code, false) : null);
      return;
    }
    if (SHELLS.has(head)) { this.shell(head, ops, ctx, via, depth, st.chdir, st.chdirRead); return; }
    if (head === 'source' || head === '.') { this.sourceScript(head, ops, ctx, via, depth); return; }
    // `trap '<command>' SIG…` runs its first operand as a command string later.
    if (head === 'trap') {
      if (ops.length >= 2 && !ops[0].text.startsWith('-')) this.body(ops[0].text, ops[0].subs, via.concat('trap'), depth, false, unexpanded([ops[0]]));
      return;
    }
    if (head === 'xargs') { this.xargs(ops, via, depth); return; }
    if (head === 'find') this.findExec(ops, via, depth);
  }

  // CHDIR WRAPPERS: `env -C D CMD`, `sudo -D D CMD` run CMD in D, in a child process. The body stripPrefixes builds
  // single-quotes every word's text, which keeps what bash does with a word the outer shell leaves alone and reads
  // an expansion as a literal: `F=--hard; env -C /tmp git reset $F` as a reset of a path named `$F`. So when the outer
  // shell changes a word, the wrapped command is read once more from the words themselves (their marks kept, the
  // rest read as quoted), beside the body, never for it: only the body knows the literal operands of `env -C /dev
  // bash -c "echo $X; tee \$1" _ sda`, whose `\$1` this reading cannot tell from `$1`, and its
  // splits, pasted, opaque and file-residual readings stay whole. Rulings F1: both readings.
  // It runs as a child shell does, in a scope of its own behind a `cd` read from the directory word, before the body
  // (its `$D` is the outer shell's, before a child's `D=` enters the table), and it only adds records: its state is
  // put back (isolated), its budgets are its own (onSideBudget, recordCost), and each record is tagged `split`
  // (gh-issue-write counts the wrapped command once) and `reading` (the deny check's alias map, where a name a reading
  // adds can change what a glob matches, is built with and without these records). At the top level its words are
  // read as a bare command's, known values filled: no `unresolvedAt` (chdirReading's end).
  // An unquoted directory the outer shell splits moves the wrapper's own argv (`D='/tmp git'; env -C $D reset --hard` is
  // `env -C /tmp git reset --hard`, `D='/dev /tmp'; env -C $D tee sda` runs `/tmp` in /dev): each known value re-reads
  // the wrapper's line with the fields in place, at the first directory flag that moves, and a value the table may
  // not hold reads the word as written too. A word the wrapper itself would refuse is skipped only when no expansion
  // can fill it: a known empty `$D` may be a branch's value. Residual (stated): a directory whose value is not known here
  // keeps its command boundary (the outer-field-splitting brief).
  // A file read in the command word stays the body's file residual in the library default, whose opaque head would
  // refuse `env -C D $(cat vars) python3 x`; judgeHead lists that head unknown, its reading of any `$( )` head. No
  // reading under `oneReading`. Redirections are the
  // outer shell's and stay on the wrapper's segment. So is its stdin: a wrapped shell reading a heredoc, a here-string
  // or a pipe is read this way although no word expands (the body sees no stdin). `wsl -e WORDS` is the same body with
  // no `cd`, and `wsl --cd D WORDS` a shell line: its reading is that line, behind the directory word.
  // LITERAL IFS: a chdir wrapper's directory word's fields under each IFS it may be split with (ifsSplitters): the
  // default's from `fieldForms`; a literal value's only for a word of literal text and unquoted `$NAME` / `${NAME}`
  // references whose values are known (at most MAX_VARIANTS combinations), split as bash splits them (ifsSplitPieces:
  // only what a reference produced breaks a field). Anything else gives no fields for that IFS.
  ifsFieldForms(word, fieldForms) {
    const split = this.ifsSplitters();
    if (split === null) return [];
    const out = fieldForms(word);
    if (!word.expBare || word.expDouble || (word.subs || []).length || expUnknown(word) || this.readsAny(word)) return out;
    // The word as literal text and unquoted `$NAME` / `${NAME}` references; anything else expanding: no literal-IFS forms.
    const re = /\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))/g;
    let combos = [[]];
    let last = 0;
    let m;
    const lit = (t) => { combos = combos.map((c) => c.concat([[t, false]])); return !/[$`]/.test(t); };
    let refs = 0;
    while ((m = re.exec(word.text))) {
      if (!lit(word.text.slice(last, m.index))) return out;
      last = re.lastIndex;
      refs++;
      const vals = this.vars.get(m[1] || m[2]);
      if (!vals || !vals.length || vals.some((v) => v.subs.length || (!v.lit && /[$`]/.test(v.text)))) return out;
      const next = [];
      for (const c of combos) for (const v of vals) next.push(c.concat([[v.text, true]]));
      if (next.length > MAX_VARIANTS) return out;
      combos = next;
    }
    if (!refs || !lit(word.text.slice(last))) return out;
    const seen = new Set(out.filter((f) => !f.unknown).map((f) => f.parts.join('\0')));
    for (const ifs of split.slice(1)) {
      for (const c of combos) {
        const parts = ifsSplitPieces(c, ifs);
        const key = parts.join('\0');
        if (seen.has(key)) continue;
        seen.add(key);
        out.push({ parts, unknown: false, changed: true });
      }
    }
    return out;
  }

  chdirReading({ dirs, rest, line, script, text }, ctx, via, tag, depth, stdin, inBody = true) {
    const moved = dirs.some((d) => wordExpands(d.word));
    if (depth >= MAX_DEPTH || this.opts.oneReading || spent() || (meter !== null && meter.sideOut)) return;
    if (script ? !moved : !(moved || rest.some(wordExpands) || (this.stdinFed(ctx) && readsStdin(rest)))) return;
    const dir = dirs.length ? dirs[dirs.length - 1].word : undefined;
    const inner = { ...ctx, outs: [], dups: [] };
    const words = rest.map((x) => (wordExpands(x) ? x : { ...x, quoted: 'single' }));
    const tagged = tag === undefined ? via : via.concat(tag);
    const keep = { scope: this.scope, inner: this.inner, esc: this.escInner };
    const from = this.commands.length;
    const scoped = (run) => {
      this.scope = this.newScope();
      try { run(); } finally { this.scope = keep.scope; }
    };
    const fixed = (t) => ({ kind: 'word', text: t, quoted: 'single', subs: [] });
    // A word's values cut as bash's default IFS cuts them, which expandWord's `\s` does not: a vertical tab in
    // a directory is no field break here, where a break moves the command.
    const fieldForms = (word) => this.expandWord({ ...word, quoted: 'double', expBare: false, expDouble: true, refCtx: 'none' })
      .map((f) => ({ ...f, parts: f.parts.flatMap((p) => p.split(/[ \t\n]+/)).filter((p) => p !== '') }));
    const read = () => {
      // Each value of a split directory: the wrapper's line with the fields in place. The first flag that splits
      // decides; the line then holds it as fixed text, so a re-read ends.
      // The whole word splits, a glued flag's text with it (`D=' /tmp git'; env --chdir=$D …` keeps `--chdir=` alone),
      // and a glued value that is empty leaves the flag to take the next word (`D=; env -C$D /tmp …`).
      // Under a literal IFS (LITERAL IFS) each IFS the word may be split with gives its fields (ifsFieldForms), and the
      // word as written is always read too: which IFS ran is not read here.
      const ifsOn = this.vars.has('IFS');
      for (const { idx, at } of dirs) {
        const word = line[idx];
        const forms = word.quoted === 'none' && wordExpands(word) ? (ifsOn ? this.ifsFieldForms(word, fieldForms) : fieldForms(word)) : [];
        const known = forms.filter((f) => !f.unknown);
        if (!known.some((f) => f.parts.length !== 1 || (at > 0 && f.parts[0].length <= at))) continue;
        for (const f of known) scoped(() => this.command(line.slice(0, idx).concat(f.parts.map(fixed), line.slice(idx + 1)), inner, via, depth + 1, true));
        // Unless the table may not hold the value (an unknown one, a runtime write, a `${…}` operator): the word as
        // written too.
        if (!ifsOn && known.length === forms.length && !this.readsAny(word) && !word.text.includes('${')) return;
        break;
      }
      // env's chdir('') fails, so it runs nothing (systemd-run reads an empty directory as unset, and runs). Only a word
      // no expansion can fill: `$D` known empty may be a branch's value (`if false; then D=; fi; env --chdir="${D-/tmp}"
      // CMD`), so it reads on.
      if (dir && !wordExpands(dir) && dir.text === '' && baseName(line[0].text) === 'env') return;
      if (!this.opts.judgeHead && words.length && (words[0].subs || []).length && this.fileReadOnly(words[0].subs)) words[0] = { ...words[0], subs: [], subPos: [] };
      scoped(() => {
        // A directory the outer shell leaves alone is fixed text, an escaped `$` included; `~` stays the shell's.
        if (dir) this.command([{ kind: 'word', text: 'cd', quoted: 'none', subs: [] }, wordExpands(dir) || /^~/.test(dir.text) ? dir : { ...dir, quoted: 'single' }], inner, tagged, depth + 1, true);
        if (stdin !== undefined) this.stdinScripts(stdin, ctx, tagged, depth, '', true);
        else if (script) this.walk(text, tagged, depth + 1, true);
        else this.command(words, inner, tagged, depth + 1, true);
      });
    };
    this.onSideBudget(() => {
      if (meter !== null) {
        if (++meter.walks > BUDGET_WALKS) overBudget();
        meter.chars += rest.reduce((n, x) => n + x.text.length + 1, dir ? dir.text.length : 0);
        if (meter.chars - meter.base > BUDGET_REREAD) overBudget();
        if (spent()) return;
      }
      // The words' text is the outer shell's, expanded: no value in it is parsed again.
      this.inner = true;
      this.escInner = false;
      try { this.isolated(read); } finally { this.inner = keep.inner; this.escInner = keep.esc; }
    });
    // A wrapper the top level runs: its unknown words are the top level's, which the deny check reads as it reads
    // a bare command (`env -C /tmp git push origin "$BRANCH"`), known ones filled. A word inside a body stays a body's.
    const direct = (v) => v.slice(tagged.length).every((x) => x === 'expanded' || x.startsWith('$') || x.endsWith(' --chdir'));
    for (let i = from; i < this.commands.length; i++) {
      const c = this.commands[i];
      c.split = true;
      c.reading = true;
      if (!inBody && direct(c.via)) delete c.unresolvedAt;
    }
  }

  // A reading that only adds records must leave every budget as it found them, or it spends what a later
  // real body needs and that body goes unread (`env -C /tmp bash -c "echo $S"` repeated, then the real write). So it
  // runs on a pool of its own: the meter and the five paste budgets are swapped for it, and swapped back after. A
  // quarter of the main budgets, one pool per extraction (the paste budgets per walk), so the worst case stays
  // within the deadline the step budget was sized for. A pool that runs out stops the reading it stopped and every
  // later one, never the main walk, and the extraction still ends as one over budget (fail closed: a reading was
  // left unfinished). Nested readings share the pool.
  onSideBudget(run) {
    if (this.onSide) { run(); return; }
    const mainPaste = PASTE_BUDGETS.map((k) => this[k]);
    PASTE_BUDGETS.forEach((k, i) => { this[k] = this.sidePaste[i]; });
    const main = meter === null ? null : { walks: meter.walks, chars: meter.chars, brace: meter.brace };
    if (meter !== null) {
      meter.walks = BUDGET_WALKS - meter.sideWalks;
      meter.chars = meter.base + BUDGET_REREAD - meter.sideChars;
    }
    this.onSide = true;
    try { run(); } finally {
      this.onSide = false;
      this.sidePaste = PASTE_BUDGETS.map((k) => this[k]);
      PASTE_BUDGETS.forEach((k, i) => { this[k] = mainPaste[i]; });
      if (meter !== null) {
        meter.sideWalks = Math.max(0, BUDGET_WALKS - meter.walks);
        meter.sideChars = Math.max(0, meter.base + BUDGET_REREAD - meter.chars);
        Object.assign(meter, main);
        if (meter.out) { meter.out = false; meter.sideOut = true; }
      }
    }
  }

  // `chdir`: the shell starts in that directory (sudo -D, wsl --cd): its stdin script runs behind a cd, read once
  // more when the outer shell changes the directory word (`read`: chdirReading).
  shell(head, ops, ctx, via, depth, chdir, read) {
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
          ops.slice(m + 1).every((x) => !(x.subs || []).length && !expUnknown(x) &&
            ((x.quoted === 'single' && !mixedExpansion(x)) || !x.text.includes('$')));
        const caller = this.frameHere();
        // A script that changes its positionals (`shift`, `set --`) is read with no frame by the head
        // readings; the paste starts from its literal argv and follows the literal changes (pass 8, F1.3).
        const argv = ops.slice(m + 1);
        if (!known && mutatesPositionals(script.text) && argv.every((x) => !(x.subs || []).length && !x.expBare && !x.expDouble && !expUnknown(x))) this.pasteChildArgv = argv.map((x) => x.text);
        this.positionals.push(known ? ops.slice(m + 1).map((x) => x.text) : null);
        this.pasteFrame = caller;
        try { this.body(script.text, script.subs, via.concat(`${head} -c`), depth, true, unexpanded([script]), head === 'bash' && ops.length === 2 && ops[0].text === '-c' ? this.bodyProv([script], true) : null); } finally { this.positionals.pop(); }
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
        const src = reconstructedScript(firstSegmentWords(fileTok.procsub), this.producerContext(via));
        if (src) this.producerBodies(src, '', via.concat(`${head} <()`), depth, true);
      }
      return; // script from a file: stated residual
    }
    this.stdinScripts(head, ctx, via, depth, pre, true);
    if (read) this.chdirReading(read, ctx, via, undefined, depth, head);
  }

  // The segment piped into this one, or -1.
  pipedFrom(ctx) {
    let p = ctx.s - 1;
    while (p >= 0 && !ctx.segWords(p).length) p--;
    if (p < 0) return -1;
    let op;
    for (let q = p; q < ctx.s; q++) {
      const text = ctx.sepAfter.get(q);
      if (text !== undefined && !GROUPING_SEPS.has(text)) op = text;
    }
    return op === '|' || op === '|&' ? p : -1;
  }

  stdinFed(ctx) {
    return ctx.heredocs.length > 0 || ctx.hereStrings.length > 0 || ctx.stdinProc !== undefined || this.pipedFrom(ctx) >= 0;
  }

  // The script a shell reads from its stdin: a `< <(…)` file, heredocs, here-strings, or the output of an
  // echo / printf (or a heredoc'd cat) piped into it. `child` false: the script runs in THIS shell
  // (`source /dev/stdin`, SOURCED STDIN), as an eval body does.
  stdinScripts(head, ctx, via, depth, pre, child) {
    if (ctx.stdinProc !== undefined) {
      const src = reconstructedScript(firstSegmentWords(ctx.stdinProc), this.producerContext(via));
      if (src) this.producerBodies(src, pre, via.concat(`${head} < <()`), depth, child);
    }
    for (const h of ctx.heredocs) this.heredocBody(pre, h, via.concat(`${head} <<`), depth, child);
    for (const hs of ctx.hereStrings) this.body(pre + hs.text, hs.subs, via.concat(`${head} <<<`), depth, child, unexpanded([hs]));
    // stdin piped from the preceding segment, when that segment is an echo / printf.
    const p = this.pipedFrom(ctx);
    if (p < 0) return;
    const src = reconstructedScript(ctx.segWords(p), this.producerContext(via));
    if (src) this.producerBodies(src, pre, via.concat(`| ${head}`), depth, child);
    // `cat <<EOF | sh`: a cat with no file operand passes its heredoc on.
    const pw = ctx.segWords(p).map((x) => x.text);
    if (!src && pw.length && baseName(pw[0]) === 'cat' && pw.slice(1).every((x) => x === '-' || x.startsWith('-')) && ctx.heredocsOf) {
      for (const h of ctx.heredocsOf(p)) this.heredocBody(pre, h, via.concat(`cat << | ${head}`), depth, child);
    }
  }

  // A producer's stdin script (reconstructedScript, STDIN PRODUCERS), each reading walked as a body. HEAD's
  // reading is walked as before. In a shell of its own (`child`) every body is a scope of its own already. In
  // THIS shell (SOURCED STDIN) each other reading is walked first in a scope of its own, HEAD's then in place,
  // and a reading that changed directory is joined back after it (as alternatives() does), so every consumer's
  // directory and variable state after HEAD's reading is what it was and the readings only add commands.
  // Whether a producer's echo applies escapes without -e: the string names xpg_echo, or the code it stands in runs
  // in a shell other than bash (the innermost shell `via` names: `sh -c`, `| sh`, `dash <()`, …; none is bash).
  // A producer's context (reconstructedScript): whether something other than this bash runs it, the walk's
  // brace expansion of its words in that shell, and a note of each scope whose producer is read as the builtin
  // (`builtinScopes`, judged once the walk is done: extractOnce).
  producerContext(via) {
    const expand = (w) => this.braceWords(w, via);
    const scope = this.scope;
    const builtin = () => { (this.builtinScopes || (this.builtinScopes = [])).push(scope); };
    const cr = this.hasCR;
    // Innermost first: a shell the label names decides; a label that stays in the same shell (an eval or trap
    // body, a substitution, a pasted or expanded reading) is passed; any other runs something this bash does not
    // know to be bash (`flock -c`, `script -c`, `watch`, `env -S`, `xargs`, `find -exec`: `SHELL=/bin/sh flock F
    // -c …` runs dash, codex review 28), so the producer is foreign.
    for (let i = via.length - 1; i >= 0; i--) {
      const m = /^(?:\| |cat << \| )(\S+)$/.exec(via[i]) || /^(\S+) (?:-c|<\(\)|< <\(\)|<<<?)$/.exec(via[i]);
      if (m && SHELLS.has(baseName(m[1]).toLowerCase())) return { foreign: baseName(m[1]).toLowerCase() !== 'bash', expand, builtin, cr };
      if (!PRODUCER_SAME_SHELL.has(via[i]) && !via[i].startsWith('$')) return { foreign: true, expand, builtin, cr };
    }
    return { foreign: false, expand, builtin, cr };
  }

  producerBodies(src, pre, via, depth, child) {
    const [head] = src.readings;
    let rest = src.readings.slice(1);
    if (src.unknown) this.pasteOverflow(pre + head.text, via);
    // As a chdir wrapper's second reading (CHDIR WRAPPERS): none under oneReading (the fetch gate reads each record
    // as a call). In a string naming core.hooksPath the output is unknown instead (fail closed), HEAD's reading alone
    // walked. Brief 4 added this because an extra reading's `ln` could take the git guard's first-match link table;
    // that table judges every link since 2026-11-11, but this one is KEPT: its fallback is a refusal (the overflow),
    // so dropping it would allow strings the guard refused (never less strict without an operator ruling).
    if (rest.length && this.opts.oneReading) rest = [];
    if (rest.length && this.hooksPathText) { if (!src.unknown) this.pasteOverflow(pre + head.text, via); rest = []; }
    const parent = this.scope;
    let moved = [];
    const from = this.commands.length;
    const keep = { o: this.opaque.length, r: this.redirects.length, ov: this.overflow.length };
    let over = false;
    // Each extra reading only adds records: its variable state is put back after it (isolated), so an `IFS=:` it
    // assigns never reaches HEAD's reading or what follows (codex review 1: `source <(printf '%s\n' 'IFS=:' ':; cd
    // $D; git add -A')` made HEAD's `cd $D` unknown, and the git guard allowed the add). It runs on the side pool a
    // chdir wrapper's reading runs on (onSideBudget), its records charged to that pool's record and guard budgets
    // (recordCost): past them they are taken back and the output is unknown, fail closed (codex review 14: 20,000
    // `:` lines made 20,000 uncharged records and took the git guard from 0.5 s to 3.5 s).
    if (rest.length) {
      this.onSideBudget(() => {
        for (const r of rest) {
          if (spent()) break;
          if (child) { this.isolated(() => this.body(pre + r.text, r.subs, via, depth, true)); continue; }
          const scope = this.newScope();
          const start = this.commands.length;
          this.scope = scope;
          try { this.isolated(() => this.body(pre + r.text, r.subs, via, depth, false)); } finally { this.scope = parent; }
          if (this.commands.slice(start).some((c) => c.scope === scope && movesDir(c))) moved.push(scope);
          else for (let k = start; k < this.commands.length; k++) if (this.commands[k].scope === scope) this.commands[k].scope = parent;
        }
        const { count, gcost } = this.recordCost(from);
        if ((this.pasteRecords -= count) < 0 || (this.pasteGuard -= gcost) < 0) over = true;
      });
      if (over) {
        this.commands.length = from; this.opaque.length = keep.o; this.redirects.length = keep.r; this.overflow.length = keep.ov;
        moved = [];
        this.pasteOverflow(pre + head.text, via);
      }
    }
    // A second reading of the producer's text, which gh-issue-write leaves out of its count of parsed calls, as
    // it does bash's heredoc chain: one written `gh api` read twice would hide another the walk never saw.
    // `reading` too: a name it adds must not change what a glob matches in the deny check's device-alias map, which
    // also holds the map without such records (codex review 3: a phantom `ln … abc` made `mv a* out` several
    // sources and dropped the /dev/sda alias at out).
    for (let k = from; k < this.commands.length; k++) { this.commands[k].unescaped = true; this.commands[k].reading = true; }
    this.body(pre + head.text, head.subs, via, depth, child);
    this.emitJoin(moved);
  }

  // SOURCED STDIN (brief 5): `source` / `.` of /dev/stdin, /dev/fd/0 or /proc/self/fd/0 (after `--`) runs the
  // script on its stdin in this shell, and `source <(…)` the substitution's reconstructed output, both walked
  // as an eval body is (same scope: a cd there moves this shell; a pipeline stage is its own scope already).
  sourceScript(head, ops, ctx, via, depth) {
    let k = 0;
    if (ops[k] && ops[k].text === '--') k++;
    const f = ops[k];
    if (!f) return;
    const proc = f.procsub !== undefined;
    if (!proc && ((f.subs || []).length || !STDIN_FILES.has(f.text))) return;
    const parent = this.scope;
    const scope = this.newScope();
    const start = this.commands.length;
    // Its variable state is put back too (the readings journal, as a multi-valued head's readings): the script
    // may `return` before an assignment, and an `IFS=x` it taught the table declined a later fill every consumer
    // judged before (codex review 2 of C2). Before this change the script was never walked at all.
    const scalars = [this.hintCtx, this.hintChain, this.hintClean, this.hintCompound, this.hintList, this.poisonAll, this.sourced];
    const j = { vars: new Map(), defaults: new Map(), hints: new Map(), flows: new Map(), poison: [] };
    const outer = this.rjournal;
    // Words after the file replace the positionals while the script runs, but a stdin script the outer shell
    // expands (an unquoted heredoc, a double-quoted here-string) is expanded with the CALLER's first: no single
    // frame is right for both, so the frame is unknown (codex reviews 3 and 4: either fixed frame refused a write
    // bash makes elsewhere; unknown only adds refusals). No words: the caller's frame stands.
    const framed = ops.length > k + 1;
    if (framed) { this.positionals.push(null); this.pasteFrames.set(scope, null); }
    this.rjournal = j;
    this.scope = scope;
    try {
      if (proc) {
        const src = reconstructedScript(firstSegmentWords(f.procsub), this.producerContext(via));
        if (src) this.producerBodies(src, '', via.concat(`${head} <()`), depth, false);
      } else this.stdinScripts(head, ctx, via, depth, '', false);
    } finally {
      if (framed) this.positionals.pop();
      this.scope = parent;
      this.rjournal = outer;
      this.rjournalRestore(j);
      [this.hintCtx, this.hintChain, this.hintClean, this.hintCompound, this.hintList, this.poisonAll, this.sourced] = scalars;
    }
    if (this.commands.slice(start).some((c) => c.scope === scope && movesDir(c))) { this.emitJoin([scope]); return; }
    for (let i = start; i < this.commands.length; i++) if (this.commands[i].scope === scope) this.commands[i].scope = parent;
  }

  // A heredoc fed to a shell. The raw text is walked (as before), and the text bash's own reading
  // gives: a quoted tag, or one escaped by a backslash anywhere (`<<\EOF`, `<<E\OF`: the
  // tokenizer's `tagEscaped`, its `quoted` is false), hands the body on as it is, so the raw walk
  // is bash's reading too; an unquoted one hands it on unescaped (heredocText), walked beside the
  // raw text, both readings counting. Stated: an unquoted body's `\;` (bash runs only echo) stays
  // refused, as at HEAD. Two chains, each followed through every nesting level and never mixed:
  // HEAD's raw chain (`heredocRawOnly`, a nested unquoted body walked raw only) and bash's chain
  // (`heredocUnescaped`, a nested unquoted body walked unescaped only), so the walks grow with depth
  // and never with depth squared (P33 to P35 walked an unescaped reading off every raw level, for
  // an escaped tag the tokenizer could not see: eight nested heredocs at 277 KB took the git guard
  // past its 5 s hook timeout and the rm scope guard past its 2 s budget). An escaped tag inside
  // bash's chain is read raw, as bash reads it (P35 unescaped it). Bash's chain leaves the variable
  // table as HEAD's raw chain leaves it: its assignments are rolled back when its outermost walk ends
  // (its marks are kept, F5). The unescaped text can hold an assignment the raw text does not
  // (`\\IFS=x` is the word `\IFS=x` raw, `IFS=x` unescaped; bash's inner shell runs a command of that
  // name): P33–P36 kept it, so a literal IFS or a 17th value made a later top-level `git reset $F`
  // unknown and unjudged where HEAD blocks (fresh-context-10).
  heredocBody(pre, h, via, depth, child = true) {
    const u = h.quoted || h.tagEscaped ? h.text : heredocText(h);
    // ARGUMENT SPLICES: an escaped tag pastes nothing; a quoted one is walked `inner` already.
    if (u === h.text) { this.pasteOff = !!h.tagEscaped; this.body(pre + h.text, [], via, depth, child, !!h.quoted); return; }
    let pasteJoin;
    // An unquoted body with escapes: pasted once, from its raw text (an escaped reference skipped), at the
    // outermost level only — a nested heredoc's text was pasted with its parent's, and its own
    // references are the inner shell's — and neither chain pastes again.
    if (!this.heredocUnescaped && !this.heredocRawOnly) {
      pasteJoin = this.pasteReading(pre + h.text, via, depth, this.positionals.length ? this.positionals[this.positionals.length - 1] : null, 'heredoc');
    }
    const raw = this.heredocRawOnly;
    const unescaped = this.heredocUnescaped;
    const rawStart = this.commands.length;
    if (!unescaped) {
      this.heredocRawOnly = true;
      this.pasteOff = true;
      try { this.body(pre + h.text, [], via, depth, child, false); } finally { this.heredocRawOnly = raw; }
    }
    if (raw) { if (!child) this.emitJoin(pasteJoin); return; }
    // The outermost walk of bash's chain journals what it assigns (P37 marked the whole table per
    // heredoc: names x heredocs, 58 KB past the scope guard's budget, fresh-context-11) and flags the
    // records it adds `unescaped`: a second reading of text the raw chain already read, which
    // gh-issue-write leaves out of its count of parsed `gh api` calls, as it does `alt` forms.
    const outer = !unescaped;
    const saved = this.journal;
    const start = this.commands.length;
    if (outer) this.journal = new Map();
    this.heredocUnescaped = true;
    // A body holding an escaped `\$` hands that `$` to the inner shell as its own reference, which the
    // inner shell only word-splits (it was never spliced in as text): bash's reading of such a body is
    // walked as the inner shell's own text (`inner`: no code readings). P36–P38 read every `$NAME`
    // head there as spliced code, so 50 `\$S` lines over a 64-command S became 3,300 records and the
    // git guard ran past its 5 s timeout on 494 bytes (fresh-context-12; HEAD 75 ms). A spliced `$X`
    // in the same body keeps its code reading in the raw chain.
    const esc = escapesDollar(h);
    const savedEsc = this.escInner;
    if (esc) this.escInner = true;
    this.pasteOff = true;
    try { this.body(pre + u, [], via, depth, child, esc); } finally {
      this.escInner = savedEsc;
      this.heredocUnescaped = unescaped;
      if (outer) {
        const j = this.journal;
        this.journal = saved;
        this.journalRestore(j);
        for (let k = start; k < this.commands.length; k++) this.commands[k].unescaped = true;
        this.dropChainTwins(rawStart, start);
      }
    }
    if (!child) this.emitJoin(pasteJoin);
  }

  // A record of bash's chain the raw chain of the same heredoc already holds, word for word and flag
  // for flag, tells no consumer anything new: where neither chain changes directory both are judged
  // from the same one. Dropped, so a body the two readings parse alike is not judged twice — a
  // spliced `$S` over a 64-command value, 50 times, took the git guard to 17 s (HEAD 5.4 s, its own
  // record count; fresh-context-12). Records are compared after the scope id only: `via` is read by
  // gh-issue-write and the deny check (`xargs` before a call; a backslash-newline joins lines only in
  // bash's reading, fresh-context-13).
  dropChainTwins(rawStart, start) {
    const cds = movesDir;
    for (let k = rawStart; k < this.commands.length; k++) if (cds(this.commands[k])) return;
    // NUL never occurs in a word; the structured fields are rare and serialised only when present.
    const j = (x) => (x === undefined ? '' : JSON.stringify(x));
    const key = (c) => `${c.words.join('\0')}\u0001${c.alt ? 1 : 0}\u0001${(c.unknown || []).join(',')}\u0001${(c.written || []).join(',')}` +
      `\u0001${(c.subst || []).join(',')}\u0001${c.unresolvedAt}\u0001${j(c.revParse)}\u0001${j(c.out)}\u0001${j(c.dups)}\u0001${(c.via || []).join('\0')}`;
    const seen = new Set();
    for (let k = rawStart; k < start; k++) seen.add(key(this.commands[k]));
    let w = start;
    for (let k = start; k < this.commands.length; k++) if (!seen.has(key(this.commands[k]))) this.commands[w++] = this.commands[k];
    this.commands.length = w;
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
// MAY-NOT-RUN REGIONS nested deeper than this stop the extraction (flowTracker).
const REGION_DEPTH = 64;
// The shell a scope runs in: a MAY-NOT-RUN stretch (an `r` step) is its enclosing shell's.
const shellScope = (sc) => sc.replace(/(?:\.r\d+)+$/, '');
// A record that changes its scope's directory: a cd / pushd / popd, or a join (DIRECTORY JOINS).
const movesDir = (c) => CD_WORDS.has(c.words[0]) || c.join !== undefined;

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
// An unquoted heredoc's text as the outer shell hands it on: a backslash before `$`, a backquote or
// a backslash is removed, and a backslash-newline joins lines (`\$F` reaches the inner shell as $F).
// The body escapes a `$` (`\$F`), read in the same one pass as heredocText (`\\$F` escapes the
// backslash, and its `$` is the outer shell's).
function escapesDollar(h) {
  if (h.quoted) return false;
  let found = false;
  h.text.replace(/\\([$`\\\n])/g, (_, c) => { if (c === '$') found = true; return ''; });
  return found;
}

function heredocText(h) {
  // One pass, left to right, as bash reads it: `\\` then a newline is an escaped backslash and a
  // line break, never a joined line (P28 joined first: `echo \\\\` swallowed the next line).
  return h.quoted ? h.text : h.text.replace(/\\([$`\\\n])/g, (_, c) => (c === '\n' ? '' : c));
}

// BRACE EXPANSION (2026-11-04; brief 2026-10-12-extractor-brace-glob-tilde-expansion-not-modelled). Bash
// brace-expands every word of a simple command but its leading assignments, before any other expansion,
// so `git reset --{hard,}` runs `git reset --hard --` and `{git,reset} --hard` runs `git reset --hard`.
// The tokenizer's K11 flags say when it can happen: `braceBare` (an unquoted `{`), `braceQuoted` (a quoted
// or escaped `{`, `}` or `,`, or a `$` that cannot open `${`, in the same word) and `braceEsc` (an unquoted
// backslash escape). Bash runs its brace pass on the RAW text, where a quote or a backslash is a character;
// this one runs on the dequoted text, so a word is expanded only where the two agree (braceWordTexts names the
// rest, read as unknown: `braceUnknown`). A substitution (`$( )`, backquotes, `$(( ))`), which bash's pass
// skips whole, stands in the text as one placeholder character at its K6 position, so each word made keeps the
// substitutions it holds (`{,}$(x)`: two words holding it; `{$(x),}`: one). Never expanded: a quoted brace
// (`"--{hard,}"`, `\{`), a group with neither a top-level comma nor a valid sequence (`{x}`, `{1..b}`), the
// inside of `${…}`, a value an expansion produced (headTokens / readings build their tokens without the
// flags), a here-string, `[[ … ]]`, case words and patterns, and assignment words before the command name.
// Every word the expansion makes is charged to the step budget's re-read count (characters plus BRACE_WORD per
// word), checked before a cross product or a sequence is built: past the budget the walk stops (the budget's
// own fail-closed route). Finding the groups is linear in the word (braceScan). Grammar (bash 5.2,
// differentially tested): the leftmost `{` whose matching `}` (nesting `{`/`}`; a `${` opens a level of
// its own) encloses a top-level `,` or is a sequence `x..y[..n]` (integers, zero-padded when either end has a
// leading zero, or single letters; the step's sign ignored, 0 read as 1); otherwise the next `{` is tried. A
// group closed by a `..` that holds a `,` only in a substitution's source is a group of one alternative
// (`{3..$(echo a,b)}` is `3..a,b`: bash's comma test reads the raw text). The alternatives expand recursively,
// the rest of the word after the group expands on its own, and an empty word that results is dropped.
// PATHNAME EXPANSION (2026-11-24; brief 2026-11-04-extractor-pathname-expansion-of-a-command-name-not-modelled,
// docs/decisions.md row of that date). Bash replaces a word holding an unquoted `*`, `?` or `[…]` by the sorted
// names it matches in the filesystem, and leaves it as written when none does; `/usr/bin/g[i]t reset --hard` runs
// /usr/bin/git. What it matches depends on the directory the command runs in and on files the same string may
// create first (`touch -- --hard; git reset --har[d]` runs `git reset --hard`), so no file is read here:
//   - every such word is UNKNOWN (`globUnknown`, read wherever a brace word bash may expand is: expUnknown), in
//     every position bash globs (braceWords: not the leading assignment and reserved words, nothing inside
//     `[[ … ]]`), and so is a word an UNQUOTED expansion fills with such a character (`X=--har?; git reset $X`,
//     expandWord), or a head value (`G=/usr/bin/g[i]t; $G …`, headTokens). Operator ruling 2026-11-24 (B):
//     unknown, never matched against a consumer's directory. Its references are still filled in (the filled
//     pattern is the word's text), a loop over one gives its variable the pattern marked `glob` (each use unknown),
//     and a record lists the words unknown only by a pattern in `globs` (`--scoped`: `,g<i>`), which the goodnight
//     scope guard matches against the command's directory itself (operator answers 2026-11-24, G2 and (a)). A word an
//     unquoted reference fills with a pattern beside quoted text (`"./"$p`: which of its pattern characters bash
//     matches literally is not kept) is listed apart, in `globsMixed` (2026-11-26, the key-read guard's K31; at
//     expandWord), read from the word's K12 witness where it agrees, else from its flags; it stays out of `globs`
//     and out of the `--scoped` / `--json` streams. A pattern word unknown only by references left as written
//     (`$PWD/$p`, `"$PWD/"$p`) is listed apart again, in `globsHead` (2026-11-27, the key-read guard's K36; at
//     expandWord), with each such reference's place in the filled text and whether its `$` is unquoted, so a consumer
//     can keep it a reference; same streams rule. A substitution beside the pattern (`$(pwd)/$p`, `` `pwd`/$p ``) is
//     carried the same way, as a zero-width entry with the text it runs (2026-11-27, K38), unless one sits inside a
//     `${…}` / `$((…))` or the word holds a process substitution. Residual: a copy of such a loop variable (`X=$f`) is
//     not marked.
//   - a command NAME holding one is also read as each name in GLOB_NAMES its last component matches (globHead):
//     the commands the extractor unwraps and the ones a consumer judges, each walked as a reading of its own (via
//     `glob`), the head as written kept beside them and known: whatever else it matches is a program no consumer
//     judges. Past MAX_VARIANTS names (`*`) it is unknown and has no readings.
// The tokenizer's K15 `globBare` says an unquoted `*`, `?` or `[` reached the word; the text must still hold a
// pattern (a `*`, a `?`, or a `[` with a `]` after it; bash reads a lone `[` as itself). Which of the word's glob
// characters were quoted is not recorded, so a word with a bare one is matched with all of them live: more
// readings than bash, never fewer, since no name a reading adds holds a glob character.
// Stated residuals: shopt state (extglob, nocaseglob, dotglob, failglob, nullglob, GLOBIGNORE) and `set -f` are not
// read (unknown already covers what they change in an argument; a nocaseglob command name `/usr/bin/G[I]T` is read
// as written); a head pattern matching more than MAX_VARIANTS names is an unknown head, which the git guard judges by
// its head-unknown arm; a builtin's name operand that is a pattern (`read F*`) is scanned for writes as written, so a
// file named FOO in the directory, which makes it write FOO, is not seen.
// QUOTED FILL INTO A PATTERN WORD and ASSEMBLED PATTERN (close review round 6, 2026-11-27; `expandWord`): a quoted
// reference filled into a word holding an unquoted pattern character is unknown with no `glob` reading, listed in
// `globsMixed`; a pattern no single unquoted value completes is a pattern. The scope (assembled patterns included,
// the escaped-bracket reading kept unknown) and the tests were decided by a released pre-steer pass, recorded at the
// pointer below. FIELD SPLITTING (close review rounds 7 and 8, 2026-11-27/28; `expandWord`): a bare word splits only at
// IFS whitespace (space, tab, newline) a fill brought in, never at whitespace its own text protects (`draft\ $P*` is one
// pattern), so a no-break space or a vertical tab stays inside the field too.
// Pre-steer pointer for the round-6 rules:
/*
presteer-evidence: reports/2026-11-27-presteer-filled-pattern-repair-evidence/presteer-release-1.json
*/
const GLOB_PATTERN_RE = /[*?]|\[[^]*\]/;
// FIELD SPLITTING (`expandWord`): where a filled value's IFS whitespace sits in an alternative's text, appended to the
// alternative's own list (copied on first write, so alternatives that share a prefix never share a list).
const fillBreaks = (prev, off, v) => { let b = prev || null; let own = false; for (let i = 0; i < v.length; i++) { const c = v[i]; if (c === ' ' || c === '\t' || c === '\n') { if (!own) { b = b ? b.slice() : []; own = true; } b.push(off + i); } } return b; };
const globActive = (x) => !!x && !!x.globBare && GLOB_PATTERN_RE.test(x.text);
// A word whose value an expansion step makes unknown here: a brace word bash may expand (BRACE EXPANSION) or a
// pattern bash may match (PATHNAME EXPANSION).
const expUnknown = (x) => !!(x.braceUnknown || x.globUnknown);
// The names a glob command name is read as: the extractor's own unwraps and every name a consumer judges.
const CONSUMER_HEADS = ['git', 'gh', 'rm', 'rmdir', 'unlink', 'mkfs', 'chmod', 'chown', 'chgrp', 'dd', 'tee', 'truncate',
  'shred', 'cp', 'mv', 'ln', 'install', 'rsync', 'npm', 'npx', 'pnpm', 'yarn', 'dhx-commit', 'docker', 'podman', 'nerdctl',
  'less', 'more', 'base64', 'xxd', 'od', 'strings', 'python', 'python3', 'node', 'perl', 'ruby', 'xargs', 'find', 'nohup',
  'time', 'timeout', 'nice', 'wsl', 'wsl.exe'];
let globNameList = null;
function globNames(base) {
  if (globNameList === null) {
    globNameList = [...new Set([...SHELLS, ...Object.keys(WRAPPERS), ...READERS, ...CODE_HEADS, ...DECLARE_COMMANDS,
      ...ONCE_HEADS, ...WRITER_HEADS, ...CONSUMER_HEADS])].sort();
  }
  const re = globRegexOf(base);
  return re === null ? [] : globNameList.filter((n) => re.test(n));
}
// Bash's pattern match of one path component (dotglob off: a leading `.` matches only a literal `.`), or null when
// the text holds no pattern. A bracket bash has no single reading for (parseBracket throws) matches any character.
function globRegexOf(pat) {
  const cps = Array.from(pat);
  let re = '';
  let live = false;
  for (let i = 0; i < cps.length;) {
    const c = cps[i];
    if (c === '*') { re += i === 0 ? '(?!\\.)[^/]*' : '[^/]*'; live = true; i++; continue; }
    if (c === '?') { re += i === 0 ? '[^/.]' : '[^/]'; live = true; i++; continue; }
    if (c === '[') {
      let b;
      try { b = parseBracket(cps, i); } catch (e) { b = undefined; }
      if (b === undefined) {
        let j = i + 2;
        while (j < cps.length && cps[j] !== ']') j++;
        re += i === 0 ? '[^/.]' : '[^/]';
        live = true;
        i = j + 1;
        continue;
      }
      if (b !== null) {
        const esc = (ch) => ch.replace(/[\\\]^\-[]/g, '\\$&');
        const body = b.members.map(esc).join('') + b.ranges.map(([lo, hi]) => `${esc(lo)}-${esc(hi)}`).join('');
        const cls = b.negated ? `[^/${body}]` : (body ? `[${body}]` : '(?!)');
        re += i === 0 ? `(?!\\.)${cls}` : cls;
        live = true;
        i = b.end;
        continue;
      }
    }
    re += c.replace(/[.*+?^${}()|[\]\\/]/g, '\\$&');
    i++;
  }
  return live ? new RegExp(`^${re}$`) : null;
}

const BRACE_STOP = Symbol('brace-stop');
// bash's brace_gobbler on dequoted text (braces.c), as tables built once per text so a whole search is
// linear (review pass 1b: rescanning to the end from every unmatched `{` was quadratic, 8 KB of `{` took
// seconds). Every `{` (a `${` included) is paired with a stack: a `}` closes the innermost open one, a `}`
// with none open is plain text, as bash's level counting reads it. Then, right to left:
//   open[p]    the first `{` at or after p that may start a group, walking at level 0: a `${` is skipped
//              whole (it opens a level of its own); one never closed ends the search (-1);
//   close0[p]  the `}` closing a group whose inside starts at p (-1: none), walking at level 0 and skipping
//              every nested `{…}` / `${…}` whole: a level-0 `}` closes only once a level-0 `,` or a `..` not
//              followed by `}` was seen (close1[p]: one was), so `{01},a}` is ONE group.
// bash ignores a `{` that starts the text and is followed at once by `}`; its other half (a `{` after
// whitespace) cannot apply to dequoted text holding no quote or escape (braceWordTexts), since a word
// holds no unquoted whitespace. The caller applies it.
function braceScan(t) {
  const n = t.length;
  const match = new Int32Array(n).fill(-1);
  const st = [];
  for (let i = 0; i < n; i++) {
    if (t[i] === '{') st.push(i);
    else if (t[i] === '}' && st.length) match[st.pop()] = i;
  }
  const open = new Int32Array(n + 2).fill(-1);
  const close0 = new Int32Array(n + 2).fill(-1);
  const close1 = new Int32Array(n + 2).fill(-1);
  for (let p = n - 1; p >= 0; p--) {
    const c = t[p];
    if (c === '{') {
      const m = match[p];
      close0[p] = m === -1 ? -1 : close0[m + 1];
      close1[p] = m === -1 ? -1 : close1[m + 1];
      open[p] = p;
    } else {
      if (c === '}') { close0[p] = close0[p + 1]; close1[p] = p; }
      else if (c === ',' || (c === '.' && t[p + 1] === '.' && t[p + 2] !== '}')) { close0[p] = close1[p + 1]; close1[p] = close1[p + 1]; }
      else { close0[p] = close0[p + 1]; close1[p] = close1[p + 1]; }
      if (c === '$' && t[p + 1] === '{') { const m = match[p + 1]; open[p] = m === -1 ? -1 : open[m + 1]; }
      else open[p] = open[p + 1];
    }
  }
  return { open, close0 };
}
// The amble split at its level-0 commas (expand_amble).
function braceSplit(amble) {
  const parts = [];
  let level = 0;
  let last = 0;
  for (let i = 0; i < amble.length; i++) {
    const c = amble[i];
    if (c === '$' && amble[i + 1] === '{') { level++; i++; continue; }
    if (c === ',' && level === 0) { parts.push(amble.slice(last, i)); last = i + 1; continue; }
    if (c === '{') level++;
    else if (c === '}' && level) level--;
  }
  parts.push(amble.slice(last));
  return parts;
}
// A sequence term (expand_seqterm) as { kind, a, b, step, width }, or null when it is not one. Integers are
// bash's intmax_t (int64; an endpoint or step past it fails, and the group stays literal), read with an
// optional sign; either end written `0d…` / `-0d…` pads every word to the longer end's length, sign included
// (`{+01..03}` is 001 002 003, `{+01..+03}` is 1 2 3). An endpoint or step past 32 bits is unknown
// (BRACE_BIG): bash 5.2's own arithmetic there is not a model to copy (its overflow checks leave some such groups
// literal, `%0*d` truncates a padded value to an int, and `{1..-9223372036854775807..4611686018427387904}`
// aborts bash itself; review pass 2). Letters are single ASCII letters; a letter range crossing `[\]^_`` is
// unknown too: bash runs its words through the later expansions, where a backquote opens a command
// substitution and a backslash quotes the next character.
// Exported: deny-rules.js runs its own file-target brace sequences through braceSeq / braceSeqWords (BRACE_BIG
// read there as its too-many marker), so a change to these rules changes both consumers (2026-11-30).
const I64_MIN = -(2n ** 63n);
const I64_MAX = 2n ** 63n - 1n;
function braceInt(x) {
  if (!/^[-+]?\d+$/.test(x)) return null;
  const v = BigInt(x);
  return v < I64_MIN || v > I64_MAX ? null : v;
}
const I32_MAX = 2n ** 31n - 1n;
function braceSeq(amble) {
  const f = amble.split('..');
  if (f.length !== 2 && f.length !== 3) return null;
  let step = 1n;
  if (f.length === 3) {
    const v = braceInt(f[2]);
    if (v === null) return null;
    step = (v < 0n ? -v : v) || 1n;
  }
  const wide = (v) => v !== null && (v > I32_MAX || v < -I32_MAX);
  const a = braceInt(f[0]);
  const b = braceInt(f[1]);
  if (a !== null && b !== null) {
    if (wide(a) || wide(b) || wide(step)) throw BRACE_BIG;
    const pad = (x) => /^-?0\d/.test(x);
    const width = pad(f[0]) || pad(f[1]) ? Math.max(f[0].length, f[1].length) : 0;
    return { kind: 'int', a, b, step, width };
  }
  if (/^[A-Za-z]$/.test(f[0]) && /^[A-Za-z]$/.test(f[1])) {
    const x = f[0].charCodeAt(0);
    const y = f[1].charCodeAt(0);
    if ((Math.min(x, y) <= 0x60 && Math.max(x, y) >= 0x5b) || wide(step)) throw BRACE_BIG;
    return { kind: 'char', a: BigInt(x), b: BigInt(y), step, width: 0 };
  }
  return null;
}
function braceSeqWords(q, charge) {
  const span = q.b >= q.a ? q.b - q.a : q.a - q.b;
  if (span / q.step + 1n > BigInt(BRACE_MAX)) throw BRACE_BIG;
  const n = Number(span / q.step) + 1;
  const big = q.a < 0n ? -q.a : q.a;
  const big2 = q.b < 0n ? -q.b : q.b;
  charge(n * (Math.max(q.width, String(big > big2 ? big : big2).length + 1) + 1));
  const out = [];
  const step = q.b >= q.a ? q.step : -q.step;
  for (let k = 0, v = q.a; k < n; k++, v += step) {
    if (q.kind === 'char') { out.push(String.fromCharCode(Number(v))); continue; }
    let x = String(v < 0n ? -v : v);
    if (q.width) x = x.padStart(q.width - (v < 0n ? 1 : 0), '0');
    out.push(v < 0n ? `-${x}` : x);
  }
  return out;
}
const BRACE_DEPTH = 64;
// What one word the expansion makes costs, in re-read chars, on top of its length: every consumer reads each
// word again, the git guard in bash at about 40 us a word (10,000 words 0.64 s, 20,000 1.0 s, 100,000 past its
// 3.5 s cut, load ~30), some 30 tokenized chars' worth; 64 keeps a 2x margin, so one extraction's brace words
// stop near 16,000. A hard stop at 64 MiB of units holds even under { countOnly } (corpus replays).
const BRACE_WORD = 64;
const BRACE_HARD = 64 * BUDGET_REREAD;
// The most words one word may expand to (deny-rules.js's EXPAND_LIMIT): past it the word is not built and
// is read as unknown (BRACE_BIG), so a benign `printf 'x%.0s' {1..262144}` (corpus, 60 days: the one call
// over it) costs nothing and refuses only where an unknown word would; the step budget still bounds the sum.
const BRACE_MAX = 4096;
const BRACE_BIG = Symbol('brace-big');
// The words bash's brace expansion (brace_expand) makes of dequoted text holding no quoted brace
// character, empty words kept (the caller drops them). The rest of the word after a group is expanded in
// a loop, not by recursion; alternatives recurse, at most BRACE_DEPTH deep (BRACE_DEEP past it).
// charge(units) throws BRACE_STOP past the budget, before the words are built.
const BRACE_DEEP = Symbol('brace-deep');
// Whether the text holds a brace-free `{…}` written as a sequence term (braceSeq's grammar read lexically, so an
// endpoint past int64, which bash leaves as written, counts too: no BigInt is built for an arbitrarily long digit
// run; review pass 4).
const BRACE_SEQ_LEX = /^(?:[-+]?\d+\.\.[-+]?\d+|[A-Za-z]\.\.[A-Za-z])(?:\.\.[-+]?\d+)?$/;
function braceInnerSeq(s) {
  const re = /\{([^{}]*)\}/g;
  let m;
  while ((m = re.exec(s)) !== null) if (BRACE_SEQ_LEX.test(m[1])) return true;
  return false;
}
// Whether the text holds one of the placeholder characters in cph (each a substitution whose source holds a comma).
function braceHasPh(s, cph) {
  if (!BRACE_PH_RE.test(s)) return false;
  for (const ch of s) if (cph.includes(ch)) return true;
  return false;
}
// Whether a substitution's source holds a comma bash's comma test sees: brace_expand scans a closed group's raw
// text for a `,` skipping only a backslash and the character after it, so a comma inside `$(echo a,b)`, backquotes
// or `$((1,2))` counts (`{3..$(echo a,b)}` is a group of one: bash prints `3..a,b`), and `$(echo a\,b)` does not.
function braceSubComma(src) {
  for (let i = 0; i < src.length; i++) {
    if (src[i] === '\\') { i++; continue; }
    if (src[i] === ',') return true;
  }
  return false;
}
function braceExpandText(t, charge, depth = 0, cph = '') {
  if (depth > BRACE_DEPTH) throw BRACE_DEEP;
  charge(BRACE_WORD);
  const { open, close0 } = braceScan(t);
  let out = [''];
  let s = 0;
  for (;;) {
    let o = open[t[s] === '{' && t[s + 1] === '}' ? s + 2 : s];
    let c = -1;
    while (o !== -1) {
      c = close0[o + 1];
      if (c !== -1) break;
      o = open[o + 1];
    }
    let tack;
    if (o !== -1) {
      const amble = t.slice(o + 1, c);
      if (amble.includes(',') || (cph && braceHasPh(amble, cph))) tack = braceSplit(amble).flatMap((p) => braceExpandText(p, charge, depth + 1, cph));
      else {
        const q = braceSeq(amble);
        if (q) tack = braceSeqWords(q, charge);
        else if (c + 1 < t.length) tack = [t.slice(o, c + 1)];
        else o = -1;
      }
    }
    if (o === -1) {
      const rest = t.slice(s);
      if (rest) { charge(out.length * rest.length); out = out.map((x) => x + rest); }
      return out;
    }
    const pre = t.slice(s, o);
    if (out.length * tack.length > BRACE_MAX) throw BRACE_BIG;
    let tackLen = 0;
    for (const a of tack) tackLen += a.length + pre.length;
    let outLen = 0;
    for (const x of out) outLen += x.length;
    // What this group ADDS (review pass 2: charging every word built so far again made a run of one-word groups,
    // `{a..a}` x 1,650, quadratic): the new characters and the new words. Summed, the charge is what the
    // expansion makes, and every group adds at least a character to each word, so the building is bounded by it.
    charge(out.length * tackLen + (tack.length - 1) * outLen + out.length * (tack.length - 1) * BRACE_WORD);
    const next = [];
    for (const x of out) for (const a of tack) next.push(x + pre + a);
    out = next;
    s = c + 1;
  }
}
// Whether the innermost shell a body runs in is not bash (`sh -c` is dash here, `zsh -c` brace-expands by
// its own rules, `su -c` runs a login shell): its words' brace expansion is not knowable. Top level and
// eval run in the Bash tool's bash.
const BRACE_SHELL_RE = /(?:^|[\s|<>(])(bash|sh|zsh|dash|ksh|su|ash|mksh|hush|posh|busybox)\b/;
function braceShellOff(via) {
  for (let k = (via || []).length - 1; k >= 0; k--) {
    const m = BRACE_SHELL_RE.exec(String(via[k]));
    if (m) return m[1] !== 'bash';
  }
  return false;
}
// A string that may switch brace expansion off: a top-level command naming `set` or a shell beside a `+…B…` flag
// or `+o braceexpand` (`set +B`, `bash +B -c …`). Every word that would expand is then read both ways
// (braceWordTexts). Read from the string's own words: a raw-text match read `echo braceexpand` as one, which made
// `git push {-f,} o` after it unknown and unjudged (review pass 2). A switch inside a quoted body is not seen,
// and its words expand: the stricter reading for every guard. The raw test gates the tokenize (one per extraction).
const BRACE_OFF_RE = /(?:^|\s)\+[A-Za-z]*B|braceexpand/;
const BRACE_OFF_FLAG_RE = /^\+[A-Za-z]*B[A-Za-z]*$/;
function braceOffIn(str) {
  if (!BRACE_OFF_RE.test(str)) return false;
  let toks;
  try { toks = tokenize(str).tokens; } catch { return true; }
  let named = false;
  for (let i = 0; i < toks.length; i++) {
    const t = toks[i];
    if (t.kind !== 'word') { named = false; continue; }
    const b = baseName(t.text);
    if (b === 'set' || SHELLS.has(b)) { named = true; continue; }
    if (named && (BRACE_OFF_FLAG_RE.test(t.text) || (t.text === '+o' && toks[i + 1] && toks[i + 1].text === 'braceexpand'))) return true;
  }
  return false;
}
// The step budget's charge for brace words: re-read units, checked BEFORE the words are built.
function braceCharge(units) {
  if (meter === null) {
    if (units > BUDGET_REREAD) throw BRACE_STOP;
    return;
  }
  meter.chars += units;
  meter.brace = (meter.brace || 0) + units;
  if (meter.chars - meter.base > BUDGET_REREAD && overBudget()) throw BRACE_STOP;
  if (meter.brace > BRACE_HARD) throw BRACE_STOP;
}
// A substitution in a brace word: bash's brace pass skips `$( )`, backquotes, `$(( ))` and `<( )` whole, so
// a comma inside one separates nothing (`{$(echo a,b),c}` is two words), and the words a group makes keep
// it or lose it by where it stood (`{,}$(x)`: both hold it; `{$(x),}`: one word, made of it alone). Each
// substitution stands in the text as one placeholder character at its K6 `subPos` (BRACE_PH + its index)
// while the text expands; a word that holds placeholders gets those substitutions back with their new
// positions. A substitution with no position (`at` -1: inside `${…}`) makes the word unknown.
const BRACE_PH = 0xe000;
const BRACE_PH_MAX = 4096;
const BRACE_PH_RE = /[\ue000-\uf8ff]/;
// The words a brace word becomes: null when it stays as written (not braceBare, nothing expands, or
// the budget is spent), [] when every word it makes is empty, or a list of texts holding placeholders
// (braceTokens maps them back). A word whose braces bash may read otherwise than its dequoted text says
// is { unknown: true }:
//   - braceQuoted (a quoted or escaped `{`, `}` or `,`; a `$` that cannot open `${`);
//   - a `${…}` copied as written holding a quote, a backslash, a backquote or a `$(` its own parse
//     honours and this scan does not (`{${X:-"}"},}`, `{a,${x:-$(echo })},b}`);
//   - quoting or an escape elsewhere in the word (`quoted`, K11 `braceEsc`) where it can change the
//     grammar: before a `{}` that a `,` / `..` and a `}` follow (bash skips a `{}` only at the start of the
//     raw text or after whitespace: `""{},a}` and `{''},a}` expand, `\ {},a}` does not), or a `..` between
//     a `{` and a `}` when the text also holds a comma (a substitution's source included) or a whole sequence
//     (a quoted or escaped character inside a sequence or a `..` makes it none, and a quoted `.` moves which `..`
//     bash counts: `{1.''.3}`, `{1\..3}`, `{'1'..3}` stay literal, `''{1..3}` expands, the same text; close review
//     round 2, 2026-11-04). With neither, bash's raw pass has no group to expand: `--{h"ar"d..x}` stays as written;
//   - a group nested past BRACE_DEPTH, more than BRACE_MAX words, a letter range through `[\]^_``;
//   - brace expansion possibly off where the word runs; an empty word in a quoted word.
function braceWordTexts(x, off = false, prove = false) {
  if (!x || !x.braceBare || x.literal) return null;
  const UNKNOWN = { unknown: true };
  // The sites below that read a word unknown only for its quoting: a witness may prove bash leaves it as written.
  const quotedUnknown = () => (prove && braceAsWritten(x) ? null : UNKNOWN);
  if (x.braceQuoted) return quotedUnknown();
  const text = x.text;
  if (text.includes('${') && /["'\\`]|\$\(/.test(text)) return UNKNOWN;
  let seqQ = false;
  if (x.quoted !== 'none' || x.braceEsc) {
    const e = text.indexOf('{}');
    if (e !== -1) {
      const a = text.indexOf(',', e + 2);
      const b = text.indexOf('..', e + 2);
      const sep = a === -1 ? b : b === -1 ? a : Math.min(a, b);
      if (sep !== -1 && text.indexOf('}', sep + 1) !== -1) return quotedUnknown();
    }
    const o = text.indexOf('{');
    const d = o === -1 ? -1 : text.indexOf('..', o + 1);
    if (d !== -1 && text.indexOf('}', d + 2) !== -1) seqQ = true;
  }
  const subs = x.subs || [];
  let t = text;
  let cph = '';
  if (subs.length) {
    const pos = Array.isArray(x.subPos) ? x.subPos : [];
    if (pos.length !== subs.length || subs.length > BRACE_PH_MAX || BRACE_PH_RE.test(text)) return UNKNOWN;
    t = '';
    let last = 0;
    for (let k = 0; k < pos.length; k++) {
      const at = pos[k] && pos[k].at;
      if (!Number.isInteger(at) || at < last || at > text.length) return UNKNOWN;
      t += text.slice(last, at) + String.fromCharCode(BRACE_PH + k);
      if (braceSubComma(String(subs[k]))) cph += String.fromCharCode(BRACE_PH + k);
      last = at;
    }
    t += text.slice(last);
  }
  // Quoting or an escape with a `..` between a `{` and a `}`: bash may count the `..` (or a sequence) otherwise
  // than this text says. Its raw pass can expand only a group with a comma or a valid sequence written whole, so
  // with neither in the text (a comma in a substitution's source included) the word stays as written.
  if (seqQ) return t.includes(',') || cph || braceInnerSeq(t) ? quotedUnknown() : null;
  // A group needs a `,` or a `..` to close: without one, nothing expands (and nothing is scanned).
  if (!t.includes(',') && !t.includes('..')) return null;
  let words;
  try { words = braceExpandText(t, braceCharge, 0, cph); } catch (e) {
    if (e === BRACE_STOP) return null;
    if (e === BRACE_DEEP || e === BRACE_BIG) return UNKNOWN;
    throw e;
  }
  if (words.length === 1 && words[0] === t) return null;
  // Brace expansion may be off where the word runs (`set +B`, a shell other than bash): the word is unknown as
  // written, and the words bash makes with it on are kept as its other reading (`alt`, F1: both readings), so a
  // guard judging the expanded words still sees them. A word holding a substitution takes no second reading.
  if (off || (meter !== null && meter.braceOff)) {
    const alt = words.filter((w) => w !== '');
    return alt.length && !subs.length ? { unknown: true, alt } : UNKNOWN;
  }
  // An empty word bash drops, unless the word was quoted (`""{,a}` keeps a quoted empty word, `{"",a}`
  // too, which this text cannot tell apart from `{"a",}`): then it is unknown. A word holding a
  // substitution is not empty: bash expands it later.
  if (words.some((w) => w === '') && x.quoted !== 'none') return UNKNOWN;
  return words.filter((w) => w !== '');
}
// The tokens a brace word becomes (see braceWordTexts): each keeps the word's quoting, the substitutions
// whose placeholders it holds (with their positions in its own text), its K5 flags only when it still
// holds a `$`, and no brace flags, so it is never expanded twice.
function braceTokens(x, off = false, prove = false) {
  const r = braceWordTexts(x, off, prove);
  if (r === null) return null;
  const { braceBare, braceQuoted, braceEsc, ...rest } = x;
  if (!Array.isArray(r)) return [r.alt ? { ...rest, braceUnknown: true, braceAlt: r.alt } : { ...rest, braceUnknown: true }];
  const subs = x.subs || [];
  return r.map((w) => {
    let text = w;
    let ws = subs;
    let wp = x.subPos;
    if (subs.length) {
      text = '';
      ws = [];
      wp = [];
      for (let i = 0; i < w.length; i++) {
        const k = w.charCodeAt(i) - BRACE_PH;
        if (k >= 0 && k < subs.length) { ws.push(subs[k]); wp.push({ ...x.subPos[k], at: text.length }); } else text += w[i];
      }
    }
    return {
      ...rest, text, subs: ws, subPos: wp,
      expBare: !!x.expBare && text.includes('$'), expDouble: !!x.expDouble && text.includes('$'),
    };
  });
}

// WORD WITNESS (K12, 2026-11-05, operator ruling F1): a fact from the tokenizer's `frags` moves a reading only
// when a second reader of the word's raw source agrees with it, character for character. The 2026-10-09 ruling kept
// fragments out of the tokenizer because a misread class would fail open for every consumer; this reader shares no
// code with the tokenizer (no tokenize, no findBraceClose / findParenClose), so one lexing mistake moves nothing.
// wordWitness(raw): the dequoted text of a word and each character's quoting, or null for anything outside its small
// grammar (`$(`, a backquote, `$'`, `$"`, `$$`, a `${…}` other than `${NAME}`, a line continuation, an unclosed
// quote, a bare metacharacter): unsupported keeps the old reading. Kinds: 0 bare, 1 single-quoted or escaped inside
// double quotes, 2 double-quoted, 3 a bare backslash escape. `empties`: where an empty pair sits. `cuts`: every text
// position where a quoted string or an escape starts or ends, ascending. `at`: each character's index in raw. No state
// read or written.
/*
presteer-evidence: reports/2026-11-05-presteer-extractor-per-reference-expansion-provenance-evidence/presteer-release-1.json
*/
// Sticky, read in place: a name of any length is one `${NAME}` span (a 260-character window refused a longer one, so a
// quote-ended name rewritten as `${NAME}` past 255 characters lost its witness).
const WITNESS_REF_RE = /\$\{[A-Za-z_][A-Za-z0-9_]*\}/y;
function wordWitness(raw) {
  let text = '';
  const kinds = [];
  const empties = [];
  const cuts = [];
  const at = [];
  // `r`: the raw index of t's first character; t is always contiguous in raw.
  const add = (t, k, r) => { text += t; for (let n = 0; n < t.length; n++) { kinds.push(k); at.push(r + n); } };
  const cut = () => { if (cuts[cuts.length - 1] !== text.length) cuts.push(text.length); };
  // A `$` at i, bare or double-quoted: its span's length, 0 when the grammar stops here.
  const dollar = (i) => {
    const n = raw[i + 1];
    if (n === '(' || n === "'" || n === '"' || n === '$' || n === '`') return 0;
    if (n !== '{') return 1;
    WITNESS_REF_RE.lastIndex = i;
    const m = WITNESS_REF_RE.exec(raw);
    return m ? m[0].length : 0;
  };
  let i = 0;
  while (i < raw.length) {
    const c = raw[i];
    if (c === '\\') {
      if (i + 1 >= raw.length || raw[i + 1] === '\n') return null;
      cut();
      add(raw[i + 1], 3, i + 1);
      cut();
      i += 2;
    } else if (c === "'") {
      const j = raw.indexOf("'", i + 1);
      if (j === -1) return null;
      if (j === i + 1) empties.push(text.length);
      cut();
      add(raw.slice(i + 1, j), 1, i + 1);
      cut();
      i = j + 1;
    } else if (c === '"') {
      let j = i + 1;
      if (raw[j] === '"') empties.push(text.length);
      cut();
      for (;;) {
        if (j >= raw.length) return null;
        const d = raw[j];
        if (d === '"') break;
        if (d === '`') return null;
        if (d === '\\') {
          const e = raw[j + 1];
          if (e === undefined || e === '\n') return null;
          if ('$`"\\'.includes(e)) { cut(); add(e, 1, j + 1); cut(); j += 2; } else { add(d, 2, j); j += 1; }
        } else if (d === '$') {
          const n = dollar(j);
          if (!n) return null;
          add(raw.slice(j, j + n), 2, j);
          j += n;
        } else { add(d, 2, j); j += 1; }
      }
      cut();
      i = j + 1;
    } else if (c === '$') {
      const n = dollar(i);
      if (!n) return null;
      add(raw.slice(i, i + n), 0, i);
      i += n;
    } else if (/[\s;&|<>()`]/.test(c)) {
      return null;
    } else { add(c, 0, i); i += 1; }
  }
  return { text, kinds, empties, cuts, at };
}
// A word's witness when it agrees with the word's K12 record, else null: the text, every character's quoting and every
// empty pair. A copied token (`{ ...x }`) has no record (K12: non-enumerable), so a rewrite voids it.
function witnessed(x) {
  const f = x && x.frags;
  if (!f || f.of !== x.text) return null;
  const w = wordWitness(f.raw);
  if (!w || w.text !== x.text) return null;
  const n = x.text.length;
  const kinds = new Uint8Array(n);
  const empties = [];
  for (const [a, b, k] of f.list) {
    if (k === 'E') { if (a !== b) return null; empties.push(a); continue; }
    if (a > b || b > n) return null;
    for (let i = a; i < b; i++) if (k === 'S') kinds[i] = 1; else if (kinds[i] === 0) kinds[i] = 2;
  }
  for (let i = 0; i < n; i++) if ((w.kinds[i] === 3 ? 1 : w.kinds[i]) !== kinds[i]) return null;
  if (empties.length !== w.empties.length || empties.some((e, i) => e !== w.empties[i])) return null;
  return w;
}
// The witness when its cuts are the K12 record's too (every fragment's start and end), else null: where a quoted string
// or an escape starts or ends is a second fact, not implied by the kinds (`"$F""d"` is all double-quoted).
function witnessedCuts(x) {
  const w = witnessed(x);
  if (!w) return null;
  const fc = new Set();
  for (const [a, b] of x.frags.list) { fc.add(a); fc.add(b); }
  if (fc.size !== w.cuts.length || w.cuts.some((c) => !fc.has(c))) return null;
  return w;
}
// QUOTE-ENDED NAMES (2026-11-13, brief 2026-10-13-extractor-quoted-reference-fused-with-following-text). A word's
// text is its dequoted characters, so `"$F"e` arrives as `$Fe` and every reference scan read the name `Fe`; bash ends
// the name at the quote (`F=--forc; git push "$F"e` pushes `--force`), and so at an opening quote, an escape or an
// empty pair (`$F"e"`, `$F\e`, `$F''e`). Where the word's witness agrees with its K12 record on every character's
// quoting and on every cut, each `$NAME` whose name meets a cut with a name character after it is written `${NAME}`,
// in the text and in the raw source alike (`"${F}"e`, bash's same word), and the record is rebuilt to match; the
// rebuilt token must witness again or the word keeps its old reading. A word holding a literal `$` (escaped or
// single-quoted) keeps its old reading too: the scans downstream read every `$` of the dequoted text as a reference, so
// `\$G"$H"ld` would fill the literal `$G` beside the newly ended `$H` (bash: `$Gbuild`). Every reference scan downstream (REF_RE, the
// head readings, the runtime-write scan, the scope guard's targets) then reads the name bash reads. Outside the
// witness's grammar (`$'…'`, `$"…"`, a substitution in the word, `${…}` with an operator) nothing moves. One pass over
// a word the tokenizer just read, so, like collectSubstitutions, it is not charged to the step budget.
/*
presteer-evidence: reports/2026-11-13-presteer-extractor-quoted-reference-fused-evidence/presteer-release-2.json
*/
const NAME_CH_RE = /[A-Za-z0-9_]/;
const FUSED_HINT_RE = /\$[A-Za-z_]/;
function quoteEndedNames(x) {
  const s = x.text;
  if (!x.frags || (x.subs || []).length || !FUSED_HINT_RE.test(s)) return null;
  const w = witnessedCuts(x);
  if (!w) return null;
  const n = s.length;
  for (let i = 0; i < n; i++) if (s[i] === '$' && (w.kinds[i] === 1 || w.kinds[i] === 3)) return null;
  const isCut = new Uint8Array(n + 1);
  for (const c of w.cuts) isCut[c] = 1;
  const pairs = [];
  for (let i = 0; i < n; i++) {
    if (s[i] !== '$' || (w.kinds[i] !== 0 && w.kinds[i] !== 2)) continue;
    if (isCut[i + 1] || !/[A-Za-z_]/.test(s[i + 1] || '')) continue;
    let q = i + 2;
    while (q < n && !isCut[q] && NAME_CH_RE.test(s[q])) q++;
    if (q < n && NAME_CH_RE.test(s[q])) pairs.push([i, q]);
    i = q - 1;
  }
  if (!pairs.length) return null;
  // Text index i moves right by one for each `{` before it (after a `$` at p < i) and each `}` at or before it (q <= i).
  const shift = new Int32Array(n + 1);
  for (const [p, q] of pairs) { shift[p + 1]++; shift[q]++; }
  for (let i = 1; i <= n; i++) shift[i] += shift[i - 1];
  const map = (i) => i + shift[i];
  let text = '';
  let last = 0;
  for (const [p, q] of pairs) { text += s.slice(last, p + 1) + '{' + s.slice(p + 1, q) + '}'; last = q; }
  text += s.slice(last);
  const f = x.frags;
  const ins = [];
  for (const [p, q] of pairs) { ins.push([w.at[p] + 1, '{'], [w.at[q - 1] + 1, '}']); }
  let raw = '';
  last = 0;
  for (const [r, ch] of ins) { raw += f.raw.slice(last, r) + ch; last = r; }
  raw += f.raw.slice(last);
  const tok = { ...x, text };
  Object.defineProperty(tok, 'frags', { value: { of: text, list: f.list.map(([a, b, k]) => [map(a), map(b), k]), raw } });
  const v = witnessedCuts(tok);
  return v && v.text === text ? tok : null;
}
// Whether bash's brace pass leaves a quoted brace word as written, for a word that is exactly `--{…}`: nothing before it
// (`-fde{','}` stays a cluster git reads), no tail, no glob (`--har[d{',']` is `--hard` after pathname expansion), no
// nesting, short enough that the proof costs nothing the step budget would notice, so it adds no refusal. Read from its witness: a quoted character and an
// empty pair stand as one placeholder each, as they do in bash's raw text (`{'1'..3}` has no sequence, `''{1..3}` has
// one), a quoted comma as another (bash's test for a separator in a group closed by `..` skips only a backslash:
// `{3..'a,b'}` loses its braces). Only "as written" moves a word; one that may expand stays unknown.
const BRACE_Q = '\ue000';
const BRACE_QC = '\ue001';
const BRACE_WORD_SHAPE_RE = /^--\{[A-Za-z0-9.,'"\\]{0,60}\}$/;
function braceAsWritten(x) {
  const w = witnessed(x);
  if (!w || !BRACE_WORD_SHAPE_RE.test(x.frags.raw) || BRACE_PH_RE.test(w.text)) return false;
  let t = '';
  let e = 0;
  for (let i = 0; i <= w.text.length; i++) {
    while (e < w.empties.length && w.empties[e] === i) { t += BRACE_Q; e++; }
    if (i === w.text.length) break;
    if (w.kinds[i] === 0) t += w.text[i];
    else t += w.text[i] === ',' && w.kinds[i] !== 3 ? BRACE_QC : BRACE_Q;
  }
  let words;
  try { words = braceExpandText(t, () => {}, 0, BRACE_QC); } catch { return false; }
  return words.length === 1 && words[0] === t;
}

// PROVENANCE: a `bash -c` body written exactly `<NAME>=<value>; <head>` with its head `""$NAME`, `''$NAME`, `$NAME""` or
// `$NAME''`: { name, value, form, at, end }, or null. A reading of the text itself, sharing nothing with the tokenizer. NAME
// is none bash sets for itself (`BASH_COMMAND=; $BASH_COMMAND"" x` reads the running command, not the empty value).
const SHELL_SET_NAME_RE = /^(?:BASH.*|COMP_.*|COPROC|DIRSTACK|EPOCH.*|EUID|FUNCNAME|GROUPS|HISTCMD|HOSTNAME|HOSTTYPE|IFS|LINENO|MACHTYPE|MAPFILE|OLDPWD|OPTARG|OPTERR|OPTIND|OSTYPE|PIPESTATUS|PPID|PWD|RANDOM|READLINE.*|REPLY|SECONDS|SHELLOPTS|SHLVL|SRANDOM|UID|_)$/;
// After the head only plain words: `&&` or `;` would run on past a command HEAD reads as moving directory.
const EMPTY_BODY_RE = /^([A-Za-z_][A-Za-z0-9_]*)=(|"[^"$`\\\n]*"|'[^'$`\\\n]*'); ((?:""|'')\$\1|\$\1(?:""|''))(?: [A-Za-z0-9_.:/=@%+,-]+)*$/;
function emptyBody(x) {
  const m = EMPTY_BODY_RE.exec(x.text);
  if (!m || SHELL_SET_NAME_RE.test(m[1]) || !unexpanded([x])) return null;
  const at = m[1].length + 1 + m[2].length + 2;
  return { name: m[1], value: m[2].slice(1, -1), form: m[3][0] === '$' ? 'tail' : 'lead', at, end: at + m[3].length };
}

// bodyProv's pasted text: 43 records at most (`echo; `), at most 172 PASTE_GUARD units (`guardCost` tops out at 4), so a paste
// base never made reaches no budget.
const BODY_VALUE_CAP = 256;
const ONE_DQ_RE = /^"(?:[^"\\`]|\\\$)*"$/;
const HEAD_SHAPE_RE = /^\$[A-Za-z_][A-Za-z0-9_]*(?: \$[A-Za-z_][A-Za-z0-9_]*)+$/;
// Only name characters, or a whole bare reference: a subscript (`${X[Y]}`) or `${!I}` evaluates code, a glob reads the directory.
const WORD_CHARS = 'A-Za-z0-9_.:/=@%+,-';
const ECHO_WORDS = `echo(?: (?:[${WORD_CHARS}]+|\\$[A-Za-z_][A-Za-z0-9_]*))*`;
const LIVE_VALUE_RE = new RegExp(`^[${WORD_CHARS}]*(?: [${WORD_CHARS}]+)*$`);
const ECHO_SHAPE_RE = new RegExp(`^${ECHO_WORDS}(?:; ${ECHO_WORDS})*$`);

// A word that is exactly its text: no quoting, expansion or brace, and no substitution. `text` alone cannot say so: the tokenizer
// keeps a substitution out of it (`A=$(x)` reads `A=`, `eval$(x)` reads `eval`, `reset$(x)` reads `reset`).
const literalWord = (t) => !t.frags && !(t.subs || []).length && !t.expBare && !t.expDouble && !t.braceBare && t.procsub === undefined;
// A word written `NAME=<literal>`, the whole word: nothing in it runs (`X=~` reads HOME, `Z=$[IFS=1]` and `Z=$((Q))` run code on
// the right-hand side), and NAME is unquoted and nothing bash reads for itself.
const PLAIN_ASSIGNMENT_RE = /^([A-Za-z_][A-Za-z0-9_]*)=(?:[A-Za-z0-9_:.,+=@%/-]*|'[^']*'|"[^"$`\\]*")$/;
const SHELL_READ_NAME_RE = /^(?:CDPATH|ENV|GLOBIGNORE|HOME|PATH|POSIXLY_CORRECT)$/;
function plainAssignment(t) {
  // The tokenizer keeps a substitution out of `text`: `A=$(x)` reads `A=` there, so its own markers are read first.
  if ((t.subs || []).length || t.expBare || t.expDouble || t.braceBare || t.procsub !== undefined) return false;
  const m = PLAIN_ASSIGNMENT_RE.exec(t.frags ? t.frags.raw : t.text);
  return !!m && !SHELL_SET_NAME_RE.test(m[1]) && !SHELL_READ_NAME_RE.test(m[1]);
}

function plainValue(text) {
  const { tokens } = tokenize(text);
  return tokens.every((t) => t.kind === 'word' && t.quoted === 'none' && !(t.subs || []).length &&
    t.procsub === undefined && !t.expBare && !t.expDouble && braceWordTexts(t) === null) &&
    tokens.map((t) => t.text).join(' ') === text.split(/\s+/).filter((p) => p !== '').join(' ');
}

// ARGUMENT SPLICES: the outer shell's `${N<op>…}` on a KNOWN value (pass 6, F1.2: `${X%zzz}`, `${X:0}` and
// `${X/q/q}` of a known non-plain value were left as written, so the paste never saw the value).
// Patterns are bash globs (`*`, `?`, `[…]`, `\x`); a form not computable here throws PASTE_OVERFLOW
// (fail closed: the body is unreadable).
const DEFAULT_OPS = new Set([':-', '-', ':=', '=']);
// A bash glob as units: a literal character, `?`, `*`, or a bracket expression's JS class source. Bracket
// expressions follow bash (pass 10, F1.1 / F1.3): a leading `!` or `^` negates, a leading `]` is a member,
// POSIX classes (`[:alnum:]` …) are members, `\x` is x, a range whose ends are out of order matches nothing,
// and a `[` with no closing `]` is a literal `[`. Anything else it cannot read throws PASTE_OVERFLOW.
const POSIX_CLASSES = {
  alpha: 'a-zA-Z', digit: '0-9', alnum: 'a-zA-Z0-9', upper: 'A-Z', lower: 'a-z', space: ' \\t\\n\\r\\f\\v',
  blank: ' \\t', punct: '!-\\/:-@\\[-`{-~', xdigit: '0-9A-Fa-f', cntrl: '\\x00-\\x1f\\x7f', print: '\\x20-\\x7e',
  graph: '\\x21-\\x7e', word: '\\w',
};
const reChar = (c) => '\\u' + c.charCodeAt(0).toString(16).padStart(4, '0');
function globUnits(p) {
  const units = [];
  for (let i = 0; i < p.length; i++) {
    const c = p[i];
    if (c === '\\' && i + 1 < p.length) { units.push({ lit: p[++i] }); continue; }
    if (c === '*') { if (!units.length || units[units.length - 1].star !== true) units.push({ star: true }); continue; }
    if (c === '?') { units.push({ any: true }); continue; }
    if (c === '[') {
      let j = i + 1;
      let neg = false;
      if (p[j] === '!' || p[j] === '^') { neg = true; j++; }
      const members = [];
      let first = true;
      let closed = -1;
      while (j < p.length) {
        if (p[j] === ']' && !first) { closed = j; break; }
        first = false;
        if (p[j] === '[' && p[j + 1] === ':') {
          const e = p.indexOf(':]', j + 2);
          if (e === -1) throw PASTE_OVERFLOW;
          const cls = POSIX_CLASSES[p.slice(j + 2, e)];
          if (!cls) throw PASTE_OVERFLOW;
          members.push(cls);
          j = e + 2;
          continue;
        }
        if (p[j] === '[' && (p[j + 1] === '.' || p[j + 1] === '=')) throw PASTE_OVERFLOW;
        // An escaped `[` before `:` `.` `=`, or a range ending in `[` before one, bash reads as a class,
        // collating symbol or equivalence class bound (pass 11, F1.2): not computed.
        if (p[j] === '\\' && p[j + 1] === '[' && /[:.=]/.test(p[j + 2] || '')) throw PASTE_OVERFLOW;
        let lo = p[j];
        if (lo === '\\' && j + 1 < p.length) lo = p[++j];
        j++;
        if (p[j] === '-' && j + 1 < p.length && p[j + 1] !== ']') {
          const end = p[j + 1] === '\\' ? j + 2 : j + 1;
          if (p[end] === '[' && /[:.=]/.test(p[end + 1] || '')) throw PASTE_OVERFLOW;
          let hi = p[j + 1];
          j += 2;
          if (hi === '\\' && j < p.length) hi = p[j++];
          if (lo.charCodeAt(0) <= hi.charCodeAt(0)) members.push(reChar(lo) + '-' + reChar(hi));
          continue;
        }
        members.push(reChar(lo));
      }
      if (closed === -1) { units.push({ lit: '[' }); continue; }
      const body = members.join('');
      units.push({ cls: neg ? (body ? `[^${body}]` : '[\\s\\S]') : (body ? `[${body}]` : '(?!)') });
      i = closed;
      continue;
    }
    units.push({ lit: c });
  }
  return units;
}
function unitsSource(units, lazy) {
  return units.map((u) => (u.star ? (lazy ? '[\\s\\S]*?' : '[\\s\\S]*') : u.any ? '[\\s\\S]' : u.cls !== undefined ? u.cls : reChar(u.lit))).join('');
}
function safeRe(src, flags) {
  try { return new RegExp(src, flags); } catch { throw PASTE_OVERFLOW; }
}
const OP_VALUE_MAX = 65536;
// The most regex steps one operator may take (about 5 ms; C14). A glob becomes a backtracking regex, so its
// worst case is the value's length to the power of its `*` count, one more when the match may start
// anywhere (`/`, `//`, `%%`, `/%`): `${X//*a*a*a*c/}` on 2,000 a's ran past 20 s, where HEAD takes 40 ms,
// and a guard past its deadline lets the command through. Past the bound the operator overflows; its steps
// are charged to the expansion's work (opSteps >> 12 units, one unit about 1 us).
const OP_STEPS = 1 << 24;
function opSteps(v, op, args) {
  const n = Math.max(1, v.length);
  if (!/^(?:##?|%%?|\/[\/#%]?)$/.test(op)) return n;
  // The stars the regex will hold, counted on the units it is built from (pass 13b: a source scan skipped a
  // `*` right after an escaped `\*`, so `*\**\**…` counted one star and ran unbounded).
  const stars = globUnits(args[0] || '').filter((u) => u.star).length;
  const free = op === '/' || op === '//' || op === '%%' || op === '/%';
  return Math.pow(n, Math.max(1, stars + (free ? 1 : 0)));
}
// One regex per operator. A glob's greedy match is its longest and its lazy one its shortest, as bash's
// pattern rules need; `%` matches the reversed pattern on the reversed value. Polynomial in the value
// (opSteps), never linear: the caller bounds it first.
function applyOp(v, op, args) {
  if (op === ':?' || op === '?') return v;
  if (/^(?:##?|%%?)$/.test(op)) {
    if (v.length > OP_VALUE_MAX) throw PASTE_OVERFLOW;
    const units = globUnits(args[0] || '');
    if (op === '#' || op === '##') {
      const m = safeRe(`^(?:${unitsSource(units, op === '#')})`).exec(v);
      return m ? v.slice(m[0].length) : v;
    }
    if (op === '%%') {
      const m = safeRe(`(?:${unitsSource(units, false)})$`).exec(v);
      return m ? v.slice(0, m.index) : v;
    }
    const rv = [...v].reverse().join('');
    const m = safeRe(`^(?:${unitsSource(units.slice().reverse(), true)})`).exec(rv);
    return m ? v.slice(0, v.length - m[0].length) : v;
  }
  if (op[0] === '/') {
    if (v.length > OP_VALUE_MAX) throw PASTE_OVERFLOW;
    const [pat, rep0] = args;
    // bash reads a bracket opening with `]` (`[!]a]`) differently in a replacement pattern: not computed; nor
    // one never closed (pass 15: `${V/%[*/}` leaves the value, this read `[` as a literal and stripped it).
    if (/\[[!^]?\]/.test(pat || '') || /(?:^|[^\\])\[[^\]]*$/.test(pat || '')) throw PASTE_OVERFLOW;
    // bash matches a replacement pattern ENDING in an escaped `*` unlike its other patterns (pass 11, F1.2:
    // `${X/*\*/}` leaves a value not ending in `*` alone): not computed when the value holds a `*`; without
    // one, no reading of the pattern can match.
    { const u = globUnits(pat || ''); if (u.length && u[u.length - 1].lit === '*') { if (!v.includes('*')) return v; throw PASTE_OVERFLOW; } }
    // The replacement goes through quote removal (`\&` is `&`); an unescaped `&` is the matched text
    // (bash 5.2's patsub_replacement, on by default; pass 13b). Beside a quote character, whose reading in a
    // replacement this does not model, an `&` is not computed.
    const r0 = rep0 || '';
    let amp = false;
    for (let i = 0; i < r0.length; i++) { if (r0[i] === '\\') { i++; continue; } if (r0[i] === '&') amp = true; }
    if (amp && /['"]/.test(r0)) throw PASTE_OVERFLOW;
    const repFor = (m) => {
      if (!amp) return r0.replace(/\\([\s\S])/g, '$1');
      let out = '';
      for (let i = 0; i < r0.length; i++) {
        if (r0[i] === '\\' && i + 1 < r0.length) { out += r0[++i]; continue; }
        out += r0[i] === '&' ? m : r0[i];
      }
      return out;
    };
    const src = pat === '' ? '' : unitsSource(globUnits(pat), false);
    // `/#` and `/%` anchor even an empty pattern (bash inserts the replacement).
    if (op === '/#') { const m = safeRe(`^(?:${src})`).exec(v); return m ? repFor(m[0]) + v.slice(m[0].length) : v; }
    if (op === '/%') { const m = safeRe(`(?:${src})$`).exec(v); return m ? v.slice(0, m.index) + repFor(m[0]) : v; }
    if (pat === '') return v;
    if (v === '') return safeRe(`^(?:${src})$`).test('') ? repFor('') : '';
    // Leftmost-longest (bash's match); `//` again after each match. An empty match changes nothing.
    if (op === '/') { const m = safeRe(`(?:${src})`).exec(v); return m && m[0] !== '' ? v.slice(0, m.index) + repFor(m[0]) + v.slice(m.index + m[0].length) : v; }
    return v.replace(safeRe(`(?:${src})`, 'g'), (m) => (m === '' ? '' : repFor(m)));
  }
  if (op === ':') {
    const m = /^\s*(-?\d+)\s*(?::\s*(-?\d+)\s*)?$/.exec(args[0]);
    if (!m) throw PASTE_OVERFLOW;
    let off = Number(m[1]);
    if (off < 0) off = Math.max(0, v.length + off);
    if (m[2] === undefined) return v.slice(off);
    const len = Number(m[2]);
    return len < 0 ? v.slice(off, Math.max(off, v.length + len)) : v.slice(off, off + len);
  }
  if (/^(?:\^\^?|,,?)$/.test(op)) {
    if (args[0] !== '') throw PASTE_OVERFLOW;
    const up = op[0] === '^';
    const f = (c) => (up ? c.toUpperCase() : c.toLowerCase());
    return op.length === 2 ? f(v) : f(v.slice(0, 1)) + v.slice(1);
  }
  throw PASTE_OVERFLOW;
}
// `pat/rep` of a `${N/pat/rep}`: split at the first `/` no backslash escapes. After `/` and `//` the
// pattern's first character is its own even when it is `/` (`${V////}` replaces `/`); after `/#` and `/%`
// the pattern may be empty (`${V/#//}` puts `/` in front).
function splitReplace(t, op) {
  for (let i = op === '/#' || op === '/%' ? 0 : 1; i < t.length; i++) { if (t[i] === '\\') { i++; continue; } if (t[i] === '/') return [t.slice(0, i), t.slice(i + 1)]; }
  return [t, ''];
}
// A heredoc's raw text with its line continuations joined (a newline behind an odd run of backslashes):
// bash joins them before it expands the body (pass 6, F6.1: `$\<nl>X` is $X).
const joinContinuations = (t) => t.replace(/(\\+)\n/g, (m, b) => (b.length % 2 ? b.slice(1) : m));

// REFERENCE DEFAULTS (expandWord): the index of the `}` that closes a `${` opened just before `i`, as bash reads
// it outside double quotes, or -1 when none does. Like the tokenizer's findBraceClose, plus what bash also honours
// there: a `$'…'` span, where `\'` does not end the quote, and backquotes. A nested `${`, `$(`, quote or backslash
// is skipped as findBraceClose skips it.
function refBraceEnd(str, i) {
  while (i < str.length) {
    const ch = str[i];
    if (ch === '}') return i;
    if (ch === '\\') { i += 2; continue; }
    if (ch === "'" || ch === '`') { const j = str.indexOf(ch, i + 1); if (j === -1) return -1; i = j + 1; continue; }
    if (ch === '"') {
      i++;
      while (i < str.length && str[i] !== '"') {
        if (str[i] === '\\') { i += 2; continue; }
        if (str[i] === '$' && str[i + 1] === '(') { i = shellTokenize.findParenClose(str, i + 2, false) + 1; continue; }
        if (str[i] === '$' && str[i + 1] === '{') { const e = refBraceEnd(str, i + 2); if (e === -1) return -1; i = e + 1; continue; }
        i++;
      }
      if (i >= str.length) return -1;
      i++;
      continue;
    }
    if (ch !== '$') { i++; continue; }
    let e = i;
    while (str[e] === '$') e++;
    const odd = (e - i) % 2 === 1;
    if (odd && str[e] === "'") {
      let k = e + 1;
      while (k < str.length && str[k] !== "'") k += str[k] === '\\' ? 2 : 1;
      if (k >= str.length) return -1;
      i = k + 1;
    } else if (odd && str[e] === '(') {
      const c = shellTokenize.findParenClose(str, e + 1, false);
      if (c >= str.length) return -1;
      i = c + 1;
    } else if (odd && str[e] === '{') {
      const c = refBraceEnd(str, e + 1);
      if (c === -1) return -1;
      i = c + 1;
    } else i = e;
  }
  return -1;
}

// ARGUMENT SPLICES: every `$NAME`, `${NAME}`, positional (`$1`, `${10}`, `$@`, `$*`) and default form
// (`${N:-w}`, `${N-w}`, `${N:=w}`, `${N=w}`, `${N:+w}`, `${N:?w}`) and operator form (`${N#p}`, `${N%%p}`,
// `${N/p/r}`, `${N:o:l}`, `${N^^}`, … pass 6, F1.2) in a text, its braces balanced so an operand may itself
// hold references (`${A:-${B}}`). `${#N}`, `${!N}` and `$(`, `$((`, `$'…'` are not pasted: left as
// written for the inner shell. `heredoc`: a `$` behind an odd run of backslashes is text.
function scanRefs(text, heredoc) {
  const out = [];
  for (let i = text.indexOf('$'); i !== -1 && i < text.length; i = text.indexOf('$', i + 1)) {
    if (heredoc) { let b = 0; for (let k = i - 1; k >= 0 && text[k] === '\\'; k--) b++; if (b % 2) continue; }
    const c = text[i + 1];
    if (c === '{') {
      let d = 1;
      let k = i + 2;
      while (k < text.length && d > 0) {
        if (text[k] === '\\') { k += 2; continue; }
        if (text[k] === '$' && text[k + 1] === '{') { d++; k += 2; continue; }
        if (text[k] === '}') d--;
        if (d > 0) k++;
      }
      if (d !== 0) continue;
      const inside = text.slice(i + 2, k);
      const m = /^([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[@*])(?:(:?[-=+?]|##?|%%?|\/[\/#%]?|\^\^?|,,?|:)([\s\S]*))?$/.exec(inside);
      if (m) { out.push({ start: i, end: k + 1, name: m[1], op: m[2], dflt: m[3] || '', raw: text.slice(i, k + 1) }); i = k; continue; }
      // `${!N}` reads the variable N names; `${N[i]…}` an array element (pass 8, F1.4).
      const ind = /^!([A-Za-z_][A-Za-z0-9_]*)$/.exec(inside);
      if (ind) { out.push({ start: i, end: k + 1, name: ind[1], indirect: true, op: undefined, dflt: '', raw: text.slice(i, k + 1) }); i = k; continue; }
      const indOp = /^!([A-Za-z_][A-Za-z0-9_]*)[:#%/^,=+?[-]/.exec(inside);
      if (indOp) { out.push({ start: i, end: k + 1, name: indOp[1], indirectOp: true, op: undefined, dflt: '', raw: text.slice(i, k + 1) }); i = k; continue; }
      const el = /^([A-Za-z_][A-Za-z0-9_]*)\[/.exec(inside);
      if (el) { out.push({ start: i, end: k + 1, name: el[1], element: true, op: undefined, dflt: '', raw: text.slice(i, k + 1) }); i = k; }
      continue;
    }
    const m = /^(?:[A-Za-z_][A-Za-z0-9_]*|[0-9@*])/.exec(text.slice(i + 1));
    if (m) { out.push({ start: i, end: i + 1 + m[0].length, name: m[0], op: undefined, dflt: '', raw: '$' + m[0] }); i += m[0].length; }
  }
  return out;
}

// ARGUMENT SPLICES: how a body's text references each name, other than as a segment's own command word
// (`$S a` names S as a command, the head readings' (resolveHead / fillHead, 2026-10-12): pasting it too
// would walk the same commands twice). Every occurrence in the raw text counts, classed by where the inner
// shell meets the pasted value: 'word' — a word (an argument, a redirect target, a `case` / `for` subject;
// pass 6, F2.1: those were taken for command words); 'dataU' — only in an unquoted heredoc's data;
// 'dataQ' — only in a quoted heredoc's data or a comment (pass 5a). An escaped `$` (expBare false) is never
// a command word. `raw` (heredoc mode) counts live references with escape parity; `text` is tokenized.
function refKinds(text, raw) {
  const heads = new Map();
  const words = new Map();
  const dataU = new Map();
  const dataQ = new Map();
  const bump = (m, n) => m.set(n, (m.get(n) || 0) + 1);
  let seg = -1;
  let head = true;
  let target = false;
  for (const t of tokenize(text).tokens) {
    if (t.kind === 'heredoc') { for (const r of scanRefs(String(t.text), false)) bump(t.quoted ? dataQ : dataU, r.name); continue; }
    if (t.kind === 'op') { target = true; continue; }
    if (t.kind !== 'word') { head = true; target = false; continue; }
    if (t.seg !== seg) { seg = t.seg; head = true; }
    if (target) { target = false; for (const src of [t.text, ...(t.subs || [])]) for (const r of scanRefs(String(src), false)) bump(words, r.name); continue; }
    const isHead = head && t.quoted === 'none' && t.expBare && !(t.subs || []).length && HEAD_REF_RE.test(t.text);
    if (head && (t.text === 'case' || t.text === 'for' || t.text === 'select')) head = false;
    else if (head && !(ASSIGNMENT_RE.test(t.text) || LEADING_KEYWORDS.has(t.text) || CLAUSE_KEYWORDS.has(t.text))) head = false;
    for (const src of [t.text, ...(t.subs || [])]) for (const r of scanRefs(String(src), false)) bump(isHead ? heads : words, r.name);
  }
  const all = new Map();
  for (const r of scanRefs(raw === undefined ? text : raw, raw !== undefined)) bump(all, r.name);
  const kinds = new Map();
  for (const [n, k] of all) {
    if (words.get(n)) kinds.set(n, 'word');
    else if (k <= (heads.get(n) || 0)) continue;
    else if (dataU.get(n)) kinds.set(n, 'dataU');
    else kinds.set(n, 'dataQ');
  }
  return kinds;
}
// Whether a value pasted where `kind` says changes what the inner shell parses: in a word, anything
// not plain words (F2); in unquoted heredoc data, a newline (ends the data or the line), `$`, a backtick or
// a backslash (the inner shell expands them); in a comment or quoted heredoc data, only a newline (pass 6,
// F2.2: a `a; b` value there stays text).
function kindTriggers(kind, v) {
  v = knownText(v);
  if (kind === 'word') return !plainValue(v);
  if (kind === 'dataU') return /[\n$`\\]/.test(v);
  if (kind === 'dataQ') return v.includes('\n');
  return false;
}

// eval's end-of-options word: `--` as one word, its quotes removed, no expansion in it (`'--'`, `\--`).
function endOfOptions(x) {
  return !!x && x.text === '--' && !(x.subs || []).length && !x.expBare && !x.expDouble && !expUnknown(x);
}

// True when every word reached its shell unexpanded: a real token (not a synthetic body word)
// holding no expanding `$` outside single quotes.
function unexpanded(words) {
  return words.every((x) => x && typeof x.quoted === 'string' && !x.expBare && !x.expDouble && !expUnknown(x));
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
function headTokens(x, text, lit, empty) {
  const bare = !!x.expBare || (!x.expDouble && x.quoted === 'none');
  const parts = bare ? text.split(/\s+/).filter((p) => p !== '') : [text];
  const words = parts.map((t) => (!lit && t.includes('$')
    ? { kind: 'word', text: t, quoted: bare ? 'none' : 'double', [bare ? 'expBare' : 'expDouble']: true, seg: x.seg }
    : { kind: 'word', text: t, quoted: 'single', seg: x.seg, literal: true }))
    // PATHNAME EXPANSION: bash globs an unquoted value's words (`G=/usr/bin/g[i]t; $G …`).
    .map((wd) => (bare && GLOB_PATTERN_RE.test(wd.text) ? { ...wd, globBare: true } : wd));
  // A quoted empty fragment bash keeps as an empty command word (emptyForm): at the left of a value that is empty or
  // starts with a blank, at the right of a value that is empty or all blank. A blank-led value on the right is not one:
  // the blank is leading IFS and the empty pair sits after the last field, so `$G""` runs the value's command.
  if (empty && ((empty === 'lead' && /^(?:$|[ \t\n])/.test(text)) || (empty === 'tail' && /^[ \t\n]*$/.test(text)))) {
    return [{ kind: 'word', text: '', quoted: 'single', seg: x.seg, literal: true, noRun: true }].concat(words);
  }
  return words;
}

// LITERAL IFS (2026-11-11): the fields bash cuts a word into under a literal IFS `ifs` (ifsSplitPieces), the word given
// as pieces of literal text and of text an unquoted expansion produced; only a character an expansion produced breaks a
// field (bash never splits literal text). IFS whitespace (an `ifs` character bash's isspace() accepts: space, tab,
// newline, vertical tab, form feed, carriage return; review 3) at either end is dropped and a run
// of it is one break; every other IFS character is a break of its own, absorbing the IFS whitespace beside it, so `a::b`
// is three fields (`a`, ``, `b`), a leading one leaves an empty first field and a trailing one none. An empty `ifs` splits
// nothing. Characters are code points, never UTF-16 units (codex pre-steer pass 1): a UTF-8 locale's bash splits on a
// non-ASCII IFS character as one break. A single-byte locale splits on each of its bytes, and which locale runs is not
// known here, so a non-ASCII IFS is read both ways (ifsSplitters: `{ bytes: <value> }`, split over the UTF-8 bytes and
// each field decoded). Checked against bash through the shell oracle, whose bash splits bytes (evidence dir of the
// literal-IFS head brief, `ifs-fields.*`); the code-point reading has no oracle there and is read as well, never instead.
/*
presteer-evidence: reports/2026-11-11-presteer-git-guard-literal-ifs-head-evidence/presteer-release-1.json
*/
const IFS_WS = ' \t\n\v\f\r';
// `pieces`: [text, expanded] in order; only a character an expansion produced is a break (`'x:'$V` keeps `x:`).
function ifsSplitPieces(pieces, ifsText) {
  if (typeof ifsText === 'object') {
    const b = (x) => Buffer.from(x, 'utf8').toString('latin1');
    return ifsSplitPieces(pieces.map(([x, e]) => [b(x), e]), b(ifsText.bytes)).map((x) => Buffer.from(x, 'latin1').toString('utf8'));
  }
  const ifs = [...ifsText];
  const t = pieces.flatMap(([x, e]) => [...x].map((c) => ({ c, br: e && ifs.includes(c) })));
  const ws = (k) => t[k].br && IFS_WS.includes(t[k].c);
  const nws = (k) => t[k].br && !IFS_WS.includes(t[k].c);
  const out = [];
  let i = 0;
  while (i < t.length && ws(i)) i++;
  let cur = '';
  let open = false;
  while (i < t.length) {
    if (nws(i)) {
      out.push(cur);
      cur = '';
      open = false;
      for (i++; i < t.length && ws(i); i++);
      continue;
    }
    if (ws(i)) {
      let j = i;
      while (j < t.length && ws(j)) j++;
      if (j < t.length && nws(j)) { i = j; continue; }
      out.push(cur);
      cur = '';
      open = false;
      i = j;
      continue;
    }
    cur += t[i].c;
    open = true;
    i++;
  }
  if (open) out.push(cur);
  return out;
}
function ifsSplitWord(pre, val, suf, ifs) { return ifsSplitPieces([[pre, false], [val, true], [suf, false]], ifs); }
// A `$NAME` head's value under a literal IFS (LITERAL IFS), as headTokens builds it: an unquoted head's fields, the
// suffix joined as bash joins it; a quoted head is one word whatever IFS holds (headTokens). A field left empty is a
// word of its own, and an empty command word runs nothing (`noRun`, as emptyForm's).
function ifsHeadTokens(x, value, sfx, lit, ifs) {
  const bare = !!x.expBare || (!x.expDouble && x.quoted === 'none');
  if (!bare || ifs === undefined) return headTokens(x, value + sfx, lit, null);
  return ifsSplitWord('', value, sfx, ifs).map((t, k) => (!lit && t.includes('$')
    ? { kind: 'word', text: t, quoted: 'none', expBare: true, seg: x.seg }
    : { kind: 'word', text: t, quoted: 'single', seg: x.seg, literal: true, ...(k === 0 && t === '' ? { noRun: true } : {}) }));
}

// A word whose ONE `quoted` value (its first quote style) misdescribes an expanding part — the
// tokenizer's K5 flags: `expBare`, a `$` from an unquoted fragment; `expDouble`, from a
// double-quoted one. `'-'$F` (single-first, bare `$F`) and `""$X` (double-first, bare `$X`) are
// mixed; a purely single-quoted `'$A'` is not. Fail-closed: it only ever makes a word unknown.
// Whether a written value in word x can begin a field the command sees, or follow a `:` (a
// refspec's destination): the word starts with the reference, or an expansion in it is unquoted
// (word splitting can start a new field anywhere: `prefix$F` with F='ok --hard'), or a `:$`.
// `"prefix$F"` and `--repo="$R"` cannot.
// A single-first word (`''"$F"`) counts too: its live expansion can lead it. (`'$F'"$G"`, a literal
// `$F` before a live `$G`, reads the same — a residual of brief 2026-11-05-extractor-false-refusals-quoting-positions-could-clear.)
function writtenLeads(x) {
  return !!x.expBare || x.text.startsWith('$') || x.text.includes(':$');
}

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

// fileReadOnly's answers for one top-level extraction (null outside one).
let fileReadMemo = null;

function extractCommands(str, opts) {
  const top = fileReadMemo === null;
  if (top) {
    fileReadMemo = new Map();
    meter = { walks: 0, chars: 0, base: String(str).length, out: false, countOnly: !!(opts && opts.countOnly), braceOff: false, sideWalks: SIDE_WALKS, sideChars: SIDE_REREAD, sideOut: false };
    meter.braceOff = braceOffIn(String(str));
  }
  try {
    const r = extractOnce(str, opts);
    if (top) r.steps = { walks: meter.walks, reread: Math.max(0, meter.chars - meter.base) };
    if (top && (meter.out || meter.sideOut)) {
      r.markers.add('opaque');
      r.opaque.push({ via: [], text: String(str), reason: STEP_BUDGET });
      r.budget = true;
    }
    return r;
  } finally {
    if (top) { fileReadMemo = null; meter = null; }
  }
}


function extractOnce(str, opts) {
  const s = String(str);
  let ex = new Extractor(opts || {});
  const hooksPathText = /hookspath/i.test(s);
  ex.hooksPathText = hooksPathText;
  const rematch = s.includes('=~');
  ex.rematch = rematch;
  ex.walk(s, [], 0, false);
  // RUNTIME WRITES are flow-blind (ruling F4): a write later in the string — a loop's back edge,
  // `for …; do git reset $F; read F; done` — reaches an earlier reference too, and a name it makes
  // written makes written every name assigned from it (`G=$F` before `read F`). After each walk the
  // written set is closed over the walk's assignment flows in memory; while a written name is
  // referenced somewhere in the string, walk again with that closed set seeded, until a walk adds
  // nothing (typically one re-walk, whatever a chain's length). Past the cap every name is written.
  // Both steps are linear: the closure follows reverse flow edges from a work queue (a name is
  // queued once), and the string is scanned once for the names it references.
  const close = (e) => {
    if (e.poisonAll) return;
    const readers = new Map();
    const indirect = [];
    for (const [t, src] of e.flows) {
      for (const n of src) {
        if (n === '*') { indirect.push(t); continue; }
        if (!readers.has(n)) readers.set(n, []);
        readers.get(n).push(t);
      }
    }
    const queue = [...e.poison];
    const add = (t) => { if (!e.poison.has(t)) { e.poison.add(t); queue.push(t); } };
    // A name assigned from an implicit write (`G=$_`, or `G=${!N}` with N naming `_`) is written too.
    for (const t of IMPLICIT_WRITES) if (e.implicit(t)) for (const r of readers.get(t) || []) add(r);
    for (const [k, rs] of readers) {
      if (k[0] !== '!') continue;
      const sums = [nameSummary(e.vars.get(k.slice(1))), nameSummary(e.chainVars.get(k.slice(1))), e.laterVars && nameSummary(e.laterVars.get(k.slice(1)))];
      if (sums.some((x) => x && IMPLICIT_WRITES.some((t) => e.implicit(t) && x.names.has(t)))) for (const r of rs) add(r);
    }
    // `${!N}` reads a name known only at run time: written once anything is.
    if (e.poison.size) for (const t of indirect) add(t);
    while (queue.length) for (const t of readers.get(queue.pop()) || []) add(t);
  };
  const refNames = new Set();
  for (const m of s.matchAll(REF_SCAN_RE)) refNames.add(m[1]);
  // A written name is READ by a reference to it, and also by references that never spell it: a
  // written IFS splits every unquoted expansion, and an indirect `${!N}` may name anything written.
  const indirectRef = INDIRECT_RE.test(s);
  const refd = (e) => e.poisonAll || e.sourced ||
    (e.poison.size > 0 && (indirectRef || e.indirectSeen)) ||
    // An indirect reference: one walk more with the whole table, for an N assigned after it.
    ((indirectRef || e.indirectSeen) && !e.laterVars) || (e.poison.has('IFS') && (refNames.size > 0 || e.refs.size > 0)) ||
    // `=~` seen only in a walked body (`eval '[[ … =~ … ]]'`) after a BASH_REMATCH reference: once more.
    (e.rematch && !rematch && !e.rematchSeeded && (refNames.has('BASH_REMATCH') || e.refs.has('BASH_REMATCH') || indirectRef || e.indirectSeen)) ||
    [...e.poison].some((n) => refNames.has(n) || e.refs.has(n));
  const size = (e) => e.poison.size + (e.poisonAll ? 1 : 0) + (e.sourced ? 1 : 0);
  close(ex);
  const walkLeft = {};
  for (const k of WALK_BUDGETS) walkLeft[k] = 2 * new Extractor({})[k] - Math.max(0, new Extractor({})[k] - ex[k]);
  // A pass the step budget stops short is dropped: the last whole pass holds more than it does.
  for (let pass = 0; !spent() && refd(ex); pass++) {
    const seeded = new Extractor(opts || {});
    seeded.hooksPathText = hooksPathText;
    seeded.hasCR = ex.hasCR;
    seeded.rematch = ex.rematch;
    // bash's heredoc chain's values too (chainVars): rolled out of the table, still N's values.
    seeded.laterVars = ex.chainVars.size ? new Map([...ex.vars, ...[...ex.chainVars].map(([k, v]) => [k, (ex.vars.get(k) || []).concat(v)])]) : ex.vars;
    seeded.rematchSeeded = ex.rematch;
    seeded.poison = new Set(ex.poison);
    seeded.poisonAll = ex.poisonAll || pass >= WRITE_PASSES;
    seeded.sourced = ex.sourced;
    // The walk's own budgets hold per walk, and the extraction's walks together may spend twice them (pass
    // 12b: each re-walk started them afresh, so a pasted value that writes a name walked the readings up to
    // WRITE_PASSES + 1 times; pass 13a: carrying one budget across walks charged one reading once per walk).
    // The record budgets count what the consumers judge, the last walk's output only, so they start afresh.
    for (const k of WALK_BUDGETS) seeded[k] = Math.max(0, Math.min(seeded[k], walkLeft[k]));
    const given = WALK_BUDGETS.map((k) => seeded[k]);
    seeded.walk(s, [], 0, false);
    if (spent()) break;
    WALK_BUDGETS.forEach((k, i) => { walkLeft[k] -= Math.max(0, given[i] - seeded[k]); });
    close(seeded);
    const grew = size(seeded) > size(ex);
    ex = seeded;
    if (!grew || pass >= WRITE_PASSES) break;
  }
  // DIRECTORY JOINS ride the walk as records of no words (so every rollback drops them with the records
  // around them) and leave here as `joins`: `at` counts the commands before each.
  // STDIN PRODUCERS: where the walk ran `enable` (in any spelling it resolves, anywhere in the string, before or
  // after: `en{a..a}ble -n printf`, codex review 23), a producer read as bash's builtin may be the external
  // program: each such one is unknown. A builtin disabled through a name built at run time is not seen (stated).
  const runsEnable = (c) => {
    const w = (c.words || []).find((x) => !ASSIGNMENT_RE.test(x) && x !== 'command' && x !== 'builtin' && x !== '-p' && x !== '--');
    return w !== undefined && baseName(w) === 'enable';
  };
  if (ex.builtinScopes && ex.commands.some(runsEnable)) {
    for (const scope of ex.builtinScopes) {
      ex.markers.add('opaque');
      ex.opaque.push({ via: [], text: 'enable', reason: 'too many readings' });
      ex.overflow.push(scope);
    }
  }
  const commands = [];
  const joins = [];
  const pos = [];
  for (const c of ex.commands) {
    pos.push(commands.length);
    if (c.join !== undefined) joins.push({ at: commands.length, scope: c.scope, from: c.join });
    else commands.push(c);
  }
  pos.push(commands.length);
  // A writeInfo redirect's `at` counted the join records too: re-count it over the commands that leave
  // (close review round 2 of brief 5: past two joins a redirect replayed after a later cd).
  const redirects = joins.length
    ? ex.redirects.map((r) => (Number.isInteger(r.at) && r.at < pos.length ? { ...r, at: pos[r.at] } : r))
    : ex.redirects;
  // CDPATH (brief 5): every value this string gives CDPATH, split into entries as bash splits it (null: known
  // only at run time — a value holding an expansion or a substitution, or a write the table does not model).
  // Flow-blind, like the table. `--scoped` (the git guard) and `--json` (the scope guard) carry it.
  let cdpath = null;
  const cdv = (ex.vars.get('CDPATH') || []).concat(ex.chainVars.get('CDPATH') || []);
  if (cdv.length || ex.poisoned('CDPATH')) {
    cdpath = [];
    for (const v of cdv) {
      if (v.subs.length || (!v.lit && /[$`]/.test(v.text))) cdpath.push(null);
      else cdpath.push(...v.text.split(':'));
    }
    if (ex.poisoned('CDPATH') || ex.poisonAll) cdpath.push(null);
  }
  const r = { commands, joins, cdpath, opaque: ex.opaque, markers: ex.markers, redirects, overflow: ex.overflow };
  if (ex.opts.readTargets) r.reads = ex.reads;
  if (ex.opts.wrapperForms) r.wrapped = ex.wrapped;
  return r;
}

// The `--scoped` stream: per command `<argc>\0<scope>[+][@i,j…[,#<b64>]]\0<word>\0…`. `+` marks
// an alternative form of the previous command; `@i,j…` lists its `unknown` word indices
// (2026-10-09); `,#<b64>` (2026-10-10) is standard base64 of JSON.stringify(c.revParse), only
// inside an `@` list (a descriptor word always held a substitution, so it is always unknown);
// `,%<b64>` (2026-10-20), just before it, is base64 of JSON.stringify(c.hints) (PATH HINTS).
const NO_COMMAND = '\x1fno-command';
function encodeScoped(commands, overflow = [], budget = false, joins = [], cdpath = null) {
  // ARGUMENT SPLICES: a body that made too many readings (operator F5) leads the stream as a record of
  // no words whose scope field ends in `!`; the git guard refuses it. STEP BUDGET: the same record ending
  // `!!`, which an older reader still refuses.
  let out = budget ? '0\x000!!\0' : '';
  out += overflow.map((sc) => `0\0${sc}!\0`).join('');
  // CDPATH: one record whose scope field is `^cdpath`, its words the entries (`\x1f` = known only at run time).
  if (cdpath) out += `${cdpath.length}\0^cdpath\0${cdpath.map((e) => `${e === null ? '\x1f' : e}\0`).join('')}`;
  let j = 0;
  const joinsAt = (k) => { while (j < joins.length && joins[j].at <= k) { out += `0\0${joins[j].scope}<${joins[j].from.join(',')}\0`; j++; } };
  for (let k = 0; k < commands.length; k++) {
    joinsAt(k);
    const c = commands[k];
    out += `${c.words.length}\0`;
    let field = `${c.scope || '0'}${c.alt ? '+' : ''}`;
    if (c.unknown && c.unknown.length) {
      field += `@${c.unknown.join(',')}`;
      if (c.written && c.written.length) field += c.written.map((i) => `,~${i}`).join('');
      // PATHNAME EXPANSION: `,g<i>` — unknown only because bash may glob it (the goodnight scope guard's own reading).
      if (c.globs && c.globs.length) field += c.globs.map((i) => `,g${i}`).join('');
      if (c.hints && c.hints.length) field += `,%${Buffer.from(JSON.stringify(c.hints), 'utf8').toString('base64')}`;
      if (c.revParse && c.revParse.length) field += `,#${Buffer.from(JSON.stringify(c.revParse), 'utf8').toString('base64')}`;
    }
    out += `${field}\0`;
    // A command bash cannot run (headTokens' empty word): the git guard reads past leading empty words, so word 0 stays
    // non-empty here, the record in place for the indexes above.
    out += (c.noRun ? [NO_COMMAND].concat(c.words.slice(1)) : c.words).map((x) => `${x}\0`).join('');
  }
  joinsAt(Infinity);
  return out;
}

// The CLI's two machine streams (2026-11-24), exported so scripts/extractor-candidate-verify.sh selects its replays by the
// exact bytes each hook reads: `cliScoped` is `--scoped` (the git guard, the goodnight scope guard), `cliJson` is `--json`
// (the scope guard, gh-issue-write). The CLI below calls them, so the battery and the hooks cannot read different streams.
const SCOPED_OPTIONS = Object.freeze({ fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true, pathHints: true, provenance: true, flowJoins: true });
function cliScoped(input) {
  const r = extractCommands(input, { ...SCOPED_OPTIONS });
  return encodeScoped(r.commands, r.overflow, r.budget, r.joins, r.cdpath);
}
// `unescaped` (2026-10-14): a record of bash's heredoc chain, a second reading (gh-issue-write); since
// 2026-11-07 also one of a producer's output reading (STDIN PRODUCERS);
// `split` (brief 2): a record of env -S's GNU split, a second reading of the shell reading's text;
// `pasted` (brief 2): a record of a reading with outer-shell values pasted in.
// `cdpath` (2026-11-06): the CDPATH table, read by the scope guard's cd model.
const jsonPick = ({ words, via, scope, alt, unresolvedAt, subst, unknown, unescaped, split, pasted }) => ({ words, via, scope, alt, unresolvedAt, subst, unknown, unescaped, split, pasted });
function cliJson(input) {
  const { commands, opaque, joins, cdpath } = extractCommands(input);
  return JSON.stringify({ commands: commands.map(jsonPick), opaque, joins, cdpath });
}

module.exports = { braceSeq, braceSeqWords, BRACE_BIG, extractCommands, stripPrefixes, encodeScoped, HINT_OFF_RE, wordWitness, witnessed, SCOPED_OPTIONS, cliScoped, cliJson };

// CLI: the command on stdin → for each extracted command, `<argc>\0<word>\0…`; with
// `--scoped`, `<argc>\0<scope>[+][@<i>[,<j>…][,#<b64>]]\0<word>\0…` (encodeScoped: `+` = an
// alternative form of the previous command; `@i,j` = the command's `unknown` word indices,
// 2026-10-09; `,#<b64>` = base64 of the JSON `revParse` descriptors, 2026-10-10, only inside an
// `@` list). `--scoped` extracts with SCOPED_OPTIONS, { fillTopLevel, homeKnown, revParse, judgeHead, pathHints,
// provenance, flowJoins } (EXTRACTOR OPTIONS), and writes `cliScoped`; `--json` writes `cliJson`.
// Everything rides the scope field so the field count never changes: a guard older than this CLI
// sees one odd scope id and still matches every `,i,` exactly (the payload follows a comma, and
// base64 holds no `,`, `@` or `#`; its `+` sits after the `@`, which every guard cuts off before
// reading the alternative marker), and a newer guard reading an older CLI sees no `@` / `#`. Consumed by dhx/dhx-git-destructive-guard.sh with --scoped (NUL-delimited so a word
// may hold spaces or newlines; JSON + base64 keep any `-C <path>` byte-transparent). With `--json`, one JSON object `{ commands: [{ words, via, scope, alt?,
// unresolvedAt?, subst?, unknown?, unescaped?, split?, pasted? }], opaque, joins, cdpath }` (`unescaped`: a record of bash's
// heredoc chain or of a producer's output reading, STDIN PRODUCERS; `split`: one of env -S's GNU split; `pasted`: one of a reading with outer-shell values pasted in —
// each a second reading of text another record reads) — consumed by dhx/dhx-bash-scope-guard.py and
// pre-tool-use-gh-issue-write.sh. Exit 0 on success; any throw exits 3 so the caller can fall back.
if (require.main === module) {
  let input = '';
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', (c) => { input += c; });
  process.stdin.on('end', () => {
    try {
      const scoped = process.argv.includes('--scoped');
      if (scoped) {
        process.stdout.write(cliScoped(input));
        return;
      }
      if (process.argv.includes('--json')) {
        process.stdout.write(cliJson(input));
        return;
      }
      const { commands } = extractCommands(input);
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
