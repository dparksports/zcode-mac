# 终端命令输出折叠与诊断位点提取（cli-tool-output-compaction）

纯领域模块（零 IO），为 `tokenOptimizationMode === "saver"` 下的原生 `Bash` 模型可见输出提供确定性降噪：

- `normalizeTerminalOutput` 剥离 ANSI 转义序列、回车覆写进度条与被擦除的空 spinner 帧。
- `foldGreenBuildPhaseLines` 将末尾 15 行保护区之外连续 ≥4 行的已知绿色构建/测试通过行折叠为 1 行摘要，永不吞掉含错误/警告关键词的行。
- `compactBashSuccessOutput` / `compactBashFailureOutput` 对成功和失败输出执行降噪与头尾保留折叠，原始完整流继续由 `Bash` 既有 session artifact 留存。
- `extractDiagnosticErrorSites` 从失败输出中提取前 N 处 `file:line` 编译/测试诊断位点，供 `Bash` 处理器经 `FileSystemPort` 补充 `±2` 行源码上下文。
