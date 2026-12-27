import AppKit
import Foundation
import Observation
import ZCodeCore

public enum WorkspaceSection: String, CaseIterable, Identifiable {
  case chat
  case telemetry
  case outline

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .chat: return "Chat"
    case .telemetry: return "Token Telemetry"
    case .outline: return "Code Outline"
    }
  }

  public var symbolName: String {
    switch self {
    case .chat: return "bubble.left.and.text.bubble.right"
    case .telemetry: return "gauge.with.dots.needle.67percent"
    case .outline: return "list.bullet.indent"
    }
  }
}

@MainActor
@Observable
public final class AppViewModel {
  // Navigation & layout
  public var activeSection: WorkspaceSection = .chat
  public var showInspector = true
  public var showTerminal = false
  public var showContextPopover = false
  public var sidebarFilter = ""

  // Shared ZCode preferences (~/.zcode/v2/setting.json)
  public var preferences: ZCodeAppPreferences
  public var interactionMode: AgentInteractionMode = .build
  public var engineMode: ExecutionEngineMode
  public var directProvider: DirectProviderKind
  public var directEndpoint: String
  public var directModel: String
  public var directAPIKey: String

  // Workspaces & tasks (live from ~/.zcode/v2/tasks-index.sqlite)
  public var projects: [WorkspaceProject] = []
  public var selectedWorkspacePath: String = ""
  public var tasks: [TaskRecord] = []
  public var selectedTaskID: String?

  // Conversation state
  public var messages: [ChatMessage] = []
  public var composerText = ""
  public var isGenerating = false
  public var statusBanner: String?
  public var contextUsage = ContextUsageState()
  public var workspaceSnapshot: WorkspaceSnapshot?
  public var discoveredCLI: CLIBridgeEndpoint?

  // Telemetry & Outline
  public var benchmarkReport = AggregateBenchmarkReport(sessions: [])
  public var workspaceFiles: [String] = []
  public var selectedOutlineFile: String?
  public var activeOutline: OutlineResult?
  public var activeSlicePreview: String = ""
  public var outlineFilter = ""

  // Native PTY Terminal
  public var terminalOutput = ""
  public var terminalInput = ""
  public var isTerminalRunning = false
  private let ptySession = PtyTerminalSession()

  // Stores & async streaming task
  private let settingsStore = ZCodeSettingsStore()
  private let taskStore = ZCodeTaskIndexStore()
  private var activeStreamTask: Task<Void, Never>?

  private let defaults = UserDefaults.standard

  public init() {
    let loadedPrefs = settingsStore.load()
    self.preferences = loadedPrefs

    let savedEngine = defaults.string(forKey: "zcode.mac.engineMode")
      .flatMap(ExecutionEngineMode.init(rawValue:)) ?? .zcodeCLI
    self.engineMode = savedEngine

    let savedProvider = defaults.string(forKey: "zcode.mac.directProvider")
      .flatMap(DirectProviderKind.init(rawValue:)) ?? .anthropic
    self.directProvider = savedProvider
    self.directEndpoint = defaults.string(forKey: "zcode.mac.directEndpoint") ?? savedProvider.defaultEndpoint
    self.directModel = defaults.string(forKey: "zcode.mac.directModel") ?? savedProvider.defaultModel
    self.directAPIKey = KeychainSecretStore.load(account: "direct_api_key_\(savedProvider.rawValue)") ?? ""

    reloadFromDisk()
  }

  public var filteredTasks: [TaskRecord] {
    let query = sidebarFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return tasks.filter { task in
      guard !task.archived else { return false }
      if query.isEmpty { return true }
      return task.title.lowercased().contains(query) || task.workspacePath.lowercased().contains(query)
    }
  }

  public var activeWorkspaceName: String {
    guard !selectedWorkspacePath.isEmpty else { return "No Workspace" }
    return URL(fileURLWithPath: selectedWorkspacePath).lastPathComponent
  }

