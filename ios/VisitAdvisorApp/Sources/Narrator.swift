import AVFoundation
import Foundation
import Speech
import SwiftUI

/// Narrator preferences, kept on the device.
enum NarratorMode: String, CaseIterable, Identifiable {
    case off, ask, automatic
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: "Off"
        case .ask: "Ask first"
        case .automatic: "Tell automatically"
        }
    }
}

enum NarratorSettings {
    static let modeKey = "narrator.mode"
    static let chimeKey = "narrator.chime"
    static let voiceAnswerKey = "narrator.voiceAnswer"
    static let voiceKey = "narrator.voice"
    static let rateKey = "narrator.rate"
    static let languageKey = "narrator.language"

    static var mode: NarratorMode { NarratorMode(rawValue: UserDefaults.standard.string(forKey: modeKey) ?? "") ?? .ask }
    static var chime: Bool { UserDefaults.standard.object(forKey: chimeKey) as? Bool ?? true }
    static var voiceAnswer: Bool { UserDefaults.standard.object(forKey: voiceAnswerKey) as? Bool ?? true }
    static var rate: Float {
        (UserDefaults.standard.object(forKey: rateKey) as? Double).map(Float.init) ?? AVSpeechUtteranceDefaultSpeechRate
    }
    static var language: String { UserDefaults.standard.string(forKey: languageKey) ?? defaultLanguage }
    static var voice: AVSpeechSynthesisVoice? {
        if let id = UserDefaults.standard.string(forKey: voiceKey), let voice = AVSpeechSynthesisVoice(identifier: id) { return voice }
        return AVSpeechSynthesisVoice(language: language)
    }

    static var defaultLanguage: String {
        let preferred = Locale.preferredLanguages.first ?? "en-US"
        return AVSpeechSynthesisVoice(language: preferred) != nil ? preferred : "en-US"
    }
}

