import AppKit
import CryptoKit
import Observation
import SwiftUI
import ZCodeCore

@MainActor
@Observable
private final class PluginMarketplaceFilterState {
  var selectedScope: PluginScope = .publicCatalog
  var selectedCategory: String = "All"
  var searchQuery: String = ""
  var showManageOnly: Bool = false
}

struct PluginMarketplaceView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Bindable var viewModel: AppViewModel
  private let filterState = PluginMarketplaceFilterState()

  var body: some View {
    @Bindable var filter = filterState
    let scopeFiltered = viewModel.plugins.filter { plugin in
      if filter.showManageOnly { return plugin.isEnabled || plugin.isInstalled }
      return plugin.scope == filter.selectedScope
    }

    let availableCategories: [String] = {
      let present = Set(scopeFiltered.map(\.category))
      let ordered = NativeCapabilitiesStore.categoryDisplayOrder.filter { present.contains($0) }
      let extras = present.subtracting(ordered).sorted()
      return ["All"] + ordered + extras
    }()

    let effectiveCategory = availableCategories.contains(filter.selectedCategory) ? filter.selectedCategory : "All"

    let filtered = scopeFiltered.filter { plugin in
      if effectiveCategory != "All" && plugin.category != effectiveCategory { return false }
      let q = filter.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if q.isEmpty { return true }
      return plugin.name.lowercased().contains(q)
        || plugin.summary.lowercased().contains(q)
        || plugin.category.lowercased().contains(q)
    }

    let groupedSections: [(category: String, items: [NativePluginItem])] = {
      var byCat: [String: [NativePluginItem]] = [:]
      for item in filtered {
        byCat[item.category, default: []].append(item)
      }
      let orderedKeys = NativeCapabilitiesStore.categoryDisplayOrder.filter { byCat[$0] != nil }
      let extraKeys = byCat.keys.filter { !orderedKeys.contains($0) }.sorted()
      return (orderedKeys + extraKeys).compactMap { key in
        byCat[key].map { (category: key, items: $0) }
      }
    }()

    VStack(alignment: .leading, spacing: 0) {
      // Header Bar
      HStack(spacing: 10) {
        Text("Plugin Marketplace")
          .font(.system(size: 20, weight: .semibold))

        Text("\(viewModel.plugins.count)")
          .font(.system(size: 11.5, weight: .semibold))
          .monospacedDigit()
          .foregroundStyle(.secondary)
          .padding(.horizontal, 7)
          .padding(.vertical, 2)
          .background(Capsule().fill(Color.primary.opacity(0.08)))

        Spacer()

        Button {
          viewModel.refreshMarketplaceOnline(silent: false)
        } label: {
          Group {
            if viewModel.isRefreshingMarketplace {
              ProgressView().controlSize(.mini)
            } else {
              Image(systemName: "arrow.clockwise")
                .font(.system(size: 12.5))
            }
          }
          .frame(width: 28, height: 28)
          .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
        }
        .buttonStyle(.plain)
        .help("Sync official & community plugin catalogs")

        Menu {
          Button {
            viewModel.importLocalPluginPanel()
          } label: {
            Label("Import Local Plugin Folder…", systemImage: "folder.badge.plus")
          }
          Button {
            viewModel.refreshMarketplaceOnline(silent: false)
          } label: {
            Label("Refresh Online Catalogs", systemImage: "arrow.clockwise")
          }
          Button {
            viewModel.openInAppSettings(.skills)
          } label: {
            Label("Inspect Discovered Skills", systemImage: "wand.and.stars")
          }
        } label: {
          HStack(spacing: 4) {
            Text("Add")
              .font(.system(size: 12.5, weight: .medium))
            Image(systemName: "chevron.down")
              .font(.system(size: 9.5, weight: .semibold))
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
          .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.08)))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()

        Button {
          filter.showManageOnly.toggle()
          filter.selectedCategory = "All"
        } label: {
          Text(filter.showManageOnly ? "Browse all" : "Manage plugins")
            .font(.system(size: 12.5, weight: .semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
              RoundedRectangle(cornerRadius: 7)
                .fill(filter.showManageOnly ? Color.accentColor : Color.primary)
            )
            .foregroundStyle(filter.showManageOnly ? Color.white : Color(nsColor: .windowBackgroundColor))
        }
        .buttonStyle(.plain)
      }
      .padding(.horizontal, 24)
      .padding(.top, 20)
      .padding(.bottom, 12)

      // Scope Tabs & Search Bar
      HStack(spacing: 8) {
        ForEach(PluginScope.allCases) { scope in
          let active = !filter.showManageOnly && filter.selectedScope == scope
          let count = viewModel.plugins.filter { $0.scope == scope }.count
          Button {
            filter.showManageOnly = false
            filter.selectedScope = scope
            filter.selectedCategory = "All"
          } label: {
            HStack(spacing: 5) {
              Text(scope.displayName)
                .font(.system(size: 13, weight: active ? .semibold : .medium))
              Text("\(count)")
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            }
            .foregroundStyle(active ? .primary : .secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
              Capsule()
                .fill(active ? Color.primary.opacity(0.12) : Color.clear)
            )
          }
          .buttonStyle(.plain)
        }

        Spacer()

        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
          TextField("Search plugins", text: $filter.searchQuery)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
          if !filter.searchQuery.isEmpty {
            Button {
              filter.searchQuery = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(width: 220)
        .background(
          RoundedRectangle(cornerRadius: 8)
            .fill(Color.primary.opacity(0.05))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.1), lineWidth: 1))
        )
      }
      .padding(.horizontal, 24)
      .padding(.bottom, 10)

      // Category Chips
      if availableCategories.count > 2 {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(availableCategories, id: \.self) { cat in
              let selected = effectiveCategory == cat
              Button {
                filter.selectedCategory = cat
              } label: {
                Text(cat)
                  .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                  .foregroundStyle(selected ? .primary : .secondary)
                  .padding(.horizontal, 10)
                  .padding(.vertical, 4)
                  .background(
                    Capsule()
                      .fill(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
                  )
              }
              .buttonStyle(.plain)
            }
          }
          .padding(.horizontal, 24)
        }
        .padding(.bottom, 10)
      }

      if let status = viewModel.marketplaceStatusMessage {
        Text(status)
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 24)
          .padding(.bottom, 8)
      }

      ScrollView {
        VStack(alignment: .leading, spacing: 22) {
          if groupedSections.isEmpty {
            VStack(spacing: 10) {
              Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
              Text("No plugins found in this view.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
              HStack(spacing: 10) {
                Button("Sync Online Catalogs") {
                  viewModel.refreshMarketplaceOnline(silent: false)
                }
                .controlSize(.small)
                Button("Import Local Plugin Folder…") {
                  viewModel.importLocalPluginPanel()
                }
                .controlSize(.small)
              }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 48)
          } else {
            ForEach(groupedSections, id: \.category) { group in
              VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                  Text(group.category)
                    .font(.system(size: 15, weight: .semibold))
                  Text("\(group.items.count)")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 14) {
                  ForEach(group.items) { plugin in
                    pluginCard(plugin)
                  }
                }
              }
            }
          }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 28)
      }
    }
    .background(ZCodeTheme.canvasBackground(colorScheme))
  }

  private func pluginCard(_ plugin: NativePluginItem) -> some View {
    let isInstalling = viewModel.installingPluginIDs.contains(plugin.id)
    return HStack(spacing: 12) {
      PluginIconView(plugin: plugin)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 5) {
          Text(plugin.name)
            .font(.system(size: 13.5, weight: .semibold))
            .lineLimit(1)
          if let ver = plugin.version, !ver.isEmpty {
            Text("v\(ver)")
              .font(.system(size: 9.5, design: .monospaced))
              .foregroundStyle(.tertiary)
          }
        }
        Text(plugin.summary)
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }

      Spacer(minLength: 6)

      if isInstalling {
        ProgressView().controlSize(.small)
      } else if plugin.isInstalled {
        Button("Open") {
          viewModel.openPluginQuickTask(id: plugin.id)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      } else {
        Button("Install") {
          viewModel.installAndEnablePlugin(id: plugin.id)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      }

      Toggle("", isOn: Binding(
        get: { plugin.isEnabled },
        set: { _ in viewModel.togglePlugin(id: plugin.id) }
      ))
      .toggleStyle(.switch)
      .labelsHidden()
      .disabled(isInstalling)
    }
    .padding(13)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(ZCodeTheme.elevatedSurface(colorScheme))
        .overlay(
          RoundedRectangle(cornerRadius: 12)
            .strokeBorder(ZCodeTheme.hairlineBorder(colorScheme), lineWidth: 1)
        )
    )
  }

  private func pluginAccentColor(_ name: String) -> Color {
    switch name {
    case "red": return Color.red.opacity(0.85)
    case "orange": return Color.orange.opacity(0.9)
    case "green": return Color.green.opacity(0.82)
    case "blue": return Color.blue.opacity(0.85)
    case "purple": return Color.purple.opacity(0.85)
    case "indigo": return Color.indigo.opacity(0.85)
    default: return Color.accentColor
    }
  }
}

