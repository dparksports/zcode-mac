import Foundation
import Security
import SQLite3

public enum ZCodeStoragePaths {
  public static var zcodeHome: URL {
    if let custom = ProcessInfo.processInfo.environment["ZCODE_HOME"], !custom.isEmpty {
      return URL(fileURLWithPath: custom, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zcode", isDirectory: true)
  }

  public static var settingsURL: URL {
    zcodeHome.appendingPathComponent("v2/setting.json")
  }

  public static var credentialsURL: URL {
    zcodeHome.appendingPathComponent("v2/credentials.json")
  }

  public static var tasksIndexURL: URL {
    zcodeHome.appendingPathComponent("v2/tasks-index.sqlite")
  }

  public static var cliDatabaseURL: URL {
    zcodeHome.appendingPathComponent("cli/db/db.sqlite")
  }

  public static var nativeSessionsURL: URL {
    zcodeHome.appendingPathComponent("native/sessions.sqlite")
  }

  public static var rolloutDirURL: URL {
    zcodeHome.appendingPathComponent("cli/rollout", isDirectory: true)
  }
}

/// Preserves every existing key in `~/.zcode/v2/setting.json` while reading/updating
/// Token Saver, Tool Search, and workspace preferences cleanly.
public struct ZCodeSettingsStore: Sendable {
  public let fileURL: URL

  public init(fileURL: URL = ZCodeStoragePaths.settingsURL) {
    self.fileURL = fileURL
  }

  public func load() -> ZCodeAppPreferences {
    guard let data = try? Data(contentsOf: fileURL),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      return ZCodeAppPreferences()
    }

    let tokenMode = (json["tokenOptimizationMode"] as? String)
      .flatMap(TokenOptimizationMode.init(rawValue:)) ?? .saver
    let toolSearch = (json["toolSearchMode"] as? String)
      .flatMap(ToolSearchMode.init(rawValue:)) ?? .off

    var recent: [String] = []
    if let list = json["recentProjects"] as? [String] {
      recent = list
    } else if let objList = json["recentProjects"] as? [[String: Any]] {
      recent = objList.compactMap { ($0["path"] as? String) ?? ($0["workspacePath"] as? String) }
    }

    let lastActive = (json["lastActiveWorkspace"] as? String)
      ?? ((json["lastActiveWorkspace"] as? [String: Any])?["workspacePath"] as? String)

    return ZCodeAppPreferences(
      tokenOptimizationMode: tokenMode,
      toolSearchMode: toolSearch,
      recentProjects: recent,
      lastActiveWorkspace: lastActive
    )
  }

  public func save(_ preferences: ZCodeAppPreferences) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    var merged: [String: Any] = [:]
    if let existingData = try? Data(contentsOf: fileURL),
      let existingObj = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any]
    {
      merged = existingObj
    }

    merged["tokenOptimizationMode"] = preferences.tokenOptimizationMode.rawValue
    merged["toolSearchMode"] = preferences.toolSearchMode.rawValue
    if let lastActive = preferences.lastActiveWorkspace, !lastActive.isEmpty {
      if merged["lastActiveWorkspace"] is String || merged["lastActiveWorkspace"] == nil {
        merged["lastActiveWorkspace"] = lastActive
      }
    }

    let encoded = try JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys])
    try encoded.write(to: fileURL, options: [.atomic])
  }
}

/// Safe read-only SQLite3 reader over ZCode's `~/.zcode/v2/tasks-index.sqlite`
/// and `~/.zcode/cli/db/db.sqlite` using Apple's system libsqlite3.
public struct ZCodeTaskIndexStore: Sendable {
  public let databaseURL: URL
  public let cliDatabaseURL: URL

  public init(
    databaseURL: URL = ZCodeStoragePaths.tasksIndexURL,
    cliDatabaseURL: URL = ZCodeStoragePaths.cliDatabaseURL
  ) {
    self.databaseURL = databaseURL
    self.cliDatabaseURL = cliDatabaseURL
  }

