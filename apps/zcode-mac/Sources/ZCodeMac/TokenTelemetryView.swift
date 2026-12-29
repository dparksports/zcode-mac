import SwiftUI
import ZCodeCore

struct TokenTelemetryView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Bindable var viewModel: AppViewModel

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        HStack {
          VStack(alignment: .leading, spacing: 3) {
            Text("Token Telemetry")
              .font(.system(size: 20, weight: .semibold))
            Text("Live analysis of ~/.zcode/cli/rollout/model-io-*.jsonl (\(viewModel.benchmarkReport.sessions.count) recent sessions)")
              .font(.system(size: 12.5))
              .foregroundStyle(.secondary)
          }
          Spacer()
          Button {
            viewModel.refreshBenchmark()
          } label: {
            Label("Refresh", systemImage: "arrow.clockwise")
          }
          .controlSize(.regular)
        }

        // 4 Apple HIG Metric Cards
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 12)], spacing: 12) {
          kpiCard(
            title: "Prompt Cache Hit",
            value: String(format: "%.1f%%", viewModel.benchmarkReport.cacheHitRate * 100),
            detail: "\(ByteFormatter.formatTokens(viewModel.benchmarkReport.totalCacheReadTokens)) cached tokens",
            accent: .green
          )
          kpiCard(
            title: "Turns / Actions",
            value: "\(viewModel.benchmarkReport.totalTurns) / \(viewModel.benchmarkReport.totalLogicalActions)",
            detail: String(format: "%.2fx batching ratio", viewModel.benchmarkReport.batchingRatio),
            accent: .blue
          )
          kpiCard(
            title: "Tool Payload",
            value: ByteFormatter.format(viewModel.benchmarkReport.totalToolBytes),
            detail: "\(viewModel.benchmarkReport.toolBreakdown.count) active tools",
            accent: .orange
          )
          kpiCard(
            title: "Billable Input",
            value: ByteFormatter.formatTokens(viewModel.benchmarkReport.totalInputTokens),
            detail: "\(ByteFormatter.formatTokens(viewModel.benchmarkReport.totalOutputTokens)) output tokens",
            accent: .purple
          )
        }

        // Tool Payload Breakdown
        GroupBox("Tool Output Footprint (Top Consumers)") {
          if viewModel.benchmarkReport.toolBreakdown.isEmpty {
            Text("No rollout logs found yet in ~/.zcode/cli/rollout/.")
              .font(.system(size: 12.5))
              .foregroundStyle(.secondary)
              .padding(12)
          } else {
            let maxBytes = max(1, viewModel.benchmarkReport.toolBreakdown.first?.totalBytes ?? 1)
            VStack(spacing: 10) {
              ForEach(viewModel.benchmarkReport.toolBreakdown.prefix(10)) { metric in
                VStack(alignment: .leading, spacing: 4) {
                  HStack {
                    Text(metric.toolName)
                      .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    Spacer()
                    Text("\(metric.callCount) calls · \(ByteFormatter.format(metric.totalBytes))")
                      .font(.system(size: 12))
                      .foregroundStyle(.secondary)
                      .monospacedDigit()
                  }
                  GeometryReader { geo in
                    let fraction = max(0.02, Double(metric.totalBytes) / Double(maxBytes))
                    RoundedRectangle(cornerRadius: 4)
                      .fill(Color.accentColor.opacity(0.14))
                      .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 4)
                          .fill(Color.accentColor)
                          .frame(width: geo.size.width * fraction)
                      }
                  }
                  .frame(height: 7)
                }
              }
            }
            .padding(8)
          }
        }

        // Recent Sessions Table
        GroupBox("Recent Sessions") {
          VStack(spacing: 0) {
            if viewModel.benchmarkReport.sessions.isEmpty {
              Text("No recent sessions recorded yet.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
                .padding(.horizontal, 8)
            } else {
              HStack {
                Text("Session")
                  .help("Saved conversation log from your Mac.")
                Spacer()
                Text("Turns")
                  .frame(width: 72, alignment: .trailing)
                  .help("Number of back-and-forth steps the assistant took.")
                Text("Batching")
                  .frame(width: 64, alignment: .trailing)
                  .help("Average actions grouped into each step (higher means fewer round-trips).")
                Text("Reused")
                  .frame(width: 62, alignment: .trailing)
                  .help("Percentage of context reused from memory instead of re-sent (higher saves tokens and cost).")
                Text("Tool Data")
                  .frame(width: 76, alignment: .trailing)
                  .help("Total size of file reads and command outputs processed in this session.")
              }
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(.secondary)
              .padding(.vertical, 6)
              .padding(.horizontal, 8)

              Divider()

              ForEach(viewModel.benchmarkReport.sessions) { session in
                HStack {
                  Text(session.fileName)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(session.fileName)
                  Spacer()
                  Text("\(session.turns) turns")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 72, alignment: .trailing)
                  Text(String(format: "%.2fx", session.batchingRatio))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 64, alignment: .trailing)
                  Text(String(format: "%.1f%%", session.cacheHitRate * 100))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.green)
                    .monospacedDigit()
                    .frame(width: 62, alignment: .trailing)
                  Text(ByteFormatter.format(session.totalToolBytes))
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .frame(width: 76, alignment: .trailing)
                }
                .padding(.vertical, 7)
                .padding(.horizontal, 8)
                if session.id != viewModel.benchmarkReport.sessions.last?.id {
                  Divider()
                }
              }
            }
          }
        }
      }
      .padding(24)
    }
    .background(ZCodeTheme.canvasBackground(colorScheme))
  }

  private func kpiCard(title: String, value: String, detail: String, accent: Color) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
      Text(value)
        .font(.system(size: 24, weight: .semibold))
        .monospacedDigit()
        .foregroundStyle(accent)
      Text(detail)
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(14)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color(nsColor: .controlBackgroundColor))
        .overlay(
          RoundedRectangle(cornerRadius: 12)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    )
  }
}