/// Process + disk cache for bundled core plugin PNGs and remote CDN plugin icons (`~/.zcode/native/plugin-icons/`).
@MainActor
private final class PluginIconMemoryCache {
  static let shared = PluginIconMemoryCache()
  private var memory: [String: NSImage] = [:]

  private static let cacheDirURL: URL = ZCodeStoragePaths.nativeSessionsURL
    .deletingLastPathComponent()
    .appendingPathComponent("plugin-icons", isDirectory: true)

  func bundledIcon(slug: String) -> NSImage? {
    let key = "bundled:\(slug)"
    if let hit = memory[key] { return hit }
    // Note: Never call SwiftPM's generated `Bundle.module` directly because it calls `fatalError`
    // in manually assembled `.app` bundles; check `Bundle.main` and optional side-by-side `.bundle` safely.
    var candidateURLs: [URL] = []
    if let mainURL = Bundle.main.url(forResource: slug, withExtension: "png", subdirectory: "PluginIcons") {
      candidateURLs.append(mainURL)
    }
    let siblingBundleURL = Bundle.main.bundleURL
      .deletingLastPathComponent()
      .appendingPathComponent("ZCodeMac_ZCodeMac.bundle")
    if let siblingBundle = Bundle(url: siblingBundleURL),
      let url = siblingBundle.url(forResource: slug, withExtension: "png", subdirectory: "PluginIcons")
    {
      candidateURLs.append(url)
    }
    for url in candidateURLs {
      if let img = NSImage(contentsOf: url) {
        memory[key] = img
        return img
      }
    }
    return nil
  }

