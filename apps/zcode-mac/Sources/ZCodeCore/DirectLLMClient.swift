import Foundation

public struct DirectLLMConfig: Sendable, Equatable {
  public var provider: DirectProviderKind
  public var endpointURL: String
  public var model: String
  public var apiKey: String
  public var maxTokens: Int
  public var reasoningEffort: ReasoningEffort

  public init(
    provider: DirectProviderKind = .zaiCodingPlan,
    endpointURL: String? = nil,
    model: String? = nil,
    apiKey: String = "",
    maxTokens: Int = 8192,
    reasoningEffort: ReasoningEffort = .off
  ) {
    self.provider = provider
    self.endpointURL = endpointURL ?? provider.defaultEndpoint
    self.model = model ?? provider.defaultModel
    self.apiKey = apiKey
    self.maxTokens = maxTokens
    self.reasoningEffort = reasoningEffort
  }
}

public struct ToolResultPayload: Sendable, Equatable {
  public let toolCallID: String
  public let toolName: String
  public let content: String
  public let isError: Bool

  public init(toolCallID: String, toolName: String, content: String, isError: Bool) {
    self.toolCallID = toolCallID
    self.toolName = toolName
    self.content = content
    self.isError = isError
  }
}

public enum AgentWireMessage: Sendable, Equatable {
  case user(String, images: [AttachedImagePayload] = [])
  case assistant(text: String, toolCalls: [ToolCallRequest])
  case toolResults([ToolResultPayload])
}

public enum LLMStreamEvent: Sendable, Equatable {
  case textDelta(String)
  case reasoningDelta(String)
  case toolCallStarted(id: String, name: String)
  case toolCall(ToolCallRequest)
  case usage(inputTokens: Int, outputTokens: Int, cacheReadTokens: Int, cacheWriteTokens: Int)
  case completed(stopReason: String?)
}

public enum DirectLLMError: Error, LocalizedError, Equatable {
  case badURL
  case missingCredentials
  /// `retryAfter` carries the server's `Retry-After` header (seconds) when present on a 429/529,
  /// so the UI can tell the user exactly when a retry is likely to land on lighter traffic.
  case httpStatus(Int, String, retryAfter: TimeInterval? = nil)
  case providerError(String)

  public var errorDescription: String? {
    switch self {
    case .badURL:
      return "Invalid API endpoint URL. Check Settings → Engine & API."
    case .missingCredentials:
      return "No credentials configured. Sign in with Z.AI / BigModel OAuth, import from ~/.zcode, or enter an API key in Settings (⌘,) → Engine & API."
    case .httpStatus(let code, let detail, let retryAfter):
      if let retryAfter {
        return "HTTP \(code) (retry after \(Int(retryAfter.rounded()))s): \(detail)"
      }
      return "HTTP \(code): \(detail)"
    case .providerError(let detail):
      return "Provider error: \(detail)"
    }
  }

  /// Server-advised wait for this error, if any. Only meaningful for 429/529 responses.
  public var retryAfter: TimeInterval? {
    if case .httpStatus(_, _, let retryAfter) = self { return retryAfter }
    return nil
  }
}

// MARK: - Deterministic SSE Parsers (Pure & Unit-Testable)

/// Stateful parser for Anthropic Messages SSE payloads (supports text, thinking, and incremental tool_use JSON).
public struct AnthropicSSEParser: Sendable {
  private struct ActiveToolBlock: Sendable {
    let id: String
    let name: String
    var jsonBuffer: String
  }

  private var activeToolsByIndex: [Int: ActiveToolBlock] = [:]
  private var stopReason: String?

  public init() {}

