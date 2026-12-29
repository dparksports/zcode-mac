# ZCode Native macOS App (`apps/zcode-mac`) Specification

## 1. Purpose & Design Goals

`apps/zcode-mac` delivers a **zero-Electron, zero-Chromium, zero-Node** native Apple Silicon macOS application written in Swift 6, SwiftUI, and AppKit. It eliminates both the ~930 MB Electron/Chromium footprint and any runtime dependency on an external `node` or `mise` installation while remaining compatible with existing ZCode workspaces (`~/.zcode/`).

### Hard Efficiency Budgets

| Metric                              | Target                                                                                                 |
| ----------------------------------- | ------------------------------------------------------------------------------------------------------ |
| External Swift package dependencies | `0` (Apple system frameworks only: SwiftUI, AppKit, Foundation, Security, CryptoKit, SQLite3, Darwin, PDFKit, Vision, CoreGraphics, ImageIO, UniformTypeIdentifiers, WebKit, Network) |
| External runtime dependencies       | `0` (no Node.js, no Electron, no Chromium required for default Pure Swift Agent mode)                  |
| Unpacked `ZCode Native.app` bundle  | `< 15 MB`                                                                                              |
| Compressed `.dmg` installer         | `< 10 MB`                                                                                              |
| Cold launch to interactive UI       | `< 200 ms`                                                                                             |
| Idle memory footprint               | `< 80 MB`                                                                                              |

---

## 2. State Ownership & Data Compatibility

| State / Data                                                                                         | Owner                                                   | Persistence Path                                                | Access Mode                                                                                |
| ---------------------------------------------------------------------------------------------------- | ------------------------------------------------------- | --------------------------------------------------------------- | ------------------------------------------------------------------------------------------ |
| App preferences (`tokenOptimizationMode`, `toolSearchMode`, `recentProjects`, `lastActiveWorkspace`) | `ZCodeSettingsStore`                                    | `~/.zcode/v2/setting.json`                                      | Atomic read/write, preserving all unknown keys written by ZCode Electron/CLI               |
| Workspace projects & task index                                                                      | ZCode Electron / CLI (read by `ZCodeTaskIndexStore`)    | `~/.zcode/v2/tasks-index.sqlite`                                | Read-only SQLite3 (`SQLITE_OPEN_READONLY`) via system `/usr/lib/libsqlite3.dylib`          |
| Historical CLI/Electron conversation messages                                                        | ZCode CLI (read by `ZCodeTaskIndexStore`)               | `~/.zcode/cli/db/db.sqlite`                                     | Read-only SQLite3 (`SQLITE_OPEN_READONLY`) — never mutates CLI's 76-trigger schema         |
| Native Swift projects, conversations & tool history                                                  | `NativeSessionStore`                                    | `~/.zcode/native/sessions.sqlite`                               | Read/write SQLite3 (WAL mode: `native_projects`, `native_sessions`, `native_subagents`) owned exclusively by `ZCode Native`; supports soft-hide (`hidden = 1`), restore (`hidden = 0`), permanent delete of native project & session rows, and persisted subagent runs reconciled from stale `running`/`queued` to `interrupted` on launch (never touches Electron/CLI DBs or files on disk) |
| Rollout telemetry trajectories                                                                       | ZCode CLI / `ZCodeCore`                                 | `~/.zcode/cli/rollout/model-io-*.jsonl`                         | Read-only streaming analyzer (`TokenBenchmarkAnalyzer`)                                    |
| Native OAuth tokens & provider API keys                                                              | `ZCodeAuthStore` (`KeychainSecretStore`)                | `~/.zcode/native/vault.enc` + `~/.zcode/native/vault.key` (`0600` AES-256-GCM) | Zero-prompt owner-only encrypted local vault loaded once into process memory (no macOS Keychain CDHash re-prompts across ad-hoc rebuilds); non-secret OAuth profile metadata (`name`/`email`/`userID`) stored in `UserDefaults` |
| Existing ZCode Electron/CLI encrypted credentials (optional import)                                  | ZCode Electron/CLI (read by `ZCodeCredentialCipher`)    | `~/.zcode/v2/credentials.json` + Keychain / `credential-secret` | Read-only `CryptoKit` AES-256-GCM decryption (`enc:v2:os:`, `enc:v2:env:`, `enc:v1:`)      |
| Native macOS UI preferences (provider preset, base URL, model, engine mode, remote control mode/read-only/relay URL/device MID/SID) | `UserDefaults` (`com.dparksports.zcode.mac`)            | macOS standard defaults                                         | Local UI config; default `engineMode` is `nativeSwiftDirect`, default `remoteControlMode` is `cloudRelay` (disabled by default until started; pairs via `remote-relay-v2` HTTP registration + `zcodeJwt` + `wss://zcode.z.ai/api/v1/remote/ws2`) |
| Remote control pairing token                                                                         | `KeychainSecretStore` (`remote_control_token`)          | `~/.zcode/native/vault.enc` + `~/.zcode/native/vault.key` (`0600` AES-256-GCM) | Random 256-bit hex token for Local LAN companion server; Cloud Relay uses one-time tokens minted via `POST /api/v1/remote/token` using `ZCodeNativeAuthStore.loadZCodeJWT()` |

