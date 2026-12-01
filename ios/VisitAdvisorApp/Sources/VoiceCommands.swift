import AVFoundation
import Foundation
import Speech

/// Spoken commands understood during a visit.
enum VoiceCommand: Equatable {
    case yes, no, stop, repeatLast, more, whatIsThis, whatElse, pauseGuide, resumeGuide, help
    /// A spoken menu choice, 1-based ("two", "number two", "fun facts").
    case choice(Int)

    /// The topics of the spoken menu that is open now (set by the narrator),
    /// so their names can be said instead of a number.
    nonisolated(unsafe) static var menuLabels: [String] = []

    static let englishNumbers: [(Int, [String])] = [
        (1, ["one", "1", "first", "won"]), (2, ["two", "2", "second", "to", "too"]),
        (3, ["three", "3", "third", "tree"]), (4, ["four", "4", "fourth", "for"]),
        (5, ["five", "5", "fifth"]), (6, ["six", "6", "sixth"]),
    ]
    static let otherNumbers: [String: [(Int, [String])]] = [
        "nl": [(1, ["een", "één", "eerste"]), (2, ["twee", "tweede"]), (3, ["drie", "derde"]),
               (4, ["vier", "vierde"]), (5, ["vijf", "vijfde"]), (6, ["zes", "zesde"])],
        "de": [(1, ["eins", "ein", "erste", "erstens"]), (2, ["zwei", "zwo", "zweite"]), (3, ["drei", "dritte"]),
               (4, ["vier", "vierte"]), (5, ["fünf", "fünfte"]), (6, ["sechs", "sechste"])],
        "fr": [(1, ["un", "une", "premier", "première"]), (2, ["deux", "deuxième", "second"]),
               (3, ["trois", "troisième"]), (4, ["quatre", "quatrième"]), (5, ["cinq", "cinquième"]),
               (6, ["six", "sixième"])],
    ]
    /// Number words in English plus the guide's language.
    static var numberWords: [(Int, [String])] {
        let other = otherNumbers[NarratorSettings.languageCode] ?? []
        return englishNumbers.map { number, words in
            (number, words + (other.first { $0.0 == number }?.1 ?? []))
        }
    }
    static let fillerWords = ["number", "option", "the", "nummer", "optie", "de", "het", "die", "der", "das",
                              "numéro", "le", "la"]

    private static func menuChoice(_ cleaned: String) -> Int? {
        guard !menuLabels.isEmpty else { return nil }
        var words = cleaned.split(separator: " ").map(String.init)
        if let first = words.first, fillerWords.contains(first) { words.removeFirst() }
        let phrase = words.joined(separator: " ")
        if words.count == 1, let (number, _) = numberWords.first(where: { $0.1.contains(phrase) }),
           number <= menuLabels.count {
            return number
        }
        for (index, label) in menuLabels.enumerated() {
            let name = label.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " }
            if !name.isEmpty, phrase == name || phrase.hasSuffix(" " + name) || cleaned.hasSuffix(name) {
                return index + 1
            }
        }
        return nil
    }

    /// Phrases per command, lowercase. Short on purpose: a command is a whole
    /// short utterance, which keeps the narrator's own speech from triggering it.
    static var phrases: [(VoiceCommand, [String])] {
        let other = otherPhrases[NarratorSettings.languageCode] ?? []
        return englishPhrases.map { command, list in
            (command, list + (other.first { $0.0 == command }?.1 ?? []))
        }
    }