  public func reloadFromDisk() {
    preferences = settingsStore.load()
    var loadedProjects = taskStore.loadProjects()

    // Merge recentProjects from setting.json if not already present in SQLite.
    let existingPaths = Set(loadedProjects.map(\.rootPath))
    for path in preferences.recentProjects where !existingPaths.contains(path) && FileManager.default.fileExists(atPath: path) {
      loadedProjects.append(
        WorkspaceProject(
          id: "recent:\(path)",
          name: URL(fileURLWithPath: path).lastPathComponent,
          rootPath: path
        )
      )
    }

    if loadedProjects.isEmpty {
      let cwd = FileManager.default.currentDirectoryPath
      loadedProjects.append(
        WorkspaceProject(id: "cwd", name: URL(fileURLWithPath: cwd).lastPathComponent, rootPath: cwd)
      )
    }

    projects = loadedProjects
    if selectedWorkspacePath.isEmpty {
      if let last = preferences.lastActiveWorkspace, FileManager.default.fileExists(atPath: last) {
        selectedWorkspacePath = last
      } else {
        selectedWorkspacePath = loadedProjects.first?.rootPath ?? FileManager.default.currentDirectoryPath
      }
    }

    selectWorkspace(selectedWorkspacePath)
    refreshBenchmark()
  }

  public func selectWorkspace(_ path: String) {
    selectedWorkspacePath = path
    tasks = taskStore.loadTasks(workspacePath: path)
    if tasks.isEmpty {
      tasks = taskStore.loadTasks(workspacePath: nil, limit: 40)
    }
    discoveredCLI = ZCodeCLIBridge.discoverEndpoint(workspacePath: path)
    refreshWorkspaceSnapshot()
    refreshWorkspaceFiles()
    preferences.lastActiveWorkspace = path
    persistPreferences()

    if showTerminal {
      restartTerminal()
    }
  }

