# ZCode — Token Saver & Native Swift 6 macOS Edition

A streamlined, token-efficient **ZCode** fork combining:

1. **Native Swift 6 macOS App (`ZCode Native`)** — zero Electron, zero Chromium, `0` external package dependencies (**2.23 MB** unpacked `.app`, **1.66 MB** `.dmg`).
2. **Native `Token Saver` Runtime** — built-in output compaction, structural outlining, disjoint-path parallel scheduling, workspace layout snapshotting, and cache-TTL-aligned `microcompact`.
3. **`zcode-fast` Official Plugin & `cli-token-benchmark`** — opt-in batching MCP tools and offline `model-io-*.jsonl` token/cache telemetry.

Licensed under **Apache License 2.0** ([LICENSE](LICENSE)) · Releases: [v2026.12.26](https://github.com/dparksports/ZCode/releases/tag/v2026.12.26)

---

## Resource Efficiency & Speed (`ZCode Native`)

<p align="center">
  <img src="docs/assets/native-swift-efficiency.svg" alt="ZCode Native Swift 6 Resource and Speed Efficiency" width="100%" />
</p>

By replacing Electron (`240 MB` Chromium + 4 helper processes), `app.asar` (`371 MB` of hoisted Node dependencies), and pre-bundled plugin payloads (`56 MB`) with native Apple system frameworks (**SwiftUI**, **AppKit**, **Foundation**, **Security**, **SQLite3**, **Darwin `forkpty`**):

- **99.7% smaller `.app` bundle**: **2.23 MB** unpacked vs. **751 MB** for the Electron build.
- **99.3% smaller `.dmg` installer**: **1.66 MB** vs. **231.6 MiB** (`-99.3%`).
- **~36× faster release builds**: **5.24 s** (`swift build -c release` + `.dmg`) vs. **3m 09s** (`pnpm bundle:desktop`).
- **Zero Chromium / Node helper overhead**: Native 3-column `NavigationSplitView`, `URLSession` SSE streaming, Keychain-backed credentials (`Security.framework`), system `/usr/lib/libsqlite3.dylib` for `~/.zcode/v2/tasks-index.sqlite`, and direct Darwin `forkpty` terminal sessions.
- **Zero migration**: Reads and writes the exact same `~/.zcode/v2/setting.json`, `tasks-index.sqlite`, and `~/.zcode/cli/rollout/model-io-*.jsonl` logs as the TypeScript CLI and Electron app.
- **Clean Apple Silicon signing**: Includes ad-hoc `codesign --force --deep --sign -` + `codesign --verify --deep --strict` in both [apps/zcode-mac/scripts/build-dmg.sh](apps/zcode-mac/scripts/build-dmg.sh) and Electron's [electron-builder.config.js](packages/desktop/electron-builder.config.js) (`afterPack:adhocSignMacApp`) so unsigned local builds do not trigger macOS _"app is damaged"_ errors.

---

## Architecture Overview

<p align="center">
  <img src="docs/assets/token-saver-architecture.svg" alt="ZCode Token Saver and zcode-fast Architecture" width="100%" />
</p>

---

## How It Reduces Token Usage

<p align="center">
  <img src="docs/assets/token-optimization-pipeline.svg" alt="Standard vs. Token Saver Optimization Pipeline" width="100%" />
</p>

Switch **Token Optimization Mode** between `Standard` and `Token Saver` in **Settings → Agent Behavior** (Electron/Web) or **Settings (`⌘,`) → Token Saver** (`ZCode Native`):

1. **`Bash` Output Compaction & Error Hydration** ([compaction.ts](apps/zcode-cli/packages/core/src/tool/output-compaction/compaction.ts), [OutputCompactor.swift](apps/zcode-mac/Sources/ZCodeCore/OutputCompactor.swift))
   - Strips ANSI escape codes and `\r` progress-bar spinner overwrites.
   - Folds noisy passing test/build lines while preserving full raw output for UI inspection.
   - On failure, hydrates up to **3** in-workspace `file:line` error sites with **`±2` lines** of source context so the model can fix errors without spending extra `Read` turns.
2. **Structural `Outline` Tool** ([extract.ts](apps/zcode-cli/packages/core/src/tool/outline/extract.ts), [StructuralOutliner.swift](apps/zcode-mac/Sources/ZCodeCore/StructuralOutliner.swift))
   - Extracts symbol signatures and line ranges (Swift, TypeScript/JavaScript, Python, Go, Rust, Java/Kotlin, Markdown, JSON) for both the main agent and `Explore` subagents.
   - Example on `OutputCompactor.swift` (`9.4 KB` raw): `zcode-swift outline` returns a **0.8 KB** structural map (**8.6 KB saved** in a single step).
3. **Once-Per-Session `≤1 KB` Workspace Layout Snapshot** ([snapshot.ts](apps/zcode-cli/packages/adapters/src/context/workspace-snapshot/snapshot.ts), [WorkspaceSnapshotter.swift](apps/zcode-mac/Sources/ZCodeCore/WorkspaceSnapshotter.swift))
   - Captures a 2-level directory overview, detected build/test scripts, and Git branch/dirty count within a **1,024-byte** cap (measured `959 bytes` on this repository), eliminating early `ls` / `find` / `cat package.json` discovery turns.
4. **Disjoint-Path Parallel Tool Scheduling** ([scheduler.ts](apps/zcode-cli/packages/core/src/tool/scheduler.ts), [ParallelToolScheduler.swift](apps/zcode-mac/Sources/ZCodeCore/ParallelToolScheduler.swift))
   - Runs read-only `Bash` commands and `Edit`/`Write` mutations targeting **distinct file paths** concurrently in one turn (while strictly serializing colliding file paths), cutting multi-turn round-trips that would otherwise re-send the entire conversation prefix.
5. **5-Minute Cache-TTL-Aligned `microcompact` & `>150K` `/compact` Cue** ([microcompact.ts](apps/zcode-cli/packages/core/src/runtime/methods/microcompact.ts), [Microcompactor.swift](apps/zcode-mac/Sources/ZCodeCore/Microcompactor.swift), [contextUsage.tsx](packages/ui/src/chat-input-toolbar/contextUsage.tsx))
   - Aligns stale tool-result pruning to a **5-minute** idle threshold (matching ephemeral prompt-cache TTL instead of 60 minutes), avoiding warm-cache invalidation during active streaks while trimming expired blocks before they re-bill uncached.
   - Surfaces a quiet `/compact` cue when active context crosses `150K` tokens.
6. **Opt-In `zcode-fast` Plugin & Offline Telemetry Benchmark** ([zcode-fast-plugin](apps/zcode-cli/packages/zcode-fast-plugin/package.json), [token-benchmark](apps/zcode-cli/tools/prompt-trajectory/src/token-benchmark/core.ts), [TokenBenchmarkAnalyzer.swift](apps/zcode-mac/Sources/ZCodeCore/TokenBenchmarkAnalyzer.swift))
   - `zcode-fast` (`defaultEnabled: false`) adds `batch_search`, `quick_outline`, `read_slices`, `run_checks` MCP tools with spill-to-disk overflow and a delta-only `SessionStart` hook.
   - `cli-token-benchmark` and `zcode-swift benchmark` analyze `~/.zcode/cli/rollout/model-io-*.jsonl` sessions for turns vs. logical actions, batching ratio, per-tool payload bytes, and prompt-cache hit rate.

---

## Quick Start

### Install `ZCode Native` (macOS Apple Silicon)

Download **`ZCode-Native-2026.12.26-mac-arm64.dmg`** (`1.66 MB`) from [Releases](https://github.com/dparksports/ZCode/releases/tag/v2026.12.26), or build and test locally:

```bash
# Run Swift unit tests (9/9 in ~0.01s)
swift test --package-path apps/zcode-mac --disable-xctest --enable-swift-testing

# Build ZCode Native.app (2.23 MB) + ZCode-Native-2026.12.26-mac-arm64.dmg (1.66 MB)
bash apps/zcode-mac/scripts/build-dmg.sh 2026.12.26

# Run the standalone native CLI tools
"apps/zcode-mac/dist/ZCode Native.app/Contents/MacOS/zcode-swift" benchmark
"apps/zcode-mac/dist/ZCode Native.app/Contents/MacOS/zcode-swift" snapshot .
```

### Offline Token Benchmark (TypeScript CLI)

```bash
pnpm --filter @zcode/prompt-trajectory run benchmark:analyze -- --path ~/.zcode/cli/rollout
```

---

## License

Licensed under the **Apache License 2.0**. See [LICENSE](LICENSE).