  public func loadProjects() -> [WorkspaceProject] {
    guard FileManager.default.fileExists(atPath: databaseURL.path) else { return [] }
    var db: OpaquePointer?
    guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
      if let db { sqlite3_close(db) }
      return []
    }
    defer { sqlite3_close(db) }

    let sql = """
      SELECT p.project_id, p.name, pr.root_path, p.pinned
      FROM projects p
      JOIN project_roots pr ON pr.project_id = p.project_id AND pr.is_primary = 1
      WHERE p.deleted = 0
      ORDER BY p.pinned DESC, p.position ASC, p.updated_at DESC
      LIMIT 64;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }

    var projects: [WorkspaceProject] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      let id = Self.columnText(stmt, 0) ?? UUID().uuidString
      let name = Self.columnText(stmt, 1) ?? "Workspace"
      let path = Self.columnText(stmt, 2) ?? ""
      let pinned = sqlite3_column_int(stmt, 3) != 0
      guard !path.isEmpty else { continue }
      projects.append(WorkspaceProject(id: id, name: name, rootPath: path, pinned: pinned))
    }
    return projects
  }

  public func loadTasks(workspacePath: String? = nil, limit: Int = 60) -> [TaskRecord] {
    guard FileManager.default.fileExists(atPath: databaseURL.path) else { return [] }
    var db: OpaquePointer?
    guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
      if let db { sqlite3_close(db) }
      return []
    }
    defer { sqlite3_close(db) }

    let sql: String
    if workspacePath != nil {
      sql = """
        SELECT task_id, workspace_path, COALESCE(NULLIF(title, ''), cli_title, 'Untitled Task'),
               COALESCE(task_status, cli_last_outcome, 'idle'),
               COALESCE(mode, 'build'), model, provider, pinned, archived,
               COALESCE(updated_at, created_at, 0)
        FROM tasks
        WHERE deleted = 0 AND COALESCE(cli_deleted, 0) = 0 AND workspace_path = ?
        ORDER BY pinned DESC, updated_at DESC
        LIMIT ?;
        """
    } else {
      sql = """
        SELECT task_id, workspace_path, COALESCE(NULLIF(title, ''), cli_title, 'Untitled Task'),
               COALESCE(task_status, cli_last_outcome, 'idle'),
               COALESCE(mode, 'build'), model, provider, pinned, archived,
               COALESCE(updated_at, created_at, 0)
        FROM tasks
        WHERE deleted = 0 AND COALESCE(cli_deleted, 0) = 0
        ORDER BY pinned DESC, updated_at DESC
        LIMIT ?;
        """
    }

    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }

    if let workspacePath {
      sqlite3_bind_text(stmt, 1, workspacePath, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
      sqlite3_bind_int(stmt, 2, Int32(limit))
    } else {
      sqlite3_bind_int(stmt, 1, Int32(limit))
    }

    var tasks: [TaskRecord] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      let id = Self.columnText(stmt, 0) ?? UUID().uuidString
      let path = Self.columnText(stmt, 1) ?? ""
      let title = Self.columnText(stmt, 2) ?? "Untitled Task"
      let status = Self.columnText(stmt, 3) ?? "idle"
      let mode = Self.columnText(stmt, 4) ?? "build"
      let model = Self.columnText(stmt, 5)
      let provider = Self.columnText(stmt, 6)
      let pinned = sqlite3_column_int(stmt, 7) != 0
      let archived = sqlite3_column_int(stmt, 8) != 0
      let rawTimestamp = sqlite3_column_int64(stmt, 9)
      let seconds: TimeInterval = rawTimestamp > 10_000_000_000 ? Double(rawTimestamp) / 1000.0 : Double(rawTimestamp)
      tasks.append(
        TaskRecord(
          id: id,
          workspacePath: path,
          title: title,
          status: status,
          mode: mode,
          model: model,
          provider: provider,
          pinned: pinned,
          archived: archived,
          updatedAt: Date(timeIntervalSince1970: seconds),
          source: .zcodeIndex
        )
      )
    }
    return tasks
  }

  /// Read-only loader for historical conversation messages from `~/.zcode/cli/db/db.sqlite`.
  /// Never mutates the CLI SQLite database or triggers its 76 purge/sequence triggers.
  public func loadCLISessionMessages(sessionID: String, limit: Int = 80) -> [ChatMessage] {
    guard FileManager.default.fileExists(atPath: cliDatabaseURL.path) else { return [] }
    var db: OpaquePointer?
    guard sqlite3_open_v2(cliDatabaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
      if let db { sqlite3_close(db) }
      return []
    }
    defer { sqlite3_close(db) }

    // 1. Load messages in chronological sequence
    let msgSQL = """
      SELECT id, time_created, data
      FROM message
      WHERE session_id = ?
      ORDER BY COALESCE(sequence, 0) ASC, time_created ASC, id ASC
      LIMIT ?;
      """
    var msgStmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, msgSQL, -1, &msgStmt, nil) == SQLITE_OK, let msgStmt else { return [] }
    defer { sqlite3_finalize(msgStmt) }

    sqlite3_bind_text(msgStmt, 1, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    sqlite3_bind_int(msgStmt, 2, Int32(limit))

    struct RawMsg {
      let id: String
      let role: ChatRole
      let timestamp: Date
    }
    var rawMessages: [RawMsg] = []
    while sqlite3_step(msgStmt) == SQLITE_ROW {
      guard let id = Self.columnText(msgStmt, 0) else { continue }
      let tsRaw = sqlite3_column_int64(msgStmt, 1)
      let seconds = tsRaw > 10_000_000_000 ? Double(tsRaw) / 1000.0 : Double(tsRaw)
      let dataStr = Self.columnText(msgStmt, 2) ?? "{}"
      let roleStr = ((try? JSONSerialization.jsonObject(with: Data(dataStr.utf8))) as? [String: Any])?["role"] as? String
      let role: ChatRole = roleStr == "user" ? .user : .assistant
      rawMessages.append(RawMsg(id: id, role: role, timestamp: Date(timeIntervalSince1970: seconds)))
    }
    guard !rawMessages.isEmpty else { return [] }

    // 2. Load parts for this session
    let partSQL = """
      SELECT message_id, data
      FROM part
      WHERE session_id = ?
      ORDER BY COALESCE(sequence, 0) ASC, time_created ASC, id ASC;
      """
    var partStmt: OpaquePointer?
    var partsByMessage: [String: [[String: Any]]] = [:]
    if sqlite3_prepare_v2(db, partSQL, -1, &partStmt, nil) == SQLITE_OK, let partStmt {
      defer { sqlite3_finalize(partStmt) }
      sqlite3_bind_text(partStmt, 1, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
      while sqlite3_step(partStmt) == SQLITE_ROW {
        guard let msgID = Self.columnText(partStmt, 0),
          let partStr = Self.columnText(partStmt, 1),
          let obj = (try? JSONSerialization.jsonObject(with: Data(partStr.utf8))) as? [String: Any]
        else { continue }
        partsByMessage[msgID, default: []].append(obj)
      }
    }

    var loaded: [ChatMessage] = []
    for raw in rawMessages {
      let parts = partsByMessage[raw.id] ?? []
      var textSegments: [String] = []
      var reasoningSegments: [String] = []
      var toolCalls: [ToolCallRecord] = []

      for part in parts {
        let type = part["type"] as? String
        if type == "text" {
          if (part["synthetic"] as? Bool) == true || (part["ignored"] as? Bool) == true { continue }
          if let text = part["text"] as? String, !text.isEmpty {
            textSegments.append(text)
          }
        } else if type == "reasoning" {
          if let text = part["text"] as? String, !text.isEmpty {
            reasoningSegments.append(text)
          }
        } else if type == "tool" {
          let toolName = (part["tool"] as? String) ?? "Tool"
          let state = part["state"] as? [String: Any]
          let title = (state?["title"] as? String) ?? toolName
          let output = (state?["output"] as? String) ?? (state?["error"] as? String) ?? ""
          if !output.isEmpty || !title.isEmpty {
            toolCalls.append(
              ToolCallRecord(
                toolName: toolName,
                summary: title,
                rawOutput: output,
                compactedOutput: output,
                createdAt: raw.timestamp
              )
            )
          }
        }
      }

      let combinedText = textSegments.joined(separator: "\n")
      let combinedReasoning = reasoningSegments.isEmpty ? nil : reasoningSegments.joined(separator: "\n")
      guard !combinedText.isEmpty || !toolCalls.isEmpty else { continue }
      loaded.append(
        ChatMessage(
          id: raw.id,
          role: raw.role,
          text: combinedText,
          reasoning: combinedReasoning,
          toolCalls: toolCalls,
          timestamp: raw.timestamp
        )
      )
    }
    return loaded
  }

  private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
    guard let cStr = sqlite3_column_text(stmt, index) else { return nil }
    return String(cString: cStr)
  }
}

// MARK: - Native Swift Session Store (~/.zcode/native/sessions.sqlite)

/// Dedicated SQLite WAL store owned exclusively by `ZCode Native` so native Swift conversations
/// persist cleanly across launches without mutating Electron/CLI's shared SQLite schemas.
public struct NativeSessionStore: Sendable {
  public let databaseURL: URL

  public init(databaseURL: URL = ZCodeStoragePaths.nativeSessionsURL) {
    self.databaseURL = databaseURL
  }

  public func saveSession(
    id: String,
    workspacePath: String,
    title: String,
    mode: String,
    model: String?,
    provider: String?,
    messages: [ChatMessage]
  ) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    let db = try openWritableDB()
    defer { sqlite3_close(db) }

    let persistedMessages = messages.map { msg -> ChatMessage in
      var copy = msg
      copy.isStreaming = false
      return copy
    }
    let jsonData = try JSONEncoder().encode(persistedMessages)
    let jsonString = String(data: jsonData, encoding: .utf8) ?? "[]"
    let now = Date().timeIntervalSince1970

    let sql = """
      INSERT INTO native_sessions (id, workspace_path, title, mode, model, provider, created_at, updated_at, messages_json)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        workspace_path = excluded.workspace_path,
        title = excluded.title,
        mode = excluded.mode,
        model = excluded.model,
        provider = excluded.provider,
        updated_at = excluded.updated_at,
        messages_json = excluded.messages_json;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
      throw NSError(domain: "NativeSessionStore", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to prepare session save."])
    }
    defer { sqlite3_finalize(stmt) }

    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, id, -1, transient)
    sqlite3_bind_text(stmt, 2, workspacePath, -1, transient)
    sqlite3_bind_text(stmt, 3, title, -1, transient)
    sqlite3_bind_text(stmt, 4, mode, -1, transient)
    if let model { sqlite3_bind_text(stmt, 5, model, -1, transient) } else { sqlite3_bind_null(stmt, 5) }
    if let provider { sqlite3_bind_text(stmt, 6, provider, -1, transient) } else { sqlite3_bind_null(stmt, 6) }
    sqlite3_bind_double(stmt, 7, now)
    sqlite3_bind_double(stmt, 8, now)
    sqlite3_bind_text(stmt, 9, jsonString, -1, transient)

    guard sqlite3_step(stmt) == SQLITE_DONE else {
      throw NSError(domain: "NativeSessionStore", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to execute session save."])
    }
  }

  public func loadSessions(workspacePath: String? = nil, limit: Int = 50) -> [TaskRecord] {
    guard FileManager.default.fileExists(atPath: databaseURL.path) else { return [] }
    guard let db = try? openWritableDB() else { return [] }
    defer { sqlite3_close(db) }

    let sql: String
    if workspacePath != nil {
      sql = """
        SELECT id, workspace_path, title, mode, model, provider, updated_at
        FROM native_sessions
        WHERE workspace_path = ?
        ORDER BY updated_at DESC
        LIMIT ?;
        """
    } else {
      sql = """
        SELECT id, workspace_path, title, mode, model, provider, updated_at
        FROM native_sessions
        ORDER BY updated_at DESC
        LIMIT ?;
        """
    }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }

    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    if let workspacePath {
      sqlite3_bind_text(stmt, 1, workspacePath, -1, transient)
      sqlite3_bind_int(stmt, 2, Int32(limit))
    } else {
      sqlite3_bind_int(stmt, 1, Int32(limit))
    }

    var records: [TaskRecord] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      let id = Self.columnText(stmt, 0) ?? UUID().uuidString
      let path = Self.columnText(stmt, 1) ?? ""
      let title = Self.columnText(stmt, 2) ?? "Untitled"
      let mode = Self.columnText(stmt, 3) ?? "build"
      let model = Self.columnText(stmt, 4)
      let provider = Self.columnText(stmt, 5)
      let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
      records.append(
        TaskRecord(
          id: id,
          workspacePath: path,
          title: title,
          status: "completed",
          mode: mode,
          model: model,
          provider: provider,
          pinned: false,
          archived: false,
          updatedAt: updatedAt,
          source: .native
        )
      )
    }
    return records
  }

  public func loadMessages(sessionID: String) -> [ChatMessage] {
    guard FileManager.default.fileExists(atPath: databaseURL.path) else { return [] }
    guard let db = try? openWritableDB() else { return [] }
    defer { sqlite3_close(db) }

    let sql = "SELECT messages_json FROM native_sessions WHERE id = ? LIMIT 1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }

    sqlite3_bind_text(stmt, 1, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    guard sqlite3_step(stmt) == SQLITE_ROW, let jsonStr = Self.columnText(stmt, 0),
      let data = jsonStr.data(using: .utf8),
      let messages = try? JSONDecoder().decode([ChatMessage].self, from: data)
    else {
      return []
    }
    return messages
  }

  public func deleteSession(sessionID: String) {
    guard FileManager.default.fileExists(atPath: databaseURL.path),
      let db = try? openWritableDB()
    else { return }
    defer { sqlite3_close(db) }

    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, "DELETE FROM native_sessions WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK,
      let stmt
    else { return }
    defer { sqlite3_finalize(stmt) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, sessionID, -1, transient)
    _ = sqlite3_step(stmt)
  }

  // MARK: - Native Projects Persistence

  public func upsertProject(
    id: String? = nil,
    name: String,
    rootPath: String,
    pinned: Bool = false
  ) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    let db = try openWritableDB()
    defer { sqlite3_close(db) }

    let normalizedPath = URL(fileURLWithPath: rootPath).standardizedFileURL.path
    let projectID = id ?? "native:\(normalizedPath)"
    let now = Date().timeIntervalSince1970

    let sql = """
      INSERT INTO native_projects (id, name, root_path, pinned, hidden, created_at, updated_at)
      VALUES (?, ?, ?, ?, 0, ?, ?)
      ON CONFLICT(root_path) DO UPDATE SET
        name = excluded.name,
        pinned = excluded.pinned,
        hidden = 0,
        updated_at = excluded.updated_at;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
      throw NSError(domain: "NativeSessionStore", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to prepare project upsert."])
    }
    defer { sqlite3_finalize(stmt) }

    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, projectID, -1, transient)
    sqlite3_bind_text(stmt, 2, name, -1, transient)
    sqlite3_bind_text(stmt, 3, normalizedPath, -1, transient)
    sqlite3_bind_int(stmt, 4, pinned ? 1 : 0)
    sqlite3_bind_double(stmt, 5, now)
    sqlite3_bind_double(stmt, 6, now)

    guard sqlite3_step(stmt) == SQLITE_DONE else {
      throw NSError(domain: "NativeSessionStore", code: 5, userInfo: [NSLocalizedDescriptionKey: "Failed to execute project upsert."])
    }
  }

  public func loadProjects() -> [WorkspaceProject] {
    guard FileManager.default.fileExists(atPath: databaseURL.path) else { return [] }
    guard let db = try? openWritableDB() else { return [] }
    defer { sqlite3_close(db) }

    let sql = """
      SELECT id, name, root_path, pinned
      FROM native_projects
      WHERE hidden = 0
      ORDER BY pinned DESC, updated_at DESC;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }

    var projects: [WorkspaceProject] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      let id = Self.columnText(stmt, 0) ?? UUID().uuidString
      let name = Self.columnText(stmt, 1) ?? "Project"
      let path = Self.columnText(stmt, 2) ?? ""
      let pinned = sqlite3_column_int(stmt, 3) != 0
      guard !path.isEmpty else { continue }
      projects.append(WorkspaceProject(id: id, name: name, rootPath: path, pinned: pinned))
    }
    return projects
  }

  public func loadHiddenProjectPaths() -> Set<String> {
    guard FileManager.default.fileExists(atPath: databaseURL.path) else { return [] }
    guard let db = try? openWritableDB() else { return [] }
    defer { sqlite3_close(db) }

    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT root_path FROM native_projects WHERE hidden = 1;", -1, &stmt, nil) == SQLITE_OK,
      let stmt
    else { return [] }
    defer { sqlite3_finalize(stmt) }

    var hidden = Set<String>()
    while sqlite3_step(stmt) == SQLITE_ROW {
      if let path = Self.columnText(stmt, 0), !path.isEmpty {
        hidden.insert(path)
      }
    }
    return hidden
  }

  public func setProjectPinned(rootPath: String, name: String, pinned: Bool) {
    try? upsertProject(name: name, rootPath: rootPath, pinned: pinned)
  }

  /// Marks a project as hidden from ZCode Native's sidebar without modifying files on disk or Electron's DB.
  public func removeProject(rootPath: String, name: String) {
    let fm = FileManager.default
    try? fm.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let db = try? openWritableDB() else { return }
    defer { sqlite3_close(db) }

    let normalizedPath = URL(fileURLWithPath: rootPath).standardizedFileURL.path
    let now = Date().timeIntervalSince1970
    let sql = """
      INSERT INTO native_projects (id, name, root_path, pinned, hidden, created_at, updated_at)
      VALUES (?, ?, ?, 0, 1, ?, ?)
      ON CONFLICT(root_path) DO UPDATE SET
        hidden = 1,
        pinned = 0,
        updated_at = excluded.updated_at;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }

    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, "native:\(normalizedPath)", -1, transient)
    sqlite3_bind_text(stmt, 2, name, -1, transient)
    sqlite3_bind_text(stmt, 3, normalizedPath, -1, transient)
    sqlite3_bind_double(stmt, 4, now)
    sqlite3_bind_double(stmt, 5, now)
    _ = sqlite3_step(stmt)
  }

  private func openWritableDB() throws -> OpaquePointer {
    var db: OpaquePointer?
    guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
      let db
    else {
      if let db { sqlite3_close(db) }
      throw NSError(domain: "NativeSessionStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to open native sessions database."])
    }
    let schema = """
      PRAGMA journal_mode=WAL;
      CREATE TABLE IF NOT EXISTS native_sessions (
        id TEXT PRIMARY KEY,
        workspace_path TEXT NOT NULL,
        title TEXT NOT NULL,
        mode TEXT NOT NULL,
        model TEXT,
        provider TEXT,
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL,
        messages_json TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_native_sessions_workspace_updated
        ON native_sessions(workspace_path, updated_at DESC);
      CREATE TABLE IF NOT EXISTS native_projects (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        root_path TEXT NOT NULL UNIQUE,
        pinned INTEGER NOT NULL DEFAULT 0,
        hidden INTEGER NOT NULL DEFAULT 0,
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL
      );
      """
    _ = sqlite3_exec(db, schema, nil, nil, nil)
    return db
  }

  private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
    guard let cStr = sqlite3_column_text(stmt, index) else { return nil }
    return String(cString: cStr)
  }
}

/// Native macOS Keychain storage via Security.framework (replaces @napi-rs/keyring).
public enum KeychainSecretStore {
  private static let service = "com.dparksports.zcode.mac"

  public static func save(secret: String, account: String) -> Bool {
    guard let data = secret.data(using: .utf8) else { return false }
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(query as CFDictionary)
    var insert = query
    insert[kSecValueData as String] = data
    return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
  }

  public static func load(account: String) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess, let data = result as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }

  public static func delete(account: String) {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(query as CFDictionary)
  }
}
