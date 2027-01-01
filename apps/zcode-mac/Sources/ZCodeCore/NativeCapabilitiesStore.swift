import CryptoKit
import Foundation
import SQLite3

/// Pure-Swift SQLite store + read-only capability discovery for Plugins, Automations, Memories,
/// Personalization, Skills, Subagents, MCP Servers, and Git Worktrees.
/// All writable data lives exclusively in `~/.zcode/native/sessions.sqlite` and `~/.zcode/native/`.
/// Upstream `~/.zcode/cli/` and `~/.zcode/v2/` files are accessed strictly read-only.
public struct NativeCapabilitiesStore: Sendable {
  public let databaseURL: URL
  public let nativeDirURL: URL

  public init(
    databaseURL: URL = ZCodeStoragePaths.nativeSessionsURL,
    nativeDirURL: URL = ZCodeStoragePaths.nativeSessionsURL.deletingLastPathComponent()
  ) {
    self.databaseURL = databaseURL
    self.nativeDirURL = nativeDirURL
  }

  // MARK: - Built-In App Plugins + Read-Only Discovery

  public static let nativePDFInstructions =
    "ZCode Mac has built-in pure-Swift PDF text extraction (`PDFKit`) with automatic on-device `Vision` OCR fallback for scanned/image-only PDFs (no Python, `pypdf`, `pdfplumber`, or `pdftotext` required). Always call `Read(path)` directly on `.pdf` files — passing `offset` as 1-based start page and `limit` as max pages — or run `zcode-swift pdf <file> [startPage] [maxPages]`, and cite exact page numbers."

  public static let builtInPlugins: [NativePluginItem] = [
    NativePluginItem(
      id: "builtin.pdf",
      name: "PDF",
      summary: "PDF production, native text extraction, OCR, and layout inspection skills.",
      scope: .publicCatalog,
      symbolName: "doc.richtext.fill",
      accentColorName: "red",
      instructions: nativePDFInstructions,
      tryPrompt: "Inspect the PDF files in this workspace and summarize key findings with page numbers.",
      isEnabled: true
    ),
    NativePluginItem(
      id: "builtin.presentations",
      name: "Presentations",
      summary: "PPTX presentation production, slide outlines, and visual storytelling.",
      scope: .publicCatalog,
      symbolName: "rectangle.on.rectangle.angled",
      accentColorName: "orange",
      instructions: "When creating or editing presentations, keep slides concise (max 5 bullets per slide), structure a clear narrative arc, and use python-pptx or Markdown deck outlines cleanly.",
      tryPrompt: "Draft a concise 6-slide presentation outline for this project's architecture.",
      isEnabled: true
    ),
    NativePluginItem(
      id: "builtin.spreadsheets",
      name: "Spreadsheets",
      summary: "XLSX and CSV data analysis, formula auditing, and tabular summaries.",
      scope: .publicCatalog,
      symbolName: "tablecells.fill",
      accentColorName: "green",
      instructions: "When analyzing spreadsheets or CSVs, verify column headers, check for missing/outlier values, and present clean Markdown tables with exact totals.",
      tryPrompt: "Inspect CSV or spreadsheet files in this workspace and produce a summary table.",
      isEnabled: true
    ),
    NativePluginItem(
      id: "builtin.documents",
      name: "Documents",
      summary: "DOCX and Markdown technical documentation, specs, and release notes.",
      scope: .publicCatalog,
      symbolName: "doc.text.fill",
      accentColorName: "blue",
      instructions: "When authoring technical docs or DOCX files, maintain crisp headings, scannable tables, and exact code/file citations.",
      tryPrompt: "Review the documentation in this workspace and suggest concrete improvements.",
      isEnabled: true
    ),
  ]

  public static let officialMarketplaceURL = URL(string: "https://cdn-zcode.z.ai/zcode/official-plugin/marketplace.json")!
  public static let claudeMarketplaceURL = URL(string: "https://raw.githubusercontent.com/anthropics/claude-plugins-official/main/.claude-plugin/marketplace.json")!

  public var officialMarketplaceCacheURL: URL {
    nativeDirURL.appendingPathComponent("marketplace-official-cache.json")
  }

  public var claudeMarketplaceCacheURL: URL {
    nativeDirURL.appendingPathComponent("marketplace-community-cache.json")
  }

  public static let appPluginSlugs: Set<String> = [
    "pdf", "presentations", "spreadsheets", "documents",
    "design", "image-search", "zcode-site", "zcode-guide",
    "browser-use", "skill-creator", "plugin-creator", "computer-use",
  ]

