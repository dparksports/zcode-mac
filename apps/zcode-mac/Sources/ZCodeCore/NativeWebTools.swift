import AppKit
import Foundation
import WebKit

/// Installed macOS web browsers supported for search handoff and optional active-tab reading.
public enum InstalledBrowser: String, CaseIterable, Identifiable, Codable, Sendable {
  case chrome
  case safari
  case arc
  case brave
  case edge
  case firefox

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .chrome: return "Google Chrome"
    case .safari: return "Safari"
    case .arc: return "Arc"
    case .brave: return "Brave Browser"
    case .edge: return "Microsoft Edge"
    case .firefox: return "Firefox"
    }
  }

  public var bundleID: String {
    switch self {
    case .chrome: return "com.google.Chrome"
    case .safari: return "com.apple.Safari"
    case .arc: return "company.thebrowser.Browser"
    case .brave: return "com.brave.Browser"
    case .edge: return "com.microsoft.edgemac"
    case .firefox: return "org.mozilla.firefox"
    }
  }

  public var applicationName: String {
    switch self {
    case .chrome: return "Google Chrome"
    case .safari: return "Safari"
    case .arc: return "Arc"
    case .brave: return "Brave Browser"
    case .edge: return "Microsoft Edge"
    case .firefox: return "Firefox"
    }
  }

  public var supportsAppleScriptRead: Bool {
    self != .firefox
  }

  private var candidateAppPaths: [String] {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    switch self {
    case .safari:
      return ["/System/Applications/Safari.app", "/Applications/Safari.app"]
    case .chrome:
      return ["/Applications/Google Chrome.app", "\(home)/Applications/Google Chrome.app"]
    case .arc:
      return ["/Applications/Arc.app", "\(home)/Applications/Arc.app"]
    case .brave:
      return ["/Applications/Brave Browser.app", "\(home)/Applications/Brave Browser.app"]
    case .edge:
      return ["/Applications/Microsoft Edge.app", "\(home)/Applications/Microsoft Edge.app"]
    case .firefox:
      return ["/Applications/Firefox.app", "\(home)/Applications/Firefox.app"]
    }
  }

  public var isInstalled: Bool {
    let fm = FileManager.default
    return candidateAppPaths.contains { fm.fileExists(atPath: $0) }
  }

  public static func detectInstalled() -> [InstalledBrowser] {
    allCases.filter(\.isInstalled)
  }

  public static func preferred(savedRawValue: String?) -> InstalledBrowser? {
    if let savedRawValue, let browser = InstalledBrowser(rawValue: savedRawValue), browser.isInstalled {
      return browser
    }
    let installed = detectInstalled()
    return installed.first(where: \.supportsAppleScriptRead) ?? installed.first
  }
}

public struct WebSearchResult: Sendable, Equatable {
  public let title: String
  public let url: String
  public let snippet: String

  public init(title: String, url: String, snippet: String) {
    self.title = title
    self.url = url
    self.snippet = snippet
  }
}

public struct BrowserTabSnapshot: Sendable, Equatable {
  public let browser: InstalledBrowser
  public let url: String
  public let title: String
  public let text: String
  public let jsAccessEnabled: Bool
  public let note: String?

  public init(
    browser: InstalledBrowser,
    url: String,
    title: String,
    text: String,
    jsAccessEnabled: Bool = true,
    note: String? = nil
  ) {
    self.browser = browser
    self.url = url
    self.title = title
    self.text = text
    self.jsAccessEnabled = jsAccessEnabled
    self.note = note
  }
}

/// Surfaces a plain-language inline prompt above the composer when a web fetch/tab read needs browser access.
public struct PendingBrowserAccessPrompt: Identifiable, Sendable, Equatable {
  public let id: String
  public let url: String
  public let host: String
  public let reason: String

  public init(id: String = UUID().uuidString, url: String, host: String, reason: String) {
    self.id = id
    self.url = url
    self.host = host
    self.reason = reason
  }
}

/// Session-scoped consent gate for user-browser access ("unlock the door").
/// Shows a native confirmation dialog *before* any tool touches the user's
/// active browser tab; a grant persists only for the current task session.
public enum BrowserAccessGate: @unchecked Sendable {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var grantedForSession = false
  @TaskLocal private static var promptHandlerOverride: (@Sendable (String) async -> Bool)?

