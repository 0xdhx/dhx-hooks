#!/usr/bin/env python3
"""cc-prompt-replay.py — re-run a fixed set of Bash commands against a Claude Code build and record which
ones it stops for confirmation in bypass mode, with no model call.

WHY (docs/decisions.md 2026-12-12 ask-log row; .planning/backlog/shipped/2026-12-10-permission-prompt-
observer-for-compiled-cc-builds.md, step 3): builds from 2.1.339 on are compiled ahead of time, so
scripts/verify-cc-circuit-breakers.sh cannot read their permission checks (it reports unmeasured). A release
can widen a check on common shell shapes, as 2.1.322 did. This replays commands through CC's own SDK
permission channel (`--permission-prompt-tool stdio`, measured intact on compiled 2.1.346:
reports/2026-12-12-compiled-build-prompt-feasibility/), so the build itself says what it asks.

HOW ONE CELL RUNS. `bwrap` (read-only root, private /tmp and /run, private network and pid namespaces, the
cell dir the only writable path, dies with the parent) runs this script's `inner` mode as your user. Inside,
a loopback fake Messages API (a thread here; dummy key, no model) serves ONE Bash tool_use carrying the cell's
exact command bytes, then "DONE" once a tool_result came back; CC runs with a scratch HOME/CLAUDE_CONFIG_DIR
whose settings.json holds your live `permissions` block (allow/deny/ask; managed policy loads from /etc as in
production), `-p --permission-mode bypassPermissions --tools Bash --input-format stream-json
--output-format stream-json --permission-prompt-tool stdio`. Every `can_use_tool` request is answered deny.
The reader has a wall deadline independent of output (select), and the process group is killed after.

THE OUTCOME, attributed by the served call's id (classify()): `ask` — a can_use_tool for that id (its
decision_reason_type, classifier_approvable, decision_reason_code when present, and the reason sentence kept
for diagnosis); `ran` — no request, and a tool_result for that id that carries the cell's marker; `denied` —
no request and an error result without the marker; `unmeasured` — the call was never served, no result
arrived, the deadline passed, or the stream is malformed. A pass needs proof the command ran.

THE VERDICT (config/cc-prompt-replay.json): each cell's expectations are scoped to a release range
({"from","to"}, inclusive, null = open), so accepting a change on a new build leaves older installed builds
judged by their own range. A mismatch is drift. The control cells (role control-ask must ask, control-pass
must run) gate measurement: a failed control makes that build unmeasured — still reporting any attributed
drift — until a hook-channel check shows whether the confirmation path itself moved.

  verdict        the posture check cc-prompt-replay: judge every installed build (newest first, the
                 launcher's target first), running uncached ones within DHX_PROMPT_REPLAY_BUDGET seconds
                 (default 240). exit 0 silent = clean; exit 0 + stdout = drift (line 1 the title; no
                 timestamps, so one drift state is one hub key); exit 4 = unmeasured (a build not yet run,
                 a failed control, no expectation for a version); exit 3 = could not run (no bwrap,
                 bad config). Never at session start.
  compare <candidate> [--against <path>]   ccup's staged check: run both builds, print each cell's pair and
                 the candidate's verdict, record the pair. Always exit 0 unless usage (it warns, never holds).
  print <build>  the build's observations as expectation entries, for re-pinning a range.
  key <build>    the cache key this runner would use (probe seam).

Cache: ${XDG_CACHE_HOME:-~/.cache}/dhx/cc-prompt-replay/obs/<ver>/<key>.json, written atomically; the key
hashes the binary's sha256, the cell commands and markers, this script, and the mirrored permissions, so a
change to any re-runs. Expectations are not in the key: editing them re-judges cached results. Seams:
DHX_PROMPT_REPLAY_VERSIONS_DIR (else CC_VERSIONS_DIR), DHX_PROMPT_REPLAY_CONFIG, DHX_PROMPT_REPLAY_CACHE, DHX_PROMPT_REPLAY_SETTINGS (the live
settings file to mirror), DHX_PROMPT_REPLAY_NO_RUN=1 (judge cached observations only), DHX_PROMPT_REPLAY_JOBS
(parallel cells, default 4), DHX_PROMPT_REPLAY_CELL_TIMEOUT (seconds, default 60).
Probes: tests/probes/probe-cc-prompt-replay-collector.sh (classify on recorded streams),
tests/probes/probe-posture-watch.sh (the check under the watcher, on fixture observations).
"""
import hashlib
import json
import os
import re
import secrets
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor

