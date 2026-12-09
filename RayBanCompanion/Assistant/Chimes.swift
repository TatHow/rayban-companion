import AVFoundation

/// Short tones so the wearer knows what the assistant is doing without looking at the phone:
/// a rising tone when it starts listening, a soft tick while it thinks, and a falling tone when
/// the answer is ready. The tones are generated in code, so the app ships no sound files.
final class Chimes {
  enum Kind: CaseIterable {
    case listen, think, done

    /// Frequencies (Hz) of the notes, played one after another.
    var notes: [Double] {
      switch self {
      case .listen: [660, 990]
      case .think: [520]
      case .done: [880, 587]
      }
    }
  }

  private var players: [Kind: AVAudioPlayer] = [:]

  init() {
    for kind in Kind.allCases {
      let data = Self.wav(notes: kind.notes)
      players[kind] = try? AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue)
      players[kind]?.volume = 0.6
      players[kind]?.prepareToPlay()
    }
  }

  /// Plays on whatever audio route is active (the glasses when they are connected).
  func play(_ kind: Kind) {
    guard let player = players[kind] else { return }
    let session = AVAudioSession.sharedInstance()
    if session.category != .playAndRecord && session.category != .playback {
      try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
    }
    try? session.setActive(true)
    player.currentTime = 0
    player.play()
  }

  /// A 16-bit mono PCM WAV of sine notes, each 90 ms with a short fade in and out.
  static func wav(notes: [Double], sampleRate: Double = 22_050, noteSeconds: Double = 0.09) -> Data {
    let perNote = Int(sampleRate * noteSeconds)
    let fade = Int(sampleRate * 0.012)
    var samples: [Int16] = []
    samples.reserveCapacity(perNote * notes.count)
    for frequency in notes {
      for i in 0..<perNote {
        var amplitude = 0.35
        if i < fade { amplitude *= Double(i) / Double(fade) }
        if i > perNote - fade { amplitude *= Double(perNote - i) / Double(fade) }
        let value = sin(2 * .pi * frequency * Double(i) / sampleRate) * amplitude
        samples.append(Int16(value * Double(Int16.max)))
      }
    }

    var data = Data()
    func append<T: FixedWidthInteger>(_ value: T) {
      withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    let byteCount = UInt32(samples.count * 2)
    data.append(contentsOf: Array("RIFF".utf8))
    append(UInt32(36) + byteCount)
    data.append(contentsOf: Array("WAVE".utf8))
    data.append(contentsOf: Array("fmt ".utf8))
    append(UInt32(16))  // fmt chunk size
    append(UInt16(1))  // PCM
    append(UInt16(1))  // mono
    append(UInt32(sampleRate))
    append(UInt32(sampleRate) * 2)  // byte rate
    append(UInt16(2))  // block align
    append(UInt16(16))  // bits per sample
    data.append(contentsOf: Array("data".utf8))
    append(byteCount)
    for sample in samples { append(sample) }
    return data
  }
}
