import Foundation

public struct CLIBridgeEndpoint: Sendable, Equatable {
  public let executablePath: String
  public let prefixArgs: [String]
  public let label: String
  public let environmentOverrides: [String: String]

  public init(
    executablePath: String,
    prefixArgs: [String],
    label: String,
    environmentOverrides: [String: String] = [:]
  ) {
    self.executablePath = executablePath
    self.prefixArgs = prefixArgs
    self.label = label
    self.environmentOverrides = environmentOverrides
  }
}

public enum CLIBridgeEvent: Sendable {
  case textDelta(String)
  case toolResult(ToolCallRecord)
  case status(String)
  case finished(exitCode: Int32)
}

/// Optional subprocess bridge to ZCode's local CLI (`zcode` binary or bundled `zcode.cjs`).
/// ZCode Mac now defaults to the zero-Node Pure Swift Agent (`NativeAgentEngine`);
/// this bridge remains available as an opt-in backend and resolves direct Node binaries
/// instead of workspace-sensitive `mise` shims.
public enum ZCodeCLIBridge {
  /// Resolves a direct Node executable (or ZCode.app's embedded Electron Node) before ever
  /// falling back to `~/.local/share/mise/shims/node`.
  /// 修复原因：此前把 `~/.local/share/mise/shims/node` 排在首位，当用户切换到没有 `mise.toml`
  /// 的外部工作区且本机未设置全局 mise node 默认版本时，shim 会以工作区 cwd 启动并直接报
  /// `mise ERROR No version is set for shim: node`。改为优先选择真实二进制路径。
  public static func resolveNodeExecutable(
    home: String = FileManager.default.homeDirectoryForCurrentUser.path
  ) -> (path: String, envOverrides: [String: String])? {
    let fm = FileManager.default

    // 1. Direct mise install (`latest` symlink, then highest installed version directory)
    let miseLatest = "\(home)/.local/share/mise/installs/node/latest/bin/node"
    if fm.isExecutableFile(atPath: miseLatest) {
      return (miseLatest, [:])
    }
    if let bestMise = highestVersionedNode(under: "\(home)/.local/share/mise/installs/node", suffix: "bin/node") {
      return (bestMise, [:])
    }

    // 2. Direct nvm / fnm installs
    if let bestNvm = highestVersionedNode(under: "\(home)/.nvm/versions/node", suffix: "bin/node") {
      return (bestNvm, [:])
    }
    if let bestFnm = highestVersionedNode(under: "\(home)/.local/share/fnm/node-versions", suffix: "installation/bin/node") {
      return (bestFnm, [:])
    }

    // 3. System / Homebrew binaries
    for path in ["/opt/homebrew/bin/node", "/usr/local/bin/node"] where fm.isExecutableFile(atPath: path) {
      return (path, [:])
    }

    // 4. Existing ZCode.app embedded Electron-as-Node runtime (if installed)
    for appBin in [
      "/Applications/ZCode.app/Contents/MacOS/ZCode",
      "/Applications/ZCode Preview.app/Contents/MacOS/ZCode Preview",
    ] where fm.isExecutableFile(atPath: appBin) {
      return (appBin, ["ELECTRON_RUN_AS_NODE": "1"])
    }

    // 5. Last-resort fallback: mise shim (only when no direct runtime exists)
    let miseShim = "\(home)/.local/share/mise/shims/node"
    if fm.isExecutableFile(atPath: miseShim) {
      return (miseShim, [:])
    }

    return nil
  }

  private static func highestVersionedNode(under directory: String, suffix: String) -> String? {
    let fm = FileManager.default
    guard let entries = try? fm.contentsOfDirectory(atPath: directory) else { return nil }
    let candidates = entries
      .filter { !$0.hasPrefix(".") }
      .sorted { $0.localizedStandardCompare($1) == .orderedDescending }
    for entry in candidates {
      let candidatePath = "\(directory)/\(entry)/\(suffix)"
      if fm.isExecutableFile(atPath: candidatePath) {
        return candidatePath
      }
    }
    return nil
  }

