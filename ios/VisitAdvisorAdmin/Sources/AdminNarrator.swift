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

/// Edit name, kind/type and visitor text.
struct EditObjectView: View {
    let api: AdminAPI
    let venueID: String
    let detail: AdminObjectDetail
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var type: String
    @State private var creator: String
    @State private var year: String
    @State private var description: String
    @State private var saving = false
    @State private var error: String?

    init(api: AdminAPI, venueID: String, detail: AdminObjectDetail, saved: @escaping () -> Void) {
        self.api = api
        self.venueID = venueID
        self.detail = detail
        self.saved = saved
        _name = State(initialValue: detail.name)
        _type = State(initialValue: detail.type.lowercased())
        _creator = State(initialValue: detail.creator ?? "")
        _year = State(initialValue: detail.year ?? "")
        _description = State(initialValue: detail.description ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                Section {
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
                } footer: {
                    Text("Shown to visitors and used for the AI search. Changing between flat, 3D and room changes how it is matched; existing photos keep working.")
                }
                Section {
                    TextField("Creator", text: $creator)
                    TextField("Year or period", text: $year)
                    TextField("Short description (your own notes)", text: $description, axis: .vertical).lineLimit(4...12)
                } header: {
                    Text("Basic details")
                } footer: {
                    Text("Your own facts, e.g. from the museum's records. They help the AI find the right web pages and are shown on screen under the name. The spoken guide uses the approved intro and topics from the Content section; only if those are missing does it read this description.")
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Edit object")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || saving)
                }
            }
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            try await api.editObject(venue: venueID, object: detail.id, name: name, type: type,
                                     description: description, creator: creator, year: year)
            saved()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
