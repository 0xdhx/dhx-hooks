#!/usr/bin/env python3
"""Build dhx/dhx-key-read-guard.js from GSD's gsd-secret-read-guard.js (1.14.0).

The source is the gsd-core fork's release TAG, not the live ~/.claude/hooks copy: the live
file moves with every /gsd:update (1.15.0 on 2026-09-29 broke the old live-file read), while
`git show <TAG>:hooks/gsd-secret-read-guard.js` with `{{GSD_VERSION}}` stamped is the exact
installed byte stream of that release (sha asserted below).

Re-sync after a GSD update: diff the new GSD guard against the vendored parser, then bump
TAG + EXPECT_SHA and re-run `python3 scripts/vendor-dhx-key-read-guard.py`; the probe
(tests/probes/probe-dhx-key-read-guard.js) must stay green. An anchor that no longer
matches exactly once aborts the build rather than guessing. Do NOT re-sync to 1.15.0 blind:
its #4639 `--env-file` exemption is exactly the door the container scan below closes.

Most replacements must match EXACTLY once (asserted), so the delta against the vendored
source stays small and auditable; the section swaps (D, E, F, I) slice between two anchors.

  --src FILE   build from FILE instead of the tag (the sha is still asserted)
  --out FILE   write to FILE instead of dhx/ — build a candidate, probe it, then mv it in
               (dhx/ hooks are live for every session the moment they are written)
"""
import argparse, hashlib, pathlib, subprocess

FORK = pathlib.Path.home() / 'repos/gsd-core-fork'
TAG = 'v1.14.0'
DST = pathlib.Path(__file__).resolve().parent.parent / 'dhx' / 'dhx-key-read-guard.js'
EXPECT_SHA = '486ca81ea2e44050'

ap = argparse.ArgumentParser()
ap.add_argument('--src')
ap.add_argument('--out')
args = ap.parse_args()
if args.src:
    src, src_name = pathlib.Path(args.src).read_text(), args.src
else:
    src = subprocess.check_output(['git', '-C', str(FORK), 'show', f'{TAG}:hooks/gsd-secret-read-guard.js'],
                                  text=True).replace('{{GSD_VERSION}}', TAG.lstrip('v'))
    src_name = f'{FORK.name}@{TAG}'
if args.out:
    DST = pathlib.Path(args.out)
sha = hashlib.sha256(src.encode()).hexdigest()
assert sha.startswith(EXPECT_SHA), f'source changed: {sha[:16]}'

def once(text, old, new, label):
    n = text.count(old)
    assert n == 1, f'{label}: expected 1 match, got {n}'
    return text.replace(old, new)

HEADER = f"""#!/usr/bin/env node
// dhx-key-read-guard.js — PreToolUse (Read | Grep | Bash): block reads of SSH private keys,
// AWS credentials and configured secret files (file-mounted Compose secrets) into the
// conversation, and container-runtime commands that hand a secret file to a container under a
// name no read guard sees.
// Patterns: HP-003, HP-009, HP-037, HP-060, HP-061, HP-076, HP-082, HP-083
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
// GSD's hooks/gsd-secret-read-guard.js (gsd-hook-version 1.14.0, sha256 {sha[:16]}…),
// with lib/hook-exit.js and lib/filename-classification.js inlined. /gsd:update does NOT
// touch this file: a GSD parser fix must be hand-synced here — rebuild with
// `python3 scripts/vendor-dhx-key-read-guard.py` (it asserts the source sha). GSD's own guard keeps running beside
// this one for .env / .secrets. Changed from GSD: the name predicate (key names,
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
// text guard sees; GSD 1.15.0 (#4639) also exempts the `--env-file` value by design. In a
// runtime segment EVERY operand is scanned (compose takes --env-file before its subcommand):
// the --env-file and --secret src=/source= values and the HOST side of -v / --volume /
// --mount source=|src= are denied when they name a dotenv-class file (the GSD predicate,
// copied as isDotenvBasename) or a key-class path; a directory mount is denied when its host
// is broad — `/`, home or an ancestor of it, the session cwd or an ancestor, a git repo root,
// a Windows drive / Users dir, or unknowable (`$(pwd)`, a bare `$VAR`). Named subdirectories
// pass. `compose config` is denied unless --quiet / --no-interpolate / a listing flag, because
// it renders env_file VALUES into its output. The scan runs in its own try/catch: a throw
// there skips the container checks only and never unwinds the key checks.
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
// RESIDUALS (stated, accepted): every rule here matches command TEXT, not the files a
// command opens — a symlink, a copy made earlier, or a fully encoded path
// (`$(printf '\\x2essh')`) defeats it, exactly as it defeats Claude Code's own parser. A
// custom IdentityFile name is protected only on a path that also shows `.ssh` (the
// prefilter). Fail-open on a hook-internal error, like the GSD original. Containers: a
// named subdirectory holding a dotenv, compose.yaml `env_file:` / `volumes:`, image-defined
// commands, `docker inspect` / `exec … env`, and a flag-shaped word in a container's own
// argv (denied — scan-everything's price) are not distinguished by text; a -e / --env value
// is never checked (it is a string, not a read). Secret files: a
// recursive read of a PARENT of a listed dir (`grep -r x docker/`) passes, as it does for
// .ssh; a secret dir no one listed is covered by nothing until dhx-key-coverage-audit.sh
// names it at session start; a throwaway fixture that reuses a protected basename denies.
// Config: config/key-read-guard.json (DHX_KEY_GUARD_CONFIG=<path> overrides; probes use it).
// Probe: tests/probes/probe-dhx-key-read-guard.js.

"""

HELPERS = """const fs = require('fs');
const os = require('os');
const path = require('path');

// Inlined from GSD hooks/lib/hook-exit.js — only what this guard uses. Deny = exit 2
// with the reason on stderr (HP-009: exit 2 blocks and CC hands stderr to the model);
// allow = silent exit 0.
const HOOK_ON_CRASH = Object.freeze({ ALLOW: 'allow', DENY: 'deny' });
function allow() { process.exit(0); }
function deny(reason) { process.stderr.write(String(reason) + '\\n'); process.exit(2); }
function crash(onCrash) {
  if (onCrash === HOOK_ON_CRASH.DENY) deny('Key read guard: internal error');
  allow();
}

// Inlined from GSD hooks/lib/filename-classification.js. Win32 strips trailing dots and
// spaces per path component, so `id_rsa.` resolves to `id_rsa` — normalize first.
function normalizeWindowsBasename(name) {
  if (typeof name !== 'string' || name === '') return '';
  let end = name.length;
  while (end > 0 && (name[end - 1] === '.' || name[end - 1] === ' ')) end--;
  return name.slice(0, end);
}
function lastSegment(tok) {
  const s = tok.replace(/[\\\\/]+$/, '');
  const i = Math.max(s.lastIndexOf('/'), s.lastIndexOf('\\\\'));
  return i === -1 ? s : s.slice(i + 1);
}
"""

