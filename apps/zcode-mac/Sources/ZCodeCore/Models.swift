import Foundation

public enum TokenOptimizationMode: String, Codable, Sendable, CaseIterable, Identifiable {
  case standard
  case saver

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .standard: return "Standard"
    case .saver: return "Token Saver"
    }
  }
}

public enum ToolSearchMode: String, Codable, Sendable, CaseIterable, Identifiable {
  case off
  case auto
  case local

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .off: return "Off"
    case .auto: return "Auto"
    case .local: return "Local"
    }
  }
}

public enum AgentInteractionMode: String, Codable, Sendable, CaseIterable, Identifiable {
  case plan
  case askBeforeChanges
  case autonomous
  case fullAccess

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .plan: return "Plan mode"
    case .askBeforeChanges: return "Ask before changes"
    case .autonomous: return "Autonomous mode"
    case .fullAccess: return "Full access"
    }
  }

  public var subtitle: String {
    switch self {
    case .plan: return "Plan before editing."
    case .askBeforeChanges: return "Ask before file changes."
    case .autonomous: return "Ask when there's risk"
    case .fullAccess: return "Run with fewer confirmations."
    }
  }

  public var symbolName: String {
    switch self {
    case .plan: return "lightbulb"
    case .askBeforeChanges: return "hand.raised"
    case .autonomous: return "checkmark.shield"
    case .fullAccess: return "exclamationmark.shield"
    }
  }

  public var isElevatedAccess: Bool {
    self == .fullAccess
  }

  /// ZCode CLI `--mode` value (4.2.x vocabulary) equivalent to this interaction mode.
  /// The CLI runs headless `--prompt` requests as `yolo` unless told otherwise, so the bridge must always pass this.
  public var cliPermissionMode: String {
    switch self {
    case .plan: return "plan"
    case .askBeforeChanges: return "build"
    case .autonomous: return "guarded"
    case .fullAccess: return "yolo"
    }
  }

  public var allowsFileMutations: Bool {
    self != .plan
  }

  public var capabilitySummary: String {
    switch self {
    case .plan:
      return "Read-only exploration & safe shell inspection; present a clear implementation plan before any edits"
    case .askBeforeChanges:
      return "Read-only tools run automatically; file edits, writes, and shell mutations require user approval"
    case .autonomous:
      return "Workspace edits and safe dev commands run automatically; risky operations require user approval"
    case .fullAccess:
      return "Full workspace tools and shell commands run with minimal confirmations (catastrophic commands remain blocked)"
    }
  }

  /// Decodes ZCode Mac's **own** stored raw values, including the legacy `"build"` (= autonomous) / `"ask"`
  /// values written by older ZCode Mac builds. This is not ZCode's CLI vocabulary, whose `build` means
  /// "pauses for approval before changes" — see `fromZCodeMode(_:)`.
  public static func fromStoredRawValue(_ raw: String) -> AgentInteractionMode? {
    if let exact = AgentInteractionMode(rawValue: raw) {
      return exact
    }
    switch raw {
    case "build": return .autonomous
    case "ask": return .askBeforeChanges
    default: return nil
    }
  }

  /// Maps ZCode 4.2.x CLI permission modes (`build`, `edit`, `plan`, `yolo`, `guarded`) onto ZCode Mac's
  /// interaction modes. Anything unrecognized falls back to the conservative `.askBeforeChanges`.
  public static func fromZCodeMode(_ raw: String) -> AgentInteractionMode {
    switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "plan": return .plan
    case "yolo": return .fullAccess
    case "edit", "guarded": return .autonomous
    default: return .askBeforeChanges
    }
  }

  /// Label for a task's stored `mode`. ZCode-indexed tasks hold the CLI vocabulary (annotated with the
  /// upstream value when it differs), native tasks hold ZCode Mac's own raw value.
  public static func displayLabel(forTaskMode raw: String, source: TaskSource) -> String {
    switch source {
    case .zcodeIndex:
      let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let equivalent = fromZCodeMode(normalized)
      return normalized == equivalent.rawValue ? equivalent.displayName : "\(equivalent.displayName) · ZCode `\(raw)`"
    case .native:
      return fromStoredRawValue(raw)?.displayName ?? raw
    }
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let raw = try container.decode(String.self)
    self = Self.fromStoredRawValue(raw) ?? .autonomous
  }
}

public enum ToolRiskLevel: Sendable, Equatable {
  case readOnly
  case workspaceMutation
  case risky(reason: String)
  case blocked(reason: String)
}

public struct ToolApprovalRequest: Identifiable, Sendable, Equatable {
  public let id: String
  public let toolName: String
  public let summary: String
  public let detail: String
  public let riskReason: String

  public init(id: String, toolName: String, summary: String, detail: String, riskReason: String) {
    self.id = id
    self.toolName = toolName
    self.summary = summary
    self.detail = detail
    self.riskReason = riskReason
  }
}

public enum ToolApprovalDecision: Sendable, Equatable {
  case allowOnce
  case allowForSession
  case deny(reason: String? = nil)
}

public enum ExecutionEngineMode: String, Codable, Sendable, CaseIterable, Identifiable {
  case nativeSwiftDirect
  case zcodeCLI

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .nativeSwiftDirect: return "Pure Swift Agent (Zero Node)"
    case .zcodeCLI: return "ZCode CLI Bridge (Optional)"
    }
  }
}

public enum LLMWireProtocol: String, Codable, Sendable {
  case anthropicMessages
  case openAIChatCompletions
}

public enum ReasoningEffort: String, Codable, Sendable, CaseIterable, Identifiable {
  case off
  case low
  case medium
  case high
  case max

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .off: return "Off"
    case .low: return "Low"
    case .medium: return "Medium"
    case .high: return "High"
    case .max: return "Max"
    }
  }

  /// Anthropic extended-thinking token budget (nil when `.off`).
  public var anthropicBudgetTokens: Int? {
    switch self {
    case .off: return nil
    case .low: return 2_048
    case .medium: return 6_144
    case .high: return 12_288
    case .max: return 24_576
    }
  }

  /// OpenAI `reasoning_effort` value (nil when `.off`).
  public var openAIReasoningEffort: String? {
    switch self {
    case .off: return nil
    case .low: return "low"
    case .medium: return "medium"
    case .high, .max: return "high"
    }
  }
}

public struct PromptAttachment: Identifiable, Hashable, Sendable {
  public let id: String
  public let url: URL
  public let displayName: String
  public let isImage: Bool
  public let mimeType: String
  public let byteCount: Int

  public init(
    id: String = UUID().uuidString,
    url: URL,
    displayName: String? = nil,
    isImage: Bool? = nil,
    mimeType: String? = nil,
    byteCount: Int? = nil
  ) {
    self.id = id
    self.url = url
    self.displayName = displayName ?? url.lastPathComponent
    let ext = url.pathExtension.lowercased()
    let detectedImage = ["png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "tif", "tiff", "bmp"].contains(ext)
    self.isImage = isImage ?? detectedImage
    if let mimeType {
      self.mimeType = mimeType
    } else {
      switch ext {
      case "png": self.mimeType = "image/png"
      case "jpg", "jpeg": self.mimeType = "image/jpeg"
      case "webp": self.mimeType = "image/webp"
      case "gif": self.mimeType = "image/gif"
      case "heic": self.mimeType = "image/heic"
      case "heif": self.mimeType = "image/heif"
      case "tif", "tiff": self.mimeType = "image/tiff"
      case "bmp": self.mimeType = "image/bmp"
      case "pdf": self.mimeType = "application/pdf"
      default: self.mimeType = "text/plain"
      }
    }
    if let byteCount {
      self.byteCount = byteCount
    } else {
      let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
      self.byteCount = (attrs?[.size] as? NSNumber)?.intValue ?? 0
    }
  }
}

public struct AttachedImagePayload: Sendable, Equatable {
  public let mimeType: String
  public let base64Data: String

  public init(mimeType: String, base64Data: String) {
    self.mimeType = mimeType
    self.base64Data = base64Data
  }
}

public struct QueuedPrompt: Identifiable, Hashable, Sendable {
  public let id: String
  public let text: String
  public let attachments: [PromptAttachment]
  public let createdAt: Date

