#!/usr/bin/env python3
"""LAN proctor dashboard and evidence receiver using only the Python standard library."""

from __future__ import annotations

import argparse
import base64
import binascii
from datetime import datetime, timezone
import html
import json
import logging
from pathlib import Path
import re
import threading
import time
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit
import uuid


LOGGER = logging.getLogger("lcoj.proctor")
SBD_PATTERN = re.compile(r"^[A-Za-z0-9_.-]{1,64}$")
EVIDENCE_PATTERN = re.compile(r"^evidence-[a-f0-9]{32}\.jpg$")
ALLOWED_ALERT_TYPES = {"WINDOW_SWITCH", "USB_INSERT"}
JPEG_SIGNATURE = b"\xff\xd8\xff"


class ProctorState:
    def __init__(self, evidence_dir: Path, heartbeat_timeout: int, max_screenshot_bytes: int):
        self.evidence_dir = evidence_dir
        self.heartbeat_timeout = heartbeat_timeout
        self.max_screenshot_bytes = max_screenshot_bytes
        self.lock = threading.RLock()
        self.heartbeats: dict[str, dict] = {}
        self.alerts: list[dict] = []
        self.evidence_dir.mkdir(parents=True, exist_ok=True)

    def add_heartbeat(self, data: dict) -> dict:
        sbd = clean_text(data.get("sbd"), 64)
        hostname = clean_text(data.get("hostname"), 128)
        ide = clean_text(data.get("ide"), 128)
        if not SBD_PATTERN.fullmatch(sbd):
            raise ValueError("sbd must contain 1 to 64 ASCII letters, digits, dot, underscore or dash characters.")
        if not hostname or not ide:
            raise ValueError("hostname and ide are required.")
        now = time.time()
        stamp = datetime.now(timezone.utc).isoformat(timespec="seconds")
        entry = {
            "sbd": sbd,
            "hostname": hostname,
            "ide": ide,
            "last_seen": stamp,
            "last_seen_epoch": now,
        }
        with self.lock:
            self.heartbeats[sbd] = entry
        return {"ok": True, "sbd": sbd, "last_seen": stamp}

    def add_alert(self, data: dict) -> dict:
        sbd = clean_text(data.get("sbd"), 64)
        timestamp = clean_text(data.get("timestamp"), 80)
        alert_type = clean_text(data.get("type"), 64).upper()
        detail = clean_text(data.get("detail"), 2000)
        if not SBD_PATTERN.fullmatch(sbd):
            raise ValueError("sbd must contain 1 to 64 ASCII letters, digits, dot, underscore or dash characters.")
        if not timestamp or not detail:
            raise ValueError("timestamp and detail are required.")
        if alert_type not in ALLOWED_ALERT_TYPES:
            raise ValueError("type must be WINDOW_SWITCH or USB_INSERT.")

        evidence_name = None
        screenshot = data.get("screenshot_b64")
        if screenshot not in (None, ""):
            if not isinstance(screenshot, str):
                raise ValueError("screenshot_b64 must be a base64 string.")
            prefix = "data:image/jpeg;base64,"
            if screenshot.startswith(prefix):
                screenshot = screenshot[len(prefix):]
            try:
                image_bytes = base64.b64decode(screenshot, validate=True)
            except (binascii.Error, ValueError) as error:
                raise ValueError("screenshot_b64 is not valid base64.") from error
            if len(image_bytes) > self.max_screenshot_bytes:
                raise ValueError("screenshot exceeds the configured size limit.")
            if not image_bytes.startswith(JPEG_SIGNATURE):
                raise ValueError("screenshot_b64 must contain JPEG data.")
            evidence_name = "evidence-" + uuid.uuid4().hex + ".jpg"
            evidence_path = self.evidence_dir / evidence_name
            with evidence_path.open("xb") as image_file:
                image_file.write(image_bytes)

        received_at = datetime.now(timezone.utc).isoformat(timespec="seconds")
        event = {
            "id": uuid.uuid4().hex,
            "sbd": sbd,
            "timestamp": timestamp,
            "type": alert_type,
            "detail": detail,
            "received_at": received_at,
            "evidence": evidence_name,
        }
        with self.lock:
            self.alerts.insert(0, event)
            del self.alerts[500:]
        safe_detail = detail.encode("ascii", "backslashreplace").decode("ascii")
        LOGGER.warning("alert sbd=%s type=%s detail=%s", sbd, alert_type, safe_detail)
        if evidence_name:
            LOGGER.info("evidence saved: %s", evidence_name)
        return {"ok": True, "id": event["id"], "evidence": evidence_name}


