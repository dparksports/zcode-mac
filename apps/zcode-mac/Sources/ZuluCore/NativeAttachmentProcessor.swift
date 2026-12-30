import Foundation

public struct ProcessedAttachment: Sendable, Equatable {
  public let fileName: String
  public let route: String
  public let textBlock: String?
  public let images: [AttachedImagePayload]

  public init(
    fileName: String,
    route: String,
    textBlock: String?,
    images: [AttachedImagePayload] = []
  ) {
    self.fileName = fileName
    self.route = route
    self.textBlock = textBlock
    self.images = images
  }
}

public struct AttachmentProcessingProgress: Sendable, Equatable {
  public let completed: Int
  public let total: Int
  public let fileName: String
  public let route: String

  public var message: String {
    let label: String
    switch route {
    case "screenshot": label = "local OCR"
    case "local-only": label = "local OCR only"
    case "cloud-vision": label = "cloud vision + OCR"
    case "local": label = "PDF text"
    case "text": label = "text"
    case "error": label = "error"
    default: label = route
    }
    return "Processing attachments (\(completed)/\(total)): \(fileName) [\(label)]"
  }
}

public struct AttachmentBatchResult: Sendable, Equatable {
  public let textBlocks: [String]
  public let images: [AttachedImagePayload]
  public let items: [ProcessedAttachment]

  public init(textBlocks: [String], images: [AttachedImagePayload], items: [ProcessedAttachment]) {
    self.textBlocks = textBlocks
    self.images = images
    self.items = items
  }
}

/// Thread-safe cache keyed by `(path, fileSize, modifiedAt, localExtractionOnly)` so attach-time
/// background pre-warming makes pressing Return instantaneous.
public actor AttachmentExtractionCache {
  private struct CacheKey: Hashable, Sendable {
    let path: String
    let byteSize: Int64
    let modifiedAtEpoch: TimeInterval
    let localExtractionOnly: Bool
  }

  private var entries: [CacheKey: ProcessedAttachment] = [:]
  private let maxEntries: Int

  public init(maxEntries: Int = 64) {
    self.maxEntries = max(8, maxEntries)
  }

  public func get(for url: URL, localExtractionOnly: Bool) -> ProcessedAttachment? {
    guard let key = makeKey(for: url, localExtractionOnly: localExtractionOnly) else { return nil }
    return entries[key]
  }

  public func set(_ value: ProcessedAttachment, for url: URL, localExtractionOnly: Bool) {
    guard let key = makeKey(for: url, localExtractionOnly: localExtractionOnly) else { return }
    if entries.count >= maxEntries, let firstKey = entries.keys.first {
      entries.removeValue(forKey: firstKey)
    }
    entries[key] = value
  }

  public func clear() {
    entries.removeAll()
  }

  private func makeKey(for url: URL, localExtractionOnly: Bool) -> CacheKey? {
    let stdPath = url.standardizedFileURL.path
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: stdPath) else { return nil }
    let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
    return CacheKey(path: stdPath, byteSize: size, modifiedAtEpoch: mtime, localExtractionOnly: localExtractionOnly)
  }
}

/// Off-main-thread bounded-concurrency attachment processor for PDFs, screenshots, images, and text files.
/// Never blocks `@MainActor`, emits live per-file progress updates, respects `Task.isCancelled`,
/// and reuses cached results produced by background pre-warming.
public enum NativeAttachmentProcessor {
  public static let defaultMaxConcurrency = 4
  public static let defaultMaxTextBytes = 32_000
  public static let defaultMaxImageBytes = 8_000_000