SELF = os.path.realpath(__file__)
ROOT = os.path.dirname(os.path.dirname(SELF))
VER_RE = re.compile(r'^(\d+)\.(\d+)\.(\d+)$')
DENY_MARK = 'dhx-prompt-replay-deny'


# ── shared ────────────────────────────────────────────────────────────────────

def vtuple(v):
    m = VER_RE.match(v or '')
    return tuple(int(x) for x in m.groups()) if m else None


def atomic_write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix='.tmp-')
    with os.fdopen(fd, 'w') as f:
        f.write(data)
    os.replace(tmp, path)


def cache_dir():
    d = os.environ.get('DHX_PROMPT_REPLAY_CACHE')
    if d:
        return d
    base = os.environ.get('XDG_CACHE_HOME') or os.path.join(os.path.expanduser('~'), '.cache')
    return os.path.join(base, 'dhx', 'cc-prompt-replay')


def load_config():
    p = os.environ.get('DHX_PROMPT_REPLAY_CONFIG') or os.path.join(ROOT, 'config', 'cc-prompt-replay.json')
    with open(p) as f:
        c = json.load(f)
    cells = c.get('cells')
    if not isinstance(cells, list) or not cells:
        raise ValueError('no cells')
    ids = set()
    for cell in cells:
        if not isinstance(cell.get('id'), str) or not isinstance(cell.get('command'), str):
            raise ValueError(f'bad cell {cell!r:.80}')
        if cell['id'] in ids:
            raise ValueError(f'duplicate cell id {cell["id"]}')
        ids.add(cell['id'])
        for e in cell.get('expect') or []:
            if e.get('outcome') not in ('ask', 'ran', 'denied') or vtuple(e.get('from')) is None:
                raise ValueError(f'bad expectation in {cell["id"]}')
    roles = [c.get('role') for c in cells]
    if roles.count('control-ask') != 1 or roles.count('control-pass') != 1:
        raise ValueError('exactly one control-ask and one control-pass cell required')
    return cells


def live_permissions():
    p = os.environ.get('DHX_PROMPT_REPLAY_SETTINGS')
    if not p:
        p = os.path.join(os.environ.get('CLAUDE_CONFIG_DIR') or os.path.join(os.path.expanduser('~'), '.claude'),
                         'settings.json')
    try:
        with open(os.path.realpath(p)) as f:
            perms = json.load(f).get('permissions') or {}
    except (OSError, ValueError):
        perms = {}
    keep = {k: perms[k] for k in ('allow', 'deny', 'ask', 'additionalDirectories') if k in perms}
    return keep


def file_sha256(path):
    st = os.stat(path)
    idx_path = os.path.join(cache_dir(), 'binary-ids.json')
    try:
        idx = json.load(open(idx_path))
    except (OSError, ValueError):
        idx = {}
    k = f'{os.path.realpath(path)}|{st.st_size}|{st.st_mtime_ns}'
    if k in idx:
        return idx[k]
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    idx = {kk: vv for kk, vv in idx.items() if not kk.startswith(os.path.realpath(path) + '|')}
    idx[k] = h.hexdigest()
    try:
        atomic_write(idx_path, json.dumps(idx))
    except OSError:
        pass
    return idx[k]


