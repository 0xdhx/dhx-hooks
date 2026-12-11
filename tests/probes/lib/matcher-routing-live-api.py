#!/usr/bin/env python3
"""Loopback-only fake Anthropic Messages API for tests/probes/probe-cc-matcher-routing-live.sh.

Usage: matcher-routing-live-api.py <cell-dir>

Binds 127.0.0.1 on a port the kernel picks (port 0, so two runs never race for one port) and writes
that port to <cell-dir>/port once it is listening. First turn (the request offers a Bash tool and
carries no tool_result yet): one Bash tool_use whose command is the text of <cell-dir>/next_command.
Any later turn: plain text "DONE". Every request is appended to <cell-dir>/requests.jsonl, so the
caller can tell "the fake API was never hit" (UNMEASURED) from "it was hit and nothing fired".

Adapted from reports/2026-10-09-onfailure-block-measurements/harness/mock_api.py (same SSE shape);
copied rather than imported so the probe does not depend on a reports/ path. Never reaches the
network: it only listens on loopback and only answers.
"""
import json
import os
import sys
import threading
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CELL_DIR = sys.argv[1]
LOCK = threading.Lock()


def message_events(model, blocks, stop_reason):
    mid = "msg_" + uuid.uuid4().hex[:24]
    ev = [("message_start", {"type": "message_start", "message": {
        "id": mid, "type": "message", "role": "assistant", "model": model, "content": [],
        "stop_reason": None, "stop_sequence": None,
        "usage": {"input_tokens": 10, "output_tokens": 1}}})]
    for i, b in enumerate(blocks):
        if b["type"] == "text":
            ev.append(("content_block_start", {"type": "content_block_start", "index": i,
                                               "content_block": {"type": "text", "text": ""}}))
            ev.append(("content_block_delta", {"type": "content_block_delta", "index": i,
                                               "delta": {"type": "text_delta", "text": b["text"]}}))
        else:
            ev.append(("content_block_start", {"type": "content_block_start", "index": i,
                                               "content_block": {"type": "tool_use", "id": b["id"],
                                                                 "name": b["name"], "input": {}}}))
            ev.append(("content_block_delta", {"type": "content_block_delta", "index": i,
                                               "delta": {"type": "input_json_delta",
                                                         "partial_json": json.dumps(b["input"])}}))
        ev.append(("content_block_stop", {"type": "content_block_stop", "index": i}))
    ev.append(("message_delta", {"type": "message_delta",
                                 "delta": {"stop_reason": stop_reason, "stop_sequence": None},
                                 "usage": {"output_tokens": 5}}))
    ev.append(("message_stop", {"type": "message_stop"}))
    return mid, ev


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _json(self, payload):
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        self._json(b'{"data":[]}')

    def do_POST(self):
        n = int(self.headers.get("content-length") or 0)
        raw = self.rfile.read(n) if n else b""
        try:
            body = json.loads(raw or b"{}")
        except ValueError:
            body = {}
        with LOCK:
            with open(os.path.join(CELL_DIR, "requests.jsonl"), "a") as f:
                f.write(json.dumps({"path": self.path, "body": body}) + "\n")
        if not self.path.startswith("/v1/messages") or "count_tokens" in self.path:
            self._json(b'{"input_tokens":10}')
            return
        model = body.get("model", "claude-haiku-4-5")
        tools = {t.get("name") for t in body.get("tools") or [] if isinstance(t, dict)}
        msgs = body.get("messages") or []
        has_result = any(isinstance(c, dict) and c.get("type") == "tool_result"
                         for m in msgs if isinstance(m, dict) and isinstance(m.get("content"), list)
                         for c in m["content"])
        if "Bash" in tools and not has_result:
            with open(os.path.join(CELL_DIR, "next_command")) as f:
                cmd = f.read().strip()
            blocks = [{"type": "tool_use", "id": "toolu_mrl" + uuid.uuid4().hex[:16],
                       "name": "Bash", "input": {"command": cmd, "description": "matcher routing probe"}}]
            stop = "tool_use"
        else:
            blocks = [{"type": "text", "text": "DONE"}]
            stop = "end_turn"
        mid, ev = message_events(model, blocks, stop)
        if body.get("stream"):
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("cache-control", "no-cache")
            self.end_headers()
            for name, data in ev:
                self.wfile.write(f"event: {name}\ndata: {json.dumps(data)}\n\n".encode())
                self.wfile.flush()
        else:
            content = [{"type": "text", "text": b["text"]} if b["type"] == "text" else
                       {"type": "tool_use", "id": b["id"], "name": b["name"], "input": b["input"]}
                       for b in blocks]
            self._json(json.dumps({"id": mid, "type": "message", "role": "assistant", "model": model,
                                   "content": content, "stop_reason": stop, "stop_sequence": None,
                                   "usage": {"input_tokens": 10, "output_tokens": 5}}).encode())


if __name__ == "__main__":
    srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
    tmp = os.path.join(CELL_DIR, "port.tmp")
    with open(tmp, "w") as f:
        f.write(str(srv.server_address[1]))
    os.replace(tmp, os.path.join(CELL_DIR, "port"))   # the reader never sees a half-written port
    srv.serve_forever()
