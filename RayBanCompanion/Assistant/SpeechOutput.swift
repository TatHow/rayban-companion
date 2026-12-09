import AVFoundation

/// Speaks replies. With the glasses connected over Bluetooth, the audio plays through their
/// open-ear speakers.
final class SpeechOutput: NSObject, AVSpeechSynthesizerDelegate {
  private let synthesizer = AVSpeechSynthesizer()
  private var completion: (() -> Void)?
  private(set) var isSpeaking = false

  override init() {
    super.init()
    synthesizer.delegate = self
  }

  func speak(_ text: String, rate: Double, completion: @escaping () -> Void) {
    stop()
    // A2DP output sounds much better than the call-quality HFP route used while listening.
    // No mixing options: music or podcasts pause while the assistant talks, and resume after
    // `releaseAudio()`.
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playback, mode: .spokenAudio, options: [])
    try? session.setActive(true)

    let utterance = AVSpeechUtterance(string: text)
    utterance.rate = Float(rate) * AVSpeechUtteranceMaximumSpeechRate
    utterance.voice = AVSpeechSynthesisVoice(language: Locale.current.identifier.replacingOccurrences(of: "_", with: "-"))
      ?? AVSpeechSynthesisVoice(language: "en-US")
    self.completion = completion
    isSpeaking = true
    synthesizer.speak(utterance)
  }

  /// Gives the audio route back so paused apps (music, podcasts) can resume.
  func releaseAudio() {
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  func stop() {
    if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
    finish()
  }

  private func finish() {
    isSpeaking = false
    let done = completion
    completion = nil
    done?()
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    Task { @MainActor in self.finish() }
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    Task { @MainActor in self.finish() }
  }
}
