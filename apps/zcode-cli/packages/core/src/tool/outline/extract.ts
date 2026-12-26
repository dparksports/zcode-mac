import path from "node:path";

export interface OutlineSymbolEntry {
  readonly kind: string;
  readonly name: string;
  readonly startLine: number;
  readonly endLine: number;
  readonly signature: string;
  readonly exported?: boolean;
}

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

export function extractSymbolsFromSource(filePath: string, content: string): OutlineSymbolEntry[] {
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

export function formatFileOutline(
  displayPath: string,
  symbols: readonly OutlineSymbolEntry[],
  lineCount: number,
  mode: "outline" | "skeleton",
): string {
  const header = `## ${displayPath} (${lineCount} lines, ${symbols.length} symbols)`;
  if (symbols.length === 0) return `${header}\n  (no top-level symbols detected)`;
  const rows = symbols.map((sym) => {
    const range =
      sym.startLine === sym.endLine ? `L${sym.startLine}` : `L${sym.startLine}-L${sym.endLine}`;
    if (mode === "skeleton") return `  ${range} ${sym.signature}`;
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

function extractBraceLanguage(lines: readonly string[], ext: string): OutlineSymbolEntry[] {
  const out: OutlineSymbolEntry[] = [];
  const isTsJs = [".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs"].includes(ext);

  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i]!.trim();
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
        out.push({
          kind: clsMatch[2]!,
          name: clsMatch[3]!,
          startLine: i + 1,
          endLine: trimmed.includes("{") ? findBraceBlockEnd(lines, i) : i + 1,
          signature: compactSignature(trimmed),
          exported: Boolean(clsMatch[1]),
        });
        continue;
      }
      const constFn =
        /^(export\s+)?(const|let)\s+([A-Za-z_$][\w$]*)\s*(?::[^=]+)?=\s*(?:async\s*)?(?:\(|[A-Za-z_$][\w$]*\s*=>|function\b)/.exec(
          trimmed,
        );
      if (constFn) {
        out.push({
          kind: "const",
          name: constFn[3]!,
          startLine: i + 1,
          endLine: findBraceBlockEnd(lines, i),
          signature: compactSignature(trimmed),
          exported: Boolean(constFn[1]),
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

function extractPython(lines: readonly string[]): OutlineSymbolEntry[] {
  const out: OutlineSymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const raw = lines[i]!;
    const match = /^(\s*)(?:async\s+)?(def|class)\s+([A-Za-z_]\w*)/.exec(raw);
    if (!match) continue;
    const indent = match[1]!.length;
    let end = i + 1;
    for (let j = i + 1; j < lines.length; j += 1) {
      const next = lines[j]!;
      if (!next.trim() || next.trimStart().startsWith("#")) continue;
      if (next.length - next.trimStart().length <= indent) break;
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

function extractMarkdown(lines: readonly string[]): OutlineSymbolEntry[] {
  const out: OutlineSymbolEntry[] = [];
  let inFence = false;
  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i]!.trim();
    if (trimmed.startsWith("```")) {
      inFence = !inFence;
      continue;
    }
    if (inFence) continue;
    const match = /^(#{1,4})\s+(.+)$/.exec(trimmed);
    if (match) {
      out.push({
        kind: `h${match[1]!.length}`,
        name: match[2]!.trim(),
        startLine: i + 1,
        endLine: i + 1,
        signature: trimmed,
      });
    }
  }
  return out;
}

function extractJsonKeys(lines: readonly string[]): OutlineSymbolEntry[] {
  const out: OutlineSymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const match = /^  "([^"]+)"\s*:/.exec(lines[i]!);
    if (match) {
      out.push({
        kind: "key",
        name: match[1]!,
        startLine: i + 1,
        endLine: i + 1,
        signature: match[1]!,
      });
    }
  }
  return out;
}

function extractYamlKeys(lines: readonly string[]): OutlineSymbolEntry[] {
  const out: OutlineSymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const match = /^([A-Za-z0-9_.-]+)\s*:/.exec(lines[i]!);
    if (match) {
      out.push({
        kind: "key",
        name: match[1]!,
        startLine: i + 1,
        endLine: i + 1,
        signature: match[1]!,
      });
    }
  }
  return out;
}

function extractShell(lines: readonly string[]): OutlineSymbolEntry[] {
  const out: OutlineSymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i]!.trim();
    const match = /^(?:function\s+)?([A-Za-z_]\w*)\s*\(\)\s*\{?/.exec(trimmed);
    if (match) {
      out.push({
        kind: "function",
        name: match[1]!,
        startLine: i + 1,
        endLine: findBraceBlockEnd(lines, i),
        signature: compactSignature(trimmed),
      });
    }
  }
  return out;
}

function extractMakefile(lines: readonly string[]): OutlineSymbolEntry[] {
  const out: OutlineSymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const match = /^([A-Za-z0-9_.-]+)\s*:(?!=)/.exec(lines[i]!);
    if (match && !match[1]!.startsWith(".")) {
      out.push({
        kind: "target",
        name: match[1]!,
        startLine: i + 1,
        endLine: i + 1,
        signature: match[1]!,
      });
    }
  }
  return out;
}

function extractSql(lines: readonly string[]): OutlineSymbolEntry[] {
  const out: OutlineSymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i]!.trim();
    const match =
      /^CREATE\s+(?:OR\s+REPLACE\s+)?(TABLE|VIEW|INDEX|FUNCTION|PROCEDURE|TRIGGER)\s+(?:IF\s+NOT\s+EXISTS\s+)?([`"\w.]+)/i.exec(
        trimmed,
      );
    if (match) {
      out.push({
        kind: match[1]!.toLowerCase(),
        name: match[2]!,
        startLine: i + 1,
        endLine: i + 1,
        signature: compactSignature(trimmed),
      });
    }
  }
  return out;
}

function extractCss(lines: readonly string[]): OutlineSymbolEntry[] {
  const out: OutlineSymbolEntry[] = [];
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

function extractMarkup(lines: readonly string[]): OutlineSymbolEntry[] {
  const out: OutlineSymbolEntry[] = [];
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

function extractGenericFallback(lines: readonly string[]): OutlineSymbolEntry[] {
  const out: OutlineSymbolEntry[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i]!.trim();
    const match = /^(?:export\s+)?(?:function|class|def|fn|func)\s+([A-Za-z_]\w*)/.exec(trimmed);
    if (match) {
      out.push({
        kind: "symbol",
        name: match[1]!,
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
