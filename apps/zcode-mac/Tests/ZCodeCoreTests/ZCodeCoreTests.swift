import Foundation
import SQLite3
import Testing
@testable import ZCodeCore

@Suite("ZCodeCore Native Token Saver Tests")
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

  @Test("ZCodeSettingsStore preserves unknown upstream keys")
  func settingsStorePreservesUnknownKeys() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mac-settings-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmp) }

    try #"{"locale":"en-US","customUpstreamFlag":true,"tokenOptimizationMode":"standard"}"#.write(
      to: tmp,
      atomically: true,
      encoding: .utf8
    )

    let store = ZCodeSettingsStore(fileURL: tmp)
    var prefs = store.load()
    #expect(prefs.tokenOptimizationMode == .standard)
    prefs.tokenOptimizationMode = .saver
    prefs.toolSearchMode = .auto
    try store.save(prefs)

    let rawData = try Data(contentsOf: tmp)
    let rawObj = try #require(JSONSerialization.jsonObject(with: rawData) as? [String: Any])
    #expect(rawObj["locale"] as? String == "en-US")
    #expect(rawObj["customUpstreamFlag"] as? Bool == true)
    #expect(rawObj["tokenOptimizationMode"] as? String == "saver")
    #expect(rawObj["toolSearchMode"] as? String == "auto")
  }

  @Test("ZCodeTaskIndexStore reads ZCode tasks-index.sqlite schema")
  func taskIndexStoreReadsSQLiteSchema() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-mac-tasks-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: tmp) }

    var db: OpaquePointer?
    #expect(sqlite3_open(tmp.path, &db) == SQLITE_OK)
    let setupSQL = """
      CREATE TABLE projects (project_id TEXT PRIMARY KEY, name TEXT, position INTEGER, pinned INTEGER, deleted INTEGER, updated_at INTEGER);
      CREATE TABLE project_roots (project_id TEXT, root_path TEXT, is_primary INTEGER);
      CREATE TABLE tasks (workspace_key TEXT, workspace_path TEXT, task_id TEXT, title TEXT, cli_title TEXT, task_status TEXT, cli_last_outcome TEXT, mode TEXT, model TEXT, provider TEXT, pinned INTEGER, archived INTEGER, deleted INTEGER, cli_deleted INTEGER, created_at INTEGER, updated_at INTEGER);
      INSERT INTO projects VALUES ('p1', 'ZCode', 0, 1, 0, 1735200000000);
      INSERT INTO project_roots VALUES ('p1', '/tmp/zcode', 1);
      INSERT INTO tasks VALUES ('/tmp/zcode', '/tmp/zcode', 't1', 'Implement Swift app', NULL, 'completed', NULL, 'build', 'claude-sonnet', 'anthropic', 1, 0, 0, 0, 1735200000000, 1735200000000);
      """
    #expect(sqlite3_exec(db, setupSQL, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)

    let store = ZCodeTaskIndexStore(databaseURL: tmp)
    let projects = store.loadProjects()
    #expect(projects.count == 1)
    #expect(projects.first?.name == "ZCode")

    let tasks = store.loadTasks(workspacePath: "/tmp/zcode")
    #expect(tasks.count == 1)
    #expect(tasks.first?.title == "Implement Swift app")
    #expect(tasks.first?.pinned == true)
  }
}
