import AVFoundation
import MWDATCamera
import MWDATCore
import MWDATInputs
import MWDATMockDevice
import MWDATSpeech
import Observation
import UIKit

/// Owns the connection to the glasses: registration, the device session, the camera stream,
/// photos, recording, and the optional experimental capabilities (capture button, on-glasses
/// speech). Everything the UI shows about the glasses comes from here.
@Observable
final class GlassesManager {
  // Registration and devices
  var registrationState: RegistrationState = .unavailable
  var deviceNames: [String] = []
  var hasDevice: Bool { !deviceNames.isEmpty }

  // Session and stream
  var sessionState: DeviceSessionState?
  var streamState: StreamState?
  var previewImage: UIImage?
  var isPreviewing: Bool { camera != nil }
  var isStreaming: Bool { streamState == .streaming }
  var audioLevel: Float = 0

  // Capture
  var isRecording = false
  var recordingStartedAt: Date?
  var isTakingPhoto = false
  var statusMessage: String?
  var errorMessage: String?

  /// Set by `VoiceAssistant` to receive on-glasses transcriptions.
  var onTranscription: ((String, Bool) -> Void)?
  /// Set by `VoiceAssistant`: double press on the capture button starts push-to-talk.
  var onDoublePress: (() -> Void)?

  let settings: AppSettings
  let library: MediaLibrary
  private let wearables = Wearables.shared
  private let sink = StreamSink()
  private var session: DeviceSession?
  private var camera: Camera?
  private var speech: Speech?
  private var inputs: Inputs?
  private var streamTokens = ListenerTokenBag()
  private var extraTokens = ListenerTokenBag()
  private var tasks: [Task<Void, Never>] = []
  private var inputsTask: Task<Void, Never>?
  private var maxDurationTask: Task<Void, Never>?
  private var mockGlasses: (any MockGlasses)?
  private var streamHasAudio = false

  init(settings: AppSettings, library: MediaLibrary) {
    self.settings = settings
    self.library = library
    registrationState = wearables.registrationState
    wireSink()
    observeWearables()
    if settings.useMockGlasses { enableMockGlasses() }
  }

  // MARK: - Registration

