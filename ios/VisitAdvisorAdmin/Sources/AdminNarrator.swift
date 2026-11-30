import AVFoundation
import SwiftUI

/// Which voice the admin narrator uses: "system" (iPhone voice) or a
/// natural AI voice id from `NaturalVoices`.
enum AdminVoice {
    static let key = "admin.voice"
    static let system = "system"
    static var current: String { UserDefaults.standard.string(forKey: key) ?? system }
}

/// Reads an object's details aloud, as a visitor would hear them, so staff
/// can check names, pronunciation and text. Uses the natural AI voice when
/// chosen (loading it first if needed), otherwise the most natural installed
/// iPhone voice (Premium, then Enhanced).
@MainActor
final class AdminNarrator: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var speaking = false
    @Published private(set) var preparing = false
    private let synthesizer = AVSpeechSynthesizer()
    private let naturalPlayer = NaturalSpeechPlayer()
    private var naturalTask: Task<Void, Never>?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func read(_ detail: AdminObjectDetail, story: () async -> String?) async {
        stop()
        preparing = true
        var parts = [detail.name + "."]
        if let creator = detail.creator, !creator.isEmpty { parts.append("By \(creator).") }
        if let year = detail.year, !year.isEmpty { parts.append(year + ".") }
        parts.append(detail.type.capitalized + ".")
        if let text = await story() {
            parts.append(text)
        } else if let description = detail.description, !description.isEmpty {
            parts.append(description)
        } else {
            parts.append("There is no description yet.")
        }
        let text = SpeechText.clean(parts.joined(separator: " "))
        let voice = AdminVoice.current
        let natural = NaturalVoice.shared
        if voice != AdminVoice.system, natural.isDownloaded, !natural.isReady {
            await natural.prepare()  // first use after launch: load the model
        }
        preparing = false
        await Task.detached {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try? AVAudioSession.sharedInstance().setActive(true)
        }.value
        if voice != AdminVoice.system, natural.isReady {
            speaking = true
            naturalTask = Task {
                try? await naturalPlayer.speak(text, voice: voice, speed: 1.0)
                if !Task.isCancelled { speaking = false }
            }
            return
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.bestVoice
        speaking = true
        synthesizer.speak(utterance)
    }

    func stop() {
        naturalTask?.cancel()
        naturalTask = nil
        naturalPlayer.stop()
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        speaking = false
    }

    private static let bestVoice: AVSpeechSynthesisVoice? = {
        let language = Locale.preferredLanguages.first ?? "en-US"
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == language }
        return voices.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: language)
    }()

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.speaking = false }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.speaking = false }
    }
}

/// Narrator voice for the admin app: iPhone voice or a natural AI voice
/// (the same on-device model visitors get; downloaded once, works offline).
struct AdminVoiceSettingsView: View {
    @AppStorage(AdminVoice.key) private var voice = AdminVoice.system
    @ObservedObject private var natural = NaturalVoice.shared
    @State private var tester = NaturalSpeechPlayer()

    var body: some View {
        Form {
            Section {
                Picker("Voice", selection: $voice) {
                    Text("iPhone voice").tag(AdminVoice.system)
                    ForEach(NaturalVoices.all, id: \.id) { Text("AI: \($0.label)").tag($0.id) }
                }
            } footer: {
                Text("AI voices are English only and sound like the visitor app's natural voice.")
            }
            if voice != AdminVoice.system {
                Section("Natural AI voice") {
                    NaturalVoiceStatusView()
                    if natural.isReady {
                        Button("Test voice") {
                            tester.stop()
                            let id = voice
                            Task { try? await tester.speak("This is how your museum guide will sound.", voice: id, speed: 1.0) }
                        }
                    }
                }
            }
        }
        .navigationTitle("Narrator voice")
        .onDisappear { tester.stop() }
    }
}

/// The object's details, edited in place on the object page and saved
/// automatically when you leave a field or pick another type.
struct ObjectDetailsFields: View {
    let api: AdminAPI
    let venueID: String
    let detail: AdminObjectDetail
    let saved: () -> Void

    private enum Field: Hashable { case name, creator, year, description }

    @State private var name: String
    @State private var type: String
    @State private var creator: String
    @State private var year: String
    @State private var description: String
    @State private var lastSaved: [String]
    @State private var status: String?
    @State private var error: String?
    @FocusState private var focus: Field?

    init(api: AdminAPI, venueID: String, detail: AdminObjectDetail, saved: @escaping () -> Void) {
        self.api = api
        self.venueID = venueID
        self.detail = detail
        self.saved = saved
        let values = [detail.name, detail.type.lowercased(), detail.creator ?? "", detail.year ?? "", detail.description ?? ""]
        _name = State(initialValue: values[0])
        _type = State(initialValue: values[1])
        _creator = State(initialValue: values[2])
        _year = State(initialValue: values[3])
        _description = State(initialValue: values[4])
        _lastSaved = State(initialValue: values)
    }

    private var values: [String] {
        [name, type, creator, year, description].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    var body: some View {
        Section {
            // Modifiers on a Section apply to every row in it, so the shared
            // ones (save on leaving a field, the keyboard's Done) sit on one row.
            TextField("Name", text: $name)
                .font(.headline)
                .focused($focus, equals: .name)
                .submitLabel(.done)
                .onSubmit { focus = nil }
                .onChange(of: focus) { _, _ in saveIfChanged() }
                .toolbar {
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("Done") { focus = nil }
                    }
                }
            Picker("Type", selection: $type) {
                ForEach(ObjectKind.allCases) { kind in
                    Section(kind.title) {
                        ForEach(kind.types, id: \.value) { Text($0.label).tag($0.value) }
                    }
                }
                if !ObjectKind.allCases.contains(where: { $0.types.contains { $0.value == type } }) {
                    Text(type.capitalized).tag(type)
                }
            }
            .onChange(of: type) { _, _ in saveIfChanged() }
            TextField("Creator", text: $creator)
                .focused($focus, equals: .creator)
                .submitLabel(.done)
                .onSubmit { focus = nil }
            TextField("Year or period", text: $year)
                .focused($focus, equals: .year)
                .submitLabel(.done)
                .onSubmit { focus = nil }
            TextField("Short description (your own notes)", text: $description, axis: .vertical)
                .lineLimit(2...8)
                .focused($focus, equals: .description)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        } header: {
            HStack {
                Text("Details")
                Spacer()
                if let status { Text(status).font(.caption2).textCase(nil) }
            }
        } footer: {
            Text("Tap a field to change it; it saves by itself. Your own facts help the AI find the right web pages and are shown under the name. The guide speaks the approved Content below; it reads the description only if there is none.")
        }
    }

    private func saveIfChanged() {
        let current = values
        guard current != lastSaved else { return }
        guard !current[0].isEmpty else {
            error = "The name can't be empty."
            return
        }
        error = nil
        status = "Saving…"
        Task {
            do {
                try await api.editObject(venue: venueID, object: detail.id, name: current[0], type: current[1],
                                         description: current[4], creator: current[2], year: current[3])
                lastSaved = current
                status = "Saved"
                saved()
                try? await Task.sleep(for: .seconds(2))
                if status == "Saved" { status = nil }
            } catch {
                status = nil
                self.error = error.localizedDescription
            }
        }
    }
}
