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

  public static var tasksIndexURL: URL {
    zcodeHome.appendingPathComponent("v2/tasks-index.sqlite")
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
      .flatMap(TokenOptimizationMode.init(rawValue:)) ?? .standard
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

/// Safe read-only SQLite3 reader over ZCode's `~/.zcode/v2/tasks-index.sqlite` using Apple's system libsqlite3.
public struct ZCodeTaskIndexStore: Sendable {
  public let databaseURL: URL

  public init(databaseURL: URL = ZCodeStoragePaths.tasksIndexURL) {
    self.databaseURL = databaseURL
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
          updatedAt: Date(timeIntervalSince1970: seconds)
        )
      )
    }
    return tasks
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
