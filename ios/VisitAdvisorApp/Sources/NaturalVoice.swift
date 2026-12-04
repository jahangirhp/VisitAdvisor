import AVFoundation
import Foundation
import PhononTTS

/// Text as it should be spoken. Stories can contain formatting from the
/// content writer (Markdown `**bold**`, bullets, links, `[1]` citations,
/// symbols); a voice reads those aloud ("asterisk", "hash", …).
enum SpeechText {
    static func clean(_ text: String) -> String {
        var s = text
        let replacements: [(String, String)] = [
            (#"\[([^\]]+)\]\((?:https?://)?[^)]*\)"#, "$1"),   // [text](link) → text
            (#"https?://\S+"#, ""),                            // bare links
            (#"\[\d+(?:[,–-]\s*\d+)*\]|【[^】]*】"#, ""),       // [1], [2-3], 【…】 citations
            (#"(?m)^\s*(?:#{1,6}|[-*•+>]|\d+[.)])\s+"#, ""),   // headings, bullets, quotes, numbered lists
            (#"[*_`#~|<>^\\{}]+"#, " "),                       // remaining formatting symbols
            (#"\s*[—–]\s*"#, ", "),                           // dashes read better as a pause
            ("&", " and "),
            (#"[ \t]{2,}"#, " "),
            (#"\s+([,.;:!?])"#, "$1"),
            (#",\s*,"#, ","),
        ]
        for (pattern, template) in replacements {
            s = s.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        // Lines without final punctuation (headings, list items) end with a pause.
        s = s.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { line in line.last.map { ".!?:;,".contains($0) } == true ? line : line + "." }
            .joined(separator: " ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum NaturalVoice {
    /// Splits text into sentences (question answering picks the best ones).
    static func sentences(_ text: String) -> [String] {
        var result: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, _, _, _ in
            if let sentence = sentence?.trimmingCharacters(in: .whitespacesAndNewlines), !sentence.isEmpty {
                result.append(sentence)
            }
        }
        return result.isEmpty ? [text] : result
    }

    /// Older versions downloaded the Kokoro voice (~300 MB); free that space.
    static func removeOldKokoro() {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: false) else { return }
        try? FileManager.default.removeItem(at: base.appending(path: "NaturalVoice", directoryHint: .isDirectory))
        UserDefaults.standard.removeObject(forKey: "naturalVoice.downloaded")
    }
}

/// Plays the Phonon voice as it is generated: sound starts with the first
/// chunk and sentences follow each other with no gap.
final class NaturalSpeechPlayer: @unchecked Sendable {  // used from the narrator (main actor) only
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: Phonon.sampleRate, channels: 1)!
    private var attached = false
    private var configurationObserver: NSObjectProtocol?

    init() {
        // A route or session change (glasses connecting, the microphone
        // starting) stops the engine and drops what it was playing: start it
        // again so the guide never waits for audio that will not come.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self, self.attached else { return }
            try? self.engine.start()
        }
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    func speak(_ text: String, voice: String) async throws {
        if !attached {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            attached = true
        }
        if !engine.isRunning { try engine.start() }
        let tts = try await PhononVoice.shared.engine(voice: voice)
        player.play()
        let node = player
        let format = format
        let total = SampleCount()
        try await tts.speak(text) { samples in
            guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            node.scheduleBuffer(buffer)
            total.add(samples.count)
        }
        try Task.checkCancellation()
        // Never wait longer than the speech itself (plus a margin): if audio
        // was interrupted, the guide carries on instead of hanging silently.
        let longest = Double(total.value) / Phonon.sampleRate + 2
        // Buffers play in order: a short silence queued last finishes when all have played.
        let (finished, signal) = AsyncStream<Void>.makeStream()
        if let marker = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 240) {
            marker.frameLength = 240
            memset(marker.floatChannelData![0], 0, 240 * MemoryLayout<Float>.size)
            node.scheduleBuffer(marker, completionCallbackType: .dataPlayedBack) { _ in signal.finish() }
        } else {
            signal.finish()
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in finished {} }
            group.addTask { try? await Task.sleep(for: .seconds(longest)) }
            await group.next()
            group.cancelAll()
        }
        try Task.checkCancellation()
    }

    func stop() {
        player.stop()
        if engine.isRunning { engine.stop() }
    }

    func pause() { if player.isPlaying { player.pause() } }

    func resume() { if engine.isRunning, !player.isPlaying { player.play() } }
}

/// Samples scheduled so far (added from Phonon's callback thread).
private final class SampleCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add(_ more: Int) { lock.withLock { count += more } }
}