KEY_CONSTS = """// Built-in private-key basenames: id_<algorithm>, optional _sk (FIDO), optional custom
// suffix (`id_ed25519_github`, `id_rsa.old`). Anchored on the algorithm on purpose — a bare
// `id_*` would fire on ordinary code files (`id_generator.py`, `id_map.csv`).
const KEY_BASENAME_RE = /^id_(?:rsa|dsa|ecdsa|ed25519)(?:_sk)?(?:[._-][a-z0-9._-]*)?$/;

// Prefilter: a command or path containing none of these cannot name a protected file, so it
// is never parsed — the per-call cost for ordinary commands stays near zero.
const KEY_PREFILTER_RE = /id_|\\.ssh|\\.aws/i;

// The Bash fast path also admits the container-runtime words (docker covers docker-compose
// and docker.exe; podman covers podman-compose). KEY_PREFILTER_RE stays the per-token gate.
const BASH_PREFILTER_RE = /id_|\\.ssh|\\.aws|docker|podman|nerdctl/i;

// Commands that USE a key without printing it: all of their operands are exempt.
const KEY_USE_COMMANDS = new Set(['ssh-add', 'ssh-keygen']);

// Commands that take a key only as the value of `-i` / `-o IdentityFile=`: that value is
// exempt; every other operand (scp's files, ssh's remote command) is still checked, because
// copying a key off the box is the exfiltration step this guard exists for.
const IDENTITY_FLAG_COMMANDS = new Set(['ssh', 'scp', 'sftp', 'ssh-copy-id']);

// Commands whose first positional operand (or every -e value) is a PATTERN, not a path:
// the operator's own `git diff --name-only | grep -iE '…|id_rsa|…'` secret scans must pass.
const PATTERN_FIRST_COMMANDS = new Set(['grep', 'egrep', 'fgrep', 'rg', 'ag', 'ack']);

// Of those, the ones whose `-f` / `--file` names a PATTERN FILE: it is read (its lines are
// the patterns), so the value is checked like any operand, and the first positional is then a
// path, not the pattern. ag / ack use -f for other things.
const PATTERN_FILE_COMMANDS = new Set(['grep', 'egrep', 'fgrep', 'rg']);

// git subcommands whose -m / --message value is prose: a commit message that mentions a key
// or secret name is not a read of it. (check-ignore / ls-files pathspecs: exemptOperandIndexes.)
const GIT_MESSAGE_SUBCOMMANDS = new Set(['commit', 'tag', 'merge', 'stash', 'notes']);
"""

KEY_PROBES = """// Names a glob (Grep's `glob`, or a globbed Bash operand) is matched against. Configured
// IdentityFile basenames are appended at runtime (keyProbes()).
const KEY_PROBES = [
  'id_rsa', 'id_dsa', 'id_ecdsa', 'id_ed25519', 'id_ecdsa_sk', 'id_ed25519_sk',
  'id_ed25519_github', 'id_rsa_work',
];
"""

PREDICATES = """// ---------------------------------------------------------------------------
// Key-name predicate
// ---------------------------------------------------------------------------

function expandHome(p) {
  return typeof p === 'string' && p.startsWith('~/') ? path.join(os.homedir(), p.slice(2)) : p;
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
    for (const line of text.split(/\\r?\\n/)) {
      const m = /^\\s*IdentityFile(?:\\s*=\\s*|\\s+)(.+?)\\s*$/i.exec(line);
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
  const lower = frag.toLowerCase().replace(/[\\\\/]+$/, '');
  const base = normalizeWindowsBasename(lastSegment(lower));
  if (base === '') return false;
  if (base === '.ssh' || base === '.aws') return true;
  if (/[*?[]/.test(base)) {
    const alts = expandBraces(base) || [base];
    return alts.some((a) => globAltSelectsKey(a, lower));
  }
  if (isKeyBasename(base)) return true;
  return base === 'credentials' && /(^|[\\\\/])\\.aws[\\\\/]credentials$/.test(lower);
}

// True when any path-shaped fragment of the token names a protected file. Fragments split on
// whitespace, quotes, `$( )` / backtick punctuation and `=` `;` `,` `<` `>`, so a key path
// inside a substitution or a `--flag=value` is still seen; the part after a `:` is checked
// too (git `<ref>:<path>`, Windows drives).
// Also true for a configured secret file (fragmentNamesSecret); `secretHit` records which
// class matched so the deny names the right one.
function namesKey(tok) {
  if (typeof tok !== 'string' || tok === '') return false;
  const key = KEY_PREFILTER_RE.test(tok);
  const sec = secretPrefilter(tok);
  if (!key && !sec) return false;
  for (const frag of tok.split(/[\\s"'`()=;,<>]+/)) {
    if (frag === '') continue;
    const colon = frag.lastIndexOf(':');
    const tail = colon === -1 ? null : frag.slice(colon + 1);
    if (key && (fragmentNamesKey(frag) || (tail !== null && fragmentNamesKey(tail)))) { secretHit = false; return true; }
    if (sec && (fragmentNamesSecret(frag) || (tail !== null && fragmentNamesSecret(tail)))) { secretHit = true; return true; }
  }
  return false;
}

// Operand positions that carry a PATTERN or a key being USED, not a file being read.
function exemptOperandIndexes(base, operands) {
  const skip = new Set();
  if (IDENTITY_FLAG_COMMANDS.has(base)) {
    for (let i = 0; i < operands.length; i++) {
      const t = operands[i].text;
      if (t === '-i') skip.add(i + 1);
      else if (t === '-o' && operands[i + 1] && /^identityfile[=\\s]/i.test(operands[i + 1].text)) skip.add(i + 1);
      else if (/^-i./.test(t) || /^-oidentityfile[=\\s]/i.test(t)) skip.add(i);
    }
  }
  if (base === 'git') {
    let sub = null;
    for (let i = 0; i < operands.length; i++) {
      const t = operands[i].text;
      if (t === '-C' || t === '-c') { i++; continue; }
      if (!t.startsWith('-')) { sub = t; break; }
    }
    // check-ignore / ls-files take pathspecs: names, never contents (GSD 1.16.0 #4856 made the
    // same call). ls-files' -X / --exclude-from value IS read, so it stays checked.
    if (sub === 'check-ignore' || sub === 'ls-files') {
      let past = false;
      for (let i = 0; i < operands.length; i++) {
        const t = operands[i].text;
        if (!past) { if (t === sub) past = true; continue; }
        if (t === '-X' || t === '--exclude-from') { i++; continue; }
        if (!t.startsWith('-')) skip.add(i);
      }
    }
    if (GIT_MESSAGE_SUBCOMMANDS.has(sub)) {
      for (let i = 0; i < operands.length; i++) {
        const t = operands[i].text;
        if (t === '-m' || t === '--message') skip.add(i + 1);
        else if (/^(-m.|--message=)/.test(t)) skip.add(i);
      }
    }
  }
  if (PATTERN_FIRST_COMMANDS.has(base)) {
    let sawPatternFlag = false;
    const fileFlag = PATTERN_FILE_COMMANDS.has(base);
    for (let i = 0; i < operands.length; i++) {
      const t = operands[i].text;
      if (t === '-e' || t === '--regexp') { skip.add(i + 1); sawPatternFlag = true; }
      else if (/^(-e.|--regexp=)/.test(t)) { skip.add(i); sawPatternFlag = true; }
      // -f / --file: the value is a pattern FILE, read like any operand (never skipped).
      else if (fileFlag && (t === '-f' || t === '--file' || /^(-f.|--file=)/.test(t))) sawPatternFlag = true;
    }
    if (!sawPatternFlag) {
      for (let i = 0; i < operands.length; i++) {
        if (!operands[i].text.startsWith('-')) { skip.add(i); break; }
      }
    }
  }
  return skip;
}

"""

