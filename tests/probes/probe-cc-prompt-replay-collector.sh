#!/usr/bin/env bash
# probe-cc-prompt-replay-collector.sh — scripts/cc-prompt-replay.py's collector (classify) and verdict
# (judge), on stream records captured from Claude Code 2.1.346 (tests/probes/fixtures/cc-prompt-replay/:
# `ask` = the derived-variable rm control, `ran` = `echo dhx-replay-ok`; captured 2026-12-12 by running one
# cell in the replay's own sandbox) and mutations of them.
#
# WHAT MUST NOT REGRESS (decisions.md 2026-12-12 ask-log row, F4 "Attributed, per-release" and F5 "Three
# hermetic boundaries"): an outcome is attributed by the served call's id, and a pass needs proof the
# command ran.
#   [1] the captured ask reads ask, with decision_reason_type safetyCheck, approvable false, no code key
#   [2] the captured run reads ran
#   [3] a confirmation request and result for ANOTHER call id: unmeasured (never ask, never ran)
#   [4] nothing served: unmeasured;  [5] a served command that differs from the cell: unmeasured
#   [6] an earlier deny (the replay's deny text with no request in the stream): unmeasured, never ran
#   [7] an error result without the marker and no request (a settings deny): denied
#   [8] the deadline passed before any result (stream cut, timed_out): unmeasured
#   [9] a clean result WITHOUT the marker: unmeasured (cannot prove it ran)
#   [10] malformed stream lines around the ask: still ask
#   [11] judge: an expectation met is clean; the wrong outcome is drift naming the cell
#   [12] judge: a release range closes — the old range judges the old build, the new range the new
#   [13] judge: no range covers the version: unmeasured, not drift and not clean
#   [14] judge: a failed control is drift AND unmeasured (check the hook channel before trusting clean)
#   [15] judge: a decision_reason_code appearing where the expectation pins none is drift
#
# Run: bash tests/probes/probe-cc-prompt-replay-collector.sh
#
# SAFE_FOR_LIVE: yes   (reads the committed fixtures and imports the script; launches no Claude Code,
#                       writes nothing)
# LIVE_RUNTIME: no
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="${PROBE_SCRIPT_OVERRIDE:-$HERE/../../scripts/cc-prompt-replay.py}"
FIX="$HERE/fixtures/cc-prompt-replay"
[[ -f "$SCRIPT" && -f "$FIX/ask/stream.jsonl" && -f "$FIX/ran/stream.jsonl" ]] \
  || { echo "PROBE ERROR: script or fixtures missing"; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "PROBE ERROR: python3 required"; exit 2; }

python3 -I -B - "$SCRIPT" "$FIX" <<'PY'
import copy, importlib.util, json, os, sys

script, fix = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location('rpl', script)
rpl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rpl)
P = F = 0


def chk(name, want, got):
    global P, F
    if want == got:
        print(f'OK   {name}'); P += 1
    else:
        print(f'FAIL {name} (want {want!r}, got {got!r})'); F += 1


def load(kind):
    d = os.path.join(fix, kind)
    lines = open(os.path.join(d, 'stream.jsonl')).read().split('\n')
    served = json.load(open(os.path.join(d, 'served.json')))
    return lines, served['served'], json.load(open(os.path.join(d, 'cell.json')))


ask_lines, ask_served, ask_cell = load('ask')
ran_lines, ran_served, ran_cell = load('ran')

r = rpl.classify(ask_lines, ask_served, ask_cell)
chk('[1] captured ask', ('ask', 'safetyCheck', False, False),
    (r['outcome'], r.get('decision_reason_type'), r.get('classifier_approvable'), r.get('has_code')))
chk('[2] captured run', 'ran', rpl.classify(ran_lines, ran_served, ran_cell)['outcome'])

other = [dict(s, id='toolu_other0000000000') for s in ask_served]
chk('[3a] ask for another call id', 'unmeasured', rpl.classify(ask_lines, other, ask_cell)['outcome'])
other = [dict(s, id='toolu_other0000000000') for s in ran_served]
chk('[3b] result for another call id', 'unmeasured', rpl.classify(ran_lines, other, ran_cell)['outcome'])
chk('[4] nothing served', 'unmeasured', rpl.classify(ran_lines, [], ran_cell)['outcome'])
chk('[5] served command differs', 'unmeasured',
    rpl.classify(ran_lines, [dict(ran_served[0], command='echo other')], ran_cell)['outcome'])


