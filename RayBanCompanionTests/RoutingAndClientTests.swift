import XCTest

@testable import RayBanCompanion

final class VoiceRouterTests: XCTestCase {
  let claude = LLMProvider(
    name: "Claude", kind: .anthropic, baseURL: "https://api.anthropic.com", model: "claude-opus-5-5",
    triggerPhrases: ["ask claude", "hey claude"])
  let gpt = LLMProvider(
    name: "ChatGPT", kind: .openAI, baseURL: "https://api.openai.com", model: "gpt-6.2-sol",
    triggerPhrases: ["ask chat gpt", "ask chatgpt", "ask gpt"])
  let gemini = LLMProvider(
    name: "Gemini", kind: .gemini, baseURL: "https://generativelanguage.googleapis.com",
    model: "gemini-3.8-flash", triggerPhrases: ["ask gemini"])

  var router: VoiceRouter { VoiceRouter(providers: [claude, gpt, gemini], fallback: nil) }

  func testRoutesByTriggerAndStripsIt() {
    let match = router.route("Ask Claude what is the tallest building in Singapore?")
    XCTAssertEqual(match?.provider.name, "Claude")
    XCTAssertEqual(match?.query, "what is the tallest building in Singapore")
  }

  func testIgnoresPunctuationAndCase() {
    XCTAssertEqual(router.route("ASK GEMINI, translate good morning to Malay")?.provider.name, "Gemini")
    XCTAssertEqual(router.route("Ask Gemini, translate good morning")?.query, "translate good morning")
  }

  func testAllowsFillerWordFirst() {
    XCTAssertEqual(router.route("Okay ask Claude to summarise this")?.query, "summarise this")
    XCTAssertEqual(router.route("hey, ask gemini hello")?.provider.name, "Gemini")
  }

  func testPrefersLongestTrigger() {
    let match = router.route("ask chat gpt what time is it")
    XCTAssertEqual(match?.provider.name, "ChatGPT")
    XCTAssertEqual(match?.query, "what time is it")
  }

  func testRecognizerSpellingVariant() {
    XCTAssertEqual(router.route("Ask ChatGPT a joke")?.query, "a joke")
  }

  func testNoTriggerWithoutFallbackIsIgnored() {
    XCTAssertNil(router.route("what is the weather"))
    XCTAssertNil(router.route("I was going to ask Claude later"))
  }

  func testFallbackProvider() {
    let r = VoiceRouter(providers: [claude], fallback: gemini)
    let match = r.route("what is the weather")
    XCTAssertEqual(match?.provider.name, "Gemini")
    XCTAssertNil(match?.trigger)
  }

  func testTriggerOnlyGivesEmptyQuery() {
    XCTAssertEqual(router.route("Hey Claude")?.query, "")
  }
}

final class LLMClientTests: XCTestCase {
  func provider(_ kind: LLMProviderKind, model: String = "m", base: String? = nil) -> LLMProvider {
    LLMProvider(name: "P", kind: kind, baseURL: base ?? kind.defaultBaseURL, model: model, triggerPhrases: [])
  }