SECRETS = r"""// ---------------------------------------------------------------------------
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
  for (const d of secretDirs) {
    const abs = path.resolve(expandHome(d));
    roots.push(abs);
    let entries = [];
    try { entries = fs.readdirSync(abs); } catch { entries = []; }
    for (const n of entries) if (!SECRET_NAME_IGNORE.has(n)) names.add(n);
  }
  for (const f of secretFiles) {
    const abs = path.resolve(expandHome(f));
    files.push(abs);
    const b = path.basename(abs);
    if (b && !SECRET_NAME_IGNORE.has(b)) names.add(b);
  }
  _secretInv = { roots, files, names };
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

function bashPrefilter(command) {
  return BASH_PREFILTER_RE.test(command) || secretPrefilter(command);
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
  const abs = path.resolve(hookCwd, expandHome(f));
  return inv.files.includes(abs) || inv.roots.some((r) => abs === r || abs.startsWith(r + '/'));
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

"""
GLOB_FN = """// Does this single brace-free glob alternative select a protected key name? `full` is the
// whole lower-cased fragment: a pure wildcard counts only inside a `.ssh` directory.
function globAltSelectsKey(alt, full) {
  if (alt === '') return false;
  if (/^[*?]+$/.test(alt) && !/(^|[\\\\/])\\.ssh[\\\\/]/.test(full || '')) return false;
  let re;
  try {
    re = globAltToRegex(alt);
  } catch {
    return true; // an unparsable class — deny is the safe side
  }
  return keyProbes().some((probe) => re.test(probe));
}
"""

EMISSION = """const PATTERN_TEXT = 'SSH private keys (id_<algorithm>[_sk][suffix] and every IdentityFile in the ' +
  'configured ssh configs, never *.pub), ~/.aws/credentials, and whole .ssh / .aws directories';

function reasonFor(code, tool, target) {
  if (code === 'command-too-large') {
    return `Key read guard: this Bash command is over ${MAX_COMMAND_LENGTH} characters and ` +
      'cannot be checked for key-file reads. Split it into smaller commands.';
  }
  if (code === 'glob-too-complex') {
    return `Key read guard: the Grep glob '${target}' expands to more than ${MAX_GLOB_ALTERNATIVES} ` +
      'alternatives and cannot be checked for key-file matches. Use a narrower glob.';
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
  if (code === 'secret-read') {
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
  deny(reasonFor(code === 'key-read' && secretHit ? 'secret-read' : code, tool, target));
}
"""

out = src
# A: header (everything before 'use strict')
head_end = out.index("'use strict';\n")
out = HEADER + out[head_end:]
# B: requires -> inlined helpers
out = once(out, "const { HOOK_ON_CRASH, allow, deny, crash } = require('./lib/hook-exit.js');\n"
                "const { finalExtension, normalizeWindowsBasename, lastSegment } = require('./lib/filename-classification.js');\n",
           HELPERS, 'requires')
# C: .env constants -> key constants
out = once(out, "// `.env.<suffix>` names that are templates, not secrets (case-insensitive).\n"
                "const NON_SECRET_ENV_SUFFIXES = new Set(['example', 'sample', 'template', 'dist']);\n",
           KEY_CONSTS, 'env-consts')
# cd / pushd / popd join the non-reading set
out = once(out, "  'basename', 'dirname', 'realpath', 'file', 'echo', 'printf',\n]);",
           "  'basename', 'dirname', 'realpath', 'file', 'echo', 'printf',\n  'cd', 'pushd', 'popd', 'export',\n]);",
           'non-reading')
# D: GLOB_PROBES -> KEY_PROBES
g0 = out.index("// Probe names a Grep glob alternative is matched against.")
g1 = out.index("  '.env.zzq',\n];\n") + len("  '.env.zzq',\n];\n")
out = out[:g0] + KEY_PROBES + out[g1:]
# E: secret-name predicate section -> key predicates
p0 = out.index("// ---------------------------------------------------------------------------\n// Secret-name predicate\n")
p1 = out.index("// ---------------------------------------------------------------------------\n// Grep glob analysis\n")
out = out[:p0] + PREDICATES + SECRETS + out[p1:]
# F: globAltSelectsSecret -> globAltSelectsKey
f0 = out.index("// Does this single alternative select any secret name? (See header.)\n")
f1 = out.index("  return GLOB_PROBES.some((probe) => re.test(probe));\n}\n") + len("  return GLOB_PROBES.some((probe) => re.test(probe));\n}\n")
out = out[:f0] + GLOB_FN + out[f1:]
# G: classifyGrepGlob
out = once(out, "  return alts.some(globAltSelectsSecret) ? 'secret-read' : null;",
           "  return alts.some((a) => globAltSelectsKey(a, glob.toLowerCase())) ? 'key-read' : null;", 'classify')
# H: operand loop with exemptions
out = once(out, "    if (NON_READING_COMMANDS.has(base)) continue;\n\n    for (const w of operands) {\n"
                "      if (namesSecret(normalizeOperand(w.text))) return w.text;\n    }\n",
           "    // `file -f <list>` reads <list> and echoes each line as a file name.\n"
           "    if (base === 'file') {\n"
           "      for (let i = 0; i < operands.length; i++) {\n"
           "        const t = operands[i].text;\n"
           "        const v = (t === '-f' || t === '--files-from') ? (operands[i + 1] || {}).text\n"
           "          : /^-f./.test(t) ? t.slice(2) : t.startsWith('--files-from=') ? t.slice(13) : null;\n"
           "        if (typeof v === 'string' && namesKey(normalizeOperand(v))) return v;\n"
           "      }\n"
           "    }\n\n"
           "    if (NON_READING_COMMANDS.has(base) || KEY_USE_COMMANDS.has(base)) continue;\n\n"
           "    const skip = exemptOperandIndexes(base, operands);\n"
           "    if (containerSkip) for (const i of containerSkip) skip.add(i);\n"
           "    for (let i = 0; i < operands.length; i++) {\n"
           "      if (skip.has(i)) continue;\n"
           "      const w = operands[i];\n"
           "      if (namesKey(normalizeOperand(w.text))) return w.text;\n    }\n", 'operand-loop')
