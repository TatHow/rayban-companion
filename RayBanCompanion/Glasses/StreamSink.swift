import AVFoundation
import CoreMedia
import MWDATCamera
import MWDATCore
import UIKit

/// Receives everything the glasses camera stream sends, off the main thread.
///
/// SDK publishers call back on their own queues, so this class is `nonisolated` and guards its
/// state with a lock. It decodes frames for the preview, feeds the recorder, keeps the latest
/// frame for LLM requests, and forwards state, photos and errors to `GlassesManager`.
nonisolated final class StreamSink: @unchecked Sendable {
  let recorder = VideoRecorder()
  private let decoder = HEVCFrameDecoder()
  private let lock = NSLock()
  private var latestImage: CGImage?
  private var lastPreviewPush: CFTimeInterval = 0

  var onPreview: (@Sendable (UIImage) -> Void)?
  var onState: (@Sendable (StreamState) -> Void)?
  var onPhoto: (@Sendable (Data) -> Void)?
  var onError: (@Sendable (String) -> Void)?
  var onAudioLevel: (@Sendable (Float) -> Void)?

  /// Subscribes to a camera stream. Tokens go in `bag`; drop the bag to unsubscribe.
  func attach(to stream: MWDATCamera.Stream, bag: ListenerTokenBag, withAudio: Bool) {
    decoder.reset()

    stream.statePublisher.listen { [weak self] state in
      self?.onState?(state)
    }.store(in: bag)

    stream.videoFramePublisher.listen { [weak self] frame in
      self?.handle(frame)
    }.store(in: bag)

    stream.photoDataPublisher.listen { [weak self] photo in
      self?.onPhoto?(photo.data)
    }.store(in: bag)

    stream.errorPublisher.listen { [weak self] error in
      self?.onError?(error.localizedDescription)
    }.store(in: bag)

    if withAudio {
      stream.audioFramePublisher.listen { [weak self] frame in
        guard let self else { return }
        let buffer = frame.pcmBuffer
        self.recorder.appendAudio(buffer)
        if let level = Self.rms(buffer) { self.onAudioLevel?(level) }
      }.store(in: bag)
    }
  }

  /// JPEG of the most recent frame, for "what am I looking at" questions.
  func latestJPEG(quality: CGFloat = 0.7) -> Data? {
    lock.lock()
    let image = latestImage
    lock.unlock()
    return image.flatMap { UIImage(cgImage: $0).jpegData(compressionQuality: quality) }
  }

  private func handle(_ frame: VideoFrame) {
    let sampleBuffer = frame.sampleBuffer
    recorder.appendVideo(sampleBuffer)

    // Every frame must be decoded to keep the HEVC reference chain intact.
    guard let image = decoder.decode(sampleBuffer) else { return }
    let now = CACurrentMediaTime()
    lock.lock()
    latestImage = image
    let push = now - lastPreviewPush > 1.0 / 20.0
    if push { lastPreviewPush = now }
    lock.unlock()
    if push { onPreview?(UIImage(cgImage: image)) }
  }

  private static func rms(_ buffer: AVAudioPCMBuffer) -> Float? {
    let count = Int(buffer.frameLength)
    guard count > 0 else { return nil }
    if let data = buffer.floatChannelData?[0] {
      var sum: Float = 0
      for i in 0..<count { sum += data[i] * data[i] }
      return (sum / Float(count)).squareRoot()
    }
    if let data = buffer.int16ChannelData?[0] {
      var sum: Float = 0
      for i in 0..<count {
        let v = Float(data[i]) / Float(Int16.max)
        sum += v * v
      }
      return (sum / Float(count)).squareRoot()
    }
    return nil
  }
}
