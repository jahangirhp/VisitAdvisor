import AVFoundation
import CoreML
import Foundation
import SwiftUI
import UIKit
import AudioCommon
import KokoroTTS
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

/// English voices of Kokoro-82M offered in the settings (id, label).
enum NaturalVoices {
    static let all: [(id: String, label: String)] = [
        ("af_heart", "Heart — American, female"),
        ("af_bella", "Bella — American, female"),
        ("am_michael", "Michael — American, male"),
        ("am_fenrir", "Fenrir — American, male"),
        ("bf_emma", "Emma — British, female"),
        ("bm_george", "George — British, male"),
    ]
    static let defaultID = "af_heart"
}

/// On-device neural narrator voice (Kokoro-82M via Core ML, Apache-2.0),
/// English only. The model is downloaded once into Application Support
/// (excluded from backup) and loaded on first use; everything runs offline.
@MainActor
final class NaturalVoice: ObservableObject {
    static let shared = NaturalVoice()

    enum State: Equatable {
        case notDownloaded, downloading(Double), downloaded, loading, ready, failed(String)
    }

    @Published private(set) var state: State = .notDownloaded
    /// Seconds the last load took (download excluded), for the settings screen.
    @Published private(set) var lastLoadSeconds: Double?
    /// The library's current step ("Downloading model...", "Loading vocabulary...", …).
    @Published private(set) var stage = ""
    private var loadTask: Task<KokoroTTSModel, Error>?
    private var attempt = 0
    /// When the current load started (for a live counter in settings).
    @Published private(set) var loadStarted: Date?
    private var engine: NaturalVoiceEngine?

    private static var directory: URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return base.appending(path: "NaturalVoice/Kokoro-82M", directoryHint: .isDirectory)
    }

    private static let downloadedKey = "naturalVoice.downloaded"
    var isDownloaded: Bool { UserDefaults.standard.bool(forKey: Self.downloadedKey) }

    private init() {
        // Loaded lazily (memory): only when a visit starts or the voice is tested.
        state = UserDefaults.standard.bool(forKey: Self.downloadedKey) ? .downloaded : .notDownloaded
    }

    var isReady: Bool { state == .ready }

    /// Downloads (first time) and loads the model.
    func prepare() async {
        if engine != nil { state = .ready; return }
        if case .downloading = state { return }
        if state == .loading { return }
        let directory = Self.directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var resource = URLResourceValues()
        resource.isExcludedFromBackup = true
        var excluded = directory
        try? excluded.setResourceValues(resource)
        state = isDownloaded ? .loading : .downloading(0)
        attempt += 1
        let current = attempt
        stage = ""
        let offline = isDownloaded
        let started = Date()
        loadStarted = started
        // The download runs in the app, so it pauses when the screen locks:
        // keep the screen on until it is done.
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            loadStarted = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
        do {
            // Detached: loading compiles the model for the Neural Engine and runs
            // a warm-up sentence. It must never run on the main thread, whatever
            // isolation the library's async functions inherit.
            // The library fetches large files as 16 parallel 8 MB ranges and
            // gives up on a stalled attempt only after 5 minutes. On phone
            // Wi-Fi that stalls part-way (seen at 28%); fewer ranges and a
            // 1-minute stall limit make it recover quickly. Each retry resumes
            // from the chunks already saved.
            setenv("HF_DOWNLOAD_RANGE_CONCURRENCY", "4", 1)
            setenv("HF_DOWNLOAD_STALL_TIMEOUT", "60", 1)
            let task = Task.detached(priority: .userInitiated) {
                // CPU only: on device the GPU compiler (MPSGraph) rejects one of
                // this model's transpose ops ("axes in perm tensor must be
                // unique") and aborts the app; the Neural Engine setting falls
                // back to the GPU for that op and fails the same way.
                // Failed attempts are retried by the library (5/15/30/60 s);
                // show them instead of looking frozen.
                let options = DownloadOptions(retryDelaysSeconds: [5, 10, 20, 30, 60, 60, 60, 60, 60], onRetry: { event in
                    let wait = event.retryInSeconds.map { ", retrying in \($0) s" } ?? ""
                    let reason = String(event.error.localizedDescription.prefix(80))
                    let text = "Network problem (attempt \(event.attempt) of \(event.maxAttempts))\(wait): \(reason)"
                    Task { @MainActor in NaturalVoice.shared.stage = text }
                })
                return try await KokoroTTSModel.fromPretrained(
                    cacheDir: directory, offlineMode: offline, computeUnits: .cpuOnly,
                    downloadOptions: options, warmUp: true
                ) { fraction, message in
                    Task { @MainActor in
                        let voice = NaturalVoice.shared
                        voice.stage = message
                        if case .downloading = voice.state { voice.state = .downloading(fraction) }
                    }
                }
            }
            loadTask = task
            defer { loadTask = nil }
            let model = try await task.value
            guard current == attempt else { return }  // cancelled meanwhile
            engine = NaturalVoiceEngine(model: model)
            UserDefaults.standard.set(true, forKey: Self.downloadedKey)
            if offline { lastLoadSeconds = Date().timeIntervalSince(started) }
            state = .ready
        } catch {
            guard current == attempt else { return }
            let reason = String(error.localizedDescription.prefix(160))
            state = .failed(offline ? "The natural voice could not be loaded. \(reason)"
                                    : "Download failed: \(reason). Try again; it continues where it stopped.")
        }
    }

    /// Stops waiting for a download or load (the next attempt starts over).
    func cancel() {
        attempt += 1  // results of the running attempt are ignored
        loadTask?.cancel()
        loadTask = nil
        state = isDownloaded ? .downloaded : .notDownloaded
        stage = ""
    }

    /// Removes the downloaded model (frees storage).
    func remove() {
        engine = nil
        try? FileManager.default.removeItem(at: Self.directory)
        UserDefaults.standard.set(false, forKey: Self.downloadedKey)
        state = .notDownloaded
    }

    /// Mono 24 kHz samples for one piece of text.
    func synthesize(_ text: String, voice: String, speed: Float) async throws -> [Float] {
        guard let engine else { throw NaturalVoiceEngine.Failure.notReady }
        // Detached for the same reason as loading: synthesis is heavy.
        return try await Task.detached(priority: .userInitiated) {
            try await engine.synthesize(text, voice: voice, speed: speed)
        }.value
    }

    /// Splits text into sentences so speaking can start after the first one.
    nonisolated static func sentences(_ text: String) -> [String] {
        var result: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, _, _, _ in
            if let sentence = sentence?.trimmingCharacters(in: .whitespacesAndNewlines), !sentence.isEmpty {
                result.append(sentence)
            }
        }
        return result.isEmpty ? [text] : result
    }
}