---

## 3. Pure Swift Execution & Auth Architecture

### 3.1 Execution Flow (Single Owner: `AppViewModel` → `NativeAgentEngine`)

```text
User Prompt (SwiftUI Composer)
  │
  ├─ Built-in instant commands (!cmd, /outline, /snapshot, /compact, /benchmark)
  │
  └─ Default: Pure Swift Agent Engine (zero Node)
       ├─ Resolve auth (Keychain API key / OAuth Coding Plan PAT / env fallback)
       ├─ Build prompt prefix (WorkspaceSnapshotter ≤1 KB + AGENTS.md + Token Saver rules)
       ├─ Microcompactor (5-min ephemeral cache-TTL stale tool trimming in Saver mode)
       └─ Multi-turn Agent Loop (DirectLLMClient ↔ ParallelToolScheduler ↔ NativeWorkspaceTools)
            ├─ Stream SSE text deltas, reasoning deltas, tool_use / tool_calls, and token usage
            ├─ Partition tool batch into waves (disjoint-path parallel in Saver mode)
            ├─ Execute native Swift tools: Read (text + PDFKit/Vision OCR for `.pdf`), Outline, Glob, Grep, Edit, Write, Bash, Agent
            │    ├─ Interaction mode guard (.ask = read-only, .plan = read-only + safe Bash, .build = full)
            │    ├─ Concurrent subagents via `Agent` tool (capped concurrency, read-only tool allowlist or shared path-lock isolation, strict terminal state machine, persisted in `native_subagents` for resume after stop/restart)
            │    └─ Bash safety guard + OutputCompactor (±2-line error hydration)
            └─ Feed compacted tool results back until end_turn / cancellation / max-turn guard
```

### 3.2 Providers & Native Authentication (`ZCodeAuth.swift`)

Supported built-in presets in `DirectProviderKind`:

| Preset              | Protocol                    | Default Endpoint                                          | Default Model | Auth Sources                                                                 |
| ------------------- | --------------------------- | --------------------------------------------------------- | ------------- | ---------------------------------------------------------------------------- |
| `zaiCodingPlan`     | Anthropic Messages API      | `https://api.z.ai/api/anthropic/v1/messages`              | `GLM-5.4`     | Native Browser OAuth (`zai`) → Coding Plan PAT, Keychain API key, `ZAI_API_KEY`; picker shows latest 3 canonical GLM models (`GLM-5.4`, `GLM-5.3`, `GLM-5.3-Flash`) matching `4.2.0` (`official-glm-model-id.ts`) |
| `bigmodelCodingPlan`| Anthropic Messages API      | `https://open.bigmodel.cn/api/anthropic/v1/messages`      | `GLM-5.4`     | Native Browser OAuth (`bigmodel`) → Coding Plan PAT, Keychain API key, `BIGMODEL_API_KEY`; picker shows latest 3 canonical GLM models (`GLM-5.4`, `GLM-5.3`, `GLM-5.3-Flash`) matching `4.2.0` (`official-glm-model-id.ts`) |
| `anthropic`         | Anthropic Messages API      | `https://api.anthropic.com/v1/messages`                   | `claude-sonnet-4-20250514` | Keychain API key, `ANTHROPIC_API_KEY`                           |
| `openAICompatible`  | OpenAI Chat Completions API | `https://api.openai.com/v1/chat/completions`              | `gpt-4.1`     | Keychain API key, `OPENAI_API_KEY`                                           |

