import AppKit
import Foundation
import PDFKit
import SwiftUI
import ZCodeCore

enum GeneratedFileAccess {
  private static let textExtensions: Set<String> = [
    "md", "markdown", "txt", "json", "yaml", "yml", "toml",
    "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs",
    "py", "sh", "zsh", "css", "html", "htm", "xml",
    "csv", "log", "sql", "rs", "go", "c", "cpp", "h", "hpp",
  ]

  private static let browserExtensions: Set<String> = [
    "html", "htm", "svg", "md", "markdown", "pdf", "txt",
  ]

  private static let markdownExtensions: Set<String> = ["md", "markdown"]

  static func resolveURL(rawPath: String, workspacePath: String) -> URL? {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed != "(unknown path)" else { return nil }

    let expanded = (trimmed as NSString).expandingTildeInPath
    if expanded.hasPrefix("/") {
      return URL(fileURLWithPath: expanded).standardizedFileURL
    }
    guard !workspacePath.isEmpty else { return nil }
    return URL(fileURLWithPath: workspacePath)
      .appendingPathComponent(expanded)
      .standardizedFileURL
  }

  static func isProtectedVault(_ url: URL, workspacePath: String) -> Bool {
    NativeWorkspaceTools.isProtectedVaultPath(url.path, workspacePath: workspacePath)
  }

  static func isExternal(_ url: URL, workspacePath: String) -> Bool {
    guard !workspacePath.isEmpty else { return true }
    let root = URL(fileURLWithPath: workspacePath).standardizedFileURL.path
    let normalizedRoot = root.hasSuffix("/") ? root : root + "/"
    return url.path != root && !url.path.hasPrefix(normalizedRoot)
  }

  static func isMarkdown(_ url: URL) -> Bool {
    markdownExtensions.contains(url.pathExtension.lowercased())
  }

  static func isTextPreviewable(_ url: URL) -> Bool {
    textExtensions.contains(url.pathExtension.lowercased())
  }

  static func prefersBrowserOption(_ url: URL) -> Bool {
    browserExtensions.contains(url.pathExtension.lowercased())
  }

  static func revealInFinder(_ url: URL) {
    NSWorkspace.shared.activateFileViewerSelecting([url])
  }

  static func openInDefaultApp(_ url: URL) {
    NSWorkspace.shared.open(url)
  }

