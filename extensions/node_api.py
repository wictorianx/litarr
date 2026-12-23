#!/usr/bin/env python3
# litarr node_api — per-node HTTP control/metrics endpoint (runs on each client).
# Web UI talks to this over Tailscale. No SSH required.
# Priority-aware claim_task: failed tasks with retry tokens jump ahead of queued.
import http.server
import json
import os
import subprocess
import sys
from datetime import datetime, timezone

STATE_DIR = os.environ.get("LITARR_STATE_DIR", ".")
QUEUE_FILE = os.path.join(STATE_DIR, "queue.txt")
DONE_LOG = os.path.join(STATE_DIR, "done.log")
FAIL_LOG = os.path.join(STATE_DIR, "fail.log")
MANIFEST = os.path.join(STATE_DIR, "manifest.jsonl")
SCRIPTS_DIR = os.environ.get("LITARR_SCRIPTS_DIR", "scripts")
DISTRIBUTED_DIR = os.environ.get("LITARR_DISTRIBUTED_DIR", "distributed")
PORT = int(os.environ.get("LITARR_NODE_API_PORT", os.environ.get("NODE_API_PORT", "8080")))
RETRY_TOKENS_PER_HOUR = int(os.environ.get("RETRY_TOKENS_PER_HOUR", "5"))
MAX_AGE_DAYS = int(os.environ.get("MAX_AGE_DAYS", "30"))


def now_iso():
    return datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ")


def hour_bucket():
    return datetime.utcnow().strftime("%Y-%m-%dT%H:00:00Z")


