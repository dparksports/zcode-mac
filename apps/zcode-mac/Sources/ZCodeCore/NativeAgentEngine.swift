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
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: workspacePath, isDirectory: &isDir), isDir.boolValue else {
      let msg = "Error: Shell working directory does not exist on disk: \(workspacePath). The workspace folder may have been moved or deleted; select a valid workspace folder."
      return ToolCallRecord(
        toolName: "Bash",
        summary: command,
        rawOutput: msg,
        compactedOutput: msg,
        exitCode: 1,
        durationMs: 0
      )
    }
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
            workspacePath: workspacePath,
            maxBytes: OutputCompactor.saverInlineBytes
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
    interactionMode: AgentInteractionMode = .autonomous,
    personalization: String? = nil,
    activePluginInstructions: [String] = [],
    memories: [NativeMemoryEntry] = []
  ) -> String {
    var parts: [String] = [
      """
      You are ZCode Mac, an expert coding assistant running natively in Swift on macOS.
      Active mode: \(interactionMode.displayName) — \(interactionMode.capabilitySummary).
      Use your workspace tools proactively to inspect actual files, git status, specs, or TODOs before answering workspace-specific questions. Never guess file contents you have not read.
      For `.pdf` files, call `Read(path)` directly (no Python/pdftotext needed): it extracts embedded text via PDFKit and automatically runs on-device Vision OCR on scanned pages; use `offset`/`limit` as 1-based page start and max pages, and cite exact page numbers. For image files (`.png`, `.jpg`, `.heic`, `.tiff`, `.webp`, `.bmp`, `.gif`), `Read(path)` runs on-device Apple Vision OCR.
      """,
    ]

    if interactionMode == .plan {
      parts.append(
        """
        # Plan Mode
        - You are in read-only Plan mode. Do NOT attempt to edit files or run mutating shell commands.
        - Inspect the codebase, then present a concise, actionable step-by-step implementation plan for the user to approve.
        """
      )
    }

    if let workspacePath, !workspacePath.isEmpty {
      parts.append(
        """
        # workspaceContext
        - Workspace root: `\(workspacePath)`
        - Default shell cwd: `\(workspacePath)`
        """
      )
    }

    if tokenMode == .saver {
      parts.append(
        """
        # Token & cache hygiene
        - Prefer `Outline` and targeted `Read(offset, limit)` slices over full-file reads.
        - Batch independent read-only inspections (`Read`, `Outline`, `Glob`, `Grep`) or disjoint-path `Edit`/`Write` calls in a single turn.
        - For multi-source research or outputs you must cite later, write raw data to a scratch file first and `Grep`/`Read` structured excerpts before quoting.
        - Earlier compacted tool outputs include a spill path under `.zcode/compact/`; use `Read(path, offset, limit)` to inspect full content instead of re-running commands.
        - Token Saver eviction stubs and outlines are navigation pointers ONLY — never quote, cite, or claim to have verified facts from an eviction stub, digest, or outline without calling `Read(path, offset, limit)` on the actual source lines.
        - Keep responses concise and cite exact workspace-relative file paths and line numbers.
        """
      )
    }

    if tokenMode == .saver, let snapshot = workspaceSnapshot {
      parts.append("# workspaceLayout\n\(snapshot.text)")
    }

    if let workspacePath, let instructions = loadWorkspaceInstructions(workspacePath: workspacePath) {
      parts.append("# workspaceInstructions\n\(instructions)")
    }

    if let personalization {
      let trimmed = personalization.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        parts.append("# userPersonalization\n\(String(trimmed.prefix(3_000)))")
      }
    }

    if !memories.isEmpty {
      let lines = memories.prefix(12).map { "- **\($0.title)**: \($0.content)" }
      parts.append("# savedMemories\n" + lines.joined(separator: "\n"))
    }

    if !activePluginInstructions.isEmpty {
      let combined = activePluginInstructions.prefix(6).joined(separator: "\n\n")
      parts.append("# enabledPlugins\n\(String(combined.prefix(4_000)))")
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
  case microcompacted(bytesReclaimed: Int)
  case subagentUpdated(SubagentRunRecord)
  case turnLimitReached(turns: Int)
  case loopNudged(toolName: String, repeats: Int)
  case loopDetected(toolName: String, repeats: Int)
  case finished(turns: Int, toolCalls: Int)
}

