# Pacer headless server API

`pacer-server` is a passive, read-only daemon. It reuses `PacerCore` parsers and
never starts tasks, answers approvals, or returns prompts, replies, or credentials.

See [headless-architecture.md](headless-architecture.md) for module boundaries.
The machine-readable contract is [`openapi.yaml`](../openapi.yaml).

## Architecture

```
Plugins / scripts / desktop shells
              |
     HTTP/1.1 REST + SSE
              |
         pacer-server
              |
        PacerHeadless
              |
          PacerCore
```

A process on a remote Linux host can only read files that exist on that host or
in a mounted/synchronized directory. It cannot see a laptop's `~/.codex` or
`~/.grokbot` unless those directories are copied there.

## Start

```bash
bash scripts/build-server.sh
./output/server/linux-x86_64/pacer-server --demo
```

The server defaults to `127.0.0.1:18420`. It accepts IPv4 literals and maps
`localhost` to `127.0.0.1`. Use port 0 to have the OS assign a free port.
Read the actual address from the startup line or `/v1/meta`.

### Authentication and remote clients

Use a strong, randomly generated token in `PACER_AUTH_TOKEN` or a protected
config file. CLI arguments may be visible in process listings. A configured
token protects every REST and SSE endpoint, including health and reload.
Send `Authorization: Bearer <token>` on each request. URL query tokens are
ignored and may leak via logs or browser history. For browser streams use
a streaming fetch client that can set headers. OPTIONS preflights return 204
without data. Allow only trusted browser origins in `corsOrigins`.

**Remote access must use trusted TLS.** The daemon speaks plain HTTP. Keep
it on loopback behind a TLS reverse proxy, require authentication at the
proxy and forward the bearer header over the local connection. Prevent
direct access to the HTTP port, disable proxy buffering for SSE, and exclude
authorization headers from access logs. A token alone does not encrypt traffic.

### Configuration

| Flag | Meaning |
| --- | --- |
| `--host` | Bind address. Non-loopback requires a token or the process exits 2. |
| `--port` | TCP port. |
| `--config` | JSON file. See `config.example.json`. |
| `--auth-token` | Bearer token. Also `PACER_AUTH_TOKEN`. |
| `--providers` | Comma-separated provider IDs. |
| `--enable-diagnostics` | Allow `GET /v1/diagnostics/codex`. |
| `--data-dir` | Root that contains `.codex`, `.grokbot`, and `quota/`. |
| `--log-level` | `debug`, `info`, or `error`. |
| `--demo` | `DemoScenario` samples only. |
| `--sample` | Parse generated fixtures in a fresh subdirectory of the data or temp directory. Clean up on graceful shutdown. |

Environment overrides include `PACER_CONFIG`, `PACER_HOST`, `PACER_PORT`, `PACER_AUTH_TOKEN`,
`PACER_PROVIDERS`, `PACER_ENABLE_DIAGNOSTICS`, `PACER_DATA_DIR`,
`PACER_LOG_LEVEL`, `PACER_DEMO`, `PACER_SAMPLE`, `PACER_CORS_ORIGINS`.

CLI values take precedence over environment variables, then JSON, then
defaults. Reload reuses the original file and startup overrides. Only
`enableDiagnostics` and `pollInterval` (0.2 to 86400 seconds) can change.
A change to the effective token, listener, origins, mode, providers, paths
or logging requires a restart. Reload returns 400 on failure, keeping the
old configuration and authenticated streams intact. Without a file it is
a no-op. Restart to rotate a token and end existing streams.

Live mode never falls back to demo data. Missing sources return
`available: false`. Activity IDs are opaque. Live activity titles, models,
reasoning settings and host labels are omitted or generalized. History
uses a generic title. Live Grok records expose status and timestamps with
a generic name, empty role and empty task text.

## Envelope

Success: `{"ok":true,"data":...}`
Failure: `{"ok":false,"error":{"code":"...","message":"...","details":{}}}`

## Endpoints

- `GET /v1/health`
- `GET /v1/meta`
- `GET /v1/providers`
- `GET /v1/activities?provider=&status=`
- `GET /v1/activities/{id}`
- `GET /v1/stream` SSE (`activity.changed`, `attention.needed`, `quota.changed`, `grok.changed`, `heartbeat`)
- `GET /v1/quotas`
- `GET /v1/history?provider=&limit=&since=&until=`
- `GET /v1/grok/board`
- `GET /v1/diagnostics/codex` (403 unless enabled)
- `GET /v1/config` (token redacted)
- `POST /v1/config/reload`
- `POST /v1/applications/open` → 501
- `POST /v1/notifications` → 501

Send requests without bodies. The history limit defaults to 50 and accepts
1 through 512. The optional `since` and `until` timestamps select overlapping
runs from the bounded scan. Malformed filters return 400.

Each SSE stream starts with current snapshots and a heartbeat. Each `data`
line contains a JSON envelope. Expect heartbeats every poll and reconnect
for fresh snapshots after disconnect. The server accepts up to 32 clients,
including at most 16 streams (503 when full). Headers are capped at 64 KiB.
A header read and each response or frame write have five-second deadlines.
A stalled stream disconnects if its queue exceeds 16 events or 2 MiB.
Use SIGINT or SIGTERM on Unix, or Ctrl+C or Ctrl+Break in a Windows console,
to drain connections and stop monitoring.

## Clients

See [`examples/`](../examples/README.md). Every example uses the paths and
envelope above.

```bash
curl -s http://127.0.0.1:18420/v1/health
python3 examples/python/client.py
node examples/node/client.mjs
python3 examples/plugin/attention_watch.py --once
```

## Hosting

- macOS: `packaging/launchd/com.codexpacer.server.plist`
- Linux: `packaging/systemd/pacer-server.service`
- Windows: `packaging/windows/start-pacer-server.ps1`

## Release builds and runtime files

Run `bash scripts/build-server.sh` on Linux or macOS. On Windows x64 run
`./scripts/windows/setup-swift.ps1` followed by `./scripts/build-server.ps1`
in PowerShell. Packages are under `output/server/<platform>-<architecture>/`.

Keep the entire package together. Verify from inside the directory with
`sha256sum -c SHA256SUMS` on Linux or `shasum -a 256 -c SHA256SUMS` on macOS.
On Windows compare each relative path in the manifest using
`Get-FileHash -Algorithm SHA256`. After extracting a Unix CI artifact, use
`chmod +x pacer-server` if the executable bit was lost.

| Platform | Runtime |
| --- | --- |
| Linux x64 | Ubuntu 24.04-compatible system libraries including `libsqlite3-0`, matching Swift 6.4.2 shared libraries and the packaged Core `.resources` directory. Check `ldd ./pacer-server` and add the toolchain's `usr/lib/swift/linux` to `LD_LIBRARY_PATH` if needed. |
| macOS arm64 or x64 | macOS 14 or newer with system Swift and SQLite. Keep the Core `.bundle` alongside the executable. |
| Windows x64 | Windows 10 build 19041 or newer with system `winsqlite3`, the Visual C++ runtime, the packaged Swift DLLs and Core `.resources` directory. |
