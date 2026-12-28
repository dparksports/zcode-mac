import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct ImageOCRResult: Sendable, Equatable {
  public let fileName: String
  public let width: Int
  public let height: Int
  public let text: String
  public let wasTruncated: Bool
  public let sourceBytes: Int

  public init(
    fileName: String,
    width: Int,
    height: Int,
    text: String,
    wasTruncated: Bool,
    sourceBytes: Int
  ) {
    self.fileName = fileName
    self.width = width
    self.height = height
    self.text = text
    self.wasTruncated = wasTruncated
    self.sourceBytes = sourceBytes
  }
}

public enum NativeImageOCRError: Error, LocalizedError, Sendable {
  case unreadableImage(String)
  case encodeFailed(String)

  public var errorDescription: String? {
    switch self {
    case .unreadableImage(let name):
      return "Unable to decode image '\(name)'. The file may be missing, corrupted, or an unsupported format."
    case .encodeFailed(let name):
      return "Unable to encode image '\(name)' for vision model upload."
    }
  }
}

/// Pure-Swift standalone image OCR & vision-payload normalizer using Apple system frameworks only
/// (`ImageIO`, `Vision`, `CoreGraphics`, `UniformTypeIdentifiers`) — zero Python/Tesseract dependencies.
public enum NativeImageOCR {
  public static let supportedExtensions: Set<String> = [
    "png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "webp", "bmp", "gif",
  ]
  public static let visionNativeExtensions: Set<String> = [
    "png", "jpg", "jpeg", "webp", "gif",
  ]
  public static let defaultMaxOCRDimension: CGFloat = 1800

  public static func isImage(url: URL) -> Bool {
    supportedExtensions.contains(url.pathExtension.lowercased())
  }

  /// Heuristic distinguishing digital screenshots (which OCR cleanly on-device) from camera photos
  /// or scanned documents (which benefit from cloud vision models by default).
  public static func isScreenshot(url: URL) -> Bool {
    let name = url.lastPathComponent.lowercased()
    let screenshotKeywords = ["screenshot", "screen shot", "screen_shot", "cleanshot", "simulator screenshot"]
    if screenshotKeywords.contains(where: { name.contains($0) }) {
      return true
    }

    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
      return false
    }
    let props = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
    let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
    let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
    let png = props[kCGImagePropertyPNGDictionary] as? [CFString: Any]

    let software = ((tiff?[kCGImagePropertyTIFFSoftware] as? String) ?? "") + " "
      + ((png?[kCGImagePropertyPNGSoftware] as? String) ?? "")
    let userComment = (exif?[kCGImagePropertyExifUserComment] as? String) ?? ""
    if software.lowercased().contains("screenshot")
      || software.lowercased().contains("screencapture")
      || userComment.lowercased().contains("screenshot")
    {
      return true
    }

    // macOS/iOS screenshots are PNGs with no camera EXIF hardware tags.
    let ext = url.pathExtension.lowercased()
    if ext == "png" {
      let hasCameraTag =
        (tiff?[kCGImagePropertyTIFFMake] != nil)
        || (tiff?[kCGImagePropertyTIFFModel] != nil)
        || (exif?[kCGImagePropertyExifLensModel] != nil)
        || (exif?[kCGImagePropertyExifFNumber] != nil)
        || (exif?[kCGImagePropertyExifExposureTime] != nil)
        || (exif?[kCGImagePropertyExifISOSpeedRatings] != nil)
      if !hasCameraTag {
        return true
      }
    }

