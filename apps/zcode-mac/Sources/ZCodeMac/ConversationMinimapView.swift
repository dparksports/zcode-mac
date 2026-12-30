import AppKit
import Observation
import SwiftUI
import ZCodeCore

// MARK: - Model

/// Single source of truth for conversation vertical geometry.
/// Maps message IDs indirectly to normalized `0...1` document ranges so
/// expanding/collapsing `Worked for … ›` traces and streaming responses
/// reposition every user-prompt pill without coupling views to text estimates.
@MainActor
@Observable
final class ConversationLayoutModel {
  struct EntryMeta: Sendable {
    let id: String
    let isUser: Bool
    let isToolHeavy: Bool
    let estimatedHeight: CGFloat
  }

  struct EntryLayout: Identifiable, Equatable, Sendable {
    let id: String
    let isUser: Bool
    let isToolHeavy: Bool
    let startFraction: CGFloat
    let endFraction: CGFloat

    var spanFraction: CGFloat {
      max(0.0, endFraction - startFraction)
    }
  }

  var entries: [EntryLayout] = []
  var scrollFraction: CGFloat = 1.0
  var viewportFraction: CGFloat = 1.0
  var canScroll: Bool = false

  @ObservationIgnored
  var orderedMeta: [EntryMeta] = []

  @ObservationIgnored
  var measuredHeights: [String: CGFloat] = [:]

  @ObservationIgnored
  var observedContentHeight: CGFloat = 0

  @ObservationIgnored
  var observedViewportHeight: CGFloat = 0

  @ObservationIgnored
  private let rowSpacing: CGFloat = 22

  @ObservationIgnored
  private let verticalPadding: CGFloat = 40

  func computedDocumentHeight() -> CGFloat {
    guard !orderedMeta.isEmpty else { return 0 }
    let sumHeights = orderedMeta.reduce(CGFloat(0)) { total, meta in
      total + (measuredHeights[meta.id] ?? meta.estimatedHeight)
    }
    let gaps = rowSpacing * CGFloat(max(0, orderedMeta.count - 1))
    return sumHeights + gaps + verticalPadding
  }

  func recomputeLayout() {
    guard !orderedMeta.isEmpty else {
      if !entries.isEmpty { entries = [] }
      if canScroll { canScroll = false }
      if abs(viewportFraction - 1.0) > 0.002 { viewportFraction = 1.0 }
      return
    }

    let docHeight = max(1, computedDocumentHeight())
    let effectiveTotalHeight = max(docHeight, observedContentHeight)
    let topPad = verticalPadding * 0.5
    var cursorY = topPad
    var nextEntries: [EntryLayout] = []
    nextEntries.reserveCapacity(orderedMeta.count)

    for (index, meta) in orderedMeta.enumerated() {
      let h = max(24, measuredHeights[meta.id] ?? meta.estimatedHeight)
      let start = max(0, min(1, cursorY / docHeight))
      let end = max(start, min(1, (cursorY + h) / docHeight))
      nextEntries.append(
        EntryLayout(
          id: meta.id,
          isUser: meta.isUser,
          isToolHeavy: meta.isToolHeavy,
          startFraction: start,
          endFraction: end
        )
      )
      cursorY += h
      if index < orderedMeta.count - 1 {
        cursorY += rowSpacing
      }
    }

    if entriesChangedSignificantly(nextEntries) {
      entries = nextEntries
    }

    if observedViewportHeight > 0 {
      let maxOffset = max(0, effectiveTotalHeight - observedViewportHeight)
      let newCanScroll = maxOffset > 2
      let newViewportFrac = max(0.06, min(1.0, observedViewportHeight / max(1, effectiveTotalHeight)))
      if canScroll != newCanScroll { canScroll = newCanScroll }
      if abs(viewportFraction - newViewportFrac) > 0.002 {
        viewportFraction = newViewportFrac
      }
    }
  }

  private func entriesChangedSignificantly(_ next: [EntryLayout]) -> Bool {
    guard next.count == entries.count else { return true }
    for (a, b) in zip(entries, next) {
      if a.id != b.id || a.isUser != b.isUser || a.isToolHeavy != b.isToolHeavy {
        return true
      }
      if abs(a.startFraction - b.startFraction) > 0.002 || abs(a.endFraction - b.endFraction) > 0.002 {
        return true
      }
    }
    return false
  }
}

// MARK: - Controller

/// Mediates between timeline row measurements, `NSScrollView` bounds/frame events,
/// and `ConversationMinimapView` taps/drags so neither view couples directly to the other.
@MainActor
final class ConversationScrollController {
  let model = ConversationLayoutModel()

  private weak var scrollView: NSScrollView?
  private var onDocumentViewChanged: ((NSView?) -> Void)?