  func cachedRemoteIcon(urlString: String) -> NSImage? {
    if let hit = memory[urlString] { return hit }
    let fileURL = diskURL(for: urlString)
    if let img = NSImage(contentsOf: fileURL) {
      memory[urlString] = img
      return img
    }
    return nil
  }

  func loadRemoteIcon(urlString: String) async -> NSImage? {
    if let cached = cachedRemoteIcon(urlString: urlString) { return cached }
    guard let url = URL(string: urlString) else { return nil }
    var req = URLRequest(url: url)
    req.timeoutInterval = 12
    guard let (data, resp) = try? await DirectLLMClient.sharedSession.data(for: req),
      let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
      let img = NSImage(data: data)
    else { return nil }
    try? FileManager.default.createDirectory(at: Self.cacheDirURL, withIntermediateDirectories: true)
    try? data.write(to: diskURL(for: urlString), options: .atomic)
    memory[urlString] = img
    return img
  }

  private func diskURL(for urlString: String) -> URL {
    let hash = SHA256.hash(data: Data(urlString.utf8)).map { String(format: "%02x", $0) }.joined()
    return Self.cacheDirURL.appendingPathComponent("\(hash).png")
  }
}

@MainActor
@Observable
private final class PluginIconLoaderState {
  var image: NSImage?
  var loadedKey: String = ""
}

private struct PluginIconView: View {
  let plugin: NativePluginItem
  private let loader = PluginIconLoaderState()

  var body: some View {
    let bundled = PluginIconMemoryCache.shared.bundledIcon(slug: plugin.slug)
    let syncRemote = plugin.iconURL.flatMap { PluginIconMemoryCache.shared.cachedRemoteIcon(urlString: $0) }
    let displayImage = bundled ?? syncRemote ?? loader.image

    ZStack {
      RoundedRectangle(cornerRadius: 10)
        .fill(Color.primary.opacity(0.06))
        .overlay(
          RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )

      if let displayImage {
        Image(nsImage: displayImage)
          .resizable()
          .interpolation(.high)
          .aspectRatio(contentMode: .fit)
          .frame(width: 28, height: 28)
          .clipShape(RoundedRectangle(cornerRadius: 6))
      } else {
        Image(systemName: plugin.symbolName)
          .font(.system(size: 17, weight: .medium))
          .foregroundStyle(.secondary)
      }
    }
    .frame(width: 40, height: 40)
    .task(id: plugin.iconURL ?? plugin.id) {
      guard bundled == nil, syncRemote == nil, let urlStr = plugin.iconURL else { return }
      if loader.loadedKey == urlStr { return }
      loader.loadedKey = urlStr
      loader.image = await PluginIconMemoryCache.shared.loadRemoteIcon(urlString: urlStr)
    }
  }
}
