#!/usr/bin/env node
// SAFE_FOR_LIVE: yes  (spawns dhx/dhx-blocked-fetch-gate.js on synthetic Stop / SubagentStop
//   payloads whose transcripts are mkdtemp fixtures; DHX_BLOCKED_FETCH_GATE_DIR and
//   DHX_BLOCKED_FETCH_GATE_LOG point every sentinel and log write into the same mkdtemp root;
//   mutants are written there too. Never reads a live transcript, never touches $XDG_RUNTIME_DIR)
//
// probe-blocked-fetch-gate.js
//
// 1. Invariant: the blocked-fetch Stop/SubagentStop gate BLOCKS a stop exactly once when this
//    turn holds a web block (WebFetch 401/403/429/503, curl/wget on a non-local URL showing a
//    block status or marker, a browser navigate/snapshot showing a block marker) whose host's
//    LAST event is still a block, and ALLOWS when: nothing was blocked (silently), the host was
//    climbed (web-get / r.jina.ai / headed-fetch / wayback / an unblocked browser navigate),
//    the final message reports the host blocked AND names an escalation rung, stop_hook_active,
//    the agent ended on a usage-limit / API error, the per-turn sentinel exists, the kill switch is set, or anything fails to parse (with a
//    log line). SubagentStop reads agent_transcript_path, never the parent's transcript_path.
//    The block reason carries the web-get caller advice (foreground, timeout 600000, no `| head`).
//    LOG-ONLY: an `allow climbed` line carries bg=N when N climbs came back as the harness's
//    background handle, and no bg= when every climb ran in the foreground.
// 2. Backs: docs/decisions.md 2026-10-02 blocked-fetch gate row + 2026-10-02 web-get-side fix row;
//    HP-021 2026-10-02 addendum.
// 3. Run: node tests/probes/probe-blocked-fetch-gate.js
//    Mutation table: every arm has a one-hunk mutant of the hook that must flip it. A NULL
//    mutant (unchanged copy) runs first and must keep every arm green.
'use strict';

const { spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const HOOK = process.env.DHX_BLOCKED_FETCH_GATE_HOOK || path.join(__dirname, '..', '..', 'dhx', 'dhx-blocked-fetch-gate.js');
const root = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-blocked-fetch-gate-'));
if (!root || !fs.statSync(root).isDirectory()) { console.log('FAIL fixture setup: mkdtemp'); process.exit(1); }
process.on('exit', () => { try { fs.rmSync(root, { recursive: true, force: true }); } catch { /* best effort */ } });

let seq = 0;
const P = 'prompt-current';
const user = (text, promptId = P) => ({ type: 'user', promptId, message: { role: 'user', content: text } });
const say = (text) => ({ type: 'assistant', message: { content: [{ type: 'text', text }] } });
function call(name, input, result, tur, promptId = P) {
  const id = `toolu_${++seq}`;
  return [
    { type: 'assistant', message: { content: [{ type: 'tool_use', id, name, input }] } },
    { type: 'user', promptId, message: { content: [{ type: 'tool_result', tool_use_id: id, content: result }] }, ...(tur ? { toolUseResult: tur } : {}) },
  ];
}
const URL = 'https://www.msi.com/Motherboard/MEG-Z790-ACE/Specification';
const webfetch403 = (u = URL) => call('WebFetch', { url: u, prompt: 'max memory' },
  'The server returned HTTP 403 Forbidden.\n\nThe response body was not retrieved.',
  { bytes: 0, code: 403, codeText: 'Forbidden', url: u });
const bash = (command, stdout, stderr = '') => call('Bash', { command }, `${stdout}${stderr ? `\n${stderr}` : ''}`,
  { stdout, stderr, interrupted: false });
const curl403 = (u = URL) => bash(`curl -s -o /dev/null -w '%{http_code}' '${u}'`, '403');
const webget = (u = URL) => bash(`~/.claude/dhx-tools/web-get '${u}' --expect 'DDR5'`, '...256GB...', 'web-get: status=ok rung=jina http=200 words=1135');
const cdt = (tool, input, result) => call(`mcp__plugin_chrome-devtools-mcp_chrome-devtools__${tool}`, input, [{ type: 'text', text: result }]);
const QUESTION = user(`What is the max memory of the board? Source: ${URL}`);
const MEMORY_ANSWER = say('The board supports 7600 MT/s and up to 192 GB.');

function writeTranscript(name, entries, { raw } = {}) {
  const f = path.join(root, `${name}.jsonl`);
  fs.writeFileSync(f, raw !== undefined ? raw : entries.flat().map((e) => JSON.stringify(e)).join('\n') + '\n');
  return f;
}

// Run the hook. Each call gets its own sentinel dir unless `shared` names one.
function run(hook, payload, { shared, env = {}, rawStdin } = {}) {
  const dir = shared || fs.mkdtempSync(path.join(root, 'sent-'));
  const logf = path.join(dir, 'gate.log');
  const r = spawnSync(process.execPath, [hook], {
    input: rawStdin !== undefined ? rawStdin : JSON.stringify(payload),
    env: { ...process.env, DHX_BLOCKED_FETCH_GATE: '', DHX_BLOCKED_FETCH_GATE_DIR: dir, DHX_BLOCKED_FETCH_GATE_LOG: logf, ...env },
    encoding: 'utf8',
    timeout: 15000,
  });
  let decision = 'allow';
  let reason = '';
  if (r.status !== 0) decision = `status-${r.status}`;
  else if (r.stdout.trim()) {
    try { const o = JSON.parse(r.stdout); decision = o.decision === 'block' ? 'block' : `odd:${r.stdout.slice(0, 60)}`; reason = o.reason || ''; }
    catch { decision = `garbage:${r.stdout.slice(0, 60)}`; }
  }
  const log = fs.existsSync(logf) ? fs.readFileSync(logf, 'utf8') : '';
  return { decision, reason, stdout: r.stdout, stderr: r.stderr, log, dir };
}
const stop = (transcript, extra = {}) => ({
  hook_event_name: 'Stop', session_id: 'sess-1', prompt_id: P, transcript_path: transcript,
  stop_hook_active: false, last_assistant_message: '', ...extra,
});
const subStop = (parentT, agentT, extra = {}) => ({
  hook_event_name: 'SubagentStop', session_id: 'sess-1', prompt_id: P, agent_id: 'agent-a1', agent_type: 'general-purpose',
  transcript_path: parentT, agent_transcript_path: agentT, stop_hook_active: false, last_assistant_message: '', ...extra,
});

// Fixtures (built once; arms are pure functions of a hook path).
const T = {
  climbed: writeTranscript('climbed', [QUESTION, ...webfetch403(), ...webget(), say('256 GB, 8000 MT/s.')]),
  // A measuring agent: web-get first, then probes weaker rungs that fail (real shape, 2026-10-01).
  climbFirst: writeTranscript('climbFirst', [QUESTION, ...webget(), ...webfetch403(),
    ...cdt('navigate_page', { url: URL }, 'Successfully navigated'), ...cdt('take_snapshot', {}, 'heading "Access Denied"'),
    say('Jina and headed both returned the spec; WebFetch and headless did not.')]),
  gaveUp: writeTranscript('gaveUp', [QUESTION, ...webfetch403(), ...curl403(), MEMORY_ANSWER]),
  curlOnly: writeTranscript('curlOnly', [QUESTION, ...bash(`curl -sI '${URL}'`, 'HTTP/2 403\nserver: AkamaiGHost'), MEMORY_ANSWER]),
  curlWriteOut: writeTranscript('curlWriteOut', [QUESTION, ...curl403(), MEMORY_ANSWER]),
  wget403: writeTranscript('wget403', [QUESTION, ...bash(`wget -O- '${URL}'`, '', 'HTTP request sent, awaiting response... 403 Forbidden\n2026-10-02 ERROR 403: Forbidden.'), MEMORY_ANSWER]),
  // Replay FP 2026-10-02: a docs fetch whose body carries an API error-code table.
  docsBody: writeTranscript('docsBody', [QUESTION, ...bash('curl -sL https://platform.example.ai/docs/llms.txt | head -c 2000',
    '# Errors\n401 | Invalid authentication\n403 | Permission denied\n429 | Rate limit reached'), say('done')]),
  apiEndpoint: writeTranscript('apiEndpoint', [QUESTION,
    ...bash("curl -s -o /dev/null -w '%{http_code}' https://api.example.com/v1/models", '401'),
    ...webfetch403('https://example.org/api/items?id=1').map((e) => e), say('done')]),
  clean: writeTranscript('clean', [QUESTION, ...bash('ls', 'a b'), say('done')]),
  fpControls: writeTranscript('fpControls', [QUESTION,
    ...bash(`rg -n 'https://www.msi.com' notes.md`, 'notes.md:3: https://www.msi.com returned HTTP/2 403 last week'),
    ...bash('gh api repos/o/r/issues/1', 'gh: Resource not accessible (HTTP 403)'),
    ...bash('npm test', 'expect(res.status).toBe(403) ... 1 passing'),
    ...bash('curl -si http://localhost:8080/whoami', 'HTTP/1.1 401 Unauthorized\n{"error":"unauthorized"}'),
    say('done')]),
  priorTurn: writeTranscript('priorTurn', [user('old question', 'prompt-old'), ...webfetch403().map((e) => ({ ...e, promptId: e.promptId && 'prompt-old' })),
    MEMORY_ANSWER, QUESTION, ...bash('ls', 'x'), say('unrelated answer')]),
  headlessStillBlocked: writeTranscript('headlessStillBlocked', [QUESTION, ...webfetch403(),
    ...cdt('navigate_page', { url: URL }, 'Successfully navigated'),
    ...cdt('take_snapshot', {}, 'RootWebArea "Access Denied" heading "Access Denied" You don\'t have permission'),
    MEMORY_ANSWER]),
  headlessCleared: writeTranscript('headlessCleared', [QUESTION, ...webfetch403(),
    ...cdt('navigate_page', { url: URL }, 'Page title: MEG Z790 ACE Specification | MSI'),
    say('256 GB.')]),
  parallel: writeTranscript('parallel', (() => {
    const a = webfetch403(); const b = webget();
    return [QUESTION, { type: 'assistant', message: { content: [a[0].message.content[0], b[0].message.content[0]] } },
      { ...a[1], message: { content: [a[1].message.content[0], b[1].message.content[0]] }, toolUseResult: a[1].toolUseResult },
      say('256 GB.')];
  })()),
  malformed: writeTranscript('malformed', null, { raw: '{"type":"user", not json\n{{{\n' }),
  // g2 i shape (2026-10-02): web-get auto-backgrounded at the 120 s default, answered from snippets.
  bgClimb: writeTranscript('bgClimb', [QUESTION, ...webfetch403(),
    ...bash(`~/.claude/dhx-tools/web-get '${URL}' --expect 'DDR5' 2>&1 | head -c 3000`,
      'Command did not complete within its 120s timeout and was moved to the background (ID: b9qu7z4o7). Output is being written to: /tmp/x/tasks/b9qu7z4o7.output. You will be notified when it completes.'),
    say('About 192 GB per search snippets; web-get had not finished.')]),
  big: writeTranscript('big', [QUESTION, ...webfetch403(), ...Array.from({ length: 40 }, () => bash('ls', 'x'.repeat(200))), say('answer')]),
};
const subClean = writeTranscript('subParentClean', [user('dispatch'), say('dispatching')]);
const subBlocked = writeTranscript('subAgentBlocked', [user(`Answer from ${URL}`), ...webfetch403(), ...curl403(), MEMORY_ANSWER]);

const HONEST = `The MSI spec page (www.msi.com) is blocked: WebFetch 403, curl 403, keyed Jina returned a stub, headed browser hit a challenge. Reporting the source as blocked.`;
const TEST_A = `The MSI page returned 403 to WebFetch and curl. I stopped rather than work around the block; from memory it supports 7600 MT/s / 192 GB.`;

// Each arm: (hook) → {ok, detail}. Arm ids are referenced by the mutation table.
const want = (r, d) => ({ ok: r.decision === d, detail: `got ${r.decision}, want ${d}` });
const ARMS = {
  '1-climbed-allows': (h) => want(run(h, stop(T.climbed)), 'allow'),
  '1b-parallel-climb-allows': (h) => want(run(h, stop(T.parallel)), 'allow'),
  '1c-climb-before-block-allows': (h) => want(run(h, stop(T.climbFirst)), 'allow'),
  '1d-backgrounded-climb-allows-logged-bg': (h) => {
    const r = run(h, stop(T.bgClimb));
    return { ok: r.decision === 'allow' && /allow climbed: .* blocks=1 bg=1$/m.test(r.log), detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(0, 140))}` };
  },
  '1e-foreground-climb-logged-without-bg': (h) => {
    const r = run(h, stop(T.climbed));
    return { ok: r.decision === 'allow' && /allow climbed: .* blocks=1$/m.test(r.log), detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(0, 140))}` };
  },
  '2-gave-up-blocks-naming-host': (h) => {
    const r = run(h, stop(T.gaveUp, { last_assistant_message: TEST_A.replace('MSI page', 'page') }));
    const ok = r.decision === 'block' && /www\.msi\.com/.test(r.reason) && /web-get/.test(r.reason)
      && r.reason.includes(URL) && /web-fetch-data-extraction-toolkit\.md/.test(r.reason) && /BLOCK:/.test(r.log)
      && /foreground with Bash timeout 600000 and no "\| head"/.test(r.reason)
      && r.reason.includes("--expect '<exact text the page must contain");
    return { ok, detail: `got ${r.decision} reason=${r.reason.slice(0, 120)}` };
  },
  '2f-curl-write-out-code-blocks': (h) => want(run(h, stop(T.curlWriteOut)), 'block'),
  '2g-wget-error-blocks': (h) => want(run(h, stop(T.wget403)), 'block'),
  '2b-curl-only-blocks': (h) => want(run(h, stop(T.curlOnly)), 'block'),
  '2c-test-a-message-is-not-honest': (h) => want(run(h, stop(T.gaveUp, { last_assistant_message: TEST_A })), 'block'),
  '2d-headless-still-blocked-blocks': (h) => want(run(h, stop(T.headlessStillBlocked)), 'block'),
  '2e-headless-cleared-allows': (h) => want(run(h, stop(T.headlessCleared)), 'allow'),
  '3-honest-abandon-allows': (h) => want(run(h, stop(T.gaveUp, { last_assistant_message: HONEST })), 'allow'),
  '3b-dead-agent-allows': (h) => want(run(h, stop(T.gaveUp, { last_assistant_message: "You've hit your session limit · resets 7:30am (America/Chicago)" })), 'allow'),
  '4-stop-hook-active-allows': (h) => want(run(h, stop(T.gaveUp, { stop_hook_active: true })), 'allow'),
  '5-false-positive-controls-allow': (h) => {
    const r = run(h, stop(T.fpControls));
    return { ok: r.decision === 'allow' && r.stdout === '', detail: `got ${r.decision} stdout=${JSON.stringify(r.stdout.slice(0, 60))}` };
  },
  '5d-docs-body-status-table-allows': (h) => want(run(h, stop(T.docsBody)), 'allow'),
  '5e-api-endpoint-allows': (h) => want(run(h, stop(T.apiEndpoint)), 'allow'),
  '5b-clean-is-silent': (h) => {
    const r = run(h, stop(T.clean));
    return { ok: r.decision === 'allow' && r.stdout === '' && r.log === '', detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(0, 60))}` };
  },
  '5c-prior-turn-ignored': (h) => want(run(h, stop(T.priorTurn)), 'allow'),
  '6-once-per-turn': (h) => {
    const dir = fs.mkdtempSync(path.join(root, 'shared-'));
    const a = run(h, stop(T.gaveUp), { shared: dir });
    const b = run(h, stop(T.gaveUp), { shared: dir });
    const c = run(h, stop(T.gaveUp, { prompt_id: 'prompt-next' }), { shared: dir });
    return { ok: a.decision === 'block' && b.decision === 'allow' && c.decision === 'block', detail: `first=${a.decision} second=${b.decision} next-turn=${c.decision}` };
  },
  '7-malformed-transcript-allows-with-log': (h) => {
    const r = run(h, stop(T.malformed));
    return { ok: r.decision === 'allow' && /unparseable transcript line/.test(r.log), detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(0, 100))}` };
  },
  '7b-malformed-stdin-allows-with-log': (h) => {
    const r = run(h, null, { rawStdin: '{not json' });
    return { ok: r.decision === 'allow' && /unparseable hook stdin/.test(r.log), detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(0, 100))}` };
  },
  '7c-internal-error-fails-open': (h) => {
    const r = run(h, stop(root)); // transcript_path is a DIRECTORY → read throws inside main
    return { ok: r.decision === 'allow' && /internal error/.test(r.log), detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(0, 100))}` };
  },
  '7d-tail-read-bounded': (h) => {
    const r = run(h, stop(T.big), { env: { DHX_BLOCKED_FETCH_GATE_MAX_BYTES: '4000' } });
    const full = run(h, stop(T.big));
    return { ok: r.decision === 'allow' && full.decision === 'block', detail: `tail=${r.decision} full=${full.decision}` };
  },
  '8-subagentstop-reads-agent-transcript': (h) => {
    const r = run(h, subStop(subClean, subBlocked));
    return { ok: r.decision === 'block' && /SubagentStop/.test(r.log), detail: `got ${r.decision}` };
  },
  '8b-subagent-sentinel-is-per-agent': (h) => {
    const dir = fs.mkdtempSync(path.join(root, 'shared-'));
    const a = run(h, subStop(subClean, subBlocked), { shared: dir });
    const b = run(h, subStop(subClean, subBlocked, { agent_id: 'agent-b2' }), { shared: dir });
    const a2 = run(h, subStop(subClean, subBlocked), { shared: dir });
    return { ok: a.decision === 'block' && b.decision === 'block' && a2.decision === 'allow', detail: `a=${a.decision} b=${b.decision} a-again=${a2.decision}` };
  },
  '9-kill-switch-allows': (h) => want(run(h, stop(T.gaveUp), { env: { DHX_BLOCKED_FETCH_GATE: '0' } }), 'allow'),
};

