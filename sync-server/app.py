"""Render entry point: runs the sync loop in the background and serves a small HTTP API.

Endpoints
  GET  /health          -> "ok" (for Render's health check and keep-alive pings)
  GET  /status?key=...  -> last run report as JSON
  POST /sync?key=...    -> run a sync now (Aidoku can call this after reading)
  POST /mcp             -> MCP endpoint for Claude (header "Authorization: Bearer <MCP_SECRET>")
  POST /mcp/<MCP_SECRET> -> the same, for connectors that can't send a header
"""

from __future__ import annotations

import hmac
import json
import logging
import os
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlparse

from clients import AniList, MangaDex
from mcp_server import MangaTools, McpServer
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
MCP_SECRET = env("MCP_SECRET", "")
MAX_BODY = 1 << 20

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

# The MCP tools share the sync loop's client instances (the clients lock their own state).
mcp = McpServer(MangaTools(
    syncer.md, syncer.al, syncer=syncer, dry_run=syncer.dry_run, on_change=wake.set,
    cache_seconds=int(env("MCP_CACHE_SECONDS", "300")),
))
if MCP_SECRET and len(MCP_SECRET) < 24:
    log.warning("MCP_SECRET is shorter than 24 characters: MCP endpoint disabled")
    MCP_SECRET = ""
MCP_PATH_SAFE = bool(re.fullmatch(r"[A-Za-z0-9._~-]+", MCP_SECRET))
if MCP_SECRET and not MCP_PATH_SAFE:
    log.warning("MCP_SECRET has characters like / + = in it: use it as a bearer token, or replace it with a "
                "URL-safe value to use the /mcp/<secret> URL")


def mcp_access(path, headers):
    """None if the path isn't the MCP endpoint, else True/False for authorized."""
    if path != "/mcp" and not path.startswith("/mcp/"):
        return None
    if not MCP_SECRET:
        return False
    if path == "/mcp":
        auth = headers.get("Authorization", "")
        token = auth[7:].strip() if auth[:7].lower() == "bearer " else ""
    else:
        token = unquote(path[len("/mcp/"):])
    return hmac.compare_digest(token.encode(), MCP_SECRET.encode())


def redact(path):
    return "/mcp/<secret>" if path.startswith("/mcp/") else path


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

    def _mcp(self):
        """Serve the MCP endpoint if this request is for it; returns False otherwise."""
        path = urlparse(self.path).path
        access = mcp_access(path, self.headers)
        if access is None:
            return False
        if not access:
            if path == "/mcp" and MCP_SECRET:
                self._send(401, {"error": "missing or wrong bearer token"})
            else:
                self._send(404, {"error": "not found"})
            return True
        length = int(self.headers.get("Content-Length") or 0)
        if length > MAX_BODY:
            self._send(413, {"error": "request too large"})
            return True
        body = self.rfile.read(length) if length else b""
        status, headers, data = mcp.handle_http(self.command, body, self.headers)
        self.send_response(status)
        for k, v in headers.items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if data:
            self.wfile.write(data)
        return True

    def _send(self, code, body, content_type="application/json"):
        data = body.encode() if isinstance(body, str) else json.dumps(body, indent=2).encode()
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self._mcp():
            return
        path = urlparse(self.path).path
        if path in ("/", "/health"):
            return self._send(200, "ok", "text/plain")
        if path == "/status":
            if not self._authorized():
                return self._send(401, {"error": "bad key"})
            return self._send(200, {
                "interval": INTERVAL, "dry_run": syncer.dry_run,
                "mcp": {"enabled": bool(MCP_SECRET), "secret_usable_in_url": MCP_PATH_SAFE},
                "runs": history[::-1],
            })
        self._send(404, {"error": "not found"})

    def do_POST(self):
        if self._mcp():
            return
        if urlparse(self.path).path != "/sync":
            return self._send(404, {"error": "not found"})
        if not self._authorized():
            return self._send(401, {"error": "bad key"})
        wake.set()
        self._send(202, {"queued": True})

    def do_DELETE(self):
        if not self._mcp():
            self._send(404, {"error": "not found"})

    def log_message(self, fmt, *args):
        # never log the query string (?key=) or the secret path segment
        path = getattr(self, "path", "")
        if "/health" not in path:
            log.info("%s %s %s", getattr(self, "command", "-"), redact(path.split("?")[0]),
                     args[1] if len(args) > 1 else "")


if __name__ == "__main__":
    threading.Thread(target=loop, daemon=True).start()
    port = int(env("PORT", "10000"))
    log.info("listening on %d, syncing every %ds", port, INTERVAL)
    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()
