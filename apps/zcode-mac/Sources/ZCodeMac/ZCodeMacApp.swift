import AppKit
import Observation
import SwiftUI
import ZCodeCore

@main
struct ZCodeMacApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
  private let viewModel = AppViewModel()

  var body: some Scene {
    WindowGroup {
      RootWorkspaceView(viewModel: viewModel)
        .frame(minWidth: 980, minHeight: 640)
    }
    .windowToolbarStyle(.unified(showsTitle: true))
    .defaultSize(width: 1280, height: 820)
    .commands {
      CommandGroup(replacing: .newItem) {
        Button("New Task") {
          viewModel.startNewConversation()
        }
        .keyboardShortcut("n", modifiers: .command)

        Button("Open Workspace Folder…") {
          viewModel.openWorkspacePanel()
        }
        .keyboardShortcut("o", modifiers: .command)
      }

      CommandMenu("Workspace") {
        Button(viewModel.showSidebar ? "Hide Sidebar" : "Show Sidebar") {
          withAnimation(.easeInOut(duration: 0.18)) {
            viewModel.toggleSidebar()
          }
        }
        .keyboardShortcut("b", modifiers: .command)

        Button(viewModel.showInspector ? "Hide Scratch Pad" : "Show Scratch Pad") {
          withAnimation(.easeInOut(duration: 0.18)) {
            viewModel.toggleInspector()
          }
        }
        .keyboardShortcut("i", modifiers: .command)

        Button(viewModel.showTerminal ? "Hide Terminal" : "Show Terminal") {
          withAnimation(.easeInOut(duration: 0.18)) {
            viewModel.toggleTerminal()
          }
        }
        .keyboardShortcut("t", modifiers: .command)

        Divider()

        Button("Toggle Token Saver") {
          let next: TokenOptimizationMode = viewModel.preferences.tokenOptimizationMode == .saver ? .standard : .saver
          viewModel.setTokenOptimizationMode(next)
        }
        .keyboardShortcut("e", modifiers: [.command, .shift])

        Button("Undo Last Turn") {
          viewModel.undoLastTurn()
        }
        .keyboardShortcut("z", modifiers: [.command, .option])
        .disabled(!viewModel.canUndoTurn)

        Button("Cycle Reasoning Effort") {
          viewModel.cycleReasoningEffort()
        }
        .keyboardShortcut("t", modifiers: .control)

        Divider()

        Button("Increase Font Size") {
          viewModel.increaseInterfaceZoom()
        }
        .keyboardShortcut("=", modifiers: .command)

        Button("Decrease Font Size") {
          viewModel.decreaseInterfaceZoom()
        }
        .keyboardShortcut("-", modifiers: .command)

        Button("Actual Font Size") {
          viewModel.resetInterfaceZoom()
        }
        .keyboardShortcut("0", modifiers: .command)

        Button("Compact Context Now") {
          viewModel.runMicrocompactNow()
        }
        .keyboardShortcut("k", modifiers: [.command, .shift])

        Divider()

        Button("Refresh Workspace & Telemetry") {
          viewModel.reloadFromDisk()
        }
        .keyboardShortcut("r", modifiers: .command)
      }
    }

    Settings {
      SettingsView(viewModel: viewModel)
    }
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApplication.shared.setActivationPolicy(.regular)
    NSApplication.shared.activate(ignoringOtherApps: true)
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    false
  }
}

struct RootWorkspaceView: View {
  @Bindable var viewModel: AppViewModel

  var body: some View {
    NavigationSplitView(columnVisibility: Binding(
      get: { viewModel.showSidebar ? .all : .detailOnly },
      set: { viewModel.showSidebar = ($0 != .detailOnly) }
    )) {
      SidebarView(viewModel: viewModel)
        .navigationSplitViewColumnWidth(min: 230, ideal: 265, max: 320)
    } detail: {
      HSplitView {
        VStack(spacing: 0) {
          mainContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)

          if viewModel.showTerminal {
            Divider()
            NativeTerminalDrawerView(viewModel: viewModel)
              .frame(minHeight: 160, idealHeight: 220, maxHeight: 320)
          }
        }

        if viewModel.showInspector {
          WorkspaceInspectorView(viewModel: viewModel)
            .frame(minWidth: 250, idealWidth: 280, maxWidth: 340)
        }
      }
    }
    .navigationTitle(viewModel.activeWorkspaceName)
    .navigationSubtitle(viewModel.workspaceSnapshot?.gitBranch.map { "⎇ \($0)" } ?? viewModel.selectedWorkspacePath)
    .toolbar {
      ToolbarItemGroup(placement: .navigation) {
        Picker("Section", selection: Binding(
          get: {
            WorkspaceSection.toolbarTabs.contains(viewModel.activeSection) ? viewModel.activeSection : .chat
          },
          set: { viewModel.activeSection = $0 }
        )) {
          ForEach(WorkspaceSection.toolbarTabs) { section in
            Label(section.title, systemImage: section.symbolName)
              .tag(section)
          }
        }
        .pickerStyle(.segmented)
        .help("Switch between Chat, Token Telemetry, and Code Outline")
      }

      ToolbarItemGroup(placement: .primaryAction) {
        Button {
          let next: TokenOptimizationMode = viewModel.preferences.tokenOptimizationMode == .saver ? .standard : .saver
          viewModel.setTokenOptimizationMode(next)
        } label: {
          HStack(spacing: 5) {
            Image(systemName: viewModel.preferences.tokenOptimizationMode == .saver ? "bolt.circle.fill" : "bolt.circle")
              .foregroundStyle(viewModel.preferences.tokenOptimizationMode == .saver ? Color.green : Color.secondary)
            Text(viewModel.preferences.tokenOptimizationMode.displayName)
              .font(.system(size: 12, weight: .medium))
          }
        }
        .help("Toggle Token Saver mode (synced with ~/.zcode/v2/setting.json)")

        Button {
          withAnimation(.easeInOut(duration: 0.16)) {
            viewModel.toggleTerminal()
          }
        } label: {
          Image(systemName: "terminal")
        }
        .help("Toggle Native PTY Terminal (⌘T)")

        Button {
          withAnimation(.easeInOut(duration: 0.16)) {
            viewModel.toggleInspector()
          }
        } label: {
          Image(systemName: viewModel.showInspector ? "sidebar.right" : "sidebar.trailing")
            .foregroundStyle(viewModel.showInspector ? Color.accentColor : Color.secondary)
        }
        .help(viewModel.showInspector ? "Hide Scratch Pad (⌘I)" : "Show Scratch Pad (⌘I)")
      }
    }
    .tint(ZCodeTheme.accent)
    .preferredColorScheme(preferredScheme)
    .environment(\.zcodeFontScale, CGFloat(viewModel.interfaceZoom.scaleFactor))
  }

  private var preferredScheme: ColorScheme? {
    switch viewModel.appTheme {
    case .system: return nil
    case .light: return .light
    case .dark: return .dark
    }
  }

  @ViewBuilder
  private var mainContent: some View {
    switch viewModel.activeSection {
    case .chat:
      ConversationView(viewModel: viewModel)
    case .automations:
      AutomationsView(viewModel: viewModel)
    case .plugins:
      PluginMarketplaceView(viewModel: viewModel)
    case .settings:
      InAppSettingsView(viewModel: viewModel)
    case .telemetry:
      TokenTelemetryView(viewModel: viewModel)
    case .outline:
      OutlineExplorerView(viewModel: viewModel)
    }
  }
}