/// Synthesis off the main thread; one request at a time.
actor NaturalVoiceEngine {
    enum Failure: Error { case notReady }
    private let model: KokoroTTSModel

    init(model: KokoroTTSModel) { self.model = model }

    func synthesize(_ text: String, voice: String, speed: Float) throws -> [Float] {
        try model.synthesize(text: text, voice: voice, language: "en", speed: speed)
    }
}

/// Plays synthesized speech sentence by sentence: the next sentence is
/// synthesized while the current one plays, so a story starts after the
/// first sentence is ready and has no gaps.
final class NaturalSpeechPlayer: @unchecked Sendable {  // used from the narrator (main actor) only
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: Double(KokoroTTSModel.outputSampleRate), channels: 1)!
    private var attached = false
    /// Phonon streams 80 ms chunks at its own rate; it gets its own node.
    private let phononPlayer = AVAudioPlayerNode()
    private let phononFormat = AVAudioFormat(standardFormatWithSampleRate: Phonon.sampleRate, channels: 1)!

    func speak(_ text: String, voice: String, speed: Float) async throws {
        if !attached {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            engine.attach(phononPlayer)
            engine.connect(phononPlayer, to: engine.mainMixerNode, format: phononFormat)
            attached = true
        }
        if !engine.isRunning { try engine.start() }
        if PhononVoices.isPhonon(voice) { return try await speakPhonon(text, voice: voice) }
        player.play()
        let sentences = NaturalVoice.sentences(text)
        var pending: Task<[Float], Error>? = Task { try await NaturalVoice.shared.synthesize(sentences[0], voice: voice, speed: speed) }
        var played: [Task<Void, Never>] = []
        for index in sentences.indices {
            try Task.checkCancellation()
            guard let current = pending else { break }
            let samples = try await current.value
            pending = index + 1 < sentences.count
                ? Task { try await NaturalVoice.shared.synthesize(sentences[index + 1], voice: voice, speed: speed) }
                : nil
            played.append(schedule(samples))
            // Keep at most one sentence queued ahead of the one playing.
            if played.count >= 2 { await played[played.count - 2].value }
        }
        for finished in played { await finished.value }
    }

    /// Phonon: audio is played as it is generated, sentence after sentence
    /// with no gap (it has no speed setting).
    private func speakPhonon(_ text: String, voice: String) async throws {
        let tts = try await PhononVoice.shared.engine(voice: voice)
        phononPlayer.play()
        let node = phononPlayer
        let format = phononFormat
        try await tts.speak(text) { samples in
            guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            node.scheduleBuffer(buffer)
        }
        try Task.checkCancellation()
        // Buffers play in order: a short silence queued last finishes when all have played.
        let (finished, signal) = AsyncStream<Void>.makeStream()
        if let marker = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 240) {
            marker.frameLength = 240
            memset(marker.floatChannelData![0], 0, 240 * MemoryLayout<Float>.size)
            node.scheduleBuffer(marker, completionCallbackType: .dataPlayedBack) { _ in signal.finish() }
        } else {
            signal.finish()
        }
        for await _ in finished {}
        try Task.checkCancellation()
    }

    func stop() {
        player.stop()
        phononPlayer.stop()
        if engine.isRunning { engine.stop() }
    }

    func pause() {
        if player.isPlaying { player.pause() }
        if phononPlayer.isPlaying { phononPlayer.pause() }
    }

    func resume() {
        guard engine.isRunning else { return }
        if !player.isPlaying { player.play() }
        if !phononPlayer.isPlaying { phononPlayer.play() }
    }

    /// Queues the samples now (order preserved); the task ends when they have
    /// played (or the player was stopped).
    private func schedule(_ samples: [Float]) -> Task<Void, Never> {
        guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return Task {}
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let (finished, signal) = AsyncStream<Void>.makeStream()
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in signal.finish() }
        return Task { for await _ in finished {} }
    }
}

