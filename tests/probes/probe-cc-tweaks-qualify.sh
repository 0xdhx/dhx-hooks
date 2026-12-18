#!/usr/bin/env bash
# probe-cc-tweaks-qualify.sh — scripts/cc-tweaks-qualify.py's verdicts, on synthetic sandbox results and
# scratch configs. Launches no Claude Code and no sandbox.
#
# WHAT MUST NOT REGRESS (docs/decisions.md 2026-12-17 dhx-tweaks row; the contract dotfiles bin/ccup calls):
#   [1] judge: every edit applied, nothing else moved: PASS, exit 0
#   [2] judge: only edits marked "required": false skipped: OMIT, exit 0, each named
#   [3] judge: a required edit whose anchor is missing: HOLD, exit 5, the edit, its reason, the launcher line
#   [4] judge: a section or tool the build does not offer: HOLD when required
#   [5] judge: collateral — an untargeted section's length, the messages, an untargeted tool, the tool set,
#       a system block outside the composed sections: each HOLD, each named
#   [6] judge: results stamped with another binary's sha256 (a previous run's leftovers): ERROR, exit 4
#   [7] judge: no request reached the receiver; the mod not admitted; no trace; no result: ERROR, exit 4
#   [8] inner clears a stale results.json before it runs: a run that cannot launch leaves an unbound result
#   [9] compare: no config: `tweaks: none configured`, exit 0, nothing launched
#   [10] compare: config with no pin, or a pin that does not match: REFUSE, exit 3; pin writes the sha256
#   [11] compare: no bwrap on PATH: ERROR, exit 4; unreadable binary: ERROR, exit 4
#   [12] compare: a cached verdict is printed with `(cached)` and its exit code, without a sandbox; a changed
#        deployed mod or managed policy (the 58 drop-in removed) misses the cache
#   [13] every output line of compare and pin begins `tweaks: `
#   [14] the folder digest equals scripts/lib/mods-scan.js --digest (the lock's digest) when node is present
#   [15] vendor text under our edits: a section is cut out of the composed block by the trace's lengths, a tool's
#        description is read whole, and a block whose joins do not line up is not cut
#   [16] a change AROUND an anchor that still applies is said (CHANGED, sentence diff), a piece that left is GONE,
#        unchanged text says nothing; the verdict and exit code do not move
#   [17] the notice repeats on every compare until `accept`, which records that build's text; a piece with no
#        text on record is recorded and said; a record for a piece no longer edited is dropped; unreadable
#        vendor text is said, never silent
#
# Run: bash tests/probes/probe-cc-tweaks-qualify.sh
#
# SAFE_FOR_LIVE: yes   (imports the script and runs it on scratch files under its own mktemp dir; the config,
#                       cache and policy paths all point there; launches no Claude Code)
# LIVE_RUNTIME: no
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
SCRIPT="${PROBE_SCRIPT_OVERRIDE:-$REPO/scripts/cc-tweaks-qualify.py}"
[[ -f "$SCRIPT" ]] || { echo "PROBE ERROR: $SCRIPT missing"; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "PROBE ERROR: python3 required"; exit 2; }
T=$(mktemp -d)
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
trap 'rm -rf "$T"' EXIT

python3 -I -B - "$SCRIPT" "$T" "$REPO" <<'PY'
import copy, hashlib, importlib.util, json, os, shutil, subprocess, sys

script, tmp, repo = sys.argv[1], sys.argv[2], sys.argv[3]
spec = importlib.util.spec_from_file_location('q', script)
q = importlib.util.module_from_spec(spec)
spec.loader.exec_module(q)
P = F = 0


def chk(name, ok, detail=''):
    global P, F
    if ok:
        print(f'OK   {name}'); P += 1
    else:
        print(f'FAIL {name} {detail}'); F += 1


SHA = 'a' * 64
SECS = [('lean_body', 'shared', 2025), ('memory', 'session', 2200), ('act_dont_rederive', 'session', 277),
        ('original_games', 'session', 265)]


def trace(secs):
    return {'model': 'm', 'traits': [], 'tools': ['Read', 'Bash'],
            'sections': [{'id': i, 'scope': s, 'length': n} for i, s, n in secs]}


def block_len(secs):
    sh = [n for _, s, n in secs if s == 'shared']
    se = [n for _, s, n in secs if s == 'session']
    return sum(sh) + 2 * (len(sh) - 1) + 2 + sum(se) + 2 * (len(se) - 1)


