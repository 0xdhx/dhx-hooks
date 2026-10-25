#!/usr/bin/env node
// dhx-dispatch-record.js — PreToolUse Agent|Task: append one record each time a GSD executor is
// handed a plan, so a footer can say "14-32 was handed to an executor 10 min ago".
// Patterns: HP-011, HP-017
//
// WHY: dhx footers compute their route from disk and flags. A running executor has no SUMMARY yet,
// so `/dhx:plan 14 --surgical` closed on `/dhx:execute 14 — selects 14-32` while an executor was
// still running 14-32 (barca, 2026-10-24). A running and a crashed executor leave the same disk
// trace, and GSD's dispatch sentinel records `"plan":null`. Nothing said which plan was handed out.
// Ruling: ~/repos/skills docs/decisions/2026-10-24-footer-spawn-record-and-execute-gate.md (F1).
//
// WHAT: when a `gsd-executor` dispatch carries GSD's `[gsd:dispatch phase="…" plan="…"]` marker
// (both execute-phase dispatch templates embed it in the prompt), append ONE JSON line to
//   <git common dir>/dhx/dispatch-record.jsonl
//   {"v":1,"at":"<ISO>","phase":"14","plan":"14-32","session":"<uuid>","tool_use_id":"toolu_…",
//    "background":false,"isolation":"worktree"}
// The git COMMON dir, so the orchestrator's primary and every worktree lane read one file.
//
// A RECORD, NOT A LOCK. Nothing releases, expires or clears it, so nothing needs clearing; readers
// print it as a dated fact and leave the judgment to the reader (a 7-day-old record reads as 7 days
// old). An ABSENT record proves nothing: a dispatch through any other path (no marker, another
// subagent type, a host without this hook) writes none, so no reader may print "free" from absence.
//
// Spawn-time knowledge (measured 2026-10-24 on a real worktree spawn): the PreToolUse payload has
// tool_input.prompt (marker verbatim), session_id, cwd and tool_use_id — no agent id and no worktree
// path. SubagentStart has the worktree but neither the prompt nor tool_use_id, so it cannot be
// joined to the plan. Hence plan, phase, session, time and tool_use_id only.
//
// THE MARKER GRAMMAR IS NOT OURS. GSD's ~/.claude/hooks/lib/dispatch-identity.js owns it; this hook
// requires that module and never re-implements the regex. Only a `source: 'marker'` parse with a
// plan counts: the prose fallback returns plan null by design (a different id namespace).
// Module absent or unloadable → write nothing.
//
// Readers: ~/repos/skills dhx-shared/lib/dispatch-record.cjs (the fence facts in run-facts.sh and
// plan-set-delta.cjs `select`, and /dhx:execute's Pre-spawn audit). The path and field names above
// are the contract between the two repos.
//
// NEVER BLOCKS, NEVER SPEAKS: exit 0 on every path, nothing on stdout (stdout would become model
// context on every executor spawn). A failure goes to stderr, which CC keeps out of the transcript.
// Kill switch: DHX_DISPATCH_RECORD=0.
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');

// The isolation guard's own executor set (gsd-agent-isolation-guard.js EXECUTOR_SUBAGENT_TYPES).
const EXECUTOR_TYPES = new Set(['gsd-executor']);

function done(msg) {
  if (msg) process.stderr.write(`dhx-dispatch-record: ${msg}\n`);
  process.exit(0);
}

function identityModule() {
  const home = process.env.DHX_DISPATCH_IDENTITY_HOME || os.homedir();
  try { return require(path.join(home, '.claude', 'hooks', 'lib', 'dispatch-identity.js')); }
  catch { return null; }
}

function git(cwd, args) {
  return execFileSync('git', ['-C', cwd, ...args], { encoding: 'utf8', timeout: 2000, stdio: ['ignore', 'pipe', 'ignore'] }).trim();
}

function main(input) {
  if (process.env.DHX_DISPATCH_RECORD === '0') done();
  let data;
  try { data = JSON.parse(input); } catch { done(); }
  if (!data || (data.tool_name !== 'Agent' && data.tool_name !== 'Task')) done();
  const ti = (data.tool_input && typeof data.tool_input === 'object') ? data.tool_input : {};
  if (!EXECUTOR_TYPES.has(ti.subagent_type)) done();

  const mod = identityModule();
  if (!mod || typeof mod.parseDispatchIdentity !== 'function') done('dispatch-identity.js unavailable — no record');
  // Prompt first, description as fallback: the isolation guard's order.
  const id = mod.parseDispatchIdentity(ti.prompt, ti.description);
  if (id.source !== 'marker' || !id.plan) done();

  const cwd = typeof data.cwd === 'string' && data.cwd ? data.cwd : process.cwd();
  let top, common;
  try {
    top = git(cwd, ['rev-parse', '--show-toplevel']);
    common = path.resolve(cwd, git(cwd, ['rev-parse', '--git-common-dir']));
  } catch { done(); }
  // A GSD project only: readers look nowhere else, so a record elsewhere is noise.
  if (!fs.existsSync(path.join(top, '.planning'))) done();

  const rec = {
    v: 1,
    at: new Date().toISOString(),
    phase: id.phase,
    plan: id.plan,
    session: typeof data.session_id === 'string' ? data.session_id : null,
    tool_use_id: typeof data.tool_use_id === 'string' ? data.tool_use_id : null,
    background: ti.run_in_background === true,
    isolation: typeof ti.isolation === 'string' ? ti.isolation : null,
  };
  try {
    const dir = path.join(common, 'dhx');
    fs.mkdirSync(dir, { recursive: true });
    // One short line per O_APPEND write: concurrent spawns in one wave cannot interleave mid-line.
    fs.appendFileSync(path.join(dir, 'dispatch-record.jsonl'), `${JSON.stringify(rec)}\n`);
  } catch (e) { done(`append failed: ${e.code || e.message}`); }
  done();
}

let input = '';
const stdinTimeout = setTimeout(() => done(), 3000);
process.stdin.setEncoding('utf8');
process.stdin.on('data', (c) => { input += c; });
process.stdin.on('end', () => { clearTimeout(stdinTimeout); try { main(input); } catch (e) { done(`crash: ${e.message}`); } });
