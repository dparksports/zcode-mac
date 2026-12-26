import type { ModelIoJsonlEntry } from "../model-io.js";

export interface QuotaWeights {
  readonly uncachedInput: number;
  readonly cacheRead: number;
  readonly output: number;
}

export const DEFAULT_QUOTA_WEIGHTS: QuotaWeights = {
  uncachedInput: 1.0,
  cacheRead: 0.1,
  output: 5.0,
};

export interface ToolOutputBytesStat {
  readonly toolName: string;
  readonly calls: number;
  readonly totalBytes: number;
  readonly maxBytes: number;
}

export interface PrefixAlignmentSummary {
  readonly continuousTurns: number;
  readonly aligned95Turns: number;
  readonly partialBreakTurns: number;
  readonly zeroCacheMissTurns: number;
  readonly cacheReadSum: number;
  readonly prevContextSum: number;
  readonly prefixAlignmentRate: number | null;
}

export interface SessionTokenBenchmark {
  readonly sessionId: string;
  readonly turns: number;
  readonly toolCalls: number;
  readonly logicalActions: number;
  readonly freshInputTokens: number;
  readonly cacheReadTokens: number;
  readonly cacheWriteTokens: number;
  readonly outputTokens: number;
  readonly totalDurationMs: number;
  readonly toolOutputBytes: number;
  readonly toolOutputByTool: readonly ToolOutputBytesStat[];
  readonly prefixAlignment: PrefixAlignmentSummary;
  readonly usesFastTools: boolean;
}

export interface TokenBenchmarkReport {
  readonly sessions: number;
  readonly turns: number;
  readonly toolCalls: number;
  readonly logicalActions: number;
  readonly batchFactor: number;
  readonly turnsPer10Actions: number | null;
  readonly cacheHitRate: number | null;
  readonly prefixAlignmentRate: number | null;
  readonly continuousTurns: number;
  readonly aligned95Rate: number | null;
  readonly partialBreakRate: number | null;
  readonly zeroCacheMissRate: number | null;
  readonly freshInputTokens: number;
  readonly cacheReadTokens: number;
  readonly cacheWriteTokens: number;
  readonly outputTokens: number;
  readonly uncachedInputPerAction: number | null;
  readonly estimatedQuotaPerAction: number | null;
  readonly toolOutputBytesPerAction: number | null;
  readonly meanTurnDurationMs: number | null;
  readonly topToolOutputs: readonly ToolOutputBytesStat[];
  readonly weights: QuotaWeights;
}

export interface MetricDelta {
  readonly before: number | null;
  readonly after: number | null;
  readonly percentDelta: number | null;
  readonly pointDelta: number | null;
}

export interface TokenBenchmarkComparison {
  readonly before: TokenBenchmarkReport;
  readonly after: TokenBenchmarkReport;
  readonly turnsPer10Actions: MetricDelta;
  readonly uncachedInputPerAction: MetricDelta;
  readonly estimatedQuotaPerAction: MetricDelta;
  readonly toolOutputBytesPerAction: MetricDelta;
  readonly cacheHitRate: MetricDelta;
  readonly prefixAlignmentRate: MetricDelta;
  readonly meanTurnDurationMs: MetricDelta;
}

export interface AnalyzeSessionOptions {
  readonly querySource?: string;
}

const DEFAULT_QUERY_SOURCE = "main_turn";
const CONTINUOUS_GAP_MAX_MS = 60_000;
const CONTINUOUS_MIN_PREV_CTX = 10_000;
const FAST_TOOL_SUFFIXES = [
  "batch_search",
  "quick_outline",
  "read_slices",
  "run_checks",
  "apply_edits",
  "Outline",
  "ApplyPatch",
] as const;

interface ParsedUsage {
  readonly freshInput: number;
  readonly cacheRead: number;
  readonly cacheWrite: number;
  readonly output: number;
}

