import Observation
import SwiftUI
import ZCodeCore

struct ConversationView: View {
  @Environment(\.colorScheme) private var colorScheme
  let viewModel: AppViewModel

  var body: some View {
    VStack(spacing: 0) {
      if viewModel.isConversationSearchOpen {
        ConversationSearchBarView(viewModel: viewModel)
        Divider()
      }
      MessageTimelineView(
        viewModel: viewModel,
        streamingBuffer: viewModel.streamingBuffer,
        scrollController: viewModel.scrollController
      )
      if !viewModel.subagentRuns.isEmpty {
        Divider()
        SubagentRunsPanel(
          runs: viewModel.subagentRuns,
          onStop: { viewModel.stopSubagent($0) },
          onStopAll: { viewModel.stopAllSubagents() },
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
  let scrollController: ConversationScrollController

  var body: some View {
    if viewModel.messages.isEmpty && !streamingBuffer.isActive {
      emptyWelcomeView
    } else {
      ScrollViewReader { proxy in
        HStack(spacing: 0) {
          GeometryReader { viewportGeo in
            ScrollView(.vertical, showsIndicators: false) {
              LazyVStack(alignment: .leading, spacing: 22) {
                let lastAssistantID = viewModel.messages.last(where: { $0.role == .assistant })?.id
                ForEach(viewModel.messages) { msg in
                  let isSearchMatch = viewModel.highlightedSearchMessageID == msg.id
                  MessageRowView(
                    message: msg,
                    workspacePath: viewModel.effectiveConversationWorkspacePath,
                    speechOutput: viewModel.speechOutput,
                    onFork: { viewModel.forkConversation(throughMessageID: msg.id) },
                    onUndo: (msg.id == lastAssistantID && viewModel.canUndoTurn) ? { viewModel.undoLastTurn() } : nil
                  )
                  .environment(\.zcodeSearchHighlightTerms, viewModel.highlightTerms(for: msg.id))
                  .padding(isSearchMatch ? 6 : 0)
                  .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                      .fill(isSearchMatch ? Color.accentColor.opacity(0.08) : Color.clear)
                      .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                          .strokeBorder(isSearchMatch ? Color.accentColor.opacity(0.42) : Color.clear, lineWidth: 1.2)
                      )
                  )
                  .animation(.easeInOut(duration: 0.2), value: isSearchMatch)
                  .id(msg.id)
                  .background(
                    GeometryReader { rowGeo in
                      Color.clear
                        .onAppear {
                          scrollController.reportRowHeight(id: msg.id, height: rowGeo.size.height)
                        }
                        .onChange(of: rowGeo.size.height) { _, newHeight in
                          scrollController.reportRowHeight(id: msg.id, height: newHeight)
                        }
                    }
                  )
                }
                if streamingBuffer.isActive {
                  StreamingMessageRowView(
                    buffer: streamingBuffer,
                    workspacePath: viewModel.effectiveConversationWorkspacePath
                  )
                  .id("streaming-active-turn")
                  .background(
                    GeometryReader { rowGeo in
                      Color.clear
                        .onAppear {
                          scrollController.reportRowHeight(id: "streaming-active-turn", height: rowGeo.size.height)
                        }
                        .onChange(of: rowGeo.size.height) { _, newHeight in
                          scrollController.reportRowHeight(id: "streaming-active-turn", height: newHeight)
                        }
                    }
                  )
                }
              }
              .coordinateSpace(name: "conversation-doc")
              .padding(.horizontal, 24)
              .padding(.vertical, 20)
              .background(
                GeometryReader { docGeo in
                  let frame = docGeo.frame(in: .named("conversation-viewport"))
                  Color.clear
                    .onAppear {
                      scrollController.reportViewportGeometry(
                        scrollOffsetY: -frame.minY,
                        contentHeight: frame.height,
                        viewportHeight: viewportGeo.size.height
                      )
                    }
                    .onChange(of: frame) { _, newFrame in
                      scrollController.reportViewportGeometry(
                        scrollOffsetY: -newFrame.minY,
                        contentHeight: newFrame.height,
                        viewportHeight: viewportGeo.size.height
                      )
                    }
                    .onChange(of: viewportGeo.size.height) { _, newViewportH in
                      scrollController.reportViewportGeometry(
                        scrollOffsetY: -frame.minY,
                        contentHeight: frame.height,
                        viewportHeight: newViewportH
                      )
                    }
                }
              )
              .background(ConversationScrollObserver(controller: scrollController))
            }
            .coordinateSpace(name: "conversation-viewport")
          }
          .onAppear {
            scrollController.syncMessages(
              viewModel.messages,
              isStreamingActive: streamingBuffer.isActive,
              streamingTextLength: streamingBuffer.text.count
            )
            if let restore = viewModel.pendingScrollRestore, !viewModel.messages.isEmpty {
              DispatchQueue.main.async {
                proxy.scrollTo(restore.anchorMessageID, anchor: .top)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                  scrollController.scrub(to: CGFloat(restore.scrollFraction))
                  viewModel.pendingScrollRestore = nil
                }
              }
            }
          }
          .onChange(of: viewModel.messages.map(\.id)) { _, _ in
            scrollController.syncMessages(
              viewModel.messages,
              isStreamingActive: streamingBuffer.isActive,
              streamingTextLength: streamingBuffer.text.count
            )
            if let restore = viewModel.pendingScrollRestore, !viewModel.messages.isEmpty {
              DispatchQueue.main.async {
                proxy.scrollTo(restore.anchorMessageID, anchor: .top)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                  scrollController.scrub(to: CGFloat(restore.scrollFraction))
                  viewModel.pendingScrollRestore = nil
                }
              }
            } else if viewModel.pendingScrollToMessageID == nil {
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
          }
          .onChange(of: scrollController.model.scrollFraction) { _, _ in
            viewModel.scheduleScrollPositionSave()
          }
          .onChange(of: streamingBuffer.isActive) { _, active in
            scrollController.syncMessages(
              viewModel.messages,
              isStreamingActive: active,
              streamingTextLength: streamingBuffer.text.count
            )
            if active {
              withAnimation(.easeOut(duration: 0.14)) {
                proxy.scrollTo("streaming-active-turn", anchor: .bottom)
              }
            }
          }
          .onChange(of: viewModel.pendingScrollToMessageID) { _, targetID in
            guard let targetID else { return }
            DispatchQueue.main.async {
              withAnimation(.easeOut(duration: 0.22)) {
                proxy.scrollTo(targetID, anchor: .center)
              }
              viewModel.pendingScrollToMessageID = nil
            }
          }

          if viewModel.messages.count >= 2 {
            Divider()
              .opacity(0.45)

            ConversationMinimapView(
              controller: scrollController,
              onSelectTarget: { targetID in
                withAnimation(.easeOut(duration: 0.16)) {
                  proxy.scrollTo(targetID, anchor: .top)
                }
              }
            )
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
        Text("ZCode Mac")
          .font(.system(size: 24, weight: .semibold))
        Text("Ludicrously fast, token-optimized ZCode — native for Apple Macs.")
          .font(.system(size: 14, weight: .medium))
          .foregroundStyle(.primary.opacity(0.85))
        Text("Zero Bloat · Fast Swift · Apple Vision · Native Tools · Autonomous Agent & Token Save Mode")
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

          if viewModel.hasSharedZCodeCredentialsFile {
            Button {
              viewModel.importCredentialsFromSharedZCode()
            } label: {
              Label("Import Existing Login", systemImage: "square.and.arrow.down")
            }
            .controlSize(.regular)
          }

          Button {
            viewModel.openInAppSettings(.general)
          } label: {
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
        HStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
          Text("Token Saver active: long Read/Bash outputs and older tool results are summarized or spilled to .zcode/compact/. Use Standard for verbatim accuracy.")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
          Button("Switch to Standard") {
            viewModel.requestTokenOptimizationMode(.standard)
          }
          .buttonStyle(.link)
          .font(.system(size: 12, weight: .medium))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.orange.opacity(0.10)))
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
          if viewModel.statusBannerIsSuccess {
            Image(systemName: "checkmark.circle.fill")
              .font(.system(size: 12))
              .foregroundStyle(.green)
          } else {
            ProgressView().controlSize(.mini)
          }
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

      if viewModel.pendingAuthPrompt != nil {
        signInRequiredCard
      } else if viewModel.engineMode == .nativeSwiftDirect && !viewModel.hasActiveCredentials && !viewModel.isGenerating {
        signedOutComposerBar
      }

      if let quotaResume = viewModel.quotaAutoResume {
        quotaAutoResumeBanner(quotaResume)
      }

      if viewModel.autoPilotEnabled {
        autoPilotBannerGroup
      }

      if let turns = viewModel.turnLimitReachedTurns {
        turnLimitBanner(turns: turns)
      } else if let loopNotice = viewModel.loopDetectedNotice {
        loopDetectedBanner(notice: loopNotice)
      }

      if viewModel.voiceInput.isRecording {
        HStack(spacing: 8) {
          Circle()
            .fill(Color.red)
            .frame(width: 7, height: 7)
          Text("Listening… speak your prompt")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.primary)
          Spacer()
          Button("Stop") {
            viewModel.stopVoiceInput()
          }
          .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
          RoundedRectangle(cornerRadius: 8)
            .fill(Color.red.opacity(0.08))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.red.opacity(0.25), lineWidth: 1))
        )
      } else if let voiceErr = viewModel.voiceInput.errorMessage {
        HStack(spacing: 8) {
          Image(systemName: "mic.slash")
            .font(.system(size: 11.5))
            .foregroundStyle(.red)
          Text(voiceErr)
            .font(.system(size: 11.5))
            .foregroundStyle(.red)
            .lineLimit(1)
          Spacer()
          Button("Open Settings") {
            viewModel.voiceInput.openPrivacySettings()
          }
          .controlSize(.mini)
          Button {
            viewModel.voiceInput.errorMessage = nil
          } label: {
            Image(systemName: "xmark")
              .font(.system(size: 10, weight: .semibold))
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
          RoundedRectangle(cornerRadius: 8)
            .fill(Color.red.opacity(0.06))
        )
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
            viewModel.setAutoPilotEnabled(!viewModel.autoPilotEnabled)
          } label: {
            HStack(spacing: 4) {
              Image(systemName: viewModel.autoPilotEnabled ? "bolt.badge.checkmark" : "bolt.slash")
                .font(.system(size: 11))
              Text("Auto-Pilot")
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
            }
            .foregroundStyle(viewModel.autoPilotEnabled ? Color.orange : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
              Capsule()
                .fill(viewModel.autoPilotEnabled ? Color.orange.opacity(0.14) : Color.primary.opacity(0.05))
            )
          }
          .buttonStyle(.plain)
          .help(
            viewModel.autoPilotEnabled
              ? "Auto-Pilot on: quota-exhausted and interrupted tasks auto-resume with a done/next/issues/plan summary, long jobs auto-continue, and ZCode Mac stays alive in the menu bar. Click to turn off."
              : "Auto-Pilot (off by default): auto-resumes quota-exhausted/interrupted tasks, auto-continues long jobs, escalates the model when stuck, and posts occasional major updates. Click to enable."
          )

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
            .overlay(alignment: .trailing) {
              // Peak-hours glyph: sun inside Mon–Fri 14:00–18:00 SGT, moon (50% rate) outside.
              if viewModel.directProvider.oauthProvider != nil {
                Image(systemName: viewModel.peakHoursNow ? "sun.max.fill" : "moon.fill")
                  .font(.system(size: 8, weight: .bold))
                  .foregroundStyle(viewModel.peakHoursNow ? Color.orange : Color.green)
                  .offset(x: 9, y: -9)
              }
            }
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
            Button {
              viewModel.showModelPopover.toggle()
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
            .buttonStyle(.plain)
            .popover(isPresented: $viewModel.showModelPopover, arrowEdge: .top) {
              ModelAndEffortPopover(viewModel: viewModel)
            }
            .disabled(viewModel.isGenerating)
            .help("Switch model or reasoning effort (⌃T to cycle effort, or /model <id>)")
          } else {
            Text(viewModel.composerEngineLabel)
              .font(.system(size: 11))
              .foregroundStyle(.tertiary)
              .lineLimit(1)
          }

          Button {
            viewModel.undoLastTurn()
          } label: {
            Image(systemName: "arrow.uturn.backward")
              .font(.system(size: 13, weight: .medium))
              .foregroundStyle(viewModel.canUndoTurn ? Color.secondary : Color.secondary.opacity(0.35))
              .padding(4)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .disabled(!viewModel.canUndoTurn)
          .help("Undo last turn & save prompt to Scratch Pad (⌥⌘Z)")

          Button {
            viewModel.toggleVoiceInput()
          } label: {
            Image(systemName: viewModel.voiceInput.isRecording ? "mic.fill" : "mic")
              .font(.system(size: 14, weight: .medium))
              .foregroundStyle(viewModel.voiceInput.isRecording ? Color.red : Color.secondary)
              .padding(4)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .disabled(viewModel.isGenerating)
          .help(viewModel.voiceInput.isRecording ? "Stop voice dictation" : "Dictate prompt with microphone")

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

  private var signInRequiredCard: some View {
    HStack(spacing: 12) {
      Image(systemName: viewModel.hasActiveCredentials ? "checkmark.circle.fill" : "person.badge.key.fill")
        .font(.system(size: 16))
        .foregroundStyle(viewModel.hasActiveCredentials ? Color.green : Color.accentColor)

      VStack(alignment: .leading, spacing: 2) {
        Text(viewModel.hasActiveCredentials ? "You're signed in" : "Sign in to send your prompt")
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(.primary)

        if viewModel.hasActiveCredentials {
          Text("Your prompt is ready to send.")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
        } else if let oauthProvider = viewModel.activeOAuthLoginProvider {
          HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text("Waiting for \(oauthProvider.displayName) sign-in in your browser…")
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
          }
        } else if let err = viewModel.authErrorMessage {
          Text(err)
            .font(.system(size: 11.5))
            .foregroundStyle(.red)
            .lineLimit(2)
        } else {
          Text("Connect your Z.AI account or add an API key to continue.")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
        }
      }

      Spacer()

      if viewModel.hasActiveCredentials {
        Button {
          viewModel.retryPendingAuthPromptIfNeeded()
        } label: {
          Label("Send Prompt", systemImage: "paperplane.fill")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      } else if viewModel.activeOAuthLoginProvider != nil {
        Button("Cancel") {
          viewModel.cancelOAuthLogin()
        }
        .controlSize(.small)
      } else {
        if viewModel.hasSharedZCodeCredentialsFile {
          Button("Import Existing Login") {
            viewModel.importCredentialsFromSharedZCode()
          }
          .controlSize(.small)
        }

        Button("Other Options…") {
          viewModel.openInAppSettings(.general)
        }
        .controlSize(.small)

        Button {
          viewModel.startOAuthLogin(provider: .zai)
        } label: {
          Label("Sign In with Z.AI", systemImage: "person.badge.key.fill")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      }

      Button {
        viewModel.dismissPendingAuthPrompt()
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .help("Dismiss")
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(
          (viewModel.hasActiveCredentials ? Color.green : Color.accentColor)
            .opacity(colorScheme == .dark ? 0.12 : 0.08)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 10)
            .strokeBorder(
              (viewModel.hasActiveCredentials ? Color.green : Color.accentColor).opacity(0.28),
              lineWidth: 1
            )
        )
    )
  }

  private var signedOutComposerBar: some View {
    HStack(spacing: 10) {
      Image(systemName: "person.badge.key")
        .font(.system(size: 13))
        .foregroundStyle(.secondary)

      if let oauthProvider = viewModel.activeOAuthLoginProvider {
        ProgressView().controlSize(.mini)
        Text("Waiting for \(oauthProvider.displayName) sign-in in your browser…")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      } else if let err = viewModel.authErrorMessage {
        Text(err)
          .font(.system(size: 12))
          .foregroundStyle(.red)
          .lineLimit(1)
      } else {
        Text("You're signed out — sign in to chat.")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      }

      Spacer()

      if viewModel.activeOAuthLoginProvider != nil {
        Button("Cancel") {
          viewModel.cancelOAuthLogin()
        }
        .controlSize(.small)
      } else {
        if viewModel.hasSharedZCodeCredentialsFile {
          Button("Import Login") {
            viewModel.importCredentialsFromSharedZCode()
          }
          .controlSize(.small)
        }

        Button("API Key…") {
          viewModel.openInAppSettings(.general)
        }
        .controlSize(.small)

        Button("Sign In with Z.AI") {
          viewModel.startOAuthLogin(provider: .zai)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 7)
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.04))
        .overlay(
          RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
        )
    )
  }

  private func quotaAutoResumeBanner(_ state: AppViewModel.QuotaAutoResumeState) -> some View {
    TimelineView(.periodic(from: .now, by: 30.0)) { context in
      let remainingSec = max(0, Int(state.resetAt.timeIntervalSince(context.date)))
      let hours = remainingSec / 3600
      let minutes = (remainingSec % 3600) / 60
      let countdown: String = {
        if remainingSec <= 0 { return "shortly" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(max(1, minutes))m"
      }()

      HStack(spacing: 10) {
        Image(systemName: state.isArmed ? "clock.arrow.circlepath" : "clock.badge.exclamationmark")
          .font(.system(size: 14))
          .foregroundStyle(state.isArmed ? Color.accentColor : Color.orange)
        Text(
          state.isArmed
            ? "Auto-resume scheduled when 5-hour quota resets (\(countdown))."
            : "5-hour quota reached — resets in \(countdown)."
        )
        .font(.system(size: 12))
        .foregroundStyle(.primary.opacity(0.9))
        Spacer()
        if state.isArmed {
          Button("Cancel") {
            viewModel.dismissQuotaAutoResume()
          }
          .controlSize(.small)
        } else {
          Button("Dismiss") {
            viewModel.dismissQuotaAutoResume()
          }
          .controlSize(.small)
          Button("Auto-resume") {
            viewModel.armQuotaAutoResume()
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .background(
        RoundedRectangle(cornerRadius: 10)
          .fill((state.isArmed ? Color.accentColor : Color.orange).opacity(0.08))
          .overlay(
            RoundedRectangle(cornerRadius: 10)
              .strokeBorder((state.isArmed ? Color.accentColor : Color.orange).opacity(0.25), lineWidth: 1)
          )
      )
    }
  }

  /// Auto-Pilot status strip: needs-attention first, then informational notices, the on-battery
  /// plug-in warning, the armed-resume countdown, and the live auto-continuing indicator.
  @ViewBuilder
  private var autoPilotBannerGroup: some View {
    if let attention = viewModel.needsAttentionNotice {
      autoPilotNoticeBanner(text: attention, symbol: "exclamationmark.triangle.fill", tint: .orange)
    }
    if let notice = viewModel.autoPilotNotice {
      autoPilotNoticeBanner(text: notice, symbol: "info.circle.fill", tint: .accentColor)
    }
    if viewModel.onBatteryPower, viewModel.isAutoPilotWorkActive {
      autoPilotNoticeBanner(
        text: "Running on battery — plug in your Mac so the Auto-Pilot job doesn't die.",
        symbol: "battery.25",
        tint: .orange
      )
    }
    if let entry = viewModel.nextArmedResumeForActiveSession {
      autoPilotResumeCountdownBanner(entry)
    }
    if viewModel.autoPilotContinuationActive {
      autoContinueBanner
    }
  }

  private func autoPilotNoticeBanner(text: String, symbol: String, tint: Color) -> some View {
    HStack(spacing: 10) {
      Image(systemName: symbol)
        .font(.system(size: 14))
        .foregroundStyle(tint)
      Text(text)
        .font(.system(size: 12))
        .foregroundStyle(.primary.opacity(0.9))
        .multilineTextAlignment(.leading)
      Spacer()
      Button("Dismiss") {
        viewModel.dismissAutoPilotNotice()
      }
      .controlSize(.small)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(tint.opacity(0.08))
        .overlay(
          RoundedRectangle(cornerRadius: 10)
            .strokeBorder(tint.opacity(0.25), lineWidth: 1)
        )
    )
  }

  private func autoPilotResumeCountdownBanner(_ entry: ResumeQueueEntry) -> some View {
    TimelineView(.periodic(from: .now, by: 30.0)) { context in
      let remainingSec = max(0, Int(entry.nextAttemptAt.timeIntervalSince(context.date)))
      let days = remainingSec / 86_400
      let hours = (remainingSec % 86_400) / 3_600
      let minutes = (remainingSec % 3_600) / 60
      let countdown: String = {
        if remainingSec <= 0 { return "moments" }
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(max(1, minutes))m"
      }()

      HStack(spacing: 10) {
        Image(systemName: "clock.arrow.circlepath")
          .font(.system(size: 14))
          .foregroundStyle(Color.accentColor)
        Text("Auto-Pilot resumes this task in \(countdown) (\(entry.reason.displayName)).")
          .font(.system(size: 12))
          .foregroundStyle(.primary.opacity(0.9))
        Spacer()
        Button("Stop") {
          viewModel.stopAutoPilotContinuation()
        }
        .controlSize(.small)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .background(
        RoundedRectangle(cornerRadius: 10)
          .fill(Color.accentColor.opacity(0.08))
          .overlay(
            RoundedRectangle(cornerRadius: 10)
              .strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 1)
          )
      )
    }
  }

  private var autoContinueBanner: some View {
    HStack(spacing: 10) {
      Image(systemName: "arrow.triangle.2.circlepath")
        .font(.system(size: 14))
        .foregroundStyle(Color.accentColor)
      Text("Auto-continuing (\(viewModel.autoContinueCount)) — the agent restarts itself and opens each turn with a done/next/issues/plan summary.")
        .font(.system(size: 12))
        .foregroundStyle(.primary.opacity(0.9))
      Spacer()
      Button("Stop") {
        viewModel.stopAutoPilotContinuation()
      }
      .controlSize(.small)
      .buttonStyle(.borderedProminent)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(Color.accentColor.opacity(0.08))
        .overlay(
          RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 1)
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
  var manualWorkTraceExpanded: Bool? = nil
  var copied = false
}

@MainActor
@Observable
private final class UserPromptCopyState {
  var isHovered = false
  var copied = false
}

@MainActor
@Observable
private final class ModelPopoverState {
  var searchQuery = ""
}

// MARK: - Live model traffic (shared by the model picker and the usage popover)

/// Color for a traffic level — green/yellow/orange/red from calm to throttled.
fileprivate func trafficColor(_ level: ModelBusynessTracker.Level) -> Color {
  switch level {
  case .calm: return Color.green
  case .busy: return Color.yellow
  case .congested: return Color.orange
  case .throttled: return Color.red
  }
}

/// Short status for a reading: the server-advised wait when throttled, else the sample detail.
fileprivate func trafficDetailText(_ reading: ModelBusynessTracker.Reading) -> String {
  if reading.level == .throttled, let until = reading.throttledUntil {
    return "retry in \(PeakHoursCalculator.countdownText(from: Date(), to: until))"
  }
  return reading.detail
}

/// 7pt dot reflecting a model's observed traffic. Renders nothing until the app has seen at least
/// one request for that model, so untouched rows stay uncluttered. Reading the revision counter in
/// `body` is what keeps it fresh between requests without a timer of its own.
private struct ModelTrafficDot: View {
  let viewModel: AppViewModel
  let provider: String
  let model: String

  var body: some View {
    // Reading the revision counter is what keeps this fresh between requests (the readings
    // themselves come from a function call, which `@Observable` cannot track).
    let _ = viewModel.busynessRevision
    let reading = viewModel.busynessReading(provider: provider, model: model)
    if reading.sampleCount > 0 {
      Circle()
        .fill(trafficColor(reading.level))
        .frame(width: 7, height: 7)
        .help("\(model): \(reading.level.label) · \(reading.detail)")
        .accessibilityLabel("\(model) traffic \(reading.level.label)")
    }
  }
}

/// One-line traffic status for a reading, e.g. `GLM-5.4 · Busy   1 throttled request in 15m`.
private struct ModelTrafficStrip: View {
  let reading: ModelBusynessTracker.Reading
  var model: String? = nil
  var showsLabel = true

  var body: some View {
    HStack(spacing: 6) {
      Circle()
        .fill(trafficColor(reading.level))
        .frame(width: 7, height: 7)
      if showsLabel {
        Text([model, reading.level.label].compactMap { $0 }.joined(separator: " · "))
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(.primary)
      }
      Text(trafficDetailText(reading))
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(1)
      Spacer()
    }
    .help(reading.detail)
  }
}

private struct ModelAndEffortPopover: View {
  @Bindable var viewModel: AppViewModel
  private let state = ModelPopoverState()

  var body: some View {
    @Bindable var pop = state
    let query = pop.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

    VStack(alignment: .leading, spacing: 0) {
      // Provider header
      HStack(spacing: 8) {
        Image(systemName: "sparkles")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(Color.accentColor)
        Text(viewModel.directProvider.displayName)
          .font(.system(size: 13, weight: .semibold))
        if viewModel.hasActiveCredentials {
          Text("Connected")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
        }
        Spacer()
        Button {
          viewModel.showModelPopover = false
          viewModel.openInAppSettings(.general)
        } label: {
          Image(systemName: "chevron.right")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("Configure Providers & Custom Model…")
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 11)

      Divider()

      // Search models header
      HStack(spacing: 6) {
        Text("Models")
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(.secondary)
        Image(systemName: "magnifyingglass")
          .font(.system(size: 11))
          .foregroundStyle(.tertiary)
        TextField("Search models…", text: $pop.searchQuery)
          .textFieldStyle(.plain)
          .font(.system(size: 11.5))
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 8)

      // Model rows
      ScrollView {
        VStack(alignment: .leading, spacing: 2) {
          ForEach(viewModel.availableModelGroups, id: \.provider) { group in
            let filtered = group.models.filter {
              query.isEmpty || $0.lowercased().contains(query) || group.provider.displayName.lowercased().contains(query)
            }
            if !filtered.isEmpty {
              if viewModel.availableModelGroups.count > 1 {
                Text(group.provider.displayName)
                  .font(.system(size: 10, weight: .semibold))
                  .foregroundStyle(.tertiary)
                  .padding(.horizontal, 10)
                  .padding(.top, 6)
                  .padding(.bottom, 2)
              }

              ForEach(filtered, id: \.self) { model in
                let isSelected = group.provider == viewModel.directProvider && model == viewModel.directModel
                let modelMultipliers = PeakHoursCalculator.multipliers(forModel: model)
                Button {
                  viewModel.selectSessionModel(model, provider: group.provider)
                  viewModel.showModelPopover = false
                } label: {
                  HStack(spacing: 7) {
                    Text(model)
                      .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                      .foregroundStyle(.primary)
                    if supportsVisionBadge(model) {
                      Text("Vision")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                    if let multipliers = modelMultipliers {
                      // Peak/off-peak quota multipliers, e.g. `2× peak / 0.67× off-peak` for GLM-5.4.
                      Text("\(PeakHoursCalculator.multiplierChip(isPeak: true, peak: multipliers.peak, offPeak: multipliers.offPeak)) peak / \(PeakHoursCalculator.multiplierChip(isPeak: false, peak: multipliers.peak, offPeak: multipliers.offPeak)) off-peak")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                        .help("Quota multipliers during peak (Mon–Fri 14:00–18:00 SGT) vs off-peak billing periods")
                    }
                    ModelTrafficDot(viewModel: viewModel, provider: group.provider.rawValue, model: model)
                    Spacer()
                    if isSelected {
                      Image(systemName: "checkmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    }
                  }
                  .padding(.horizontal, 10)
                  .padding(.vertical, 6)
                  .background(
                    RoundedRectangle(cornerRadius: 7)
                      .fill(isSelected ? Color.primary.opacity(0.07) : Color.clear)
                  )
                  .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
              }
            }
          }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 8)
      }
      .frame(maxHeight: 200)

      // Peak/off-peak billing status strip (Coding Plans only).
      if viewModel.directProvider.oauthProvider != nil {
        Divider()
        HStack(spacing: 6) {
          Image(systemName: viewModel.peakHoursNow ? "sun.max.fill" : "moon.fill")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(viewModel.peakHoursNow ? Color.orange : Color.green)
          Text(viewModel.peakHoursTooltipSummary)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
          Spacer()
          if let multiplier = viewModel.currentModelQuotaMultiplierDisplay {
            Text(multiplier)
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundStyle(viewModel.peakHoursNow ? Color.orange : Color.green)
              .monospacedDigit()
          }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
      }

      // Live traffic strip: the active model's observed congestion, so users can decide
      // whether to retry now or wait for lighter traffic.
      if viewModel.currentModelBusyness.sampleCount > 0 {
        Divider()
        ModelTrafficStrip(reading: viewModel.currentModelBusyness, model: viewModel.directModel)
          .padding(.horizontal, 14)
          .padding(.vertical, 8)
      }

      Divider()

      // Flash-first model cascade (Auto-Pilot escalation ladder)
      if !viewModel.effectiveCascadeChain.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Text("Model cascade")
              .font(.system(size: 12))
              .foregroundStyle(.secondary)
            if let model = viewModel.activeCascadeModel,
              let tier = viewModel.activeCascadeTierIndex,
              viewModel.modelCascade.isEnabled
            {
              Text("tier \(tier + 1)/\(viewModel.effectiveCascadeChain.count) · \(model)")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.accentColor.opacity(0.10)))
                .lineLimit(1)
            }
            Spacer()
            Toggle("", isOn: Binding(
              get: { viewModel.modelCascade.isEnabled },
              set: { enabled in
                var config = viewModel.modelCascade
                config.isEnabled = enabled
                viewModel.setModelCascadeConfig(config)
              }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .help(
              viewModel.modelCascade.isEnabled
                ? "Cascade on: starts on the cheapest tier and escalates automatically when the agent struggles (loop halt, repeated identical calls, repeated provider errors). Turn off to pin the selected model."
                : "Cascade off: the selected model is pinned. Turn on to start cheap (Flash-first) and escalate automatically."
            )
          }

          HStack(spacing: 4) {
            ForEach(Array(viewModel.effectiveCascadeChain.enumerated()), id: \.offset) { idx, model in
              let isCurrent = viewModel.modelCascade.isEnabled && viewModel.activeCascadeTierIndex == idx
              Text(model.replacingOccurrences(of: "GLM-", with: ""))
                .font(.system(size: 10.5, weight: isCurrent ? .semibold : .regular))
                .foregroundStyle(isCurrent ? Color.white : .secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(
                  Capsule().fill(isCurrent ? Color.accentColor : Color.primary.opacity(0.07))
                )
              if idx < viewModel.effectiveCascadeChain.count - 1 {
                Image(systemName: "arrow.right")
                  .font(.system(size: 9, weight: .semibold))
                  .foregroundStyle(.tertiary)
              }
            }
          }
          Text("Escalates on difficulty: tool-loop halt · repeated identical calls · repeated provider errors. Turn-limit pauses never escalate.")
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
        }
        .padding(14)
      }

      Divider()

      // Graphical Effort section
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("Effort")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
          Text(viewModel.reasoningEffort.displayName)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.primary)
          Spacer()
          Text("⌃T")
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
              RoundedRectangle(cornerRadius: 5)
                .fill(Color.primary.opacity(0.07))
            )
        }

        ReasoningEffortSlider(
          effort: Binding(
            get: { viewModel.reasoningEffort },
            set: { viewModel.setReasoningEffort($0) }
          )
        )
      }
      .padding(14)
    }
    .frame(width: 280)
  }

  private func supportsVisionBadge(_ model: String) -> Bool {
    let lower = model.lowercased()
    return lower.contains("glm-5.4") || lower.contains("flash") || lower.contains("claude") || lower.contains("gpt-4") || lower.contains("o4")
  }
}

private struct ReasoningEffortSlider: View {
  @Binding var effort: ReasoningEffort
  private let levels = ReasoningEffort.allCases

  var body: some View {
    let selectedIndex = levels.firstIndex(of: effort) ?? 0
    let maxIndex = max(1, levels.count - 1)
    let fraction = CGFloat(selectedIndex) / CGFloat(maxIndex)

    GeometryReader { geo in
      let trackHeight: CGFloat = 24
      let thumbDiameter: CGFloat = 20
      let usableWidth = max(1, geo.size.width - thumbDiameter - 4)
      let thumbX = 2 + usableWidth * fraction

      ZStack(alignment: .leading) {
        // Base capsule track
        Capsule()
          .fill(Color.primary.opacity(0.1))
          .frame(height: trackHeight)

        // Gradient active fill
        Capsule()
          .fill(
            LinearGradient(
              colors: effort == .off
                ? [Color.secondary.opacity(0.35), Color.secondary.opacity(0.45)]
                : [Color(red: 0.14, green: 0.78, blue: 0.48), Color(red: 0.08, green: 0.68, blue: 0.90), Color(red: 0.05, green: 0.52, blue: 0.96)],
              startPoint: .leading,
              endPoint: .trailing
            )
          )
          .frame(width: max(trackHeight, thumbX + thumbDiameter + 2), height: trackHeight)

        // Subtle step ticks
        HStack(spacing: 0) {
          ForEach(0..<levels.count, id: \.self) { idx in
            Circle()
              .fill(Color.white.opacity(idx <= selectedIndex ? 0.5 : 0.25))
              .frame(width: 3.5, height: 3.5)
            if idx < levels.count - 1 {
              Spacer()
            }
          }
        }
        .padding(.horizontal, thumbDiameter / 2)

        // White circular thumb
        Circle()
          .fill(Color.white)
          .shadow(color: .black.opacity(0.25), radius: 2, x: 0, y: 1)
          .frame(width: thumbDiameter, height: thumbDiameter)
          .offset(x: thumbX)
      }
      .frame(height: trackHeight)
      .contentShape(Rectangle())
      .gesture(
        DragGesture(minimumDistance: 0)
          .onChanged { value in
            let clamped = min(max(0, value.location.x - thumbDiameter / 2), usableWidth)
            let ratio = clamped / usableWidth
            let nearest = Int((ratio * CGFloat(maxIndex)).rounded())
            let clampedIdx = min(max(0, nearest), levels.count - 1)
            if effort != levels[clampedIdx] {
              effort = levels[clampedIdx]
            }
          }
      )
    }
    .frame(height: 24)
  }
}

/// Attachments ZCode 4.2.x stored as `file` parts on a user message. Attachments whose original
/// local file still exists reuse the deliverable chip strip (lens preview, reveal, open); files
/// ZCode copied into its artifact store, or that no longer exist, appear as inert name chips.
private struct ImportedAttachmentChips: View {
  let attachments: [ChatAttachment]
  let workspacePath: String

  private var deliverables: [GeneratedDeliverable] {
    var seen = Set<String>()
    return attachments.compactMap { attachment in
      guard let path = attachment.filePath, !seen.contains(path),
        FileManager.default.fileExists(atPath: path)
      else { return nil }
      seen.insert(path)
      let url = URL(fileURLWithPath: path)
      let ext = url.pathExtension.lowercased()
      return GeneratedDeliverable(
        url: url,
        wasCreated: false,
        isDocument: ["md", "markdown", "html", "htm", "pdf", "svg", "txt"].contains(ext),
        isExternal: true
      )
    }
  }

  private var unavailable: [ChatAttachment] {
    let localPaths = Set(deliverables.map(\.url.path))
    return attachments.filter { $0.filePath.map(localPaths.contains) != true }
  }

  var body: some View {
    HStack {
      Spacer(minLength: 72)
      VStack(alignment: .trailing, spacing: 6) {
        let local = deliverables
        if !local.isEmpty {
          GeneratedFilesChipStrip(deliverables: local, workspacePath: workspacePath)
            .frame(maxWidth: 420, alignment: .trailing)
        }
        let missing = unavailable
        if !missing.isEmpty {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
              ForEach(missing) { attachment in
                HStack(spacing: 5) {
                  Image(systemName: attachment.isImage ? "photo" : "doc")
                  Text(attachment.fileName).lineLimit(1)
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.06)))
                .help(attachment.mimeType ?? "Attachment (original file unavailable)")
              }
            }
          }
          .frame(maxWidth: 360, alignment: .trailing)
        }
      }
    }
  }
}

private struct UserPromptBubbleView: View {
  @Environment(\.zcodeFontScale) private var fontScale
  @Environment(\.zcodeSearchHighlightTerms) private var searchHighlightTerms
  @Environment(\.colorScheme) private var colorScheme
  let text: String
  private let copyState = UserPromptCopyState()

  var body: some View {
    HStack {
      Spacer(minLength: 72)

      VStack(alignment: .trailing, spacing: 3) {
        Group {
          if searchHighlightTerms.isEmpty {
            Text(text)
          } else {
            Text(ZCodeTheme.highlightedAttributedString(text, terms: searchHighlightTerms, scheme: colorScheme))
          }
        }
        .font(.system(size: 13.5 * fontScale))
          .lineSpacing(3 * fontScale)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 14)
          .padding(.vertical, 10)
          .background(
            RoundedRectangle(cornerRadius: 14)
              .fill(Color.primary.opacity(0.08))
          )
          .contextMenu {
            Button {
              GeneratedFileAccess.copyText(text)
              triggerCopiedFeedback()
            } label: {
              Label("Copy Prompt", systemImage: "doc.on.doc")
            }
          }

        Button {
          GeneratedFileAccess.copyText(text)
          triggerCopiedFeedback()
        } label: {
          HStack(spacing: 3) {
            Image(systemName: copyState.copied ? "checkmark" : "doc.on.doc")
              .font(.system(size: 10))
            Text(copyState.copied ? "Copied" : "Copy")
              .font(.system(size: 10.5, weight: .medium))
          }
          .foregroundStyle(copyState.copied ? Color.green : Color.secondary)
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(copyState.isHovered || copyState.copied ? 1.0 : 0.45)
        .help(copyState.copied ? "Copied prompt" : "Copy prompt")
      }
    }
    .padding(.top, 6)
    .onHover { hovering in
      withAnimation(.easeInOut(duration: 0.12)) {
        copyState.isHovered = hovering
      }
    }
  }

  private func triggerCopiedFeedback() {
    copyState.copied = true
    Task {
      try? await Task.sleep(for: .seconds(1.5))
      copyState.copied = false
    }
  }
}

private struct MessageRowView: View {
  let message: ChatMessage
  let workspacePath: String
  var speechOutput: NativeSpeechOutputService? = nil
  var onFork: (() -> Void)? = nil
  var onUndo: (() -> Void)? = nil

  var body: some View {
    switch message.role {
    case .user:
      VStack(alignment: .trailing, spacing: 6) {
        if !message.attachments.isEmpty {
          ImportedAttachmentChips(attachments: message.attachments, workspacePath: workspacePath)
        }
        UserPromptBubbleView(text: message.text)
      }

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
        messageID: message.id,
        segments: message.effectiveSegments,
        fallbackText: message.text,
        model: message.model,
        startedAt: message.timestamp,
        completedDurationMs: message.durationMs,
        isStreaming: message.isStreaming,
        wasInterrupted: message.wasInterrupted,
        compactedPlaceholder: message.compactedPlaceholder,
        activeTools: [],
        workspacePath: workspacePath,
        speechOutput: speechOutput,
        onFork: onFork,
        onUndo: onUndo
      )
    }
  }
}

/// Chronological assistant turn matching upstream ZCode's `ConversationTurnGroup`:
/// top live/final elapsed time counter header, collapsible chronological trace
/// (`Thought N seconds`, narration, grouped tool rows `Ran N commands`), and anchored final response.
private struct AssistantTurnView: View {
  var messageID: String = ""
  let segments: [AssistantTurnSegment]
  let fallbackText: String
  let model: String?
  let startedAt: Date
  let completedDurationMs: Int?
  let isStreaming: Bool
  let wasInterrupted: Bool
  let compactedPlaceholder: Bool
  let activeTools: [StreamingToolStatus]
  @Environment(\.zcodeSearchHighlightTerms) private var searchHighlightTerms
  @Environment(\.colorScheme) private var colorScheme
  let workspacePath: String
  var speechOutput: NativeSpeechOutputService? = nil
  var onFork: (() -> Void)? = nil
  var onUndo: (() -> Void)? = nil

  private let renderState = MessageRenderState()

  private func traceMatchesSearch(_ trace: [AssistantTurnSegment], terms: [String]) -> Bool {
    guard !terms.isEmpty else { return false }
    for seg in trace {
      switch seg {
      case .thought(_, let thoughtText, _):
        if terms.contains(where: { thoughtText.localizedCaseInsensitiveContains($0) }) {
          return true
        }
      case .text(_, let content):
        if terms.contains(where: { content.localizedCaseInsensitiveContains($0) }) {
          return true
        }
      case .toolGroup(_, _, let tools):
        if tools.contains(where: { tool in
          terms.contains(where: { tool.summary.localizedCaseInsensitiveContains($0) || tool.toolName.localizedCaseInsensitiveContains($0) })
        }) {
          return true
        }
      }
    }
    return false
  }

  private func rawMarkdownText(_ source: String) -> Text {
    if searchHighlightTerms.isEmpty {
      return Text(source)
    }
    return Text(ZCodeTheme.highlightedAttributedString(source, terms: searchHighlightTerms, scheme: colorScheme))
  }

  var body: some View {
    @Bindable var state = renderState
    let split = AssistantTurnSegment.splitTraceAndFinalAnswer(segments)
    let hasTrace = !split.trace.isEmpty || !activeTools.isEmpty
    let defaultTraceOpen = isStreaming || (split.finalText == nil && !wasInterrupted) || traceMatchesSearch(split.trace, terms: searchHighlightTerms)
    let isTraceOpen = state.manualWorkTraceExpanded ?? defaultTraceOpen
    let showHeader = isStreaming || hasTrace || completedDurationMs != nil || wasInterrupted
    let rawSource = fallbackText.isEmpty ? (split.finalText ?? "") : fallbackText
    let copyableResponseText: String = {
      if let final = split.finalText, !final.isEmpty { return final }
      return fallbackText
    }()

    VStack(alignment: .leading, spacing: 12) {
      if showHeader {
        VStack(alignment: .leading, spacing: 8) {
          HStack(spacing: 8) {
            if hasTrace {
              Button {
                state.manualWorkTraceExpanded = !isTraceOpen
              } label: {
                HStack(spacing: 6) {
                  turnElapsedLabel
                  Image(systemName: isTraceOpen ? "chevron.down" : "chevron.right")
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
          }

          Divider()
            .opacity(0.55)
        }
      }

      if isTraceOpen && hasTrace {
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
                rawMarkdownText(content)
                  .font(.system(size: 12, design: .monospaced))
                  .textSelection(.enabled)
                  .fixedSize(horizontal: false, vertical: true)
              } else {
                MarkdownContentView(text: content, workspacePath: workspacePath)
              }

            case .toolGroup(_, let category, let tools):
              ToolSummaryGroupRow(category: category, tools: tools, workspacePath: workspacePath)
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
          rawMarkdownText(finalAnswer)
            .font(.system(size: 12, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        } else {
          MarkdownContentView(text: finalAnswer, workspacePath: workspacePath)
        }
      } else if !hasTrace && !fallbackText.isEmpty {
        if state.showRawMarkdown {
          rawMarkdownText(fallbackText)
            .font(.system(size: 12, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        } else {
          MarkdownContentView(text: fallbackText, workspacePath: workspacePath)
        }
      }

      if !isStreaming {
        let turnTools = segments.flatMap { segment -> [ToolCallRecord] in
          if case .toolGroup(_, _, let tools) = segment { return tools }
          return []
        }
        let deliverables = GeneratedFileAccess.extractDeliverables(from: turnTools, workspacePath: workspacePath)
        if !deliverables.isEmpty {
          GeneratedFilesChipStrip(deliverables: deliverables, workspacePath: workspacePath)
        }

        if !copyableResponseText.isEmpty || !rawSource.isEmpty {
          HStack(spacing: 12) {
            if !copyableResponseText.isEmpty {
              Button {
                GeneratedFileAccess.copyText(copyableResponseText)
                state.copied = true
                Task {
                  try? await Task.sleep(for: .seconds(1.5))
                  state.copied = false
                }
              } label: {
                HStack(spacing: 4) {
                  Image(systemName: state.copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10.5))
                  Text(state.copied ? "Copied" : "Copy")
                    .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(state.copied ? Color.green : Color.secondary)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .help(state.copied ? "Copied response" : "Copy response")
            }

            if !copyableResponseText.isEmpty, let speechOutput, !messageID.isEmpty {
              let isSpeaking = speechOutput.speakingMessageID == messageID
              Button {
                speechOutput.toggleSpeak(messageID: messageID, markdownText: copyableResponseText)
              } label: {
                HStack(spacing: 4) {
                  Image(systemName: isSpeaking ? "stop.circle.fill" : "speaker.wave.2")
                    .font(.system(size: 10.5))
                  Text(isSpeaking ? "Stop" : "Speak")
                    .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(isSpeaking ? Color.accentColor : Color.secondary)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .help(isSpeaking ? "Stop speaking response" : "Speak response aloud")
            }

            if !rawSource.isEmpty {
              Button {
                state.showRawMarkdown.toggle()
              } label: {
                HStack(spacing: 4) {
                  Image(systemName: state.showRawMarkdown ? "doc.richtext" : "doc.plaintext")
                    .font(.system(size: 10.5))
                  Text(state.showRawMarkdown ? "Rendered" : "Raw")
                    .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .help(state.showRawMarkdown ? "Show Rendered Markdown" : "Show Raw Markdown")
            }

            if let onFork, !messageID.isEmpty {
              Button {
                onFork()
              } label: {
                HStack(spacing: 4) {
                  Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 10.5))
                  Text("Fork")
                    .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .help("Fork conversation from this response")
            }

            if let onUndo {
              Button {
                onUndo()
              } label: {
                HStack(spacing: 4) {
                  Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 10.5))
                  Text("Undo")
                    .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .help("Undo this turn & save prompt to Scratch Pad (⌥⌘Z)")
            }

            Text(RelativeAgeFormatter.ago(startedAt))
              .font(.system(size: 10.5))
              .foregroundStyle(.tertiary)
              .monospacedDigit()

            Spacer()
          }
          .padding(.top, 2)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, 4)
    .onChange(of: isStreaming) { _, streaming in
      if !streaming {
        state.manualWorkTraceExpanded = nil
      }
    }
    .contextMenu {
      if !isStreaming && !copyableResponseText.isEmpty {
        Button {
          GeneratedFileAccess.copyText(copyableResponseText)
        } label: {
          Label("Copy Response", systemImage: "doc.on.doc")
        }
      }
      if !isStreaming && !copyableResponseText.isEmpty, let speechOutput, !messageID.isEmpty {
        let isSpeaking = speechOutput.speakingMessageID == messageID
        Button {
          speechOutput.toggleSpeak(messageID: messageID, markdownText: copyableResponseText)
        } label: {
          Label(isSpeaking ? "Stop Speaking" : "Speak Response", systemImage: isSpeaking ? "stop.circle.fill" : "speaker.wave.2")
        }
      }
      if !isStreaming, let onFork, !messageID.isEmpty {
        Button {
          onFork()
        } label: {
          Label("Fork Conversation", systemImage: "arrow.triangle.branch")
        }
      }
      if !isStreaming && !rawSource.isEmpty {
        Button {
          GeneratedFileAccess.copyText(fullTurnMarkdown(segments: segments, fallbackText: fallbackText))
        } label: {
          Label("Copy Full Turn", systemImage: "doc.plaintext")
        }
      }
    }
  }

  private func fullTurnMarkdown(segments: [AssistantTurnSegment], fallbackText: String) -> String {
    guard !segments.isEmpty else { return fallbackText }
    var parts: [String] = []
    for segment in segments {
      switch segment {
      case .thought(_, let text, let duration):
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
          parts.append("> Thought (\(WorkDurationFormatter.formatCompleted(durationMs: Int(duration * 1000)))):\n> \(trimmed.replacingOccurrences(of: "\n", with: "\n> "))")
        }
      case .text(_, let content):
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
          parts.append(trimmed)
        }
      case .toolGroup(_, let category, let tools):
        let summaryList = tools.map { "- \($0.toolName): \($0.summary)" }.joined(separator: "\n")
        parts.append("**\(category.completedLabel(count: tools.count))**\n\(summaryList)")
      }
    }
    return parts.isEmpty ? fallbackText : parts.joined(separator: "\n\n")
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
  @Environment(\.zcodeSearchHighlightTerms) private var searchHighlightTerms
  @Environment(\.colorScheme) private var colorScheme
  let text: String
  let durationSeconds: Double
  let isThinking: Bool
  private let state = ThoughtRowState()

  var body: some View {
    @Bindable var row = state
    let matchesSearch = searchHighlightTerms.contains { text.localizedCaseInsensitiveContains($0) }
    let isExpanded = row.isExpanded || matchesSearch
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
          if isExpanded {
            Image(systemName: "chevron.down")
              .font(.system(size: 9.5, weight: .semibold))
              .foregroundStyle(.tertiary)
          }
          Spacer()
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if isExpanded {
        Group {
          if searchHighlightTerms.isEmpty {
            Text(text)
          } else {
            Text(ZCodeTheme.highlightedAttributedString(text, terms: searchHighlightTerms, scheme: colorScheme))
          }
        }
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
  var workspacePath: String = ""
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
            ToolCallDisclosureCard(tool: tool, workspacePath: workspacePath)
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
  var workspacePath: String = ""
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
        if (tool.toolName == "Write" || tool.toolName == "Edit"),
          (tool.exitCode ?? 0) == 0,
          let fileURL = GeneratedFileAccess.resolveURL(rawPath: tool.summary, workspacePath: workspacePath)
        {
          FileActionMenu(fileURL: fileURL, workspacePath: workspacePath)
        }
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
  let onStop: (SubagentRunRecord) -> Void
  let onStopAll: () -> Void
  let onResume: (SubagentRunRecord) -> Void
  private let state = SubagentPanelState()

  var body: some View {
    @Bindable var panel = state
    let runningCount = runs.filter { $0.canStop }.count
    let interruptedCount = runs.filter { $0.status.canResume }.count

    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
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

        if runningCount > 1 {
          Button {
            onStopAll()
          } label: {
            Label("Stop All", systemImage: "stop.fill")
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .help("Stop all running and queued subagents.")
        }
      }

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
                onStop: { onStop(run) },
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
  let onStop: () -> Void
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
            if run.status == .running, let activeTool = run.activeToolName, !activeTool.isEmpty {
              Text("Running \(activeTool)…")
                .font(.system(size: 10.5))
                .foregroundStyle(Color.accentColor)
                .lineLimit(1)
            } else if !run.toolCalls.isEmpty {
              Text("\(run.toolCalls.count) tools")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
            }
            if let elapsedLabel = formattedDuration {
              Text(elapsedLabel)
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .monospacedDigit()
            }
            Spacer()
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if run.canStop {
          Button {
            onStop()
          } label: {
            Label("Stop", systemImage: "stop.fill")
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .help("Stop this subagent.")
        } else if run.status.canResume {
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
                ToolCallDisclosureCard(tool: tool, workspacePath: run.workspacePath)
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
      Text(statusLabel)
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(statusColor)
    }
  }

  private var statusLabel: String {
    if run.status == .interrupted && run.stopInitiator == "user" {
      return "Stopped"
    }
    return run.status.displayName
  }

  private var formattedDuration: String? {
    let end = run.endedAt ?? (run.status == .running ? Date() : nil)
    guard let end else { return nil }
    let seconds = max(0, Int(end.timeIntervalSince(run.startedAt)))
    if seconds < 60 {
      return "\(seconds)s"
    }
    return "\(seconds / 60)m \(seconds % 60)s"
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
        } else {
          Text("Standard")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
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
        if viewModel.preferences.tokenOptimizationMode == .saver {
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
      } else if viewModel.preferences.tokenOptimizationMode == .saver {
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
      } else {
        Divider()
        Text("Standard mode (4.2.0 baseline) — switch to Token Saver for compaction & outlining.")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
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
      // Peak-hours status card (Coding Plans only): current period, next flip, and the
      // active model's current quota multiplier.
      if viewModel.directProvider.oauthProvider != nil {
        peakHoursCard
        Divider()
      }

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

  // MARK: Peak-hours card

  private var peakHoursCard: some View {
    let now = Date()
    let next = viewModel.peakHoursNextTransition
    let multipliers = viewModel.currentModelPeakMultipliers
    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Image(systemName: viewModel.peakHoursNow ? "sun.max.fill" : "moon.fill")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(viewModel.peakHoursNow ? Color.orange : Color.green)
        VStack(alignment: .leading, spacing: 1) {
          Text(viewModel.peakHoursNow ? "Peak hours" : "Off-peak")
            .font(.system(size: 13, weight: .semibold))
          Text(
            viewModel.peakHoursNow
              ? "Standard credit rate · Mon–Fri 14:00–18:00 SGT"
              : "50% credit rate · higher concurrency limits"
          )
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
        }
        Spacer()
        if let multipliers {
          // Chip: the multiplier billed right now for this model.
          let current = viewModel.peakHoursNow ? multipliers.peak : multipliers.offPeak
          VStack(alignment: .trailing, spacing: 3) {
            Text(PeakHoursCalculator.multiplierDisplay(current: current))
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(viewModel.peakHoursNow ? Color.orange : Color.green)
              .padding(.horizontal, 6)
              .padding(.vertical, 1.5)
              .background(
                Capsule().fill((viewModel.peakHoursNow ? Color.orange : Color.green).opacity(0.12))
              )
            Text("\(PeakHoursCalculator.multiplierChip(isPeak: !viewModel.peakHoursNow, peak: multipliers.peak, offPeak: multipliers.offPeak)) in \(viewModel.peakHoursNow ? "off-peak" : "peak")")
              .font(.system(size: 9.5))
              .foregroundStyle(.tertiary)
              .monospacedDigit()
          }
        }
      }

      if let next {
        HStack(spacing: 5) {
          Image(systemName: next.entersPeak ? "sun.max" : "moon")
            .font(.system(size: 9.5))
            .foregroundStyle(.tertiary)
          Text(next.entersPeak ? "Peak starts" : "Off-peak starts")
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
          Text("\(PeakHoursCalculator.singaporeTimeString(for: next.date)) SGT · in \(PeakHoursCalculator.countdownText(from: now, to: next.date))")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
            .monospacedDigit()
          Spacer()
        }
      }

      // Live traffic for the active model — the other half of "when should I retry?".
      if viewModel.currentModelBusyness.sampleCount > 0 {
        HStack(spacing: 5) {
          Text("Traffic")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
          ModelTrafficStrip(reading: viewModel.currentModelBusyness, showsLabel: false)
        }
      }

      Text(PeakHoursCalculator.windowDescription)
        .font(.system(size: 9.5))
        .foregroundStyle(.tertiary)
    }
    .padding(12)
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill((viewModel.peakHoursNow ? Color.orange : Color.green).opacity(0.07))
        .overlay(
          RoundedRectangle(cornerRadius: 10)
            .strokeBorder((viewModel.peakHoursNow ? Color.orange : Color.green).opacity(0.18), lineWidth: 1)
        )
    )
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
