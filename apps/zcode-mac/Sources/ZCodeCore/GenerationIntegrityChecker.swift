import Foundation

/// Non-mutating post-generation integrity checker that detects common LLM long-output
/// degradation patterns (consecutive duplicated words, collapsed repeating table rows,
/// and degenerate inline phrase loops) and returns advisory warnings without altering text.
public enum GenerationIntegrityChecker {
  public enum FindingKind: String, Sendable, Equatable {
    case repeatedWord
    case repeatedTableRow
    case repeatedLineLoop
    case repeatedInlineFragment
  }

  public struct IntegrityFinding: Sendable, Equatable {
    public let kind: FindingKind
    public let lineNumber: Int
    public let detail: String

    public init(kind: FindingKind, lineNumber: Int, detail: String) {
      self.kind = kind
      self.lineNumber = lineNumber
      self.detail = detail
    }
  }

  private static let duplicateWordRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern: #"\b([A-Za-z]{2,})\s+\1\b"#,
    options: [.caseInsensitive]
  )

  private static let inlineRepeatRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern: #"(\S.{11,}?)\s*\1\s*\1"#,
    options: []
  )

  /// Scans generated prose or document content and returns up to `maxFindings` anomalies.
  /// Fenced code blocks (` ``` `) are skipped to avoid false positives on code/data fixtures.
  public static func inspect(_ text: String, maxFindings: Int = 5) -> [IntegrityFinding] {
    guard !text.isEmpty else { return [] }
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var findings: [IntegrityFinding] = []
    var inFence = false

    var prevNormalizedLine = ""
    var prevRepeatCount = 1
    var prevRepeatStartLine = 1

    func record(_ finding: IntegrityFinding) {
      if findings.count < maxFindings {
        findings.append(finding)
      }
    }

    for (idx, line) in lines.enumerated() {
      let lineNumber = idx + 1
      let trimmed = line.trimmingCharacters(in: .whitespaces)

      if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
        inFence.toggle()
        prevNormalizedLine = ""
        prevRepeatCount = 1
        continue
      }
      if inFence { continue }

      // 1. Consecutive repeating markdown table rows or long identical lines (3+ in a row)
      let isTableSeparator = trimmed.hasPrefix("|") && trimmed.allSatisfy { "|:- ".contains($0) }
      if trimmed.count >= 16 && !isTableSeparator {
        if trimmed == prevNormalizedLine {
          prevRepeatCount += 1
          if prevRepeatCount == 3 {
            let isTableRow = trimmed.hasPrefix("|") && trimmed.hasSuffix("|")
            let snippet = trimmed.count > 72 ? String(trimmed.prefix(72)) + "…" : trimmed
            record(
              IntegrityFinding(
                kind: isTableRow ? .repeatedTableRow : .repeatedLineLoop,
                lineNumber: prevRepeatStartLine,
                detail: isTableRow
                  ? "Markdown table row repeated 3+ times starting at line \(prevRepeatStartLine): \"\(snippet)\""
                  : "Identical line repeated 3+ times starting at line \(prevRepeatStartLine): \"\(snippet)\""
              )
            )
          }
        } else {
          prevNormalizedLine = trimmed
          prevRepeatCount = 1
          prevRepeatStartLine = lineNumber
        }
      } else {
        prevNormalizedLine = ""
        prevRepeatCount = 1
      }

      if findings.count >= maxFindings { break }

      // 2. Degenerate inline phrase loop (12+ char fragment repeated 3x consecutively on one line)
      if let inlineRegex = inlineRepeatRegex, trimmed.count >= 36 {
        let nsRange = NSRange(location: 0, length: (trimmed as NSString).length)
        if let match = inlineRegex.firstMatch(in: trimmed, options: [], range: nsRange),
          match.numberOfRanges > 1
        {
          let phrase = (trimmed as NSString).substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
          if phrase.count >= 12 {
            let snippet = phrase.count > 48 ? String(phrase.prefix(48)) + "…" : phrase
            record(
              IntegrityFinding(
                kind: .repeatedInlineFragment,
                lineNumber: lineNumber,
                detail: "Inline fragment repeated 3+ times on line \(lineNumber): \"\(snippet)\""
              )
            )
          }
        }
      }

      if findings.count >= maxFindings { break }

      // 3. Consecutive duplicated word in prose ("the the", "and and", etc.)
      if let dupRegex = duplicateWordRegex, !trimmed.isEmpty {
        let nsRange = NSRange(location: 0, length: (trimmed as NSString).length)
        if let match = dupRegex.firstMatch(in: trimmed, options: [], range: nsRange) {
          let matched = (trimmed as NSString).substring(with: match.range)
          let lowered = matched.lowercased()
          // Skip rare valid English constructions ("had had", "that that", "is is")
          let allowed = Set(["had had", "that that"])
          if !allowed.contains(lowered) {
            record(
              IntegrityFinding(
                kind: .repeatedWord,
                lineNumber: lineNumber,
                detail: "Repeated word \"\(matched)\" on line \(lineNumber)"
              )
            )
          }
        }
      }

      if findings.count >= maxFindings { break }
    }

    return findings
  }

  /// Formats a concise advisory warning for tool results or streamed replies.
  public static func advisoryBanner(for findings: [IntegrityFinding]) -> String? {
    guard !findings.isEmpty else { return nil }
    let bullets = findings.map { "- \($0.detail)" }.joined(separator: "\n")
    return """
      ⚠️ Post-generation integrity check flagged \(findings.count) potential corruption indicator\(findings.count == 1 ? "" : "s") (content was NOT auto-modified):
      \(bullets)
      Please re-read and verify those lines directly before reporting the output as clean.
      """
  }
}
