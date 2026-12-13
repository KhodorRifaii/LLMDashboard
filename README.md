# LLMDashboard (`JarvisHUD`)

A native macOS side-edge slide drawer HUD built in SwiftUI + AppKit (zero localhost, zero Electron, <15 MB RAM) for monitoring your local AI assistant, active subagents, LLM quota/usage, per-task tokens & duration, and switching between LLM brains in one click.

## Features

- **Side-edge slide drawer** — tucks flush against the right edge of your MacBook screen as a slim glowing tab (`Cmd+Shift+J` or click to slide out/in).
- **1-click Brain Switcher** — switch between `Claude` and `Antigravity` directly from the HUD.
- **Live LLM Usage & Quotas** — refreshes every 15s (plus on expand/switch) with progress bars for 5-hour and weekly limits.
- **Active Agents Monitor** — live pulsing status for running subagents, active models, and elapsed time (refreshes every 1.5s).
- **Per-Task Token & Duration History** — tracks recent agent runs with model, status, token count, runtime, and daily total.
- **100% Local & Native** — compiles in ~2 seconds with `swiftc` (Xcode Command Line Tools), no Dock icon (`LSUIElement`), no background web server.

## Quick Start (macOS)

```bash
git clone https://github.com/KhodorRifaii/LLMDashboard.git
cd LLMDashboard
bash launch-hud.sh
```

### Shortcuts

- **`Cmd+Shift+J`** — slide drawer in/out from anywhere
- **Click the right-edge tab** — expand drawer
- **Click `>`** — collapse drawer back to edge
- **Click `↻`** — force refresh quotas & agents

## Auto-Start on macOS Login (Optional)

Copy `launch-hud.sh` (or a small wrapper pointing to `~/.cache/jarvis-hud/JarvisHUD.app`) into a LaunchAgent plist in `~/Library/LaunchAgents/` with `RunAtLoad = true`.

## Requirements

- macOS 14+ (Apple Silicon or Intel)
- Xcode Command Line Tools (`xcode-select --install`)
- Optional integrations (auto-detected if present):
  - `~/.jarvis-launch/brain-state.json` & `~/.jarvis-launch/jarvis-brain.sh` (for brain switching)
  - `agy usage` CLI (for live Antigravity/Gemini/Claude quota bars)
  - `~/Library/Logs/jarvis-agy.log` (for per-task token & duration history)

## License

MIT
