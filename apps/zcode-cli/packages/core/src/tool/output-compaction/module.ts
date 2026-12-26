/** Bash 终端输出纯领域折叠模块，无外部 IO 与状态依赖。 */
export const cliToolOutputCompactionModule = {
  id: "cli-tool-output-compaction",
  requires: ["zcode-cli"],
  provides: ["cli-tool-output-compaction"],
  publicEntrypoints: ["contract.ts"],
} as const;
