import CryptoKit
import Foundation
import Network

public struct SharedBrowserTab: Identifiable, Codable, Sendable, Equatable {
  public let id: String
  public let url: String
  public let title: String
  public let text: String
  public let receivedAt: Date

  public init(
    id: String = UUID().uuidString,
    url: String,
    title: String,
    text: String,
    receivedAt: Date = Date()
  ) {
    self.id = id
    self.url = url
    self.title = title
    self.text = text
    self.receivedAt = receivedAt
  }
}

public struct BrowserExtensionBridgeStatus: Sendable, Equatable {
  public let isOpen: Bool
  public let port: UInt16?
  public let sessionToken: String?
  public let autoClosesAt: Date?

  public init(isOpen: Bool, port: UInt16? = nil, sessionToken: String? = nil, autoClosesAt: Date? = nil) {
    self.isOpen = isOpen
    self.port = port
    self.sessionToken = sessionToken
    self.autoClosesAt = autoClosesAt
  }

  public static let closed = BrowserExtensionBridgeStatus(isOpen: false)
}

/// Default-closed `127.0.0.1` HTTP bridge for the `activeTab`-only MV3 browser extension.
/// Security guarantees:
/// - **Closed by default**: never listens on launch or in the background.
/// - **Loopback only**: binds strictly to `127.0.0.1` on an ephemeral port.
/// - **Per-session 256-bit token**: freshly minted on every `open()`, validated in constant time.
/// - **Auto-closes**: shuts down automatically after `idleTimeoutSeconds` (default 5 min) or on `close()`.
public actor BrowserExtensionBridge {
  public static let defaultIdleTimeoutSeconds: TimeInterval = 300
  public static let maxPayloadBytes = 256_000

  private var listener: NWListener?
  private var activePort: UInt16?
  private var activeToken: String?
  private var autoCloseDeadline: Date?
  private var idleCloseTask: Task<Void, Never>?
  private var onTabShared: (@Sendable (SharedBrowserTab) -> Void)?
  private var onStatusChange: (@Sendable (BrowserExtensionBridgeStatus) -> Void)?

  public init() {}

  public var status: BrowserExtensionBridgeStatus {
    guard listener != nil, let activePort, let activeToken else {
      return .closed
    }
    return BrowserExtensionBridgeStatus(
      isOpen: true,
      port: activePort,
      sessionToken: activeToken,
      autoClosesAt: autoCloseDeadline
    )
  }

  public func setCallbacks(
    onTabShared: (@Sendable (SharedBrowserTab) -> Void)?,
    onStatusChange: (@Sendable (BrowserExtensionBridgeStatus) -> Void)?
  ) {
    self.onTabShared = onTabShared
    self.onStatusChange = onStatusChange
  }

  public func open(idleTimeoutSeconds: TimeInterval = defaultIdleTimeoutSeconds) async throws -> BrowserExtensionBridgeStatus {
    if listener != nil {
      resetIdleTimer(seconds: idleTimeoutSeconds)
      return status
    }

    let params = NWParameters.tcp
    params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
    let newListener = try NWListener(using: params)
    let token = Self.mintSessionToken()

    newListener.newConnectionHandler = { [weak self] connection in
      guard let self else {
        connection.cancel()
        return
      }
      Task {
        await self.handleConnection(connection, idleTimeoutSeconds: idleTimeoutSeconds)
      }
    }

    let readyPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
      let resumeGate = ResumeGate()
      newListener.stateUpdateHandler = { state in
        switch state {
        case .ready:
          if resumeGate.tryResume() {
            continuation.resume(returning: newListener.port?.rawValue ?? 0)
          }
        case .failed(let error):
          if resumeGate.tryResume() {
            continuation.resume(throwing: error)
          }
        case .cancelled:
          if resumeGate.tryResume() {
            continuation.resume(throwing: CancellationError())
          }
        default:
          break
        }
      }
      newListener.start(queue: DispatchQueue(label: "com.dparksports.zcode.browser-bridge"))
    }

    self.listener = newListener
    self.activePort = readyPort
    self.activeToken = token
    resetIdleTimer(seconds: idleTimeoutSeconds)
    let current = status
    onStatusChange?(current)
    return current
  }

  public func close() {
    idleCloseTask?.cancel()
    idleCloseTask = nil
    listener?.cancel()
    listener = nil
    activePort = nil
    activeToken = nil
    autoCloseDeadline = nil
    onStatusChange?(.closed)
  }

  public static func mintSessionToken() -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
    let a = Array(lhs.utf8)
    let b = Array(rhs.utf8)
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for i in 0..<a.count {
      diff |= a[i] ^ b[i]
    }
    return diff == 0
  }

  private func resetIdleTimer(seconds: TimeInterval) {
    idleCloseTask?.cancel()
    let clamped = max(5, seconds)
    autoCloseDeadline = Date().addingTimeInterval(clamped)
    idleCloseTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
      guard !Task.isCancelled, let self else { return }
      await self.close()
    }
  }

  private func handleConnection(_ connection: NWConnection, idleTimeoutSeconds: TimeInterval) {
    connection.start(queue: DispatchQueue(label: "com.dparksports.zcode.browser-conn"))
    receiveHTTPRequest(on: connection, accumulated: Data(), idleTimeoutSeconds: idleTimeoutSeconds)
  }

  private nonisolated func receiveHTTPRequest(
    on connection: NWConnection,
    accumulated: Data,
    idleTimeoutSeconds: TimeInterval
  ) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, isComplete, error in
      guard let self else {
        connection.cancel()
        return
      }
      if error != nil {
        connection.cancel()
        return
      }
      var buffer = accumulated
      if let chunk { buffer.append(chunk) }
      if buffer.count > BrowserExtensionBridge.maxPayloadBytes {
        Self.sendHTTP(on: connection, status: "413 Payload Too Large", body: #"{"error":"payload_too_large"}"#)
        return
      }

      if let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) {
        let headerText = String(data: buffer[..<headerEnd.lowerBound], encoding: .utf8) ?? ""
        let contentLength = Self.parseContentLength(headerText)
        let bodyStart = headerEnd.upperBound
        let bodyLength = buffer.count - bodyStart
        if bodyLength >= contentLength || isComplete {
          let bodyData = buffer[bodyStart..<min(buffer.count, bodyStart + max(0, contentLength))]
          Task {
            await self.dispatchHTTP(
              connection: connection,
              headerText: headerText,
              bodyData: Data(bodyData),
              idleTimeoutSeconds: idleTimeoutSeconds
            )
          }
          return
        }
      }

      if isComplete {
        connection.cancel()
        return
      }
      self.receiveHTTPRequest(on: connection, accumulated: buffer, idleTimeoutSeconds: idleTimeoutSeconds)
    }
  }

  private func dispatchHTTP(
    connection: NWConnection,
    headerText: String,
    bodyData: Data,
    idleTimeoutSeconds: TimeInterval
  ) {
    let lines = headerText.components(separatedBy: "\r\n")
    guard let requestLine = lines.first else {
      Self.sendHTTP(on: connection, status: "400 Bad Request", body: #"{"error":"bad_request"}"#)
      return
    }
    let parts = requestLine.split(separator: " ")
    guard parts.count >= 2 else {
      Self.sendHTTP(on: connection, status: "400 Bad Request", body: #"{"error":"bad_request"}"#)
      return
    }
    let method = String(parts[0]).uppercased()
    let path = String(parts[1])

    if method == "OPTIONS" {
      Self.sendHTTP(on: connection, status: "204 No Content", body: "")
      return
    }

    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      if let colon = line.firstIndex(of: ":") {
        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        headers[key] = val
      }
    }

    guard let expectedToken = activeToken,
      let authHeader = headers["authorization"],
      authHeader.hasPrefix("Bearer "),
      Self.constantTimeEquals(String(authHeader.dropFirst(7)), expectedToken)
    else {
      Self.sendHTTP(on: connection, status: "401 Unauthorized", body: #"{"error":"invalid_token"}"#)
      return
    }

    resetIdleTimer(seconds: idleTimeoutSeconds)
    onStatusChange?(status)

    if method == "GET" && path == "/status" {
      Self.sendHTTP(on: connection, status: "200 OK", body: #"{"open":true,"mode":"activeTab-only"}"#)
      return
    }

    if method == "POST" && path == "/tab" {
      struct IncomingTab: Decodable {
        let url: String
        let title: String
        let text: String
      }
      guard let decoded = try? JSONDecoder().decode(IncomingTab.self, from: bodyData) else {
        Self.sendHTTP(on: connection, status: "400 Bad Request", body: #"{"error":"invalid_json"}"#)
        return
      }
      let tab = SharedBrowserTab(url: decoded.url, title: decoded.title, text: String(decoded.text.prefix(32_000)))
      onTabShared?(tab)
      Self.sendHTTP(on: connection, status: "200 OK", body: #"{"accepted":true}"#)
      return
    }

    Self.sendHTTP(on: connection, status: "404 Not Found", body: #"{"error":"not_found"}"#)
  }

  private static func parseContentLength(_ headerText: String) -> Int {
    for line in headerText.components(separatedBy: "\r\n") {
      if line.lowercased().hasPrefix("content-length:") {
        let value = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
        return Int(value) ?? 0
      }
    }
    return 0
  }

  private static func sendHTTP(on connection: NWConnection, status: String, body: String) {
    let bodyData = Data(body.utf8)
    let response = [
      "HTTP/1.1 \(status)",
      "Content-Type: application/json",
      "Content-Length: \(bodyData.count)",
      "Access-Control-Allow-Origin: *",
      "Access-Control-Allow-Headers: Authorization, Content-Type",
      "Access-Control-Allow-Methods: GET, POST, OPTIONS",
      "Connection: close",
      "",
      "",
    ].joined(separator: "\r\n")
    var data = Data(response.utf8)
    data.append(bodyData)
    connection.send(content: data, completion: .contentProcessed { _ in
      connection.cancel()
    })
  }
}

private final class ResumeGate: @unchecked Sendable {
  private let lock = NSLock()
  private var didResume = false
  func tryResume() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if didResume { return false }
    didResume = true
    return true
  }
}