/// Announces recognised exhibits and reads their story.
///
/// Detection → short chime (plays on the glasses when they are the audio
/// output) → "Ask first": the exhibit's name and "Would you like to hear its
/// story?", answered by voice (on-device speech recognition, via the glasses'
/// microphone when connected) or with the on-screen buttons → story.
/// "Tell automatically": chime, then the story straight away.
@MainActor
final class Narrator: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    enum Phase: Equatable { case idle, asking(String), listening(String), telling(String) }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var heard = ""

    private let synthesizer = AVSpeechSynthesizer()
    private var speechDone: CheckedContinuation<Void, Never>?
    private var chimePlayer: AVAudioPlayer?
    private let audioEngine = AVAudioEngine()
    private var recognitionTask: SFSpeechRecognitionTask?
    private var lastAnnounced: [String: Date] = [:]
    private var current: ExhibitContent?
    private var flow: Task<Void, Never>?
    /// Optional richer text (introduction + story) fetched online; falls back to
    /// the offline description.
    var storyProvider: ((ExhibitContent) async -> String?)?

    /// Same exhibit is not announced again within this time.
    static let repeatAfter: TimeInterval = 300

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    var isBusy: Bool { phase != .idle }

    // MARK: Entry points

    func exhibitRecognised(_ exhibit: ExhibitContent) {
        let mode = NarratorSettings.mode
        guard mode != .off, !isBusy else { return }
        if let last = lastAnnounced[exhibit.id], Date().timeIntervalSince(last) < Self.repeatAfter { return }
        lastAnnounced[exhibit.id] = Date()
        current = exhibit
        flow = Task { [weak self] in
            guard let self else { return }
            await self.chime()
            if mode == .automatic {
                await self.tell(exhibit)
            } else {
                await self.ask(exhibit)
            }
        }
    }

    /// On-screen "Tell me".
    func accept() {
        guard let exhibit = current else { return }
        switch phase {
        case .asking, .listening:
            stopListening()
            startTelling(exhibit)
        default:
            break
        }
    }

    /// Manual "Tell the story" from the result card (any mode).
    func tellNow(_ exhibit: ExhibitContent) {
        stop()
        current = exhibit
        startTelling(exhibit)
    }

    /// On-screen "Not now" / stop button.
    func stop() {
        flow?.cancel()
        flow = nil
        stopListening()
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        finishSpeech()
        phase = .idle
        deactivateAudio()
    }

    private func startTelling(_ exhibit: ExhibitContent) {
        flow?.cancel()
        synthesizer.stopSpeaking(at: .immediate)
        finishSpeech()
        flow = Task { [weak self] in await self?.tell(exhibit) }
    }

    // MARK: Flow

    private func ask(_ exhibit: ExhibitContent) async {
        phase = .asking(exhibit.id)
        await speak("\(exhibit.name). Would you like to hear its story?")
        guard !Task.isCancelled, phase == .asking(exhibit.id) else { return }
        if NarratorSettings.voiceAnswer, await Self.speechPermitted() {
            phase = .listening(exhibit.id)
            switch await listenForAnswer(seconds: 6) {
            case .yes: await tell(exhibit)
            case .no, .none: if !Task.isCancelled { phase = .idle; deactivateAudio() }
            }
        } else {
            // No voice answer: the on-screen buttons stay for a few seconds.
            try? await Task.sleep(for: .seconds(8))
            if phase == .asking(exhibit.id) { phase = .idle; deactivateAudio() }
        }
    }

    private func tell(_ exhibit: ExhibitContent) async {
        guard !Task.isCancelled else { return }
        phase = .telling(exhibit.id)
        var parts = [exhibit.name]
        if let creator = exhibit.creator { parts.append("By \(creator).") }
        if let year = exhibit.year { parts.append(year + ".") }
        let story = await storyProvider?(exhibit) ?? exhibit.description
        parts.append(story ?? "There is no story for this object yet.")
        await speak(parts.joined(separator: " "))
        if !Task.isCancelled, phase == .telling(exhibit.id) { phase = .idle; deactivateAudio() }
    }

    // MARK: Audio

    private func activate(recording: Bool) {
        let session = AVAudioSession.sharedInstance()
        do {
            if recording {
                // Hands-free profile: glasses microphone and speakers.
                try session.setCategory(.playAndRecord, mode: .default,
                                        options: [.allowBluetooth, .allowBluetoothA2DP, .duckOthers, .defaultToSpeaker])
            } else {
                // Best quality playback; routes to the glasses when connected.
                try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            }
            try session.setActive(true)
        } catch {
            NSLog("[Narrator] audio session: \(error)")
        }
    }

    private func deactivateAudio() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func chime() async {
        guard NarratorSettings.chime else { return }
        activate(recording: false)
        chimePlayer = try? AVAudioPlayer(data: Self.chimeWAV)
        chimePlayer?.volume = 0.8
        chimePlayer?.play()
        try? await Task.sleep(for: .milliseconds(450))
    }

    /// Two short rising tones (E6 → B6), generated in memory.
    static let chimeWAV: Data = {
        let rate = 44_100
        var samples: [Int16] = []
        for (frequency, duration) in [(1318.5, 0.12), (1975.5, 0.18)] {
            let count = Int(Double(rate) * duration)
            for i in 0..<count {
                let t = Double(i) / Double(rate)
                let envelope = min(1, Double(i) / 400) * min(1, Double(count - i) / 2000)
                samples.append(Int16(sin(2 * .pi * frequency * t) * envelope * 0.35 * Double(Int16.max)))
            }
        }
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = samples.count * 2
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + bytes))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(rate)); append(UInt32(rate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(bytes))
        for sample in samples { append(sample) }
        return data
    }()

    private func speak(_ text: String) async {
        guard !Task.isCancelled else { return }
        activate(recording: false)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = NarratorSettings.voice
        utterance.rate = NarratorSettings.rate
        utterance.postUtteranceDelay = 0.1
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            speechDone = done
            synthesizer.speak(utterance)
        }
    }

    private func finishSpeech() {
        speechDone?.resume()
        speechDone = nil
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finishSpeech() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finishSpeech() }
    }

    // MARK: Voice answer (on-device speech recognition)

    enum Answer { case yes, no }

    static let yesWords = ["yes", "yeah", "yep", "sure", "okay", "ok", "please", "tell me", "go ahead", "ja", "graag", "oui", "si", "sí"]
    static let noWords = ["no", "nope", "not now", "skip", "later", "stop", "nee", "non"]

    static func speechPermitted() async -> Bool {
        let speech: Bool = await withCheckedContinuation { done in
            SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0 == .authorized) }
        }
        guard speech else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }

    private func listenForAnswer(seconds: Double) async -> Answer? {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: NarratorSettings.language)) ?? SFSpeechRecognizer(),
              recognizer.isAvailable else { return nil }
        activate(recording: true)
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        let input = audioEngine.inputNode
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
            request.append(buffer)
        }
        audioEngine.prepare()
        guard (try? audioEngine.start()) != nil else { stopListening(); return nil }
        heard = ""
        return await withCheckedContinuation { (done: CheckedContinuation<Answer?, Never>) in
            var finished = false
            let finish: @MainActor (Answer?) -> Void = { [weak self] answer in
                guard !finished else { return }
                finished = true
                self?.stopListening()
                done.resume(returning: answer)
            }
            recognitionTask = recognizer.recognitionTask(with: request) { result, error in
                let text = result?.bestTranscription.formattedString.lowercased() ?? ""
                Task { @MainActor in
                    self.heard = text
                    if let answer = Self.answer(in: text) { finish(answer) } else if error != nil { finish(nil) }
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(seconds))
                finish(nil)
            }
        }
    }

    static func answer(in text: String) -> Answer? {
        let words = " " + text.lowercased().filter { $0.isLetter || $0 == " " } + " "
        if noWords.contains(where: { words.contains(" \($0) ") }) { return .no }
        if yesWords.contains(where: { words.contains(" \($0) ") }) { return .yes }
        return nil
    }

    private func stopListening() {
        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionTask?.cancel()
        recognitionTask = nil
    }
}

