#!/usr/bin/env python3
"""Exercise a packaged pacer-server over loopback using only synthetic homes."""
import concurrent.futures
import contextlib
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import signal
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote

HOST = "127.0.0.1"
ENV = {k: v for k, v in os.environ.items() if not k.upper().startswith("PACER_")}
TOKEN = secrets.token_hex(24)
CANARY = "private-" + secrets.token_hex(12)
WINDOWS = os.name == "nt"


def check_safe(data):
    assert TOKEN.encode() not in data and CANARY.encode() not in data, "unsanitized output"


@contextlib.contextmanager
def server(binary, folder, *args, interrupt=False):
    output = folder / "startup.log"
    errors = folder / "errors.log"
    flags = subprocess.CREATE_NEW_PROCESS_GROUP if WINDOWS else 0
    with output.open("wb") as out, errors.open("wb") as err:
        process = subprocess.Popen([binary, "--port", "0", *args], env=ENV, stdout=out, stderr=err,
                                   creationflags=flags)
        try:
            deadline = time.monotonic() + 20
            while time.monotonic() < deadline:
                assert process.poll() is None, "server exited during startup"
                match = re.search(rb"http://[0-9.]+:(\d+)\b", output.read_bytes())
                if match:
                    break
                time.sleep(0.05)
            else:
                raise AssertionError("startup timeout")
            port = int(match[1])
            yield port, process.pid
            assert process.poll() is None, "unexpected server exit"
            if WINDOWS:
                try:
                    process.send_signal(signal.CTRL_BREAK_EVENT)
                except OSError:
                    # A Windows service runner may have no shared console.
                    print("No Windows console, skipping CTRL_BREAK exit check")
                    return
            else:
                process.send_signal(signal.SIGINT if interrupt else signal.SIGTERM)
            assert process.wait(timeout=10) == 0, "unclean exit"
            with socket.socket() as probe:
                probe.settimeout(2)
                assert probe.connect_ex((HOST, port)) != 0, "listener survived shutdown"
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)
            check_safe(errors.read_bytes() + output.read_bytes())


def request(port, path, code=200, method="GET", token=TOKEN):
    connection = http.client.HTTPConnection(HOST, port, timeout=8)
    headers = {"Authorization": "Bearer " + token} if token else {}
    try:
        connection.request(method, "/v1/" + path, headers=headers)
        with connection.getresponse() as response:
            assert response.status == code, (method, path.split("?")[0], response.status, code)
            if code == 204:
                return
            assert response.getheader("Content-Type").startswith("application/json")
            raw = response.read()
            check_safe(raw)
            envelope = json.loads(raw)
            assert envelope["ok"] == (code == 200)
            if code == 200:
                return envelope["data"]
            assert envelope["error"]["code"]
    finally:
        connection.close()


@contextlib.contextmanager
def stream(port):
    client = http.client.HTTPConnection(HOST, port, timeout=8)
    try:
        client.request("GET", "/v1/stream", headers={"Authorization": "Bearer " + TOKEN})
        response = client.getresponse()
        assert response.status == 200 and response.getheader("Content-Type").startswith("text/event-stream")
        with response:
            yield response
    finally:
        client.close()


def heartbeat(response, mode):
    for _ in range(32):
        event = response.readline()
        data = response.readline()
        check_safe(data)
        assert event.startswith(b"event: ") and data.startswith(b"data: ")
        assert response.readline().strip() == b""
        envelope = json.loads(data[6:])
        assert envelope["ok"]
        if event.strip() == b"event: heartbeat":
            assert envelope["data"]["mode"] == mode
            return
    raise AssertionError("missing heartbeat")


