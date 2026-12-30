import Foundation

public struct ToolByteMetric: Identifiable, Hashable, Sendable {
  public var id: String { toolName }
  public let toolName: String
  public let callCount: Int
  public let totalBytes: Int

  public init(toolName: String, callCount: Int, totalBytes: Int) {
    self.toolName = toolName
    self.callCount = callCount
    self.totalBytes = totalBytes
  }
}

public struct SessionBenchmarkSummary: Identifiable, Hashable, Sendable {
  public let id: String
  public let fileName: String
  public let turns: Int
  public let logicalActions: Int
  public let inputTokens: Int
  public let outputTokens: Int
  public let cacheReadTokens: Int
  public let cacheWriteTokens: Int
  public let toolBytes: [ToolByteMetric]

  public var batchingRatio: Double {
    guard turns > 0 else { return 0 }
    return Double(logicalActions) / Double(turns)
  }

  public var cacheHitRate: Double {
    let denom = inputTokens + cacheReadTokens
    guard denom > 0 else { return 0 }
    return Double(cacheReadTokens) / Double(denom)
  }

  public var totalToolBytes: Int {
    toolBytes.reduce(0) { $0 + $1.totalBytes }
  }

  public init(
    id: String,
    fileName: String,
    turns: Int,
    logicalActions: Int,
    inputTokens: Int,
    outputTokens: Int,
    cacheReadTokens: Int,
    cacheWriteTokens: Int,
    toolBytes: [ToolByteMetric]
  ) {
    self.id = id
    self.fileName = fileName
    self.turns = turns
    self.logicalActions = logicalActions
    self.inputTokens = inputTokens
    self.outputTokens = outputTokens
    self.cacheReadTokens = cacheReadTokens
    self.cacheWriteTokens = cacheWriteTokens
    self.toolBytes = toolBytes
  }
}

public struct AggregateBenchmarkReport: Sendable, Equatable {
  public let sessions: [SessionBenchmarkSummary]
  public let totalTurns: Int
  public let totalLogicalActions: Int
  public let totalInputTokens: Int
  public let totalOutputTokens: Int
  public let totalCacheReadTokens: Int
  public let totalCacheWriteTokens: Int
  public let toolBreakdown: [ToolByteMetric]

  public var batchingRatio: Double {
    guard totalTurns > 0 else { return 0 }
    return Double(totalLogicalActions) / Double(totalTurns)
  }

  public var cacheHitRate: Double {
    let denom = totalInputTokens + totalCacheReadTokens
    guard denom > 0 else { return 0 }
    return Double(totalCacheReadTokens) / Double(denom)
  }

  public var totalToolBytes: Int {
    toolBreakdown.reduce(0) { $0 + $1.totalBytes }
  }

  public init(sessions: [SessionBenchmarkSummary]) {
    self.sessions = sessions
    self.totalTurns = sessions.reduce(0) { $0 + $1.turns }
    self.totalLogicalActions = sessions.reduce(0) { $0 + $1.logicalActions }
    self.totalInputTokens = sessions.reduce(0) { $0 + $1.inputTokens }
    self.totalOutputTokens = sessions.reduce(0) { $0 + $1.outputTokens }
    self.totalCacheReadTokens = sessions.reduce(0) { $0 + $1.cacheReadTokens }
    self.totalCacheWriteTokens = sessions.reduce(0) { $0 + $1.cacheWriteTokens }

    var mergedCounts: [String: Int] = [:]
    var mergedBytes: [String: Int] = [:]
    for session in sessions {
      for metric in session.toolBytes {
        mergedCounts[metric.toolName, default: 0] += metric.callCount
        mergedBytes[metric.toolName, default: 0] += metric.totalBytes
      }
    }
    self.toolBreakdown = mergedBytes.keys
      .map { ToolByteMetric(toolName: $0, callCount: mergedCounts[$0] ?? 0, totalBytes: mergedBytes[$0] ?? 0) }
      .sorted { $0.totalBytes > $1.totalBytes }
  }
}

