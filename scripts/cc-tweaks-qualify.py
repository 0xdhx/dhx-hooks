#!/usr/bin/env python3
"""cc-tweaks-qualify.py — check the pinned dhx-tweaks config against a staged Claude Code build before
the launcher moves to it.

WHY (docs/decisions.md 2026-12-17 dhx-tweaks row; skills docs/research/tweakcc-fork.md "The proof" and
"/ccup upkeep"): builds from 2.1.339 on are compiled ahead of time, so tweakcc cannot patch them; the
customizations ride the managed mod `dhx-tweaks@dhx-mods` instead, as anchored text edits. A vendor
rewording under an anchor makes an edit stop applying (the session silently gets vendor text), and a bad
edit could change more of the request than it names. `ccup` runs `compare` on each staged build, after
stage_replay, while nothing live has moved, and keeps the launcher where it is unless this exits 0.

CONTRACT (dotfiles bin/ccup depends on it verbatim):
  cc-tweaks-qualify.py compare <staged-binary> --version <ver>
  cc-tweaks-qualify.py accept <binary> --version <ver>
  cc-tweaks-qualify.py pin
  Config C = ${DHX_TWEAKS_CONFIG:-$HOME/.claude/dhx-tweaks.json}; pin file C + ".sha256" holds the hex
  sha256 of C. `pin` writes it (after the operator reviewed C) and prints it.
  Every output line begins `tweaks: `. Exit codes:
    0  PASS, OMIT (only edits marked "required": false skipped, named), or nothing configured (no C:
       `tweaks: none configured`, nothing launched)
    3  REFUSE: C exists but its pin is missing or does not match
    4  ERROR: could not judge (no bwrap, binary unreadable or unrunnable, no request reached the receiver,
       the mod not admitted per the debug log, results not bound to this binary's sha256, ...)
    5  HOLD: a required edit did not apply, or the edits changed something they do not name
  An edit is required unless it carries "required": false. A cached verdict prints `(cached)`.

HOW IT JUDGES. One `bwrap` sandbox (read-only root, so the REAL /etc/claude-code and the deployed managed
mod load as in production; private /tmp, /run, network, pid and ipc namespaces; the work dir the only
writable path; dies with this process) runs this script's `inner` mode under `env -i`. Inside, a loopback
fake Messages API answers every request 400 and keeps request text in memory only. The staged binary
runs twice in print mode with a scratch HOME and CLAUDE_CONFIG_DIR, both with DHX_TWEAKS_TRACE (section
ids and lengths, never text): arm `empty` (DHX_TWEAKS_CONFIG = a path that does not exist) and arm
`custom` (DHX_TWEAKS_CONFIG = a scratch copy of the pinned C whose `status` names a scratch file).
DHX_MODS_OFF is never set. The first main request of each arm is compared in memory; only lengths,
equality flags, tool names and the vendor's text of the pieces C edits leave the sandbox (results.json), each arm stamped with the sha256 of the
binary it ran. Outputs are cleared before every run, and a result not stamped with this binary's sha256
is an ERROR (the lab sketch once read a previous run's results and called a dead harness PASS).

  PASS  every edit applied (the mod's status file), only the targeted sections changed length (trace),
        and the messages, the untargeted tools, the offered tool set and every system block outside the
        composed sections are unchanged.
  OMIT  as PASS, except that some optional edits were skipped (named).
  HOLD  a required edit did not apply, or anything above changed that no edit names.

VENDOR TEXT UNDER OUR EDITS. An edit can go on applying while the vendor rewrites the text around it, so a
PASS alone hides that. Arm `empty` carries the vendor's own text; for each piece C edits (section or tool
description) `compare` sets it against the text on record in C + ".reviewed.json" ({piece: {version, text}}).
A difference adds `CHANGED` / `GONE` lines after the verdict, with a sentence diff and the path of a file
holding both full texts. It NEVER changes the verdict or the exit code, and it repeats on every compare until
`accept` records that build's text as reviewed (/ccup does, after the operator has judged it). A piece with
no text on record gets this build's, said in a `RECORDED` line, so run compare right after pinning a new edit.

Verdicts PASS, OMIT and HOLD are cached under ${XDG_CACHE_HOME:-~/.cache}/dhx/cc-tweaks-qualify/, keyed by
sha256(binary) + sha256(C) + the digest of the deployed mod folder, plus a digest of the managed policy
files (a drop-in removed re-judges) and this script's sha256 (a judging fix re-judges). ERROR is never
cached. The deployed mod folder is read from the managed settings the sandbox loads (marketplace
`dhx-mods`, directory source) plus `/dhx-tweaks`.

Seams: DHX_TWEAKS_QUALIFY_ETC (a directory bound read-only over /etc/claude-code inside the sandbox, so a
scratch copy of the policy can enable a test marketplace before the deploy; the real /etc is never
written), DHX_TWEAKS_QUALIFY_CACHE (cache dir), DHX_TWEAKS_QUALIFY_TIMEOUT (seconds a launch, default 60).
Probes: tests/probes/probe-cc-tweaks-qualify.sh (judging on synthetic results),
tests/probes/probe-cc-tweaks-qualify-live.sh (a real build; opt-in).
"""
import difflib
import hashlib
import http.server
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

