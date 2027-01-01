# ZCode Token Optimization Specification

Status: Approved for phased implementation  
Owner: ZCode Runtime & Desktop/Web UX  
Related References: `AGENTS.md`, `DESIGN.md`, `CONTEXT.md`, `architecture-policy.yaml`

> Note: this fork no longer vendors the CLI TypeScript source. Paths below under `apps/zcode-cli/` refer to upstream [zai-org/ZCode](https://github.com/zai-org/ZCode) (synced through v4.2.0); the Swift equivalents live in `apps/zcode-mac/Sources/ZCodeCore/`.

---

## 1. Background & Product Goals

Empirical analysis of multi-turn coding sessions (documented in `agy-fast`) shows that billable token usage and turn latency are dominated by four structural sources:

1. **Redundant LLM round-trips** caused by fine-grained serial searches, single-hunk/single-file edits, and serial build/lint/test checks.
2. **Fresh uncached input bloat** caused by blind whole-file reads (ZCode `Read` defaults to 2,000 lines / 25,000 tokens) and verbose raw `Bash` build/test logs (up to 30 KB inline without ANSI/spinner stripping or pass-line folding).
3. **Cold-start exploration turns** where turns 1–3 repeatedly inspect top-level directory layout and project scripts (`package.json`, `Makefile`, `Cargo.toml`, etc.) even though ZCode already injects a Git snapshot.
4. **Prompt-cache & schema overhead** when all MCP server schemas load eagerly (`toolSearchMode: "off"` default), or when stale tool results linger after prompt-cache TTL expiration (ZCode's idle microcompact threshold defaults to 60 min instead of cache TTL).

ZCode already solves several bottlenecks natively (local permission evaluation with parallel read-only tool scheduling, `Read` unchanged-file deduplication, hardened session-start Git snapshots, deterministic `en-US` tool ordering, `ephemeral` cache breakpoints, and session artifact persistence). This specification defines a **three-phase optimization program** tailored specifically to ZCode's architecture without duplicating or regressing existing capabilities.

---

## 2. Architecture, Ownership & Layer Boundaries

### 2.1 Single State Owners

| State / Responsibility                                                                                                          | Single Owner                                                                                                                   | Consumers                                                                                                                                                        |
| :------------------------------------------------------------------------------------------------------------------------------ | :----------------------------------------------------------------------------------------------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Persisted user preference `tokenOptimizationMode` (`"standard" \| "saver"`) and `toolSearchMode` (`"auto" \| "local" \| "off"`) | `packages/shared` schema (`app-runtime-preferences.ts`, `validationAppSettings.ts`) + `SettingService` (`packages/services`)   | UI Settings (`packages/ui`), Host runtime preference resolver (`packages/services/src/node.ts`), CLI protocol (`apps/zcode-cli/packages/bootstrap`)              |
| Session runtime optimization profile (`tokenOptimizationMode`)                                                                  | `AgentRuntime` (`apps/zcode-cli/packages/core/src/runtime/`)                                                                   | `Bash` model-content formatter, `Microcompact` policy, `ContextBuilder` dynamic guidance, native `Outline` tool registration, session startup workspace snapshot |
| Pure terminal log compaction & pass-line folding                                                                                | Managed module `cli-tool-output-compaction` (`apps/zcode-cli/packages/core/src/tool/output-compaction`, layer: `domain`)       | `Bash` model-content formatter (`bash-model-content.ts`), `zcode-fast` MCP `run_checks`                                                                          |
| Pure multi-language symbol outliner                                                                                             | Managed module `cli-tool-outline` (`apps/zcode-cli/packages/core/src/tool/outline`, layer: `app` + pure `domain` extractors)   | Native `Outline` built-in tool, `Explore` subagent, `zcode-fast` MCP `quick_outline` / `read_slices`                                                             |
| Bounded workspace layout & script snapshot collector                                                                            | Managed module `cli-workspace-snapshot` (`apps/zcode-cli/packages/adapters/src/context/workspace-snapshot`, layer: `adapters`) | Session bootstrap env/context collection (`adapters/src/context/`)                                                                                               |
| Offline `model-io-*.jsonl` token-efficiency benchmark                                                                           | Managed module `cli-token-benchmark` (`apps/zcode-cli/tools/prompt-trajectory/src/token-benchmark`, layer: `app`)              | `@zcode/prompt-trajectory` CLI (`benchmark:analyze`, `benchmark:compare`)                                                                                        |
| Builtin accelerator plugin `zcode-fast`                                                                                         | `apps/zcode-cli/packages/zcode-fast-plugin` + `OFFICIAL_PLUGIN_DEFINITIONS` (`bootstrap`)                                      | Desktop / Web / CLI Plugin Store (`zcode-plugins-official`)                                                                                                      |

### 2.2 Startup & Turn Event Order (Cache-Prefix Safety)

```text
Session Create / Resume
  └─ Host resolves runtime preferences (toolSearchMode, tokenOptimizationMode)
       ├─ [Once at start] meta_user injects Git snapshot + (if saver) ≤1 KB workspace layout/scripts
       ├─ [Once at start] SessionStart hooks (e.g., zcode-fast) inject additionalContext (≤1.5 KB)
       └─ [Deterministic] Tools sorted via en-US locale; MCP schemas deferred when toolSearchMode != "off"
                          except alwaysLoad: true tools

Turn Loop (desktop-continuous & web-remote-replayable share same AgentRuntime owner)
  ├─ Pre-request: Microcompact checks token pressure OR idle gap
  │    └─ In "saver" mode, idleThresholdMinutes = 5 (only clears old Read/Bash/Grep/Edit outputs
  │       after ephemeral prompt-cache TTL has already expired → zero warm-cache invalidation)
  ├─ Tool Execution:
  │    ├─ Read-only / concurrentSafe tools (Read, Outline, Grep, Glob, read-only MCP) run in parallel
  │    ├─ Edit / Write on disjoint normalized workspace paths run in parallel; same-path calls serialize
  │    └─ Bash output in "saver" mode: full raw output stays in session artifact; model-visible output
  │       applies ANSI/spinner normalization + green build/pass folding + Head-Tail failure folding
  │       + bounded ±2-line compiler error source hydration
  └─ Post-request: ModelRequestMetricsFact emitted to contextCompositionClient → UI Context Popover
```

---

## 3. Phased Deliverables

### Phase 1: Fast Wins (Offline Benchmark + Official Builtin Plugin `zcode-fast`)

#### 1.1 Offline `model-io-*.jsonl` Token-Efficiency Benchmark

- Located in `apps/zcode-cli/tools/prompt-trajectory/src/token-benchmark/` (managed module `cli-token-benchmark`).
- 100% offline analysis of ZCode `model-io-*.jsonl` logs (`~/.zcode/cli/rollout/` and `~/.zcode/cli/debug/`).
- Supported operations:
  - `analyze`: summarizes one or more `model-io-*.jsonl` files or directories (`--local`, `--recent <n>`, `--since <iso>`, `--query-source <name>`, `--json`).
  - `compare`: compares `--before <path>` vs `--after <path>` with percentage deltas.
- Action-normalized metrics:
  - **Logical actions**: expands batched calls (`batch_search.queries.length`, `quick_outline.paths.length`, `read_slices` items, `run_checks.commands.length`, `ApplyPatch` file sections) while single built-in calls count as `1`.
  - **LLM turns / 10 logical actions**
  - **Prompt cache hit rate** (`cacheRead / (input + cacheRead + cacheWrite)`) and **Prefix Alignment** (`sum(cacheRead) / sum(prevTotalContext)` on continuous same-model non-compacted turns with inter-turn gap ≤60 s and prior context ≥10k).
  - **Uncached fresh input tokens / logical action**
  - **Estimated billable quota / logical action** (default weighting `1.0×` uncached input, `0.1×` cache read, `5.0×` output; configurable).
  - **Top tool-output byte contributors** by tool name.

#### 1.2 Official Builtin Plugin `zcode-fast`

- Package: `apps/zcode-cli/packages/zcode-fast-plugin/` registered in `OFFICIAL_PLUGIN_DEFINITIONS` as `zcode-fast` (`defaultEnabled: false`, category `developer-tools`, en-US & zh-CN Store Listing, `requiredSeedPaths` enforced).
- `.zcode-plugin/plugin.json` + `.mcp.json` (`"alwaysLoad": true`) using `${CLAUDE_PLUGIN_ROOT}`.
- Zero-runtime-dependency local stdio MCP server (`dist/mcp-server.mjs`) exposing 4 tools (omitting file-mutating `apply_edits` so ZCode's native `performFileMutation` rewind checkpoints and diff UI are never bypassed):
  1. `batch_search`: up to 20 concurrent heterogeneous `text` | `regex` | `symbol` (definition-first) | `glob` | `fuzzy` | read-only `git` queries, `rg` with pure-Node fallback, lockfile/minified filtering, water-filled `≤8,800` UTF-8 byte cap + spill-to-cache rotation (`~/.zcode/cache/zcode-fast/spills/`, 2 MiB/file cap, 20-file FIFO, 24 h TTL).
  2. `quick_outline`: up to 40 files, multi-language symbol outlines + `mode: "skeleton"`, mtime/inode LRU cache (256 entries).
  3. `read_slices`: outlines + symbol body lookups (`path::Symbol,Class.method`) + tiny targeted line slices under `≤8,800` UTF-8 bytes.
  4. `run_checks`: up to 12 concurrent build/lint/test commands, bounded worker pool, `CI=1` default (when unset), ANSI/spinner normalization, green build/pass folding, Head-Tail failure folding, ±2-line source hydration, spill-to-cache.
  - Read-only tools declare MCP annotations `{ readOnlyHint: true, destructiveHint: false, idempotentHint: true }` and `_meta["anthropic/alwaysLoad"]: true`.
- `hooks/hooks.json` (`SessionStart`, matcher `"startup|clear|compact"`):
  - Emits ZCode native `hookSpecificOutput.additionalContext` (`≤1,500` UTF-8 bytes).
  - Injects **delta-only** workspace layout (2-level tree + detected scripts/manifests — never duplicating ZCode's native Git snapshot) plus compact ZCode-specific routing & `>150k` image-delegation rules.
  - Protected by 250 ms scan deadline, home/system-root skip list, and fail-open exit `0`.
- `skills/token-efficiency/SKILL.md`: structured guidance for outline-first exploration, batched checks, and long-context hygiene.

---

### Phase 2: Native ZCode CLI Runtime Optimizations

1. **Independent `ToolSearch` mode (preserves `TS11` E2E contract)**:
   - Keep `DEFAULT_APP_TOOL_SEARCH_MODE` as `"off"` in `"standard"` mode because `conversation-session-toolsearch-settings.test.ts` (`TS11`) and the in-app notice explicitly document that native ToolSearch can cause cache invalidation on some providers.
   - Keep `toolSearchMode` as its own single owner in Settings while surfacing a clear hint inside the `Token Saver` progressive-disclosure summary when users run multiple MCP servers (recommending `ToolSearch: Auto` for compatible Anthropic/deferred setups without mutating `toolSearchMode` behind the user's back).
2. **Runtime `tokenOptimizationMode` (`"standard" | "saver"`, default `"standard"`)**:
   - Flows end-to-end from `appSettingsSchema` → `SettingService` → Host `resolveSessionRuntimePreferences` → ZCode Protocol v4 runtime preferences → `AgentRuntimeConfig` (and CLI flag `--token-optimization <standard|saver>`).
   - `"standard"` preserves existing default byte-for-byte tool output behavior for existing tests and users who want full verbose logs.
   - `"saver"` enables all Phase 2 & Phase 3 runtime optimizations below.
3. **Smart `Bash` Output Folding & Compiler Error Hydration**:
   - Managed domain module `apps/zcode-cli/packages/core/src/tool/output-compaction/`:
     - `normalizeTerminalOutput`: strips ANSI CSI/OSC escapes and `\r` progress/spinner overwrites.
     - `foldGreenBuildPhaseLines`: collapses contiguous runs (≥4 lines) of known passing build/test progress lines (Vite/Rollup/esbuild/Webpack, pnpm/npm/Turbo, Vitest/Jest/Pytest/Go/Cargo/Maven) outside the protected final 15 lines.
     - `compactBashSuccessOutput` / `compactBashFailureOutput`: applies Head-Tail folding, strips noisy structured info JSON logs and Maven help footers, enforces tight inline budget (`≤12,000` chars in `"saver"` mode while full raw output remains in the session artifact).
     - `hydrateErrorSourceContext`: extracts up to 3 unique `file:line` error diagnostics inside the workspace root and appends `±2` source lines (strictly capped at 1,500 chars) so the model can fix compiler/test failures without a follow-up `Read` turn.
4. **Native `Outline` Read-Only Tool + `Explore` Subagent Access**:
   - Managed module `apps/zcode-cli/packages/core/src/tool/outline/` providing multi-language symbol outline & skeleton extraction (TS/JS, Vue/Svelte/HTML, CSS/SCSS, Python, Go, Rust, C/C++/Java/Kotlin/C#/Swift, Shell, Makefile, SQL, Markdown, JSON/YAML) with mtime/size cache.
   - Registered as a native read-only built-in tool (`Outline`: `readOnly: true`, `concurrentSafe: true`, `needsApproval: false`) when `tokenOptimizationMode === "saver"` (or explicitly enabled) and exposed to `Explore` subagents alongside concise prompt guidance.
5. **Disjoint-Path Parallel `Edit`/`Write` Scheduling**:
   - Extend `ToolScheduler` (`apps/zcode-cli/packages/core/src/tool/scheduler.ts`) with optional `mutationResourceKey` support so multiple `Edit`/`Write` calls targeting **different** normalized workspace paths can execute in the same parallel group while edits to the **same** path (or tools without a resource key, such as `Bash`) remain strictly serialized.
6. **Native Workspace Layout & Scripts Snapshot (Once-Per-Session)**:
   - Managed adapter module `apps/zcode-cli/packages/adapters/src/context/workspace-snapshot/` producing a bounded `≤1,024` byte 2-level directory tree + detected project scripts/manifests (with 250 ms circuit-breaker and home/system-root guard).
   - Attached once in `meta_user` context alongside the existing Git snapshot when `tokenOptimizationMode === "saver"`, preserving prompt-cache prefix stability.

---

### Phase 3: Long-Session Hygiene & Apple HIG-Compliant UI

1. **Cache-TTL-Aligned Microcompaction & Long-Context Multimodal Guidance**:
   - When `tokenOptimizationMode === "saver"`:
     - Align time-based microcompaction idle threshold in `AgentRuntime` to **5 minutes** (matching ephemeral prompt-cache TTL so old bulky tool outputs are cleared _only_ after cache expiry, avoiding warm-cache invalidation while shrinking every subsequent re-cached turn).
     - Append a concise token & multimodal hygiene section in `ContextBuilder` (`dynamic-sections.ts`): outline-first exploration on large/unknown files, batched verification, and delegating bulk or `>150k`-context image/screenshot audits to text-only subagents.
2. **UI Design Rules — Harmonizing Apple HIG with `DESIGN.md`**:
   - **Typography & Tokens (non-negotiable `DESIGN.md` contract)**:
     - Exclusively `text-ui-xl`, `text-ui-lg`, `text-ui-base`, `text-ui-caption`, `text-ui-sm`, `text-ui-xs`; zero `text-sm`/`text-xs`/arbitrary font sizes; `tabular-nums` for numeric metrics.
     - Exclusively semantic color tokens (`bg-card`, `bg-surface`, `bg-tag`, `text-foreground`, `text-foreground-subtle`, `text-foreground-subtlest`, `border-card-border`); zero raw colors or decorative semantic fills.
     - Radius follows `DESIGN.md` container nesting (`rounded-xl` cards → `rounded-lg` controls → `rounded-md` items; `rounded-full` strictly for deliberate pills like `SettingsSegmentedTabs`).
   - **Apple HIG Principles Applied**:
     - **Clarity & Direct Manipulation (Settings → Agent Behavior)**:
       - Place **Token Optimization** in a clean grouped inset `SettingsGroupCard` using the existing macOS-style segmented control (`SettingsSegmentedTabs`: `Standard` vs. `Token Saver`).
       - Provide a concise 1-line plain-language description (no marketing copy, no exclamation marks).
       - **Progressive Disclosure**: when `Token Saver` is active, reveal a quiet, structured inline summary (`border-t border-border/60 pt-3`) listing the active behaviors in scannable rows with subtle secondary labels—so users know _exactly_ what changed without cluttering the `Standard` view.
     - **Deference & Information Hierarchy (Composer Context Usage Popover)**:
       - In `packages/ui/src/chat-input-toolbar/contextUsage.tsx`, display an unobtrusive **Token Saver** `bg-tag text-ui-xs` pill alongside the Context heading when active, and surface the real prompt-cache hit rate clearly with `tabular-nums` whenever provider cache metrics are available (keeping text labels alongside any tone so state is never encoded by color alone).
       - When context usage reaches `≥150k` tokens (or high window pressure) and a compact action is available, show a calm inline helper note suggesting `/compact` to keep turns fast and cache-efficient.
     - **Accessibility & Localization**:
       - Full keyboard support (Tab / Arrow keys / Enter / Space), native focus styles preserved (no `!important` outline overrides).
       - Complete translations in `en-US.ts` and `zh-CN.ts` (other locales inherit `en-US` via `LOCALE_MESSAGES`); layouts tolerate longer translations without brittle truncation.
       - Verified in both **Zai Light** and **Zai Dark** and across desktop (`1200px`) and narrow/compact-web (`390px`).

---

## 4. Acceptance Criteria & Verification Matrix

1. **CLI & Tool Regression Suites**:
   - `@zcode/prompt-trajectory`: Vitest tests for `token-benchmark` (`analyze`, `compare`, logical action expansion, prefix alignment calculation, billable quota math).
   - `@zcode/zcode-fast-plugin`: Vitest tests for stdio MCP handshake, `batch_search`, `quick_outline`, `read_slices`, `run_checks`, output compaction, spill rotation, and `SessionStart` delta hook.
   - `@zcode/core` & `@zcode/adapters`: Vitest tests for `output-compaction` (ANSI/spinner stripping, pass folding, Head-Tail folding, error hydration), `outline` extractors & tool handler, `ToolScheduler` disjoint-path parallel scheduling, `workspace-snapshot` (tree + scripts + 250 ms guard + home-dir skip), and `microcompact` 5-min idle threshold in `saver` mode.
   - `@zcode/bootstrap`: Official plugin seed validation test includes `zcode-fast` cleanly.
2. **Repository-Wide Gates (Mandatory per `AGENTS.md`)**:
   - `pnpm typecheck`
   - `pnpm lint` (including Oxlint `react/exhaustive-deps` and `react/rules-of-hooks` audit on touched React files)
   - `pnpm architecture:check --changed` (zero new violations; all new source directories registered as managed modules)
   - `pnpm fmt:check` on modified files
   - `pnpm test:architecture`
