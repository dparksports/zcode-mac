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
  public var zcodeJwtToken: String?
  public var apiKeysByProvider: [DirectProviderKind: String]
  /// Personal Coding Plan key locations persisted by ZCode 4.2.x (`project-key-location:v2:*`), per provider.
  public var projectKeyLocations: [ZCodeOAuthProvider: CodingPlanKeyLocation]
  public var decryptedCount: Int
  public var failedCount: Int

  public init(
    activeProvider: ZCodeOAuthProvider? = nil,
    zaiAccount: ZCodeOAuthAccount? = nil,
    zaiAccessToken: String? = nil,
    bigmodelAccount: ZCodeOAuthAccount? = nil,
    bigmodelAccessToken: String? = nil,
    zcodeJwtToken: String? = nil,
    apiKeysByProvider: [DirectProviderKind: String] = [:],
    projectKeyLocations: [ZCodeOAuthProvider: CodingPlanKeyLocation] = [:],
    decryptedCount: Int = 0,
    failedCount: Int = 0
  ) {
    self.activeProvider = activeProvider
    self.zaiAccount = zaiAccount
    self.zaiAccessToken = zaiAccessToken
    self.bigmodelAccount = bigmodelAccount
    self.bigmodelAccessToken = bigmodelAccessToken
    self.zcodeJwtToken = zcodeJwtToken
    self.apiKeysByProvider = apiKeysByProvider
    self.projectKeyLocations = projectKeyLocations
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

    if let jwt = decrypted["zcodejwttoken"]?.trimmingCharacters(in: .whitespacesAndNewlines), !jwt.isEmpty {
      result.zcodeJwtToken = jwt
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

    // ZCode 4.2.x pins the Coding Plan org/project/key per account; reuse it instead of re-discovering by name.
    for (key, value) in decrypted where key.hasPrefix(Self.projectKeyLocationPrefix) {
      if let pointer = Self.parseProjectKeyLocation(key: key, value: value) {
        result.projectKeyLocations[pointer.provider] = pointer.location
      }
    }

    return result
  }

  public static let projectKeyLocationPrefix = "project-key-location:v2:"

  public struct ProjectKeyLocationPointer: Sendable, Equatable {
    public let provider: ZCodeOAuthProvider
    public let origin: String
    public let accountID: String?
    public let location: CodingPlanKeyLocation
  }

  /// Parses ZCode 4.2.x's `project-key-location:v2:<urlencoded JSON>` entry. The key payload is
  /// `[origin, family, accountId, team|null, usageScene, selection]` and the decrypted value is
  /// `{"organizationId","projectId","apiKeyId"}`. Returns nil for team-scoped pointers (separate
  /// resolution path upstream), foreign origins, unknown families, or malformed entries.
  public static func parseProjectKeyLocation(key: String, value: String) -> ProjectKeyLocationPointer? {
    guard key.hasPrefix(projectKeyLocationPrefix) else { return nil }
    let encoded = String(key.dropFirst(projectKeyLocationPrefix.count))
    guard let decoded = encoded.removingPercentEncoding,
      let payload = try? JSONSerialization.jsonObject(with: Data(decoded.utf8)) as? [Any],
      payload.count >= 3,
      let origin = payload[0] as? String, !origin.isEmpty,
      let family = payload[1] as? String,
      let provider = provider(forCredentialFamily: family),
      origin == provider.apiOrigin,
      payload.count <= 3 || payload[3] is NSNull,
      let valueObject = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any],
      let location = CodingPlanKeyLocation(jsonObject: valueObject)
    else {
      return nil
    }
    let accountID = (payload[2] as? String).flatMap { $0.isEmpty ? nil : $0 }
    return ProjectKeyLocationPointer(
      provider: provider,
      origin: origin,
      accountID: accountID,
      location: CodingPlanKeyLocation(
        organizationID: location.organizationID,
        projectID: location.projectID,
        apiKeyID: location.apiKeyID,
        accountID: accountID
      )
    )
  }

  static func provider(forCredentialFamily family: String) -> ZCodeOAuthProvider? {
    switch family.lowercased() {
    case "zai": return .zai
    case "bigmodel", "zai_cn": return .bigmodel
    default: return nil
    }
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

/// Read/write access to the persisted Coding Plan key location for a provider.
public protocol ProjectKeyLocationStore: Sendable {
  func loadLocation(for provider: ZCodeOAuthProvider) -> CodingPlanKeyLocation?
  func saveLocation(_ location: CodingPlanKeyLocation, for provider: ZCodeOAuthProvider)
  func clearLocation(for provider: ZCodeOAuthProvider)
}

/// Default store backed by `ZCode Mac`'s owner-only encrypted vault, account-bound via `ZCodeNativeAuthStore`.
public struct VaultProjectKeyLocationStore: ProjectKeyLocationStore {
  public init() {}

  public func loadLocation(for provider: ZCodeOAuthProvider) -> CodingPlanKeyLocation? {
    ZCodeNativeAuthStore.loadProjectKeyLocation(provider: provider)
  }

  public func saveLocation(_ location: CodingPlanKeyLocation, for provider: ZCodeOAuthProvider) {
    _ = ZCodeNativeAuthStore.saveProjectKeyLocation(location, for: provider)
  }

  public func clearLocation(for provider: ZCodeOAuthProvider) {
    ZCodeNativeAuthStore.clearProjectKeyLocation(for: provider)
  }
}

/// Pure Swift actor matching `ProjectAccessTokenClient` (`packages/shared/src/project-access-token-client.ts`).
/// Mints and caches short-lived Coding Plan PATs in memory, refreshing 120 seconds before expiry.
public actor CodingPlanPATResolver {
  private struct KeyLocation: Sendable {
    let organizationID: String
    let projectID: String
    let apiKeyID: String

    init(organizationID: String, projectID: String, apiKeyID: String) {
      self.organizationID = organizationID
      self.projectID = projectID
      self.apiKeyID = apiKeyID
    }

    init(_ stored: CodingPlanKeyLocation) {
      self.init(organizationID: stored.organizationID, projectID: stored.projectID, apiKeyID: stored.apiKeyID)
    }
  }

  private struct CachedPAT: Sendable {
    let token: String
    let expiresAt: Date
    let loginTokenFingerprint: String
  }

  private var locations: [String: KeyLocation] = [:]
  private var cachedPATs: [String: CachedPAT] = [:]
  /// Providers whose persisted location was rejected by the mint endpoint during this process.
  private var discardedStoredLocations = Set<ZCodeOAuthProvider>()
  private let session: URLSession
  private let clientVersion: String
  private let locationStore: any ProjectKeyLocationStore

  public init(
    session: URLSession = .shared,
    clientVersion: String = ZCodeClientIdentity.appVersion,
    locationStore: any ProjectKeyLocationStore = VaultProjectKeyLocationStore()
  ) {
    self.session = session
    self.clientVersion = clientVersion
    self.locationStore = locationStore
  }

  public func clear() {
    locations.removeAll()
    cachedPATs.removeAll()
    discardedStoredLocations.removeAll()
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
    } else if !discardedStoredLocations.contains(provider), let stored = locationStore.loadLocation(for: provider) {
      // Prefer the exact org/project/key ZCode 4.2.x resolved at login over the discovery heuristics below.
      location = KeyLocation(stored)
      locations[scopeKey] = location
    } else if let existing = locations[scopeKey] {
      // A forced refresh only needs a new PAT; keep the known location instead of re-discovering it.
      location = existing
    } else {
      let discovered = try await fetchOrCreateKeyLocation(provider: provider, origin: origin, loginToken: cleaned)
      locationStore.saveLocation(
        CodingPlanKeyLocation(
          organizationID: discovered.organizationID,
          projectID: discovered.projectID,
          apiKeyID: discovered.apiKeyID
        ),
        for: provider
      )
      location = discovered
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
      // The key behind this location no longer exists: drop the persisted pointer and rediscover.
      locations.removeValue(forKey: scopeKey)
      discardedStoredLocations.insert(provider)
      locationStore.clearLocation(for: provider)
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

// MARK: - Native Keychain Auth Store (Single Owner for ZCode Mac Auth)

public enum ZCodeNativeAuthStore {
  private static func profileDefaults() -> UserDefaults {
    if Bundle.main.bundleIdentifier == "com.dparksports.zcode.mac" {
      return .standard
    }
    return UserDefaults(suiteName: "com.dparksports.zcode.mac") ?? .standard
  }

  private static func profileDefaultsKey(_ provider: ZCodeOAuthProvider) -> String {
    "zcode.mac.oauth_profile_\(provider.rawValue)"
  }

  /// Persists OAuth token + optional ZCode JWT in ONE single Keychain vault write,
  /// and keeps non-secret account metadata (`name`/`email`/`userID`) in `UserDefaults`.
  public static func saveOAuthSession(
    account: ZCodeOAuthAccount,
    accessToken: String,
    jwtToken: String? = nil
  ) -> Bool {
    if let data = try? JSONEncoder().encode(account) {
      profileDefaults().set(data, forKey: profileDefaultsKey(account.provider))
    }
    return KeychainSecretStore.updateBatch { vault in
      vault["oauth_access_token_\(account.provider.rawValue)"] = accessToken
      if let jwtToken = jwtToken?.trimmingCharacters(in: .whitespacesAndNewlines), !jwtToken.isEmpty {
        vault["oauth_zcode_jwt"] = jwtToken
      }
      // A different account signing in invalidates the key location resolved for the previous one.
      if let raw = vault[projectKeyLocationAccount(account.provider)],
        let previous = Self.decodeProjectKeyLocation(raw),
        let bound = previous.accountID, !bound.isEmpty, bound != account.userID
      {
        vault[projectKeyLocationAccount(account.provider)] = nil
      }
    }
  }

  /// Saves all imported OAuth tokens, JWT, API keys, and Coding Plan key locations in ONE atomic Keychain write.
  public static func saveImportedCredentials(_ imported: ImportedZCodeCredentials) -> Bool {
    if let acct = imported.zaiAccount, let data = try? JSONEncoder().encode(acct) {
      profileDefaults().set(data, forKey: profileDefaultsKey(.zai))
    }
    if let acct = imported.bigmodelAccount, let data = try? JSONEncoder().encode(acct) {
      profileDefaults().set(data, forKey: profileDefaultsKey(.bigmodel))
    }
    return KeychainSecretStore.updateBatch { vault in
      if let zaiToken = imported.zaiAccessToken {
        vault["oauth_access_token_zai"] = zaiToken
      }
      if let bmToken = imported.bigmodelAccessToken {
        vault["oauth_access_token_bigmodel"] = bmToken
      }
      if let jwt = imported.zcodeJwtToken {
        vault["oauth_zcode_jwt"] = jwt
      }
      for (provider, key) in imported.apiKeysByProvider {
        vault["direct_api_key_\(provider.rawValue)"] = key
      }
      for (provider, location) in imported.projectKeyLocations {
        if let raw = Self.encodeProjectKeyLocation(location) {
          vault[projectKeyLocationAccount(provider)] = raw
        }
      }
    }
  }

  // MARK: Coding Plan project key location (non-secret org/project/key ids, ZCode 4.2.x `project-key-location:v2`)

  private static func projectKeyLocationAccount(_ provider: ZCodeOAuthProvider) -> String {
    "project_key_location_\(provider.rawValue)"
  }

  private static func encodeProjectKeyLocation(_ location: CodingPlanKeyLocation) -> String? {
    guard location.isValid, let data = try? JSONEncoder().encode(location) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  private static func decodeProjectKeyLocation(_ raw: String) -> CodingPlanKeyLocation? {
    guard let data = raw.data(using: .utf8),
      let location = try? JSONDecoder().decode(CodingPlanKeyLocation.self, from: data),
      location.isValid
    else {
      return nil
    }
    return location
  }

  /// Key location copied from ZCode's `project-key-location:v2` pointer (or discovered by `ZCode Mac`).
  /// Returns nil when absent, malformed, or bound to an account other than the one currently signed in.
  public static func loadProjectKeyLocation(provider: ZCodeOAuthProvider) -> CodingPlanKeyLocation? {
    guard let raw = KeychainSecretStore.load(account: projectKeyLocationAccount(provider)),
      let location = Self.decodeProjectKeyLocation(raw)
    else {
      return nil
    }
    if let bound = location.accountID, !bound.isEmpty,
      let current = loadOAuthAccount(provider: provider)?.userID, !current.isEmpty, current != bound
    {
      return nil
    }
    return location
  }

  /// Locations discovered by `ZCode Mac` itself are stamped with the signed-in account so a later
  /// account switch cannot reuse them.
  public static func saveProjectKeyLocation(_ location: CodingPlanKeyLocation, for provider: ZCodeOAuthProvider) -> Bool {
    var stamped = location
    if stamped.accountID == nil {
      stamped.accountID = loadOAuthAccount(provider: provider)?.userID
    }
    guard let raw = Self.encodeProjectKeyLocation(stamped) else { return false }
    return KeychainSecretStore.updateBatch { $0[projectKeyLocationAccount(provider)] = raw }
  }

  public static func clearProjectKeyLocation(for provider: ZCodeOAuthProvider) {
    _ = KeychainSecretStore.updateBatch { $0[projectKeyLocationAccount(provider)] = nil }
  }

  public static func saveZCodeJWT(_ jwt: String) -> Bool {
    KeychainSecretStore.save(secret: jwt, account: "oauth_zcode_jwt")
  }

  public static func loadZCodeJWT() -> String? {
    KeychainSecretStore.load(account: "oauth_zcode_jwt")
  }

  public static func deleteZCodeJWT() {
    KeychainSecretStore.delete(account: "oauth_zcode_jwt")
  }

  /// Reads non-secret OAuth profile info from `UserDefaults` — never touches macOS Keychain.
  public static func loadOAuthAccount(provider: ZCodeOAuthProvider) -> ZCodeOAuthAccount? {
    if let data = profileDefaults().data(forKey: profileDefaultsKey(provider)),
      let account = try? JSONDecoder().decode(ZCodeOAuthAccount.self, from: data)
    {
      return account
    }
    return nil
  }

  public static func loadOAuthAccessToken(provider: ZCodeOAuthProvider) -> String? {
    KeychainSecretStore.load(account: "oauth_access_token_\(provider.rawValue)")
  }

  public static func deleteOAuthSession(provider: ZCodeOAuthProvider) {
    profileDefaults().removeObject(forKey: profileDefaultsKey(provider))
    _ = KeychainSecretStore.updateBatch { vault in
      vault["oauth_access_token_\(provider.rawValue)"] = nil
      vault[projectKeyLocationAccount(provider)] = nil
    }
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

// MARK: - Coding Plan Usage Remaining Quota Client (5h, Weekly, Team, & ZCode MCP)

public enum CodingPlanQuotaError: Error, LocalizedError, Equatable {
  case unsupportedProvider
  case httpStatus(Int, String)
  case apiError(code: Int, message: String)
  case invalidResponse(String)

  public var errorDescription: String? {
    switch self {
    case .unsupportedProvider:
      return "Usage Remaining is available for Z.AI and BigModel Coding Plan accounts."
    case .httpStatus(let code, let detail):
      return detail.isEmpty ? "Quota check failed (HTTP \(code))." : "Quota check failed (HTTP \(code)): \(detail)"
    case .apiError(let code, let message):
      return "Coding Plan quota (\(code)): \(message)"
    case .invalidResponse(let detail):
      return "Unexpected quota response: \(detail)"
    }
  }
}

public struct CustomerProjectSummary: Sendable, Equatable {
  public let organizationID: String
  public let organizationName: String?
  public let projectID: String
  public let projectName: String?
  public let isTeam: Bool

  public init(
    organizationID: String,
    organizationName: String?,
    projectID: String,
    projectName: String?,
    isTeam: Bool
  ) {
    self.organizationID = organizationID
    self.organizationName = organizationName
    self.projectID = projectID
    self.projectName = projectName
    self.isTeam = isTeam
  }
}

/// Pure Swift client matching ZCode's `bigmodelUsageQuotaProvider.ts` and `zcodeMcpQuotaProvider.ts`:
/// - `GET {origin}/api/monitor/usage/quota/limit` (bare `Authorization: <PAT or API Key>`, no `Bearer` prefix;
///   supports both `TOKENS_LIMIT` and `CREDIT_LIMIT`, plus Team Plan `?type=2` + org/project headers)
/// - `GET https://zcode.z.ai/api/v1/mcp/usage` (`Authorization: Bearer <zcodeJwt>`,
///   `X-Bigmodel-Authorization: Bearer <loginToken>`, `Bigmodel-Target-Type: PERSONAL|TEAM`)
public enum CodingPlanQuotaClient {
  public static let zcodeMcpUsageURL = "https://zcode.z.ai/api/v1/mcp/usage"

  public static func fetchQuota(
    provider: ZCodeOAuthProvider,
    apiKey: String,
    teamContext: (organizationID: String, projectID: String)? = nil,
    session: URLSession = .shared
  ) async throws -> CodingPlanQuotaSnapshot {
    let cleaned = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "^Bearer\\s+", with: "", options: [.regularExpression, .caseInsensitive])
    let host = provider == .bigmodel ? "https://bigmodel.cn" : provider.apiOrigin
    let suffix = teamContext != nil ? "?type=2" : ""
    guard let url = URL(string: "\(host)/api/monitor/usage/quota/limit\(suffix)") else {
      throw CodingPlanQuotaError.invalidResponse("invalid quota URL")
    }

    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.timeoutInterval = 15
    // ZCode monitor API expects the bare Coding Plan PAT or API Key with NO "Bearer " prefix.
    request.setValue(cleaned, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if let team = teamContext {
      request.setValue(team.organizationID, forHTTPHeaderField: "bigmodel-organization")
      request.setValue(team.projectID, forHTTPHeaderField: "bigmodel-project")
    }

    let (body, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw CodingPlanQuotaError.invalidResponse("non-HTTP response")
    }
    guard (200...299).contains(http.statusCode) else {
      let msg = extractEnvelopeMessage(body)
      throw CodingPlanQuotaError.httpStatus(http.statusCode, msg)
    }
    return try parseQuotaResponse(body, scopeLabel: teamContext == nil ? "Personal" : "Team")
  }

  /// Fetches daily ZCode Official Server MCP quota from `GET https://zcode.z.ai/api/v1/mcp/usage`.
  public static func fetchMcpUsage(
    zcodeJwt: String,
    codingPlanLoginToken: String,
    teamContext: (organizationID: String, projectID: String)? = nil,
    session: URLSession = .shared
  ) async -> CodingPlanQuotaBucket? {
    let cleanJwt = zcodeJwt.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "^Bearer\\s+", with: "", options: [.regularExpression, .caseInsensitive])
    let cleanLogin = codingPlanLoginToken.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "^Bearer\\s+", with: "", options: [.regularExpression, .caseInsensitive])
    guard !cleanJwt.isEmpty, !cleanLogin.isEmpty, let url = URL(string: zcodeMcpUsageURL) else {
      return nil
    }

    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.timeoutInterval = 15
    request.setValue("Bearer \(cleanJwt)", forHTTPHeaderField: "Authorization")
    request.setValue("Bearer \(cleanLogin)", forHTTPHeaderField: "X-Bigmodel-Authorization")
    request.setValue(teamContext == nil ? "PERSONAL" : "TEAM", forHTTPHeaderField: "Bigmodel-Target-Type")
    if let team = teamContext {
      request.setValue(team.organizationID, forHTTPHeaderField: "Bigmodel-Organization")
      request.setValue(team.projectID, forHTTPHeaderField: "Bigmodel-Project")
    }

    guard let (body, response) = try? await session.data(for: request),
      let http = response as? HTTPURLResponse,
      (200...299).contains(http.statusCode)
    else {
      return nil
    }
    return parseMcpUsageResponse(body)
  }

  /// Parses `GET /api/v1/mcp/usage` response into the `ZCode MCP` remaining bucket.
  public static func parseMcpUsageResponse(_ data: Data) -> CodingPlanQuotaBucket? {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    if let code = (root["code"] as? NSNumber)?.intValue, code != 0 && code != 200 {
      return nil
    }
    guard let payload = root["data"] as? [String: Any],
      let total = payload["total_usage"] as? [String: Any],
      let limit = (total["limit"] as? NSNumber)?.doubleValue,
      limit > 0,
      let remaining = (total["remaining"] as? NSNumber)?.doubleValue
    else {
      return nil
    }

    let clampedRemaining = min(max(0, remaining), limit)
    let remainingPct = max(0, min(100, (clampedRemaining / limit) * 100.0))
    var resetDate: Date?
    if let rawReset = (payload["next_refresh_at"] as? NSNumber)?.doubleValue, rawReset > 0 {
      let sec = rawReset > 10_000_000_000 ? rawReset / 1000.0 : rawReset
      resetDate = Date(timeIntervalSince1970: sec)
    }

    return CodingPlanQuotaBucket(
      id: "mcp",
      title: "ZCode MCP",
      remainingPercentage: remainingPct,
      nextResetTime: resetDate
    )
  }

  /// Fetches non-sensitive organization/project metadata via `getCustomerInfo` for login diagnostics & Team Plan fallback.
  public static func fetchCustomerProjects(
    provider: ZCodeOAuthProvider,
    loginToken: String,
    session: URLSession = .shared
  ) async -> [CustomerProjectSummary] {
    let clean = loginToken.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "^Bearer\\s+", with: "", options: [.regularExpression, .caseInsensitive])
    guard !clean.isEmpty, let url = URL(string: "\(provider.apiOrigin)/api/biz/customer/getCustomerInfo") else {
      return []
    }
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    req.timeoutInterval = 15
    req.setValue(clean, forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")

    guard let (body, resp) = try? await session.data(for: req),
      let http = resp as? HTTPURLResponse,
      (200...299).contains(http.statusCode),
      let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let data = root["data"] as? [String: Any],
      let orgs = data["organizations"] as? [[String: Any]]
    else {
      return []
    }

    var results: [CustomerProjectSummary] = []
    for org in orgs {
      guard let orgID = org["organizationId"] as? String, !orgID.isEmpty else { continue }
      let orgName = org["organizationName"] as? String
      for proj in (org["projects"] as? [[String: Any]]) ?? [] {
        guard let projID = proj["projectId"] as? String, !projID.isEmpty else { continue }
        let projName = proj["projectName"] as? String
        let rawType = proj["projectType"]
        let isTeam = "\(rawType ?? "")".trimmingCharacters(in: .whitespacesAndNewlines) == "2"
        results.append(
          CustomerProjectSummary(
            organizationID: orgID,
            organizationName: orgName,
            projectID: projID,
            projectName: projName,
            isTeam: isTeam
          )
        )
      }
    }
    return results
  }

  /// Parses Z.AI / BigModel Coding Plan quota response JSON into the 3 UI buckets.
  /// Supports both `TOKENS_LIMIT` and `CREDIT_LIMIT`, validates envelope `code`/`success`/`msg`,
  /// and produces a non-sensitive diagnostic summary (never contains tokens).
  public static func parseQuotaResponse(
    _ data: Data,
    scopeLabel: String = "Personal",
    now: Date = Date()
  ) throws -> CodingPlanQuotaSnapshot {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw CodingPlanQuotaError.invalidResponse("response body is not JSON")
    }

    let envelopeCode = (root["code"] as? NSNumber)?.intValue
    let envelopeSuccess = root["success"] as? Bool
    let envelopeMsg = ((root["msg"] as? String) ?? (root["message"] as? String) ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)

    if envelopeSuccess == false || (envelopeCode != nil && envelopeCode != 0 && envelopeCode != 200) {
      throw CodingPlanQuotaError.apiError(
        code: envelopeCode ?? -1,
        message: envelopeMsg.isEmpty ? "Quota unavailable for this account." : envelopeMsg
      )
    }

    let container = (root["data"] as? [String: Any]) ?? root
    guard let limits = container["limits"] as? [[String: Any]] else {
      throw CodingPlanQuotaError.invalidResponse(
        envelopeMsg.isEmpty ? "missing data.limits array" : envelopeMsg
      )
    }

    let level = (container["level"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedLevel = (level?.isEmpty == false) ? level : nil

    var fiveHours: CodingPlanQuotaBucket?
    var weekly: CodingPlanQuotaBucket?
    var mcp: CodingPlanQuotaBucket?
    var rawSummaryParts: [String] = []

    for item in limits {
      let type = (item["type"] as? String) ?? ""
      let unit = (item["unit"] as? NSNumber)?.intValue
      let number = (item["number"] as? NSNumber)?.intValue
      let usedPct = (item["percentage"] as? NSNumber)?.doubleValue ?? 0
      let remainingPct = max(0, min(100, 100.0 - usedPct))

      rawSummaryParts.append("\(type)(u\(unit.map(String.init) ?? "?")/n\(number.map(String.init) ?? "?"))=\(Int(usedPct.rounded()))%used")

      var resetDate: Date?
      if let rawReset = (item["nextResetTime"] as? NSNumber)?.doubleValue, rawReset > 0 {
        let sec = rawReset > 10_000_000_000 ? rawReset / 1000.0 : rawReset
        resetDate = Date(timeIntervalSince1970: sec)
      }

      let isTokenLimit = (type == "TOKENS_LIMIT" || type == "CREDIT_LIMIT")
      if isTokenLimit && unit == 3 && number == 5 {
        fiveHours = CodingPlanQuotaBucket(
          id: "fiveHours",
          title: "5 hours",
          remainingPercentage: remainingPct,
          nextResetTime: resetDate
        )
      } else if isTokenLimit && unit == 6 {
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

    let diag = "scope=\(scopeLabel) level=\(normalizedLevel ?? "none") limits=[\(rawSummaryParts.joined(separator: ", "))]"
    return CodingPlanQuotaSnapshot(
      planLevel: normalizedLevel,
      scopeLabel: scopeLabel,
      fiveHours: fiveHours,
      weekly: weekly,
      mcp: mcp,
      diagnosticSummary: diag,
      fetchedAt: now
    )
  }

  /// End-to-end quota fetch matching Electron's behavior:
  /// 1. Queries Personal `/api/monitor/usage/quota/limit` (and falls back to Team `?type=2` if Personal fails/empty).
  /// 2. Queries `GET https://zcode.z.ai/api/v1/mcp/usage` in parallel when `zcodeJwt` + `loginToken` are available.
  public static func fetchCompleteQuota(
    provider: ZCodeOAuthProvider,
    codingPlanAPIKey: String,
    loginToken: String? = nil,
    zcodeJwt: String? = nil,
    session: URLSession = .shared
  ) async throws -> CodingPlanQuotaSnapshot {
    var baseSnapshot: CodingPlanQuotaSnapshot?
    var personalError: Error?
    var activeTeamContext: (organizationID: String, projectID: String)?

    do {
      baseSnapshot = try await fetchQuota(provider: provider, apiKey: codingPlanAPIKey, teamContext: nil, session: session)
    } catch {
      personalError = error
    }

    // If Personal quota had no buckets (or returned no-plan) and we have an OAuth loginToken, probe Team projects.
    if (baseSnapshot == nil || baseSnapshot?.hasAnyBucket == false), let loginToken, !loginToken.isEmpty {
      let customerProjects = await fetchCustomerProjects(provider: provider, loginToken: loginToken, session: session)
      for proj in customerProjects where proj.isTeam {
        let team = (organizationID: proj.organizationID, projectID: proj.projectID)
        if let teamSnap = try? await fetchQuota(provider: provider, apiKey: codingPlanAPIKey, teamContext: team, session: session),
          teamSnap.hasAnyBucket
        {
          baseSnapshot = teamSnap
          activeTeamContext = team
          personalError = nil
          break
        }
      }
    }

    // Query official ZCode MCP daily quota when JWT + login token are present.
    var officialMcpBucket: CodingPlanQuotaBucket?
    if let zcodeJwt, !zcodeJwt.isEmpty, let loginToken, !loginToken.isEmpty {
      officialMcpBucket = await fetchMcpUsage(
        zcodeJwt: zcodeJwt,
        codingPlanLoginToken: loginToken,
        teamContext: activeTeamContext,
        session: session
      )
    }

    if let snap = baseSnapshot {
      let mergedMcp = officialMcpBucket ?? snap.mcp
      return CodingPlanQuotaSnapshot(
        planLevel: snap.planLevel,
        scopeLabel: snap.scopeLabel,
        fiveHours: snap.fiveHours,
        weekly: snap.weekly,
        mcp: mergedMcp,
        diagnosticSummary: snap.diagnosticSummary,
        fetchedAt: snap.fetchedAt
      )
    }

    if let officialMcpBucket {
      return CodingPlanQuotaSnapshot(
        planLevel: nil,
        scopeLabel: activeTeamContext == nil ? "Personal" : "Team",
        fiveHours: nil,
        weekly: nil,
        mcp: officialMcpBucket,
        diagnosticSummary: "mcp-only (\(personalError?.localizedDescription ?? "quota unavailable"))"
      )
    }

    throw personalError ?? CodingPlanQuotaError.invalidResponse("no quota returned")
  }

  private static func extractEnvelopeMessage(_ data: Data) -> String {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
    return ((obj["msg"] as? String) ?? (obj["message"] as? String) ?? (obj["error"] as? String) ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

// MARK: - Non-Sensitive Login & Quota Read-Only Probe

public struct LoginProbeReport: Sendable, Equatable {
  public let provider: DirectProviderKind
  public let authSource: String
  public let accountLabel: String?
  public let hasZCodeJWT: Bool
  public let projects: [CustomerProjectSummary]
  public let quota: CodingPlanQuotaSnapshot?
  public let errorSummary: String?

  public var formattedSummary: String {
    var lines: [String] = []
    lines.append("Provider: \(provider.displayName) · Auth: \(authSource)")
    if let accountLabel {
      lines.append("Account: \(accountLabel) · ZCode JWT: \(hasZCodeJWT ? "present" : "missing")")
    }
    if !projects.isEmpty {
      let desc = projects.map { "\($0.organizationName ?? $0.organizationID)/\($0.projectName ?? $0.projectID)\($0.isTeam ? " [team]" : "")" }
      lines.append("Projects: \(desc.joined(separator: ", "))")
    }
    if let q = quota {
      var parts: [String] = []
      if let lvl = q.planLevel { parts.append("plan=\(lvl)") }
      if let five = q.fiveHours { parts.append("5h=\(Int(five.remainingPercentage.rounded()))%") }
      if let wk = q.weekly { parts.append("weekly=\(Int(wk.remainingPercentage.rounded()))%") }
      if let mcp = q.mcp { parts.append("mcp=\(Int(mcp.remainingPercentage.rounded()))%") }
      lines.append("Quota: " + (parts.isEmpty ? "empty (\(q.diagnosticSummary ?? "no limits"))" : parts.joined(separator: " · ")))
    } else if let err = errorSummary {
      lines.append("Quota error: \(err)")
    }
    return lines.joined(separator: "\n")
  }
}

public enum ZCodeLoginProber {
  /// Runs a strictly read-only probe of current login state, customer projects, and Coding Plan quota.
  /// Never logs or returns raw tokens, API keys, or JWTs.
  public static func runReadOnlyProbe(
    provider: DirectProviderKind,
    manualAPIKey: String? = nil,
    patResolver: CodingPlanPATResolver = CodingPlanPATResolver(),
    session: URLSession = .shared
  ) async -> LoginProbeReport {
    let cleanManual = (manualAPIKey ?? KeychainSecretStore.load(account: "direct_api_key_\(provider.rawValue)") ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let zcodeJwt = ZCodeNativeAuthStore.loadZCodeJWT()

    guard let oauth = provider.oauthProvider else {
      let envKey = ZCodeNativeAuthStore.resolveEnvAPIKey(for: provider)
      let source = !cleanManual.isEmpty ? "Keychain API key" : (envKey != nil ? "Environment API key" : "Not configured")
      return LoginProbeReport(
        provider: provider,
        authSource: source,
        accountLabel: nil,
        hasZCodeJWT: zcodeJwt != nil,
        projects: [],
        quota: nil,
        errorSummary: CodingPlanQuotaError.unsupportedProvider.localizedDescription
      )
    }

    let account = ZCodeNativeAuthStore.loadOAuthAccount(provider: oauth)
    let tokenLookup = KeychainSecretStore.loadWithStatus(account: "oauth_access_token_\(oauth.rawValue)")
    let loginToken = tokenLookup.value
    let envKey = ZCodeNativeAuthStore.resolveEnvAPIKey(for: provider)

    let authSource: String
    var resolvedAPIKey: String?
    var probeError: String?

    if !cleanManual.isEmpty {
      authSource = "Keychain API key"
      resolvedAPIKey = cleanManual
    } else if let loginToken, !loginToken.isEmpty {
      authSource = "OAuth Coding Plan PAT"
      do {
        resolvedAPIKey = try await patResolver.resolvePAT(provider: oauth, loginToken: loginToken, forceRefresh: false)
      } catch {
        probeError = error.localizedDescription
      }
    } else if let envKey {
      authSource = "Environment API key"
      resolvedAPIKey = envKey
    } else if tokenLookup.status != errSecItemNotFound && tokenLookup.status != errSecSuccess {
      authSource = "Keychain ACL blocked (OSStatus \(tokenLookup.status))"
      probeError = "Saved \(oauth.displayName) Keychain item exists, but macOS denied access (OSStatus \(tokenLookup.status)) — usually after an ad-hoc rebuild changed the binary signature. Click Sign In again in Settings."
    } else {
      authSource = "Not signed in"
      probeError = "No Coding Plan credentials saved."
    }

    let projects: [CustomerProjectSummary]
    if let loginToken, !loginToken.isEmpty {
      projects = await CodingPlanQuotaClient.fetchCustomerProjects(
        provider: oauth,
        loginToken: loginToken,
        session: session
      )
    } else {
      projects = []
    }

    var quota: CodingPlanQuotaSnapshot?
    if let key = resolvedAPIKey {
      do {
        quota = try await CodingPlanQuotaClient.fetchCompleteQuota(
          provider: oauth,
          codingPlanAPIKey: key,
          loginToken: loginToken,
          zcodeJwt: zcodeJwt,
          session: session
        )
      } catch CodingPlanQuotaError.httpStatus(let code, _) where (code == 401 || code == 403) && loginToken != nil && cleanManual.isEmpty {
        // Retry once with a freshly minted PAT
        if let loginToken,
          let refreshed = try? await patResolver.resolvePAT(provider: oauth, loginToken: loginToken, forceRefresh: true)
        {
          do {
            quota = try await CodingPlanQuotaClient.fetchCompleteQuota(
              provider: oauth,
              codingPlanAPIKey: refreshed,
              loginToken: loginToken,
              zcodeJwt: zcodeJwt,
              session: session
            )
          } catch {
            probeError = error.localizedDescription
          }
        } else {
          probeError = "Quota check failed (HTTP \(code))."
        }
      } catch {
        probeError = error.localizedDescription
      }
    }

    return LoginProbeReport(
      provider: provider,
      authSource: authSource,
      accountLabel: account?.displayLabel,
      hasZCodeJWT: zcodeJwt != nil,
      projects: projects,
      quota: quota,
      errorSummary: probeError
    )
  }
}