  func register() async {
    do {
      try await wearables.startRegistration()
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  func unregister() async {
    await stopPreview()
    endSession()
    do {
      try await wearables.startUnregistration()
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  func handle(url: URL) {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
    else { return }
    Task {
      do {
        _ = try await wearables.handleUrl(url)
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }

  private func observeWearables() {
    tasks.append(
      Task { [weak self] in
        guard let self else { return }
        for await state in self.wearables.registrationStateStream() {
          self.registrationState = state
        }
      })
    tasks.append(
      Task { [weak self] in
        guard let self else { return }
        for await ids in self.wearables.devicesStream() {
          self.deviceNames = ids.map { id in
            self.wearables.deviceForIdentifier(id)?.nameOrId() ?? id
          }
        }
      })
  }

  // MARK: - Session

  /// Connects to the glasses. Camera, speech and inputs attach to this session.
  func startSession() async {
    guard session == nil else { return }
    errorMessage = nil
    do {
      let selector = AutoDeviceSelector(wearables: wearables)
      let newSession = try wearables.createSession(deviceSelector: selector)
      let states = newSession.stateStream()
      session = newSession
      tasks.append(
        Task { [weak self] in
          for await error in newSession.errorStream() {
            self?.errorMessage = error.localizedDescription
          }
        })
      let started = Task { [weak self] () -> Bool in
        for await state in states {
          self?.sessionState = state
          if state == .started { return true }
          if state == .stopped { return false }
        }
        return false
      }
      try newSession.start()
      guard await started.value else {
        session = nil
        return
      }
      // Keep following state after start (pause, stop).
      tasks.append(
        Task { [weak self] in
          for await state in newSession.stateStream() {
            self?.sessionState = state
            if state == .stopped { self?.sessionDidStop() }
          }
        })
      if settings.useCaptureButton { attachInputs() }
      if settings.voiceEngine == .glasses { await startGlassesSpeech() }
    } catch {
      session = nil
      errorMessage = error.localizedDescription
    }
  }

  func endSession() {
    stopGlassesSpeech()
    detachInputs()
    camera?.stop()
    camera = nil
    session?.stop()
    session = nil
    streamTokens = ListenerTokenBag()
    sessionState = .stopped
    streamState = nil
  }

  private func sessionDidStop() {
    if isRecording { Task { await stopRecording() } }
    camera = nil
    session = nil
    speech = nil
    inputs = nil
    streamState = nil
  }

  // MARK: - Camera preview

  func startPreview() async {
    if session == nil { await startSession() }
    guard let session, camera == nil else { return }
    guard await ensurePermission(.camera) else {
      errorMessage = "Camera access was not granted in the Meta AI app."
      return
    }
    let wantsAudio = settings.recordGlassesAudio
    var hasMic = false
    if wantsAudio { hasMic = await ensurePermission(.microphone) }
    let config = StreamConfiguration(
      videoCodec: .hvc1,
      audioCodec: hasMic ? .pcm(sampleRate: .rate16000, numberOfChannels: 1) : nil,
      resolution: resolution(for: settings.streamQuality),
      frameRate: settings.frameRate)
    do {
      guard let newCamera = try session.addCamera(config: config) else {
        errorMessage = "The glasses camera could not be attached. Is the session started?"
        return
      }
      camera = newCamera
      streamHasAudio = hasMic
      streamTokens = ListenerTokenBag()
      sink.attach(to: newCamera.stream, bag: streamTokens, withAudio: hasMic)
      newCamera.stream.start()
      if settings.highResPhotos { startHighResPhotoCapability(on: newCamera) }
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  func stopPreview() async {
    if isRecording { await stopRecording() }
    streamTokens = ListenerTokenBag()
    camera?.photo.stop()
    camera?.stop()
    camera = nil
    streamState = nil
    previewImage = nil
  }

  /// JPEG of what the glasses see right now, or nil when not previewing.
  func currentFrameJPEG() -> Data? { sink.latestJPEG() }

  private func resolution(for quality: AppSettings.StreamQuality) -> StreamingResolution {
    switch quality {
    case .low: .low
    case .medium: .medium
    case .high: .high
    }
  }

  private func ensurePermission(_ permission: Permission) async -> Bool {
    do {
      if try await wearables.checkPermissionStatus(permission) == .granted { return true }
      return try await wearables.requestPermission(permission) == .granted
    } catch {
      errorMessage = error.localizedDescription
      return false
    }
  }

  // MARK: - Photos

  /// Takes a photo. Uses the experimental high-resolution path when enabled, otherwise a
  /// still from the stream (`Stream.capturePhoto`, same resolution as the stream).
  func takePhoto() async {
    if !isPreviewing { await startPreview() }
    guard let camera else { return }
    isTakingPhoto = true
    defer { isTakingPhoto = false }
    if settings.highResPhotos, let data = await captureHighResPhoto(camera) {
      await savePhoto(data, source: .highRes)
      return
    }
    if !camera.stream.capturePhoto(format: .jpeg) {
      errorMessage = "The glasses did not start the photo. Try again."
    }
    // The JPEG arrives on `sink.onPhoto`.
  }

  private func savePhoto(_ data: Data, source: MediaItem.Source) async {
    do {
      let item = try library.addPhoto(data, source: source)
      statusMessage = "Photo saved"
      if settings.autoSaveToPhotos { try? await library.exportToPhotos(item) }
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  // MARK: High-resolution photos (experimental `Camera.photo`)

  private var photoContinuation: CheckedContinuation<Data?, Never>?
  private var highResPhotoReady = false

  private func startHighResPhotoCapability(on camera: Camera) {
    let photo = camera.photo
    highResPhotoReady = false
    photo.statePublisher.listen { [weak self] state in
      Task { @MainActor in self?.highResPhotoReady = state == .started }
    }.store(in: streamTokens)
    photo.photoDataPublisher.listen { [weak self] data in
      let bytes = data.imageData
      Task { @MainActor in self?.resumePhoto(bytes) }
    }.store(in: streamTokens)
    photo.errorPublisher.listen { [weak self] error in
      let message = error.localizedDescription
      Task { @MainActor in
        self?.errorMessage = message
        self?.resumePhoto(nil)
      }
    }.store(in: streamTokens)
    photo.start()
  }

  private func resumePhoto(_ data: Data?) {
    photoContinuation?.resume(returning: data)
    photoContinuation = nil
  }

  /// Frames and stills compete for the sensor, so the stream is stopped for the length of the
  /// photo and started again afterwards. Recording pauses during that gap.
  private func captureHighResPhoto(_ camera: Camera) async -> Data? {
    guard highResPhotoReady else {
      errorMessage = "High-res photo is not ready yet; took a stream photo instead."
      return nil
    }
    let stream = camera.stream
    stream.stop()
    for _ in 0..<40 where stream.state != .stopped {
      try? await Task.sleep(for: .milliseconds(50))
    }
    let data: Data? = await withCheckedContinuation { continuation in
      photoContinuation = continuation
      camera.photo.capturePhoto(resolution: .full, quality: .high)
      Task { [weak self] in
        try? await Task.sleep(for: .seconds(20))
        self?.resumePhoto(nil)
      }
    }
    stream.start()
    return data
  }

  // MARK: - Recording

  func startRecording() async {
    if !isPreviewing { await startPreview() }
    guard isPreviewing, !isRecording else { return }
    let segment = settings.segmentMinutes > 0 ? Double(settings.segmentMinutes * 60) : nil
    let library = self.library
    let autoStabilize = settings.autoStabilize
    let crop = settings.stabilizationCrop
    let smoothing = settings.stabilizationSmoothing
    let exportToPhotos = settings.autoSaveToPhotos
    sink.recorder.start(
      includeAudio: streamHasAudio,
      segmentSeconds: segment,
      directory: library.directory
    ) { finished in
      Task { @MainActor in
        guard let item = try? library.addVideo(at: finished.url, duration: finished.duration) else { return }
        if exportToPhotos { try? await library.exportToPhotos(item) }
        if autoStabilize {
          _ = try? await library.stabilize(item, crop: crop, smoothingSeconds: smoothing)
        }
      }
    }
    isRecording = true
    recordingStartedAt = Date()
    if settings.maxRecordingMinutes > 0 {
      let limit = settings.maxRecordingMinutes
      maxDurationTask = Task { [weak self] in
        try? await Task.sleep(for: .seconds(limit * 60))
        guard !Task.isCancelled else { return }
        await self?.stopRecording()
      }
    }
  }

  func stopRecording() async {
    guard isRecording else { return }
    maxDurationTask?.cancel()
    maxDurationTask = nil
    isRecording = false
    recordingStartedAt = nil
    await sink.recorder.stop()
    statusMessage = "Video saved"
  }

  func toggleRecording() async {
    if isRecording { await stopRecording() } else { await startRecording() }
  }

  // MARK: - Capture button (experimental Inputs)

  private func attachInputs() {
    guard let session, inputs == nil else { return }
    do {
      let configuration = InputsConfiguration(
        sources: [.captouch, .captureButton, .actionButton], consumeBack: false)
      guard let attached = try session.addInputs(configuration: configuration) else { return }
      inputs = attached
      inputsTask = Task { [weak self] in
        for await event in attached.events {
          await self?.handleInput(event)
        }
      }
    } catch {
      errorMessage = "Capture button unavailable: \(error.localizedDescription)"
    }
  }

  private func detachInputs() {
    inputsTask?.cancel()
    inputsTask = nil
    if inputs != nil { try? session?.removeInputs() }
    inputs = nil
  }

  /// Capture button: short press takes a photo, hold starts or stops recording,
  /// double press asks the default assistant (push-to-talk).
  private func handleInput(_ event: InputEvent) async {
    guard case let .capture(pressType, source, _) = event, source == .captureButton else { return }
    switch pressType {
    case .shortPress: await takePhoto()
    case .hold: await toggleRecording()
    case .doublePress: onDoublePress?()
    default: break
    }
  }

  // MARK: - On-glasses speech (experimental Speech)

  func startGlassesSpeech() async {
    guard let session, speech == nil else { return }
    guard await ensurePermission(.microphone) else {
      errorMessage = "Microphone access was not granted in the Meta AI app."
      return
    }
    do {
      guard let attached = try session.addSpeech() else {
        errorMessage = "These glasses don't offer on-device speech."
        return
      }
      speech = attached
      extraTokens = ListenerTokenBag()
      attached.transcriptionPublisher.listen { [weak self] result in
        let text = result.text
        let isFinal = result.isFinal
        Task { @MainActor in self?.onTranscription?(text, isFinal) }
      }.store(in: extraTokens)
      attached.errorPublisher.listen { [weak self] error in
        let message = error.localizedDescription
        Task { @MainActor in self?.errorMessage = message }
      }.store(in: extraTokens)
      attached.start()
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  func stopGlassesSpeech() {
    guard let speech else { return }
    extraTokens = ListenerTokenBag()
    speech.stop()
    try? session?.removeSpeech()
    self.speech = nil
  }

  // MARK: - Mock glasses (for the Simulator)

  func enableMockGlasses() {
    let kit = MockDeviceKit.shared
    kit.enable()
    guard mockGlasses == nil, let glasses = try? kit.pairGlasses(model: .rayBanMeta) else { return }
    glasses.powerOn()
    glasses.unfold()
    glasses.don()
    glasses.services.camera.setCameraFeed(cameraFacing: .back)
    mockGlasses = glasses
  }

  func disableMockGlasses() async {
    endSession()
    mockGlasses = nil
    await MockDeviceKit.shared.disable()
  }

  // MARK: - Sink wiring

  private func wireSink() {
    sink.onPreview = { [weak self] image in
      Task { @MainActor in self?.previewImage = image }
    }
    sink.onState = { [weak self] state in
      Task { @MainActor in self?.streamState = state }
    }
    sink.onPhoto = { [weak self] data in
      Task { @MainActor in await self?.savePhoto(data, source: .stream) }
    }
    sink.onError = { [weak self] message in
      Task { @MainActor in self?.errorMessage = message }
    }
    sink.onAudioLevel = { [weak self] level in
      Task { @MainActor in self?.audioLevel = level }
    }
  }
}