public enum TokenBenchmarkAnalyzer {
  public static var defaultRolloutDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".zcode/cli/rollout", isDirectory: true)
  }

  public static func analyzeDirectory(_ dir: URL = defaultRolloutDirectory, maxFiles: Int = 20) -> AggregateBenchmarkReport {
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(
      at: dir,
      includingPropertiesForKeys: [.contentModificationDateKey],
      options: [.skipsHiddenFiles]
    ) else {
      return AggregateBenchmarkReport(sessions: [])
    }

    let jsonlFiles = items
      .filter { $0.lastPathComponent.hasPrefix("model-io-") && $0.pathExtension == "jsonl" }
      .sorted { lhs, rhs in
        let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return lDate > rDate
      }
      .prefix(maxFiles)

    let summaries = jsonlFiles.compactMap { analyzeFile($0) }
    return AggregateBenchmarkReport(sessions: summaries)
  }

  public static func analyzeFile(_ url: URL) -> SessionBenchmarkSummary? {
    guard let data = try? Data(contentsOf: url),
      let text = String(data: data, encoding: .utf8)
    else { return nil }
    return analyzeJSONL(text, fileName: url.lastPathComponent)
  }

  public static func analyzeJSONL(_ content: String, fileName: String = "session.jsonl") -> SessionBenchmarkSummary {
    var turns = 0
    var logicalActions = 0
    var inputTokens = 0
    var outputTokens = 0
    var cacheReadTokens = 0
    var cacheWriteTokens = 0
    var toolCounts: [String: Int] = [:]
    var toolBytes: [String: Int] = [:]
    var toolNameByCallID: [String: String] = [:]
    var seenToolResultIDs = Set<String>()

    for rawLine in content.split(separator: "\n") {
      let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      guard trimmed.first == "{",
        let lineData = trimmed.data(using: .utf8),
        let record = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
      else { continue }

      let eventType = (record["type"] as? String) ?? (record["kind"] as? String) ?? ""
      if eventType == "request" || eventType == "model_request" || eventType == "model_io" || record["request"] != nil {
        turns += 1
        if let req = (record["request"] as? [String: Any]) ?? record["payload"] as? [String: Any],
          let messages = req["messages"] as? [[String: Any]]
        {
          // First register any assistant tool calls appearing in the message history so IDs map cleanly.
          for msg in messages {
            for call in extractToolCalls(from: msg) {
              if let id = call.id {
                toolNameByCallID[id] = call.name
              }
            }
          }
          for msg in messages {
            inspectToolResults(
              in: msg,
              toolNameByCallID: toolNameByCallID,
              seenResultIDs: &seenToolResultIDs,
              toolCounts: &toolCounts,
              toolBytes: &toolBytes
            )
          }
        }
      }

      if let response = (record["response"] as? [String: Any]) ?? (eventType == "response" || eventType == "model_response" ? record : nil) {
        if let usage = extractUsage(from: response) {
          inputTokens += usage.input
          outputTokens += usage.output
          cacheReadTokens += usage.cacheRead
          cacheWriteTokens += usage.cacheWrite
        }
        let calls = extractToolCalls(from: response)
        logicalActions += max(1, calls.count)
        for call in calls {
          if let id = call.id {
            toolNameByCallID[id] = call.name
          }
          toolCounts[call.name, default: 0] += 1
        }
      } else if let usage = extractUsage(from: record) {
        inputTokens += usage.input
        outputTokens += usage.output
        cacheReadTokens += usage.cacheRead
        cacheWriteTokens += usage.cacheWrite
      }
    }

    if turns == 0 && (inputTokens > 0 || logicalActions > 0) {
      turns = max(1, logicalActions)
    }

    let metrics = Set(toolCounts.keys).union(toolBytes.keys)
      .map { ToolByteMetric(toolName: $0, callCount: toolCounts[$0] ?? 0, totalBytes: toolBytes[$0] ?? 0) }
      .sorted { $0.totalBytes > $1.totalBytes }

    return SessionBenchmarkSummary(
      id: fileName,
      fileName: fileName,
      turns: turns,
      logicalActions: logicalActions,
      inputTokens: inputTokens,
      outputTokens: outputTokens,
      cacheReadTokens: cacheReadTokens,
      cacheWriteTokens: cacheWriteTokens,
      toolBytes: metrics
    )
  }

  private static func extractUsage(from dict: [String: Any]) -> (input: Int, output: Int, cacheRead: Int, cacheWrite: Int)? {
    guard let usage = (dict["usage"] as? [String: Any])
      ?? ((dict["payload"] as? [String: Any])?["usage"] as? [String: Any])
    else { return nil }
    let cacheRead = intValue(
      usage["cache_read_input_tokens"]
        ?? usage["cached_tokens"]
        ?? (usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"]
        ?? usage["cacheReadTokens"]
    )
    let cacheWrite = intValue(usage["cache_creation_input_tokens"] ?? usage["cacheWriteTokens"])
    let output = intValue(usage["output_tokens"] ?? usage["completion_tokens"] ?? usage["outputTokens"])

    // OpenAI / ZCode rollout `prompt_tokens` & `inputTokens` are inclusive of cached tokens,
    // whereas Anthropic `input_tokens` represents fresh uncached tokens only.
    let freshInput: Int
    if usage["prompt_tokens"] != nil || usage["inputTokens"] != nil {
      let totalPrompt = intValue(usage["prompt_tokens"] ?? usage["inputTokens"])
      freshInput = max(0, totalPrompt - cacheRead)
    } else {
      freshInput = intValue(usage["input_tokens"])
    }
    guard freshInput + output + cacheRead + cacheWrite > 0 else { return nil }
    return (freshInput, output, cacheRead, cacheWrite)
  }

  private static func extractToolCalls(from dict: [String: Any]) -> [(id: String?, name: String)] {
    var calls: [(String?, String)] = []
    if let content = dict["content"] as? [[String: Any]] {
      for block in content where (block["type"] as? String) == "tool_use" || (block["type"] as? String) == "tool-call" {
        if let name = (block["name"] as? String) ?? (block["toolName"] as? String) {
          calls.append(((block["id"] as? String) ?? (block["toolCallId"] as? String), name))
        }
      }
    }
    if let directCalls = dict["tool_calls"] as? [[String: Any]] {
      for tc in directCalls {
        let id = tc["id"] as? String
        let name = (tc["function"] as? [String: Any])?["name"] as? String ?? (tc["name"] as? String) ?? "tool"
        calls.append((id, name))
      }
    }
    if let choices = dict["choices"] as? [[String: Any]] {
      for choice in choices {
        if let msg = choice["message"] as? [String: Any],
          let toolCalls = msg["tool_calls"] as? [[String: Any]]
        {
          for tc in toolCalls {
            let id = tc["id"] as? String
            let name = (tc["function"] as? [String: Any])?["name"] as? String ?? (tc["name"] as? String) ?? "tool"
            calls.append((id, name))
          }
        }
      }
    }
    if let topToolCalls = dict["toolCalls"] as? [[String: Any]] {
      for tc in topToolCalls {
        calls.append(((tc["id"] as? String) ?? (tc["toolCallId"] as? String), (tc["name"] as? String) ?? (tc["toolName"] as? String) ?? "tool"))
      }
    }
    return calls
  }

  private static func inspectToolResults(
    in message: [String: Any],
    toolNameByCallID: [String: String],
    seenResultIDs: inout Set<String>,
    toolCounts: inout [String: Int],
    toolBytes: inout [String: Int]
  ) {
    if (message["role"] as? String) == "tool" {
      let callID = (message["tool_call_id"] as? String) ?? (message["toolCallId"] as? String)
      if let callID {
        guard !seenResultIDs.contains(callID) else { return }
        seenResultIDs.insert(callID)
      }
      let name = (message["name"] as? String) ?? (callID.flatMap { toolNameByCallID[$0] }) ?? "tool"
      let bytes = serializedByteCount(message["content"])
      toolBytes[name, default: 0] += bytes
      if toolCounts[name] == nil { toolCounts[name] = 1 }
      return
    }
    if let blocks = message["content"] as? [[String: Any]] {
      for block in blocks where (block["type"] as? String) == "tool_result" || (block["type"] as? String) == "tool-result" {
        let callID = (block["tool_use_id"] as? String) ?? (block["toolCallId"] as? String)
        if let callID {
          guard !seenResultIDs.contains(callID) else { continue }
          seenResultIDs.insert(callID)
        }
        let name = (block["toolName"] as? String) ?? callID.flatMap { toolNameByCallID[$0] } ?? "tool"
        let bytes = serializedByteCount(block["content"] ?? block["result"])
        toolBytes[name, default: 0] += bytes
        if toolCounts[name] == nil { toolCounts[name] = 1 }
      }
    }
  }

  private static func serializedByteCount(_ value: Any?) -> Int {
    if let str = value as? String { return str.utf8.count }
    guard let value,
      JSONSerialization.isValidJSONObject(value),
      let data = try? JSONSerialization.data(withJSONObject: value)
    else { return 0 }
    return data.count
  }

  private static func intValue(_ value: Any?) -> Int {
    if let int = value as? Int { return int }
    if let num = value as? NSNumber { return num.intValue }
    if let str = value as? String, let parsed = Int(str) { return parsed }
    return 0
  }
}