  func setDocumentViewChangeHandler(_ handler: @escaping (NSView?) -> Void) {
    onDocumentViewChanged = handler
  }

  /// Clears cached row heights from any previous conversation and immediately seeds
  /// estimated layout ranges so markers and the viewport lens populate on frame 0.
  func resetAndSeed(messages: [ChatMessage], isStreamingActive: Bool, streamingTextLength: Int) {
    model.measuredHeights.removeAll(keepingCapacity: true)
    model.scrollFraction = 1.0
    syncMessages(
      messages,
      isStreamingActive: isStreamingActive,
      streamingTextLength: streamingTextLength
    )
    DispatchQueue.main.async { [weak self] in
      self?.refreshViewportMetrics()
    }
  }

  func syncMessages(_ messages: [ChatMessage], isStreamingActive: Bool, streamingTextLength: Int) {
    var meta: [ConversationLayoutModel.EntryMeta] = messages.map { msg in
      let chars = max(40, msg.text.count)
      let toolBonus = msg.toolCalls.count * 120
      let estHeight: CGFloat
      if msg.role == .user {
        let lines = max(1, Int(ceil(Double(chars) / 68.0)))
        estHeight = min(220, CGFloat(36 + lines * 20))
      } else {
        estHeight = min(680, max(72, CGFloat(48 + (chars + toolBonus) / 6)))
      }
      return ConversationLayoutModel.EntryMeta(
        id: msg.id,
        isUser: msg.role == .user,
        isToolHeavy: !msg.toolCalls.isEmpty,
        estimatedHeight: estHeight
      )
    }

    if isStreamingActive {
      let estStream = min(560, max(64, CGFloat(48 + max(60, streamingTextLength) / 6)))
      meta.append(
        ConversationLayoutModel.EntryMeta(
          id: "streaming-active-turn",
          isUser: false,
          isToolHeavy: false,
          estimatedHeight: estStream
        )
      )
    }

    let validIDs = Set(meta.map(\.id))
    model.measuredHeights = model.measuredHeights.filter { validIDs.contains($0.key) }
    model.orderedMeta = meta
    model.recomputeLayout()
    refreshViewportMetrics()
  }

  func reportRowHeight(id: String, height: CGFloat) {
    guard height > 0 else { return }
    let existing = model.measuredHeights[id]
    if let existing, abs(existing - height) <= 1.0 {
      return
    }
    model.measuredHeights[id] = height
    model.recomputeLayout()
    refreshViewportMetrics()
  }

  func attach(_ newScrollView: NSScrollView?) {
    guard scrollView !== newScrollView else {
      refreshViewportMetrics()
      return
    }
    scrollView = newScrollView
    refreshViewportMetrics()
  }

  func refreshViewportMetrics() {
    guard let scrollView, let docView = scrollView.documentView else { return }
    onDocumentViewChanged?(docView)

    let clipView = scrollView.contentView
    let visibleHeight = clipView.bounds.height
    let docHeight = docView.frame.height
    guard visibleHeight > 0 else { return }

    model.observedViewportHeight = visibleHeight
    model.observedContentHeight = max(docHeight, model.computedDocumentHeight())

    let effectiveDocHeight = max(docHeight, model.computedDocumentHeight())
    let actualMaxOffset = max(0, docHeight - visibleHeight)
    let newCanScroll = (effectiveDocHeight - visibleHeight) > 2
    let newViewportFraction = max(0.06, min(1.0, visibleHeight / max(1, effectiveDocHeight)))

    let newScrollFraction: CGFloat
    if actualMaxOffset > 2 {
      let rawY = clipView.bounds.origin.y
      let normalized = docView.isFlipped ? (rawY / actualMaxOffset) : ((actualMaxOffset - rawY) / actualMaxOffset)
      newScrollFraction = max(0.0, min(1.0, normalized))
    } else if newCanScroll {
      newScrollFraction = model.scrollFraction
    } else {
      newScrollFraction = 1.0
    }

    if model.canScroll != newCanScroll { model.canScroll = newCanScroll }
    if abs(model.viewportFraction - newViewportFraction) > 0.002 {
      model.viewportFraction = newViewportFraction
    }
    if abs(model.scrollFraction - newScrollFraction) > 0.001 {
      model.scrollFraction = newScrollFraction
    }
  }