SELF = os.path.realpath(__file__)
MARKETPLACE = 'dhx-mods'
MOD = 'dhx-tweaks'
HOLD_ADVICE = ('launcher stays on the last qualified version; to go ahead without it, '
               'mark the edit "required": false and re-pin')


# ── shared ────────────────────────────────────────────────────────────────────

def say(lines):
    for line in lines:
        print('tweaks: ' + line, flush=True)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def config_path():
    return os.environ.get('DHX_TWEAKS_CONFIG') or os.path.join(os.path.expanduser('~'), '.claude', 'dhx-tweaks.json')


def cache_dir():
    d = os.environ.get('DHX_TWEAKS_QUALIFY_CACHE')
    if d:
        return d
    base = os.environ.get('XDG_CACHE_HOME') or os.path.join(os.path.expanduser('~'), '.cache')
    return os.path.join(base, 'dhx', 'cc-tweaks-qualify')


def atomic_write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix='.tmp-')
    with os.fdopen(fd, 'w') as f:
        f.write(data)
    os.replace(tmp, path)


def dir_digest(root):
    """The folder digest scripts/lib/mods-scan.js --digest computes (the lock's digest): sha256 over the
    sorted lines "<sha256 of file>  <relpath>" (a symlink hashes "symlink:<target>"), skipping
    .claude-plugin/types. None when the folder is absent."""
    if not os.path.isdir(root):
        return None
    lines = []

    def walk(rel):
        for name in sorted(os.listdir(os.path.join(root, rel) if rel else root)):
            r = f'{rel}/{name}' if rel else name
            if r == '.claude-plugin/types':
                continue
            ab = os.path.join(root, r)
            if os.path.islink(ab):
                lines.append(hashlib.sha256(('symlink:' + os.readlink(ab)).encode()).hexdigest() + '  ' + r)
            elif os.path.isdir(ab):
                walk(r)
            else:
                lines.append(sha256_file(ab) + '  ' + r)
    walk('')
    lines.sort(key=lambda x: x[66:])
    return 'sha256:' + hashlib.sha256(('\n'.join(lines) + '\n').encode()).hexdigest()


def deployed_mod_dir(etc):
    """The dhx-tweaks folder the managed settings under <etc> serve: the `dhx-mods` marketplace's
    directory source (later files win, managed-settings.json first, then the drop-ins in name order)."""
    files = [os.path.join(etc, 'managed-settings.json')]
    d = os.path.join(etc, 'managed-settings.d')
    if os.path.isdir(d):
        files += [os.path.join(d, f) for f in sorted(os.listdir(d)) if f.endswith('.json')]
    path = None
    for f in files:
        try:
            doc = json.load(open(f))
        except (OSError, ValueError):
            continue
        src = (((doc.get('extraKnownMarketplaces') or {}).get(MARKETPLACE) or {}).get('source') or {})
        if src.get('source') == 'directory' and src.get('path'):
            path = src['path']
    return os.path.join(path, MOD) if path else None


# ── judge (pure: synthetic results in, verdict out; tests/probes/probe-cc-tweaks-qualify.sh) ─────────

def edits_of(conf):
    edits = {f'section:{k}': v for k, v in (conf.get('sections') or {}).items()}
    edits.update({f'tool:{k}': v for k, v in (conf.get('tools') or {}).items()})
    return edits


def composed_lengths(trace):
    """Lengths the composed system-prompt text can take in the request: the shared side, the session
    side (each joined by a blank line), and both joined. From the mod's trace."""
    secs = (trace or {}).get('sections') or []
    out = set()
    sides = []
    for scope in ('shared', 'session'):
        ls = [s['length'] for s in secs if s.get('scope') == scope]
        if ls:
            n = sum(ls) + 2 * (len(ls) - 1)
            out.add(n)
            sides.append(n)
    if len(sides) == 2:
        out.add(sides[0] + sides[1] + 2)
    return out


