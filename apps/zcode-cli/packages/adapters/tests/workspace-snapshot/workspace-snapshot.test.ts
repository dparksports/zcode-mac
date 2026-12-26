import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { resolveWorkspaceLayoutSnapshot } from "../../src/context/workspace-snapshot/contract.js";

const tempDirs: string[] = [];

afterEach(async () => {
  await Promise.all(tempDirs.splice(0).map((dir) => rm(dir, { recursive: true, force: true })));
});

describe("cli-workspace-snapshot", () => {
  it("captures 2-level layout and package scripts within 1 KB budget", async () => {
    const dir = await mkdtemp(join(tmpdir(), "zcode-ws-snap-"));
    tempDirs.push(dir);
    await mkdir(join(dir, "src"), { recursive: true });
    await mkdir(join(dir, "node_modules", "ignored"), { recursive: true });
    await writeFile(join(dir, "src", "main.ts"), "export const x = 1;\n", "utf8");
    await writeFile(
      join(dir, "package.json"),
      JSON.stringify({ scripts: { build: "tsc", lint: "oxlint", test: "vitest" } }),
      "utf8",
    );

    const snap = await resolveWorkspaceLayoutSnapshot(dir);
    expect(snap).not.toBeNull();
    expect(snap!.formatted).toContain("src/: main.ts");
    expect(snap!.formatted).toContain("package.json (build, lint, test)");
    expect(snap!.formatted).not.toContain("node_modules");
    expect(Buffer.byteLength(snap!.formatted, "utf8")).toBeLessThanOrEqual(1024);
  });

  it("refuses scanning user home directory", async () => {
    expect(await resolveWorkspaceLayoutSnapshot(homedir())).toBeNull();
  });
});
