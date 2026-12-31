import AppKit
import SwiftUI
import ZCodeCore

@MainActor
@Observable
private final class MarkdownLinkPreviewState {
  var previewTarget: FilePreviewTarget?
}

struct MarkdownContentView: View {
  @Environment(\.zcodeFontScale) private var fontScale
  @Environment(\.zcodeSearchHighlightTerms) private var searchHighlightTerms
  @Environment(\.colorScheme) private var colorScheme
  let text: String
  let workspacePath: String
  private let previewState = MarkdownLinkPreviewState()

  var body: some View {
    @Bindable var linkState = previewState
    let blocks = MarkdownBlockCache.shared.parseCached(text)
    VStack(alignment: .leading, spacing: 12) {
      ForEach(blocks) { block in
        renderBlock(block)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .environment(\.openURL, OpenURLAction { url in
      guard url.isFileURL else {
        return .systemAction
      }
      let targetURL = url.standardizedFileURL
      if GeneratedFileAccess.isProtectedVault(targetURL, workspacePath: workspacePath) {
        return .handled
      }
      if GeneratedFileAccess.isTextPreviewable(targetURL) {
        linkState.previewTarget = FilePreviewTarget(url: targetURL, workspacePath: workspacePath)
      } else {
        GeneratedFileAccess.openInDefaultApp(targetURL)
      }
      return .handled
    })
    .sheet(item: $linkState.previewTarget) { target in
      FilePreviewSheet(
        fileURL: target.url,
        workspacePath: target.workspacePath,
        onDismiss: { linkState.previewTarget = nil }
      )
    }
  }

  @ViewBuilder
  private func renderBlock(_ block: MarkdownBlock) -> some View {
    switch block {
    case .heading(_, let level, let title):
      inlineText(title)
        .font(.system(size: headingSize(for: level), weight: .semibold))
        .textSelection(.enabled)
        .padding(.top, level <= 2 ? 4 : 2)

    case .codeBlock(_, let language, let code, let isClosed):
      CodeBlockCardView(language: language, code: code, isClosed: isClosed)

    case .blockquote(_, let quote):
      HStack(alignment: .top, spacing: 10) {
        RoundedRectangle(cornerRadius: 2)
          .fill(ZCodeTheme.accent.opacity(0.75))
          .frame(width: 3)
        inlineText(quote)
          .font(.system(size: 13 * fontScale))
          .lineSpacing(3.5 * fontScale)
          .foregroundStyle(ZCodeTheme.textSecondary(colorScheme))
          .textSelection(.enabled)
      }
      .padding(.vertical, 5)
      .padding(.horizontal, 10)
      .background(RoundedRectangle(cornerRadius: 6).fill(ZCodeTheme.elevatedSurface(colorScheme).opacity(0.6)))

    case .list(_, let items):
      VStack(alignment: .leading, spacing: 6) {
        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
          HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(item.marker)
              .font(.system(size: 13 * fontScale, weight: .semibold))
              .foregroundStyle(.secondary)
              .frame(minWidth: 14, alignment: .trailing)
            inlineText(item.text)
              .font(.system(size: 13.5 * fontScale))
              .lineSpacing(4 * fontScale)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
          .padding(.leading, CGFloat(item.indentLevel * 16))
        }
      }

    case .table(_, let headers, let rows):
      MarkdownTableView(headers: headers, rows: rows)

    case .image(_, let alt, let urlString):
      MarkdownImageView(alt: alt, urlString: urlString, workspacePath: workspacePath)

    case .thematicBreak:
      Divider()
        .padding(.vertical, 4)

    case .paragraph(_, let para):
      inlineText(para)
        .font(.system(size: 13.5 * fontScale))
        .lineSpacing(4 * fontScale)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func headingSize(for level: Int) -> CGFloat {
    let base: CGFloat
    switch level {
    case 1: base = 19
    case 2: base = 16.5
    case 3: base = 14.5
    default: base = 13.5
    }
    return base * fontScale
  }

  private func inlineText(_ raw: String) -> Text {
    let options = AttributedString.MarkdownParsingOptions(
      interpretedSyntax: .inlineOnlyPreservingWhitespace
    )
    if let attributed = try? AttributedString(markdown: raw, options: options) {
      if searchHighlightTerms.isEmpty {
        return Text(attributed)
      }
      return Text(ZCodeTheme.highlightedAttributedString(raw, base: attributed, terms: searchHighlightTerms, scheme: colorScheme))
    }
    if searchHighlightTerms.isEmpty {
      return Text(raw)
    }
    return Text(ZCodeTheme.highlightedAttributedString(raw, terms: searchHighlightTerms, scheme: colorScheme))
  }
}

@MainActor
@Observable
private final class CodeBlockCopyState {
  var copied = false
}

private struct CodeBlockCardView: View {
  @Environment(\.zcodeSearchHighlightTerms) private var searchHighlightTerms
  @Environment(\.colorScheme) private var colorScheme
  let language: String?
  let code: String
  let isClosed: Bool
  private let copyState = CodeBlockCopyState()

  var body: some View {
    @Bindable var state = copyState
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 8) {
        Text(language ?? "code")
          .font(.system(size: 11, weight: .medium, design: .monospaced))
          .foregroundStyle(.secondary)
        if !isClosed {
          ProgressView().controlSize(.mini)
        }
        Spacer()
        Button {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(code, forType: .string)
          state.copied = true
          Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            state.copied = false
          }
        } label: {
          Label(state.copied ? "Copied" : "Copy", systemImage: state.copied ? "checkmark" : "doc.on.doc")
            .font(.system(size: 11))
            .foregroundStyle(state.copied ? .green : .secondary)
        }
        .buttonStyle(.plain)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background(Color.primary.opacity(0.04))

      Divider()

      ScrollView(.horizontal, showsIndicators: true) {
        Group {
          if searchHighlightTerms.isEmpty {
            Text(code)
          } else {
            Text(ZCodeTheme.highlightedAttributedString(code, terms: searchHighlightTerms, scheme: colorScheme))
          }
        }
        .font(.system(size: 12, design: .monospaced))
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
      }
    }
    .background(Color(nsColor: .textBackgroundColor))
    .clipShape(RoundedRectangle(cornerRadius: 8))
    .overlay(
      RoundedRectangle(cornerRadius: 8)
        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
    )
  }
}

private struct MarkdownTableView: View {
  @Environment(\.zcodeSearchHighlightTerms) private var searchHighlightTerms
  @Environment(\.colorScheme) private var colorScheme
  let headers: [String]
  let rows: [[String]]

