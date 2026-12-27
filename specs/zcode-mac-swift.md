# ZCode Native macOS App (`apps/zcode-mac`) Specification

## 1. Purpose & Design Goals

`apps/zcode-mac` delivers a zero-Electron, zero-Chromium, native Apple Silicon macOS application written in Swift 6, SwiftUI, and AppKit. It eliminates the ~750 MB Electron/Chromium/hoisted-`node_modules` footprint while remaining 100% data-compatible with existing ZCode workspaces (`~/.zcode/`).

### Hard Efficiency Budgets

| Metric                              | Target                                                                                     |
| ----------------------------------- | ------------------------------------------------------------------------------------------ |
| External Swift package dependencies | `0` (Apple system frameworks only: SwiftUI, AppKit, Foundation, Security, SQLite3, Darwin) |
| Unpacked `ZCode.app` bundle         | `< 15 MB`                                                                                  |
| Compressed `.dmg` installer         | `< 10 MB`                                                                                  |
| Cold launch to interactive UI       | `< 200 ms`                                                                                 |
| Idle memory footprint               | `< 80 MB`                                                                                  |

---

## 2. State Ownership & Data Compatibility

| State / Data                                                                                         | Owner                                                | Persistence Path                                            | Access Mode                                                                       |
| ---------------------------------------------------------------------------------------------------- | ---------------------------------------------------- | ----------------------------------------------------------- | --------------------------------------------------------------------------------- |
| App preferences (`tokenOptimizationMode`, `toolSearchMode`, `recentProjects`, `lastActiveWorkspace`) | `ZCodeSettingsStore`                                 | `~/.zcode/v2/setting.json`                                  | Atomic read/write, preserving all unknown keys written by ZCode Electron/CLI      |
| Workspace projects & task list                                                                       | ZCode Electron / CLI (read by `ZCodeTaskIndexStore`) | `~/.zcode/v2/tasks-index.sqlite`                            | Read-only SQLite3 (`SQLITE_OPEN_READONLY`) via system `/usr/lib/libsqlite3.dylib` |
| Rollout telemetry trajectories                                                                       | ZCode CLI / `ZCodeCore`                              | `~/.zcode/cli/rollout/model-io-*.jsonl`                     | Read-only streaming analyzer (`TokenBenchmarkAnalyzer`)                           |
| Direct LLM API keys                                                                                  | macOS Keychain (`KeychainSecretStore`)               | `Security.framework` (`service: com.dparksports.zcode.mac`) | Native Keychain read/write; never logged or stored in plaintext JSON              |
| Native macOS UI preferences (direct provider base URL, model, engine mode)                           | `UserDefaults` (`com.dparksports.zcode.mac`)         | macOS standard defaults                                     | Local UI config                                                                   |

---

## 3. Architecture & Modules (`apps/zcode-mac`)

```text
apps/zcode-mac/
├── Package.swift
├── Sources/
│   ├── ZCodeCore/                  # Pure Swift 6 library (portable across macOS & CLI)
│   │   ├── Models.swift            # Shared Value types (Sendable, Codable)
│   │   ├── OutputCompactor.swift   # ANSI/spinner strip, pass folding, ±2-line error hydration
│   │   ├── StructuralOutliner.swift# Multi-language symbol outline extractor
│   │   ├── WorkspaceSnapshotter.swift # ≤1 KB 2-level layout & scripts snapshot
│   │   ├── ParallelToolScheduler.swift # Structured-concurrency disjoint-path scheduler
│   │   ├── Microcompactor.swift    # 5-min ephemeral cache-TTL stale result trimmer
│   │   ├── TokenBenchmarkAnalyzer.swift # Offline model-io-*.jsonl telemetry analyzer
│   │   ├── ZCodeStorage.swift      # ~/.zcode/v2/setting.json + read-only SQLite3 tasks + Keychain
│   │   ├── PtyTerminalSession.swift# Native Darwin forkpty interactive shell
│   │   ├── DirectLLMClient.swift   # URLSession SSE streaming client (Anthropic + OpenAI/Z.AI)
│   │   ├── ZCodeCLIBridge.swift    # Subprocess bridge to local zcode CLI (--output-format stream-json)
│   │   └── NativeAgentEngine.swift # Pure Swift tool-use agent loop with Token Saver pipeline
│   ├── ZCodeCLI/                   # Standalone native CLI (`zcode-swift`)
│   │   └── main.swift              # Subcommands: outline, compact, snapshot, benchmark
│   └── ZCodeMac/                   # Apple HIG SwiftUI + AppKit native macOS app
│       ├── ZCodeMacApp.swift       # App entry, WindowGroup, Settings scene, MenuBar commands
│       ├── AppViewModel.swift      # @MainActor @Observable workspace & conversation coordinator
│       ├── SidebarView.swift       # Translucent macOS sidebar (workspaces, tasks, modes)
│       ├── ConversationView.swift  # Native chat timeline, tool cards, composer, context popover
│       ├── TokenTelemetryView.swift# Live rollout model-io-*.jsonl analytics dashboard
│       ├── OutlineExplorerView.swift# Interactive workspace structural outliner
│       ├── InspectorAndTerminalView.swift # Collapsible workspace inspector & native PTY drawer
│       └── SettingsView.swift      # Native macOS Settings window (Token Saver, Engine, Storage)
├── Tests/
│   └── ZCodeCoreTests/
│       └── ZCodeCoreTests.swift    # Swift Testing / XCTest unit & integration verification
└── scripts/
    └── build-dmg.sh                # Builds release binary, .icns, ad-hoc signed .app, and .dmg
```

