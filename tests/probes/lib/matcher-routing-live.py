#!/usr/bin/env python3
"""Live differential of Claude Code's hook-matcher routing against the production jq selector.

Used by tests/probes/probe-cc-matcher-routing-live.sh (the `run` verb, LIVE_RUNTIME) and by
tests/probes/probe-cc-matcher-routing-fingerprint.sh section V (the `expect` verb, hermetic).

  run    --exe <claude executable> --label <ver> --work <empty dir> --vectors <json>
         --routes-source <disjointness probe> --manifest <json>... [--timeout <s>]
  expect --vectors <json> --routes-source <disjointness probe>

THE SELECTOR IS READ, NEVER COPIED. Both verbs lift ROUTES_BASH_DEF and the BASH_MATCHER_FILTER tail
out of the file named by --routes-source (production: tests/probes/probe-updatedinput-producer-
disjointness.sh) and run that exact program with jq over a hooks manifest. A selector this file cannot
find is a PROBE ERROR (exit 2), never a vacuous pass.

`run`: the exact executable is launched once, in a scratch HOME / CLAUDE_CONFIG_DIR / TMPDIR / project
under --work, with ANTHROPIC_BASE_URL pointed at matcher-routing-live-api.py on a kernel-picked loopback
port and the dummy credential ANTHROPIC_API_KEY=local-fixture. Scratch settings (passed by --settings)
register one PreToolUse marker hook per matcher — every vector, plus every distinct PreToolUse matcher of
each --manifest — each writing its stdin to marks/<unique label>; a SessionStart marker and a PostToolUse
result marker (matcher omitted, so neither depends on the routing under test). The fake API serves one
inert Bash call (`printf %s <nonce>`). Then:
  UNMEASURED (exit 4, one `SKIP UNMEASURED …` line, no cells): CLI timeout, the fake API never hit, no
    startup marker, or no PostToolUse result for the served call carrying the nonce.
  measured: one cell per matcher — fired (a PreToolUse marker for THAT call: tool Bash, the served
    command, the result's tool_use_id) must equal what BASH_MATCHER_FILTER selects from the very settings
    file Claude Code ran, and, for a vector, the fixture's `fires`. A disagreement is a FAIL naming the
    matcher (exit 1). Negative controls (vectors with fires=false) are cells like any other.
Process hygiene: the fake API and the CLI each run in their own session and are killed by process group
(SIGKILL) in a finally, also after a clean exit.

`expect`: for every vector, the fixture's `fires` against the selector's verdict, no Claude Code run:
`AGREE <label>` / `DISAGREE <label> matcher=<json> fixture=<bool> selector=<bool>` lines; exit 0 when all
agree, 1 on any disagreement, 2 on a setup error.
"""
import argparse
import json
import os
import re
import secrets
import shlex
import signal
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
API = os.path.join(HERE, 'matcher-routing-live-api.py')
UNMEASURED_EXIT = 4
LABEL_RE = re.compile(r'^[a-z0-9][a-z0-9-]*$')


class SetupError(Exception):
    pass


def read_selector(path):
    """BASH_MATCHER_FILTER as the production probe composes it: ROUTES_BASH_DEF + its literal tail."""
    try:
        text = open(path, encoding='utf-8').read()
    except OSError as e:
        raise SetupError(f'cannot read the routes source {path}: {e}')
    d = re.search(r"^ROUTES_BASH_DEF='(.*?)'$", text, re.S | re.M)
    t = re.search(r"""^BASH_MATCHER_FILTER="\$ROUTES_BASH_DEF"'(.*?)'$""", text, re.S | re.M)
    if not d or not t or 'def routes_bash(' not in d.group(1):
        raise SetupError(f'ROUTES_BASH_DEF / BASH_MATCHER_FILTER not found in {path} — the production '
                         'selector moved; re-point this harness before reading any verdict')
    return d.group(1) + t.group(1)