CONF = {'sections': {'act_dont_rederive': {'replace': [{'find': 'Alpha', 'with': 'B'}]},
                     'original_games': {'text': None}},
        'tools': {'Read': {'replace': [{'find': 'Reads a file', 'with': 'R'}]}}}
STATUS = {'section:act_dont_rederive': {'steps': [{'find': 'Alpha', 'applied': True}]},
          'section:original_games': {'applied': 'text', 'coreLength': 265},
          'tool:Read': {'steps': [{'find': 'Reads a file', 'applied': True}]}}


def good():
    cs = [(i, s, n - 4 if i == 'act_dont_rederive' else n) for i, s, n in SECS if i != 'original_games']
    arm = lambda tr, st: {'binary_sha': SHA, 'main_posts': 4, 'posts': 4, 'admitted': True, 'trace': tr,
                          'mod_status': st, 'error': None}
    return {'binary_sha': SHA,
            'arms': {'empty': arm(trace(SECS), None), 'custom': arm(trace(cs), copy.deepcopy(STATUS))},
            'compare': {'system_lengths_empty': [74, 62, block_len(SECS)],
                        'system_lengths_custom': [74, 62, block_len(cs)],
                        'system_equal': [True, True, False], 'tools_same_set': True, 'tool_diff': ['Read'],
                        'messages_equal': True}}


# [1] PASS
v, code, lines = q.judge(CONF, good(), SHA)
chk('[1] all edits applied, nothing else moved: PASS exit 0', (v, code) == ('PASS', 0), (v, code, lines))
chk('[1] PASS names the count', '3 customization(s) applied' in lines[0], lines)

# [2] OMIT
conf = copy.deepcopy(CONF); conf['sections']['act_dont_rederive']['required'] = False
r = good(); r['arms']['custom']['mod_status']['section:act_dont_rederive'] = {'steps': [{'find': 'Alpha', 'applied': False, 'reason': 'anchor-missing'}]}
r['arms']['custom']['trace']['sections'][2]['length'] = 277
r['compare']['system_lengths_custom'][2] += 4
v, code, lines = q.judge(conf, r, SHA)
chk('[2] only an optional edit skipped: OMIT exit 0', (v, code) == ('OMIT', 0), (v, code, lines))
chk('[2] OMIT names the edit and reason', any('section:act_dont_rederive' in x and 'anchor-missing' in x for x in lines), lines)

# [3] HOLD on the same result when the edit is required
v, code, lines = q.judge(CONF, r, SHA)
chk('[3] a required edit not applied: HOLD exit 5', (v, code) == ('HOLD', 5), (v, code, lines))
chk('[3] HOLD names the edit and its reason', any('section:act_dont_rederive' in x and 'anchor-missing' in x for x in lines), lines)
chk('[3] HOLD ends with the launcher line', lines[-1] == q.HOLD_ADVICE and 'mark the edit "required": false and re-pin' in lines[-1], lines)

# [4] not offered by this build
r = good(); r['arms']['custom']['mod_status'].pop('tool:Read'); r['arms']['custom']['mod_status']['missing-tools'] = ['Read']
r['compare']['tool_diff'] = []
v, code, lines = q.judge(CONF, r, SHA)
chk('[4] a required tool the build does not offer: HOLD', (v, code) == ('HOLD', 5) and any('tool:Read: not offered' in x for x in lines), lines)
conf = copy.deepcopy(CONF); conf['tools']['Read']['required'] = False
v, code, _ = q.judge(conf, r, SHA)
chk('[4] the same tool marked optional: OMIT', (v, code) == ('OMIT', 0))
r = good(); r['arms']['custom']['mod_status'].pop('section:original_games'); r['arms']['custom']['mod_status']['missing-sections'] = ['original_games']
v, code, lines = q.judge(CONF, r, SHA)
chk('[4] a required section the build does not compose: HOLD', (v, code) == ('HOLD', 5) and any('section:original_games: not offered' in x for x in lines), lines)

# [5] collateral
def hold_on(name, mutate, needle):
    r = good(); mutate(r)
    v, code, lines = q.judge(CONF, r, SHA)
    chk(f'[5] {name}: HOLD naming it', (v, code) == ('HOLD', 5) and any(needle in x for x in lines), (v, code, lines))

def untargeted_len(r):
    r['arms']['custom']['trace']['sections'][1]['length'] += 9
    r['compare']['system_lengths_custom'][2] += 9