  public init(
    id: String = UUID().uuidString,
    text: String,
    attachments: [PromptAttachment] = [],
    createdAt: Date = Date()
  ) {
    self.id = id
    self.text = text
    self.attachments = attachments
    self.createdAt = createdAt
  }
}

public struct CodingPlanQuotaBucket: Sendable, Equatable, Identifiable {
  public let id: String
  public let title: String
  public let remainingPercentage: Double
  public let nextResetTime: Date?

  public init(
    id: String,
    title: String,
    remainingPercentage: Double,
    nextResetTime: Date? = nil
  ) {
    self.id = id
    self.title = title
    self.remainingPercentage = max(0, min(100, remainingPercentage))
    self.nextResetTime = nextResetTime
  }
}

public struct CodingPlanQuotaSnapshot: Sendable, Equatable {
  public let planLevel: String?
  public let scopeLabel: String?
  public let fiveHours: CodingPlanQuotaBucket?
  public let weekly: CodingPlanQuotaBucket?
  public let mcp: CodingPlanQuotaBucket?
  public let diagnosticSummary: String?
  public let fetchedAt: Date

  public init(
    planLevel: String? = nil,
    scopeLabel: String? = nil,
    fiveHours: CodingPlanQuotaBucket? = nil,
    weekly: CodingPlanQuotaBucket? = nil,
    mcp: CodingPlanQuotaBucket? = nil,
    diagnosticSummary: String? = nil,
    fetchedAt: Date = Date()
  ) {
    self.planLevel = planLevel
    self.scopeLabel = scopeLabel
    self.fiveHours = fiveHours
    self.weekly = weekly
    self.mcp = mcp
    self.diagnosticSummary = diagnosticSummary
    self.fetchedAt = fetchedAt
  }

  public var hasAnyBucket: Bool {
    fiveHours != nil || weekly != nil || mcp != nil
  }

  public var minimumRemainingRatio: Double {
    let values = [fiveHours, weekly, mcp].compactMap { $0?.remainingPercentage }
    guard let lowest = values.min() else { return 1.0 }
    return max(0, min(1, lowest / 100.0))
  }

  /// The reset Auto-Pilot should wait for after a quota 429: the weekly bucket wins
  /// when it is the exhausted one (possibly days away), otherwise the 5-hour bucket,
  /// falling back to a blind +5h guess when no reset timestamp is known.
  public func autoPilotExhaustedBucketReset(
    now: Date = Date(),
    fiveHourFallback: TimeInterval = 5 * 3600
  ) -> (resetAt: Date, reason: ResumeReason) {
    let weeklyExhausted = weekly.map { $0.remainingPercentage <= 1 } ?? false
    if weeklyExhausted, let next = weekly?.nextResetTime, next > now {
      return (next, .quotaWeekly)
    }
    if let next = fiveHours?.nextResetTime, next > now {
      return (next, .quota5h)
    }
    if weeklyExhausted, let next = weekly?.nextResetTime {
      return (next, .quotaWeekly)
    }
    return (now.addingTimeInterval(fiveHourFallback), .quota5h)
  }
}

public enum ZCodeOAuthProvider: String, Codable, Sendable, CaseIterable, Identifiable {
  case zai
  case bigmodel

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .zai: return "Z.AI Coding Plan"
    case .bigmodel: return "BigModel Coding Plan"
    }
  }

  public var apiOrigin: String {
    switch self {
    case .zai: return "https://api.z.ai"
    case .bigmodel: return "https://open.bigmodel.cn"
    }
  }

  public var correspondingProvider: DirectProviderKind {
    switch self {
    case .zai: return .zaiCodingPlan
    case .bigmodel: return .bigmodelCodingPlan
    }
  }
}

public struct ZCodeOAuthAccount: Codable, Sendable, Equatable {
  public var provider: ZCodeOAuthProvider
  public var userID: String
  public var name: String?
  public var email: String?
  public var avatar: String?
  public var signedInAt: Date

  public init(
    provider: ZCodeOAuthProvider,
    userID: String,
    name: String? = nil,
    email: String? = nil,
    avatar: String? = nil,
    signedInAt: Date = Date()
  ) {
    self.provider = provider
    self.userID = userID
    self.name = name
    self.email = email
    self.avatar = avatar
    self.signedInAt = signedInAt
  }

  public var displayLabel: String {
    if let name, !name.isEmpty { return name }
    if let email, !email.isEmpty { return email }
    return userID
  }
}

/// Coding Plan project key location that ZCode 4.2.x resolves once at login and persists in
/// `~/.zcode/v2/credentials.json` as `project-key-location:v2:<urlencoded JSON>` (value `{"organizationId","projectId","apiKeyId"}`).
/// Non-secret identifiers only.
public struct CodingPlanKeyLocation: Codable, Sendable, Equatable {
  public let organizationID: String
  public let projectID: String
  public let apiKeyID: String
  /// Account the location was resolved for; a location bound to another account is never reused.
  public var accountID: String?

  public init(organizationID: String, projectID: String, apiKeyID: String, accountID: String? = nil) {
    self.organizationID = organizationID
    self.projectID = projectID
    self.apiKeyID = apiKeyID
    self.accountID = accountID
  }

  public init?(jsonObject: [String: Any]) {
    guard let organizationID = jsonObject["organizationId"] as? String, !organizationID.isEmpty,
      let projectID = jsonObject["projectId"] as? String, !projectID.isEmpty,
      let apiKeyID = jsonObject["apiKeyId"] as? String, !apiKeyID.isEmpty
    else {
      return nil
    }
    self.init(organizationID: organizationID, projectID: projectID, apiKeyID: apiKeyID)
  }

  public var isValid: Bool {
    !organizationID.isEmpty && !projectID.isEmpty && !apiKeyID.isEmpty
  }
}

public enum DirectProviderKind: String, Codable, Sendable, CaseIterable, Identifiable {
  case zaiCodingPlan
  case bigmodelCodingPlan
  case anthropic
  case openAICompatible

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .zaiCodingPlan: return "Z.AI Coding Plan"
    case .bigmodelCodingPlan: return "BigModel Coding Plan"
    case .anthropic: return "Anthropic Messages API"
    case .openAICompatible: return "OpenAI / Compatible API"
    }
  }

  public var wireProtocol: LLMWireProtocol {
    switch self {
    case .zaiCodingPlan, .bigmodelCodingPlan, .anthropic:
      return .anthropicMessages
    case .openAICompatible:
      return .openAIChatCompletions
    }
  }

  public var oauthProvider: ZCodeOAuthProvider? {
    switch self {
    case .zaiCodingPlan: return .zai
    case .bigmodelCodingPlan: return .bigmodel
    case .anthropic, .openAICompatible: return nil
    }
  }

  public var defaultEndpoint: String {
    switch self {
    case .zaiCodingPlan: return "https://api.z.ai/api/anthropic/v1/messages"
    case .bigmodelCodingPlan: return "https://open.bigmodel.cn/api/anthropic/v1/messages"
    case .anthropic: return "https://api.anthropic.com/v1/messages"
    case .openAICompatible: return "https://api.openai.com/v1/chat/completions"
    }
  }

  public var defaultModel: String {
    switch self {
    case .zaiCodingPlan, .bigmodelCodingPlan: return "GLM-5.4"
    case .anthropic: return "claude-sonnet-4-20250514"
    case .openAICompatible: return "gpt-4.1"
    }
  }

  public var suggestedModels: [String] {
    switch self {
    case .zaiCodingPlan, .bigmodelCodingPlan:
      // Matches 4.2.0 canonical top-3 executable GLM models (older IDs remain reachable via /model <id>).
      return ["GLM-5.4", "GLM-5.3", "GLM-5.3-Flash"]
    case .anthropic:
      return ["claude-sonnet-4-20250514", "claude-opus-4-20250514", "claude-3-7-sonnet-latest"]
    case .openAICompatible:
      return ["gpt-4.1", "gpt-4.1-mini", "o4-mini", "GLM-5.4"]
    }
  }

  public var envAPIKeyNames: [String] {
    switch self {
    case .zaiCodingPlan: return ["ZAI_API_KEY", "ZHIPU_API_KEY"]
    case .bigmodelCodingPlan: return ["BIGMODEL_API_KEY", "ZHIPU_API_KEY"]
    case .anthropic: return ["ANTHROPIC_API_KEY"]
    case .openAICompatible: return ["OPENAI_API_KEY", "OPENROUTER_API_KEY"]
    }
  }

  public static func contextWindow(forModel model: String) -> Int {
    let lower = model.lowercased()
    if lower.contains("gpt-4.1") { return 1_000_000 }
    if lower.contains("gemini") { return 1_000_000 }
    if lower.contains("glm-4") && !lower.contains("4.5") && !lower.contains("4.6") && !lower.contains("4.7") {
      return 128_000
    }
    return 200_000
  }
}

