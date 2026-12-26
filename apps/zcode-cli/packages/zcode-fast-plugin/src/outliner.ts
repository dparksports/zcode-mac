import { readFile, stat } from "node:fs/promises";
import path from "node:path";

export interface SymbolEntry {
  readonly kind: string;
  readonly name: string;
  readonly startLine: number;
  readonly endLine: number;
  readonly signature: string;
  readonly exported?: boolean;
}

interface CachedOutline {
  readonly mtimeMs: number;
  readonly size: number;
  readonly lineCount: number;
  readonly symbols: readonly SymbolEntry[];
}

const OUTLINE_CACHE_MAX = 256;
const outlineCache = new Map<string, CachedOutline>();

const BRACE_EXTS = new Set([
  ".ts",
  ".tsx",
  ".mts",
  ".cts",
  ".js",
  ".jsx",
  ".mjs",
  ".cjs",
  ".go",
  ".rs",
  ".java",
  ".kt",
  ".kts",
  ".cs",
  ".c",
  ".cc",
  ".cpp",
  ".cxx",
  ".h",
  ".hpp",
  ".swift",
]);

export function extractOutline(filePath: string, content: string): SymbolEntry[] {
  const ext = path.extname(filePath).toLowerCase();
  const base = path.basename(filePath);
  const lines = content.split(/\r?\n/u);

  if (ext === ".md" || ext === ".mdx") return extractMarkdown(lines);
  if (ext === ".json" || ext === ".jsonc") return extractJsonKeys(lines);
  if (ext === ".yaml" || ext === ".yml") return extractYamlKeys(lines);
  if (ext === ".py") return extractPython(lines);
  if (ext === ".sh" || ext === ".bash" || ext === ".zsh") return extractShell(lines);
  if (base === "Makefile" || ext === ".mk") return extractMakefile(lines);
  if (ext === ".sql") return extractSql(lines);
  if (ext === ".css" || ext === ".scss" || ext === ".less") return extractCss(lines);
  if (ext === ".vue" || ext === ".svelte" || ext === ".astro" || ext === ".html") {
    return extractMarkup(lines);
  }
  if (BRACE_EXTS.has(ext)) return extractBraceLanguage(lines, ext);
  return extractGenericFallback(lines);
}

export async function extractCachedOutline(
  absPath: string,
): Promise<{ lineCount: number; symbols: readonly SymbolEntry[]; content?: string }> {
  const st = await stat(absPath);
  const cached = outlineCache.get(absPath);
  if (cached && cached.mtimeMs === st.mtimeMs && cached.size === st.size) {
    outlineCache.delete(absPath);
    outlineCache.set(absPath, cached);
    return { lineCount: cached.lineCount, symbols: cached.symbols };
  }
  const content = await readFile(absPath, "utf8");
  const lineCount = content.length === 0 ? 0 : content.split(/\r?\n/u).length;
  const symbols = extractOutline(absPath, content);
  outlineCache.delete(absPath);
  outlineCache.set(absPath, { mtimeMs: st.mtimeMs, size: st.size, lineCount, symbols });
  if (outlineCache.size > OUTLINE_CACHE_MAX) {
    const oldest = outlineCache.keys().next().value;
    if (oldest !== undefined) outlineCache.delete(oldest);
  }
  return { lineCount, symbols, content };
}

export function formatOutline(
  displayPath: string,
  symbols: readonly SymbolEntry[],
  lineCount: number,
  mode: "outline" | "skeleton" = "outline",
): string {
  const header = `## ${displayPath} (${lineCount} lines, ${symbols.length} symbols)`;
  if (symbols.length === 0) return `${header}\n  (no top-level symbols detected)`;
  const rows = symbols.map((sym) => {
    const range =
      sym.startLine === sym.endLine ? `L${sym.startLine}` : `L${sym.startLine}-L${sym.endLine}`;
    if (mode === "skeleton") {
      return `  ${range} ${sym.signature}`;
    }
    const exp = sym.exported ? "export " : "";
    return `  ${range} [${exp}${sym.kind}] ${sym.name}`;
  });
  return `${header}\n${rows.join("\n")}`;
}

