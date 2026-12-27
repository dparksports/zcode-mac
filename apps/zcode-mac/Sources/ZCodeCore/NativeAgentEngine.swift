import Foundation

// MARK: - Native Shell Runner (Zero Node, Direct PATH Resolution)

public enum NativeShellRunner {
  /// Builds an environment PATH that prioritizes direct installed tool binaries (e.g. mise installs)
  /// BEFORE mise shims so shell commands inside workspaces without `mise.toml` never fail on shim lookup.
  public static func buildEnhancedPATH(
    existing: String? = ProcessInfo.processInfo.environment["PATH"],
    home: String = FileManager.default.homeDirectoryForCurrentUser.path
  ) -> String {
    let fm = FileManager.default
    var prefixes: [String] = []

    // Prefer direct mise node install over shims if present
    let latestNodeBin = "\(home)/.local/share/mise/installs/node/latest/bin"
    if fm.fileExists(atPath: latestNodeBin) {
      prefixes.append(latestNodeBin)
    }
    let latestPnpmBin = "\(home)/.local/share/mise/installs/pnpm/latest/bin"
    if fm.fileExists(atPath: latestPnpmBin) {
      prefixes.append(latestPnpmBin)
    }

    prefixes.append(contentsOf: [
      "\(home)/.local/bin",
      "/opt/homebrew/bin",
      "/usr/local/bin",
      "\(home)/.local/share/mise/shims",
    ])
    let base = existing ?? "/usr/bin:/bin:/usr/sbin:/sbin"
    return (prefixes + [base]).joined(separator: ":")
  }

  public static func run(
    command: String,
    workspacePath: String,
    tokenMode: TokenOptimizationMode,
    timeoutSeconds: TimeInterval = 45
  ) async -> ToolCallRecord {
    let started = Date()
    return await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", command]
        process.currentDirectoryURL = URL(fileURLWithPath: workspacePath)

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = buildEnhancedPATH(existing: env["PATH"])
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        var stdout = ""
        var stderr = ""
        var exitCode: Int32 = -1

        do {
          try process.run()
          let timer = DispatchSource.makeTimerSource(queue: .global())
          timer.schedule(deadline: .now() + timeoutSeconds)
          timer.setEventHandler {
            if process.isRunning { process.terminate() }
          }
          timer.resume()

          let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
          let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
          process.waitUntilExit()
          timer.cancel()

          stdout = String(decoding: outData, as: UTF8.self)
          stderr = String(decoding: errData, as: UTF8.self)
          exitCode = process.terminationStatus
        } catch {
          stderr = error.localizedDescription
        }

        let durationMs = Int(Date().timeIntervalSince(started) * 1000)
        let rawCombined = [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
        let modelOutput: String
        if tokenMode == .saver {
          modelOutput = OutputCompactor.compact(
            stdout: stdout,
            stderr: stderr,
            exitCode: exitCode,
            workspacePath: workspacePath
          ).compactedText
        } else {
          modelOutput = rawCombined
        }

        continuation.resume(
          returning: ToolCallRecord(
            toolName: "Bash",
            summary: command,
            rawOutput: rawCombined,
            compactedOutput: modelOutput,
            exitCode: exitCode,
            durationMs: durationMs
          )
        )
      }
    }
  }
}

// MARK: - System Prompt Builder (Workspace Snapshot + AGENTS.md + Token Saver)

public enum NativePromptBuilder {
  private static let maxInstructionBytes = 4_096

  public static func loadWorkspaceInstructions(workspacePath: String) -> String? {
    let candidates = ["AGENTS.md", "CLAUDE.md"]
    let rootURL = URL(fileURLWithPath: workspacePath, isDirectory: true)
    for name in candidates {
      let url = rootURL.appendingPathComponent(name)
      guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      if trimmed.utf8.count <= maxInstructionBytes {
        return "[\(name)]\n\(trimmed)"
      }
      let prefix = String(data: Data(trimmed.utf8.prefix(maxInstructionBytes)), encoding: .utf8) ?? String(trimmed.prefix(maxInstructionBytes))
      return "[\(name) (truncated to 4 KB)]\n\(prefix)\n…"
    }
    return nil
  }

