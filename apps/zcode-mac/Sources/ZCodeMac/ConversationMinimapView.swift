import AppKit
import Observation
import SwiftUI
import ZCodeCore

/// Live two-way scroll synchronizer bridging SwiftUI's underlying `NSScrollView`
/// to `ConversationMinimapView` without triggering timeline row re-diffs.
@MainActor
@Observable
final class ConversationScrollSync {
  var scrollFraction: CGFloat = 1.0
  var viewportFraction: CGFloat = 1.0
  var canScroll: Bool = false

  @ObservationIgnored
  weak var scrollView: NSScrollView?

  func attach(_ newScrollView: NSScrollView?) {
    guard scrollView !== newScrollView else { return }
    scrollView = newScrollView
    refreshMetrics()
  }

  func refreshMetrics() {
    guard let scrollView, let docView = scrollView.documentView else { return }
    let clipView = scrollView.contentView
    let visibleHeight = clipView.bounds.height
    let docHeight = docView.frame.height
    guard visibleHeight > 0, docHeight > 0 else { return }

    let maxOffset = max(0, docHeight - visibleHeight)
    let newCanScroll = maxOffset > 2
    let newViewportFraction = max(0.04, min(1.0, visibleHeight / docHeight))
    let rawY = clipView.bounds.origin.y
    let newScrollFraction: CGFloat
    if newCanScroll {
      let normalized = docView.isFlipped ? (rawY / maxOffset) : ((maxOffset - rawY) / maxOffset)
      newScrollFraction = max(0.0, min(1.0, normalized))
    } else {
      newScrollFraction = 1.0
    }

    if canScroll != newCanScroll { canScroll = newCanScroll }
    if abs(viewportFraction - newViewportFraction) > 0.002 {
      viewportFraction = newViewportFraction
    }
    if abs(scrollFraction - newScrollFraction) > 0.001 {
      scrollFraction = newScrollFraction
    }
  }

  @discardableResult
  func scrub(to fraction: CGFloat) -> Bool {
    let clamped = max(0.0, min(1.0, fraction))
    scrollFraction = clamped

    guard let scrollView, let docView = scrollView.documentView else { return false }
    let clipView = scrollView.contentView
    let visibleHeight = clipView.bounds.height
    let docHeight = docView.frame.height
    let maxOffset = max(0, docHeight - visibleHeight)
    guard maxOffset > 0 else { return true }

    let targetY = docView.isFlipped ? (clamped * maxOffset) : ((1.0 - clamped) * maxOffset)
    clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: targetY))
    scrollView.reflectScrolledClipView(clipView)
    return true
  }
}

/// Zero-dependency macOS 14+ observer attached inside `ScrollView` content
/// to track live `NSScrollView` bounds and document height changes at 120Hz.
struct ConversationScrollObserver: NSViewRepresentable {
  let sync: ConversationScrollSync

  func makeCoordinator() -> Coordinator {
    Coordinator(sync: sync)
  }

  func makeNSView(context: Context) -> ProbeView {
    let view = ProbeView()
    view.onAttach = { [weak coordinator = context.coordinator] scrollView in
      coordinator?.observe(scrollView)
    }
    return view
  }

  func updateNSView(_ nsView: ProbeView, context: Context) {
    context.coordinator.sync = sync
    if let scrollView = nsView.enclosingScrollView {
      context.coordinator.observe(scrollView)
    }
  }

  static func dismantleNSView(_ nsView: ProbeView, coordinator: Coordinator) {
    coordinator.stopObserving()
  }

  final class ProbeView: NSView {
    var onAttach: ((NSScrollView?) -> Void)?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      onAttach?(enclosingScrollView)
    }