  func hitTestEntryID(atNormalizedY normY: CGFloat) -> String? {
    let entries = model.entries
    guard !entries.isEmpty else { return nil }
    let clamped = max(0, min(1, normY))

    // Prefer an exact hit inside a rendered user pill (small targets get a subtle ±0.015 pad)
    for entry in entries where entry.isUser {
      if clamped >= entry.startFraction - 0.015 && clamped <= entry.endFraction + 0.015 {
        return entry.id
      }
    }

    // Otherwise match the entry whose normalized range contains this coordinate
    if let match = entries.first(where: { clamped >= $0.startFraction && clamped <= $0.endFraction }) {
      return match.id
    }

    // Closest entry center as fallback (e.g. clicking inside top/bottom padding)
    return entries.min(by: { a, b in
      let centerA = (a.startFraction + a.endFraction) * 0.5
      let centerB = (b.startFraction + b.endFraction) * 0.5
      return abs(centerA - clamped) < abs(centerB - clamped)
    })?.id
  }

  @discardableResult
  func scrub(to fraction: CGFloat) -> Bool {
    let clamped = max(0.0, min(1.0, fraction))
    model.scrollFraction = clamped

    guard let scrollView, let docView = scrollView.documentView else { return false }
    let clipView = scrollView.contentView
    let visibleHeight = clipView.bounds.height
    let docHeight = docView.frame.height
    let maxOffset = max(0, docHeight - visibleHeight)
    guard maxOffset > 2 else { return false }

    let targetY = docView.isFlipped ? (clamped * maxOffset) : ((1.0 - clamped) * maxOffset)
    clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: targetY))
    scrollView.reflectScrolledClipView(clipView)
    return true
  }

  func handleTap(atY y: CGFloat, mapRect: CGRect, scrollToID: (String) -> Void) {
    let innerTop = mapRect.minY + 8
    let innerH = max(1, mapRect.height - 16)
    let normY = max(0, min(1, (y - innerTop) / innerH))
    if let targetID = hitTestEntryID(atNormalizedY: normY) {
      model.scrollFraction = normY
      scrollToID(targetID)
    }
  }

  func handleDrag(atY y: CGFloat, mapRect: CGRect, lensHeight: CGFloat, scrollToID: (String) -> Void) {
    let usableTrack = max(1, mapRect.height - lensHeight)
    let frac = max(0, min(1, (y - mapRect.minY - lensHeight * 0.5) / usableTrack))
    if !scrub(to: frac) {
      handleTap(atY: y, mapRect: mapRect, scrollToID: scrollToID)
    }
  }
}

// MARK: - ScrollView Observer View

/// Zero-dependency macOS 14+ observer attached inside `ScrollView` content
/// to track live `NSScrollView` bounds and document height changes.
struct ConversationScrollObserver: NSViewRepresentable {
  let controller: ConversationScrollController

  func makeCoordinator() -> Coordinator {
    Coordinator(controller: controller)
  }

  func makeNSView(context: Context) -> ProbeView {
    let view = ProbeView()
    view.onAttach = { [weak coordinator = context.coordinator] probe in
      coordinator?.resolveAndObserve(from: probe)
    }
    return view
  }

  func updateNSView(_ nsView: ProbeView, context: Context) {
    context.coordinator.controller = controller
    context.coordinator.resolveAndObserve(from: nsView)
  }

  static func dismantleNSView(_ nsView: ProbeView, coordinator: Coordinator) {
    coordinator.stopObserving()
  }

  final class ProbeView: NSView {
    var onAttach: ((NSView) -> Void)?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      onAttach?(self)
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.onAttach?(self)
      }
    }

    override func viewDidMoveToSuperview() {
      super.viewDidMoveToSuperview()
      onAttach?(self)
    }
  }

  @MainActor
  final class Coordinator: NSObject {
    var controller: ConversationScrollController
    private weak var observedScrollView: NSScrollView?
    private weak var observedDocumentView: NSView?
    private var boundsToken: NSObjectProtocol?
    private var frameToken: NSObjectProtocol?

    init(controller: ConversationScrollController) {
      self.controller = controller
      super.init()
      controller.setDocumentViewChangeHandler { [weak self] newDocView in
        self?.observeDocumentView(newDocView)
      }
    }

    func resolveAndObserve(from view: NSView) {
      let found: NSScrollView? = {
        if let direct = view.enclosingScrollView { return direct }
        var cursor: NSView? = view.superview
        while let current = cursor {
          if let sv = current as? NSScrollView { return sv }
          cursor = current.superview
        }
        return nil
      }()
      observe(found)
    }

    private func observe(_ scrollView: NSScrollView?) {
      guard observedScrollView !== scrollView else {
        observeDocumentView(scrollView?.documentView)
        controller.refreshViewportMetrics()
        return
      }
      stopObserving()
      observedScrollView = scrollView

      guard let scrollView else {
        controller.attach(nil)
        return
      }

      let controllerRef = controller
      let clipView = scrollView.contentView
      clipView.postsBoundsChangedNotifications = true
      boundsToken = NotificationCenter.default.addObserver(
        forName: NSView.boundsDidChangeNotification,
        object: clipView,
        queue: .main
      ) { [weak controllerRef] _ in
        Task { @MainActor in
          controllerRef?.refreshViewportMetrics()
        }
      }

      observeDocumentView(scrollView.documentView)
      controller.attach(scrollView)
    }

    private func observeDocumentView(_ docView: NSView?) {
      guard observedDocumentView !== docView else { return }
      if let frameToken {
        NotificationCenter.default.removeObserver(frameToken)
        self.frameToken = nil
      }
      observedDocumentView = docView
      guard let docView else { return }

      let controllerRef = controller
      docView.postsFrameChangedNotifications = true
      frameToken = NotificationCenter.default.addObserver(
        forName: NSView.frameDidChangeNotification,
        object: docView,
        queue: .main
      ) { [weak controllerRef] _ in
        Task { @MainActor in
          controllerRef?.refreshViewportMetrics()
        }
      }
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
      observedDocumentView = nil
    }
  }
}