  public static func discoverEndpoint(workspacePath: String? = nil) -> CLIBridgeEndpoint? {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path

    // 1. Standalone `zcode` CLI binary in common user/system locations
    let directBinaries = [
      "\(home)/.local/bin/zcode",
      "/opt/homebrew/bin/zcode",
      "/usr/local/bin/zcode",
    ]
    for path in directBinaries where fm.isExecutableFile(atPath: path) {
      return CLIBridgeEndpoint(executablePath: path, prefixArgs: [], label: path)
    }

    // 2. Local repo / installed app bundled `zcode.cjs` paired with a direct Node binary
    var cjsCandidates: [String] = []
    if let workspacePath {
      cjsCandidates.append("\(workspacePath)/apps/zcode-cli/packages/cli/dist/zcode.cjs")
      cjsCandidates.append("\(workspacePath)/packages/desktop/bundled-agents/darwin-arm64/glm/zcode.cjs")
    }
    cjsCandidates.append("/Applications/ZCode.app/Contents/Resources/glm/zcode.cjs")
    cjsCandidates.append("/Applications/ZCode Preview.app/Contents/Resources/glm/zcode.cjs")

    if let runtime = resolveNodeExecutable(home: home) {
      for cjs in cjsCandidates where fm.fileExists(atPath: cjs) {
        return CLIBridgeEndpoint(
          executablePath: runtime.path,
          prefixArgs: [cjs],
          label: URL(fileURLWithPath: cjs).lastPathComponent,
          environmentOverrides: runtime.envOverrides
        )
      }
    }

    return nil
  }

  /// Argument list appended after the endpoint's prefix args for a headless prompt (single source, unit-tested).
  /// `--mode` is always sent because ZCode's CLI runs `--prompt` as `yolo` unless told otherwise.
  public static func promptArguments(
    prompt: String,
    toolSearchMode: ToolSearchMode,
    interactionMode: AgentInteractionMode
  ) -> [String] {
    [
      "--prompt", prompt,
      "--mode", interactionMode.cliPermissionMode,
      "--output-format", "stream-json",
      "--toolsearch-mode", toolSearchMode.rawValue,
    ]
  }

  public static func runPrompt(
    endpoint: CLIBridgeEndpoint,
    prompt: String,
    workspacePath: String,
    tokenMode: TokenOptimizationMode,
    toolSearchMode: ToolSearchMode,
    interactionMode: AgentInteractionMode
  ) -> AsyncThrowingStream<CLIBridgeEvent, Error> {
    AsyncThrowingStream { continuation in
      let process = Process()
      process.executableURL = URL(fileURLWithPath: endpoint.executablePath)
      var args = endpoint.prefixArgs
      args.append(
        contentsOf: promptArguments(
          prompt: prompt,
          toolSearchMode: toolSearchMode,
          interactionMode: interactionMode
        )
      )
      process.arguments = args
      process.currentDirectoryURL = URL(fileURLWithPath: workspacePath)

      var env = ProcessInfo.processInfo.environment
      env["PATH"] = NativeShellRunner.buildEnhancedPATH(existing: env["PATH"])
      env["ZCODE_TOKEN_OPTIMIZATION_MODE"] = tokenMode.rawValue
      for (k, v) in endpoint.environmentOverrides {
        env[k] = v
      }
      process.environment = env

      let stdoutPipe = Pipe()
      let stderrPipe = Pipe()
      process.standardOutput = stdoutPipe
      process.standardError = stderrPipe

      let task = Task.detached {
        do {
          try process.run()
          var emittedText = false
          for try await line in stdoutPipe.fileHandleForReading.bytes.lines {
            try Task.checkCancellation()
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.first == "{",
              let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            {
              if let delta = extractStreamText(from: json) {
                emittedText = true
                continuation.yield(.textDelta(delta))
              } else if let status = json["type"] as? String {
                continuation.yield(.status(status))
              }
            } else {
              emittedText = true
              continuation.yield(.textDelta(trimmed + "\n"))
            }
          }

          process.waitUntilExit()
          if !emittedText {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            if let errText = String(data: errData, encoding: .utf8), !errText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
              let compacted = OutputCompactor.compact(
                stdout: "",
                stderr: errText,
                exitCode: process.terminationStatus,
                workspacePath: workspacePath
              )
              continuation.yield(.textDelta(compacted.compactedText))
            }
          }
          continuation.yield(.finished(exitCode: process.terminationStatus))
          continuation.finish()
        } catch {
          if process.isRunning { process.terminate() }
          continuation.finish(throwing: error)
        }
      }

      continuation.onTermination = { _ in
        task.cancel()
        if process.isRunning { process.terminate() }
      }
    }
  }

  private static func extractStreamText(from json: [String: Any]) -> String? {
    if let delta = json["delta"] as? String, !delta.isEmpty { return delta }
    if let text = json["text"] as? String, !text.isEmpty { return text }
    if let content = json["content"] as? String, !content.isEmpty { return content }
    if let event = json["event"] as? [String: Any] {
      if let text = event["text"] as? String { return text }
      if let delta = event["delta"] as? [String: Any], let text = delta["text"] as? String {
        return text
      }
    }
    return nil
  }
}
