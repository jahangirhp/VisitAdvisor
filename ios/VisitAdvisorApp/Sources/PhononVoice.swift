import AVFoundation
import Foundation
import SwiftUI
import PhononTTS

/// Phonon 31m (Gradium, Apache-2.0): on-device English voice that streams
/// audio as it is generated, so stories flow without gaps between sentences.
/// The model ships inside the app (folder `PhononModels`, fetched by
/// `ios/scripts/fetch_phonon_models.sh`), so it works offline from install.
enum PhononVoices {
    /// Voice ids are "phonon:<name>"; Kokoro ids have no prefix.
    static let prefix = "phonon:"
    /// The model's plain narrator voices (its character voices are left out).
    static let names = [
        "Easton", "Harper", "Hugh", "Maeve", "Imogen", "Miles", "Freya", "Edwin", "Delia", "Russell",
        "Everly", "Spencer", "Juniper", "Preston", "Bryony", "Micah", "Hadley", "Trevor", "Zoey", "Alfie",
        "Lottie", "Toby", "Pippa", "Teddy", "Elodie-Rose",
    ]
    static var all: [(id: String, label: String)] { names.map { (prefix + $0, $0) } }
    static let defaultID = prefix + "Easton"

    static func isPhonon(_ id: String) -> Bool { id.hasPrefix(prefix) }
    static func name(_ id: String) -> String { String(id.dropFirst(prefix.count)) }
}

@MainActor
final class PhononVoice: ObservableObject {
    static let shared = PhononVoice()

    enum State: Equatable { case notLoaded, loading, ready, failed(String) }

    @Published private(set) var state: State = .notLoaded
    @Published private(set) var lastLoadSeconds: Double?
    private(set) var tts: Phonon?
    private var loading: Task<Void, Never>?

    /// The model folder inside the app, when this build includes it.
    nonisolated static var bundled: URL? { Bundle.main.url(forResource: "PhononModels", withExtension: nil) }
    nonisolated static var isAvailable: Bool { bundled != nil }

    var isReady: Bool { state == .ready }

    /// Copies the model out of the app (first run) and loads it. The first
    /// load compiles it for this iPhone (~10 s); later loads take under a second.
    func prepare() async {
        if tts != nil { state = .ready; return }
        if let loading { return await loading.value }
        guard let source = Self.bundled else {
            state = .failed("This build has no Phonon model. Run ios/scripts/fetch_phonon_models.sh and build again.")
            return
        }
        state = .loading
        let started = Date()
        let task = Task {
            do {
                let tts = try await Task.detached(priority: .userInitiated) {
                    let models = try PhononModels.install(bundled: source)
                    return try await Phonon.load(models: models, language: .english)
                }.value
                self.tts = tts
                self.lastLoadSeconds = Date().timeIntervalSince(started)
                self.state = .ready
            } catch {
                self.state = .failed("The Phonon voice could not be loaded. \(String(describing: error).prefix(160))")
            }
        }
        loading = task
        await task.value
        loading = nil
    }

    /// The loaded model, switched to `voice` (a Phonon id).
    func engine(voice: String) async throws -> Phonon {
        if tts == nil { await prepare() }
        guard let tts else { throw PhononError(description: "The Phonon voice is not loaded.") }
        let name = PhononVoices.name(voice)
        if tts.voice != name, tts.voices.contains(name) { try await tts.setVoice(name) }
        return tts
    }
}

/// Either AI voice, by id: Phonon ("phonon:…") or Kokoro.
@MainActor
enum AIVoice {
    static func label(_ id: String) -> String {
        if PhononVoices.isPhonon(id) { return "Phonon " + PhononVoices.name(id) }
        return "Kokoro " + (NaturalVoices.all.first { $0.id == id }?.label ?? id)
    }

    static func isReady(_ id: String) -> Bool {
        PhononVoices.isPhonon(id) ? PhononVoice.shared.isReady : NaturalVoice.shared.isReady
    }

    /// Whether it can be loaded without a download.
    static func isAvailable(_ id: String) -> Bool {
        PhononVoices.isPhonon(id) ? PhononVoice.isAvailable : NaturalVoice.shared.isDownloaded
    }

    /// Loads it when it is on the phone (never starts a download).
    static func prepare(_ id: String) async {
        guard isAvailable(id), !isReady(id) else { return }
        if PhononVoices.isPhonon(id) { await PhononVoice.shared.prepare() } else { await NaturalVoice.shared.prepare() }
    }
}

/// Load status of the Phonon voice, for the narrator settings.
struct PhononVoiceStatusView: View {
    @ObservedObject private var phonon = PhononVoice.shared

    var body: some View {
        switch phonon.state {
        case .notLoaded:
            HStack {
                Label("Included in the app", systemImage: "checkmark.circle").foregroundStyle(.green)
                Spacer()
                Button("Load now") { Task { await phonon.prepare() } }
            }
        case .loading:
            HStack {
                ProgressView()
                Text("Preparing the voice on this iPhone…").font(.caption)
            }
        case .ready:
            Label(phonon.lastLoadSeconds.map { "Ready, works offline (loaded in \(Int($0.rounded())) s)" } ?? "Ready, works offline",
                  systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let message):
            Text(message).foregroundStyle(.orange).font(.caption)
            Button("Try again") { Task { await phonon.prepare() } }
        }
    }
}
