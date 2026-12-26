import { isAbsolute, relative, sep } from "node:path";
import { z } from "zod";
import {
  CoreErrorType,
  createCoreError,
  type JsonSchema,
  type TraceContext,
} from "@zcode/contracts";
import { resolveWorkspacePath } from "../path-policy.js";
import type { ToolEntry, ToolHandler } from "../types.js";
import { extractSymbolsFromSource, formatFileOutline } from "./extract.js";

export const OUTLINE_TOOL_NAME = "Outline" as const;

const MAX_OUTLINE_FILES = 40;
const MAX_OUTLINE_MODEL_BYTES = 10_000;
const DEFAULT_OUTLINE_TIMEOUT_MS = 15_000;

export type OutlineMode = "outline" | "skeleton";

export const OutlineInputSchema = z.object({
  paths: z.array(z.string().min(1)).min(1).max(MAX_OUTLINE_FILES),
  mode: z.enum(["outline", "skeleton"]).default("outline").optional(),
});

export type OutlineToolInput = z.infer<typeof OutlineInputSchema>;

export interface OutlineToolOutput {
  mode: OutlineMode;
  fileCount: number;
  text: string;
}

const OutlineOutputSchema = z.object({
  mode: z.enum(["outline", "skeleton"]),
  fileCount: z.number().int().nonnegative(),
  text: z.string(),
});

const OutlineInputJsonSchema: JsonSchema = {
  type: "object",
  properties: {
    paths: {
      type: "array",
      minItems: 1,
      maxItems: MAX_OUTLINE_FILES,
      items: { type: "string" },
      description: "One or more workspace file paths to outline before targeted Read calls.",
    },
    mode: {
      type: "string",
      enum: ["outline", "skeleton"],
      description:
        "'outline' lists symbol names and line ranges; 'skeleton' shows compact signatures.",
    },
  },
  required: ["paths"],
};

const OutlineOutputJsonSchema: JsonSchema = {
  type: "object",
  properties: {
    mode: { type: "string", enum: ["outline", "skeleton"] },
    fileCount: { type: "integer" },
    text: { type: "string" },
  },
  required: ["mode", "fileCount", "text"],
};

const OUTLINE_DESCRIPTION = [
  "Extracts compact multi-language symbol outlines (names, kinds, and [startLine-endLine] ranges) or signatures (`mode: 'skeleton'`) for up to 40 files in one call.",
  "",
  "- Prefer Outline before full-file Read when exploring unfamiliar or large (>500-line) files, or when mapping 3+ files.",
  "- Follow up with Read using exact offset/limit line ranges.",
].join("\n");

export const outlineHandler: ToolHandler = async (input, context) => {
  const parsed = OutlineInputSchema.parse(input);
  const fileSystemPort = context.fileSystemPort;
  if (!fileSystemPort) {
    throw createCoreError(
      CoreErrorType.ConfigurationError,
      "FileSystemPort is not configured for Outline tool",
      {
        context: { toolCallId: context.toolCallId, toolName: OUTLINE_TOOL_NAME },
        recoverable: false,
      },
    );
  }

  const mode: OutlineMode = parsed.mode ?? "outline";
  const trace = {
    traceId: context.traceId,
    spanId: context.spanId,
    parentSpanId: context.parentSpanId,
    sessionId: context.sessionId,
    turnId: context.turnId,
  } as unknown as TraceContext;

  const sections = await Promise.all(
    parsed.paths.map(async (rawPath) => {
      try {
        const resolved = resolveWorkspacePath({
          inputPath: rawPath,
          operation: "read",
          workingDirectory: context.workingDirectory,
          workspaceRoot: context.workspaceRoot,
        });
        const read = await fileSystemPort.readTextFile(
          { path: resolved, trace },
          { signal: context.abortSignal },
        );
        const lineCount = read.content.length === 0 ? 0 : read.content.split(/\r?\n/u).length;
        const symbols = extractSymbolsFromSource(resolved, read.content);
        return formatFileOutline(
          toDisplayPath(resolved, context.workingDirectory),
          symbols,
          lineCount,
          mode,
        );
      } catch (error) {
        return `## ${rawPath}\n  [error: ${error instanceof Error ? error.message : String(error)}]`;
      }
    }),
  );

  const text = fitOutlineSections(sections, MAX_OUTLINE_MODEL_BYTES);
  return {
    mode,
    fileCount: parsed.paths.length,
    text,
  } satisfies OutlineToolOutput;
};

