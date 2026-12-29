#!/usr/bin/env python3
"""Verify the downloaded file and sibling SHA256SUMS. Python 3.9+, stdlib only."""
import argparse
import contextlib
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

HOST = "127.0.0.1"
TOKEN = secrets.token_hex(24)
WINDOWS = os.name == "nt"


@contextlib.contextmanager
def launcher(source, root):
    target = root / source.name
    shutil.copyfile(source, target)
    digest = hashlib.sha256()
    with target.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    manifest = source.with_name("SHA256SUMS").read_text(encoding="utf-8-sig").strip()
    assert manifest.replace("  ./", "  ") == f"{digest.hexdigest()}  {source.name}", "bad SHA256SUMS"
    if sys.platform == "darwin":
        assert target.name in ("pacer-server-macos-arm64.dmg", "pacer-server-macos-x64.dmg")
        subprocess.run(["codesign", "--verify", "--strict", target], check=True)
        mount = root / "mounted"
        mount.mkdir()
        subprocess.run(["hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount, target], check=True)
        try:
            subprocess.run(["codesign", "--verify", "--strict", mount / "pacer-server"], check=True)
            yield mount / "Pacer Server.command", mount / "pacer-server"
        finally:
            subprocess.run(["hdiutil", "detach", mount], check=True)
    else:
        assert target.name == ("pacer-server-windows-x64.exe" if WINDOWS else "pacer-server-linux-x64.run")
        if not WINDOWS:
            target.chmod(0o700)
        yield target, target


def clean_environment(root):
    # Keep the OS runtime but exclude developer paths, loader overrides and user settings.
    keep = {"SYSTEMROOT", "WINDIR", "COMSPEC", "USERPROFILE", "LOCALAPPDATA", "APPDATA",
            "PROGRAMDATA", "PROGRAMFILES", "PROGRAMFILES(X86)", "SYSTEMDRIVE", "PATHEXT", "LANG"}
    env = {k: v for k, v in os.environ.items() if k.upper() in keep}
    if WINDOWS:
        system = os.environ["SystemRoot"]
        env["PATH"] = system + r"\System32;" + system
    else:
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    empty = root / "empty"
    empty.mkdir()
    env.update(HOME=str(root), TEMP=str(root), TMP=str(root), TMPDIR=str(root), PACER_DATA_DIR=str(empty))
    return env


@contextlib.contextmanager
def session(exe, root, env, *args, shutdown_timeout=20):
    flags = subprocess.CREATE_NEW_PROCESS_GROUP if WINDOWS else 0
    log = root / "console.log"
    with log.open("wb") as out, subprocess.Popen(
        [exe, *args], cwd=root, env=env, stdin=subprocess.PIPE, stdout=out,
        stderr=subprocess.STDOUT, creationflags=flags, start_new_session=not WINDOWS
    ) as child:
        def expect(pattern, command=None):
            start = len(log.read_bytes()) if command is not None else 0
            if command is not None:
                child.stdin.write((command + "\n").encode())
                child.stdin.flush()
            deadline = time.monotonic() + 45
            while True:
                text = log.read_bytes()[start:].decode("utf-8", errors="replace")
                found = re.search(pattern, text)
                if found:
                    return found
                assert child.poll() is None, f"launcher exited {child.returncode} waiting for {pattern}"
                assert time.monotonic() < deadline, f"timeout waiting for {pattern}"
                time.sleep(0.05)
        try:
            yield child, expect
            assert child.wait(timeout=shutdown_timeout) == 0, "unclean shutdown"
            if sys.platform == "linux":
                assert not list(root.glob("pacer-server.??????????")), "launcher left extracted files"
        finally:
            if child.poll() is None:
                if WINDOWS:
                    subprocess.run(["taskkill", "/PID", str(child.pid), "/T", "/F"], capture_output=True)
                else:
                    with contextlib.suppress(ProcessLookupError):
                        os.killpg(child.pid, signal.SIGKILL)
                child.kill()
            assert TOKEN.encode() not in log.read_bytes(), "token in output"


def api(port, path, status=200, token=TOKEN, method="GET"):
    client = http.client.HTTPConnection(HOST, port, timeout=8)
    try:
        headers = {"Authorization": "Bearer " + token} if token else {}
        client.request(method, "/v1/" + path, headers=headers)
        with client.getresponse() as response:
            assert response.status == status, (path.split("?")[0], response.status, status)
            if path == "stream" and status == 200:
                assert response.getheader("Content-Type").startswith("text/event-stream")
                assert response.readline().startswith(b"event: ")
                raw = response.readline().removeprefix(b"data: ")
            else:
                raw = response.read()
            assert TOKEN.encode() not in raw, "token in response"
            result = json.loads(raw)
            assert result["ok"] == (status == 200)
            return result.get("data")
    finally:
        client.close()


def closed(port):
    with socket.socket() as probe:
        probe.settimeout(3)
        assert probe.connect_ex((HOST, port)) != 0, "listener survived shutdown"


def verify(manager, server, root):
    if WINDOWS:
        # A service runner may lack a console. Create one before launching the
        # isolated process group so CTRL_BREAK reaches the launcher and child.
        import ctypes
        kernel = ctypes.windll.kernel32
        if not kernel.GetConsoleCP():
            assert kernel.AllocConsole(), "cannot allocate test console"
    env = clean_environment(root)
    config = root / "test config.json"
    config.write_text('{"port":0,"demo":true}', encoding="utf-8")
    with session(manager, root, env) as (child, expect):
        expect(r"stopped http://127\.0\.0\.1:18420 mode=live auth=off external=off")
        expect("/v1/health", "docs")
        expect("openapi: 3.1.0", "openapi")
        expect("Invalid host", "host invalid")
        expect("no arguments", "start --demo")
        expect("OK", "config " + str(config))
        expect("OK", "host 0.0.0.0")
        expect("requires a bearer token", "start")
        expect("OK", "external on")
        expect("requires a bearer token", "start")
        expect("OK", "external off")
        expect("Bearer token", "token")
        expect("OK", TOKEN)
        expect("explicit opt-in", "start")
        expect("OK", "external on")
        expect(r"stopped http://0\.0\.0\.0:0 mode=demo auth=on external=on", "status")
        expect("OK", "external off")
        expect("explicit opt-in", "start")
        expect("OK", "host 127.0.0.1")
        with socket.socket() as busy:
            busy.bind((HOST, 0))
            busy.listen()
            expect("OK", f"port {busy.getsockname()[1]}")
            expect("in use", "start")
        expect("OK", "port 0")
        port = int(expect(r"running http://127\.0\.0\.1:(\d+) mode=demo auth=on external=off", "start")[1])
        expect(f"running http://127.0.0.1:{port} mode=demo", "status")
        expect("Stop first", "mode live")
        for path in ("health", "stream", "config/reload"):
            method = "POST" if path.endswith("reload") else "GET"
            api(port, path, 401, None, method)
            api(port, path + "?access_token=" + TOKEN, 401, None, method)
        assert api(port, "health")["mode"] == "demo"
        assert api(port, "activities")["activities"]
        assert api(port, "config")["authToken"] == "********"
        api(port, "applications/open", 501, method="POST")
        api(port, "stream")
        with socket.create_connection((HOST, port), timeout=8) as idle:
            idle.sendall(b"GET /")
            expect("stopped ", "stop")
            with contextlib.suppress(ConnectionResetError):
                assert not idle.recv(1), "partial request survived stop"
        closed(port)
        expect("OK", "mode live")
        port = int(expect(r"running http://127\.0\.0\.1:(\d+) mode=live auth=on", "start")[1])
        assert api(port, "config/reload", method="POST")["mode"] == "live"
        for path in ("activities", "quotas", "history", "grok/board"):
            assert not api(port, path)["available"], "fixture fallback in live mode"
        expect("Goodbye", "exit")
    closed(port)
    print("PASS manager, docs, errors, authentication, demo, stop, live restart and exit")

    linux = sys.platform == "linux"
    signals = (signal.SIGTERM, signal.SIGINT) if linux else (signal.SIGTERM,)
    if WINDOWS:
        signals = (signal.CTRL_BREAK_EVENT,)
    for sig in signals:
        for state in (("token", "idle", "running") if linux else ("token",)):
            args = ("--demo", "--port", "0") if state == "running" else ()
            with session(server, root, env, "--manage", *args, shutdown_timeout=2 if linux else 20) as (child, expect):
                expect("pacer> ")
                if state == "token":
                    expect("Bearer token", "token")
                elif state == "running":
                    port = int(expect(r"running http://127\.0\.0\.1:(\d+)", "start")[1])
                child.send_signal(sig)
            if state == "running":
                closed(port)
            print("PASS manager", state, sig)

    with session(server, root, env, "--manage", "--demo", "--port", "0") as (child, expect):
        expect(r"stopped http://127\.0\.0\.1:0 mode=demo")
        port = int(expect(r"running http://127\.0\.0\.1:(\d+)", "start")[1])
        child.stdin.close()
    closed(port)
    print("PASS explicit --manage and EOF shutdown")

    with session(server, root, env, "--headless", "--demo", "--port", "0") as (child, expect):
        port = int(expect(r"pacer-server listening on http://127\.0\.0\.1:(\d+) mode=demo")[1])
        child.stdin.close()
        assert api(port, "meta", token=None)["bind"] == f"{HOST}:{port}"
        assert api(port, "health", token=None)["mode"] == "demo"
        child.send_signal(signal.CTRL_BREAK_EVENT if WINDOWS else signal.SIGTERM)
    closed(port)
    assert not list((root / "empty").iterdir()), "unexpected writes to data directory"
    print("PASS background headless CLI, API and graceful signal shutdown")


if __name__ == "__main__":
    if not __debug__:
        sys.exit("Run without -O to enable acceptance checks")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="pacer QA ") as directory:
        folder = Path(directory).resolve()
        with launcher(args.file.resolve(), folder) as binaries:
            verify(*binaries, folder)
