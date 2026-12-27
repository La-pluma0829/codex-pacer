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
bash scripts/build-server.sh debug
./output/server/linux-x86_64/pacer-server --demo
```

Default bind: `127.0.0.1:18420`.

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
| `--sample` | Sanitized files parsed by Core. |

Environment overrides: `PACER_HOST`, `PACER_PORT`, `PACER_AUTH_TOKEN`,
`PACER_PROVIDERS`, `PACER_ENABLE_DIAGNOSTICS`, `PACER_DATA_DIR`,
`PACER_LOG_LEVEL`, `PACER_DEMO`, `PACER_SAMPLE`, `PACER_CORS_ORIGINS`.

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

Auth: `Authorization: Bearer <token>` or `?access_token=` for EventSource.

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

Keep the daemon on loopback unless a bearer token is configured.