    return false
  }

  public static func mimeType(for url: URL) -> String {
    switch url.pathExtension.lowercased() {
    case "png": return "image/png"
    case "jpg", "jpeg": return "image/jpeg"
    case "heic": return "image/heic"
    case "heif": return "image/heif"
    case "tif", "tiff": return "image/tiff"
    case "webp": return "image/webp"
    case "bmp": return "image/bmp"
    case "gif": return "image/gif"
    default: return "application/octet-stream"
    }
  }

  /// Extracts text from an image file on-device via `ImageIO` (EXIF orientation aware) and `Vision`
  /// (`.accurate`, automatic language detection, Y-proximity row grouping for invoice tables).
  public static func extractText(
    from url: URL,
    maxDimension: CGFloat = defaultMaxOCRDimension,
    maxBytes: Int = 24_000
  ) throws -> ImageOCRResult {
    let fileName = url.lastPathComponent
    guard let cgImage = loadOrientedCGImage(from: url, maxDimension: maxDimension) else {
      throw NativeImageOCRError.unreadableImage(fileName)
    }

    let sourceBytes = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.intValue ?? 0
    let recognized = try NativePDFExtractor.recognizeText(in: cgImage)
      .trimmingCharacters(in: .whitespacesAndNewlines)

    let safeMaxBytes = max(256, maxBytes)
    let rawBody = recognized.isEmpty ? "(no recognizable text detected in image)" : recognized
    let header = "Image OCR: \(fileName) (\(cgImage.width)x\(cgImage.height))"
    let headerBudget = header.utf8.count + 2
    let contentBudget = max(64, safeMaxBytes - headerBudget - 40)

    let wasTruncated = rawBody.utf8.count > contentBudget
    let clipped = wasTruncated ? clipUTF8(rawBody, maxBytes: contentBudget) + "\n… (OCR text truncated)" : rawBody
    let text = "\(header)\n\n\(clipped)"

    return ImageOCRResult(
      fileName: fileName,
      width: cgImage.width,
      height: cgImage.height,
      text: text,
      wasTruncated: wasTruncated,
      sourceBytes: sourceBytes
    )
  }

  /// Returns a vision-API-compatible base64 payload. Standard web formats (`png`, `jpg`, `webp`, `gif`)
  /// under `maxBytes` are passed through untouched; macOS formats (`heic`, `heif`, `tiff`, `bmp`) or
  /// oversized images are transcoded to JPEG via `ImageIO` with EXIF orientation applied.
  public static func encodeForVision(
    url: URL,
    maxDimension: CGFloat = defaultMaxOCRDimension,
    maxBytes: Int = 8_000_000
  ) throws -> AttachedImagePayload {
    let ext = url.pathExtension.lowercased()
    if visionNativeExtensions.contains(ext),
      let data = try? Data(contentsOf: url),
      data.count <= maxBytes
    {
      return AttachedImagePayload(mimeType: mimeType(for: url), base64Data: data.base64EncodedString())
    }

    guard let cgImage = loadOrientedCGImage(from: url, maxDimension: maxDimension) else {
      throw NativeImageOCRError.unreadableImage(url.lastPathComponent)
    }

    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
      output as CFMutableData,
      UTType.jpeg.identifier as CFString,
      1,
      nil
    ) else {
      throw NativeImageOCRError.encodeFailed(url.lastPathComponent)
    }
    let options: [CFString: Any] = [
      kCGImageDestinationLossyCompressionQuality: 0.85,
    ]
    CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
      throw NativeImageOCRError.encodeFailed(url.lastPathComponent)
    }

    return AttachedImagePayload(
      mimeType: "image/jpeg",
      base64Data: (output as Data).base64EncodedString()
    )
  }

  /// Loads an image honoring EXIF orientation using `ImageIO` thumbnail generation.
  static func loadOrientedCGImage(from url: URL, maxDimension: CGFloat) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
      return nil
    }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: max(256, Int(maxDimension.rounded())),
      kCGImageSourceShouldCacheImmediately: true,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }

  private static func clipUTF8(_ text: String, maxBytes: Int) -> String {
    guard text.utf8.count > maxBytes else { return text }
    var total = 0
    var endIndex = text.startIndex
    for idx in text.indices {
      let charBytes = String(text[idx]).utf8.count
      if total + charBytes > maxBytes { break }
      total += charBytes
      endIndex = text.index(after: idx)
    }
    return String(text[..<endIndex])
  }
}
