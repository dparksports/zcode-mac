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

  // Native OAuth & Credential Import State (Zero Node)
  public var zaiAccount: ZCodeOAuthAccount?
  public var bigmodelAccount: ZCodeOAuthAccount?
  public var activeOAuthLoginProvider: ZCodeOAuthProvider?
  public var authStatusMessage: String?
  public var authErrorMessage: String?

  // Workspaces & tasks (native sessions + RO ~/.zcode/v2/tasks-index.sqlite)
  public var projects: [WorkspaceProject] = []
  public var selectedWorkspacePath: String = ""
  public var tasks: [TaskRecord] = []
  public var selectedTaskID: String?
  private var activeNativeSessionID: String = "native_\(UUID().uuidString)"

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

  // Stores & async streaming tasks
  private let settingsStore = ZCodeSettingsStore()
  private let taskStore = ZCodeTaskIndexStore()
  private let nativeSessionStore = NativeSessionStore()
  private let patResolver = CodingPlanPATResolver()
  private var activeStreamTask: Task<Void, Never>?
  private var activeOAuthTask: Task<Void, Never>?

  private let defaults = UserDefaults.standard

  public init() {
    let loadedPrefs = settingsStore.load()
    self.preferences = loadedPrefs

    // Pure Swift Agent (zero Node) is now the default execution engine.
    let savedEngine = defaults.string(forKey: "zcode.mac.engineMode")
      .flatMap(ExecutionEngineMode.init(rawValue:)) ?? .nativeSwiftDirect
    self.engineMode = savedEngine

    let savedProvider = defaults.string(forKey: "zcode.mac.directProvider")
      .flatMap(DirectProviderKind.init(rawValue:)) ?? .zaiCodingPlan
    self.directProvider = savedProvider
    self.directEndpoint = defaults.string(forKey: "zcode.mac.directEndpoint") ?? savedProvider.defaultEndpoint
    let initialModel = defaults.string(forKey: "zcode.mac.directModel") ?? savedProvider.defaultModel
    self.directModel = initialModel
    self.directAPIKey = KeychainSecretStore.load(account: "direct_api_key_\(savedProvider.rawValue)") ?? ""

    self.zaiAccount = ZCodeNativeAuthStore.loadOAuthAccount(provider: .zai)
    self.bigmodelAccount = ZCodeNativeAuthStore.loadOAuthAccount(provider: .bigmodel)
    self.contextUsage.contextWindow = DirectProviderKind.contextWindow(forModel: initialModel)

    reloadFromDisk()
  }

  public var hasActiveCredentials: Bool {
    if !directAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return true
    }
    if let oauth = directProvider.oauthProvider,
      ZCodeNativeAuthStore.loadOAuthAccessToken(provider: oauth) != nil
    {
      return true
    }
    if ZCodeNativeAuthStore.resolveEnvAPIKey(for: directProvider) != nil {
      return true
    }
    return false
  }

  public var activeAuthSummary: String {
    if !directAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return "Keychain API Key"
    }
    if let oauth = directProvider.oauthProvider,
      ZCodeNativeAuthStore.loadOAuthAccessToken(provider: oauth) != nil
    {
      let account = oauth == .zai ? zaiAccount : bigmodelAccount
      return "\(oauth.displayName) (\(account?.displayLabel ?? "Signed in"))"
    }
    if ZCodeNativeAuthStore.resolveEnvAPIKey(for: directProvider) != nil {
      return "Environment API Key"
    }
    return "Not signed in"
  }

  public var composerEngineLabel: String {
    if engineMode == .zcodeCLI {
      return discoveredCLI?.label ?? "CLI Bridge (not found)"
    }
    return "\(directModel) · Pure Swift"
  }

  /// Providers that have credentials configured (plus the active provider) for mid-session model switching.
  public var availableModelGroups: [(provider: DirectProviderKind, models: [String])] {
    var groups: [(provider: DirectProviderKind, models: [String])] = []
    for provider in DirectProviderKind.allCases {
      let hasKey = !(KeychainSecretStore.load(account: "direct_api_key_\(provider.rawValue)") ?? "").isEmpty
      let hasOAuth = provider.oauthProvider.flatMap { ZCodeNativeAuthStore.loadOAuthAccessToken(provider: $0) } != nil
      let hasEnv = ZCodeNativeAuthStore.resolveEnvAPIKey(for: provider) != nil
      if provider == directProvider || hasKey || hasOAuth || hasEnv {
        var models = provider.suggestedModels
        if provider == directProvider && !models.contains(directModel) && !directModel.isEmpty {
          models.insert(directModel, at: 0)
        }
        groups.append((provider: provider, models: models))
      }
    }
    return groups
  }

  /// Switches the active model (and optionally provider) mid-session without clearing conversation history.
  public func selectSessionModel(_ model: String, provider: DirectProviderKind? = nil) {
    let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !isGenerating else { return }

    if let provider, provider != directProvider {
      switchDirectProvider(provider)
    }
    directModel = trimmed
    contextUsage.contextWindow = DirectProviderKind.contextWindow(forModel: trimmed)
    persistDirectAPISettings()

    if contextUsage.totalUsedTokens > contextUsage.contextWindow,
      preferences.tokenOptimizationMode == .saver
    {
      runMicrocompactNow()
    }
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
    reloadTasksForWorkspace(path)
    discoveredCLI = ZCodeCLIBridge.discoverEndpoint(workspacePath: path)
    refreshWorkspaceSnapshot()
    refreshWorkspaceFiles()
    preferences.lastActiveWorkspace = path
    persistPreferences()

    if showTerminal {
      restartTerminal()
    }
  }

  private func reloadTasksForWorkspace(_ path: String) {
    let nativeTasks = nativeSessionStore.loadSessions(workspacePath: path, limit: 30)
    var indexedTasks = taskStore.loadTasks(workspacePath: path, limit: 40)
    if nativeTasks.isEmpty && indexedTasks.isEmpty {
      indexedTasks = taskStore.loadTasks(workspacePath: nil, limit: 40)
    }
    tasks = (nativeTasks + indexedTasks).sorted { a, b in
      if a.pinned != b.pinned { return a.pinned }
      return a.updatedAt > b.updatedAt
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

  // MARK: - Native OAuth Sign-In & Credential Import (Zero Node)

  public func startOAuthLogin(provider: ZCodeOAuthProvider) {
    cancelOAuthLogin()
    activeOAuthLoginProvider = provider
    authErrorMessage = nil
    authStatusMessage = "Opening \(provider.displayName) sign-in in your browser…"

    activeOAuthTask = Task {
      do {
        let flow = try await ZCodeOAuthClient.initFlow(provider: provider)
        _ = NSWorkspace.shared.open(flow.authorizeURL)
        authStatusMessage = "Waiting for browser authorization (\(provider.displayName))…"

        let completion = try await ZCodeOAuthClient.pollUntilReady(provider: provider, flow: flow)
        _ = ZCodeNativeAuthStore.saveOAuthSession(account: completion.account, accessToken: completion.accessToken)

        switch provider {
        case .zai:
          zaiAccount = completion.account
        case .bigmodel:
          bigmodelAccount = completion.account
        }

        // Automatically activate the signed-in Coding Plan provider in Pure Swift mode.
        engineMode = .nativeSwiftDirect
        switchDirectProvider(provider.correspondingProvider)
        authStatusMessage = "Signed in to \(provider.displayName) as \(completion.account.displayLabel)."
        authErrorMessage = nil
      } catch is CancellationError {
        authStatusMessage = "Sign-in cancelled."
      } catch {
        authErrorMessage = error.localizedDescription
        authStatusMessage = nil
      }
      activeOAuthLoginProvider = nil
      activeOAuthTask = nil
    }
  }

  public func cancelOAuthLogin() {
    activeOAuthTask?.cancel()
    activeOAuthTask = nil
    activeOAuthLoginProvider = nil
  }

  public func signOutOAuth(provider: ZCodeOAuthProvider) {
    ZCodeNativeAuthStore.deleteOAuthSession(provider: provider)
    switch provider {
    case .zai: zaiAccount = nil
    case .bigmodel: bigmodelAccount = nil
    }
    Task { await patResolver.clear() }
    authStatusMessage = "Signed out of \(provider.displayName)."
    authErrorMessage = nil
  }

  public func importCredentialsFromSharedZCode() {
    authErrorMessage = nil
    authStatusMessage = "Decrypting ~/.zcode/v2/credentials.json (read-only)…"

    Task.detached(priority: .userInitiated) {
      do {
        let imported = try ZCodeSharedCredentialImporter.importReadOnly()
        await MainActor.run {
          var notes: [String] = []
          if let zaiToken = imported.zaiAccessToken, let acct = imported.zaiAccount {
            _ = ZCodeNativeAuthStore.saveOAuthSession(account: acct, accessToken: zaiToken)
            self.zaiAccount = acct
            notes.append("Z.AI OAuth (\(acct.displayLabel))")
          }
          if let bmToken = imported.bigmodelAccessToken, let acct = imported.bigmodelAccount {
            _ = ZCodeNativeAuthStore.saveOAuthSession(account: acct, accessToken: bmToken)
            self.bigmodelAccount = acct
            notes.append("BigModel OAuth (\(acct.displayLabel))")
          }
          for (provider, key) in imported.apiKeysByProvider {
            _ = KeychainSecretStore.save(secret: key, account: "direct_api_key_\(provider.rawValue)")
            notes.append("\(provider.displayName) API key")
          }

          if let active = imported.activeProvider {
            self.engineMode = .nativeSwiftDirect
            self.switchDirectProvider(active.correspondingProvider)
          } else if let firstKeyProvider = imported.apiKeysByProvider.keys.first {
            self.engineMode = .nativeSwiftDirect
            self.switchDirectProvider(firstKeyProvider)
          } else {
            self.directAPIKey = KeychainSecretStore.load(account: "direct_api_key_\(self.directProvider.rawValue)") ?? ""
          }

          if notes.isEmpty {
            if imported.failedCount > 0 {
              self.authErrorMessage = "Could not decrypt \(imported.failedCount) entries (Keychain access denied or missing key). Use Browser Sign-In or paste an API key instead."
              self.authStatusMessage = nil
            } else {
              self.authStatusMessage = "No reusable OAuth tokens or API keys found in ~/.zcode/v2/credentials.json."
            }
          } else {
            self.authStatusMessage = "Imported into ZCode Native Keychain: " + notes.joined(separator: ", ") + "."
          }
        }
      } catch {
        await MainActor.run {
          self.authErrorMessage = "Import failed: \(error.localizedDescription)"
          self.authStatusMessage = nil
        }
      }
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
    activeNativeSessionID = "native_\(UUID().uuidString)"
    messages = []
    contextUsage = ContextUsageState()
    statusBanner = nil
    activeSection = .chat
  }

  public func selectTask(_ task: TaskRecord) {
    cancelGeneration()
    selectedTaskID = task.id
    if task.workspacePath != selectedWorkspacePath && FileManager.default.fileExists(atPath: task.workspacePath) {
      selectedWorkspacePath = task.workspacePath
      refreshWorkspaceSnapshot()
      refreshWorkspaceFiles()
    }
    activeSection = .chat

    if task.source == .native {
      activeNativeSessionID = task.id
      let restored = nativeSessionStore.loadMessages(sessionID: task.id)
      messages = restored.isEmpty
        ? [ChatMessage(role: .system, text: "Loaded native session **\(task.title)**.")]
        : restored
    } else {
      // Fork into a fresh native session ID if the user sends follow-ups, keeping CLI DB read-only.
      activeNativeSessionID = "native_\(UUID().uuidString)"
      let historical = taskStore.loadCLISessionMessages(sessionID: task.id)
      if historical.isEmpty {
        messages = [
          ChatMessage(
            role: .system,
            text: "Loaded ZCode task **\(task.title)** (`\(task.mode)` · `\(task.model ?? "default")`). Send a follow-up message or run `/outline`, `/snapshot`, `/compact`, `/benchmark`, or `!<shell cmd>`."
          ),
        ]
      } else {
        messages = historical
      }
    }
  }

  public func runMicrocompactNow() {
    let result = Microcompactor.compact(
      messages: messages,
      mode: preferences.tokenOptimizationMode,
      now: Date().addingTimeInterval(3600),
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
    statusBanner = nil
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
    if prompt == "/model" || prompt.hasPrefix("/model ") {
      let arg = prompt.count > 6 ? String(prompt.dropFirst(7)).trimmingCharacters(in: .whitespaces) : ""
      if arg.isEmpty {
        let list = availableModelGroups
          .map { "**\($0.provider.displayName)**: \($0.models.map { "`\($0)`" }.joined(separator: ", "))" }
          .joined(separator: "\n- ")
        messages.append(
          ChatMessage(
            role: .system,
            text: "Active model: **`\(directModel)`** (`\(directProvider.displayName)`).\nUse `/model <id>` or the composer model menu to switch:\n- \(list)"
          )
        )
      } else {
        let matchedProvider = availableModelGroups.first { $0.models.contains(arg) }?.provider
        selectSessionModel(arg, provider: matchedProvider)
        messages.append(
          ChatMessage(
            role: .system,
            text: "Switched session model to **`\(directModel)`** (`\(directProvider.displayName)`). Next turn will use this model."
          )
        )
      }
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
    messages.append(
      ChatMessage(
        id: assistantID,
        role: .assistant,
        text: "",
        model: engineMode == .nativeSwiftDirect ? directModel : nil,
        isStreaming: true
      )
    )
    isGenerating = true

    let workspace = selectedWorkspacePath
    let tokenMode = preferences.tokenOptimizationMode
    let toolSearch = preferences.toolSearchMode
    let currentEngine = engineMode
    let currentInteractionMode = interactionMode
    let cliEndpoint = discoveredCLI ?? ZCodeCLIBridge.discoverEndpoint(workspacePath: workspace)
    let snapshot = workspaceSnapshot ?? WorkspaceSnapshotter.capture(workspacePath: workspace)
    let historySnapshot = Array(messages.dropLast())
    let provider = directProvider
    let endpointURL = directEndpoint
    let model = directModel
    let manualAPIKey = directAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)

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
        } else {
          // Pure Swift Agent Engine (Zero Node)
          let (resolvedKey, usedOAuth) = try await resolveRuntimeKey(
            provider: provider,
            manualAPIKey: manualAPIKey,
            forceRefreshPAT: false
          )

          guard let apiKey = resolvedKey, !apiKey.isEmpty else {
            appendAssistantText(
              id: assistantID,
              delta: """
              **Pure Swift Agent is ready (zero Node required)** — sign in or add an API key to start:

              1. Open **Settings (`⌘,`) → Account & Engine**.
              2. Click **Sign In with Z.AI** or **BigModel**, click **Import from `~/.zcode`** (if you already signed in to ZCode), or paste an Anthropic / OpenAI / Z.AI API key (stored in macOS Keychain).
              3. Or try zero-latency local commands right now: `/snapshot`, `/outline <file>`, `/benchmark`, `/compact`, or `!<shell command>`.
              """
            )
            finishStreaming(id: assistantID, persist: false)
            return
          }

          do {
            try await executePureSwiftAgent(
              assistantID: assistantID,
              config: DirectLLMConfig(provider: provider, endpointURL: endpointURL, model: model, apiKey: apiKey),
              workspace: workspace,
              snapshot: snapshot,
              history: historySnapshot,
              tokenMode: tokenMode,
              interactionMode: currentInteractionMode
            )
          } catch DirectLLMError.httpStatus(let code, _) where usedOAuth && (code == 401 || code == 403) {
            // Refresh expired Coding Plan PAT once transparently and retry
            statusBanner = "Refreshing Coding Plan access token…"
            let (refreshedKey, _) = try await resolveRuntimeKey(
              provider: provider,
              manualAPIKey: "",
              forceRefreshPAT: true
            )
            guard let refreshedKey, !refreshedKey.isEmpty else {
              throw CodingPlanPATError.httpError(code)
            }
            try await executePureSwiftAgent(
              assistantID: assistantID,
              config: DirectLLMConfig(provider: provider, endpointURL: endpointURL, model: model, apiKey: refreshedKey),
              workspace: workspace,
              snapshot: snapshot,
              history: historySnapshot,
              tokenMode: tokenMode,
              interactionMode: currentInteractionMode
            )
          }
        }
      } catch is CancellationError {
        appendAssistantText(id: assistantID, delta: "\n\n_(cancelled)_")
      } catch {
        appendAssistantText(id: assistantID, delta: "\n\n**Error:** \(error.localizedDescription)")
      }

      finishStreaming(id: assistantID, persist: true)
    }
  }

  private func resolveRuntimeKey(
    provider: DirectProviderKind,
    manualAPIKey: String,
    forceRefreshPAT: Bool
  ) async throws -> (key: String?, usedOAuth: Bool) {
    if !manualAPIKey.isEmpty {
      return (manualAPIKey, false)
    }
    if let oauth = provider.oauthProvider,
      let loginToken = ZCodeNativeAuthStore.loadOAuthAccessToken(provider: oauth)
    {
      statusBanner = "Authenticating with \(oauth.displayName)…"
      let pat = try await patResolver.resolvePAT(
        provider: oauth,
        loginToken: loginToken,
        forceRefresh: forceRefreshPAT
      )
      return (pat, true)
    }
    if let envKey = ZCodeNativeAuthStore.resolveEnvAPIKey(for: provider) {
      return (envKey, false)
    }
    return (nil, false)
  }

  private func executePureSwiftAgent(
    assistantID: String,
    config: DirectLLMConfig,
    workspace: String,
    snapshot: WorkspaceSnapshot,
    history: [ChatMessage],
    tokenMode: TokenOptimizationMode,
    interactionMode: AgentInteractionMode
  ) async throws {
    let stream = NativeAgentEngine.runAgentLoop(
      config: config,
      workspacePath: workspace,
      workspaceSnapshot: snapshot,
      history: history,
      tokenMode: tokenMode,
      interactionMode: interactionMode
    )
    for try await event in stream {
      switch event {
      case .status(let status):
        statusBanner = status
      case .textDelta(let delta):
        appendAssistantText(id: assistantID, delta: delta)
      case .reasoningDelta(let delta):
        appendAssistantReasoning(id: assistantID, delta: delta)
      case .toolResult(let tool):
        appendAssistantTool(id: assistantID, tool: tool)
      case .usage(let input, let output, let cacheRead, let cacheWrite):
        contextUsage.inputTokens += input
        contextUsage.outputTokens += output
        contextUsage.cacheReadTokens += cacheRead
        contextUsage.cacheWriteTokens += cacheWrite
      case .finished:
        break
      }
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
      persistActiveNativeSession()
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
      persistActiveNativeSession()
    } catch {
      messages.append(ChatMessage(role: .assistant, text: "Could not outline `\(relativePath)`: \(error.localizedDescription)"))
    }
  }

  private func appendAssistantText(id: String, delta: String) {
    guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
    messages[idx].text += delta
  }

  private func appendAssistantReasoning(id: String, delta: String) {
    guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
    messages[idx].reasoning = (messages[idx].reasoning ?? "") + delta
  }

  private func appendAssistantTool(id: String, tool: ToolCallRecord) {
    guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
    messages[idx].toolCalls.append(tool)
    contextUsage.totalRawToolBytes += tool.rawBytes
    contextUsage.totalCompactedToolBytes += tool.compactedBytes
  }

  private func finishStreaming(id: String, persist: Bool) {
    if let idx = messages.firstIndex(where: { $0.id == id }) {
      messages[idx].isStreaming = false
    }
    isGenerating = false
    statusBanner = nil
    activeStreamTask = nil
    if persist {
      persistActiveNativeSession()
    }
  }

  private func persistActiveNativeSession() {
    guard !selectedWorkspacePath.isEmpty,
      let firstUser = messages.first(where: { $0.role == .user })
    else { return }
    let title = String(firstUser.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
    let snapshotMessages = messages
    let sessionID = activeNativeSessionID
    let workspace = selectedWorkspacePath
    let mode = interactionMode.rawValue
    let model = directModel
    let provider = directProvider.rawValue
    try? nativeSessionStore.saveSession(
      id: sessionID,
      workspacePath: workspace,
      title: title.isEmpty ? "Untitled Session" : title,
      mode: mode,
      model: model,
      provider: provider,
      messages: snapshotMessages
    )
    selectedTaskID = sessionID
    reloadTasksForWorkspace(workspace)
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
