import Foundation
import ZCodeCore

@main
struct ZCodeSwiftCLI {
  static func main() async {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let subcommand = args.first else {
      printUsage()
      return
    }

    switch subcommand {
    case "outline":
      guard args.count >= 2 else {
        fputs("Usage: zcode-swift outline <file>\n", stderr)
        exit(1)
      }
      let url = URL(fileURLWithPath: args[1]).standardizedFileURL
      do {
        let result = try StructuralOutliner.outlineFile(at: url)
        print(result.renderedText)
        fputs("\n[saved \(ByteFormatter.format(result.savedBytes)) vs raw \(ByteFormatter.format(result.rawBytes))]\n", stderr)
      } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        exit(1)
      }

    case "snapshot":
      let path = args.count >= 2 ? args[1] : FileManager.default.currentDirectoryPath
      let snapshot = WorkspaceSnapshotter.capture(workspacePath: path)
      print(snapshot.text)
      fputs("\n[\(snapshot.byteCount) bytes]\n", stderr)

    case "compact":
      let input = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
      let exitCode: Int32 = args.contains("--fail") ? 1 : 0
      let workspace = FileManager.default.currentDirectoryPath
      let compacted = OutputCompactor.compact(
        stdout: input,
        stderr: "",
        exitCode: exitCode,
        workspacePath: workspace
      )
      print(compacted.compactedText)
      fputs("\n[raw \(ByteFormatter.format(compacted.rawBytes)) → compacted \(ByteFormatter.format(compacted.compactedBytes)), folded \(compacted.foldedPassLines) lines]\n", stderr)

    case "benchmark":
      let dirURL = args.count >= 2
        ? URL(fileURLWithPath: args[1], isDirectory: true)
        : TokenBenchmarkAnalyzer.defaultRolloutDirectory
      let report = TokenBenchmarkAnalyzer.analyzeDirectory(dirURL)
      print("ZCode Native Token Benchmark (\(report.sessions.count) sessions)")
      print("  Turns:           \(report.totalTurns)")
      print("  Logical actions: \(report.totalLogicalActions)")
      print(String(format: "  Batching ratio:  %.2fx", report.batchingRatio))
      print(String(format: "  Cache hit rate:  %.1f%%", report.cacheHitRate * 100))
      print("  Input tokens:    \(ByteFormatter.formatTokens(report.totalInputTokens))")
      print("  Cache read:      \(ByteFormatter.formatTokens(report.totalCacheReadTokens))")
      print("  Tool payload:    \(ByteFormatter.format(report.totalToolBytes))")
      for metric in report.toolBreakdown.prefix(8) {
        print("    - \(metric.toolName): \(ByteFormatter.format(metric.totalBytes)) (\(metric.callCount) calls)")
      }

    case "pdf":
      guard args.count >= 2 else {
        fputs("Usage: zcode-swift pdf <file> [startPage] [maxPages]\n", stderr)
        exit(1)
      }
      let url = URL(fileURLWithPath: args[1]).standardizedFileURL
      let startPage = args.count >= 3 ? (Int(args[2]) ?? 1) : 1
      let maxPages = args.count >= 4 ? (Int(args[3]) ?? 20) : 20
      do {
        let result = try NativePDFExtractor.extractText(
          from: url,
          startPage: startPage,
          maxPages: maxPages,
          maxBytes: 64_000
        )
        print(result.text)
        fputs(
          "\n[pages \(result.startPage)-\(result.endPage)/\(result.pageCount), ocr=\(result.ocrPagesCount), truncated=\(result.wasTruncated), source=\(ByteFormatter.format(result.sourceBytes))]\n",
          stderr
        )
      } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        exit(1)
      }

