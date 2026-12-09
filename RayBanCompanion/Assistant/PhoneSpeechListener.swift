import AVFoundation
import Speech

/// Continuous speech recognition on the phone, hearing the glasses microphone.
///
/// When the glasses are connected over Bluetooth, the audio session prefers their hands-free
/// (HFP) microphone, so the wearer can talk without touching the phone. Apple's recognizer
/// doesn't end an utterance by itself while audio keeps flowing, so a pause of
/// `silenceTimeout` after the last change in the transcript ends one; then a fresh request
/// starts for the next utterance.
nonisolated final class PhoneSpeechListener: @unchecked Sendable {
  enum ListenerError: LocalizedError {
    case notAuthorized, unavailable, noMicrophone
    var errorDescription: String? {
      switch self {
      case .notAuthorized: "Speech recognition or microphone access is off. Turn it on in Settings."
      case .unavailable: "Speech recognition isn't available for this language right now."
      case .noMicrophone: "No microphone is available."
      }
    }
  }

  /// Partial transcript while speaking.
  var onPartial: (@Sendable (String) -> Void)?
  /// A finished utterance.
  var onUtterance: (@Sendable (String) -> Void)?
  var onError: (@Sendable (String) -> Void)?

  var silenceTimeout: TimeInterval = 1.4

  private let lock = NSLock()
  private let engine = AVAudioEngine()
  private let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var task: SFSpeechRecognitionTask?
  private var latestText = ""
  private var silenceWork: DispatchWorkItem?
  private var running = false
  private var generation = 0

  static func requestAuthorization() async -> Bool {
    let speech = await withCheckedContinuation { continuation in
      SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
    }
    let mic = await AVAudioApplication.requestRecordPermission()
    return speech && mic
  }

  var isRunning: Bool {
    lock.lock()
    defer { lock.unlock() }
    return running
  }

  func start() throws {
    guard let recognizer, recognizer.isAvailable else { throw ListenerError.unavailable }
    lock.lock()
    if running {
      lock.unlock()
      return
    }
    running = true
    lock.unlock()

    try Self.configureAudioSession()
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else {
      stop()
      throw ListenerError.noMicrophone
    }
    input.removeTap(onBus: 0)
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
      self?.append(buffer)
    }
    engine.prepare()
    try engine.start()
    beginRequest()
  }

  func stop() {
    lock.lock()
    running = false
    generation += 1
    silenceWork?.cancel()
    silenceWork = nil
    let oldTask = task
    let oldRequest = request
    task = nil
    request = nil
    latestText = ""
    lock.unlock()

    oldRequest?.endAudio()
    oldTask?.cancel()
    if engine.isRunning { engine.stop() }
    engine.inputNode.removeTap(onBus: 0)
  }

  // MARK: - Private

  static func configureAudioSession() throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker])
    try session.setActive(true)
    // Prefer the glasses' Bluetooth microphone over the phone's.
    if let glasses = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
      try? session.setPreferredInput(glasses)
    }
  }

  private func append(_ buffer: AVAudioPCMBuffer) {
    lock.lock()
    let request = self.request
    lock.unlock()
    request?.append(buffer)
  }

  private func beginRequest() {
    guard let recognizer else { return }
    let newRequest = SFSpeechAudioBufferRecognitionRequest()
    newRequest.shouldReportPartialResults = true
    if recognizer.supportsOnDeviceRecognition { newRequest.requiresOnDeviceRecognition = true }
    newRequest.taskHint = .search

    lock.lock()
    guard running else {
      lock.unlock()
      return
    }
    generation += 1
    let myGeneration = generation
    request = newRequest
    latestText = ""
    lock.unlock()

    let newTask = recognizer.recognitionTask(with: newRequest) { [weak self] result, error in
      guard let self else { return }
      if let result {
        let text = result.bestTranscription.formattedString
        self.received(text: text, isFinal: result.isFinal, generation: myGeneration)
      } else if error != nil {
        self.restart(after: myGeneration, deliverPending: true)
      }
    }
    lock.lock()
    task = newTask
    lock.unlock()
  }

  private func received(text: String, isFinal: Bool, generation myGeneration: Int) {
    lock.lock()
    guard myGeneration == generation else {
      lock.unlock()
      return
    }
    latestText = text
    silenceWork?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.restart(after: myGeneration, deliverPending: true) }
    silenceWork = work
    lock.unlock()

    if isFinal {
      restart(after: myGeneration, deliverPending: true)
    } else {
      onPartial?(text)
      DispatchQueue.global().asyncAfter(deadline: .now() + silenceTimeout, execute: work)
    }
  }

  /// Ends the current request, delivers what was heard, and starts listening again.
  private func restart(after myGeneration: Int, deliverPending: Bool) {
    lock.lock()
    guard myGeneration == generation else {
      lock.unlock()
      return
    }
    generation += 1
    let text = latestText.trimmingCharacters(in: .whitespacesAndNewlines)
    latestText = ""
    silenceWork?.cancel()
    silenceWork = nil
    let oldTask = task
    let oldRequest = request
    task = nil
    request = nil
    let stillRunning = running
    lock.unlock()

    oldRequest?.endAudio()
    oldTask?.cancel()
    if deliverPending, !text.isEmpty { onUtterance?(text) }
    if stillRunning { beginRequest() }
  }
}
