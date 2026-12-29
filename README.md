# ZCode Native

> **Ludicrously fast, token-optimized ZCode — native for Apple Macs.**
>
> Zero Electron · Zero Node · Pure Swift 6 · Shared `~/.zcode/` State · Token Saver Ready

**ZCode Native** is a streamlined, pure-Swift macOS fork of **ZCode**:

1. **Native Swift 6 macOS App (`ZCode Native`)** — zero Electron, zero Chromium, zero external `node` dependency, `0` external Swift packages (**~3.2 MB** unpacked `.app`, **~2.1 MB** `.dmg`).
2. **Pure Swift Multi-Turn Agent & Native Auth** — `URLSession` SSE streaming (`Anthropic` + `OpenAI/Z.AI/BigModel`), native browser OAuth + Coding Plan PATs, read-only `CryptoKit` import from `~/.zcode/v2/credentials.json`, inline mid-session model switching, native block Markdown rendering, and 9 built-in workspace tools (`Read` incl. PDFKit/Vision OCR, `Outline`, `Glob`, `Grep`, `Edit`, `Write`, `Bash`, `WebSearch`, `WebFetch`).
3. **Native `Token Saver` Runtime** — built-in output compaction & error hydration, structural outlining, disjoint-path parallel scheduling, `≤1 KB` workspace layout snapshotting, and 5-minute cache-TTL `microcompact`.
4. **Mobile Remote Control** — dual-mode remote monitoring & control (**Official ZCode Cloud Relay** default for anywhere access + **Local LAN / Tailscale** companion server) with QR pairing; see [Mobile Remote Control Guide](docs/mobile-remote-control.md).
5. **Privacy-First Web Access & Browser Control** — built-in `WebSearch`/`WebFetch` plus a visible **`Browser: Closed` / `Browser: Open`** composer toggle with an **Ephemeral `WKWebView` Reader** and a default-closed **`activeTab`-only extension bridge**; see [Web Access & Browser Privacy Guide](docs/web-access-and-privacy.md).