  /// Runs `operation` with a custom async consent prompt handler (used by tests to avoid showing `NSAlert`).
  public static func withPromptHandler<T>(
    _ handler: @escaping @Sendable (String) async -> Bool,
    operation: () async throws -> T
  ) async rethrows -> T {
    try await $promptHandlerOverride.withValue(handler, operation: operation)
  }

  /// Returns true when access is granted (freshly, or already unlocked for this session).
  @discardableResult
  public static func requestAccess(url: String) async -> Bool {
    let target: String
    if let parsed = URL(string: url), let parsedHost = parsed.host, !parsedHost.isEmpty {
      target = parsedHost
    } else {
      target = url
    }
    if checkGrant() { return true }

    let granted: Bool
    if let override = promptHandlerOverride {
      granted = await override(target)
    } else {
      granted = await MainActor.run {
        let alert = NSAlert()
        alert.messageText = "Unlock browser access for this task?"
        alert.informativeText = """
          ZCode wants to open or read pages in your browser (starting with \(target)).

          Unlocking allows browser actions for the rest of this task — the door \
          locks again when you start a new task, switch tasks, stop generation, \
          or close the Browser Door. Nothing is opened or read until you unlock it.
          """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Unlock for this task")
        alert.addButton(withTitle: "Deny")
        return alert.runModal() == .alertFirstButtonReturn
      }
    }
    setGrant(granted)
    return granted
  }

  /// Drops the session grant (call when a task/session ends).
  public static func revoke() {
    setGrant(false)
  }

  /// Drops the session grant and returns `true` only if access had been unlocked.
  @discardableResult
  public static func revokeIfGranted() -> Bool {
    lock.lock(); defer { lock.unlock() }
    let wasGranted = grantedForSession
    grantedForSession = false
    return wasGranted
  }

  public static func isGranted() -> Bool {
    return checkGrant()
  }

  private static func checkGrant() -> Bool {
    lock.lock(); defer { lock.unlock() }
    return grantedForSession
  }

  private static func setGrant(_ value: Bool) {
    lock.lock(); defer { lock.unlock() }
    grantedForSession = value
  }
}

public enum NativeWebError: Error, LocalizedError, Sendable {
  case invalidURL(String)
  case emptyQuery
  case httpStatus(Int, String)
  case browserNotInstalled(String)
  case appleScriptUnsupported(InstalledBrowser)
  case appleScriptFailed(String)
  case browserAccessDenied

  public var errorDescription: String? {
    switch self {
    case .invalidURL(let raw):
      return "Invalid URL '\(raw)'. Only http:// and https:// URLs are supported."
    case .emptyQuery:
      return "Search query cannot be empty."
    case .httpStatus(let code, let url):
      return "HTTP \(code) while fetching \(url)."
    case .browserNotInstalled(let name):
      return "Browser '\(name)' is not installed on this Mac."
    case .appleScriptUnsupported(let browser):
      return "\(browser.displayName) does not support AppleScript tab reading. Choose Safari, Chrome, Arc, Brave, or Edge."
    case .appleScriptFailed(let message):
      return "Unable to read browser tab via AppleScript: \(message)"
    case .browserAccessDenied:
      return "Browser access was not granted by the user for this task."
    }
  }
}

/// Pure-Swift web search, page fetch, installed macOS browser handoff, and read-only AppleScript tab reader.
/// Uses Apple system frameworks only (`Foundation` + `/usr/bin/open` + `/usr/bin/osascript`) — zero Node/Chromium deps.
/// Never attempts to bypass CAPTCHAs, bot challenges, or login walls.
public enum NativeWebTools {
  private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
  public static let defaultMaxFetchBytes = 16_000

  public static func searchURL(for query: String) -> URL? {
    var comps = URLComponents(string: "https://duckduckgo.com/")
    comps?.queryItems = [URLQueryItem(name: "q", value: query)]
    return comps?.url
  }

  public static func searchLiteURL(for query: String) -> URL? {
    var comps = URLComponents(string: "https://lite.duckduckgo.com/lite/")
    comps?.queryItems = [URLQueryItem(name: "q", value: query)]
    return comps?.url
  }

  public static func search(
    query: String,
    limit: Int = 8,
    openInBrowser: Bool = false,
    preferredBrowserRaw: String? = nil
  ) async throws -> String {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw NativeWebError.emptyQuery }