/// Download / load / ready status of the natural voice, with Cancel and
/// Remove. Shared by the visitor app's narrator settings and the admin app.
struct NaturalVoiceStatusView: View {
    @ObservedObject private var natural = NaturalVoice.shared

    var body: some View {
        switch natural.state {
        case .notDownloaded:
            Button { Task { await natural.prepare() } } label: { Label("Download natural voice", systemImage: "arrow.down.circle") }
        case .downloading(let fraction):
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: fraction) {
                    // Above ~70% the files are downloaded and the model is being
                    // prepared on this iPhone, which can take a few minutes.
                    Text(fraction < 0.7 ? "Downloading natural voice… \(Int(fraction * 100))%"
                         : "Preparing the voice on this iPhone… \(Int(fraction * 100))%")
                        .font(.caption)
                }
                if let started = natural.loadStarted {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("\(natural.stage.isEmpty ? "Working" : natural.stage) · \(Int(context.date.timeIntervalSince(started))) s")
                            .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                Text("Keep the app open until it finishes.")
                    .font(.caption2).foregroundStyle(.secondary)
                Button("Cancel", role: .cancel) { natural.cancel() }.font(.caption)
            }
        case .downloaded:
            HStack {
                Label("Downloaded", systemImage: "checkmark.circle").foregroundStyle(.green)
                Spacer()
                Button("Load now") { Task { await natural.prepare() } }
            }
            removeButton
        case .loading:
            HStack {
                ProgressView()
                if let started = natural.loadStarted {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("Loading natural voice… \(Int(context.date.timeIntervalSince(started))) s").font(.caption).monospacedDigit()
                    }
                } else {
                    Text("Loading natural voice…").font(.caption)
                }
                Spacer()
                Button("Cancel") { natural.cancel() }.font(.caption)
            }
        case .ready:
            Label(natural.lastLoadSeconds.map { "Ready, works offline (loaded in \(Int($0.rounded())) s)" } ?? "Ready, works offline",
                  systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            removeButton
        case .failed(let message):
            Text(message).foregroundStyle(.orange).font(.caption)
            Button("Try again") { Task { await natural.prepare() } }
        }
    }

    private var removeButton: some View {
        Button("Remove natural voice", role: .destructive) { natural.remove() }
    }
}
