import AVFoundation
import Foundation
import MediaPlayer
import Security
import Speech
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Replay, Repeat and Summary, set off by the buttons, keys or a headphone press.
///
/// The idea follows Thinking Machines' interaction models: a fast path that answers at once
/// (Replay plays the cleaned sound again from the engine's memory) and a slow path that works in
/// the background (Repeat and Summary read a live transcript) and speaks only once the room
/// has gone quiet, so it doesn't talk over the person you are listening to.
final class Assistant: ObservableObject {
    enum Action { case replay, repeatSentence, summary }

    static let replaySeconds = 10.0
    static let replaySpeed = 0.8
    static let summaryMinutes = 2.0

    /// What the app is doing for you right now, for the one quiet line under the dial.
    @Published private(set) var activity: String?

    let transcript = Transcript()
    let voice = Voice()
    /// Set by LiveCleaner while listening.
    weak var engine: HearingEngine?

    // MARK: Actions

    func run(_ action: Action) {
        DispatchQueue.main.async { self.perform(action) }
    }

    private func perform(_ action: Action) {
        guard let engine else { return }
        switch action {
        case .replay:
            voice.stop()
            if engine.isReplaying {
                engine.stopReplay()
                show(nil)
            } else if engine.replay(seconds: Self.replaySeconds, speed: Self.replaySpeed) {
                show("Replay", for: Self.replaySeconds / Self.replaySpeed)
            }
        case .repeatSentence:
            engine.stopReplay()
            guard let sentence = transcript.lastSentence() else { show("Nothing heard yet", for: 2); return }
            show("Repeat", for: 4)
            voice.speak(sentence)
        case .summary:
            engine.stopReplay()
            let text = transcript.text(lastSeconds: Self.summaryMinutes * 60)
            guard !text.isEmpty else { show("Nothing heard yet", for: 2); return }
            show("Summary")
            Task {
                let summary = await Summarizer.summarize(text)
                await self.waitForQuiet()
                await MainActor.run {
                    self.show("Summary", for: 6)
                    self.voice.speak(summary)
                }
            }
        }
    }

    /// Waits until nobody has spoken for a moment, up to 6 seconds.
    private func waitForQuiet() async {
        let start = Date()
        while transcript.quietFor < 1.2, Date().timeIntervalSince(start) < 6 {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    private var clearItem: DispatchWorkItem?
    private func show(_ text: String?, for seconds: Double? = nil) {
        clearItem?.cancel()
        activity = text
        guard let seconds else { return }
        let item = DispatchWorkItem { [weak self] in self?.activity = nil }
        clearItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    // MARK: Start and stop

    func start() {
        transcript.start()
        HeadphoneButtons.attach(self)
    }

    func stop() {
        transcript.stop()
        voice.stop()
        HeadphoneButtons.detach()
        show(nil)
    }
}

// MARK: - Headphone presses

/// One press of the headphone or media key replays, two repeat the last sentence, three summarize.
/// (Most headphones send one press as play/pause, two as next track and three as previous track.)
enum HeadphoneButtons {
    private static var targets: [Any] = []

    static func attach(_ assistant: Assistant) {
        detach()
        let center = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ action: Assistant.Action) {
            command.isEnabled = true
            targets.append(command.addTarget { _ in
                assistant.run(action)
                return .success
            })
        }
        on(center.togglePlayPauseCommand, .replay)
        on(center.playCommand, .replay)
        on(center.pauseCommand, .replay)
        on(center.nextTrackCommand, .repeatSentence)
        on(center.previousTrackCommand, .summary)
        // macOS sends media keys only to the app that is "now playing".
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [MPMediaItemPropertyTitle: "Hearing"]
        MPNowPlayingInfoCenter.default().playbackState = .playing
    }

    static func detach() {
        let center = MPRemoteCommandCenter.shared()
        for command in [center.togglePlayPauseCommand, center.playCommand, center.pauseCommand,
                        center.nextTrackCommand, center.previousTrackCommand] {
            command.removeTarget(nil)
        }
        targets.removeAll()
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
}

// MARK: - Live transcript

/// A rolling transcript of the last 15 minutes, made from the microphone in the background.
/// Uses Apple's on-device speech recognition when the Mac supports it for the language;
/// otherwise Apple's speech service.
final class Transcript {
    /// The capture thread writes 48 kHz mono audio here; a background queue drains it.
    let feed = RingBuffer(capacity: 48_000 * 4)

    private let queue = DispatchQueue(label: "hearing.transcript")
    private let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var timer: DispatchSourceTimer?
    private var running = false

    // Read from other threads through the queue.
    private var committed: [(time: Date, text: String)] = []
    private var partial = ""
    private var lastWordAt = Date.distantPast
    private let keep: TimeInterval = 15 * 60

    var quietFor: TimeInterval { queue.sync { Date().timeIntervalSince(lastWordAt) } }

    func start() {
        SFSpeechRecognizer.requestAuthorization { status in
            guard status == .authorized else { return }
            self.queue.async {
                guard !self.running else { return }
                self.running = true
                self.feed.reset()
                self.begin()
                let t = DispatchSource.makeTimerSource(queue: self.queue)
                t.schedule(deadline: .now() + 0.1, repeating: 0.1)
                t.setEventHandler { [weak self] in self?.pump() }
                t.resume()
                self.timer = t
            }
        }
    }

    func stop() {
        queue.async {
            self.running = false
            self.timer?.cancel()
            self.timer = nil
            self.task?.cancel()
            self.task = nil
            self.request = nil
            self.commitPartial()
        }
    }

    /// Text spoken in the last `seconds`, oldest first.
    func text(lastSeconds seconds: TimeInterval) -> String {
        queue.sync {
            let since = Date().addingTimeInterval(-seconds)
            let parts = committed.filter { $0.time >= since }.map { $0.text } + [partial]
            return parts.filter { !$0.isEmpty }.joined(separator: " ")
        }
    }

    func lastSentence() -> String? {
        let recent = text(lastSeconds: 60)
        var sentences: [String] = []
        recent.enumerateSubstrings(in: recent.startIndex..., options: .bySentences) { s, _, _, _ in
            if let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { sentences.append(s) }
        }
        return sentences.last ?? (recent.isEmpty ? nil : recent)
    }

    // On `queue` from here on.

    private func begin() {
        guard running, let recognizer, recognizer.isAvailable else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            self.queue.async {
                guard self.request === req else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    if text != self.partial { self.partial = text; self.lastWordAt = Date() }
                    if result.isFinal { self.restart() }
                } else if error != nil {
                    self.restart()
                }
            }
        }
    }

    private func restart() {
        commitPartial()
        task = nil
        request = nil
        begin()
    }

    private func commitPartial() {
        let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { committed.append((lastWordAt, text)) }
        partial = ""
        let cutoff = Date().addingTimeInterval(-keep)
        committed.removeAll { $0.time < cutoff }
    }

    private func pump() {
        guard let request else { begin(); return }
        let chunk = 4_800
        while true {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk)),
                  let data = buffer.floatChannelData?[0] else { return }
            let got = feed.read(into: data, count: chunk)
            if got == 0 { break }
            buffer.frameLength = AVAudioFrameCount(got)
            request.append(buffer)
            if got < chunk { break }
        }
        // Close a phrase after 1.5 s without new words: keep its text and start a fresh one at once,
        // so no audio is lost while the old one finishes.
        if !partial.isEmpty, Date().timeIntervalSince(lastWordAt) > 1.5 {
            request.endAudio()
            restart()
        }
    }
}

