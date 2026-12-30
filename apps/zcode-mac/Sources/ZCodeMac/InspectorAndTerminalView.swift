import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ZCodeCore

@MainActor
@Observable
private final class ScratchPadDropState {
  var isDropTargeted = false
}

struct WorkspaceInspectorView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Bindable var viewModel: AppViewModel
  private let dropState = ScratchPadDropState()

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

          GroupBox {
            @Bindable var pad = dropState
            VStack(alignment: .leading, spacing: 10) {
              VStack(alignment: .leading, spacing: 6) {
                HStack {
                  Text("Files (\(viewModel.scratchPadFiles.count))")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                  Spacer()
                  Button {
                    viewModel.addScratchPadFilesPanel()
                  } label: {
                    Label("Add File", systemImage: "plus")
                      .font(.system(size: 10.5, weight: .medium))
                  }
                  .controlSize(.mini)
                }

                if viewModel.scratchPadFiles.isEmpty {
                  HStack(spacing: 6) {
                    Image(systemName: "tray.and.arrow.down")
                      .font(.system(size: 12))
                      .foregroundStyle(.secondary)
                    Text("Drop photos, text, PDF, or Word files here")
                      .font(.system(size: 11))
                      .foregroundStyle(.secondary)
                  }
                  .frame(maxWidth: .infinity, alignment: .center)
                  .padding(.vertical, 10)
                  .background(
                    RoundedRectangle(cornerRadius: 7)
                      .strokeBorder(
                        pad.isDropTargeted ? Color.accentColor : Color.primary.opacity(0.14),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                      )
                      .background(
                        RoundedRectangle(cornerRadius: 7)
                          .fill(pad.isDropTargeted ? Color.accentColor.opacity(0.08) : Color.clear)
                      )
                  )
                } else {
                  VStack(alignment: .leading, spacing: 4) {
                    ForEach(viewModel.scratchPadFiles) { file in
                      let exists = FileManager.default.fileExists(atPath: file.path)
                      HStack(spacing: 6) {
                        Image(systemName: scratchPadFileSymbol(file.url))
                          .font(.system(size: 11))
                          .foregroundStyle(exists ? Color.accentColor : Color.secondary)
                        Text(file.displayName)
                          .font(.system(size: 11.5))
                          .foregroundStyle(exists ? Color.primary : Color.secondary)
                          .lineLimit(1)
                          .truncationMode(.middle)
                        Spacer()
                        if exists {
                          Button {
                            viewModel.attachScratchPadFileToComposer(file)
                          } label: {
                            Image(systemName: "plus.circle")
                              .font(.system(size: 11.5))
                          }
                          .buttonStyle(.plain)
                          .foregroundStyle(.secondary)
                          .help("Attach to composer")

                          Button {
                            GeneratedFileAccess.revealInFinder(file.url)
                          } label: {
                            Image(systemName: "folder")
                              .font(.system(size: 10.5))
                          }
                          .buttonStyle(.plain)
                          .foregroundStyle(.secondary)
                          .help("Show in Finder")
                        }
                        Button {
                          viewModel.removeScratchPadFile(id: file.id)
                        } label: {
                          Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tertiary)
                        .help("Remove from Scratch Pad")
                      }
                      .padding(.horizontal, 7)
                      .padding(.vertical, 4)
                      .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
                      .help(file.path)
                    }
                  }
                  .padding(4)
                  .background(
                    RoundedRectangle(cornerRadius: 7)
                      .strokeBorder(pad.isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 1)
                  )
                }
              }
              .onDrop(of: [.fileURL], isTargeted: $pad.isDropTargeted) { providers in
                handleDroppedFiles(providers)
              }

              Divider().opacity(0.5)

              HStack {
                Text("Prompts (\(viewModel.scratchPadPrompts.count))")
                  .font(.system(size: 11, weight: .semibold))
                  .foregroundStyle(.secondary)
                Spacer()
                Button {
                  viewModel.addNewScratchPadPrompt("")
                } label: {
                  Label("New Note", systemImage: "square.and.pencil")
                    .font(.system(size: 10.5, weight: .medium))
                }
                .controlSize(.mini)
              }

              if viewModel.scratchPadPrompts.isEmpty {
                Text("Undone prompts appear here so you can edit and replay them anytime.")
                  .font(.system(size: 11))
                  .foregroundStyle(.tertiary)
                  .fixedSize(horizontal: false, vertical: true)
              } else {
                VStack(alignment: .leading, spacing: 8) {
                  ForEach(viewModel.scratchPadPrompts) { item in
                    VStack(alignment: .leading, spacing: 6) {
                      TextEditor(
                        text: Binding(
                          get: { item.text },
                          set: { viewModel.updateScratchPadPrompt(id: item.id, text: $0) }
                        )
                      )
                      .font(.system(size: 11.5))
                      .scrollContentBackground(.hidden)
                      .frame(minHeight: 48, maxHeight: 110)
                      .padding(5)
                      .background(
                        RoundedRectangle(cornerRadius: 6)
                          .fill(Color(nsColor: .textBackgroundColor))
                      )

                      HStack(spacing: 6) {
                        Text(RelativeAgeFormatter.ago(item.createdAt))
                          .font(.system(size: 10))
                          .foregroundStyle(.tertiary)
                        Spacer()
                        Button("Load") {
                          viewModel.loadScratchPadPrompt(item)
                        }
                        .controlSize(.mini)
                        .help("Load prompt and Scratch Pad files into composer")

                        Button("Replay") {
                          viewModel.replayScratchPadPrompt(item)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                        .disabled(viewModel.isGenerating || item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help("Send this prompt now")

                        Button {
                          viewModel.removeScratchPadPrompt(id: item.id)
                        } label: {
                          Image(systemName: "trash")
                            .font(.system(size: 10))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Delete prompt from Scratch Pad")
                      }
                    }
                    .padding(7)
                    .background(
                      RoundedRectangle(cornerRadius: 8)
                        .fill(Color.primary.opacity(0.04))
                    )
                  }
                }
              }
            }
            .padding(4)
          } label: {
            Label("Scratch Pad", systemImage: "note.text")
              .font(.system(size: 12, weight: .semibold))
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

  private func scratchPadFileSymbol(_ url: URL) -> String {
    switch url.pathExtension.lowercased() {
    case "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "tif", "tiff": return "photo"
    case "pdf": return "doc.richtext"
    case "doc", "docx", "rtf", "odt": return "doc.text.fill"
    default: return "doc.text"
    }
  }

  private func handleDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
    var accepted = false
    for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
      accepted = true
      provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
        let resolvedURL: URL?
        if let data = item as? Data {
          resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
        } else if let url = item as? URL {
          resolvedURL = url
        } else {
          resolvedURL = nil
        }
        guard let url = resolvedURL else { return }
        Task { @MainActor in
          viewModel.addScratchPadFiles([url])
        }
      }
    }
    return accepted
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
