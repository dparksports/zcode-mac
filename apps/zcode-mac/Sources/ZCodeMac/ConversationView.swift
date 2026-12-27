import Observation
import SwiftUI
import ZCodeCore

struct ConversationView: View {
  @Bindable var viewModel: AppViewModel

  var body: some View {
    VStack(spacing: 0) {
      if viewModel.messages.isEmpty {
        emptyWelcomeView
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
              ForEach(viewModel.messages) { msg in
                MessageRowView(message: msg, workspacePath: viewModel.selectedWorkspacePath)
                  .id(msg.id)
              }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
          }
          .onChange(of: viewModel.messages.count) { _, _ in
            if let lastID = viewModel.messages.last?.id {
              withAnimation(.easeOut(duration: 0.16)) {
                proxy.scrollTo(lastID, anchor: .bottom)
              }
            }
          }
        }
      }

      Divider()
      composerBar
    }
    .background(Color(nsColor: .textBackgroundColor))
  }

  private var emptyWelcomeView: some View {
    VStack(spacing: 18) {
      Spacer()
      Image(systemName: "sparkles")
        .font(.system(size: 36, weight: .light))
        .foregroundStyle(Color.accentColor)
        .padding(14)
        .background(Circle().fill(Color.accentColor.opacity(0.1)))

      VStack(spacing: 6) {
        Text("ZCode Native")
          .font(.system(size: 24, weight: .semibold))
        Text("Ludicrously fast, token-optimized ZCode — native for Apple Macs.")
          .font(.system(size: 14, weight: .medium))
          .foregroundStyle(.primary.opacity(0.85))
        Text("Zero Electron · Zero Node · Pure Swift 6 · Native Tools & Token Saver")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      }

      if viewModel.engineMode == .nativeSwiftDirect && !viewModel.hasActiveCredentials {
        HStack(spacing: 10) {
          Button {
            viewModel.startOAuthLogin(provider: .zai)
          } label: {
            Label("Sign In with Z.AI", systemImage: "person.badge.key.fill")
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.regular)

          Button {
            viewModel.importCredentialsFromSharedZCode()
          } label: {
            Label("Import ~/.zcode Login", systemImage: "square.and.arrow.down")
          }
          .controlSize(.regular)

          SettingsLink {
            Label("API Key…", systemImage: "gearshape")
          }
          .controlSize(.regular)
        }
        .padding(.top, 2)

        if let msg = viewModel.authStatusMessage {
          Text(msg).font(.system(size: 11.5)).foregroundStyle(.secondary)
        } else if let err = viewModel.authErrorMessage {
          Text(err).font(.system(size: 11.5)).foregroundStyle(.red)
        }
      }

      HStack(spacing: 10) {
        quickChip(title: "Workspace Snapshot", symbol: "folder.badge.gearshape", command: "/snapshot")
        quickChip(title: "Token Benchmark", symbol: "gauge.with.dots.needle.67percent", command: "/benchmark")
        quickChip(title: "Run Git Status", symbol: "terminal", command: "!git status -sb")
      }
      .padding(.top, 4)

      if viewModel.preferences.tokenOptimizationMode == .saver {
        HStack(spacing: 6) {
          Image(systemName: "bolt.circle.fill")
            .foregroundStyle(.green)
          Text("Token Saver active: Bash compaction, Outline tool, parallel disjoint edits, 5-min TTL microcompact")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.green.opacity(0.09)))
      }

      Spacer()
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .padding(32)
  }

  private func quickChip(title: String, symbol: String, command: String) -> some View {
    Button {
      viewModel.sendPrompt(command)
    } label: {
      Label(title, systemImage: symbol)
        .font(.system(size: 12.5, weight: .medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
          RoundedRectangle(cornerRadius: 8)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(
              RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
            )
        )
    }
    .buttonStyle(.plain)
  }

  private var composerBar: some View {
    VStack(spacing: 8) {
      if let banner = viewModel.statusBanner {
        HStack(spacing: 6) {
          ProgressView().controlSize(.mini)
          Text(banner)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
          Spacer()
        }
        .padding(.horizontal, 4)
      }

      VStack(spacing: 8) {
        if !viewModel.pendingAttachments.isEmpty {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
              ForEach(viewModel.pendingAttachments) { item in
                HStack(spacing: 5) {
                  Image(systemName: item.isImage ? "photo" : "doc.text")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                  Text(item.displayName)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                  Text(ByteFormatter.format(item.byteCount))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                  Button {
                    viewModel.removeAttachment(id: item.id)
                  } label: {
                    Image(systemName: "xmark.circle.fill")
                      .font(.system(size: 11))
                      .foregroundStyle(.secondary)
                  }
                  .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                  Capsule()
                    .fill(Color.primary.opacity(0.06))
                )
              }
            }
          }
        }

        TextField(
          "Ask ZCode… or type /model, /snapshot, /outline <file>, /compact, or !<cmd>",
          text: $viewModel.composerText,
          axis: .vertical
        )
        .textFieldStyle(.plain)
        .font(.system(size: 13.5))
        .lineLimit(1...6)
        .onSubmit {
          viewModel.sendComposerPrompt()
        }

        HStack(spacing: 10) {
          Button {
            viewModel.attachFilesPanel()
          } label: {
            Image(systemName: "plus")
              .font(.system(size: 13, weight: .medium))
              .foregroundStyle(.secondary)
              .frame(width: 24, height: 24)
              .background(Circle().fill(Color.primary.opacity(0.05)))
          }
          .buttonStyle(.plain)
          .disabled(viewModel.isGenerating)
          .help("Attach files or images")

          Picker("Mode", selection: $viewModel.interactionMode) {
            ForEach(AgentInteractionMode.allCases) { mode in
              Label(mode.displayName, systemImage: mode.symbolName).tag(mode)
            }
          }
          .pickerStyle(.menu)
          .labelsHidden()
          .frame(width: 96)

          Button {
            viewModel.showContextPopover.toggle()
          } label: {
            HStack(spacing: 5) {
              Image(systemName: "chart.pie")
                .font(.system(size: 11.5))
              Text(ByteFormatter.formatTokens(viewModel.contextUsage.totalUsedTokens))
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
              if viewModel.preferences.tokenOptimizationMode == .saver {
                Text("Saver")
                  .font(.system(size: 10.5, weight: .semibold))
                  .foregroundStyle(.green)
                  .padding(.horizontal, 5)
                  .padding(.vertical, 1)
                  .background(Capsule().fill(Color.green.opacity(0.14)))
              }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.primary.opacity(0.05)))
          }
          .buttonStyle(.plain)
          .popover(isPresented: $viewModel.showContextPopover, arrowEdge: .top) {
            ContextUsagePopoverView(viewModel: viewModel)
          }

          Spacer()

          // Coding Plan Usage Remaining Ring & Popover
          Button {
            viewModel.showQuotaPopover.toggle()
            if viewModel.showQuotaPopover {
              viewModel.refreshCodingPlanQuota(force: false)
            }
          } label: {
            ZStack {
              Circle()
                .stroke(Color.primary.opacity(0.14), lineWidth: 2)
                .frame(width: 15, height: 15)
              if let snap = viewModel.quotaSnapshot {
                Circle()
                  .trim(from: 0, to: snap.minimumRemainingRatio)
                  .stroke(
                    snap.minimumRemainingRatio < 0.2 ? Color.orange : Color.accentColor,
                    style: StrokeStyle(lineWidth: 2, lineCap: .round)
                  )
                  .rotationEffect(.degrees(-90))
                  .frame(width: 15, height: 15)
              }
            }
            .frame(width: 24, height: 24)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
          }
          .buttonStyle(.plain)
          .help("Coding Plan Usage Remaining")
          .popover(isPresented: $viewModel.showQuotaPopover, arrowEdge: .top) {
            UsageRemainingPopoverView(viewModel: viewModel)
          }

          if viewModel.engineMode == .nativeSwiftDirect {
            Menu {
              Section("Reasoning Effort") {
                ForEach(ReasoningEffort.allCases) { effort in
                  Button {
                    viewModel.setReasoningEffort(effort)
                  } label: {
                    if viewModel.reasoningEffort == effort {
                      Label(effort.displayName, systemImage: "checkmark")
                    } else {
                      Text(effort.displayName)
                    }
                  }
                }
              }
              Divider()
              ForEach(viewModel.availableModelGroups, id: \.provider) { group in
                Section(group.provider.displayName) {
                  ForEach(group.models, id: \.self) { model in
                    Button {
                      viewModel.selectSessionModel(model, provider: group.provider)
                    } label: {
                      if group.provider == viewModel.directProvider && model == viewModel.directModel {
                        Label(model, systemImage: "checkmark")
                      } else {
                        Text(model)
                      }
                    }
                  }
                }
              }
              Divider()
              SettingsLink {
                Label("Configure Providers & Custom Model…", systemImage: "gearshape")
              }
            } label: {
              HStack(spacing: 4) {
                Image(systemName: "cpu")
                  .font(.system(size: 10.5))
                Text(viewModel.directModel)
                  .font(.system(size: 11, weight: .medium))
                  .lineLimit(1)
                if viewModel.reasoningEffort != .off {
                  Text(viewModel.reasoningEffort.displayName)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                }
                Image(systemName: "chevron.up.chevron.down")
                  .font(.system(size: 9))
              }
              .foregroundStyle(.secondary)
              .padding(.horizontal, 8)
              .padding(.vertical, 3.5)
              .background(Capsule().fill(Color.primary.opacity(0.05)))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(viewModel.isGenerating)
            .help("Switch model or reasoning effort for next turn (or type /model <id>)")
          } else {
            Text(viewModel.composerEngineLabel)
              .font(.system(size: 11))
              .foregroundStyle(.tertiary)
              .lineLimit(1)
          }

          if viewModel.isGenerating {
            Button {
              viewModel.cancelGeneration()
            } label: {
              Image(systemName: "stop.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
            .help("Stop (Esc)")
          } else {
            let canSend = !viewModel.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              || !viewModel.pendingAttachments.isEmpty
            Button {
              viewModel.sendComposerPrompt()
            } label: {
              Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.4))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .keyboardShortcut(.return, modifiers: .command)
            .help("Send (⌘↩)")
          }
        }
      }
      .padding(12)
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(Color(nsColor: .controlBackgroundColor))
          .overlay(
            RoundedRectangle(cornerRadius: 12)
              .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
          )
      )
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
    .background(Color(nsColor: .windowBackgroundColor))
  }
}

