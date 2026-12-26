import { readdir, readFile, realpath } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { performance } from "node:perf_hooks";
import { truncateWithByteNotice } from "./output-filter.js";

const DEFAULT_SCAN_DEADLINE_MS = 250;
const MAX_DELTA_BYTES = 1_500;

const SKIP_DIRS = new Set([
  ".git",
  "node_modules",
  "dist",
  "build",
  "out",
  ".next",
  ".turbo",
  "coverage",
  "target",
  ".venv",
  "__pycache__",
  ".DS_Store",
]);

const PRIORITY_SUBDIRS = new Set([
  "src",
  "app",
  "apps",
  "packages",
  "lib",
  "server",
  "web",
  "client",
  "tests",
  "test",
  "scripts",
  "specs",
]);

const ROUTING_COMPACT_NOTE = [
  "zcode-fast active (Git snapshot already provided by ZCode):",
  '- Use `quick_outline` (or `mode: "skeleton"`) / `batch_search` before full-file `Read` on unfamiliar or >600-line files.',
  "- Pack >=2 searches or read-only git queries into `batch_search`; pack >=2 build/lint/test commands into `run_checks`.",
  "- Keep file edits on native `Edit`/`Write` to preserve ZCode rewind checkpoints; delegate >150k/bulk image audits to a text-only subagent.",
].join("\n");

export async function isUnsafeSnapshotRoot(workspaceDir: string): Promise<boolean> {
  const resolved = await realpath(workspaceDir).catch(() => path.resolve(workspaceDir));
  const parsed = path.parse(resolved);
  if (resolved === parsed.root) return true;
  const home = os.homedir();
  if (home) {
    const realHome = await realpath(home).catch(() => path.resolve(home));
    if (resolved.toLowerCase() === realHome.toLowerCase()) return true;
  }
  return false;
}

/**
 * 构建 ZCode SessionStart 增量工作区快照（<=1.5 KB）：
 * 仅补齐 2 层目录结构、项目脚本与紧凑路由规则，不重复 ZCode 已注入的 Git 状态。
 */
export async function buildWorkspaceDeltaSnapshot(
  workspaceDir: string,
  options: { maxBytes?: number; scanTimeoutMs?: number } = {},
): Promise<string | null> {
  if (!workspaceDir || (await isUnsafeSnapshotRoot(workspaceDir))) return null;
  const maxBytes = options.maxBytes ?? MAX_DELTA_BYTES;
  const deadline = performance.now() + (options.scanTimeoutMs ?? DEFAULT_SCAN_DEADLINE_MS);

  const [treeLines, scriptsLine] = await Promise.all([
    scanTwoLevelTree(workspaceDir, deadline),
    detectProjectScripts(workspaceDir),
  ]);

  const parts: string[] = [`[zcode-fast workspace snapshot: ${path.basename(workspaceDir)}]`];
  if (treeLines.length > 0) {
    parts.push(`Layout:\n${treeLines.join("\n")}`);
  }
  if (scriptsLine) {
    parts.push(`Scripts: ${scriptsLine}`);
  }
  parts.push(ROUTING_COMPACT_NOTE);

  return truncateWithByteNotice(parts.join("\n"), maxBytes);
}

export function formatSessionStartHookOutput(additionalContext: string): string {
  return JSON.stringify({
    hookSpecificOutput: {
      hookEventName: "SessionStart",
      additionalContext,
    },
  });
}

async function scanTwoLevelTree(rootDir: string, deadline: number): Promise<string[]> {
  if (performance.now() >= deadline) return [];
  const entries = await readdir(rootDir, { withFileTypes: true }).catch(() => []);
  const dirs = entries
    .filter((e) => e.isDirectory() && !SKIP_DIRS.has(e.name) && !e.name.startsWith("."))
    .map((e) => e.name)
    .sort(
      (a, b) =>
        Number(PRIORITY_SUBDIRS.has(b)) - Number(PRIORITY_SUBDIRS.has(a)) || a.localeCompare(b),
    )
    .slice(0, 12);

  const keyFiles = entries
    .filter(
      (e) =>
        e.isFile() &&
        /^(?:package\.json|pnpm-workspace\.yaml|Cargo\.toml|pyproject\.toml|go\.mod|Makefile|mise\.toml|AGENTS\.md|DESIGN\.md)$/i.test(
          e.name,
        ),
    )
    .map((e) => e.name)
    .sort();

  const lines: string[] = [];
  if (keyFiles.length > 0) {
    lines.push(`  files: ${keyFiles.join(", ")}`);
  }

  for (const dir of dirs) {
    if (performance.now() >= deadline) break;
    const subEntries = await readdir(path.join(rootDir, dir), { withFileTypes: true }).catch(
      () => [],
    );
    const children = subEntries
      .filter((e) => !SKIP_DIRS.has(e.name) && !e.name.startsWith("."))
      .map((e) => (e.isDirectory() ? `${e.name}/` : e.name))
      .sort()
      .slice(0, 8);
    const suffix = subEntries.length > children.length ? ", ..." : "";
    lines.push(children.length > 0 ? `  ${dir}/: ${children.join(", ")}${suffix}` : `  ${dir}/`);
  }
  return lines;
}

async function detectProjectScripts(rootDir: string): Promise<string | null> {
  const pkgRaw = await readFile(path.join(rootDir, "package.json"), "utf8").catch(() => null);
  if (pkgRaw) {
    try {
      const parsed = JSON.parse(pkgRaw) as { scripts?: Record<string, string> };
      const keys = Object.keys(parsed.scripts ?? {});
      if (keys.length > 0) {
        const preferred = keys.filter((k) =>
          /^(?:dev|build|test|lint|typecheck|fmt|check|verify)/i.test(k),
        );
        const shown = (preferred.length > 0 ? preferred : keys).slice(0, 10);
        return `package.json (${shown.join(", ")}${keys.length > shown.length ? `, +${keys.length - shown.length}` : ""})`;
      }
    } catch {
      // ignore invalid JSON
    }
  }
  const makeRaw = await readFile(path.join(rootDir, "Makefile"), "utf8").catch(() => null);
  if (makeRaw) {
    const targets = makeRaw
      .split(/\r?\n/u)
      .map((l) => /^([A-Za-z0-9_.-]+)\s*:(?!=)/.exec(l)?.[1])
      .filter((t): t is string => Boolean(t && !t.startsWith(".")))
      .slice(0, 8);
    if (targets.length > 0) return `Makefile (${targets.join(", ")})`;
  }
  return null;
}
