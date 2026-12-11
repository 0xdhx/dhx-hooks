#!/usr/bin/env python3
"""dhx-upstream-approval-record.py — analyzer behind dhx-upstream-approval-record.sh (PostToolUse:AskUserQuestion).
Patterns: HP-009, HP-090, HP-116

Writes one answer record per approval-line question into the host-wide packet store that skills
`scripts/lib/upstream_packet.py` owns. That module's docstring (STORE, APPROVAL SOURCES) is the contract; its `claim`
re-parses the question, re-hashes the packet and accepts only the latest valid record, when its label is exactly
`Approve`. Phase 62 plan 20.

    <root>/answers/<sha>/<tool_use_id>.json      dirs 0700, file 0600, tmp + os.replace
    <root> = $DHX_UPSTREAM_PACKET_ROOT, else ${XDG_STATE_HOME:-~/.local/state}/dhx/upstream-packets

Every answer is recorded with its label, `Do not send` included, because a later `Do not send` revokes an earlier
`Approve`. `answered_at_ms` is this host's clock now: the claim compares it with other times this host took.

`refused_reason` is null, or why the answer counts for nothing:
    duplicate-in-widget  two questions of one widget name this sha: no telling which answer was meant (one record)
    afk                  a countdown answered (`tool_response.afkTimeoutMs`)
    followup             the operator asked for another round (`tool_response.followUp`)
    unanswered           `annotations[question].unanswered`, or no label
    foreign-path         the path is not <root>/packets/<sha> once symlinks are resolved
    no-file              no readable packet file there
    hash-mismatch        the file does not hash to the sha the question showed
    extra-text           the question starts with the approval line but carries more text after the packet path;
                         the core's re-parse would not match it, so it can never approve, but the record lets the
                         claim say an answer was given and why it does not count (2026-12-11: two Approve picks on
                         such questions were dropped without a word, and the claim said nobody had answered)
Any other question writes nothing. Prints nothing and exits 0 on every path.

Not defended: an agent with a shell can write a record by hand. That is the accepted bound for file records;
`transcript_path` and `hook_commit` are there for an audit.
"""
import hashlib
import json
import os
import re
import stat
import sys
import time

# Mirrors APPROVAL_LINE_RE in skills scripts/lib/upstream_packet.py. One payload fixture, pinned by sha256 in both
# repositories' probes, holds the two to the same answers.
APPROVAL_LINE_RE = re.compile(r'^Approve packet sha256:([0-9a-f]{64}) (/\S+)$')
# The approval line followed by anything: recorded refused (`extra-text`), never parsed as an approval.
APPROVAL_PREFIX_RE = re.compile(r'^Approve packet sha256:([0-9a-f]{64}) (/\S+)\s')
TOOL_USE_ID_RE = re.compile(r'^[A-Za-z0-9_-]{1,128}\Z')


def store_root():
    root = os.environ.get('DHX_UPSTREAM_PACKET_ROOT')
    if not root:
        state = os.environ.get('XDG_STATE_HOME') or os.path.join(os.path.expanduser('~'), '.local', 'state')
        root = os.path.join(state, 'dhx', 'upstream-packets')
    return os.path.abspath(root)


def hook_commit():
    """The commit of the deployed copy this file runs from, else `source`."""
    copy = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
    return os.path.basename(copy) if os.path.basename(os.path.dirname(copy)) == 'dhx-guards' else 'source'


def file_sha(path):
    """The file's sha256, or None when it is not a readable regular file."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    with os.fdopen(fd, 'rb') as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            return None
        h = hashlib.sha256()
        for chunk in iter(lambda: f.read(1 << 16), b''):
            h.update(chunk)
        return h.hexdigest()


def real_dir(path):
    """Make the directory 0700 if absent. The store never follows a symlink, so one raises."""
    try:
        os.mkdir(path, 0o700)
    except FileExistsError:
        pass
    if not stat.S_ISDIR(os.lstat(path).st_mode):
        raise NotADirectoryError(path)
    return path


def write_record(root, rec):
    os.makedirs(os.path.dirname(root), mode=0o700, exist_ok=True)
    d = root
    for part in (None, 'answers', rec['parsed_sha']):
        d = real_dir(os.path.join(d, part) if part else d)
    tmp = os.path.join(d, '.%s.%d.tmp' % (rec['tool_use_id'], os.getpid()))
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as f:
            f.write(json.dumps(rec, sort_keys=True) + '\n')
        os.replace(tmp, os.path.join(d, rec['tool_use_id'] + '.json'))
    except BaseException:
        os.unlink(tmp)
        raise


def refusal(response, note, label, root, sha, path):
    """(refused_reason or None, the packet file's sha256 or None)."""
    if response.get('afkTimeoutMs') is not None:
        return 'afk', None
    if response.get('followUp'):
        return 'followup', None
    if (isinstance(note, dict) and note.get('unanswered')) or not isinstance(label, str) or not label:
        return 'unanswered', None
    if os.path.realpath(path) != os.path.join(os.path.realpath(root), 'packets', sha):
        return 'foreign-path', None
    got = file_sha(path)
    if got is None:
        return 'no-file', None
    return (None if got == sha else 'hash-mismatch'), got


def main():
    payload = json.loads(sys.stdin.read())
    if payload.get('tool_name') != 'AskUserQuestion' or payload.get('hook_event_name') != 'PostToolUse':
        return
    tuid = payload.get('tool_use_id')
    if not isinstance(tuid, str) or not TOOL_USE_ID_RE.match(tuid):
        return
    response = payload['tool_response']
    answers = response.get('answers') or {}
    notes = response.get('annotations') or {}
    asked = {}
    for q in payload['tool_input']['questions']:
        text = q.get('question')
        m = APPROVAL_LINE_RE.match(text) if isinstance(text, str) else None
        extra = None if m or not isinstance(text, str) else APPROVAL_PREFIX_RE.match(text)
        if m or extra:
            asked.setdefault((m or extra).group(1), []).append((text, (m or extra).group(2), bool(extra)))
    root, now_ms = store_root(), time.time_ns() // 1000000
    for sha, questions in asked.items():
        text, path, extra = questions[0]
        label = answers.get(text)
        if len(questions) > 1:
            label, reason, got = None, 'duplicate-in-widget', None
        elif extra:
            reason, got = 'extra-text', None
        else:
            reason, got = refusal(response, notes.get(text), label, root, sha, path)
        try:
            write_record(root, {
                'v': 1, 'session_id': payload.get('session_id'), 'tool_use_id': tuid,
                'transcript_path': payload.get('transcript_path'), 'label': label, 'question_text': text,
                'question_text_sha256': hashlib.sha256(text.encode('utf-8', 'surrogatepass')).hexdigest(),
                'parsed_sha': sha, 'parsed_path': path, 'file_sha_at_answer': got, 'answered_at_ms': now_ms,
                'hook_commit': hook_commit(), 'refused_reason': reason,
            })
        except OSError:
            pass   # no record: the writer refuses, and the widget's other questions still get theirs


if __name__ == '__main__':
    try:
        main()
    except Exception:  # a crash here must never disturb a widget: no record, no output
        pass
    sys.exit(0)
