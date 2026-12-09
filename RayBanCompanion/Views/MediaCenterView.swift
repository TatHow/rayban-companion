import AVKit
import SwiftUI

struct MediaCenterView: View {
  @Environment(MediaLibrary.self) private var library
  @State private var filter: Filter = .all

  enum Filter: String, CaseIterable, Identifiable {
    case all = "All", photos = "Photos", videos = "Videos"
    var id: String { rawValue }
  }

  private var filtered: [MediaItem] {
    switch filter {
    case .all: library.items
    case .photos: library.items.filter { $0.kind == .photo }
    case .videos: library.items.filter { $0.kind == .video }
    }
  }

  private let columns = [GridItem(.adaptive(minimum: 110), spacing: 4)]

  var body: some View {
    NavigationStack {
      Group {
        if library.items.isEmpty {
          ContentUnavailableView(
            "No media yet", systemImage: "photo.on.rectangle",
            description: Text("Photos and videos you take with your glasses show up here."))
        } else {
          ScrollView {
            LazyVGrid(columns: columns, spacing: 4) {
              ForEach(filtered) { item in
                NavigationLink(value: item) { MediaThumbnail(item: item) }
              }
            }
            .padding(4)
          }
        }
      }
      .navigationTitle("Media")
      .navigationDestination(for: MediaItem.self) { MediaDetailView(item: $0) }
      .toolbar {
        ToolbarItem(placement: .principal) {
          Picker("Filter", selection: $filter) {
            ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
          }
          .pickerStyle(.segmented)
          .frame(width: 240)
        }
      }
    }
  }
}

private struct MediaThumbnail: View {
  @Environment(MediaLibrary.self) private var library
  let item: MediaItem
  @State private var image: UIImage?

  var body: some View {
    ZStack(alignment: .bottomLeading) {
      Color.gray.opacity(0.2)
      if let image {
        Image(uiImage: image).resizable().scaledToFill()
      }
      HStack(spacing: 4) {
        if item.kind == .video {
          Image(systemName: "video.fill")
          if let duration = item.duration { Text(formatDuration(duration)) }
        }
        if item.source == .stabilized { Image(systemName: "camera.metering.center.weighted") }
        if item.source == .highRes { Text("HQ") }
        if library.stabilizing.contains(item.id) { ProgressView().controlSize(.mini) }
      }
      .font(.caption2.bold())
      .foregroundStyle(.white)
      .shadow(radius: 2)
      .padding(4)
    }
    .aspectRatio(1, contentMode: .fill)
    .clipped()
    .task(id: item.id) { image = await library.thumbnail(for: item) }
  }
}

struct MediaDetailView: View {
  @Environment(MediaLibrary.self) private var library
  @Environment(AppSettings.self) private var settings
  @Environment(\.dismiss) private var dismiss
  let item: MediaItem
  @State private var player: AVPlayer?
  @State private var message: String?

  var body: some View {
    VStack(spacing: 12) {
      switch item.kind {
      case .photo:
        if let image = UIImage(contentsOfFile: library.url(for: item).path) {
          Image(uiImage: image).resizable().scaledToFit()
        }
      case .video:
        VideoPlayer(player: player)
          .onAppear { player = AVPlayer(url: library.url(for: item)) }
          .onDisappear { player?.pause() }
      }

      VStack(alignment: .leading, spacing: 4) {
        Text(item.createdAt.formatted(date: .abbreviated, time: .standard)).font(.subheadline)
        Text(detailLine).font(.caption).foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal)

      if let progress = library.stabilizeProgress[item.id] {
        ProgressView("Stabilizing…", value: progress).padding(.horizontal)
      }
      if let message {
        Text(message).font(.caption).foregroundStyle(.secondary)
      }
    }
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItemGroup(placement: .bottomBar) {
        ShareLink(item: library.url(for: item))
        Spacer()
        Button {
          Task {
            do {
              try await library.exportToPhotos(item)
              message = "Saved to Photos"
            } catch {
              message = "Couldn't save to Photos: \(error.localizedDescription)"
            }
          }
        } label: {
          Image(systemName: item.savedToPhotos ? "checkmark.circle" : "square.and.arrow.down")
        }
        if item.kind == .video {
          Spacer()
          Button {
            Task {
              do {
                _ = try await library.stabilize(
                  item, crop: settings.stabilizationCrop, smoothingSeconds: settings.stabilizationSmoothing)
                message = "Stabilized copy added to Media"
              } catch {
                message = "Stabilization failed: \(error.localizedDescription)"
              }
            }
          } label: {
            Label("Stabilize", systemImage: "camera.metering.center.weighted")
          }
          .disabled(library.stabilizing.contains(item.id))
        }
        Spacer()
        Button(role: .destructive) {
          library.delete(item)
          dismiss()
        } label: {
          Image(systemName: "trash")
        }
      }
    }
  }

  private var detailLine: String {
    var parts: [String] = []
    switch item.source {
    case .stream: parts.append("Photo from stream")
    case .highRes: parts.append("High-res photo")
    case .recording: parts.append("Recorded on phone")
    case .stabilized: parts.append("Stabilized copy")
    }
    if let duration = item.duration { parts.append(formatDuration(duration)) }
    if let size = try? FileManager.default.attributesOfItem(atPath: library.url(for: item).path)[.size] as? Int64 {
      parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
    }
    return parts.joined(separator: " · ")
  }
}

func formatDuration(_ seconds: TimeInterval) -> String {
  let total = Int(seconds.rounded())
  return total >= 3600
    ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    : String(format: "%d:%02d", total / 60, total % 60)
}
