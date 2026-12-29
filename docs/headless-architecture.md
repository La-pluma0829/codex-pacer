# Headless monitoring architecture

Baseline: `codex/connection-diagnostics` at `598949edc2481e9a44e66d2feeb76c4013154e33`.
Working branch: `cursor/headless-monitor-api-b0bc`.

This document records the split between the existing GUI hosts and a new headless
daemon. Collection and parsing stay in the shared Core engine. The daemon is a
passive, read-only observer: it never starts or answers a task, and it never
returns prompts, replies, credentials, or secret paths.

## Current hosts

| Layer | Owns |
| --- | --- |
| `native/Sources/PacerCore` | Provider parsing, activity lifecycle, quota models, history scans, Grok board decoding, `CZstd` / `CGzip` decompression. Compiled by both GUI hosts. |
| `native/Sources/PacerMacSupport` | macOS IO: files, watches, Keychain, processes, `MacCodexConnectionProbe`, `FlClashConnectionProbe`. |
| `native/Sources/PacerIsland` | macOS SwiftUI/AppKit GUI. Built from `native/Package.swift`. Unchanged by this work. |
| `windows/Engine` + `windows/EngineSupport` | Windows host of the same Swift Core. Talks newline-delimited JSON on stdin/stdout. |
| `windows/Bridge` | In-process Swift/.NET bridge used by the WPF desktop. |
| `windows/Desktop` | WPF GUI. Unchanged by this work. |

The shipping Mac app still builds from `native/Package.swift`. The Windows engine
still builds from the root `Package.swift` `#if os(Windows)` branch. The headless
targets are additive.

## PacerCore reuse entries

The daemon calls these existing Core surfaces. It does not reimplement their
parsers.

| Entry | Role in the daemon |
| --- | --- |
| `HarnessRegistry` / `ProviderModules` | Provider IDs, display names, capability flags. |
| `LocalHarnessIO` + `PlatformFileSystem` | File facts supplied by the headless host. |
| `LocalActivityReader` | Codex hook spool and rollout projection. |
| `ClaudeActivityMonitor` | Local Claude transcript collection. SSH helpers stay unused. |
| `DeepSeekActivityMonitor` | Local DeepSeek session logs. |
| `WorkBuddyHarness` / `LocalHarnessDefinition.makeMonitor` | WorkBuddy SQLite + transcript monitor. |
| `AntigravityHarness` | Local Antigravity monitor when a data folder exists. Live hub quota stays unsupported without a verified host. |
| `ActivityApplicationState` | Merge, retention, and attention requests. |
| `GrokBoard.read` / `GrokHarness.board` | `pacer-status.json` team board (`active` / `scheduled` / `idle`). |
| `GrokHarness.latest` | Last local Grok operation metadata from the daemon log tail. |
| `LocalRunHistory.read` | Bounded Codex / DeepSeek history scan (512 logs, 16,384 directory visits). |
| `DemoScenario` | `--demo` sample tasks and quotas only. |
| `QuotaSnapshot` | Quota JSON already produced by Core. Live account quota that needs a signed-in child process or Keychain is reported unavailable. |
| `MacCodexConnectionProbe.retrying` logic | Reimplemented only as a portable read-only SQLite lookup in the headless host, matching the Mac query. Disabled unless `--enable-diagnostics`. |

`CZstd` and `CGzip` stay Core dependencies so history can inflate `.jsonl.zst`
and gzip bodies the same way the GUI does.

## New layers

```
GUI hosts (unchanged)
  PacerIsland / windows/Desktop
           |
  PacerMacSupport / PacerEngineSupport
           |
        PacerCore  <----------------------------+
           ^                                    |
           |                                    |
  PacerHeadless  (portable IO, snapshot, redact)|
           ^                                    |
           |                                    |
  pacer-server   HTTP/1.1 REST + SSE  ----------+
```

- `PacerHeadless`: config, portable file IO, polling collector, redaction,
  demo fixtures, sanitized sample homes, API DTOs.
