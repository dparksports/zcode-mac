import CryptoKit
import Darwin
import Foundation
import Network

// MARK: - Remote Control Mode & Constants

public enum RemoteControlMode: String, Codable, Sendable, CaseIterable, Identifiable {
  /// Default: Official ZCode Cloud Relay (`wss://zcode.z.ai/api/v1/remote/ws2` + `https://zcode.z.ai/remote/v4`)
  /// so users can monitor/control their Mac from outside home, office, or school.
  case cloudRelay
  /// Embedded local HTTP companion server via `Network.framework` (`NWListener`) for same-Wi-Fi / Tailscale / WireGuard.
  case localLAN

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .cloudRelay: return "Official ZCode Cloud Relay"
    case .localLAN: return "Local LAN / Tailscale"
    }
  }

  public var subtitle: String {
    switch self {
    case .cloudRelay:
      return "Works anywhere outside your home, office, or school via wss://zcode.z.ai."
    case .localLAN:
      return "Direct local companion server over Wi-Fi, Tailscale, or WireGuard with zero cloud relay."
    }
  }

  public var symbolName: String {
    switch self {
    case .cloudRelay: return "cloud.fill"
    case .localLAN: return "wifi"
    }
  }
}

public enum RemoteControlDefaults {
  public static let cloudRelayWebSocketURL = "wss://zcode.z.ai/api/v1/remote/ws2"
  public static let cloudRelayWebCallbackURL = "https://zcode.z.ai/remote/v4"
  public static let defaultLocalPort: UInt16 = 48721
  public static let vaultTokenAccount = "remote_control_token"
}

public enum RemoteControlConnectionStatus: String, Codable, Sendable, Equatable {
  case stopped
  case connecting
  case connected
  case reconnecting
  case error

  public var displayName: String {
    switch self {
    case .stopped: return "Stopped"
    case .connecting: return "Connecting…"
    case .connected: return "Connected"
    case .reconnecting: return "Reconnecting…"
    case .error: return "Error"
    }
  }
}

// MARK: - Retry Policy & Token Utilities

public enum RemoteControlRetryPolicy {
  /// Exponential backoff delays matching the `#1448` stability fix (33s total window).
  public static let delaysSeconds: [TimeInterval] = [1, 2, 5, 10, 15]

  public static func delay(forAttempt attempt: Int) -> TimeInterval? {
    guard attempt >= 0, attempt < delaysSeconds.count else { return nil }
    return delaysSeconds[attempt]
  }
}

public enum RemoteControlToken {
  /// Generates a cryptographically secure 256-bit hex token using Apple's `CryptoKit`.
  public static func generateHexToken(byteCount: Int = 32) -> String {
    var bytes = [UInt8](repeating: 0, count: max(16, byteCount))
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    if status != errSecSuccess {
      let key = SymmetricKey(size: .bits256)
      return key.withUnsafeBytes { Data($0).map { String(format: "%02x", $0) }.joined() }
    }
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  /// Constant-time comparison preventing timing side-channels when validating pairing tokens.
  public static func matches(_ candidate: String, expected: String) -> Bool {
    guard !candidate.isEmpty, !expected.isEmpty else { return false }
    let a = Data(candidate.utf8)
    let b = Data(expected.utf8)
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for i in 0..<a.count {
      diff |= a[i] ^ b[i]
    }
    return diff == 0
  }

  public static func buildPairingURL(
    mode: RemoteControlMode,
    token: String,
    localHost: String? = nil,
    localPort: UInt16 = RemoteControlDefaults.defaultLocalPort,
    cloudCallbackURL: String = RemoteControlDefaults.cloudRelayWebCallbackURL
  ) -> String {
    let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
    switch mode {
    case .cloudRelay:
      let base = cloudCallbackURL.trimmingCharacters(in: .whitespacesAndNewlines)
      let normalized = base.hasSuffix("/") ? String(base.dropLast()) : base
      return "\(normalized)?token=\(encodedToken)"
    case .localLAN:
      let host = localHost ?? RemoteControlNetwork.primaryLANIPv4() ?? "127.0.0.1"
      return "http://\(host):\(localPort)/?token=\(encodedToken)"
    }
  }
}

// MARK: - Canonical Snapshot Payload (Exact Desktop Order + Live Task/Subagent Status)

public struct RemoteControlProjectItem: Codable, Sendable, Equatable, Identifiable {
  public let id: String
  public let name: String
  public let rootPath: String
  public let pinned: Bool
  /// Explicit 0-based order index matching the desktop sidebar so mobile never re-sorts (`#1741`).
  public let displayOrder: Int