@MainActor
@Observable
private final class MessageRenderState {
  var showRawMarkdown = false
}

private struct MessageRowView: View {
  let message: ChatMessage
  let workspacePath: String
  private let renderState = MessageRenderState()

  var body: some View {
    @Bindable var state = renderState
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: avatarSymbol)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(avatarColor)
        .frame(width: 24, height: 24)
        .background(Circle().fill(avatarColor.opacity(0.12)))

      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 6) {
          Text(roleLabel)
            .font(.system(size: 12.5, weight: .semibold))
          if let model = message.model, !model.isEmpty {
            Text(model)
              .font(.system(size: 10.5, weight: .medium, design: .monospaced))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 6)
              .padding(.vertical, 1)
              .background(Capsule().fill(Color.primary.opacity(0.06)))
          }
          Text(message.timestamp, style: .time)
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .monospacedDigit()
          if message.isStreaming {
            ProgressView().controlSize(.mini)
          }
          if message.compactedPlaceholder {
            Text("microcompacted")
              .font(.system(size: 10.5, weight: .medium))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 6)
              .padding(.vertical, 1)
              .background(Capsule().fill(Color.primary.opacity(0.06)))
          }
          Spacer()
          if message.role != .user && !message.text.isEmpty {
            Button {
              state.showRawMarkdown.toggle()
            } label: {
              Image(systemName: state.showRawMarkdown ? "doc.richtext" : "doc.plaintext")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(state.showRawMarkdown ? "Show Rendered Markdown" : "Show Raw Markdown")
          }
        }

        if let reasoning = message.reasoning, !reasoning.isEmpty {
          ReasoningDisclosureCard(text: reasoning)
        }

        if !message.text.isEmpty {
          if message.role == .user || state.showRawMarkdown {
            Text(message.text)
              .font(state.showRawMarkdown ? .system(size: 12, design: .monospaced) : .system(size: 13.5))
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          } else {
            MarkdownContentView(text: message.text, workspacePath: workspacePath)
          }
        }

        ForEach(message.toolCalls) { tool in
          ToolCallDisclosureCard(tool: tool)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(12)
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(message.role == .user ? Color.accentColor.opacity(0.06) : Color(nsColor: .controlBackgroundColor).opacity(0.55))
    )
  }

  private var roleLabel: String {
    switch message.role {
    case .user: return "You"
    case .assistant: return "ZCode"
    case .system: return "System"
    }
  }

  private var avatarSymbol: String {
    switch message.role {
    case .user: return "person.fill"
    case .assistant: return "sparkles"
    case .system: return "info.circle"
    }
  }

  private var avatarColor: Color {
    switch message.role {
    case .user: return .accentColor
    case .assistant: return .green
    case .system: return .secondary
    }
  }
}

