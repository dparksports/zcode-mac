import CryptoKit
import Foundation
import os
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

  public static var nativeVaultURL: URL {
    zcodeHome.appendingPathComponent("native/vault.enc")
  }

  public static var nativeVaultKeyURL: URL {
    zcodeHome.appendingPathComponent("native/vault.key")
  }

  public static var nativeUIStateURL: URL {
    zcodeHome.appendingPathComponent("native/ui-state.json")
  }

  public static var rolloutDirURL: URL {
    zcodeHome.appendingPathComponent("cli/rollout", isDirectory: true)
  }

  /// Default workspace folder used by ZCode for unassigned ("Tasks") conversations not bound to a project.
  public static var defaultWorkspaceURL: URL {
    zcodeHome.appendingPathComponent("workspace/default", isDirectory: true)
  }
}

/// Pure helpers for grouping tasks matching upstream `project-sidebar/view.ts` (`projectId: null` semantics).
public enum ZCodeTaskGrouping {
  public static func unassignedTasks(
    from tasksByWorkspace: [String: [TaskRecord]],
    registeredProjectPaths: Set<String>,
    filter: String = ""
  ) -> [TaskRecord] {
    let normalizedProjects = Set(
      registeredProjectPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
    )
    let query = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

    var collected: [TaskRecord] = []
    for (workspacePath, taskList) in tasksByWorkspace {
      let std = URL(fileURLWithPath: workspacePath).standardizedFileURL.path
      guard !normalizedProjects.contains(std) else { continue }
      for task in taskList where !task.archived {
        if query.isEmpty || task.title.lowercased().contains(query) {
          collected.append(task)
        }
      }
    }

    return collected.sorted { a, b in
      if a.pinned != b.pinned { return a.pinned }
      return a.updatedAt > b.updatedAt
    }
  }
}

/// `UserDefaults` keys owned by ZCode Mac. They deliberately do not live in ZCode's
/// `~/.zcode/v2/setting.json`: ZCode Electron rewrites that file wholesale, so a read-merge-write from
/// here could clobber a concurrent upstream change, and `tokenOptimizationMode` is not a ZCode key at all.
public enum ZCodeMacPreferenceKey {
  public static let tokenOptimizationMode = "zcode.mac.prefs.tokenOptimizationMode"
  public static let toolSearchMode = "zcode.mac.prefs.toolSearchMode"
  public static let lastActiveWorkspace = "zcode.mac.prefs.lastActiveWorkspace"
}

/// Reads upstream preferences from `~/.zcode/v2/setting.json` **read-only** and persists ZCode Mac's own
/// Token Saver / Tool Search / last-workspace choices in `UserDefaults` (thread-safe, but not `Sendable`-annotated).
public struct ZCodeSettingsStore: @unchecked Sendable {
  public let fileURL: URL
  public let defaults: UserDefaults

  public init(
    fileURL: URL = ZCodeStoragePaths.settingsURL,
    defaults: UserDefaults = ZCodeSettingsStore.standardDefaults
  ) {
    self.fileURL = fileURL
    self.defaults = defaults
  }

  /// Same domain as the rest of ZCode Mac's local config (app bundle and `zcode-swift` alike).
  public static var standardDefaults: UserDefaults {
    if Bundle.main.bundleIdentifier == "com.dparksports.zcode.mac" {
      return .standard
    }
    return UserDefaults(suiteName: "com.dparksports.zcode.mac") ?? .standard
  }

  /// Mac-owned keys come from `defaults`; upstream keys are read-only defaults when no Mac value exists yet.
  /// A legacy `tokenOptimizationMode` left in `setting.json` by older builds is read once and never written back.
  public func load() -> ZCodeAppPreferences {
    let json = (try? Data(contentsOf: fileURL))
      .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]

    let tokenMode = defaults.string(forKey: ZCodeMacPreferenceKey.tokenOptimizationMode)
      .flatMap(TokenOptimizationMode.init(rawValue:))
      ?? (json["tokenOptimizationMode"] as? String).flatMap(TokenOptimizationMode.init(rawValue:))
      ?? .standard
    let toolSearch = defaults.string(forKey: ZCodeMacPreferenceKey.toolSearchMode)
      .flatMap(ToolSearchMode.init(rawValue:))
      ?? (json["toolSearchMode"] as? String).flatMap(ToolSearchMode.init(rawValue:))
      ?? .off

    var recent: [String] = []
    if let list = json["recentProjects"] as? [String] {
      recent = list
    } else if let objList = json["recentProjects"] as? [[String: Any]] {
      recent = objList.compactMap { ($0["path"] as? String) ?? ($0["workspacePath"] as? String) }
    }

    let upstreamLastActive = (json["lastActiveWorkspace"] as? String)
      ?? ((json["lastActiveWorkspace"] as? [String: Any])?["workspacePath"] as? String)
    let lastActive = defaults.string(forKey: ZCodeMacPreferenceKey.lastActiveWorkspace)
      .flatMap { $0.isEmpty ? nil : $0 } ?? upstreamLastActive

    return ZCodeAppPreferences(
      tokenOptimizationMode: tokenMode,
      toolSearchMode: toolSearch,
      recentProjects: recent,
      lastActiveWorkspace: lastActive
    )
  }

  /// Persists only ZCode Mac's own keys; `setting.json` is never written.
  /// `recentProjects` is upstream-owned and stays runtime-only.
  public func save(_ preferences: ZCodeAppPreferences) {
    defaults.set(preferences.tokenOptimizationMode.rawValue, forKey: ZCodeMacPreferenceKey.tokenOptimizationMode)
    defaults.set(preferences.toolSearchMode.rawValue, forKey: ZCodeMacPreferenceKey.toolSearchMode)
    if let lastActive = preferences.lastActiveWorkspace, !lastActive.isEmpty {
      defaults.set(lastActive, forKey: ZCodeMacPreferenceKey.lastActiveWorkspace)
    } else {
      defaults.removeObject(forKey: ZCodeMacPreferenceKey.lastActiveWorkspace)
    }
  }
}

/// Diagnostic log for reads of ZCode-owned files. Failures here used to surface as silent empty lists.
enum ZCodeStorageLog {
  static let logger = Logger(subsystem: "com.dparksports.zcode.mac", category: "zcode-storage")

  static func error(_ message: String) {
    logger.error("\(message, privacy: .public)")
  }
}