  public init(id: String, name: String, rootPath: String, pinned: Bool, displayOrder: Int) {
    self.id = id
    self.name = name
    self.rootPath = rootPath
    self.pinned = pinned
    self.displayOrder = displayOrder
  }
}

public struct RemoteControlSubagentItem: Codable, Sendable, Equatable, Identifiable {
  public let id: String
  public let subagentType: String
  public let title: String
  public let model: String
  public let status: SubagentStatus
  public let toolCount: Int

  public init(
    id: String,
    subagentType: String,
    title: String,
    model: String,
    status: SubagentStatus,
    toolCount: Int
  ) {
    self.id = id
    self.subagentType = subagentType
    self.title = title
    self.model = model
    self.status = status
    self.toolCount = toolCount
  }
}

public struct RemoteControlSnapshot: Codable, Sendable, Equatable {
  public let deviceName: String
  public let mode: RemoteControlMode
  public let readOnly: Bool
  public let activeWorkspacePath: String
  public let activeTaskTitle: String?
  public let isGenerating: Bool
  public let statusBanner: String?
  public let projects: [RemoteControlProjectItem]
  public let subagents: [RemoteControlSubagentItem]
  public let updatedAt: Date

  public init(
    deviceName: String,
    mode: RemoteControlMode,
    readOnly: Bool,
    activeWorkspacePath: String,
    activeTaskTitle: String?,
    isGenerating: Bool,
    statusBanner: String?,
    projects: [WorkspaceProject],
    subagents: [SubagentRunRecord],
    updatedAt: Date = Date()
  ) {
    self.deviceName = deviceName
    self.mode = mode
    self.readOnly = readOnly
    self.activeWorkspacePath = activeWorkspacePath
    self.activeTaskTitle = activeTaskTitle
    self.isGenerating = isGenerating
    self.statusBanner = statusBanner
    // Preserve exact desktop sidebar order via explicit displayOrder index (`#1741`).
    self.projects = projects.enumerated().map { idx, proj in
      RemoteControlProjectItem(
        id: proj.id,
        name: proj.name,
        rootPath: proj.rootPath,
        pinned: proj.pinned,
        displayOrder: idx
      )
    }
    self.subagents = subagents.map { run in
      RemoteControlSubagentItem(
        id: run.id,
        subagentType: run.subagentType,
        title: run.title,
        model: run.model,
        status: run.status,
        toolCount: run.toolCalls.count
      )
    }
    self.updatedAt = updatedAt
  }
}

// MARK: - Network Interface Helper

public enum RemoteControlNetwork {
  /// Returns the best non-loopback IPv4 address (preferring Wi-Fi/Ethernet `en*`, then Tailscale `utun*`).
  public static func primaryLANIPv4() -> String? {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
    defer { freeifaddrs(ifaddr) }

    var preferred: String?
    var fallback: String?

    for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
      let flags = Int32(ptr.pointee.ifa_flags)
      guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
      guard let addr = ptr.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }

      var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      let res = getnameinfo(
        addr,
        socklen_t(addr.pointee.sa_len),
        &hostname,
        socklen_t(hostname.count),
        nil,
        0,
        NI_NUMERICHOST
      )
      guard res == 0 else { continue }
      let ip = String(decoding: hostname.prefix(while: { $0 != 0 }).map(UInt8.init), as: UTF8.self)
      let name = String(cString: ptr.pointee.ifa_name)
      if name.hasPrefix("en") {
        preferred = ip
        break
      } else if name.hasPrefix("utun") || name.hasPrefix("bridge") {
        fallback = fallback ?? ip
      }
    }
    return preferred ?? fallback
  }
}

