import Foundation

public enum StructuralOutliner {
  public static func outlineFile(at fileURL: URL, workspaceRoot: URL? = nil) throws -> OutlineResult {
    let data = try Data(contentsOf: fileURL)
    let content = String(decoding: data, as: UTF8.self)
    let relPath: String
    if let workspaceRoot {
      let rootPath = workspaceRoot.standardizedFileURL.path
      let filePath = fileURL.standardizedFileURL.path
      if filePath.hasPrefix(rootPath + "/") {
        relPath = String(filePath.dropFirst(rootPath.count + 1))
      } else {
        relPath = fileURL.lastPathComponent
      }
    } else {
      relPath = fileURL.lastPathComponent
    }
    return outlineSource(content, relativePath: relPath, rawBytes: data.count)
  }

  public static func outlineSource(
    _ content: String,
    relativePath: String,
    rawBytes: Int? = nil
  ) -> OutlineResult {
    let ext = URL(fileURLWithPath: relativePath).pathExtension.lowercased()
    let lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let totalBytes = rawBytes ?? content.utf8.count
    let language = detectLanguage(ext: ext)

    let entries: [OutlineEntry]
    switch language {
    case "swift":
      entries = extractSwift(lines)
    case "typescript", "javascript":
      entries = extractTypeScript(lines)
    case "python":
      entries = extractPython(lines)
    case "go":
      entries = extractGo(lines)
    case "rust":
      entries = extractRust(lines)
    case "markdown":
      entries = extractMarkdown(lines)
    case "json":
      entries = extractJSON(lines)
    default:
      entries = extractGeneric(lines)
    }

    var rendered: [String] = [
      "# \(relativePath) (\(language), \(lines.count) lines, \(ByteFormatter.format(totalBytes)))",
    ]
    if entries.isEmpty {
      rendered.append("(no top-level structural symbols detected)")
    } else {
      for entry in entries.prefix(160) {
        rendered.append(String(format: "L%-5d [%-9@] %@", entry.line, entry.kind, entry.signature))
      }
      if entries.count > 160 {
        rendered.append("... (\(entries.count - 160) additional symbols omitted)")
      }
    }

    return OutlineResult(
      relativePath: relativePath,
      language: language,
      totalLines: lines.count,
      rawBytes: totalBytes,
      entries: entries,
      renderedText: rendered.joined(separator: "\n")
    )
  }

  private static func detectLanguage(ext: String) -> String {
    switch ext {
    case "swift": return "swift"
    case "ts", "tsx", "mts", "cts": return "typescript"
    case "js", "jsx", "mjs", "cjs": return "javascript"
    case "py": return "python"
    case "go": return "go"
    case "rs": return "rust"
    case "md", "markdown": return "markdown"
    case "json": return "json"
    case "java", "kt", "kts": return "jvm"
    default: return ext.isEmpty ? "text" : ext
    }
  }

  private static func matchEntries(
    lines: [String],
    patterns: [(kind: String, regex: String)]
  ) -> [OutlineEntry] {
    let compiled = patterns.compactMap { item -> (String, NSRegularExpression)? in
      guard let regex = try? NSRegularExpression(pattern: item.regex) else { return nil }
      return (item.kind, regex)
    }
    var entries: [OutlineEntry] = []
    for (idx, line) in lines.enumerated() {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty,
        !trimmed.hasPrefix("//"),
        !trimmed.hasPrefix("/*"),
        !trimmed.hasPrefix("*")
      else { continue }
      let nsLine = line as NSString
      let fullRange = NSRange(location: 0, length: nsLine.length)
      for (kind, regex) in compiled {
        if let match = regex.firstMatch(in: line, range: fullRange) {
          let name: String
          if match.numberOfRanges >= 2, match.range(at: 1).location != NSNotFound {
            name = nsLine.substring(with: match.range(at: 1))
          } else {
            name = String(trimmed.prefix(40))
          }
          let signature = String(trimmed.prefix(110))
          entries.append(OutlineEntry(kind: kind, name: name, line: idx + 1, signature: signature))
          break
        }
      }
    }
    return entries
  }

