import AppKit
import SwiftUI

/// High-contrast semantic palette matching the near-black `#0C0D10` center canvas
/// and `#141519` deep-slate sidebar in Dark mode while preserving crisp native macOS Light mode.
public enum ZCodeTheme {
  public static func canvasBackground(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 12.0 / 255.0, green: 13.0 / 255.0, blue: 16.0 / 255.0) // #0C0D10
      : Color(nsColor: .textBackgroundColor)
  }

  public static func sidebarBackground(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 20.0 / 255.0, green: 21.0 / 255.0, blue: 25.0 / 255.0) // #141519
      : Color(nsColor: .windowBackgroundColor)
  }

  public static func elevatedSurface(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 23.0 / 255.0, green: 24.0 / 255.0, blue: 30.0 / 255.0) // #17181E
      : Color(nsColor: .controlBackgroundColor)
  }

  public static func hairlineBorder(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color.white.opacity(0.08)
      : Color.primary.opacity(0.10)
  }
}
