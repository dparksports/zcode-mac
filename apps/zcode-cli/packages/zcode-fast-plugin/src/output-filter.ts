import { readFile, stat } from "node:fs/promises";
import path from "node:path";

export const DEFAULT_INLINE_MAX_BYTES = 8_800;

const ESC = String.fromCharCode(0x1b);
const BEL = String.fromCharCode(0x07);
const ANSI_REGEX = new RegExp(
  `${ESC}(?:\\[[0-?]*[ -/]*[@-~]|\\][^${BEL}${ESC}]*(?:${BEL}|${ESC}\\\\)|[@-Z\\\\-_])`,
  "g",
);
const LINE_ERASE_CSI_RE = new RegExp(`${ESC}\\[(?:2K|0?K)`);
const LEADING_CLEAR_TO_EOL_RE = new RegExp(
  `^(?:${ESC}\\[(?:[0-9;]*m|[01]?G|\\?[0-9;]*[hl]))*(?:${ESC}\\[0?K)+`,
);

export function stripAnsi(text: string): string {
  return text.replace(ANSI_REGEX, "");
}

/** 清理 ANSI 转义、回车覆写进度条与被擦除的空 spinner 帧。 */
export function normalizeTerminalOutput(raw: string): string {
  const rawLines = raw.replace(/\r\n/g, "\n").split("\n");
  const normalized: string[] = [];

  for (const rawLine of rawLines) {
    if (rawLine.length === 0) {
      normalized.push("");
      continue;
    }
    const hadErase = LINE_ERASE_CSI_RE.test(rawLine);
    let working = rawLine;
    const lastFullErase = working.lastIndexOf("\x1B[2K");
    if (lastFullErase !== -1) {
      working = working.slice(lastFullErase + 4);
    }
    if (!working.includes("\r") && !hadErase) {
      normalized.push(stripAnsi(working));
      continue;
    }
    let currentFrame = "";
    const frames = working.split("\r");
    for (let idx = 0; idx < frames.length; idx += 1) {
      let seg = frames[idx]!;
      if (idx > 0 && LEADING_CLEAR_TO_EOL_RE.test(seg)) {
        seg = seg.replace(LEADING_CLEAR_TO_EOL_RE, "");
        currentFrame = stripAnsi(seg);
        continue;
      }
      const clean = stripAnsi(seg);
      if (clean.length > 0) currentFrame = clean;
    }
    if (hadErase && currentFrame.length === 0) continue;
    normalized.push(currentFrame);
  }

  return normalized.join("\n").trimEnd();
}

export function sliceUtf8Bytes(text: string, maxBytes: number): string {
  if (!Number.isFinite(maxBytes) || maxBytes <= 0) return "";
  const limit = Math.trunc(maxBytes);
  if (Buffer.byteLength(text, "utf8") <= limit) return text;
  let bytes = 0;
  let end = 0;
  for (let i = 0; i < text.length; ) {
    const cp = text.codePointAt(i)!;
    const unitLen = cp > 0xffff ? 2 : 1;
    const chBytes = cp <= 0x7f ? 1 : cp <= 0x7ff ? 2 : cp <= 0xffff ? 3 : 4;
    if (bytes + chBytes > limit) break;
    bytes += chBytes;
    i += unitLen;
    end = i;
  }
  return text.slice(0, end);
}

export function sliceUtf8BytesTail(text: string, maxBytes: number): string {
  if (!Number.isFinite(maxBytes) || maxBytes <= 0) return "";
  const limit = Math.trunc(maxBytes);
  if (Buffer.byteLength(text, "utf8") <= limit) return text;
  let bytes = 0;
  let start = text.length;
  for (let i = text.length; i > 0; ) {
    let unitLen = 1;
    let cp: number;
    const code = text.charCodeAt(i - 1);
    if (
      i >= 2 &&
      code >= 0xdc00 &&
      code <= 0xdfff &&
      text.charCodeAt(i - 2) >= 0xd800 &&
      text.charCodeAt(i - 2) <= 0xdbff
    ) {
      unitLen = 2;
      cp = text.codePointAt(i - 2)!;
    } else {
      cp = code;
    }
    const chBytes = cp <= 0x7f ? 1 : cp <= 0x7ff ? 2 : cp <= 0xffff ? 3 : 4;
    if (bytes + chBytes > limit) break;
    bytes += chBytes;
    i -= unitLen;
    start = i;
  }
  return text.slice(start);
}

