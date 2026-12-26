import crypto from "node:crypto";
import { chmod, lstat, mkdir, readdir, unlink, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { sliceUtf8Bytes } from "./output-filter.js";

export type SpillToolName = "batch_search" | "run_checks";

const SPILL_MAX_FILE_BYTES = 2 * 1024 * 1024;
const SPILL_MAX_FILES = 20;
const SPILL_TTL_MS = 24 * 60 * 60 * 1000;
const SPILL_FILENAME_RE = /^spill-\d+-[a-z0-9_-]+-[0-9a-f]+\.txt$/;

export function resolveSpillDir(env: NodeJS.ProcessEnv = process.env): string | null {
  if (env.ZCODE_FAST_SPILL === "0" || env.ZCODE_FAST_SPILL === "off") return null;
  const custom = env.ZCODE_FAST_CACHE_DIR?.trim();
  if (custom) return path.join(path.resolve(custom), "spills");
  try {
    const home = env.HOME?.trim() || env.USERPROFILE?.trim() || os.homedir();
    if (!home) return null;
    return path.join(path.resolve(home), ".zcode", "cache", "zcode-fast", "spills");
  } catch {
    return null;
  }
}

export async function writeSpillFile(
  tool: SpillToolName,
  rawContent: string,
  env: NodeJS.ProcessEnv = process.env,
): Promise<{ filePath: string; footer: string } | null> {
  const spillDir = resolveSpillDir(env);
  if (!spillDir) return null;
  try {
    await mkdir(spillDir, { recursive: true, mode: 0o700 });
    const st = await lstat(spillDir);
    if (st.isSymbolicLink() || !st.isDirectory()) return null;
    if (process.platform !== "win32") {
      await chmod(spillDir, 0o700).catch(() => {});
    }

    const totalBytes = Buffer.byteLength(rawContent, "utf8");
    const payload =
      totalBytes <= SPILL_MAX_FILE_BYTES
        ? rawContent
        : `${sliceUtf8Bytes(rawContent, SPILL_MAX_FILE_BYTES - 80)}\n... [spill capped at 2 MiB; original ${totalBytes} bytes]\n`;

    const nowMs = Date.now();
    const rand = crypto.randomBytes(6).toString("hex");
    const fileName = `spill-${nowMs}-${tool}-${rand}.txt`;
    const filePath = path.join(spillDir, fileName);
    await writeFile(filePath, payload, { encoding: "utf8", flag: "wx", mode: 0o600 });
    await rotateSpillFiles(spillDir, fileName, nowMs);

    const bytes = Buffer.byteLength(payload, "utf8");
    const sizeLabel =
      bytes < 1024
        ? `${bytes} B`
        : bytes < 1024 * 1024
          ? `${(bytes / 1024).toFixed(1)} KB`
          : `${(bytes / (1024 * 1024)).toFixed(2)} MB`;
    const footer = `\n... [Full output saved: ${filePath} (${sizeLabel}); inspect with Read(offset, limit) or batch_search]`;
    return { filePath, footer };
  } catch {
    return null;
  }
}

async function rotateSpillFiles(
  spillDir: string,
  keepFileName: string,
  nowMs: number,
): Promise<void> {
  try {
    const names = await readdir(spillDir);
    const cutoff = nowMs - SPILL_TTL_MS;
    const survivors: Array<{ name: string; fullPath: string; mtimeMs: number }> = [];

    for (const name of names) {
      if (!SPILL_FILENAME_RE.test(name)) continue;
      const fullPath = path.join(spillDir, name);
      const st = await lstat(fullPath).catch(() => null);
      if (!st || st.isSymbolicLink() || !st.isFile()) continue;
      if (name !== keepFileName && st.mtimeMs < cutoff) {
        await unlink(fullPath).catch(() => {});
        continue;
      }
      survivors.push({ name, fullPath, mtimeMs: st.mtimeMs });
    }

    if (survivors.length <= SPILL_MAX_FILES) return;
    survivors.sort((a, b) => {
      if (a.name === keepFileName) return -1;
      if (b.name === keepFileName) return 1;
      return b.mtimeMs - a.mtimeMs || b.name.localeCompare(a.name);
    });
    for (const target of survivors.slice(SPILL_MAX_FILES)) {
      if (target.name !== keepFileName) {
        await unlink(target.fullPath).catch(() => {});
      }
    }
  } catch {
    // 轮转失败不影响工具返回
  }
}