class Handler(http.server.BaseHTTPRequestHandler):
    def _send(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(data)

    def _file(self, path):
        try:
            with open(path, "r") as f:
                content = f.read()
            self._send(200, content, ctype="application/x-ndjson" if path.endswith(".jsonl") else "text/plain")
        except FileNotFoundError:
            self._send(404, json.dumps({"error": "not found"}))
        except Exception as e:
            self._send(500, json.dumps({"error": str(e)}))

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
            self._claim_task()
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
        elif path == "/command/purge":
            self._purge_expired()
        elif path == "/command/recover":
            self._recover_orphans()
        else:
            self._send(404, json.dumps({"error": "not found"}))

    # ---- Priority claim task (Python-side, no circular HTTP) ----
    def _claim_task(self):
        try:
            length = int(self.headers.get("Content-Length", 0))
            body = self.rfile.read(length) if length else b"{}"
            worker = json.loads(body).get("worker", "unknown")
        except Exception:
            worker = "unknown"

        now_str = now_iso()
        bucket = hour_bucket()
        best = None
        best_key = None
        best_index = -1

        if not os.path.exists(MANIFEST):
            self._send(200, json.dumps({"ok": True, "task": None}))
            return

        # Read all lines.
        raw_lines = []
        with open(MANIFEST) as f:
            raw_lines = [l.rstrip("\n") for l in f if l.strip()]

        parsed = []
        for i, line in enumerate(raw_lines):
            try:
                parsed.append(json.loads(line))
            except Exception:
                parsed.append(None)

        bucket_dt = datetime.fromisoformat(bucket.replace("Z", "+00:00"))
        now_dt = datetime.fromisoformat(now_str.replace("Z", "+00:00"))

        # First pass: pick best task.
        for i, d in enumerate(parsed):
            if d is None:
                continue
            state = d.get("state")
            if state not in ("queued", "failed"):
                continue

            # Expired? Kick deletes after ~30 days -> purge.
            exp = d.get("expires_at")
            if exp:
                try:
                    exp_dt = datetime.fromisoformat(exp.replace("Z", "+00:00"))
                    if now_dt > exp_dt:
                        d["state"] = "purged"
                        d["updated_at"] = now_str
                except Exception:
                    pass
                state = d.get("state")
                if state == "purged":
                    continue

            # Refill tokens on hour boundary.
            reset_at = d.get("tokens_reset_at")
            try:
                reset_dt = datetime.fromisoformat(reset_at.replace("Z", "+00:00")) if reset_at else None
            except Exception:
                reset_dt = None
            if reset_dt is None or reset_dt.hour != bucket_dt.hour:
                d["retry_tokens"] = RETRY_TOKENS_PER_HOUR
                d["tokens_reset_at"] = bucket

            if state == "failed":
                if d.get("retry_tokens", 0) <= 0:
                    continue
                key = (1, d.get("priority", 50), d.get("retry_count", 0))
            else:
                key = (0, d.get("priority", 50), 0)

            if best_key is None or key > best_key:
                best_key = key
                best = d
                best_index = i

        # Second pass: rewrite manifest with purged tokens refilled + best claimed.
        out_lines = []
        claimed = False
        for i, d in enumerate(parsed):
            if d is None:
                out_lines.append(raw_lines[i])
                continue
            if i == best_index and best is not None and not claimed:
                d["state"] = "claimed"
                d["claimed_by"] = worker
                d["claimed_at"] = now_str
                d["updated_at"] = now_str
                claimed = True
            out_lines.append(json.dumps(d))

        with open(MANIFEST, "w") as f:
            for l in out_lines:
                f.write(l + "\n")

        if best is None:
            self._send(200, json.dumps({"ok": True, "task": None}))
        else:
            self._send(200, json.dumps({"ok": True, "task": best}))

    # ---- Purge expired / out-of-token tasks ----
    def _purge_expired(self):
        try:
            length = int(self.headers.get("Content-Length", 0))
            body = self.rfile.read(length) if length else b"{}"
            data = json.loads(body) if body else {}
        except Exception:
            data = {}

        now_str = now_iso()
        now_dt = datetime.fromisoformat(now_str.replace("Z", "+00:00"))
        bucket = hour_bucket()
        bucket_dt = datetime.fromisoformat(bucket.replace("Z", "+00:00"))

        if not os.path.exists(MANIFEST):
            self._send(200, json.dumps({"ok": True, "purged": 0}))
            return

        raw_lines = []
        with open(MANIFEST) as f:
            raw_lines = [l.rstrip("\n") for l in f if l.strip()]

        parsed = []
        for line in raw_lines:
            try:
                parsed.append(json.loads(line))
            except Exception:
                parsed.append(None)

        purged = 0
        out_lines = []
        for i, d in enumerate(parsed):
            if d is None:
                out_lines.append(raw_lines[i])
                continue

            state = d.get("state")

            # Refill tokens on hour boundary.
            reset_at = d.get("tokens_reset_at")
            try:
                reset_dt = datetime.fromisoformat(reset_at.replace("Z", "+00:00")) if reset_at else None
            except Exception:
                reset_dt = None
            if reset_dt is None or reset_dt.hour != bucket_dt.hour:
                d["retry_tokens"] = RETRY_TOKENS_PER_HOUR
                d["tokens_reset_at"] = bucket

            # Expired -> purge.
            exp = d.get("expires_at")
            if exp:
                try:
                    exp_dt = datetime.fromisoformat(exp.replace("Z", "+00:00"))
                    if now_dt > exp_dt:
                        d["state"] = "purged"
                        d["updated_at"] = now_str
                        purged += 1
                except Exception:
                    pass

            out_lines.append(json.dumps(d))

        with open(MANIFEST, "w") as f:
            for l in out_lines:
                f.write(l + "\n")

        self._send(200, json.dumps({"ok": True, "purged": purged}))

    # ---- Recover orphaned claimed tasks (worker died mid-upload) ----
    def _recover_orphans(self):
        try:
            length = int(self.headers.get("Content-Length", 0))
            body = self.rfile.read(length) if length else b"{}"
            data = json.loads(body) if body else {}
        except Exception:
            data = {}

        stale_min = int(data.get("stale_min", os.environ.get("CLAIM_STALE_MIN", "10")))
        now_str = now_iso()
        now_dt = datetime.fromisoformat(now_str.replace("Z", "+00:00"))

        if not os.path.exists(MANIFEST):
            self._send(200, json.dumps({"ok": True, "recovered": 0}))
            return

        raw_lines = []
        with open(MANIFEST) as f:
            raw_lines = [l.rstrip("\n") for l in f if l.strip()]

        parsed = []
        for line in raw_lines:
            try:
                parsed.append(json.loads(line))
            except Exception:
                parsed.append(None)

        recovered = 0
        out_lines = []
        for i, d in enumerate(parsed):
            if d is None:
                out_lines.append(raw_lines[i])
                continue

            if d.get("state") == "claimed":
                claimed_at = d.get("claimed_at")
                if claimed_at:
                    try:
                        claimed_dt = datetime.fromisoformat(claimed_at.replace("Z", "+00:00"))
                        if (now_dt - claimed_dt).total_seconds() > stale_min * 60:
                            d["state"] = "queued"
                            d.pop("claimed_by", None)
                            d.pop("claimed_at", None)
                            d["updated_at"] = now_str
                            recovered += 1
                    except Exception:
                        pass

            out_lines.append(json.dumps(d))

        with open(MANIFEST, "w") as f:
            for l in out_lines:
                f.write(l + "\n")

        self._send(200, json.dumps({"ok": True, "recovered": recovered}))

    def _run(self, script):
        try:
            res = subprocess.run(["bash", script], capture_output=True, text=True, timeout=300,
                                 cwd=os.environ.get("LITARR_ROOT", "."))
            out = {"ok": res.returncode == 0, "stdout": res.stdout, "stderr": res.stderr, "code": res.returncode}
            self._send(200 if res.returncode == 0 else 500, json.dumps(out))
        except subprocess.TimeoutExpired:
            self._send(504, json.dumps({"ok": False, "error": "timeout"}))
        except Exception as e:
            self._send(500, json.dumps({"ok": False, "error": str(e)}))

    def log_message(self, format, *args):
        return


if __name__ == "__main__":
    http.server.HTTPServer(("0.0.0.0", PORT), Handler).serve_forever()