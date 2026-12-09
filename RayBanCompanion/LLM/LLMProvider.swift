import Foundation

/// The wire protocol a provider speaks. Each kind has its own client in `LLMClients.swift`.
enum LLMProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
  /// Anthropic Messages API (`POST /v1/messages`).
  case anthropic
  /// OpenAI Responses API (`POST /v1/responses`).
  case openAI
  /// Google Gemini API (`POST /v1beta/models/{model}:generateContent`).
  case gemini
  /// Any server that speaks OpenAI Chat Completions (`POST /v1/chat/completions`):
  /// Ollama, LM Studio, llama.cpp server, vLLM, OpenRouter, Groq, Together and so on.
  case openAICompatible

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .anthropic: "Anthropic (Claude)"
    case .openAI: "OpenAI (ChatGPT)"
    case .gemini: "Google Gemini"
    case .openAICompatible: "OpenAI-compatible / local"
    }
  }

  var defaultBaseURL: String {
    switch self {
    case .anthropic: "https://api.anthropic.com"
    case .openAI: "https://api.openai.com"
    case .gemini: "https://generativelanguage.googleapis.com"
    case .openAICompatible: "http://192.168.1.10:11434"  // Ollama default port; LM Studio uses :1234
    }
  }

  /// Suggested model IDs, checked against each provider's docs in December 2026.
  /// The model field is free text, so any newer ID can be typed in.
  var suggestedModels: [String] {
    switch self {
    case .anthropic: ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-fable-5-2"]
    case .openAI: ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6-luna"]
    case .gemini: ["gemini-3.8-flash", "gemini-4-argon", "gemini-3.5-flash-lite"]
    case .openAICompatible: ["llama3.2-vision", "qwen2.5vl", "gemma3"]
    }
  }

  var needsAPIKey: Bool { self != .openAICompatible }
}

/// One configured assistant. API keys live in the Keychain, keyed by `id`, never in this struct.
struct LLMProvider: Codable, Identifiable, Hashable, Sendable {
  var id: UUID = UUID()
  var name: String
  var kind: LLMProviderKind
  var baseURL: String
  var model: String
  /// Phrases that route a spoken request here, for example "ask claude" or "hey claude".
  var triggerPhrases: [String]
  var systemPrompt: String = LLMProvider.defaultSystemPrompt
  /// Attach the latest glasses camera frame to each request (needs a vision model).
  var attachCameraFrame: Bool = false
  var maxOutputTokens: Int = 1024
  var isEnabled: Bool = true

  static let defaultSystemPrompt = """
    You are a voice assistant heard through smart glasses. Answer in one to three short spoken \
    sentences. Do not use markdown, lists, or emoji. If an image is attached, it is what the \
    wearer is looking at right now.
    """

  static let defaults: [LLMProvider] = [
    LLMProvider(
      name: "Claude", kind: .anthropic, baseURL: LLMProviderKind.anthropic.defaultBaseURL,
      model: "claude-opus-5-5", triggerPhrases: ["ask claude", "hey claude", "claude"]),
    LLMProvider(
      name: "ChatGPT", kind: .openAI, baseURL: LLMProviderKind.openAI.defaultBaseURL,
      model: "gpt-6.2-sol", triggerPhrases: ["ask chatgpt", "ask chat gpt", "ask gpt", "ask openai"]),
    LLMProvider(
      name: "Gemini", kind: .gemini, baseURL: LLMProviderKind.gemini.defaultBaseURL,
      model: "gemini-3.8-flash", triggerPhrases: ["ask gemini", "hey gemini"]),
    LLMProvider(
      name: "Local", kind: .openAICompatible, baseURL: LLMProviderKind.openAICompatible.defaultBaseURL,
      model: "llama3.2-vision", triggerPhrases: ["ask local", "ask llama", "ask ollama"],
      isEnabled: false),
  ]
}

/// One turn sent to a provider.
struct LLMRequest: Sendable {
  var prompt: String
  /// JPEG bytes of the current glasses frame, when the provider asks for it.
  var imageJPEG: Data?
  /// Earlier turns with the same provider, oldest first, for follow-up questions.
  var history: [LLMTurn] = []
}

struct LLMTurn: Codable, Hashable, Sendable {
  enum Role: String, Codable, Sendable { case user, assistant }
  var role: Role
  var text: String
}

enum LLMError: LocalizedError {
  case missingAPIKey(String)
  case badURL(String)
  case http(status: Int, body: String)
  case emptyResponse
  case refused(String)

  var errorDescription: String? {
    switch self {
    case .missingAPIKey(let name): "No API key set for \(name). Add one in Settings."
    case .badURL(let url): "The base URL \"\(url)\" is not valid."
    case .http(let status, let body): "The provider returned HTTP \(status): \(body.prefix(300))"
    case .emptyResponse: "The provider returned no text."
    case .refused(let detail): "The model declined to answer (\(detail))."
    }
  }
}