def vendor_texts(conf, system, tools, trace, work=''):
    """{piece: text} for each piece C edits, from arm `empty`'s request. A section is cut out of the composed
    block by the trace's lengths; a block whose joins are not blank lines is not cut. Pieces not found are left out."""
    secs, cut = (trace or {}).get('sections') or [], {}
    by = {sc: [s for s in secs if s.get('scope') == sc] for sc in ('shared', 'session')}
    for group in (by['shared'] + by['session'], by['shared'], by['session']):
        total = sum(s['length'] for s in group) + 2 * (len(group) - 1)
        for block in system if group else []:
            if len(block) != total:
                continue
            pos, got = 0, {}
            for i, s in enumerate(group):
                if i and block[pos - 2:pos] != '\n\n':
                    break
                got[s['id']] = block[pos:pos + s['length']]
                pos += s['length'] + 2
            else:
                cut = {**got, **cut}
    out = {}
    for target in edits_of(conf):
        kind, name = target.split(':', 1)
        if kind == 'section':
            text = cut.get(name)
        else:
            try:
                text = json.loads(tools[name]).get('description')
            except (KeyError, ValueError):
                text = None
        if isinstance(text, str):
            out[target] = text.replace(work, '<work>') if work else text
    return out


def text_lines(reviewed, texts, skipped):
    """(lines, changed, new) comparing the vendor's text with the text on record. `skipped`: the targets whose
    edit did not apply. changed = {piece: {from, old, new}}; new = pieces with nothing on record yet."""
    lines, changed, new = [], {}, []
    for target in sorted(set(texts) | set(reviewed)):
        rec, now = reviewed.get(target), texts.get(target)
        if rec is None:
            new.append(target)
            continue
        state = 'our edit no longer applies' if target in skipped else 'our edit still applies'
        if now is None:
            changed[target] = {'from': rec['version'], 'old': rec['text'], 'new': None}
            lines.append(f"GONE {target}: not in this check's prompt (it was in {rec['version']}); {state}")
        elif now != rec['text']:
            changed[target] = {'from': rec['version'], 'old': rec['text'], 'new': now}
            lines.append(f"CHANGED {target}: the vendor's text differs from {rec['version']}; {state}")
            parts = [[x for x in re.split(r'(?<=[.:;?!])\s+|\n', t) if x.strip()] for t in (rec['text'], now)]
            diff = [d for d in difflib.unified_diff(*parts, lineterm='', n=0) if d[:1] in '+-' and d[:3] not in ('+++', '---')]
            lines += [f'  {d[0]} {d[1:][:300]}' for d in diff[:24]] or ['  (only spacing changed)']
            if len(diff) > 24:
                lines.append(f'  ... {len(diff) - 24} more changed sentences')
    return lines, changed, new


