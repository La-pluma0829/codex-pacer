# Headless server examples

Start an isolated demo on loopback from the repository root.

```bash
swift build --product pacer-server
"$(swift build --show-bin-path)/pacer-server" --demo
```

Clients default to `http://127.0.0.1:18420` and read `PACER_AUTH_TOKEN`
from their environment. Set that variable in both server and client sessions
to require authentication. Use a separate token for testing. Never include
tokens in URLs. Use a trusted HTTPS endpoint for remote access as described
in the [deployment guide](../docs/server-api.md#authentication-and-remote-clients).

```bash
bash examples/curl/demo.sh
python3 examples/python/client.py
node examples/node/client.mjs
python3 examples/plugin/attention_watch.py --once
```

Use Node.js 18 or newer. Omit `--once` for continuous polling. Each client
accepts the base URL as its first argument. In PowerShell run

```powershell
./examples/powershell/client.ps1 -Base http://127.0.0.1:18420
```

`--demo` uses synthetic tasks and quotas. `--sample` creates an isolated
fixture directory under `--data-dir` or the temporary directory, runs Core
parsers and removes the fixtures on graceful shutdown. Live mode reads
local sources and reports missing data as `available: false`.
