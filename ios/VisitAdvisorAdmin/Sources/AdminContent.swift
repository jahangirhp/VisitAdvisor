import SwiftUI
import UIKit

// MARK: - Models (GET /admin/venues/{id}/objects/{id}/content)

struct ContentState: Decodable {
    struct Candidate: Decodable, Identifiable, Hashable {
        let id: String
        let url: String
        let title: String
        let publisher: String
        let reason: String?
        let passages: [String]
        let decision: String
        let sourceID: String?
        /// Accepted by the "Write with AI" button rather than by a person.
        let auto: Bool?
        enum CodingKeys: String, CodingKey {
            case id, url, title, publisher, reason, passages, decision, auto
            case sourceID = "source_id"
        }
    }

    struct Research: Decodable {
        let status: String
        let researchedAt: String?
        let error: String?
        let candidates: [Candidate]
        enum CodingKeys: String, CodingKey {
            case status, error, candidates
            case researchedAt = "researched_at"
        }
    }

    struct Citation: Decodable, Hashable {
        let sourceID: String
        let quote: String
        enum CodingKeys: String, CodingKey {
            case quote
            case sourceID = "source_id"
        }
    }

    struct Text: Decodable, Hashable {
        let text: String
        let citations: [Citation]
    }

    struct TopicText: Decodable, Hashable {
        let key: String
        let text: String
        let citations: [Citation]
        var asText: Text { Text(text: text, citations: citations) }
    }

    struct Sections: Decodable {
        let summary: Text?
        let topics: [TopicText]
        let introduction: Text?
        let facts: [Text]
        let story: Text?
        let history: Text?
        let interestingFact: Text?
        enum CodingKeys: String, CodingKey {
            case summary, topics, introduction, facts, story, history
            case interestingFact = "interesting_fact"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            summary = try c.decodeIfPresent(Text.self, forKey: .summary)
            topics = try c.decodeIfPresent([TopicText].self, forKey: .topics) ?? []
            introduction = try c.decodeIfPresent(Text.self, forKey: .introduction)
            facts = try c.decodeIfPresent([Text].self, forKey: .facts) ?? []
            story = try c.decodeIfPresent(Text.self, forKey: .story)
            history = try c.decodeIfPresent(Text.self, forKey: .history)
            interestingFact = try c.decodeIfPresent(Text.self, forKey: .interestingFact)
        }
    }

    struct Content: Decodable {
        let sections: Sections
        let reviewStatus: String
        let edited: Bool
        enum CodingKeys: String, CodingKey {
            case sections, edited
            case reviewStatus = "review_status"
        }
        var approved: Bool { reviewStatus == "approved" }
    }

    /// The one-tap "Write with AI" job: none, running, done or failed.
    struct Auto: Decodable {
        let status: String
        let error: String?
    }

    /// What the AI read from the object's first photo (search hints only).
    struct Identification: Decodable {
        struct Result: Decodable {
            let title: String?
            let maker: String?
            let date: String?
            let labelText: String?
            let confidence: String?
            enum CodingKeys: String, CodingKey {
                case title, maker, date, confidence
                case labelText = "label_text"
            }
        }
        let status: String
        let error: String?
        let result: Result?
    }

    /// A Dutch, German or French version of the English texts.
    struct Translation: Decodable {
        struct Topic: Decodable, Hashable { let key: String; let label: String; let text: String }
        struct Texts: Decodable {
            let summary: String?
            let introduction: String?
            let facts: [String]
            let topics: [Topic]
        }
        /// none, unreviewed, approved or outdated (the English changed since).
        let status: String
        let edited: Bool
        let content: Texts?
    }
    struct Language: Decodable, Hashable { let code: String; let name: String }

