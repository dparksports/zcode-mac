import { execFile as execFileCb, spawn } from "node:child_process";
import { readdir, readFile, stat } from "node:fs/promises";
import path from "node:path";
import { promisify } from "node:util";
import {
  DEFAULT_INLINE_MAX_BYTES,
  compactCommandOutput,
  fitSectionsToByteBudget,
  hydrateErrorSourceContext,
  truncateWithByteNotice,
} from "./output-filter.js";
import { extractCachedOutline, formatOutline } from "./outliner.js";
import { writeSpillFile } from "./spill.js";

const execFile = promisify(execFileCb);

const IGNORED_DIRS = new Set([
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
]);

const SKIP_LOCK_OR_MIN_RE =
  /(?:^|\/)(?:package-lock\.json|pnpm-lock\.yaml|yarn\.lock|Cargo\.lock|poetry\.lock)$|\.(?:min\.(?:js|css|mjs|cjs)|map)$/i;

const READONLY_GIT_SUBCOMMANDS = new Set([
  "status",
  "diff",
  "log",
  "show",
  "branch",
  "rev-parse",
  "ls-files",
  "ls-tree",
  "blame",
  "shortlog",
  "describe",
  "tag",
  "remote",
  "grep",
  "rev-list",
  "cat-file",
]);

const BLOCKED_GIT_FLAGS = new Set([
  "-c",
  "--config-env",
  "--git-dir",
  "--work-tree",
  "--exec-path",
  "-D",
  "-d",
  "-m",
  "-M",
  "-f",
  "--delete",
  "--force",
  "--create",
  "--set-upstream-to",
]);

export interface BatchSearchQuery {
  type: "text" | "regex" | "symbol" | "glob" | "fuzzy" | "git";
  pattern: string;
  path?: string;
  glob?: string;
  outputMode?: "content" | "files_with_matches" | "count";
  caseSensitive?: boolean;
  maxResults?: number;
}

export interface RunCheckCommand {
  name?: string;
  command: string;
  cwd?: string;
  timeoutSec?: number;
}

export const MCP_TOOL_DEFINITIONS = [
  {
    name: "batch_search",
    description:
      "Run up to 20 concurrent text, regex, symbol (definition-first), glob, fuzzy, or read-only git queries in one call with tight <=8.8 KB UTF-8 water-filled output.",
    annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true },
    _meta: { "anthropic/alwaysLoad": true },
    inputSchema: {
      type: "object",
      properties: {
        cwd: { type: "string", description: "Workspace directory (defaults to process.cwd())." },
        queries: {
          type: "array",
          minItems: 1,
          maxItems: 20,
          items: {
            type: "object",
            properties: {
              type: { type: "string", enum: ["text", "regex", "symbol", "glob", "fuzzy", "git"] },
              pattern: { type: "string" },
              path: { type: "string" },
              glob: { type: "string" },
              outputMode: { type: "string", enum: ["content", "files_with_matches", "count"] },
              caseSensitive: { type: "boolean" },
              maxResults: { type: "integer", minimum: 1, maximum: 200 },
            },
            required: ["type", "pattern"],
          },
        },
        maxChars: { type: "integer", minimum: 500, maximum: 8800 },
      },
      required: ["queries"],
    },
  },
  {
    name: "quick_outline",
    description:
      "Extract multi-language symbol outlines or signatures (mode: 'skeleton') across up to 40 files in one call before targeted native Read calls.",
    annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true },
    _meta: { "anthropic/alwaysLoad": true },
    inputSchema: {
      type: "object",
      properties: {
        cwd: { type: "string" },
        paths: { type: "array", minItems: 1, maxItems: 40, items: { type: "string" } },
        mode: { type: "string", enum: ["outline", "skeleton"] },
        maxChars: { type: "integer", minimum: 1000, maximum: 8800 },
      },
      required: ["paths"],
    },
  },
  {
    name: "read_slices",
    description:
      "Combine file outlines, symbol bodies ('path::SymbolName'), and tiny line ranges ('path:10-40,80-110') into one <=8.8 KB call.",
    annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true },
    _meta: { "anthropic/alwaysLoad": true },
    inputSchema: {
      type: "object",
      properties: {
        cwd: { type: "string" },
        outlines: { type: "array", maxItems: 40, items: { type: "string" } },
        symbols: { type: "array", maxItems: 30, items: { type: "string" } },
        lineRanges: { type: "array", maxItems: 30, items: { type: "string" } },
        maxChars: { type: "integer", minimum: 1000, maximum: 8800 },
      },
    },
  },
  {
    name: "run_checks",
    description:
      "Execute up to 12 independent build, typecheck, lint, or test commands concurrently with ANSI stripping, passing-line folding, Head-Tail failure folding, and +-2 line error hydration.",
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false },
    _meta: { "anthropic/alwaysLoad": true },
    inputSchema: {
      type: "object",
      properties: {
        cwd: { type: "string" },
        commands: {
          type: "array",
          minItems: 1,
          maxItems: 12,
          items: {
            type: "object",
            properties: {
              name: { type: "string" },
              command: { type: "string" },
              cwd: { type: "string" },
              timeoutSec: { type: "integer", minimum: 1, maximum: 150 },
            },
            required: ["command"],
          },
        },
        concurrency: { type: "integer", minimum: 1, maximum: 8 },
        outputMode: { type: "string", enum: ["compact", "full"] },
        maxChars: { type: "integer", minimum: 500, maximum: 8800 },
      },
      required: ["commands"],
    },
  },
] as const;