// MARK: - Spoken answers

/// Speaks answers into the same output as the cleaned sound, so they go to the chosen headphones
/// and through the volume limiter. Live sound is turned down while it speaks.
final class Voice {
    /// The playback callback mixes from here.
    let output = RingBuffer(capacity: 48_000 * 60)

    private let synth = AVSpeechSynthesizer()
    private let target = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    private var converter: AVAudioConverter?

    func speak(_ text: String) {
        stop()
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.95
        synth.write(utterance) { [weak self] buffer in
            guard let self, let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else { return }
            self.append(pcm)
        }
    }

    func stop() {
        synth.stopSpeaking(at: .immediate)
        output.reset()
    }

    private func append(_ pcm: AVAudioPCMBuffer) {
        if converter == nil || converter?.inputFormat != pcm.format {
            converter = AVAudioConverter(from: pcm.format, to: target)
        }
        guard let converter else { return }
        let capacity = AVAudioFrameCount(Double(pcm.frameLength) * 48_000 / pcm.format.sampleRate) + 256
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        _ = converter.convert(to: out, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return pcm
        }
        guard error == nil, let data = out.floatChannelData?[0] else { return }
        output.write(data, count: Int(out.frameLength))
    }
}

// MARK: - Summaries

/// Where a summary is made, in order:
///   1. On this Mac with Apple's Foundation Models (macOS 26 with Apple Intelligence on).
///   2. Claude, only if you saved your own Anthropic API key in Settings. The transcript text
///      (never audio) is sent to Anthropic.
///   3. Without AI: the last three sentences.
enum Summarizer {
    static let claudeModel = "claude-haiku-5-5"
    static let instructions = """
    You help a listener with hearing loss who missed parts of a conversation. \
    The text is a live speech transcript and may contain recognition errors. \
    Give the gist in at most 3 short sentences, in plain words, with no preamble. \
    Mention any question put to the listener, and any name, number, time or place.
    """

    static func summarize(_ transcript: String) async -> String {
        let text = String(transcript.suffix(8_000))

        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability {
                if let r = try? await LanguageModelSession(instructions: instructions)
                    .respond(to: "Transcript:\n" + text) {
                    return r.content
                }
            }
        }
        #endif

        if let key = Keychain.apiKey, !key.isEmpty, let r = try? await claude(text, key: key) {
            return r
        }

        var sentences: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { s, _, _, _ in
            if let s { sentences.append(s) }
        }
        return sentences.suffix(3).joined(separator: " ")
    }

    private static func claude(_ text: String, key: String) async throws -> String {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        let body: [String: Any] = [
            "model": claudeModel, "max_tokens": 300, "system": instructions,
            "messages": [["role": "user", "content": "Transcript:\n" + text]],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]] else { throw URLError(.badServerResponse) }
        return content.compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The optional API key lives in the Keychain.
enum Keychain {
    private static let service = "HearingAidMac.anthropic"

    static var apiKey: String? {
        get {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var out: AnyObject?
            guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
            return String(data: d, encoding: .utf8)
        }
        set {
            let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
            SecItemDelete(base as CFDictionary)
            guard let value = newValue, !value.isEmpty else { return }
            var add = base
            add[kSecValueData as String] = Data(value.utf8)
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}
