# zcode-fast 官方插件模块（zcode-fast-plugin）

提供面向 ZCode 的零运行时依赖本地 stdio MCP 加速服务器与 `SessionStart` 增量工作区快照 Hook。

- 仅暴露只读与检查类组合工具（`batch_search`、`quick_outline`、`read_slices`、`run_checks`），不绕过 ZCode 原生 `Edit`/`Write`/`ApplyPatch` 的文件回退检查点与 Diff 展示。
- `SessionStart` Hook 只注入 ZCode 现有 Git 快照未覆盖的 2 层目录树、项目脚本与紧凑路由指引，带 250ms 扫描熔断与主目录/系统根目录跳过保护。
- 所有内联输出严格受限于 UTF-8 字节预算（默认 8,800 B），超限正文原子写入私有溢出缓存目录并按 FIFO 轮转清理。