Licensed under **Apache License 2.0** ([LICENSE](LICENSE)) · Releases: [dparksports/zode-native](https://github.com/dparksports/zode-native/releases)

---

## Resource Efficiency & Speed (`ZCode Native`)

![ZCode Native Swift 6 Resource and Speed Efficiency](docs/assets/native-swift-efficiency.png)

By replacing Electron (`240 MB` Chromium + 4 helper processes) and `node_modules` with native Apple system frameworks (**SwiftUI**, **AppKit**, **Foundation**, **Security**, **CryptoKit**, **SQLite3**, **Darwin `forkpty`**):

- **~99.5% smaller `.app` bundle** and **~99% smaller `.dmg` installer** compared to the Electron build.
- **Zero Chromium / Node helper overhead**: Native 3-column `NavigationSplitView`, `URLSession` SSE streaming, Keychain-backed credentials (`Security.framework`), system `/usr/lib/libsqlite3.dylib` for `~/.zcode/`, and direct Darwin `forkpty` terminal sessions.
- **Zero migration**: Reads `~/.zcode/v2/setting.json`, `~/.zcode/v2/tasks-index.sqlite` (read-only), `~/.zcode/cli/db/db.sqlite` (read-only), and `~/.zcode/cli/rollout/model-io-*.jsonl` telemetry, while storing native sessions in `~/.zcode/native/sessions.sqlite`.
- **Clean Apple Silicon signing**: Built and verified with `codesign --force --deep --sign -` + `codesign --verify --deep --strict` in [apps/zcode-mac/scripts/build-dmg.sh](apps/zcode-mac/scripts/build-dmg.sh).

---

## Privacy-First Web Access & Browser Control

![The Browser Door: Closed by Default](docs/assets/browser-privacy-door.png)

By default, **agents cannot see what you browse, read your history, or peek at your open tabs**. The chat composer shows a live **`Browser: Closed` / `Browser: Open`** toggle giving you two zero-bypass ways to share a page only when you choose:

- **Ephemeral In-App Reader** *(recommended, zero setup)* — private `WKWebView` (`nonPersistent()`) inside `ZCode Native` that wipes cookies & cache automatically on close without touching Brave/Chrome/Safari settings.
- **`activeTab`-Only Companion Extension Bridge** — closed-by-default `127.0.0.1` port with a fresh **256-bit random token**, **5-minute idle auto-close**, and no background worker or `<all_urls>` permissions.
- **Native `WebSearch` & `WebFetch`** — fast read-only search/fetch with safe `URL + Title` fallback when AppleScript JS is turned off.

Read the full comparison against `4.2.0` and setup guide in **[Web Access & Browser Privacy Guide](docs/web-access-and-privacy.md)**.

![What's at Stake: Broad Browser Bridge vs. ZCode Native](docs/assets/browser-security-comparison.png)

---

## Architecture Overview

![ZCode Token Saver and zcode-fast Architecture](docs/assets/token-saver-architecture.png)

---

## How It Reduces Token Usage

![Standard vs. Token Saver Optimization Pipeline](docs/assets/token-optimization-pipeline.png)

Switch **Token Optimization Mode** between `Standard` and `Token Saver` in **Settings (`⌘,`) → Token Saver**:

1. **`Bash` Output Compaction & Error Hydration** ([OutputCompactor.swift](apps/zcode-mac/Sources/ZCodeCore/OutputCompactor.swift))
   - Strips ANSI escape codes and `\r` progress-bar spinner overwrites.
   - Folds noisy passing test/build lines while preserving full raw output for UI inspection.
   - On failure, hydrates up to **3** in-workspace `file:line` error sites with **`±2` lines** of source context so the model can fix errors without spending extra `Read` turns.
2. **Structural `Outline` Tool** ([StructuralOutliner.swift](apps/zcode-mac/Sources/ZCodeCore/StructuralOutliner.swift))
   - Extracts symbol signatures and line ranges (Swift, TypeScript/JavaScript, Python, Go, Rust, Java/Kotlin, Markdown, JSON).
3. **Once-Per-Session `≤1 KB` Workspace Layout Snapshot** ([WorkspaceSnapshotter.swift](apps/zcode-mac/Sources/ZCodeCore/WorkspaceSnapshotter.swift))
   - Captures a 2-level directory overview, detected build/test scripts, and Git branch/dirty count within a **1,024-byte** cap.
4. **Disjoint-Path Parallel Tool Scheduling** ([ParallelToolScheduler.swift](apps/zcode-mac/Sources/ZCodeCore/ParallelToolScheduler.swift))
   - Runs read-only calls and `Edit`/`Write` mutations targeting **distinct file paths** concurrently in one turn (while strictly serializing colliding file paths).
5. **5-Minute Cache-TTL-Aligned `microcompact` & `>150K` `/compact` Cue** ([Microcompactor.swift](apps/zcode-mac/Sources/ZCodeCore/Microcompactor.swift))
   - Aligns stale tool-result pruning to a **5-minute** idle threshold (matching ephemeral prompt-cache TTL), avoiding warm-cache invalidation during active streaks.
6. **Offline Telemetry Benchmark** ([TokenBenchmarkAnalyzer.swift](apps/zcode-mac/Sources/ZCodeCore/TokenBenchmarkAnalyzer.swift))
   - `zcode-swift benchmark` analyzes `~/.zcode/cli/rollout/model-io-*.jsonl` sessions for turns vs. logical actions, batching ratio, per-tool payload bytes, and prompt-cache hit rate.

---

## Quick Start

### Install `ZCode Native` (macOS Apple Silicon)

Download the latest `.dmg` from [Releases](https://github.com/dparksports/zode-native/releases), or build and test locally:

```bash
# Run Swift unit tests
swift test --package-path apps/zcode-mac --disable-xctest --enable-swift-testing

# Build ZCode Native.app + ZCode-Native-<version>-mac-arm64.dmg
bash apps/zcode-mac/scripts/build-dmg.sh 2026.12.26.2

# Run the standalone native CLI tools
"apps/zcode-mac/dist/ZCode Native.app/Contents/MacOS/zcode-swift" ask "summarize this repo"
"apps/zcode-mac/dist/ZCode Native.app/Contents/MacOS/zcode-swift" benchmark
"apps/zcode-mac/dist/ZCode Native.app/Contents/MacOS/zcode-swift" snapshot .
```

---

## License & Attribution

Licensed under the **Apache License 2.0**. See [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md).

Special thanks to the teams at **[Z.AI](https://z.ai)** for creating the original **[ZCode](https://github.com/zai-org/ZCode)** project, Coding Plan services, and open-source foundation. All upstream ZCode code, trademarks, and original copyrights remain the property of their respective authors at Z.AI and contributors under the Apache License 2.0.

---

Copyright © 2026 Z.AI (upstream ZCode) & Dan Park (ZCode Native fork).
Released under the [Apache License 2.0](LICENSE).
Made with ❤️ in California.