export const outlineToolEntry: ToolEntry = {
  capability: "Extract compact multi-language symbol outlines across workspace files",
  metadata: {
    name: OUTLINE_TOOL_NAME,
    description: OUTLINE_DESCRIPTION,
    readOnly: true,
    destructive: false,
    concurrentSafe: true,
    timeoutMs: DEFAULT_OUTLINE_TIMEOUT_MS,
    maxOutputBytes: MAX_OUTLINE_MODEL_BYTES,
    sideEffectScope: "none",
    riskLevel: "low",
    needsApproval: false,
  },
  handler: outlineHandler,
  inputSchema: OutlineInputJsonSchema,
  outputSchema: OutlineOutputJsonSchema,
  runtimeInputSchema: OutlineInputSchema,
  runtimeOutputSchema: OutlineOutputSchema,
  formatModelContent: (output: unknown) => {
    const parsed = OutlineOutputSchema.safeParse(output);
    return parsed.success ? parsed.data.text : String(output ?? "");
  },
  permission: {
    permission: "read",
    reason: "Outline only reads file structure and has no external side effects",
    riskLevel: "low",
    sideEffectScope: "none",
    needsApproval: false,
    patternSources: ["input"],
    alwaysAllowPatternSources: ["input"],
    denyPriority: "beforeAsk",
  },
  resultBudget: {
    maxInlineBytes: MAX_OUTLINE_MODEL_BYTES,
    maxModelBytes: MAX_OUTLINE_MODEL_BYTES,
    strategy: "truncate",
    preview: { direction: "head", maxBytes: MAX_OUTLINE_MODEL_BYTES },
  },
  timeout: {
    defaultMs: DEFAULT_OUTLINE_TIMEOUT_MS,
    maxMs: DEFAULT_OUTLINE_TIMEOUT_MS,
    allowCallOverride: false,
  },
  cancellation: {
    supported: true,
    cleanup: "none",
    userVisibleMessage: "Outline was cancelled before symbol summaries were returned",
  },
  trace: {
    required: true,
    propagateToAdapters: true,
    recordInput: "summary",
    recordOutput: "summary",
  },
};

function toDisplayPath(filePath: string, workingDirectory: string): string {
  const rel = relative(workingDirectory, filePath);
  if (rel && !rel.startsWith("..") && !isAbsolute(rel)) {
    return rel.split(sep).join("/");
  }
  return filePath;
}

function fitOutlineSections(sections: readonly string[], maxBytes: number): string {
  const separator = "\n\n";
  const joined = sections.join(separator);
  if (Buffer.byteLength(joined, "utf8") <= maxBytes) return joined;

  const sepBytes = Buffer.byteLength(separator, "utf8") * (sections.length - 1);
  const available = Math.max(200, maxBytes - sepBytes);
  const perSection = Math.max(120, Math.floor(available / sections.length));
  return sections
    .map((sec) => {
      if (Buffer.byteLength(sec, "utf8") <= perSection) return sec;
      const lines = sec.split("\n");
      const kept: string[] = [];
      let bytes = 0;
      for (const line of lines) {
        const lineBytes = Buffer.byteLength(line, "utf8") + 1;
        if (bytes + lineBytes > perSection - 40) break;
        kept.push(line);
        bytes += lineBytes;
      }
      return `${kept.join("\n")}\n  ... (${lines.length - kept.length} more symbols omitted)`;
    })
    .join(separator);
}