def judge(conf, res, bin_sha):
    """(verdict, exit code, lines) from the inner results. Never raises on malformed results."""
    def error(why):
        return 'ERROR', 4, [why, 'launcher not moved']
    if not isinstance(res, dict) or not isinstance(res.get('arms'), dict):
        return error('the qualification harness produced no result')
    arms = res['arms']
    if set(arms) != {'empty', 'custom'} or res.get('binary_sha') != bin_sha \
            or any(not isinstance(a, dict) or a.get('binary_sha') != bin_sha for a in arms.values()):
        return error('qualification results are not bound to this binary (sha256 mismatch or missing)')
    e, c = arms['empty'], arms['custom']
    for name, a in (('empty', e), ('custom', c)):
        if not a.get('main_posts'):
            why = f" ({a['error']})" if a.get('error') else ''
            return error(f'no model request reached the receiver in arm {name}{why}')
        if not a.get('admitted'):
            return error(f'the managed mod {MOD} was not admitted in arm {name} '
                         f'(no "plugin.register: {MOD} ... admitted" in its debug log; is it deployed?)')
        if not isinstance(a.get('trace'), dict) or not a['trace'].get('sections'):
            return error(f'the mod wrote no trace in arm {name}')
    cmp_ = res.get('compare')
    if not isinstance(cmp_, dict):
        return error('the qualification harness produced no comparison')

    edits = edits_of(conf)
    hold, omitted = [], []
    status = c.get('mod_status') or {}
    for target, edit in edits.items():
        st = status.get(target)
        kind, name = target.split(':', 1)
        missing = name in (status.get('missing-sections' if kind == 'section' else 'missing-tools') or [])
        ok = (isinstance(st, dict) and not missing and (st.get('applied') == 'text' or
              (bool(st.get('steps')) and all(x.get('applied') for x in st['steps']))))
        if ok:
            continue
        if missing:
            why = 'not offered by this build'
        elif isinstance(st, dict) and st.get('reason'):
            why = st['reason']
        else:
            why = '; '.join(f"{x.get('reason', '?')} ({x.get('find', '')!r})" for x in ((st or {}).get('steps') or [])
                            if not x.get('applied')) or 'never reached'
        (omitted if isinstance(edit, dict) and edit.get('required') is False else hold).append(f'{target}: {why}')

    # Collateral: lengths of untargeted sections, the composed set itself, messages, tools, other system blocks.
    se = {s['id']: s['length'] for s in e['trace']['sections']}
    sc = {s['id']: s['length'] for s in c['trace']['sections']}
    targeted = set((conf.get('sections') or {}))
    for sid in sorted(set(se) | set(sc)):
        if sid in targeted:
            continue
        if sid not in sc:
            hold.append(f'untargeted section {sid} disappeared')
        elif sid not in se:
            hold.append(f'untargeted section {sid} appeared')
        elif se[sid] != sc[sid]:
            hold.append(f'untargeted section {sid} changed length ({se[sid]} -> {sc[sid]})')
    if not cmp_.get('messages_equal'):
        hold.append('conversation messages changed')
    if not cmp_.get('tools_same_set'):
        hold.append('the offered tool set changed')
    for t in cmp_.get('tool_diff') or []:
        if t not in (conf.get('tools') or {}):
            hold.append(f'untargeted tool {t} changed')
    le, lc, eq = cmp_.get('system_lengths_empty') or [], cmp_.get('system_lengths_custom') or [], cmp_.get('system_equal') or []
    if len(le) != len(lc) or len(eq) != len(le):
        hold.append(f'the number of system blocks changed ({len(le)} -> {len(lc)})')
    else:
        ce, cc = composed_lengths(e['trace']), composed_lengths(c['trace'])
        found = False
        for i, (a, b) in enumerate(zip(le, lc)):
            if a in ce and b in cc:
                found = True
                continue
            if not eq[i]:
                hold.append(f'system block {i} changed, and it is not the composed sections')
        if not found:
            return error('cannot locate the composed system-prompt sections in the request (trace lengths '
                         'match no system block)')

    if hold:
        return 'HOLD', 5, ['HOLD: the pinned customizations do not qualify on this build:'] + \
            ['  ' + h for h in hold] + [HOLD_ADVICE]
    if omitted:
        return 'OMIT', 0, ['OMIT: optional customizations skipped on this build (vendor text used):'] + \
            ['  ' + x for x in omitted]
    return 'PASS', 0, [f'PASS: {len(edits)} customization(s) applied; no other part of the request changed']


# ── inner: runs inside bwrap ──────────────────────────────────────────────────

def text_of(content):
    if isinstance(content, str):
        return content
    out = []
    for c in content or []:
        if isinstance(c, dict):
            if 'text' in c:
                out.append(str(c['text']))
            elif 'content' in c:
                out.append(text_of(c['content']))
    return '\n'.join(out)


def summarize(req):
    blocks = req.get('system') or []
    if isinstance(blocks, str):
        blocks = [{'text': blocks}]
    return {'system': [b.get('text', '') if isinstance(b, dict) else str(b) for b in blocks],
            'tools': {t.get('name'): json.dumps(t, sort_keys=True) for t in req.get('tools') or []},
            'messages': json.dumps([text_of(m.get('content')) for m in req.get('messages') or []])}


def receiver(state, lock):
    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def _reply(self, code, body):
            b = json.dumps(body).encode()
            self.send_response(code)
            self.send_header('content-type', 'application/json')
            self.send_header('content-length', str(len(b)))
            self.end_headers()
            self.wfile.write(b)

        def do_GET(self):
            self._reply(404, {'type': 'error', 'error': {'type': 'not_found_error', 'message': 'qualify'}})

        def do_POST(self):
            raw = self.rfile.read(int(self.headers.get('content-length') or 0))
            if self.path.startswith('/v1/messages') and 'count_tokens' not in self.path:
                try:
                    req = json.loads(raw)
                except ValueError:
                    req = None
                with lock:
                    state['reqs'].append(req)
            self._reply(400, {'type': 'error', 'error': {'type': 'invalid_request_error',
                                                         'message': 'qualify receiver: no generation'}})
    srv = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


