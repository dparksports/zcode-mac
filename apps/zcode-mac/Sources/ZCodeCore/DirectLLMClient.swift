import Foundation

public struct DirectLLMConfig: Sendable, Equatable {
  public var provider: DirectProviderKind
  public var endpointURL: String
  public var model: String
  public var apiKey: String

  public init(
    provider: DirectProviderKind = .anthropic,
    endpointURL: String? = nil,
    model: String? = nil,
    apiKey: String = ""
  ) {
    self.provider = provider
    self.endpointURL = endpointURL ?? provider.defaultEndpoint
    self.model = model ?? provider.defaultModel
    self.apiKey = apiKey
  }
}

public enum LLMStreamEvent: Sendable {
  case textDelta(String)
  case usage(inputTokens: Int, outputTokens: Int, cacheReadTokens: Int, cacheWriteTokens: Int)
  case completed
}

/// Pure Swift URLSession SSE streaming client (zero npm/undici/node-forge dependencies).
public enum DirectLLMClient {
  public static func streamCompletion(
    config: DirectLLMConfig,
    systemPrompt: String,
    messages: [ChatMessage]
  ) -> AsyncThrowingStream<LLMStreamEvent, Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          guard let url = URL(string: config.endpointURL) else {
            throw URLError(.badURL)
          }
          guard !config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(
              domain: "ZCodeDirectLLM",
              code: 401,
              userInfo: [NSLocalizedDescriptionKey: "Missing API key. Configure it in Settings → Engine & API (stored securely in macOS Keychain)."]
            )
          }

          var request = URLRequest(url: url)
          request.httpMethod = "POST"
          request.setValue("application/json", forHTTPHeaderField: "Content-Type")
          request.timeoutInterval = 120

          let wireMessages: [[String: Any]] = messages
            .filter { $0.role == .user || $0.role == .assistant }
            .map { ["role": $0.role.rawValue, "content": $0.text] }

          switch config.provider {
          case .anthropic:
            request.setValue(config.apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            let body: [String: Any] = [
              "model": config.model,
              "max_tokens": 4096,
              "stream": true,
              "system": [
                [
                  "type": "text",
                  "text": systemPrompt,
                  "cache_control": ["type": "ephemeral"],
                ],
              ],
              "messages": wireMessages,
            ]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

          case .openAICompatible:
            request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
            var fullMessages: [[String: Any]] = [["role": "system", "content": systemPrompt]]
            fullMessages.append(contentsOf: wireMessages)
            let body: [String: Any] = [
              "model": config.model,
              "stream": true,
              "stream_options": ["include_usage": true],
              "messages": fullMessages,
            ]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
          }

          let (bytes, response) = try await URLSession.shared.bytes(for: request)
          if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            var errorBody = ""
            for try await line in bytes.lines {
              errorBody.append(line)
              if errorBody.count > 400 { break }
            }
            throw NSError(
              domain: "ZCodeDirectLLM",
              code: http.statusCode,
              userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(errorBody)"]
            )
          }

          for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }

            switch config.provider {
            case .anthropic:
              let type = json["type"] as? String
              if type == "content_block_delta",
                let delta = json["delta"] as? [String: Any],
                let text = delta["text"] as? String
              {
                continuation.yield(.textDelta(text))
              } else if type == "message_start",
                let msg = json["message"] as? [String: Any],
                let usage = msg["usage"] as? [String: Any]
              {
                continuation.yield(
                  .usage(
                    inputTokens: (usage["input_tokens"] as? Int) ?? 0,
                    outputTokens: (usage["output_tokens"] as? Int) ?? 0,
                    cacheReadTokens: (usage["cache_read_input_tokens"] as? Int) ?? 0,
                    cacheWriteTokens: (usage["cache_creation_input_tokens"] as? Int) ?? 0
                  )
                )
              } else if type == "message_delta",
                let usage = json["usage"] as? [String: Any]
              {
                continuation.yield(
                  .usage(
                    inputTokens: 0,
                    outputTokens: (usage["output_tokens"] as? Int) ?? 0,
                    cacheReadTokens: 0,
                    cacheWriteTokens: 0
                  )
                )
              }

            case .openAICompatible:
              if let choices = json["choices"] as? [[String: Any]],
                let delta = choices.first?["delta"] as? [String: Any],
                let text = delta["content"] as? String
              {
                continuation.yield(.textDelta(text))
              }
              if let usage = json["usage"] as? [String: Any] {
                let cached = ((usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int) ?? 0
                continuation.yield(
                  .usage(
                    inputTokens: (usage["prompt_tokens"] as? Int) ?? 0,
                    outputTokens: (usage["completion_tokens"] as? Int) ?? 0,
                    cacheReadTokens: cached,
                    cacheWriteTokens: 0
                  )
                )
              }
            }
          }

          continuation.yield(.completed)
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
}
