import { readdir, readFile, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, join, resolve } from "node:path";
import type { ModelIoJsonlEntry } from "../model-io.js";
import {
  DEFAULT_QUOTA_WEIGHTS,
  aggregateSessionBenchmarks,
  analyzeModelIoSessionEntries,
  type QuotaWeights,
  type SessionTokenBenchmark,
  type TokenBenchmarkReport,
} from "./core.js";

export interface DiscoverLocalModelIoOptions {
  readonly zcodeHomeDir?: string;
  readonly recent?: number;
  readonly sinceIso?: string;
}

export interface AnalyzeModelIoPathsOptions {
  readonly querySource?: string;
  readonly weights?: QuotaWeights;
}

const MODEL_IO_FILE_RE = /^model-io-.+\.jsonl$/;

export async function discoverLocalModelIoFiles(
  options: DiscoverLocalModelIoOptions = {},
): Promise<string[]> {
  const baseDir = options.zcodeHomeDir ?? join(homedir(), ".zcode");
  const candidateDirs = [join(baseDir, "cli", "rollout"), join(baseDir, "cli", "debug")];
  const sinceMs = options.sinceIso ? Date.parse(options.sinceIso) : undefined;
  if (options.sinceIso && !Number.isFinite(sinceMs)) {
    throw new Error(`Invalid --since ISO timestamp: ${options.sinceIso}`);
  }

  const found: Array<{ path: string; mtimeMs: number }> = [];
  for (const dir of candidateDirs) {
    let names: string[];
    try {
      names = await readdir(dir);
    } catch {
      continue;
    }
    for (const name of names) {
      if (!MODEL_IO_FILE_RE.test(name)) continue;
      const fullPath = join(dir, name);
      try {
        const st = await stat(fullPath);
        if (!st.isFile()) continue;
        if (sinceMs !== undefined && st.mtimeMs < sinceMs) continue;
        found.push({ path: fullPath, mtimeMs: st.mtimeMs });
      } catch {
        continue;
      }
    }
  }

  found.sort((a, b) => b.mtimeMs - a.mtimeMs || a.path.localeCompare(b.path));
  const limited =
    options.recent !== undefined && options.recent > 0 ? found.slice(0, options.recent) : found;
  return limited.map((item) => item.path);
}

export async function analyzeModelIoPaths(
  inputPaths: readonly string[],
  options: AnalyzeModelIoPathsOptions = {},
): Promise<{ report: TokenBenchmarkReport; sessions: SessionTokenBenchmark[] }> {
  const files = await expandInputFiles(inputPaths);
  const sessions: SessionTokenBenchmark[] = [];

  for (const filePath of files) {
    const entries = await readJsonlLenient(filePath);
    const sessionId = basename(filePath)
      .replace(/^model-io-/, "")
      .replace(/\.jsonl$/, "");
    sessions.push(
      analyzeModelIoSessionEntries(sessionId, entries, {
        querySource: options.querySource,
      }),
    );
  }

  return {
    report: aggregateSessionBenchmarks(sessions, options.weights ?? DEFAULT_QUOTA_WEIGHTS),
    sessions,
  };
}

async function expandInputFiles(inputPaths: readonly string[]): Promise<string[]> {
  const files: string[] = [];
  for (const rawPath of inputPaths) {
    const absPath = resolve(rawPath);
    const st = await stat(absPath);
    if (st.isFile()) {
      files.push(absPath);
    } else if (st.isDirectory()) {
      const names = await readdir(absPath);
      for (const name of names.sort()) {
        if (!MODEL_IO_FILE_RE.test(name)) continue;
        const child = join(absPath, name);
        const childStat = await stat(child).catch(() => null);
        if (childStat?.isFile()) files.push(child);
      }
    }
  }
  return files;
}

async function readJsonlLenient(filePath: string): Promise<ModelIoJsonlEntry[]> {
  const raw = await readFile(filePath, "utf8");
  const entries: ModelIoJsonlEntry[] = [];
  for (const line of raw.split(/\r?\n/u)) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    try {
      const parsed: unknown = JSON.parse(trimmed);
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        entries.push(parsed as ModelIoJsonlEntry);
      }
    } catch {
      // 跳过截断或未刷盘的尾行，保证对活跃 rollout 日志也可只读分析。
    }
  }
  return entries;
}
