# Headless server examples

Start the daemon on the default loopback port:

```bash
swift build --product pacer-server
.build/debug/pacer-server --host 127.0.0.1 --port 18420 --demo
```

On Linux the debug binary is under `.build/out/Products/Debug-linux-x86_64/pacer-server`.

Change the port or enable a token:

```bash
PACER_PORT=19000 PACER_AUTH_TOKEN=replace-me \
  pacer-server --config config.example.json --port 19000 --auth-token replace-me
```

`--demo` serves labeled sample tasks and quotas from `DemoScenario`. It never reads real homes.

`--sample` writes a sanitized Codex/Grok home and runs the original Core parsers. Use that mode to watch SSE events after editing the sample files.

Live mode never substitutes demo data. Missing homes return `available: false`.

Clients:

- `examples/curl/demo.sh`
- `examples/python/client.py`
- `examples/node/client.mjs`
- `examples/powershell/client.ps1`
- `examples/plugin/attention_watch.py`
