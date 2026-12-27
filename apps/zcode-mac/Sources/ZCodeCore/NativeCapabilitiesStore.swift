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

  public static let builtInPlugins: [NativePluginItem] = [
    NativePluginItem(
      id: "builtin.pdf",
      name: "PDF",
      summary: "PDF production, extraction, and layout inspection skills.",
      scope: .publicCatalog,
      symbolName: "doc.richtext.fill",
      accentColorName: "red",
      instructions: "When working with PDF files, prefer structured text extraction (python pypdf/pdfplumber or macOS mdls/pdftotext) and cite exact page numbers.",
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

  public func loadPlugins() -> [NativePluginItem] {
    let savedStates = loadPluginEnabledStates()
    var result: [NativePluginItem] = Self.builtInPlugins.map { item in
      var copy = item
      if let enabled = savedStates[item.id] {
        copy.isEnabled = enabled
      }
      return copy
    }

    // Read-only scan of ~/.zcode/cli/plugins and writable ~/.zcode/native/plugins
    let home = FileManager.default.homeDirectoryForCurrentUser
    let scanRoots: [(url: URL, scope: PluginScope)] = [
      (home.appendingPathComponent(".zcode/cli/plugins/data"), .community),
      (nativeDirURL.appendingPathComponent("plugins"), .personal),
    ]

    var seenIDs = Set(result.map(\.id))
    let fm = FileManager.default
    for (root, scope) in scanRoots {
      guard let entries = try? fm.contentsOfDirectory(
        at: root,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
      ) else { continue }
      for dir in entries {
        let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        guard isDir else { continue }
        let name = dir.lastPathComponent
        let id = "\(scope.rawValue).\(name)"
        guard !seenIDs.contains(id) else { continue }
        seenIDs.insert(id)

        let skillFile = dir.appendingPathComponent("SKILL.md")
        let readmeFile = dir.appendingPathComponent("README.md")
        let instructions = (try? String(contentsOf: skillFile, encoding: .utf8))
          ?? (try? String(contentsOf: readmeFile, encoding: .utf8))
          ?? "Use plugin '\(name)' located at \(dir.path)."
        let firstLine = instructions
          .split(separator: "\n")
          .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
          .first { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("---") }
          ?? "Local plugin from \(dir.lastPathComponent)"

        result.append(
          NativePluginItem(
            id: id,
            name: name,
            summary: String(firstLine.prefix(110)),
            scope: scope,
            symbolName: scope == .personal ? "puzzlepiece.extension.fill" : "shippingbox.fill",
            accentColorName: scope == .personal ? "purple" : "indigo",
            instructions: String(instructions.prefix(2_000)),
            tryPrompt: "Use the \(name) plugin to help with this workspace.",
            sourcePath: dir.path,
            isEnabled: savedStates[id] ?? (scope == .personal)
          )
        )
      }
    }

    return result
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
    let home = fm.homeDirectoryForCurrentUser
    let roots = [
      URL(fileURLWithPath: workspacePath).appendingPathComponent(".agents/skills"),
      home.appendingPathComponent(".zcode/cli/plugins/data"),
      ZCodeStoragePaths.nativeSessionsURL.deletingLastPathComponent().appendingPathComponent("plugins"),
    ]
    var items: [DiscoveredCapabilityItem] = []
    var seen = Set<String>()
    for root in roots {
      guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
        continue
      }
      for case let url as URL in enumerator where url.lastPathComponent == "SKILL.md" {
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
    let fm = FileManager.default
    let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".zcode/cli/agents")
    guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
      return []
    }
    return entries.compactMap { url in
      guard url.pathExtension == "md" || url.pathExtension == "json" else { return nil }
      let name = url.deletingPathExtension().lastPathComponent
      let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
      let detail = text
        .split(separator: "\n")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty && !$0.hasPrefix("---") }
        ?? "Subagent profile"
      return DiscoveredCapabilityItem(id: url.path, name: name, detail: String(detail.prefix(120)), sourcePath: url.path)
    }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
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