// MARK: - Self-Contained Mobile Companion HTML (Zero External Assets)

public enum RemoteControlCompanionHTML {
  /// Minimal responsive mobile UI served directly by `LocalLANCompanionServer`.
  /// Includes automatic reconnect on both `online` and `visibilitychange` (`#1448`),
  /// exact desktop project ordering (`#1741`), and live task/subagent visibility.
  public static func render() -> String {
    """
    <!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8" />
      <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover" />
      <title>ZCode Native Remote</title>
      <style>
        :root { color-scheme: dark; --bg:#0c0d10; --card:#17181e; --border:#272935; --text:#f3f4f6; --muted:#9ca3af; --accent:#60a5fa; --ok:#34d399; --warn:#fbbf24; --err:#f87171; }
        * { box-sizing: border-box; }
        body { margin:0; font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif; background:var(--bg); color:var(--text); padding:16px; }
        .hdr { display:flex; align-items:center; justify-content:space-between; margin-bottom:14px; }
        .title { font-size:18px; font-weight:600; }
        .pill { font-size:12px; padding:4px 10px; border-radius:999px; background:var(--card); border:1px solid var(--border); }
        .pill.ok { color:var(--ok); }
        .pill.warn { color:var(--warn); }
        .pill.err { color:var(--err); }
        .card { background:var(--card); border:1px solid var(--border); border-radius:12px; padding:12px 14px; margin-bottom:12px; }
        .label { font-size:11px; text-transform:uppercase; letter-spacing:.04em; color:var(--muted); margin-bottom:8px; }
        .row { display:flex; align-items:center; justify-content:space-between; gap:8px; padding:7px 0; border-top:1px solid rgba(255,255,255,.06); font-size:14px; }
        .row:first-of-type { border-top:none; }
        .mono { font-family:ui-monospace,SFMono-Regular,monospace; font-size:11px; color:var(--muted); }
        form { display:flex; gap:8px; margin-top:8px; }
        input { flex:1; background:#0f1116; color:var(--text); border:1px solid var(--border); border-radius:8px; padding:10px; font-size:14px; }
        button { background:var(--accent); color:#0b1120; border:none; border-radius:8px; padding:10px 14px; font-weight:600; font-size:14px; }
        .muted { color:var(--muted); font-size:13px; }
      </style>
    </head>
    <body>
      <div class="hdr">
        <div class="title">ZCode Native</div>
        <div id="conn" class="pill warn">Connecting…</div>
      </div>
      <div class="card">
        <div class="label">Current Task</div>
        <div id="task" class="muted">Waiting for snapshot…</div>
      </div>
      <div class="card">
        <div class="label">Subagents</div>
        <div id="subagents" class="muted">None</div>
      </div>
      <div class="card">
        <div class="label">Projects</div>
        <div id="projects" class="muted">Loading…</div>
      </div>
      <div id="composerCard" class="card" style="display:none">
        <div class="label">Send Prompt</div>
        <form id="promptForm">
          <input id="promptInput" type="text" placeholder="Ask ZCode Native…" autocomplete="off" />
          <button type="submit">Send</button>
        </form>
      </div>
      <script>
        const token = new URLSearchParams(location.search).get("token") || "";
        const connEl = document.getElementById("conn");
        const taskEl = document.getElementById("task");
        const subEl = document.getElementById("subagents");
        const projEl = document.getElementById("projects");
        const composerCard = document.getElementById("composerCard");
        const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;" }[c]));

        let retry = 0;
        let timer = null;
        const delays = [1000, 2000, 5000, 10000, 15000];

        async function sync() {
          clearTimeout(timer);
          try {
            const res = await fetch(`/api/snapshot?token=${encodeURIComponent(token)}`, { cache: "no-store" });
            if (res.status === 401) {
              connEl.className = "pill err";
              connEl.textContent = "Invalid Token";
              return;
            }
            if (!res.ok) throw new Error("HTTP " + res.status);
            const data = await res.json();
            retry = 0;
            connEl.className = "pill ok";
            connEl.textContent = data.isGenerating ? "Working" : "Connected";
            taskEl.innerHTML = data.activeTaskTitle
              ? `<strong>${esc(data.activeTaskTitle)}</strong><div class="muted">${esc(data.statusBanner || (data.isGenerating ? "Running…" : "Idle"))}</div>`
              : `<span class="muted">${esc(data.statusBanner || "No active task")}</span>`;
            const subs = data.subagents || [];
            subEl.innerHTML = subs.length
              ? subs.map((s) => `<div class="row"><span>${esc(s.subagentType)}: ${esc(s.title)}</span><span class="pill">${esc(s.status)}</span></div>`).join("")
              : `<span class="muted">No subagents in this session</span>`;
            const projs = (data.projects || []).slice().sort((a, b) => a.displayOrder - b.displayOrder);
            projEl.innerHTML = projs.length
              ? projs.map((p) => `<div class="row"><span>${p.pinned ? "📌 " : ""}${esc(p.name)}</span><span class="mono">${esc(p.rootPath.split("/").pop() || "")}</span></div>`).join("")
              : `<span class="muted">No projects</span>`;
            composerCard.style.display = data.readOnly ? "none" : "block";
            timer = setTimeout(sync, 2000);
          } catch {
            connEl.className = "pill warn";
            connEl.textContent = "Reconnecting…";
            const d = delays[Math.min(retry++, delays.length - 1)];
            timer = setTimeout(sync, d);
          }
        }

        document.getElementById("promptForm").addEventListener("submit", async (e) => {
          e.preventDefault();
          const input = document.getElementById("promptInput");
          const text = input.value.trim();
          if (!text) return;
          input.value = "";
          await fetch(`/api/prompt?token=${encodeURIComponent(token)}`, {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ prompt: text }),
          });
          sync();
        });

        window.addEventListener("online", () => { retry = 0; sync(); });
        document.addEventListener("visibilitychange", () => { if (!document.hidden) { retry = 0; sync(); } });
        sync();
      </script>
    </body>
    </html>
    """
  }
}