- `pacer-server` (`PacerServer` target): CLI, bind/auth policy, HTTP router,
  SSE hub, structured logs, signal shutdown.
- Linux compile support lives outside Core: a `SQLite3` system-library shim
  and a `CryptoKit` adapter backed by Swift Crypto so the complete Core directory still
  compiles. Core sources keep their existing `canImport(CoreGraphics)` guards.

## Launch and delivery

The Linux self-extracting `.run`, macOS disk image launcher and Windows
self-extracting `.exe` pass `--manage` when opened without arguments.
The underlying CLI starts directly by default. Both paths share the same
configuration validation, server and signal handlers. See the
[quick start and runtime requirements](server-api.md#start).

The manager keeps overrides in memory. Each `start` creates one listener
and runtime. `stop` closes the listener, drains clients and awaits runtime
cleanup before another start. EOF, exit and process signals also end the
manager. A non-loopback bind requires a token plus explicit consent.
Only `external on` grants it in the manager. A headless CLI bind via
`--host` or `--allow-external` grants it for that invocation. Reload checks
the original effective listener and token and cannot broaden access.

The build stages the service directory separately from the download.
CI uploads one launch file and its SHA256SUMS per target. Fresh runners
test the downloaded file with a restricted environment and a synthetic
data directory. Linux runs inside Ubuntu without a Swift installation.
macOS checks both CPU builds separately. Windows uses the system .NET
Framework launcher and the bundled Swift DLLs.

## Platform differences

| Capability | macOS GUI | Windows GUI | Headless daemon |
| --- | --- | --- | --- |
| Local file observation | kqueue / vnode | directory watches | polling |
| Open conversation / app | AppKit / Win32 | Win32 | `supported: false` / HTTP 501 |
| System notifications | UserNotifications | Windows toasts | `supported: false` / HTTP 501 |
| Keychain / DPAPI credentials | Mac Keychain | Windows store | not read; quota that needs them is unavailable |
| Codex connection diagnostics | opt-in SQLite + credential-free HTTPS | not in this fork's Mac probes | opt-in SQLite retry check; the macOS FlClash node check is absent |
| Grok Bot | macOS module | monitor disabled | board + daemon-log metadata from the resolved home on every OS that can read the files |
| Live Codex / Claude quota | app-server child / signed-in client | same via engine | unavailable unless a previously saved snapshot exists; never invented |

A Linux server process can only see files that exist on **that** machine, or on
a directory the operator mounted or synchronized there. Deploying `pacer-server`
on a remote host does **not** read a laptop's `~/.codex` or `~/.grokbot`.

## Local agent to central server (reserved)

Two honest topologies:

1. **Local collector, remote consumer.** Run `pacer-server` on the machine that
   owns the agent homes. Other software calls `http://127.0.0.1:18420` locally. Remote clients must use
   [trusted TLS and authentication](server-api.md#authentication-and-remote-clients).
2. **Mounted or synchronized homes.** Copy or mount the agent data directories
   onto the server, then point `--data-dir` / provider homes at those copies.
   Freshness is the sync delay. The daemon still never writes into those trees.

A future reporter can POST redacted snapshots from a local agent to a central
store. That reporter is not part of this change. Until it exists, a central
server without the files must return unavailable, not demo data.

## Compatibility and limitations

The Core wire catalog includes Grok on both desktop hosts. The existing
`LocalHarnessMonitors` platform filter enables its desktop monitor only
on macOS. The headless host reads the portable board decoder independently.
Windows desktop source snapshots omit the server directories, so the root
manifest adds the server targets only when those sources are present.

Live account quotas that require signed-in helpers or Keychain access
are unavailable to a credential-free observer. History scans are bounded.
A truncated scan sets `partial: true`. Missing files never enable fixtures.

## Privacy

Project API and SSE snapshots onto metadata fields before encoding. Keep
free text out of live output, including activity and history titles, Grok task
descriptions and provider-supplied labels. Logs omit request paths and
authentication headers. The listener and token are fixed at startup.
See [server operation](server-api.md) for reload, transport and stream limits.
