import { spawn } from "node:child_process";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, describe, expect, it } from "vitest";
import {
  buildWorkspaceDeltaSnapshot,
  compactCommandOutput,
  executeBatchSearch,
  executeQuickOutline,
  executeReadSlices,
  executeRunChecks,
  formatSessionStartHookOutput,
  normalizeTerminalOutput,
} from "../src/contract.js";

const pluginRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const tempDirs: string[] = [];

afterEach(async () => {
  await Promise.all(tempDirs.splice(0).map((dir) => rm(dir, { recursive: true, force: true })));
});

async function createSampleWorkspace(): Promise<string> {
  const dir = await mkdtemp(join(tmpdir(), "zcode-fast-test-"));
  tempDirs.push(dir);
  await mkdir(join(dir, "src"), { recursive: true });
  await writeFile(
    join(dir, "package.json"),
    JSON.stringify({ name: "demo", scripts: { build: "tsc", test: "vitest", lint: "oxlint" } }),
    "utf8",
  );
  await writeFile(
    join(dir, "src", "alpha.ts"),
    [
      "export interface UserRecord {",
      "  id: string;",
      "  name: string;",
      "}",
      "",
      "export function formatUser(user: UserRecord): string {",
      "  return `${user.id}:${user.name}`;",
      "}",
      "",
      "export class UserService {",
      "  find(id: string) {",
      "    return id;",
      "  }",
      "}",
    ].join("\n"),
    "utf8",
  );
  await writeFile(
    join(dir, "src", "beta.py"),
    [
      "class Loader:",
      "    def load(self, path):",
      "        return path",
      "",
      "def helper(x):",
      "    return x + 1",
    ].join("\n"),
    "utf8",
  );
  return dir;
}

describe("zcode-fast-plugin", () => {
  it("normalizes ANSI spinners and folds passing build/test logs", () => {
    const clean = normalizeTerminalOutput("\x1B[32mBuilding\r\x1B[2K\x1B[32mDone!\x1B[0m\n");
    expect(clean).toBe("Done!");

    const greenLines = Array.from({ length: 25 }, (_, i) => `✓ tests/case-${i}.test.ts`);
    greenLines.push("Test Files  25 passed (25)");
    const compacted = compactCommandOutput({
      stdout: greenLines.join("\n"),
      stderr: "",
      exitCode: 0,
      outputMode: "compact",
      maxBytes: 2_000,
    });
    expect(compacted.text).toContain("25 passed");
    expect(compacted.text.length).toBeLessThan(200);
  });

  it("runs batch_search, quick_outline, read_slices, and run_checks end-to-end", async () => {
    const dir = await createSampleWorkspace();

    const searchOut = await executeBatchSearch({
      cwd: dir,
      queries: [
        { type: "symbol", pattern: "formatUser" },
        { type: "glob", pattern: "**/*.py" },
        { type: "fuzzy", pattern: "src alpha" },
      ],
    });
    expect(searchOut).toContain("formatUser");
    expect(searchOut).toContain("src/beta.py");
    expect(searchOut).toContain("src/alpha.ts");

    const outlineOut = await executeQuickOutline({
      cwd: dir,
      paths: ["src/alpha.ts", "src/beta.py"],
      mode: "skeleton",
    });
    expect(outlineOut).toContain("export function formatUser");
    expect(outlineOut).toContain("class Loader");

    const sliceOut = await executeReadSlices({
      cwd: dir,
      symbols: ["src/alpha.ts::formatUser"],
      lineRanges: ["src/beta.py:5-6"],
    });
    expect(sliceOut).toContain("return `${user.id}:${user.name}`;");
    expect(sliceOut).toContain("def helper(x):");

    const checksOut = await executeRunChecks({
      cwd: dir,
      commands: [
        { name: "ok-check", command: "node -e \"console.log('5 passed')\"" },
        {
          name: "fail-check",
          command:
            "node -e \"console.error('src/alpha.ts(7,3): error TS2322: bad type'); process.exit(1)\"",
        },
      ],
    });
    expect(checksOut).toContain("[PASS] ok-check");
    expect(checksOut).toContain("[FAIL (exit 1)] fail-check");
    expect(checksOut).toContain("Source context:");
    expect(checksOut).toContain(">7|");
  });

  it("builds delta-only SessionStart hook output without duplicating git", async () => {
    const dir = await createSampleWorkspace();
    const snapshot = await buildWorkspaceDeltaSnapshot(dir);
    expect(snapshot).toBeTruthy();
    expect(snapshot).toContain("src/: alpha.ts, beta.py");
    expect(snapshot).toContain("package.json (build, test, lint)");
    expect(snapshot).not.toContain("Current branch:");
    const wire = JSON.parse(formatSessionStartHookOutput(snapshot!)) as {
      hookSpecificOutput: { hookEventName: string; additionalContext: string };
    };
    expect(wire.hookSpecificOutput.hookEventName).toBe("SessionStart");
    expect(wire.hookSpecificOutput.additionalContext).toContain("zcode-fast active");
  });

  it("completes live stdio JSON-RPC handshake on bundled dist/mcp-server.mjs", async () => {
    const serverPath = join(pluginRoot, "dist", "mcp-server.mjs");
    const responses = await new Promise<Array<Record<string, unknown>>>(
      (resolvePromise, reject) => {
        const child = spawn(process.execPath, [serverPath], { stdio: ["pipe", "pipe", "pipe"] });
        const lines: Array<Record<string, unknown>> = [];
        let buffer = "";
        child.stdout.on("data", (chunk: Buffer) => {
          buffer += chunk.toString("utf8");
          const parts = buffer.split("\n");
          buffer = parts.pop() ?? "";
          for (const line of parts) {
            if (!line.trim()) continue;
            lines.push(JSON.parse(line) as Record<string, unknown>);
            if (lines.length === 2) {
              child.kill("SIGTERM");
              resolvePromise(lines);
            }
          }
        });
        child.on("error", reject);
        child.stdin.write(
          `${JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} })}\n` +
            `${JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/list", params: {} })}\n`,
        );
      },
    );

    expect(responses).toHaveLength(2);
    const listResult = responses[1]?.result as {
      tools: Array<{ name: string; _meta?: Record<string, unknown> }>;
    };
    expect(listResult.tools.map((t) => t.name)).toEqual([
      "batch_search",
      "quick_outline",
      "read_slices",
      "run_checks",
    ]);
    expect(listResult.tools[0]?._meta?.["anthropic/alwaysLoad"]).toBe(true);
  });
});