hold_on('an untargeted section changed length', untargeted_len, 'untargeted section memory changed length')
hold_on('messages changed', lambda r: r['compare'].update(messages_equal=False), 'conversation messages changed')
hold_on('an untargeted tool changed', lambda r: r['compare'].update(tool_diff=['Read', 'Bash']), 'untargeted tool Bash changed')
hold_on('the tool set changed', lambda r: r['compare'].update(tools_same_set=False), 'the offered tool set changed')
hold_on('a system block outside the composed sections changed', lambda r: r['compare'].update(system_equal=[True, False, False]), 'system block 1 changed')
hold_on('the number of system blocks changed', lambda r: r['compare'].update(system_lengths_custom=[74, 62, 10, 5], system_equal=[True, True, False, False]), 'number of system blocks')
def appeared(r):
    r['arms']['custom']['trace']['sections'].append({'id': 'extra', 'scope': 'session', 'length': 5})
    r['compare']['system_lengths_custom'][2] += 7
hold_on('an untargeted section appeared', appeared, 'untargeted section extra appeared')

# [6] stale results: another binary's sha256
for where in ('top', 'empty', 'custom'):
    r = good()
    if where == 'top': r['binary_sha'] = 'b' * 64
    else: r['arms'][where]['binary_sha'] = 'b' * 64
    v, code, lines = q.judge(CONF, r, SHA)
    chk(f'[6] results stamped with another binary ({where}): ERROR exit 4', (v, code) == ('ERROR', 4) and 'not bound to this binary' in lines[0], lines)
r = good(); del r['arms']['custom']['binary_sha']
chk('[6] an arm with no sha256 stamp: ERROR', q.judge(CONF, r, SHA)[:2] == ('ERROR', 4))

# [7] no request, not admitted, no trace, no result
r = good(); r['arms']['custom']['main_posts'] = 0
v, code, lines = q.judge(CONF, r, SHA)
chk('[7] no request reached the receiver: ERROR', (v, code) == ('ERROR', 4) and 'no model request' in lines[0], lines)
r = good(); r['arms']['empty']['admitted'] = False
v, code, lines = q.judge(CONF, r, SHA)
chk('[7] mod not admitted: ERROR naming the debug-log line', (v, code) == ('ERROR', 4) and 'plugin.register: dhx-tweaks' in lines[0], lines)
r = good(); r['arms']['custom']['trace'] = None
chk('[7] no trace: ERROR', q.judge(CONF, r, SHA)[:2] == ('ERROR', 4))
for bad in (None, {}, {'arms': {}}, {'binary_sha': SHA, 'arms': {'empty': None, 'custom': None}}):
    chk(f'[7] malformed result {str(bad)[:30]}: ERROR', q.judge(CONF, bad, SHA)[:2] == ('ERROR', 4))
r = good(); r['compare']['system_lengths_empty'] = [74, 62, 1]; r['compare']['system_lengths_custom'] = [74, 62, 2]
chk('[7] composed sections not locatable: ERROR, never PASS', q.judge(CONF, r, SHA)[:2] == ('ERROR', 4))
# the admission line shape measured on 2.1.351
chk('[7] admission regex matches the measured debug line', bool(q.ADMIT_RE.search(
    '2026-12-17T19:32:45.285Z [DEBUG] plugin.register: dhx-tweaks (prepend, dhx-tweaks@dhx-mods), judged by cc-plugin-sec-default: admitted')))
chk('[7] admission regex refuses a left-out line', not q.ADMIT_RE.search(
    '[DEBUG] plugin.register: dhx-tweaks (user, x), judged by cc-plugin-sec-default: hooks module left out'))

# [8] inner clears a stale results.json
work = os.path.join(tmp, 'inner'); os.makedirs(work)
conf_file = os.path.join(tmp, 'inner-conf.json'); json.dump(CONF, open(conf_file, 'w'))
stale = good(); json.dump(stale, open(os.path.join(work, 'results.json'), 'w'))
devnull = open(os.devnull, 'w'); so = sys.stdout; sys.stdout = devnull
try:
    q.cmd_inner([os.path.join(tmp, 'no-such-binary'), work, conf_file, '5'])
finally:
    sys.stdout = so
