import SwiftUI
import ZCodeCore

struct OutlineExplorerView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Bindable var viewModel: AppViewModel

  private var filteredFiles: [String] {
    let q = viewModel.outlineFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if q.isEmpty { return viewModel.workspaceFiles }
    return viewModel.workspaceFiles.filter { $0.lowercased().contains(q) }
  }

  var body: some View {
    HSplitView {
      VStack(spacing: 0) {
        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField("Filter workspace files…", text: $viewModel.outlineFilter)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor))

        Divider()

        List(filteredFiles, id: \.self, selection: Binding(
          get: { viewModel.selectedOutlineFile },
          set: { newValue in
            if let path = newValue { viewModel.inspectOutline(relativePath: path) }
          }
        )) { path in
          Text(path)
            .font(.system(size: 12, design: .monospaced))
            .lineLimit(1)
            .truncationMode(.head)
            .tag(path)
        }
        .listStyle(.inset)
      }
      .frame(minWidth: 220, idealWidth: 260, maxWidth: 340)

      VStack(alignment: .leading, spacing: 0) {
        if let outline = viewModel.activeOutline {
          HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
              Text(outline.relativePath)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
              Text("\(outline.language) · \(outline.totalLines) lines · \(outline.entries.count) symbols")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
            Spacer()
            HStack(spacing: 6) {
              Text("Outline \(ByteFormatter.format(outline.outlineBytes)) vs Raw \(ByteFormatter.format(outline.rawBytes))")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .monospacedDigit()
              Text("-\(ByteFormatter.format(outline.savedBytes))")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.green)
                .monospacedDigit()
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.green.opacity(0.14)))
            }
          }
          .padding(14)
          .background(Color(nsColor: .windowBackgroundColor))

          Divider()

          VSplitView {
            List(outline.entries) { entry in
              Button {
                viewModel.loadSlicePreview(relativePath: outline.relativePath, aroundLine: entry.line)
              } label: {
                HStack(spacing: 10) {
                  Text("L\(entry.line)")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 52, alignment: .trailing)
                  Text(entry.kind)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                    .frame(width: 72)
                  Text(entry.signature)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                  Spacer()
                }
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
            }
            .listStyle(.inset)

            ScrollView([.vertical, .horizontal]) {
              Text(viewModel.activeSlicePreview.isEmpty ? "Select a symbol above to inspect a targeted line slice." : viewModel.activeSlicePreview)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .frame(minHeight: 140)
            .background(ZCodeTheme.canvasBackground(colorScheme))
          }
        } else {
          ContentUnavailableView(
            "Select a Source File",
            systemImage: "list.bullet.indent",
            description: Text("Inspect structural symbols and line ranges without reading entire files.")
          )
        }
      }
    }
  }
}
