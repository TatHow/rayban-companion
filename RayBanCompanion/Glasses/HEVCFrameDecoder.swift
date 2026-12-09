import CoreImage
import CoreMedia
import UIKit
import VideoToolbox

/// Decodes compressed HEVC (`.hvc1`) frames from the glasses stream into images for the
/// on-screen preview and for sending to an LLM.
///
/// The stream is requested as HEVC rather than raw because only compressed frames can be
/// written straight into a `.mov` without re-encoding, and because the SDK keeps an HEVC stream
/// flowing when the app is in the background. Decoding is synchronous (no async flag), so the
/// output handler has run by the time `VTDecompressionSessionDecodeFrame` returns.
nonisolated final class HEVCFrameDecoder: @unchecked Sendable {
  private let lock = NSLock()
  private var session: VTDecompressionSession?
  private var format: CMFormatDescription?
  private var waitingForKeyframe = true
  private let ciContext = CIContext()

  func reset() {
    lock.lock()
    defer { lock.unlock() }
    if let session { VTDecompressionSessionInvalidate(session) }
    session = nil
    format = nil
    waitingForKeyframe = true
  }

  func decode(_ sampleBuffer: CMSampleBuffer) -> CGImage? {
    guard let newFormat = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
    let isKeyframe = sampleBuffer.isHEVCKeyframe

    lock.lock()
    defer { lock.unlock() }

    if let existing = format, !CMFormatDescriptionEqual(existing, otherFormatDescription: newFormat) {
      if let session { VTDecompressionSessionInvalidate(session) }
      session = nil
      waitingForKeyframe = true
    }
    if session == nil {
      let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA]
      var created: VTDecompressionSession?
      VTDecompressionSessionCreate(
        allocator: kCFAllocatorDefault,
        formatDescription: newFormat,
        decoderSpecification: nil,
        imageBufferAttributes: attributes as CFDictionary,
        outputCallback: nil,
        decompressionSessionOut: &created)
      session = created
      format = newFormat
      waitingForKeyframe = true
    }
    guard let session else { return nil }
    if waitingForKeyframe {
      guard isKeyframe else { return nil }
      waitingForKeyframe = false
    }

    nonisolated(unsafe) var output: CVImageBuffer?
    let status = VTDecompressionSessionDecodeFrame(
      session, sampleBuffer: sampleBuffer, flags: [], infoFlagsOut: nil
    ) { status, _, imageBuffer, _, _ in
      if status == noErr { output = imageBuffer }
    }
    guard status == noErr, let pixelBuffer = output else {
      waitingForKeyframe = true
      return nil
    }
    let image = CIImage(cvPixelBuffer: pixelBuffer)
    return ciContext.createCGImage(image, from: image.extent)
  }
}

extension CMSampleBuffer {
  /// True when the buffer holds an HEVC random-access picture (NAL types 16-21: BLA, IDR, CRA).
  /// Recordings must start on one of these or the first frames play back black.
  nonisolated var isHEVCKeyframe: Bool {
    guard let dataBuffer = CMSampleBufferGetDataBuffer(self) else { return false }
    let length = CMBlockBufferGetDataLength(dataBuffer)
    var offset = 0
    while offset + 5 <= length {
      var lengthBE: UInt32 = 0
      guard CMBlockBufferCopyDataBytes(dataBuffer, atOffset: offset, dataLength: 4, destination: &lengthBE) == kCMBlockBufferNoErr
      else { return false }
      let nalLength = Int(UInt32(bigEndian: lengthBE))
      offset += 4
      guard nalLength > 0, offset + nalLength <= length else { return false }
      var header: UInt8 = 0
      guard CMBlockBufferCopyDataBytes(dataBuffer, atOffset: offset, dataLength: 1, destination: &header) == kCMBlockBufferNoErr
      else { return false }
      let type = (header >> 1) & 0x3F
      if (16...21).contains(type) { return true }
      offset += nalLength
    }
    return false
  }
}
