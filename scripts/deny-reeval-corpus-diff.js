#!/usr/bin/env node
// deny-reeval-corpus-diff.js — the deny re-evaluator's verdict, BEFORE vs AFTER a change, over every
// call in a Bash-call corpus (scripts/bash-call-corpus.py). A guard change is measured here before it
// ships: every call whose verdict moves is a new refusal to justify or a refusal it no longer makes.
//
//   node scripts/deny-reeval-corpus-diff.js --base <libdir> --cand <libdir> --corpus <file.jsonl>
//        [--settings <settings.json>] [--examples 8]
//
// <libdir> holds deny-rules.js and its siblings (shell-commands.js, shell-tokenize.js) — e.g. a
// `git show <rev>:dhx/lib/<f>` export for the baseline and a scratch candidate dir. --settings is the
// user settings file whose Bash deny rules apply (default: $CLAUDE_CONFIG_DIR/settings.json, else
// ~/.claude/settings.json); managed settings are pinned off so both sides judge the same rule set.
// Each call is judged in its recorded cwd. Prints the corpus size, then one entry per verdict
// transition ("allow -> dd-device", "rule Bash(x) -> allow", …) with a count and examples; `{}` means
// nothing moved.
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const readline = require('readline');

const args = {};
for (let i = 2; i < process.argv.length; i += 2) args[process.argv[i].replace(/^--/, '')] = process.argv[i + 1];
for (const k of ['base', 'cand', 'corpus']) {
  if (!args[k]) { console.error(`deny-reeval-corpus-diff: --${k} is required (see header)`); process.exit(2); }
}
const settings = args.settings ||
  path.join(process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude'), 'settings.json');
const examples = Number(args.examples || 8);
const A = require(path.resolve(args.base, 'deny-rules.js'));
const B = require(path.resolve(args.cand, 'deny-rules.js'));
if (A === B) { console.error('deny-reeval-corpus-diff: --base and --cand resolve to the same module'); process.exit(2); }
const env = { ...process.env, DHX_DENY_SETTINGS: settings, DHX_DENY_MANAGED_DIR: '/nonexistent-dhx-managed' };
delete env.CLAUDE_PROJECT_DIR;

const key = (v) => (v ? v.code + (v.rule ? ` ${v.rule}` : '') : 'allow');
const moved = {};
let n = 0;
readline.createInterface({ input: fs.createReadStream(args.corpus) })
  .on('line', (line) => {
    if (!line.trim()) return;
    const o = JSON.parse(line);
    const c = typeof o === 'string' ? o : o.c;
    const cwd = (o && o.cwd) || undefined;
    n++;
    const ka = key(A.evaluate(c, env, cwd));
    const kb = key(B.evaluate(c, env, cwd));
    if (ka === kb) return;
    const t = (moved[`${ka} -> ${kb}`] ||= { n: 0, ex: [] });
    t.n++;
    if (t.ex.length < examples) t.ex.push(`${cwd || ''} :: ${c.replace(/\s+/g, ' ').slice(0, 160)}`);
  })
  .on('close', () => {
    if (n === 0) { console.error(`deny-reeval-corpus-diff: ${args.corpus} holds no calls`); process.exit(1); }
    console.log(`${n} calls`);
    console.log(JSON.stringify(moved, null, 1));
  });
