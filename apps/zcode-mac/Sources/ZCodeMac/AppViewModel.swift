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
  public var showQuotaPopover = false
  public var sidebarFilter = ""

  // Shared ZCode preferences (~/.zcode/v2/setting.json)
  public var preferences: ZCodeAppPreferences
  public var interactionMode: AgentInteractionMode = .build
  public var engineMode: ExecutionEngineMode
  public var directProvider: DirectProviderKind
  public var directEndpoint: String
  public var directModel: String
  public var directAPIKey: String
  public var reasoningEffort: ReasoningEffort

  // Coding Plan Usage Remaining Quota (Z.AI / BigModel)
  public var quotaSnapshot: CodingPlanQuotaSnapshot?
  public var isLoadingQuota = false
  public var quotaError: String?

  // Pending composer file/image attachments
  public var pendingAttachments: [PromptAttachment] = []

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
  public var tasksByWorkspace: [String: [TaskRecord]] = [:]
  public var expandedProjectPaths: Set<String> = []
  public var selectedTaskID: String?
  private var activeNativeSessionID: String = "native_\(UUID().uuidString)"

  // New Project sheet state
  public var showNewProjectSheet = false
  public var newProjectName = ""
  public var newProjectParentPath = ""
  public var newProjectInitGit = true
  public var newProjectError: String?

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
    self.reasoningEffort = defaults.string(forKey: "zcode.mac.reasoningEffort")
      .flatMap(ReasoningEffort.init(rawValue:)) ?? .off

    self.zaiAccount = ZCodeNativeAuthStore.loadOAuthAccount(provider: .zai)
    self.bigmodelAccount = ZCodeNativeAuthStore.loadOAuthAccount(provider: .bigmodel)
    self.contextUsage.contextWindow = DirectProviderKind.contextWindow(forModel: initialModel)

    reloadFromDisk()
    if savedProvider.oauthProvider != nil && hasActiveCredentials {
      refreshCodingPlanQuota(force: false)
    }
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

  public func setReasoningEffort(_ effort: ReasoningEffort) {
    reasoningEffort = effort
    defaults.set(effort.rawValue, forKey: "zcode.mac.reasoningEffort")
  }

  // MARK: - Composer File & Image Attachments

  public func attachFilesPanel() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = true
    panel.prompt = "Attach"
    panel.message = "Attach source files, Markdown docs, or images to your prompt"
    if !selectedWorkspacePath.isEmpty {
      panel.directoryURL = URL(fileURLWithPath: selectedWorkspacePath, isDirectory: true)
    }
    if panel.runModal() == .OK {
      for url in panel.urls {
        let std = url.standardizedFileURL
        guard !pendingAttachments.contains(where: { $0.url == std }) else { continue }
        pendingAttachments.append(PromptAttachment(url: std))
      }
    }
  }

  public func removeAttachment(id: String) {
    pendingAttachments.removeAll { $0.id == id }
  }

  // MARK: - Coding Plan Usage Remaining Quota

  public func refreshCodingPlanQuota(force: Bool = false) {
    if !force, let existing = quotaSnapshot, Date().timeIntervalSince(existing.fetchedAt) < 60 {
      return
    }
    guard let oauth = directProvider.oauthProvider else {
      quotaSnapshot = nil
      quotaError = "Switch to Z.AI or BigModel Coding Plan to view Usage Remaining."
      return
    }
    let manualKey = directAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
    let provider = directProvider
    isLoadingQuota = true
    quotaError = nil

    Task {
      do {
        let key: String?
        if !manualKey.isEmpty {
          key = manualKey
        } else if let loginToken = ZCodeNativeAuthStore.loadOAuthAccessToken(provider: oauth) {
          key = try await patResolver.resolvePAT(provider: oauth, loginToken: loginToken, forceRefresh: false)
        } else {
          key = ZCodeNativeAuthStore.resolveEnvAPIKey(for: provider)
        }

        guard let resolvedKey = key, !resolvedKey.isEmpty else {
          quotaSnapshot = nil
          quotaError = "Sign in to \(oauth.displayName) in Settings to load Usage Remaining."
          isLoadingQuota = false
          return
        }

        let snapshot = try await CodingPlanQuotaClient.fetchQuota(provider: oauth, apiKey: resolvedKey)
        quotaSnapshot = snapshot
        quotaError = nil
      } catch {
        quotaError = error.localizedDescription
      }
      isLoadingQuota = false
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

  public func filteredTasks(forWorkspace path: String) -> [TaskRecord] {
    let query = sidebarFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let list = tasksByWorkspace[path] ?? []
    return list.filter { task in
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
    let hiddenPaths = nativeSessionStore.loadHiddenProjectPaths()
    let nativeProjects = nativeSessionStore.loadProjects()
    var loadedProjects: [WorkspaceProject] = []
    var seenPaths = Set<String>()

    // 1. Native persisted projects take precedence (preserve custom pin state)
    for proj in nativeProjects {
      let std = URL(fileURLWithPath: proj.rootPath).standardizedFileURL.path
      guard !hiddenPaths.contains(std), FileManager.default.fileExists(atPath: std), !seenPaths.contains(std) else {
        continue
      }
      seenPaths.insert(std)
      loadedProjects.append(WorkspaceProject(id: proj.id, name: proj.name, rootPath: std, pinned: proj.pinned))
    }

    // 2. Read-only projects from ~/.zcode/v2/tasks-index.sqlite
    for proj in taskStore.loadProjects() {
      let std = URL(fileURLWithPath: proj.rootPath).standardizedFileURL.path
      guard !hiddenPaths.contains(std), FileManager.default.fileExists(atPath: std), !seenPaths.contains(std) else {
        continue
      }
      seenPaths.insert(std)
      loadedProjects.append(WorkspaceProject(id: proj.id, name: proj.name, rootPath: std, pinned: proj.pinned))
    }

    // 3. Merge recentProjects from setting.json if not already present
    for path in preferences.recentProjects {
      let std = URL(fileURLWithPath: path).standardizedFileURL.path
      guard !hiddenPaths.contains(std), FileManager.default.fileExists(atPath: std), !seenPaths.contains(std) else {
        continue
      }
      seenPaths.insert(std)
      loadedProjects.append(
        WorkspaceProject(
          id: "recent:\(std)",
          name: URL(fileURLWithPath: std).lastPathComponent,
          rootPath: std
        )
      )
    }

    if loadedProjects.isEmpty {
      let cwd = FileManager.default.currentDirectoryPath
      loadedProjects.append(
        WorkspaceProject(id: "cwd", name: URL(fileURLWithPath: cwd).lastPathComponent, rootPath: cwd)
      )
    }

    loadedProjects.sort { a, b in
      if a.pinned != b.pinned { return a.pinned }
      return false
    }
    projects = loadedProjects

    if selectedWorkspacePath.isEmpty || !FileManager.default.fileExists(atPath: selectedWorkspacePath) {
      if let last = preferences.lastActiveWorkspace, FileManager.default.fileExists(atPath: last) {
        selectedWorkspacePath = URL(fileURLWithPath: last).standardizedFileURL.path
      } else {
        selectedWorkspacePath = loadedProjects.first?.rootPath ?? FileManager.default.currentDirectoryPath
      }
    }

    expandedProjectPaths.insert(selectedWorkspacePath)
    reloadAllProjectTasks()
    selectWorkspace(selectedWorkspacePath)
    refreshBenchmark()
  }

  public func selectWorkspace(_ path: String) {
    let std = URL(fileURLWithPath: path).standardizedFileURL.path
    selectedWorkspacePath = std
    expandedProjectPaths.insert(std)
    reloadTasksForWorkspace(std)
    discoveredCLI = ZCodeCLIBridge.discoverEndpoint(workspacePath: std)
    refreshWorkspaceSnapshot()
    refreshWorkspaceFiles()
    preferences.lastActiveWorkspace = std
    persistPreferences()

    if showTerminal {
      restartTerminal()
    }
  }

  private func reloadAllProjectTasks() {
    let allNative = nativeSessionStore.loadSessions(workspacePath: nil, limit: 200)
    let allIndexed = taskStore.loadTasks(workspacePath: nil, limit: 200)
    var grouped: [String: [TaskRecord]] = [:]
    for task in allNative + allIndexed {
      let key = URL(fileURLWithPath: task.workspacePath).standardizedFileURL.path
      grouped[key, default: []].append(task)
    }
    for (key, list) in grouped {
      grouped[key] = list.sorted { a, b in
        if a.pinned != b.pinned { return a.pinned }
        return a.updatedAt > b.updatedAt
      }
    }
    tasksByWorkspace = grouped
  }

  private func reloadTasksForWorkspace(_ path: String) {
    let std = URL(fileURLWithPath: path).standardizedFileURL.path
    let nativeTasks = nativeSessionStore.loadSessions(workspacePath: std, limit: 50)
    let indexedTasks = taskStore.loadTasks(workspacePath: std, limit: 50)
    let merged = (nativeTasks + indexedTasks).sorted { a, b in
      if a.pinned != b.pinned { return a.pinned }
      return a.updatedAt > b.updatedAt
    }
    tasksByWorkspace[std] = merged
    tasks = merged
  }

  public func openWorkspacePanel() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "Open Project"
    panel.message = "Choose an existing local project folder to add to ZCode Native"
    if panel.runModal() == .OK, let url = panel.url {
      let path = url.standardizedFileURL.path
      let name = url.lastPathComponent
      try? nativeSessionStore.upsertProject(name: name, rootPath: path, pinned: false)
      if !projects.contains(where: { $0.rootPath == path }) {
        projects.insert(
          WorkspaceProject(id: "native:\(path)", name: name, rootPath: path),
          at: 0
        )
      }
      selectWorkspace(path)
    }
  }

  public func presentNewProjectSheet() {
    newProjectName = ""
    newProjectError = nil
    newProjectInitGit = true
    if !selectedWorkspacePath.isEmpty {
      newProjectParentPath = URL(fileURLWithPath: selectedWorkspacePath).deletingLastPathComponent().path
    } else {
      newProjectParentPath = FileManager.default.homeDirectoryForCurrentUser.path
    }
    showNewProjectSheet = true
  }

  public func browseNewProjectParentPanel() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "Choose Parent Folder"
    if !newProjectParentPath.isEmpty {
      panel.directoryURL = URL(fileURLWithPath: newProjectParentPath, isDirectory: true)
    }
    if panel.runModal() == .OK, let url = panel.url {
      newProjectParentPath = url.standardizedFileURL.path
    }
  }

  public func createNewProject() {
    let trimmedName = newProjectName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty else {
      newProjectError = "Enter a project folder name."
      return
    }
    guard !trimmedName.contains("/") && trimmedName != "." && trimmedName != ".." else {
      newProjectError = "Project name cannot contain '/' or relative path segments."
      return
    }
    let parent = newProjectParentPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !parent.isEmpty else {
      newProjectError = "Choose a parent folder."
      return
    }

    let projectURL = URL(fileURLWithPath: parent, isDirectory: true)
      .appendingPathComponent(trimmedName, isDirectory: true)
      .standardizedFileURL
    let fm = FileManager.default
    do {
      try fm.createDirectory(at: projectURL, withIntermediateDirectories: true)
      if newProjectInitGit && !fm.fileExists(atPath: projectURL.appendingPathComponent(".git").path) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = ["init", "-q"]
        proc.currentDirectoryURL = projectURL
        try? proc.run()
        proc.waitUntilExit()
      }
      try nativeSessionStore.upsertProject(name: trimmedName, rootPath: projectURL.path, pinned: false)
      showNewProjectSheet = false
      newProjectError = nil
      if !projects.contains(where: { $0.rootPath == projectURL.path }) {
        projects.insert(
          WorkspaceProject(id: "native:\(projectURL.path)", name: trimmedName, rootPath: projectURL.path),
          at: 0
        )
      }
      startNewTask(inWorkspace: projectURL.path)
    } catch {
      newProjectError = "Could not create project: \(error.localizedDescription)"
    }
  }

  public func startNewTask(inWorkspace path: String) {
    cancelGeneration()
    let std = URL(fileURLWithPath: path).standardizedFileURL.path
    if selectedWorkspacePath != std {
      selectWorkspace(std)
    } else {
      expandedProjectPaths.insert(std)
    }
    selectedTaskID = nil
    activeNativeSessionID = "native_\(UUID().uuidString)"
    messages = []
    contextUsage = ContextUsageState(contextWindow: DirectProviderKind.contextWindow(forModel: directModel))
    statusBanner = nil
    activeSection = .chat
  }

  public func toggleProjectExpanded(_ path: String) {
    let std = URL(fileURLWithPath: path).standardizedFileURL.path
    if expandedProjectPaths.contains(std) {
      expandedProjectPaths.remove(std)
    } else {
      expandedProjectPaths.insert(std)
      reloadTasksForWorkspace(std)
    }
  }

  public func togglePinProject(_ project: WorkspaceProject) {
    nativeSessionStore.setProjectPinned(rootPath: project.rootPath, name: project.name, pinned: !project.pinned)
    reloadFromDisk()
  }

  public func removeProjectFromSidebar(_ project: WorkspaceProject) {
    nativeSessionStore.removeProject(rootPath: project.rootPath, name: project.name)
    projects.removeAll { $0.rootPath == project.rootPath }
    expandedProjectPaths.remove(project.rootPath)
    if selectedWorkspacePath == project.rootPath, let next = projects.first {
      selectWorkspace(next.rootPath)
    }
  }

  public func revealInFinder(_ path: String) {
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
  }

  public func deleteNativeTask(_ task: TaskRecord) {
    guard task.source == .native else { return }
    nativeSessionStore.deleteSession(sessionID: task.id)
    if selectedTaskID == task.id {
      startNewConversation()
    }
    reloadTasksForWorkspace(task.workspacePath)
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
    guard (!prompt.isEmpty || !pendingAttachments.isEmpty), !isGenerating else { return }
    composerText = ""
    let effectivePrompt = prompt.isEmpty ? "Please inspect the attached file(s)." : prompt
    sendPrompt(effectivePrompt)
  }

  public func sendPrompt(_ prompt: String) {
    activeSection = .chat
    statusBanner = nil

    // Consume pending attachments (text files injected as bounded context; images sent as base64 blocks)
    let attachments = pendingAttachments
    pendingAttachments = []

    var attachedTextBlocks: [String] = []
    var attachedImages: [AttachedImagePayload] = []
    let maxTextBytes = 32_000
    let maxImageBytes = 8_000_000

    for item in attachments {
      if item.isImage {
        if let data = try? Data(contentsOf: item.url), data.count <= maxImageBytes {
          attachedImages.append(
            AttachedImagePayload(mimeType: item.mimeType, base64Data: data.base64EncodedString())
          )
        }
      } else if let text = try? String(contentsOf: item.url, encoding: .utf8) {
        let clipped: String
        if text.utf8.count > maxTextBytes {
          let prefix = String(data: Data(text.utf8.prefix(maxTextBytes)), encoding: .utf8) ?? String(text.prefix(maxTextBytes))
          clipped = prefix + "\n… (truncated to 32 KB)"
        } else {
          clipped = text
        }
        attachedTextBlocks.append("<attached_file name=\"\(item.displayName)\" path=\"\(item.url.path)\">\n\(clipped)\n</attached_file>")
      }
    }

    let displayPrompt: String
    if attachments.isEmpty {
      displayPrompt = prompt
    } else {
      let names = attachments.map { "`\($0.displayName)`" }.joined(separator: ", ")
      displayPrompt = "\(prompt)\n\n_Attached: \(names)_"
    }

    let wirePrompt = attachedTextBlocks.isEmpty
      ? prompt
      : "\(prompt)\n\n" + attachedTextBlocks.joined(separator: "\n\n")

    messages.append(ChatMessage(role: .user, text: displayPrompt))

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
    var historySnapshot = Array(messages.dropLast())
    if !attachedTextBlocks.isEmpty, let lastIdx = historySnapshot.indices.last, historySnapshot[lastIdx].role == .user {
      historySnapshot[lastIdx].text = wirePrompt
    }
    let provider = directProvider
    let endpointURL = directEndpoint
    let model = directModel
    let effort = reasoningEffort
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
              config: DirectLLMConfig(provider: provider, endpointURL: endpointURL, model: model, apiKey: apiKey, reasoningEffort: effort),
              workspace: workspace,
              snapshot: snapshot,
              history: historySnapshot,
              attachedImages: attachedImages,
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
              config: DirectLLMConfig(provider: provider, endpointURL: endpointURL, model: model, apiKey: refreshedKey, reasoningEffort: effort),
              workspace: workspace,
              snapshot: snapshot,
              history: historySnapshot,
              attachedImages: attachedImages,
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
    attachedImages: [AttachedImagePayload],
    tokenMode: TokenOptimizationMode,
    interactionMode: AgentInteractionMode
  ) async throws {
    let stream = NativeAgentEngine.runAgentLoop(
      config: config,
      workspacePath: workspace,
      workspaceSnapshot: snapshot,
      history: history,
      attachedImages: attachedImages,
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
      if directProvider.oauthProvider != nil && hasActiveCredentials {
        refreshCodingPlanQuota(force: true)
      }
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