  static func fastmarkAppURL() -> URL? {
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "io.fastmark.macos") {
      return url
    }
    let candidates = [
      "/Applications/Fastmark.app",
      (NSHomeDirectory() as NSString).appendingPathComponent("Applications/Fastmark.app"),
    ]
    return candidates
      .map { URL(fileURLWithPath: $0) }
      .first { FileManager.default.fileExists(atPath: $0.path) }
  }

  static func shouldOpenInFastmark(_ url: URL) -> Bool {
    isMarkdown(url) && fastmarkAppURL() != nil
  }

  static func secondaryOpenLabel(for url: URL) -> String {
    shouldOpenInFastmark(url) ? "Open in Fastmark" : "Open in Browser"
  }

  static func secondaryOpenShortLabel(for url: URL) -> String {
    shouldOpenInFastmark(url) ? "Fastmark" : "Browser"
  }

  static func secondaryOpenSymbol(for url: URL) -> String {
    shouldOpenInFastmark(url) ? "doc.richtext" : "safari"
  }

  static func openInBrowser(_ url: URL) {
    if isMarkdown(url), let fastmarkURL = fastmarkAppURL() {
      NSWorkspace.shared.open(
        [url],
        withApplicationAt: fastmarkURL,
        configuration: NSWorkspace.OpenConfiguration()
      )
      return
    }
    guard let probe = URL(string: "https://example.com"),
      let browserURL = NSWorkspace.shared.urlForApplication(toOpen: probe)
    else {
      openInDefaultApp(url)
      return
    }
    NSWorkspace.shared.open(
      [url],
      withApplicationAt: browserURL,
      configuration: NSWorkspace.OpenConfiguration()
    )
  }

  static func copyText(_ text: String) {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  static func copyPath(_ url: URL) {
    copyText(url.path)
  }

  static func fileSizeBytes(_ url: URL) -> Int? {
    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    return (attrs?[.size] as? NSNumber)?.intValue
  }

  static func loadPreviewText(_ url: URL, maxBytes: Int = 1_048_576) -> (text: String, wasTruncated: Bool)? {
    guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
    let wasTruncated = data.count > maxBytes
    let slice = wasTruncated ? data.prefix(maxBytes) : data
    guard let str = String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .isoLatin1) else {
      return nil
    }
    return (str, wasTruncated)
  }

  static func extractDeliverables(from tools: [ToolCallRecord], workspacePath: String) -> [GeneratedDeliverable] {
    var byPath: [String: GeneratedDeliverable] = [:]
    var order: [String] = []

    for tool in tools {
      guard tool.toolName == "Write" || tool.toolName == "Edit",
        (tool.exitCode ?? 0) == 0,
        let url = resolveURL(rawPath: tool.summary, workspacePath: workspacePath),
        !isProtectedVault(url, workspacePath: workspacePath)
      else { continue }

      let key = url.path
      let isCreated = tool.toolName == "Write"
      let isDoc = isMarkdown(url) || ["html", "htm", "pdf", "svg", "txt"].contains(url.pathExtension.lowercased())

      if var existing = byPath[key] {
        existing.wasCreated = existing.wasCreated || isCreated
        byPath[key] = existing
      } else {
        order.append(key)
        byPath[key] = GeneratedDeliverable(
          url: url,
          wasCreated: isCreated,
          isDocument: isDoc,
          isExternal: isExternal(url, workspacePath: workspacePath)
        )
      }
    }

    let items = order.compactMap { byPath[$0] }
    // Mirror v4.2.0 `primary` ordering: newly created documents first, then created files, then edited files.
    return items.sorted { lhs, rhs in
      if lhs.priorityScore != rhs.priorityScore {
        return lhs.priorityScore > rhs.priorityScore
      }
      return false
    }
  }

  static func symbolName(for url: URL) -> String {
    switch url.pathExtension.lowercased() {
    case "md", "markdown": return "doc.richtext"
    case "html", "htm", "svg": return "globe"
    case "pdf": return "doc.text.fill"
    case "png", "jpg", "jpeg", "gif", "webp", "heic": return "photo"
    default: return "doc.text"
    }
  }
}

struct GeneratedDeliverable: Identifiable, Hashable {
  var id: String { url.path }
  let url: URL
  var wasCreated: Bool
  let isDocument: Bool
  let isExternal: Bool

  var priorityScore: Int {
    if wasCreated && isDocument { return 3 }
    if wasCreated { return 2 }
    if isDocument { return 1 }
    return 0
  }
}

@MainActor
@Observable
private final class GeneratedFilesChipStripState {
  var previewTarget: FilePreviewTarget?
  var showAll = false
}

/// Per-turn deliverable chip strip rendered directly beneath the assistant's final answer,
/// combining v4.2.0's surface-level `primary`/capped-8 chip discoverability with native macOS actions.
struct GeneratedFilesChipStrip: View {
  let deliverables: [GeneratedDeliverable]
  let workspacePath: String
  private let state = GeneratedFilesChipStripState()
  private let maxVisible = 8

  var body: some View {
    @Bindable var strip = state
    let visible = strip.showAll ? deliverables : Array(deliverables.prefix(maxVisible))
    let hiddenCount = max(0, deliverables.count - visible.count)

    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Image(systemName: "doc.on.doc")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(.secondary)
        Text(deliverables.count == 1 ? "File" : "Files (\(deliverables.count))")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.secondary)
      }

      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          ForEach(visible) { item in
            GeneratedFileChipButton(
              item: item,
              workspacePath: workspacePath,
              onOpenPreview: { url in
                strip.previewTarget = FilePreviewTarget(url: url, workspacePath: workspacePath)
              }
            )
          }

          if hiddenCount > 0 {
            Button("+\(hiddenCount) more") {
              strip.showAll = true
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.primary.opacity(0.04)))
          }
        }
      }
    }
    .padding(.top, 6)
    .sheet(item: $strip.previewTarget) { target in
      FilePreviewSheet(
        fileURL: target.url,
        workspacePath: target.workspacePath,
        onDismiss: { strip.previewTarget = nil }
      )
    }
  }
}

