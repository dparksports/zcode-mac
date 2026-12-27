import Observation
import SwiftUI
import ZCodeCore

@MainActor
@Observable
private final class PluginMarketplaceFilterState {
  var selectedScope: PluginScope = .publicCatalog
  var searchQuery: String = ""
  var showManageOnly: Bool = false
}

struct PluginMarketplaceView: View {
  @Bindable var viewModel: AppViewModel
  private let filterState = PluginMarketplaceFilterState()

  var body: some View {
    @Bindable var filter = filterState
    let filtered = viewModel.plugins.filter { plugin in
      if filter.showManageOnly && !plugin.isEnabled { return false }
      if !filter.showManageOnly && plugin.scope != filter.selectedScope { return false }
      let q = filter.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if q.isEmpty { return true }
      return plugin.name.lowercased().contains(q) || plugin.summary.lowercased().contains(q)
    }

    VStack(alignment: .leading, spacing: 0) {
      // Header Bar
      HStack(spacing: 10) {
        Text("Plugin Marketplace")
          .font(.system(size: 20, weight: .semibold))

        Spacer()

        Button {
          viewModel.reloadCapabilities()
        } label: {
          Image(systemName: "arrow.clockwise")
            .font(.system(size: 12.5))
            .frame(width: 28, height: 28)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
        }
        .buttonStyle(.plain)
        .help("Refresh installed plugins")

        Menu {
          Button {
            viewModel.importLocalPluginPanel()
          } label: {
            Label("Import Local Plugin Folder…", systemImage: "folder.badge.plus")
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
      .padding(.bottom, 14)

      // Scope Tabs & Search Bar
      HStack(spacing: 8) {
        ForEach(PluginScope.allCases) { scope in
          let active = !filter.showManageOnly && filter.selectedScope == scope
          Button {
            filter.showManageOnly = false
            filter.selectedScope = scope
          } label: {
            Text(scope.displayName)
              .font(.system(size: 13, weight: active ? .semibold : .medium))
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
      .padding(.bottom, 16)

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          Text(filter.showManageOnly ? "Enabled plugins" : (filter.selectedScope == .publicCatalog ? "App plugins" : "\(filter.selectedScope.displayName) plugins"))
            .font(.system(size: 15, weight: .semibold))

          if filtered.isEmpty {
            VStack(spacing: 10) {
              Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
              Text("No plugins found in this view.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
              Button("Import Local Plugin Folder…") {
                viewModel.importLocalPluginPanel()
              }
              .controlSize(.small)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 48)
          } else {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)], spacing: 16) {
              ForEach(filtered) { plugin in
                pluginCard(plugin)
              }
            }
          }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 24)
      }
    }
    .background(Color(nsColor: .textBackgroundColor))
  }

  private func pluginCard(_ plugin: NativePluginItem) -> some View {
    HStack(spacing: 12) {
      Image(systemName: plugin.symbolName)
        .font(.system(size: 18, weight: .semibold))
        .foregroundStyle(.white)
        .frame(width: 42, height: 42)
        .background(
          RoundedRectangle(cornerRadius: 10)
            .fill(pluginAccentColor(plugin.accentColorName))
        )

      VStack(alignment: .leading, spacing: 3) {
        Text(plugin.name)
          .font(.system(size: 14, weight: .semibold))
          .lineLimit(1)
        Text(plugin.summary)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }

      Spacer(minLength: 8)

      Button("Open") {
        viewModel.openPluginQuickTask(id: plugin.id)
      }
      .buttonStyle(.bordered)
      .controlSize(.small)

      Toggle("", isOn: Binding(
        get: { plugin.isEnabled },
        set: { _ in viewModel.togglePlugin(id: plugin.id) }
      ))
      .toggleStyle(.switch)
      .labelsHidden()
    }
    .padding(14)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
        .overlay(
          RoundedRectangle(cornerRadius: 12)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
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