    static let otherPhrases: [String: [(VoiceCommand, [String])]] = [
        "nl": [
            (.stop, ["stop", "stil", "wees stil", "stoppen", "hou op"]),
            (.pauseGuide, ["pauze", "pauzeer", "gids pauzeren", "pauzeer de gids"]),
            (.resumeGuide, ["ga verder", "verder", "hervat", "doorgaan", "start de gids"]),
            (.whatElse, ["wat nog meer", "wat is hier nog meer", "wat is er nog"]),
            (.whatIsThis, ["wat is dit", "wat is dat", "wat zie ik"]),
            (.repeatLast, ["herhaal", "nog een keer", "nog eens", "opnieuw", "wat zei je"]),
            (.more, ["meer", "vertel meer", "vertel me meer"]),
            (.help, ["help", "hulp", "wat kan ik zeggen"]),
            (.no, ["nee", "nee dank je", "niet nu", "overslaan", "later"]),
            (.yes, ["ja", "graag", "ja graag", "oké", "goed", "vertel"]),
        ],
        "de": [
            (.stop, ["stopp", "stop", "ruhe", "sei still", "aufhören"]),
            (.pauseGuide, ["pause", "führung pausieren", "pausieren"]),
            (.resumeGuide, ["weiter", "fortsetzen", "führung fortsetzen", "weitermachen"]),
            (.whatElse, ["was noch", "was gibt es noch", "was ist hier noch"]),
            (.whatIsThis, ["was ist das", "was ist das hier", "was sehe ich"]),
            (.repeatLast, ["wiederholen", "noch einmal", "nochmal", "wie bitte"]),
            (.more, ["mehr", "erzähl mehr", "erzählen sie mehr", "mehr bitte"]),
            (.help, ["hilfe", "was kann ich sagen"]),
            (.no, ["nein", "nein danke", "nicht jetzt", "überspringen", "später"]),
            (.yes, ["ja", "ja bitte", "gerne", "gut", "erzähl"]),
        ],
        "fr": [
            (.stop, ["stop", "arrête", "arrêtez", "silence", "tais toi", "taisez vous"]),
            (.pauseGuide, ["pause", "mettre en pause", "mets en pause"]),
            (.resumeGuide, ["reprendre", "reprends", "continue", "continuer", "continuez"]),
            (.whatElse, ["quoi d'autre", "qu'y a t il d'autre", "autre chose"]),
            (.whatIsThis, ["qu'est ce que c'est", "c'est quoi", "qu'est ce que c'est que ça"]),
            (.repeatLast, ["répète", "répétez", "encore", "encore une fois", "pardon"]),
            (.more, ["plus", "raconte plus", "dites m'en plus", "dis m'en plus"]),
            (.help, ["aide", "aidez moi", "que puis je dire"]),
            (.no, ["non", "non merci", "pas maintenant", "passer", "plus tard"]),
            (.yes, ["oui", "oui merci", "d'accord", "volontiers", "vas y", "allez y"]),
        ],
    ]

    static let englishPhrases: [(VoiceCommand, [String])] = [
        (.stop, ["stop", "be quiet", "quiet", "silence", "shut up", "stop talking"]),
        (.pauseGuide, ["pause guide", "pause the guide", "pause", "sleep"]),
        (.resumeGuide, ["resume guide", "resume the guide", "resume", "wake up", "start guide", "continue"]),
        (.whatElse, ["what else", "what else is here", "anything else", "what else is there", "what is around"]),
        (.whatIsThis, ["what is this", "what's this", "what is it", "what am i looking at", "what's that", "what is that"]),
        (.repeatLast, ["repeat", "again", "say again", "say that again", "repeat that", "pardon"]),
        (.more, ["more", "tell me more", "more please", "go on", "details"]),
        (.help, ["help", "what can i say", "commands"]),
        (.no, ["no", "nope", "not now", "skip", "later", "no thanks", "nee"]),
        (.yes, ["yes", "yeah", "yep", "sure", "ok", "okay", "please", "tell me", "tell me the story", "go ahead", "yes please", "ja", "graag"]),
    ]

    static let maximumWords = 5

    /// The command for a whole short utterance, or nil.
    static func parse(_ text: String) -> VoiceCommand? {
        let cleaned = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "-", with: " ")
            .filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "'" }
            .split(separator: " ").joined(separator: " ")
        let words = cleaned.split(separator: " ").count
        guard words > 0, words <= maximumWords else { return nil }
        if let choice = menuChoice(cleaned) { return .choice(choice) }
        // Exact phrase first, then a phrase at the end of the utterance
        // ("okay, tell me" → tell me).
        for (command, list) in phrases where list.contains(cleaned) { return command }
        for (command, list) in phrases where list.contains(where: { cleaned.hasSuffix(" " + $0) }) { return command }
        return nil
    }

    static var helpText: String {
        let phrases = GuidePhrases.current
        return (NarratorSettings.interactive ? phrases.questionsHint : "") + phrases.help
    }
}

