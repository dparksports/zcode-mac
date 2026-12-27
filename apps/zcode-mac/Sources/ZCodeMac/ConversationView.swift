import Observation
import SwiftUI
import ZCodeCore

struct ConversationView: View {
  let viewModel: AppViewModel

  var body: some View {
    VStack(spacing: 0) {
      MessageTimelineView(viewModel: viewModel, streamingBuffer: viewModel.streamingBuffer)
      Divider()
      ComposerBarView(viewModel: viewModel, draft: viewModel.composerDraft)
    }
    .background(Color(nsColor: .textBackgroundColor))
  }
}

/// Isolated message list & active streaming row. Never observes `ComposerDraftState`,
/// so typing in the composer causes zero timeline re-diffs.
private struct MessageTimelineView: View {
  let viewModel: AppViewModel
  let streamingBuffer: StreamingTurnBuffer

  var body: some View {
    if viewModel.messages.isEmpty && !streamingBuffer.isActive {
      emptyWelcomeView
    } else {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(viewModel.messages) { msg in
              MessageRowView(message: msg, workspacePath: viewModel.selectedWorkspacePath)
                .id(msg.id)
            }
            if streamingBuffer.isActive {
              StreamingMessageRowView(
                buffer: streamingBuffer,
                workspacePath: viewModel.selectedWorkspacePath
              )
              .id("streaming-active-turn")
            }
          }
          .padding(.horizontal, 24)
          .padding(.vertical, 20)
        }
        .onChange(of: viewModel.messages.count) { _, _ in
          if streamingBuffer.isActive {
            withAnimation(.easeOut(duration: 0.14)) {
              proxy.scrollTo("streaming-active-turn", anchor: .bottom)
            }
          } else if let lastID = viewModel.messages.last?.id {
            withAnimation(.easeOut(duration: 0.16)) {
              proxy.scrollTo(lastID, anchor: .bottom)
            }
          }
        }
        .onChange(of: streamingBuffer.isActive) { _, active in
          if active {
            withAnimation(.easeOut(duration: 0.14)) {
              proxy.scrollTo("streaming-active-turn", anchor: .bottom)
            }
          }
        }
      }
    }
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
}

/// Renders the live in-flight assistant response from the 30 Hz `StreamingTurnBuffer`
/// without mutating or re-diffing the committed `messages` array.
private struct StreamingMessageRowView: View {
  let buffer: StreamingTurnBuffer
  let workspacePath: String

  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: "sparkles")
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(Color.green)
        .frame(width: 24, height: 24)
        .background(Circle().fill(Color.green.opacity(0.12)))

      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 6) {
          Text("ZCode")
            .font(.system(size: 12.5, weight: .semibold))
          if let model = buffer.model, !model.isEmpty {
            Text(model)
              .font(.system(size: 10.5, weight: .medium, design: .monospaced))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 6)
              .padding(.vertical, 1)
              .background(Capsule().fill(Color.primary.opacity(0.06)))
          }
          Text(buffer.timestamp, style: .time)
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .monospacedDigit()
          ProgressView().controlSize(.mini)
          Spacer()
        }

        if !buffer.reasoning.isEmpty {
          ReasoningDisclosureCard(text: buffer.reasoning)
        }

        if !buffer.text.isEmpty {
          MarkdownContentView(text: buffer.text, workspacePath: workspacePath)
        }

        if !buffer.activeTools.isEmpty {
          HStack(spacing: 6) {
            ForEach(buffer.activeTools) { active in
              HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("Calling \(active.name)…")
                  .font(.system(size: 11, weight: .medium))
                  .foregroundStyle(.secondary)
              }
              .padding(.horizontal, 8)
              .padding(.vertical, 3.5)
              .background(
                Capsule()
                  .fill(Color.accentColor.opacity(0.09))
                  .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 0.75))
              )
            }
          }
        }

        ForEach(buffer.toolCalls) { tool in
          ToolCallDisclosureCard(tool: tool)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(12)
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.55))
    )
  }
}

