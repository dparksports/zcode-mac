/** 原生多语言只读符号大纲工具模块。 */
export const cliToolOutlineModule = {
  id: "cli-tool-outline",
  requires: ["cli-tool-output-compaction", "zcode-cli"],
  provides: ["cli-tool-outline"],
  publicEntrypoints: ["contract.ts"],
} as const;