interface ParsedToolCall {
  readonly id?: string;
  readonly name: string;
  readonly input: unknown;
}

export function countToolCallLogicalActions(name: string, input: unknown): number {
  const shortName = extractShortToolName(name);
  const record = asRecord(input);
  if (!record) return 1;

  if (shortName === "batch_search") {
    return positiveArrayLength(record.queries);
  }
  if (shortName === "quick_outline" || shortName === "Outline") {
    return positiveArrayLength(record.paths);
  }
  if (shortName === "read_slices") {
    const count =
      arrayLength(record.outlines) +
      arrayLength(record.symbols) +
      arrayLength(record.slices) +
      arrayLength(record.lineRanges);
    return Math.max(1, count);
  }
  if (shortName === "run_checks") {
    return positiveArrayLength(record.commands);
  }
  if (shortName === "apply_edits") {
    const edits = parsePossibleJsonArray(record.edits);
    const verifyCount =
      typeof record.verify === "string" && record.verify.trim().length > 0 ? 1 : 0;
    return Math.max(1, edits.length + verifyCount);
  }
  if (shortName === "ApplyPatch" && typeof record.patch_text === "string") {
    const matches = record.patch_text.match(/^\*\*\* (?:Update|Add|Delete) File:/gm);
    return Math.max(1, matches?.length ?? 1);
  }
  return 1;
}

export function analyzeModelIoSessionEntries(
  sessionId: string,
  entries: readonly ModelIoJsonlEntry[],
  options: AnalyzeSessionOptions = {},
): SessionTokenBenchmark {
  const targetQuerySource = options.querySource ?? DEFAULT_QUERY_SOURCE;
  const records = entries.filter((entry) => {
    if (entry.type !== undefined && entry.type !== "model_io") return false;
    const source = typeof entry.querySource === "string" ? entry.querySource : DEFAULT_QUERY_SOURCE;
    return source === targetQuerySource;
  });

  let turns = 0;
  let toolCalls = 0;
  let logicalActions = 0;
  let freshInputTokens = 0;
  let cacheReadTokens = 0;
  let cacheWriteTokens = 0;
  let outputTokens = 0;
  let totalDurationMs = 0;
  let usesFastTools = false;

  const toolCallNameById = new Map<string, string>();
  const seenToolResultIds = new Set<string>();
  const toolOutputMap = new Map<string, { calls: number; totalBytes: number; maxBytes: number }>();

  let continuousTurns = 0;
  let aligned95Turns = 0;
  let partialBreakTurns = 0;
  let zeroCacheMissTurns = 0;
  let cacheReadSum = 0;
  let prevContextSum = 0;

  let prevModelKey: string | undefined;
  let prevCompletedAtMs: number | undefined;
  let prevTotalContext: number | undefined;

  for (const record of records) {
    const response = asRecord(record.response);
    if (!response) continue;

    turns += 1;
    const usage = extractUsage(response.usage);
    freshInputTokens += usage.freshInput;
    cacheReadTokens += usage.cacheRead;
    cacheWriteTokens += usage.cacheWrite;
    outputTokens += usage.output;

    const durationMs = asNonNegativeNumber(record.durationMs) ?? 0;
    totalDurationMs += durationMs;

    const calls = extractToolCalls(response.toolCalls);
    for (const call of calls) {
      toolCalls += 1;
      logicalActions += countToolCallLogicalActions(call.name, call.input);
      if (call.id) toolCallNameById.set(call.id, call.name);
      if (isFastToolName(call.name)) usesFastTools = true;
    }

    collectToolResultBytesFromRequest(
      asRecord(record.request),
      toolCallNameById,
      seenToolResultIds,
      toolOutputMap,
    );

    const modelKey = extractModelKey(record);
    const startedAtMs = parseIsoTimestampMs(record.startedAt);
    const completedAtMs = parseIsoTimestampMs(record.completedAt);
    const currentInputContext = usage.freshInput + usage.cacheRead + usage.cacheWrite;
    const currentTotalContext = currentInputContext + usage.output;

    if (
      prevModelKey !== undefined &&
      prevModelKey === modelKey &&
      prevTotalContext !== undefined &&
      prevTotalContext >= CONTINUOUS_MIN_PREV_CTX &&
      currentInputContext >= Math.floor(prevTotalContext * 0.5) &&
      prevCompletedAtMs !== undefined &&
      startedAtMs !== undefined &&
      startedAtMs - prevCompletedAtMs >= 0 &&
      startedAtMs - prevCompletedAtMs <= CONTINUOUS_GAP_MAX_MS
    ) {
      continuousTurns += 1;
      const ratio = usage.cacheRead / prevTotalContext;
      cacheReadSum += Math.min(usage.cacheRead, prevTotalContext);
      prevContextSum += prevTotalContext;
      if (ratio >= 0.95) aligned95Turns += 1;
      if (usage.cacheRead === 0) {
        zeroCacheMissTurns += 1;
      } else if (ratio < 0.9) {
        partialBreakTurns += 1;
      }
    }

    prevModelKey = modelKey;
    prevCompletedAtMs =
      completedAtMs ?? (startedAtMs !== undefined ? startedAtMs + durationMs : undefined);
    prevTotalContext = currentTotalContext > 0 ? currentTotalContext : prevTotalContext;
  }

  const toolOutputByTool: ToolOutputBytesStat[] = [...toolOutputMap.entries()]
    .map(([toolName, stat]) => ({ toolName, ...stat }))
    .sort((a, b) => b.totalBytes - a.totalBytes || a.toolName.localeCompare(b.toolName));
  const toolOutputBytes = toolOutputByTool.reduce((sum, item) => sum + item.totalBytes, 0);

  return {
    sessionId,
    turns,
    toolCalls,
    logicalActions,
    freshInputTokens,
    cacheReadTokens,
    cacheWriteTokens,
    outputTokens,
    totalDurationMs,
    toolOutputBytes,
    toolOutputByTool,
    prefixAlignment: {
      continuousTurns,
      aligned95Turns,
      partialBreakTurns,
      zeroCacheMissTurns,
      cacheReadSum,
      prevContextSum,
      prefixAlignmentRate: prevContextSum > 0 ? cacheReadSum / prevContextSum : null,
    },
    usesFastTools,
  };
}

