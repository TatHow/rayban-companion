import AVFoundation
import CoreMedia
import QuartzCore

/// A finished recording file.
nonisolated struct RecordedSegment: Sendable {
  var url: URL
  var duration: TimeInterval
  var index: Int
}

/// Records the glasses camera stream on the phone.
///
/// HEVC frames from the SDK are written to a `.mov` as they arrive, without re-encoding
/// (passthrough), so quality is exactly what the glasses sent. Glasses-microphone audio from the
/// experimental camera audio stream is encoded to AAC alongside, when enabled.
///
/// Because the phone does the recording, length is not capped at the glasses' own 3-minute
/// limit. Long sessions can be split into segments so a dropped connection or a crash loses at
/// most one segment.
nonisolated final class VideoRecorder: @unchecked Sendable {
  private struct Segment {
    var writer: AVAssetWriter
    var videoInput: AVAssetWriterInput
    var audioInput: AVAssetWriterInput?
    var url: URL
    var index: Int
    var startHostTime: CFTimeInterval
    var firstVideoPTS: CMTime?
    var lastVideoDTS: CMTime?
    var lastVideoPTS: CMTime = .zero
    var audioStartOffset: CMTime?
    var audioFramesWritten: Int64 = 0
  }

  private let lock = NSLock()
  private var armed = false
  private var includeAudio = false
  private var segmentSeconds: Double?
  private var directory: URL = FileManager.default.temporaryDirectory
  private var segment: Segment?
  private var segmentCount = 0
  private var onSegmentFinished: (@Sendable (RecordedSegment) -> Void)?
  private var audioConverter: AVAudioConverter?

  /// AAC is written at the rate the stream is asked for (16 kHz mono).
  static let audioFormat = AVAudioFormat(
    commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

  var isRecording: Bool {
    lock.lock()
    defer { lock.unlock() }
    return armed
  }

  /// Arms the recorder; the file opens on the next keyframe.
  func start(
    includeAudio: Bool,
    segmentSeconds: Double?,
    directory: URL,
    onSegmentFinished: @escaping @Sendable (RecordedSegment) -> Void
  ) {
    lock.lock()
    defer { lock.unlock() }
    armed = true
    self.includeAudio = includeAudio
    self.segmentSeconds = segmentSeconds
    self.directory = directory
    self.onSegmentFinished = onSegmentFinished
    segmentCount = 0
  }

  /// Stops recording and finishes the open file. The segment callback fires for it.
  func stop() async {
    let open: Segment? = {
      lock.lock()
      defer { lock.unlock() }
      armed = false
      let open = segment
      segment = nil
      return open
    }()
    if let open { await finish(open) }
  }

  // MARK: Video

  func appendVideo(_ sampleBuffer: CMSampleBuffer) {
    var finished: Segment?
    lock.lock()
    defer {
      lock.unlock()
      if let finished { Task { await self.finish(finished) } }
    }
    guard armed else { return }
    let keyframe = sampleBuffer.isHEVCKeyframe

    // Roll over to a new segment on a keyframe once the current one is long enough.
    if let current = segment, let limit = segmentSeconds, keyframe,
      current.lastVideoPTS.seconds >= limit
    {
      finished = current
      segment = nil
    }
    if segment == nil {
      guard keyframe else { return }
      segment = makeSegment(hint: sampleBuffer)
      guard segment != nil else { return }
    }
    guard var current = segment, current.writer.status == .writing,
      current.videoInput.isReadyForMoreMediaData
    else { return }

    let sourcePTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    let sourceDTS = CMSampleBufferGetDecodeTimeStamp(sampleBuffer)
    let origin = current.firstVideoPTS ?? sourcePTS
    if current.firstVideoPTS == nil { current.firstVideoPTS = sourcePTS }

    var duration = CMSampleBufferGetDuration(sampleBuffer)
    if !duration.isValid || duration <= .zero { duration = CMTime(value: 1, timescale: 30) }
    var dts = CMTimeSubtract(sourceDTS.isValid ? sourceDTS : sourcePTS, origin)
    if let last = current.lastVideoDTS, dts <= last { dts = CMTimeAdd(last, duration) }
    var pts = CMTimeSubtract(sourcePTS, origin)
    if pts < dts { pts = dts }

    var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: dts)
    var retimed: CMSampleBuffer?
    guard
      CMSampleBufferCreateCopyWithNewTiming(
        allocator: kCFAllocatorDefault, sampleBuffer: sampleBuffer, sampleTimingEntryCount: 1,
        sampleTimingArray: &timing, sampleBufferOut: &retimed) == noErr,
      let retimed
    else { return }
    // Mark sync samples so the file has a keyframe index (Photos rejects files without one).
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(retimed, createIfNecessary: true) as? [NSMutableDictionary],
      let first = attachments.first
    {
      first[kCMSampleAttachmentKey_NotSync] = !keyframe
      first[kCMSampleAttachmentKey_DependsOnOthers] = !keyframe
    }
    if current.videoInput.append(retimed) {
      current.lastVideoDTS = dts
      current.lastVideoPTS = pts
    }
    segment = current
  }

  // MARK: Audio

  func appendAudio(_ buffer: AVAudioPCMBuffer) {
    lock.lock()
    defer { lock.unlock() }
    guard armed, var current = segment, let input = current.audioInput,
      current.writer.status == .writing, input.isReadyForMoreMediaData,
      let converted = convert(buffer)
    else { return }

    if current.audioStartOffset == nil {
      current.audioStartOffset = CMTime(
        seconds: CACurrentMediaTime() - current.startHostTime, preferredTimescale: 16_000)
    }
    let rate = Int32(Self.audioFormat.sampleRate)
    let pts = CMTimeAdd(current.audioStartOffset!, CMTime(value: current.audioFramesWritten, timescale: rate))
    if let sample = Self.makeSampleBuffer(converted, pts: pts), input.append(sample) {
      current.audioFramesWritten += Int64(converted.frameLength)
    }
    segment = current
  }

  // MARK: Helpers

  private func makeSegment(hint: CMSampleBuffer) -> Segment? {
    segmentCount += 1
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    let url = directory.appendingPathComponent("glasses-\(stamp)-\(segmentCount).mov")
    guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return nil }

    let video = AVAssetWriterInput(
      mediaType: .video, outputSettings: nil,
      sourceFormatHint: CMSampleBufferGetFormatDescription(hint))
    video.expectsMediaDataInRealTime = true
    guard writer.canAdd(video) else { return nil }
    writer.add(video)

    var audio: AVAssetWriterInput?
    if includeAudio {
      let input = AVAssetWriterInput(
        mediaType: .audio,
        outputSettings: [
          AVFormatIDKey: kAudioFormatMPEG4AAC,
          AVSampleRateKey: Self.audioFormat.sampleRate,
          AVNumberOfChannelsKey: 1,
          AVEncoderBitRateKey: 48_000,
        ])
      input.expectsMediaDataInRealTime = true
      if writer.canAdd(input) {
        writer.add(input)
        audio = input
      }
    }

    guard writer.startWriting() else { return nil }
    writer.startSession(atSourceTime: .zero)
    return Segment(
      writer: writer, videoInput: video, audioInput: audio, url: url, index: segmentCount,
      startHostTime: CACurrentMediaTime())
  }

  private func finish(_ segment: Segment) async {
    segment.videoInput.markAsFinished()
    segment.audioInput?.markAsFinished()
    segment.writer.endSession(atSourceTime: segment.lastVideoPTS)
    await segment.writer.finishWriting()
    guard segment.writer.status == .completed else {
      try? FileManager.default.removeItem(at: segment.url)
      return
    }
    let callback: (@Sendable (RecordedSegment) -> Void)? = {
      lock.lock()
      defer { lock.unlock() }
      return onSegmentFinished
    }()
    callback?(RecordedSegment(url: segment.url, duration: segment.lastVideoPTS.seconds, index: segment.index))
  }

  private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
    let target = Self.audioFormat
    if buffer.format == target { return buffer }
    if audioConverter == nil || audioConverter?.inputFormat != buffer.format {
      audioConverter = AVAudioConverter(from: buffer.format, to: target)
    }
    guard let converter = audioConverter else { return nil }
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 1
    guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
    nonisolated(unsafe) var supplied = false
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
      if supplied {
        status.pointee = .noDataNow
        return nil
      }
      supplied = true
      status.pointee = .haveData
      return buffer
    }
    return error == nil && output.frameLength > 0 ? output : nil
  }

  private static func makeSampleBuffer(_ buffer: AVAudioPCMBuffer, pts: CMTime) -> CMSampleBuffer? {
    var timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: Int32(buffer.format.sampleRate)),
      presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    guard
      CMSampleBufferCreate(
        allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
        makeDataReadyCallback: nil, refcon: nil,
        formatDescription: buffer.format.formatDescription,
        sampleCount: CMItemCount(buffer.frameLength),
        sampleTimingEntryCount: 1, sampleTimingArray: &timing,
        sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr,
      let sample,
      CMSampleBufferSetDataBufferFromAudioBufferList(
        sample, blockBufferAllocator: kCFAllocatorDefault,
        blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0,
        bufferList: buffer.audioBufferList) == noErr
    else { return nil }
    return sample
  }
}