def malformed(port):
    for header in (b"bad request", b"GET /%GG HTTP/1.1", b"GET / HTTP/1.1\r\nX: \xff",
                   b"GET / HTTP/1.1\r\nContent-Length: -1", b"GET / HTTP/1.1\r\nTransfer-Encoding: chunked",
                   b"GET / HTTP/1.1\r\nAuthorization: Bearer a\r\nauthorization: Bearer b",
                   b"GET / HTTP/1.1\r\nX: " + b"x" * 65536):
        with socket.create_connection((HOST, port), timeout=8) as peer:
            try:
                peer.sendall(header + b"\r\nHost: localhost\r\n\r\n")
                with peer.makefile("rb") as reader:
                    assert reader.readline().startswith(b"HTTP/1.1 400 ")
            except ConnectionResetError:
                # Closing a socket with unread bytes can reset an oversized request.
                if len(header) < 65536:
                    raise
    with socket.create_connection((HOST, port), timeout=9) as idle:
        idle.sendall(b"GET /")
        request(port, "health")
        try:
            assert not idle.recv(1), "partial request was not dropped"
        except ConnectionResetError:
            pass


def demo(port, file):
    for path in ("health", "stream", "config", "config/reload"):
        method = "POST" if path.endswith("reload") else "GET"
        for token in (None, "wrong"):
            request(port, path, 401, method, token)
        request(port, path + "?access_token=" + TOKEN, 401, method, None)
    request(port, "stream", 204, "OPTIONS", None)
    request(port, "stream", 405, "POST")
    assert request(port, "health")["mode"] == "demo"
    assert request(port, "meta")["bind"] == f"0.0.0.0:{port}"
    assert len(request(port, "providers")) == 6
    snapshot = request(port, "activities?provider=codex")
    assert snapshot["available"]
    activity = snapshot["activities"][0]
    assert request(port, "activities/" + quote(activity["id"], safe=""))["id"] == activity["id"]
    request(port, "activities/" + CANARY, 404)
    assert request(port, "quotas")["available"]
    assert request(port, "history?provider=deepseek&limit=1")["runs"]
    assert not request(port, "history?until=2001-01-01T00:00:00.000Z")["runs"]
    request(port, "history?limit=bad", 400)
    request(port, "history?since=bad", 400)
    assert request(port, "grok/board")["bots"]
    request(port, "diagnostics/codex", 403)
    for path in ("applications/open", "notifications"):
        request(port, path, 501, "POST")
    with stream(port) as events:
        heartbeat(events, "demo")
        file.write_text('{"authToken":"","enableDiagnostics":true,"pollInterval":0.2}', encoding="utf-8")
        request(port, "config/reload", 200, "POST")
        assert request(port, "diagnostics/codex")["enabled"]
        config = request(port, "config")
        assert config["authEnabled"] and config["host"] == "0.0.0.0" and config["demo"]
        assert config["authToken"] == "********"
        file.write_text("{", encoding="utf-8")
        request(port, "config/reload", 400, "POST")
        request(port, "health", 401, token=None)
        heartbeat(events, "demo")
    malformed(port)
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        list(pool.map(lambda _: request(port, "health"), range(160)))
    # A stalled consumer must not block REST. The 17th stream cannot starve it either.
    with contextlib.ExitStack() as clients:
        reader = clients.enter_context(stream(port))
        for _ in range(15):
            clients.enter_context(stream(port))
        for _ in range(4):
            heartbeat(reader, "demo")
        request(port, "stream", 503)
        request(port, "health")
    time.sleep(1)
    for _ in range(10):
        for _ in range(10):
            with stream(port) as events:
                heartbeat(events, "demo")
        time.sleep(0.5)  # Disconnect detection polls every 250 ms.