ADMIT_RE = re.compile(r'plugin\.register: ' + re.escape(MOD) + r'\b.*\badmitted\b')


def launch(exe, work, arm, port, timeout, conf_src):
    # Both arms run from the SAME scratch paths (home, config dir, tmp, cwd), rebuilt empty for each: the
    # prompt embeds some of them, so a per-arm path would read as a change. Outputs go to a per-arm dir.
    d = os.path.join(work, 'run')
    o = os.path.join(work, 'out-' + arm)
    for x in (d, o):
        shutil.rmtree(x, ignore_errors=True)
    for sub in ('home', 'config', 'tmp', 'project'):
        os.makedirs(os.path.join(d, sub))
    os.makedirs(o)
    trace = os.path.join(o, 'trace.json')
    status = os.path.join(o, 'status.json')
    debug = os.path.join(o, 'debug.log')
    if arm == 'custom':
        conf = json.load(open(conf_src))
        conf['status'] = status
        conf_path = os.path.join(o, 'dhx-tweaks.json')
        with open(conf_path, 'w') as f:
            json.dump(conf, f)
    else:
        conf_path = os.path.join(o, 'no-such-dir', 'dhx-tweaks.json')
    env = {'HOME': os.path.join(d, 'home'), 'CLAUDE_CONFIG_DIR': os.path.join(d, 'config'),
           'TMPDIR': os.path.join(d, 'tmp'), 'PATH': os.environ.get('PATH', '/usr/bin:/bin'), 'TERM': 'dumb',
           'LANG': 'C.UTF-8', 'ANTHROPIC_BASE_URL': f'http://127.0.0.1:{port}',
           'ANTHROPIC_API_KEY': 'qualify-placeholder-not-a-credential', 'DISABLE_AUTOUPDATER': '1',
           'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '1', 'DHX_TWEAKS_CONFIG': conf_path,
           'DHX_TWEAKS_TRACE': trace}
    argv = [exe, '-p', 'Reply with OK.', '--model', 'opus', '--permission-mode', 'bypassPermissions',
            '--strict-mcp-config', '--no-session-persistence', '--debug-file', debug]
    rec = {'error': None}
    try:
        p = subprocess.Popen(argv, cwd=os.path.join(d, 'project'), env=env, stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, start_new_session=True)
    except OSError as err:
        rec['error'] = f'cannot run the binary: {err.strerror}'
        return rec, None, None
    try:
        _, err = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        rec['error'] = f'launch timed out after {timeout:.0f}s'
        err = b''
    finally:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        p.wait()
    rec['rc'] = p.returncode
    rec['stderr_tail'] = (err or b'').decode(errors='replace')[-300:]
    adm = []
    try:
        for line in open(debug, errors='replace'):
            if MOD in line and ('plugin.register' in line or 'left out' in line or 'not loaded' in line):
                adm.append(line.strip()[-300:])
    except OSError:
        pass
    rec['admission'] = adm[:6]
    rec['admitted'] = any(ADMIT_RE.search(x) for x in adm)
    for key, f in (('trace', trace), ('mod_status', status)):
        try:
            v = json.load(open(f))
            rec[key] = v.get('compose') if key == 'trace' else v
        except (OSError, ValueError):
            rec[key] = None
    return rec, trace, status