/// One audio setup for the whole visit, so speaking and listening never fight
/// over the session: voice chat mode (echo cancellation, so the guide's own
/// voice is not heard as a command), hands-free Bluetooth for the glasses'
/// microphone and speakers, loudspeaker otherwise.
enum VisitAudio {
    static func activateForVoice() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat,
                                // No .duckOthers: a mixable session gets no lock-screen player.
                                options: [.allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker])
        try session.setActive(true)
        preferGlasses()
        observeRoutes()
    }

    /// In voice-chat mode iOS plays through a Bluetooth headset only when its
    /// microphone is the selected input; otherwise `.defaultToSpeaker` sends the
    /// sound to the phone. So pick the glasses' (hands-free) microphone
    /// whenever one is connected: sound and commands both go through them.
    /// Runs on a background queue: route changes are often posted on the main
    /// thread, and `setPreferredInput` can block (Xcode's "Hang Risk").
    static func preferGlasses() {
        audioQueue.async {
            let session = AVAudioSession.sharedInstance()
            guard let headset = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) else { return }
            if session.currentRoute.inputs.first?.portType != .bluetoothHFP {
                try? session.setPreferredInput(headset)
            }
        }
    }

    private static let audioQueue = DispatchQueue(label: "visit.audio", qos: .userInitiated)

    private static var routeObserver: NSObjectProtocol?

    /// Glasses that connect (or reconnect) during a visit are picked up too.
    private static func observeRoutes() {
        guard routeObserver == nil else { return }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
        ) { notification in
            let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            if reason == .newDeviceAvailable || reason == .categoryChange || reason == .override {
                preferGlasses()
            }
        }
    }

    /// Session changes can block for a while: never on the main thread.
    static func deactivate() {
        Task.detached(priority: .userInitiated) {
            stopKeepAlive()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // MARK: Locked phone

    /// A visit without voice commands: one playback session for the whole
    /// visit (sound goes to the glasses over Bluetooth when connected).
    /// iOS suspends a locked app as soon as it is silent and not recording, so
    /// a silent player keeps the guide running between stories; with voice
    /// commands the microphone does that. Call off the main thread.
    static func activateForPlayback() throws {
        let session = AVAudioSession.sharedInstance()
        // Not mixable: the guide is the "now playing" app (lock-screen player).
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        startKeepAlive()
    }

    private static var keepAliveEngine: AVAudioEngine?
    private static var keepAliveObserver: NSObjectProtocol?

    private static func startKeepAlive() {
        stopKeepAlive()
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
              let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100) else { return }
        silence.frameLength = 44_100
        memset(silence.floatChannelData![0], 0, Int(silence.frameLength) * MemoryLayout<Float>.size)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do { try engine.start() } catch { return }
        player.scheduleBuffer(silence, at: nil, options: .loops)
        player.play()
        keepAliveEngine = engine
        // A route change (glasses connect/disconnect) stops the engine: restart it.
        keepAliveObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in
            audioQueue.async { if keepAliveEngine === engine { startKeepAlive() } }
        }
    }

    static func stopKeepAlive() {
        if let keepAliveObserver { NotificationCenter.default.removeObserver(keepAliveObserver) }
        keepAliveObserver = nil
        keepAliveEngine?.stop()
        keepAliveEngine = nil
    }
}

/// Continuous, on-device command listening. iOS ends a recognition request
/// after about a minute, so the request is renewed regularly and after every
/// command; the microphone keeps running between requests.
@MainActor
final class VoiceCommandListener: ObservableObject {
    @Published private(set) var isListening = false
    @Published private(set) var lastHeard = ""
    var onCommand: (@MainActor (VoiceCommand) -> Void)?
    /// Called with every utterance that was not a command (debug display).
    var onUnrecognised: (@MainActor (String) -> Void)?
    /// Interactive mode: a spoken question (longer than a command). Asked
    /// only while `acceptsQuestions` is true, i.e. the guide is not talking,
    /// so its own voice is never taken for a question.
    var onQuestion: (@MainActor (String) -> Void)?
    var acceptsQuestions: (@MainActor () -> Bool)?

    private let engine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var renewal: Task<Void, Never>?
    private var settle: Task<Void, Never>?
    private var generation = 0
    private var language = "en-US"
    private var configurationObserver: NSObjectProtocol?

