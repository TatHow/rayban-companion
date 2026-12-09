import Foundation

/// The model's answer, and whether it looked through the glasses to give it.
struct LLMReply {
  var text: String
  var usedPhoto: Bool
}

/// A request from the model to run the `take_photo` tool.
///
/// `echo` holds what must be sent back to the provider unchanged before the tool result
/// (Anthropic content blocks, Responses output items, a Gemini content, or a chat message).
struct PhotoToolCall {
  var id: String
  var echo: Any
}

/// Sends a request to a configured provider and returns the reply text.
///
/// Every provider is called over plain HTTPS with `URLSession`, so the app has no third-party
/// dependencies beyond the Meta DAT SDK. Request shapes follow each provider's REST docs as of
/// December 2026.
struct LLMService {
  var session: URLSession = .shared
  var keyStore: any APIKeyStore = KeychainAPIKeyStore()

  /// Sends `request`. When `takePhoto` is given, the model gets a `take_photo` tool and the
  /// closure runs only if the model calls it.
  func send(
    _ request: LLMRequest, to provider: LLMProvider,
    takePhoto: (() async -> Data?)? = nil
  ) async throws -> LLMReply {
    let apiKey = keyStore.key(for: provider.id)
    if provider.kind.needsAPIKey, (apiKey ?? "").isEmpty {
      throw LLMError.missingAPIKey(provider.name)
    }
    var body = LLMRequestBuilder.body(for: request, provider: provider, withPhotoTool: takePhoto != nil)
    var usedPhoto = request.imageJPEG != nil

    for round in 0..<3 {
      let urlRequest = try LLMRequestBuilder.urlRequest(body: body, provider: provider, apiKey: apiKey)
      let (data, response) = try await session.data(for: urlRequest)
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      guard (200..<300).contains(status) else {
        throw LLMError.http(status: status, body: String(decoding: data, as: UTF8.self))
      }
      if round < 2, let takePhoto, let call = try LLMResponseParser.photoToolCall(data, kind: provider.kind) {
        let photo = await takePhoto()
        if photo != nil { usedPhoto = true }
        LLMRequestBuilder.appendPhotoResult(photo, for: call, to: &body, kind: provider.kind)
        continue
      }
      return LLMReply(text: try LLMResponseParser.parse(data, kind: provider.kind), usedPhoto: usedPhoto)
    }
    throw LLMError.emptyResponse
  }
}

// MARK: - Request building

enum LLMRequestBuilder {
  static let photoToolName = "take_photo"
  static let photoToolDescription =
    "Take a photo with the camera on the user's smart glasses, showing what they are looking at right now. "
    + "Call this when the question depends on what the user can see, such as 'what is this', "
    + "'read this', or 'what am I looking at'. Do not call it for general questions."

  /// Claude models that accept `output_config.effort` and server-side refusal fallbacks.
  static let claudeModelsWithEffort: Set<String> = [
    "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-fable-5-2",
    "claude-fable-5-1", "claude-opus-5", "claude-sonnet-5",
  ]
  static let claudeModelsWithFallbacks: Set<String> = [
    "claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5-2", "claude-fable-5-1", "claude-opus-5",
  ]

  /// Builds a single request without tools. Kept as one call for tests and simple use.
  static func build(_ request: LLMRequest, provider: LLMProvider, apiKey: String?) throws -> URLRequest {
    try urlRequest(body: body(for: request, provider: provider, withPhotoTool: false),
                   provider: provider, apiKey: apiKey)
  }