struct FilePreviewTarget: Identifiable, Hashable {
  let id: String
  let url: URL
  let workspacePath: String

  init(url: URL, workspacePath: String) {
    self.id = url.standardizedFileURL.path
    self.url = url.standardizedFileURL
    self.workspacePath = workspacePath
  }
}

// MARK: - Glass Lens Hover Preview

private enum FileHoverPreviewPayload {
  case markdown(String, wasTruncated: Bool)
  case text(String, wasTruncated: Bool)
  case image(NSImage)
  case unavailable
}

@MainActor
private final class FileHoverPreviewCache {
  static let shared = FileHoverPreviewCache()
  private struct Entry {
    let mtime: Date?
    let payload: FileHoverPreviewPayload
    let sizeBytes: Int?
  }
  private var entries: [String: Entry] = [:]
  private var order: [String] = []
  private let capacity = 24

  func load(url: URL, workspacePath: String) async -> (payload: FileHoverPreviewPayload, sizeBytes: Int?) {
    guard !GeneratedFileAccess.isProtectedVault(url, workspacePath: workspacePath) else {
      return (.unavailable, nil)
    }
    let key = url.path
    let attrs = try? FileManager.default.attributesOfItem(atPath: key)
    let mtime = attrs?[.modificationDate] as? Date
    let sizeBytes = (attrs?[.size] as? NSNumber)?.intValue

    if let cached = entries[key], cached.mtime == mtime {
      return (cached.payload, cached.sizeBytes)
    }

    let payload = await Task.detached(priority: .userInitiated) { () -> FileHoverPreviewPayload in
      let ext = url.pathExtension.lowercased()
      if GeneratedFileAccess.isMarkdown(url) {
        if let loaded = GeneratedFileAccess.loadPreviewText(url, maxBytes: 16_384) {
          return .markdown(loaded.text, wasTruncated: loaded.wasTruncated)
        }
        return .unavailable
      }
      if GeneratedFileAccess.isTextPreviewable(url) {
        if let loaded = GeneratedFileAccess.loadPreviewText(url, maxBytes: 16_384) {
          return .text(loaded.text, wasTruncated: loaded.wasTruncated)
        }
        return .unavailable
      }
      if ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif"].contains(ext) {
        if let image = NSImage(contentsOf: url) {
          return .image(image)
        }
        return .unavailable
      }
      if ext == "pdf", let doc = PDFDocument(url: url), let page = doc.page(at: 0) {
        let thumb = page.thumbnail(of: CGSize(width: 680, height: 460), for: .cropBox)
        return .image(thumb)
      }
      return .unavailable
    }.value

    entries[key] = Entry(mtime: mtime, payload: payload, sizeBytes: sizeBytes)
    order.removeAll { $0 == key }
    order.append(key)
    while order.count > capacity {
      let oldest = order.removeFirst()
      entries.removeValue(forKey: oldest)
    }
    return (payload, sizeBytes)
  }
}

@MainActor
@Observable
private final class FileHoverLensState {
  var isHoveringChip = false
  var isHoveringLens = false
  var isPresented = false
  var isLoading = false
  var payload: FileHoverPreviewPayload?
  var sizeBytes: Int?

  @ObservationIgnored private var showTask: Task<Void, Never>?
  @ObservationIgnored private var hideTask: Task<Void, Never>?

  func chipHoverChanged(_ hovering: Bool, url: URL, workspacePath: String) {
    isHoveringChip = hovering
    if hovering {
      hideTask?.cancel()
      hideTask = nil
      guard !isPresented, showTask == nil else { return }
      showTask = Task { @MainActor [weak self] in
        try? await Task.sleep(for: .milliseconds(220))
        guard let self, !Task.isCancelled, self.isHoveringChip else { return }
        self.showTask = nil
        self.isPresented = true
        self.isLoading = true
        let result = await FileHoverPreviewCache.shared.load(url: url, workspacePath: workspacePath)
        guard !Task.isCancelled else { return }
        self.payload = result.payload
        self.sizeBytes = result.sizeBytes
        self.isLoading = false
      }
    } else {
      showTask?.cancel()
      showTask = nil
      scheduleHide()
    }
  }

