import { extractSymbolsFromSource, formatFileOutline } from "./contract.js";

/** 示例：提取并格式化 TypeScript 源码的符号大纲。 */
export function exampleExtractOutline(): string {
  const src = "export function sum(a: number, b: number) {\n  return a + b;\n}\n";
  return formatFileOutline("math.ts", extractSymbolsFromSource("math.ts", src), 3, "outline");
}
