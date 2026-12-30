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
  public static let cloudRelayOrigin = "https://zcode.z.ai"
  public static let cloudRelayWebSocketURL = "wss://zcode.z.ai/api/v1/remote/ws2"
  public static let cloudRelayWebCallbackURL = "https://zcode.z.ai/remote/v4"
  public static let defaultLocalPort: UInt16 = 48721
  public static let vaultTokenAccount = "remote_control_token"
  public static let appVersion = "2026.12.27.3"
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
    deviceSid: String? = nil,
    deviceMid: String? = nil,
    deviceName: String? = nil,
    appVersion: String = RemoteControlDefaults.appVersion,
    localHost: String? = nil,
    localPort: UInt16 = RemoteControlDefaults.defaultLocalPort,
    cloudCallbackURL: String = RemoteControlDefaults.cloudRelayWebCallbackURL
  ) -> String {
    switch mode {
    case .cloudRelay:
      let base = cloudCallbackURL.trimmingCharacters(in: .whitespacesAndNewlines)
      let normalized = base.hasSuffix("/") ? String(base.dropLast()) : base
      guard var components = URLComponents(string: normalized) else { return normalized }
      var items: [URLQueryItem] = []
      if let sid = deviceSid?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
        items.append(URLQueryItem(name: "sid", value: sid))
      }
      if let mid = deviceMid?.trimmingCharacters(in: .whitespacesAndNewlines), !mid.isEmpty {
        items.append(URLQueryItem(name: "mid", value: mid))
      }
      if let name = deviceName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
        items.append(URLQueryItem(name: "name", value: name))
      }
      let ver = appVersion.trimmingCharacters(in: .whitespacesAndNewlines)
      if !ver.isEmpty {
        items.append(URLQueryItem(name: "app_version", value: ver))
      }
      components.queryItems = items.isEmpty ? nil : items
      return components.string ?? normalized
    case .localLAN:
      let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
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

// MARK: - Official ZCode Cloud Relay V2 HTTP API (`remote-relay-v2`)

public enum CloudRelayV2Error: Error, LocalizedError, Equatable {
  case missingJWT
  case authRequired
  case invalidURL
  case invalidResponse(String)
  case relayUnavailable(String)

  public var errorDescription: String? {
    switch self {
    case .missingJWT:
      return "Sign in with Z.AI (Settings → Account & Engine) to register with the official ZCode Cloud Relay."
    case .authRequired:
      return "Your Z.AI session expired (401). Please sign in again or import ~/.zcode credentials."
    case .invalidURL:
      return "Invalid Cloud Relay URL."
    case .invalidResponse(let detail):
      return "Invalid Cloud Relay response: \(detail)"
    case .relayUnavailable(let detail):
      return "Cloud Relay unavailable: \(detail)"
    }
  }
}

public enum CloudRelayV2HTTPClient {
  public static let registerPath = "/api/v1/remote/device"
  public static let tokenPath = "/api/v1/remote/token"
  public static let deletePath = "/api/v1/remote/device/delete"

  /// Derives the HTTP origin (scheme://host[:port]) from a `wss://` or `https://` relay URL.
  public static func deriveOrigin(from relayURLString: String) -> String {
    guard var components = URLComponents(string: relayURLString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
      return RemoteControlDefaults.cloudRelayOrigin
    }
    if components.scheme == "wss" { components.scheme = "https" }
    else if components.scheme == "ws" { components.scheme = "http" }
    components.path = ""
    components.query = nil
    components.fragment = nil
    return components.string ?? RemoteControlDefaults.cloudRelayOrigin
  }

  /// Registers this Mac's `device_mid` with the official relay using `Authorization: Bearer <zcodeJwt>`.
  public static func registerDevice(
    origin: String = RemoteControlDefaults.cloudRelayOrigin,
    deviceMid: String,
    jwt: String,
    session: URLSession = .shared
  ) async throws -> String {
    let data = try await postJSON(
      origin: origin,
      path: registerPath,
      body: ["device_mid": deviceMid],
      jwt: jwt,
      session: session
    )
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let code = json["code"] as? Int
    else {
      throw CloudRelayV2Error.invalidResponse("malformed JSON envelope")
    }
    guard code == 0,
      let payload = json["data"] as? [String: Any],
      let sid = payload["device_sid"] as? String,
      !sid.isEmpty
    else {
      let msg = (json["msg"] as? String) ?? "code \(code)"
      throw CloudRelayV2Error.relayUnavailable(msg)
    }
    return sid
  }

  /// Mints a short-lived one-time WebSocket token (`role: "device"`) for `wss://.../api/v1/remote/ws2`.
  public static func fetchDeviceToken(
    origin: String = RemoteControlDefaults.cloudRelayOrigin,
    jwt: String,
    session: URLSession = .shared
  ) async throws -> String {
    let data = try await postJSON(
      origin: origin,
      path: tokenPath,
      body: ["role": "device"],
      jwt: jwt,
      session: session
    )
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let code = json["code"] as? Int
    else {
      throw CloudRelayV2Error.invalidResponse("malformed JSON envelope")
    }
    guard code == 0,
      let payload = json["data"] as? [String: Any],
      let token = payload["token"] as? String,
      !token.isEmpty
    else {
      let msg = (json["msg"] as? String) ?? "code \(code)"
      throw CloudRelayV2Error.relayUnavailable(msg)
    }
    return token
  }

