/** 会话启动期 2 层工作区布局与脚本快照适配器模块。 */
export const cliWorkspaceSnapshotModule = {
  id: "cli-workspace-snapshot",
  requires: [],
  provides: ["cli-workspace-snapshot"],
  publicEntrypoints: ["contract.ts"],
} as const;
