import Observation
import SwiftUI
import ZCodeCore

struct ConversationView: View {
  @Environment(\.colorScheme) private var colorScheme
  let viewModel: AppViewModel

  var body: some View {
    VStack(spacing: 0) {
      MessageTimelineView(viewModel: viewModel, streamingBuffer: viewModel.streamingBuffer)
      if !viewModel.subagentRuns.isEmpty {
        Divider()
        SubagentRunsPanel(
          runs: viewModel.subagentRuns,
          onResume: { viewModel.resumeSubagent($0) }
        )
      }
      Divider()
      ComposerBarView(viewModel: viewModel, draft: viewModel.composerDraft)
    }
    .background(ZCodeTheme.canvasBackground(colorScheme))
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
/// with a ticking 1 Hz elapsed counter at the top and chronological interleaved segments.
private struct StreamingMessageRowView: View {
  let buffer: StreamingTurnBuffer
  let workspacePath: String

  var body: some View {
    AssistantTurnView(
      segments: buffer.segments,
      fallbackText: buffer.text,
      model: buffer.model,
      startedAt: buffer.timestamp,
      completedDurationMs: nil,
      isStreaming: true,
      wasInterrupted: false,
      compactedPlaceholder: false,
      activeTools: buffer.activeTools,
      workspacePath: workspacePath
    )
  }
}

/// Isolated composer bar. Observes `ComposerDraftState` and control states, never `messages`
/// or `streamingBuffer.text`, ensuring zero-lag typing even during rapid token streaming.
private struct ComposerBarView: View {
  @Environment(\.colorScheme) private var colorScheme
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

      if let browserPrompt = viewModel.pendingBrowserAccessPrompt {
        browserAccessPromptCard(browserPrompt)
      }

      if let turns = viewModel.turnLimitReachedTurns {
        turnLimitBanner(turns: turns)
      } else if let loopNotice = viewModel.loopDetectedNotice {
        loopDetectedBanner(notice: loopNotice)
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

          Button {
            viewModel.toggleLocalExtractionOnly()
          } label: {
            HStack(spacing: 4) {
              Image(systemName: viewModel.localExtractionOnly ? "doc.text.viewfinder" : "sparkles")
                .font(.system(size: 11))
              Text(viewModel.localExtractionOnly ? "Local OCR" : "Auto Vision")
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
            }
            .foregroundStyle(viewModel.localExtractionOnly ? Color.green : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
              Capsule()
                .fill(viewModel.localExtractionOnly ? Color.green.opacity(0.14) : Color.primary.opacity(0.05))
            )
          }
          .buttonStyle(.plain)
          .help(
            viewModel.localExtractionOnly
              ? "Local OCR only (this session): extracts text on-device with Apple Vision/PDFKit — zero image bytes sent to cloud. Click to switch back to Auto Vision."
              : "Auto: local OCR for screenshots & clean text PDFs; cloud vision model for photos & scanned PDFs. Click to use Local OCR only for this session."
          )

          Button {
            viewModel.showBrowserAccessPopover.toggle()
          } label: {
            HStack(spacing: 4) {
              Image(
                systemName: viewModel.isBrowserDoorOpen
                  ? "lock.open.fill"
                  : (viewModel.browserJustLocked ? "checkmark.shield.fill" : "lock.fill")
              )
              .font(.system(size: 10.5))
              Text(
                viewModel.isBrowserDoorOpen
                  ? "Browser: Open"
                  : (viewModel.browserJustLocked ? "Browser: Closed ✓" : "Browser: Closed")
              )
              .font(.system(size: 11.5, weight: .medium))
              .lineLimit(1)
            }
            .foregroundStyle(
              viewModel.isBrowserDoorOpen
                ? Color.orange
                : (viewModel.browserJustLocked
                  ? Color.green
                  : (viewModel.pendingBrowserAccessPrompt != nil ? Color.accentColor : Color.secondary))
            )
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
              Capsule()
                .fill(
                  viewModel.isBrowserDoorOpen
                    ? Color.orange.opacity(0.14)
                    : (viewModel.browserJustLocked
                      ? Color.green.opacity(0.14)
                      : (viewModel.pendingBrowserAccessPrompt != nil ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05)))
                )
            )
          }
          .buttonStyle(.plain)
          .help(
            viewModel.isBrowserDoorOpen
              ? "Browser Door is open. Click to inspect or close immediately."
              : "Browser Door is closed — agents cannot see what you browse. Click to open the Ephemeral Reader or temporary activeTab extension bridge."
          )
          .popover(isPresented: $viewModel.showBrowserAccessPopover, arrowEdge: .top) {
            BrowserAccessPopoverView(viewModel: viewModel)
          }
          .sheet(isPresented: $viewModel.showEphemeralReaderSheet) {
            EphemeralWebReaderSheet(
              state: viewModel.ephemeralReaderState,
              onShareText: { url, title, text in
                viewModel.closeEphemeralReader()
                viewModel.handleSharedBrowserTab(url: url, title: title, text: text, autoSendIfIdle: true)
              },
              onClose: {
                viewModel.closeEphemeralReader()
              }
            )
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
          .fill(ZCodeTheme.elevatedSurface(colorScheme))
          .overlay(
            RoundedRectangle(cornerRadius: 12)
              .strokeBorder(ZCodeTheme.hairlineBorder(colorScheme), lineWidth: 1)
          )
      )
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
    .background(ZCodeTheme.canvasBackground(colorScheme))
  }