  public static func process(
    attachments: [PromptAttachment],
    localExtractionOnly: Bool,
    cache: AttachmentExtractionCache? = nil,
    maxConcurrency: Int = defaultMaxConcurrency,
    maxTextBytes: Int = defaultMaxTextBytes,
    maxImageBytes: Int = defaultMaxImageBytes,
    onProgress: (@Sendable (AttachmentProcessingProgress) -> Void)? = nil
  ) async -> AttachmentBatchResult {
    guard !attachments.isEmpty else {
      return AttachmentBatchResult(textBlocks: [], images: [], items: [])
    }

    let total = attachments.count
    let concurrency = max(1, min(maxConcurrency, total))
    var results = Array<ProcessedAttachment?>(repeating: nil, count: total)
    var completed = 0

    await withTaskGroup(of: (Int, ProcessedAttachment).self) { group in
      var nextIndex = 0

      func enqueueNext() {
        guard nextIndex < total, !Task.isCancelled else { return }
        let idx = nextIndex
        let item = attachments[idx]
        nextIndex += 1
        group.addTask(priority: .userInitiated) {
          if let cache, let cached = await cache.get(for: item.url, localExtractionOnly: localExtractionOnly) {
            return (idx, cached)
          }
          let processed = extractSingle(
            item: item,
            localExtractionOnly: localExtractionOnly,
            maxTextBytes: maxTextBytes,
            maxImageBytes: maxImageBytes
          )
          if let cache {
            await cache.set(processed, for: item.url, localExtractionOnly: localExtractionOnly)
          }
          return (idx, processed)
        }
      }

      for _ in 0..<concurrency {
        enqueueNext()
      }

      for await (idx, processed) in group {
        if Task.isCancelled {
          group.cancelAll()
          break
        }
        results[idx] = processed
        completed += 1
        onProgress?(
          AttachmentProcessingProgress(
            completed: completed,
            total: total,
            fileName: processed.fileName,
            route: processed.route
          )
        )
        enqueueNext()
      }
    }

    let ordered = results.compactMap { $0 }
    let textBlocks = ordered.compactMap(\.textBlock)
    let images = ordered.flatMap(\.images)
    return AttachmentBatchResult(textBlocks: textBlocks, images: images, items: ordered)
  }

