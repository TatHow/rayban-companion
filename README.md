# Glasses Companion (Ray-Ban Meta Gen 2)

An iOS app for Ray-Ban Meta (Gen 2) glasses built on Meta's
[Wearables Device Access Toolkit](https://github.com/meta/meta-wearables-dat-ios) (DAT) **v1.1.1**.

- **Media center**: live preview from the glasses camera, photos, long video recording on the
  phone, a gallery with share / save to Photos / delete, and on-phone video stabilization.
- **Multi-LLM voice assistant**: Claude, ChatGPT, Gemini, and any OpenAI-compatible server
  (Ollama, LM Studio, llama.cpp, vLLM, OpenRouter…). Say "ask Claude…", "ask Gemini…" and the
  request goes to that provider; replies are spoken through the glasses. Trigger phrases,
  models, base URLs, system prompts and API keys are all editable in the app.

> Not affiliated with Meta or EssilorLuxottica. GitHub Actions builds and tests every push and
> publishes an IPA for sideloading as the [`latest` release](../../releases/tag/latest).

## What the SDK lets an app do (and what it doesn't)

DAT is a developer preview. Here is what the app uses, checked against the SDK 1.1.1 headers:

| Want | Possible? | How this app does it |
|---|---|---|
| Live camera from the glasses | ✅ | `Camera.stream`, up to **720x1280 @ 30 fps**, HEVC over Wi-Fi |
| Longer videos than the glasses' 3-minute limit | ✅ (on the phone) | The phone records the stream to `.mov` without re-encoding. No time limit beyond battery and heat. Optional max length and auto-split into segments |
| Native 3K glasses video / the glasses' own stabilization | ❌ | DAT does not expose on-glasses recording, its resolution, or its stabilization settings. The stream is capped at 720p |
| Stabilization | ⚠️ in software | After recording, Vision measures shake and the app renders a cropped, stabilized copy. Crop and smoothing are adjustable. It fixes shake, not rotation |
| Access photos/videos already on the glasses | ❌ | No gallery or media-sync API. Media taken with the glasses' own button stays in the Meta AI app |
| Photos | ✅ | `Stream.capturePhoto` (stream resolution). Optional **high-res** photos through the experimental `Camera.photo` (pauses the stream briefly) |
| Glasses microphone in videos | ⚠️ experimental | Camera audio streaming (`StreamConfiguration.audioCodec`) needs mic permission in Meta AI |
| Voice commands | ✅ | Apple speech recognition on the phone, hearing the glasses mic over Bluetooth HFP (stable), or on-glasses transcription through the experimental `Speech` capability |
| Capture button | ⚠️ experimental | `Inputs` capability. Meta has to approve it for your app in Wearables Developer Center. Short press: photo. Hold: start/stop recording. Double press: push-to-talk |
| "Hey Meta" invoking this app | ⚠️ experimental | Voice Invocations exist in the SDK but need approval; not wired up here |

Experimental features "can be built and tested against, though apps using them cannot be
published yet" (DAT changelog). Each one has its own switch in Settings and is off by default
where it needs approval.

## Requirements

- Xcode 26.4+, iOS 17.2+ iPhone
- Ray-Ban Meta glasses on current firmware, paired in the **Meta AI** app
- **Developer Mode** on: Meta AI › Settings › your glasses › Developer Mode (it can switch off
  after firmware updates)
- API keys for the cloud providers you want to use

## Sideloading the IPA

Each push to `main` publishes `RayBanCompanion.ipa` on the [`latest` release](../../releases/tag/latest).
It is ad-hoc signed, so it must be re-signed with your Apple ID before it installs:

1. Install [Sideloadly](https://sideloadly.io/) (Mac or Windows) or AltStore, and plug in the iPhone.
2. Drag in `RayBanCompanion.ipa`, sign in with your Apple ID, and install. Sideloadly may need a
   unique bundle ID; use its "Advanced options" if it asks.
3. On the iPhone: Settings › General › VPN & Device Management › trust your Apple ID. On iOS 16+
   also turn on Settings › Privacy & Security › Developer Mode.
4. Turn on Developer Mode for the glasses in Meta AI (see Requirements).

Limits of sideloading:

- A free Apple ID expires the app after 7 days; a paid developer account lasts a year.
- Free accounts usually can't grant **Hotspot Configuration**. Without it the glasses camera
  stream over Wi-Fi may not start. Voice, photos over the stream, and the LLM features work
  best with a paid account; building from Xcode with your own team is the most reliable path.
- The SDK's `META_APP_ID` is `0` (Developer Mode). That is fine for personal use.

## Build and run

1. Open `RayBanCompanion.xcodeproj`. Xcode fetches the `meta-wearables-dat-ios` package (exact
   version 1.1.1).
2. Select the **RayBanCompanion** target › Signing & Capabilities: choose your team and change
   the bundle ID from `com.example.rayban.companion`. Check that **Hotspot Configuration** and
   **Access Wi-Fi Information** are listed (they come from `RayBanCompanion.entitlements`).
3. Run on your iPhone. On the Glasses tab tap **Connect with Meta AI**, approve in Meta AI, then
   **Start session** › **Preview**.
4. Settings › AI assistants: add API keys. Tap an assistant, then **Send a test question**.

No glasses? Turn on Settings › Development › **Simulated glasses**. MockDeviceKit pairs fake
glasses and uses the phone's back camera as the glasses camera.

For a release build outside Developer Mode, register the app in
[Wearables Developer Center](https://wearables.developer.meta.com/) and set the `META_APP_ID`
and `CLIENT_TOKEN` build settings (they feed `MWDAT` in `RayBanCompanion-Info.plist`).

## Voice routing

The router (`LLM/VoiceRouter.swift`) looks at the start of each utterance:

- `Ask Claude what's this building?` → Claude, question "what's this building?"
- `Okay, ask Gemini to translate this sign` → Gemini, "translate this sign"
- `ask chat gpt …` and `ask chatgpt …` both work (longest trigger wins; case and punctuation
  are ignored)
- Without a trigger, speech is ignored unless you turn off "Only answer when a trigger phrase is
  used"; then it goes to the default assistant. Push-to-talk always falls back to the default.

Each assistant has a **Vision** setting for the glasses camera:

- **Model decides (photo tool)**, the default for cloud providers. The model gets a `take_photo`
  tool and calls it only when the question needs it. The app then takes one photo and sends it
  back as the tool result.
- **When the question sounds visual**: a photo goes with questions that mention what you see
  ("look", "what is this", "read this", "translate this"…). The default for local models, many of
  which don't support tools.
- **Every question** or **Never**.

When the live preview is off, the app starts the camera just long enough to take one still and
stops it again; these photos are not saved to the gallery. Use a vision-capable model.

### Glasses session and audio

An open DAT session makes the glasses' own touchpad, capture button and "Hey Meta" stop
responding. So the app opens the session only while something needs it (preview, recording, a
photo for a question, on-glasses speech, or the capture-button option) and closes it 10 seconds
after the last use. **Start session** on the Glasses tab keeps it open until **End session**.
If the capture button or on-glasses speech is on, the app connects at launch, retrying quietly a
few times while the glasses wake up.

Short chimes play when the assistant starts listening, while it thinks, and when the answer is
ready (Settings › Voice › Chimes). Music or podcasts pause while it talks and resume afterwards.

Default models (editable, checked December 2026):

| Provider | API | Default model |
|---|---|---|
| Anthropic | `POST /v1/messages`, `anthropic-version: 2026-10-21` | `claude-opus-5-5` (low effort for fast spoken replies, server-side refusal fallback on) |
| OpenAI | `POST /v1/responses` | `gpt-6.2-sol` |
| Google | `POST /v1beta/models/{model}:generateContent` | `gemini-3.8-flash` |
| Local / other | `POST /v1/chat/completions` | `llama3.2-vision` (Ollama) |

For Ollama on your Mac: `OLLAMA_HOST=0.0.0.0 ollama serve`, then use `http://<mac-ip>:11434` as
the base URL. LM Studio: enable "Serve on local network", port 1234. iOS asks for Local Network
permission the first time.

API keys are stored in the iOS Keychain (this device only). Settings live in UserDefaults.

## Code map

```
RayBanCompanion/
  App/GlassesCompanionApp.swift   SDK setup, URL callback, tabs
  Glasses/GlassesManager.swift    registration, session, preview, photos, recording, inputs, speech
  Glasses/StreamSink.swift        frame/audio/photo callbacks off the main thread
  Glasses/VideoRecorder.swift     HEVC passthrough .mov writer + AAC glasses audio, segments
  Glasses/HEVCFrameDecoder.swift  VideoToolbox decode for preview and LLM frames
  Media/MediaLibrary.swift        gallery storage, Photos export
  Media/VideoStabilizer.swift     Vision-based two-pass stabilization
  LLM/                            providers, HTTP clients and take_photo tool loop, Keychain, voice router
  Assistant/                      speech recognition, TTS, chimes, assistant loop
  Views/                          SwiftUI screens
RayBanCompanionTests/             router, request/response and stabilizer tests
```

## Known gaps

- Built and unit-tested in CI only; it has not been tried on real glasses yet.
- Background behavior: recording and hands-free listening continue in the background (HEVC
  stream + `audio` background mode). iOS or the glasses may still end the session.
- While hands-free listening uses the Bluetooth HFP mic, other audio drops to call quality.
  Replies switch back to A2DP to play.
- The high-res photo path follows Meta's BirdSpotter sample. It is experimental and may need tuning on real
  glasses.
