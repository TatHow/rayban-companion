import MWDATCore
import SwiftUI

@main
struct GlassesCompanionApp: App {
  @State private var settings: AppSettings
  @State private var library: MediaLibrary
  @State private var glasses: GlassesManager
  @State private var providers: ProviderStore
  @State private var assistant: VoiceAssistant

  init() {
    do {
      try Wearables.configure()
    } catch {
      assertionFailure("Wearables SDK configuration failed: \(error)")
    }
    let settings = AppSettings()
    let library = MediaLibrary()
    let glasses = GlassesManager(settings: settings, library: library)
    let providers = ProviderStore()
    _settings = State(initialValue: settings)
    _library = State(initialValue: library)
    _glasses = State(initialValue: glasses)
    _providers = State(initialValue: providers)
    _assistant = State(initialValue: VoiceAssistant(store: providers, settings: settings, glasses: glasses))
  }

  var body: some Scene {
    WindowGroup {
      RootView()
        .environment(settings)
        .environment(library)
        .environment(glasses)
        .environment(providers)
        .environment(assistant)
        .onOpenURL { glasses.handle(url: $0) }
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