- **Browser OAuth Flow (`ZCodeOAuthClient`):**
  1. `POST https://zcode.z.ai/api/v1/oauth/cli/init` with random 32-byte hex `pollToken` (`Authorization: Bearer <pollToken>`, body `{"provider":"zai"|"bigmodel"}`).
  2. Open `authorize_url` in user's default browser (`NSWorkspace.shared.open`).
  3. Poll `GET https://zcode.z.ai/api/v1/oauth/cli/poll/{flow_id}` until `status == "ready"`, `failed`, timeout, or cancellation.
  4. For `zai`, exchange the OAuth token via `POST https://api.z.ai/api/auth/z/login` for the Coding Plan business token.
  5. Save account metadata in `UserDefaults` and tokens in `ZCode Native`'s owner-only `0600` AES-256-GCM local vault (`~/.zcode/native/vault.enc`).
- **Coding Plan PAT Resolution (`CodingPlanPATResolver`):**
  - Resolves organization/project/API key ID via `GET {origin}/api/biz/customer/getCustomerInfo` and `GET/POST {origin}/api/biz/v1/organization/{org}/projects/{proj}/api_keys` (`usageScene: 1`), then mints short-lived PATs via `POST .../api_keys/{id}/access_tokens` with in-memory expiry caching (refreshing 120s before expiry).
- **Coding Plan Quota & Login Probe (`CodingPlanQuotaClient` + `zcode-swift probe`):**
  - Persists `zcodeJwtToken` alongside OAuth access tokens in `ZCode Native`'s Keychain (`com.dparksports.zcode.mac`) during Browser OAuth login and read-only `~/.zcode/v2/credentials.json` import.
  - Fetches 5-hour & Weekly limits via `GET {origin}/api/monitor/usage/quota/limit` (bare `Authorization: <PAT or API Key>`, supporting both `TOKENS_LIMIT` and `CREDIT_LIMIT`, envelope `code`/`msg` validation, and automatic Team Plan `?type=2` + `bigmodel-organization`/`bigmodel-project` fallback).
  - Fetches daily **ZCode MCP** quota in parallel via `GET https://zcode.z.ai/api/v1/mcp/usage` (`Authorization: Bearer <zcodeJwt>`, `X-Bigmodel-Authorization: Bearer <loginToken>`, `Bigmodel-Target-Type`), falling back to `TIME_LIMIT` when `zcodeJwt` is absent.
  - Automatically runs a non-sensitive login & quota probe upon sign-in/import/settings save and exposes `zcode-swift probe` for read-only diagnostics (never logs tokens or secrets).
- **One-Click Read-Only Import from `~/.zcode/v2/credentials.json` (`ZCodeCredentialCipher`):**
  - Pure Swift `CryptoKit` (`AES.GCM`, `SHA256`) implementation matching `packages/shared/src/credential-security/systemCredentialCipher.ts`:
    - `enc:v2:os:<24-hex-fp>:<iv>.<tag>.<ct>` (32-byte base64url key from macOS Keychain service `"ZCode Credential Encryption"`, account `SHA256(resolvedPath)`).
    - `enc:v2:env:<24-hex-fp>:<iv>.<tag>.<ct>` (`SHA256(secret)` from `ZCODE_CREDENTIAL_SECRET`, `ZCODE_CREDENTIAL_SECRET_FILE`, or `0600` `~/.zcode/v2/credential-secret`).
    - `enc:v1:<iv>.<tag>.<ct>` (legacy fallback key `SHA256("zcode-credential-fallback:<platform>:<homedir>:<username>")`).
  - Strictly read-only on `~/.zcode/v2/credentials.json` so `ZCode Native` never corrupts or fights locks with Electron/CLI; imported credentials are copied into `ZCode Native`'s own Keychain service.