// MARK: - Settings screen

struct NarratorSettingsView: View {
    @AppStorage(NarratorSettings.modeKey) private var mode: NarratorMode = .ask
    @AppStorage(NarratorSettings.chimeKey) private var chime = true
    @AppStorage(NarratorSettings.voiceAnswerKey) private var voiceAnswer = true
    @AppStorage(NarratorSettings.languageKey) private var language = NarratorSettings.defaultLanguage
    @AppStorage(NarratorSettings.voiceKey) private var voiceID = ""
    @AppStorage(NarratorSettings.rateKey) private var rate: Double = Double(AVSpeechUtteranceDefaultSpeechRate)
    @State private var tester = AVSpeechSynthesizer()

    private var languages: [String] {
        Array(Set(AVSpeechSynthesisVoice.speechVoices().map(\.language))).sorted {
            (Locale.current.localizedString(forIdentifier: $0) ?? $0) < (Locale.current.localizedString(forIdentifier: $1) ?? $1)
        }
    }

    private var voices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.language == language }
            .sorted { ($0.quality.rawValue, $0.name) > ($1.quality.rawValue, $1.name) }
    }

    var body: some View {
        Form {
            Section {
                Picker("When an object is recognised", selection: $mode) {
                    ForEach(NarratorMode.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Play a sound", isOn: $chime)
                if mode == .ask {
                    Toggle("Answer by voice (yes / no)", isOn: $voiceAnswer)
                }
            } footer: {
                Text(mode == .ask
                     ? "Plays a sound, says the object's name and asks if you want its story. Answer “yes” or “no”, or use the buttons on screen. With Ray-Ban Meta glasses connected, sound and microphone are on the glasses. Speech is recognised on this iPhone."
                     : mode == .automatic
                     ? "Plays a sound and tells the story straight away, without asking."
                     : "Objects are shown on screen only.")
            }
            Section("Voice") {
                Picker("Language", selection: $language) {
                    ForEach(languages, id: \.self) { Text(Locale.current.localizedString(forIdentifier: $0) ?? $0).tag($0) }
                }
                .onChange(of: language) { voiceID = "" }
                Picker("Voice", selection: $voiceID) {
                    Text("Default").tag("")
                    ForEach(voices, id: \.identifier) { voice in
                        Text(voice.quality == .default ? voice.name : "\(voice.name) (enhanced)").tag(voice.identifier)
                    }
                }
                VStack(alignment: .leading) {
                    Text("Speed")
                    Slider(value: $rate, in: Double(AVSpeechUtteranceMinimumSpeechRate)...Double(AVSpeechUtteranceMaximumSpeechRate) * 0.75)
                }
                Button("Test voice") {
                    tester.stopSpeaking(at: .immediate)
                    let utterance = AVSpeechUtterance(string: "This is how your museum guide will sound.")
                    utterance.voice = NarratorSettings.voice
                    utterance.rate = Float(rate)
                    tester.speak(utterance)
                }
            } footer: {
                Text("More and better voices: iPhone Settings › Accessibility › Spoken Content › Voices.")
            }
        }
        .navigationTitle("Narrator")
    }
}