  private func browserAccessPromptCard(_ prompt: PendingBrowserAccessPrompt) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Image(systemName: "lock.shield")
          .foregroundStyle(Color.accentColor)
        Text("This page needs a private reader")
          .font(.system(size: 12.5, weight: .semibold))
        Spacer()
        Button {
          viewModel.dismissBrowserAccessPrompt()
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
      }

      Text("\(prompt.host): \(prompt.reason)")
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      HStack(spacing: 8) {
        Button {
          viewModel.openEphemeralReader(initialURL: prompt.url)
        } label: {
          Label("Read Privately Here", systemImage: "safari")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)

        Button("Share From My Browser") {
          viewModel.showBrowserAccessPopover = true
        }
        .controlSize(.small)

        Spacer()
      }
    }
    .padding(11)
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(Color.accentColor.opacity(0.08))
        .overlay(
          RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Color.accentColor.opacity(0.32), lineWidth: 1)
        )
    )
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

  private func turnLimitBanner(turns: Int) -> some View {
    HStack(spacing: 10) {
      Image(systemName: "pause.circle.fill")
        .font(.system(size: 14))
        .foregroundStyle(.orange)
      Text("Reached \(turns)-step limit — task paused safely.")
        .font(.system(size: 12))
        .foregroundStyle(.primary.opacity(0.9))
      Spacer()
      Button("Dismiss") {
        viewModel.dismissTurnLimitBanner()
      }
      .controlSize(.small)
      Button {
        viewModel.continueAfterTurnLimit(extraSteps: 32)
      } label: {
        Label("Continue (+32 steps)", systemImage: "play.fill")
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.small)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(Color.orange.opacity(0.08))
        .overlay(
          RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Color.orange.opacity(0.25), lineWidth: 1)
        )
    )
  }

  private func loopDetectedBanner(notice: String) -> some View {
    HStack(spacing: 10) {
      Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
        .font(.system(size: 14))
        .foregroundStyle(.orange)
      Text(notice)
        .font(.system(size: 12))
        .foregroundStyle(.primary.opacity(0.9))
      Spacer()
      Button("Dismiss") {
        viewModel.dismissTurnLimitBanner()
      }
      .controlSize(.small)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(Color.orange.opacity(0.08))
        .overlay(
          RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Color.orange.opacity(0.25), lineWidth: 1)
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
  var isWorkTraceExpanded = true
}

private struct MessageRowView: View {
  let message: ChatMessage
  let workspacePath: String

  var body: some View {
    switch message.role {
    case .user:
      HStack {
        Spacer(minLength: 72)
        Text(message.text)
          .font(.system(size: 13.5))
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 14)
          .padding(.vertical, 10)
          .background(
            RoundedRectangle(cornerRadius: 14)
              .fill(Color.primary.opacity(0.08))
          )
      }
      .padding(.top, 6)

    case .system:
      HStack(spacing: 8) {
        Image(systemName: "info.circle")
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
        MarkdownContentView(text: message.text, workspacePath: workspacePath)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
        Spacer()
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .background(
        RoundedRectangle(cornerRadius: 8)
          .fill(Color.primary.opacity(0.035))
      )

    case .assistant:
      AssistantTurnView(
        segments: message.effectiveSegments,
        fallbackText: message.text,
        model: message.model,
        startedAt: message.timestamp,
        completedDurationMs: message.durationMs,
        isStreaming: message.isStreaming,
        wasInterrupted: message.wasInterrupted,
        compactedPlaceholder: message.compactedPlaceholder,
        activeTools: [],
        workspacePath: workspacePath
      )
    }
  }
}

/// Chronological assistant turn matching upstream ZCode's `ConversationTurnGroup`:
/// top live/final elapsed time counter header, collapsible chronological trace
/// (`Thought N seconds`, narration, grouped tool rows `Ran N commands`), and anchored final response.
private struct AssistantTurnView: View {
  let segments: [AssistantTurnSegment]
  let fallbackText: String
  let model: String?
  let startedAt: Date
  let completedDurationMs: Int?
  let isStreaming: Bool
  let wasInterrupted: Bool
  let compactedPlaceholder: Bool
  let activeTools: [StreamingToolStatus]
  let workspacePath: String

  private let renderState = MessageRenderState()

  var body: some View {
    @Bindable var state = renderState
    let split = AssistantTurnSegment.splitTraceAndFinalAnswer(segments)
    let hasTrace = !split.trace.isEmpty || !activeTools.isEmpty
    let showHeader = isStreaming || hasTrace || completedDurationMs != nil || wasInterrupted
    let rawSource = fallbackText.isEmpty ? (split.finalText ?? "") : fallbackText

    VStack(alignment: .leading, spacing: 12) {
      if showHeader {
        VStack(alignment: .leading, spacing: 8) {
          HStack(spacing: 8) {
            if hasTrace {
              Button {
                state.isWorkTraceExpanded.toggle()
              } label: {
                HStack(spacing: 6) {
                  turnElapsedLabel
                  Image(systemName: state.isWorkTraceExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
            } else {
              turnElapsedLabel
            }

            if isStreaming {
              ProgressView().controlSize(.mini)
            }

            Spacer()

            if compactedPlaceholder {
              Text("microcompacted")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.primary.opacity(0.06)))
            }

            if let model, !model.isEmpty {
              Text(model)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
            }

            if !isStreaming && !rawSource.isEmpty {
              Button {
                state.showRawMarkdown.toggle()
              } label: {
                Image(systemName: state.showRawMarkdown ? "doc.richtext" : "doc.plaintext")
                  .font(.system(size: 11))
                  .foregroundStyle(.tertiary)
              }
              .buttonStyle(.plain)
              .help(state.showRawMarkdown ? "Show Rendered Markdown" : "Show Raw Markdown")
            }
          }

          Divider()
            .opacity(0.55)
        }
      }

      if state.isWorkTraceExpanded && hasTrace {
        VStack(alignment: .leading, spacing: 11) {
          ForEach(Array(split.trace.enumerated()), id: \.element.id) { index, segment in
            switch segment {
            case .thought(_, let thoughtText, let durationSeconds):
              let isActivelyThinking = isStreaming && index == split.trace.count - 1 && activeTools.isEmpty && split.finalText == nil
              ThoughtSegmentRow(
                text: thoughtText,
                durationSeconds: durationSeconds,
                isThinking: isActivelyThinking
              )

            case .text(_, let content):
              if state.showRawMarkdown {
                Text(content)
                  .font(.system(size: 12, design: .monospaced))
                  .textSelection(.enabled)
                  .fixedSize(horizontal: false, vertical: true)
              } else {
                MarkdownContentView(text: content, workspacePath: workspacePath)
              }

            case .toolGroup(_, let category, let tools):
              ToolSummaryGroupRow(category: category, tools: tools)
            }
          }

          if !activeTools.isEmpty {
            HStack(spacing: 6) {
              ForEach(activeTools) { active in
                HStack(spacing: 5) {
                  ProgressView().controlSize(.mini)
                  Text("Calling \(active.name)…")
                    .font(.system(size: 11.5, weight: .medium))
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
        }
      }

      if let finalAnswer = split.finalText, !finalAnswer.isEmpty {
        if state.showRawMarkdown {
          Text(finalAnswer)
            .font(.system(size: 12, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        } else {
          MarkdownContentView(text: finalAnswer, workspacePath: workspacePath)
        }
      } else if !hasTrace && !fallbackText.isEmpty {
        if state.showRawMarkdown {
          Text(fallbackText)
            .font(.system(size: 12, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        } else {
          MarkdownContentView(text: fallbackText, workspacePath: workspacePath)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, 4)
  }

  @ViewBuilder
  private var turnElapsedLabel: some View {
    if isStreaming {
      TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
        let ms = max(0, Int(context.date.timeIntervalSince(startedAt) * 1000))
        Text("Working for \(WorkDurationFormatter.formatRunning(durationMs: ms))")
          .font(.system(size: 12.5, weight: .medium))
          .foregroundStyle(.secondary)
          .monospacedDigit()
      }
    } else if wasInterrupted {
      let label: String = {
        if let ms = completedDurationMs, ms >= 1000 {
          return "Stopped · \(WorkDurationFormatter.formatCompleted(durationMs: ms))"
        }
        return "Stopped"
      }()
      Text(label)
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(.secondary)
        .monospacedDigit()
    } else if let ms = completedDurationMs {
      Text("Worked for \(WorkDurationFormatter.formatCompleted(durationMs: ms))")
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(.secondary)
        .monospacedDigit()
    } else {
      Text("Worked")
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(.secondary)
    }
  }
}

@MainActor
@Observable
private final class ThoughtRowState {
  var isExpanded = false
}

private struct ThoughtSegmentRow: View {
  let text: String
  let durationSeconds: Double
  let isThinking: Bool
  private let state = ThoughtRowState()

  var body: some View {
    @Bindable var row = state
    VStack(alignment: .leading, spacing: 6) {
      Button {
        row.isExpanded.toggle()
      } label: {
        HStack(spacing: 6) {
          Image(systemName: "brain")
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
          Text(isThinking ? "Thinking" : "Thought")
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.secondary)
          if !isThinking {
            Text(WorkDurationFormatter.formatThought(durationSeconds: durationSeconds))
              .font(.system(size: 12.5))
              .foregroundStyle(.tertiary)
              .monospacedDigit()
          }
          if row.isExpanded {
            Image(systemName: "chevron.down")
              .font(.system(size: 9.5, weight: .semibold))
              .foregroundStyle(.tertiary)
          }
          Spacer()
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if row.isExpanded {
        Text(text)
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(10)
          .background(
            RoundedRectangle(cornerRadius: 8)
              .fill(Color.primary.opacity(0.03))
          )
      }
    }
  }
}

@MainActor
@Observable
private final class ToolGroupRowState {
  var isExpanded = false
}

private struct ToolSummaryGroupRow: View {
  let category: ToolSummaryCategory
  let tools: [ToolCallRecord]
  private let state = ToolGroupRowState()

  var body: some View {
    @Bindable var row = state
    let totalSaved = tools.reduce(0) { $0 + $1.bytesSaved }
    let hasError = tools.contains { ($0.exitCode ?? 0) != 0 }

    VStack(alignment: .leading, spacing: 6) {
      Button {
        row.isExpanded.toggle()
      } label: {
        HStack(spacing: 7) {
          Image(systemName: category.symbolName)
            .font(.system(size: 12))
            .foregroundStyle(hasError ? Color.orange : Color.secondary)
          Text(category.completedLabel(count: tools.count))
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.secondary)
          if totalSaved > 0 {
            Text("-\(ByteFormatter.format(totalSaved))")
              .font(.system(size: 10.5, weight: .semibold))
              .monospacedDigit()
              .foregroundStyle(.green)
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(Capsule().fill(Color.green.opacity(0.11)))
          }
          if row.isExpanded {
            Image(systemName: "chevron.down")
              .font(.system(size: 9.5, weight: .semibold))
              .foregroundStyle(.tertiary)
          }
          Spacer()
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if row.isExpanded {
        VStack(alignment: .leading, spacing: 6) {
          ForEach(tools) { tool in
            ToolCallDisclosureCard(tool: tool)
          }
        }
        .padding(.leading, 18)
      }
    }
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

        HStack {
          Spacer()
          Button {
            card.isExpanded = false
          } label: {
            Label("Collapse", systemImage: "chevron.up")
              .font(.system(size: 11, weight: .medium))
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
        }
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
    case "WebSearch": return "magnifyingglass.circle"
    case "WebFetch": return "globe"
    case "Edit": return "pencil.line"
    case "Write": return "square.and.pencil"
    case "Agent": return "cpu"
    default: return "terminal"
    }
  }
}

// MARK: - Concurrent Subagent Runs Panel

@MainActor
@Observable
private final class SubagentPanelState {
  var isExpanded = true
  var expandedRunIDs: Set<String> = []
}

private struct SubagentRunsPanel: View {
  let runs: [SubagentRunRecord]
  let onResume: (SubagentRunRecord) -> Void
  private let state = SubagentPanelState()

  var body: some View {
    @Bindable var panel = state
    let runningCount = runs.filter { $0.status == .running || $0.status == .queued }.count
    let interruptedCount = runs.filter { $0.status.canResume }.count

    VStack(alignment: .leading, spacing: 6) {
      Button {
        panel.isExpanded.toggle()
      } label: {
        HStack(spacing: 8) {
          Image(systemName: "cpu")
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(runningCount > 0 ? Color.accentColor : Color.secondary)
          Text("Subagents (\(runs.count))")
            .font(.system(size: 12, weight: .semibold))
          if runningCount > 0 {
            HStack(spacing: 4) {
              ProgressView().controlSize(.mini)
              Text("\(runningCount) running")
                .font(.system(size: 11))
                .foregroundStyle(Color.accentColor)
            }
          } else if interruptedCount > 0 {
            Text("\(interruptedCount) resumable")
              .font(.system(size: 11))
              .foregroundStyle(.orange)
          }
          Spacer()
          Image(systemName: panel.isExpanded ? "chevron.down" : "chevron.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if panel.isExpanded {
        ScrollView {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(runs) { run in
              SubagentDisclosureRow(
                run: run,
                isExpanded: panel.expandedRunIDs.contains(run.id),
                onToggle: {
                  if panel.expandedRunIDs.contains(run.id) {
                    panel.expandedRunIDs.remove(run.id)
                  } else {
                    panel.expandedRunIDs.insert(run.id)
                  }
                },
                onResume: { onResume(run) }
              )
            }
          }
        }
        .frame(maxHeight: 200)
      }
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 8)
    .background(Color.primary.opacity(0.02))
  }
}

private struct SubagentDisclosureRow: View {
  let run: SubagentRunRecord
  let isExpanded: Bool
  let onToggle: () -> Void
  let onResume: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        Button(action: onToggle) {
          HStack(spacing: 7) {
            statusBadge
            Text(run.subagentType)
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(.secondary)
            Text(run.title)
              .font(.system(size: 12, weight: .medium))
              .lineLimit(1)
            Text(run.model)
              .font(.system(size: 10, design: .monospaced))
              .foregroundStyle(.tertiary)
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(Capsule().fill(Color.primary.opacity(0.06)))
            if !run.toolCalls.isEmpty {
              Text("\(run.toolCalls.count) tools")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
            }
            Spacer()
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if run.status.canResume {
          Button("Resume") {
            onResume()
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
        }
      }

      if isExpanded {
        VStack(alignment: .leading, spacing: 6) {
          if let err = run.errorMessage, !err.isEmpty {
            Text(err)
              .font(.system(size: 11.5))
              .foregroundStyle(.red)
          }
          if let summary = run.summary, !summary.isEmpty {
            Text(summary)
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          if !run.toolCalls.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
              ForEach(run.toolCalls) { tool in
                ToolCallDisclosureCard(tool: tool)
              }
            }
          }
          HStack {
            Spacer()
            Button {
              onToggle()
            } label: {
              Label("Collapse", systemImage: "chevron.up")
                .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
          }
        }
        .padding(.top, 2)
      }
    }
    .padding(8)
    .background(
      RoundedRectangle(cornerRadius: 8)
        .fill(Color(nsColor: .controlBackgroundColor))
        .overlay(
          RoundedRectangle(cornerRadius: 8)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    )
  }

  private var statusBadge: some View {
    HStack(spacing: 4) {
      if run.status == .running || run.status == .queued {
        ProgressView().controlSize(.mini)
      } else {
        Circle()
          .fill(statusColor)
          .frame(width: 6, height: 6)
      }
      Text(run.status.displayName)
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(statusColor)
    }
  }

  private var statusColor: Color {
    switch run.status {
    case .queued, .running: return .accentColor
    case .completed: return .green
    case .failed: return .red
    case .interrupted: return .orange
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
          Text("Compaction Saved").foregroundStyle(.secondary)
          Text(ByteFormatter.format(viewModel.contextUsage.totalBytesSaved))
            .foregroundStyle(.green)
            .monospacedDigit()
        }
        GridRow {
          Text("Est. Tokens Saved").foregroundStyle(.secondary)
          HStack(spacing: 5) {
            Text(ByteFormatter.formatTokens(viewModel.contextUsage.estimatedTokensSaved))
              .foregroundStyle(.green)
              .fontWeight(.semibold)
              .monospacedDigit()
            if viewModel.contextUsage.estimatedSavingsRatio > 0.01 {
              Text(String(format: "(%.0f%%)", viewModel.contextUsage.estimatedSavingsRatio * 100))
                .foregroundStyle(.green)
                .monospacedDigit()
            }
          }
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

private struct BrowserAccessPopoverView: View {
  @Bindable var viewModel: AppViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 6) {
        Image(systemName: viewModel.isBrowserDoorOpen ? "lock.open.fill" : "lock.fill")
          .foregroundStyle(viewModel.isBrowserDoorOpen ? .orange : .green)
        Text(viewModel.isBrowserDoorOpen ? "Browser Door is Open" : "Browser Door is Closed")
          .font(.system(size: 13.5, weight: .semibold))
        Spacer()
      }

      Text("By default, agents cannot see what you browse, read your history, or peek at your tabs. Choose how to share a page only when you need to:")
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      if viewModel.isBrowserAccessTaskGranted {
        HStack(spacing: 8) {
          VStack(alignment: .leading, spacing: 2) {
            Text("Task Browser Access is Unlocked")
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(.orange)
            Text("Agent can open or read browser tabs until this task ends.")
              .font(.system(size: 10.5))
              .foregroundStyle(.secondary)
          }
          Spacer()
          Button("Lock Door Now") {
            viewModel.lockBrowserAccessNow()
          }
          .buttonStyle(.borderedProminent)
          .tint(.orange)
          .controlSize(.small)
        }
        .padding(8)
        .background(
          RoundedRectangle(cornerRadius: 8)
            .fill(Color.orange.opacity(0.10))
            .overlay(
              RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 1)
            )
        )
      }

      Divider()

      VStack(alignment: .leading, spacing: 6) {
        Text("1. Ephemeral In-App Reader (Recommended)")
          .font(.system(size: 12, weight: .semibold))
        Text("Opens a private window inside ZCode Native. No browser settings changed; cookies & session are wiped automatically when closed.")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
        Button {
          viewModel.openEphemeralReader()
        } label: {
          Label("Open Ephemeral Reader", systemImage: "safari")
        }
        .controlSize(.small)
      }

      Divider()

      VStack(alignment: .leading, spacing: 6) {
        Text("2. activeTab Extension Bridge (127.0.0.1)")
          .font(.system(size: 12, weight: .semibold))
        Text("Shares only the single tab you click in the helper extension. Bridge is closed by default and auto-closes after 5 min idle.")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)

        if viewModel.browserBridgeStatus.isOpen,
          let port = viewModel.browserBridgeStatus.port,
          let token = viewModel.browserBridgeStatus.sessionToken
        {
          VStack(alignment: .leading, spacing: 6) {
            Text("Listening on 127.0.0.1:\(port) (auto-closes in 5m)")
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(.orange)
            HStack(spacing: 8) {
              Button("Copy Pairing Code") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("\(port):\(token)", forType: .string)
              }
              .controlSize(.small)
              Button("Close Door Now") {
                viewModel.closeBrowserExtensionBridge()
              }
              .buttonStyle(.borderedProminent)
              .tint(.orange)
              .controlSize(.small)
            }
          }
        } else {
          VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
              Button("Open Door (5m auto-close)") {
                viewModel.openBrowserExtensionBridge()
              }
              .controlSize(.small)
              Button("Show Extension Folder") {
                viewModel.revealBrowserExtensionFolder()
              }
              .controlSize(.small)
            }

            DisclosureGroup("First time? Show 2-step setup", isExpanded: $viewModel.showExtensionSetupSteps) {
              VStack(alignment: .leading, spacing: 3) {
                Text("1. Open brave://extensions (or chrome://extensions) and enable Developer mode.")
                Text("2. Click Load unpacked and select the BrowserExtension folder above.")
              }
              .font(.system(size: 10.5))
              .foregroundStyle(.secondary)
              .padding(.top, 4)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
          }
        }
      }
    }
    .padding(14)
    .frame(width: 340)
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

        HStack(spacing: 6) {
          Text("Updated \(snap.fetchedAt.formatted(date: .omitted, time: .shortened))")
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .monospacedDigit()
          if viewModel.quotaError != nil {
            Text("· Refresh failed (showing last reading)")
              .font(.system(size: 10.5))
              .foregroundStyle(.orange)
              .lineLimit(1)
          }
          Spacer()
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
