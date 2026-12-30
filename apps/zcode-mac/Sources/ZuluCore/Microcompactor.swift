import Foundation

public struct MicrocompactResult: Sendable, Equatable {
  public let messages: [ChatMessage]
  public let trimmedToolCallCount: Int
  public let reclaimedBytes: Int

  public init(messages: [ChatMessage], trimmedToolCallCount: Int, reclaimedBytes: Int) {
    self.messages = messages
    self.trimmedToolCallCount = trimmedToolCallCount
    self.reclaimedBytes = reclaimedBytes
  }
}

public enum Microcompactor {
  /// Ephemeral prompt-cache TTL alignment:
  /// - `saver`: 5 minutes (prunes expired tool results once cache has already expired — zero warm busts)
  /// - `standard`: 60 minutes
  public static func idleThresholdSeconds(for mode: TokenOptimizationMode) -> TimeInterval {
    switch mode {
    case .saver: return 5 * 60
    case .standard: return 60 * 60
    }
  }

  /// Trims stale historical tool outputs older than the cache-TTL threshold while preserving the latest `keepRecentMessages`.
  public static func compact(
    messages: [ChatMessage],
    mode: TokenOptimizationMode,
    now: Date = Date(),
    keepRecentMessages: Int = 4
  ) -> MicrocompactResult {
    guard messages.count > keepRecentMessages else {
      return MicrocompactResult(messages: messages, trimmedToolCallCount: 0, reclaimedBytes: 0)
    }

    let threshold = idleThresholdSeconds(for: mode)
    let cutoffIndex = messages.count - keepRecentMessages
    var updated = messages
    var trimmedCount = 0
    var reclaimedBytes = 0

    for idx in 0..<cutoffIndex {
      let msg = updated[idx]
      guard !msg.toolCalls.isEmpty else { continue }
      let age = now.timeIntervalSince(msg.timestamp)
      guard age >= threshold else { continue }

      var newCalls: [ToolCallRecord] = []
      var changed = false
      for call in msg.toolCalls {
        if call.compactedOutput.utf8.count > 180 {
          let stub = "[microcompacted \(call.toolName) output after \(Int(age / 60))m idle — \(ByteFormatter.format(call.compactedOutput.utf8.count)) reclaimed]"
          reclaimedBytes += max(0, call.compactedOutput.utf8.count - stub.utf8.count)
          trimmedCount += 1
          changed = true
          newCalls.append(
            ToolCallRecord(
              id: call.id,
              toolName: call.toolName,
              summary: call.summary,
              rawOutput: call.rawOutput,
              compactedOutput: stub,
              exitCode: call.exitCode,
              durationMs: call.durationMs,
              createdAt: call.createdAt
            )
          )
        } else {
          newCalls.append(call)
        }
      }
      if changed {
        updated[idx].toolCalls = newCalls
        updated[idx].compactedPlaceholder = true
      }
    }

    return MicrocompactResult(
      messages: updated,
      trimmedToolCallCount: trimmedCount,
      reclaimedBytes: reclaimedBytes
    )
  }
}