export async function handleToolCall(
  name: string,
  args: Record<string, unknown>,
): Promise<{ content: Array<{ type: "text"; text: string }>; isError?: boolean }> {
  try {
    let text: string;
    switch (name) {
      case "batch_search":
        text = await executeBatchSearch(args);
        break;
      case "quick_outline":
        text = await executeQuickOutline(args);
        break;
      case "read_slices":
        text = await executeReadSlices(args);
        break;
      case "run_checks":
        text = await executeRunChecks(args);
        break;
      default:
        return {
          isError: true,
          content: [{ type: "text", text: `Unknown zcode-fast tool: ${name}` }],
        };
    }
    return { content: [{ type: "text", text }] };
  } catch (error) {
    return {
      isError: true,
      content: [{ type: "text", text: error instanceof Error ? error.message : String(error) }],
    };
  }
}

export async function executeBatchSearch(args: Record<string, unknown>): Promise<string> {
  const cwd = resolveBaseCwd(args.cwd);
  const queries = Array.isArray(args.queries)
    ? (args.queries as BatchSearchQuery[]).slice(0, 20)
    : [];
  if (queries.length === 0) throw new Error("batch_search requires at least 1 query.");
  const maxBytes = clampBudget(args.maxChars, 500, DEFAULT_INLINE_MAX_BYTES);

  const sections = await Promise.all(queries.map((q, idx) => runSingleQuery(cwd, q, idx + 1)));
  const joinedRaw = sections.join("\n\n");
  if (Buffer.byteLength(joinedRaw, "utf8") <= maxBytes) return joinedRaw;

  const spill = await writeSpillFile("batch_search", joinedRaw);
  const footer = spill?.footer ?? "";
  const bodyBudget = Math.max(256, maxBytes - Buffer.byteLength(footer, "utf8"));
  return `${fitSectionsToByteBudget(sections, bodyBudget)}${footer}`;
}

export async function executeQuickOutline(args: Record<string, unknown>): Promise<string> {
  const cwd = resolveBaseCwd(args.cwd);
  const paths = Array.isArray(args.paths)
    ? args.paths
        .filter((p): p is string => typeof p === "string" && p.trim().length > 0)
        .slice(0, 40)
    : [];
  if (paths.length === 0) throw new Error("quick_outline requires at least 1 file path.");
  const mode = args.mode === "skeleton" ? "skeleton" : "outline";
  const maxBytes = clampBudget(args.maxChars, 1000, DEFAULT_INLINE_MAX_BYTES);

  const sections = await Promise.all(
    paths.map(async (rawPath) => {
      const absPath = path.resolve(cwd, rawPath);
      try {
        const { lineCount, symbols } = await extractCachedOutline(absPath);
        return formatOutline(toDisplayPath(cwd, absPath), symbols, lineCount, mode);
      } catch (err) {
        return `## ${rawPath}\n  [error: ${err instanceof Error ? err.message : String(err)}]`;
      }
    }),
  );

  return fitSectionsToByteBudget(sections, maxBytes);
}

