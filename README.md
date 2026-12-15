# Hearing Aid

An experiment in making speech easier to understand in noisy rooms.

Conventional hearing aids amplify everything, so fans and background chatter drown out voices. This project tests a different approach: pick up sound with a wired earphone's microphone, remove the noise while keeping the voices, and play the cleaned speech back in the earphones.

The first prototype is an iPhone app for Apple wired EarPods.

## Status

Milestone 3 of the [plan](https://claude.ai/artifact/4XE1YUwgaHruHU7xLBpv7U): a live loop from the earphone mic to the earphones with:

- **AI speech cleanup**: DeepFilterNet3 from the open-source [EfficientNoiseReduction](https://github.com/JacobLinCool/apple-efficient-noise-reduction) Swift package (MIT; weights MIT/Apache-2.0), on the CPU with Accelerate. About 40 ms of model delay plus 30 ms of compute margin. Needs 48 kHz input.
- **Apple noise reduction**: iOS voice processing (as in FaceTime), with a shortcut to Mic Mode / Voice Isolation.
- **Bluetooth headphones**: by default sound plays through them in full quality (A2DP) while the iPhone mic listens, so AI cleanup still works. A switch uses the headphones' own mic instead (call-quality HFP, no AI cleanup). Bluetooth adds roughly 150 to 250 ms of delay.
- A low-cut filter for fan and hum rumble, treble boost, gain, a safety limiter and a delay meter.

Xcode downloads the package the first time you open the project (File > Packages > Resolve Package Versions if it does not).

## Mac app (recommended)

`mac/HearingAidMac.xcodeproj` is a one-window Mac app: the MacBook microphone listens, DeepFilterNet3 removes background noise on the Mac's CPU, and the cleaned speech plays in your headphones. It builds on the open-source [EfficientNoiseReduction](https://github.com/JacobLinCool/apple-efficient-noise-reduction) package and its `noise-reduction live` command, which kept speech clear over a fan on full, a TV and a second phone in a test on 8 December 2026.

1. Open `mac/HearingAidMac.xcodeproj` in Xcode and wait for the package to download.
2. Choose **My Mac** as the run destination and press Run. Allow microphone access when asked.
3. Pick **MacBook Air Microphone** as Input and your headphones as Output, then click the round button (or press Space).

The app picks its own mic and headphones, so you don't need to change System Settings. It converts the mic to 48 kHz, which Bluetooth headphones need. **Clean / Raw** switches between cleaned and raw sound for comparison. Delay is automatic: it starts at about 0.07 s and steps up only if the sound breaks up.

### Replay, Repeat and Summary

- **Replay** (R, or one press on the headphones) plays the last 10 seconds again at 0.8x speed, pitch unchanged, with the live sound turned down. Press again to stop.
- **Repeat** (T, or two presses) reads the last sentence aloud.
- **Summary** (S, or three presses) sums up the last 2 minutes and speaks it once the room goes quiet.

Repeat and Summary use a live transcript made with Apple's speech recognition, on the Mac where it supports your language (otherwise Apple's speech service). Summaries are made on the Mac with Apple Intelligence on macOS 26. On older macOS, you can add your own Anthropic API key in Settings (Command-comma), and only the transcript text is sent. Without either, Summary reads the last three sentences. Headphone presses work while the app is the one playing; another app playing music may take them.

### The sound engine

After DeepFilterNet3, the sound goes through the engine in `core/` (C, with its own tests: `cd core && make test`). It replaces the old hard clipping with a real volume limiter, so the output never goes above -6 dBFS whatever Boost is set to. It also keeps the last 40 seconds for Replay, and has per-ear, per-pitch hearing tuning ready for a hearing test. Its own noise reduction is off here, and it adds under 1 ms of delay. Build Release for the lowest delay.

This app is not a medical device and is no substitute for an audiologist.

## Run it on your iPhone

You need a Mac with Xcode 16 or later, an iPhone on iOS 17 or later, and Apple wired EarPods that fit the phone's port.

1. Open `ios/HearingAid.xcodeproj` in Xcode.
2. Select the **HearingAid** target, open **Signing & Capabilities**, and pick your Apple ID under **Team**. If Xcode says the bundle identifier is taken, change it to something unique, such as `com.yourname.HearingAid`.
3. Plug the iPhone into the Mac, pick it as the run destination, and press Run. The Simulator cannot do live microphone pass-through.
4. The first time, the iPhone may ask you to trust the developer: **Settings > General > VPN & Device Management**. Then turn on **Developer Mode** if prompted.
5. Plug in the EarPods, open the app, keep the volume low, and tap **Start listening**.

With a free Apple ID the app stops opening after 7 days. Run it again from Xcode to reinstall.

## Measuring the delay

Tap **Measure delay** while listening. Hold one EarPod right against the inline microphone and keep the room quiet. The app plays a short beep and times how long the microphone takes to hear it, then adds its own buffering. Under about 30 ms should feel natural; the plan assumes about 50 to 60 ms once speech enhancement is added.

## How it works

`AudioEngine.swift` runs an `AVAudioEngine` loop in measurement mode (no Apple voice processing) with 5 ms buffers: microphone → `AVAudioSinkNode` → `SpeechProcessor` → ring buffer → `AVAudioSourceNode` → earphones. `SpeechProcessor.swift` is where the enhancement model will plug in.
