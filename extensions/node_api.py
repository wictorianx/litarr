#!/usr/bin/env python3
# litarr node_api — per-node HTTP control/metrics endpoint (runs on each client).
# Web UI talks to this over Tailscale. No SSH required.
import http.server
import json
import os
import subprocess
import sys

STATE_DIR = os.environ.get("LITARR_STATE_DIR", ".")
QUEUE_FILE = os.path.join(STATE_DIR, "queue.txt")
DONE_LOG = os.path.join(STATE_DIR, "done.log")
FAIL_LOG = os.path.join(STATE_DIR, "fail.log")
MANIFEST = os.path.join(STATE_DIR, "manifest.jsonl")
SCRIPTS_DIR = os.environ.get("LITARR_SCRIPTS_DIR", "scripts")
DISTRIBUTED_DIR = os.environ.get("LITARR_DISTRIBUTED_DIR", "distributed")
PORT = int(os.environ.get("LITARR_NODE_API_PORT", os.environ.get("NODE_API_PORT", "8080")))


class Handler(http.server.BaseHTTPRequestHandler):
    def _send(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/health":
            self._send(200, json.dumps({"ok": True, "node": os.environ.get("WORKER_NAME", "unknown")}))
        elif path == "/state/manifest":
            self._file(MANIFEST)
        elif path == "/state/queue":
            self._file(QUEUE_FILE)
        elif path == "/state/done":
            self._file(DONE_LOG)
        elif path == "/state/fail":
            self._file(FAIL_LOG)
        elif path == "/state/config":
            self._send(200, json.dumps({
                "node_hosts": os.environ.get("NODE_HOSTS", "").split(","),
                "role": os.environ.get("KICKARR_ROLE", "unknown"),
                "name": os.environ.get("WORKER_NAME", "unknown"),
            }))
        else:
            self._send(404, json.dumps({"error": "not found"}))

    def do_POST(self):
        path = self.path.split("?")[0]
        length = int(self.headers.get("Content-Length", 0))
        self.rfile.read(length) if length else None
        if path == "/command/claim_task":
            self._run(os.path.join(DISTRIBUTED_DIR, "claim_task.sh"))
        elif path == "/command/elect_leader":
            self._run(os.path.join(DISTRIBUTED_DIR, "elect_leader.sh"))
        elif path == "/command/sync_state":
            self._run(os.path.join(DISTRIBUTED_DIR, "sync_state.sh"))
        elif path == "/command/cleanup":
            self._run(os.path.join(SCRIPTS_DIR, "cleanup.sh"))
        elif path == "/command/download":
            self._run(os.path.join(SCRIPTS_DIR, "download_one.sh"))
        elif path == "/command/discover":
            self._run(os.path.join(SCRIPTS_DIR, "discover.sh"))
        elif path == "/command/upload":
            self._run(os.path.join(SCRIPTS_DIR, "upload_one.sh"))
        else:
            self._send(404, json.dumps({"error": "not found"}))

    def _file(self, p):
        if os.path.exists(p):
            with open(p, "r", errors="replace") as f:
                self._send(200, f.read(), "text/plain")
        else:
            self._send(404, json.dumps({"error": "not found", "path": p}))

    def _run(self, script):
        try:
            res = subprocess.run(["bash", script], capture_output=True, text=True, timeout=60, cwd=os.environ.get("LITARR_ROOT", "."))
            out = {"ok": res.returncode == 0, "stdout": res.stdout, "stderr": res.stderr, "code": res.returncode}
            self._send(200 if res.returncode == 0 else 500, json.dumps(out))
        except subprocess.TimeoutExpired:
            self._send(504, json.dumps({"ok": False, "error": "timeout"}))
        except Exception as e:
            self._send(500, json.dumps({"ok": False, "error": str(e)}))

    def log_message(self, format, *args):
        # silence default stdout noise
        return


if __name__ == "__main__":
    http.server.HTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