  func body(_ request: URLRequest) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
  }

  func testAnthropicRequest() throws {
    let request = try LLMRequestBuilder.build(
      LLMRequest(prompt: "hi", imageJPEG: Data([1, 2, 3])),
      provider: provider(.anthropic, model: "claude-opus-5-5"), apiKey: "k")
    XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
    XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "k")
    XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
    let json = try body(request)
    XCTAssertEqual(json["model"] as? String, "claude-opus-5-5")
    XCTAssertNil(json["temperature"])
    XCTAssertEqual(json["fallbacks"] as? String, "default")
    let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
    let content = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
    XCTAssertEqual(content.first?["type"] as? String, "image")
    XCTAssertEqual(content.last?["text"] as? String, "hi")
  }

  func testOpenAICompatibleURLNormalization() throws {
    let a = try LLMRequestBuilder.build(
      LLMRequest(prompt: "hi"), provider: provider(.openAICompatible, base: "http://10.0.0.2:11434"), apiKey: nil)
    XCTAssertEqual(a.url?.absoluteString, "http://10.0.0.2:11434/v1/chat/completions")
    XCTAssertNil(a.value(forHTTPHeaderField: "authorization"))
    let b = try LLMRequestBuilder.build(
      LLMRequest(prompt: "hi"), provider: provider(.openAICompatible, base: "http://10.0.0.2:1234/v1/"), apiKey: "x")
    XCTAssertEqual(b.url?.absoluteString, "http://10.0.0.2:1234/v1/chat/completions")
    XCTAssertEqual(b.value(forHTTPHeaderField: "authorization"), "Bearer x")
  }

  func testGeminiURL() throws {
    let r = try LLMRequestBuilder.build(
      LLMRequest(prompt: "hi"), provider: provider(.gemini, model: "gemini-3.8-flash"), apiKey: "g")
    XCTAssertEqual(
      r.url?.absoluteString,
      "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.8-flash:generateContent")
    XCTAssertEqual(r.value(forHTTPHeaderField: "x-goog-api-key"), "g")
  }

  func testParsers() throws {
    let anthropic = #"{"content":[{"type":"thinking","thinking":""},{"type":"text","text":"Hello"}],"stop_reason":"end_turn"}"#
    XCTAssertEqual(try LLMResponseParser.parse(Data(anthropic.utf8), kind: .anthropic), "Hello")

    let openAI = #"{"output":[{"type":"reasoning"},{"type":"message","content":[{"type":"output_text","text":"Hi"}]}]}"#
    XCTAssertEqual(try LLMResponseParser.parse(Data(openAI.utf8), kind: .openAI), "Hi")

    let gemini = #"{"candidates":[{"content":{"parts":[{"text":"thinking","thought":true},{"text":"Hey"}]}}]}"#
    XCTAssertEqual(try LLMResponseParser.parse(Data(gemini.utf8), kind: .gemini), "Hey")

    let chat = #"{"choices":[{"message":{"role":"assistant","content":"Yo"}}]}"#
    XCTAssertEqual(try LLMResponseParser.parse(Data(chat.utf8), kind: .openAICompatible), "Yo")
  }

  func testAnthropicRefusal() {
    let refusal = #"{"content":[],"stop_reason":"refusal","stop_details":{"category":"cyber"}}"#
    XCTAssertThrowsError(try LLMResponseParser.parse(Data(refusal.utf8), kind: .anthropic))
  }

  // MARK: take_photo tool

  func testPhotoToolOfferedOnlyWhenAsked() {
    let request = LLMRequest(prompt: "what is this")
    for kind in LLMProviderKind.allCases {
      XCTAssertNil(LLMRequestBuilder.body(for: request, provider: provider(kind), withPhotoTool: false)["tools"])
      XCTAssertNotNil(LLMRequestBuilder.body(for: request, provider: provider(kind), withPhotoTool: true)["tools"])
    }
  }

  func testPhotoToolCallParsing() throws {
    let anthropic = #"{"content":[{"type":"thinking","thinking":"","signature":"s"},{"type":"tool_use","id":"toolu_1","name":"take_photo","input":{}}],"stop_reason":"tool_use"}"#
    let a = try XCTUnwrap(LLMResponseParser.photoToolCall(Data(anthropic.utf8), kind: .anthropic))
    XCTAssertEqual(a.id, "toolu_1")
    XCTAssertEqual((a.echo as? [[String: Any]])?.count, 2)

    let openAI = #"{"output":[{"type":"reasoning","id":"r1"},{"type":"function_call","call_id":"call_9","name":"take_photo","arguments":"{}"}]}"#
    XCTAssertEqual(try LLMResponseParser.photoToolCall(Data(openAI.utf8), kind: .openAI)?.id, "call_9")

    let gemini = #"{"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"take_photo","args":{}},"thoughtSignature":"sig"}]}}]}"#
    let g = try XCTUnwrap(LLMResponseParser.photoToolCall(Data(gemini.utf8), kind: .gemini))
    XCTAssertEqual(g.id, "take_photo")

    let chat = #"{"choices":[{"message":{"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"take_photo","arguments":"{}"}}]}}]}"#
    XCTAssertEqual(try LLMResponseParser.photoToolCall(Data(chat.utf8), kind: .openAICompatible)?.id, "c1")

    let plain = #"{"content":[{"type":"text","text":"Hi"}],"stop_reason":"end_turn"}"#
    XCTAssertNil(try LLMResponseParser.photoToolCall(Data(plain.utf8), kind: .anthropic))
  }

  func testAppendPhotoResultAnthropic() throws {
    var body = LLMRequestBuilder.body(
      for: LLMRequest(prompt: "what is this"), provider: provider(.anthropic), withPhotoTool: true)
    let echo: [[String: Any]] = [["type": "tool_use", "id": "toolu_1", "name": "take_photo", "input": [String: Any]()]]
    LLMRequestBuilder.appendPhotoResult(
      Data([9, 9]), for: PhotoToolCall(id: "toolu_1", echo: echo), to: &body, kind: .anthropic)
    let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
    XCTAssertEqual(messages.count, 3)
    XCTAssertEqual(messages[1]["role"] as? String, "assistant")
    let result = try XCTUnwrap((messages[2]["content"] as? [[String: Any]])?.first)
    XCTAssertEqual(result["type"] as? String, "tool_result")
    XCTAssertEqual(result["tool_use_id"] as? String, "toolu_1")
    XCTAssertEqual((result["content"] as? [[String: Any]])?.first?["type"] as? String, "image")
    XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: body))
  }

  func testAppendPhotoResultWithoutPhoto() throws {
    for kind in LLMProviderKind.allCases {
      var body = LLMRequestBuilder.body(
        for: LLMRequest(prompt: "what is this"), provider: provider(kind), withPhotoTool: true)
      let echo: Any = kind == .anthropic || kind == .openAI ? [[String: Any]]() : ["role": "model", "parts": [[String: Any]]()]
      LLMRequestBuilder.appendPhotoResult(nil, for: PhotoToolCall(id: "x", echo: echo), to: &body, kind: kind)
      let text = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
      XCTAssertTrue(text.contains("No photo available"), "\(kind)")
    }
  }
}