/// Result of checking ZCode's on-disk schemas against the ones this build was verified with.
public struct ZCodeCompatibilityReport: Sendable, Equatable {
  public enum Issue: Sendable, Equatable {
    /// ZCode applied a migration this build has never seen; readers may return incomplete data.
    case newerMigration(database: String, id: String)
    case unreadable(database: String, detail: String)
  }

  public var issues: [Issue] = []
  public var tasksIndexMigrations: [String] = []
  public var cliMigrations: [String] = []

  public init(
    issues: [Issue] = [],
    tasksIndexMigrations: [String] = [],
    cliMigrations: [String] = []
  ) {
    self.issues = issues
    self.tasksIndexMigrations = tasksIndexMigrations
    self.cliMigrations = cliMigrations
  }

  public var newerZCodeMigrations: [Issue] {
    issues.filter {
      if case .newerMigration = $0 { return true }
      return false
    }
  }

  /// One-line user-facing banner text, or nil when nothing is wrong.
  public var notice: String? {
    let newer = newerZCodeMigrations
    if !newer.isEmpty {
      let ids = Set(newer.compactMap { issue -> String? in
        if case .newerMigration(_, let id) = issue { return id }
        return nil
      }).sorted()
      return "ZCode was updated (\(ids.joined(separator: ", "))). ZCode Mac may need an update to read everything."
    }
    let unreadable = issues.contains {
      if case .unreadable = $0 { return true }
      return false
    }
    if unreadable {
      return "ZCode Mac couldn't read ZCode's local data. Copy the compatibility report for details."
    }
    return nil
  }

  /// Plain-text report for bug reports. Contains versions and migration ids only — never credentials.
  public var plainText: String {
    var lines = [
      "ZCode Mac compatibility report",
      "ZCode Mac: \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")",
      "Installed ZCode: \(ZCodeClientIdentity.installedAppBundlePaths.compactMap(ZCodeClientIdentity.installedAppVersion(bundlePath:)).first ?? "not found") (verified against \(ZCodeCompatibility.verifiedZCodeVersion))",
      "",
    ]
    if issues.isEmpty {
      lines.append("Issues: none")
    } else {
      lines.append("Issues:")
      for issue in issues {
        switch issue {
        case .newerMigration(let database, let id):
          lines.append("  - newer migration in \(database): \(id)")
        case .unreadable(let database, let detail):
          lines.append("  - unreadable \(database): \(detail)")
        }
      }
    }
    lines.append("tasks-index migrations: \(tasksIndexMigrations.joined(separator: ", "))")
    lines.append("cli db migrations: \(cliMigrations.joined(separator: ", "))")
    return lines.joined(separator: "\n")
  }
}

/// Compares the migration ids ZCode recorded in its databases with the ZCode `4.2.4` set so an updated
/// ZCode produces a visible banner instead of quietly empty task lists.
public enum ZCodeCompatibility {
  public static let verifiedZCodeVersion = ZCodeClientIdentity.lastVerifiedZCodeVersion

  public static let knownTasksIndexMigrations: Set<String> = [
    "0001_adopt_task_schema", "0002_provider_selection", "0003_official_glm_selection",
    "0004_project_execution_scopes", "0005_projects", "0006_default_workspace_tasks",
    "0006_task_group_admissions", "0007_initial_workspace_order", "0007_task_permanent_deletion",
    "0008_remote_entry_deleted_cache", "0009_session_creation_commands", "0010_remote_task_ownership",
    "0010_task_worktree_root", "0011_task_unarchived_at", "0012_task_organization_revisions",
  ]

  public static let knownCLIMigrations: Set<String> = [
    "0001_base_session_store", "0002_local_setting", "0003_backfill_permission_local_setting",
    "0004_session_target", "0005_session_target_accounting", "0006_input_history_attachments",
    "0007_workflow_script_runtime", "0008_workflow_definition_scope", "0009_session_title_metadata",
    "0010_usage_observability", "0011_session_target_summary_title", "0012_session_trace_id",
    "0013_session_target_active_run_accounting", "0014_message_part_sequence",
    "0015_message_part_sequence_backfill_and_guard", "0016_session_input_ledger",
    "0017_session_input_start_now_delivery", "0018_session_input_failed_status", "0019_dwf_journal",
    "0020_provider_model_selection", "0021_official_glm_selection", "0022_backfilled_session_reasoning",
    "0023_session_soft_delete_outcome", "0024_session_database_identity", "0025_session_permanent_deletion",
    "0026_dwf_run_parent_session_index", "0027_session_owner_project_path", "0028_dwf_run_quota_resume",
  ]

  public static func check(
    tasksIndexURL: URL = ZCodeStoragePaths.tasksIndexURL,
    cliDatabaseURL: URL = ZCodeStoragePaths.cliDatabaseURL
  ) -> ZCodeCompatibilityReport {
    var report = ZCodeCompatibilityReport()

    let index = migrationIDs(
      from: tasksIndexURL, tables: ["tasks_schema_migration", "schema_migration"], database: "the task index"
    )
    report.issues += index.issues
    report.tasksIndexMigrations = index.ids.sorted()
    report.issues += index.ids.filter { !knownTasksIndexMigrations.contains($0) }
      .map { .newerMigration(database: "the task index", id: $0) }

    let cli = migrationIDs(from: cliDatabaseURL, tables: ["schema_migration"], database: "the session database")
    report.issues += cli.issues
    report.cliMigrations = cli.ids.sorted()
    report.issues += cli.ids.filter { !knownCLIMigrations.contains($0) }
      .map { .newerMigration(database: "the session database", id: $0) }
    return report
  }

  /// Reads `id` rows from each migration table (read-only). A missing database or table is not an issue;
  /// a database that exists but cannot be read is.
  private static func migrationIDs(
    from url: URL,
    tables: [String],
    database: String
  ) -> (ids: Set<String>, issues: [ZCodeCompatibilityReport.Issue]) {
    guard FileManager.default.fileExists(atPath: url.path) else { return ([], []) }
    guard let db = ZCodeTaskIndexStore.openReadOnly(url, label: "migrations") else {
      return ([], [.unreadable(database: database, detail: "open failed")])
    }
    defer { sqlite3_close(db) }

    var ids = Set<String>()
    var issues: [ZCodeCompatibilityReport.Issue] = []
    for table in tables {
      let sql = "SELECT id FROM \(table);"
      var stmt: OpaquePointer?
      guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
        // Table absent: an older ZCode that predates it.
        continue
      }
      defer { sqlite3_finalize(stmt) }
      while sqlite3_step(stmt) == SQLITE_ROW {
        if let id = ZCodeTaskIndexStore.columnText(stmt, 0) {
          ids.insert(id)
        }
      }
    }
    return (ids, issues)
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
    guard let db = Self.openReadOnly(databaseURL, label: "tasks-index") else { return [] }
    defer { sqlite3_close(db) }

