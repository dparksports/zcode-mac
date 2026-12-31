import CryptoKit
import Foundation

// MARK: - Per-Session Read-Before-Edit & Stale File Tracker

/// Tracks files read/written during an agent session so `Edit` enforces ZCode `v4.2.0`
/// read-before-edit and stale external-modification guards without corrupting disk state.
public final class NativeReadFileStateTracker: @unchecked Sendable {
  private struct Entry {
    let mtime: Date?
    let contentHash: String
  }

  private let lock = NSLock()
  private var entries: [String: Entry] = [:]

  public init() {}

  public func recordRead(url: URL, content: String) {
    let key = url.standardizedFileURL.path
    let mtime = (try? FileManager.default.attributesOfItem(atPath: key)[.modificationDate]) as? Date
    let hash = Self.sha256Hex(content)
    lock.lock()
    entries[key] = Entry(mtime: mtime, contentHash: hash)
    lock.unlock()
  }

  public func recordWrite(url: URL, content: String) {
    recordRead(url: url, content: content)
  }

  /// Seeds tracker with files already inspected or written in earlier turns of the conversation
  /// so follow-up user prompts can edit previously-read files without a redundant re-read.
  public func seedFromHistory(_ history: [ChatMessage], workspacePath: String) {
    guard !workspacePath.isEmpty else { return }
    let rootURL = URL(fileURLWithPath: workspacePath, isDirectory: true).standardizedFileURL
    for msg in history {
      for call in msg.toolCalls where call.toolName == "Read" || call.toolName == "Edit" || call.toolName == "Write" {
        let raw = call.summary
          .replacingOccurrences(of: " (outline+preview)", with: "")
          .replacingOccurrences(of: " (image OCR)", with: "")
          .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { continue }
        let candidateURL = raw.hasPrefix("/")
          ? URL(fileURLWithPath: raw).standardizedFileURL
          : rootURL.appendingPathComponent(raw).standardizedFileURL
        if let content = try? String(contentsOf: candidateURL, encoding: .utf8) {
          recordRead(url: candidateURL, content: content)
        }
      }
    }
  }

  public enum ValidationResult: Equatable, Sendable {
    case ok
    case notRead
    case stale
  }

  public func validateBeforeEdit(url: URL, currentContent: String) -> ValidationResult {
    let key = url.standardizedFileURL.path
    lock.lock()
    let existing = entries[key]
    lock.unlock()

    guard let existing else { return .notRead }

    let currentHash = Self.sha256Hex(currentContent)
    if currentHash == existing.contentHash {
      return .ok
    }
    return .stale
  }

