import AppKit
import Foundation
import Observation
import ServiceManagement
import UserNotifications
import ZCodeCore

public enum WorkspaceSection: String, CaseIterable, Identifiable, Sendable {
  case chat
  case automations
  case plugins
  case settings
  case telemetry
  case outline

  public var id: String { rawValue }

  /// Primary toolbar tabs shown in the unified window toolbar.
  public static let toolbarTabs: [WorkspaceSection] = [.chat, .telemetry, .outline]

  public var title: String {
    switch self {
    case .chat: return "Chat"
    case .automations: return "Automations"
    case .plugins: return "Plugin Marketplace"
    case .settings: return "Settings"
    case .telemetry: return "Token Telemetry"
    case .outline: return "Code Outline"
    }
  }

  public var symbolName: String {
    switch self {
    case .chat: return "bubble.left.and.text.bubble.right"
    case .automations: return "calendar.badge.clock"
    case .plugins: return "square.grid.2x2"
    case .settings: return "gearshape"
    case .telemetry: return "gauge.with.dots.needle.67percent"
    case .outline: return "list.bullet.indent"
    }
  }
}

/// Isolated composer draft state so typing never invalidates `MessageTimelineView`
/// and streaming tokens never invalidate `ComposerBarView`.
@MainActor
@Observable
public final class ComposerDraftState {
  public var text: String = ""
  public var pendingAttachments: [PromptAttachment] = []

  public init() {}

  public var hasContent: Bool {
    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingAttachments.isEmpty
  }
}

public struct StreamingToolStatus: Identifiable, Sendable, Equatable {
  public let id: String
  public let name: String

  public init(id: String, name: String) {
    self.id = id
    self.name = name
  }
}

/// Isolated active-turn streaming buffer flushed at ~30 Hz (33 ms) so `AppViewModel.messages`
/// is not mutated 100+ times/sec during SSE streaming.
@MainActor
@Observable
public final class StreamingTurnBuffer {
  public var isActive: Bool = false
  public var messageID: String = ""
  public var model: String?
  public var text: String = ""
  public var reasoning: String = ""
  public var toolCalls: [ToolCallRecord] = []
  public var segments: [AssistantTurnSegment] = []
  public var activeTools: [StreamingToolStatus] = []
  public var timestamp: Date = Date()

  public init() {}

  public func reset() {
    isActive = false
    messageID = ""
    model = nil
    text = ""
    reasoning = ""
    toolCalls = []
    segments = []
    activeTools = []
    timestamp = Date()
  }

  public func snapshot() -> StreamingTurnBuffer {
    let copy = StreamingTurnBuffer()
    copy.copy(from: self)
    return copy
  }

  public func copy(from other: StreamingTurnBuffer) {
    isActive = other.isActive
    messageID = other.messageID
    model = other.model
    text = other.text
    reasoning = other.reasoning
    toolCalls = other.toolCalls
    segments = other.segments
    activeTools = other.activeTools
    timestamp = other.timestamp
  }
}

@MainActor
@Observable
public final class AppViewModel {
  // Navigation & layout
  public var activeSection: WorkspaceSection = .chat
  public var showSidebar = true
  public var showInspector = false
  public var showTerminal = false

  public func toggleSidebar() {
    showSidebar.toggle()
  }

  public func toggleInspector() {
    setInspectorVisible(!showInspector)
  }

  public func setInspectorVisible(_ visible: Bool) {
    showInspector = visible
    defaults.set(visible, forKey: "zcode.mac.showInspector")
  }
  public var showContextPopover = false
  public var showQuotaPopover = false
  public var showModePopover = false
  public var showModelPopover = false
  public var showUserMenuPopover = false
  public var showSidebarSearch = false
  public var sidebarFilter = ""

  // In-app Settings sidebar & Appearance preferences
  public var selectedSettingsSection: AppSettingsSection = .general
  public var settingsSearchQuery = ""
  public var appTheme: AppThemePreference = .system
  public var interfaceZoom: InterfaceZoomLevel = .z100

  // Plugins, Automations, Memory, Personalization & Discovered Capabilities
  public var plugins: [NativePluginItem] = []
  public var isRefreshingMarketplace = false
  public var installingPluginIDs: Set<String> = []
  public var marketplaceStatusMessage: String?
  public var automations: [NativeAutomation] = []
  public var memories: [NativeMemoryEntry] = []
  public var personalizationText: String = ""
  public var discoveredSkills: [DiscoveredCapabilityItem] = []
  public var discoveredSubagents: [DiscoveredCapabilityItem] = []
  public var discoveredMCPServers: [DiscoveredCapabilityItem] = []
  public var gitWorktrees: [GitWorktreeInfo] = []
  public var showNewAutomationSheet = false

  // Shared ZCode preferences (~/.zcode/v2/setting.json)
  public var preferences: ZCodeAppPreferences
  public var interactionMode: AgentInteractionMode = .autonomous
  public var maxAgentSteps: AgentStepLimit = .steps64
  /// Per-session toggle: forces strictly on-device PDF/Vision OCR with zero image bytes sent to cloud.
  public var localExtractionOnly: Bool = false
  /// Prompt captured when the user tried to send while signed out, ready to auto-retry after sign-in.
  public var pendingAuthPrompt: PendingAuthPrompt?

  public struct PendingAuthPrompt: Sendable, Equatable {
    public let id: UUID
    public let prompt: String
    public let attachments: [PromptAttachment]
    public let maxTurnsOverride: Int?
    public let assistantMessageID: String

    public init(
      id: UUID = UUID(),
      prompt: String,
      attachments: [PromptAttachment],
      maxTurnsOverride: Int?,
      assistantMessageID: String
    ) {
      self.id = id
      self.prompt = prompt
      self.attachments = attachments
      self.maxTurnsOverride = maxTurnsOverride
      self.assistantMessageID = assistantMessageID
    }
  }
  private let attachmentCache = AttachmentExtractionCache()
  // Session-scoped in-flight turn state: tool-approval gates and queued prompts stay attached to
  // the task they belong to, so switching projects never hijacks a background task's continuation.
  public var sessionApprovalGates = SessionApprovalGates()
  public var sessionPromptQueues = SessionPromptQueues()
  /// Back-compat read-only alias for the active session's pending approval (sidebar/menu summaries).
  public var pendingToolApproval: ToolApprovalRequest? {
    sessionApprovalGates.request(for: activeNativeSessionID)
  }

  /// Back-compat read-only alias for the active session's queued prompts.
  public var queuedPrompts: [QueuedPrompt] {
    sessionPromptQueues.prompts(for: activeNativeSessionID)
  }

  public var turnLimitReachedTurns: Int?
  public var loopDetectedNotice: String?

  /// Set when ZCode's on-disk schema is newer than this build was verified with (`ZCodeCompatibility`).
  public var compatibilityNotice: String?
  public var compatibilityReport = ZCodeCompatibilityReport()
  public var quotaAutoResume: QuotaAutoResumeState?
  public var showTokenSaverWarning: Bool = false
  public var showSettingsTokenSaverWarning: Bool = false
  public var dontShowTokenSaverWarningAgain: Bool = false
  private var quotaAutoResumeTask: Task<Void, Never>?
  private let suppressTokenSaverWarningKey = "zcode.mac.suppressTokenSaverWarning"

  // Auto-Pilot life support (durable auto-resume queue; off by default) & Flash-first model cascade
  public var autoPilotEnabled: Bool = false
  public var resumeQueue: [ResumeQueueEntry] = []
  public var armedResumeSessionIDs: Set<String> = []
  /// On-open / needs-attention notices ("ZCode Mac wasn't running at the renewal time", circuit breaker).
  public var autoPilotNotice: String?
  public var needsAttentionNotice: String?
  /// Consecutive automatic continuations for the active task (turn limit / loop halt).
  public var autoContinueCount: Int = 0
  public var majorUpdateCadence: MajorUpdateCadence = .minutes30
  public var onBatteryPower: Bool = false
  public var modelCascade: ModelCascadeConfig = ModelCascadeConfig(isEnabled: true, chain: [])
  /// True once the user explicitly picks a model (picker or `/model`); unpinned coding-plan sessions start Flash-first.
  public var userPinnedModel: Bool = false
  @ObservationIgnored private var resumeSchedulerTask: Task<Void, Never>?
  @ObservationIgnored private var resumeFireTask: Task<Void, Never>?
  @ObservationIgnored private var streamingPowerAssertion: (any NSObjectProtocol)?
  @ObservationIgnored private var windowCloseObserverToken: NSObjectProtocol?
  @ObservationIgnored private var notificationAuthRequested = false
  @ObservationIgnored private var launchDate = Date()
  @ObservationIgnored private var cascadePolicies: [String: ModelCascadePolicy] = [:]
  @ObservationIgnored private var sessionModelOverrides: [String: String] = [:]
  @ObservationIgnored private var pendingCascadeEscalations: [String: PendingCascadeEscalation] = [:]
  @ObservationIgnored private var autoPilotContinuationSessions: Set<String> = []
  @ObservationIgnored private var autoPilotContinuationFailures: [String: Int] = [:]
  @ObservationIgnored private var autoPilotHaltStopSessions: Set<String> = []
  @ObservationIgnored private var plainLoopHalts: [String: Int] = [:]
  @ObservationIgnored private var majorUpdateLastPostAt: [String: Date] = [:]

  private struct PendingCascadeEscalation: Sendable {
    let model: String
    let autoContinue: Bool
    let reason: String
  }

  // Right-side Scratch Pad (undone prompts + dropped photos/text/PDF/Word files)
  public var scratchPadPrompts: [ScratchPadPrompt] = []
  public var scratchPadFiles: [ScratchPadFile] = []

  public struct ScratchPadPrompt: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public var text: String
    public let createdAt: Date

    public init(id: String = UUID().uuidString, text: String, createdAt: Date = Date()) {
      self.id = id
      self.text = text
      self.createdAt = createdAt
    }
  }

  public struct ScratchPadFile: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let path: String
    public let displayName: String
    public let addedAt: Date

    public var url: URL { URL(fileURLWithPath: path).standardizedFileURL }

    public init(id: String = UUID().uuidString, path: String, displayName: String, addedAt: Date = Date()) {
      self.id = id
      self.path = path
      self.displayName = displayName
      self.addedAt = addedAt
    }
  }

  public struct QuotaAutoResumeState: Codable, Sendable, Equatable {
    public let sessionID: String
    public let resetAt: Date
    public let prompt: String
    public var isArmed: Bool

    public init(
      sessionID: String,
      resetAt: Date,
      prompt: String = "Continue where you left off.",
      isArmed: Bool = false
    ) {
      self.sessionID = sessionID
      self.resetAt = resetAt
      self.prompt = prompt
      self.isArmed = isArmed
    }
  }
  public var engineMode: ExecutionEngineMode
  public var directProvider: DirectProviderKind
  public var directEndpoint: String
  public var directModel: String
  public var directAPIKey: String
  public var reasoningEffort: ReasoningEffort

  // Coding Plan Usage Remaining Quota (Z.AI / BigModel)
  public var quotaSnapshot: CodingPlanQuotaSnapshot?
  public var lastLoginProbe: LoginProbeReport?
  public var isLoadingQuota = false
  public var quotaError: String?

  // Coding Plan peak-hours state (Mon–Fri 14:00–18:00 SGT at standard rate; off-peak 50%,
  // higher concurrency). Recomputed on a 60-second tick so countdowns stay honest; the next
  // transition is the next real peak↔off-peak flip in Singapore time.
  public private(set) var peakHoursNow = PeakHoursCalculator.isPeakHour()
  public private(set) var peakHoursNextTransition: (date: Date, entersPeak: Bool)?

  // Live per-model traffic estimate fed by this app's own request outcomes (429/529/5xx and
  // time-to-first-token). Pure in-memory state: nothing is persisted or fetched. Bumped on
  // every recorded observation so SwiftUI re-renders the traffic indicators; the 60-second
  // tick prunes aged-out observations so levels decay back to calm.
  private var busyness = ModelBusynessTracker()
  public private(set) var busynessRevision = 0

  // Isolated composer draft & 30 Hz active streaming buffer (zero-lag typing during streaming)
  public let composerDraft = ComposerDraftState()
  public let streamingBuffer = StreamingTurnBuffer()
  public let voiceInput = NativeVoiceInputService()
  public let speechOutput = NativeSpeechOutputService()

  // Native OAuth & Credential Import State (Zero Node)
  public var zaiAccount: ZCodeOAuthAccount?
  public var bigmodelAccount: ZCodeOAuthAccount?
  public var activeOAuthLoginProvider: ZCodeOAuthProvider?
  public var authStatusMessage: String?
  public var authErrorMessage: String?

  // Conversation state
  public var messages: [ChatMessage] = []
  public var isGenerating = false
  public var statusBanner: String?
  public var statusBannerIsSuccess = false
  private var statusBannerTask: Task<Void, Never>?
  public var contextUsage = ContextUsageState()
  public var workspaceSnapshot: WorkspaceSnapshot?
  public var discoveredCLI: CLIBridgeEndpoint?

  // Workspaces & tasks (native sessions + RO ~/.zcode/v2/tasks-index.sqlite)
  public var projects: [WorkspaceProject] = []
  public var removedProjects: [WorkspaceProject] = []
  public var selectedWorkspacePath: String = ""
  public var tasks: [TaskRecord] = []
  public var tasksByWorkspace: [String: [TaskRecord]] = [:]
  public var expandedProjectPaths: Set<String> = []
  public var isTaskListExpanded: Bool = true
  public var isTasksSectionExpanded: Bool = true
  public var selectedTaskID: String?
  public var subagentRuns: [SubagentRunRecord] = []
  public let subagentCancellationRegistry = SubagentCancellationRegistry()
  let scrollController = ConversationScrollController()
  // Conversation Search (⌘F This Chat / ⇧⌘F All Chats)
  public var isConversationSearchOpen: Bool = false
  public var conversationSearchQuery: String = ""
  public var conversationSearchMode: ConversationSearchMode = .keyword
  public var conversationSearchScope: ConversationSearchScope = .current
  public var conversationSearchHits: [ConversationSearchHit] = []
  public var activeSearchHitIndex: Int = 0
  public var highlightedSearchMessageID: String?
  public var pendingScrollToMessageID: String?
  public var pendingScrollRestore: SavedScrollPosition?
  public var isSearchingConversations: Bool = false
  public var didFallbackToSemanticSearch: Bool = false
  private var conversationSearchTask: Task<Void, Never>?
  private var highlightClearTask: Task<Void, Never>?
  private let uiStateStore = NativeUIStateStore()
  @ObservationIgnored private var uiState = NativeUIState()
  @ObservationIgnored private var uiStateSaveTask: Task<Void, Never>?
  @ObservationIgnored private var terminateObserverToken: NSObjectProtocol?
  private var activeResumedSubagentTasks: [String: Task<Void, Never>] = [:]
  private var activeNativeSessionID: String = "native_\(UUID().uuidString)"
  /// Pinned workspace path for the active conversation so browsing/switching folders never redirects relative tool writes.
  public private(set) var activeSessionWorkspacePath: String = ""

  public var effectiveConversationWorkspacePath: String {
    activeSessionWorkspacePath.isEmpty ? selectedWorkspacePath : activeSessionWorkspacePath
  }

  // Mobile Remote Control (default: Official ZCode Cloud Relay, disabled by default)
  public var remoteControlMode: RemoteControlMode = .cloudRelay
  public var remoteControlReadOnly: Bool = true
  public var remoteControlRelayURL: String = RemoteControlDefaults.cloudRelayWebSocketURL
  public var remoteControlLocalPort: UInt16 = RemoteControlDefaults.defaultLocalPort
  public var remoteControlStatus: RemoteControlConnectionStatus = .stopped
  public var remoteControlError: String?
  public var remoteControlToken: String = ""
  public var remoteControlDeviceMid: String = ""
  public var remoteControlDeviceSid: String?
  public var remoteControlPairingURL: String = ""
  private var localLANServer: LocalLANCompanionServer?
  private var cloudRelayClient: CloudRelayWebSocketClient?

  // New Project sheet state
  public var showNewProjectSheet = false
  public var newProjectName = ""
  public var newProjectParentPath = ""
  public var newProjectInitGit = true
  public var newProjectError: String?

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

@MainActor
private final class SessionRuntime {
  let sessionID: String
  var workspacePath: String
  var model: String
  var provider: String
  var interactionMode: String
  var messages: [ChatMessage]
  var subagentRuns: [SubagentRunRecord]
  var streamingBuffer: StreamingTurnBuffer
  var isGenerating: Bool
  var statusBanner: String?
  var streamTask: Task<Void, Never>?
  var steeringInbox: SteeringInbox?
  var pendingTextDelta: String
  var pendingReasoningDelta: String
  var currentThoughtStartedAt: Date?
  var deltaFlushTask: Task<Void, Never>?
  var contextUsage: ContextUsageState
  var turnLimitReachedTurns: Int?
  var loopDetectedNotice: String?
  // NOTE: queued prompts and pending approvals are NOT copied into the runtime — they live in the
  // sessionID-keyed `sessionPromptQueues` / `sessionApprovalGates` maps, which survive detach.