def cmd_inner(argv):
    exe, work, conf_src, timeout = argv[0], argv[1], argv[2], float(argv[3])
    out = os.path.join(work, 'results.json')
    if os.path.exists(out):
        os.remove(out)
    try:
        bin_sha = sha256_file(exe)
    except OSError:
        bin_sha = None
    state, lock = {'reqs': []}, threading.Lock()
    srv = receiver(state, lock)
    arms, firsts = {}, {}
    for arm in ('empty', 'custom'):
        with lock:
            state['reqs'] = []
        rec, _, _ = launch(exe, work, arm, srv.server_address[1], timeout, conf_src)
        time.sleep(0.2)
        with lock:
            reqs = list(state['reqs'])
        main = [r for r in reqs if isinstance(r, dict) and r.get('tools') and r.get('system')]
        rec.update({'binary_sha': bin_sha, 'posts': len(reqs), 'main_posts': len(main)})
        if main:
            firsts[arm] = summarize(main[0])
        arms[arm] = rec
    srv.shutdown()
    res = {'binary_sha': bin_sha, 'arms': arms}
    if len(firsts) == 2:
        e, c = firsts['empty'], firsts['custom']
        res['compare'] = {
            'system_lengths_empty': [len(s) for s in e['system']],
            'system_lengths_custom': [len(s) for s in c['system']],
            'system_equal': [i < len(e['system']) and s == e['system'][i] for i, s in enumerate(c['system'])],
            'tools_same_set': sorted(e['tools']) == sorted(c['tools']),
            'tool_diff': sorted(k for k in c['tools'] if k in e['tools'] and e['tools'][k] != c['tools'][k]),
            'messages_equal': e['messages'] == c['messages'],
        }
        try:
            res['vendor_texts'] = vendor_texts(json.load(open(conf_src)), e['system'], e['tools'],
                                               arms['empty'].get('trace'), work)
        except (OSError, ValueError, KeyError, TypeError):
            pass  # reported by compare as "could not read"; it never decides the verdict
    with open(out, 'w') as f:
        json.dump(res, f, indent=1)
    return 0


# ── outer ─────────────────────────────────────────────────────────────────────

def run_sandbox(exe, conf_path, etc_override, timeout, mod_dir=None):
    """Run both arms in one bwrap sandbox; return the parsed results or None, and a diagnostic."""
    root = os.path.join(cache_dir(), 'work')
    os.makedirs(root, exist_ok=True)
    work = tempfile.mkdtemp(prefix='run-', dir=root)
    try:
        shutil.copyfile(conf_path, os.path.join(work, 'pinned.json'))
        path_env = os.environ.get('PATH', '/usr/bin:/bin')
        cmd = ['bwrap', '--ro-bind', '/', '/', '--dev', '/dev', '--proc', '/proc', '--tmpfs', '/tmp',
               '--tmpfs', '/run']
        if etc_override:
            cmd += ['--ro-bind', etc_override, '/etc/claude-code']
        # The marketplace folder, re-bound read-only at its own path: one under /tmp or /run (a scratch
        # copy a test policy names) is otherwise hidden by the private tmpfs above.
        mkt = os.path.dirname(mod_dir) if mod_dir else None
        if mkt and os.path.isdir(mkt):
            cmd += ['--ro-bind', mkt, mkt]
        exe = os.path.realpath(exe)  # the same for a staged binary under /tmp
        cmd += ['--ro-bind', exe, exe]
        cmd += ['--bind', work, work, '--unshare-net', '--unshare-pid', '--unshare-ipc', '--die-with-parent',
                '--new-session', '--', '/usr/bin/env', '-i', f'PATH={path_env}', 'LANG=C.UTF-8',
                sys.executable, '-I', SELF, 'inner', exe, work, os.path.join(work, 'pinned.json'), str(timeout)]
        p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                             start_new_session=True)
        try:
            _, err = p.communicate(timeout=2 * timeout + 60)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL)
            p.wait()
            return None, 'the sandbox outlived its deadline'
        finally:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        try:
            return json.load(open(os.path.join(work, 'results.json'))), None
        except (OSError, ValueError):
            return None, f'sandbox rc {p.returncode}: {(err or b"").decode(errors="replace").strip()[-200:]}'
    finally:
        shutil.rmtree(work, ignore_errors=True)


def policy_digest(etc):
    """Digest of the managed policy files under <etc> (managed-settings.json and the drop-ins): a drop-in
    added or removed (the mod enabled or not) changes it."""
    files = ['managed-settings.json']
    d = os.path.join(etc, 'managed-settings.d')
    if os.path.isdir(d):
        files += ['managed-settings.d/' + f for f in sorted(os.listdir(d)) if f.endswith('.json')]
    h = hashlib.sha256()
    for f in files:
        try:
            h.update(f'{f}\0{sha256_file(os.path.join(etc, f))}\n'.encode())
        except OSError:
            h.update(f'{f}\0unreadable\n'.encode())
    return h.hexdigest()


def cache_key(bin_sha, conf_sha, mod_digest, policy):
    """Binary, pinned config, deployed mod folder, plus the managed policy and this script (a policy that
    stops enabling the mod, or a judging fix, re-judges)."""
    return hashlib.sha256('|'.join([bin_sha, conf_sha, mod_digest or 'absent', policy,
                                    sha256_file(SELF)]).encode()).hexdigest()[:24]


