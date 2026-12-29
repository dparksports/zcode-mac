import Foundation

public struct MarkdownListItem: Sendable, Equatable {
  public let marker: String
  public let text: String
  public let indentLevel: Int

  public init(marker: String, text: String, indentLevel: Int = 0) {
    self.marker = marker
    self.text = text
    self.indentLevel = indentLevel
  }
}

public enum MarkdownBlock: Sendable, Equatable, Identifiable {
  case heading(id: Int, level: Int, text: String)
  case codeBlock(id: Int, language: String?, code: String, isClosed: Bool)
  case blockquote(id: Int, text: String)
  case list(id: Int, items: [MarkdownListItem])
  case table(id: Int, headers: [String], rows: [[String]])
  case image(id: Int, alt: String, urlString: String)
  case thematicBreak(id: Int)
  case paragraph(id: Int, text: String)

  public var id: Int {
    switch self {
    case .heading(let id, _, _),
      .codeBlock(let id, _, _, _),
      .blockquote(let id, _),
      .list(let id, _),
      .table(let id, _, _),
      .image(let id, _, _),
      .thematicBreak(let id),
      .paragraph(let id, _):
      return id
    }
  }
}

/// Thread-safe bounded LRU-like cache for parsed `[MarkdownBlock]` arrays so unchanged chat messages
/// never re-run block parsing on SwiftUI re-renders or scrolling.
public final class MarkdownBlockCache: @unchecked Sendable {
  public static let shared = MarkdownBlockCache()

  private let lock = NSLock()
  private var cache: [String: [MarkdownBlock]] = [:]
  private var insertionOrder: [String] = []
  private let capacity: Int

  public init(capacity: Int = 128) {
    self.capacity = max(8, capacity)
  }

  public func parseCached(_ markdown: String) -> [MarkdownBlock] {
    lock.lock()
    if let hit = cache[markdown] {
      lock.unlock()
      return hit
    }
    lock.unlock()

    let parsed = MarkdownBlockParser.parse(markdown)

    lock.lock()
    if cache[markdown] == nil {
      cache[markdown] = parsed
      insertionOrder.append(markdown)
      if insertionOrder.count > capacity {
        let evicted = insertionOrder.removeFirst()
        cache.removeValue(forKey: evicted)
      }
    }
    lock.unlock()
    return parsed
  }

  public func clear() {
    lock.lock()
    cache.removeAll()
    insertionOrder.removeAll()
    lock.unlock()
  }
}