    let research: Research
    let identification: Identification?
    let languages: [Language]
    let translations: [String: Translation]
    let auto: Auto?
    var aiRunning: Bool { auto?.status == "running" }
    let acceptedSourceIDs: [String]
    let content: Content?
    /// The venue's content topics, in menu order.
    let topics: [VenueTopic]
    enum CodingKeys: String, CodingKey {
        case research, content, topics, auto, identification, languages, translations
        case acceptedSourceIDs = "accepted_source_ids"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        research = try container.decode(Research.self, forKey: .research)
        auto = try container.decodeIfPresent(Auto.self, forKey: .auto)
        identification = try container.decodeIfPresent(Identification.self, forKey: .identification)
        languages = try container.decodeIfPresent([Language].self, forKey: .languages) ?? []
        translations = try container.decodeIfPresent([String: Translation].self, forKey: .translations) ?? [:]
        acceptedSourceIDs = try container.decode([String].self, forKey: .acceptedSourceIDs)
        content = try container.decodeIfPresent(Content.self, forKey: .content)
        topics = try container.decodeIfPresent([VenueTopic].self, forKey: .topics) ?? []
    }
}

// MARK: - Content sections on the object page

/// Find content → review sources → write → edit → approve.
struct ObjectContentSections: View {
    let api: AdminAPI
    let venueID: String
    let objectID: String
    @Binding var state: ContentState?
    /// Fills empty object details (or an "Unnamed object") from the photo reading.
    var useDetails: ((ContentState.Identification.Result) -> Void)? = nil
    @State private var working: String?
    @State private var error: String?
    @State private var translateError: String?
    @State private var sourceURL = ""
    @AppStorage("admin.translateOnApprove") private var translateOnApprove = true

    struct EditTarget: Identifiable {
        let id: String  // section key, or "fact-N"
        let title: String
        let text: String
    }

