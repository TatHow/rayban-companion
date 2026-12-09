import MWDATCore
import SwiftUI

/// Everything the app shares between screens.
@MainActor
final class AppServices {
  let settings: AppSettings
  let library: MediaLibrary
  let glasses: GlassesManager
  let providers: ProviderStore
  let assistant: VoiceAssistant

  init() {
    settings = AppSettings()
    library = MediaLibrary()
    glasses = GlassesManager(settings: settings, library: library)
    providers = ProviderStore()
    assistant = VoiceAssistant(store: providers, settings: settings, glasses: glasses)
    let glasses = self.glasses
    Task { await glasses.connectAtLaunchIfNeeded() }
  }
}

@main
struct GlassesCompanionApp: App {
  @State private var services: AppServices?
  @State private var setupError: String?

  /// True when the app is only hosting unit tests; the glasses SDK is not started then.
  private static var isHostingTests: Bool {
    ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
  }

  init() {
    guard !Self.isHostingTests else { return }
    do {
      try Wearables.configure()
      _services = State(initialValue: AppServices())
    } catch {
      _setupError = State(
        initialValue:
          "The Meta Wearables SDK could not start (\(error)). Check the MWDAT entries in Info.plist and that the app is signed with your team.")
    }
  }

  var body: some Scene {
    WindowGroup {
      if let services {
        RootView()
          .environment(services.settings)
          .environment(services.library)
          .environment(services.glasses)
          .environment(services.providers)
          .environment(services.assistant)
          .onOpenURL { services.glasses.handle(url: $0) }
      } else if let setupError {
        ContentUnavailableView(
          "Glasses SDK unavailable", systemImage: "exclamationmark.triangle",
          description: Text(setupError))
      } else {
        Text("Running tests")
      }
    }
  }
}

struct RootView: View {
  var body: some View {
    TabView {
      GlassesView()
        .tabItem { Label("Glasses", systemImage: "eyeglasses") }
      MediaCenterView()
        .tabItem { Label("Media", systemImage: "photo.on.rectangle") }
      AssistantView()
        .tabItem { Label("Assistant", systemImage: "waveform") }
      SettingsView()
        .tabItem { Label("Settings", systemImage: "gearshape") }
    }
  }
}
