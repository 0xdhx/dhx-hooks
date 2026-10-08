// deny-rules.js — re-apply the LIVE `Bash(...)` deny rules to every command a Bash call will
// execute, including the ones Claude Code's own matcher never sees.
//
// WHY: CC's deny matcher tests each parsed subcommand's text, but never unwraps bash -c /
// sh -c / eval strings and does not strip a `PATH=` prefix (HP-060; hooks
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
// (`dd … | tr … > "/tmp/seg.$k"` runs: 2 such corpus calls). Residual: a write by ANOTHER command
// (`dd … | tee /dev/sdX`, `echo > /dev/sdX`) — `.planning/backlog/2026-10-07-device-writes-by-redirection-or-tee-are-unguarded.md`.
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
const DD_INHERITED_FD_RE = /^\/(?:dev|proc\/(?:self|thread-self|\d+))\/fd\/\d+$/;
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
function cdTargets(d, exp, mode, physicalHint) {
  const raw = path.isAbsolute(exp) ? exp : `${d}/${exp}`;
  if (throughPerProcess(raw)) return [null];
  const logical = path.resolve(d, exp);
  if (!DOTDOT_RE.test(exp) || mode === 'L' || (mode !== 'P' && !physicalHint)) return [logical];
  let physical;
  try { physical = physicalPath(raw); } catch { physical = null; }
  return mode === 'P' ? [physical] : [logical, physical];
}