    // ZCode 4.1+ indexes projects for every configured host; only the local host's paths exist on this machine.
    var sql = """
      SELECT p.project_id, p.name, pr.root_path, p.pinned
      FROM projects p
      JOIN project_roots pr ON pr.project_id = p.project_id AND pr.is_primary = 1
      WHERE p.deleted = 0
      """
    var localHostIDs: [String]? = nil
    if Self.columns(db, table: "projects").contains("host_id") {
      let ids = Self.localHostIDs(db) ?? []
      localHostIDs = ids
      sql += " AND p.host_id IN (\(Self.placeholders(ids.count)))"
    }
    // Multi-line literals drop their trailing newline, so the tail is joined explicitly.
    sql += "\nORDER BY p.pinned DESC, p.position ASC, p.updated_at DESC\nLIMIT 64;"
    guard let stmt = Self.prepare(db, sql, label: "projects") else { return [] }
    defer { sqlite3_finalize(stmt) }
    if let localHostIDs {
      Self.bindTexts(stmt, localHostIDs, startingAt: 1)
    }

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
    guard let db = Self.openReadOnly(databaseURL, label: "tasks-index") else { return [] }
    defer { sqlite3_close(db) }

    // `task_id` is only unique per host, so rows from other hosts must never be mistaken for local ones.
    var localHostIDs: [String]? = nil
    if Self.columns(db, table: "tasks").contains("host_id") {
      localHostIDs = Self.localHostIDs(db) ?? []
    }
    // Legacy rows that predate multi-host support carry no host and live on this machine.
    let hostClause = localHostIDs.map { " AND (host_id IS NULL OR host_id IN (\(Self.placeholders($0.count))))" } ?? ""

    let sql: String
    if workspacePath != nil {
      sql = """
        SELECT task_id, workspace_path, COALESCE(NULLIF(title, ''), cli_title, 'Untitled Task'),
               COALESCE(task_status, cli_last_outcome, 'idle'),
               COALESCE(mode, 'build'), model, provider, pinned, archived,
               COALESCE(updated_at, created_at, 0)
        FROM tasks
        WHERE deleted = 0 AND COALESCE(cli_deleted, 0) = 0 AND workspace_path = ?\(hostClause)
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
        WHERE deleted = 0 AND COALESCE(cli_deleted, 0) = 0\(hostClause)
        ORDER BY pinned DESC, updated_at DESC
        LIMIT ?;
        """
    }

    guard let stmt = Self.prepare(db, sql, label: "tasks") else { return [] }
    defer { sqlite3_finalize(stmt) }

