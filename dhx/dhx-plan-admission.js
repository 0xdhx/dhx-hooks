#!/usr/bin/env node
// dhx-plan-admission.js — PreToolUse Agent|Task: refuse a tagged executor dispatch of a plan that may
// not run there or may not run yet.
// Patterns: HP-011, HP-017
//
// WHY: a plan can need the lane's own HEAD, dispatch a grader through the Agent tool (gsd-executor has
// none), or be held until its release, and execute-phase.md consults the shared check before work
// starts. A check the orchestrator runs is one it can skip, so this hook is the independent backstop on
// the one path it can see. Rulings: ~/repos/<skills-monorepo> docs/decisions/2026-11-05-plan-placement-and-hold-
// admission.md, and 2026-11-29-execute-bare-run-stops.md clause 8 (a refusal holds back only the
// refused plan and its dependents).
//
// WHAT: read GSD's `[gsd:dispatch phase="…" plan="…"]` tag, ask the shared evaluator
// (~/.claude/dhx-shared/lib/plan-admission.cjs, `checkPlan` on the executor path) about that plan in the
// dispatching orchestrator's own repo and worktree, and exit 2 with the refusal on stderr.
//
//   no tag at all                     → ALLOWED. Only execute-phase.md and executor-isolation-dispatch.md
//                                       write the tag; quick.md, quick-batch and audit-fix.md also spawn
//                                       gsd-executor, and refusing them would break those flows.
//   tag, but not an executor dispatch → allowed. A reviewer may quote a tag. "Executor" is gsd-executor or
//                                       the resolved plan's own agent_hint, the only route to a specialist.
//   tags that conflict                → refused with a diagnostic, scheduling nothing further
//   a tag that cannot be resolved     → refused with a diagnostic, scheduling nothing further: malformed,
//                                       an unreadable phase, or an evaluator or identity module that will
//                                       not load
//   a plan the phase lacks            → refused as unresolved (the evaluator's `unresolved` refusal), the
//                                       same fail-closed text: nothing can vouch for it
//   a refusal of the whole phase      → refused with the same fail-closed text: a hold that cannot be read
//                                       binds every plan (the evaluator marks it scope: 'phase'), so there
//                                       is no independent work to keep running
//   a refused plan                    → refused, naming why and what releases it; the run holds back
//                                       that plan and the plans that depend on it and keeps running
//                                       independent work
//   a permitted plan                  → allowed, silently, a met admission hold included: checkPlan's
//                                       `met` is never printed
//
// THE TAG GRAMMAR IS NOT OURS: GSD's ~/.claude/hooks/lib/dispatch-identity.js owns it, and THE RULES ARE
// NOT OURS EITHER: the evaluator lives in ~/repos/<skills-monorepo>. This hook holds neither a regex nor a field.
//
// A denied dispatch still reaches dhx-dispatch-record.js, which runs beside this hook and cannot see
// the refusal, so a refused plan can show one `OBSERVED:` line with no executor behind it.
//
// Exit 0 silent on every allow (stdout would become model context). Exit 2 on a refusal: stderr goes to
// the model. Kill switch: DHX_PLAN_ADMISSION=0.
'use strict';

const os = require('os');
const path = require('path');

const TAG = '[gsd:dispatch';

function allow() { process.exit(0); }

function refuse(lines) {
  process.stderr.write(`${lines.join('\n')}\n`);
  process.exit(2);
}

function load(file) {
  try { return require(file); } catch { return null; }
}

function identityModule() {
  const home = process.env.DHX_DISPATCH_IDENTITY_HOME || os.homedir();
  const mod = load(path.join(home, '.claude', 'hooks', 'lib', 'dispatch-identity.js'));
  return mod && typeof mod.parseDispatchIdentity === 'function' ? mod : null;
}

function admissionModule() {
  const file = process.env.DHX_PLAN_ADMISSION_LIB
    || path.join(os.homedir(), '.claude', 'dhx-shared', 'lib', 'plan-admission.cjs');
  const mod = load(file);
  return mod && typeof mod.checkPlan === 'function' ? mod : null;
}