    override func viewDidMoveToSuperview() {
      super.viewDidMoveToSuperview()
      onAttach?(enclosingScrollView)
    }
  }

  @MainActor
  final class Coordinator: NSObject {
    var sync: ConversationScrollSync
    private weak var observedScrollView: NSScrollView?
    private var boundsToken: NSObjectProtocol?
    private var frameToken: NSObjectProtocol?

    init(sync: ConversationScrollSync) {
      self.sync = sync
    }

    func observe(_ scrollView: NSScrollView?) {
      guard observedScrollView !== scrollView else { return }
      stopObserving()
      observedScrollView = scrollView

      guard let scrollView else {
        sync.attach(nil)
        return
      }

      let syncRef = sync
      let clipView = scrollView.contentView
      clipView.postsBoundsChangedNotifications = true
      boundsToken = NotificationCenter.default.addObserver(
        forName: NSView.boundsDidChangeNotification,
        object: clipView,
        queue: .main
      ) { [weak syncRef] _ in
        Task { @MainActor in
          syncRef?.refreshMetrics()
        }
      }

      if let docView = scrollView.documentView {
        docView.postsFrameChangedNotifications = true
        frameToken = NotificationCenter.default.addObserver(
          forName: NSView.frameDidChangeNotification,
          object: docView,
          queue: .main
        ) { [weak syncRef] _ in
          Task { @MainActor in
            syncRef?.refreshMetrics()
          }
        }
      }

      sync.attach(scrollView)
    }

    func stopObserving() {
      if let boundsToken {
        NotificationCenter.default.removeObserver(boundsToken)
        self.boundsToken = nil
      }
      if let frameToken {
        NotificationCenter.default.removeObserver(frameToken)
        self.frameToken = nil
      }
      observedScrollView = nil
    }
  }
}

/// Slim right-side conversation minimap inspired by `fastmark`'s `MinimapCanvasView`,
/// replacing the standard macOS vertical scrollbar with live two-way sync and scrubbing.
@MainActor
@Observable
private final class MinimapInteractionState {
  var isDragging: Bool = false
  var isHovering: Bool = false
}

struct ConversationMinimapView: View {
  @Environment(\.colorScheme) private var colorScheme
  let messages: [ChatMessage]
  let isStreamingActive: Bool
  let streamingTextLength: Int
  let scrollSync: ConversationScrollSync
  let onSelectTarget: (String) -> Void

  private let interactionState = MinimapInteractionState()

  private struct MinimapEntry: Identifiable {
    let id: String
    let isUser: Bool
    let isToolHeavy: Bool
    let weight: CGFloat
  }

  private var entries: [MinimapEntry] {
    var list: [MinimapEntry] = messages.map { msg in
      let chars = max(40, msg.text.count)
      let toolBonus = msg.toolCalls.count * 120
      let rawWeight = CGFloat(min(1800, chars + toolBonus)) / 240.0
      return MinimapEntry(
        id: msg.id,
        isUser: msg.role == .user,
        isToolHeavy: !msg.toolCalls.isEmpty,
        weight: max(0.35, min(3.2, rawWeight))
      )
    }
    if isStreamingActive {
      list.append(
        MinimapEntry(
          id: "streaming-active-turn",
          isUser: false,
          isToolHeavy: false,
          weight: max(0.6, min(2.4, CGFloat(max(80, streamingTextLength)) / 240.0))
        )
      )
    }
    return list
  }