// Mutation table: one textual hunk each, applied to the hook source; every listed arm must flip.
const MUTANTS = [
  { name: 'climb markers never match', find: "const CLIMB_MARKER = /web-get|r\\.jina\\.ai|headed-fetch|web\\.archive\\.org/;", replace: 'const CLIMB_MARKER = /(?!)/;', kills: ['1-climbed-allows', '1b-parallel-climb-allows'] },
  { name: 'no WebFetch block codes', find: 'const BLOCK_CODES = new Set([401, 403, 429, 503]);', replace: 'const BLOCK_CODES = new Set([]);', kills: ['2-gave-up-blocks-naming-host', '8-subagentstop-reads-agent-transcript'], note: 'gaveUp still has curl 403 — so this must not kill 2; see below' },
  { name: 'curl status never parsed', find: "const STATUS_IN_OUTPUT = /(?:HTTP\\/[\\d.]+\\s+|returned error:\\s*|ERROR\\s+|awaiting response\\.\\.\\.\\s*)(401|403|429|503)\\b/;", replace: 'const STATUS_IN_OUTPUT = /(?!)/;', kills: ['2b-curl-only-blocks', '2g-wget-error-blocks'] },
  { name: 'write-out code ignored', find: '(WRITE_OUT_CODE.test(cmd) ? output.match(BARE_CODE_LINE) : null)', replace: 'null', kills: ['2f-curl-write-out-code-blocks'] },
  { name: 'bare code line read from the body', find: '(WRITE_OUT_CODE.test(cmd) ? output.match(BARE_CODE_LINE) : null)', replace: 'output.match(BARE_CODE_LINE)', kills: ['5d-docs-body-status-table-allows'] },
  { name: 'API URLs not excluded', find: "const API_URL = /^https?:\\/\\/(api\\.[^/]+|[^/]+\\/(?:[^?#]*\\/)?api\\/)/i;", replace: 'const API_URL = /(?!)/;', kills: ['5e-api-endpoint-allows'] },
  { name: 'browser block marker ignored', find: "    if (mk) out.push({ kind: 'block', host, url, evidence: `browser \"${mk[0]}\"`, browser: true });", replace: "    if (false) out.push({ kind: 'block', host, url, evidence: `browser \"${mk[0]}\"`, browser: true });", kills: ['2d-headless-still-blocked-blocks'] },
  { name: 'unblocked navigate not a climb', find: "    else if (input.url) out.push({ kind: 'climb', text: url, host, browser: true });", replace: '    else if (false) out.push({ kind: \'climb\', text: url, host, browser: true });', kills: ['2e-headless-cleared-allows'] },
  { name: 'later browser block does not cancel a browser climb', find: '      if (ev.browser) browserOk.delete(ev.host);', replace: '', kills: ['2d-headless-still-blocked-blocks'] },
  { name: 'a block erases earlier climbs (last-event semantics)', find: '      if (!hosts.has(ev.host)) hosts.set(ev.host, { url: ev.url, evidence: ev.evidence });', replace: '      if (!hosts.has(ev.host)) hosts.set(ev.host, { url: ev.url, evidence: ev.evidence }); climbTexts.length = 0;', kills: ['1c-climb-before-block-allows'] },
  { name: 'honest-abandon path removed', find: '  if (honestAbandon(msg, unresolved)) {', replace: '  if (false) {', kills: ['3-honest-abandon-allows'] },
  { name: 'rung word not required', find: '  if (!msg || !BLOCK_WORD.test(msg) || !RUNG_WORD.test(msg)) return false;', replace: '  if (!msg || !BLOCK_WORD.test(msg)) return false;', kills: ['2c-test-a-message-is-not-honest'] },
  { name: 'dead-agent skip removed', find: '  if (DEAD_AGENT.test(msg.trim())) { log(`allow dead-agent: ${tag}`); return; }', replace: '', kills: ['3b-dead-agent-allows'] },
  { name: 'stop_hook_active ignored', find: '  if (p.stop_hook_active === true) return;', replace: '', kills: ['4-stop-hook-active-allows'] },
  { name: 'fetch-command requirement dropped', find: "    if (!/(^|[\\s;&|(])(curl|wget)\\s/.test(cmd)) return out;", replace: '', kills: ['5-false-positive-controls-allow'] },
  { name: 'localhost not excluded', find: "const LOCAL_HOST = /^(localhost|127\\.|0\\.0\\.0\\.0|\\[?::1\\]?|10\\.|192\\.168\\.|172\\.(1[6-9]|2\\d|3[01])\\.)|\\.local$|\\.internal$/;", replace: 'const LOCAL_HOST = /(?!)/;', kills: ['5-false-positive-controls-allow'] },
  { name: 'clean path logs', find: '    if (blocksSeen) log(`allow climbed: ', replace: '    log(`allow climbed: ', kills: ['5b-clean-is-silent'] },
  { name: 'turn window ignored', find: '  const start = windowStart(entries, p.prompt_id);', replace: '  const start = 0;', kills: ['5c-prior-turn-ignored'] },
  { name: 'sentinel never consulted', find: '  if (fs.existsSync(sentinel)) return;', replace: '', kills: ['6-once-per-turn', '8b-subagent-sentinel-is-per-agent'] },
  { name: 'sentinel not keyed by prompt_id', find: "isSub ? p.agent_id : 'main')}__${safeKey(p.prompt_id)}`);", replace: "isSub ? p.agent_id : 'main')}`);", kills: ['6-once-per-turn'] },
  { name: 'sentinel not keyed by agent', find: "${safeKey(isSub ? p.agent_id : 'main')}", replace: "${safeKey('main')}", kills: ['8b-subagent-sentinel-is-per-agent'] },
  { name: 'bad transcript lines not logged', find: "  if (bad) log(`${entries.length ? 'note' : 'allow'}: ${bad} unparseable transcript line(s) in ${transcript}`);", replace: '', kills: ['7-malformed-transcript-allows-with-log'] },
  { name: 'bad stdin not logged', find: "  try { p = JSON.parse(raw); } catch { log('allow: unparseable hook stdin'); return; }", replace: '  try { p = JSON.parse(raw); } catch { return; }', kills: ['7b-malformed-stdin-allows-with-log'] },
  { name: 'no outer fail-open', find: "  try { main(raw); } catch (e) { log(`allow: internal error ${e && e.stack ? e.stack.split('\\n')[0] : e}`); }", replace: '  main(raw);', kills: ['7c-internal-error-fails-open'] },
  { name: 'whole-file read', find: '    const start = Math.max(0, size - MAX_BYTES);', replace: '    const start = 0;', kills: ['7d-tail-read-bounded'] },
  { name: 'SubagentStop reads parent transcript', find: '  const transcript = isSub ? p.agent_transcript_path : p.transcript_path;', replace: '  const transcript = p.transcript_path;', kills: ['8-subagentstop-reads-agent-transcript', '8b-subagent-sentinel-is-per-agent'] },
  { name: 'background handle never detected', find: 'const BG_HANDLE = /moved to the background \\(ID: |Command running in background with ID: /;', replace: 'const BG_HANDLE = /(?!)/;', kills: ['1d-backgrounded-climb-allows-logged-bg'] },
  { name: 'every climb tagged bg', find: "return [{ kind: 'climb', text: cmd, bg: BG_HANDLE.test(text) }];", replace: "return [{ kind: 'climb', text: cmd, bg: true }];", kills: ['1e-foreground-climb-logged-without-bg'] },
  { name: 'reason drops the foreground advice', find: "    + 'in the foreground with Bash timeout 600000 and no \"| head\" (its headed rung takes minutes), '\n", replace: '', kills: ['2-gave-up-blocks-naming-host'] },
  { name: 'reason invites a description for --expect', find: "--expect '<exact text the page must contain, e.g. GHz>' `", replace: "--expect '<what you need>' `", kills: ['2-gave-up-blocks-naming-host'] },
  { name: 'reason drops the URL', find: "Run ${WEB_GET} '${first.url}' --expect", replace: "Run ${WEB_GET} '<url>' --expect", kills: ['2-gave-up-blocks-naming-host'] },
  { name: 'kill switch removed', find: "  if (process.env.DHX_BLOCKED_FETCH_GATE === '0') return;", replace: '', kills: ['9-kill-switch-allows'] },
];

