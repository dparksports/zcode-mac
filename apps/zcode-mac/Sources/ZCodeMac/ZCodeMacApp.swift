import AppKit
import Observation
import SwiftUI
import ZCodeCore

@main
struct ZCodeMacApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
  @Environment(\.openWindow) private var openWindow
  private let viewModel = AppViewModel()

  var body: some Scene {
    WindowGroup(id: "main") {
      RootWorkspaceView(viewModel: viewModel)
        .frame(minWidth: 980, minHeight: 640)
    }
    .windowToolbarStyle(.unified(showsTitle: true))
    .defaultSize(width: 1280, height: 820)
    .commands {
      CommandGroup(replacing: .appInfo) {
        Button("About ZCode Mac") {
          openWindow(id: "about")
        }
      }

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
          viewModel.requestTokenOptimizationMode(next)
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

        Button("Find in Chat…") {
          viewModel.openConversationSearch(scope: .current)
        }
        .keyboardShortcut("f", modifiers: .command)

        Button("Find in All Chats…") {
          viewModel.openConversationSearch(scope: .all)
        }
        .keyboardShortcut("f", modifiers: [.command, .shift])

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

    Window("About ZCode Mac", id: "about") {
      AboutZCodeMacView()
    }
    .windowResizability(.contentSize)
    .defaultPosition(.center)

    // Menu-bar resident for Auto-Pilot unattended mode: live status while all windows are closed.
    MenuBarExtra {
      AutoPilotMenuBarView(viewModel: viewModel)
    } label: {
      Image(systemName: viewModel.isAutoPilotWorkActive
        ? (viewModel.onBatteryPower ? "exclamationmark.triangle.fill" : "bolt.fill")
        : (viewModel.autoPilotEnabled ? "bolt" : "sparkles"))
    }
  }
}

/// Status surface for the Auto-Pilot menu-bar resident: unattended state at a glance plus
/// quick actions (Open ZCode Mac / New Task / Auto-Pilot toggle / Stop All / Quit).
private struct AutoPilotMenuBarView: View {
  @Environment(\.openWindow) private var openWindow
  @Bindable var viewModel: AppViewModel

  var body: some View {
    Text(viewModel.menuBarStatusText)
      .font(.system(size: 11, weight: .medium))

    if viewModel.autoPilotEnabled, viewModel.onBatteryPower, viewModel.isAutoPilotWorkActive {
      Label("Running on battery — plug in your Mac so the job doesn't die", systemImage: "battery.25")
        .font(.system(size: 11))
        .foregroundStyle(.orange)
    }

    Divider()

    Button("Open ZCode Mac") {
      openWindow(id: "main")
      viewModel.openMainWindowFromMenuBar()
    }
    .keyboardShortcut("o")

    Button("New Task") {
      openWindow(id: "main")
      viewModel.openMainWindowFromMenuBar()
      viewModel.startNewConversation()
    }
    .keyboardShortcut("n")

    Divider()

    Toggle("Auto-Pilot", isOn: Binding(
      get: { viewModel.autoPilotEnabled },
      set: { viewModel.setAutoPilotEnabled($0) }
    ))

    if viewModel.autoPilotEnabled {
      Button(viewModel.autoPilotContinuationActive ? "Stop Auto-Continuing" : "Stop All Armed Resumes") {
        viewModel.stopAutoPilotContinuation()
      }
    }

    Divider()

    Button("Quit ZCode Mac") {
      NSApplication.shared.terminate(nil)
    }
    .keyboardShortcut("q")
  }
}

private struct AboutZCodeMacView: View {
  @Environment(\.colorScheme) private var colorScheme

