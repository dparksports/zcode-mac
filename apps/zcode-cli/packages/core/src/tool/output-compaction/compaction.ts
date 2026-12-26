import { dropLeadingLowSurrogate, dropTrailingHighSurrogate } from "@zcode/contracts";

export const SAVER_BASH_SUCCESS_MAX_CHARS = 12_000;
export const SAVER_BASH_FAILURE_MAX_CHARS = 10_000;

export interface DiagnosticErrorSite {
  readonly rawPath: string;
  readonly line: number;
}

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

const BENIGN_ZERO_COUNT_RE =
  /\b(?:0|no)\s+(?:errors?|warnings?|fail(?:ed|ures?|ing)?)(?:\(s\))?(?=$|[\s,;.)\]|])|\b(?:errors?|warnings?|failures?|failed)\s*(?::|=)\s*0\b/gi;
const DANGER_TOKEN_RE =
  /(?:\berr!|\b(?:errors?|fail(?:ed|ing|ure|ures)?|warns?|warnings?|exceptions?|tracebacks?|panics?|fatals?|assertions?|ts\d{4}|e\d{4}|cannot find|not found|unexpected|timed out|timeout|sigkill|sigsegv)\b|[✖✕✘✗×]\s+)/i;

const ALWAYS_NOISE_PATTERNS: readonly RegExp[] = [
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

const PAREN_DIAG_RE =
  /^\s*(?:[-*]\s+)?((?:[A-Za-z]:[\\/])?[^():\r\n]+?)\((\d+)(?:,\d+)?\)\s*:\s*(?:fatal\s+)?error\b/i;
const COLON_DIAG_RE =
  /^\s*(?:[-*]\s+)?((?:[A-Za-z]:[\\/])?[^:\r\n]+\.[A-Za-z0-9_]+):(\d+)(?::\d+)?\s*(?::|-)?\s*.*(?:error|TS\d{4}|undefined|cannot find|syntaxerror|typeerror)/i;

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
      normalized.push(working.replace(ANSI_REGEX, ""));
      continue;
    }
    let currentFrame = "";
    const frames = working.split("\r");
    for (let idx = 0; idx < frames.length; idx += 1) {
      let seg = frames[idx]!;
      if (idx > 0 && LEADING_CLEAR_TO_EOL_RE.test(seg)) {
        seg = seg.replace(LEADING_CLEAR_TO_EOL_RE, "");
        currentFrame = seg.replace(ANSI_REGEX, "");
        continue;
      }
      const clean = seg.replace(ANSI_REGEX, "");
      if (clean.length > 0) currentFrame = clean;
    }
    if (hadErase && currentFrame.length === 0) continue;
    normalized.push(currentFrame);
  }

  return normalized.join("\n").trimEnd();
}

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

export function compactBashSuccessOutput(
  raw: string,
  maxChars = SAVER_BASH_SUCCESS_MAX_CHARS,
): string {
  if (!raw) return "";
  const clean = normalizeTerminalOutput(raw);
  const folded = foldGreenBuildPhaseLines(clean.split("\n")).lines.join("\n");
  return headTailTruncateChars(folded, maxChars);
}

export function compactBashFailureOutput(
  raw: string,
  maxChars = SAVER_BASH_FAILURE_MAX_CHARS,
): string {
  if (!raw) return "";
  const clean = normalizeTerminalOutput(raw);
  const filtered = clean.split("\n").filter((line) => !isFailureNoiseLine(line));
  const folded = foldGreenBuildPhaseLines(filtered).lines.join("\n");
  return headTailTruncateChars(folded, maxChars);
}

export function extractDiagnosticErrorSites(text: string, maxSites = 3): DiagnosticErrorSite[] {
  if (!text || maxSites <= 0) return [];
  const sites: DiagnosticErrorSite[] = [];
  const seen = new Set<string>();
  for (const rawLine of text.split(/\r?\n/u).slice(0, 150)) {
    if (sites.length >= maxSites) break;
    const match = PAREN_DIAG_RE.exec(rawLine) ?? COLON_DIAG_RE.exec(rawLine);
    if (!match?.[1] || !match[2]) continue;
    const line = Number.parseInt(match[2], 10);
    if (!Number.isInteger(line) || line <= 0) continue;
    const rawPath = match[1].trim();
    const key = `${rawPath}:${line}`;
    if (seen.has(key)) continue;
    seen.add(key);
    sites.push({ rawPath, line });
  }
  return sites;
}

function isFailureNoiseLine(line: string): boolean {
  // 修复原因：Maven 尾注本身带 `[ERROR]` 前缀，若与结构化 JSON 日志共用 error 关键词兜底检查会误保留。
  // 固定噪音模式直接剔除，仅对结构化 info JSON 日志做 5xx/error 安全豁免。
  if (ALWAYS_NOISE_PATTERNS.some((re) => re.test(line))) return true;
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

function headTailTruncateChars(text: string, maxChars: number): string {
  if (maxChars <= 0 || text.length <= maxChars) return text;
  if (maxChars < 120) return dropTrailingHighSurrogate(text.slice(0, maxChars));
  const headChars = Math.floor(maxChars * 0.4);
  const tailChars = maxChars - headChars - 64;
  if (tailChars <= 20) return dropTrailingHighSurrogate(text.slice(0, maxChars));
  const head = dropTrailingHighSurrogate(text.slice(0, headChars));
  const tail = dropLeadingLowSurrogate(text.slice(text.length - tailChars));
  const omitted = Math.max(1, text.length - head.length - tail.length);
  return `${head}\n\n... [${omitted} characters folded in Token Saver mode] ...\n\n${tail}`;
}
