import Foundation
import Observation

/// One question and its answer, shown in the Assistant tab.
struct Exchange: Identifiable {
  let id = UUID()
  let date = Date()
  var providerName: String
  var question: String
  var answer: String?
  var error: String?
  var includedImage: Bool
}

/// Hands-free assistant: hears the wearer, picks the provider from the trigger phrase
/// ("ask Claude ...", "ask Gemini ..."), sends the question (optionally with what the glasses
/// see), and speaks the answer back through the glasses.
@Observable
final class VoiceAssistant {
  var isHandsFree = false
  var isPushToTalk = false
  var isThinking = false
  var isSpeaking = false
  var partialTranscript = ""
  var lastHeard = ""
  var log: [Exchange] = []
  var errorMessage: String?

  private let store: ProviderStore
  private let settings: AppSettings
  private let glasses: GlassesManager
  private let service: LLMService
  private let listener = PhoneSpeechListener()
  private let output = SpeechOutput()
  private let chimes = Chimes()
  private var history: [UUID: [LLMTurn]] = [:]
  private var stopListeningAfterPushToTalk = false

  /// Phrases that suggest the question is about what the wearer is looking at.
  static let visualCues = [
    "look", "looking", "see", "what is this", "what's this", "read this", "read that",
    "in front of me", "this sign", "translate this", "identify",
  ]

  init(store: ProviderStore, settings: AppSettings, glasses: GlassesManager) {
    self.store = store
    self.settings = settings
    self.glasses = glasses
    self.service = LLMService(keyStore: store.keyStore)

    listener.onPartial = { [weak self] text in
      Task { @MainActor in self?.partialTranscript = text }
    }
    listener.onUtterance = { [weak self] text in
      Task { @MainActor in self?.heard(text) }
    }
    glasses.onTranscription = { [weak self] text, isFinal in
      guard let self else { return }
      if isFinal { self.heard(text) } else { self.partialTranscript = text }
    }
    glasses.onDoublePress = { [weak self] in self?.startPushToTalk() }
  }

  // MARK: Listening

  func setHandsFree(_ on: Bool) async {
    errorMessage = nil
    if on {
      if settings.voiceEngine == .glasses {
        if await glasses.acquireSession() { await glasses.startGlassesSpeech() }
        glasses.releaseSession()  // Speech now keeps the session open.
      } else {
        guard await PhoneSpeechListener.requestAuthorization() else {
          errorMessage = PhoneSpeechListener.ListenerError.notAuthorized.localizedDescription
          return
        }
        do {
          try listener.start()
        } catch {
          errorMessage = error.localizedDescription
          return
        }
      }
      isHandsFree = true
      chime(.listen)
    } else {
      listener.stop()
      glasses.stopGlassesSpeech()
      isHandsFree = false
      isPushToTalk = false
      partialTranscript = ""
    }
  }

  /// Listens for one utterance and sends it to the matching provider, or the default
  /// provider when no trigger phrase is used.
  func startPushToTalk() {
    Task {
      stopListeningAfterPushToTalk = !isHandsFree
      if isHandsFree { chime(.listen) } else { await setHandsFree(true) }
      isPushToTalk = isHandsFree
    }
  }

  private func heard(_ text: String) {
    partialTranscript = ""
    lastHeard = text
    guard !isSpeaking else { return }
    let pushToTalk = isPushToTalk
    let router =
      pushToTalk
      ? VoiceRouter(providers: store.providers.filter(\.isEnabled), fallback: store.defaultProvider)
      : store.router
    if pushToTalk {
      isPushToTalk = false
      if stopListeningAfterPushToTalk { Task { await setHandsFree(false) } }
    }
    guard let match = router.route(text) else { return }
    guard !match.query.isEmpty else {
      say("What would you like to ask \(match.provider.name)?")
      return
    }
    Task { await ask(match.query, provider: match.provider) }
  }

  // MARK: Asking

  /// Sends a question to a provider. Also used by the text box in the Assistant tab.
  func ask(_ question: String, provider: LLMProvider) async {
    let previous = settings.keepConversationContext ? Array((history[provider.id] ?? []).suffix(10)) : []
    var exchange = Exchange(providerName: provider.name, question: question, includedImage: false)
    log.insert(exchange, at: 0)
    isThinking = true
    chime(.think)
    defer { isThinking = false }

    var image: Data?
    var takePhoto: (() async -> Data?)?
    switch provider.visionMode {
    case .always:
      image = await glasses.lookSnapshot()
    case .keywords:
      if Self.soundsVisual(question) { image = await glasses.lookSnapshot() }
    case .tool:
      takePhoto = { [weak self] in await self?.glasses.lookSnapshot() }
    case .never:
      break
    }

    do {
      let reply = try await service.send(
        LLMRequest(prompt: question, imageJPEG: image, history: previous), to: provider,
        takePhoto: takePhoto)
      let answer = reply.text
      exchange.answer = answer
      exchange.includedImage = reply.usedPhoto
      chime(.done)
      history[provider.id, default: []] += [
        LLMTurn(role: .user, text: question), LLMTurn(role: .assistant, text: answer),
      ]
      update(exchange)
      say(answer)
    } catch {
      exchange.error = error.localizedDescription
      update(exchange)
      say("Sorry, \(provider.name) had a problem. \(error.localizedDescription)")
    }
  }

  static func soundsVisual(_ question: String) -> Bool {
    let lowered = question.lowercased()
    return visualCues.contains { lowered.contains($0) }
  }

  func clearConversation() {
    history.removeAll()
    log.removeAll()
  }

  private func update(_ exchange: Exchange) {
    if let index = log.firstIndex(where: { $0.id == exchange.id }) { log[index] = exchange }
  }

  // MARK: Speaking

  private func say(_ text: String) {
    guard settings.speakReplies else { return }
    let resumeListening = isHandsFree && settings.voiceEngine == .phone
    if resumeListening { listener.stop() }
    isSpeaking = true
    output.speak(text, rate: settings.speechRate) { [weak self] in
      guard let self else { return }
      self.isSpeaking = false
      if resumeListening, self.isHandsFree {
        try? self.listener.start()
      } else {
        self.output.releaseAudio()  // Let music or podcasts resume.
      }
    }
  }

  private func chime(_ kind: Chimes.Kind) {
    if settings.playChimes { chimes.play(kind) }
  }

  func stopSpeaking() { output.stop() }
}
