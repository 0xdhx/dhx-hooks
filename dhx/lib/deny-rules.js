// deny-rules.js — re-apply the LIVE `Bash(...)` deny rules to every command a Bash call will
// execute, including the ones Claude Code's own matcher never sees.
//
// WHY: CC's deny matcher tests each parsed subcommand's text, but never unwraps bash -c /
// sh -c / eval strings, and before CC 2.1.319 did not strip a `PATH=` prefix (HP-060: 2.1.319
// matches past it, so the PATH= strip here is defence in depth on current builds; hooks
// .planning/backlog/shipped/2026-10-01-cc-deny-rules-never-unwrap-bash-c-sh-c-eval.md). Under
// bypassPermissions those wrapped forms EXECUTE. Hosted in dhx/dhx-key-read-guard.js's process
// (no extra node per Bash call); hooks run before deny rules, so an exit 2 here wins.
//
// RULE SHAPES — reproduced from the CC 2.1.292 bundle (HP-037; literals `type:"wildcard"`,
// `function M9(`): `X:*` is a legacy prefix (the command is X, or X then a space; also
// `xargs X…`); any unescaped `*` makes a wildcard (regex-escaped, `*`→`.*`, `\*` literal,
// `/**/` globstar, anchored, dotall; a pattern ending ` *` with exactly ONE `*` makes that tail
// optional, so `git push --force *` also matches bare `git push --force`; also tried as
// `xargs <pattern>`); anything else is exact. Candidates are each extracted command's dequoted
// words joined by one space — a superset of CC's raw-text match (`git push "--force"` matches
// here and not there). A rule holding quotes or backslashes is compared in that same dequoted
// form as well.
//
// WRAPPER RULES (2026-12-18): the extractor strips a wrapper (sudo, env, timeout, nohup …) and lists the command
// behind it, so a rule naming the wrapper (statforge's `Bash(sudo *)`) matched nothing here, and `bash -c 'sudo ls'`
// ran: CC's matcher reads no body. Each wrapped command is now also matched as written from each wrapper on
// (`timeout 5 sudo ls`, then `sudo ls`). Stated residual: a rule naming a wrapper AND the command behind it
// (`Bash(sudo rm *)`) is not matched against an argument known only at run time (`bash -c 'sudo $X /'`).
//
// UNKNOWN ARGUMENTS (operator ruling 2026-10-07): a body command whose word `unresolvedAt` is
// only known at runtime (an env value, a `$( )` result, a positional the body can shift) is
// refused when a wildcard or `X:*` rule could still match with that word unknown — its literal
// head (the text before the first `*`) is consistent with the words before it. Exact rules
// (`rm -rf /`) compare literally only: `trap 'rm -rf "$T"' EXIT` is not refused.
//
// FAIL CLOSED, SCOPED: an unreadable / unparsable settings file, an opaque body, or an internal
// error denies only a command that carries an unwrap construct (body, find -exec, PATH=, an
// opaque body) — the forms CC's matcher cannot see. A plain command is still checked against
// every readable file; CC itself skips an invalid non-user file, so while one is broken its
// rules guard nothing CC runs unwrapped either (HP-082). With zero Bash deny rules nothing is
// denied.
//
// DD OUTPUT TARGET (operator ruling 2026-10-07; replaces the old `Bash(dd if=*)` rule, which
// refused every dd whose FIRST operand was if= and missed `dd of=/dev/sdX if=x`). Always on,
// whatever the settings say: a dd (any wrapper, any body) whose `of=` operand, in any position,
// names a DEVICE is refused — block or character: /dev/sg* and /dev/mem are character devices
// and as destructive as /dev/sdX. Allowed devices, by spelling and never stat'd (/dev/stdout
// and /dev/fd/N would stat the HOOK's descriptors): /dev/null, /dev/zero, /dev/full,
// /dev/random, /dev/urandom, /dev/tty, /dev/stdout, /dev/stderr, /dev/fd/0-2. An inherited
// descriptor (/dev/fd/3 and up, or a `>&3` duplication) names nothing the hook can see and is
// refused as unknown. The target is
// stat'd following symlinks (/dev/disk/by-id/…); an absent path that names a disk
// (/dev/sd*, nvme*, vd*, hd*, xvd*, mmcblk*, loop*, dm-*, md*, sg*, mapper/, disk/) is refused,
// any other absent path runs, and a stat error other than absence is refused (unknown is not
// regular). A value known only at runtime (`of=$OUT`, `of=$(…)`, an empty `of=`) is refused. Relative targets
// resolve against the directory the dd runs in: the payload cwd moved by every `cd` / `pushd` /
// `popd` of its shell scope (a `cd` inside `( )`, `$( )` or `bash -c` moves only that shell, as in
// the git guard), a top-level command word completed at run time that may be one of them included
// (`G=cd; $G /dev`: RUN-TIME HEADS, by commandCwds); a `cd` whose target is known only at runtime makes that directory unknown, and a
// relative target there is refused. Any `cd` can FAIL and leave the shell where it was
// (`cd /dev; cd /nope || dd of=sda`), so the directory before it stays a candidate. The dd command's own output redirections (`dd … > /dev/sdX`,
// `2>`, `>>`, `&>`, read-write `<>`) are judged by the same policy. A runtime-built head (`$DD …`) is
// treated as dd when it carries an `of=`; without one, only an output redirection to an actual
// device refuses it (`$CMD > "$LOG"` runs). A dd run by xargs or parallel takes operands from its
// input at runtime (`xargs dd if=x` can receive `of=/dev/sdX`) and is refused; `{}` (find -exec,
// xargs -I, parallel) is a runtime value. /proc/<self|N>/fd/N is judged like /dev/fd/N. A dd that
// appears in shell code read from a process substitution or a here-string (`source <(echo dd …)`,
// `. /dev/stdin <<< "dd …"`, `bash < <(…)`) is code the hook cannot resolve and is refused. A
// redirection the dd inherits from an enclosing construct
// — a group, subshell, loop, `if`, `case`, a function call, `exec > f` — is not tied to a command by
// the extractor, so when the string holds a dd, EVERY output redirection in it, at any depth, is
// judged by the same policy (`{ dd …; } > /dev/sdX`, `exec >/dev/sdX; dd …`; a device write by
// another command in the same string is refused with it). A target known only at runtime is refused
// there only when it sits on a construct — a group / subshell close, `done` / `fi` / `esac`, `exec`,
// or a call to a function the string defines — never on another command's own redirect
// (`dd … | tr … > "/tmp/seg.$k"` runs: 2 such corpus calls). The dd FAMILY is judged the same way:
// sg_dd, dcfldd and dc3dd, whose written operands are of= / of2= / hof= / hofs= / ofs= / fhod= and
// every *log=. A write by ANOTHER command is the next clause's.
//
// DEVICE WRITES BY ANY COMMAND (operator ruling 2026-10-07 via /dhx:discuss mini, closing
// .planning/backlog/2026-10-07-device-writes-by-redirection-or-tee-are-unguarded.md). Always on.
// On this host a plain write to /dev/sdX fails (uid 1000 is not in group disk, sudo wants a
// password); the accident needs root, which `wsl.exe -u root` gives with no password — so the
// extractor unwraps wsl / wsl.exe and stdin-fed root shells (sudo -i / -s, doas -s, bare pkexec,
// bare wsl) and this clause judges what they run. Refused (code `device-write`):
//   - EVERY output redirection in the string, at any depth (the extractor's `redirects`), judged
//     in every directory any command of the string may run in;
//   - the WRITTEN operands of: tee, sponge, shred (every file); cp (the last operand, `-t DIR`,
//     and DIR/name of each source in case the target is a directory); ddrescue (every operand
//     after the input); rsync only with --write-devices (it otherwise replaces the node: a FIFO
//     test on 2026-10-07 showed cp and tee write INTO an existing special file while mv, install
//     and rsync --inplace replace it, so mv / install / truncate / pv / cat are not writers here);
//     each also behind busybox / toybox / `coreutils --coreutils-prog=`;
//   - EVERY operand of the disk tools (wipefs blkdiscard sgdisk sfdisk gdisk parted fdisk cfdisk
//     mkswap mkfs mkfs.* mke2fs mkdosfs mkntfs cryptsetup badblocks), read flags included
//     (`fdisk -l /dev/sda`), and a disk tool with ANY word known only at runtime.
// The device policy is the dd clause's (block device, absent disk-like name, per-process path,
// stat error other than absence) with three differences: a target known only at runtime is
// ALLOWED on a redirect or a general writer (28,424 + 7,226 + 1,052 such calls in 60 days;
// `DEV=/dev/sda; cp img "$DEV"` and `exec 3>"$DEV"` are the stated residual); an inherited fd is
// allowed (CC spawns the shell with fds 0-2 only; an fd opened in the string is judged where it
// opens); and a character device is allowed only when stat says it is a Unix98 pseudo-terminal
// (major 136-143) or a dd-safe device under another name (1:3/5/7/8/9, 5:0) — never by name, since
// a link named /dev/ttyUSB9 can point at /dev/sda.
// Every path — a target, a link's name and source, a `cd` — goes through ONE resolver (vresolve):
// the kernel's component walk, real symlinks followed where they stand (so `..` after them is
// physical), with the links and nodes THIS STRING makes (`ln` / `link`, `mv`, `cp -a/-R/-r/-d/-P/
// -s/-l`, `rsync -a/-D`, `mknod b|c|u` with its device number) laid over it: each forks the walk to
// every path it is given, chains to their end (order is not modelled). A walk applies each path the
// string moves or copies onto at most once, and follows at most 40 of the string's own symlinks in a
// row (the kernel's limit); one evaluation walks at most ALIAS_STEPS components in all. A bound that
// runs out refuses (2026-10-08: a `mv` round trip grew a walk without end). A word is expanded first as
// bash would — brace lists and sequences, also deciding which word is the command and which an
// operand; `~`, `~+`, `~user` (a missing user stays literal); `$HOME` / `$PWD`; pathname globs by a
// matcher that may over-match bash but never under-match (extglob, case folded; the string's own
// links count as entries) — refused past
// 4,096 paths, never truncated. Extglob words the tokenizer splits are scanned for in the raw string
// when the string turns extglob on (it is off in CC's shell). A `$NAME` head the string assigns
// literally is judged as the command it names. Verdicts carry a kind (runtime / inherited / device
// / unchecked); every allowance tests the kind, never the prose. Under `wsl -d NAME`
// with NAME other than $WSL_DISTRO_NAME (or `--system`, or a runtime name), the host cannot stat
// that distro's files: a /dev path is judged by name (refused unless dd-safe or /dev/pts/N) and
// any other path is allowed. NOT CLAIMED: script files,
// downloaded code, aliases and functions from the environment, docker containers
// (`docker run --privileged … sh -c`), a runtime-only target as above, a dd-safe name that itself
// refers to a device (/dev/stdout), an alias made outside the string.
//
// SETTINGS SOURCES (operator ruling 2026-10-07) — the union of every file CC can take Bash deny
// rules from, as a stated SUPERSET of CC's own set (HP-082):
//   user     DHX_DENY_SETTINGS=<path>, else ${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json
//            (CCS: a symlink to ~/.ccs/shared/settings.json); absent = unreadable.
//   managed  ${DHX_DENY_MANAGED_DIR:-/etc/claude-code}/managed-settings.json + managed-settings.d/*.json
//   project  <anchor>/.claude/settings.json and <anchor>/.claude/settings.local.json, plus the
//            anchor's canonical git root's .claude/settings.local.json (CC moves the local store
//            there and still merges the anchor's legacy copy). Anchors: CLAUDE_PROJECT_DIR, and
//            the payload cwd's worktree when it is a worktree of the same repo — EnterWorktree
//            re-points CC's settings anchor to the lane while CLAUDE_PROJECT_DIR stays the
//            launch dir, and no hook-visible field names the anchor CC is holding.
// A non-user file that does not exist contributes nothing; a non-array permissions.deny makes
// any file, the user file included, unreadable. Not reachable from a hook, so never read:
// `--settings` / flag settings and server-delivered managed settings. Probe:
// tests/probes/probe-shell-commands.js, tests/probes/probe-deny-rule-reeval.js.

'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { tokenize } = require('./shell-tokenize.js');
const { extractCommands, braceSeq: shellBraceSeq, braceSeqWords: shellBraceSeqWords,
  BRACE_BIG: SHELL_BRACE_BIG } = require('./shell-commands.js');

// Constructs whose presence makes the scoped fail-closed apply (see header).
const SCOPE_MARKERS = ['body', 'find-exec', 'path-assign', 'opaque'];
// Raw-text fallback for the same scope when extraction itself failed.
const WRAP_HINT_RE = /\b(?:eval|bash|sh|zsh|dash|ksh|su|xargs|env|flock|script|watch|find|trap|coproc)\b|\bPATH\+?=/;

function hasUnescapedStar(s) {
  for (let i = 0; i < s.length; i++) {
    if (s[i] !== '*') continue;
    let b = 0;
    for (let r = i - 1; r >= 0 && s[r] === '\\'; r--) b++;
    if (b % 2 === 0) return true;
  }
  return false;
}

function parseRule(content) {
  const m = /^(.+):\*$/s.exec(content);
  if (m) return { type: 'prefix', prefix: m[1] };
  if (hasUnescapedStar(content)) return { type: 'wildcard', pattern: content };
  return { type: 'exact', command: content };
}