export async function executeReadSlices(args: Record<string, unknown>): Promise<string> {
  const cwd = resolveBaseCwd(args.cwd);
  const maxBytes = clampBudget(args.maxChars, 1000, DEFAULT_INLINE_MAX_BYTES);
  const sections: string[] = [];

  const outlines = stringArray(args.outlines, 40);
  for (const rawPath of outlines) {
    const absPath = path.resolve(cwd, rawPath);
    try {
      const { lineCount, symbols } = await extractCachedOutline(absPath);
      sections.push(formatOutline(toDisplayPath(cwd, absPath), symbols, lineCount, "outline"));
    } catch (err) {
      sections.push(
        `## ${rawPath}\n  [error: ${err instanceof Error ? err.message : String(err)}]`,
      );
    }
  }

  const symbolSpecs = stringArray(args.symbols, 30);
  for (const spec of symbolSpecs) {
    const sepIdx = spec.indexOf("::");
    if (sepIdx <= 0) {
      sections.push(`[invalid symbol spec: ${spec}; expected path::Sym1,Sym2]`);
      continue;
    }
    const rawPath = spec.slice(0, sepIdx);
    const wantedNames = spec
      .slice(sepIdx + 2)
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean);
    const absPath = path.resolve(cwd, rawPath);
    try {
      const { symbols, content } = await extractCachedOutline(absPath);
      const text = content ?? (await readFile(absPath, "utf8"));
      const fileLines = text.split(/\r?\n/u);
      const matched = symbols.filter((sym) =>
        wantedNames.some((w) => sym.name === w || sym.name.endsWith(`.${w}`)),
      );
      if (matched.length === 0) {
        sections.push(`## ${rawPath}::${wantedNames.join(",")}\n  (no matching symbol found)`);
        continue;
      }
      for (const sym of matched) {
        const end = Math.min(sym.endLine, sym.startLine + 119);
        const body = sliceNumberedLines(fileLines, sym.startLine, end);
        sections.push(
          `## ${toDisplayPath(cwd, absPath)}::${sym.name} (L${sym.startLine}-L${end})\n${body}`,
        );
      }
    } catch (err) {
      sections.push(`## ${spec}\n  [error: ${err instanceof Error ? err.message : String(err)}]`);
    }
  }

  const lineRanges = stringArray(args.lineRanges, 30);
  for (const spec of lineRanges) {
    const match = /^(.+):(\d+-\d+(?:,\d+-\d+)*)$/.exec(spec.trim());
    if (!match?.[1] || !match[2]) {
      sections.push(`[invalid lineRange: ${spec}; expected path:start-end]`);
      continue;
    }
    const absPath = path.resolve(cwd, match[1]);
    try {
      const text = await readFile(absPath, "utf8");
      const fileLines = text.split(/\r?\n/u);
      for (const part of match[2].split(",")) {
        const [sRaw, eRaw] = part.split("-");
        const start = Math.max(1, Number.parseInt(sRaw ?? "1", 10));
        const end = Math.min(
          fileLines.length,
          Math.min(start + 149, Number.parseInt(eRaw ?? "1", 10)),
        );
        sections.push(
          `## ${toDisplayPath(cwd, absPath)} (L${start}-L${end})\n${sliceNumberedLines(fileLines, start, end)}`,
        );
      }
    } catch (err) {
      sections.push(`## ${spec}\n  [error: ${err instanceof Error ? err.message : String(err)}]`);
    }
  }

  if (sections.length === 0) {
    throw new Error("read_slices requires at least one of outlines, symbols, or lineRanges.");
  }
  return fitSectionsToByteBudget(sections, maxBytes);
}

