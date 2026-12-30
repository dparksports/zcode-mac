# zLudicrous

> **Ludicrously fast, token-optimized AI coding workspace — pure Swift for Apple Macs.**
>
> Zero Electron · Zero Node · Pure Swift 6 · Shared `~/.zcode/` Interop · Token Saver Ready

**zLudicrous** is an independent, pure-Swift macOS coding agent (derivative fork of **ZCode** under Apache License 2.0):

1. **Native Swift 6 macOS App (`zLudicrous`)** — zero Electron, zero Chromium, zero external `node` dependency, `0` external Swift packages (**~6.3 MB** unpacked `.app`, **~3.5 MB** `.dmg`).
2. **Pure Swift Multi-Turn Agent & Native Auth** — `URLSession` SSE streaming (`Anthropic` + `OpenAI/Z.AI/BigModel`), native browser OAuth + Coding Plan PATs, read-only `CryptoKit` import from `~/.zcode/v2/credentials.json`, inline mid-session model switching, native block Markdown rendering, and 7 built-in workspace tools (`Read`, `Outline`, `Glob`, `Grep`, `Edit`, `Write`, `Bash`).
3. **Native `Token Saver` Runtime** — built-in output compaction & error hydration, structural outlining, disjoint-path parallel scheduling, `≤1 KB` workspace layout snapshotting, and 5-minute cache-TTL `microcompact`.
4. **Mobile Remote Control** — dual-mode remote monitoring & control (**Official ZCode Cloud Relay** default for anywhere access + **Local LAN / Tailscale** companion server) with QR pairing; see [Mobile Remote Control Guide](docs/mobile-remote-control.md).

Licensed under **Apache License 2.0** ([LICENSE](LICENSE)) · Releases: [dparksports/zode-native](https://github.com/dparksports/zode-native/releases)

---

## Resource Efficiency & Speed (`zLudicrous`)

![zLudicrous Swift 6 Resource and Speed Efficiency](docs/assets/native-swift-efficiency.png)

By replacing Electron (`240 MB` Chromium + 4 helper processes) and `node_modules` with native Apple system frameworks (**SwiftUI**, **AppKit**, **Foundation**, **Security**, **CryptoKit**, **SQLite3**, **Darwin `forkpty`**):

- **~99.5% smaller `.app` bundle** and **~99% smaller `.dmg` installer** compared to the Electron build.
- **Zero Chromium / Node helper overhead**: Native 3-column `NavigationSplitView`, `URLSession` SSE streaming, Keychain-backed credentials (`Security.framework`), system `/usr/lib/libsqlite3.dylib` for `~/.zcode/`, and direct Darwin `forkpty` terminal sessions.
- **Zero migration**: Reads `~/.zcode/v2/setting.json`, `~/.zcode/v2/tasks-index.sqlite` (read-only), `~/.zcode/cli/db/db.sqlite` (read-only), and `~/.zcode/cli/rollout/model-io-*.jsonl` telemetry, while storing native sessions in `~/.zcode/native/sessions.sqlite`.
- **Clean Apple Silicon signing**: Built and verified with `codesign --force --deep --sign -` + `codesign --verify --deep --strict` in [apps/zcode-mac/scripts/build-dmg.sh](apps/zcode-mac/scripts/build-dmg.sh).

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
   - `zludicrous benchmark` analyzes `~/.zcode/cli/rollout/model-io-*.jsonl` sessions for turns vs. logical actions, batching ratio, per-tool payload bytes, and prompt-cache hit rate.

---

## Quick Start

### Install `zLudicrous` (macOS Apple Silicon)

Download the latest `.dmg` from [Releases](https://github.com/dparksports/zcode-native/releases), or build and test locally:

```bash
# Run Swift unit tests
swift test --package-path apps/zcode-mac --disable-xctest --enable-swift-testing

# Build zLudicrous.app + zLudicrous-<version>-mac-arm64.dmg
bash apps/zcode-mac/scripts/build-dmg.sh 2026.12.29

# Run the standalone native CLI tools
"apps/zcode-mac/dist/zLudicrous.app/Contents/MacOS/zludicrous" ask "summarize this repo"
"apps/zcode-mac/dist/zLudicrous.app/Contents/MacOS/zludicrous" benchmark
"apps/zcode-mac/dist/zLudicrous.app/Contents/MacOS/zludicrous" snapshot .
```

---

## License & Attribution

Licensed under the **Apache License 2.0**. See [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md).

`zLudicrous` is an independent pure-Swift macOS derivative work based on **[ZCode](https://github.com/zai-org/ZCode)** by **[Z.AI](https://z.ai)** (not affiliated with or endorsed by Z.AI). All upstream ZCode code, trademarks, and original copyrights remain the property of their respective authors at Z.AI and contributors under the Apache License 2.0.

---

Copyright © 2026 Z.AI (upstream ZCode) & Dan Park (zLudicrous).
Released under the [Apache License 2.0](LICENSE).
Made with ❤️ in California.