def rewrite_result(lines, sid, content, is_error):
    out = []
    for line in lines:
        try:
            ev = json.loads(line)
        except ValueError:
            out.append(line); continue
        if ev.get('type') == 'control_request':
            continue   # drop every confirmation request
        if ev.get('type') == 'user' and isinstance((ev.get('message') or {}).get('content'), list):
            for c in ev['message']['content']:
                if isinstance(c, dict) and c.get('type') == 'tool_result' and c.get('tool_use_id') == sid:
                    c['content'] = content; c['is_error'] = is_error
        out.append(json.dumps(ev))
    return out


sid = ran_served[0]['id']
chk('[6] earlier deny, no request in stream', 'unmeasured',
    rpl.classify(rewrite_result(ran_lines, sid, 'Error: ' + rpl.DENY_MARK, True), ran_served, ran_cell)['outcome'])
chk('[7] error result without marker, no request', 'denied',
    rpl.classify(rewrite_result(ran_lines, sid, 'Permission to use Bash has been denied.', True),
                 ran_served, ran_cell)['outcome'])
cut = [l for l in ran_lines if '"tool_result"' not in l and '"type": "result"' not in l]
chk('[8] deadline before any result', ('unmeasured', True),
    (lambda r: (r['outcome'], 'deadline' in r.get('why', '')))(rpl.classify(cut, ran_served, ran_cell, True)))
chk('[9] clean result without the marker', 'unmeasured',
    rpl.classify(rewrite_result(ran_lines, sid, 'something else', False), ran_served, ran_cell)['outcome'])
chk('[10] malformed lines around the ask', 'ask',
    rpl.classify(['{not json', ''] + ask_lines + ['garbage'], ask_served, ask_cell)['outcome'])

# judge
ask_exp = {'from': '2.1.336', 'to': None, 'outcome': 'ask', 'decision_reason_type': 'safetyCheck',
           'classifier_approvable': False, 'decision_reason_code': None}
cells = [dict(ask_cell, role='control-ask', expect=[ask_exp]),
         dict(ran_cell, role='control-pass', expect=[{'from': '2.1.336', 'to': None, 'outcome': 'ran'}]),
         {'id': 'shape', 'command': 'x', 'marker': 'm',
          'expect': [{'from': '2.1.336', 'to': '2.1.341', 'outcome': 'ran'},
                     {'from': '2.1.345', 'to': None, 'outcome': 'ask', 'decision_reason_type': 'safetyCheck',
                      'classifier_approvable': False, 'decision_reason_code': None}]}]
ask_obs = rpl.classify(ask_lines, ask_served, ask_cell)


def obs(ver, shape, ctl_pass='ran', ask=None):
    return {'build': {'ver': ver}, 'cells': {ask_cell['id']: ask or ask_obs, ran_cell['id']: {'outcome': ctl_pass},
                                              'shape': shape}}


d, u = rpl.judge(obs('2.1.346', copy.deepcopy(ask_obs)), cells)
chk('[11a] expectations met: clean', ([], []), (d, u))
d, u = rpl.judge(obs('2.1.346', {'outcome': 'ran'}), cells)
chk('[11b] wrong outcome: drift naming the cell', (['shape'], []), ([x[0] for x in d], u))
d, u = rpl.judge(obs('2.1.341', {'outcome': 'ran'}), cells)
chk('[12a] old range judges the old build', ([], []), (d, u))
d, u = rpl.judge(obs('2.1.341', copy.deepcopy(ask_obs)), cells)
chk('[12b] the new behaviour on an old build is drift', ['shape'], [x[0] for x in d])
d, u = rpl.judge(obs('2.1.343', {'outcome': 'ran'}), cells)
chk('[13] no range covers 2.1.343: unmeasured, no drift', ([], True), ([x[0] for x in d], any('2.1.343' in x for x in u)))
d, u = rpl.judge(obs('2.1.346', copy.deepcopy(ask_obs), ctl_pass='ask'), cells)
chk('[14] failed control: drift and unmeasured', (True, True),
    (ran_cell['id'] in [x[0] for x in d], any('control-pass' in x for x in u)))
coded = dict(ask_obs, decision_reason_code='wide_removal', has_code=True)
d, u = rpl.judge(obs('2.1.346', copy.deepcopy(ask_obs), ask=coded), cells)
chk('[15] a code where none is pinned: drift', [ask_cell['id']], [x[0] for x in d])

print(f'\n{P} passed, {F} failed')
sys.exit(1 if F else 0)
PY