def selected_commands(selector, settings_path):
    """The command strings the production selector routes Bash to, from a settings/manifest file."""
    try:
        r = subprocess.run(['jq', '-r', selector, settings_path], capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.SubprocessError) as e:
        raise SetupError(f'jq could not run: {e}')
    if r.returncode != 0:
        raise SetupError(f'jq exit {r.returncode} on the production selector: {r.stderr.strip()[:300]}')
    return set(r.stdout.splitlines())


def load_vectors(path):
    try:
        doc = json.load(open(path, encoding='utf-8'))
    except (OSError, ValueError) as e:
        raise SetupError(f'cannot read vectors {path}: {e}')
    vecs = doc.get('vectors')
    if not isinstance(vecs, list) or not vecs:
        raise SetupError(f'{path}: no vectors')
    seen = set()
    for v in vecs:
        lab = v.get('label')
        if not isinstance(lab, str) or not LABEL_RE.match(lab) or lab in seen:
            raise SetupError(f'{path}: bad or duplicate label {lab!r}')
        if not isinstance(v.get('fires'), bool):
            raise SetupError(f'{path}: vector {lab} has no boolean `fires`')
        if 'matcher' in v and not isinstance(v['matcher'], str):
            raise SetupError(f'{path}: vector {lab} matcher is not a string')
        seen.add(lab)
    return doc, vecs


def manifest_matchers(paths):
    """Distinct PreToolUse matchers (None = omitted) across the manifests, first appearance order."""
    out = []
    for p in paths:
        try:
            doc = json.load(open(p, encoding='utf-8'))
        except (OSError, ValueError) as e:
            raise SetupError(f'cannot read manifest {p}: {e}')
        for row in (doc.get('hooks') or {}).get('PreToolUse') or []:
            m = row.get('matcher') if isinstance(row, dict) else None
            if m not in out:
                out.append(m)
    return out


def slug(m):
    s = re.sub(r'[^a-z0-9]+', '-', (m if m is not None else 'omitted').lower()).strip('-')
    return (s or 'sym')[:28].rstrip('-')


def hook_row(matcher, command):
    row = {'hooks': [{'type': 'command', 'command': command, 'timeout': 30}]}
    if matcher is not None:
        row['matcher'] = matcher
    return row


def kill_group(p):
    if p is None:
        return
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    try:
        p.wait(timeout=10)
    except subprocess.TimeoutExpired:
        pass


def cmd_expect(a):
    selector = read_selector(a.routes_source)
    _, vecs = load_vectors(a.vectors)
    tmp = os.path.join(a.scratch, 'expect-manifest.json')
    rows = [hook_row(v.get('matcher'), 'V:' + v['label']) for v in vecs]
    with open(tmp, 'w') as f:
        json.dump({'hooks': {'PreToolUse': rows}}, f)
    sel = selected_commands(selector, tmp)
    bad = 0
    for v in vecs:
        s = ('V:' + v['label']) in sel
        if s == v['fires']:
            print(f'AGREE {v["label"]}')
        else:
            bad += 1
            m = json.dumps(v['matcher']) if 'matcher' in v else '(omitted)'
            print(f'DISAGREE {v["label"]} matcher={m} fixture={str(v["fires"]).lower()} selector={str(s).lower()}')
    return 1 if bad else 0


