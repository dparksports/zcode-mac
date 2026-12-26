/** 设置页 Token 优化档位 UI 模块（Apple HIG + DESIGN.md）。 */
export const tokenOptimizationUiModule = {
  id: "token-optimization-ui",
  requires: ["shared", "ui"],
  provides: ["token-optimization-ui"],
  publicEntrypoints: ["contract.ts"],
} as const;
