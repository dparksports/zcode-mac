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

private struct ZCodeFontScaleKey: EnvironmentKey {
  static let defaultValue: CGFloat = 1.0
}

public extension EnvironmentValues {
  var zcodeFontScale: CGFloat {
    get { self[ZCodeFontScaleKey.self] }
    set { self[ZCodeFontScaleKey.self] = newValue }
  }
}

public enum RelativeAgeFormatter {
  /// Compact single-token age for sidebar rows (e.g. "now", "13m", "1h", "2d", "3w").
  public static func compact(_ date: Date, now: Date = Date()) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(date)))
    if seconds < 60 { return "now" }
    let minutes = seconds / 60
    if minutes < 60 { return "\(minutes)m" }
    let hours = minutes / 60
    if hours < 24 { return "\(hours)h" }
    let days = hours / 24
    if days < 14 { return "\(days)d" }
    let weeks = days / 7
    if weeks < 8 { return "\(weeks)w" }
    let months = days / 30
    return "\(max(1, months))mo"
  }

  /// Friendly age label for message footers (e.g. "just now", "13m ago", "2h ago", "3d ago").
  public static func ago(_ date: Date, now: Date = Date()) -> String {
    let label = compact(date, now: now)
    return label == "now" ? "just now" : "\(label) ago"
  }
}