def slow_reader(binary, folder):
    """Linux exposes the exact socket lifetime even with queued bytes on the peer."""
    home = folder / "backpressure"
    quota = home / "quota"
    quota.mkdir(parents=True)
    file = folder / "slow.json"
    file.write_text(json.dumps({"authToken": TOKEN, "pollInterval": 0.2}), encoding="utf-8")
    with server(binary, folder, "--config", file, "--data-dir", home) as (port, pid):
        def sockets():
            result = set()
            for fd in Path(f"/proc/{pid}/fd").iterdir():
                try:
                    target = os.readlink(fd)
                except FileNotFoundError:
                    continue
                if target.startswith("socket:"):
                    result.add(target)
            return result

        initial = sockets()
        with socket.socket() as stalled:
            stalled.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1024)
            stalled.settimeout(8)
            stalled.connect((HOST, port))
            stalled.sendall(f"GET /v1/stream HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {TOKEN}\r\n\r\n".encode())
            with stalled.makefile("rb") as reader:
                assert reader.readline().startswith(b"HTTP/1.1 200 ")
                accepted = sockets() - initial
                assert len(accepted) == 1
                # Leave the stream unread while pushing more than a TCP send buffer.
                for percent in range(60):
                    raw = json.dumps({"windows": [{"usedPercent": percent}] * 6000})
                    (quota / "next").write_text(raw, encoding="utf-8")
                    (quota / "next").replace(quota / "codex.json")
                    time.sleep(0.3)
                    if not sockets() & accepted:
                        break
                    if percent % 5 == 0:
                        request(port, "health")
                else:
                    raise AssertionError("slow stream did not release its descriptor")
        request(port, "health")


def main(binary, folder):
    for host in ("0.0.0.0", "not-an-address"):
        auth = [] if host == "0.0.0.0" else ["--auth-token", TOKEN]
        result = subprocess.run([binary, "--demo", "--host", host, "--port", "0", *auth], env=ENV,
                                timeout=10, capture_output=True)
        assert result.returncode in ((2,) if not auth else (1, 2))
        check_safe(result.stdout + result.stderr)
    file = folder / "config.json"
    file.write_text('{"pollInterval":60}', encoding="utf-8")
    with contextlib.ExitStack() as clients:
        with server(binary, folder, "--demo", "--host", "0.0.0.0", "--auth-token", TOKEN, "--config", file) as (port, _):
            demo(port, file)
            partial = clients.enter_context(socket.create_connection((HOST, port), timeout=8))
            partial.sendall(b"GET /")
            clients.enter_context(stream(port))
    home = folder / "empty"
    home.mkdir()
    file.write_text(json.dumps({"authToken": TOKEN}), encoding="utf-8")
    with server(binary, folder, "--data-dir", home, "--config", file, interrupt=True) as (port, _):
        assert request(port, "health")["mode"] == "live"
        for path in ("activities", "history", "quotas", "grok/board"):
            assert not request(port, path)["available"]
        with stream(port) as events:
            for changes in ({}, {"authToken": TOKEN, "demo": True}, {"authToken": TOKEN, "host": "0.0.0.0"}):
                file.write_text(json.dumps(changes), encoding="utf-8")
                request(port, "config/reload", 400, "POST")
                request(port, "health", 401, token=None)
                assert request(port, "health")["mode"] == "live"
            heartbeat(events, "live")
            # A live source can appear after startup. Check both REST and stream projection.
            board = home / ".grokbot" / "pacer-status.json"
            board.parent.mkdir()
            payload = {"bots": [{"id": CANARY, "name": CANARY, "role": CANARY,
                                 "currentTask": CANARY, "status": "active"}]}
            board.write_text(json.dumps(payload), encoding="utf-8")
            for _ in range(5):
                heartbeat(events, "live")
                if request(port, "grok/board")["bots"]:
                    break
            else:
                raise AssertionError("late live source not collected")
            heartbeat(events, "live")
            assert json.loads(board.read_text(encoding="utf-8")) == payload
            board.unlink()
            board.parent.rmdir()
    assert not list(home.iterdir())
    with server(binary, folder, "--data-dir", home, "--sample") as (port, _):
        assert request(port, "health", token=None)["mode"] == "sample"
        assert request(port, "grok/board", token=None)["available"]
    if not WINDOWS:
        assert not list(home.iterdir()), "sample files left after shutdown"
    if sys.platform == "linux":
        slow_reader(binary, folder)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        main(Path(sys.argv[1]).resolve(), Path(directory))
    print("Network acceptance passed")