def read_reviewed(path):
    try:
        d = json.load(open(path))
        return {k: v for k, v in d.items() if isinstance(v, dict) and isinstance(v.get('text'), str) and v.get('version')}
    except (OSError, ValueError, AttributeError):
        return {}


def report_texts(conf, conf_path, ver, texts, lines):
    """Say what changed in the vendor's text under our edits. Never raises, never decides anything."""
    if not isinstance(texts, dict):
        say(["NOTE: could not read the vendor's text under our edits on this build, so changes to it are unknown"])
        return
    path, targets = conf_path + '.reviewed.json', set(edits_of(conf))
    reviewed = {k: v for k, v in read_reviewed(path).items() if k in targets}
    skipped = {t for t in targets if any(x.startswith(f'  {t}: ') for x in lines)}
    out, changed, new = text_lines(reviewed, texts, skipped)
    try:
        if new:
            atomic_write(path, json.dumps({**reviewed, **{t: {'version': ver, 'text': texts[t]} for t in new}},
                                          indent=1, ensure_ascii=False) + '\n')
            out.append(f"RECORDED {ver}'s vendor text as the reviewed text for: {', '.join(new)}")
        if changed:
            full = os.path.join(cache_dir(), 'changed', re.sub(r'[^0-9A-Za-z.-]', '_', ver) + '.json')
            atomic_write(full, json.dumps(changed, indent=1, ensure_ascii=False) + '\n')
            out.append(f'full texts, old and new: {full}')
            out.append('once reviewed: cc-tweaks-qualify.py accept <binary> --version ' + ver)
    except OSError as e:
        out.append(f"NOTE: could not write the reviewed-text record: {e.strerror}")
    if out:
        say(out)


def cmd_accept(argv):
    if len(argv) != 3 or argv[0].startswith('-') or argv[1] != '--version':
        print('usage: cc-tweaks-qualify.py accept <binary> --version <ver>', file=sys.stderr)
        return 2
    got = {}
    code = cmd_compare(argv, got)
    if code or 'texts' not in got:
        say(['nothing accepted: there is no qualified build to take the text from'])
        return code or 4
    if not isinstance(got['texts'], dict):
        say(['nothing accepted: the vendor text could not be read'])
        return 4
    path = config_path() + '.reviewed.json'
    old, rec = read_reviewed(path), {}
    for t in edits_of(got['conf']):
        if t in got['texts']:
            rec[t] = {'version': argv[2], 'text': got['texts'][t]}
        elif t in old:
            rec[t] = old[t]  # not in this check's prompt: keep the last text we did see
    atomic_write(path, json.dumps(rec, indent=1, ensure_ascii=False) + '\n')
    say([f"accepted {argv[2]}'s vendor text as reviewed for: {', '.join(sorted(t for t in rec if rec[t]['version'] == argv[2])) or 'nothing'}"])
    return 0