function findBraceBlockEnd(lines: readonly string[], startIdx: number): number {
  let depth = 0;
  let seenOpen = false;
  for (let i = startIdx; i < lines.length; i += 1) {
    const line = lines[i]!;
    for (let j = 0; j < line.length; j += 1) {
      const ch = line[j]!;
      if (ch === "{") {
        depth += 1;
        seenOpen = true;
      } else if (ch === "}") {
        depth -= 1;
        if (seenOpen && depth <= 0) return i + 1;
      }
    }
    if (!seenOpen && i > startIdx + 2) return startIdx + 1;
  }
  return seenOpen ? lines.length : startIdx + 1;
}

function extractBraceLanguage(lines: readonly string[], ext: string): SymbolEntry[] {
  const out: SymbolEntry[] = [];
  const isTsJs = [".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs"].includes(ext);

  for (let i = 0; i < lines.length; i += 1) {
    const raw = lines[i]!;
    const trimmed = raw.trim();
    if (
      !trimmed ||
      trimmed.startsWith("//") ||
      trimmed.startsWith("*") ||
      trimmed.startsWith("/*")
    ) {
      continue;
    }

    if (isTsJs) {
      const fnMatch =
        /^(export\s+(?:default\s+)?)?(?:async\s+)?function\s*\*?\s+([A-Za-z_$][\w$]*)/.exec(
          trimmed,
        );
      if (fnMatch) {
        out.push({
          kind: "function",
          name: fnMatch[2]!,
          startLine: i + 1,
          endLine: findBraceBlockEnd(lines, i),
          signature: compactSignature(trimmed),
          exported: Boolean(fnMatch[1]),
        });
        continue;
      }
      const clsMatch =
        /^(export\s+(?:default\s+)?)?(?:abstract\s+)?(class|interface|type|enum)\s+([A-Za-z_$][\w$]*)/.exec(
          trimmed,
        );
      if (clsMatch) {
        const endLine = trimmed.includes("{") ? findBraceBlockEnd(lines, i) : i + 1;
        out.push({
          kind: clsMatch[2]!,
          name: clsMatch[3]!,
          startLine: i + 1,
          endLine,
          signature: compactSignature(trimmed),
          exported: Boolean(clsMatch[1]),
        });
        continue;
      }
      const constFnMatch =
        /^(export\s+)?(const|let)\s+([A-Za-z_$][\w$]*)\s*(?::[^=]+)?=\s*(?:async\s*)?(?:\(|[A-Za-z_$][\w$]*\s*=>|function\b)/.exec(
          trimmed,
        );
      if (constFnMatch) {
        out.push({
          kind: "const",
          name: constFnMatch[3]!,
          startLine: i + 1,
          endLine: findBraceBlockEnd(lines, i),
          signature: compactSignature(trimmed),
          exported: Boolean(constFnMatch[1]),
        });
        continue;
      }
      const expConst = /^export\s+(?:const|let|var)\s+([A-Za-z_$][\w$]*)\b/.exec(trimmed);
      if (expConst) {
        out.push({
          kind: "const",
          name: expConst[1]!,
          startLine: i + 1,
          endLine: trimmed.includes("{") ? findBraceBlockEnd(lines, i) : i + 1,
          signature: compactSignature(trimmed),
          exported: true,
        });
        continue;
      }
      const testMatch = /^(?:describe|it|test)(?:\.(?:only|skip|each))?\(\s*(['"`])(.+?)\1/.exec(
        trimmed,
      );
      if (testMatch) {
        out.push({
          kind: "test",
          name: testMatch[2]!.slice(0, 60),
          startLine: i + 1,
          endLine: findBraceBlockEnd(lines, i),
          signature: compactSignature(trimmed),
        });
        continue;
      }
      continue;
    }

    if (ext === ".go") {
      const goFn = /^func\s+(?:\([^)]+\)\s*)?([A-Za-z_]\w*)\s*\(/.exec(trimmed);
      if (goFn) {
        out.push({
          kind: "func",
          name: goFn[1]!,
          startLine: i + 1,
          endLine: findBraceBlockEnd(lines, i),
          signature: compactSignature(trimmed),
          exported: /^[A-Z]/.test(goFn[1]!),
        });
        continue;
      }
      const goType = /^type\s+([A-Za-z_]\w*)\s+(struct|interface)\b/.exec(trimmed);
      if (goType) {
        out.push({
          kind: goType[2]!,
          name: goType[1]!,
          startLine: i + 1,
          endLine: findBraceBlockEnd(lines, i),
          signature: compactSignature(trimmed),
          exported: /^[A-Z]/.test(goType[1]!),
        });
      }
      continue;
    }

    if (ext === ".rs") {
      const rsMatch =
        /^(pub(?:\([^)]*\))?\s+)?(?:async\s+)?(fn|struct|enum|trait|impl|mod)\s+([A-Za-z_]\w*)/.exec(
          trimmed,
        );
      if (rsMatch) {
        out.push({
          kind: rsMatch[2]!,
          name: rsMatch[3]!,
          startLine: i + 1,
          endLine: findBraceBlockEnd(lines, i),
          signature: compactSignature(trimmed),
          exported: Boolean(rsMatch[1]),
        });
      }
      continue;
    }

    const cLike =
      /^(?:public|private|protected|internal|export|static|final|abstract|override|async|open|data|sealed|suspend|\s)*\b(class|interface|struct|enum|protocol|func|fun|void|int|bool|string|auto)\s+([A-Za-z_]\w*)/.exec(
        trimmed,
      );
    if (cLike && !trimmed.endsWith(";")) {
      out.push({
        kind: cLike[1]!,
        name: cLike[2]!,
        startLine: i + 1,
        endLine: findBraceBlockEnd(lines, i),
        signature: compactSignature(trimmed),
      });
    }
  }
  return out;
}

function extractPython(lines: readonly string[]): SymbolEntry[] {
  const out: SymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const raw = lines[i]!;
    const match = /^(\s*)(?:async\s+)?(def|class)\s+([A-Za-z_]\w*)/.exec(raw);
    if (!match) continue;
    const indent = match[1]!.length;
    let end = i + 1;
    for (let j = i + 1; j < lines.length; j += 1) {
      const next = lines[j]!;
      if (!next.trim() || next.trimStart().startsWith("#")) continue;
      const nextIndent = next.length - next.trimStart().length;
      if (nextIndent <= indent) break;
      end = j + 1;
    }
    out.push({
      kind: match[2]!,
      name: match[3]!,
      startLine: i + 1,
      endLine: end,
      signature: compactSignature(raw.trim()),
    });
  }
  return out;
}

function extractMarkdown(lines: readonly string[]): SymbolEntry[] {
  const out: SymbolEntry[] = [];
  let inFence = false;
  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i]!.trim();
    if (trimmed.startsWith("```")) {
      inFence = !inFence;
      continue;
    }
    if (inFence) continue;
    const m = /^(#{1,4})\s+(.+)$/.exec(trimmed);
    if (m) {
      out.push({
        kind: `h${m[1]!.length}`,
        name: m[2]!.trim(),
        startLine: i + 1,
        endLine: i + 1,
        signature: trimmed,
      });
    }
  }
  return out;
}

