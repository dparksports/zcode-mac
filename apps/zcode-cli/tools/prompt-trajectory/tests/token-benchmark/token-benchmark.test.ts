import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import {
  aggregateSessionBenchmarks,
  analyzeModelIoPaths,
  analyzeModelIoSessionEntries,
  compareTokenBenchmarkReports,
  countToolCallLogicalActions,
  formatBenchmarkMarkdown,
  formatComparisonMarkdown,
} from "../../src/token-benchmark/contract.js";
import type { ModelIoJsonlEntry } from "../../src/model-io.js";

const tempDirs: string[] = [];

afterEach(async () => {
  await Promise.all(tempDirs.splice(0).map((dir) => rm(dir, { recursive: true, force: true })));
});

describe("cli-token-benchmark", () => {
  it("expands batched tool calls into logical actions", () => {
    expect(countToolCallLogicalActions("Read", { file_path: "/a.ts" })).toBe(1);
    expect(
      countToolCallLogicalActions("mcp__plugin_zcode-fast_fast__batch_search", {
        queries: [
          { type: "text", pattern: "foo" },
          { type: "glob", pattern: "*.ts" },
        ],
      }),
    ).toBe(2);
    expect(countToolCallLogicalActions("Outline", { paths: ["a.ts", "b.ts", "c.ts"] })).toBe(3);
    expect(
      countToolCallLogicalActions("mcp__plugin_zcode-fast_fast__read_slices", {
        outlines: ["a.ts"],
        symbols: ["b.ts::Foo", "c.ts::Bar"],
        lineRanges: ["d.ts:1-10"],
      }),
    ).toBe(4);
    expect(
      countToolCallLogicalActions("mcp__plugin_zcode-fast_fast__run_checks", {
        commands: [{ command: "pnpm lint" }, { command: "pnpm typecheck" }],
      }),
    ).toBe(2);
    expect(
      countToolCallLogicalActions("ApplyPatch", {
        patch_text:
          "*** Begin Patch\n*** Update File: a.ts\n@@\n-a\n+b\n*** Add File: b.ts\n+hi\n*** End Patch",
      }),
    ).toBe(2);
  });

  it("computes prefix alignment, billable quota, tool bytes, and A/B deltas", async () => {
    const baselineEntries: ModelIoJsonlEntry[] = [
      {
        type: "model_io",
        querySource: "main_turn",
        startedAt: "2026-12-26T10:00:00.000Z",
        completedAt: "2026-12-26T10:00:05.000Z",
        durationMs: 5000,
        model: { providerId: "anthropic", modelId: "claude-sonnet" },
        request: { messages: [] },
        response: {
          toolCalls: [{ id: "tc1", name: "Bash", input: { command: "rg foo" } }],
          usage: {
            inputTokens: 15_000,
            cacheReadTokens: 0,
            cacheWriteTokens: 10_000,
            outputTokens: 200,
          },
        },
      },
      {
        type: "model_io",
        querySource: "main_turn",
        startedAt: "2026-12-26T10:00:10.000Z",
        completedAt: "2026-12-26T10:00:16.000Z",
        durationMs: 6000,
        model: { providerId: "anthropic", modelId: "claude-sonnet" },
        request: {
          messages: [
            { role: "tool", toolCallId: "tc1", toolName: "Bash", content: "x".repeat(4096) },
          ],
        },
        response: {
          toolCalls: [{ id: "tc2", name: "Read", input: { file_path: "a.ts" } }],
          usage: {
            inputTokens: 18_200,
            cacheReadTokens: 14_800,
            cacheWriteTokens: 0,
            outputTokens: 300,
          },
        },
      },
      {
        // Sidecar call should be excluded by default main_turn filter
        type: "model_io",
        querySource: "session_title",
        startedAt: "2026-12-26T10:00:17.000Z",
        completedAt: "2026-12-26T10:00:18.000Z",
        durationMs: 1000,
        model: { providerId: "anthropic", modelId: "claude-sonnet" },
        request: { messages: [] },
        response: { usage: { inputTokens: 500, outputTokens: 10 } },
      },
    ];

    const fastEntries: ModelIoJsonlEntry[] = [
      {
        type: "model_io",
        querySource: "main_turn",
        startedAt: "2026-12-26T11:00:00.000Z",
        completedAt: "2026-12-26T11:00:04.000Z",
        durationMs: 4000,
        model: { providerId: "anthropic", modelId: "claude-sonnet" },
        request: { messages: [] },
        response: {
          toolCalls: [
            {
              id: "f1",
              name: "mcp__plugin_zcode-fast_fast__batch_search",
              input: {
                queries: [
                  { type: "text", pattern: "foo" },
                  { type: "text", pattern: "bar" },
                  { type: "glob", pattern: "*.ts" },
                  { type: "git", pattern: "status --short" },
                ],
              },
            },
          ],
          usage: {
            inputTokens: 12_000,
            cacheReadTokens: 0,
            cacheWriteTokens: 8_000,
            outputTokens: 180,
          },
        },
      },
      {
        type: "model_io",
        querySource: "main_turn",
        startedAt: "2026-12-26T11:00:08.000Z",
        completedAt: "2026-12-26T11:00:12.000Z",
        durationMs: 4000,
        model: { providerId: "anthropic", modelId: "claude-sonnet" },
        request: {
          messages: [
            {
              role: "tool",
              toolCallId: "f1",
              toolName: "mcp__plugin_zcode-fast_fast__batch_search",
              content: "y".repeat(1024),
            },
          ],
        },
        response: {
          toolCalls: [{ id: "f2", name: "Outline", input: { paths: ["a.ts", "b.ts"] } }],
          usage: {
            inputTokens: 12_700,
            cacheReadTokens: 12_000,
            cacheWriteTokens: 0,
            outputTokens: 150,
          },
        },
      },
    ];

    const baselineSession = analyzeModelIoSessionEntries("base", baselineEntries);
    const fastSession = analyzeModelIoSessionEntries("fast", fastEntries);

    expect(baselineSession.turns).toBe(2);
    expect(baselineSession.logicalActions).toBe(2);
    expect(baselineSession.usesFastTools).toBe(false);
    expect(baselineSession.prefixAlignment.continuousTurns).toBe(1);
    expect(baselineSession.prefixAlignment.prefixAlignmentRate).toBeCloseTo(14_800 / 15_200, 3);

    expect(fastSession.logicalActions).toBe(6);
    expect(fastSession.usesFastTools).toBe(true);
    expect(fastSession.prefixAlignment.prefixAlignmentRate).toBeCloseTo(12_000 / 12_180, 3);

    const beforeReport = aggregateSessionBenchmarks([baselineSession]);
    const afterReport = aggregateSessionBenchmarks([fastSession]);
    const comparison = compareTokenBenchmarkReports(beforeReport, afterReport);

    expect(comparison.turnsPer10Actions.percentDelta).toBeLessThan(-50);
    expect(comparison.estimatedQuotaPerAction.percentDelta).toBeLessThan(-50);
    expect(formatBenchmarkMarkdown(afterReport)).toContain("# ZCode Token Efficiency Report");
    expect(formatComparisonMarkdown(comparison)).toContain("Before vs. After");

    const dir = await mkdtemp(join(tmpdir(), "zcode-token-bench-"));
    tempDirs.push(dir);
    const jsonlPath = join(dir, "model-io-demo.jsonl");
    await writeFile(
      jsonlPath,
      `${fastEntries.map((entry) => JSON.stringify(entry)).join("\n")}\n{broken-tail-line\n`,
      "utf8",
    );

    const fromDisk = await analyzeModelIoPaths([dir]);
    expect(fromDisk.sessions).toHaveLength(1);
    expect(fromDisk.report.logicalActions).toBe(6);
  });
});