export async function executeRunChecks(args: Record<string, unknown>): Promise<string> {
  const baseCwd = resolveBaseCwd(args.cwd);
  const commands = Array.isArray(args.commands)
    ? (args.commands as RunCheckCommand[]).slice(0, 12)
    : [];
  if (commands.length === 0) throw new Error("run_checks requires at least 1 command.");
  const outputMode = args.outputMode === "full" ? "full" : "compact";
  const maxBytes = clampBudget(args.maxChars, 500, DEFAULT_INLINE_MAX_BYTES);
  const concurrency = Math.max(1, Math.min(8, Number(args.concurrency) || 4));

  const results = Array.from({ length: commands.length }, () => ({
    section: "",
    rawFull: "",
    failed: false,
  }));
  let nextIdx = 0;

  const worker = async () => {
    while (nextIdx < commands.length) {
      const idx = nextIdx;
      nextIdx += 1;
      const spec = commands[idx]!;
      const label = spec.name?.trim() || spec.command;
      const cmdCwd = spec.cwd ? path.resolve(baseCwd, spec.cwd) : baseCwd;
      const timeoutMs = Math.max(1, Math.min(150, spec.timeoutSec ?? 45)) * 1000;
      const started = Date.now();
      const execRes = await runShellCommand(spec.command, cmdCwd, timeoutMs);
      const elapsedSec = ((Date.now() - started) / 1000).toFixed(1);
      const compacted = compactCommandOutput({
        stdout: execRes.stdout,
        stderr: execRes.stderr,
        exitCode: execRes.exitCode,
        outputMode,
        maxBytes: Math.max(600, Math.floor(maxBytes / Math.max(1, commands.length))),
      });
      const status = execRes.timedOut
        ? `TIMEOUT (${timeoutMs / 1000}s)`
        : execRes.exitCode === 0
          ? "PASS"
          : `FAIL (exit ${execRes.exitCode ?? "?"})`;

      let body = compacted.text;
      if (execRes.exitCode !== 0 && !execRes.timedOut) {
        const hydrated = await hydrateErrorSourceContext(compacted.fullNormalized, cmdCwd, 1200);
        if (hydrated) body = `${body}\n\n${hydrated}`;
      }
      results[idx] = {
        section: `### [${status}] ${label} (${elapsedSec}s)\n${body}`,
        rawFull: `=== ${label} (${status}) ===\n${compacted.fullNormalized}`,
        failed: execRes.exitCode !== 0 || execRes.timedOut,
      };
    }
  };

  await Promise.all(Array.from({ length: Math.min(concurrency, commands.length) }, () => worker()));

  const sections = results.map((r) => r.section);
  const fullJoined = results.map((r) => r.rawFull).join("\n\n");
  const joined = sections.join("\n\n");
  if (Buffer.byteLength(joined, "utf8") <= maxBytes) return joined;

  const spill = await writeSpillFile("run_checks", fullJoined);
  const footer = spill?.footer ?? "";
  const bodyBudget = Math.max(256, maxBytes - Buffer.byteLength(footer, "utf8"));
  return `${fitSectionsToByteBudget(sections, bodyBudget, "\n\n", "head-tail")}${footer}`;
}

async function runSingleQuery(
  baseCwd: string,
  query: BatchSearchQuery,
  index: number,
): Promise<string> {
  const targetDir = query.path ? path.resolve(baseCwd, query.path) : baseCwd;
  const maxResults = Math.max(1, Math.min(200, query.maxResults ?? 30));
  const header = `### Q${index} [${query.type}] ${query.pattern}`;

  if (query.type === "git") {
    return `${header}\n${await runReadOnlyGit(targetDir, query.pattern)}`;
  }

  if (query.type === "glob" || query.type === "fuzzy") {
    const files = await collectWorkspaceFiles(targetDir, 8_000);
    const matcher =
      query.type === "glob" ? globToRegex(query.pattern) : fuzzyToRegex(query.pattern);
    const matched = files.filter((rel) => matcher.test(rel)).slice(0, maxResults);
    return matched.length === 0 ? `${header}\n(no matches)` : `${header}\n${matched.join("\n")}`;
  }

  const pattern =
    query.type === "symbol"
      ? `\\b(?:export\\s+)?(?:async\\s+)?(?:function|class|interface|type|enum|const|let|def|fn|func|struct|trait)\\s+${escapeRegex(query.pattern)}\\b`
      : query.pattern;
  const isRegex = query.type === "regex" || query.type === "symbol";
  const outputMode = query.outputMode ?? "content";

  const rgResult = await tryRipgrep({
    cwd: targetDir,
    pattern,
    isRegex,
    glob: query.glob,
    caseSensitive: query.caseSensitive,
    outputMode,
    maxResults,
  });
  if (rgResult !== null) {
    return `${header}\n${rgResult || "(no matches)"}`;
  }

  const fallback = await pureNodeSearch({
    cwd: targetDir,
    pattern,
    isRegex,
    glob: query.glob,
    caseSensitive: query.caseSensitive,
    outputMode,
    maxResults,
  });
  return `${header}\n${fallback || "(no matches)"}`;
}