  func lensHoverChanged(_ hovering: Bool) {
    isHoveringLens = hovering
    if hovering {
      hideTask?.cancel()
      hideTask = nil
    } else {
      scheduleHide()
    }
  }

  func dismissImmediately() {
    showTask?.cancel()
    showTask = nil
    hideTask?.cancel()
    hideTask = nil
    isHoveringChip = false
    isHoveringLens = false
    isPresented = false
  }

  private func scheduleHide() {
    hideTask?.cancel()
    hideTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(150))
      guard let self, !Task.isCancelled, !self.isHoveringChip, !self.isHoveringLens else { return }
      self.isPresented = false
    }
  }
}

private struct GeneratedFileChipButton: View {
  let item: GeneratedDeliverable
  let workspacePath: String
  let onOpenPreview: (URL) -> Void

  private let lensState = FileHoverLensState()

  var body: some View {
    @Bindable var lens = lensState
    let exists = FileManager.default.fileExists(atPath: item.url.path)
    let isProtected = GeneratedFileAccess.isProtectedVault(item.url, workspacePath: workspacePath)

    Button {
      lens.dismissImmediately()
      guard exists else { return }
      if GeneratedFileAccess.isTextPreviewable(item.url) {
        onOpenPreview(item.url)
      } else {
        GeneratedFileAccess.openInDefaultApp(item.url)
      }
    } label: {
      HStack(spacing: 5) {
        Image(systemName: GeneratedFileAccess.symbolName(for: item.url))
          .font(.system(size: 11))
          .foregroundStyle(exists ? Color.accentColor : Color.secondary)
        Text(item.url.lastPathComponent)
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(exists ? Color.primary : Color.secondary)
          .lineLimit(1)
        if item.isExternal && exists {
          Text("External")
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
        } else if !exists {
          Text("Missing")
            .font(.system(size: 9.5))
            .foregroundStyle(.tertiary)
        }
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 5)
      .background(
        Capsule()
          .fill(lens.isHoveringChip || lens.isPresented ? Color.accentColor.opacity(0.11) : Color.primary.opacity(0.045))
          .overlay(
            Capsule()
              .strokeBorder(
                lens.isHoveringChip || lens.isPresented ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.1),
                lineWidth: 0.75
              )
          )
      )
    }
    .buttonStyle(.plain)
    .onHover { hovering in
      guard exists && !isProtected else { return }
      lens.chipHoverChanged(hovering, url: item.url, workspacePath: workspacePath)
    }
    .popover(isPresented: $lens.isPresented, arrowEdge: .top) {
      FileHoverLensCard(
        url: item.url,
        workspacePath: workspacePath,
        isLoading: lens.isLoading,
        payload: lens.payload,
        sizeBytes: lens.sizeBytes,
        onClickOpen: {
          lens.dismissImmediately()
          if GeneratedFileAccess.isTextPreviewable(item.url) {
            onOpenPreview(item.url)
          } else {
            GeneratedFileAccess.openInDefaultApp(item.url)
          }
        }
      )
      .onHover { hovering in
        lens.lensHoverChanged(hovering)
      }
    }
    .help(exists ? "\(item.url.path)\nHover for glass preview, click to open, right-click for more options." : "File was moved or deleted: \(item.url.path)")
    .contextMenu {
      if exists {
        if GeneratedFileAccess.isTextPreviewable(item.url) {
          Button {
            lens.dismissImmediately()
            onOpenPreview(item.url)
          } label: {
            Label("Preview in ZCode Mac", systemImage: "eye")
          }
        }
        Button {
          GeneratedFileAccess.revealInFinder(item.url)
        } label: {
          Label("Show in Finder", systemImage: "folder")
        }
        Button {
          GeneratedFileAccess.openInDefaultApp(item.url)
        } label: {
          Label("Open in Default App", systemImage: "arrow.up.forward.app")
        }
        if GeneratedFileAccess.prefersBrowserOption(item.url) {
          Button {
            GeneratedFileAccess.openInBrowser(item.url)
          } label: {
            Label(
              GeneratedFileAccess.secondaryOpenLabel(for: item.url),
              systemImage: GeneratedFileAccess.secondaryOpenSymbol(for: item.url)
            )
          }
        }
        Divider()
      }
      Button {
        GeneratedFileAccess.copyPath(item.url)
      } label: {
        Label("Copy Path", systemImage: "doc.on.doc")
      }
    }
  }
}