  public mutating func consumePayload(_ payload: String) throws -> [LLMStreamEvent] {
    guard let data = payload.data(using: .utf8),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let type = json["type"] as? String
    else {
      return []
    }

    var events: [LLMStreamEvent] = []

    switch type {
    case "message_start":
      if let msg = json["message"] as? [String: Any],
        let usage = msg["usage"] as? [String: Any]
      {
        events.append(
          .usage(
            inputTokens: (usage["input_tokens"] as? Int) ?? 0,
            outputTokens: (usage["output_tokens"] as? Int) ?? 0,
            cacheReadTokens: (usage["cache_read_input_tokens"] as? Int) ?? 0,
            cacheWriteTokens: (usage["cache_creation_input_tokens"] as? Int) ?? 0
          )
        )
      }

    case "content_block_start":
      let index = (json["index"] as? Int) ?? 0
      if let block = json["content_block"] as? [String: Any],
        (block["type"] as? String) == "tool_use",
        let id = block["id"] as? String,
        let name = block["name"] as? String
      {
        var initialJSON = ""
        if let inputDict = block["input"] as? [String: Any], !inputDict.isEmpty,
          let inputData = try? JSONSerialization.data(withJSONObject: inputDict),
          let inputStr = String(data: inputData, encoding: .utf8)
        {
          initialJSON = inputStr
        }
        activeToolsByIndex[index] = ActiveToolBlock(id: id, name: name, jsonBuffer: initialJSON)
        events.append(.toolCallStarted(id: id, name: name))
      }

    case "content_block_delta":
      let index = (json["index"] as? Int) ?? 0
      if let delta = json["delta"] as? [String: Any] {
        let deltaType = delta["type"] as? String
        if deltaType == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
          events.append(.textDelta(text))
        } else if deltaType == "thinking_delta", let thinking = delta["thinking"] as? String, !thinking.isEmpty {
          events.append(.reasoningDelta(thinking))
        } else if deltaType == "input_json_delta", let partial = delta["partial_json"] as? String {
          if var active = activeToolsByIndex[index] {
            active.jsonBuffer += partial
            activeToolsByIndex[index] = active
          }
        }
      }

    case "content_block_stop":
      let index = (json["index"] as? Int) ?? 0
      if let finished = activeToolsByIndex.removeValue(forKey: index) {
        let args = finished.jsonBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        events.append(
          .toolCall(
            ToolCallRequest(
              id: finished.id,
              name: finished.name,
              argumentsJSON: args.isEmpty ? "{}" : args
            )
          )
        )
      }

    case "message_delta":
      if let delta = json["delta"] as? [String: Any], let reason = delta["stop_reason"] as? String {
        stopReason = reason
      }
      if let usage = json["usage"] as? [String: Any] {
        events.append(
          .usage(
            inputTokens: (usage["input_tokens"] as? Int) ?? 0,
            outputTokens: (usage["output_tokens"] as? Int) ?? 0,
            cacheReadTokens: (usage["cache_read_input_tokens"] as? Int) ?? 0,
            cacheWriteTokens: (usage["cache_creation_input_tokens"] as? Int) ?? 0
          )
        )
      }

    case "message_stop":
      events.append(contentsOf: flushPendingToolCalls())
      events.append(.completed(stopReason: stopReason))

    case "error":
      let errObj = json["error"] as? [String: Any]
      let message = (errObj?["message"] as? String) ?? "Anthropic stream error"
      throw DirectLLMError.providerError(message)

    default:
      break
    }

    return events
  }

  public mutating func flushPendingToolCalls() -> [LLMStreamEvent] {
    guard !activeToolsByIndex.isEmpty else { return [] }
    let sorted = activeToolsByIndex.sorted { $0.key < $1.key }
    activeToolsByIndex.removeAll()
    return sorted.map { _, block in
      let args = block.jsonBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
      return .toolCall(
        ToolCallRequest(id: block.id, name: block.name, argumentsJSON: args.isEmpty ? "{}" : args)
      )
    }
  }
}

/// Stateful parser for OpenAI Chat Completions SSE payloads (supports text, reasoning_content, and incremental tool_calls).
public struct OpenAISSEParser: Sendable {
  private struct ActiveToolCall: Sendable {
    var id: String
    var name: String
    var arguments: String
    var emittedStart: Bool = false
  }

  private var activeToolsByIndex: [Int: ActiveToolCall] = [:]
  private var finishReason: String?

  public init() {}

  public mutating func consumePayload(_ payload: String) throws -> [LLMStreamEvent] {
    if payload == "[DONE]" {
      var events = flushPendingToolCalls()
      events.append(.completed(stopReason: finishReason))
      return events
    }

    guard let data = payload.data(using: .utf8),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      return []
    }