// MARK: - Local LAN Companion Server (Pure Network.framework)

public final class LocalLANCompanionServer: @unchecked Sendable {
  private let queue = DispatchQueue(label: "com.dparksports.zcode.remote.lan")
  private var listener: NWListener?
  private var token: String = ""
  private var readOnly: Bool = true
  private var snapshotProvider: @Sendable () -> RemoteControlSnapshot
  private var onPromptReceived: @Sendable (String) -> Void
  private var onStatusChange: @Sendable (RemoteControlConnectionStatus, String?) -> Void

  public init(
    snapshotProvider: @escaping @Sendable () -> RemoteControlSnapshot,
    onPromptReceived: @escaping @Sendable (String) -> Void,
    onStatusChange: @escaping @Sendable (RemoteControlConnectionStatus, String?) -> Void
  ) {
    self.snapshotProvider = snapshotProvider
    self.onPromptReceived = onPromptReceived
    self.onStatusChange = onStatusChange
  }

  public func start(port: UInt16 = RemoteControlDefaults.defaultLocalPort, token: String, readOnly: Bool) {
    stop()
    self.token = token
    self.readOnly = readOnly

    guard let nwPort = NWEndpoint.Port(rawValue: port) else {
      onStatusChange(.error, "Invalid local port \(port).")
      return
    }
    onStatusChange(.connecting, nil)

    do {
      let listener = try NWListener(using: .tcp, on: nwPort)
      self.listener = listener
      listener.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        switch state {
        case .ready:
          self.onStatusChange(.connected, nil)
        case .failed(let error):
          self.onStatusChange(.error, error.localizedDescription)
        case .cancelled:
          self.onStatusChange(.stopped, nil)
        default:
          break
        }
      }
      listener.newConnectionHandler = { [weak self] connection in
        self?.handle(connection)
      }
      listener.start(queue: queue)
    } catch {
      onStatusChange(.error, error.localizedDescription)
    }
  }

  public func updateConfiguration(token: String, readOnly: Bool) {
    queue.async {
      self.token = token
      self.readOnly = readOnly
    }
  }

  public func stop() {
    listener?.cancel()
    listener = nil
  }

  private func handle(_ connection: NWConnection) {
    connection.start(queue: queue)
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
      guard let self, let data, !data.isEmpty else {
        connection.cancel()
        return
      }
      let raw = String(decoding: data, as: UTF8.self)
      self.routeHTTP(raw, on: connection)
    }
  }

  private func routeHTTP(_ raw: String, on connection: NWConnection) {
    let lines = raw.components(separatedBy: "\r\n")
    guard let requestLine = lines.first else {
      send(status: "400 Bad Request", contentType: "text/plain", body: Data("Bad Request".utf8), on: connection)
      return
    }
    let parts = requestLine.split(separator: " ")
    guard parts.count >= 2 else {
      send(status: "400 Bad Request", contentType: "text/plain", body: Data("Bad Request".utf8), on: connection)
      return
    }
    let method = String(parts[0])
    let target = String(parts[1])
    let components = URLComponents(string: "http://localhost\(target)")
    let path = components?.path ?? "/"
    let queryToken = components?.queryItems?.first(where: { $0.name == "token" })?.value ?? ""

    if method == "GET" && (path == "/" || path == "/index.html") {
      let html = Data(RemoteControlCompanionHTML.render().utf8)
      send(status: "200 OK", contentType: "text/html; charset=utf-8", body: html, on: connection)
      return
    }

    guard RemoteControlToken.matches(queryToken, expected: token) else {
      let body = Data(#"{"error":"unauthorized"}"#.utf8)
      send(status: "401 Unauthorized", contentType: "application/json", body: body, on: connection)
      return
    }

    if method == "GET" && path == "/api/snapshot" {
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601
      let body = (try? encoder.encode(snapshotProvider())) ?? Data("{}".utf8)
      send(status: "200 OK", contentType: "application/json", body: body, on: connection)
      return
    }

    if method == "POST" && path == "/api/prompt" {
      guard !readOnly else {
        send(status: "403 Forbidden", contentType: "application/json", body: Data(#"{"error":"read_only"}"#.utf8), on: connection)
        return
      }
      if let sepRange = raw.range(of: "\r\n\r\n") {
        let bodyStr = String(raw[sepRange.upperBound...])
        if let json = try? JSONSerialization.jsonObject(with: Data(bodyStr.utf8)) as? [String: Any],
          let prompt = (json["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !prompt.isEmpty
        {
          onPromptReceived(prompt)
          send(status: "200 OK", contentType: "application/json", body: Data(#"{"ok":true}"#.utf8), on: connection)
          return
        }
      }
      send(status: "400 Bad Request", contentType: "application/json", body: Data(#"{"error":"missing_prompt"}"#.utf8), on: connection)
      return
    }

    send(status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8), on: connection)
  }

  private func send(status: String, contentType: String, body: Data, on connection: NWConnection) {
    let header = [
      "HTTP/1.1 \(status)",
      "Content-Type: \(contentType)",
      "Content-Length: \(body.count)",
      "Cache-Control: no-store",
      "Connection: close",
      "",
      "",
    ].joined(separator: "\r\n")
    var response = Data(header.utf8)
    response.append(body)
    connection.send(content: response, completion: .contentProcessed { _ in
      connection.cancel()
    })
  }
}

// MARK: - Official ZCode Cloud Relay Client (Pure URLSessionWebSocketTask)

public final class CloudRelayWebSocketClient: @unchecked Sendable {
  private let session = URLSession(configuration: .ephemeral)
  private var socket: URLSessionWebSocketTask?
  private var pingTask: Task<Void, Never>?
  private var receiveTask: Task<Void, Never>?
  private var reconnectTask: Task<Void, Never>?
  private var activeURLString: String = RemoteControlDefaults.cloudRelayWebSocketURL
  private var token: String = ""
  private var shouldStayConnected = false
  private var retryAttempt = 0
  private var snapshotProvider: @Sendable () -> RemoteControlSnapshot
  private var onPromptReceived: @Sendable (String) -> Void
  private var onStatusChange: @Sendable (RemoteControlConnectionStatus, String?) -> Void

  public init(
    snapshotProvider: @escaping @Sendable () -> RemoteControlSnapshot,
    onPromptReceived: @escaping @Sendable (String) -> Void,
    onStatusChange: @escaping @Sendable (RemoteControlConnectionStatus, String?) -> Void
  ) {
    self.snapshotProvider = snapshotProvider
    self.onPromptReceived = onPromptReceived
    self.onStatusChange = onStatusChange
  }

  public func start(relayURL: String, token: String) {
    stop()
    self.activeURLString = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
    self.token = token
    self.shouldStayConnected = true
    self.retryAttempt = 0
    connect()
  }

  public func stop() {
    shouldStayConnected = false
    reconnectTask?.cancel()
    reconnectTask = nil
    pingTask?.cancel()
    pingTask = nil
    receiveTask?.cancel()
    receiveTask = nil
    socket?.cancel(with: .normalClosure, reason: nil)
    socket = nil
    onStatusChange(.stopped, nil)
  }

  public func sendSnapshot() {
    guard let socket else { return }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    guard let data = try? encoder.encode(snapshotProvider()),
      let json = String(data: data, encoding: .utf8)
    else { return }
    let envelope = "{\"type\":\"snapshot\",\"payload\":\(json)}"
    socket.send(.string(envelope)) { _ in }
  }

  private func connect() {
    guard shouldStayConnected else { return }
    guard let url = URL(string: activeURLString),
      url.scheme == "wss" || url.scheme == "ws"
    else {
      onStatusChange(.error, "Invalid relay WebSocket URL.")
      return
    }

    onStatusChange(retryAttempt == 0 ? .connecting : .reconnecting, nil)
    var request = URLRequest(url: url)
    if !token.isEmpty {
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    let task = session.webSocketTask(with: request)
    socket = task
    task.resume()

    // Perform an initial ping handshake before declaring connected.
    task.sendPing { [weak self] error in
      guard let self else { return }
      if let error {
        self.scheduleReconnect(errorMessage: error.localizedDescription)
        return
      }
      self.retryAttempt = 0
      self.onStatusChange(.connected, nil)
      self.sendSnapshot()
      self.startHeartbeat()
      self.startReceiving()
    }
  }

  private func startHeartbeat() {
    pingTask?.cancel()
    pingTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(20))
        guard !Task.isCancelled, let self, let socket = self.socket else { break }
        socket.sendPing { [weak self] error in
          if let error {
            self?.scheduleReconnect(errorMessage: error.localizedDescription)
          }
        }
      }
    }
  }

  private func startReceiving() {
    receiveTask?.cancel()
    receiveTask = Task { [weak self] in
      while !Task.isCancelled, let self, let socket = self.socket {
        do {
          let message = try await socket.receive()
          switch message {
          case .string(let text):
            self.handleIncoming(text)
          case .data(let data):
            self.handleIncoming(String(decoding: data, as: UTF8.self))
          @unknown default:
            break
          }
        } catch {
          if !Task.isCancelled {
            self.scheduleReconnect(errorMessage: error.localizedDescription)
          }
          break
        }
      }
    }
  }

  private func handleIncoming(_ text: String) {
    guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
      let type = json["type"] as? String
    else { return }
    if type == "request_snapshot" {
      sendSnapshot()
    } else if type == "prompt",
      let prompt = (json["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !prompt.isEmpty,
      !snapshotProvider().readOnly
    {
      onPromptReceived(prompt)
    }
  }

  private func scheduleReconnect(errorMessage: String) {
    guard shouldStayConnected else { return }
    pingTask?.cancel()
    receiveTask?.cancel()
    socket?.cancel(with: .goingAway, reason: nil)
    socket = nil

    guard let delay = RemoteControlRetryPolicy.delay(forAttempt: retryAttempt) else {
      onStatusChange(.error, errorMessage)
      return
    }
    retryAttempt += 1
    onStatusChange(.reconnecting, errorMessage)
    reconnectTask?.cancel()
    reconnectTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard !Task.isCancelled else { return }
      self?.connect()
    }
  }
}