export function aggregateSessionBenchmarks(
  sessions: readonly SessionTokenBenchmark[],
  weights: QuotaWeights = DEFAULT_QUOTA_WEIGHTS,
): TokenBenchmarkReport {
  let turns = 0;
  let toolCalls = 0;
  let logicalActions = 0;
  let freshInputTokens = 0;
  let cacheReadTokens = 0;
  let cacheWriteTokens = 0;
  let outputTokens = 0;
  let totalDurationMs = 0;
  let toolOutputBytes = 0;

  let continuousTurns = 0;
  let aligned95Turns = 0;
  let partialBreakTurns = 0;
  let zeroCacheMissTurns = 0;
  let cacheReadSum = 0;
  let prevContextSum = 0;

  const mergedToolOutputs = new Map<
    string,
    { calls: number; totalBytes: number; maxBytes: number }
  >();

  for (const session of sessions) {
    turns += session.turns;
    toolCalls += session.toolCalls;
    logicalActions += session.logicalActions;
    freshInputTokens += session.freshInputTokens;
    cacheReadTokens += session.cacheReadTokens;
    cacheWriteTokens += session.cacheWriteTokens;
    outputTokens += session.outputTokens;
    totalDurationMs += session.totalDurationMs;
    toolOutputBytes += session.toolOutputBytes;

    continuousTurns += session.prefixAlignment.continuousTurns;
    aligned95Turns += session.prefixAlignment.aligned95Turns;
    partialBreakTurns += session.prefixAlignment.partialBreakTurns;
    zeroCacheMissTurns += session.prefixAlignment.zeroCacheMissTurns;
    cacheReadSum += session.prefixAlignment.cacheReadSum;
    prevContextSum += session.prefixAlignment.prevContextSum;

    for (const item of session.toolOutputByTool) {
      const existing = mergedToolOutputs.get(item.toolName);
      if (existing) {
        existing.calls += item.calls;
        existing.totalBytes += item.totalBytes;
        existing.maxBytes = Math.max(existing.maxBytes, item.maxBytes);
      } else {
        mergedToolOutputs.set(item.toolName, {
          calls: item.calls,
          totalBytes: item.totalBytes,
          maxBytes: item.maxBytes,
        });
      }
    }
  }

  const totalInput = freshInputTokens + cacheReadTokens + cacheWriteTokens;
  const totalBillableQuota =
    (freshInputTokens + cacheWriteTokens) * weights.uncachedInput +
    cacheReadTokens * weights.cacheRead +
    outputTokens * weights.output;

  const topToolOutputs = [...mergedToolOutputs.entries()]
    .map(([toolName, stat]) => ({ toolName, ...stat }))
    .sort((a, b) => b.totalBytes - a.totalBytes || a.toolName.localeCompare(b.toolName))
    .slice(0, 10);

  return {
    sessions: sessions.length,
    turns,
    toolCalls,
    logicalActions,
    batchFactor: toolCalls > 0 ? logicalActions / toolCalls : 1,
    turnsPer10Actions: logicalActions > 0 ? (turns / logicalActions) * 10 : null,
    cacheHitRate: totalInput > 0 ? cacheReadTokens / totalInput : null,
    prefixAlignmentRate: prevContextSum > 0 ? cacheReadSum / prevContextSum : null,
    continuousTurns,
    aligned95Rate: continuousTurns > 0 ? aligned95Turns / continuousTurns : null,
    partialBreakRate: continuousTurns > 0 ? partialBreakTurns / continuousTurns : null,
    zeroCacheMissRate: continuousTurns > 0 ? zeroCacheMissTurns / continuousTurns : null,
    freshInputTokens,
    cacheReadTokens,
    cacheWriteTokens,
    outputTokens,
    uncachedInputPerAction:
      logicalActions > 0 ? (freshInputTokens + cacheWriteTokens) / logicalActions : null,
    estimatedQuotaPerAction: logicalActions > 0 ? totalBillableQuota / logicalActions : null,
    toolOutputBytesPerAction: logicalActions > 0 ? toolOutputBytes / logicalActions : null,
    meanTurnDurationMs: turns > 0 ? totalDurationMs / turns : null,
    topToolOutputs,
    weights,
  };
}