    if openInBrowser, let webURL = searchURL(for: trimmed) {
      let browser = InstalledBrowser.preferred(savedRawValue: preferredBrowserRaw)
      _ = try await Self.openInBrowser(urlString: webURL.absoluteString, browser: browser)
      return "Opened web search for \"\(trimmed)\" in \(browser?.displayName ?? "default browser"): \(webURL.absoluteString)\nYou can review the results in your browser and call WebFetch(use_browser_tab: true) to read the active page."
    }

    guard let liteURL = searchLiteURL(for: trimmed) else {
      throw NativeWebError.invalidURL("duckduckgo")
    }

    var request = URLRequest(url: liteURL, timeoutInterval: 15)
    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
    request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

    let (data, response) = try await URLSession.shared.data(for: request)
    let code = (response as? HTTPURLResponse)?.statusCode ?? 200
    let html = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)

    if let challenge = detectChallengePage(html: html, httpStatus: code) {
      let browser = InstalledBrowser.preferred(savedRawValue: preferredBrowserRaw)
      let urlHint = searchURL(for: trimmed)?.absoluteString ?? liteURL.absoluteString
      let browserHint = browser.map { "Try calling WebSearch(query: \"\(trimmed)\", open_in_browser: true) to open it directly in \($0.displayName)." }
        ?? "Open \(urlHint) directly in your browser."
      return "WebSearch was blocked by a bot check/challenge (\(challenge)).\n\(browserHint)"
    }

    guard (200..<300).contains(code) else {
      throw NativeWebError.httpStatus(code, liteURL.absoluteString)
    }

    let results = parseDuckDuckGoLiteHTML(html, limit: max(1, min(15, limit)))
    if results.isEmpty {
      // Zero-interrupt ephemeral WebKit fallback (non-persistent store, no personal browser access).
      if let webURL = searchURL(for: trimmed),
        let rendered = await EphemeralWebRenderer.render(url: webURL, userAgent: userAgent, timeoutSeconds: 6.0)
      {
        if let challenge = detectChallengePage(html: rendered.html, httpStatus: 200) {
          let browser = InstalledBrowser.preferred(savedRawValue: preferredBrowserRaw)
          let urlHint = webURL.absoluteString
          let browserHint = browser.map { "Try calling WebSearch(query: \"\(trimmed)\", open_in_browser: true) to open it directly in \($0.displayName)." }
            ?? "Open \(urlHint) directly in your browser."
          return "WebSearch was blocked by a bot check/challenge (\(challenge)).\n\(browserHint)"
        }
        let renderedResults = parseDuckDuckGoRenderedResults(html: rendered.html, limit: max(1, min(15, limit)))
        if !renderedResults.isEmpty {
          var lines: [String] = ["WebSearch results for \"\(trimmed)\" (\(renderedResults.count), ephemeral WebKit):"]
          for (idx, item) in renderedResults.enumerated() {
            lines.append("\(idx + 1). [\(item.title)](\(item.url))")
            if !item.snippet.isEmpty {
              lines.append("   \(item.snippet)")
            }
          }
          return lines.joined(separator: "\n")
        }
      }
      let urlHint = searchURL(for: trimmed)?.absoluteString ?? liteURL.absoluteString
      return "No search results parsed for \"\(trimmed)\". You can open it directly in your browser: \(urlHint) (or call WebSearch with open_in_browser: true)."
    }

    var lines: [String] = ["WebSearch results for \"\(trimmed)\" (\(results.count)):"]
    for (idx, item) in results.enumerated() {
      lines.append("\(idx + 1). [\(item.title)](\(item.url))")
      if !item.snippet.isEmpty {
        lines.append("   \(item.snippet)")
      }
    }
    return lines.joined(separator: "\n")
  }

  public static func fetch(
    urlString: String,
    maxBytes: Int = defaultMaxFetchBytes,
    openInBrowser: Bool = false,
    useBrowserTab: Bool = false,
    preferredBrowserRaw: String? = nil
  ) async throws -> String {
    if useBrowserTab {
      guard let browser = InstalledBrowser.preferred(savedRawValue: preferredBrowserRaw) else {
        throw NativeWebError.browserNotInstalled("any supported browser")
      }
      let snap = try await readActiveBrowserTab(browser: browser, maxBytes: maxBytes)
      if snap.jsAccessEnabled {
        return "Browser Tab (\(browser.displayName))\nTitle: \(snap.title)\nURL: \(snap.url)\n\n\(snap.text)"
      }
      // Graceful fallback: AppleScript JS is turned off, so read public URL via URLSession without touching browser settings.
      var lines: [String] = [
        "Browser Tab (\(browser.displayName) — tab JS door is closed)",
        "Title: \(snap.title)",
        "URL: \(snap.url)",
      ]
      if let note = snap.note, !note.isEmpty {
        lines.append("\nNote: \(note)")
      }
      if let targetURL = URL(string: snap.url),
        let scheme = targetURL.scheme?.lowercased(),
        scheme == "http" || scheme == "https",
        let fetched = try? await Self.fetch(urlString: snap.url, maxBytes: maxBytes, openInBrowser: false, useBrowserTab: false)
      {
        lines.append("\n--- Public Page Fetch (no browser access needed) ---\n\(fetched)")
      } else {
        lines.append("\nTo share a private or JS-rendered page safely, use the composer's \"Browser: Closed\" toggle to open the Ephemeral In-App Reader or the activeTab-only extension bridge.")
      }
      return lines.joined(separator: "\n")
    }

    let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https"
    else {
      throw NativeWebError.invalidURL(trimmed)
    }

    if openInBrowser {
      let browser = InstalledBrowser.preferred(savedRawValue: preferredBrowserRaw)
      _ = try await Self.openInBrowser(urlString: url.absoluteString, browser: browser)
      return "Opened \(url.absoluteString) in \(browser?.displayName ?? "default browser"). Once the page finishes loading, call WebFetch(use_browser_tab: true) to read the rendered text."
    }

    var request = URLRequest(url: url, timeoutInterval: 20)
    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    request.setValue("text/html,application/xhtml+xml,text/plain,application/json;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
    request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

    let (data, response) = try await URLSession.shared.data(for: request)
    let code = (response as? HTTPURLResponse)?.statusCode ?? 200
    let contentType = ((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
    let raw = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)

    if let challenge = detectChallengePage(html: raw, httpStatus: code) {
      let browser = InstalledBrowser.preferred(savedRawValue: preferredBrowserRaw)
      let name = browser?.displayName ?? "your browser"
      return "WebFetch for \(url.absoluteString) hit a challenge/anti-bot gate (\(challenge)).\nCall WebFetch(url: \"\(url.absoluteString)\", open_in_browser: true) to open it in \(name), complete the check yourself, then call WebFetch(use_browser_tab: true) to read the page."
    }

    guard (200..<300).contains(code) else {
      throw NativeWebError.httpStatus(code, url.absoluteString)
    }

    let finalURL = response.url?.absoluteString ?? url.absoluteString
    let safeMax = max(512, min(64_000, maxBytes))
    var body: String
    if contentType.contains("json") || contentType.contains("text/plain") || contentType.contains("markdown") {
      body = clipUTF8(raw.trimmingCharacters(in: .whitespacesAndNewlines), maxBytes: safeMax)
    } else {
      body = htmlToText(raw, maxBytes: safeMax)
      // Zero-interrupt ephemeral WebKit fallback for JS-only SPA shells (non-persistent, no personal browser access).
      if looksLikeJSShell(html: raw, extractedText: body),
        let rendered = await EphemeralWebRenderer.render(url: url, userAgent: userAgent, timeoutSeconds: 6.0)
      {
        if let challenge = detectChallengePage(html: rendered.html, httpStatus: 200) {
          let browser = InstalledBrowser.preferred(savedRawValue: preferredBrowserRaw)
          let name = browser?.displayName ?? "your browser"
          return "WebFetch for \(rendered.url) hit a challenge/anti-bot gate (\(challenge)).\nCall WebFetch(url: \"\(rendered.url)\", open_in_browser: true) to open it in \(name), complete the check yourself, then call WebFetch(use_browser_tab: true) to read the page."
        }
        let trimmedRendered = rendered.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedRendered.count > body.count + 40 {
          body = clipUTF8(trimmedRendered, maxBytes: safeMax)
          let titleLine = rendered.title.isEmpty ? "" : "\nTitle: \(rendered.title)"
          return "URL: \(rendered.url)\(titleLine)\nHTTP: \(code) (rendered privately via ephemeral WebKit)\n\n\(body)"
        }
      }
    }

    return "URL: \(finalURL)\nHTTP: \(code)\n\n\(body)"
  }

  // MARK: - Installed Browser Control

  @discardableResult
  public static func openInBrowser(urlString: String, browser: InstalledBrowser?) async throws -> String {
    guard let url = URL(string: urlString),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https"
    else {
      throw NativeWebError.invalidURL(urlString)
    }
    // Proactive unlock-the-door gate: confirm with the user before opening
    // anything in their browser. Grant lasts for the current task session.
    guard await BrowserAccessGate.requestAccess(url: urlString) else {
      throw NativeWebError.browserAccessDenied
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    if let browser, browser.isInstalled {
      process.arguments = ["-b", browser.bundleID, url.absoluteString]
    } else {
      process.arguments = [url.absoluteString]
    }
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw NativeWebError.browserNotInstalled(browser?.displayName ?? "default browser")
    }
    return browser?.displayName ?? "default browser"
  }

  /// Reads the active tab's URL, title, and rendered text via read-only AppleScript.
  /// Works for Safari, Google Chrome, Arc, Brave Browser, and Microsoft Edge (requires Automation permission).
  public static func readActiveBrowserTab(
    browser: InstalledBrowser,
    maxBytes: Int = defaultMaxFetchBytes
  ) async throws -> BrowserTabSnapshot {
    guard browser.isInstalled else {
      throw NativeWebError.browserNotInstalled(browser.displayName)
    }
    guard browser.supportsAppleScriptRead else {
      throw NativeWebError.appleScriptUnsupported(browser)
    }
    guard await BrowserAccessGate.requestAccess(url: "active tab of \(browser.displayName)") else {
      throw NativeWebError.browserAccessDenied
    }

    let script: String
    switch browser {
    case .safari:
      script = """
      tell application "Safari"
        if (count of windows) is 0 then error "No Safari window open"
        set t to current tab of front window
        set u to URL of t
        set ttl to name of t
        set jsOk to "1"
        set txt to ""
        try
          set txt to do JavaScript "document.body ? document.body.innerText : ''" in t
        on error errMsg
          set jsOk to "0"
          set txt to errMsg
        end try
        return u & linefeed & ttl & linefeed & jsOk & linefeed & "---ZCODE-TAB-SEP---" & linefeed & txt
      end tell
      """
    case .arc:
      script = """
      tell application "Arc"
        if (count of windows) is 0 then error "No Arc window open"
        set t to active tab of front window
        set u to URL of t
        set ttl to title of t
        set jsOk to "1"
        set txt to ""
        try
          set txt to execute t javascript "document.body ? document.body.innerText : ''"
        on error errMsg
          set jsOk to "0"
          set txt to errMsg
        end try
        return u & linefeed & ttl & linefeed & jsOk & linefeed & "---ZCODE-TAB-SEP---" & linefeed & txt
      end tell
      """
    case .chrome, .brave, .edge:
      script = """
      tell application "\(browser.applicationName)"
        if (count of windows) is 0 then error "No \(browser.displayName) window open"
        set t to active tab of front window
        set u to URL of t
        set ttl to title of t
        set jsOk to "1"
        set txt to ""
        try
          set txt to execute t javascript "document.body ? document.body.innerText : ''"
        on error errMsg
          set jsOk to "0"
          set txt to errMsg
        end try
        return u & linefeed & ttl & linefeed & jsOk & linefeed & "---ZCODE-TAB-SEP---" & linefeed & txt
      end tell
      """
    case .firefox:
      throw NativeWebError.appleScriptUnsupported(browser)
    }

    let process = Process()
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-e", script]
    process.standardOutput = outPipe
    process.standardError = errPipe
    try process.run()
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()

    guard process.terminationStatus == 0 else {
      let errText = (String(data: errData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      throw NativeWebError.appleScriptFailed(errText.isEmpty ? "exit \(process.terminationStatus)" : errText)
    }

    let combined = String(data: outData, encoding: .utf8) ?? ""
    let marker = "\n---ZCODE-TAB-SEP---\n"
    let parts = combined.components(separatedBy: marker)
    let headerLines = (parts.first ?? "").split(separator: "\n", omittingEmptySubsequences: false)
    let url = headerLines.count > 0 ? String(headerLines[0]) : ""
    let title = headerLines.count > 1 ? String(headerLines[1]) : ""
    let jsOk = headerLines.count > 2 ? String(headerLines[2]).trimmingCharacters(in: .whitespacesAndNewlines) == "1" : true
    let rawBody = parts.count > 1 ? parts[1] : ""
    let trimmedBody = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
    if jsOk {
      let body = clipUTF8(trimmedBody, maxBytes: max(512, maxBytes))
      return BrowserTabSnapshot(browser: browser, url: url, title: title, text: body, jsAccessEnabled: true)
    }
    let menuPath = browser == .safari
      ? "Develop → Allow JavaScript from Apple Events"
      : "View → Developer → Allow JavaScript from Apple Events"
    let note = "\(browser.displayName) has JavaScript from Apple Events turned off (safe default). Enable it temporarily only if needed (\(menuPath)), or use the composer's Ephemeral In-App Reader / activeTab-only extension bridge."
    return BrowserTabSnapshot(browser: browser, url: url, title: title, text: "", jsAccessEnabled: false, note: note)
  }

  // MARK: - Pure HTML Parsing & Challenge Detection (Testable)

  public static func parseDuckDuckGoLiteHTML(_ html: String, limit: Int = 8) -> [WebSearchResult] {
    var links: [(title: String, url: String)] = []
    var snippets: [String] = []

    if let linkRegex = try? NSRegularExpression(
      pattern: #"<a[^>]*class=["'][^"']*result-link[^"']*["'][^>]*href=["']([^"']+)["'][^>]*>([\s\S]*?)</a>"#,
      options: [.caseInsensitive]
    ) {
      let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
      for match in linkRegex.matches(in: html, options: [], range: nsRange) {
        guard match.numberOfRanges >= 3,
          let hrefRange = Range(match.range(at: 1), in: html),
          let textRange = Range(match.range(at: 2), in: html)
        else { continue }
        let rawHref = decodeHTMLEntities(String(html[hrefRange]))
        let resolvedURL = unwrapDuckDuckGoRedirect(rawHref)
        let title = stripTags(String(html[textRange])).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, resolvedURL.hasPrefix("http") else { continue }
        links.append((title: title, url: resolvedURL))
      }
    }

    if let snipRegex = try? NSRegularExpression(
      pattern: #"<td[^>]*class=["'][^"']*result-snippet[^"']*["'][^>]*>([\s\S]*?)</td>"#,
      options: [.caseInsensitive]
    ) {
      let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
      for match in snipRegex.matches(in: html, options: [], range: nsRange) {
        guard match.numberOfRanges >= 2,
          let snipRange = Range(match.range(at: 1), in: html)
        else { continue }
        let snippet = stripTags(String(html[snipRange]))
          .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
          .trimmingCharacters(in: .whitespacesAndNewlines)
        snippets.append(snippet)
      }
    }

    var results: [WebSearchResult] = []
    for (idx, link) in links.prefix(limit).enumerated() {
      let snip = idx < snippets.count ? snippets[idx] : ""
      results.append(WebSearchResult(title: link.title, url: link.url, snippet: snip))
    }
    return results
  }

  public static func unwrapDuckDuckGoRedirect(_ href: String) -> String {
    let normalized = href.hasPrefix("//") ? "https:\(href)" : href
    guard let url = URL(string: normalized),
      let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let target = comps.queryItems?.first(where: { $0.name == "uddg" })?.value,
      target.hasPrefix("http")
    else {
      return normalized
    }
    return target
  }

  public static func detectChallengePage(html: String, httpStatus: Int) -> String? {
    let lower = html.lowercased()
    if httpStatus == 403 || httpStatus == 429 || httpStatus == 503 {
      if lower.contains("captcha") || lower.contains("cloudflare") || lower.contains("turnstile") || lower.contains("challenge") {
        return "HTTP \(httpStatus) anti-bot challenge"
      }
      if httpStatus == 429 {
        return "HTTP 429 rate limit"
      }
    }
    if lower.contains("anomaly-modal") || lower.contains("cf-challenge-running") || lower.contains("recaptcha") || lower.contains("hcaptcha") {
      return "CAPTCHA / verification gate"
    }
    return nil
  }

  /// Inspects a `WebSearch` or `WebFetch` tool output and returns a plain-language inline prompt
  /// if the page couldn't be read automatically (JS-locked tab, anti-bot gate, or blocked search).
  public static func detectBrowserAccessPrompt(toolName: String, output: String) -> PendingBrowserAccessPrompt? {
    guard toolName == "WebFetch" || toolName == "WebSearch" else { return nil }
    let lower = output.lowercased()
    let needsBrowser =
      lower.contains("browser access was not granted")
      || lower.contains("tab js door is closed")
      || lower.contains("challenge/anti-bot gate")
      || lower.contains("bot check/challenge")
      || lower.contains("javascript from apple events turned off")
      || lower.contains("no search results parsed")
    guard needsBrowser else { return nil }

    let extractedURL = extractFirstHTTPURL(from: output) ?? "https://duckduckgo.com"
    let host = URL(string: extractedURL)?.host ?? extractedURL
    let reason: String
    if lower.contains("browser access was not granted") {
      reason = "Browser access was denied for this task. Use the options below when you're ready to open or share a page."
    } else if lower.contains("tab js door is closed") || lower.contains("apple events turned off") {
      reason = "Your browser keeps tab reading locked to protect your privacy."
    } else if lower.contains("challenge") || lower.contains("bot check") {
      reason = "This site asked for a quick browser verification before showing its content."
    } else {
      reason = "This page couldn't be read automatically and needs a private browser view."
    }
    return PendingBrowserAccessPrompt(url: extractedURL, host: host, reason: reason)
  }

  public static func extractFirstHTTPURL(from text: String) -> String? {
    guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s\)"'>\]`]+"#) else { return nil }
    let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
    guard let match = regex.firstMatch(in: text, options: [], range: nsRange),
      let range = Range(match.range, in: text)
    else { return nil }
    var candidate = String(text[range])
    while let last = candidate.last, ".,;:".contains(last) {
      candidate.removeLast()
    }
    return candidate
  }

  public static func htmlToText(_ html: String, maxBytes: Int = defaultMaxFetchBytes) -> String {
    var cleaned = html
    let dropPatterns = [
      #"<!--[\s\S]*?-->"#,
      #"<script\b[\s\S]*?</script>"#,
      #"<style\b[\s\S]*?</style>"#,
      #"<noscript\b[\s\S]*?</noscript>"#,
      #"<svg\b[\s\S]*?</svg>"#,
    ]
    for pattern in dropPatterns {
      cleaned = cleaned.replacingOccurrences(of: pattern, with: " ", options: [.regularExpression, .caseInsensitive])
    }

    let breakPatterns: [(String, String)] = [
      (#"</(p|div|li|tr|h[1-6]|section|article|header|footer|br)\s*>"#, "\n"),
      (#"<br\s*/?>"#, "\n"),
      (#"<li\b[^>]*>"#, "\n- "),
      (#"<h[1-6]\b[^>]*>"#, "\n## "),
    ]
    for (pattern, replacement) in breakPatterns {
      cleaned = cleaned.replacingOccurrences(of: pattern, with: replacement, options: [.regularExpression, .caseInsensitive])
    }

    cleaned = stripTags(cleaned)
    let lines = cleaned
      .replacingOccurrences(of: "\r\n", with: "\n")
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map { $0.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces) }

    var compacted: [String] = []
    var blankRun = 0
    for line in lines {
      if line.isEmpty {
        blankRun += 1
        if blankRun <= 1 && !compacted.isEmpty { compacted.append("") }
      } else {
        blankRun = 0
        compacted.append(line)
      }
    }
    while compacted.last == "" { compacted.removeLast() }
    let text = compacted.joined(separator: "\n")
    return clipUTF8(text, maxBytes: maxBytes)
  }

  public static func stripTags(_ input: String) -> String {
    let withoutTags = input.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
    return decodeHTMLEntities(withoutTags)
  }

  public static func decodeHTMLEntities(_ input: String) -> String {
    var s = input
    let entities: [(String, String)] = [
      ("&amp;", "&"),
      ("&lt;", "<"),
      ("&gt;", ">"),
      ("&quot;", "\""),
      ("&#39;", "'"),
      ("&#x27;", "'"),
      ("&apos;", "'"),
      ("&nbsp;", " "),
      ("&mdash;", "—"),
      ("&ndash;", "–"),
      ("&hellip;", "…"),
    ]
    for (entity, replacement) in entities {
      s = s.replacingOccurrences(of: entity, with: replacement)
    }
    return s
  }

  /// Heuristic identifying JS-only SPA shells where `URLSession` returns a minimal mount node.
  public static func looksLikeJSShell(html: String, extractedText: String) -> Bool {
    let trimmedText = extractedText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmedText.count < 220 else { return false }
    let lower = html.lowercased()
    if lower.contains("id=\"root\"")
      || lower.contains("id='root'")
      || lower.contains("id=\"app\"")
      || lower.contains("id='app'")
      || lower.contains("id=\"__next\"")
      || lower.contains("id=\"__nuxt\"")
      || lower.contains("data-reactroot")
    {
      return true
    }
    let scriptCount = lower.components(separatedBy: "<script").count - 1
    return scriptCount >= 3 && trimmedText.count < 80
  }

  /// Parses rendered DuckDuckGo HTML (from ephemeral WebKit) for result links and snippets.
  public static func parseDuckDuckGoRenderedResults(html: String, limit: Int) -> [WebSearchResult] {
    let lite = parseDuckDuckGoLiteHTML(html, limit: limit)
    if !lite.isEmpty { return lite }
    guard let linkRegex = try? NSRegularExpression(
      pattern: #"<a[^>]*data-testid="result-title-a"[^>]*href="([^"]+)"[^>]*>([\s\S]*?)</a>"#,
      options: [.caseInsensitive]
    ) else {
      return []
    }
    let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
    let matches = linkRegex.matches(in: html, options: [], range: nsRange)
    var results: [WebSearchResult] = []
    var seen = Set<String>()
    for match in matches {
      guard results.count < limit,
        let hrefRange = Range(match.range(at: 1), in: html),
        let titleRange = Range(match.range(at: 2), in: html)
      else { continue }
      let rawHref = decodeHTMLEntities(String(html[hrefRange]))
      let targetURL = unwrapDuckDuckGoRedirect(rawHref)
      guard targetURL.hasPrefix("http://") || targetURL.hasPrefix("https://"),
        seen.insert(targetURL).inserted
      else { continue }
      let title = stripTags(String(html[titleRange])).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !title.isEmpty else { continue }
      results.append(WebSearchResult(title: title, url: targetURL, snippet: ""))
    }
    return results
  }

  private static func clipUTF8(_ text: String, maxBytes: Int) -> String {
    guard text.utf8.count > maxBytes else { return text }
    var total = 0
    var endIndex = text.startIndex
    for idx in text.indices {
      let charBytes = String(text[idx]).utf8.count
      if total + charBytes > maxBytes { break }
      total += charBytes
      endIndex = text.index(after: idx)
    }
    return String(text[..<endIndex]) + "\n… (truncated)"
  }
}

/// Result of a one-shot, zero-persistence off-screen `WKWebView` render.
public struct EphemeralRenderedPage: Sendable {
  public let url: String
  public let title: String
  public let text: String
  public let html: String
}

/// Zero-persistence off-screen WebKit renderer for JS-heavy public pages & search fallback.
/// Uses `WKWebsiteDataStore.nonPersistent()` so cookies, history, and personal browser data
/// are never accessed or persisted; every `WKWebView` is torn down immediately after extraction.
@MainActor
public enum EphemeralWebRenderer {
  public static func render(
    url: URL,
    userAgent: String,
    timeoutSeconds: TimeInterval = 6.0,
    domSettleNanoseconds: UInt64 = 500_000_000
  ) async -> EphemeralRenderedPage? {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.defaultWebpagePreferences.allowsContentJavaScript = true

    let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
    webView.customUserAgent = userAgent
    let delegate = NavigationWaiter()
    webView.navigationDelegate = delegate

    defer {
      webView.stopLoading()
      webView.navigationDelegate = nil
    }

    let finished = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
      delegate.continuation = continuation
      webView.load(URLRequest(url: url, timeoutInterval: timeoutSeconds))

      Task { @MainActor in
        let nanos = UInt64(max(1.0, timeoutSeconds) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: nanos)
        delegate.complete(false)
      }
    }

    guard finished || webView.url != nil else { return nil }
    if domSettleNanoseconds > 0 {
      try? await Task.sleep(nanoseconds: domSettleNanoseconds)
    }

    let script = """
      ({
        url: window.location.href || "",
        title: document.title || "",
        text: document.body ? (document.body.innerText || "") : "",
        html: document.documentElement ? (document.documentElement.outerHTML || "") : ""
      })
      """
    guard let payload = try? await webView.evaluateJavaScript(script) as? [String: Any] else {
      return nil
    }
    return EphemeralRenderedPage(
      url: (payload["url"] as? String) ?? url.absoluteString,
      title: (payload["title"] as? String) ?? "",
      text: (payload["text"] as? String) ?? "",
      html: (payload["html"] as? String) ?? ""
    )
  }

  private final class NavigationWaiter: NSObject, WKNavigationDelegate {
    var continuation: CheckedContinuation<Bool, Never>?

    func complete(_ result: Bool) {
      guard let cont = continuation else { return }
      continuation = nil
      cont.resume(returning: result)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      complete(true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
      complete(false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
      complete(false)
    }
  }
}