    var nextParameter: Int32 = 1
    if let workspacePath {
      sqlite3_bind_text(stmt, nextParameter, workspacePath, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
      nextParameter += 1
    }
    if let localHostIDs {
      Self.bindTexts(stmt, localHostIDs, startingAt: nextParameter)
      nextParameter += Int32(localHostIDs.count)
    }
    sqlite3_bind_int(stmt, nextParameter, Int32(limit))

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

  /// Default number of most-recent CLI messages loaded per session.
  public static let cliHistoryMessageLimit = 80

  /// Read-only loader for historical conversation messages from `~/.zcode/cli/db/db.sqlite`.
  /// Never mutates the CLI SQLite database or triggers its 76 purge/sequence triggers.
  /// Retains the newest `limit` messages (ZCode 4.2.x sessions routinely exceed this) and returns them chronologically.
  public func loadCLISessionMessages(sessionID: String, limit: Int = ZCodeTaskIndexStore.cliHistoryMessageLimit) -> [ChatMessage] {
    guard FileManager.default.fileExists(atPath: cliDatabaseURL.path) else { return [] }
    guard let db = Self.openReadOnly(cliDatabaseURL, label: "session-db") else { return [] }
    defer { sqlite3_close(db) }

    // 1. Select the newest `limit` messages, then restore chronological order below.
    let msgSQL = """
      SELECT id, time_created, data
      FROM message
      WHERE session_id = ?
      ORDER BY COALESCE(sequence, 0) DESC, time_created DESC, id DESC
      LIMIT ?;
      """
    guard let msgStmt = Self.prepare(db, msgSQL, label: "history messages") else { return [] }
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
    rawMessages.reverse()

    // 2. Load parts only for the retained messages (same newest-window subquery), in per-message order.
    let partSQL = """
      SELECT message_id, data
      FROM part
      WHERE session_id = ? AND message_id IN (
        SELECT id FROM message
        WHERE session_id = ?
        ORDER BY COALESCE(sequence, 0) DESC, time_created DESC, id DESC
        LIMIT ?
      )
      ORDER BY COALESCE(sequence, 0) ASC, time_created ASC, id ASC;
      """
    var partsByMessage: [String: [[String: Any]]] = [:]
    if let partStmt = Self.prepare(db, partSQL, label: "history parts") {
      defer { sqlite3_finalize(partStmt) }
      sqlite3_bind_text(partStmt, 1, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
      sqlite3_bind_text(partStmt, 2, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
      sqlite3_bind_int(partStmt, 3, Int32(limit))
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
      var attachments: [ChatAttachment] = []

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
        } else if type == "file" {
          if let attachment = ChatAttachment(filePart: part) {
            attachments.append(attachment)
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
      guard !combinedText.isEmpty || !toolCalls.isEmpty || !attachments.isEmpty else { continue }
      loaded.append(
        ChatMessage(
          id: raw.id,
          role: raw.role,
          text: combinedText,
          reasoning: combinedReasoning,
          toolCalls: toolCalls,
          timestamp: raw.timestamp,
          attachments: attachments
        )
      )
    }
    return loaded
  }

  /// Opens a ZCode-owned database read-only, logging the failure instead of failing silently.
  static func openReadOnly(_ url: URL, label: String) -> OpaquePointer? {
    var db: OpaquePointer?
    let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
    guard rc == SQLITE_OK, let db else {
      ZCodeStorageLog.error("open \(label) failed (rc=\(rc)): \(url.lastPathComponent)")
      if let db { sqlite3_close(db) }
      return nil
    }
    return db
  }

  /// Prepares a statement, logging `sqlite3_errmsg` (e.g. a column renamed by a newer ZCode) on failure.
  static func prepare(_ db: OpaquePointer, _ sql: String, label: String) -> OpaquePointer? {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
      ZCodeStorageLog.error("query \(label) failed: \(String(cString: sqlite3_errmsg(db)))")
      return nil
    }
    return stmt
  }

  static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
    guard let cStr = sqlite3_column_text(stmt, index) else { return nil }
    return String(cString: cStr)
  }

  /// Column names of `table` (empty when the table is absent), so readers adapt to older ZCode layouts.
  static func columns(_ db: OpaquePointer, table: String) -> Set<String> {
    guard let stmt = prepare(db, "PRAGMA table_info(\"\(table)\");", label: "columns \(table)") else { return [] }
    defer { sqlite3_finalize(stmt) }
    var names = Set<String>()
    while sqlite3_step(stmt) == SQLITE_ROW {
      if let name = columnText(stmt, 1) {
        names.insert(name)
      }
    }
    return names
  }

  /// `host_id`s of ZCode's local host; nil when the database predates multi-host support.
  static func localHostIDs(_ db: OpaquePointer) -> [String]? {
    let hostColumns = columns(db, table: "hosts")
    guard hostColumns.contains("host_id"), hostColumns.contains("kind") else { return nil }
    guard let stmt = prepare(db, "SELECT host_id FROM hosts WHERE kind = 'local';", label: "local hosts") else { return [] }
    defer { sqlite3_finalize(stmt) }
    var ids: [String] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      if let id = columnText(stmt, 0), !id.isEmpty {
        ids.append(id)
      }
    }
    return ids
  }

  static func placeholders(_ count: Int) -> String {
    Array(repeating: "?", count: max(count, 0)).joined(separator: ",")
  }

  static func bindTexts(_ stmt: OpaquePointer, _ values: [String], startingAt start: Int32) {
    for (offset, value) in values.enumerated() {
      sqlite3_bind_text(stmt, start + Int32(offset), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
  }

  /// Total number of CLI messages stored for a session (0 when the database or session is unavailable),
  /// so callers can tell when `loadCLISessionMessages` retained only the newest window.
  public func cliSessionMessageCount(sessionID: String) -> Int {
    guard FileManager.default.fileExists(atPath: cliDatabaseURL.path) else { return 0 }
    guard let db = Self.openReadOnly(cliDatabaseURL, label: "session-db") else { return 0 }
    defer { sqlite3_close(db) }

    guard let stmt = Self.prepare(db, "SELECT count(*) FROM message WHERE session_id = ?;", label: "history count") else {
      return 0
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
    return Int(sqlite3_column_int64(stmt, 0))
  }
}

// MARK: - Native Swift Session Store (~/.zcode/native/sessions.sqlite)

/// Dedicated SQLite WAL store owned exclusively by `ZCode Mac` so native Swift conversations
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

    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for sql in [
      "DELETE FROM native_subagents WHERE parent_session_id = ?;",
      "DELETE FROM native_sessions WHERE id = ?;",
    ] {
      var stmt: OpaquePointer?
      guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { continue }
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_text(stmt, 1, sessionID, -1, transient)
      _ = sqlite3_step(stmt)
    }
  }

  // MARK: - Native Subagents Persistence

  public func saveSubagent(_ record: SubagentRunRecord, messages: [ChatMessage] = []) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    let db = try openWritableDB()
    defer { sqlite3_close(db) }

    let encoder = JSONEncoder()
    let toolCallsJSON = String(data: (try? encoder.encode(record.toolCalls)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
    let persistedMessages = messages.map { msg -> ChatMessage in
      var copy = msg
      copy.isStreaming = false
      return copy
    }
    let messagesJSON = String(data: (try? encoder.encode(persistedMessages)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"

    let sql = """
      INSERT INTO native_subagents (
        id, parent_session_id, workspace_path, subagent_type, title, prompt,
        model, status, summary, error_message, is_read_only, started_at, ended_at,
        tool_calls_json, messages_json
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        status = excluded.status,
        summary = excluded.summary,
        error_message = excluded.error_message,
        ended_at = excluded.ended_at,
        tool_calls_json = excluded.tool_calls_json,
        messages_json = CASE
          WHEN excluded.messages_json = '[]' THEN native_subagents.messages_json
          ELSE excluded.messages_json
        END;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
      throw NSError(domain: "NativeSessionStore", code: 5, userInfo: [NSLocalizedDescriptionKey: "Failed to prepare subagent save."])
    }
    defer { sqlite3_finalize(stmt) }

    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, record.id, -1, transient)
    sqlite3_bind_text(stmt, 2, record.parentSessionID, -1, transient)
    sqlite3_bind_text(stmt, 3, record.workspacePath, -1, transient)
    sqlite3_bind_text(stmt, 4, record.subagentType, -1, transient)
    sqlite3_bind_text(stmt, 5, record.title, -1, transient)
    sqlite3_bind_text(stmt, 6, record.prompt, -1, transient)
    sqlite3_bind_text(stmt, 7, record.model, -1, transient)
    sqlite3_bind_text(stmt, 8, record.status.rawValue, -1, transient)
    if let summary = record.summary { sqlite3_bind_text(stmt, 9, summary, -1, transient) } else { sqlite3_bind_null(stmt, 9) }
    if let err = record.errorMessage { sqlite3_bind_text(stmt, 10, err, -1, transient) } else { sqlite3_bind_null(stmt, 10) }
    sqlite3_bind_int(stmt, 11, record.isReadOnly ? 1 : 0)
    sqlite3_bind_double(stmt, 12, record.startedAt.timeIntervalSince1970)
    if let ended = record.endedAt { sqlite3_bind_double(stmt, 13, ended.timeIntervalSince1970) } else { sqlite3_bind_null(stmt, 13) }
    sqlite3_bind_text(stmt, 14, toolCallsJSON, -1, transient)
    sqlite3_bind_text(stmt, 15, messagesJSON, -1, transient)

    guard sqlite3_step(stmt) == SQLITE_DONE else {
      throw NSError(domain: "NativeSessionStore", code: 6, userInfo: [NSLocalizedDescriptionKey: "Failed to execute subagent save."])
    }
  }

  public func loadSubagents(parentSessionID: String) -> [SubagentRunRecord] {
    guard FileManager.default.fileExists(atPath: databaseURL.path),
      let db = try? openWritableDB()
    else { return [] }
    defer { sqlite3_close(db) }

    let sql = """
      SELECT id, parent_session_id, workspace_path, subagent_type, title, prompt,
             model, status, summary, error_message, is_read_only, started_at, ended_at,
             tool_calls_json
      FROM native_subagents
      WHERE parent_session_id = ?
      ORDER BY started_at ASC;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }

    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, parentSessionID, -1, transient)

    let decoder = JSONDecoder()
    var results: [SubagentRunRecord] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard let id = Self.columnText(stmt, 0),
        let parentID = Self.columnText(stmt, 1),
        let workspace = Self.columnText(stmt, 2),
        let subagentType = Self.columnText(stmt, 3),
        let title = Self.columnText(stmt, 4),
        let prompt = Self.columnText(stmt, 5)
      else { continue }
      let model = Self.columnText(stmt, 6) ?? ""
      let statusRaw = Self.columnText(stmt, 7) ?? SubagentStatus.interrupted.rawValue
      let status = SubagentStatus(rawValue: statusRaw) ?? .interrupted
      let summary = Self.columnText(stmt, 8)
      let errorMessage = Self.columnText(stmt, 9)
      let isReadOnly = sqlite3_column_int(stmt, 10) != 0
      let startedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11))
      let endedAt: Date? = sqlite3_column_type(stmt, 12) == SQLITE_NULL
        ? nil
        : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 12))
      let toolCallsJSON = Self.columnText(stmt, 13) ?? "[]"
      let toolCalls = (try? decoder.decode([ToolCallRecord].self, from: Data(toolCallsJSON.utf8))) ?? []
      results.append(
        SubagentRunRecord(
          id: id,
          parentSessionID: parentID,
          workspacePath: workspace,
          subagentType: subagentType,
          title: title,
          prompt: prompt,
          model: model,
          status: status,
          summary: summary,
          errorMessage: errorMessage,
          isReadOnly: isReadOnly,
          startedAt: startedAt,
          endedAt: endedAt,
          toolCalls: toolCalls
        )
      )
    }
    return results
  }

  public func loadSubagentMessages(id: String) -> [ChatMessage] {
    guard FileManager.default.fileExists(atPath: databaseURL.path),
      let db = try? openWritableDB()
    else { return [] }
    defer { sqlite3_close(db) }

    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT messages_json FROM native_subagents WHERE id = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK,
      let stmt
    else { return [] }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    guard sqlite3_step(stmt) == SQLITE_ROW,
      let json = Self.columnText(stmt, 0),
      let data = json.data(using: .utf8),
      let decoded = try? JSONDecoder().decode([ChatMessage].self, from: data)
    else { return [] }
    return decoded
  }

  /// Reconciles any subagents left in `running` or `queued` state after an unexpected exit or stop
  /// to `interrupted`, preserving their persisted history so users can resume them.
  @discardableResult
  public func reconcileStaleRunningSubagents() -> Int {
    guard FileManager.default.fileExists(atPath: databaseURL.path),
      let db = try? openWritableDB()
    else { return 0 }
    defer { sqlite3_close(db) }

    let now = Date().timeIntervalSince1970
    let sql = """
      UPDATE native_subagents
      SET status = 'interrupted',
          ended_at = COALESCE(ended_at, ?),
          error_message = COALESCE(error_message, 'Interrupted before completion.')
      WHERE status IN ('running', 'queued');
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_double(stmt, 1, now)
    _ = sqlite3_step(stmt)
    return Int(sqlite3_changes(db))
  }

  // MARK: - Auto-Pilot Resume Queue (native_resume_queue)

  /// Loads resume-queue entries (all, or filtered to one status), due-first.
  public func loadResumeQueue(status: ResumeQueueStatus? = nil) -> [ResumeQueueEntry] {
    guard FileManager.default.fileExists(atPath: databaseURL.path),
      let db = try? openWritableDB()
    else { return [] }
    defer { sqlite3_close(db) }

    let base = """
      SELECT id, session_id, workspace_path, prompt, reason, status, next_attempt_at, attempt_count, model, provider, created_at, updated_at
      FROM native_resume_queue
      """
    let sql = status == nil ? base + " ORDER BY next_attempt_at ASC;" : base + " WHERE status = ? ORDER BY next_attempt_at ASC;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }
    if let status {
      sqlite3_bind_text(stmt, 1, status.rawValue, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }

    var items: [ResumeQueueEntry] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard
        let cID = sqlite3_column_text(stmt, 0),
        let cSession = sqlite3_column_text(stmt, 1),
        let cWorkspace = sqlite3_column_text(stmt, 2),
        let cPrompt = sqlite3_column_text(stmt, 3),
        let cReason = sqlite3_column_text(stmt, 4),
        let cStatus = sqlite3_column_text(stmt, 5)
      else { continue }
      items.append(
        ResumeQueueEntry(
          id: String(cString: cID),
          sessionID: String(cString: cSession),
          workspacePath: String(cString: cWorkspace),
          prompt: String(cString: cPrompt),
          reason: ResumeReason(rawValue: String(cString: cReason)) ?? .interrupted,
          status: ResumeQueueStatus(rawValue: String(cString: cStatus)) ?? .cancelled,
          nextAttemptAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6)),
          attemptCount: Int(sqlite3_column_int(stmt, 7)),
          model: Self.columnText(stmt, 8),
          provider: Self.columnText(stmt, 9),
          createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 10)),
          updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11))
        )
      )
    }
    return items
  }

  public func upsertResumeQueueEntry(_ entry: ResumeQueueEntry) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    let db = try openWritableDB()
    defer { sqlite3_close(db) }

    let sql = """
      INSERT INTO native_resume_queue (id, session_id, workspace_path, prompt, reason, status, next_attempt_at, attempt_count, model, provider, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        session_id = excluded.session_id,
        workspace_path = excluded.workspace_path,
        prompt = excluded.prompt,
        reason = excluded.reason,
        status = excluded.status,
        next_attempt_at = excluded.next_attempt_at,
        attempt_count = excluded.attempt_count,
        model = excluded.model,
        provider = excluded.provider,
        updated_at = excluded.updated_at;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, entry.id, -1, transient)
    sqlite3_bind_text(stmt, 2, entry.sessionID, -1, transient)
    sqlite3_bind_text(stmt, 3, entry.workspacePath, -1, transient)
    sqlite3_bind_text(stmt, 4, entry.prompt, -1, transient)
    sqlite3_bind_text(stmt, 5, entry.reason.rawValue, -1, transient)
    sqlite3_bind_text(stmt, 6, entry.status.rawValue, -1, transient)
    sqlite3_bind_double(stmt, 7, entry.nextAttemptAt.timeIntervalSince1970)
    sqlite3_bind_int(stmt, 8, Int32(entry.attemptCount))
    if let model = entry.model {
      sqlite3_bind_text(stmt, 9, model, -1, transient)
    } else {
      sqlite3_bind_null(stmt, 9)
    }
    if let provider = entry.provider {
      sqlite3_bind_text(stmt, 10, provider, -1, transient)
    } else {
      sqlite3_bind_null(stmt, 10)
    }
    sqlite3_bind_double(stmt, 11, entry.createdAt.timeIntervalSince1970)
    sqlite3_bind_double(stmt, 12, entry.updatedAt.timeIntervalSince1970)
    _ = sqlite3_step(stmt)
  }

  public func deleteResumeQueueEntry(id: String) throws {
    guard FileManager.default.fileExists(atPath: databaseURL.path) else { return }
    let db = try openWritableDB()
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, "DELETE FROM native_resume_queue WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    _ = sqlite3_step(stmt)
  }

  /// Cancels every armed resume for one session (user prompt / dismiss / delete).
  public func cancelResumeQueueEntries(sessionID: String) throws {
    guard FileManager.default.fileExists(atPath: databaseURL.path) else { return }
    let db = try openWritableDB()
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(
      db,
      "UPDATE native_resume_queue SET status = 'cancelled', updated_at = ? WHERE session_id = ? AND status = 'armed';",
      -1,
      &stmt,
      nil
    ) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
    sqlite3_bind_text(stmt, 2, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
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

  /// Marks a project as hidden from ZCode Mac's sidebar without modifying files on disk or Electron's DB.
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

  /// Lists projects that were soft-removed (`hidden = 1`) from ZCode Mac's sidebar.
  public func loadRemovedProjects() -> [WorkspaceProject] {
    guard FileManager.default.fileExists(atPath: databaseURL.path),
      let db = try? openWritableDB()
    else { return [] }
    defer { sqlite3_close(db) }

    let sql = """
      SELECT id, name, root_path, pinned
      FROM native_projects
      WHERE hidden = 1
      ORDER BY updated_at DESC, name COLLATE NOCASE ASC;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }

    var items: [WorkspaceProject] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard
        let id = Self.columnText(stmt, 0),
        let name = Self.columnText(stmt, 1),
        let rootPath = Self.columnText(stmt, 2),
        !rootPath.isEmpty
      else { continue }
      items.append(WorkspaceProject(id: id, name: name, rootPath: rootPath, pinned: sqlite3_column_int(stmt, 3) != 0))
    }
    return items
  }

  /// Restores a previously removed project back to the active sidebar.
  public func restoreProject(rootPath: String, name: String) {
    try? upsertProject(name: name, rootPath: rootPath, pinned: false)
  }

  /// Permanently removes a soft-deleted project and its native sessions from `~/.zcode/native/sessions.sqlite`.
  /// Never touches Electron/CLI databases or files on disk.
  public func permanentlyDeleteProject(rootPath: String) {
    guard FileManager.default.fileExists(atPath: databaseURL.path),
      let db = try? openWritableDB()
    else { return }
    defer { sqlite3_close(db) }

    let normalizedPath = URL(fileURLWithPath: rootPath).standardizedFileURL.path
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    for sql in [
      "DELETE FROM native_subagents WHERE workspace_path = ?;",
      "DELETE FROM native_sessions WHERE workspace_path = ?;",
      "DELETE FROM native_projects WHERE root_path = ?;",
    ] {
      var stmt: OpaquePointer?
      guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { continue }
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_text(stmt, 1, normalizedPath, -1, transient)
      _ = sqlite3_step(stmt)
    }
  }

  private func openWritableDB() throws -> OpaquePointer {
    var db: OpaquePointer?
    guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
      let db
    else {
      if let db { sqlite3_close(db) }
      throw NSError(domain: "NativeSessionStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to open native sessions database."])
    }
    sqlite3_busy_timeout(db, 5_000)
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
      CREATE TABLE IF NOT EXISTS native_subagents (
        id TEXT PRIMARY KEY,
        parent_session_id TEXT NOT NULL,
        workspace_path TEXT NOT NULL,
        subagent_type TEXT NOT NULL,
        title TEXT NOT NULL,
        prompt TEXT NOT NULL,
        model TEXT,
        status TEXT NOT NULL,
        summary TEXT,
        error_message TEXT,
        is_read_only INTEGER NOT NULL DEFAULT 1,
        started_at REAL NOT NULL,
        ended_at REAL,
        tool_calls_json TEXT NOT NULL DEFAULT '[]',
        messages_json TEXT NOT NULL DEFAULT '[]'
      );
      CREATE INDEX IF NOT EXISTS idx_native_subagents_parent
        ON native_subagents(parent_session_id, started_at ASC);
      CREATE TABLE IF NOT EXISTS native_resume_queue (
        id TEXT PRIMARY KEY,
        session_id TEXT NOT NULL,
        workspace_path TEXT NOT NULL,
        prompt TEXT NOT NULL,
        reason TEXT NOT NULL,
        status TEXT NOT NULL,
        next_attempt_at REAL NOT NULL,
        attempt_count INTEGER NOT NULL DEFAULT 0,
        model TEXT,
        provider TEXT,
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_native_resume_queue_due
        ON native_resume_queue(status, next_attempt_at ASC);
      """
    _ = sqlite3_exec(db, schema, nil, nil, nil)
    return db
  }

  private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
    guard let cStr = sqlite3_column_text(stmt, index) else { return nil }
    return String(cString: cStr)
  }
}