res = json.load(open(os.path.join(work, 'results.json')))
chk('[8] a stale results.json is replaced by this run', res != stale and 'cannot run' in (res['arms']['empty'].get('error') or ''), res)
chk('[8] the replaced result judges ERROR, never the stale PASS', q.judge(CONF, res, SHA)[:2] == ('ERROR', 4))
json.dump(stale, open(os.path.join(work, 'results.json'), 'w'))
sys.stdout = devnull
try:
    q.cmd_inner([os.path.join(tmp, 'no-such-binary'), work, os.path.join(tmp, 'no-such-conf.json'), '5'])
    died = False
except OSError:
    died = True
finally:
    sys.stdout = so
chk('[8] an inner run that dies midway leaves no results.json (the stale one is gone)', died and not os.path.exists(os.path.join(work, 'results.json')))

# compare / pin through the CLI
bindir = os.path.join(tmp, 'bin'); os.makedirs(bindir)
fake = os.path.join(tmp, 'fake-claude'); open(fake, 'w').write('#!/bin/sh\nexit 0\n'); os.chmod(fake, 0o755)
etc = os.path.join(tmp, 'etc'); os.makedirs(os.path.join(etc, 'managed-settings.d'))
mp = os.path.join(tmp, 'mp'); os.makedirs(os.path.join(mp, 'dhx-tweaks', 'hooks'))
open(os.path.join(mp, 'dhx-tweaks', 'hooks', 'register.ts'), 'w').write('export {}\n')
json.dump({'extraKnownMarketplaces': {'dhx-mods': {'source': {'source': 'directory', 'path': mp}}}},
          open(os.path.join(etc, 'managed-settings.d', '50-dhx-mods.json'), 'w'))
cfg = os.path.join(tmp, 'home', '.claude', 'dhx-tweaks.json')
cache = os.path.join(tmp, 'cache')


def run(*args, conf=None, path=None):
    env = {'HOME': os.path.join(tmp, 'home'), 'PATH': path or bindir, 'DHX_TWEAKS_QUALIFY_CACHE': cache,
           'DHX_TWEAKS_QUALIFY_ETC': etc}
    if conf:
        env['DHX_TWEAKS_CONFIG'] = conf
    p = subprocess.run([sys.executable, '-I', script, *args], env=env, capture_output=True, text=True, timeout=60)
    return p.returncode, p.stdout.splitlines()


def prefixed(lines):
    return bool(lines) and all(x.startswith('tweaks: ') for x in lines)


rc, out = run('compare', fake, '--version', '9.9.9')
chk('[9] no config: none configured, exit 0', rc == 0 and out == ['tweaks: none configured'], (rc, out))
chk('[9] no config: nothing launched (no cache work dir made)', not os.path.exists(os.path.join(cache, 'work')))
os.makedirs(os.path.dirname(cfg)); json.dump(CONF, open(cfg, 'w'))
rc, out = run('compare', fake, '--version', '9.9.9')
chk('[10] config with no pin: REFUSE exit 3', rc == 3 and 'REFUSE' in out[0] and 'no pin' in out[0], (rc, out))
chk('[13] REFUSE lines prefixed', prefixed(out), out)
rc, out = run('pin')
want = hashlib.sha256(open(cfg, 'rb').read()).hexdigest()
chk('[10] pin writes the hex sha256 of C to C.sha256 and prints it', rc == 0 and open(cfg + '.sha256').read().strip() == want and want in out[0], (rc, out))
chk('[13] pin lines prefixed', prefixed(out), out)
open(cfg, 'a').write('\n')
rc, out = run('compare', fake, '--version', '9.9.9')
chk('[10] config edited after pinning: REFUSE exit 3', rc == 3 and 'no longer matches its pin' in out[0], (rc, out))
run('pin')
rc, out = run('compare', fake, '--version', '9.9.9')
chk('[11] no bwrap on PATH: ERROR exit 4', rc == 4 and 'bwrap is not installed' in out[0], (rc, out))
chk('[13] ERROR lines prefixed', prefixed(out), out)
rc, out = run('compare', os.path.join(tmp, 'missing-binary'), '--version', '9.9.9')
chk('[11] unreadable binary: ERROR exit 4', rc == 4 and 'cannot read the staged binary' in out[0], (rc, out))
alt = os.path.join(tmp, 'alt.json'); json.dump({}, open(alt, 'w'))
rc, out = run('compare', fake, '--version', '9.9.9', conf=alt)
chk('[10] DHX_TWEAKS_CONFIG names C (its own missing pin refused)', rc == 3 and alt in out[0], (rc, out))

