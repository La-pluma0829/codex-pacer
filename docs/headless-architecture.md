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
  and a `CoreGraphics` geometry shim so the complete Core directory still
  compiles. Core sources keep their existing `canImport(CoreGraphics)` guards.

## Platform differences

| Capability | macOS GUI | Windows GUI | Headless daemon |
| --- | --- | --- | --- |
| Local file observation | kqueue / vnode | directory watches | poll + optional inotify/kqueue |
| Open conversation / app | AppKit / Win32 | Win32 | `supported: false` / HTTP 501 |
| System notifications | UserNotifications | Windows toasts | `supported: false` / HTTP 501 |
| Keychain / DPAPI credentials | Mac Keychain | Windows store | not read; quota that needs them is unavailable |
| Codex connection diagnostics | opt-in SQLite + credential-free HTTPS | not in this fork's Mac probes | opt-in SQLite retry check; FlClash node check is macOS-only and returns `supported: false` elsewhere |
| Grok Bot | macOS module | not registered | board + daemon-log metadata from the resolved home on every OS that can read the files |
| Live Codex / Claude quota | app-server child / signed-in client | same via engine | unavailable unless a previously saved snapshot exists; never invented |

A Linux server process can only see files that exist on **that** machine, or on
a directory the operator mounted or synchronized there. Deploying `pacer-server`
on a remote host does **not** read a laptop's `~/.codex` or `~/.grokbot`.

## Local agent to central server (reserved)

Two honest topologies:

1. **Local collector, remote consumer.** Run `pacer-server` on the machine that
   owns the agent homes. Other software calls `http://127.0.0.1:18420` or, with
   a bearer token, a non-loopback bind.
2. **Mounted or synchronized homes.** Copy or mount the agent data directories
   onto the server, then point `--data-dir` / provider homes at those copies.
   Freshness is the sync delay. The daemon still never writes into those trees.

A future reporter can POST redacted snapshots from a local agent to a central
store. That reporter is not part of this change. Until it exists, a central
server without the files must return unavailable, not demo data.

## Risks

- Full Core compilation on Linux needs SQLite3 and CoreGraphics shims. Island
  geometry types are unused by the daemon but must still type-check.
- `GrokHarness` board decoding currently sits inside `#if os(macOS)`. The
  decoder is lifted so every headless platform reuses it; the Mac GUI monitor
  stays macOS-only.
- Live quota and Keychain-backed Claude usage cannot be collected by a
  credential-free observer. Those fields stay `available: false`.
- History scans are capped. A truncated scan sets `partial: true`.
- Binding `0.0.0.0` without a token is refused with a non-zero exit.
- Real mode never substitutes `--demo` fixtures when a home or log is missing.
- The existing platform contract already rejects `#if os(macOS)` in
  `GrokHarness.swift` on this baseline. Headless work does not add new Core
  platform branches beyond lifting the board decoder out of that guard.
- Windows and macOS CI must compile `pacer-server` on those runners. This
  Linux environment can only prove the Linux binary locally.

## Privacy

API bodies, SSE events, and logs may include provider IDs, activity IDs,
phases, bounded titles already shown by the GUI, model names, token counts,
and quota percentages. They must not include API keys, cookies, account
emails, prompts, replies, tool arguments, or filesystem paths to credential
stores. Config reads redact `authToken`.
