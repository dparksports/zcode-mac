import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

public struct OCRRecognitionOutput: Sendable, Equatable {
  public let text: String
  public let meanConfidence: Float
  public let lowConfidenceRatio: Float
  public let hasLowConfidenceNumericLine: Bool
  public let lineCount: Int
  public let nonWhitespaceCount: Int

  public init(
    text: String,
    meanConfidence: Float,
    lowConfidenceRatio: Float,
    hasLowConfidenceNumericLine: Bool,
    lineCount: Int,
    nonWhitespaceCount: Int
  ) {
    self.text = text
    self.meanConfidence = meanConfidence
    self.lowConfidenceRatio = lowConfidenceRatio
    self.hasLowConfidenceNumericLine = hasLowConfidenceNumericLine
    self.lineCount = lineCount
    self.nonWhitespaceCount = nonWhitespaceCount
  }

  /// True when local Vision OCR output is clean and confident enough to skip cloud vision escalation.
  public var isCleanLocalOCR: Bool {
    guard nonWhitespaceCount >= 32, lineCount > 0 else { return false }
    guard meanConfidence >= 0.90 else { return false }
    guard lowConfidenceRatio <= 0.10 else { return false }
    guard !hasLowConfidenceNumericLine else { return false }
    return NativePDFExtractor.passesTextSanityCheck(text)
  }
}

public struct PDFExtractionResult: Sendable, Equatable {
  public let pageCount: Int
  public let startPage: Int
  public let endPage: Int
  public let ocrPagesCount: Int
  public let ocrPageNumbers: [Int]
  public let cloudVisionPageNumbers: [Int]
  public let text: String
  public let wasTruncated: Bool
  public let isEncrypted: Bool
  public let sourceBytes: Int

  public init(
    pageCount: Int,
    startPage: Int,
    endPage: Int,
    ocrPagesCount: Int,
    ocrPageNumbers: [Int] = [],
    cloudVisionPageNumbers: [Int] = [],
    text: String,
    wasTruncated: Bool,
    isEncrypted: Bool,
    sourceBytes: Int
  ) {
    self.pageCount = pageCount
    self.startPage = startPage
    self.endPage = endPage
    self.ocrPagesCount = ocrPagesCount
    self.ocrPageNumbers = ocrPageNumbers
    self.cloudVisionPageNumbers = cloudVisionPageNumbers
    self.text = text
    self.wasTruncated = wasTruncated
    self.isEncrypted = isEncrypted
    self.sourceBytes = sourceBytes
  }
}

public enum NativePDFExtractorError: Error, LocalizedError, Sendable {
  case unreadableDocument(String)
  case encryptedDocument(String)
  case invalidPageRange(start: Int, pageCount: Int)
  case emptyDocument(String)

  public var errorDescription: String? {
    switch self {
    case .unreadableDocument(let name):
      return "Unable to open PDF '\(name)'. The file may be missing or corrupted."
    case .encryptedDocument(let name):
      return "PDF '\(name)' is password-protected/encrypted and cannot be read without unlocking."
    case .invalidPageRange(let start, let pageCount):
      return "Requested start page \(start) is past the end of the PDF (\(pageCount) page\(pageCount == 1 ? "" : "s"))."
    case .emptyDocument(let name):
      return "PDF '\(name)' contains 0 pages."
    }
  }
}

/// Pure-Swift PDF text extraction + automatic on-device Vision OCR fallback for scanned PDFs.
/// Uses Apple system frameworks only (`PDFKit`, `Vision`, `CoreGraphics`) — zero Python/Poppler deps.
public enum NativePDFExtractor {
  private static let minEmbeddedNonWhitespaceChars = 16
  private static let defaultMaxOCRDimension: CGFloat = 1800

  public static func isPDF(url: URL) -> Bool {
    url.pathExtension.lowercased() == "pdf"
  }