/// Single-item JSON credential vault stored under `com.dparksports.zcode.mac` / `vault_v1`.
/// Consolidating all secrets into one Keychain item + caching in process memory reduces macOS Keychain
/// authorization prompts to at most 1 per build (and 0 across SwiftUI renders / quota checks / turns).
public struct NativeCredentialVault: Codable, Sendable, Equatable {
  public var entries: [String: String]

  public init(entries: [String: String] = [:]) {
    self.entries = entries
  }

  public subscript(account: String) -> String? {
    get { entries[account] }
    set {
      if let newValue, !newValue.isEmpty {
        entries[account] = newValue
      } else {
        entries.removeValue(forKey: account)
      }
    }
  }
}

/// Injectable backing store so unit tests can verify vault caching without touching real macOS Keychain.
public protocol KeychainVaultBackend: Sendable {
  func readRaw(service: String, account: String) -> (data: Data?, status: OSStatus)
  func itemExistsNoPrompt(service: String, account: String) -> Bool
  func writeRaw(service: String, account: String, label: String, data: Data) -> Bool
  func deleteRaw(service: String, account: String)
}

public struct SystemKeychainVaultBackend: KeychainVaultBackend, Sendable {
  public init() {}

  public func readRaw(service: String, account: String) -> (data: Data?, status: OSStatus) {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess, let data = result as? Data else {
      return (nil, status)
    }
    return (data, status)
  }