public struct ZCodeAppPreferences: Sendable, Equatable {
  public var tokenOptimizationMode: TokenOptimizationMode
  public var toolSearchMode: ToolSearchMode
  public var recentProjects: [String]
  public var lastActiveWorkspace: String?

  public init(
    tokenOptimizationMode: TokenOptimizationMode = .standard,
    toolSearchMode: ToolSearchMode = .off,
    recentProjects: [String] = [],
    lastActiveWorkspace: String? = nil
  ) {
    self.tokenOptimizationMode = tokenOptimizationMode
    self.toolSearchMode = toolSearchMode
    self.recentProjects = recentProjects
    self.lastActiveWorkspace = lastActiveWorkspace
  }
}

public struct WorkspaceProject: Identifiable, Hashable, Sendable {
  public let id: String
  public let name: String
  public let rootPath: String
  public let pinned: Bool

  public init(id: String, name: String, rootPath: String, pinned: Bool = false) {
    self.id = id
    self.name = name
    self.rootPath = rootPath
    self.pinned = pinned
  }
}

public enum TaskSource: String, Codable, Hashable, Sendable {
  case native
  case zcodeIndex
}

public struct TaskRecord: Identifiable, Hashable, Sendable {
  public let id: String
  public let workspacePath: String
  public let title: String
  public let status: String
  public let mode: String
  public let model: String?
  public let provider: String?
  public let pinned: Bool
  public let archived: Bool
  public let updatedAt: Date
  public let source: TaskSource

  public init(
    id: String,
    workspacePath: String,
    title: String,
    status: String,
    mode: String,
    model: String?,
    provider: String?,
    pinned: Bool,
    archived: Bool,
    updatedAt: Date,
    source: TaskSource = .zcodeIndex
  ) {
    self.id = id
    self.workspacePath = workspacePath
    self.title = title
    self.status = status
    self.mode = mode
    self.model = model
    self.provider = provider
    self.pinned = pinned
    self.archived = archived
    self.updatedAt = updatedAt
    self.source = source
  }
}

public struct ToolCallRequest: Codable, Hashable, Sendable, Identifiable {
  public let id: String
  public let name: String
  public let argumentsJSON: String

  public init(id: String, name: String, argumentsJSON: String) {
    self.id = id
    self.name = name
    self.argumentsJSON = argumentsJSON
  }

  public var parsedArguments: [String: Any] {
    guard let data = argumentsJSON.data(using: .utf8),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      return [:]
    }
    return obj
  }
}

public struct ToolCallRecord: Identifiable, Codable, Hashable, Sendable {
  public let id: String
  public let toolName: String
  public let summary: String
  public let rawOutput: String
  public let compactedOutput: String
  public let exitCode: Int32?
  public let durationMs: Int
  public let createdAt: Date

  public var rawBytes: Int { rawOutput.utf8.count }
  public var compactedBytes: Int { compactedOutput.utf8.count }
  public var bytesSaved: Int { max(0, rawBytes - compactedBytes) }

  public init(
    id: String = UUID().uuidString,
    toolName: String,
    summary: String,
    rawOutput: String,
    compactedOutput: String,
    exitCode: Int32? = nil,
    durationMs: Int = 0,
    createdAt: Date = Date()
  ) {
    self.id = id
    self.toolName = toolName
    self.summary = summary
    self.rawOutput = rawOutput
    self.compactedOutput = compactedOutput
    self.exitCode = exitCode
    self.durationMs = durationMs
    self.createdAt = createdAt
  }
}

public enum ChatRole: String, Codable, Sendable {
  case user
  case assistant
  case system
}

/// Configurable maximum tool-calling steps per turn (0 = unlimited).
public enum AgentStepLimit: Int, Codable, Sendable, CaseIterable, Identifiable {
  case steps32 = 32
  case steps64 = 64
  case steps100 = 100
  case steps200 = 200
  case unlimited = 0

  public var id: Int { rawValue }

  public var displayName: String {
    switch self {
    case .steps32: return "32 steps"
    case .steps64: return "64 steps (Default)"
    case .steps100: return "100 steps"
    case .steps200: return "200 steps"
    case .unlimited: return "Unlimited"
    }
  }

  public var maxTurnsValue: Int? {
    self == .unlimited ? nil : rawValue
  }
}

/// Formats turn and reasoning durations matching upstream ZCode's `workDuration.ts` conventions.
public enum WorkDurationFormatter {
  /// Completed turn duration: rounded to nearest second (min 1s), non-zero d/h/m/s, at most 2 parts (e.g. `1m 55s`, `12s`, `1h 3m`).
  public static func formatCompleted(durationMs: Int) -> String {
    let totalSeconds = max(1, Int((Double(max(0, durationMs)) / 1000.0).rounded()))
    let days = totalSeconds / 86_400
    let hours = (totalSeconds % 86_400) / 3_600
    let minutes = (totalSeconds % 3_600) / 60
    let seconds = totalSeconds % 60
    var parts: [String] = []
    if days > 0 { parts.append("\(days)d") }
    if hours > 0 { parts.append("\(hours)h") }
    if minutes > 0 { parts.append("\(minutes)m") }
    if seconds > 0 || parts.isEmpty { parts.append("\(seconds)s") }
    return parts.prefix(2).joined(separator: " ")
  }

  /// Running turn duration: floor seconds, no decimals (e.g. `0s`, `14s`, `1m 5s`).
  public static func formatRunning(durationMs: Int) -> String {
    let totalSeconds = max(0, durationMs / 1000)
    let hours = totalSeconds / 3_600
    let minutes = (totalSeconds % 3_600) / 60
    let seconds = totalSeconds % 60
    var parts: [String] = []
    if hours > 0 { parts.append("\(hours)h") }
    if hours > 0 || minutes > 0 { parts.append("\(minutes)m") }
    parts.append("\(seconds)s")
    return parts.joined(separator: " ")
  }

  /// Reasoning block duration: `"a few seconds"` under 3s, else `"{N} seconds"` (e.g. `"5 seconds"`).
  public static func formatThought(durationSeconds: Double) -> String {
    let rounded = Int(durationSeconds.rounded())
    if rounded < 3 {
      return "a few seconds"
    }
    return "\(rounded) seconds"
  }
}

/// Groups consecutive tool calls in a chronological turn into scannable summary rows.
public enum ToolSummaryCategory: String, Codable, Hashable, Sendable {
  case run
  case explore
  case change
  case subagent
  case other

  public static func category(forToolName name: String) -> ToolSummaryCategory {
    switch name {
    case "Bash": return .run
    case "Read", "Outline", "Glob", "Grep": return .explore
    case "Edit", "Write": return .change
    case "Agent": return .subagent
    default: return .other
    }
  }

  public var symbolName: String {
    switch self {
    case .run: return "terminal"
    case .explore: return "doc.text.magnifyingglass"
    case .change: return "pencil.line"
    case .subagent: return "cpu"
    case .other: return "wrench"
    }
  }

  public func completedLabel(count: Int) -> String {
    switch self {
    case .run: return count == 1 ? "Ran 1 command" : "Ran \(count) commands"
    case .explore: return count == 1 ? "Explored 1 item" : "Explored \(count) items"
    case .change: return count == 1 ? "Changed 1 file" : "Changed \(count) files"
    case .subagent: return count == 1 ? "Ran 1 subagent" : "Ran \(count) subagents"
    case .other: return count == 1 ? "Ran 1 tool" : "Ran \(count) tools"
    }
  }
}

