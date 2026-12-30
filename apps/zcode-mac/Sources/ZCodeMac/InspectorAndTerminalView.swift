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
    VSplitView {
      // Top Half: Workspace Inspector Cards
      VStack(spacing: 0) {
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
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

              Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                  viewModel.setInspectorVisible(false)
                }
              } label: {
                Image(systemName: "xmark")
                  .font(.system(size: 11, weight: .semibold))
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.plain)
              .help("Close Workspace Inspector (⌘I)")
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
      .frame(minHeight: 180, maxHeight: .infinity)
      .background(ZCodeTheme.sidebarBackground(colorScheme))

      // Bottom Half: Dedicated Grey Scratch Pad with Drag-and-Drop Graphics
      scratchPadPanel
        .frame(minHeight: 220, idealHeight: 340, maxHeight: .infinity)
    }
  }

  private var scratchPadPanel: some View {
    @Bindable var pad = dropState
    return VStack(spacing: 0) {
      HStack(spacing: 8) {
        Label("Scratch Pad", systemImage: "note.text")
          .font(.system(size: 12.5, weight: .semibold))
        Spacer()
        Button {
          viewModel.addScratchPadFilesPanel()
        } label: {
          Label("File", systemImage: "plus")
            .font(.system(size: 10.5, weight: .medium))
        }
        .controlSize(.mini)
        .help("Add photos, text, PDF, or Word files")

        Button {
          viewModel.addNewScratchPadPrompt("")
        } label: {
          Label("Note", systemImage: "square.and.pencil")
            .font(.system(size: 10.5, weight: .medium))
        }
        .controlSize(.mini)
        .help("Create a new editable prompt note")
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)

      Divider().opacity(0.45)

      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          // Inviting Drag-and-Drop Zone + File Tray
          if viewModel.scratchPadFiles.isEmpty {
            VStack(spacing: 8) {
              ZStack {
                Circle()
                  .fill(pad.isDropTargeted ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.08))
                  .frame(width: 44, height: 44)
                Image(systemName: pad.isDropTargeted ? "arrow.down.doc.fill" : "tray.and.arrow.down.fill")
                  .font(.system(size: 19, weight: .medium))
                  .foregroundStyle(pad.isDropTargeted ? Color.accentColor : Color.secondary)
              }
              VStack(spacing: 2) {
                Text(pad.isDropTargeted ? "Release to add files" : "Drop files here")
                  .font(.system(size: 12, weight: .semibold))
                  .foregroundStyle(pad.isDropTargeted ? Color.accentColor : Color.primary.opacity(0.85))
                Text("Photos, text, PDF, or Word (.docx/.doc)")
                  .font(.system(size: 10.5))
                  .foregroundStyle(.secondary)
              }
              Button("Choose Files…") {
                viewModel.addScratchPadFilesPanel()
              }
              .controlSize(.mini)
              .padding(.top, 2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
            .padding(.horizontal, 10)
            .background(
              RoundedRectangle(cornerRadius: 10)
                .fill(pad.isDropTargeted ? Color.accentColor.opacity(0.08) : Color.primary.opacity(colorScheme == .dark ? 0.04 : 0.03))
                .overlay(
                  RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                      pad.isDropTargeted ? Color.accentColor : Color.primary.opacity(0.18),
                      style: StrokeStyle(lineWidth: pad.isDropTargeted ? 1.5 : 1, dash: [5, 4])
                    )
                )
            )
          } else {
            VStack(alignment: .leading, spacing: 5) {
              Text("Files (\(viewModel.scratchPadFiles.count))")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)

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
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.65 : 0.9)))
                .help(file.path)
              }
            }
          }

          // Saved / Undone Prompt Cards
          VStack(alignment: .leading, spacing: 6) {
            HStack {
              Text("Saved Prompts (\(viewModel.scratchPadPrompts.count))")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
              Spacer()
            }

            if viewModel.scratchPadPrompts.isEmpty {
              Text("Use Undo (⌥⌘Z) on any turn to save its prompt here for editing and replay.")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            } else {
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
                .padding(8)
                .background(
                  RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.65 : 0.9))
                )
              }
            }
          }
        }
        .padding(14)
      }
    }
    .background(
      colorScheme == .dark
        ? Color(red: 30.0 / 255.0, green: 32.0 / 255.0, blue: 37.0 / 255.0)
        : Color(nsColor: .underPageBackgroundColor)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 0)
        .strokeBorder(pad.isDropTargeted ? Color.accentColor : Color.clear, lineWidth: 2)
    )
    .onDrop(of: [.fileURL], isTargeted: $pad.isDropTargeted) { providers in
      handleDroppedFiles(providers)
    }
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