    var body: some View {
        Section {
            // Modifiers on a Section apply to every row in it, so the sheet,
            // alert and AI follow-up hang on this one row only.
            statusRow
                .task(id: state?.aiRunning == true) { await followAI() }
            Button {
                run("AI is searching the web and writing… about 1–2 minutes") {
                    try await api.writeWithAI(venue: venueID, object: objectID)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                    Text(state?.content == nil ? "Write with AI" : "Rewrite with AI")
                }
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(working != nil || state?.aiRunning == true)
            if working == nil, state?.aiRunning == true {
                HStack { ProgressView(); Text("AI is writing this object's text…").font(.caption) }
            }
            if working == nil, state?.auto?.status == "failed", let failure = state?.auto?.error {
                Text(failure).font(.caption).foregroundStyle(.orange)
            }
            photoReading
            Button {
                run("Searching the web… this can take a minute") {
                    try await api.findContent(venue: venueID, object: objectID)
                }
            } label: {
                Label(state?.research.candidates.isEmpty == false ? "Search the web again" : "Choose sources myself",
                      systemImage: "magnifyingglass")
            }
            .disabled(working != nil || state?.aiRunning == true)
            HStack {
                Image(systemName: "link").foregroundStyle(.secondary)
                TextField("Or paste a web page address", text: $sourceURL)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit(addSource)
                if sourceURL.isEmpty {
                    Button("Paste") { sourceURL = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
                        .buttonStyle(.borderless)
                        .disabled(!UIPasteboard.general.hasStrings)
                } else {
                    Button("Add", action: addSource)
                        .buttonStyle(.borderless)
                        .disabled(working != nil)
                }
            }
            if let working { HStack { ProgressView(); Text(working).font(.caption) } }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        } header: {
            Text("Content")
        } footer: {
            Text("AI finds web pages about this object by its name and writes the visitor text from them. Know a good page? Paste its address: Write with AI then uses only the pages you add (no web search). Check the text, then tap Approve.")
        }

        if let candidates = state?.research.candidates, !candidates.isEmpty {
            Section {
                // A box of its own height that scrolls, so a long list of
                // sources does not push the texts far down the page.
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(candidates) { candidate in
                            SourceRow(candidate: candidate,
                                      accept: { decide(candidate, accept: true) },
                                      reject: { decide(candidate, accept: false) })
                            if candidate.id != candidates.last?.id { Divider() }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(height: min(CGFloat(candidates.count) * 130, 300))
                .scrollIndicators(.visible)
                Button {
                    run("Writing visitor text… this can take a minute") {
                        try await api.writeContent(venue: venueID, object: objectID)
                    }
                } label: {
                    Label(state?.content == nil ? "Write content from accepted sources" : "Rewrite from accepted sources",
                          systemImage: "text.badge.star")
                }
                .disabled(working != nil || (state?.acceptedSourceIDs.isEmpty ?? true))
            } header: {
                Text("Sources found (\(candidates.count))")
            } footer: {
                Text(candidates.contains { $0.reason == "Added by staff" }
                     ? "Write with AI uses only the pages you added. Each new search replaces the pages it found before."
                     : "Each new search replaces the pages found before.")
            }
        }

        if state?.content == nil, let topics = state?.topics, !topics.isEmpty {
            Section {
                ForEach(Array(topics.enumerated()), id: \.element.id) { index, topic in
                    HStack {
                        if topic.objectOnly == true {
                            NavigationLink {
                                NewObjectTopicView(initial: topic.label) { label in
                                    renameObjectTopic(key: topic.key ?? topic.label, label: label)
                                }
                            } label: {
                                Text("\(index + 1) · \(topic.label)")
                            }
                            Button(role: .destructive) { removeObjectTopic(topic.label) } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                        } else {
                            Text("\(index + 1) · \(topic.label)")
                            Spacer()
                        }
                    }
                    .foregroundStyle(.secondary)
                }
                if objectTopicLabels.count < 2 {
                    addTopicLink
                }
            } header: {
                Text("Topics to write")
            } footer: {
                Text("Tap Write with AI above: it writes a short intro and one text per topic. You then check them and tap Approve. Tap this object's own topics to rename them; the venue's topics are renamed under ⋯ → Content topics in the venue.")
            }
        }

        if let content = state?.content {
            Section {
                HStack {
                    Label(content.approved ? "Approved" : "Not yet reviewed",
                          systemImage: content.approved ? "checkmark.seal.fill" : "exclamationmark.bubble")
                        .foregroundStyle(content.approved ? .green : .orange)
                    if content.edited { Text("· edited").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    if !content.approved {
                        Button("Approve") {
                            if translateOnApprove {
                                // Approve the English, then translate and approve the other
                                // languages in one go (about a minute).
                                translateError = nil
                                run("Approving and translating… about a minute") {
                                    let approved = try await api.approveContent(venue: venueID, object: objectID)
                                    do {
                                        return try await api.translate(venue: venueID, object: objectID, approve: true)
                                    } catch {
                                        translateError = "English approved, but translating failed: \(error.localizedDescription)"
                                        return approved
                                    }
                                }
                            } else {
                                run("Approving…") { try await api.approveContent(venue: venueID, object: objectID) }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            } header: {
                Text("Visitor text")
            } footer: {
                Text("Every part cites the accepted sources. Tap a part to edit its wording. Edited or new text needs approval again.")
            }
            Section {
                section("Intro", key: "summary", content.sections.summary,
                        missing: "Not written yet. Tap Rewrite from accepted sources (needs the latest server). Until then the guide reads the introduction.")
            } header: {
                Text("1 · Intro (about 5 seconds)")
            } footer: {
                Text("Spoken right after “This is … by …”.")
            }
            Section {
                ForEach(Array((state?.topics ?? []).enumerated()), id: \.element.id) { index, topic in
                    let key = topic.key ?? topic.label
                    section("\(index + 1) · \(topic.label)" + (topic.objectOnly == true ? " · this object only" : ""),
                            key: "topic:\(key)",
                            content.sections.topics.first { $0.key == key }?.asText,
                            missing: topic.objectOnly == true
                                ? "Not written yet. Tap Rewrite with AI to fill it."
                                : "Not written: the accepted sources don't support it. Accept more sources and rewrite.")
                    if topic.objectOnly == true {
                        HStack(spacing: 20) {
                            NavigationLink {
                                NewObjectTopicView(initial: topic.label) { label in
                                    renameObjectTopic(key: key, label: label)
                                }
                            } label: {
                                Label("Rename", systemImage: "pencil")
                            }
                            .fixedSize()
                            Button("Remove", role: .destructive) { removeObjectTopic(topic.label) }
                                .buttonStyle(.borderless)
                        }
                        .font(.caption)
                    }
                }
                if objectTopicLabels.count < 2 {
                    addTopicLink
                }
                if content.sections.topics.isEmpty {
                    section("Story (older content)", key: "story", content.sections.story)
                    section("History (older content)", key: "history", content.sections.history)
                    section("Interesting fact (older content)", key: "interesting_fact", content.sections.interestingFact)
                }
            } header: {
                Text("2 · Topics (spoken menu)")
            } footer: {
                Text("After the intro the guide offers the topics this object has: “One, History. Two, Fun facts… Which one?” Venue topics are set in the venue's ⋯ menu; the AI may add up to two for this object only.")
            }
            Section {
                section("Introduction", key: "introduction", content.sections.introduction)
                ForEach(Array(content.sections.facts.enumerated()), id: \.offset) { index, fact in
                    section("Fact \(index + 1)", key: "fact-\(index)", fact)
                }
            } header: {
                Text("3 · Shown in the app, not spoken")
            } footer: {
                Text("Visitors read these on the object's page in the app: a longer introduction and a few quick facts. The audio guide doesn't read them.")
            }
            if let languages = state?.languages, !languages.isEmpty {
                Section {
                    ForEach(languages, id: \.code) { language in
                        NavigationLink {
                            TranslationView(api: api, venueID: venueID, objectID: objectID,
                                            language: language, state: $state)
                        } label: {
                            HStack {
                                Text(language.name)
                                Spacer()
                                TranslationBadge(status: state?.translations[language.code]?.status ?? "none")
                            }
                        }
                        .disabled(state?.translations[language.code]?.content == nil)
                    }
                    Toggle("Translate and approve with the English", isOn: $translateOnApprove)
                    if let translateError { Text(translateError).font(.caption).foregroundStyle(.red) }
                    Button {
                        run("Translating… about a minute") { try await api.translate(venue: venueID, object: objectID) }
                    } label: {
                        Label(languages.allSatisfy { (state?.translations[$0.code]?.status ?? "none") == "none" }
                              ? "Translate with AI" : "Translate again", systemImage: "character.bubble")
                    }
                    .disabled(working != nil)
                } header: {
                    Text("4 · Other languages")
                } footer: {
                    Text("English is the default. With the switch on, approving the English also translates it with AI and approves Dutch, German and French in one go; you can still open a language to correct it. Visitors who choose a language without an approved translation hear English.")
                }
            }
        }
    }

    @ViewBuilder private var statusRow: some View {
        switch state?.research.status {
        case "failed":
            Text("Last search failed (\(state?.research.error ?? "unknown")).").font(.caption).foregroundStyle(.orange)
        case "done":
            let accepted = state?.acceptedSourceIDs.count ?? 0
            Text("\(state?.research.candidates.count ?? 0) sources found, \(accepted) accepted").font(.caption)
        default:
            Text("No content yet").font(.caption).foregroundStyle(.secondary)
        }
    }

    /// One part of the content. Tapping opens its editor as a pushed page (more
    /// reliable in a List than a sheet). Empty topics can be written by staff.
    @ViewBuilder private func section(_ title: String, key: String, _ text: ContentState.Text?,
                                      missing: String? = nil) -> some View {
        if let text {
            NavigationLink {
                EditSectionView(target: EditTarget(id: key, title: title, text: text.text)) { save(key, $0) }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.caption.bold()).foregroundStyle(.secondary)
                    Text(text.text).foregroundStyle(.primary).lineLimit(2)
                    Text(text.citations.isEmpty ? "Written by you"
                         : "\(text.citations.count) citation\(text.citations.count == 1 ? "" : "s")")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        } else if let missing {
            if key.hasPrefix("topic:") {
                NavigationLink {
                    EditSectionView(target: EditTarget(id: key, title: title, text: "")) { save(key, $0) }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.caption.bold()).foregroundStyle(.secondary)
                        Text(missing).font(.caption).foregroundStyle(.orange)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.caption.bold()).foregroundStyle(.secondary)
                    Text(missing).font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }

    @ViewBuilder private var photoReading: some View {
        if let seen = state?.identification, seen.status == "done", let result = seen.result {
            let parts = [result.title, result.maker, result.date].compactMap { $0 }
            VStack(alignment: .leading, spacing: 2) {
                Label("From the photo", systemImage: "camera.viewfinder").font(.caption.bold())
                if !parts.isEmpty { Text(parts.joined(separator: " · ")).font(.caption) }
                if let label = result.labelText {
                    Text("Label: “\(label)”").font(.caption2).foregroundStyle(.secondary).lineLimit(3)
                }
                if parts.isEmpty && result.labelText == nil {
                    Text("Nothing recognised; the name is used.").font(.caption2).foregroundStyle(.secondary)
                }
                if let useDetails, result.title != nil || result.maker != nil || result.date != nil {
                    Button("Use for empty details (name, maker, year)") { useDetails(result) }
                        .font(.caption)
                        .buttonStyle(.bordered)
                }
            }
        } else if state?.identification?.status == "failed" {
            Text("Couldn't read the photo; the name is used.").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var addTopicLink: some View {
        NavigationLink {
            NewObjectTopicView { label in setObjectTopics(objectTopicLabels + [label]) }
        } label: {
            Label("Add a topic for this object", systemImage: "plus")
        }
    }

    private var objectTopicLabels: [String] {
        (state?.topics ?? []).filter { $0.objectOnly == true }.map(\.label)
    }

    private func renameObjectTopic(key: String, label: String) {
        run("Renaming topic…") { try await api.renameObjectTopic(venue: venueID, object: objectID, key: key, label: label) }
    }

    private func removeObjectTopic(_ label: String) {
        setObjectTopics(objectTopicLabels.filter { $0 != label })
    }

    private func setObjectTopics(_ labels: [String]) {
        run("Saving topics…") { try await api.setObjectTopics(venue: venueID, object: objectID, labels: labels) }
    }

    /// Started from New object: check every few seconds until the AI is done.
    private func followAI() async {
        while state?.aiRunning == true, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, working == nil else { continue }
            if let fresh = try? await api.content(venue: venueID, object: objectID) { state = fresh }
        }
    }

    private func decide(_ candidate: ContentState.Candidate, accept: Bool) {
        run(nil) { try await api.decideSource(venue: venueID, object: objectID, candidate: candidate.id, accept: accept) }
    }

    private func save(_ key: String, _ text: String) {
        var changes: [String: Any] = [:]
        if key.hasPrefix("fact-"), let index = Int(key.dropFirst(5)),
           let facts = state?.content?.sections.facts {
            var texts = facts.map(\.text)
            texts[index] = text
            changes["facts"] = texts
        } else if key.hasPrefix("topic:") {
            changes["topics"] = [String(key.dropFirst(6)): text]
        } else {
            changes[key] = text
        }
        run("Saving…") { try await api.editContent(venue: venueID, object: objectID, changes: changes) }
    }

    /// Adds the pasted page as an accepted source (https:// is added if missing).
    private func addSource() {
        var address = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return }
        if !address.lowercased().hasPrefix("http://") && !address.lowercased().hasPrefix("https://") {
            address = "https://" + address
        }
        run("Reading the page…") {
            let fresh = try await api.addSource(venue: venueID, object: objectID, url: address)
            sourceURL = ""
            return fresh
        }
    }

    private func run(_ message: String?, _ action: @escaping () async throws -> ContentState) {
        working = message ?? "Saving…"
        error = nil
        Task {
            do { state = try await action() } catch { self.error = error.localizedDescription }
            working = nil
        }
    }
}

struct SourceRow: View {
    let candidate: ContentState.Candidate
    let accept: () -> Void
    let reject: () -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.title).font(.subheadline.bold()).lineLimit(2)
                    Text(candidate.publisher).font(.caption).foregroundStyle(.secondary)
                    if let reason = candidate.reason, !reason.isEmpty {
                        Text(reason == "Added by staff" ? "Added by you" : reason)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer()
                Text(candidate.auto == true && candidate.decision == "accepted" ? "AI picked" : candidate.decision.capitalized)
                    .font(.caption2.bold())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(color.opacity(0.2), in: Capsule())
                    .foregroundStyle(color)
            }
            DisclosureGroup("\(candidate.passages.count) passages", isExpanded: $expanded) {
                ForEach(candidate.passages, id: \.self) { passage in
                    Text("“\(passage)”").font(.caption).padding(.vertical, 2)
                }
                if let url = URL(string: candidate.url) { Link("Open page", destination: url).font(.caption) }
            }
            .font(.caption)
            HStack {
                Button("Accept", action: accept).disabled(candidate.decision == "accepted")
                Button("Reject", role: .destructive, action: reject).disabled(candidate.decision == "rejected")
            }
            .buttonStyle(.bordered).controlSize(.small)
        }
    }

    private var color: Color {
        switch candidate.decision {
        case "accepted": .green
        case "rejected": .red
        default: .orange
        }
    }
}

struct EditSectionView: View {
    let target: ObjectContentSections.EditTarget
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @FocusState private var focused: Bool

    init(target: ObjectContentSections.EditTarget, save: @escaping (String) -> Void) {
        self.target = target
        self.save = save
        _text = State(initialValue: target.text)
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        TextEditor(text: $text)
            .focused($focused)
            .padding(.horizontal)
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { saveButton }
                // Also right above the keyboard, so Save is always in reach.
                ToolbarItemGroup(placement: .keyboard) {
                    Button("Hide keyboard") { focused = false }
                    Spacer()
                    saveButton
                }
            }
            .onAppear { focused = true }
    }

    private var saveButton: some View {
        Button("Save") { save(trimmed); dismiss() }
            .bold()
            .disabled(trimmed.isEmpty || trimmed == target.text)
    }
}

/// A topic for this object only, such as "How it works".
/// Name for one of this object's own topics: a new one, or a new name for an
/// existing one (`initial` set; its written text is kept).
struct NewObjectTopicView: View {
    var initial: String? = nil
    let add: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var label = ""
    @FocusState private var focused: Bool

    var body: some View {
        Form {
            Section {
                TextField("e.g. How it works", text: $label)
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit(addAndClose)
            } footer: {
                Text(initial == nil
                     ? "It's added to this object's spoken menu. Then tap Rewrite with AI to write it, or open it and write it yourself."
                     : "Only the name in the spoken menu changes; the text written for this topic stays.")
            }
        }
        .navigationTitle(initial == nil ? "New topic" : "Rename topic")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(initial == nil ? "Add" : "Save", action: addAndClose).bold()
                    .disabled(label.trimmingCharacters(in: .whitespaces).isEmpty
                              || label.trimmingCharacters(in: .whitespaces) == initial)
            }
        }
        .onAppear {
            if let initial, label.isEmpty { label = initial }
            focused = true
        }
    }

    private func addAndClose() {
        let value = label.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return }
        add(value)
        dismiss()
    }
}

/// A few words of a long text, with a button that opens all of it in a sheet.
struct TextPreview: View {
    let title: String
    let text: String
    var lines = 2
    @State private var showing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).font(.callout).lineLimit(lines)
            Button("Show full \(title.lowercased())") { showing = true }
                .font(.caption).buttonStyle(.borderless)
        }
        .sheet(isPresented: $showing) {
            NavigationStack {
                ScrollView {
                    Text(text).frame(maxWidth: .infinity, alignment: .leading).padding()
                        .textSelection(.enabled)
                }
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showing = false } } }
            }
            .presentationDetents([.medium, .large])
        }
    }
}


