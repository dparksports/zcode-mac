# 原生符号大纲工具（cli-tool-outline）

应用层只读工具模块，通过注入的 `FileSystemPort` 提取最多 40 个文件的多语言符号大纲或骨架签名，天然兼容本地与远程工作区，免审批并行执行。

- 仅在 `tokenOptimizationMode === "saver"` 时注册为内置工具 `Outline`，同时对 `Explore` 子代理可见。
- 纯提取函数位于 `extract.ts`；工具处理器 `tool.ts` 不直接访问 `node:fs`，全部经 `FileSystemPort` 与 `resolveWorkspacePath` 执行边界校验。
- 内联返回按 UTF-8 字节水填充截断在 ≤10,000 B，引导模型先定位行号范围再用 `Read(offset, limit)` 精准读取。