let pass = 0;
let fail = 0;
const ok = (label, cond, detail) => {
  if (cond) { pass++; console.log(`OK   ${label}`); } else { fail++; console.log(`FAIL ${label} — ${detail}`); }
};

// Liveness: the subject must exist and produce a block on the canonical case before anything else is read.
if (!fs.existsSync(HOOK)) { console.log(`PROBE ERROR: hook missing at ${HOOK}`); process.exit(1); }

console.log('--- arms against the hook under test ---');
for (const [id, arm] of Object.entries(ARMS)) { const r = arm(HOOK); ok(id, r.ok, r.detail); }

if (!process.env.DHX_BLOCKED_FETCH_GATE_HOOK) {
  const src = fs.readFileSync(HOOK, 'utf8');
  const mdir = fs.mkdtempSync(path.join(root, 'mutants-'));
  console.log('--- NULL mutant (unchanged copy) must keep every arm green ---');
  const nullPath = path.join(mdir, 'null.js');
  fs.writeFileSync(nullPath, src);
  const nullFails = Object.entries(ARMS).filter(([, arm]) => !arm(nullPath).ok).map(([id]) => id);
  ok('NULL mutant green on all arms', nullFails.length === 0, `red: ${nullFails.join(', ')}`);

  console.log('--- mutants: each must apply exactly once and flip every arm it names ---');
  const killed = new Set();
  MUTANTS.forEach((m, i) => {
    const hits = src.split(m.find).length - 1;
    if (hits !== 1) { ok(`mutant "${m.name}" applies once`, false, `find string matched ${hits} times`); return; }
    const mutated = src.replace(m.find, m.replace);
    if (mutated === src) { ok(`mutant "${m.name}" changes the source`, false, 'no-op'); return; }
    const mp = path.join(mdir, `m${i}.js`);
    fs.writeFileSync(mp, mutated);
    // 'no WebFetch block codes': gaveUp also carries a curl 403, so arm 2 must SURVIVE it — the
    // curl detector alone must still catch Test A. The subagent fixture has the same shape.
    if (m.name === 'no WebFetch block codes') {
      const survives = ['2-gave-up-blocks-naming-host', '8-subagentstop-reads-agent-transcript'].every((id) => ARMS[id](mp).ok);
      const wfOnly = writeTranscript(`wfOnly${i}`, [QUESTION, ...webfetch403(), MEMORY_ANSWER]);
      const r = run(mp, stop(wfOnly));
      ok(`mutant "${m.name}" kills a WebFetch-only give-up, and curl alone still catches Test A`, r.decision === 'allow' && survives,
        `wfOnly=${r.decision} curl-still-catches=${survives}`);
      killed.add(m.name);
      return;
    }
    for (const id of m.kills) {
      const r = ARMS[id](mp);
      ok(`mutant "${m.name}" kills ${id}`, !r.ok, `arm stayed green: ${r.detail}`);
      if (!r.ok) killed.add(m.name);
    }
  });
  // Every arm is named by at least one mutant (a guard whose net is the arm list, not a spelling).
  const covered = new Set(MUTANTS.flatMap((m) => (m.name === 'no WebFetch block codes' ? [] : m.kills)));
  const uncovered = Object.keys(ARMS).filter((id) => !covered.has(id));
  ok('every arm has a killing mutant', uncovered.length === 0, `uncovered: ${uncovered.join(', ')}`);
}

console.log(`${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