# I: emission
e0 = out.index("const PATTERN_TEXT = ")
e1 = out.index("  deny({ decision: 'block', code, tool, path: target, reason }, reason);\n}\n") + \
     len("  deny({ decision: 'block', code, tool, path: target, reason }, reason);\n}\n")
out = out[:e0] + EMISSION + out[e1:]
# K: Bash prefilter; Grep glob only when the search is aimed at .ssh / .aws
out = once(out, "    if (command === '') allow(undefined);\n",
           "    if (command === '' || !bashPrefilter(command)) allow(undefined);\n"
           "    hookCwd = typeof data.cwd === 'string' && data.cwd !== '' ? data.cwd : process.cwd();\n", 'bash-prefilter')
out = once(out, "      if (glob !== '') {\n        const verdict = classifyGrepGlob(glob);",
           "      hookCwd = typeof data.cwd === 'string' && data.cwd !== '' ? data.cwd : process.cwd();\n"
           "      if (glob !== '' && grepGlobSelectsSecret(grepPath, glob)) { secretHit = true; emitBlock('key-read', tool, glob); }\n"
           "      if (glob !== '' && /\\.ssh|\\.aws/i.test(grepPath + ' ' + glob)) {\n        const verdict = classifyGrepGlob(glob);",
           'grep-glob-gate')
# Tokenizer: record each word's `$( )` / backtick substitutions (text is still pushed to
# `nested` exactly as GSD does) so the reading command can check names a substitution
# PRODUCES — `cat "$(ls ~/.ssh/id_*)"` — in its own context (producedKeyName).
out = once(out, "  let buf = '';\n  let quoted = 'none';\n  let hasWord = false;\n",
           "  let buf = '';\n  let wordSubs = [];\n  let quoted = 'none';\n  let hasWord = false;\n", 'wordsubs-decl')
out = once(out, "      tokens.push({ kind: 'word', text: buf, quoted, seg });\n    }\n    buf = '';\n",
           "      tokens.push({ kind: 'word', text: buf, quoted, seg, subs: wordSubs });\n    }\n    buf = '';\n    wordSubs = [];\n",
           'wordsubs-flush')
for frag, label in (("nested.push(str.slice(i + 2, e));", 'dollar-paren'), ("nested.push(str.slice(i + 1, e));", 'backtick')):
    n = out.count(frag)
    assert n == 2, f'{label}: expected 2 in-word substitution sites, got {n}'
    out = out.replace(frag, "{ const sub = " + frag[len('nested.push('):-2] + "; nested.push(sub); wordSubs.push(sub); }")
out = once(out,
           "      const w = operands[i];\n      if (namesKey(normalizeOperand(w.text))) return w.text;\n    }\n",
           "      const w = operands[i];\n      if (namesKey(normalizeOperand(w.text))) return w.text;\n"
           "      const produced = producedKeyName(w.subs);\n      if (produced) return produced;\n    }\n",
           'produced-check')
PRODUCED = """// Names produced by a `$( )` / backtick substitution that feeds a READING command's operand
// (`cat "$(ls ~/.ssh/id_*)"`). The producer (ls, find, echo, …) reads nothing, so the nested
// scan exempts it; here, in the reading command's own context, its operands are the file
// names about to be read. A non-reading or key-using outer command (`chmod`, `ssh-add`)
// never reaches this check, so `ssh-add $(ls ~/.ssh/id_* | grep -v pub)` still passes.
const NAME_PRODUCERS = new Set(['ls', 'find', 'echo', 'printf', 'realpath', 'readlink', 'basename', 'dirname']);
function producedKeyName(subs) {
  if (!Array.isArray(subs)) return null;
  for (const sub of subs) {
    if (!KEY_PREFILTER_RE.test(sub)) continue;
    const words = [];
    for (const t of tokenize(sub).tokens) {
      if (t.kind === 'sep') break;
      if (t.kind === 'word') words.push(t);
    }
    const cmd = resolveCommand(words);
    if (!cmd || !NAME_PRODUCERS.has(cmd.base)) continue;
    for (const w of cmd.operands) {
      if (!w.text.startsWith('-') && namesKey(w.text)) return w.text;
    }
  }
  return null;
}

"""
out = once(out, "// Returns the offending token text, or null.\nfunction findSecretRead(",
           PRODUCED + "// Returns the offending token text, or null.\nfunction findSecretRead(", 'produced-fn')
CONTAINER = r"""// ---------------------------------------------------------------------------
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
function containerMountIndexes(operands) {
  const skip = new Set();
  for (let i = 0; i < operands.length; i++) {
    const t = operands[i].text;
    if (t === '--volume' || t === '--mount' || /^-[A-Za-z]*v$/.test(t) || t === '-e' || t === '--env') skip.add(i + 1);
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

function shQuote(s) { return "'" + String(s).replace(/'/g, "'\\''") + "'"; }

// Returns the offending operand text (setting containerHitCode) or null. Runs in its own
// try/catch: a throw here fails open for the container checks ONLY; the caller goes on to the
// ordinary key checks for the same segment.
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
  } catch {
    containerHitCode = null;
  }
  return null;
}

"""
out = once(out, "// Returns the offending token text, or null.\nfunction findSecretRead(",
           CONTAINER + "// Returns the offending token text, or null.\nfunction findSecretRead(", 'container-fn')
out = once(out, "    const { base, operands } = cmd;\n    const heredocs = heredocsBySeg.get(s) || [];\n",
           "    const { base, operands } = cmd;\n    const heredocs = heredocsBySeg.get(s) || [];\n\n"
           "    // Container runtimes: every operand, before the ordinary checks (see header). Mount\n"
           "    // values are then checked on their host side only (scanContainerSegment), and an exec\n"
           "    // body is re-scanned as the in-container command it is.\n"
           "    let containerSkip = null;\n"
           "    if (CONTAINER_RUNTIMES.has(runtimeBase(base))) {\n"
           "      const hit = scanContainerSegment(runtimeBase(base), operands);\n"
           "      if (hit !== null) return hit;\n"
           "      containerSkip = containerMountIndexes(operands);\n"
           "      const exec = containerExecBody(operands);\n"
           "      if (exec !== null && depth < MAX_NESTING_DEPTH) {\n"
           "        const inner = findKeyRead(exec.words.map(shQuote).join(' '), depth + 1);\n"
           "        if (inner) return inner;\n"
           "        for (let i = exec.start; i < operands.length; i++) containerSkip.add(i);\n"
           "      }\n"
           "    }\n", 'container-hook')
