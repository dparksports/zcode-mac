# 工作区布局与脚本快照（cli-workspace-snapshot）

适配器层模块，在会话初始化时一次采集工作区 2 层目录树与常用构建/测试脚本（≤1,024 字节），与已有 `git-snapshot.ts` 互补，消除会话前 3 轮的冷启动 `ls`/`find`/`package.json` 探索轮次。

- 严格 250ms 扫描熔断，跳过 `$HOME`、文件系统根目录及 `.git`/`node_modules`/`dist` 等忽略目录。
- 仅在会话初始化阶段执行一次，不修改历史上下文，保持 Prompt Cache 前缀对齐。