    if let errObj = json["error"] as? [String: Any], let msg = errObj["message"] as? String {
      throw DirectLLMError.providerError(msg)
    }

    var events: [LLMStreamEvent] = []

    if let choices = json["choices"] as? [[String: Any]], let first = choices.first {
      if let reason = first["finish_reason"] as? String {
        finishReason = reason
      }
      if let delta = first["delta"] as? [String: Any] {
        if let content = delta["content"] as? String, !content.isEmpty {
          events.append(.textDelta(content))
        }
        if let reasoning = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String),
          !reasoning.isEmpty
        {
          events.append(.reasoningDelta(reasoning))
        }
        if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
          for tc in toolCalls {
            let idx = (tc["index"] as? Int) ?? 0
            var current = activeToolsByIndex[idx] ?? ActiveToolCall(id: "call_\(idx)", name: "", arguments: "")
            if let id = tc["id"] as? String, !id.isEmpty {
              current.id = id
            }
            if let fn = tc["function"] as? [String: Any] {
              if let name = fn["name"] as? String, !name.isEmpty {
                current.name += name
                if !current.emittedStart {
                  current.emittedStart = true
                  events.append(.toolCallStarted(id: current.id, name: current.name))
                }
              }
              if let args = fn["arguments"] as? String {
                current.arguments += args
              }
            }
            activeToolsByIndex[idx] = current
          }
        }
      }
    }

    if let usage = json["usage"] as? [String: Any] {
      let cached = ((usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int) ?? 0
      events.append(
        .usage(
          inputTokens: (usage["prompt_tokens"] as? Int) ?? 0,
          outputTokens: (usage["completion_tokens"] as? Int) ?? 0,
          cacheReadTokens: cached,
          cacheWriteTokens: 0
        )
      )
    }

    return events
  }

  public mutating func flushPendingToolCalls() -> [LLMStreamEvent] {
    guard !activeToolsByIndex.isEmpty else { return [] }
    let sorted = activeToolsByIndex.sorted { $0.key < $1.key }
    activeToolsByIndex.removeAll()
    return sorted.compactMap { _, block in
      guard !block.name.isEmpty else { return nil }
      let args = block.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
      return .toolCall(
        ToolCallRequest(id: block.id, name: block.name, argumentsJSON: args.isEmpty ? "{}" : args)
      )
    }
  }
}

// MARK: - Pure Swift URLSession Streaming Client

/// Pure Swift URLSession SSE streaming client (zero Node, zero npm, supports Anthropic + OpenAI tool calling).
/// Opt-in raw SSE wire capture (`ZCODE_DEBUG_SSE=1`) that writes raw SSE frames and parse
/// diagnostics to `~/.zcode/native/debug-sse/` so long-generation corruption can be attributed
/// definitively to upstream model output vs. client-side stream assembly.
final class SSEDebugTap: @unchecked Sendable {
  static var isEnabled: Bool {
    ProcessInfo.processInfo.environment["ZCODE_DEBUG_SSE"] == "1"
  }

  private let fileHandle: FileHandle?

  init?(provider: String, model: String) {
    guard Self.isEnabled else { return nil }
    let dir = ZCodeStoragePaths.zcodeHome.appendingPathComponent("native/debug-sse", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let stamp = Int(Date().timeIntervalSince1970 * 1000)
    let safeModel = model.replacingOccurrences(of: "/", with: "_")
    let fileURL = dir.appendingPathComponent("sse-\(stamp)-\(provider)-\(safeModel).jsonl")
    FileManager.default.createFile(atPath: fileURL.path, contents: nil)
    self.fileHandle = try? FileHandle(forWritingTo: fileURL)
  }

  func record(kind: String, payload: String) {
    guard let fileHandle else { return }
    let entry: [String: Any] = [
      "ts": Date().timeIntervalSince1970,
      "kind": kind,
      "payload": payload,
    ]
    if let data = try? JSONSerialization.data(withJSONObject: entry) {
      fileHandle.write(data)
      fileHandle.write(Data([0x0A]))
    }
  }

  deinit {
    try? fileHandle?.close()
  }
}

public enum DirectLLMClient {
  /// Persistent HTTP/2-capable session tuned for low-TTFT streaming and connection reuse across turns.
  public static let sharedSession: URLSession = {
    let config = URLSessionConfiguration.default
    config.httpMaximumConnectionsPerHost = 6
    config.timeoutIntervalForRequest = 180
    config.timeoutIntervalForResource = 600
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.waitsForConnectivity = false
    return URLSession(configuration: config)
  }()

