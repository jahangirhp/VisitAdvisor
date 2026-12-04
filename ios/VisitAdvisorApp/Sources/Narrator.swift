import UIKit
import MediaPlayer
import Combine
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
    static let engineKey = "narrator.engine"          // "natural" | "system"
    static let naturalVoiceKey = "narrator.naturalVoice"
    static let interactiveKey = "narrator.interactive"

    /// The on-device AI voice is used for English when chosen and on the phone.
    static var useNaturalVoice: Bool {
        (UserDefaults.standard.string(forKey: engineKey) ?? defaultEngine) == "natural" && language.hasPrefix("en")
    }
    /// The AI voice (Phonon, built into the app) by default.
    static var defaultEngine: String { PhononVoice.isAvailable ? "natural" : "system" }
    static let defaultNaturalVoice = PhononVoices.defaultID
    /// The chosen Phonon voice (an older Kokoro choice counts as the default).
    static var naturalVoice: String {
        let stored = UserDefaults.standard.string(forKey: naturalVoiceKey) ?? ""
        return PhononVoices.isPhonon(stored) && PhononVoices.names.contains(PhononVoices.name(stored)) ? stored : defaultNaturalVoice
    }

    static var mode: NarratorMode { NarratorMode(rawValue: UserDefaults.standard.string(forKey: modeKey) ?? "") ?? .ask }
    static var chime: Bool { UserDefaults.standard.object(forKey: chimeKey) as? Bool ?? true }
    static var voiceAnswer: Bool { UserDefaults.standard.object(forKey: voiceAnswerKey) as? Bool ?? true }
    /// Visitors may ask questions; answered offline from approved texts.
    static var interactive: Bool { UserDefaults.standard.bool(forKey: interactiveKey) && voiceAnswer }
    static var rate: Float {
        (UserDefaults.standard.object(forKey: rateKey) as? Double).map(Float.init) ?? AVSpeechUtteranceDefaultSpeechRate
    }
    static var language: String {
        let stored = UserDefaults.standard.string(forKey: languageKey) ?? defaultLanguage
        // Only the guide's languages; older settings may hold another one.
        return GuidePhrases.languages.contains { $0.id == stored }
            ? stored : (GuidePhrases.languages.first { $0.id.prefix(2) == stored.prefix(2) }?.id ?? defaultLanguage)
    }
    static var voice: AVSpeechSynthesisVoice? {
        if let id = UserDefaults.standard.string(forKey: voiceKey), !id.isEmpty,
           let voice = AVSpeechSynthesisVoice(identifier: id) { return voice }
        return bestVoice(for: language)
    }

    /// The most natural installed voice for a language: Premium, then
    /// Enhanced, then the default compact voice. Cached; the list is slow.
    private static var bestVoiceCache: [String: AVSpeechSynthesisVoice] = [:]
    static func bestVoice(for language: String) -> AVSpeechSynthesisVoice? {
        if let cached = bestVoiceCache[language] { return cached }
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language == language || $0.language.hasPrefix(language.prefix(2) + "-") && language.count == 2
        }
        let exact = candidates.filter { $0.language == language }
        let best = (exact.isEmpty ? candidates : exact).max { $0.quality.rawValue < $1.quality.rawValue }
            ?? AVSpeechSynthesisVoice(language: language)
        if let best { bestVoiceCache[language] = best }
        return best
    }

    /// Cheap on purpose (no voice lookup): it is evaluated whenever a view
    /// using it is created, including at launch.
    /// English unless the visitor picks Dutch, German or French.
    static let defaultLanguage = "en-US"
    /// "en", "nl", "de" or "fr"; any other stored language counts as English.
    static var languageCode: String {
        let code = String(language.prefix(2))
        return ["nl", "de", "fr"].contains(code) ? code : "en"
    }
}