/// Pure Swift, zero-dependency block-level Markdown parser (streaming-safe for unclosed code fences).
public enum MarkdownBlockParser {
  public static func parse(_ markdown: String) -> [MarkdownBlock] {
    let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

    var blocks: [MarkdownBlock] = []
    var nextID = 0
    func allocateID() -> Int {
      defer { nextID += 1 }
      return nextID
    }

    var idx = 0
    while idx < lines.count {
      let line = lines[idx]
      let trimmed = line.trimmingCharacters(in: .whitespaces)

      if trimmed.isEmpty {
        idx += 1
        continue
      }

      // 1. Fenced code block (``` or ~~~)
      if let fence = parseFenceStart(trimmed) {
        var codeLines: [String] = []
        idx += 1
        var closed = false
        while idx < lines.count {
          let candidate = lines[idx].trimmingCharacters(in: .whitespaces)
          if candidate.hasPrefix(fence.marker) && candidate.dropFirst(fence.marker.count).trimmingCharacters(in: .whitespaces).isEmpty {
            closed = true
            idx += 1
            break
          }
          codeLines.append(lines[idx])
          idx += 1
        }
        blocks.append(
          .codeBlock(
            id: allocateID(),
            language: fence.language,
            code: codeLines.joined(separator: "\n"),
            isClosed: closed
          )
        )
        continue
      }

      // 2. Thematic break (---, ***, ___)
      if isThematicBreak(trimmed) {
        blocks.append(.thematicBreak(id: allocateID()))
        idx += 1
        continue
      }

      // 3. ATX Heading (# ... ######)
      if let heading = parseHeading(trimmed) {
        blocks.append(.heading(id: allocateID(), level: heading.level, text: heading.text))
        idx += 1
        continue
      }

      // 4. Standalone Image (![alt](url))
      if let img = parseStandaloneImage(trimmed) {
        blocks.append(.image(id: allocateID(), alt: img.alt, urlString: img.url))
        idx += 1
        continue
      }

      // 5. GFM Pipe Table (header row + separator row)
      if idx + 1 < lines.count,
        trimmed.contains("|"),
        isTableSeparator(lines[idx + 1].trimmingCharacters(in: .whitespaces))
      {
        let headers = splitTableRow(trimmed)
        idx += 2
        var rows: [[String]] = []
        while idx < lines.count {
          let rowTrimmed = lines[idx].trimmingCharacters(in: .whitespaces)
          guard !rowTrimmed.isEmpty && rowTrimmed.contains("|") else { break }
          rows.append(splitTableRow(rowTrimmed))
          idx += 1
        }
        blocks.append(.table(id: allocateID(), headers: headers, rows: rows))
        continue
      }

      // 6. Blockquote (> ...)
      if trimmed.hasPrefix(">") {
        var quoteLines: [String] = []
        while idx < lines.count {
          let qTrimmed = lines[idx].trimmingCharacters(in: .whitespaces)
          guard qTrimmed.hasPrefix(">") else { break }
          var body = String(qTrimmed.dropFirst())
          if body.hasPrefix(" ") { body = String(body.dropFirst()) }
          quoteLines.append(body)
          idx += 1
        }
        blocks.append(.blockquote(id: allocateID(), text: quoteLines.joined(separator: "\n")))
        continue
      }

      // 7. Bullet / Ordered List
      if parseListItem(line) != nil {
        var items: [MarkdownListItem] = []
        while idx < lines.count, let item = parseListItem(lines[idx]) {
          items.append(item)
          idx += 1
        }
        blocks.append(.list(id: allocateID(), items: items))
        continue
      }

      // 8. Paragraph (accumulates until blank line or another block opener)
      var paraLines: [String] = []
      while idx < lines.count {
        let pLine = lines[idx]
        let pTrimmed = pLine.trimmingCharacters(in: .whitespaces)
        if pTrimmed.isEmpty { break }
        if !paraLines.isEmpty {
          if parseFenceStart(pTrimmed) != nil
            || isThematicBreak(pTrimmed)
            || parseHeading(pTrimmed) != nil
            || parseStandaloneImage(pTrimmed) != nil
            || pTrimmed.hasPrefix(">")
            || parseListItem(pLine) != nil
          {
            break
          }
          if idx + 1 < lines.count,
            pTrimmed.contains("|"),
            isTableSeparator(lines[idx + 1].trimmingCharacters(in: .whitespaces))
          {
            break
          }
        }
        paraLines.append(pLine)
        idx += 1
      }
      blocks.append(.paragraph(id: allocateID(), text: paraLines.joined(separator: "\n")))
    }

    return blocks
  }

  // MARK: - Line Matchers

  private static func parseFenceStart(_ trimmed: String) -> (marker: String, language: String?)? {
    if trimmed.hasPrefix("```") {
      let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
      return ("```", lang.isEmpty ? nil : lang)
    }
    if trimmed.hasPrefix("~~~") {
      let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
      return ("~~~", lang.isEmpty ? nil : lang)
    }
    return nil
  }

  private static func isThematicBreak(_ trimmed: String) -> Bool {
    let stripped = trimmed.replacingOccurrences(of: " ", with: "")
    guard stripped.count >= 3 else { return false }
    return stripped.allSatisfy { $0 == "-" }
      || stripped.allSatisfy { $0 == "*" }
      || stripped.allSatisfy { $0 == "_" }
  }

