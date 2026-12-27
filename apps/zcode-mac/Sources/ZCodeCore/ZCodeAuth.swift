import CryptoKit
import Foundation
import Security

// MARK: - CryptoKit AES-256-GCM Credential Cipher (ZCode v2 + v1 compatible)

public enum ZCodeCredentialCipherError: Error, LocalizedError, Equatable {
  case invalidFormat
  case invalidKey
  case keyUnavailable
  case fingerprintMismatch
  case decryptionFailed

  public var errorDescription: String? {
    switch self {
    case .invalidFormat:
      return "Encrypted credential payload has an invalid format."
    case .invalidKey:
      return "Credential encryption key has invalid length (expected 32 bytes)."
    case .keyUnavailable:
      return "System credential master key is unavailable (Keychain locked/denied or secret file missing)."
    case .fingerprintMismatch:
      return "Credential key fingerprint does not match the encrypted record."
    case .decryptionFailed:
      return "Failed to authenticate/decrypt credential value with AES-256-GCM."
    }
  }
}

/// Pure Swift CryptoKit implementation of ZCode's credential envelope encryption
/// (`packages/shared/src/credential-security/systemCredentialCipher.ts`).
/// Strictly read-only when inspecting `~/.zcode/v2/credentials.json` so Electron/CLI locks are never disturbed.
public enum ZCodeCredentialCipher {
  public static let legacyPrefix = "enc:v1:"
  public static let systemPrefix = "enc:v2:"
  public static let systemKeychainService = "ZCode Credential Encryption"
  public static let keyByteCount = 32
  public static let ivByteCount = 12
  public static let tagByteCount = 16

  public static func sha256Data(_ data: Data) -> Data {
    Data(SHA256.hash(data: data))
  }