/// Announces recognised exhibits; voice-first.
///
/// Detection → short chime (on the glasses when they are the audio output) →
/// "This is <name> by <creator>." and the ~5-second intro → a spoken menu of
/// the topics this object has ("one, History; two, Fun facts; three, Story.
/// Which one?"), answered by number or name (asked once more after 8 s of
/// silence) → that topic → the remaining topics are offered again. "Tell automatically" mode tells everything
/// without asking. "Repeat" replays the last part, as often as asked.
/// `say(_:)` speaks short status messages (ready, problems, not sure).
@MainActor
final class Narrator: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    enum Phase: Equatable { case idle, asking(String), telling(String), speaking }

    @Published private(set) var phase: Phase = .idle
    /// When the visitor paused the guide by voice: no announcements until resumed.
    @Published var guidePaused = false
    /// The current story/question is paused mid-sentence (lock screen,
    /// glasses tap or on-screen Pause) and continues where it stopped.
    @Published private(set) var isPaused = false
    /// Interactive mode: the on-device AI is working on an answer.
    @Published private(set) var thinking = false
    @Published private(set) var lastQuestion: String?
    /// The venue's approved texts for answering questions (interactive mode).
    var knowledge: VenueKnowledge?

    private let synthesizer = AVSpeechSynthesizer()
    private var speechDone: CheckedContinuation<Void, Never>?
    private var chimePlayer: AVAudioPlayer?
    private var lastAnnounced: [String: Date] = [:]
    @Published private(set) var current: ExhibitContent?
    private var flow: Task<Void, Never>?
    private var lastSpoken = ""
    private var lastSegment: Segment?
    /// An object that came into view while another was being told; it is
    /// announced when the current part ends.
    private var waitingNext: ExhibitContent?
    /// Topics heard per exhibit (offered again only when all were heard).
    private var heard: [String: Set<String>] = [:]
    /// The options of the spoken menu that is open (numbered from 1).
    @Published private(set) var menu: [ExhibitContent.Topic] = [] {
        didSet { VoiceCommand.menuLabels = menu.map(\.label) }
    }
    private let naturalPlayer = NaturalSpeechPlayer()
    /// Audio for the whole visit is managed by `VisitAudio` while voice
    /// commands run; otherwise the narrator activates playback itself.
    var voiceSessionActive = false

    /// Only guards against the same detection arriving twice: an object seen
    /// again after looking away is always told again (the recognition side
    /// waits until it was really out of view, see `RecognitionViewModel`).
    static let repeatAfter: TimeInterval = 3

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    var isBusy: Bool { phase != .idle }

    // MARK: Events

    func exhibitRecognised(_ exhibit: ExhibitContent) {
        let previous = current
        current = exhibit
        let mode = NarratorSettings.mode
        guard mode != .off, !guidePaused else { return }
        if let last = lastAnnounced[exhibit.id], Date().timeIntervalSince(last) < Self.repeatAfter { return }
        if isBusy {
            switch phase {
            case .telling(let id):
                // A story is never cut off: the object now in view is named
                // when the current part ends ("Now you are looking at …").
                // Looking back at the object being told cancels that.
                waitingNext = id == exhibit.id ? nil : exhibit
                return
            case .asking, .speaking:
                // Waiting for an answer to another object's menu, or a short
                // status line: the visitor has moved on, so tell the new one.
                guard !isPaused, previous?.id != exhibit.id else { return }
                stop()
            case .idle:
                break
            }
        }
        lastAnnounced[exhibit.id] = Date()
        flow = Task { [weak self] in
            guard let self else { return }
            await self.chime()
            await self.introduce(exhibit, tellAll: mode == .automatic)
        }
    }

    /// The recognised-exhibit flow (chime, intro, menu or everything) without
    /// the "already announced" wait; the admin app's guide test uses it.
    func present(_ exhibit: ExhibitContent) {
        current = exhibit
        stop()
        let tellAll = NarratorSettings.mode == .automatic
        run { narrator in
            await narrator.chime()
            await narrator.introduce(exhibit, tellAll: tellAll)
        }
    }

    /// Short status message; never interrupts a story or a question.
    func say(_ text: String, chime: Bool = false) {
        guard !isBusy else { return }
        flow = Task { [weak self] in
            guard let self else { return }
            if chime { await self.chime() }
            self.phase = .speaking
            await self.speak(text)
            if self.phase == .speaking { self.phase = .idle; self.release() }
        }
    }

    /// Visitor commands (voice or on-screen).
    func handle(_ command: VoiceCommand, alsoInView: [ExhibitContent]) {
        switch command {
        case .choice(let number):
            if case .asking = phase, let exhibit = current, menu.indices.contains(number - 1) {
                choose(menu[number - 1], of: exhibit)
            }
        case .yes:
            if case .asking = phase, let exhibit = current {
                // One option: yes plays it; several: say the choices again.
                if menu.count == 1 { choose(menu[0], of: exhibit) } else { reopenMenu(exhibit) }
            } else if phase == .idle, let exhibit = current {
                reopenMenu(exhibit)
            }
        case .no:
            if case .asking = phase { stop(); say(GuidePhrases.current.okay) }
        case .stop:
            stop()
        case .repeatLast:
            repeatLast()
        case .more:
            guard let exhibit = current else { return say(GuidePhrases.current.noExhibit) }
            reopenMenu(exhibit)
        case .whatIsThis:
            stop()
            guard let exhibit = current else { return say(GuidePhrases.current.noExhibitHold) }
            run { await $0.introduce(exhibit, tellAll: false) }
        case .whatElse:
            stop()
            let names = alsoInView.map(\.name)
            let phrases = GuidePhrases.current
            say(names.isEmpty ? phrases.noOthers
                : phrases.alsoHere(ListFormatter.localizedString(byJoining: names)))
        case .pauseGuide:
            stop()
            guidePaused = true
            say(GuidePhrases.current.paused)
        case .resumeGuide:
            // "Continue" with a single offered topic means: yes.
            if !guidePaused, case .asking = phase, let exhibit = current, menu.count == 1 {
                return choose(menu[0], of: exhibit)
            }
            guidePaused = false
            stop()
            say(GuidePhrases.current.guideOn)
        case .help:
            stop()
            say(VoiceCommand.helpText)
        }
    }

    /// Interactive mode: whether a spoken question would be heard now (not
    /// while the guide itself is talking).
    var acceptsQuestions: Bool {
        guard NarratorSettings.interactive, knowledge != nil, !guidePaused, !isPaused else { return false }
        switch phase {
        case .idle, .asking: return true
        case .telling, .speaking: return false
        }
    }

    /// Answers from the approved offline texts, then offers the menu again.
    func answer(_ question: String) {
        guard acceptsQuestions, let knowledge else { return }
        let exhibit = current
        stop()
        run { narrator in
            narrator.phase = exhibit.map { .telling($0.id) } ?? .speaking
            narrator.thinking = true
            let reply = await QuestionAnswering.answer(question, about: exhibit, knowledge: knowledge)
            narrator.thinking = false
            guard !Task.isCancelled else { return }
            narrator.lastQuestion = question
            await narrator.speak(reply)
            guard !Task.isCancelled else { return }
            if let exhibit {
                let options = narrator.remaining(of: exhibit)
                if options.isEmpty {
                    narrator.phase = .asking(exhibit.id)  // still listening for another question
                    try? await Task.sleep(for: .seconds(8))
                    if !Task.isCancelled, narrator.phase == .asking(exhibit.id) { narrator.phase = .idle; narrator.release() }
                } else {
                    await narrator.ask(exhibit, options: options, again: true)
                }
            } else {
                narrator.phase = .idle
                narrator.release()
            }
        }
    }

    /// On-screen menu button.
    func select(_ topic: ExhibitContent.Topic) {
        if let exhibit = current { choose(topic, of: exhibit) }
    }

    /// "Tell the story" button (any mode): the intro and every topic.
    func tellNow(_ exhibit: ExhibitContent) {
        current = exhibit
        stop()
        run { await $0.introduce(exhibit, tellAll: true) }
    }

    /// Pauses speech where it is (no new announcements meanwhile: still busy).
    func pause() {
        guard isBusy, !isPaused else { return }
        if synthesizer.isSpeaking { synthesizer.pauseSpeaking(at: .word) }
        naturalPlayer.pause()
        isPaused = true
    }

    func resume() {
        guard isPaused else { return }
        isPaused = false
        if synthesizer.isPaused { synthesizer.continueSpeaking() }
        naturalPlayer.resume()
    }

    /// Lock screen / headphone / glasses-tap play: continue a paused story,
    /// otherwise continue with the exhibit in view.
    func play() {
        if isPaused { resume() } else if !isBusy, let exhibit = current { reopenMenu(exhibit) }
    }

    func togglePlayPause() {
        if isPaused || !isBusy { play() } else { pause() }
    }

    func stop() {
        isPaused = false
        waitingNext = nil
        menu = []
        flow?.cancel()
        flow = nil
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        naturalPlayer.stop()
        finishSpeech()
        phase = .idle
        release()
    }

    // MARK: Flow

    /// One part of an exhibit's narration; "repeat" replays the last one.
    private struct Segment {
        enum Kind: Equatable { case opening, topic(String) }
        let exhibit: ExhibitContent
        let kind: Kind
        let text: String
    }

    private func run(_ body: @escaping @MainActor (Narrator) async -> Void) {
        flow = Task { [weak self] in if let self { await body(self) } }
    }

    /// What can be chosen for an exhibit: its approved topics, or (package
    /// prepared before topics existed) its description.
    private func topics(of exhibit: ExhibitContent) -> [ExhibitContent.Topic] {
        if !exhibit.topics.isEmpty { return exhibit.topics }
        if let description = exhibit.description, !description.isEmpty {
            return [ExhibitContent.Topic(key: "description", label: "description", text: description)]
        }
        return []
    }

    /// Topics not heard yet (all again once everything was heard).
    private func remaining(of exhibit: ExhibitContent) -> [ExhibitContent.Topic] {
        let all = topics(of: exhibit)
        let left = all.filter { !(heard[exhibit.id] ?? []).contains($0.key) }
        return left
    }

    /// "This is <name> by <creator>." + intro, then the menu (or every topic).
    private func introduce(_ exhibit: ExhibitContent, tellAll: Bool, turnedTo: Bool = false) async {
        guard !Task.isCancelled else { return }
        phase = .telling(exhibit.id)
        let creator = exhibit.creator.flatMap { $0.isEmpty ? nil : $0 }
        let phrases = GuidePhrases.forLanguage(exhibit.textLanguage)
        var text = turnedTo ? phrases.nowLooking(exhibit.name, creator) : phrases.thisIs(exhibit.name, creator)
        if let intro = exhibit.intro, !intro.isEmpty { text += " " + intro }
        await speakSegment(Segment(exhibit: exhibit, kind: .opening, text: text))
        guard !Task.isCancelled else { return }
        if tellAll {
            for topic in topics(of: exhibit) {
                guard !Task.isCancelled else { return }
                if await turnToWaiting(from: exhibit) { return }
                await tell(topic, of: exhibit)
            }
            if await turnToWaiting(from: exhibit) { return }
            if !Task.isCancelled, phase == .telling(exhibit.id) { phase = .idle; release() }
        } else {
            await ask(exhibit, options: remaining(of: exhibit), again: false)
        }
    }

    /// After a part ends: if the visitor turned to another object meanwhile,
    /// name that one ("Now you are looking at …") instead of going on.
    private func turnToWaiting(from exhibit: ExhibitContent) async -> Bool {
        guard !Task.isCancelled, let next = waitingNext else { return false }
        waitingNext = nil
        guard next.id != exhibit.id else { return false }
        menu = []
        current = next
        lastAnnounced[next.id] = Date()
        await introduce(next, tellAll: NarratorSettings.mode == .automatic, turnedTo: true)
        return true
    }

    private func reopenMenu(_ exhibit: ExhibitContent) {
        stop()
        var options = remaining(of: exhibit)
        if options.isEmpty { heard[exhibit.id] = []; options = topics(of: exhibit) }
        guard !options.isEmpty else {
            return say(GuidePhrases.forLanguage(exhibit.textLanguage).thatsAll(exhibit.name))
        }
        run { await $0.ask(exhibit, options: options, again: false) }
    }

    /// The spoken menu: "one, History; two, Fun facts. Which one?"
    private func ask(_ exhibit: ExhibitContent, options: [ExhibitContent.Topic], again: Bool) async {
        guard !Task.isCancelled else { return }
        if await turnToWaiting(from: exhibit) { return }
        guard !options.isEmpty else {
            if again {
                await speak(GuidePhrases.forLanguage(exhibit.textLanguage).everything(exhibit.name),
                            language: exhibit.textLanguage)
            }
            if !Task.isCancelled { phase = .idle; release() }
            return
        }
        menu = options
        phase = .asking(exhibit.id)
        await speak(Self.menuText(options, again: again, language: exhibit.textLanguage),
                    language: exhibit.textLanguage)
        // The answer arrives as a voice command. No answer: the menu is asked
        // once more, then it closes ("tell me more" opens it again).
        guard await waitForAnswer(exhibit, seconds: Self.menuRepeatAfter) else { return }
        await speak(Self.menuText(options, again: again, language: exhibit.textLanguage),
                    language: exhibit.textLanguage)
        guard await waitForAnswer(exhibit, seconds: Self.menuOpenFor) else { return }
        phase = .idle
        menu = []
        release()
    }

    /// Seconds of silence before the menu is asked a second (last) time.
    static let menuRepeatAfter = 8
    /// How long the menu stays open after that.
    static let menuOpenFor = 12

    /// Waits for an answer to the menu; true when none came. Time on pause
    /// (lock screen, glasses tap) does not count.
    private func waitForAnswer(_ exhibit: ExhibitContent, seconds: Int) async -> Bool {
        var waited = 0
        while waited < seconds * 4 {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, phase == .asking(exhibit.id) else { return false }
            if !isPaused { waited += 1 }
        }
        return true
    }

    static func menuText(_ options: [ExhibitContent.Topic], again: Bool, language: String = "en") -> String {
        let phrases = GuidePhrases.forLanguage(language)
        if options.count == 1 { return phrases.wouldYouLike(options[0].label, again) }
        let numbers = phrases.numbers
        let list = options.prefix(numbers.count).enumerated()
            .map { "\(numbers[$0.offset]), \($0.element.label)." }
            .joined(separator: " ")
        return (again ? phrases.somethingElse : phrases.youCanHear) + list + " " + phrases.whichOne
    }

    private func choose(_ topic: ExhibitContent.Topic, of exhibit: ExhibitContent) {
        stop()
        run { narrator in
            await narrator.tell(topic, of: exhibit)
            guard !Task.isCancelled else { return }
            await narrator.ask(exhibit, options: narrator.remaining(of: exhibit), again: true)
        }
    }

    private func tell(_ topic: ExhibitContent.Topic, of exhibit: ExhibitContent) async {
        guard !Task.isCancelled else { return }
        menu = []
        phase = .telling(exhibit.id)
        heard[exhibit.id, default: []].insert(topic.key)
        await speakSegment(Segment(exhibit: exhibit, kind: .topic(topic.key), text: topic.text))
    }

    /// Replays the last part (as often as asked), then offers the menu again.
    private func repeatLast() {
        guard let segment = lastSegment else {
            guard !lastSpoken.isEmpty else { return say(GuidePhrases.current.nothingYet) }
            let text = lastSpoken
            stop()
            return say(text)
        }
        stop()
        current = segment.exhibit
        run { narrator in
            narrator.phase = .telling(segment.exhibit.id)
            await narrator.speakSegment(segment)
            guard !Task.isCancelled else { return }
            await narrator.ask(segment.exhibit, options: narrator.remaining(of: segment.exhibit),
                               again: segment.kind != .opening)
        }
    }

    private func speakSegment(_ segment: Segment) async {
        lastSegment = segment
        await speak(segment.text, language: segment.exhibit.textLanguage)
    }

    // MARK: Audio

    /// Session changes can block for a while: done off the main thread.
    private func prepareAudio() async {
        guard !voiceSessionActive else { return }
        await Task.detached(priority: .userInitiated) {
            let session = AVAudioSession.sharedInstance()
            // Not mixable: only the "now playing" app gets lock-screen controls.
            try? session.setCategory(.playback, mode: .spokenAudio)
            try? session.setActive(true)
        }.value
    }

    private func release() {
        if !voiceSessionActive { VisitAudio.deactivate() }
    }

    private func chime() async {
        guard NarratorSettings.chime else { return }
        await prepareAudio()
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

    /// Speaks in `language` ("en", "nl", …): the chosen voice for the guide's
    /// language, else the best installed voice for that language (an object
    /// without a translation is told in English).
    private func speak(_ raw: String, language: String? = nil) async {
        guard !Task.isCancelled else { return }
        let text = SpeechText.clean(raw)
        await prepareAudio()
        lastSpoken = text
        let code = language ?? NarratorSettings.languageCode
        if code == "en", NarratorSettings.useNaturalVoice, AIVoice.isReady(NarratorSettings.naturalVoice) {
            do {
                try await naturalPlayer.speak(text, voice: NarratorSettings.naturalVoice)
                return
            } catch is CancellationError {
                return
            } catch {
                // Fall through to the iPhone voice.
            }
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = code == NarratorSettings.languageCode
            ? NarratorSettings.voice : NarratorSettings.bestVoice(for: GuidePhrases.bcp47(code))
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
}

// MARK: - Settings screen

struct NarratorSettingsView: View {
    @AppStorage(NarratorSettings.modeKey) private var mode: NarratorMode = .ask
    @AppStorage(NarratorSettings.chimeKey) private var chime = true
    @AppStorage(NarratorSettings.voiceAnswerKey) private var voiceAnswer = true
    @AppStorage(NarratorSettings.interactiveKey) private var interactive = false
    @AppStorage(NarratorSettings.languageKey) private var language = NarratorSettings.defaultLanguage
    @AppStorage(NarratorSettings.voiceKey) private var voiceID = ""
    @AppStorage(NarratorSettings.rateKey) private var rate: Double = Double(AVSpeechUtteranceDefaultSpeechRate)
    @State private var tester: AVSpeechSynthesizer?  // created on "Test voice" only

    @State private var allVoices: [AVSpeechSynthesisVoice] = []
    @AppStorage(NarratorSettings.engineKey) private var engine = NarratorSettings.defaultEngine
    @AppStorage(NarratorSettings.naturalVoiceKey) private var naturalVoiceID = NarratorSettings.defaultNaturalVoice
    @State private var naturalTester: NaturalSpeechPlayer?
    @State private var sampleTask: Task<Void, Never>?
    @State private var migrating = false

    private var languages: [String] {
        Array(Set(allVoices.map(\.language) + [language])).sorted {
            (Locale.current.localizedString(forIdentifier: $0) ?? $0) < (Locale.current.localizedString(forIdentifier: $1) ?? $1)
        }
    }

    private var voices: [AVSpeechSynthesisVoice] {
        allVoices.filter { $0.language == language }
            .sorted { ($0.quality.rawValue, $0.name) > ($1.quality.rawValue, $1.name) }
    }

    var body: some View {
        Form {
            Section {
                Picker("When an object is recognised", selection: $mode) {
                    ForEach(NarratorMode.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Play a sound", isOn: $chime)
                Toggle("Voice commands", isOn: $voiceAnswer)
            } footer: {
                Text(mode == .ask
                     ? "Names the object and offers its topics."
                     : mode == .automatic
                     ? "Tells everything about the object without asking."
                     : "Objects are shown on screen only.")
            }
            Section {
                Toggle("Interactive mode", isOn: $interactive)
                    .disabled(!voiceAnswer)
            } header: {
                Text("Questions")
            } footer: {
                Text(!voiceAnswer ? "Needs voice commands."
                     : "Ask things like “Who made this?”")
            }
            Section {
                Picker("Guide language", selection: $language) {
                    ForEach(GuidePhrases.languages, id: \.id) { Text($0.name).tag($0.id) }
                }
                .onChange(of: language) { voiceID = ""; playSample() }
                .onAppear {
                    // Older versions stored any voice language; keep the guide's four.
                    if !GuidePhrases.languages.contains(where: { $0.id == language }) { language = NarratorSettings.language }
                    // Replaces an old Kokoro choice (no sample for that).
                    if naturalVoiceID != NarratorSettings.naturalVoice { migrating = true; naturalVoiceID = NarratorSettings.naturalVoice }
                }
                if language.hasPrefix("en") {
                    Picker("Voice type", selection: $engine) {
                        Text("Natural AI voice").tag("natural")
                        Text("iPhone voice").tag("system")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: engine) { playSample() }
                }
                if usesAI {
                    Picker("Voice", selection: $naturalVoiceID) {
                        ForEach(PhononVoices.all, id: \.id) { Text($0.label).tag($0.id) }
                    }
                    .onChange(of: naturalVoiceID) { if migrating { migrating = false } else { playSample() } }
                    PhononVoiceStatusView()
                } else {
                    Picker("Voice", selection: $voiceID) {
                        Text("Best available").tag("")
                        ForEach(voices, id: \.identifier) { voice in
                            Text(voice.quality == .premium ? "\(voice.name) (Premium)" : voice.quality == .enhanced ? "\(voice.name) (Enhanced)" : voice.name).tag(voice.identifier)
                        }
                    }
                    .onChange(of: voiceID) { playSample() }
                    VStack(alignment: .leading) {
                        Text("Speed")
                        Slider(value: $rate, in: Double(AVSpeechUtteranceMinimumSpeechRate)...Double(AVSpeechUtteranceMaximumSpeechRate) * 0.75,
                               onEditingChanged: { editing in if !editing { playSample() } })
                    }
                }
                Button { playSample() } label: { Label("Play a sample", systemImage: "play.circle") }
            } header: {
                Text("Voice")
            } footer: {
                if usesAI {
                    Text("Works offline.")
                } else if !allVoices.isEmpty, !voices.contains(where: { $0.quality == .premium }) {
                    Text("Tip: download a Premium voice in iPhone Settings › Accessibility › Spoken Content.")
                } else {
                    Text("“Best available” picks the most natural voice.")
                }
            }
        }
        .navigationTitle("Narrator")
        .task {
            // Loading the voice list can be slow; do it off the main thread.
            allVoices = await Task.detached { AVSpeechSynthesisVoice.speechVoices() }.value
        }
        .onDisappear { stopSample() }
    }

    /// The natural AI voice is offered for English when it is built in.
    private var usesAI: Bool {
        engine == "natural" && language.hasPrefix("en") && AIVoice.isAvailable(naturalVoiceID)
    }

    /// Says a short sentence in the chosen voice (stopping any earlier sample).
    private func playSample() {
        stopSample()
        if usesAI {
            let voice = naturalVoiceID
            let player = naturalTester ?? NaturalSpeechPlayer()
            naturalTester = player
            sampleTask = Task {
                await AIVoice.prepare(voice)
                guard !Task.isCancelled else { return }
                try? await player.speak(GuidePhrases.english.testVoice, voice: voice)
            }
            return
        }
        let synthesizer = tester ?? AVSpeechSynthesizer()
        tester = synthesizer
        let utterance = AVSpeechUtterance(string: GuidePhrases.forLanguage(String(language.prefix(2))).testVoice)
        utterance.voice = voiceID.isEmpty ? NarratorSettings.bestVoice(for: language) : AVSpeechSynthesisVoice(identifier: voiceID)
        utterance.rate = Float(rate)
        synthesizer.speak(utterance)
    }

    private func stopSample() {
        sampleTask?.cancel()
        sampleTask = nil
        naturalTester?.stop()
        tester?.stopSpeaking(at: .immediate)
    }
}

// MARK: - Lock screen player

/// The guide on the lock screen, Control Center and Dynamic Island, like a
/// music player: what it is saying (exhibit, venue) with Play/Pause and Stop.
/// The same commands come from headphones and, over Bluetooth, from a tap on
/// the glasses.
@MainActor
final class NowPlaying {
    private weak var narrator: Narrator?
    private let venueName: String
    private var subscriptions: Set<AnyCancellable> = []
    private var targets: [(MPRemoteCommand, Any)] = []

    init(narrator: Narrator, venueName: String) {
        self.narrator = narrator
        self.venueName = venueName
        let center = MPRemoteCommandCenter.shared()
        add(center.playCommand) { $0.play() }
        add(center.pauseCommand) { $0.pause() }
        add(center.togglePlayPauseCommand) { $0.togglePlayPause() }
        add(center.stopCommand) { $0.stop() }
        for unused in [center.nextTrackCommand, center.previousTrackCommand,
                       center.skipForwardCommand, center.skipBackwardCommand,
                       center.changePlaybackPositionCommand] {
            unused.isEnabled = false
        }
        Publishers.CombineLatest4(narrator.$phase, narrator.$isPaused, narrator.$current, narrator.$guidePaused)
            .receive(on: RunLoop.main)
            .sink { [weak self] phase, paused, current, guidePaused in
                self?.update(phase: phase, paused: paused, exhibit: current, guidePaused: guidePaused)
            }
            .store(in: &subscriptions)
    }

    func close() {
        for (command, target) in targets { command.removeTarget(target) }
        targets = []
        subscriptions = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }

    private func add(_ command: MPRemoteCommand, _ action: @escaping @MainActor (Narrator) -> Void) {
        command.isEnabled = true
        // Remote commands are delivered on the main thread.
        let target = command.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let narrator = self?.narrator else { return MPRemoteCommandHandlerStatus.noActionableNowPlayingItem }
                action(narrator)
                return .success
            }
        }
        targets.append((command, target))
    }

    private func update(phase: Narrator.Phase, paused: Bool, exhibit: ExhibitContent?, guidePaused: Bool) {
        let title: String
        let detail: String
        var playing = false
        switch phase {
        case .telling:
            title = exhibit?.name ?? "Exhibit story"
            detail = paused ? "Paused" : "Telling the story"
            playing = !paused
        case .asking:
            title = exhibit?.name ?? "Exhibit"
            let options = narrator?.menu.map(\.label) ?? []
            detail = paused ? "Paused"
                : options.count > 1 ? "Say a number: " + options.enumerated().map { "\($0.offset + 1) \($0.element)" }.joined(separator: " · ")
                : "Say yes or no"
            playing = !paused
        case .speaking:
            title = "VisitAdvisor guide"
            detail = paused ? "Paused" : "Speaking"
            playing = !paused
        case .idle:
            title = guidePaused ? "Guide paused" : (exhibit?.name ?? "Guide on")
            detail = guidePaused ? "Say “resume guide” to continue"
                : exhibit == nil ? "Look at an exhibit" : "Press play to hear its story"
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: detail,
            MPMediaItemPropertyAlbumTitle: venueName,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let icon = Self.artwork { info[MPMediaItemPropertyArtwork] = icon }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
    }

    /// A simple drawn badge (no image assets needed).
    private static let artwork: MPMediaItemArtwork? = {
        let size = CGSize(width: 300, height: 300)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let symbol = UIImage(systemName: "building.columns.fill",
                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 140, weight: .regular))?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
            symbol?.draw(in: CGRect(x: 70, y: 75, width: 160, height: 150))
        }
        return MPMediaItemArtwork(boundsSize: size) { _ in image }
    }()
}

// MARK: - Guide languages

/// What the guide says in each language. English is the default; Dutch,
/// German and French are used when chosen in Settings. An object without an
/// approved translation is told in English (with an English voice).
struct GuidePhrases {
    let code: String
    let numbers: [String]
    let thisIs: (String, String?) -> String
    let nowLooking: (String, String?) -> String
    let youCanHear: String
    let somethingElse: String
    let whichOne: String
    let wouldYouLike: (String, Bool) -> String
    let thatsAll: (String) -> String
    let everything: (String) -> String
    let okay: String
    let noExhibit: String
    let noExhibitHold: String
    let noOthers: String
    let alsoHere: (String) -> String
    let paused: String
    let guideOn: String
    let nothingYet: String
    let testVoice: String
    let help: String
    let questionsHint: String

    static let languages: [(id: String, name: String)] = [
        ("en-US", "English"), ("nl-NL", "Nederlands"), ("de-DE", "Deutsch"), ("fr-FR", "Français"),
    ]

    static func bcp47(_ code: String) -> String {
        languages.first { $0.id.hasPrefix(code) }?.id ?? "en-US"
    }

    static var current: GuidePhrases { forLanguage(NarratorSettings.languageCode) }

    static func forLanguage(_ code: String) -> GuidePhrases {
        switch code {
        case "nl": dutch
        case "de": german
        case "fr": french
        default: english
        }
    }

    static let english = GuidePhrases(
        code: "en", numbers: ["One", "Two", "Three", "Four", "Five", "Six"],
        thisIs: { name, creator in "This is \(name)" + (creator.map { " by \($0)" } ?? "") + "." },
        nowLooking: { name, creator in "Now you are looking at \(name)" + (creator.map { " by \($0)" } ?? "") + "." },
        youCanHear: "You can hear about: ", somethingElse: "Would you like to hear something else? ",
        whichOne: "Which one?",
        wouldYouLike: { label, again in again ? "Would you also like to hear the \(label.lowercased())?" : "Would you like to hear the \(label.lowercased())?" },
        thatsAll: { "That's all I know about \($0)." }, everything: { "That's everything about \($0)." },
        okay: "Okay.", noExhibit: "I don't see an exhibit yet.",
        noExhibitHold: "I don't see an exhibit yet. Look straight at one and hold still for a moment.",
        noOthers: "I don't see any other exhibits right now.", alsoHere: { "Also here: \($0)." },
        paused: "Guide paused. Say resume guide to continue.", guideOn: "Guide on. Look at an exhibit.",
        nothingYet: "I haven't said anything yet.", testVoice: "This is how your museum guide will sound.",
        help: "When I offer topics, say a number or the topic name. You can also say: what is this, yes, no, stop, repeat, tell me more, what else is here, pause guide, or resume guide.",
        questionsHint: "You can ask me questions about what you see. ")

    static let dutch = GuidePhrases(
        code: "nl", numbers: ["Eén", "Twee", "Drie", "Vier", "Vijf", "Zes"],
        thisIs: { name, creator in "Dit is \(name)" + (creator.map { " van \($0)" } ?? "") + "." },
        nowLooking: { name, creator in "Nu kijk je naar \(name)" + (creator.map { " van \($0)" } ?? "") + "." },
        youCanHear: "Je kunt luisteren naar: ", somethingElse: "Wil je nog iets anders horen? ",
        whichOne: "Welke wil je?",
        wouldYouLike: { label, again in again ? "Wil je ook \(label.lowercased()) horen?" : "Wil je \(label.lowercased()) horen?" },
        thatsAll: { "Meer weet ik niet over \($0)." }, everything: { "Dat was alles over \($0)." },
        okay: "Oké.", noExhibit: "Ik zie nog geen kunstwerk.",
        noExhibitHold: "Ik zie nog geen kunstwerk. Kijk er recht naar en houd even stil.",
        noOthers: "Ik zie nu geen andere kunstwerken.", alsoHere: { "Hier ook: \($0)." },
        paused: "Gids gepauzeerd. Zeg ga verder om door te gaan.", guideOn: "Gids staat aan. Kijk naar een kunstwerk.",
        nothingYet: "Ik heb nog niets gezegd.", testVoice: "Zo klinkt je museumgids.",
        help: "Als ik onderwerpen noem, zeg dan een nummer of de naam. Je kunt ook zeggen: wat is dit, ja, nee, stop, herhaal, vertel meer, wat nog meer, pauze of ga verder.",
        questionsHint: "Je kunt me vragen stellen over wat je ziet. ")

    static let german = GuidePhrases(
        code: "de", numbers: ["Eins", "Zwei", "Drei", "Vier", "Fünf", "Sechs"],
        thisIs: { name, creator in "Das ist \(name)" + (creator.map { " von \($0)" } ?? "") + "." },
        nowLooking: { name, creator in "Jetzt sehen Sie \(name)" + (creator.map { " von \($0)" } ?? "") + "." },
        youCanHear: "Sie können hören: ", somethingElse: "Möchten Sie noch etwas anderes hören? ",
        whichOne: "Was möchten Sie hören?",
        wouldYouLike: { label, again in again ? "Möchten Sie auch \(label) hören?" : "Möchten Sie \(label) hören?" },
        thatsAll: { "Mehr weiß ich nicht über \($0)." }, everything: { "Das war alles über \($0)." },
        okay: "Gut.", noExhibit: "Ich sehe noch kein Ausstellungsstück.",
        noExhibitHold: "Ich sehe noch kein Ausstellungsstück. Schauen Sie direkt darauf und halten Sie kurz still.",
        noOthers: "Ich sehe gerade keine anderen Ausstellungsstücke.", alsoHere: { "Hier ist auch: \($0)." },
        paused: "Führung pausiert. Sagen Sie weiter, um fortzufahren.", guideOn: "Führung läuft. Schauen Sie auf ein Ausstellungsstück.",
        nothingYet: "Ich habe noch nichts gesagt.", testVoice: "So klingt Ihr Museumsführer.",
        help: "Wenn ich Themen anbiete, sagen Sie eine Nummer oder den Namen. Sie können auch sagen: was ist das, ja, nein, stopp, wiederholen, mehr, was noch, Pause oder weiter.",
        questionsHint: "Sie können mir Fragen zu dem stellen, was Sie sehen. ")

    static let french = GuidePhrases(
        code: "fr", numbers: ["Un", "Deux", "Trois", "Quatre", "Cinq", "Six"],
        thisIs: { name, creator in "Voici \(name)" + (creator.map { ", de \($0)" } ?? "") + "." },
        nowLooking: { name, creator in "Vous regardez maintenant \(name)" + (creator.map { ", de \($0)" } ?? "") + "." },
        youCanHear: "Vous pouvez écouter : ", somethingElse: "Voulez-vous écouter autre chose ? ",
        whichOne: "Lequel choisissez-vous ?",
        wouldYouLike: { label, again in again ? "Voulez-vous aussi écouter : \(label.lowercased()) ?" : "Voulez-vous écouter : \(label.lowercased()) ?" },
        thatsAll: { "C'est tout ce que je sais sur \($0)." }, everything: { "C'est tout pour \($0)." },
        okay: "D'accord.", noExhibit: "Je ne vois pas encore d'œuvre.",
        noExhibitHold: "Je ne vois pas encore d'œuvre. Regardez-en une bien en face et restez immobile un instant.",
        noOthers: "Je ne vois pas d'autres œuvres pour le moment.", alsoHere: { "Il y a aussi : \($0)." },
        paused: "Guide en pause. Dites reprendre pour continuer.", guideOn: "Guide activé. Regardez une œuvre.",
        nothingYet: "Je n'ai encore rien dit.", testVoice: "Voici la voix de votre guide de musée.",
        help: "Quand je propose des sujets, dites un numéro ou le nom du sujet. Vous pouvez aussi dire : qu'est-ce que c'est, oui, non, stop, répète, plus, quoi d'autre, pause ou reprendre.",
        questionsHint: "Vous pouvez me poser des questions sur ce que vous voyez. ")
}
