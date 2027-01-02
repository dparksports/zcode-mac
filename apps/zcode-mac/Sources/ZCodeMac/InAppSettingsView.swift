import Observation
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import ZCodeCore

@MainActor
@Observable
private final class MemoryEditorState {
  var title: String = ""
  var content: String = ""
}

struct InAppSettingsView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Bindable var viewModel: AppViewModel
  private let memoryEditor = MemoryEditorState()

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 10) {
        Image(systemName: viewModel.selectedSettingsSection.symbolName)
          .font(.system(size: 16, weight: .medium))
          .foregroundStyle(.secondary)
        Text(viewModel.selectedSettingsSection.title)
          .font(.system(size: 20, weight: .semibold))
        Spacer()
      }
      .padding(.horizontal, 24)
      .padding(.top, 20)
      .padding(.bottom, 14)

      Divider()

      if viewModel.selectedSettingsSection == .usageStats {
        TokenTelemetryView(viewModel: viewModel)
      } else if viewModel.selectedSettingsSection == .plugins {
        PluginMarketplaceView(viewModel: viewModel)
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 18) {
            sectionBody
          }
          .padding(24)
          .frame(maxWidth: 760, alignment: .leading)
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background(ZCodeTheme.canvasBackground(colorScheme))
  }

  @ViewBuilder
  private var sectionBody: some View {
    switch viewModel.selectedSettingsSection {
    case .general:
      generalSection
    case .appearance:
      appearanceSection
    case .modelSettings:
      modelSettingsSection
    case .autoPilot:
      autoPilotSection
    case .browserUse:
      capabilityInfoCard(
        title: "Browser Use",
        detail: "ZCode Mac runs 100% natively in Swift without bundling Chromium or Node.js. Web tasks can be driven via Bash/curl or MCP browser servers configured in ~/.zcode/v2/setting.json.",
        badge: "Optional via MCP"
      )
    case .computerUse:
      capabilityInfoCard(
        title: "Computer Use",
        detail: "macOS Accessibility & Screen Recording permissions are only requested if you enable an external Computer Use MCP server or local automation script.",
        badge: "macOS Native"
      )
    case .remoteDevices:
      remoteDevicesSection
    case .keyboardShortcuts:
      keyboardShortcutsSection
    case .personalization:
      personalizationSection
    case .behaviorAndTools:
      behaviorAndToolsSection
    case .memory:
      memorySection
    case .subagents:
      discoveredListSection(
        title: "Discovered Subagents (~/.zcode/cli/agents, Read-Only)",
        emptyText: "No subagent profiles found in ~/.zcode/cli/agents.",
        items: viewModel.discoveredSubagents
      )
    case .plugins:
      EmptyView()
    case .mcpServers:
      discoveredListSection(
        title: "Configured MCP Servers (~/.zcode/v2/setting.json, Read-Only)",
        emptyText: "No MCP servers configured in ~/.zcode/v2/setting.json.",
        items: viewModel.discoveredMCPServers
      )
    case .skills:
      discoveredListSection(
        title: "Discovered Skills (SKILL.md)",
        emptyText: "No SKILL.md files found in workspace .agents/skills or plugin directories.",
        items: viewModel.discoveredSkills
      )
    case .commands:
      commandsSection
    case .hooks:
      capabilityInfoCard(
        title: "Hooks",
        detail: "Git hooks (e.g. .husky/pre-push) run automatically when the agent executes git commands in your workspace. Native pre/post-tool approval gating is controlled via your active Permission Mode.",
        badge: "Active"
      )
    case .dataSync:
      dataSyncSection
    case .usageStats:
      EmptyView()
    case .projectManagement:
      projectManagementSection
    case .worktrees:
      worktreesSection
    case .archiveManagement:
      capabilityInfoCard(
        title: "Archive Management",
        detail: "Removed projects can be re-added anytime via New Project… or Open Folder…. Upstream ~/.zcode/v2/tasks-index.sqlite and ~/.zcode/cli/db/db.sqlite are kept strictly read-only.",
        badge: "Read-Only Safe"
      )
    case .shares:
      capabilityInfoCard(
        title: "Shares",
        detail: "Export any conversation or code snippet using the Raw Markdown toggle and Copy buttons directly in the chat timeline.",
        badge: "Local Export"
      )
    }
  }

  // MARK: - Basics Sections

  private var generalSection: some View {
    VStack(alignment: .leading, spacing: 14) {
      settingsCard(title: "Account & Authentication") {
        HStack {
          VStack(alignment: .leading, spacing: 3) {
            Text(viewModel.activeUserDisplayName)
              .font(.system(size: 13.5, weight: .semibold))
            Text("Auth: \(viewModel.activeAuthSummary)")
              .font(.system(size: 12))
              .foregroundStyle(viewModel.hasActiveCredentials ? .green : .secondary)
          }
          Spacer()
          Button("Import ~/.zcode Login") {
            viewModel.importCredentialsFromSharedZCode()
          }
          .controlSize(.small)
          Button("Sign In with Z.AI") {
            viewModel.startOAuthLogin(provider: .zai)
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
      }

      settingsCard(title: "Execution Engine") {
        Picker("Backend", selection: $viewModel.engineMode) {
          ForEach(ExecutionEngineMode.allCases) { mode in
            Text(mode.displayName).tag(mode)
          }
        }
        .onChange(of: viewModel.engineMode) { _, _ in
          viewModel.persistDirectAPISettings()
        }
        Text("Pure Swift 6 Agent runs natively with 0 external dependencies and zero Node.js overhead.")
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
      }
    }
  }

  private var appearanceSection: some View {
    VStack(alignment: .leading, spacing: 14) {
      settingsCard(title: "App Theme") {
        Picker("Theme", selection: Binding(
          get: { viewModel.appTheme },
          set: { viewModel.setAppTheme($0) }
        )) {
          ForEach(AppThemePreference.allCases) { theme in
            Label(theme.displayName, systemImage: theme.symbolName).tag(theme)
          }
        }
        .pickerStyle(.segmented)
      }

      settingsCard(title: "Interface Zoom") {
        Picker("Zoom", selection: Binding(
          get: { viewModel.interfaceZoom },
          set: { viewModel.setInterfaceZoom($0) }
        )) {
          ForEach(InterfaceZoomLevel.allCases) { zoom in
            Text(zoom.displayName).tag(zoom)
          }
        }
        .pickerStyle(.segmented)
      }
    }
  }

  private var modelSettingsSection: some View {
    VStack(alignment: .leading, spacing: 14) {
      settingsCard(title: "Provider & Model") {
        Picker("Provider", selection: Binding(
          get: { viewModel.directProvider },
          set: { viewModel.switchDirectProvider($0) }
        )) {
          ForEach(DirectProviderKind.allCases) { provider in
            Text(provider.displayName).tag(provider)
          }
        }

        TextField("Endpoint URL", text: $viewModel.directEndpoint)
          .textFieldStyle(.roundedBorder)

        HStack {
          TextField("Model ID", text: $viewModel.directModel)
            .textFieldStyle(.roundedBorder)
          Menu("Presets") {
            ForEach(viewModel.directProvider.suggestedModels, id: \.self) { m in
              Button(m) {
                viewModel.directModel = m
                viewModel.persistDirectAPISettings()
              }
            }
          }
          .fixedSize()
        }

        Picker("Reasoning Effort", selection: Binding(
          get: { viewModel.reasoningEffort },
          set: { viewModel.setReasoningEffort($0) }
        )) {
          ForEach(ReasoningEffort.allCases) { effort in
            Text(effort.displayName).tag(effort)
          }
        }
        .pickerStyle(.segmented)

        SecureField("Optional API Key Override (Keychain)", text: $viewModel.directAPIKey)
          .textFieldStyle(.roundedBorder)

        HStack {
          Spacer()
          Button("Save Model Settings") {
            viewModel.persistDirectAPISettings()
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
      }
    }
  }

  /// Auto-Pilot life support + Flash-first model cascade settings (both durable, both observable
  /// from the menu-bar resident while the app runs unattended).
  private var autoPilotSection: some View {
    VStack(alignment: .leading, spacing: 14) {
      settingsCard(title: "Life Support (Auto-Pilot)") {
        Toggle("Auto-Pilot (off by default)", isOn: Binding(
          get: { viewModel.autoPilotEnabled },
          set: { viewModel.setAutoPilotEnabled($0) }
        ))
        Text(
          "When on, quota-exhausted and interrupted tasks auto-arm durable resumes that survive restarts, long jobs auto-continue at the step limit, and every resumed turn opens with a brief done/next/issues/plan status summary. A 60-second tick re-checks the 5-hour and weekly quota before firing, so missed renewals catch up on wake or next launch."
        )
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)

        Picker("Major update cadence", selection: Binding(
          get: { viewModel.majorUpdateCadence },
          set: { viewModel.setMajorUpdateCadence($0) }
        )) {
          ForEach(MajorUpdateCadence.allCases) { cadence in
            Text(cadence.displayName).tag(cadence)
          }
        }
        Text(
          "While a task runs unattended, Auto-Pilot asks the agent for an occasional major-update digest (what was done, what is next, issues, and how they will be solved) — at most one notification per window, never per-step noise. Emergencies always break through."
        )
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)

        Toggle("Launch at Login", isOn: Binding(
          get: { viewModel.launchAtLoginEnabled },
          set: { viewModel.setLaunchAtLogin($0) }
        ))
        Text(
          "macOS cannot launch a user app at an arbitrary future time, so renewal-time coverage = this login item + the menu-bar resident + the sleep/wake catch-up tick. If ZCode Mac was not running at the reset time, an on-open notice reports it and overdue resumes fire immediately."
        )
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)

        Toggle("Menu bar only (hide the dock icon when all windows are closed)", isOn: Binding(
          get: { viewModel.menuBarOnlyMode },
          set: { viewModel.setMenuBarOnlyMode($0) }
        ))
        Text(
          "ZCode Mac stays alive as a menu-bar status item (● N tasks running · Weekly X% · next resume in …) whenever the Mac is on. While Auto-Pilot work is armed or streaming, the app holds a system power assertion so idle sleep cannot pause a turn — keep your Mac plugged into power so battery depletion never kills a long job; an on-battery warning appears when you forget."
        )
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
      }

      settingsCard(title: "Model Cascade (Flash-first, default on for GLM coding plans)") {
        Toggle("Escalate automatically when the agent struggles", isOn: Binding(
          get: { viewModel.modelCascade.isEnabled },
          set: { enabled in
            var config = viewModel.modelCascade
            config.isEnabled = enabled
            viewModel.setModelCascadeConfig(config)
          }
        ))

        HStack(spacing: 6) {
          ForEach(Array(viewModel.effectiveCascadeChain.enumerated()), id: \.offset) { idx, model in
            let isCurrent = viewModel.modelCascade.isEnabled && viewModel.activeCascadeTierIndex == idx
            Text(model)
              .font(.system(size: 11, weight: isCurrent ? .semibold : .regular))
              .foregroundStyle(isCurrent ? Color.white : .secondary)
              .padding(.horizontal, 8)
              .padding(.vertical, 3)
              .background(
                Capsule().fill(isCurrent ? Color.accentColor : Color.primary.opacity(0.07))
              )
            if idx < viewModel.effectiveCascadeChain.count - 1 {
              Image(systemName: "arrow.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
            }
          }
        }

        Text(
          "New coding-plan tasks start on the cheapest tier (GLM-5.3-Flash). Escalation triggers: a tool-loop halt, two consecutive identical-call nudges, or two consecutive turns dying on provider/HTTP errors. Turn-limit pauses never escalate — long jobs are not struggling. Tiers are sticky per task, an explicit picker or /model choice pins your model, and three loop halts at the top tier stop the task with a needs-attention notice."
        )
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
      }
    }
  }

  private var keyboardShortcutsSection: some View {
    settingsCard(title: "Keyboard Shortcuts") {
      shortcutRow("New Task", keys: "⌘ N")
      shortcutRow("Open Workspace Folder", keys: "⌘ O")
      shortcutRow("Send / Send Now", keys: "⌘ ↩")
      shortcutRow("Queue Prompt While Busy", keys: "↩")
      shortcutRow("Stop Active Generation", keys: "Esc")
      shortcutRow("Toggle Workspace Inspector", keys: "⌘ I")
      shortcutRow("Toggle Native PTY Terminal", keys: "⌘ T")
      shortcutRow("Toggle Token Saver", keys: "⇧ ⌘ E")
      shortcutRow("Compact Context Now", keys: "⇧ ⌘ K")
      shortcutRow("Refresh Workspace & Telemetry", keys: "⌘ R")
    }
  }

  // MARK: - Agent Capabilities Sections

  private var personalizationSection: some View {
    settingsCard(title: "Custom Instructions (~/.zcode/native/personalization.md)") {
      Text("Appended to every Pure Swift Agent session's system prompt so your style preferences and conventions apply automatically across all projects.")
        .font(.system(size: 12))
        .foregroundStyle(.secondary)

      TextEditor(text: $viewModel.personalizationText)
        .font(.system(size: 12.5, design: .monospaced))
        .frame(minHeight: 180)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))

      HStack {
        Spacer()
        Button("Save Personalization") {
          viewModel.savePersonalization(viewModel.personalizationText)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      }
    }
  }

  private var behaviorAndToolsSection: some View {
    VStack(alignment: .leading, spacing: 14) {
      settingsCard(title: "Permission Mode & Step Budget") {
        Picker("Default Mode", selection: Binding(
          get: { viewModel.interactionMode },
          set: { viewModel.selectInteractionMode($0) }
        )) {
          ForEach(AgentInteractionMode.allCases) { mode in
            Text(mode.displayName).tag(mode)
          }
        }

        Picker("Max Agent Steps", selection: Binding(
          get: { viewModel.maxAgentSteps },
          set: { viewModel.setMaxAgentSteps($0) }
        )) {
          ForEach(AgentStepLimit.allCases) { limit in
            Text(limit.displayName).tag(limit)
          }
        }
      }

      settingsCard(title: "Token Optimization & Tool Discovery") {
        Picker("Token Mode", selection: Binding(
          get: { viewModel.preferences.tokenOptimizationMode },
          set: { viewModel.requestTokenOptimizationMode($0) }
        )) {
          ForEach(TokenOptimizationMode.allCases) { mode in
            Text(mode.displayName).tag(mode)
          }
        }
        .pickerStyle(.segmented)

        Text(
          viewModel.preferences.tokenOptimizationMode == .saver
            ? "Token Saver active: long Read/Bash outputs and older tool results are summarized or spilled to .zcode/compact/. Switch to Standard for verbatim accuracy."
            : "Standard mode (default) preserves full raw tool outputs without summarization."
        )
        .font(.system(size: 11.5))
        .foregroundStyle(viewModel.preferences.tokenOptimizationMode == .saver ? .orange : .secondary)

        Picker("Tool Search", selection: Binding(
          get: { viewModel.preferences.toolSearchMode },
          set: { viewModel.setToolSearchMode($0) }
        )) {
          ForEach(ToolSearchMode.allCases) { mode in
            Text(mode.displayName).tag(mode)
          }
        }
        .pickerStyle(.segmented)
      }
    }
  }

  private var memorySection: some View {
    @Bindable var editor = memoryEditor
    return VStack(alignment: .leading, spacing: 14) {
      settingsCard(title: "Add Persistent Memory") {
        TextField("Memory Title", text: $editor.title, prompt: Text("e.g. Preferred Swift test command"))
          .textFieldStyle(.roundedBorder)
        TextField("Detail", text: $editor.content, prompt: Text("Always run swift test --disable-xctest --enable-swift-testing"))
          .textFieldStyle(.roundedBorder)
        HStack {
          Spacer()
          Button("Save Memory") {
            viewModel.addMemory(title: editor.title, content: editor.content)
            editor.title = ""
            editor.content = ""
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .disabled(editor.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || editor.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }

      settingsCard(title: "Saved Memories (\(viewModel.memories.count))") {
        if viewModel.memories.isEmpty {
          Text("No saved memories yet. Memories saved here are stored in ~/.zcode/native/sessions.sqlite and injected into agent turns.")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        } else {
          ForEach(viewModel.memories) { entry in
            HStack(alignment: .top, spacing: 10) {
              VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                  .font(.system(size: 13, weight: .semibold))
                Text(entry.content)
                  .font(.system(size: 12))
                  .foregroundStyle(.secondary)
              }
              Spacer()
              Button(role: .destructive) {
                viewModel.deleteMemory(id: entry.id)
              } label: {
                Image(systemName: "trash")
                  .font(.system(size: 11.5))
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.plain)
            }
            Divider()
          }
        }
      }
    }
  }

  private var commandsSection: some View {
    settingsCard(title: "Built-In Native Slash Commands") {
      shortcutRow("/model <id>", keys: "Switch active model mid-session")
      shortcutRow("/snapshot", keys: "Capture ≤1 KB workspace layout")
      shortcutRow("/outline <file>", keys: "Structural symbol outline (80–90% fewer tokens)")
      shortcutRow("/compact", keys: "Run 5-minute TTL microcompaction")
      shortcutRow("/benchmark", keys: "Analyze rollout token telemetry")
      shortcutRow("!<shell cmd>", keys: "Run local zsh command directly in workspace")
    }
  }

  // MARK: - Data & Statistics Sections

  private var dataSyncSection: some View {
    settingsCard(title: "Storage Paths & Read-Only Guarantees") {
      LabeledContent("Native Sessions & Extras (RW)") {
        Text(ZCodeStoragePaths.nativeSessionsURL.path)
          .font(.system(size: 11, design: .monospaced))
          .foregroundStyle(.secondary)
      }
      LabeledContent("Settings JSON") {
        Text(ZCodeStoragePaths.settingsURL.path)
          .font(.system(size: 11, design: .monospaced))
          .foregroundStyle(.secondary)
      }
      LabeledContent("Upstream Tasks SQLite (RO)") {
        Text(ZCodeStoragePaths.tasksIndexURL.path)
          .font(.system(size: 11, design: .monospaced))
          .foregroundStyle(.secondary)
      }
      LabeledContent("Encrypted Credential Vault (0600)") {
        Text(ZCodeStoragePaths.nativeVaultURL.path)
          .font(.system(size: 11, design: .monospaced))
          .foregroundStyle(.secondary)
      }
    }
  }

  private var projectManagementSection: some View {
    settingsCard(title: "Workspace Projects (\(viewModel.projects.count))") {
      HStack {
        Button("New Project…") { viewModel.presentNewProjectSheet() }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        Button("Open Folder…") { viewModel.openWorkspacePanel() }
          .controlSize(.small)
        Spacer()
      }
      Divider()
      ForEach(viewModel.projects) { project in
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text(project.name).font(.system(size: 13, weight: .semibold))
            Text(project.rootPath)
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(.secondary)
          }
          Spacer()
          Button("Open") {
            viewModel.selectWorkspace(project.rootPath)
            viewModel.returnToWorkspace()
          }
          .controlSize(.small)
          Button(role: .destructive) {
            viewModel.removeProjectFromSidebar(project)
          } label: {
            Image(systemName: "trash")
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
        }
      }
      if !viewModel.removedProjects.isEmpty {
        Divider()
        Text("Removed Projects")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(.secondary)
        ForEach(viewModel.removedProjects) { project in
          HStack {
            VStack(alignment: .leading, spacing: 2) {
              Text(project.name).font(.system(size: 13, weight: .medium))
              Text(project.rootPath)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Restore") {
              viewModel.restoreProject(project)
            }
            .controlSize(.small)
            Button("Delete Permanently", role: .destructive) {
              viewModel.permanentlyDeleteProject(project)
            }
            .controlSize(.small)
          }
        }
      }
    }
  }

  private var remoteDevicesSection: some View {
    let isRunning = viewModel.remoteControlStatus == .connected
      || viewModel.remoteControlStatus == .connecting
      || viewModel.remoteControlStatus == .reconnecting
    let statusColor: Color = switch viewModel.remoteControlStatus {
    case .connected: .green
    case .connecting, .reconnecting: .orange
    case .error: .red
    case .stopped: .secondary
    }

    return VStack(alignment: .leading, spacing: 14) {
      settingsCard(title: "Mobile Remote Control") {
        HStack {
          HStack(spacing: 6) {
            Circle().fill(statusColor).frame(width: 8, height: 8)
            Text(viewModel.remoteControlStatus.displayName)
              .font(.system(size: 13, weight: .semibold))
              .foregroundStyle(statusColor)
          }
          Spacer()
          if isRunning {
            Button("Stop", role: .destructive) {
              viewModel.stopRemoteControl()
            }
            .controlSize(.small)
          } else {
            Button("Start Remote Control") {
              viewModel.startRemoteControl()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
          }
        }

        if let error = viewModel.remoteControlError, !error.isEmpty {
          Text(error)
            .font(.system(size: 11.5))
            .foregroundStyle(.red)
        }

        Divider()

        Picker(
          "Connection Mode",
          selection: Binding(
            get: { viewModel.remoteControlMode },
            set: { viewModel.setRemoteControlMode($0) }
          )
        ) {
          ForEach(RemoteControlMode.allCases) { mode in
            Label(mode.displayName, systemImage: mode.symbolName).tag(mode)
          }
        }
        .pickerStyle(.radioGroup)

        Text(viewModel.remoteControlMode.subtitle)
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)

        if viewModel.remoteControlMode == .cloudRelay {
          HStack(spacing: 8) {
            Text("Relay URL")
              .font(.system(size: 12))
              .foregroundStyle(.secondary)
              .frame(width: 72, alignment: .leading)
            TextField(
              RemoteControlDefaults.cloudRelayWebSocketURL,
              text: Binding(
                get: { viewModel.remoteControlRelayURL },
                set: { viewModel.setRemoteControlRelayURL($0) }
              )
            )
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
          }
        } else {
          Text("Listening port: \(viewModel.remoteControlLocalPort) (works over Wi-Fi, Tailscale, or WireGuard)")
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(.secondary)
        }

        Toggle(
          "Read-only monitoring (disable remote prompt sending)",
          isOn: Binding(
            get: { viewModel.remoteControlReadOnly },
            set: { viewModel.setRemoteControlReadOnly($0) }
          )
        )
        .font(.system(size: 12.5))
      }

      settingsCard(title: "Pair Mobile Device") {
        let needsRegistration = viewModel.remoteControlMode == .cloudRelay && (viewModel.remoteControlDeviceSid?.isEmpty ?? true)
        HStack(alignment: .top, spacing: 16) {
          if !needsRegistration, let qr = generateQRCodeImage(from: viewModel.remoteControlPairingURL) {
            Image(nsImage: qr)
              .interpolation(.none)
              .resizable()
              .scaledToFit()
              .frame(width: 132, height: 132)
              .padding(6)
              .background(RoundedRectangle(cornerRadius: 8).fill(Color.white))
          } else if needsRegistration {
            VStack(spacing: 6) {
              Image(systemName: "qrcode")
                .font(.system(size: 36))
                .foregroundStyle(.tertiary)
              Text("Start to register")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            .frame(width: 144, height: 144)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
          }
          VStack(alignment: .leading, spacing: 8) {
            if needsRegistration {
              Text("Click Start Remote Control above to register this Mac with Z.AI Cloud Relay (`remote-relay-v2`) and generate a valid `sid`/`mid` QR code for `zcode.z.ai/remote/v4`.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            } else {
              Text("Scan this QR code from your phone to monitor projects (exact desktop order), active tasks, and subagent status.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
            if viewModel.remoteControlMode == .cloudRelay, let sid = viewModel.remoteControlDeviceSid, !sid.isEmpty {
              Text("Device SID: \(sid)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.tertiary)
            }
            Text(viewModel.remoteControlPairingURL)
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(.tertiary)
              .lineLimit(2)
              .textSelection(.enabled)
            HStack(spacing: 8) {
              Button("Copy Pairing URL") {
                viewModel.copyRemoteControlPairingURL()
              }
              .controlSize(.small)
              .disabled(needsRegistration)
              Button("Rotate Token / Revoke") {
                viewModel.rotateRemoteControlToken()
              }
              .controlSize(.small)
            }
          }
          Spacer()
        }
      }

      capabilityInfoCard(
        title: "Remote Hosts via SSH",
        detail: "To work on remote servers directly, connect via SSH inside the Native PTY Terminal (⌘T) or the Bash tool.",
        badge: "SSH Built-in"
      )
    }
  }

  private func generateQRCodeImage(from string: String) -> NSImage? {
    let context = CIContext()
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(string.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage else { return nil }
    let scaled = output.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
    guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
    return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
  }

  private var worktreesSection: some View {
    settingsCard(title: "Git Worktrees in \(viewModel.activeWorkspaceName)") {
      if viewModel.gitWorktrees.isEmpty {
        Text("No git worktrees detected for the current workspace.")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      } else {
        ForEach(viewModel.gitWorktrees) { wt in
          HStack {
            VStack(alignment: .leading, spacing: 2) {
              HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                  .font(.system(size: 11.5))
                  .foregroundStyle(.secondary)
                Text(wt.branch)
                  .font(.system(size: 13, weight: .semibold))
                Text(wt.headCommit)
                  .font(.system(size: 11, design: .monospaced))
                  .foregroundStyle(.tertiary)
              }
              Text(wt.path)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Switch") {
              viewModel.selectWorkspace(wt.path)
              viewModel.returnToWorkspace()
            }
            .controlSize(.small)
          }
        }
      }
    }
  }

  // MARK: - Helpers

  private func discoveredListSection(title: String, emptyText: String, items: [DiscoveredCapabilityItem]) -> some View {
    settingsCard(title: title) {
      if items.isEmpty {
        Text(emptyText)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      } else {
        ForEach(items) { item in
          VStack(alignment: .leading, spacing: 2) {
            Text(item.name)
              .font(.system(size: 13, weight: .semibold))
            Text(item.detail)
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
            Text(item.sourcePath)
              .font(.system(size: 10.5, design: .monospaced))
              .foregroundStyle(.tertiary)
          }
          Divider()
        }
      }
    }
  }

  private func capabilityInfoCard(title: String, detail: String, badge: String) -> some View {
    settingsCard(title: title) {
      HStack {
        Text(badge)
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 8)
          .padding(.vertical, 2)
          .background(Capsule().fill(Color.primary.opacity(0.08)))
        Spacer()
      }
      Text(detail)
        .font(.system(size: 12.5))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func shortcutRow(_ label: String, keys: String) -> some View {
    HStack {
      Text(label)
        .font(.system(size: 12.5))
      Spacer()
      Text(keys)
        .font(.system(size: 11.5, design: .monospaced))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 2.5)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.06)))
    }
  }

  private func settingsCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(title)
        .font(.system(size: 13.5, weight: .semibold))
      content()
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
        .overlay(
          RoundedRectangle(cornerRadius: 12)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    )
  }
}
