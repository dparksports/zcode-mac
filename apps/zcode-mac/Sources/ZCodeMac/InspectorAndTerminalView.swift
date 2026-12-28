import AppKit
import SwiftUI
import ZCodeCore

struct WorkspaceInspectorView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Bindable var viewModel: AppViewModel

  private var appVersionLabel: String {
    let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    if let short, !short.isEmpty {
      return "v\(short)"
    }
    return "dev"
  }

  var body: some View {
    VStack(spacing: 0) {
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          HStack {
            Text("Workspace Inspector")
              .font(.system(size: 13, weight: .semibold))
            Spacer()
            Button {
              viewModel.refreshWorkspaceSnapshot()
            } label: {
              Image(systemName: "arrow.clockwise")
                .font(.system(size: 11.5))
            }
            .buttonStyle(.plain)
            .help("Refresh workspace snapshot")
          }

          GroupBox("Token Saver") {
            VStack(alignment: .leading, spacing: 8) {
              Picker("Mode", selection: Binding(
                get: { viewModel.preferences.tokenOptimizationMode },
                set: { viewModel.setTokenOptimizationMode($0) }
              )) {
                ForEach(TokenOptimizationMode.allCases) { mode in
                  Text(mode.displayName).tag(mode)
                }
              }
              .pickerStyle(.segmented)
              .labelsHidden()

              HStack {
                Text("Bytes compacted")
                  .font(.system(size: 11.5))
                  .foregroundStyle(.secondary)
                Spacer()
                Text(ByteFormatter.format(viewModel.contextUsage.totalBytesSaved))
                  .font(.system(size: 11.5, weight: .semibold))
                  .foregroundStyle(.green)
                  .monospacedDigit()
              }

              HStack {
                Text("Est. tokens saved")
                  .font(.system(size: 11.5))
                  .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 4) {
                  Text(ByteFormatter.formatTokens(viewModel.contextUsage.estimatedTokensSaved))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.green)
                    .monospacedDigit()
                  if viewModel.contextUsage.estimatedSavingsRatio > 0.01 {
                    Text(String(format: "(%.0f%%)", viewModel.contextUsage.estimatedSavingsRatio * 100))
                      .font(.system(size: 10.5, weight: .semibold))
                      .foregroundStyle(.green)
                      .monospacedDigit()
                  }
                }
              }
            }
            .padding(4)
          }

          GroupBox("≤1 KB Workspace Snapshot") {
            if let snap = viewModel.workspaceSnapshot {
              VStack(alignment: .leading, spacing: 8) {
                HStack {
                  if let branch = snap.gitBranch {
                    Label(branch, systemImage: "arrow.triangle.branch")
                      .font(.system(size: 11.5, weight: .medium))
                  }
                  Spacer()
                  Text("\(snap.byteCount) B")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }

                ScrollView(.horizontal) {
                  Text(snap.text)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))

                Button {
                  NSPasteboard.general.clearContents()
                  NSPasteboard.general.setString(snap.text, forType: .string)
                } label: {
                  Label("Copy Snapshot", systemImage: "doc.on.doc")
                    .font(.system(size: 11.5))
                }
                .controlSize(.small)
              }
              .padding(4)
            } else {
              ProgressView().controlSize(.small).padding(8)
            }
          }

          GroupBox("Runtime Footprint") {
            VStack(alignment: .leading, spacing: 6) {
              infoRow(label: "Engine", value: viewModel.engineMode == .nativeSwiftDirect ? "Pure Swift 6 Agent" : "CLI Bridge (Opt-in)")
              infoRow(label: "Node.js", value: viewModel.engineMode == .nativeSwiftDirect ? "Not required (0 MB)" : "External")
              infoRow(label: "Auth", value: viewModel.activeAuthSummary)
              infoRow(label: "Tools", value: "7 Native Swift Tools")
              infoRow(label: "SQLite", value: "System libsqlite3")
              infoRow(label: "Terminal", value: "Darwin forkpty")
            }
            .padding(4)
          }
        }
        .padding(14)
      }

      Divider()

      HStack {
        Text("ZCode Native")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(.secondary)
        Spacer()
        Text(appVersionLabel)
          .font(.system(size: 11, design: .monospaced))
          .foregroundStyle(.tertiary)
          .textSelection(.enabled)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
    }
    .background(ZCodeTheme.sidebarBackground(colorScheme))
  }

  private func infoRow(label: String, value: String) -> some View {
    HStack {
      Text(label)
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
      Spacer()
      Text(value)
        .font(.system(size: 11.5, weight: .medium))
    }
  }
}

struct NativeTerminalDrawerView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Bindable var viewModel: AppViewModel

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Label("Native PTY Terminal (/bin/zsh)", systemImage: "terminal")
          .font(.system(size: 12, weight: .semibold))
        Circle()
          .fill(viewModel.isTerminalRunning ? Color.green : Color.secondary)
          .frame(width: 7, height: 7)
        Spacer()
        Button("Restart") {
          viewModel.restartTerminal()
        }
        .controlSize(.mini)
        Button("Clear") {
          viewModel.terminalOutput = ""
        }
        .controlSize(.mini)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 6)
      .background(ZCodeTheme.sidebarBackground(colorScheme))

      Divider()

      ScrollViewReader { proxy in
        ScrollView {
          Text(viewModel.terminalOutput.isEmpty ? "Ready in \(viewModel.selectedWorkspacePath)" : viewModel.terminalOutput)
            .font(.system(size: 11.5, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .id("pty_bottom")
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onChange(of: viewModel.terminalOutput.count) { _, _ in
          proxy.scrollTo("pty_bottom", anchor: .bottom)
        }
      }

      Divider()

      HStack(spacing: 8) {
        Text("$")
          .font(.system(size: 12, weight: .bold, design: .monospaced))
          .foregroundStyle(.secondary)
        TextField("Send command to PTY…", text: $viewModel.terminalInput)
          .textFieldStyle(.plain)
          .font(.system(size: 12, design: .monospaced))
          .onSubmit {
            viewModel.sendTerminalLine()
          }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 7)
      .background(Color(nsColor: .controlBackgroundColor))
    }
  }
}