out = once(out, "    const hit = findSecretRead(command, 0);\n    if (hit !== null) emitBlock('secret-read', tool, hit);\n",
           "    const hit = findKeyRead(command, 0);\n    if (hit !== null) emitBlock(containerHitCode || 'key-read', tool, hit);\n",
           'container-emit')
# comments that name removed GSD symbols — rewrite to the key vocabulary
out = once(out, "  // Case-fold the last segment (GLOB_PROBES are lower case) so `.ENV*` and",
           "  // Case-fold the last segment (KEY_PROBES are lower case) so `ID_RSA*` and", 'comment-probes')
out = once(out, "  // exemption is bypassed for it, but the `.env.example|…` suffix exemption in\n  // isSecretBasename still holds.",
           "  // exemption is bypassed for it, but the `*.pub` exemption in isKeyBasename\n  // still holds.", 'comment-xargs')
# J: renames
out = out.replace('findSecretRead', 'findKeyRead').replace('namesSecret', 'namesKey').replace("'secret-read'", "'key-read'")
out = out.replace("// Returns null (allowed), 'key-read', or 'glob-too-complex'.", "// Returns null (allowed), 'key-read', or 'glob-too-complex'.")

# leftovers that must not survive
for bad in ['isSecretBasename', 'GLOB_PROBES', 'NON_SECRET_ENV_SUFFIXES', 'finalExtension(', 'globAltSelectsSecret',
            "require('./lib/"]:
    assert bad not in out, f'leftover: {bad}'

# Tokenizer fix (dhx, 2026-10-07): GSD's `${` branch ends at the FIRST `}`, so a nested
# parameter expansion — `${A[@]+"${A[@]}"}`, the prompt-closeout block's own idiom — closes
# early and the stray `"` desyncs quoting for the rest of the command (measured over 60 days
# of transcripts: every closeout run through `bash -c` / `bash <<` mis-split). Match the brace
# with nesting, quotes and `$( )` honoured, and record `$( )` / backticks inside it as the
# word's substitutions, since bash runs them (`${X:-$(cmd)}`).
out = once(out, """    if (ch === '$' && str[i + 1] === '{') {
      hasWord = true;
      const j = str.indexOf('}', i);
      const e = j === -1 ? str.length - 1 : j;
      buf += str.slice(i, e + 1);
      i = e + 1;
      continue;
    }
""", """    if (ch === '$' && str[i + 1] === '{') {
      hasWord = true;
      const e = findBraceClose(str, i + 2);
      const inner = str.slice(i + 2, e);
      const innerSubs = [];
      collectSubstitutions(inner, innerSubs);
      for (const sub of innerSubs) { nested.push(sub); wordSubs.push(sub); }
      buf += str.slice(i, e + 1);
      i = e + 1;
      continue;
    }
""", 'brace-expansion')
out = once(out, "// Reads the tag word after `<<` / `<<-` starting at `i`.\n",
           """// Index of the `}` closing a `${` opened just before `i` (str.length - 1 when unterminated).
// Nested `${ … }`, quoted spans, backslash escapes and `$( … )` are skipped, so
// `${A[@]+"${A[@]}"}` closes at its own brace.
function findBraceClose(str, i) {
  let depth = 1;
  while (i < str.length) {
    const ch = str[i];
    if (ch === '\\\\') { i += 2; continue; }
    if (ch === "'") {
      const j = str.indexOf("'", i + 1);
      i = j === -1 ? str.length : j + 1;
      continue;
    }
    if (ch === '"') {
      i++;
      while (i < str.length && str[i] !== '"') {
        if (str[i] === '\\\\') { i += 2; continue; }
        if (str[i] === '$' && str[i + 1] === '(') { i = findParenClose(str, i + 2) + 1; continue; }
        if (str[i] === '$' && str[i + 1] === '{') { i = findBraceClose(str, i + 2) + 1; continue; }
        i++;
      }
      i++;
      continue;
    }
    if (ch === '$' && str[i + 1] === '(') { i = findParenClose(str, i + 2) + 1; continue; }
    if (ch === '$' && str[i + 1] === '{') { depth++; i += 2; continue; }
    if (ch === '}') {
      depth--;
      if (depth === 0) return i;
    }
    i++;
  }
  return str.length - 1;
}

// Reads the tag word after `<<` / `<<-` starting at `i`.
""", 'brace-close-fn')

# K2: `>&word` / `<&word` with a non-digit word is a redirect op taking the word as its target
# (`>& file` = `&> file`; `>&$FD` names an fd at runtime). Upstream emits `>` and then reads the `&`
# as the background separator, so the word became a separate COMMAND and `dd if=x >& /dev/sdX`
# escaped the deny re-evaluator's dd clause (hooks docs/decisions.md 2026-10-07, dd close review).
out = once(out, """// `op` tokens carry `read` (an input redirect) and `dup` (`>&N`, consumes no
// target). Nested command strings are collected separately.""",
           """// `op` tokens carry `read` (an input redirect) and `dup` (`>&N`, consumes no
// target). `>&word` / `<&word` with a non-digit word is an op `>&` / `<&` that
// takes the word as its target (`>& file` = `&> file`; `>&$FD` names an fd at
// runtime) — never a `>` followed by the `&` separator. Nested command strings
// are collected separately.""", 'redirect-amp-word-doc')
out = once(out, """        text += str.slice(j, k);
        j = k;
        dup = true;
      }
""", """        text += str.slice(j, k);
        j = k;
        dup = true;
      } else if ((text === '<' || text === '>') && str[j] === '&') {
        text += '&';
        j += 1;
      }
""", 'redirect-amp-word')