  var body: some View {
    ScrollView(.horizontal, showsIndicators: true) {
      Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
        GridRow {
          ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
            Group {
              if searchHighlightTerms.isEmpty {
                Text(header)
              } else {
                Text(ZCodeTheme.highlightedAttributedString(header, terms: searchHighlightTerms, scheme: colorScheme))
              }
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(ZCodeTheme.textPrimary(colorScheme))
          }
        }
        Divider()
        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
          GridRow {
            ForEach(0..<headers.count, id: \.self) { col in
              let cell = col < row.count ? row[col] : ""
              Group {
                if searchHighlightTerms.isEmpty {
                  Text(cell)
                } else {
                  Text(ZCodeTheme.highlightedAttributedString(cell, terms: searchHighlightTerms, scheme: colorScheme))
                }
              }
              .font(.system(size: 12))
              .foregroundStyle(ZCodeTheme.textSecondary(colorScheme))
              .textSelection(.enabled)
            }
          }
        }
      }
      .padding(10)
    }
    .background(RoundedRectangle(cornerRadius: 8).fill(ZCodeTheme.elevatedSurface(colorScheme)))
    .overlay(
      RoundedRectangle(cornerRadius: 8)
        .strokeBorder(ZCodeTheme.hairlineBorder(colorScheme), lineWidth: 1)
    )
  }
}

private struct MarkdownImageView: View {
  let alt: String
  let urlString: String
  let workspacePath: String

  var body: some View {
    if let url = URL(string: urlString), url.scheme == "http" || url.scheme == "https" {
      AsyncImage(url: url) { phase in
        switch phase {
        case .success(let image):
          image
            .resizable()
            .scaledToFit()
            .frame(maxHeight: 340)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        case .failure:
          fallbackCaption
        default:
          ProgressView().controlSize(.small)
        }
      }
    } else if let localImage = loadLocalImage() {
      Image(nsImage: localImage)
        .resizable()
        .scaledToFit()
        .frame(maxHeight: 340)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    } else {
      fallbackCaption
    }
  }

  private var fallbackCaption: some View {
    Label(alt.isEmpty ? urlString : alt, systemImage: "photo")
      .font(.system(size: 12))
      .foregroundStyle(.secondary)
  }

  private func loadLocalImage() -> NSImage? {
    let candidatePath: String
    if urlString.hasPrefix("/") {
      candidatePath = urlString
    } else if !workspacePath.isEmpty {
      candidatePath = URL(fileURLWithPath: workspacePath).appendingPathComponent(urlString).path
    } else {
      return nil
    }
    return NSImage(contentsOfFile: candidatePath)
  }
}