export function truncateWithByteNotice(text: string, maxBytes: number): string {
  const limit = Math.trunc(maxBytes);
  if (!Number.isFinite(limit) || limit <= 0) return "";
  const totalBytes = Buffer.byteLength(text, "utf8");
  if (totalBytes <= limit) return text;
  if (limit < 56) {
    return limit <= 3 ? sliceUtf8Bytes(text, limit) : `${sliceUtf8Bytes(text, limit - 3)}...`;
  }
  const noticeReserve = Buffer.byteLength(
    `\n... [truncated: showed ${totalBytes} of ${totalBytes} bytes]`,
    "utf8",
  );
  const cutoff = Math.max(8, limit - noticeReserve);
  let slice = sliceUtf8Bytes(text, cutoff);
  const nl = slice.lastIndexOf("\n");
  if (nl > 0 && Buffer.byteLength(slice.slice(0, nl), "utf8") > cutoff * 0.6) {
    slice = slice.slice(0, nl);
  }
  const shown = Buffer.byteLength(slice, "utf8");
  const out = `${slice}\n... [truncated: showed ${shown} of ${totalBytes} bytes]`;
  return Buffer.byteLength(out, "utf8") <= limit ? out : sliceUtf8Bytes(out, limit);
}

export function truncateHeadTailWithByteNotice(text: string, maxBytes: number): string {
  const limit = Math.trunc(maxBytes);
  if (!Number.isFinite(limit) || limit <= 0) return "";
  const totalBytes = Buffer.byteLength(text, "utf8");
  if (totalBytes <= limit) return text;
  if (limit < 140) return truncateWithByteNotice(text, limit);

  const reserve = Buffer.byteLength(
    `\n... [truncated: folded ${totalBytes} middle bytes; total ${totalBytes} bytes] ...\n`,
    "utf8",
  );
  const contentBytes = limit - reserve;
  if (contentBytes < 48) return truncateWithByteNotice(text, limit);

  const headBudget = Math.max(20, Math.floor(contentBytes * 0.4));
  const tailBudget = Math.max(28, contentBytes - headBudget);

  let head = sliceUtf8Bytes(text, headBudget);
  const lastNl = head.lastIndexOf("\n");
  if (lastNl > 0 && Buffer.byteLength(head.slice(0, lastNl), "utf8") > headBudget * 0.5) {
    head = head.slice(0, lastNl);
  }

  let tail = sliceUtf8BytesTail(text, tailBudget);
  const firstNl = tail.indexOf("\n");
  if (firstNl !== -1 && Buffer.byteLength(tail.slice(firstNl + 1), "utf8") > tailBudget * 0.5) {
    tail = tail.slice(firstNl + 1);
  }

  const omitted = Math.max(
    1,
    totalBytes - Buffer.byteLength(head, "utf8") - Buffer.byteLength(tail, "utf8"),
  );
  const marker = `\n... [truncated: folded ${omitted} middle bytes; total ${totalBytes} bytes] ...\n`;
  const result = `${head}${marker}${tail}`;
  return Buffer.byteLength(result, "utf8") <= limit
    ? result
    : truncateWithByteNotice(result, limit);
}

export function computeWaterFillBudgets(sizes: readonly number[], totalBudget: number): number[] {
  if (sizes.length === 0) return [];
  const budgets = Array.from({ length: sizes.length }, () => 0);
  let remaining = Math.max(0, Math.trunc(totalBudget));
  const ordered = sizes
    .map((size, idx) => ({ idx, size: Math.max(0, Math.trunc(size)) }))
    .sort((a, b) => a.size - b.size || a.idx - b.idx);

  for (let i = 0; i < ordered.length; i += 1) {
    const left = ordered.length - i;
    const share = Math.floor(remaining / left);
    const item = ordered[i]!;
    if (item.size <= share) {
      budgets[item.idx] = item.size;
      remaining -= item.size;
    } else {
      for (let j = i; j < ordered.length; j += 1) {
        const rem = ordered.length - j;
        const alloc = Math.floor(remaining / rem);
        budgets[ordered[j]!.idx] = alloc;
        remaining -= alloc;
      }
      break;
    }
  }
  return budgets;
}

