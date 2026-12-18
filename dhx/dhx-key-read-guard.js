#!/usr/bin/env node
// dhx-key-read-guard.js — PreToolUse (Read | Grep | Bash): block reads of SSH private keys,
// AWS credentials and configured secret files (file-mounted Compose secrets) into the
// conversation, and container-runtime commands that hand a secret file to a container under a
// name no read guard sees.
// Patterns: HP-003, HP-009, HP-037, HP-060, HP-061, HP-076, HP-082, HP-083, HP-088
//
// DENY RE-EVALUATION (dhx, 2026-10-07 — hooks docs/decisions.md row of that date). Every Bash
// payload is first handed to dhx/lib/deny-rules.js, which re-matches each command the call
// will EXECUTE (dhx/lib/shell-commands.js: bash -c / sh -c / eval / env -S / xargs / find -exec
// bodies unwrapped, PATH= and wrappers stripped) against the LIVE `Bash(...)` deny list with
// Claude Code's own rule shapes. CC's matcher never unwraps those bodies, so under
// bypassPermissions they used to execute. It fails closed — on unreadable settings, an opaque
// body, or its own error — only for commands that carry such a wrapper. Hosted here so it adds
// no node process per Bash call. Probe: tests/probes/probe-deny-rule-reeval.js.
//
// WHY: CC 2.1.273 removed the `denyRulesUnjudged` circuit (hooks docs/decisions.md
// 2026-09-15): a Bash path built at runtime — `grep … "$(ls -d ~/.s?h)/config"` — now passes
// the Read() deny rules silently under bypass mode, while static paths and `cd` chains are
// still denied. This guard is the operator-chosen partial cover (2026-09-15 brief: vendor
// GSD's parser; protect id_<algo> + every IdentityFile target; deny rules narrowed to keys).
//
// PROVENANCE — VENDORED, DETACHED. The Bash operand parser (tokenize, substitutions,
// heredocs, eval / bash -c / xargs / source handling, Grep glob analysis) is copied from
// GSD's hooks/gsd-secret-read-guard.js (gsd-hook-version 1.22.0, sha256 667651de3c85d8f7…),
// with lib/hook-exit.js and lib/filename-classification.js inlined; its tokenizer and
// dollar-quoting readers live in dhx/lib/shell-tokenize.js. A command holding dollar-quoting
// (`$'…'`, `$"…"`, `$${`, `$$(`, a quote with `((` / `$[`) is scanned under bash's, zsh's and
// dash's reading and then the plain one, and denied on any (GSD #5255), within work budgets
// set once per command. /gsd:update does NOT
// touch this file: a GSD parser fix must be hand-synced here — rebuild with
// `python3 scripts/vendor-dhx-key-read-guard.py` (it asserts the source sha). GSD's own guard keeps running beside
// this one for .env / .secrets, and alone enforces GSD's gsd-debugger launch rule (#5214) and its
// project exemption list (#4432), neither carried here. Changed from GSD: the name predicate (key names,
// IdentityFile targets, .aws/credentials, whole .ssh / .aws directories) and fragment
// matching inside operands; exemptions for key USE (the -i / IdentityFile= value of
// ssh / scp / sftp / ssh-copy-id; ssh-add and ssh-keygen entirely), for grep-family
// PATTERN operands, and for cd / pushd / popd; a prefilter (id_ / .ssh / .aws) so unrelated
// commands are never parsed; a plain exit-2 deny (HP-009) instead of GSD's terminateNow.
// The Kimi normalizer below is carried unchanged; GSD's parity test does not bind this copy.
//
// CONTAINER RUNTIMES (dhx addition, 2026-09-29 — hooks docs/decisions.md row of that date).
// docker / docker.exe / docker-compose / podman / podman-compose / nerdctl open a file for the
// agent and the container can print it back RENAMED (`-v <dotenv>:/s … cat /s`), which no
// text guard sees; GSD 1.15.0+ (#4639) also exempts the `--env-file` value, which this build cuts. In a
// runtime segment EVERY operand is scanned (compose takes --env-file before its subcommand):
// the --env-file and --secret src=/source= values and the HOST side of -v / --volume /
// --mount source=|src= are denied when they name a dotenv-class file (the GSD predicate,
// copied as isDotenvBasename) or a key-class path; a directory mount is denied when its host
// is broad — `/`, home or an ancestor of it, the session cwd or an ancestor, a git repo root,
// a Windows drive / Users dir, or unknowable (`$(pwd)`, a bare `$VAR`). Named subdirectories
// pass. `compose config` is denied unless --quiet / --no-interpolate / a listing flag, because
// it renders env_file VALUES into its output. A throw in the scan denies (FAILS CLOSED below).
//
// CONFIGURED SECRET FILES (dhx addition, 2026-10-08 — hooks docs/decisions.md row of that
// date). File-mounted Compose secrets (relater docker/secrets/*) carry names neither GSD's
// dotenv class nor the key class knows. config/key-read-guard.json lists `secret_dirs` and
// `secret_files` — an inventory, not a naming convention (a `secrets/` convention false-denies
// `git add src/secrets/x`; `*_api_key` names ~40 non-secret files on this machine). Each call
// reads those dirs' NAMES (never contents) and protects: every such basename anywhere,
// case-sensitively (so env-var names like OPENAI_API_KEY never match); any path resolving into
// a listed dir or onto a listed file; and `/run/secrets[/…]`, the in-container mount point. A
// container exec body (`docker exec web sh -lc 'ls /run/secrets'`) is re-scanned as the
// command it is, so in-container ls / stat pass and cat denies; a -v / --volume / --mount
// value is checked on its HOST side only, so a fixture mounted AT /run/secrets passes. Also
// fixed for every class: `file -f <x>` and `grep|rg -f <x>` read <x>; a `-m` / `--message`
// value of git commit / tag / merge / stash / notes is prose, never a read; git check-ignore /
// ls-files pathspecs are names.
//
// FAILS CLOSED (dhx, 2026-10-13 — hooks docs/decisions.md § dhx-key-read-guard fails closed).
// A hook-internal error DENIES (exit 2, "Key read guard: internal error"), unlike the GSD
// original: the crash policy, a throw in the container scan, a shell reading that errors (GSD
// logs `reading-failed` and allows), and stdin still open after 3 s (vendor transform K7). GSD's
// own limits deny as GSD does: a scan past its work budget or the parser's stack is
// `command-too-complex`, a `$'…'` that never closes or does not decode `ansi-c-unterminated` /
// `ansi-c-undecodable`. The manifest entry carries onFailure: "block" and launches through
// dhx-node-run.sh, so a timeout or a node that cannot start denies too (HP-088).
//
// FILLED VALUES (dhx, 2026-11-24 — hooks docs/decisions.md row of that date; vendor transform K13).
// Bash expands a parameter before the command runs, so the operand text the scan reads is not
// always the file opened: `cat ${x:-<secret>}`, `cat ${x:+<secret>}`, `x=<secret>; cat $x`,
// `cat < $x`. When the scan above finds nothing, dhx/lib/shell-commands.js extracts the command
// with every reference it can compute filled in (fillTopLevel; altValues reads `${x+w}` /
// `${x:+w}`; srcWords keeps each filled command's words as written; readTargets lists each filled
// input-redirect target). Each filled command is rebuilt as quoted words (a word bash may
// pathname-expand keeps its pattern characters bare, K25) and scanned with this guard's own rules,
// and it denies only when the as-written rebuild does not: the deny is the value's, never a wrapper
// or keyword the extractor strips and this parser does not. A filled one-word input-redirect value
// is checked like a written pattern word (K25). A reference with no computable
// value is not denied; an extraction past its work budget adds nothing (the scan above ran).
// Residuals: a name the string assigns twice offers both values (the table is order-blind),
// and inside one command already deniable as written the value's deny is not reported.
//
// PATTERN WORDS AND THE DIRECTORY SET (dhx, 2026-11-24 — hooks docs/decisions.md row of that date;
// vendor transform K17). The prefilter needed a protected word literally, so a wildcard or bracket
// inside one (`cat openai_api_ke?`) or a bare `*` after `cd <secret dir>` was never parsed. The Bash
// gate now also passes a command holding a pattern word one of whose components selects a protected
// name, a secret dir's basename, `.ssh` or `.aws`, and every command run inside a protected dir (or,
// when it holds a pattern character, in an ancestor of a secret dir), at the payload cwd or, since K32, after a cd /
// pushd / wrapper directory option in its text. A word bash expands (the
// tokenizer's K15 `globBare`) that holds no protected word reaches the tests too: the DIRECTORY tests
// first — the word resolved against every directory the command may be in (the payload cwd plus each
// literal `cd` / `pushd` target, in order, never removed), a pattern matched component by component
// against the secret dirs, their entries and the secret files, or a key glob under `.ssh` / `.aws` —
// then the NAME test anywhere: a pattern selecting a protected name is refused from any cwd, as a
// literal one is (`cat openai_api_ke?`, `cat *.toml` beside `meili_config.toml`). `cd -` steps to each value an
// `OLDPWD=` word in the call assigns (K35), else adds nothing (the set already holds every directory the command stood
// in); a target held in a variable or a substitution
// steps to a value K24 can show, else to each secret dir its literal tail can end (K26) and stays in the set as an
// unknown head a later relative word is tail-matched from (K28); a cd inside a subshell is kept for the rest of the command (a false
// deny, never a miss); a relative cd target also steps through each entry of a `CDPATH=` word in the call (K35).
//
// WORDS NO PROGRAM OPENS (dhx, 2026-11-25 — hooks docs/decisions.md row of that date; vendor transform
// K18). The operand loop read every word of a segment it did not list as non-reading as a file, so a
// `case` subject and pattern, a loop's list word and a grep name filter's value were judged as reads, and
// under the name test anywhere every such pattern that could match a protected name refused
// (`case "$X" in *[!a-z0-9._-]*)`, `for f in m*; do echo "$f"; done`, `grep -rn x --include=*.toml* src`).
// A `case WORD in` head is skipped. A `for` / `select NAME in` header's name and `in` are skipped, and
// its list words keep every test unless each word at this command level holding the variable's name is
// a plain operand of a test (`test`, `[`, `[[`) or of a command printing names (echo, printf without -v,
// ls, stat, basename, dirname, realpath, touch, rm, chmod, chown, mkdir) at the top level with no pipe
// and every output redirect to /dev/null; any `${!`, eval, source, declare-family or set keeps them.
// A grep-family `--include=` / `--exclude=` / `--exclude-dir=` with its value attached is skipped where
// GNU grep, GNU grep under POSIXLY_CORRECT and ugrep all read it as that option; where only the POSIX
// reading takes it as a positional it is a file named by the whole word, judged by the directory tests
// (a value holding `/` gets the ordinary check). A separate value word, an abbreviated option name and a
// word holding an expansion stay checked. Residual: a shell function the command did not define (one
// inherited from the environment) that reads the loop variable by name is not seen.
//
// QUOTE REMOVAL AT THE GATE (dhx, 2026-11-25 — hooks docs/decisions.md row of that date; vendor transform K19).
// bash removes quotes before it opens a file, so an empty or partial quote inside a protected word hid it from
// the raw-text gate and from nothing else: `cat ~/.a""ws/cre""dentials`, `cat ~/.a''ws/credentials` and
// `cat ~/.s""sh/i""d_ed25519` read the file with exit 0 while the analyzer, which reads dequoted words, refuses
// each. A command holding a quoting character is now also gated with every `'`, `"` and `\`, each `$` opening a
// quote and each backslash-newline removed: a superset of the raw-text gate, so it only admits more calls.
// A command substitution splitting the word (`.a$()ws`) is read at the gate since K22, a brace group building it
// since K21.
//
// A WRAPPER'S DIRECTORY OPTION (dhx, 2026-11-25 — hooks docs/decisions.md row of that date; vendor transform
// K20). `env -C D CMD` and `sudo -D D CMD` run CMD in D, but the wrapper walk consumed the option's value and
// dropped it, so `env -C docker/secrets cat *` read every secret with exit 0 where `cd docker/secrets && cat *`
// is refused. The directory option of a wrapper in the WRAPPERS table (`env -C` / `--chdir`, `sudo -D` /
// `--chdir`, separate or attached, in a short cluster or as an unambiguous long prefix) now steps the
// directory set as a `cd` to that value would, for the wrapped command's segment only: the set is put back
// before the next segment, since the wrapper moves no shell (`env -C docker/secrets true; cat *` stays
// allowed). A redirect in that segment is opened by the shell, so it is judged before the step. run0 and
// systemd-run are not looked through, so their directory value is already judged as a read operand.
// Residual: a value holding an expansion takes no step, as a `cd` to one does (the same filed prompt).
//
// BRACE EXPANSION (dhx, 2026-11-25 — hooks docs/decisions.md row of that date; vendor transform K21). bash
// brace-expands a word before tilde expansion and before it opens anything, so a group can build a protected name
// the text never spells: `cat ~/.a{w,}s/credentials`, `cat ~/.s{s,}h/i{d,}_ed25519` and `cat open{a,}i_api_key` read
// the file with exit 0, past the gate and the analyzer both. The scan now replaces each word holding an unquoted
// `{` (the tokenizer's K11 `braceBare`) by the words bash makes of it, before a segment is read: groups with an
// unquoted comma, sequences (`{8..9}`, `{a..z}`), nesting, bash's `{}` skip and its `${…}` level; a quoted or
// escaped character (the K12 `frags` record) is never syntax. So every rule sees bash's argv: a command name built by
// a group (`{cat,~/.ssh/id_rsa}`) and an operand moved out of a pattern position (`grep {x,~/.ssh/id_rsa}`) included.
// Not expanded, as in bash: leading assignments, a `case` head, a `[[ … ]]` test, a redirect target (two words
// there are an ambiguous redirect) and a here-string; dash's reading expands nothing. The gate also tests every
// alternative of each brace chunk of the raw and the dequoted text. Past MAX_BRACE_WORDS words a word that could
// spell a protected word (it holds a pattern character, or every letter of one is in its text or a sequence)
// is `command-too-complex`, and any other stays as written (`printf 'x%.0s' {1..262144}`).
//
// A COMMAND SUBSTITUTION AT THE GATE (dhx, 2026-11-25 — hooks docs/decisions.md row of that date; vendor transform
// K22). bash replaces a substitution by its output, so one that outputs nothing joins the text around it:
// `cat ~/.a$()ws/credentials`, `cat ~/.a``ws/credentials` (an empty backtick pair) and
// `cat ~/.a$(true)ws/credentials` read the file with exit 0 while the analyzer, which drops a substitution from
// the word it reads, refuses each. A command holding `$(` or a backtick is now also gated with every `$( … )`
// and backtick span removed, then the K19 quoting characters, after the raw and the dequoted text. A `$( … )`
// ends where the tokenizer's findParenClose ends it (a quoted `)` or a `case` pattern inside does not end it), a
// backtick span at the next unescaped backtick. A superset again, so it only admits more calls; a span too deep
// or too long for the tokenizer admits the call, and the analyzer judges it. Not read at the gate (stated): a
// substitution printing part of the name (`.a$(echo w)s`), as the analyzer cannot read it either.
//
// THE AWS CREDENTIALS FILE THROUGH A PATTERN (dhx, 2026-11-25 — hooks docs/decisions.md row of that date; vendor
// transform K23). The key class held `.aws/credentials` only as literal text: `cat ~/.a?s/credentials`,
// `cat ~/.aws/cred*`, `cat ~/.aws/*`, `cd ~/.aws && cat *`, `env -C ~/.aws cat *` and
// `cat "$(ls -d ~/.a?s)"/credentials` read the file with exit 0, while `.ssh`'s keys were refused in the same
// shapes. Now a glob directly under `.aws` that selects `credentials` counts as a key glob counts under `.ssh`;
// a pattern path whose directory component selects `.aws` is judged as the literal path; a literal
// `credentials` word resolving into `.aws` from the payload cwd or a cd target is refused; and a word whose
// directory component a command substitution builds (it can print `.aws`) is read as `.aws/credentials` when its
// last component is or selects `credentials` (the gate admits a command holding a substitution and that name).
// A pattern matches a leading `.` only explicitly, as bash's does with dotglob off (`*/credentials` selects no
// `.aws`); a command naming dotglob or GLOBIGNORE drops that rule. `~/.aws/config`, `~/.aws/cli/*` and
// `~/.aws/{config,cli}` stay allowed. The same pattern test covers `.ssh` (2026-11-25, its own commit): a directory
// component selecting `.ssh` over a bare `*` (`cat ~/.s?h/*`), and a last component selecting `.ssh` or `.aws` as
// the whole directory (`grep -r x ~/.s?h`), as the literal names are; a component selecting every dot-name of its
// length (`.*`, `.[!.]*`) is not taken alone. Not read (stated): a directory held in a variable that neither K24
// nor K26 can place, and a substitution printing part of a component (`.a$(echo w)s`).
//
// A DIRECTORY TARGET HELD IN A VARIABLE (dhx, 2026-11-25 — hooks docs/decisions.md row of that date; vendor
// transform K24). The directory set stepped only for a literal target, so `d=docker/secrets; cd $d && cat *`,
// `env -C $d cat *`, `sudo -D "$d" cat *`, `cd "$PWD/docker/secrets" && cat *`, `cd ~user/…/docker/secrets &&
// cat *` and `cd "$(echo docker/secrets)" && cat *` read every secret in the dir with exit 0. A cd / pushd or
// wrapper directory target holding an expansion now steps to each value it can be shown to hold: every cd / pushd
// target the shared extractor fills in the call (the FILLED VALUES extraction, wrapper directories included, taken
// together: a false deny, never a miss); `$PWD` / `${PWD}` and `$OLDPWD` read as each directory in the set, and
// `$HOME` as the home directory, followed by a literal rest; the operands of a substitution whose command is a
// name producer (echo, printf, ls, find, realpath, readlink, basename, dirname, as producedKeyName reads them) or
// `pwd`, written into the word where bash splices its output. Tilde words resolve as bash's do: `~+` and `~-` as
// each directory in the set, `~name` as that user's home from /etc/passwd (an unknown name stays literal). A value no
// rule shows (an unassigned variable, `$(git rev-parse --show-toplevel)`, `$(cat f)`) is read by its literal tail
// (K26). Not read (stated): an `$OLDPWD` inherited from before the call is unknown; a user only NSS knows stays literal.
//
// A PATTERN HELD IN A VARIABLE (dhx, 2026-11-25 — hooks docs/decisions.md row of that date; vendor transform K25).
// bash does no pathname expansion on an assignment and does on an unquoted reference, but the FILLED VALUES pass
// rebuilt each filled word single-quoted, so `p=openai_api_ke?; cat $p`, `d=~/.s?h; cat $d/*`,
// `d=~/.a?s/cred*; cat $d` and `p=openai_api_ke?; cat < $p` read the file with exit 0 while the same words
// written literally are refused. A filled word the shared extractor marks as globbed (its `globs`) is now rebuilt
// with `*`, `?`, `[`, `]` and a leading `~` bare, so every pattern rule judges it as it judges a written pattern. A
// quoted reference (`cat "$p"`) stays the literal name bash opens. A filled input-redirect target is judged as a
// pattern whatever its quoting (operator ruling 2026-11-25): `cat < "$p"` holding a literal `?` that selects a
// protected name is a false deny. A word mixing quoting with a filled pattern (`cat "./"$p`) is read since K31
// (below).
//
// AN UNKNOWN DIRECTORY BEFORE A LITERAL TAIL, AND A VARIABLE HOLDING A SUBSTITUTION (dhx, 2026-11-25 — hooks
// docs/decisions.md row of that date; vendor transform K26). K24 stepped only to a value it could show, so
// `cd "$(git rev-parse --show-toplevel)/docker/secrets" && cat *`, `cd "$REPO/docker/secrets" && cat *` (REPO not
// assigned in the command) and `d="$(echo docker/secrets)"; cd "$d" && cat *` read every secret in the dir with
// exit 0. Two operator rulings (2026-11-25). TAIL MATCH: a cd / pushd or wrapper directory target whose head no rule
// shows — a substitution whose output is unknown, a variable the extractor does not fill — steps to every secret dir
// and ~/.ssh / ~/.aws whose path ENDS with the whole literal components after its last expansion, the head (and a
// component it only begins) read as any leading components; `.` is dropped, `..` takes back the component before
// it, and an unquoted pattern tail matches as a pattern. A target with no whole component after its head takes no
// step. THE GUARD READS THE ASSIGNMENT: a target whose head is `$NAME` / `${NAME}`, NAME assigned in a text this
// call scans from a word holding a substitution (`d=$(echo …)`, `export d="$(…)/x"`, backticks), is read as that
// word followed by the target's rest, as K24 reads a substitution written in the target (a known producer's
// operands; an unknown one by its tail). Assignments are taken together and order-blind, as the filled targets are.
// A target the extractor fills, or whose head such an assignment shows, takes no tail step. A relative word after
// such a target (no tail, or a tail naming a parent of a secret dir) is read from its unknown head since K28. Not
// read (stated): a head reference after the first component (`cd "$PWD/$d"`) is read by its tail only.
//
// A CONFIGURED SECRET PATH A SUBSTITUTION PRINTS (dhx, 2026-11-25 — hooks docs/decisions.md row of that date; vendor
// transform K27). A read operand built by a name-producing substitution (producedKeyName) was read only when the key-
// class text was in the substitution, and its producer's operands as literal text, so `cat $(echo
// docker/secrets/openai_api_key)`, `cat "$(realpath …)"`, `cat $(ls docker/secret?/openai_api_ke?)` and
// `d=$(echo docker/secrets/openai_api_key); cat "$d"` read a configured secret with exit 0. Two operator rulings
// (2026-11-25). A substitution the call's own gate admits (bashPrefilter on its text: key and secret words, the
// pattern and cwd halves, the dequoted text) is read, and when the substitution's output is the whole operand a
// producer operand bash pathname-expands is judged as a pattern, as the operand loop judges a written one (beside a
// literal rest, `"$(ls -d ~/.a?s)"/config`, the operand is still judged as literal text). A read operand whose head is `$NAME` / `${NAME}`, NAME assigned
// from a substitution in a text this call scans (K26's assignment reader), is read as that assignment's word followed
// by the operand's rest, for both classes; an input-redirect target built either way is read as such an operand is.
// A producer's quoted pattern (`cat $(echo 'docker/secret?/o*y')`) and a find -name / -path pattern are read since
// K30 (below).
//
// A SECRET A PRODUCER'S QUOTED PATTERN SELECTS (dhx, 2026-11-26 — hooks docs/decisions.md row of that date; vendor
// transform K30). K27 judged a producer's operand as a pattern only where bash expands it in the substitution (a bare
// pattern), so two ways a quoted pattern chooses what is read passed with exit 0: `cat $(find docker -name 'openai*')`,
// `cat $(find . -path '*secret?/o*')`, `grep -r . $(find docker -name 'secret?')` (find prints the paths its tests
// select) and `cat $(echo 'docker/secret?/o*y')` (bash pathname-expands an unquoted substitution's output). A find
// substitution whose output is the whole operand is now read by find's own grammar (findSelectsSecret): each -name /
// -iname, -path / -ipath / -wholename / -iwholename and -regex / -iregex value is judged against what find could print:
// K17's name test anywhere over every protected name, then every secret dir, its entries, every secret file, ~/.ssh
// and ~/.aws at or under a start point, as the path find prints for it. Where the substitution is unquoted and its
// output the whole operand, every other producer's operands are judged as patterns whatever their own quoting, and so
// is a `$NAME` operand held in an assignment from one (K27's reader) when the reference is unquoted. The gate admits a
// call holding a find -path / -wholename / -regex test (its `*` crosses `/`, so no component of it need select a
// name). The tests of a clause (the expression split at -o) are taken together, a negated one passing what it does
// not match. The same find tests choose what a pipe into xargs (`find docker -name 'openai*' | xargs cat`) and
// find's own -exec / -execdir / -ok / -okdir given `{}` read. Not read (stated): a pruning find test is judged as a
// selecting one, and a negated group as its tests (a false deny, never a miss); a start point reaches no further
// than its literal judgement (`cat $(find docker -type f)`, no test, stays allowed).
//
// A FILLED PATTERN IN A MIXED-QUOTING WORD (dhx, 2026-11-26 — hooks docs/decisions.md row of that date; vendor
// transform K31). K25 rebuilt as a pattern only the words the extractor lists in `globs`, and a word mixing quoting
// with an unquoted reference to a pattern is not there (which of its pattern characters bash matches literally is
// not in the record), so `p=openai_api_ke?; cat "./"$p` read the file with exit 0 while `cat $p` was refused. The
// extractor now lists such a word in `globsMixed` (an unquoted reference, read from the word's quoting record where a
// second reader agrees with it, filled a value holding `*`, `?` or `[`), and it is rebuilt with every pattern
// character bare, as a `globs` word is (a cd target holding one is K28's unknown head). A wholly quoted word (`cat "./$p"`, a double-quoted
// sed or python program over a loop variable) is not in it and stays the literal text bash passes. Not read (stated):
// which pattern characters the quoted part holds, so one there that selects a protected name is a false deny; a
// value holding whitespace stays one word (bash splits it); a single-quote-first word (`cat './'$p`) the extractor
// does not fill.
//
// A FILLED PATTERN BESIDE A REFERENCE LEFT AS WRITTEN (dhx, 2026-11-27 — hooks docs/decisions.md row of that date;
// vendor transform K36). K25 and K31 rebuild as a pattern only a word whose references the extractor all fills, so a
// filled pattern beside one it leaves as written (`$PWD`, `$HOME`, `$OLDPWD`, an unassigned `$UNK`) was rebuilt
// single-quoted: `p=openai_api_ke?; cat $PWD/$p` and `cat "$PWD/"$p` read the file with exit 0, standing in the
// secret dir too, while `cat "$PWD/"openai_api_ke?` was refused. The extractor now lists such a word in `globsHead`,
// with where each reference left as written sits in it, and the rebuild keeps each one a reference (bare where its
// `$` was unquoted, double-quoted where it was quoted) beside the filled rest with every pattern character bare: the
// word is judged as the same text written out, the reference an unknown head as the scan reads a written one. A
// wholly quoted word (`cat "$PWD/$p"`) is not listed and stays the literal name bash opens. Not read (stated): as for
// K31, which pattern characters a quoted part holds (one there selecting a protected name is a false deny) and a value
// holding whitespace (one word).
//
// A FILLED PATTERN BESIDE A SUBSTITUTION (dhx, 2026-11-27 — hooks docs/decisions.md row of that date; vendor transform
// K38). The extractor splices a substitution out of a word as empty text, so K36 did not list a filled pattern beside
// one and the rebuild single-quoted it: `p=openai_api_ke?; cat $(pwd)/$p`, `cat "$(pwd)/"$p`, `` cat `pwd`/$p `` and
// `cat $(echo x)/$p` read the file with exit 0 while `cat $(pwd)/openai_api_ke?` was refused. The extractor now lists
// such a word in `globsHead` with a zero-width entry per substitution (its place in the filled text, whether it was
// double-quoted, the text it runs), and the rebuild puts each back as `$(…)` (double-quoted where it was) beside the
// filled rest: the word is judged as the same text written out, the substitution an unknown head. A wholly quoted word
// (`cat "$(pwd)/$p"`) is not listed and stays the literal name bash opens. Not read (stated): a word whose substitution
// sits inside a `${…}` / `$((…))` or that holds a process substitution is not listed; a backquoted substitution is put
// back as `$(…)` with its text unchanged.
//
// A REFERENCE FUSED BEFORE A PATTERN (dhx, 2026-11-27 — hooks docs/decisions.md row of that date; vendor transform
// K39). The name test read a last component holding an unknown reference beside a pattern as literal text with a `$` in
// it, and the gate's pattern half did the same, so `cat ${UNK}openai_api_ke?` and `cat "${UNK}"openai_api_ke?` from
// any directory, and the filled `p=openai_api_ke?; cat $UNK$p` (K36 judges it as the written form), read the file with
// exit 0: bash with the reference unset, or set to a prefix of the name, opens it. A pattern word whose last component
// holds a parameter reference (`$NAME`, `${…}` with any operator, `$1`, a special parameter) is now judged a second
// time with each reference in that component read as `*`, the text before the component unchanged:
// `${UNK}openai_api_ke?` is judged as `*openai_api_ke?`, `${UNK}*_key` as `*_key` (a run of stars is one star:
// review round 2, a long run backtracked past the hook timeout). A read operand's quoting record (K12) decides what is
// a reference: a single-quoted or escaped `$` is text, and a name ends where a quoted part starts or ends, as bash ends
// it (`"$UNK"openai_api_ke?`, `$UNK'openai_api_ke'?`; review round 1 F2). The gate reads the raw text once more with
// each reference outside single quotes read as `*` (a name ending at a quote or a backslash), then its quoting removed,
// so an operator holding `/` or `,` (`${UNK##*/}`) is read whole (F1). A reference to a name the call assigns
// (`NAME=`, `NAME+=`, a `for` / `select` variable) is left as written: its value is the FILLED VALUES pass's to show
// (K25 / K31 / K36 rebuild the word with it), and read as `*` it refused 38 calls of the 60-day corpus, loop variables
// and `P=` values (`for p in …; do cat tests/$p.*`). A plain A plain `$PWD` and `$HOME` are left as written too: each
// holds an absolute path the shell always sets (K24 reads them), never any text, and read as `*` `cat $PWD*` standing
// in a secret dir was refused as `cat *` is; under an operator (`${PWD##*/}`) either can be any text and is read as
// `*`. An unterminated `${` runs to the end of the text (F5: a rescan from every `$` was quadratic). A wholly quoted
// word (`cat "${UNK}openai_api_ke?"`) is no pattern and stays the literal name bash opens. A component that is then a
// bare `*` / `?` run, a lone reference before a bare run (`cat $UNK*` standing in a secret dir, `cat
// docker/secrets/$UNK*`, `cat ~/.ssh/${UNK}*`), is judged as that run in each directory the set knows, as a written
// `cat *` is (operator pick 2026-11-27, option B; it moved none of the 326 corpus calls holding such a word); from an
// unknown head a lone bare run still names no directory (K28 / K35), so `cd "$(git rev-parse --show-toplevel)" && cat
// $UNK*` stays allowed. Not read (stated): a name the call assigns, by the textual match, whose value the extractor
// cannot show (`p=$(cat f)`, read only as K27 reads it); a reference after literal text in the component whose value
// holds `/` (`docker${UNK}*`) is read within the component; a word judged with no quoting record (an input-redirect
// target, a producer's operand) is read as if nothing in it were quoted. K40 (below) widens this reading past pattern
// words.
//
// A REFERENCE OR SUBSTITUTION FUSED INTO A NAME OR A DIRECTORY COMPONENT (dhx, 2026-11-27 — hooks docs/decisions.md
// row of that date; vendor transform K40). K39 read a reference as `*` only in a pattern word's last component, so
// `cat ${UNK}openai_api_key`, `cat ${UNK}penai_api_key`, `cat ${UNK}_rsa` (a literal word), `cat $(echo open)ai_api_ke?`,
// `cat $(cat f)ai_api_key` (the tokenizer splices a substitution out as empty text) and `cat docker/${UNK}secrets/*`
// (a reference inside a directory component) read the protected file with exit 0 while bash, with the reference
// unset or holding a prefix, opens it. Now: every word of a Bash call takes K39's second judgement, a word that is no
// pattern with each reference beside literal text in a component read as `*` (a lone `$f` stays one name) and its
// quoted `*` / `?` / `[` kept literal (`"${UNK}openai_api_ke?"` is `*openai_api_ke[?]`); a read operand's or an
// input-redirect target's substitution (its `subPos`) is read as `*` beside other text in its component (one that is
// the whole component stays as K27 / K28 read it), an arithmetic one, and `$$` / `$#` / `$?` / `${#NAME}`, as a
// number (`[-0-9]*`); a reference or substitution beside literal text in a DIRECTORY component is read as `*` too, so
// the directory tests run (a component that is then a bare run stays as written: K28 / K35). A component ends at `/`
// or where namesKey splits fragments. The gate reads the raw text a third time with every substitution read as `*`.
// Price, measured over the 60-day corpus: operands no program opens are read only as K39 reads them: a segment GSD
// heads with a reserved word or a leading assignment (`then echo "…$(…)s"`, `TAG=r$$ timeout …`) up to its real command,
// all of it when that command opens nothing (NON_READING_COMMANDS) or declares (`local` …), and past it the command's
// own skipped and name-only operands; a word that is no pattern and holds whitespace (prose, an inline program, a
// message) takes no K40 reading. Two K39 review-outs of the class are repaired: a `NAME=` counts as an assignment only
// where bash reads one (`echo UNK=1` assigns nothing), and a brace word's made words keep which quoted parts were
// double-quoted (`{x,}"$UNK"openai_api_ke?`). Not read (stated): `cat $f` / `cat $(cat f)` standing in a secret dir
// (one unknown name); a word holding whitespace (`cat "my ${UNK}openai_api_key"`); an unknown program's output operand
// fused with an expansion is checked as a read (`curl -o x/$(…)-y`, a false deny the corpus shows).
//
// A KEY NAMED WITHOUT ITS DIRECTORY, AND A GREP GLOB SELECTING ONE (dhx, 2026-12-18 — hooks docs/decisions.md row of that
// date; vendor transform K45). The Read arm now reads the payload cwd before its path test, as Grep and Bash do. A word
// whose last component is a configured identity's name is resolved against every directory in the set and refused when it
// lands under a `.ssh` directory (`cat redacted-key-2` in `~/.ssh`, `cd ~/.ssh && cat redacted-key-2`), and
// `~/.aws/./credentials` and `~/.ssh/.` are refused as `~/.aws/credentials` and `~/.ssh` are; so is a name a substitution
// prints there (`cd ~/.ssh && cat "$(realpath work_key)"`). A Grep glob is refused when it would select a key: a last
// component spelling a key's `id_<algorithm>` name anywhere; `credentials` (or a wildcard) directly under a written `.aws`; or, under
// a search root that holds a home's `.ssh` / `.aws`, any pattern matching one of its key files as ripgrep matches it (no
// `/`: the basename; a `/`: the path from the cwd). The last test asks what the glob SELECTS there, because a configured
// identity's name can hold an ordinary word: `*test*` selects one from the home directory and none from a repo.
// Not read (stated): a search of a parent of `.ssh` with no glob, a negated one (`!*.md`) or wildcards alone (`*`,
// `**/*`), the parent residual K33 states; an identity named outside any `.ssh` directory by its name alone; the glob of
// an `rg -g` / `grep --include` in a Bash call, which takes the operand tests; a glob bracket that matches a `/`
// (`.s?h[!x]id_rsa`). A false deny, stated: the directory set never drops a directory, so after a cd into `.ssh` a word
// equal to an identity's name is a key wherever it stands. Name no key file after an ordinary word or a host alias.
//
// A WORD LED BY A PLAIN $HOME READ AS ~ (dhx, 2026-11-28 — hooks docs/decisions.md row of that date; vendor transform
// K44). The guard resolved a leading `~` (expandHome) but ran its directory tests only on a fragment holding no `$`, and
// K39 / K40 keep a plain `$HOME` as written (FUSED_SHOWN), so no reading turned it into the home directory: `cat
// $HOME/.a?s/credentials`, `cat "$HOME"/.s?h/*`, `cat $HOME/.ssh*/*` and `cat ${HOME}/<secret dir>/*` read with exit 0
// while the same words led by `~` were refused, and a literal word (`cat $HOME/<secret dir>/<any name>`) took no
// directory test either. Now namesKey also judges a word once more with each plain `$HOME` / `${HOME}` that leads
// it, or follows a `=` or `:` (where the fragment tests start a path, as they start one for `~`), before a `/`, read
// as `~`: bash expands it to the home directory exactly as it expands `~` there. Every reading `~`
// takes then applies (namesKey on the new text, its quoting record carried over, the `~` unquoted). A `$` the record
// marks single-quoted or escaped is text and stays. Not in a Read / Grep tool path, where `$` is text. A HOME the call
// assigns does not stop it: as K34's `cd ~` steps to each HOME value and keeps the home directory, the assigned values'
// readings stand beside this one (a false deny only).
// Not read (stated): `$PWD` / `$(pwd)` / `~+` (the 2026-11-26 current-directory prompt); a `$HOME` under an operator
// (`${HOME%/}`) or after other text in its component, which K39 / K40 read as `*`.
//
// A PROTECTED DOT-DIRECTORY SELECTED BY A PATTERN OR A REFERENCE BEFORE ITS NAME (dhx, 2026-11-28 — hooks
// docs/decisions.md row of that date; vendor transform K43). A word whose text holds `.ssh`, `.aws` or `id_` took the
// literal fragment tests alone (namesKeyAsWritten), so a pattern component written as the full name plus a pattern
// character (`cat ~/.ssh*/*`, `cat ~/.aws*/credentials`, `grep -r x ~/.ssh*`: bash expands `~/.ssh*` to `~/.ssh`) read
// every key with exit 0 while `cat ~/.ss*h/*` was refused. Now a word bash pathname-expands takes the pattern tests too
// (patternNamesProtected) when the literal ones pass it, as a word holding none of those texts does: the directory
// tests match each component against the protected name (`~/.sshrc*` selects no `.ssh` and stays allowed; `~/.ssh*/config`
// selects no key). And K39 / K40 read a reference or substitution beside literal text as `*`, which never selects a
// leading dot (`${U}.aws` as `*.aws`), so `cat ~/${U}.aws/credentials` and `tar czf o ~/${U}.ssh` read with exit 0,
// though bash opens `~/.aws/credentials` with U empty. Now a word K39 / K40 read so is judged once more with each
// reference that leads a component (nothing but quote characters before it) whose text then starts with `.` read as
// the empty text, every other one as K40 reads it: the only text `*` there misses is the empty one (a substitution
// that prints nothing, `~/$(:).aws`, K22 already reads so).
// Not read (stated): a pattern word led by a plain `$PWD` (the 2026-11-26 current-directory prompt; a plain `$HOME`:
// K44).
//
// AN ASSIGNED REFERENCE IN A PATTERN WORD HOLDING QUOTING (dhx, 2026-11-28 — hooks docs/decisions.md row of that
// date; vendor transform K41). K39 and K40 keep a reference to a name the call assigns as written, so the FILLED VALUES
// pass shows its value (K25 / K31 / K36 rebuild the word with it); that pass rebuilds a pattern word only where the
// shared extractor lists it (`globs`, `globsMixed`, `globsHead`), and it lists none holding quoting beside an unquoted
// fill of plain text (`X=k; cat openai_api_[j$X"l"]ey`, `X=ke; cat "openai_api_"$X?`) and fills none mixing single
// quotes with a reference (`X=k; cat openai_api_[j$X'l']ey`): read as written they selected nothing and bash read the
// secret with exit 0. Now, in a word bash pathname-expands that holds a quoted or escaped part, every reference is read
// as `*` (assigned or not), so the component selects what any value there selects. And a reference (or substitution)
// inside a bracket expression was read as `*`, which the bracket holds as one more member (`vau[k$X]t.txt` as
// `vau[k*]t.txt`): no reading selected the protected name and the gate admitted nothing, so a configured secret file
// was read with exit 0, the reference assigned or not, quoted or not; and a value that opens a bracket a written `]`
// closes (`X='openai_api_[jkl'; cat $X]"e"y`) was read as text beside a literal `]`. Now the gate, K39's and K40's
// readings read as `*` a written bracket holding a reference or substitution, and a reference standing before an
// unquoted `]` with no unquoted `[` between, each through the component's last unquoted `]` (a superset of the bracket
// bash makes, wherever the value closes it); a written bracket holding one with no `]` after it, to the component's
// end; and a written bracket holding none, after a reference that stood where no bracket was open, as `?` (the value
// may hold the `[` its `]` closes: `X='vau[l'; cat $X[m]"t".txt` reads `vault.txt`; close review round 1, operator
// tranche 2026-11-28). Price: a false deny where the value cannot complete a protected name (`X=z; cat
// openai_api_[j$X"l"]ey` beside openai_api_key). Not read (stated): a value holding `/` is read within the component
// (as K40).
//
// AN UNKNOWN HEAD IN THE DIRECTORY SET (dhx, 2026-11-25 — hooks docs/decisions.md row of that date; vendor transform
// K28). K26 stepped an unknown cd target only to the secret dirs its literal tail ENDS, so with no tail, or a tail
// naming a parent of a secret dir, a later relative word was judged from the payload cwd only: `cd "$(git rev-parse
// --show-toplevel)" && cat docker/secrets/*`, `… && cd docker/secrets && cat *` and `cd "$(git rev-parse
// --show-toplevel)/docker" && cat secrets/*` read every secret in the dir with exit 0 from a subdirectory of the repo.
// Operator ruling (2026-11-25, the unknown-cwd marker): such a target also leaves an UNKNOWN HEAD in the set, holding
// its literal tail (possibly none). A later relative cd from it joins the set as a head holding the combined tail (the
// head's components, then the target's; `.` dropped, `..` taking back one) and steps to every secret dir and ~/.ssh /
// ~/.aws that combined tail ends, as K26 steps a target. A later relative read word is read from each place the head
// can stand: each proper ancestor of a secret dir, a secret file, ~/.ssh or ~/.aws down which the combined tail runs,
// the word then judged there by the directory tests as any word is. A component of a word bash does not pathname-expand
// is kept literal. On that path at least one component must be more than a bare `*` / `?` run, or (K35) two or more
// components on it: from an unknown head a lone bare run names no directory, as the name test anywhere leaves it (in a
// directory the set knows the directory tests read one, and since K39 a lone unknown reference before one, `cat
// $UNK*`), so `cd "$(git rev-parse --show-toplevel)" && cat *` stays allowed (stated, not read: `… && grep -r x *`
// after a head with no tail), while `… && cat */*/*` is read. The set never drops a head, so an absolute cd after one
// keeps it (a false deny, never a miss).
//
// THE GATE READS CD TARGETS (dhx, 2026-11-26 — hooks docs/decisions.md row of that date; vendor transform K32). The
// gate's cwd half tested the payload cwd only, and its pattern half skips a bare `*` / `?` run, so a command that cds
// to an ancestor of a secret dir and reads through bare patterns only (`cd .. && cat */*/*`, `pushd .. && head */*/*`
// from a subdirectory of the repo) never reached the analyzer, which refuses it: every secret in the dir was read with
// exit 0. Operator ruling (2026-11-26, read literal cd targets): the cwd half also tests each directory a cd / pushd /
// wrapper directory option (`env -C`, `sudo -D`) in the text steps to, in text order from the payload cwd (relative
// targets resolved against every directory before them, none dropped), as it tests the payload cwd: inside a secret
// dir, /run/secrets, .ssh or .aws always, an ancestor of a secret dir with a pattern character. A target holding an
// expansion is K28's unknown head holding its literal tail: with no tail it may stand anywhere, so a command holding a
// pattern character goes to the analyzer; with a tail, it is tested at each place that tail can run along a secret
// dir's path. Text-level, as the other halves (a keyword inside a quoted body is read too). A lone bare run after a
// head with no tail is not read in the analyzer (K28's stated residual, narrowed by K35), now from any payload cwd.
//
// A RECURSIVE READ OF `.` (dhx, 2026-11-26 — hooks docs/decisions.md row of that date; vendor transform K33). A word
// made only of `.` / `..` components holds no protected word, so no name test read it, and grep -r / rg given no file
// operand read `.` with no word at all: `grep -r x .`, `grep -r THROW` and `rg THROW` standing in a secret dir, or
// after `cd docker/secrets`, printed every secret with exit 0 while `grep -r x docker/secrets` was refused. Such a
// word, and that implicit `.`, is now resolved against every directory in the set (the payload cwd, each cd / pushd /
// wrapper directory, each unknown head's literal tail) and judged as a written directory is: inside a secret dir or
// /run/secrets it reads the dir, and the whole `.ssh` / `.aws` directory reads every key in it (`grep -r BEGIN .` in
// ~/.ssh, the key-class arm). Any reading command's operand takes the test, as a written dir's does (`tar cf - .`);
// GNU grep and the bundled ugrep read `.` with -r / -R / -d recurse and no file operand whatever stdin is, rg unless
// its stdin is a pipe or a redirect (`--files` reads no file), a loop or `if` body's command read behind its reserved
// words (`do grep -r x`); the Grep tool's root is read against the payload cwd, an omitted path as `.` (the Grep
// arm). A `.` that is a program's argument rather than a path
// (`jq .`, `cut -d .`) is refused there too: a false deny, only inside a secret dir. The parent residual stands
// (`grep -r x .` from the dir holding the secret dir, `rg THROW` from the repo), as does K28's head with no tail.
//
// CD FORMS THE GATE AND THE ANALYZER MISSED (dhx, 2026-11-27 — hooks docs/decisions.md row of that date; vendor
// transform K34). `cd 2>/dev/null .. && cat */*/*`, `sudo -D .. >/dev/null cat */*/*`, `/usr/bin/env -C .. cat */*/*`,
// `builtin cd .. && cat */*/*`, `cd${IFS}.. && cat */*/*`, `HOME=.. ; cd && cat */*/*` and `cd ../doc?er && cat */*`
// from a subdirectory of the repo read every secret with exit 0. At the gate a redirection (an fd or `{name}`, its
// operator and target word) is skipped where the word reader used to end the word and read the fd number as the
// target; a cd / pushd / env / sudo keyword is matched after a path; the text is also read with each `$IFS` reference as
// a blank (as well as written: a quoted one is part of its word); and in a
// text assigning HOME (`HOME=`, `HOME+=`, `${HOME:=…}`) a cd with no target or to a `~` head is also an unknown head.
// In the analyzer `builtin` is a wrapper; an unquoted `$IFS` reference splits its word where it stands; a cd with no
// target or to a `~` head also steps to each value a `HOME=` word in the call assigns (taken together and
// order-blind, as K26 takes assignments; a value nothing shows is K28's unknown head); and a pattern target also
// stays in the set as an unknown head holding the pattern path, so a later read or relative cd is read from wherever
// it can stand. Not read (stated): HOME set any other way (`read HOME`, `printf -v HOME`, `HOME+=`, a loop variable).
//
// THE CD RESIDUALS THE OPERATOR REVERSED (dhx, 2026-11-27 — hooks docs/decisions.md row of that date; vendor transform
// K35; operator picks of 2026-11-27 on K34's relayed forks). `OLDPWD=.. cd - && cat */*/*`, `CDPATH=.. cd docker && cat
// */*`, `cd "$(git rev-parse --show-toplevel)" && cat */*/*` and `echo .. | xargs -I{} sh -c 'cd {} && cat */*/*'` read
// every secret with exit 0. Now `cd -` steps to each value an `OLDPWD=` word in the call assigns (an inherited OLDPWD
// stays unknown, K24); a relative cd target not led by `/`, `.` or `..` also steps through each entry of a `CDPATH=` word
// in the call (an empty entry is `.`); a word of two or more bare-run components is read from an unknown head with no
// tail, while a lone bare run (`cat *`, `grep -r x *`) still names no directory there; and in a shell body xargs runs
// with `-I R` / `-IR` / `--replace[=R]`, R is read as an unset reference, so `cd R` leaves an unknown head (with the
// literal tail after it). At the gate each of these is an unknown head: `cd -` under an OLDPWD assignment with no tail,
// a relative target under a CDPATH assignment holding the target, a target holding a replace string with what follows
// it. A `HOME=` value that is a substitution alone is read too. Not read (stated): OLDPWD or CDPATH set by `read` or
// any form K37 does not name; `**` under globstar, a lone bare run (`shopt -s globstar; … && cat **`); `xargs -i` (the
// vendored option table takes its next word as a value); a replace string single-quoted inside the body where it is a
// cd target (`sh -c "cd '{}'"`).
//
// FURTHER CD SPELLINGS (dhx, 2026-11-27 — hooks docs/decisions.md row of that date; vendor transform K37; the K34 / K35
// review-out). `cd${IFS:0:1}.. && cat */*/*`, `a=$IFS; cd$a.. && cat */*/*`, `cd {fd}>/dev/null .. && cat */*/*`,
// `OLDPWD=..; cd "$OLDPWD" && cat */*/*`, `OLDPWD=..; cd ~- && cat */*/*`, `echo .. | xargs -0I{} sh -c 'cd {} && cat
// */*/*'`, `OLDPWD=; OLDPWD+=..; cd - && cat */*/*`, `printf -v CDPATH %s ..; cd docker && cat */*` and `echo .. | xargs
// -I{} sh -c 'cat {}/*/*/*'` read every secret with exit 0. Now every parameter expansion of IFS (an operator form
// too: `${IFS:0:1}`, `${IFS%??}`) and of a variable the text assigns from one (`a=$IFS`, chains followed, at most 16
// names) splits an unquoted word in the analyzer and is read as a blank at the gate, beside the written text as K34
// reads `$IFS`; a `{name}` word written against a redirection is its fd variable, dropped as the gate skips it; a cd to
// `$OLDPWD`, `${OLDPWD}` or `~-` (with a literal rest) also steps to each value an OLDPWD assignment in the call gives,
// as `cd -` does; `OLDPWD+=` / `CDPATH+=` give the appended value, the inherited value then it (an unknown head) and each
// `=` value then it, and `printf -v OLDPWD|CDPATH` gives its format when that holds no `%`, its operands under a lone
// `%s`, else a value nothing shows (the gate reads `printf -v` as it reads `=`); xargs's replace option is found inside a
// short-option cluster (`-0I{}`, `-0I {}`, whose sub-command is then the word after the value); and a body word the
// replace string heads (`cat {}/*/*/*`, `"{}"/…`) is read under a head nothing shows (the body read again after a cd
// to it; at the gate an unknown head holding the rest). A `{name}` word set apart from its redirection by a blank stays
// a word, as bash reads it. Not read (stated; review round 1 F2-F4): an IFS operator form holding a lone or quoted brace
// (`${IFS#{}`, `${IFS#"}"}`); IFS reached by indirection, a nameref or an array element (`${!x}`, `declare -n r=IFS`,
// `a[0]=$IFS`); a variable whose value holds IFS characters after another part (`a=$u$IFS`, `a="x$IFS"`,
// `a=${u:-$IFS}`) or gets them any other way (`a=' '`, `a=$(printf ' ')`, `read`); OLDPWD or CDPATH set as an array or
// an element (`CDPATH=(..)`, `OLDPWD[0]=..`), by `${OLDPWD:=..}`, `mapfile`, `read` or a nameref; HOME's appends (K34's
// decline); a read operand an xargs body reaches other than through a word the replace string heads (`cat ./{}/…`,
// `sh -c 'cat "$1"/…' _ {}`, `f={}; cat $f/…`), and a substitution or variable heading one outside an xargs body
// (`x=$(echo ..); cat $x/*/*/*`).
//
// RESIDUALS (stated, accepted): every rule here matches command TEXT, not the files a
// command opens — a symlink, a copy made earlier, or a fully encoded path
// (`$(printf '\x2essh')`) defeats it, exactly as it defeats Claude Code's own parser. A
// custom IdentityFile name is protected only on a path that also shows `.ssh` (the
// prefilter), and the prefilter reads raw text, so a `$'…'` that encodes every letter of
// `id_` / `.ssh` / `.aws` is not scanned. Dollar-quoting: GSD's stated #5255 gaps hold here
// (a `$'…'` inside `${…}` text, a name joined to an expansion, some arithmetic; GSD #5945 /
// #6132). Containers: a
// named subdirectory holding a dotenv, compose.yaml `env_file:` / `volumes:`, image-defined
// commands, `docker inspect` / `exec … env`, and a flag-shaped word in a container's own
// argv (denied — scan-everything's price) are not distinguished by text; a -e / --env value
// is never checked (it is a string, not a read). Secret files: a
// recursive read of a PARENT of a listed dir (`grep -r x docker/`) passes, as it does for
// .ssh; a secret dir no one listed is covered by nothing until dhx-key-coverage-audit.sh
// names it at session start; a throwaway fixture that reuses a protected basename denies.
// Config: config/key-read-guard.json (DHX_KEY_GUARD_CONFIG=<path> overrides; probes use it).
// Probe: tests/probes/probe-dhx-key-read-guard.js.

'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');

// Inlined from GSD hooks/lib/hook-exit.js — only what this guard uses. Deny = exit 2
// with the reason on stderr (HP-009: exit 2 blocks and CC hands stderr to the model);
// allow = silent exit 0.
const HOOK_ON_CRASH = Object.freeze({ ALLOW: 'allow', DENY: 'deny' });
function allow() { process.exit(0); }
function deny(reason) { process.stderr.write(String(reason) + '\n'); process.exit(2); }
function crash(onCrash) {
  if (onCrash === HOOK_ON_CRASH.DENY) deny('Key read guard: internal error');
  allow();
}

// Inlined from GSD hooks/lib/filename-classification.js. Win32 strips trailing dots and
// spaces per path component, so `id_rsa.` resolves to `id_rsa` — normalize first. lastSegment
// always splits on `\` as well as `/` (GSD's optional `backslashSeparates` is not taken, see
// namesKeyOperand).
function normalizeWindowsBasename(name) {
  if (typeof name !== 'string' || name === '') return '';
  let end = name.length;
  while (end > 0 && (name[end - 1] === '.' || name[end - 1] === ' ')) end--;
  return name.slice(0, end);
}
function lastSegment(tok) {
  const s = tok.replace(/[\\/]+$/, '');
  const i = Math.max(s.lastIndexOf('/'), s.lastIndexOf('\\'));
  return i === -1 ? s : s.slice(i + 1);
}

// Fail CLOSED on a hook-internal error (see header; dhx K7). Declared ONCE so the
// outer catch states its policy explicitly (#3911).
const ON_CRASH = HOOK_ON_CRASH.DENY;

// Commands longer than this are denied rather than scanned (see header).
const MAX_COMMAND_LENGTH = 1024 * 1024;

// Recursion budget for `$( )` / backtick / `<( )` / nested-shell rescans.
const MAX_NESTING_DEPTH = 3;

// Work budget for one Bash command, in characters tokenized, across every
// pass the scan makes over it (#5255): scanBashCommand sets it once, and every
// reading, nested rescan, second look and heredoc pass spends from it. A
// command holding a reading trigger (`$'`, `$"`, `$${`, `$$(`, or a quote with
// `((` or `$[`; readsEachWay) is scanned under four readings and then, when
// they find nothing, four more times by readAsBefore, so its text costs 8 times
// its length; a nested body that holds one (`$( )`, backticks, `<( )`,
// `eval`, `bash -c`, a heredoc or here-string fed to a shell) costs 8 times its
// own length on top, at each level; and a command holding `<<` is scanned
// again under #5513's other heredoc readings (findKeyReadUnderOtherReadings),
// up to three passes, or five when a heredoc tag holds a brace. A heredoc file
// write holding a trigger therefore costs about 24 times its length. The
// separators every tokenize finds are bounded separately (MAX_SCAN_SEPARATORS),
// the debugger-spawn check's included. The most any of 1,384,856 distinct real
// agent commands needed was 3,040,992 (a 126,708-character heredoc write). The
// costliest shape measured is 1 MiB of redirections in one segment (`b<>`
// repeated) after a `$'a'`, which the spawned hook scans to the end in at most
// 2.2 s wall, 2.5 s CPU, at load 42 on 32 cores; at the same load `next`'s own
// costliest, 1 MiB of `a;b&`, took up to 2.6 s wall. That keeps the hook well
// inside the 8 s after which the Kilo and OpenCode adapters allow a command.
// A command that needs more is denied as
// `command-too-complex` rather than scanned on. Characters here, and in
// MAX_COMMAND_LENGTH, are UTF-16 code units (`String.length`).
const MAX_SCAN_CHARACTERS = 8 * MAX_COMMAND_LENGTH;

// Brace-alternative budget for a Grep glob before it is denied as too complex.
const MAX_GLOB_ALTERNATIVES = 64;

// Built-in private-key basenames: id_<algorithm>, optional _sk (FIDO), optional custom
// suffix (`id_ed25519_github`, `id_rsa.old`). Anchored on the algorithm on purpose — a bare
// `id_*` would fire on ordinary code files (`id_generator.py`, `id_map.csv`).
const KEY_BASENAME_RE = /^id_(?:rsa|dsa|ecdsa|ed25519)(?:_sk)?(?:[._-][a-z0-9._-]*)?$/;

// Prefilter: a command or path containing none of these cannot name a protected file, so it
// is never parsed — the per-call cost for ordinary commands stays near zero.
const KEY_PREFILTER_RE = /id_|\.ssh|\.aws/i;

// The Bash fast path also admits the container-runtime words (docker covers docker-compose
// and docker.exe; podman covers podman-compose). KEY_PREFILTER_RE stays the per-token gate.
const BASH_PREFILTER_RE = /id_|\.ssh|\.aws|docker|podman|nerdctl/i;

// Commands that USE a key without printing it: their operands pass for the KEY class. A
// configured secret is never a key being used, so it is still checked (2026-10-09:
// `ssh-keygen -i -f <secret.pem>` prints a PEM secret converted).
const KEY_USE_COMMANDS = new Set(['ssh-add', 'ssh-keygen']);

// Command-prefix wrappers to look through when locating the command word at
// the head of a segment (#5627). Each wrapper runs the words that follow its
// own options, so the table records what resolveCommand must step over:
//   short    letters of short options that take a value (`-n 5`, `-n5`)
//   long     long options that take a SEPARATE value word (`--adjustment 5`);
//            `--opt=value` is one word and needs no entry
//   assigns  leading `VAR=value` words belong to the wrapper (env)
//   operands positional words after the options (timeout's DURATION)
// Taken from sudo(8), doas(1), env(1), nice(1), time(1), timeout(1),
// stdbuf(1), setsid(1) and bash's `command`/`exec`. A wrong entry fails open
// (the option's value becomes the command word), so keep it to the man pages.
const WRAPPERS = new Map([
  ['sudo', { short: 'aCcDghpRrTtUu', long: ['--auth-type', '--close-from', '--login-class', '--chdir', '--group', '--host', '--prompt', '--chroot', '--role', '--command-timeout', '--type', '--other-user', '--user'],
    // No-value long options, so an exact one never prefix-matches a longer
    // valued one (`--login` vs `--login-class`).
    flags: ['--askpass', '--background', '--bell', '--edit', '--help', '--list', '--login', '--non-interactive', '--preserve-env', '--preserve-groups', '--remove-timestamp', '--reset-timestamp', '--set-home', '--shell', '--stdin', '--validate', '--version'] }],
  ['doas', { short: 'aCu' }],
  ['env', { short: 'uCSaP', long: ['--unset', '--chdir', '--split-string', '--argv0'], assigns: true }],
  ['nice', { short: 'n', long: ['--adjustment'] }],
  ['nohup', {}],
  ['command', {}],
  // dhx K34: bash's `builtin` runs the builtin it names (`builtin cd ..` steps the directory set as `cd ..` does).
  ['builtin', {}],
  ['time', { short: 'fo', long: ['--format', '--output'] }],
  ['timeout', { short: 'sk', long: ['--signal', '--kill-after'], operands: 1 }],
  ['stdbuf', { short: 'ioe', long: ['--input', '--output', '--error'] }],
  ['setsid', {}],
  ['exec', { short: 'a' }],
]);

// Commands whose ordinary operands are file NAMES, never file CONTENTS. A
// closed set on purpose: anything not listed is assumed to read.
const NON_READING_COMMANDS = new Set([
  'test', '[', '[[', 'ls', 'stat', 'touch', 'rm', 'chmod', 'chown', 'mkdir',
  'basename', 'dirname', 'realpath', 'file', 'echo', 'printf',
  'cd', 'pushd', 'popd', 'export',
]);

// #4639: container runtimes take `--env-file <file>` — the runtime opens the
// file itself, interpolates it into the container environment, and returns
// nothing to the agent, so the flag's VALUE is a name, never contents. The
// same category NON_READING_COMMANDS encodes, expressed as a flag value. Only
// the flag's value under these runtimes is exempt; every other operand in the
// segment is still checked, so the carve-out cannot launder a read.
// dhx: GSD's #4639 --env-file exemption is NOT carried — the container-runtime scan (dhx
// header) checks every runtime operand, the --env-file value included. CONTAINER_RUNTIMES is
// declared by that scan.

// #4856: git subcommands that report or drop a path's ignore / tracking
// status and never print the file, so their pathspec operands are names —
// the category NON_READING_COMMANDS encodes. Each carries the closed set of
// its NO-VALUE options (from `git <subcommand> -h`, git 2.49). Any other
// option withdraws the exemption from the whole segment, so an option value
// is never mistaken for a pathspec: `-X <file>` reads the file, and
// `--pathspec-from-file=<file>` echoes its lines in the "did not match"
// error. `requires` names the option without which the subcommand stays
// checked (#4856 scopes `git rm` to `--cached`).
const GIT_PATHSPEC_SUBCOMMANDS = new Map([
  ['check-ignore', {
    flags: new Set(['-q', '--quiet', '-v', '--verbose', '--stdin', '-z', '-n', '--non-matching', '--no-index', '--index']),
  }],
  ['ls-files', {
    flags: new Set([
      '-z', '-t', '-v', '-f', '-c', '--cached', '-d', '--deleted', '-m', '--modified', '-o', '--others',
      '-i', '--ignored', '-s', '--stage', '-k', '--killed', '-u', '--unmerged', '--directory', '--eol',
      '--no-empty-directory', '--resolve-undo', '--exclude-standard', '--full-name',
      '--recurse-submodules', '--error-unmatch', '--abbrev', '--debug', '--deduplicate', '--sparse',
    ]),
  }],
  ['rm', {
    flags: new Set(['--cached', '-f', '--force', '-n', '--dry-run', '-q', '--quiet', '-r', '--ignore-unmatch', '--sparse']),
    requires: '--cached',
  }],
]);

// git's global options (git.c handle_options, git 2.49) — the ONE vocabulary
// both the #4856 pathspec exemption and the #5045 -c scan walk, via
// walkGitGlobals. A value option consumes the next word; the long options in
// GIT_GLOBAL_EQUALS_FORM_OPTIONS also take it attached as `--opt=value`.
// `-C`, `-c` and the hidden `--shallow-file` accept only the separate word
// (git rejects `--shallow-file=x` and `-c<name>=<value>`), and
// `--exec-path` runs a subcommand only as `--exec-path=<path>` (bare, it
// prints the path and exits). Any other option fails closed for both
// consumers: its arity is unknown, so its value could be read as the
// subcommand (`git -C ls-files show HEAD:.env` runs `show`). The pathspec
// exemption is withdrawn, and the -c scan keeps collecting every later
// `-c <value>` pair instead of stopping.
const GIT_GLOBAL_VALUE_OPTIONS = new Set([
  '-C', '-c', '--git-dir', '--work-tree', '--namespace', '--config-env', '--attr-source',
  '--shallow-file',
]);
const GIT_GLOBAL_EQUALS_FORM_OPTIONS = new Set([
  '--git-dir', '--work-tree', '--namespace', '--config-env', '--attr-source', '--exec-path',
]);
const GIT_GLOBAL_FLAGS = new Set([
  '-p', '--paginate', '-P', '--no-pager', '--no-replace-objects', '--no-lazy-fetch',
  '--no-optional-locks', '--no-advice', '--bare',
  '--literal-pathspecs', '--glob-pathspecs', '--noglob-pathspecs', '--icase-pathspecs',
]);

// #4856: `cp`/`mv` write their destination and never print it, so a secret
// name that is ONLY the destination of a one-source copy or move is a name
// (`cp .env.example .env`). The exemption holds for exactly two operands
// behind options from this closed set; anything else keeps the whole segment
// checked — `-t`/`--target-directory` (every operand becomes a source), a
// backup (`-b`, `--backup`, `-S`: the old secret survives as `.env~`, a name
// the predicate does not classify), a link (`-l`, `-s`) or `--exchange`
// (the destination shares or swaps the secret). Options must precede the
// operands: a trailing one is an option under GNU getopt's permutation but
// an operand under POSIXLY_CORRECT (`cp a .env -f` then copies `.env` INTO
// `-f/`), so which word is the destination would hang on an environment
// the hook cannot see.
const COPY_NAME_ONLY_FLAGS = new Set(['-f', '--force', '-i', '--interactive', '-n', '--no-clobber', '-v', '--verbose']);

// Shell interpreters that run a script from `-c`, a file operand, or stdin
// (heredoc / here-string / piped `echo`|`printf`). `su` is here for its `-c`
// form (`su [user] -c 'cmd'`); a bare `su user` resolves to file mode, which
// only runs the ordinary operand check. `eval`, `source`/`.` and `xargs` are
// their own cases below; they are not in this set.
const SHELL_INTERPRETERS = new Set(['bash', 'sh', 'zsh', 'dash', 'ksh', 'su']);

// Shell flags whose VALUE is the next operand (`bash -o pipefail`,
// `bash --rcfile x <<EOF`): skipped when locating a script-file operand, so a
// flag value is not mistaken for the script and stdin mode still applies.
const SHELL_VALUE_FLAGS = new Set(['-o', '-O', '+o', '+O', '--rcfile', '--init-file']);

// Value-taking `xargs` flags (long `--flag=value` forms are single words).
// `-a`/`--arg-file` additionally replaces stdin, so it suppresses the pipeline
// inference below.
const XARGS_VALUE_FLAGS = new Set(['-n', '-I', '-i', '-L', '-l', '-P', '-s', '-d', '-E', '-a']);

// Names a glob (Grep's `glob`, or a globbed Bash operand) is matched against. Configured
// IdentityFile basenames are appended at runtime (keyProbes()).
const KEY_PROBES = [
  'id_rsa', 'id_dsa', 'id_ecdsa', 'id_ed25519', 'id_ecdsa_sk', 'id_ed25519_sk',
  'id_ed25519_github', 'id_rsa_work',
];

// ---------------------------------------------------------------------------
// Key-name predicate
// ---------------------------------------------------------------------------

function expandHome(p) {
  if (typeof p !== 'string' || p[0] !== '~') return p;
  if (p.startsWith('~/')) return path.join(os.homedir(), p.slice(2));
  // K24: `~+` / `~-` are $PWD / $OLDPWD, read as each directory in the set (a path relative to it); `~name` is
  // that user's home (bash's getpwnam: read from /etc/passwd), an unknown name stays literal as bash leaves it.
  const m = /^~([^/]*)(?=\/|$)/.exec(p);
  if (m === null || m[1] === '') return p;
  if (m[1] === '+' || m[1] === '-') return '.' + p.slice(m[0].length);
  const home = userHome(m[1]);
  return home === null ? p : home + p.slice(m[0].length);
}
let _passwd = null;
function userHome(name) {
  if (_passwd === null) {
    _passwd = new Map();
    let text = '';
    try { text = fs.readFileSync('/etc/passwd', 'utf8'); } catch { text = ''; }
    for (const line of text.split('\n')) {
      const f = line.split(':');
      if (f.length >= 7 && f[0] !== '' && f[5].startsWith('/') && !_passwd.has(f[0])) _passwd.set(f[0], f[5]);
    }
  }
  return _passwd.has(name) ? _passwd.get(name) : null;
}

let _config = null;
function guardConfig() {
  if (_config) return _config;
  const file = process.env.DHX_KEY_GUARD_CONFIG || path.join(__dirname, '..', 'config', 'key-read-guard.json');
  let cfg = {};
  try { cfg = JSON.parse(fs.readFileSync(file, 'utf8')); } catch { cfg = {}; }
  const strings = (v) => (Array.isArray(v) ? v.filter((s) => typeof s === 'string') : []);
  _config = { sshConfigs: strings(cfg.ssh_configs), extra: strings(cfg.extra_key_basenames),
    secretDirs: strings(cfg.secret_dirs), secretFiles: strings(cfg.secret_files) };
  return _config;
}

// Basenames of every IdentityFile named in the configured ssh configs, plus the explicit
// extras. An unreadable config contributes nothing (fail-open, like the rest of the guard).
let _identities = null;
function identityBasenames() {
  if (_identities) return _identities;
  const out = new Set();
  const { sshConfigs, extra } = guardConfig();
  for (const e of extra) out.add(e.toLowerCase());
  for (const cfgPath of sshConfigs) {
    let text = '';
    try { text = fs.readFileSync(expandHome(cfgPath), 'utf8'); } catch { continue; }
    for (const line of text.split(/\r?\n/)) {
      const m = /^\s*IdentityFile(?:\s*=\s*|\s+)(.+?)\s*$/i.exec(line);
      if (!m) continue;
      const base = normalizeWindowsBasename(lastSegment(m[1].replace(/^["']|["']$/g, ''))).toLowerCase();
      if (base && !base.endsWith('.pub')) out.add(base);
    }
  }
  _identities = out;
  return out;
}

function keyProbes() {
  return KEY_PROBES.concat([...identityBasenames()]);
}

function isKeyBasename(base) {
  if (!base || base.endsWith('.pub')) return false;
  return KEY_BASENAME_RE.test(base) || identityBasenames().has(base);
}

// One path-shaped fragment: a key name, a glob selecting one, `credentials` directly under
// `.aws`, or a whole `.ssh` / `.aws` directory (a recursive grep / tar / cp of the directory
// reads every key in it).
function fragmentNamesKey(frag) {
  const lower = frag.toLowerCase().replace(/[\\/]+$/, '');
  const base = normalizeWindowsBasename(lastSegment(lower));
  if (base === '') return false;
  if (base === '.ssh' || base === '.aws') return true;
  if (/[*?[]/.test(base)) {
    // The glob as typed: globAltSelectsKey folds case itself, and folding first would turn the
    // ascending `[Z-a]` (it holds `_`) into the empty `[z-a]`.
    const glob = normalizeWindowsBasename(lastSegment(frag.replace(/[\\/]+$/, '')));
    const alts = expandBraces(glob) || [glob];
    if (alts.some((a) => globAltSelectsKey(a, lower))) return true;
    // K23: under `.aws`, a glob selecting `credentials` (`~/.aws/cred*`, `~/.aws/*`), as a key glob counts under `.ssh`.
    return /(^|[\\/])\.aws[\\/][^\\/]*$/.test(lower) && alts.some((a) => patternSelectsName(a, 'credentials'));
  }
  if (isKeyBasename(base)) return true;
  return base === 'credentials' && /(^|[\\/])\.aws[\\/]credentials$/.test(lower);
}

// True when any path-shaped fragment of the token names a protected file. Fragments split on
// whitespace, quotes, `$( )` / backtick punctuation and `=` `;` `,` `<` `>`, so a key path
// inside a substitution or a `--flag=value` is still seen; the part after a `:` is checked
// too (git `<ref>:<path>`, Windows drives). A token holding `[=` (a bash equivalence class,
// `id_[[=r=]]sa`) is also split without `=`, so the bracket reaches the glob test whole.
// Also true for a configured secret file (fragmentNamesSecret); `secretHit` records which
// class matched so the deny names the right one.
// `bare`: the word holds a `*`, `?` or `[` bash expands (K15 `globBare`); with no protected word in it,
// patternNamesProtected judges it (K17).
// A REFERENCE FUSED BEFORE A PATTERN (K39). The end of the parameter reference whose `$` is at t[i] (`$NAME`, `${…}`
// with nested braces, `$1`, a special parameter), or -1 when that `$` opens none. `stop` (or null) marks the indices
// where a quoted part of the word starts or ends: a `$NAME` name ends there, as bash ends it at the quote. An
// unterminated `${` runs to the end of the text (review F5: a rescan from every `$` was quadratic).
function fusedRefEnd(t, i, stop) {
  const n = t[i + 1];
  if (n === '{') {
    let depth = 0;
    for (let j = i + 1; j < t.length; j++) {
      if (t[j] === '\\') { j++; continue; }
      if (t[j] === '{') depth++;
      else if (t[j] === '}' && --depth === 0) return j + 1;
    }
    return t.length;
  }
  if (n !== undefined && /[A-Za-z_]/.test(n) && !(stop && stop[i + 1])) {
    let e = i + 2;
    while (e < t.length && /\w/.test(t[e]) && !(stop && stop[e])) e++;
    return e;
  }
  return n !== undefined && /[0-9@*#?$!-]/.test(n) && !(stop && stop[i + 1]) ? i + 2 : -1;
}
// The names a call text assigns as the shared extractor reads assignments (`NAME=`, `NAME+=`, behind local / export
// / declare too, and a `for` / `select` variable): such a reference's value is the FILLED VALUES pass's to show
// (K25 / K31 / K36 rebuild the word with it), so it is not read as `*`. Memoised per text.
const FUSED_ASSIGN_RE = /(?:^|[^\w$])([A-Za-z_]\w*)\+?=/g;
const FUSED_LOOP_RE = /(?:^|[^\w$])(?:for|select)\s+([A-Za-z_]\w*)/g;
let _fusedNamesFor = null;
let _fusedNames = new Set();
function fusedAssignedNames(text) {
  const t = typeof text === 'string' ? text : '';
  if (t !== _fusedNamesFor) {
    _fusedNamesFor = t;
    _fusedNames = new Set();
    // K40: a `NAME=` counts only where bash reads an assignment (fusedAssignScan).
    fusedAssignScan(t, 0, t.length, 0, _fusedNames);
    for (const m of t.matchAll(FUSED_LOOP_RE)) _fusedNames.add(m[1]);
  }
  return _fusedNames;
}
// K40: the names a call text assigns where bash reads an assignment (K39 review round 1 F3: `echo UNK=1` counted), in
// one forward pass (K40 review round 1 F1: a backward walk per `NAME=` was quadratic, 7 s on a 63 KB `--set k=v,…`
// list). A `NAME=` / `NAME+=` word counts when every word before it in its segment is an assignment (its value may be
// quoted), an option, a reserved word that opens a command (`do`, `then`, `else`, `elif`, `if`, `while`, `until`, `!`,
// `time`) or a declaration (`local`, `export`, `declare`, `typeset`, `readonly`, `env`); a segment starts at the start
// of the text or after `;`, `&`, `|`, `(`, `)`, `{`, `}`, a newline or a backquote. A quoted word after a shell or
// `eval` word in its segment (`bash -c 'p=x; …'`, `eval "p=x"`) is read the same way as a text of its own, to a depth
// of 4. Textual, order-blind; a word it cannot read (an `echo` before it, a quoted body under another program) assigns
// nothing, so the reference is read as `*`: a false deny, never a miss. Linear in the text at each depth: every
// character not in a word is stepped over, whatever whitespace it is (a `\r` once held the pass in place).
const FUSED_PRE_RE = /^(?:[A-Za-z_]\w*\+?=[\s\S]*|-\S*|do|then|else|elif|if|while|until|!|time|local|export|declare|typeset|readonly|env)$/;
const FUSED_BODY_HEADS = new Set(['bash', 'sh', 'zsh', 'dash', 'ksh', 'eval']);
const FUSED_SEP_RE = /[;&|(){}\n`]/;
const FUSED_WORD_END_RE = /[\s;&|(){}`]/;
function fusedAssignScan(t, from, to, depth, names) {
  let cmd = true;
  let shell = false;
  let i = from;
  while (i < to) {
    const c = t[i];
    if (FUSED_SEP_RE.test(c)) { cmd = true; shell = false; i++; continue; }
    if (FUSED_WORD_END_RE.test(c)) { i++; continue; }
    const s = i;
    while (i < to && !FUSED_WORD_END_RE.test(t[i])) {
      const ch = t[i];
      if (ch === '\\') { i += 2; continue; }
      if (ch === "'" || ch === '"') {
        let e = t.indexOf(ch, i + 1);
        if (e === -1 || e > to) e = to;
        if (i === s && shell && depth < 4) fusedAssignScan(t, i + 1, e, depth + 1, names);
        i = e + 1;
        continue;
      }
      i++;
    }
    const w = t.slice(s, Math.min(i, to));
    if (cmd) {
      const m = /^([A-Za-z_]\w*)\+?=/.exec(w);
      if (m !== null) names.add(m[1]);
      if (!FUSED_PRE_RE.test(w)) cmd = false;
    }
    if (FUSED_BODY_HEADS.has(w.slice(w.lastIndexOf('/') + 1))) shell = true;
  }
}
// A plain `$PWD` / `${PWD}` or `$HOME` / `${HOME}` holds an absolute path the shell always sets (K24 reads them as the
// directory set and the home directory), never any text: read as `*`, `cat $PWD*` standing in a secret dir was refused
// as `cat *` is, while bash opens the paths beside the directory itself. One under an operator (`${PWD##*/}`) can be
// any text and is read as `*`, as is an inherited `$OLDPWD` (unknown, K24).
const FUSED_SHOWN = new Set(['PWD', 'HOME']);
// K41: the assigned names a reading keeps as written (see header): none in a pattern word (`bare`) whose quoting
// record shows a quoted or escaped part, where the FILLED VALUES pass may never rebuild the word as a pattern.
const FUSED_NO_NAMES = new Set();
function fusedKeptNames(q, bare) {
  if (bare === true && q !== null && q.stop.includes(1)) return FUSED_NO_NAMES;
  return fusedAssignedNames(bashCommandText);
}
// K41: the spans of tok[from, to) read as `*` because a parameter reference or a substitution mark may make or fill a
// bracket expression there: bash may expand it to any text, `[` and `]` included, so the bracket selects what `*`
// selects within its component. A written bracket (an unquoted `[`) holding one, and one standing where no bracket
// is open before an unquoted `]` with no unquoted `[` between (its value may open the bracket that `]` closes), each
// run to the component's last
// unquoted `]` (a superset of the bracket bash makes, wherever the value closes it); a written bracket holding one
// with no unquoted `]` after it runs to `to`. `quo` marks each quoted or escaped character (null: a backslash
// escapes the character after it).
function fusedBracketSpans(tok, from, to, quo, isRef, stop) {
  const live = (i) => !(quo !== null && quo[i]);
  let lastClose = -1;
  // opens[k]: the unquoted `[` in tok[from, from + k) (a reference before a written `[` opens no span: that `[` owns the
  // `]`, and read as `*` with it the component would be a bare run the name test never reads)
  const opens = new Uint32Array(to - from + 1);
  for (let i = from; i < to; i++) {
    opens[i - from + 1] = opens[i - from];
    if (quo === null && tok[i] === '\\') { if (i + 1 < to) opens[i - from + 2] = opens[i - from]; i++; continue; }
    if (isRef(i)) { const e = fusedRefEnd(tok, i, stop); if (e !== -1) { for (let k = i + 1; k < e && k < to; k++) opens[k - from + 1] = opens[i - from]; i = e - 1; continue; } }
    if (tok[i] === ']' && live(i)) lastClose = i;
    if (tok[i] === '[' && live(i)) opens[i - from + 1]++;
  }
  const spans = [];
  let open = -1;
  // a reference stood where no bracket was open: its value may hold the `[` the next written bracket's `]` closes, so
  // that bracket (no reference in it) reads as `?`, one character of any kind
  let before = false;
  for (let i = from; i < to; i++) {
    const c = tok[i];
    if (quo === null && c === '\\') { i++; continue; }
    const e = isRef(i) ? fusedRefEnd(tok, i, stop) : -1;
    if (e !== -1 || c === FUSED_SUB || c === FUSED_ARITH) {
      const st = open !== -1 ? open : i;
      const end = e !== -1 ? e : i + 1;
      if (lastClose > i && (open !== -1 || opens[lastClose - from] === opens[Math.min(end, to) - from])) { spans.push([st, lastClose + 1]); i = lastClose; open = -1; continue; }
      if (open !== -1) { spans.push([open, to]); return spans; }
      before = true;
      if (e !== -1) i = e - 1;
      continue;
    }
    if (!live(i)) continue;
    if (c === '[' && open === -1) open = i;
    else if (c === ']' && open !== -1 && i > open + 1 && !(i === open + 2 && /[!^]/.test(tok[open + 1]))) {
      if (before) spans.push([open, i + 1, '?']);
      open = -1;
      before = false;
    }
  }
  return spans;
}
function fusedRefName(t, i, e) {
  const m = /^\$\{?([A-Za-z_]\w*)/.exec(t.slice(i, e));
  return m === null ? null : m[1];
}
// The operand word the scan is judging, as its text and the tokenizer's quoting record (K12 `frags`: [from, to, kind]
// spans of the text, kind `S` / `E` single-quoted or escaped, `D` double-quoted), set around the operand loop's name
// test; null elsewhere (a word judged with no record is read as if nothing in it were quoted).
let fusedFrags = null;
// For `tok`, a suffix of the recorded word's text: `lit` marks a quoted or escaped character (a `$` there is text),
// `stop` each index where a quoted part starts or ends. null when no record covers `tok`.
function fusedQuoting(tok) {
  const f = fusedFrags;
  if (f === null || typeof f.of !== 'string' || !f.of.endsWith(tok)) return null;
  const off = f.of.length - tok.length;
  const lit = new Uint8Array(tok.length);
  const quo = new Uint8Array(tok.length);
  const stop = new Uint8Array(tok.length + 1);
  for (const [from, to, kind] of f.list) {
    const a = from - off;
    const b = Math.min(to - off, tok.length);
    if (b <= 0) continue;
    for (let k = Math.max(a, 0); k < b; k++) { quo[k] = 1; if (kind !== 'D') lit[k] = 1; }
    if (a >= 0) stop[a] = 1;
    stop[b] = 1;
  }
  return { lit, stop, quo };
}
// `tok` with each parameter reference in its last component read as `*`, the text before that component unchanged:
// bash may expand the reference to any text, so the component selects what the pattern with `*` there selects. A
// reference to a name the call assigns stays as written. null when the last component holds no reference read so. A
// component that is then a bare `*` / `?` run (`$UNK*`) is returned too: the directory tests judge it in each
// directory the set knows, as they judge a written `*`, and from an unknown head it names no directory (K28 / K35;
// operator pick 2026-11-27, option B). With no quoting record a backslash escapes the character after it.
// K40: kept as K39 wrote it and judged first, so the K40 reading below only adds.
function fusedRefsAsAnyK39(tok) {
  if (typeof tok !== 'string' || !tok.includes('$')) return null;
  const q = fusedQuoting(tok);
  const stop = q === null ? null : q.stop;
  const isRef = (i) => tok[i] === '$' && !(q !== null && q.lit[i]);
  let start = 0;
  for (let i = 0; i < tok.length; i++) {
    if (q === null && tok[i] === '\\') { i++; continue; }
    if (isRef(i)) { const e = fusedRefEnd(tok, i, stop); if (e !== -1) { i = e - 1; continue; } }
    if (tok[i] === '/') start = i + 1;
  }
  // K41: called only for a pattern word.
  const assigned = fusedKeptNames(q, true);
  let out = '';
  let any = false;
  // K41: a bracket a reference may make or fill is read as `*`.
  const brk = fusedBracketSpans(tok, start, tok.length, q === null ? null : q.quo, isRef, stop);
  let bi = 0;
  for (let i = start; i < tok.length; i++) {
    if (bi < brk.length && brk[bi][0] === i) {
      if (brk[bi][2] === '?') out += '?';
      else if (!out.endsWith('*') || out.endsWith('\\*')) out += '*';
      any = true;
      i = brk[bi++][1] - 1;
      continue;
    }
    const c = tok[i];
    if (q === null && c === '\\' && i + 1 < tok.length) { out += c + tok[i + 1]; i++; continue; }
    if (isRef(i)) {
      const e = fusedRefEnd(tok, i, stop);
      const name = e === -1 ? null : fusedRefName(tok, i, e);
      const plain = name !== null && (e - i === name.length + 1 || (tok[i + 1] === '{' && e - i === name.length + 3));
      if (e !== -1 && (name === null || (!assigned.has(name) && !(plain && FUSED_SHOWN.has(name))))) {
        if (!out.endsWith('*') || out.endsWith('\\*')) out += '*';
        any = true;
        i = e - 1;
        continue;
      }
    }
    out += c;
  }
  if (!any) return null;
  // a run of stars is one star (review round 2: `globAltToRegex` backtracks on a long run, past the hook timeout)
  out = out.replace(/(^|[^\\])\*{2,}/g, '$1*');
  return tok.slice(0, start) + out;
}
// K40: the character that marks where a substitution splices into an operand's text (the tokenizer takes a `$( … )`,
// `$(( … ))` or backquoted span out as empty text and records its place in `subPos`); read as a substitution only while
// fusedSubsMarked is set (fusedSubsNamed).
const FUSED_SUB = '\u0001';
// K40: the mark of an arithmetic expansion (`$(( … ))`), and what it and a digits-only special parameter (`$$`, `$#`,
// `$?`, `${#NAME}`) are read as in a word that is no pattern: bash expands each to a decimal number (an arithmetic one
// perhaps negative), so `/tmp/.a$$` is read as `/tmp/.a[-0-9]*`, never as `.a*` selecting `.aws`.
const FUSED_ARITH = '\u0002';
const FUSED_DIGITS = '[-0-9]*';
const FUSED_DIGIT_REF_RE = /^\$(?:[$#?]|\{#[A-Za-z_0-9]*\})$/;
let fusedSubsMarked = false;
// K40: operands no program opens take K39's judgement only (the as-written tests still run). GSD reads a reserved word
// or a leading assignment as the segment's command, so every word after it is checked: the scan's operands of `then
// echo …`, `do printf …`, `TAG=r$$ timeout …`. Quiet: the leading reserved words and assignments of such a segment,
// and every operand when the command after them opens nothing (NON_READING_COMMANDS), is a declaration (`local`,
// `declare`, `typeset`, `readonly`: each operand an assignment) or is absent (`then n="${a}_${b}"`). Read as `*`, a
// reference or substitution fused into such a word (`do echo "=== $f ($(du …)K)"`) was refused as a pattern 21 times
// in a quarter of the 60-day corpus. Past them, the command's own skipped and name-only operands (operandRoles,
// nameOnlyOperandIndices: a grep pattern, a one-source `cp` destination) are quiet too, as the scan skips them when
// it reads that command directly. The quiet operand indices: a Set, or true for all.
const FUSED_RESERVED = new Set(['if', 'then', 'else', 'elif', 'do', 'while', 'until', '!', '{', 'time']);
const FUSED_DECLARE = new Set(['local', 'declare', 'typeset', 'readonly']);
const FUSED_ASSIGN_WORD_RE = /^[A-Za-z_]\w*\+?=/;
let fusedQuiet = false;
function fusedQuietFor(base, operands) {
  if (FUSED_DECLARE.has(base)) return true;
  const quiet = new Set();
  if ((!FUSED_RESERVED.has(base) && !FUSED_ASSIGN_WORD_RE.test(base)) || !Array.isArray(operands)) return quiet;
  let k = 0;
  while (k < operands.length && (FUSED_RESERVED.has(operands[k].text) || FUSED_ASSIGN_WORD_RE.test(operands[k].text))) quiet.add(k++);
  if (k === operands.length || FUSED_DECLARE.has(operands[k].text)) return true;
  const real = normalizeWindowsBasename(lastSegment(operands[k].text)).toLowerCase();
  if (NON_READING_COMMANDS.has(real)) return true;
  const rest = operands.slice(k + 1);
  for (const j of operandRoles(real, rest).skip) quiet.add(k + 1 + j);
  for (const j of nameOnlyOperandIndices(real, rest)) quiet.add(k + 1 + j);
  return quiet;
}
// The characters namesKey splits a word's fragments at (wordFragments): each ends a last component, as `/` ends a
// directory one (`=== $f (B)` holds the fragments `===`, `$f` and `B`).
const FUSED_FRAG_SEP_RE = /[\s"'`()=;,<>]/;
// `tok` with each parameter reference or substitution fused into a component read as `*` (K39, K40): bash may expand it
// to any text, so the component selects what the pattern with `*` there selects. A component ends at a `/` (a directory
// one) or where namesKey splits fragments (a last one). In a pattern word's last component every reference is read so
// (K39; one that is then a bare `*` / `?` run, `$UNK*`, is judged by the directory tests in each directory the set
// knows, as they judge a written `*`, and from an unknown head names no directory: K28 / K35, operator pick 2026-11-27,
// option B); in any other word's, a reference beside literal text (a lone `$f` stays as written: bash opens one name,
// and read as `*` every `echo "=== $f"` a misread operand reaches was refused in a directory holding a secret). A
// substitution in a last component is read so when the component holds anything besides substitutions (one that is
// the whole component stays as K27 / K28 read it). In a directory component a reference or substitution is read so only
// beside literal text, and a component that is then a bare run stays as written (K28 / K35's question). A reference to
// a name the call assigns, and a plain `$PWD` / `$HOME`, stay as written; a substitution kept is the empty text the
// tokenizer left. In a word bash does not pathname-expand (`bare` not true) every `*`, `?` and `[` is quoted, so each
// is kept a literal character, written as a bracket (`[?]`: `"${UNK}openai_api_ke?"` is read as `*openai_api_ke[?]`),
// and a number (FUSED_DIGITS) is read as one; in a pattern word both stay as K39 reads them, a quoted pattern character
// a pattern character and a number `*` (review round 2 of K40: rewritten inside a bracket expression, `${UNK}id_rs[a"?"]`
// as `*id_rs[a[?]]`, they selected nothing K39 refused). null when
// nothing is read so. With no quoting record a backslash escapes the character after it.
// K43 (`empty` true, a second reading): a parameter reference leading a component (only quote characters before
// it) whose text then starts with `.` is read as the empty text, every other one as above: `*` never selects a
// leading dot, the empty text does (`${U}.aws` is `.aws` with U empty). null when no component is read so.
function fusedRefsAsAny(tok, bare, empty) {
  if (typeof tok !== 'string') return null;
  const subs = fusedSubsMarked && (tok.includes(FUSED_SUB) || tok.includes(FUSED_ARITH));
  if (!subs && !tok.includes('$')) return null;
  const q = fusedQuoting(tok);
  const stop = q === null ? null : q.stop;
  const isRef = (i) => tok[i] === '$' && !(q !== null && q.lit[i]);
  const comps = [];
  let start = 0;
  for (let i = 0; i < tok.length; i++) {
    if (q === null && tok[i] === '\\') { i++; continue; }
    if (isRef(i)) { const e = fusedRefEnd(tok, i, stop); if (e !== -1) { i = e - 1; continue; } }
    if (tok[i] === '/') { comps.push([start, i, false]); start = i + 1; } else if (FUSED_FRAG_SEP_RE.test(tok[i])) { comps.push([start, i, true]); start = i + 1; }
  }
  comps.push([start, tok.length, true]);
  const assigned = fusedKeptNames(q, bare);
  const star = (s) => (!s.endsWith('*') || s.endsWith('\\*') ? s + '*' : s);
  let dropped = false;
  let anyEmpty = false;
  const drop = (s) => { if (empty === true && /^["']*$/.test(s)) { dropped = true; return s; } return star(s); };
  let out = '';
  let any = false;
  for (let ci = 0; ci < comps.length; ci++) {
    const [a, b, last] = comps[ci];
    dropped = false;
    let starred = '';
    let written = '';
    let text = false;
    let refs = false;
    let subsIn = false;
    // K41: a bracket a reference or a substitution may make or fill is read as `*`.
    const brk = fusedBracketSpans(tok, a, b, q === null ? null : q.quo, isRef, stop);
    let bi = 0;
    for (let i = a; i < b; i++) {
      if (bi < brk.length && brk[bi][0] === i) {
        starred = brk[bi][2] === '?' ? starred + '?' : star(starred);
        written += tok.slice(i, brk[bi][1]);
        refs = true;
        i = brk[bi++][1] - 1;
        continue;
      }
      const c = tok[i];
      if (q === null && c === '\\' && i + 1 < b) { starred += c + tok[i + 1]; written += c + tok[i + 1]; text = true; i++; continue; }
      if (subs && c === FUSED_SUB) { starred = star(starred); subsIn = true; continue; }
      if (subs && c === FUSED_ARITH) { starred = bare !== true ? starred + FUSED_DIGITS : star(starred); subsIn = true; continue; }
      if (isRef(i)) {
        const e = fusedRefEnd(tok, i, stop);
        if (e !== -1) {
          const name = fusedRefName(tok, i, e);
          const plain = name !== null && (e - i === name.length + 1 || (tok[i + 1] === '{' && e - i === name.length + 3));
          const ref = tok.slice(i, e);
          written += ref;
          if (bare !== true && FUSED_DIGIT_REF_RE.test(ref)) { starred += FUSED_DIGITS; refs = true; }
          else if (name === null || (!assigned.has(name) && !(plain && FUSED_SHOWN.has(name)))) { starred = drop(starred); refs = true; }
          else { starred += ref; text = true; }
          i = e - 1;
          continue;
        }
      }
      const ch = bare !== true && /[*?[]/.test(c) ? '[' + c + ']' : c;
      starred += ch;
      written += ch;
      text = true;
    }
    const take = last ? (refs && (bare === true || text)) || (subsIn && (text || refs)) : (refs || subsIn) && text && !/^[*?]+$/.test(starred);
    // K43: a component whose leading references were read as the empty text, its text then starting with `.`
    const takeEmpty = empty === true && dropped && /^["']*\./.test(starred);
    if (takeEmpty) anyEmpty = true;
    if (take || takeEmpty) any = true;
    out += (take || takeEmpty ? starred : written) + (b < tok.length ? tok[b] : '');
  }
  // a run of stars is one star (review round 2 of K39: `globAltToRegex` backtracks on a long run, past the hook timeout)
  if (empty === true && !anyEmpty) return null;
  return any ? out.replace(/(^|[^\\])\*{2,}/g, '$1*') : null;
}
// K40: an operand or input-redirect target word whose substitutions (`subPos`) splice into its text, judged with each
// splice read as `*` by fusedRefsAsAny (`$(echo open)ai_api_ke?` as `*ai_api_ke?`; an arithmetic one, its text in
// parentheses with no quote or `;`, as a number); the word's quoting record moves with the marks. `operand`: the text
// is an operand (normalizeOperand applies). False when it has none, and for a word holding whitespace: prose, an
// inline program or a message (`sed -i "$((n+1))a …"`, `python3 -c "…$(…)…"`) far more often than a path, and read
// so it was refused 11 times in the 60-day corpus (a stated residual: `cat "my $(x)openai_api_key"`).
const FUSED_ARITH_RE = /^\([^'"`;]*\)$/;
function fusedSubsNamed(w, operand) {
  if (fusedQuiet || !w || !Array.isArray(w.subPos) || w.subPos.length === 0 || typeof w.text !== 'string' || /\s/.test(w.text)) return false;
  const t = w.text;
  const subs = Array.isArray(w.subs) ? w.subs : [];
  const marks = w.subPos.map((p, i) => [p && typeof p.at === 'number' ? p.at : -1, FUSED_ARITH_RE.test(String(subs[i])) ? FUSED_ARITH : FUSED_SUB])
    .filter(([at]) => at >= 0 && at <= t.length).sort((x, y) => x[0] - y[0]);
  if (marks.length === 0) return false;
  const ats = marks.map(([at]) => at);
  let text = '';
  let k = 0;
  for (const [at, mark] of marks) { text += t.slice(k, at) + mark; k = at; }
  text += t.slice(k);
  const before = (x) => { let n = 0; while (n < ats.length && ats[n] < x) n++; return n; };
  const rec = w.frags && w.frags.of === t && Array.isArray(w.frags.list) ? w.frags.list : [];
  const prev = fusedFrags;
  fusedFrags = { of: text, list: rec.map(([from, to, kind]) => [from + before(from), to + before(to), kind]) };
  fusedSubsMarked = true;
  try {
    const any = fusedRefsAsAny(operand ? normalizeOperand(text) : text, w.globBare === true);
    return any !== null && namesKeyAsWritten(any, true);
  } finally { fusedSubsMarked = false; fusedFrags = prev; }
}
// K40 (`subs` true, a second reading): each substitution outside single quotes is read as `*` too (a `$( … )` /
// `$(( … ))` ends where findParenClose ends it, a backquoted span at the next unescaped backquote), as bash splices
// its output there; K39's reading (`subs` false) keeps a substitution's text, its references starred inside it.
// The gate's reading (K39): the raw text with each parameter reference outside single quotes read as `*` (a name ends
// at a quote or a backslash, as bash ends it), then its quoting removed (K19's GATE_QUOTING_RE); null when there is
// none. Every reference, an assigned one too: the gate only admits, and an admitted word the FILLED VALUES pass
// rebuilds with its value (`d=o; cat ${d}penai_api_ke?`) is judged there.
function gateRefsStarred(text, subs) {
  let out = '';
  let any = false;
  let sq = false;
  let dq = false;
  // K41: the bracket open in this word component (`open`, where its `[` sits in `out`), whether a reference or a
  // substitution sits in it (`hit`), and the first reference starred where no bracket was open (`ref`: its value may
  // open a bracket a later `]` closes). An unquoted `]` that closes either reads all of it, from there, as `*` (a later
  // `]` extends it: a superset of the bracket bash makes); a bracket holding one left open runs to the component's end.
  let open = -1;
  let hit = false;
  let ref = -1;
  // `qb`: the open bracket was written after such a reference, which may hold the `[` its `]` closes: read as `?`
  let qb = false;
  const shut = () => { if (open !== -1 && hit) out = out.slice(0, open) + '*'; open = -1; hit = false; ref = -1; qb = false; };
  const starAt = () => { if (open !== -1) hit = true; else if (ref === -1) ref = out.length; };
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (!sq && c === '\\') { out += text.slice(i, i + 2); i++; continue; }
    if (!dq && c === "'") sq = !sq;
    else if (!sq && c === '"') dq = !dq;
    else if (!sq && c === '$') {
      // K40 (`subs`): a substitution (`$( … )`, `$(( … ))`) read as `*` too: bash splices its output there.
      const e = subs && text[i + 1] === '(' ? findParenClose(text, i + 2) + 1 : fusedRefEnd(text, i, null);
      if (e > 0) { starAt(); out += '*'; any = true; i = e - 1; continue; }
    } else if (subs && !sq && c === '`') {
      let e = i + 1;
      while (e < text.length && text[e] !== '`') e += text[e] === '\\' ? 2 : 1;
      starAt();
      out += '*';
      any = true;
      i = e;
      continue;
    } else if (!sq && !dq) {
      // K41: unquoted whitespace, an operator or `/` ends the component; `]` past the first member shuts the bracket.
      if (/[\s;&|()<>\/]/.test(c)) shut();
      else if (c === '[' && open === -1) { open = out.length; qb = ref !== -1; ref = -1; }
      else if (c === ']' && (ref !== -1 || (open !== -1 && out.length > open + 1 && !(out.length === open + 2 && /[!^]/.test(out[open + 1]))))) {
        const from = ref !== -1 ? ref : hit ? open : -1;
        const at = open;
        const q = qb && !hit;
        open = -1;
        hit = false;
        qb = false;
        if (from !== -1) { out = out.slice(0, from) + '*'; ref = from; continue; }
        if (q && at !== -1) { out = out.slice(0, at) + '?'; continue; }
      }
    }
    out += c;
  }
  shut();
  // a run of stars is one star (review round 2: a long run backtracks past the hook timeout)
  return any ? out.replace(GATE_QUOTING_RE, '').replace(/\*{2,}/g, '*') : null;
}
// K39: a pattern word whose last component holds a reference is judged again with each such reference read as `*`;
// K40: K39's reading first, unchanged; then every word of a Bash call (a literal `${UNK}openai_api_key`), and a
// reference or substitution beside
// literal text in a directory component. A Read / Grep tool path is no shell word: `$` there is text. A word that
// is no pattern and holds whitespace takes no second judgement (fusedSubsNamed says why).
function namesKey(tok, bare) {
  if (namesKeyAsWritten(tok, bare)) return true;
  // K44: a plain `$HOME` leading the word (or a `=` / `:` part) before a `/` read as `~`, through every reading
  if (namesKeyHomeLed(tok, bare)) return true;
  if (bare === true) {
    const k39 = fusedRefsAsAnyK39(tok);
    if (k39 !== null && namesKeyAsWritten(k39, true)) return true;
  }
  if (bare !== true && (bashCommandText === '' || fusedQuiet)) return false;
  if (bare !== true && /\s/.test(tok)) return false;
  // K43: the references leading a component before a `.` read as the empty text (`${U}.aws` is `.aws`, U empty)
  const none = fusedRefsAsAny(tok, bare, true);
  if (none !== null && namesKeyAsWritten(none, true)) return true;
  const any = fusedRefsAsAny(tok, bare);
  return any !== null && namesKeyAsWritten(any, true);
}
// K44: `tok` with each plain `$HOME` / `${HOME}` that leads it, or follows a `=` or `:`, before a `/` read as `~` (a
// `$` the quoting record marks single-quoted or escaped is text and stays), as { text, frags }: the record (fusedFrags'
// shape) carried over to the new text, the `~` itself unquoted; frags null when no record covers `tok`. null when
// nothing is read so, in a Read / Grep tool path (no Bash call: `$` there is text) and inside this reading.
const HOME_LEAD_RE = /(^|[=:])(?:\$HOME(?![A-Za-z0-9_])|\$\{HOME\})(?=\/)/g;
let homeLedReading = false;
function homeLedAsTilde(tok) {
  if (homeLedReading || bashCommandText === '' || typeof tok !== 'string' || !tok.includes('HOME')) return null;
  const q = fusedQuoting(tok);
  // map[k]: the index in the new text of tok's index k (every index inside a replaced reference maps to its `~`)
  const map = new Int32Array(tok.length + 1);
  const tildes = [];
  let text = '';
  let from = 0;
  HOME_LEAD_RE.lastIndex = 0;
  for (let m = HOME_LEAD_RE.exec(tok); m !== null; m = HOME_LEAD_RE.exec(tok)) {
    const at = m.index + m[1].length;
    if (q !== null && q.lit[at]) continue;
    const end = m.index + m[0].length;
    for (let k = from; k < at; k++) map[k] = text.length + k - from;
    text += tok.slice(from, at);
    for (let k = at; k < end; k++) map[k] = text.length;
    tildes.push(text.length);
    text += '~';
    from = end;
  }
  if (!tildes.length) return null;
  for (let k = from; k <= tok.length; k++) map[k] = text.length + k - from;
  text += tok.slice(from);
  const f = fusedFrags;
  if (q === null || f === null) return { text, frags: null };
  const off = f.of.length - tok.length;
  const list = [];
  for (const [a0, b0, kind] of f.list) {
    const a = Math.max(a0 - off, 0);
    const b = Math.min(b0 - off, tok.length);
    if (b <= a) continue;
    let s = map[a];
    const e = map[b];
    for (const t of tildes) if (t >= s && t < e) { if (t > s) list.push([s, t, kind]); s = t + 1; }
    if (e > s) list.push([s, e, kind]);
  }
  return { text, frags: { of: text, list } };
}
// K44: namesKey on that text, under its record.
function namesKeyHomeLed(tok, bare) {
  const h = homeLedAsTilde(tok);
  if (h === null) return false;
  const saved = fusedFrags;
  fusedFrags = h.frags;
  homeLedReading = true;
  try { return namesKey(h.text, bare); } finally { homeLedReading = false; fusedFrags = saved; }
}
// K45: a word whose last component is a key's basename and which resolves under a `.ssh` directory from a directory in
// the set, or whose last component is `.` / `..` and which resolves to a whole `.ssh` / `.aws` (`cp -r ~/.ssh/. x`). A
// configured identity's name may hold neither `id_` nor `.ssh`, so KEY_PREFILTER_RE passes it over. The part after a
// colon is read too, as the name tests read it; a fragment holding a reference is not. The ssh configs are read only when
// a directory in the set or the word itself holds `.ssh` / `.aws`.
function identityInDirs(tok) {
  const near = (t) => /\.(?:ssh|aws)/i.test(t);
  if (!near(tok) && !dirsAll().some(near)) return false;
  for (const whole of tok.split(/[\s"'`()=;,<>]+/)) {
    const colon = whole.lastIndexOf(':');
    for (const frag of colon === -1 ? [whole] : [whole, whole.slice(colon + 1)]) {
      if (frag === '' || /[*?[$]/.test(frag)) continue;
      const keyDir = /[\\/]\.\.?[\\/]*$/.test(frag);
      if (!keyDir && !isKeyBasename(normalizeWindowsBasename(lastSegment(frag)).toLowerCase())) continue;
      const re = keyDir ? /[\\/]\.(?:ssh|aws)$/i : /[\\/]\.ssh[\\/]/i;
      if (dirsResolve(frag).some((abs) => re.test(abs))) { secretHit = false; return true; }
    }
  }
  return false;
}
function namesKeyAsWritten(tok, bare) {
  if (typeof tok !== 'string' || tok === '') return false;
  const key = KEY_PREFILTER_RE.test(tok);
  const sec = secretPrefilter(tok);
  if (!key && !sec) return (bare === true && patternNamesProtected(tok)) || identityInDirs(tok) || credentialsInDirs(tok) || dotRootNamesProtected(tok);
  const frags = wordFragments(tok);
  if (tok.includes('[=')) frags.push(...tok.split(/[\s"'`();,<>]+/));
  for (const frag of frags) {
    if (frag === '') continue;
    const colon = frag.lastIndexOf(':');
    const tail = colon === -1 ? null : frag.slice(colon + 1);
    if (key && (fragmentNamesKey(frag) || (tail !== null && fragmentNamesKey(tail)))) { secretHit = false; return true; }
    if (sec && (fragmentNamesSecret(frag) || (tail !== null && fragmentNamesSecret(tail)))) { secretHit = true; return true; }
  }
  // K45: the resolved path too (`~/.aws/./credentials`, an identity's name beside a protected word).
  if (identityInDirs(tok) || credentialsInDirs(tok)) return true;
  // K43: a pattern word holding `.ssh` / `.aws` / `id_` takes the pattern tests too (`~/.ssh*/*` selects `.ssh`).
  return key && bare === true && patternNamesProtected(tok);
}

// GSD #5883 reads a `\` in a regex-shaped Bash word (one holding `|`, `*` or `?`) as an escape, not a
// path separator. The key class keeps `\` a separator in every word, and namesKey splits a word with
// whitespace into fragments itself, so an operand here is checked at least as strictly as GSD checks it.
function namesKeyOperand(tok, bare) {
  return namesKey(tok, bare);
}

// ---------------------------------------------------------------------------
// Configured secret files (dhx addition, 2026-10-08 — see header)
// ---------------------------------------------------------------------------

// Set by namesKey when the configured-secret class (not the key class) matched.
let secretHit = false;

// Names too generic to protect everywhere, should one sit in a secret dir.
const SECRET_NAME_IGNORE = new Set(['.gitkeep', '.keep', '.gitignore', 'README', 'README.md', 'readme.md']);
const RUN_SECRETS_RE = /^\/run\/secrets(?:\/|$)/;

// { roots, files, names }: absolute secret dirs and files, and every protected basename —
// the dirs' entry NAMES (readdir, never a read of a file) plus each file's basename. An absent
// dir still protects its path. Names stay case-sensitive.
let _secretInv = null;
function secretInventory() {
  if (_secretInv) return _secretInv;
  const { secretDirs, secretFiles } = guardConfig();
  const roots = [];
  const files = [];
  const names = new Set();
  const byRoot = new Map();
  for (const d of secretDirs) {
    const abs = path.resolve(expandHome(d));
    roots.push(abs);
    let entries = [];
    try { entries = fs.readdirSync(abs); } catch { entries = []; }
    byRoot.set(abs, entries.filter((n) => !SECRET_NAME_IGNORE.has(n)));
    for (const n of entries) if (!SECRET_NAME_IGNORE.has(n)) names.add(n);
  }
  for (const f of secretFiles) {
    const abs = path.resolve(expandHome(f));
    files.push(abs);
    const b = path.basename(abs);
    if (b && !SECRET_NAME_IGNORE.has(b)) names.add(b);
  }
  _secretInv = { roots, files, names, byRoot };
  return _secretInv;
}

// Cheap gate (case-insensitive superset): text naming none of the protected words is never
// parsed for this class.
let _secretRe;
function secretPrefilter(s) {
  if (_secretRe === undefined) {
    const inv = secretInventory();
    const words = new Set(['/run/secrets']);
    for (const n of inv.names) words.add(n);
    for (const r of inv.roots) words.add(path.basename(r));
    for (const f of inv.files) words.add(path.basename(f));
    const esc = [...words].filter((w) => w !== '').map((w) => w.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'));
    _secretRe = new RegExp(esc.join('|'), 'i');
  }
  return _secretRe.test(s);
}

// The gate's word tests (K21: split out of bashPrefilterText so each brace alternative takes them too).
function gateWords(command) {
  return BASH_PREFILTER_RE.test(command) || secretPrefilter(command) || cwdGate(command) || patternGate(command);
}
function bashPrefilterText(command) {
  return gateWords(command) || braceGate(command);
}
// bash removes quotes before it opens a file, so the gate also reads the text with the quoting characters gone
// (K19): a backslash-newline, a `$` opening a quote, and every `'`, `"` and `\` (`.a""ws`, `.s\sh`, `i$''d_`).
// The raw text is tested first, so this only admits more calls to the analyzer.
const GATE_QUOTING_RE = /\\\n|\$(?=['"])|['"\\]/g;
function quoteGate(command) {
  if (bashPrefilterText(command)) return true;
  if (credentialsLeafGate(command)) return true;
  if (!/['"\\]/.test(command)) return false;
  return bashPrefilterText(command.replace(GATE_QUOTING_RE, ''));
}
// A command substitution at the gate (K22): bash replaces `$( … )` and a backtick span by their output, so
// one that outputs nothing (`$()`, `$(true)`, an empty backtick pair) joins the text around it (`~/.a$()ws`). The
// text with every such span removed: a `$( … )` ends where the tokenizer's findParenClose ends it (a quoted `)`
// or a `case` pattern inside does not end it), a backtick span at the next unescaped backtick, and a backslash
// escapes the character after it. null when no span was removed.
function gateSubsRemoved(text) {
  let out = '';
  let from = 0;
  let cut = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (c === '\\') { i++; continue; }
    let end = -1;
    if (c === '`') {
      end = i + 1;
      while (end < text.length && text[end] !== '`') end += text[end] === '\\' ? 2 : 1;
    } else if (c === '$' && text[i + 1] === '(') end = findParenClose(text, i + 2);
    if (end === -1) continue;
    out += text.slice(from, i);
    from = end + 1;
    i = end;
    cut = true;
  }
  return cut ? out + text.slice(from) : null;
}
// The gate's third text: the command with its substitutions removed, then its quoting characters (K19's). Only
// admits more calls; a span the tokenizer cannot read within its budget or stack admits the call to the analyzer.
function substitutionGate(command) {
  if (!command.includes('$(') && !command.includes('`')) return false;
  let bare;
  try { bare = gateSubsRemoved(command); } catch (e) {
    if (e === SCAN_BUDGET_SPENT || e instanceof RangeError) return true;
    throw e;
  }
  return bare !== null && bashPrefilterText(bare.replace(GATE_QUOTING_RE, ''));
}
function bashPrefilter(command) {
  return quoteGate(command) || substitutionGate(command);
}

function secretGlobSelectsName(alt) {
  if (alt === '' || /^[*?]+$/.test(alt)) return false;
  let re;
  try { re = globAltToRegex(alt); } catch { return true; }
  for (const n of secretInventory().names) if (re.test(n) || re.test(n.toLowerCase())) return true;
  return false;
}

// One path-shaped fragment: a protected basename, a glob selecting one, a path resolving into
// a listed dir or onto a listed file, or /run/secrets[/…].
function fragmentNamesSecret(frag) {
  const f = frag.replace(/[\\/]+$/, '');
  if (f === '') return false;
  if (RUN_SECRETS_RE.test(f)) return true;
  const inv = secretInventory();
  const base = normalizeWindowsBasename(lastSegment(f));
  if (base === '') return false;
  if (/[*?[]/.test(base)) {
    const alts = expandBraces(base) || [base];
    if (alts.some(secretGlobSelectsName)) return true;
  } else if (inv.names.has(base)) return true;
  if (f.includes('$') || f.includes('`')) return false;
  return dirsSelectSecret(f);
}

// ---------------------------------------------------------------------------
// Pattern words and the directory set (dhx, 2026-11-24 — see header; vendor transform K17)
// ---------------------------------------------------------------------------

// Directories the command may be in: the payload cwd, then each literal `cd` / `pushd` target (stepDirs),
// in order and never removed (a subshell's cd stays: a false deny, never a miss). Reset per Bash call.
const MAX_CD_DIRS = 32;
let cdDirs = null;
function dirsNow() { return dirsAll().filter((d) => d[0] !== UNKNOWN_HEAD); }
// AN UNKNOWN HEAD IN THE DIRECTORY SET (K28, operator ruling 2026-11-25: the unknown-cwd marker). A cd target whose
// head no rule shows leaves an entry: UNKNOWN_HEAD, then its literal tail's components `/`-joined (a component of a
// word bash does not pathname-expand stored with its pattern characters escaped). dirsNow() holds the real
// directories only; a relative cd or read word is also tail-matched from each head (joinTail, tailEnds, unknownPaths).
const UNKNOWN_HEAD = '\0';
function dirsAll() { return cdDirs || [hookCwd]; }
function unknownTails() {
  const out = [];
  for (const d of dirsAll()) if (d[0] === UNKNOWN_HEAD) out.push(d.slice(1).split('/').filter((c) => c !== ''));
  return out;
}
function addUnknownHead(comps) {
  const all = dirsAll();
  const m = UNKNOWN_HEAD + comps.join('/');
  if (!all.includes(m) && all.length < MAX_CD_DIRS) cdDirs = [...all, m];
}
// `parts` after the components `base`: `.` and empty dropped, `..` taking back the last one (with none left, the
// unknown head absorbs it); a part of a word bash does not pathname-expand (`bare` false) holding a pattern character
// is escaped, so it matches only itself.
function joinTail(base, parts, bare) {
  const out = [...base];
  for (const c of parts) {
    if (c === '' || c === '.') continue;
    if (c === '..') out.pop();
    else out.push(!bare && /[*?[\]]/.test(c) ? c.replace(/[*?[\]\\]/g, '\\$&') : c);
  }
  return out;
}
// Every secret dir and ~/.ssh / ~/.aws whose path ENDS with the components `comps`, each matched as a pattern
// component (an escaped one is literal): K26's tail match, shared with K28's relative cd from a head.
function tailEnds(comps) {
  if (!comps.length) return [];
  const out = [];
  for (const r of [...secretInventory().roots, path.join(os.homedir(), '.ssh'), path.join(os.homedir(), '.aws')]) {
    const cs = r.split('/').filter((c) => c !== '');
    if (cs.length < comps.length) continue;
    if (componentsMatch(comps, cs.slice(cs.length - comps.length))) out.push({ text: r, globBare: false });
  }
  return out;
}
// The absolute paths a relative word `f` names from each unknown head in the set: from each proper ancestor of a
// secret dir, a secret file, ~/.ssh or ~/.aws down which the combined tail (the head's components, then the word's)
// runs, with at least one component on that path more than a bare `*` / `?` run or (K35) two or more components on it
// (a lone bare run names no directory, as the name test anywhere leaves it). [] for an absolute word or a set with no
// head.
function unknownPaths(f) {
  const tails = unknownTails();
  if (!tails.length || typeof f !== 'string' || f === '') return [];
  const e = expandHome(f);
  if (path.isAbsolute(e)) return [];
  const inv = secretInventory();
  const targets = [...inv.roots, ...inv.files, path.join(os.homedir(), '.ssh'), path.join(os.homedir(), '.aws')];
  const out = new Set();
  for (const m of tails) {
    const cs = joinTail(m, e.split('/'), true);
    if (!cs.length) continue;
    for (const tgt of targets) {
      const ts = tgt.split('/').filter((c) => c !== '');
      for (let k = 0; k < ts.length; k++) {
        const on = cs.slice(0, ts.length - k);
        // K35: a lone bare run names no directory; two or more bare-run components (`*/*/*`) are read.
        if ((on.length < 2 && on.every((c) => /^[*?]+$/.test(c))) || !componentsMatch(on, ts.slice(k, k + on.length))) continue;
        out.add('/' + [...ts.slice(0, k), ...cs].join('/'));
      }
    }
  }
  return [...out];
}
// The absolute paths a word names: resolved against every directory in the set, then from each unknown head.
function dirsResolve(f) {
  const out = dirsNow().map((d) => path.resolve(d, expandHome(f)));
  for (const p of unknownPaths(f)) out.push(p);
  return out;
}

// A word's fragments as the name tests read them, cut at `sep` everywhere except inside a bracket expression
// bash reads (dhx/lib/bash-bracket.js parseBracket): in bash `=` and `,` are ordinary word characters, and the
// metacharacters `;` `(` `)` `<` `>` and blanks can reach a word only quoted, where inside `[…]` they are literal
// members, so no character in a bracket ever ends the pattern (`k[e=]y`, `k[e,]y`, `k["e;"]y` are one glob each,
// close round 2). A bracket the parser cannot read (an equivalence class, an unknown class name) keeps the rest of
// the word whole, so the glob test's own throw denies. Only `[` positions before the word's last `]` are parsed.
function splitOutsideBrackets(tok, sep) {
  const cps = Array.from(tok);
  let lastClose = -1;
  for (let k = cps.length - 1; k >= 0; k--) if (cps[k] === ']') { lastClose = k; break; }
  const out = [];
  let cur = '';
  for (let i = 0; i < cps.length; i++) {
    const ch = cps[i];
    if (ch === '[' && i < lastClose) {
      let b;
      try { b = parseBracket(cps, i); } catch { cur += cps.slice(i).join(''); break; }
      if (b !== null) { cur += cps.slice(i, b.end).join(''); i = b.end - 1; continue; }
    }
    if (sep.test(ch)) { if (cur !== '') out.push(cur); cur = ''; continue; }
    cur += ch;
  }
  if (cur !== '') out.push(cur);
  return out;
}
// The fragments namesKey and its siblings test: the plain split, plus, for a word holding a bracket, the
// bracket-aware one (a union: the plain fragments still deny what they denied).
const FRAG_SEP_RE = /[\s"'`()=;,<>]/;
function wordFragments(tok) {
  const frags = tok.split(/[\s"'`()=;,<>]+/);
  if (tok.includes('[') && tok.includes(']')) frags.push(...splitOutsideBrackets(tok, FRAG_SEP_RE));
  return frags;
}

// A lower bound on the characters a pattern consumes, in one linear pass: every character outside the span
// from its first `[` to its last `]` that is not a `*` (an escape counts its escaped character only), and
// one for that span. A pattern consuming more characters than a name has cannot match it, so the
// translator (quadratic on a long run of unclosed `[`) is never asked: a 90,000-character `a[a[…` is
// answered here at once.
function patternAtomsAtLeast(alt) {
  const f = alt.indexOf('[');
  const l = alt.lastIndexOf(']');
  const span = f !== -1 && l > f;
  let n = span ? 1 : 0;
  for (let i = 0; i < alt.length; i++) {
    if (span && i >= f && i <= l) continue;
    const ch = alt[i];
    if (ch === '*') continue;
    if (ch === '\\' && i + 1 < alt.length) { i++; n++; continue; }
    n++;
  }
  return n;
}
let _longestName = 0;
function longestProtectedName() {
  if (_longestName === 0) {
    const inv = secretInventory();
    const all = [...inv.names, ...keyProbes(), ...inv.roots.map((r) => path.basename(r)), '.ssh', '.aws', 'run', 'secrets'];
    _longestName = Math.max(...all.map((n) => n.length));
  }
  return _longestName;
}

// The name test anywhere for a pattern word with no protected word in it: the pattern selects a protected
// name (a bare `*` / `?` run is left to the directory tests, as secretGlobSelectsName leaves it).
function patternSelectsSecretName(alt) {
  if (alt === '' || /^[*?]+$/.test(alt) || patternAtomsAtLeast(alt) > longestProtectedName()) return false;
  let re;
  try { re = globAltToRegex(alt, false); } catch { return true; }
  for (const n of secretInventory().names) if (re.test(n) || re.test(n.toLowerCase())) return true;
  return false;
}
function patternSelectsKeyName(alt) {
  if (alt === '' || /^[*?]+$/.test(alt) || patternAtomsAtLeast(alt) > longestProtectedName()) return false;
  let res;
  try { res = [globAltToRegex(alt, true), globAltToRegex(foldCase(alt))]; } catch { return true; }
  return keyProbes().some((p) => res.some((re) => re.test(p)));
}

// Path components of a pattern against a protected path's: literal ones equal, pattern ones matched.
function componentsMatch(ps, cs) {
  for (let i = 0; i < cs.length; i++) {
    if (!/[*?[]/.test(ps[i])) { if (ps[i] !== cs[i]) return false; continue; }
    if (patternAtomsAtLeast(ps[i]) > cs[i].length) return false;
    let re;
    try { re = globAltToRegex(ps[i]); } catch { return true; }
    if (!re.test(cs[i])) return false;
  }
  return true;
}

// An absolute pattern path selects a secret file, an entry of a secret dir, or a path in or under a secret
// dir or /run/secrets.
function pathPatternSelectsSecret(pat) {
  const inv = secretInventory();
  const ps = pat.split('/');
  const leaves = [...inv.files];
  for (const [r, names] of inv.byRoot) for (const n of names) leaves.push(r + '/' + n);
  if (leaves.some((c) => { const cs = c.split('/'); return cs.length === ps.length && componentsMatch(ps, cs); })) return true;
  return [...inv.roots, '/run/secrets'].some((r) => { const cs = r.split('/'); return ps.length >= cs.length && componentsMatch(ps, cs); });
}

// The path test against every directory in the set: a literal path into a secret dir or onto a secret file,
// or a pattern path selecting one.
function dirsSelectSecret(f) {
  const inv = secretInventory();
  for (const abs of dirsResolve(f)) {
    if (/[*?[]/.test(abs)) {
      if ((expandBraces(abs) || [abs]).some(pathPatternSelectsSecret)) return true;
      continue;
    }
    if (inv.files.includes(abs) || inv.roots.some((r) => abs === r || abs.startsWith(r + '/'))) return true;
  }
  return false;
}

// A RECURSIVE READ OF `.` (K33). A word made only of `.` / `..` components (`.`, `./`, `..`, `../..`) holds no
// protected word, so the name tests never read it; the directory it resolves to, from every directory in the set (and
// each unknown head's tail), is judged as a written directory is: inside a secret dir or /run/secrets reads the dir,
// and a whole `.ssh` / `.aws` directory reads every key in it (the key class).
// The word reduces to its count of `..` components, and the verdict is kept per directory set (the set is a new
// array at every step), so a command repeating dot words resolves each spelling once (review round 1: 100,000 `.`
// words after 31 unknown heads took 5.7 s uncached, past Claude Code's hook timeout).
const DOT_ROOT_RE = /^\.\.?(?:\/+\.\.?)*\/*$/;
let _dotRootFor;
let _dotRoot = new Map();
function dotRootNamesProtected(tok) {
  if (typeof tok !== 'string' || !DOT_ROOT_RE.test(tok)) return false;
  const set = cdDirs || hookCwd;
  if (set !== _dotRootFor) { _dotRootFor = set; _dotRoot = new Map(); }
  const up = tok.split('/').filter((c) => c === '..').length;
  let hit = _dotRoot.get(up);
  if (hit === undefined) {
    const inv = secretInventory();
    hit = 0;
    for (const abs of dirsResolve(up === 0 ? '.' : Array(up).fill('..').join('/'))) {
      if (RUN_SECRETS_RE.test(abs) || inv.roots.some((r) => abs === r || abs.startsWith(r + '/'))) { hit = 1; break; }
      // The key class: the whole `.ssh` / `.aws` directory, as fragmentNamesKey reads one written (K33 key arm).
      if (/[\\/]\.(?:ssh|aws)$/i.test(abs)) hit = 2;
    }
    _dotRoot.set(up, hit);
  }
  if (hit === 0) return false;
  secretHit = hit === 1;
  return true;
}

// The AWS credentials file through a pattern (K23). Does the pattern `p` select the name `name`? Both of bash's
// readings, as the key globs take them (a name on disk in any letter case, and nocaseglob's folded pattern). A
// name opening with `.` is matched only by a pattern opening with a `.` (or a bracket, taken as possibly holding
// one): bash matches a leading dot only explicitly, unless the command turns dotglob on (GLOBIGNORE does too).
function patternSelectsName(p, name) {
  if (!/[*?[]/.test(p)) return p.toLowerCase() === name;
  if (name[0] === '.' && p[0] !== '.' && p[0] !== '[' && !p.startsWith('\\.') && !/dotglob|GLOBIGNORE/.test(bashCommandText)) return false;
  if (patternAtomsAtLeast(p) > name.length) return false;
  let res;
  try { res = [globAltToRegex(p, true), globAltToRegex(foldCase(p))]; } catch { return true; }
  return res.some((re) => re.test(name));
}
// A resolved pattern path whose directory component selects `.aws` or `.ssh` (`~/.a?s/credentials`, `~/.a*/cred*`,
// `~/.s?h/*`): judged as the literal path with that component written so. A last component selecting either is the
// whole directory (`grep -r x ~/.s?h`), as the literal name is. A component that selects every dot-name of that
// length (`.*`, `.??*`, `.[!.]*`, the idioms for all dotfiles) selects them by wildcards alone, as a bare `*` selects
// a key: it is not taken as the whole directory, nor as the directory over a bare `*` / `?` leaf (`.*/*`).
function dotWildcardOnly(p) {
  return patternSelectsName(p, '.qqq');
}
function keyDirPatternSelects(abs) {
  for (const a of expandBraces(abs) || [abs]) {
    const ps = a.split('/');
    const n = ps.length;
    const last = ps[n - 1];
    if (/[*?[]/.test(last) && (patternSelectsName(last, '.ssh') || patternSelectsName(last, '.aws')) && !dotWildcardOnly(last)) return true;
    if (n < 2 || (/^[*?]+$/.test(ps[n - 1]) && dotWildcardOnly(ps[n - 2]))) continue;
    for (const dir of ['.aws', '.ssh']) {
      if (/[*?[]/.test(ps[n - 2]) && patternSelectsName(ps[n - 2], dir) && fragmentNamesKey([...ps.slice(0, n - 2), dir, ps[n - 1]].join('/'))) return true;
    }
  }
  return false;
}
// A literal word naming `credentials` that resolves, against the payload cwd or a cd target, to `.aws/credentials`
// (`cd ~/.aws && cat credentials`).
function credentialsInDirs(tok) {
  if (!/credentials/i.test(tok) || tok.includes('$') || tok.includes('`')) return false;
  for (const frag of tok.split(/[\s"'`()=;,<>]+/)) {
    if (!/credentials$/i.test(frag)) continue;
    for (const abs of dirsResolve(frag)) {
      if (/(^|[\\/])\.aws[\\/]credentials$/i.test(abs)) { secretHit = false; return true; }
    }
  }
  return false;
}
// A word whose last component is `credentials` (or a bare pattern selecting it) and whose directory component is
// built by a command substitution (`"$(ls -d ~/.a?s)"/credentials`): the substitution can print `.aws`, so the word
// is read as `.aws/credentials`. A substitution splicing anywhere from the start of that directory component to
// the start of the last one counts. A bare `*` / `?` leaf is not taken (`"$(…)"/*` stays the stated residual, as
// under `.ssh`). The text bash would see, substitutions written back, or null.
function subBuiltCredentials(w) {
  if (!w || !Array.isArray(w.subPos) || w.subPos.length === 0 || typeof w.text !== 'string') return null;
  const t = w.text;
  const k = t.lastIndexOf('/');
  const leaf = t.slice(k + 1);
  const sel = leaf.toLowerCase() === 'credentials'
    || (w.globBare === true && /[*?[]/.test(leaf) && !/^[*?]+$/.test(leaf) && patternSelectsName(leaf, 'credentials'));
  if (!sel) return null;
  const from = k <= 0 ? 0 : t.lastIndexOf('/', k - 1) + 1;
  if (!w.subPos.some((p) => p && p.at >= from && p.at <= k + 1)) return null;
  let shown = '';
  let at = 0;
  w.subPos.forEach((p, i) => { shown += t.slice(at, p.at) + '$(' + w.subs[i] + ')'; at = p.at; });
  return shown + t.slice(at);
}
// The gate's terms for the rules above that see no `.aws` in the text: a substitution's end followed by `/` and a
// component opening with `cred` or holding a pattern character (`"$(dirname "$f")"/credentials`), and a command
// naming dotglob or GLOBIGNORE that holds a pattern character (`*` then matches `.aws`).
const CRED_LEAF_GATE_RE = /[)`]["']*\/["']*(?:cred|[^\s"'\/;|&<>()]*[*?[])/i;
function credentialsLeafGate(command) {
  if (/dotglob|GLOBIGNORE/.test(command) && /[*?[]/.test(command)) return true;
  return (command.includes('$(') || command.includes('`')) && CRED_LEAF_GATE_RE.test(command);
}

// A word bash expands that holds no protected word: the directory tests first (a pattern inside a secret
// dir reports as a secret; a key glob under .ssh / .aws as a key), then the name test anywhere. Fragments split as namesKey splits them, the part after a `:` too.
// K42: the fragments patternNamesProtected tests: wordFragments' cuts less whitespace. Its word is one shell word
// bash pathname-expands, whose whitespace bash kept inside it (escaped or quoted), so `draft\ leaf*` is the one
// pattern `draft leaf*`, never `draft` and `leaf*`; the cuts at `=`, quotes, parentheses, `;`, `,`, `<` and `>`
// stay (`--env-file=secret*`).
const PATTERN_FRAG_SEP_RE = /["'`()=;,<>]/;
function patternFragments(tok) {
  const frags = tok.split(/["'`()=;,<>]+/);
  if (tok.includes('[') && tok.includes(']')) frags.push(...splitOutsideBrackets(tok, PATTERN_FRAG_SEP_RE));
  return frags;
}
function patternNamesProtected(tok) {
  for (const whole of patternFragments(tok)) {
    if (whole === '') continue;
    const colon = whole.lastIndexOf(':');
    for (const frag of colon === -1 ? [whole] : [whole, whole.slice(colon + 1)]) {
      const f = frag.replace(/[\\/]+$/, '');
      if (f === '' || !/[*?[]/.test(f)) continue;
      if (!f.includes('$') && !f.includes('`')) {
        if (dirsSelectSecret(f)) { secretHit = true; return true; }
        for (const abs of dirsResolve(f)) {
          if (/[\\/]\.(?:ssh|aws)[\\/]/i.test(abs) && fragmentNamesKey(abs)) { secretHit = false; return true; }
          if (keyDirPatternSelects(abs)) { secretHit = false; return true; }
        }
      }
      const base = normalizeWindowsBasename(lastSegment(f));
      if (!/[*?[]/.test(base)) continue;
      const alts = expandBraces(base) || [base];
      if (alts.some(patternSelectsSecretName)) { secretHit = true; return true; }
      if (alts.some(patternSelectsKeyName)) { secretHit = false; return true; }
    }
  }
  return false;
}

// CD FORMS (K34). An unquoted `$IFS` / `${IFS}` reference splits its word where it stands (`cd${IFS}..` runs `cd ..`):
// the segment's words are split there before the command is resolved. Whatever IFS holds, its expansion is made of IFS
// characters, so a reference splits (an empty IFS joins: a false deny only). A word whose only expansions are quoted
// (`expBare` false) is never split.
const IFS_REF_RE = /\$\{IFS\}|\$IFS(?![A-Za-z0-9_])/;
// IFS EXPANSIONS (K37). Every parameter expansion of IFS (`$IFS`, `${IFS}`, an operator form: `${IFS:0:1}`,
// `${IFS%??}`) and of a variable the text assigns from one (`a=$IFS; cd$a..`; chains followed, at most 16 names) expands
// to IFS characters, so unquoted it splits its word (K34 read `$IFS` / `${IFS}` only). The names are read from the text,
// order-blind; `${#IFS}` / `${!IFS}` are not IFS characters and are not read.
const IFS_VAR_ASSIGN_RE = /(?:^|[^\w$])([A-Za-z_]\w*)=["]?\$\{?([A-Za-z_]\w*)/g;
function ifsNames(text) {
  const names = new Set(['IFS']);
  if (typeof text !== 'string' || !text.includes('IFS')) return names;
  const pairs = [];
  IFS_VAR_ASSIGN_RE.lastIndex = 0;
  let m;
  while (pairs.length < 256 && (m = IFS_VAR_ASSIGN_RE.exec(text)) !== null) pairs.push([m[1], m[2]]);
  for (let grew = true; grew && names.size < 16;) {
    grew = false;
    for (const [n, v] of pairs) if (names.size < 16 && names.has(v) && !names.has(n)) { names.add(n); grew = true; }
  }
  return names;
}
// The [start, end) of each expansion of a name in `names` in `text` (a `${…}` to its matching brace); at most 256.
function ifsRefRanges(text, names) {
  const out = [];
  if (typeof text !== 'string') return out;
  for (let i = text.indexOf('$'); i !== -1 && out.length < 256; i = text.indexOf('$', i + 1)) {
    const braced = text[i + 1] === '{';
    const j = braced ? i + 2 : i + 1;
    let k = j;
    while (k < text.length && /\w/.test(text[k])) k++;
    const name = text.slice(j, k);
    if (!/^[A-Za-z_]/.test(name) || !names.has(name)) continue;
    if (!braced) { out.push([i, k]); i = k - 1; continue; }
    let depth = 1;
    let e = k;
    for (; e < text.length && depth > 0; e++) { if (text[e] === '{') depth++; else if (text[e] === '}') depth--; }
    // An unclosed `${` runs to the end (bash refuses the text); scanning on would make each later `$` rescan it.
    if (depth !== 0) break;
    out.push([i, e]);
    i = e - 1;
  }
  return out;
}
// The text with each such expansion a blank (the gate's reading of an unquoted one).
function ifsBlank(text) {
  let out = '';
  let from = 0;
  for (const [a, e] of ifsRefRanges(text, ifsNames(text))) { out += text.slice(from, a) + ' '; from = e; }
  return out + text.slice(from);
}
let _ifsNamesFor = null;
let _ifsNames = new Set(['IFS']);
function ifsNamesNow() {
  if (_ifsNamesFor !== bashCommandText) { _ifsNames = ifsNames(bashCommandText); _ifsNamesFor = bashCommandText; }
  return _ifsNames;
}
// K37: any expansion of IFS, or of a name the text assigns from one, splits.
function ifsSplits(w) { return w.expBare === true && w.text.includes('$') && ifsRefRanges(w.text, ifsNamesNow()).length > 0; }
function ifsSplitWords(words) {
  const out = [];
  for (const w of words) {
    if (!ifsSplits(w)) { out.push(w); continue; }
    const subs = Array.isArray(w.subs) ? w.subs : [];
    const subPos = Array.isArray(w.subPos) ? w.subPos : [];
    // Each substitution goes with the piece its splice position falls in (positions ascend: one pass over them).
    let k = 0;
    const piece = (a, b) => {
      const idx = [];
      while (k < subPos.length && (!subPos[k] || subPos[k].at < a)) k++;
      while (k < subPos.length && subPos[k] && subPos[k].at <= b) idx.push(k++);
      if (b <= a && idx.length === 0) return;
      out.push({ ...w, text: w.text.slice(a, b), subs: idx.map((i) => subs[i]), subPos: idx.map((i) => ({ ...subPos[i], at: subPos[i].at - a })) });
    };
    let from = 0;
    for (const [a, e] of ifsRefRanges(w.text, ifsNamesNow())) { piece(from, a); from = e; }
    piece(from, w.text.length);
  }
  return out;
}
// DIRECTORY ASSIGNMENTS (K34 HOME; K35 OLDPWD and CDPATH, operator picks 2026-11-27). Every `HOME=`, `OLDPWD=` and
// `CDPATH=` word in a text this call scans is kept as a value word, order-blind and taken together as K26's assignments
// are: a cd with no target or to a `~` head also steps to each HOME value, `cd -` to each OLDPWD value, and a relative
// target (not `/`, `.` or `..` led) through each CDPATH entry (an empty entry is `.`). A value nothing shows is K28's
// unknown head.
let _homeFor = null;
let _homes = [];
let _oldpwds = [];
let _cdpaths = [];
function assignedValue(t, n) {
  return { text: t.text.slice(n), subs: Array.isArray(t.subs) ? t.subs : [],
    subPos: Array.isArray(t.subPos) ? t.subPos.map((p) => ({ ...p, at: p.at - n })) : [] };
}
// A CDPATH value's entries (split at `:`), each with the substitutions spliced into it; at most MAX_CD_DIRS.
function cdpathEntries(v) {
  const out = [];
  let a = 0;
  for (let i = 0; i <= v.text.length && out.length < MAX_CD_DIRS; i++) {
    if (i < v.text.length && v.text[i] !== ':') continue;
    const idx = [];
    for (let k = 0; k < v.subPos.length; k++) if (v.subPos[k] && v.subPos[k].at >= a && v.subPos[k].at <= i) idx.push(k);
    const text = v.text.slice(a, i);
    out.push(text === '' && !idx.length ? { text: '.', subs: [], subPos: [] }
      : { text, subs: idx.map((k) => v.subs[k]), subPos: idx.map((k) => ({ ...v.subPos[k], at: v.subPos[k].at - a })) });
    a = i + 1;
  }
  return out;
}
function addValue(list, v) {
  const key = JSON.stringify([v.text, v.subs, v.subPos]);
  if (list.length < MAX_CD_DIRS && !list.some((h) => JSON.stringify([h.text, h.subs, h.subPos]) === key)) list.push(v);
}
function noteDirAssignments(tokens) {
  if (_homeFor !== bashCommandText) {
    _homes = []; _oldpwds = []; _cdpaths = []; _homeFor = bashCommandText;
    _dirBase = { OLDPWD: [], CDPATH: [] }; _dirApp = { OLDPWD: [], CDPATH: [] };
  }
  for (let i = 0; i < tokens.length; i++) {
    const t = tokens[i];
    if (t.kind !== 'word' || typeof t.text !== 'string') continue;
    // K37: `printf -v OLDPWD|CDPATH …` assigns too.
    if (t.text === 'printf') { const p = printfVAssign(tokens, i); if (p !== null) noteDirValue(p.name, p.value, false); continue; }
    const m = /^(HOME|OLDPWD|CDPATH)(\+?)=/.exec(t.text);
    if (m === null) continue;
    const v = assignedValue(t, m[0].length);
    if (m[1] === 'HOME') { if (m[2] === '' && (v.text !== '' || v.subs.length)) addValue(_homes, v); continue; }
    // K37: an OLDPWD or CDPATH value, `+=` an append.
    noteDirValue(m[1], v, m[2] === '+');
  }
}
// The steps are a function of the set, the step's tag, the reading and the assignments read so far, so each result is
// memoised on those: without it 20,000 bare `cd`s under 32 `HOME=$x/…` values took 29 s, past the hook's 5 s timeout
// (where its onFailure: block refuses the call). A hit sets the set to the memoised result (a wrapper's step may have
// put an earlier set back since). A value's own `~`, `$HOME`, `-` or relative name is read as bash had it before the
// assignment, so a step under a value never takes these steps again (`HOME=$HOME` recursed into a stack overflow, a
// command-too-complex refusal, on 20 corpus calls).
let _homeMemo = { text: null, m: new Map() };
let _homeStepping = false;
function memoSteps(tag, values, make, reading) {
  if (_homeStepping || _homeFor !== bashCommandText || !values.length) return;
  if (_homeMemo.text !== bashCommandText) _homeMemo = { text: bashCommandText, m: new Map() };
  const key = JSON.stringify([tag, _homes.length, _oldpwds.length, _cdpaths.length,
    _assignFor === bashCommandText ? _assigns.size : -1, String(reading), dirsAll()]);
  const hit = _homeMemo.m.get(key);
  if (hit !== undefined) { cdDirs = hit; return; }
  _homeStepping = true;
  try {
    for (const v of values) stepDirTo(make(v), reading, undefined, true);
  } finally { _homeStepping = false; }
  if (_homeMemo.m.size < 4096) _homeMemo.m.set(key, dirsAll());
}
function homeSteps(w, reading) {
  if (w !== null && w.text !== '~' && !w.text.startsWith('~/')) return;
  const rest = w === null ? '' : w.text.slice(1);
  const glob = w !== null && w.globBare === true;
  memoSteps(['home', rest, glob], _homes, (h) => ({ text: h.text + rest, subs: h.subs, subPos: h.subPos, globBare: glob }), reading);
}
// K37: the `{name}` words written against a redirection operator in a text (`{fd}>`, `{fd}<`), memoised per text: one
// pass, where a search per word made 50,000 such words take 8 s.
let _namedFdFor = null;
let _namedFds = new Set();
function namedFdWords(text) {
  if (_namedFdFor !== text) {
    _namedFds = new Set();
    for (const m of text.matchAll(/\{[A-Za-z_]\w*\}(?=[<>])/g)) _namedFds.add(m[0]);
    _namedFdFor = text;
  }
  return _namedFds;
}
// K37: a cd to `$OLDPWD` / `${OLDPWD}` / `~-`, with a literal rest, also steps to each value an OLDPWD assignment in
// the call gives, as `cd -` does (K24's reading, each directory in the set, still stands beside it).
const OLDPWD_REF_RE = /^(?:\$OLDPWD(?![A-Za-z0-9_])|\$\{OLDPWD\}|~-(?=\/|$))/;
function oldpwdRefSteps(w, reading) {
  if (w === null) return;
  const m = OLDPWD_REF_RE.exec(w.text);
  if (m === null) return;
  const rest = w.text.slice(m[0].length);
  if (rest.includes('$') || rest.includes('`') || (w.subs && w.subs.length)) return;
  const glob = w.globBare === true;
  memoSteps(['oldpwdref', rest, glob], _oldpwds, (v) => ({ text: v.text + rest, subs: v.subs, subPos: v.subPos, globBare: glob }), reading);
}
// K37: `NAME+=v` and `printf -v NAME …` on OLDPWD and CDPATH. An append gives v (appended to an empty value), the
// inherited value then v (`${NAME}v`: K28's unknown head) and each value an `=` word gives then v, order-blind as the
// `=` values are; a printf value is its format when that holds no `%`, its operands joined under a lone `%s`, else a
// value nothing shows. HOME's appends stay unread (K34 W2's decline).
let _dirBase = { OLDPWD: [], CDPATH: [] };
let _dirApp = { OLDPWD: [], CDPATH: [] };
function pushNewValue(list, v) {
  const key = JSON.stringify([v.text, v.subs, v.subPos]);
  if (list.length >= MAX_CD_DIRS || list.some((h) => JSON.stringify([h.text, h.subs, h.subPos]) === key)) return false;
  list.push(v);
  return true;
}
function concatValues(u, a) {
  return { text: u.text + a.text, subs: [...u.subs, ...a.subs],
    subPos: [...u.subPos, ...a.subPos.map((p) => ({ ...p, at: p.at + u.text.length }))] };
}
function addDirValue(name, v) {
  if (name === 'CDPATH') { for (const e of cdpathEntries(v)) addValue(_cdpaths, e); return; }
  if (v.text === '' && !v.subs.length) return;
  addValue(_oldpwds, v);
}
function noteDirValue(name, v, append) {
  if (!append) {
    if (!pushNewValue(_dirBase[name], v)) return;
    addDirValue(name, v);
    for (const a of _dirApp[name]) addDirValue(name, concatValues(v, a));
    return;
  }
  if (!pushNewValue(_dirApp[name], v)) return;
  addDirValue(name, v);
  addDirValue(name, concatValues({ text: '${' + name + '}', subs: [], subPos: [] }, v));
  for (const u of _dirBase[name]) addDirValue(name, concatValues(u, v));
}
// `printf -v NAME FORMAT ARGS…` after tokens[i] (a `printf` word), NAME OLDPWD or CDPATH: { name, value }, else null.
function printfVAssign(tokens, i) {
  const ws = [];
  for (let k = i + 1; k < tokens.length && ws.length < 64; k++) {
    const t = tokens[k];
    if (t.kind === 'sep' || t.seg !== tokens[i].seg) break;
    if (t.kind === 'word') ws.push(t);
  }
  let name = null;
  let k = 0;
  for (; k < ws.length; k++) {
    const x = ws[k].text;
    if (x === '-v' && k + 1 < ws.length) { name = ws[++k].text; continue; }
    if (x.startsWith('-v') && x.length > 2) { name = x.slice(2); continue; }
    if (x === '--') k++;
    break;
  }
  if (name !== 'OLDPWD' && name !== 'CDPATH') return null;
  const lit = (w) => !w.text.includes('$') && !w.text.includes('`') && !w.text.includes('\\') && !(w.subs && w.subs.length);
  const fmt = ws[k];
  const args = ws.slice(k + 1);
  let text = null;
  if (fmt !== undefined && lit(fmt) && args.every(lit)) {
    if (!fmt.text.includes('%')) text = fmt.text;
    else if (fmt.text === '%s') text = args.map((w) => w.text).join('');
  }
  return { name, value: { text: text === null ? '${__dhx_printf_value}' : text, subs: [], subPos: [] } };
}
const CDPATH_SKIPS_RE = /^(?:\/|~|\.\.?(?:\/|$))/;
function cdpathSteps(w, reading) {
  if (w === null || w.text === '' || CDPATH_SKIPS_RE.test(w.text) || w.text.includes('$') || w.text.includes('`') || (w.subs && w.subs.length)) return;
  const glob = w.globBare === true;
  memoSteps(['cdpath', w.text, glob], _cdpaths, (e) => ({ text: (e.text.endsWith('/') ? e.text : e.text + '/') + w.text,
    subs: e.subs, subPos: e.subPos, globBare: glob }), reading);
}
// A `cd` / `pushd` step: its target, resolved against every directory in the set, joins it. A pattern target
// adds the secret dirs and .ssh / .aws it selects (and, since K34, stays as an unknown head holding its pattern
// path); a target holding an expansion adds each value K24 shows it holds; `-` adds each value an `OLDPWD=` word
// in the call assigns (K35), else nothing, and a pushd `+N` / `-N` nothing (the set keeps what it holds).
function stepDirs(operands, reading) {
  let w = null;
  for (const o of operands) {
    if (o.text === '--' || /^-[LPe@n]+$/.test(o.text) || /^[+-]\d+$/.test(o.text)) continue;
    w = o;
    break;
  }
  stepDirTo(w, reading);
}
// One step to word `w` (null: the home directory), as a cd to it takes. A target holding an expansion steps to
// each value heldDirTargets shows it holds (K24; `held`: a value, never expanded again).
function stepDirTo(w, reading, held, noHome) {
  // K35: `cd -` steps to each value an `OLDPWD=` word in the call assigns (an inherited OLDPWD is unknown: K24).
  if (w !== null && w.text === '-') {
    if (noHome !== true) memoSteps(['oldpwd'], _oldpwds, (v) => ({ text: v.text, subs: v.subs, subPos: v.subPos, globBare: false }), reading);
    return;
  }
  // K37: a target reading OLDPWD by name (`$OLDPWD`, `${OLDPWD}`, `~-`) also steps to each assigned value.
  if (noHome !== true) oldpwdRefSteps(w, reading);
  // K34: under a HOME assignment the call makes, a step with no target or to a `~` head also steps to each value.
  if (noHome !== true) homeSteps(w, reading);
  // K35: a relative target also steps through each entry of a `CDPATH=` word in the call.
  if (noHome !== true) cdpathSteps(w, reading);
  if (w !== null && Array.isArray(w.unknownTail)) { addUnknownHead(w.unknownTail); return; }
  if (w !== null && (w.text.includes('$') || w.text.includes('`') || (w.subs && w.subs.length))) {
    if (held !== true) for (const v of heldDirTargets(w, reading)) stepDirTo(v, reading, true);
    return;
  }
  const t = w === null || w.text === '~' ? os.homedir() : expandHome(w.text);
  const heads = unknownTails();
  const next = new Set(dirsAll());
  for (const d of dirsNow()) {
    if (next.size >= MAX_CD_DIRS) break;
    const abs = path.resolve(d, t);
    if (w !== null && w.globBare === true && /[*?[]/.test(abs)) {
      const cands = [...secretInventory().roots, path.join(os.homedir(), '.ssh'), path.join(os.homedir(), '.aws')];
      for (const r of cands) {
        const cs = r.split('/');
        if ((expandBraces(abs) || [abs]).some((a) => { const ps = a.split('/'); return ps.length === cs.length && componentsMatch(ps, cs); })) next.add(r);
      }
      // K34: a pattern target may name a directory above a secret dir (`cd ../doc?er && cat */*`), so it also stays
      // in the set as an unknown head holding the pattern path (its literal parts pin where it can stand).
      if (next.size < MAX_CD_DIRS) next.add(UNKNOWN_HEAD + joinTail(path.isAbsolute(t) ? [] : joinTail([], d.split('/'), false), t.split('/'), true).join('/'));
    } else next.add(abs);
  }
  // K28: from each unknown head, a relative target's combined tail joins the set as a head, and every secret dir,
  // ~/.ssh and ~/.aws it ends is stepped to (K26's tail match).
  if (w !== null && !path.isAbsolute(t)) {
    for (const m of heads) {
      const comps = joinTail(m, t.split('/'), w.globBare === true);
      for (const r of tailEnds(comps)) if (next.size < MAX_CD_DIRS) next.add(r.text);
      if (next.size < MAX_CD_DIRS) next.add(UNKNOWN_HEAD + comps.join('/'));
    }
  }
  cdDirs = [...next];
}

// A directory target held in a variable or built by a substitution (K24). The extraction the FILLED VALUES pass
// reads, one per call text (the pass and the directory step share it).
let _filledFor = null;
let _filledEx = null;
function filledExtraction(command) {
  if (_filledFor !== command) { _filledEx = extractCommands(command, { ...FILLED_OPTIONS }); _filledFor = command; }
  return _filledEx;
}
// The target word of a `cd` / `pushd` operand list, past its options (as stepDirs takes it), or null for none.
function cdTargetWord(operands) {
  for (const o of operands) {
    if (o.text === '--' || /^-[LPe@n]+$/.test(o.text) || /^[+-]\d+$/.test(o.text)) continue;
    return o;
  }
  return null;
}
// Every cd / pushd target the shared extractor fills in this call (a wrapper's directory option is read there
// as a cd), taken together: the step cannot tell which filled command a written target is, so it takes them all.
// K34: memoised per call text (it reads nothing else); the HOME steps ask it once per value per step.
let _filledDirsFor = null;
let _filledDirs = [];
function filledDirTargets() {
  if (typeof bashCommandText !== 'string' || !bashCommandText.includes('$')) return [];
  if (_filledDirsFor !== bashCommandText) { _filledDirs = filledDirTargetsOnce(); _filledDirsFor = bashCommandText; }
  return _filledDirs;
}
function filledDirTargetsOnce() {
  const out = [];
  for (const c of filledExtraction(bashCommandText).commands) {
    if (!Array.isArray(c.src) || !Array.isArray(c.words) || (c.words[0] !== 'cd' && c.words[0] !== 'pushd')) continue;
    const globs = new Set(c.globs || []);
    const w = cdTargetWord(c.words.slice(1).map((text, i) => ({ text, globBare: globs.has(i + 1) })));
    if (w === null || w.text === '' || w.text === '-' || w.text.includes('`')) continue;
    // A filled value still holding `$PWD` / `$OLDPWD` / `$HOME` (`d=$PWD/x; cd $d`) is read as the variable rule reads it.
    const v = w.text.includes('$') ? dirVarTarget(w) : w;
    if (v !== null) out.push(v);
  }
  return out;
}
// The words a substitution's command can print as a directory: a name producer's operands (producedKeyName's
// set), `.` for `pwd` (the directory the command stands in), or null when its output is unknown.
function substitutionDirs(sub, reading) {
  const words = [];
  for (const t of tokenizeCharged(sub, reading).tokens) {
    if (t.kind === 'sep') break;
    if (t.kind === 'word') words.push(t);
  }
  const cmd = resolveCommand(words);
  if (!cmd) return null;
  if (cmd.base === 'pwd') return [{ text: '.', globBare: false }];
  if (!NAME_PRODUCERS.has(cmd.base)) return null;
  const out = [];
  for (const w of cmd.operands) {
    if (w.text.startsWith('-') || w.text.includes('$') || w.text.includes('`') || (w.subs && w.subs.length)) continue;
    out.push({ text: w.text, globBare: w.globBare === true });
  }
  return out.length ? out : null;
}
// AN UNKNOWN DIRECTORY BEFORE A LITERAL TAIL (K26, operator ruling 2026-11-25: tail match). The end of the last
// `$` parameter reference in `t` (a `${…}` to its matching brace, an unterminated one to the end), or 0 for none.
function lastRefEnd(t) {
  let end = 0;
  for (let i = 0; i < t.length; i++) {
    if (t[i] !== '$') continue;
    const n = t[i + 1];
    if (n === '{') {
      let depth = 0;
      let j = i + 1;
      for (; j < t.length; j++) { if (t[j] === '{') depth++; else if (t[j] === '}' && --depth === 0) break; }
      end = j < t.length ? j + 1 : t.length;
      i = end - 1;
    } else if (n !== undefined && /[A-Za-z_]/.test(n)) {
      let j = i + 1;
      while (j < t.length && /\w/.test(t[j])) j++;
      end = j;
      i = j - 1;
    } else if (n !== undefined && /[0-9@*#?$!-]/.test(n)) { end = i + 2; i++; }
  }
  return end;
}
// A target whose head no rule shows: every secret dir and ~/.ssh / ~/.aws whose path ENDS with the whole literal
// components after its last expansion (the head, and a component it only begins, read as any leading components;
// `.` dropped, `..` taking back the component before it), none when no whole component follows; then (K28) its
// unknown head, `{ unknownTail }`.
function tailDirTargets(w) {
  const t = w.text;
  let end = lastRefEnd(t);
  if (Array.isArray(w.subPos)) for (const p of w.subPos) if (p && typeof p.at === 'number' && p.at > end) end = p.at;
  const tail = t.slice(end);
  const slash = tail.indexOf('/');
  const comps = slash === -1 ? [] : joinTail([], tail.slice(slash + 1).split('/'), w.globBare === true);
  // K28: the target also leaves its unknown head, holding this tail (possibly none).
  return [...tailEnds(comps), { text: '', unknownTail: comps }];
}
// A VARIABLE HOLDING A SUBSTITUTION (K26, operator ruling 2026-11-25: the guard reads the assignment). Every
// `NAME=` word built from a substitution in any text this call scanned (`d=$(echo …)`, `export d="$(…)"`), by
// name, as its value word: taken together and order-blind, as the filled targets are (a false deny, never a miss).
let _assignFor = null;
let _assigns = new Map();
function noteSubstitutionAssignments(tokens) {
  if (_assignFor !== bashCommandText) { _assigns = new Map(); _assignFor = bashCommandText; }
  for (const t of tokens) {
    if (t.kind !== 'word' || !Array.isArray(t.subs) || !t.subs.length || !Array.isArray(t.subPos)) continue;
    const m = /^([A-Za-z_]\w*)=/.exec(t.text);
    if (m === null || t.subPos.length !== t.subs.length) continue;
    const n = m[0].length;
    if (t.subPos.some((p) => !p || typeof p.at !== 'number' || p.at < n)) continue;
    const v = { text: t.text.slice(n), subs: t.subs, subPos: t.subPos.map((p) => ({ ...p, at: p.at - n })), globBare: t.globBare === true };
    if (!_assigns.has(m[1])) _assigns.set(m[1], []);
    if (_assigns.get(m[1]).length < MAX_CD_DIRS) _assigns.get(m[1]).push(v);
  }
}
const HEAD_REF_RE = /^\$(?:([A-Za-z_]\w*)|\{([A-Za-z_]\w*)\})/;
// A target whose head is `$NAME` / `${NAME}` with a literal rest, NAME assigned from a substitution: each value
// that assignment's word gives with the rest after it, or null when the head is no such name.
function substitutionAssignmentTargets(w, reading) {
  const m = HEAD_REF_RE.exec(w.text);
  if (m === null || _assignFor !== bashCommandText) return null;
  const rest = w.text.slice(m[0].length);
  const vals = _assigns.get(m[1] || m[2]);
  if (!vals || rest.includes('$')) return null;
  const out = [];
  for (const v of vals) out.push(...heldDirTargets({ text: v.text + rest, subs: v.subs, subPos: v.subPos, globBare: w.globBare === true || v.globBare }, reading));
  return out;
}
// A READ OPERAND HELD IN A VARIABLE ASSIGNED FROM A SUBSTITUTION (K27, operator ruling 2026-11-25). An operand
// whose head is `$NAME` / `${NAME}` with a literal rest, NAME assigned from a substitution in a text this call scanned
// (noteSubstitutionAssignments), is read as that assignment's word followed by the rest, as the operand loop reads a
// word holding a substitution: its literal text, the names its producer prints, a substitution-built credentials
// file. The name it names, or null.
function assignedProducedName(w, reading) {
  const m = HEAD_REF_RE.exec(w.text);
  if (m === null || _assignFor !== bashCommandText) return null;
  const rest = w.text.slice(m[0].length);
  const vals = _assigns.get(m[1] || m[2]);
  if (!vals || rest.includes('$')) return null;
  for (const v of vals) {
    const word = { text: v.text + rest, subs: v.subs, subPos: v.subPos, globBare: w.globBare === true || v.globBare };
    if (namesKey(normalizeOperand(word.text), word.globBare)) return word.text;
    const produced = producedKeyName(word.subs, reading, word.text === '',
      (word.subs || []).map(() => w.expBare === true && w.expDouble !== true));
    if (produced) return produced;
    const built = subBuiltCredentials(word);
    if (built !== null) return built;
  }
  return null;
}
// Whether the shared extractor fills this written target (a cd / pushd it fills whose target is written so).
function filledShows(w) {
  if (typeof bashCommandText !== 'string' || !bashCommandText.includes('$')) return false;
  for (const c of filledExtraction(bashCommandText).commands) {
    if (!Array.isArray(c.src) || (c.src[0] !== 'cd' && c.src[0] !== 'pushd')) continue;
    const t = cdTargetWord(c.src.slice(1).map((text) => ({ text })));
    if (t !== null && t.text === w.text) return true;
  }
  return false;
}
const HELD_DIR_VAR_RE = /^\$(?:(PWD|OLDPWD|HOME)|\{(PWD|OLDPWD|HOME)\})(?=\/|$)/;
// `$PWD` / `${PWD}` and `$OLDPWD` (each directory in the set, as `~+` / `~-` are) or `$HOME` followed by a literal
// rest, as the path it names; null for any other word.
function dirVarTarget(w) {
  const m = HELD_DIR_VAR_RE.exec(w.text);
  if (m === null || w.text.slice(m[0].length).includes('$')) return null;
  return { text: ((m[1] || m[2]) === 'HOME' ? '~' : '.') + w.text.slice(m[0].length), globBare: w.globBare === true };
}
// The literal words a target holding an expansion can be shown to stand for, else (K26) the secret dirs its
// literal tail can end, or [] (no step).
function heldDirTargets(w, reading) {
  const t = w.text;
  const subs = Array.isArray(w.subs) ? w.subs : [];
  if (t.includes('`')) return [];
  if (subs.length === 0) {
    const v = dirVarTarget(w);
    if (v !== null) return [v];
    // K26: a head assigned from a substitution is read through the assignment; a head nothing shows, by its tail.
    const assigned = substitutionAssignmentTargets(w, reading);
    const out = [...filledDirTargets(), ...(assigned || [])];
    if (assigned === null && !filledShows(w)) out.push(...tailDirTargets(w));
    return out;
  }
  // Substitutions only: each spliced where bash puts its output (`"$(echo docker)/secrets"`).
  if (t.includes('$') || !Array.isArray(w.subPos) || w.subPos.length !== subs.length) return tailDirTargets(w);
  let made = [{ text: '', globBare: w.globBare === true }];
  let at = 0;
  for (let i = 0; i < subs.length; i++) {
    const pos = w.subPos[i] && w.subPos[i].at;
    if (typeof pos !== 'number' || pos < at || pos > t.length) return tailDirTargets(w);
    const vals = substitutionDirs(subs[i], reading);
    if (vals === null) return tailDirTargets(w);
    const lit = t.slice(at, pos);
    at = pos;
    const next = [];
    for (const a of made) for (const v of vals) if (next.length < MAX_CD_DIRS) next.push({ text: a.text + lit + v.text, globBare: a.globBare || v.globBare });
    made = next;
  }
  return made.map((a) => ({ text: a.text + t.slice(at), globBare: a.globBare })).filter((a) => a.text !== '');
}

// A wrapper's directory option (K20): the WRAPPERS entries that run their command in another directory, with
// the short letter and the long name of that option (env(1) -C / --chdir, sudo(8) -D / --chdir).
const WRAPPER_CHDIR = new Map([['env', { short: 'C', long: '--chdir' }], ['sudo', { short: 'D', long: '--chdir' }]]);
// The directory words the leading wrappers of `words` hand their command, in order, walked as resolveCommand walks
// them: a separate value is its own word (a pattern target selects as a cd's does); an attached one (`-Cdir`,
// `--chdir=dir`) is the rest of the word, which bash never expands as a pattern. A long option is matched by any
// prefix of three or more characters, as getopt_long matches it (an ambiguous one errors and runs nothing).
function wrapperChdirs(words) {
  const steps = [];
  let idx = 0;
  while (idx < words.length && ASSIGNMENT_RE.test(words[idx].text)) idx++;
  while (idx < words.length) {
    const name = lastSegment(words[idx].text).toLowerCase();
    const spec = WRAPPERS.get(name);
    if (!spec) break;
    const end = skipWrapperArgs(words, idx + 1, spec);
    const cd = WRAPPER_CHDIR.get(name);
    for (let k = idx + 1; cd && k < end; k++) {
      const w = words[k];
      const t = w.text;
      if (t === '--') break;
      if (t.length < 2 || !t.startsWith('-')) continue;
      const width = wrapperOptionWidth(t, spec);
      const attached = (v) => ({ text: v, subs: w.subs, globBare: false,
        subPos: (w.subPos || []).map((p) => ({ ...p, at: p.at - (t.length - v.length) })) });
      if (t.startsWith('--')) {
        const eq = t.indexOf('=');
        const opt = eq === -1 ? t : t.slice(0, eq);
        if (opt.length > 2 && cd.long.startsWith(opt) && !(spec.flags || []).includes(opt)) {
          if (eq !== -1) steps.push(attached(t.slice(eq + 1)));
          else if (width === 2 && k + 1 < end) steps.push(words[k + 1]);
        }
      } else {
        for (let i = 1; i < t.length; i++) {
          if (t[i] === cd.short) {
            if (i < t.length - 1) steps.push(attached(t.slice(i + 1)));
            else if (k + 1 < end) steps.push(words[k + 1]);
            break;
          }
          if ((spec.short || '').includes(t[i])) break;
        }
      }
      k += width - 1;
    }
    idx = end;
  }
  return steps.filter((w) => w.text !== '' || (Array.isArray(w.subs) && w.subs.length > 0));
}

// THE GATE READS CD TARGETS (dhx, 2026-11-26; vendor transform K32, operator ruling: read literal cd targets). The
// cwd half also tests each directory a `cd` / `pushd` / wrapper directory option (`env -C`, `sudo -D`) in the text
// steps to, in text order from the payload cwd (relative targets resolved against every directory before them, none
// dropped), as it tests the payload cwd. A target holding an expansion is an unknown head holding its literal tail,
// as K28 keeps it: with no tail it may stand anywhere, so a command holding a pattern character is admitted; with a
// tail it is tested at each place that tail can run along a secret dir's path (inside: always; above: with a pattern
// character). Text-level, as the other halves: a keyword anywhere in the text is read (inside a quoted body too, so
// the dequoted pass reads `bash -c 'cd .. && …'`), over-approximating which steps run.
// K34: the keyword is also matched after a path (`/usr/bin/env -C ..`), and before a redirection (`cd>/dev/null ..`).
const GATE_CD_ANY_RE = /(?:^|[\s;&|(){}!`'"])(?:[^\s;&|(){}!`'"<>]*\/)?(?:cd|pushd|env|sudo)(?=[\s;&|)<>]|$)/;
const GATE_CD_RE = /(?:^|[\s;&|(){}!`'"])(?:[^\s;&|(){}!`'"<>]*\/)?(cd|pushd|env|sudo)(?=[\s;&|)<>]|$)/g;
const GATE_WORD_END_RE = /[\s;&|()<>]/;
const GATE_UNKNOWN = '\0';
// Past MAX_GATE_STEPS steps, MAX_GATE_WORDS words read, or characters read beyond four times the text's length plus
// MAX_GATE_CHARS (a word can run to the end of the text: an unclosed `${`), the scan stops and the call goes to the
// analyzer; the bound keeps the scan linear in the text (a hook past its timeout runs the call unjudged).
const MAX_GATE_STEPS = 64;
const MAX_GATE_WORDS = 4096;
const MAX_GATE_CHARS = 65536;
function gateEsc(ch) { return /[*?[\]\\]/.test(ch) ? '\\' + ch : ch; }
// The end (exclusive) of the expansion opening at text[j] === '$', or -1 for a literal `$`.
function gateExpansionEnd(text, j) {
  const n = text[j + 1];
  if (n === '(') { const e = findParenClose(text, j + 2); return e === -1 ? text.length : e + 1; }
  if (n === '{') {
    let depth = 0;
    let k = j + 1;
    for (; k < text.length; k++) { if (text[k] === '{') depth++; else if (text[k] === '}' && --depth === 0) break; }
    return k < text.length ? k + 1 : text.length;
  }
  if (n === "'") {
    let k = j + 2;
    while (k < text.length && text[k] !== "'") k += text[k] === '\\' ? 2 : 1;
    return Math.min(k + 1, text.length);
  }
  if (n !== undefined && /[A-Za-z_]/.test(n)) { let k = j + 1; while (k < text.length && /\w/.test(text[k])) k++; return k; }
  if (n !== undefined && /[0-9@*#?$!-]/.test(n)) return j + 2;
  return -1;
}
function gateTickEnd(text, j) {
  let k = j + 1;
  while (k < text.length && text[k] !== '`') k += text[k] === '\\' ? 2 : 1;
  return Math.min(k + 1, text.length);
}
// One shell word of `text` from `i`: quoting removed, a quoted or escaped pattern character escaped, each expansion
// (and a `~name` / `~+` / `~-` head) replaced by GATE_UNKNOWN, a `~` head by the home directory. { text, end }, text
// null at the end of a simple command.
function gateWordAt(text, i) {
  while (i < text.length && (text[i] === ' ' || text[i] === '\t')) i++;
  if (i >= text.length || GATE_WORD_END_RE.test(text[i])) return { text: null, end: i };
  const tilde = text[i] === '~';
  let out = '';
  while (i < text.length && !GATE_WORD_END_RE.test(text[i])) {
    const c = text[i];
    if (c === '\\') { if (i + 1 < text.length && text[i + 1] !== '\n') out += gateEsc(text[i + 1]); i += 2; continue; }
    if (c === "'") { let k = i + 1; for (; k < text.length && text[k] !== "'"; k++) out += gateEsc(text[k]); i = k + 1; continue; }
    if (c === '$' && text[i + 1] === '"') { i++; continue; }
    if (c === '"') {
      let k = i + 1;
      while (k < text.length && text[k] !== '"') {
        const d = text[k];
        if (d === '\\' && k + 1 < text.length && '$`"\\\n'.includes(text[k + 1])) {
          if (text[k + 1] !== '\n') out += gateEsc(text[k + 1]);
          k += 2;
          continue;
        }
        if (d === '$' && text[k + 1] !== "'") {
          const e = gateExpansionEnd(text, k);
          if (e !== -1) { out += GATE_UNKNOWN; k = e; continue; }
        }
        if (d === '`') { out += GATE_UNKNOWN; k = gateTickEnd(text, k); continue; }
        out += gateEsc(d);
        k++;
      }
      i = k + 1;
      continue;
    }
    if (c === '$') {
      const e = gateExpansionEnd(text, i);
      if (e !== -1) { out += GATE_UNKNOWN; i = e; continue; }
    }
    if (c === '`') { out += GATE_UNKNOWN; i = gateTickEnd(text, i); continue; }
    out += c;
    i++;
  }
  if (tilde && out[0] === '~') {
    const slash = out.indexOf('/');
    const user = slash === -1 ? out.slice(1) : out.slice(1, slash);
    const rest = slash === -1 ? '' : out.slice(slash);
    out = user === '' ? joinTail([], os.homedir().split('/'), false).map((x) => '/' + x).join('') + rest : GATE_UNKNOWN + rest;
  }
  return { text: out, end: i };
}
// K34: a redirection's end (its fd or `{name}`, operator and target word), or -1 when none starts at text[i]: K32's word
// reader ended a word at `<` / `>` and read `2` of `cd 2>/dev/null ..` as the target. A `<(` / `>(` is a word's end.
const GATE_REDIRECT_RE = /[ \t]*(?:\d+|\{[A-Za-z_]\w*\})?(?:&>>?|<<<|<<-?|<>|[<>]&|>>|>\||<(?!\()|>(?!\())/y;
function gateRedirectEnd(text, i) {
  GATE_REDIRECT_RE.lastIndex = i;
  if (!GATE_REDIRECT_RE.test(text)) return -1;
  const end = GATE_REDIRECT_RE.lastIndex;
  const w = gateWordAt(text, end);
  return w.text === null ? end : w.end;
}
// K34: a HOME assignment in the text (`HOME=`, `HOME+=`, `${HOME:=…}`): a cd with no target or to a `~` head may then
// stand where the value names, read as an unknown head.
const GATE_HOME_RE = /(?:^|[^\w$])HOME[+:]?=/;
const GATE_IFS_RE = /\$\{IFS\}|\$IFS(?![A-Za-z0-9_])/g;
// The rest after the home directory of a word written with a bare `~` head (`~`, `~/x`), else undefined.
function gateHomeRest(text, at, w) {
  let k = at;
  while (k < text.length && (text[k] === ' ' || text[k] === '\t')) k++;
  if (text[k] !== '~' || !(k + 1 >= text.length || /[\/\s;&|()<>]/.test(text[k + 1]))) return undefined;
  const home = joinTail([], os.homedir().split('/'), false).map((x) => '/' + x).join('');
  return w.startsWith(home) ? w.slice(home.length) : undefined;
}
// The directory steps the text's cd / pushd / wrapper directory options take, in text order: each target word as
// gateWordAt gives it, null for the home directory (a cd with no target). null past the step or word bound.
function gateCdSteps(text) {
  const steps = [];
  let read = 0;
  let chars = 0;
  const charBound = 4 * text.length + MAX_GATE_CHARS;
  // K34: a cd with no target, or to a `~` head, also stands where a HOME assignment in the text puts it.
  const homeAssigned = GATE_HOME_RE.test(text);
  GATE_CD_RE.lastIndex = 0;
  let m;
  while ((m = GATE_CD_RE.exec(text)) !== null) {
    if (steps.length >= MAX_GATE_STEPS) return null;
    const cd = m[1] === 'cd' || m[1] === 'pushd';
    const words = [];
    let j = m.index + m[0].length;
    const rests = [];
    let redirected = false;
    while (words.length < MAX_GATE_STEPS) {
      if (++read > MAX_GATE_WORDS) return null;
      // K34: a redirection is skipped (operator and target), never read as a word or as the command's end.
      const r = gateRedirectEnd(text, j);
      if (r !== -1) { chars += r - j; if (chars > charBound) return null; j = r; redirected = true; continue; }
      const w = gateWordAt(text, j);
      chars += w.end - j;
      if (chars > charBound) return null;
      if (w.text === null) break;
      words.push(w.text);
      rests.push(homeAssigned ? gateHomeRest(text, j, w.text) : undefined);
      j = w.end;
      if (cd && !(w.text === '--' || /^-[LPe@n]+$/.test(w.text) || /^[+-]\d+$/.test(w.text))) break;
    }
    if (cd) {
      const t = cdTargetWord(words.map((text, k) => ({ text, rest: rests[k] })));
      steps.push(t === null ? null : t.text);
      // K34: under a HOME assignment, a cd with no target or to a `~` head may stand where the value names.
      if (homeAssigned && (t === null || t.rest !== undefined)) steps.push(GATE_UNKNOWN + (t === null ? '' : t.rest));
      // K34: K32's reader stopped at the redirection, a cd with no target (home): kept, so no call it admitted is lost.
      if (redirected && t !== null) steps.push(null);
    } else {
      // As scanCommand: a wrapper's directory option is read only when a command follows it (resolveCommand).
      const ws = [m[1], ...words].map((text, k) => ({ text, subs: [], rest: k === 0 ? undefined : rests[k - 1] }));
      if (resolveCommand(ws)) {
        for (const w of wrapperChdirs(ws)) {
          steps.push(w.text);
          if (homeAssigned && w.rest !== undefined) steps.push(GATE_UNKNOWN + w.rest);
        }
      }
    }
  }
  return steps;
}
// Whether a directory the command may stand in is tested in: `{ head, comps }`, an absolute path's components (or,
// head true, an unknown head's tail), pattern components bare and literal ones escaped.
function gateDirAdmits(e, glob) {
  if (e.head && e.comps.length === 0) return glob;
  if (!e.head && e.comps.some((c) => /^\.(?:ssh|aws)$/i.test(c))) return true;
  const inv = secretInventory();
  const above = [...inv.roots, '/run/secrets'];
  for (const r of [...above, path.join(os.homedir(), '.ssh'), path.join(os.homedir(), '.aws')]) {
    const ts = r.split('/').filter((c) => c !== '');
    const last = e.head ? ts.length - 1 : 0;
    for (let k = 0; k <= last; k++) {
      const n = Math.min(e.comps.length, ts.length - k);
      if (!componentsMatch(e.comps.slice(0, n), ts.slice(k, k + n))) continue;
      if (e.comps.length >= ts.length - k) return true;
      if (glob && above.includes(r)) return true;
    }
  }
  return false;
}
// K35: the replace strings a text's xargs sets (`-I R`, `-IR`, `--replace[=R]`), quotes removed; at most 8.
function gateXargsReplace(text) {
  if (!/(?:^|[\s;&|(/])xargs(?=\s)/.test(text)) return [];
  const out = [];
  const ws = text.split(/\s+/);
  for (let i = 0; i < ws.length && out.length < 8; i++) {
    const t = ws[i];
    if (t === '-I' && i + 1 < ws.length) out.push(ws[++i]);
    else if (t.startsWith('-I') && t.length > 2) out.push(t.slice(2));
    // K37: inside a short-option cluster (`-0I{}`, `-0I {}`).
    else if (/^-[0-9A-Za-z]+I/.test(t)) {
      const r = t.slice(t.indexOf('I') + 1);
      if (r !== '') out.push(r);
      else if (i + 1 < ws.length) out.push(ws[++i]);
    }
    else if (t === '--replace') out.push('{}');
    else if (t.startsWith('--replace=')) out.push(t.slice(10) || '{}');
  }
  return out.map((r) => r.replace(/['"]/g, '')).filter((r) => r !== '');
}
// K37: `printf -v NAME` assigns too.
const GATE_OLDPWD_RE = /(?:^|[^\w$])OLDPWD[+:]?=|(?:^|[\s;&|(`'"])printf\s+-v\s*['"]?OLDPWD(?!\w)/;
const GATE_CDPATH_RE = /(?:^|[^\w$])CDPATH[+:]?=|(?:^|[\s;&|(`'"])printf\s+-v\s*['"]?CDPATH(?!\w)/;
// K37: each word an xargs replace string heads (`cat {}/*/*/*`, `"{}"/x`) as an unknown head holding the rest; at most 32.
function gateXargsHeads(command, strings) {
  const steps = [];
  for (const r of strings) {
    const re = new RegExp('(?:^|[\\s"\'=(;|&<>`])' + r.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + '["\']?(/[^\\s;&|()<>\'"]*)', 'g');
    let m;
    while (steps.length < 32 && (m = re.exec(command)) !== null) steps.push(GATE_UNKNOWN + m[1]);
  }
  return steps;
}
function cdTargetGate(command, glob) {
  // K34: an unquoted `$IFS` splits the word where it stands (`cd${IFS}..` runs `cd ..`): the text is also read with
  // each reference as a blank. Also, never instead: a quoted one is part of its word (`IFS=/; cd "..${IFS}.."` is
  // `cd ../..`, an unknown head as written; review round 1 F1, a refusal the blanked text alone lost).
  if (command.includes('IFS')) {
    // K37: an operator form and a name assigned from IFS too (`cd${IFS:0:1}..`, `a=$IFS; cd$a..`).
    const blanked = ifsBlank(command);
    if (blanked !== command && cdTargetGate(blanked, glob)) return true;
  }
  // K37: a word an xargs replace string heads may stand anywhere the input names.
  const heads = gateXargsHeads(command, gateXargsReplace(command));
  if (heads.length && gateStepsAdmit(heads, glob, false)) return true;
  if (!GATE_CD_ANY_RE.test(command)) return false;
  let steps;
  try { steps = gateCdSteps(command); } catch (e) {
    if (e === SCAN_BUDGET_SPENT || e instanceof RangeError) return true;
    throw e;
  }
  if (steps === null) return true;
  // K35: an xargs replace string in a target is a value nothing shows; under a CDPATH assignment a relative target
  // may stand under any entry (an unknown head holding it); under an OLDPWD assignment `cd -` may stand anywhere.
  const written = steps;
  const xr = gateXargsReplace(command);
  // (both readings kept: a literal target merely holding the string still stands where it names)
  if (xr.length) steps = steps.flatMap((t) => {
    if (typeof t !== 'string') return [t];
    const u = xr.reduce((v, r) => v.split(r).join(GATE_UNKNOWN), t);
    return u === t ? [t] : [t, u];
  });
  if (GATE_CDPATH_RE.test(command)) steps = steps.flatMap((t) => (typeof t === 'string' && t !== '' && t !== '-'
    && !/^(?:\/|\.\.?(?:\/|$))/.test(t) && !t.includes(GATE_UNKNOWN) ? [t, GATE_UNKNOWN + '/' + t] : [t]));
  const oldpwdAssigned = GATE_OLDPWD_RE.test(command);
  return gateStepsAdmit(written, glob, false) || ((steps !== written || oldpwdAssigned) && gateStepsAdmit(steps, glob, oldpwdAssigned));
}
// The K32 set walk over `steps`, from the payload cwd; `cd -` an unknown head when `oldpwdAssigned` (K35).
function gateStepsAdmit(steps, glob, oldpwdAssigned) {
  let set = [];
  if (typeof hookCwd === 'string' && hookCwd.startsWith('/')) set.push({ head: false, comps: joinTail([], hookCwd.split('/'), false) });
  const home = joinTail([], os.homedir().split('/'), false);
  for (const t of steps) {
    if (t === '' || (t === '-' && !oldpwdAssigned)) continue;
    const next = [...set];
    const add = (e) => {
      if (next.length < MAX_CD_DIRS && !next.some((x) => x.head === e.head && x.comps.join('/') === e.comps.join('/'))) next.push(e);
    };
    if (t === null) add({ head: false, comps: home });
    else if (t === '-') add({ head: true, comps: [] });
    else if (t.includes(GATE_UNKNOWN)) {
      const tail = t.slice(t.lastIndexOf(GATE_UNKNOWN) + 1);
      const slash = tail.indexOf('/');
      add({ head: true, comps: slash === -1 ? [] : joinTail([], tail.slice(slash + 1).split('/'), true) });
    } else if (t.startsWith('/')) add({ head: false, comps: joinTail([], t.split('/'), true) });
    else for (const e of set) add({ head: e.head, comps: joinTail(e.comps, t.split('/'), true) });
    set = next;
  }
  return set.some((e) => gateDirAdmits(e, glob));
}

// The Bash gate's cwd half: inside a secret dir, /run/secrets, .ssh or .aws always; in an ancestor of a
// secret dir when the command holds a pattern character (`cat */*` from the parent reads the dir). The payload
// cwd, then (K32) each directory a cd / pushd / wrapper directory option in the text steps to.
function cwdGate(command) {
  const c = hookCwd;
  const glob = /[*?[]/.test(command);
  if (typeof c === 'string' && c !== '') {
    if (/[\\/]\.(?:ssh|aws)(?:[\\/]|$)/i.test(c)) return true;
    for (const r of [...secretInventory().roots, '/run/secrets']) {
      if (c === r || c.startsWith(r + '/')) return true;
      if (glob && (c === '/' || r.startsWith(c + '/'))) return true;
    }
  }
  // K32: each directory a cd / pushd / wrapper directory option in the text steps to, tested as the payload cwd is.
  return cdTargetGate(command, glob);
}

// The Bash gate's pattern half (case-insensitive superset of what the tests above can deny): a raw-text word
// one of whose pattern components (not a bare `*` / `?` run) selects a protected name, a secret dir's
// basename, `run`, `.ssh` or `.aws`. Verdicts are cached per component.
const _componentGate = new Map();
function componentSelects(a) {
  if (patternAtomsAtLeast(a) > longestProtectedName()) return false;
  if (secretGlobSelectsName(a) || globAltSelectsKey(a, '')) return true;
  let re;
  try { re = globAltToRegex(a, true); } catch { return true; }
  return ['.ssh', '.aws', 'run', 'secrets', ...secretInventory().roots.map((r) => path.basename(r))].some((n) => re.test(n));
}
// K30: a find holding a whole-path test is admitted whatever its value: its `*` crosses `/`, so no component of
// it need select a name (`find .. -path '*/secr*_key'`), and a regex need hold no glob character.
const FIND_PATH_GATE_RE = /(?:^|[\s;&|(`])find\s[\s\S]*?\s-i?(?:path|wholename|regex)(?=\s|$)/;
// K39: the gate reads the text once more with each parameter reference read as `*`.
function patternGate(command) {
  if (patternGateAsWritten(command)) return true;
  if (!command.includes('$') && !command.includes('`')) return false;
  let starred;
  // K40: a span the tokenizer cannot read within its budget or stack admits the call, as substitutionGate does.
  try { starred = gateRefsStarred(command, false); } catch (e) {
    if (e === SCAN_BUDGET_SPENT || e instanceof RangeError) return true;
    throw e;
  }
  if (starred !== null && patternGateAsWritten(starred)) return true;
  if (!command.includes('$(') && !command.includes('`')) return false;
  try { starred = gateRefsStarred(command, true); } catch (e) {
    if (e === SCAN_BUDGET_SPENT || e instanceof RangeError) return true;
    throw e;
  }
  return starred !== null && patternGateAsWritten(starred);
}
function patternGateAsWritten(command) {
  if (FIND_PATH_GATE_RE.test(command)) return true;
  if (!/[*?[]/.test(command)) return false;
  const words = command.split(/[\s"'`()=;,<>|&]+/);
  if (command.includes(']')) words.push(...splitOutsideBrackets(command, /[\s"'`()=;,<>|&]/));
  for (const w of words) {
    if (!/[*?[]/.test(w)) continue;
    for (const seg of w.split(/[\\/]+/)) {
      if (seg === '' || !/[*?[]/.test(seg) || /^[*?]+$/.test(seg)) continue;
      let v = _componentGate.get(seg);
      if (v === undefined) {
        v = (expandBraces(seg) || [seg]).some(componentSelects);
        if (_componentGate.size > 4096) _componentGate.clear();
        _componentGate.set(seg, v);
      }
      if (v) return true;
    }
  }
  return false;
}

// Brace expansion (K21): bash brace-expands every word of a simple command but its leading assignments, before
// tilde expansion and before any file is opened, so a group can build a protected name the text never spells
// (`cat ~/.a{w,}s/credentials` opens ~/.aws/credentials). The scan reads each such word as the words bash makes of
// it, and the gate tests the alternatives of every brace group in the text.
// MAX_BRACE_WORDS and MAX_BRACE_CHARS bound the words one word (or one gate chunk) may make and their total length:
// past either the words are not built (BRACE_OVER) and the word is judged by the letters it could spell
// (braceCouldSpell). The length bound keeps a long word's expansion linear: without it a 10 KB gate chunk of
// dictionary literals built 4,096 words of 10 KB each, 12 s of gate time for one call of the 60-day corpus.
const MAX_BRACE_WORDS = 4096;
const MAX_BRACE_CHARS = 65536;
const BRACE_OVER = Symbol('brace-over');
// bash's brace_gobbler tables over text `t` whose quoted characters are marked in `m` ('1' single-quoted or escaped,
// '2' double-quoted, K40; '0' unquoted; a quoted or escaped
// character is never brace syntax): every unquoted `{` is paired with a stack (a `}` with none open is text).
// Then, right to left: open[p] is the first `{` at or after p that may start a group (a `${` is skipped whole,
// it opens a level of its own); close0[p] is the `}` closing a group whose inside starts at p, skipping every
// nested `{…}` whole, where a level-0 `}` closes only once a level-0 `,` or a `..` not followed by `}` was seen
// (close1[p]: one was), so `{01},a}` is ONE group. Linear in the text.
function braceTables(t, m) {
  const n = t.length;
  const live = (p, c) => t[p] === c && m[p] === '0';
  const match = new Int32Array(n).fill(-1);
  const st = [];
  for (let i = 0; i < n; i++) {
    if (live(i, '{')) st.push(i);
    else if (live(i, '}') && st.length) match[st.pop()] = i;
  }
  const open = new Int32Array(n + 2).fill(-1);
  const close0 = new Int32Array(n + 2).fill(-1);
  const close1 = new Int32Array(n + 2).fill(-1);
  for (let p = n - 1; p >= 0; p--) {
    if (live(p, '{')) {
      const q = match[p];
      close0[p] = q === -1 ? -1 : close0[q + 1];
      close1[p] = q === -1 ? -1 : close1[q + 1];
      open[p] = p;
      continue;
    }
    if (live(p, '}')) { close0[p] = close0[p + 1]; close1[p] = p; }
    else if (live(p, ',') || (live(p, '.') && live(p + 1, '.') && !live(p + 2, '}'))) { close0[p] = close1[p + 1]; close1[p] = close1[p + 1]; }
    else { close0[p] = close0[p + 1]; close1[p] = close1[p + 1]; }
    if (live(p, '$') && live(p + 1, '{')) { const q = match[p + 1]; open[p] = q === -1 ? -1 : open[q + 1]; }
    else open[p] = open[p + 1];
  }
  return { open, close0 };
}
// A group's inside cut at its level-0 unquoted commas (a `${` opens a level), as [text, mask] pairs.
function braceParts(t, m) {
  const parts = [];
  let level = 0;
  let last = 0;
  for (let i = 0; i < t.length; i++) {
    if (m[i] !== '0') continue;
    const c = t[i];
    if (c === '$' && t[i + 1] === '{' && m[i + 1] === '0') { level++; i++; continue; }
    if (c === ',' && level === 0) { parts.push([t.slice(last, i), m.slice(last, i)]); last = i + 1; continue; }
    if (c === '{') level++;
    else if (c === '}' && level) level--;
  }
  parts.push([t.slice(last), m.slice(last)]);
  return parts;
}
// A sequence `x..y[..n]` (integers, zero-padded to the longer end when either is written with a leading zero, or
// single ASCII letters; the step's sign ignored, 0 read as 1) as its words, or null when the inside is not one
// (the group then stays as written). Counted before it is built: more than `room` words is BRACE_OVER.
function braceSeqWords(t, m, room) {
  if (/[12]/.test(m)) return null;
  const f = t.split('..');
  if (f.length !== 2 && f.length !== 3) return null;
  let step = 1;
  if (f.length === 3) {
    if (!/^[-+]?\d+$/.test(f[2])) return null;
    step = Math.abs(Number(f[2])) || 1;
  }
  let a;
  let b;
  let width = 0;
  let chars = false;
  if (/^[-+]?\d+$/.test(f[0]) && /^[-+]?\d+$/.test(f[1])) {
    a = Number(f[0]);
    b = Number(f[1]);
    if (!Number.isSafeInteger(a) || !Number.isSafeInteger(b) || !Number.isSafeInteger(step)) throw BRACE_OVER;
    if (/^[-+]?0\d/.test(f[0]) || /^[-+]?0\d/.test(f[1])) width = Math.max(f[0].length, f[1].length);
  } else if (/^[A-Za-z]$/.test(f[0]) && /^[A-Za-z]$/.test(f[1])) {
    a = f[0].charCodeAt(0);
    b = f[1].charCodeAt(0);
    chars = true;
  } else return null;
  const n = Math.floor(Math.abs(b - a) / step) + 1;
  if (n > room) throw BRACE_OVER;
  const out = [];
  const dir = b >= a ? step : -step;
  for (let k = 0, v = a; k < n; k++, v += dir) {
    let x = chars ? String.fromCharCode(v) : String(Math.abs(v));
    if (width) x = x.padStart(width - (v < 0 ? 1 : 0), '0');
    if (!chars && v < 0) x = '-' + x;
    out.push([x, '0'.repeat(x.length)]);
  }
  return out;
}
// The words bash's brace expansion makes of text `t` with quoting mask `m`, as [text, mask] pairs, empty ones kept:
// the leftmost group (a `{` whose `}` encloses an unquoted comma, or a sequence) is replaced by each of its
// alternatives, each expanded in turn, and the rest of the text after it is expanded the same way. A `{}` at the
// start of the text or of a rest is skipped, as bash skips it. Past MAX_BRACE_WORDS words, MAX_BRACE_CHARS
// characters or 64 nested groups, BRACE_OVER. Differentially checked against bash 5.2 through the shell oracle (decisions.md row of 2026-11-25).
function braceExpandMasked(t, m, depth) {
  if (depth > 64) throw BRACE_OVER;
  const { open, close0 } = braceTables(t, m);
  let out = [['', '']];
  let s = 0;
  for (;;) {
    const skip = t[s] === '{' && m[s] === '0' && t[s + 1] === '}' && m[s + 1] === '0';
    let o = open[skip ? s + 2 : s];
    let c = -1;
    while (o !== -1) {
      c = close0[o + 1];
      if (c !== -1) break;
      o = open[o + 1];
    }
    let tack;
    if (o !== -1) {
      const it = t.slice(o + 1, c);
      const im = m.slice(o + 1, c);
      let comma = false;
      for (let k = 0; k < it.length && !comma; k++) comma = it[k] === ',' && im[k] === '0';
      if (comma) {
        tack = [];
        let size = 0;
        for (const [pt, pm] of braceParts(it, im)) {
          for (const w of braceExpandMasked(pt, pm, depth + 1)) {
            tack.push(w);
            size += w[0].length;
            if (tack.length > MAX_BRACE_WORDS || size > MAX_BRACE_CHARS) throw BRACE_OVER;
          }
        }
      } else {
        const seq = braceSeqWords(it, im, Math.floor(MAX_BRACE_WORDS / out.length));
        if (seq) tack = seq;
        else if (c + 1 < t.length) tack = [[t.slice(o, c + 1), m.slice(o, c + 1)]];
        else o = -1;
      }
    }
    let outLen = 0;
    for (const [x] of out) outLen += x.length;
    if (o === -1) {
      const rt = t.slice(s);
      const rm = m.slice(s);
      if (outLen + out.length * rt.length > MAX_BRACE_CHARS) throw BRACE_OVER;
      return out.map(([x, xm]) => [x + rt, xm + rm]);
    }
    if (out.length * tack.length > MAX_BRACE_WORDS) throw BRACE_OVER;
    let tackLen = 0;
    for (const [a] of tack) tackLen += a.length;
    if (out.length * tackLen + tack.length * outLen + out.length * tack.length * (o - s) > MAX_BRACE_CHARS) throw BRACE_OVER;
    const pt = t.slice(s, o);
    const pm = m.slice(s, o);
    const next = [];
    for (const [x, xm] of out) for (const [a, am] of tack) next.push([x + pt + a, xm + pm + am]);
    out = next;
    s = c + 1;
  }
}
// Whether text the expansion could not build (BRACE_OVER) may still name a protected file: a pattern character
// (the pattern tests match by name), or every character of a protected word (`id_`, `.ssh`, `.aws`, a configured
// secret's name, dir basename or `/run/secrets`; letter case folded) available, from the text itself or from a
// sequence written in it (an integer one adds digits and `-`, a letter one every character between its ends). The
// expansion only rearranges the text's characters and adds a sequence's, so a word missing one cannot be formed
// (`printf 'x%.0s' {1..262144}`).
const BRACE_SEQ_RE = /\{([-+]?\d+|[A-Za-z])\.\.([-+]?\d+|[A-Za-z])(?:\.\.[-+]?\d+)?\}/g;
let _spellWords = null;
function braceCouldSpell(text) {
  if (/[*?[]/.test(text)) return true;
  if (_spellWords === null) {
    const inv = secretInventory();
    _spellWords = ['id_', '.ssh', '.aws', '/run/secrets', ...inv.names, ...inv.roots.map((r) => path.basename(r)),
      ...inv.files.map((f) => path.basename(f))].filter((w) => w !== '').map((w) => w.toLowerCase());
  }
  const have = new Set(text.toLowerCase());
  for (const [, a, b] of text.matchAll(BRACE_SEQ_RE)) {
    if (/\d/.test(a)) { for (const c of '0123456789-') have.add(c); continue; }
    const lo = Math.min(a.charCodeAt(0), b.charCodeAt(0));
    const hi = Math.max(a.charCodeAt(0), b.charCodeAt(0));
    for (let c = lo; c <= hi; c++) have.add(String.fromCharCode(c).toLowerCase());
  }
  return _spellWords.some((w) => [...w].every((c) => have.has(c)));
}
// A word's quoting mask: for each character of its text inside a quoted fragment (K12 `frags`) '2' double-quoted
// (K40) or '1' single-quoted or escaped, else '0'.
function braceMask(w) {
  const m = new Uint8Array(w.text.length).fill(48);
  if (w.frags && Array.isArray(w.frags.list)) {
    for (const [from, to, kind] of w.frags.list) for (let i = from; i < to && i < m.length; i++) m[i] = kind === 'D' ? 50 : 49;
  }
  return Buffer.from(m).toString('latin1');
}
// The tokens bash's brace expansion makes of one word token: null when it stays as written. Each keeps the word's
// quoting and substitutions (every one of them: which word a substitution lands in is not tracked, so each is
// read wherever it might be), drops the brace flags so it is never expanded twice, takes `globBare` only when an
// unquoted pattern character is in it, and carries a `frags` record, so a made word is never read as a reserved
// word (bash recognizes those before it expands). An empty unquoted word is dropped, as bash drops it. Past the
// budget, a word that could spell a protected name stops the scan (`command-too-complex`); any other stays as
// written. The words made are charged to the scan budget.
function braceTokens(w) {
  if (w.kind !== 'word' || !w.braceBare || !w.text.includes('{')) return null;
  let made;
  try { made = braceExpandMasked(w.text, braceMask(w), 0); } catch (e) {
    if (e !== BRACE_OVER) throw e;
    if (braceCouldSpell(w.text)) throw SCAN_BUDGET_SPENT;
    return null;
  }
  if (made.length === 1 && made[0][0] === w.text) return null;
  let size = 0;
  for (const [t] of made) size += t.length + 1;
  chargeScan(size);
  const { braceBare, braceQuoted, braceEsc, globBare, ...rest } = w;
  const out = [];
  for (const [t, m] of made) {
    if (t === '' && w.quoted === 'none' && !/[12]/.test(m)) continue;
    const tok = { ...rest, text: t };
    let glob = false;
    for (let i = 0; i < t.length && !glob; i++) glob = m[i] === '0' && (t[i] === '*' || t[i] === '?' || t[i] === '[');
    if (glob && globBare) tok.globBare = true;
    const list = [];
    for (let i = 0; i < m.length; i++) {
      if (m[i] === '0') continue;
      let j = i;
      while (j < m.length && m[j] === m[i]) j++;
      list.push([i, j, m[i] === '2' ? 'D' : 'S']);
      i = j - 1;
    }
    Object.defineProperty(tok, 'frags', { value: { of: t, list, raw: null, braced: true } });
    out.push(tok);
  }
  return out;
}
// The separators after which a `case` clause's next segment is a pattern.
const CASE_ARM_ENDS = new Set([';;', ';&', ';;&']);
// Each segment's brace words replaced by the words bash makes of them, in place in `bySeg`. A `case` pattern is
// never expanded, as in bash: the segments after a `case WORD in` head or after `;;` / `;&` / `;;&`, up to and
// including the one ending at `)` (alternatives end at `|`), unless the segment is `esac`.
function braceSegments(bySeg, sepAfter, maxSeg) {
  let pattern = false;
  for (let s = 0; s <= maxSeg; s++) {
    const list = bySeg.get(s);
    if (!list) continue;
    const end = sepAfter.get(s);
    if (pattern) {
      const first = list.find((t) => t.kind === 'word');
      if (!first || !bareKeyword(first, 'esac')) {
        if (end !== '|') pattern = false;
        continue;
      }
      pattern = false;
    }
    const made = braceSegment(list);
    if (made !== null) bySeg.set(s, made);
    if (CASE_ARM_ENDS.has(end)) pattern = true;
    else if (end !== ')') {
      const clause = listClause(list.filter((t) => t.kind === 'word'));
      if (clause !== null && clause.kind === 'case') pattern = true;
    }
  }
}
// One segment's tokens with each brace word replaced by the words bash makes of it, or null when none changes.
// Never expanded, as in bash: an input or output redirect's target and a here-string (bash expands a redirect
// target too, but one that makes two words is an "ambiguous redirect" and opens nothing), the leading assignments,
// and every word of a `case` head or a `[[ … ]]` test.
function braceSegment(list) {
  if (!list.some((t) => t.kind === 'word' && t.braceBare)) return null;
  const words = [];
  const targets = new Set();
  for (let k = 0; k < list.length; k++) {
    const t = list[k];
    if (t.kind === 'op') {
      if (!t.dup && list[k + 1] && list[k + 1].kind === 'word') targets.add(list[++k]);
      continue;
    }
    words.push(t);
  }
  let i = 0;
  while (i < words.length && words[i].quoted === 'none' && !words[i].frags && LEADING_KEYWORDS.has(words[i].text)) i++;
  if (words[i] && words[i].quoted === 'none' && !words[i].frags && words[i].text === '[[') return null;
  const clause = listClause(words);
  if (clause !== null && clause.kind === 'case') return null;
  const asWritten = new Set(targets);
  while (i < words.length && ASSIGNMENT_RE.test(words[i].text)) asWritten.add(words[i++]);
  let changed = false;
  const out = [];
  for (const t of list) {
    const made = asWritten.has(t) ? null : braceTokens(t);
    if (made === null) out.push(t);
    else { out.push(...made); changed = true; }
  }
  return changed ? out : null;
}

// A gate chunk with each run of plain characters longer than twice the longest gate word cut to its two ends
// (that many characters each) around a blank. A protected word the expansion forms that the text itself does not
// hold crosses a group's edge, so it lies within that many characters of one, and a pattern piece cut short
// selects more names, never fewer: the gate only admits more. Never cut: brace and sequence syntax, `$`, a
// backslash, pattern characters and digits.
const BRACE_PLAIN_RUN_RE = /[^{},.$\\*?[\]0-9+-]+/g;
function braceGateChunk(chunk) {
  const keep = Math.max(longestProtectedName(), 16);
  return chunk.replace(BRACE_PLAIN_RUN_RE, (r) => (r.length > 2 * keep + 1 ? r.slice(0, keep) + ' ' + r.slice(-keep) : r));
}
// The Bash gate's brace half: the text cut into chunks at blanks and metacharacters outside any `{…}` (so a group
// holding a quoted blank stays whole in the dequoted text), and each chunk holding a group expanded (braceGateChunk
// first). Any word an expansion makes passing the gate's word tests (gateWords) passes the call; past the budget, a
// chunk that could spell a protected word does. Quoting is not read here (the gate tests the raw and the dequoted
// text), so it expands more groups than bash: it only admits more calls.
function braceGate(text) {
  if (!text.includes('{') || !text.includes('}') || !(text.includes(',') || text.includes('..'))) return false;
  let depth = 0;
  let from = 0;
  for (let i = 0; i <= text.length; i++) {
    const c = text[i];
    if (c === '{') depth++;
    else if (c === '}' && depth) depth--;
    if (i < text.length && (depth > 0 || !/[\s;|&<>()`]/.test(c))) continue;
    const whole = text.slice(from, i);
    from = i + 1;
    if (!whole.includes('{') || !whole.includes('}')) continue;
    const chunk = braceGateChunk(whole);
    let made;
    try { made = braceExpandMasked(chunk, '0'.repeat(chunk.length), 0); } catch (e) {
      if (e !== BRACE_OVER) throw e;
      if (braceCouldSpell(chunk)) return true;
      continue;
    }
    if (made.length === 1 && made[0][0] === chunk) continue;
    for (const [t] of made) if (gateWords(t)) return true;
  }
  return false;
}
// The Bash gate as main applies it, at `cwd` (scripts/key-guard-corpus-diff.js --prefilter reads it).
function prefilterPasses(command, cwd) {
  hookCwd = cwd;
  cdDirs = null;
  return typeof command === 'string' && command !== '' && bashPrefilter(command);
}

// K45: the key files under `root` a Grep glob is matched against: every key name in the `.ssh`, and `credentials` in the
// `.aws`, of this home and of each home whose `.ssh/config` the guard reads (the Windows side). [] when root holds none.
function keyFilesUnder(root) {
  const homes = new Set([os.homedir()]);
  for (const c of guardConfig().sshConfigs) {
    const d = path.dirname(path.resolve(expandHome(c)));
    if (path.basename(d) === '.ssh') homes.add(path.dirname(d));
  }
  const held = (dir) => root === '/' || dir.startsWith(root + '/');
  const out = [];
  for (const h of homes) {
    if (held(path.join(h, '.ssh'))) for (const n of keyProbes()) out.push(path.join(h, '.ssh', n));
    if (held(path.join(h, '.aws'))) out.push(path.join(h, '.aws', 'credentials'));
  }
  return out;
}
// One glob component against one name. Unlike bash's, ripgrep's `*` matches a leading `.` (the tool searches hidden files).
const _globComp = new Map();
function globCompSelects(p, name) {
  if (patternAtomsAtLeast(p) > name.length) return false;
  let res = _globComp.get(p);
  if (res === undefined) {
    try { res = [globAltToRegex(p, true), globAltToRegex(foldCase(p))]; } catch { res = null; }
    _globComp.set(p, res);
  }
  return res === null || res[0].test(name) || res[1].test(name.toLowerCase());
}
// A glob's components against a path's, `**` standing for any number of them.
function globPathSelects(ps, cs) {
  if (ps.filter((p) => p !== '**').length > cs.length) return false;
  let at = [true, ...cs.map(() => false)];
  for (const p of ps) {
    let any = false;
    at = p === '**' ? at.map((v) => (any = any || v)) : at.map((v, j) => j > 0 && at[j - 1] && globCompSelects(p, cs[j - 1]));
  }
  return at[cs.length];
}
const GLOB_KEY_TEXT_RE = /id_(?:rsa|dsa|ecdsa|ed25519)/i;
// Does one brace-free alternative select a key? `files` is keyFilesUnder(root).
function globAltReadsKey(alt, root, files) {
  if (alt[0] === '!') return false;
  const comps = alt.split('/').filter((c) => c !== '');
  if (!comps.length) return false;
  const pure = (c) => /^[*?]+$/.test(c);
  const last = comps[comps.length - 1];
  // Anywhere, only a component spelling an algorithm (`id_rsa`, `id_ed25519*`): `id_*` is an ordinary glob in a code repo.
  if (GLOB_KEY_TEXT_RE.test(last) && ((KEY_BASENAME_RE.test(last.toLowerCase()) && !/\.pub$/i.test(last)) || globAltSelectsKey(last, ''))) return true;
  const dirs = comps.slice(0, -1).filter((c) => c !== '**');
  if (dirs.length && dirs[dirs.length - 1].toLowerCase() === '.aws' && (pure(last) || globCompSelects(last, 'credentials'))) return true;
  if (comps.every(pure)) return false;
  if (!alt.includes('/')) return files.some((f) => globCompSelects(last, path.basename(f)));
  // Outside the cwd ripgrep matches the absolute path, its empty first component included (`*/home/**`).
  if (files.some((f) => globPathSelects(comps, f.split('/')))) return true;
  return files.some((f) => [hookCwd, root, '/'].some((d) => {
    const base = d.endsWith('/') ? d : d + '/';
    return f.startsWith(base) && globPathSelects(comps, f.slice(base.length).split('/'));
  }));
}
// The Grep tool reads blanks, and commas outside braces, as setting patterns apart.
function commaPieces(p) {
  const out = [];
  let depth = 0;
  let from = 0;
  for (let i = 0; i < p.length; i++) {
    if (p[i] === '{') depth++;
    else if (p[i] === '}' && depth) depth--;
    else if (p[i] === ',' && depth === 0) { out.push(p.slice(from, i)); from = i + 1; }
  }
  out.push(p.slice(from));
  return out;
}
// null, 'key-read' or 'glob-too-complex'. The whole text and each of its patterns are judged.
function grepGlobKeyVerdict(grepPath, glob) {
  const root = path.resolve(hookCwd, expandHome(grepPath === '~' ? '~/' : grepPath || '.'));
  const files = keyFilesUnder(root);
  const pats = new Set([glob]);
  for (const w of glob.split(/\s+/)) { pats.add(w); for (const p of commaPieces(w)) pats.add(p); }
  let over = false;
  for (const pat of pats) {
    let alts = null;
    try { alts = expandBraces(pat); } catch (e) { if (!(e instanceof RangeError)) throw e; }
    if (alts === null) over = over || files.length > 0 || GLOB_KEY_TEXT_RE.test(pat);
    else if (alts.some((a) => globAltReadsKey(a, root, files))) return 'key-read';
  }
  return over ? 'glob-too-complex' : null;
}
// Grep tool: a glob selecting a protected name, or a glob whose directory part names a listed
// dir while the search root contains it (`{path: <repo>, glob: '**/secrets/**'}`).
function grepGlobSelectsSecret(grepPath, glob) {
  const segment = lastSegment(glob);
  const alts = expandBraces(segment) || [segment];
  if (alts.some(secretGlobSelectsName)) return true;
  const searchRoot = path.resolve(hookCwd, expandHome(grepPath || '.'));
  const comps = glob.split(/[\\/]+/);
  return secretInventory().roots.some((r) =>
    (r === searchRoot || r.startsWith(searchRoot + '/')) && comps.includes(path.basename(r)));
}

// `@file` (curl -d), `--flag=value`, `-Xvalue` → the operand that names the file. Upstream
// v1.14.0's helper, kept by dhx when GSD 1.19.0 folded it into operandNamesSecret (#5046): the
// operand loop below scans every cluster suffix itself, a superset of upstream's bundled-flag read.
function normalizeOperand(text) {
  let v = text;
  if (v.startsWith('@')) v = v.slice(1);
  if (v.startsWith('--')) {
    const eq = v.indexOf('=');
    if (eq !== -1) v = v.slice(eq + 1);
  } else if (/^-[A-Za-z]./.test(v)) {
    v = v.slice(2);
  }
  return v;
}

// ---------------------------------------------------------------------------
// Operand roles (dhx, 2026-10-09 — hooks docs/decisions.md row of that date)
// ---------------------------------------------------------------------------
// Which operands of a command are NOT files it reads: a grep-family PATTERN, a git message,
// pickaxe or --grep value, a check-ignore / ls-files pathspec NAME, an ssh identity being USED.
//
// INVARIANT: a misparse may leave a pattern CHECKED (a false deny) but must never leave a path
// SKIPPED. So each family reads its operands with the option grammar of the program that runs
// (getoptScan over a table taken from that tool and checked entry by entry against its own
// parser on 2026-10-09: git 2.54, GNU grep 3.11, the ugrep bundled in the claude binary,
// ripgrep 14.1, OpenSSH 9.6); a value-taking flag CONSUMES its value, so `grep -v -e -e <f>`
// gives the pattern `-e` and checks <f>; and an option a table does not know, a missing value,
// or a cluster letter that cannot share a word STOPS every further exemption for that command.
// A tool whose grammar cannot be checked here (ack, ag) gets at most the trivially safe shape.
// The tables are the trust boundary: an entry with the wrong class (a value-taker marked
// no-value, or the reverse) shifts which word is "the first positional" and can skip a file.
// Probe: tests/probes/probe-dhx-key-read-guard.js; corpus diff: scripts/key-guard-corpus-diff.js.
// No real-tool (strace) oracle backs the tables (operator ruling, hooks docs/decisions.md
// 2026-10-09 operand-roles row).

// The Bash command being judged — an rg config file named in it changes rg's argument list.
let bashCommandText = '';

// Classes: 0 takes no value; 1 takes a value (the rest of its cluster, else the next word);
// 2 optional value, attached only (`-Sx`, `--x=v`) — the next word is never taken.
function optSpec(shorts, longs, extra) {
  const s = Object.create(null);
  const l = Object.create(null);
  shorts.forEach((letters, cls) => { for (const ch of letters) s[ch] = cls; });
  longs.forEach((names, cls) => { for (const n of names.split(' ')) if (n) l[n] = cls; });
  return Object.assign({ s, l }, extra || {});
}

const END_OPTS = new Set(['--end-of-options']);

// One pass over operands[from..] the way the program's option parser reads them.
//   sp.posix    the first positional ends option parsing (OpenSSH, POSIX getopts, GNU grep
//               under POSIXLY_CORRECT, git grep)
//   sp.cluster  when set, only these no-value letters may share a word with another letter
//   sp.digits   a whole `-<n>` word is a no-value option (git's `-5`)
//   sp.nodash   option words written without a dash (git grep's `(` and `)`)
//   sp.endopts  words that end option parsing like `--`
//   sp.stdinDash  a lone `-` is a FILE (stdin), never the pattern (ugrep)
// Returns { opts: [{ name, at, val }], pos: [index…], stop } — `val` is { at, text } with
// `at` the option's own index when the value is attached, or null; `stop` is the index where
// the parse stopped being knowable, or -1. Nothing at or after `stop` is classified.
function getoptScan(operands, from, sp) {
  const opts = [];
  const pos = [];
  let optsOn = true;
  for (let i = from; i < operands.length; i++) {
    const t = operands[i].text;
    if (optsOn && sp.nodash && sp.nodash.has(t)) { opts.push({ name: t, at: i, val: null }); continue; }
    if (!optsOn || t === '-' || !t.startsWith('-')) {
      if (!(t === '-' && sp.stdinDash)) pos.push(i);
      if (sp.posix) optsOn = false;
      continue;
    }
    if (t === '--' || (sp.endopts && sp.endopts.has(t))) { optsOn = false; continue; }
    if (t.startsWith('--')) {
      const eq = t.indexOf('=');
      const name = eq === -1 ? t.slice(2) : t.slice(2, eq);
      const cls = sp.l[name];
      if (cls === undefined) return { opts, pos, stop: i };
      if (eq !== -1) { opts.push({ name: '--' + name, at: i, val: { at: i, text: t.slice(eq + 1) } }); continue; }
      if (cls === 1) {
        if (i + 1 >= operands.length) return { opts, pos, stop: i };
        opts.push({ name: '--' + name, at: i, val: { at: i + 1, text: operands[i + 1].text } });
        i++;
      } else opts.push({ name: '--' + name, at: i, val: null });
      continue;
    }
    if (sp.digits && /^-\d+$/.test(t)) { opts.push({ name: t, at: i, val: null }); continue; }
    let next = i;
    for (let j = 1; j < t.length; j++) {
      const ch = t[j];
      const cls = sp.s[ch];
      if (cls === undefined) return { opts, pos, stop: i };
      if (cls === 0) {
        if (sp.cluster && t.length > 2 && !sp.cluster.has(ch)) return { opts, pos, stop: i };
        opts.push({ name: '-' + ch, at: i, val: null });
        continue;
      }
      const rest = t.slice(j + 1);
      if (rest !== '') opts.push({ name: '-' + ch, at: i, val: { at: i, text: rest } });
      else if (cls === 2) opts.push({ name: '-' + ch, at: i, val: null });
      else {
        if (i + 1 >= operands.length) return { opts, pos, stop: i };
        opts.push({ name: '-' + ch, at: i, val: { at: i + 1, text: operands[i + 1].text } });
        next = i + 1;
      }
      break;
    }
    i = next;
  }
  return { opts, pos, stop: -1 };
}

// --- grep family -----------------------------------------------------------------------------
// A bare `grep` in the Claude Code Bash tool is a shell function that runs the ugrep built
// into the claude binary, unless an argument routes it to GNU grep (`-z`, `-Z`, `--null`,
// `--config`, …); `command grep`, `/usr/bin/grep`, `egrep` and `fgrep` are GNU, which also
// stops permuting under POSIXLY_CORRECT. The two disagree (ugrep reads a lone `-` as stdin,
// GNU as the pattern; GNU `-X` takes a value, ugrep's does not), so an operand is exempt only
// when EVERY model below reads it as a pattern. ugrep's table holds only names GNU also has:
// a name GNU lacks stops the GNU model, so ugrep-only entries could never add an exemption.
const GREP_GNU = optSpec(['0123456789EFGHILPRTUVZabchilnoqrsuvwxyz', 'ABCDXdefm', ''], [
  'basic-regexp binary byte-offset count dereference-recursive extended-regexp files-with-matches ' +
  'files-without-match fixed-strings help ignore-case initial-tab invert-match line-buffered line-number ' +
  'line-regexp no-filename no-group-separator no-ignore-case no-messages null null-data only-matching ' +
  'perl-regexp quiet recursive silent text version with-filename word-regexp',
  'after-context before-context binary-files context devices directories exclude exclude-dir ' +
  'exclude-from file group-separator include label max-count regexp',
  'color colour']);
const GREP_MODELS = [
  GREP_GNU,
  Object.assign({}, GREP_GNU, { posix: true }),
  optSpec(['0123456789EFGHILPRTUVXabchilnoqrsuvwxyz', 'ABCDdefm', 'Z'], [
    'basic-regexp binary byte-offset count dereference-recursive extended-regexp files-with-matches ' +
    'files-without-match fixed-strings ignore-case initial-tab invert-match line-buffered line-number ' +
    'line-regexp no-filename no-group-separator no-messages null null-data only-matching perl-regexp ' +
    'quiet recursive silent text version with-filename word-regexp',
    'after-context before-context binary-files context devices directories exclude exclude-dir ' +
    'exclude-from file help include label max-count regexp',
    'color colour group-separator'], { stdinDash: true }),
];
const GREP_FAMILY = new Set(['grep', 'egrep', 'fgrep']);
const RG = optSpec(['.0FHILNPSUVabchilnopqsuvwxz', 'ABCEMTdefgjmrt', ''], [
  'auto-hybrid-regex binary block-buffered byte-offset case-sensitive column count count-matches crlf ' +
  'debug files files-with-matches files-without-match fixed-strings follow glob-case-insensitive heading ' +
  'help hidden ignore-case ignore-file-case-insensitive include-zero invert-match json line-buffered ' +
  'line-number line-regexp max-columns-preview mmap multiline multiline-dotall no-auto-hybrid-regex ' +
  'no-binary no-block-buffered no-byte-offset no-column no-config no-context-separator no-crlf ' +
  'no-encoding no-filename no-fixed-strings no-follow no-glob-case-insensitive no-heading no-hidden ' +
  'no-ignore no-ignore-dot no-ignore-exclude no-ignore-file-case-insensitive no-ignore-files ' +
  'no-ignore-global no-ignore-messages no-ignore-parent no-ignore-vcs no-include-zero no-invert-match ' +
  'no-json no-line-buffered no-line-number no-max-columns-preview no-messages no-mmap no-multiline ' +
  'no-multiline-dotall no-one-file-system no-pcre2 no-pcre2-unicode no-pre no-require-git ' +
  'no-search-zip no-sort-files no-stats no-text no-trim no-unicode null null-data one-file-system ' +
  'only-matching passthru pcre2 pcre2-version pretty quiet search-zip smart-case sort-files stats ' +
  'stop-on-nonmatch text trace trim type-list unrestricted version vimgrep with-filename word-regexp',
  'after-context before-context color colors context context-separator dfa-size-limit encoding engine ' +
  'field-context-separator field-match-separator file generate glob hostname-bin hyperlink-format iglob ' +
  'ignore-file max-columns max-count max-depth max-filesize path-separator pre pre-glob regex-size-limit ' +
  'regexp replace sort sortr threads type type-add type-clear type-not',
  '']);
const PATTERN_FLAGS = new Set(['-e', '--regexp']);
const PATTERN_FILE_FLAGS = new Set(['-f', '--file']);

// Operands one grep model reads as patterns: every -e / --regexp value, and — only when no
// -e / -f was given and the parse never stopped — the first positional.
function patternSkips(operands, sp) {
  const r = getoptScan(operands, 0, sp);
  const skip = new Set();
  let given = false;
  for (const o of r.opts) {
    if (PATTERN_FLAGS.has(o.name)) { given = true; if (o.val) skip.add(o.val.at); }
    else if (PATTERN_FILE_FLAGS.has(o.name)) given = true;
  }
  if (!given && r.stop === -1 && r.pos.length) skip.add(r.pos[0]);
  return skip;
}

function intersect(sets) {
  return new Set([...sets[0]].filter((x) => sets.every((s) => s.has(x))));
}

// --- ssh family ------------------------------------------------------------------------------
// OpenSSH getopt strings (ssh, scp, sftp) and ssh-copy-id's `getopts`; none permutes — scp's
// options end at its first file, so `scp x -i <f> host:` copies <f>. ssh alone reads options
// again after the destination, up to the remote command.
const SSH_SPECS = {
  ssh: optSpec(['1246ACGKMNTVXYafgknqstvxy', 'BDEFIJLOPQRSWbceilmopw', ''], ['', '', ''], { posix: true }),
  scp: optSpec(['12346ABCORTdfpqrstv', 'DFJMPSXcilo', ''], ['', '', ''], { posix: true }),
  sftp: optSpec(['1246ACNafhpqrv', 'BDFJPRSXbcilos', ''], ['', '', ''], { posix: true }),
  'ssh-copy-id': optSpec(['?fhnsx', 'Fiopt', ''], ['', '', ''], { posix: true }),
};

// index → the strings an identity value must not name as a configured secret. The KEY class
// passes (the key is being used); a configured secret is never an identity, and ssh-copy-id
// cats `<value>.pub` (its -n prints it).
function identityValues(base, operands) {
  const out = new Map();
  const sp = SSH_SPECS[base];
  const scans = [getoptScan(operands, 0, sp)];
  if (base === 'ssh' && scans[0].stop === -1 && scans[0].pos.length) {
    scans.push(getoptScan(operands, scans[0].pos[0] + 1, sp));
  }
  for (const r of scans) {
    for (const o of r.opts) {
      if (!o.val) continue;
      const v = o.val.text;
      if (o.name !== '-i' && !(o.name === '-o' && /^identityfile(?:\s*=\s*|\s+)/i.test(v))) continue;
      out.set(o.val.at, base === 'ssh-copy-id' && o.name === '-i' && !v.endsWith('.pub') ? [v, v + '.pub'] : [v]);
    }
  }
  return out;
}

// --- git -------------------------------------------------------------------------------------
// Options before the subcommand: a value option's word is consumed, so
// `git --namespace check-ignore diff --no-index /dev/null <f>` runs `diff`, not check-ignore.
// --version / --help / -v / -h print and exit, and any other option stops: no exemption.
const GIT_GLOBAL = optSpec(['pP', 'Cc', ''], [
  'bare glob-pathspecs icase-pathspecs literal-pathspecs no-advice no-lazy-fetch no-optional-locks ' +
  'no-pager no-replace-objects noglob-pathspecs paginate',
  'attr-source config-env git-dir namespace work-tree',
  'exec-path'], { posix: true });

// parse-options subcommands: generated from `git <sub> -h`, each of the 449 entries checked
// with `git <sub> <opt> --zzbogus` (git reports the unknown option only when <opt> did not take
// the next word). Two help-text misreads were corrected that way: commit --fixup takes a value,
// and grep has no -N. commit's --allow-empty[-message] and tag's --with[out] are hidden.
const GIT_SUB = {
  'commit': optSpec(["aeinopqsvz", "CFUcmt", "Su"],
    ["ahead-behind all allow-empty allow-empty-message amend branch dry-run edit include interactive long no-ahead-behind no-all no-allow-empty no-allow-empty-message no-amend no-author no-branch no-cleanup no-date no-dry-run no-edit no-file no-fixup no-gpg-sign no-include no-interactive no-long no-message no-null no-only no-patch no-pathspec-file-nul no-pathspec-from-file no-porcelain no-post-rewrite no-quiet no-reedit-message no-reset-author no-reuse-message no-short no-signoff no-squash no-status no-template no-trailer no-untracked-files no-verbose no-verify null only patch pathspec-file-nul porcelain post-rewrite quiet reset-author short signoff status verbose verify", "author cleanup date file fixup inter-hunk-context message pathspec-from-file reedit-message reuse-message squash template trailer unified", "gpg-sign untracked-files"],
    { endopts: END_OPTS }),
  'tag': optSpec(["adefilsv", "Fmu", "n"],
    ["annotate create-reflog delete edit force ignore-case list no-annotate no-cleanup no-color no-column no-create-reflog no-edit no-file no-force no-format no-ignore-case no-local-user no-omit-empty no-points-at no-sign no-sort no-trailer omit-empty sign verify", "cleanup contains file format local-user merged message no-contains no-merged points-at sort trailer with without", "color column"],
    { endopts: END_OPTS }),
  'merge': optSpec(["enqv", "FXms", "S"],
    ["abort allow-unrelated-histories autostash commit compact-summary continue edit ff ff-only no-abort no-allow-unrelated-histories no-autostash no-cleanup no-commit no-compact-summary no-continue no-edit no-ff no-gpg-sign no-into-name no-log no-message no-overwrite-ignore no-progress no-quiet no-quit no-rerere-autoupdate no-signoff no-squash no-stat no-strategy no-strategy-option no-summary no-verbose no-verify no-verify-signatures overwrite-ignore progress quiet quit rerere-autoupdate signoff squash stat summary verbose verify verify-signatures", "cleanup file into-name message strategy strategy-option", "gpg-sign log"],
    { endopts: END_OPTS }),
  'stash': optSpec(["Sakpqu", "Um", ""],
    ["all auto-advance include-untracked keep-index no-all no-auto-advance no-include-untracked no-keep-index no-message no-patch no-pathspec-file-nul no-pathspec-from-file no-quiet no-staged patch pathspec-file-nul quiet staged", "inter-hunk-context message pathspec-from-file unified", ""],
    { endopts: END_OPTS }),
  'notes': optSpec(["ef", "CFcm", ""],
    ["allow-empty edit force no-allow-empty no-edit no-force no-separator no-stripspace stripspace", "file message reedit-message reuse-message", "separator"],
    { endopts: END_OPTS }),
  'ls-files': optSpec(["cdfikmostuvz", "Xx", ""],
    ["cached debug deduplicate deleted directory empty-directory eol error-unmatch exclude-standard full-name ignored killed modified no-abbrev no-cached no-debug no-deduplicate no-deleted no-directory no-empty-directory no-eol no-error-unmatch no-exclude-per-directory no-ignored no-killed no-modified no-others no-recurse-submodules no-resolve-undo no-sparse no-stage no-unmerged no-with-tree others recurse-submodules resolve-undo sparse stage unmerged", "exclude exclude-from exclude-per-directory format with-tree", "abbrev"],
    { endopts: END_OPTS }),
  'check-ignore': optSpec(["nqvz", "", ""],
    ["index no-index no-non-matching no-quiet no-stdin no-verbose non-matching quiet stdin verbose", "", ""],
    { endopts: END_OPTS }),
  'grep': optSpec(["0123456789EFGHILPWachilnopqrvwz", "ABCefm", "O"],
    ["all-match and basic-regexp break cached column count exclude-standard ext-grep extended-regexp files-with-matches files-without-match fixed-strings full-name function-context heading ignore-case index invert-match line-number name-only no-all-match no-basic-regexp no-break no-cached no-color no-column no-context no-count no-exclude-standard no-ext-grep no-extended-regexp no-files-with-matches no-files-without-match no-fixed-strings no-full-name no-function-context no-heading no-ignore-case no-index no-invert-match no-line-number no-max-count no-name-only no-null no-only-matching no-open-files-in-pager no-perl-regexp no-quiet no-recurse-submodules no-recursive no-show-function no-text no-textconv no-threads no-untracked no-word-regexp not null only-matching or perl-regexp quiet recurse-submodules recursive show-function text textconv untracked word-regexp", "after-context before-context context max-count max-depth threads", "color open-files-in-pager"],
    { posix: true, nodash: new Set(['(', ')']), endopts: END_OPTS }),
};

// Revision / diff options (log, show, diff, rev-list, shortlog) have no table in git: each
// entry was classified with `git <sub> <opt> -G zzqqxx` (exit 0 only when <opt> took nothing)
// and `git <sub> <opt> <v> -G zzqqxx`, per subcommand, keeping entries every subcommand
// agrees on. Only the diff letters below share a word (`-pS x`); a rev-only letter in a
// cluster is refused by git and stops the scan here. -B -C -M -U -X take only an attached
// value (`-M50%`).
const REV_LONG = [
  'abbrev abbrev-commit all all-match alternate-refs ancestry-path author-date-order basic-regexp binary ' +
  'bisect boundary branches break-rewrites cc check cherry cherry-mark cherry-pick children ' +
  'clear-decorations color color-moved color-words compact-summary count cumulative date-order dd ' +
  'decorate default-prefix dense dirstat dirstat-by-file do-walk exclude-first-parent-only exit-code ' +
  'expand-tabs ext-diff extended-regexp find-copies find-copies-harder find-renames first-parent ' +
  'fixed-strings follow full-diff full-history full-index function-context graph histogram ' +
  'i-still-use-this ignore-all-space ignore-blank-lines ignore-cr-at-eol ignore-missing ' +
  'ignore-space-at-eol ignore-space-change ignore-submodules in-commit-order indent-heuristic ' +
  'indexed-objects invert-grep irreversible-delete ita-invisible-in-index ita-visible-in-index left-only ' +
  'left-right log-size mailmap merge-base merges minimal name-only name-status no-abbrev ' +
  'no-abbrev-commit no-color no-color-moved no-color-moved-ws no-compact-summary no-decorate ' +
  'no-decorate-refs no-decorate-refs-exclude no-diff-merges no-exit-code no-expand-tabs no-ext-diff ' +
  'no-find-copies-harder no-follow no-full-index no-function-context no-i-still-use-this ' +
  'no-indent-heuristic no-mailmap no-max-parents no-merges no-min-parents no-notes no-object-names ' +
  'no-patch no-prefix no-quiet no-relative no-rename-empty no-renames no-source no-standard-notes ' +
  'no-text no-textconv no-use-mailmap no-walk not notes numstat object-names objects objects-edge ' +
  'oneline parents patch patch-with-raw patch-with-stat patience perl-regexp pickaxe-all pickaxe-regex ' +
  'pretty quiet raw reflog regexp-ignore-case relative remerge-diff remotes rename-empty reverse ' +
  'right-only root shortstat show-linear-break show-notes show-notes-by-default show-pulls ' +
  'show-signature simplify-by-decoration simplify-merges single-worktree source sparse standard-notes ' +
  'stat stdin submodule summary tags text textconv topo-order unified unpacked use-mailmap walk-reflogs ' +
  'word-diff',
  'after anchored author before committer date decorate-refs decorate-refs-exclude diff-filter ' +
  'diff-merges dst-prefix encoding exclude glob grep ignore-matching-lines inter-hunk-context ' +
  'line-prefix max-count max-depth output output-indicator-context output-indicator-new ' +
  'output-indicator-old rotate-to since since-as-filter skip skip-to src-prefix stat-count ' +
  'stat-graph-width stat-name-width stat-width until word-diff-regex',
  'format'];
const REV = optSpec(['DEFPRWabcgimpqrstuvwz', 'GILOSln', 'BCMUX'], REV_LONG,
  { cluster: new Set('DRWabpsuwz'), digits: true, endopts: END_OPTS });
// shortlog parses its own options first: -n is --numbered, -c / --committer group by
// committer (no value — so --committer is NOT a pattern flag there), -w[<w>] wraps.
const REV_SHORTLOG = optSpec(['DEFPRWabcegimnpqrstuvwz', 'GILOSl', 'BCMUXw'],
  [REV_LONG[0] + ' committer email numbered summary no-committer no-email no-numbered no-summary',
    REV_LONG[1].replace(/(^| )committer(?= |$)/, ' ') + ' group', REV_LONG[2]],
  { cluster: new Set('DRWabcenpsuwz'), digits: true, endopts: END_OPTS });
// The flags whose VALUE is a search string, per subcommand. rev-list rejects -S/-G; shortlog
// has no --committer value.
const REV_PATTERN_FLAGS = {
  log: new Set(['-S', '-G', '--grep', '--author', '--committer']),
  show: new Set(['-S', '-G', '--grep', '--author', '--committer']),
  diff: new Set(['-S', '-G']),
  'rev-list': new Set(['--grep', '--author', '--committer']),
  shortlog: new Set(['--grep', '--author']),
};
const MESSAGE_FLAGS = new Set(['-m', '--message']);
const LS_FILES_PATTERN_FLAGS = new Set(['-x', '--exclude']);

function gitExempt(operands) {
  const skip = new Set();
  const g = getoptScan(operands, 0, GIT_GLOBAL);
  if (g.stop !== -1 || !g.pos.length) return skip;
  const at = g.pos[0];
  const sub = operands[at].text;
  const take = (r, names) => { for (const o of r.opts) if (o.val && names.has(o.name)) skip.add(o.val.at); };
  if (sub === 'check-ignore' || sub === 'ls-files') {
    // Pathspecs are names, never contents (GSD 1.16.0 #4856 made the same call); ls-files'
    // -X / --exclude-from / --exclude-per-directory values ARE read, so they stay checked.
    const r = getoptScan(operands, at + 1, GIT_SUB[sub]);
    for (const i of r.pos) skip.add(i);
    if (sub === 'ls-files') take(r, LS_FILES_PATTERN_FLAGS);
  } else if (sub === 'commit' || sub === 'tag' || sub === 'merge') {
    take(getoptScan(operands, at + 1, GIT_SUB[sub]), MESSAGE_FLAGS);
  } else if (sub === 'stash') {
    let k = at + 1;
    const t = k < operands.length ? operands[k].text : '';
    if (t === 'push' || t === 'save' || t === 'store') k++;
    else if (t !== '' && !t.startsWith('-')) return skip;
    take(getoptScan(operands, k, GIT_SUB.stash), MESSAGE_FLAGS);
  } else if (sub === 'notes') {
    let k = at + 1;
    if (k < operands.length && operands[k].text === '--ref') k += 2;
    else if (k < operands.length && operands[k].text.startsWith('--ref=')) k++;
    const t = k < operands.length ? operands[k].text : '';
    if (t === 'add' || t === 'append') take(getoptScan(operands, k + 1, GIT_SUB.notes), MESSAGE_FLAGS);
  } else if (sub === 'grep') {
    // The pattern is the first word after the options — git grep refuses any option after it
    // — unless -e gave one; -f's file is read, like grep's.
    const r = getoptScan(operands, at + 1, GIT_SUB.grep);
    let given = false;
    for (const o of r.opts) {
      if (o.name === '-e') { given = true; if (o.val) skip.add(o.val.at); }
      else if (o.name === '-f') given = true;
    }
    if (!given && r.stop === -1 && r.pos.length) skip.add(r.pos[0]);
  } else if (REV_PATTERN_FLAGS[sub]) {
    // Revisions and pathspecs stay checked: `git show HEAD:<f>`, `git log -p -- <f>` and
    // `git log -L 1,5:<f>` print committed content.
    take(getoptScan(operands, at + 1, sub === 'shortlog' ? REV_SHORTLOG : REV), REV_PATTERN_FLAGS[sub]);
  }
  return skip;
}

// `rg` prepends the arguments of the file RIPGREP_CONFIG_PATH names, which can supply the
// pattern (making the first positional a FILE) or leave a value flag hanging: no exemption.
function rgConfigInPlay(operands) {
  if (operands.some((w) => w.text === '--no-config')) return false;
  return /RIPGREP_CONFIG_PATH/.test(bashCommandText) || !!process.env.RIPGREP_CONFIG_PATH;
}

// { skip: Set<index> never checked, keyUse: Map<index, string[]> checked for the configured-
// secret class only }. Any internal error exempts nothing.
function operandRoles(base, operands) {
  const none = () => ({ skip: new Set(), keyUse: new Map(), asFile: new Set() });
  const roles = none();
  try {
    if (GREP_FAMILY.has(base)) {
      roles.skip = intersect(GREP_MODELS.map((sp) => patternSkips(operands, sp)));
      grepFilterRoles(operands, roles);
    }
    else if (base === 'rg') { if (!rgConfigInPlay(operands)) roles.skip = patternSkips(operands, RG); }
    // ag (not installed; grammar unchecked) reads its first argument as the query when no
    // argument is an option. ack gets nothing: ~/.ackrc, a project .ackrc and ACK_OPTIONS can
    // supply --match, which turns even a flag-free first argument into a file.
    else if (base === 'ag') { if (operands.length && !operands.some((w) => w.text.startsWith('-'))) roles.skip.add(0); }
    else if (SSH_SPECS[base]) roles.keyUse = identityValues(base, operands);
    else if (base === 'git') roles.skip = gitExempt(operands);
  } catch {
    return none();
  }
  return roles;
}

// K33: the directory a grep -r / rg reads when given no file operand. GNU grep and the bundled ugrep search `.` with
// -r / -R / --recursive / --dereference-recursive / -d recurse and no file operand, whatever stdin is; rg searches `.`
// with no path operand unless its stdin is a pipe or a redirect (`--files` lists names and reads none). Read with each
// grep model, true when any reads it so; a parse that stops counts when a word there could ask for recursion.
const GREP_RECURSE = new Set(['-r', '-R', '--recursive', '--dereference-recursive']);
// The command behind a segment's leading reserved words (`do`, `then`, `!` …), or null when it starts with none.
function behindKeywords(words) {
  let i = 0;
  while (i < words.length && words[i].quoted === 'none' && !words[i].frags && LEADING_KEYWORDS.has(words[i].text)) i++;
  return i === 0 ? null : resolveCommand(words.slice(i));
}
const GREP_RECURSE_WORD_RE = /^-[^-]*[rRd]|^--(?:recursive|dereference-recursive|directories)/;
function readsImplicitRoot(base, operands, stdinFed) {
  if (GREP_FAMILY.has(base)) {
    return GREP_MODELS.some((sp) => {
      const r = getoptScan(operands, 0, sp);
      if (r.stop !== -1) return operands.some((w) => GREP_RECURSE_WORD_RE.test(w.text));
      const rec = r.opts.some((o) => GREP_RECURSE.has(o.name)
        || ((o.name === '-d' || o.name === '--directories') && o.val !== null && o.val.text === 'recurse'));
      if (!rec) return false;
      // A lone `-` is stdin to ugrep (`stdinDash`), so it reads no directory there.
      if (sp.stdinDash && operands.some((w) => w.text === '-')) return false;
      const pat = patternSkips(operands, sp);
      return r.pos.every((i) => pat.has(i));
    });
  }
  if (base !== 'rg' || stdinFed()) return false;
  const r = getoptScan(operands, 0, RG);
  if (r.stop !== -1) return true;
  if (r.opts.some((o) => o.name === '--files' || o.name === '--type-list')) return false;
  const pat = patternSkips(operands, RG);
  return r.pos.every((i) => pat.has(i));
}

// The configured-secret half of namesKey, for operands the key class may pass (key use).
function namesConfiguredSecret(tok) {
  if (typeof tok !== 'string' || tok === '' || !secretPrefilter(tok)) return false;
  for (const frag of wordFragments(tok)) {
    if (frag === '') continue;
    const colon = frag.lastIndexOf(':');
    const tail = colon === -1 ? null : frag.slice(colon + 1);
    if (fragmentNamesSecret(frag) || (tail !== null && fragmentNamesSecret(tail))) { secretHit = true; return true; }
  }
  return false;
}

// ---------------------------------------------------------------------------
// Grep glob analysis
// ---------------------------------------------------------------------------

// Expand `{a,b,…}` (nested allowed) into the list of alternatives, or null
// when the list would exceed MAX_GLOB_ALTERNATIVES. Malformed braces are
// treated literally.
function expandBraces(glob) {
  const open = glob.indexOf('{');
  if (open === -1) return [glob];
  let depth = 0;
  let close = -1;
  const commas = [];
  for (let i = open; i < glob.length; i++) {
    const ch = glob[i];
    if (ch === '{') depth++;
    else if (ch === '}') {
      depth--;
      if (depth === 0) { close = i; break; }
    } else if (ch === ',' && depth === 1) commas.push(i);
  }
  if (close === -1) return [glob];
  const pre = glob.slice(0, open);
  const post = glob.slice(close + 1);
  const inner = glob.slice(open + 1, close);
  const parts = [];
  let start = 0;
  for (const c of commas) {
    parts.push(inner.slice(start, c - open - 1));
    start = c - open;
  }
  parts.push(inner.slice(start));
  const out = [];
  for (const part of parts) {
    const expanded = expandBraces(pre + part + post);
    if (expanded === null) return null;
    for (const alt of expanded) {
      out.push(alt);
      if (out.length > MAX_GLOB_ALTERNATIVES) return null;
    }
  }
  return out;
}

// Anchored regex for one brace-free glob alternative that selects exactly the names bash's
// pattern matches (`*` → `[^/]*`, `?` → `[^/]`, `\x` → `x`, brackets per dhx/lib/bash-bracket.js —
// hooks docs/decisions.md 2026-10-27); a form the parser throws on reaches the callers' catch.
// Each bracket becomes the exact set of ASCII characters bash's class selects, plus its own
// non-ASCII members (a POSIX class adds every non-ASCII character to a positive class, and none is
// excluded from a negated one beyond its listed members). `variants`: the name may sit on disk in
// any letter case, so an ASCII letter also matches in its other case — spelled out here, never left
// to the `i` flag, whose Unicode folding also equates `ſ` with `s` and `K` (Kelvin) with `k`.
function globAltToRegex(alt, variants) {
  const cps = Array.from(alt);
  const lit = (c) => (/[\\^$.*+?()[\]{}|/]/.test(c) ? '\\' + c : c);
  const mem = (c) => {
    const p = c.codePointAt(0);
    return p < 0x20 || p === 0x7f ? '\\u{' + p.toString(16) + '}' : (/[\\\]\[^-]/.test(c) ? '\\' + c : c);
  };
  const other = (c) => (/^[a-z]$/.test(c) ? c.toUpperCase() : /^[A-Z]$/.test(c) ? c.toLowerCase() : c);
  const letter = (c) => (variants && other(c) !== c ? '[' + c + other(c) + ']' : lit(c));
  let out = '^';
  for (let i = 0; i < cps.length; i++) {
    const ch = cps[i];
    if (ch === '*') { if (!out.endsWith('[^/]*')) out += '[^/]*'; }   // K45: a run is one star
    else if (ch === '?') out += '[^/]';
    else if (ch === '[') {
      const b = parseBracket(cps, i);
      if (b === null) { out += '\\['; continue; }
      i = b.end - 1;
      const listed = (c) => {
        const p = c.codePointAt(0);
        return b.members.includes(c) || b.ranges.some(([lo, hi]) => lo.codePointAt(0) <= p && p <= hi.codePointAt(0));
      };
      const selects = (c) => listed(c) !== b.negated;   // bash's verdict on one ASCII character
      let ascii = '';
      for (let p = 0; p < 0x80; p++) {
        const c = String.fromCharCode(p);
        if (c !== '/' && (selects(c) || (variants && selects(other(c))))) ascii += mem(c);
      }
      const wideMembers = b.members.filter((c) => c.codePointAt(0) >= 0x80).map(mem).join('') +
        b.ranges.filter(([, hi]) => hi.codePointAt(0) >= 0x80)
          .map(([lo, hi]) => (lo.codePointAt(0) < 0x80 ? '\\u{80}' : mem(lo)) + '-' + mem(hi)).join('');
      const wide = b.negated ? '[^\\u{0}-\\u{7f}' + wideMembers + ']'
        : (b.nonAscii ? '[\\u{80}-\\u{10ffff}]' : wideMembers === '' ? '' : '[' + wideMembers + ']');
      out += '(?:[' + ascii + ']' + (wide === '' ? '' : '|' + wide) + ')';
    } else if (ch === '\\' && i + 1 < cps.length) out += letter(cps[++i]);
    else out += letter(ch);
  }
  return new RegExp(out + '$', 'u');
}

// Does this single brace-free glob alternative select a protected key name? `alt` is as typed;
// `full` is the whole lower-cased fragment: a pure wildcard counts only inside a `.ssh` directory.
// Two readings, either one selecting is enough (hooks docs/decisions.md 2026-10-27): bash
// matching a key name on disk in any letter case, and bash under nocaseglob, which folds the
// pattern, range ends included, before matching (`[e-R]` folds to `[e-r]`).
function globAltSelectsKey(alt, full) {
  if (alt === '') return false;
  if (/^[*?]+$/.test(alt) && !/(^|[\\/])\.ssh[\\/]/.test(full || '')) return false;
  let res;
  try {
    res = [globAltToRegex(alt, true), globAltToRegex(foldCase(alt))];
  } catch {
    return true; // a pattern the translator cannot build — deny is the safe side
  }
  return keyProbes().some((probe) => res.some((re) => re.test(probe)));
}

// classifyGrepGlob, with a glob of so many brace groups that expanding them
// overflows the stack denied as `glob-too-complex`.
function grepGlobVerdict(glob) {
  try {
    return classifyGrepGlob(glob);
  } catch (e) {
    if (e instanceof RangeError) return 'glob-too-complex';
    throw e;
  }
}

// Returns null (allowed), 'key-read', or 'glob-too-complex'.
function classifyGrepGlob(glob) {
  // Segment via the SAME `lastSegment` helper Read/Bash use (namesKey),
  // rather than a hand-rolled forward-slash-only split — the two used to
  // diverge on a backslash-bearing glob (`config\.env`), which `lastSegment`
  // reduces to `.env` but a `/`-only split left untouched, letting it escape
  // this arm's predicate while Read/Bash still blocked it.
  // The last segment as typed: globAltSelectsKey matches it against the lower-case
  // KEY_PROBES in any letter case, so `ID_RSA*` selects the key namespace on
  // case-insensitive filesystems (folding here first would reverse a range like `[Z-a]`).
  const segment = lastSegment(glob);
  const alts = expandBraces(segment);
  if (alts === null) return 'glob-too-complex';
  return alts.some((a) => globAltSelectsKey(a, glob.toLowerCase())) ? 'key-read' : null;
}

// ---------------------------------------------------------------------------
// Bash command scan — dollar-quoting and pass 1: tokenizer (shared: dhx/lib/shell-tokenize.js)
// ---------------------------------------------------------------------------

// Node compile cache for the ./lib modules below (the deny re-evaluator is most of the
// per-call compile work): best effort, never fatal. hooks docs/decisions.md 2026-10-07.
// Never under procfs: node 24's recursive mkdir loops forever there (measured — every Bash
// call would hang), so the nearest existing ancestor is realpath'd and /proc refused.
try {
  const ccDir = path.resolve(process.env.DHX_NODE_COMPILE_CACHE ||
    path.join(process.env.XDG_CACHE_HOME || path.join(os.homedir(), '.cache'), 'dhx', 'node-compile-cache'));
  let anc = ccDir;
  while (!fs.existsSync(anc) && path.dirname(anc) !== anc) anc = path.dirname(anc);
  if (!/^\/proc(?:\/|$)/.test(fs.realpathSync(anc))) require('module').enableCompileCache(ccDir);
} catch { /* an older node, or an unwritable cache: compile as before */ }
// The tokenizer's internal entry points: each reading is passed explicitly, and the reader
// budget is the one this scan sets per command.
const {
  tokenizeReading, READINGS, setHeredocReading, braceTagSeen, clearBraceTagRead, setAsBefore,
  setReaderBudget, readerBudget, SCAN_BUDGET_SPENT,
} = require('./lib/shell-tokenize.js');
// The gate's substitution ends (K22): the compat entry point, on its own budget, under bash's reading.
const { findParenClose } = require('./lib/shell-tokenize.js');
// The deny re-evaluator (see header) runs on the same tokenizer.
const denyRules = require('./lib/deny-rules.js');
// The FILLED VALUES pass (K13) reads the same extractor the deny re-evaluator loads.
const { extractCommands } = require('./lib/shell-commands.js');
// Bash bracket-expression syntax for globAltToRegex (K10 in the vendor script).
const { parseBracket, foldCase } = require('./lib/bash-bracket.js');

// ---------------------------------------------------------------------------
// Bash command scan — pass 2: per-segment evaluation
// ---------------------------------------------------------------------------

// Option characters of a bundled short cluster (`-2nif`).
const CLUSTER_FLAG_CHAR_RE = /[A-Za-z0-9]/;

// True when an operand word names a secret file. `@file` (curl -d) and
// `--flag=value` are stripped to the value. In a single-dash word
// (`/^-[^-]./`, so `-2if.env` counts too) the value of a bundled cluster
// starts right after its run of option characters (#5046): `-if.env` holds
// `.env`, `-nf=.env` holds `.env` after the `=`. That value is checked as
// well as the historical two-character strip, so the verdict is never looser
// than base and costs a fixed number of `namesKey` calls (at most three,
// whatever the word's length). The option run also swallows a value's leading
// letters and digits, so `-fapp.env` is denied although `cat app.env` is not:
// a fail-safe false positive, pinned in tests.
function operandNamesSecret(text) {
  let v = text;
  if (v.startsWith('@')) v = v.slice(1);
  if (v.startsWith('--')) {
    const eq = v.indexOf('=');
    if (eq !== -1) v = v.slice(eq + 1);
    return namesKeyOperand(v);
  }
  if (!/^-[^-]./.test(v)) return namesKeyOperand(v);
  if (namesKeyOperand(v.slice(2))) return true;
  let end = 1;
  while (end < v.length && CLUSTER_FLAG_CHAR_RE.test(v[end])) end++;
  if (end > 2 && namesKeyOperand(v.slice(end))) return true;
  return v[end] === '=' && namesKeyOperand(v.slice(end + 1));
}

const ASSIGNMENT_RE = /^[A-Za-z_][A-Za-z0-9_]*=/;

// `-c`, or a combined short flag ending in `c` (`-lc`, `-ec`, `-euc`): mode c.
const DASH_C_RE = /^-[A-Za-z]*c$/;

const GROUPING_SEPS = new Set(['(', ')', '{', '}']);

// How many words the option `word` occupies for wrapper `spec`: 2 when it
// takes a separate value word, else 1.
function wrapperOptionWidth(word, spec) {
  if (word.startsWith('--')) {
    if (word.includes('=')) return 1;
    // getopt_long takes an exact match over any longer option it prefixes
    // (`sudo --login` is not `--login-class`), else any unambiguous prefix (`--adj 5`).
    if ((spec.flags || []).includes(word)) return 1;
    return word.length > 2 && (spec.long || []).some((l) => l.startsWith(word)) ? 2 : 1;
  }
  const valued = spec.short || '';
  for (let i = 1; i < word.length; i++) {
    if (valued.includes(word[i])) return i === word.length - 1 ? 2 : 1; // `-n5` carries its value
  }
  return 1;
}

// Index of the first word after a wrapper's own options, assignments and
// positional operands (`-n 5`, `-i A=1`, `-s KILL 5`, `--`).
function skipWrapperArgs(words, start, spec) {
  let idx = start;
  let optionsEnded = false;
  while (idx < words.length) {
    const text = words[idx].text;
    if (spec.assigns && ASSIGNMENT_RE.test(text)) {
      idx++;
    } else if (!optionsEnded && text === '--') {
      optionsEnded = true;
      idx++;
    } else if (!optionsEnded && text.length > 1 && text.startsWith('-')) {
      idx += wrapperOptionWidth(text, spec);
    } else {
      break;
    }
  }
  if (!spec.operands) return idx;
  idx = Math.min(idx + spec.operands, words.length);
  // `timeout 5 -- cmd`: some getopt builds still accept `--` after DURATION.
  return idx < words.length && words[idx].text === '--' ? idx + 1 : idx;
}

// Command base + operands after leading `VAR=val` assignments and prefix
// wrappers with their own options (`sudo -u root`, `env -i VAR=x`,
// `timeout -s KILL 5`, `nice -n 5`, …), or null when nothing but prefixes remain.
function resolveCommand(words) {
  let idx = 0;
  while (idx < words.length && ASSIGNMENT_RE.test(words[idx].text)) idx++;
  while (idx < words.length) {
    const spec = WRAPPERS.get(lastSegment(words[idx].text).toLowerCase());
    if (!spec) break;
    idx = skipWrapperArgs(words, idx + 1, spec);
  }
  if (idx >= words.length) return null;
  return { base: lastSegment(words[idx].text).toLowerCase(), operands: words.slice(idx + 1) };
}

/**
 * Rescan only the command-valued -c keys selected by #5045. This deliberately
 * does not resolve config files, --config-env/GIT_CONFIG_* values, or other
 * executing keys (diff drivers, filters, credential helpers, ssh, gpg).
 * Those are documented gaps, not a promise of complete Git config analysis.
 * Global option values and subcommand arguments are data, not more -c flags.
 */
function scanGitConfig(operands, depth) {
  for (const config of walkGitGlobals(operands).configs) {
    const eq = config.indexOf('=');
    if (eq === -1) continue;
    const key = config.slice(0, eq).toLowerCase();
    const value = config.slice(eq + 1);
    let script;
    if (key.startsWith('alias.') && value.startsWith('!')) script = value.slice(1);
    else if (key === 'diff.external') script = value;
    else continue;
    const hit = findKeyRead(script, depth + 1);
    if (hit) return hit;
  }
  return null;
}

// Operand indices the segment's command consumes as a NAME, never as
// CONTENTS (#4639, #4856). Only these positions skip the operand check;
// every other operand is still checked, so a carve-out cannot launder a read
// elsewhere in the segment.
function nameOnlyOperandIndices(base, operands) {
  if (base === 'git') return gitPathspecIndices(operands);
  if (base === 'cp' || base === 'mv') return copyDestinationIndices(operands);
  return new Set();
}

// `xargs <sub-command words>`: the word index of the sub-command, or -1.
// `argFile` is true when `-a`/`--arg-file` replaces stdin.
function xargsSubCommand(operands) {
  let argFile = false;
  for (let m = 0; m < operands.length; m++) {
    const t = operands[m].text;
    if (t === '-a' || t === '--arg-file') { argFile = true; m++; continue; }
    if (t.startsWith('--arg-file=')) { argFile = true; continue; }
    if (XARGS_VALUE_FLAGS.has(t)) { m++; continue; }
    if (t.startsWith('--') && t.includes('=')) continue;
    if (t.startsWith('-')) continue; // no-value flag (-0 -r -t -p) or long flag
    return { subIdx: m, argFile };
  }
  return { subIdx: -1, argFile };
}

// True when `text` is a listed long option, or a short cluster (`-co`) whose
// every letter is listed. `--opt=value`, an abbreviation, or a cluster
// holding a value option (`-ciX`) is not.
function isListedFlag(text, flags) {
  if (text.startsWith('--')) return flags.has(text);
  return /^-[A-Za-z]+$/.test(text) && [...text.slice(1)].every((ch) => flags.has(`-${ch}`));
}

// Walks git's global options (see GIT_GLOBAL_VALUE_OPTIONS). `sub` is the
// subcommand's index, or -1 when an unlisted option (or the end of the words)
// comes first; `configs` holds every `-c` value seen on the way, in order.
// Past an unlisted option the subcommand cannot be located, so `configs`
// conservatively takes the word after every later `-c` as well: a read
// still needs a command-valued key, so a harmless value stays allowed.
function walkGitGlobals(operands) {
  const configs = [];
  for (let k = 0; k < operands.length; k++) {
    const t = operands[k].text;
    if (!t.startsWith('-')) return { sub: k, configs };
    if (GIT_GLOBAL_VALUE_OPTIONS.has(t)) {
      if (t === '-c' && k + 1 < operands.length) configs.push(operands[k + 1].text);
      k++;
      continue;
    }
    if (GIT_GLOBAL_FLAGS.has(t)) continue;
    const eq = t.indexOf('=');
    if (t.startsWith('--') && eq !== -1 && GIT_GLOBAL_EQUALS_FORM_OPTIONS.has(t.slice(0, eq))) continue;
    for (let j = k + 1; j + 1 < operands.length; j++) {
      if (operands[j].text === '-c') configs.push(operands[++j].text);
    }
    return { sub: -1, configs };
  }
  return { sub: -1, configs };
}

// #4856: the pathspec operands of a GIT_PATHSPEC_SUBCOMMANDS invocation. git
// permutes options, so one may follow a pathspec; after `--` every word is a
// pathspec. The subcommand is matched case-sensitively, as git looks it up.
function gitPathspecIndices(operands) {
  const { sub } = walkGitGlobals(operands);
  const spec = sub === -1 ? undefined : GIT_PATHSPEC_SUBCOMMANDS.get(operands[sub].text);
  if (!spec) return new Set();
  const pathspecs = new Set();
  let required = spec.requires === undefined;
  let endOfOptions = false;
  for (let k = sub + 1; k < operands.length; k++) {
    const t = operands[k].text;
    if (endOfOptions || !t.startsWith('-') || t === '-') pathspecs.add(k);
    else if (t === '--') endOfOptions = true;
    else if (!isListedFlag(t, spec.flags)) return new Set();
    else if (t === spec.requires) required = true;
  }
  return required ? pathspecs : new Set();
}

// #4856: the destination of a one-source `cp`/`mv` (see COPY_NAME_ONLY_FLAGS).
function copyDestinationIndices(operands) {
  const positional = [];
  let endOfOptions = false;
  for (let k = 0; k < operands.length; k++) {
    const t = operands[k].text;
    if (endOfOptions || !t.startsWith('-') || t === '-') positional.push(k);
    else if (positional.length) return new Set(); // an option or `--` after an operand
    else if (t === '--') endOfOptions = true;
    else if (!isListedFlag(t, COPY_NAME_ONLY_FLAGS)) return new Set();
  }
  return positional.length === 2 ? new Set([positional[1]]) : new Set();
}

// The statically-knowable stdin a segment writes: `echo`/`printf` operands
// joined by a space (for `echo`, leading `-neE` flags dropped). Any other
// source (`cat gen.sh | bash`, `curl … | sh`) is not knowable → null.
function reconstructedScript(words) {
  const cmd = resolveCommand(words);
  if (!cmd) return null;
  if (cmd.base === 'echo') {
    let start = 0;
    while (start < cmd.operands.length && /^-[neE]+$/.test(cmd.operands[start].text)) start++;
    return cmd.operands.slice(start).map((w) => w.text).join(' ');
  }
  if (cmd.base === 'printf') return cmd.operands.map((w) => w.text).join(' ');
  return null;
}

// Same rule applied to a `<( … )` / `>( … )` inner script's first segment.
function reconstructedProcsub(inner, reading) {
  const { tokens } = tokenizeCharged(inner, reading);
  const words = [];
  for (const t of tokens) {
    if (t.kind === 'sep') break;
    if (t.kind === 'word') words.push(t);
  }
  return reconstructedScript(words);
}

// The operator connecting segment `s` to the nearest PRECEDING segment that has
// word tokens, skipping empty grouping segments (`(echo cat .env) | bash` has an
// empty segment between `)` and `|`). Returns { op, prevSeg }.
function precedingOp(s, bySeg, sepAfter) {
  let p = s - 1;
  while (p >= 0 && !(bySeg.get(p) || []).some((t) => t.kind === 'word')) p--;
  if (p < 0) return { op: undefined, prevSeg: -1 };
  let op;
  for (let q = p; q < s; q++) {
    const text = sepAfter.get(q);
    if (text !== undefined && !GROUPING_SEPS.has(text)) op = text; // last non-grouping wins
  }
  return { op, prevSeg: p };
}

// Set while findKeyReadUnderOtherReadings runs a pass, so findKeyRead keeps braceTagRead.
let inHeredocPass = false;

// #5513: the same scan under the other readings of a heredoc: bash 3.2.57's `$( )` span
// (bodies not skipped) and the earlier tag reading (tag ends at any whitespace). Only a
// command that opens a heredoc can read differently, so the extra passes are skipped for
// every other command. One that met a brace tag gets both span readings with the brace
// read the earlier way as well: that test is the flag, not the text, because a body can
// spell its `<<` so that only the nested scan sees it (`eval ': <''<} …'`).
function findKeyReadUnderOtherReadings(command) {
  const scanUnder = (bodiesSkipped, tagsAsWords, braceTags) => {
    setHeredocReading(bodiesSkipped, tagsAsWords, braceTags);
    inHeredocPass = true;
    try {
      return findKeyRead(command, 0);
    } finally {
      setHeredocReading(true, true, true);
      inHeredocPass = false;
    }
  };
  const hit = command.includes('<<') ? scanUnder(false, true, true) || scanUnder(true, false, true) : null;
  if (hit || !braceTagSeen()) return hit;
  return scanUnder(true, true, false) || scanUnder(false, true, false);
}

// Returns the block as `{ code, text }` — a secret read (secretRead), or a
// `$'…'` word with no value to check (tokenize's `unreadable`) — or null. A command holding dollar-quoting,
// or a run of `$` before `{` or `(` (where bash and zsh read the run
// differently, tokenize), is scanned under every reading (see the
// dollar-quoting section): bash's, zsh's and dash's readings first, then the
// plain one, which is the scan as it was before #5255. A command holding neither
// gets the plain scan alone, so for it the guard is the pre-#5255 guard by
// construction, and for a brace in a heredoc tag by the extra passes
// (findKeyReadUnderOtherReadings). "Holding" is tested on the text with its `\<newline>`
// continuations removed, because bash joins them before it reads a quote:
// `$\<newline>'x'` is `$'x'`. A run of 2+ `$` before `{` or `(` always ends in
// `$${` or `$$(`, so a substring test finds it in linear time.
function findKeyRead(command, depth) {
  if (depth > 0) return readEachWay(command, depth);
  if (!inHeredocPass) clearBraceTagRead();
  heldNested = null;
  scanUnfinished = false;
  readingsRan = false;
  if (!budgetHeld) {
    scanBudget = MAX_SCAN_CHARACTERS;
    setReaderBudget(MAX_SCAN_CHARACTERS);
    budgetSize = MAX_SCAN_CHARACTERS;
    separatorSteps = MAX_SCAN_SEPARATORS;
    separatorSize = MAX_SCAN_SEPARATORS;
    scanSpent = false;
  }
  let hit = null;
  let failure = null;
  try {
    hit = readEachWay(command, 0);
  } catch (e) {
    if (unfinishedBy(e)) scanUnfinished = true;
    else failure = e;
  }
  // A parser error in the plain reading is the hook's crash (fail open, see
  // header), but only after the scan with the `${…}` reader off has had its say, and
  // a scan that could not finish is still denied.
  const unfinished = scanUnfinished;
  if (hit === null && readingsRan && (!unfinished || failure !== null)) hit = readAsBefore(command);
  if (hit !== null) return hit;
  if (heldNested !== null) return heldNested;
  if (unfinished || scanUnfinished) return { code: 'command-too-complex', text: '' };
  if (failure !== null) throw failure;
  return null;
}

// Set when readEachWay ran the readings on `command` or a body it rescans.
let readingsRan = false;

// Set while scanBashCommand runs, so findKeyRead leaves the budgets alone.
let budgetHeld = false;

// The size the budgets were last set to (workSpent).
let budgetSize = MAX_SCAN_CHARACTERS;

// The Bash scan of `command`: findKeyRead, then #5513's heredoc passes
// (findKeyReadUnderOtherReadings), every one of them, with readAsBefore
// inside each, on ONE pair of budgets set here (scanBudget, readerSteps).
// A pass that finds the budgets spent stops at once, so the scan's total work
// is bounded per command, not per pass: a command with no read found by then
// is `command-too-complex`. The Kilo and OpenCode adapters run the hook under
// an 8 s timeout and allow a command whose hook it kills, so the bound is on
// the whole command. `budget` is for tests, which pin the boundary on a small
// one; the hook passes none.
function scanBashCommand(command, budget = MAX_SCAN_CHARACTERS, separatorBudget = MAX_SCAN_SEPARATORS) {
  scanBudget = budget;
  setReaderBudget(budget);
  budgetSize = budget;
  separatorSteps = separatorBudget;
  separatorSize = separatorBudget;
  scanSpent = false;
  budgetHeld = true;
  try {
    return findKeyRead(command, 0) || findKeyReadUnderOtherReadings(command);
  } finally {
    budgetHeld = false;
  }
}

// The work the last scan charged against the budgets it had: characters to
// scanCommand's (`scan`) and the readers' (`reader`), separators to
// separatorSteps (`separators`), and whether a charge found one spent
// (`exhausted`). These are work done: a refused character charge charges
// nothing, and a tokenize's separators are charged after it ran.
function workSpent() {
  const spent = (left) => budgetSize - left;
  return {
    scan: spent(scanBudget), reader: spent(readerBudget().left), separators: separatorSize - separatorSteps, exhausted: readerBudget().spent || scanSpent,
  };
}

// The scan of `command` with the `${…}` reader off, at every depth, and its
// verdict, whatever it is. The reader ends a `${…}` where the shell does far
// more often, but where the shell's grammar outruns it (a `#` comment or a
// `case` pattern's `)` in a `$( )` in a `${…}`) it can end one later than the
// shell and miss a read the simple end found. So nothing that scan blocks is
// allowed: findKeyRead runs it on a command the readings found nothing in,
// and blocks on what it blocks. It spends the command's budget, and fails closed
// (`command-too-complex`). A command the readings could not finish is denied
// anyway, so it is not read again; nor is one no reading reached, which that
// scan reads exactly as the plain one does.
function readAsBefore(command) {
  setAsBefore(true);
  scanUnfinished = false;
  let hit = null;
  try {
    hit = readEachWay(command, 0);
  } catch (e) {
    if (!unfinishedBy(e)) throw e;
    scanUnfinished = true;
  } finally {
    setAsBefore(false);
  }
  return hit;
}

// Set when a reading could not finish: the stack overflowed somewhere in
// it, or the command spent MAX_SCAN_CHARACTERS. Before, the plain reading's overflow reached the hook's fail-open
// crash policy, and the other readings' overflows were dropped, so past the
// overflow depth a command the scan had not finished was allowed — and the
// readings overflow sooner than the scan before #5255 did, so some commands
// that scan denied were allowed. A read found by any reading is still reported
// as that read; only a command with no read found and an unfinished reading
// is denied as `command-too-complex`. findKeyRead resets it per command.
let scanUnfinished = false;

// What is left of MAX_SCAN_CHARACTERS for the current command; scanCommand
// throws SCAN_BUDGET_SPENT, charging nothing, when a scan would take more than
// is left, and every later scan of the command throws at once, so an
// over-budget command stops in one pass.
let scanBudget = MAX_SCAN_CHARACTERS;

// Set when a charge would take more than is left: readerSpent for readerSteps,
// scanSpent for scanBudget and separatorSteps. Every later charge to the same
// budget in the same command then throws too, so a pass that finds it spent
// stops at once.
// The readers' latch stops only the readings that charge them, so the plain
// reading still runs, and can still name a read, after they have spent theirs.
let scanSpent = false;

// The separators (`;`, `|`, `&&`, a newline, `(` …) the tokenizes of one Bash
// command may produce, across every pass (separatorSteps). A scan's work is
// mostly per segment — grouping its tokens, resolving its command, checking
// its operands — so a command cut into many short segments costs far more per
// character than one long one, which the character budgets do not see: with
// those alone, 1 MiB of `x;y|` after a `$'a'` took about 5.7 s of CPU, and
// 1 MiB of `a ` 0.6 s. With this budget each such shape is denied in at most
// 1.5 s wall at load 42, and the costliest shape left spends the character
// budget (MAX_SCAN_CHARACTERS). Every pass re-tokenizes what it reads, and a
// nested body is read again at each outer pass, so the charge on a script a
// shell reads from a heredoc is a fixed multiple of its length, set by its
// nesting. With a reading trigger in it, each character of a `bash <<'EOF'`
// script is scanned about 120 times and charged up to about 33 separators,
// and such scripts are denied from about 16,000-70,000 characters by shape;
// inside `$( )` or a second heredoc each is scanned about 500 times and
// charged up to about 130, and they are denied from about 4,000-17,000. The
// most any of the 1,384,856 real agent commands above needs is 20,043 (a
// 4,543-character heredoc commit message).
const MAX_SCAN_SEPARATORS = 512 * 1024;

// The separators left in the current command, set with scanBudget.
let separatorSteps = MAX_SCAN_SEPARATORS;

// The size separatorSteps was last set to (workSpent).
let separatorSize = MAX_SCAN_SEPARATORS;

// Charges `n` to scanBudget the same way.
function chargeScan(n) {
  if (scanSpent || n > scanBudget) {
    scanSpent = true;
    throw SCAN_BUDGET_SPENT;
  }
  scanBudget -= n;
}

// Charges the `n` separators a tokenize found to separatorSteps, after it has
// run, so they are charged even when they take more than is left (workSpent
// then reports more than the budget), and then throws SCAN_BUDGET_SPENT.
function chargeSeparators(n) {
  if (scanSpent) throw SCAN_BUDGET_SPENT;
  separatorSteps -= n;
  if (separatorSteps < 0) {
    scanSpent = true;
    throw SCAN_BUDGET_SPENT;
  }
}

// tokenize, charged: its separators to separatorSteps, and, for a scan
// (scanCommand), `str`'s characters to scanBudget before it runs. Every
// tokenize the hook runs on a Bash command goes through here, so its work on
// the command is bounded as a whole. The others — a process substitution's first
// segment and the substitution a produced name comes from (producedKeyName) —
// charge separators only: their cost is per segment, a tokenize alone is cheap
// per character, and they read text the scan has already charged.
// K29: `cond` asks the tokenizer to keep each `[[ … ]]` test one segment — only for text a shell with `[[` runs.
function tokenizeCharged(str, reading, chargeCharacters = false, cond = false) {
  if (chargeCharacters) chargeScan(str.length);
  const result = tokenizeReading(str, reading, cond ? { cond: true } : undefined);
  let separators = 0;
  for (const t of result.tokens) if (t.kind === 'sep') separators++;
  chargeSeparators(separators);
  return result;
}


// Whether `e` means a reading could not finish, rather than a parser bug.
function unfinishedBy(e) {
  return e instanceof RangeError || e === SCAN_BUDGET_SPENT;
}

// The first error in a reading that was not a limit: a bug. The other scans run
// on, and their denials stand; when none denies, the hook denies on it (dhx K7,
// main), since what that reading alone would have denied is lost with it.
let readingBug = null;

// A word with no value to check found in a body the scan rescans, held so that
// a read later in the same pass is the block reported. Nested bodies are
// reached from several scanners, and each stops at the first hit, so it is
// held here, the one way into them, and each gets null. It denies the command
// either way, so what it costs is the name of a read only a later pass sees.
let heldNested = null;

// The readings of `command`, then the plain scan, as described above.
function readEachWay(command, depth) {
  const hit = scanEachWay(command, depth);
  if (depth === 0 || hit === null || hit.code === 'key-read') return hit;
  if (heldNested === null) heldNested = hit;
  return null;
}

// A secret read outranks a word with no value to check, so which block a
// command gets does not hang on which reading reported first.
function scanEachWay(command, depth) {
  if (!readsEachWay(command)) return scanCommand(command, depth, false);
  readingsRan = true;
  let unreadable = null;
  for (const shell of READINGS) {
    let hit = null;
    try {
      hit = scanCommand(command, depth, shell);
    } catch (e) {
      // These readings can reach code the plain one does not: an ANSI-C
      // reading decodes text the plain reading takes literally — a `bash -c $'…'` body whose
      // escaped quotes decode into thousands of nested `"$( )"` overflows the
      // stack in findParenClose. An error here must not cost the plain
      // reading's verdict, which is the one the guard gave before #5255; an
      // overflow, or a spent budget, still leaves the command unfinished
      // (findKeyRead).
      if (unfinishedBy(e)) scanUnfinished = true;
      else if (readingBug === null) readingBug = e;
    }
    if (hit !== null && hit.code === 'key-read') return hit;
    if (unreadable === null) unreadable = hit;
  }
  return scanCommand(command, depth, false) || unreadable;
}

// Whether `command` holds a form the readings are for (findKeyRead).
function readsEachWay(command) {
  const joined = command.includes('\\\n') ? command.replace(/\\\n/g, '') : command;
  return joined.includes("$'") || joined.includes('$"') || joined.includes('$${') || joined.includes('$$(')
    // zsh's arithmetic holding a quote (zshMathEnd): `$[`, `$((` and `((`.
    || ((joined.includes('"') || joined.includes("'")) && (joined.includes('((') || joined.includes('$[')));
}

// A Bash block for a read of the secret file `text` names.
function secretRead(text) {
  return { code: 'key-read', text };
}

// A FIND SUBSTITUTION'S TESTS (K30). find prints the paths its tests select, so in `cat $(find docker -name 'openai*')`
// the quoted -name value is the pattern that chooses what is read, never a file name of its own. Its operand grammar:
// leading -H / -L / -P / -D <x> / -O<n>, then the start points (every word before the first that opens the
// expression: `-…`, `(`, `)`, `!`, `,`; `.` when none), then the expression. Each -name / -iname value (fnmatch on the
// basename: `*` and `?` match a leading `.`), -path / -ipath / -wholename / -iwholename value (fnmatch on the whole
// printed path: `*` and `?` match `/` too) and -regex / -iregex value (the whole printed path, under the -regextype
// given before it, emacs by default) is judged against what find could print: K17's name test anywhere (a -name value,
// or a -path value's leaf, selecting a protected name; a bare `*` / `?` run is left to the next test), then every
// secret dir, its entries, every secret file, ~/.ssh and ~/.aws at or under a start point, each as the path find
// prints for it (the start point as written, then the rest). A start point holding an expansion, or a pattern bash
// expands, is any directory: every target, at its absolute path. The tests of a clause (the expression split at -o)
// must all pass a target; a negated test (after `!` or -not) passes what its pattern does not match and takes no name
// test anywhere. A value holding an expansion is not read, a negated group (`! ( … )`) is read as its tests, and a
// pruning test is judged as a selecting one (a false deny, never a miss). The value that selected, or null; secretHit
// set by its class.
const FIND_NAME_TESTS = new Set(['-name', '-iname']);
const FIND_PATH_TESTS = new Set(['-path', '-ipath', '-wholename', '-iwholename']);
const FIND_REGEX_TESTS = new Set(['-regex', '-iregex']);
const FIND_EXEC_OPS = new Set(['-exec', '-execdir', '-ok', '-okdir']);
function findTargets() {
  const inv = secretInventory();
  const out = [];
  for (const r of inv.roots) {
    out.push({ p: r, secret: true });
    for (const n of inv.byRoot.get(r) || []) out.push({ p: r + '/' + n, secret: true });
  }
  for (const f of inv.files) out.push({ p: f, secret: true });
  for (const d of ['.ssh', '.aws']) out.push({ p: path.join(os.homedir(), d), secret: false });
  return out;
}
// A find regex as a JavaScript one, anchored on the whole path as find matches. The default type (emacs), and
// posix-basic, grep, sed and ed: `\(` `\)` `\|` `\{` `\}` are the operators and those characters bare are literal; the
// extended types are read as written. In a bracket a `\` is a member and the POSIX classes are spelled out. An
// unknown class throws: the caller denies.
const FIND_REGEX_CLASSES = { alpha: 'a-zA-Z', digit: '0-9', alnum: 'a-zA-Z0-9', upper: 'A-Z', lower: 'a-z', space: '\\s',
  blank: ' \\t', punct: '!-\\/:-@\\[-`{-~', xdigit: '0-9A-Fa-f', print: ' -~', graph: '!-~', cntrl: '\\x00-\\x1f\\x7f', word: '\\w' };
function findRegex(src, type, icase) {
  const basic = ['emacs', 'findutils-default', 'posix-basic', 'grep', 'sed', 'ed'].includes(type);
  let out = '';
  for (let i = 0; i < src.length; i++) {
    const ch = src[i];
    if (ch === '[') {
      let j = i + 1;
      let body = '';
      if (src[j] === '^') { body += '^'; j++; }
      if (src[j] === ']') { body += '\\]'; j++; }
      while (j < src.length && src[j] !== ']') {
        if (src[j] === '[' && src[j + 1] === ':') {
          const e = src.indexOf(':]', j + 2);
          const cls = e === -1 ? undefined : FIND_REGEX_CLASSES[src.slice(j + 2, e)];
          if (cls === undefined) throw new SyntaxError('find regex: unknown class');
          body += cls;
          j = e + 2;
          continue;
        }
        body += /[\\\[\]]/.test(src[j]) ? '\\' + src[j] : src[j];
        j++;
      }
      if (j >= src.length) throw new SyntaxError('find regex: unclosed bracket');
      out += '[' + body + ']';
      i = j;
      continue;
    }
    if (ch === '\\' && i + 1 < src.length) {
      const n = src[++i];
      if (basic && '()|{}'.includes(n)) out += n;
      else out += /[A-Za-z0-9^$\\.*+?()[\]{}|\/]/.test(n) ? '\\' + n : n;
      continue;
    }
    out += basic && '()|{}'.includes(ch) ? '\\' + ch : ch;
  }
  return new RegExp('^(?:' + out + ')$', icase ? 'i' : '');
}
function findSelectsSecret(operands) {
  let i = 0;
  while (i < operands.length) {
    const t = operands[i].text;
    if (t === '-D') { i += 2; continue; }
    if (!/^-(?:[HLP]|O\d*)$/.test(t)) break;
    i++;
  }
  const starts = [];
  while (i < operands.length && !/^[-(),!]/.test(operands[i].text)) starts.push(operands[i++]);
  if (!starts.length) starts.push({ text: '.' });
  const targets = findTargets();
  // Each target find could print from a start point, as it prints it (`shown`).
  const printed = [];
  for (const s of starts) {
    if (/[$`]/.test(s.text) || (s.globBare === true && /[*?[]/.test(s.text))) {
      for (const t of targets) printed.push({ shown: t.p, t, any: true });
      continue;
    }
    const home = s.text === '~';
    const shown = home ? os.homedir() : expandHome(s.text);
    const stem = shown.replace(/\/+$/, '');
    for (const a of home ? [os.homedir()] : dirsResolve(s.text)) {
      for (const t of targets) {
        if (t.p !== a && a !== '/' && !t.p.startsWith(a + '/')) continue;
        const rel = t.p === a ? '' : t.p.slice(a === '/' ? 1 : a.length + 1);
        printed.push({ shown: rel === '' ? shown : (stem === '' ? '/' : stem + '/') + rel, t });
      }
    }
  }
  const hit = (secret, text) => { secretHit = secret; return text; };
  let regexType = 'emacs';
  // The expression as clauses joined by -o (find joins the rest by -and; a parenthesis is read through). Each test
  // is { re, name, neg, v }; a value holding an expansion matches anything and counts as no test.
  const clauses = [[]];
  for (; i < operands.length; i++) {
    const op = operands[i].text;
    if (op === '-o' || op === '-or') { clauses.push([]); continue; }
    if (i === operands.length - 1) break;
    const v = operands[i + 1].text;
    const neg = i > 0 && (operands[i - 1].text === '!' || operands[i - 1].text === '-not');
    if (op === '-regextype') { regexType = v; i++; continue; }
    const name = FIND_NAME_TESTS.has(op);
    const whole = FIND_PATH_TESTS.has(op);
    if (!name && !whole && !FIND_REGEX_TESTS.has(op)) continue;
    i++;
    const clause = clauses[clauses.length - 1];
    if (v === '' || /[$`]/.test(v)) continue;
    if (name && v.includes('/')) {
      // A -name value holding `/` matches nothing: the clause selects nothing, or (negated) the test is always true.
      if (!neg) clause.push({ never: true });
      continue;
    }
    const icase = op[1] === 'i';
    // The name test anywhere reads a -name value, or a -path value's leaf holding a pattern; a regex has no leaf, and
    // a negated test selects what it does not match, so it takes none.
    const leaf = name ? v : whole ? lastSegment(v) : '';
    const anywhere = !neg && leaf !== '' && !/^[*?]+$/.test(leaf) && (name || /[*?[]/.test(leaf));
    let re;
    let leafRe = null;
    try {
      if (name || whole) {
        re = globAltToRegex(v, icase);
        if (whole) re = new RegExp(re.source.replace(/\[\^\/\]\*/g, '[^]*').replace(/\[\^\/\]/g, '[^]'), 'u');
      } else re = findRegex(v, regexType, icase);
      if (anywhere) leafRe = name ? re : globAltToRegex(leaf, icase);
    } catch { return hit(true, v); }
    if (anywhere) {
      if ([...secretInventory().names].some((n) => leafRe.test(n) || (!icase && leafRe.test(n.toLowerCase())))) return hit(true, v);
      if (patternSelectsKeyName(leaf)) return hit(false, v);
    }
    clause.push({ re, name, neg, v });
  }
  // A clause selects a target its every test passes (a negated test: its pattern does not match). A clause with no
  // test is the start point's own reach, left to its literal judgement; from a start point that is any directory a
  // clause needs a test that matches (a negated test alone has an unbounded complement there).
  for (const tests of clauses) {
    if (!tests.length || tests.some((t) => t.never)) continue;
    for (const p of printed) {
      if (p.any && tests.every((t) => t.neg)) continue;
      if (tests.every((t) => t.re.test(t.name ? path.basename(p.t.p) : p.shown) !== t.neg)) return hit(p.t.secret, tests[0].v);
    }
  }
  return null;
}

// Names produced by a `$( )` / backtick substitution that feeds a READING command's operand
// (`cat "$(ls ~/.ssh/id_*)"`). The producer (ls, find, echo, …) reads nothing, so the nested
// scan exempts it; here, in the reading command's own context, its operands are the file
// names about to be read. A non-reading or key-using outer command (`chmod`, `ssh-add`)
// never reaches this check, so `ssh-add $(ls ~/.ssh/id_* | grep -v pub)` still passes. The
// substitution is read under the reading that found it. K27: a substitution the call's own gate admits is read
// (configured secrets and patterns too, not only the key class), and when its output is the whole operand
// (`whole`: no literal text beside the substitutions) a bare pattern operand is judged as a pattern, as the operand
// loop judges a written one. K30: `globbed[i]` is true where the outer shell pathname-expands substitution i's
// output (unquoted, spliced into the word; subsGlobbed): with the output the whole operand, a producer's operands
// are then judged as patterns whatever their own quoting, as that expansion reads them. A find substitution whose
// output is the whole operand is read by find's grammar (findSelectsSecret), quoted or not: it prints paths.
const NAME_PRODUCERS = new Set(['ls', 'find', 'echo', 'printf', 'realpath', 'readlink', 'basename', 'dirname']);
function subsGlobbed(w) {
  return Array.isArray(w.subPos) ? w.subPos.map((p) => !!p && p.at !== -1 && p.dq === false) : [];
}
function producedKeyName(subs, reading, whole, globbed) {
  if (!Array.isArray(subs)) return null;
  for (let s = 0; s < subs.length; s++) {
    const sub = subs[s];
    // K45: after a cd into a key directory a substitution's plain name is judged, as with the payload cwd there.
    if (!bashPrefilter(sub) && !dirsAll().some((d) => /[\\/]\.(?:ssh|aws)(?:[\\/]|$)/i.test(d))) continue;
    const words = [];
    for (const t of tokenizeCharged(sub, reading).tokens) {
      if (t.kind === 'sep') break;
      if (t.kind === 'word') words.push(t);
    }
    const cmd = resolveCommand(words);
    if (!cmd || !NAME_PRODUCERS.has(cmd.base)) continue;
    if (whole === true && cmd.base === 'find') {
      const sel = findSelectsSecret(cmd.operands);
      if (sel !== null) return sel;
    }
    const expanded = whole === true && cmd.base !== 'find' && Array.isArray(globbed) && globbed[s] === true;
    for (const w of cmd.operands) {
      if (!w.text.startsWith('-') && namesKey(w.text, whole === true && (w.globBare === true || expanded))) return w.text;
    }
  }
  return null;
}

// ---------------------------------------------------------------------------
// Container runtimes (dhx addition — see header)
// ---------------------------------------------------------------------------

// Command words whose operands can hand a host file to a container. `.exe` is stripped first
// (runtimeBase) so the Windows docker.exe reachable from WSL resolves to docker.
const CONTAINER_RUNTIMES = new Set(['docker', 'docker-compose', 'podman', 'podman-compose', 'nerdctl']);
function runtimeBase(base) { return base.endsWith('.exe') ? base.slice(0, -4) : base; }

// The dotenv-class predicate, copied from GSD's guard (1.14.0's secret-basename check +
// filename-classification's final-extension rule): `.env`, `.secrets`, `.env.<suffix>` unless the
// suffix's last extension is a template marker. Distinct names so the vendor script's
// leftover check still proves GSD's own copy was removed.
const DOTENV_TEMPLATE_SUFFIXES = new Set(['example', 'sample', 'template', 'dist']);
function isDotenvBasename(name) {
  const n = normalizeWindowsBasename(name).toLowerCase();
  if (n === '.env' || n === '.secrets') return true;
  if (!n.startsWith('.env.')) return false;
  const suffix = n.slice('.env.'.length);
  const dot = suffix.lastIndexOf('.');
  return suffix !== '' && !DOTENV_TEMPLATE_SUFFIXES.has(dot === -1 ? suffix : suffix.slice(dot + 1));
}

// `compose config` flags that print no interpolated env values.
const COMPOSE_CONFIG_SAFE = new Set(['-q', '--quiet', '--no-interpolate', '--services', '--images',
  '--volumes', '--profiles', '--networks', '--hash']);

// Set by the Bash entry point from the payload's cwd (process.cwd() when absent).
let hookCwd = process.cwd();
// Deny code of the last container hit; read by the entry point when findKeyRead returns.
let containerHitCode = null;

function unquote(s) { return s.replace(/^["']+|["']+$/g, ''); }

// Host side of a `-v` spec: `host:ctr[:opts]`, a Windows drive kept whole. null when the spec
// is only a container path (anonymous volume) or a NAMED volume (`docker_data:/data`) — the
// runtime reads no host file for either.
function volumeHost(spec) {
  const s = unquote(spec);
  const drive = /^([A-Za-z]:[\\/][^:]*)(?::|$)/.exec(s);
  const host = drive ? drive[1] : (s.indexOf(':') === -1 ? null : s.slice(0, s.indexOf(':')));
  if (host === null) return null;
  if (/^[A-Za-z0-9][A-Za-z0-9_.-]*$/.test(host)) return null; // named volume, not a host path
  return host;
}

// `--mount` / `--secret` fields → the source value, or null. The runtime reads the value as
// CSV (docker/cli opts/mount.go: encoding/csv), so a field may be double-quoted whole —
// `"source=/p/.env"` — and a quoted field may hold commas or `""`. Split the same way: commas
// outside quotes only, quotes removed, `""` → `"`.
function csvFields(value) {
  const out = [];
  let cur = '';
  let inQ = false;
  for (let i = 0; i < value.length; i++) {
    const ch = value[i];
    if (ch === '"') {
      if (inQ && value[i + 1] === '"') { cur += '"'; i++; } else inQ = !inQ;
    } else if (ch === ',' && !inQ) { out.push(cur); cur = ''; }
    else cur += ch;
  }
  out.push(cur);
  return out;
}
function fieldSource(value) {
  for (const f of csvFields(unquote(value))) {
    const m = /^(source|src)=(.*)$/i.exec(f.trim());
    if (m) return m[2];
  }
  return null;
}

// A path that holds more than a container needs: `/`, home or an ancestor of it, the cwd or
// an ancestor, a git repo root, a Windows drive / Users dir, or one the text cannot resolve.
function isBroadHost(raw) {
  const h = unquote(raw);
  if (h === '' || /^\/+$/.test(h)) return true;               // `$(pwd)` stripped to '', or `/`
  if (/^\$\{?[A-Za-z_][A-Za-z0-9_]*\}?\/*$/.test(h) && !/^\$\{?(PWD|HOME)\}?\/*$/.test(h)) return true; // bare $VAR
  const home = os.homedir();
  let p = h.replace(/^~(?=\/|$)/, home).replace(/^\$\{?HOME\}?(?=\/|$)/, home).replace(/^\$\{?PWD\}?(?=\/|$)/, hookCwd);
  if (p.includes('$') || p.includes('`')) return false;        // partly unknowable: residual
  const r = path.resolve(hookCwd, p);
  const within = (anc, x) => x === anc || x.startsWith(anc.endsWith('/') ? anc : anc + '/');
  if (within(r, hookCwd) || within(r, home) || r === '/root') return true;
  if (/^\/mnt\/[a-z](\/users(\/[^/]+)?)?$/i.test(r)) return true;
  try { if (fs.existsSync(path.join(r, '.git'))) return true; } catch { /* unreadable: not broad */ }
  return false;
}

function isSecretSource(host) {
  const h = unquote(host);
  return isDotenvBasename(lastSegment(h)) || namesKey(h);
}

// Operand indexes holding a -v / --volume / --mount VALUE (the flag's next word, or the flag
// word itself when attached) or a -e / --env VALUE. A mount's host side is
// scanContainerSegment's job; its container side (`…:/run/secrets/x`) is where the file lands,
// and an env value (`-e K_FILE=/run/secrets/k`) is a string handed over — neither is a read.
// A value is CONSUMED (2026-10-09): `-e -v <x>` hands `-v` to -e, so <x> is the next argument
// (docker's flag parser takes the next word whatever it looks like) and stays checked.
function containerMountIndexes(operands) {
  const skip = new Set();
  for (let i = 0; i < operands.length; i++) {
    const t = operands[i].text;
    if (t === '--volume' || t === '--mount' || /^-[A-Za-z]*v$/.test(t) || t === '-e' || t === '--env') { skip.add(i + 1); i++; }
    else if (t.startsWith('--volume=') || t.startsWith('--mount=') || /^-v[^A-Za-z-]/.test(t) ||
      t.startsWith('--env=')) skip.add(i);
  }
  return skip;
}

// `[compose|container] exec [opts] <container> <cmd…>` → { start, words } of <cmd…>, or null.
const EXEC_VALUE_FLAGS = new Set(['-e', '--env', '--env-file', '-u', '--user', '-w', '--workdir',
  '--detach-keys', '--index']);
const RUNTIME_GLOBAL_VALUE_FLAGS = new Set(['-f', '--file', '-p', '--project-name', '--project-directory',
  '--env-file', '--profile', '--context', '-c', '-H', '--host', '--log-level', '--ansi', '--progress',
  '--parallel', '--config']);
function containerExecBody(operands) {
  const t = operands.map((w) => w.text);
  let i = 0;
  while (i < t.length) {
    const x = t[i];
    if (x === 'compose' || x === 'container') { i++; continue; }
    if (RUNTIME_GLOBAL_VALUE_FLAGS.has(x)) { i += 2; continue; }
    if (x.startsWith('-')) { i++; continue; }
    break;
  }
  if (t[i] !== 'exec') return null;
  i++;
  while (i < t.length && t[i].startsWith('-')) {
    if (t[i] === '--') { i++; break; }
    i += EXEC_VALUE_FLAGS.has(t[i]) ? 2 : 1;
  }
  i++; // the container / service
  if (i >= t.length) return null;
  return { start: i, words: t.slice(i) };
}

// Shell reserved words that can stand before a command in command position (`time` is a wrapper
// resolveCommand already skips; `{` and `(` reach the tokenizer as separators).
const LEADING_KEYWORDS = new Set(['do', 'then', 'else', 'elif', 'if', 'while', 'until', '!']);

// The container command behind leading reserved words (`do docker run …`), or null when the words do not
// start with one or no container runtime follows (vendor transform K14).
function keywordContainer(words) {
  let i = 0;
  while (i < words.length && words[i].quoted === 'none' && !words[i].frags && LEADING_KEYWORDS.has(words[i].text)) i++;
  if (i === 0) return null;
  const cmd = resolveCommand(words.slice(i));
  return cmd && CONTAINER_RUNTIMES.has(runtimeBase(cmd.base)) ? cmd : null;
}

function shQuote(s) { return "'" + String(s).replace(/'/g, "'\\''") + "'"; }

// Returns the offending operand text (setting containerHitCode) or null. A throw here is
// re-raised: under a shell reading it becomes readingBug, under the plain reading the hook's
// crash, and both deny (K7).
function scanContainerSegment(base, operands) {
  containerHitCode = null;
  try {
    const texts = operands.map((w) => w.text);
    const hit = (code, text) => { containerHitCode = code; return text; };
    for (let i = 0; i < texts.length; i++) {
      const t = texts[i];
      const next = texts[i + 1];
      let kind = null;
      let value;
      for (const [flag, k] of [['--env-file', 'file'], ['--volume', 'vol'], ['--mount', 'field'], ['--secret', 'secret']]) {
        if (t === flag) { kind = k; value = next; }
        else if (t.startsWith(flag + '=')) { kind = k; value = t.slice(flag.length + 1); }
      }
      if (!kind && /^-[A-Za-z]*v$/.test(t)) { kind = 'vol'; value = next; }         // -v, -itv
      else if (!kind && /^-v[^A-Za-z-]/.test(t)) { kind = 'vol'; value = t.slice(2).replace(/^=/, ''); } // -v./x:/y, -v=x
      if (!kind || typeof value !== 'string' || value === '' || value.startsWith('-')) continue;
      if (kind === 'file') {
        if (isSecretSource(value)) return hit('container-read', value);
      } else if (kind === 'secret') {
        const src = fieldSource(value);
        if (src !== null && isSecretSource(src)) return hit('container-read', src);
      } else {
        const host = kind === 'vol' ? volumeHost(value) : fieldSource(value);
        if (host === null) continue;
        if (isSecretSource(host)) return hit('container-read', host);
        if (isBroadHost(host)) return hit('container-broad-mount', host === '' ? value : host);
      }
    }
    const compose = base === 'docker-compose' || base === 'podman-compose' || texts.includes('compose');
    if (compose && texts.includes('config') && !texts.some((t) => COMPOSE_CONFIG_SAFE.has(t))) {
      return hit('container-readback', 'compose config');
    }
  } catch (e) {
    containerHitCode = null;
    throw e;
  }
  return null;
}

// One reading of `command`: `reading` is false for the plain reading, or the
// shell ('bash' | 'zsh' | 'dash') whose reading it is; an ANSI-C reading
// (bash's, zsh's) uses that shell's `$'…'` values.
function scanCommand(command, depth, reading) {
  // K29: the top-level command is Claude Code's shell's (bash or zsh: `[[` is a test there); a body may be sh's.
  const { tokens, nested, unreadable } = tokenizeCharged(command, reading, true, depth === 0);
  noteSubstitutionAssignments(tokens);
  noteDirAssignments(tokens);

  for (const sub of nested) {
    if (depth < MAX_NESTING_DEPTH) {
      const hit = findKeyRead(sub, depth + 1);
      if (hit) return hit;
    }
  }

  // Group by seg, not separator order: heredoc tokens carry their `<<`
  // segment's seg and must reach the shell even though a data heredoc sits
  // between other separators. Heredocs are kept OUT of `words` so a data body
  // is never operand-checked (`cat <<EOF\n.env\nEOF` stays allowed).
  const bySeg = new Map();
  const heredocsBySeg = new Map();
  const sepAfter = new Map();
  let maxSeg = 0;
  for (const t of tokens) {
    if (t.seg > maxSeg) maxSeg = t.seg;
    if (t.kind === 'sep') {
      sepAfter.set(t.seg, t.text);
    } else if (t.kind === 'heredoc') {
      if (!heredocsBySeg.has(t.seg)) heredocsBySeg.set(t.seg, []);
      heredocsBySeg.get(t.seg).push(t);
    } else {
      if (!bySeg.has(t.seg)) bySeg.set(t.seg, []);
      bySeg.get(t.seg).push(t);
    }
  }

  // K21: each segment's brace words become the words bash makes of them (dash's reading expands none).
  if (reading !== 'dash') braceSegments(bySeg, sepAfter, maxSeg);

  // K20: the directory set before a wrapper's directory option stepped it, put back after that segment.
  let wrapRestore;
  try {
  for (let s = 0; s <= maxSeg; s++) {
    if (wrapRestore !== undefined) { cdDirs = wrapRestore; wrapRestore = undefined; }
    const segTokens = bySeg.get(s);
    if (!segTokens) continue;

    const words = [];
    const hereStrings = [];
    for (let k = 0; k < segTokens.length; k++) {
      const t = segTokens[k];
      if (t.kind === 'op') {
        if (t.dup) continue;
        const target = segTokens[k + 1];
        if (target && target.kind === 'word') {
          k++;
          if (t.text.endsWith('<<<')) hereStrings.push(target.text); // stdin data for a shell
          // Input redirects are reads regardless of the command's exemption.
          else if (t.read && (namesKeyOperand(target.text, target.globBare === true) || fusedSubsNamed(target, false))) return secretRead(target.text);
          else if (t.read && subBuiltCredentials(target) !== null) return secretRead(subBuiltCredentials(target));
          else if (t.read) {
            const made = producedKeyName(target.subs, reading, target.text === '', subsGlobbed(target)) || assignedProducedName(target, reading);
            if (made) return secretRead(made);
          }
        }
        continue;
      }
      // K37: a `{name}` word written against a redirection (`cd {fd}>/dev/null ..`) is its fd variable, not a word.
      if (t.braceBare === true && /^\{[A-Za-z_]\w*\}$/.test(t.text) && segTokens[k + 1] && segTokens[k + 1].kind === 'op'
        && namedFdWords(command).has(t.text)) continue;
      words.push(t);
    }
    if (!words.length) continue;
    // K34: an unquoted `$IFS` reference splits its word (`cd${IFS}..` is `cd ..`).
    if (words.some(ifsSplits)) words.splice(0, words.length, ...ifsSplitWords(words));

    const cmd = resolveCommand(words);
    if (!cmd) continue;
    const { base, operands } = cmd;
    // K20: a wrapper's directory option steps the set for this segment only (redirects were judged above:
    // the shell opens them where it stands).
    const wrapSteps = wrapperChdirs(words);
    if (wrapSteps.length) { wrapRestore = cdDirs; for (const w of wrapSteps) stepDirTo(w, reading); }
    const heredocs = heredocsBySeg.get(s) || [];
    // K18: a `case` subject and pattern are matched, never opened (redirects were checked above, and
    // a substitution in them is scanned as its own command).
    const clause = listClause(words);
    if (clause !== null && clause.kind === 'case') continue;
    let loopQuiet;

    // Container runtimes: every operand, before the ordinary checks (see header). Mount
    // values are then checked on their host side only (scanContainerSegment), and an exec
    // body is re-scanned as the in-container command it is.
    let containerSkip = null;
    // K14: behind a leading reserved word the container command is a suffix of `operands`, at `off`.
    const ctr = CONTAINER_RUNTIMES.has(runtimeBase(base)) ? { base, operands } : keywordContainer(words);
    if (ctr !== null) {
      const off = operands.length - ctr.operands.length;
      const hit = scanContainerSegment(runtimeBase(ctr.base), ctr.operands);
      if (hit !== null) return secretRead(hit);
      containerSkip = new Set([...containerMountIndexes(ctr.operands)].map((i) => i + off));
      const exec = containerExecBody(ctr.operands);
      if (exec !== null && depth < MAX_NESTING_DEPTH) {
        const inner = findKeyRead(exec.words.map(shQuote).join(' '), depth + 1);
        if (inner) return inner;
        for (let i = exec.start + off; i < operands.length; i++) containerSkip.add(i);
      }
    }

    // eval concatenates ALL its operands and runs the result.
    if (base === 'eval') {
      if (depth < MAX_NESTING_DEPTH) {
        const hit = findKeyRead(operands.map((w) => w.text).join(' '), depth + 1);
        if (hit) return hit;
      }
      continue;
    }

    // `source` / `.` reads a file (or a process-substitution script).
    if (base === 'source' || base === '.') {
      for (const w of operands) {
        if (w.procsub !== undefined && depth < MAX_NESTING_DEPTH) {
          const src = reconstructedProcsub(w.procsub, reading);
          if (src !== null) {
            const hit = findKeyRead(src, depth + 1);
            if (hit) return hit;
          }
        } else if (operandNamesSecret(w.text)) return secretRead(w.text);
      }
      continue;
    }

    // K30: find -exec / -execdir / -ok / -okdir runs its command on the paths its tests select: a reading command
    // (any but NON_READING_COMMANDS) given `{}` reads what findSelectsSecret says those tests can select.
    if (base === 'find') {
      for (let k = 0; k < operands.length - 1; k++) {
        if (!FIND_EXEC_OPS.has(operands[k].text) || NON_READING_COMMANDS.has(lastSegment(operands[k + 1].text).toLowerCase())) continue;
        if (!operands.slice(k + 2).some((w) => w.text.includes('{}'))) continue;
        const sel = findSelectsSecret(operands);
        if (sel !== null) return secretRead(sel);
        break;
      }
    }

    // xargs turns stdin file names into a sub-command's operands.
    if (base === 'xargs' && depth < MAX_NESTING_DEPTH) {
      const hit = scanXargsPipe(operands, s, bySeg, sepAfter, depth, reading);
      if (hit) return hit;
      // `.env` given to xargs itself (`xargs -a .env cat`) is an ordinary
      // operand — fall through to the operand check below.
    }

    if (SHELL_INTERPRETERS.has(base) && depth < MAX_NESTING_DEPTH) {
      const hit = scanShellInterpreter(operands, heredocs, hereStrings, s, bySeg, sepAfter, depth, reading);
      if (hit) return hit;
      // `bash .env` (file mode) is caught by the operand check below.
    }

    // Git -c can carry a shell script instead of a file-name operand (#5045).
    if ((base === 'git' || base === 'git.exe') && depth < MAX_NESTING_DEPTH) {
      const hit = scanGitConfig(operands, depth);
      if (hit) return hit;
    }

    // `file -f <list>` reads <list> and echoes each line as a file name.
    if (base === 'file') {
      for (let i = 0; i < operands.length; i++) {
        const t = operands[i].text;
        const v = (t === '-f' || t === '--files-from') ? (operands[i + 1] || {}).text
          : /^-f./.test(t) ? t.slice(2) : t.startsWith('--files-from=') ? t.slice(13) : null;
        if (typeof v === 'string' && namesKey(normalizeOperand(v))) return secretRead(v);
      }
    }

    if (base === 'cd' || base === 'pushd') stepDirs(operands, reading);
    if (NON_READING_COMMANDS.has(base)) continue;
    // ssh-add / ssh-keygen USE a key: the key class passes, a configured secret does not.
    if (KEY_USE_COMMANDS.has(base)) {
      for (const w of operands) {
        const t = w.text;
        if (namesConfiguredSecret(normalizeOperand(t))) return secretRead(t);
        if (/^-[A-Za-z0-9]{2}/.test(t)) for (let k = 3; k < t.length; k++) if (namesConfiguredSecret(t.slice(k))) return secretRead(t);
      }
      continue;
    }

    // Operand roles (see the Operand roles section): a skipped operand is a pattern, a
    // message or a pathspec name; a key-use operand is checked for configured secrets only.
    const roles = operandRoles(base, operands);
    const skip = roles.skip;
    // GSD #4856's name-only positions (git rm --cached / check-ignore / ls-files pathspecs, a
    // one-source cp/mv destination): names or writes, never reads. Its #4639 container branch
    // is removed below, so an --env-file value is still checked, and so are its #5884 grep / rg /
    // jq / xargs branches: operandRoles reads grep-family and rg patterns, and a grep name filter's
    // attached value (K18), with those tools' own grammars; a jq program, a separate filter value
    // and an rg glob stay checked.
    for (const i of nameOnlyOperandIndices(base, operands)) skip.add(i);
    if (containerSkip) for (const i of containerSkip) skip.add(i);
    const fusedQuietHere = fusedQuietFor(base, operands);
    for (let i = 0; i < operands.length; i++) {
      if (skip.has(i)) continue;
      // K18: a loop's name and `in` are not files; its list words are checked unless every use of the
      // loop variable opens nothing (the FILLED VALUES pass also reads the body through it).
      if (clause !== null && clause.head.has(operands[i])) continue;
      if (clause !== null && clause.list.has(operands[i])) {
        if (loopQuiet === undefined) loopQuiet = loopVarOpensNothing(clause.name, tokens, s, depth);
        if (loopQuiet) continue;
      }
      if (roles.asFile.has(i)) {
        if (filterWordAsFile(operands[i])) return secretRead(operands[i].text);
        continue;
      }
      if (roles.keyUse.has(i)) {
        if (roles.keyUse.get(i).some((v) => namesConfiguredSecret(v))) return secretRead(operands[i].text);
        continue;
      }
      // A value attached after ANY letter of a short-option cluster (`grep -vf<file>`,
      // `tar -xzf<file>`): normalizeOperand strips only the first letter (2026-10-09).
      const ct = operands[i].text;
      if (/^-[A-Za-z0-9]{2}/.test(ct)) {
        for (let k = 3; k < ct.length; k++) if (namesKey(ct.slice(k))) return secretRead(ct);
      }
      const w = operands[i];
      // K39: the operand's quoting record, for the fused-reference reading.
      fusedFrags = w.frags ? w.frags : { of: w.text, list: [] };
      let named;
      // K40: no K40-only reading for an operand no program opens (fusedQuietFor).
      fusedQuiet = fusedQuietHere === true || fusedQuietHere.has(i);
      try {
        named = namesKey(normalizeOperand(w.text), w.globBare === true);
        // K40: a substitution fused into a component, its splice read as `*`.
        if (!named) named = fusedSubsNamed(w, true);
      } finally { fusedFrags = null; fusedQuiet = false; }
      if (named) return secretRead(w.text);
      const produced = producedKeyName(w.subs, reading, w.text === '', subsGlobbed(w));
      if (produced) return secretRead(produced);
      const held = assignedProducedName(w, reading);
      if (held !== null) return secretRead(held);
      const built = subBuiltCredentials(w);
      if (built !== null) return secretRead(built);
    }
    // K33: a recursive grep / rg given no file operand reads its directory, judged as `.` written.
    const stdinFed = () => hereStrings.length > 0 || heredocs.length > 0
      || segTokens.some((t) => t.kind === 'op' && !t.dup && /^0?<$/.test(t.text))
      || ['|', '|&'].includes(precedingOp(s, bySeg, sepAfter).op);
    // A loop or `if` body's command stands behind its reserved words (`do grep -r x`), as K14 reads a container there.
    const rooted = behindKeywords(words) || cmd;
    if (readsImplicitRoot(rooted.base, rooted.operands, stdinFed) && dotRootNamesProtected('.')) return secretRead('.');
  }
  } finally {
    if (wrapRestore !== undefined) cdDirs = wrapRestore;
  }
  // No secret read found; a `$'…'` word with no value to check still denies.
  return unreadable;
}

// A shell interpreter's script comes from `-c`, a file operand, or stdin.
function scanShellInterpreter(operands, heredocs, hereStrings, s, bySeg, sepAfter, depth, reading) {
  const cIdx = operands.findIndex((w) => DASH_C_RE.test(w.text));
  if (cIdx !== -1) {
    // Mode c: the next operand is the script; stdin is DATA (not scanned).
    const script = operands[cIdx + 1];
    if (script) return findKeyRead(script.text, depth + 1);
    return null;
  }
  let fileTok;
  for (let m = 0; m < operands.length; m++) {
    if (SHELL_VALUE_FLAGS.has(operands[m].text)) { m++; continue; }
    if (!operands[m].text.startsWith('-')) { fileTok = operands[m]; break; }
  }
  if (fileTok) {
    // Mode file: `bash <(echo 'cat .env')`; a plain file is checked as an operand.
    if (fileTok.procsub !== undefined) {
      const src = reconstructedProcsub(fileTok.procsub, reading);
      if (src !== null) return findKeyRead(src, depth + 1);
    }
    return null;
  }
  // Mode stdin: heredoc bodies, here-strings, and a piped echo/printf source.
  for (const h of heredocs) {
    const hit = findKeyRead(h.text, depth + 1);
    if (hit) return hit;
  }
  for (const hs of hereStrings) {
    const hit = findKeyRead(hs, depth + 1);
    if (hit) return hit;
  }
  const { op, prevSeg } = precedingOp(s, bySeg, sepAfter);
  if ((op === '|' || op === '|&') && prevSeg >= 0) {
    const src = reconstructedScript((bySeg.get(prevSeg) || []).filter((t) => t.kind === 'word'));
    if (src !== null) return findKeyRead(src, depth + 1);
  }
  return null;
}

// `find … | xargs cat`: the upstream segment's operands become file names the
// sub-command reads. Only inferred across a real pipe and when stdin is not
// redirected by `-a`/`--arg-file`. A sub-command that is itself a shell
// (`xargs -I{} sh -c 'cat .env'`) carries a literal script and is scanned in
// mode c whether or not a pipe feeds it.
// K35: the replace strings an xargs option list sets (`-I R`, `-IR`, `--replace[=R]`, `{}` by default): in a shell body
// xargs puts each input there, a value nothing shows.
const XARGS_INPUT_REF = '${__dhx_xargs_input}';
// K37: xargs's short options taking a value (GNU findutils: `-a`, `-d`, `-E`, `-I`, `-L`, `-n`, `-P`, `-s` always; `-e`,
// `-i`, `-l` only attached). The letter of a cluster's first such option and the rest after it, or letter null.
const XARGS_REQ_VALUE = new Set(['a', 'd', 'E', 'I', 'L', 'n', 'P', 's']);
const XARGS_OPT_VALUE = new Set(['e', 'i', 'l']);
function xargsCluster(t) {
  for (let i = 1; i < t.length; i++) if (XARGS_REQ_VALUE.has(t[i]) || XARGS_OPT_VALUE.has(t[i])) return { letter: t[i], rest: t.slice(i + 1) };
  return { letter: null, rest: '' };
}
// The sub-command's index with a cluster ending in a letter that takes a value (`-0I {}`) taking the next word, which
// xargsSubCommand reads as the sub-command (-1 for none).
function xargsClusterSubIdx(operands) {
  for (let m = 0; m < operands.length; m++) {
    const t = operands[m].text;
    if (XARGS_VALUE_FLAGS.has(t) || t === '--arg-file') { m++; continue; }
    if (t.startsWith('--')) continue;
    if (t.startsWith('-') && t.length > 1) {
      const c = xargsCluster(t);
      if (c.letter !== null && c.rest === '' && XARGS_REQ_VALUE.has(c.letter)) m++;
      continue;
    }
    return m;
  }
  return -1;
}
// K37: a body word headed by the replace string (`cat {}/*/*/*`, `"{}"/x`) reads a path under the input, a directory
// nothing shows: the body again with that head dropped, after `cd` to the input (an unknown head with no tail, K28).
// null when no word is so headed.
const XARGS_HEAD_RE = /(^|[\s"'=(;|&<>`])\$\{__dhx_xargs_input\}(["']?)\/+/g;
function xargsHeadedBody(body) {
  let changed = false;
  const outw = body.map((w) => {
    const t = w.text.replace(XARGS_HEAD_RE, '$1$2');
    if (t === w.text) return w;
    changed = true;
    return { ...w, text: 'cd ' + XARGS_INPUT_REF + ' && ' + t };
  });
  return changed ? outw : null;
}
// The K35 readings of a shell body at sub-command index `idx` (the body as written is read by the caller): with each
// replace string an unset reference, then (K37) with a word it heads read under it.
function scanXargsReplaced(operands, idx, s, bySeg, sepAfter, depth, reading) {
  const strings = xargsReplaceStrings(operands.slice(0, idx));
  if (!strings.length) return null;
  const body = operands.slice(idx + 1).map((w) => ({ ...w, text: strings.reduce((t, r) => t.split(r).join(XARGS_INPUT_REF), w.text) }));
  const fed = scanShellInterpreter(body, [], [], s, bySeg, sepAfter, depth, reading);
  if (fed) return fed;
  const headed = xargsHeadedBody(body);
  return headed === null ? null : scanShellInterpreter(headed, [], [], s, bySeg, sepAfter, depth, reading);
}
function xargsReplaceStrings(opts) {
  const out = [];
  for (let m = 0; m < opts.length && out.length < 8; m++) {
    const t = opts[m].text;
    if (t === '-I' && m + 1 < opts.length) out.push(opts[++m].text);
    else if (t.startsWith('-I') && t.length > 2) out.push(t.slice(2));
    // K37: inside a short-option cluster (`-0I{}`, `-0I {}`); a cluster ending in another value letter takes the next word.
    else if (/^-[^-]/.test(t) && !XARGS_VALUE_FLAGS.has(t)) {
      const c = xargsCluster(t);
      if (c.letter === 'I') { if (c.rest !== '') out.push(c.rest); else if (m + 1 < opts.length) out.push(opts[++m].text); }
      else if (c.letter !== null && c.rest === '' && XARGS_REQ_VALUE.has(c.letter)) m++;
    }
    else if (t === '--replace') out.push('{}');
    else if (t.startsWith('--replace=')) out.push(t.slice(10) || '{}');
    else if (XARGS_VALUE_FLAGS.has(t)) m++;
  }
  return out.filter((r) => r !== '');
}
function scanXargsPipe(operands, s, bySeg, sepAfter, depth, reading) {
  const { subIdx, argFile } = xargsSubCommand(operands);
  if (subIdx === -1) return null; // no sub-command: xargs defaults to echo

  const subBase = lastSegment(operands[subIdx].text).toLowerCase();
  if (SHELL_INTERPRETERS.has(subBase)) {
    // Heredocs/here-strings belong to xargs, not the sub-shell; pass none.
    const hit = scanShellInterpreter(operands.slice(subIdx + 1), [], [], s, bySeg, sepAfter, depth, reading);
    if (hit) return hit;
    // K35: the body again with each replace string an unset reference (`cd {}` is an unknown head, K28).
    const repl = xargsReplaceStrings(operands.slice(0, subIdx));
    if (repl.length) {
      const body = operands.slice(subIdx + 1).map((w) => ({ ...w, text: repl.reduce((t, r) => t.split(r).join(XARGS_INPUT_REF), w.text) }));
      const fed = scanShellInterpreter(body, [], [], s, bySeg, sepAfter, depth, reading);
      if (fed) return fed;
      // K37: a word the replace string heads (`cat {}/*/*/*`) read under it.
      const headed = xargsHeadedBody(body);
      const under = headed === null ? null : scanShellInterpreter(headed, [], [], s, bySeg, sepAfter, depth, reading);
      if (under) return under;
    }
  }
  // K37: a cluster ending in a value letter (`-0I {}`) takes the next word, so the sub-command is the word after it.
  const csub = xargsClusterSubIdx(operands);
  if (csub !== -1 && csub !== subIdx && SHELL_INTERPRETERS.has(lastSegment(operands[csub].text).toLowerCase())) {
    const asWritten = scanShellInterpreter(operands.slice(csub + 1), [], [], s, bySeg, sepAfter, depth, reading);
    if (asWritten) return asWritten;
    const replaced = scanXargsReplaced(operands, csub, s, bySeg, sepAfter, depth, reading);
    if (replaced) return replaced;
  }
  if (argFile) return null; // stdin replaced by a file — no pipeline inference
  if (NON_READING_COMMANDS.has(subBase)) return null;

  const { op, prevSeg } = precedingOp(s, bySeg, sepAfter);
  if (op !== '|' && op !== '|&') return null;
  if (prevSeg < 0) return null;

  // Every upstream operand is a candidate file name — the NON_READING
  // exemption is bypassed for it, but the `*.pub` exemption in isKeyBasename
  // still holds.
  const prevCmd = resolveCommand((bySeg.get(prevSeg) || []).filter((t) => t.kind === 'word'));
  if (!prevCmd) return null;
  // K30: an upstream find prints the paths its tests select (findSelectsSecret), not its operands.
  if (prevCmd.base === 'find') {
    const sel = findSelectsSecret(prevCmd.operands);
    if (sel !== null) return secretRead(sel);
  }
  for (const w of prevCmd.operands) {
    if (operandNamesSecret(w.text)) return secretRead(w.text);
  }
  return null;
}

// ---------------------------------------------------------------------------
// Emission
// ---------------------------------------------------------------------------

const PATTERN_TEXT = 'SSH private keys (id_<algorithm>[_sk][suffix] and every IdentityFile in the ' +
  'configured ssh configs, never *.pub), ~/.aws/credentials, and whole .ssh / .aws directories';

function reasonFor(code, tool, target) {
  if (code === 'command-too-large') {
    return `Key read guard: this Bash command is over ${MAX_COMMAND_LENGTH} characters and ` +
      'cannot be checked for key-file reads. Split it into smaller commands.';
  }
  if (code === 'command-too-complex') {
    return 'Key read guard: this Bash command is nested deep enough to overflow the parser, or needs ' +
      'more work than the scan allows, so it cannot be checked for key-file reads. Split it into ' +
      'smaller commands.';
  }
  if (code === 'glob-too-complex') {
    return `Key read guard: the Grep glob '${target}' expands to more than ${MAX_GLOB_ALTERNATIVES} ` +
      'alternatives, or holds too many brace groups to expand, and cannot be checked for key-file ' +
      'matches. Use a narrower glob.';
  }
  if (code === 'ansi-c-unterminated') {
    return `Key read guard: the $'…' quote at ${target} never closes, so the rest of this Bash ` +
      'command cannot be checked for key-file reads. Close the quote, or use plain quotes.';
  }
  if (code === 'ansi-c-undecodable') {
    return `Key read guard: the $'…' word at ${target} has no single value to check for a ` +
      'key-file name: it holds a NUL, which shells cut differently, or a code point zsh ' +
      'refuses. Spell the word with plain quotes, or let the command decode the bytes itself ' +
      "(printf '\\xNN').";
  }
  if (code === 'container-read') {
    return `Key read guard: this container command hands '${target}' to a container (--env-file, ` +
      'a file bind-mount, or a --mount / --secret source). It is a secret-class file (.env, ' +
      `.env.<suffix>, .secrets, a configured secret file, or ${PATTERN_TEXT}), and the container ` +
      'can print it back under a ' +
      'name no read guard sees. If the operator needs this run, they can run it themselves with ' +
      '`! <command>`; to give a container config, use a non-secret file (.env.example) or ' +
      'individual -e VAR=value flags the operator supplies.';
  }
  if (code === 'container-broad-mount') {
    return `Key read guard: this container command mounts '${target}', a broad host directory ` +
      '(/, home or an ancestor of it, the session cwd or an ancestor, a git repo root, a Windows ' +
      'drive, or an unknowable path like $(pwd)). It holds secret files (.env, SSH keys) the ' +
      'container could print. Mount the specific subdirectory the container needs ' +
      '(-v ./data:/data), or ask the operator to run it with `! <command>`.';
  }
  if (code === 'container-readback') {
    return 'Key read guard: `compose config` renders env_file VALUES (secrets) into its output. ' +
      'Validate with `config --quiet`, inspect structure with `config --no-interpolate`, or list ' +
      'with --services / --images / --volumes / --profiles.';
  }
  if (code === 'configured-secret') {
    return `Key read guard: ${tool} would read '${target}', a configured secret file (a name or ` +
      'path listed under secret_dirs / secret_files in config/key-read-guard.json, e.g. a ' +
      'file-mounted Compose secret, or /run/secrets inside a container). Secret values must not ' +
      'be read into the conversation. Listing, stat and chmod stay allowed; let the program that ' +
      'needs the value read the file itself, or ask the operator to run the command with `! <command>`.';
  }
  return `Key read guard: ${tool} would read '${target}', which matches a protected credential ` +
    `(${PATTERN_TEXT}). Key material must not be read into the conversation. To USE a key, ` +
    'pass it with -i to ssh/scp or load it with ssh-add; for a fingerprint run ssh-keygen -lf on ' +
    'the .pub file. ssh config, known_hosts, authorized_keys and *.pub stay readable.';
}

function emitBlock(code, tool, target) {
  deny(reasonFor(code === 'key-read' && secretHit ? 'configured-secret' : code, tool, target));
}

// Strips a `module:` prefix so Kimi's `kimi_cli.tools.file:Grep` (not in the
// KIMI_TOOL_NAMES map — Grep has the same name on both buses) matches.
function bareToolName(raw) {
  return typeof raw === 'string' ? raw.slice(raw.lastIndexOf(':') + 1) : '';
}

// #2304: Kimi's native hook bus delivers Kimi's tool vocabulary in the
// payload (ReadFile / Shell) and `path` instead of `file_path`; the map and
// normalizer below are the byte-identical copy every guard carries (bound by
// tests/kimi-guard-normalization-parity.test.cjs — do not edit locally).
// Grep keeps its name on Kimi and is not in the map; bareToolName() above
// strips the module prefix for it.
const KIMI_TOOL_NAMES = new Map([['WriteFile', 'Write'], ['StrReplaceFile', 'Edit'], ['ReadFile', 'Read'], ['Shell', 'Bash']]);
function normalizeKimiPayload(data) {
  // #2595 (review nit): `JSON.parse('null')` is null, and null/primitive
  // payloads reached the `data.tool_name` read below and threw — falsifying
  // this function's own "total over the inputs JSON can express" claim, which
  // property (e) now tests directly. Harmless in practice (a null payload has
  // nothing to guard, and the throw landed in the same fail-open catch as the
  // exit-0 it now takes deliberately) but the claim should be true as stated.
  if (data === null || typeof data !== 'object') return data;
  const raw = data.tool_name;
  if (typeof raw !== 'string') return data;
  const mapped = KIMI_TOOL_NAMES.get(raw.slice(raw.lastIndexOf(':') + 1));
  if (!mapped) return data;
  data.tool_name = mapped;
  if (data.tool_response === undefined && data.tool_output !== undefined) {
    data.tool_response = data.tool_output;
  }
  const input = data.tool_input;
  if (input && typeof input === 'object') {
    // #2547 (review): Kimi's `path` is AUTHORITATIVE — it must win outright,
    // not merely fill in when `file_path` happens to be absent. kimi-cli's file
    // tools carry no `file_path` field at all (src/kimi_cli/tools/file/write.py,
    // replace.py, @ 4a550ef — the SHA #2547 pins), and soul/toolset.py hands the
    // model's raw json-parsed
    // arguments to PreToolUse verbatim, doing typed validation only later inside
    // tool.call() — after the hook has already decided. So a `file_path` in a
    // Kimi payload is ALWAYS model-supplied, and under the old `=== undefined`
    // condition it SHADOWED the field kimi-cli actually executes on. A payload
    // pairing a cross-root `path` with a spurious `file_path: ""` left every
    // guard reading an empty string and exiting 0, while the identical write
    // without the extra key blocked — a bypass needing no crash at all. The same
    // shadowing also preserved a NON-STRING `file_path` (`[]`), which threw
    // inside gsd-worktree-path-guard's path.isAbsolute() and reached its outer
    // `catch { process.exit(0) }`: the same crash-to-allow this fix closes
    // elsewhere, reached through the guard's own read rather than through
    // normalization. Overwriting can only ever narrow what a guard inspects to
    // the path that will actually be written, so it cannot under-block.
    if (typeof input.path === 'string') {
      input.file_path = input.path;
    }
    const edits = Array.isArray(input.edit) ? input.edit
      : (input.edit && typeof input.edit === 'object') ? [input.edit] : [];
    if (edits.length) {
      // #2547: `e?.old`, not `e.old` — `??` guards the value, not the
      // dereference, so a NULLISH entry (`edit: [null]`) threw a TypeError
      // here. normalizeKimiPayload runs before any tool dispatch, so that throw
      // reached each guard's outer `catch { process.exit(0) }` and silently
      // downgraded a should-BLOCK call into an allow. (A string/number entry
      // never threw — `('x').old` is a legal read yielding undefined.)
      //
      // The String() coercion is guarded for the same reason: `{"toString":
      // null}` is valid JSON that throws "Cannot convert object to primitive
      // value", which is the identical crash-to-allow with a different
      // trigger. Degrading only the non-coercible entry to '' keeps
      // stringification intact for every value that CAN coerce (numbers,
      // arrays, plain objects), so nothing downstream — including
      // gsd-prompt-guard's scan of new_string — loses content it saw before.
      const editText = (v) => { try { return String(v ?? ''); } catch { return ''; } };
      // #2595 (review Major 2): reconstruct UNCONDITIONALLY, mirroring the
      // `path` decision above rather than merely filling in when the field
      // happens to be absent. kimi-cli's StrReplaceFile schema is `path` +
      // `edit` only (src/kimi_cli/tools/file/replace.py @ 4a550ef) — it carries
      // no `old_string`/`new_string` at all, so either field appearing in a
      // Kimi payload is ALWAYS model-supplied, exactly like `file_path`. Under
      // the old `=== undefined` condition a model-supplied `new_string: ""`
      // SHADOWED the reconstruction, leaving gsd-prompt-guard's injection scan
      // reading '' and exiting at its `if (!content)` before it ever saw the
      // real `edit[].new` — a one-key bypass of the very scan this fix's
      // guarded coercion exists to keep fed. A `typeof` test would NOT close
      // it: a benign non-empty string shadows just as effectively as ''.
      input.old_string = edits.map((e) => editText(e?.old)).join('\n');
      input.new_string = edits.map((e) => editText(e?.new)).join('\n');
    }
  }
  return data;
}

// The extractor options the FILLED VALUES pass reads. Exported: scripts/extractor-candidate-verify.sh
// check 4 selects this guard's replays by the extraction they give (scripts/extractor-stream-split.js).
const FILLED_OPTIONS = Object.freeze({ fillTopLevel: true, altValues: true, srcWords: true, readTargets: true });

// A filled word rebuilt for the rescan with bash's pattern characters unquoted (K25): `*`, `?`, `[` and `]`,
// the bracket-expression characters and a leading `~` stay bare, every other run is single-quoted.
function shQuotePattern(s) {
  let out = '';
  let run = '';
  for (let i = 0; i < s.length; i++) {
    const ch = s[i];
    if (/[*?[\]A-Za-z0-9_.\/,:=+%@^!-]/.test(ch) || (ch === '~' && i === 0)) {
      if (run !== '') { out += shQuote(run); run = ''; }
      out += ch;
    } else run += ch;
  }
  return run !== '' ? out + shQuote(run) : out;
}
// A `globsHead` word rebuilt for the rescan (K36, K38): each reference left as written kept a reference and each
// substitution put back as `$(…)`, bare where its `$` was unquoted (a `$NAME` braced, so the text after it cannot
// extend the name) and double-quoted where it was quoted; every other run rebuilt as K25 rebuilds a pattern word.
// K38: the substitution text a `globsHead` rebuild puts back, at most, per word (longer: `$(:)`).
const SUB_TEXT_MAX = 1024;
function shQuoteHeadPattern(s, refs) {
  let out = '';
  let k = 0;
  let subText = SUB_TEXT_MAX;
  for (const [a, e, bare, sub] of refs) {
    if (a < k || e > s.length) return shQuote(s);
    out += shQuotePattern(s.slice(k, a));
    // K38: a substitution (zero-width, `sub` the text it runs) put back as written, `$(…)`; past the text budget `$(:)`.
    if (typeof sub === 'string') {
      const t = sub.length <= subText ? sub : ':';
      if (t === sub) subText -= sub.length;
      out += bare ? '$(' + t + ')' : '"$(' + t + ')"';
      k = e;
      continue;
    }
    const ref = s.slice(a, e);
    out += bare ? (/^\$[A-Za-z_][A-Za-z0-9_]*$/.test(ref) ? '${' + ref.slice(1) + '}' : ref) : '"' + ref + '"';
    k = e;
  }
  return out + shQuotePattern(s.slice(k));
}
// FILLED VALUES (see header; vendor transform K13). The first deny a filled value makes, or null.
function filledValueRead(command) {
  if (!command.includes('$')) return null;
  const ex = filledExtraction(command);
  for (const r of ex.reads || []) {
    if (namesKeyOperand(r.src)) continue;
    // K25: a filled redirect target is judged as a pattern (operator ruling 2026-11-25).
    for (const v of r.vals) if (namesKeyOperand(v, true)) return { code: 'key-read', text: v };
  }
  for (const c of ex.commands) {
    if (!Array.isArray(c.src) || !Array.isArray(c.words) || !c.words.length) continue;
    // K31: a mixed-quoting word bash globs (`globsMixed`) is rebuilt as a pattern too.
    const pat = new Set((c.globs || []).concat(c.globsMixed || []));
    // K36: a pattern word unknown only by references left as written (`globsHead`) keeps them references.
    const head = new Map((c.globsHead || []).map((g) => [g.i, g.refs]));
    const hit = scanBashCommand(c.words.map((w, i) => (pat.has(i) ? shQuotePattern(w)
      : head.has(i) ? shQuoteHeadPattern(w, head.get(i)) : shQuote(w))).join(' '));
    if (hit === null) continue;
    // The deny text is chosen from these two (emitBlock); the as-written rescan may reset them.
    const code = hit.code === 'key-read' ? (containerHitCode || 'key-read') : hit.code;
    const secret = secretHit;
    if (scanBashCommand(c.src.map(shQuote).join(' ')) === null) {
      secretHit = secret;
      return { code, text: hit.text };
    }
  }
  return null;
}

// ---------------------------------------------------------------------------
// Words no program opens (dhx, 2026-11-25 — see header; vendor transform K18)
// ---------------------------------------------------------------------------

// A reserved word as bash reads it: unquoted, with no quoted fragment (K12 `frags`).
function bareKeyword(w, kw) {
  return !!w && w.quoted === 'none' && !w.frags && w.text === kw;
}

// The clause a segment opens behind its leading reserved words: `case WORD in [PATTERN]` ({ kind: 'case' }),
// `for` / `select NAME in WORDS` ({ kind: 'loop', name, head: the words through `in`, list: the list words }),
// or null.
function listClause(words) {
  let i = 0;
  while (i < words.length && words[i].quoted === 'none' && !words[i].frags && LEADING_KEYWORDS.has(words[i].text)) i++;
  const w = words[i];
  if (bareKeyword(w, 'case') && bareKeyword(words[i + 2], 'in')) return { kind: 'case' };
  const v = words[i + 1];
  if ((bareKeyword(w, 'for') || bareKeyword(w, 'select')) && v && v.quoted === 'none' && !v.frags
      && /^[A-Za-z_][A-Za-z0-9_]*$/.test(v.text) && bareKeyword(words[i + 2], 'in')) {
    return { kind: 'loop', name: v.text, head: new Set(words.slice(0, i + 3)), list: new Set(words.slice(i + 3)) };
  }
  return null;
}

// Commands an operand of which names no file they open: tests print nothing; the rest print names (or, given
// -v, report them), so their output must reach the conversation alone. NON_READING_COMMANDS less `file` (its -f
// reads a list) and the cd / export builtins (a later command reads through them).
const LOOP_TESTS = new Set(['test', '[', '[[']);
const LOOP_PRINTS = new Set(['echo', 'printf', 'ls', 'stat', 'basename', 'dirname', 'realpath', 'touch', 'rm', 'chmod',
  'chown', 'mkdir']);
// Commands that can reach a variable without its name written in the command, or hand it to one that does.
const LOOP_OPAQUE = new Set(['eval', 'source', '.', 'declare', 'typeset', 'local', 'export', 'readonly', 'set']);

// Output stays in the conversation: the top command level (no substitution, `bash -c` or eval body), no pipe,
// and every output redirect to /dev/null.
function outputStaysInConversation(tokens, depth) {
  if (depth !== 0) return false;
  for (let k = 0; k < tokens.length; k++) {
    const t = tokens[k];
    if (t.kind === 'sep' && (t.text === '|' || t.text === '|&')) return false;
    if (t.kind === 'op' && !t.read && !t.dup && t.text.includes('>')) {
      const target = tokens[k + 1];
      if (!target || target.kind !== 'word' || target.text !== '/dev/null') return false;
    }
  }
  return true;
}

// True when every use of loop variable `name` in this command level opens nothing: each word holding the name
// (in its text, a substitution or a process substitution) is a plain operand of a LOOP_TESTS command, or of a
// LOOP_PRINTS one whose output stays in the conversation (printf without -v). Any other holder — a redirect
// target, a heredoc, an assignment, a wrapper, a command name, a substitution, any other command — keeps the
// list word's checks, and so does any `${!` or LOOP_OPAQUE command at this level.
function loopVarOpensNothing(name, tokens, loopSeg, depth) {
  const ref = new RegExp('(?:^|[^A-Za-z0-9_])' + name + '(?![A-Za-z0-9_])');
  const subsOf = (t) => [...(Array.isArray(t.subs) ? t.subs : []), ...(typeof t.procsub === 'string' ? [t.procsub] : [])];
  const holds = (t) => ref.test(t.text) || subsOf(t).some((s) => ref.test(s));
  const bySeg = new Map();
  for (const t of tokens) {
    if (t.text.includes('${!') || subsOf(t).some((s) => s.includes('${!'))) return false;
    if (t.kind === 'heredoc') { if (holds(t)) return false; continue; }
    if (t.kind === 'sep') continue;
    if (!bySeg.has(t.seg)) bySeg.set(t.seg, []);
    bySeg.get(t.seg).push(t);
  }
  const quiet = outputStaysInConversation(tokens, depth);
  for (const [seg, segTokens] of bySeg) {
    const words = [];
    for (let k = 0; k < segTokens.length; k++) {
      const t = segTokens[k];
      if (t.kind === 'op') {
        if (t.dup) continue;
        const target = segTokens[k + 1];
        if (target && target.kind === 'word') { k++; if (holds(target)) return false; }
        continue;
      }
      words.push(t);
    }
    let i = 0;
    while (i < words.length && words[i].quoted === 'none' && !words[i].frags && LEADING_KEYWORDS.has(words[i].text)) i++;
    const cmd = resolveCommand(words.slice(i));
    if (cmd !== null && LOOP_OPAQUE.has(cmd.base)) return false;
    if (seg === loopSeg || !words.some(holds)) continue;
    if (cmd === null || words.slice(0, words.length - cmd.operands.length).some(holds)) return false;
    if (cmd.operands.some((o) => subsOf(o).some((s) => ref.test(s)))) return false;
    if (LOOP_TESTS.has(cmd.base)) continue;
    if (LOOP_PRINTS.has(cmd.base) && quiet && !(cmd.base === 'printf' && cmd.operands.some((o) => /^-[A-Za-z]*v/.test(o.text)))) continue;
    return false;
  }
  return true;
}

// A grep-family NAME FILTER (`--include=GLOB`, `--exclude=GLOB`, `--exclude-dir=GLOB`, the value attached): grep
// matches names against the glob and opens only the files its operands reach. A separate value word
// (`--include *.toml`) stays checked: bash may expand it into more words, the second a file grep reads.
const GREP_FILTERS = new Set(['--include', '--exclude', '--exclude-dir']);
function filterWords(operands, sp) {
  const r = getoptScan(operands, 0, sp);
  const at = new Set();
  for (const o of r.opts) if (GREP_FILTERS.has(o.name) && o.val && o.val.at === o.at) at.add(o.at);
  return { at, pos: new Set(r.pos) };
}
// GREP_MODELS is [GNU, GNU under POSIXLY_CORRECT, ugrep]. A filter word GNU and ugrep both read as one is
// skipped when the POSIX model reads it so too; when the POSIX model reads it as a positional (it follows the
// pattern), it is a FILE named by the whole word and is judged as one (filterWordAsFile). A word holding an
// expansion or a substitution stays checked: an unquoted one splits.
function grepFilterRoles(operands, roles) {
  const [gnu, posix, ugrep] = GREP_MODELS.map((sp) => filterWords(operands, sp));
  for (const i of gnu.at) {
    const w = operands[i];
    if (!ugrep.at.has(i) || w.text.includes('$') || w.text.includes('`') || (w.subs && w.subs.length) || w.procsub !== undefined) continue;
    if (posix.at.has(i)) roles.skip.add(i);
    else if (posix.pos.has(i)) roles.asFile.add(i);
  }
}
// The file `--include=<glob>` names, for the POSIX reading: its whole basename begins `--`, so only the directory
// tests can select it; a value holding a `/` gets the ordinary check.
function filterWordAsFile(w) {
  if (w.text.includes('/')) return namesKey(normalizeOperand(w.text), w.globBare === true);
  if (dirsSelectSecret(w.text)) { secretHit = true; return true; }
  return false;
}

// The PreToolUse entry. Tests load the scanners in-process (module.exports
// below); the hook body runs only when the file is executed as the hook.
function main() {
  let input = '';
  const stdinTimeout = setTimeout(() => deny('Key read guard: no tool input within 3 s'), 3000);
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', chunk => input += chunk);
  process.stdin.on('end', () => {
    clearTimeout(stdinTimeout);
    let tool = '';
    try {
      const data = normalizeKimiPayload(JSON.parse(input));

      // A null/primitive payload has nothing to guard — exit deliberately
      // rather than throwing into the fail-open catch below (#2595 class).
      if (data === null || typeof data !== 'object') {
        allow(undefined);
      }

      tool = bareToolName(data.tool_name);
      if (tool !== 'Read' && tool !== 'Grep' && tool !== 'Bash') {
        allow(undefined);
      }
      if (!data.tool_input || typeof data.tool_input !== 'object') {
        allow(undefined);
      }

      // Every payload field is read TYPED in a single statement (#2547 class):
      // `[]`/`{}` are truthy and a non-string degrades to '' here.
      if (tool === 'Read') {
        const filePath = typeof data.tool_input.file_path === 'string' ? data.tool_input.file_path : '';
        // K45: a relative path resolves against the payload cwd, as the Grep and Bash arms read it.
        hookCwd = typeof data.cwd === 'string' && data.cwd !== '' ? data.cwd : process.cwd();
        if (namesKey(filePath)) emitBlock('key-read', tool, filePath);
        allow(undefined);
      }

      if (tool === 'Grep') {
        const grepPath = typeof data.tool_input.path === 'string' ? data.tool_input.path
          : (typeof data.tool_input.file_path === 'string' ? data.tool_input.file_path : '');
        // K33 Grep arm: the root resolves against the payload cwd, and an omitted path searches the cwd itself.
        hookCwd = typeof data.cwd === 'string' && data.cwd !== '' ? data.cwd : process.cwd();
        const grepRoot = grepPath === '' ? '.' : grepPath;
        if (namesKey(grepRoot)) emitBlock('key-read', tool, grepRoot);
        const glob = typeof data.tool_input.glob === 'string' ? data.tool_input.glob : '';
        if (glob !== '' && grepGlobSelectsSecret(grepPath, glob)) { secretHit = true; emitBlock('key-read', tool, glob); }
        // K45: the key files the glob selects; the text test below stands for a `.ssh` outside every known home.
        const keyVerdict = glob === '' ? null : grepGlobKeyVerdict(grepPath, glob);
        if (keyVerdict) { secretHit = false; emitBlock(keyVerdict, tool, glob); }
        if (glob !== '' && /\.ssh|\.aws/i.test(grepPath + ' ' + glob)) {
          const verdict = grepGlobVerdict(glob);
          if (verdict) emitBlock(verdict, tool, glob);
        }
        allow(undefined);
      }

      // Bash
      const command = typeof data.tool_input.command === 'string' ? data.tool_input.command : '';
      if (command !== '') {
        const cwd = typeof data.cwd === 'string' && data.cwd !== '' ? data.cwd : process.cwd();
        const verdict = denyRules.evaluate(command, process.env, cwd);
        if (verdict) deny(verdict.reason);
      }
      hookCwd = typeof data.cwd === 'string' && data.cwd !== '' ? data.cwd : process.cwd();
      cdDirs = null;
      if (command === '' || !bashPrefilter(command)) allow(undefined);
      bashCommandText = command;
      if (command.length > MAX_COMMAND_LENGTH) emitBlock('command-too-large', tool, '');
      const hit = scanBashCommand(command);
      if (hit !== null) emitBlock(hit.code === 'key-read' ? (containerHitCode || 'key-read') : hit.code, tool, hit.text);
      const filled = filledValueRead(command);
      if (filled !== null) emitBlock(filled.code, tool, filled.text);
      if (readingBug !== null) deny('Key read guard: internal error (a shell reading of the command failed)');
      allow(undefined);
    } catch (e) {
      // A stack overflow is a limit, not a bug: failing open on it allows a
      // read the check had not reached. findKeyRead turns its own into
      // `command-too-complex`, and one anywhere else in a Bash check is that too.
      if (e instanceof RangeError && tool === 'Bash') emitBlock('command-too-complex', tool, '');
      // Any other error fails closed (dhx K7): ON_CRASH is declared DENY at module top (#3911).
      crash(ON_CRASH, undefined);
    }
  });
}

module.exports = {
  findKeyRead, findKeyReadUnderOtherReadings, scanBashCommand, workSpent, MAX_SCAN_SEPARATORS, MAX_SCAN_CHARACTERS,
  FILLED_OPTIONS, prefilterPasses,
};

if (require.main === module) main();
