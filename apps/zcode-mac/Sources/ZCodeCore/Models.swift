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
  case build
  case plan
  case ask

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .build: return "Agent"
    case .plan: return "Plan"
    case .ask: return "Ask"
    }
  }

  public var symbolName: String {
    switch self {
    case .build: return "sparkles"
    case .plan: return "list.bullet.rectangle"
    case .ask: return "bubble.left"
    }
  }
}

public enum ExecutionEngineMode: String, Codable, Sendable, CaseIterable, Identifiable {
  case zcodeCLI
  case nativeSwiftDirect

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .zcodeCLI: return "ZCode CLI Bridge"
    case .nativeSwiftDirect: return "Native Swift Direct API"
    }
  }
}

public enum DirectProviderKind: String, Codable, Sendable, CaseIterable, Identifiable {
  case anthropic
  case openAICompatible

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .anthropic: return "Anthropic Messages API"
    case .openAICompatible: return "OpenAI / Z.AI Compatible API"
    }
  }

  public var defaultEndpoint: String {
    switch self {
    case .anthropic: return "https://api.anthropic.com/v1/messages"
    case .openAICompatible: return "https://api.openai.com/v1/chat/completions"
    }
  }

  public var defaultModel: String {
    switch self {
    case .anthropic: return "claude-sonnet-4-20250514"
    case .openAICompatible: return "glm-4.5"
    }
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
    updatedAt: Date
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
  }
}

public struct ToolCallRecord: Identifiable, Hashable, Sendable {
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

public struct ChatMessage: Identifiable, Hashable, Sendable {
  public let id: String
  public let role: ChatRole
  public var text: String
  public var reasoning: String?
  public var toolCalls: [ToolCallRecord]
  public let timestamp: Date
  public var isStreaming: Bool
  public var compactedPlaceholder: Bool

  public init(
    id: String = UUID().uuidString,
    role: ChatRole,
    text: String,
    reasoning: String? = nil,
    toolCalls: [ToolCallRecord] = [],
    timestamp: Date = Date(),
    isStreaming: Bool = false,
    compactedPlaceholder: Bool = false
  ) {
    self.id = id
    self.role = role
    self.text = text
    self.reasoning = reasoning
    self.toolCalls = toolCalls
    self.timestamp = timestamp
    self.isStreaming = isStreaming
    self.compactedPlaceholder = compactedPlaceholder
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

  public init(
    inputTokens: Int = 0,
    outputTokens: Int = 0,
    cacheReadTokens: Int = 0,
    cacheWriteTokens: Int = 0,
    contextWindow: Int = 200_000,
    totalRawToolBytes: Int = 0,
    totalCompactedToolBytes: Int = 0
  ) {
    self.inputTokens = inputTokens
    self.outputTokens = outputTokens
    self.cacheReadTokens = cacheReadTokens
    self.cacheWriteTokens = cacheWriteTokens
    self.contextWindow = contextWindow
    self.totalRawToolBytes = totalRawToolBytes
    self.totalCompactedToolBytes = totalCompactedToolBytes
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