  /// The JSON body for `request`, optionally offering the `take_photo` tool.
  static func body(for request: LLMRequest, provider: LLMProvider, withPhotoTool: Bool) -> [String: Any] {
    let image = request.imageJPEG.map { $0.base64EncodedString() }
    let emptySchema: [String: Any] = [
      "type": "object", "properties": [String: Any](), "additionalProperties": false,
    ]
    var body: [String: Any]

    switch provider.kind {
    case .anthropic:
      var messages: [[String: Any]] = request.history.map {
        ["role": $0.role.rawValue, "content": $0.text]
      }
      var content: [[String: Any]] = []
      if let image { content.append(anthropicImage(image)) }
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
        body["fallbacks"] = "default"
      }
      if withPhotoTool {
        body["tools"] = [[
          "name": photoToolName, "description": photoToolDescription,
          "input_schema": ["type": "object", "properties": [String: Any]()],
        ]]
      }

    case .openAI:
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
      if withPhotoTool {
        body["tools"] = [[
          "type": "function", "name": photoToolName, "description": photoToolDescription,
          "parameters": emptySchema, "strict": true,
        ]]
      }

    case .gemini:
      var contents: [[String: Any]] = request.history.map {
        ["role": $0.role == .user ? "user" : "model", "parts": [["text": $0.text]]]
      }
      var parts: [[String: Any]] = []
      if let image { parts.append(["inlineData": ["mimeType": "image/jpeg", "data": image]]) }
      parts.append(["text": request.prompt])
      contents.append(["role": "user", "parts": parts])
      body = [
        "systemInstruction": ["parts": [["text": provider.systemPrompt]]],
        "contents": contents,
        "generationConfig": ["maxOutputTokens": provider.maxOutputTokens],
      ]
      if withPhotoTool {
        body["tools"] = [[
          "functionDeclarations": [["name": photoToolName, "description": photoToolDescription]],
        ]]
      }

    case .openAICompatible:
      var messages: [[String: Any]] = [["role": "system", "content": provider.systemPrompt]]
      messages += request.history.map { ["role": $0.role.rawValue, "content": $0.text] }
      if let image {
        messages.append(chatImageMessage(text: request.prompt, image: image))
      } else {
        messages.append(["role": "user", "content": request.prompt])
      }
      body = [
        "model": provider.model,
        "messages": messages,
        "max_tokens": provider.maxOutputTokens,
        "stream": false,
      ]
      if withPhotoTool {
        body["tools"] = [[
          "type": "function",
          "function": [
            "name": photoToolName, "description": photoToolDescription, "parameters": emptySchema,
          ],
        ]]
      }
    }
    return body
  }

  /// Wraps `body` in a POST to the provider's endpoint with its auth headers.
  static func urlRequest(body: [String: Any], provider: LLMProvider, apiKey: String?) throws -> URLRequest {
    let base = provider.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    var urlString: String
    var headers: [String: String] = ["content-type": "application/json"]

    switch provider.kind {
    case .anthropic:
      urlString = base + "/v1/messages"
      headers["x-api-key"] = apiKey ?? ""
      headers["anthropic-version"] = "2026-10-21"
      if body["fallbacks"] != nil {
        headers["anthropic-beta"] = "server-side-fallback-2026-07-01"
      }
    case .openAI:
      urlString = base + "/v1/responses"
      headers["authorization"] = "Bearer \(apiKey ?? "")"
    case .gemini:
      let model = provider.model.hasPrefix("models/") ? String(provider.model.dropFirst(7)) : provider.model
      urlString = base + "/v1beta/models/\(model):generateContent"
      headers["x-goog-api-key"] = apiKey ?? ""
    case .openAICompatible:
      urlString = base.hasSuffix("/v1") ? base + "/chat/completions" : base + "/v1/chat/completions"
      if let apiKey, !apiKey.isEmpty { headers["authorization"] = "Bearer \(apiKey)" }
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

  /// Appends the model's tool call and its result (the photo, or a note that none was available).
  static func appendPhotoResult(
    _ photo: Data?, for call: PhotoToolCall, to body: inout [String: Any], kind: LLMProviderKind
  ) {
    let image = photo.map { $0.base64EncodedString() }
    let missing = "No photo available: the glasses camera could not be reached."

    switch kind {
    case .anthropic:
      var messages = body["messages"] as? [[String: Any]] ?? []
      messages.append(["role": "assistant", "content": call.echo])
      let resultContent: Any = image.map { [anthropicImage($0)] } ?? missing
      messages.append([
        "role": "user",
        "content": [["type": "tool_result", "tool_use_id": call.id, "content": resultContent]],
      ])
      body["messages"] = messages

    case .openAI:
      var input = body["input"] as? [[String: Any]] ?? []
      input += call.echo as? [[String: Any]] ?? []
      input.append([
        "type": "function_call_output", "call_id": call.id,
        "output": image == nil ? missing : "Photo taken. It is attached in the next message.",
      ])
      if let image {
        input.append([
          "role": "user",
          "content": [
            ["type": "input_text", "text": "Photo from the glasses:"],
            ["type": "input_image", "image_url": "data:image/jpeg;base64,\(image)"],
          ],
        ])
      }
      body["input"] = input

    case .gemini:
      var contents = body["contents"] as? [[String: Any]] ?? []
      if let echo = call.echo as? [String: Any] { contents.append(echo) }
      var parts: [[String: Any]] = [[
        "functionResponse": [
          "name": photoToolName,
          "response": ["result": image == nil ? missing : "Photo taken; it follows."],
        ],
      ]]
      if let image { parts.append(["inlineData": ["mimeType": "image/jpeg", "data": image]]) }
      contents.append(["role": "user", "parts": parts])
      body["contents"] = contents

    case .openAICompatible:
      var messages = body["messages"] as? [[String: Any]] ?? []
      if let echo = call.echo as? [String: Any] { messages.append(echo) }
      messages.append([
        "role": "tool", "tool_call_id": call.id,
        "content": image == nil ? missing : "Photo taken. It is attached in the next message.",
      ])
      if let image {
        messages.append(chatImageMessage(text: "Photo from the glasses:", image: image))
      }
      body["messages"] = messages
    }
  }

  private static func anthropicImage(_ base64: String) -> [String: Any] {
    ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": base64]]
  }

  private static func chatImageMessage(text: String, image: String) -> [String: Any] {
    [
      "role": "user",
      "content": [
        ["type": "text", "text": text],
        ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(image)"]],
      ],
    ]
  }
}

// MARK: - Response parsing

enum LLMResponseParser {
  /// Returns the model's `take_photo` call, if the response is one.
  static func photoToolCall(_ data: Data, kind: LLMProviderKind) throws -> PhotoToolCall? {
    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    let name = LLMRequestBuilder.photoToolName

    switch kind {
    case .anthropic:
      guard (json["stop_reason"] as? String) == "tool_use" else { return nil }
      let blocks = json["content"] as? [[String: Any]] ?? []
      guard let use = blocks.first(where: { $0["type"] as? String == "tool_use" && $0["name"] as? String == name }),
            let id = use["id"] as? String
      else { return nil }
      // Echo every block unchanged, thinking blocks included.
      return PhotoToolCall(id: id, echo: blocks)

    case .openAI:
      let output = json["output"] as? [[String: Any]] ?? []
      guard let call = output.first(where: { $0["type"] as? String == "function_call" && $0["name"] as? String == name }),
            let id = call["call_id"] as? String
      else { return nil }
      return PhotoToolCall(id: id, echo: output)

    case .gemini:
      let candidates = json["candidates"] as? [[String: Any]] ?? []
      guard let content = candidates.first?["content"] as? [String: Any] else { return nil }
      let parts = content["parts"] as? [[String: Any]] ?? []
      guard let part = parts.first(where: { ($0["functionCall"] as? [String: Any])?["name"] as? String == name })
      else { return nil }
      let id = ((part["functionCall"] as? [String: Any])?["id"] as? String) ?? name
      // Echo the whole content so thought signatures go back as they came.
      var echo = content
      if echo["role"] == nil { echo["role"] = "model" }
      return PhotoToolCall(id: id, echo: echo)

    case .openAICompatible:
      let choices = json["choices"] as? [[String: Any]] ?? []
      guard let message = choices.first?["message"] as? [String: Any] else { return nil }
      let calls = message["tool_calls"] as? [[String: Any]] ?? []
      guard let call = calls.first(where: { ($0["function"] as? [String: Any])?["name"] as? String == name }),
            let id = call["id"] as? String
      else { return nil }
      var echo = message
      if echo["role"] == nil { echo["role"] = "assistant" }
      return PhotoToolCall(id: id, echo: echo)
    }
  }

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
