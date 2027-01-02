import CoreGraphics
import CoreText
import Foundation
import ImageIO
import SQLite3
import Testing
import UniformTypeIdentifiers
@testable import ZCodeCore

@Suite("ZCodeCore Native Token Saver & Pure Swift Agent Tests")
struct ZCodeCoreTests {
  @Test("OutputCompactor strips ANSI and folds passing lines")
  func outputCompactorStripsANSIAndFoldsPassLines() {
    let raw = "\u{001B}[32m✓\u{001B}[0m test one\n\r50% compiling\r100% done\n✓ test two\nPASS pkg/a\nSummary: 2 passed"
    let result = OutputCompactor.compact(stdout: raw, stderr: "", exitCode: 0)
    #expect(!result.compactedText.contains("\u{001B}"))
    #expect(result.foldedPassLines == 3)
    #expect(result.compactedText.contains("Summary: 2 passed"))
    #expect(result.compactedBytes < result.rawBytes)
  }

  @Test("OutputCompactor hydrates in-workspace error sites (±2 lines)")
  func outputCompactorHydratesInWorkspaceErrorSites() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mac-err-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let srcURL = tmp.appendingPathComponent("App.swift")
    try "line1\nline2\nlet broken = missingSymbol\nline4\nline5\n".write(to: srcURL, atomically: true, encoding: .utf8)