export function compareTokenBenchmarkReports(
  before: TokenBenchmarkReport,
  after: TokenBenchmarkReport,
): TokenBenchmarkComparison {
  return {
    before,
    after,
    turnsPer10Actions: computeDelta(before.turnsPer10Actions, after.turnsPer10Actions),
    uncachedInputPerAction: computeDelta(
      before.uncachedInputPerAction,
      after.uncachedInputPerAction,
    ),
    estimatedQuotaPerAction: computeDelta(
      before.estimatedQuotaPerAction,
      after.estimatedQuotaPerAction,
    ),
    toolOutputBytesPerAction: computeDelta(
      before.toolOutputBytesPerAction,
      after.toolOutputBytesPerAction,
    ),
    cacheHitRate: computeDelta(before.cacheHitRate, after.cacheHitRate),
    prefixAlignmentRate: computeDelta(before.prefixAlignmentRate, after.prefixAlignmentRate),
    meanTurnDurationMs: computeDelta(before.meanTurnDurationMs, after.meanTurnDurationMs),
  };
}

export function formatBenchmarkMarkdown(report: TokenBenchmarkReport): string {
  const lines: string[] = [
    "# ZCode Token Efficiency Report",
    "",
    `- Sessions: ${report.sessions} | LLM turns: ${report.turns} | Tool calls: ${report.toolCalls} | Logical actions: ${report.logicalActions} (${report.batchFactor.toFixed(2)}x batching)`,
    "",
    "| Metric | Value |",
    "| :--- | ---: |",
    `| LLM turns / 10 actions | ${formatNullableNumber(report.turnsPer10Actions, 2)} |`,
    `| Prompt Cache hit rate | ${formatNullablePercent(report.cacheHitRate)} |`,
    `| Prefix alignment (continuous <=60s, n=${report.continuousTurns}) | ${formatNullablePercent(report.prefixAlignmentRate)} |`,
    `| Uncached fresh input / action | ${formatNullableInt(report.uncachedInputPerAction, " tok")} |`,
    `| Est. billable quota / action (${report.weights.uncachedInput}:${report.weights.cacheRead}:${report.weights.output}) | ${formatNullableInt(report.estimatedQuotaPerAction, " eq")} |`,
    `| Tool-return bytes / action | ${formatNullableKb(report.toolOutputBytesPerAction)} |`,
    `| Mean turn duration | ${formatNullableSeconds(report.meanTurnDurationMs)} |`,
  ];

  if (report.topToolOutputs.length > 0) {
    lines.push(
      "",
      "## Top Tool Output Volume",
      "",
      "| Tool | Calls | Total | Max |",
      "| :--- | ---: | ---: | ---: |",
    );
    for (const item of report.topToolOutputs) {
      lines.push(
        `| \`${item.toolName}\` | ${item.calls} | ${formatKb(item.totalBytes)} | ${formatKb(item.maxBytes)} |`,
      );
    }
  }

  return lines.join("\n");
}