# [12] cached verdict, no sandbox (bwrap absent from PATH proves none was started)
key = q.cache_key(q.sha256_file(fake), q.sha256_file(cfg), q.dir_digest(os.path.join(mp, 'dhx-tweaks')), q.policy_digest(etc))
q.atomic_write(os.path.join(cache, 'verdicts', key + '.json'), json.dumps(
    {'verdict': 'HOLD', 'code': 5, 'lines': ['HOLD for Claude Code 9.9.9: x', '  y', q.HOLD_ADVICE]}))
rc, out = run('compare', fake, '--version', '9.9.9')
chk('[12] a cached verdict prints (cached) and returns its code', rc == 5 and out[0] == 'tweaks: HOLD (cached) for Claude Code 9.9.9: x', (rc, out))
chk('[13] cached lines prefixed', prefixed(out), out)
open(os.path.join(mp, 'dhx-tweaks', 'hooks', 'register.ts'), 'a').write('// changed\n')
rc, out = run('compare', fake, '--version', '9.9.9')
chk('[12] a changed deployed mod misses the cache', rc == 4 and 'bwrap' in out[0], (rc, out))
open(os.path.join(mp, 'dhx-tweaks', 'hooks', 'register.ts'), 'w').write('export {}\n')
rc, out = run('compare', fake, '--version', '9.9.9')
chk('[12] control: the restored mod hits the cache again', rc == 5 and '(cached)' in out[0], (rc, out))
json.dump({'enabledPlugins': {'dhx-tweaks@dhx-mods': True}}, open(os.path.join(etc, 'managed-settings.d', '58-dhx-tweaks.json'), 'w'))
rc, out = run('compare', fake, '--version', '9.9.9')
chk('[12] a managed drop-in added or removed misses the cache', rc == 4 and 'bwrap' in out[0], (rc, out))
rc, out = run('compare', fake)
chk('usage error: exit 2', rc == 2)

# [15] vendor_texts: cut by the trace's lengths
VC = {'sections': {'bb': {'replace': []}, 'gone': {'text': None}}, 'tools': {'Agent': {'replace': []}}}
vt = {'sections': [{'id': 'aa', 'scope': 'shared', 'length': 5}, {'id': 'bb', 'scope': 'session', 'length': 9},
                   {'id': 'cc', 'scope': 'session', 'length': 4}]}
block, tools = 'AAAAA\n\nBB /w/x B\n\nCCCC', {'Agent': json.dumps({'name': 'Agent', 'description': 'Old. Keep.'})}
chk('[15] a section and a tool description are read exactly, scratch paths masked',
    q.vendor_texts(VC, ['head', block], tools, vt, '/w/x') == {'section:bb': 'BB <work> B', 'tool:Agent': 'Old. Keep.'},
    q.vendor_texts(VC, ['head', block], tools, vt, '/w/x'))
chk('[15] sections split over two blocks are cut too',
    q.vendor_texts(VC, ['AAAAA', 'BB /w/x B\n\nCCCC'], {}, vt) == {'section:bb': 'BB /w/x B'})
chk('[15] a block of the right length whose joins do not line up is not cut',
    q.vendor_texts(VC, [block.replace('\n\n', '--')], {}, vt) == {})

# [16] text_lines
rec = {'section:bb': {'version': '1.0.0', 'text': 'One. Two.'}, 'tool:Agent': {'version': '1.0.0', 'text': 'Old. Keep.'}}
chk('[16] unchanged text says nothing', q.text_lines(rec, {k: v['text'] for k, v in rec.items()}, set()) == ([], {}, []))
ls, ch, new = q.text_lines(rec, {'tool:Agent': 'New here. Keep.'}, {'section:bb'})
chk('[16] a change around a live anchor is CHANGED, with both sentences',
    "CHANGED tool:Agent: the vendor's text differs from 1.0.0; our edit still applies" in ls and '  - Old.' in ls
    and '  + New here.' in ls and not any('Keep' in x for x in ls), ls)
chk('[16] a piece that left is GONE', any(x.startswith('GONE section:bb') and x.endswith('our edit no longer applies') for x in ls), ls)
chk('[16] both full texts are kept for the changed file', ch['tool:Agent'] == {'from': '1.0.0', 'old': 'Old. Keep.', 'new': 'New here. Keep.'}, ch)

# [16][17] end to end through a cached verdict (no sandbox)
conf17 = {'sections': {'bb': {'replace': [{'find': 'One.', 'with': '1.'}], 'required': False}},
          'tools': {'Agent': {'replace': [{'find': 'Keep.', 'with': ''}]}}}