  /// Unregisters a previously registered `device_sid` from the official relay.
  public static func deleteDevice(
    origin: String = RemoteControlDefaults.cloudRelayOrigin,
    deviceSid: String,
    jwt: String,
    session: URLSession = .shared
  ) async {
    _ = try? await postJSON(
      origin: origin,
      path: deletePath,
      body: ["device_sid": deviceSid],
      jwt: jwt,
      session: session
    )
  }

  private static func postJSON(
    origin: String,
    path: String,
    body: [String: Any],
    jwt: String,
    session: URLSession
  ) async throws -> Data {
    guard !jwt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw CloudRelayV2Error.missingJWT
    }
    let trimmedOrigin = origin.hasSuffix("/") ? String(origin.dropLast()) : origin
    guard let url = URL(string: trimmedOrigin + path) else {
      throw CloudRelayV2Error.invalidURL
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 15
    request.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    let (data, response) = try await session.data(for: request)
    if let http = response as? HTTPURLResponse {
      if http.statusCode == 401 {
        throw CloudRelayV2Error.authRequired
      }
      if !(200..<300).contains(http.statusCode) {
        throw CloudRelayV2Error.relayUnavailable("HTTP \(http.statusCode)")
      }
    }
    return data
  }
}

/// Builds the official `remote-relay-v2` WebSocket URL (`wss://.../api/v1/remote/ws2?token=...&mid=...`).
public enum CloudRelayV2Protocol {
  public static func buildWebSocketURL(baseURL: String, token: String, deviceMid: String) -> URL? {
    guard var components = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
      components.scheme == "wss" || components.scheme == "ws"
    else { return nil }
    components.queryItems = [
      URLQueryItem(name: "token", value: token),
      URLQueryItem(name: "mid", value: deviceMid),
    ]
    return components.url
  }

  public static func buildAuthInitJSON(
    deviceSid: String,
    deviceName: String,
    platform: String = "macos",
    version: String = RemoteControlDefaults.appVersion,
    timestamp: Int = Int(Date().timeIntervalSince1970)
  ) -> String {
    let payload: [String: Any] = [
      "type": "auth_init",
      "device_sid": deviceSid,
      "meta": [
        "name": deviceName,
        "platform": platform,
        "version": version,
      ],
      "client_ts": timestamp,
    ]
    let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    return String(decoding: data, as: UTF8.self)
  }

  public static func buildPairStatusQueryJSON(
    timestamp: Int = Int(Date().timeIntervalSince1970)
  ) -> String {
    "{\"type\":\"pair_status_query\",\"client_ts\":\(timestamp)}"
  }

  public static func buildDataEnvelopeJSON(
    snapshotJSON: String,
    timestamp: Int = Int(Date().timeIntervalSince1970)
  ) -> String {
    "{\"type\":\"data\",\"payload\":{\"type\":\"snapshot\",\"snapshot\":\(snapshotJSON)},\"client_ts\":\(timestamp)}"
  }
}

// MARK: - Official ZCode Cloud Relay V2 Client (Pure URLSessionWebSocketTask)

public final class CloudRelayWebSocketClient: @unchecked Sendable {
  private let session = URLSession(configuration: .ephemeral)
  private var socket: URLSessionWebSocketTask?
  private var connectTask: Task<Void, Never>?
  private var pingTask: Task<Void, Never>?
  private var receiveTask: Task<Void, Never>?
  private var reconnectTask: Task<Void, Never>?
  private var activeURLString: String = RemoteControlDefaults.cloudRelayWebSocketURL
  private var deviceMid: String = ""
  private var deviceSid: String?
  private var deviceName: String = "Mac"
  private var appVersion: String = RemoteControlDefaults.appVersion
  private var jwtProvider: @Sendable () -> String? = { nil }
  private var shouldStayConnected = false
  private var retryAttempt = 0
  private var snapshotProvider: @Sendable () -> RemoteControlSnapshot
  private var onPromptReceived: @Sendable (String) -> Void
  private var onStatusChange: @Sendable (RemoteControlConnectionStatus, String?) -> Void
  private var onRegistered: @Sendable (String) -> Void

  public init(
    snapshotProvider: @escaping @Sendable () -> RemoteControlSnapshot,
    onPromptReceived: @escaping @Sendable (String) -> Void,
    onStatusChange: @escaping @Sendable (RemoteControlConnectionStatus, String?) -> Void,
    onRegistered: @escaping @Sendable (String) -> Void = { _ in }
  ) {
    self.snapshotProvider = snapshotProvider
    self.onPromptReceived = onPromptReceived
    self.onStatusChange = onStatusChange
    self.onRegistered = onRegistered
  }