  /// Extracts selectable text page-by-page via `PDFKit`, automatically falling back to
  /// accurate on-device `Vision` OCR for pages with empty or image-only text layers.
  public static func extractText(
    from url: URL,
    startPage: Int = 1,
    maxPages: Int = 20,
    maxBytes: Int = 24_000,
    enableOCR: Bool = true
  ) throws -> PDFExtractionResult {
    let fileName = url.lastPathComponent
    guard let document = PDFDocument(url: url) else {
      throw NativePDFExtractorError.unreadableDocument(fileName)
    }

    var wasEncrypted = document.isLocked
    if document.isLocked {
      guard document.unlock(withPassword: "") else {
        throw NativePDFExtractorError.encryptedDocument(fileName)
      }
      wasEncrypted = true
    }

    let pageCount = document.pageCount
    guard pageCount > 0 else {
      throw NativePDFExtractorError.emptyDocument(fileName)
    }

    let safeStart = max(1, startPage)
    guard safeStart <= pageCount else {
      throw NativePDFExtractorError.invalidPageRange(start: safeStart, pageCount: pageCount)
    }

    let safeMaxPages = max(1, maxPages)
    let requestedEnd = min(pageCount, safeStart + safeMaxPages - 1)
    let safeMaxBytes = max(512, maxBytes)
    let sourceBytes = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.intValue ?? 0

    var pageBlocks: [String] = []
    var ocrPagesCount = 0
    var ocrPageNumbers: [Int] = []
    var cloudVisionPageNumbers: [Int] = []
    var usedBytes = 0
    var actualEnd = safeStart
    var wasTruncated = false

    // Reserve space for header and optional truncation footer.
    let footerReserve = 140
    let bodyBudget = max(256, safeMaxBytes - footerReserve)

    for pageNumber in safeStart...requestedEnd {
      guard let page = document.page(at: pageNumber - 1) else { continue }
      let embedded = normalizeText(page.string ?? "")
      var pageText = embedded
      var usedOCR = false
      var needsCloudVision = false

      if enableOCR && !isCleanEmbeddedText(embedded) {
        if let cgImage = renderPageImage(page, maxDimension: defaultMaxOCRDimension),
          let ocrOutput = try? recognizeWithConfidence(in: cgImage)
        {
          let normalizedOCR = normalizeText(ocrOutput.text)
          if nonWhitespaceCount(normalizedOCR) >= nonWhitespaceCount(embedded) || nonWhitespaceCount(embedded) < minEmbeddedNonWhitespaceChars {
            pageText = normalizedOCR
            usedOCR = true
            ocrPagesCount += 1
            ocrPageNumbers.append(pageNumber)
            if !ocrOutput.isCleanLocalOCR {
              needsCloudVision = true
              cloudVisionPageNumbers.append(pageNumber)
            }
          }
        } else if nonWhitespaceCount(embedded) < minEmbeddedNonWhitespaceChars {
          needsCloudVision = true
          cloudVisionPageNumbers.append(pageNumber)
        }
      }

      if pageText.isEmpty {
        pageText = "(no selectable text or recognizable OCR content on this page)"
      }

      let label: String
      if usedOCR && needsCloudVision {
        label = "--- Page \(pageNumber) of \(pageCount) (OCR · review) ---"
      } else if usedOCR {
        label = "--- Page \(pageNumber) of \(pageCount) (OCR) ---"
      } else {
        label = "--- Page \(pageNumber) of \(pageCount) ---"
      }
      let section = "\(label)\n\(pageText)"
      let separatorBytes = pageBlocks.isEmpty ? 0 : 2
      let sectionBytes = section.utf8.count + separatorBytes

      if usedBytes + sectionBytes <= bodyBudget {
        pageBlocks.append(section)
        usedBytes += sectionBytes
        actualEnd = pageNumber
      } else {
        let remaining = bodyBudget - usedBytes - separatorBytes
        if pageBlocks.isEmpty || remaining >= 200 {
          let allowed = pageBlocks.isEmpty ? max(256, remaining) : remaining
          let headerPrefix = "\(label)\n"
          let contentBudget = max(64, allowed - headerPrefix.utf8.count)
          let clipped = clipUTF8(pageText, maxBytes: contentBudget)
          pageBlocks.append("\(headerPrefix)\(clipped)\n… (page clipped)")
          actualEnd = pageNumber
        }
        wasTruncated = true
        break
      }
    }

    let morePagesRemain = actualEnd < pageCount
    let ocrNote = ocrPagesCount > 0 ? ", \(ocrPagesCount) OCR page\(ocrPagesCount == 1 ? "" : "s")" : ""
    let header = "PDF: \(fileName) (pages \(safeStart)-\(actualEnd) of \(pageCount)\(ocrNote))"

    var parts: [String] = [header] + pageBlocks
    if morePagesRemain {
      parts.append("[PDF truncated — call Read(path, offset: \(actualEnd + 1), limit: \(safeMaxPages)) for remaining pages]")
    } else if wasTruncated {
      parts.append("[PDF truncated to \(safeMaxBytes) bytes]")
    }

    return PDFExtractionResult(
      pageCount: pageCount,
      startPage: safeStart,
      endPage: actualEnd,
      ocrPagesCount: ocrPagesCount,
      ocrPageNumbers: ocrPageNumbers,
      cloudVisionPageNumbers: cloudVisionPageNumbers,
      text: parts.joined(separator: "\n\n"),
      wasTruncated: wasTruncated || morePagesRemain,
      isEncrypted: wasEncrypted,
      sourceBytes: sourceBytes
    )
  }