### 3.3 Optional Hardened CLI Bridge (`ZCodeCLIBridge.swift`)

`ZCodeCLIBridge` remains available as an opt-in backend in **Settings → Engine & API** (not the default). When selected, Node discovery prefers **direct binaries** (`~/.local/share/mise/installs/node/latest/bin/node`, highest semver under `~/.local/share/mise/installs/node/*/bin/node`, `nvm`, `fnm`, `/opt/homebrew/bin/node`, `/usr/local/bin/node`) and Electron's embedded runtime (`/Applications/ZCode.app/Contents/MacOS/ZCode` with `ELECTRON_RUN_AS_NODE=1`) before ever falling back to `~/.local/share/mise/shims/node`, preventing `mise ERROR No version is set for shim: node` across arbitrary workspaces.

---

## 4. Architecture & Modules (`apps/zcode-mac`)

```text
apps/zcode-mac/
├── Package.swift
├── Sources/
│   ├── ZCodeCore/                     # Pure Swift 6 library (0 external packages)
│   │   ├── Models.swift               # Shared Sendable/Codable value types, provider presets, agent events
│   │   ├── ZCodeAuth.swift            # CryptoKit AES-256-GCM cipher, Browser OAuth, Coding Plan PAT resolver
│   │   ├── OutputCompactor.swift      # ANSI/spinner strip, pass folding, ±2-line error hydration
│   │   ├── StructuralOutliner.swift   # Multi-language symbol outline extractor
│   │   ├── WorkspaceSnapshotter.swift # ≤1 KB 2-level layout & scripts snapshot
│   │   ├── ParallelToolScheduler.swift# Structured-concurrency disjoint-path scheduler
│   │   ├── Microcompactor.swift       # 5-min ephemeral cache-TTL stale result trimmer
│   │   ├── TokenBenchmarkAnalyzer.swift # Offline model-io-*.jsonl telemetry analyzer
│   │   ├── ZCodeStorage.swift         # setting.json, RO tasks/history SQLite, NativeSessionStore, Keychain
│   │   ├── PtyTerminalSession.swift   # Native Darwin forkpty interactive shell
│   │   ├── NativeWorkspaceTools.swift # Read (incl. PDFKit/Vision OCR), Outline, Glob, Grep, Edit, Write, Bash, WebSearch, WebFetch + safety classifier
│   │   ├── NativeWebTools.swift       # Pure Swift WebSearch, WebFetch, installed browser detection & graceful URL+Title AppleScript fallback
│   │   ├── BrowserExtensionBridge.swift # Default-closed 127.0.0.1 HTTP bridge for activeTab-only MV3 extension (auto-closes after idle/disconnect)
│   │   ├── NativePDFExtractor.swift   # Pure Swift PDFKit text extraction + automatic Vision OCR fallback
│   │   ├── NativeImageOCR.swift       # Pure Swift ImageIO + Vision OCR for standalone images & JPEG transcoding for Vision Supervisor
│   │   ├── NativeAttachmentProcessor.swift # Off-main-thread bounded-concurrency attachment OCR/PDF processor with live progress & cache
│   │   ├── MarkdownParser.swift     # Pure Swift block Markdown parser (headings, code, lists, tables, images)
│   │   ├── DirectLLMClient.swift      # URLSession SSE streaming + tool_use/tool_calls + retries
│   │   ├── NativeAgentEngine.swift    # Pure Swift multi-turn tool-calling agent loop + Token Saver pipeline
│   │   ├── RemoteControlService.swift # Dual-mode mobile remote control (Official Cloud Relay wss:// + Local LAN NWListener)
│   │   └── ZCodeCLIBridge.swift       # Optional hardened CLI bridge (direct Node / ELECTRON_RUN_AS_NODE)
│   ├── ZCodeCLI/                      # Standalone native CLI (`zcode-swift`)
│   │   └── main.swift                 # Subcommands: outline, compact, snapshot, benchmark, pdf, ocr, ask, probe
│   └── ZCodeMac/                      # Apple HIG SwiftUI + AppKit native macOS app
│       ├── ZCodeMacApp.swift          # App entry, WindowGroup, Settings scene, MenuBar commands
│       ├── AppViewModel.swift         # @MainActor @Observable workspace, auth & conversation coordinator
│       ├── SidebarView.swift          # Hierarchical Project → Tasks sidebar, New Project sheet & context menus
│       ├── ConversationView.swift     # Native chat timeline, reasoning & tool cards, composer, model switcher
│       ├── MarkdownView.swift         # Native SwiftUI block Markdown renderer + Rendered/Raw toggle
│       ├── TokenTelemetryView.swift   # Live rollout model-io-*.jsonl analytics dashboard
│       ├── OutlineExplorerView.swift  # Interactive workspace structural outliner
│       ├── InspectorAndTerminalView.swift # Collapsible workspace inspector & native PTY drawer
│       └── SettingsView.swift         # Native macOS Settings window (Token Saver, Account/Engine, Storage)
├── Tests/
│   └── ZCodeCoreTests/
│       └── ZCodeCoreTests.swift       # Swift Testing unit & integration verification
└── scripts/
    └── build-dmg.sh                   # Builds release binary, .icns, signed .app, and .dmg (< 10 MB gate)
```

