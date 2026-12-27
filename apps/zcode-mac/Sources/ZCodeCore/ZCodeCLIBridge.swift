import Foundation

public struct CLIBridgeEndpoint: Sendable, Equatable {
  public let executablePath: String
  public let prefixArgs: [String]
  public let label: String

  public init(executablePath: String, prefixArgs: [String], label: String) {
    self.executablePath = executablePath
    self.prefixArgs = prefixArgs
    self.label = label
  }
}

public enum CLIBridgeEvent: Sendable {
  case textDelta(String)
  case toolResult(ToolCallRecord)
  case status(String)
  case finished(exitCode: Int32)
}

/// Discovers and bridges to ZCode's local CLI (`zcode` binary or bundled `zcode.cjs`)
/// without shipping Electron or Chromium.
public enum ZCodeCLIBridge {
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

    // 2. Local repo / installed app bundled `zcode.cjs` paired with local Node
    var cjsCandidates: [String] = []
    if let workspacePath {
      cjsCandidates.append("\(workspacePath)/apps/zcode-cli/packages/cli/dist/zcode.cjs")
      cjsCandidates.append("\(workspacePath)/packages/desktop/bundled-agents/darwin-arm64/glm/zcode.cjs")
    }
    cjsCandidates.append("/Applications/ZCode.app/Contents/Resources/glm/zcode.cjs")
    cjsCandidates.append("/Applications/ZCode Preview.app/Contents/Resources/glm/zcode.cjs")

    let nodeCandidates = [
      "\(home)/.local/share/mise/shims/node",
      "/opt/homebrew/bin/node",
      "/usr/local/bin/node",
    ]
    if let nodePath = nodeCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
      for cjs in cjsCandidates where fm.fileExists(atPath: cjs) {
        return CLIBridgeEndpoint(
          executablePath: nodePath,
          prefixArgs: [cjs],
          label: URL(fileURLWithPath: cjs).lastPathComponent
        )
      }
    }

    return nil
  }

  public static func runPrompt(
    endpoint: CLIBridgeEndpoint,
    prompt: String,
    workspacePath: String,
    tokenMode: TokenOptimizationMode,
    toolSearchMode: ToolSearchMode
  ) -> AsyncThrowingStream<CLIBridgeEvent, Error> {
    AsyncThrowingStream { continuation in
      let process = Process()
      process.executableURL = URL(fileURLWithPath: endpoint.executablePath)
      var args = endpoint.prefixArgs
      args.append(contentsOf: [
        "--prompt", prompt,
        "--output-format", "stream-json",
        "--toolsearch-mode", toolSearchMode.rawValue,
      ])
      process.arguments = args
      process.currentDirectoryURL = URL(fileURLWithPath: workspacePath)

      var env = ProcessInfo.processInfo.environment
      let home = FileManager.default.homeDirectoryForCurrentUser.path
      let extraPath = "\(home)/.local/share/mise/shims:\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin"
      env["PATH"] = "\(extraPath):\(env["PATH"] ?? "/usr/bin:/bin")"
      env["ZCODE_TOKEN_OPTIMIZATION_MODE"] = tokenMode.rawValue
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
