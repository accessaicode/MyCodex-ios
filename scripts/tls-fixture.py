#!/usr/bin/env python3
"""Isolated loopback HTTPS fixtures. Certificates/private keys exist only in a temporary directory.

Run from the repository root:
  python3 scripts/tls-fixture.py --metadata artifacts/validation/tls-fixture.json
Pass the JSON file's contents to MYCODEX_TLS_FIXTURE_JSON in the test process.
Requires OpenSSL with `req -not_before/-not_after` (the project's OpenSSL 4.1 supports these).
"""

import argparse
import base64
import datetime
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import ssl
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def certificate(openssl, directory, name, starts, ends):
    key = directory / (name + ".key")
    cert = directory / (name + ".crt")
    # Output is suppressed: openssl's only artifacts are fresh fixture keys and public certificates.
    subprocess.run([
        openssl, "req", "-x509", "-newkey", "rsa:2048", "-noenc", "-sha256",
        "-keyout", str(key), "-out", str(cert), "-subj", "/CN=localhost",
        "-not_before", starts.strftime("%Y%m%d%H%M%SZ"),
        "-not_after", ends.strftime("%Y%m%d%H%M%SZ"),
        "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1",
        "-addext", "basicConstraints=critical,CA:FALSE",
        "-addext", "keyUsage=critical,digitalSignature,keyEncipherment",
        "-addext", "extendedKeyUsage=serverAuth",
    ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    os.chmod(key, 0o600)
    der = ssl.PEM_cert_to_DER_cert(cert.read_text())
    return cert, key, hashlib.sha256(der).hexdigest()


class State:
    def __init__(self):
        self.lock = threading.Lock()
        self.target_origin = None
        self.target_requests = 0
        self.target_authorizations = 0
        self.redirect_requests = 0
        self.websocket_upgrades = 0
        self.websocket_pings = 0


def handler(state, target=False):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def respond(self, code, payload, location=None):
            encoded = json.dumps(payload).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(encoded)))
            if location:
                self.send_header("Location", location)
            self.end_headers()
            self.wfile.write(encoded)

        def do_GET(self):
            if target:
                with state.lock:
                    state.target_requests += 1
                    state.target_authorizations += int(self.headers.get("Authorization") is not None)
                self.respond(200, {"captured": True})
            elif self.path == "/v1/probe":
                self.respond(200, {"fixture": "mycodex-loopback", "ok": True})
            elif self.path.startswith("/v1/ws?"):
                self.websocket()
            elif self.path == "/v1/redirect":
                with state.lock:
                    state.redirect_requests += 1
                self.respond(302, {"fixture": "redirect"}, state.target_origin + "/v1/capture")
            elif self.path == "/v1/stats":
                with state.lock:
                    result = {"targetRequests": state.target_requests,
                              "targetAuthorizations": state.target_authorizations,
                              "redirectRequests": state.redirect_requests,
                              "webSocketUpgrades": state.websocket_upgrades,
                              "webSocketPings": state.websocket_pings}
                self.respond(200, result)
            else:
                self.respond(404, {"code": "fixture_not_found"})

        def websocket(self):
            # Only this loopback fixture recognizes this synthetic test credential.
            # This implements small, masked RFC6455 frames, never MyCodex auth or E2E.
            key = self.headers.get("Sec-WebSocket-Key", "")
            try:
                valid_key = len(base64.b64decode(key, validate=True)) == 16
            except ValueError:
                valid_key = False
            if (not valid_key or self.headers.get("Upgrade", "").lower() != "websocket"
                    or self.headers.get("Sec-WebSocket-Version") != "13"
                    or self.headers.get("Authorization") != "Bearer synthetic-tls-test-only"):
                self.respond(400, {"code": "fixture_invalid_upgrade"})
                return
            accept = base64.b64encode(hashlib.sha1(
                (key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")
            ).digest()).decode("ascii")
            self.send_response(101)
            self.send_header("Upgrade", "websocket")
            self.send_header("Connection", "Upgrade")
            self.send_header("Sec-WebSocket-Accept", accept)
            self.end_headers()
            self.wfile.flush()
            self.close_connection = True
            self.connection.settimeout(10)
            with state.lock:
                state.websocket_upgrades += 1
            try:
                while True:
                    header = self.rfile.read(2)
                    if len(header) != 2:
                        return
                    opcode = header[0] & 15
                    length = header[1] & 127
                    if header[0] & 0xf0 != 0x80 or not header[1] & 0x80 or length > 125:
                        return
                    mask = self.rfile.read(4)
                    encoded = self.rfile.read(length)
                    if len(mask) != 4 or len(encoded) != length:
                        return
                    payload = bytes(value ^ mask[index % 4] for index, value in enumerate(encoded))
                    if opcode not in (1, 8, 9):
                        return
                    if opcode == 9:
                        with state.lock:
                            state.websocket_pings += 1
                    self.wfile.write(bytes([0x80 | (10 if opcode == 9 else opcode), len(payload)]) + payload)
                    self.wfile.flush()
                    if opcode == 8:
                        return
            except (OSError, ValueError):
                return

        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            if length < 0 or length > 1024:
                self.respond(413, {"code": "fixture_too_large"})
                self.close_connection = True
                return
            self.rfile.read(length)
            if not target and self.path == "/v1/reset":
                with state.lock:
                    state.target_requests = 0
                    state.target_authorizations = 0
                    state.redirect_requests = 0
                    state.websocket_upgrades = 0
                    state.websocket_pings = 0
                self.respond(200, {"reset": True})
            else:
                self.respond(404, {"code": "fixture_not_found"})

    return Handler


def server(cert, key, request_handler):
    instance = ThreadingHTTPServer(("127.0.0.1", 0), request_handler)
    instance.daemon_threads = True
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(str(cert), str(key))
    instance.socket = context.wrap_socket(instance.socket, server_side=True)
    thread = threading.Thread(target=instance.serve_forever, daemon=True)
    thread.start()
    return instance, "https://127.0.0.1:" + str(instance.server_port)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--metadata", required=True, type=Path)
    args = parser.parse_args()
    openssl = shutil.which("openssl")
    if openssl is None:
        raise SystemExit("OpenSSL is required for temporary fixture certificates.")
    help_text = subprocess.run([openssl, "req", "-help"], capture_output=True, text=True, check=True)
    if "-not_before" not in help_text.stdout + help_text.stderr:
        raise SystemExit("This fixture needs openssl req -not_before/-not_after support.")
    stop = threading.Event()
    for signum in (signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, lambda _signum, _frame: stop.set())
    state = State()
    instances = []
    with tempfile.TemporaryDirectory(prefix="mycodex-tls-") as temporary:
        directory = Path(temporary)
        now = datetime.datetime.now(datetime.timezone.utc)
        valid = certificate(openssl, directory, "valid", now - datetime.timedelta(minutes=5), now + datetime.timedelta(days=1))
        expired = certificate(openssl, directory, "expired", now - datetime.timedelta(days=2), now - datetime.timedelta(days=1))
        future = certificate(openssl, directory, "future", now + datetime.timedelta(days=1), now + datetime.timedelta(days=2))
        try:
            target, target_origin = server(valid[0], valid[1], handler(state, target=True))
            instances.append(target)
            state.target_origin = target_origin
            primary, origin = server(valid[0], valid[1], handler(state))
            instances.append(primary)
            old, expired_origin = server(expired[0], expired[1], handler(state))
            instances.append(old)
            upcoming, future_origin = server(future[0], future[1], handler(state))
            instances.append(upcoming)
            metadata = {"schemaVersion": 1, "origin": origin, "pinHex": valid[2],
                        "expiredOrigin": expired_origin, "expiredPinHex": expired[2],
                        "futureOrigin": future_origin, "futurePinHex": future[2]}
            args.metadata.parent.mkdir(parents=True, exist_ok=True)
            args.metadata.write_text(json.dumps(metadata) + "\n")
            print(json.dumps({"ready": True, "metadata": str(args.metadata)}), flush=True)
            stop.wait()
        finally:
            for instance in instances:
                instance.shutdown()
                instance.server_close()


if __name__ == "__main__":
    main()