const ESC_STAR = '\u0000ESCAPED_STAR\u0000';
const ESC_BACKSLASH = '\u0000ESCAPED_BACKSLASH\u0000';
const GLOBSTAR = '\u0000GLOBSTAR\u0000';
const _reCache = new Map();
function wildcardRegex(pattern) {
  if (_reCache.has(pattern)) return _reCache.get(pattern);
  const d = pattern.trim();
  let p = '';
  for (let g = 0; g < d.length; g++) {
    if (d[g] === '\\' && g + 1 < d.length) {
      if (d[g + 1] === '*') { p += ESC_STAR; g++; continue; }
      if (d[g + 1] === '\\') { p += ESC_BACKSLASH; g++; continue; }
    }
    p += d[g];
  }
  let S = p.replace(/[.+?^${}()|[\]\\'"]/g, '\\$&')
    .replace(/\/(?:\*\*\/)+/g, GLOBSTAR)
    .replaceAll('*', '.*')
    .replaceAll(GLOBSTAR, '/(?:.*/)?')
    .replaceAll(ESC_STAR, '\\*')
    .replaceAll(ESC_BACKSLASH, '\\\\');
  if (S.endsWith(' .*') && (p.match(/\*/g) || []).length === 1) S = S.slice(0, -3) + '( .*)?';
  const re = new RegExp(`^${S}$`, 's');
  _reCache.set(pattern, re);
  return re;
}

const ws = (s) => s.replace(/[ \t]+/g, ' ');

function matchRule(rule, cand) {
  if (rule.type === 'all') return true;
  if (matchShape(rule, cand)) return true;
  if (rule._alt === undefined) rule._alt = dequotedRule(rule);
  return rule._alt !== null && matchShape(rule._alt, cand);
}

function matchShape(rule, cand) {
  if (rule.type === 'exact') return cand === rule.command.trim() || ws(cand) === ws(rule.command.trim());
  if (rule.type === 'prefix') {
    const T = ws(rule.prefix);
    const C = ws(cand);
    if (C === T || C.startsWith(`${T} `)) return true;
    const X = `xargs ${T}`;
    return C === X || C.startsWith(`${X} `);
  }
  if (cand.includes('\u0000')) return false;
  return wildcardRegex(rule.pattern).test(cand) || wildcardRegex(`xargs ${rule.pattern}`).test(cand);
}

// The rule as the shell would hand it over: quotes removed, backslash escapes resolved.
function dequotedRule(rule) {
  const text = rule.type === 'prefix' ? rule.prefix : rule.type === 'exact' ? rule.command : null;
  if (text === null || !/['"\\]/.test(text)) return null;
  const words = tokenize(text).tokens.filter((t) => t.kind === 'word').map((t) => t.text);
  const joined = words.join(' ');
  return rule.type === 'prefix' ? { type: 'prefix', prefix: joined } : { type: 'exact', command: joined };
}

function resolveSettingsPath(env) {
  if (env.DHX_DENY_SETTINGS) return env.DHX_DENY_SETTINGS;
  const dir = env.CLAUDE_CONFIG_DIR || path.join(env.HOME || os.homedir(), '.claude');
  return path.join(dir, 'settings.json');
}

// The worktree holding `dir`: { top, common, root } or null. `common` is the shared git dir
// (worktrees of one repo share it); `root` is CC's canonical root — the main worktree for a
// linked worktree (a gitdir carrying `commondir`), else `top` itself (a plain repo, a
// submodule, --separate-git-dir). Never throws: an unreadable .git means no repo, as in CC.
function gitTop(dir) {
  try {
    for (let d = path.resolve(dir); ; d = path.dirname(d)) {
      const g = path.join(d, '.git');
      const st = fs.statSync(g, { throwIfNoEntry: false });
      if (st && st.isDirectory()) return { top: d, common: realOrSame(g), root: d };
      if (st && st.isFile()) {
        if (st.size > 4096) return null;
        const m = /^gitdir:[ \t]*(.+?)[ \t\r]*$/m.exec(fs.readFileSync(g, 'utf8'));
        if (!m) return null;
        const gd = path.resolve(d, m[1]);
        let cd = null;
        try { cd = fs.readFileSync(path.join(gd, 'commondir'), 'utf8').trim(); } catch { /* not a linked worktree */ }
        if (!cd) return { top: d, common: realOrSame(gd), root: d };
        const common = realOrSame(path.resolve(gd, cd));
        return { top: d, common, root: path.basename(common) === '.git' ? path.dirname(common) : common };
      }
      if (d === path.dirname(d)) return null;
    }
  } catch { return null; }
}

// Every settings file to read, in order: [{ file, optional, error? }] (see header, SETTINGS
// SOURCES). `error` marks a source that exists but could not be listed.
function resolveSettingsSources(env, cwd) {
  const out = [{ file: resolveSettingsPath(env), optional: false }];
  const managed = env.DHX_DENY_MANAGED_DIR || '/etc/claude-code';
  out.push({ file: path.join(managed, 'managed-settings.json'), optional: true });
  const dropDir = path.join(managed, 'managed-settings.d');
  let dropins = [];
  try { dropins = fs.readdirSync(dropDir).filter((n) => n.endsWith('.json')).sort(); } catch (err) {
    // Absent = none. An entry that EXISTS but cannot be listed (unreadable, a regular file, a
    // dangling directory link) is unreadable, as for a settings file (2026-10-07 close review).
    let present = true;
    if (err.code === 'ENOENT' || err.code === 'ENOTDIR') {
      try { present = !!fs.lstatSync(dropDir, { throwIfNoEntry: false }); } catch { present = false; }
    }
    if (present) out.push({ file: dropDir, optional: false, error: err });
  }
  for (const n of dropins) out.push({ file: path.join(dropDir, n), optional: true });
  const anchors = [];
  const home = path.resolve(env.HOME || os.homedir());
  if (env.CLAUDE_PROJECT_DIR) {
    const p = path.resolve(env.CLAUDE_PROJECT_DIR);
    const pg = gitTop(p);
    anchors.push({ dir: p, git: pg });
    if (cwd && pg) {
      const cg = gitTop(cwd);
      if (cg && cg.common === pg.common && cg.top !== pg.top) anchors.push({ dir: cg.top, git: cg });
    }
  }
  for (const a of anchors) {
    out.push({ file: path.join(a.dir, '.claude', 'settings.json'), optional: true });
    out.push({ file: path.join(a.dir, '.claude', 'settings.local.json'), optional: true });
    if (a.git && a.git.root !== home) out.push({ file: path.join(a.git.root, '.claude', 'settings.local.json'), optional: true });
  }
  const seen = new Set();
  return out.filter((s) => { const k = path.resolve(s.file); if (seen.has(k)) return false; seen.add(k); return true; });
}

// [{ raw, rule }] for every Bash deny rule. Throws when the file cannot be read or parsed, or
// holds a non-array permissions.deny; an `optional` file that does not exist yields [].
function loadBashDenyRules(file, optional = false) {
  if (optional) {
    // lstat, not stat: a symlink whose target is gone is a file that cannot be read (fails
    // closed below), never an absent one (2026-10-07 close review).
    let st;
    try { st = fs.lstatSync(file, { throwIfNoEntry: false }); } catch (err) { if (err.code === 'ENOTDIR') return []; throw err; }
    if (!st) return [];
  }
  const text = fs.readFileSync(file, 'utf8');
  const settings = JSON.parse(text);
  const perms = settings && typeof settings === 'object' ? settings.permissions : undefined;
  if (perms && perms.deny !== undefined && !Array.isArray(perms.deny)) throw new Error('permissions.deny is not an array');
  const deny = perms && Array.isArray(perms.deny) ? perms.deny : [];
  const out = [];
  for (const raw of deny) {
    if (typeof raw !== 'string') continue;
    if (raw === 'Bash' || raw === 'Bash()') { out.push({ raw, rule: { type: 'all' } }); continue; }
    const m = /^Bash\((.*)\)$/s.exec(raw);
    if (!m) continue;
    const rule = parseRule(m[1]);
    out.push({ raw, rule });
  }
  return out;
}

// The literal start of a rule's first word ('' when it may start with anything): a cheap test before a
// wrapper's whole command is joined and matched.
function ruleLead(rule) {
  const text = rule.type === 'prefix' ? rule.prefix : rule.type === 'exact' ? rule.command : rule.pattern;
  return typeof text !== 'string' ? '' : /^[^\s*'"\\]*(?=[\s*]|$)/.exec(text.trim())?.[0] || '';
}

// The literal text a rule's command must start with: before the first unescaped `*` of a
// wildcard, the prefix plus a space for `X:*`; null for exact rules (literal comparison only).
function literalHead(rule) {
  if (rule.type === 'prefix') return `${ws(rule.prefix)} `;
  if (rule.type !== 'wildcard') return null;
  const p = rule.pattern.trim();
  let i = 0;
  for (; i < p.length; i++) {
    if (p[i] === '\\' && i + 1 < p.length) { i++; continue; }
    if (p[i] === '*') break;
  }
  return ws(p.slice(0, i).replace(/\\(.)/g, '$1'));
}

// True when the rule could match a command whose words from `prefix` on are unknown.
function couldMatch(rule, prefix) {
  if (rule.type === 'all') return true;
  const head = literalHead(rule);
  if (head === null) return false;
  const p = ws(prefix);
  return p.startsWith(head) || head.startsWith(`${p} `) || head === p;
}

function realOrSame(file) {
  try { return fs.realpathSync(file); } catch { return file; }
}

const DD_SAFE_RE = /^\/(?:dev\/(?:null|zero|full|random|urandom|tty|stdout|stderr|fd\/[012])|proc\/(?:self|thread-self|\d+)\/fd\/[012])$/;
const DD_INHERITED_FD_RE = /^\/(?:dev|proc\/(?:self|thread-self))\/fd\/\d+$/;
const DD_DISK_NAME_RE = /^\/dev\/(?:sd|hd|vd|xvd|nvme|mmcblk|loop|dm-|md|sg|mapper\/|disk\/)/;

const DOTDOT_RE = /(?:^|\/)\.\.(?:\/|$)/;
// A path's DIRECTORY as the kernel resolves it, its last component kept as spelled — the safe list
// judges a target's spelling and stat follows a final link, exactly as for a path without `..`.
function physicalPath(raw) {
  const base = path.basename(raw);
  // .native: the kernel's realpath — node's JS realpathSync collapses `..` lexically first.
  if (base === '..' || base === '.') return fs.realpathSync.native(raw);
  let dir;
  try { dir = fs.realpathSync.native(path.dirname(raw)); } catch (err) { if (err.code === 'ENOENT') return path.resolve(raw); throw err; }
  return path.join(dir, base);
}
// A path that runs THROUGH a per-process entry (`/dev/stdout/../x`, `/dev/fd/0/x`,
// `/proc/self/cwd/x`) names the shell's descriptors or cwd; resolving it here would read the HOOK's
// (2026-10-07 fresh review of 553df596: the verdict depended on where the hook's stdout pointed).
// Physical mode turned on anywhere in the string — `set -P`, `set -e -P`, `set -o physical`,
// `set -eo physical`, `bash -P` / `sh -o physical`. A hint only: it adds candidates, never removes one.
const PHYSICAL_HINT_RE = /(?:^|[\s;&|(])set\b[^;&|\n]*?(?:\s-[A-Za-z]*P|\bphysical\b)|(?:^|[\s;&|(\/])(?:ba|z|da|k)?sh\b[^;&|\n]*?\s(?:-[A-Za-z]*P\b|-o\s+physical\b)/;
const PER_PROCESS_RE = /^\/(?:dev\/(?:fd\/\d+|std(?:in|out|err))|proc\/(?:self|thread-self|\d+)\/(?:fd\/\d+|cwd|root))\/./;
const throughPerProcess = (raw) => PER_PROCESS_RE.test(raw.replace(/\/\.(?=\/|$)/g, '').replace(/\/+/g, '/'));
// Where `cd` may land, as candidates (null = unknown): `cd -P` physically, `cd -L` logically, and a
// bare `cd` logically — plus physically when the string turns physical mode on anywhere (`set -P`,
// `set -o physical`, `bash -P`): which scope and order that applies in is not modelled, so both stay
// candidates (2026-10-07 fresh review: `(set -P); cd x/..` and `set -P; set +P` lost the logical one).
// The two only differ when the target holds `..`.
// A target the hook cannot resolve physically — it does not exist yet, or exists only once the
// string links it (`ln -s /dev/shm d; cd -P d/..`) — stays as spelled, never null: a target under
// it is then resolved component by component when it is judged (fresh review: null read as
// runtime and allowed). A directory kept as spelled is joined as spelled, never lexically.
// `rp` (optional, one per commandCwds call): the bound on physical resolutions. Every resolution is a filesystem call,
// as before the change (no cache: one would judge a string faster than the pre-change library, which a hook past its
// 5 s timeout blocks). Once a run-time head's readings are in, commandCwds arms the bound (each call costs about 1.7 ms
// per path component on a Windows drive, and readings multiply them): past `rp.components` path components, summed
// over every call, `rp.over` is set and the caller caps the scope (refuses). A target kept as spelled instead is not the same: a later logical `..` through a link in it lands
// elsewhere than bash's (`cd -P /usr/..; cd dev/fd; cd ..`).
function cdTargets(d, exp, mode, physicalHint, rp = null) {
  const raw = path.isAbsolute(exp) ? exp : `${d}/${exp}`;
  if (throughPerProcess(raw)) return [null];
  const logical = path.isAbsolute(exp) || !DOTDOT_RE.test(d) ? path.resolve(d, exp) : raw;
  if (!DOTDOT_RE.test(exp) || mode === 'L' || (mode !== 'P' && !physicalHint)) return [logical];
  let physical;
  if (rp && rp.limit !== Infinity && (rp.components -= raw.split('/').filter(Boolean).length) < 0) {
    rp.over = true;
    physical = raw;
  } else {
    try { physical = fs.realpathSync.native(raw); } catch { physical = raw; }
  }
  return mode === 'P' ? [physical] : [logical, physical];
}

// Character devices a non-dd command may write, judged on the stat'd device number, never the
// spelling (a link named /dev/ttyUSB9 can point at /dev/sda): Unix98 pseudo-terminal slaves
// (/dev/pts/N, major 136-143), and the dd-safe devices reached by another name — 1:3 null,
// 1:5 zero, 1:7 full, 1:8 random, 1:9 urandom, 5:0 tty (a history file or masked unit linked
// to /dev/null).
const devMajor = (st) => Math.floor(st.rdev / 256) & 0xfff;
const devMinor = (st) => (st.rdev & 0xff) | ((Math.floor(st.rdev / 4096) & 0xfff00));
const isWritableNum = (ma, mi) => (ma >= 136 && ma <= 143) || (ma === 1 && [3, 5, 7, 8, 9].includes(mi)) || (ma === 5 && mi === 0);
const isWritableChar = (st) => isWritableNum(devMajor(st), devMinor(st));
// A verdict is a String carrying `.kind`: 'runtime' (known only at runtime), 'inherited' (a
// descriptor the shell inherits), 'device' (it IS a device or a device node), 'unchecked' (the hook
// cannot check it). Callers filter on the kind, never on the prose: the prose quotes paths (fresh
// review: a link target named /tmp/runtime read as a runtime verdict and was allowed).
const verdict = (kind, text) => Object.assign(new String(text), { kind });
// A device node this string creates (`mknod x c 1 3`): type and numbers, '?' where not literal.
const nodeMark = (t, ma, mi) => `\u0000node:${t}:${ma}:${mi}`;
const UNKNOWN_NODE = nodeMark('?', '?', '?');
const isNode = (to) => to.startsWith('\u0000node:');
function nodeVerdict(mark, opts) {
  const [, t, ma, mi] = mark.split(':');
  if ((t === 'c' || t === 'u') && opts.pty && ma !== '?' && mi !== '?' && isWritableNum(Number(ma), Number(mi))) return null;
  const what = t === 'b' ? 'a block device node' : t === 'c' || t === 'u' ? 'a character device node' : 'a device node';
  return verdict('device', `is ${what} this command creates first`);
}
const devNum = (x) => (x === undefined ? '?' : /^0x[0-9a-f]+$/i.test(x) ? String(parseInt(x, 16))
  : /^0[0-7]*$/.test(x) ? String(parseInt(x, 8) || 0) : /^\d+$/.test(x) ? String(Number(x)) : '?');
const ALIAS_HOPS = 4096;   // a backstop: real strings never reach it; running out refuses
// A path the string MOVES, COPIES or HARD-LINKS into place (mv, cp -a / -l, link, ln without -s,
// rsync -a): its content came from the source once, at one point in time, so one resolution walk
// applies each such path at most once — a walk that met it again would need the copy to run
// before itself. Without that, a round trip (`mv T/a D/ && mv D/a T/`: D came from T/a, T from
// D/a) grows the path a component per lap, which no visited set catches, and the backstop was
// reached only after cubic work: the 2026-10-08 hang, minutes per call. A symlink the string
// makes is followed as the kernel follows it, again and again; past the kernel's 40 links on one
// walk the backstop refuses (the kernel's ELOOP would fail the open, but a refusal is the safe
// reading of a model that does not order commands).
const COPY_MARK = '\u0000copy:';
const LINK_FOLLOWS = 40;
// The resolver's work for ONE evaluation, in path components walked, shared by every call (link
// keys, globs, targets): each walk is bounded by ALIAS_HOPS, but a string with many links and
// copies makes many walks, and the hook has 5 s. Past it every judgement through the string's own
// links refuses ('budget'). Spending all 2^20 took at most ~0.35 s on every pathological shape tried
// (2026-10-08: 1,000 `mv` round trips, a 60-move ring, 50 growing symlink pairs).
const ALIAS_STEPS = 1 << 20;
let aliasSteps = 0;
// One evaluation resolves the same path against the same link map many times (every entry a glob
// copy lands in one directory re-resolves that directory: N^2 for `cp -r dir/* dest/`, a corpus
// call), so each answer is kept for the evaluation, like linkCache.
let resolveCache = new WeakMap();
const NO_LINKS = new Map();
// Never readlink'd: they name the HOOK's descriptors here, and are judged by spelling.
// What a path links to (null: not a link, absent or unreadable), cached for ONE evaluation: the
// resolver walks the same prefixes for every key and target (1,070 lstat calls on 29 paths for one
// corpus `mv`, 600 ms), and the filesystem is read once per call, as everywhere else here.
let linkCache = new Map();
function linkOf(p) {
  if (linkCache.has(p)) return linkCache.get(p);
  let t = null;
  try { if (fs.lstatSync(p).isSymbolicLink()) t = fs.readlinkSync(p); } catch { /* absent or unreadable: as spelled */ }
  linkCache.set(p, t);
  return t;
}
const NO_FOLLOW_RE = /^\/(?:dev\/(?:fd|std(?:in|out|err))|proc\/(?:self|thread-self))(?:\/|$)/;
// A path resolved the way the kernel resolves it, with the links and nodes THIS STRING makes laid
// over the real filesystem: component by component, a real symlink is followed where it stands
// (so `..` after it is physical), and a string-made link or copy at that exact path forks the walk
// to every path it is given — in addition to the real path, never instead. One resolver serves the
// link names, the link sources, `cd` and every target, so no two of them can disagree (fresh review
// after round 3: names keyed by spelling missed `lnk/x`, `j/../sda`, `nl/../sda`, `cd dl; ../sda`).
// `all`: also return the paths reached through real links alone (to key a link at its real place).
// Returns { paths (absolute, physical), nodes (marks reached as the last component), over }.
// `linksOnly`: follow the string's symlinks but not its copies — where a path the string CREATES
// physically lands (a file made in a copied directory lands in the copy, never in its source).
function vresolve(raw, created, all = false, linksOnly = false) {
  const memo = resolveCache.get(created || NO_LINKS) || new Map();
  resolveCache.set(created || NO_LINKS, memo);
  const mkey = `${all ? 1 : 0}${linksOnly ? 1 : 0}${raw}`;
  if (!memo.has(mkey)) memo.set(mkey, walk(raw, created, all, linksOnly));
  return memo.get(mkey);
}
function walk(raw, created, all, linksOnly) {
  const paths = [];
  const nodes = [];
  if (aliasSteps > ALIAS_STEPS) return { paths, nodes, over: 'budget' };
  const split = (x) => x.split('/').filter((c) => c !== '' && c !== '.');
  // `used`: the moved / copied-onto paths this walk has applied (each once, see COPY_MARK);
  // `links`: the string's own symlinks it has followed. `over` names the bound that ran out:
  // 'hops' (this walk), 'links' (LINK_FOLLOWS on one branch) or 'budget' (ALIAS_STEPS, shared).
  const work = [{ dir: '/', rest: split(raw), via: false, real: 0, links: 0, used: [] }];
  const seen = new Set();
  let hops = 0;
  while (work.length) {
    const st = work.pop();
    const key = `${st.dir}\u0000${st.rest.join('/')}\u0000${st.via}\u0000${st.used.join('\u0000')}`;
    if (seen.has(key)) continue;   // a cycle of string-made links: nothing new down this branch
    seen.add(key);
    if (++hops > ALIAS_HOPS) return { paths, nodes, over: 'hops' };
    aliasSteps += 1 + st.rest.length + st.used.length;   // the visited key is built from both
    if (aliasSteps > ALIAS_STEPS) return { paths, nodes, over: 'budget' };
    let dir = st.dir;
    let done = true;
    for (let i = 0; i < st.rest.length; i++) {
      const c = st.rest[i];
      if (c === '..') { dir = path.dirname(dir); continue; }
      const cand = dir === '/' ? `/${c}` : `${dir}/${c}`;
      // Built only where a branch needs it: copying the tail at every component made each step
      // quadratic in the path's length (the 2026-10-08 hang's other half).
      const tail = () => st.rest.slice(i + 1);
      const made = created && created.get(cand);
      if (made) {
        aliasSteps += made.size;   // every mark is looked at, applied or not
        const once = st.used.includes(cand);
        for (const mark of made) {
          if (isNode(mark)) { if (i === st.rest.length - 1) nodes.push(mark); continue; }
          const copy = mark.startsWith(COPY_MARK);
          const to = copy ? mark.slice(COPY_MARK.length) : mark;
          // A link to itself or into its own subtree resolves nowhere (the kernel's ELOOP).
          if (to === cand || to.startsWith(`${cand}/`)) continue;
          if (copy && (once || linksOnly)) continue;
          if (!copy && st.links >= LINK_FOLLOWS) return { paths, nodes, over: 'links' };
          const rest = [...split(to), ...tail()];
          aliasSteps += rest.length + st.used.length;   // a fork is paid for when it is made, not only when walked
          if (aliasSteps > ALIAS_STEPS) return { paths, nodes, over: 'budget' };
          work.push({ dir: '/', rest, via: true, real: st.real,
            links: st.links + (copy ? 0 : 1), used: copy ? [...st.used, cand].sort() : st.used });
        }
      }
      if (NO_FOLLOW_RE.test(cand)) { dir = [cand, ...tail()].join('/'); break; }
      const target = linkOf(cand);
      if (target !== null) {
        // Past the kernel's 40 links the open fails ELOOP; the path's own stat reports that.
        if (st.real < 40) work.push({ dir: target.startsWith('/') ? '/' : dir, rest: [...split(target), ...tail()], via: st.via, real: st.real + 1, links: st.links, used: st.used });
        done = false;
        break;
      }
      dir = cand;
    }
    if (done && (st.via || all)) paths.push(dir);
  }
  return { paths: [...new Set(paths)], nodes: [...new Set(nodes)], over: false };
}

// Why a dd output target is refused (see header), or null when it may be written. `opts`:
// `pty` allows a pseudo-terminal (non-dd commands); `created` is the set of paths this string
// makes into device aliases before they exist (`ln -s /dev/sda x`); `foreign` means the target is
// in another WSL distro, whose files this host cannot stat — a /dev path is judged by name only.
const OVER_WHY = {
  hops: `is reached through more than ${ALIAS_HOPS} links this command makes, more than the hook follows`,
  links: `is reached through more than ${LINK_FOLLOWS} links this command makes in a row (the kernel's own limit), more than the hook follows`,
  budget: 'runs through more links and copies this command makes than the hook resolves in one check',
  get expand() { return `is judged against links this command makes whose names expand to more than ${EXPAND_LIMIT} paths, more than the hook checks`; },
};
const overVerdict = (over) => verdict('unchecked', OVER_WHY[over] || OVER_WHY.hops);
// TARGET WORK: the device checks judge each write target in every directory of its command's scope, which a head's
// readings may have filled with long paths (39 directories of up to 4 KB, then 1,500 `tee x x …`: 55 ms at the
// pre-change library, 5 s after). Once a head is read, evaluate arms this meter: each verdict costs a constant (about
// 0.7 us, measured) plus the characters it resolves (about 1.6 ns each); past TARGET_WORK the verdict throws, and
// evaluate refuses the command. A string with no head read is not metered.
const TARGET_WORK = 150e6;
let targetMeter = null;
function meterTargets(units) {
  if (!targetMeter) return;
  targetMeter.n += units;
  // Past the budget the checks stop (evaluate's catch refuses); `over` stays set should a caller swallow the throw.
  if (targetMeter.over || targetMeter.n > TARGET_WORK) {
    targetMeter.over = true;
    throw Object.assign(new Error('target work past the budget'), { targetBudget: true });
  }
}
function ddTargetVerdict(v, unknown, cwd, home, opts = {}) {
  if (targetMeter) {
    const s = String(v);
    meterTargets(512 + s.length + (s.startsWith('/') || cwd == null ? 0 : String(cwd).length));
  }
  // Empty = a top-level `$( )` the extractor resolved to nothing (a literal `of=` only fails).
  // A brace list (`/dev/{null,sda}`) is several words to bash, and dd writes the LAST `of=`.
  // `{}` is filled in by find -exec / xargs -I / parallel.
  const RUNTIME = verdict('runtime', 'is known only at runtime');
  if (unknown || /[$`]/.test(v) || v === '' || /\{[^}]*,[^}]*\}/.test(v) || v.includes('{}')) return RUNTIME;
  // `~`, `~/x` = HOME; `~+` = the directory; `~-` = OLDPWD (runtime); `~user` = that user's home,
  // and a user who does not exist leaves the word as it is, a relative name (bash does).
  let exp = v;
  const tm = /^~([^/]*)(?=\/|$)/.exec(v);
  if (tm) {
    if (tm[1] === '-' || (tm[1] === '+' && cwd === null)) return RUNTIME;
    const h = tm[1] === '' ? home : tm[1] === '+' ? cwd || process.cwd() : userHome(tm[1]);
    if (h) exp = h + v.slice(tm[0].length);
  }
  // `cwd` null = the shell cd'd somewhere known only at runtime.
  if (cwd === null && !path.isAbsolute(exp)) return verdict('runtime', 'is relative to a directory known only at runtime');
  const raw = path.isAbsolute(exp) ? exp : `${cwd || process.cwd()}/${exp}`;
  if (throughPerProcess(raw)) return verdict('unchecked', 'runs through a per-process path (/dev/fd, /dev/stdout, /proc/self) the hook cannot see');
  // A link map built past a bound is incomplete: nothing judged through it is known. Nor is anything
  // once the shared budget is spent (a glob that ran out mid-map may have dropped a name).
  if (opts.created && opts.created.over && !opts.resolved) return overVerdict(opts.created.over);
  if (aliasSteps > ALIAS_STEPS && !opts.resolved) return overVerdict('budget');
  if (opts.created && opts.created.size && !opts.resolved) {
    // A path the string links ADDS refusals: the path itself is still judged below (`cp -at /dev
    // sda` lands on /dev/sda, whatever it copies there).
    const r = vresolve(raw, opts.created);
    if (r.over) return overVerdict(r.over);
    for (const n of r.nodes) {
      const why = nodeVerdict(n, opts);
      if (why) return why;
    }
    for (const p of r.paths) {
      const why = ddTargetVerdict(p, false, '/', home, { ...opts, resolved: true });
      if (why) return verdict(why.kind, `is a link this command makes, reaching \`${clip(p, 30)}\`, which ${why}`);
    }
  }
  if (opts.foreign) {
    const lex = path.resolve(raw);
    if (DD_SAFE_RE.test(lex) || !/^\/dev\//.test(lex) || (opts.pty && /^\/dev\/pts\/\d+$/.test(lex))) return null;
    return verdict('device', 'is a device path in another WSL distro, which the hook cannot check');
  }
  let abs = path.resolve(raw);
  if (DOTDOT_RE.test(raw)) {   // raw, not exp: a directory kept as spelled can hold `..` too
    // The kernel follows a symlink BEFORE applying the `..` after it; path.resolve does not
    // (`of=jump/../disk`, jump → elsewhere/sub: 2026-10-07 close review, round 4).
    try { abs = physicalPath(raw); } catch (err) {
      if (err.code === 'ENOTDIR') return null;
      return verdict('unchecked', `cannot be checked (${err.code || err.message})`);
    }
  }
  if (DD_SAFE_RE.test(abs)) return null;
  if (DD_INHERITED_FD_RE.test(abs)) return verdict('inherited', 'is an inherited file descriptor the hook cannot see');
  let st;
  try { st = fs.statSync(abs, { throwIfNoEntry: false }); } catch (err) {
    if (err.code === 'ENOTDIR') return null;
    return verdict('unchecked', `cannot be checked (${err.code || err.message})`);
  }
  if (st && st.isCharacterDevice() && opts.pty && isWritableChar(st)) return null;
  if (st && (st.isBlockDevice() || st.isCharacterDevice())) return verdict('device', `is a ${st.isBlockDevice() ? 'block' : 'character'} device`);
  if (!st && DD_DISK_NAME_RE.test(abs)) return verdict('device', 'names a disk device');
  return null;
}

// Launchers that run their argument as a command but are not stripped by the extractor.
const DD_LAUNCHERS = new Set(['busybox', 'toybox', 'chroot', 'parallel', 'unbuffer', 'systemd-run', 'stdbuf', 'ionice', 'taskset', 'coreutils']);
// The dd family: dd and the forensic / SCSI clones that take its operand syntax.
const DD_FAMILY = new Set(['dd', 'sg_dd', 'dcfldd', 'dc3dd']);
// Operands a dd-family command WRITES: of= (dd, all), of2= (sg_dd), hof= / hofs= / ofs= / fhod=
// (dc3dd, hashed / split outputs), wipe= / hwipe= (dc3dd wipes that device), and every *log=
// (dc3dd log= hlog= mlog=, dcfldd errlog= md5log=).
const DD_OUT_KEY_RE = /^(?:of|of2|hof|hofs|ofs|fhod|h?wipe|\w*log)=/;
// dd operands that never name the output: a runtime value in one of these cannot redirect it.
const DD_INPUT_KEY_RE = /^(?:if|bs|ibs|obs|cbs|skip|iseek|seek|oseek|count|conv|iflag|oflag|status)=/;
const isRuntime = (w) => /[$`]/.test(w) || w === '';

// Where a dd command's operands start: the word after `dd` (direct or behind a launcher),
// -1 when this is not a dd, 1 for a runtime-built head carrying an `of=` (it is dd-shaped), and 0
// for a runtime-built head without one (it may be dd: only its device redirections count).
function ddStart(words) {
  if (!words.length) return -1;
  if (DD_FAMILY.has(path.basename(words[0]))) return 1;
  if (isRuntime(words[0])) return words.some((w) => DD_OUT_KEY_RE.test(w)) ? 1 : 0;
  if (!DD_LAUNCHERS.has(path.basename(words[0]))) return -1;
  for (let i = 1; i < words.length; i++) {
    if (words[i] === '--coreutils-prog=dd' || DD_FAMILY.has(path.basename(words[i]))) return i + 1;
  }
  return -1;
}

// The first device-writing target of a dd command — an `of=` operand, a runtime word that could
// be one, then an output redirection: { target, why } or null (see header).
function ddDeviceWrite(c, cwds, home, vo = {}) {
  const start = ddStart(c.words);
  if (start < 0) return null;
  if (start > 0 && (c.via.some((v) => /^xargs\b/.test(v)) || (start > 1 && path.basename(c.words[0]) === 'parallel'))) {
    return { target: '(input)', why: 'is an operand list xargs / parallel completes at runtime (it could carry of=)' };
  }
  if (start === 0) {
    // A runtime head with no of=: refuse only an output redirection that IS a device.
    for (const v of c.out || []) {
      for (const d of cwds) {
        const why = ddTargetVerdict(v, false, d, home, vo);
        if (why && why.kind !== 'runtime') return { target: `> ${v}`, why };
      }
    }
    return null;
  }
  for (let i = start; i < c.words.length; i++) {
    const w = c.words[i];
    if (DD_OUT_KEY_RE.test(w)) {
      const key = w.slice(0, w.indexOf('=') + 1);
      const v = w.slice(key.length);
      for (const d of cwds) {
        const why = ddTargetVerdict(v, c.unresolvedAt !== undefined && i >= c.unresolvedAt, d, home, vo);
        if (why) return { target: `${key}${v || '$(…)'}`, why };
      }
    } else if ((isRuntime(w) || (c.unresolvedAt !== undefined && i >= c.unresolvedAt)) && !DD_INPUT_KEY_RE.test(w)) {
      return { target: w || '$(…)', why: 'is an operand known only at runtime (it could be of=)' };
    }
  }
  for (const v of c.out || []) {
    for (const d of cwds) {
      const why = ddTargetVerdict(v, false, d, home, vo);
      if (why) return { target: `> ${v || '$(…)'}`, why };
    }
  }
  for (const op of c.dups || []) {
    const m = /&(\d+)-?$/.exec(op);
    if (m && Number(m[1]) > 2) return { target: op, why: 'duplicates an inherited file descriptor the hook cannot see' };
  }
  return null;
}

// Every output redirection of a string holding a dd (see header). `strict` false = only a runtime
// head may be dd: refuse only an actual device, as ddDeviceWrite does for it.
// A shell reading code it is handed at runtime: `source` / `.` of a process substitution or an
// fd / stdin path, or an interpreter whose stdin is a process substitution or a here-string.
const RUNTIME_CODE_RE = /(?:^|[\s;&|(])(?:source|\.)\s+(?:<\(|\/dev\/(?:stdin|fd\/)|\/proc\/[^/\s]+\/fd\/)|(?:^|[\s;&|(\/])(?:ba|z|da|k)?sh\b[^;&|\n]*(?:<\s*<\(|<<<)/;
const CONSTRUCT_HEADS = new Set(['', '}', ')', 'done', 'fi', 'esac', 'exec']);
function definedFunctions(command) {
  const out = new Set();
  const re = /(?:^|[\s;&|({])(?:function\s+([A-Za-z_][\w.-]*)|([A-Za-z_][\w.-]*)\s*\(\s*\))/g;
  for (let m; (m = re.exec(command));) out.add(m[1] || m[2]);
  return out;
}
function ddInheritedWrite(redirects, cwds, home, strict, fns, vo = {}) {
  const onConstruct = (r) => CONSTRUCT_HEADS.has(r.head || '') || fns.has(r.head);
  for (const r of redirects) {
    if (r.dup !== undefined) {
      const m = /&(\d+)-?$/.exec(r.dup);
      if (strict && onConstruct(r) && m && Number(m[1]) > 2) return { target: r.dup, why: 'duplicates an inherited file descriptor the hook cannot see' };
      continue;
    }
    for (const d of cwds) {
      const why = ddTargetVerdict(r.target, false, d, home, { ...vo, foreign: vo.foreignOf && vo.foreignOf(r.via || []) });
      if (why && (why.kind !== 'runtime' || (strict && onConstruct(r)))) return { target: `> ${r.target || '$(…)'}`, why };
    }
  }
  return null;
}

// ── DEVICE WRITES BY OTHER COMMANDS (see header) ──
// Disk tools write a device by design: every operand is judged, read flags included, and a word
// known only at runtime refuses (its operands only ever name a device).
const DISK_TOOLS = new Set(['wipefs', 'blkdiscard', 'sgdisk', 'sfdisk', 'gdisk', 'parted', 'fdisk', 'cfdisk', 'mkswap',
  'mkfs', 'mke2fs', 'mkdosfs', 'mkntfs', 'cryptsetup', 'badblocks']);
const isDiskTool = (h) => DISK_TOOLS.has(h) || /^mkfs\.[\w.-]+$/.test(h);
// Each writer's argv grammar: short options taking a value, long options taking a value, every
// long option (GNU accepts a unique prefix: `cp --target=/dev`), and its target-directory option.
const CP_LONG = ['archive', 'attributes-only', 'backup', 'copy-contents', 'debug', 'dereference', 'force', 'interactive',
  'keep-directory-symlink', 'link', 'no-clobber', 'no-dereference', 'no-preserve', 'no-target-directory', 'one-file-system',
  'parents', 'preserve', 'recursive', 'reflink', 'remove-destination', 'sparse', 'strip-trailing-slashes', 'suffix',
  'symbolic-link', 'target-directory', 'update', 'verbose', 'context', 'help', 'version'];
const LN_LONG = ['backup', 'directory', 'force', 'interactive', 'logical', 'no-dereference', 'no-target-directory', 'physical',
  'relative', 'suffix', 'symbolic', 'target-directory', 'verbose', 'help', 'version'];
const MV_LONG = ['backup', 'debug', 'exchange', 'force', 'interactive', 'no-clobber', 'no-copy', 'no-target-directory',
  'strip-trailing-slashes', 'suffix', 'target-directory', 'update', 'verbose', 'context', 'help', 'version'];
const GRAMMAR = {
  tee: { short: '', long: [], all: ['append', 'ignore-interrupts', 'output-error', 'help', 'version'] },
  sponge: { short: '', long: [], all: [] },
  shred: { short: 'ns', long: ['iterations', 'size', 'random-source'], all: ['exact', 'force', 'iterations', 'random-source', 'remove', 'size', 'verbose', 'zero', 'help', 'version'] },
  cp: { short: 'tS', long: ['target-directory', 'suffix'], all: CP_LONG, tdir: true },
  ln: { short: 'tS', long: ['target-directory', 'suffix'], all: LN_LONG, tdir: true },
  link: { short: '', long: [], all: [] },
  mv: { short: 'tS', long: ['target-directory', 'suffix'], all: MV_LONG, tdir: true },
  mknod: { short: 'm', long: ['mode'], all: ['mode', 'context', 'help', 'version'] },
  rsync: { short: 'eBfTM@', long: ['rsh', 'block-size', 'filter', 'temp-dir', 'remote-option', 'rsync-path', 'exclude', 'include',
    'exclude-from', 'include-from', 'files-from', 'partial-dir', 'log-file', 'password-file', 'backup-dir', 'suffix', 'compare-dest',
    'copy-dest', 'link-dest', 'chmod', 'chown', 'usermap', 'groupmap', 'timeout', 'contimeout', 'port', 'sockopts', 'out-format',
    'log-file-format', 'bwlimit', 'max-size', 'min-size', 'max-delete', 'modify-window', 'iconv', 'info', 'debug', 'stop-after',
    'stop-at', 'checksum-choice', 'compress-choice', 'compress-level', 'skip-compress', 'outbuf'], all: null },
  ddrescue: { short: 'abceEiKmorsTxZ', long: [], all: null },
};
// getopt: split argv into options ([name, value]) and operands ([{ v, i }], i = index in argv + 1).
function getopt(args, g) {
  const ops = [];
  const opts = [];
  for (let i = 0, end = false; i < args.length; i++) {
    const a = args[i];
    if (!end && a === '--') { end = true; continue; }
    if (!end && a.startsWith('--') && a.length > 2) {
      const eq = a.indexOf('=');
      const raw = eq > 0 ? a.slice(2, eq) : a.slice(2);
      const cands = (g.all || g.long).filter((n) => n.startsWith(raw));
      const name = cands.includes(raw) ? raw : cands.length === 1 ? cands[0] : raw;
      let val = eq > 0 ? a.slice(eq + 1) : undefined;
      if (val === undefined && g.long.includes(name)) val = args[++i];
      opts.push([`--${name}`, val]);
      continue;
    }
    if (!end && a.startsWith('-') && a !== '-') {
      for (let k = 1; k < a.length; k++) {
        if (g.short.includes(a[k])) { opts.push([`-${a[k]}`, k < a.length - 1 ? a.slice(k + 1) : args[++i]]); break; }
        opts.push([`-${a[k]}`, undefined]);
      }
      continue;
    }
    ops.push({ v: a, i: i + 1 });
  }
  return { ops, opts };
}
const optVal = (opts, ...names) => { for (const [n, v] of opts) if (names.includes(n)) return v === undefined ? '' : v; return undefined; };
const hasOpt = (opts, ...names) => opts.some(([n]) => names.includes(n));
const joinBase = (dir, src) => `${dir.replace(/\/+$/, '')}/${path.basename(src)}`;
// Where a copy / move / link lands: [{ v, i, src, dir? }] — `-t DIR` (each source at DIR/name), else
// the last operand and, in case it is a directory, DIR/name of each source (a non-directory makes
// that path ENOTDIR, which the policy allows). `dir` marks a DIR/name landing: its name comes from
// the source AFTER bash expands it, so a caller pairs each expansion with its own DIR/name
// (post-close review: `ln -s -t D /dev/ptm?` lands at D/ptmx, never at D/ptm?).
function landings(ops, opts, g, aliasing = false) {
  const dir = g.tdir ? optVal(opts, '-t', '--target-directory') : undefined;
  if (dir !== undefined) return ops.map((o) => ({ v: joinBase(dir, o.v), i: o.i, src: o.v, dir })).concat([{ v: dir }]);
  if (ops.length < 2) return [];
  const dest = ops[ops.length - 1];
  if (hasOpt(opts, '-T', '--no-target-directory')) return ops.slice(0, -1).map((o) => ({ ...dest, src: o.v }));
  // Two or more sources: GNU cp / mv / ln / rsync require DEST to be a directory (else they write
  // nothing), so an ALIAS lands only at DIR/name. A write is still judged at DEST itself (`cp a b
  // /dev/sda` refuses: the device clause errs closed).
  const itself = (o) => (aliasing && ops.length > 2 ? [] : [{ ...dest, src: o.v }]);
  return ops.slice(0, -1).flatMap((o) => [...itself(o), { v: joinBase(dest.v, o.v), i: o.i, src: o.v, dir: dest.v }]);
}
const WRITER_HEADS = new Set(['tee', 'sponge', 'shred', 'cp', 'rsync', 'ddrescue']);
// toybox / `coreutils --coreutils-prog=X` / a launcher the extractor does not strip (chroot DIR,
// unbuffer, systemd-run, …) run a later word as the command: start at the first writer head.
function appletWords(words) {
  const b = path.basename(words[0] || '');
  const m = /^--coreutils-prog(?:-shebang)?=(.*)$/.exec(words[1] || '');
  if (b === 'coreutils' && m) return { words: [m[1], ...words.slice(2)], shift: 1 };
  if (b === 'toybox' || DD_LAUNCHERS.has(b)) {
    const k = words.findIndex((x, j) => j > 0 && (WRITER_HEADS.has(path.basename(x)) || isDiskTool(path.basename(x)) || GRAMMAR[path.basename(x)]));
    if (k > 0) return { words: words.slice(k), shift: k };
  }
  return { words, shift: 0 };
}
// What a command other than dd writes through its operands: [{ v, i, disk? }] (i = word index).
function writeTargets(words) {
  const { words: w, shift } = appletWords(words);
  const h = path.basename(w[0] || '');
  const at = (list) => list.map((o) => ({ v: o.v, i: o.i === undefined ? undefined : o.i + shift, disk: o.disk, src: o.src, dir: o.dir }));
  const args = w.slice(1);
  // Every word of a disk tool: a runtime word anywhere (`-L"$N"`, `-$F`) refuses it.
  if (isDiskTool(h)) {
    return at(args.flatMap((a, k) => (isRuntime(a) ? [{ v: a, i: k + 1, disk: true }]
      : a.startsWith('-') && !a.includes('=') ? [] : [{ v: a.startsWith('-') ? a.slice(a.indexOf('=') + 1) : a, i: k + 1, disk: true }])));
  }
  const g = GRAMMAR[h];
  if (!g || !WRITER_HEADS.has(h)) return [];
  const { ops, opts } = getopt(args, g);
  if (h === 'tee' || h === 'sponge' || h === 'shred') return at(ops);
  if (h === 'cp') return at(landings(ops, opts, g));
  if (h === 'ddrescue') return at(ops.slice(1));
  // rsync: only --write-devices writes INTO a device (it otherwise replaces the node).
  if (!hasOpt(opts, '--write-devices')) return [];
  // A remote DESTINATION is another host's file; a remote source still writes here.
  return ops.length && /^[^/]*:/.test(ops[ops.length - 1].v) ? [] : at(landings(ops, opts, g));
}
// Links and nodes this string creates before writing through them (`ln -s /dev/sda x; cp img x`,
// `ln -s /dev d; echo > d/sda`, `mknod x b 8 0`, `cp -a /dev/sda x`, `mv /dev/sda x`): a map from
// each created path, keyed where the kernel puts it, to every path it points at (a node mark for
// a device node). Order is not modelled — a link made anywhere in the string counts.
function deviceAliases(commands, cwds, home, prior) {
  let lost = false;
  const made = [];   // { full, to, copy }: `to` a path as spelled, a node mark, or { rel } (a relative
  // symlink); `copy` when the path is moved / copied / hard-linked there (see COPY_MARK)
  commands.forEach((c, k) => {
    const { words: w } = appletWords(c.words);
    const h = path.basename(w[0] || '');
    const ds = cwds[k].filter((d) => d !== null);
    const g = GRAMMAR[h];
    if (!g || (WRITER_HEADS.has(h) && h !== 'cp' && h !== 'rsync')) return;
    const { ops, opts } = getopt(w.slice(1), g);
    // A name past a bound (EXPAND_LIMIT, or the resolver's) is never dropped: the map is marked
    // incomplete and every judgement through it refuses.
    const names = (v, d) => expandTarget(v, d, home, prior).filter((n) => (n === TOO_MANY ? ((lost = lost || 'expand'), false) : !/[$`]/.test(n)))
      .map((n) => (path.isAbsolute(n) ? n : `${d}/${n}`));
    if (h === 'mknod') {
      // b / c / u make a device node (p a FIFO); a runtime type may be any of them.
      const t = ops[1] ? (isRuntime(ops[1].v) ? '?' : ops[1].v) : undefined;
      if (!/^[bcu?]$/.test(t || '')) return;
      const mark = nodeMark(t, devNum(ops[2] && ops[2].v), devNum(ops[3] && ops[3].v));
      for (const d of ds) { meterTargets(512 + d.length + String(ops[0].v).length); for (const full of names(ops[0].v, d)) made.push({ full, to: mark }); }
      return;
    }
    // cp -l / --link makes a hard link; rsync -a / -D / --devices copies a device node as a node.
    if (h === 'cp' && !hasOpt(opts, '-a', '-R', '-r', '-d', '-P', '-s', '-l', '--archive', '--recursive', '--no-dereference', '--symbolic-link', '--link')) return;
    if (h === 'rsync' && (!hasOpt(opts, '-a', '-D', '--archive', '--devices') || (ops.length && /^[^/]*:/.test(ops[ops.length - 1].v)))) return;
    const symbolic = (h === 'ln' && hasOpt(opts, '-s', '--symbolic')) || (h === 'cp' && hasOpt(opts, '-s', '--symbolic-link'));
    // `ln -r` resolves the source from the cwd (and stores it relative); plain -s from the link's dir.
    const fromLink = symbolic && !(h === 'ln' && hasOpt(opts, '-r', '--relative'));
    const lands = h === 'link' ? (ops.length === 2 ? [{ ...ops[1], src: ops[0].v }] : [])
      : h === 'ln' && ops.length === 1 && optVal(opts, '-t', '--target-directory') === undefined ? [{ v: path.basename(ops[0].v), src: ops[0].v, dir: '.' }]
        : landings(ops, opts, g, true);
    for (const l of lands) {
      if (l.src === undefined) continue;
      for (const d of ds) {
        meterTargets(512 + d.length + String(l.src).length + String(l.v || '').length);   // TARGET WORK
        if (/^[^/]*:/.test(l.src) && h === 'rsync') {
          // A remote source: its device nodes are copied as nodes, and the hook cannot stat them.
          if (/^[^/]*:\/dev\//.test(l.src)) for (const full of names(l.v, d)) made.push({ full, to: UNKNOWN_NODE });
          continue;
        }
        const xs = expandTarget(l.src, d, home, prior).filter((y) => !/[$`]/.test(y));
        // One source word that expands to two or more is two or more sources: as above, DEST is then a
        // directory, so it IS a source only as the word is spelled (a quoted glob is literal).
        const multi = xs.slice(1).filter((y) => y !== TOO_MANY).length > 1;
        for (const x of xs) {
          if (l.dir === undefined && multi && x !== xs[0]) continue;
          const to = x === TOO_MANY ? UNKNOWN_NODE : path.isAbsolute(x) ? x : fromLink ? { rel: x } : `${d}/${x}`;
          // A DIR/name landing takes its name from THIS expansion of the source; the spelled one is
          // kept too, paired with the spelled source (a quoted glob is literal on both sides). Never
          // the spelled landing with every expansion: `cp -r src/* D/` then mapped every D/* entry to
          // every source, a million entries for 1,000 files (2026-10-08).
          const at = l.dir === undefined || x === TOO_MANY ? [l.v]
            : x === xs[0] ? [...new Set([l.v, joinBase(l.dir, x)])] : [joinBase(l.dir, x)];
          for (const v of at) for (const full of names(v, d)) made.push({ full, to, copy: !symbolic && typeof to === 'string' && !isNode(to) });
        }
      }
    }
  });
  if (!made.length) return Object.assign(new Map(), lost ? { over: lost } : {});
  // Keyed at the link's parent as the kernel resolves it — through real links, then through the
  // string's own SYMLINKS — so a link made under a linked directory is found at its real path. Never
  // through its copies: a directory the string copies or moves is a real directory of its own, and
  // keying through one placed every `cp -r dir/* dest/` entry under every other source (N^2 keys,
  // 13.6 s for 80 entries: the 2026-10-08 hang's second shape).
  const build = (over) => {
    const out = new Map();
    made.forEach((m) => {
      const trimmed = m.full.replace(/\/+$/, '');
      const cut = trimmed.lastIndexOf('/');
      const base = trimmed.slice(cut + 1);
      if (!base || base === '.' || base === '..') return;
      const parent = trimmed.slice(0, cut) || '/';
      const r = vresolve(parent, over, true, true);
      if (r.over) out.over = r.over;
      for (const dir of new Set([path.resolve(parent), ...r.paths])) {
        const key = dir === '/' ? `/${base}` : `${dir}/${base}`;
        const to = typeof m.to === 'object' ? `${dir === '/' ? '' : dir}/${m.to.rel}` : m.to;
        if (!out.has(key)) out.set(key, new Set());
        out.get(key).add(m.copy ? COPY_MARK + to : to);
      }
    });
    if (over.over && !out.over) out.over = over.over;
    if (lost && !out.over) out.over = lost;
    return out;
  };
  return build(build(new Map()));
}
// A user's home directory from /etc/passwd (`~root`), or undefined: bash leaves `~nosuchuser` as is.
let passwdHomes;
function userHome(user) {
  if (!passwdHomes) {
    passwdHomes = new Map();
    try {
      for (const line of fs.readFileSync('/etc/passwd', 'utf8').split('\n')) {
        const f = line.split(':');
        if (f.length >= 6) passwdHomes.set(f[0], f[5]);
      }
    } catch { /* unreadable: ~user stays runtime-only */ }
  }
  return passwdHomes.get(user);
}
const EXPAND_LIMIT = 4096;
const TOO_MANY = '\u0000too-many';   // an expansion past EXPAND_LIMIT: refused, never truncated
// Bash brace expansion of one word: `{a,b}` lists and `{1..3}` / `{a..c}` sequences, nested, never
// a `${…}` parameter expansion. null past EXPAND_LIMIT.
const BRACE_LIST_RE = /^(.*?)(?<!\$)\{([^{}]*,[^{}]*)\}(.*)$/s;
const BRACE_SEQ_RE = /^(.*?)(?<!\$)\{(-?\d+|[A-Za-z])\.\.(-?\d+|[A-Za-z])(?:\.\.(-?\d+))?\}(.*)$/s;
// One sequence term, through the extractor's own reader and word generator (shell-commands.js
// braceSeq / braceSeqWords): exact BigInt arithmetic from the written text. An end or step past
// int64 leaves the group as written (null, as bash does); one past 32 bits, a letter range crossing
// `[\]^_``, or more than EXPAND_LIMIT words is unknown (undefined, the too-many marker). A float
// loop here once ran past 2^53, where `v += n` stops moving v, until V8's array limit (2026-11-30).
// INVARIANT: this file keeps no sequence arithmetic of its own; EXPAND_LIMIT equals the extractor's
// BRACE_MAX (tests/probes/probe-deny-rule-reeval.js pins 4,096 words built and 4,097 refused).
function braceSeq(a, b, step) {
  try {
    const q = shellBraceSeq(step === undefined ? `${a}..${b}` : `${a}..${b}..${step}`);
    return q ? shellBraceSeqWords(q, () => {}) : null;
  } catch (err) {
    if (err === SHELL_BRACE_BIG) return undefined;
    throw err;
  }
}
function braceWords(v) {
  let words = [v];
  for (;;) {   // each pass expands one brace group per word, so the word's length bounds the passes
    let tooMany = false;
    const next = words.flatMap((w) => {
      const q = BRACE_SEQ_RE.exec(w);
      if (q) {
        const seq = braceSeq(q[2], q[3], q[4]);
        if (seq === undefined) { tooMany = true; return []; }
        if (seq) return seq.map((x) => q[1] + x + q[5]);
      }
      const m = BRACE_LIST_RE.exec(w);
      return m ? m[2].split(',').map((x) => m[1] + x + m[3]) : [w];
    });
    if (tooMany || next.length > EXPAND_LIMIT) return null;
    if (next.length === words.length && next.every((w, i) => w === words[i])) break;
    words = next;
  }
  return words;
}
// A bash pattern as a regex that matches AT LEAST what bash matches: extglob forms always on
// (`@(…)` `?(…)` `*(…)` `+(…)`; `!(…)` as anything), case folded (nocaseglob may be set),
// dotfiles included, POSIX classes as any character. Over-matching only adds paths to judge.
function globRegex(pat) {
  let i = 0;
  const esc = (ch) => ch.replace(/[.*+?^${}()|[\]\\/]/g, '\\$&');
  const parse = (stop) => {
    let out = '';
    while (i < pat.length) {
      const ch = pat[i];
      if (stop.includes(ch)) return out;
      if (ch === '\\' && i + 1 < pat.length) { out += esc(pat[i + 1]); i += 2; continue; }
      if ('?*+@!'.includes(ch) && pat[i + 1] === '(') {
        i += 2;
        const alts = [];
        for (;;) {
          alts.push(parse('|)'));
          if (pat[i] === '|') { i++; continue; }
          break;
        }
        const closed = pat[i] === ')';
        i++;
        const grp = `(?:${alts.join('|')})`;
        out += !closed || ch === '!' ? '.*' : ch === '?' ? `${grp}?` : ch === '*' ? `${grp}*` : ch === '+' ? `${grp}+` : grp;
        continue;
      }
      if (ch === '*') { out += '.*'; i++; continue; }
      if (ch === '?') { out += '.'; i++; continue; }
      if (ch === '[') {
        let j = i + 1;
        if (pat[j] === '!' || pat[j] === '^') j++;
        if (pat[j] === ']') j++;
        while (j < pat.length && pat[j] !== ']') j++;
        if (j >= pat.length) { out += '\\['; i++; continue; }
        const body = pat.slice(i + 1, j);
        i = j + 1;
        if (/\[[:=.]/.test(body)) { out += '.'; continue; }
        const neg = body[0] === '!' || body[0] === '^';
        out += `[${neg ? '^' : ''}${(neg ? body.slice(1) : body).replace(/[\\\]^[]/g, '\\$&')}]`;
        continue;
      }
      out += esc(ch);
      i++;
    }
    return out;
  };
  try { return new RegExp(`^${parse('')}$`, 'is'); } catch { return /^/; }
}
const GLOB_RE = /[*?[]|[@+!]\(/;
// A glob word matched against the filesystem component by component, the parent joined AS
// SPELLED so the kernel resolves `..` after a link (`j/../s?a`), as bash's own readdir does.
// null past EXPAND_LIMIT.
// `created`: the links and nodes this string makes, which a glob matches as bash would once they
// exist (close review round 4: `ln -s /dev/sda D/target; tee D/targ*` read only today's disk).
let globCache = new WeakMap();
function bashGlob(word, cwd, created) {
  const memo = globCache.get(created || NO_LINKS) || new Map();
  globCache.set(created || NO_LINKS, memo);
  // Keyed by directory too, an absolute glob as well: walked once per directory, as before the change (a walk shared
  // across directories judged a string faster than the pre-change library, which a hook past its 5 s timeout blocks).
  // After a head each walk is charged to the target meter (globWalk), so many head directories times many globs refuse.
  const mkey = `${cwd}\u0000${word}`;
  if (!memo.has(mkey)) memo.set(mkey, globWalk(word, cwd, created));
  return memo.get(mkey);
}
function globWalk(word, cwd, created) {
  const overlay = created && created.size;
  const parts = word.split('/');
  let bases = [word.startsWith('/') ? '' : cwd || process.cwd()];
  for (let i = word.startsWith('/') ? 1 : 0; i < parts.length; i++) {
    const c = parts[i];
    if (c === '') continue;
    if (!GLOB_RE.test(c)) { bases = bases.map((b) => `${b}/${c}`); continue; }
    const re = globRegex(c);
    const next = [];
    for (const b of bases) {
      // The directory itself, and every place the string's links make it reach.
      const r = overlay ? vresolve(b || '/', created, true) : null;
      if (r && r.over) return null;   // past a bound: refused as too many, never matched short
      const dirs = r ? [...new Set([b || '/', ...r.paths])] : [b || '/'];
      const names = new Set();
      for (const dir of dirs) {
        let read = 0;
        try { for (const e of fs.readdirSync(dir)) { names.add(e); read++; } } catch { /* unreadable or absent: no real entries, as in bash */ }
        meterTargets(512 + 64 * read);   // TARGET WORK (outside the catch: a throw refuses)
        if (overlay) {
          aliasSteps += created.size;   // the scan below is the resolver's work too
          if (aliasSteps > ALIAS_STEPS) return null;
          for (const k of created.keys()) if (path.dirname(k) === path.resolve(dir)) names.add(path.basename(k));
        }
      }
      for (const e of names) if (re.test(e)) next.push(`${b}/${e}`);
      if (next.length > EXPAND_LIMIT) return null;
    }
    bases = next;
    if (!bases.length) return [];
  }
  return bases.map((b) => b || '/');
}
// The words bash makes of one target before it opens it. The word as written is always kept too: a quoted
// glob is literal, and the extractor does not say which globs were quoted. A brace group still here is one
// the extractor left as written (its braces were quoted, or it could not tell: shell-commands.js BRACE
// EXPANSION), so expanding it is a stricter second reading.
function expandTarget(v, cwd, home, created) {
  // $HOME and $PWD are values the hook knows (the environment's, the directory candidate).
  if (home) v = v.replace(/^(?:\$\{HOME\}|\$HOME)(?=\/|$)/, home);
  if (cwd) v = v.replace(/^\$(?:\{PWD\}|PWD)(?=\/|$)/, cwd);
  const braced = braceWords(v);
  if (!braced) return [TOO_MANY];
  const words = braced.map((w) => {
    const m = /^~([^/]*)(?=\/|$)/.exec(w);
    if (!m || m[1] === '-') return w;
    const h = m[1] === '' ? home : m[1] === '+' ? cwd : userHome(m[1]);
    return h ? h + w.slice(m[0].length) : w;
  });
  const out = new Set([v, ...words]);
  for (const w of words) {
    if (/[$`]/.test(w) || !GLOB_RE.test(w) || (cwd === null && !w.startsWith('/'))) continue;
    const hits = bashGlob(w, cwd, created);
    if (hits === null) return [TOO_MANY];
    for (const g of hits) out.add(g);
  }
  return [...out];
}
// A device-write verdict for a command other than dd: a target known only at runtime and an
// inherited descriptor are allowed (CC spawns the shell with fds 0-2 only; an fd opened in the
// string is judged where it opens); some character devices are allowed by device number.
function otherVerdict(v, unknown, cwd, home, vo, disk) {
  if (v === TOO_MANY) return verdict('unchecked', `expands to more than ${EXPAND_LIMIT} paths, more than the hook checks`);
  const why = ddTargetVerdict(v, disk && unknown, cwd, home, { ...vo, pty: true });
  if (!why) return null;
  if (disk) return why.kind === 'inherited' ? null : why;
  return why.kind === 'runtime' || why.kind === 'inherited' ? null : why;
}
// The shared tokenizer splits an extglob word at its `(` (`/dev/+(sda)` arrives as `/dev/+` and a
// command `sda`). CC's shell runs with extglob OFF (its snapshot runs `shopt -u extglob`, measured
// 2026-10-07), so such a word is a syntax error — unless the string turns extglob on: `shopt -s
// extglob` on an earlier line, `bash -O extglob`, `BASHOPTS=…extglob`. Then the raw string, quoted
// bodies included, is scanned for extglob words in a write position — after an output redirection,
// or in a simple command naming a writer, a disk tool or dd — matched by the superset matcher.
const EXTGLOB_ON_RE = /\bshopt\b[^;&|\n]*\s-[a-z]*s[a-z]*\b[^;&|\n]*\bextglob\b|(?:^|\s)-O\s*extglob\b|\bBASHOPTS=\S*extglob/;
const EXTGLOB_AT_RE = /[?*+@!]\(/g;
const WORD_STOP = new Set([' ', '\t', '\n', ';', '&', '|', '<', '>', '"', "'", '`']);
function extglobWrite(command, cwds, home, vo) {
  const dirs = [...new Set(cwds.flat())].filter((d) => d !== null);
  for (const m of command.matchAll(EXTGLOB_AT_RE)) {
    let a = m.index;
    while (a > 0 && !WORD_STOP.has(command[a - 1]) && command[a - 1] !== '(') a--;
    let b = a;
    for (let depth = 0; b < command.length; b++) {
      const ch = command[b];
      if (ch === '(') depth++;
      else if (ch === ')') { if (depth === 0) break; depth--; }
      else if (depth === 0 && WORD_STOP.has(ch)) break;
    }
    const word = command.slice(a, b).replace(/^\w+=/, '');
    if (!word) continue;
    const before = command.slice(0, a).replace(/\s+$/, '');
    const redirected = /(?:^|[^<>])(?:&>>?|\d*>>?|\d*>\||<>)$/.test(before);
    const seg = before.slice(Math.max(before.lastIndexOf(';'), before.lastIndexOf('&'), before.lastIndexOf('|'), before.lastIndexOf('\n'), before.lastIndexOf('(')) + 1);
    const writer = seg.split(/\s+/).some((x) => {
      const h = path.basename(x.replace(/^['"]+/, ''));
      return WRITER_HEADS.has(h) || DD_FAMILY.has(h) || isDiskTool(h) || /^of\d?=/.test(x);
    }) || /^\w+=/.test(command.slice(a, b));
    if (!redirected && !writer) continue;
    for (const d of dirs.length ? dirs : [process.cwd()]) {
      for (const e of expandTarget(word, d, home, vo.created)) {
        if (e === word) continue;
        const why = otherVerdict(e, false, d, home, vo, false);
        if (why && why.kind !== 'unchecked') return { cmd: { words: [word], via: [] }, target: e, why: `${why} — an extglob pattern the tokenizer splits` };
      }
    }
  }
  return null;
}
// Same-string literal assignments (`T=tee`, `export C="npx -p x tool"`): NAME → its values.
function literalAssignments(command) {
  const out = new Map();
  const re = /(?:^|[\s;&|({])(?:export\s+|local\s+|readonly\s+|declare\s+(?:-\w+\s+)?)?([A-Za-z_]\w*)=("[^"$`\\]*"|'[^']*'|[^\s;&|()<>"'$`\\]+)(?=$|[\s;&|)])/g;
  for (let m; (m = re.exec(command));) {
    const val = m[2].replace(/^(["'])([\s\S]*)\1$/, '$2');
    if (!out.has(m[1])) out.set(m[1], new Set());
    out.get(m[1]).add(val);
  }
  return out;
}
// The command lines a `$NAME` / `${NAME}` head stands for, when this string assigns NAME only
// literals (the value word-splits, as an unquoted expansion does): [] when it assigns none.
function headForms(words, assigned) {
  const m = /^\$(?:\{([A-Za-z_]\w*)\}|([A-Za-z_]\w*))$/.exec(words[0] || '');
  const vals = m && assigned && assigned.get(m[1] || m[2]);
  if (!vals) return [];
  return [...vals].map((v) => v.split(/\s+/).filter(Boolean).concat(words.slice(1))).filter((f) => f.length);
}
// RUN-TIME HEADS (commandCwds, below). What the string itself says a top-level command word completed at run
// time (`$G /dev`, `${G:-cd} x`) may hold, read from the string's own writes to the name. Plain assignments
// (`G=…`, `export G=…`, `G+=…`, arrays) and `for` / `select` lists are scanned in the text, a value as bash
// quotes it (`G=c'd'` is `cd`); every builtin that writes a name (read, mapfile, readarray, printf -v, getopts,
// unset, declare / typeset / local / export / readonly, set for the positionals) is read from the extractor's
// words, quotes removed and run-time words flagged. A value's first field, the head after an unquoted expansion
// splits it, is what may name cd. `heads.head(text, subst)` → { values, open }: `values` the values known in full
// that can give a reading, `open` true when some write leaves the first field open (an expansion in it that
// could spell cd / pushd / popd / builtin / command, `+=`, a builtin's write, a case attribute, a value that
// runs eval or source). A name the string never writes is the session's environment, which no command sets for
// a later call: no reading of its own. Text the string runs but does not hold (`source`, `.`, `eval`, a
// nameref, a builtin writing a name an expansion gives) opens every name. Positionals are empty at top level
// unless the string runs `set`. A head that is not one plain reference is open when its text, each expansion
// a wildcard, could spell one of those words.
const CD_WORDS = ['cd', 'pushd', 'popd', 'builtin', 'command'];
const CD_HEADS = new Set(['cd', 'pushd', 'popd']);
const IMPLICIT_NAMES = new Set(['_', 'REPLY', 'MAPFILE', 'OPTARG', 'BASH_REMATCH', 'BASH_COMMAND', 'BASH_ARGV', 'BASH_ARGV0',
  'BASH_SOURCE', 'FUNCNAME', 'COPROC', 'READLINE_LINE', 'BASH_ALIASES', 'BASH_CMDS', 'BASH_EXECUTION_STRING', 'DIRSTACK']);
// Builtins whose operands are code run in this shell: a value naming one opens the head.
const CODE_HEADS = new Set(['eval', 'source', '.', 'trap']);
// Past `builtin` / `command` (and `command`'s -p, either one's `--`), as bash runs the builtin after them;
// `command -v` / `-V` only prints. Returns the index of the word that runs.
function stripWrappers(f) {
  let n = 0;
  while (f[n] === 'builtin' || f[n] === 'command') {
    let k = n + 1;
    while (f[k] === '--' || (f[n] === 'command' && /^-p+$/.test(f[k] || ''))) k++;
    if (k >= f.length || (f[k].startsWith('-') && f[k] !== '-')) break;
    n = k;
  }
  return n;
}
// The end (exclusive) of the expansion starting at s[i] (`$NAME`, `$1`, `${…}`, `$(…)`, `$((…))`, `` `…` ``), or -1 when
// none starts there. Expansions nest to any depth (`$(a $(b $(c)))`, `${H:-${I:-cd}}`, `` `a \`b\`` ``), each read
// to its matching close past quotes and escapes; one never closed runs to the end. No recursion and no regex: a
// value is input, and its nesting depth is unbounded.
function expEnd(s, i, lim = s.length, work = null) {
  const r = expEndOf(s, i, lim);
  if (work && r > i) spend(work, r - i);
  return r;
}
function expEndOf(s, i, lim) {
  if (s[i] === '$' && s[i + 1] !== '(' && s[i + 1] !== '{') {
    if (/[0-9@*#?$!-]/.test(s[i + 1] || '')) return i + 2;
    if (!/[A-Za-z_]/.test(s[i + 1] || '')) return -1;
    let j = i + 2;
    while (j < lim && /\w/.test(s[j])) j++;
    return j;
  }
  if (s[i] !== '$' && s[i] !== '`') return -1;
  const stack = [];
  let j;
  if (s[i] === '`') { stack.push({ close: '`' }); j = i + 1; } else { stack.push({ open: s[i + 1], close: s[i + 1] === '(' ? ')' : '}', depth: 1, dq: false }); j = i + 2; }
  while (j < lim && stack.length) {
    const top = stack[stack.length - 1];
    const ch = s[j];
    if (ch === '\\') { j += 2; continue; }
    if (top.close === '`') { if (ch === '`') stack.pop(); j++; continue; }
    if (!top.dq && ch === "'") { const k = s.indexOf("'", j + 1); j = k < 0 || k >= lim ? lim : k + 1; continue; }
    if (ch === '"') { top.dq = !top.dq; j++; continue; }
    if (ch === '$' && (s[j + 1] === '(' || s[j + 1] === '{')) { stack.push({ open: s[j + 1], close: s[j + 1] === '(' ? ')' : '}', depth: 1, dq: false }); j += 2; continue; }
    if (ch === '`') { stack.push({ close: '`' }); j++; continue; }
    if (!top.dq && ch === top.open) top.depth++;
    else if (!top.dq && ch === top.close && --top.depth === 0) stack.pop();
    j++;
  }
  return Math.min(j, lim);
}
// The scan budget of one string's run-time head analysis: characters scanned, linear in its length. Past it the
// analysis stops and the command is refused as capped (a write scanned to the end of the string at each of
// thousands of writes is quadratic: `: 'G=$( G=$( …'` took seconds).
function spend(work, n) {
  work.left -= n;
  if (work.left < 0) { const e = new Error('run-time head scan budget'); e.headBudget = true; throw e; }
}
// One shell word from `i`: parts [{ lit } | { exp }], quotes removed; ends at unquoted whitespace or an operator.
function scanWord(s, i, o = {}) {
  const lim = o.lim === undefined ? s.length : o.lim;
  const start = i;
  const parts = [];
  const lit = (t) => { if (parts.length && parts[parts.length - 1].lit !== undefined) parts[parts.length - 1].lit += t; else parts.push({ lit: t }); };
  let q = null;
  for (; i < lim; i++) {
    const ch = s[i];
    if (q === "'") { if (ch === "'") q = null; else lit(ch); continue; }
    if (ch === '\\') { lit(s[i + 1] === '\n' ? '' : s[i + 1] || ''); i++; continue; }
    if (ch === '"') { q = q ? null : '"'; continue; }
    if (!q && ch === "'") { q = "'"; continue; }
    if (!q && /[\s;&|()<>]/.test(ch)) break;
    // `$'…'` / `$"…"` decode or translate at run time: an expansion (the value is not taken as written).
    if (!q && ch === '$' && (s[i + 1] === "'" || s[i + 1] === '"')) {
      const close = s[i + 1];
      let j = i + 2;
      while (j < lim && s[j] !== close) j += s[j] === '\\' ? 2 : 1;
      parts.push({ exp: s.slice(i, j + 1) });
      i = j;
      continue;
    }
    if (ch === '$' || ch === '`') {
      const e = expEnd(s, i, lim, o.work);
      if (e > i) { parts.push({ exp: s.slice(i, e) }); i = e - 1; continue; }
    }
    lit(ch);
  }
  if (o.work) spend(o.work, i - start);
  return { parts, end: Math.min(i, lim) };
}
// The first field of a scanned value, what an unquoted `$G` head expands to first: { exact } when it holds no
// expansion, else { re }, each expansion a wildcard. Not modelled: a field break inside an expansion's own value
// (`X='cd /d'; G="$X/x"`).
function firstField(parts) {
  let exact = '';
  const pat = [];   // literal strings and `null` for an expansion (a wildcard)
  let wild = false;
  let started = false;
  for (const p of parts) {
    if (p.exp !== undefined) { if (pat[pat.length - 1] !== null) pat.push(null); wild = true; started = true; continue; }
    const t = started ? p.lit : p.lit.replace(/^\s+/, '');
    if (t) started = true;
    const ws = t.search(/\s/);
    const piece = ws >= 0 ? t.slice(0, ws) : t;
    exact += piece;
    if (piece) pat.push(piece);
    if (ws >= 0) break;
  }
  return wild ? { pat } : { exact };
}
// Could a pattern of literal pieces and wildcards (`null`) spell one of CD_WORDS? No regex: a pattern built from
// input could hold thousands of wildcards (a regex of 6,900 overflowed V8's stack, and the throw read as allow).
// CD_WORDS are at most 7 characters, so a pattern with more literal text spells none of them.
function spells(pat, words = CD_WORDS) {
  const most = Math.max(...words.map((w) => w.length));
  const t = [];
  let lits = 0;
  for (const x of pat) {
    if (x === null) { if (t[t.length - 1] !== null) t.push(null); } else { lits += x.length; for (const ch of x) t.push(ch); }
    if (lits > most) return false;
  }
  const at = (w, i, j) => {
    if (i === t.length) return j === w.length;
    if (t[i] === null) { for (let k = j; k <= w.length; k++) if (at(w, i + 1, k)) return true; return false; }
    return j < w.length && w[j] === t[i] && at(w, i + 1, j + 1);
  };
  return words.some((w) => at(w, 0, 0));
}
const cdish = (f) => (f.exact !== undefined ? CD_WORDS.includes(f.exact) : spells(f.pat));
// Could a word written with expansions spell one of CD_WORDS? Each expansion is a wildcard.
function couldSpell(text, words = CD_WORDS) {
  // Expansions nest (`${X:-${G}}`, `$(a $(b))`): each is read to its matching close (expEnd), then is one wildcard.
  const pat = [];
  let lit = '';
  for (let i = 0; i < text.length;) {
    const e = text[i] === '$' || text[i] === '`' ? expEnd(text, i) : -1;
    if (e > i) {
      if (lit) { pat.push(lit); lit = ''; }
      pat.push(null);
      i = e;
      continue;
    }
    lit += text[i];
    i++;
  }
  if (lit) pat.push(lit);
  return spells(pat, words);
}
// A `$'…'` word at s[i] holding only plain characters and \n \t \r \\ \' escapes, decoded (an IFS value such as
// `$'\n'`); undefined for anything else, which the caller reads as a value known only at run time.
function ansiC(s, i) {
  if (s[i] !== '$' || s[i + 1] !== "'") return undefined;
  let out = '';
  for (let j = i + 2; j < s.length && j < i + 66; j++) {
    const ch = s[j];
    if (ch === "'") return /^(?:$|[\s;&|)])/.test(s.slice(j + 1, j + 2)) ? out : undefined;
    if (ch === '\\') {
      const e = { n: '\n', t: '\t', r: '\r', '\\': '\\', "'": "'" }[s[j + 1]];
      if (e === undefined) return undefined;
      out += e;
      j++;
      continue;
    }
    out += ch;
  }
  return undefined;
}
function headValues(command, commands = []) {
  const memo = new Map();
  // A line continuation inside a word (`G\<newline>=cd`) joins it, as bash does before it splits words.
  const raw = command.replace(/\\\n/g, '');
  const work = { left: 20 * raw.length + 200000 };
  const sw = (i, lim) => scanWord(raw, i, { lim, work });
  // An assignment's value: an escaped quote, `$` or backtick in it means text quoted around it that a trap, alias or
  // child shell re-reads (`trap "G=\\"cd\\"" DEBUG` runs `G="cd"`): the value is then known only at run time.
  const sv = (i, lim) => {
    const r = sw(i, lim);
    return /\\["'$`]/.test(raw.slice(i, r.end)) ? { parts: [{ exp: '\\' }], end: r.end } : r;
  };
  const ifs = /(?:^|[\s;&|({])(?:export\s+|local\s+|declare\s+(?:-\w+\s+)*)?IFS=/.test(raw);
  // Writes by NAME, from two sources. Plain assignments and loop variables come from the text: the extractor
  // lists neither. Every builtin that writes a name comes from the extractor's words, quotes already removed
  // (`'.' x`, `\eval "$S"`, `export 'G'=cd`, `declare G"=cd"`) and each word completed at run time flagged.
  const idx = new Map();
  const add = (n, w) => { if (!idx.has(n)) idx.set(n, []); idx.get(n).push(w); };
  let indirect = false;   // text this string runs but does not hold may write any name: every name is open
  const sets = [];        // the words each `set` gives the positionals ({ open } when one is unknown)
  const runHeads = [];    // each run-time head, asked once every write is indexed (a later write may make it a writer)
  // A `case` arm's `)` starts a command too (`case x in x)G=cd;; esac`).
  // The next unescaped `"` at or after each index, built once (a scan per write restarted at each `\"G=`: quadratic).
  let dq = null;
  const nextDq = (i) => {
    if (!dq) {
      dq = new Int32Array(raw.length + 1).fill(raw.length);
      const isQ = new Uint8Array(raw.length);
      for (let k = 0, esc = false; k < raw.length; k++) {
        if (esc) { esc = false; continue; }
        if (raw[k] === '\\') esc = true; else if (raw[k] === '"') isQ[k] = 1;
      }
      for (let k = raw.length - 1; k >= 0; k--) dq[k] = isQ[k] ? k : dq[k + 1];
    }
    return dq[i];
  };
  // An assignment inside quotes (`trap 'G=cd' DEBUG`, `bash -c "G=cd"`) is read too, its value ending at the closing
  // quote: text a trap, alias or child shell runs later (an over-read where the quotes only print it).
  for (const m of raw.matchAll(/(^|[\s;&|({)'"])(?:(?:export|local|readonly|declare|typeset)\s+(?:-\w+\s+)*)?([A-Za-z_]\w*)(\+?)=/g)) {
    const at = m.index + m[0].length;
    let lim;
    if (m[1] === "'") { const k = raw.indexOf("'", at); lim = k < 0 ? raw.length : k; }
    if (m[1] === '"') lim = nextDq(at);
    add(m[2], m[3] ? { open: true } : { at, lim });
  }
  // One whitespace run before the branch (two alternatives each with their own run backtracked quadratically).
  for (const m of raw.matchAll(/(?:^|[\s;&|({)])(?:for|select)[ \t]+([A-Za-z_]\w*)[ \t]*(?:(in)(?=[\s;])|(;|\n|do\b))/g)) {
    add(m[1], m[3] !== undefined ? { open: true } : { loop: m.index + m[0].length });
  }
  // `${NAME:=…}` / `${NAME=…}` / `${NAME[sub]:=…}` write NAME; `${!REF:=…}` writes the name REF holds (`${!1:=cd}`
  // too): any name. One pass over the `${` sites, each subscript read to its matching `]` (nested ones too) within
  // 512 characters; one left open past that may be a write. (Regexes here crossed every later `${N[` and
  // backtracked quadratically: 360 KB took 5.6 s, past the hook's timeout.)
  for (let i = raw.indexOf('${'); i >= 0; i = raw.indexOf('${', i + 2)) {
    let j = i + 2;
    const bang = raw[j] === '!';
    if (bang) j++;
    // The name, any length (one cut at 256 characters missed a longer one).
    let e = j;
    if (/[A-Za-z_]/.test(raw[e] || '')) { e++; while (e < raw.length && /\w/.test(raw[e])) e++; }
    else if (/[0-9]/.test(raw[e] || '')) { while (e < raw.length && /[0-9]/.test(raw[e])) e++; }
    else if (/[@*#?$!-]/.test(raw[e] || '')) e++;
    if (e === j) continue;
    const name = /^[A-Za-z_]/.test(raw[j]) ? raw.slice(j, e) : null;
    const write = () => { if (bang) indirect = true; else if (name) add(name, { open: true }); };
    j = e;
    if (raw[j] === '[') {
      let depth = 0;
      let k = j;
      for (; k < raw.length && k < j + 512; k++) {
        if (raw[k] === '[') depth++;
        else if (raw[k] === ']' && --depth === 0) break;
      }
      if (raw[k] !== ']') { write(); continue; }
      j = k + 1;
    }
    if (raw[j] === ':') j++;
    if (raw[j] === '=') write();
  }
  for (const m of raw.matchAll(/(?<![\w${])([A-Za-z_]\w*)\[(?:[^\][]|\[[^\][]*\])*\]\+?=/g)) add(m[1], { open: true });
  // A builtin that writes names may be reached through a run-time head (`R=read; $R G <<< cd`): every name opens
  // when some command's head is a reference whose written values (or open writes) may name one.
  const WRITER_WORDS = ['read', 'mapfile', 'readarray', 'printf', 'getopts', 'unset', 'declare', 'typeset', 'local', 'export',
    'readonly', 'set', 'shift', 'eval', 'source', '.', 'trap', 'builtin', 'command'];
  const writerField = (parts) => { const f = firstField(parts); return f.exact !== undefined ? WRITER_WORDS.includes(f.exact) : spells(f.pat, WRITER_WORDS); };
  const mayWrite = new Map();   // by head text: every use of one head asks once
  let setsWrite;                // whether a `set` word may name a writer: asked once
  const headMayWrite = (text) => {
    if (mayWrite.has(text)) return mayWrite.get(text);
    const r = headMayWriteOnce(text);
    mayWrite.set(text, r);
    return r;
  };
  const headMayWriteOnce = (text) => {
    const hm = /^\$(?:\{([A-Za-z_]\w*)(?:\[([@*]|\d+)\])?\}|([A-Za-z_]\w*))$/.exec(text);
    if (!hm) {
      // Positionals: only a `set` gives them values; any other head is read by its text.
      if (/^\$(?:[1-9@*]|\{(?:[1-9]\d*|[@*])\})$/.test(text)) {
        if (setsWrite === undefined) setsWrite = sets.some((st) => st.open || st.words.some((x) => WRITER_WORDS.includes(x)));
        return setsWrite;
      }
      // `${NAME:-word}` / `${NAME-word}` / `${NAME:+word}` / `${NAME#…}` …: the name's values (as `$NAME`), or the
      // word (`${SUDO:-}` with SUDO never written is no writer, as `$SUDO` is not).
      // Only `-` / `=` / `+` / `?` with a plain word (no quote, escape or expansion): a transform (`${G/x/read}`,
      // `${G,,}`, `${G:1}`) or a quoted word (`${X:-"read"}`) is read by its text.
      const op = /^\$\{([A-Za-z_]\w*)(?:\[([@*]|\d+)\])?(:?[-=+?])([^}'"\\$`]*)\}$/.exec(text);
      if (op) {
        // The word's first field past `builtin` / `command` (`${X:-read -r}`, `${X:-builtin read}`).
        const f = op[4].trim().split(/\s+/).filter(Boolean);
        const n = stripWrappers(f);
        // `command -v` / `-V` only prints (`${RUN:-command -v} node`).
        const w = f[n] === 'command' && /^-[a-zA-Z]*[vV]/.test(f[n + 1] || '') ? '' : f[n] || '';
        return nameMayWrite(op[1], /^0*[1-9]/.test(op[2] || '')) || WRITER_WORDS.includes(w) || couldSpell(w, WRITER_WORDS);
      }
      return couldSpell(text, WRITER_WORDS);
    }
    return nameMayWrite(hm[1] || hm[3], /^0*[1-9]/.test(hm[2] || ''));
  };
  const nameWrites = new Map();   // by name: `${G[1]}` … `${G[4000]}` ask once
  // `later`: the head may take an array element past the first (`${G[1]}`); `${G[@]}` / `$G` run element 0.
  const nameMayWrite = (n, later = false) => {
    const key = `${later ? 1 : 0}${n}`;
    if (!nameWrites.has(key)) nameWrites.set(key, nameMayWriteOnce(n, later));
    return nameWrites.get(key);
  };
  // A brace in an array element or a `for` word expands (`({read,y})`); in a scalar value it stays as written.
  const writerFieldBraced = (parts) => {
    const f = firstField(parts);
    if (f.exact !== undefined && f.exact.includes('{')) {
      // Each balanced brace group holding a comma or `..` may be any of its words: a wildcard (`re{a,}d`,
      // `{{read,x},y}`). One linear pass, charged (a regex here was cubic: 7 KB of `{,` took 7.6 s).
      const x = f.exact;
      spend(work, x.length);
      // Pairs by one stack pass; `lists[k]`: commas and `..` before k (a group holds a list when its span has one).
      const close = new Map();
      const stack = [];
      const lists = [0];
      for (let k = 0; k < x.length; k++) {
        if (x[k] === '{') stack.push(k);
        else if (x[k] === '}' && stack.length) close.set(stack.pop(), k);
        lists.push(lists[k] + (x[k] === ',' || (x[k] === '.' && x[k + 1] === '.') ? 1 : 0));
      }
      const pat = [];
      let lit = '';
      for (let i = 0; i < x.length;) {
        const j = x[i] === '{' ? close.get(i) : undefined;
        if (j === undefined || lists[j] - lists[i] === 0) { lit += x[i++]; continue; }   // unclosed, or no list: literal
        if (lit) { pat.push(lit); lit = ''; }
        if (pat[pat.length - 1] !== null) pat.push(null);
        i = j + 1;
      }
      if (lit) pat.push(lit);
      if (pat.includes(null)) return spells(pat, WRITER_WORDS);
    }
    return writerField(parts);
  };
  const nameMayWriteOnce = (n, later) => {
    if (IMPLICIT_NAMES.has(n)) return true;
    for (const w of idx.get(n) || []) {
      if (w.open) return true;
      if (w.value !== undefined && WRITER_WORDS.includes(w.value.trim().split(/\s+/)[0] || '')) return true;
      if (w.at !== undefined && raw[w.at] === '(') {
        // An array: element 0 runs for `$G` / `${G[@]}`; any element for a later subscript (`${G[1]}`).
        const end = w.lim === undefined ? raw.length : w.lim;
        let found = false;
        for (let at = w.at + 1; ;) {
          const from = at;
          while (at < end && (/\s/.test(raw[at]) || raw[at] === '#')) {
            if (raw[at] === '#') { while (at < end && raw[at] !== '\n') at++; } else at++;
          }
          spend(work, at - from);
          if (at >= end || raw[at] === ')') break;
          if (raw[at] === '[') { found = true; break; }   // `G=([1]=read)`: read as a writer
          const sv1 = sv(at, w.lim);
          if (sv1.end === at) break;
          if (writerFieldBraced(sv1.parts)) { found = true; break; }
          at = sv1.end;
          // `G=('' read Y); ${G[@]}`: an empty element vanishes and the next one runs; stop at one surely not empty.
          if (!later) { const f0 = firstField(sv1.parts); if (f0.exact !== undefined && f0.exact !== '') break; }
        }
        if (found) return true;
      }
      if (w.at !== undefined) {
        const parts = sv(raw[w.at] === '(' ? w.at + 1 : w.at, w.lim).parts;
        // `CC=${CC:-gcc}`: the environment's value (no reading) or the word.
        const self = parts.length === 1 && parts[0].exp !== undefined && /^\$\{([A-Za-z_]\w*):?-([^}$`'"\\]*)\}$/.exec(parts[0].exp);
        if (self && self[1] === n ? WRITER_WORDS.includes(self[2].trim().split(/\s+/)[0] || '') : writerField(parts)) return true;
      }
      if (w.loop !== undefined) {
        for (let i = w.loop; ;) {
          while (/[ \t]/.test(raw[i] || '')) i++;
          if (i >= raw.length || /[;\n&|)]/.test(raw[i])) break;
          const r = sw(i);
          if (r.end === i || /^do$/.test(raw.slice(i, r.end))) break;
          if (writerFieldBraced(r.parts)) return true;
          i = r.end;
        }
      }
    }
    return false;
  };
  for (const c of commands) {
    const w = c.words || [];
    const u = new Set(c.unknown || []);
    if (w.length && u.has(0)) runHeads.push(w[0]);
    // An assignment the extractor lists as a command (a trap body it resolved: `T=G=cd; trap "$T" DEBUG`).
    const a0 = w.length ? /^([A-Za-z_]\w*)\+?=/.exec(w[0]) : null;
    if (a0) add(a0[1], { open: true });
    if (!w.length || u.has(0)) continue;
    const h = w[0];
    const ops = [];
    let dashdash = false;
    for (let i = 1; i < w.length; i++) {
      if (!dashdash && w[i] === '--') { dashdash = true; continue; }
      if (!dashdash && /^[-+]./.test(w[i]) && !u.has(i)) continue;
      ops.push(i);
    }
    // A name the word does not spell out literally (`$N`, `"$(echo G)"=cd`) may be any name.
    const nameAt = (i) => (u.has(i) && !/^[A-Za-z_]\w*(?:[=[+]|$)/.test(w[i]) ? null : (/^([A-Za-z_]\w*)/.exec(w[i]) || [])[1]);
    if (h === 'source' || h === '.' || h === 'eval') indirect = true;
    else if (h === 'read' || h === 'mapfile' || h === 'readarray' || h === 'getopts') {
      // read's options with an argument (a d i n N p t u) take the rest of their cluster or the next word; only -a's
      // is a name (`read -raG`, `read -a G`), the others' are no write (`read -p 'G? '`).
      const optArg = new Set();
      if (h === 'read') {
        for (let i = 1; i < w.length && /^-./.test(w[i]) && w[i] !== '--'; i++) {
          const word = w[i];
          for (let k = 1; k < word.length; k++) {
            const opt = word[k];
            if (!'adinNptu'.includes(opt)) continue;
            const rest = word.slice(k + 1);
            let n;
            if (rest) {
              if (opt === 'a') n = u.has(i) ? null : (/^([A-Za-z_]\w*)/.exec(rest) || [])[1];
            } else {
              optArg.add(i + 1);
              if (opt === 'a' && i + 1 < w.length) n = nameAt(i + 1);
              i++;
            }
            if (n === null) indirect = true; else if (n) add(n, { open: true });
            break;
          }
        }
      }
      for (const i of h === 'getopts' ? ops.slice(1, 2) : ops) {
        if (optArg.has(i)) continue;
        const n = nameAt(i);
        if (n === null) indirect = true; else if (n) add(n, { open: true });
      }
      // mapfile / readarray -C runs its callback as code, as eval does.
      if (h !== 'read' && h !== 'getopts' && w.some((x, i) => i > 0 && /^-[A-Za-z]*C/.test(x))) indirect = true;
    } else if (h === 'printf') {
      const k = w.findIndex((x, i) => i > 0 && /^-v/.test(x));
      if (k > 0) {
        const at = w[k] === '-v' ? k + 1 : k;
        const n = w[k] === '-v' ? nameAt(at) : (u.has(k) ? null : (/^-v([A-Za-z_]\w*)/.exec(w[k]) || [])[1]);
        if (n === null) indirect = true; else if (n) add(n, { open: true });
      }
    } else if (h === 'unset') {
      if (w.some((x, i) => i > 0 && /^-\w*f/.test(x))) continue;
      for (const i of ops) {
        const n = nameAt(i);
        if (n === null) indirect = true;
        else if (n) add(n, /\[/.test(w[i]) ? { open: true } : { empty: true });
      }
    } else if (/^(?:declare|typeset|local|export|readonly)$/.test(h)) {
      const opSet = new Set(ops);
      const opts = w.slice(1).filter((x, i) => /^-/.test(x) && !opSet.has(i + 1)).join('');
      if (/n/.test(opts)) indirect = true;   // a nameref writes another name under its own
      for (const i of ops) {
        const n = nameAt(i);
        if (n === null) { indirect = true; continue; }
        if (!n) continue;
        const eq = w[i].indexOf('=');
        if (/[lu]/.test(opts) || (eq > 0 && (u.has(i) || /^\(/.test(w[i].slice(eq + 1))))) add(n, { open: true });
        else if (eq > 0) add(n, { value: w[i].slice(eq + 1) });
      }
    } else if (h === 'shift') {
      sets.push({ open: true });   // the positionals move: any of them may be any word a `set` gave
    } else if (h === 'set') {
      let i = 1;
      for (; i < w.length && w[i] !== '--' && /^[-+]/.test(w[i]); i++) if (/^[-+][A-Za-z]*o$/.test(w[i])) i++;
      if (w[i] === '--') i++;
      if (i < w.length || w[i - 1] === '--') sets.push([...w.slice(i)].some((_, j) => u.has(i + j)) ? { open: true } : { words: w.slice(i) });
    }
  }
  // A run-time head may reach a writer through a write the string makes after it (a loop or a function runs it
  // again): asked only once the loop above has indexed every write.
  if (!indirect) indirect = runHeads.some(headMayWrite);
  // IFS: a known value written to it splits a known value there too (`IFS=x; G=cdx/dev; $G` runs `cd /dev`), as the
  // default does; a value it gets at run time opens every value holding a cd word.
  let ifsOpen = indirect || (ifs && !idx.has('IFS'));
  const ifsVals = new Set([' \t\n']);
  for (const w of idx.get('IFS') || []) {
    if (w.open || w.loop !== undefined) { ifsOpen = true; continue; }
    if (w.empty) { ifsVals.add(''); continue; }
    if (w.value !== undefined) { ifsVals.add(w.value); continue; }
    if (raw[w.at] === '(') { ifsOpen = true; continue; }
    const v = ansiC(raw, w.at) ?? (() => { const p = sw(w.at, w.lim).parts; return p.every((x) => x.lit !== undefined) ? p.map((x) => x.lit).join('') : null; })();
    if (v === null) ifsOpen = true; else ifsVals.add(v);
  }
  if (ifsVals.size > 8) ifsOpen = true;
  const fieldsOf = (v) => [...ifsVals].map((f) => (f === '' ? [v] : v.split(new RegExp(`[${f.replace(/[\\\]^-]/g, '\\$&')}]+`)).filter(Boolean)));
  const analyse = (n, all) => {
    const key = `${n}${all ? '@' : ''}`;
    if (memo.has(key)) return memo.get(key);
    const values = [];
    // Names bash itself writes (`echo cd; $_ /dev`, `read <<< cd; $REPLY`) hold whatever the string gave them.
    let open = indirect || IMPLICIT_NAMES.has(n);
    const known = (parts) => {
      // `CC=${CC:-gcc}`: the environment's value (no reading, as for a name never written) or the word.
      const self = parts.length === 1 && parts[0].exp !== undefined && /^\$\{([A-Za-z_]\w*):?-([^}$`'"\\]*)\}$/.exec(parts[0].exp);
      if (self && self[1] === n) { values.push(self[2]); return; }
      if (parts.every((p) => p.lit !== undefined)) {
        const v = parts.map((p) => p.lit).join('');
        values.push(v);
      } else if (cdish(firstField(parts))) open = true;
      else if (firstField(parts).exact !== undefined) values.push(parts.map((p) => (p.lit !== undefined ? p.lit : p.exp)).join(''));
    };
    for (const w of idx.get(n) || []) {
      if (w.open) open = true;
      else if (w.empty) values.push('');
      else if (w.value !== undefined) values.push(w.value);
      else if (w.at !== undefined) {
        let at = w.at;
        if (raw[at] === '(') {
          // An array: `$G` is its first element, `${G[@]}` every element, unless one is written with a subscript.
          const elems = [];
          // The skip over whitespace and comments is charged to the scan budget and ends at the write's quoted
          // region (`G=(` then thousands of commented `# G=(` lines rescanned the rest at every one: 106 KB, 4.9 s).
          const end = w.lim === undefined ? raw.length : w.lim;
          for (at++; ;) {
            const from = at;
            while (at < end && (/\s/.test(raw[at]) || raw[at] === '#')) {
              if (raw[at] === '#') { while (at < end && raw[at] !== '\n') at++; } else at++;
            }
            spend(work, at - from);
            if (at >= end || raw[at] === ')') break;
            if (raw[at] === '[') { open = true; break; }
            if (w.lim !== undefined && at >= w.lim) break;
            const s = sv(at, w.lim);
            if (s.end === at) break;
            elems.push(s.parts);
            at = s.end;
          }
          if (elems.length && (!all || elems.every((p) => p.every((x) => x.lit !== undefined)))) {
            if (all) values.push(elems.map((p) => p.map((x) => x.lit).join('')).join(' '));
            else known(elems[0]);
          } else if (all && elems.length) open = true;
          continue;
        }
        known(sv(at, w.lim).parts);
      } else {
        for (let i = w.loop; ;) {
          while (/[ \t]/.test(raw[i] || '')) i++;
          if (i >= raw.length || /[;\n&|)]/.test(raw[i])) break;
          const s = sw(i);
          if (s.end === i || /^do$/.test(raw.slice(i, s.end))) break;
          known(s.parts);
          i = s.end;
        }
      }
    }
    const r = keep(values, open);
    // Every value as written, and whether one is known only at run time, for eval text that names this name.
    r.raw = [...new Set(values)];
    r.rawOpen = open;
    memo.set(key, r);
    return r;
  };
  // Only a value whose first word is cd / pushd / popd / builtin / command, or an empty one, can give a reading:
  // keep those alone (every use of the head walks them). One that runs eval / source / `.` opens the head.
  // A value is kept as it lands: its cd / pushd / popd, options and first operand (cd ignores the rest), so values
  // that land alike count once (6,000 `cd /x N` loop values at 2,000 uses took 5.7 s).
  const keep = (values, open) => {
    const out = new Set();
    for (const v of new Set(values)) {
      if (ifsOpen && /cd|pushd|popd|eval|source|trap|builtin|command/.test(v)) open = true;
      for (let f of fieldsOf(v)) {
      // A field holding whitespace (a non-default IFS) is no word this model lands: open.
      if (f.some((x) => /\s/.test(x)) && /cd|pushd|popd/.test(v)) { open = true; continue; }
      // Past `builtin` / `command`, as bash runs the builtin after them (`G='builtin eval cd /dev'`).
      const w0 = stripWrappers(f);
      if (w0 > 0 && CODE_HEADS.has(f[w0])) f = f.slice(w0);
      if (CODE_HEADS.has(f[0] || '')) {
        open = true;
        // eval re-splits its words and trap runs its first operand: kept when that text is not yet given
        // (`G=eval; $G cd /dev`) or is a plain cd (as it lands). Any other text (quotes, separators, escapes,
        // expansions, prefix assignments, several commands) is code this model does not run: the head is open.
        if (f[0] === 'eval' || f[0] === 'trap') {
          // `eval --` / `trap --` end their options there.
          const g = (f[0] === 'eval' ? f.slice(f[1] === '--' ? 2 : 1) : (f[f[1] === '--' ? 2 : 1] || '').split(/\s+/)).filter(Boolean);
          const m = stripWrappers(g);
          if (!g.length) { out.add(f[0]); continue; }
          if (/[;&|'"\\$`<>(){}\n]/.test(v) || !CD_HEADS.has(g[m])) continue;
          // A plain cd is kept as it lands, as an eval of the cd, its options and first operand (5,000 `eval cd / N`
          // values each walked at 5,000 uses took 12 s).
          let i = m + 1;
          while (i < g.length && /^-[LPe@]+$/.test(g[i])) i++;
          if (g[i] === '--') i++;
          out.add(['eval', ...g.slice(m, i + 1)].join(' '));
        }
        continue;
      }
      // A glob in the first word expands against the directory (`G='c[d]'` is `cd` where a `cd` entry exists).
      // … and a brace in it expands to several words (`G=(c{d,x})`, `for G in c{d,x}`).
      // … and so do extglob patterns (`G='@(cd)'` with extglob on).
      if (/[*?[{]|[@+!]\(/.test(f[0] || '')) { open = true; continue; }
      if (f.length && !CD_WORDS.includes(f[0])) continue;
      const n = stripWrappers(f);
      if (!CD_HEADS.has(f[n])) {
        // `builtin` / `command` with nothing after it waits for the use's words; with a word that is no cd, none.
        if (n === f.length - 1 && (f[n] === 'builtin' || f[n] === 'command')) out.add(f[n]);
        continue;
      }
      let i = n + 1;
      while (i < f.length && /^-[LPe@]+$/.test(f[i])) i++;
      if (f[i] === '--') i++;
      out.add(f.slice(n, i + 1).join(' '));
      }
    }
    return { values: [...out], open };
  };
  // The words each index takes, gathered in one pass over every `set` (14,000 `${N}` heads each scanning every `set`
  // took seconds); an index past a `set`'s last word is empty there.
  const posMemo = new Map();
  let byIndex = null;
  const positional = (k) => {
    if (sets.some((s) => s.open)) return { values: [], open: true };
    if (!byIndex) {
      byIndex = { all: [], at: new Map(), shortest: Infinity };
      for (const st of sets) {
        byIndex.all.push(st.words.join(' '));
        byIndex.shortest = Math.min(byIndex.shortest, st.words.length);
        st.words.forEach((x, i) => { if (!byIndex.at.has(i + 1)) byIndex.at.set(i + 1, new Set()); byIndex.at.get(i + 1).add(x); });
      }
    }
    if (!posMemo.has(k)) {
      const vals = k === 0 ? byIndex.all : [...(byIndex.at.get(k) || [])].concat(k > byIndex.shortest ? [''] : []);
      posMemo.set(k, keep(vals, indirect));
    }
    return posMemo.get(k);
  };
  const headMemo = new Map();
  // Does a written (or bash-written) name end somewhere strictly inside `name`? A trie of the names, walked along
  // `name` once (a cut at 256 characters missed a glued suffix on a longer name).
  let trie = null;
  const prefixWritten = (name) => {
    if (!trie) {
      trie = new Map();
      for (const n of [...idx.keys(), ...IMPLICIT_NAMES]) {
        let node = trie;
        for (const ch of n) { if (!node.has(ch)) node.set(ch, new Map()); node = node.get(ch); }
        node.set('', true);
      }
    }
    let node = trie;
    for (let k = 0; k < name.length - 1; k++) {
      node = node.get(name[k]);
      if (!node) return false;
      if (node.has('')) return true;
    }
    return false;
  };
  return {
    capped: new Set(),
    spend: (k) => spend(work, k),
    // Does the string name this path's last component once only? Counts of every path-like token's last component,
    // built once.
    once(p) {
      if (!this.names) {
        this.names = new Map();
        for (const tok of raw.split(/[\s'"`;&|()<>={}$]+/)) {
          if (!tok) continue;
          const b = tok.slice(tok.lastIndexOf('/') + 1);
          if (b) this.names.set(b, (this.names.get(b) || 0) + 1);
        }
      }
      if (!this.moved) {
        // Names a command that may replace a path takes as an operand (`rm -r P; ln -s / P` replaces P's tree).
        this.moved = new Set();
        // A command naming one of these anywhere in its words, by basename (`/bin/ln`, `coreutils
        // --coreutils-prog=ln`, a launcher before it), counts: every word's components are moved.
        const MOVERS = /^(?:rm|rmdir|ln|mv|cp|install|rsync|mkdir|tar|unzip|mount|umount|bsdtar|cpio)$/;
        for (const c of commands) {
          const w = c.words || [];
          if (!w.some((x) => MOVERS.test(path.basename(x)) || MOVERS.test(x.replace(/^--coreutils-prog(?:-shebang)?=/, '')))) continue;
          for (const x of w) for (const part of x.split('/')) if (part) this.moved.add(part);
        }
      }
      if (p.split('/').some((part) => part && this.moved.has(part))) return false;
      const b = p.slice(p.lastIndexOf('/') + 1);
      return !b || (this.names.get(b) || 0) <= 1;
    },
    head(text, subst) {
      const key = `${subst ? 1 : 0}${text}`;
      if (!headMemo.has(key)) headMemo.set(key, this.headOf(text, subst));
      return headMemo.get(key);
    },
    headOf(text, subst) {
      // `$G`, `${G}`, `${G[0]}` (an array's first element) and `${G[@]}` / `${G[*]}` (every element).
      const m = /^\$(?:\{([A-Za-z_]\w*)(?:\[([@*]|0+)\])?\}|([A-Za-z_]\w*))$/.exec(text);
      if (m && m[3] && !idx.has(m[3]) && !IMPLICIT_NAMES.has(m[3])) {
        // The extractor removes quotes, so `$G'd'` arrives as `$Gd`: a name never written that extends one that is
        // may be that one with literal text glued on. Open.
        if (prefixWritten(m[3])) return { values: [], open: true };
      }
      if (m) return analyse(m[1] || m[3], m[2] === '@' || m[2] === '*');
      // Positionals: empty at top level, so only `set` gives them values here. Inside a function body they are
      // the call's arguments, which a body's place in this model cannot see.
      const p = /^\$(?:([1-9])|\{([1-9]\d*)\}|([@*])|\{([@*])\})$/.exec(text);
      if (p) return positional(p[3] || p[4] ? 0 : Number(p[1] || p[2]));
      // `${G:-word}` / `${G-word}` / `${G:+word}`: the name's values and the word.
      const d = /^\$\{([A-Za-z_]\w*):?[-+]([^}]*)\}$/.exec(text);
      if (d) {
        const a = analyse(d[1], false);
        const w = scanWord(d[2], 0).parts;
        const lit = w.every((x) => x.lit !== undefined);
        return keep(a.values.concat(lit ? [w.map((x) => x.lit).join('')] : []), a.open || (!lit && cdish(firstField(w))));
      }
      // A substitution's text is gone from the word: what is left may sit anywhere around it.
      if (subst) return { values: [], open: CD_WORDS.some((w) => { let k = 0; return [...text].every((ch) => (k = w.indexOf(ch, k) + 1) > 0); }) };
      return { values: [], open: couldSpell(text) };
    },
  };
}
// The first device write by a command other than dd: an output redirection anywhere in the string
// (judged in every directory any command may run in), then the written operands of each command.
function otherDeviceWrite(ex, cwds, home, vo, cwd) {
  const all = [...new Set(cwds.flat())];
  if (!all.length) all.push(cwd);   // `exec > /dev/sda` alone: no command, still a redirect
  for (const r of ex.redirects || []) {
    if (r.target === undefined) continue;
    const foreign = vo.foreignOf(r.via || []);
    for (const d of all) {
      for (const e of expandTarget(r.target, d, home, vo.created)) {
        const why = otherVerdict(e, false, d, home, { ...vo, foreign }, false);
        if (why) return { cmd: { words: [r.head || '( … )'], via: r.via || [] }, target: `> ${e}`, why };
      }
    }
  }
  for (let k = 0; k < ex.commands.length; k++) {
    const c = ex.commands[k];
    const start = ddStart(c.words);
    if (start > 0) continue;
    const foreign = vo.foreignOf(c.via);
    const forms = start === 0 ? headForms(c.words, vo.assigned) : null;
    if (forms && forms.length) {
      // `T=tee; $T /dev/sda`: the head is a literal this string assigns — judge each value as the
      // command it names (the extractor does this inside bodies; top level is left to CC).
      for (const f of forms) {
        const hit = otherDeviceWrite({ redirects: [], commands: [{ ...c, words: f, unresolvedAt: undefined }] }, [cwds[k]], home, vo, cwd);
        if (hit) return hit;
      }
      continue;
    }
    if (start === 0) {
      // A command whose NAME is known only at runtime and assigned nowhere in the string: any
      // operand that IS a device refuses it, as a runtime head's device redirect does for dd.
      for (let i = 1; i < c.words.length; i++) {
        const w = c.words[i];
        const v = w.startsWith('-') ? (w.includes('=') ? w.slice(w.indexOf('=') + 1) : '') : w;
        if (!v) continue;
        for (const d of cwds[k]) {
          for (const e of expandTarget(v, d, home, vo.created)) {
            const why = otherVerdict(e, false, d, home, { ...vo, foreign }, false);
            if (why && why.kind === 'device') return { cmd: c, target: e, why: `${why} — an operand of a command whose name is known only at runtime` };
          }
        }
      }
      continue;
    }
    const head = path.basename(appletWords(c.words).words[0] || '');
    if (isDiskTool(head) && (c.via.some((v) => /^xargs\b/.test(v)) || path.basename(c.words[0]) === 'parallel')) {
      return { cmd: c, target: '(input)', why: 'is a disk tool whose operands xargs / parallel supply at runtime' };
    }
    for (const t of writeTargets(c.words)) {
      const unknown = isRuntime(t.v) || (c.unresolvedAt !== undefined && t.i !== undefined && t.i >= c.unresolvedAt);
      if (t.disk && unknown) return { cmd: c, target: t.v || '$(…)', why: 'is a disk-tool argument known only at runtime' };
      for (const d of cwds[k]) {
        // A DIR/name landing: also each name the expanded source gives it.
        const spelled = t.dir === undefined ? [t.v] : [...new Set([t.v, ...expandTarget(t.src, d, home, vo.created)
          .filter((x) => x !== TOO_MANY && !/[$`]/.test(x)).map((x) => joinBase(t.dir, x))])];
        for (const v of spelled) {
          for (const e of expandTarget(v, d, home, vo.created)) {
            const why = otherVerdict(e, unknown, d, home, { ...vo, foreign }, t.disk);
            if (why) return { cmd: c, target: e, why };
          }
        }
      }
    }
  }
  return null;
}

const expandHome = (t, home) => {
  const u = /^~([A-Za-z_][\w.-]*)(?=\/|$)/.exec(t);
  const uh = u && userHome(u[1]);
  if (uh) return uh + t.slice(u[0].length);
  t = t.replace(/^(?:\$\{PWD\}|\$PWD|~\+)(?=\/|$)/, '.');   // the directory the cd runs in
  return t === '~' ? home : t.startsWith('~/') ? home + t.slice(1)
    : t === '$HOME' || t === '${HOME}' ? home : t.startsWith('$HOME/') ? home + t.slice(5)
      : t.startsWith('${HOME}/') ? home + t.slice(7) : t;
};

// The device clauses also see each command as brace expansion could make it (`cp {img,/dev/sda}`,
// `{tee,/dev/sda}`, `dd if=x {of=/dev/sda,}`): a word's role is decided after expansion. The extractor
// already expands every brace bash expands (shell-commands.js BRACE EXPANSION, 2026-11-04); a group that
// reaches this point is one it left as written, quoted or not knowable, so the variant is an alternative
// form (`alt`) added beside the command as written, never in its place. A word holding whitespace WAS quoted
// (unquoted whitespace splits words), so bash never expands its braces: it is kept whole (corpus:
// `node -e '{…}'` bodies). A word past EXPAND_LIMIT builds no variant; as a target it is still
// judged, and refused, by expandTarget.
const braceable = (w) => !/\s/.test(w) && (BRACE_LIST_RE.test(w) || BRACE_SEQ_RE.test(w));
// The commands with each join of the extractor (`joins: [{ at, scope, from }]`) put back at its place.
function withJoins(commands, joins) {
  if (!joins || !joins.length) return commands;
  const out = [];
  let j = 0;
  for (let k = 0; k <= commands.length; k++) {
    while (j < joins.length && joins[j].at <= k) { out.push({ words: [], via: [], scope: joins[j].scope, join: joins[j].from }); j++; }
    if (k < commands.length) out.push(commands[k]);
  }
  return out;
}

function braceVariants(commands) {
  return commands.flatMap((c) => {
    if (!c.words.some(braceable)) return [c];
    const lists = c.words.map((w) => (braceable(w) ? braceWords(w) : [w]));
    if (lists.some((l) => l === null)) return [c];
    const words = [];
    let unresolvedAt;
    lists.forEach((l, k) => {
      if (k === c.unresolvedAt) unresolvedAt = words.length;
      words.push(...l.filter((x) => x !== ''));
    });
    return [c, { ...c, words, alt: true, unresolvedAt }];
  });
}

// The directories each extracted command may run in, in order (null = known only at runtime).
// A `cd` / `pushd` / `popd` moves its own shell scope and the scopes inside it, never the enclosing
// shell; alternative forms of one `cd` leave several candidates (the git guard's model), and the
// directory before a `cd` stays one, since the `cd` may fail (2026-10-07 close review, round 2).
// `cdpath`: CDPATH entries (from the string's own assignments and the environment; null = known
// only at runtime) — a relative `cd x` not starting with `.` may land under any of them.
// DIRECTORY JOINS (brief 5): an entry carrying `join` (withJoins below) is no command: the scope may also
// be in each named reading scope's state, so its candidates (and its previous directory) take the union;
// past JOIN_CAP the scope keeps its own and gains null (known only at run time: relative writes refuse).
// Its slot in the result is undefined. `capped` (optional Set) collects each scope a join capped, for a
// consumer that fails closed there rather than reading the null (worktree-write-targets.js `writes`).
// A RUN-TIME HEAD (`heads`: headValues above, passed by the deny check and the worktree write analyser). The
// library default lists a top-level command word as written, so `G=cd; $G /dev` reaches here as a command
// named `$G` (its index 0 in `unknown`). Bash runs `cd /dev`. Such a head is read both ways (ruling F1): the
// scope keeps its directories (the head names something else, or the cd fails) and gains each directory a cd
// reading lands in. The readings (cdReadingsOf):
//   - each value headValues knows, split as bash splits it (`G='cd -P'`), past a leading `builtin` / `command`,
//     that names cd / pushd / popd; an eval / trap value only when its text is a plain cd (every eval / trap /
//     source / `.` value also opens the head, a plain cd included);
//   - the head's own text when it spells a cd with its parameters unset or at their defaults (headSpellings:
//     `cd$(true) dev`, `X=; cd$X dev`, `$X'cd'`, `cd${X:- /dev}`); text it gives up on yields no spelling, and the
//     other readings stand;
//   - when headValues reports the values open (or an eval / trap / source / `.` the head may reach opens it): the
//     head as cd itself with the written operands (plus popd when no word follows), its directory known only at run
//     time when that operand is relative (each such use would otherwise double the candidates: `$PY a.py; $PY
//     b.py`), and no reading of an absolute operand that a stat finds to be an existing file (`$PY /abs/script.py`),
//     checked only when no other word of the string ends in that path's last component and no rm / ln / mv-like
//     command names one of its components (a path ending in `/` passes the last-component test), and for at most
//     64 paths per string (otherwise the operand is read as a directory); and, whatever the operands, a cd to a
//     directory known only at run time, since the open value may carry its own cd and operand (`G=$(printf 'cd
//     /dev'); $G`);
//   - after any head, whatever its values: a literal cd right after it (past `builtin` / `command` words: `$X cd
//     /dev`, `G=builtin; $G cd /dev`, and `G=echo; $G cd /dev` too); the run-time words after it, one by one, each
//     read as a head (`$X $Y /dev`, and `G=echo; $G $H /dev` too); and an eval / trap there whose text is a plain
//     cd, read as that cd (`X=; $X eval 'cd /dev'`), where any other text, or a `source` / `.` there, opens the head.
// Readings that land alike count once. A scope's `prev` (where `cd -` / `popd` return) and `base` (where a brace
// alternative of the same command starts) gain the directories before the head when the scope had one (a head that
// is itself a brace alternative leaves `base` as it was), and stay absent when it had none (`cd -` and the
// alternative then fall back to the current directories, as the literal model's do). The command reports the
// directories after it, the old ones included, as a literal cd does (a redirect-only command after it is judged
// there).
// The bounds. The READING CAP (more than 64 readings for one head, or more than 64 known directories), READING_WORK,
// the spelling cap, more than 256 run-time words in a row, PATH_WORK and the resolution bound cap the scope: the deny
// check refuses; the worktree analyser, as at the pre-change library, fails a string that writes. The scan budget
// caps the scope the same way when it fires here; when it fires in headValues itself, the deny check refuses the
// string and the worktree analyser fails it whether or not it writes. TARGET_WORK, the deny check's meter on its
// device checks (evaluate), refuses the command. No cache skips work the literal model did: a string with no head
// read takes the pre-change path and time once past headValues' scan, and a command whose literal word 0 is a cd is
// walked at every use. A head valued source / `.` opens the head; its script is not read.
// A cd as it lands: the head, its options and its first operand (cdStep reads no further).
function landingOf(words) {
  let i = 1;
  while (i < words.length && /^-[LPe@]+$/.test(words[i])) i++;
  if (words[i] === '--') i++;
  return words.slice(0, i + 1);
}
function cdReadings(c, heads, depth = 0) {
  if (!heads || !(c.unknown || []).includes(0)) return null;
  // Every use with the same words reads the same way: computed once per string.
  if (depth === 0) {
    if (!heads.readMemo) heads.readMemo = new Map();
    const key = JSON.stringify([c.words, c.unknown || [], c.subst || [], c.unresolvedAt === undefined ? null : c.unresolvedAt]);
    if (!heads.readMemo.has(key)) heads.readMemo.set(key, cdReadingsOf(c, heads, 0));
    return heads.readMemo.get(key);
  }
  return cdReadingsOf(c, heads, depth);
}
// HEAD SPELLINGS: what a head word spells when each parameter in it is unset (as the string never writes it, or
// writes it empty). `$@`, `$1`, `${X}`, `${X[@]}` and `${X op …}` for any operator but these expand to nothing;
// `${X:-w}` / `${X:=w}` to w (never nothing: X's own value is the open reading); `${X-w}` / `${X=w}` / `${X+w}` /
// `${X:+w}` to nothing or to w. A default word keeps its quotes in the word the extractor gives (`${X:-''}`); they
// are removed here, and its unquoted blanks split fields (`cd${X:- /dev}` is `cd /dev`). The extractor removed the
// word's own quotes, so a plain `$NAME` there may have been followed by quoted text (`$X'cd'` arrives as `$Xcd`): it is
// read at every split point of its name (F1: both ways where the extractor cannot tell). Spellings that can no longer
// be a cd / pushd / popd are dropped as they grow; past 64 live spellings the string is refused (headBudget), never
// read weaker. A part not modelled (`$#`, `${#X}`, `${!X}`, `$'…'`) gives no spelling: the open readings stand alone.
// Charged to the scan budget. A field split is `\u0000` in a spelling.
const SPELL_HEADS = ['cd', 'pushd', 'popd'];
function headSpellings(text, heads) {
  if (!text.includes('$')) return [text];
  // Whether a spelling may still be a cd: past empty fields and `builtin` / `command` / `--` / `-p`, the first field is
  // a cd (complete) or the start of one, or of a wrapper (the last, still growing).
  const WRAP = ['builtin', 'command', '--', '-p'];
  const live = (x) => {
    const f = x.split('\u0000');
    let i = 0;
    while (i < f.length - 1 && (f[i] === '' || WRAP.includes(f[i]) || /^-p+$/.test(f[i]))) i++;
    if (i < f.length - 1) return CD_HEADS.has(f[i]);
    return SPELL_HEADS.some((h) => h.startsWith(f[i])) || WRAP.some((h) => h.startsWith(f[i])) || /^-p*$/.test(f[i]);
  };
  const GIVE_UP = {};
  // Appends each alternative to each prefix; `prune` keeps only spellings that may still be a cd.
  const cross = (prefixes, alts, prune) => {
    const out = new Set();
    let cost = 0;
    for (const p of prefixes) for (const x of alts) { const y = p + x; cost += y.length; if (!prune || live(y)) out.add(y); }
    if (heads) heads.spend(cost);
    if (out.size > 64) throw Object.assign(new Error('head spellings past the cap'), { headBudget: true });
    return [...out];
  };
  // `outer`: the word's own text (quotes removed by the extractor); else a default word (quotes kept, blanks split).
  const spell = (t, outer, prefixes) => {
    if (heads) heads.spend(t.length * Math.max(1, prefixes.length));
    let outs = prefixes;
    let dq = false;
    for (let i = 0; i < t.length;) {
      const ch = t[i];
      if (!outer && ch === "'" && !dq) { const j = t.indexOf("'", i + 1); if (j < 0) throw GIVE_UP; outs = cross(outs, [t.slice(i + 1, j)], outer); i = j + 1; continue; }
      if (!outer && ch === '"') { dq = !dq; i++; continue; }
      if (!outer && ch === '\\') { outs = cross(outs, [t[i + 1] || ''], outer); i += 2; continue; }
      if (!outer && !dq && /[ \t\n]/.test(ch)) { outs = cross(outs, ['\u0000'], outer); i++; continue; }
      // A command substitution (inside a `${…}` word, where the extractor keeps its text): its output may be empty
      // (`c${X:-$(true)}d`); any other output is the open reading.
      if (ch === '`' || (ch === '$' && t[i + 1] === '(')) {
        // Its end past quotes, escapes and nesting (`$(: ")")`); one never closed runs to the end.
        const e = expEndOf(t, i, t.length);
        if (e <= i) throw GIVE_UP;
        i = e;
        continue;
      }
      if (ch !== '$') {
        // A run of plain characters at once (one per character grew quadratically: 16 KB took 8 s).
        let j = i + 1;
        while (j < t.length && !/[$`'"\\ \t\n]/.test(t[j])) j++;
        outs = cross(outs, [t.slice(i, j)], outer);
        i = j;
        continue;
      }
      if (t[i + 1] !== '{') {
        const m = /^\$(?:[A-Za-z_]\w*|[1-9@*!])/.exec(t.slice(i, i + 256));
        if (!m) { if (i + 1 >= t.length) { outs = cross(outs, ['$'], outer); i++; continue; } throw GIVE_UP; }
        if (m[0].length === 256) throw GIVE_UP;
        i += m[0].length;
        const name = m[0].slice(1);
        // Outer text: the name may have ended anywhere (`$X'cd'`); each remainder is literal text. IFS (blank, tab,
        // newline by default) splits the word there too; `$!` is empty before any background job.
        const ends = outer && /^[A-Za-z_]/.test(name) ? Array.from({ length: name.length }, (_, j) => name.slice(j + 1)) : [''];
        outs = cross(outs, name === 'IFS' ? ends.concat(['\u0000']) : ends, outer);
        continue;
      }
      let depth = 0;
      let j = i + 1;
      for (; j < t.length; j++) { if (t[j] === '{') depth++; else if (t[j] === '}' && --depth === 0) break; }
      if (j >= t.length) throw GIVE_UP;
      const body = t.slice(i + 2, j);
      i = j + 1;
      const p = body === '!' ? ['!'] : /^(?:[A-Za-z_]\w*|[1-9]\d*|[@*])(?:\[[^\]]*\])?/.exec(body);
      if (!p) throw GIVE_UP;
      const op = body.slice(p[0].length);
      const d = /^(:?)([-=+])([\s\S]*)$/.exec(op);
      if (!d) {
        // Any other operator (or none): nothing; IFS (`${IFS}`, `${IFS:0:1}`) may also split the word.
        if (/^IFS\b/.test(p[0])) outs = cross(outs, ['', '\u0000'], outer);
        continue;
      }
      // `:-w` / `:=w`: w; the rest: nothing, or w.
      const withWord = spell(d[3], false, outs);
      outs = d[2] !== '+' && d[1] === ':' ? withWord : [...new Set([...outs, ...withWord])];
      if (outer) outs = outs.filter(live);
      if (outs.length > 64) throw Object.assign(new Error('head spellings past the cap'), { headBudget: true });
    }
    return outs;
  };
  try {
    return spell(text, true, ['']);
  } catch (err) {
    if (err === GIVE_UP) return [];
    throw err;
  }
}
function cdReadingsOf(c, heads, depth) {
  const { values, open } = heads.head(c.words[0], (c.subst || []).includes(0));
  const rest = c.words.slice(1);
  const strip = stripWrappers;
  const out = new Map();
  // One reading per landing: the head, its options and its first operand (cd ignores the rest).
  // A reading is kept as it lands (landingOf), so uses that differ past it (`$G a1`, `$G a2`, …) meet the same
  // fixpoint.
  const landing = landingOf;
  const push = (words, shift) => {
    const w = landing(words);
    const key = w.join('\u0000');
    if (!out.has(key)) out.set(key, { words: w, shift });
    // More landings than the cap refuse at once (the scan after a head would otherwise walk every value of every
    // word before the step's cap saw them: 500 KB took 6 s).
    if (out.size > JOIN_CAP) throw Object.assign(new Error('readings past the cap'), { headBudget: true });
  };
  // The head's literal text is itself a cd (`cd$(true) dev`, `c$(:)d dev`: the substitution expands to nothing): that
  // cd is a reading, as the literal command's step was before run-time heads were read. So is what the text spells
  // when its parameters are unset (`X=; cd$X dev`, `c${X}d`, `cd${X[@]}`, `cd${X#*}`, `cd${X-''}`): read both ways,
  // beside the open readings (headSpellings).
  for (const sp of headSpellings(c.words[0], heads)) {
    const fields = sp.split('\u0000').filter((x) => x !== '');
    const n = stripWrappers(fields);   // `${X:-builtin cd /dev}`
    if (n < fields.length && CD_HEADS.has(fields[n])) push([...fields.slice(n), ...rest], 0);
  }
  let evalOpen = false;
  // Where the head (or a `builtin` / `command` value) may leave later words to run: each start is scanned once, after
  // the values (scanAfter below).
  const after = new Set();
  for (const v of values) {
    const vw = v.split(/\s+/).filter(Boolean);
    heads.spend(vw.length + rest.length);
    const f = vw.concat(rest);
    const n = strip(f);
    if (CD_HEADS.has(f[n])) push(f.slice(n), vw.length - 1 - n);
    else if (n >= vw.length && (c.unknown || []).includes(n - vw.length + 1)) {
      // A `builtin` / `command` value leaves a run-time word to run (`G=builtin; H=cd; $G -- $H /dev`).
      if (depth === 0) after.add(n - vw.length + 1);
    } else if (f[n] === 'eval' || f[n] === 'trap') {
      // eval joins its words and parses them again (`G=eval; $G 'cd /dev'`); a trap runs its first operand.
      // A trap's action is its one field. Text beyond a plain cd is code this model does not run: open.
      const dd = f[n + 1] === '--' ? 1 : 0;   // `eval --` / `trap --`
      const text = f[n] === 'eval' ? f.slice(n + 1 + dd).join(' ') : f[n + 1 + dd] || '';
      if (/[;&|'"\\$`<>(){}\n]/.test(text)) { evalOpen = true; continue; }
      const g = text.split(/\s+/).filter(Boolean);
      const m = strip(g);
      if (CD_HEADS.has(g[m])) push(g.slice(m), 0);
      else if (g.length) evalOpen = true;
    }
  }
  // The head may expand to nothing and leave an eval / trap / source / `.` of its own (`X=; $X eval 'cd /dev'`): read
  // as the same command written literally would be, its text opening the head when it is beyond a plain cd.
  {
    const n = 1 + strip(rest);
    const after = c.words[n];
    if (after === 'eval' || after === 'trap') {
      const dd = c.words[n + 1] === '--' ? 1 : 0;   // `eval --` / `trap --`
      const text = after === 'eval' ? c.words.slice(n + 1 + dd).join(' ') : c.words[n + 1 + dd] || '';
      const g = text.split(/\s+/).filter(Boolean);
      const m = strip(g);
      if ((c.unknown || []).some((i) => i > n) || (c.unresolvedAt !== undefined && c.unresolvedAt <= n + 1)
        || /[;&|'"\\$`<>(){}\n]/.test(text)) evalOpen = true;
      else if (CD_HEADS.has(g[m])) push(g.slice(m), 0);
      else if (g.length) evalOpen = true;
    } else if (after === 'source' || after === '.') evalOpen = true;
  }
  if (open || evalOpen) {
    const t = rest.findIndex((x) => !/^-[LPe@]+$/.test(x) && x !== '--');
    // `$HOME/…` resolves as a literal cd's operand does; `$PWD/…` is relative to the directory (`$PWD/x` is `x`).
    const rel = t >= 0 && !/^(?:\/|~|-$|\$HOME(?:\/|$)|\$\{HOME\}(?:\/|$))/.test(rest[t]);
    // An operand that is an existing file is no directory a cd reaches (`$PY /abs/script.py`), unless the string
    // names that file again (it may replace it first: `rm F; ln -s /dev F; $G F`).
    let file = false;
    if (t >= 0 && rest[t].startsWith('/') && heads.once(rest[t]) && (heads.stats = (heads.stats || 0) + 1) <= 64) {
      // At most 64 per string (each costs a filesystem call: 2.6 ms on a Windows drive); past that, a directory.
      try { file = !fs.statSync(rest[t]).isDirectory(); } catch { file = false; }
    }
    if (!file) push(rel ? ['cd', ...rest.slice(0, t), '$(…)'] : ['cd', ...rest], 0);
    // An open value may carry its own cd and operand, whatever the use writes after it (`G=$(echo cd /dev); $G`,
    // `G=$(echo 'eval cd /dev #'); $G /`): its directory is known only at run time.
    push(['cd', '$(…)'], 0);
    if (!rest.length) push(['popd'], 0);
  }
  const n = 1 + strip(rest);
  const U = new Set(c.unknown || []);
  if (CD_HEADS.has(c.words[n])) push(c.words.slice(n), -n);
  else if (depth === 0 && U.has(n)) after.add(n);   // the head may expand to nothing (`X=; Y=cd; $X $Y /dev`)
  // SCAN AFTER THE HEAD: the run-time words from a start, one by one, each read as a head over the rest of the command
  // (its values, open readings, an eval / trap after it; charged to the scan budget). `builtin` / `command` / `--` /
  // `-p` pass on; a literal cd is a reading and ends the scan; a literal word is the command and ends it. Each word is
  // read once (a recursion per word grew quadratically, and a depth limit read a weaker cd). Past 256 run-time words
  // in a row the string is refused (scan budget).
  const S = new Set(c.subst || []);
  const done = new Set();
  for (const start of after) {
    for (let k = start, steps = 0; k < c.words.length; k++) {
      if (done.has(k)) break;
      done.add(k);
      const w = c.words[k];
      if (CD_HEADS.has(w)) {
        let e = k + 1;
        while (e < c.words.length && (/^-[LPe@]+$/.test(c.words[e]))) e++;
        if (c.words[e] === '--') e++;
        push(c.words.slice(k, e + 1), -k);
        break;
      }
      if (!U.has(k) && (w === 'builtin' || w === 'command' || w === '--' || /^-p+$/.test(w))) continue;
      if (!U.has(k)) break;
      if (++steps > 256) throw Object.assign(new Error('run-time words in a row'), { headBudget: true });
      const win = [];
      const wu = [];
      const ws = [];
      heads.spend(c.words.length - k);
      for (let j = k; j < c.words.length; j++) {
        win.push(c.words[j]);
        if (U.has(j)) wu.push(j - k);
        if (S.has(j)) ws.push(j - k);
      }
      for (const r of cdReadingsOf({ words: win, unknown: wu, subst: ws }, heads, 1)) push(r.words, r.shift - k);
    }
  }
  return [...out.values()];
}
const JOIN_CAP = 64;
const READING_WORK = 20000;
// PATH WORK: once a head's readings are in, every literal cd and join walks all of the scope's directories, which a head
// may have filled with long paths (63 directories of 25 KB, then 3,000 `cd .`, took 7.9 s where the pre-change library
// took 31 ms). The characters walked are summed over the string; past this the command is refused.
const PATH_WORK = 32e6;
function commandCwds(commands, cwd, home, physicalHint = false, cdpath = [], capped = null, heads = null) {
  const at = new Map();
  const prev = new Map();
  const base = new Map();
  const lookup = (s) => {
    for (let k = s; ; k = k.slice(0, k.lastIndexOf('.'))) {
      if (at.has(k)) return at.get(k);
      if (!k.includes('.')) return [cwd];
    }
  };
  // `prev` gains `dirs`; a new array only when it grows (a fixpoint key holds the array's identity). Past JOIN_CAP the
  // scope is capped (refused), as a join past it is.
  const unionPrev = (sc, dirs) => unionInto(prev, sc, dirs);
  const unionInto = (mp, sc, dirs) => {
    const had = mp.get(sc);
    const u = new Set(had);
    for (const d of dirs) u.add(d);
    if (u.size === had.length) return;
    if ([...u].filter((d) => d !== null).length > JOIN_CAP) {
      if (capped) capped.add(sc);
      if (heads && heads.capped) heads.capped.add(sc);
      mp.set(sc, [...new Set([...had, null])]);
      return;
    }
    mp.set(sc, [...u]);
  };
  let work = 0;
  let pathWork = 0;
  // Charged once a head is read (a string with no head read keeps the literal model as it was); true when spent.
  const charge = (sc, dirs, extra) => {
    if (!heads || !heads.read) return false;
    for (const d of dirs) pathWork += (d === null ? 0 : d.length) + extra;
    if (pathWork <= PATH_WORK) return false;
    heads.capped.add(sc);
    if (capped) capped.add(sc);
    return true;
  };
  const refused = () => heads && heads.capped && heads.capped.size;
  // The bound on physical resolutions, armed once a head's readings are in (cdTargets).
  const rp = {};
  rp.limit = Infinity;
  rp.components = Infinity;
  rp.over = false;
  // FIXPOINTS: readings only add directories, so readings that left a scope's state unchanged leave it unchanged
  // again (`$G; $G; …` with one open value at 4,000 uses spent the budget re-deriving the same set).
  // The key is the identity of the scope's state arrays (never changed in place) and the readings as JSON: constant
  // work per use, and injective (a key joined from directory names collided on a name holding the joiner, and cost
  // its length at every use).
  const fixed = new Set();
  const ids = new WeakMap();
  let nextId = 1;
  const sig = (xs) => { if (!xs) return 0; if (!ids.has(xs)) ids.set(xs, nextId++); return ids.get(xs); };
  // A readings list's content as an id, serialised once per list (lists are memoised per command), so uses that
  // read alike share it without serialising long words at every use.
  const readingIds = new WeakMap();
  const readingKeys = new Map();
  const readingsId = (rs) => {
    if (!readingIds.has(rs)) {
      const k = JSON.stringify(rs.map((r) => [r.words, r.shift]));
      if (!readingKeys.has(k)) readingKeys.set(k, readingKeys.size + 1);
      readingIds.set(rs, readingKeys.get(k));
    }
    return readingIds.get(rs);
  };
  const step = (c) => {
    const sc = c.scope || '0';
    // Once the reading cap has fired, the command is refused (deny check) or unanalysed (worktree): stop reading (and
    // walking: cdStep returns at once too).
    if (refused()) return cdStep(c);
    let readings;
    // A failure here must not read as allow (the deny check's catch allows a string without a device hint):
    // it is recorded and the caller fails closed.
    try { readings = cdReadings(c, heads); } catch (err) { if (!err.headBudget) heads.failed = err; heads.capped.add(sc); if (capped) capped.add(sc); return cdStep(c); }
    if (!readings || !readings.length) return cdStep(c);
    // More distinct landings than the cap for one head is past what the hook follows (each use walks them all).
    if (readings.length > JOIN_CAP) { heads.capped.add(sc); if (capped) capped.add(sc); return cdStep(c); }
    // Keyed by the state, not the scope: a subshell's first use sees its parent's state (`( $G ); ( $G ); …`).
    const fx = JSON.stringify([c.alt ? 1 : 0, c.unresolvedAt === undefined ? null : c.unresolvedAt, sig(lookup(sc)),
      sig(prev.get(sc)), sig(base.get(sc)), readingsId(readings)]);
    // A command whose literal word 0 is a cd (`{c'd',} X`, `cd$(true) X`) was walked at every use before the change (one
    // physical resolution per directory): no fixpoint skip for it, so each use does that walk again, charged to the
    // work budget and the resolution bound (both refuse past them). Skipping it judged a string in 0.3 s that the
    // pre-change hook ran past its 5 s timeout on, which blocks.
    if (fixed.has(fx) && !CD_HEADS.has(c.words[0])) {
      const same = lookup(sc);
      at.set(sc, same);
      if (c.alt && prev.has(sc)) unionPrev(sc, same);
      if (!c.alt && base.has(sc)) unionInto(base, sc, same);
      return lookup(sc);
    }
    // WORK BUDGET: readings times directories, summed over the string (64 readings x 64 directories at every use
    // stayed under both caps and took seconds). A fixpoint costs nothing.
    work += readings.length * Math.max(1, lookup(sc).length) * (1 + cdpath.length);   // each CDPATH entry is a cd more
    if (work > READING_WORK) { heads.capped.add(sc); if (capped) capped.add(sc); return cdStep(c); }
    // A head's readings enter this string's directories: from here a literal cd or a join that passes the cap refuses
    // too (HEAD_READ below), as the head may be what filled them, and physical resolution is bounded (cdTargets) —
    // armed before the readings run (one use of 64 readings x 64 directories made 4,032 unbounded resolutions).
    heads.read = true;
    if (rp.limit === Infinity) { rp.limit = 256; rp.components = 1000; }
    const before = lookup(sc);
    const snap = { at: at.get(sc), prev: prev.get(sc), base: base.get(sc), hadAt: at.has(sc), hadPrev: prev.has(sc), hadBase: base.has(sc) };
    const ats = new Set(before);
    const prevs = new Set(snap.hadPrev ? snap.prev : before);
    const real = (set) => [...set].filter((d) => d !== null).length;
    for (const r of readings) {
      if (real(ats) > JOIN_CAP) break;
      const u = c.unresolvedAt === undefined ? undefined : c.unresolvedAt + r.shift;
      for (const d of cdStep({ ...c, words: r.words, unresolvedAt: u })) ats.add(d);
      for (const d of prev.get(sc) || []) prevs.add(d);
      for (const [mp, key] of [[at, 'At'], [prev, 'Prev'], [base, 'Base']]) {
        if (snap[`had${key}`]) mp.set(sc, snap[key.toLowerCase()]); else mp.delete(sc);
      }
    }
    // BASE (where a brace alternative of the same command starts): absent stays absent, as without the head (the
    // alternative then starts from the current directories, which hold `before`); one it had gains `before` (setting
    // it to `before` dropped what the fallback keeps: `G=cd; $G .; {c'd',} /; {c'd',} dev; tee sda`).
    if (!c.alt && snap.hadBase) unionInto(base, sc, before);
    // READING CAP. Each reading branches from every candidate, so N readings repeated grow N-fold per command
    // (`G='cd a'; G='cd b'; $G; $G; …`). Past JOIN_CAP the scope keeps the directories it had plus an unknown
    // one, and the scope is reported in `capped` and in `heads.capped`: the deny check refuses the command
    // and the worktree write analyser fails its analysis (both deny; the extractor's fail-closed contract).
    if (real(ats) > JOIN_CAP || real(prevs) > JOIN_CAP) {
      if (capped) capped.add(sc);
      if (heads.capped) heads.capped.add(sc);
    }
    const prevStart = new Set(snap.hadPrev ? snap.prev : before);
    // PREV (the directory `cd -` / `popd` return to). Absent before stays absent, as without the head: `cd -` then falls
    // back to the current directories, which hold `before` (setting it to `before` dropped a brace alternative's
    // directories that the fallback keeps: `{c'd',} /dev; {c'd',} /tmp; cd -; tee sda`). A brace alternative (`alt`)
    // keeps the `prev` it had, as cdStep's does, plus where it left from.
    // `still`: a fixpoint, whose exit keeps the very arrays it started from (the next use meets the same key).
    const setPrev = (still) => {
      if (c.alt) {
        if (snap.hadPrev) { prev.set(sc, snap.prev); unionPrev(sc, before); } else prev.delete(sc);
      } else if (!snap.hadPrev) prev.delete(sc);
      else if (still) prev.set(sc, snap.prev);
      else prev.set(sc, real(prevs) > JOIN_CAP ? [...new Set([...snap.prev, null])] : [...prevs]);
    };
    if (real(ats) <= JOIN_CAP && real(prevs) <= JOIN_CAP && ats.size === new Set(before).size && prevs.size === prevStart.size) {
      // A fixpoint keeps the very arrays it started from, so the next use meets the same key.
      fixed.add(fx);
      at.set(sc, before);
      setPrev(true);
      return lookup(sc);
    }
    at.set(sc, real(ats) > JOIN_CAP ? [...new Set([...before, null])] : [...ats]);
    setPrev(false);
    // As a literal cd does, the command reports the directories after it (old and new): a redirect-only command
    // after it (`$G /dev; >sda`) is judged over the directories commands report.
    return lookup(sc);
  };
  const cdStep = (c) => {
    const sc = c.scope || '0';
    // Refused already (a cap or budget above): the directories no longer decide anything.
    if (refused()) return c.join !== undefined ? undefined : lookup(sc);
    if (c.join !== undefined) {
      const own = lookup(sc);
      if (charge(sc, own, 64) || c.join.some((f) => charge(sc, lookup(f), 64))) return undefined;
      const u = new Set(own);
      for (const f of c.join) for (const d of lookup(f)) u.add(d);
      if (u.size > JOIN_CAP && capped) capped.add(sc);
      at.set(sc, u.size > JOIN_CAP ? [...new Set([...own, null])] : [...u]);
      if (c.join.some((f) => prev.has(f))) {
        const pown = prev.get(sc) || own;
        const pu = new Set(pown);
        for (const f of c.join) for (const d of prev.get(f) || []) pu.add(d);
        if (pu.size > JOIN_CAP && capped) capped.add(sc);
        prev.set(sc, pu.size > JOIN_CAP ? [...new Set([...pown, null])] : [...pu]);
      }
      return undefined;
    }
    const head = c.words[0];
    if (head !== 'cd' && head !== 'pushd' && head !== 'popd') return lookup(sc);
    let i = 1;
    let mode = null;
    while (i < c.words.length && /^-[LPe@]+$/.test(c.words[i])) {
      const o = c.words[i];
      const last = Math.max(o.lastIndexOf('L'), o.lastIndexOf('P'));
      if (last > 0) mode = o[last];
      i++;
    }
    if (c.words[i] === '--') i++;
    let t = c.words[i];
    if (head === 'popd' || (head === 'pushd' && t === undefined)) t = '-';
    if (t === undefined) t = home;
    if (t === '-') {
      if (!c.alt) { const cur = lookup(sc); at.set(sc, prev.get(sc) || cur); prev.set(sc, cur); }
      return lookup(sc);
    }
    const exp = expandHome(t, home);
    const unknown = /[$`]/.test(exp) || exp === '' || /^~-(?:\/|$)/.test(exp) || (c.unresolvedAt !== undefined && i >= c.unresolvedAt);
    if (!c.alt) { base.set(sc, lookup(sc)); prev.set(sc, base.get(sc)); at.set(sc, [...base.get(sc)]); }
    // An alternative that runs sets OLDPWD to where it left from: once a head is read (without one, the literal model
    // as it was).
    else if (heads && heads.read && prev.has(sc)) unionPrev(sc, lookup(sc));
    const viaCdpath = cdpath.length && !unknown && !path.isAbsolute(exp) && !/^\.\.?(?:\/|$)/.test(exp);
    // Each directory is walked once, and once per CDPATH entry more.
    if (charge(sc, base.get(sc) || lookup(sc), (exp.length + 64) * (1 + (viaCdpath ? cdpath.length : 0)))) {
      at.set(sc, [...new Set([...(base.get(sc) || lookup(sc)).slice(0, 1), null])]);
      return lookup(sc);
    }
    // A brace alternative starts where its command did (`base`); once a head is read, from the current directories too
    // (a stale `base` dropped them: `cd /tmp; G=cd; $G .; {c'd',} /; {c'd',} dev; tee sda`).
    const from = c.alt && heads && heads.read && base.has(sc) ? [...new Set([...base.get(sc), ...lookup(sc)])] : (base.get(sc) || lookup(sc));
    const next = from.flatMap((d) => (unknown || (d === null && !path.isAbsolute(exp)) ? [null]
      : cdTargets(d, exp, mode, physicalHint, rp).concat(viaCdpath ? cdpath.flatMap((e) => (e === null || (d === null && !path.isAbsolute(e)) ? [null]
        : cdTargets(e === '' ? d : path.resolve(d, e), exp, mode, physicalHint, rp))) : [])));
    at.set(sc, [...new Set([...(at.get(sc) || []), ...next])]);
    if (rp.over && heads) {
      rp.over = false;
      heads.capped.add(sc);
      if (capped) capped.add(sc);
    }
    // HEAD_READ: once a head's readings are in, a literal cd past JOIN_CAP is capped (a head's 63 directories then
    // doubled at every relative cd: 15 cds took 9.7 s). A string with no head read keeps the literal model as it was.
    if (heads && heads.read && lookup(sc).filter((d) => d !== null).length > JOIN_CAP) {
      heads.capped.add(sc);
      if (capped) capped.add(sc);
      at.set(sc, [...new Set([...(base.get(sc) || lookup(sc).slice(0, 1)), null])]);
    }
    return lookup(sc);
  };
  return commands.map(step);
}

function headCapReason() {
  return wrap(`Deny-rule guard: the command words completed at run time here (\`$NAME …\`) may each be a cd, and together ` +
    `they give more than ${JOIN_CAP} directories the later commands may run in (or more readings or text than the hook follows), ` +
    'so a device write there could not be checked (accident tripwire).\nWrite the cd out literally, or ask the operator to run it with `! <command>`.');
}

function ddReason(c, hit) {
  return wrap(`Deny-rule guard: \`${clip(oneLine(c.words.join(' ')), 60)}\` writes to \`${clip(hit.target, 40)}\`, which ${hit.why}` +
    `${c.via.length ? ` (reached via ${c.via.join(' > ')})` : ''}.\n` +
    'dd may not write a device from this session (accident tripwire). If the operator needs this run, they can run it themselves with `! <command>`.');
}

function deviceReason(hit) {
  const c = hit.cmd;
  return wrap(`Deny-rule guard: \`${clip(oneLine(c.words.join(' ')), 60)}\` writes to \`${clip(hit.target, 40)}\`, which ${hit.why}` +
    `${c.via.length ? ` (reached via ${c.via.join(' > ')})` : ''}.\n` +
    'No command may write a device from this session (accident tripwire). If the operator needs this run, they can run it themselves with `! <command>`.');
}

const clip = (s, n) => (s.length > n ? `${s.slice(0, n - 1)}…` : s);
const oneLine = (s) => s.replace(/\s+/g, ' ').trim();

// Wrap prose to 76 columns (the renderer's content width); a `code span` never breaks.
function wrap(text) {
  const out = [];
  for (const para of text.split('\n')) {
    let line = '';
    const words = para.replace(/`[^`]*`/g, (m) => m.replace(/ /g, '\u0001')).split(' ').map((w) => w.replace(/\u0001/g, ' '));
    for (const word of words) {
      if (line && line.length + 1 + word.length > 76) { out.push(line); line = word; }
      else line = line ? `${line} ${word}` : word;
    }
    out.push(line);
  }
  return out.join('\n');
}

const DEVICE_HINT_RE = /\bdd\b|\/dev\b|\bwsl(?:\.exe)?\b|\b(?:mknod|wipefs|blkdiscard|[sg]?fdisk|sgdisk|parted|mkswap|mkfs|mke2fs|cryptsetup|badblocks|shred|ddrescue)\b/;
const WHY = "Claude Code's own matcher does not look inside bash -c / sh -c / eval bodies (nor, before CC 2.1.319, past a PATH= prefix), so this hook re-applies the live deny list there.";

function ruleReason(hit, cand, via, file) {
  const route = via.length ? ` (reached via ${via.join(' > ')})` : '';
  const why = via.length ? WHY : 'This hook applies the live deny list before Claude Code\'s own matcher does.';
  return wrap(`Deny-rule guard: \`${hit.raw}\` matches \`${clip(oneLine(cand), 60)}\`${route}.\n` +
    `${why} The rule comes from ${file}.\n` +
    'If the operator needs this run, they can run it themselves with `! <command>`.');
}

function opaqueReason(o, n, files) {
  const route = o.via.length ? o.via.join(' > ') : 'wrapped';
  const where = files.length === 1 ? files[0] : `${files.length} settings files`;
  if (o.reason === 'step budget') {
    return wrap(`Deny-rule guard: this command takes more steps to read than the extractor allows, so what it runs ` +
      `could not all be checked against the live deny list (${n} Bash rule${n === 1 ? '' : 's'} in ${where}).\n` +
      'Split the call into smaller commands, or ask the operator to run it with `! <command>`.');
  }
  return wrap(`Deny-rule guard: the ${route} body here is built at runtime ` +
    `(\`${clip(oneLine(o.text), 50)}\`), so it cannot be checked against the live deny list ` +
    `(${n} Bash rule${n === 1 ? '' : 's'} in ${where}).\n` +
    'Write the inner command out literally, or ask the operator to run it with `! <command>`.');
}

function unknownArgReason(raw, c, file) {
  const at = c.unresolvedAt;
  const shown = c.words.slice(0, at).concat(c.words[at] === '' ? '$(…)' : c.words[at]).join(' ');
  return wrap(`Deny-rule guard: in the ${c.via.length ? c.via.join(' > ') : 'wrapped'} body, ` +
    `\`${clip(oneLine(shown), 50)}\` passes a value known only at runtime where \`${raw}\` could match, ` +
    `so it cannot be checked against the live deny list (${file}).\n` +
    'Write the value out literally, or ask the operator to run it with `! <command>`.');
}

function unreadableReason(file, err) {
  return wrap(`Deny-rule guard: the live deny list could not be read (${file}: ${clip(oneLine(String(err && err.message || err)), 100)}), ` +
    'and this command wraps another (bash -c / eval / xargs / find -exec / PATH=), which Claude Code\'s own ' +
    'matcher does not unwrap (PATH= only before CC 2.1.319).\nFails closed until the file is readable; unwrapped commands are unaffected.');
}

function internalReason(err) {
  return wrap(`Deny-rule guard: internal error (${clip(oneLine(String(err && err.message || err)), 100)}) ` +
    'while checking a command that wraps another (bash -c / eval / xargs / PATH=).\n' +
    'Fails closed; rewrite the command without the wrapper, or report the error.');
}

// null when the command may run; otherwise { code, reason }. Never throws. `cwd` is the
// PreToolUse payload's cwd (it can name a lane whose settings CC is reading; see header).
function evaluate(command, env = process.env, cwd = undefined) {
  linkCache = new Map();
  resolveCache = new WeakMap();
  globCache = new WeakMap();
  aliasSteps = 0;
  targetMeter = null;
  try {
    const ex = extractCommands(command, { provenance: true, wrapperForms: true });
    // PROVENANCE: an empty command word runs nothing, so it is no command. Such a record is its string's last: no index moves.
    ex.commands = ex.commands.filter((c) => !c.noRun);
    const scoped = SCOPE_MARKERS.some((m) => ex.markers.has(m));
    const home = env.HOME || os.homedir();
    const cdpath = [];
    for (const m of command.matchAll(/(?:^|[\s;&|({])(?:export\s+|local\s+|declare\s+(?:-\w+\s+)?)?CDPATH=("[^"]*"|'[^']*'|[^\s;&|)]*)/g)) {
      const val = m[1].replace(/^(["'])(.*)\1$/, '$2');
      for (const e of val.split(':')) cdpath.push(/[$`]/.test(e) ? null : expandHome(e, home));
    }
    if (env.CDPATH) for (const e of String(env.CDPATH).split(':')) cdpath.push(expandHome(e, home));
    // DIRECTORY JOINS ride the sequence as entries of no words, in place, through braceVariants and
    // commandCwds, then leave both lists together.
    const all = braceVariants(withJoins(ex.commands, ex.joins));
    // RUN-TIME HEADS fail closed: an error in them refuses (the catch below would allow a string without a
    // device hint).
    let heads;
    try { heads = headValues(command, ex.commands); } catch (err) {
      if (err.headBudget) return { code: 'device-write', reason: headCapReason() };
      return { code: 'internal-error', reason: internalReason(err) };
    }
    // A join past JOIN_CAP keeps the scope's own directories plus an unknown one, dropping the joined body's: after
    // a head's readings filled the scope that drops what the head did not (`$G` of 61 values, then `source … <<<
    // 'cd /dev'; tee sda`), so it refuses then. A string with no head read keeps the join model as it was.
    const joinCapped = new Set();
    const allCwds = commandCwds(all, cwd || process.cwd(), home, PHYSICAL_HINT_RE.test(command), cdpath, joinCapped, heads);
    if (heads.failed) return { code: 'internal-error', reason: internalReason(heads.failed) };
    if (heads.capped.size || (heads.read && joinCapped.size)) return { code: 'device-write', reason: headCapReason() };
    const keep = all.map((c) => c.join === undefined);
    const dex = { ...ex, commands: all.filter((_, k) => keep[k]) };
    const cwds = allCwds.filter((_, k) => keep[k]);
    // TARGET WORK (ddTargetVerdict): metered from here to the device verdict below once a head is read.
    if (heads.read) targetMeter = { n: 0, over: false };
    const here = String(env.WSL_DISTRO_NAME || '').toLowerCase();
    const foreignOf = (via) => via.some((v) => {
      const m = /^wsl -d (.*?)(?: \(stdin shell\))?$/.exec(v);
      return Boolean(m) && (m[1] === '' || m[1] === '(system)' || /[$`]/.test(m[1]) || m[1].toLowerCase() !== here);
    });
    // Twice: a glob in a link's name or source matches the links the first pass found.
    const aliases = (cs, ds) => {
      const first = deviceAliases(cs, ds, home);
      return first.size ? deviceAliases(cs, ds, home, first) : first;
    };
    let created = aliases(dex.commands, cwds);
    // A chdir wrapper's reading (`reading`, shell-commands.js) only adds records, but a name it adds can change
    // what a glob matches here (`mv a* out`: several sources, no alias at out), so the map without its records
    // stands too: every link either map holds is judged.
    if (dex.commands.some((c) => c.reading)) {
      const plain = dex.commands.flatMap((c, k) => (c.reading ? [] : [k]));
      const base = aliases(plain.map((k) => dex.commands[k]), plain.map((k) => cwds[k]));
      for (const [k, v] of base) { if (created.has(k)) for (const x of v) created.get(k).add(x); else created.set(k, v); }
      if (base.over && !created.over) created.over = base.over;
    }
    const vo = { created, foreignOf, assigned: literalAssignments(command) };
    for (let k = 0; k < dex.commands.length; k++) {
      const hit = ddDeviceWrite(dex.commands[k], cwds[k], home, { created: vo.created, foreign: foreignOf(dex.commands[k].via) });
      if (hit) return { code: 'dd-device', reason: ddReason(dex.commands[k], hit) };
    }
    if (/\bdd\b/.test(command) && RUNTIME_CODE_RE.test(command)) {
      return { code: 'dd-device', reason: ddReason({ words: ['dd'], via: [] }, { target: '(generated code)', why: 'is in shell code read from a process substitution or here-string, which the hook cannot resolve' }) };
    }
    const ddK = dex.commands.findIndex((c) => ddStart(c.words) > 0);
    const maybeK = ddK >= 0 ? ddK : dex.commands.findIndex((c) => ddStart(c.words) === 0);
    if (maybeK >= 0) {
      const hit = ddInheritedWrite(ex.redirects || [], [...new Set(cwds.flat())], home, ddK >= 0, definedFunctions(command), vo);
      if (hit) return { code: 'dd-device', reason: ddReason(dex.commands[maybeK], hit) };
    }
    const dev = otherDeviceWrite(dex, cwds, home, vo, cwd || process.cwd())
      || (EXTGLOB_ON_RE.test(command) ? extglobWrite(command, cwds, home, vo) : null);
    // A meter past its budget returned no verdict for the targets after it: refused (fail closed).
    const overTargets = Boolean(targetMeter && targetMeter.over);
    targetMeter = null;
    if (overTargets) return { code: 'device-write', reason: headCapReason() };
    if (dev) return { code: 'device-write', reason: deviceReason(dev) };
    const rules = [];
    for (const src of resolveSettingsSources(env, cwd)) {
      let got;
      try {
        if (src.error) throw src.error;
        got = loadBashDenyRules(src.file, src.optional);
      } catch (err) {
        if (scoped) return { code: 'settings-unreadable', reason: unreadableReason(realOrSame(src.file), err) };
        continue;
      }
      if (!got.length) continue;
      const file = realOrSame(src.file);
      for (const r of got) rules.push({ ...r, file });
    }
    if (!rules.length) return null;
    for (const c of ex.commands) {
      const cand = c.words.join(' ');
      for (const r of rules) {
        if (matchRule(r.rule, cand)) {
          return { code: 'rule', rule: r.raw, reason: ruleReason(r, cand, c.via, r.file) };
        }
      }
    }
    // WRAPPER RULES: a rule naming the wrapper itself, against the command as written from each wrapper on.
    const leads = ex.wrapped.length ? rules.map((r) => ruleLead(r.rule)) : [];
    for (const w of ex.wrapped) {
      for (const at of w.at) {
        const named = rules.filter((_, k) => w.words[at].startsWith(leads[k]));
        if (!named.length) continue;
        const cand = w.words.slice(at).join(' ');
        const r = named.find((x) => matchRule(x.rule, cand));
        if (r) return { code: 'rule', rule: r.raw, reason: ruleReason(r, cand, w.via, r.file) };
      }
    }
    for (const c of ex.commands) {
      if (c.unresolvedAt === undefined) continue;
      const prefix = c.words.slice(0, c.unresolvedAt).join(' ');
      for (const r of rules) {
        if (couldMatch(r.rule, prefix)) {
          return { code: 'arg-undeterminable', rule: r.raw, reason: unknownArgReason(r.raw, c, r.file) };
        }
      }
    }
    if (ex.opaque.length) {
      const files = [...new Set(rules.map((r) => r.file))];
      // The step budget's entry comes last, and it is the one that says why the rest was not read.
      const o = ex.opaque.find((x) => x.reason === 'step budget') || ex.opaque[0];
      return { code: 'body-undeterminable', reason: opaqueReason(o, rules.length, files) };
    }
    return null;
  } catch (err) {
    // TARGET WORK past its budget (ddTargetVerdict) refuses, whatever the string holds.
    if (err && err.targetBudget) return { code: 'device-write', reason: headCapReason() };
    // A `dd` word, a /dev path, wsl or a disk tool also fails closed: the device clauses are always
    // on, so a crash must not read as safe.
    return WRAP_HINT_RE.test(String(command)) || DEVICE_HINT_RE.test(String(command)) ? { code: 'internal-error', reason: internalReason(err) } : null;
  } finally {
    targetMeter = null;
  }
}

// commandCwds is also the worktree Bash guard's cd model (dhx/lib/worktree-write-targets.js).
// getopt / GRAMMAR / landings / optVal / hasOpt are also read by worktree-write-targets.js (the cp,
// ln, mv, link and rsync argv grammars), so the two judges parse those commands the same way.
module.exports = { parseRule, matchRule, wildcardRegex, literalHead, couldMatch, loadBashDenyRules, resolveSettingsPath, resolveSettingsSources, evaluate, commandCwds, headValues,
  getopt, GRAMMAR, landings, optVal, hasOpt };