  init(
    sessionID: String,
    workspacePath: String,
    model: String,
    provider: String,
    interactionMode: String,
    messages: [ChatMessage],
    subagentRuns: [SubagentRunRecord],
    streamingBuffer: StreamingTurnBuffer,
    isGenerating: Bool,
    statusBanner: String?,
    streamTask: Task<Void, Never>?,
    steeringInbox: SteeringInbox?,
    pendingTextDelta: String,
    pendingReasoningDelta: String,
    currentThoughtStartedAt: Date?,
    deltaFlushTask: Task<Void, Never>?,
    contextUsage: ContextUsageState,
    turnLimitReachedTurns: Int?,
    loopDetectedNotice: String?
  ) {
    self.sessionID = sessionID
    self.workspacePath = workspacePath
    self.model = model
    self.provider = provider
    self.interactionMode = interactionMode
    self.messages = messages
    self.subagentRuns = subagentRuns
    self.streamingBuffer = streamingBuffer
    self.isGenerating = isGenerating
    self.statusBanner = statusBanner
    self.streamTask = streamTask
    self.steeringInbox = steeringInbox
    self.pendingTextDelta = pendingTextDelta
    self.pendingReasoningDelta = pendingReasoningDelta
    self.currentThoughtStartedAt = currentThoughtStartedAt
    self.deltaFlushTask = deltaFlushTask
    self.contextUsage = contextUsage
    self.turnLimitReachedTurns = turnLimitReachedTurns
    self.loopDetectedNotice = loopDetectedNotice
  }
}

  // Stores & async streaming tasks
  private let settingsStore = ZCodeSettingsStore()
  private let taskStore = ZCodeTaskIndexStore()
  private let nativeSessionStore = NativeSessionStore()
  private let capabilitiesStore = NativeCapabilitiesStore()
  private let patResolver = CodingPlanPATResolver()
  private var activeStreamTask: Task<Void, Never>?
  private var activeOAuthTask: Task<Void, Never>?
  private var activeSteeringInbox: SteeringInbox?
  private var automationSchedulerTask: Task<Void, Never>?
  /// Sessions currently running in the background (excluding or including the active visible session).
  public private(set) var runningSessionIDs: Set<String> = []
  @ObservationIgnored private var sessionRuntimes: [String: SessionRuntime] = [:]

  // 30 Hz (~33 ms) streaming delta coalescing buffers (not @Observable — zero SwiftUI work per token)
  @ObservationIgnored private var pendingTextDelta = ""
  @ObservationIgnored private var pendingReasoningDelta = ""
  @ObservationIgnored private var currentThoughtStartedAt: Date?
  @ObservationIgnored private var deltaFlushTask: Task<Void, Never>?
  @ObservationIgnored private var sessionApprovalContinuations: [String: CheckedContinuation<ToolApprovalDecision, Never>] = [:]
  @ObservationIgnored private var isHoveringQuotaButton = false
  @ObservationIgnored private var isHoveringQuotaPopover = false
  @ObservationIgnored private var isQuotaPopoverPinned = false
  @ObservationIgnored private var quotaHoverTask: Task<Void, Never>?
  @ObservationIgnored private var quotaPollTask: Task<Void, Never>?
  @ObservationIgnored private var quotaDelayedRefreshTask: Task<Void, Never>?
  @ObservationIgnored private var peakHoursTickTask: Task<Void, Never>?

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
    // Auto-Pilot life support (off by default) & Flash-first model cascade preferences
    self.autoPilotEnabled = defaults.bool(forKey: "zcode.mac.autopilot.enabled")
    if let savedCascade = defaults.data(forKey: "zcode.mac.modelCascade"),
      let decoded = try? JSONDecoder().decode(ModelCascadeConfig.self, from: savedCascade)
    {
      self.modelCascade = decoded
    } else {
      self.modelCascade = ModelCascadeConfig(
        isEnabled: true,
        chain: ModelCascadeConfig.defaultChain(for: savedProvider)
      )
    }
    if let savedCadence = defaults.object(forKey: "zcode.mac.majorUpdateCadence") as? Int,
      let cadence = MajorUpdateCadence(rawValue: savedCadence)
    {
      self.majorUpdateCadence = cadence
    } else {
      self.majorUpdateCadence = .minutes30
    }
    // A previously saved non-default model counts as an explicit user pin (preserved);
    // the provider default stays unpinned so Flash-first applies to new coding-plan tasks.
    if defaults.object(forKey: "zcode.mac.userPinnedModel") != nil {
      self.userPinnedModel = defaults.bool(forKey: "zcode.mac.userPinnedModel")
    } else {
      self.userPinnedModel = (initialModel != savedProvider.defaultModel)
    }
    self.interactionMode = defaults.string(forKey: "zcode.mac.interactionMode")
      .flatMap(AgentInteractionMode.fromStoredRawValue) ?? .autonomous
    if defaults.object(forKey: "zcode.mac.maxAgentSteps") != nil,
      let savedLimit = AgentStepLimit(rawValue: defaults.integer(forKey: "zcode.mac.maxAgentSteps"))
    {
      self.maxAgentSteps = savedLimit
    } else {
      self.maxAgentSteps = .steps64
    }
    self.appTheme = defaults.string(forKey: "zcode.mac.appTheme")
      .flatMap(AppThemePreference.init(rawValue:)) ?? .system
    if defaults.object(forKey: "zcode.mac.interfaceZoom") != nil,
      let savedZoom = InterfaceZoomLevel(rawValue: defaults.integer(forKey: "zcode.mac.interfaceZoom"))
    {
      self.interfaceZoom = savedZoom
    } else {
      self.interfaceZoom = .z100
    }

    if defaults.object(forKey: "zcode.mac.taskListExpanded") != nil {
      self.isTaskListExpanded = defaults.bool(forKey: "zcode.mac.taskListExpanded")
    } else {
      self.isTaskListExpanded = true
    }

    if defaults.object(forKey: "zcode.mac.tasksSectionExpanded") != nil {
      self.isTasksSectionExpanded = defaults.bool(forKey: "zcode.mac.tasksSectionExpanded")
    } else {
      self.isTasksSectionExpanded = true
    }

    loadScratchPad()
    if let savedVisible = defaults.object(forKey: "zcode.mac.showInspector") as? Bool {
      self.showInspector = savedVisible || hasScratchPadContent
    } else {
      self.showInspector = hasScratchPadContent
    }

    self.zaiAccount = ZCodeNativeAuthStore.loadOAuthAccount(provider: .zai)
    self.bigmodelAccount = ZCodeNativeAuthStore.loadOAuthAccount(provider: .bigmodel)
    self.contextUsage.contextWindow = DirectProviderKind.contextWindow(forModel: initialModel)

    // Load Remote Control preferences (default: Official ZCode Cloud Relay, read-only, stopped until user starts)
    self.remoteControlMode = defaults.string(forKey: "zcode.mac.remoteControlMode")
      .flatMap(RemoteControlMode.init(rawValue:)) ?? .cloudRelay
    if defaults.object(forKey: "zcode.mac.remoteControlReadOnly") != nil {
      self.remoteControlReadOnly = defaults.bool(forKey: "zcode.mac.remoteControlReadOnly")
    } else {
      self.remoteControlReadOnly = true
    }
    self.remoteControlRelayURL = defaults.string(forKey: "zcode.mac.remoteControlRelayURL")
      ?? RemoteControlDefaults.cloudRelayWebSocketURL
    let savedPort = defaults.integer(forKey: "zcode.mac.remoteControlLocalPort")
    self.remoteControlLocalPort = (savedPort > 1024 && savedPort < 65536)
      ? UInt16(savedPort)
      : RemoteControlDefaults.defaultLocalPort
    if let existingMid = defaults.string(forKey: "zcode.mac.remoteControlDeviceMid"),
      !existingMid.isEmpty
    {
      self.remoteControlDeviceMid = existingMid
    } else {
      let generatedMid = "mac_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(24))"
      self.remoteControlDeviceMid = generatedMid
      defaults.set(generatedMid, forKey: "zcode.mac.remoteControlDeviceMid")
    }
    self.remoteControlDeviceSid = defaults.string(forKey: "zcode.mac.remoteControlDeviceSid")
    if let existingToken = KeychainSecretStore.load(account: RemoteControlDefaults.vaultTokenAccount),
      !existingToken.isEmpty
    {
      self.remoteControlToken = existingToken
    } else {
      let generated = RemoteControlToken.generateHexToken()
      self.remoteControlToken = generated
      _ = KeychainSecretStore.save(secret: generated, account: RemoteControlDefaults.vaultTokenAccount)
    }
    refreshRemoteControlPairingURL()

    nativeSessionStore.reconcileStaleRunningSubagents()
    self.uiState = uiStateStore.load()
    reloadFromDisk()
    restoreLastSessionFromUIState()
    reloadCapabilities()
    refreshMarketplaceOnline(silent: true)
    startAutomationScheduler()
    if savedProvider.oauthProvider != nil && hasActiveCredentials {
      refreshCodingPlanQuota(force: false)
    }
    prewarmRuntimeConnection()

    // Peak-hours indicator: 60-second wall-clock tick (no network, no persistence).
    startPeakHoursTick()

    // Auto-Pilot life support: durable resume queue reconciliation + 60-second tick.
    reconcileResumeQueueAtLaunch()
    startResumeQueueScheduler()

    terminateObserverToken = NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        // Deny any parked tool-approval gates (active + background sessions) so their
        // continuations never leak across teardown.
        self?.denyAllToolApprovals(reason: "App quitting")
        self?.enqueueInterruptedResumesOnTerminate()
        self?.flushUIStateOnTerminate()
      }
    }
    windowCloseObserverToken = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        self?.updateMenuBarActivationPolicy()
      }
    }
  }

  public var savedWindowFrame: SavedWindowFrame? {
    uiState.windowFrame
  }

  public func saveWindowFrame(_ frame: SavedWindowFrame, immediate: Bool = false) {
    uiState.windowFrame = frame
    if immediate {
      uiStateSaveTask?.cancel()
      uiStateSaveTask = nil
      uiStateStore.save(uiState)
    } else {
      scheduleUIStateSave()
    }
  }

  public func scheduleScrollPositionSave() {
    guard !messages.isEmpty, pendingScrollRestore == nil else { return }
    let taskKey = selectedTaskID ?? activeNativeSessionID
    let fraction = Double(scrollController.model.scrollFraction)
    let anchor = scrollController.hitTestEntryID(atNormalizedY: CGFloat(fraction)) ?? messages.last?.id ?? ""
    guard !anchor.isEmpty else { return }
    uiState.scrollPositions[taskKey] = SavedScrollPosition(
      anchorMessageID: anchor,
      scrollFraction: fraction
    )
    scheduleUIStateSave()
  }

  private func scheduleUIStateSave() {
    uiStateSaveTask?.cancel()
    uiStateSaveTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(350))
      guard !Task.isCancelled, let self else { return }
      self.uiStateStore.save(self.uiState)
    }
  }

  private func flushUIStateOnTerminate() {
    uiStateSaveTask?.cancel()
    uiStateSaveTask = nil
    if !messages.isEmpty {
      let taskKey = selectedTaskID ?? activeNativeSessionID
      let fraction = Double(scrollController.model.scrollFraction)
      let anchor = scrollController.hitTestEntryID(atNormalizedY: CGFloat(fraction)) ?? messages.last?.id ?? ""
      if !anchor.isEmpty {
        uiState.scrollPositions[taskKey] = SavedScrollPosition(
          anchorMessageID: anchor,
          scrollFraction: fraction
        )
      }
    }
    if let mainWindow = NSApplication.shared.mainWindow ?? NSApplication.shared.windows.first(where: { $0.isVisible }) {
      let f = mainWindow.frame
      uiState.windowFrame = SavedWindowFrame(x: f.origin.x, y: f.origin.y, width: f.size.width, height: f.size.height)
    }
    uiStateStore.save(uiState)
  }

  private func persistDepartingScrollPosition() {
    guard !messages.isEmpty else { return }
    let taskKey = selectedTaskID ?? activeNativeSessionID
    let fraction = Double(scrollController.model.scrollFraction)
    let anchor = scrollController.hitTestEntryID(atNormalizedY: CGFloat(fraction)) ?? messages.last?.id ?? ""
    guard !anchor.isEmpty else { return }
    uiState.scrollPositions[taskKey] = SavedScrollPosition(
      anchorMessageID: anchor,
      scrollFraction: fraction
    )
  }

  private func restoreLastSessionFromUIState() {
    guard let lastTaskID = uiState.lastTaskID, !lastTaskID.isEmpty else { return }

    let fromCurrent = tasks.first(where: { $0.id == lastTaskID })
    let fromWorkspaces = tasksByWorkspace.values
      .first(where: { list in list.contains(where: { $0.id == lastTaskID }) })?
      .first(where: { $0.id == lastTaskID })
    let fromNativeSessions = nativeSessionStore
      .loadSessions(workspacePath: nil, limit: 100)
      .first(where: { $0.id == lastTaskID })

    let targetTask: TaskRecord? = fromCurrent ?? fromWorkspaces ?? fromNativeSessions ?? {
      guard let source = uiState.lastTaskSource,
            let workspace = uiState.lastWorkspacePath,
            !workspace.isEmpty else {
        return nil
      }
      return TaskRecord(
        id: lastTaskID,
        workspacePath: workspace,
        title: "Restored Session",
        status: "idle",
        mode: interactionMode.rawValue,
        model: directModel,
        provider: directProvider.rawValue,
        pinned: false,
        archived: false,
        updatedAt: Date(),
        source: source
      )
    }()

    guard let targetTask else { return }
    selectTask(targetTask)
  }

  // MARK: - User Account, Appearance, In-App Settings, Plugins, Automations & Memory

  public var activeUserDisplayName: String {
    if let acct = zaiAccount ?? bigmodelAccount {
      return acct.displayLabel
    }
    return NSFullUserName().isEmpty ? "Sign In…" : NSFullUserName()
  }

  public var activeUserInitial: String {
    let name = activeUserDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
    return String((name.first ?? "Z")).uppercased()
  }

  public var activeUserID: String? {
    (zaiAccount ?? bigmodelAccount)?.userID
  }

  public var activePlanBadge: String? {
    quotaSnapshot?.planLevel?.capitalized
  }

  public func openInAppSettings(_ section: AppSettingsSection = .general) {
    selectedSettingsSection = section
    activeSection = .settings
    showUserMenuPopover = false
    refreshDiscoveredCapabilities()
  }

  public func returnToWorkspace() {
    activeSection = .chat
  }

  public func setAppTheme(_ theme: AppThemePreference) {
    appTheme = theme
    defaults.set(theme.rawValue, forKey: "zcode.mac.appTheme")
  }

  public func setInterfaceZoom(_ zoom: InterfaceZoomLevel) {
    interfaceZoom = zoom
    defaults.set(zoom.rawValue, forKey: "zcode.mac.interfaceZoom")
  }

  public func increaseInterfaceZoom() {
    let all = InterfaceZoomLevel.allCases
    guard let idx = all.firstIndex(of: interfaceZoom), idx + 1 < all.count else { return }
    setInterfaceZoom(all[idx + 1])
  }

  public func decreaseInterfaceZoom() {
    let all = InterfaceZoomLevel.allCases
    guard let idx = all.firstIndex(of: interfaceZoom), idx > 0 else { return }
    setInterfaceZoom(all[idx - 1])
  }

  public func resetInterfaceZoom() {
    setInterfaceZoom(.z100)
  }

  /// Creates a new native session branched from `messages[0...targetIndex]`, leaving the original
  /// session (and any read-only CLI database) completely untouched.
  public func forkConversation(throughMessageID messageID: String) {
    guard !messages.isEmpty else { return }
    let cutoffIndex = messages.firstIndex(where: { $0.id == messageID }) ?? (messages.count - 1)
    let sliced = Array(messages.prefix(cutoffIndex + 1)).map { msg in
      ChatMessage(
        role: msg.role,
        text: msg.text,
        reasoning: msg.reasoning,
        model: msg.model,
        toolCalls: msg.toolCalls,
        segments: msg.segments,
        durationMs: msg.durationMs,
        wasInterrupted: msg.wasInterrupted,
        timestamp: msg.timestamp,
        isStreaming: false,
        compactedPlaceholder: msg.compactedPlaceholder
      )
    }

    let baseTitle = sliced.first(where: { $0.role == .user })?
      .text
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .prefix(56) ?? "Session"
    let forkTitle = "\(baseTitle.isEmpty ? "Session" : String(baseTitle)) (fork)"
    let newID = "native_\(UUID().uuidString)"
    let workspace = selectedWorkspacePath.isEmpty
      ? ZCodeStoragePaths.defaultWorkspaceURL.standardizedFileURL.path
      : selectedWorkspacePath

    try? nativeSessionStore.saveSession(
      id: newID,
      workspacePath: workspace,
      title: forkTitle,
      mode: interactionMode.rawValue,
      model: directModel,
      provider: directProvider.rawValue,
      messages: sliced
    )

    cancelGeneration()
    activeNativeSessionID = newID
    selectedTaskID = newID
    subagentRuns = []
    messages = sliced
    activeSection = .chat
    expandedProjectPaths.insert(workspace)
    scrollController.resetAndSeed(messages: sliced, isStreamingActive: false, streamingTextLength: 0)
    reloadFromDisk()
    reloadTasksForWorkspace(workspace)
    showTransientBanner("Forked conversation into a new session.")
  }

  public func openConversationSearch(scope: ConversationSearchScope = .current) {
    activeSection = .chat
    conversationSearchScope = scope
    isConversationSearchOpen = true
    if !conversationSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      scheduleConversationSearch()
    }
  }

  public func closeConversationSearch() {
    conversationSearchTask?.cancel()
    conversationSearchTask = nil
    isConversationSearchOpen = false
    isSearchingConversations = false
    didFallbackToSemanticSearch = false
    highlightedSearchMessageID = nil
  }

  public func highlightTerms(for messageID: String) -> [String] {
    guard isConversationSearchOpen else { return [] }
    if let hit = conversationSearchHits.first(where: { $0.messageID == messageID }) {
      if !hit.matchedTerms.isEmpty {
        return hit.matchedTerms
      }
    }
    guard highlightedSearchMessageID == messageID else { return [] }
    let trimmed = conversationSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? [] : [trimmed]
  }

  public func scheduleConversationSearch() {
    conversationSearchTask?.cancel()
    let query = conversationSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else {
      conversationSearchHits = []
      activeSearchHitIndex = 0
      isSearchingConversations = false
      didFallbackToSemanticSearch = false
      highlightedSearchMessageID = nil
      return
    }

    let mode = conversationSearchMode
    let scope = conversationSearchScope
    let currentMessages = messages
    let currentSessionID = activeNativeSessionID
    let currentTitle = tasks.first(where: { $0.id == selectedTaskID })?.title ?? "Current Chat"
    let currentWorkspace = effectiveConversationWorkspacePath
    let nativeStoreRef = nativeSessionStore
    let taskStoreRef = taskStore

    isSearchingConversations = true
    conversationSearchTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(140))
      guard !Task.isCancelled else { return }

      let outcome: ConversationSearchOutcome = await Task.detached(priority: .userInitiated) {
        switch scope {
        case .current:
          return ConversationSearchEngine.searchInMessagesWithFallback(
            currentMessages,
            sessionID: currentSessionID,
            sessionTitle: currentTitle,
            workspacePath: currentWorkspace,
            source: .native,
            query: query,
            mode: mode,
            limit: 60
          )
        case .all:
          return ConversationSearchEngine.searchAllSessionsWithFallback(
            nativeStore: nativeStoreRef,
            taskStore: taskStoreRef,
            activeSessionID: currentSessionID,
            activeSessionTitle: currentTitle,
            activeWorkspacePath: currentWorkspace,
            activeMessages: currentMessages,
            query: query,
            mode: mode,
            limit: 60
          )
        }
      }.value

      guard !Task.isCancelled else { return }
      await MainActor.run {
        guard let self else { return }
        self.conversationSearchHits = outcome.hits
        self.didFallbackToSemanticSearch = outcome.usedSemanticFallback
        self.activeSearchHitIndex = 0
        self.isSearchingConversations = false
        if let first = outcome.hits.first {
          if scope == .current {
            self.jumpToSearchHit(first)
          }
        } else {
          self.highlightedSearchMessageID = nil
        }
      }
    }
  }

  public func stepSearchHit(delta: Int) {
    guard !conversationSearchHits.isEmpty else { return }
    let count = conversationSearchHits.count
    activeSearchHitIndex = (activeSearchHitIndex + delta + count) % count
    jumpToSearchHit(conversationSearchHits[activeSearchHitIndex])
  }

  public func jumpToSearchHit(_ hit: ConversationSearchHit) {
    if let idx = conversationSearchHits.firstIndex(of: hit) {
      activeSearchHitIndex = idx
    }
    activeSection = .chat

    if hit.sessionID != activeNativeSessionID && hit.sessionID != selectedTaskID {
      let fromCurrent = tasks.first(where: { $0.id == hit.sessionID })
      let fromWorkspaces = tasksByWorkspace.values.first(where: { list in
        list.contains(where: { $0.id == hit.sessionID })
      })?.first(where: { $0.id == hit.sessionID })
      let matchedTask = fromCurrent ?? fromWorkspaces ?? TaskRecord(
        id: hit.sessionID,
        workspacePath: hit.workspacePath,
        title: hit.sessionTitle,
        status: "idle",
        mode: interactionMode.rawValue,
        model: directModel,
        provider: directProvider.rawValue,
        pinned: false,
        archived: false,
        updatedAt: hit.timestamp,
        source: hit.source
      )
      selectTask(matchedTask)
    }

    pendingScrollToMessageID = hit.messageID
    highlightedSearchMessageID = hit.messageID
    highlightClearTask?.cancel()
    highlightClearTask = nil
  }

  public func showTransientBanner(_ text: String, isSuccess: Bool = true, durationSeconds: Double = 2.5) {
    statusBannerTask?.cancel()
    statusBannerIsSuccess = isSuccess
    statusBanner = text
    statusBannerTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(durationSeconds))
      guard let self, !Task.isCancelled else { return }
      if self.statusBanner == text {
        self.statusBanner = nil
        self.statusBannerIsSuccess = false
      }
    }
  }

  public func copyActiveUserID() {
    guard let id = activeUserID, !id.isEmpty else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(id, forType: .string)
  }

  public func disconnectActiveAccount() {
    showUserMenuPopover = false
    if zaiAccount != nil { signOutOAuth(provider: .zai) }
    if bigmodelAccount != nil { signOutOAuth(provider: .bigmodel) }
  }

  public func reloadCapabilities() {
    plugins = capabilitiesStore.loadPlugins()
    automations = capabilitiesStore.loadAutomations()
    memories = capabilitiesStore.loadMemories()
    personalizationText = capabilitiesStore.loadPersonalization()
    refreshDiscoveredCapabilities()
  }

  public func refreshDiscoveredCapabilities() {
    let workspace = selectedWorkspacePath
    Task.detached(priority: .utility) {
      let skills = NativeCapabilitiesStore.discoverSkills(workspacePath: workspace)
      let subagents = NativeCapabilitiesStore.discoverSubagents()
      let mcps = NativeCapabilitiesStore.discoverMCPServers()
      let worktrees = NativeCapabilitiesStore.listGitWorktrees(workspacePath: workspace)
      await MainActor.run {
        self.discoveredSkills = skills
        self.discoveredSubagents = subagents
        self.discoveredMCPServers = mcps
        self.gitWorktrees = worktrees
      }
    }
  }

  public func refreshMarketplaceOnline(silent: Bool = false) {
    guard !isRefreshingMarketplace else { return }
    isRefreshingMarketplace = true
    if !silent {
      marketplaceStatusMessage = "Syncing official & community plugin catalogs…"
    }
    let store = capabilitiesStore
    Task.detached(priority: .utility) {
      let count = await store.refreshMarketplacesOnline()
      let updated = store.loadPlugins()
      await MainActor.run {
        self.plugins = updated
        self.isRefreshingMarketplace = false
        if !silent {
          self.marketplaceStatusMessage = "Synced \(count) plugins from Official & Community catalogs."
        }
      }
    }
  }

  public func installAndEnablePlugin(id: String) {
    guard let plugin = plugins.first(where: { $0.id == id }), !installingPluginIDs.contains(id) else { return }
    installingPluginIDs.insert(id)
    marketplaceStatusMessage = "Installing \(plugin.name)…"
    let store = capabilitiesStore
    Task.detached(priority: .userInitiated) {
      do {
        _ = try await store.installPlugin(plugin)
        let refreshed = store.loadPlugins()
        await MainActor.run {
          self.plugins = refreshed
          self.installingPluginIDs.remove(id)
          self.marketplaceStatusMessage = "Installed & enabled \(plugin.name)."
          self.refreshDiscoveredCapabilities()
        }
      } catch {
        await MainActor.run {
          self.installingPluginIDs.remove(id)
          self.marketplaceStatusMessage = "Install failed for \(plugin.name): \(error.localizedDescription)"
        }
      }
    }
  }

  public func togglePlugin(id: String) {
    guard let idx = plugins.firstIndex(where: { $0.id == id }) else { return }
    let plugin = plugins[idx]
    let next = !plugin.isEnabled
    if next && !plugin.isInstalled && plugin.downloadURL != nil {
      installAndEnablePlugin(id: id)
      return
    }
    plugins[idx].isEnabled = next
    try? capabilitiesStore.setPluginEnabled(id: id, enabled: next)
  }

  public func openPluginQuickTask(id: String) {
    guard let plugin = plugins.first(where: { $0.id == id }) else { return }
    if !plugin.isInstalled && plugin.downloadURL != nil {
      installAndEnablePlugin(id: id)
    } else if !plugin.isEnabled {
      togglePlugin(id: id)
    }
    startNewConversation()
    composerDraft.text = plugin.tryPrompt
  }

  public func importLocalPluginPanel() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "Import Plugin Folder"
    if panel.runModal() == .OK, let url = panel.url {
      _ = try? capabilitiesStore.importLocalPlugin(from: url)
      plugins = capabilitiesStore.loadPlugins()
      refreshDiscoveredCapabilities()
    }
  }

  public func createAutomation(
    name: String,
    workspacePath: String,
    prompt: String,
    schedule: AutomationSchedule
  ) {
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty, !trimmedPrompt.isEmpty else { return }
    let item = NativeAutomation(
      name: trimmedName,
      workspacePath: workspacePath.isEmpty ? selectedWorkspacePath : workspacePath,
      prompt: trimmedPrompt,
      schedule: schedule,
      isEnabled: true
    )
    try? capabilitiesStore.upsertAutomation(item)
    automations = capabilitiesStore.loadAutomations()
  }

  public func toggleAutomation(id: String) {
    guard let idx = automations.firstIndex(where: { $0.id == id }) else { return }
    automations[idx].isEnabled.toggle()
    try? capabilitiesStore.upsertAutomation(automations[idx])
  }

  public func deleteAutomation(id: String) {
    try? capabilitiesStore.deleteAutomation(id: id)
    automations.removeAll { $0.id == id }
  }

  public func runAutomationNow(id: String) {
    guard let idx = automations.firstIndex(where: { $0.id == id }) else { return }
    var item = automations[idx]
    item.lastRunAt = Date()
    item.lastRunStatus = "Running"
    automations[idx] = item
    try? capabilitiesStore.upsertAutomation(item)

    if !item.workspacePath.isEmpty && FileManager.default.fileExists(atPath: item.workspacePath) {
      startNewTask(inWorkspace: item.workspacePath)
    } else {
      startNewConversation()
    }
    sendPrompt(item.prompt)
  }

  private func startAutomationScheduler() {
    automationSchedulerTask?.cancel()
    automationSchedulerTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 60_000_000_000)
        guard !Task.isCancelled, let self, !self.isGenerating else { continue }
        let now = Date()
        for item in self.automations where item.isEnabled {
          guard let interval = item.schedule.intervalSeconds else { continue }
          let last = item.lastRunAt ?? item.createdAt
          if now.timeIntervalSince(last) >= interval {
            self.runAutomationNow(id: item.id)
            break
          }
        }
      }
    }
  }

  public func savePersonalization(_ text: String) {
    personalizationText = text
    try? capabilitiesStore.savePersonalization(text)
  }

  public func addMemory(title: String, content: String, scope: String = "global") {
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let c = content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty, !c.isEmpty else { return }
    let entry = NativeMemoryEntry(title: t, content: c, scope: scope)
    try? capabilitiesStore.upsertMemory(entry)
    memories = capabilitiesStore.loadMemories()
  }

  public func deleteMemory(id: String) {
    try? capabilitiesStore.deleteMemory(id: id)
    memories.removeAll { $0.id == id }
  }

  /// Silently warms DNS + TLS + HTTP/2 connection pool and caches the OAuth Coding Plan PAT
  /// so the first prompt hits a warm socket with minimal TTFT.
  public func prewarmRuntimeConnection() {
    let endpoint = directEndpoint
    let provider = directProvider
    let resolver = patResolver
    let manualKey = directAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
    let oauthProvider = provider.oauthProvider
    let loginToken = oauthProvider.flatMap { ZCodeNativeAuthStore.loadOAuthAccessToken(provider: $0) }

    Task.detached(priority: .utility) {
      async let tlsWarm: Void = DirectLLMClient.prewarmConnection(endpointURL: endpoint)
      if manualKey.isEmpty, let oauthProvider, let loginToken {
        _ = try? await resolver.resolvePAT(provider: oauthProvider, loginToken: loginToken, forceRefresh: false)
      }
      _ = await tlsWarm
    }
  }

  public var hasSharedZCodeCredentialsFile: Bool {
    FileManager.default.fileExists(atPath: ZCodeStoragePaths.credentialsURL.path)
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
  /// An explicit pick pins the model: it is remembered as a user choice and takes precedence over the
  /// Flash-first cascade default for the rest of this session and for new sessions.
  public func selectSessionModel(_ model: String, provider: DirectProviderKind? = nil) {
    let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !isGenerating else { return }

    if let provider, provider != directProvider {
      switchDirectProvider(provider)
    }
    directModel = trimmed
    userPinnedModel = true
    defaults.set(true, forKey: "zcode.mac.userPinnedModel")
    sessionModelOverrides[activeNativeSessionID] = trimmed
    if let tier = effectiveCascadeChain.firstIndex(of: trimmed) {
      cascadePolicies[activeNativeSessionID] = ModelCascadePolicy(startTier: tier)
    } else {
      cascadePolicies[activeNativeSessionID] = nil
    }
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

  public func cycleReasoningEffort() {
    let all = ReasoningEffort.allCases
    guard let idx = all.firstIndex(of: reasoningEffort) else {
      setReasoningEffort(.medium)
      return
    }
    let next = all[(idx + 1) % all.count]
    setReasoningEffort(next)
  }

  // MARK: - Composer File & Image Attachments

  public func attachFilesPanel() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = true
    panel.prompt = "Attach"
    panel.message = "Attach source files, Markdown docs, PDFs, or images to your prompt"
    if !selectedWorkspacePath.isEmpty {
      panel.directoryURL = URL(fileURLWithPath: selectedWorkspacePath, isDirectory: true)
    }
    if panel.runModal() == .OK {
      var newlyAdded: [PromptAttachment] = []
      for url in panel.urls {
        let std = url.standardizedFileURL
        guard !composerDraft.pendingAttachments.contains(where: { $0.url == std }) else { continue }
        let attachment = PromptAttachment(url: std)
        composerDraft.pendingAttachments.append(attachment)
        newlyAdded.append(attachment)
      }
      if !newlyAdded.isEmpty {
        let localOnly = localExtractionOnly
        let cache = attachmentCache
        Task.detached(priority: .utility) {
          _ = await NativeAttachmentProcessor.process(
            attachments: newlyAdded,
            localExtractionOnly: localOnly,
            cache: cache,
            maxConcurrency: 2
          )
        }
      }
    }
  }

  public func removeAttachment(id: String) {
    composerDraft.pendingAttachments.removeAll { $0.id == id }
  }

  // MARK: - Coding Plan Usage Remaining Quota & Read-Only Login Probe

  public func refreshCodingPlanQuota(force: Bool = false) {
    if isLoadingQuota && !force {
      return
    }
    if !force, let existing = quotaSnapshot, existing.hasAnyBucket, Date().timeIntervalSince(existing.fetchedAt) < 10 {
      return
    }
    guard directProvider.oauthProvider != nil else {
      quotaSnapshot = nil
      quotaError = CodingPlanQuotaError.unsupportedProvider.localizedDescription
      return
    }
    let manualKey = directAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
    let provider = directProvider
    isLoadingQuota = true
    quotaError = nil

    Task {
      let report = await ZCodeLoginProber.runReadOnlyProbe(
        provider: provider,
        manualAPIKey: manualKey,
        patResolver: patResolver
      )
      lastLoginProbe = report
      // Preserve the last valid snapshot on transient network/API errors instead of wiping it.
      if let newQuota = report.quota, newQuota.hasAnyBucket {
        quotaSnapshot = newQuota
      } else if quotaSnapshot == nil {
        quotaSnapshot = report.quota
      }
      if let err = report.errorSummary {
        quotaError = err
      } else if let snap = report.quota, !snap.hasAnyBucket {
        quotaError = "No recognized quota buckets returned (\(snap.diagnosticSummary ?? "empty limits"))."
      } else {
        quotaError = nil
      }
      isLoadingQuota = false
    }
  }

  private func scheduleDelayedQuotaRefresh(delaySeconds: UInt64 = 3) {
    quotaDelayedRefreshTask?.cancel()
    quotaDelayedRefreshTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
      guard !Task.isCancelled, let self else { return }
      if self.directProvider.oauthProvider != nil && self.hasActiveCredentials {
        self.refreshCodingPlanQuota(force: true)
      }
    }
  }

  private func startQuotaPollingIfNeeded() {
    guard quotaPollTask == nil else { return }
    quotaPollTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 15_000_000_000)
        guard !Task.isCancelled, let self, self.showQuotaPopover else { break }
        self.refreshCodingPlanQuota(force: false)
      }
      if let self {
        self.quotaPollTask = nil
      }
    }
  }

  private func stopQuotaPolling() {
    quotaPollTask?.cancel()
    quotaPollTask = nil
  }

  // MARK: - Coding Plan Peak Hours (Mon–Fri 14:00–18:00 SGT)

  /// 60-second tick: keeps `peakHoursNow` and the next-transition countdown honest without
  /// any network traffic (pure wall-clock computation against the SGT billing window).
  private func startPeakHoursTick() {
    guard peakHoursTickTask == nil else { return }
    peakHoursTickTask = Task { [weak self] in
      while !Task.isCancelled {
        self?.refreshPeakHoursState()
        try? await Task.sleep(nanoseconds: 60_000_000_000)
      }
    }
    refreshPeakHoursState()
  }

  private func refreshPeakHoursState() {
    let now = Date()
    peakHoursNow = PeakHoursCalculator.isPeakHour(for: now)
    peakHoursNextTransition = PeakHoursCalculator.nextTransition(after: now)
    // Same tick: let aged-out traffic observations stop influencing the live level.
    busyness.prune(now: now)
    busynessRevision &+= 1
  }

  // MARK: - Live Model Traffic (busyness)

  /// Stable tracker key for a model, scoped by provider so the same name on two providers
  /// never shares a traffic estimate.
  public static func busynessKey(provider: String, model: String) -> String {
    "\(provider):\(model)"
  }

  /// Records one request outcome for the active model. Called from the turn pipeline for
  /// 429/529/5xx failures and for the first token of a successful stream.
  public func recordBusyness(_ signal: ModelBusynessTracker.Signal, provider: String? = nil, model: String? = nil) {
    let key = Self.busynessKey(provider: provider ?? directProvider.rawValue, model: model ?? directModel)
    busyness.record(signal, for: key)
    busynessRevision &+= 1
  }

  /// Current traffic reading for a model, or `nil` when the key is unknown.
  public func busynessReading(provider: String, model: String) -> ModelBusynessTracker.Reading {
    busyness.reading(for: Self.busynessKey(provider: provider, model: model))
  }

  /// Traffic reading for the active model. Touches `busynessRevision` so `@Observable` bodies that
  /// read this re-evaluate whenever a signal is recorded or the window is pruned.
  public var currentModelBusyness: ModelBusynessTracker.Reading {
    busynessRevision
    return busynessReading(provider: directProvider.rawValue, model: directModel)
  }

  /// Drops every traffic observation (credential/provider change).
  public func resetBusyness() {
    busyness.reset()
    busynessRevision &+= 1
  }

  /// Observer handed to the agent loop. It fires on the loop's background task, so it hops
  /// to the main actor before touching observable state. Weak capture: a torn-down view model
  /// simply stops recording.
  func makeTrafficObserver() -> LLMTrafficObserver {
    { [weak self] provider, model, signal in
      Task { @MainActor [weak self] in
        self?.recordBusyness(signal, provider: provider, model: model)
      }
    }
  }

  /// Actionable follow-up appended to the 429 error bubble. Merges three signals into one
  /// sentence: the server's own `Retry-After`, this app's live traffic reading for the model,
  /// and the next off-peak transition (lighter traffic, 50% credits) from the peak calculator.
  func rateLimitGuidance(retryAfter: TimeInterval?) -> String {
    var advice: [String] = []

    if let wait = retryAfter, wait > 0, wait <= ModelBusynessTracker.maxActionableRetryAfter {
      advice.append("The server asked to wait about \(ModelBusynessTracker.secondsText(wait)).")
    }

    let reading = currentModelBusyness
    switch reading.level {
    case .throttled:
      if let until = reading.throttledUntil {
        advice.append("\(directModel) looks throttled until \(PeakHoursCalculator.singaporeTimeString(for: until)) SGT (\(PeakHoursCalculator.countdownText(from: Date(), to: until)) from now).")
      }
    case .congested:
      advice.append("\(directModel) looks congested right now (\(reading.detail)).")
    case .busy:
      advice.append("\(directModel) looks busy right now (\(reading.detail)).")
    case .calm:
      break
    }

    // Only meaningful for GLM models on the Coding Plan, which is exactly where the quota
    // multiplier (and therefore the peak window) applies. The hint is only useful while we
    // are *in* peak: it tells the user when lighter traffic arrives.
    let isGLMModel = PeakHoursCalculator.quotaMultiplier(forModel: directModel) != nil
    if isGLMModel, peakHoursNow, let next = peakHoursNextTransition, next.entersPeak == false {
      advice.append("Off-peak (lighter traffic, 50% credits) starts \(PeakHoursCalculator.singaporeTimeString(for: next.date)) SGT, in \(PeakHoursCalculator.countdownText(from: Date(), to: next.date)).")
    }

    if advice.isEmpty {
      return "Quota resets are shown on the usage ring; retry once traffic eases."
    }
    return advice.joined(separator: " ")
  }

  /// One-line quota-button tooltip prefix, e.g. `Off-peak until Fri 18:00 SGT (in 3h 12m) · …`
  public var peakHoursTooltipSummary: String {
    let state = peakHoursNow ? "Peak" : "Off-peak"
    if let next = peakHoursNextTransition {
      let countdown = PeakHoursCalculator.countdownText(from: Date(), to: next.date)
      let verb = next.entersPeak ? "peak starts" : "off-peak starts"
      return "\(state) · \(verb) \(PeakHoursCalculator.singaporeTimeString(for: next.date)) (in \(countdown))"
    }
    return state
  }

  /// Multiplier currently billed for the active model at this instant, e.g. `2× quota now`.
  public var currentModelQuotaMultiplierDisplay: String? {
    guard let current = PeakHoursCalculator.quotaMultiplier(forModel: directModel) else { return nil }
    return PeakHoursCalculator.multiplierDisplay(current: current)
  }

  /// Peak vs off-peak multiplier pair for the active model, or nil for non-GLM models.
  public var currentModelPeakMultipliers: (peak: Double, offPeak: Double)? {
    PeakHoursCalculator.multipliers(forModel: directModel)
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
    let std = URL(fileURLWithPath: selectedWorkspacePath).standardizedFileURL.path
    let defaultStd = ZCodeStoragePaths.defaultWorkspaceURL.standardizedFileURL.path
    let isRegisteredProject = projects.contains { $0.rootPath == std }
    if std == defaultStd && !isRegisteredProject {
      return "Tasks"
    }
    return URL(fileURLWithPath: selectedWorkspacePath).lastPathComponent
  }

  /// Tasks whose `workspacePath` is not associated with any registered project (matching upstream 4.2.0 `projectId: null`).
  public var unassignedTasks: [TaskRecord] {
    ZCodeTaskGrouping.unassignedTasks(
      from: tasksByWorkspace,
      registeredProjectPaths: Set(projects.map(\.rootPath)),
      filter: sidebarFilter
    )
  }

  public func toggleTaskListExpanded() {
    isTaskListExpanded.toggle()
    defaults.set(isTaskListExpanded, forKey: "zcode.mac.taskListExpanded")
  }

  public func toggleTasksSectionExpanded() {
    isTasksSectionExpanded.toggle()
    defaults.set(isTasksSectionExpanded, forKey: "zcode.mac.tasksSectionExpanded")
  }

  /// Starts a fresh task under the unassigned **Tasks** category (`~/.zcode/workspace/default`)
  /// without registering that folder as a project.
  public func startNewUnassignedTask() {
    let defaultURL = ZCodeStoragePaths.defaultWorkspaceURL.standardizedFileURL
    try? FileManager.default.createDirectory(at: defaultURL, withIntermediateDirectories: true)
    let std = defaultURL.path
    selectedWorkspacePath = std
    isTasksSectionExpanded = true
    defaults.set(true, forKey: "zcode.mac.tasksSectionExpanded")
    refreshWorkspaceSnapshot()
    refreshWorkspaceFiles()
    startNewConversation()
    if showTerminal {
      restartTerminal()
    }
  }

  /// Copies the plain-text compatibility report (versions + migration ids, never credentials) for bug reports.
  public func copyCompatibilityReport() {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(compatibilityReport.plainText, forType: .string)
  }

  public func reloadFromDisk() {
    let report = ZCodeCompatibility.check()
    compatibilityReport = report
    compatibilityNotice = report.notice
    preferences = settingsStore.load()
    let hiddenPaths = nativeSessionStore.loadHiddenProjectPaths()
    removedProjects = nativeSessionStore.loadRemovedProjects()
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

    if selectedWorkspacePath.isEmpty || !Self.directoryExists(at: selectedWorkspacePath) {
      if let last = preferences.lastActiveWorkspace, Self.directoryExists(at: last) {
        selectedWorkspacePath = URL(fileURLWithPath: last).standardizedFileURL.path
      } else if let existingProject = loadedProjects.first(where: { Self.directoryExists(at: $0.rootPath) }) {
        selectedWorkspacePath = existingProject.rootPath
      } else {
        let fallbackURL = ZCodeStoragePaths.defaultWorkspaceURL.standardizedFileURL
        try? FileManager.default.createDirectory(at: fallbackURL, withIntermediateDirectories: true)
        selectedWorkspacePath = fallbackURL.path
      }
    }

    expandedProjectPaths.insert(selectedWorkspacePath)
    reloadAllProjectTasks()
    selectWorkspace(selectedWorkspacePath)
    refreshBenchmark()
  }

  private static func directoryExists(at path: String) -> Bool {
    guard !path.isEmpty else { return false }
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
  }

  public func selectWorkspace(_ path: String) {
    let std = URL(fileURLWithPath: path).standardizedFileURL.path
    selectedWorkspacePath = std
    if selectedTaskID == nil && messages.isEmpty {
      activeSessionWorkspacePath = std
    }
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
    panel.message = "Choose an existing local project folder to add to ZCode Mac"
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
    let std = URL(fileURLWithPath: path).standardizedFileURL.path
    if selectedWorkspacePath != std {
      selectWorkspace(std)
    } else {
      expandedProjectPaths.insert(std)
    }
    startNewConversation()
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
    nativeSessionStore.reconcileStaleRunningSubagents()
    reloadFromDisk()
  }

  public func removeProjectFromSidebar(_ project: WorkspaceProject) {
    if selectedWorkspacePath == project.rootPath {
      ptySession.stop()
    }
    nativeSessionStore.removeProject(rootPath: project.rootPath, name: project.name)
    projects.removeAll { $0.rootPath == project.rootPath }
    expandedProjectPaths.remove(project.rootPath)
    removedProjects = nativeSessionStore.loadRemovedProjects()
    if selectedWorkspacePath == project.rootPath, let next = projects.first {
      selectWorkspace(next.rootPath)
    }
  }

  public func restoreProject(_ project: WorkspaceProject) {
    nativeSessionStore.restoreProject(rootPath: project.rootPath, name: project.name)
    nativeSessionStore.reconcileStaleRunningSubagents()
    reloadFromDisk()
  }

  public func permanentlyDeleteProject(_ project: WorkspaceProject) {
    if selectedWorkspacePath == project.rootPath {
      ptySession.stop()
    }
    nativeSessionStore.permanentlyDeleteProject(rootPath: project.rootPath)
    removedProjects = nativeSessionStore.loadRemovedProjects()
    reloadTasksForWorkspace(project.rootPath)
  }

  public func revealInFinder(_ path: String) {
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
  }

  public func deleteNativeTask(_ task: TaskRecord) {
    guard task.source == .native else { return }
    nativeSessionStore.deleteSession(sessionID: task.id)
    // Dropping a task ends its in-flight turn: cancel a background runtime, deny its parked
    // approval gate, and drop its queued prompts so nothing keeps running for a deleted task.
    if let runtime = sessionRuntimes.removeValue(forKey: task.id) {
      runtime.streamTask?.cancel()
      runtime.deltaFlushTask?.cancel()
    }
    resolveToolApproval(.deny(reason: "Task deleted"), for: task.id)
    sessionPromptQueues.removeAll(for: task.id)
    if selectedTaskID == task.id {
      startNewConversation()
    }
    reloadTasksForWorkspace(task.workspacePath)
    syncRunningSessionIDs()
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
        _ = ZCodeNativeAuthStore.saveOAuthSession(
          account: completion.account,
          accessToken: completion.accessToken,
          jwtToken: completion.jwtToken
        )

        switch provider {
        case .zai:
          zaiAccount = completion.account
        case .bigmodel:
          bigmodelAccount = completion.account
        }

        // Automatically activate the signed-in Coding Plan provider in Pure Swift mode and probe login/quota.
        engineMode = .nativeSwiftDirect
        switchDirectProvider(provider.correspondingProvider)
        authStatusMessage = "Signed in to \(provider.displayName) as \(completion.account.displayLabel). Probing Coding Plan quota…"
        authErrorMessage = nil
        refreshCodingPlanQuota(force: true)
        activeOAuthLoginProvider = nil
        activeOAuthTask = nil
        retryPendingAuthPromptIfNeeded()
        return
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
          if imported.hasAnyCredential || imported.zcodeJwtToken != nil {
            _ = ZCodeNativeAuthStore.saveImportedCredentials(imported)
          }
          if imported.zcodeJwtToken != nil {
            notes.append("ZCode JWT")
          }
          if let acct = imported.zaiAccount, imported.zaiAccessToken != nil {
            self.zaiAccount = acct
            notes.append("Z.AI OAuth (\(acct.displayLabel))")
          }
          if let acct = imported.bigmodelAccount, imported.bigmodelAccessToken != nil {
            self.bigmodelAccount = acct
            notes.append("BigModel OAuth (\(acct.displayLabel))")
          }
          for provider in imported.apiKeysByProvider.keys {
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
            self.authStatusMessage = "Imported into encrypted local vault (~/.zcode/native/vault.enc): " + notes.joined(separator: ", ") + "."
            self.refreshCodingPlanQuota(force: true)
            self.retryPendingAuthPromptIfNeeded()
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

  public var isTokenSaverWarningSuppressed: Bool {
    defaults.bool(forKey: suppressTokenSaverWarningKey)
  }

  /// UI entry point for changing Token Optimization Mode.
  /// Switching to `.standard` applies immediately; switching from `.standard` to `.saver`
  /// shows a confirmation sheet disclosing truncation/summarization trade-offs unless suppressed.
  public func requestTokenOptimizationMode(_ mode: TokenOptimizationMode, fromSettingsWindow: Bool = false) {
    switch mode {
    case .standard:
      showTokenSaverWarning = false
      showSettingsTokenSaverWarning = false
      setTokenOptimizationMode(.standard)
    case .saver:
      guard preferences.tokenOptimizationMode != .saver else { return }
      if isTokenSaverWarningSuppressed {
        setTokenOptimizationMode(.saver)
      } else {
        dontShowTokenSaverWarningAgain = false
        if fromSettingsWindow {
          showSettingsTokenSaverWarning = true
        } else {
          showTokenSaverWarning = true
        }
      }
    }
  }

  public func confirmEnableTokenSaver() {
    if dontShowTokenSaverWarningAgain {
      defaults.set(true, forKey: suppressTokenSaverWarningKey)
    }
    showTokenSaverWarning = false
    showSettingsTokenSaverWarning = false
    setTokenOptimizationMode(.saver)
  }

  public func cancelEnableTokenSaver() {
    showTokenSaverWarning = false
    showSettingsTokenSaverWarning = false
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
    prewarmRuntimeConnection()
  }

  public func persistPreferences() {
    settingsStore.save(preferences)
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
    persistDepartingScrollPosition()
    detachActiveSessionIfRunning()
    selectedTaskID = nil
    pendingScrollRestore = nil
    subagentRuns = []
    activeNativeSessionID = "native_\(UUID().uuidString)"
    // Flash-first cascade: new tasks start on the cheapest tier unless the user pinned a model.
    applyCascadeForSession(sessionID: activeNativeSessionID, persistedModel: nil, isNewSession: true)
    activeSessionWorkspacePath = selectedWorkspacePath
    messages = []
    contextUsage = ContextUsageState(contextWindow: DirectProviderKind.contextWindow(forModel: directModel))
    statusBanner = nil
    turnLimitReachedTurns = nil
    loopDetectedNotice = nil
    activeSection = .chat
    scrollController.resetAndSeed(messages: [], isStreamingActive: false, streamingTextLength: 0)
    uiState.lastTaskID = nil
    uiState.lastTaskSource = nil
    uiState.lastWorkspacePath = selectedWorkspacePath
    scheduleUIStateSave()
    syncRunningSessionIDs()
  }

  public func selectTask(_ task: TaskRecord) {
    if task.id == activeNativeSessionID && selectedTaskID == task.id {
      activeSection = .chat
      return
    }
    persistDepartingScrollPosition()
    detachActiveSessionIfRunning()
    selectedTaskID = task.id
    pendingScrollRestore = uiState.scrollPositions[task.id]
    let taskWorkspaceMissing = !Self.directoryExists(at: task.workspacePath)
    if taskWorkspaceMissing {
      let fallback = Self.directoryExists(at: selectedWorkspacePath)
        ? selectedWorkspacePath
        : ZCodeStoragePaths.defaultWorkspaceURL.standardizedFileURL.path
      try? FileManager.default.createDirectory(atPath: fallback, withIntermediateDirectories: true)
      activeSessionWorkspacePath = fallback
      statusBanner = "Original workspace missing (\(task.workspacePath)); using \(URL(fileURLWithPath: fallback).lastPathComponent)."
      statusBannerIsSuccess = false
    } else {
      activeSessionWorkspacePath = task.workspacePath
      if task.workspacePath != selectedWorkspacePath {
        selectedWorkspacePath = task.workspacePath
        refreshWorkspaceSnapshot()
        refreshWorkspaceFiles()
      }
    }
    activeSection = .chat

    if task.source == .native {
      activeNativeSessionID = task.id
      // Sticky cascade tiers: a restored task keeps the model tier persisted in its session row.
      applyCascadeForSession(sessionID: task.id, persistedModel: task.model, isNewSession: false)
      if !attachSessionRuntimeIfPresent(for: task.id) {
        let restored = nativeSessionStore.loadMessages(sessionID: task.id)
        messages = restored.isEmpty
          ? [ChatMessage(role: .system, text: "Loaded native session **\(task.title)**.")]
          : restored
        subagentRuns = nativeSessionStore.loadSubagents(parentSessionID: task.id)
        contextUsage = ContextUsageState()
        contextUsage.contextWindow = DirectProviderKind.contextWindow(forModel: directModel)
        turnLimitReachedTurns = nil
        loopDetectedNotice = nil
      }
    } else {
      // Fork into a fresh native session ID if the user sends follow-ups, keeping CLI DB read-only.
      activeNativeSessionID = "native_\(UUID().uuidString)"
      applyCascadeForSession(sessionID: activeNativeSessionID, persistedModel: task.model, isNewSession: true)
      subagentRuns = []
      let historical = taskStore.loadCLISessionMessages(sessionID: task.id)
      if historical.isEmpty {
        messages = [
          ChatMessage(
            role: .system,
            text: "Loaded ZCode task **\(task.title)** (`\(AgentInteractionMode.displayLabel(forTaskMode: task.mode, source: task.source))` · `\(task.model ?? "default")`). Send a follow-up message or run `/outline`, `/snapshot`, `/compact`, `/benchmark`, or `!<shell cmd>`."
          ),
        ]
      } else {
        messages = historical
        // ZCode 4.2.x sessions routinely run far past the retained window; say so instead of looking truncated.
        let storedCount = taskStore.cliSessionMessageCount(sessionID: task.id)
        if storedCount > ZCodeTaskIndexStore.cliHistoryMessageLimit {
          messages.insert(
            ChatMessage(
              role: .system,
              text: "Showing the most recent \(historical.count) of \(storedCount) messages in **\(task.title)** — earlier turns remain in ZCode."
            ),
            at: 0
          )
        }
      }
      contextUsage = ContextUsageState()
      contextUsage.contextWindow = DirectProviderKind.contextWindow(forModel: directModel)
      turnLimitReachedTurns = nil
      loopDetectedNotice = nil
    }
    scrollController.resetAndSeed(
      messages: messages,
      isStreamingActive: streamingBuffer.isActive,
      streamingTextLength: streamingBuffer.text.count
    )
    uiState.lastTaskID = task.id
    uiState.lastTaskSource = task.source
    uiState.lastWorkspacePath = task.workspacePath
    scheduleUIStateSave()
    syncRunningSessionIDs()
  }

  private func syncRunningSessionIDs() {
    var running = Set(sessionRuntimes.values.filter(\.isGenerating).map(\.sessionID))
    if isGenerating {
      running.insert(activeNativeSessionID)
    }
    runningSessionIDs = running
  }

  private func detachActiveSessionIfRunning() {
    guard isGenerating else {
      activeStreamTask = nil
      activeSteeringInbox = nil
      streamingBuffer.reset()
      pendingTextDelta = ""
      pendingReasoningDelta = ""
      currentThoughtStartedAt = nil
      deltaFlushTask?.cancel()
      deltaFlushTask = nil
      return
    }
    // Keep the active turn running in the background inside `sessionRuntimes` instead of cancelling it.
    flushStreamingDeltasNow()
    let runtime = SessionRuntime(
      sessionID: activeNativeSessionID,
      workspacePath: effectiveConversationWorkspacePath,
      model: directModel,
      provider: directProvider.rawValue,
      interactionMode: interactionMode.rawValue,
      messages: messages,
      subagentRuns: subagentRuns,
      streamingBuffer: streamingBuffer.snapshot(),
      isGenerating: isGenerating,
      statusBanner: statusBanner,
      streamTask: activeStreamTask,
      steeringInbox: activeSteeringInbox,
      pendingTextDelta: pendingTextDelta,
      pendingReasoningDelta: pendingReasoningDelta,
      currentThoughtStartedAt: currentThoughtStartedAt,
      deltaFlushTask: nil,
      contextUsage: contextUsage,
      turnLimitReachedTurns: turnLimitReachedTurns,
      loopDetectedNotice: loopDetectedNotice
    )
    sessionRuntimes[activeNativeSessionID] = runtime
    // The session-scoped approval gate and prompt queue (`sessionApprovalGates` /
    // `sessionPromptQueues`, keyed by sessionID) deliberately stay registered, so a background
    // approval request still waits on its own continuation and queued sends keep their owner.
    // Clear visible active slots without cancelling `runtime.streamTask`.
    activeStreamTask = nil
    activeSteeringInbox = nil
    isGenerating = false
    statusBanner = nil
    streamingBuffer.reset()
    pendingTextDelta = ""
    pendingReasoningDelta = ""
    currentThoughtStartedAt = nil
    deltaFlushTask?.cancel()
    deltaFlushTask = nil
    syncRunningSessionIDs()
  }

  private func attachSessionRuntimeIfPresent(for sessionID: String) -> Bool {
    guard let runtime = sessionRuntimes.removeValue(forKey: sessionID) else { return false }
    runtime.deltaFlushTask?.cancel()
    runtime.deltaFlushTask = nil
    activeSessionWorkspacePath = runtime.workspacePath
    messages = runtime.messages
    subagentRuns = runtime.subagentRuns
    streamingBuffer.copy(from: runtime.streamingBuffer)
    isGenerating = runtime.isGenerating
    statusBanner = runtime.statusBanner
    activeStreamTask = runtime.streamTask
    activeSteeringInbox = runtime.steeringInbox
    pendingTextDelta = runtime.pendingTextDelta
    pendingReasoningDelta = runtime.pendingReasoningDelta
    currentThoughtStartedAt = runtime.currentThoughtStartedAt
    contextUsage = runtime.contextUsage
    turnLimitReachedTurns = runtime.turnLimitReachedTurns
    loopDetectedNotice = runtime.loopDetectedNotice
    if !pendingTextDelta.isEmpty || !pendingReasoningDelta.isEmpty {
      flushStreamingDeltasNow()
    }
    syncRunningSessionIDs()
    return true
  }

  public func runMicrocompactNow() {
    let result = Microcompactor.compact(
      messages: messages,
      mode: preferences.tokenOptimizationMode,
      now: Date().addingTimeInterval(3600),
      keepRecentMessages: 2
    )
    messages = result.messages
    contextUsage.microcompactedBytesSaved += result.reclaimedBytes
    let note = result.trimmedToolCallCount > 0
      ? "Compacted \(result.trimmedToolCallCount) older tool outputs, reclaiming \(ByteFormatter.format(result.reclaimedBytes))."
      : "Context is already compact — no stale tool outputs to trim."
    messages.append(ChatMessage(role: .system, text: note))
  }

  public func selectInteractionMode(_ mode: AgentInteractionMode) {
    interactionMode = mode
    defaults.set(mode.rawValue, forKey: "zcode.mac.interactionMode")
    showModePopover = false
  }

  public func setMaxAgentSteps(_ limit: AgentStepLimit) {
    maxAgentSteps = limit
    defaults.set(limit.rawValue, forKey: "zcode.mac.maxAgentSteps")
  }

  public func toggleLocalExtractionOnly() {
    localExtractionOnly.toggle()
  }

  /// One-click resume when a turn reaches its configured step limit.
  public func continueAfterTurnLimit(extraSteps: Int = 32) {
    turnLimitReachedTurns = nil
    loopDetectedNotice = nil
    if voiceInput.isRecording {
      voiceInput.stop()
    }
    sendPrompt(
      "Continue from where you left off and finish the task.",
      maxTurnsOverride: max(extraSteps, maxAgentSteps.maxTurnsValue ?? extraSteps)
    )
  }

  public func armQuotaAutoResume() {
    guard var state = quotaAutoResume else { return }
    state.isArmed = true
    quotaAutoResume = state
    if let encoded = try? JSONEncoder().encode(state) {
      defaults.set(encoded, forKey: "zcode.mac.quotaAutoResume")
    }
    scheduleQuotaAutoResume(state)
  }

  public func dismissQuotaAutoResume() {
    quotaAutoResumeTask?.cancel()
    quotaAutoResumeTask = nil
    quotaAutoResume = nil
    defaults.removeObject(forKey: "zcode.mac.quotaAutoResume")
  }

  private func scheduleQuotaAutoResume(_ state: QuotaAutoResumeState) {
    quotaAutoResumeTask?.cancel()
    quotaAutoResumeTask = Task { [weak self] in
      let delay = max(5.0, state.resetAt.timeIntervalSinceNow + 30.0)
      do {
        try await Task.sleep(for: .seconds(delay))
      } catch {
        return
      }
      guard let self, !Task.isCancelled else { return }
      guard let current = self.quotaAutoResume, current.isArmed, current.sessionID == state.sessionID else {
        return
      }
      self.refreshCodingPlanQuota(force: true)
      try? await Task.sleep(for: .seconds(2))
      guard !Task.isCancelled else { return }
      let remaining = self.quotaSnapshot?.fiveHours?.remainingPercentage ?? 100
      if remaining > 0 {
        let prompt = current.prompt
        self.dismissQuotaAutoResume()
        if self.activeNativeSessionID == state.sessionID && !self.isGenerating {
          self.sendPrompt(prompt)
        }
      } else if let nextReset = self.quotaSnapshot?.fiveHours?.nextResetTime, nextReset > Date() {
        var rescheduled = current
        rescheduled.isArmed = true
        self.quotaAutoResume = QuotaAutoResumeState(
          sessionID: current.sessionID,
          resetAt: nextReset,
          prompt: current.prompt,
          isArmed: true
        )
        if let updated = self.quotaAutoResume {
          self.scheduleQuotaAutoResume(updated)
        }
      } else {
        self.dismissQuotaAutoResume()
      }
    }
  }

  // MARK: - Auto-Pilot Life Support, Durable Resume Queue & Model Cascade

  private static let relativeFormatter: RelativeDateTimeFormatter = {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .full
    return formatter
  }()

  public func setAutoPilotEnabled(_ enabled: Bool) {
    autoPilotEnabled = enabled
    defaults.set(enabled, forKey: "zcode.mac.autopilot.enabled")
    if enabled {
      requestNotificationAuthorizationIfNeeded()
      reloadResumeQueue()
      syncArmedResumeSessionIDs()
    } else {
      resumeFireTask?.cancel()
      resumeFireTask = nil
      autoContinueCount = 0
      autoPilotNotice = nil
    }
    updatePowerAssertion()
    updateMenuBarActivationPolicy()
  }

  public func setMajorUpdateCadence(_ cadence: MajorUpdateCadence) {
    majorUpdateCadence = cadence
    defaults.set(cadence.rawValue, forKey: "zcode.mac.majorUpdateCadence")
  }

  public func setModelCascadeConfig(_ config: ModelCascadeConfig) {
    modelCascade = config
    if let encoded = try? JSONEncoder().encode(config) {
      defaults.set(encoded, forKey: "zcode.mac.modelCascade")
    }
    // Re-seed the active session policy from the new chain.
    let model = sessionModelOverrides[activeNativeSessionID] ?? directModel
    if let tier = effectiveCascadeChain.firstIndex(of: model) {
      cascadePolicies[activeNativeSessionID] = ModelCascadePolicy(startTier: tier)
    } else {
      cascadePolicies[activeNativeSessionID] = nil
    }
  }

  /// The cheapest → strongest ladder active for the current provider (empty when the cascade is off).
  public var effectiveCascadeChain: [String] {
    guard modelCascade.isEnabled else { return [] }
    return modelCascade.chain.isEmpty
      ? ModelCascadeConfig.defaultChain(for: directProvider)
      : modelCascade.chain
  }

  /// Seeds per-task cascade state: new sessions start Flash-first unless the user pinned an
  /// explicit model; restored sessions keep the tier persisted in their session row.
  private func applyCascadeForSession(sessionID: String, persistedModel: String?, isNewSession: Bool) {
    autoContinueCount = 0
    majorUpdateLastPostAt[sessionID] = Date()
    let chain = effectiveCascadeChain
    guard !chain.isEmpty else {
      cascadePolicies[sessionID] = nil
      return
    }
    var startModel: String?
    if let persisted = persistedModel, chain.contains(persisted) {
      startModel = persisted
    } else if isNewSession {
      startModel = userPinnedModel ? (chain.contains(directModel) ? directModel : nil) : chain.first
    }
    guard let start = startModel, let tier = chain.firstIndex(of: start) else {
      cascadePolicies[sessionID] = nil
      return
    }
    sessionModelOverrides[sessionID] = chain[tier]
    cascadePolicies[sessionID] = ModelCascadePolicy(startTier: tier)
  }

  /// Old sessions (created before the cascade, or with a custom model) get a policy lazily
  /// on their next turn, seeded from the model that turn will use.
  private func ensureCascadePolicy(sessionID: String, model: String) {
    let chain = effectiveCascadeChain
    guard !chain.isEmpty, cascadePolicies[sessionID] == nil else { return }
    guard let tier = chain.firstIndex(of: model) else { return }
    sessionModelOverrides[sessionID] = chain[tier]
    cascadePolicies[sessionID] = ModelCascadePolicy(startTier: tier)
  }

  private func modelCascadeEnabledForSession(_ sessionID: String) -> Bool {
    cascadePolicies[sessionID] != nil && !effectiveCascadeChain.isEmpty
  }

  /// Balanced trigger: two consecutive loop nudges escalate at the *next* turn boundary
  /// (the in-flight turn keeps its model; a clean finish applies the switch without forcing a continue).
  private func recordCascadeNudge(sessionID: String, toolName: String, repeats: Int) {
    guard var policy = cascadePolicies[sessionID] else { return }
    let chain = effectiveCascadeChain
    switch policy.recordNudge(chain: chain) {
    case .escalate(let toModel):
      cascadePolicies[sessionID] = policy
      pendingCascadeEscalations[sessionID] = PendingCascadeEscalation(
        model: toModel,
        autoContinue: false,
        reason: "repeated identical `\(toolName)` calls (\(repeats)×)"
      )
    case .stay, .stopTask:
      cascadePolicies[sessionID] = policy
    }
  }

  /// Balanced trigger: a tool-loop halt escalates immediately (and auto-continues at the turn
  /// boundary); at the top tier the policy counts halts and stops the task after three.
  private func handleCascadeHalt(sessionID: String) {
    guard var policy = cascadePolicies[sessionID] else { return }
    let chain = effectiveCascadeChain
    switch policy.recordHalt(chain: chain) {
    case .escalate(let toModel):
      cascadePolicies[sessionID] = policy
      pendingCascadeEscalations[sessionID] = PendingCascadeEscalation(
        model: toModel,
        autoContinue: true,
        reason: "tool-loop halt"
      )
    case .stopTask:
      cascadePolicies[sessionID] = policy
      autoPilotHaltStopSessions.insert(sessionID)
    case .stay:
      cascadePolicies[sessionID] = policy
    }
  }

  /// Balanced trigger: two consecutive turns dying on provider/HTTP errors on the same model escalate.
  private func recordTurnFailureOutcome(sessionID: String) {
    guard var policy = cascadePolicies[sessionID] else { return }
    let chain = effectiveCascadeChain
    switch policy.recordTurnFailure(chain: chain) {
    case .escalate(let toModel):
      cascadePolicies[sessionID] = policy
      pendingCascadeEscalations[sessionID] = PendingCascadeEscalation(
        model: toModel,
        autoContinue: true,
        reason: "repeated provider/HTTP errors"
      )
    case .stay, .stopTask:
      cascadePolicies[sessionID] = policy
    }
  }

  private func recordCascadeTurnSuccess(sessionID: String) {
    cascadePolicies[sessionID]?.recordTurnSuccess()
    autoPilotContinuationFailures[sessionID] = 0
  }

  /// Applies a decided escalation: switches the session-scoped model, stamps live runtimes so the
  /// persisted session row keeps the tier, and leaves a short transcript note explaining why.
  private func applyModelEscalation(sessionID: String, to model: String, reason: String) {
    sessionModelOverrides[sessionID] = model
    if let rt = sessionRuntimes[sessionID] {
      rt.model = model
    }
    if sessionID == activeNativeSessionID {
      contextUsage.contextWindow = DirectProviderKind.contextWindow(forModel: model)
      messages.append(
        ChatMessage(
          role: .system,
          text: "Auto-Pilot escalated the model to **`\(model)`** after \(reason) — the next turn continues on it."
        )
      )
    } else if let rt = sessionRuntimes[sessionID] {
      rt.messages.append(
        ChatMessage(role: .system, text: "Auto-Pilot escalated the model to **`\(model)`** after \(reason).")
      )
    }
  }

  /// Circuit breaker: three consecutive failed Auto-Pilot continuations disarm the session.
  private func countAutoPilotContinuationFailure(sessionID: String) {
    guard autoPilotEnabled else { return }
    let count = (autoPilotContinuationFailures[sessionID] ?? 0) + 1
    autoPilotContinuationFailures[sessionID] = count
    guard count >= 3 else { return }
    autoPilotContinuationFailures[sessionID] = 0
    autoContinueCount = 0
    try? nativeSessionStore.cancelResumeQueueEntries(sessionID: sessionID)
    reloadResumeQueue()
    syncArmedResumeSessionIDs()
    needsAttentionNotice = "Auto-Pilot stopped continuing this task after \(count) failed attempts — it needs your attention."
    postAutoPilotNotification(title: "Auto-Pilot needs attention", body: "A task stopped after repeated failed continuations.")
  }

  /// Turn-boundary decision point for the active session: escalate + continue automatically after a
  /// loop halt (cascade on) or a turn limit (Auto-Pilot on), or just apply a pending switch quietly.
  private func handleAutomaticTurnEnd(sessionID: String) {
    guard sessionID == activeNativeSessionID, !isGenerating else { return }
    let wasAutoContinuation = autoPilotContinuationSessions.remove(sessionID) != nil
    let turnLimitHit = turnLimitReachedTurns != nil
    let loopHaltHit = loopDetectedNotice != nil

    if autoPilotHaltStopSessions.remove(sessionID) != nil {
      needsAttentionNotice = "Auto-Pilot stopped this task after repeated tool loops at the strongest model — it needs your attention."
      postAutoPilotNotification(title: "Auto-Pilot needs attention", body: "A task kept looping at the strongest model.")
      autoContinueCount = 0
      return
    }

    // Clean finish: reset streaks; apply (but do not force) a nudge-decided escalation.
    if !turnLimitHit && !loopHaltHit {
      recordCascadeTurnSuccess(sessionID: sessionID)
      autoContinueCount = 0
      if let pending = pendingCascadeEscalations.removeValue(forKey: sessionID), !pending.autoContinue {
        applyModelEscalation(sessionID: sessionID, to: pending.model, reason: pending.reason)
      }
      return
    }

    // The turn ended at a boundary. Apply any escalation decided mid-turn first.
    if let pending = pendingCascadeEscalations.removeValue(forKey: sessionID) {
      applyModelEscalation(sessionID: sessionID, to: pending.model, reason: pending.reason)
    }

    let cascadeActive = modelCascadeEnabledForSession(sessionID)
    let shouldContinue: Bool
    if loopHaltHit {
      // A loop halt means the model is struggling: the cascade continues (escalated, or top-tier retry).
      shouldContinue = cascadeActive || autoPilotEnabled
    } else {
      // Turn-limit exhaustion alone never escalates — only Auto-Pilot continues long jobs.
      shouldContinue = autoPilotEnabled
    }

    if loopHaltHit && !cascadeActive && shouldContinue {
      // No cascade for this session: plain Auto-Pilot continuation bounded by three consecutive halts.
      let halts = (plainLoopHalts[sessionID] ?? 0) + 1
      plainLoopHalts[sessionID] = halts
      if halts >= 3 {
        plainLoopHalts[sessionID] = 0
        needsAttentionNotice = "Auto-Pilot stopped this task after \(halts) consecutive tool loops — it needs your attention."
        postAutoPilotNotification(title: "Auto-Pilot needs attention", body: "A task kept repeating the same tool calls.")
        autoContinueCount = 0
        return
      }
    }

    guard shouldContinue else {
      autoContinueCount = 0
      recordCascadeTurnSuccess(sessionID: sessionID)
      return
    }

    autoContinueCount += 1
    turnLimitReachedTurns = nil
    loopDetectedNotice = nil
    updatePowerAssertion()
    sendPrompt(AutoPilotPrompts.continuation, isAutoPilotContinuation: true)
  }

  // MARK: Auto-Pilot Resume Queue (native_resume_queue)

  private func reloadResumeQueue() {
    resumeQueue = nativeSessionStore.loadResumeQueue(status: .armed)
  }

  private func syncArmedResumeSessionIDs() {
    armedResumeSessionIDs = Set(resumeQueue.map(\.sessionID))
  }

  /// Arms one durable resume per session (the latest arming wins) in `native_resume_queue`.
  @discardableResult
  private func enqueueResume(
    sessionID: String,
    reason: ResumeReason,
    nextAttemptAt: Date,
    prompt: String = AutoPilotPrompts.continuation
  ) -> ResumeQueueEntry? {
    guard autoPilotEnabled else { return nil }
    try? nativeSessionStore.cancelResumeQueueEntries(sessionID: sessionID)
    let entry = ResumeQueueEntry(
      sessionID: sessionID,
      workspacePath: workspacePathForSession(sessionID) ?? "",
      prompt: prompt,
      reason: reason,
      nextAttemptAt: nextAttemptAt,
      attemptCount: 0,
      model: modelForSession(sessionID),
      provider: directProvider.rawValue
    )
    try? nativeSessionStore.upsertResumeQueueEntry(entry)
    reloadResumeQueue()
    syncArmedResumeSessionIDs()
    updatePowerAssertion()
    if reason == .quotaWeekly, nextAttemptAt.timeIntervalSinceNow > 6 * 3600 {
      let when = Self.relativeFormatter.localizedString(for: nextAttemptAt, relativeTo: Date())
      autoPilotNotice = "Weekly quota exhausted — Auto-Pilot will resume this task \(when). Keep your Mac plugged in and ZCode Mac running."
    }
    return entry
  }

  /// Arms a durable resume after a quota 429 for whichever bucket is exhausted (weekly wins).
  private func armAutoPilotResumeAfterQuotaExhaustion(sessionID: String) {
    guard autoPilotEnabled else { return }
    let (resetAt, reason) = quotaSnapshot?.autoPilotExhaustedBucketReset()
      ?? (Date().addingTimeInterval(5 * 3600), ResumeReason.quota5h)
    enqueueResume(sessionID: sessionID, reason: reason, nextAttemptAt: resetAt.addingTimeInterval(30))
  }

  private func startResumeQueueScheduler() {
    resumeSchedulerTask?.cancel()
    resumeSchedulerTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 60_000_000_000)
        guard !Task.isCancelled, let self else { continue }
        await self.tickAutoPilot()
      }
    }
  }

  /// 60-second Auto-Pilot tick: fires due resumes, injects major-update checkpoints through the
  /// steering inbox, refreshes the power state, and holds/releases the streaming power assertion.
  private func tickAutoPilot() async {
    guard autoPilotEnabled else {
      updatePowerAssertion()
      return
    }
    refreshPowerSourceState()
    updatePowerAssertion()
    await injectMajorUpdateCheckpointIfDue()
    fireDueResumeEntry()
  }

  /// Occasional major updates while a long job runs unattended: one checkpoint note per cadence
  /// window through the live `SteeringInbox`, so the agent posts a done/next/issues/plan digest at
  /// its next natural pause; a light notification lands only while the app is in the background.
  private func injectMajorUpdateCheckpointIfDue() async {
    guard majorUpdateCadence != .off, autoPilotEnabled else { return }
    let now = Date()
    var targets: [(inbox: SteeringInbox, sessionID: String)] = []
    if isGenerating, let inbox = activeSteeringInbox {
      targets.append((inbox, activeNativeSessionID))
    }
    for (id, rt) in sessionRuntimes where rt.isGenerating {
      if let inbox = rt.steeringInbox {
        targets.append((inbox, id))
      }
    }
    for (inbox, sessionID) in targets {
      guard majorUpdateCadence.isDigestDue(lastPostAt: majorUpdateLastPostAt[sessionID], now: now) else { continue }
      majorUpdateLastPostAt[sessionID] = now
      await inbox.enqueue(AutoPilotPrompts.majorUpdateCheckpoint)
      if !NSApp.isActive {
        postAutoPilotNotification(
          title: "ZCode Mac · major update checkpoint",
          body: "A running task was asked for its done/next/issues/plan digest — see the transcript."
        )
      }
    }
  }

  private func fireDueResumeEntry() {
    guard autoPilotEnabled, hasActiveCredentials, !isGenerating,
      sessionRuntimes.values.allSatisfy({ !$0.isGenerating })
    else { return }
    guard let entry = resumeQueue.first(where: \.isDue) else { return }
    resumeFireTask?.cancel()
    let entryID = entry.id
    resumeFireTask = Task { @MainActor [weak self] in
      guard let self else { return }
      self.refreshCodingPlanQuota(force: true)
      try? await Task.sleep(for: .seconds(2))
      guard !Task.isCancelled else { return }
      guard let current = self.resumeQueue.first(where: { $0.id == entryID }) else { return }
      if let snapshot = self.quotaSnapshot, snapshot.hasAnyBucket, snapshot.minimumRemainingRatio <= 0 {
        // Still exhausted: re-arm at the bucket's next reset without consuming an attempt.
        var updated = current
        let (resetAt, reason) = snapshot.autoPilotExhaustedBucketReset()
        updated.reason = reason
        updated.nextAttemptAt = max(Date(), resetAt.addingTimeInterval(30))
        updated.updatedAt = Date()
        try? self.nativeSessionStore.upsertResumeQueueEntry(updated)
        self.reloadResumeQueue()
        return
      }
      self.fireResumeEntryNow(current)
    }
  }

  private func fireResumeEntryNow(_ entry: ResumeQueueEntry) {
    guard autoPilotEnabled else { return }
    guard entry.attemptCount < 5 else {
      var exhausted = entry
      exhausted.status = .cancelled
      exhausted.updatedAt = Date()
      try? nativeSessionStore.upsertResumeQueueEntry(exhausted)
      reloadResumeQueue()
      syncArmedResumeSessionIDs()
      needsAttentionNotice = "Auto-Pilot gave up resuming a task after \(entry.attemptCount) attempts — it needs your attention."
      postAutoPilotNotification(title: "Auto-Pilot needs attention", body: "A task could not be resumed after repeated attempts.")
      return
    }
    guard let task = taskRecord(for: entry.sessionID) else {
      var missing = entry
      missing.status = .cancelled
      missing.updatedAt = Date()
      try? nativeSessionStore.upsertResumeQueueEntry(missing)
      reloadResumeQueue()
      syncArmedResumeSessionIDs()
      return
    }
    // Take control visibly: switch to the task, then continue it in place.
    selectTask(task)
    var updated = entry
    updated.status = .done
    updated.attemptCount += 1
    updated.updatedAt = Date()
    try? nativeSessionStore.upsertResumeQueueEntry(updated)
    reloadResumeQueue()
    syncArmedResumeSessionIDs()
    if let persisted = entry.model {
      applyCascadeForSession(sessionID: entry.sessionID, persistedModel: persisted, isNewSession: false)
    }
    autoPilotNotice = "Auto-Pilot resumed this task after \(entry.reason.displayName)."
    sendPrompt(entry.prompt, isAutoPilotContinuation: true)
    if !NSApp.isActive {
      postAutoPilotNotification(title: "Auto-Pilot resumed a task", body: "Continuing after \(entry.reason.displayName).")
    }
  }

  /// Launch-time reconciliation: migrate the legacy one-shot blob, re-arm durable entries, and
  /// report when the app was not running at the renewal time. Crash recovery: a trailing
  /// `wasInterrupted` assistant message on the restored task arms an immediate resume.
  private func reconcileResumeQueueAtLaunch() {
    migrateLegacyQuotaAutoResume()
    reloadResumeQueue()
    syncArmedResumeSessionIDs()
    updatePowerAssertion()
    guard autoPilotEnabled else { return }
    let missedWhileClosed = resumeQueue.filter { $0.nextAttemptAt < launchDate }
    if !missedWhileClosed.isEmpty {
      autoPilotNotice = "ZCode Mac wasn't running at the renewal time — \(missedWhileClosed.count) armed Auto-Pilot resume\(missedWhileClosed.count == 1 ? "" : "s") will fire now."
    }
    if let last = messages.last, last.role == .assistant, last.wasInterrupted {
      enqueueResume(
        sessionID: activeNativeSessionID,
        reason: .interrupted,
        nextAttemptAt: Date().addingTimeInterval(45)
      )
    }
  }

  /// One-time migration of the legacy `zcode.mac.quotaAutoResume` UserDefaults blob (which was
  /// previously written but never read back) into the durable `native_resume_queue`.
  private func migrateLegacyQuotaAutoResume() {
    guard let data = defaults.data(forKey: "zcode.mac.quotaAutoResume") else { return }
    defer { defaults.removeObject(forKey: "zcode.mac.quotaAutoResume") }
    guard autoPilotEnabled,
      let legacy = try? JSONDecoder().decode(LegacyQuotaAutoResumeState.self, from: data),
      legacy.isArmed
    else { return }
    let entry = ResumeQueueEntry(
      sessionID: legacy.sessionID,
      workspacePath: "",
      prompt: legacy.prompt.isEmpty ? AutoPilotPrompts.continuation : legacy.prompt,
      reason: .quota5h,
      nextAttemptAt: legacy.resetAt
    )
    try? nativeSessionStore.upsertResumeQueueEntry(entry)
  }

  /// Graceful-quit hook: persists still-streaming sessions with an interrupted marker and arms
  /// durable resumes so the next launch continues them automatically.
  private func enqueueInterruptedResumesOnTerminate() {
    guard autoPilotEnabled else { return }
    if isGenerating {
      commitInterruptedStreamingBuffer(note: "\n\n_(app quit mid-task)_")
      activeStreamTask?.cancel()
      activeStreamTask = nil
      isGenerating = false
      statusBanner = nil
      persistActiveNativeSession()
      enqueueResume(
        sessionID: activeNativeSessionID,
        reason: .interrupted,
        nextAttemptAt: Date().addingTimeInterval(60)
      )
    }
    for rt in sessionRuntimes.values where rt.isGenerating {
      rt.deltaFlushTask?.cancel()
      if rt.streamingBuffer.isActive {
        let elapsedMs = max(0, Int(Date().timeIntervalSince(rt.streamingBuffer.timestamp) * 1000))
        rt.messages.append(
          ChatMessage(
            id: rt.streamingBuffer.messageID.isEmpty ? UUID().uuidString : rt.streamingBuffer.messageID,
            role: .assistant,
            text: rt.streamingBuffer.text + "\n\n_(app quit mid-task)_",
            reasoning: rt.streamingBuffer.reasoning.isEmpty ? nil : rt.streamingBuffer.reasoning,
            model: rt.streamingBuffer.model,
            toolCalls: rt.streamingBuffer.toolCalls,
            segments: rt.streamingBuffer.segments,
            durationMs: elapsedMs,
            wasInterrupted: true,
            timestamp: rt.streamingBuffer.timestamp,
            isStreaming: false
          )
        )
      }
      rt.isGenerating = false
      rt.streamTask?.cancel()
      if let firstUser = rt.messages.first(where: { $0.role == .user }), !rt.workspacePath.isEmpty {
        let title = String(firstUser.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        try? nativeSessionStore.saveSession(
          id: rt.sessionID,
          workspacePath: rt.workspacePath,
          title: title.isEmpty ? "Untitled Session" : title,
          mode: rt.interactionMode,
          model: rt.model,
          provider: rt.provider,
          messages: rt.messages
        )
      }
      enqueueResume(
        sessionID: rt.sessionID,
        reason: .interrupted,
        nextAttemptAt: Date().addingTimeInterval(60)
      )
    }
  }

  private func taskRecord(for sessionID: String) -> TaskRecord? {
    if let current = tasks.first(where: { $0.id == sessionID && $0.source == .native }) {
      return current
    }
    for list in tasksByWorkspace.values {
      if let found = list.first(where: { $0.id == sessionID && $0.source == .native }) {
        return found
      }
    }
    return nativeSessionStore.loadSessions(workspacePath: nil, limit: 500)
      .first { $0.id == sessionID }
  }

  private func workspacePathForSession(_ sessionID: String) -> String? {
    if sessionID == activeNativeSessionID {
      return effectiveConversationWorkspacePath
    }
    if let rt = sessionRuntimes[sessionID] {
      return rt.workspacePath
    }
    return taskRecord(for: sessionID)?.workspacePath
  }

  private func modelForSession(_ sessionID: String) -> String? {
    if let override = sessionModelOverrides[sessionID] {
      return override
    }
    if let rt = sessionRuntimes[sessionID] {
      return rt.model
    }
    return sessionID == activeNativeSessionID ? directModel : nil
  }

  // MARK: Auto-Pilot Power, Menu Bar Residency & Notifications

  public var isAutoPilotWorkActive: Bool {
    guard autoPilotEnabled else { return false }
    if isGenerating || sessionRuntimes.values.contains(where: \.isGenerating) {
      return true
    }
    return !armedResumeSessionIDs.isEmpty
  }

  private func refreshPowerSourceState() {
    onBatteryPower = PowerSourceMonitor.isOnBattery()
  }

  /// Holds a Foundation power assertion while Auto-Pilot work is streaming or armed so idle
  /// sleep cannot pause a running turn; released when idle.
  private func updatePowerAssertion() {
    let shouldHold = isAutoPilotWorkActive
    if shouldHold, streamingPowerAssertion == nil {
      streamingPowerAssertion = ProcessInfo.processInfo.beginActivity(
        options: .idleSystemSleepDisabled,
        reason: "ZCode Mac Auto-Pilot unattended task"
      ) as? NSObjectProtocol
    } else if !shouldHold, let token = streamingPowerAssertion {
      ProcessInfo.processInfo.endActivity(token)
      streamingPowerAssertion = nil
    }
  }

  public var menuBarOnlyMode: Bool {
    defaults.bool(forKey: "zcode.mac.menuBarOnly")
  }

  public func setMenuBarOnlyMode(_ enabled: Bool) {
    defaults.set(enabled, forKey: "zcode.mac.menuBarOnly")
    updateMenuBarActivationPolicy()
  }

  /// Menu-bar residency: with Auto-Pilot (or Menu-bar-only) on, closing the last window hides the
  /// dock icon (`.accessory`) while the `MenuBarExtra` status item and any background work stay alive.
  public func updateMenuBarActivationPolicy() {
    let hasVisibleWindows = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain }
    let resident = autoPilotEnabled || menuBarOnlyMode
    if resident && !hasVisibleWindows {
      NSApp.setActivationPolicy(.accessory)
    } else if hasVisibleWindows {
      NSApp.setActivationPolicy(.regular)
    }
  }

  public func openMainWindowFromMenuBar() {
    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(300))
      self?.updateMenuBarActivationPolicy()
    }
  }

  public var launchAtLoginEnabled: Bool {
    SMAppService.mainApp.status == .enabled
  }

  /// Optional Launch at Login (`SMAppService`) so unattended Macs relaunch the resident after a
  /// reboot. macOS offers no user-level "launch an app at an arbitrary future time" primitive;
  /// coverage = login item + menu-bar residency + the 60-second sleep/wake catch-up tick.
  public func setLaunchAtLogin(_ enabled: Bool) {
    do {
      if enabled {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
    } catch {
      autoPilotNotice = "Launch at Login could not be \(enabled ? "enabled" : "disabled") — \(error.localizedDescription)"
    }
  }

  private func requestNotificationAuthorizationIfNeeded() {
    guard !notificationAuthRequested else { return }
    notificationAuthRequested = true
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
  }

  private func postAutoPilotNotification(title: String, body: String) {
    guard autoPilotEnabled else { return }
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request)
  }

  // MARK: Auto-Pilot UI Helpers

  public var autoPilotContinuationActive: Bool {
    autoPilotContinuationSessions.contains(activeNativeSessionID)
  }

  public var nextArmedResumeOverall: ResumeQueueEntry? {
    resumeQueue.min(by: { $0.nextAttemptAt < $1.nextAttemptAt })
  }

  public func nextArmedResume(for sessionID: String) -> ResumeQueueEntry? {
    resumeQueue.first { $0.sessionID == sessionID }
  }

  public var nextArmedResumeForActiveSession: ResumeQueueEntry? {
    nextArmedResume(for: activeNativeSessionID)
  }

  public var menuBarStatusText: String {
    var parts: [String] = []
    let running = runningSessionIDs.count
    if running > 0 {
      parts.append("\(running) task\(running == 1 ? "" : "s") running")
    }
    if let weekly = quotaSnapshot?.weekly {
      parts.append("Weekly \(Int(weekly.remainingPercentage))%")
    } else if let fiveHours = quotaSnapshot?.fiveHours {
      parts.append("5h \(Int(fiveHours.remainingPercentage))%")
    }
    if let next = nextArmedResumeOverall {
      parts.append("next resume \(Self.relativeFormatter.localizedString(for: next.nextAttemptAt, relativeTo: Date()))")
    }
    if parts.isEmpty {
      parts.append("Idle")
    }
    return parts.joined(separator: " · ")
  }

  public var activeCascadeModel: String? {
    sessionModelOverrides[activeNativeSessionID]
  }

  public var activeCascadeTierIndex: Int? {
    guard let policy = cascadePolicies[activeNativeSessionID] else { return nil }
    return policy.tierIndex
  }

  /// Stop button for the Auto-continuing banner: cancels the stream, armed resumes, and counters.
  public func stopAutoPilotContinuation() {
    autoContinueCount = 0
    try? nativeSessionStore.cancelResumeQueueEntries(sessionID: activeNativeSessionID)
    reloadResumeQueue()
    syncArmedResumeSessionIDs()
    if isGenerating {
      cancelGeneration()
    }
    needsAttentionNotice = nil
    autoPilotNotice = "Auto-Pilot continuation stopped."
  }

  public func dismissAutoPilotNotice() {
    autoPilotNotice = nil
    needsAttentionNotice = nil
  }

  // MARK: - Undo Turn & Right-Side Scratch Pad

  public var canUndoTurn: Bool {
    !isGenerating && messages.contains(where: { $0.role == .user })
  }

  /// Removes the last complete turn (trailing assistant/system messages + the last user prompt),
  /// saves the removed prompt into the right-side Scratch Pad, and opens the Inspector.
  public func undoLastTurn() {
    guard canUndoTurn else { return }
    guard let lastUserIndex = messages.lastIndex(where: { $0.role == .user }) else { return }
    let removedPrompt = messages[lastUserIndex].text.trimmingCharacters(in: .whitespacesAndNewlines)

    messages.removeSubrange(lastUserIndex..<messages.count)
    scrollController.resetAndSeed(messages: messages, isStreamingActive: false, streamingTextLength: 0)
    pendingAuthPrompt = nil
    turnLimitReachedTurns = nil
    loopDetectedNotice = nil

    if !removedPrompt.isEmpty {
      scratchPadPrompts.insert(ScratchPadPrompt(text: removedPrompt), at: 0)
      saveScratchPad()
    }
    setInspectorVisible(true)

    if messages.contains(where: { $0.role == .user }) {
      persistActiveNativeSession()
    } else if !selectedWorkspacePath.isEmpty {
      try? nativeSessionStore.saveSession(
        id: activeNativeSessionID,
        workspacePath: selectedWorkspacePath,
        title: "Untitled Session",
        mode: interactionMode.rawValue,
        model: directModel,
        provider: directProvider.rawValue,
        messages: []
      )
      reloadTasksForWorkspace(selectedWorkspacePath)
    }
  }

  public var hasScratchPadContent: Bool {
    !scratchPadPrompts.isEmpty || !scratchPadFiles.isEmpty
  }

  public func addNewScratchPadPrompt(_ text: String = "") {
    scratchPadPrompts.insert(ScratchPadPrompt(text: text), at: 0)
    saveScratchPad()
    setInspectorVisible(true)
  }

  public func updateScratchPadPrompt(id: String, text: String) {
    guard let idx = scratchPadPrompts.firstIndex(where: { $0.id == id }) else { return }
    scratchPadPrompts[idx].text = text
    saveScratchPad()
  }

  public func removeScratchPadPrompt(id: String) {
    scratchPadPrompts.removeAll { $0.id == id }
    saveScratchPad()
  }

  public func loadScratchPadPrompt(_ item: ScratchPadPrompt) {
    composerDraft.text = item.text
    for file in scratchPadFiles where FileManager.default.fileExists(atPath: file.path) {
      let std = file.url
      if !composerDraft.pendingAttachments.contains(where: { $0.url == std }) {
        composerDraft.pendingAttachments.append(PromptAttachment(url: std))
      }
    }
  }

  public func replayScratchPadPrompt(_ item: ScratchPadPrompt) {
    let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !isGenerating else { return }
    var attachments = composerDraft.pendingAttachments
    for file in scratchPadFiles where FileManager.default.fileExists(atPath: file.path) {
      let std = file.url
      if !attachments.contains(where: { $0.url == std }) {
        attachments.append(PromptAttachment(url: std))
      }
    }
    composerDraft.pendingAttachments = []
    sendPrompt(trimmed, attachments: attachments)
  }

  public func addScratchPadFiles(_ urls: [URL]) {
    var changed = false
    for rawURL in urls {
      let std = rawURL.standardizedFileURL
      guard FileManager.default.fileExists(atPath: std.path) else { continue }
      var isDir: ObjCBool = false
      guard FileManager.default.fileExists(atPath: std.path, isDirectory: &isDir), !isDir.boolValue else { continue }
      guard !scratchPadFiles.contains(where: { $0.path == std.path }) else { continue }
      scratchPadFiles.append(ScratchPadFile(path: std.path, displayName: std.lastPathComponent))
      changed = true
    }
    if changed {
      saveScratchPad()
      setInspectorVisible(true)
    }
  }

  public func addScratchPadFilesPanel() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = true
    panel.prompt = "Add to Scratch Pad"
    panel.message = "Add photos, text files, PDFs, or Word documents to your Scratch Pad"
    if !selectedWorkspacePath.isEmpty {
      panel.directoryURL = URL(fileURLWithPath: selectedWorkspacePath, isDirectory: true)
    }
    if panel.runModal() == .OK {
      addScratchPadFiles(panel.urls)
    }
  }

  public func attachScratchPadFileToComposer(_ file: ScratchPadFile) {
    let std = file.url
    guard FileManager.default.fileExists(atPath: std.path) else { return }
    guard !composerDraft.pendingAttachments.contains(where: { $0.url == std }) else { return }
    let attachment = PromptAttachment(url: std)
    composerDraft.pendingAttachments.append(attachment)
  }

  public func removeScratchPadFile(id: String) {
    scratchPadFiles.removeAll { $0.id == id }
    saveScratchPad()
  }

  private struct PersistedScratchPad: Codable {
    var prompts: [ScratchPadPrompt]
    var files: [ScratchPadFile]
  }

  private var scratchPadDirURL: URL {
    ZCodeStoragePaths.zcodeHome.appendingPathComponent("native", isDirectory: true)
  }

  private var scratchPadFileURL: URL {
    scratchPadDirURL.appendingPathComponent("scratchpad.json")
  }

  private func loadScratchPad() {
    guard let data = try? Data(contentsOf: scratchPadFileURL),
      let decoded = try? JSONDecoder().decode(PersistedScratchPad.self, from: data)
    else { return }
    scratchPadPrompts = decoded.prompts
    scratchPadFiles = decoded.files
  }

  private func saveScratchPad() {
    let payload = PersistedScratchPad(prompts: scratchPadPrompts, files: scratchPadFiles)
    do {
      try FileManager.default.createDirectory(at: scratchPadDirURL, withIntermediateDirectories: true)
      let data = try JSONEncoder().encode(payload)
      try data.write(to: scratchPadFileURL, options: .atomic)
    } catch {
      // Non-fatal persistence failure
    }
  }

  public func dismissTurnLimitBanner() {
    turnLimitReachedTurns = nil
    loopDetectedNotice = nil
    if voiceInput.isRecording {
      voiceInput.stop()
    }
  }

  // MARK: - Coding Plan Quota Hover & Popover Coordination

  public var quotaTooltipSummary: String {
    var parts: [String] = []
    // Peak/off-peak billing only applies to Z.AI / BigModel Coding Plans.
    if directProvider.oauthProvider != nil {
      parts.append(peakHoursTooltipSummary)
    }
    guard let snap = quotaSnapshot, snap.hasAnyBucket else {
      if parts.isEmpty {
        return "Coding Plan Usage Remaining (hover or click for details)"
      }
      return parts.joined(separator: " · ")
    }
    if let five = snap.fiveHours {
      parts.append("5h: \(Int(five.remainingPercentage.rounded()))%")
    }
    if let weekly = snap.weekly {
      parts.append("Weekly: \(Int(weekly.remainingPercentage.rounded()))%")
    }
    if let mcp = snap.mcp {
      parts.append("MCP: \(Int(mcp.remainingPercentage.rounded()))%")
    }
    return parts.joined(separator: " · ")
  }

  public func setQuotaButtonHovering(_ hovering: Bool) {
    isHoveringQuotaButton = hovering
    updateQuotaHoverState()
  }

  public func setQuotaPopoverHovering(_ hovering: Bool) {
    isHoveringQuotaPopover = hovering
    updateQuotaHoverState()
  }

  public func toggleQuotaPopoverPinned() {
    quotaHoverTask?.cancel()
    quotaHoverTask = nil
    if showQuotaPopover && isQuotaPopoverPinned {
      isQuotaPopoverPinned = false
      showQuotaPopover = false
      stopQuotaPolling()
    } else {
      isQuotaPopoverPinned = true
      showQuotaPopover = true
      refreshCodingPlanQuota(force: false)
      startQuotaPollingIfNeeded()
    }
  }

  public func handleQuotaPopoverDismissed() {
    if !showQuotaPopover {
      isQuotaPopoverPinned = false
      isHoveringQuotaPopover = false
      stopQuotaPolling()
    }
  }

  private func updateQuotaHoverState() {
    quotaHoverTask?.cancel()
    let hoveringAny = isHoveringQuotaButton || isHoveringQuotaPopover
    if hoveringAny {
      guard !showQuotaPopover else { return }
      quotaHoverTask = Task { [weak self] in
        try? await Task.sleep(nanoseconds: 90_000_000) // 90 ms anti-flicker open delay
        guard !Task.isCancelled, let self else { return }
        if self.isHoveringQuotaButton || self.isHoveringQuotaPopover {
          self.showQuotaPopover = true
          self.refreshCodingPlanQuota(force: false)
          self.startQuotaPollingIfNeeded()
        }
      }
    } else if !isQuotaPopoverPinned && showQuotaPopover {
      quotaHoverTask = Task { [weak self] in
        try? await Task.sleep(nanoseconds: 220_000_000) // 220 ms grace window to move cursor into popover
        guard !Task.isCancelled, let self else { return }
        if !self.isHoveringQuotaButton && !self.isHoveringQuotaPopover && !self.isQuotaPopoverPinned {
          self.showQuotaPopover = false
          self.stopQuotaPolling()
        }
      }
    }
  }

  public func resolveToolApproval(_ decision: ToolApprovalDecision) {
    resolveToolApproval(decision, for: activeNativeSessionID)
  }

  /// Resolves a specific session's pending tool-approval gate. Safe to call for sessions running
  /// in the background: the continuation belongs to `sessionID`, not to the visible conversation.
  public func resolveToolApproval(_ decision: ToolApprovalDecision, for sessionID: String) {
    let continuation = sessionApprovalContinuations.removeValue(forKey: sessionID)
    sessionApprovalGates.clear(sessionID: sessionID)
    continuation?.resume(returning: decision)
  }

  /// Denies every parked approval gate across all sessions (app teardown / global cancel-all).
  public func denyAllToolApprovals(reason: String) {
    for sessionID in sessionApprovalContinuations.keys.sorted() {
      resolveToolApproval(.deny(reason: reason), for: sessionID)
    }
  }

  private func requestToolApproval(_ request: ToolApprovalRequest, for sessionID: String) async -> ToolApprovalDecision {
    // If this same session somehow re-requested while one was still pending, deny the stale one.
    // Requests from *other* sessions are stored independently and never supersede each other, so
    // a background task keeps waiting on its own gate across project switches.
    if let existing = sessionApprovalContinuations.removeValue(forKey: sessionID) {
      existing.resume(returning: .deny(reason: "Superseded"))
    }
    return await withCheckedContinuation { continuation in
      self.sessionApprovalGates.park(request: request, for: sessionID)
      self.sessionApprovalContinuations[sessionID] = continuation
    }
  }

  public func cancelGeneration() {
    resolveToolApproval(.deny(reason: "Cancelled"), for: activeNativeSessionID)
    sessionPromptQueues.removeAll(for: activeNativeSessionID)
    commitInterruptedStreamingBuffer(note: "\n\n_(cancelled)_")
    activeStreamTask?.cancel()
    activeStreamTask = nil
    activeSteeringInbox = nil
    isGenerating = false
    statusBanner = nil
    persistActiveNativeSession()
    syncRunningSessionIDs()
  }

  /// Enter key behavior: sends immediately when idle, or queues when the agent is busy.
  public func sendComposerPrompt() {
    let prompt = composerDraft.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prompt.isEmpty || !composerDraft.pendingAttachments.isEmpty else { return }
    let attachments = composerDraft.pendingAttachments
    composerDraft.text = ""
    composerDraft.pendingAttachments = []
    let effectivePrompt = prompt.isEmpty ? "Please inspect the attached file(s)." : prompt

    if isGenerating {
      sessionPromptQueues.enqueue(
        QueuedPrompt(text: effectivePrompt, attachments: attachments),
        for: activeNativeSessionID
      )
    } else {
      sendPrompt(effectivePrompt, attachments: attachments)
    }
  }

  /// Send Now (⌘↩ or Send Now button): interrupts the active turn cleanly (preserving partial output)
  /// and dispatches the new prompt immediately.
  public func sendComposerPromptNow() {
    let prompt = composerDraft.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prompt.isEmpty || !composerDraft.pendingAttachments.isEmpty else { return }
    let attachments = composerDraft.pendingAttachments
    composerDraft.text = ""
    composerDraft.pendingAttachments = []
    let effectivePrompt = prompt.isEmpty ? "Please inspect the attached file(s)." : prompt
    interruptAndSend(text: effectivePrompt, attachments: attachments)
  }

  public func sendQueuedPromptNow(id: String) {
    guard let (item, ownerID) = sessionPromptQueues.removePrompt(withID: id) else { return }
    guard ownerID == activeNativeSessionID else {
      // A queued strip item always belongs to the visible conversation; re-file it if the
      // user switched tasks between render and click.
      sessionPromptQueues.enqueue(item, for: ownerID)
      return
    }
    interruptAndSend(text: item.text, attachments: item.attachments)
  }

  public func editQueuedPrompt(id: String) {
    guard let (item, ownerID) = sessionPromptQueues.removePrompt(withID: id) else { return }
    guard ownerID == activeNativeSessionID else {
      sessionPromptQueues.enqueue(item, for: ownerID)
      return
    }
    composerDraft.text = item.text
    composerDraft.pendingAttachments = item.attachments
  }

  public func removeQueuedPrompt(id: String) {
    _ = sessionPromptQueues.removePrompt(withID: id)
  }

  private func interruptAndSend(text: String, attachments: [PromptAttachment]) {
    if isGenerating {
      resolveToolApproval(.deny(reason: "Interrupted by new prompt"), for: activeNativeSessionID)
      sessionPromptQueues.removeAll(for: activeNativeSessionID)
      commitInterruptedStreamingBuffer(note: "\n\n_(interrupted by new prompt)_")
      activeStreamTask?.cancel()
      activeStreamTask = nil
      activeSteeringInbox = nil
      isGenerating = false
      statusBanner = nil
    }
    sendPrompt(text, attachments: attachments)
  }

  private func commitInterruptedStreamingBuffer(note: String) {
    flushStreamingDeltasNow()
    guard streamingBuffer.isActive else { return }
    let elapsedMs = max(0, Int(Date().timeIntervalSince(streamingBuffer.timestamp) * 1000))
    var finalText = streamingBuffer.text
    if !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !streamingBuffer.toolCalls.isEmpty || !streamingBuffer.segments.isEmpty {
      finalText += note
      messages.append(
        ChatMessage(
          id: streamingBuffer.messageID.isEmpty ? UUID().uuidString : streamingBuffer.messageID,
          role: .assistant,
          text: finalText,
          reasoning: streamingBuffer.reasoning.isEmpty ? nil : streamingBuffer.reasoning,
          model: streamingBuffer.model,
          toolCalls: streamingBuffer.toolCalls,
          segments: streamingBuffer.segments,
          durationMs: elapsedMs,
          wasInterrupted: true,
          timestamp: streamingBuffer.timestamp,
          isStreaming: false
        )
      )
    }
    currentThoughtStartedAt = nil
    streamingBuffer.reset()
  }

  public func dismissPendingAuthPrompt() {
    pendingAuthPrompt = nil
  }

  public func retryPendingAuthPromptIfNeeded() {
    guard let pending = pendingAuthPrompt, hasActiveCredentials, !isGenerating else { return }
    pendingAuthPrompt = nil
    sendPrompt(
      pending.prompt,
      attachments: pending.attachments,
      maxTurnsOverride: pending.maxTurnsOverride,
      appendUserMessage: false
    )
  }

  public func toggleVoiceInput() {
    voiceInput.toggleRecording(draft: composerDraft) { [weak self] in
      self?.speechOutput.stop()
    }
  }

  public func stopVoiceInput() {
    voiceInput.stop()
  }

  public func toggleSpeakMessage(id: String, text: String) {
    speechOutput.toggleSpeak(messageID: id, markdownText: text)
  }

  public func sendPrompt(
    _ prompt: String,
    attachments explicitAttachments: [PromptAttachment]? = nil,
    maxTurnsOverride: Int? = nil,
    appendUserMessage: Bool = true,
    isAutoPilotContinuation: Bool = false
  ) {
    activeSection = .chat
    statusBanner = nil
    turnLimitReachedTurns = nil
    loopDetectedNotice = nil
    if voiceInput.isRecording {
      voiceInput.stop()
    }
    if appendUserMessage {
      pendingAuthPrompt = nil
      if quotaAutoResume?.isArmed == true {
        dismissQuotaAutoResume()
      }
      if !isAutoPilotContinuation {
        // A manual prompt takes control of the session: cancel its armed Auto-Pilot resumes.
        try? nativeSessionStore.cancelResumeQueueEntries(sessionID: activeNativeSessionID)
        reloadResumeQueue()
        syncArmedResumeSessionIDs()
      }
    }

    // Consume pending attachments (text files injected as bounded context; images sent as base64 blocks)
    let attachments: [PromptAttachment]
    if let explicitAttachments {
      attachments = explicitAttachments
    } else {
      attachments = composerDraft.pendingAttachments
      composerDraft.pendingAttachments = []
    }

    if appendUserMessage {
      let displayPrompt: String
      if attachments.isEmpty {
        displayPrompt = prompt
      } else {
        let names = attachments.map { "`\($0.displayName)`" }.joined(separator: ", ")
        displayPrompt = "\(prompt)\n\n_Attached: \(names)_"
      }

      messages.append(ChatMessage(role: .user, text: displayPrompt))
    }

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
        contextUsage.microcompactedBytesSaved += mc.reclaimedBytes
      }
    }

    let assistantID = UUID().uuidString
    let targetSessionID = activeNativeSessionID
    if isAutoPilotContinuation {
      autoPilotContinuationSessions.insert(targetSessionID)
    }
    majorUpdateLastPostAt[targetSessionID] = Date()
    let turnModel = sessionModelOverrides[targetSessionID] ?? directModel
    ensureCascadePolicy(sessionID: targetSessionID, model: turnModel)
    let workspace = effectiveConversationWorkspacePath
    activeSessionWorkspacePath = workspace
    currentThoughtStartedAt = nil
    streamingBuffer.reset()
    streamingBuffer.messageID = assistantID
    streamingBuffer.model = engineMode == .nativeSwiftDirect ? turnModel : nil
    streamingBuffer.timestamp = Date()
    streamingBuffer.isActive = true
    isGenerating = true
    syncRunningSessionIDs()
    // Persist user prompt immediately so switching tasks (or restarting) never loses the in-progress turn.
    persistActiveNativeSession()
    let effectiveMaxTurns = maxTurnsOverride ?? maxAgentSteps.maxTurnsValue

    let tokenMode = preferences.tokenOptimizationMode
    let toolSearch = preferences.toolSearchMode
    let currentEngine = engineMode
    let currentInteractionMode = interactionMode
    let cliEndpoint = discoveredCLI ?? ZCodeCLIBridge.discoverEndpoint(workspacePath: workspace)
    let snapshot = workspaceSnapshot ?? WorkspaceSnapshotter.capture(workspacePath: workspace)
    var historySnapshot = messages
    let provider = directProvider
    let endpointURL = directEndpoint
    let model = turnModel
    let effort = reasoningEffort
    let manualAPIKey = directAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
    let localOnlySnapshot = localExtractionOnly
    let cache = attachmentCache

    activeStreamTask = Task {
      do {
        var attachedImages: [AttachedImagePayload] = []
        if !attachments.isEmpty {
          setStatusBanner("Preparing \(attachments.count) attachment\(attachments.count == 1 ? "" : "s")…", for: targetSessionID)
          let batch = await NativeAttachmentProcessor.process(
            attachments: attachments,
            localExtractionOnly: localOnlySnapshot,
            cache: cache,
            onProgress: { progress in
              Task { @MainActor in
                self.setStatusBanner(progress.message, for: targetSessionID)
              }
            }
          )
          guard !Task.isCancelled else {
            finishStreaming(id: assistantID, sessionID: targetSessionID, persist: false)
            return
          }
          attachedImages = batch.images
          if !batch.textBlocks.isEmpty, let lastIdx = historySnapshot.indices.last, historySnapshot[lastIdx].role == .user {
            historySnapshot[lastIdx].text = "\(prompt)\n\n" + batch.textBlocks.joined(separator: "\n\n")
          }
          setStatusBanner(nil, for: targetSessionID)
        }

        if currentEngine == .zcodeCLI, let endpoint = cliEndpoint {
          let stream = ZCodeCLIBridge.runPrompt(
            endpoint: endpoint,
            prompt: prompt,
            workspacePath: workspace,
            toolSearchMode: toolSearch,
            interactionMode: currentInteractionMode
          )
          for try await event in stream {
            switch event {
            case .textDelta(let delta):
              appendAssistantText(id: assistantID, delta: delta, sessionID: targetSessionID)
            case .toolResult(let tool):
              appendAssistantTool(id: assistantID, tool: tool, sessionID: targetSessionID)
            case .status(let status):
              setStatusBanner(status, for: targetSessionID)
            case .finished:
              break
            }
          }
        } else {
          // Pure Swift Agent Engine (Zero Node)
          let (resolvedKey, usedOAuth) = try await resolveRuntimeKey(
            provider: provider,
            manualAPIKey: manualAPIKey,
            forceRefreshPAT: false,
            sessionID: targetSessionID
          )

          guard let apiKey = resolvedKey, !apiKey.isEmpty else {
            if activeNativeSessionID == targetSessionID {
              pendingAuthPrompt = PendingAuthPrompt(
                prompt: prompt,
                attachments: attachments,
                maxTurnsOverride: maxTurnsOverride,
                assistantMessageID: assistantID
              )
            }
            finishStreaming(id: assistantID, sessionID: targetSessionID, persist: false)
            return
          }

          do {
            try await executePureSwiftAgent(
              assistantID: assistantID,
              sessionID: targetSessionID,
              config: DirectLLMConfig(provider: provider, endpointURL: endpointURL, model: model, apiKey: apiKey, reasoningEffort: effort),
              workspace: workspace,
              snapshot: snapshot,
              history: historySnapshot,
              attachedImages: attachedImages,
              tokenMode: tokenMode,
              interactionMode: currentInteractionMode,
              maxTurns: effectiveMaxTurns
            )
          } catch DirectLLMError.httpStatus(let code, _, _) where usedOAuth && (code == 401 || code == 403) {
            // Refresh expired Coding Plan PAT once transparently and retry
            setStatusBanner("Refreshing Coding Plan access token…", for: targetSessionID)
            let (refreshedKey, _) = try await resolveRuntimeKey(
              provider: provider,
              manualAPIKey: "",
              forceRefreshPAT: true,
              sessionID: targetSessionID
            )
            guard let refreshedKey, !refreshedKey.isEmpty else {
              throw CodingPlanPATError.httpError(code)
            }
            try await executePureSwiftAgent(
              assistantID: assistantID,
              sessionID: targetSessionID,
              config: DirectLLMConfig(provider: provider, endpointURL: endpointURL, model: model, apiKey: refreshedKey, reasoningEffort: effort),
              workspace: workspace,
              snapshot: snapshot,
              history: historySnapshot,
              attachedImages: attachedImages,
              tokenMode: tokenMode,
              interactionMode: currentInteractionMode,
              maxTurns: effectiveMaxTurns
            )
          }
        }
      } catch is CancellationError {
        // Interrupted/cancelled turns were already committed by cancelGeneration() / interruptAndSend().
        return
      } catch DirectLLMError.httpStatus(let code, let body, let retryAfter) where code == 429 {
        appendAssistantText(
          id: assistantID,
          delta: "\n\n**Error:** HTTP 429 (quota or rate limit reached). \(body)\n\n> \(rateLimitGuidance(retryAfter: retryAfter))",
          sessionID: targetSessionID
        )
        refreshCodingPlanQuota(force: true)
        if autoPilotEnabled {
          // Give the forced quota refresh a moment to land, then arm a durable resume for
          // whichever bucket is exhausted (weekly wins when it is the empty one).
          Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            armAutoPilotResumeAfterQuotaExhaustion(sessionID: targetSessionID)
          }
        } else if activeNativeSessionID == targetSessionID {
          let resetAt = quotaSnapshot?.fiveHours?.nextResetTime ?? Date().addingTimeInterval(5 * 3600)
          quotaAutoResume = QuotaAutoResumeState(
            sessionID: targetSessionID,
            resetAt: resetAt,
            prompt: "Continue where you left off.",
            isArmed: false
          )
        }
      } catch {
        appendAssistantText(
          id: assistantID,
          delta: "\n\n**Error:** \(error.localizedDescription)",
          sessionID: targetSessionID
        )
        // Balanced cascade trigger: consecutive provider/HTTP error turns escalate the model.
        recordTurnFailureOutcome(sessionID: targetSessionID)
        if autoPilotContinuationSessions.contains(targetSessionID) {
          countAutoPilotContinuationFailure(sessionID: targetSessionID)
        }
      }

      finishStreaming(id: assistantID, sessionID: targetSessionID, persist: true)
    }
  }

  private func resolveRuntimeKey(
    provider: DirectProviderKind,
    manualAPIKey: String,
    forceRefreshPAT: Bool,
    sessionID: String? = nil
  ) async throws -> (key: String?, usedOAuth: Bool) {
    if !manualAPIKey.isEmpty {
      return (manualAPIKey, false)
    }
    if let oauth = provider.oauthProvider,
      let loginToken = ZCodeNativeAuthStore.loadOAuthAccessToken(provider: oauth)
    {
      setStatusBanner("Authenticating with \(oauth.displayName)…", for: sessionID ?? activeNativeSessionID)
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
    sessionID: String,
    config: DirectLLMConfig,
    workspace: String,
    snapshot: WorkspaceSnapshot,
    history: [ChatMessage],
    attachedImages: [AttachedImagePayload],
    tokenMode: TokenOptimizationMode,
    interactionMode: AgentInteractionMode,
    maxTurns: Int?
  ) async throws {
    let steeringInbox = SteeringInbox()
    if activeNativeSessionID == sessionID {
      activeSteeringInbox = steeringInbox
    } else {
      sessionRuntimes[sessionID]?.steeringInbox = steeringInbox
    }
    let activePluginInstructions = plugins
      .filter(\.isEnabled)
      .map { "[\($0.name)] \($0.instructions)" }
    let stream = NativeAgentEngine.runAgentLoop(
      config: config,
      workspacePath: workspace,
      workspaceSnapshot: snapshot,
      history: history,
      attachedImages: attachedImages,
      steeringInbox: steeringInbox,
      approvalHandler: { [weak self] request in
        guard let self else { return .deny(reason: "Session ended") }
        return await self.requestToolApproval(request, for: sessionID)
      },
      personalization: personalizationText,
      activePluginInstructions: activePluginInstructions,
      memories: memories,
      tokenMode: tokenMode,
      interactionMode: interactionMode,
      maxTurns: maxTurns,
      parentSessionID: sessionID,
      allowSubagentSpawn: true,
      sessionStore: nativeSessionStore,
      cancellationRegistry: subagentCancellationRegistry,
      trafficObserver: makeTrafficObserver()
    )
    for try await event in stream {
      switch event {
      case .status(let status):
        setStatusBanner(status, for: sessionID)
      case .textDelta(let delta):
        appendAssistantText(id: assistantID, delta: delta, sessionID: sessionID)
      case .reasoningDelta(let delta):
        appendAssistantReasoning(id: assistantID, delta: delta, sessionID: sessionID)
      case .toolCallStarted(let id, let name):
        if activeNativeSessionID == sessionID {
          if !streamingBuffer.activeTools.contains(where: { $0.id == id }) {
            streamingBuffer.activeTools.append(StreamingToolStatus(id: id, name: name))
          }
        } else if let rt = sessionRuntimes[sessionID], !rt.streamingBuffer.activeTools.contains(where: { $0.id == id }) {
          rt.streamingBuffer.activeTools.append(StreamingToolStatus(id: id, name: name))
        }
      case .toolResult(let tool):
        if activeNativeSessionID == sessionID {
          if let idx = streamingBuffer.activeTools.firstIndex(where: { $0.name == tool.toolName }) {
            streamingBuffer.activeTools.remove(at: idx)
          }
        } else if let rt = sessionRuntimes[sessionID],
          let idx = rt.streamingBuffer.activeTools.firstIndex(where: { $0.name == tool.toolName })
        {
          rt.streamingBuffer.activeTools.remove(at: idx)
        }
        appendAssistantTool(id: assistantID, tool: tool, sessionID: sessionID)
      case .subagentUpdated(let record):
        upsertSubagentRun(record, sessionID: sessionID)
      case .usage(let input, let output, let cacheRead, let cacheWrite):
        if activeNativeSessionID == sessionID {
          contextUsage.inputTokens += input
          contextUsage.outputTokens += output
          contextUsage.cacheReadTokens += cacheRead
          contextUsage.cacheWriteTokens += cacheWrite
        } else if let rt = sessionRuntimes[sessionID] {
          rt.contextUsage.inputTokens += input
          rt.contextUsage.outputTokens += output
          rt.contextUsage.cacheReadTokens += cacheRead
          rt.contextUsage.cacheWriteTokens += cacheWrite
        }
      case .microcompacted(let bytesReclaimed):
        if activeNativeSessionID == sessionID {
          contextUsage.microcompactedBytesSaved += bytesReclaimed
        } else if let rt = sessionRuntimes[sessionID] {
          rt.contextUsage.microcompactedBytesSaved += bytesReclaimed
        }
      case .turnLimitReached(let turns):
        if activeNativeSessionID == sessionID {
          turnLimitReachedTurns = turns
        } else {
          sessionRuntimes[sessionID]?.turnLimitReachedTurns = turns
        }
      case .loopNudged(let toolName, let repeats):
        // Balanced cascade trigger: nudges are visible to Auto-Pilot; two in a row escalate.
        recordCascadeNudge(sessionID: sessionID, toolName: toolName, repeats: repeats)
      case .loopDetected(let toolName, let repeats):
        let notice = "Paused after repeating \(toolName) \(repeats) times with identical arguments."
        if activeNativeSessionID == sessionID {
          loopDetectedNotice = notice
        } else {
          sessionRuntimes[sessionID]?.loopDetectedNotice = notice
        }
        handleCascadeHalt(sessionID: sessionID)
      case .finished:
        break
      }
    }
  }

  public func upsertSubagentRun(_ record: SubagentRunRecord, sessionID: String? = nil) {
    let targetID = sessionID ?? activeNativeSessionID
    if targetID == activeNativeSessionID {
      if let idx = subagentRuns.firstIndex(where: { $0.id == record.id }) {
        subagentRuns[idx] = record
      } else {
        subagentRuns.append(record)
      }
      cloudRelayClient?.sendSnapshot()
    } else if let rt = sessionRuntimes[targetID] {
      if let idx = rt.subagentRuns.firstIndex(where: { $0.id == record.id }) {
        rt.subagentRuns[idx] = record
      } else {
        rt.subagentRuns.append(record)
      }
    }
  }

  // MARK: - Dual-Mode Mobile Remote Control (Official Cloud Relay + Local LAN)

  public func setRemoteControlMode(_ mode: RemoteControlMode) {
    let wasRunning = remoteControlStatus == .connected || remoteControlStatus == .connecting || remoteControlStatus == .reconnecting
    if wasRunning {
      stopRemoteControl()
    }
    remoteControlMode = mode
    defaults.set(mode.rawValue, forKey: "zcode.mac.remoteControlMode")
    refreshRemoteControlPairingURL()
    if wasRunning {
      startRemoteControl()
    }
  }

  public func setRemoteControlReadOnly(_ readOnly: Bool) {
    remoteControlReadOnly = readOnly
    defaults.set(readOnly, forKey: "zcode.mac.remoteControlReadOnly")
    localLANServer?.updateConfiguration(token: remoteControlToken, readOnly: readOnly)
    cloudRelayClient?.sendSnapshot()
  }

  public func setRemoteControlRelayURL(_ url: String) {
    let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
    remoteControlRelayURL = trimmed.isEmpty ? RemoteControlDefaults.cloudRelayWebSocketURL : trimmed
    defaults.set(remoteControlRelayURL, forKey: "zcode.mac.remoteControlRelayURL")
  }

  public func rotateRemoteControlToken() {
    let wasRunning = remoteControlStatus == .connected || remoteControlStatus == .connecting || remoteControlStatus == .reconnecting
    let oldSid = remoteControlDeviceSid
    let relayURL = remoteControlRelayURL

    let newToken = RemoteControlToken.generateHexToken()
    remoteControlToken = newToken
    _ = KeychainSecretStore.save(secret: newToken, account: RemoteControlDefaults.vaultTokenAccount)

    // For Cloud Relay V2, unregister old device_sid so the next start mints a fresh pairing identity.
    remoteControlDeviceSid = nil
    defaults.removeObject(forKey: "zcode.mac.remoteControlDeviceSid")
    if let oldSid, !oldSid.isEmpty, let jwt = ZCodeNativeAuthStore.loadZCodeJWT() {
      let origin = CloudRelayV2HTTPClient.deriveOrigin(from: relayURL)
      Task {
        await CloudRelayV2HTTPClient.deleteDevice(origin: origin, deviceSid: oldSid, jwt: jwt)
      }
    }

    refreshRemoteControlPairingURL()
    localLANServer?.updateConfiguration(token: newToken, readOnly: remoteControlReadOnly)
    if wasRunning {
      stopRemoteControl()
      startRemoteControl()
    }
  }

  public func copyRemoteControlPairingURL() {
    refreshRemoteControlPairingURL()
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(remoteControlPairingURL, forType: .string)
  }

  public func refreshRemoteControlPairingURL() {
    remoteControlPairingURL = RemoteControlToken.buildPairingURL(
      mode: remoteControlMode,
      token: remoteControlToken,
      deviceSid: remoteControlDeviceSid,
      deviceMid: remoteControlDeviceMid,
      deviceName: Host.current().localizedName ?? "Mac",
      appVersion: RemoteControlDefaults.appVersion,
      localPort: remoteControlLocalPort
    )
  }

  public func makeRemoteControlSnapshot() -> RemoteControlSnapshot {
    let activeTitle = tasks.first(where: { $0.id == selectedTaskID })?.title
      ?? messages.first(where: { $0.role == .user })?.text.prefix(64).description
    return RemoteControlSnapshot(
      deviceName: Host.current().localizedName ?? "Mac",
      mode: remoteControlMode,
      readOnly: remoteControlReadOnly,
      activeWorkspacePath: selectedWorkspacePath,
      activeTaskTitle: activeTitle,
      isGenerating: isGenerating,
      statusBanner: statusBanner,
      projects: projects,
      subagents: subagentRuns
    )
  }

  public func startRemoteControl() {
    stopRemoteControl()
    remoteControlError = nil
    refreshRemoteControlPairingURL()

    let snapshotProvider: @Sendable () -> RemoteControlSnapshot = { [weak self] in
      // Always snapshot on main actor safely using assumeIsolated or DispatchQueue.main.sync fallback.
      if Thread.isMainThread {
        return MainActor.assumeIsolated {
          guard let self else {
            return RemoteControlSnapshot(
              deviceName: "Mac", mode: .cloudRelay, readOnly: true,
              activeWorkspacePath: "", activeTaskTitle: nil,
              isGenerating: false, statusBanner: nil, projects: [], subagents: []
            )
          }
          return self.makeRemoteControlSnapshot()
        }
      }
      return DispatchQueue.main.sync {
        guard let self else {
          return RemoteControlSnapshot(
            deviceName: "Mac", mode: .cloudRelay, readOnly: true,
            activeWorkspacePath: "", activeTaskTitle: nil,
            isGenerating: false, statusBanner: nil, projects: [], subagents: []
          )
        }
        return self.makeRemoteControlSnapshot()
      }
    }

    let onPrompt: @Sendable (String) -> Void = { [weak self] prompt in
      Task { @MainActor [weak self] in
        guard let self, !self.remoteControlReadOnly else { return }
        self.sendPrompt(prompt)
      }
    }

    let onStatus: @Sendable (RemoteControlConnectionStatus, String?) -> Void = { [weak self] status, error in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.remoteControlStatus = status
        self.remoteControlError = error
      }
    }

    switch remoteControlMode {
    case .cloudRelay:
      let client = CloudRelayWebSocketClient(
        snapshotProvider: snapshotProvider,
        onPromptReceived: onPrompt,
        onStatusChange: onStatus,
        onRegistered: { [weak self] sid in
          Task { @MainActor [weak self] in
            guard let self else { return }
            self.remoteControlDeviceSid = sid
            self.defaults.set(sid, forKey: "zcode.mac.remoteControlDeviceSid")
            self.refreshRemoteControlPairingURL()
          }
        }
      )
      cloudRelayClient = client
      client.start(
        relayURL: remoteControlRelayURL,
        deviceMid: remoteControlDeviceMid,
        existingDeviceSid: remoteControlDeviceSid,
        deviceName: Host.current().localizedName ?? "Mac",
        appVersion: RemoteControlDefaults.appVersion,
        jwtProvider: { ZCodeNativeAuthStore.loadZCodeJWT() }
      )

    case .localLAN:
      let server = LocalLANCompanionServer(
        snapshotProvider: snapshotProvider,
        onPromptReceived: onPrompt,
        onStatusChange: onStatus
      )
      localLANServer = server
      server.start(port: remoteControlLocalPort, token: remoteControlToken, readOnly: remoteControlReadOnly)
    }
  }

  public func stopRemoteControl() {
    cloudRelayClient?.stop()
    cloudRelayClient = nil
    localLANServer?.stop()
    localLANServer = nil
    remoteControlStatus = .stopped
    remoteControlError = nil
  }

  /// Requests a user-initiated stop for a single queued or running subagent.
  public func stopSubagent(_ record: SubagentRunRecord) {
    guard record.canStop else { return }
    if let idx = subagentRuns.firstIndex(where: { $0.id == record.id }) {
      subagentRuns[idx].stopInitiator = "user"
      subagentRuns[idx].activeToolName = nil
      subagentRuns[idx].lastProgressAt = Date()
    }
    if let task = activeResumedSubagentTasks.removeValue(forKey: record.id) {
      task.cancel()
    }
    let id = record.id
    let registry = subagentCancellationRegistry
    Task {
      await registry.requestStop(id: id)
    }
  }

  /// Requests a user-initiated stop for all queued or running subagents in the active session.
  public func stopAllSubagents() {
    let active = subagentRuns.filter { $0.canStop }
    for run in active {
      stopSubagent(run)
    }
  }

  /// Resumes an interrupted or failed subagent from its persisted SQLite message history.
  public func resumeSubagent(_ record: SubagentRunRecord) {
    guard record.status.canResume else { return }
    activeResumedSubagentTasks[record.id]?.cancel()
    let runID = record.id
    let task = Task { [weak self] in
      guard let self else { return }
      defer {
        self.activeResumedSubagentTasks.removeValue(forKey: runID)
      }
      let provider = self.directProvider
      let endpointURL = self.directEndpoint
      let manualKey = self.directAPIKey
      let effort = self.reasoningEffort
      let (resolvedKey, _) = (try? await self.resolveRuntimeKey(
        provider: provider,
        manualAPIKey: manualKey,
        forceRefreshPAT: false
      )) ?? (nil, false)
      guard let apiKey = resolvedKey, !apiKey.isEmpty else {
        self.authErrorMessage = "No active credentials configured to resume subagent."
        return
      }
      let targetModel = record.model.isEmpty ? self.directModel : record.model
      let childConfig = DirectLLMConfig(
        provider: provider,
        endpointURL: endpointURL,
        model: targetModel,
        apiKey: apiKey,
        reasoningEffort: effort
      )

      var updated = record
      updated.status = .running
      updated.errorMessage = nil
      updated.stopInitiator = nil
      updated.activeToolName = nil
      updated.lastProgressAt = Date()
      self.upsertSubagentRun(updated)

      var history = self.nativeSessionStore.loadSubagentMessages(id: record.id)
      if history.isEmpty {
        history = [ChatMessage(role: .user, text: record.prompt)]
      }
      history.append(
        ChatMessage(
          role: .user,
          text: "Continue where you left off and finish the task concisely."
        )
      )
      try? self.nativeSessionStore.saveSubagent(updated, messages: history)

      let profile = NativeCapabilitiesStore.resolveSubagentProfile(named: record.subagentType)
      let childMode: AgentInteractionMode = record.isReadOnly ? .plan : self.interactionMode
      let allowedTools: Set<String>? = profile.allowedTools.map(Set.init) ?? (record.isReadOnly ? SubagentProfile.readOnlyToolNames : nil)
      var resumedText = ""
      var childTools = record.toolCalls

      do {
        let stream = NativeAgentEngine.runAgentLoop(
          config: childConfig,
          workspacePath: record.workspacePath,
          workspaceSnapshot: self.workspaceSnapshot,
          history: history,
          tokenMode: self.preferences.tokenOptimizationMode,
          interactionMode: childMode,
          maxTurns: 24,
          parentSessionID: record.parentSessionID,
          allowSubagentSpawn: false,
          extraSystemPrompt: profile.systemPrompt,
          allowedToolNames: allowedTools,
          trafficObserver: makeTrafficObserver()
        )
        for try await event in stream {
          try Task.checkCancellation()
          switch event {
          case .textDelta(let delta):
            resumedText += delta
          case .toolCallStarted(_, let name):
            updated.activeToolName = name
            updated.lastProgressAt = Date()
            self.upsertSubagentRun(updated)
          case .toolResult(let tool):
            childTools.append(tool)
            updated.toolCalls = childTools
            updated.activeToolName = nil
            updated.lastProgressAt = Date()
            self.upsertSubagentRun(updated)
          default:
            break
          }
        }
        updated.status = .completed
        updated.endedAt = Date()
        updated.lastProgressAt = Date()
        updated.activeToolName = nil
        updated.toolCalls = childTools
        let finalSummary = resumedText.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.summary = finalSummary.isEmpty ? updated.summary : finalSummary
        history.append(
          ChatMessage(
            role: .assistant,
            text: finalSummary,
            model: childConfig.model,
            toolCalls: childTools
          )
        )
        try? self.nativeSessionStore.saveSubagent(updated, messages: history)
        self.upsertSubagentRun(updated)
      } catch is CancellationError {
        updated.status = .interrupted
        updated.endedAt = Date()
        updated.lastProgressAt = Date()
        updated.activeToolName = nil
        updated.stopInitiator = "user"
        updated.errorMessage = "Stopped by user."
        try? self.nativeSessionStore.saveSubagent(updated, messages: history)
        self.upsertSubagentRun(updated)
      } catch {
        updated.status = .failed
        updated.endedAt = Date()
        updated.lastProgressAt = Date()
        updated.activeToolName = nil
        updated.errorMessage = error.localizedDescription
        try? self.nativeSessionStore.saveSubagent(updated, messages: history)
        self.upsertSubagentRun(updated)
      }
    }
    activeResumedSubagentTasks[record.id] = task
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

  private func setStatusBanner(_ status: String?, for sessionID: String) {
    if sessionID == activeNativeSessionID {
      statusBanner = status
    } else {
      sessionRuntimes[sessionID]?.statusBanner = status
    }
  }

  private func appendAssistantText(id: String, delta: String, sessionID: String? = nil) {
    let targetID = sessionID ?? activeNativeSessionID
    if targetID == activeNativeSessionID {
      guard streamingBuffer.isActive, streamingBuffer.messageID == id else { return }
      pendingTextDelta += delta
      scheduleStreamingFlush()
    } else if let rt = sessionRuntimes[targetID], rt.streamingBuffer.isActive, rt.streamingBuffer.messageID == id {
      rt.pendingTextDelta += delta
      if case .text = rt.streamingBuffer.segments.last {
        // continue existing text segment
      } else {
        rt.currentThoughtStartedAt = nil
        if !rt.streamingBuffer.text.isEmpty && !rt.streamingBuffer.text.hasSuffix("\n\n") {
          rt.streamingBuffer.text += "\n\n"
        }
      }
      rt.streamingBuffer.text += rt.pendingTextDelta
      AssistantTurnSegment.appendText(rt.pendingTextDelta, to: &rt.streamingBuffer.segments)
      rt.pendingTextDelta = ""
    }
  }

  private func appendAssistantReasoning(id: String, delta: String, sessionID: String? = nil) {
    let targetID = sessionID ?? activeNativeSessionID
    if targetID == activeNativeSessionID {
      guard streamingBuffer.isActive, streamingBuffer.messageID == id else { return }
      if currentThoughtStartedAt == nil {
        currentThoughtStartedAt = Date()
      }
      pendingReasoningDelta += delta
      scheduleStreamingFlush()
    } else if let rt = sessionRuntimes[targetID], rt.streamingBuffer.isActive, rt.streamingBuffer.messageID == id {
      if rt.currentThoughtStartedAt == nil {
        rt.currentThoughtStartedAt = Date()
      }
      let elapsed = Date().timeIntervalSince(rt.currentThoughtStartedAt ?? Date())
      rt.streamingBuffer.reasoning += delta
      AssistantTurnSegment.appendThought(delta, elapsedSeconds: elapsed, to: &rt.streamingBuffer.segments)
    }
  }

  private func scheduleStreamingFlush() {
    guard deltaFlushTask == nil else { return }
    deltaFlushTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 33_000_000) // ~30 Hz coalescing
      self?.flushStreamingDeltasNow()
    }
  }

  private func flushStreamingDeltasNow() {
    deltaFlushTask?.cancel()
    deltaFlushTask = nil
    if !pendingReasoningDelta.isEmpty {
      let elapsed = Date().timeIntervalSince(currentThoughtStartedAt ?? Date())
      streamingBuffer.reasoning += pendingReasoningDelta
      AssistantTurnSegment.appendThought(
        pendingReasoningDelta,
        elapsedSeconds: elapsed,
        to: &streamingBuffer.segments
      )
      pendingReasoningDelta = ""
    }
    if !pendingTextDelta.isEmpty {
      // Transitioning from thought/tool into text resets thought timer for any later thinking phase
      if case .text = streamingBuffer.segments.last {
        // continue existing text segment
      } else {
        currentThoughtStartedAt = nil
        if !streamingBuffer.text.isEmpty && !streamingBuffer.text.hasSuffix("\n\n") {
          streamingBuffer.text += "\n\n"
        }
      }
      streamingBuffer.text += pendingTextDelta
      AssistantTurnSegment.appendText(pendingTextDelta, to: &streamingBuffer.segments)
      pendingTextDelta = ""
    }
  }

  private func appendAssistantTool(id: String, tool: ToolCallRecord, sessionID: String? = nil) {
    let targetID = sessionID ?? activeNativeSessionID
    if targetID == activeNativeSessionID {
      guard streamingBuffer.isActive, streamingBuffer.messageID == id else { return }
      flushStreamingDeltasNow()
      currentThoughtStartedAt = nil
      streamingBuffer.toolCalls.append(tool)
      AssistantTurnSegment.appendTool(tool, to: &streamingBuffer.segments)
      contextUsage.totalRawToolBytes += tool.rawBytes
      contextUsage.totalCompactedToolBytes += tool.compactedBytes
    } else if let rt = sessionRuntimes[targetID], rt.streamingBuffer.isActive, rt.streamingBuffer.messageID == id {
      rt.currentThoughtStartedAt = nil
      rt.streamingBuffer.toolCalls.append(tool)
      AssistantTurnSegment.appendTool(tool, to: &rt.streamingBuffer.segments)
      rt.contextUsage.totalRawToolBytes += tool.rawBytes
      rt.contextUsage.totalCompactedToolBytes += tool.compactedBytes
    }
  }

  private func finishStreaming(id: String, sessionID: String? = nil, persist: Bool) {
    let targetID = sessionID ?? activeNativeSessionID
    if targetID != activeNativeSessionID {
      guard let rt = sessionRuntimes.removeValue(forKey: targetID) else {
        syncRunningSessionIDs()
        return
      }
      rt.deltaFlushTask?.cancel()
      if rt.streamingBuffer.isActive, rt.streamingBuffer.messageID == id {
        let elapsedMs = max(0, Int(Date().timeIntervalSince(rt.streamingBuffer.timestamp) * 1000))
        let finalized = ChatMessage(
          id: rt.streamingBuffer.messageID,
          role: .assistant,
          text: rt.streamingBuffer.text,
          reasoning: rt.streamingBuffer.reasoning.isEmpty ? nil : rt.streamingBuffer.reasoning,
          model: rt.streamingBuffer.model,
          toolCalls: rt.streamingBuffer.toolCalls,
          segments: rt.streamingBuffer.segments,
          durationMs: elapsedMs,
          wasInterrupted: false,
          timestamp: rt.streamingBuffer.timestamp,
          isStreaming: false
        )
        rt.messages.append(finalized)
      }
      rt.isGenerating = false
      rt.statusBanner = nil
      rt.streamTask = nil
      rt.steeringInbox = nil
      // Auto-Pilot: apply any pending cascade escalation before persisting so the session row
      // keeps the escalated tier, and arm a durable resume when the turn ended at a boundary
      // (background sessions cannot start a new turn in place — the 60s tick fires the resume).
      if let pending = pendingCascadeEscalations.removeValue(forKey: targetID) {
        rt.model = pending.model
        sessionModelOverrides[targetID] = pending.model
        rt.messages.append(
          ChatMessage(role: .system, text: "Auto-Pilot escalated the model to **`\(pending.model)`** after \(pending.reason).")
        )
      }
      if persist, let firstUser = rt.messages.first(where: { $0.role == .user }), !rt.workspacePath.isEmpty {
        let title = String(firstUser.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        try? nativeSessionStore.saveSession(
          id: rt.sessionID,
          workspacePath: rt.workspacePath,
          title: title.isEmpty ? "Untitled Session" : title,
          mode: rt.interactionMode,
          model: rt.model,
          provider: rt.provider,
          messages: rt.messages
        )
        // Refresh the finished task's own project list (it may differ from the project the user
        // is currently browsing), plus the visible one for cross-project sidebar placement.
        reloadTasksForWorkspace(rt.workspacePath)
        if !selectedWorkspacePath.isEmpty && selectedWorkspacePath != rt.workspacePath {
          reloadTasksForWorkspace(selectedWorkspacePath)
        }
        syncRunningSessionIDs()
      }
      if autoPilotEnabled, rt.turnLimitReachedTurns != nil || rt.loopDetectedNotice != nil {
        enqueueResume(
          sessionID: targetID,
          reason: .interrupted,
          nextAttemptAt: Date().addingTimeInterval(20)
        )
      }
      syncRunningSessionIDs()
      return
    }

    guard streamingBuffer.isActive, streamingBuffer.messageID == id else {
      isGenerating = false
      statusBanner = nil
      activeStreamTask = nil
      activeSteeringInbox = nil
      currentThoughtStartedAt = nil
      syncRunningSessionIDs()
      return
    }
    flushStreamingDeltasNow()
    let elapsedMs = max(0, Int(Date().timeIntervalSince(streamingBuffer.timestamp) * 1000))
    let finalized = ChatMessage(
      id: streamingBuffer.messageID,
      role: .assistant,
      text: streamingBuffer.text,
      reasoning: streamingBuffer.reasoning.isEmpty ? nil : streamingBuffer.reasoning,
      model: streamingBuffer.model,
      toolCalls: streamingBuffer.toolCalls,
      segments: streamingBuffer.segments,
      durationMs: elapsedMs,
      wasInterrupted: false,
      timestamp: streamingBuffer.timestamp,
      isStreaming: false
    )
    currentThoughtStartedAt = nil
    streamingBuffer.reset()
    messages.append(finalized)

    isGenerating = false
    statusBanner = nil
    activeStreamTask = nil
    activeSteeringInbox = nil
    syncRunningSessionIDs()
    if persist {
      persistActiveNativeSession()
      if directProvider.oauthProvider != nil && hasActiveCredentials {
        refreshCodingPlanQuota(force: true)
        scheduleDelayedQuotaRefresh(delaySeconds: 3)
      }
    }

    // Auto-Pilot & cascade: automatic continuation at the turn boundary (queued user prompts take precedence).
    if sessionPromptQueues.isEmpty(for: activeNativeSessionID) {
      handleAutomaticTurnEnd(sessionID: targetID)
    } else {
      autoPilotContinuationSessions.remove(targetID)
    }

    // Automatically dequeue the next queued prompt — but only if it belongs to the session that
    // just finished; another task's queued prompt must never be delivered into this conversation.
    if let next = sessionPromptQueues.dequeueFirst(for: activeNativeSessionID) {
      sendPrompt(next.text, attachments: next.attachments)
    }
  }

  private func persistActiveNativeSession() {
    let workspace = effectiveConversationWorkspacePath
    guard !workspace.isEmpty,
      let firstUser = messages.first(where: { $0.role == .user })
    else { return }
    let title = String(firstUser.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
    let snapshotMessages = messages
    let sessionID = activeNativeSessionID
    let mode = interactionMode.rawValue
    // Session-scoped model (cascade tier / explicit pick) wins over the global default so
    // relaunch and Auto-Pilot resume keep the escalated model.
    let model = sessionModelOverrides[sessionID] ?? directModel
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
