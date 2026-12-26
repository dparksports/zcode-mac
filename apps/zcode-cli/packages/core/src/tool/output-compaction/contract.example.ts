import { compactBashFailureOutput, compactBashSuccessOutput } from "./contract.js";

/** 示例：在 Token Saver 模式下折叠成功与失败的终端日志。 */
export function exampleCompactBashOutputs() {
  return {
    success: compactBashSuccessOutput("✓ a.test.ts\n✓ b.test.ts\n✓ c.test.ts\n✓ d.test.ts\nDone"),
    failure: compactBashFailureOutput("src/a.ts(10,2): error TS2322: Type mismatch"),
  };
}