/// Isolated composer bar. Observes `ComposerDraftState` and control states, never `messages`
/// or `streamingBuffer.text`, ensuring zero-lag typing even during rapid token streaming.
private struct ComposerBarView: View {
  @Bindable var viewModel: AppViewModel
  @Bindable var draft: ComposerDraftState

  var body: some View {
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

      if let approval = viewModel.pendingToolApproval {
        toolApprovalCard(approval)
      }

      if !viewModel.queuedPrompts.isEmpty {
        queuedPromptsStrip
      }

      VStack(spacing: 10) {
        if !draft.pendingAttachments.isEmpty {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
              ForEach(draft.pendingAttachments) { item in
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
          viewModel.isGenerating
            ? "Type next prompt… (↩ to queue, ⌘↩ to send now)"
            : "Ask ZCode… or type /model, /snapshot, /outline <file>, /compact, or !<cmd>",
          text: $draft.text,
          axis: .vertical
        )
        .textFieldStyle(.plain)
        .font(.system(size: 13.5))
        .lineLimit(3...10)
        .frame(minHeight: 68, alignment: .topLeading)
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
          .help("Attach files or images")

          Button {
            viewModel.showModePopover.toggle()
          } label: {
            HStack(spacing: 5) {
              Image(systemName: viewModel.interactionMode.symbolName)
                .font(.system(size: 11.5, weight: .medium))
              Text(viewModel.interactionMode.displayName)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
              Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .opacity(0.75)
            }
            .foregroundStyle(viewModel.interactionMode.isElevatedAccess ? Color.orange : Color.primary.opacity(0.85))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
              RoundedRectangle(cornerRadius: 7)
                .fill(viewModel.interactionMode.isElevatedAccess ? Color.orange.opacity(0.11) : Color.primary.opacity(0.05))
            )
          }
          .buttonStyle(.plain)
          .help("Switch permission mode (\(viewModel.interactionMode.subtitle))")
          .popover(isPresented: $viewModel.showModePopover, arrowEdge: .top) {
            ModePickerPopoverView(viewModel: viewModel)
          }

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

          // Coding Plan Usage Remaining Ring & Hover/Click Popover
          Button {
            viewModel.toggleQuotaPopoverPinned()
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
          .help(viewModel.quotaTooltipSummary)
          .onHover { hovering in
            viewModel.setQuotaButtonHovering(hovering)
          }
          .onChange(of: viewModel.showQuotaPopover) { _, _ in
            viewModel.handleQuotaPopoverDismissed()
          }
          .popover(isPresented: $viewModel.showQuotaPopover, arrowEdge: .top) {
            UsageRemainingPopoverView(viewModel: viewModel)
              .onHover { hovering in
                viewModel.setQuotaPopoverHovering(hovering)
              }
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
            if draft.hasContent {
              Button {
                viewModel.sendComposerPrompt()
              } label: {
                HStack(spacing: 4) {
                  Image(systemName: "text.badge.plus")
                    .font(.system(size: 10.5))
                  Text("Queue")
                    .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
              }
              .buttonStyle(.plain)
              .help("Queue to run after current response (↩)")

              Button {
                viewModel.sendComposerPromptNow()
              } label: {
                HStack(spacing: 4) {
                  Image(systemName: "bolt.fill")
                    .font(.system(size: 10))
                  Text("Send now")
                    .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.accentColor))
              }
              .buttonStyle(.plain)
              .keyboardShortcut(.return, modifiers: .command)
              .help("Interrupt current response and send now (⌘↩)")
            }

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
            Button {
              viewModel.sendComposerPromptNow()
            } label: {
              Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(draft.hasContent ? Color.accentColor : Color.secondary.opacity(0.4))
            }
            .buttonStyle(.plain)
            .disabled(!draft.hasContent)
            .keyboardShortcut(.return, modifiers: .command)
            .help("Send (⌘↩)")
          }
        }
      }
      .padding(14)
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(Color(nsColor: .controlBackgroundColor))
          .overlay(
            RoundedRectangle(cornerRadius: 12)
              .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
          )
      )
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
    .background(Color(nsColor: .windowBackgroundColor))
  }

  private func toolApprovalCard(_ approval: ToolApprovalRequest) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .top, spacing: 8) {
        Image(systemName: "exclamationmark.shield.fill")
          .font(.system(size: 14))
          .foregroundStyle(.orange)
          .padding(.top, 1)
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            Text("Approve \(approval.toolName)?")
              .font(.system(size: 12.5, weight: .semibold))
            Text(approval.riskReason)
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          Text(approval.detail)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(.primary.opacity(0.9))
            .lineLimit(3)
            .textSelection(.enabled)
        }
        Spacer(minLength: 8)
      }

      HStack(spacing: 8) {
        Spacer()
        Button("Deny") {
          viewModel.resolveToolApproval(.deny(reason: "Declined by user"))
        }
        .controlSize(.small)

        Button("Always allow \(approval.toolName)") {
          viewModel.resolveToolApproval(.allowForSession)
        }
        .controlSize(.small)

        Button("Allow") {
          viewModel.resolveToolApproval(.allowOnce)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      }
    }
    .padding(11)
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(Color.orange.opacity(0.08))
        .overlay(
          RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Color.orange.opacity(0.28), lineWidth: 1)
        )
    )
  }

  private var queuedPromptsStrip: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 6) {
        Image(systemName: "clock.arrow.circlepath")
          .font(.system(size: 10.5))
          .foregroundStyle(.secondary)
        Text("Queued (\(viewModel.queuedPrompts.count))")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.secondary)
        Spacer()
      }
      ForEach(viewModel.queuedPrompts) { item in
        HStack(spacing: 8) {
          Text(item.text)
            .font(.system(size: 12))
            .lineLimit(1)
            .truncationMode(.tail)
            .foregroundStyle(.primary.opacity(0.9))
          if !item.attachments.isEmpty {
            Text("\(item.attachments.count) file\(item.attachments.count == 1 ? "" : "s")")
              .font(.system(size: 10.5))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(Capsule().fill(Color.primary.opacity(0.06)))
          }
          Spacer()
          Button {
            viewModel.sendQueuedPromptNow(id: item.id)
          } label: {
            Label("Send now", systemImage: "bolt.fill")
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundStyle(Color.accentColor)
              .padding(.horizontal, 7)
              .padding(.vertical, 2.5)
              .background(Capsule().fill(Color.accentColor.opacity(0.12)))
          }
          .buttonStyle(.plain)
          .help("Interrupt current response and run this prompt now")

          Button {
            viewModel.editQueuedPrompt(id: item.id)
          } label: {
            Image(systemName: "pencil")
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
          .help("Move back to input box to edit")

          Button {
            viewModel.removeQueuedPrompt(id: item.id)
          } label: {
            Image(systemName: "xmark")
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
          .help("Remove from queue")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
          RoundedRectangle(cornerRadius: 8)
            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.85))
            .overlay(
              RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        )
      }
    }
    .padding(.horizontal, 2)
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