def clean_text(value, limit: int) -> str:
    if not isinstance(value, str):
        return ""
    cleaned = "".join(char for char in value if char in "\t\n\r" or ord(char) >= 32)
    return cleaned.strip()[:limit]


def configure_logging(log_file: Path | None) -> None:
    handlers: list[logging.Handler] = [logging.StreamHandler()]
    if log_file is not None:
        log_file.parent.mkdir(parents=True, exist_ok=True)
        handlers.append(logging.FileHandler(log_file, encoding="utf-8"))
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(message)s",
        handlers=handlers,
    )


class ProctorHandler(BaseHTTPRequestHandler):
    server_version = "LCOJProctor/1.0"

    @property
    def state(self) -> ProctorState:
        return self.server.proctor_state  # type: ignore[attr-defined]

    def _send(self, status: int, body: bytes, content_type: str) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(body)

    def _send_json(self, status: int, payload: dict) -> None:
        body = json.dumps(payload, ensure_ascii=True).encode("utf-8")
        self._send(status, body, "application/json; charset=utf-8")

    def _read_json(self) -> dict:
        raw_length = self.headers.get("Content-Length")
        if raw_length is None:
            raise ValueError("Content-Length is required.")
        try:
            length = int(raw_length)
        except ValueError as error:
            raise ValueError("Content-Length must be an integer.") from error
        maximum = self.state.max_screenshot_bytes * 2 + 65536
        if length < 1 or length > maximum:
            raise ValueError("Request body is empty or exceeds the size limit.")
        try:
            data = json.loads(self.rfile.read(length).decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            raise ValueError("Request body must be valid UTF-8 JSON.") from error
        if not isinstance(data, dict):
            raise ValueError("Request JSON must be an object.")
        return data

    def do_POST(self) -> None:
        route = urlsplit(self.path).path
        if route not in {"/api/heartbeat", "/api/alert"}:
            self._send_json(404, {"ok": False, "error": "not found"})
            return
        try:
            data = self._read_json()
            result = self.state.add_heartbeat(data) if route == "/api/heartbeat" else self.state.add_alert(data)
        except ValueError as error:
            self._send_json(400, {"ok": False, "error": str(error)})
            return
        except OSError as error:
            LOGGER.exception("failed to save request data")
            self._send_json(500, {"ok": False, "error": "server could not save evidence"})
            return
        self._send_json(200, result)

    def do_GET(self) -> None:
        route = urlsplit(self.path).path
        if route == "/":
            body = self._dashboard().encode("utf-8")
            self._send(200, body, "text/html; charset=utf-8")
            return
        if route.startswith("/evidence/"):
            self._send_evidence(route[len("/evidence/"):])
            return
        self._send_json(404, {"ok": False, "error": "not found"})

    def _send_evidence(self, filename: str) -> None:
        if not EVIDENCE_PATTERN.fullmatch(filename):
            self._send_json(404, {"ok": False, "error": "not found"})
            return
        path = self.state.evidence_dir / filename
        try:
            data = path.read_bytes()
        except OSError:
            self._send_json(404, {"ok": False, "error": "not found"})
            return
        self._send(200, data, "image/jpeg")

    def _dashboard(self) -> str:
        now = time.time()
        with self.state.lock:
            heartbeats = [dict(item) for item in self.state.heartbeats.values()]
            alerts = [dict(item) for item in self.state.alerts[:50]]
        heartbeats.sort(key=lambda item: (item["sbd"].casefold(), item["hostname"].casefold()))
        online_count = sum(now - item["last_seen_epoch"] <= self.state.heartbeat_timeout for item in heartbeats)
        machine_rows = []
        for item in heartbeats:
            age = max(0, int(now - item["last_seen_epoch"]))
            online = age <= self.state.heartbeat_timeout
            status = "ONLINE" if online else "OFFLINE"
            status_class = "online" if online else "offline"
            machine_rows.append(
                "<tr><td>" + html.escape(item["sbd"]) + "</td>"
                "<td>" + html.escape(item["hostname"]) + "</td>"
                "<td>" + html.escape(item["ide"]) + "</td>"
                "<td class=\"" + status_class + "\">" + status + "</td>"
                "<td>" + str(age) + " s</td>"
                "<td>" + html.escape(item["last_seen"]) + "</td></tr>"
            )
        if not machine_rows:
            machine_rows.append('<tr><td colspan="6">No heartbeats received.</td></tr>')

        alert_cards = []
        for item in alerts:
            image_html = ""
            if item["evidence"]:
                image_url = "/evidence/" + item["evidence"]
                image_html = '<a href="' + image_url + '"><img src="' + image_url + '" alt="Evidence screenshot"></a>'
            alert_cards.append(
                '<article class="alert-card"><h3>'
                + html.escape(item["type"]) + " - " + html.escape(item["sbd"])
                + "</h3><p><strong>Event time:</strong> " + html.escape(item["timestamp"])
                + "</p><p><strong>Detail:</strong> " + html.escape(item["detail"])
                + "</p><p><strong>Received:</strong> " + html.escape(item["received_at"])
                + "</p>" + image_html + "</article>"
            )
        if not alert_cards:
            alert_cards.append("<p>No alerts received.</p>")

        return """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="refresh" content="3">
<title>LCOJ Proctor Dashboard</title>
<style>
body { font: 15px/1.45 Arial, sans-serif; margin: 24px; background: #f2f5f8; color: #142334; }
h1, h2 { margin: 0 0 12px; }
.summary { margin: 0 0 20px; color: #44566a; }
table { width: 100%; border-collapse: collapse; background: #fff; margin-bottom: 28px; }
th, td { text-align: left; border: 1px solid #d8e0e8; padding: 9px; }
th { background: #24476b; color: #fff; }
.online { color: #177a37; font-weight: bold; }
.offline { color: #b3261e; font-weight: bold; }
.alert-list { display: grid; grid-template-columns: repeat(auto-fit, minmax(280px, 1fr)); gap: 12px; }
.alert-card { background: #fff; border-left: 5px solid #c3362b; padding: 12px; box-shadow: 0 1px 4px #ccd3db; overflow-wrap: anywhere; }
.alert-card h3 { margin: 0; }
.alert-card img { display: block; max-width: 100%; max-height: 300px; object-fit: contain; }
</style>
</head>
<body>
<h1>LCOJ Proctor Dashboard</h1>
<p class="summary">Online: """ + str(online_count) + " / " + str(len(heartbeats)) + " | Offline threshold: """ + str(self.state.heartbeat_timeout) + " seconds</p>\n" + \
            "<h2>Workstations</h2><table><thead><tr><th>SBD</th><th>Hostname</th><th>IDE</th><th>Status</th><th>Heartbeat age</th><th>UTC time</th></tr></thead><tbody>" + \
            "".join(machine_rows) + "</tbody></table><h2>Alerts</h2><div class=\"alert-list\">" + \
            "".join(alert_cards) + "</div></body></html>"

    def log_message(self, format_string: str, *args) -> None:
        message = format_string % args
        LOGGER.info("http client=%s message=%s", self.client_address[0], message.encode("ascii", "backslashreplace").decode("ascii"))


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Lightweight LAN proctor event server.")
    parser.add_argument("--host", default="0.0.0.0", help="bind address")
    parser.add_argument("--port", type=int, default=8891, help="listen port")
    parser.add_argument(
        "--data-dir",
        type=Path,
        default=Path("/var/local/log/cms/proctor_evidence"),
        help="directory for JPEG evidence",
    )
    parser.add_argument(
        "--log-file",
        type=Path,
        default=Path("/var/local/log/cms/proctor-hub.log"),
        help="server log file",
    )
    parser.add_argument("--heartbeat-timeout", type=int, default=12)
    parser.add_argument("--max-screenshot-mib", type=int, default=4)
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    if not 1 <= args.port <= 65535:
        print("ERROR: port must be between 1 and 65535.", file=sys.stderr)
        return 2
    if args.heartbeat_timeout < 1 or args.max_screenshot_mib < 1:
        print("ERROR: timeout and screenshot limit must be positive.", file=sys.stderr)
        return 2
    try:
        configure_logging(args.log_file)
        state = ProctorState(args.data_dir, args.heartbeat_timeout, args.max_screenshot_mib * 1024 * 1024)
        server = ThreadingHTTPServer((args.host, args.port), ProctorHandler)
        server.daemon_threads = True
        server.proctor_state = state  # type: ignore[attr-defined]
    except OSError as error:
        print("ERROR: " + str(error), file=sys.stderr)
        return 1
    LOGGER.info("proctor server listening on %s:%d", args.host, args.port)
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        LOGGER.info("proctor server shutting down")
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
