import Foundation

public struct CompactedCommandOutput: Sendable, Equatable {
  public let compactedText: String
  public let normalizedText: String
  public let rawBytes: Int
  public let compactedBytes: Int
  public let foldedPassLines: Int
  public let hydratedErrorSites: Int

  public var bytesSaved: Int { max(0, rawBytes - compactedBytes) }

  public init(
    compactedText: String,
    normalizedText: String,
    rawBytes: Int,
    compactedBytes: Int,
    foldedPassLines: Int,
    hydratedErrorSites: Int
  ) {
    self.compactedText = compactedText
    self.normalizedText = normalizedText
    self.rawBytes = rawBytes
    self.compactedBytes = compactedBytes
    self.foldedPassLines = foldedPassLines
    self.hydratedErrorSites = hydratedErrorSites
  }
}

public enum OutputCompactor {
  public static let maxInlineBytes = 8_192
  public static let saverInlineBytes = 4_096
  private static let maxHydratedSites = 3

  /// Strips ANSI CSI/OSC escape codes and resolves `\r` progress-bar spinner overwrites.
  public static func normalizeTerminalText(_ raw: String) -> String {
    let stripped = stripANSI(raw)
    let normalizedNewlines = stripped.replacingOccurrences(of: "\r\n", with: "\n")
    var resolvedLines: [String] = []
    for rawLine in normalizedNewlines.split(separator: "\n", omittingEmptySubsequences: false) {
      if rawLine.contains("\r") {
        // Keep only the final non-empty segment overwritten by a carriage-return spinner.
        let parts = rawLine.split(separator: "\r", omittingEmptySubsequences: false)
        let lastNonEmpty = parts.reversed().first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        resolvedLines.append(String(lastNonEmpty ?? ""))
      } else {
        resolvedLines.append(String(rawLine))
      }
    }
    return resolvedLines.joined(separator: "\n")
  }

