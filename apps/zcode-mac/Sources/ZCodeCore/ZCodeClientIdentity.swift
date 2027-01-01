import Foundation

/// Client identity ZCode Mac presents to Z.AI / BigModel endpoints.
///
/// Mirrors the header set of the installed `ZCode.app` — the client whose credentials and Coding Plan
/// quota are in use — so backend version gating and usage attribution behave as for the official client
/// (upstream `buildZCodeSourceHeadersFromContext`): `User-Agent: ZCode/<appVersion>`,
/// `X-ZCode-App-Version: <appVersion>`, `HTTP-Referer: https://zcode.z.ai`.
/// `X-Title` stays the honest `Z Code@native` (upstream default: `Z Code@electron`).
public enum ZCodeClientIdentity {
  public static let httpReferer = "https://zcode.z.ai"
  public static let sourceTitle = "Z Code@native"
  /// Highest ZCode release this build's wire contract was verified against; used when ZCode.app is absent.
  public static let lastVerifiedZCodeVersion = "4.2.4"
  public static let installedAppBundlePaths = ["/Applications/ZCode.app", "/Applications/ZCode Preview.app"]

  /// Resolved once per process.
  public static let appVersion: String =
    installedAppBundlePaths.lazy.compactMap(installedAppVersion(bundlePath:)).first ?? lastVerifiedZCodeVersion

  /// `CFBundleShortVersionString` of the ZCode bundle at `bundlePath`, or nil when missing or unreadable.
  public static func installedAppVersion(bundlePath: String) -> String? {
    guard let version = Bundle(path: bundlePath)?
      .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    else {
      return nil
    }
    let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  public static var userAgent: String { "ZCode/\(appVersion)" }

  /// Header set attached to every model-API request.
  public static func sourceHeaders(appVersion: String) -> [String: String] {
    [
      "User-Agent": "ZCode/\(appVersion)",
      "X-ZCode-App-Version": appVersion,
      "HTTP-Referer": httpReferer,
      "X-Title": sourceTitle,
    ]
  }
}