def cmd_run(a):
    selector = read_selector(a.routes_source)
    _, vecs = load_vectors(a.vectors)
    mans = manifest_matchers(a.manifest)
    work = os.path.abspath(a.work)
    if not os.path.isdir(work) or os.listdir(work):
        raise SetupError(f'--work {work} must be an existing empty directory')
    for d in ('home', 'config', 'tmp', 'project', 'marks', 'cell'):
        os.mkdir(os.path.join(work, d))
    marks = os.path.join(work, 'marks')
    cell = os.path.join(work, 'cell')
    project = os.path.join(work, 'project')

    # One entry per matcher: (label, matcher-or-None, fixture expectation or None, origin)
    entries = [('v-' + v['label'], v.get('matcher'), v['fires'], 'vector') for v in vecs]
    for i, m in enumerate(mans, 1):
        entries.append((f'm{i:02d}-{slug(m)}', m, None, 'manifest'))
    labels = [e[0] for e in entries]
    assert len(set(labels)) == len(labels), 'labels collide'
    cmd_of = {lab: 'cat > ' + shlex.quote(os.path.join(marks, lab)) for lab in labels}
    nonce = 'CC_MRL_' + secrets.token_hex(6)
    served = f'printf %s {nonce}'
    with open(os.path.join(cell, 'next_command'), 'w') as f:
        f.write(served + '\n')
    with open(os.path.join(work, 'config', '.claude.json'), 'w') as f:
        json.dump({'hasCompletedOnboarding': True, 'projects': {project: {
            'hasTrustDialogAccepted': True, 'hasCompletedProjectOnboarding': True}}}, f)
    settings = os.path.join(work, 'settings.json')
    with open(settings, 'w') as f:
        json.dump({'hooks': {
            'SessionStart': [hook_row(None, 'cat > ' + shlex.quote(os.path.join(marks, '_session')))],
            'PreToolUse': [hook_row(m, cmd_of[lab]) for lab, m, _, _ in entries],
            'PostToolUse': [hook_row(None, 'cat > ' + shlex.quote(os.path.join(marks, '_result')))],
        }}, f, indent=1)
    # The production selector over the very file Claude Code is about to run.
    sel = selected_commands(selector, settings)
    routes = {lab: cmd_of[lab] in sel for lab in labels}
    nfire = sum(1 for v in vecs if v['fires'])
    print(f'NOTE matchers served: {len(vecs)} vectors ({nfire} expected to fire, {len(vecs) - nfire} '
          f'negative controls) + {len(mans)} distinct manifest PreToolUse matchers = {len(entries)} marker hooks')

    server = cli = None
    started = time.monotonic()
    code = None
    try:
        with open(os.path.join(cell, 'api.err'), 'w') as err:
            server = subprocess.Popen([sys.executable, '-I', API, cell], stdin=subprocess.DEVNULL,
                                      stdout=subprocess.DEVNULL, stderr=err, start_new_session=True)
        port = None
        for _ in range(200):
            try:
                port = int(open(os.path.join(cell, 'port')).read())
                break
            except (OSError, ValueError):
                if server.poll() is not None:
                    break
                time.sleep(0.025)
        if not port:
            raise SetupError('the fake Messages API did not come up (no port file): '
                             + open(os.path.join(cell, 'api.err')).read()[:300])
        env = {'HOME': os.path.join(work, 'home'), 'PATH': '/usr/bin:/bin', 'TERM': 'dumb',
               'CLAUDE_CONFIG_DIR': os.path.join(work, 'config'), 'TMPDIR': os.path.join(work, 'tmp'),
               'ANTHROPIC_BASE_URL': f'http://127.0.0.1:{port}', 'ANTHROPIC_API_KEY': 'local-fixture',
               'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '1', 'DHX_MODS_OFF': '1'}
        args = [a.exe, '-p', '--model', 'claude-haiku-4-5', '--settings', settings,
                '--tools', 'Bash', '--allowedTools', 'Bash', '--max-turns', '2',
                '--output-format', 'stream-json', '--verbose', 'Run the fixture command.']
        started = time.monotonic()
        with open(os.path.join(work, 'cli.out'), 'w') as out, open(os.path.join(work, 'cli.err'), 'w') as err:
            cli = subprocess.Popen(args, cwd=project, env=env, stdin=subprocess.DEVNULL,
                                   stdout=out, stderr=err, start_new_session=True)
            try:
                code = cli.wait(timeout=a.timeout)
            except subprocess.TimeoutExpired:
                code = None
    finally:
        kill_group(cli)
        kill_group(server)
    secs = time.monotonic() - started

    def tail(name, n=300):
        try:
            return open(os.path.join(work, name), errors='replace').read()[-n:].replace('\n', ' | ')
        except OSError:
            return ''

    try:
        nreq = sum(1 for _ in open(os.path.join(cell, 'requests.jsonl')))
    except OSError:
        nreq = 0

    def read_mark(name):
        try:
            return json.load(open(os.path.join(marks, name)))
        except (OSError, ValueError):
            return None

    session, result = read_mark('_session'), read_mark('_result')
    why = None
    if code is None:
        why = f'the CLI did not exit within {a.timeout}s (killed)'
    elif nreq == 0:
        why = f'the fake Messages API was never hit (CLI exit {code}; stderr: {tail("cli.err")})'
    elif session is None:
        why = f'no SessionStart marker — the scratch settings\' hooks never ran (CLI exit {code})'
    elif not (isinstance(result, dict) and result.get('tool_name') == 'Bash'
              and (result.get('tool_input') or {}).get('command') == served
              and nonce in json.dumps(result.get('tool_response'))):
        why = (f'no PostToolUse result for the served Bash call carrying the nonce (CLI exit {code}, '
               f'{nreq} API request(s); stdout tail: {tail("cli.out")})')
    if why:
        print(f'SKIP UNMEASURED {a.label}: {why} — routing NOT measured (not a pass, not a fail)')
        return UNMEASURED_EXIT
    call_id = result.get('tool_use_id')
    print(f'OK   {a.label}: measured — startup marker, {nreq} fake-API request(s), PostToolUse result for '
          f'tool_use_id {call_id} carrying the nonce (CLI exit {code}, {secs:.1f}s)')

    bad = 0
    extra = sorted(set(os.listdir(marks)) - set(labels) - {'_session', '_result'})
    if extra:
        bad += 1
        print(f'FAIL {a.label}: marker files no hook was registered for: {extra}')
    for lab, m, fixture, origin in entries:
        mshow = json.dumps(m) if m is not None else '(omitted)'
        mk = read_mark(lab)
        exists = os.path.exists(os.path.join(marks, lab))
        if exists and not (isinstance(mk, dict) and mk.get('hook_event_name') == 'PreToolUse'
                           and mk.get('tool_name') == 'Bash'
                           and (mk.get('tool_input') or {}).get('command') == served
                           and mk.get('tool_use_id') == call_id):
            bad += 1
            print(f'FAIL [{lab}] matcher {mshow}: a marker exists but is not a PreToolUse payload for the served '
                  f'call ({json.dumps(mk)[:200]}) — PROBE ERROR, routing not judged')
            continue
        fired, sel_says = exists, routes[lab]
        word = lambda b: 'fires' if b else 'does not fire'
        if fired == sel_says and (fixture is None or fixture == fired):
            print(f'OK   [{lab}] matcher {mshow}: Claude Code {a.label} {word(fired)} on Bash = production '
                  f'selector' + (' = fixture' if fixture is not None else ''))
            continue
        bad += 1
        parts = [f'Claude Code {a.label} {"FIRED" if fired else "did NOT fire"}',
                 f'the production selector routes_bash says it {word(sel_says)}']
        if fixture is not None:
            parts.append(f'the vector fixture says it {word(fixture)}')
        culprit = ('Claude Code routing differs from BASH_MATCHER_FILTER — re-derive it in '
                   'probe-updatedinput-producer-disjointness.sh' if fired != sel_says else
                   'the vector fixture disagrees with the measurement and the selector — fix the fixture')
        print(f'FAIL [{lab}] matcher {mshow} ({origin}): MISMATCH — {"; ".join(parts)} — {culprit}')
    return 1 if bad else 0


def main(argv):
    ap = argparse.ArgumentParser(prog='matcher-routing-live.py')
    sub = ap.add_subparsers(dest='verb', required=True)
    r = sub.add_parser('run')
    r.add_argument('--exe', required=True)
    r.add_argument('--label', required=True)
    r.add_argument('--work', required=True)
    r.add_argument('--vectors', required=True)
    r.add_argument('--routes-source', required=True)
    r.add_argument('--manifest', action='append', default=[])
    r.add_argument('--timeout', type=float, default=60.0)
    e = sub.add_parser('expect')
    e.add_argument('--vectors', required=True)
    e.add_argument('--routes-source', required=True)
    e.add_argument('--scratch', required=True, help='an existing directory for the scratch manifest')
    a = ap.parse_args(argv)
    try:
        return cmd_run(a) if a.verb == 'run' else cmd_expect(a)
    except SetupError as err:
        print(f'FAIL PROBE ERROR: {err}')
        return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
