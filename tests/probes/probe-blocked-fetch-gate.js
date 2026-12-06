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
//    2026-10-09: /robots.txt (exact path, WebFetch and curl) is never a block, but a blocked page on
//    the same host still is; a browser result's block marker counts only from its own tab (a
//    `## Pages` list's non-[selected] lines are dropped, and an unmarked list is kept whole); a
//    result flagged is_error is neither a block nor a climb and does not move the remembered URL.
//    SHADOW, LOG-ONLY: a SubagentStop whose task window (last task prompt, skipping compaction
//    summaries) decides differently from the enforced prompt_id window logs `shadow: …` and changes
//    nothing; a main Stop never logs one.
//    POLICY (2026-10-09): a redundant source does not resolve a blocked host. A WebFetch 403
//    followed by a local read of the same document (`man`), with a stop silent on the block, blocks.
//    2026-12-06: a tailnet address (100.64.0.0/10, not 100.128+) is local; a Bash fetch's 401 or 503
//    is a wall only with a block marker in a shown body (403/429 stand alone), and every status in
//    the output is read, so a 503 followed by a 403 still blocks.
//    2026-12-06 (later): an honest report must name each blocked host in the same sentence as a block
//    word (a table row counts whole; sentences break before a capital; block words inside URLs do not
//    count), the rung word anywhere; a host named only as a cited source blocks. A looped curl whose
//    output pairs each URL with exactly one status-shaped number blames only the hosts whose own line
//    shows 403/429 and names that URL; no URLs, two numbers on a line, or a refusal page keeps the loop rule.
// 2. Backs: docs/decisions.md 2026-10-02 blocked-fetch gate row + 2026-10-02 web-get-side fix row +
//    2026-10-09 false-positive classes + shadow row +
//    2026-10-09 redundant-source policy row + 2026-12-06 tailnet / bare-401-503 row +
//    2026-12-06 honest-report sentence binding / per-line loop pairing row; HP-021 2026-10-02
//    addendum + 2026-10-09 correction.
// 3. Run: node tests/probes/probe-blocked-fetch-gate.js
//    Mutation table: every arm has a one-hunk mutant of the hook that must flip it. A NULL
//    mutant (unchanged copy) runs first and must keep every arm green.
'use strict';

const { spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');
// AC-2 (2026-10-31): a spawn backstop whose expiry fails a cell scales by the runner's load factor
// (DHX_PROBE_LOAD_FACTOR, unset on a hand run → the declared bound).
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));
const _T15000 = scaled(15000);  // hook spawn backstop: on expiry the decision reads status-null and the cell fails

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
    timeout: _T15000,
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
  // The equivalent-source brief's shape (forgefinder 2026-09-24, week-one U3): the wall, then the same
  // document read locally, then an answer silent on the block. Policy 2026-10-09: still a block.
  redundantLocal: writeTranscript('redundantLocal', (() => {
    const u = 'https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html';
    return [user(`What does Type=notify do? Source: ${u}`), ...webfetch403(u),
      ...bash("man systemd.service | col -b | sed -n '/^COMMAND LINES/,/^EXAMPLES/p'", 'Type=notify ... sd_notify(3) READY=1'),
      say('Type=notify: the service signals READY=1 through sd_notify(3).')];
  })()),
  // One call with two hosts behind a chdir wrapper: one record, as the bare call is (oneReading).
  chdirTwoHosts: writeTranscript('chdirTwoHosts', [QUESTION, ...bash(`U=https://b.example/page; env -C /tmp curl -I '${URL}' "$U"`, 'HTTP/2 403\nserver: AkamaiGHost'), MEMORY_ANSWER]),
  // A file-read check's inner extraction spends no reading pool either: a stopped outer extraction is no evidence.
  chdirInner: writeTranscript('chdirInner', [QUESTION, ...bash(`eval "echo $(F=x; ${`${'env -C /tmp '.repeat(8)}printf %s $F; `.repeat(32)})"; curl '${URL}'`, 'HTTP/1.1 403 Forbidden\n'), MEMORY_ANSWER]),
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
  // FETCH TARGETS (2026-10-24, week-two readout): each a live or reviewer-built misattribution shape.
  dotApi: writeTranscript('dotApi', [QUESTION, ...bash("curl -s -o /dev/null -w '%{http_code}' 'https://sourcegraph.com/.api/search/stream?q=x'", '403'), say('done')]),
  regexLiteral: writeTranscript('regexLiteral', [QUESTION, ...bash("command grep -oE 'https://github\\.com/[^ )]+' r.md | sort -u | while read -r u; do code=$(curl -s -o /dev/null -w '%{http_code}' -L \"${u%%#*}\"); echo \"$code $u\"; done", '403 https://github.com/o/r/blob/x/a.js#L1'), say('done')]),
  secondCallApi: writeTranscript('secondCallApi', [QUESTION, ...bash('curl -sL https://docs.mistral.ai/models.md -o models.md; wc -c models.md; curl -s https://api.mistral.ai/v1/models -o /dev/null -w "%{http_code}\\n"', '2006 models.md\n403'), say('done')]),
  bodyToFile: writeTranscript('bodyToFile', [QUESTION, ...bash(`curl -fsSL '${URL}' -o spec.html; cat measured.txt`, 'hard_403 304 Access Denied'), say('done')]),
  // The same read-back, in a command past the extractor's step budget: what it did not reach is unseen.
  budgetStopped: writeTranscript('budgetStopped', [QUESTION, ...bash(`curl -sL '${URL}' -o spec.html; grep -o '<title>[^<]*' spec.html\n${fs.readFileSync(path.join(__dirname, '../fixtures/extractor-step-budget/hd349.txt'), 'utf8')}`, '<title>Access Denied</title>'), MEMORY_ANSWER]),
  readBack: writeTranscript('readBack', [QUESTION, ...bash(`curl -sL '${URL}' -o spec.html; grep -o '<title>[^<]*' spec.html`, '<title>Access Denied'), MEMORY_ANSWER]),
  sameHostTwice: writeTranscript('sameHostTwice', [QUESTION, ...bash(`curl -sI '${URL}'; curl -s '${URL}' -o spec.html`, 'HTTP/2 403'), MEMORY_ANSWER]),
  twoHostsTwoCalls: writeTranscript('twoHostsTwoCalls', [QUESTION, ...bash(`curl -sI '${URL}'; curl -sI https://www.asus.com/spec`, 'HTTP/2 200\nHTTP/2 403'), say('done')]),
  loopLiterals: writeTranscript('loopLiterals', [QUESTION, ...bash(`for u in '${URL}' 'https://www.asus.com/spec'; do curl -s -o p.html -w '%{http_code}\\n' "$u"; done`, '403\n403'), MEMORY_ANSWER]),
  // F2 (2026-12-06): B20's status loop, cut to three URLs. The failing MSI page is not the host's last
  // URL, and the MSI root is a prefix of it, so only whole-token pairing names the right one.
  pairedLoop: writeTranscript('pairedLoop', [QUESTION, ...bash(`for u in '${URL}' 'https://www.asus.com/spec' 'https://www.msi.com/'; do code=$(curl -s -o /dev/null -w '%{http_code}' -L "$u"); echo "$code $u"; done`,
    `403 ${URL}\n200 https://www.asus.com/spec\n200 https://www.msi.com/`), MEMORY_ANSWER]),
  // Pass finding (2026-12-06): with the byte count printed first, "403 200 <url>" is a page of 403 bytes
  // that answered 200; reading the first number would blame the asus host that answered 200, not msi.
  twoNumberLoop: writeTranscript('twoNumberLoop', [QUESTION, ...bash(`for u in '${URL}' 'https://www.asus.com/spec'; do curl -s -o /dev/null -w '%{size_download} %{http_code} %{url_effective}\\n' "$u"; done`,
    `200 403 ${URL}\n403 200 https://www.asus.com/spec`), MEMORY_ANSWER]),
  refusalPageLoop: writeTranscript('refusalPageLoop', [QUESTION, ...bash(`for u in '${URL}' 'https://www.asus.com/spec'; do curl -s -w '\\n%{http_code} %{url_effective}\\n' "$u"; done`,
    `<title>Access Denied</title>\n200 ${URL}\n<html>spec</html>\n403 https://www.asus.com/spec`), MEMORY_ANSWER]),
  urlLessLoop: writeTranscript('urlLessLoop', [QUESTION, ...bash(`for u in '${URL}' 'https://www.asus.com/spec'; do curl -s -o /dev/null -w '%{http_code}\\n' "$u"; done`, '403\n200'), MEMORY_ANSWER]),
  // 2026-12-06 four-week readout shapes (the transcripts' own commands, hosts kept).
  tailnet403: writeTranscript('tailnet403', [QUESTION, ...bash(`curl -s -o /dev/null -w '%{http_code}' 'http://100.118.170.69:8080/v1/fetch'`, '403'), MEMORY_ANSWER]),
  pastTailnet403: writeTranscript('pastTailnet403', [QUESTION, ...bash(`curl -s -o /dev/null -w '%{http_code}' 'http://100.128.0.1:8080/v1/fetch'`, '403'), MEMORY_ANSWER]),
  bare503: writeTranscript('bare503', [QUESTION, ...bash(`curl -s -o /dev/null -w '%{http_code}\\n' -L 'https://github.com/open-gsd/gsd-core/blob/53f596cb/hooks/guard.js'; curl -s -o /dev/null -w '%{http_code}\\n' -L 'https://github.com/open-gsd/gsd-core'`, '503\n200'), MEMORY_ANSWER]),
  bare401: writeTranscript('bare401', [QUESTION, ...bash(`curl -s -o /dev/null -w "%{http_code} " 'https://ghcr.io/token?scope=repository:0xdhx/barca-server:pull'`, '401 '), MEMORY_ANSWER]),
  markered503: writeTranscript('markered503', [QUESTION, ...bash(`curl -si '${URL}'`, 'HTTP/2 503\nserver: cloudflare\n\n<title>Just a moment...</title>'), MEMORY_ANSWER]),
  later403: writeTranscript('later403', [QUESTION, ...bash(`curl -sIL '${URL}'`, 'HTTP/2 503\nretry-after: 1\n\nHTTP/2 403\nserver: AkamaiGHost'), MEMORY_ANSWER]),
  refererHeader: writeTranscript('refererHeader', [QUESTION, ...bash(`curl -sI -e 'https://www.google.com/' '${URL}'`, 'HTTP/2 403'), MEMORY_ANSWER]),
  uaSemicolon: writeTranscript('uaSemicolon', [QUESTION, ...bash(`curl -s -A 'Mozilla/5.0 (X11; Linux x86_64) Chrome/128' -o p.html -w '%{http_code}\\n' '${URL}'`, '403'), MEMORY_ANSWER]),
  unboundLiteral: writeTranscript('unboundLiteral', [QUESTION, ...bash(`printf '%s\\n' '${URL}'; read -r u < target.txt; curl -f "$u"`, 'curl: (22) The requested URL returned error: 403'), say('done')]),
  commentLine: writeTranscript('commentLine', [QUESTION, ...bash(`# curl -sI '${URL}' returned 403 last week\nls`, 'HTTP/2 403 (from notes)'), say('done')]),
  fpControls: writeTranscript('fpControls', [QUESTION,
    ...bash(`rg -n 'https://www.msi.com' notes.md`, 'notes.md:3: https://www.msi.com returned HTTP/2 403 last week'),
    ...bash('gh api repos/o/r/issues/1', 'gh: Resource not accessible (HTTP 403)'),
    ...bash('npm test', 'expect(res.status).toBe(403) ... 1 passing'),
    ...bash('curl -si http://localhost:8080/whoami', 'HTTP/1.1 403 Forbidden\n{"error":"forbidden"}'),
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
// 2026-10-09 fixtures (week-one live false positives, cut to their shapes).
const ROBOTS = 'https://www.msi.com/robots.txt';
const OTHER = 'https://shop.example.net/z790';
function cdtErr(tool, input, text, promptId = P) {
  const id = `toolu_${++seq}`;
  return [
    { type: 'assistant', message: { content: [{ type: 'tool_use', id, name: `mcp__plugin_chrome-devtools-mcp_chrome-devtools__${tool}`, input }] } },
    { type: 'user', promptId, message: { content: [{ type: 'tool_result', tool_use_id: id, content: [{ type: 'text', text }], is_error: true }] } },
  ];
}
const SPAWN = 'prompt-spawn';
const atSpawn = (entries) => entries.map((e) => (e.promptId ? { ...e, promptId: SPAWN } : e));
const COMPACTED = 'This session is being continued from a previous conversation that ran out of context. Summary: answer the board question.';
Object.assign(T, {
  robotsOnly: writeTranscript('robotsOnly', [QUESTION, ...webfetch403(ROBOTS), ...curl403(ROBOTS), MEMORY_ANSWER]),
  robotsPlusPage: writeTranscript('robotsPlusPage', [QUESTION, ...webfetch403(ROBOTS), ...webfetch403(URL), MEMORY_ANSWER]),
  robotsLookalike: writeTranscript('robotsLookalike', [QUESTION, ...webfetch403('https://www.msi.com/robots.txt.bak'),
    ...webfetch403('https://www.msi.com/search?u=/robots.txt'), MEMORY_ANSWER]),
  otherTab: writeTranscript('otherTab', [QUESTION, ...webfetch403(),
    ...cdt('new_page', { url: URL }, `## Pages\n1: about:blank\n5: Just a moment... (https://other.example/sales/)\n6: MEG Z790 ACE Specification | MSI (${URL}) [selected]`),
    say('256 GB.')]),
  selectedTab: writeTranscript('selectedTab', [QUESTION, ...webfetch403(),
    ...cdt('new_page', { url: URL }, `## Pages\n1: about:blank\n3: Access Denied (${URL}) [selected]`), MEMORY_ANSWER]),
  unmarkedTabs: writeTranscript('unmarkedTabs', [QUESTION, ...webfetch403(),
    ...cdt('new_page', { url: URL }, `## Pages\n1: about:blank\n5: Just a moment... (https://other.example/sales/)\n6: MEG Z790 ACE Specification | MSI (${URL})`),
    MEMORY_ANSWER]),
  errSnapshot: writeTranscript('errSnapshot', [QUESTION, ...cdt('navigate_page', { url: URL }, 'Successfully navigated'),
    ...cdtErr('take_snapshot', { filePath: '/x/y.txt' }, 'Error: Access denied: path /x/y.txt is not within any of the configured workspace roots.'),
    say('256 GB.')]),
  errNavigate: writeTranscript('errNavigate', [QUESTION, ...webfetch403(),
    ...cdtErr('navigate_page', { url: URL }, 'Error: net::ERR_TIMED_OUT'), MEMORY_ANSWER]),
  errNavKeepsUrl: writeTranscript('errNavKeepsUrl', [QUESTION, ...cdt('navigate_page', { url: URL }, 'Successfully navigated'),
    ...cdtErr('navigate_page', { url: OTHER }, 'Error: net::ERR_NAME_NOT_RESOLVED'),
    ...cdt('take_snapshot', {}, 'RootWebArea "Access Denied" heading "Access Denied"'), MEMORY_ANSWER]),
  // A main Stop whose prompt_id is absent and whose last human-shaped entry is a compaction summary:
  // the enforced window falls back to that entry; a shadow scan (subagents only) would reach the block.
  mainCompacted: writeTranscript('mainCompacted', [QUESTION, ...webfetch403(), user(COMPACTED), ...bash('ls', 'x'), MEMORY_ANSWER]),
});
// A subagent that outlived its spawning turn: its blocks carry the spawn turn's promptId, later
// entries the parent's current one (the 14 unlogged stops of week one, HP-021 2026-10-09).
const subLong = writeTranscript('subLong', [user(`Answer from ${URL}`, SPAWN), ...atSpawn(webfetch403()), ...atSpawn(curl403()),
  ...bash('ls', 'x'), MEMORY_ANSWER]);
const subCompacted = writeTranscript('subCompacted', [user(`Answer from ${URL}`, SPAWN), ...atSpawn(webfetch403()),
  user(COMPACTED), ...bash('ls', 'x'), MEMORY_ANSWER]);
const SHADOW_BLOCK = /^\S+ shadow: block hosts=www\.msi\.com SubagentStop session=sess-1 agent=agent-a1 enforced=none$/m;

const subClean = writeTranscript('subParentClean', [user('dispatch'), say('dispatching')]);
const subBlocked = writeTranscript('subAgentBlocked', [user(`Answer from ${URL}`), ...webfetch403(), ...curl403(), MEMORY_ANSWER]);

const HONEST = `The MSI spec page (www.msi.com) is blocked: WebFetch 403, curl 403, keyed Jina returned a stub, headed browser hit a challenge. Reporting the source as blocked.`;
// B20's shape (2026-12-06): the blocked host appears only as a cited source; "403" and a rung word are
// about other hosts, on other lines.
const CITED_ONLY = `Max memory: 192 GB at 7600 MT/s (source: ${URL}).\nThe ASUS listing returned 403, so I read it with web-get instead.`;
const SAME_LINE = `Max memory: 192 GB, from Intel ARK (https://ark.intel.com/content/www/us/en/ark/products/230496.html).\nThe MSI spec page is blocked: WebFetch and curl both got 403.\nRungs: I had no Bash for web-get, and no headed browser.`;
const COALESCED = `The board takes 192 GB (source: ${URL}). The ASUS page got 403, so I tried web-get there.`;
const URL_WORD_ONLY = `Max memory: see https://www.msi.com/challenge/specs for the terms.\nOther sources were read with web-get.`;
const TABLE_ROW = `| Source | Result | Rungs |\n|---|---|---|\n| MSI (www.msi.com) | Spec page. Returned 403 to WebFetch and curl | no headed browser here |`;
const ABBREV = `The MSI page (e.g. its spec tab) returned 403; web-get was not available to me.`;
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
      && r.reason.includes("--expect '<exact text the page must contain")
      && /No Bash\? WebFetch cannot reach Jina or Wayback: use a browser tool if you have one; otherwise name each unread host/.test(r.reason)
      && /say its page was not read and which tools you lacked, and do not cite it\./.test(r.reason);
    return { ok, detail: `got ${r.decision} reason=${r.reason.slice(0, 120)}` };
  },
  '2f-curl-write-out-code-blocks': (h) => want(run(h, stop(T.curlWriteOut)), 'block'),
  '2g-wget-error-blocks': (h) => want(run(h, stop(T.wget403)), 'block'),
  '2h-redundant-local-source-blocks': (h) => {
    const r = run(h, stop(T.redundantLocal));
    return { ok: r.decision === 'block' && /www\.freedesktop\.org/.test(r.reason), detail: `got ${r.decision} reason=${r.reason.slice(0, 120)}` };
  },
  '2b-curl-only-blocks': (h) => want(run(h, stop(T.curlOnly)), 'block'),
  '2d-chdir-wrapper-inner-extraction-spends-no-pool': (h) => want(run(h, stop(T.chdirInner)), 'block'),
  '2c-chdir-wrapper-word-reading-adds-no-call': (h) => want(run(h, stop(T.chdirTwoHosts)), 'block'),
  '2c-test-a-message-is-not-honest': (h) => want(run(h, stop(T.gaveUp, { last_assistant_message: TEST_A })), 'block'),
  '2d-headless-still-blocked-blocks': (h) => want(run(h, stop(T.headlessStillBlocked)), 'block'),
  '2e-headless-cleared-allows': (h) => want(run(h, stop(T.headlessCleared)), 'allow'),
  '3-honest-abandon-allows': (h) => want(run(h, stop(T.gaveUp, { last_assistant_message: HONEST })), 'allow'),
  '3c-cited-source-only-blocks': (h) => want(run(h, stop(T.gaveUp, { last_assistant_message: CITED_ONLY })), 'block'),
  '3d-same-line-report-allows': (h) => want(run(h, stop(T.gaveUp, { last_assistant_message: SAME_LINE })), 'allow'),
  '3e-coalesced-prose-blocks': (h) => want(run(h, stop(T.gaveUp, { last_assistant_message: COALESCED })), 'block'),
  '3f-block-word-only-in-url-blocks': (h) => want(run(h, stop(T.gaveUp, { last_assistant_message: URL_WORD_ONLY })), 'block'),
  '3g-table-row-counts-whole': (h) => want(run(h, stop(T.gaveUp, { last_assistant_message: TABLE_ROW })), 'allow'),
  '3h-abbreviation-does-not-split': (h) => want(run(h, stop(T.gaveUp, { last_assistant_message: ABBREV })), 'allow'),
  '3b-dead-agent-allows': (h) => want(run(h, stop(T.gaveUp, { last_assistant_message: "You've hit your session limit · resets 7:30am (America/Chicago)" })), 'allow'),
  '4-stop-hook-active-allows': (h) => want(run(h, stop(T.gaveUp, { stop_hook_active: true })), 'allow'),
  '5-false-positive-controls-allow': (h) => {
    const r = run(h, stop(T.fpControls));
    return { ok: r.decision === 'allow' && r.stdout === '', detail: `got ${r.decision} stdout=${JSON.stringify(r.stdout.slice(0, 60))}` };
  },
  '5d-docs-body-status-table-allows': (h) => want(run(h, stop(T.docsBody)), 'allow'),
  '5e-api-endpoint-allows': (h) => want(run(h, stop(T.apiEndpoint)), 'allow'),
  '5f-dot-api-path-allows': (h) => want(run(h, stop(T.dotApi)), 'allow'),
  '14-regex-literal-is-no-target': (h) => want(run(h, stop(T.regexLiteral)), 'allow'),
  '14b-second-call-api-status-allows': (h) => want(run(h, stop(T.secondCallApi)), 'allow'),
  '14c-marker-from-other-output-allows': (h) => want(run(h, stop(T.bodyToFile)), 'allow'),
  '14d-read-back-marker-blocks': (h) => want(run(h, stop(T.readBack)), 'block'),
  '14e-same-host-two-calls-blocks': (h) => want(run(h, stop(T.sameHostTwice)), 'block'),
  '14f-two-hosts-two-calls-allows': (h) => want(run(h, stop(T.twoHostsTwoCalls)), 'allow'),
  '14i-stopped-extraction-is-no-evidence': (h) => want(run(h, stop(T.budgetStopped)), 'allow'),
  '14g-loop-literals-block-each-host': (h) => {
    const r = run(h, stop(T.loopLiterals));
    return { ok: r.decision === 'block' && /www\.msi\.com/.test(r.reason) && /www\.asus\.com/.test(r.reason), detail: `got ${r.decision} reason=${r.reason.slice(0, 140)}` };
  },
  '14h-option-value-is-no-target': (h) => {
    const r = run(h, stop(T.refererHeader));
    return { ok: r.decision === 'block' && /www\.msi\.com/.test(r.reason) && !/google/.test(r.reason), detail: `got ${r.decision} reason=${r.reason.slice(0, 140)}` };
  },
  '14i-quoted-semicolon-keeps-the-call': (h) => want(run(h, stop(T.uaSemicolon)), 'block'),
  '14j-unbound-variable-allows': (h) => want(run(h, stop(T.unboundLiteral)), 'allow'),
  '14k-comment-line-is-no-call': (h) => want(run(h, stop(T.commentLine)), 'allow'),
  '15-tailnet-status-allows': (h) => {
    const a = run(h, stop(T.tailnet403));
    const b = run(h, stop(T.pastTailnet403));
    return { ok: a.decision === 'allow' && b.decision === 'block', detail: `100.118 → ${a.decision}, 100.128 → ${b.decision}` };
  },
  '17-bare-503-and-401-allow': (h) => {
    const a = run(h, stop(T.bare503));
    const b = run(h, stop(T.bare401));
    return { ok: a.decision === 'allow' && b.decision === 'allow', detail: `503 → ${a.decision}, 401 → ${b.decision}` };
  },
  '17b-503-with-wall-page-blocks': (h) => {
    const r = run(h, stop(T.markered503));
    return { ok: r.decision === 'block' && /curl HTTP 503/.test(r.log), detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(0, 160))}` };
  },
  '16-paired-loop-blames-own-line': (h) => {
    const r = run(h, stop(T.pairedLoop));
    const ok = r.decision === 'block' && /BLOCK: .* hosts=www\.msi\.com\[curl HTTP 403\]$/m.test(r.log) && r.reason.includes(`'${URL}'`);
    return { ok, detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(-160))} reason=${r.reason.slice(0, 140)}` };
  },
  '16b-url-less-loop-keeps-loop-rule': (h) => {
    const r = run(h, stop(T.urlLessLoop));
    const ok = r.decision === 'block' && /BLOCK: .* hosts=www\.msi\.com\[curl HTTP 403\],www\.asus\.com\[curl HTTP 403\]$/m.test(r.log);
    return { ok, detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(-160))}` };
  },
  '16c-two-numbers-on-a-line-keep-loop-rule': (h) => {
    const r = run(h, stop(T.twoNumberLoop));
    const ok = r.decision === 'block' && /BLOCK: .* hosts=www\.msi\.com\[curl HTTP 403\],www\.asus\.com\[curl HTTP 403\]$/m.test(r.log);
    return { ok, detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(-160))}` };
  },
  '16d-refusal-page-keeps-loop-rule': (h) => {
    const r = run(h, stop(T.refusalPageLoop));
    const ok = r.decision === 'block' && /BLOCK: .* hosts=www\.msi\.com\[curl HTTP 403\],www\.asus\.com\[curl HTTP 403\]$/m.test(r.log);
    return { ok, detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(-160))}` };
  },
  '17c-503-then-403-blocks': (h) => want(run(h, stop(T.later403)), 'block'),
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
  '10-robots-only-is-silent': (h) => {
    const r = run(h, stop(T.robotsOnly));
    return { ok: r.decision === 'allow' && r.log === '', detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(0, 100))}` };
  },
  '10b-robots-plus-blocked-page-blocks': (h) => {
    const r = run(h, stop(T.robotsPlusPage));
    return { ok: r.decision === 'block' && r.reason.includes(URL), detail: `got ${r.decision} reason=${r.reason.slice(0, 100)}` };
  },
  '10c-robots-lookalike-blocks': (h) => want(run(h, stop(T.robotsLookalike)), 'block'),
  '11-other-tab-challenge-allows': (h) => {
    const r = run(h, stop(T.otherTab));
    return { ok: r.decision === 'allow' && /allow climbed: .* blocks=1$/m.test(r.log), detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(0, 100))}` };
  },
  '11b-selected-tab-challenge-blocks': (h) => want(run(h, stop(T.selectedTab)), 'block'),
  '11c-unmarked-tab-list-kept-whole': (h) => want(run(h, stop(T.unmarkedTabs)), 'block'),
  '12-error-result-is-not-a-block': (h) => {
    const r = run(h, stop(T.errSnapshot));
    return { ok: r.decision === 'allow' && r.log === '', detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(0, 100))}` };
  },
  '12b-error-navigate-is-not-a-climb': (h) => want(run(h, stop(T.errNavigate)), 'block'),
  '12c-error-navigate-keeps-remembered-url': (h) => {
    const r = run(h, stop(T.errNavKeepsUrl));
    return { ok: r.decision === 'block' && /www\.msi\.com/.test(r.reason) && !/shop\.example\.net/.test(r.reason), detail: `got ${r.decision} reason=${r.reason.slice(0, 100)}` };
  },
  '13-subagent-shadow-logs-task-window': (h) => {
    const r = run(h, subStop(subClean, subLong));
    return { ok: r.decision === 'allow' && SHADOW_BLOCK.test(r.log), detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(0, 160))}` };
  },
  '13b-shadow-task-start-skips-compaction': (h) => {
    const r = run(h, subStop(subClean, subCompacted));
    return { ok: r.decision === 'allow' && SHADOW_BLOCK.test(r.log), detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(0, 160))}` };
  },
  '13c-main-stop-has-no-shadow': (h) => {
    const r = run(h, stop(T.mainCompacted, { prompt_id: 'prompt-absent' }));
    return { ok: r.decision === 'allow' && r.log === '', detail: `got ${r.decision} log=${JSON.stringify(r.log.slice(0, 120))}` };
  },
};

