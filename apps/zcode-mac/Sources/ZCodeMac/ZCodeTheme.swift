import AppKit
import SwiftUI

/// Titanium, Warm Ivory & Coral-Vermilion semantic palette adopted from `fastmark`
/// with Apple HIG contrast and automatic Light/Dark adaptation.
public enum ZCodeTheme {
  /// Signature Coral-Vermilion accent (`#FF453A`).
  public static let accent = Color(red: 1.0, green: 0.271, blue: 0.227)

  public static func canvasBackground(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 0.122, green: 0.129, blue: 0.149) // #1F2126 Titanium Slate
      : Color(red: 0.988, green: 0.984, blue: 0.949) // #FCFBF2 Warm Ivory
  }

  public static func sidebarBackground(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 0.094, green: 0.102, blue: 0.122) // #181A1F Deep Titanium
      : Color(red: 0.949, green: 0.937, blue: 0.902) // #F2EFE6 Warm Paper
  }

  public static func elevatedSurface(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 0.169, green: 0.176, blue: 0.204) // #2B2D34 Elevated Titanium
      : Color(red: 0.949, green: 0.937, blue: 0.902) // #F2EFE6 Elevated Ivory
  }

  public static func inlineCodeBackground(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 0.208, green: 0.220, blue: 0.259) // #353842
      : Color(red: 0.925, green: 0.910, blue: 0.867) // #ECE8DD
  }

  public static func hairlineBorder(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 0.220, green: 0.231, blue: 0.267) // #383B44
      : Color(red: 0.898, green: 0.882, blue: 0.847) // #E5E1D8
  }

  public static func textPrimary(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 0.961, green: 0.953, blue: 0.918) // #F5F3EA Warm Off-White
      : Color(red: 0.180, green: 0.180, blue: 0.200) // #2E2E33 Soft Charcoal
  }

  public static func textSecondary(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 0.639, green: 0.627, blue: 0.588) // #A3A096
      : Color(red: 0.431, green: 0.424, blue: 0.400) // #6E6C66
  }

  public static func textTertiary(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 0.486, green: 0.478, blue: 0.451) // #7C7A73
      : Color(red: 0.549, green: 0.537, blue: 0.502) // #8C8980
  }

  /// Calm Nordic Slate-Blue marker for user prompts on the minimap scrollbar.
  public static func minimapPromptMarker(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 0.431, green: 0.576, blue: 0.722) // #6E93B8
      : Color(red: 0.306, green: 0.455, blue: 0.604) // #4E749A
  }

  /// Neutral frosted thumb tint for the minimap viewport lens.
  public static func minimapLens(_ scheme: ColorScheme) -> Color {
    textPrimary(scheme)
  }

  /// Applies case-insensitive inline highlight styling for active search terms.
  public static func highlightedAttributedString(
    _ plainText: String,
    base: AttributedString? = nil,
    terms: [String],
    scheme: ColorScheme
  ) -> AttributedString {
    var result = base ?? AttributedString(plainText)
    let validTerms = terms
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { $0.count >= 2 }
      .sorted { $0.count > $1.count }
    guard !validTerms.isEmpty else { return result }

    let highlightBg = scheme == .dark
      ? Color(red: 0.96, green: 0.65, blue: 0.14).opacity(0.36)
      : Color(red: 1.00, green: 0.80, blue: 0.20).opacity(0.55)

    for term in validTerms {
      var searchStart = result.startIndex
      while searchStart < result.endIndex,
            let found = result[searchStart..<result.endIndex].range(of: term, options: [.caseInsensitive]) {
        result[found].backgroundColor = highlightBg
        result[found].foregroundColor = textPrimary(scheme)
        searchStart = found.upperBound
      }
    }
    return result
  }
}

private struct ZCodeFontScaleKey: EnvironmentKey {
  static let defaultValue: CGFloat = 1.0
}

private struct ZCodeSearchHighlightTermsKey: EnvironmentKey {
  static let defaultValue: [String] = []
}

public extension EnvironmentValues {
  var zcodeFontScale: CGFloat {
    get { self[ZCodeFontScaleKey.self] }
    set { self[ZCodeFontScaleKey.self] = newValue }
  }

  var zcodeSearchHighlightTerms: [String] {
    get { self[ZCodeSearchHighlightTermsKey.self] }
    set { self[ZCodeSearchHighlightTermsKey.self] = newValue }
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
