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

Download the **Headless server** Actions artifact for your OS and CPU. Extract
the artifact ZIP and check the single launch file against the adjacent
`SHA256SUMS` before running it. Linux and Windows unpack temporarily. Keep the
Mac image mounted until you exit.

| File | Open the manager | System requirements |
| --- | --- | --- |
| `pacer-server-linux-x64.run` | `sha256sum -c SHA256SUMS`, then `chmod +x pacer-server-linux-x64.run` and `./pacer-server-linux-x64.run` | Ubuntu 24.04 x64, glibc, Bash, GNU coreutils (including `env --default-signal`), tar, gzip, SQLite, libstdc++, libatomic, libcurl, libxml2 and zlib. Swift shared libraries are included. Use a writable, executable `TMPDIR`. |
| `pacer-server-macos-arm64.dmg` (Apple silicon) or `pacer-server-macos-x64.dmg` (Intel) | `shasum -a 256 -c SHA256SUMS`, then open the image and double-click **Pacer Server.command** | macOS with system Swift, SQLite and Terminal. CI uses ad hoc signing without notarization. Gatekeeper may block opening. |
| `pacer-server-windows-x64.exe` | Compare `Get-FileHash .\pacer-server-windows-x64.exe -Algorithm SHA256` with the manifest, then double-click the EXE | Windows x64 with .NET Framework 4.8, Visual C++ x64 runtime, system WinSQLite3 and writable Local AppData. Swift DLLs are included. The unsigned launcher may trigger SmartScreen. |

CI targets the downloaded packages on macOS 15 (Apple silicon and Intel),
Windows Server 2025 x64 and an Ubuntu 24.04 x64 container with the listed
libraries and no Swift toolchain. The Swift package targets macOS 14, but CI
does not test that version. Minimum working OS versions and compatibility
with other Linux distributions have not been established.

The launcher opens **stopped** with no arguments. Enter `mode demo`, then
`start` to try synthetic data. Enter `status` for the URL. Use `stop`, then
`mode live` and `start` for local monitoring. `exit` or EOF stops the server
and closes the manager. `help`, `docs` and `openapi` show the commands and API.

While stopped, use `config PATH`, `data-dir PATH`, `host 127.0.0.1`, `port 0`
or `mode sample`. Enter a path including spaces without quotes. Settings last
for this session. A failed start leaves the manager open for corrections.

For scripts, pass `--headless` to the launcher to start immediately, for
example `./pacer-server-linux-x64.run --headless --demo --port 0`. Passing
server flags alone also starts immediately. The underlying `pacer-server`
binary defaults to headless mode even with no arguments. Use `--manage` for
its interactive prompt. Headless mode keeps running when stdin closes.

The server defaults to `127.0.0.1:18420`. It accepts IPv4 literals and maps
`localhost` to `127.0.0.1`. Use port 0 to have the OS assign a free port.
Read the actual address from the startup line or `/v1/meta`.

### Authentication and remote clients

In the manager, enter `token` and type the secret at the hidden prompt.
For a non-loopback address, also enter `external on` before `start`, even
when the address came from `--host`. `external off` revokes consent. Select
`host 127.0.0.1` to return to local listening. In headless mode an explicit
`--host` counts as consent. A non-loopback host inherited from JSON or
`PACER_HOST` requires `--allow-external`. Every non-loopback bind requires
a token. Enabling external access alone never changes the bind address.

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
| `--manage` | Open the manager and wait for `start`. Use its token prompt or a protected configuration. |
| `--headless` | Start immediately and ignore stdin. |
| `--allow-external` | Accept an inherited non-loopback bind in headless mode. |
| `--live` | Clear inherited demo and sample settings. |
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

## Building locally

Run `bash scripts/build-server.sh` on Linux or macOS. On Windows x64 run
`./scripts/windows/setup-swift.ps1` followed by `./scripts/build-server.ps1`
in PowerShell. Find the file and its manifest under
`output/deliverables/<platform>/`. Run
`python3 scripts/qa-verify-deliverable.py <path-to-file>` on the matching OS
with Python 3.9+ to check the checksum and exercise both modes.

For service hosting, the build also stages an unpacked directory at
`output/server/<platform>-<architecture>/`. Keep the Core resources and
any DLLs beside the executable. The unpacked Linux binary needs matching
Swift libraries installed separately. Check `ldd ./pacer-server` for missing
libraries. The unpacked Windows binary does not use the .NET launcher.