  public static func sha256Hex(_ string: String) -> String {
    sha256Data(Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  public static func keyFingerprint(_ keyData: Data) -> String {
    let digest = sha256Data(keyData)
    return digest.map { String(format: "%02x", $0) }.joined().prefix(24).description
  }

  public static func base64URLEncode(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  public static func base64URLDecode(_ string: String) -> Data? {
    guard !string.isEmpty || string == "" else { return Data() }
    var padded = string
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let remainder = padded.count % 4
    if remainder != 0 {
      padded += String(repeating: "=", count: 4 - remainder)
    }
    return Data(base64Encoded: padded)
  }

  public static func seal(_ plaintext: String, keyData: Data) throws -> String {
    guard keyData.count == keyByteCount else { throw ZCodeCredentialCipherError.invalidKey }
    let key = SymmetricKey(data: keyData)
    let nonce = AES.GCM.Nonce()
    let sealed = try AES.GCM.seal(Data(plaintext.utf8), using: key, nonce: nonce)
    let ivPart = base64URLEncode(Data(nonce))
    let tagPart = base64URLEncode(sealed.tag)
    let ctPart = base64URLEncode(sealed.ciphertext)
    return "\(ivPart).\(tagPart).\(ctPart)"
  }

  public static func open(_ payload: String, keyData: Data) throws -> String {
    guard keyData.count == keyByteCount else { throw ZCodeCredentialCipherError.invalidKey }
    let parts = payload.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { throw ZCodeCredentialCipherError.invalidFormat }
    guard
      let iv = base64URLDecode(String(parts[0])),
      let tag = base64URLDecode(String(parts[1])),
      let ciphertext = base64URLDecode(String(parts[2])),
      iv.count == ivByteCount,
      tag.count == tagByteCount
    else {
      throw ZCodeCredentialCipherError.invalidFormat
    }

    do {
      let nonce = try AES.GCM.Nonce(data: iv)
      let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
      let decrypted = try AES.GCM.open(box, using: SymmetricKey(data: keyData))
      guard let text = String(data: decrypted, encoding: .utf8) else {
        throw ZCodeCredentialCipherError.decryptionFailed
      }
      return text
    } catch let err as ZCodeCredentialCipherError {
      throw err
    } catch {
      throw ZCodeCredentialCipherError.decryptionFailed
    }
  }

  public static func encryptV2(_ plaintext: String, keyData: Data, source: String = "os") throws -> String {
    let fp = keyFingerprint(keyData)
    let sealed = try seal(plaintext, keyData: keyData)
    return "\(systemPrefix)\(source):\(fp):\(sealed)"
  }

  public static func encryptLegacyV1(_ plaintext: String, keyData: Data) throws -> String {
    let sealed = try seal(plaintext, keyData: keyData)
    return "\(legacyPrefix)\(sealed)"
  }

  /// Legacy v1 default key derivation matching Node's `zcode-credential-fallback:<platform>:<homedir>:<username>`.
  public static func legacyFallbackKeyData(
    platform: String = "darwin",
    homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path,
    username: String = NSUserName()
  ) -> Data {
    let raw = "zcode-credential-fallback:\(platform):\(homeDir):\(username)"
    return sha256Data(Data(raw.utf8))
  }

  /// Decrypts any ZCode credential value (`enc:v2:os:`, `enc:v2:env:`, `enc:v1:`, or plaintext).
  public static func decrypt(
    _ value: String,
    osKey: Data? = nil,
    envSecret: String? = nil,
    platform: String = "darwin",
    homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path,
    username: String = NSUserName()
  ) throws -> String {
    if value.hasPrefix(systemPrefix) {
      let rest = String(value.dropFirst(systemPrefix.count))
      let parts = rest.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
      guard parts.count == 3 else { throw ZCodeCredentialCipherError.invalidFormat }
      let source = String(parts[0])
      let expectedFingerprint = String(parts[1])
      let payload = String(parts[2])
      guard expectedFingerprint.count == 24 else { throw ZCodeCredentialCipherError.invalidFormat }

      let keyData: Data
      switch source {
      case "os":
        guard let osKey else { throw ZCodeCredentialCipherError.keyUnavailable }
        keyData = osKey
      case "env":
        guard let envSecret, !envSecret.isEmpty else { throw ZCodeCredentialCipherError.keyUnavailable }
        keyData = sha256Data(Data(envSecret.utf8))
      default:
        throw ZCodeCredentialCipherError.invalidFormat
      }

      guard keyFingerprint(keyData) == expectedFingerprint else {
        throw ZCodeCredentialCipherError.fingerprintMismatch
      }
      return try open(payload, keyData: keyData)
    }

    if value.hasPrefix(legacyPrefix) {
      let payload = String(value.dropFirst(legacyPrefix.count))
      var candidates: [Data] = []
      if let envSecret, !envSecret.isEmpty {
        candidates.append(sha256Data(Data(envSecret.utf8)))
        let trimmed = envSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && trimmed != envSecret {
          candidates.append(sha256Data(Data(trimmed.utf8)))
        }
      }
      candidates.append(legacyFallbackKeyData(platform: platform, homeDir: homeDir, username: username))

      for candidate in candidates {
        if let plaintext = try? open(payload, keyData: candidate) {
          return plaintext
        }
      }
      throw ZCodeCredentialCipherError.decryptionFailed
    }

    if value.hasPrefix("enc:") {
      throw ZCodeCredentialCipherError.invalidFormat
    }
    return value
  }

  /// Reads the 32-byte master key registered by ZCode Electron/CLI in macOS Keychain for `credentialsPath`.
  public static func loadSystemKeychainMasterKey(forCredentialsPath credentialsPath: String) -> Data? {
    let resolved = URL(fileURLWithPath: credentialsPath).standardizedFileURL.path
    let account = sha256Hex(resolved)
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: systemKeychainService,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess,
      let rawData = result as? Data,
      let encoded = String(data: rawData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
      let decoded = base64URLDecode(encoded),
      decoded.count == keyByteCount
    else {
      return nil
    }
    return decoded
  }

  /// Resolves an optional managed secret from env or sibling `credential-secret` file (read-only).
  public static func loadManagedSecret(
    forCredentialsPath credentialsPath: String,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> String? {
    if let direct = env["ZCODE_CREDENTIAL_SECRET"], !direct.isEmpty {
      return direct
    }
    let secretFilePath: String
    if let explicit = env["ZCODE_CREDENTIAL_SECRET_FILE"], !explicit.isEmpty {
      secretFilePath = explicit
    } else {
      let dir = URL(fileURLWithPath: credentialsPath).deletingLastPathComponent()
      secretFilePath = dir.appendingPathComponent("credential-secret").path
    }
    guard let value = try? String(contentsOfFile: secretFilePath, encoding: .utf8) else {
      return nil
    }
    let byteLen = value.utf8.count
    guard byteLen >= 32 && byteLen <= 4096 else { return nil }
    return value
  }
}

// MARK: - Read-only Importer for ~/.zcode/v2/credentials.json

public struct ImportedZCodeCredentials: Sendable, Equatable {
  public var activeProvider: ZCodeOAuthProvider?
  public var zaiAccount: ZCodeOAuthAccount?
  public var zaiAccessToken: String?
  public var bigmodelAccount: ZCodeOAuthAccount?
  public var bigmodelAccessToken: String?
  public var apiKeysByProvider: [DirectProviderKind: String]
  public var decryptedCount: Int
  public var failedCount: Int

  public init(
    activeProvider: ZCodeOAuthProvider? = nil,
    zaiAccount: ZCodeOAuthAccount? = nil,
    zaiAccessToken: String? = nil,
    bigmodelAccount: ZCodeOAuthAccount? = nil,
    bigmodelAccessToken: String? = nil,
    apiKeysByProvider: [DirectProviderKind: String] = [:],
    decryptedCount: Int = 0,
    failedCount: Int = 0
  ) {
    self.activeProvider = activeProvider
    self.zaiAccount = zaiAccount
    self.zaiAccessToken = zaiAccessToken
    self.bigmodelAccount = bigmodelAccount
    self.bigmodelAccessToken = bigmodelAccessToken
    self.apiKeysByProvider = apiKeysByProvider
    self.decryptedCount = decryptedCount
    self.failedCount = failedCount
  }

  public var hasAnyCredential: Bool {
    zaiAccessToken != nil || bigmodelAccessToken != nil || !apiKeysByProvider.isEmpty
  }
}

public enum ZCodeSharedCredentialImporter {
  public static func importReadOnly(
    credentialsURL: URL = ZCodeStoragePaths.credentialsURL,
    osKeyOverride: Data? = nil,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) throws -> ImportedZCodeCredentials {
    let data = try Data(contentsOf: credentialsURL)
    guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw ZCodeCredentialCipherError.invalidFormat
    }

    let stringMap = raw.compactMapValues { $0 as? String }
    let needsOsKey = stringMap.values.contains { $0.hasPrefix("enc:v2:os:") }
    let osKey = osKeyOverride ?? (needsOsKey
      ? ZCodeCredentialCipher.loadSystemKeychainMasterKey(forCredentialsPath: credentialsURL.path)
      : nil)
    let envSecret = ZCodeCredentialCipher.loadManagedSecret(
      forCredentialsPath: credentialsURL.path,
      env: env
    )

    var decrypted: [String: String] = [:]
    var failedCount = 0
    for (key, value) in stringMap {
      do {
        decrypted[key] = try ZCodeCredentialCipher.decrypt(
          value,
          osKey: osKey,
          envSecret: envSecret
        )
      } catch {
        failedCount += 1
      }
    }

    var result = ImportedZCodeCredentials(
      decryptedCount: decrypted.count,
      failedCount: failedCount
    )

    if let active = decrypted["oauth:active_provider"] {
      if active == "zai" { result.activeProvider = .zai }
      else if active == "bigmodel" || active == "zai_cn" { result.activeProvider = .bigmodel }
    }

    if let zaiToken = decrypted["oauth:zai:access_token"]?.trimmingCharacters(in: .whitespacesAndNewlines),
      !zaiToken.isEmpty
    {
      result.zaiAccessToken = zaiToken
      result.zaiAccount = parseUserInfo(decrypted["oauth:zai:user_info"], provider: .zai)
    }

    let bmToken = decrypted["oauth:bigmodel:access_token"] ?? decrypted["oauth:zai_cn:access_token"]
    if let bmToken = bmToken?.trimmingCharacters(in: .whitespacesAndNewlines), !bmToken.isEmpty {
      result.bigmodelAccessToken = bmToken
      let bmInfo = decrypted["oauth:bigmodel:user_info"] ?? decrypted["oauth:zai_cn:user_info"]
      result.bigmodelAccount = parseUserInfo(bmInfo, provider: .bigmodel)
    }

    // Best-effort scan for manually stored API keys across ZCode's provider key conventions.
    for (key, value) in decrypted {
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, !key.hasPrefix("oauth:"), !key.hasPrefix("project-key-location:") else {
        continue
      }
      let lower = key.lowercased()
      if lower.contains("anthropic") && lower.contains("key") {
        result.apiKeysByProvider[.anthropic] = trimmed
      } else if (lower.contains("openai") || lower.contains("openrouter")) && lower.contains("key") {
        result.apiKeysByProvider[.openAICompatible] = trimmed
      } else if lower.contains("bigmodel") && lower.contains("key") {
        result.apiKeysByProvider[.bigmodelCodingPlan] = trimmed
      } else if lower.contains("zai") && lower.contains("key") {
        result.apiKeysByProvider[.zaiCodingPlan] = trimmed
      }
    }

    return result
  }

  private static func parseUserInfo(_ raw: String?, provider: ZCodeOAuthProvider) -> ZCodeOAuthAccount {
    guard let raw,
      let data = raw.data(using: .utf8),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      return ZCodeOAuthAccount(provider: provider, userID: provider.rawValue)
    }
    let userID = (obj["user_id"] as? String) ?? (obj["id"] as? String) ?? provider.rawValue
    return ZCodeOAuthAccount(
      provider: provider,
      userID: userID,
      name: obj["name"] as? String,
      email: obj["email"] as? String,
      avatar: obj["avatar"] as? String
    )
  }
}

// MARK: - Native Browser OAuth Login (Z.AI & BigModel Coding Plan)

public struct OAuthInitFlow: Sendable, Equatable {
  public let flowID: String
  public let authorizeURL: URL
  public let pollIntervalSeconds: TimeInterval
  public let expiresAt: Date
  public let pollToken: String
}

public struct OAuthLoginCompletion: Sendable, Equatable {
  public let account: ZCodeOAuthAccount
  public let accessToken: String
  public let jwtToken: String
}

public enum ZCodeOAuthError: Error, LocalizedError {
  case invalidURL
  case httpStatus(Int, String)
  case businessError(Int, String)
  case invalidResponse(String)
  case failed
  case timedOut
  case businessTokenExchangeFailed

  public var errorDescription: String? {
    switch self {
    case .invalidURL:
      return "Invalid OAuth service URL."
    case .httpStatus(let code, let detail):
      return "OAuth request failed with HTTP \(code): \(detail)"
    case .businessError(let code, let msg):
      return "OAuth service error (\(code)): \(msg)"
    case .invalidResponse(let detail):
      return "Unexpected OAuth response: \(detail)"
    case .failed:
      return "Sign-in was declined or failed in the browser."
    case .timedOut:
      return "Sign-in timed out before authorization completed."
    case .businessTokenExchangeFailed:
      return "OAuth succeeded, but exchanging for a Coding Plan token failed."
    }
  }
}

public enum ZCodeOAuthClient {
  public static let defaultBaseURL = "https://zcode.z.ai/api/v1"

  public static func generatePollToken() -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  public static func initFlow(
    provider: ZCodeOAuthProvider,
    baseURL: String = defaultBaseURL,
    session: URLSession = .shared
  ) async throws -> OAuthInitFlow {
    let trimmedBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    guard let url = URL(string: "\(trimmedBase)/oauth/cli/init") else {
      throw ZCodeOAuthError.invalidURL
    }
    let pollToken = generatePollToken()
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 20
    request.setValue("Bearer \(pollToken)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: ["provider": provider.rawValue])

    let data = try await performJSONEnvelopeRequest(request, session: session)
    guard
      let flowID = (data["flow_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !flowID.isEmpty,
      let authStr = (data["authorize_url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      let authURL = URL(string: authStr),
      authURL.scheme?.lowercased() == "https",
      let expiresUnix = (data["expires_at"] as? NSNumber)?.doubleValue,
      let pollInterval = (data["poll_interval_sec"] as? NSNumber)?.doubleValue,
      pollInterval >= 1
    else {
      throw ZCodeOAuthError.invalidResponse("missing init fields")
    }

    let now = Date()
    let expiresAt: Date
    if let serverTime = (data["server_time"] as? NSNumber)?.doubleValue {
      let remaining = max(15, expiresUnix - serverTime)
      expiresAt = now.addingTimeInterval(remaining)
    } else {
      expiresAt = Date(timeIntervalSince1970: expiresUnix)
    }

    return OAuthInitFlow(
      flowID: flowID,
      authorizeURL: authURL,
      pollIntervalSeconds: pollInterval,
      expiresAt: expiresAt,
      pollToken: pollToken
    )
  }

  public static func pollUntilReady(
    provider: ZCodeOAuthProvider,
    flow: OAuthInitFlow,
    baseURL: String = defaultBaseURL,
    session: URLSession = .shared
  ) async throws -> OAuthLoginCompletion {
    let trimmedBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    guard let encodedFlowID = flow.flowID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
      let pollURL = URL(string: "\(trimmedBase)/oauth/cli/poll/\(encodedFlowID)")
    else {
      throw ZCodeOAuthError.invalidURL
    }

    while Date() < flow.expiresAt {
      try Task.checkCancellation()
      var request = URLRequest(url: pollURL)
      request.httpMethod = "GET"
      request.timeoutInterval = 20
      request.setValue("Bearer \(flow.pollToken)", forHTTPHeaderField: "Authorization")

      do {
        let data = try await performJSONEnvelopeRequest(request, session: session)
        let status = data["status"] as? String
        if status == "failed" {
          throw ZCodeOAuthError.failed
        }
        if status == "ready" {
          guard
            let jwt = (data["token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !jwt.isEmpty,
            let userObj = data["user"] as? [String: Any],
            let userID = (userObj["user_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !userID.isEmpty,
            let providerObj = data[provider.rawValue] as? [String: Any],
            let rawToken = (providerObj["access_token"] as? String) ?? (providerObj["accessToken"] as? String),
            !rawToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          else {
            throw ZCodeOAuthError.invalidResponse("incomplete ready payload")
          }

          let cleanedToken = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
          let finalAccessToken: String
          if provider == .zai {
            finalAccessToken = try await exchangeZaiBusinessToken(oauthToken: cleanedToken, session: session)
          } else {
            finalAccessToken = cleanedToken
          }

          let account = ZCodeOAuthAccount(
            provider: provider,
            userID: userID,
            name: userObj["name"] as? String,
            email: userObj["email"] as? String,
            avatar: userObj["avatar"] as? String
          )
          return OAuthLoginCompletion(
            account: account,
            accessToken: finalAccessToken,
            jwtToken: jwt
          )
        }
      } catch ZCodeOAuthError.businessError(let code, _) where code == 3004 {
        throw ZCodeOAuthError.timedOut
      }

      let sleepNs = UInt64(max(1.0, flow.pollIntervalSeconds) * 1_000_000_000)
      try await Task.sleep(nanoseconds: sleepNs)
    }

    throw ZCodeOAuthError.timedOut
  }

  /// Exchanges Z.AI OAuth token for the Coding Plan business token (`POST https://api.z.ai/api/auth/z/login`).
  public static func exchangeZaiBusinessToken(
    oauthToken: String,
    session: URLSession = .shared
  ) async throws -> String {
    guard let url = URL(string: "https://api.z.ai/api/auth/z/login") else {
      throw ZCodeOAuthError.invalidURL
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 15
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: ["token": oauthToken])

    let (body, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      (json["success"] as? Bool) != false,
      let data = json["data"] as? [String: Any]
    else {
      throw ZCodeOAuthError.businessTokenExchangeFailed
    }

    let token = ((data["access_token"] as? String) ?? (data["accessToken"] as? String))?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let token, !token.isEmpty else {
      throw ZCodeOAuthError.businessTokenExchangeFailed
    }
    return token
  }

  private static func performJSONEnvelopeRequest(
    _ request: URLRequest,
    session: URLSession
  ) async throws -> [String: Any] {
    let (body, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw ZCodeOAuthError.invalidResponse("non-HTTP response")
    }
    let parsed = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    if !(200...299).contains(http.statusCode) {
      if let code = parsed?["code"] as? Int {
        let msg = (parsed?["msg"] as? String) ?? "HTTP \(http.statusCode)"
        throw ZCodeOAuthError.businessError(code, msg)
      }
      throw ZCodeOAuthError.httpStatus(http.statusCode, "request rejected")
    }
    guard let envelope = parsed, let code = envelope["code"] as? Int else {
      throw ZCodeOAuthError.invalidResponse("missing JSON envelope")
    }
    if code != 0 {
      throw ZCodeOAuthError.businessError(code, (envelope["msg"] as? String) ?? "business error")
    }
    guard let data = envelope["data"] as? [String: Any] else {
      throw ZCodeOAuthError.invalidResponse("missing envelope data")
    }
    return data
  }
}

// MARK: - Coding Plan Project Access Token (PAT) Resolver

public enum CodingPlanPATError: Error, LocalizedError {
  case loginRequired
  case projectUnavailable
  case tokenDisabled
  case httpError(Int)
  case invalidResponse

  public var errorDescription: String? {
    switch self {
    case .loginRequired: return "Sign in to Z.AI or BigModel Coding Plan (or configure an API key) in Settings."
    case .projectUnavailable: return "No Coding Plan organization/project found for this account."
    case .tokenDisabled: return "Coding Plan Project Access Token issuance is disabled on this account."
    case .httpError(let code): return "Coding Plan token exchange failed (HTTP \(code)). Try signing in again."
    case .invalidResponse: return "Unexpected response from Coding Plan token service."
    }
  }
}

/// Pure Swift actor matching `ProjectAccessTokenClient` (`packages/shared/src/project-access-token-client.ts`).
/// Mints and caches short-lived Coding Plan PATs in memory, refreshing 120 seconds before expiry.
public actor CodingPlanPATResolver {
  private struct KeyLocation: Sendable {
    let organizationID: String
    let projectID: String
    let apiKeyID: String
  }

  private struct CachedPAT: Sendable {
    let token: String
    let expiresAt: Date
    let loginTokenFingerprint: String
  }

  private var locations: [String: KeyLocation] = [:]
  private var cachedPATs: [String: CachedPAT] = [:]
  private let session: URLSession
  private let clientVersion: String

  public init(session: URLSession = .shared, clientVersion: String = "2026.12.26") {
    self.session = session
    self.clientVersion = clientVersion
  }

  public func clear() {
    locations.removeAll()
    cachedPATs.removeAll()
  }

  public func resolvePAT(
    provider: ZCodeOAuthProvider,
    loginToken: String,
    forceRefresh: Bool = false
  ) async throws -> String {
    let cleaned = loginToken.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "^Bearer\\s+", with: "", options: [.regularExpression, .caseInsensitive])
    guard !cleaned.isEmpty else { throw CodingPlanPATError.loginRequired }

    let scopeKey = provider.rawValue
    let loginFP = ZCodeCredentialCipher.sha256Hex(cleaned)

    if !forceRefresh,
      let cached = cachedPATs[scopeKey],
      cached.loginTokenFingerprint == loginFP,
      cached.expiresAt.timeIntervalSinceNow > 120
    {
      return cached.token
    }

    let origin = provider.apiOrigin
    let location: KeyLocation
    if !forceRefresh, let existing = locations[scopeKey] {
      location = existing
    } else {
      location = try await fetchOrCreateKeyLocation(provider: provider, origin: origin, loginToken: cleaned)
      locations[scopeKey] = location
    }

    let mintURLString = "\(keyListURL(origin: origin, location: location))/\(encodePath(location.apiKeyID))/access_tokens"
    guard let mintURL = URL(string: mintURLString) else { throw CodingPlanPATError.invalidResponse }

    var req = URLRequest(url: mintURL)
    req.httpMethod = "POST"
    req.timeoutInterval = 15
    req.setValue("Bearer \(cleaned)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try JSONSerialization.data(withJSONObject: [
      "clientType": "zcode",
      "clientVersion": clientVersion,
    ])

    let (body, resp) = try await session.data(for: req)
    guard let http = resp as? HTTPURLResponse else { throw CodingPlanPATError.invalidResponse }
    if http.statusCode == 404 {
      locations.removeValue(forKey: scopeKey)
      if !forceRefresh {
        return try await resolvePAT(provider: provider, loginToken: cleaned, forceRefresh: true)
      }
      throw CodingPlanPATError.httpError(404)
    }
    guard (200...299).contains(http.statusCode) else {
      throw CodingPlanPATError.httpError(http.statusCode)
    }
    guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let data = json["data"] as? [String: Any]
    else {
      throw CodingPlanPATError.invalidResponse
    }

    if let enabled = data["enable"] as? Bool, !enabled {
      throw CodingPlanPATError.tokenDisabled
    }
    guard let pat = (data["accessToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !pat.isEmpty
    else {
      throw CodingPlanPATError.invalidResponse
    }

    let expiresAt: Date
    if let expRaw = (data["expiresAt"] as? NSNumber)?.doubleValue {
      let expSec = expRaw > 10_000_000_000 ? expRaw / 1000.0 : expRaw
      expiresAt = Date(timeIntervalSince1970: expSec)
    } else if let expIn = (data["expiresIn"] as? NSNumber)?.doubleValue {
      expiresAt = Date().addingTimeInterval(expIn)
    } else {
      expiresAt = Date().addingTimeInterval(3600)
    }

    cachedPATs[scopeKey] = CachedPAT(token: pat, expiresAt: expiresAt, loginTokenFingerprint: loginFP)
    return pat
  }

  private func fetchOrCreateKeyLocation(
    provider: ZCodeOAuthProvider,
    origin: String,
    loginToken: String
  ) async throws -> KeyLocation {
    guard let customerURL = URL(string: "\(origin)/api/biz/customer/getCustomerInfo") else {
      throw CodingPlanPATError.invalidResponse
    }
    var customerReq = URLRequest(url: customerURL)
    customerReq.httpMethod = "GET"
    customerReq.timeoutInterval = 15
    // customerInfo expects bare business token (no "Bearer " prefix)
    customerReq.setValue(loginToken, forHTTPHeaderField: "Authorization")
    customerReq.setValue("application/json", forHTTPHeaderField: "Content-Type")

    let (custBody, custResp) = try await session.data(for: customerReq)
    guard let custHTTP = custResp as? HTTPURLResponse else { throw CodingPlanPATError.invalidResponse }
    guard (200...299).contains(custHTTP.statusCode) else {
      throw CodingPlanPATError.httpError(custHTTP.statusCode)
    }
    guard let custJSON = try? JSONSerialization.jsonObject(with: custBody) as? [String: Any],
      let custData = custJSON["data"] as? [String: Any],
      let orgs = custData["organizations"] as? [[String: Any]],
      !orgs.isEmpty
    else {
      throw CodingPlanPATError.projectUnavailable
    }

    let selectedOrg = orgs.first { ($0["organizationName"] as? String)?.contains("默认机构") == true } ?? orgs[0]
    guard let orgID = selectedOrg["organizationId"] as? String, !orgID.isEmpty,
      let projects = selectedOrg["projects"] as? [[String: Any]], !projects.isEmpty
    else {
      throw CodingPlanPATError.projectUnavailable
    }
    let selectedProject = projects.first { ($0["projectName"] as? String)?.contains("默认项目") == true } ?? projects[0]
    guard let projectID = selectedProject["projectId"] as? String, !projectID.isEmpty else {
      throw CodingPlanPATError.projectUnavailable
    }

    let baseLocation = KeyLocation(organizationID: orgID, projectID: projectID, apiKeyID: "")
    guard let listURL = URL(string: keyListURL(origin: origin, location: baseLocation)) else {
      throw CodingPlanPATError.invalidResponse
    }
    let authHeader = provider == .zai ? "Bearer \(loginToken)" : loginToken

    var listReq = URLRequest(url: listURL)
    listReq.httpMethod = "GET"
    listReq.timeoutInterval = 15
    listReq.setValue(authHeader, forHTTPHeaderField: "Authorization")
    listReq.setValue("application/json", forHTTPHeaderField: "Content-Type")

    let (listBody, listResp) = try await session.data(for: listReq)
    guard let listHTTP = listResp as? HTTPURLResponse, (200...299).contains(listHTTP.statusCode),
      let listJSON = try? JSONSerialization.jsonObject(with: listBody) as? [String: Any],
      let entries = listJSON["data"] as? [[String: Any]]
    else {
      throw CodingPlanPATError.invalidResponse
    }

    if let match = entries.first(where: { ($0["name"] as? String) == "zcode-api-key" }),
      let keyID = (match["apiKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !keyID.isEmpty
    {
      return KeyLocation(organizationID: orgID, projectID: projectID, apiKeyID: keyID)
    }

    // Create `zcode-api-key` for CODING_PLAN (usageScene: 1) if missing.
    var createReq = URLRequest(url: listURL)
    createReq.httpMethod = "POST"
    createReq.timeoutInterval = 15
    createReq.setValue(authHeader, forHTTPHeaderField: "Authorization")
    createReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
    createReq.httpBody = try JSONSerialization.data(withJSONObject: [
      "name": "zcode-api-key",
      "usageScene": 1,
    ])

    let (createBody, createResp) = try await session.data(for: createReq)
    guard let createHTTP = createResp as? HTTPURLResponse, (200...299).contains(createHTTP.statusCode),
      let createJSON = try? JSONSerialization.jsonObject(with: createBody) as? [String: Any],
      let created = createJSON["data"] as? [String: Any],
      let keyID = (created["apiKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !keyID.isEmpty
    else {
      throw CodingPlanPATError.invalidResponse
    }
    return KeyLocation(organizationID: orgID, projectID: projectID, apiKeyID: keyID)
  }

  private func keyListURL(origin: String, location: KeyLocation) -> String {
    "\(origin)/api/biz/v1/organization/\(encodePath(location.organizationID))/projects/\(encodePath(location.projectID))/api_keys"
  }

  private func encodePath(_ segment: String) -> String {
    segment.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? segment
  }
}

// MARK: - Native Keychain Auth Store (Single Owner for ZCode Native Auth)

public enum ZCodeNativeAuthStore {
  public static func saveOAuthSession(account: ZCodeOAuthAccount, accessToken: String) -> Bool {
    let tokenSaved = KeychainSecretStore.save(
      secret: accessToken,
      account: "oauth_access_token_\(account.provider.rawValue)"
    )
    if let data = try? JSONEncoder().encode(account), let str = String(data: data, encoding: .utf8) {
      _ = KeychainSecretStore.save(secret: str, account: "oauth_account_\(account.provider.rawValue)")
    }
    return tokenSaved
  }

  public static func loadOAuthAccount(provider: ZCodeOAuthProvider) -> ZCodeOAuthAccount? {
    guard let raw = KeychainSecretStore.load(account: "oauth_account_\(provider.rawValue)"),
      let data = raw.data(using: .utf8),
      let account = try? JSONDecoder().decode(ZCodeOAuthAccount.self, from: data)
    else {
      return nil
    }
    return account
  }

  public static func loadOAuthAccessToken(provider: ZCodeOAuthProvider) -> String? {
    KeychainSecretStore.load(account: "oauth_access_token_\(provider.rawValue)")
  }

  public static func deleteOAuthSession(provider: ZCodeOAuthProvider) {
    KeychainSecretStore.delete(account: "oauth_access_token_\(provider.rawValue)")
    KeychainSecretStore.delete(account: "oauth_account_\(provider.rawValue)")
  }

  public static func resolveEnvAPIKey(
    for provider: DirectProviderKind,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> String? {
    for name in provider.envAPIKeyNames {
      if let value = env[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
        return value
      }
    }
    return nil
  }
}

// MARK: - Coding Plan Usage Remaining Quota Client

public enum CodingPlanQuotaError: Error, LocalizedError, Equatable {
  case unsupportedProvider
  case httpStatus(Int)
  case invalidResponse

  public var errorDescription: String? {
    switch self {
    case .unsupportedProvider:
      return "Usage Remaining is available for Z.AI and BigModel Coding Plan accounts."
    case .httpStatus(let code):
      return "Quota check failed (HTTP \(code))."
    case .invalidResponse:
      return "Unexpected response from Coding Plan quota endpoint."
    }
  }
}

/// Pure Swift client for `GET {origin}/api/monitor/usage/quota/limit`
/// (bare `Authorization: <PAT or API Key>`, no `Bearer` prefix).
public enum CodingPlanQuotaClient {
  public static func fetchQuota(
    provider: ZCodeOAuthProvider,
    apiKey: String,
    session: URLSession = .shared
  ) async throws -> CodingPlanQuotaSnapshot {
    let cleaned = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "^Bearer\\s+", with: "", options: [.regularExpression, .caseInsensitive])
    guard let url = URL(string: "\(provider.apiOrigin)/api/monitor/usage/quota/limit") else {
      throw CodingPlanQuotaError.invalidResponse
    }

    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.timeoutInterval = 15
    // ZCode quota API expects the bare Coding Plan API key / PAT with NO "Bearer " prefix.
    request.setValue(cleaned, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")

    let (body, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw CodingPlanQuotaError.invalidResponse
    }
    guard (200...299).contains(http.statusCode) else {
      throw CodingPlanQuotaError.httpStatus(http.statusCode)
    }
    return try parseQuotaResponse(body)
  }

  /// Parses Z.AI / BigModel Coding Plan quota response JSON into the 3 UI buckets.
  public static func parseQuotaResponse(_ data: Data, now: Date = Date()) throws -> CodingPlanQuotaSnapshot {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw CodingPlanQuotaError.invalidResponse
    }
    let container = (root["data"] as? [String: Any]) ?? root
    guard let limits = container["limits"] as? [[String: Any]] else {
      throw CodingPlanQuotaError.invalidResponse
    }

    var fiveHours: CodingPlanQuotaBucket?
    var weekly: CodingPlanQuotaBucket?
    var mcp: CodingPlanQuotaBucket?

    for item in limits {
      let type = (item["type"] as? String) ?? ""
      let unit = (item["unit"] as? NSNumber)?.intValue
      let number = (item["number"] as? NSNumber)?.intValue
      let usedPct = (item["percentage"] as? NSNumber)?.doubleValue ?? 0
      let remainingPct = max(0, min(100, 100.0 - usedPct))

      var resetDate: Date?
      if let rawReset = (item["nextResetTime"] as? NSNumber)?.doubleValue, rawReset > 0 {
        let sec = rawReset > 10_000_000_000 ? rawReset / 1000.0 : rawReset
        resetDate = Date(timeIntervalSince1970: sec)
      }

      if type == "TOKENS_LIMIT" && unit == 3 && number == 5 {
        fiveHours = CodingPlanQuotaBucket(
          id: "fiveHours",
          title: "5 hours",
          remainingPercentage: remainingPct,
          nextResetTime: resetDate
        )
      } else if type == "TOKENS_LIMIT" && unit == 6 {
        weekly = CodingPlanQuotaBucket(
          id: "weekly",
          title: "Weekly",
          remainingPercentage: remainingPct,
          nextResetTime: resetDate
        )
      } else if (type == "TIME_LIMIT" && unit == 5 && number == 1) || type == "MCP_USAGE_LIMIT" {
        mcp = CodingPlanQuotaBucket(
          id: "mcp",
          title: "ZCode MCP",
          remainingPercentage: remainingPct,
          nextResetTime: resetDate
        )
      }
    }

    return CodingPlanQuotaSnapshot(
      fiveHours: fiveHours,
      weekly: weekly,
      mcp: mcp,
      fetchedAt: now
    )
  }
}
