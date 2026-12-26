/** ZCode 官方 Token 加速插件：本地 stdio MCP 与 SessionStart 增量快照。 */
export const zcodeFastPluginModule = {
  id: "zcode-fast-plugin",
  requires: [],
  provides: ["zcode-fast-plugin"],
  publicEntrypoints: ["contract.ts"],
} as const;
