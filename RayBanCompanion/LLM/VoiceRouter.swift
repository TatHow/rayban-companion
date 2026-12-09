import Foundation

/// Decides which assistant an utterance is for, from the trigger phrase it starts with.
///
/// "Ask Claude what is this building" → Claude, "what is this building".
/// Matching ignores case and punctuation, allows a filler word first ("ok, ask Gemini..."),
/// and prefers the longest trigger when two could match ("ask chat gpt" over "ask chat").
struct VoiceRouter {
  struct Match: Equatable {
    var provider: LLMProvider
    var query: String
    /// The trigger that matched, or nil when the fallback provider was used.
    var trigger: String?
  }

  var providers: [LLMProvider]
  /// Used when nothing matches. Leave nil to ignore speech without a trigger.
  var fallback: LLMProvider?

  static let fillerWords: Set<String> = ["ok", "okay", "hey", "um", "uh", "so", "please", "and"]

  func route(_ utterance: String) -> Match? {
    let words = utterance.split(whereSeparator: \.isWhitespace).map(String.init)
    let tokens = words.map(Self.normalize)

    // Try at the start, then after up to two filler words.
    var start = 0
    while start <= 2, start < tokens.count {
      if let match = bestMatch(words: words, tokens: tokens, from: start) { return match }
      guard Self.fillerWords.contains(tokens[start]) || tokens[start].isEmpty else { break }
      start += 1
    }

    guard let fallback else { return nil }
    let query = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
    return query.isEmpty ? nil : Match(provider: fallback, query: query, trigger: nil)
  }

  private func bestMatch(words: [String], tokens: [String], from start: Int) -> Match? {
    var best: (provider: LLMProvider, trigger: String, length: Int)?
    for provider in providers {
      for trigger in provider.triggerPhrases {
        let triggerTokens = Self.tokens(trigger)
        guard !triggerTokens.isEmpty, start + triggerTokens.count <= tokens.count else { continue }
        // Compare after removing empty tokens (pure punctuation like "—").
        let slice = Array(tokens[start..<(start + triggerTokens.count)])
        if slice == triggerTokens, triggerTokens.count > (best?.length ?? 0) {
          best = (provider, trigger, triggerTokens.count)
        }
      }
    }
    guard let best else { return nil }
    var rest = Array(words[(start + best.length)...])
    // "ask Claude to translate this" → "translate this".
    if let first = rest.first, Self.normalize(first) == "to" { rest.removeFirst() }
    let query = rest.joined(separator: " ")
      .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
    return Match(provider: best.provider, query: query, trigger: best.trigger)
  }

  static func normalize(_ word: String) -> String {
    String(word.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
  }

  static func tokens(_ phrase: String) -> [String] {
    phrase.split(whereSeparator: \.isWhitespace).map { normalize(String($0)) }.filter { !$0.isEmpty }
  }
}