  public static let categoryDisplayOrder: [String] = [
    "App plugins",
    "Productivity",
    "Developer Tools",
    "Finance",
    "Utilities",
    "Legal",
    "3D & Games",
    "Other",
  ]

  public func loadPlugins() -> [NativePluginItem] {
    let savedStates = loadPluginEnabledStates()
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser

    // Discover already-installed local plugin folders (read-only CLI cache/data + writable native plugins)
    var installedDirBySlug: [String: URL] = [:]
    let nativePluginsDir = nativeDirURL.appendingPathComponent("plugins", isDirectory: true)
    if let entries = try? fm.contentsOfDirectory(at: nativePluginsDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
      for dir in entries where ((try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) {
        installedDirBySlug[dir.lastPathComponent.lowercased()] = dir
      }
    }
    let cliCacheOfficial = home.appendingPathComponent(".zcode/cli/plugins/cache/zcode-plugins-official")
    if let entries = try? fm.contentsOfDirectory(at: cliCacheOfficial, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
      for dir in entries where ((try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) {
        let slug = dir.lastPathComponent.lowercased()
        if installedDirBySlug[slug] == nil {
          installedDirBySlug[slug] = dir
        }
      }
    }
    let cliDataDir = home.appendingPathComponent(".zcode/cli/plugins/data")
    if let entries = try? fm.contentsOfDirectory(at: cliDataDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
      for dir in entries where ((try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) {
        let rawName = dir.lastPathComponent
        let slug = rawName.split(separator: "@").first.map { String($0).lowercased() } ?? rawName.lowercased()
        if installedDirBySlug[slug] == nil {
          installedDirBySlug[slug] = dir
        }
      }
    }

    var result: [NativePluginItem] = []
    var seenIDs = Set<String>()

    // 1. Official 82+ ZCode Marketplace (native cache first, then read-only ~/.zcode/cli/plugins/marketplaces/)
    let officialCandidates: [URL] = [
      officialMarketplaceCacheURL,
      home.appendingPathComponent(".zcode/cli/plugins/marketplaces/zcode-plugins-official/marketplace.json"),
      home.appendingPathComponent(".zcode/cli/plugins/marketplaces/zcode-plugins-official/cdn-marketplace.json"),
      home.appendingPathComponent(".zcode/cli/plugins/marketplaces/zcode-plugins-official/bundled-marketplace.json"),
    ]
    var loadedOfficial = false
    for url in officialCandidates {
      if let data = try? Data(contentsOf: url) {
        let parsed = Self.parseMarketplaceJSON(
          data,
          scope: .publicCatalog,
          marketplaceID: "zcode-plugins-official",
          installedDirs: installedDirBySlug,
          enabledStates: savedStates
        )
        if !parsed.isEmpty {
          for item in parsed where seenIDs.insert(item.id).inserted {
            result.append(item)
          }
          loadedOfficial = true
          break
        }
      }
    }

    // Fallback to the 4 built-in App plugins if no marketplace JSON is cached on disk yet
    if !loadedOfficial {
      for item in Self.builtInPlugins where seenIDs.insert(item.id).inserted {
        var copy = item
        if let enabled = savedStates[item.id] { copy.isEnabled = enabled }
        result.append(copy)
      }
    }

    // 2. Community Marketplace (anthropics/claude-plugins-official cached locally)
    let communityCandidates: [URL] = [
      claudeMarketplaceCacheURL,
      home.appendingPathComponent(".zcode/cli/plugins/marketplaces/claude-plugins-official/marketplace.json"),
    ]
    for url in communityCandidates {
      if let data = try? Data(contentsOf: url) {
        let parsed = Self.parseMarketplaceJSON(
          data,
          scope: .community,
          marketplaceID: "claude-plugins-official",
          installedDirs: installedDirBySlug,
          enabledStates: savedStates
        )
        for item in parsed where seenIDs.insert(item.id).inserted {
          result.append(item)
        }
        if !parsed.isEmpty { break }
      }
    }

    // 3. Personal / Local Plugins in ~/.zcode/native/plugins
    if let entries = try? fm.contentsOfDirectory(at: nativePluginsDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
      for dir in entries where ((try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) {
        let name = dir.lastPathComponent
        // Skip if already listed under official/community catalog
        let slug = name.lowercased()
        let alreadyCataloged = result.contains { $0.id.hasPrefix("\(slug)@") }
        let id = "personal.\(name)"
        guard !alreadyCataloged && seenIDs.insert(id).inserted else { continue }
        let instructions = Self.extractSkillInstructions(in: dir) ?? "Use plugin '\(name)' located at \(dir.path)."
        let firstLine = instructions
          .split(separator: "\n")
          .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
          .first { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("---") }
          ?? "Personal local plugin"
        result.append(
          NativePluginItem(
            id: id,
            name: name,
            summary: String(firstLine.prefix(120)),
            scope: .personal,
            category: "Personal",
            symbolName: "puzzlepiece.extension.fill",
            accentColorName: "purple",
            instructions: String(instructions.prefix(2_400)),
            tryPrompt: "Use the \(name) plugin to help with this workspace.",
            sourcePath: dir.path,
            isInstalled: true,
            isEnabled: savedStates[id] ?? true
          )
        )
      }
    }

    return result
  }

  /// Fetches live Official ZCode + Community Claude marketplace catalogs into `~/.zcode/native/` via URLSession.
  public func refreshMarketplacesOnline(session: URLSession = .shared) async -> Int {
    let fm = FileManager.default
    try? fm.createDirectory(at: nativeDirURL, withIntermediateDirectories: true)

    async let officialFetch: Bool = {
      var req = URLRequest(url: Self.officialMarketplaceURL)
      req.timeoutInterval = 15
      guard let (data, resp) = try? await session.data(for: req),
        let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
        !Self.parseMarketplaceJSON(data, scope: .publicCatalog, marketplaceID: "zcode-plugins-official", installedDirs: [:], enabledStates: [:]).isEmpty
      else { return false }
      try? data.write(to: officialMarketplaceCacheURL, options: .atomic)
      return true
    }()

    async let claudeFetch: Bool = {
      var req = URLRequest(url: Self.claudeMarketplaceURL)
      req.timeoutInterval = 15
      guard let (data, resp) = try? await session.data(for: req),
        let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
        !Self.parseMarketplaceJSON(data, scope: .community, marketplaceID: "claude-plugins-official", installedDirs: [:], enabledStates: [:]).isEmpty
      else { return false }
      try? data.write(to: claudeMarketplaceCacheURL, options: .atomic)
      return true
    }()

    _ = await (officialFetch, claudeFetch)
    return loadPlugins().count
  }

  /// Downloads, SHA-256 verifies, and extracts a marketplace plugin zip into `~/.zcode/native/plugins/<slug>/`.
  public func installPlugin(_ plugin: NativePluginItem, session: URLSession = .shared) async throws -> NativePluginItem {
    let slug = plugin.id.split(separator: "@").first.map(String.init) ?? plugin.name.lowercased()
    let destDir = nativeDirURL.appendingPathComponent("plugins/\(slug)", isDirectory: true)
    let fm = FileManager.default

    if !plugin.isInstalled, let urlStr = plugin.downloadURL, let url = URL(string: urlStr) {
      var req = URLRequest(url: url)
      req.timeoutInterval = 30
      let (data, resp) = try await session.data(for: req)
      guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
        throw NSError(domain: "NativeCapabilitiesStore", code: 10, userInfo: [NSLocalizedDescriptionKey: "Failed to download plugin archive."])
      }
      if let expectedHash = plugin.sha256?.lowercased(), !expectedHash.isEmpty {
        let actualHash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actualHash == expectedHash else {
          throw NSError(domain: "NativeCapabilitiesStore", code: 11, userInfo: [NSLocalizedDescriptionKey: "Plugin SHA-256 checksum mismatch."])
        }
      }

      let tmpZip = fm.temporaryDirectory.appendingPathComponent("zcode-plugin-\(UUID().uuidString).zip")
      try data.write(to: tmpZip, options: .atomic)
      defer { try? fm.removeItem(at: tmpZip) }

      try fm.createDirectory(at: destDir.deletingLastPathComponent(), withIntermediateDirectories: true)
      if fm.fileExists(atPath: destDir.path) { try fm.removeItem(at: destDir) }
      try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

      let unzip = Process()
      unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
      unzip.arguments = ["-xk", tmpZip.path, destDir.path]
      unzip.standardOutput = Pipe()
      unzip.standardError = Pipe()
      try unzip.run()
      unzip.waitUntilExit()
      guard unzip.terminationStatus == 0 else {
        throw NSError(domain: "NativeCapabilitiesStore", code: 12, userInfo: [NSLocalizedDescriptionKey: "Failed to extract plugin archive."])
      }
    }

    try setPluginEnabled(id: plugin.id, enabled: true)
    return loadPlugins().first { $0.id == plugin.id } ?? plugin
  }

  /// Parses ZCode official `marketplace.json` and Anthropic `claude-plugins-official` `marketplace.json`.
  public static func parseMarketplaceJSON(
    _ data: Data,
    scope: PluginScope,
    marketplaceID: String,
    installedDirs: [String: URL],
    enabledStates: [String: Bool]
  ) -> [NativePluginItem] {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let rawPlugins = root["plugins"] as? [[String: Any]]
    else { return [] }

    var items: [NativePluginItem] = []
    items.reserveCapacity(rawPlugins.count)

    for entry in rawPlugins {
      guard let rawName = entry["name"] as? String, !rawName.isEmpty else { continue }
      let slug = rawName.lowercased()
      let id = "\(slug)@\(marketplaceID)"

      let descI18n = entry["description_i18n"] as? [String: Any]
      let rawDesc = (descI18n?["en"] as? String)
        ?? (entry["description"] as? String)
        ?? "ZCode plugin"
      let version = entry["version"] as? String
      let rawCategory = (entry["category"] as? String) ?? ""
      let publisherType = (entry["publisherType"] as? String) ?? ""

      let effectiveScope: PluginScope
      if scope == .publicCatalog && publisherType.lowercased() == "community" {
        effectiveScope = .community
      } else {
        effectiveScope = scope
      }

      let category = normalizedCategory(rawCategory: rawCategory, slug: slug)
      let displayName = prettifyPluginName(rawName)
      let (symbol, color) = pluginVisualStyle(slug: slug, category: category)

      let sourceDict = entry["source"] as? [String: Any]
      let downloadURL = sourceDict?["url"] as? String
      let sha256 = sourceDict?["sha256"] as? String
      let listingDict = entry["listing"] as? [String: Any]
      let rawIconURL = (listingDict?["icon"] as? String) ?? (entry["icon"] as? String)
      let iconURL: String? = {
        guard let rawIconURL,
          let parsed = URL(string: rawIconURL),
          parsed.scheme?.lowercased() == "https"
        else { return nil }
        return rawIconURL
      }()

      let installedDir = installedDirs[slug]
      let isBuiltInApp = ["pdf", "presentations", "spreadsheets", "documents"].contains(slug)
      let isInstalled = installedDir != nil || isBuiltInApp

      let diskInstructions = installedDir.flatMap { extractSkillInstructions(in: $0) }
      let instructions: String
      if slug == "pdf" {
        instructions = Self.nativePDFInstructions
      } else {
        instructions = diskInstructions ?? "[\(displayName)] \(rawDesc)"
      }
      let defaultEnabled = isBuiltInApp || (installedDir != nil && Self.appPluginSlugs.contains(slug))

      items.append(
        NativePluginItem(
          id: id,
          name: displayName,
          summary: rawDesc,
          scope: effectiveScope,
          category: category,
          version: version,
          symbolName: symbol,
          accentColorName: color,
          instructions: String(instructions.prefix(2_400)),
          tryPrompt: "Use the \(displayName) plugin to help with this workspace.",
          sourcePath: installedDir?.path,
          iconURL: iconURL,
          downloadURL: downloadURL,
          sha256: sha256,
          isInstalled: isInstalled,
          isEnabled: enabledStates[id] ?? defaultEnabled
        )
      )
    }

    return items.sorted { lhs, rhs in
      let lOrder = categoryDisplayOrder.firstIndex(of: lhs.category) ?? 99
      let rOrder = categoryDisplayOrder.firstIndex(of: rhs.category) ?? 99
      if lOrder != rOrder { return lOrder < rOrder }
      if lhs.isInstalled != rhs.isInstalled { return lhs.isInstalled }
      return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }
  }

  private static func normalizedCategory(rawCategory: String, slug: String) -> String {
    if appPluginSlugs.contains(slug) { return "App plugins" }
    switch rawCategory.lowercased() {
    case "productivity": return "Productivity"
    case "developer-tools", "development", "devtools": return "Developer Tools"
    case "finance": return "Finance"
    case "utilities", "utility": return "Utilities"
    case "legal": return "Legal"
    case "游戏/3d", "gaming", "3d": return "3D & Games"
    default: return rawCategory.isEmpty ? "Other" : rawCategory.capitalized
    }
  }

  private static func prettifyPluginName(_ slug: String) -> String {
    switch slug.lowercased() {
    case "pdf": return "PDF"
    case "pptx": return "PPTX"
    case "docx": return "DOCX"
    case "xlsx": return "XLSX"
    case "mcp": return "MCP"
    case "zcode-guide": return "ZCode Guide"
    case "zcode-site": return "ZCode Sites"
    default:
      return slug
        .split(separator: "-")
        .map { $0.prefix(1).uppercased() + $0.dropFirst() }
        .joined(separator: " ")
    }
  }

  private static func pluginVisualStyle(slug: String, category: String) -> (symbol: String, color: String) {
    switch slug {
    case "pdf": return ("doc.richtext.fill", "red")
    case "presentations": return ("rectangle.on.rectangle.angled", "orange")
    case "spreadsheets": return ("tablecells.fill", "green")
    case "documents": return ("doc.text.fill", "blue")
    case "design": return ("paintbrush.pointed.fill", "purple")
    case "browser-use": return ("globe", "blue")
    case "image-search": return ("photo.on.rectangle.angled", "orange")
    case "zcode-site": return ("safari.fill", "indigo")
    case "skill-creator", "plugin-creator": return ("wand.and.stars", "purple")
    default: break
    }
    switch category {
    case "Productivity": return ("bolt.horizontal.circle.fill", "blue")
    case "Developer Tools": return ("hammer.fill", "indigo")
    case "Finance": return ("chart.line.uptrend.xyaxis", "green")
    case "Utilities": return ("wrench.and.screwdriver.fill", "orange")
    case "Legal": return ("text.book.closed.fill", "red")
    case "3D & Games": return ("cube.transparent.fill", "purple")
    default: return ("puzzlepiece.extension.fill", "indigo")
    }
  }

  private static func extractSkillInstructions(in directory: URL) -> String? {
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
      return nil
    }
    var collected: [String] = []
    for case let fileURL as URL in enumerator {
      let name = fileURL.lastPathComponent
      if name == "SKILL.md" || name == "README.md" {
        if let text = try? String(contentsOf: fileURL, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          collected.append(text)
          if collected.count >= 2 { break }
        }
      }
    }
    return collected.isEmpty ? nil : collected.joined(separator: "\n\n")
  }

  public func setPluginEnabled(id: String, enabled: Bool) throws {
    let db = try openWritableDB()
    defer { sqlite3_close(db) }

    let sql = """
      INSERT INTO native_plugin_states (plugin_id, is_enabled, updated_at)
      VALUES (?, ?, ?)
      ON CONFLICT(plugin_id) DO UPDATE SET
        is_enabled = excluded.is_enabled,
        updated_at = excluded.updated_at;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, id, -1, transient)
    sqlite3_bind_int(stmt, 2, enabled ? 1 : 0)
    sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
    sqlite3_step(stmt)
  }

  public func importLocalPlugin(from sourceFolder: URL) throws -> NativePluginItem {
    let fm = FileManager.default
    let pluginsDir = nativeDirURL.appendingPathComponent("plugins", isDirectory: true)
    try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
    let dest = pluginsDir.appendingPathComponent(sourceFolder.lastPathComponent, isDirectory: true)
    if fm.fileExists(atPath: dest.path) {
      try fm.removeItem(at: dest)
    }
    try fm.copyItem(at: sourceFolder, to: dest)
    let id = "\(PluginScope.personal.rawValue).\(dest.lastPathComponent)"
    try setPluginEnabled(id: id, enabled: true)
    return loadPlugins().first { $0.id == id } ?? NativePluginItem(
      id: id,
      name: dest.lastPathComponent,
      summary: "Imported personal plugin",
      scope: .personal,
      symbolName: "puzzlepiece.extension.fill",
      accentColorName: "purple",
      instructions: "Use plugin \(dest.lastPathComponent).",
      tryPrompt: "Use \(dest.lastPathComponent) on this workspace.",
      sourcePath: dest.path,
      isEnabled: true
    )
  }

  private func loadPluginEnabledStates() -> [String: Bool] {
    guard FileManager.default.fileExists(atPath: databaseURL.path),
      let db = try? openWritableDB()
    else { return [:] }
    defer { sqlite3_close(db) }

    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT plugin_id, is_enabled FROM native_plugin_states;", -1, &stmt, nil) == SQLITE_OK,
      let stmt
    else { return [:] }
    defer { sqlite3_finalize(stmt) }

    var map: [String: Bool] = [:]
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard let cID = sqlite3_column_text(stmt, 0) else { continue }
      map[String(cString: cID)] = sqlite3_column_int(stmt, 1) != 0
    }
    return map
  }

  // MARK: - Automations (CRUD in ~/.zcode/native/sessions.sqlite)

  public func loadAutomations() -> [NativeAutomation] {
    guard FileManager.default.fileExists(atPath: databaseURL.path),
      let db = try? openWritableDB()
    else { return [] }
    defer { sqlite3_close(db) }

    let sql = """
      SELECT id, name, workspace_path, prompt, schedule, is_enabled, last_run_at, last_run_status, created_at
      FROM native_automations
      ORDER BY created_at DESC;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }

    var items: [NativeAutomation] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard let cID = sqlite3_column_text(stmt, 0),
        let cName = sqlite3_column_text(stmt, 1),
        let cPath = sqlite3_column_text(stmt, 2),
        let cPrompt = sqlite3_column_text(stmt, 3),
        let cSched = sqlite3_column_text(stmt, 4)
      else { continue }
      let isEnabled = sqlite3_column_int(stmt, 5) != 0
      let lastRunAt = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
      let lastStatus = sqlite3_column_text(stmt, 7).map { String(cString: $0) }
      let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))