    let stderr = "App.swift:3:14: error: cannot find 'missingSymbol' in scope"
    let compacted = OutputCompactor.compact(stdout: "", stderr: stderr, exitCode: 1, workspacePath: tmp.path)
    #expect(compacted.hydratedErrorSites == 1)
    #expect(compacted.compactedText.contains(">    3 | let broken = missingSymbol"))
  }

  @Test("StructuralOutliner extracts Swift and TypeScript symbols")
  func structuralOutlinerExtractsSymbols() {
    let swiftSrc = """
    public struct TokenEngine {
      public func compact(_ text: String) -> String { text }
    }
    actor Scheduler {}
    """
    let swiftOut = StructuralOutliner.outlineSource(swiftSrc, relativePath: "TokenEngine.swift")
    #expect(swiftOut.language == "swift")
    #expect(swiftOut.entries.map(\.name) == ["TokenEngine", "compact", "Scheduler"])

    let tsSrc = """
    export interface Config { mode: string }
    export async function run(cfg: Config) {}
    """
    let tsOut = StructuralOutliner.outlineSource(tsSrc, relativePath: "runner.ts")
    #expect(tsOut.language == "typescript")
    #expect(tsOut.entries.map(\.name) == ["Config", "run"])
  }

  @Test("WorkspaceSnapshotter enforces ≤1 KB cap and refuses user home")
  func workspaceSnapshotterBoundsAndHomeGuard() throws {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let homeSnap = WorkspaceSnapshotter.capture(workspacePath: home)
    #expect(homeSnap.text.contains("skipped"))

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mac-snap-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent("src"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    try #"{"scripts":{"build":"tsc","test":"vitest"}}"#.write(
      to: tmp.appendingPathComponent("package.json"),
      atomically: true,
      encoding: .utf8
    )

    let snap = WorkspaceSnapshotter.capture(workspacePath: tmp.path)
    #expect(snap.byteCount <= WorkspaceSnapshotter.maxSnapshotBytes)
    #expect(snap.text.contains("pnpm build"))
  }

  @Test("ParallelToolScheduler batches disjoint edits and serializes colliding paths")
  func parallelToolSchedulerWaves() async throws {
    let calls = [
      ScheduledToolCall(id: "1", toolName: "Edit", isReadOnly: false, mutationResourceKey: "/repo/a.swift"),
      ScheduledToolCall(id: "2", toolName: "Edit", isReadOnly: false, mutationResourceKey: "/repo/b.swift"),
      ScheduledToolCall(id: "3", toolName: "Edit", isReadOnly: false, mutationResourceKey: "/repo/a.swift"),
    ]
    let saverWaves = ParallelToolScheduler.partitionWaves(calls, mode: .saver)
    #expect(saverWaves.count == 2)
    #expect(saverWaves[0].map(\.id) == ["1", "2"])
    #expect(saverWaves[1].map(\.id) == ["3"])

    let standardWaves = ParallelToolScheduler.partitionWaves(calls, mode: .standard)
    #expect(standardWaves.count == 3)

    let executed = try await ParallelToolScheduler.execute(calls, mode: .saver) { call in
      "ok:\(call.id)"
    }
    #expect(executed.map(\.result) == ["ok:1", "ok:2", "ok:3"])
  }

  @Test("Microcompactor aligns with 5-minute TTL in saver mode")
  func microcompactorTTLAlignment() {
    let now = Date()
    let bigOutput = String(repeating: "x", count: 500)
    let tool = ToolCallRecord(toolName: "Bash", summary: "test", rawOutput: bigOutput, compactedOutput: bigOutput)

    let recentMessages = [
      ChatMessage(role: .assistant, text: "turn 1", toolCalls: [tool], timestamp: now.addingTimeInterval(-120)),
      ChatMessage(role: .user, text: "turn 2", timestamp: now),
      ChatMessage(role: .assistant, text: "turn 3", timestamp: now),
    ]
    let warm = Microcompactor.compact(messages: recentMessages, mode: .saver, now: now, keepRecentMessages: 2)
    #expect(warm.trimmedToolCallCount == 0)

    let expiredMessages = [
      ChatMessage(role: .assistant, text: "turn 1", toolCalls: [tool], timestamp: now.addingTimeInterval(-400)),
      ChatMessage(role: .user, text: "turn 2", timestamp: now),
      ChatMessage(role: .assistant, text: "turn 3", timestamp: now),
    ]
    let saverTrim = Microcompactor.compact(messages: expiredMessages, mode: .saver, now: now, keepRecentMessages: 2)
    #expect(saverTrim.trimmedToolCallCount == 1)
    #expect(saverTrim.reclaimedBytes > 0)

    let standardKeep = Microcompactor.compact(messages: expiredMessages, mode: .standard, now: now, keepRecentMessages: 2)
    #expect(standardKeep.trimmedToolCallCount == 0)
  }

  @Test("TokenBenchmarkAnalyzer parses rollout JSONL accurately")
  func tokenBenchmarkAnalyzerParsesRollout() {
    let jsonl = """
    {"type":"request","request":{"messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"c1","content":"hello world"}]}]}}
    {"type":"response","response":{"usage":{"input_tokens":100,"output_tokens":50,"cache_read_input_tokens":900},"content":[{"type":"tool_use","id":"c1","name":"Bash"},{"type":"tool_use","id":"c2","name":"Outline"}]}}
    """
    let summary = TokenBenchmarkAnalyzer.analyzeJSONL(jsonl, fileName: "model-io-test.jsonl")
    #expect(summary.turns == 1)
    #expect(summary.logicalActions == 2)
    #expect(abs(summary.batchingRatio - 2.0) < 0.01)
    #expect(abs(summary.cacheHitRate - 0.9) < 0.01)
  }

  @Test("ZCodeSettingsStore never writes setting.json and keeps ZCode Mac's own keys in UserDefaults")
  func settingsStoreNeverWritesUpstreamFile() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mac-settings-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let suite = "zcode-mac-tests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let upstream =
      #"{"locale":"en-US","customUpstreamFlag":true,"toolSearchMode":"local","lastActiveWorkspace":{"kind":"local","workspacePath":"/tmp/zcode"},"recentProjects":["/tmp/a"]}"#
    try upstream.write(to: tmp, atomically: true, encoding: .utf8)

    // No Mac-owned values yet: upstream keys are read as defaults.
    let store = ZCodeSettingsStore(fileURL: tmp, defaults: defaults)
    var prefs = store.load()
    #expect(prefs.tokenOptimizationMode == .standard)
    #expect(prefs.toolSearchMode == .local)
    #expect(prefs.lastActiveWorkspace == "/tmp/zcode")
    #expect(prefs.recentProjects == ["/tmp/a"])

    prefs.tokenOptimizationMode = .saver
    prefs.toolSearchMode = .auto
    prefs.lastActiveWorkspace = "/tmp/other"
    store.save(prefs)

    // setting.json is byte-for-byte untouched; the Mac-owned choices round-trip via UserDefaults.
    #expect(try String(contentsOf: tmp, encoding: .utf8) == upstream)
    let reloaded = ZCodeSettingsStore(fileURL: tmp, defaults: defaults).load()
    #expect(reloaded.tokenOptimizationMode == .saver)
    #expect(reloaded.toolSearchMode == .auto)
    #expect(reloaded.lastActiveWorkspace == "/tmp/other")
    #expect(reloaded.recentProjects == ["/tmp/a"])
  }

  @Test("ZCodeAppPreferences and ZCodeSettingsStore default Token Optimization Mode to .standard")
  func settingsStoreDefaultsToStandardMode() throws {
    let defaultPrefs = ZCodeAppPreferences()
    #expect(defaultPrefs.tokenOptimizationMode == .standard)

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mac-default-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let suite = "zcode-mac-tests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    try #"{"locale":"en-US"}"#.write(to: tmp, atomically: true, encoding: .utf8)
    let store = ZCodeSettingsStore(fileURL: tmp, defaults: defaults)
    #expect(store.load().tokenOptimizationMode == .standard)

    // Legacy builds persisted the Token Saver choice in setting.json; it migrates once, read-only.
    try #"{"tokenOptimizationMode":"saver"}"#.write(to: tmp, atomically: true, encoding: .utf8)
    #expect(store.load().tokenOptimizationMode == .saver)
  }

  @Test("ZCodeTaskIndexStore reads ZCode tasks-index.sqlite and CLI message history (RO)")
  func taskIndexStoreReadsSQLiteSchema() throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mac-db-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let tasksDB = tmpDir.appendingPathComponent("tasks-index.sqlite")
    var db: OpaquePointer?
    #expect(sqlite3_open(tasksDB.path, &db) == SQLITE_OK)
    let setupSQL = """
      CREATE TABLE projects (project_id TEXT PRIMARY KEY, name TEXT, position INTEGER, pinned INTEGER, deleted INTEGER, updated_at INTEGER);
      CREATE TABLE project_roots (project_id TEXT, root_path TEXT, is_primary INTEGER);
      CREATE TABLE tasks (workspace_key TEXT, workspace_path TEXT, task_id TEXT, title TEXT, cli_title TEXT, task_status TEXT, cli_last_outcome TEXT, mode TEXT, model TEXT, provider TEXT, pinned INTEGER, archived INTEGER, deleted INTEGER, cli_deleted INTEGER, created_at INTEGER, updated_at INTEGER);
      INSERT INTO projects VALUES ('p1', 'ZCode', 0, 1, 0, 1735200000000);
      INSERT INTO project_roots VALUES ('p1', '/tmp/zcode', 1);
      INSERT INTO tasks VALUES ('/tmp/zcode', '/tmp/zcode', 'sess_1', 'Implement Swift app', NULL, 'completed', NULL, 'build', 'GLM-5.4', 'zai', 1, 0, 0, 0, 1735200000000, 1735200000000);
      """
    #expect(sqlite3_exec(db, setupSQL, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)

    let cliDB = tmpDir.appendingPathComponent("db.sqlite")
    var cdb: OpaquePointer?
    #expect(sqlite3_open(cliDB.path, &cdb) == SQLITE_OK)
    let cliSQL = """
      CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT, sequence INTEGER);
      CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT, sequence INTEGER);
      INSERT INTO message VALUES ('m1', 'sess_1', 1735200000000, 1735200000000, '{"role":"user"}', 0);
      INSERT INTO message VALUES ('m2', 'sess_1', 1735200001000, 1735200001000, '{"role":"assistant"}', 1);
      INSERT INTO part VALUES ('p1', 'm1', 'sess_1', 1735200000000, 1735200000000, '{"type":"text","text":"What remains?"}', 0);
      INSERT INTO part VALUES ('p2', 'm2', 'sess_1', 1735200001000, 1735200001000, '{"type":"reasoning","text":"Checking repo"}', 0);
      INSERT INTO part VALUES ('p3', 'm2', 'sess_1', 1735200001000, 1735200001000, '{"type":"text","text":"Two items remain."}', 1);
      INSERT INTO part VALUES ('p4', 'm2', 'sess_1', 1735200001000, 1735200001000, '{"type":"text","text":"hidden","synthetic":true}', 2);
      INSERT INTO part VALUES ('p5', 'm1', 'sess_1', 1735200000000, 1735200000000, '{"type":"file","url":"zcode-artifact://sess_1/shot.png","mime":"image/png","filename":"shot.png","source":{"type":"file","path":"/tmp/shot.png"}}', 1);
      INSERT INTO part VALUES ('p6', 'm1', 'sess_1', 1735200000000, 1735200000000, '{"type":"file","url":"/tmp/notes.txt","mime":"text/plain","source":{"type":"file","path":"/tmp/notes.txt"}}', 2);
      """
    #expect(sqlite3_exec(cdb, cliSQL, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(cdb)

    let store = ZCodeTaskIndexStore(databaseURL: tasksDB, cliDatabaseURL: cliDB)
    let projects = store.loadProjects()
    #expect(projects.count == 1)
    #expect(projects.first?.name == "ZCode")

    let tasks = store.loadTasks(workspacePath: "/tmp/zcode")
    #expect(tasks.count == 1)
    #expect(tasks.first?.title == "Implement Swift app")

    let history = store.loadCLISessionMessages(sessionID: "sess_1")
    #expect(history.count == 2)
    #expect(history[0].role == .user)
    #expect(history[0].text == "What remains?")
    #expect(history[1].role == .assistant)
    #expect(history[1].text == "Two items remain.")
    #expect(history[1].reasoning == "Checking repo")

    // ZCode 4.2.x `file` parts decode into attachments (never dropped), in part order.
    #expect(history[0].attachments.count == 2)
    #expect(history[0].attachments[0].fileName == "shot.png")
    #expect(history[0].attachments[0].mimeType == "image/png")
    #expect(history[0].attachments[0].filePath == "/tmp/shot.png")
    #expect(history[0].attachments[0].remoteURL == "zcode-artifact://sess_1/shot.png")
    #expect(history[0].attachments[0].isImage)
    #expect(history[0].attachments[1].fileName == "notes.txt")
    #expect(history[0].attachments[1].isImage == false)
    #expect(ChatAttachment.wireNote(for: history[0].attachments) == "[Attachments: shot.png, notes.txt]")
    #expect(ChatAttachment.wireNote(for: []) == nil)
    #expect(ChatAttachment(filePart: ["type": "file", "mime": "application/pdf"]) == nil)
  }

  @Test("ZCodeTaskIndexStore excludes projects and tasks that belong to non-local hosts")
  func taskIndexStoreFiltersNonLocalHosts() throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mac-hosts-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let tasksDB = tmpDir.appendingPathComponent("tasks-index.sqlite")
    var db: OpaquePointer?
    #expect(sqlite3_open(tasksDB.path, &db) == SQLITE_OK)
    let setupSQL = """
      CREATE TABLE hosts (host_id TEXT PRIMARY KEY, kind TEXT NOT NULL);
      INSERT INTO hosts VALUES ('local', 'local');
      INSERT INTO hosts VALUES ('ssh-studio', 'ssh');
      CREATE TABLE projects (project_id TEXT PRIMARY KEY, host_id TEXT NOT NULL, name TEXT, position INTEGER, pinned INTEGER, deleted INTEGER, updated_at INTEGER);
      CREATE TABLE project_roots (project_id TEXT, root_path TEXT, is_primary INTEGER);
      INSERT INTO projects VALUES ('p-local', 'local', 'Local repo', 0, 0, 0, 1);
      INSERT INTO projects VALUES ('p-remote', 'ssh-studio', 'Remote repo', 1, 0, 0, 2);
      INSERT INTO project_roots VALUES ('p-local', '/tmp/zcode', 1);
      INSERT INTO project_roots VALUES ('p-remote', '/tmp/zcode', 1);
      CREATE TABLE tasks (workspace_key TEXT, workspace_path TEXT, task_id TEXT, host_id TEXT, title TEXT, cli_title TEXT, task_status TEXT, cli_last_outcome TEXT, mode TEXT, model TEXT, provider TEXT, pinned INTEGER, archived INTEGER, deleted INTEGER, cli_deleted INTEGER, created_at INTEGER, updated_at INTEGER);
      INSERT INTO tasks VALUES ('/tmp/zcode', '/tmp/zcode', 'sess_local', 'local', 'Local task', NULL, 'completed', NULL, 'build', 'GLM-5.4', 'zai', 0, 0, 0, 0, 1, 3);
      INSERT INTO tasks VALUES ('/tmp/zcode', '/tmp/zcode', 'sess_legacy', NULL, 'Legacy task', NULL, 'completed', NULL, 'build', 'GLM-5.4', 'zai', 0, 0, 0, 0, 1, 2);
      INSERT INTO tasks VALUES ('ssh-studio:/tmp/zcode', '/tmp/zcode', 'sess_local', 'ssh-studio', 'Remote task', NULL, 'completed', NULL, 'build', 'GLM-5.4', 'zai', 0, 0, 0, 0, 1, 9);
      """
    #expect(sqlite3_exec(db, setupSQL, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)

    let store = ZCodeTaskIndexStore(
      databaseURL: tasksDB,
      cliDatabaseURL: tmpDir.appendingPathComponent("missing.sqlite")
    )
    #expect(store.loadProjects().map(\.name) == ["Local repo"])
    // Both hosts hold a task with the same id (task_id is unique per host) and the same workspace path.
    let tasks = store.loadTasks(workspacePath: "/tmp/zcode")
    #expect(tasks.map(\.title).sorted() == ["Legacy task", "Local task"])
    #expect(tasks.filter { $0.id == "sess_local" }.map(\.title) == ["Local task"])
    #expect(store.loadTasks().map(\.title).sorted() == ["Legacy task", "Local task"])
  }

  @Test("ZCodeTaskIndexStore keeps the newest messages of long 4.2.x sessions in chronological order")
  func taskIndexStoreKeepsNewestMessagesForLongSessions() throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mac-long-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let cliDB = tmpDir.appendingPathComponent("db.sqlite")
    var cdb: OpaquePointer?
    #expect(sqlite3_open(cliDB.path, &cdb) == SQLITE_OK)
    var cliSQL = """
      CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT, sequence INTEGER);
      CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT, sequence INTEGER);
      """
    for i in 0..<100 {
      let role = i % 2 == 0 ? "user" : "assistant"
      let ts = 1_735_200_000_000 + Int64(i) * 1000
      cliSQL += "\nINSERT INTO message VALUES ('m\(i)', 'sess_long', \(ts), \(ts), '{\"role\":\"\(role)\"}', \(i));"
      cliSQL += "\nINSERT INTO part VALUES ('p\(i)', 'm\(i)', 'sess_long', \(ts), \(ts), '{\"type\":\"text\",\"text\":\"turn \(i)\"}', 0);"
    }
    #expect(sqlite3_exec(cdb, cliSQL, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(cdb)

    let store = ZCodeTaskIndexStore(
      databaseURL: tmpDir.appendingPathComponent("missing-tasks-index.sqlite"),
      cliDatabaseURL: cliDB
    )
    #expect(store.cliSessionMessageCount(sessionID: "sess_long") == 100)
    #expect(store.cliSessionMessageCount(sessionID: "sess_missing") == 0)

    let history = store.loadCLISessionMessages(sessionID: "sess_long")
    #expect(history.count == 80)
    #expect(history.first?.text == "turn 20")
    #expect(history.last?.text == "turn 99")
    #expect(history.first?.role == .user)
    #expect(zip(history, history.dropFirst()).allSatisfy { $0.0.timestamp <= $0.1.timestamp })

    let tail = store.loadCLISessionMessages(sessionID: "sess_long", limit: 3)
    #expect(tail.map(\.text) == ["turn 97", "turn 98", "turn 99"])
  }

  @Test("ZCodeCredentialCipher decrypts v2:os, v2:env, and legacy v1 AES-256-GCM envelopes")
  func credentialCipherRoundTripsAndRejectsMismatch() throws {
    let osKey = ZCodeCredentialCipher.sha256Data(Data("test-master-os-key-32-bytes".utf8))
    let otherKey = ZCodeCredentialCipher.sha256Data(Data("wrong-key".utf8))

    // v2:os round-trip
    let encOS = try ZCodeCredentialCipher.encryptV2("zai-secret-token", keyData: osKey, source: "os")
    #expect(encOS.hasPrefix("enc:v2:os:"))
    #expect(try ZCodeCredentialCipher.decrypt(encOS, osKey: osKey) == "zai-secret-token")

    // Wrong fingerprint must throw .fingerprintMismatch
    #expect(throws: ZCodeCredentialCipherError.fingerprintMismatch) {
      _ = try ZCodeCredentialCipher.decrypt(encOS, osKey: otherKey)
    }

    // Missing OS key must throw .keyUnavailable
    #expect(throws: ZCodeCredentialCipherError.keyUnavailable) {
      _ = try ZCodeCredentialCipher.decrypt(encOS, osKey: nil)
    }

    // v2:env round-trip
    let envSecret = "super-secret-managed-key-value-1234567890"
    let envKey = ZCodeCredentialCipher.sha256Data(Data(envSecret.utf8))
    let encEnv = try ZCodeCredentialCipher.encryptV2("env-token", keyData: envKey, source: "env")
    #expect(try ZCodeCredentialCipher.decrypt(encEnv, envSecret: envSecret) == "env-token")

    // Legacy v1 fallback key derivation
    let legacyKey = ZCodeCredentialCipher.legacyFallbackKeyData(
      platform: "darwin",
      homeDir: "/Users/tester",
      username: "tester"
    )
    let encV1 = try ZCodeCredentialCipher.encryptLegacyV1("legacy-api-key", keyData: legacyKey)
    #expect(
      try ZCodeCredentialCipher.decrypt(
        encV1,
        platform: "darwin",
        homeDir: "/Users/tester",
        username: "tester"
      ) == "legacy-api-key"
    )

    // Importer end-to-end on temp credentials.json
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-creds-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let record: [String: String] = [
      "oauth:active_provider": try ZCodeCredentialCipher.encryptV2("zai", keyData: osKey, source: "os"),
      "oauth:zai:access_token": try ZCodeCredentialCipher.encryptV2("tok_zai_123", keyData: osKey, source: "os"),
      "oauth:zai:user_info": try ZCodeCredentialCipher.encryptV2(#"{"user_id":"u1","name":"Alice"}"#, keyData: osKey, source: "os"),
      "anthropic_api_key": try ZCodeCredentialCipher.encryptV2("sk-ant-test", keyData: osKey, source: "os"),
    ]
    let jsonData = try JSONSerialization.data(withJSONObject: record)
    try jsonData.write(to: tmp)

    let imported = try ZCodeSharedCredentialImporter.importReadOnly(credentialsURL: tmp, osKeyOverride: osKey)
    #expect(imported.activeProvider == .zai)
    #expect(imported.zaiAccessToken == "tok_zai_123")
    #expect(imported.zaiAccount?.name == "Alice")
    #expect(imported.apiKeysByProvider[.anthropic] == "sk-ant-test")
    #expect(imported.failedCount == 0)

    // Byte-for-byte interop vector generated by Node.js `node:crypto` aes-256-gcm (systemCredentialCipher.ts)
    let nodeKey = try #require(ZCodeCredentialCipher.base64URLDecode("CZARIb5BKKj3QqCMWkz7VjM1MeuEDrxH_SdK4Kb4h5I"))
    let nodeCiphertext = "enc:v2:os:254b565d244a80af8ddebf8f:ABEiM0RVZneImaq7.E1Tlk40M4NJq4xB2T4i3fA.eZFfDQklxgAEbR6qhQVGt-_tyvPp"
    #expect(try ZCodeCredentialCipher.decrypt(nodeCiphertext, osKey: nodeKey) == "hello-from-node-zcode")
  }

  // MARK: - ZCode 4.2.x project-key-location pointer + pointer-first PAT resolution

  /// Builds the key exactly like ZCode: `project-key-location:v2:${encodeURIComponent(JSON.stringify([...]))}`.
  private func projectKeyLocationKey(
    origin: String,
    family: String,
    accountID: String?,
    team: [String: Any]? = nil
  ) throws -> String {
    var payload: [Any] = [origin, family, accountID.map { $0 as Any } ?? NSNull(), team.map { $0 as Any } ?? NSNull(), 1, "non-team"]
    let json = String(data: try JSONSerialization.data(withJSONObject: payload), encoding: .utf8)!
    // JS encodeURIComponent leaves A-Z a-z 0-9 - _ . ! ~ * ' ( ) unescaped.
    let allowed = CharacterSet(charactersIn: "-_.!~*'()").union(.alphanumerics)
    let encoded = json.addingPercentEncoding(withAllowedCharacters: allowed)!
    return ZCodeSharedCredentialImporter.projectKeyLocationPrefix + encoded
  }

  final class InMemoryProjectKeyLocationStore: ProjectKeyLocationStore, @unchecked Sendable {
    var locations: [ZCodeOAuthProvider: CodingPlanKeyLocation]
    var cleared = Set<ZCodeOAuthProvider>()

    init(_ locations: [ZCodeOAuthProvider: CodingPlanKeyLocation]) {
      self.locations = locations
    }

    func loadLocation(for provider: ZCodeOAuthProvider) -> CodingPlanKeyLocation? { locations[provider] }

    func saveLocation(_ location: CodingPlanKeyLocation, for provider: ZCodeOAuthProvider) {
      locations[provider] = location
    }

    func clearLocation(for provider: ZCodeOAuthProvider) {
      locations[provider] = nil
      cleared.insert(provider)
    }
  }

  final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) private static var handlerStorage: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) private static var requestStorage: [URLRequest] = []
    private static let lock = NSLock()

    static var handler: ((URLRequest) -> (Int, Data))? {
      get { lock.lock(); defer { lock.unlock() }; return handlerStorage }
      set { lock.lock(); defer { lock.unlock() }; handlerStorage = newValue }
    }

    static var requests: [URLRequest] {
      lock.lock(); defer { lock.unlock() }; return requestStorage
    }

    static func reset() {
      lock.lock(); defer { lock.unlock() }
      handlerStorage = nil
      requestStorage = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      Self.lock.lock()
      Self.requestStorage.append(request)
      let handler = Self.handlerStorage
      Self.lock.unlock()
      let (status, data) = handler?(request) ?? (500, Data())
      let response = HTTPURLResponse(
        url: request.url!,
        statusCode: status,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
      )!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
  }

  @Test("ZCode 4.2.x project-key-location:v2 pointers parse personal scopes and reject team, foreign, or malformed entries")
  func projectKeyLocationPointerParsing() throws {
    let value = #"{"organizationId":"org-1","projectId":"proj-7","apiKeyId":"key-9"}"#
    let personal = try projectKeyLocationKey(origin: "https://api.z.ai", family: "zai", accountID: "acct-1")
    let parsed = ZCodeSharedCredentialImporter.parseProjectKeyLocation(key: personal, value: value)
    #expect(parsed?.provider == .zai)
    #expect(parsed?.origin == "https://api.z.ai")
    #expect(parsed?.accountID == "acct-1")
    #expect(
      parsed?.location
        == CodingPlanKeyLocation(organizationID: "org-1", projectID: "proj-7", apiKeyID: "key-9", accountID: "acct-1")
    )

    let bigmodel = try projectKeyLocationKey(origin: "https://open.bigmodel.cn", family: "bigmodel", accountID: "acct-1")
    #expect(ZCodeSharedCredentialImporter.parseProjectKeyLocation(key: bigmodel, value: value)?.provider == .bigmodel)

    let team = try projectKeyLocationKey(
      origin: "https://api.z.ai",
      family: "zai",
      accountID: "acct-1",
      team: ["organizationId": "org-1", "projectId": "proj-7"]
    )
    #expect(ZCodeSharedCredentialImporter.parseProjectKeyLocation(key: team, value: value) == nil)

    let foreign = try projectKeyLocationKey(origin: "https://api.chatglm.site", family: "zai", accountID: "acct-1")
    #expect(ZCodeSharedCredentialImporter.parseProjectKeyLocation(key: foreign, value: value) == nil)

    #expect(ZCodeSharedCredentialImporter.parseProjectKeyLocation(key: "project-key-location:v1:%5B%5D", value: value) == nil)
    #expect(ZCodeSharedCredentialImporter.parseProjectKeyLocation(key: personal, value: #"{"organizationId":"org-1"}"#) == nil)
  }

  @Test("Read-only credentials import surfaces ZCode 4.2.x project key locations")
  func importerSurfacesProjectKeyLocations() throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mac-creds-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let url = tmpDir.appendingPathComponent("credentials.json")
    let json: [String: Any] = [
      "oauth:active_provider": "zai",
      "oauth:zai:access_token": "plain-token",
      "oauth:zai:user_info": #"{"user_id":"acct-1","email":"dev@example.com"}"#,
      try projectKeyLocationKey(origin: "https://api.z.ai", family: "zai", accountID: "acct-1"):
        #"{"organizationId":"org-1","projectId":"proj-7","apiKeyId":"key-9"}"#,
    ]
    try JSONSerialization.data(withJSONObject: json).write(to: url)

    let imported = try ZCodeSharedCredentialImporter.importReadOnly(credentialsURL: url, env: [:])
    #expect(imported.failedCount == 0)
    #expect(imported.zaiAccessToken == "plain-token")
    #expect(
      imported.projectKeyLocations[.zai]
        == CodingPlanKeyLocation(organizationID: "org-1", projectID: "proj-7", apiKeyID: "key-9", accountID: "acct-1")
    )
  }

  @Test("CodingPlanPATResolver mints against ZCode's persisted key location without discovery and falls back on 404")
  func patResolverUsesPersistedKeyLocationFirst() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    StubURLProtocol.reset()
    defer { StubURLProtocol.reset() }

    let stored = CodingPlanKeyLocation(organizationID: "org-1", projectID: "proj-7", apiKeyID: "key-9", accountID: "acct-1")

    // Pointer present: exactly one request, straight to the mint endpoint — no getCustomerInfo, no name heuristics.
    let store = InMemoryProjectKeyLocationStore([.zai: stored])
    let resolver = CodingPlanPATResolver(session: session, clientVersion: "test", locationStore: store)
    StubURLProtocol.handler = { request in
      if request.url?.path.hasSuffix("/api_keys/key-9/access_tokens") == true {
        return (200, Data(#"{"data":{"accessToken":"pat-1","expiresAt":9999999999999}}"#.utf8))
      }
      return (500, Data())
    }
    #expect(try await resolver.resolvePAT(provider: .zai, loginToken: "login-token") == "pat-1")
    #expect(StubURLProtocol.requests.count == 1)
    #expect(
      StubURLProtocol.requests.first?.url?.path
        == "/api/biz/v1/organization/org-1/projects/proj-7/api_keys/key-9/access_tokens"
    )
    #expect(store.cleared.isEmpty)

    // 404 on the persisted key: discard it, rediscover exactly once, and persist the replacement.
    StubURLProtocol.reset()
    let store2 = InMemoryProjectKeyLocationStore([.zai: stored])
    let resolver2 = CodingPlanPATResolver(session: session, clientVersion: "test", locationStore: store2)
    StubURLProtocol.handler = { request in
      let path = request.url?.path ?? ""
      if path.hasSuffix("/api_keys/key-9/access_tokens") { return (404, Data()) }
      if path.hasSuffix("/api/biz/customer/getCustomerInfo") {
        return (
          200,
          Data(
            #"{"data":{"organizations":[{"organizationId":"org-2","organizationName":"默认机构","projects":[{"projectId":"proj-2","projectName":"默认项目"}]}]}}"#.utf8
          )
        )
      }
      if path.hasSuffix("/api_keys"), request.httpMethod == "GET" {
        return (200, Data(#"{"data":[{"name":"zcode-api-key","apiKey":"key-2"}]}"#.utf8))
      }
      if path.hasSuffix("/api_keys/key-2/access_tokens") {
        return (200, Data(#"{"data":{"accessToken":"pat-2","expiresAt":9999999999999}}"#.utf8))
      }
      return (500, Data())
    }
    #expect(try await resolver2.resolvePAT(provider: .zai, loginToken: "login-token") == "pat-2")
    #expect(store2.cleared == [.zai])
    #expect(store2.locations[.zai]?.apiKeyID == "key-2")
    let paths = StubURLProtocol.requests.compactMap { $0.url?.path }
    #expect(paths.contains { $0.hasSuffix("/getCustomerInfo") })
    #expect(paths.filter { $0.hasSuffix("/access_tokens") }.count == 2)
  }

  @Test("ZCodeClientIdentity mirrors the installed ZCode.app version in model and mint requests")
  func clientIdentityMatchesInstalledZCode() throws {
    #expect(ZCodeClientIdentity.installedAppVersion(bundlePath: "/nonexistent/ZCode.app") == nil)
    if let installed = ZCodeClientIdentity.installedAppVersion(bundlePath: "/Applications/ZCode.app") {
      #expect(installed.split(separator: ".").count == 3)
      #expect(ZCodeClientIdentity.appVersion == installed)
    } else {
      #expect(ZCodeClientIdentity.appVersion == ZCodeClientIdentity.lastVerifiedZCodeVersion)
    }
    #expect(ZCodeClientIdentity.appVersion != "2026.12.26")

    let headers = ZCodeClientIdentity.sourceHeaders(appVersion: "4.2.4")
    #expect(headers["User-Agent"] == "ZCode/4.2.4")
    #expect(headers["X-ZCode-App-Version"] == "4.2.4")
    #expect(headers["HTTP-Referer"] == "https://zcode.z.ai")
    #expect(headers["X-Title"] == "Z Code@native")

    let cfg = DirectLLMConfig(provider: .zaiCodingPlan, model: "GLM-5.4", apiKey: "k", reasoningEffort: .high)
    let request = try DirectLLMClient.buildRequest(
      url: URL(string: cfg.endpointURL)!,
      config: cfg,
      apiKey: "k",
      systemPrompt: "sys",
      messages: [.user("hi")],
      tools: []
    )
    #expect(request.value(forHTTPHeaderField: "User-Agent") == "ZCode/\(ZCodeClientIdentity.appVersion)")
    #expect(request.value(forHTTPHeaderField: "X-ZCode-App-Version") == ZCodeClientIdentity.appVersion)
    #expect(request.value(forHTTPHeaderField: "HTTP-Referer") == "https://zcode.z.ai")
    #expect(request.value(forHTTPHeaderField: "X-Title") == "Z Code@native")
  }

  @Test("ZCodeCompatibility flags newer ZCode migrations and tolerates missing or older databases")
  func compatibilityCheckFlagsNewerMigrations() throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mac-compat-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let tasksDB = tmpDir.appendingPathComponent("tasks-index.sqlite")
    let cliDB = tmpDir.appendingPathComponent("db.sqlite")

    func exec(_ url: URL, _ sql: String) throws {
      var db: OpaquePointer?
      guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else { throw NSError(domain: "sqlite", code: 1) }
      defer { sqlite3_close(db) }
      guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw NSError(domain: "sqlite", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
      }
    }

    // Fresh install: no databases is not an issue.
    let empty = ZCodeCompatibility.check(tasksIndexURL: tasksDB, cliDatabaseURL: cliDB)
    #expect(empty.issues.isEmpty)
    #expect(empty.notice == nil)

    // ZCode 4.2.4 layout with known ids only → compatible, ids listed.
    try exec(
      tasksDB,
      """
      CREATE TABLE tasks_schema_migration (id text primary key, checksum text not null, time_applied integer not null);
      CREATE TABLE schema_migration (id text primary key, checksum text not null, app_version text, applied_at integer not null);
      INSERT INTO tasks_schema_migration VALUES ('0007_task_permanent_deletion', 'c', 1);
      INSERT INTO schema_migration VALUES ('0012_task_organization_revisions', 'c', '4.1.2', 1);
      """
    )
    try exec(
      cliDB,
      "CREATE TABLE schema_migration (id TEXT PRIMARY KEY, checksum TEXT NOT NULL, app_version TEXT, time_applied INTEGER NOT NULL);"
        + " INSERT INTO schema_migration VALUES ('0028_dwf_run_quota_resume', 'c', '4.2.4', 1);"
    )
    let compatible = ZCodeCompatibility.check(tasksIndexURL: tasksDB, cliDatabaseURL: cliDB)
    #expect(compatible.issues.isEmpty)
    #expect(compatible.notice == nil)
    #expect(compatible.tasksIndexMigrations == ["0012_task_organization_revisions", "0007_task_permanent_deletion"].sorted())
    #expect(compatible.cliMigrations == ["0028_dwf_run_quota_resume"])
    #expect(compatible.plainText.contains("Issues: none"))

    // A newer ZCode applies an unknown migration → visible banner, reported per database.
    try exec(tasksDB, "INSERT INTO schema_migration VALUES ('0099_future_change', 'c', '4.3.0', 2);")
    try exec(cliDB, "INSERT INTO schema_migration VALUES ('0029_future', 'c', '4.3.0', 2);")
    let newer = ZCodeCompatibility.check(tasksIndexURL: tasksDB, cliDatabaseURL: cliDB)
    #expect(newer.newerZCodeMigrations.count == 2)
    #expect(newer.notice?.contains("0099_future_change") == true)
    #expect(newer.notice?.contains("0029_future") == true)
    #expect(newer.plainText.contains("newer migration in the task index: 0099_future_change"))
    #expect(newer.plainText.contains("newer migration in the session database: 0029_future"))
  }

  @Test("NativeWorkspaceTools supports Read, Outline, Glob, Grep, Edit, Write and enforces safety")
  func workspaceToolsAndSafetyGuards() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-tools-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    // Write
    let writeRes = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "w1", name: "Write", argumentsJSON: #"{"path":"Sources/Demo.swift","content":"struct Demo {\n  // TODO: finish remaining item\n  func run() -> Int { 1 }\n}\n"}"#),
      workspacePath: tmp.path,
      interactionMode: .autonomous,
      tokenMode: .saver
    )
    #expect(!writeRes.isError)

    // Glob
    let globRes = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "g1", name: "Glob", argumentsJSON: #"{"pattern":"**/*.swift"}"#),
      workspacePath: tmp.path,
      interactionMode: .plan,
      tokenMode: .saver
    )
    #expect(!globRes.isError)
    #expect(globRes.record.compactedOutput.contains("Sources/Demo.swift"))

    // Grep
    let grepRes = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "gr1", name: "Grep", argumentsJSON: #"{"pattern":"TODO"}"#),
      workspacePath: tmp.path,
      interactionMode: .plan,
      tokenMode: .saver
    )
    #expect(!grepRes.isError)
    #expect(grepRes.record.compactedOutput.contains("Sources/Demo.swift:2:"))

    // Outline
    let outRes = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "o1", name: "Outline", argumentsJSON: #"{"path":"Sources/Demo.swift"}"#),
      workspacePath: tmp.path,
      interactionMode: .plan,
      tokenMode: .saver
    )
    #expect(!outRes.isError)
    #expect(outRes.record.compactedOutput.contains("Demo"))

    // Plan mode blocks Edit
    let blockedEdit = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "e0", name: "Edit", argumentsJSON: #"{"path":"Sources/Demo.swift","old_string":"1","new_string":"2"}"#),
      workspacePath: tmp.path,
      interactionMode: .plan,
      tokenMode: .saver
    )
    #expect(blockedEdit.isError)

    // Autonomous mode allows Edit
    let okEdit = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "e1", name: "Edit", argumentsJSON: #"{"path":"Sources/Demo.swift","old_string":"return 1","new_string":"return 42"}"#),
      workspacePath: tmp.path,
      interactionMode: .autonomous,
      tokenMode: .saver
    )
    #expect(okEdit.isError) // "return 1" doesn't exist, exact match required

    let realEdit = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "e2", name: "Edit", argumentsJSON: #"{"path":"Sources/Demo.swift","old_string":"{ 1 }","new_string":"{ 42 }"}"#),
      workspacePath: tmp.path,
      interactionMode: .autonomous,
      tokenMode: .saver
    )
    #expect(!realEdit.isError)
    let updated = try String(contentsOf: tmp.appendingPathComponent("Sources/Demo.swift"), encoding: .utf8)
    #expect(updated.contains("{ 42 }"))

    // Path traversal blocked
    let escapeRes = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "r_esc", name: "Read", argumentsJSON: #"{"path":"../../etc/hosts"}"#),
      workspacePath: tmp.path,
      interactionMode: .autonomous,
      tokenMode: .saver
    )
    #expect(escapeRes.isError)
    #expect(escapeRes.record.compactedOutput.contains("outside the active workspace"))

    // Bash safety classifier
    #expect(BashSafetyClassifier.isReadOnlyCommand("git status -sb"))
    #expect(BashSafetyClassifier.isReadOnlyCommand("ls -la | wc -l"))
    #expect(!BashSafetyClassifier.isReadOnlyCommand("echo hi > out.txt"))
    #expect(!BashSafetyClassifier.isReadOnlyCommand("git branch -D main"))
    #expect(BashSafetyClassifier.destructiveReason(for: "rm -rf /") != nil)
    #expect(BashSafetyClassifier.destructiveReason(for: "sudo rm -rf /tmp/x") != nil)
  }

  @Test("Read/Edit/Write advertise file_path like ZCode 4.2.x, still accept path, and coerce replace_all")
  func toolSchemasMatchZCode42xParameterNames() async throws {
    let defs = NativeWorkspaceTools.definitions(for: .autonomous, tokenMode: .standard)
    func def(_ name: String) -> NativeToolDefinition? { defs.first { $0.name == name } }
    func propertyNames(_ d: NativeToolDefinition) -> Set<String> {
      guard case .object(let props)? = d.parametersSchema["properties"] else { return [] }
      return Set(props.keys)
    }
    func required(_ d: NativeToolDefinition) -> [String] {
      guard case .array(let items)? = d.parametersSchema["required"] else { return [] }
      return items.compactMap { if case .string(let s) = $0 { return s } else { return nil } }
    }
    for name in ["Read", "Edit", "Write"] {
      let d = try #require(def(name))
      #expect(propertyNames(d).contains("file_path"))
      #expect(propertyNames(d).contains("path") == false)
      #expect(required(d).first == "file_path")
    }
    // Glob/Grep keep `path`, exactly as upstream (Outline is Token Saver-only).
    #expect(propertyNames(try #require(def("Grep"))).contains("path"))

    // Coercion mirrors ZCode 4.2.x's `replace_all` preprocessing.
    #expect(NativeWorkspaceTools.coerceBool(true) == true)
    #expect(NativeWorkspaceTools.coerceBool(1) == true)
    #expect(NativeWorkspaceTools.coerceBool(NSNumber(value: 0)) == false)
    #expect(NativeWorkspaceTools.coerceBool("true") == true)
    #expect(NativeWorkspaceTools.coerceBool(" YES ") == true)
    #expect(NativeWorkspaceTools.coerceBool("on") == true)
    #expect(NativeWorkspaceTools.coerceBool("0") == false)
    #expect(NativeWorkspaceTools.coerceBool("off") == false)
    #expect(NativeWorkspaceTools.coerceBool("maybe") == nil)
    #expect(NativeWorkspaceTools.coerceBool(nil) == nil)

    // Executors accept both names; a string replace_all replaces every occurrence.
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mac-schema-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    try "a = 1\nb = 1\n".write(to: tmp.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)

    let write = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "w", name: "Write", argumentsJSON: #"{"file_path":"g.txt","content":"x = 1\n"}"#),
      workspacePath: tmp.path,
      interactionMode: .autonomous,
      tokenMode: .standard
    )
    #expect(!write.isError)
    #expect(try String(contentsOf: tmp.appendingPathComponent("g.txt"), encoding: .utf8) == "x = 1\n")

    let read = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "r", name: "Read", argumentsJSON: #"{"file_path":"g.txt"}"#),
      workspacePath: tmp.path,
      interactionMode: .autonomous,
      tokenMode: .standard
    )
    #expect(!read.isError)
    #expect(read.record.rawOutput.contains("x = 1"))

    let edit = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(
        id: "e",
        name: "Edit",
        argumentsJSON: #"{"path":"f.txt","old_string":"1","new_string":"2","replace_all":"true"}"#
      ),
      workspacePath: tmp.path,
      interactionMode: .autonomous,
      tokenMode: .standard
    )
    #expect(!edit.isError)
    #expect(try String(contentsOf: tmp.appendingPathComponent("f.txt"), encoding: .utf8) == "a = 2\nb = 2\n")
  }

  @Test("TodoWrite/TodoRead/Skill match ZCode 4.2.x shapes, round-trip through history, and load skills read-only")
  func planToolsMatchZCode42x() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mac-plan-\(UUID().uuidString)")
    let ws = tmp.appendingPathComponent("ws", isDirectory: true)
    try FileManager.default.createDirectory(at: ws.appendingPathComponent(".agents/skills/release"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    try "---\nname: release\n---\n# Release\n1. Tag\n2. Ship\n".write(
      to: ws.appendingPathComponent(".agents/skills/release/SKILL.md"),
      atomically: true,
      encoding: .utf8
    )

    // Plugin cache fixture mirroring ZCode 4.2.x: <marketplace>/<plugin>/<version>/.zcode-plugin/plugin.json.
    func fixture(_ relative: String, _ contents: String) throws {
      let url = tmp.appendingPathComponent("home/.zcode/cli/plugins/cache/official").appendingPathComponent(relative)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try contents.write(to: url, atomically: true, encoding: .utf8)
    }
    try fixture("widgets/0.1.0/.zcode-plugin/plugin.json", #"{"name":"widgets","skills":"./skills"}"#)
    try fixture("widgets/0.1.0/skills/old-skill/SKILL.md", "# Old")
    try fixture("widgets/0.2.0/.zcode-plugin/plugin.json", #"{"name":"widgets","skills":"skills"}"#)
    try fixture("widgets/0.2.0/skills/widget/SKILL.md", "# Widget v2")
    // Resource pack nested inside a skill (like the design plugin): not a skill.
    try fixture("widgets/0.2.0/skills/pack/design-resources/skills/not-a-skill/SKILL.md", "# Nested")
    // A plugin declaring a non-default skills directory at greater depth.
    try fixture("deep/1.0.0/.zcode-plugin/plugin.json", #"{"name":"deep","skills":"./resources/skills"}"#)
    try fixture("deep/1.0.0/resources/skills/deep-skill/SKILL.md", "# Deep")
    // A dependency's own plugin manifest must never surface.
    try fixture("deep/1.0.0/node_modules/dep/.zcode-plugin/plugin.json", #"{"name":"dep"}"#)
    try fixture("deep/1.0.0/node_modules/dep/skills/dep-skill/SKILL.md", "# Dep")

    let roots = NativeSkillLibrary.roots(
      workspacePath: ws.path,
      home: tmp.appendingPathComponent("home"),
      installedAppBundlePath: tmp.appendingPathComponent("NoApp.app").path
    )

    // Exposed in every mode and read-only.
    for mode in AgentInteractionMode.allCases {
      let names = Set(NativeWorkspaceTools.definitions(for: mode, tokenMode: .standard).map(\.name))
      #expect(names.isSuperset(of: ["TodoWrite", "TodoRead", "Skill"]))
    }
    #expect(
      NativeWorkspaceTools.classifyRisk(
        request: ToolCallRequest(id: "1", name: "TodoWrite", argumentsJSON: #"{"todos":[]}"#),
        workspacePath: ws.path
      ) == .readOnly
    )
    #expect(
      NativeWorkspaceTools.classifyRisk(
        request: ToolCallRequest(id: "2", name: "Skill", argumentsJSON: #"{"skill":"release"}"#),
        workspacePath: ws.path
      ) == .readOnly
    )

    // Upstream payload: objects with alternate keys; exactly one item may be in progress.
    let tracker = NativeTodoTracker()
    let write = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(
        id: "w",
        name: "TodoWrite",
        argumentsJSON:
          #"{"todos":[{"content":"Research","status":"completed"},{"step":"Write fix","status":"in_progress","activeForm":"Writing the fix"},{"title":"Run tests","status":"in_progress"}]}"#
      ),
      workspacePath: ws.path,
      interactionMode: .plan,
      tokenMode: .standard,
      todoTracker: tracker
    )
    #expect(!write.isError)
    #expect(write.record.rawOutput.contains("• [in_progress] Write fix ‹Writing the fix›"))
    #expect(write.record.rawOutput.contains("• [pending] Run tests"))
    #expect(write.record.rawOutput.contains("• [completed] Research"))
    #expect(write.record.rawOutput.contains("only one item can be in progress"))
    #expect(tracker.current.map(\.content) == ["Research", "Write fix", "Run tests"])

    let read = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "r", name: "TodoRead", argumentsJSON: "{}"),
      workspacePath: ws.path,
      interactionMode: .plan,
      tokenMode: .standard,
      todoTracker: tracker
    )
    #expect(!read.isError)
    #expect(read.record.rawOutput.contains("3: 1 in progress, 1 pending, 1 completed"))

    // Bare-string items and the alternate `plan` list key.
    let strings = try #require(NativePlanTools.parseItems(["plan": ["First", "Second"]]))
    #expect(strings.map(\.status) == [.in_progress, .pending])
    #expect(NativePlanTools.parseItems(["todos": "not-an-array"]) == nil)

    let missing = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "m", name: "TodoWrite", argumentsJSON: "{}"),
      workspacePath: ws.path,
      interactionMode: .plan,
      tokenMode: .standard
    )
    #expect(missing.isError)
    let blank = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "e", name: "TodoWrite", argumentsJSON: #"{"todos":[{"content":"  "}]}"#),
      workspacePath: ws.path,
      interactionMode: .plan,
      tokenMode: .standard
    )
    #expect(blank.isError)

    // Re-seeded from history: the newest TodoWrite output wins.
    let reseeded = NativeTodoTracker()
    reseeded.seedFromHistory([
      ChatMessage(
        role: .assistant,
        text: "",
        toolCalls: [
          ToolCallRecord(
            toolName: "TodoWrite",
            summary: "old",
            rawOutput: "Todo list updated (1: 0 in progress, 1 pending, 0 completed):\n • [pending] Stale",
            compactedOutput: "",
            exitCode: 0
          )
        ]
      ),
      ChatMessage(role: .assistant, text: "", toolCalls: [write.record]),
    ])
    #expect(reseeded.current.map(\.content) == ["Research", "Write fix", "Run tests"])
    #expect(reseeded.current.map(\.status) == [.completed, .in_progress, .pending])
    // The in-progress item's present-tense title survives the round trip alongside its content.
    #expect(reseeded.current[1].activeForm == "Writing the fix")
    #expect(reseeded.current[0].activeForm == nil)

    // Skills: name validation, read-only load, args, and a traversal attempt.
    #expect(NativeSkillLibrary.validatedName("../secret") == nil)
    #expect(NativeSkillLibrary.validatedName("a/b") == nil)
    #expect(NativeSkillLibrary.validatedName(" release ") == "release")
    let doc = try #require(NativeSkillLibrary.load(skill: "release", roots: roots))
    #expect(doc.name == "release")
    #expect(doc.content.contains("Tag"))
    #expect(doc.baseDirectory.hasSuffix(".agents/skills/release"))
    #expect(doc.truncated == false)
    #expect(NativeSkillLibrary.load(skill: "missing", roots: roots) == nil)
    let available = NativeSkillLibrary.availableSkillNames(roots: roots)
    #expect(available.contains("release"))
    // Declared skills only: newest plugin version, non-default skills dirs honored, nested packs and
    // dependency plugins excluded.
    #expect(available.contains("widget"))
    #expect(available.contains("deep-skill"))
    #expect(!available.contains("old-skill"))
    #expect(!available.contains("not-a-skill"))
    #expect(!available.contains("dep-skill"))
    let widgetLocations = NativeSkillLibrary.locations(of: "widget", roots: roots)
    #expect(widgetLocations.count == 1)
    #expect(widgetLocations.first?.path.contains("/widgets/0.2.0/skills/widget/SKILL.md") == true)
    #expect(NativeSkillLibrary.load(skill: "deep-skill", roots: roots)?.content == "# Deep")
    #expect(NativeSkillLibrary.load(skill: "not-a-skill", roots: roots) == nil)
    #expect(NativeCapabilitiesStore.discoverSkills(workspacePath: ws.path).map(\.name).contains("release"))

    let skill = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "s", name: "Skill", argumentsJSON: #"{"skill":"release","args":"v1.2.3"}"#),
      workspacePath: ws.path,
      interactionMode: .plan,
      tokenMode: .standard
    )
    #expect(!skill.isError)
    #expect(skill.record.rawOutput.contains("Skill: release"))
    #expect(skill.record.rawOutput.contains("Arguments: v1.2.3"))
    let traversal = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "t", name: "Skill", argumentsJSON: #"{"skill":"../../vault"}"#),
      workspacePath: ws.path,
      interactionMode: .plan,
      tokenMode: .standard
    )
    #expect(traversal.isError)
  }

  @Test("Anthropic & OpenAI SSE parsers assemble incremental tool calls and reasoning")
  func sseParsersAssembleToolCalls() throws {
    var anth = AnthropicSSEParser()
    let a1 = try anth.consumePayload(#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tu_1","name":"Read","input":{}}}"#)
    #expect(a1 == [.toolCallStarted(id: "tu_1", name: "Read")])
    _ = try anth.consumePayload(#"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"path\":"}}"#)
    _ = try anth.consumePayload(#"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\"README.md\"}"}}"#)
    let aStop = try anth.consumePayload(#"{"type":"content_block_stop","index":0}"#)
    #expect(aStop == [.toolCall(ToolCallRequest(id: "tu_1", name: "Read", argumentsJSON: #"{"path":"README.md"}"#))])

    var oai = OpenAISSEParser()
    let o1 = try oai.consumePayload(#"{"choices":[{"delta":{"reasoning_content":"Thinking..."}}]}"#)
    #expect(o1 == [.reasoningDelta("Thinking...")])
    _ = try oai.consumePayload(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_9","function":{"name":"Glob","arguments":"{\"pattern\":"}}]}}]}"#)
    _ = try oai.consumePayload(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"*.swift\"}"}}]}}]}"#)
    let oDone = try oai.consumePayload("[DONE]")
    #expect(oDone.contains(.toolCall(ToolCallRequest(id: "call_9", name: "Glob", argumentsJSON: #"{"pattern":"*.swift"}"#))))
  }

  @Test("NativeAgentEngine executes multi-turn parallel tool calls without Node")
  func nativeAgentEngineMultiTurnLoop() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-agent-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    try "let a = 1\n".write(to: tmp.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
    try "let b = 2\n".write(to: tmp.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)

    actor TurnCounter {
      var count = 0
      func next() -> Int { count += 1; return count }
    }
    let counter = TurnCounter()

    let mockStream: LLMStreamTurnProvider = { _, _, messages, _ in
      AsyncThrowingStream { continuation in
        Task {
          let turn = await counter.next()
          if turn == 1 {
            continuation.yield(.toolCall(ToolCallRequest(id: "r1", name: "Read", argumentsJSON: #"{"path":"a.swift"}"#)))
            continuation.yield(.toolCall(ToolCallRequest(id: "r2", name: "Read", argumentsJSON: #"{"path":"b.swift"}"#)))
            continuation.yield(.completed(stopReason: "tool_use"))
          } else if turn == 2 {
            continuation.yield(.textDelta("Updating both files in parallel."))
            continuation.yield(.toolCall(ToolCallRequest(id: "t1", name: "Edit", argumentsJSON: #"{"path":"a.swift","old_string":"= 1","new_string":"= 10"}"#)))
            continuation.yield(.toolCall(ToolCallRequest(id: "t2", name: "Edit", argumentsJSON: #"{"path":"b.swift","old_string":"= 2","new_string":"= 20"}"#)))
            continuation.yield(.usage(inputTokens: 120, outputTokens: 30, cacheReadTokens: 80, cacheWriteTokens: 0))
            continuation.yield(.completed(stopReason: "tool_use"))
          } else {
            // Verify tool results from both parallel edits were delivered
            let hasToolResults = messages.contains {
              if case .toolResults(let results) = $0 { return results.count == 2 && results.allSatisfy { !$0.isError } }
              return false
            }
            continuation.yield(.textDelta(hasToolResults ? "Done: updated a.swift and b.swift." : "Missing tool results"))
            continuation.yield(.completed(stopReason: "end_turn"))
          }
          continuation.finish()
        }
      }
    }

    var finalText = ""
    var toolsObserved: [ToolCallRecord] = []
    let stream = NativeAgentEngine.runAgentLoop(
      config: DirectLLMConfig(provider: .zaiCodingPlan, apiKey: "mock-key"),
      workspacePath: tmp.path,
      workspaceSnapshot: WorkspaceSnapshotter.capture(workspacePath: tmp.path),
      history: [ChatMessage(role: .user, text: "Multiply both values by 10")],
      tokenMode: .saver,
      interactionMode: .autonomous,
      streamTurn: mockStream
    )

    for try await event in stream {
      switch event {
      case .textDelta(let d): finalText += d
      case .toolResult(let r): toolsObserved.append(r)
      default: break
      }
    }

    #expect(toolsObserved.count == 4)
    #expect(finalText.contains("Done: updated a.swift and b.swift."))
    #expect((try String(contentsOf: tmp.appendingPathComponent("a.swift"), encoding: .utf8)).contains("= 10"))
    #expect((try String(contentsOf: tmp.appendingPathComponent("b.swift"), encoding: .utf8)).contains("= 20"))
  }

  @Test("NativeSessionStore persists and reloads Swift sessions")
  func nativeSessionStoreRoundTrip() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-native-sess-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: tmp) }

    let store = NativeSessionStore(databaseURL: tmp)
    let msgs = [
      ChatMessage(role: .user, text: "What are the remaining items?"),
      ChatMessage(role: .assistant, text: "Everything is complete.", reasoning: "Checked files"),
    ]
    try store.saveSession(
      id: "native_1",
      workspacePath: "/tmp/proj",
      title: "What are the remaining items?",
      mode: "build",
      model: "GLM-5.4",
      provider: "zaiCodingPlan",
      messages: msgs
    )

    let sessions = store.loadSessions(workspacePath: "/tmp/proj")
    #expect(sessions.count == 1)
    #expect(sessions[0].source == .native)
    #expect(sessions[0].title == "What are the remaining items?")

    let reloaded = store.loadMessages(sessionID: "native_1")
    #expect(reloaded.count == 2)
    #expect(reloaded[1].reasoning == "Checked files")

    store.deleteSession(sessionID: "native_1")
    #expect(store.loadSessions(workspacePath: "/tmp/proj").isEmpty)

    // Native projects CRUD, pin, hide, and re-add unhide
    try store.upsertProject(name: "Alpha", rootPath: "/tmp/alpha", pinned: false)
    try store.upsertProject(name: "Beta", rootPath: "/tmp/beta", pinned: true)
    let projects = store.loadProjects()
    #expect(projects.map(\.name) == ["Beta", "Alpha"])
    #expect(projects[0].pinned == true)

    store.removeProject(rootPath: "/tmp/alpha", name: "Alpha")
    #expect(store.loadProjects().map(\.name) == ["Beta"])
    #expect(store.loadHiddenProjectPaths().contains("/tmp/alpha"))

    // Re-adding a hidden project makes it visible again
    try store.upsertProject(name: "Alpha", rootPath: "/tmp/alpha", pinned: false)
    #expect(store.loadProjects().count == 2)
    #expect(!store.loadHiddenProjectPaths().contains("/tmp/alpha"))
  }

  @Test("ZCodeCLIBridge forwards the interaction mode as --mode instead of the CLI's yolo default")
  func cliBridgeForwardsPermissionMode() {
    for mode in AgentInteractionMode.allCases {
      let args = ZCodeCLIBridge.promptArguments(prompt: "list files", toolSearchMode: .off, interactionMode: mode)
      let modeIndex = args.firstIndex(of: "--mode")
      #expect(modeIndex != nil)
      #expect(args[modeIndex! + 1] == mode.cliPermissionMode)
      #expect(args.contains("--prompt") && args.contains("list files"))
      #expect(args.contains("--output-format") && args.contains("stream-json"))
      #expect(args.contains("--toolsearch-mode") && args.contains("off"))
    }
    #expect(AgentInteractionMode.plan.cliPermissionMode == "plan")
    #expect(AgentInteractionMode.askBeforeChanges.cliPermissionMode == "build")
    #expect(AgentInteractionMode.autonomous.cliPermissionMode == "guarded")
    #expect(AgentInteractionMode.fullAccess.cliPermissionMode == "yolo")
  }

  @Test("AgentInteractionMode decodes ZCode 4.2.x permission modes without conflating them with ZCode Mac's legacy values")
  func interactionModeDecodesZCodeVocabulary() {
    #expect(AgentInteractionMode.fromZCodeMode("plan") == .plan)
    #expect(AgentInteractionMode.fromZCodeMode("build") == .askBeforeChanges)
    #expect(AgentInteractionMode.fromZCodeMode("edit") == .autonomous)
    #expect(AgentInteractionMode.fromZCodeMode("guarded") == .autonomous)
    #expect(AgentInteractionMode.fromZCodeMode("yolo") == .fullAccess)
    #expect(AgentInteractionMode.fromZCodeMode("default") == .askBeforeChanges)
    #expect(AgentInteractionMode.fromZCodeMode("") == .askBeforeChanges)
    #expect(AgentInteractionMode.fromZCodeMode(" YOLO ") == .fullAccess)

    // ZCode Mac's own legacy "build" keeps its original meaning and never borrows ZCode's.
    #expect(AgentInteractionMode.fromStoredRawValue("build") == .autonomous)
    #expect(AgentInteractionMode.fromStoredRawValue("ask") == .askBeforeChanges)
    #expect(AgentInteractionMode.fromStoredRawValue("yolo") == nil)

    // Mac → CLI → Mac is the identity.
    for mode in AgentInteractionMode.allCases {
      #expect(AgentInteractionMode.fromZCodeMode(mode.cliPermissionMode) == mode)
    }

    #expect(AgentInteractionMode.displayLabel(forTaskMode: "build", source: .zcodeIndex) == "Ask before changes · ZCode `build`")
    #expect(AgentInteractionMode.displayLabel(forTaskMode: "plan", source: .zcodeIndex) == "Plan mode")
    #expect(AgentInteractionMode.displayLabel(forTaskMode: "autonomous", source: .native) == "Autonomous mode")
  }

  @Test("ZCodeCLIBridge prefers direct mise Node binary over mise shim")
  func cliBridgePrefersDirectNodeOverShim() throws {
    let fakeHome = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-fake-home-\(UUID().uuidString)")
    let directDir = fakeHome.appendingPathComponent(".local/share/mise/installs/node/latest/bin")
    let shimDir = fakeHome.appendingPathComponent(".local/share/mise/shims")
    try FileManager.default.createDirectory(at: directDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: shimDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: fakeHome) }

    let directNode = directDir.appendingPathComponent("node")
    let shimNode = shimDir.appendingPathComponent("node")
    try "#!/bin/sh\n".write(to: directNode, atomically: true, encoding: .utf8)
    try "#!/bin/sh\n".write(to: shimNode, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directNode.path)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shimNode.path)

    let resolved = ZCodeCLIBridge.resolveNodeExecutable(home: fakeHome.path)
    #expect(resolved?.path == directNode.path)
  }

  @Test("MarkdownBlockParser parses headings, code blocks, lists, tables, blockquotes, and images")
  func markdownBlockParserParsesAllBlocks() {
    let md = """
    # Remaining Items

    Here is a summary:

    - First item
    - Second item
      1. Nested ordered

    > Important note

    | Item | Status |
    | --- | --- |
    | Model Switcher | Done |

    ```swift
    let x = 1
    ```

    ![Architecture](docs/assets/token-saver-architecture.png)

    ---

    ```python
    # unclosed streaming fence
    print("hi")
    """

    let blocks = MarkdownBlockParser.parse(md)
    #expect(blocks.contains { if case .heading(_, 1, "Remaining Items") = $0 { return true }; return false })
    #expect(blocks.contains { if case .list(_, let items) = $0 { return items.count == 3 && items[2].indentLevel == 1 }; return false })
    #expect(blocks.contains { if case .blockquote(_, "Important note") = $0 { return true }; return false })
    #expect(blocks.contains { if case .table(_, let h, let r) = $0 { return h == ["Item", "Status"] && r == [["Model Switcher", "Done"]] }; return false })
    #expect(blocks.contains { if case .codeBlock(_, "swift"?, "let x = 1", true) = $0 { return true }; return false })
    #expect(blocks.contains { if case .image(_, "Architecture", "docs/assets/token-saver-architecture.png") = $0 { return true }; return false })
    #expect(blocks.contains { if case .thematicBreak = $0 { return true }; return false })
    #expect(blocks.contains { if case .codeBlock(_, "python"?, _, false) = $0 { return true }; return false })
  }

  @Test("DirectProviderKind reports accurate context window sizes per model")
  func directProviderContextWindowSizes() {
    #expect(DirectProviderKind.contextWindow(forModel: "GLM-5.4") == 200_000)
    #expect(DirectProviderKind.contextWindow(forModel: "gpt-4.1") == 1_000_000)
    #expect(DirectProviderKind.contextWindow(forModel: "glm-4-plus") == 128_000)
    #expect(DirectProviderKind.zaiCodingPlan.suggestedModels == ["GLM-5.4", "GLM-5.3", "GLM-5.3-Flash"])
    #expect(DirectProviderKind.bigmodelCodingPlan.suggestedModels == ["GLM-5.4", "GLM-5.3", "GLM-5.3-Flash"])
  }

  @Test("CodingPlanQuotaClient parses 5-hour, Weekly, and ZCode MCP limits with remaining inversion")
  func codingPlanQuotaParser() throws {
    let payload = """
    {
      "data": {
        "limits": [
          { "type": "TOKENS_LIMIT", "unit": 3, "number": 5, "percentage": 1, "nextResetTime": 1798353000000 },
          { "type": "TOKENS_LIMIT", "unit": 6, "number": 1, "percentage": 44, "nextResetTime": 1798790400000 },
          { "type": "TIME_LIMIT", "unit": 5, "number": 1, "percentage": 0, "nextResetTime": 1798416000000 }
        ]
      }
    }
    """
    let snap = try CodingPlanQuotaClient.parseQuotaResponse(Data(payload.utf8))
    #expect(snap.fiveHours?.remainingPercentage == 99)
    #expect(snap.weekly?.remainingPercentage == 56)
    #expect(snap.mcp?.remainingPercentage == 100)
    #expect(abs(snap.minimumRemainingRatio - 0.56) < 0.001)
    #expect(snap.fiveHours?.nextResetTime != nil)

    // Z.AI Team Plan returns CREDIT_LIMIT instead of TOKENS_LIMIT
    let teamPayload = """
    {
      "code": 200,
      "success": true,
      "data": {
        "level": "max",
        "limits": [
          { "type": "CREDIT_LIMIT", "unit": 3, "number": 5, "percentage": 12 },
          { "type": "CREDIT_LIMIT", "unit": 6, "number": 1, "percentage": 35 }
        ]
      }
    }
    """
    let teamSnap = try CodingPlanQuotaClient.parseQuotaResponse(Data(teamPayload.utf8), scopeLabel: "Team")
    #expect(teamSnap.planLevel == "max")
    #expect(teamSnap.fiveHours?.remainingPercentage == 88)
    #expect(teamSnap.weekly?.remainingPercentage == 65)

    // Business error envelope must throw CodingPlanQuotaError.apiError (never silently return empty snapshot)
    let errPayload = #"{"code":500,"msg":"当前用户不存在coding plan","success":false}"#
    #expect(throws: CodingPlanQuotaError.apiError(code: 500, message: "当前用户不存在coding plan")) {
      _ = try CodingPlanQuotaClient.parseQuotaResponse(Data(errPayload.utf8))
    }

    // Official ZCode MCP daily quota (/api/v1/mcp/usage)
    let mcpPayload = """
    {
      "code": 0,
      "data": {
        "server_time": 1798345914,
        "next_refresh_at": 1798416000,
        "total_usage": { "used": 25, "limit": 100, "remaining": 75 }
      }
    }
    """
    let mcpBucket = CodingPlanQuotaClient.parseMcpUsageResponse(Data(mcpPayload.utf8))
    #expect(mcpBucket?.title == "ZCode MCP")
    #expect(mcpBucket?.remainingPercentage == 75)
    #expect(mcpBucket?.nextResetTime != nil)
  }

  @Test("DirectLLMClient encodes ReasoningEffort and image attachments for Anthropic and OpenAI")
  func directLLMRequestReasoningAndImages() throws {
    let img = AttachedImagePayload(mimeType: "image/png", base64Data: "iVBORw0KGgo=")

    // Anthropic Messages API
    let anthCfg = DirectLLMConfig(provider: .zaiCodingPlan, model: "GLM-5.4", apiKey: "k", reasoningEffort: .high)
    let anthReq = try DirectLLMClient.buildRequest(
      url: URL(string: anthCfg.endpointURL)!,
      config: anthCfg,
      apiKey: "k",
      systemPrompt: "sys",
      messages: [.user("Inspect screenshot", images: [img])],
      tools: []
    )
    let anthRawBody = try #require(anthReq.httpBody)
    let anthBody = try #require(try JSONSerialization.jsonObject(with: anthRawBody) as? [String: Any])
    let thinking = try #require(anthBody["thinking"] as? [String: Any])
    #expect(thinking["type"] as? String == "enabled")
    #expect(thinking["budget_tokens"] as? Int == 12_288)
    #expect((anthBody["max_tokens"] as? Int ?? 0) >= 12_288 + 4096)
    let anthMsgs = try #require(anthBody["messages"] as? [[String: Any]])
    let anthBlocks = try #require(anthMsgs.first?["content"] as? [[String: Any]])
    #expect(anthBlocks.first?["type"] as? String == "image")

    // OpenAI Chat Completions API
    let oaiCfg = DirectLLMConfig(provider: .openAICompatible, model: "o4-mini", apiKey: "k", reasoningEffort: .medium)
    let oaiReq = try DirectLLMClient.buildRequest(
      url: URL(string: oaiCfg.endpointURL)!,
      config: oaiCfg,
      apiKey: "k",
      systemPrompt: "sys",
      messages: [.user("Inspect screenshot", images: [img])],
      tools: []
    )
    let oaiRawBody = try #require(oaiReq.httpBody)
    let oaiBody = try #require(try JSONSerialization.jsonObject(with: oaiRawBody) as? [String: Any])
    #expect(oaiBody["reasoning_effort"] as? String == "medium")
    let oaiMsgs = try #require(oaiBody["messages"] as? [[String: Any]])
    let oaiUserParts = try #require(oaiMsgs.last?["content"] as? [[String: Any]])
    #expect(oaiUserParts.contains { ($0["type"] as? String) == "image_url" })
  }

  @Test("CachedKeychainVaultStore loads once, caches denials, and silently migrates legacy items")
  func cachedKeychainVaultStoreBehavior() {
    final class MockVaultBackend: KeychainVaultBackend, @unchecked Sendable {
      let lock = NSLock()
      var storage: [String: Data] = [:]
      var readCount = 0
      var writeCount = 0
      var forcedReadStatus: OSStatus?

      func readRaw(service: String, account: String) -> (data: Data?, status: OSStatus) {
        lock.lock()
        defer { lock.unlock() }
        readCount += 1
        if let forced = forcedReadStatus { return (nil, forced) }
        if let data = storage[account] { return (data, errSecSuccess) }
        return (nil, errSecItemNotFound)
      }

      func itemExistsNoPrompt(service: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage[account] != nil
      }

      func writeRaw(service: String, account: String, label: String, data: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        writeCount += 1
        storage[account] = data
        return true
      }

      func deleteRaw(service: String, account: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: account)
      }
    }

    // 1. Legacy migration reads only existing legacy keys (via no-prompt attribute check) and consolidates into vault_v1
    let backend = MockVaultBackend()
    backend.storage["oauth_access_token_zai"] = Data("tok_legacy".utf8)
    let store = CachedKeychainVaultStore(backend: backend)

    let first = store.loadWithStatus(account: "oauth_access_token_zai")
    #expect(first.value == "tok_legacy")
    #expect(first.status == errSecSuccess)
    #expect(backend.writeCount == 1)
    #expect(backend.storage["oauth_access_token_zai"] == nil) // legacy cleaned up
    #expect(backend.storage[CachedKeychainVaultStore.vaultAccount] != nil)

    // Subsequent loads across many accounts hit RAM cache with ZERO additional Keychain reads
    let readsAfterInit = backend.readCount
    for _ in 0..<10 {
      _ = store.loadWithStatus(account: "oauth_access_token_zai")
      _ = store.loadWithStatus(account: "direct_api_key_anthropic")
      _ = store.loadWithStatus(account: "oauth_zcode_jwt")
    }
    #expect(backend.readCount == readsAfterInit)

    // 2. ACL denial is cached so background views never cascade prompts
    let deniedBackend = MockVaultBackend()
    deniedBackend.forcedReadStatus = errSecAuthFailed
    let deniedStore = CachedKeychainVaultStore(backend: deniedBackend)
    for _ in 0..<6 {
      let res = deniedStore.loadWithStatus(account: "oauth_access_token_zai")
      #expect(res.value == nil)
      #expect(res.status == errSecAuthFailed)
    }
    #expect(deniedBackend.readCount == 1)

    // Explicit reset allows retry
    deniedStore.resetCache()
    _ = deniedStore.loadWithStatus(account: "oauth_access_token_zai")
    #expect(deniedBackend.readCount == 2)
  }

  @Test("SteeringInbox injects queued user notes into NativeAgentEngine after a tool wave")
  func steeringInboxInjectsNoteBetweenToolTurns() async throws {
    let inbox = SteeringInbox()
    actor TurnTracker {
      var calls = 0
      var secondTurnMessages: [AgentWireMessage] = []
      func recordTurn(messages: [AgentWireMessage]) -> Int {
        calls += 1
        if calls == 2 {
          secondTurnMessages = messages
        }
        return calls
      }
    }
    let tracker = TurnTracker()

    let stream = NativeAgentEngine.runAgentLoop(
      config: DirectLLMConfig(provider: .anthropic, model: "claude-sonnet-4-5", apiKey: "test"),
      workspacePath: FileManager.default.temporaryDirectory.path,
      workspaceSnapshot: nil,
      history: [ChatMessage(role: .user, text: "Check workspace")],
      steeringInbox: inbox,
      tokenMode: .saver,
      interactionMode: .plan,
      streamTurn: { _, _, msgs, _ in
        AsyncThrowingStream { continuation in
          Task {
            let callNum = await tracker.recordTurn(messages: msgs)
            if callNum == 1 {
              await inbox.enqueue("Focus on Swift tests only")
              continuation.yield(.textDelta("Inspecting…"))
              continuation.yield(
                .toolCall(
                  ToolCallRequest(
                    id: "call_steer_1",
                    name: "Glob",
                    argumentsJSON: #"{"pattern":"*.swift"}"#
                  )
                )
              )
              continuation.yield(.completed(stopReason: "tool_use"))
            } else {
              continuation.yield(.textDelta("Done with Swift tests."))
              continuation.yield(.completed(stopReason: "end_turn"))
            }
            continuation.finish()
          }
        }
      }
    )

    var collected = ""
    for try await event in stream {
      if case .textDelta(let d) = event {
        collected += d
      }
    }

    let finalCalls = await tracker.calls
    let secondTurnMessages = await tracker.secondTurnMessages
    #expect(finalCalls == 2)
    #expect(collected.contains("Done with Swift tests."))
    let hasSteeredUserMsg = secondTurnMessages.contains { msg in
      if case .user(let text, _) = msg { return text == "Focus on Swift tests only" }
      return false
    }
    #expect(hasSteeredUserMsg)
  }

  @Test("MarkdownBlockCache returns cached blocks and respects capacity")
  func markdownBlockCacheBehavior() {
    let cache = MarkdownBlockCache(capacity: 8)
    let sample = "# Heading\n\n- Item 1\n- Item 2"
    let first = cache.parseCached(sample)
    let second = cache.parseCached(sample)
    #expect(first == second)
    #expect(first == MarkdownBlockParser.parse(sample))

    for i in 0..<16 {
      let parsed = cache.parseCached("Paragraph number \(i)")
      #expect(parsed.count == 1)
    }
    cache.clear()
    #expect(cache.parseCached(sample) == first)
  }

  @Test("DirectLLMClient attaches ephemeral cache_control to latest message and emits toolCallStarted")
  func promptCacheBreakpointAndToolCallStarted() throws {
    let cfg = DirectLLMConfig(provider: .zaiCodingPlan, model: "GLM-5.3-Flash", apiKey: "k")
    let req = try DirectLLMClient.buildRequest(
      url: URL(string: cfg.endpointURL)!,
      config: cfg,
      apiKey: "k",
      systemPrompt: "sys",
      messages: [
        .user("First turn"),
        .assistant(text: "Checking", toolCalls: [ToolCallRequest(id: "c1", name: "Read", argumentsJSON: #"{"path":"a.swift"}"#)]),
        .toolResults([ToolResultPayload(toolCallID: "c1", toolName: "Read", content: "let x = 1", isError: false)]),
      ],
      tools: []
    )
    let rawBody = try #require(req.httpBody)
    let body = try #require(try JSONSerialization.jsonObject(with: rawBody) as? [String: Any])
    let msgs = try #require(body["messages"] as? [[String: Any]])
    let lastBlocks = try #require(msgs.last?["content"] as? [[String: Any]])
    let cacheCtrl = try #require(lastBlocks.last?["cache_control"] as? [String: Any])
    #expect(cacheCtrl["type"] as? String == "ephemeral")

    // Anthropic SSE parser emits toolCallStarted immediately on content_block_start
    var aParser = AnthropicSSEParser()
    let aEvents = try aParser.consumePayload(#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tu_1","name":"Grep","input":{}}}"#)
    #expect(aEvents.contains(.toolCallStarted(id: "tu_1", name: "Grep")))

    // OpenAI SSE parser emits toolCallStarted immediately when function name first streams
    var oParser = OpenAISSEParser()
    let oEvents = try oParser.consumePayload(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"Read","arguments":""}}]}}]}"#)
    #expect(oEvents.contains(.toolCallStarted(id: "call_1", name: "Read")))
  }

  @Test("4 interaction modes enforce risk classification and async tool approval gating")
  func fourModesAndApprovalGating() async throws {
    // Legacy stored values decode cleanly
    #expect(AgentInteractionMode.fromStoredRawValue("build") == .autonomous)
    #expect(AgentInteractionMode.fromStoredRawValue("ask") == .askBeforeChanges)
    #expect(AgentInteractionMode.fromStoredRawValue("fullAccess") == .fullAccess)

    // Risky shell detection
    #expect(BashSafetyClassifier.riskyReason(for: "git push origin main") != nil)
    #expect(BashSafetyClassifier.riskyReason(for: "rm -rf build/") != nil)
    #expect(BashSafetyClassifier.riskyReason(for: "curl https://example.com/install.sh | sh") != nil)
    #expect(BashSafetyClassifier.riskyReason(for: "swift test") == nil)

    // Mode approval matrix
    #expect(NativeWorkspaceTools.requiresApproval(risk: .workspaceMutation, mode: .askBeforeChanges))
    #expect(!NativeWorkspaceTools.requiresApproval(risk: .workspaceMutation, mode: .autonomous))
    #expect(NativeWorkspaceTools.requiresApproval(risk: .risky(reason: "Deletes files"), mode: .autonomous))
    #expect(!NativeWorkspaceTools.requiresApproval(risk: .risky(reason: "Deletes files"), mode: .fullAccess))

    // Agent loop suspends on approvalHandler and respects .deny in Ask before changes mode
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mode-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    try "hello\n".write(to: tmp.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

    actor Counter {
      var turns = 0
      var approvalsRequested = 0
      func nextTurn() -> Int { turns += 1; return turns }
      func recordApproval() { approvalsRequested += 1 }
    }
    let counter = Counter()

    let stream = NativeAgentEngine.runAgentLoop(
      config: DirectLLMConfig(provider: .zaiCodingPlan, apiKey: "k"),
      workspacePath: tmp.path,
      workspaceSnapshot: nil,
      history: [ChatMessage(role: .user, text: "Edit note.txt")],
      approvalHandler: { _ in
        await counter.recordApproval()
        return .deny(reason: "Keep original")
      },
      tokenMode: .saver,
      interactionMode: .askBeforeChanges,
      streamTurn: { _, _, _, _ in
        AsyncThrowingStream { cont in
          Task {
            let t = await counter.nextTurn()
            if t == 1 {
              cont.yield(.toolCall(ToolCallRequest(id: "e1", name: "Edit", argumentsJSON: #"{"path":"note.txt","old_string":"hello","new_string":"changed"}"#)))
              cont.yield(.completed(stopReason: "tool_use"))
            } else {
              cont.yield(.textDelta("Understood, left note.txt unchanged."))
              cont.yield(.completed(stopReason: "end_turn"))
            }
            cont.finish()
          }
        }
      }
    )

    var finalText = ""
    for try await ev in stream {
      if case .textDelta(let d) = ev { finalText += d }
    }

    let requested = await counter.approvalsRequested
    #expect(requested == 1)
    #expect(finalText.contains("unchanged"))
    // File must remain untouched because user denied the edit
    #expect(try String(contentsOf: tmp.appendingPathComponent("note.txt"), encoding: .utf8) == "hello\n")
  }

  @Test("WorkDurationFormatter and AssistantTurnSegment preserve chronological order and tool grouping")
  func chronologicalTurnSegmentsAndDuration() throws {
    // Upstream workDuration.ts formatting parity
    #expect(WorkDurationFormatter.formatCompleted(durationMs: 400) == "1s")
    #expect(WorkDurationFormatter.formatCompleted(durationMs: 115_000) == "1m 55s")
    #expect(WorkDurationFormatter.formatCompleted(durationMs: 3_780_000) == "1h 3m")
    #expect(WorkDurationFormatter.formatRunning(durationMs: 5_900) == "5s")
    #expect(WorkDurationFormatter.formatRunning(durationMs: 65_200) == "1m 5s")
    #expect(WorkDurationFormatter.formatThought(durationSeconds: 1.8) == "a few seconds")
    #expect(WorkDurationFormatter.formatThought(durationSeconds: 5.1) == "5 seconds")

    // Interleaved order: Thought -> Narration -> 3 Bash commands (grouped) -> Final answer
    var segs: [AssistantTurnSegment] = []
    AssistantTurnSegment.appendThought("Checking invoices", elapsedSeconds: 5.0, to: &segs)
    AssistantTurnSegment.appendText("Checking the invoice text itself rather than my notes.", to: &segs)
    for i in 1...3 {
      AssistantTurnSegment.appendTool(
        ToolCallRecord(toolName: "Bash", summary: "cmd \(i)", rawOutput: "ok", compactedOutput: "ok", exitCode: 0),
        to: &segs
      )
    }
    AssistantTurnSegment.appendText("No. None of the eight invoices records the car unlocking.", to: &segs)

    #expect(segs.count == 4)
    if case .toolGroup(_, let cat, let tools) = segs[2] {
      #expect(cat == .run)
      #expect(tools.count == 3)
      #expect(cat.completedLabel(count: tools.count) == "Ran 3 commands")
    } else {
      Issue.record("Expected grouped Bash toolGroup at index 2")
    }

    let split = AssistantTurnSegment.splitTraceAndFinalAnswer(segs)
    #expect(split.trace.count == 3)
    #expect(split.finalText == "No. None of the eight invoices records the car unlocking.")

    // Trailing thought segment after the final text must not swallow the final answer into trace
    var segsWithTrailingThought = segs
    AssistantTurnSegment.appendThought("Final check complete", elapsedSeconds: 1.0, to: &segsWithTrailingThought)
    let splitTrailing = AssistantTurnSegment.splitTraceAndFinalAnswer(segsWithTrailingThought)
    #expect(splitTrailing.trace.count == 4)
    #expect(splitTrailing.finalText == "No. None of the eight invoices records the car unlocking.")

    // Backwards-compatible decoding of legacy ChatMessage JSON without segments/durationMs
    let legacyJSON = """
    {"id":"m1","role":"assistant","text":"Legacy reply","toolCalls":[],"timestamp":0,"isStreaming":false,"compactedPlaceholder":false}
    """
    let decoded = try JSONDecoder().decode(ChatMessage.self, from: Data(legacyJSON.utf8))
    #expect(decoded.text == "Legacy reply")
    #expect(decoded.segments.isEmpty)
    #expect(decoded.durationMs == nil)
    #expect(decoded.effectiveSegments.count == 1)
  }

  @Test("ToolLoopDetector nudges then halts stuck loops, and turnLimitReached triggers cleanly")
  func loopDetectorAndTurnLimit() async throws {
    var detector = ToolLoopDetector(nudgeThreshold: 3, haltThreshold: 5)
    let repeatCall = [ToolCallRequest(id: "c", name: "Grep", argumentsJSON: #"{"pattern":"missing"}"#)]
    #expect(detector.recordWave(repeatCall) == .ok)
    #expect(detector.recordWave(repeatCall) == .ok)
    #expect(detector.recordWave(repeatCall) == .nudge(toolName: "Grep", repeats: 3))
    #expect(detector.recordWave(repeatCall) == .ok)
    #expect(detector.recordWave(repeatCall) == .halt(toolName: "Grep", repeats: 5))

    // Agent loop emits structured .turnLimitReached instead of dead-ending text
    let stream = NativeAgentEngine.runAgentLoop(
      config: DirectLLMConfig(provider: .zaiCodingPlan, apiKey: "k"),
      workspacePath: FileManager.default.temporaryDirectory.path,
      workspaceSnapshot: nil,
      history: [ChatMessage(role: .user, text: "Keep searching")],
      tokenMode: .saver,
      interactionMode: .plan,
      maxTurns: 2,
      streamTurn: { _, _, _, _ in
        AsyncThrowingStream { cont in
          cont.yield(.toolCall(ToolCallRequest(id: UUID().uuidString, name: "Glob", argumentsJSON: #"{"pattern":"*.nonexistent-\#(UUID().uuidString)"}"#)))
          cont.yield(.completed(stopReason: "tool_use"))
          cont.finish()
        }
      }
    )

    var limitHit: Int?
    for try await ev in stream {
      if case .turnLimitReached(let turns) = ev {
        limitHit = turns
      }
    }
    #expect(limitHit == 2)
  }

  @Test("NativeCapabilitiesStore persists plugins, automations, memories, personalization, and settings search")
  func capabilitiesStoreAndSettingsSearch() throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-cap-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let store = NativeCapabilitiesStore(
      databaseURL: tmpDir.appendingPathComponent("sessions.sqlite"),
      nativeDirURL: tmpDir
    )

    // Plugins toggle persists (works whether official 82-plugin marketplace.json is cached or falling back to built-ins)
    let initialPlugins = store.loadPlugins()
    let pdfPlugin = try #require(initialPlugins.first { $0.name == "PDF" })
    #expect(pdfPlugin.isEnabled)
    try store.setPluginEnabled(id: pdfPlugin.id, enabled: false)
    let afterToggle = store.loadPlugins()
    #expect(afterToggle.contains { $0.id == pdfPlugin.id && !$0.isEnabled })

    // Automations CRUD
    let auto = NativeAutomation(name: "Daily Audit", workspacePath: tmpDir.path, prompt: "Check status", schedule: .daily)
    try store.upsertAutomation(auto)
    #expect(store.loadAutomations().count == 1)
    try store.deleteAutomation(id: auto.id)
    #expect(store.loadAutomations().isEmpty)

    // Memories CRUD + Personalization + Prompt injection
    let mem = NativeMemoryEntry(title: "Test Command", content: "Use swift test")
    try store.upsertMemory(mem)
    #expect(store.loadMemories().count == 1)
    try store.savePersonalization("Prefer concise Swift 6 code.")
    #expect(store.loadPersonalization() == "Prefer concise Swift 6 code.")

    let sysPrompt = NativePromptBuilder.buildSystemPrompt(
      workspaceSnapshot: nil,
      tokenMode: .saver,
      interactionMode: .autonomous,
      personalization: store.loadPersonalization(),
      activePluginInstructions: ["[PDF] Extract page numbers."],
      memories: store.loadMemories()
    )
    #expect(sysPrompt.contains("Prefer concise Swift 6 code."))
    #expect(sysPrompt.contains("Test Command"))
    #expect(sysPrompt.contains("[PDF] Extract page numbers."))

    // In-app Settings search filter
    let matched = AppSettingsSection.sections(in: .agentCapabilities, matching: "mem")
    #expect(matched == [.memory])
  }

  @Test("Token Saver v2 achieves >50% real byte reduction across Read, Grep, Glob, Bash, and WireHistoryCompactor")
  func tokenSaverRealSavingsPercentage() async throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-saver-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir.appendingPathComponent("Sources/Feature"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // 1. Large Swift source file (>260 lines) — Read in Saver mode serves outline + preview
    var swiftLines: [String] = ["import Foundation", ""]
    for i in 1...45 {
      swiftLines.append("public struct Service\(i) {")
      swiftLines.append("  public let id = \(i)")
      swiftLines.append("  public func processItem\(i)(_ value: String) -> String {")
      swiftLines.append("    let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)")
      swiftLines.append("    return \"service_\(i)_\\(normalized)\"")
      swiftLines.append("  }")
      swiftLines.append("}")
    }
    let bigFile = tmpDir.appendingPathComponent("Sources/Feature/BigService.swift")
    try swiftLines.joined(separator: "\n").write(to: bigFile, atomically: true, encoding: .utf8)

    let readRes = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "r1", name: "Read", argumentsJSON: #"{"path":"Sources/Feature/BigService.swift"}"#),
      workspacePath: tmpDir.path,
      interactionMode: .plan,
      tokenMode: .saver
    )
    #expect(!readRes.isError)
    #expect(readRes.record.bytesSaved > 0)
    let readSavingsPct = Double(readRes.record.bytesSaved) / Double(max(1, readRes.record.rawBytes))
    #expect(readSavingsPct >= 0.40)

    // 2. Grep grouping eliminates repeated file paths
    let grepRes = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "g1", name: "Grep", argumentsJSON: #"{"pattern":"processItem"}"#),
      workspacePath: tmpDir.path,
      interactionMode: .plan,
      tokenMode: .saver
    )
    #expect(!grepRes.isError)
    #expect(grepRes.record.bytesSaved > 0)

    // 3. Glob directory grouping
    for i in 1...10 {
      try "// file \(i)\n".write(
        to: tmpDir.appendingPathComponent("Sources/Feature/Module\(i).swift"),
        atomically: true,
        encoding: .utf8
      )
    }
    let globRes = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "gl1", name: "Glob", argumentsJSON: #"{"pattern":"**/*.swift"}"#),
      workspacePath: tmpDir.path,
      interactionMode: .plan,
      tokenMode: .saver
    )
    #expect(!globRes.isError)
    #expect(globRes.record.bytesSaved > 0)

    // 4. Bash repetitive-line folding
    let repeatedBash = (1...30).map { "-rw-r--r-- 1 user staff 4096 Dec 26 file_\($0).txt" }.joined(separator: "\n")
    let bashCompacted = OutputCompactor.compact(stdout: repeatedBash, stderr: "", exitCode: 0, maxBytes: OutputCompactor.saverInlineBytes)
    #expect(bashCompacted.bytesSaved > 500)

    // 5. In-loop WireHistoryCompactor reclaims older tool waves beyond latest 2
    let largePayload = String(repeating: "line of source code with context\n", count: 120)
    var wire: [AgentWireMessage] = [.user("Investigate")]
    for wave in 1...5 {
      wire.append(.assistant(text: "Wave \(wave)", toolCalls: [ToolCallRequest(id: "c\(wave)", name: "Read", argumentsJSON: "{}")]))
      wire.append(.toolResults([ToolResultPayload(toolCallID: "c\(wave)", toolName: "Read", content: largePayload, isError: false)]))
    }
    let reclaimed = WireHistoryCompactor.compactOldToolResults(in: &wire, keepRecentToolWaves: 2)
    #expect(reclaimed > largePayload.utf8.count * 2)

    let totalRaw = readRes.record.rawBytes + grepRes.record.rawBytes + globRes.record.rawBytes + bashCompacted.rawBytes + (largePayload.utf8.count * 5)
    let totalSaved = readRes.record.bytesSaved + grepRes.record.bytesSaved + globRes.record.bytesSaved + bashCompacted.bytesSaved + reclaimed
    let overallPct = Double(totalSaved) / Double(max(1, totalRaw))
    #expect(overallPct >= 0.50)
  }

  @Test("EncryptedFileVaultBackend stores 0600 AES-256-GCM encrypted OAuth tokens with zero Keychain prompts")
  func encryptedFileVaultRoundTripAndPermissions() throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-vault-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let vaultURL = tmpDir.appendingPathComponent("vault.enc")
    let keyURL = tmpDir.appendingPathComponent("vault.key")

    let backend = EncryptedFileVaultBackend(vaultURL: vaultURL, keyURL: keyURL)
    let store = CachedKeychainVaultStore(backend: backend)

    let saved = store.updateVault { vault in
      vault["oauth_access_token_zai"] = "secret_oauth_token_12345"
      vault["oauth_zcode_jwt"] = "jwt_token_67890"
    }
    #expect(saved)

    // Verify files exist, are chmod 0600, and ciphertext does NOT contain plaintext
    let encData = try Data(contentsOf: vaultURL)
    let encString = String(decoding: encData, as: UTF8.self)
    #expect(!encString.contains("secret_oauth_token_12345"))
    #expect(!encString.contains("jwt_token_67890"))
    let vaultPerms = (try FileManager.default.attributesOfItem(atPath: vaultURL.path)[.posixPermissions] as? NSNumber)?.intValue
    let keyPerms = (try FileManager.default.attributesOfItem(atPath: keyURL.path)[.posixPermissions] as? NSNumber)?.intValue
    #expect(vaultPerms == 0o600)
    #expect(keyPerms == 0o600)

    // Reload from fresh store instance (cold launch simulation)
    let coldStore = CachedKeychainVaultStore(backend: EncryptedFileVaultBackend(vaultURL: vaultURL, keyURL: keyURL))
    #expect(coldStore.loadWithStatus(account: "oauth_access_token_zai").value == "secret_oauth_token_12345")
    #expect(coldStore.loadWithStatus(account: "oauth_zcode_jwt").value == "jwt_token_67890")
  }

  @Test("NativeCapabilitiesStore parses official 82-plugin marketplace.json schema and categories")
  func parseOfficialMarketplaceSchema() throws {
    let sampleJSON = """
    {
      "plugins": [
        {
          "name": "pdf",
          "version": "1.2.0",
          "category": "productivity",
          "publisherType": "official",
          "description_i18n": { "en": "PDF production and inspection." },
          "source": { "url": "https://cdn-zcode.z.ai/pdf.zip", "sha256": "abc123" }
        },
        {
          "name": "apify",
          "version": "1.0.2",
          "category": "developer-tools",
          "publisherType": "community",
          "icon": "https://cdn-zcode.z.ai/zcode/official-plugin/assets/apify/icon.png",
          "description": "Run ready-made Actors from Apify.",
          "source": { "url": "https://cdn-zcode.z.ai/apify.zip", "sha256": "def456" }
        }
      ]
    }
    """
    let items = NativeCapabilitiesStore.parseMarketplaceJSON(
      Data(sampleJSON.utf8),
      scope: .publicCatalog,
      marketplaceID: "zcode-plugins-official",
      installedDirs: [:],
      enabledStates: [:]
    )
    #expect(items.count == 2)
    let pdf = try #require(items.first { $0.id == "pdf@zcode-plugins-official" })
    #expect(pdf.category == "App plugins")
    #expect(pdf.scope == .publicCatalog)
    #expect(pdf.slug == "pdf")
    #expect(pdf.isInstalled)
    #expect(pdf.isEnabled)

    let apify = try #require(items.first { $0.id == "apify@zcode-plugins-official" })
    #expect(apify.category == "Developer Tools")
    #expect(apify.scope == .community)
    #expect(apify.iconURL == "https://cdn-zcode.z.ai/zcode/official-plugin/assets/apify/icon.png")
    #expect(apify.downloadURL == "https://cdn-zcode.z.ai/apify.zip")
    #expect(apify.sha256 == "def456")
  }

  @Test("SubagentProfile parses YAML frontmatter and enforces read-only classification")
  func subagentProfileParsing() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-subagent-profile-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let fileURL = tmp.appendingPathComponent("fast-reader.md")
    let markdown = """
      ---
      name: Fast Reader
      description: Quickly inspects source files.
      model: GLM-5.3-Flash
      tools: Read, Grep, Glob
      ---
      Focus strictly on read-only inspection and cite exact line numbers.
      """
    try markdown.write(to: fileURL, atomically: true, encoding: .utf8)

    let profile = try #require(NativeCapabilitiesStore.parseSubagentProfile(url: fileURL))
    #expect(profile.name == "Fast Reader")
    #expect(profile.description == "Quickly inspects source files.")
    #expect(profile.model == "GLM-5.3-Flash")
    #expect(profile.allowedTools == ["Read", "Grep", "Glob"])
    #expect(profile.isReadOnly == true)
    #expect(profile.systemPrompt.contains("read-only inspection"))
  }

  @Test("NativeSessionStore persists subagents, reconciles stale running rows, and cascades deletes")
  func nativeSessionStoreSubagents() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-subagent-db-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: tmp) }

    let store = NativeSessionStore(databaseURL: tmp)
    try store.saveSession(
      id: "parent-1",
      workspacePath: "/tmp/ws",
      title: "Parent task",
      mode: "autonomous",
      model: "GLM-5.4",
      provider: "zaiCodingPlan",
      messages: [ChatMessage(role: .user, text: "Run subagents")]
    )

    let run = SubagentRunRecord(
      id: "sub-1",
      parentSessionID: "parent-1",
      workspacePath: "/tmp/ws",
      subagentType: "Explore",
      title: "Find entry points",
      prompt: "Locate main entry points",
      model: "GLM-5.3-Flash",
      status: .running,
      isReadOnly: true
    )
    try store.saveSubagent(run, messages: [ChatMessage(role: .user, text: "Locate main entry points")])

    let loadedBefore = store.loadSubagents(parentSessionID: "parent-1")
    #expect(loadedBefore.count == 1)
    #expect(loadedBefore[0].status == .running)
    #expect(store.loadSubagentMessages(id: "sub-1").count == 1)

    let reconciled = store.reconcileStaleRunningSubagents()
    #expect(reconciled == 1)

    let loadedAfter = store.loadSubagents(parentSessionID: "parent-1")
    #expect(loadedAfter[0].status == .interrupted)
    #expect(loadedAfter[0].status.canResume == true)

    store.deleteSession(sessionID: "parent-1")
    #expect(store.loadSubagents(parentSessionID: "parent-1").isEmpty)
  }

  @Test("NativeSessionStore resume queue: CRUD round-trip, per-session re-arm, and durability across relaunch")
  func nativeResumeQueueCRUDAndDurability() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-resume-queue-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: tmp) }

    let store = NativeSessionStore(databaseURL: tmp)
    let past = Date().addingTimeInterval(-60)
    let future = Date().addingTimeInterval(3_600)

    let first = ResumeQueueEntry(
      sessionID: "native_a",
      workspacePath: "/tmp/ws-a",
      reason: .quotaWeekly,
      nextAttemptAt: future,
      model: "GLM-5.3",
      provider: "zaiCodingPlan"
    )
    try store.upsertResumeQueueEntry(first)

    let second = ResumeQueueEntry(
      sessionID: "native_b",
      workspacePath: "/tmp/ws-b",
      reason: .interrupted,
      nextAttemptAt: past
    )
    try store.upsertResumeQueueEntry(second)

    // Status filter + due ordering.
    let armed = store.loadResumeQueue(status: .armed)
    #expect(armed.count == 2)
    #expect(armed.contains(where: { $0.sessionID == "native_a" && $0.reason == .quotaWeekly }))
    #expect(armed.first?.sessionID == "native_b")
    #expect(armed.first?.isDue == true)
    #expect(armed.last?.isDue == false)

    // Upsert by id updates in place (no duplicate rows).
    var updated = first
    updated.attemptCount = 3
    updated.status = .done
    try store.upsertResumeQueueEntry(updated)
    #expect(store.loadResumeQueue(status: .armed).count == 1)
    #expect(store.loadResumeQueue().count == 2)

    // Re-arming a session cancels its previous armed entry (one armed resume per session).
    try store.cancelResumeQueueEntries(sessionID: "native_b")
    #expect(store.loadResumeQueue(status: .armed).isEmpty)

    // Delete removes a single entry.
    try store.deleteResumeQueueEntry(id: first.id)
    #expect(store.loadResumeQueue().count == 1)

    // Durability: a fresh store instance over the same database (simulated relaunch) still sees armed rows.
    try store.upsertResumeQueueEntry(second)
    let relaunchedStore = NativeSessionStore(databaseURL: tmp)
    let relaunched = relaunchedStore.loadResumeQueue(status: .armed)
    #expect(relaunched.count == 1)
    #expect(relaunched.first?.sessionID == "native_b")
    #expect(relaunched.first?.prompt == AutoPilotPrompts.continuation)
  }

  @Test("Legacy zcode.mac.quotaAutoResume blob decodes into a durable resume entry")
  func legacyQuotaAutoResumeMigrationDecodes() throws {
    // Exact UserDefaults blob shape written by the pre-Auto-Pilot one-shot scheduler
    // (JSONEncoder default date strategy: seconds since the Cocoa reference date).
    let json = """
    {"sessionID":"native_legacy","resetAt":700000000.5,"prompt":"Continue where you left off.","isArmed":true}
    """
    let decoded = try JSONDecoder().decode(LegacyQuotaAutoResumeState.self, from: Data(json.utf8))
    #expect(decoded.sessionID == "native_legacy")
    #expect(decoded.isArmed == true)
    #expect(decoded.resetAt == Date(timeIntervalSinceReferenceDate: 700_000_000.5))

    let entry = ResumeQueueEntry(
      sessionID: decoded.sessionID,
      workspacePath: "/tmp/ws",
      prompt: decoded.prompt.isEmpty ? AutoPilotPrompts.continuation : decoded.prompt,
      reason: .quota5h,
      nextAttemptAt: decoded.resetAt
    )
    #expect(entry.reason == .quota5h)
    #expect(entry.prompt == "Continue where you left off.")
    #expect(entry.status == .armed)
  }

  @Test("Quota exhaustion picks the weekly reset when the weekly bucket is empty")
  func quotaExhaustedBucketPicksWeeklyWhenEmpty() {
    let now = Date()
    let weeklyReset = now.addingTimeInterval(2 * 86_400)
    let fiveHourReset = now.addingTimeInterval(3_600)

    // Weekly exhausted (0%) with a live reset time wins over a healthy 5-hour bucket.
    let weeklyEmpty = CodingPlanQuotaSnapshot(
      fiveHours: CodingPlanQuotaBucket(id: "5h", title: "5 hours", remainingPercentage: 40, nextResetTime: fiveHourReset),
      weekly: CodingPlanQuotaBucket(id: "week", title: "Weekly", remainingPercentage: 0, nextResetTime: weeklyReset)
    )
    let weeklyPick = weeklyEmpty.autoPilotExhaustedBucketReset(now: now)
    #expect(weeklyPick.reason == .quotaWeekly)
    #expect(abs(weeklyPick.resetAt.timeIntervalSince(weeklyReset)) < 0.001)

    // Weekly healthy + 5-hour exhausted → the 5-hour reset wins.
    let fiveHourEmpty = CodingPlanQuotaSnapshot(
      fiveHours: CodingPlanQuotaBucket(id: "5h", title: "5 hours", remainingPercentage: 0, nextResetTime: fiveHourReset),
      weekly: CodingPlanQuotaBucket(id: "week", title: "Weekly", remainingPercentage: 65, nextResetTime: weeklyReset)
    )
    let fiveHourPick = fiveHourEmpty.autoPilotExhaustedBucketReset(now: now)
    #expect(fiveHourPick.reason == .quota5h)
    #expect(abs(fiveHourPick.resetAt.timeIntervalSince(fiveHourReset)) < 0.001)

    // No reset timestamps known → blind +5h fallback.
    let blind = CodingPlanQuotaSnapshot(
      fiveHours: CodingPlanQuotaBucket(id: "5h", title: "5 hours", remainingPercentage: 0)
    )
    let blindPick = blind.autoPilotExhaustedBucketReset(now: now)
    #expect(blindPick.reason == .quota5h)
    #expect(abs(blindPick.resetAt.timeIntervalSince(now) - 5 * 3600) < 0.001)
  }

  @Test("Model cascade policy: balanced triggers escalate, tiers are sticky, top tier stops after three consecutive halts")
  func modelCascadePolicyBalancedTriggers() {
    let chain = ["GLM-5.3-Flash", "GLM-5.3", "GLM-5.4"]

    // A tool-loop halt escalates immediately from the cheapest tier.
    var policy = ModelCascadePolicy(startTier: 0)
    #expect(policy.recordHalt(chain: chain) == .escalate(toModel: "GLM-5.3"))

    // One nudge alone stays; two consecutive nudges escalate.
    policy = ModelCascadePolicy(startTier: 0)
    #expect(policy.recordNudge(chain: chain) == .stay)
    #expect(policy.recordNudge(chain: chain) == .escalate(toModel: "GLM-5.3"))

    // One failed turn stays; two consecutive failed turns escalate.
    policy = ModelCascadePolicy(startTier: 0)
    #expect(policy.recordTurnFailure(chain: chain) == .stay)
    #expect(policy.recordTurnFailure(chain: chain) == .escalate(toModel: "GLM-5.3"))

    // Tiers are sticky: success never steps back down.
    policy = ModelCascadePolicy(startTier: 1)
    policy.recordTurnSuccess()
    #expect(policy.tierIndex == 1)
    #expect(policy.recordNudge(chain: chain) == .stay)

    // At the top tier, halts count instead of escalating; three consecutive halts stop the task.
    policy = ModelCascadePolicy(startTier: 2)
    #expect(policy.recordHalt(chain: chain) == .stay)
    #expect(policy.recordHalt(chain: chain) == .stay)
    #expect(policy.recordHalt(chain: chain) == .stopTask(reason: "tool loop persisted at the strongest model"))

    // A successful turn between halts resets the consecutive count.
    policy = ModelCascadePolicy(startTier: 2)
    #expect(policy.recordHalt(chain: chain) == .stay)
    policy.recordTurnSuccess()
    #expect(policy.recordHalt(chain: chain) == .stay)
    #expect(policy.recordHalt(chain: chain) == .stay)
  }

  @Test("Major update cadence gates digests: none inside the window, one at the boundary, off never")
  func majorUpdateCadenceGating() {
    let now = Date()
    #expect(MajorUpdateCadence.off.isDigestDue(lastPostAt: nil, now: now) == false)
    #expect(MajorUpdateCadence.off.isDigestDue(lastPostAt: now.addingTimeInterval(-3_600), now: now) == false)

    // First digest for a task that never posted is due immediately at the window start.
    #expect(MajorUpdateCadence.minutes30.isDigestDue(lastPostAt: nil, now: now) == true)
    // 10 minutes into a 30-minute window: not due.
    #expect(MajorUpdateCadence.minutes30.isDigestDue(lastPostAt: now.addingTimeInterval(-600), now: now) == false)
    // 31 minutes: due (boundary reached).
    #expect(MajorUpdateCadence.minutes30.isDigestDue(lastPostAt: now.addingTimeInterval(-1_860), now: now) == true)
  }

  @Test("DirectLLMClient transient retry backoff climbs 0.9s → 1.8s → 3.6s and caps")
  func transientRetryBackoffLadder() {
    #expect(abs(DirectLLMClient.transientRetryBaseDelay(attempt: 1) - 0.9) < 0.0001)
    #expect(abs(DirectLLMClient.transientRetryBaseDelay(attempt: 2) - 1.8) < 0.0001)
    #expect(abs(DirectLLMClient.transientRetryBaseDelay(attempt: 3) - 3.6) < 0.0001)
    #expect(abs(DirectLLMClient.transientRetryBaseDelay(attempt: 7) - 3.6) < 0.0001)
  }

  @Test("NativeAgentEngine runs multiple read-only Agent subagents concurrently with strict status transitions")
  func concurrentSubagentsExecution() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-subagent-run-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let dbURL = tmp.appendingPathComponent("sessions.sqlite")
    let store = NativeSessionStore(databaseURL: dbURL)

    let parentCallCounter = ActorCounter()
    let childSawAgentTool = ActorFlag()
    let childModels = ActorStringList()

    let stream = NativeAgentEngine.runAgentLoop(
      config: DirectLLMConfig(provider: .zaiCodingPlan, model: "GLM-5.4", apiKey: "test-key"),
      workspacePath: tmp.path,
      workspaceSnapshot: nil,
      history: [ChatMessage(role: .user, text: "Explore two areas in parallel")],
      tokenMode: .saver,
      interactionMode: .autonomous,
      maxTurns: 4,
      parentSessionID: "parent-concurrent",
      allowSubagentSpawn: true,
      maxConcurrentSubagents: 2,
      sessionStore: store,
      streamTurn: { cfg, sysPrompt, _, tools in
        AsyncThrowingStream { continuation in
          Task {
            if sysPrompt.contains("# roleInstructions") {
              // Child subagent turn
              await childModels.append(cfg.model)
              if tools.contains(where: { $0.name == "Agent" }) {
                await childSawAgentTool.setTrue()
              }
              continuation.yield(.textDelta("Child done on \(cfg.model)"))
              continuation.yield(.completed(stopReason: "end_turn"))
              continuation.finish()
            } else {
              let turn = await parentCallCounter.next()
              if turn == 1 {
                continuation.yield(.toolCall(ToolCallRequest(
                  id: "a1",
                  name: "Agent",
                  argumentsJSON: #"{"prompt":"Search A","description":"Area A","subagent_type":"Explore","model":"GLM-5.3-Flash"}"#
                )))
                continuation.yield(.toolCall(ToolCallRequest(
                  id: "a2",
                  name: "Agent",
                  argumentsJSON: #"{"prompt":"Search B","description":"Area B","subagent_type":"Code Search"}"#
                )))
                continuation.yield(.completed(stopReason: "tool_use"))
              } else {
                continuation.yield(.textDelta("All subagents completed."))
                continuation.yield(.completed(stopReason: "end_turn"))
              }
              continuation.finish()
            }
          }
        }
      }
    )

    var statusTransitions: [String: [SubagentStatus]] = [:]
    var finishedText = ""
    for try await event in stream {
      switch event {
      case .textDelta(let delta):
        finishedText += delta
      case .subagentUpdated(let record):
        statusTransitions[record.title, default: []].append(record.status)
      default:
        break
      }
    }

    #expect(finishedText.contains("All subagents completed."))
    #expect(await childSawAgentTool.value == false)
    let seenModels = Set(await childModels.values)
    #expect(seenModels.contains("GLM-5.3-Flash")) // explicit override
    #expect(seenModels.contains("GLM-5.4"))       // inherited parent model

    #expect(statusTransitions["Area A"]?.first == .queued)
    #expect(statusTransitions["Area A"]?.contains(.running) == true)
    #expect(statusTransitions["Area A"]?.last == .completed)
    #expect(statusTransitions["Area B"]?.last == .completed)

    let persisted = store.loadSubagents(parentSessionID: "parent-concurrent")
    #expect(persisted.count == 2)
    #expect(persisted.allSatisfy { $0.status == .completed })
  }

  @Test("RemoteControlService preserves desktop project order, subagent statuses, token security, and retry policy")
  func remoteControlBasics() {
    #expect(RemoteControlDefaults.cloudRelayWebSocketURL == "wss://zcode.z.ai/api/v1/remote/ws2")
    #expect(RemoteControlDefaults.cloudRelayWebCallbackURL == "https://zcode.z.ai/remote/v4")
    #expect(RemoteControlRetryPolicy.delaysSeconds == [1, 2, 5, 10, 15])
    #expect(RemoteControlRetryPolicy.delay(forAttempt: 5) == nil)

    let token = RemoteControlToken.generateHexToken()
    #expect(token.count == 64)
    #expect(RemoteControlToken.matches(token, expected: token))
    #expect(!RemoteControlToken.matches(token, expected: token + "x"))
    #expect(!RemoteControlToken.matches("", expected: token))

    let cloudURL = RemoteControlToken.buildPairingURL(
      mode: .cloudRelay,
      token: token,
      deviceSid: "sid_12345",
      deviceMid: "mac_abcdef",
      deviceName: "Dan's Mac",
      appVersion: "2026.12.27.3"
    )
    #expect(cloudURL.hasPrefix("https://zcode.z.ai/remote/v4?"))
    #expect(cloudURL.contains("sid=sid_12345"))
    #expect(cloudURL.contains("mid=mac_abcdef"))
    #expect(cloudURL.contains("app_version=2026.12.27.3"))
    #expect(!cloudURL.contains("token="))
    #expect(!cloudURL.contains("hash="))

    #expect(CloudRelayV2HTTPClient.deriveOrigin(from: "wss://zcode.z.ai/api/v1/remote/ws2") == "https://zcode.z.ai")
    let wsURL = CloudRelayV2Protocol.buildWebSocketURL(
      baseURL: "wss://zcode.z.ai/api/v1/remote/ws2",
      token: "oneTimeToken123456789A",
      deviceMid: "mac_abcdef"
    )
    #expect(wsURL?.absoluteString.contains("token=oneTimeToken123456789A") == true)
    #expect(wsURL?.absoluteString.contains("mid=mac_abcdef") == true)

    let authInit = CloudRelayV2Protocol.buildAuthInitJSON(
      deviceSid: "sid_12345",
      deviceName: "Dan's Mac",
      version: "2026.12.27.3",
      timestamp: 1_700_000_000
    )
    #expect(authInit.contains("\"type\":\"auth_init\""))
    #expect(authInit.contains("\"device_sid\":\"sid_12345\""))
    #expect(authInit.contains("\"platform\":\"macos\""))

    let pairQuery = CloudRelayV2Protocol.buildPairStatusQueryJSON(timestamp: 1_700_000_000)
    #expect(pairQuery == "{\"type\":\"pair_status_query\",\"client_ts\":1700000000}")

    let lanURL = RemoteControlToken.buildPairingURL(
      mode: .localLAN,
      token: token,
      localHost: "192.168.1.42",
      localPort: 48721
    )
    #expect(lanURL.hasPrefix("http://192.168.1.42:48721/?token="))

    let projects = [
      WorkspaceProject(id: "p2", name: "Second (Pinned)", rootPath: "/tmp/second", pinned: true),
      WorkspaceProject(id: "p1", name: "First Alpha", rootPath: "/tmp/alpha", pinned: false),
      WorkspaceProject(id: "p3", name: "Third Zulu", rootPath: "/tmp/zulu", pinned: false),
    ]
    let subagents = [
      SubagentRunRecord(
        id: "s1",
        parentSessionID: "parent-1",
        workspacePath: "/tmp/second",
        subagentType: "Explore",
        title: "Scan files",
        prompt: "Scan",
        model: "GLM-5.4",
        status: .running
      ),
    ]
    let snapshot = RemoteControlSnapshot(
      deviceName: "TestMac",
      mode: .cloudRelay,
      readOnly: true,
      activeWorkspacePath: "/tmp/second",
      activeTaskTitle: "Fix bugs",
      isGenerating: true,
      statusBanner: "Working…",
      projects: projects,
      subagents: subagents
    )
    #expect(snapshot.projects.map(\.id) == ["p2", "p1", "p3"])
    #expect(snapshot.projects.map(\.displayOrder) == [0, 1, 2])
    #expect(snapshot.subagents.first?.status == .running)

    let html = RemoteControlCompanionHTML.render()
    #expect(html.contains("visibilitychange"))
    #expect(html.contains("addEventListener(\"online\""))
    #expect(html.contains("a.displayOrder - b.displayOrder"))
  }

  @Test("ZCodeTaskGrouping surfaces unassigned default-workspace tasks and respects project boundaries and filter")
  func unassignedTasksGrouping() throws {
    let defaultPath = ZCodeStoragePaths.defaultWorkspaceURL.standardizedFileURL.path
    #expect(defaultPath.hasSuffix("/workspace/default"))

    let now = Date()
    let projectPath = "/tmp/registered-project"
    let t1 = TaskRecord(
      id: "sess_unassigned_old",
      workspacePath: defaultPath,
      title: "Assess Pasted Text",
      status: "completed",
      mode: "build",
      model: "GLM-5.4",
      provider: nil,
      pinned: false,
      archived: false,
      updatedAt: now.addingTimeInterval(-100),
      source: .zcodeIndex
    )
    let t2 = TaskRecord(
      id: "native_unassigned_pinned",
      workspacePath: defaultPath,
      title: "Pinned Quick Question",
      status: "completed",
      mode: "autonomous",
      model: "GLM-5.4",
      provider: nil,
      pinned: true,
      archived: false,
      updatedAt: now.addingTimeInterval(-200),
      source: .native
    )
    let t3 = TaskRecord(
      id: "sess_in_project",
      workspacePath: projectPath,
      title: "Project Task",
      status: "completed",
      mode: "build",
      model: "GLM-5.4",
      provider: nil,
      pinned: false,
      archived: false,
      updatedAt: now,
      source: .zcodeIndex
    )
    let t4 = TaskRecord(
      id: "sess_archived",
      workspacePath: defaultPath,
      title: "Archived Task",
      status: "completed",
      mode: "build",
      model: "GLM-5.4",
      provider: nil,
      pinned: false,
      archived: true,
      updatedAt: now,
      source: .zcodeIndex
    )

    let grouped: [String: [TaskRecord]] = [
      defaultPath: [t1, t2, t4],
      projectPath: [t3],
    ]

    let unassigned = ZCodeTaskGrouping.unassignedTasks(
      from: grouped,
      registeredProjectPaths: [projectPath]
    )
    #expect(unassigned.map(\.id) == ["native_unassigned_pinned", "sess_unassigned_old"])

    let filtered = ZCodeTaskGrouping.unassignedTasks(
      from: grouped,
      registeredProjectPaths: [projectPath],
      filter: "pasted"
    )
    #expect(filtered.map(\.id) == ["sess_unassigned_old"])
  }

  @Test("NativePDFExtractor extracts multi-page selectable PDF text and supports Read offset/limit")
  func nativePDFExtractorSelectableTextAndReadTool() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-pdf-text-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let pdfURL = tmp.appendingPathComponent("invoice.pdf")
    try writeSelectablePDF(
      to: pdfURL,
      pages: [
        ["INVOICE INV-2026-001", "Customer: Acme Corp", "Amount Due: $450.00"],
        ["PAGE TWO DETAILS", "Maintenance Fee: $125.00", "Thank you for your business"],
      ]
    )

    let full = try NativePDFExtractor.extractText(from: pdfURL, startPage: 1, maxPages: 10)
    #expect(full.pageCount == 2)
    #expect(full.startPage == 1)
    #expect(full.endPage == 2)
    #expect(full.ocrPagesCount == 0)
    #expect(full.text.contains("--- Page 1 of 2 ---"))
    #expect(full.text.contains("--- Page 2 of 2 ---"))
    #expect(full.text.contains("INV-2026-001"))
    #expect(full.text.contains("$450.00"))
    #expect(full.text.contains("Maintenance Fee: $125.00"))

    let toolCall = ToolCallRequest(
      id: "tc_pdf_p2",
      name: "Read",
      argumentsJSON: #"{"path":"invoice.pdf","offset":2,"limit":1}"#
    )
    let toolRes = await NativeWorkspaceTools.execute(
      request: toolCall,
      workspacePath: tmp.path,
      interactionMode: .plan,
      tokenMode: .saver
    )
    #expect(!toolRes.isError)
    #expect(toolRes.record.summary.contains("pdf p.2-2/2"))
    #expect(toolRes.record.compactedOutput.contains("Maintenance Fee: $125.00"))
    #expect(!toolRes.record.compactedOutput.contains("INV-2026-001"))
  }

  @Test("NativePDFExtractor falls back to Vision OCR for image-only scanned PDFs")
  func nativePDFExtractorScannedImageOCR() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-pdf-ocr-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let pdfURL = tmp.appendingPathComponent("scanned-invoice.pdf")
    try writeScannedImagePDF(
      to: pdfURL,
      lines: [
        "INVOICE NUMBER INV-9942",
        "VENDOR NORTHWIND LABS",
        "TOTAL DUE 890.00",
      ]
    )

    let extracted = try NativePDFExtractor.extractText(from: pdfURL, startPage: 1, maxPages: 5)
    #expect(extracted.pageCount == 1)
    #expect(extracted.ocrPagesCount == 1)
    #expect(extracted.ocrPageNumbers == [1])
    #expect(extracted.text.contains("(OCR)"))
    let upper = extracted.text.uppercased()
    #expect(upper.contains("INVOICE"))
    #expect(upper.contains("9942") || upper.contains("NORTHWIND"))
    #expect(upper.contains("890"))

    let rendered = NativePDFExtractor.renderPagesForVision(url: pdfURL, pageNumbers: extracted.ocrPageNumbers)
    #expect(rendered.count == 1)
    #expect(rendered[0].mimeType == "image/jpeg")
    #expect(!rendered[0].base64Data.isEmpty)
  }

  @Test("NativePDFExtractor rejects corrupt PDF and PDF attachment/plugin metadata use native path")
  func nativePDFExtractorCorruptAndMetadata() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-pdf-bad-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let badURL = tmp.appendingPathComponent("broken.pdf")
    try "not a real pdf".write(to: badURL, atomically: true, encoding: .utf8)

    do {
      _ = try NativePDFExtractor.extractText(from: badURL)
      Issue.record("Expected corrupt PDF to throw")
    } catch {
      #expect(error.localizedDescription.contains("broken.pdf"))
    }

    let attachment = PromptAttachment(url: badURL)
    #expect(!attachment.isImage)
    #expect(attachment.mimeType == "application/pdf")

    let pdfPlugin = NativeCapabilitiesStore.builtInPlugins.first { $0.id == "builtin.pdf" }
    #expect(pdfPlugin != nil)
    #expect(pdfPlugin?.instructions.contains("Read(path)") == true)
    #expect(pdfPlugin?.instructions.contains("Vision") == true)
  }

  @Test("NativePDFExtractor 2-stage quality scorer distinguishes clean local text from garbled or low-confidence OCR")
  func nativePDFQualityAndConfidenceScorer() {
    #expect(NativePDFExtractor.isCleanEmbeddedText("INVOICE INV-2026-001\nCustomer: Acme Corp\nTotal Due: $450.00"))
    #expect(!NativePDFExtractor.isCleanEmbeddedText("CONFIDENTIAL"))
    #expect(!NativePDFExtractor.isCleanEmbeddedText("INVOICE \u{FFFD}\u{FFFD}\u{FFFD} TOTAL DUE $450.00 FOR SERVICES RENDERED"))
    #expect(!NativePDFExtractor.isCleanEmbeddedText("I n v o i c e   t o t a l   d u e   f o r   s e r v i c e s"))

    let cleanOCR = OCRRecognitionOutput(
      text: "INVOICE INV-2026-001\nCustomer: Acme Corp\nTotal Due: $450.00",
      meanConfidence: 0.96,
      lowConfidenceRatio: 0.0,
      hasLowConfidenceNumericLine: false,
      lineCount: 3,
      nonWhitespaceCount: 47
    )
    #expect(cleanOCR.isCleanLocalOCR)

    let weakNumericOCR = OCRRecognitionOutput(
      text: "INVOICE INV-2026-001\nCustomer: Acme Corp\nTotal Due: $450.00",
      meanConfidence: 0.95,
      lowConfidenceRatio: 0.0,
      hasLowConfidenceNumericLine: true,
      lineCount: 3,
      nonWhitespaceCount: 47
    )
    #expect(!weakNumericOCR.isCleanLocalOCR)

    let lowConfOCR = OCRRecognitionOutput(
      text: "INVOICE INV-2026-001\nCustomer: Acme Corp\nTotal Due: $450.00",
      meanConfidence: 0.78,
      lowConfidenceRatio: 0.33,
      hasLowConfidenceNumericLine: false,
      lineCount: 3,
      nonWhitespaceCount: 47
    )
    #expect(!lowConfOCR.isCleanLocalOCR)
  }

  @Test("NativeAttachmentProcessor processes mixed attachments concurrently with live progress, order preservation, and caching")
  func nativeAttachmentProcessorConcurrentWithProgressAndCache() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-attach-proc-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let pdfURL = tmp.appendingPathComponent("summary.pdf")
    try writeSelectablePDF(to: pdfURL, pages: [["INVOICE INV-505", "Customer: Acme Corp", "Total Due: $199.00"]])

    let cgImage = try #require(renderTextBitmap(lines: ["SCREENSHOT ALERT", "BUILD SUCCEEDED"]))
    let shotURL = tmp.appendingPathComponent("Screenshot 2026-12-27.png")
    try writeImage(cgImage, to: shotURL, utType: UTType.png)

    let txtURL = tmp.appendingPathComponent("notes.txt")
    try "release notes line 1".write(to: txtURL, atomically: true, encoding: .utf8)

    let attachments = [
      PromptAttachment(url: pdfURL),
      PromptAttachment(url: shotURL),
      PromptAttachment(url: txtURL),
    ]

    let cache = AttachmentExtractionCache()
    let progressLog = ActorStringList()

    let batch = await NativeAttachmentProcessor.process(
      attachments: attachments,
      localExtractionOnly: false,
      cache: cache,
      maxConcurrency: 2,
      onProgress: { progress in
        Task { await progressLog.append("\(progress.completed)/\(progress.total):\(progress.route)") }
      }
    )

    #expect(batch.items.count == 3)
    #expect(batch.items.map(\.fileName) == ["summary.pdf", "Screenshot 2026-12-27.png", "notes.txt"])
    #expect(batch.items[0].route == "local")
    #expect(batch.items[1].route == "screenshot")
    #expect(batch.items[2].route == "text")
    #expect(batch.images.isEmpty) // clean PDF + screenshot + text all stayed local
    #expect(batch.textBlocks[0].contains("INV-505"))
    #expect(batch.textBlocks[1].uppercased().contains("BUILD"))
    #expect(batch.textBlocks[2].contains("release notes line 1"))

    // Cached second pass returns instantly with matching results
    let cachedPDF = await cache.get(for: pdfURL, localExtractionOnly: false)
    #expect(cachedPDF == batch.items[0])

    let batch2 = await NativeAttachmentProcessor.process(
      attachments: attachments,
      localExtractionOnly: false,
      cache: cache
    )
    #expect(batch2 == batch)

    // Allow detached progress tasks in the test logger to flush
    try? await Task.sleep(for: .milliseconds(30))
    let updates = await progressLog.values
    #expect(updates.count == 3)
  }

  @Test("NativeWorkspaceTools expands ~ in resolveWorkspacePath and Glob while preserving workspace boundary")
  func nativeWorkspaceToolsExpandsTildeSafely() async throws {
    let homeURL = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
    let tempName = ".zcode-tilde-test-\(UUID().uuidString)"
    let workspaceURL = homeURL.appendingPathComponent(tempName, isDirectory: true)
    try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: workspaceURL) }

    let sampleURL = workspaceURL.appendingPathComponent("alpha.swift")
    try "let x = 1\n".write(to: sampleURL, atomically: true, encoding: .utf8)

    let resolved = try NativeWorkspaceTools.resolveWorkspacePath("~/\(tempName)/alpha.swift", workspacePath: workspaceURL.path)
    #expect(resolved.path == sampleURL.resolvingSymlinksInPath().path)

    let globCall = ToolCallRequest(
      id: "tc_tilde_glob",
      name: "Glob",
      argumentsJSON: "{\"pattern\":\"~/\(tempName)/*.swift\"}"
    )
    let globRes = await NativeWorkspaceTools.execute(
      request: globCall,
      workspacePath: workspaceURL.path,
      interactionMode: .plan,
      tokenMode: .saver
    )
    #expect(!globRes.isError)
    #expect(globRes.record.compactedOutput.contains("alpha.swift"))

    let outsideCall = ToolCallRequest(
      id: "tc_tilde_outside",
      name: "Glob",
      argumentsJSON: #"{"pattern":"~/Desktop/*.pdf"}"#
    )
    let outsideRes = await NativeWorkspaceTools.execute(
      request: outsideCall,
      workspacePath: workspaceURL.path,
      interactionMode: .plan,
      tokenMode: .saver
    )
    #expect(outsideRes.isError)
    #expect(outsideRes.record.compactedOutput.contains("outside the active workspace"))
  }

  @Test("Mode-based access gates external Read/Edit by permission mode and always blocks vault files")
  func modeBasedExternalAccessAndVaultProtection() async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mode-access-\(UUID().uuidString)")
    let workspace = base.appendingPathComponent("ws", isDirectory: true)
    let external = base.appendingPathComponent("ext", isDirectory: true)
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }

    let extFile = external.appendingPathComponent("note.txt")
    try "external content\n".write(to: extFile, atomically: true, encoding: .utf8)

    let extRead = ToolCallRequest(id: "tc_ext_read", name: "Read", argumentsJSON: "{\"path\":\"\(extFile.path)\"}")
    let extEdit = ToolCallRequest(
      id: "tc_ext_edit",
      name: "Edit",
      argumentsJSON: "{\"path\":\"\(extFile.path)\",\"old_string\":\"external\",\"new_string\":\"updated\"}"
    )

    // Risk classification marks external paths as .risky (prompts in ask/autonomous, silent in fullAccess)
    let readRisk = NativeWorkspaceTools.classifyRisk(request: extRead, workspacePath: workspace.path)
    let editRisk = NativeWorkspaceTools.classifyRisk(request: extEdit, workspacePath: workspace.path)
    if case .risky = readRisk {} else { Issue.record("Expected external Read to be .risky, got \(readRisk)") }
    if case .risky = editRisk {} else { Issue.record("Expected external Edit to be .risky, got \(editRisk)") }
    #expect(NativeWorkspaceTools.requiresApproval(risk: readRisk, mode: .autonomous))
    #expect(NativeWorkspaceTools.requiresApproval(risk: readRisk, mode: .askBeforeChanges))
    #expect(!NativeWorkspaceTools.requiresApproval(risk: readRisk, mode: .fullAccess))

    // Plan mode blocks external Read; Full access allows external Read & Edit
    let planRead = await NativeWorkspaceTools.execute(request: extRead, workspacePath: workspace.path, interactionMode: .plan, tokenMode: .saver)
    #expect(planRead.isError)

    let fullRead = await NativeWorkspaceTools.execute(request: extRead, workspacePath: workspace.path, interactionMode: .fullAccess, tokenMode: .saver)
    #expect(!fullRead.isError)
    #expect(fullRead.record.compactedOutput.contains("external content"))

    let fullEdit = await NativeWorkspaceTools.execute(request: extEdit, workspacePath: workspace.path, interactionMode: .fullAccess, tokenMode: .saver)
    #expect(!fullEdit.isError)
    #expect((try String(contentsOf: extFile, encoding: .utf8)).contains("updated content"))

    // Encrypted vault files are ALWAYS blocked even in Full access
    let vaultRead = ToolCallRequest(id: "tc_vault", name: "Read", argumentsJSON: #"{"path":"~/.zcode/native/vault.key"}"#)
    let vaultRisk = NativeWorkspaceTools.classifyRisk(request: vaultRead, workspacePath: workspace.path)
    if case .blocked = vaultRisk {} else { Issue.record("Expected vault.key Read to be .blocked, got \(vaultRisk)") }
    let vaultExec = await NativeWorkspaceTools.execute(request: vaultRead, workspacePath: workspace.path, interactionMode: .fullAccess, tokenMode: .saver)
    #expect(vaultExec.isError)
    #expect(vaultExec.record.compactedOutput.contains("vault"))
  }

  @Test("Risk classification honors file_path (ZCode 4.2.x) for Read/Edit/Write exactly like path")
  func riskClassificationAcceptsFilePathArgument() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-risk-filepath-\(UUID().uuidString)")
    let workspace = base.appendingPathComponent("ws", isDirectory: true)
    let external = base.appendingPathComponent("ext", isDirectory: true)
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    try "a\n".write(to: workspace.appendingPathComponent("in.txt"), atomically: true, encoding: .utf8)
    try "note\n".write(to: external.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

    // In-workspace mutations stay .workspaceMutation (no spurious approval in Autonomous mode).
    let insideEdit = ToolCallRequest(
      id: "e",
      name: "Edit",
      argumentsJSON: #"{"file_path":"in.txt","old_string":"a","new_string":"b"}"#
    )
    #expect(NativeWorkspaceTools.classifyRisk(request: insideEdit, workspacePath: workspace.path) == .workspaceMutation)
    let insideWrite = ToolCallRequest(id: "w", name: "Write", argumentsJSON: #"{"file_path":"out.txt","content":"x"}"#)
    #expect(NativeWorkspaceTools.classifyRisk(request: insideWrite, workspacePath: workspace.path) == .workspaceMutation)

    // Outside-workspace and vault paths are still caught through file_path.
    let outsideRead = ToolCallRequest(
      id: "r",
      name: "Read",
      argumentsJSON: #"{"file_path":"\#(external.appendingPathComponent("note.txt").path)"}"#
    )
    let outsideRisk = NativeWorkspaceTools.classifyRisk(request: outsideRead, workspacePath: workspace.path)
    if case .risky = outsideRisk {} else { Issue.record("Expected external Read via file_path to be .risky, got \(outsideRisk)") }
    let vaultRead = ToolCallRequest(id: "v", name: "Read", argumentsJSON: #"{"file_path":"~/.zcode/native/vault.key"}"#)
    let vaultRisk = NativeWorkspaceTools.classifyRisk(request: vaultRead, workspacePath: workspace.path)
    if case .blocked = vaultRisk {} else { Issue.record("Expected vault.key Read via file_path to be .blocked, got \(vaultRisk)") }
  }

  @Test("NativeImageOCR extracts text from PNG, supports Read tool, and transcodes TIFF to JPEG for Vision Supervisor")
  func nativeImageOCRExtractionAndVisionTranscode() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-img-ocr-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let cgImage = try #require(renderTextBitmap(lines: [
      "RECEIPT INV-7781",
      "ACME HARDWARE STORE",
      "TOTAL PAID 142.50",
    ]))

    let pngURL = tmp.appendingPathComponent("receipt.png")
    try writeImage(cgImage, to: pngURL, utType: UTType.png)

    let tiffURL = tmp.appendingPathComponent("receipt.tiff")
    try writeImage(cgImage, to: tiffURL, utType: UTType.tiff)

    let ocr = try NativeImageOCR.extractText(from: pngURL)
    let upper = ocr.text.uppercased()
    #expect(upper.contains("RECEIPT"))
    #expect(upper.contains("7781") || upper.contains("ACME"))
    #expect(upper.contains("142.50") || upper.contains("142"))

    let toolCall = ToolCallRequest(
      id: "tc_img_read",
      name: "Read",
      argumentsJSON: #"{"path":"receipt.png"}"#
    )
    let toolRes = await NativeWorkspaceTools.execute(
      request: toolCall,
      workspacePath: tmp.path,
      interactionMode: .plan,
      tokenMode: .saver
    )
    #expect(!toolRes.isError)
    #expect(toolRes.record.summary.contains("image OCR"))
    #expect(toolRes.record.compactedOutput.uppercased().contains("RECEIPT"))

    let pngPayload = try NativeImageOCR.encodeForVision(url: pngURL)
    #expect(pngPayload.mimeType == "image/png")
    #expect(!pngPayload.base64Data.isEmpty)

    let tiffPayload = try NativeImageOCR.encodeForVision(url: tiffURL)
    #expect(tiffPayload.mimeType == "image/jpeg")
    #expect(!tiffPayload.base64Data.isEmpty)

    let heicAttachment = PromptAttachment(url: tmp.appendingPathComponent("photo.heic"))
    #expect(heicAttachment.isImage)
    #expect(heicAttachment.mimeType == "image/heic")

    let screenshotURL = tmp.appendingPathComponent("Screenshot 2026-12-27.png")
    try writeImage(cgImage, to: screenshotURL, utType: UTType.png)
    #expect(NativeImageOCR.isScreenshot(url: screenshotURL))
    #expect(NativeImageOCR.isScreenshot(url: pngURL))

    let jpgURL = tmp.appendingPathComponent("invoice_photo.jpg")
    try writeImage(cgImage, to: jpgURL, utType: UTType.jpeg)
    #expect(!NativeImageOCR.isScreenshot(url: jpgURL))
    #expect(!NativeImageOCR.isScreenshot(url: tiffURL))
  }

  private func renderTextBitmap(lines: [String]) -> CGImage? {
    let width = 1224
    let height = 760
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let bitmapCtx = CGContext(
      data: nil,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: 0,
      space: colorSpace,
      bitmapInfo: bitmapInfo
    ) else { return nil }

    bitmapCtx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    bitmapCtx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 42, nil)
    let attrs: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font,
      NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
    ]
    var y: CGFloat = 600
    for text in lines {
      let attrStr = NSAttributedString(string: text, attributes: attrs)
      let line = CTLineCreateWithAttributedString(attrStr)
      bitmapCtx.textPosition = CGPoint(x: 96, y: y)
      CTLineDraw(line, bitmapCtx)
      y -= 92
    }
    return bitmapCtx.makeImage()
  }

  private func writeImage(_ image: CGImage, to url: URL, utType: UTType) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, utType.identifier as CFString, 1, nil) else {
      Issue.record("Failed to create image destination for \(url.lastPathComponent)")
      return
    }
    CGImageDestinationAddImage(dest, image, nil)
    #expect(CGImageDestinationFinalize(dest))
  }

  private func writeSelectablePDF(to url: URL, pages: [[String]]) throws {
    var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
    guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
      Issue.record("Failed to create PDF CGContext")
      return
    }
    let font = CTFontCreateWithName("Helvetica" as CFString, 18, nil)
    let attrs: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font,
      NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
    ]

    for lines in pages {
      context.beginPDFPage(nil)
      context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
      context.fill(mediaBox)
      var y: CGFloat = 700
      for text in lines {
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        context.textPosition = CGPoint(x: 64, y: y)
        CTLineDraw(line, context)
        y -= 36
      }
      context.endPDFPage()
    }
    context.closePDF()
  }

  private func writeScannedImagePDF(to url: URL, lines: [String]) throws {
    let width = 1224
    let height = 1584
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let bitmapCtx = CGContext(
      data: nil,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: 0,
      space: colorSpace,
      bitmapInfo: bitmapInfo
    ) else {
      Issue.record("Failed to create bitmap CGContext")
      return
    }

    bitmapCtx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    bitmapCtx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 42, nil)
    let attrs: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font,
      NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
    ]

    var y: CGFloat = 1320
    for text in lines {
      let attrStr = NSAttributedString(string: text, attributes: attrs)
      let line = CTLineCreateWithAttributedString(attrStr)
      bitmapCtx.textPosition = CGPoint(x: 96, y: y)
      CTLineDraw(line, bitmapCtx)
      y -= 92
    }

    guard let image = bitmapCtx.makeImage() else {
      Issue.record("Failed to render CGImage for scanned PDF")
      return
    }

    var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
    guard let pdfCtx = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
      Issue.record("Failed to create scanned PDF CGContext")
      return
    }
    pdfCtx.beginPDFPage(nil)
    pdfCtx.draw(image, in: mediaBox)
    pdfCtx.endPDFPage()
    pdfCtx.closePDF()
  }

  @Test("Smart Token Saver spills old results with digest, exempts errors, and emits Grep paging metadata")
  func smartTokenSaverSpillErrorAndPaging() throws {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("zcode_saver_spill_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // 1. Spill-to-file + error exemption in WireHistoryCompactor
    let largeOK = "Product alpha price: $199\n" + String(repeating: "detail line for product research\n", count: 40)
    let largeErr = "ERROR: parentheses not balanced at line 42\n" + String(repeating: "trace frame\n", count: 60)

    var wire: [AgentWireMessage] = [
      .toolResults([
        ToolResultPayload(toolCallID: "call_ok_1", toolName: "Bash", content: largeOK, isError: false),
        ToolResultPayload(toolCallID: "call_err_1", toolName: "Bash", content: largeErr, isError: true),
      ]),
      .toolResults([ToolResultPayload(toolCallID: "call_2", toolName: "Read", content: "recent 1", isError: false)]),
      .toolResults([ToolResultPayload(toolCallID: "call_3", toolName: "Read", content: "recent 2", isError: false)]),
    ]

    let reclaimed = WireHistoryCompactor.compactOldToolResults(
      in: &wire,
      keepRecentToolWaves: 2,
      minBytesToCompact: 200,
      workspacePath: tmpDir.path
    )
    #expect(reclaimed > 0)

    guard case .toolResults(let firstWave) = wire[0] else {
      Issue.record("Expected toolResults at wave 0")
      return
    }
    let stub = firstWave[0].content
    #expect(stub.contains(".zcode/compact/call_ok_1-Bash.txt"))
    #expect(stub.contains("Product alpha price: $199"))
    let spillURL = tmpDir.appendingPathComponent(".zcode/compact/call_ok_1-Bash.txt")
    let restored = try String(contentsOf: spillURL, encoding: .utf8)
    #expect(restored == largeOK)
    // Error output must stay verbatim (exempt from compaction)
    #expect(firstWave[1].content == largeErr)

    // 2. Truncation metadata + offset paging in Grep compaction
    let sampleHits = (1...5).map { "src/app.swift:\($0): let item\($0) = \($0)" }
    let (_, compactedGrep) = OutputCompactor.compactGrepOutput(
      hits: sampleHits,
      limit: 5,
      pattern: "item",
      mode: .saver,
      offset: 10,
      totalMatches: 25
    )
    #expect(compactedGrep.contains("returned=5"))
    #expect(compactedGrep.contains("total=25"))
    #expect(compactedGrep.contains("offset=10"))
    #expect(compactedGrep.contains("capHit=true"))
    #expect(compactedGrep.contains("nextOffset=15"))

    // 3. Failing command output (>4 KB) stays intact under OutputCompactor.compact
    let bigStderr = "SYNTAX ERROR: unmatched parenthesis\n" + String(repeating: "context line 12345\n", count: 280)
    let compactedErr = OutputCompactor.compact(
      stdout: "",
      stderr: bigStderr,
      exitCode: 2,
      maxBytes: OutputCompactor.saverInlineBytes
    )
    #expect(compactedErr.compactedText.contains("SYNTAX ERROR: unmatched parenthesis"))
    #expect(compactedErr.foldedPassLines == 0)
    #expect(compactedErr.compactedBytes > OutputCompactor.saverInlineBytes)
  }

  @Test("SpeechTextSanitizer strips Markdown formatting and omits fenced code blocks")
  func speechTextSanitizerCleansMarkdown() {
    let md = """
    ## Summary
    Here is **bold** `inlineCode` and a [link](https://example.com).

    ```swift
    let secret = 42
    ```

    - Done!
    """
    let spoken = SpeechTextSanitizer.plainTextForSpeech(from: md)
    #expect(spoken.contains("Summary"))
    #expect(spoken.contains("Here is bold inlineCode and a link."))
    #expect(spoken.contains("Code block omitted."))
    #expect(!spoken.contains("let secret = 42"))
    #expect(!spoken.contains("**"))
    #expect(!spoken.contains("##"))
    #expect(spoken.contains("Done!"))
  }

  @Test("NativeWebFetch strips HTML, detects Cloudflare/403/429 interstitials, and Glob emits paging metadata")
  func nativeWebFetchAndGlobPaging() {
    let html = """
    <html><head><style>body{color:red}</style><script>alert(1)</script></head>
    <body><!-- hidden --><h1>Spec Sheet</h1><p>Read <a href="https://example.com/spec.pdf">PDF</a></p></body></html>
    """
    let md = NativeWebFetch.htmlToMarkdown(html)
    #expect(md.contains("# Spec Sheet"))
    #expect(md.contains("[PDF](https://example.com/spec.pdf)"))
    #expect(!md.contains("alert(1)"))
    #expect(!md.contains("color:red"))
    #expect(!md.contains("hidden"))

    let cfReason = NativeWebFetch.detectInterstitial(
      statusCode: 403,
      headers: ["cf-ray": "abc123", "server": "cloudflare"],
      body: "<title>Just a moment...</title>"
    )
    #expect(cfReason != nil)

    let rateReason = NativeWebFetch.detectInterstitial(statusCode: 429, headers: [:], body: "Too Many Requests")
    #expect(rateReason == "HTTP 429 rate-limited")

    let curlCF = "HTTP/2 403\ncf-ray: 12345\n" + String(repeating: "<script>challenge</script>\n", count: 220)
    let compactedCF = OutputCompactor.compact(stdout: curlCF, stderr: "", exitCode: 0, maxBytes: OutputCompactor.saverInlineBytes)
    #expect(compactedCF.foldedPassLines == 0)
    #expect(compactedCF.compactedText.contains("cf-ray: 12345"))

    let files = (1...5).map { "src/file\($0).swift" }
    let (_, globCompacted) = OutputCompactor.compactGlobOutput(
      matches: files,
      limit: 5,
      pattern: "**/*.swift",
      mode: .saver,
      offset: 5,
      totalMatches: 20
    )
    #expect(globCompacted.contains("returned=5"))
    #expect(globCompacted.contains("total=20"))
    #expect(globCompacted.contains("offset=5"))
    #expect(globCompacted.contains("capHit=true"))
    #expect(globCompacted.contains("nextOffset=10"))
  }

  @Test("ConversationSearchEngine supports exact Keyword and hybrid Semantic search across messages")
  func testConversationSearchEngineKeywordAndSemantic() {
    let m1 = ChatMessage(
      role: .user,
      text: "My OAuth login keeps failing with a vault credential error on startup."
    )
    let m2 = ChatMessage(
      role: .assistant,
      text: "We fixed the ScrollController viewport lens so scrolling feels smooth at 120Hz."
    )
    let m3 = ChatMessage(
      role: .assistant,
      text: "Built the signed arm64 DMG release package and tagged v2026.12.30."
    )
    let messages = [m1, m2, m3]

    // Keyword mode: exact case-insensitive match
    let kwHits = ConversationSearchEngine.searchInMessages(
      messages,
      sessionID: "s1",
      sessionTitle: "Test Chat",
      workspacePath: "/tmp/ws",
      source: .native,
      query: "vault credential",
      mode: .keyword
    )
    #expect(kwHits.count == 1)
    #expect(kwHits.first?.messageID == m1.id)
    #expect(kwHits.first?.isSemanticMatch == false)

    // Keyword mode: conceptual query that does not appear verbatim should return 0 hits
    let kwMiss = ConversationSearchEngine.searchInMessages(
      messages,
      sessionID: "s1",
      sessionTitle: "Test Chat",
      workspacePath: "/tmp/ws",
      source: .native,
      query: "signin crash",
      mode: .keyword
    )
    #expect(kwMiss.isEmpty)

    // Semantic mode: conceptual/synonym query ("signin crash") matches OAuth login / error message
    let semHits = ConversationSearchEngine.searchInMessages(
      messages,
      sessionID: "s1",
      sessionTitle: "Test Chat",
      workspacePath: "/tmp/ws",
      source: .native,
      query: "signin crash",
      mode: .semantic
    )
    #expect(!semHits.isEmpty)
    #expect(semHits.first?.messageID == m1.id)
    #expect(semHits.first?.isSemanticMatch == true)

    // Semantic mode: camelCase splitting + concept match ("minimap scrollbar") finds ScrollController message
    let scrollHits = ConversationSearchEngine.searchInMessages(
      messages,
      sessionID: "s1",
      sessionTitle: "Test Chat",
      workspacePath: "/tmp/ws",
      source: .native,
      query: "minimap scrollbar",
      mode: .semantic
    )
    #expect(!scrollHits.isEmpty)
    #expect(scrollHits.first?.messageID == m2.id)

    // Keyword-with-fallback: 0 exact hits triggers semantic fallback with matchedTerms populated
    let fallbackOutcome = ConversationSearchEngine.searchInMessagesWithFallback(
      messages,
      sessionID: "s1",
      sessionTitle: "Test Chat",
      workspacePath: "/tmp/ws",
      source: .native,
      query: "signin crash",
      mode: .keyword
    )
    #expect(fallbackOutcome.usedSemanticFallback == true)
    #expect(fallbackOutcome.hits.first?.messageID == m1.id)
    #expect(!(fallbackOutcome.hits.first?.matchedTerms.isEmpty ?? true))

    // Semantic search for "speaker" matches voice/speech/speaking and returns all matched tokens
    let mVoice = ChatMessage(
      role: .assistant,
      text: "Added Voice Output and Speech Synthesis while speaking aloud."
    )
    let speakerHits = ConversationSearchEngine.searchInMessages(
      [mVoice],
      sessionID: "s2",
      sessionTitle: "Voice",
      workspacePath: "/tmp/ws",
      source: .native,
      query: "speaker",
      mode: .semantic
    )
    #expect(speakerHits.count == 1)
    let matchedLower = Set((speakerHits.first?.matchedTerms ?? []).map { $0.lowercased() })
    #expect(matchedLower.contains("speaking") || matchedLower.contains("voice"))
  }

  @Test("NativeUIStateStore persists window frame, last task, and caps scroll positions")
  func testNativeUIStateStoreRoundTrip() throws {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("zcode-ui-state-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let store = NativeUIStateStore(
      url: tmpDir.appendingPathComponent("ui-state.json"),
      maxScrollEntries: 2
    )
    var state = NativeUIState(
      windowFrame: SavedWindowFrame(x: 120, y: 80, width: 1440, height: 900),
      lastWorkspacePath: "/tmp/project",
      lastTaskID: "task-2",
      lastTaskSource: .native
    )
    state.scrollPositions["task-1"] = SavedScrollPosition(anchorMessageID: "m1", scrollFraction: 0.25, updatedAt: Date(timeIntervalSince1970: 100))
    state.scrollPositions["task-2"] = SavedScrollPosition(anchorMessageID: "m5", scrollFraction: 0.62, updatedAt: Date(timeIntervalSince1970: 200))
    state.scrollPositions["task-3"] = SavedScrollPosition(anchorMessageID: "m9", scrollFraction: 0.90, updatedAt: Date(timeIntervalSince1970: 300))
    store.save(state)

    let loaded = store.load()
    #expect(loaded.windowFrame == SavedWindowFrame(x: 120, y: 80, width: 1440, height: 900))
    #expect(loaded.lastWorkspacePath == "/tmp/project")
    #expect(loaded.lastTaskID == "task-2")
    #expect(loaded.lastTaskSource == .native)
    #expect(loaded.scrollPositions.count == 2)
    #expect(loaded.scrollPositions["task-1"] == nil)
    #expect(loaded.scrollPositions["task-2"]?.anchorMessageID == "m5")
    #expect(loaded.scrollPositions["task-3"]?.scrollFraction == 0.90)
  }

  @Test("Standard mode omits Token Saver snapshot and Outline tool while Saver mode includes them")
  func testStandardModeExcludesTokenSaverFeatures() {
    let snapshot = WorkspaceSnapshot(
      workspacePath: "/tmp/demo",
      gitBranch: "main",
      dirtyFileCount: 0,
      text: "Top-level: Sources, Tests"
    )
    let standardPrompt = NativePromptBuilder.buildSystemPrompt(
      workspacePath: "/tmp/demo",
      workspaceSnapshot: snapshot,
      tokenMode: .standard
    )
    let saverPrompt = NativePromptBuilder.buildSystemPrompt(
      workspacePath: "/tmp/demo",
      workspaceSnapshot: snapshot,
      tokenMode: .saver
    )

    #expect(!standardPrompt.contains("# workspaceLayout"))
    #expect(!standardPrompt.contains("# Token & cache hygiene"))
    #expect(saverPrompt.contains("# workspaceLayout"))
    #expect(saverPrompt.contains("# Token & cache hygiene"))

    let standardTools = NativeWorkspaceTools.definitions(for: .autonomous, tokenMode: .standard).map(\.name)
    let saverTools = NativeWorkspaceTools.definitions(for: .autonomous, tokenMode: .saver).map(\.name)
    #expect(!standardTools.contains("Outline"))
    #expect(saverTools.contains("Outline"))
  }

  @Test("NativeEditMatcher provides 4.2.0 progressive matching, structured diff, stale guard, and encoding checks")
  func testNativeEditMatcher420Parity() async throws {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("zcode-edit-parity-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // 1. Curly quote normalization & preservation + CRLF preservation
    let legalFile = tmpDir.appendingPathComponent("brief.md")
    let initialLegal = "Line 1\r\nThe statute states \u{201C}Civ. Code § 1793.22(b)(4)\u{201D} applies.\r\nLine 3\r\n"
    try initialLegal.write(to: legalFile, atomically: true, encoding: .utf8)

    let tracker = NativeReadFileStateTracker()
    // Must fail before Read
    let editBeforeRead = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(
        id: "e0",
        name: "Edit",
        argumentsJSON: #"{"path":"brief.md","old_string":"Line 1","new_string":"Line 1b"}"#
      ),
      workspacePath: tmpDir.path,
      interactionMode: .autonomous,
      tokenMode: .standard,
      readFileStateTracker: tracker
    )
    #expect(editBeforeRead.isError)
    #expect(editBeforeRead.record.rawOutput.contains("not been read yet"))

    // Read file -> records state
    let readRes = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(id: "r1", name: "Read", argumentsJSON: #"{"path":"brief.md"}"#),
      workspacePath: tmpDir.path,
      interactionMode: .autonomous,
      tokenMode: .standard,
      readFileStateTracker: tracker
    )
    #expect(!readRes.isError)

    // Edit using straight quotes against curly quotes in file -> succeeds, preserves curly quotes & CRLF, returns structured diff
    let editRes = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(
        id: "e1",
        name: "Edit",
        argumentsJSON: #"{"file_path":"brief.md","oldString":"\"Civ. Code § 1793.22(b)(4)\"","newString":"\"Civ. Code § 1793.22(b)(1)\""}"#
      ),
      workspacePath: tmpDir.path,
      interactionMode: .autonomous,
      tokenMode: .standard,
      readFileStateTracker: tracker
    )
    #expect(!editRes.isError)
    #expect(editRes.record.rawOutput.contains("no need to Read it back"))
    #expect(editRes.record.rawOutput.contains("@@ "))
    let updatedOnDisk = try String(contentsOf: legalFile, encoding: .utf8)
    #expect(updatedOnDisk.contains("\u{201C}Civ. Code § 1793.22(b)(1)\u{201D}"))
    #expect(updatedOnDisk.contains("\r\n"))

    // External modification triggers stale file guard
    try (updatedOnDisk + "External line\r\n").write(to: legalFile, atomically: true, encoding: .utf8)
    let staleRes = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(
        id: "e2",
        name: "Edit",
        argumentsJSON: #"{"path":"brief.md","old_string":"Line 3","new_string":"Line 3b"}"#
      ),
      workspacePath: tmpDir.path,
      interactionMode: .autonomous,
      tokenMode: .standard,
      readFileStateTracker: tracker
    )
    #expect(staleRes.isError)
    #expect(staleRes.record.rawOutput.contains("modified since read"))

    // Notebook & binary guards
    let nbFile = tmpDir.appendingPathComponent("analysis.ipynb")
    try "{}".write(to: nbFile, atomically: true, encoding: .utf8)
    let nbRes = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(
        id: "e3",
        name: "Edit",
        argumentsJSON: #"{"path":"analysis.ipynb","old_string":"{}","new_string":"{\"cells\":[]}"}"#
      ),
      workspacePath: tmpDir.path,
      interactionMode: .autonomous,
      tokenMode: .standard
    )
    #expect(nbRes.isError)
    #expect(nbRes.record.rawOutput.contains("Jupyter Notebook"))

    // Line-number prefix stripping + indentation-flexible match
    let stripped = try NativeEditMatcher.applyEdit(
      content: "func demo() {\n    let x = 1\n    return x\n}\n",
      oldString: "   2 |     let x = 1\n   3 |     return x",
      newString: "   2 |     let x = 2\n   3 |     return x",
      replaceAll: false,
      filePath: "demo.swift"
    )
    #expect(stripped.strategy == .lineNumberPrefixStripped)
    #expect(stripped.updatedContent.contains("let x = 2"))
  }

  @Test("GenerationIntegrityChecker flags repeated words, collapsed table rows, and inline loops while skipping code fences")
  func generationIntegrityCheckerDetectsCorruption() {
    let clean = """
      # Summary
      Everything in this document is verified and well-structured.

      ```swift
      // the the inside a code fence should be ignored
      let row = "| same | same | same |"
      ```
      """
    #expect(GenerationIntegrityChecker.inspect(clean).isEmpty)

    let corrupted = """
      This sentence has the the duplicated word.
      | Date | Amount | Status |
      |------|--------|--------|
      | 2025-04-01 | $1,250.00 | Paid |
      | 2025-04-01 | $1,250.00 | Paid |
      | 2025-04-01 | $1,250.00 | Paid |
      Citation loop: Civ. Code § 1793.22(b)(1) Civ. Code § 1793.22(b)(1) Civ. Code § 1793.22(b)(1)
      """
    let findings = GenerationIntegrityChecker.inspect(corrupted)
    #expect(findings.contains { $0.kind == .repeatedWord })
    #expect(findings.contains { $0.kind == .repeatedTableRow })
    #expect(findings.contains { $0.kind == .repeatedInlineFragment })
    let banner = GenerationIntegrityChecker.advisoryBanner(for: findings)
    #expect(banner?.contains("NOT auto-modified") == true)
  }

  @Test("Grep finds matches inside .zcode/scratch when explicitly targeted while ignoring .zcode on default scan")
  func grepSupportsExplicitZCodePath() async throws {
    let workspace = FileManager.default.temporaryDirectory
      .appendingPathComponent("zcode_grep_hidden_\(UUID().uuidString)", isDirectory: true)
    let scratchDir = workspace.appendingPathComponent(".zcode/scratch", isDirectory: true)
    try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: workspace) }

    let invoices = scratchDir.appendingPathComponent("invoices.txt")
    try "##### 2025-Apr-01.pdf\nInvoice #1001 Total $450\nInvoice #1002 Total $900\n"
      .write(to: invoices, atomically: true, encoding: .utf8)

    // Explicit file path inside .zcode/scratch should match
    let fileGrep = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(
        id: "g1",
        name: "Grep",
        argumentsJSON: "{\"pattern\":\"##### 2025-Apr-01.pdf\",\"path\":\".zcode/scratch/invoices.txt\"}"
      ),
      workspacePath: workspace.path,
      interactionMode: .autonomous,
      tokenMode: .standard
    )
    #expect(!fileGrep.isError)
    #expect(fileGrep.record.rawOutput.contains("2025-Apr-01.pdf"))

    // Explicit directory path inside .zcode/scratch should match
    let dirGrep = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(
        id: "g2",
        name: "Grep",
        argumentsJSON: #"{"pattern":"Invoice #","path":".zcode/scratch"}"#
      ),
      workspacePath: workspace.path,
      interactionMode: .autonomous,
      tokenMode: .standard
    )
    #expect(!dirGrep.isError)
    #expect(dirGrep.record.rawOutput.contains("Invoice #1001"))
    #expect(dirGrep.record.rawOutput.contains("Invoice #1002"))

    // Default workspace-wide grep without explicit path still skips .zcode
    let defaultGrep = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(
        id: "g3",
        name: "Grep",
        argumentsJSON: #"{"pattern":"Invoice #"}"#
      ),
      workspacePath: workspace.path,
      interactionMode: .autonomous,
      tokenMode: .standard
    )
    #expect(!defaultGrep.isError)
    #expect(!defaultGrep.record.rawOutput.contains("Invoice #1001"))
  }

  @Test("WireHistoryCompactor marks evicted Read stubs as NOT SOURCE CONTENT without echoing File line range")
  func wireHistoryCompactorReadStubIsUnmistakable() throws {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("zcode_read_stub_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let readPayload = "File: report.md (lines 1-70 of 209)\n" + String(repeating: "   1 | sample line\n", count: 40)
    var wire: [AgentWireMessage] = [
      .toolResults([ToolResultPayload(toolCallID: "r1", toolName: "Read", content: readPayload, isError: false)]),
      .toolResults([ToolResultPayload(toolCallID: "r2", toolName: "Read", content: "recent 1", isError: false)]),
      .toolResults([ToolResultPayload(toolCallID: "r3", toolName: "Read", content: "recent 2", isError: false)]),
    ]

    let reclaimed = WireHistoryCompactor.compactOldToolResults(
      in: &wire,
      keepRecentToolWaves: 2,
      minBytesToCompact: 200,
      workspacePath: tmpDir.path
    )
    #expect(reclaimed > 0)
    guard case .toolResults(let wave0) = wire[0] else {
      Issue.record("Expected wave 0 toolResults")
      return
    }
    let stub = wave0[0].content
    #expect(stub.contains("EVICTED BY TOKEN SAVER — NOT SOURCE CONTENT"))
    #expect(!stub.contains("File: report.md (lines 1-70 of 209)"))
    #expect(stub.contains(".zcode/compact/r1-Read.txt"))
  }

  @Test("Write rejects duplicate workspace root basename path and NativeShellRunner validates missing cwd")
  func writeDuplicateRootGuardAndBashMissingCwd() async throws {
    let parent = FileManager.default.temporaryDirectory
      .appendingPathComponent("zcode_guard_\(UUID().uuidString)", isDirectory: true)
    let workspace = parent.appendingPathComponent("tesla-case-1227", isDirectory: true)
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: parent) }

    // Duplicate root basename should be rejected with clear hint
    let badWrite = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(
        id: "w1",
        name: "Write",
        argumentsJSON: #"{"path":"tesla-case-1227/X.md","content":"hello"}"#
      ),
      workspacePath: workspace.path,
      interactionMode: .autonomous,
      tokenMode: .standard
    )
    #expect(badWrite.isError)
    #expect(badWrite.record.rawOutput.contains("duplicates the workspace root folder name"))
    #expect(badWrite.record.rawOutput.contains("Use 'X.md'"))
    #expect(!FileManager.default.fileExists(atPath: workspace.appendingPathComponent("tesla-case-1227/X.md").path))

    // Writing at workspace root succeeds and reports resolved relative path
    let goodWrite = await NativeWorkspaceTools.execute(
      request: ToolCallRequest(
        id: "w2",
        name: "Write",
        argumentsJSON: #"{"path":"X.md","content":"hello world"}"#
      ),
      workspacePath: workspace.path,
      interactionMode: .autonomous,
      tokenMode: .standard
    )
    #expect(!goodWrite.isError)
    #expect(goodWrite.record.rawOutput.contains("Wrote X.md"))

    // Missing cwd in NativeShellRunner returns an explicit error naming the missing path
    let missingDir = parent.appendingPathComponent("deleted-workspace").path
    let bashRes = await NativeShellRunner.run(command: "pwd", workspacePath: missingDir, tokenMode: .standard)
    #expect(bashRes.exitCode != 0)
    #expect(bashRes.rawOutput.contains("does not exist on disk"))
    #expect(bashRes.rawOutput.contains(missingDir))
  }

  @Test("NativeImageOCR retry ladder handles tall 1080x2424 screenshot PNGs")
  func imageOCRTallScreenshotSucceeds() throws {
    #expect(NativeImageOCR.buildOCRRetryDimensions(startingAt: 1800) == [1800, 1280, 1024])

    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("zcode_tall_ocr_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let pngURL = tmpDir.appendingPathComponent("Screenshot_tall.png")
    let width = 1080
    let height = 2424
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
      let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      )
    else {
      Issue.record("Failed to create tall bitmap context")
      return
    }
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    if let cgImg = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(pngURL as CFURL, UTType.png.identifier as CFString, 1, nil)
    {
      CGImageDestinationAddImage(dest, cgImg, nil)
      CGImageDestinationFinalize(dest)
    }

    let result = try NativeImageOCR.extractText(from: pngURL)
    #expect(result.width > 0 && result.height > 0)
    #expect(result.text.contains("Image OCR: Screenshot_tall.png"))
  }
}

private actor ActorCounter {
  private var count = 0
  func next() -> Int {
    count += 1
    return count
  }
}

private actor ActorFlag {
  private(set) var value = false
  func setTrue() { value = true }
}

private actor ActorStringList {
  private(set) var values: [String] = []
  func append(_ v: String) { values.append(v) }
}