// MARK: - Venue content topics

/// The topics visitors can choose from after an object's intro, for the whole
/// venue: add, rename, reorder (menu order), remove. The content writer fills
/// one text per topic for each object on the next "Rewrite".
struct VenueTopicsView: View {
    let api: AdminAPI
    let venue: AdminVenue
    @Environment(\.dismiss) private var dismiss
    @State private var topics: [VenueTopic] = []
    @State private var loaded = false
    @State private var saving = false
    @State private var error: String?
    @State private var lastSaved: [VenueTopic] = []
    @State private var newLabel = ""
    private var saved: Bool { loaded && topics == lastSaved }

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            Section {
                ForEach($topics) { $topic in
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Name (e.g. History)", text: $topic.label).font(.headline)
                        TextField("What to write (optional guidance for the AI)", text: $topic.guidance, axis: .vertical)
                            .font(.caption).lineLimit(1...4)
                    }
                }
                .onMove { topics.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { topics.remove(atOffsets: $0) }
                HStack {
                    TextField("New topic", text: $newLabel)
                    Button("Add") {
                        topics.append(VenueTopic(key: nil, label: newLabel.trimmingCharacters(in: .whitespaces), guidance: ""))
                        newLabel = ""
                    }
                    .disabled(newLabel.trimmingCharacters(in: .whitespaces).isEmpty || topics.count >= 6)
                }
            } header: {
                Text("Spoken menu, in this order")
            } footer: {
                Text("Visitors hear: “One, \(topics.first?.label ?? "History"). Two, …  Which one?” Up to 6 topics. Renaming keeps the written texts. After changing topics, rewrite each object's content, approve it, then Prepare venue for download.")
            }
        }
        .navigationTitle("Content topics")
        .toolbar {
            // Top bar, not bottom bar: the keyboard covered a bottom Save button.
            ToolbarItemGroup(placement: .topBarTrailing) {
                EditButton()
                saveButton.bold()
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                saveButton.bold()
            }
        }
        .task {
            guard !loaded else { return }
            do {
                topics = try await api.venueTopics(venue: venue.id)
                lastSaved = topics
                loaded = true
            } catch { self.error = error.localizedDescription }
        }
    }

    private var saveButton: some View {
        Button(saving ? "Saving…" : saved ? "Saved" : "Save") {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            Task { await save() }
        }
        .disabled(saving || saved || topics.isEmpty || topics.contains { $0.label.trimmingCharacters(in: .whitespaces).isEmpty })
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            topics = try await api.setVenueTopics(venue: venue.id, topics: topics)
            lastSaved = topics
            error = nil
            dismiss()  // saved: back to the venue
        } catch {
            self.error = error.localizedDescription
        }
    }
}


