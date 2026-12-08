# Hearing Aid

An experiment in making speech easier to understand in noisy rooms.

Conventional hearing aids amplify everything, so fans and background chatter drown out voices. This project tests a different approach: pick up sound with a wired earphone's microphone, remove the noise while keeping the voices, and play the cleaned speech back in the earphones.

The first prototype is an iPhone app for Apple wired EarPods.

## Status

Milestone 2 of the [plan](https://claude.ai/artifact/4XE1YUwgaHruHU7xLBpv7U): a live pass-through loop with gain, treble boost, a safety limiter and a delay meter. Speech enhancement (DeepFilterNet, with RNNoise as a fallback) comes next.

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