  public func start(
    relayURL: String,
    deviceMid: String,
    existingDeviceSid: String?,
    deviceName: String,
    appVersion: String = RemoteControlDefaults.appVersion,
    jwtProvider: @escaping @Sendable () -> String?
  ) {
    stop()
    self.activeURLString = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
    self.deviceMid = deviceMid
    self.deviceSid = existingDeviceSid
    self.deviceName = deviceName
    self.appVersion = appVersion
    self.jwtProvider = jwtProvider
    self.shouldStayConnected = true
    self.retryAttempt = 0
    connect()
  }

  public func stop() {
    shouldStayConnected = false
    connectTask?.cancel()
    connectTask = nil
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
    let envelope = CloudRelayV2Protocol.buildDataEnvelopeJSON(snapshotJSON: json)
    socket.send(.string(envelope)) { _ in }
  }

  private func connect() {
    guard shouldStayConnected else { return }
    onStatusChange(retryAttempt == 0 ? .connecting : .reconnecting, nil)

    connectTask?.cancel()
    connectTask = Task { [weak self] in
      guard let self else { return }
      guard let jwt = self.jwtProvider()?.trimmingCharacters(in: .whitespacesAndNewlines), !jwt.isEmpty else {
        self.onStatusChange(.error, CloudRelayV2Error.missingJWT.localizedDescription)
        return
      }
      let origin = CloudRelayV2HTTPClient.deriveOrigin(from: self.activeURLString)
      do {
        // 1. Register device_mid to obtain authoritative device_sid if not yet registered.
        let sid: String
        if let existing = self.deviceSid, !existing.isEmpty {
          sid = existing
        } else {
          sid = try await CloudRelayV2HTTPClient.registerDevice(
            origin: origin,
            deviceMid: self.deviceMid,
            jwt: jwt
          )
          self.deviceSid = sid
          self.onRegistered(sid)
        }
        guard !Task.isCancelled, self.shouldStayConnected else { return }

        // 2. Mint one-time WebSocket pairing token (`role: "device"`).
        let wsToken = try await CloudRelayV2HTTPClient.fetchDeviceToken(
          origin: origin,
          jwt: jwt
        )
        guard !Task.isCancelled, self.shouldStayConnected else { return }

        // 3. Connect to wss://.../api/v1/remote/ws2?token=<wsToken>&mid=<deviceMid>
        guard let wsURL = CloudRelayV2Protocol.buildWebSocketURL(
          baseURL: self.activeURLString,
          token: wsToken,
          deviceMid: self.deviceMid
        ) else {
          self.onStatusChange(.error, CloudRelayV2Error.invalidURL.localizedDescription)
          return
        }
        let task = self.session.webSocketTask(with: wsURL)
        self.socket = task
        task.resume()

        // 4. Send `auth_init` handshake and wait for `auth_ack`.
        let authInit = CloudRelayV2Protocol.buildAuthInitJSON(
          deviceSid: sid,
          deviceName: self.deviceName,
          version: self.appVersion
        )
        try await task.send(.string(authInit))
        self.startReceiving()
      } catch CloudRelayV2Error.authRequired {
        self.onStatusChange(.error, CloudRelayV2Error.authRequired.localizedDescription)
      } catch {
        if !Task.isCancelled {
          self.scheduleReconnect(errorMessage: error.localizedDescription)
        }
      }
    }
  }

  private func startHeartbeat() {
    pingTask?.cancel()
    pingTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(20))
        guard !Task.isCancelled, let self, let socket = self.socket else { break }
        let query = CloudRelayV2Protocol.buildPairStatusQueryJSON()
        socket.send(.string(query)) { [weak self] error in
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

    switch type {
    case "auth_ack":
      retryAttempt = 0
      if let ackSid = json["device_sid"] as? String, !ackSid.isEmpty {
        deviceSid = ackSid
        onRegistered(ackSid)
      }
      onStatusChange(.connected, nil)
      sendSnapshot()
      startHeartbeat()

    case "pair_status_ack":
      if let status = json["pair_status"] as? String, status == "matched" {
        sendSnapshot()
      }

    case "error":
      let code = (json["code"] as? String) ?? "INTERNAL"
      let message = (json["message"] as? String) ?? code
      if code == "AUTH_FAILED" || code == "WRONG_PARAM" {
        // Drop cached sid so next manual retry re-registers cleanly.
        deviceSid = nil
        onStatusChange(.error, "Relay error (\(code)): \(message)")
      } else {
        scheduleReconnect(errorMessage: "Relay error (\(code)): \(message)")
      }

    case "data":
      if let payload = json["payload"] as? [String: Any] {
        let innerType = payload["type"] as? String
        if innerType == "request_snapshot" {
          sendSnapshot()
        } else if innerType == "prompt",
          let prompt = (payload["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !prompt.isEmpty,
          !snapshotProvider().readOnly
        {
          onPromptReceived(prompt)
        }
      }

    default:
      break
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
