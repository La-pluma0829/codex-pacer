#!/usr/bin/env python3
"""Exercise the real .run wrapper with a blocking Bash payload, without Swift."""
import os
from pathlib import Path
import select
import signal
import subprocess
import tempfile

launcher = Path(__file__).resolve().parents[1] / "packaging/linux/launcher.sh"
with tempfile.TemporaryDirectory(prefix="pacer launcher ") as directory:
    root = Path(directory)
    payload = root / "pacer-server"
    payload.write_text("""#!/bin/bash
set -eu
[[ $1 == --manage ]]
trap 'echo TERM; exit 0' TERM
trap 'echo INT; exit 0' INT
read -r command
[[ $command == token ]]
echo "$$"
read -r secret
exit 1
""")
    payload.chmod(0o700)
    package = root / "test.run"
    header = launcher.read_bytes()
    with package.open("wb") as out:
        out.write(header.replace(b"@PAYLOAD_LINE@", str(header.count(b"\n") + 1).encode()))
        out.flush()
        subprocess.run(["tar", "-czf", "-", "-C", root, payload.name], stdout=out, check=True)
    package.chmod(0o700)

    for sig in (signal.SIGTERM, signal.SIGINT):
        with subprocess.Popen([package, "--manage"], env=dict(os.environ, TMPDIR=directory),
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, start_new_session=True) as wrapper:
            try:
                wrapper.stdin.write(b"token\n")
                wrapper.stdin.flush()
                assert select.select([wrapper.stdout], [], [], 3)[0], "no token prompt"
                pid = int(wrapper.stdout.readline())
                assert list(root.glob("pacer-server.*")), "missing extraction"
                wrapper.send_signal(sig)
                assert wrapper.wait(timeout=2) == 0
                assert not Path(f"/proc/{pid}").exists(), "child survived"
                assert wrapper.stdout.readline().strip() == sig.name[3:].encode()
                assert not list(root.glob("pacer-server.*")), "extraction survived"
                print("PASS", sig.name)
            finally:
                if wrapper.poll() is None:
                    os.killpg(wrapper.pid, signal.SIGKILL)