// MARK: - Minimap View (Pure Presentation)

@MainActor
@Observable
private final class MinimapInteractionState {
  var isDragging: Bool = false
  var isHovering: Bool = false
}

/// Slim right-side conversation minimap inspired by `fastmark`'s `MinimapCanvasView`,
/// replacing the standard vertical scrollbar via `ConversationLayoutModel` + `ConversationScrollController`.
struct ConversationMinimapView: View {
  @Environment(\.colorScheme) private var colorScheme
  let controller: ConversationScrollController
  let onSelectTarget: (String) -> Void

  private let interactionState = MinimapInteractionState()

  var body: some View {
    let model = controller.model
    let items = model.entries

    GeometryReader { geo in
      let cardInsetX: CGFloat = 8
      let cardInsetY: CGFloat = 12
      let mapRect = CGRect(
        x: cardInsetX,
        y: cardInsetY,
        width: max(12, geo.size.width - cardInsetX * 2),
        height: max(24, geo.size.height - cardInsetY * 2)
      )
      let lensH = max(24, min(mapRect.height, mapRect.height * model.viewportFraction))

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

        for entry in items {
          let y = innerTop + entry.startFraction * innerH
          let rawH = entry.spanFraction * innerH
          let h = max(3.5, rawH)

          if entry.isUser {
            // Right-aligned Nordic Slate-Blue pill anchored to the prompt's real normalized Y
            let pillW = max(10, innerW * 0.64)
            let pillH = min(max(4.5, h), 9)
            let pillRect = CGRect(x: innerX + innerW - pillW, y: y, width: pillW, height: pillH)
            ctx.fill(
              Path(roundedRect: pillRect, cornerRadius: 2.2),
              with: .color(ZCodeTheme.minimapPromptMarker(colorScheme).opacity(interactionState.isHovering || interactionState.isDragging ? 0.90 : 0.72))
            )
          } else {
            // Multi-line abstract prose silhouette sized by the row's real measured height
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
        }

        // Translucent neutral frosted viewport thumb lens (always visible when content overflows)
        if model.canScroll {
          let maxLensY = max(0, mapRect.height - lensH)
          let lensY = mapRect.minY + model.scrollFraction * maxLensY
          let lensRect = CGRect(x: mapRect.minX + 2, y: lensY, width: mapRect.width - 4, height: lensH)
          let lensPath = Path(roundedRect: lensRect, cornerRadius: 6)
          let lensColor = ZCodeTheme.minimapLens(colorScheme)
          ctx.fill(
            lensPath,
            with: .color(lensColor.opacity(interactionState.isDragging ? 0.13 : (interactionState.isHovering ? 0.10 : 0.07)))
          )
          ctx.stroke(
            lensPath,
            with: .color(lensColor.opacity(interactionState.isDragging ? 0.40 : 0.22)),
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
            let distance = hypot(
              value.location.x - value.startLocation.x,
              value.location.y - value.startLocation.y
            )
            if distance > 4 {
              interactionState.isDragging = true
              controller.handleDrag(
                atY: value.location.y,
                mapRect: mapRect,
                lensHeight: lensH,
                scrollToID: onSelectTarget
              )
            }
          }
          .onEnded { value in
            let distance = hypot(
              value.location.x - value.startLocation.x,
              value.location.y - value.startLocation.y
            )
            if distance <= 4 {
              controller.handleTap(
                atY: value.location.y,
                mapRect: mapRect,
                scrollToID: onSelectTarget
              )
            }
            interactionState.isDragging = false
          }
      )
      .help("Click a prompt marker to jump, or drag to scroll")
    }
    .frame(width: 54)
  }
}
