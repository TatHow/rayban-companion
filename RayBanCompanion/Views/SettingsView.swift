import SwiftUI

struct SettingsView: View {
  @Environment(AppSettings.self) private var settings
  @Environment(ProviderStore.self) private var store
  @Environment(GlassesManager.self) private var glasses
  @State private var editing: LLMProvider?

  var body: some View {
    @Bindable var settings = settings
    @Bindable var store = store
    NavigationStack {
      Form {
        Section {
          ForEach(store.providers) { provider in
            Button {
              editing = provider
            } label: {
              HStack {
                VStack(alignment: .leading) {
                  Text(provider.name).foregroundStyle(provider.isEnabled ? .primary : .secondary)
                  Text("\(provider.kind.displayName) · \(provider.model)")
                    .font(.caption).foregroundStyle(.secondary)
                  Text(provider.triggerPhrases.map { "\"\($0)\"" }.joined(separator: ", "))
                    .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                if provider.id == store.defaultProvider?.id {
                  Text("Default").font(.caption2).padding(4).background(.tint.opacity(0.15), in: Capsule())
                }
              }
            }
          }
          .onDelete { offsets in offsets.map { store.providers[$0] }.forEach(store.delete) }
          Button {
            editing = LLMProvider(
              name: "New assistant", kind: .openAICompatible,
              baseURL: LLMProviderKind.openAICompatible.defaultBaseURL, model: "", triggerPhrases: ["ask local"])
          } label: {
            Label("Add assistant", systemImage: "plus")
          }
          Picker("Default assistant", selection: $store.defaultProviderID) {
            ForEach(store.providers.filter(\.isEnabled)) { Text($0.name).tag(Optional($0.id)) }
          }
          Toggle("Only answer when a trigger phrase is used", isOn: $store.requireTrigger)
        } header: {
          Text("AI assistants")
        } footer: {
          Text("Say a trigger phrase at the start, like \"ask Claude what's the weather like in Tokyo\". Push to talk always uses the default assistant when no trigger is said.")
        }

        Section {
          Picker("Speech recognition", selection: $settings.voiceEngine) {
            ForEach(AppSettings.VoiceEngine.allCases) { Text($0.label).tag($0) }
          }
          Toggle("Speak replies through glasses", isOn: $settings.speakReplies)
          Toggle("Chimes for listening, thinking and done", isOn: $settings.playChimes)
          VStack(alignment: .leading) {
            Text("Speaking speed")
            Slider(value: $settings.speechRate, in: 0.3...0.65)
          }
          Toggle("Remember follow-up context", isOn: $settings.keepConversationContext)
        } header: {
          Text("Voice")
        } footer: {
          Text("On-glasses transcription uses Meta's experimental Speech capability; apps using it can't be published yet.")
        }

        Section {
          Picker("Stream quality", selection: $settings.streamQuality) {
            ForEach(AppSettings.StreamQuality.allCases) { Text($0.label).tag($0) }
          }
          Picker("Frame rate", selection: $settings.frameRate) {
            ForEach(AppSettings.frameRates, id: \.self) { Text("\($0) fps").tag($0) }
          }
          Picker("Max video length", selection: $settings.maxRecordingMinutes) {
            ForEach(AppSettings.maxDurations, id: \.self) { Text($0 == 0 ? "No limit" : "\($0) min").tag($0) }
          }
          Picker("Split into files every", selection: $settings.segmentMinutes) {
            ForEach(AppSettings.segmentLengths, id: \.self) { Text($0 == 0 ? "Don't split" : "\($0) min").tag($0) }
          }
          Toggle("Record glasses microphone (experimental)", isOn: $settings.recordGlassesAudio)
          Toggle("Save new media to Photos", isOn: $settings.autoSaveToPhotos)
        } header: {
          Text("Video capture")
        } footer: {
          Text("Video streams from the glasses over Wi-Fi and is recorded on your phone, so the glasses' 3-minute limit doesn't apply. The stream tops out at 720x1280, 30 fps, and the SDK lowers it when the link is weak. Long recordings warm the glasses; they may stop the stream if they get too hot or the battery is low. Changes apply the next time you start the preview.")
        }

        Section {
          Toggle("Stabilize new videos automatically", isOn: $settings.autoStabilize)
          VStack(alignment: .leading) {
            Text("Crop margin: \(Int(settings.stabilizationCrop * 100))%")
            Slider(value: $settings.stabilizationCrop, in: 0.05...0.25)
          }
          VStack(alignment: .leading) {
            Text("Smoothing: \(settings.stabilizationSmoothing, specifier: "%.1f") s")
            Slider(value: $settings.stabilizationSmoothing, in: 0.3...3)
          }
        } header: {
          Text("Stabilization")
        } footer: {
          Text("The glasses SDK has no stabilization control, so the app stabilizes a copy on your phone. More crop and smoothing gives steadier video with a narrower view. It removes shake, not rotation.")
        }

        Section {
          Toggle("High-res photos (experimental)", isOn: $settings.highResPhotos)
          Toggle("Use glasses capture button (experimental)", isOn: $settings.useCaptureButton)
        } header: {
          Text("Photos and buttons")
        } footer: {
          Text("High-res photos pause the video stream for a moment. The capture button needs Meta to approve the Inputs capability for your app in Wearables Developer Center: short press for a photo, hold to start or stop recording, double press to ask the default assistant.")
        }

        Section("Development") {
          Toggle("Simulated glasses (MockDeviceKit)", isOn: Binding(
            get: { settings.useMockGlasses },
            set: { on in
              settings.useMockGlasses = on
              if on { glasses.enableMockGlasses() } else { Task { await glasses.disableMockGlasses() } }
            }))
        }
      }
      .navigationTitle("Settings")
      .sheet(item: $editing) { provider in
        ProviderEditorView(provider: provider)
      }
    }
  }
}

struct ProviderEditorView: View {
  @Environment(ProviderStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  @State var provider: LLMProvider
  @State private var apiKey = ""
  @State private var triggersText = ""
  @State private var testResult: String?
  @State private var testing = false

  var body: some View {
    NavigationStack {
      Form {
        Section("Assistant") {
          TextField("Name", text: $provider.name)
          Toggle("Enabled", isOn: $provider.isEnabled)
          Picker("Type", selection: $provider.kind) {
            ForEach(LLMProviderKind.allCases) { Text($0.displayName).tag($0) }
          }
          .onChange(of: provider.kind) { _, kind in
            provider.baseURL = kind.defaultBaseURL
            provider.model = kind.suggestedModels.first ?? ""
          }
        }

        Section {
          TextField("Base URL", text: $provider.baseURL)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          TextField("Model", text: $provider.model)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          Menu("Suggested models") {
            ForEach(provider.kind.suggestedModels, id: \.self) { model in
              Button(model) { provider.model = model }
            }
          }
          SecureField(provider.kind.needsAPIKey ? "API key" : "API key (optional)", text: $apiKey)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        } header: {
          Text("Connection")
        } footer: {
          Text(connectionHint)
        }

        Section {
          TextField("Trigger phrases", text: $triggersText, axis: .vertical)
            .textInputAutocapitalization(.never)
        } header: {
          Text("Trigger phrases")
        } footer: {
          Text("Comma-separated. Say one at the start of a sentence: \"ask claude\", \"hey claude\". Matching ignores case and punctuation.")
        }

        Section {
          Picker("Use the glasses camera", selection: $provider.visionMode) {
            ForEach(VisionMode.allCases) { Text($0.label).tag($0) }
          }
        } header: {
          Text("Vision")
        } footer: {
          Text("\"Model decides\" gives the model a take_photo tool, so it looks only when the question needs it. Local models without tool support should use \"When the question sounds visual\".")
        }

        Section("Behavior") {
          Stepper("Max reply tokens: \(provider.maxOutputTokens)", value: $provider.maxOutputTokens, in: 128...8192, step: 128)
          TextField("System prompt", text: $provider.systemPrompt, axis: .vertical)
            .lineLimit(3...8)
        }

        Section {
          Button(testing ? "Testing…" : "Send a test question") { Task { await test() } }
            .disabled(testing)
          if let testResult { Text(testResult).font(.footnote) }
        }
      }
      .navigationTitle(provider.name)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            commit()
            dismiss()
          }
        }
      }
      .onAppear {
        apiKey = store.apiKey(for: provider)
        triggersText = provider.triggerPhrases.joined(separator: ", ")
      }
    }
  }

  private var connectionHint: String {
    switch provider.kind {
    case .anthropic: "Get a key at platform.claude.com. Keys are stored in the iOS Keychain."
    case .openAI: "Get a key at platform.openai.com. Keys are stored in the iOS Keychain."
    case .gemini: "Get a key at aistudio.google.com. Keys are stored in the iOS Keychain."
    case .openAICompatible:
      "Ollama: http://<computer-ip>:11434 (start it with OLLAMA_HOST=0.0.0.0). LM Studio: http://<computer-ip>:1234. Any OpenAI-compatible server works, including hosted ones like OpenRouter or Groq."
    }
  }

  private func commit() {
    provider.triggerPhrases = triggersText
      .split(separator: ",")
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .filter { !$0.isEmpty }
    store.upsert(provider)
    store.setAPIKey(apiKey, for: provider)
  }

  private func test() async {
    testing = true
    defer { testing = false }
    commit()
    do {
      let reply = try await LLMService(keyStore: store.keyStore).send(
        LLMRequest(prompt: "Say hello in five words."), to: provider)
      testResult = "✅ \(reply.text)"
    } catch {
      testResult = "❌ \(error.localizedDescription)"
    }
  }
}