@MainActor
@Observable
private final class ReasoningDisclosureState {
  var isExpanded = false
}

private struct ReasoningDisclosureCard: View {
  let text: String
  private let state = ReasoningDisclosureState()

  var body: some View {
    @Bindable var card = state
    DisclosureGroup(isExpanded: $card.isExpanded) {
      Text(text)
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 4)
    } label: {
      Label("Reasoning (\(ByteFormatter.format(text.utf8.count)))", systemImage: "brain")
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(.secondary)
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .background(
      RoundedRectangle(cornerRadius: 8)
        .fill(Color.primary.opacity(0.03))
    )
  }
}

@MainActor
@Observable
private final class ToolDisclosureState {
  var isExpanded = false
  var showRaw = false
}

private struct ToolCallDisclosureCard: View {
  let tool: ToolCallRecord
  private let state = ToolDisclosureState()

  var body: some View {
    @Bindable var card = state
    DisclosureGroup(isExpanded: $card.isExpanded) {
      VStack(alignment: .leading, spacing: 6) {
        if tool.bytesSaved > 0 {
          HStack {
            Picker("View", selection: $card.showRaw) {
              Text("Compacted (\(ByteFormatter.format(tool.compactedBytes)))").tag(false)
              Text("Raw (\(ByteFormatter.format(tool.rawBytes)))").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 280)
            Spacer()
          }
        }

        ScrollView(.horizontal) {
          Text(card.showRaw ? tool.rawOutput : tool.compactedOutput)
            .font(.system(size: 11.5, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 220)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
      }
      .padding(.top, 4)
    } label: {
      HStack(spacing: 8) {
        Image(systemName: toolIconName)
          .font(.system(size: 11.5))
          .foregroundStyle(tool.exitCode == 0 || tool.exitCode == nil ? Color.secondary : Color.red)
        Text(tool.toolName)
          .font(.system(size: 12, weight: .semibold))
        Text(tool.summary)
          .font(.system(size: 12, design: .monospaced))
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer()
        if tool.durationMs > 0 {
          Text("\(tool.durationMs)ms")
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .monospacedDigit()
        }
        if tool.bytesSaved > 0 {
          Text("-\(ByteFormatter.format(tool.bytesSaved))")
            .font(.system(size: 11, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(.green)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.green.opacity(0.12)))
        }
      }
    }
    .padding(10)
    .background(
      RoundedRectangle(cornerRadius: 8)
        .fill(Color(nsColor: .controlBackgroundColor))
        .overlay(
          RoundedRectangle(cornerRadius: 8)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    )
  }

  private var toolIconName: String {
    switch tool.toolName {
    case "Outline": return "list.bullet.indent"
    case "Read": return "doc.text"
    case "Glob": return "folder.badge.magnifyingglass"
    case "Grep": return "magnifyingglass"
    case "Edit": return "pencil.line"
    case "Write": return "square.and.pencil"
    default: return "terminal"
    }
  }
}

private struct ContextUsagePopoverView: View {
  @Bindable var viewModel: AppViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Context & Token Usage")
          .font(.system(size: 13, weight: .semibold))
        Spacer()
        if viewModel.preferences.tokenOptimizationMode == .saver {
          Text("Token Saver")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.green)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.green.opacity(0.14)))
        }
      }

      ProgressView(value: viewModel.contextUsage.usageRatio)
        .tint(viewModel.contextUsage.shouldSuggestCompact ? .orange : .accentColor)

      Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
        GridRow {
          Text("Used / Window").foregroundStyle(.secondary)
          Text("\(ByteFormatter.formatTokens(viewModel.contextUsage.totalUsedTokens)) / \(ByteFormatter.formatTokens(viewModel.contextUsage.contextWindow))")
            .monospacedDigit()
        }
        GridRow {
          Text("Cache Hit Rate").foregroundStyle(.secondary)
          Text(String(format: "%.1f%%", viewModel.contextUsage.cacheHitRate * 100))
            .monospacedDigit()
        }
        GridRow {
          Text("Tool Bytes Saved").foregroundStyle(.secondary)
          Text(ByteFormatter.format(viewModel.contextUsage.toolBytesSaved))
            .foregroundStyle(.green)
            .monospacedDigit()
        }
      }
      .font(.system(size: 12))

      if viewModel.contextUsage.shouldSuggestCompact {
        Divider()
        HStack {
          Image(systemName: "arrow.down.right.and.arrow.up.left")
            .foregroundStyle(.orange)
          Text("Context exceeds 150K tokens")
            .font(.system(size: 12))
          Spacer()
          Button("/compact") {
            viewModel.runMicrocompactNow()
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
      } else {
        Divider()
        HStack {
          Text("5-min TTL microcompact")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
          Spacer()
          Button("Compact Now") {
            viewModel.runMicrocompactNow()
          }
          .controlSize(.small)
        }
      }
    }
    .padding(14)
    .frame(width: 280)
  }
}

