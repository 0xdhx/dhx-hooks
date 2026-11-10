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
// the git guard); a `cd` whose target is known only at runtime makes that directory unknown, and a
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
const { extractCommands } = require('./shell-commands.js');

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
function cdTargets(d, exp, mode, physicalHint) {
  const raw = path.isAbsolute(exp) ? exp : `${d}/${exp}`;
  if (throughPerProcess(raw)) return [null];
  const logical = path.isAbsolute(exp) || !DOTDOT_RE.test(d) ? path.resolve(d, exp) : raw;
  if (!DOTDOT_RE.test(exp) || mode === 'L' || (mode !== 'P' && !physicalHint)) return [logical];
  let physical;
  try { physical = fs.realpathSync.native(raw); } catch { physical = raw; }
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
function ddTargetVerdict(v, unknown, cwd, home, opts = {}) {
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
      for (const d of ds) for (const full of names(ops[0].v, d)) made.push({ full, to: mark });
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
function braceSeq(a, b, step) {
  const n = Math.abs(Number(step) || 1);
  const num = /^-?\d+$/.test(a) && /^-?\d+$/.test(b);
  if (!num && !(/^[A-Za-z]$/.test(a) && /^[A-Za-z]$/.test(b))) return null;
  const [x, y] = num ? [Number(a), Number(b)] : [a.charCodeAt(0), b.charCodeAt(0)];
  if (Math.abs(y - x) / n >= EXPAND_LIMIT) return undefined;
  const width = num && /^-?0\d/.test(a) || /^-?0\d/.test(b) ? Math.max(a.length, b.length) : 0;
  const out = [];
  for (let v = x; x <= y ? v <= y : v >= y; v += x <= y ? n : -n) {
    out.push(num ? (width ? `${v < 0 ? '-' : ''}${String(Math.abs(v)).padStart(width - (v < 0 ? 1 : 0), '0')}` : String(v)) : String.fromCharCode(v));
  }
  return out;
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
        try { for (const e of fs.readdirSync(dir)) names.add(e); } catch { /* unreadable or absent: no real entries, as in bash */ }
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
const JOIN_CAP = 64;
function commandCwds(commands, cwd, home, physicalHint = false, cdpath = [], capped = null) {
  const at = new Map();
  const prev = new Map();
  const base = new Map();
  const lookup = (s) => {
    for (let k = s; ; k = k.slice(0, k.lastIndexOf('.'))) {
      if (at.has(k)) return at.get(k);
      if (!k.includes('.')) return [cwd];
    }
  };
  return commands.map((c) => {
    const sc = c.scope || '0';
    if (c.join !== undefined) {
      const own = lookup(sc);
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
    const viaCdpath = cdpath.length && !unknown && !path.isAbsolute(exp) && !/^\.\.?(?:\/|$)/.test(exp);
    const next = (base.get(sc) || lookup(sc)).flatMap((d) => (unknown || (d === null && !path.isAbsolute(exp)) ? [null]
      : cdTargets(d, exp, mode, physicalHint).concat(viaCdpath ? cdpath.flatMap((e) => (e === null || (d === null && !path.isAbsolute(e)) ? [null]
        : cdTargets(e === '' ? d : path.resolve(d, e), exp, mode, physicalHint))) : [])));
    at.set(sc, [...new Set([...(at.get(sc) || []), ...next])]);
    return lookup(sc);
  });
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
  try {
    const ex = extractCommands(command, { provenance: true });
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
    const allCwds = commandCwds(all, cwd || process.cwd(), home, PHYSICAL_HINT_RE.test(command), cdpath);
    const keep = all.map((c) => c.join === undefined);
    const dex = { ...ex, commands: all.filter((_, k) => keep[k]) };
    const cwds = allCwds.filter((_, k) => keep[k]);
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
    // A `dd` word, a /dev path, wsl or a disk tool also fails closed: the device clauses are always
    // on, so a crash must not read as safe.
    return WRAP_HINT_RE.test(String(command)) || DEVICE_HINT_RE.test(String(command)) ? { code: 'internal-error', reason: internalReason(err) } : null;
  }
}

// commandCwds is also the worktree Bash guard's cd model (dhx/lib/worktree-write-targets.js).
// getopt / GRAMMAR / landings / optVal / hasOpt are also read by worktree-write-targets.js (the cp,
// ln, mv, link and rsync argv grammars), so the two judges parse those commands the same way.
module.exports = { parseRule, matchRule, wildcardRegex, literalHead, couldMatch, loadBashDenyRules, resolveSettingsPath, resolveSettingsSources, evaluate, commandCwds,
  getopt, GRAMMAR, landings, optVal, hasOpt };