  public static func buildSystemPrompt(
    workspacePath: String? = nil,
    workspaceSnapshot: WorkspaceSnapshot?,
    tokenMode: TokenOptimizationMode,
    interactionMode: AgentInteractionMode = .build
  ) -> String {
    var parts: [String] = [
      """
      You are ZCode Native, an expert coding assistant running natively in Swift on macOS.
      Active mode: \(interactionMode.displayName) — \(interactionMode.capabilitySummary).
      Use your workspace tools proactively to inspect actual files, git status, specs, or TODOs before answering workspace-specific questions. Never guess file contents you have not read.
      """,
    ]

    if tokenMode == .saver {
      parts.append(
        """
        # Token & cache hygiene
        - Prefer `Outline` and targeted `Read(offset, limit)` slices over full-file reads.
        - Batch independent read-only inspections (`Read`, `Outline`, `Glob`, `Grep`) or disjoint-path `Edit`/`Write` calls in a single turn.
        - Keep responses concise and cite exact workspace-relative file paths and line numbers.
        """
      )
    }

    if let snapshot = workspaceSnapshot {
      parts.append("# workspaceLayout\n\(snapshot.text)")
    }

    if let workspacePath, let instructions = loadWorkspaceInstructions(workspacePath: workspacePath) {
      parts.append("# workspaceInstructions\n\(instructions)")
    }

    return parts.joined(separator: "\n\n")
  }
}

// MARK: - Pure Swift Multi-Turn Tool-Calling Agent Loop

public enum NativeAgentEvent: Sendable {
  case status(String)
  case textDelta(String)
  case reasoningDelta(String)
  case toolCallStarted(id: String, name: String)
  case toolResult(ToolCallRecord)
  case usage(input: Int, output: Int, cacheRead: Int, cacheWrite: Int)
  case finished(turns: Int, toolCalls: Int)
}

public typealias LLMStreamTurnProvider = @Sendable (
  _ config: DirectLLMConfig,
  _ systemPrompt: String,
  _ messages: [AgentWireMessage],
  _ tools: [NativeToolDefinition]
) -> AsyncThrowingStream<LLMStreamEvent, Error>

/// Actor inbox allowing a user to steer an in-flight multi-turn agent loop between tool waves
/// without discarding tool results already collected in the current turn.
public actor SteeringInbox {
  private var pending: [String] = []

  public init() {}

  public func enqueue(_ prompt: String) {
    let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    pending.append(trimmed)
  }

  public func drain() -> [String] {
    guard !pending.isEmpty else { return [] }
    let copy = pending
    pending.removeAll()
    return copy
  }
}

public enum NativeAgentEngine {
  /// Runs a full pure-Swift multi-turn coding agent loop (zero Node) with `ParallelToolScheduler`,
  /// `OutputCompactor`, optional `SteeringInbox`, and workspace tools (`Read`, `Outline`, `Glob`, `Grep`, `Edit`, `Write`, `Bash`).
  public static func runAgentLoop(
    config: DirectLLMConfig,
    workspacePath: String,
    workspaceSnapshot: WorkspaceSnapshot?,
    history: [ChatMessage],
    attachedImages: [AttachedImagePayload] = [],
    steeringInbox: SteeringInbox? = nil,
    tokenMode: TokenOptimizationMode,
    interactionMode: AgentInteractionMode,
    maxTurns: Int = 16,
    streamTurn: @escaping LLMStreamTurnProvider = { cfg, sys, msgs, tools in
      DirectLLMClient.streamTurn(config: cfg, systemPrompt: sys, messages: msgs, tools: tools)
    }
  ) -> AsyncThrowingStream<NativeAgentEvent, Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          let systemPrompt = NativePromptBuilder.buildSystemPrompt(
            workspacePath: workspacePath,
            workspaceSnapshot: workspaceSnapshot,
            tokenMode: tokenMode,
            interactionMode: interactionMode
          )
          let tools = NativeWorkspaceTools.definitions(for: interactionMode)

