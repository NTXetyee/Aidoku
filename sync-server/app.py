"""Render entry point: runs the sync loop in the background and serves a small HTTP API.

Endpoints
  GET  /health          -> "ok" (for Render's health check and keep-alive pings)
  GET  /status?key=...  -> last run report as JSON
  POST /sync?key=...    -> run a sync now (Aidoku can call this after reading)
"""

from __future__ import annotations

import hmac
import json
import logging
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

from clients import AniList, MangaDex
from syncer import Syncer

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
log = logging.getLogger("app")


def env(name, default=None, required=False):
    value = os.environ.get(name, default)
    if required and not value:
        raise SystemExit(f"missing environment variable {name}")
    return value


INTERVAL = int(env("SYNC_INTERVAL_SECONDS", "60"))
API_KEY = env("SYNC_API_KEY", "")

syncer = Syncer(
    MangaDex(
        env("MANGADEX_USERNAME", required=True),
        env("MANGADEX_PASSWORD", required=True),
        env("MANGADEX_CLIENT_ID", required=True),
        env("MANGADEX_CLIENT_SECRET", required=True),
    ),
    AniList(env("ANILIST_TOKEN", required=True)),
    state_path=env("STATE_PATH", "/tmp/aidoku-sync-state.json"),
    dry_run=env("DRY_RUN", "false").lower() in ("1", "true", "yes"),
)

wake = threading.Event()
lock = threading.Lock()
history: list[dict] = []


def run_once():
    with lock:
        try:
            report = syncer.run()
            log.info("sync done: %d pairs, %d actions, %d errors",
                     report["pairs"], len(report["actions"]), len(report["errors"]))
        except Exception as e:
            log.exception("sync run failed")
            report = {"started": time.time(), "fatal": str(e), "actions": [], "errors": [str(e)]}
        history.append(report)
        del history[:-20]


def loop():
    while True:
        run_once()
        wake.wait(INTERVAL)
        wake.clear()


class Handler(BaseHTTPRequestHandler):
    def _authorized(self):
        key = parse_qs(urlparse(self.path).query).get("key", [""])[0] or self.headers.get("X-Sync-Key", "")
        return bool(API_KEY) and hmac.compare_digest(key, API_KEY)

    def _send(self, code, body, content_type="application/json"):
        data = body.encode() if isinstance(body, str) else json.dumps(body, indent=2).encode()
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = urlparse(self.path).path
        if path in ("/", "/health"):
            return self._send(200, "ok", "text/plain")
        if path == "/status":
            if not self._authorized():
                return self._send(401, {"error": "bad key"})
            return self._send(200, {"interval": INTERVAL, "dry_run": syncer.dry_run, "runs": history[::-1]})
        self._send(404, {"error": "not found"})

    def do_POST(self):
        if urlparse(self.path).path != "/sync":
            return self._send(404, {"error": "not found"})
        if not self._authorized():
            return self._send(401, {"error": "bad key"})
        wake.set()
        self._send(202, {"queued": True})

    def log_message(self, fmt, *args):
        if "/health" not in self.path:
            log.info("%s %s", self.command, self.path.split("?")[0])


if __name__ == "__main__":
    threading.Thread(target=loop, daemon=True).start()
    port = int(env("PORT", "10000"))
    log.info("listening on %d, syncing every %ds", port, INTERVAL)
    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()