// MARK: - Native Concurrent Subagent Types

public enum SubagentStatus: String, Codable, Sendable, Equatable {
  case queued
  case running
  case completed
  case failed
  case interrupted

  public var isTerminal: Bool {
    self == .completed || self == .failed || self == .interrupted
  }

  public var canResume: Bool {
    self == .failed || self == .interrupted
  }

  public var displayName: String {
    switch self {
    case .queued: return "Queued"
    case .running: return "Running"
    case .completed: return "Completed"
    case .failed: return "Failed"
    case .interrupted: return "Interrupted"
    }
  }
}

public struct SubagentProfile: Identifiable, Codable, Hashable, Sendable {
  public let name: String
  public let description: String
  public let systemPrompt: String
  public let model: String?
  public let allowedTools: [String]?
  public let sourcePath: String?

  public var id: String { name.lowercased() }

  public static let readOnlyToolNames: Set<String> = ["Read", "Outline", "Glob", "Grep", "TodoWrite", "TodoRead", "Skill"]

  public var isReadOnly: Bool {
    if let tools = allowedTools, !tools.isEmpty {
      return tools.allSatisfy { Self.readOnlyToolNames.contains($0) }
    }
    let lower = name.lowercased()
    return lower == "explore" || lower == "code search" || lower == "research"
  }

  public init(
    name: String,
    description: String,
    systemPrompt: String,
    model: String? = nil,
    allowedTools: [String]? = nil,
    sourcePath: String? = nil
  ) {
    self.name = name
    self.description = description
    self.systemPrompt = systemPrompt
    self.model = model
    self.allowedTools = allowedTools
    self.sourcePath = sourcePath
  }

  public static let builtInProfiles: [SubagentProfile] = [
    SubagentProfile(
      name: "Explore",
      description: "Fast read-only codebase exploration and search.",
      systemPrompt: "You are a read-only Explore subagent. Use Outline, Glob, Grep, and targeted Read slices to answer the prompt accurately and concisely with exact file paths and line numbers.",
      allowedTools: ["Read", "Outline", "Glob", "Grep"]
    ),
    SubagentProfile(
      name: "Code Search",
      description: "Read-only symbol and usage search across the repository.",
      systemPrompt: "You are a read-only Code Search subagent. Locate definitions, call sites, and patterns using Grep, Glob, Outline, and Read. Report concise findings with file paths and line numbers.",
      allowedTools: ["Read", "Outline", "Glob", "Grep"]
    ),
    SubagentProfile(
      name: "general-purpose",
      description: "General coding and research subagent with workspace tools.",
      systemPrompt: "You are a focused subagent working on a delegated subtask for a parent agent. Complete the assigned task thoroughly and return a concise summary of findings or changes made.",
      allowedTools: nil
    ),
  ]
}

public struct SubagentRunRecord: Identifiable, Codable, Hashable, Sendable {
  public let id: String
  public let parentSessionID: String
  public let workspacePath: String
  public let subagentType: String
  public let title: String
  public let prompt: String
  public let model: String
  public var status: SubagentStatus
  public var summary: String?
  public var errorMessage: String?
  public let isReadOnly: Bool
  public let startedAt: Date
  public var endedAt: Date?
  public var toolCalls: [ToolCallRecord]
  public var activeToolName: String?
  public var lastProgressAt: Date?
  public var stopInitiator: String?

  public var canStop: Bool {
    status == .queued || status == .running
  }

  public init(
    id: String = "subagent_\(UUID().uuidString)",
    parentSessionID: String,
    workspacePath: String,
    subagentType: String,
    title: String,
    prompt: String,
    model: String,
    status: SubagentStatus = .queued,
    summary: String? = nil,
    errorMessage: String? = nil,
    isReadOnly: Bool = true,
    startedAt: Date = Date(),
    endedAt: Date? = nil,
    toolCalls: [ToolCallRecord] = [],
    activeToolName: String? = nil,
    lastProgressAt: Date? = nil,
    stopInitiator: String? = nil
  ) {
    self.id = id
    self.parentSessionID = parentSessionID
    self.workspacePath = workspacePath
    self.subagentType = subagentType
    self.title = title
    self.prompt = prompt
    self.model = model
    self.status = status
    self.summary = summary
    self.errorMessage = errorMessage
    self.isReadOnly = isReadOnly
    self.startedAt = startedAt
    self.endedAt = endedAt
    self.toolCalls = toolCalls
    self.activeToolName = activeToolName
    self.lastProgressAt = lastProgressAt
    self.stopInitiator = stopInitiator
  }
}

/// Chronological, interleaved element inside an assistant turn (thinking, narration, or grouped tool completions).
public enum AssistantTurnSegment: Identifiable, Codable, Hashable, Sendable {
  case thought(id: String, text: String, durationSeconds: Double)
  case text(id: String, content: String)
  case toolGroup(id: String, category: ToolSummaryCategory, tools: [ToolCallRecord])

  public var id: String {
    switch self {
    case .thought(let id, _, _),
      .text(let id, _),
      .toolGroup(let id, _, _):
      return id
    }
  }

  public static func appendThought(
    _ delta: String,
    elapsedSeconds: Double,
    to segments: inout [AssistantTurnSegment]
  ) {
    guard !delta.isEmpty else { return }
    if case .thought(let id, let existing, _) = segments.last {
      segments[segments.count - 1] = .thought(
        id: id,
        text: existing + delta,
        durationSeconds: max(0, elapsedSeconds)
      )
    } else {
      segments.append(
        .thought(id: UUID().uuidString, text: delta, durationSeconds: max(0, elapsedSeconds))
      )
    }
  }

  public static func appendText(
    _ delta: String,
    to segments: inout [AssistantTurnSegment]
  ) {
    guard !delta.isEmpty else { return }
    if case .text(let id, let existing) = segments.last {
      segments[segments.count - 1] = .text(id: id, content: existing + delta)
    } else {
      let trimmedLead = delta.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmedLead.isEmpty else { return }
      segments.append(.text(id: UUID().uuidString, content: delta))
    }
  }

  public static func appendTool(
    _ tool: ToolCallRecord,
    to segments: inout [AssistantTurnSegment]
  ) {
    let cat = ToolSummaryCategory.category(forToolName: tool.toolName)
    if case .toolGroup(let id, let existingCat, var existingTools) = segments.last,
      existingCat == cat
    {
      existingTools.append(tool)
      segments[segments.count - 1] = .toolGroup(id: id, category: cat, tools: existingTools)
    } else {
      segments.append(.toolGroup(id: UUID().uuidString, category: cat, tools: [tool]))
    }
  }

  /// Splits ordered segments into collapsible intermediate work trace and the final answer text.
  /// Collapsing "Worked for X" hides `trace` while always keeping `finalText` visible below.
  public static func splitTraceAndFinalAnswer(
    _ segments: [AssistantTurnSegment]
  ) -> (trace: [AssistantTurnSegment], finalText: String?) {
    guard !segments.isEmpty else { return ([], nil) }
    let hasWorkSteps = segments.contains { seg in
      switch seg {
      case .thought, .toolGroup: return true
      case .text: return false
      }
    }
    if !hasWorkSteps {
      let combined = segments.compactMap { seg -> String? in
        if case .text(_, let content) = seg { return content }
        return nil
      }.joined(separator: "\n\n")
      return ([], combined.isEmpty ? nil : combined)
    }
    if let lastTextIndex = segments.lastIndex(where: { seg in
      if case .text(_, let content) = seg {
        return !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      }
      return false
    }), case .text(_, let lastText) = segments[lastTextIndex] {
      var trace = segments
      trace.remove(at: lastTextIndex)
      return (trace, lastText)
    }
    return (segments, nil)
  }
}

