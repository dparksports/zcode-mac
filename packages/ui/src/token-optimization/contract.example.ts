import { TokenOptimizationSettingRow, type TokenOptimizationSettingRowProps } from "./contract.js";

/** 示例：准备 TokenOptimizationSettingRow 的受控属性契约。 */
export function exampleTokenOptimizationProps(
  onModeChange: TokenOptimizationSettingRowProps["onModeChange"],
): { component: typeof TokenOptimizationSettingRow; props: TokenOptimizationSettingRowProps } {
  return {
    component: TokenOptimizationSettingRow,
    props: { mode: "saver", onModeChange },
  };
}