private struct ModePickerPopoverView: View {
  let viewModel: AppViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      modeRow(.plan)
      Divider()
        .padding(.vertical, 4)
      modeRow(.askBeforeChanges)
      modeRow(.autonomous)
      modeRow(.fullAccess)
    }
    .padding(8)
    .frame(width: 264)
  }

  private func modeRow(_ mode: AgentInteractionMode) -> some View {
    let isSelected = viewModel.interactionMode == mode
    return Button {
      viewModel.selectInteractionMode(mode)
    } label: {
      HStack(alignment: .top, spacing: 10) {
        Image(systemName: mode.symbolName)
          .font(.system(size: 13.5, weight: .medium))
          .foregroundStyle(mode.isElevatedAccess ? Color.orange : Color.primary.opacity(0.85))
          .frame(width: 18, alignment: .center)
          .padding(.top, 2)

        VStack(alignment: .leading, spacing: 2) {
          Text(mode.displayName)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.primary)
          Text(mode.subtitle)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
        }

        Spacer(minLength: 8)

        if isSelected {
          Image(systemName: "checkmark")
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.top, 3)
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .contentShape(Rectangle())
      .background(
        RoundedRectangle(cornerRadius: 7)
          .fill(isSelected ? Color.primary.opacity(0.07) : Color.clear)
      )
    }
    .buttonStyle(.plain)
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
