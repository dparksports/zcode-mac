import { resolveWorkspaceLayoutSnapshot } from "./contract.js";

/** 示例：异步采集工作区 2 层目录布局与脚本摘要。 */
export async function exampleWorkspaceSnapshot(cwd: string) {
  return resolveWorkspaceLayoutSnapshot(cwd);
}