  /// Silently warms DNS + TLS + HTTP/2 connection pool for an LLM endpoint so the first prompt avoids cold handshake latency.
  public static func prewarmConnection(endpointURL: String) async {
    guard let url = URL(string: endpointURL),
      var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return }
    comps.path = "/"
    comps.query = nil
    comps.fragment = nil
    guard let originURL = comps.url else { return }
    var req = URLRequest(url: originURL)
    req.httpMethod = "HEAD"
    req.timeoutInterval = 5
    _ = try? await sharedSession.data(for: req)
  }

  /// Backwards-compatible convenience for plain ChatMessage arrays without tools.
  public static func streamCompletion(
    config: DirectLLMConfig,
    systemPrompt: String,
    messages: [ChatMessage]
  ) -> AsyncThrowingStream<LLMStreamEvent, Error> {
    let wireMessages: [AgentWireMessage] = messages.compactMap { msg in
      switch msg.role {
      case .user: return .user(msg.text)
      case .assistant: return .assistant(text: msg.text, toolCalls: [])
      case .system: return nil
      }
    }
    return streamTurn(
      config: config,
      systemPrompt: systemPrompt,
      messages: wireMessages,
      tools: []
    )
  }

  /// Deterministic exponential transient-retry ladder: 0.9s → 1.8s → 3.6s (capped).
  public static func transientRetryBaseDelay(attempt: Int) -> TimeInterval {
    let base = 0.9 * pow(2.0, Double(max(0, attempt - 1)))
    return min(base, 3.6)
  }

  /// Streams a single model turn supporting full tool definitions, reasoning deltas, prompt caching, and transient HTTP retries.
  public static func streamTurn(
    config: DirectLLMConfig,
    systemPrompt: String,
    messages: [AgentWireMessage],
    tools: [NativeToolDefinition],
    session: URLSession = DirectLLMClient.sharedSession
  ) -> AsyncThrowingStream<LLMStreamEvent, Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          guard let url = URL(string: config.endpointURL) else {
            throw DirectLLMError.badURL
          }
          let trimmedKey = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !trimmedKey.isEmpty else {
            throw DirectLLMError.missingCredentials
          }

          let request = try buildRequest(
            url: url,
            config: config,
            apiKey: trimmedKey,
            systemPrompt: systemPrompt,
            messages: messages,
            tools: tools
          )

          var lastError: Error?
          // Transient-failure ladder: 429 keeps a short 2-attempt window (the app-level
          // Auto-Pilot resume queue owns quota waits), while 529/5xx get 3 attempts
          // with an exponential 0.9s → 1.8s → 3.6s jittered backoff.
          let hardMaxAttempts = 3
          for attempt in 1...hardMaxAttempts {
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
              var errorBody = ""
              for try await line in bytes.lines {
                errorBody.append(line)
                if errorBody.count > 600 { break }
              }
              let isRateLimit = http.statusCode == 429
              let retryable = isRateLimit || http.statusCode == 529 || (500...504).contains(http.statusCode)
              // Surface the server's own wait hint so the busyness tracker can name a retry instant.
              let retryAfter: TimeInterval? = (isRateLimit || http.statusCode == 529)
                ? ModelBusynessTracker.parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
                : nil
              let err = DirectLLMError.httpStatus(http.statusCode, errorBody.isEmpty ? "Request failed" : errorBody, retryAfter: retryAfter)
              if retryable && attempt < (isRateLimit ? 2 : hardMaxAttempts) {
                lastError = err
                let jittered = max(0.2, transientRetryBaseDelay(attempt: attempt) * Double.random(in: 0.75...1.25))
                try await Task.sleep(nanoseconds: UInt64(jittered * 1_000_000_000))
                continue
              }
              throw err
            }