async function runReadOnlyGit(cwd: string, rawPattern: string): Promise<string> {
  const args = splitSimpleArgs(rawPattern);
  const sub = args[0];
  if (!sub || !READONLY_GIT_SUBCOMMANDS.has(sub)) {
    return `[blocked: only read-only git subcommands are allowed, got '${sub ?? ""}']`;
  }
  if (args.some((token) => BLOCKED_GIT_FLAGS.has(token) || token.startsWith("--output"))) {
    return "[blocked: mutating or unsafe git flag rejected]";
  }
  try {
    const { stdout } = await execFile("git", ["--no-optional-locks", "--no-pager", ...args], {
      cwd,
      timeout: 10_000,
      maxBuffer: 512 * 1024,
      env: { ...process.env, GIT_TERMINAL_PROMPT: "0" },
    });
    return truncateWithByteNotice(stdout.trim() || "(clean / empty)", 3_200);
  } catch (err) {
    return `[git error: ${err instanceof Error ? err.message : String(err)}]`;
  }
}

async function tryRipgrep(input: {
  cwd: string;
  pattern: string;
  isRegex: boolean;
  glob?: string;
  caseSensitive?: boolean;
  outputMode: "content" | "files_with_matches" | "count";
  maxResults: number;
}): Promise<string | null> {
  const args = ["--no-heading", "--color=never"];
  if (!input.isRegex) args.push("-F");
  if (!input.caseSensitive) args.push("-i");
  if (input.outputMode === "files_with_matches") args.push("-l");
  else if (input.outputMode === "count") args.push("-c");
  else args.push("-n");
  if (input.glob) {
    args.push("-g", input.glob);
  } else {
    args.push(
      "-g",
      "!*.min.{js,css,mjs,cjs}",
      "-g",
      "!*.map",
      "-g",
      "!pnpm-lock.yaml",
      "-g",
      "!package-lock.json",
      "-g",
      "!yarn.lock",
    );
  }
  args.push("--", input.pattern, ".");

  try {
    const { stdout } = await execFile("rg", args, {
      cwd: input.cwd,
      timeout: 10_000,
      maxBuffer: 1024 * 1024,
    });
    return stdout.split(/\r?\n/u).filter(Boolean).slice(0, input.maxResults).join("\n");
  } catch (error) {
    const err = error as { code?: number | string };
    if (err.code === 1) return "";
    if (err.code === "ENOENT") return null;
    return null;
  }
}

async function pureNodeSearch(input: {
  cwd: string;
  pattern: string;
  isRegex: boolean;
  glob?: string;
  caseSensitive?: boolean;
  outputMode: "content" | "files_with_matches" | "count";
  maxResults: number;
}): Promise<string> {
  const files = await collectWorkspaceFiles(input.cwd, 5_000);
  const globRe = input.glob ? globToRegex(input.glob) : null;
  const flags = input.caseSensitive ? "" : "i";
  const regex = new RegExp(input.isRegex ? input.pattern : escapeRegex(input.pattern), flags);
  const linesOut: string[] = [];

  for (const rel of files) {
    if (linesOut.length >= input.maxResults) break;
    if (globRe && !globRe.test(rel)) continue;
    if (!input.glob && SKIP_LOCK_OR_MIN_RE.test(rel)) continue;
    const abs = path.join(input.cwd, rel);
    const st = await stat(abs).catch(() => null);
    if (!st || !st.isFile() || st.size > 512 * 1024) continue;
    const content = await readFile(abs, "utf8").catch(() => null);
    if (!content || content.includes("\0")) continue;

    if (input.outputMode === "files_with_matches") {
      if (regex.test(content)) linesOut.push(rel);
      continue;
    }

    const fileLines = content.split(/\r?\n/u);
    let count = 0;
    for (let i = 0; i < fileLines.length; i += 1) {
      if (!regex.test(fileLines[i]!)) continue;
      count += 1;
      if (input.outputMode === "content") {
        linesOut.push(`${rel}:${i + 1}:${fileLines[i]!.slice(0, 180)}`);
        if (linesOut.length >= input.maxResults) break;
      }
    }
    if (input.outputMode === "count" && count > 0) {
      linesOut.push(`${rel}:${count}`);
    }
  }
  return linesOut.join("\n");
}

async function collectWorkspaceFiles(rootDir: string, limit: number): Promise<string[]> {
  const out: string[] = [];
  const queue: string[] = [""];
  while (queue.length > 0 && out.length < limit) {
    const relDir = queue.shift()!;
    const absDir = relDir ? path.join(rootDir, relDir) : rootDir;
    const entries = await readdir(absDir, { withFileTypes: true }).catch(() => []);
    for (const entry of entries) {
      if (out.length >= limit) break;
      if (entry.isDirectory()) {
        if (!IGNORED_DIRS.has(entry.name)) {
          queue.push(relDir ? `${relDir}/${entry.name}` : entry.name);
        }
      } else if (entry.isFile()) {
        out.push(relDir ? `${relDir}/${entry.name}` : entry.name);
      }
    }
  }
  return out;
}

