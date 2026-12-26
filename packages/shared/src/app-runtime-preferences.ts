import { z } from "zod";

export const appToolSearchModeSchema = z.enum(["auto", "local", "off"]);
export type AppToolSearchMode = z.infer<typeof appToolSearchModeSchema>;
/**
 * App 设置缺省的 ToolSearch 模式：设置 schema、Host 偏好响应与设置页初始显示都读这一处。
 * 独立 CLI 不读 App 设置，默认值另行定义；旧 Host 协议响应缺字段时仍按 off 解析。
 */
export const DEFAULT_APP_TOOL_SEARCH_MODE: AppToolSearchMode = "off";

export const appTokenOptimizationModeSchema = z.enum(["standard", "saver"]);
export type AppTokenOptimizationMode = z.infer<typeof appTokenOptimizationModeSchema>;
/**
 * App 设置缺省的 Token 优化模式：
 * - standard：保持既有完整输出与默认工具面，向后兼容全部历史行为；
 * - saver：启用原生 Outline 工具、Bash 进度折叠与编译错误上下文补充、不相交路径 Edit/Write 并行、
 *   会话首轮工作区布局快照及 5 分钟缓存 TTL 对齐的 microcompact。
 */
export const DEFAULT_APP_TOKEN_OPTIMIZATION_MODE: AppTokenOptimizationMode = "standard";

export const APP_RUNTIME_PREFERENCES_CHANGED_BROADCAST_CHANNEL = "settings:app-runtime-preferences";
export const ASK_USER_QUESTION_E2E_CLOCK_SCALE_ENV = "ZCODE_E2E_ASK_USER_QUESTION_CLOCK_SCALE";

export const appRuntimePreferencesChangedBroadcastPayloadSchema = z
  .object({
    askUserQuestionAutoResolutionEnabled: z.boolean(),
    modelIoFullRetentionEnabled: z.boolean().default(false),
    pluginAutoRecommendationEnabled: z.boolean().default(false),
  })
  .strict();

export type AppRuntimePreferencesChangedBroadcastPayload = z.infer<
  typeof appRuntimePreferencesChangedBroadcastPayloadSchema
>;