function extractJsonKeys(lines: readonly string[]): SymbolEntry[] {
  const out: SymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const m = /^  "([^"]+)"\s*:/.exec(lines[i]!);
    if (m) {
      out.push({ kind: "key", name: m[1]!, startLine: i + 1, endLine: i + 1, signature: m[1]! });
    }
  }
  return out;
}

function extractYamlKeys(lines: readonly string[]): SymbolEntry[] {
  const out: SymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const m = /^([A-Za-z0-9_.-]+)\s*:/.exec(lines[i]!);
    if (m) {
      out.push({ kind: "key", name: m[1]!, startLine: i + 1, endLine: i + 1, signature: m[1]! });
    }
  }
  return out;
}

function extractShell(lines: readonly string[]): SymbolEntry[] {
  const out: SymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i]!.trim();
    const m = /^(?:function\s+)?([A-Za-z_]\w*)\s*\(\)\s*\{?/.exec(trimmed);
    if (m) {
      out.push({
        kind: "function",
        name: m[1]!,
        startLine: i + 1,
        endLine: findBraceBlockEnd(lines, i),
        signature: compactSignature(trimmed),
      });
    }
  }
  return out;
}

function extractMakefile(lines: readonly string[]): SymbolEntry[] {
  const out: SymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const m = /^([A-Za-z0-9_.-]+)\s*:(?!=)/.exec(lines[i]!);
    if (m && !m[1]!.startsWith(".")) {
      out.push({ kind: "target", name: m[1]!, startLine: i + 1, endLine: i + 1, signature: m[1]! });
    }
  }
  return out;
}