  public func openWorkspacePanel() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "Open Workspace"
    panel.message = "Choose a local project folder for ZCode"
    if panel.runModal() == .OK, let url = panel.url {
      let path = url.standardizedFileURL.path
      if !projects.contains(where: { $0.rootPath == path }) {
        projects.insert(
          WorkspaceProject(id: "local:\(path)", name: url.lastPathComponent, rootPath: path),
          at: 0
        )
      }
      selectWorkspace(path)
    }
  }

  public func setTokenOptimizationMode(_ mode: TokenOptimizationMode) {
    preferences.tokenOptimizationMode = mode
    persistPreferences()
  }

  public func setToolSearchMode(_ mode: ToolSearchMode) {
    preferences.toolSearchMode = mode
    persistPreferences()
  }

  public func persistDirectAPISettings() {
    defaults.set(engineMode.rawValue, forKey: "zcode.mac.engineMode")
    defaults.set(directProvider.rawValue, forKey: "zcode.mac.directProvider")
    defaults.set(directEndpoint, forKey: "zcode.mac.directEndpoint")
    defaults.set(directModel, forKey: "zcode.mac.directModel")
    let trimmedKey = directAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedKey.isEmpty {
      KeychainSecretStore.delete(account: "direct_api_key_\(directProvider.rawValue)")
    } else {
      _ = KeychainSecretStore.save(secret: trimmedKey, account: "direct_api_key_\(directProvider.rawValue)")
    }
  }

  public func switchDirectProvider(_ provider: DirectProviderKind) {
    directProvider = provider
    directEndpoint = provider.defaultEndpoint
    directModel = provider.defaultModel
    directAPIKey = KeychainSecretStore.load(account: "direct_api_key_\(provider.rawValue)") ?? ""
    persistDirectAPISettings()
  }

  public func persistPreferences() {
    try? settingsStore.save(preferences)
  }

  public func refreshWorkspaceSnapshot() {
    let path = selectedWorkspacePath
    Task.detached(priority: .userInitiated) {
      let snap = WorkspaceSnapshotter.capture(workspacePath: path)
      await MainActor.run {
        if self.selectedWorkspacePath == path {
          self.workspaceSnapshot = snap
        }
      }
    }
  }

  public func refreshBenchmark() {
    Task.detached(priority: .utility) {
      let report = TokenBenchmarkAnalyzer.analyzeDirectory()
      await MainActor.run {
        self.benchmarkReport = report
      }
    }
  }

  public func refreshWorkspaceFiles() {
    let rootPath = selectedWorkspacePath
    Task.detached(priority: .utility) {
      let files = Self.enumerateSourceFiles(in: rootPath, limit: 250)
      await MainActor.run {
        guard self.selectedWorkspacePath == rootPath else { return }
        self.workspaceFiles = files
        if self.selectedOutlineFile == nil, let first = files.first {
          self.inspectOutline(relativePath: first)
        }
      }
    }
  }

  public func inspectOutline(relativePath: String) {
    selectedOutlineFile = relativePath
    let rootURL = URL(fileURLWithPath: selectedWorkspacePath)
    let fileURL = rootURL.appendingPathComponent(relativePath)
    Task.detached(priority: .userInitiated) {
      let result = try? StructuralOutliner.outlineFile(at: fileURL, workspaceRoot: rootURL)
      await MainActor.run {
        self.activeOutline = result
        if let firstEntry = result?.entries.first {
          self.loadSlicePreview(relativePath: relativePath, aroundLine: firstEntry.line)
        } else {
          self.activeSlicePreview = ""
        }
      }
    }
  }

  public func loadSlicePreview(relativePath: String, aroundLine line: Int, radius: Int = 14) {
    let fileURL = URL(fileURLWithPath: selectedWorkspacePath).appendingPathComponent(relativePath)
    guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
      activeSlicePreview = ""
      return
    }
    let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
    guard !lines.isEmpty else { return }
    let start = max(1, line - 3)
    let end = min(lines.count, line + radius)
    var rendered: [String] = []
    for idx in start...end {
      let marker = idx == line ? "▶" : " "
      rendered.append(String(format: "%@ %4d │ %@", marker, idx, String(lines[idx - 1])))
    }
    activeSlicePreview = rendered.joined(separator: "\n")
  }

  public func startNewConversation() {
    cancelGeneration()
    selectedTaskID = nil
    messages = []
    contextUsage = ContextUsageState()
    statusBanner = nil
    activeSection = .chat
  }

  public func selectTask(_ task: TaskRecord) {
    selectedTaskID = task.id
    if task.workspacePath != selectedWorkspacePath && FileManager.default.fileExists(atPath: task.workspacePath) {
      selectedWorkspacePath = task.workspacePath
      refreshWorkspaceSnapshot()
      refreshWorkspaceFiles()
    }
    activeSection = .chat
    messages = [
      ChatMessage(
        role: .system,
        text: "Loaded ZCode task **\(task.title)** (`\(task.mode)` · `\(task.model ?? "default")`). Send a follow-up message or run `/outline`, `/snapshot`, `/compact`, `/benchmark`, or `!<shell cmd>`."
      ),
    ]
  }

  public func runMicrocompactNow() {
    let result = Microcompactor.compact(
      messages: messages,
      mode: preferences.tokenOptimizationMode,
      now: Date().addingTimeInterval(3600), // explicit manual compact trims all older turns
      keepRecentMessages: 2
    )
    messages = result.messages
    let note = result.trimmedToolCallCount > 0
      ? "Compacted \(result.trimmedToolCallCount) older tool outputs, reclaiming \(ByteFormatter.format(result.reclaimedBytes))."
      : "Context is already compact — no stale tool outputs to trim."
    messages.append(ChatMessage(role: .system, text: note))
  }

  public func cancelGeneration() {
    activeStreamTask?.cancel()
    activeStreamTask = nil
    isGenerating = false
    if let lastIdx = messages.indices.last, messages[lastIdx].isStreaming {
      messages[lastIdx].isStreaming = false
    }
  }

  public func sendComposerPrompt() {
    let prompt = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prompt.isEmpty, !isGenerating else { return }
    composerText = ""
    sendPrompt(prompt)
  }

  public func sendPrompt(_ prompt: String) {
    activeSection = .chat
    statusBanner = nil
    messages.append(ChatMessage(role: .user, text: prompt))

    // Built-in instant native commands (zero network latency)
    if prompt.hasPrefix("!") {
      let cmd = String(prompt.dropFirst()).trimmingCharacters(in: .whitespaces)
      executeLocalShellCommand(cmd)
      return
    }
    if prompt.hasPrefix("/outline ") {
      let rel = String(prompt.dropFirst(9)).trimmingCharacters(in: .whitespaces)
      executeLocalOutline(relativePath: rel)
      return
    }
    if prompt == "/snapshot" {
      let snap = WorkspaceSnapshotter.capture(workspacePath: selectedWorkspacePath)
      workspaceSnapshot = snap
      messages.append(
        ChatMessage(
          role: .assistant,
          text: "Captured workspace snapshot (\(snap.byteCount) bytes, cap 1,024 B):\n\n```\n\(snap.text)\n```"
        )
      )
      return
    }
    if prompt == "/compact" {
      runMicrocompactNow()
      return
    }
    if prompt == "/benchmark" {
      let report = TokenBenchmarkAnalyzer.analyzeDirectory()
      benchmarkReport = report
      let summary = """
      Analyzed **\(report.sessions.count)** local rollout sessions (`~/.zcode/cli/rollout`):
      - **Turns / Logical Actions**: \(report.totalTurns) / \(report.totalLogicalActions) (\(String(format: "%.2fx", report.batchingRatio)) batching)
      - **Prompt Cache Hit Rate**: \(String(format: "%.1f%%", report.cacheHitRate * 100))
      - **Input / Cache Read**: \(ByteFormatter.formatTokens(report.totalInputTokens)) / \(ByteFormatter.formatTokens(report.totalCacheReadTokens))
      - **Tool Payload Bytes**: \(ByteFormatter.format(report.totalToolBytes))
      """
      messages.append(ChatMessage(role: .assistant, text: summary))
      return
    }

    // Automatic cache-TTL-aligned microcompact before sending when in Token Saver mode
    if preferences.tokenOptimizationMode == .saver {
      let mc = Microcompactor.compact(messages: messages, mode: .saver)
      if mc.trimmedToolCallCount > 0 {
        messages = mc.messages
      }
    }

    let assistantID = UUID().uuidString
    messages.append(ChatMessage(id: assistantID, role: .assistant, text: "", isStreaming: true))
    isGenerating = true

    let workspace = selectedWorkspacePath
    let tokenMode = preferences.tokenOptimizationMode
    let toolSearch = preferences.toolSearchMode
    let currentEngine = engineMode
    let cliEndpoint = discoveredCLI ?? ZCodeCLIBridge.discoverEndpoint(workspacePath: workspace)
    let snapshot = workspaceSnapshot
    let historySnapshot = messages.dropLast()
    let directConfig = DirectLLMConfig(
      provider: directProvider,
      endpointURL: directEndpoint,
      model: directModel,
      apiKey: directAPIKey
    )

    activeStreamTask = Task {
      do {
        if currentEngine == .zcodeCLI, let endpoint = cliEndpoint {
          let stream = ZCodeCLIBridge.runPrompt(
            endpoint: endpoint,
            prompt: prompt,
            workspacePath: workspace,
            tokenMode: tokenMode,
            toolSearchMode: toolSearch
          )
          for try await event in stream {
            switch event {
            case .textDelta(let delta):
              appendAssistantText(id: assistantID, delta: delta)
            case .toolResult(let tool):
              appendAssistantTool(id: assistantID, tool: tool)
            case .status(let status):
              statusBanner = status
            case .finished:
              break
            }
          }
        } else if !directConfig.apiKey.isEmpty {
          let systemPrompt = NativePromptBuilder.buildSystemPrompt(
            workspaceSnapshot: snapshot,
            tokenMode: tokenMode
          )
          let stream = DirectLLMClient.streamCompletion(
            config: directConfig,
            systemPrompt: systemPrompt,
            messages: Array(historySnapshot)
          )
          for try await event in stream {
            switch event {
            case .textDelta(let delta):
              appendAssistantText(id: assistantID, delta: delta)
            case .usage(let input, let output, let cacheRead, let cacheWrite):
              contextUsage.inputTokens += input
              contextUsage.outputTokens += output
              contextUsage.cacheReadTokens += cacheRead
              contextUsage.cacheWriteTokens += cacheWrite
            case .completed:
              break
            }
          }
        } else {
          appendAssistantText(
            id: assistantID,
            delta: """
            No local `zcode` CLI or Direct API key is currently configured.

            - **Use existing ZCode CLI**: Build or install `zcode` (or open the ZCode repo workspace) — detected automatically under **Settings → Engine & API**.
            - **Use Pure Swift Direct API**: Add an Anthropic or OpenAI/Z.AI API key in **Settings (⌘,) → Engine & API** (stored in macOS Keychain).
            - **Try built-in zero-latency native tools right now**: `/snapshot`, `/outline <file>`, `/benchmark`, `/compact`, or `!<shell command>` (e.g. `!git status`).
            """
          )
        }
      } catch is CancellationError {
        appendAssistantText(id: assistantID, delta: "\n\n_(cancelled)_")
      } catch {
        appendAssistantText(id: assistantID, delta: "\n\n**Error:** \(error.localizedDescription)")
      }

      finishStreaming(id: assistantID)
    }
  }

  private func executeLocalShellCommand(_ command: String) {
    guard !command.isEmpty else { return }
    let assistantID = UUID().uuidString
    messages.append(ChatMessage(id: assistantID, role: .assistant, text: "Running `\(command)`…", isStreaming: true))
    isGenerating = true
    let workspace = selectedWorkspacePath
    let tokenMode = preferences.tokenOptimizationMode

    activeStreamTask = Task {
      let record = await NativeShellRunner.run(
        command: command,
        workspacePath: workspace,
        tokenMode: tokenMode
      )
      contextUsage.totalRawToolBytes += record.rawBytes
      contextUsage.totalCompactedToolBytes += record.compactedBytes

      if let idx = messages.firstIndex(where: { $0.id == assistantID }) {
        let statusText = record.exitCode == 0 ? "Completed" : "Exited with status \(record.exitCode ?? -1)"
        let savingsNote = record.bytesSaved > 0
          ? " · Token Saver compacted **\(ByteFormatter.format(record.rawBytes)) → \(ByteFormatter.format(record.compactedBytes))** (saved \(ByteFormatter.format(record.bytesSaved)))"
          : ""
        messages[idx].text = "\(statusText) in \(record.durationMs) ms\(savingsNote)."
        messages[idx].toolCalls.append(record)
        messages[idx].isStreaming = false
      }
      isGenerating = false
    }
  }

  private func executeLocalOutline(relativePath: String) {
    let rootURL = URL(fileURLWithPath: selectedWorkspacePath)
    let fileURL = rootURL.appendingPathComponent(relativePath)
    do {
      let result = try StructuralOutliner.outlineFile(at: fileURL, workspaceRoot: rootURL)
      contextUsage.totalRawToolBytes += result.rawBytes
      contextUsage.totalCompactedToolBytes += result.outlineBytes
      let tool = ToolCallRecord(
        toolName: "Outline",
        summary: result.relativePath,
        rawOutput: String(repeating: " ", count: result.rawBytes),
        compactedOutput: result.renderedText,
        exitCode: 0,
        durationMs: 1
      )
      messages.append(
        ChatMessage(
          role: .assistant,
          text: "Extracted **\(result.entries.count)** symbols from `\(result.relativePath)` — **\(ByteFormatter.format(result.outlineBytes))** outline vs. **\(ByteFormatter.format(result.rawBytes))** raw read (saved **\(ByteFormatter.format(result.savedBytes))**).",
          toolCalls: [tool]
        )
      )
    } catch {
      messages.append(ChatMessage(role: .assistant, text: "Could not outline `\(relativePath)`: \(error.localizedDescription)"))
    }
  }

  private func appendAssistantText(id: String, delta: String) {
    guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
    messages[idx].text += delta
  }

  private func appendAssistantTool(id: String, tool: ToolCallRecord) {
    guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
    messages[idx].toolCalls.append(tool)
    contextUsage.totalRawToolBytes += tool.rawBytes
    contextUsage.totalCompactedToolBytes += tool.compactedBytes
  }

  private func finishStreaming(id: String) {
    if let idx = messages.firstIndex(where: { $0.id == id }) {
      messages[idx].isStreaming = false
    }
    isGenerating = false
    statusBanner = nil
    activeStreamTask = nil
  }

  // MARK: - Native PTY Terminal

  public func toggleTerminal() {
    showTerminal.toggle()
    if showTerminal && !isTerminalRunning {
      restartTerminal()
    }
  }

  public func restartTerminal() {
    ptySession.stop()
    terminalOutput = ""
    let dir = selectedWorkspacePath.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.path : selectedWorkspacePath
    do {
      try ptySession.start(
        workingDirectory: dir,
        onOutput: { [weak self] chunk in
          let clean = OutputCompactor.normalizeTerminalText(chunk)
          Task { @MainActor in
            guard let self else { return }
            self.terminalOutput.append(clean)
            if self.terminalOutput.count > 48_000 {
              self.terminalOutput = String(self.terminalOutput.suffix(36_000))
            }
          }
        },
        onExit: { [weak self] _ in
          Task { @MainActor in
            self?.isTerminalRunning = false
          }
        }
      )
      isTerminalRunning = true
    } catch {
      terminalOutput = "Failed to start PTY shell: \(error.localizedDescription)\n"
      isTerminalRunning = false
    }
  }

  public func sendTerminalLine() {
    let line = terminalInput
    terminalInput = ""
    ptySession.send(line + "\n")
  }

  private nonisolated static func enumerateSourceFiles(in rootPath: String, limit: Int) -> [String] {
    let fm = FileManager.default
    let rootURL = URL(fileURLWithPath: rootPath).standardizedFileURL
    let skipped: Set<String> = [
      ".git", "node_modules", ".build", ".swiftpm", "dist", "build", "out",
      ".next", "target", "__pycache__", ".venv", ".e2e-cache", ".e2e-artifacts",
    ]
    let allowedExt: Set<String> = [
      "swift", "ts", "tsx", "js", "jsx", "mjs", "py", "go", "rs", "md", "json",
    ]
    guard let enumerator = fm.enumerator(
      at: rootURL,
      includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles]
    ) else { return [] }

    let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
    var collected: [String] = []
    for case let fileURL as URL in enumerator {
      let name = fileURL.lastPathComponent
      let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
      if isDir {
        if skipped.contains(name) { enumerator.skipDescendants() }
        continue
      }
      guard allowedExt.contains(fileURL.pathExtension.lowercased()) else { continue }
      let std = fileURL.standardizedFileURL.path
      if std.hasPrefix(rootPrefix) {
        collected.append(String(std.dropFirst(rootPrefix.count)))
        if collected.count >= limit { break }
      }
    }
    return collected.sorted()
  }
}