  var body: some View {
    let items = entries
    GeometryReader { geo in
      let cardInsetX: CGFloat = 8
      let cardInsetY: CGFloat = 12
      let mapRect = CGRect(
        x: cardInsetX,
        y: cardInsetY,
        width: max(12, geo.size.width - cardInsetX * 2),
        height: max(24, geo.size.height - cardInsetY * 2)
      )
      let lensH = max(24, min(mapRect.height, mapRect.height * scrollSync.viewportFraction))

      Canvas { ctx, _ in
        // Paper / Titanium minimap card backdrop
        let cardPath = Path(roundedRect: mapRect, cornerRadius: 8)
        ctx.fill(
          cardPath,
          with: .color(ZCodeTheme.elevatedSurface(colorScheme).opacity(colorScheme == .dark ? 0.55 : 0.72))
        )
        ctx.stroke(cardPath, with: .color(ZCodeTheme.hairlineBorder(colorScheme)), lineWidth: 0.75)

        guard !items.isEmpty else { return }

        let innerX = mapRect.minX + 6
        let innerW = max(8, mapRect.width - 12)
        let innerTop = mapRect.minY + 8
        let innerH = max(12, mapRect.height - 16)
        let gap: CGFloat = 3.5
        let totalWeight = items.reduce(CGFloat(0)) { $0 + $1.weight }
        let usableH = max(8, innerH - gap * CGFloat(max(0, items.count - 1)))

        var y = innerTop
        for entry in items {
          let h = max(3.5, (entry.weight / max(0.01, totalWeight)) * usableH)
          if entry.isUser {
            // Right-aligned vermilion accent pill for user prompts
            let pillW = max(10, innerW * 0.64)
            let pillRect = CGRect(x: innerX + innerW - pillW, y: y, width: pillW, height: min(h, 9))
            ctx.fill(
              Path(roundedRect: pillRect, cornerRadius: 2.2),
              with: .color(ZCodeTheme.accent.opacity(interactionState.isHovering || interactionState.isDragging ? 0.90 : 0.72))
            )
          } else {
            // Multi-line abstract prose silhouette + subtle tool-block tint
            let lineStep: CGFloat = 4.2
            let lineCount = max(1, Int(h / lineStep))
            let baseColor = entry.isToolHeavy
              ? ZCodeTheme.textTertiary(colorScheme).opacity(0.60)
              : ZCodeTheme.textSecondary(colorScheme).opacity(colorScheme == .dark ? 0.52 : 0.45)

            for lineIdx in 0..<lineCount {
              let ly = y + CGFloat(lineIdx) * lineStep
              if ly + 2.2 > y + h { break }
              let frac: CGFloat = (lineIdx == lineCount - 1 && lineCount > 1) ? 0.62 : 0.92
              let lineRect = CGRect(x: innerX, y: ly, width: innerW * frac, height: 2.0)
              ctx.fill(Path(roundedRect: lineRect, cornerRadius: 1), with: .color(baseColor))
            }
          }
          y += h + gap
        }

        // Translucent viewport thumb lens (shown only when content overflows)
        if scrollSync.canScroll {
          let maxLensY = max(0, mapRect.height - lensH)
          let lensY = mapRect.minY + scrollSync.scrollFraction * maxLensY
          let lensRect = CGRect(x: mapRect.minX + 2, y: lensY, width: mapRect.width - 4, height: lensH)
          let lensPath = Path(roundedRect: lensRect, cornerRadius: 6)
          ctx.fill(
            lensPath,
            with: .color(ZCodeTheme.accent.opacity(interactionState.isDragging ? 0.18 : (interactionState.isHovering ? 0.12 : 0.08)))
          )
          ctx.stroke(
            lensPath,
            with: .color(ZCodeTheme.accent.opacity(interactionState.isDragging ? 0.68 : 0.38)),
            lineWidth: interactionState.isDragging ? 1.25 : 0.9
          )
        }
      }
      .contentShape(Rectangle())
      .onHover { hovering in
        interactionState.isHovering = hovering
      }
      .gesture(
        DragGesture(minimumDistance: 0)
          .onChanged { value in
            interactionState.isDragging = true
            scrub(toY: value.location.y, mapRect: mapRect, lensHeight: lensH, items: items)
          }
          .onEnded { _ in
            interactionState.isDragging = false
          }
      )
      .help("Click or drag to scroll through conversation")
    }
    .frame(width: 54)
  }

  private func scrub(toY y: CGFloat, mapRect: CGRect, lensHeight: CGFloat, items: [MinimapEntry]) {
    guard !items.isEmpty else { return }
    let usableTrack = max(1, mapRect.height - lensHeight)
    let frac = max(0, min(1, (y - mapRect.minY - lensHeight * 0.5) / usableTrack))
    if !scrollSync.scrub(to: frac) {
      let idx = min(items.count - 1, max(0, Int(round(frac * CGFloat(items.count - 1)))))
      onSelectTarget(items[idx].id)
    }
  }
}