function extractSql(lines: readonly string[]): SymbolEntry[] {
  const out: SymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i]!.trim();
    const m =
      /^CREATE\s+(?:OR\s+REPLACE\s+)?(TABLE|VIEW|INDEX|FUNCTION|PROCEDURE|TRIGGER)\s+(?:IF\s+NOT\s+EXISTS\s+)?([`"\w.]+)/i.exec(
        trimmed,
      );
    if (m) {
      out.push({
        kind: m[1]!.toLowerCase(),
        name: m[2]!,
        startLine: i + 1,
        endLine: i + 1,
        signature: compactSignature(trimmed),
      });
    }
  }
  return out;
}

function extractCss(lines: readonly string[]): SymbolEntry[] {
  const out: SymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i]!.trim();
    if (/^(?:@(?:media|keyframes|layer|supports)|[.#a-zA-Z][\w\s>+~:()[\]-]*)\s*\{/.test(trimmed)) {
      const name = trimmed.replace(/\s*\{.*$/, "").slice(0, 64);
      out.push({
        kind: "rule",
        name,
        startLine: i + 1,
        endLine: findBraceBlockEnd(lines, i),
        signature: name,
      });
    }
  }
  return out;
}

function extractMarkup(lines: readonly string[]): SymbolEntry[] {
  const out: SymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i]!.trim();
    const tag = /^<(template|script|style)\b[^>]*>/i.exec(trimmed);
    if (tag) {
      const tagName = tag[1]!.toLowerCase();
      let end = i + 1;
      for (let j = i + 1; j < lines.length; j += 1) {
        if (lines[j]!.toLowerCase().includes(`</${tagName}>`)) {
          end = j + 1;
          break;
        }
      }
      out.push({
        kind: "section",
        name: `<${tagName}>`,
        startLine: i + 1,
        endLine: end,
        signature: trimmed,
      });
    }
  }
  return out;
}

function extractGenericFallback(lines: readonly string[]): SymbolEntry[] {
  const out: SymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i]!.trim();
    const m = /^(?:export\s+)?(?:function|class|def|fn|func)\s+([A-Za-z_]\w*)/.exec(trimmed);
    if (m) {
      out.push({
        kind: "symbol",
        name: m[1]!,
        startLine: i + 1,
        endLine: i + 1,
        signature: compactSignature(trimmed),
      });
    }
  }
  return out;
}

function compactSignature(line: string): string {
  return line
    .replace(/\s*\{.*$/, "")
    .trim()
    .slice(0, 110);
}