json.dump(conf17, open(cfg, 'w'))
run('pin')
reviewed = str(cfg) + '.reviewed.json'


def plant(texts, verdict='PASS', code=0, extra=()):
    k = q.cache_key(q.sha256_file(fake), q.sha256_file(cfg), q.dir_digest(os.path.join(mp, 'dhx-tweaks')), q.policy_digest(etc))
    q.atomic_write(os.path.join(cache, 'verdicts', k + '.json'), json.dumps(
        {'verdict': verdict, 'code': code, 'lines': [f'{verdict} for Claude Code 9.9.9: x', *extra], 'vendor_texts': texts}))


T1 = {'section:bb': 'One. Two.', 'tool:Agent': 'Old. Keep.'}
plant(T1)
rc, out = run('compare', fake, '--version', '9.9.8')
chk('[17] first sight records the text and says so', rc == 0 and any(x.startswith("tweaks: RECORDED 9.9.8's") for x in out)
    and json.load(open(reviewed))['tool:Agent'] == {'version': '9.9.8', 'text': 'Old. Keep.'}, (rc, out))
rc, out = run('compare', fake, '--version', '9.9.8')
chk('[17] control: the same text again says nothing more', rc == 0 and len(out) == 1, (rc, out))
plant({'section:bb': 'One changed. Two.', 'tool:Agent': 'New. Keep.'}, 'OMIT', 0, ["  section:bb: anchor-missing ('One.')"])
for n in (1, 2):
    rc, out = run('compare', fake, '--version', '9.9.9')
    chk(f'[17] compare {n}: the change is said and the exit code stays 0', rc == 0
        and any('CHANGED tool:Agent' in x and 'still applies' in x for x in out)
        and any('CHANGED section:bb' in x and 'no longer applies' in x for x in out), (rc, out))
chk('[13] text lines prefixed', prefixed(out), out)
full = [x for x in out if 'full texts' in x][0].split(': ')[-1]
chk('[16] the full-texts file holds old and new', json.load(open(full))['tool:Agent']['new'] == 'New. Keep.')
rc, out = run('accept', fake, '--version', '9.9.9')
chk('[17] accept records the new text', rc == 0 and json.load(open(reviewed))['tool:Agent'] == {'version': '9.9.9', 'text': 'New. Keep.'}, (rc, out))
rc, out = run('compare', fake, '--version', '9.9.9')
chk('[17] after accept the notice is gone', rc == 0 and not any('CHANGED' in x for x in out), (rc, out))
plant({'tool:Agent': 'New. Keep.'}, 'HOLD', 5)
rc, out = run('compare', fake, '--version', '9.9.9')
chk('[16] a HOLD keeps exit 5 and still names the piece that left', rc == 5 and any('GONE section:bb' in x for x in out), (rc, out))
before = open(reviewed).read()
rc, out = run('accept', fake, '--version', '9.9.9')
chk('[17] accept refuses a build that does not qualify', rc == 5 and open(reviewed).read() == before, (rc, out))
plant(None)
rc, out = run('compare', fake, '--version', '9.9.9')
chk('[17] unreadable vendor text is said', rc == 0 and any('could not read' in x for x in out), (rc, out))
del conf17['sections']
json.dump(conf17, open(cfg, 'w'))
run('pin')
plant({'tool:Agent': 'New. Keep.'})
rc, out = run('compare', fake, '--version', '9.9.9')
chk('[17] a piece we no longer edit is not reported', rc == 0 and len(out) == 1, (rc, out))
run('accept', fake, '--version', '9.9.9')
chk('[17] and accept drops its record', set(json.load(open(reviewed))) == {'tool:Agent'})

# [14] digest parity with the lock's digest function
node = shutil.which('node')
if node:
    for m in sorted(os.listdir(os.path.join(repo, 'mods'))):
        d = os.path.join(repo, 'mods', m)
        if not os.path.isfile(os.path.join(d, '.claude-plugin', 'plugin.json')):
            continue
        want = subprocess.run([node, os.path.join(repo, 'scripts', 'lib', 'mods-scan.js'), '--digest', d],
                              capture_output=True, text=True).stdout.strip()
        chk(f'[14] digest of mods/{m} equals mods-scan.js --digest', want.startswith('sha256:') and q.dir_digest(d) == want, (want, q.dir_digest(d)))
else:
    print('SKIP [14] node not on PATH')

print(f'{P} passed, {F} failed')
sys.exit(1 if F else 0)
PY
