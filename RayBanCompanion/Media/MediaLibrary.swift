import AVFoundation
import Foundation
import Observation
import Photos
import UIKit

struct MediaItem: Codable, Identifiable, Hashable {
  enum Kind: String, Codable { case photo, video }
  enum Source: String, Codable {
    /// Still taken from the live stream (`Stream.capturePhoto`), same size as the stream.
    case stream
    /// Full-resolution still from the experimental `Camera.photo` capability.
    case highRes
    /// Video recorded on the phone from the glasses stream.
    case recording
    /// Stabilized copy of another video.
    case stabilized
  }

  var id: UUID = UUID()
  var kind: Kind
  var source: Source
  var filename: String
  var createdAt: Date = Date()
  var duration: TimeInterval?
  var derivedFrom: UUID?
  var savedToPhotos = false
}

/// Photos and videos from the glasses, stored in the app's Documents/Media folder with a
/// small JSON index. Files can be shared, saved to Photos, stabilized or deleted.
@Observable
final class MediaLibrary {
  private(set) var items: [MediaItem] = []
  var stabilizing: Set<UUID> = []
  var stabilizeProgress: [UUID: Double] = [:]

  let directory: URL
  private var indexURL: URL { directory.appendingPathComponent("index.json") }
  private var thumbnails: [UUID: UIImage] = [:]

  init(directory: URL? = nil) {
    let base =
      directory
      ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Media", isDirectory: true)
    self.directory = base
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    load()
  }

  func url(for item: MediaItem) -> URL { directory.appendingPathComponent(item.filename) }

  // MARK: Adding

  @discardableResult
  func addPhoto(_ data: Data, source: MediaItem.Source) throws -> MediaItem {
    let item = MediaItem(kind: .photo, source: source, filename: "photo-\(UUID().uuidString).jpg")
    try data.write(to: url(for: item), options: .atomic)
    insert(item)
    return item
  }

  /// Registers a video file that already sits in `directory` (the recorder writes there).
  @discardableResult
  func addVideo(at fileURL: URL, duration: TimeInterval, source: MediaItem.Source = .recording, derivedFrom: UUID? = nil)
    throws -> MediaItem
  {
    var item = MediaItem(
      kind: .video, source: source, filename: fileURL.lastPathComponent, duration: duration,
      derivedFrom: derivedFrom)
    if fileURL.deletingLastPathComponent().standardizedFileURL != directory.standardizedFileURL {
      item.filename = "video-\(UUID().uuidString).mov"
      try FileManager.default.moveItem(at: fileURL, to: url(for: item))
    }
    insert(item)
    return item
  }

  private func insert(_ item: MediaItem) {
    items.insert(item, at: 0)
    save()
  }

  // MARK: Editing

  func delete(_ item: MediaItem) {
    try? FileManager.default.removeItem(at: url(for: item))
    items.removeAll { $0.id == item.id }
    thumbnails[item.id] = nil
    save()
  }

  func exportToPhotos(_ item: MediaItem) async throws {
    let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
    guard status == .authorized || status == .limited else {
      throw CocoaError(.userCancelled)
    }
    let fileURL = url(for: item)
    let isPhoto = item.kind == .photo
    try await PHPhotoLibrary.shared().performChanges {
      let request = PHAssetCreationRequest.forAsset()
      request.addResource(with: isPhoto ? .photo : .video, fileURL: fileURL, options: nil)
    }
    if let index = items.firstIndex(where: { $0.id == item.id }) {
      items[index].savedToPhotos = true
      save()
    }
  }

  /// Makes a stabilized copy of a video and adds it to the library.
  func stabilize(_ item: MediaItem, crop: Double, smoothingSeconds: Double) async throws -> MediaItem {
    guard item.kind == .video, !stabilizing.contains(item.id) else { throw CocoaError(.featureUnsupported) }
    stabilizing.insert(item.id)
    stabilizeProgress[item.id] = 0
    defer {
      stabilizing.remove(item.id)
      stabilizeProgress[item.id] = nil
    }
    let output = directory.appendingPathComponent("stabilized-\(UUID().uuidString).mov")
    let id = item.id
    let stabilizer = VideoStabilizer(cropFraction: crop, smoothingSeconds: smoothingSeconds)
    let duration = try await stabilizer.stabilize(input: url(for: item), output: output) { [weak self] progress in
      Task { @MainActor in self?.stabilizeProgress[id] = progress }
    }
    return try addVideo(at: output, duration: duration, source: .stabilized, derivedFrom: item.id)
  }

  // MARK: Thumbnails

  func thumbnail(for item: MediaItem) async -> UIImage? {
    if let cached = thumbnails[item.id] { return cached }
    let fileURL = url(for: item)
    let image: UIImage?
    switch item.kind {
    case .photo:
      image = UIImage(contentsOfFile: fileURL.path)?.preparingThumbnail(of: CGSize(width: 300, height: 300))
    case .video:
      let generator = AVAssetImageGenerator(asset: AVURLAsset(url: fileURL))
      generator.appliesPreferredTrackTransform = true
      generator.maximumSize = CGSize(width: 300, height: 300)
      image = (try? await generator.image(at: .zero)).map { UIImage(cgImage: $0.image) }
    }
    thumbnails[item.id] = image
    return image
  }

  // MARK: Persistence

  private func load() {
    guard let data = try? Data(contentsOf: indexURL),
      let saved = try? JSONDecoder().decode([MediaItem].self, from: data)
    else { return }
    // Drop entries whose files are gone.
    items = saved.filter { FileManager.default.fileExists(atPath: url(for: $0).path) }
  }

  private func save() {
    guard let data = try? JSONEncoder().encode(items) else { return }
    try? data.write(to: indexURL, options: .atomic)
  }
}