# K3: ANSI-C quoting. Inside `$'…'` a backslash escapes the next character, so `$'it\'s'` is ONE
# word. Upstream reads `$` as a literal and `'` as a plain single quote, which ends at the `\'`; the
# real closing `'` then opens a quote that never ends, and every later command on the line became
# data to the key-read guard, the deny re-evaluator and the git guard (found by the shell oracle,
# hooks docs/decisions.md 2026-10-08). Every quote-skipping scanner gets the span: the main loop,
# findParenClose, findBraceClose and readHeredocTag. `$$` is consumed whole first, because
# `$$'x'` is the PID followed by a plain `'x'`, not ANSI-C. The word's text is bash's decoded
# value (escapes, `\xHH`, `\uHHHH`, octal, `\cX`; `\0` ends the value), and `$"…"` drops its `$`.
out = once(out, r"""// Index of the `)` closing a `$(` / `<(` / `>(` opened just before `i`, or
""", r"""// Index of the `'` closing a `$'…'` ANSI-C span whose opening quote is at `i`, or
// str.length when unterminated. A backslash escapes the next character, so `\'`
// and `\\` never close the span.
function ansiCEnd(str, i) {
  i++;
  while (i < str.length && str[i] !== "'") i += str[i] === '\\' ? 2 : 1;
  return i < str.length ? i : str.length;
}

const ANSI_C_ESCAPES = Object.assign(Object.create(null), {
  a: '\x07', b: '\b', e: '\x1b', E: '\x1b', f: '\f', n: '\n', r: '\r', t: '\t', v: '\v',
  '\\': '\\', "'": "'", '"': '"', '?': '?',
});

// bash's value of an ANSI-C span (the text between `$'` and its closing quote):
// C escapes, `\xHH` (1-2 hex digits), `\uHHHH` / `\UHHHHHHHH`, `\nnn` octal
// (1-3 digits), `\cX`. An unknown escape keeps its backslash; a NUL ends the
// value, while the span itself still runs to its closing quote.
function ansiCDecode(s) {
  let out = '';
  let k = 0;
  while (k < s.length) {
    if (s[k] !== '\\' || k + 1 >= s.length) { out += s[k++]; continue; }
    const c = s[k + 1];
    k += 2;
    let v = -1;
    let m;
    if (ANSI_C_ESCAPES[c] !== undefined) { out += ANSI_C_ESCAPES[c]; continue; }
    if (c >= '0' && c <= '7') {
      m = /^[0-7]{0,2}/.exec(s.slice(k))[0];
      k += m.length;
      v = parseInt(c + m, 8) & 0xff;
    } else if (c === 'x' && (m = /^[0-9a-fA-F]{1,2}/.exec(s.slice(k)))) {
      k += m[0].length;
      v = parseInt(m[0], 16);
    } else if ((c === 'u' || c === 'U') && (m = (c === 'u' ? /^[0-9a-fA-F]{1,4}/ : /^[0-9a-fA-F]{1,8}/).exec(s.slice(k)))) {
      k += m[0].length;
      v = parseInt(m[0], 16);
      if (v > 0x10ffff) v = 0x3f;
    } else if (c === 'c' && k < s.length) {
      const x = s[k++];
      if (x === '\\' && s[k] === '\\') k++;
      v = x === '?' ? 0x7f : x.charCodeAt(0) & 0x1f;
    } else {
      out += '\\' + c;
      continue;
    }
    if (v === 0) return out;
    out += String.fromCodePoint(v);
  }
  return out;
}

// Index of the `)` closing a `$(` / `<(` / `>(` opened just before `i`, or
""", 'ansi-c-fns')
out = once(out, r"""  let heredocTags = [];
  while (i < str.length) {
    const ch = str[i];
    if (ch === '\\') { i += 2; continue; }
""", r"""  let heredocTags = [];
  while (i < str.length) {
    const ch = str[i];
    if (ch === '\\') { i += 2; continue; }
    if (ch === '$' && str[i + 1] === '$') { i += 2; continue; }
    if (ch === '$' && str[i + 1] === "'") { i = ansiCEnd(str, i + 1) + 1; continue; }
""", 'ansi-c-paren-close')
out = once(out, r"""function findBraceClose(str, i) {
  let depth = 1;
  while (i < str.length) {
    const ch = str[i];
    if (ch === '\\') { i += 2; continue; }
""", r"""function findBraceClose(str, i) {
  let depth = 1;
  while (i < str.length) {
    const ch = str[i];
    if (ch === '\\') { i += 2; continue; }
    if (ch === '$' && str[i + 1] === '$') { i += 2; continue; }
    if (ch === '$' && str[i + 1] === "'") { i = ansiCEnd(str, i + 1) + 1; continue; }
""", 'ansi-c-brace-close')
out = once(out, r"""  if (str[i] === "'" || str[i] === '"') {
    const q = str[i];
""", r"""  if (str[i] === '$' && str[i + 1] === "'") {
    const e = ansiCEnd(str, i + 1);
    return { tag: ansiCDecode(str.slice(i + 2, e)), quoted: true, stripTabs, end: Math.min(e + 1, str.length) };
  }
  if (str[i] === "'" || str[i] === '"') {
    const q = str[i];
""", 'ansi-c-heredoc-tag')
out = once(out, r"""  let i = 0;
  while (i < str.length) {
    const ch = str[i];

    if (ch === "'") {
      hasWord = true;
""", r"""  let i = 0;
  while (i < str.length) {
    const ch = str[i];

    if (ch === '$' && str[i + 1] === '$') {
      hasWord = true;
      buf += '$$';
      i += 2;
      continue;
    }

    if (ch === '$' && str[i + 1] === "'") {
      hasWord = true;
      if (quoted === 'none') quoted = 'single';
      const e = ansiCEnd(str, i + 1);
      buf += ansiCDecode(str.slice(i + 2, e));
      i = e + 1;
      continue;
    }

    if (ch === '$' && str[i + 1] === '"') { i++; continue; } // `$"…"` is "…" outside a translation locale

    if (ch === "'") {
      hasWord = true;
""", 'ansi-c-tokenize')