final class ChimeTests: XCTestCase {
  func testWavHeader() {
    let data = Chimes.wav(notes: [440, 880])
    XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
    XCTAssertEqual(data.count, 44 + 2 * 2 * Int(22_050 * 0.09))
  }
}

final class StabilizerMathTests: XCTestCase {
  func testCorrectionCancelsJitter() {
    // Content jitters +5, -5, +5, -5 around a still scene.
    let motion = (0..<20).map { i in CGVector(dx: i % 2 == 0 ? 5 : -5, dy: 0) }
    let corrections = VideoStabilizer.corrections(
      for: motion, window: 3, limit: CGSize(width: 100, height: 100))
    // Shaky path alternates 5, 0, 5, 0; corrected positions should be close to the mean (2.5).
    var position: CGFloat = 0
    for i in motion.indices {
      position += motion[i].dx
      if (3..<17).contains(i) { XCTAssertEqual(position + corrections[i].dx, 2.5, accuracy: 0.8) }
    }
  }

  func testCorrectionIsClampedToCrop() {
    let motion = [CGVector(dx: 0, dy: 0), CGVector(dx: 500, dy: 0)] + Array(repeating: .zero, count: 10)
    let corrections = VideoStabilizer.corrections(for: motion, window: 5, limit: CGSize(width: 20, height: 20))
    XCTAssertTrue(corrections.allSatisfy { abs($0.dx) <= 20 })
  }
}
