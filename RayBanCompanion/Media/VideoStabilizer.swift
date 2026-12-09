import AVFoundation
import CoreImage
import Vision

/// Software video stabilization, run on the phone after recording.
///
/// The DAT SDK gives no control over the glasses' own stabilization, and the streamed frames
/// are not stabilized, so this does it in two passes:
/// 1. Measure: Vision's translational image registration finds how far each frame moved
///    relative to the one before. Summed up, that is the camera's shaky path.
/// 2. Render: the path is smoothed with a moving average, and each frame is shifted by the
///    difference between the smooth and the shaky path, then zoomed in slightly (the crop) so
///    the shifted edges stay out of view. Audio is copied across untouched.
///
/// It corrects shake (side-to-side and up-down). It does not correct rotation or rolling
/// shutter, and stronger crop or smoothing trades field of view for steadiness.
nonisolated final class VideoStabilizer: @unchecked Sendable {
  enum StabilizerError: LocalizedError {
    case noVideoTrack, cannotRead, cannotWrite(String)
    var errorDescription: String? {
      switch self {
      case .noVideoTrack: "The file has no video track."
      case .cannotRead: "The video could not be read."
      case .cannotWrite(let detail): "The stabilized video could not be written: \(detail)"
      }
    }
  }

  let cropFraction: Double
  let smoothingSeconds: Double
  private let ciContext = CIContext(options: [.cacheIntermediates: false])

  init(cropFraction: Double, smoothingSeconds: Double) {
    self.cropFraction = min(max(cropFraction, 0.03), 0.3)
    self.smoothingSeconds = min(max(smoothingSeconds, 0.2), 4)
  }

  /// Writes a stabilized copy of `input` to `output` and returns its duration in seconds.
  func stabilize(input: URL, output: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> TimeInterval {
    let asset = AVURLAsset(url: input)
    guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
      throw StabilizerError.noVideoTrack
    }
    let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
    let size = try await videoTrack.load(.naturalSize)
    let transform = try await videoTrack.load(.preferredTransform)
    let fps = try await videoTrack.load(.nominalFrameRate)
    let duration = try await asset.load(.duration).seconds

    // Pass 1: measure frame-to-frame motion.
    let motion = try measureMotion(
      asset: asset, track: videoTrack, expectedFrames: Int(Double(fps) * duration)
    ) { progress($0 * 0.4) }
    let corrections = Self.corrections(
      for: motion, window: max(1, Int(Double(max(fps, 1)) * smoothingSeconds)),
      limit: CGSize(width: size.width * cropFraction, height: size.height * cropFraction))

    // Pass 2: render.
    try? FileManager.default.removeItem(at: output)
    try await render(
      asset: asset, videoTrack: videoTrack, audioTrack: audioTrack, size: size,
      transform: transform, corrections: corrections, output: output
    ) { progress(0.4 + $0 * 0.6) }
    progress(1)
    return duration
  }

  // MARK: Pass 1

  /// Per-frame translation of the image content relative to the previous frame, in pixels.
  private func measureMotion(
    asset: AVAsset, track: AVAssetTrack, expectedFrames: Int, progress: (Double) -> Void
  ) throws -> [CGVector] {
    guard let reader = try? AVAssetReader(asset: asset) else { throw StabilizerError.cannotRead }
    let output = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    output.alwaysCopiesSampleData = false
    reader.add(output)
    guard reader.startReading() else { throw StabilizerError.cannotRead }

    let scale: CGFloat = 0.25  // Register at quarter size; it is much faster and accurate enough.
    let handler = VNSequenceRequestHandler()
    var previous: CIImage?
    var motion: [CGVector] = []
    let totalFrames = max(1, expectedFrames)

    while let sample = output.copyNextSampleBuffer() {
      guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
      let image = CIImage(cvPixelBuffer: pixelBuffer).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
      var delta = CGVector.zero
      if let previous {
        // The handler's image is the reference (previous frame); the targeted image is the
        // current frame. The alignment transform maps the current frame onto the previous one,
        // so content movement is its negation.
        let request = VNTranslationalImageRegistrationRequest(targetedCIImage: image)
        if (try? handler.perform([request], on: previous)) != nil,
          let observation = request.results?.first as? VNImageTranslationAlignmentObservation
        {
          let t = observation.alignmentTransform
          delta = CGVector(dx: -t.tx / scale, dy: -t.ty / scale)
        }
      }
      motion.append(delta)
      previous = image
      if motion.count % 15 == 0 { progress(min(1, Double(motion.count) / Double(totalFrames))) }
    }
    guard reader.status == .completed else { throw StabilizerError.cannotRead }
    return motion
  }

  /// Turns per-frame motion into per-frame shifts that move content onto a smoothed path.
  static func corrections(for motion: [CGVector], window: Int, limit: CGSize) -> [CGVector] {
    guard !motion.isEmpty else { return [] }
    // Cumulative content position.
    var path: [CGVector] = []
    var x: CGFloat = 0
    var y: CGFloat = 0
    for m in motion {
      x += m.dx
      y += m.dy
      path.append(CGVector(dx: x, dy: y))
    }
    // Centered moving average using prefix sums.
    var sumX: [CGFloat] = [0]
    var sumY: [CGFloat] = [0]
    for p in path {
      sumX.append(sumX.last! + p.dx)
      sumY.append(sumY.last! + p.dy)
    }
    return path.indices.map { i in
      let lo = max(0, i - window)
      let hi = min(path.count - 1, i + window)
      let n = CGFloat(hi - lo + 1)
      let smoothX = (sumX[hi + 1] - sumX[lo]) / n
      let smoothY = (sumY[hi + 1] - sumY[lo]) / n
      let dx = min(max(smoothX - path[i].dx, -limit.width), limit.width)
      let dy = min(max(smoothY - path[i].dy, -limit.height), limit.height)
      return CGVector(dx: dx, dy: dy)
    }
  }

  // MARK: Pass 2

  private func render(
    asset: AVAsset, videoTrack: AVAssetTrack, audioTrack: AVAssetTrack?, size: CGSize,
    transform: CGAffineTransform, corrections: [CGVector], output: URL,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws {
    guard let videoReader = try? AVAssetReader(asset: asset) else { throw StabilizerError.cannotRead }
    let videoOutput = AVAssetReaderTrackOutput(
      track: videoTrack,
      outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    videoReader.add(videoOutput)

    var audioReader: AVAssetReader?
    var audioOutput: AVAssetReaderTrackOutput?
    if let audioTrack, let reader = try? AVAssetReader(asset: asset) {
      let out = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
      reader.add(out)
      audioReader = reader
      audioOutput = out
    }

    let writer: AVAssetWriter
    do {
      writer = try AVAssetWriter(outputURL: output, fileType: .mov)
    } catch {
      throw StabilizerError.cannotWrite(error.localizedDescription)
    }
    let width = Int(size.width)
    let height = Int(size.height)
    let videoInput = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.hevc,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: width * height * 8],
      ])
    videoInput.transform = transform
    videoInput.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: videoInput,
      sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
      ])
    writer.add(videoInput)

    var audioInput: AVAssetWriterInput?
    if let audioTrack, audioOutput != nil {
      let hint = try await audioTrack.load(.formatDescriptions).first
      let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
      input.expectsMediaDataInRealTime = false
      if writer.canAdd(input) {
        writer.add(input)
        audioInput = input
      }
    }

    guard videoReader.startReading() else { throw StabilizerError.cannotRead }
    if audioInput != nil { audioReader?.startReading() }
    guard writer.startWriting() else {
      throw StabilizerError.cannotWrite(writer.error?.localizedDescription ?? "unknown")
    }
    writer.startSession(atSourceTime: .zero)

    // Zoom so a shift of up to `cropFraction` of the frame never shows an edge.
    let zoom = 1 / (1 - 2 * cropFraction)
    let center = CGPoint(x: size.width / 2, y: size.height / 2)
    let extent = CGRect(origin: .zero, size: size)
    let context = ciContext
    let total = max(1, corrections.count)

    let group = DispatchGroup()
    let videoQueue = DispatchQueue(label: "stabilizer.video")
    let audioQueue = DispatchQueue(label: "stabilizer.audio")
    nonisolated(unsafe) var frameIndex = 0
    nonisolated(unsafe) var firstPTS: CMTime?

    group.enter()
    videoInput.requestMediaDataWhenReady(on: videoQueue) {
      while videoInput.isReadyForMoreMediaData {
        guard let sample = videoOutput.copyNextSampleBuffer() else {
          videoInput.markAsFinished()
          group.leave()
          return
        }
        guard let source = CMSampleBufferGetImageBuffer(sample), let pool = adaptor.pixelBufferPool else { continue }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        if firstPTS == nil { firstPTS = pts }
        let shift = frameIndex < corrections.count ? corrections[frameIndex] : .zero
        frameIndex += 1

        let stabilized = CIImage(cvPixelBuffer: source)
          .transformed(by: CGAffineTransform(translationX: shift.dx, y: shift.dy))
          .transformed(
            by: CGAffineTransform(translationX: -center.x, y: -center.y)
              .concatenating(CGAffineTransform(scaleX: zoom, y: zoom))
              .concatenating(CGAffineTransform(translationX: center.x, y: center.y)))
          .cropped(to: extent)

        var destination: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &destination)
        guard let destination else { continue }
        context.render(stabilized, to: destination)
        adaptor.append(destination, withPresentationTime: CMTimeSubtract(pts, firstPTS ?? .zero))
        if frameIndex % 15 == 0 { progress(min(1, Double(frameIndex) / Double(total))) }
      }
    }

    if let audioInput, let audioOutput {
      group.enter()
      audioInput.requestMediaDataWhenReady(on: audioQueue) {
        while audioInput.isReadyForMoreMediaData {
          guard let sample = audioOutput.copyNextSampleBuffer() else {
            audioInput.markAsFinished()
            group.leave()
            return
          }
          audioInput.append(sample)
        }
      }
    }

    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      group.notify(queue: .global()) { continuation.resume() }
    }
    await writer.finishWriting()
    guard writer.status == .completed else {
      throw StabilizerError.cannotWrite(writer.error?.localizedDescription ?? "unknown")
    }
  }
}
