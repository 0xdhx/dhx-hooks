#!/usr/bin/env node
// dhx-blocked-fetch-gate.js — Stop + SubagentStop: don't let an agent quit on a solvable web block.
// Patterns: HP-002, HP-019, HP-020, HP-021, HP-046
//
// WHY: the global CLAUDE.md line ("a blocked web fetch is a rung to climb") only works when the
// model notices it. Blind test A (2026-10-01): a subagent hit WebFetch 403, then curl 403, then
// stopped "rather than work around the block" and answered from memory — both numbers wrong.
// A backstop has to fire at the GIVE-UP moment, which is Stop / SubagentStop. A PostToolUse
// additionalContext nudge was rejected: it busts the prompt-cache prefix on history rebuild
// (~22k-token rewrite, docs/research/economics/2026-08-14-community-solutions-landscape.md)
// and Bash-output 403 matching false-positives (211 unrelated lines / 30 days, Fable count).
// Decision row: docs/decisions.md 2026-10-02 blocked-fetch gate.
//
// WHAT: scan THIS turn of the transcript (entries from the first one carrying the payload's
// prompt_id; fallback: the last human message) for a web block, then for an escalation on the
// same host. Block the stop ONCE if a blocked host saw no escalation this turn.
//   block  = WebFetch result with HTTP 401/403/429/503 (structured toolUseResult.code, or the
//            "The server returned HTTP 403" phrasing);
//            Bash whose COMMAND runs curl/wget on a non-local http(s) URL AND whose output shows a
//            401/403/429/503 in a STATUS position (never the body) or a block marker (grep/rg/gh-api
//            output never counts — the command must be a fetch); the host is the one the fetch calls
//            provably target (FETCH TARGETS below: the executed curl/wget commands the shared extractor
//            reads, never the command's first literal URL), and a marker counts only when a fetched
//            body reached the output;
//            API-shaped URLs (api.* host, /api/ or /.api/ path) never count: auth and rate limits are not walls;
//            nor does /robots.txt (exact path): crawl-policy metadata, never a content source
//            (5 of 11 week-one false blocks, 2026-10-09);
//            a chrome-devtools / playwright navigate or snapshot whose result carries a block marker —
//            read from the result's OWN tab only: a chrome-devtools `## Pages` list names every open
//            tab, so its non-[selected] lines are dropped when a [selected] line exists; a result
//            flagged is_error is neither a block nor a climb, and does not move the remembered URL.
//   climb  = any tool call THIS TURN whose command/URL carries a climb marker (web-get, r.jina.ai,
//            headed-fetch, web.archive.org) and names the host — before or after the block — or a
//            browser navigate to the host that came back unblocked and was not followed by a
//            browser block on it. A climb tool's own output never counts as a block.
//
// ALLOW when: no block; every blocked host climbed; the final message names each blocked host in a
// sentence that says it was blocked (a table row counts whole) AND names an escalation rung (the honest-abandon path — "curl" and "WebFetch" are not
// escalation rungs, or Test A's own message would pass); the agent ended on a usage-limit / API
// error (a continuation would die the same way); stop_hook_active (HP-002); the sentinel
// for this session × agent × prompt_id exists (once per human turn); DHX_BLOCKED_FETCH_GATE=0.
//
// SubagentStop reads .agent_transcript_path — .transcript_path there is the PARENT's (measured
// CC 2.1.287, HP-021 2026-10-02 addendum). A SubagentStop block reaches the subagent, which keeps
// working and re-stops with stop_hook_active=true (HP-046 destination note); the orchestrator only
// sees the result through the agent's returned text.
//
// LOG TAG bg=N (2026-10-02, log-only — never changes a verdict): on `allow climbed`, N climbs whose
// result was the harness's background handle ("moved to the background (ID: …)" when the Bash 120 s
// default timeout auto-backgrounds a call; "Command running in background with ID: …" for
// run_in_background). Such a climb's output may never have been read — the 2026-10-02 blind re-test
// lost both g2 runs that way. The fix shipped in web-get (progress line + caller advice, echoed in the
// block reason below); this tag measures whether the shape still occurs. Brief:
// .planning/backlog/2026-10-02-blocked-fetch-gate-abandoned-background-climb.md
//
// SHADOW (2026-10-09, log-only — never changes a verdict): for SubagentStop the window opens at the
// payload's prompt_id, the PARENT's current turn; a subagent that outlived its spawning turn carries
// several promptIds and the window can open after every block (HP-021 2026-10-09 correction: 14
// unlogged stops in week one). Enforcing a whole-task window measured 1 true / 6 false added fires,
// so it only logs: when the task window (from the last task prompt, skipping compaction summaries
// and interruption notices) reaches a different verdict, a `shadow: <verdict> … enforced=<verdict>`
// line records it for the next readout. Readout: docs/research/2026-10-09-blocked-fetch-gate-one-week-readout.md
//
// FAIL OPEN: any exception → log + exit 0. Silent when nothing was blocked. Tail-reads at most
// DHX_BLOCKED_FETCH_GATE_MAX_BYTES (default 4 MiB) — never slurps an 80 MB JSONL.
/*
presteer-evidence: reports/2026-12-06-presteer-blocked-fetch-honest-report-evidence/presteer-release-1.json
*/
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');