// Every tag occurrence, read one at a time through GSD's parser: a slice ends at the next occurrence so
// a malformed tag cannot borrow the well-formed one after it. Returns {tags: ['phase|plan'], bad: n}.
function readTags(mod, texts) {
  const tags = new Set();
  let bad = 0;
  for (const text of texts) {
    if (typeof text !== 'string') continue;
    let at = text.indexOf(TAG);
    while (at >= 0) {
      const next = text.indexOf(TAG, at + TAG.length);
      const id = mod.parseDispatchIdentity(text.slice(at, next < 0 ? undefined : next));
      if (id.source === 'marker' && id.phase && id.plan) tags.add(`${id.phase}|${id.plan}`);
      else bad++;
      at = next;
    }
  }
  return { tags: [...tags], bad };
}

function main(input) {
  if (process.env.DHX_PLAN_ADMISSION === '0') allow();
  let data;
  try { data = JSON.parse(input); } catch { allow(); }
  if (!data || (data.tool_name !== 'Agent' && data.tool_name !== 'Task')) allow();
  const ti = (data.tool_input && typeof data.tool_input === 'object') ? data.tool_input : {};
  const texts = [ti.prompt, ti.description];
  if (!texts.some((t) => typeof t === 'string' && t.includes(TAG))) allow();

  const type = typeof ti.subagent_type === 'string' ? ti.subagent_type : '';
  const isExecutor = type === 'gsd-executor';
  const unresolved = (why) => {
    refuse([`dhx-plan-admission: refused this executor dispatch: ${why}.`,
      'Fault: nothing can vouch for this plan, so do not retry it. Schedule nothing further, reconcile what already launched, and report this to the operator.',
      'Kill switch, for the operator only: DHX_PLAN_ADMISSION=0.']);
  };

  // A plan we cannot read names no specialist, so only gsd-executor is refused on what follows.
  const ident = identityModule();
  if (!ident) { if (!isExecutor) allow(); return unresolved('GSD\'s dispatch-identity.js will not load, so its tag cannot be read'); }
  const lib = admissionModule();
  if (!lib) { if (!isExecutor) allow(); return unresolved('the shared plan-admission check will not load'); }
  const { tags, bad } = readTags(ident, texts);
  if (bad) { if (!isExecutor) allow(); return unresolved('its [gsd:dispatch] tag names no phase and plan'); }

  const repo = typeof data.cwd === 'string' && data.cwd ? data.cwd : process.cwd();
  const results = [];
  for (const tag of tags) {
    const [phase, plan] = tag.split('|');
    try { results.push({ plan, ...lib.checkPlan({ repo, phase, plan, path: 'executor' }) }); }
    catch (e) { results.push({ plan, error: e.message }); }
  }
  const routed = results.some((r) => r.record && r.record.agent_hint === type);
  if (!isExecutor && !routed) allow();
  if (tags.length > 1) return unresolved(`its tags conflict (${tags.map((t) => t.split('|')[1]).join(', ')})`);
  const r = results[0];
  if (r.error) return unresolved(`phase and plan ${r.plan} cannot be read (${r.error})`);
  if (r.allow) allow();
  // A plan the phase does not have comes back as a refusal, not a throw: it fails closed like an
  // unreadable phase, never through the hold-back text below.
  const lost = r.refusals.filter((x) => x.kind === 'unresolved');
  if (lost.length) return unresolved(lost.map((x) => x.text).join('; '));
  // A refusal of the whole phase (a hold that cannot be read) stands against every other dispatch too, so
  // the run has no independent work left: it stops like an unresolved plan, never through the text below.
  const phaseWide = r.refusals.filter((x) => x.scope === 'phase');
  if (phaseWide.length) return unresolved(`every plan in phase ${tags[0].split('|')[0]} is refused, ${r.plan} included: ${phaseWide.map((x) => x.text).join('; ')}`);
  refuse([`dhx-plan-admission: refused the executor dispatch of ${r.plan}.`,
    ...r.refusals.map((x) => `  ${x.kind}: ${x.text}`),
    `Hold back ${r.plan} and the plans that depend on it, and keep running independent work. Do not retry it through another route; report it at the run's end with what releases it.`]);
}

let input = '';
const stdinTimeout = setTimeout(() => allow(), 3000);
process.stdin.setEncoding('utf8');
process.stdin.on('data', (c) => { input += c; });
process.stdin.on('end', () => { clearTimeout(stdinTimeout); main(input); });