struct TranslationBadge: View {
    let status: String
    var body: some View {
        let (text, color): (String, Color) = switch status {
        case "approved": ("Approved", .green)
        case "unreviewed": ("Not yet reviewed", .orange)
        case "outdated": ("Outdated", .red)
        default: ("Not translated", .secondary)
        }
        Text(text).font(.caption).foregroundStyle(color)
    }
}

/// One language's texts: tap a part to edit it, then approve.
struct TranslationView: View {
    let api: AdminAPI
    let venueID: String
    let objectID: String
    let language: ContentState.Language
    @Binding var state: ContentState?
    @State private var working: String?
    @State private var error: String?

    private var translation: ContentState.Translation? { state?.translations[language.code] }

    var body: some View {
        List {
            if let translation {
                Section {
                    HStack {
                        TranslationBadge(status: translation.status)
                        if translation.edited { Text("· edited").font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        if translation.status == "unreviewed" {
                            Button("Approve") {
                                run("Approving…") { try await api.approveTranslation(venue: venueID, object: objectID, language: language.code) }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    if translation.status == "outdated" {
                        Text("The English text changed after this translation. Go back and tap Translate again.")
                            .font(.caption).foregroundStyle(.red)
                    }
                    if let working { HStack { ProgressView(); Text(working).font(.caption) } }
                    if let error { Text(error).font(.caption).foregroundStyle(.red) }
                }
                if let texts = translation.content {
                    Section("Spoken") {
                        if let summary = texts.summary { part("Intro", summary) { ["summary": $0] } }
                        ForEach(texts.topics, id: \.key) { topic in
                            part(topic.label, topic.text) { ["topics": [topic.key: $0]] }
                        }
                    }
                    Section("Shown in the app") {
                        if let introduction = texts.introduction { part("Introduction", introduction) { ["introduction": $0] } }
                        ForEach(Array(texts.facts.enumerated()), id: \.offset) { index, fact in
                            part("Fact \(index + 1)", fact) { text in
                                var facts = texts.facts
                                facts[index] = text
                                return ["facts": facts]
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(language.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func part(_ title: String, _ text: String, changes: @escaping (String) -> [String: Any]) -> some View {
        NavigationLink {
            EditSectionView(target: .init(id: title, title: title, text: text)) { newText in
                run("Saving…") {
                    try await api.editTranslation(venue: venueID, object: objectID, language: language.code,
                                                  changes: changes(newText))
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.caption.bold()).foregroundStyle(.secondary)
                Text(text).lineLimit(2)
            }
        }
    }

    private func run(_ message: String, _ action: @escaping () async throws -> ContentState) {
        working = message
        error = nil
        Task {
            do { state = try await action() } catch { self.error = error.localizedDescription }
            working = nil
        }
    }
}