      items.append(
        NativeAutomation(
          id: String(cString: cID),
          name: String(cString: cName),
          workspacePath: String(cString: cPath),
          prompt: String(cString: cPrompt),
          schedule: AutomationSchedule(rawValue: String(cString: cSched)) ?? .daily,
          isEnabled: isEnabled,
          lastRunAt: lastRunAt,
          lastRunStatus: lastStatus,
          createdAt: createdAt
        )
      )
    }
    return items
  }

  public func upsertAutomation(_ item: NativeAutomation) throws {
    let db = try openWritableDB()
    defer { sqlite3_close(db) }

    let sql = """
      INSERT INTO native_automations (id, name, workspace_path, prompt, schedule, is_enabled, last_run_at, last_run_status, created_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        name = excluded.name,
        workspace_path = excluded.workspace_path,
        prompt = excluded.prompt,
        schedule = excluded.schedule,
        is_enabled = excluded.is_enabled,
        last_run_at = excluded.last_run_at,
        last_run_status = excluded.last_run_status;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, item.id, -1, transient)
    sqlite3_bind_text(stmt, 2, item.name, -1, transient)
    sqlite3_bind_text(stmt, 3, item.workspacePath, -1, transient)
    sqlite3_bind_text(stmt, 4, item.prompt, -1, transient)
    sqlite3_bind_text(stmt, 5, item.schedule.rawValue, -1, transient)
    sqlite3_bind_int(stmt, 6, item.isEnabled ? 1 : 0)
    if let last = item.lastRunAt {
      sqlite3_bind_double(stmt, 7, last.timeIntervalSince1970)
    } else {
      sqlite3_bind_null(stmt, 7)
    }
    if let status = item.lastRunStatus {
      sqlite3_bind_text(stmt, 8, status, -1, transient)
    } else {
      sqlite3_bind_null(stmt, 8)
    }
    sqlite3_bind_double(stmt, 9, item.createdAt.timeIntervalSince1970)
    sqlite3_step(stmt)
  }

  public func deleteAutomation(id: String) throws {
    let db = try openWritableDB()
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, "DELETE FROM native_automations WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK,
      let stmt
    else { return }
    defer { sqlite3_finalize(stmt) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, id, -1, transient)
    sqlite3_step(stmt)
  }

  // MARK: - Persistent Native Memories (CRUD in ~/.zcode/native/sessions.sqlite)

  public func loadMemories() -> [NativeMemoryEntry] {
    guard FileManager.default.fileExists(atPath: databaseURL.path),
      let db = try? openWritableDB()
    else { return [] }
    defer { sqlite3_close(db) }

    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(
      db,
      "SELECT id, title, content, scope, updated_at FROM native_memories ORDER BY updated_at DESC;",
      -1,
      &stmt,
      nil
    ) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }

    var items: [NativeMemoryEntry] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard let cID = sqlite3_column_text(stmt, 0),
        let cTitle = sqlite3_column_text(stmt, 1),
        let cContent = sqlite3_column_text(stmt, 2),
        let cScope = sqlite3_column_text(stmt, 3)
      else { continue }
      items.append(
        NativeMemoryEntry(
          id: String(cString: cID),
          title: String(cString: cTitle),
          content: String(cString: cContent),
          scope: String(cString: cScope),
          updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
        )
      )
    }
    return items
  }

  public func upsertMemory(_ entry: NativeMemoryEntry) throws {
    let db = try openWritableDB()
    defer { sqlite3_close(db) }
    let sql = """
      INSERT INTO native_memories (id, title, content, scope, updated_at)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        title = excluded.title,
        content = excluded.content,
        scope = excluded.scope,
        updated_at = excluded.updated_at;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, entry.id, -1, transient)
    sqlite3_bind_text(stmt, 2, entry.title, -1, transient)
    sqlite3_bind_text(stmt, 3, entry.content, -1, transient)
    sqlite3_bind_text(stmt, 4, entry.scope, -1, transient)
    sqlite3_bind_double(stmt, 5, entry.updatedAt.timeIntervalSince1970)
    sqlite3_step(stmt)
  }

  public func deleteMemory(id: String) throws {
    let db = try openWritableDB()
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, "DELETE FROM native_memories WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK,
      let stmt
    else { return }
    defer { sqlite3_finalize(stmt) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, id, -1, transient)
    sqlite3_step(stmt)
  }

  // MARK: - Personalization File (~/.zcode/native/personalization.md)

  public var personalizationFileURL: URL {
    nativeDirURL.appendingPathComponent("personalization.md")
  }

  public func loadPersonalization() -> String {
    if let native = try? String(contentsOf: personalizationFileURL, encoding: .utf8) {
      return native
    }
    let legacyAgents = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zcode/AGENTS.md")
    return (try? String(contentsOf: legacyAgents, encoding: .utf8)) ?? ""
  }

  public func savePersonalization(_ text: String) throws {
    try FileManager.default.createDirectory(at: nativeDirURL, withIntermediateDirectories: true)
    try text.write(to: personalizationFileURL, atomically: true, encoding: .utf8)
  }

  // MARK: - Read-Only Discovery (Skills, Subagents, MCP Servers, Git Worktrees)

  public static func discoverSkills(workspacePath: String) -> [DiscoveredCapabilityItem] {
    let fm = FileManager.default
    let roots = NativeSkillLibrary.roots(workspacePath: workspacePath)
    var items: [DiscoveredCapabilityItem] = []
    var seen = Set<String>()
    for root in roots {
      guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
        continue
      }
      // Plugin cache layout is <marketplace>/<plugin>/<version>/skills/<skill>/SKILL.md (depth 6);
      // never descend into a skill's own assets and prune anything unusually deep.
      while let entry = enumerator.nextObject() {
        if enumerator.level > 7 {
          enumerator.skipDescendants()
          continue
        }
        guard let url = entry as? URL, url.lastPathComponent == "SKILL.md" else { continue }
        enumerator.skipDescendants()
        let name = url.deletingLastPathComponent().lastPathComponent
        guard !seen.contains(url.path) else { continue }
        seen.insert(url.path)
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let summary = text
          .split(separator: "\n")
          .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
          .first { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("---") }
          ?? "Workspace or plugin skill"
        items.append(DiscoveredCapabilityItem(id: url.path, name: name, detail: String(summary.prefix(120)), sourcePath: url.path))
      }
    }
    return items.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  public static func discoverSubagents() -> [DiscoveredCapabilityItem] {
    loadSubagentProfiles(includeBuiltIns: false).map { profile in
      DiscoveredCapabilityItem(
        id: profile.sourcePath ?? profile.id,
        name: profile.name,
        detail: String(profile.description.prefix(120)),
        sourcePath: profile.sourcePath ?? ""
      )
    }
  }

  /// Parses a subagent profile Markdown file with optional YAML frontmatter (`name`, `description`, `model`, `tools`).
  public static func parseSubagentProfile(url: URL) -> SubagentProfile? {
    guard url.pathExtension == "md" else { return nil }
    guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    let fallbackName = url.deletingPathExtension().lastPathComponent

    var name = fallbackName
    var description = "Subagent profile"
    var model: String?
    var allowedTools: [String]?
    var body = raw.trimmingCharacters(in: .whitespacesAndNewlines)

    if body.hasPrefix("---") {
      let afterOpen = body.dropFirst(3)
      if let closeRange = afterOpen.range(of: "\n---") {
        let header = String(afterOpen[..<closeRange.lowerBound])
        body = String(afterOpen[closeRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        for line in header.split(separator: "\n") {
          guard let colon = line.firstIndex(of: ":") else { continue }
          let key = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
          var val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
          if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
            val = String(val.dropFirst().dropLast())
          }
          switch key {
          case "name":
            if !val.isEmpty { name = val }
          case "description":
            if !val.isEmpty { description = val }
          case "model":
            if !val.isEmpty && val.lowercased() != "inherit" { model = val }
          case "tools":
            let cleaned = val.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            let list = cleaned.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !list.isEmpty { allowedTools = list }
          default:
            break
          }
        }
      }
    } else if let firstLine = body.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: { !$0.isEmpty }) {
      description = String(firstLine.prefix(120))
    }

    return SubagentProfile(
      name: name,
      description: description,
      systemPrompt: body.isEmpty ? description : body,
      model: model,
      allowedTools: allowedTools,
      sourcePath: url.path
    )
  }

  /// Loads built-in subagent profiles merged with user-defined profiles from `~/.zcode/cli/agents`.
  public static func loadSubagentProfiles(
    agentsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zcode/cli/agents"),
    includeBuiltIns: Bool = true
  ) -> [SubagentProfile] {
    var byID: [String: SubagentProfile] = [:]
    if includeBuiltIns {
      for profile in SubagentProfile.builtInProfiles {
        byID[profile.id] = profile
      }
    }
    let fm = FileManager.default
    if let entries = try? fm.contentsOfDirectory(at: agentsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
      for url in entries where url.pathExtension == "md" {
        if let parsed = parseSubagentProfile(url: url) {
          byID[parsed.id] = parsed
        }
      }
    }
    return byID.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  public static func resolveSubagentProfile(
    named requested: String?,
    profiles: [SubagentProfile]? = nil
  ) -> SubagentProfile {
    let available = profiles ?? loadSubagentProfiles()
    if let requested = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !requested.isEmpty {
      let key = requested.lowercased()
      if let match = available.first(where: { $0.id == key || $0.name.lowercased() == key }) {
        return match
      }
    }
    return available.first(where: { $0.id == "general-purpose" }) ?? SubagentProfile.builtInProfiles[2]
  }

  public static func discoverMCPServers() -> [DiscoveredCapabilityItem] {
    guard let data = try? Data(contentsOf: ZCodeStoragePaths.settingsURL),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let servers = (json["mcpServers"] as? [String: Any]) ?? (json["mcp_servers"] as? [String: Any])
    else {
      return []
    }
    return servers.keys.sorted().map { key in
      let entry = servers[key] as? [String: Any]
      let cmd = (entry?["command"] as? String) ?? (entry?["url"] as? String) ?? "Configured in setting.json"
      return DiscoveredCapabilityItem(
        id: "mcp.\(key)",
        name: key,
        detail: cmd,
        sourcePath: ZCodeStoragePaths.settingsURL.path
      )
    }
  }

  public static func listGitWorktrees(workspacePath: String) -> [GitWorktreeInfo] {
    guard !workspacePath.isEmpty, FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else { return [] }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", workspacePath, "worktree", "list", "--porcelain"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = Pipe()
    do {
      try process.run()
    } catch {
      return []
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return [] }

    var results: [GitWorktreeInfo] = []
    var currentPath: String?
    var currentHead = ""
    var currentBranch = "detached"

    func flush() {
      if let p = currentPath {
        results.append(GitWorktreeInfo(path: p, branch: currentBranch, headCommit: String(currentHead.prefix(8))))
      }
      currentPath = nil
      currentHead = ""
      currentBranch = "detached"
    }

    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
      let s = String(line).trimmingCharacters(in: .whitespaces)
      if s.isEmpty {
        flush()
      } else if s.hasPrefix("worktree ") {
        currentPath = String(s.dropFirst("worktree ".count))
      } else if s.hasPrefix("HEAD ") {
        currentHead = String(s.dropFirst("HEAD ".count))
      } else if s.hasPrefix("branch ") {
        let raw = String(s.dropFirst("branch ".count))
        currentBranch = raw.replacingOccurrences(of: "refs/heads/", with: "")
      }
    }
    flush()
    return results
  }

  // MARK: - SQLite Bootstrap

  private func openWritableDB() throws -> OpaquePointer {
    try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    var db: OpaquePointer?
    guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
      let db
    else {
      throw NSError(domain: "NativeCapabilitiesStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to open native database."])
    }
    sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
    let schema = """
      CREATE TABLE IF NOT EXISTS native_plugin_states (
        plugin_id TEXT PRIMARY KEY,
        is_enabled INTEGER NOT NULL,
        updated_at REAL NOT NULL
      );
      CREATE TABLE IF NOT EXISTS native_automations (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        workspace_path TEXT NOT NULL,
        prompt TEXT NOT NULL,
        schedule TEXT NOT NULL,
        is_enabled INTEGER NOT NULL,
        last_run_at REAL,
        last_run_status TEXT,
        created_at REAL NOT NULL
      );
      CREATE TABLE IF NOT EXISTS native_memories (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        content TEXT NOT NULL,
        scope TEXT NOT NULL,
        updated_at REAL NOT NULL
      );
      """
    sqlite3_exec(db, schema, nil, nil, nil)
    return db
  }
}