private struct UsageRemainingPopoverView: View {
  @Bindable var viewModel: AppViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Usage remaining")
          .font(.system(size: 13.5, weight: .semibold))
        if let level = viewModel.quotaSnapshot?.planLevel {
          Text(level.capitalized)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
        }
        Spacer()
        if viewModel.isLoadingQuota {
          ProgressView().controlSize(.mini)
        } else {
          Button {
            viewModel.refreshCodingPlanQuota(force: true)
          } label: {
            Image(systemName: "arrow.clockwise")
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
          .help("Refresh quota")
        }
      }

      if let snap = viewModel.quotaSnapshot, snap.hasAnyBucket {
        HStack(alignment: .top, spacing: 14) {
          if let five = snap.fiveHours {
            quotaColumn(bucket: five, color: .blue, timeOnly: true)
          }
          if let weekly = snap.weekly {
            quotaColumn(bucket: weekly, color: .green, timeOnly: false)
          }
          if let mcp = snap.mcp {
            quotaColumn(bucket: mcp, color: .orange, timeOnly: false)
          }
        }
      } else if let err = viewModel.quotaError {
        Text(err)
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      } else if viewModel.isLoadingQuota {
        Text("Loading Coding Plan quota…")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      } else {
        Text("No Coding Plan quota data available.")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      }
    }
    .padding(14)
    .frame(minWidth: 320, maxWidth: 380)
  }

  private func quotaColumn(bucket: CodingPlanQuotaBucket, color: Color, timeOnly: Bool) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(bucket.title)
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)

      HStack(spacing: 4) {
        Text("\(Int(bucket.remainingPercentage.rounded()))%")
          .font(.system(size: 12.5, weight: .semibold))
          .monospacedDigit()
        if let reset = bucket.nextResetTime {
          Text("· \(formatReset(reset, timeOnly: timeOnly))")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
      }

      GeometryReader { geo in
        ZStack(alignment: .leading) {
          Capsule()
            .fill(Color.primary.opacity(0.12))
            .frame(height: 5)
          Capsule()
            .fill(color)
            .frame(width: max(0, geo.size.width * CGFloat(bucket.remainingPercentage / 100.0)), height: 5)
        }
      }
      .frame(height: 5)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func formatReset(_ date: Date, timeOnly: Bool) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = timeOnly ? "HH:mm" : "MMM d"
    return formatter.string(from: date)
  }
}