export function formatComparisonMarkdown(comparison: TokenBenchmarkComparison): string {
  return [
    "# ZCode Token Efficiency Comparison (Before vs. After)",
    "",
    "| Metric | Before | After | Delta |",
    "| :--- | ---: | ---: | ---: |",
    `| LLM turns / 10 actions | ${formatNullableNumber(comparison.before.turnsPer10Actions, 2)} | ${formatNullableNumber(comparison.after.turnsPer10Actions, 2)} | ${formatPercentDelta(comparison.turnsPer10Actions.percentDelta)} |`,
    `| Prompt Cache hit rate | ${formatNullablePercent(comparison.before.cacheHitRate)} | ${formatNullablePercent(comparison.after.cacheHitRate)} | ${formatPointDelta(comparison.cacheHitRate.pointDelta)} |`,
    `| Prefix alignment | ${formatNullablePercent(comparison.before.prefixAlignmentRate)} | ${formatNullablePercent(comparison.after.prefixAlignmentRate)} | ${formatPointDelta(comparison.prefixAlignmentRate.pointDelta)} |`,
    `| Uncached fresh input / action | ${formatNullableInt(comparison.before.uncachedInputPerAction, " tok")} | ${formatNullableInt(comparison.after.uncachedInputPerAction, " tok")} | ${formatPercentDelta(comparison.uncachedInputPerAction.percentDelta)} |`,
    `| Est. billable quota / action | ${formatNullableInt(comparison.before.estimatedQuotaPerAction, " eq")} | ${formatNullableInt(comparison.after.estimatedQuotaPerAction, " eq")} | ${formatPercentDelta(comparison.estimatedQuotaPerAction.percentDelta)} |`,
    `| Tool-return bytes / action | ${formatNullableKb(comparison.before.toolOutputBytesPerAction)} | ${formatNullableKb(comparison.after.toolOutputBytesPerAction)} | ${formatPercentDelta(comparison.toolOutputBytesPerAction.percentDelta)} |`,
    `| Mean turn duration | ${formatNullableSeconds(comparison.before.meanTurnDurationMs)} | ${formatNullableSeconds(comparison.after.meanTurnDurationMs)} | ${formatPercentDelta(comparison.meanTurnDurationMs.percentDelta)} |`,
  ].join("\n");
}