# K4: case-aware findParenClose. A `case` pattern's `)` is pattern syntax, but upstream's scan
# counts every unquoted `(` / `)`, so the first pattern terminator closed the `$( )` / `<( )`
# holding the `case` (found by the shell oracle, corpus case 5b124d1de775495f; hooks
# docs/decisions.md 2026-10-08 K4 row). The brief's premise was wrong in one direction: only the
# quoted form looked broken, but the unquoted form `echo $(case x in x) git push --force;; esac)`
# was a miss too — the spill made `git push --force` ARGUMENTS of echo — and the assignment form
# was right only by that spill, with a bogus `esac` command. The model follows bash's parse_comsub:
# a plain (unquoted, unescaped, unexpanded) `case` word in command position opens a frame
# subj → in → pat → body; a pattern's `)` moves pat → body, `;;` / `;&` / `;;&` back to pat, and
# `esac` (first word of a pattern list, or in command position in a body) closes the frame. A
# nested unquoted `$(` recurses with its own case state, sharing the pending heredoc tags so a
# heredoc opened inside it is consumed where the depth counter consumed it. An array literal
# `a=(…)` and a redirection leave command position, so `case` there is a word, as in bash.
# Not modelled (known sibling): a `)` inside a `#` comment within `$( )` still closes it.
out = once(out, r"""// Index of the `)` closing a `$(` / `<(` / `>(` opened just before `i`, or
// str.length when unterminated. Quote- and heredoc-aware so a `)` inside a
// quoted string or a heredoc body never closes the span early.
function findParenClose(str, i) {
  let depth = 1;
  let heredocTags = [];
  while (i < str.length) {
    const ch = str[i];
    if (ch === '\\') { i += 2; continue; }
    if (ch === '$' && str[i + 1] === '$') { i += 2; continue; }
    if (ch === '$' && str[i + 1] === "'") { i = ansiCEnd(str, i + 1) + 1; continue; }
    if (ch === "'") {
      const j = str.indexOf("'", i + 1);
      i = j === -1 ? str.length : j + 1;
      continue;
    }
    if (ch === '"') {
      i++;
      while (i < str.length && str[i] !== '"') {
        if (str[i] === '\\') { i += 2; continue; }
        if (str[i] === '$' && str[i + 1] === '(') { i = findParenClose(str, i + 2) + 1; continue; }
        if (str[i] === '`') {
          const j = str.indexOf('`', i + 1);
          i = j === -1 ? str.length : j + 1;
          continue;
        }
        i++;
      }
      i++;
      continue;
    }
    if (ch === '`') {
      const j = str.indexOf('`', i + 1);
      i = j === -1 ? str.length : j + 1;
      continue;
    }
    if (ch === '<' && str[i + 1] === '<' && str[i + 2] !== '<') {
      const tag = readHeredocTag(str, i + 2);
      heredocTags.push(tag);
      i = tag.end;
      continue;
    }
    if (ch === '\n' && heredocTags.length) {
      i = consumeHeredocBodies(str, i + 1, heredocTags).end;
      heredocTags = [];
      continue;
    }
    if (ch === '(') depth++;
    else if (ch === ')') {
      depth--;
      if (depth === 0) return i;
    }
    i++;
  }
  return str.length;
}
""", r"""// Reserved words after which the next word is still in command position.
const CMD_POSITION_KEEP = new Set(['if', 'then', 'else', 'elif', 'while', 'until', 'do', '!', '{', 'time']);

// Index of the `)` closing a `$(` / `<(` / `>(` opened just before `i`, or
// str.length when unterminated. Quote- and heredoc-aware so a `)` inside a
// quoted string or a heredoc body never closes the span early, and case-aware
// the way bash's parse_comsub is: the `)` ending a `case` pattern never does.
function findParenClose(str, i) {
  return scanParenClose(str, i, []);
}

// findParenClose's scan. `heredocTags` is shared with the scan of an enclosing
// unquoted `$( )`, so a heredoc opened in a nested one is consumed at the next
// newline wherever it falls.
function scanParenClose(str, i, heredocTags) {
  let depth = 1;
  // One frame per open `case`: st 'subj' (its word), 'in' (expects `in`), 'pat'
  // (a pattern list; pd = extglob `(` depth, start = no token of the list yet)
  // or 'body'. Only the top frame acts, and only at its own paren depth.
  const frames = [];
  let cmdPos = true;    // the next word is in command position
  let braceOk = false;  // `{` is reserved off command position (`f() {`, `function f {`)
  let fnName = false;   // the next word names a function (`function f`)
  let word = null;      // the word being read: { raw, quoted, first }
  const active = () => {
    const f = frames[frames.length - 1];
    return f && f.depth === depth ? f : null;
  };
  // A word part: `quoted` for a quoted, escaped or expanded part (never a keyword).
  const wordPart = (quoted) => {
    if (!word) {
      const f = active();
      word = { raw: '', quoted: false, first: !!(f && f.st === 'pat' && f.start) };
      if (f && f.st === 'pat') f.start = false;
    }
    if (quoted) word.quoted = true;
  };
  const endWord = () => {
    if (!word) return;
    const kw = word.quoted ? '' : word.raw;
    const first = word.first;
    word = null;
    let f = active();
    if (f && f.st === 'subj') { f.st = 'in'; return; }
    if (f && f.st === 'in') {
      if (kw === 'in') { f.st = 'pat'; f.start = true; f.pd = 0; return; }
      frames.pop();
      f = active();
    }
    if (f && f.st === 'pat') {
      if (first && kw === 'esac') { frames.pop(); cmdPos = false; }
      return;
    }
    if (fnName) { fnName = false; braceOk = true; cmdPos = false; return; }
    const brace = braceOk;
    braceOk = false;
    if (kw === '{' && brace) { cmdPos = true; return; }
    if (!cmdPos) return;
    if (kw === 'esac' && f && f.st === 'body') { frames.pop(); cmdPos = false; return; }
    if (kw === 'case') { frames.push({ depth, st: 'subj', pd: 0, start: false }); cmdPos = false; return; }
    if (kw === 'function') { fnName = true; cmdPos = false; return; }
    if (!CMD_POSITION_KEEP.has(kw)) cmdPos = false;
  };
  while (i < str.length) {
    const ch = str[i];
    if (ch === '\\') {
      if (str[i + 1] !== '\n') wordPart(true); // a backslash-newline is a line continuation
      i += 2;
      continue;
    }
    if (ch === '$' && str[i + 1] === '$') { wordPart(false); word.raw += '$$'; i += 2; continue; }
    if (ch === '$' && str[i + 1] === "'") { wordPart(true); i = ansiCEnd(str, i + 1) + 1; continue; }
    if (ch === "'") {
      wordPart(true);
      const j = str.indexOf("'", i + 1);
      i = j === -1 ? str.length : j + 1;
      continue;
    }
    if (ch === '"') {
      wordPart(true);
      i++;
      while (i < str.length && str[i] !== '"') {
        if (str[i] === '\\') { i += 2; continue; }
        if (str[i] === '$' && str[i + 1] === '(') { i = findParenClose(str, i + 2) + 1; continue; }
        if (str[i] === '`') {
          const j = str.indexOf('`', i + 1);
          i = j === -1 ? str.length : j + 1;
          continue;
        }
        i++;
      }
      i++;
      continue;
    }
    if (ch === '`') {
      wordPart(true);
      const j = str.indexOf('`', i + 1);
      i = j === -1 ? str.length : j + 1;
      continue;
    }
    if (ch === '$' && str[i + 1] === '(') {
      wordPart(true);
      i = scanParenClose(str, i + 2, heredocTags) + 1;
      continue;
    }
    const blank = ch === ' ' || ch === '\t';
    if (!blank && ch !== '\n' && !';&|()<>'.includes(ch)) {
      wordPart(false);
      word.raw += ch;
      i++;
      continue;
    }
    // A delimiter: end the word first, then read the delimiter under the resulting state.
    const arrayOpen = ch === '(' && word !== null && !word.quoted && /^[A-Za-z_][A-Za-z0-9_]*\+?=$/.test(word.raw);
    endWord();
    if (blank) { i++; continue; }
    let f = active();
    if (f && (f.st === 'subj' || f.st === 'in')) {
      if (ch === '\n' && f.st === 'in') { i++; continue; }
      frames.pop(); // bash rejects this; fall back to plain counting
    } else if (f && f.st === 'pat') {
      if (ch === '\n' || ch === '|') { i++; continue; }
      if (ch === '(') {
        if (f.start) f.start = false; else f.pd++;
        i++;
        continue;
      }
      if (ch === ')') {
        if (f.pd > 0) f.pd--;
        else { f.st = 'body'; cmdPos = true; }
        i++;
        continue;
      }
      frames.pop();
    } else if (f && f.st === 'body' && ch === ';') {
      const n = str.startsWith(';;&', i) ? 3 : str.startsWith(';;', i) || str.startsWith(';&', i) ? 2 : 0;
      if (n) {
        f.st = 'pat'; f.start = true; f.pd = 0;
        i += n;
        continue;
      }
    }
    if (ch === '<' && str[i + 1] === '<' && str[i + 2] !== '<') {
      const tag = readHeredocTag(str, i + 2);
      heredocTags.push(tag);
      i = tag.end;
      cmdPos = false;
      continue;
    }
    if (ch === '\n') {
      cmdPos = true;
      if (heredocTags.length) {
        i = consumeHeredocBodies(str, i + 1, heredocTags).end;
        heredocTags.length = 0;
        continue;
      }
      i++;
      continue;
    }
    if (ch === '<' || ch === '>' || (ch === '&' && str[i + 1] === '>')) {
      // A redirection operator, whole. `<<<`'s first `<` alone: the `<<` after it is
      // then read as above, as the depth counter always read it.
      let n = 1;
      if (ch === '&') n = str[i + 2] === '>' ? 3 : 2;
      else if (ch === '<' && (str[i + 1] === '&' || str[i + 1] === '>')) n = 2;
      else if (ch === '>' && (str[i + 1] === '>' || str[i + 1] === '&' || str[i + 1] === '|')) n = 2;
      cmdPos = false;
      i += n;
      continue;
    }
    if (ch === ';' || ch === '&' || ch === '|') {
      cmdPos = true;
      i += ch !== ';' && (str[i + 1] === ch || (ch === '|' && str[i + 1] === '&')) ? 2 : 1;
      continue;
    }
    if (ch === '(') {
      depth++;
      cmdPos = !arrayOpen;
      braceOk = false;
      i++;
      continue;
    }
    // ch === ')'
    depth--;
    if (depth === 0) return i;
    while (frames.length && frames[frames.length - 1].depth > depth) frames.pop();
    cmdPos = false;
    braceOk = true;
    i++;
  }
  return str.length;
}
""", 'case-aware-paren-close')

