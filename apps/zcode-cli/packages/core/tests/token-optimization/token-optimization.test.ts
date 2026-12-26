import { describe, expect, it } from "vitest";
import {
  compactBashFailureOutput,
  compactBashSuccessOutput,
  extractDiagnosticErrorSites,
  foldGreenBuildPhaseLines,
  normalizeTerminalOutput,
} from "../../src/tool/output-compaction/contract.js";
import {
  OUTLINE_TOOL_NAME,
  extractSymbolsFromSource,
  outlineToolEntry,
} from "../../src/tool/outline/contract.js";
import { ToolScheduler } from "../../src/tool/scheduler.js";
import { ContextBuilder } from "../../src/context/builder.js";
import type { ToolCallId } from "@zcode/contracts";

describe("token optimization runtime modules", () => {
  it("strips ANSI/spinner frames, folds green pass lines, and extracts diagnostic sites", () => {
    expect(normalizeTerminalOutput("\x1B[36mCompiling...\r\x1B[2K\x1B[32mBuilt!\x1B[0m")).toBe(
      "Built!",
    );

    const lines = [
      ...Array.from({ length: 12 }, (_, idx) => `✓ tests/unit-${idx}.test.ts`),
      ...Array.from({ length: 16 }, (_, idx) => `summary line ${idx}`),
    ];
    const folded = foldGreenBuildPhaseLines(lines);
    expect(folded.collapsedLines).toBeGreaterThanOrEqual(4);
    expect(folded.lines.some((line) => line.includes("collapsed"))).toBe(true);

    const ok = compactBashSuccessOutput(lines.join("\n"));
    expect(ok).toContain("summary line 15");

    const failRaw = [
      '{"level":30,"msg":"booting server"}',
      "src/app.ts(42,5): error TS2322: Type 'string' is not assignable to type 'number'.",
      "src/lib.py:18:1: SyntaxError: invalid syntax",
      "[ERROR] To see the full stack trace of the errors, re-run Maven with the -e switch.",
    ].join("\n");
    const compactedFail = compactBashFailureOutput(failRaw);
    expect(compactedFail).not.toContain("booting server");
    expect(compactedFail).not.toContain("re-run Maven");
    expect(compactedFail).toContain("TS2322");

    const sites = extractDiagnosticErrorSites(failRaw);
    expect(sites).toEqual([
      { rawPath: "src/app.ts", line: 42 },
      { rawPath: "src/lib.py", line: 18 },
    ]);
  });

  it("extracts multi-language outlines and executes native Outline via FileSystemPort", async () => {
    const tsSource = [
      "export interface Item { id: string; }",
      "export function buildItem(id: string): Item {",
      "  return { id };",
      "}",
    ].join("\n");
    const symbols = extractSymbolsFromSource("src/item.ts", tsSource);
    expect(symbols.map((s) => s.name)).toEqual(["Item", "buildItem"]);

    const output = (await outlineToolEntry.handler({ paths: ["src/item.ts"], mode: "skeleton" }, {
      toolCallId: "tc-outline",
      workingDirectory: "/workspace",
      workspaceRoot: "/workspace",
      fileSystemPort: {
        readTextFile: async () => ({
          content: tsSource,
          encoding: "utf-8",
          lineEndings: "LF",
          sizeBytes: tsSource.length,
        }),
      } as never,
    } as never)) as { text: string; fileCount: number };

    expect(outlineToolEntry.metadata.name).toBe(OUTLINE_TOOL_NAME);
    expect(outlineToolEntry.metadata.readOnly).toBe(true);
    expect(outlineToolEntry.metadata.needsApproval).toBe(false);
    expect(output.fileCount).toBe(1);
    expect(output.text).toContain("export function buildItem");
  });

  it("schedules disjoint-path Edit/Write calls in parallel while serializing same-path mutations", () => {
    const scheduler = new ToolScheduler();
    const schedule = scheduler.schedule([
      {
        toolCallId: "e1" as ToolCallId,
        toolName: "Edit",
        dependsOn: [],
        concurrentSafe: false,
        mutationResourceKey: "/repo/a.ts",
      },
      {
        toolCallId: "e2" as ToolCallId,
        toolName: "Edit",
        dependsOn: [],
        concurrentSafe: false,
        mutationResourceKey: "/repo/b.ts",
      },
      {
        toolCallId: "e3" as ToolCallId,
        toolName: "Edit",
        dependsOn: [],
        concurrentSafe: false,
        mutationResourceKey: "/repo/a.ts",
      },
    ]);

    expect(schedule.parallelGroups).toEqual([["e1", "e2"], ["e3"]]);
  });

  it("injects token hygiene and workspace layout only in saver mode", () => {
    const envInfo = {
      cwd: "/repo",
      platform: "darwin",
      shell: "zsh",
      osVersion: "darwin 24 arm64",
      nodeVersion: "v24.14.0",
      isGitRepository: true,
      gitBranch: "main",
      gitStatus: "clean" as const,
      workspaceLayoutSnapshot: "Layout:\n  src/: index.ts\nScripts: package.json (build, test)",
    };

    const standard = new ContextBuilder({
      workingDirectory: "/repo",
      envInfo,
      tokenOptimizationMode: "standard",
    }).build();
    expect(standard.sections.some((s) => s.source === "token_hygiene")).toBe(false);
    expect(standard.metaUserAttachments.some((a) => a.content.includes("workspaceLayout"))).toBe(
      false,
    );

    const saver = new ContextBuilder({
      workingDirectory: "/repo",
      envInfo,
      tokenOptimizationMode: "saver",
    }).build();
    expect(saver.sections.some((s) => s.source === "token_hygiene")).toBe(true);
    expect(saver.metaUserAttachments.some((a) => a.content.includes("workspaceLayout"))).toBe(true);
  });
});
