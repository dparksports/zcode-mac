import { extractOutline, formatOutline } from "./contract.js";

/** 示例：对内存源码提取符号大纲并格式化。 */
export function exampleQuickOutline(): string {
  const source = "export function greet(name: string) {\n  return `hi ${name}`;\n}\n";
  return formatOutline("demo.ts", extractOutline("demo.ts", source), 3);
}