# L: the tokenizer (pass 1) moves to dhx/lib/shell-tokenize.js, ONE copy shared with the deny
# re-evaluator and the git destructive guard (dhx/lib/shell-commands.js). Sliced AFTER every
# transform above, so the module is byte-for-byte the tokenizer this guard ran before the split.
RULE = '// ' + '-' * 75 + '\n'
t0 = out.index(RULE + '// Bash command scan — pass 1: tokenizer\n')
t1 = out.index(RULE + '// Bash command scan — pass 2: per-segment evaluation\n')
tok_body = out[t0:t1]
assert out.count('function tokenize(') == 1 and 'function tokenize(' in tok_body, 'tokenizer slice'
TOK_HEADER = f"""// shell-tokenize.js — the shell tokenizer shared by dhx Bash guards.
//
// GENERATED — do not hand-edit. scripts/vendor-dhx-key-read-guard.py slices this section out
// of its dhx/dhx-key-read-guard.js build (vendored from GSD's hooks/gsd-secret-read-guard.js,
// gsd-hook-version {TAG.lstrip('v')}, sha256 {sha[:16]}…, plus the dhx per-word `subs` record).
// A parser fix goes into that script and both files are rebuilt together.
//
// Consumers: dhx/dhx-key-read-guard.js (key-read scan), dhx/lib/shell-commands.js (the deny
// re-evaluator in that same process, and the CLI dhx/dhx-git-destructive-guard.sh calls).

'use strict';

"""
TOK_FOOTER = '\nmodule.exports = { findParenClose, findBraceClose, readHeredocTag, consumeHeredocBodies, collectSubstitutions, tokenize };\n'
TOK_REQUIRE = (RULE + '// Bash command scan — pass 1: tokenizer (shared: dhx/lib/shell-tokenize.js)\n' + RULE +
               '\n// Node compile cache for the ./lib modules below (the deny re-evaluator is most of the\n' +
               '// per-call compile work): best effort, never fatal. hooks docs/decisions.md 2026-10-07.\n' +
               '// Never under procfs: node 24\'s recursive mkdir loops forever there (measured — every Bash\n' +
               '// call would hang), so the nearest existing ancestor is realpath\'d and /proc refused.\n' +
               'try {\n' +
               '  const ccDir = path.resolve(process.env.DHX_NODE_COMPILE_CACHE ||\n' +
               '    path.join(process.env.XDG_CACHE_HOME || path.join(os.homedir(), \'.cache\'), \'dhx\', \'node-compile-cache\'));\n' +
               '  let anc = ccDir;\n' +
               '  while (!fs.existsSync(anc) && path.dirname(anc) !== anc) anc = path.dirname(anc);\n' +
               '  if (!/^\\/proc(?:\\/|$)/.test(fs.realpathSync(anc))) require(\'module\').enableCompileCache(ccDir);\n' +
               '} catch { /* an older node, or an unwritable cache: compile as before */ }\n' +
               'const { tokenize } = require(\'./lib/shell-tokenize.js\');\n' +
               '// The deny re-evaluator (see header) runs on the same tokenizer.\n' +
               'const denyRules = require(\'./lib/deny-rules.js\');\n\n')
out = out[:t0] + TOK_REQUIRE + out[t1:]
# M: the deny re-evaluation runs on every Bash payload, BEFORE the key-read prefilter's allow.
out = once(out, "    if (command === '' || !bashPrefilter(command)) allow(undefined);\n",
           "    if (command !== '') {\n"
           "      const cwd = typeof data.cwd === 'string' && data.cwd !== '' ? data.cwd : process.cwd();\n"
           "      const verdict = denyRules.evaluate(command, process.env, cwd);\n"
           "      if (verdict) deny(verdict.reason);\n"
           "    }\n"
           "    if (command === '' || !bashPrefilter(command)) allow(undefined);\n", 'deny-reeval-call')
TOK_DST = DST.parent / 'lib' / 'shell-tokenize.js'

TOK_DST.parent.mkdir(parents=True, exist_ok=True)
TOK_DST.write_text(TOK_HEADER + tok_body + TOK_FOOTER)
DST.write_text(out)
print(f'wrote {DST} ({len(out.splitlines())} lines) + {TOK_DST} from {src_name} sha {sha[:16]}')