    case "ocr":
      guard args.count >= 2 else {
        fputs("Usage: zcode-swift ocr <image-file>\n", stderr)
        exit(1)
      }
      let url = URL(fileURLWithPath: args[1]).standardizedFileURL
      do {
        let result = try NativeImageOCR.extractText(from: url, maxBytes: 64_000)
        print(result.text)
        fputs(
          "\n[\(result.width)x\(result.height), truncated=\(result.wasTruncated), source=\(ByteFormatter.format(result.sourceBytes))]\n",
          stderr
        )
      } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        exit(1)
      }

    case "browsers":
      let found = InstalledBrowser.detectInstalled()
      if found.isEmpty {
        print("No supported macOS browsers detected.")
      } else {
        for browser in found {
          let cap = browser.supportsAppleScriptRead ? "open + tab-read" : "open only"
          print("- \(browser.displayName) (\(browser.bundleID)) [\(cap)]")
        }
      }

    case "websearch":
      let query = args.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !query.isEmpty else {
        fputs("Usage: zcode-swift websearch <query>\n", stderr)
        exit(1)
      }
      do {
        let preferred = resolvedAppDefaults().string(forKey: "zcode.mac.preferredBrowser")
        print(try await NativeWebTools.search(query: query, preferredBrowserRaw: preferred))
      } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        exit(1)
      }

    case "webfetch":
      guard args.count >= 2 else {
        fputs("Usage: zcode-swift webfetch <url>\n", stderr)
        exit(1)
      }
      do {
        let preferred = resolvedAppDefaults().string(forKey: "zcode.mac.preferredBrowser")
        print(try await NativeWebTools.fetch(urlString: args[1], preferredBrowserRaw: preferred))
      } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        exit(1)
      }

    case "ask":
      let prompt = args.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !prompt.isEmpty else {
        fputs("Usage: zcode-swift ask <prompt>\n", stderr)
        exit(1)
      }
      await runPureSwiftAsk(prompt: prompt)

    case "probe":
      await runReadOnlyLoginAndQuotaProbe()

    default:
      printUsage()
      exit(1)
    }
  }

  static func resolvedAppDefaults() -> UserDefaults {
    if Bundle.main.bundleIdentifier == "com.dparksports.zcode.mac" {
      return .standard
    }
    return UserDefaults(suiteName: "com.dparksports.zcode.mac") ?? .standard
  }

  static func runReadOnlyLoginAndQuotaProbe() async {
    let defaults = resolvedAppDefaults()
    let provider = defaults.string(forKey: "zcode.mac.directProvider")
      .flatMap(DirectProviderKind.init(rawValue:)) ?? .zaiCodingPlan
    let report = await ZCodeLoginProber.runReadOnlyProbe(provider: provider)
    print(report.formattedSummary)
    if let diag = report.quota?.diagnosticSummary {
      print("Raw diagnostics: \(diag)")
    }
  }

  static func runPureSwiftAsk(prompt: String) async {
    let workspace = FileManager.default.currentDirectoryPath
    let defaults = resolvedAppDefaults()
    let provider = defaults.string(forKey: "zcode.mac.directProvider")
      .flatMap(DirectProviderKind.init(rawValue:)) ?? .zaiCodingPlan
    let endpoint = defaults.string(forKey: "zcode.mac.directEndpoint") ?? provider.defaultEndpoint
    let model = defaults.string(forKey: "zcode.mac.directModel") ?? provider.defaultModel

    var resolvedKey = KeychainSecretStore.load(account: "direct_api_key_\(provider.rawValue)")
      ?? ZCodeNativeAuthStore.resolveEnvAPIKey(for: provider)

    if (resolvedKey ?? "").isEmpty, let oauth = provider.oauthProvider,
      let token = ZCodeNativeAuthStore.loadOAuthAccessToken(provider: oauth)
    {
      let resolver = CodingPlanPATResolver()
      resolvedKey = try? await resolver.resolvePAT(provider: oauth, loginToken: token)
    }

    guard let apiKey = resolvedKey, !apiKey.isEmpty else {
      fputs("Error: No credentials found. Sign in via ZCode Native Settings or export ANTHROPIC_API_KEY / ZAI_API_KEY / OPENAI_API_KEY.\n", stderr)
      exit(1)
    }

    let snapshot = WorkspaceSnapshotter.capture(workspacePath: workspace)
    let config = DirectLLMConfig(provider: provider, endpointURL: endpoint, model: model, apiKey: apiKey)
    let stream = NativeAgentEngine.runAgentLoop(
      config: config,
      workspacePath: workspace,
      workspaceSnapshot: snapshot,
      history: [ChatMessage(role: .user, text: prompt)],
      tokenMode: .saver,
      interactionMode: .autonomous
    )

    do {
      for try await event in stream {
        switch event {
        case .textDelta(let delta):
          print(delta, terminator: "")
          fflush(stdout)
        case .toolResult(let tool):
          fputs("\n[\(tool.toolName)] \(tool.summary) (\(tool.durationMs)ms)\n", stderr)
        case .subagentUpdated(let run):
          fputs("\n[Subagent:\(run.subagentType)] \(run.title) — \(run.status.displayName) (\(run.model))\n", stderr)
        case .turnLimitReached(let turns):
          fputs("\n[zcode-swift] Reached \(turns)-step turn limit.\n", stderr)
        case .loopDetected(let toolName, let repeats):
          fputs("\n[zcode-swift] Stopped repeated \(toolName) loop (\(repeats)x).\n", stderr)
        case .status, .reasoningDelta, .toolCallStarted, .usage, .microcompacted, .finished:
          break
        }
      }
      print("")
    } catch {
      fputs("\nError: \(error.localizedDescription)\n", stderr)
      exit(1)
    }
  }

  static func printUsage() {
    print(
      """
      zcode-swift — Pure Swift Zero-Node macOS ZCode CLI

      Commands:
        ask <prompt>          Run Pure Swift agent loop (zero Node) in current workspace
        probe                 Read-only probe of saved login state & Coding Plan quota (no secrets printed)
        outline <file>        Extract structural symbols and line ranges
        pdf <file> [p] [n]    Extract PDF text with automatic Vision OCR fallback (page p, max n pages)
        ocr <image-file>      Extract text from an image via on-device Apple Vision OCR
        browsers              List installed macOS browsers supported by WebSearch/WebFetch
        websearch <query>     Search the web natively (zero Node/Chromium)
        webfetch <url>        Fetch a web page as compact clean text
        snapshot [dir]        Generate ≤1 KB 2-level workspace layout & scripts snapshot
        compact [--fail]      Compact stdin command output (ANSI/spinner strip + error hydration)
        benchmark [dir]       Analyze ~/.zcode/cli/rollout/model-io-*.jsonl telemetry
      """
    )
  }
}
