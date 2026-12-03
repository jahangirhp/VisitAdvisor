import AVFoundation
import SwiftUI

// MARK: - Guide test (the visitor app's narrator, unchanged)

/// What a visitor gets for this object: the same `ExhibitContent` the
/// visitor app builds from the offline package, following the server's rules
/// (approved English text; a translation only when approved; topics in the
/// venue's order, only those with text; the description when there are none).
enum GuideTestContent {
    struct Result {
        let exhibit: ExhibitContent
        /// Why the guide says less than the Content screen shows.
        let notes: [String]
    }

    static func make(detail: AdminObjectDetail, state: ContentState?, includeDrafts: Bool) -> Result {
        var notes: [String] = []
        let approved = state?.content?.approved == true
        let sections = (approved || includeDrafts) ? state?.content?.sections : nil
        var intro = (sections?.summary ?? sections?.introduction)?.text
        var topics: [ExhibitContent.Topic] = []
        if state?.content == nil {
            notes.append("No guide text yet: visitors hear the name and the short description only.")
        } else if !approved {
            notes.append(includeDrafts
                         ? "Playing the unapproved draft. Visitors don't hear it until you approve it."
                         : "The text is not approved yet, so visitors hear the name and the short description only. Turn on “Play the draft” to hear it, or approve it.")
        }
        if let sections {
            if sections.topics.isEmpty {
                // Content written before topics existed (as the server packages it).
                let fun = (sections.facts.map(\.text) + [sections.interestingFact?.text].compactMap { $0 }).joined(separator: " ")
                for (key, label, text) in [("history", "History", sections.history?.text),
                                           ("story", "Story", sections.story?.text),
                                           ("fun_facts", "Fun facts", fun.isEmpty ? nil : fun)] {
                    if let text { topics.append(.init(key: key, label: label, text: text)) }
                }
            } else {
                var missing: [String] = []
                let offered = state?.topics ?? []
                for topic in offered {
                    let key = topic.key ?? topic.label
                    if let text = sections.topics.first(where: { $0.key == key })?.text, !text.isEmpty {
                        topics.append(.init(key: key, label: topic.label, text: text))
                    } else {
                        missing.append(topic.label)
                    }
                }
                let keys = Set(offered.map { $0.key ?? $0.label })
                let unused = sections.topics.filter { !keys.contains($0.key) && !$0.text.isEmpty }
                    .map { $0.key.replacingOccurrences(of: "_", with: " ").capitalized }
                if !missing.isEmpty {
                    notes.append("Not written for this object, so not offered: \(ListFormatter.localizedString(byJoining: missing)). Use Rewrite with AI on the object's Content to write them.")
                }
                if !unused.isEmpty {
                    notes.append("Written under topics the venue no longer has, so visitors don't hear them: \(ListFormatter.localizedString(byJoining: unused)).")
                }
            }
        }
        var language = "en"
        let wanted = NarratorSettings.languageCode
        if wanted != "en", sections != nil {
            let name = GuidePhrases.languages.first { $0.id.hasPrefix(wanted) }?.name ?? wanted
            if let translation = state?.translations[wanted], translation.status == "approved" || includeDrafts,
               let texts = translation.content, (texts.summary ?? texts.introduction) != nil || !texts.topics.isEmpty {
                intro = texts.summary ?? texts.introduction
                topics = texts.topics.filter { !$0.text.isEmpty }.map { .init(key: $0.key, label: $0.label, text: $0.text) }
                language = wanted
                if translation.status != "approved" {
                    notes.append("Playing the unapproved \(name) draft. Visitors hear English until it is approved.")
                }
            } else {
                notes.append("No approved \(name) text: visitors hear this object in English.")
            }
        }
        let creator = detail.creator.flatMap { $0.isEmpty ? nil : $0 }
        let year = detail.year.flatMap { $0.isEmpty ? nil : $0 }
        let exhibit = ExhibitContent(
            id: detail.id, name: detail.name, type: detail.type, creator: creator, year: year,
            description: detail.description, sources: [], intro: intro, topics: topics, textLanguage: language)
        return Result(exhibit: exhibit, notes: notes)
    }
}

