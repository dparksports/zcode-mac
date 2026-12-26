# Token 优化设置 UI 模块（token-optimization-ui）

在「设置 → 行为与工具」中提供遵循 Apple HIG 与 `DESIGN.md` 的 Token 优化档位切换组件。

- 单一状态来源：组件完全受控，读写经由外层 `useSettings` / `SettingService` 的 `tokenOptimizationMode`。
- 采用 macOS 风格分段控件（复用 `SettingsSegmentedTabs`）在 `Standard` 与 `Token Saver` 之间直接切换。
- 渐进披露：仅在选中 `Token Saver` 时展开安静的内嵌摘要面板（`rounded-lg bg-surface`），清楚说明已启用的 4 项运行时优化及多 MCP 场景下配合 `ToolSearch` 的提示。
- 严格遵守 `DESIGN.md` 字体标尺（`text-ui-*`）、语义色令牌、圆角嵌套层级及双语/多端响应式约束。
