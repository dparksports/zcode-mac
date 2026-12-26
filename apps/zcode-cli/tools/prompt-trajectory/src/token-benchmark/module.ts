/** 离线 model-io Token 效率基准分析模块，只读本地记录，不介入运行时状态。 */
export const cliTokenBenchmarkModule = {
  id: "cli-token-benchmark",
  requires: ["zcode-cli"],
  provides: ["cli-token-benchmark"],
  publicEntrypoints: ["contract.ts"],
} as const;