/// File attachment ZCode 4.2.x stores as a `file` part on a user message (`url`, `mime`, `filename`,
/// `source.path`). `url` is a `zcode-artifact://…` reference when ZCode copied the file into its artifact store.
public struct ChatAttachment: Codable, Hashable, Sendable, Identifiable {
  public var id: String { "\(fileName)|\(filePath ?? remoteURL ?? "")" }
  public let fileName: String
  public let mimeType: String?
  /// Original local path when the file was attached from disk; it may no longer exist.
  public let filePath: String?
  /// Raw `url` from the part (local path, `zcode-artifact://…`, or remote URL).
  public let remoteURL: String?

  public init(fileName: String, mimeType: String?, filePath: String? = nil, remoteURL: String? = nil) {
    self.fileName = fileName
    self.mimeType = mimeType
    self.filePath = filePath
    self.remoteURL = remoteURL
  }

  public var isImage: Bool {
    (mimeType ?? "").lowercased().hasPrefix("image/")
  }

  init?(filePart part: [String: Any]) {
    let source = part["source"] as? [String: Any]
    let sourcePath = (source?["type"] as? String) == "file" ? source?["path"] as? String : nil
    let url = part["url"] as? String
    let name = ((part["filename"] as? String).flatMap { $0.isEmpty ? nil : $0 })
      ?? sourcePath.map { ($0 as NSString).lastPathComponent }
      ?? url.map { ($0 as NSString).lastPathComponent }
    guard let name, !name.isEmpty else { return nil }
    self.init(
      fileName: name,
      mimeType: part["mime"] as? String,
      filePath: sourcePath.flatMap { $0.isEmpty ? nil : $0 },
      remoteURL: url.flatMap { $0.isEmpty ? nil : $0 }
    )
  }

  /// Compact note appended to replayed user text so the model knows which files the user attached.
  public static func wireNote(for attachments: [ChatAttachment]) -> String? {
    let names = attachments.map(\.fileName).filter { !$0.isEmpty }
    guard !names.isEmpty else { return nil }
    return "[Attachments: \(names.joined(separator: ", "))]"
  }
}

public struct ChatMessage: Identifiable, Codable, Hashable, Sendable {
  public let id: String
  public let role: ChatRole
  public var text: String
  public var reasoning: String?
  public var model: String?
  public var toolCalls: [ToolCallRecord]
  public var segments: [AssistantTurnSegment]
  public var durationMs: Int?
  public var wasInterrupted: Bool
  public let timestamp: Date
  public var isStreaming: Bool
  public var compactedPlaceholder: Bool
  public var attachments: [ChatAttachment]

  public init(
    id: String = UUID().uuidString,
    role: ChatRole,
    text: String,
    reasoning: String? = nil,
    model: String? = nil,
    toolCalls: [ToolCallRecord] = [],
    segments: [AssistantTurnSegment] = [],
    durationMs: Int? = nil,
    wasInterrupted: Bool = false,
    timestamp: Date = Date(),
    isStreaming: Bool = false,
    compactedPlaceholder: Bool = false,
    attachments: [ChatAttachment] = []
  ) {
    self.id = id
    self.role = role
    self.text = text
    self.reasoning = reasoning
    self.model = model
    self.toolCalls = toolCalls
    self.segments = segments
    self.durationMs = durationMs
    self.wasInterrupted = wasInterrupted
    self.timestamp = timestamp
    self.isStreaming = isStreaming
    self.compactedPlaceholder = compactedPlaceholder
    self.attachments = attachments
  }

  /// Backwards-compatible decoding for sessions saved before `segments`/`durationMs`/`wasInterrupted`/`attachments` existed.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    role = try container.decode(ChatRole.self, forKey: .role)
    text = try container.decode(String.self, forKey: .text)
    reasoning = try container.decodeIfPresent(String.self, forKey: .reasoning)
    model = try container.decodeIfPresent(String.self, forKey: .model)
    toolCalls = try container.decodeIfPresent([ToolCallRecord].self, forKey: .toolCalls) ?? []
    segments = try container.decodeIfPresent([AssistantTurnSegment].self, forKey: .segments) ?? []
    durationMs = try container.decodeIfPresent(Int.self, forKey: .durationMs)
    wasInterrupted = try container.decodeIfPresent(Bool.self, forKey: .wasInterrupted) ?? false
    timestamp = try container.decode(Date.self, forKey: .timestamp)
    isStreaming = try container.decodeIfPresent(Bool.self, forKey: .isStreaming) ?? false
    compactedPlaceholder = try container.decodeIfPresent(Bool.self, forKey: .compactedPlaceholder) ?? false
    attachments = try container.decodeIfPresent([ChatAttachment].self, forKey: .attachments) ?? []
  }

  /// Ordered chronological segments (falls back to synthesizing segments from legacy flat fields).
  public var effectiveSegments: [AssistantTurnSegment] {
    if !segments.isEmpty {
      return segments
    }
    var synthesized: [AssistantTurnSegment] = []
    if let reasoning, !reasoning.isEmpty {
      synthesized.append(.thought(id: "\(id)-thought", text: reasoning, durationSeconds: 3))
    }
    for tool in toolCalls {
      AssistantTurnSegment.appendTool(tool, to: &synthesized)
    }
    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      synthesized.append(.text(id: "\(id)-text", content: text))
    }
    return synthesized
  }
}

public struct ContextUsageState: Sendable, Equatable {
  public var inputTokens: Int
  public var outputTokens: Int
  public var cacheReadTokens: Int
  public var cacheWriteTokens: Int
  public var contextWindow: Int
  public var totalRawToolBytes: Int
  public var totalCompactedToolBytes: Int
  public var microcompactedBytesSaved: Int

  public static let longContextCompactThreshold = 150_000

  public var totalUsedTokens: Int { inputTokens + outputTokens }
  public var usageRatio: Double {
    guard contextWindow > 0 else { return 0 }
    return min(1.0, Double(totalUsedTokens) / Double(contextWindow))
  }
  public var cacheHitRate: Double {
    let denom = inputTokens + cacheReadTokens
    guard denom > 0 else { return 0 }
    return Double(cacheReadTokens) / Double(denom)
  }
  public var shouldSuggestCompact: Bool {
    totalUsedTokens >= Self.longContextCompactThreshold
  }
  public var toolBytesSaved: Int {
    max(0, totalRawToolBytes - totalCompactedToolBytes)
  }
  public var totalBytesSaved: Int {
    toolBytesSaved + microcompactedBytesSaved
  }
  public var estimatedTokensSaved: Int {
    (totalBytesSaved / 4) + cacheReadTokens
  }
  public var estimatedSavingsRatio: Double {
    let saved = estimatedTokensSaved
    let baseline = totalUsedTokens + saved
    guard baseline > 0 else { return 0 }
    return Double(saved) / Double(baseline)
  }

  public init(
    inputTokens: Int = 0,
    outputTokens: Int = 0,
    cacheReadTokens: Int = 0,
    cacheWriteTokens: Int = 0,
    contextWindow: Int = 200_000,
    totalRawToolBytes: Int = 0,
    totalCompactedToolBytes: Int = 0,
    microcompactedBytesSaved: Int = 0
  ) {
    self.inputTokens = inputTokens
    self.outputTokens = outputTokens
    self.cacheReadTokens = cacheReadTokens
    self.cacheWriteTokens = cacheWriteTokens
    self.contextWindow = contextWindow
    self.totalRawToolBytes = totalRawToolBytes
    self.totalCompactedToolBytes = totalCompactedToolBytes
    self.microcompactedBytesSaved = microcompactedBytesSaved
  }
}

public struct OutlineEntry: Identifiable, Hashable, Sendable {
  public let id: String
  public let kind: String
  public let name: String
  public let line: Int
  public let endLine: Int?
  public let signature: String

  public init(kind: String, name: String, line: Int, endLine: Int? = nil, signature: String) {
    self.id = "\(line):\(kind):\(name)"
    self.kind = kind
    self.name = name
    self.line = line
    self.endLine = endLine
    self.signature = signature
  }
}

public struct OutlineResult: Sendable, Equatable {
  public let relativePath: String
  public let language: String
  public let totalLines: Int
  public let rawBytes: Int
  public let entries: [OutlineEntry]
  public let renderedText: String