  private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
    var level = 0
    for ch in trimmed {
      if ch == "#" { level += 1 } else { break }
    }
    guard (1...6).contains(level) else { return nil }
    let rest = trimmed.dropFirst(level)
    guard rest.first == " " || rest.first == "\t" else { return nil }
    let title = String(rest).trimmingCharacters(in: .whitespaces)
    guard !title.isEmpty else { return nil }
    return (level, title)
  }

  private static func parseStandaloneImage(_ trimmed: String) -> (alt: String, url: String)? {
    guard trimmed.hasPrefix("!["), trimmed.hasSuffix(")"),
      let mid = trimmed.range(of: "](")
    else { return nil }
    let alt = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<mid.lowerBound])
    let url = String(trimmed[mid.upperBound..<trimmed.index(before: trimmed.endIndex)])
      .trimmingCharacters(in: .whitespaces)
    guard !url.isEmpty else { return nil }
    return (alt, url)
  }

  private static func isTableSeparator(_ trimmed: String) -> Bool {
    guard trimmed.contains("-") && trimmed.contains("|") else { return false }
    let cells = splitTableRow(trimmed)
    guard !cells.isEmpty else { return false }
    return cells.allSatisfy { cell in
      let clean = cell.trimmingCharacters(in: .whitespaces)
      guard !clean.isEmpty else { return false }
      return clean.allSatisfy { $0 == "-" || $0 == ":" }
    }
  }

  private static func splitTableRow(_ trimmed: String) -> [String] {
    var raw = trimmed
    if raw.hasPrefix("|") { raw = String(raw.dropFirst()) }
    if raw.hasSuffix("|") { raw = String(raw.dropLast()) }
    return raw.split(separator: "|", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespaces) }
  }

  private static func parseListItem(_ line: String) -> MarkdownListItem? {
    let leadingSpaces = line.prefix { $0 == " " }.count
    let indentLevel = leadingSpaces / 2
    let trimmed = line.dropFirst(leadingSpaces)

    if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
      return MarkdownListItem(
        marker: "•",
        text: String(trimmed.dropFirst(2)),
        indentLevel: indentLevel
      )
    }

    // Ordered list: digits followed by ". " or ") "
    let digits = trimmed.prefix { $0.isNumber }
    if !digits.isEmpty {
      let afterDigits = trimmed.dropFirst(digits.count)
      if afterDigits.hasPrefix(". ") || afterDigits.hasPrefix(") ") {
        return MarkdownListItem(
          marker: "\(digits).",
          text: String(afterDigits.dropFirst(2)),
          indentLevel: indentLevel
        )
      }
    }

    return nil
  }
}

/// Converts Markdown assistant responses into clean spoken prose for `AVSpeechSynthesizer`,
/// replacing fenced code blocks with a brief spoken cue and stripping formatting tokens.
public enum SpeechTextSanitizer {
  public static func plainTextForSpeech(from markdown: String) -> String {
    let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var out: [String] = []
    var inFence = false

    for line in lines {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("```") {
        if !inFence {
          inFence = true
          out.append("Code block omitted.")
        } else {
          inFence = false
        }
        continue
      }
      if inFence { continue }

      var clean = trimmed
      if clean.isEmpty {
        if out.last != "" { out.append("") }
        continue
      }

      // Strip ATX headings (#, ##, ...)
      while clean.hasPrefix("#") {
        clean.removeFirst()
      }
      clean = clean.trimmingCharacters(in: .whitespaces)

      // Strip blockquote prefix
      if clean.hasPrefix("> ") {
        clean = String(clean.dropFirst(2)).trimmingCharacters(in: .whitespaces)
      }

      // Strip unordered list bullets
      if clean.hasPrefix("- ") || clean.hasPrefix("* ") || clean.hasPrefix("+ ") {
        clean = String(clean.dropFirst(2))
      }

      // Convert [label](url) -> label
      clean = stripMarkdownLinks(clean)
      // Strip inline formatting markers
      clean = clean
        .replacingOccurrences(of: "**", with: "")
        .replacingOccurrences(of: "__", with: "")
        .replacingOccurrences(of: "`", with: "")
        .replacingOccurrences(of: "~~", with: "")

      if !clean.isEmpty {
        out.append(clean)
      }
    }

    return out
      .joined(separator: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func stripMarkdownLinks(_ input: String) -> String {
    guard let regex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]+\)"#) else {
      return input
    }
    let nsRange = NSRange(location: 0, length: input.utf16.count)
    return regex.stringByReplacingMatches(in: input, options: [], range: nsRange, withTemplate: "$1")
  }
}