def cmd_compare(argv, got=None):
    """`got` (accept's): filled with the config and vendor texts instead of reporting on them."""
    if not argv or argv[0].startswith('-') or len(argv) != 3 or argv[1] != '--version':
        print('usage: cc-tweaks-qualify.py compare <staged-binary> --version <ver>', file=sys.stderr)
        return 2
    exe, ver = argv[0], argv[2]
    conf_path = config_path()

    def done(code, lines, texts):
        say(lines)
        if got is not None:
            got.update(conf=conf, texts=texts)
        else:
            report_texts(conf, conf_path, ver, texts, lines)
        return code
    if not os.path.exists(conf_path):
        say(['none configured'])
        return 0
    pin_path = conf_path + '.sha256'
    try:
        conf_sha = sha256_file(conf_path)
    except OSError as e:
        say([f'ERROR for Claude Code {ver}: cannot read {conf_path}: {e.strerror}', 'launcher not moved'])
        return 4
    try:
        pin = open(pin_path).read().split()[0].strip().lower()
    except (OSError, IndexError):
        pin = None
    if pin is None:
        say([f'REFUSE for Claude Code {ver}: {conf_path} has no pin ({pin_path})',
             'review it, then run: cc-tweaks-qualify.py pin'])
        return 3
    if pin != conf_sha:
        say([f'REFUSE for Claude Code {ver}: {conf_path} no longer matches its pin ({pin_path})',
             're-pin it after review: cc-tweaks-qualify.py pin'])
        return 3
    try:
        conf = json.load(open(conf_path))
        if not isinstance(conf, dict):
            raise ValueError('not a JSON object')
    except ValueError as e:
        say([f'ERROR for Claude Code {ver}: {conf_path} is not a valid config ({e})', 'launcher not moved'])
        return 4
    try:
        bin_sha = sha256_file(exe)
    except OSError as e:
        say([f'ERROR for Claude Code {ver}: cannot read the staged binary {exe}: {e.strerror}', 'launcher not moved'])
        return 4
    if not os.access(exe, os.X_OK):
        say([f'ERROR for Claude Code {ver}: the staged binary {exe} is not executable', 'launcher not moved'])
        return 4
    etc_override = os.environ.get('DHX_TWEAKS_QUALIFY_ETC') or None
    mod_dir = deployed_mod_dir(etc_override or '/etc/claude-code')
    mod_digest = dir_digest(mod_dir) if mod_dir else None
    cached = os.path.join(cache_dir(), 'verdicts',
                          cache_key(bin_sha, conf_sha, mod_digest, policy_digest(etc_override or '/etc/claude-code')) + '.json')
    try:
        c = json.load(open(cached))
        hit = (int(c['code']), [c['lines'][0].replace(f"{c['verdict']} for", f"{c['verdict']} (cached) for", 1)] + c['lines'][1:],
               c.get('vendor_texts'))
    except (OSError, ValueError, KeyError, IndexError, TypeError):
        hit = None
    if hit:
        return done(*hit)
    if not shutil.which('bwrap'):
        say([f'ERROR for Claude Code {ver}: bwrap is not installed; cannot qualify the build', 'launcher not moved'])
        return 4
    t0 = time.time()
    try:
        timeout = float(os.environ.get('DHX_TWEAKS_QUALIFY_TIMEOUT') or 60)
    except ValueError:
        timeout = 60.0
    res, diag = run_sandbox(exe, conf_path, etc_override, timeout, mod_dir)
    verdict, code, lines = judge(conf, res, bin_sha)
    if verdict == 'ERROR':
        lines = [f'ERROR for Claude Code {ver}: ' + lines[0]] + lines[1:] + ([diag] if diag else [])
        if res and isinstance(res.get('arms'), dict):
            for arm, a in res['arms'].items():
                if isinstance(a, dict) and (a.get('error') or not a.get('admitted')):
                    lines.append(f"  arm {arm}: rc {a.get('rc')}, posts {a.get('posts')}, "
                                 f"admission {a.get('admission') or 'none'}")
        say(lines)
        return code
    lines[0] = lines[0].replace(f'{verdict}:', f'{verdict} for Claude Code {ver}:', 1)
    lines.append(f'checked in {time.time() - t0:.1f}s (binary {bin_sha[:12]}, config {conf_sha[:12]}, '
                 f'mod {(mod_digest or "absent")[7:19]})')
    try:
        atomic_write(cached, json.dumps({'verdict': verdict, 'code': code, 'lines': lines,
                                        'vendor_texts': res.get('vendor_texts')}))
    except OSError:
        pass
    return done(code, lines, res.get('vendor_texts'))


def cmd_pin(argv):
    if argv:
        print('usage: cc-tweaks-qualify.py pin', file=sys.stderr)
        return 2
    conf_path = config_path()
    try:
        conf = json.load(open(conf_path))
        if not isinstance(conf, dict):
            raise ValueError('not a JSON object')
    except OSError as e:
        say([f'ERROR: cannot read {conf_path}: {e.strerror}'])
        return 4
    except ValueError as e:
        say([f'ERROR: {conf_path} is not a valid config ({e}); not pinned'])
        return 4
    digest = sha256_file(conf_path)
    atomic_write(conf_path + '.sha256', digest + '\n')
    say([f'pinned {conf_path}: {digest}'])
    return 0


def main(argv):
    if len(argv) >= 1 and argv[0] == 'inner':
        return cmd_inner(argv[1:])
    if len(argv) >= 1 and argv[0] == 'compare':
        return cmd_compare(argv[1:])
    if len(argv) >= 1 and argv[0] == 'accept':
        return cmd_accept(argv[1:])
    if len(argv) >= 1 and argv[0] == 'pin':
        return cmd_pin(argv[1:])
    print('usage: cc-tweaks-qualify.py compare <staged-binary> --version <ver> | accept <binary> --version <ver> | pin', file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