  /// Checks whether a Keychain item exists using attributes-only query (`kSecReturnAttributes`),
  /// which NEVER triggers a macOS Keychain password prompt.
  public func itemExistsNoPrompt(service: String, account: String) -> Bool {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnAttributes as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var result: AnyObject?
    return SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess
  }

  public func writeRaw(service: String, account: String, label: String, data: Data) -> Bool {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(query as CFDictionary)
    var insert = query
    insert[kSecAttrLabel as String] = label
    insert[kSecValueData as String] = data
    return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
  }

  public func deleteRaw(service: String, account: String) {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(query as CFDictionary)
  }
}

/// Thread-safe, process-cached single-item macOS Keychain vault store.
/// 修复原因：此前把 OAuth token、account profile、JWT 和 4 个 provider API Key 拆成 ~9 个独立
/// Keychain 条目，且 SwiftUI 计算属性（hasActiveCredentials / activeAuthSummary / availableModelGroups）
/// 每次渲染都会直接调用 SecItemCopyMatching，导致启动时反复弹出多次系统 Keychain 密码框。
/// 现合并为单一 `vault_v1` 条目并做进程级内存缓存（含拒绝授权的负缓存），单次启动最多触发一次。
public final class CachedKeychainVaultStore: @unchecked Sendable {
  public static let service = "com.dparksports.zcode.mac"
  public static let vaultAccount = "vault_v1"
  public static let vaultLabel = "ZCode Mac Credential Vault"