  public var outlineBytes: Int { renderedText.utf8.count }
  public var savedBytes: Int { max(0, rawBytes - outlineBytes) }

  public init(
    relativePath: String,
    language: String,
    totalLines: Int,
    rawBytes: Int,
    entries: [OutlineEntry],
    renderedText: String
  ) {
    self.relativePath = relativePath
    self.language = language
    self.totalLines = totalLines
    self.rawBytes = rawBytes
    self.entries = entries
    self.renderedText = renderedText
  }
}

public struct WorkspaceSnapshot: Sendable, Equatable {
  public let workspacePath: String
  public let gitBranch: String?
  public let dirtyFileCount: Int
  public let text: String
  public let byteCount: Int

  public init(
    workspacePath: String,
    gitBranch: String?,
    dirtyFileCount: Int,
    text: String
  ) {
    self.workspacePath = workspacePath
    self.gitBranch = gitBranch
    self.dirtyFileCount = dirtyFileCount
    self.text = text
    self.byteCount = text.utf8.count
  }
}

public struct ByteFormatter: Sendable {
  public static func format(_ bytes: Int) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    let kb = Double(bytes) / 1024.0
    if kb < 1024.0 { return String(format: "%.1f KB", kb) }
    let mb = kb / 1024.0
    return String(format: "%.2f MB", mb)
  }

  public static func formatTokens(_ tokens: Int) -> String {
    if tokens < 1_000 { return "\(tokens)" }
    if tokens < 1_000_000 { return String(format: "%.1fK", Double(tokens) / 1_000.0) }
    return String(format: "%.2fM", Double(tokens) / 1_000_000.0)
  }
}

// MARK: - Appearance, Plugins, Automations, Memory & In-App Settings Models

public enum AppThemePreference: String, Codable, Sendable, CaseIterable, Identifiable {
  case system
  case light
  case dark

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .system: return "System"
    case .light: return "Light"
    case .dark: return "Dark"
    }
  }

  public var symbolName: String {
    switch self {
    case .system: return "desktopcomputer"
    case .light: return "sun.max"
    case .dark: return "moon"
    }
  }
}

public enum InterfaceZoomLevel: Int, Codable, Sendable, CaseIterable, Identifiable {
  case z90 = 90
  case z100 = 100
  case z110 = 110
  case z125 = 125

  public var id: Int { rawValue }

  public var displayName: String { "\(rawValue)%" }

  public var scaleFactor: Double { Double(rawValue) / 100.0 }
}

public enum PluginScope: String, Codable, Sendable, CaseIterable, Identifiable {
  case publicCatalog
  case community
  case personal

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .publicCatalog: return "Public"
    case .community: return "Community"
    case .personal: return "Personal"
    }
  }
}

public struct NativePluginItem: Identifiable, Codable, Hashable, Sendable {
  public let id: String
  public var name: String
  public var summary: String
  public var scope: PluginScope
  public var category: String
  public var version: String?
  public var symbolName: String
  public var accentColorName: String
  public var instructions: String
  public var tryPrompt: String
  public var sourcePath: String?
  public var iconURL: String?
  public var downloadURL: String?
  public var sha256: String?
  public var isInstalled: Bool
  public var isEnabled: Bool

  public var slug: String {
    if let first = id.split(separator: "@").first, id.contains("@") {
      return String(first).lowercased()
    }
    if id.hasPrefix("builtin.") {
      return String(id.dropFirst("builtin.".count)).lowercased()
    }
    if id.hasPrefix("personal.") {
      return String(id.dropFirst("personal.".count)).lowercased()
    }
    return name.lowercased()
  }

  public init(
    id: String,
    name: String,
    summary: String,
    scope: PluginScope,
    category: String = "App plugins",
    version: String? = nil,
    symbolName: String,
    accentColorName: String,
    instructions: String,
    tryPrompt: String,
    sourcePath: String? = nil,
    iconURL: String? = nil,
    downloadURL: String? = nil,
    sha256: String? = nil,
    isInstalled: Bool = true,
    isEnabled: Bool = false
  ) {
    self.id = id
    self.name = name
    self.summary = summary
    self.scope = scope
    self.category = category
    self.version = version
    self.symbolName = symbolName
    self.accentColorName = accentColorName
    self.instructions = instructions
    self.tryPrompt = tryPrompt
    self.sourcePath = sourcePath
    self.iconURL = iconURL
    self.downloadURL = downloadURL
    self.sha256 = sha256
    self.isInstalled = isInstalled
    self.isEnabled = isEnabled
  }
}

public enum AutomationSchedule: String, Codable, Sendable, CaseIterable, Identifiable {
  case manual
  case everyHour
  case daily
  case weekly

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .manual: return "Manual only"
    case .everyHour: return "Every hour"
    case .daily: return "Daily"
    case .weekly: return "Weekly"
    }
  }

  public var intervalSeconds: TimeInterval? {
    switch self {
    case .manual: return nil
    case .everyHour: return 3_600
    case .daily: return 86_400
    case .weekly: return 604_800
    }
  }
}

public struct NativeAutomation: Identifiable, Codable, Hashable, Sendable {
  public let id: String
  public var name: String
  public var workspacePath: String
  public var prompt: String
  public var schedule: AutomationSchedule
  public var isEnabled: Bool
  public var lastRunAt: Date?
  public var lastRunStatus: String?
  public let createdAt: Date

  public init(
    id: String = UUID().uuidString,
    name: String,
    workspacePath: String,
    prompt: String,
    schedule: AutomationSchedule = .daily,
    isEnabled: Bool = true,
    lastRunAt: Date? = nil,
    lastRunStatus: String? = nil,
    createdAt: Date = Date()
  ) {
    self.id = id
    self.name = name
    self.workspacePath = workspacePath
    self.prompt = prompt
    self.schedule = schedule
    self.isEnabled = isEnabled
    self.lastRunAt = lastRunAt
    self.lastRunStatus = lastRunStatus
    self.createdAt = createdAt
  }
}

public enum ResumeReason: String, Codable, Sendable, CaseIterable {
  case quota5h
  case quotaWeekly
  case interrupted

  public var displayName: String {
    switch self {
    case .quota5h: return "5-hour quota reset"
    case .quotaWeekly: return "weekly quota reset"
    case .interrupted: return "interrupted session"
    }
  }
}

public enum ResumeQueueStatus: String, Codable, Sendable {
  case armed
  case done
  case cancelled
}

/// One durable Auto-Pilot resume: an `armed` continuation for a quota-exhausted or
/// interrupted session, persisted in `native_resume_queue` and re-armed on launch.
public struct ResumeQueueEntry: Identifiable, Codable, Hashable, Sendable {
  public let id: String
  public var sessionID: String
  public var workspacePath: String
  public var prompt: String
  public var reason: ResumeReason
  public var status: ResumeQueueStatus
  public var nextAttemptAt: Date
  public var attemptCount: Int
  public var model: String?
  public var provider: String?
  public let createdAt: Date
  public var updatedAt: Date

  public init(
    id: String = UUID().uuidString,
    sessionID: String,
    workspacePath: String,
    prompt: String = AutoPilotPrompts.continuation,
    reason: ResumeReason,
    status: ResumeQueueStatus = .armed,
    nextAttemptAt: Date,
    attemptCount: Int = 0,
    model: String? = nil,
    provider: String? = nil,
    createdAt: Date = Date(),
    updatedAt: Date = Date()
  ) {
    self.id = id
    self.sessionID = sessionID
    self.workspacePath = workspacePath
    self.prompt = prompt
    self.reason = reason
    self.status = status
    self.nextAttemptAt = nextAttemptAt
    self.attemptCount = attemptCount
    self.model = model
    self.provider = provider
    self.createdAt = createdAt
    self.updatedAt = updatedAt
  }

  public var isDue: Bool {
    status == .armed && nextAttemptAt <= Date()
  }
}

/// Legacy pre-Auto-Pilot UserDefaults blob (`zcode.mac.quotaAutoResume`), kept only so the
/// one-time migration into `native_resume_queue` can decode it.
public struct LegacyQuotaAutoResumeState: Codable, Sendable, Equatable {
  public let sessionID: String
  public let resetAt: Date
  public let prompt: String
  public var isArmed: Bool

