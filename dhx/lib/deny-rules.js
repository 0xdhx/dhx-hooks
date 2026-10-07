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
// opaque body) — the forms CC's matcher cannot see. A plain command is left to CC, which reads
// the same file. With zero Bash deny rules nothing is denied.
//
// Settings: DHX_DENY_SETTINGS=<path>, else ${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json
// (CCS: a symlink to ~/.ccs/shared/settings.json). Probe: tests/probes/probe-shell-commands.js,
// tests/probes/probe-deny-rule-reeval.js.

'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { tokenize } = require('./shell-tokenize.js');
const { extractCommands } = require('./shell-commands.js');

// Constructs whose presence makes the scoped fail-closed apply (see header).
const SCOPE_MARKERS = ['body', 'find-exec', 'path-assign', 'opaque'];
// Raw-text fallback for the same scope when extraction itself failed.
const WRAP_HINT_RE = /\b(?:eval|bash|sh|zsh|dash|ksh|su|xargs|env|flock|script|watch|find)\b|\bPATH\+?=/;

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

// [{ raw, rule }] for every Bash deny rule. Throws when the file cannot be read or parsed.
function loadBashDenyRules(file) {
  const settings = JSON.parse(fs.readFileSync(file, 'utf8'));
  const deny = settings && settings.permissions && Array.isArray(settings.permissions.deny) ? settings.permissions.deny : [];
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

function opaqueReason(o, n, file) {
  const route = o.via.length ? o.via.join(' > ') : 'wrapped';
  return wrap(`Deny-rule guard: the ${route} body here is built at runtime ` +
    `(\`${clip(oneLine(o.text), 50)}\`), so it cannot be checked against the live deny list ` +
    `(${n} Bash rule${n === 1 ? '' : 's'} in ${file}).\n` +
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

// null when the command may run; otherwise { code, reason }. Never throws.
function evaluate(command, env = process.env) {
  try {
    const file = resolveSettingsPath(env);
    const ex = extractCommands(command);
    const scoped = SCOPE_MARKERS.some((m) => ex.markers.has(m));
    let rules;
    try { rules = loadBashDenyRules(file); } catch (err) {
      return scoped ? { code: 'settings-unreadable', reason: unreadableReason(realOrSame(file), err) } : null;
    }
    if (!rules.length) return null;
    for (const c of ex.commands) {
      const cand = c.words.join(' ');
      for (const r of rules) {
        if (matchRule(r.rule, cand)) {
          return { code: 'rule', rule: r.raw, reason: ruleReason(r, cand, c.via, realOrSame(file)) };
        }
      }
    }
    for (const c of ex.commands) {
      if (c.unresolvedAt === undefined) continue;
      const prefix = c.words.slice(0, c.unresolvedAt).join(' ');
      for (const r of rules) {
        if (couldMatch(r.rule, prefix)) {
          return { code: 'arg-undeterminable', rule: r.raw, reason: unknownArgReason(r.raw, c, realOrSame(file)) };
        }
      }
    }
    if (ex.opaque.length) {
      return { code: 'body-undeterminable', reason: opaqueReason(ex.opaque[0], rules.length, realOrSame(file)) };
    }
    return null;
  } catch (err) {
    return WRAP_HINT_RE.test(String(command)) ? { code: 'internal-error', reason: internalReason(err) } : null;
  }
}

module.exports = { parseRule, matchRule, wildcardRegex, literalHead, couldMatch, loadBashDenyRules, resolveSettingsPath, evaluate };