  private static let legacyAccountsToMigrate: [String] = [
    "oauth_access_token_zai",
    "oauth_access_token_bigmodel",
    "oauth_zcode_jwt",
    "direct_api_key_zaiCodingPlan",
    "direct_api_key_bigmodelCodingPlan",
    "direct_api_key_anthropic",
    "direct_api_key_openAICompatible",
  ]

  private let lock = NSLock()
  private let backend: any KeychainVaultBackend
  private var cachedVault: NativeCredentialVault?
  private var cachedStatus: OSStatus = errSecSuccess
  private var hasAttemptedLoad = false

  public init(backend: any KeychainVaultBackend = SystemKeychainVaultBackend()) {
    self.backend = backend
  }

  /// Loads the single Keychain vault at most once per process (caches both success and ACL denial).
  public func loadVault() -> (vault: NativeCredentialVault, status: OSStatus) {
    lock.lock()
    if hasAttemptedLoad {
      let result = (cachedVault ?? NativeCredentialVault(), cachedStatus)
      lock.unlock()
      return result
    }
    lock.unlock()

    // Perform Keychain I/O outside the lock so UI threads never deadlock if macOS shows an auth dialog.
    let loaded = fetchOrMigrateVault()

    lock.lock()
    if !hasAttemptedLoad {
      cachedVault = loaded.vault
      cachedStatus = loaded.status
      hasAttemptedLoad = true
    }
    let finalResult = (cachedVault ?? NativeCredentialVault(), cachedStatus)
    lock.unlock()
    return finalResult
  }

  public func loadWithStatus(account: String) -> (value: String?, status: OSStatus) {
    let (vault, status) = loadVault()
    if let value = vault[account] {
      return (value, errSecSuccess)
    }
    if status != errSecSuccess && status != errSecItemNotFound {
      return (nil, status)
    }
    return (nil, errSecItemNotFound)
  }

  public func updateVault(_ mutate: (inout NativeCredentialVault) -> Void) -> Bool {
    let current = loadVault().vault
    var next = current
    mutate(&next)
    guard let data = try? JSONEncoder().encode(next) else { return false }
    let ok = backend.writeRaw(
      service: Self.service,
      account: Self.vaultAccount,
      label: Self.vaultLabel,
      data: data
    )
    if ok {
      lock.lock()
      cachedVault = next
      cachedStatus = errSecSuccess
      hasAttemptedLoad = true
      lock.unlock()
    }
    return ok
  }

  /// Explicitly clears the session cache (e.g. when the user clicks Probe / Sign In after unlocking Keychain).
  public func resetCache() {
    lock.lock()
    cachedVault = nil
    cachedStatus = errSecSuccess
    hasAttemptedLoad = false
    lock.unlock()
  }

  private func fetchOrMigrateVault() -> (vault: NativeCredentialVault, status: OSStatus) {
    let raw = backend.readRaw(service: Self.service, account: Self.vaultAccount)
    if raw.status == errSecSuccess, let data = raw.data,
      let decoded = try? JSONDecoder().decode(NativeCredentialVault.self, from: data)
    {
      return (decoded, errSecSuccess)
    }
    if raw.status != errSecItemNotFound {
      // ACL denied / user canceled / Keychain locked — cache denial so background views stop prompting.
      return (NativeCredentialVault(), raw.status)
    }

    // One-time silent discovery (`kSecReturnAttributes` never prompts!) of any legacy per-key items.
    var migrated = NativeCredentialVault()
    var migratedAccounts: [String] = []
    for legacy in Self.legacyAccountsToMigrate {
      guard backend.itemExistsNoPrompt(service: Self.service, account: legacy) else { continue }
      let item = backend.readRaw(service: Self.service, account: legacy)
      if item.status == errSecSuccess, let data = item.data,
        let str = String(data: data, encoding: .utf8), !str.isEmpty
      {
        migrated[legacy] = str
        migratedAccounts.append(legacy)
      } else if item.status != errSecItemNotFound {
        // User denied migration prompt — stop immediately and cache denial to prevent a cascade of prompts.
        return (migrated, item.status)
      }
    }

    if !migratedAccounts.isEmpty, let encoded = try? JSONEncoder().encode(migrated) {
      if backend.writeRaw(
        service: Self.service,
        account: Self.vaultAccount,
        label: Self.vaultLabel,
        data: encoded
      ) {
        for legacy in migratedAccounts {
          backend.deleteRaw(service: Self.service, account: legacy)
        }
      }
      return (migrated, errSecSuccess)
    }

    return (NativeCredentialVault(), errSecItemNotFound)
  }
}

