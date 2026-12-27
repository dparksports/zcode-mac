import Foundation

public struct ScheduledToolCall: Sendable {
  public let id: String
  public let toolName: String
  public let isReadOnly: Bool
  /// Optional normalized path/resource key for disjoint-path parallel mutations (e.g., Edit/Write).
  public let mutationResourceKey: String?

  public init(
    id: String,
    toolName: String,
    isReadOnly: Bool,
    mutationResourceKey: String? = nil
  ) {
    self.id = id
    self.toolName = toolName
    self.isReadOnly = isReadOnly
    self.mutationResourceKey = mutationResourceKey
  }
}

public enum ParallelToolScheduler {
  /// Partitions a batch of tool calls into wave groups preserving input ordering guarantees:
  /// - In `.saver` mode: consecutive read-only calls AND mutations targeting **disjoint** `mutationResourceKey`s
  ///   execute concurrently within a wave; colliding file paths or unkeyed mutations start a new serial wave.
  /// - In `.standard` mode: only consecutive read-only calls batch concurrently; mutations run serially.
  public static func partitionWaves(
    _ calls: [ScheduledToolCall],
    mode: TokenOptimizationMode
  ) -> [[ScheduledToolCall]] {
    var waves: [[ScheduledToolCall]] = []
    var currentWave: [ScheduledToolCall] = []
    var currentMutationKeys = Set<String>()
    var waveHasUnkeyedMutation = false

    func flushWave() {
      if !currentWave.isEmpty {
        waves.append(currentWave)
        currentWave = []
        currentMutationKeys = []
        waveHasUnkeyedMutation = false
      }
    }

    for call in calls {
      if call.isReadOnly {
        if waveHasUnkeyedMutation || !currentMutationKeys.isEmpty {
          flushWave()
        }
        currentWave.append(call)
        continue
      }

      // Mutation call
      if mode == .saver, let key = call.mutationResourceKey, !key.isEmpty {
        let normalized = URL(fileURLWithPath: key).standardizedFileURL.path
        let waveHasOnlyReadOnly = !currentWave.isEmpty && currentMutationKeys.isEmpty && !waveHasUnkeyedMutation
        if waveHasOnlyReadOnly || waveHasUnkeyedMutation || currentMutationKeys.contains(normalized) {
          flushWave()
        }
        currentWave.append(call)
        currentMutationKeys.insert(normalized)
      } else {
        flushWave()
        currentWave.append(call)
        waveHasUnkeyedMutation = true
        flushWave()
      }
    }

    flushWave()
    return waves
  }

  /// Executes tool calls wave-by-wave using Swift 6 structured concurrency, preserving original order.
  public static func execute<Result: Sendable>(
    _ calls: [ScheduledToolCall],
    mode: TokenOptimizationMode,
    runner: @Sendable @escaping (ScheduledToolCall) async throws -> Result
  ) async throws -> [(id: String, result: Result)] {
    let waves = partitionWaves(calls, mode: mode)
    var orderedResults: [(id: String, result: Result)] = []
    orderedResults.reserveCapacity(calls.count)

    for wave in waves {
      if wave.count == 1, let single = wave.first {
        let res = try await runner(single)
        orderedResults.append((single.id, res))
      } else {
        let waveResults = try await withThrowingTaskGroup(
          of: (Int, String, Result).self,
          returning: [(String, Result)].self
        ) { group in
          for (idx, call) in wave.enumerated() {
            group.addTask {
              let value = try await runner(call)
              return (idx, call.id, value)
            }
          }
          var collected: [(Int, String, Result)] = []
          for try await item in group {
            collected.append(item)
          }
          return collected.sorted { $0.0 < $1.0 }.map { ($0.1, $0.2) }
        }
        orderedResults.append(contentsOf: waveResults)
      }
    }
    return orderedResults
  }
}