---

## 5. Apple Human Interface Guidelines Alignment

- **Layout**: Standard 3-column `NavigationSplitView` with a 3-zone collapsible left sidebar (`⌘B`: top **New task** / **Automations** / **Plugin Marketplace**, scrollable `Task list` with `Projects → Tasks` tree plus a bottom collapsible **Tasks** section for unassigned/default-workspace sessions in `~/.zcode/workspace/default` with a `+` button to create new unassigned tasks, and bottom **User Account Popover** + **Settings gear** that switches the sidebar into an in-app searchable **Settings** navigator with `← Back to workspace` and **Basics / Agent capabilities / Data and statistics** groups), collapsible inspector (`⌘I`), and toggleable bottom PTY terminal drawer (`⌘T`).
- **Chrome & Materials**: Native macOS unified toolbar (`.windowToolbarStyle(.unified)`), `ZCodeTheme` semantic palette (Dark mode `#141519` left sidebar + `#0C0D10` center canvas + `#17181E` elevated cards; Light mode native system semantic colors), SF Symbols, and automatic Light/Dark/accent-color adaptation.
- **Token Saver Pipeline**: `OutputCompactor` (4 KB Saver `Bash` budget + repetitive-line folding + `Grep` file-header grouping + `Glob` directory grouping), `Read` outline-assisted compaction (>120 lines without explicit slice), in-loop rolling `WireHistoryCompactor` (stubs older `wireMessages` tool results beyond the latest 2 waves), 5-min TTL `Microcompactor`, and live **Est. Tokens Saved (%)** breakdown across tool compaction, in-loop microcompaction, and prompt-cache hits.
- **Controls**: macOS segmented `Picker` for `Standard` | `Token Saver`, 4-mode permission popover (**Plan mode**, **Ask before changes**, **Autonomous mode**, **Full access** with amber indicator and inline async tool-approval banner), chronological turn timeline (`AssistantTurnSegment`: interleaved `Thought {duration}`, narration, and grouped tool rows `Ran N commands` / `Explored N items` / `Changed N files`) with right-aligned user bubbles, live/final elapsed timer header (`Working for …` / `Worked for …` / `Stopped`) and collapsible work trace that preserves the final answer, configurable `AgentStepLimit` (`32`/`64` default/`100`/`200`/`Unlimited`) with repeated-call `ToolLoopDetector` and inline one-click **Continue (+32 steps)** banner, isolated zero-lag multiline composer (`ComposerDraftState` + `ComposerBarView`, 3–10 lines) with 30 Hz coalesced `StreamingTurnBuffer` and live streaming tool-call pills (`Calling <Tool>…`), queued-prompt strip with **Queue** / **Send Now** / **Edit** / **Remove** (`SteeringInbox` + clean mid-stream interrupt), warm HTTP/2 `URLSession` + launch PAT/connection pre-warming + Anthropic conversation-boundary `cache_control: ephemeral` prefix caching + `rg`/`git grep` fast-path `Grep`, inline composer `Menu` for mid-session model, provider, and reasoning-effort (`Off`/`Low`/`Medium`/`High`/`Max`) switching (plus `/model <id>`), `+` file/image attachment picker with removable context chips, live Coding Plan **Usage Remaining** ring & hover/click popover (`5 hours`, `Weekly`, `ZCode MCP` via `GET /api/monitor/usage/quota/limit`), cached native block Markdown rendering (`MarkdownBlockParser` + `MarkdownContentView`) with per-message Rendered/Raw toggle and code-block copy buttons, native Sign In with Z.AI / BigModel OAuth buttons + one-click `~/.zcode` credential import in `Settings` (`⌘,`), real **Plugin Marketplace** icons (8 bundled core App PNGs + `entry["icon"]` HTTPS CDN PNGs cached in `~/.zcode/native/plugin-icons/`), and a quiet composer `Context Usage` popover with a non-intrusive `>150K` `/compact` cue.
- **Native PDF & Image OCR + Per-Session Local Toggle (`NativePDFExtractor.swift`, `NativeImageOCR.swift`)**: `Read` (using `offset`/`limit` as 1-based page start/max pages for `.pdf`, and automatic `ImageIO` + `Vision` OCR for `.png`, `.jpg`, `.jpeg`, `.heic`, `.heif`, `.tif`, `.tiff`, `.webp`, `.bmp`, `.gif`) and `zcode-swift pdf|ocr <file>` extract text locally with Y-proximity row grouping for tabular invoices and zero Python/Poppler/Tesseract dependencies. A 2-stage quality scorer keeps clean embedded `PDFKit` text pages (no mojibake/fragmentation, `≥ 32` chars, `≥ 85%` printable) and high-confidence scanned `Vision` OCR pages (`meanConfidence ≥ 0.90`, `≤ 10%` low-confidence lines, no low-confidence numeric/currency lines) strictly local; low-confidence scanned PDF pages (`cloudVisionPageNumbers`) and non-screenshot images default to the cloud vision model (with local OCR text as supervisor context, transcoding `.heic`/`.tiff`/`.bmp` and scanned PDF pages to JPEG). Screenshots (`NativeImageOCR.isScreenshot`) always stay local. A per-session **Local OCR** toggle in the chat composer (`AppViewModel.localExtractionOnly`, **not** in Settings) forces strictly local extraction with zero image bytes sent for the active session.
- **Native Web Search & Dual-Option Browser Access (`NativeWebTools.swift`, `BrowserExtensionBridge.swift`, `EphemeralWebReaderSheet.swift`)**: Exposes read-only `WebSearch` and `WebFetch` tools (`URLSession` + compact HTML-to-Markdown conversion) with an automatic **zero-interrupt off-screen `EphemeralWebRenderer` (`WKWebView` with `WKWebsiteDataStore.nonPersistent()`)** fallback when `WebSearch` (DuckDuckGo Lite) parses 0 results or `WebFetch` encounters a JS-only SPA shell (`looksLikeJSShell`). Each ephemeral render runs with zero cookies/history, zero access to the user's personal browser, a bounded timeout, immediate teardown, and strict non-bypass of CAPTCHAs/anti-bot challenges (still surfacing the one-click Ephemeral Reader prompt when a challenge is detected). A visible **`Browser: Closed` / `Browser: Open`** pill toggle in the chat composer gives non-technical users two zero-bypass options for interactive or authenticated pages: (1) an **Ephemeral In-App Reader** (`WKWebView` with `WKWebsiteDataStore.nonPersistent()`, Back/Forward/Reload navigation, one-click **Share & Close**, and auto-destroyed on close), and (2) a **default-closed `127.0.0.1` `BrowserExtensionBridge`** (`NWListener`, fresh 256-bit token per open, 5-minute auto-close idle timer, instant kill switch) paired with an `activeTab`-only MV3 companion extension (`apps/zcode-mac/Resources/BrowserExtension/` — zero `<all_urls>`, `tabs`, `history`, or `content_scripts`). Before any tool opens the user's browser (`openInBrowser`) or reads the active tab (`readActiveBrowserTab`), `BrowserAccessGate.requestAccess(url:)` presents a native `NSAlert` (`"Unlock browser access for this task?"` with **Unlock for this task** / **Deny**); the grant is **task-wide** (not single-host), short-circuits subsequent calls in the same task, is surfaced honestly in the composer **`Browser: Open`** indicator via `isBrowserAccessTaskGranted` with a one-click **Lock Door Now** action (`lockBrowserAccessNow()`), uses a `@TaskLocal` prompt handler seam for Swift Testing without modal dialogs, and is revoked automatically on `startNewConversation()`, `selectTask()`, `cancelGeneration()`, `closeEphemeralReader()`, and `closeBrowserExtensionBridge()` (flashing the Browser Door locked cue when an active grant is cleared). Denials throw `NativeWebError.browserAccessDenied` (including `WebSearch(openInBrowser: true)`, never swallowed by `try?`) and are matched by `detectBrowserAccessPrompt` to surface the inline `PendingBrowserAccessPrompt` card. Plain `URLSession` fetches (`openInBrowser: false`, `useBrowserTab: false`) never trigger the gate. When AppleScript JS is turned off in Brave/Chrome/Safari, `readActiveBrowserTab` still reads `URL` + `Title` safely and falls back to `URLSession` without modifying browser settings.
- **Keyboard First**: `⌘N` new task, `⌘O` open workspace folder, `⌘,` Settings, `⌘B` sidebar, `⌘I` inspector, `⌘T` terminal, `⌘↩` send prompt, `Esc` cancel stream.