/// Async path lock preventing concurrent write-capable subagents from mutating the same file simultaneously.
public actor WorkspacePathLock {
  private var lockedPaths = Set<String>()
  private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

  public init() {}

  public func withLock<T: Sendable>(
    path: String,
    operation: @Sendable () async throws -> T
  ) async rethrows -> T {
    let key = URL(fileURLWithPath: path).standardizedFileURL.path
    if lockedPaths.contains(key) {
      await withCheckedContinuation { continuation in
        waiters[key, default: []].append(continuation)
      }
    } else {
      lockedPaths.insert(key)
    }
    defer {
      if var queue = waiters[key], !queue.isEmpty {
        let next = queue.removeFirst()
        if queue.isEmpty { waiters.removeValue(forKey: key) } else { waiters[key] = queue }
        next.resume()
      } else {
        lockedPaths.remove(key)
      }
    }
    return try await operation()
  }
}

/// Caps the number of concurrent child subagent loops to avoid provider rate-limit bursts.
public actor AsyncConcurrencyLimiter {
  private let maxConcurrent: Int
  private var activeCount = 0
  private var waiters: [CheckedContinuation<Void, Never>] = []

  public init(maxConcurrent: Int = 4) {
    self.maxConcurrent = max(1, maxConcurrent)
  }

  public func withPermit<T: Sendable>(
    operation: @Sendable () async throws -> T
  ) async rethrows -> T {
    if activeCount >= maxConcurrent {
      await withCheckedContinuation { continuation in
        waiters.append(continuation)
      }
    } else {
      activeCount += 1
    }
    defer {
      if !waiters.isEmpty {
        let next = waiters.removeFirst()
        next.resume()
      } else {
        activeCount = max(0, activeCount - 1)
      }
    }
    return try await operation()
  }
}

/// Tracks per-subagent user stop requests so individual running/queued subagents can be cancelled cleanly
/// (mirroring v4.2.0 `cancelBackgroundTask` with `initiator: "user"`).
public actor SubagentCancellationRegistry {
  private var stoppedIDs: Set<String> = []
  private var cancelHandlers: [String: @Sendable () -> Void] = [:]

  public init() {}

  public func register(id: String, onCancel: @escaping @Sendable () -> Void) {
    if stoppedIDs.contains(id) {
      onCancel()
      return
    }
    cancelHandlers[id] = onCancel
  }

  public func requestStop(id: String) {
    stoppedIDs.insert(id)
    if let handler = cancelHandlers.removeValue(forKey: id) {
      handler()
    }
  }

  public func isStopped(id: String) -> Bool {
    stoppedIDs.contains(id)
  }

  public func clear(id: String) {
    cancelHandlers.removeValue(forKey: id)
    stoppedIDs.remove(id)
  }
}

/// Default coordinator executing child `Agent` calls with persistence, strict terminal state
/// transitions (`running` → `completed` / `failed` / `interrupted`), concurrency capping, and path locking.
public enum SubagentCoordinator {
  public static let defaultMaxConcurrent = 4

