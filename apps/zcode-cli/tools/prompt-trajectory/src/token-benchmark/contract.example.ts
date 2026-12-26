import {
  analyzeModelIoSessionEntries,
  aggregateSessionBenchmarks,
  formatBenchmarkMarkdown,
} from "./contract.js";

/** 示例：在内存中分析单会话 model-io 记录并渲染 Markdown 摘要。 */
export function exampleAnalyzeModelIo(): string {
  const session = analyzeModelIoSessionEntries("demo-session", []);
  const report = aggregateSessionBenchmarks([session]);
  return formatBenchmarkMarkdown(report);
}