  /// Renders specific scanned PDF pages to JPEG payloads so a cloud vision model can verify/read them.
  public static func renderPagesForVision(
    url: URL,
    pageNumbers: [Int],
    maxPages: Int = 4,
    maxDimension: CGFloat = 1600
  ) -> [AttachedImagePayload] {
    guard let document = PDFDocument(url: url), !document.isLocked else { return [] }
    var payloads: [AttachedImagePayload] = []
    for pageNumber in pageNumbers.prefix(max(1, maxPages)) {
      guard pageNumber >= 1, pageNumber <= document.pageCount,
        let page = document.page(at: pageNumber - 1),
        let cgImage = renderPageImage(page, maxDimension: maxDimension)
      else { continue }
      let output = NSMutableData()
      guard let dest = CGImageDestinationCreateWithData(
        output as CFMutableData,
        UTType.jpeg.identifier as CFString,
        1,
        nil
      ) else { continue }
      let options: [CFString: Any] = [
        kCGImageDestinationLossyCompressionQuality: 0.85,
      ]
      CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
      guard CGImageDestinationFinalize(dest) else { continue }
      payloads.append(AttachedImagePayload(mimeType: "image/jpeg", base64Data: (output as Data).base64EncodedString()))
    }
    return payloads
  }

  // MARK: - Rendering & On-Device Vision OCR

  static func renderPageImage(_ page: PDFPage, maxDimension: CGFloat) -> CGImage? {
    let mediaBounds = page.bounds(for: .mediaBox)
    guard mediaBounds.width > 1, mediaBounds.height > 1 else { return nil }

    let rotation = ((page.rotation % 360) + 360) % 360
    let uprightW = (rotation == 90 || rotation == 270) ? mediaBounds.height : mediaBounds.width
    let uprightH = (rotation == 90 || rotation == 270) ? mediaBounds.width : mediaBounds.height
    let longest = max(uprightW, uprightH)
    guard longest > 1 else { return nil }

    let scale = min(4.0, maxDimension / longest)
    let pixelW = max(1, Int((uprightW * scale).rounded()))
    let pixelH = max(1, Int((uprightH * scale).rounded()))

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let context = CGContext(
      data: nil,
      width: pixelW,
      height: pixelH,
      bitsPerComponent: 8,
      bytesPerRow: 0,
      space: colorSpace,
      bitmapInfo: bitmapInfo
    ) else {
      return nil
    }

    // Paint an opaque white backdrop so transparent/vector PDFs produce sharp OCR contrast.
    context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
    context.interpolationQuality = .high

    context.saveGState()
    context.scaleBy(x: scale, y: scale)
    context.concatenate(page.transform(for: .mediaBox))
    page.draw(with: .mediaBox, to: context)
    context.restoreGState()

    return context.makeImage()
  }

  static func recognizeText(
    in cgImage: CGImage,
    automaticallyDetectsLanguage: Bool = true
  ) throws -> String {
    try recognizeWithConfidence(
      in: cgImage,
      automaticallyDetectsLanguage: automaticallyDetectsLanguage
    ).text
  }

  /// Runs accurate on-device Vision OCR and returns row-grouped text plus confidence metrics
  /// so callers can decide whether local OCR is clean enough or should escalate to cloud vision.
  public static func recognizeWithConfidence(
    in cgImage: CGImage,
    automaticallyDetectsLanguage: Bool = true
  ) throws -> OCRRecognitionOutput {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.automaticallyDetectsLanguage = automaticallyDetectsLanguage

    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    try handler.perform([request])

    let observations = request.results ?? []
    guard !observations.isEmpty else {
      return OCRRecognitionOutput(
        text: "",
        meanConfidence: 0,
        lowConfidenceRatio: 1,
        hasLowConfidenceNumericLine: false,
        lineCount: 0,
        nonWhitespaceCount: 0
      )
    }

    struct RecognizedFragment {
      let text: String
      let confidence: Float
      let minX: CGFloat
      let midY: CGFloat
      let height: CGFloat
    }

    let fragments: [RecognizedFragment] = observations.compactMap { obs in
      guard let candidate = obs.topCandidates(1).first else { return nil }
      let trimmed = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return nil }
      let box = obs.boundingBox
      return RecognizedFragment(
        text: trimmed,
        confidence: candidate.confidence,
        minX: box.minX,
        midY: box.midY,
        height: box.height
      )
    }

    guard !fragments.isEmpty else {
      return OCRRecognitionOutput(
        text: "",
        meanConfidence: 0,
        lowConfidenceRatio: 1,
        hasLowConfidenceNumericLine: false,
        lineCount: 0,
        nonWhitespaceCount: 0
      )
    }

    let currencyAndDigits = CharacterSet.decimalDigits.union(CharacterSet(charactersIn: "$€£¥"))
    let totalConfidence = fragments.reduce(Float(0)) { $0 + $1.confidence }
    let meanConfidence = totalConfidence / Float(fragments.count)
    let lowConfCount = fragments.filter { $0.confidence < 0.75 }.count
    let lowConfidenceRatio = Float(lowConfCount) / Float(fragments.count)
    let hasLowConfidenceNumericLine = fragments.contains { frag in
      frag.confidence < 0.82 && frag.text.unicodeScalars.contains(where: { currencyAndDigits.contains($0) })
    }