const MAX_BYTES = Number(process.env.DHX_BLOCKED_FETCH_GATE_MAX_BYTES) || 4 * 1024 * 1024;
const LOG = process.env.DHX_BLOCKED_FETCH_GATE_LOG || path.join(os.homedir(), '.cache', 'dhx', 'blocked-fetch-gate.log');
const SENTINEL_DIR = process.env.DHX_BLOCKED_FETCH_GATE_DIR
  || path.join(process.env.XDG_RUNTIME_DIR || '/tmp', 'dhx-blocked-fetch-gate');
const WEB_GET = '~/.claude/dhx-tools/web-get';
const PLAYBOOK = '~/repos/cross-repo/docs/research/2026-06-18-web-fetch-data-extraction-toolkit.md';

const BLOCK_CODES = new Set([401, 403, 429, 503]);
const BLOCK_MARKER = /Access Denied|Just a moment\.\.\.|Just a moment|verify you are human|Attention Required! \| Cloudflare|cf-chl-|Request unsuccessful\. Incapsula|Pardon Our Interruption/i;
const CLIMB_MARKER = /web-get|r\.jina\.ai|headed-fetch|web\.archive\.org/;
// The harness's background handle as a Bash tool_result (CC 2.1.287, measured on the g2 transcripts).
const BG_HANDLE = /moved to the background \(ID: |Command running in background with ID: /;
const BROWSER_TOOL = /^mcp__.*(chrome-devtools__(navigate_page|new_page|take_snapshot)|playwright__browser_(navigate|snapshot))$/;
// 100.64.0.0/10 is Tailscale's tailnet range: a tailnet service's 403 is its own auth, and no web-get
// rung can reach it (2026-12-06 readout: the operator's scrape-api auth tests blocked twice).
const LOCAL_HOST = /^(localhost|127\.|0\.0\.0\.0|\[?::1\]?|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.)|\.local$|\.internal$/;
// A fetch status is read only from a STATUS position — "HTTP/2 403" (-I/-i/-v), "returned error:
// 403" (-f), wget's "ERROR 403:" / "awaiting response... 403" — never from the body: a docs page's
// error-code table ("401 | Unauthorized" at line start) is content (replay FP, 2026-10-02). A bare
// code line counts only when the command asked for it with -w '%{http_code}'.
const STATUS_IN_OUTPUT = /(?:HTTP\/[\d.]+\s+|returned error:\s*|ERROR\s+|awaiting response\.\.\.\s*)(401|403|429|503)\b/;
// FETCH TARGETS (2026-10-24). A Bash status or marker is pinned on a host only when the command's fetch
// calls provably target it: a grep regex literal, a second call's API 401 and a script's printed page were
// each blamed on the command's first literal URL (week-two readout, 3 of 11 live blocks). The calls are the
// curl/wget simple commands the shared extractor says the string EXECUTES, with assignments and for-lists
// filled in (./lib/shell-commands.js); a written-then-run script file is its stated residual, so unseen.
const FETCH_NAMES = 'curl|wget';
const FETCH_TOOL = new RegExp(`(^|/)(${FETCH_NAMES})$`);
const FETCH_TEXT = new RegExp(`\\b(${FETCH_NAMES})\\b`);
// Options whose VALUE is not a fetch target (a header, referer, form field, proxy, user agent, output path).
const VALUE_OPTS = {
  curl: new Set(['-H', '--header', '-e', '--referer', '-d', '--data', '--data-raw', '--data-binary', '--data-urlencode',
    '-F', '--form', '-u', '--user', '-x', '--proxy', '-A', '--user-agent', '-b', '--cookie', '-c', '--cookie-jar',
    '-o', '--output', '-w', '--write-out', '-X', '--request', '-m', '--max-time', '--connect-timeout', '-T',
    '--upload-file', '-K', '--config', '--retry', '-r', '--range', '--resolve', '--connect-to', '-E', '--cert',
    '--key', '--cacert', '--interface', '--limit-rate', '-z', '--time-cond']),
  wget: new Set(['-O', '--output-document', '-o', '--output-file', '-a', '--append-output', '-U', '--user-agent',
    '--header', '--referer', '--post-data', '--body-data', '-e', '--execute', '-P', '--directory-prefix', '-t',
    '--tries', '-T', '--timeout', '--load-cookies', '--save-cookies', '-i', '--input-file']),
};
const NO_OPTS = new Set();
let extractCommands = null;
// One written call: its URL targets, whether a target slot is unknown, and where its body goes.
function readCall(c) {
  const tool = c.words[0].match(FETCH_TOOL)[2];
  const unknown = new Set(c.unknown || []);
  const urls = [];
  let opaque = false;
  let outFile = null;
  let headOnly = false;
  for (let i = 1; i < c.words.length; i++) {
    const w = c.words[i];
    if ((VALUE_OPTS[tool] || NO_OPTS).has(w)) {
      if ((tool === 'curl' && (w === '-o' || w === '--output')) || (tool === 'wget' && (w === '-O' || w === '--output-document'))) outFile = c.words[i + 1] || null;
      i++;
      continue;
    }
    if (/^--?[A-Za-z]/.test(w)) {
      const glued = w.match(/^--(?:output|output-document)=(.*)$/) || (tool === 'wget' ? w.match(/^-\w*O(.+)$/) : null);
      if (glued) outFile = glued[1];
      else if (tool === 'curl' && (/^-[A-Za-z]*[OI]/.test(w) || w === '--remote-name' || w === '--head')) headOnly = true;
      else if (tool === 'wget' && /^-\w*O$/.test(w)) { outFile = c.words[i + 1] || null; i++; }
      continue;
    }
    // A word filled at run time is still a target when its literal text spells the whole host
    // (`"https://www.reddit.com/search.json?q=$(…)"`); a host built at run time is unknowable.
    if (unknown.has(i) && !/^https?:\/\/[^/?#\s]+[/?#]/i.test(w)) { opaque = true; continue; }
    if (/^https?:\/\//i.test(w)) urls.push(w);
  }
  const toStdout = outFile === '-' || (!outFile && !headOnly && tool === 'curl');
  return { urls, opaque, outFile: outFile && outFile !== '-' && outFile !== '/dev/null' ? outFile : null, toStdout };
}
// The hosts this command's fetches provably target ([] when it cannot say), and whether any fetched
// body can have reached the output (stdout, or a written file a later command reads back).
function fetchTargets(cmd) {
  if (!FETCH_TEXT.test(cmd)) return { urls: [], bodyShown: false };
  let commands;
  try {
    if (!extractCommands) ({ extractCommands } = require('./lib/shell-commands.js'));
    const ex = extractCommands(cmd, { fillTopLevel: true, oneReading: true });
    if (ex.budget) return { urls: [], bodyShown: false }; // stopped short (its step budget): no evidence either
    ({ commands } = ex);
  } catch { return { urls: [], bodyShown: false }; } // a parse failure is no evidence
  const groups = []; // a for-list's alternatives are one written call
  commands.forEach((c, i) => {
    if (!c.words || !c.words.length || !FETCH_TOOL.test(c.words[0])) return;
    const call = { ...readCall(c), at: i };
    if (c.alt && groups.length && groups[groups.length - 1].at === i - 1) {
      const g = groups[groups.length - 1];
      g.urls.push(...call.urls); g.opaque = g.opaque || call.opaque; g.at = i;
      g.toStdout = g.toStdout || call.toStdout; if (call.outFile) g.outFiles.push(call.outFile);
    } else groups.push({ ...call, outFiles: call.outFile ? [call.outFile] : [] });
  });
  if (!groups.length || groups.some((g) => g.opaque || !g.urls.length)) return { urls: [], bodyShown: false };
  const remote = (u) => { const h = hostOf(u); return h && !LOCAL_HOST.test(h); };
  const urls = groups.flatMap((g) => g.urls).filter(remote);
  if (!urls.length || urls.some((u) => API_URL.test(u) || isRobots(u))) return { urls: [], bodyShown: false };
  const byHost = new Map(urls.map((u) => [hostOf(u), u]));
  // Separate written calls must agree on one host; one looped call may name several.
  if (groups.length > 1 && byHost.size > 1) return { urls: [], bodyShown: false };
  const later = (g) => commands.slice(g.at + 1).some((c) => (c.words || []).some((w) => g.outFiles.some((f) => w === f || w.endsWith(`/${f}`))));
  return { urls: [...byHost.values()], all: urls, bodyShown: groups.some((g) => g.toStdout || later(g)) };
}
// PER-LINE LOOP PAIRING (2026-12-06, F2 of the four-week readout). One looped call blames each host it
// fetched, and the stop text names each host's last URL; but a status loop that prints `<code> <url>` on
// one line says which URL got which code. Each URL takes the lines that carry it as a WHOLE token (a site
// root is a prefix of its own pages), and each such line must hold exactly ONE status-shaped token (000 or
// 100-599), wherever it sits (`<url> 403` too, which the bare-line rule never read). Two would leave the
// status unknown: under -w '%{size_download} %{http_code}', "403 200 <url>" is a 403-byte page that
// answered 200. null unless every URL paired: output with no URLs keeps the loop rule, and pairing by
// position was declined (an iteration printing zero or two code lines would move a block onto a URL
// that answered 200).
const STATUS_TOKEN = /^(000|[1-5]\d\d)$/;
function pairByLine(urls, output) {
  const lines = output.split('\n').map((l) => l.trim().split(/\s+/));
  const paired = [];
  for (const url of urls) {
    const codes = [];
    for (const t of lines.filter((w) => w.includes(url))) {
      const s = t.filter((w) => STATUS_TOKEN.test(w));
      if (s.length !== 1) return null;
      codes.push(Number(s[0]));
    }
    if (!codes.length) return null;
    paired.push([url, codes]);
  }
  return paired;
}
const WRITE_OUT_CODE = /%\{(http_code|response_code)\}/;
const BARE_CODE_LINES = /^[ \t]*(401|403|429|503)(?=\s|$)/gm;
// BARE 401/503 (2026-12-06). A Bash fetch's 401 or 503 is a wall only when a bot-wall page shows in the
// output: a status-only probe's bare 503 was GitHub's blob view recovering within the turn, and its 401 an
// OCI token endpoint refusing an anonymous pull (four-week readout, 4 of 11 curl blocks). 403 and 429 stand
// alone. Every status in the output is read, so a 503 followed by a 403 still blocks. WebFetch is unchanged.
const CURL_WALL_CODES = new Set([403, 429]);
function wallStatus(code, mk) { return CURL_WALL_CODES.has(code) || (BLOCK_CODES.has(code) && !!mk); }
function statusCodes(output, writeOut) {
  const codes = [...output.matchAll(new RegExp(STATUS_IN_OUTPUT.source, 'g'))].map((m) => Number(m[1]));
  if (writeOut) codes.push(...[...output.matchAll(BARE_CODE_LINES)].map((m) => Number(m[1])));
  return codes;
}
// An API endpoint's 401/403/429 is auth or rate limiting; no rung solves it.
const API_URL = /^https?:\/\/(api\.[^/]+|[^/]+\/(?:[^?#]*\/)?\.?api\/)/i;
// robots.txt is crawl-policy metadata: an agent records it, nobody answers from it (2026-10-09).
function isRobots(url) { try { return new URL(url).pathname.toLowerCase() === '/robots.txt'; } catch { return false; } }
const BLOCK_WORD = /\b(blocked|block|forbidden|access denied|40[13]|429|503|captcha|challenge|paywall|unreachable)\b/i;
const RUNG_WORD = /\b(jina|headed|web-get|wayback|archive\.org)\b/i;
// The agent ended on a quota / API failure: a continuation would fail the same way (replay,
// 2026-10-02: a subagent whose last message was the session-limit notice).
const DEAD_AGENT = /^(You've hit your (session|usage|weekly) limit|API Error|Claude AI usage limit reached)/i;

function log(msg) {
  try {
    fs.mkdirSync(path.dirname(LOG), { recursive: true });
    fs.appendFileSync(LOG, `${new Date().toISOString()} ${msg}\n`);
  } catch { /* logging must never fail the hook */ }
}

function stripWww(h) { return h.replace(/^www\./, ''); }

function hostOf(url) {
  try { return new URL(url).hostname.toLowerCase(); } catch { return ''; }
}

function urlsIn(text) {
  return (String(text).match(/https?:\/\/[^\s'"`<>)\]|;]+/g) || []);
}

// Tail-read: the last MAX_BYTES of the file, minus a partial leading line.
function tailLines(file) {
  const fd = fs.openSync(file, 'r');
  try {
    const size = fs.fstatSync(fd).size;
    const start = Math.max(0, size - MAX_BYTES);
    const buf = Buffer.alloc(size - start);
    fs.readSync(fd, buf, 0, buf.length, start);
    let text = buf.toString('utf8');
    if (start > 0) text = text.slice(text.indexOf('\n') + 1);
    return text.split('\n').filter(Boolean);
  } finally { fs.closeSync(fd); }
}

function resultText(block) {
  const c = block.content;
  if (typeof c === 'string') return c;
  if (Array.isArray(c)) return c.map((p) => (p && typeof p.text === 'string' ? p.text : '')).join('\n');
  return '';
}

// A chrome-devtools result lists every open tab (`## Pages`, `N: <title> (<url>)`, ours `[selected]`).
// Another tab's "Just a moment..." is not this call's page (2026-10-09). With no [selected] line
// the list is kept whole: an unmarked list is no evidence that our page loaded.
function ownTab(text) {
  const lines = text.split('\n');
  let inPages = false;
  const pageLine = lines.map((l) => {
    if (/^#{1,3} /.test(l)) inPages = /^## Pages\b/.test(l);
    return inPages && /^\d+: /.test(l);
  });
  if (!lines.some((l, i) => pageLine[i] && /\[selected\]/.test(l))) return text;
  return lines.filter((l, i) => !pageLine[i] || /\[selected\]/.test(l)).join('\n');
}

function isHumanEntry(e) {
  if (e.type !== 'user' || e.isMeta) return false;
  const c = e.message && e.message.content;
  if (typeof c === 'string') return c.trim().length > 0;
  if (!Array.isArray(c)) return false;
  return !c.some((b) => b && b.type === 'tool_result') && c.some((b) => b && b.type === 'text');
}

function windowStart(entries, promptId) {
  if (promptId) {
    const i = entries.findIndex((e) => e.promptId === promptId);
    if (i >= 0) return i;
  }
  for (let i = entries.length - 1; i >= 0; i--) if (isHumanEntry(entries[i])) return i;
  return 0;
}

// Classify one finished tool call into zero or more events: {kind:'block'|'climb', host, url, evidence, text}.
function classify(use, resBlock, tur, state) {
  const name = use.name || '';
  const input = use.input || {};
  const text = resultText(resBlock);
  const out = [];

  if (name === 'WebFetch') {
    const url = String(input.url || '');
    if (CLIMB_MARKER.test(url)) return [{ kind: 'climb', text: url }];
    let code = tur && typeof tur.code === 'number' ? tur.code : NaN;
    if (Number.isNaN(code)) {
      const m = text.match(/server returned HTTP (\d{3})|status code (\d{3})/i);
      if (m) code = Number(m[1] || m[2]);
    }
    const host = hostOf(url);
    if (host && !API_URL.test(url) && !isRobots(url) && BLOCK_CODES.has(code)) out.push({ kind: 'block', host, url, evidence: `WebFetch HTTP ${code}` });
    return out;
  }

  if (name === 'Bash') {
    const cmd = String(input.command || '');
    if (CLIMB_MARKER.test(cmd)) return [{ kind: 'climb', text: cmd, bg: BG_HANDLE.test(text) }];
    const { urls, all, bodyShown } = fetchTargets(cmd);
    if (!urls.length) return out;
    const output = tur && (typeof tur.stdout === 'string' || typeof tur.stderr === 'string')
      ? `${tur.stdout || ''}\n${tur.stderr || ''}` : text;
    const mk = bodyShown ? output.match(BLOCK_MARKER) : null;
    // A refusal page in the output belongs to no one URL, so it stops pairing: the loop rule blames all.
    const paired = !mk && WRITE_OUT_CODE.test(cmd) && all.length > 1 ? pairByLine(all, output) : null;
    if (paired) { // a wall on a URL's own line blames that host alone; with none, the loop rule still runs
      for (const [url, codes] of paired) {
        const c = codes.find((x) => wallStatus(x, null));
        if (c && !out.some((e) => e.host === hostOf(url))) out.push({ kind: 'block', host: hostOf(url), url, evidence: `curl HTTP ${c}` });
      }
      if (out.length) return out;
    }
    const wall = statusCodes(output, WRITE_OUT_CODE.test(cmd)).find((c) => wallStatus(c, mk));
    if (wall || mk) for (const url of urls) out.push({ kind: 'block', host: hostOf(url), url, evidence: wall ? `curl HTTP ${wall}` : `curl "${mk[0]}"` });
    return out;
  }

  if (BROWSER_TOOL.test(name)) {
    if (resBlock && resBlock.is_error) return out; // a tool error is no page: not a block, not a climb
    const family = /playwright/.test(name) ? 'pw' : 'cdt';
    let url = String(input.url || '');
    if (url) state.browserUrl[family] = url; else url = state.browserUrl[family] || '';
    const host = hostOf(url);
    if (!host || LOCAL_HOST.test(host)) return out;
    const mk = ownTab(text).match(BLOCK_MARKER);
    if (mk) out.push({ kind: 'block', host, url, evidence: `browser "${mk[0]}"`, browser: true });
    else if (input.url) out.push({ kind: 'climb', text: url, host, browser: true });
  }
  return out;
}

function scan(entries, start) {
  const uses = new Map();
  const hosts = new Map(); // host → {url, evidence} of its first block this turn
  const state = { browserUrl: {} };
  // A tool climb (web-get / Jina / headed / Wayback) resolves a host wherever it falls in the
  // turn: a measuring agent climbs first and probes weaker rungs after, and those later failures
  // are not a give-up (measured on a real 2026-10-01 review agent). A browser navigate that came
  // back unblocked resolves the host only until a later browser block on it — "navigated, then
  // the snapshot showed Access Denied" is still blocked.
  const climbTexts = [];
  const browserOk = new Set();
  let blocksSeen = 0;
  let bgClimbs = 0;
  const apply = (ev) => {
    if (process.env.DHX_BLOCKED_FETCH_GATE_DEBUG === '1') process.stderr.write(`event ${ev.kind} ${ev.host || ''} ${ev.evidence || ev.text.slice(0, 140)}\n`);
    if (ev.kind === 'block') {
      blocksSeen++;
      if (!hosts.has(ev.host)) hosts.set(ev.host, { url: ev.url, evidence: ev.evidence });
      if (ev.browser) browserOk.delete(ev.host);
    } else if (ev.browser) browserOk.add(ev.host);
    else if (ev.bg) { bgClimbs++; climbTexts.push(ev.text.toLowerCase()); }
    else climbTexts.push(ev.text.toLowerCase());
  };
  for (let i = start; i < entries.length; i++) {
    const c = entries[i].message && entries[i].message.content;
    if (!Array.isArray(c)) continue;
    for (const b of c) {
      if (!b) continue;
      if (b.type === 'tool_use') uses.set(b.id, b);
      else if (b.type === 'tool_result' && uses.has(b.tool_use_id)) {
        const u = uses.get(b.tool_use_id);
        uses.delete(b.tool_use_id);
        for (const ev of classify(u, b, entries[i].toolUseResult, state)) apply(ev);
      }
    }
  }
  // A climb still in flight at stop time (no result yet) is still a climb.
  for (const u of uses.values()) {
    const t = u.name === 'Bash' ? String((u.input || {}).command || '') : String((u.input || {}).url || '');
    if (CLIMB_MARKER.test(t)) apply({ kind: 'climb', text: t });
  }
  const climbed = (h) => browserOk.has(h) || climbTexts.some((t) => t.includes(stripWww(h)));
  const unresolved = [...hosts].filter(([h]) => !climbed(h)).map(([host, v]) => ({ host, ...v }));
  return { unresolved, blocksSeen, bgClimbs };
}

function namesHost(msg, host) {
  const lower = msg.toLowerCase();
  if (lower.includes(stripWww(host))) return true;
  const labels = stripWww(host).split('.');
  const sld = labels.length >= 2 ? labels[labels.length - 2] : labels[0];
  return sld.length >= 2 && new RegExp(`\\b${sld.replace(/[^a-z0-9-]/g, '')}\\b`, 'i').test(msg);
}

// HONEST REPORT (2026-12-06). Each unresolved host must be named in the same SENTENCE as a block word
// (a table row counts whole; a sentence ends at . ! or ? before a capital, so "e.g. its" does not split),
// and the block word must sit outside any URL (a `/challenge` path is no report). The rung word may sit
// anywhere. Read across the whole message, a 22,660-char report passed for a host it named only as the
// cited source of a 403 page it never read, because it said "403" about another host (B20 of the
// four-week readout). Binding the rung word too was measured and declined: it refused 2 more honest
// reports of the 6 in the window and caught nothing more.
const URL_TEXT = /https?:\/\/[^\s'"`<>)\]|]+/g;
function reportUnits(msg) {
  return msg.split('\n').flatMap((l) => (/^\s*\|/.test(l) ? [l] : l.split(/(?<=[.!?])\s+(?=[A-Z])/)));
}
function honestAbandon(msg, unresolved) {
  if (!msg || !RUNG_WORD.test(msg)) return false;
  const blockUnits = reportUnits(msg).filter((u) => BLOCK_WORD.test(u.replace(URL_TEXT, ' ')));
  return unresolved.every((u) => blockUnits.some((l) => namesHost(l, u.host)));
}

function lastAssistantText(entries, start) {
  for (let i = entries.length - 1; i >= start; i--) {
    const e = entries[i];
    if (e.type !== 'assistant') continue;
    const c = e.message && e.message.content;
    const t = Array.isArray(c) ? c.filter((b) => b && b.type === 'text').map((b) => b.text).join('\n') : '';
    if (t.trim()) return t;
  }
  return '';
}

// SHADOW helpers (log-only). A task prompt is a human entry that is not a compaction summary or an
// interruption notice; the task window opens at the last one.
const NOT_A_TASK = /^(This session is being continued from a previous conversation|\[Request interrupted by user)/;
function taskStart(entries) {
  for (let i = entries.length - 1; i >= 0; i--) {
    if (!isHumanEntry(entries[i])) continue;
    const c = entries[i].message.content;
    const t = typeof c === 'string' ? c : c.filter((b) => b && b.type === 'text').map((b) => b.text).join('\n');
    if (!NOT_A_TASK.test(t.trim())) return i;
  }
  return 0;
}
function verdictOf(entries, from, msg) {
  const r = scan(entries, from);
  if (!r.unresolved.length) return r.blocksSeen ? `climbed blocks=${r.blocksSeen}` : 'none';
  if (DEAD_AGENT.test(msg.trim())) return 'dead-agent';
  const hs = r.unresolved.map((u) => u.host).join(',');
  return honestAbandon(msg, r.unresolved) ? `reported hosts=${hs}` : `block hosts=${hs}`;
}
function shadow(p, entries, start, tag) {
  const ts = taskStart(entries);
  if (ts === start) return;
  const given = typeof p.last_assistant_message === 'string' && p.last_assistant_message ? p.last_assistant_message : '';
  const task = verdictOf(entries, ts, given || lastAssistantText(entries, ts));
  const enforced = verdictOf(entries, start, given || lastAssistantText(entries, start));
  if (task !== enforced) log(`shadow: ${task} ${tag} enforced=${enforced.split(' ')[0]}`);
}

function safeKey(s) { return String(s || '').replace(/[^A-Za-z0-9._-]/g, '_').slice(0, 80) || 'none'; }

function main(raw) {
  if (process.env.DHX_BLOCKED_FETCH_GATE === '0') return;
  let p;
  try { p = JSON.parse(raw); } catch { log('allow: unparseable hook stdin'); return; }
  if (!p || typeof p !== 'object') { log('allow: hook stdin not an object'); return; }
  if (p.stop_hook_active === true) return;
  const isSub = p.hook_event_name === 'SubagentStop';
  const transcript = isSub ? p.agent_transcript_path : p.transcript_path;
  if (!transcript || !fs.existsSync(transcript)) return;

  const sentinel = path.join(SENTINEL_DIR,
    `${safeKey(p.session_id)}__${safeKey(isSub ? p.agent_id : 'main')}__${safeKey(p.prompt_id)}`);
  if (fs.existsSync(sentinel)) return;

  const lines = tailLines(transcript);
  const entries = [];
  let bad = 0;
  for (const l of lines) { try { entries.push(JSON.parse(l)); } catch { bad++; } }
  if (bad) log(`${entries.length ? 'note' : 'allow'}: ${bad} unparseable transcript line(s) in ${transcript}`);
  if (!entries.length) return;

  const start = windowStart(entries, p.prompt_id);
  const { unresolved, blocksSeen, bgClimbs } = scan(entries, start);
  const tag = `${p.hook_event_name || '?'} session=${p.session_id || '?'} agent=${isSub ? p.agent_id : 'main'}`;
  if (isSub) { try { shadow(p, entries, start, tag); } catch (e) { log(`note: shadow failed ${e && e.message}`); } }
  if (!unresolved.length) {
    if (blocksSeen) log(`allow climbed: ${tag} blocks=${blocksSeen}${bgClimbs ? ` bg=${bgClimbs}` : ''}`);
    return;
  }
  const msg = typeof p.last_assistant_message === 'string' && p.last_assistant_message
    ? p.last_assistant_message : lastAssistantText(entries, start);
  if (DEAD_AGENT.test(msg.trim())) { log(`allow dead-agent: ${tag}`); return; }
  if (honestAbandon(msg, unresolved)) {
    log(`allow reported-blocked: ${tag} hosts=${unresolved.map((u) => u.host).join(',')}`);
    return;
  }

  try {
    fs.mkdirSync(SENTINEL_DIR, { recursive: true, mode: 0o700 });
    fs.writeFileSync(sentinel, `${new Date().toISOString()} ${unresolved.map((u) => u.host).join(',')}\n`);
  } catch (e) {
    log(`allow: sentinel write failed (${e.message}) — refusing to block without a once-only latch`);
    return;
  }
  const shown = unresolved.slice(0, 3).map((u) => `${u.host} (${u.evidence})`).join(', ');
  const first = unresolved[0];
  const reason = `Web block on ${shown} with no escalation. Run ${WEB_GET} '${first.url}' --expect '<exact text the page must contain, e.g. GHz>' `
    + 'in the foreground with Bash timeout 600000 and no "| head" (its headed rung takes minutes), '
    + 'or report the source as blocked with the rungs tried. No Bash? WebFetch cannot reach Jina or Wayback: '
    + 'use a browser tool if you have one; otherwise name each unread host in your final message, say its page '
    + `was not read and which tools you lacked, and do not cite it.\nLadder: ${PLAYBOOK}`;
  log(`BLOCK: ${tag} hosts=${unresolved.map((u) => `${u.host}[${u.evidence}]`).join(',')}`);
  process.stdout.write(JSON.stringify({ decision: 'block', reason }));
}

let raw = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', (d) => { raw += d; });
process.stdin.on('end', () => {
  try { main(raw); } catch (e) { log(`allow: internal error ${e && e.stack ? e.stack.split('\n')[0] : e}`); }
  process.exit(0);
});
