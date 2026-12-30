import SwiftUI
import ZCodeCore

/// Slim left-side conversation minimap inspired by `fastmark`'s `MinimapCanvasView`.
/// Displays a proportional abstract silhouette of messages and supports click/drag scrubbing.
@MainActor
@Observable
private final class MinimapViewState {
  var selectedFraction: CGFloat = 1.0
  var isDragging: Bool = false
  var isHovering: Bool = false
}

struct ConversationMinimapView: View {
  @Environment(\.colorScheme) private var colorScheme
  let messages: [ChatMessage]
  let isStreamingActive: Bool
  let streamingTextLength: Int
  let onSelectTarget: (String) -> Void

  private let viewState = MinimapViewState()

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
              with: .color(ZCodeTheme.accent.opacity(viewState.isHovering || viewState.isDragging ? 0.90 : 0.72))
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

        // Translucent viewport thumb lens
        let lensH = max(24, min(mapRect.height * 0.34, mapRect.height * (4.0 / max(4.0, CGFloat(items.count)))))
        let maxLensY = max(0, mapRect.height - lensH)
        let lensY = mapRect.minY + viewState.selectedFraction * maxLensY
        let lensRect = CGRect(x: mapRect.minX + 2, y: lensY, width: mapRect.width - 4, height: lensH)
        let lensPath = Path(roundedRect: lensRect, cornerRadius: 6)
        ctx.fill(
          lensPath,
          with: .color(ZCodeTheme.accent.opacity(viewState.isDragging ? 0.18 : (viewState.isHovering ? 0.12 : 0.08)))
        )
        ctx.stroke(
          lensPath,
          with: .color(ZCodeTheme.accent.opacity(viewState.isDragging ? 0.68 : 0.38)),
          lineWidth: viewState.isDragging ? 1.25 : 0.9
        )
      }
      .contentShape(Rectangle())
      .onHover { hovering in
        viewState.isHovering = hovering
      }
      .gesture(
        DragGesture(minimumDistance: 0)
          .onChanged { value in
            viewState.isDragging = true
            scrub(toY: value.location.y, mapRect: mapRect, items: items)
          }
          .onEnded { _ in
            viewState.isDragging = false
          }
      )
      .help("Click or drag to jump through conversation")
    }
    .frame(width: 54)
    .onChange(of: messages.count) { _, _ in
      viewState.selectedFraction = 1.0
    }
  }

  private func scrub(toY y: CGFloat, mapRect: CGRect, items: [MinimapEntry]) {
    guard !items.isEmpty else { return }
    let frac = max(0, min(1, (y - mapRect.minY) / max(1, mapRect.height)))
    viewState.selectedFraction = frac
    let idx = min(items.count - 1, max(0, Int(round(frac * CGFloat(items.count - 1)))))
    onSelectTarget(items[idx].id)
  }
}