---

## 4. Apple Human Interface Guidelines Alignment

- **Layout**: Standard 3-column `NavigationSplitView` with collapsible sidebar (`⌘B`), collapsible inspector (`⌘I`), and toggleable bottom PTY terminal drawer (`⌘T`).
- **Chrome & Materials**: Native macOS unified toolbar (`.windowToolbarStyle(.unified)`), translucent sidebar vibrancy, SF Symbols, system semantic colors (`Color.primary`, `Color.secondary`, `.background`, `.controlBackgroundColor`), and automatic Light/Dark/accent-color adaptation.
- **Typography**: System SF Pro hierarchy with `.monospacedDigit()` (`tabular-nums`) on all token counts, byte sizes, cache percentages, and line numbers; SF Mono for code, diffs, outlines, and terminal output.
- **Controls**: macOS segmented `Picker` for `Standard` | `Token Saver` inside `Settings` (`⌘,`) with progressive-disclosure capability summary, plus a quiet composer `Context Usage` popover showing active `Token Saver` state and a non-intrusive `>150K` `/compact` cue.
- **Keyboard First**: `⌘N` new task, `⌘O` open workspace folder, `⌘,` Settings, `⌘B` sidebar, `⌘I` inspector, `⌘T` terminal, `⌘↩` send prompt, `Esc` cancel stream.

---

## 5. Verification & Packaging Contract

1. `swift test --package-path apps/zcode-mac` verifies:
   - `OutputCompactor` ANSI stripping, passing-line folding, and `±2`-line in-workspace error hydration.
   - `StructuralOutliner` symbol extraction across Swift, TypeScript, Python, Go, Rust, Markdown, and JSON.
   - `WorkspaceSnapshotter` `≤1 KB` byte cap and user-home rejection.
   - `ParallelToolScheduler` concurrent execution for disjoint paths & read-only tools, strict serialization for colliding paths.
   - `Microcompactor` 5-minute TTL alignment (preserves warm cache under 5 min, trims expired results past 5 min).
   - `TokenBenchmarkAnalyzer` parsing of `model-io-*.jsonl` records, batching ratios, per-tool bytes, and cache hit rate.
   - `ZCodeSettingsStore` round-trip preservation of unknown keys in `setting.json`.
   - `ZCodeTaskIndexStore` read-only SQLite3 query compatibility with ZCode's `tasks-index.sqlite` schema.
2. `bash apps/zcode-mac/scripts/build-dmg.sh` produces:
   - `apps/zcode-mac/dist/ZCode.app` (signed with `codesign --force --deep --sign -` and verified with `codesign --verify --deep --strict`).
   - `apps/zcode-mac/dist/ZCode-Native-<version>-mac-arm64.dmg` (`< 10 MB`).
3. Root repository gates (`pnpm architecture:check -- --changed`, `pnpm verify:pre-push`) continue to pass with zero violations.