async function runShellCommand(
  command: string,
  cwd: string,
  timeoutMs: number,
): Promise<{ stdout: string; stderr: string; exitCode: number | null; timedOut: boolean }> {
  return new Promise((resolve) => {
    const env: NodeJS.ProcessEnv = { ...process.env };
    if (env.CI === undefined) env.CI = "1";
    const child = spawn(command, { cwd, env, shell: true, stdio: ["ignore", "pipe", "pipe"] });
    const stdoutChunks: Buffer[] = [];
    const stderrChunks: Buffer[] = [];
    let stdoutBytes = 0;
    let stderrBytes = 0;
    const cap = 2 * 1024 * 1024;
    let timedOut = false;

    child.stdout?.on("data", (chunk: Buffer) => {
      if (stdoutBytes < cap) {
        stdoutChunks.push(chunk);
        stdoutBytes += chunk.length;
      }
    });
    child.stderr?.on("data", (chunk: Buffer) => {
      if (stderrBytes < cap) {
        stderrChunks.push(chunk);
        stderrBytes += chunk.length;
      }
    });

    const timer = setTimeout(() => {
      timedOut = true;
      child.kill("SIGTERM");
    }, timeoutMs);

    child.on("close", (code) => {
      clearTimeout(timer);
      resolve({
        stdout: Buffer.concat(stdoutChunks).toString("utf8"),
        stderr: Buffer.concat(stderrChunks).toString("utf8"),
        exitCode: code,
        timedOut,
      });
    });
    child.on("error", (err) => {
      clearTimeout(timer);
      resolve({ stdout: "", stderr: err.message, exitCode: 1, timedOut: false });
    });
  });
}

function sliceNumberedLines(lines: readonly string[], startLine: number, endLine: number): string {
  const out: string[] = [];
  for (let ln = startLine; ln <= endLine; ln += 1) {
    out.push(`${ln}\t${lines[ln - 1] ?? ""}`);
  }
  return out.join("\n");
}

function resolveBaseCwd(raw: unknown): string {
  return typeof raw === "string" && raw.trim().length > 0 ? path.resolve(raw) : process.cwd();
}

function toDisplayPath(cwd: string, absPath: string): string {
  const rel = path.relative(cwd, absPath).replace(/\\/g, "/");
  return rel && !rel.startsWith("..") ? rel : absPath;
}

function clampBudget(raw: unknown, min: number, max: number): number {
  const num = typeof raw === "number" && Number.isFinite(raw) ? Math.trunc(raw) : max;
  return Math.max(min, Math.min(max, num));
}

function stringArray(raw: unknown, limit: number): string[] {
  return Array.isArray(raw)
    ? raw.filter((v): v is string => typeof v === "string" && v.trim().length > 0).slice(0, limit)
    : [];
}

function escapeRegex(text: string): string {
  return text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function globToRegex(glob: string): RegExp {
  // 修复原因：先直接替换 `**/` 为 `(?:.*/)?` 后，后续的 `*` 替换会把生成的 `.*` 改写为 `.[^/]*`，
  // 导致 `**/*.py` 无法匹配子目录文件。先占位再还原，避免替换规则互相覆盖。
  const escaped = glob
    .replace(/[.+^${}()|[\]\\]/g, "\\$&")
    .replace(/\*\*\//g, "\0GLOBSTAR_SLASH\0")
    .replace(/\*\*/g, "\0GLOBSTAR\0")
    .replace(/\*/g, "[^/]*")
    .replace(/\?/g, "[^/]")
    .replaceAll("\0GLOBSTAR_SLASH\0", "(?:.*/)?")
    .replaceAll("\0GLOBSTAR\0", ".*");
  return new RegExp(`(?:^|/)${escaped}$`, "i");
}

function fuzzyToRegex(query: string): RegExp {
  const parts = query
    .trim()
    .split(/\s+/)
    .filter(Boolean)
    .map((p) => escapeRegex(p));
  return new RegExp(parts.join(".*"), "i");
}

function splitSimpleArgs(command: string): string[] {
  const out: string[] = [];
  const re = /"([^"]*)"|'([^']*)'|(\S+)/g;
  let match: RegExpExecArray | null;
  while ((match = re.exec(command)) !== null) {
    out.push(match[1] ?? match[2] ?? match[3] ?? "");
  }
  return out;
}
