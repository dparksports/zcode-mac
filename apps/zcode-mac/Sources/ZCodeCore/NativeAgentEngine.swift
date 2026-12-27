import Foundation

public enum NativeShellRunner {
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
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["PATH"] = "\(home)/.local/share/mise/shims:\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:\(env["PATH"] ?? "/usr/bin:/bin")"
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

public enum NativePromptBuilder {
  public static func buildSystemPrompt(
    workspaceSnapshot: WorkspaceSnapshot?,
    tokenMode: TokenOptimizationMode
  ) -> String {
    var parts: [String] = [
      "You are ZCode, an expert coding assistant running natively on macOS.",
    ]
    if tokenMode == .saver {
      parts.append(
        """
        # Token & cache hygiene
        - Prefer structural outlines and targeted line slices over full-file reads.
        - Batch independent read-only inspections or disjoint file edits in a single turn.
        - Keep responses concise and cite exact file paths and line numbers.
        """
      )
      if let snapshot = workspaceSnapshot {
        parts.append("# workspaceLayout\n\(snapshot.text)")
      }
    }
    return parts.joined(separator: "\n\n")
  }
}