            let debugTap = SSEDebugTap(provider: config.provider.rawValue, model: config.model)

            switch config.provider.wireProtocol {
            case .anthropicMessages:
              var parser = AnthropicSSEParser()
              var emittedCompleted = false
              for try await line in bytes.lines {
                try Task.checkCancellation()
                guard line.hasPrefix("data:") else { continue }
                let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                guard !payload.isEmpty else { continue }
                debugTap?.record(kind: "raw_anthropic", payload: payload)
                let events = try parser.consumePayload(payload)
                if events.isEmpty, payload != "[DONE]",
                  let data = payload.data(using: .utf8),
                  (try? JSONSerialization.jsonObject(with: data)) == nil
                {
                  debugTap?.record(kind: "parse_error", payload: payload)
                }
                for ev in events {
                  if case .completed(let reason) = ev {
                    emittedCompleted = true
                    debugTap?.record(kind: "completed", payload: reason ?? "nil")
                  }
                  continuation.yield(ev)
                }
              }
              for ev in parser.flushPendingToolCalls() {
                continuation.yield(ev)
              }
              if !emittedCompleted {
                debugTap?.record(kind: "completed_eof", payload: "nil")
                continuation.yield(.completed(stopReason: nil))
              }

            case .openAIChatCompletions:
              var parser = OpenAISSEParser()
              var emittedCompleted = false
              for try await line in bytes.lines {
                try Task.checkCancellation()
                guard line.hasPrefix("data:") else { continue }
                let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                guard !payload.isEmpty else { continue }
                debugTap?.record(kind: "raw_openai", payload: payload)
                let events = try parser.consumePayload(payload)
                if events.isEmpty, payload != "[DONE]",
                  let data = payload.data(using: .utf8),
                  (try? JSONSerialization.jsonObject(with: data)) == nil
                {
                  debugTap?.record(kind: "parse_error", payload: payload)
                }
                for ev in events {
                  if case .completed(let reason) = ev {
                    emittedCompleted = true
                    debugTap?.record(kind: "completed", payload: reason ?? "nil")
                  }
                  continuation.yield(ev)
                }
                if payload == "[DONE]" { break }
              }
              for ev in parser.flushPendingToolCalls() {
                continuation.yield(ev)
              }
              if !emittedCompleted {
                debugTap?.record(kind: "completed_eof", payload: "nil")
                continuation.yield(.completed(stopReason: nil))
              }
            }