  /// Compacts stdout/stderr for Token Saver mode:
  /// - Strips ANSI escapes & spinner frames
  /// - Folds verbose passing build/test lines
  /// - Hydrates up to 3 in-workspace `file:line` compiler/test failure sites (±2 lines)
  public static func compact(
    stdout: String,
    stderr: String,
    exitCode: Int32,
    workspacePath: String? = nil,
    maxBytes: Int = maxInlineBytes
  ) -> CompactedCommandOutput {
    let combinedRaw = [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    let rawBytes = combinedRaw.utf8.count
    let normalized = normalizeTerminalText(combinedRaw)
    // Exempt failing command output and HTTP 403/429/challenge interstitials (e.g. curl exiting 0)
    // from aggressive folding/clamping so diagnostics survive verbatim.
    let errorPreservationCap = 16_384
    if (exitCode != 0 || looksLikeHTTPInterstitial(normalized)) && rawBytes <= errorPreservationCap {
      var body = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
      var hydratedSites = 0
      if let workspacePath, !workspacePath.isEmpty {
        let snippets = hydrateErrorSites(in: normalized, workspacePath: workspacePath)
        if !snippets.isEmpty {
          hydratedSites = snippets.count
          let block = snippets.joined(separator: "\n\n")
          body = body.isEmpty ? block : "\(body)\n\n--- Error Context (±2 lines) ---\n\(block)"
        }
      }
      let finalText = clampToUTF8ByteBudget(body, maxBytes: max(maxBytes, errorPreservationCap))
      return CompactedCommandOutput(
        compactedText: finalText,
        normalizedText: normalized,
        rawBytes: rawBytes,
        compactedBytes: finalText.utf8.count,
        foldedPassLines: 0,
        hydratedErrorSites: hydratedSites
      )
    }

    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

    var kept: [String] = []
    var foldedPassCount = 0

    for line in lines {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty {
        if kept.last?.isEmpty == false {
          kept.append("")
        }
        continue
      }

      if isAlwaysNoiseLine(trimmed) {
        foldedPassCount += 1
        continue
      }

      if exitCode == 0 {
        if isPassingDetailLine(trimmed) {
          foldedPassCount += 1
          continue
        }
      } else {
        if isPassingDetailLine(trimmed) && !looksLikeFailureLine(trimmed) {
          foldedPassCount += 1
          continue
        }
      }
      kept.append(line)
    }

    let foldedResult = foldRepetitiveLines(kept)
    kept = foldedResult.lines
    foldedPassCount += foldedResult.foldedCount

    var body = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    if foldedPassCount > 0 {
      let note = "[\(foldedPassCount) passing/progress/repetitive lines folded]"
      body = body.isEmpty ? note : "\(note)\n\(body)"
    }

    var hydratedSites = 0
    if exitCode != 0, let workspacePath, !workspacePath.isEmpty {
      let snippets = hydrateErrorSites(in: normalized, workspacePath: workspacePath)
      if !snippets.isEmpty {
        hydratedSites = snippets.count
        let block = snippets.joined(separator: "\n\n")
        body = body.isEmpty ? block : "\(body)\n\n--- Error Context (±2 lines) ---\n\(block)"
      }
    }

    let effectiveMaxBytes = exitCode != 0 ? max(maxBytes, errorPreservationCap) : maxBytes
    let finalText = clampToUTF8ByteBudget(body, maxBytes: effectiveMaxBytes)
    return CompactedCommandOutput(
      compactedText: finalText,
      normalizedText: normalized,
      rawBytes: rawBytes,
      compactedBytes: finalText.utf8.count,
      foldedPassLines: foldedPassCount,
      hydratedErrorSites: hydratedSites
    )
  }

  /// Groups `Grep` `file:line: content` hits under shared file headers in Token Saver mode
  /// to eliminate repeated path prefixes and trim verbose line tails.
  /// Emits explicit truncation/paging metadata whenever results hit `limit` or more matches exist.
  public static func compactGrepOutput(
    hits: [String],
    limit: Int,
    pattern: String,
    mode: TokenOptimizationMode,
    offset: Int = 0,
    totalMatches: Int? = nil
  ) -> (raw: String, compacted: String) {
    guard !hits.isEmpty else {
      let msg = offset > 0
        ? "No matches for '\(pattern)' at offset \(offset)." + (totalMatches.map { " (total=\($0))" } ?? "")
        : "No matches for '\(pattern)'."
      return (msg, msg)
    }

    let capHit = totalMatches.map { offset + hits.count < $0 } ?? (hits.count >= limit)
    let truncationFooter: String? = {
      guard capHit else { return nil }
      let totalLabel = totalMatches.map(String.init) ?? "\(offset + hits.count)+"
      return "… (truncated: returned=\(hits.count), total=\(totalLabel), offset=\(offset), capHit=true, nextOffset=\(offset + hits.count))"
    }()

    let raw = hits.joined(separator: "\n") + (truncationFooter.map { "\n\($0)" } ?? "")
    guard mode == .saver else { return (raw, raw) }

    var out: [String] = []
    var currentFile: String?
    for hit in hits {
      if let firstColon = hit.firstIndex(of: ":") {
        let file = String(hit[..<firstColon])
        let rest = String(hit[hit.index(after: firstColon)...])
        if file != currentFile {
          currentFile = file
          out.append("# \(file)")
        }
        let trimmedRest = rest.count > 140 ? String(rest.prefix(140)) + "…" : rest
        out.append("  \(trimmedRest)")
      } else {
        out.append(hit.count > 140 ? String(hit.prefix(140)) + "…" : hit)
      }
    }
    if let truncationFooter {
      out.append(truncationFooter)
    }
    let compacted = out.joined(separator: "\n")
    return (raw, compacted.utf8.count < raw.utf8.count ? compacted : raw)
  }

  /// Groups `Glob` paths by parent directory in Token Saver mode to avoid repeating long directory prefixes.
  /// Emits explicit truncation/paging metadata whenever results hit `limit` or more files exist.
  public static func compactGlobOutput(
    matches: [String],
    limit: Int,
    pattern: String,
    mode: TokenOptimizationMode,
    offset: Int = 0,
    totalMatches: Int? = nil
  ) -> (raw: String, compacted: String) {
    guard !matches.isEmpty else {
      let msg = offset > 0
        ? "No files matched '\(pattern)' at offset \(offset)." + (totalMatches.map { " (total=\($0))" } ?? "")
        : "No files matched '\(pattern)'."
      return (msg, msg)
    }

    let capHit = totalMatches.map { offset + matches.count < $0 } ?? (matches.count >= limit)
    let truncationFooter: String? = {
      guard capHit else { return nil }
      let totalLabel = totalMatches.map(String.init) ?? "\(offset + matches.count)+"
      return "… (truncated: returned=\(matches.count), total=\(totalLabel), offset=\(offset), capHit=true, nextOffset=\(offset + matches.count))"
    }()

    let raw = matches.joined(separator: "\n") + (truncationFooter.map { "\n\($0)" } ?? "")
    guard mode == .saver, matches.count >= 4 else { return (raw, raw) }

    var grouped: [(dir: String, files: [String])] = []
    var dirIndex: [String: Int] = [:]
    for path in matches {
      let url = URL(fileURLWithPath: path)
      let dir = url.deletingLastPathComponent().path
      let normalizedDir = (dir == "/" || dir == "." || dir.isEmpty) ? "." : (dir.hasPrefix("/") ? String(dir.dropFirst()) : dir)
      let file = url.lastPathComponent
      if let idx = dirIndex[normalizedDir] {
        grouped[idx].files.append(file)
      } else {
        dirIndex[normalizedDir] = grouped.count
        grouped.append((dir: normalizedDir, files: [file]))
      }
    }
    var out: [String] = grouped.map { entry in
      "\(entry.dir)/: \(entry.files.joined(separator: ", "))"
    }
    if let truncationFooter {
      out.append(truncationFooter)
    }
    let compacted = out.joined(separator: "\n")
    return (raw, compacted.utf8.count < raw.utf8.count ? compacted : raw)
  }

  /// Folds runs of ≥6 consecutive structurally similar non-error lines (keeping first 2 and last 2).
  private static func foldRepetitiveLines(_ lines: [String]) -> (lines: [String], foldedCount: Int) {
    guard lines.count >= 8 else { return (lines, 0) }
    var result: [String] = []
    var folded = 0
    var i = 0
    while i < lines.count {
      let shape = lineShape(lines[i])
      var j = i + 1
      while j < lines.count && !shape.isEmpty && lineShape(lines[j]) == shape {
        j += 1
      }
      let runLen = j - i
      if runLen >= 6 {
        result.append(lines[i])
        result.append(lines[i + 1])
        let omitted = runLen - 4
        folded += omitted
        result.append("  … [\(omitted) similar lines folded]")
        result.append(lines[j - 2])
        result.append(lines[j - 1])
      } else {
        result.append(contentsOf: lines[i..<j])
      }
      i = j
    }
    return (result, folded)
  }

  private static func lineShape(_ line: String) -> String {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty, !looksLikeFailureLine(trimmed) else { return "" }
    // Group lines sharing the same leading token/prefix structure (e.g. `-rw-r--r--`, `[INFO]`, `compiling`, etc.)
    let firstToken = trimmed.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
    if firstToken.count >= 2 && firstToken.count <= 16 {
      return firstToken
    }
    return ""
  }

  private static func stripANSI(_ input: String) -> String {
    var result = String()
    result.reserveCapacity(input.count)
    let scalars = Array(input.unicodeScalars)
    var i = 0
    while i < scalars.count {
      if scalars[i].value == 0x1B {
        if i + 1 < scalars.count {
          let next = scalars[i + 1]
          if next == "[" {
            // CSI sequence: ESC [ ... final byte 0x40...0x7E
            i += 2
            while i < scalars.count {
              let v = scalars[i].value
              i += 1
              if v >= 0x40 && v <= 0x7E { break }
            }
            continue
          } else if next == "]" {
            // OSC sequence: ESC ] ... BEL or ESC \
            i += 2
            while i < scalars.count {
              if scalars[i].value == 0x07 {
                i += 1
                break
              }
              if scalars[i].value == 0x1B && i + 1 < scalars.count && scalars[i + 1] == "\\" {
                i += 2
                break
              }
              i += 1
            }
            continue
          }
        }
        i += 1
        continue
      }
      result.unicodeScalars.append(scalars[i])
      i += 1
    }
    return result
  }

  private static func isAlwaysNoiseLine(_ trimmed: String) -> Bool {
    if trimmed.hasPrefix("[ERROR] To see the full stack trace")
      || trimmed.hasPrefix("[ERROR] Re-run Maven using")
      || trimmed.hasPrefix("[ERROR] For more information about the errors")
      || trimmed.hasPrefix("Downloading ")
      || trimmed.hasPrefix("Unpacking ")
      || trimmed.hasPrefix("Resolving deltas:")
      || trimmed.hasPrefix("Compressing objects:")
    {
      return true
    }
    return false
  }

  private static func isPassingDetailLine(_ trimmed: String) -> Bool {
    if trimmed.hasPrefix("✓ ")
      || trimmed.hasPrefix("✔ ")
      || trimmed.hasPrefix("PASS ")
      || trimmed.hasPrefix("ok  \t")
      || trimmed.hasPrefix("test ") && trimmed.hasSuffix("... ok")
      || trimmed.hasPrefix("Compiling ")
      || trimmed.hasPrefix("Fetching ")
      || trimmed.hasPrefix("Test Case '") && trimmed.contains("passed (")
    {
      return true
    }
    return false
  }

  public static func looksLikeHTTPInterstitial(_ text: String) -> Bool {
    let lower = text.prefix(8_192).lowercased()
    return lower.contains("cf-ray:")
      || lower.contains("just a moment...")
      || lower.contains("attention required!")
      || lower.contains("cf-browser-verification")
      || lower.contains("verify you are human")
      || lower.contains("http/2 403")
      || lower.contains("http/1.1 403")
      || lower.contains("http/2 429")
      || lower.contains("http/1.1 429")
  }

  private static func looksLikeFailureLine(_ trimmed: String) -> Bool {
    let lower = trimmed.lowercased()
    return lower.contains("error")
      || lower.contains("fail")
      || lower.contains("panic")
      || lower.contains("exception")
      || lower.contains("assert")
      || lower.contains("403")
      || lower.contains("429")
      || lower.contains("forbidden")
      || lower.contains("rate limit")
      || lower.contains("cloudflare")
      || lower.contains("cf-ray")
  }

  /// Extracts up to 3 in-workspace `path:line` error sites and reads `±2` surrounding lines.
  private static func hydrateErrorSites(in text: String, workspacePath: String) -> [String] {
    let rootURL = URL(fileURLWithPath: workspacePath).standardizedFileURL
    let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
    let pattern = #"(?:^|[\s(])([A-Za-z0-9_./\-]+\.(?:swift|ts|tsx|js|jsx|mjs|py|go|rs|java|kt|c|cc|cpp|h|hpp)):(\d+)(?::\d+)?"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

    let nsText = text as NSString
    let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
    var seen = Set<String>()
    var blocks: [String] = []

    for match in matches {
      guard blocks.count < maxHydratedSites else { break }
      guard match.numberOfRanges >= 3 else { continue }
      let rawPath = nsText.substring(with: match.range(at: 1))
      guard let lineNum = Int(nsText.substring(with: match.range(at: 2))), lineNum > 0 else {
        continue
      }

      let candidateURL: URL
      if rawPath.hasPrefix("/") {
        candidateURL = URL(fileURLWithPath: rawPath).standardizedFileURL
      } else {
        candidateURL = rootURL.appendingPathComponent(rawPath).standardizedFileURL
      }

      // Security boundary: hydrate strictly inside workspacePath.
      guard candidateURL.path.hasPrefix(rootPrefix) else { continue }
      let relPath = String(candidateURL.path.dropFirst(rootPrefix.count))
      let dedupKey = "\(relPath):\(lineNum)"
      guard !seen.contains(dedupKey) else { continue }
      guard let fileData = try? Data(contentsOf: candidateURL),
        fileData.count <= 512_000,
        let content = String(data: fileData, encoding: .utf8)
      else { continue }

      let fileLines = content.split(separator: "\n", omittingEmptySubsequences: false)
      guard lineNum <= fileLines.count else { continue }
      seen.insert(dedupKey)

      let startIdx = max(1, lineNum - 2)
      let endIdx = min(fileLines.count, lineNum + 2)
      var rendered = ["\(relPath):\(lineNum)"]
      for idx in startIdx...endIdx {
        let marker = idx == lineNum ? ">" : " "
        rendered.append(String(format: "%@ %4d | %@", marker, idx, String(fileLines[idx - 1])))
      }
      blocks.append(rendered.joined(separator: "\n"))
    }
    return blocks
  }

  private static func clampToUTF8ByteBudget(_ text: String, maxBytes: Int) -> String {
    let utf8 = Array(text.utf8)
    guard utf8.count > maxBytes, maxBytes > 256 else { return text }
    let headBytes = maxBytes / 2 - 40
    let tailBytes = maxBytes - headBytes - 80
    let head = String(decoding: utf8.prefix(headBytes), as: UTF8.self)
    let tail = String(decoding: utf8.suffix(tailBytes), as: UTF8.self)
    let omitted = utf8.count - headBytes - tailBytes
    return "\(head)\n\n[... \(omitted) bytes compacted ...]\n\n\(tail)"
  }
}