  private var appVersion: String {
    (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
  }

  var body: some View {
    VStack(spacing: 14) {
      if let icon = NSApplication.shared.applicationIconImage {
        Image(nsImage: icon)
          .resizable()
          .frame(width: 76, height: 76)
          .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
          .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
      }

      VStack(spacing: 4) {
        Text("ZCode Mac")
          .font(.system(size: 20, weight: .bold))
          .foregroundStyle(ZCodeTheme.textPrimary(colorScheme))

        Text("Version \(appVersion)")
          .font(.system(size: 12))
          .foregroundStyle(ZCodeTheme.textSecondary(colorScheme))
      }

      Text("Unofficial Community Edition")
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundStyle(ZCodeTheme.accent)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
          Capsule()
            .fill(ZCodeTheme.accent.opacity(0.12))
            .overlay(Capsule().strokeBorder(ZCodeTheme.accent.opacity(0.28), lineWidth: 0.75))
        )

      VStack(spacing: 8) {
        Text("This is an unofficial macOS app and is not affiliated with or endorsed by Z.AI.")
          .font(.system(size: 12.5, weight: .medium))
          .foregroundStyle(ZCodeTheme.textPrimary(colorScheme))
          .multilineTextAlignment(.center)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .frame(maxWidth: .infinity)
      .background(
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .fill(ZCodeTheme.elevatedSurface(colorScheme))
          .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .strokeBorder(ZCodeTheme.hairlineBorder(colorScheme), lineWidth: 0.75)
          )
      )

      HStack(spacing: 14) {
        if let repoURL = URL(string: "https://github.com/dparksports/zcode-mac") {
          Link("GitHub Repository", destination: repoURL)
            .font(.system(size: 11.5, weight: .medium))
        }
        Text("·")
          .foregroundStyle(.tertiary)
        Text("Apache License 2.0")
          .font(.system(size: 11.5))
          .foregroundStyle(ZCodeTheme.textSecondary(colorScheme))
      }

      Text("Based on ZCode · Copyright © 2026 Dan Park")
        .font(.system(size: 10.5))
        .foregroundStyle(ZCodeTheme.textTertiary(colorScheme))
    }
    .padding(24)
    .frame(width: 380)
    .background(ZCodeTheme.canvasBackground(colorScheme))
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
          if viewModel.isConversationSearchOpen {
            viewModel.closeConversationSearch()
          } else {
            viewModel.openConversationSearch(scope: .current)
          }
        } label: {
          Image(systemName: "magnifyingglass")
            .foregroundStyle(viewModel.isConversationSearchOpen ? Color.accentColor : Color.secondary)
        }
        .help("Search Conversation (⌘F) · All Chats (⇧⌘F)")