/// Zero-prompt owner-only (`0600`) AES-256-GCM local file vault backend (`~/.zcode/native/vault.enc`).
/// Avoids macOS Keychain CDHash re-prompts across ad-hoc rebuilds and DMG upgrades while keeping
/// all OAuth tokens, JWTs, and API keys authenticated-encrypted and strictly user-private on disk.
public struct EncryptedFileVaultBackend: KeychainVaultBackend, Sendable {
  public let vaultURL: URL
  public let keyURL: URL

  public init(
    vaultURL: URL = ZCodeStoragePaths.nativeVaultURL,
    keyURL: URL = ZCodeStoragePaths.nativeVaultKeyURL
  ) {
    self.vaultURL = vaultURL
    self.keyURL = keyURL
  }

  public func readRaw(service: String, account: String) -> (data: Data?, status: OSStatus) {
    guard account == CachedKeychainVaultStore.vaultAccount else {
      return (nil, errSecItemNotFound)
    }
    let fm = FileManager.default
    guard fm.fileExists(atPath: vaultURL.path) else {
      return (nil, errSecItemNotFound)
    }
    guard let keyData = try? Data(contentsOf: keyURL), keyData.count == 32,
      let combined = try? Data(contentsOf: vaultURL),
      let box = try? AES.GCM.SealedBox(combined: combined),
      let plaintext = try? AES.GCM.open(box, using: SymmetricKey(data: keyData))
    else {
      return (nil, errSecDecode)
    }
    return (plaintext, errSecSuccess)
  }

  public func itemExistsNoPrompt(service: String, account: String) -> Bool {
    account == CachedKeychainVaultStore.vaultAccount
      && FileManager.default.fileExists(atPath: vaultURL.path)
  }

  public func writeRaw(service: String, account: String, label: String, data: Data) -> Bool {
    guard account == CachedKeychainVaultStore.vaultAccount else { return false }
    let fm = FileManager.default
    let dir = vaultURL.deletingLastPathComponent()
    do {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let keyData = try loadOrCreateKey()
      let sealed = try AES.GCM.seal(data, using: SymmetricKey(data: keyData))
      guard let combined = sealed.combined else { return false }
      try combined.write(to: vaultURL, options: .atomic)
      try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: vaultURL.path)
      return true
    } catch {
      return false
    }
  }

  public func deleteRaw(service: String, account: String) {
    guard account == CachedKeychainVaultStore.vaultAccount else { return }
    try? FileManager.default.removeItem(at: vaultURL)
  }

  private func loadOrCreateKey() throws -> Data {
    let fm = FileManager.default
    if let existing = try? Data(contentsOf: keyURL), existing.count == 32 {
      try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
      return existing
    }
    let key = SymmetricKey(size: .bits256)
    let raw = key.withUnsafeBytes { Data($0) }
    try raw.write(to: keyURL, options: .atomic)
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
    return raw
  }
}

/// Native credential storage facade backed by the zero-prompt owner-only (`0600`) AES-256-GCM local vault.
public enum KeychainSecretStore {
  public static let shared = CachedKeychainVaultStore(backend: EncryptedFileVaultBackend())

  public static func save(secret: String, account: String) -> Bool {
    shared.updateVault { vault in
      vault[account] = secret
    }
  }

  public static func updateBatch(_ mutate: (inout NativeCredentialVault) -> Void) -> Bool {
    shared.updateVault(mutate)
  }

  public static func loadWithStatus(account: String) -> (value: String?, status: OSStatus) {
    shared.loadWithStatus(account: account)
  }

  public static func load(account: String) -> String? {
    shared.loadWithStatus(account: account).value
  }

  public static func delete(account: String) {
    _ = shared.updateVault { vault in
      vault[account] = nil
    }
  }

  public static func resetCache() {
    shared.resetCache()
  }
}

// MARK: - Native Window & Task Scroll State Persistence

public struct SavedWindowFrame: Codable, Equatable, Sendable {
  public var x: Double
  public var y: Double
  public var width: Double
  public var height: Double

  public init(x: Double, y: Double, width: Double, height: Double) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
  }
}

public struct SavedScrollPosition: Codable, Equatable, Sendable {
  public var anchorMessageID: String
  public var scrollFraction: Double
  public var updatedAt: Date

  public init(anchorMessageID: String, scrollFraction: Double, updatedAt: Date = Date()) {
    self.anchorMessageID = anchorMessageID
    self.scrollFraction = scrollFraction
    self.updatedAt = updatedAt
  }
}

public struct NativeUIState: Codable, Equatable, Sendable {
  public var windowFrame: SavedWindowFrame?
  public var lastWorkspacePath: String?
  public var lastTaskID: String?
  public var lastTaskSource: TaskSource?
  public var scrollPositions: [String: SavedScrollPosition]

  public init(
    windowFrame: SavedWindowFrame? = nil,
    lastWorkspacePath: String? = nil,
    lastTaskID: String? = nil,
    lastTaskSource: TaskSource? = nil,
    scrollPositions: [String: SavedScrollPosition] = [:]
  ) {
    self.windowFrame = windowFrame
    self.lastWorkspacePath = lastWorkspacePath
    self.lastTaskID = lastTaskID
    self.lastTaskSource = lastTaskSource
    self.scrollPositions = scrollPositions
  }
}

/// Persists window size/location, last active task, and per-task scroll anchors under
/// `~/.zcode/native/ui-state.json` (never touching upstream `~/.zcode/v2/` or `cli/db`).
public final class NativeUIStateStore: Sendable {
  private let url: URL
  private let maxScrollEntries: Int

  public init(url: URL = ZCodeStoragePaths.nativeUIStateURL, maxScrollEntries: Int = 50) {
    self.url = url
    self.maxScrollEntries = max(1, maxScrollEntries)
  }

  public func load() -> NativeUIState {
    guard let data = try? Data(contentsOf: url) else {
      return NativeUIState()
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return (try? decoder.decode(NativeUIState.self, from: data)) ?? NativeUIState()
  }

  public func save(_ state: NativeUIState) {
    var trimmed = state
    if trimmed.scrollPositions.count > maxScrollEntries {
      let sortedKeys = trimmed.scrollPositions
        .sorted { $0.value.updatedAt > $1.value.updatedAt }
        .prefix(maxScrollEntries)
        .map(\.key)
      let keep = Set(sortedKeys)
      trimmed.scrollPositions = trimmed.scrollPositions.filter { keep.contains($0.key) }
    }

    let dir = url.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    if let data = try? encoder.encode(trimmed) {
      try? data.write(to: url, options: .atomic)
    }
  }
}