    // Vision normalized coordinates put y=1 at top and y=0 at bottom.
    // Group observations into visual rows by Y proximity so invoice table columns remain on one line.
    let sortedTopDown = fragments.sorted { lhs, rhs in
      if abs(lhs.midY - rhs.midY) > 0.004 {
        return lhs.midY > rhs.midY
      }
      return lhs.minX < rhs.minX
    }

    var rows: [(anchorY: CGFloat, maxHeight: CGFloat, items: [RecognizedFragment])] = []
    for item in sortedTopDown {
      if let idx = rows.indices.last {
        let tolerance = max(0.008, max(rows[idx].maxHeight, item.height) * 0.55)
        if abs(item.midY - rows[idx].anchorY) <= tolerance {
          rows[idx].items.append(item)
          rows[idx].maxHeight = max(rows[idx].maxHeight, item.height)
          let count = CGFloat(rows[idx].items.count)
          rows[idx].anchorY = (rows[idx].anchorY * (count - 1) + item.midY) / count
          continue
        }
      }
      rows.append((anchorY: item.midY, maxHeight: item.height, items: [item]))
    }

    let text = rows
      .map { row in
        row.items
          .sorted { $0.minX < $1.minX }
          .map(\.text)
          .joined(separator: "  ")
      }
      .joined(separator: "\n")

    return OCRRecognitionOutput(
      text: text,
      meanConfidence: meanConfidence,
      lowConfidenceRatio: lowConfidenceRatio,
      hasLowConfidenceNumericLine: hasLowConfidenceNumericLine,
      lineCount: fragments.count,
      nonWhitespaceCount: nonWhitespaceCount(text)
    )
  }

  // MARK: - Text Quality Scorers

  /// Stage 1: True when PDFKit's embedded text layer is clean enough to skip OCR and cloud vision.
  public static func isCleanEmbeddedText(_ text: String) -> Bool {
    guard nonWhitespaceCount(text) >= 32 else { return false }
    return passesTextSanityCheck(text)
  }

  /// Checks for mojibake (U+FFFD / control chars / private-use glyphs), printable ratio, and spacing fragmentation.
  public static func passesTextSanityCheck(_ text: String) -> Bool {
    var totalNonSpace = 0
    var garbageCount = 0
    var printableCount = 0
    let allowedPunctuation = CharacterSet.punctuationCharacters.union(.symbols)

    for scalar in text.unicodeScalars {
      if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
      totalNonSpace += 1
      let v = scalar.value
      let isControl = (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D) || (v >= 0x7F && v <= 0x9F)
      let isPrivateUse = (v >= 0xE000 && v <= 0xF8FF)
      if v == 0xFFFD || isControl || isPrivateUse {
        garbageCount += 1
        continue
      }
      if CharacterSet.alphanumerics.contains(scalar) || allowedPunctuation.contains(scalar) {
        printableCount += 1
      }
    }

    guard totalNonSpace > 0 else { return false }
    let garbageRatio = Double(garbageCount) / Double(totalNonSpace)
    if garbageRatio >= 0.01 { return false }

    let printableRatio = Double(printableCount) / Double(totalNonSpace)
    if printableRatio < 0.85 { return false }

    // Detect broken single-character PDF spacing like "I n v o i c e   t o t a l"
    let tokens = text.split(whereSeparator: { $0.isWhitespace })
    if tokens.count >= 6 {
      let singleCharCount = tokens.filter { $0.count == 1 && $0.unicodeScalars.allSatisfy(CharacterSet.letters.contains) }.count
      if Double(singleCharCount) / Double(tokens.count) > 0.60 {
        return false
      }
    }

    return true
  }

  // MARK: - Text Helpers

  private static func nonWhitespaceCount(_ text: String) -> Int {
    text.unicodeScalars.reduce(0) { count, scalar in
      CharacterSet.whitespacesAndNewlines.contains(scalar) ? count : count + 1
    }
  }

  private static func normalizeText(_ raw: String) -> String {
    let lines = raw
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map { line -> String in
        var s = String(line)
        while let last = s.last, last == " " || last == "\t" {
          s.removeLast()
        }
        return s
      }

    var compacted: [String] = []
    var blankRun = 0
    for line in lines {
      if line.isEmpty {
        blankRun += 1
        if blankRun <= 1 && !compacted.isEmpty {
          compacted.append("")
        }
      } else {
        blankRun = 0
        compacted.append(line)
      }
    }
    while compacted.last == "" {
      compacted.removeLast()
    }
    return compacted.joined(separator: "\n")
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