/// Plays an object exactly as the visitor app does when it is recognised:
/// chime, "This is … by …", the intro, then the spoken topic menu, answered
/// by voice (numbers, topic names, repeat, stop, …) or on screen. Uses the
/// same Narrator settings screen, including Apple voice vs the AI voice.
struct GuideTestView: View {
    let api: AdminAPI
    let venueID: String
    let venueName: String
    let detail: AdminObjectDetail
    /// The object's texts, read fresh from the server when the test starts.
    @State private var state: ContentState?

    @Environment(\.dismiss) private var dismiss
    @StateObject private var narrator = Narrator()
    @StateObject private var voice = VoiceCommandListener()
    @State private var content: GuideTestContent.Result?
    @State private var status: String?
    @State private var showSettings = false
    @State private var includeDrafts = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Guide", value: phaseText)
                    if narrator.thinking { ProgressView("Thinking about your question…") }
                    if let status { Text(status).font(.callout).foregroundStyle(.secondary) }
                    if let question = narrator.lastQuestion {
                        LabeledContent("Last question", value: question)
                    }
                }
                if !narrator.menu.isEmpty {
                    Section("Menu (say the number or the name)") {
                        ForEach(Array(narrator.menu.enumerated()), id: \.element.key) { index, topic in
                            Button("\(index + 1). \(topic.label)") { narrator.select(topic) }
                        }
                    }
                } else if let exhibit = content?.exhibit {
                    Section {
                        if exhibit.topics.isEmpty {
                            Text(exhibit.description?.isEmpty == false
                                 ? "No topics to offer: after the name\(exhibit.intro == nil ? "" : " and intro") the guide offers the short description."
                                 : "No topics to offer: the guide says the name\(exhibit.intro == nil ? "" : " and the intro") only. See below why.")
                                .font(.callout).foregroundStyle(.orange)
                        } else {
                            ForEach(Array(exhibit.topics.enumerated()), id: \.element.key) { index, topic in
                                Text("\(index + 1). \(topic.label)")
                            }
                        }
                        Button { narrator.handle(.more, alsoInView: []) } label: { Label("Ask me the menu", systemImage: "list.bullet") }
                    } header: {
                        Text("Topics the guide offers")
                    } footer: {
                        Text("Visitors say “tell me more” to hear the menu again.")
                    }
                }
                Section {
                    Button { replay() } label: { Label("Start again", systemImage: "arrow.counterclockwise") }
                    Button { narrator.handle(.repeatLast, alsoInView: []) } label: { Label("Repeat", systemImage: "repeat") }
                    Button { narrator.togglePlayPause() } label: {
                        Label(narrator.isPaused ? "Resume" : "Pause", systemImage: narrator.isPaused ? "play.fill" : "pause.fill")
                    }
                    .disabled(!narrator.isBusy && !narrator.isPaused)
                    Button(role: .destructive) { narrator.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                }
                Section {
                    if voice.isListening {
                        Label("Listening", systemImage: "mic.fill").foregroundStyle(.green)
                        if !voice.lastHeard.isEmpty { LabeledContent("Heard", value: voice.lastHeard) }
                    } else {
                        Label("Voice commands off", systemImage: "mic.slash").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Voice")
                } footer: {
                    Text(VoiceCommand.helpText)
                }
                Section {
                    LabeledContent("When recognised", value: NarratorSettings.mode.title)
                    LabeledContent("Language", value: GuidePhrases.languages.first { $0.id == NarratorSettings.language }?.name ?? NarratorSettings.language)
                    LabeledContent("Voice", value: voiceText)
                    Button("Narrator settings…") { showSettings = true }
                } header: {
                    Text("Settings used")
                } footer: {
                    Text("The same settings visitors have. After changing them, tap Start again.")
                }
                if let notes = content?.notes, !notes.isEmpty {
                    Section("Why the guide says less") { ForEach(notes, id: \.self) { Text($0).font(.callout) } }
                }
                if hasDrafts {
                    Section {
                        Toggle("Play the draft", isOn: $includeDrafts)
                            .onChange(of: includeDrafts) { Task { await restart() } }
                    } footer: {
                        Text("Off: exactly what visitors hear now. On: also unapproved texts and translations.")
                    }
                }
            }
            .navigationTitle(detail.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $showSettings, onDismiss: { Task { await restart() } }) {
                NavigationStack {
                    NarratorSettingsView()
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showSettings = false } } }
                }
            }
            .task { await start() }
            .onDisappear { finish() }
        }
    }

    /// Unapproved English or translated text exists.
    private var hasDrafts: Bool {
        guard let state, let content = state.content else { return false }
        return !content.approved || state.translations.values.contains { $0.content != nil && $0.status != "approved" }
    }

    private var phaseText: String {
        if narrator.guidePaused { return "Paused (say “resume guide”)" }
        if narrator.isPaused { return "Paused" }
        switch narrator.phase {
        case .idle: return "Quiet"
        case .telling: return "Telling"
        case .asking: return "Waiting for your choice"
        case .speaking: return "Speaking"
        }
    }

    private var voiceText: String {
        let english = content?.exhibit.textLanguage == "en"
        if NarratorSettings.useNaturalVoice, english {
            let id = NarratorSettings.naturalVoice
            let name = AIVoice.label(id)
            return AIVoice.isReady(id) ? "AI: \(name)" : "AI: \(name) (not loaded, using iPhone voice)"
        }
        return "iPhone: " + (NarratorSettings.voice?.name ?? "default")
    }

    /// Same set-up as a visit in the visitor app, then "the object was recognised".
    private func start() async {
        if let fresh = try? await api.content(venue: venueID, object: detail.id) {
            state = fresh
        } else if state == nil {
            status = "Couldn't read this object's texts from the server; check the connection and tap Start again."
        }
        let made = GuideTestContent.make(detail: detail, state: state, includeDrafts: includeDrafts)
        content = made
        let aiVoice = NarratorSettings.naturalVoice
        if NarratorSettings.useNaturalVoice, AIVoice.isAvailable(aiVoice), !AIVoice.isReady(aiVoice) {
            status = "Loading the AI voice…"
            await AIVoice.prepare(aiVoice)
            status = nil
        }
        if NarratorSettings.interactive {
            narrator.knowledge = VenueKnowledge(venueName: venueName, exhibits: [made.exhibit])
            voice.acceptsQuestions = { [weak narrator] in narrator?.acceptsQuestions ?? false }
            voice.onQuestion = { [weak narrator] question in narrator?.answer(question) }
        } else {
            narrator.knowledge = nil
            voice.onQuestion = nil
        }
        voice.onCommand = { [weak narrator] command in narrator?.handle(command, alsoInView: []) }
        if NarratorSettings.voiceAnswer {
            do {
                try await voice.start(language: NarratorSettings.language)
                narrator.voiceSessionActive = true
            } catch {
                status = error.localizedDescription
            }
        }
        if !narrator.voiceSessionActive {
            if (try? await Task.detached(priority: .userInitiated) { try VisitAudio.activateForPlayback() }.value) != nil {
                narrator.voiceSessionActive = true
            }
        }
        guard !Task.isCancelled else { return }
        if NarratorSettings.mode == .off {
            status = "The narrator is Off in settings: visitors hear nothing when this object is recognised. Tap Start again to hear it anyway."
        } else {
            narrator.present(made.exhibit)
        }
    }

    /// As if the object was recognised again (no 5-minute wait).
    private func replay() {
        guard let exhibit = content?.exhibit else { return }
        narrator.guidePaused = false
        narrator.present(exhibit)
    }

    /// Settings changed: rebuild the texts (language) and listen again.
    private func restart() async {
        finish()
        await start()
    }

    private func finish() {
        voice.stop()
        narrator.stop()
        narrator.voiceSessionActive = false
        VisitAudio.deactivate()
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
            KindPicker(type: $type)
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