private struct FileHoverLensCard: View {
  @Environment(\.colorScheme) private var colorScheme
  let url: URL
  let workspacePath: String
  let isLoading: Bool
  let payload: FileHoverPreviewPayload?
  let sizeBytes: Int?
  let onClickOpen: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // Glass header bar
      HStack(spacing: 7) {
        Image(systemName: GeneratedFileAccess.symbolName(for: url))
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(ZCodeTheme.accent)
        Text(url.lastPathComponent)
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(ZCodeTheme.textPrimary(colorScheme))
          .lineLimit(1)
        if let sizeBytes {
          Text(ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file))
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
        }
        Spacer()
        Text("Click to open")
          .font(.system(size: 10.5, weight: .medium))
          .foregroundStyle(ZCodeTheme.accent)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 9)
      .background(Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.03))

      Divider()
        .opacity(0.6)

      // Preview body
      ZStack(alignment: .topLeading) {
        if isLoading || payload == nil {
          HStack(spacing: 8) {
            ProgressView()
              .controlSize(.small)
            Text("Loading preview…")
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        } else if let payload {
          switch payload {
          case .markdown(let text, _):
            ScrollView(.vertical, showsIndicators: false) {
              MarkdownContentView(text: text, workspacePath: workspacePath)
                .padding(12)
            }
            .allowsHitTesting(false)
          case .text(let text, _):
            Text(text)
              .font(.system(size: 10.5, design: .monospaced))
              .foregroundStyle(ZCodeTheme.textPrimary(colorScheme))
              .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
              .padding(12)
          case .image(let nsImage):
            Image(nsImage: nsImage)
              .resizable()
              .aspectRatio(contentMode: .fit)
              .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
              .padding(10)
          case .unavailable:
            Text("Preview unavailable. Click to open in default app.")
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
              .padding(16)
          }
        }
      }
      .frame(width: 390, height: 224)
      .clipped()
      .overlay(alignment: .bottom) {
        if case .markdown = payload {
          LinearGradient(
            colors: [.clear, ZCodeTheme.elevatedSurface(colorScheme).opacity(0.92)],
            startPoint: .top,
            endPoint: .bottom
          )
          .frame(height: 36)
          .allowsHitTesting(false)
        } else if case .text = payload {
          LinearGradient(
            colors: [.clear, ZCodeTheme.elevatedSurface(colorScheme).opacity(0.92)],
            startPoint: .top,
            endPoint: .bottom
          )
          .frame(height: 36)
          .allowsHitTesting(false)
        }
      }
    }
    .frame(width: 390)
    .background(
      ZStack {
        Rectangle().fill(.ultraThinMaterial)
        ZCodeTheme.elevatedSurface(colorScheme).opacity(colorScheme == .dark ? 0.42 : 0.62)
      }
    )
    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .strokeBorder(
          colorScheme == .dark ? Color.white.opacity(0.16) : ZCodeTheme.hairlineBorder(colorScheme),
          lineWidth: 0.9
        )
    )
    .contentShape(Rectangle())
    .onTapGesture {
      onClickOpen()
    }
  }
}

@MainActor
@Observable
private final class FileActionMenuState {
  var previewTarget: FilePreviewTarget?
  var copied = false
}

struct FileActionMenu: View {
  let fileURL: URL
  let workspacePath: String
  private let state = FileActionMenuState()

