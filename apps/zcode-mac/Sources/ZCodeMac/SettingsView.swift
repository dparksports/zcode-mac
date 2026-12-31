import SwiftUI
import ZCodeCore

struct SettingsView: View {
  @Bindable var viewModel: AppViewModel

  var body: some View {
    TabView {
      engineTab
        .tabItem {
          Label("Account & Engine", systemImage: "person.badge.key")
        }

      tokenSaverTab
        .tabItem {
          Label("Token Saver", systemImage: "bolt.circle")
        }

      storageTab
        .tabItem {
          Label("Storage", systemImage: "internaldrive")
        }
    }
    .frame(width: 580, height: 500)
    .sheet(isPresented: $viewModel.showSettingsTokenSaverWarning) {
      TokenSaverWarningSheet(viewModel: viewModel)
    }
  }

  private var engineTab: some View {
    Form {
      Section("Coding Plan OAuth Sign-In (Zero Node)") {
        oauthAccountRow(provider: .zai, account: viewModel.zaiAccount)
        oauthAccountRow(provider: .bigmodel, account: viewModel.bigmodelAccount)

        HStack {
          Button {
            viewModel.importCredentialsFromSharedZCode()
          } label: {
            Label("Import Existing ~/.zcode Credentials (Read-Only)", systemImage: "square.and.arrow.down")
          }
          .controlSize(.small)
          Button {
            viewModel.refreshCodingPlanQuota(force: true)
          } label: {
            Label("Probe Account & Quota", systemImage: "stethoscope")
          }
          .controlSize(.small)
          Spacer()
        }

        if let probe = viewModel.lastLoginProbe {
          Text(probe.formattedSummary)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        }

        if let status = viewModel.authStatusMessage {
          Text(status)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
        }
        if let err = viewModel.authErrorMessage {
          Text(err)
            .font(.system(size: 11.5))
            .foregroundStyle(.red)
        }
      }

      Section("Pure Swift Agent Provider & Model") {
        Picker("Provider", selection: Binding(
          get: { viewModel.directProvider },
          set: { viewModel.switchDirectProvider($0) }
        )) {
          ForEach(DirectProviderKind.allCases) { provider in
            Text(provider.displayName).tag(provider)
          }
        }

        TextField("Endpoint URL", text: $viewModel.directEndpoint)
          .onSubmit { viewModel.persistDirectAPISettings() }

        HStack {
          TextField("Model", text: $viewModel.directModel)
            .onSubmit { viewModel.persistDirectAPISettings() }
          Menu("Presets") {
            ForEach(viewModel.directProvider.suggestedModels, id: \.self) { model in
              Button(model) {
                viewModel.directModel = model
                viewModel.persistDirectAPISettings()
              }
            }
          }
          .controlSize(.small)
          .frame(width: 86)
        }

        SecureField("Optional API Key Override (Encrypted Local Vault)", text: $viewModel.directAPIKey)
          .onSubmit { viewModel.persistDirectAPISettings() }

        HStack {
          Text("Active auth: \(viewModel.activeAuthSummary)")
            .font(.system(size: 11.5))
            .foregroundStyle(viewModel.hasActiveCredentials ? .green : .secondary)
          Spacer()
          Button("Save Settings") {
            viewModel.persistDirectAPISettings()
            if viewModel.directProvider.oauthProvider != nil {
              viewModel.refreshCodingPlanQuota(force: true)
            }
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
      }

      Section("Execution Backend") {
        Picker("Backend", selection: $viewModel.engineMode) {
          ForEach(ExecutionEngineMode.allCases) { mode in
            Text(mode.displayName).tag(mode)
          }
        }
        .onChange(of: viewModel.engineMode) { _, _ in
          viewModel.persistDirectAPISettings()
        }

        if viewModel.engineMode == .zcodeCLI {
          LabeledContent("Detected CLI") {
            Text(viewModel.discoveredCLI?.executablePath ?? "Not found")
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(.secondary)
          }
        } else {
          Picker("Max Agent Steps", selection: Binding(
            get: { viewModel.maxAgentSteps },
            set: { viewModel.setMaxAgentSteps($0) }
          )) {
            ForEach(AgentStepLimit.allCases) { limit in
              Text(limit.displayName).tag(limit)
            }
          }
          Text("Runs natively in Swift 6 with Read, Outline, Glob, Grep, Edit, Write, and Bash tools plus automatic repeated-call loop detection — zero Node.js required.")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
        }
      }
    }
    .formStyle(.grouped)
  }

  private func oauthAccountRow(provider: ZCodeOAuthProvider, account: ZCodeOAuthAccount?) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 2) {
        Text(provider.displayName)
          .font(.system(size: 12.5, weight: .medium))
        if let account {
          Text("Signed in as \(account.displayLabel)")
            .font(.system(size: 11))
            .foregroundStyle(.green)
        } else {
          Text("Not signed in")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
      }
      Spacer()
      if viewModel.activeOAuthLoginProvider == provider {
        ProgressView().controlSize(.small)
        Button("Cancel") {
          viewModel.cancelOAuthLogin()
        }
        .controlSize(.small)
      } else if account != nil {
        Button("Sign Out") {
          viewModel.signOutOAuth(provider: provider)
        }
        .controlSize(.small)
      } else {
        Button("Sign In…") {
          viewModel.startOAuthLogin(provider: provider)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      }
    }
  }

  private var tokenSaverTab: some View {
    Form {
      Section("Token Optimization Mode") {
        Picker("Mode", selection: Binding(
          get: { viewModel.preferences.tokenOptimizationMode },
          set: { viewModel.requestTokenOptimizationMode($0, fromSettingsWindow: true) }
        )) {
          ForEach(TokenOptimizationMode.allCases) { mode in
            Text(mode.displayName).tag(mode)
          }
        }
        .pickerStyle(.segmented)

        if viewModel.preferences.tokenOptimizationMode == .saver {
          VStack(alignment: .leading, spacing: 6) {
            capabilityRow("Read >120 lines outline + preview; Bash 4 KB inline cap")
            capabilityRow("Native read-only Outline tool (Swift, TS, Python, Go, Rust, MD, JSON)")
            capabilityRow("Disjoint-path parallel Edit/Write & read-only Bash scheduling")
            capabilityRow("≤1 KB workspace snapshot + .zcode/compact/ spill + 5-min TTL microcompact")
            Text("Trade-off: summarized or truncated tool outputs can reduce verbatim accuracy. Use Standard for legal, financial, or exact-quote tasks.")
              .font(.system(size: 11.5))
              .foregroundStyle(.orange)
              .padding(.top, 2)
          }
          .padding(.vertical, 4)
        } else {
          Text("Standard (default) preserves full raw outputs and v4.2.0 behavior. Switch to Token Saver to cut redundant tokens when verbatim tool outputs aren't required.")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
      }

      Section("Orthogonal Tool Discovery") {
        Picker("Tool Search Mode", selection: Binding(
          get: { viewModel.preferences.toolSearchMode },
          set: { viewModel.setToolSearchMode($0) }
        )) {
          ForEach(ToolSearchMode.allCases) { mode in
            Text(mode.displayName).tag(mode)
          }
        }
        .pickerStyle(.segmented)

        Text("Synced with ~/.zcode/v2/setting.json.")
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped)
  }

  private var storageTab: some View {
    Form {
      Section("Shared & Native ZCode Data (~/.zcode)") {
        LabeledContent("Native Sessions (RW)") {
          Text(ZCodeStoragePaths.nativeSessionsURL.path)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
        }
        LabeledContent("Settings JSON") {
          Text(ZCodeStoragePaths.settingsURL.path)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
        }
        LabeledContent("Tasks SQLite (RO)") {
          Text(ZCodeStoragePaths.tasksIndexURL.path)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
        }
        LabeledContent("Rollout Telemetry") {
          Text(ZCodeStoragePaths.rolloutDirURL.path)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
        }
      }

      Section("Architecture") {
        LabeledContent("Runtime") {
          Text("Zero Bloat · Fast Swift · Apple Vision · Native Tools")
        }
        LabeledContent("Dependencies") {
          Text("0 external packages (Apple Frameworks + CryptoKit)")
        }
        LabeledContent("Binary") {
          Text(Bundle.main.executableURL?.lastPathComponent ?? "ZCodeMac")
            .font(.system(size: 11.5, design: .monospaced))
        }
      }
    }
    .formStyle(.grouped)
  }

  private func capabilityRow(_ text: String) -> some View {
    HStack(spacing: 6) {
      Image(systemName: "checkmark.circle.fill")
        .foregroundStyle(.green)
        .font(.system(size: 12))
      Text(text)
        .font(.system(size: 12))
    }
  }
}
