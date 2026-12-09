import MWDATCamera
import MWDATCore
import SwiftUI

struct GlassesView: View {
  @Environment(GlassesManager.self) private var glasses
  @Environment(AppSettings.self) private var settings

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          connectionCard
          if glasses.registrationState == .registered {
            preview
            controls
          }
          if let message = glasses.errorMessage {
            Label(message, systemImage: "exclamationmark.triangle")
              .font(.footnote)
              .foregroundStyle(.red)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        .padding()
      }
      .navigationTitle("Glasses")
    }
  }

  // MARK: Connection

  private var connectionCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Image(systemName: glasses.hasDevice ? "eyeglasses" : "eyeglasses.slash")
          .font(.title2)
        VStack(alignment: .leading) {
          Text(glasses.deviceNames.first ?? "No glasses found")
            .font(.headline)
          Text(statusLine)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
      }
      switch glasses.registrationState {
      case .registered:
        HStack {
          if glasses.sessionState == .started || glasses.sessionState == .paused {
            Button("End session", role: .destructive) { glasses.closeSessionManually() }
          } else {
            Button("Start session") { Task { await glasses.openSessionManually() } }
              .disabled(!glasses.hasDevice)
          }
          Spacer()
          Button("Disconnect app") { Task { await glasses.unregister() } }
            .font(.caption)
        }
        .buttonStyle(.bordered)
      case .registering:
        ProgressView("Waiting for the Meta AI app…")
      default:
        Text("Connect this app in the Meta AI app first. Turn on Developer Mode in Meta AI > Settings > your glasses.")
          .font(.footnote)
          .foregroundStyle(.secondary)
        Button("Connect with Meta AI") { Task { await glasses.register() } }
          .buttonStyle(.borderedProminent)
      }
    }
    .padding()
    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
  }

  private var statusLine: String {
    var parts = ["Registration: \(glasses.registrationState.description)"]
    if let state = glasses.sessionState { parts.append("Session: \(state.description)") }
    if let state = glasses.streamState { parts.append("Camera: \(String(describing: state))") }
    return parts.joined(separator: " · ")
  }

  // MARK: Preview

  private var preview: some View {
    ZStack(alignment: .topLeading) {
      RoundedRectangle(cornerRadius: 16).fill(.black)
      if let image = glasses.previewImage {
        Image(uiImage: image)
          .resizable()
          .scaledToFit()
          .clipShape(RoundedRectangle(cornerRadius: 16))
      } else {
        VStack(spacing: 8) {
          Image(systemName: "video.slash").font(.largeTitle)
          Text(glasses.isPreviewing ? "Waiting for video…" : "Preview is off")
        }
        .foregroundStyle(.white.opacity(0.7))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      if glasses.isRecording, let start = glasses.recordingStartedAt {
        RecordingBadge(start: start)
          .padding(10)
      }
    }
    .aspectRatio(9.0 / 16.0, contentMode: .fit)
    .frame(maxHeight: 460)
  }

  // MARK: Controls

  private var controls: some View {
    VStack(spacing: 12) {
      HStack(spacing: 24) {
        Button {
          Task {
            if glasses.isPreviewing { await glasses.stopPreview() } else { await glasses.startPreview() }
          }
        } label: {
          Label(glasses.isPreviewing ? "Stop" : "Preview", systemImage: glasses.isPreviewing ? "stop.fill" : "play.fill")
        }
        .buttonStyle(.bordered)

        Button {
          Task { await glasses.takePhoto() }
        } label: {
          Image(systemName: "camera.fill").font(.title2).frame(width: 56, height: 56)
        }
        .buttonStyle(.borderedProminent)
        .clipShape(Circle())
        .disabled(glasses.isTakingPhoto)

        Button {
          Task { await glasses.toggleRecording() }
        } label: {
          Image(systemName: glasses.isRecording ? "stop.circle.fill" : "record.circle")
            .font(.title)
            .foregroundStyle(.red)
            .frame(width: 56, height: 56)
        }
        .buttonStyle(.bordered)
        .clipShape(Circle())
      }
      Text(captureSummary)
        .font(.caption)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      if let status = glasses.statusMessage {
        Text(status).font(.caption).foregroundStyle(.green)
      }
    }
  }

  private var captureSummary: String {
    var parts = [settings.streamQuality.label, "\(settings.frameRate) fps"]
    parts.append(settings.maxRecordingMinutes == 0 ? "no time limit" : "max \(settings.maxRecordingMinutes) min")
    if settings.autoStabilize { parts.append("auto-stabilize") }
    if settings.recordGlassesAudio { parts.append("glasses audio") }
    return parts.joined(separator: " · ")
  }
}

private struct RecordingBadge: View {
  let start: Date
  var body: some View {
    TimelineView(.periodic(from: start, by: 1)) { context in
      let seconds = Int(context.date.timeIntervalSince(start))
      Label(String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60), systemImage: "record.circle")
        .font(.caption.monospacedDigit().bold())
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.red, in: Capsule())
        .foregroundStyle(.white)
    }
  }
}