            continuation.finish()
            return
          }

          if let lastError { throw lastError }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }

      continuation.onTermination = { _ in
        task.cancel()
      }
    }
  }

  public static func buildRequest(
    url: URL,
    config: DirectLLMConfig,
    apiKey: String,
    systemPrompt: String,
    messages: [AgentWireMessage],
    tools: [NativeToolDefinition]
  ) throws -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    for (header, value) in ZCodeClientIdentity.sourceHeaders(appVersion: ZCodeClientIdentity.appVersion) {
      request.setValue(value, forHTTPHeaderField: header)
    }
    request.timeoutInterval = 180

    switch config.provider.wireProtocol {
    case .anthropicMessages:
      request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
      request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

      var encodedMessages: [[String: Any]] = messages.compactMap { msg in
        switch msg {
        case .user(let text, let images):
          if images.isEmpty {
            return ["role": "user", "content": text]
          }
          var blocks: [[String: Any]] = images.map { img in
            [
              "type": "image",
              "source": [
                "type": "base64",
                "media_type": img.mimeType,
                "data": img.base64Data,
              ],
            ]
          }
          if !text.isEmpty {
            blocks.append(["type": "text", "text": text])
          }
          return ["role": "user", "content": blocks]
        case .assistant(let text, let toolCalls):
          var blocks: [[String: Any]] = []
          if !text.isEmpty {
            blocks.append(["type": "text", "text": text])
          }
          for call in toolCalls {
            blocks.append([
              "type": "tool_use",
              "id": call.id,
              "name": call.name,
              "input": call.parsedArguments,
            ])
          }
          guard !blocks.isEmpty else { return nil }
          return ["role": "assistant", "content": blocks]
        case .toolResults(let results):
          let blocks: [[String: Any]] = results.map { res in
            [
              "type": "tool_result",
              "tool_use_id": res.toolCallID,
              "content": res.content,
              "is_error": res.isError,
            ]
          }
          return ["role": "user", "content": blocks]
        }
      }

      // Attach an ephemeral prompt-cache breakpoint to the latest message boundary so multi-turn
      // agent tool loops reuse cached input tokens across turns (3 total breakpoints: system, last tool, last message).
      if !encodedMessages.isEmpty {
        let lastIdx = encodedMessages.count - 1
        var lastMsg = encodedMessages[lastIdx]
        if let textContent = lastMsg["content"] as? String {
          lastMsg["content"] = [
            [
              "type": "text",
              "text": textContent,
              "cache_control": ["type": "ephemeral"],
            ],
          ]
          encodedMessages[lastIdx] = lastMsg
        } else if var blocks = lastMsg["content"] as? [[String: Any]], !blocks.isEmpty {
          var lastBlock = blocks[blocks.count - 1]
          lastBlock["cache_control"] = ["type": "ephemeral"]
          blocks[blocks.count - 1] = lastBlock
          lastMsg["content"] = blocks
          encodedMessages[lastIdx] = lastMsg
        }
      }

      let effectiveMaxTokens: Int
      if let budget = config.reasoningEffort.anthropicBudgetTokens {
        effectiveMaxTokens = max(config.maxTokens, budget + 4096)
      } else {
        effectiveMaxTokens = config.maxTokens
      }

      var body: [String: Any] = [
        "model": config.model,
        "max_tokens": effectiveMaxTokens,
        "stream": true,
        "system": [
          [
            "type": "text",
            "text": systemPrompt,
            "cache_control": ["type": "ephemeral"],
          ],
        ],
        "messages": encodedMessages,
      ]
      if let budget = config.reasoningEffort.anthropicBudgetTokens {
        body["thinking"] = [
          "type": "enabled",
          "budget_tokens": budget,
        ]
      }
      if !tools.isEmpty {
        body["tools"] = tools.enumerated().map { idx, tool in
          tool.toAnthropicDict(cacheControl: idx == tools.count - 1)
        }
      }
      request.httpBody = try JSONSerialization.data(withJSONObject: body)

    case .openAIChatCompletions:
      request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

      var encodedMessages: [[String: Any]] = [
        ["role": "system", "content": systemPrompt],
      ]
      for msg in messages {
        switch msg {
        case .user(let text, let images):
          if images.isEmpty {
            encodedMessages.append(["role": "user", "content": text])
          } else {
            var parts: [[String: Any]] = []
            if !text.isEmpty {
              parts.append(["type": "text", "text": text])
            }
            for img in images {
              parts.append([
                "type": "image_url",
                "image_url": ["url": "data:\(img.mimeType);base64,\(img.base64Data)"],
              ])
            }
            encodedMessages.append(["role": "user", "content": parts])
          }
        case .assistant(let text, let toolCalls):
          var entry: [String: Any] = ["role": "assistant", "content": text]
          if !toolCalls.isEmpty {
            entry["tool_calls"] = toolCalls.map { call in
              [
                "id": call.id,
                "type": "function",
                "function": [
                  "name": call.name,
                  "arguments": call.argumentsJSON,
                ],
              ]
            }
          }
          encodedMessages.append(entry)
        case .toolResults(let results):
          for res in results {
            encodedMessages.append([
              "role": "tool",
              "tool_call_id": res.toolCallID,
              "content": res.content,
            ])
          }
        }
      }

      var body: [String: Any] = [
        "model": config.model,
        "stream": true,
        "stream_options": ["include_usage": true],
        "messages": encodedMessages,
      ]
      if let effort = config.reasoningEffort.openAIReasoningEffort {
        body["reasoning_effort"] = effort
      }
      if !tools.isEmpty {
        body["tools"] = tools.map { $0.toOpenAIDict() }
      }
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
    }

    return request
  }
}