          var wireMessages: [AgentWireMessage] = history.compactMap { msg in
            switch msg.role {
            case .user:
              return .user(msg.text)
            case .assistant:
              let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
              guard !trimmed.isEmpty else { return nil }
              return .assistant(text: trimmed, toolCalls: [])
            case .system:
              return nil
            }
          }
          if !attachedImages.isEmpty, let lastUserIdx = wireMessages.lastIndex(where: {
            if case .user = $0 { return true }
            return false
          }), case .user(let lastText, _) = wireMessages[lastUserIdx] {
            wireMessages[lastUserIdx] = .user(lastText, images: attachedImages)
          }

          var totalTurns = 0
          var totalToolsExecuted = 0

          while totalTurns < maxTurns {
            try Task.checkCancellation()
            totalTurns += 1
            continuation.yield(.status(totalTurns == 1 ? "Thinking…" : "Step \(totalTurns)…"))

            var turnText = ""
            var turnToolCalls: [ToolCallRequest] = []

            let stream = streamTurn(config, systemPrompt, wireMessages, tools)
            for try await event in stream {
              try Task.checkCancellation()
              switch event {
              case .textDelta(let delta):
                turnText += delta
                continuation.yield(.textDelta(delta))
              case .reasoningDelta(let delta):
                continuation.yield(.reasoningDelta(delta))
              case .toolCallStarted(let id, let name):
                continuation.yield(.toolCallStarted(id: id, name: name))
              case .toolCall(let req):
                turnToolCalls.append(req)
              case .usage(let input, let output, let cacheRead, let cacheWrite):
                continuation.yield(.usage(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite))
              case .completed:
                break
              }
            }

            guard !turnToolCalls.isEmpty else {
              continuation.yield(.finished(turns: totalTurns, toolCalls: totalToolsExecuted))
              continuation.finish()
              return
            }

            // Record assistant turn with requested tool calls
            wireMessages.append(.assistant(text: turnText, toolCalls: turnToolCalls))

            // Partition and execute tool calls wave-by-wave using ParallelToolScheduler
            let requestByID = Dictionary(uniqueKeysWithValues: turnToolCalls.map { ($0.id, $0) })
            let scheduled = turnToolCalls.map {
              NativeWorkspaceTools.scheduledCall(for: $0, workspacePath: workspacePath)
            }
            let waves = ParallelToolScheduler.partitionWaves(scheduled, mode: tokenMode)
            let batchLabel = turnToolCalls.count == 1
              ? "Running \(turnToolCalls[0].name)…"
              : "Running \(turnToolCalls.count) tools across \(waves.count) wave\(waves.count == 1 ? "" : "s")…"
            continuation.yield(.status(batchLabel))

            let executed = try await ParallelToolScheduler.execute(scheduled, mode: tokenMode) { call in
              guard let req = requestByID[call.id] else {
                return NativeToolExecutionResult(
                  record: ToolCallRecord(toolName: call.toolName, summary: "", rawOutput: "Missing tool request", compactedOutput: "Missing tool request", exitCode: 1),
                  isError: true
                )
              }
              return await NativeWorkspaceTools.execute(
                request: req,
                workspacePath: workspacePath,
                interactionMode: interactionMode,
                tokenMode: tokenMode
              )
            }

            var toolResults: [ToolResultPayload] = []
            toolResults.reserveCapacity(executed.count)
            for (callID, execResult) in executed {
              totalToolsExecuted += 1
              continuation.yield(.toolResult(execResult.record))
              toolResults.append(
                ToolResultPayload(
                  toolCallID: callID,
                  toolName: execResult.record.toolName,
                  content: execResult.record.compactedOutput,
                  isError: execResult.isError
                )
              )
            }

            wireMessages.append(.toolResults(toolResults))
            if let steeringInbox {
              let steered = await steeringInbox.drain()
              for note in steered {
                wireMessages.append(.user(note))
              }
            }
            if !turnText.isEmpty && !turnText.hasSuffix("\n") {
              continuation.yield(.textDelta("\n\n"))
            }
          }

          continuation.yield(.textDelta("\n\n_(Reached \(maxTurns)-step turn limit.)_"))
          continuation.yield(.finished(turns: totalTurns, toolCalls: totalToolsExecuted))
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }

      continuation.onTermination = { _ in
        task.cancel()
      }
    }
  }
}
