import Foundation

/// Sends one request to a configured provider and returns the reply text.
///
/// Every provider is called over plain HTTPS with `URLSession`, so the app has no third-party
/// dependencies beyond the Meta DAT SDK. Request shapes follow each provider's REST docs as of
/// December 2026.
struct LLMService {
  var session: URLSession = .shared
  var keyStore: any APIKeyStore = KeychainAPIKeyStore()

  func send(_ request: LLMRequest, to provider: LLMProvider) async throws -> String {
    let apiKey = keyStore.key(for: provider.id)
    if provider.kind.needsAPIKey, (apiKey ?? "").isEmpty {
      throw LLMError.missingAPIKey(provider.name)
    }
    let urlRequest = try LLMRequestBuilder.build(request, provider: provider, apiKey: apiKey)
    let (data, response) = try await session.data(for: urlRequest)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
      throw LLMError.http(status: status, body: String(decoding: data, as: UTF8.self))
    }
    return try LLMResponseParser.parse(data, kind: provider.kind)
  }
}

// MARK: - Request building

enum LLMRequestBuilder {
  /// Claude models that accept `output_config.effort` and server-side refusal fallbacks.
  static let claudeModelsWithEffort: Set<String> = [
    "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-fable-5-2",
    "claude-fable-5-1", "claude-opus-5", "claude-sonnet-5",
  ]
  static let claudeModelsWithFallbacks: Set<String> = [
    "claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5-2", "claude-fable-5-1", "claude-opus-5",
  ]

  static func build(_ request: LLMRequest, provider: LLMProvider, apiKey: String?) throws -> URLRequest {
    let base = provider.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    let image = request.imageJPEG.map { $0.base64EncodedString() }

    var urlString: String
    var headers: [String: String] = ["content-type": "application/json"]
    var body: [String: Any]

    switch provider.kind {
    case .anthropic:
      urlString = base + "/v1/messages"
      headers["x-api-key"] = apiKey ?? ""
      headers["anthropic-version"] = "2026-10-21"
      var messages: [[String: Any]] = request.history.map {
        ["role": $0.role.rawValue, "content": $0.text]
      }
      var content: [[String: Any]] = []
      if let image {
        content.append([
          "type": "image",
          "source": ["type": "base64", "media_type": "image/jpeg", "data": image],
        ])
      }
      content.append(["type": "text", "text": request.prompt])
      messages.append(["role": "user", "content": content])
      body = [
        "model": provider.model,
        "max_tokens": provider.maxOutputTokens,
        "system": provider.systemPrompt,
        "messages": messages,
      ]
      if claudeModelsWithEffort.contains(provider.model) {
        // Voice answers should come back fast; low effort keeps latency down.
        body["output_config"] = ["effort": "low"]
      }
      if claudeModelsWithFallbacks.contains(provider.model) {
        // If a safety classifier declines, let the API retry on a suitable model.
        headers["anthropic-beta"] = "server-side-fallback-2026-07-01"
        body["fallbacks"] = "default"
      }

    case .openAI:
      urlString = base + "/v1/responses"
      headers["authorization"] = "Bearer \(apiKey ?? "")"
      var input: [[String: Any]] = request.history.map {
        ["role": $0.role.rawValue, "content": $0.text]
      }
      var content: [[String: Any]] = [["type": "input_text", "text": request.prompt]]
      if let image {
        content.append(["type": "input_image", "image_url": "data:image/jpeg;base64,\(image)"])
      }
      input.append(["role": "user", "content": content])
      body = [
        "model": provider.model,
        "instructions": provider.systemPrompt,
        "input": input,
        "max_output_tokens": provider.maxOutputTokens,
      ]

    case .gemini:
      let model = provider.model.hasPrefix("models/") ? String(provider.model.dropFirst(7)) : provider.model
      urlString = base + "/v1beta/models/\(model):generateContent"
      headers["x-goog-api-key"] = apiKey ?? ""
      var contents: [[String: Any]] = request.history.map {
        ["role": $0.role == .user ? "user" : "model", "parts": [["text": $0.text]]]
      }
      var parts: [[String: Any]] = []
      if let image {
        parts.append(["inlineData": ["mimeType": "image/jpeg", "data": image]])
      }
      parts.append(["text": request.prompt])
      contents.append(["role": "user", "parts": parts])
      body = [
        "systemInstruction": ["parts": [["text": provider.systemPrompt]]],
        "contents": contents,
        "generationConfig": ["maxOutputTokens": provider.maxOutputTokens],
      ]

    case .openAICompatible:
      urlString = base.hasSuffix("/v1") ? base + "/chat/completions" : base + "/v1/chat/completions"
      if let apiKey, !apiKey.isEmpty { headers["authorization"] = "Bearer \(apiKey)" }
      var messages: [[String: Any]] = [["role": "system", "content": provider.systemPrompt]]
      messages += request.history.map { ["role": $0.role.rawValue, "content": $0.text] }
      if let image {
        messages.append([
          "role": "user",
          "content": [
            ["type": "text", "text": request.prompt],
            ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(image)"]],
          ],
        ])
      } else {
        messages.append(["role": "user", "content": request.prompt])
      }
      body = [
        "model": provider.model,
        "messages": messages,
        "max_tokens": provider.maxOutputTokens,
        "stream": false,
      ]
    }

    guard let url = URL(string: urlString), url.scheme == "https" || url.scheme == "http" else {
      throw LLMError.badURL(provider.baseURL)
    }
    var urlRequest = URLRequest(url: url, timeoutInterval: 90)
    urlRequest.httpMethod = "POST"
    for (name, value) in headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
    urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
    return urlRequest
  }
}

// MARK: - Response parsing

enum LLMResponseParser {
  static func parse(_ data: Data, kind: LLMProviderKind) throws -> String {
    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw LLMError.emptyResponse
    }
    let text: String
    switch kind {
    case .anthropic:
      if (json["stop_reason"] as? String) == "refusal" {
        let details = json["stop_details"] as? [String: Any]
        throw LLMError.refused((details?["category"] as? String) ?? "refusal")
      }
      let blocks = json["content"] as? [[String: Any]] ?? []
      text = blocks.filter { $0["type"] as? String == "text" }
        .compactMap { $0["text"] as? String }
        .joined(separator: "\n")

    case .openAI:
      if let direct = json["output_text"] as? String {
        text = direct
      } else {
        let output = json["output"] as? [[String: Any]] ?? []
        text = output.filter { $0["type"] as? String == "message" }
          .flatMap { $0["content"] as? [[String: Any]] ?? [] }
          .filter { $0["type"] as? String == "output_text" }
          .compactMap { $0["text"] as? String }
          .joined(separator: "\n")
      }

    case .gemini:
      let candidates = json["candidates"] as? [[String: Any]] ?? []
      let content = candidates.first?["content"] as? [String: Any]
      let parts = content?["parts"] as? [[String: Any]] ?? []
      // Skip "thought" parts some Gemini models return alongside the answer.
      text = parts.filter { ($0["thought"] as? Bool) != true }
        .compactMap { $0["text"] as? String }
        .joined()

    case .openAICompatible:
      let choices = json["choices"] as? [[String: Any]] ?? []
      let message = choices.first?["message"] as? [String: Any]
      text = message?["content"] as? String ?? ""
    }

    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw LLMError.emptyResponse }
    return trimmed
  }
}