export function fitSectionsToByteBudget(
  sections: readonly string[],
  maxBytes: number,
  separator = "\n\n",
  mode: "head" | "head-tail" = "head",
): string {
  if (sections.length === 0 || maxBytes <= 0) return "";
  const joined = sections.join(separator);
  if (Buffer.byteLength(joined, "utf8") <= maxBytes) return joined;

  const truncate = mode === "head-tail" ? truncateHeadTailWithByteNotice : truncateWithByteNotice;
  const sepBytes = Buffer.byteLength(separator, "utf8") * (sections.length - 1);
  if (sepBytes >= maxBytes) return truncate(joined, maxBytes);

  const budgets = computeWaterFillBudgets(
    sections.map((section) => Buffer.byteLength(section, "utf8")),
    maxBytes - sepBytes,
  );
  const fitted = sections
    .map((section, idx) => truncate(section, budgets[idx] ?? 0))
    .join(separator);
  return Buffer.byteLength(fitted, "utf8") <= maxBytes ? fitted : truncate(fitted, maxBytes);
}

const BENIGN_ZERO_COUNT_RE =
  /\b(?:0|no)\s+(?:errors?|warnings?|fail(?:ed|ures?|ing)?)(?:\(s\))?(?=$|[\s,;.)\]|])|\b(?:errors?|warnings?|failures?|failed)\s*(?::|=)\s*0\b/gi;
const DANGER_TOKEN_RE =
  /(?:\berr!|\b(?:errors?|fail(?:ed|ing|ure|ures)?|warns?|warnings?|exceptions?|tracebacks?|panics?|fatals?|assertions?|ts\d{4}|e\d{4}|cannot find|not found|unexpected|timed out|timeout|sigkill|sigsegv)\b|[✖✕✘✗×]\s+)/i;