  public init(sessionID: String, resetAt: Date, prompt: String, isArmed: Bool) {
    self.sessionID = sessionID
    self.resetAt = resetAt
    self.prompt = prompt
    self.isArmed = isArmed
  }
}

/// Continuation templates shared by every Auto-Pilot resume/auto-continue boundary.
public enum AutoPilotPrompts {
  /// The agent must open with a brief status explanation: done / next / issues / plan.
  public static let continuation = """
    Continue the task from where it stopped. First give a brief status summary: what has been done so far, \
    what remains to be done, any issues encountered, and how you plan to solve them. Then continue working.
    """

  /// Mid-turn checkpoint note injected through the `SteeringInbox` at the major-update cadence.
  public static let majorUpdateCheckpoint = """
    Major update checkpoint: at your next natural pause between tool calls, post a brief summary of major \
    progress — what has been completed, what you are doing next, current issues, and how you plan to solve \
    them — then continue the task.
    """
}

/// Cadence for the occasional major updates Auto-Pilot sends the user while a long
/// job runs unattended: no digest inside the window, at most one at the boundary,
/// emergencies ("needs attention") always break through immediately.
public enum MajorUpdateCadence: Int, Codable, Sendable, CaseIterable, Identifiable {
  case off = 0
  case minutes15 = 15
  case minutes30 = 30
  case minutes60 = 60

  public var id: Int { rawValue }

  public static let defaultValue: MajorUpdateCadence = .minutes30

  public var displayName: String {
    switch self {
    case .off: return "Off"
    case .minutes15: return "Every 15 minutes"
    case .minutes30: return "Every 30 minutes"
    case .minutes60: return "Every hour"
    }
  }

  public var interval: TimeInterval? {
    switch self {
    case .off: return nil
    case .minutes15: return 900
    case .minutes30: return 1_800
    case .minutes60: return 3_600
    }
  }

  public func isDigestDue(lastPostAt: Date?, now: Date = Date()) -> Bool {
    guard let interval else { return false }
    guard let lastPostAt else { return true }
    return now.timeIntervalSince(lastPostAt) >= interval
  }
}

/// Flash-first model cascade configuration (default on for GLM coding plans).
public struct ModelCascadeConfig: Codable, Sendable, Equatable {
  public var isEnabled: Bool
  public var chain: [String]

  public init(isEnabled: Bool = true, chain: [String] = []) {
    self.isEnabled = isEnabled
    self.chain = chain
  }

  /// The cheapest → strongest ladder for GLM coding plans, derived from
  /// `DirectProviderKind.suggestedModels` (strongest first). Non-GLM providers
  /// get an empty chain (cascade disabled).
  public static func defaultChain(for provider: DirectProviderKind) -> [String] {
    switch provider {
    case .zaiCodingPlan, .bigmodelCodingPlan:
      return ["GLM-5.3-Flash", "GLM-5.3", "GLM-5.4"]
    case .anthropic, .openAICompatible:
      return []
    }
  }
}

/// Pure escalation policy for the model cascade ("balanced" triggers): a tool-loop
/// `halt`, two consecutive loop `nudge`s, or two consecutive turns that die on
/// provider/HTTP errors on the same model escalate to the next tier. Turn-limit
/// exhaustion alone never escalates (long jobs are not struggling). Tiers are sticky
/// per task; at the top tier three consecutive loop halts stop the task.
public struct ModelCascadePolicy: Sendable, Equatable {
  public private(set) var tierIndex: Int
  public private(set) var consecutiveNudges: Int
  public private(set) var consecutiveFailedTurns: Int
  public private(set) var consecutiveTopTierHalts: Int

  public init(startTier: Int = 0) {
    self.tierIndex = max(0, startTier)
    self.consecutiveNudges = 0
    self.consecutiveFailedTurns = 0
    self.consecutiveTopTierHalts = 0
  }

  public enum Outcome: Equatable, Sendable {
    case stay
    case escalate(toModel: String)
    case stopTask(reason: String)
  }

  public mutating func recordNudge(chain: [String]) -> Outcome {
    consecutiveNudges += 1
    guard consecutiveNudges >= 2 else { return .stay }
    consecutiveNudges = 0
    return escalateOutcome(chain: chain, reason: "repeated identical tool calls")
  }

  public mutating func recordHalt(chain: [String]) -> Outcome {
    consecutiveNudges = 0
    if tierIndex >= chain.count - 1 {
      consecutiveTopTierHalts += 1
      if consecutiveTopTierHalts >= 3 {
        return .stopTask(reason: "tool loop persisted at the strongest model")
      }
      return .stay
    }
    return escalateOutcome(chain: chain, reason: "tool-loop halt")
  }

  public mutating func recordTurnFailure(chain: [String]) -> Outcome {
    consecutiveFailedTurns += 1
    guard consecutiveFailedTurns >= 2 else { return .stay }
    consecutiveFailedTurns = 0
    return escalateOutcome(chain: chain, reason: "repeated provider/HTTP errors")
  }

  public mutating func recordTurnSuccess() {
    consecutiveNudges = 0
    consecutiveFailedTurns = 0
    consecutiveTopTierHalts = 0
  }

  private mutating func escalateOutcome(chain: [String], reason: String) -> Outcome {
    guard tierIndex < chain.count - 1 else { return .stay }
    tierIndex += 1
    consecutiveTopTierHalts = 0
    guard chain.indices.contains(tierIndex) else { return .stay }
    return .escalate(toModel: chain[tierIndex])
  }
}

public struct NativeMemoryEntry: Identifiable, Codable, Hashable, Sendable {
  public let id: String
  public var title: String
  public var content: String
  public var scope: String
  public var updatedAt: Date

  public init(
    id: String = UUID().uuidString,
    title: String,
    content: String,
    scope: String = "global",
    updatedAt: Date = Date()
  ) {
    self.id = id
    self.title = title
    self.content = content
    self.scope = scope
    self.updatedAt = updatedAt
  }
}

public struct DiscoveredCapabilityItem: Identifiable, Hashable, Sendable {
  public let id: String
  public let name: String
  public let detail: String
  public let sourcePath: String

  public init(id: String = UUID().uuidString, name: String, detail: String, sourcePath: String) {
    self.id = id
    self.name = name
    self.detail = detail
    self.sourcePath = sourcePath
  }
}

public struct GitWorktreeInfo: Identifiable, Hashable, Sendable {
  public let id: String
  public let path: String
  public let branch: String
  public let headCommit: String

  public init(path: String, branch: String, headCommit: String) {
    self.id = path
    self.path = path
    self.branch = branch
    self.headCommit = headCommit
  }
}

public enum SettingsSectionCategory: String, CaseIterable, Identifiable, Sendable {
  case basics
  case agentCapabilities
  case dataAndStats

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .basics: return "Basics"
    case .agentCapabilities: return "Agent capabilities"
    case .dataAndStats: return "Data and statistics"
    }
  }
}

public enum AppSettingsSection: String, CaseIterable, Identifiable, Sendable {
  // Basics
  case general
  case appearance
  case modelSettings
  case autoPilot
  case browserUse
  case computerUse
  case remoteDevices
  case keyboardShortcuts

  // Agent capabilities
  case personalization
  case behaviorAndTools
  case memory
  case subagents
  case plugins
  case mcpServers
  case skills
  case commands
  case hooks

  // Data and statistics
  case dataSync
  case usageStats
  case projectManagement
  case worktrees
  case archiveManagement
  case shares

  public var id: String { rawValue }

  public var category: SettingsSectionCategory {
    switch self {
    case .general, .appearance, .modelSettings, .autoPilot, .browserUse, .computerUse, .remoteDevices, .keyboardShortcuts:
      return .basics
    case .personalization, .behaviorAndTools, .memory, .subagents, .plugins, .mcpServers, .skills, .commands, .hooks:
      return .agentCapabilities
    case .dataSync, .usageStats, .projectManagement, .worktrees, .archiveManagement, .shares:
      return .dataAndStats
    }
  }

