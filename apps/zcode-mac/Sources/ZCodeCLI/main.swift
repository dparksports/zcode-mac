import Foundation
import ZCodeCore

@main
struct ZCodeSwiftCLI {
  static func main() {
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

    default:
      printUsage()
      exit(1)
    }
  }

  static func printUsage() {
    print(
      """
      zcode-swift — Native macOS Swift Token Saver CLI

      Commands:
        outline <file>        Extract structural symbols and line ranges
        snapshot [dir]        Generate ≤1 KB 2-level workspace layout & scripts snapshot
        compact [--fail]      Compact stdin command output (ANSI/spinner strip + error hydration)
        benchmark [dir]       Analyze ~/.zcode/cli/rollout/model-io-*.jsonl telemetry
      """
    )
  }
}