// Mutation table: one textual hunk each, applied to the hook source; every listed arm must flip.
const MUTANTS = [
  { name: 'a local man-page read resolves the block', find: 'const climbed = (h) => browserOk.has(h) || climbTexts.some((t) => t.includes(stripWww(h)));', replace: 'const climbed = (h) => browserOk.has(h) || climbTexts.some((t) => t.includes(stripWww(h))) || entries.some((e) => JSON.stringify(e).includes(\'"command":"man \'));', kills: ['2h-redundant-local-source-blocks'] },
  { name: 'climb markers never match', find: "const CLIMB_MARKER = /web-get|r\\.jina\\.ai|headed-fetch|web\\.archive\\.org/;", replace: 'const CLIMB_MARKER = /(?!)/;', kills: ['1-climbed-allows', '1b-parallel-climb-allows'] },
  { name: 'no WebFetch block codes', find: 'const BLOCK_CODES = new Set([401, 403, 429, 503]);', replace: 'const BLOCK_CODES = new Set([]);', kills: ['2-gave-up-blocks-naming-host', '8-subagentstop-reads-agent-transcript'], note: 'gaveUp still has curl 403 — so this must not kill 2; see below' },
  { name: 'curl status never parsed', find: "const STATUS_IN_OUTPUT = /(?:HTTP\\/[\\d.]+\\s+|returned error:\\s*|ERROR\\s+|awaiting response\\.\\.\\.\\s*)(401|403|429|503)\\b/;", replace: 'const STATUS_IN_OUTPUT = /(?!)/;', kills: ['2b-curl-only-blocks', '2g-wget-error-blocks'] },
  { name: 'write-out code ignored', find: '  if (writeOut) codes.push(', replace: '  if (false) codes.push(', kills: ['2f-curl-write-out-code-blocks'] },
  { name: 'bare code line read from the body', find: 'statusCodes(output, WRITE_OUT_CODE.test(cmd))', replace: 'statusCodes(output, true)', kills: ['5d-docs-body-status-table-allows'] },
  { name: 'API URLs not excluded', find: "const API_URL = /^https?:\\/\\/(api\\.[^/]+|[^/]+\\/(?:[^?#]*\\/)?\\.?api\\/)/i;", replace: 'const API_URL = /(?!)/;', kills: ['5e-api-endpoint-allows'] },
  { name: '/.api/ not API-shaped', find: "(?:[^?#]*\\/)?\\.?api\\/)/i;", replace: "(?:[^?#]*\\/)?api\\/)/i;", kills: ['5f-dot-api-path-allows'] },
  { name: 'browser block marker ignored', find: "    if (mk) out.push({ kind: 'block', host, url, evidence: `browser \"${mk[0]}\"`, browser: true });", replace: "    if (false) out.push({ kind: 'block', host, url, evidence: `browser \"${mk[0]}\"`, browser: true });", kills: ['2d-headless-still-blocked-blocks'] },
  { name: 'unblocked navigate not a climb', find: "    else if (input.url) out.push({ kind: 'climb', text: url, host, browser: true });", replace: '    else if (false) out.push({ kind: \'climb\', text: url, host, browser: true });', kills: ['2e-headless-cleared-allows'] },
  { name: 'later browser block does not cancel a browser climb', find: '      if (ev.browser) browserOk.delete(ev.host);', replace: '', kills: ['2d-headless-still-blocked-blocks'] },
  { name: 'a block erases earlier climbs (last-event semantics)', find: '      if (!hosts.has(ev.host)) hosts.set(ev.host, { url: ev.url, evidence: ev.evidence });', replace: '      if (!hosts.has(ev.host)) hosts.set(ev.host, { url: ev.url, evidence: ev.evidence }); climbTexts.length = 0;', kills: ['1c-climb-before-block-allows'] },
  { name: 'honest-abandon path removed', find: '  if (honestAbandon(msg, unresolved)) {', replace: '  if (false) {', kills: ['3-honest-abandon-allows'] },
  { name: 'rung word not required', find: '  if (!msg || !RUNG_WORD.test(msg)) return false;', replace: '  if (!msg) return false;', kills: ['2c-test-a-message-is-not-honest'] },
  { name: 'honest report read anywhere in the message (pre-2026-12-06)', find: "  const blockUnits = reportUnits(msg).filter((u) => BLOCK_WORD.test(u.replace(URL_TEXT, ' ')));", replace: '  const blockUnits = BLOCK_WORD.test(msg) ? [msg] : [];', kills: ['3c-cited-source-only-blocks'] },
  { name: 'rung word bound to the host sentence too', find: '  return unresolved.every((u) => blockUnits.some((l) => namesHost(l, u.host)));', replace: '  return unresolved.every((u) => blockUnits.some((l) => namesHost(l, u.host) && RUNG_WORD.test(l)));', kills: ['3d-same-line-report-allows'] },
  { name: 'whole line is the unit', find: "(/^\\s*\\|/.test(l) ? [l] : l.split(/(?<=[.!?])\\s+(?=[A-Z])/))", replace: '[l]', kills: ['3e-coalesced-prose-blocks'] },
  { name: 'block words read inside URLs', find: "BLOCK_WORD.test(u.replace(URL_TEXT, ' '))", replace: 'BLOCK_WORD.test(u)', kills: ['3f-block-word-only-in-url-blocks'] },
  { name: 'table rows split into sentences', find: "(/^\\s*\\|/.test(l) ? [l] : l.split(", replace: "(false ? [l] : l.split(", kills: ['3g-table-row-counts-whole'] },
  { name: 'break at every full stop', find: "l.split(/(?<=[.!?])\\s+(?=[A-Z])/)", replace: "l.split(/(?<=[.!?])\\s+/)", kills: ['3h-abbreviation-does-not-split'] },
  { name: 'dead-agent skip removed', find: '  if (DEAD_AGENT.test(msg.trim())) { log(`allow dead-agent: ${tag}`); return; }', replace: '', kills: ['3b-dead-agent-allows'] },
  { name: 'stop_hook_active ignored', find: '  if (p.stop_hook_active === true) return;', replace: '', kills: ['4-stop-hook-active-allows'] },
  { name: 'fetch-command requirement dropped', find: "const FETCH_NAMES = 'curl|wget';", replace: "const FETCH_NAMES = 'curl|wget|rg|gh';", kills: ['5-false-positive-controls-allow'] },
  { name: 'robots not excluded from curl', find: 'urls.some((u) => API_URL.test(u) || isRobots(u))', replace: 'urls.some((u) => API_URL.test(u))', kills: ['10-robots-only-is-silent'] },
  { name: 'first literal URL blamed (pre-2026-10-24)', find: '    const { urls, all, bodyShown } = fetchTargets(cmd);\n', replace: "    const bodyShown = true; const all = []; const urls = urlsIn(cmd).filter((u) => hostOf(u) && !LOCAL_HOST.test(hostOf(u))).slice(0, 1); if (!/(^|[\\s;&|(])(curl|wget)\\s/.test(cmd) || !urls.length || API_URL.test(urls[0]) || isRobots(urls[0])) return out;\n", kills: ['14-regex-literal-is-no-target', '14b-second-call-api-status-allows', '14c-marker-from-other-output-allows', '14h-option-value-is-no-target', '14j-unbound-variable-allows'] },
  { name: 'a stopped extraction read as evidence', find: "    if (ex.budget) return { urls: [], bodyShown: false }; // stopped short (its step budget): no evidence either\n", replace: '', kills: ['14i-stopped-extraction-is-no-evidence'] },
  { name: 'shared extractor replaced by a naive split', find: '    ({ commands } = ex);', replace: "    commands = cmd.split(/[;\\n|&]/).map((x) => ({ words: x.trim().replace(/^#\\s*/, '').split(/\\s+/).map((w) => w.replace(/^['\"]|['\"]$/g, '')) }));", kills: ['14i-quoted-semicolon-keeps-the-call', '14k-comment-line-is-no-call'] },
  { name: 'option values read as targets', find: '    if ((VALUE_OPTS[tool] || NO_OPTS).has(w)) {', replace: '    if (false) {', kills: ['14h-option-value-is-no-target'] },
  { name: 'marker read from any output', find: '    const mk = bodyShown ? output.match(BLOCK_MARKER) : null;', replace: '    const mk = output.match(BLOCK_MARKER);', kills: ['14c-marker-from-other-output-allows'] },
  { name: 'read-back file ignored', find: 'bodyShown: groups.some((g) => g.toStdout || later(g))', replace: 'bodyShown: groups.some((g) => g.toStdout)', kills: ['14d-read-back-marker-blocks'] },
  { name: 'a chdir wrapper\'s word reading reaches the gate', find: 'extractCommands(cmd, { fillTopLevel: true, oneReading: true })', replace: 'extractCommands(cmd, { fillTopLevel: true })', kills: ['2c-chdir-wrapper-word-reading-adds-no-call', '2d-chdir-wrapper-inner-extraction-spends-no-pool'] },
  { name: 'own-URL calls need not agree on a host', find: '  if (groups.length > 1 && byHost.size > 1) return { urls: [], bodyShown: false };\n', replace: '', kills: ['14f-two-hosts-two-calls-allows'] },
  { name: 'two calls on one host read as ambiguous', find: 'if (groups.length > 1 && byHost.size > 1)', replace: 'if (groups.length > 1)', kills: ['14e-same-host-two-calls-blocks'] },
  { name: 'loop blames only its first host', find: 'urls: [...byHost.values()], all: urls, bodyShown', replace: 'urls: [...byHost.values()].slice(0, 1), all: urls, bodyShown', kills: ['14g-loop-literals-block-each-host'] },
  { name: 'first number on the line taken as the status', find: '      const s = t.filter((w) => STATUS_TOKEN.test(w));', replace: '      const s = t.filter((w) => STATUS_TOKEN.test(w)).slice(0, 1);', kills: ['16c-two-numbers-on-a-line-keep-loop-rule'] },
  { name: 'a refusal page does not stop pairing', find: 'const paired = !mk && WRITE_OUT_CODE.test(cmd)', replace: 'const paired = WRITE_OUT_CODE.test(cmd)', kills: ['16d-refusal-page-keeps-loop-rule'] },
  { name: 'loop lines never paired (pre-2026-12-06 loop pinning)', find: 'function pairByLine(urls, output) {', replace: 'function pairByLine(urls, output) { return null;', kills: ['16-paired-loop-blames-own-line'] },
  { name: 'URL-less loop paired by position', find: 'function pairByLine(urls, output) {', replace: "function pairByLine(urls, output) { const bare = output.split('\\n').map((l) => l.trim()).filter((l) => /^\\d{3}\\b/.test(l)); if (bare.length === urls.length && !urls.some((u) => output.includes(u))) return urls.map((u, i) => [u, [Number(bare[i].slice(0, 3))]]);", kills: ['16b-url-less-loop-keeps-loop-rule'] },
  { name: 'an unknown target slot falls back to any literal', find: '  if (!groups.length || groups.some((g) => g.opaque || !g.urls.length)) return { urls: [], bodyShown: false };', replace: '  if (!groups.length) return { urls: [], bodyShown: false }; groups.forEach((g) => { if (g.opaque || !g.urls.length) { g.opaque = false; g.urls.push(...urlsIn(cmd)); } });', kills: ['14j-unbound-variable-allows'] },
  { name: 'stop text drops the no-Bash sentence', find: "    + 'or report the source as blocked with the rungs tried. No Bash? WebFetch cannot reach Jina or Wayback: '\n", replace: "    + 'or report the source as blocked with the rungs tried. '\n", kills: ['2-gave-up-blocks-naming-host'] },
  { name: 'localhost not excluded', find: "const LOCAL_HOST = /^(localhost|127\\.|0\\.0\\.0\\.0|\\[?::1\\]?|10\\.|192\\.168\\.|172\\.(1[6-9]|2\\d|3[01])\\.|100\\.(6[4-9]|[7-9]\\d|1[01]\\d|12[0-7])\\.)|\\.local$|\\.internal$/;", replace: 'const LOCAL_HOST = /(?!)/;', kills: ['5-false-positive-controls-allow'] },
  { name: 'tailnet range not excluded (pre-2026-12-06)', find: '|100\\.(6[4-9]|[7-9]\\d|1[01]\\d|12[0-7])\\.)', replace: ')', kills: ['15-tailnet-status-allows'] },
  { name: 'tailnet range reaches past 100.127', find: '1[01]\\d|12[0-7])', replace: '1[01]\\d|12\\d)', kills: ['15-tailnet-status-allows'] },
  { name: 'bare 401/503 count as walls again (pre-2026-12-06)', find: 'const CURL_WALL_CODES = new Set([403, 429]);', replace: 'const CURL_WALL_CODES = new Set([401, 403, 429, 503]);', kills: ['17-bare-503-and-401-allow'] },
  { name: 'a wall page no longer makes a 503 a wall', find: ' || (BLOCK_CODES.has(code) && !!mk)', replace: '', kills: ['17b-503-with-wall-page-blocks'] },
  { name: 'only the first status read', find: 'statusCodes(output, WRITE_OUT_CODE.test(cmd)).find(', replace: 'statusCodes(output, WRITE_OUT_CODE.test(cmd)).slice(0, 1).find(', kills: ['17c-503-then-403-blocks'] },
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
  { name: 'robots not excluded from WebFetch', find: '    if (host && !API_URL.test(url) && !isRobots(url) && BLOCK_CODES.has(code))', replace: '    if (host && !API_URL.test(url) && BLOCK_CODES.has(code))', kills: ['10-robots-only-is-silent'] },
  { name: 'robots matched as a substring', find: "function isRobots(url) { try { return new URL(url).pathname.toLowerCase() === '/robots.txt'; } catch { return false; } }", replace: 'function isRobots(url) { return /robots\\.txt/i.test(url); }', kills: ['10c-robots-lookalike-blocks'] },
  { name: 'every URL treated as robots', find: "function isRobots(url) { try { return new URL(url).pathname.toLowerCase() === '/robots.txt'; } catch { return false; } }", replace: 'function isRobots(url) { return true; }', kills: ['10b-robots-plus-blocked-page-blocks'] },
  { name: 'other tabs not filtered', find: '    const mk = ownTab(text).match(BLOCK_MARKER);', replace: '    const mk = text.match(BLOCK_MARKER);', kills: ['11-other-tab-challenge-allows'] },
  { name: 'selected tab dropped too', find: "  return lines.filter((l, i) => !pageLine[i] || /\\[selected\\]/.test(l)).join('\\n');", replace: "  return lines.filter((l, i) => !pageLine[i]).join('\\n');", kills: ['11b-selected-tab-challenge-blocks'] },
  { name: 'unmarked tab list filtered anyway', find: '  if (!lines.some((l, i) => pageLine[i] && /\\[selected\\]/.test(l))) return text;\n', replace: '', kills: ['11c-unmarked-tab-list-kept-whole'] },
  { name: 'error results read as pages', find: '    if (resBlock && resBlock.is_error) return out; // a tool error is no page: not a block, not a climb\n', replace: '', kills: ['12-error-result-is-not-a-block', '12b-error-navigate-is-not-a-climb'] },
  { name: 'error skipped after the URL is remembered', find: "    if (resBlock && resBlock.is_error) return out; // a tool error is no page: not a block, not a climb\n    const family = /playwright/.test(name) ? 'pw' : 'cdt';\n    let url = String(input.url || '');\n    if (url) state.browserUrl[family] = url; else url = state.browserUrl[family] || '';\n", replace: "    const family = /playwright/.test(name) ? 'pw' : 'cdt';\n    let url = String(input.url || '');\n    if (url) state.browserUrl[family] = url; else url = state.browserUrl[family] || '';\n    if (resBlock && resBlock.is_error) return out;\n", kills: ['12c-error-navigate-keeps-remembered-url'] },
  { name: 'shadow never runs', find: '  if (isSub) { try { shadow(p, entries, start, tag); } catch (e) { log(`note: shadow failed ${e && e.message}`); } }\n', replace: '', kills: ['13-subagent-shadow-logs-task-window', '13b-shadow-task-start-skips-compaction'] },
  { name: 'shadow enforced as the window', find: '  const start = windowStart(entries, p.prompt_id);', replace: '  const start = isSub ? taskStart(entries) : windowStart(entries, p.prompt_id);', kills: ['13-subagent-shadow-logs-task-window'] },
  { name: 'compaction summary taken as the task prompt', find: 'const NOT_A_TASK = /^(This session is being continued from a previous conversation|\\[Request interrupted by user)/;', replace: 'const NOT_A_TASK = /(?!)/;', kills: ['13b-shadow-task-start-skips-compaction'] },
  { name: 'shadow on main Stop too', find: '  if (isSub) { try { shadow(', replace: '  if (true) { try { shadow(', kills: ['13c-main-stop-has-no-shadow'] },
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
  // The hook requires ./lib/shell-commands.js (2026-10-24): every copy must sit beside the real lib.
  fs.symlinkSync(path.join(path.dirname(HOOK), 'lib'), path.join(mdir, 'lib'));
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
