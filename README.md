# herdr-app-bar

A lightweight, native macOS menu bar app for **[Herdr.app](https://herdr.dev)** (`herdr-app` / `herdr-core`).

<p align="center">
  <img src="assets/screenshot.jpg" alt="HerdrBar menu bar popover" width="440" />
</p>

> **Note:** This app is built for the desktop **Herdr.app** (`herdr-app` CLI + `herdr-core` / `hc`), not for the older terminal multiplexer `/opt/homebrew/bin/herdr` (v0.8–0.9.x).

## What it does

- **Compact status pill in the menu bar** for coding agents only (plain shells like `zsh` are ignored), showing a terminal icon and colored status dots with live counters:
  - Orange — `blocked` (waiting for input)
  - Green — `working`
  - Blue — `done` (finished, unread)
  - Gray — `idle` (shown only when no other state is active; `—` when Herdr is not running)
- **Clean Cards popover:** lists active agents as native macOS cards sorted by priority (`blocked` → `done` → `working` → `idle`), with nested sub-agents inside their parent card. Clicking any agent or sub-agent runs `herdr-app do agent.focus` and brings `Herdr.app` to the front. Supports `⌘O` (Open Herdr), `⌘R` (Refresh), `⌘Q` (Quit), and `Esc`.
- **Optional [FlowLoop](https://github.com/francescobos/flowloop) music controls:** if `flowloop.py` is available in your shell `PATH` (or via `FLOWLOOP_BIN`), a `♪ Flow` button appears in the popover header to start background loop playback. While playing, it switches to a teal waveform indicator with **STOP** (clean `SIGINT` so listening stats are saved) and **INFO** (inline drawer showing title, artist, duration, mood, energy, and play count from `catalog.db`). If `flowloop.py` is not installed, the UI stays completely unchanged.
- **Zero external dependencies:** single Swift/AppKit+SwiftUI file (`main.swift`), polls `herdr-app ls` every 6 seconds (and immediately on popover open), redraws only when state changes, no network calls, no Dock icon (`LSUIElement = true`).

## Requirements

- macOS 14 (Sonoma) or later
- `Herdr.app` with `herdr-app` CLI (auto-detected in `~/.local/bin/herdr-app`, `/opt/homebrew/bin/herdr-app`, or `/usr/local/bin/herdr-app`; override with `HERDR_APP_BIN`)
- Xcode Command Line Tools (`swiftc`)
- *(Optional)* **[FlowLoop](https://github.com/francescobos/flowloop)** (`flowloop.py` on `PATH`, or `FLOWLOOP_BIN`) for integrated background music playback

## Build & Install

```sh
git clone https://github.com/francescobos/herdr-app-bar.git
cd herdr-app-bar
chmod +x build.sh

# Build into dist/HerdrBar.app
./build.sh

# Or build directly into ~/Applications/HerdrBar.app and launch it
./build.sh --install --open
```

To start automatically at login, add `~/Applications/HerdrBar.app` in **System Settings → General → Login Items**.

## Uninstall

1. Choose **Quit HerdrBar** from the menu bar dropdown.
2. Remove it from **Login Items** if added.
3. Move `~/Applications/HerdrBar.app` to the Trash.

## License

[MIT](LICENSE)