function extractUsage(raw: unknown): ParsedUsage {
  const usage = asRecord(raw);
  if (!usage) return { freshInput: 0, cacheRead: 0, cacheWrite: 0, output: 0 };

  const cacheRead =
    asNonNegativeNumber(usage.cacheReadTokens) ??
    asNonNegativeNumber(usage.cache_read_input_tokens) ??
    0;
  const cacheWrite =
    asNonNegativeNumber(usage.cacheWriteTokens) ??
    asNonNegativeNumber(usage.cache_creation_input_tokens) ??
    0;
  const output =
    asNonNegativeNumber(usage.outputTokens) ?? asNonNegativeNumber(usage.output_tokens) ?? 0;

  const rawInput =
    asNonNegativeNumber(usage.inputTokens) ?? asNonNegativeNumber(usage.input_tokens) ?? 0;
  // OpenAI/AI SDK 的 inputTokens 有时已含 cacheRead；如果总 input 大于 cacheRead+cacheWrite，
  // 且不存在显式 uncached 字段，按非重叠值估算，避免重复统计缓存读取。
  const freshInput =
    usage.inputTokens !== undefined &&
    usage.cacheReadTokens !== undefined &&
    rawInput >= cacheRead + cacheWrite &&
    asRecord(usage.raw)?.input_tokens === undefined
      ? Math.max(0, rawInput - cacheRead - cacheWrite)
      : rawInput;

  return { freshInput, cacheRead, cacheWrite, output };
}

function extractToolCalls(raw: unknown): ParsedToolCall[] {
  if (!Array.isArray(raw)) return [];
  const calls: ParsedToolCall[] = [];
  for (const item of raw) {
    const rec = asRecord(item);
    if (!rec || typeof rec.name !== "string" || rec.name.length === 0) continue;
    calls.push({
      id: typeof rec.id === "string" ? rec.id : undefined,
      name: rec.name,
      input: rec.input ?? rec.arguments,
    });
  }
  return calls;
}

function collectToolResultBytesFromRequest(
  request: Record<string, unknown> | undefined,
  toolCallNameById: ReadonlyMap<string, string>,
  seenToolResultIds: Set<string>,
  toolOutputMap: Map<string, { calls: number; totalBytes: number; maxBytes: number }>,
): void {
  if (!request) return;
  const messages = Array.isArray(request.messages)
    ? request.messages
    : Array.isArray(asRecord(request.body)?.messages)
      ? (asRecord(request.body)?.messages as unknown[])
      : [];

  for (const rawMessage of messages) {
    const message = asRecord(rawMessage);
    if (!message) continue;

    if (message.role === "tool") {
      const id =
        typeof message.toolCallId === "string"
          ? message.toolCallId
          : typeof message.tool_call_id === "string"
            ? message.tool_call_id
            : undefined;
      if (id && seenToolResultIds.has(id)) continue;
      if (id) seenToolResultIds.add(id);

      const toolName =
        (typeof message.toolName === "string" && message.toolName) ||
        (id ? toolCallNameById.get(id) : undefined) ||
        "unknown";
      recordToolBytes(toolOutputMap, toolName, measureContentBytes(message.content));
      continue;
    }

    if (message.role === "user" && Array.isArray(message.content)) {
      for (const rawBlock of message.content) {
        const block = asRecord(rawBlock);
        if (!block || block.type !== "tool_result") continue;
        const id = typeof block.tool_use_id === "string" ? block.tool_use_id : undefined;
        if (id && seenToolResultIds.has(id)) continue;
        if (id) seenToolResultIds.add(id);
        const toolName = (id ? toolCallNameById.get(id) : undefined) ?? "unknown";
        recordToolBytes(toolOutputMap, toolName, measureContentBytes(block.content));
      }
    }
  }
}