  public var title: String {
    switch self {
    case .general: return "General"
    case .appearance: return "Appearance"
    case .modelSettings: return "Model settings"
    case .autoPilot: return "Auto-Pilot & cascade"
    case .browserUse: return "Browser Use"
    case .computerUse: return "Computer Use"
    case .remoteDevices: return "Remote devices"
    case .keyboardShortcuts: return "Keyboard Shortcuts"
    case .personalization: return "Personalization"
    case .behaviorAndTools: return "Behavior and tools"
    case .memory: return "Memory"
    case .subagents: return "Subagents"
    case .plugins: return "Plugins"
    case .mcpServers: return "MCP Servers"
    case .skills: return "Skills"
    case .commands: return "Commands"
    case .hooks: return "Hooks"
    case .dataSync: return "Data sync"
    case .usageStats: return "Usage stats"
    case .projectManagement: return "Project Management"
    case .worktrees: return "Worktrees"
    case .archiveManagement: return "Archive management"
    case .shares: return "Shares"
    }
  }

  public var symbolName: String {
    switch self {
    case .general: return "slider.horizontal.3"
    case .appearance: return "paintpalette"
    case .modelSettings: return "cube"
    case .autoPilot: return "bolt"
    case .browserUse: return "globe"
    case .computerUse: return "desktopcomputer"
    case .remoteDevices: return "externaldrive.connected.to.line.below"
    case .keyboardShortcuts: return "keyboard"
    case .personalization: return "person"
    case .behaviorAndTools: return "switch.2"
    case .memory: return "brain"
    case .subagents: return "cpu"
    case .plugins: return "square.grid.2x2"
    case .mcpServers: return "powerplug"
    case .skills: return "wand.and.stars"
    case .commands: return "terminal"
    case .hooks: return "link"
    case .dataSync: return "arrow.triangle.2.circlepath"
    case .usageStats: return "chart.bar"
    case .projectManagement: return "folder"
    case .worktrees: return "arrow.triangle.branch"
    case .archiveManagement: return "archivebox"
    case .shares: return "square.and.arrow.up"
    }
  }

  public static func sections(in category: SettingsSectionCategory, matching query: String) -> [AppSettingsSection] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return allCases.filter { section in
      guard section.category == category else { return false }
      if trimmed.isEmpty { return true }
      return section.title.lowercased().contains(trimmed)
        || section.category.title.lowercased().contains(trimmed)
    }
  }
}

// MARK: - Coding Plan Peak Hours (Z.AI / BigModel billing periods)

/// Computes the Z.AI / BigModel Coding Plan billing periods so the chat session can tell
/// users whether they are inside peak hours right now:
///
/// - **Peak:** Monday–Friday 14:00–18:00 Singapore Standard Time (UTC+8) at the standard
///   credit rate.
/// - **Off-peak:** everything outside that window at 50% of the standard credit rate,
///   with higher concurrency limits.
///
/// Per-model quota multipliers (peak vs off-peak): GLM-5.4 `2× / 0.67×`,
/// GLM-5.3 `3× / 1×`, GLM-5.3-Flash `1.2× / 0.6×`.
///
/// Pure and deterministic: every function takes an explicit `Date` (defaulting to now)
/// and evaluates in a fixed Asia/Singapore calendar, so wall-clock time in any device
/// timezone maps onto the same SGT billing window. Tests construct exact SGT instants.
public enum PeakHoursCalculator {
  /// Gregorian weekday numbering where Sunday = 1 … Saturday = 7; Mon–Fri = 2…6.
  private static let peakWeekdays = 2...6
  private static let peakStartHour = 14 // 14:00 SGT inclusive
  private static let peakEndHour = 18 // 18:00 SGT exclusive (peak ends at 18:00 sharp)
  private static let singaporeTimeZoneIdentifier = "Asia/Singapore"

  /// Human-readable schedule used in popovers and tooltips.
  public static let windowDescription =
    "Peak hours: Mon–Fri 14:00–18:00 SGT (UTC+8). Off-peak: 50% credit rate, higher concurrency."

  /// The Singapore-local calendar every evaluation runs in.
  public static func singaporeCalendar() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: singaporeTimeZoneIdentifier) ?? .current
    return calendar
  }

  /// True when `date` falls inside the Mon–Fri 14:00–18:00 SGT peak window.
  public static func isPeakHour(for date: Date = Date(), calendar: Calendar? = nil) -> Bool {
    let cal = calendar ?? singaporeCalendar()
    let weekday = cal.component(.weekday, from: date)
    guard peakWeekdays.contains(weekday) else { return false }
    let hour = cal.component(.hour, from: date)
    return hour >= peakStartHour && hour < peakEndHour
  }

  /// The next instant the billing period actually flips (peak→off-peak or the reverse),
  /// skipping weekend 14:00/18:00 instants that are not state changes.
  /// Scans up to 10 days of SGT boundaries, so it always finds the next weekly flip.
  public static func nextTransition(after date: Date = Date(), calendar: Calendar? = nil)
    -> (date: Date, entersPeak: Bool)?
  {
    let cal = calendar ?? singaporeCalendar()
    var day = cal.startOfDay(for: date)
    for _ in 0..<10 {
      for hour in [peakStartHour, peakEndHour] {
        guard let boundary = cal.date(bySettingHour: hour, minute: 0, second: 0, of: day),
          boundary > date,
          let instantBefore = cal.date(byAdding: .second, value: -1, to: boundary)
        else { continue }
        let wasPeak = isPeakHour(for: instantBefore, calendar: cal)
        let willBePeak = isPeakHour(for: boundary, calendar: cal)
        if wasPeak != willBePeak {
          return (boundary, willBePeak)
        }
      }
      guard let nextDay = cal.date(byAdding: .day, value: 1, to: day) else { return nil }
      day = nextDay
    }
    return nil
  }

  /// Peak and off-peak quota multipliers for a model id, or `nil` for models with no
  /// coding-plan period pricing (non-GLM models, unknown ids). Flash is matched before
  /// GLM-5.3 so the Flash id never inherits the 5.3 multipliers.
  public static func multipliers(forModel model: String) -> (peak: Double, offPeak: Double)? {
    let lower = model.lowercased()
    if lower.contains("glm-5.3-flash") { return (1.2, 0.6) }
    if lower.contains("glm-5.3") { return (3.0, 1.0) }
    if lower.contains("glm-5.4") { return (2.0, 0.67) }
    return nil
  }

  /// The multiplier currently in force for `model` at `date`, or `nil` when the model
  /// has no period pricing.
  public static func quotaMultiplier(forModel model: String, at date: Date = Date()) -> Double? {
    guard let (peak, offPeak) = multipliers(forModel: model) else { return nil }
    return isPeakHour(for: date) ? peak : offPeak
  }

  /// Compact chip label for the active multiplier, e.g. `2×`, `0.67×`, `1.2×`.
  public static func multiplierChip(isPeak: Bool, peak: Double, offPeak: Double) -> String {
    String(format: "%g×", isPeak ? peak : offPeak)
  }

  /// Popover label for the multiplier in force right now, e.g. `2× quota now`.
  public static func multiplierDisplay(current: Double) -> String {
    String(format: "%g× quota now", current)
  }

  /// Human countdown between two instants, e.g. `3h 24m`, `2d 4h`, `45m`.
  public static func countdownText(from now: Date, to date: Date) -> String {
    let total = max(0, Int(date.timeIntervalSince(now)))
    let days = total / 86_400
    let hours = (total % 86_400) / 3_600
    let minutes = (total % 3_600) / 60
    if days > 0 { return "\(days)d \(hours)h" }
    if hours > 0 { return "\(hours)h \(minutes)m" }
    return "\(max(minutes, 1))m"
  }

  /// Formats a boundary instant in Singapore time, e.g. `Fri 18:00`.
  public static func singaporeTimeString(for date: Date) -> String {
    let formatter = DateFormatter()
    formatter.timeZone = TimeZone(identifier: singaporeTimeZoneIdentifier)
    formatter.dateFormat = "EEE HH:mm"
    return formatter.string(from: date)
  }
}