    enum ListenerError: LocalizedError {
        case notPermitted, unavailable
        var errorDescription: String? {
            switch self {
            case .notPermitted: "Voice commands need microphone and speech recognition access. Turn them on in Settings, VisitAdvisor."
            case .unavailable: "Voice commands are not available for this language on this iPhone."
            }
        }
    }

    static func requestPermissions() async -> Bool {
        let speech: Bool = await withCheckedContinuation { done in
            SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0 == .authorized) }
        }
        guard speech else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }

    func start(language: String) async throws {
        guard !isListening else { return }
        self.language = language
        guard await Self.requestPermissions() else { throw ListenerError.notPermitted }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)) ?? SFSpeechRecognizer(),
              recognizer.isAvailable else { throw ListenerError.unavailable }
        self.recognizer = recognizer
        try await Task.detached(priority: .userInitiated) { try VisitAudio.activateForVoice() }.value
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        // Use the hardware format of the now-active session; a stale or empty
        // format makes installTap raise an exception (a crash).
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw ListenerError.unavailable }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            // Audio thread: hand the buffer to whichever request is current.
            self?.append(buffer)
        }
        engine.prepare()
        try engine.start()
        isListening = true
        renew()
        // Switching the microphone (e.g. glasses connected mid-visit) changes
        // the audio format and stops the engine: start listening again.
        if configurationObserver == nil {
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in await self?.restart() }
            }
        }
    }

    private func restart() async {
        guard isListening else { return }
        stop()
        try? await Task.sleep(for: .milliseconds(300))
        try? await start(language: language)
    }

    func stop() {
        renewal?.cancel()
        renewal = nil
        settle?.cancel()
        settle = nil
        requestLock.withLock { currentRequest = nil }
        task?.cancel()
        task = nil
        request?.endAudio()
        request = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        isListening = false
    }

    private let requestLock = NSLock()
    /// The request the audio thread appends to (guarded by `requestLock`).
    private nonisolated(unsafe) var currentRequest: SFSpeechAudioBufferRecognitionRequest?

    nonisolated private func append(_ buffer: AVAudioPCMBuffer) {
        requestLock.withLock { currentRequest?.append(buffer) }
    }

    private func fireQuestion(_ text: String) {
        onQuestion?(text)
        renew()
    }

    private func fire(_ command: VoiceCommand) {
        onCommand?(command)
        renew()
    }

    /// Starts a fresh recognition request (clears the transcript).
    private func renew() {
        guard isListening, let recognizer else { return }
        generation += 1
        let current = generation
        task?.cancel()
        request?.endAudio()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .confirmation
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        self.request = request
        requestLock.withLock { currentRequest = request }
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString ?? ""
            let final = result?.isFinal ?? false
            Task { @MainActor in self?.handle(text: text, final: final, error: error != nil, generation: current) }
        }
        renewal?.cancel()
        renewal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(50))
            guard !Task.isCancelled, let self, self.generation == current else { return }
            self.renew()
        }
    }

    private func handle(text: String, final: Bool, error: Bool, generation current: Int) {
        guard current == generation, isListening else { return }
        if !text.isEmpty { lastHeard = text }
        settle?.cancel()
        if let command = VoiceCommand.parse(text) {
            if final {
                fire(command)
            } else {
                // Partial results grow word by word ("tell me" → "tell me more"):
                // act once the words have stopped changing for a moment.
                settle = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(700))
                    guard !Task.isCancelled, let self, self.generation == current else { return }
                    self.fire(command)
                }
            }
            return
        }
        let words = text.split(separator: " ").count
        if onQuestion != nil, acceptsQuestions?() == true, words >= 2, words <= 40, !error {
            // A question: wait until the visitor stops talking for a moment.
            if final {
                fireQuestion(text)
            } else {
                settle = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(1300))
                    guard !Task.isCancelled, let self, self.generation == current else { return }
                    self.fireQuestion(text)
                }
            }
            return
        }
        // Long transcripts are not commands (often the guide's own voice):
        // start over so the next short utterance is judged on its own.
        if words > VoiceCommand.maximumWords || final || error {
            if final, !text.isEmpty { onUnrecognised?(text) }
            renew()
        }
    }
}
