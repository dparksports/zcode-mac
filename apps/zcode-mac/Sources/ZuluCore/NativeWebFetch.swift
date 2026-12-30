import Foundation

/// Pure Swift `WebFetch` tool modeled on ZCode `v4.2.0`'s `webfetch*.ts` pipeline:
/// - Validates HTTP(S) URLs and rejects embedded credentials
/// - Reports explicit HTTP status, Content-Type, byte count, and final URL
/// - Strips `<script>`, `<style>`, `<noscript>`, and comments to readable Markdown before capping
/// - Detects HTTP 403/429/503 and Cloudflare/bot-challenge interstitials explicitly
/// - Spills oversized bodies to `<workspace>/.zcode/compact/<id>-WebFetch.txt` for `Read(offset, limit)`
public enum NativeWebFetch {
  public static let saverInlineBytes = 12_000
  public static let standardInlineBytes = 24_000
  public static let maxDownloadBytes = 4_000_000

  public static func fetch(
    urlString: String,
    workspacePath: String,
    tokenMode: TokenOptimizationMode,
    timeoutSeconds: TimeInterval = 25,
    started: Date = Date()
  ) async -> NativeToolExecutionResult {
    let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      url.host != nil
    else {
      return errorResult(summary: trimmed, message: "Invalid URL. Only http:// and https:// URLs are supported.", started: started)
    }

    if url.user != nil || url.password != nil {
      return errorResult(summary: trimmed, message: "URLs containing embedded credentials are blocked for security.", started: started)
    }

    var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
    request.httpMethod = "GET"
    request.setValue("text/html,application/xhtml+xml,text/plain,application/json;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
    request.setValue("ZCodeNative/1.0 (macOS)", forHTTPHeaderField: "User-Agent")

    do {
      let (data, response) = try await URLSession.shared.data(for: request)
      guard let http = response as? HTTPURLResponse else {
        return errorResult(summary: trimmed, message: "Unexpected non-HTTP response.", started: started)
      }

      if data.count > maxDownloadBytes {
        return errorResult(
          summary: trimmed,
          message: "Response too large (\(ByteFormatter.format(data.count)); limit \(ByteFormatter.format(maxDownloadBytes))).",
          started: started
        )
      }

      var normalizedHeaders: [String: String] = [:]
      for (key, value) in http.allHeaderFields {
        normalizedHeaders[String(describing: key).lowercased()] = String(describing: value)
      }
      let contentType = normalizedHeaders["content-type"] ?? "unknown"
      let finalURL = http.url?.absoluteString ?? trimmed
      let rawText = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
      let extracted: String
      if isHTMLContentType(contentType) {
        extracted = htmlToMarkdown(rawText)
      } else {
        extracted = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
      }

      let interstitial = detectInterstitial(
        statusCode: http.statusCode,
        headers: normalizedHeaders,
        body: rawText
      )

      var headerLines: [String] = [
        "HTTP \(http.statusCode) | Content-Type: \(contentType) | Bytes: \(data.count) | URL: \(finalURL)",
      ]
      if let interstitial {
        headerLines.append("Status: Blocked / Challenge (\(interstitial)). Open this URL directly in a browser if needed.")
      }
      if extracted.isEmpty {
        headerLines.append("Body: (empty after HTML stripping)")
      }
      let header = headerLines.joined(separator: "\n")

      let inlineCap = tokenMode == .saver ? saverInlineBytes : standardInlineBytes
      let fullCombined = extracted.isEmpty ? header : "\(header)\n\n\(extracted)"
      let compactedOutput: String
      if fullCombined.utf8.count > inlineCap {
        let spillRel = persistSpill(
          content: fullCombined,
          workspacePath: workspacePath
        )
        let bodyBudget = max(512, inlineCap - header.utf8.count - 220)
        let preview = clampUTF8(extracted, maxBytes: bodyBudget)
        if let spillRel {
          compactedOutput = "\(header)\n\n\(preview)\n\n[WebFetch content truncated: \(ByteFormatter.format(fullCombined.utf8.count)) saved to \(spillRel) | Use Read(path: \"\(spillRel)\", offset, limit) to inspect full content]"
        } else {
          compactedOutput = "\(header)\n\n\(preview)\n\n[WebFetch content truncated before prompt processing]"
        }
      } else {
        compactedOutput = fullCombined
      }

      let duration = Int(Date().timeIntervalSince(started) * 1000)
      let isError = http.statusCode >= 400 || interstitial != nil
      let record = ToolCallRecord(
        toolName: "WebFetch",
        summary: trimmed,
        rawOutput: fullCombined,
        compactedOutput: compactedOutput,
        exitCode: isError ? Int32(http.statusCode == 0 ? 1 : http.statusCode) : 0,
        durationMs: duration
      )
      return NativeToolExecutionResult(record: record, isError: isError)
    } catch {
      return errorResult(summary: trimmed, message: "WebFetch failed: \(error.localizedDescription)", started: started)
    }
  }

  public static func isHTMLContentType(_ contentType: String) -> Bool {
    let lower = contentType.lowercased()
    return lower.contains("text/html") || lower.contains("application/xhtml+xml") || lower.contains("html")
  }

  public static func detectInterstitial(
    statusCode: Int,
    headers: [String: String],
    body: String
  ) -> String? {
    let lowerBody = body.prefix(16_384).lowercased()
    let hasCFRay = headers["cf-ray"] != nil
    let serverLower = (headers["server"] ?? "").lowercased()
    let isCloudflare = hasCFRay || serverLower.contains("cloudflare")

    if statusCode == 429 {
      return "HTTP 429 rate-limited"
    }
    if lowerBody.contains("just a moment...") || lowerBody.contains("cf-browser-verification") {
      return "Cloudflare browser challenge"
    }
    if lowerBody.contains("attention required!") && isCloudflare {
      return "Cloudflare block page"
    }
    if lowerBody.contains("verify you are human") || lowerBody.contains("enable javascript and cookies to continue") {
      return "Bot / anti-automation challenge"
    }
    if statusCode == 403 && isCloudflare {
      return "HTTP 403 Cloudflare block"
    }
    if statusCode == 403 {
      return "HTTP 403 Forbidden"
    }
    if statusCode == 503 && isCloudflare {
      return "HTTP 503 Cloudflare challenge"
    }
    return nil
  }

  public static func htmlToMarkdown(_ html: String) -> String {
    var content = html
    // Strip comments, script, style, noscript blocks
    for pattern in [
      #"<!--[\s\S]*?-->"#,
      #"<script\b[\s\S]*?</script>"#,
      #"<style\b[\s\S]*?</style>"#,
      #"<noscript\b[\s\S]*?</noscript>"#,
    ] {
      content = replaceRegex(content, pattern: pattern, template: "", caseInsensitive: true)
    }

    // Headings, links, list items, and block breaks
    for level in 1...6 {
      let hashes = String(repeating: "#", count: level)
      content = replaceRegex(content, pattern: #"<h\#(level)\b[^>]*>([\s\S]*?)</h\#(level)>"#, template: "\n\(hashes) $1\n", caseInsensitive: true)
    }
    content = replaceRegex(content, pattern: #"<a\b[^>]*href=["']([^"']+)["'][^>]*>([\s\S]*?)</a>"#, template: "[$2]($1)", caseInsensitive: true)
    content = replaceRegex(content, pattern: #"<li\b[^>]*>([\s\S]*?)</li>"#, template: "\n- $1", caseInsensitive: true)
    content = replaceRegex(content, pattern: #"<br\s*/?>"#, template: "\n", caseInsensitive: true)
    content = replaceRegex(content, pattern: #"</(?:p|div|section|article|header|footer|tr|table|ul|ol)>"#, template: "\n", caseInsensitive: true)
    content = replaceRegex(content, pattern: #"<[^>]+>"#, template: "", caseInsensitive: false)

    content = decodeEntities(content)

    var cleanedLines: [String] = []
    for rawLine in content.split(separator: "\n", omittingEmptySubsequences: false) {
      let line = rawLine
        .split(whereSeparator: { $0.isWhitespace })
        .joined(separator: " ")
      if line.isEmpty {
        if cleanedLines.last != "" { cleanedLines.append("") }
      } else {
        cleanedLines.append(line)
      }
    }
    return cleanedLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func replaceRegex(_ input: String, pattern: String, template: String, caseInsensitive: Bool) -> String {
    let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
    guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return input }
    let range = NSRange(location: 0, length: input.utf16.count)
    return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: template)
  }

  private static func decodeEntities(_ input: String) -> String {
    input
      .replacingOccurrences(of: "&nbsp;", with: " ")
      .replacingOccurrences(of: "&amp;", with: "&")
      .replacingOccurrences(of: "&lt;", with: "<")
      .replacingOccurrences(of: "&gt;", with: ">")
      .replacingOccurrences(of: "&quot;", with: "\"")
      .replacingOccurrences(of: "&#39;", with: "'")
      .replacingOccurrences(of: "&apos;", with: "'")
  }

  private static func persistSpill(content: String, workspacePath: String) -> String? {
    guard !workspacePath.isEmpty else { return nil }
    let dirURL = URL(fileURLWithPath: workspacePath, isDirectory: true)
      .appendingPathComponent(WireHistoryCompactor.spillRelativeDirectory, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
      let fileName = "webfetch-\(UUID().uuidString.prefix(8)).txt"
      let fileURL = dirURL.appendingPathComponent(fileName)
      try Data(content.utf8).write(to: fileURL, options: .atomic)
      return "\(WireHistoryCompactor.spillRelativeDirectory)/\(fileName)"
    } catch {
      return nil
    }
  }

  private static func clampUTF8(_ text: String, maxBytes: Int) -> String {
    let utf8 = text.utf8
    guard utf8.count > maxBytes else { return text }
    var end = utf8.index(utf8.startIndex, offsetBy: maxBytes)
    while end > utf8.startIndex && String(utf8[..<end]) == nil {
      end = utf8.index(before: end)
    }
    return String(utf8[..<end]) ?? String(text.prefix(maxBytes))
  }

  private static func errorResult(summary: String, message: String, started: Date) -> NativeToolExecutionResult {
    let duration = Int(Date().timeIntervalSince(started) * 1000)
    return NativeToolExecutionResult(
      record: ToolCallRecord(
        toolName: "WebFetch",
        summary: summary,
        rawOutput: message,
        compactedOutput: message,
        exitCode: 1,
        durationMs: duration
      ),
      isError: true
    )
  }
}