  public static func executeSubagent(
    request: ToolCallRequest,
    parentSessionID: String,
    parentConfig: DirectLLMConfig,
    workspacePath: String,
    workspaceSnapshot: WorkspaceSnapshot?,
    interactionMode: AgentInteractionMode,
    tokenMode: TokenOptimizationMode,
    profiles: [SubagentProfile]? = nil,
    sessionStore: NativeSessionStore? = nil,
    pathLock: WorkspacePathLock = WorkspacePathLock(),
    limiter: AsyncConcurrencyLimiter = AsyncConcurrencyLimiter(maxConcurrent: defaultMaxConcurrent),
    cancellationRegistry: SubagentCancellationRegistry? = nil,
    maxTurns: Int? = 24,
    streamTurn: @escaping LLMStreamTurnProvider,
    onUpdate: (@Sendable (SubagentRunRecord) -> Void)? = nil
  ) async -> NativeToolExecutionResult {
    let args = request.parsedArguments
    let prompt = ((args["prompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let started = Date()
    guard !prompt.isEmpty else {
      let record = ToolCallRecord(
        toolName: "Agent",
        summary: "Missing prompt",
        rawOutput: "Agent tool requires a non-empty 'prompt' parameter.",
        compactedOutput: "Agent tool requires a non-empty 'prompt' parameter.",
        exitCode: 1
      )
      return NativeToolExecutionResult(record: record, isError: true)
    }

    let profile = NativeCapabilitiesStore.resolveSubagentProfile(
      named: args["subagent_type"] as? String,
      profiles: profiles
    )
    let explicitModel = (args["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let chosenModel = (explicitModel?.isEmpty == false ? explicitModel! : nil) ?? profile.model ?? parentConfig.model
    let rawTitle = (args["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let title = (rawTitle?.isEmpty == false ? rawTitle! : nil) ?? String(prompt.prefix(48))

    let childConfig: DirectLLMConfig = {
      var cfg = parentConfig
      cfg.model = chosenModel
      return cfg
    }()

    let childMode: AgentInteractionMode = profile.isReadOnly ? .plan : interactionMode
    let allowedTools: Set<String>? = profile.allowedTools.map(Set.init) ?? (profile.isReadOnly ? SubagentProfile.readOnlyToolNames : nil)

    let initialRunRecord = SubagentRunRecord(
      id: "subagent_\(request.id.isEmpty ? UUID().uuidString : request.id)_\(UUID().uuidString.prefix(6))",
      parentSessionID: parentSessionID,
      workspacePath: workspacePath,
      subagentType: profile.name,
      title: title,
      prompt: prompt,
      model: chosenModel,
      status: .queued,
      isReadOnly: profile.isReadOnly,
      startedAt: started
    )
    let initialMessages = [ChatMessage(role: .user, text: prompt)]
    try? sessionStore?.saveSubagent(initialRunRecord, messages: initialMessages)
    onUpdate?(initialRunRecord)

    return await limiter.withPermit {
      var runRecord = initialRunRecord
      if await cancellationRegistry?.isStopped(id: runRecord.id) == true {
        runRecord.status = .interrupted
        runRecord.endedAt = Date()
        runRecord.lastProgressAt = Date()
        runRecord.activeToolName = nil
        runRecord.stopInitiator = "user"
        runRecord.errorMessage = "Stopped by user before starting."
        try? sessionStore?.saveSubagent(runRecord, messages: initialMessages)
        onUpdate?(runRecord)
        await cancellationRegistry?.clear(id: runRecord.id)
        let msg = "Subagent \(profile.name) (\(title)) was stopped by user."
        return NativeToolExecutionResult(
          record: ToolCallRecord(toolName: "Agent", summary: "\(profile.name): \(title)", rawOutput: msg, compactedOutput: msg, exitCode: 130, durationMs: Int(Date().timeIntervalSince(started) * 1000)),
          isError: true
        )
      }

      runRecord.status = .running
      runRecord.lastProgressAt = Date()
      try? sessionStore?.saveSubagent(runRecord, messages: initialMessages)
      onUpdate?(runRecord)

      var childText = ""
      var childTools: [ToolCallRecord] = []
      let recordSnapshot = runRecord

      let childTask = Task { () -> (String, [ToolCallRecord], Error?) in
        var localText = ""
        var localTools: [ToolCallRecord] = []
        do {
          let stream = NativeAgentEngine.runAgentLoop(
            config: childConfig,
            workspacePath: workspacePath,
            workspaceSnapshot: workspaceSnapshot,
            history: initialMessages,
            tokenMode: tokenMode,
            interactionMode: childMode,
            maxTurns: maxTurns,
            parentSessionID: parentSessionID,
            allowSubagentSpawn: false,
            extraSystemPrompt: profile.systemPrompt,
            allowedToolNames: allowedTools,
            pathLock: pathLock,
            streamTurn: streamTurn
          )
          var liveRecord = recordSnapshot
          for try await event in stream {
            try Task.checkCancellation()
            switch event {
            case .textDelta(let delta):
              localText += delta
            case .toolCallStarted(_, let name):
              liveRecord.activeToolName = name
              liveRecord.lastProgressAt = Date()
              onUpdate?(liveRecord)
            case .toolResult(let tool):
              localTools.append(tool)
              liveRecord.toolCalls = localTools
              liveRecord.activeToolName = nil
              liveRecord.lastProgressAt = Date()
              onUpdate?(liveRecord)
            default:
              break
            }
          }
          return (localText, localTools, nil)
        } catch {
          return (localText, localTools, error)
        }
      }

      if let cancellationRegistry {
        await cancellationRegistry.register(id: runRecord.id) {
          childTask.cancel()
        }
      }

      let (finishedText, finishedTools, caughtError) = await withTaskCancellationHandler {
        await childTask.value
      } onCancel: {
        childTask.cancel()
      }

      let stoppedByUser = await cancellationRegistry?.isStopped(id: runRecord.id) == true
      await cancellationRegistry?.clear(id: runRecord.id)

      childText = finishedText
      childTools = finishedTools

      if let error = caughtError {
        if error is CancellationError || stoppedByUser {
          runRecord.status = .interrupted
          runRecord.endedAt = Date()
          runRecord.lastProgressAt = Date()
          runRecord.activeToolName = nil
          runRecord.toolCalls = childTools
          if stoppedByUser {
            runRecord.stopInitiator = "user"
            runRecord.errorMessage = "Stopped by user."
          } else {
            runRecord.errorMessage = "Interrupted before completion."
          }
          let persistedMessages: [ChatMessage] = [
            ChatMessage(role: .user, text: prompt),
            ChatMessage(
              role: .assistant,
              text: childText,
              model: chosenModel,
              toolCalls: childTools,
              durationMs: Int(Date().timeIntervalSince(started) * 1000),
              wasInterrupted: true
            ),
          ]
          try? sessionStore?.saveSubagent(runRecord, messages: persistedMessages)
          onUpdate?(runRecord)

          let msg = stoppedByUser
            ? "Subagent \(profile.name) (\(title)) was stopped by user."
            : "Subagent \(profile.name) (\(title)) was interrupted before completing."
          return NativeToolExecutionResult(
            record: ToolCallRecord(toolName: "Agent", summary: "\(profile.name): \(title)", rawOutput: msg, compactedOutput: msg, exitCode: 130, durationMs: Int(Date().timeIntervalSince(started) * 1000)),
            isError: true
          )
        } else {
          runRecord.status = .failed
          runRecord.endedAt = Date()
          runRecord.lastProgressAt = Date()
          runRecord.activeToolName = nil
          runRecord.toolCalls = childTools
          runRecord.errorMessage = error.localizedDescription
          let persistedMessages: [ChatMessage] = [
            ChatMessage(role: .user, text: prompt),
            ChatMessage(
              role: .assistant,
              text: childText,
              model: chosenModel,
              toolCalls: childTools,
              durationMs: Int(Date().timeIntervalSince(started) * 1000),
              wasInterrupted: true
            ),
          ]
          try? sessionStore?.saveSubagent(runRecord, messages: persistedMessages)
          onUpdate?(runRecord)

          let msg = "Subagent \(profile.name) (\(title)) failed: \(error.localizedDescription)"
          return NativeToolExecutionResult(
            record: ToolCallRecord(toolName: "Agent", summary: "\(profile.name): \(title)", rawOutput: msg, compactedOutput: msg, exitCode: 1, durationMs: Int(Date().timeIntervalSince(started) * 1000)),
            isError: true
          )
        }
      }

      let summary = childText.trimmingCharacters(in: .whitespacesAndNewlines)
      runRecord.status = .completed
      runRecord.endedAt = Date()
      runRecord.lastProgressAt = Date()
      runRecord.activeToolName = nil
      runRecord.toolCalls = childTools
      runRecord.summary = summary.isEmpty ? "Completed with \(childTools.count) tool call\(childTools.count == 1 ? "" : "s")." : summary

      let persistedMessages: [ChatMessage] = [
        ChatMessage(role: .user, text: prompt),
        ChatMessage(
          role: .assistant,
          text: runRecord.summary ?? "",
          model: chosenModel,
          toolCalls: childTools,
          durationMs: Int(Date().timeIntervalSince(started) * 1000)
        ),
      ]
      try? sessionStore?.saveSubagent(runRecord, messages: persistedMessages)
      onUpdate?(runRecord)

      let rendered = "[\(profile.name) · \(chosenModel) · completed]\n\(runRecord.summary ?? "")"
      let record = ToolCallRecord(
        toolName: "Agent",
        summary: "\(profile.name): \(title)",
        rawOutput: rendered,
        compactedOutput: rendered,
        exitCode: 0,
        durationMs: Int(Date().timeIntervalSince(started) * 1000)
      )
      return NativeToolExecutionResult(record: record, isError: false)
    }
  }
}

/// Rolling in-loop compactor that prevents `O(T²)` input-token explosion during multi-turn tool loops
/// by spilling older non-error `.toolResults` waves beyond `keepRecentToolWaves` to `.zcode/compact/`
/// and replacing them with a recoverable digest + path stub. Error outputs are exempt from compaction.
public enum WireHistoryCompactor {
  public static let spillRelativeDirectory = ".zcode/compact"

  public static func compactOldToolResults(
    in wireMessages: inout [AgentWireMessage],
    keepRecentToolWaves: Int = 2,
    minBytesToCompact: Int = 600,
    workspacePath: String? = nil
  ) -> Int {
    var toolWaveIndices: [Int] = []
    for (idx, msg) in wireMessages.enumerated() {
      if case .toolResults = msg {
        toolWaveIndices.append(idx)
      }
    }
    guard toolWaveIndices.count > keepRecentToolWaves else { return 0 }
    let compactableCount = toolWaveIndices.count - keepRecentToolWaves
    var reclaimed = 0

    for idx in toolWaveIndices.prefix(compactableCount) {
      guard case .toolResults(let results) = wireMessages[idx] else { continue }
      var changed = false
      let updated: [ToolResultPayload] = results.map { res in
        // Error exemption: never drop or compact tool error output.
        guard !res.isError else { return res }
        let rawBytes = res.content.utf8.count
        guard rawBytes >= minBytesToCompact,
          !res.content.hasPrefix("[Compacted earlier "),
          !res.content.hasPrefix("[EVICTED BY TOKEN SAVER")
        else {
          return res
        }
        let digest = firstMeaningfulDigest(in: res.content)
        let spillRelPath = workspacePath.flatMap { ws in
          persistSpillFile(
            content: res.content,
            toolName: res.toolName,
            toolCallID: res.toolCallID,
            workspacePath: ws
          )
        }
        let stub: String
        if res.toolName == "Read" {
          if let spillRelPath {
            stub = "[EVICTED BY TOKEN SAVER — NOT SOURCE CONTENT: earlier Read output (\(ByteFormatter.format(rawBytes))) was removed from context and saved to \(spillRelPath). Do NOT quote or verify facts from this stub; call Read(path: \"\(spillRelPath)\", offset, limit) to inspect exact lines.]"
          } else {
            stub = "[EVICTED BY TOKEN SAVER — NOT SOURCE CONTENT: earlier Read output (\(ByteFormatter.format(rawBytes))) was removed from context. Do NOT quote or verify facts from this stub; re-run Read with offset/limit to inspect exact lines.]"
          }
        } else if let spillRelPath {
          stub = "[EVICTED BY TOKEN SAVER — NOT SOURCE CONTENT: earlier \(res.toolName) output (\(ByteFormatter.format(rawBytes))) saved to \(spillRelPath) | First line preview: \"\(digest)\" | Do NOT cite as complete output; call Read(path: \"\(spillRelPath)\", offset, limit) to inspect.]"
        } else {
          stub = "[EVICTED BY TOKEN SAVER — NOT SOURCE CONTENT: earlier \(res.toolName) output (\(ByteFormatter.format(rawBytes))) omitted | First line preview: \"\(digest)\"; re-run if needed.]"
        }
        let saved = max(0, rawBytes - stub.utf8.count)
        if saved > 0 {
          reclaimed += saved
          changed = true
          return ToolResultPayload(
            toolCallID: res.toolCallID,
            toolName: res.toolName,
            content: stub,
            isError: res.isError
          )
        }
        return res
      }
      if changed {
        wireMessages[idx] = .toolResults(updated)
      }
    }
    return reclaimed
  }

  private static func firstMeaningfulDigest(in content: String, maxChars: Int = 96) -> String {
    let firstLine = content
      .split(separator: "\n", omittingEmptySubsequences: true)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { !$0.isEmpty } ?? ""
    let singleLine = firstLine.replacingOccurrences(of: "\"", with: "'")
    if singleLine.count <= maxChars {
      return singleLine
    }
    return String(singleLine.prefix(maxChars)) + "…"
  }

  private static func persistSpillFile(
    content: String,
    toolName: String,
    toolCallID: String,
    workspacePath: String
  ) -> String? {
    guard !workspacePath.isEmpty else { return nil }
    let fm = FileManager.default
    let dirURL = URL(fileURLWithPath: workspacePath, isDirectory: true)
      .appendingPathComponent(spillRelativeDirectory, isDirectory: true)
    do {
      try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
      let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
      let safeTool = toolName.unicodeScalars.filter { allowed.contains($0) }.map(String.init).joined()
      let safeID = toolCallID.unicodeScalars.filter { allowed.contains($0) }.map(String.init).joined()
      let fileName = "\(safeID.isEmpty ? UUID().uuidString : String(safeID.prefix(40)))-\(safeTool.isEmpty ? "tool" : safeTool).txt"
      let fileURL = dirURL.appendingPathComponent(fileName)
      try Data(content.utf8).write(to: fileURL, options: .atomic)
      return "\(spillRelativeDirectory)/\(fileName)"
    } catch {
      return nil
    }
  }
}

/// Pure repeated-call detector that catches stuck tool loops without imposing a low hard step ceiling.
public struct ToolLoopDetector: Sendable {
  public enum Action: Sendable, Equatable {
    case ok
    case nudge(toolName: String, repeats: Int)
    case halt(toolName: String, repeats: Int)
  }

  private var lastSignature: String?
  private var consecutiveRepeats: Int = 0
  public let nudgeThreshold: Int
  public let haltThreshold: Int

  public init(nudgeThreshold: Int = 3, haltThreshold: Int = 5) {
    self.nudgeThreshold = max(2, nudgeThreshold)
    self.haltThreshold = max(self.nudgeThreshold + 1, haltThreshold)
  }

  public mutating func recordWave(_ calls: [ToolCallRequest]) -> Action {
    guard !calls.isEmpty else {
      lastSignature = nil
      consecutiveRepeats = 0
      return .ok
    }
    let signature = calls
      .map { "\($0.name)|\($0.argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines))" }
      .sorted()
      .joined(separator: "||")
    let primaryTool = calls[0].name

    if signature == lastSignature {
      consecutiveRepeats += 1
    } else {
      lastSignature = signature
      consecutiveRepeats = 1
    }

    if consecutiveRepeats >= haltThreshold {
      return .halt(toolName: primaryTool, repeats: consecutiveRepeats)
    }
    if consecutiveRepeats == nudgeThreshold {
      return .nudge(toolName: primaryTool, repeats: consecutiveRepeats)
    }
    return .ok
  }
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

public typealias ToolApprovalHandler = @Sendable (ToolApprovalRequest) async -> ToolApprovalDecision

/// Optional, side-effect-free observer fed with per-request traffic signals (first-token
/// latency, 429/529/5xx failures) so the app can surface how busy a model looks right now.
/// The loop never waits on it; it is purely informational.
public typealias LLMTrafficObserver = @Sendable (_ provider: String, _ model: String, _ signal: ModelBusynessTracker.Signal) -> Void

public enum NativeAgentEngine {
  /// Runs a full pure-Swift multi-turn coding agent loop (zero Node) with `ParallelToolScheduler`,
  /// `OutputCompactor`, optional `SteeringInbox`, mode-based `ToolApprovalHandler`, and workspace tools.
  public static func runAgentLoop(
    config: DirectLLMConfig,
    workspacePath: String,
    workspaceSnapshot: WorkspaceSnapshot?,
    history: [ChatMessage],
    attachedImages: [AttachedImagePayload] = [],
    steeringInbox: SteeringInbox? = nil,
    approvalHandler: ToolApprovalHandler? = nil,
    personalization: String? = nil,
    activePluginInstructions: [String] = [],
    memories: [NativeMemoryEntry] = [],
    tokenMode: TokenOptimizationMode,
    interactionMode: AgentInteractionMode,
    maxTurns: Int? = 64,
    parentSessionID: String? = nil,
    allowSubagentSpawn: Bool = false,
    maxConcurrentSubagents: Int = SubagentCoordinator.defaultMaxConcurrent,
    subagentProfiles: [SubagentProfile]? = nil,
    sessionStore: NativeSessionStore? = nil,
    extraSystemPrompt: String? = nil,
    allowedToolNames: Set<String>? = nil,
    pathLock: WorkspacePathLock? = nil,
    cancellationRegistry: SubagentCancellationRegistry? = nil,
    streamTurn: @escaping LLMStreamTurnProvider = { cfg, sys, msgs, tools in
      DirectLLMClient.streamTurn(config: cfg, systemPrompt: sys, messages: msgs, tools: tools)
    },
    trafficObserver: LLMTrafficObserver? = nil
  ) -> AsyncThrowingStream<NativeAgentEvent, Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          var systemPrompt = NativePromptBuilder.buildSystemPrompt(
            workspacePath: workspacePath,
            workspaceSnapshot: workspaceSnapshot,
            tokenMode: tokenMode,
            interactionMode: interactionMode,
            personalization: personalization,
            activePluginInstructions: activePluginInstructions,
            memories: memories
          )
          if let extra = extraSystemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !extra.isEmpty {
            systemPrompt += "\n\n# roleInstructions\n\(extra)"
          }
          if allowSubagentSpawn {
            systemPrompt += "\n\n# concurrentSubagents\nYou have the `Agent` tool to delegate independent subtasks (up to \(maxConcurrentSubagents) concurrently). Read-only profiles (`Explore`, `Code Search`) run in parallel within a single turn."
          }
          let tools = NativeWorkspaceTools.definitions(
            for: interactionMode,
            tokenMode: tokenMode,
            includeAgentTool: allowSubagentSpawn,
            allowedToolNames: allowedToolNames
          )
          let sharedPathLock = pathLock ?? WorkspacePathLock()
          let readFileStateTracker = NativeReadFileStateTracker()
          readFileStateTracker.seedFromHistory(history, workspacePath: workspacePath)
          let todoTracker = NativeTodoTracker()
          todoTracker.seedFromHistory(history)
          let subagentLimiter = AsyncConcurrencyLimiter(maxConcurrent: maxConcurrentSubagents)

          var wireMessages: [AgentWireMessage] = history.compactMap { msg in
            switch msg.role {
            case .user:
              var text = msg.text
              if let note = ChatAttachment.wireNote(for: msg.attachments) {
                text = text.isEmpty ? note : "\(text)\n\n\(note)"
              }
              return .user(text)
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
          var sessionApprovedTools: Set<String> = []
          var loopDetector = ToolLoopDetector()

          while maxTurns.map({ totalTurns < $0 }) ?? true {
            try Task.checkCancellation()
            totalTurns += 1
            continuation.yield(.status(totalTurns == 1 ? "Thinking…" : "Step \(totalTurns)…"))

            var turnText = ""
            var turnToolCalls: [ToolCallRequest] = []
            var turnStopReason: String?

            let stream = streamTurn(config, systemPrompt, wireMessages, tools)
            // Time-to-first-token: measured from request start to the first content/reasoning/tool
            // event. Fed to the traffic observer (if any) once per request.
            let requestStartedAt = Date()
            var recordedFirstToken = false
            for try await event in stream {
              try Task.checkCancellation()
              if !recordedFirstToken {
                switch event {
                case .textDelta, .reasoningDelta, .toolCallStarted, .toolCall:
                  if let observer = trafficObserver {
                    observer(config.provider.rawValue, config.model, .firstToken(ttft: Date().timeIntervalSince(requestStartedAt)))
                  }
                  recordedFirstToken = true
                case .usage, .completed:
                  break
                }
              }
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
              case .completed(let reason):
                if let reason, !reason.isEmpty {
                  turnStopReason = reason
                }
              }
            }

            if let reason = turnStopReason, reason == "max_tokens" || reason == "length" {
              let notice = "\n\n> ⚠️ **Output truncated (`stop_reason: \(reason)`)**: The model reached its output token limit before finishing. Review the ending and ask it to continue if needed."
              turnText += notice
              continuation.yield(.textDelta(notice))
            }

            guard !turnToolCalls.isEmpty else {
              if turnText.utf8.count >= 1200 {
                let findings = GenerationIntegrityChecker.inspect(turnText)
                if let advisory = GenerationIntegrityChecker.advisoryBanner(for: findings) {
                  continuation.yield(.textDelta("\n\n---\n> " + advisory.replacingOccurrences(of: "\n", with: "\n> ")))
                }
              }
              continuation.yield(.finished(turns: totalTurns, toolCalls: totalToolsExecuted))
              continuation.finish()
              return
            }

            // Record assistant turn with requested tool calls
            wireMessages.append(.assistant(text: turnText, toolCalls: turnToolCalls))

            // Evaluate risk & mode-based approval gate before executing the tool wave
            var approvedCalls: [ToolCallRequest] = []
            var explicitlyApprovedExternalIDs = Set<String>()
            var preRejectedResults: [String: NativeToolExecutionResult] = [:]

            for req in turnToolCalls {
              let risk = NativeWorkspaceTools.classifyRisk(request: req, workspacePath: workspacePath)
              if case .blocked(let reason) = risk {
                let record = ToolCallRecord(
                  toolName: req.name,
                  summary: NativeWorkspaceTools.makeApprovalRequest(for: req, risk: risk).summary,
                  rawOutput: "Blocked: \(reason)",
                  compactedOutput: "Blocked: \(reason)",
                  exitCode: 1
                )
                preRejectedResults[req.id] = NativeToolExecutionResult(record: record, isError: true)
                continue
              }

              if NativeWorkspaceTools.requiresApproval(risk: risk, mode: interactionMode),
                !sessionApprovedTools.contains(req.name),
                let approvalHandler
              {
                let approvalReq = NativeWorkspaceTools.makeApprovalRequest(for: req, risk: risk)
                continuation.yield(.status("Waiting for approval: \(req.name)…"))
                let decision = await approvalHandler(approvalReq)
                try Task.checkCancellation()
                switch decision {
                case .allowOnce:
                  approvedCalls.append(req)
                  explicitlyApprovedExternalIDs.insert(req.id)
                case .allowForSession:
                  sessionApprovedTools.insert(req.name)
                  approvedCalls.append(req)
                  explicitlyApprovedExternalIDs.insert(req.id)
                case .deny(let reason):
                  let msg = "User declined \(req.name) (\(approvalReq.summary))\(reason.map { ": \($0)" } ?? ".")."
                  let record = ToolCallRecord(
                    toolName: req.name,
                    summary: approvalReq.summary,
                    rawOutput: msg,
                    compactedOutput: msg,
                    exitCode: 1
                  )
                  preRejectedResults[req.id] = NativeToolExecutionResult(record: record, isError: true)
                }
              } else {
                approvedCalls.append(req)
                if sessionApprovedTools.contains(req.name) {
                  explicitlyApprovedExternalIDs.insert(req.id)
                }
              }
            }

            // Partition and execute approved tool calls wave-by-wave using ParallelToolScheduler
            var executedByID: [String: NativeToolExecutionResult] = preRejectedResults
            if !approvedCalls.isEmpty {
              let requestByID = Dictionary(uniqueKeysWithValues: approvedCalls.map { ($0.id, $0) })
              let approvedExternalSnapshot = explicitlyApprovedExternalIDs
              let scheduled = approvedCalls.map {
                NativeWorkspaceTools.scheduledCall(for: $0, workspacePath: workspacePath)
              }
              let waves = ParallelToolScheduler.partitionWaves(scheduled, mode: tokenMode)
              let batchLabel = approvedCalls.count == 1
                ? "Running \(approvedCalls[0].name)…"
                : "Running \(approvedCalls.count) tools across \(waves.count) wave\(waves.count == 1 ? "" : "s")…"
              continuation.yield(.status(batchLabel))

              let executed = try await ParallelToolScheduler.execute(scheduled, mode: tokenMode) { call in
                guard let req = requestByID[call.id] else {
                  return NativeToolExecutionResult(
                    record: ToolCallRecord(toolName: call.toolName, summary: "", rawOutput: "Missing tool request", compactedOutput: "Missing tool request", exitCode: 1),
                    isError: true
                  )
                }
                if req.name == "Agent", allowSubagentSpawn {
                  return await SubagentCoordinator.executeSubagent(
                    request: req,
                    parentSessionID: parentSessionID ?? "native_session",
                    parentConfig: config,
                    workspacePath: workspacePath,
                    workspaceSnapshot: workspaceSnapshot,
                    interactionMode: interactionMode,
                    tokenMode: tokenMode,
                    profiles: subagentProfiles,
                    sessionStore: sessionStore,
                    pathLock: sharedPathLock,
                    limiter: subagentLimiter,
                    cancellationRegistry: cancellationRegistry,
                    streamTurn: streamTurn,
                    onUpdate: { record in
                      continuation.yield(.subagentUpdated(record))
                    }
                  )
                }
                if (req.name == "Edit" || req.name == "Write"), let lockKey = call.mutationResourceKey {
                  let allowExt = approvedExternalSnapshot.contains(req.id)
                  return await sharedPathLock.withLock(path: lockKey) {
                    await NativeWorkspaceTools.execute(
                      request: req,
                      workspacePath: workspacePath,
                      interactionMode: interactionMode,
                      tokenMode: tokenMode,
                      allowApprovedExternalPaths: allowExt,
                      readFileStateTracker: readFileStateTracker,
                      todoTracker: todoTracker
                    )
                  }
                }
                return await NativeWorkspaceTools.execute(
                  request: req,
                  workspacePath: workspacePath,
                  interactionMode: interactionMode,
                  tokenMode: tokenMode,
                  allowApprovedExternalPaths: approvedExternalSnapshot.contains(req.id),
                  readFileStateTracker: readFileStateTracker,
                  todoTracker: todoTracker
                )
              }
              for (callID, execResult) in executed {
                executedByID[callID] = execResult
              }
            }

            var toolResults: [ToolResultPayload] = []
            toolResults.reserveCapacity(turnToolCalls.count)
            for req in turnToolCalls {
              guard let execResult = executedByID[req.id] else { continue }
              totalToolsExecuted += 1
              continuation.yield(.toolResult(execResult.record))
              toolResults.append(
                ToolResultPayload(
                  toolCallID: req.id,
                  toolName: execResult.record.toolName,
                  content: execResult.record.compactedOutput,
                  isError: execResult.isError
                )
              )
            }

            wireMessages.append(.toolResults(toolResults))

            if tokenMode == .saver {
              let reclaimed = WireHistoryCompactor.compactOldToolResults(
                in: &wireMessages,
                workspacePath: workspacePath
              )
              if reclaimed > 0 {
                continuation.yield(.microcompacted(bytesReclaimed: reclaimed))
              }
            }

            switch loopDetector.recordWave(turnToolCalls) {
            case .ok:
              break
            case .nudge(let toolName, let repeats):
              // Surface the nudge so the app-level model cascade can count consecutive nudges.
              continuation.yield(.loopNudged(toolName: toolName, repeats: repeats))
              wireMessages.append(
                .user(
                  "System note: You invoked \(toolName) with identical arguments \(repeats) times in a row. Change strategy, inspect a different target, or summarize your findings for the user."
                )
              )
            case .halt(let toolName, let repeats):
              continuation.yield(.loopDetected(toolName: toolName, repeats: repeats))
              continuation.yield(.finished(turns: totalTurns, toolCalls: totalToolsExecuted))
              continuation.finish()
              return
            }

            if let steeringInbox {
              let steered = await steeringInbox.drain()
              for note in steered {
                wireMessages.append(.user(note))
              }
            }
          }

          continuation.yield(.turnLimitReached(turns: totalTurns))
          continuation.yield(.finished(turns: totalTurns, toolCalls: totalToolsExecuted))
          continuation.finish()
        } catch {
          // Surface traffic-relevant failures to the observer before propagating, so the UI's
          // busyness reading reflects throttling even when the loop itself gives up.
          if let observer = trafficObserver {
            if let llmError = error as? DirectLLMError {
              switch llmError {
              case .httpStatus(let code, _, let retryAfter) where code == 429:
                observer(config.provider.rawValue, config.model, .rateLimited(retryAfter: retryAfter))
              case .httpStatus(let code, _, _) where code == 529 || (500...504).contains(code):
                observer(config.provider.rawValue, config.model, .overloaded)
              default:
                break
              }
            }
          }
          continuation.finish(throwing: error)
        }
      }

      continuation.onTermination = { _ in
        task.cancel()
      }
    }
  }
}