  private static func sha256Hex(_ text: String) -> String {
    let digest = SHA256.hash(data: Data(text.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
  }
}

// MARK: - 4.2.0 Progressive Edit Matcher, Encoding Guard & Structured Diff

public enum NativeEditMatchStrategy: String, Sendable, Equatable {
  case exact
  case quoteNormalized
  case lineNumberPrefixStripped
  case lineTrimmed
  case indentationFlexible
}

public struct NativeEditMatchResult: Sendable, Equatable {
  public let strategy: NativeEditMatchStrategy
  public let updatedContent: String
  public let replacementCount: Int
  public let lineDelta: Int
  public let structuredDiff: String
}

public enum NativeEditMatcherError: Error, LocalizedError, Equatable {
  case notebookNotSupported
  case binaryOrUnsupportedEncoding(String)
  case noOpEdit
  case notFound(hint: String?)
  case ambiguous(count: Int)

  public var errorDescription: String? {
    switch self {
    case .notebookNotSupported:
      return "File is a Jupyter Notebook. Edit does not change .ipynb files; update the notebook JSON with a script instead."
    case .binaryOrUnsupportedEncoding(let path):
      return "File '\(path)' is binary or not valid UTF-8. Nothing was written."
    case .noOpEdit:
      return "No-op edit: old_string and new_string are identical."
    case .notFound(let hint):
      if let hint, !hint.isEmpty {
        return "old_string not found. \(hint)"
      }
      return "old_string not found. Re-read the file and copy the exact surrounding text."
    case .ambiguous(let count):
      return "old_string matched \(count) times. Provide more surrounding context or set replace_all: true."
    }
  }
}

public enum NativeEditMatcher {
  public static let freshnessSuffix = " (file state is current in your context — no need to Read it back)"

  /// Validates encoding and file type before editing (rejects `.ipynb`, NUL-byte binaries, and invalid UTF-8).
  public static func decodeEditableUTF8(at url: URL, rawPath: String) throws -> String {
    if url.pathExtension.lowercased() == "ipynb" {
      throw NativeEditMatcherError.notebookNotSupported
    }
    let data = try Data(contentsOf: url)
    if data.prefix(8_192).contains(0) {
      throw NativeEditMatcherError.binaryOrUnsupportedEncoding(rawPath)
    }
    guard let text = String(data: data, encoding: .utf8) else {
      throw NativeEditMatcherError.binaryOrUnsupportedEncoding(rawPath)
    }
    return text
  }

  /// Applies ZCode `v4.2.0` progressive matching:
  /// 1. Exact match (with CRLF normalization & preservation)
  /// 2. Curly/straight quote normalization (preserving original quote style)
  /// 3. Strip `Read` line-number prefixes (`  42 | ...` or `42\t...`)
  /// 4. Line-trimmed match (unique only unless `replaceAll`)
  /// 5. Indentation-flexible match (unique only)
  public static func applyEdit(
    content: String,
    oldString: String,
    newString: String,
    replaceAll: Bool,
    filePath: String
  ) throws -> NativeEditMatchResult {
    let usesCRLF = content.contains("\r\n")
    let normContent = normalizeLineEndings(content)
    let normOld = normalizeLineEndings(oldString)
    let normNew = normalizeLineEndings(newString)

    if normOld == normNew {
      throw NativeEditMatcherError.noOpEdit
    }

    // 1. Exact match
    if let res = try applySubstringStrategy(
      strategy: .exact,
      content: normContent,
      search: normOld,
      replacement: normNew,
      replaceAll: replaceAll
    ) {
      return finalize(res, originalNorm: normContent, usesCRLF: usesCRLF, filePath: filePath)
    }

    // 2. Curly/straight quote normalization (preserves file's quote style)
    let quoteNormContent = normalizeQuotes(normContent)
    let quoteNormOld = normalizeQuotes(normOld)
    if quoteNormOld != normOld || quoteNormContent != normContent {
      let ranges = findAllRanges(in: quoteNormContent, of: quoteNormOld)
      if ranges.count > 1 && !replaceAll {
        throw NativeEditMatcherError.ambiguous(count: ranges.count)
      }
      if !ranges.isEmpty {
        let updated = replaceNormalizedRanges(
          original: normContent,
          normalized: quoteNormContent,
          ranges: ranges,
          replacement: normNew,
          preserveCurlyQuotes: true
        )
        let res = (NativeEditMatchStrategy.quoteNormalized, updated, ranges.count)
        return finalize(res, originalNorm: normContent, usesCRLF: usesCRLF, filePath: filePath)
      }
    }

    // 3. Strip `Read` line-number prefixes (`  12 | code` or `12\tcode`)
    if let strippedOld = stripReadLineNumberPrefixes(normOld), strippedOld != normOld {
      let strippedNew = stripReadLineNumberPrefixes(normNew) ?? normNew
      if let res = try applySubstringStrategy(
        strategy: .lineNumberPrefixStripped,
        content: normContent,
        search: strippedOld,
        replacement: strippedNew,
        replaceAll: replaceAll
      ) {
        return finalize(res, originalNorm: normContent, usesCRLF: usesCRLF, filePath: filePath)
      }
    }

    // 4. Line-trimmed match
    if let res = try applyLineTrimmedStrategy(
      content: normContent,
      search: normOld,
      replacement: normNew,
      replaceAll: replaceAll
    ) {
      return finalize(res, originalNorm: normContent, usesCRLF: usesCRLF, filePath: filePath)
    }

    // 5. Indentation-flexible match (unique match only)
    if !replaceAll, let res = try applyIndentationFlexibleStrategy(
      content: normContent,
      search: normOld,
      replacement: normNew
    ) {
      return finalize(res, originalNorm: normContent, usesCRLF: usesCRLF, filePath: filePath)
    }

    let hint = nearestLineHint(in: normContent, search: normOld)
    throw NativeEditMatcherError.notFound(hint: hint)
  }

  public static func normalizeLineEndings(_ text: String) -> String {
    text.replacingOccurrences(of: "\r\n", with: "\n")
  }

  public static func stripReadLineNumberPrefixes(_ text: String) -> String? {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    guard !lines.isEmpty else { return nil }
    var stripped: [String] = []
    var matchedCount = 0
    for line in lines {
      if let range = line.range(of: #"^\s*\d+\s*\|\s?"#, options: .regularExpression) {
        stripped.append(String(line[range.upperBound...]))
        matchedCount += 1
      } else if let range = line.range(of: #"^\s*\d+\t"#, options: .regularExpression) {
        stripped.append(String(line[range.upperBound...]))
        matchedCount += 1
      } else {
        stripped.append(line)
      }
    }
    return matchedCount > 0 ? stripped.joined(separator: "\n") : nil
  }

  // MARK: - Strategies

  private static func applySubstringStrategy(
    strategy: NativeEditMatchStrategy,
    content: String,
    search: String,
    replacement: String,
    replaceAll: Bool
  ) throws -> (NativeEditMatchStrategy, String, Int)? {
    let ranges = findAllRanges(in: content, of: search)
    guard !ranges.isEmpty else { return nil }
    if ranges.count > 1 && !replaceAll {
      throw NativeEditMatcherError.ambiguous(count: ranges.count)
    }
    let updated: String
    if replaceAll {
      updated = content.replacingOccurrences(of: search, with: replacement)
    } else {
      updated = content.replacingCharacters(in: ranges[0], with: replacement)
    }
    return (strategy, updated, ranges.count)
  }

  private static func applyLineTrimmedStrategy(
    content: String,
    search: String,
    replacement: String,
    replaceAll: Bool
  ) throws -> (NativeEditMatchStrategy, String, Int)? {
    let contentLines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let searchLines = search.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    guard !searchLines.isEmpty, searchLines.count <= contentLines.count else { return nil }

    let trimmedSearch = searchLines.map { $0.trimmingCharacters(in: .whitespaces) }
    var matchedStarts: [Int] = []
    let maxStart = contentLines.count - searchLines.count
    for start in 0...maxStart {
      var allMatch = true
      for offset in 0..<searchLines.count {
        if contentLines[start + offset].trimmingCharacters(in: .whitespaces) != trimmedSearch[offset] {
          allMatch = false
          break
        }
      }
      if allMatch {
        matchedStarts.append(start)
      }
    }
    guard !matchedStarts.isEmpty else { return nil }
    if matchedStarts.count > 1 && !replaceAll {
      throw NativeEditMatcherError.ambiguous(count: matchedStarts.count)
    }

    let replacementLines = replacement.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var updatedLines = contentLines
    for start in matchedStarts.reversed() {
      updatedLines.replaceSubrange(start..<(start + searchLines.count), with: replacementLines)
    }
    return (.lineTrimmed, updatedLines.joined(separator: "\n"), matchedStarts.count)
  }

  private static func applyIndentationFlexibleStrategy(
    content: String,
    search: String,
    replacement: String
  ) throws -> (NativeEditMatchStrategy, String, Int)? {
    let contentLines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let searchLines = search.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    guard searchLines.count >= 2, searchLines.count <= contentLines.count else { return nil }

    let normSearch = removeCommonIndent(searchLines)
    var matchedStarts: [Int] = []
    let maxStart = contentLines.count - searchLines.count
    for start in 0...maxStart {
      let slice = Array(contentLines[start..<(start + searchLines.count)])
      if removeCommonIndent(slice) == normSearch {
        matchedStarts.append(start)
      }
    }
    guard !matchedStarts.isEmpty else { return nil }
    if matchedStarts.count > 1 {
      throw NativeEditMatcherError.ambiguous(count: matchedStarts.count)
    }

    let start = matchedStarts[0]
    let targetBaseIndent = commonIndentPrefix(Array(contentLines[start..<(start + searchLines.count)]))
    let replLines = removeCommonIndent(replacement.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
      .map { $0.isEmpty ? "" : targetBaseIndent + $0 }
    var updatedLines = contentLines
    updatedLines.replaceSubrange(start..<(start + searchLines.count), with: replLines)
    return (.indentationFlexible, updatedLines.joined(separator: "\n"), 1)
  }

  private static func finalize(
    _ res: (NativeEditMatchStrategy, String, Int),
    originalNorm: String,
    usesCRLF: Bool,
    filePath: String
  ) -> NativeEditMatchResult {
    let (strategy, updatedNorm, count) = res
    let oldLineCount = originalNorm.split(separator: "\n", omittingEmptySubsequences: false).count
    let newLineCount = updatedNorm.split(separator: "\n", omittingEmptySubsequences: false).count
    let diff = buildStructuredDiff(original: originalNorm, updated: updatedNorm, filePath: filePath)
    let finalOutput = usesCRLF ? updatedNorm.replacingOccurrences(of: "\n", with: "\r\n") : updatedNorm
    return NativeEditMatchResult(
      strategy: strategy,
      updatedContent: finalOutput,
      replacementCount: count,
      lineDelta: newLineCount - oldLineCount,
      structuredDiff: diff
    )
  }

  // MARK: - Helpers

  private static func findAllRanges(in content: String, of search: String) -> [Range<String.Index>] {
    guard !search.isEmpty else { return [] }
    var ranges: [Range<String.Index>] = []
    var cursor = content.startIndex
    while cursor < content.endIndex, let range = content.range(of: search, range: cursor..<content.endIndex) {
      ranges.append(range)
      cursor = range.upperBound
    }
    return ranges
  }

  private static func normalizeQuotes(_ text: String) -> String {
    text
      .replacingOccurrences(of: "\u{201C}", with: "\"")
      .replacingOccurrences(of: "\u{201D}", with: "\"")
      .replacingOccurrences(of: "\u{2018}", with: "'")
      .replacingOccurrences(of: "\u{2019}", with: "'")
  }

  private static func replaceNormalizedRanges(
    original: String,
    normalized: String,
    ranges: [Range<String.Index>],
    replacement: String,
    preserveCurlyQuotes: Bool
  ) -> String {
    let origChars = Array(original)
    let normChars = Array(normalized)
    guard origChars.count == normChars.count else {
      return normalized.replacingCharacters(in: ranges[0], with: replacement)
    }

    var result = original
    for range in ranges.reversed() {
      let lowerOffset = normalized.distance(from: normalized.startIndex, to: range.lowerBound)
      let upperOffset = normalized.distance(from: normalized.startIndex, to: range.upperBound)
      let origLower = result.index(result.startIndex, offsetBy: lowerOffset)
      let origUpper = result.index(result.startIndex, offsetBy: upperOffset)
      let matchedSlice = String(result[origLower..<origUpper])

      var styledReplacement = replacement
      if preserveCurlyQuotes {
        let usesCurlyDouble = matchedSlice.contains("\u{201C}") || matchedSlice.contains("\u{201D}")
        let usesCurlySingle = matchedSlice.contains("\u{2018}") || matchedSlice.contains("\u{2019}")
        if usesCurlyDouble {
          styledReplacement = applyCurlyDoubleQuotes(styledReplacement)
        }
        if usesCurlySingle {
          styledReplacement = styledReplacement.replacingOccurrences(of: "'", with: "\u{2019}")
        }
      }
      result.replaceSubrange(origLower..<origUpper, with: styledReplacement)
    }
    return result
  }

  private static func applyCurlyDoubleQuotes(_ text: String) -> String {
    var out = ""
    out.reserveCapacity(text.count)
    var open = true
    for ch in text {
      if ch == "\"" {
        out.append(open ? "\u{201C}" : "\u{201D}")
        open.toggle()
      } else {
        out.append(ch)
      }
    }
    return out
  }

  private static func commonIndentPrefix(_ lines: [String]) -> String {
    let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    guard !nonEmpty.isEmpty else { return "" }
    let minCount = nonEmpty.map { $0.prefix(while: { $0 == " " || $0 == "\t" }).count }.min() ?? 0
    return String(nonEmpty[0].prefix(minCount))
  }

  private static func removeCommonIndent(_ lines: [String]) -> [String] {
    let prefixLen = commonIndentPrefix(lines).count
    guard prefixLen > 0 else { return lines }
    return lines.map { line in
      line.count >= prefixLen ? String(line.dropFirst(prefixLen)) : line
    }
  }

  /// Generates a compact unified diff hunk (`±2` context lines) for post-edit readback.
  public static func buildStructuredDiff(original: String, updated: String, filePath: String) -> String {
    let oldLines = original.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let newLines = updated.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

    var firstDiff = 0
    let minCount = min(oldLines.count, newLines.count)
    while firstDiff < minCount && oldLines[firstDiff] == newLines[firstDiff] {
      firstDiff += 1
    }
    if firstDiff == oldLines.count && firstDiff == newLines.count {
      return ""
    }

    var oldEnd = oldLines.count - 1
    var newEnd = newLines.count - 1
    while oldEnd >= firstDiff && newEnd >= firstDiff && oldLines[oldEnd] == newLines[newEnd] {
      oldEnd -= 1
      newEnd -= 1
    }

    let ctxStart = max(0, firstDiff - 2)
    let oldCtxEnd = min(oldLines.count - 1, oldEnd + 2)
    let newCtxEnd = min(newLines.count - 1, newEnd + 2)

    var lines: [String] = []
    lines.append("@@ -\(ctxStart + 1),\(max(0, oldCtxEnd - ctxStart + 1)) +\(ctxStart + 1),\(max(0, newCtxEnd - ctxStart + 1)) @@ \(filePath)")

    for i in ctxStart..<firstDiff {
      lines.append("  \(i + 1) | \(oldLines[i])")
    }
    if firstDiff <= oldEnd {
      for i in firstDiff...oldEnd {
        lines.append("- \(i + 1) | \(oldLines[i])")
      }
    }
    if firstDiff <= newEnd {
      for i in firstDiff...newEnd {
        lines.append("+ \(i + 1) | \(newLines[i])")
      }
    }
    if newEnd + 1 <= newCtxEnd {
      for i in (newEnd + 1)...newCtxEnd {
        lines.append("  \(i + 1) | \(newLines[i])")
      }
    }
    let joined = lines.joined(separator: "\n")
    if joined.utf8.count > 2_400 {
      return String(joined.prefix(2_400)) + "\n… [diff truncated]"
    }
    return joined
  }

  /// Finds the closest matching line when `old_string` fails to match, aiding immediate recovery.
  public static func nearestLineHint(in content: String, search: String) -> String? {
    let firstSearchLine = search
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .first { !$0.isEmpty } ?? ""
    guard firstSearchLine.count >= 4 else { return nil }

    let searchWords = Set(
      firstSearchLine.lowercased()
        .components(separatedBy: CharacterSet.alphanumerics.inverted)
        .filter { $0.count >= 3 }
    )
    guard !searchWords.isEmpty else { return nil }

    let lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var bestIdx: Int?
    var bestScore = 0.0
    for (idx, line) in lines.enumerated() {
      let words = Set(
        line.lowercased()
          .components(separatedBy: CharacterSet.alphanumerics.inverted)
          .filter { $0.count >= 3 }
      )
      guard !words.isEmpty else { continue }
      let overlap = Double(searchWords.intersection(words).count)
      let score = overlap / Double(max(searchWords.count, words.count))
      if score > bestScore {
        bestScore = score
        bestIdx = idx
      }
    }
    guard let idx = bestIdx, bestScore >= 0.35 else { return nil }
    let preview = String(lines[idx].trimmingCharacters(in: .whitespaces).prefix(120))
    return "Closest match at line \(idx + 1): \"\(preview)\""
  }
}