function recordToolBytes(
  map: Map<string, { calls: number; totalBytes: number; maxBytes: number }>,
  toolName: string,
  bytes: number,
): void {
  const existing = map.get(toolName);
  if (existing) {
    existing.calls += 1;
    existing.totalBytes += bytes;
    existing.maxBytes = Math.max(existing.maxBytes, bytes);
  } else {
    map.set(toolName, { calls: 1, totalBytes: bytes, maxBytes: bytes });
  }
}

function measureContentBytes(content: unknown): number {
  if (typeof content === "string") return Buffer.byteLength(content, "utf8");
  if (content === undefined || content === null) return 0;
  try {
    return Buffer.byteLength(JSON.stringify(content), "utf8");
  } catch {
    return 0;
  }
}

function extractModelKey(record: ModelIoJsonlEntry): string {
  const model = asRecord(record.model);
  const providerId = typeof model?.providerId === "string" ? model.providerId : "unknown";
  const modelId = typeof model?.modelId === "string" ? model.modelId : "unknown";
  return `${providerId}/${modelId}`;
}

function extractShortToolName(name: string): string {
  if (!name.startsWith("mcp__")) return name;
  const parts = name.split("__");
  return parts[parts.length - 1] ?? name;
}

function isFastToolName(name: string): boolean {
  const shortName = extractShortToolName(name);
  return (FAST_TOOL_SUFFIXES as readonly string[]).includes(shortName);
}

function parsePossibleJsonArray(value: unknown): unknown[] {
  if (Array.isArray(value)) return value;
  if (typeof value === "string") {
    try {
      const parsed: unknown = JSON.parse(value);
      return Array.isArray(parsed) ? parsed : [];
    } catch {
      return [];
    }
  }
  return [];
}

function arrayLength(value: unknown): number {
  return Array.isArray(value) ? value.length : 0;
}

function positiveArrayLength(value: unknown): number {
  return Array.isArray(value) && value.length > 0 ? value.length : 1;
}

function computeDelta(before: number | null, after: number | null): MetricDelta {
  if (before === null || after === null) {
    return { before, after, percentDelta: null, pointDelta: null };
  }
  return {
    before,
    after,
    percentDelta: before !== 0 ? ((after - before) / before) * 100 : null,
    pointDelta: (after - before) * 100,
  };
}

function parseIsoTimestampMs(value: unknown): number | undefined {
  if (typeof value !== "string") return undefined;
  const parsed = Date.parse(value);
  return Number.isFinite(parsed) ? parsed : undefined;
}

function asNonNegativeNumber(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : undefined;
}

function asRecord(value: unknown): Record<string, unknown> | undefined {
  return typeof value === "object" && value !== null && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : undefined;
}

function formatNullableNumber(value: number | null, digits: number): string {
  return value === null ? "n/a" : value.toFixed(digits);
}

function formatNullableInt(value: number | null, suffix: string): string {
  return value === null ? "n/a" : `${Math.round(value).toLocaleString("en-US")}${suffix}`;
}

function formatNullablePercent(value: number | null): string {
  return value === null ? "n/a" : `${(value * 100).toFixed(1)}%`;
}

function formatNullableKb(value: number | null): string {
  return value === null ? "n/a" : formatKb(value);
}

function formatKb(bytes: number): string {
  return `${(bytes / 1024).toFixed(2)} KB`;
}

function formatNullableSeconds(ms: number | null): string {
  return ms === null ? "n/a" : `${(ms / 1000).toFixed(2)} s`;
}

function formatPercentDelta(delta: number | null): string {
  if (delta === null) return "n/a";
  const sign = delta > 0 ? "+" : "";
  return `${sign}${delta.toFixed(1)}%`;
}

function formatPointDelta(delta: number | null): string {
  if (delta === null) return "n/a";
  const sign = delta > 0 ? "+" : "";
  return `${sign}${delta.toFixed(1)} pp`;
}