---

## 6. Verification & Packaging Contract

1. `swift test --package-path apps/zcode-mac --disable-xctest --enable-swift-testing` verifies:
   - `OutputCompactor`, `StructuralOutliner`, `WorkspaceSnapshotter`, `ParallelToolScheduler`, `Microcompactor`, `TokenBenchmarkAnalyzer`, `ZCodeSettingsStore`, `ZCodeTaskIndexStore`.
   - `ZCodeCredentialCipher` AES-256-GCM decryption & round-trip for `enc:v2:os:`, `enc:v2:env:`, and legacy `enc:v1:` envelopes, fingerprint mismatch rejection, and invalid ciphertext error handling.
   - `NativeWorkspaceTools` (`Read` incl. PDF text extraction + Vision OCR fallback, `Outline`, `Glob`, `Grep`, `Edit`, `Write`, mode-aware workspace boundary access — vault files always blocked, `.plan` workspace-scoped, `.askBeforeChanges`/`.autonomous` approval-gated outside workspace, `.fullAccess` direct — read-only Bash safety classification, and `.ask`/`.plan`/`.build` mode gating).
   - `DirectLLMClient` Anthropic and OpenAI SSE stream parsing (text deltas, reasoning deltas, incremental `tool_use`/`tool_calls` JSON assembly, usage counters).
   - `NativeAgentEngine` multi-turn tool-calling execution loop with `ParallelToolScheduler` disjoint-path batching and `TokenOptimizationMode.saver` compaction.
   - `NativeSessionStore` CRUD persistence and read-only `ZCodeTaskIndexStore` CLI message history loading.
   - `ZCodeCLIBridge` direct-Node preference over `mise` shims.
2. `bash apps/zcode-mac/scripts/build-dmg.sh` produces:
   - `apps/zcode-mac/dist/ZCode Native.app` (signed with `codesign --force --deep --sign -` and verified with `codesign --verify --deep --strict`, `< 15 MB`).
   - `apps/zcode-mac/dist/ZCode-Native-<version>-mac-arm64.dmg` (`< 10 MB`).
3. Root repository gates (`pnpm architecture:check --changed`, `pnpm typecheck`, `pnpm lint`) pass without regressions.