  private var isBlocked: Bool {
    GeneratedFileAccess.isProtectedVault(fileURL, workspacePath: workspacePath)
  }

  private var exists: Bool {
    !isBlocked && FileManager.default.fileExists(atPath: fileURL.path)
  }

  private var isExternal: Bool {
    GeneratedFileAccess.isExternal(fileURL, workspacePath: workspacePath)
  }

  var body: some View {
    @Bindable var menu = state
    HStack(spacing: 4) {
      if isExternal && exists {
        Text("External")
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 5)
          .padding(.vertical, 1)
          .background(Capsule().fill(Color.primary.opacity(0.07)))
      }

      if isBlocked {
        Image(systemName: "lock.fill")
          .font(.system(size: 10.5))
          .foregroundStyle(.secondary)
          .help("Access to ZCode Mac encrypted vault files is blocked.")
      } else if !exists {
        Text("Missing")
          .font(.system(size: 10))
          .foregroundStyle(.tertiary)
          .help("File was moved or deleted: \(fileURL.path)")
      } else {
        if GeneratedFileAccess.isTextPreviewable(fileURL) {
          Button("Preview") {
            menu.previewTarget = FilePreviewTarget(url: fileURL, workspacePath: workspacePath)
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .help("Preview \(fileURL.lastPathComponent) inside ZCode Mac.")
        } else {
          Button("Open") {
            GeneratedFileAccess.openInDefaultApp(fileURL)
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .help("Open \(fileURL.lastPathComponent) in its default app.")
        }

        Menu {
          if GeneratedFileAccess.isTextPreviewable(fileURL) {
            Button {
              menu.previewTarget = FilePreviewTarget(url: fileURL, workspacePath: workspacePath)
            } label: {
              Label("Preview in ZCode Mac", systemImage: "eye")
            }
          }
          Button {
            GeneratedFileAccess.revealInFinder(fileURL)
          } label: {
            Label("Show in Finder", systemImage: "folder")
          }
          Button {
            GeneratedFileAccess.openInDefaultApp(fileURL)
          } label: {
            Label("Open in Default App", systemImage: "arrow.up.forward.app")
          }
          if GeneratedFileAccess.prefersBrowserOption(fileURL) {
            Button {
              GeneratedFileAccess.openInBrowser(fileURL)
            } label: {
              Label(
                GeneratedFileAccess.secondaryOpenLabel(for: fileURL),
                systemImage: GeneratedFileAccess.secondaryOpenSymbol(for: fileURL)
              )
            }
          }
          Divider()
          Button {
            GeneratedFileAccess.copyPath(fileURL)
            menu.copied = true
            Task {
              try? await Task.sleep(for: .seconds(1.2))
              menu.copied = false
            }
          } label: {
            Label(menu.copied ? "Copied Path" : "Copy Path", systemImage: menu.copied ? "checkmark" : "doc.on.doc")
          }
        } label: {
          Image(systemName: "ellipsis.circle")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("More actions for \(fileURL.lastPathComponent)")
      }
    }
    .sheet(item: $menu.previewTarget) { target in
      FilePreviewSheet(
        fileURL: target.url,
        workspacePath: target.workspacePath,
        onDismiss: { menu.previewTarget = nil }
      )
    }
  }
}

@MainActor
@Observable
private final class FilePreviewSheetState {
  var showRaw = false
  var copied = false
}

struct FilePreviewSheet: View {
  let fileURL: URL
  let workspacePath: String
  let onDismiss: () -> Void

  private let state = FilePreviewSheetState()

  private var isBlocked: Bool {
    GeneratedFileAccess.isProtectedVault(fileURL, workspacePath: workspacePath)
  }

  private var isMarkdown: Bool {
    GeneratedFileAccess.isMarkdown(fileURL)
  }

  private var isExternal: Bool {
    GeneratedFileAccess.isExternal(fileURL, workspacePath: workspacePath)
  }

  var body: some View {
    @Bindable var sheet = state
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Image(systemName: isMarkdown ? "doc.richtext" : "doc.text")
          .font(.system(size: 15))
          .foregroundStyle(Color.accentColor)

        VStack(alignment: .leading, spacing: 1) {
          HStack(spacing: 6) {
            Text(fileURL.lastPathComponent)
              .font(.system(size: 13.5, weight: .semibold))
              .lineLimit(1)
            if isExternal {
              Text("External")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
            }
          }
          Text(fileURL.path)
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }

        Spacer()

        if isMarkdown && !isBlocked {
          Picker("View", selection: $sheet.showRaw) {
            Text("Rendered").tag(false)
            Text("Raw").tag(true)
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .frame(width: 140)
        }

        if !isBlocked && FileManager.default.fileExists(atPath: fileURL.path) {
          Button {
            GeneratedFileAccess.revealInFinder(fileURL)
          } label: {
            Label("Finder", systemImage: "folder")
          }
          .controlSize(.small)
          .help("Show in Finder")

          Button {
            GeneratedFileAccess.openInDefaultApp(fileURL)
          } label: {
            Label("Open", systemImage: "arrow.up.forward.app")
          }
          .controlSize(.small)
          .help("Open in Default App")

          if GeneratedFileAccess.prefersBrowserOption(fileURL) {
            Button {
              GeneratedFileAccess.openInBrowser(fileURL)
            } label: {
              Label(
                GeneratedFileAccess.secondaryOpenShortLabel(for: fileURL),
                systemImage: GeneratedFileAccess.secondaryOpenSymbol(for: fileURL)
              )
            }
            .controlSize(.small)
            .help(GeneratedFileAccess.secondaryOpenLabel(for: fileURL))
          }

          Button {
            GeneratedFileAccess.copyPath(fileURL)
            sheet.copied = true
            Task {
              try? await Task.sleep(for: .seconds(1.2))
              sheet.copied = false
            }
          } label: {
            Image(systemName: sheet.copied ? "checkmark" : "doc.on.doc")
          }
          .controlSize(.small)
          .help("Copy File Path")
        }

        Button("Done") {
          onDismiss()
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .keyboardShortcut(.cancelAction)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)

      Divider()

      contentBody
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(minWidth: 640, idealWidth: 780, minHeight: 440, idealHeight: 580)
  }

  @ViewBuilder
  private var contentBody: some View {
    if isBlocked {
      VStack(spacing: 8) {
        Image(systemName: "lock.fill")
          .font(.system(size: 28))
          .foregroundStyle(.secondary)
        Text("Access to ZCode Mac encrypted vault files is blocked.")
          .font(.system(size: 13))
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if !FileManager.default.fileExists(atPath: fileURL.path) {
      VStack(spacing: 8) {
        Image(systemName: "doc.questionmark")
          .font(.system(size: 28))
          .foregroundStyle(.secondary)
        Text("This file was moved or deleted.")
          .font(.system(size: 13))
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if let loaded = GeneratedFileAccess.loadPreviewText(fileURL) {
      VStack(spacing: 0) {
        if loaded.wasTruncated {
          HStack(spacing: 6) {
            Image(systemName: "info.circle")
            Text("Preview truncated to the first 1 MB. Use Open to view the full file.")
          }
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 16)
          .padding(.vertical, 6)
          .background(Color.orange.opacity(0.08))
        }
        ScrollView {
          if isMarkdown && !state.showRaw {
            MarkdownContentView(
              text: loaded.text,
              workspacePath: fileURL.deletingLastPathComponent().path
            )
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
          } else {
            Text(loaded.text)
              .font(.system(size: 12, design: .monospaced))
              .textSelection(.enabled)
              .padding(16)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        .background(Color(nsColor: .textBackgroundColor))
      }
    } else {
      VStack(spacing: 10) {
        Image(systemName: "doc")
          .font(.system(size: 28))
          .foregroundStyle(.secondary)
        Text("Binary or unsupported file format for inline preview.")
          .font(.system(size: 13))
          .foregroundStyle(.secondary)
        Button("Open in Default App") {
          GeneratedFileAccess.openInDefaultApp(fileURL)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }
}
