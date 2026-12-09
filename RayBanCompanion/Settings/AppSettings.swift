import Foundation
import Observation

/// Capture and voice settings, persisted in UserDefaults.
///
/// What the DAT SDK (v1.1.1) actually lets an app control is narrow, and each option here maps
/// to something real:
/// - Stream resolution: `.low` 360x640, `.medium` 504x896, `.high` 720x1280.
/// - Stream frame rate: 2, 7, 15, 24 or 30 fps. The SDK lowers resolution, then frame rate
///   (never below 15), when the Wi-Fi link to the glasses can't keep up.
/// - Recording length: the phone records the stream, so there is no 3-minute glasses limit;
///   the practical limit is glasses battery and heat (`StreamError.thermalHot`/`batteryLow`).
/// - Stabilization: the SDK exposes none, so the app stabilizes on the phone after recording.
@Observable
final class AppSettings {
  enum StreamQuality: String, CaseIterable, Identifiable, Codable {
    case low, medium, high
    var id: String { rawValue }
    var label: String {
      switch self {
      case .low: "Low (360x640)"
      case .medium: "Medium (504x896)"
      case .high: "High (720x1280)"
      }
    }
  }

  enum VoiceEngine: String, CaseIterable, Identifiable, Codable {
    /// Apple's speech recognizer on the phone, hearing the glasses mic over Bluetooth.
    case phone
    /// On-glasses transcription through the experimental DAT Speech capability.
    case glasses
    var id: String { rawValue }
    var label: String {
      switch self {
      case .phone: "iPhone speech recognition (stable)"
      case .glasses: "On-glasses transcription (experimental)"
      }
    }
  }

  static let frameRates: [UInt] = [2, 7, 15, 24, 30]
  /// Minutes; 0 means no limit.
  static let maxDurations: [Int] = [0, 3, 5, 10, 15, 30, 60, 120]
  static let segmentLengths: [Int] = [0, 5, 10, 15, 30]

  // Capture
  var streamQuality: StreamQuality = .high { didSet { save() } }
  var frameRate: UInt = 30 { didSet { save() } }
  var maxRecordingMinutes: Int = 0 { didSet { save() } }
  var segmentMinutes: Int = 0 { didSet { save() } }
  var recordGlassesAudio: Bool = true { didSet { save() } }
  var autoStabilize: Bool = false { didSet { save() } }
  /// 0.05...0.25. How much of the frame edge is cropped away to make room for stabilization.
  var stabilizationCrop: Double = 0.12 { didSet { save() } }
  /// Seconds of motion averaged when smoothing the camera path.
  var stabilizationSmoothing: Double = 1.0 { didSet { save() } }
  var highResPhotos: Bool = false { didSet { save() } }
  var useCaptureButton: Bool = false { didSet { save() } }
  var autoSaveToPhotos: Bool = false { didSet { save() } }

  // Voice
  var voiceEngine: VoiceEngine = .phone { didSet { save() } }
  var speakReplies: Bool = true { didSet { save() } }
  var speechRate: Double = 0.5 { didSet { save() } }
  var keepConversationContext: Bool = true { didSet { save() } }
  /// Short tones for listening, thinking and done.
  var playChimes: Bool = true { didSet { save() } }

  // Development
  var useMockGlasses: Bool = false { didSet { save() } }

  private let defaults: UserDefaults
  private static let storageKey = "app.settings.v1"
  private var loading = false

  private struct Snapshot: Codable {
    var streamQuality: StreamQuality
    var frameRate: UInt
    var maxRecordingMinutes: Int
    var segmentMinutes: Int
    var recordGlassesAudio: Bool
    var autoStabilize: Bool
    var stabilizationCrop: Double
    var stabilizationSmoothing: Double
    var highResPhotos: Bool
    var useCaptureButton: Bool
    var autoSaveToPhotos: Bool
    var voiceEngine: VoiceEngine
    var speakReplies: Bool
    var speechRate: Double
    var keepConversationContext: Bool
    var useMockGlasses: Bool
    var playChimes: Bool?  // Optional so settings saved by older builds still load.
  }

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    guard let data = defaults.data(forKey: Self.storageKey),
      let s = try? JSONDecoder().decode(Snapshot.self, from: data)
    else { return }
    loading = true
    streamQuality = s.streamQuality
    frameRate = s.frameRate
    maxRecordingMinutes = s.maxRecordingMinutes
    segmentMinutes = s.segmentMinutes
    recordGlassesAudio = s.recordGlassesAudio
    autoStabilize = s.autoStabilize
    stabilizationCrop = s.stabilizationCrop
    stabilizationSmoothing = s.stabilizationSmoothing
    highResPhotos = s.highResPhotos
    useCaptureButton = s.useCaptureButton
    autoSaveToPhotos = s.autoSaveToPhotos
    voiceEngine = s.voiceEngine
    speakReplies = s.speakReplies
    speechRate = s.speechRate
    keepConversationContext = s.keepConversationContext
    useMockGlasses = s.useMockGlasses
    playChimes = s.playChimes ?? true
    loading = false
  }

  private func save() {
    guard !loading else { return }
    let s = Snapshot(
      streamQuality: streamQuality, frameRate: frameRate, maxRecordingMinutes: maxRecordingMinutes,
      segmentMinutes: segmentMinutes, recordGlassesAudio: recordGlassesAudio,
      autoStabilize: autoStabilize, stabilizationCrop: stabilizationCrop,
      stabilizationSmoothing: stabilizationSmoothing, highResPhotos: highResPhotos,
      useCaptureButton: useCaptureButton, autoSaveToPhotos: autoSaveToPhotos,
      voiceEngine: voiceEngine, speakReplies: speakReplies, speechRate: speechRate,
      keepConversationContext: keepConversationContext, useMockGlasses: useMockGlasses,
      playChimes: playChimes)
    if let data = try? JSONEncoder().encode(s) { defaults.set(data, forKey: Self.storageKey) }
  }
}