        Button {
          let next: TokenOptimizationMode = viewModel.preferences.tokenOptimizationMode == .saver ? .standard : .saver
          viewModel.requestTokenOptimizationMode(next)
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
    .background(WindowFramePersistenceBridge(viewModel: viewModel))
    .sheet(isPresented: $viewModel.showTokenSaverWarning) {
      TokenSaverWarningSheet(viewModel: viewModel)
    }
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

/// Restores and persists the main `NSWindow` size and screen position across launches,
/// clamping restored coordinates to connected `NSScreen` visible frames.
private struct WindowFramePersistenceBridge: NSViewRepresentable {
  let viewModel: AppViewModel

  func makeCoordinator() -> Coordinator {
    Coordinator(viewModel: viewModel)
  }

  func makeNSView(context: Context) -> ProbeView {
    let view = ProbeView()
    view.onWindow = { [weak coordinator = context.coordinator] window in
      coordinator?.attach(to: window)
    }
    return view
  }

  func updateNSView(_ nsView: ProbeView, context: Context) {
    context.coordinator.viewModel = viewModel
    if let window = nsView.window {
      context.coordinator.attach(to: window)
    }
  }

  static func dismantleNSView(_ nsView: ProbeView, coordinator: Coordinator) {
    coordinator.detach()
  }

  final class ProbeView: NSView {
    var onWindow: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      onWindow?(window)
    }
  }

  @MainActor
  final class Coordinator: NSObject {
    var viewModel: AppViewModel
    private weak var observedWindow: NSWindow?
    private var didRestoreOnce = false
    private var moveToken: NSObjectProtocol?
    private var resizeToken: NSObjectProtocol?

    init(viewModel: AppViewModel) {
      self.viewModel = viewModel
    }

    func attach(to window: NSWindow?) {
      guard let window else { return }
      if !didRestoreOnce, let saved = viewModel.savedWindowFrame {
        didRestoreOnce = true
        let clamped = clampToVisibleScreens(
          NSRect(x: saved.x, y: saved.y, width: saved.width, height: saved.height)
        )
        window.setFrame(clamped, display: true)
      } else {
        didRestoreOnce = true
      }

      guard observedWindow !== window else { return }
      detach()
      observedWindow = window

      let vm = viewModel
      moveToken = NotificationCenter.default.addObserver(
        forName: NSWindow.didMoveNotification,
        object: window,
        queue: .main
      ) { [weak window, weak vm] _ in
        Task { @MainActor in
          guard let f = window?.frame, let vm else { return }
          vm.saveWindowFrame(SavedWindowFrame(x: f.origin.x, y: f.origin.y, width: f.size.width, height: f.size.height))
        }
      }
      resizeToken = NotificationCenter.default.addObserver(
        forName: NSWindow.didResizeNotification,
        object: window,
        queue: .main
      ) { [weak window, weak vm] _ in
        Task { @MainActor in
          guard let f = window?.frame, let vm else { return }
          vm.saveWindowFrame(SavedWindowFrame(x: f.origin.x, y: f.origin.y, width: f.size.width, height: f.size.height))
        }
      }
    }

    func detach() {
      if let moveToken {
        NotificationCenter.default.removeObserver(moveToken)
        self.moveToken = nil
      }
      if let resizeToken {
        NotificationCenter.default.removeObserver(resizeToken)
        self.resizeToken = nil
      }
      observedWindow = nil
    }

    private func clampToVisibleScreens(_ frame: NSRect) -> NSRect {
      let width = max(980, frame.width)
      let height = max(640, frame.height)
      let target = NSRect(x: frame.origin.x, y: frame.origin.y, width: width, height: height)

      let screens = NSScreen.screens
      guard !screens.isEmpty else { return target }
      if let matching = screens.first(where: { $0.visibleFrame.intersects(target) }) {
        let vis = matching.visibleFrame
        let clampedW = min(width, vis.width)
        let clampedH = min(height, vis.height)
        let clampedX = max(vis.minX, min(target.origin.x, vis.maxX - clampedW))
        let clampedY = max(vis.minY, min(target.origin.y, vis.maxY - clampedH))
        return NSRect(x: clampedX, y: clampedY, width: clampedW, height: clampedH)
      }
      let mainVis = (NSScreen.main ?? screens[0]).visibleFrame
      let clampedW = min(width, mainVis.width)
      let clampedH = min(height, mainVis.height)
      return NSRect(
        x: mainVis.midX - clampedW / 2,
        y: mainVis.midY - clampedH / 2,
        width: clampedW,
        height: clampedH
      )
    }
  }
}

/// Confirmation sheet shown when enabling Token Saver so users understand its
/// truncation and summarization trade-offs before turning it on.
struct TokenSaverWarningSheet: View {
  @Bindable var viewModel: AppViewModel
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 12) {
        Image(systemName: "exclamationmark.triangle.fill")
          .font(.system(size: 26))
          .foregroundStyle(.orange)

        VStack(alignment: .leading, spacing: 2) {
          Text("Enable Token Saver?")
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(ZCodeTheme.textPrimary(colorScheme))
          Text("Saves tokens by compacting tool outputs, which can reduce verbatim accuracy.")
            .font(.system(size: 12.5))
            .foregroundStyle(ZCodeTheme.textSecondary(colorScheme))
        }
      }

      VStack(alignment: .leading, spacing: 8) {
        Text("What Token Saver changes:")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(ZCodeTheme.textPrimary(colorScheme))

        bulletRow("Files over 120 lines are summarized as an outline + preview unless read with an explicit line range.")
        bulletRow("Bash outputs are capped at 4 KB inline; older multi-turn tool results are spilled to .zcode/compact/ and micro-compacted after 5 minutes idle.")
        bulletRow("Shortcomings: because the model sees summaries or truncated outputs instead of full raw text, it may miss details or misquote exact lines in long documents.")
        bulletRow("Recommendation: keep Standard mode (default) for legal/statute citations, financial or compliance audits, and any task requiring verbatim accuracy.")
      }
      .padding(12)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(ZCodeTheme.elevatedSurface(colorScheme))
          .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .strokeBorder(ZCodeTheme.hairlineBorder(colorScheme), lineWidth: 0.75)
          )
      )

      Toggle("Don't show this warning again", isOn: $viewModel.dontShowTokenSaverWarningAgain)
        .font(.system(size: 12))

      HStack {
        Spacer()
        Button("Keep Standard Mode") {
          viewModel.cancelEnableTokenSaver()
        }
        .keyboardShortcut(.cancelAction)

        Button("Enable Token Saver") {
          viewModel.confirmEnableTokenSaver()
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
      }
    }
    .padding(20)
    .frame(width: 480)
    .background(ZCodeTheme.canvasBackground(colorScheme))
  }

  private func bulletRow(_ text: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Text("•")
        .foregroundStyle(.secondary)
      Text(text)
        .font(.system(size: 12))
        .foregroundStyle(ZCodeTheme.textSecondary(colorScheme))
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}
