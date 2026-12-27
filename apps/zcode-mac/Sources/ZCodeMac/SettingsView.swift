import SwiftUI
import ZCodeCore

struct SettingsView: View {
  @Bindable var viewModel: AppViewModel

  var body: some View {
    TabView {
      tokenSaverTab
        .tabItem {
          Label("Token Saver", systemImage: "bolt.circle")
        }

      engineTab
        .tabItem {
          Label("Engine & API", systemImage: "cpu")
        }

      storageTab
        .tabItem {
          Label("Storage", systemImage: "internaldrive")
        }
    }
    .frame(width: 540, height: 390)
  }

  private var tokenSaverTab: some View {
    Form {
      Section("Token Optimization Mode") {
        Picker("Mode", selection: Binding(
          get: { viewModel.preferences.tokenOptimizationMode },
          set: { viewModel.setTokenOptimizationMode($0) }
        )) {
          ForEach(TokenOptimizationMode.allCases) { mode in
            Text(mode.displayName).tag(mode)
          }
        }
        .pickerStyle(.segmented)

        if viewModel.preferences.tokenOptimizationMode == .saver {
          VStack(alignment: .leading, spacing: 6) {
            capabilityRow("Bash output compaction & ±2-line error hydration")
            capabilityRow("Native read-only Outline tool (Swift, TS, Python, Go, Rust, MD, JSON)")
            capabilityRow("Disjoint-path parallel Edit/Write & read-only Bash scheduling")
            capabilityRow("≤1 KB workspace snapshot + 5-min cache-TTL microcompact")
          }
          .padding(.vertical, 4)
        } else {
          Text("Standard preserves full raw outputs and default scheduling. Switch to Token Saver to cut redundant input/output tokens while protecting prompt-cache prefixes.")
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

        Text("Synced directly with ~/.zcode/v2/setting.json so ZCode Electron, ZCode CLI, and ZCode Native stay consistent.")
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped)
  }

  private var engineTab: some View {
    Form {
      Section("Execution Engine") {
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
            Text(viewModel.discoveredCLI?.executablePath ?? "Not found (will fall back to Direct API if configured)")
              .font(.system(size: 11.5, design: .monospaced))
              .foregroundStyle(.secondary)
          }
        }
      }

      Section("Native Swift Direct API (Keychain-backed)") {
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
        TextField("Model", text: $viewModel.directModel)
          .onSubmit { viewModel.persistDirectAPISettings() }
        SecureField("API Key (stored in macOS Keychain)", text: $viewModel.directAPIKey)
          .onSubmit { viewModel.persistDirectAPISettings() }

        HStack {
          Spacer()
          Button("Save to Keychain") {
            viewModel.persistDirectAPISettings()
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
      }
    }
    .formStyle(.grouped)
  }

  private var storageTab: some View {
    Form {
      Section("Shared ZCode Data (~/.zcode)") {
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
        LabeledContent("Dependencies") {
          Text("0 external packages (Apple Frameworks only)")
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
