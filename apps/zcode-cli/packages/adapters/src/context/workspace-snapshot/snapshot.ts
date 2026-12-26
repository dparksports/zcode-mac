import { readdir, readFile, realpath } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { performance } from "node:perf_hooks";

export const DEFAULT_WORKSPACE_SNAPSHOT_MAX_BYTES = 1_024;
const DEFAULT_SCAN_TIMEOUT_MS = 250;

export interface WorkspaceLayoutSnapshotOptions {
  readonly maxBytes?: number;
  readonly scanTimeoutMs?: number;
}

export interface WorkspaceLayoutSnapshot {
  readonly layoutLines: readonly string[];
  readonly scriptsSummary?: string;
  readonly formatted: string;
}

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

const MANIFEST_FILE_RE =
  /^(?:package\.json|pnpm-workspace\.yaml|Cargo\.toml|pyproject\.toml|go\.mod|Makefile|mise\.toml|AGENTS\.md|DESIGN\.md)$/i;

export async function resolveWorkspaceLayoutSnapshot(
  workingDirectory: string,
  options: WorkspaceLayoutSnapshotOptions = {},
): Promise<WorkspaceLayoutSnapshot | null> {
  if (!workingDirectory || (await isUnsafeRoot(workingDirectory))) {
    return null;
  }
  const maxBytes = options.maxBytes ?? DEFAULT_WORKSPACE_SNAPSHOT_MAX_BYTES;
  const deadline = performance.now() + (options.scanTimeoutMs ?? DEFAULT_SCAN_TIMEOUT_MS);

  const [layoutLines, scriptsSummary] = await Promise.all([
    scanTwoLevelLayout(workingDirectory, deadline),
    detectWorkspaceScripts(workingDirectory),
  ]);

  if (layoutLines.length === 0 && !scriptsSummary) return null;

  const sections: string[] = [];
  if (layoutLines.length > 0) {
    sections.push(`Layout:\n${layoutLines.join("\n")}`);
  }
  if (scriptsSummary) {
    sections.push(`Scripts: ${scriptsSummary}`);
  }
  const formatted = truncateUtf8(sections.join("\n"), maxBytes);
  return {
    layoutLines,
    ...(scriptsSummary ? { scriptsSummary } : {}),
    formatted,
  };
}

async function isUnsafeRoot(workspaceDir: string): Promise<boolean> {
  const resolved = await realpath(workspaceDir).catch(() => path.resolve(workspaceDir));
  if (resolved === path.parse(resolved).root) return true;
  const home = os.homedir();
  if (home) {
    const realHome = await realpath(home).catch(() => path.resolve(home));
    if (resolved.toLowerCase() === realHome.toLowerCase()) return true;
  }
  return false;
}

async function scanTwoLevelLayout(rootDir: string, deadline: number): Promise<string[]> {
  if (performance.now() >= deadline) return [];
  const entries = await readdir(rootDir, { withFileTypes: true }).catch(() => []);
  const dirs = entries
    .filter(
      (entry) => entry.isDirectory() && !SKIP_DIRS.has(entry.name) && !entry.name.startsWith("."),
    )
    .map((entry) => entry.name)
    .sort(
      (a, b) =>
        Number(PRIORITY_SUBDIRS.has(b)) - Number(PRIORITY_SUBDIRS.has(a)) || a.localeCompare(b),
    )
    .slice(0, 12);

  const manifests = entries
    .filter((entry) => entry.isFile() && MANIFEST_FILE_RE.test(entry.name))
    .map((entry) => entry.name)
    .sort();

  const lines: string[] = [];
  if (manifests.length > 0) {
    lines.push(`  files: ${manifests.join(", ")}`);
  }

  for (const dir of dirs) {
    if (performance.now() >= deadline) break;
    const subEntries = await readdir(path.join(rootDir, dir), { withFileTypes: true }).catch(
      () => [],
    );
    const children = subEntries
      .filter((entry) => !SKIP_DIRS.has(entry.name) && !entry.name.startsWith("."))
      .map((entry) => (entry.isDirectory() ? `${entry.name}/` : entry.name))
      .sort()
      .slice(0, 8);
    const suffix = subEntries.length > children.length ? ", ..." : "";
    lines.push(children.length > 0 ? `  ${dir}/: ${children.join(", ")}${suffix}` : `  ${dir}/`);
  }
  return lines;
}

async function detectWorkspaceScripts(rootDir: string): Promise<string | undefined> {
  const pkgRaw = await readFile(path.join(rootDir, "package.json"), "utf8").catch(() => null);
  if (pkgRaw) {
    try {
      const parsed = JSON.parse(pkgRaw) as { scripts?: Record<string, string> };
      const keys = Object.keys(parsed.scripts ?? {});
      if (keys.length > 0) {
        const preferred = keys.filter((key) =>
          /^(?:dev|build|test|lint|typecheck|fmt|check|verify)/i.test(key),
        );
        const shown = (preferred.length > 0 ? preferred : keys).slice(0, 10);
        const extra = keys.length > shown.length ? `, +${keys.length - shown.length}` : "";
        return `package.json (${shown.join(", ")}${extra})`;
      }
    } catch {
      // 忽略损坏的 package.json，不阻断启动快照。
    }
  }
  const makeRaw = await readFile(path.join(rootDir, "Makefile"), "utf8").catch(() => null);
  if (makeRaw) {
    const targets = makeRaw
      .split(/\r?\n/u)
      .map((line) => /^([A-Za-z0-9_.-]+)\s*:(?!=)/.exec(line)?.[1])
      .filter((target): target is string => Boolean(target && !target.startsWith(".")))
      .slice(0, 8);
    if (targets.length > 0) return `Makefile (${targets.join(", ")})`;
  }
  return undefined;
}

function truncateUtf8(text: string, maxBytes: number): string {
  if (Buffer.byteLength(text, "utf8") <= maxBytes) return text;
  const notice = "\n... (truncated)";
  const limit = Math.max(32, maxBytes - Buffer.byteLength(notice, "utf8"));
  let bytes = 0;
  let end = 0;
  for (let i = 0; i < text.length; ) {
    const cp = text.codePointAt(i)!;
    const unit = cp > 0xffff ? 2 : 1;
    const chBytes = cp <= 0x7f ? 1 : cp <= 0x7ff ? 2 : cp <= 0xffff ? 3 : 4;
    if (bytes + chBytes > limit) break;
    bytes += chBytes;
    i += unit;
    end = i;
  }
  return `${text.slice(0, end)}${notice}`;
}
