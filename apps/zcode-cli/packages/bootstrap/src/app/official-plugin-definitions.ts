import { ZCODE_OFFICIAL_PLUGIN_MARKETPLACE } from "@zcode/contracts";

export interface OfficialPluginListingSeed {
  displayName?: string;
  displayName_i18n?: Record<string, string>;
  description_i18n?: Record<string, string>;
  category?: string;
  author?: { name: string; url?: string };
  icon?: string;
  homepage?: string;
  privacyPolicy?: string;
  termsOfService?: string;
  heroImage?: string;
  examplePrompts?: string[];
  examplePrompts_i18n?: Record<string, string[]>;
}

export const OFFICIAL_BROWSER_USE_PLUGIN_NAME = "browser-use";
export const OFFICIAL_BROWSER_USE_PLUGIN_ID = `${OFFICIAL_BROWSER_USE_PLUGIN_NAME}@${ZCODE_OFFICIAL_PLUGIN_MARKETPLACE}`;
export const OFFICIAL_VISUALIZE_PLUGIN_ID = `visualize@${ZCODE_OFFICIAL_PLUGIN_MARKETPLACE}`;
export const OFFICIAL_NODE_REPL_HOST_PLUGIN_NAME = "node-repl-host";
export const OFFICIAL_NODE_REPL_HOST_PLUGIN_ID = `${OFFICIAL_NODE_REPL_HOST_PLUGIN_NAME}@${ZCODE_OFFICIAL_PLUGIN_MARKETPLACE}`;
export const OFFICIAL_CUA_PLUGIN_NAME = "computer-use";
export const OFFICIAL_CUA_PLUGIN_ID = `${OFFICIAL_CUA_PLUGIN_NAME}@${ZCODE_OFFICIAL_PLUGIN_MARKETPLACE}`;

export interface OfficialPluginDefinition {
  componentTypes?: readonly string[];
  defaultEnabled?: boolean;
  listing?: OfficialPluginListingSeed;
  hostMcpServerNames?: readonly string[];
  buildIdentityPath?: string;
  name: string;
  requiredSeedPaths?: readonly string[];
  rootCandidates: readonly string[];
  runtimeTopLevelPaths?: readonly string[];
  version: string;
}

const ZAI_AUTHOR = { name: "Z.ai", url: "https://z.ai" } as const;

export const OFFICIAL_NODE_REPL_HOST_REQUIRED_SEED_PATHS = ["dist/mcp/server.js"] as const;
const NODE_REPL_HOST_BUILD_IDENTITY_PATH = "dist/build-identity.json";

export const OFFICIAL_OFFICE_INVOCATION_PATHS = [] as const;
export const OFFICIAL_OFFICE_VIEWER_RUNTIME_PATHS = [] as const;
export const OFFICIAL_BROWSER_USE_REQUIRED_SEED_PATHS = [] as const;
export const OFFICIAL_CUA_REQUIRED_SEED_PATHS = [] as const;
export const OFFICIAL_ZCODE_GUIDE_REQUIRED_SEED_PATHS = [] as const;
export const OFFICIAL_DESIGN_REQUIRED_SEED_PATHS = [] as const;

export const OFFICIAL_PLUGIN_DEFINITIONS: readonly OfficialPluginDefinition[] = [
  {
    name: OFFICIAL_NODE_REPL_HOST_PLUGIN_NAME,
    defaultEnabled: false,
    rootCandidates: [
      "packages/node-repl-host",
      "../node-repl-host",
      "../../node-repl-host",
      "../../../node-repl-host",
    ],
    requiredSeedPaths: OFFICIAL_NODE_REPL_HOST_REQUIRED_SEED_PATHS,
    buildIdentityPath: NODE_REPL_HOST_BUILD_IDENTITY_PATH,
    version: "0.7.2",
  },
  {
    // Token 与轮次加速内置插件：含本地 stdio MCP 与 SessionStart 增量工作区快照，
    // 遵循「MCP 插件默认关闭，由用户在插件商店按需启用」产品约定。
    name: "zcode-fast",
    defaultEnabled: false,
    listing: {
      author: ZAI_AUTHOR,
      category: "developer-tools",
      displayName: "ZCode Fast",
      displayName_i18n: { "zh-CN": "ZCode Fast" },
      description_i18n: {
        "zh-CN": "Token 与轮次加速器：批量搜索、多语言符号大纲、精准切片读取与并发折叠检查。",
      },
      examplePrompts: [
        "Outline the core modules in this repository before reading implementation details",
        "Run typecheck and lint concurrently with compact output",
      ],
      examplePrompts_i18n: {
        "zh-CN": [
          "先提取本仓库核心模块的符号大纲，再按需读取关键实现",
          "并发执行类型检查和代码规范检查并折叠通过日志",
        ],
      },
    },
    rootCandidates: [
      "packages/zcode-fast-plugin",
      "../zcode-fast-plugin",
      "../../zcode-fast-plugin",
      "../../../zcode-fast-plugin",
    ],
    requiredSeedPaths: [
      ".mcp.json",
      "dist/mcp-server.mjs",
      "dist/session-start.mjs",
      "hooks/hooks.json",
      "skills/token-efficiency/SKILL.md",
    ],
    version: "0.1.0",
  },
];

export const DEFAULT_ENABLED_OFFICIAL_PLUGIN_IDS: ReadonlySet<string> = new Set(
  OFFICIAL_PLUGIN_DEFINITIONS.filter((definition) => definition.defaultEnabled).map(
    (definition) => `${definition.name}@${ZCODE_OFFICIAL_PLUGIN_MARKETPLACE}`,
  ),
);

export function resolveOfficialPluginNameByHostMcpServerName(
  serverName: string,
): string | undefined {
  return OFFICIAL_PLUGIN_DEFINITIONS.find((definition) =>
    definition.hostMcpServerNames?.includes(serverName),
  )?.name;
}