const ALWAYS_NOISE_LINE_PATTERNS: readonly RegExp[] = [
  /^\[ERROR\]\s*(?:To see the full stack trace|Re-run Maven using the -X|For more information about the errors|\[Help \d+\]|->\s*\[Help \d+\])/i,
  /^\(node:\d+\)\s*ExperimentalWarning:/,
  /^\(Use `node --trace-warnings/,
];
const JSON_INFO_LOG_PATTERNS: readonly RegExp[] = [
  /^\s*\{"level":(?:10|20|30)\b/,
  /^\s*\{[^}]*"level"\s*:\s*"(?:trace|debug|info)"/i,
];
const GREEN_PROGRESS_PATTERNS: readonly RegExp[] = [
  /^(?:vite|rollup|esbuild|webpack|rspack|tsup|rolldown)\s+v?\d/i,
  /^(?:[✓✔]\s*)?\d+\s+modules?\s+transformed\.?$/i,
  /^(?:transforming|rendering chunks|computing (?:gzip|brotli) size|building|bundling|minifying|emitting assets)/i,
  /^(?:\.\.?\/)?(?:dist|build|out|\.next|assets|lib)\/\S+\s+\d+(?:\.\d+)?\s*(?:B|kB|KB|MB|KiB|MiB)\b/i,
  /^[✓✔]\s+\S/,
  /^PASS\s+\S/,
  /^(?:---\s+PASS:\s*|===\s+(?:RUN|PAUSE|CONT)\s+)\S/,
  /^ok\t\S/,
  /^ok\s+\S+\s+(?:\d+(?:\.\d+)?s|\(cached\))/i,
  /^test\s+\S+\s+\.\.\.\s+ok\b/,
  /^\S+\.py(?:::\S+)?\s+(?:PASSED|\.+)(?:\s+\[\s*\d+%\])?$/,
  /^(?:Compiling|Checking|Downloading|Downloaded|Updating|Fresh|Finished)\s+\S/,
  /^>\s+Task\s+:[\w:.-]+\s+(?:UP-TO-DATE|FROM-CACHE|NO-SOURCE|SKIPPED)\s*$/,
  /^\[INFO\]\s*(?:Building|Compiling|Downloading|Downloaded|Installing|Packaging|Running|Tests run:\s*\d+,\s*Failures:\s*0,\s*Errors:\s*0)/i,
  /^(?:Scope:|Tasks:|Cached:|cache hit, replaying logs|>\s+\S)/i,
];

function isFailureNoiseLine(line: string): boolean {
  // 修复原因：固定噪音行（如 Maven `[ERROR] To see the full stack trace...`）含 ERROR 词，
  // 必须先于 JSON info 日志的 error 关键词保护直接剔除。
  if (ALWAYS_NOISE_LINE_PATTERNS.some((re) => re.test(line))) return true;
  if (JSON_INFO_LOG_PATTERNS.some((re) => re.test(line))) {
    return !/"statusCode"\s*:\s*5\d\d|\b(?:error|exception|failed|fatal)\b/i.test(
      line.replace(BENIGN_ZERO_COUNT_RE, " "),
    );
  }
  return false;
}

function isGreenProgressLine(line: string): boolean {
  const trimmed = line.trim();
  if (!trimmed) return false;
  if (
    /^(?:[✓✔]\s+\S|---\s+PASS:\s+\S|PASS\s+\S|test\s+\S+\s+\.\.\.\s+ok\b|\S+\.py::\S+\s+PASSED)/.test(
      trimmed,
    )
  ) {
    return !/[✖✕✘✗×]/.test(trimmed);
  }
  if (DANGER_TOKEN_RE.test(trimmed.replace(BENIGN_ZERO_COUNT_RE, " "))) return false;
  return GREEN_PROGRESS_PATTERNS.some((re) => re.test(trimmed));
}

/** 折叠连续 >=4 行绿色构建/测试进度行，始终保留末尾 15 行摘要上下文。 */
export function foldGreenBuildPhaseLines(lines: readonly string[]): {
  lines: string[];
  collapsedLines: number;
} {
  const foldableEnd = Math.max(0, lines.length - 15);
  if (foldableEnd < 4) return { lines: [...lines], collapsedLines: 0 };

  const out: string[] = [];
  let collapsedLines = 0;
  let i = 0;
  while (i < foldableEnd) {
    if (!isGreenProgressLine(lines[i]!)) {
      out.push(lines[i]!);
      i += 1;
      continue;
    }
    const start = i;
    let lastGreen = i;
    let count = 1;
    i += 1;
    while (i < foldableEnd) {
      const cur = lines[i]!;
      if (isGreenProgressLine(cur)) {
        lastGreen = i;
        count += 1;
        i += 1;
      } else if (cur.trim() === "") {
        i += 1;
      } else {
        break;
      }
    }
    const runLen = lastGreen - start + 1;
    if (count >= 4) {
      const preview = lines[lastGreen]!.trim().slice(0, 110);
      const placeholder = `... (collapsed ${runLen} build/pass lines; last: ${preview})`;
      const origLen = lines.slice(start, lastGreen + 1).join("\n").length;
      if (placeholder.length < origLen) {
        out.push(placeholder);
        collapsedLines += runLen;
      } else {
        out.push(...lines.slice(start, lastGreen + 1));
      }
    } else {
      out.push(...lines.slice(start, lastGreen + 1));
    }
    i = lastGreen + 1;
  }

  for (let j = foldableEnd; j < lines.length; j += 1) {
    out.push(lines[j]!);
  }
  return { lines: out, collapsedLines };
}

export function compactCommandOutput(input: {
  stdout: string;
  stderr: string;
  exitCode: number | null;
  outputMode: "compact" | "full";
  maxBytes: number;
}): { text: string; truncated: boolean; fullNormalized: string } {
  const cleanStdout = normalizeTerminalOutput(input.stdout);
  const cleanStderr = normalizeTerminalOutput(input.stderr);
  const combined = [cleanStdout, cleanStderr].filter(Boolean).join("\n");
  if (!combined) {
    return { text: "(no output)", truncated: false, fullNormalized: "" };
  }

  const passed = input.exitCode === 0;
  if (passed && input.outputMode === "compact") {
    const lines = combined
      .split("\n")
      .map((l) => l.trim())
      .filter(Boolean);
    const summaryLine =
      [...lines]
        .reverse()
        .find((l) =>
          /\b(?:passed|passing|succeeded|built in|done in|0 errors|0 warnings|ok)\b/i.test(l),
        ) ??
      lines[lines.length - 1] ??
      "ok";
    const text = truncateWithByteNotice(summaryLine, Math.min(240, input.maxBytes));
    return { text, truncated: lines.length > 1, fullNormalized: combined };
  }

  let lines = combined.split("\n");
  if (!passed) {
    lines = lines.filter((line) => !isFailureNoiseLine(line));
  }
  const folded = foldGreenBuildPhaseLines(lines);
  const joined = folded.lines.join("\n");
  const overBudget = Buffer.byteLength(joined, "utf8") > input.maxBytes;
  const text = overBudget ? truncateHeadTailWithByteNotice(joined, input.maxBytes) : joined;
  return {
    text,
    truncated: overBudget || folded.collapsedLines > 0,
    fullNormalized: combined,
  };
}

const PAREN_DIAG_RE =
  /^\s*(?:[-*]\s+)?((?:[A-Za-z]:[\\/])?[^():\r\n]+?)\((\d+)(?:,\d+)?\)\s*:\s*(?:fatal\s+)?error\b/i;
const COLON_DIAG_RE =
  /^\s*(?:[-*]\s+)?((?:[A-Za-z]:[\\/])?[^:\r\n]+\.[A-Za-z0-9_]+):(\d+)(?::\d+)?\s*(?::|-)?\s*.*(?:error|TS\d{4}|undefined|cannot find|syntaxerror|typeerror)/i;

/** 提取失败输出中前 3 处工作区内 file:line 错误的 ±2 行源码上下文，减少一次额外 Read 轮次。 */
export async function hydrateErrorSourceContext(
  errorText: string,
  cwd: string,
  maxBytes = 1_400,
): Promise<string> {
  if (!errorText || maxBytes < 120) return "";
  const rootAbs = path.resolve(cwd);
  const sites: Array<{ absPath: string; relPath: string; line: number }> = [];
  const seen = new Set<string>();

  for (const rawLine of errorText.split(/\r?\n/u).slice(0, 120)) {
    if (sites.length >= 3) break;
    const match = PAREN_DIAG_RE.exec(rawLine) ?? COLON_DIAG_RE.exec(rawLine);
    if (!match?.[1] || !match[2]) continue;
    const lineNum = Number.parseInt(match[2], 10);
    if (!Number.isInteger(lineNum) || lineNum <= 0) continue;
    const candidate = path.resolve(rootAbs, match[1].trim());
    const rel = path.relative(rootAbs, candidate);
    if (!rel || rel.startsWith("..") || path.isAbsolute(rel)) continue;
    const key = `${rel}:${lineNum}`;
    if (seen.has(key)) continue;
    seen.add(key);
    sites.push({ absPath: candidate, relPath: rel.replace(/\\/g, "/"), line: lineNum });
  }

  if (sites.length === 0) return "";

  const snippets: string[] = [];
  for (const site of sites) {
    try {
      const st = await stat(site.absPath);
      if (!st.isFile() || st.size > 512 * 1024) continue;
      const content = await readFile(site.absPath, "utf8");
      const fileLines = content.split(/\r?\n/u);
      const start = Math.max(1, site.line - 2);
      const end = Math.min(fileLines.length, site.line + 2);
      const body = [];
      for (let ln = start; ln <= end; ln += 1) {
        const mark = ln === site.line ? ">" : " ";
        body.push(`${mark}${ln}| ${(fileLines[ln - 1] ?? "").slice(0, 150)}`);
      }
      snippets.push(`${site.relPath}:${site.line}\n${body.join("\n")}`);
    } catch {
      continue;
    }
  }

  if (snippets.length === 0) return "";
  return truncateWithByteNotice(`Source context:\n${snippets.join("\n")}`, maxBytes);
}
