import SwiftUI

struct AssistantView: View {
  @Environment(VoiceAssistant.self) private var assistant
  @Environment(ProviderStore.self) private var store
  @Environment(GlassesManager.self) private var glasses
  @State private var typed = ""
  @State private var selectedProviderID: UUID?

  private var enabledProviders: [LLMProvider] { store.providers.filter(\.isEnabled) }

  var body: some View {
    NavigationStack {
      List {
        Section {
          Toggle(isOn: Binding(
            get: { assistant.isHandsFree },
            set: { on in Task { await assistant.setHandsFree(on) } })
          ) {
            VStack(alignment: .leading) {
              Text("Hands-free listening")
              Text("Say a trigger phrase, like \(examplePhrases)")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
          Button {
            assistant.startPushToTalk()
          } label: {
            Label("Push to talk (uses default assistant)", systemImage: "mic.fill")
          }
          .disabled(assistant.isPushToTalk)
          if assistant.isHandsFree || assistant.isPushToTalk {
            HStack {
              Image(systemName: "waveform").symbolEffect(.variableColor.iterative, isActive: true)
              Text(assistant.partialTranscript.isEmpty ? "Listening…" : assistant.partialTranscript)
                .foregroundStyle(.secondary)
            }
          }
          if assistant.isThinking { ProgressView("Thinking…") }
          if assistant.isSpeaking {
            Button("Stop speaking") { assistant.stopSpeaking() }
          }
          if let error = assistant.errorMessage {
            Text(error).font(.footnote).foregroundStyle(.red)
          }
        }

        Section("Type a question") {
          Picker("Assistant", selection: $selectedProviderID) {
            ForEach(enabledProviders) { Text($0.name).tag(Optional($0.id)) }
          }
          HStack {
            TextField("Ask something…", text: $typed, axis: .vertical)
            Button {
              guard let provider = enabledProviders.first(where: { $0.id == selectedProviderID })
                ?? store.defaultProvider
              else { return }
              let question = typed
              typed = ""
              Task { await assistant.ask(question, provider: provider) }
            } label: {
              Image(systemName: "arrow.up.circle.fill").font(.title2)
            }
            .disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty)
          }
          if glasses.isPreviewing {
            Label("Questions about what you see include the current glasses frame.", systemImage: "eye")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }

        Section("Conversation") {
          if assistant.log.isEmpty {
            Text("Nothing asked yet.").foregroundStyle(.secondary)
          }
          ForEach(assistant.log) { exchange in
            VStack(alignment: .leading, spacing: 6) {
              HStack {
                Text(exchange.providerName).font(.caption.bold())
                if exchange.includedImage { Image(systemName: "photo").font(.caption) }
                Spacer()
                Text(exchange.date.formatted(date: .omitted, time: .shortened))
                  .font(.caption2).foregroundStyle(.secondary)
              }
              Text(exchange.question).font(.subheadline)
              if let answer = exchange.answer {
                Text(answer).font(.body).textSelection(.enabled)
              } else if let error = exchange.error {
                Text(error).font(.footnote).foregroundStyle(.red)
              } else {
                ProgressView()
              }
            }
            .padding(.vertical, 4)
          }
        }
      }
      .navigationTitle("Assistant")
      .toolbar {
        Button("Clear") { assistant.clearConversation() }
          .disabled(assistant.log.isEmpty)
      }
      .onAppear {
        if selectedProviderID == nil { selectedProviderID = store.defaultProvider?.id }
      }
    }
  }

  private var examplePhrases: String {
    let phrases = enabledProviders.compactMap { $0.triggerPhrases.first }.prefix(3)
    return phrases.map { "\"\($0)…\"" }.joined(separator: ", ")
  }
}