  /// Extracts a single attachment synchronously (designed to run strictly inside a background task).
  public static func extractSingle(
    item: PromptAttachment,
    localExtractionOnly: Bool,
    maxTextBytes: Int = defaultMaxTextBytes,
    maxImageBytes: Int = defaultMaxImageBytes
  ) -> ProcessedAttachment {
    if item.isImage {
      let useLocalOnly = localExtractionOnly || NativeImageOCR.isScreenshot(url: item.url)
      if useLocalOnly {
        do {
          let ocr = try NativeImageOCR.extractText(from: item.url, maxBytes: maxTextBytes)
          let route = localExtractionOnly ? "local-only" : "screenshot"
          let block = "<attached_file name=\"\(item.displayName)\" path=\"\(item.url.path)\" type=\"image\" ocr=\"apple-vision\" route=\"\(route)\">\n\(ocr.text)\n</attached_file>"
          return ProcessedAttachment(fileName: item.displayName, route: route, textBlock: block)
        } catch {
          let block = "<attached_file name=\"\(item.displayName)\" path=\"\(item.url.path)\" type=\"image\" error=\"\(error.localizedDescription)\" />"
          return ProcessedAttachment(fileName: item.displayName, route: "error", textBlock: block)
        }
      } else {
        var textBlock: String?
        if let ocr = try? NativeImageOCR.extractText(from: item.url, maxBytes: maxTextBytes) {
          textBlock = """
          <attached_file name="\(item.displayName)" path="\(item.url.path)" type="image" ocr="apple-vision" route="cloud-vision">
          \(ocr.text)

          [Cloud Vision: Verify the local OCR text above against the attached image and correct any misread digits, amounts, dates, names, or table alignment.]
          </attached_file>
          """
        }
        var images: [AttachedImagePayload] = []
        if let payload = try? NativeImageOCR.encodeForVision(url: item.url, maxBytes: maxImageBytes) {
          images.append(payload)
        }
        return ProcessedAttachment(fileName: item.displayName, route: "cloud-vision", textBlock: textBlock, images: images)
      }
    }

    if NativePDFExtractor.isPDF(url: item.url) {
      do {
        let extracted = try NativePDFExtractor.extractText(
          from: item.url,
          startPage: 1,
          maxPages: 20,
          maxBytes: maxTextBytes
        )
        let needsCloudVision = !extracted.cloudVisionPageNumbers.isEmpty
        let sendScannedToCloud = needsCloudVision && !localExtractionOnly
        let route = sendScannedToCloud ? "cloud-vision" : "local"
        var block = "<attached_file name=\"\(item.displayName)\" path=\"\(item.url.path)\" type=\"pdf\" pages=\"\(extracted.startPage)-\(extracted.endPage)/\(extracted.pageCount)\" route=\"\(route)\">\n\(extracted.text)"
        var images: [AttachedImagePayload] = []
        if sendScannedToCloud {
          let scannedImages = NativePDFExtractor.renderPagesForVision(
            url: item.url,
            pageNumbers: extracted.cloudVisionPageNumbers,
            maxPages: 4
          )
          images = scannedImages
          block += "\n\n[Cloud Vision: \(scannedImages.count) low-confidence scanned PDF page image(s) attached. Verify the local OCR text above against the attached page image(s) and correct any OCR errors.]"
        }
        block += "\n</attached_file>"
        return ProcessedAttachment(fileName: item.displayName, route: route, textBlock: block, images: images)
      } catch {
        let block = "<attached_file name=\"\(item.displayName)\" path=\"\(item.url.path)\" type=\"pdf\" error=\"\(error.localizedDescription)\" />"
        return ProcessedAttachment(fileName: item.displayName, route: "error", textBlock: block)
      }
    }

    let docExts: Set<String> = ["docx", "doc", "rtf", "odt"]
    if docExts.contains(item.url.pathExtension.lowercased()),
      let extractedDoc = extractRichDocumentText(at: item.url, maxBytes: maxTextBytes)
    {
      let block = "<attached_file name=\"\(item.displayName)\" path=\"\(item.url.path)\" type=\"\(item.url.pathExtension.lowercased())\">\n\(extractedDoc)\n</attached_file>"
      return ProcessedAttachment(fileName: item.displayName, route: "document", textBlock: block)
    }

    if let text = try? String(contentsOf: item.url, encoding: .utf8) {
      let clipped: String
      if text.utf8.count > maxTextBytes {
        let prefix = String(data: Data(text.utf8.prefix(maxTextBytes)), encoding: .utf8) ?? String(text.prefix(maxTextBytes))
        clipped = prefix + "\n… (truncated to 32 KB)"
      } else {
        clipped = text
      }
      let block = "<attached_file name=\"\(item.displayName)\" path=\"\(item.url.path)\">\n\(clipped)\n</attached_file>"
      return ProcessedAttachment(fileName: item.displayName, route: "text", textBlock: block)
    }

    return ProcessedAttachment(fileName: item.displayName, route: "skipped", textBlock: nil)
  }

  private static func extractRichDocumentText(at url: URL, maxBytes: Int) -> String? {
    let textutilPath = "/usr/bin/textutil"
    guard FileManager.default.isExecutableFile(atPath: textutilPath) else { return nil }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: textutilPath)
    process.arguments = ["-convert", "txt", "-stdout", url.path]
    let outPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = Pipe()
    do {
      try process.run()
    } catch {
      return nil
    }
    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0, !data.isEmpty else { return nil }
    let clippedData = data.count > maxBytes ? Data(data.prefix(maxBytes)) : data
    guard let raw = String(data: clippedData, encoding: .utf8) ?? String(data: clippedData, encoding: .isoLatin1) else {
      return nil
    }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return data.count > maxBytes ? trimmed + "\n… (truncated to 32 KB)" : trimmed
  }
}