  private static func extractSwift(_ lines: [String]) -> [OutlineEntry] {
    matchEntries(
      lines: lines,
      patterns: [
        ("protocol", #"^\s*(?:public|internal|private|fileprivate|package)?\s*protocol\s+([A-Za-z_]\w*)"#),
        ("actor", #"^\s*(?:public|internal|private|fileprivate|package)?\s*(?:final\s+)?actor\s+([A-Za-z_]\w*)"#),
        ("struct", #"^\s*(?:public|internal|private|fileprivate|package)?\s*struct\s+([A-Za-z_]\w*)"#),
        ("class", #"^\s*(?:public|internal|private|fileprivate|package)?\s*(?:final\s+|open\s+)?class\s+([A-Za-z_]\w*)"#),
        ("enum", #"^\s*(?:public|internal|private|fileprivate|package)?\s*(?:indirect\s+)?enum\s+([A-Za-z_]\w*)"#),
        ("extension", #"^\s*(?:public|internal|private|fileprivate|package)?\s*extension\s+([A-Za-z_][\w.]*)"#),
        ("func", #"^\s*(?:(?:public|internal|private|fileprivate|package|static|class|mutating|override|nonisolated|@MainActor)\s+)*func\s+([A-Za-z_]\w*)"#),
      ]
    )
  }

  private static func extractTypeScript(_ lines: [String]) -> [OutlineEntry] {
    matchEntries(
      lines: lines,
      patterns: [
        ("interface", #"^\s*(?:export\s+)?interface\s+([A-Za-z_$][\w$]*)"#),
        ("type", #"^\s*(?:export\s+)?type\s+([A-Za-z_$][\w$]*)\s*(?:<[^>]*>)?\s*="#),
        ("class", #"^\s*(?:export\s+)?(?:default\s+)?(?:abstract\s+)?class\s+([A-Za-z_$][\w$]*)"#),
        ("enum", #"^\s*(?:export\s+)?(?:const\s+)?enum\s+([A-Za-z_$][\w$]*)"#),
        ("function", #"^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?function\s+([A-Za-z_$][\w$]*)"#),
        ("const", #"^\s*export\s+(?:const|let)\s+([A-Za-z_$][\w$]*)\s*(?::[^=]+)?="#),
      ]
    )
  }

  private static func extractPython(_ lines: [String]) -> [OutlineEntry] {
    matchEntries(
      lines: lines,
      patterns: [
        ("class", #"^\s*class\s+([A-Za-z_]\w*)"#),
        ("def", #"^\s*(?:async\s+)?def\s+([A-Za-z_]\w*)"#),
      ]
    )
  }

  private static func extractGo(_ lines: [String]) -> [OutlineEntry] {
    matchEntries(
      lines: lines,
      patterns: [
        ("type", #"^\s*type\s+([A-Za-z_]\w*)\s+(?:struct|interface)"#),
        ("func", #"^\s*func\s+(?:\([^)]*\)\s*)?([A-Za-z_]\w*)"#),
      ]
    )
  }

  private static func extractRust(_ lines: [String]) -> [OutlineEntry] {
    matchEntries(
      lines: lines,
      patterns: [
        ("struct", #"^\s*(?:pub(?:\([^)]*\))?\s+)?struct\s+([A-Za-z_]\w*)"#),
        ("enum", #"^\s*(?:pub(?:\([^)]*\))?\s+)?enum\s+([A-Za-z_]\w*)"#),
        ("trait", #"^\s*(?:pub(?:\([^)]*\))?\s+)?trait\s+([A-Za-z_]\w*)"#),
        ("impl", #"^\s*impl(?:<[^>]*>)?\s+([A-Za-z_:][\w:<> ]*)"#),
        ("fn", #"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?fn\s+([A-Za-z_]\w*)"#),
      ]
    )
  }

  private static func extractMarkdown(_ lines: [String]) -> [OutlineEntry] {
    matchEntries(
      lines: lines,
      patterns: [
        ("heading", #"^(#{1,4})\s+(.+)$"#),
      ]
    )
  }

  private static func extractJSON(_ lines: [String]) -> [OutlineEntry] {
    matchEntries(
      lines: lines,
      patterns: [
        ("key", #"^  "([^"]+)"\s*:"#),
      ]
    )
  }

  private static func extractGeneric(_ lines: [String]) -> [OutlineEntry] {
    matchEntries(
      lines: lines,
      patterns: [
        ("symbol", #"^\s*(?:public|private|protected|export)?\s*(?:class|struct|interface|func|function|def)\s+([A-Za-z_]\w*)"#),
      ]
    )
  }
}