// Why a dd output target is refused (see header), or null when it may be written.
function ddTargetVerdict(v, unknown, cwd, home) {
  // Empty = a top-level `$( )` the extractor resolved to nothing (a literal `of=` only fails).
  // A brace list (`/dev/{null,sda}`) is several words to bash, and dd writes the LAST `of=`.
  // `{}` is filled in by find -exec / xargs -I / parallel.
  if (unknown || /[$`]/.test(v) || v === '' || /\{[^}]*,[^}]*\}/.test(v) || v.includes('{}') || /^~[^/]/.test(v)) return 'is known only at runtime';
  const exp = v === '~' ? home : v.startsWith('~/') ? home + v.slice(1) : v;
  // `cwd` null = the shell cd'd somewhere known only at runtime.
  if (cwd === null && !path.isAbsolute(exp)) return 'is relative to a directory known only at runtime';
  const raw = path.isAbsolute(exp) ? exp : `${cwd || process.cwd()}/${exp}`;
  if (throughPerProcess(raw)) return 'runs through a per-process path (/dev/fd, /dev/stdout, /proc/self) the hook cannot see';
  let abs = path.resolve(raw);
  if (DOTDOT_RE.test(exp)) {
    // The kernel follows a symlink BEFORE applying the `..` after it; path.resolve does not
    // (`of=jump/../disk`, jump → elsewhere/sub: 2026-10-07 close review, round 4).
    try { abs = physicalPath(raw); } catch (err) {
      if (err.code === 'ENOTDIR') return null;
      return `cannot be checked (${err.code || err.message})`;
    }
  }
  if (DD_SAFE_RE.test(abs)) return null;
  if (DD_INHERITED_FD_RE.test(abs)) return 'is an inherited file descriptor the hook cannot see';
  let st;
  try { st = fs.statSync(abs, { throwIfNoEntry: false }); } catch (err) {
    if (err.code === 'ENOTDIR') return null;
    return `cannot be checked (${err.code || err.message})`;
  }
  if (st && (st.isBlockDevice() || st.isCharacterDevice())) return `is a ${st.isBlockDevice() ? 'block' : 'character'} device`;
  if (!st && DD_DISK_NAME_RE.test(abs)) return 'names a disk device';
  return null;
}

// Launchers that run their argument as a command but are not stripped by the extractor.
const DD_LAUNCHERS = new Set(['busybox', 'toybox', 'chroot', 'parallel', 'unbuffer', 'systemd-run', 'stdbuf', 'ionice', 'taskset', 'coreutils']);
// dd operands that never name the output: a runtime value in one of these cannot redirect it.
const DD_INPUT_KEY_RE = /^(?:if|bs|ibs|obs|cbs|skip|iseek|seek|oseek|count|conv|iflag|oflag|status)=/;
const isRuntime = (w) => /[$`]/.test(w) || w === '';

// Where a dd command's operands start: the word after `dd` (direct or behind a launcher),
// -1 when this is not a dd, 1 for a runtime-built head carrying an `of=` (it is dd-shaped), and 0
// for a runtime-built head without one (it may be dd: only its device redirections count).
function ddStart(words) {
  if (!words.length) return -1;
  if (path.basename(words[0]) === 'dd') return 1;
  if (isRuntime(words[0])) return words.some((w) => w.startsWith('of=')) ? 1 : 0;
  if (!DD_LAUNCHERS.has(path.basename(words[0]))) return -1;
  for (let i = 1; i < words.length; i++) {
    if (words[i] === '--coreutils-prog=dd' || path.basename(words[i]) === 'dd') return i + 1;
  }
  return -1;
}

// The first device-writing target of a dd command — an `of=` operand, a runtime word that could
// be one, then an output redirection: { target, why } or null (see header).
function ddDeviceWrite(c, cwds, home) {
  const start = ddStart(c.words);
  if (start < 0) return null;
  if (start > 0 && (c.via.some((v) => /^xargs\b/.test(v)) || (start > 1 && path.basename(c.words[0]) === 'parallel'))) {
    return { target: '(input)', why: 'is an operand list xargs / parallel completes at runtime (it could carry of=)' };
  }
  if (start === 0) {
    // A runtime head with no of=: refuse only an output redirection that IS a device.
    for (const v of c.out || []) {
      for (const d of cwds) {
        const why = ddTargetVerdict(v, false, d, home);
        if (why && !/runtime/.test(why)) return { target: `> ${v}`, why };
      }
    }
    return null;
  }
  for (let i = start; i < c.words.length; i++) {
    const w = c.words[i];
    if (w.startsWith('of=')) {
      const v = w.slice(3);
      for (const d of cwds) {
        const why = ddTargetVerdict(v, c.unresolvedAt !== undefined && i >= c.unresolvedAt, d, home);
        if (why) return { target: `of=${v || '$(…)'}`, why };
      }
    } else if ((isRuntime(w) || (c.unresolvedAt !== undefined && i >= c.unresolvedAt)) && !DD_INPUT_KEY_RE.test(w)) {
      return { target: w || '$(…)', why: 'is an operand known only at runtime (it could be of=)' };
    }
  }
  for (const v of c.out || []) {
    for (const d of cwds) {
      const why = ddTargetVerdict(v, false, d, home);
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
function ddInheritedWrite(redirects, cwds, home, strict, fns) {
  const onConstruct = (r) => CONSTRUCT_HEADS.has(r.head || '') || fns.has(r.head);
  for (const r of redirects) {
    if (r.dup !== undefined) {
      const m = /&(\d+)-?$/.exec(r.dup);
      if (strict && onConstruct(r) && m && Number(m[1]) > 2) return { target: r.dup, why: 'duplicates an inherited file descriptor the hook cannot see' };
      continue;
    }
    for (const d of cwds) {
      const why = ddTargetVerdict(r.target, false, d, home);
      if (why && (!/runtime/.test(why) || (strict && onConstruct(r)))) return { target: `> ${r.target || '$(…)'}`, why };
    }
  }
  return null;
}

const expandHome = (t, home) => (t === '~' ? home : t.startsWith('~/') ? home + t.slice(1)
  : t === '$HOME' || t === '${HOME}' ? home : t.startsWith('$HOME/') ? home + t.slice(5)
    : t.startsWith('${HOME}/') ? home + t.slice(7) : t);

// The directories each extracted command may run in, in order (null = known only at runtime).
// A `cd` / `pushd` / `popd` moves its own shell scope and the scopes inside it, never the enclosing
// shell; alternative forms of one `cd` leave several candidates (the git guard's model), and the
// directory before a `cd` stays one, since the `cd` may fail (2026-10-07 close review, round 2).
function commandCwds(commands, cwd, home, physicalHint = false) {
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
    const unknown = /[$`]/.test(exp) || exp === '' || /^~/.test(exp) || (c.unresolvedAt !== undefined && i >= c.unresolvedAt);
    if (!c.alt) { base.set(sc, lookup(sc)); prev.set(sc, base.get(sc)); at.set(sc, [...base.get(sc)]); }
    const next = (base.get(sc) || lookup(sc)).flatMap((d) => (unknown || (d === null && !path.isAbsolute(exp)) ? [null] : cdTargets(d, exp, mode, physicalHint)));
    at.set(sc, [...new Set([...(at.get(sc) || []), ...next])]);
    return lookup(sc);
  });
}

function ddReason(c, hit) {
  return wrap(`Deny-rule guard: \`${clip(oneLine(c.words.join(' ')), 60)}\` writes to \`${clip(hit.target, 40)}\`, which ${hit.why}` +
    `${c.via.length ? ` (reached via ${c.via.join(' > ')})` : ''}.\n` +
    'dd may not write a device from this session (accident tripwire). If the operator needs this run, they can run it themselves with `! <command>`.');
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

const WHY = "Claude Code's own matcher does not look inside bash -c / sh -c / eval bodies or past a PATH= prefix, so this hook re-applies the live deny list there.";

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
    'matcher does not unwrap.\nFails closed until the file is readable; unwrapped commands are unaffected.');
}

function internalReason(err) {
  return wrap(`Deny-rule guard: internal error (${clip(oneLine(String(err && err.message || err)), 100)}) ` +
    'while checking a command that wraps another (bash -c / eval / xargs / PATH=).\n' +
    'Fails closed; rewrite the command without the wrapper, or report the error.');
}

// null when the command may run; otherwise { code, reason }. Never throws. `cwd` is the
// PreToolUse payload's cwd (it can name a lane whose settings CC is reading; see header).
function evaluate(command, env = process.env, cwd = undefined) {
  try {
    const ex = extractCommands(command);
    const scoped = SCOPE_MARKERS.some((m) => ex.markers.has(m));
    const home = env.HOME || os.homedir();
    const cwds = commandCwds(ex.commands, cwd || process.cwd(), home, PHYSICAL_HINT_RE.test(command));
    for (let k = 0; k < ex.commands.length; k++) {
      const hit = ddDeviceWrite(ex.commands[k], cwds[k], home);
      if (hit) return { code: 'dd-device', reason: ddReason(ex.commands[k], hit) };
    }
    if (/\bdd\b/.test(command) && RUNTIME_CODE_RE.test(command)) {
      return { code: 'dd-device', reason: ddReason({ words: ['dd'], via: [] }, { target: '(generated code)', why: 'is in shell code read from a process substitution or here-string, which the hook cannot resolve' }) };
    }
    const ddK = ex.commands.findIndex((c) => ddStart(c.words) > 0);
    const maybeK = ddK >= 0 ? ddK : ex.commands.findIndex((c) => ddStart(c.words) === 0);
    if (maybeK >= 0) {
      const hit = ddInheritedWrite(ex.redirects || [], [...new Set(cwds.flat())], home, ddK >= 0, definedFunctions(command));
      if (hit) return { code: 'dd-device', reason: ddReason(ex.commands[maybeK], hit) };
    }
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
      return { code: 'body-undeterminable', reason: opaqueReason(ex.opaque[0], rules.length, files) };
    }
    return null;
  } catch (err) {
    // A `dd` word also fails closed: the dd clause is always on, so a crash must not read as safe.
    return WRAP_HINT_RE.test(String(command)) || /\bdd\b/.test(String(command)) ? { code: 'internal-error', reason: internalReason(err) } : null;
  }
}

module.exports = { parseRule, matchRule, wildcardRegex, literalHead, couldMatch, loadBashDenyRules, resolveSettingsPath, resolveSettingsSources, evaluate };