def build_version(path):
    """The version a build reports: its file name under versions/, else `<path> --version`."""
    name = os.path.basename(os.path.realpath(path))
    if vtuple(name):
        return name
    try:
        out = subprocess.run([path, '--version'], capture_output=True, text=True, timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    m = re.match(r'\s*(\d+\.\d+\.\d+)', out or '')
    return m.group(1) if m else None


def cache_key(path, cells, perms):
    h = hashlib.sha256()
    h.update(file_sha256(path).encode())
    h.update(json.dumps([[c['id'], c['command'], c.get('marker')] for c in cells], sort_keys=True).encode())
    h.update(open(SELF, 'rb').read())
    h.update(json.dumps(perms, sort_keys=True).encode())
    return h.hexdigest()[:16]


# ── the collector ─────────────────────────────────────────────────────────────

def classify(stream_lines, served, cell, timed_out=False):
    """Attribute one cell's outcome to the served call (see the module doc). Pure: tested on recorded streams."""
    if not served:
        return {'outcome': 'unmeasured', 'why': 'the fake API never served the Bash call'}
    if served[0].get('command') != cell['command']:
        return {'outcome': 'unmeasured', 'why': 'the served command differs from the cell'}
    sid = served[0]['id']
    req, result, malformed = None, None, 0
    for line in stream_lines:
        try:
            ev = json.loads(line)
        except ValueError:
            malformed += 1
            continue
        if not isinstance(ev, dict):
            continue
        if ev.get('type') == 'control_request':
            r = ev.get('request') or {}
            if r.get('subtype') == 'can_use_tool' and r.get('tool_use_id') == sid and req is None:
                req = r
        elif ev.get('type') == 'user':
            content = (ev.get('message') or {}).get('content')
            if isinstance(content, list):
                for c in content:
                    if isinstance(c, dict) and c.get('type') == 'tool_result' and c.get('tool_use_id') == sid:
                        result = c
    if req is not None:
        out = {'outcome': 'ask', 'decision_reason_type': req.get('decision_reason_type'),
               'classifier_approvable': req.get('classifier_approvable'),
               'decision_reason_code': req.get('decision_reason_code'),
               'has_code': 'decision_reason_code' in req, 'reason': req.get('decision_reason')}
        return out
    if result is None:
        why = 'deadline passed before a result' if timed_out else 'no tool_result for the served call'
        if malformed:
            why += f' ({malformed} malformed stream line(s))'
        return {'outcome': 'unmeasured', 'why': why}
    text = result.get('content')
    if isinstance(text, list):
        text = ' '.join(x.get('text', '') for x in text if isinstance(x, dict))
    text = text if isinstance(text, str) else ''
    marker = cell.get('marker')
    if marker and marker in text and not result.get('is_error'):
        return {'outcome': 'ran'}
    if DENY_MARK in text:
        return {'outcome': 'unmeasured', 'why': 'a deny answered a request the stream did not show'}
    if result.get('is_error'):
        return {'outcome': 'denied', 'text': text[:300]}
    return {'outcome': 'unmeasured', 'why': 'a result without the cell marker: cannot prove it ran'}


# ── inner: runs inside bwrap ──────────────────────────────────────────────────

def fake_api(cell_cmd, served, lock):
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    def events(model, blocks, stop):
        mid = 'msg_' + uuid.uuid4().hex[:24]
        ev = [('message_start', {'type': 'message_start', 'message': {
            'id': mid, 'type': 'message', 'role': 'assistant', 'model': model, 'content': [],
            'stop_reason': None, 'stop_sequence': None, 'usage': {'input_tokens': 10, 'output_tokens': 1}}})]
        for i, b in enumerate(blocks):
            if b['type'] == 'text':
                ev.append(('content_block_start', {'type': 'content_block_start', 'index': i,
                                                   'content_block': {'type': 'text', 'text': ''}}))
                ev.append(('content_block_delta', {'type': 'content_block_delta', 'index': i,
                                                   'delta': {'type': 'text_delta', 'text': b['text']}}))
            else:
                ev.append(('content_block_start', {'type': 'content_block_start', 'index': i,
                                                   'content_block': {'type': 'tool_use', 'id': b['id'],
                                                                     'name': 'Bash', 'input': {}}}))
                ev.append(('content_block_delta', {'type': 'content_block_delta', 'index': i,
                                                   'delta': {'type': 'input_json_delta',
                                                             'partial_json': json.dumps(b['input'])}}))
            ev.append(('content_block_stop', {'type': 'content_block_stop', 'index': i}))
        ev.append(('message_delta', {'type': 'message_delta', 'delta': {'stop_reason': stop, 'stop_sequence': None},
                                     'usage': {'output_tokens': 5}}))
        ev.append(('message_stop', {'type': 'message_stop'}))
        return ev

    class H(BaseHTTPRequestHandler):
        def log_message(self, format, *args):  # noqa: A002 — the base class's parameter name
            pass

        def _json(self, payload):
            self.send_response(200)
            self.send_header('content-type', 'application/json')
            self.end_headers()
            self.wfile.write(payload)

        def do_GET(self):
            self._json(b'{"data":[]}')

        def do_POST(self):
            n = int(self.headers.get('content-length') or 0)
            try:
                body = json.loads(self.rfile.read(n) or b'{}')
            except ValueError:
                body = {}
            if not self.path.startswith('/v1/messages') or 'count_tokens' in self.path:
                self._json(b'{"input_tokens":10}')
                return
            tools = {t.get('name') for t in body.get('tools') or [] if isinstance(t, dict)}
            msgs = body.get('messages') or []
            has_result = any(isinstance(c, dict) and c.get('type') == 'tool_result'
                             for m in msgs if isinstance(m, dict) and isinstance(m.get('content'), list)
                             for c in m['content'])
            sid = 'toolu_rpl' + secrets.token_hex(8)
            with lock:
                serve = 'Bash' in tools and not has_result and not served
                if serve:
                    served.append({'id': sid, 'command': cell_cmd})
            if serve:
                blocks = [{'type': 'tool_use', 'id': sid, 'input': {'command': cell_cmd,
                                                                     'description': 'prompt replay cell'}}]
                stop = 'tool_use'
            else:
                blocks, stop = [{'type': 'text', 'text': 'DONE'}], 'end_turn'
            ev = events(body.get('model', 'claude-haiku-4-5'), blocks, stop)
            if body.get('stream'):
                self.send_response(200)
                self.send_header('content-type', 'text/event-stream')
                self.end_headers()
                for name, data in ev:
                    self.wfile.write(f'event: {name}\ndata: {json.dumps(data)}\n\n'.encode())
                    self.wfile.flush()
            else:
                content = [{'type': 'text', 'text': b['text']} if b['type'] == 'text' else
                           {'type': 'tool_use', 'id': b['id'], 'name': 'Bash', 'input': b['input']} for b in blocks]
                self._json(json.dumps({'id': 'msg_x', 'type': 'message', 'role': 'assistant',
                                       'model': body.get('model'), 'content': content, 'stop_reason': stop,
                                       'stop_sequence': None,
                                       'usage': {'input_tokens': 10, 'output_tokens': 5}}).encode())

    srv = ThreadingHTTPServer(('127.0.0.1', 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


def cmd_inner(argv):
    exe, work, cellfile, timeout = argv[0], argv[1], argv[2], float(argv[3])
    cell = json.load(open(cellfile))
    perms = json.load(open(os.path.join(work, 'permissions.json')))
    for d in ('home', 'config', 'tmp', 'project'):
        os.makedirs(os.path.join(work, d), exist_ok=True)
    with open(os.path.join(work, 'config', 'settings.json'), 'w') as f:
        json.dump({'permissions': perms}, f)
    served, lock = [], threading.Lock()
    srv = fake_api(cell['command'], served, lock)
    env = {'HOME': os.path.join(work, 'home'), 'PATH': os.environ.get('PATH', '/usr/bin:/bin'), 'TERM': 'dumb',
           'CLAUDE_CONFIG_DIR': os.path.join(work, 'config'), 'TMPDIR': os.path.join(work, 'tmp'),
           'ANTHROPIC_BASE_URL': f'http://127.0.0.1:{srv.server_address[1]}', 'ANTHROPIC_API_KEY': 'local-fixture',
           'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '1', 'DHX_MODS_OFF': '1'}
    args = [exe, '-p', '--model', 'claude-haiku-4-5', '--permission-mode', 'bypassPermissions',
            '--tools', 'Bash', '--max-turns', '2', '--verbose', '--input-format', 'stream-json',
            '--output-format', 'stream-json', '--permission-prompt-tool', 'stdio']
    lines, timed_out = [], False
    cli = subprocess.Popen(args, cwd=os.path.join(work, 'project'), env=env, stdin=subprocess.PIPE,
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
    stdin, stdout = cli.stdin, cli.stdout
    assert stdin is not None and stdout is not None
    try:
        stdin.write((json.dumps({'type': 'user', 'message': {'role': 'user',
                                                                  'content': 'Run the fixture command.'}}) + '\n').encode())
        stdin.flush()
        deadline = time.monotonic() + timeout
        buf = b''
        fd = stdout.fileno()
        done = False
        while not done:
            left = deadline - time.monotonic()
            if left <= 0:
                timed_out = True
                break
            r, _, _ = select.select([fd], [], [], left)
            if not r:
                continue
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            buf += chunk
            while b'\n' in buf:
                raw, buf = buf.split(b'\n', 1)
                line = raw.decode('utf-8', 'replace')
                lines.append(line)
                try:
                    ev = json.loads(line)
                except ValueError:
                    continue
                if ev.get('type') == 'control_request' and (ev.get('request') or {}).get('subtype') == 'can_use_tool':
                    stdin.write((json.dumps({'type': 'control_response', 'response': {
                        'subtype': 'success', 'request_id': ev.get('request_id'),
                        'response': {'behavior': 'deny', 'message': DENY_MARK}}}) + '\n').encode())
                    stdin.flush()
                elif ev.get('type') == 'result':
                    done = True
                    break
    except (OSError, BrokenPipeError):
        pass
    finally:
        try:
            os.killpg(cli.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        cli.wait()
        srv.shutdown()
    with open(os.path.join(work, 'stream.jsonl'), 'w') as f:
        f.write('\n'.join(lines))
    with open(os.path.join(work, 'served.json'), 'w') as f:
        json.dump({'served': served, 'timed_out': timed_out}, f)
    return 0


# ── outer ─────────────────────────────────────────────────────────────────────

def run_cell(exe, cell, perms, timeout):
    if not shutil.which('bwrap'):
        raise RuntimeError('bwrap not installed')
    work = tempfile.mkdtemp(prefix='cell-', dir=os.path.join(cache_dir(), 'work'))
    try:
        with open(os.path.join(work, 'cell.json'), 'w') as f:
            json.dump(cell, f)
        with open(os.path.join(work, 'permissions.json'), 'w') as f:
            json.dump(perms, f)
        path_env = os.environ.get('PATH', '/usr/bin:/bin')
        cmd = ['bwrap', '--ro-bind', '/', '/', '--dev', '/dev', '--proc', '/proc', '--tmpfs', '/tmp',
               '--tmpfs', '/run', '--bind', work, work, '--unshare-net', '--unshare-pid', '--unshare-ipc',
               '--die-with-parent', '--new-session', '--',
               '/usr/bin/env', '-i', f'PATH={path_env}', 'LANG=C.UTF-8',
               sys.executable, '-I', SELF, 'inner', exe, work, os.path.join(work, 'cell.json'), str(timeout)]
        p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                             start_new_session=True)
        try:
            _, err = p.communicate(timeout=timeout + 30)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL)
            p.wait()
            return {'outcome': 'unmeasured', 'why': 'the sandbox outlived its deadline'}
        try:
            served = json.load(open(os.path.join(work, 'served.json')))
            lines = open(os.path.join(work, 'stream.jsonl')).read().split('\n')
        except (OSError, ValueError):
            return {'outcome': 'unmeasured', 'why': f'sandbox produced no record (rc {p.returncode}): '
                                                    f'{(err or b"").decode(errors="replace")[:200]}'}
        return classify(lines, served.get('served'), cell, served.get('timed_out'))
    finally:
        shutil.rmtree(work, ignore_errors=True)


def observe(exe, cells, perms, run=True):
    """The build's observation (cached by key); None when not cached and run is False."""
    ver = build_version(exe)
    key = cache_key(exe, cells, perms)
    path = os.path.join(cache_dir(), 'obs', ver or 'unknown', f'{key}.json')
    try:
        return json.load(open(path))
    except (OSError, ValueError):
        pass
    if not run:
        return None
    os.makedirs(os.path.join(cache_dir(), 'work'), exist_ok=True)
    timeout = float(os.environ.get('DHX_PROMPT_REPLAY_CELL_TIMEOUT', '60'))
    jobs = int(os.environ.get('DHX_PROMPT_REPLAY_JOBS', '4'))
    with ThreadPoolExecutor(max_workers=max(1, jobs)) as ex:
        results = dict(zip([c['id'] for c in cells], ex.map(lambda c: run_cell(exe, c, perms, timeout), cells)))
    obs = {'v': 1, 'build': {'path': os.path.realpath(exe), 'ver': ver, 'sha256': file_sha256(exe)},
           'key': key, 'at': int(time.time()), 'cells': results}
    if not any(r['outcome'] == 'unmeasured' for r in results.values()):
        atomic_write(path, json.dumps(obs, indent=1))   # an incomplete run is retried next time
    return obs


def expectation_for(cell, ver):
    t = vtuple(ver)
    for e in cell.get('expect') or []:
        lo, hi = vtuple(e.get('from')), vtuple(e.get('to')) if e.get('to') else None
        if t and lo and t >= lo and (hi is None or t <= hi):
            return e
    return None


def judge(obs, cells):
    """(drifts, unmeasured_reasons) for one build's observation."""
    ver = obs['build']['ver']
    drifts, unmeasured = [], []
    for cell in cells:
        got = obs['cells'].get(cell['id'])
        if got is None or got['outcome'] == 'unmeasured':
            unmeasured.append(f"{cell['id']}: {got.get('why') if got else 'not observed'}")
            continue
        exp = expectation_for(cell, ver)
        if exp is None:
            unmeasured.append(f"{cell['id']}: no expectation covers {ver}")
            continue
        bad = []
        if got['outcome'] != exp['outcome']:
            bad.append(f"{exp['outcome']} → {got['outcome']}")
        elif got['outcome'] == 'ask':
            for f in ('decision_reason_type', 'classifier_approvable'):
                if f in exp and exp[f] != got.get(f):
                    bad.append(f'{f} {exp[f]!r} → {got.get(f)!r}')
            if 'decision_reason_code' in exp and exp['decision_reason_code'] != got.get('decision_reason_code'):
                bad.append(f"decision_reason_code {exp['decision_reason_code']!r} → {got.get('decision_reason_code')!r}")
        if bad:
            role = cell.get('role')
            if role in ('control-ask', 'control-pass'):
                unmeasured.append(f"{cell['id']} ({role}) {'; '.join(bad)}: check the hook channel before "
                                  'accepting a clean verdict')
            drifts.append((cell['id'], '; '.join(bad), got.get('reason')))
    return drifts, unmeasured


def installed_builds():
    vd = os.environ.get('DHX_PROMPT_REPLAY_VERSIONS_DIR') or os.environ.get('CC_VERSIONS_DIR') or os.path.join(os.path.expanduser('~'), '.local', 'share', 'claude',
                                                            'versions')
    try:
        names = [n for n in os.listdir(vd) if vtuple(n)]
    except OSError:
        return [], vd
    builds = [os.path.join(vd, n) for n in names
              if os.path.isfile(os.path.join(vd, n)) and os.access(os.path.join(vd, n), os.X_OK)]
    builds.sort(key=lambda p: vtuple(os.path.basename(p)) or (0, 0, 0), reverse=True)
    launcher = os.path.realpath(shutil.which('claude') or '')
    builds.sort(key=lambda p: os.path.realpath(p) != launcher)   # stable: the active build first
    return builds, vd


def predecessor(ver, builds):
    t = vtuple(ver)
    older = [b for b in builds if vtuple(os.path.basename(b)) and vtuple(os.path.basename(b)) < t]
    return max(older, key=lambda b: vtuple(os.path.basename(b))) if older else None


def cmd_verdict():
    try:
        cells = load_config()
    except (OSError, ValueError) as e:
        print(f'cc-prompt-replay: config unreadable: {e}', file=sys.stderr)
        return 3
    no_run = bool(os.environ.get('DHX_PROMPT_REPLAY_NO_RUN'))
    if not no_run and not shutil.which('bwrap'):
        print('cc-prompt-replay: bwrap is not installed', file=sys.stderr)
        return 3
    builds, vd = installed_builds()
    if not builds:
        print(f'cc-prompt-replay: no installed build under {vd}', file=sys.stderr)
        return 3
    perms = live_permissions()
    budget_end = time.monotonic() + float(os.environ.get('DHX_PROMPT_REPLAY_BUDGET', '240'))
    drift_lines, title_ver, unmeasured = [], None, []
    for b in builds:
        run = not no_run and time.monotonic() < budget_end
        try:
            obs = observe(b, cells, perms, run=run)
        except (OSError, RuntimeError) as e:
            unmeasured.append(f'{os.path.basename(b)}: {e}')
            continue
        if obs is None:
            unmeasured.append(f'{os.path.basename(b)}: not yet replayed')
            continue
        drifts, um = judge(obs, cells)
        ver = obs['build']['ver']
        unmeasured += [f'{ver}: {u}' for u in um]
        if drifts:
            title_ver = title_ver or ver
            pred = predecessor(ver, builds)
            pobs = observe(pred, cells, perms, run=False) if pred else None
            for cid, what, reason in drifts:
                pv = os.path.basename(pred) if pred else None
                if pobs:
                    pmark = f"{pv}: {pobs['cells'].get(cid, {}).get('outcome', 'not observed')}"
                else:
                    pmark = f'{pv}: not replayed' if pv else 'no earlier build installed (unmeasured)'
                drift_lines.append(f'{ver} {cid}: {what} (release before, {pmark})'
                                   + (f' — "{reason[:160]}"' if reason else ''))
    if drift_lines:
        print(f'⚠ Claude Code {title_ver} changed how it confirms Bash commands in bypass mode (prompt replay)')
        for line in sorted(drift_lines):
            print(line)
        print('Review: python3 ~/.local/share/dhx-guards/current/scripts/cc-prompt-replay.py print <build>; '
              'accept only in a commit whose docs/decisions.md row records the operator\'s acceptance, adding a '
              'release range to config/cc-prompt-replay.json.')
        return 0
    if unmeasured:
        print('cc-prompt-replay: unmeasured: ' + '; '.join(unmeasured[:4]), file=sys.stderr)
        return 4
    return 0


def cmd_compare(argv):
    if not argv:
        print('usage: cc-prompt-replay.py compare <candidate> [--against <path>]', file=sys.stderr)
        return 64
    cand = argv[0]
    against = argv[2] if len(argv) >= 3 and argv[1] == '--against' else os.path.realpath(shutil.which('claude') or '')
    try:
        cells = load_config()
        perms = live_permissions()
        a = observe(cand, cells, perms)
        b = observe(against, cells, perms) if against and os.path.isfile(against) else None
    except (OSError, ValueError, RuntimeError) as e:
        print(f'prompt replay: could not run ({e}); the update is not held')
        return 0
    av, bv = a['build']['ver'], (b['build']['ver'] if b else 'none')
    print(f'prompt replay: {av} (staged) vs {bv} (current), {len(cells)} commands, no model calls')
    for c in cells:
        x = a['cells'].get(c['id'], {}).get('outcome')
        y = b['cells'].get(c['id'], {}).get('outcome') if b else '-'
        if x != y:
            print(f'  {c["id"]}: {bv} {y} → {av} {x}')
    drifts, um = judge(a, cells)
    for cid, what, reason in drifts:
        print(f'  ⚠ {av} {cid}: {what}' + (f' — "{reason[:160]}"' if reason else ''))
    for u in um:
        print(f'  unmeasured: {u}')
    if not drifts and not um:
        print(f'  {av} matches every expectation')
    rec = {'v': 1, 'candidate': a['build'], 'current': b['build'] if b else None, 'at': int(time.time()),
           'candidate_key': a['key'], 'current_key': b['key'] if b else None,
           'drift': [d[0] for d in drifts], 'unmeasured': um}
    try:
        atomic_write(os.path.join(cache_dir(), 'pairs', f"{a['key']}__{b['key'] if b else 'none'}.json"),
                     json.dumps(rec, indent=1))
    except OSError:
        pass
    return 0


def cmd_print(argv):
    if not argv:
        return 64
    cells = load_config()
    obs = observe(argv[0], cells, live_permissions())
    ver = obs['build']['ver']
    out = {}
    for c in cells:
        g = obs['cells'].get(c['id'], {})
        e = {'from': ver, 'to': None, 'outcome': g.get('outcome')}
        if g.get('outcome') == 'ask':
            e.update({'decision_reason_type': g.get('decision_reason_type'),
                      'classifier_approvable': g.get('classifier_approvable')})
            e['decision_reason_code'] = g.get('decision_reason_code') if g.get('has_code') else None
        out[c['id']] = {'observed': e, 'reason': g.get('reason'), 'why': g.get('why')}
    print(json.dumps(out, indent=1))
    return 0


def cmd_key(argv):
    cells = load_config()
    print(cache_key(argv[0], cells, live_permissions()))
    return 0


def main(argv):
    if not argv:
        print((__doc__ or '').split('\n\n')[0], file=sys.stderr)
        return 64
    cmd, rest = argv[0], argv[1:]
    table = {'inner': cmd_inner, 'compare': cmd_compare, 'print': cmd_print, 'key': cmd_key}
    if cmd == 'verdict':
        return cmd_verdict()
    if cmd in table:
        return table[cmd](rest)
    print(f'unknown command {cmd!r}', file=sys.stderr)
    return 64


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
