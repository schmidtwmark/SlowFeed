# AGENTS.md

Instructions for coding agents (Codex, Claude Code, OpenCode, etc.) working in this repo.

1. Read [HANDOFF.md](HANDOFF.md) first. It has the project history, the owner's standing working rules, new-machine setup, and the open-issue backlog.
2. Then read [CLAUDE.md](CLAUDE.md) for the architecture, project structure, database and dev commands. It applies to every agent, not just Claude.

The short version of the working rules:
- "The app" means the SwiftUI client in `slowfeed-client/`. The server is a JSON API with no web UI.
- When a change is done, ship it everywhere: push `main` (Railway auto-deploys) and wait for `SUCCESS`, install the Mac app with `./scripts/install-macos.sh`, and install the iOS Release build on "Mark's iPhone 17 Pro" only.
- On macOS, never present a `WKWebView` view through a `NavigationStack` push. Use an overlay or a sheet.
- A failed source poll should show up as an error digest in the feed, not fail silently or fall back.
